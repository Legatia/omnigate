defmodule OmnigateControl.Jobs.Adapters.Monid do
  @moduledoc """
  Monid (https://monid.ai/docs/api/overview): one key, one prepaid balance
  and one run API in front of many providers' endpoints, video generation
  among them (ByteDance Seedance, Kling, Wan, MiniMax, ...).

    * `POST /v1/run` with `{"provider", "endpoint", "input": {"body": ...}}`
      answers 200 with the finished run, or 202 with a `runId` for an
      endpoint that runs asynchronously
    * `GET /v1/runs/{runId}` until `status` is terminal: `COMPLETED` (the
      provider answered; its HTTP status is `providerResponse.httpStatus`),
      `FAILED`, `BLOCKED` (a Monid budget, run cap or the wallet refused
      it), `STOPPED` or `TIMED_OUT`; `READY`, `RUNNING` and `STOPPING` are
      not final
    * `POST /v1/runs/{runId}/stop`

  ## Which endpoint

  A target's `model` names the Monid endpoint as Monid itself names it,
  `"<provider>#<endpoint>"`: `"bytedance#/v1/video/seedance-2.5"`,
  `"kling#/v1/video/kling-4.0"`. Run `monid inspect` (free) on an endpoint
  to see its input.

  ## What is sent

  The job's `input` is sent as the run's `input.body`, as it is: each Monid
  endpoint has its own body, and this adapter does not guess it. One
  convenience, for ByteDance only, whose Seedance endpoints take a
  `content` list instead of a prompt: an input with a `prompt` and no
  `content` is sent with `content: [{"type": "text", "text": prompt}]`, and
  an `image` URL (a string) becomes a further `{"type": "image_url"}` item.

  A target may set `"max_cost_usd"`; it is sent as the run's `maxCost`, so
  Monid refuses a run whose estimate is higher (`MAX_COST_EXCEEDED`)
  before anything is generated. Monid notes that metered endpoints are
  billed on actual use and can end above it.

  ## Not charged twice

  Every submit carries an `idempotency-key` derived from the gateway's job
  id and the number of the attempt, so a submit that is sent again (after a
  network error, or by a gateway that restarted before it recorded the run
  id) gets the first run back instead of a second, charged one. The run is
  tagged `omnigate:<job id>` for finding it in Monid's dashboard.

  ## The file

  A finished run's `output` is searched in document order (keys sorted,
  depth first) for, in this order, and the first kind found is used:

    1. artifact objects, any map with a `download_link`, which is how Monid
       hands out files it keeps (with `content_type`); an artifact whose
       file has expired is skipped
    2. `video_url` or `audio_url` strings (ByteDance's task answer carries
       the video at `content.video_url`, valid for about a day)
    3. any other `url` string

  Only `http(s)` links are taken. The runner downloads and re-hosts them
  without credentials, as it does for every provider. When the output
  carries a numeric `duration` at its top level, that is reported as the
  seconds made.

  ## Cost

  The gateway bills by its own price for the target, as it does for every
  provider; Monid's reported cost is not used for billing.

  ## Errors

  Failures are reported as `monid_<what>: <Monid's message>`: the HTTP
  status of a refused request (`monid_http_402` is an empty Monid wallet,
  and moves the job to the route's next target like any other failure),
  or the run's status (`monid_failed`, `monid_blocked`, `monid_stopped`,
  `monid_timed_out`), or `monid_provider_http_<n>` when the provider behind
  Monid answered with an error.

  Written from Monid's public API reference (read 18 December 2026) and
  checked only against `tools/mock_media.py`; never run against the real
  service.
  """
  @behaviour OmnigateControl.Jobs.Adapter

  import OmnigateControl.Jobs.Adapter, only: [decode: 1, transient?: 1]
  alias OmnigateControl.Http
  alias OmnigateControl.Jobs.Adapter
  alias OmnigateControl.Text

  @default_base_url "https://api.monid.ai"
  @pending ~w(READY RUNNING STOPPING)

  def default_base_url, do: @default_base_url

  @impl true
  def submit(up, model, input, ctx) do
    case endpoint(model) do
      nil ->
        {:error, "monid_bad_model: a target's model is \"<provider>#<endpoint>\", got #{inspect(Text.line(model, 80))}"}

      {provider, path} ->
        body = request_body(provider, path, input, ctx)
        headers = [{"idempotency-key", idempotency_key(ctx)} | headers(ctx)]
        send_submit("#{up.base_url}/v1/run", headers, JSON.encode!(body), 1)
    end
  end

  defp send_submit(url, headers, body, tries_left) do
    case Http.request(:post, url, headers, body, timeout: 60_000) do
      {:ok, %{status: status, body: resp}} when status in 200..299 ->
        case decode(resp) do
          %{"runId" => id} = run when is_binary(id) and id != "" ->
            case interpret(run) do
              :pending -> {:async, id, %{}}
              final -> final
            end

          _ ->
            {:error, "monid_unexpected_response: the run answer names no runId"}
        end

      # The same request again with the same key: Monid gives back the first run.
      answer when tries_left > 0 ->
        if transient?(answer), do: send_submit(url, headers, body, tries_left - 1), else: refused(answer)

      answer ->
        refused(answer)
    end
  end

  # A provider's non-2xx answer comes back with the provider's status and a
  # run body; anything else is Monid's own `{code, message}`.
  defp refused({:ok, %{body: body}} = answer) do
    case decode(body) do
      %{"runId" => id, "status" => _} = run when is_binary(id) ->
        case interpret(run) do
          {:error, _} = error -> error
          _ -> {:error, failure(answer)}
        end

      _ ->
        {:error, failure(answer)}
    end
  end

  defp refused(answer), do: {:error, failure(answer)}

  @impl true
  def poll(up, _model, id, _state, ctx) do
    case Http.request(:get, "#{up.base_url}/v1/runs/#{URI.encode(id, &URI.char_unreserved?/1)}", headers(ctx)) do
      {:ok, %{status: 200, body: body}} -> interpret(decode(body))
      other -> if transient?(other), do: {:transient, failure(other)}, else: {:error, failure(other)}
    end
  end

  @impl true
  def cancel(up, _model, id, _state, ctx) do
    case Http.request(:post, "#{up.base_url}/v1/runs/#{URI.encode(id, &URI.char_unreserved?/1)}/stop", headers(ctx), "{}") do
      # The run is already final, or cannot be stopped: the runner keeps
      # asking how it ends, and bills it if it completes.
      {:ok, %{status: 409}} -> :not_canceled
      _ -> :ok
    end
  end

  @doc false
  def interpret(%{"status" => status}) when status in @pending, do: :pending

  def interpret(%{"status" => "COMPLETED"} = run) do
    http = get_in(run, ["providerResponse", "httpStatus"])

    cond do
      is_integer(http) and http not in 200..299 ->
        {:error, Text.line("monid_provider_http_#{http}: #{detail(run)}", 300)}

      true ->
        output = run["output"]

        case media(output) do
          [] -> {:error, "monid_no_media: the run completed without a file in its output"}
          outputs -> done(outputs, output)
        end
    end
  end

  def interpret(%{"status" => status} = run) when status in ~w(FAILED BLOCKED STOPPED TIMED_OUT) do
    {:error, Text.line("monid_#{String.downcase(status)}: #{detail(run)}", 300)}
  end

  def interpret(%{"status" => status}) when is_binary(status), do: {:error, Text.line("monid_unexpected_status: #{status}", 120)}
  def interpret(_), do: {:error, "monid_unexpected_response: no run status"}

  defp done(outputs, %{"duration" => s}) when is_number(s) and s > 0, do: {:done, outputs, %{seconds: s}}
  defp done(outputs, _), do: {:done, outputs}

  @doc """
  The files in a run's `output`, as described in the module doc: artifact
  links first, then `video_url`/`audio_url`, then any `url`.
  """
  def media(output) do
    Enum.find_value([&artifacts/1, &named(&1, ~w(video_url audio_url)), &named(&1, ~w(url))], [], fn finder ->
      case finder.(output) do
        [] -> nil
        found -> found
      end
    end)
  end

  defp artifacts(%{"download_link" => link} = a) when is_binary(link) do
    if a["expired"] == true or not http?(link), do: [], else: [{:url, link, content_type(a)}]
  end

  defp artifacts(map) when is_map(map), do: map |> Enum.sort() |> Enum.flat_map(fn {_k, v} -> artifacts(v) end)
  defp artifacts(list) when is_list(list), do: Enum.flat_map(list, &artifacts/1)
  defp artifacts(_), do: []

  defp named(map, keys) when is_map(map) do
    map
    |> Enum.sort()
    |> Enum.flat_map(fn
      {k, v} when is_binary(v) -> if k in keys and http?(v), do: [{:url, v, nil}], else: []
      {_k, v} -> named(v, keys)
    end)
  end

  defp named(list, keys) when is_list(list), do: Enum.flat_map(list, &named(&1, keys))
  defp named(_, _), do: []

  defp content_type(%{"content_type" => ct}) when is_binary(ct) and ct != "", do: ct
  defp content_type(_), do: nil

  defp http?(url), do: String.starts_with?(url, "https://") or String.starts_with?(url, "http://")

  @doc false
  def endpoint(model) when is_binary(model) do
    case String.split(model, "#", parts: 2) do
      [provider, path] when provider != "" and path != "" -> {provider, path}
      _ -> nil
    end
  end

  def endpoint(_), do: nil

  @doc false
  def request_body(provider, path, input, ctx) do
    %{"provider" => provider, "endpoint" => path, "input" => %{"body" => body(provider, input)}}
    |> then(fn b -> if is_number(ctx[:max_cost_usd]), do: Map.put(b, "maxCost", ctx[:max_cost_usd]), else: b end)
    |> then(fn b -> if is_binary(ctx[:job_id]), do: Map.put(b, "tag", "omnigate:" <> ctx[:job_id]), else: b end)
  end

  # ByteDance's Seedance endpoints take a content list; see the module doc.
  defp body("bytedance", %{"prompt" => prompt} = input) when is_binary(prompt) and not is_map_key(input, "content") do
    image = if is_binary(input["image"]), do: [%{"type" => "image_url", "image_url" => %{"url" => input["image"]}}], else: []

    input
    |> Map.drop(~w(prompt image))
    |> Map.put("content", [%{"type" => "text", "text" => prompt} | image])
  end

  defp body(_provider, input), do: input

  @doc false
  def idempotency_key(ctx) do
    seed = "omnigate-monid:#{Map.get(ctx, :job_id, "")}:#{Map.get(ctx, :attempt, 0)}"
    "og-" <> (:crypto.hash(:sha256, seed) |> Base.encode16(case: :lower) |> binary_part(0, 48))
  end

  # The whole input goes to the provider, so every text field in it counts
  # (the text items of a content list too), and so does whichever duration
  # field asks for more ("auto" asks for nothing that can be priced).
  @impl true
  def billable(input) do
    %{
      chars: Adapter.chars(input, ~w(prompt text input)) + Adapter.text_chars(input["content"]),
      seconds: Adapter.seconds(input, ~w(duration seconds))
    }
  end

  # Monid's error body is `{"code": 400, "message": ...}`; a run body names
  # its reason. Either becomes one line, never with the key in it.
  defp failure({:ok, %{status: status, body: body}}) do
    message =
      case decode(body) do
        %{"message" => m} when is_binary(m) -> m
        %{"errorCode" => c} when is_binary(c) -> c
        _ -> binary_part(body, 0, min(byte_size(body), 200))
      end

    Text.line("monid_http_#{status}: #{message}", 300)
  end

  defp failure({:error, reason}), do: Text.line("monid_request_failed: #{inspect(reason)}", 300)

  defp detail(run) do
    cond do
      is_binary(run["reason"]) -> run["reason"]
      is_map(run["reason"]) -> run["reason"]["message"] || run["reason"]["code"] || "no detail"
      is_binary(get_in(run, ["providerResponse", "error"])) -> get_in(run, ["providerResponse", "error"])
      is_map(get_in(run, ["providerResponse", "error"])) -> provider_error(get_in(run, ["providerResponse", "error"]))
      is_map(run["output"]) and is_map(run["output"]["error"]) -> provider_error(run["output"]["error"])
      is_map(run["output"]) and is_binary(run["output"]["message"]) -> run["output"]["message"]
      is_binary(run["message"]) -> run["message"]
      true -> "no detail"
    end
    |> to_string()
  end

  defp provider_error(e), do: e["message"] || e["code"] || "no detail"

  defp headers(ctx), do: [{"authorization", "Bearer #{ctx.api_key}"}]
end
