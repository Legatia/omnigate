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
  tagged `omnigate:<job id>`.

  A submit is sent again only when that can help, and never past the
  attempt's deadline (`ctx.deadline_ms`: when it started, plus the route's
  timeout): once after a connection error or Monid's own 5xx (not a 502,
  which is the provider refusing, and not a 5xx that carries the provider's
  run); while Monid says the key's first request is still running (409
  `IDEMPOTENCY_KEY_IN_USE`); and after Monid's own rate limit (429
  `RATE_LIMITED`, after its Retry-After). A 429 that carries the provider's
  run, or names another limit (`SANDBOX_LIMIT_REACHED`), is final: the same
  key would only get the same answer back.

  When the run may exist but its id is not known (the submit timed out, the
  deadline came during a wait, or Monid refused a key it had seen with
  another body: 422 `IDEMPOTENCY_KEY_REUSED`, after a restart with a changed
  config), the job's runs are looked up by the tag (`GET /v1/runs?tag=`) and
  the newest one on the same endpoint is adopted, so it is followed (and, past
  the route's timeout, stopped) instead of left running and charged.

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
  without credentials, as it does for every provider. The largest
  `duration` or `video_duration` anywhere in the output is reported as the
  seconds made (`measured_seconds/1`); the seconds asked for are read where
  Monid's providers take them (`requested_seconds/1`).

  ## Stopping

  Monid's stop answers 202 and moves the run to `STOPPING`; a metered
  endpoint is billed for what it made and may then settle as `COMPLETED`.
  `cancel/5` therefore always answers `:not_canceled`, and the runner polls
  the run to its end and bills it only if it completed. `async_stop?/0` tells
  the runner so, and it does not send a second stop after the one the client's
  cancel already sent.

  ## Polling

  `poll_interval_ms/2` starts at the route's interval and grows by half each
  time up to 5 seconds, the pace of Monid's own examples (most runs take 1 to
  120 seconds): about 25 requests for a two-minute run instead of 60.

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
  @terminal ~w(COMPLETED FAILED BLOCKED STOPPED TIMED_OUT)
  @steady_poll_ms 5_000

  def default_base_url, do: @default_base_url

  # How often a submit is sent again, always with the same idempotency key
  # and never past the attempt's deadline (see the module doc).
  @in_use_tries 10
  @rate_tries 3
  @longest_wait_ms 30_000
  # Looking a run up by its tag, after the deadline if need be.
  @lookup_timeout_ms 10_000

  @impl true
  def submit(up, model, input, ctx) do
    case endpoint(model) do
      nil ->
        {:error, "monid_bad_model: a target's model is \"<provider>#<endpoint>\", got #{inspect(Text.line(model, 80))}"}

      {provider, path} ->
        body = request_body(provider, path, input, ctx)

        s = %{
          up: up,
          ctx: ctx,
          provider: provider,
          path: path,
          url: "#{up.base_url}/v1/run",
          headers: [{"idempotency-key", idempotency_key(ctx)} | headers(ctx)],
          body: JSON.encode!(body),
          deadline: Map.get(ctx, :deadline_ms) || System.os_time(:millisecond) + Map.get(ctx, :timeout_ms, 60_000)
        }

        send_submit(s, %{transient: 1, in_use: @in_use_tries, rate: @rate_tries})
    end
  end

  defp send_submit(s, left) do
    case left_ms(s) do
      # Nothing more may be sent; a run the key already made is looked for.
      ms when ms <= 0 ->
        adopt(s, {:error, "monid_timeout: the route's time ran out before Monid answered the run"})

      # A synchronous run answers when the provider does: wait for it up to
      # the deadline, never longer.
      ms ->
        answer = Http.request(:post, s.url, s.headers, s.body, timeout: ms, max_body: Adapter.inline_cap(s.ctx))
        answered(answer, s, left)
    end
  end

  defp answered(answer, s, left) do
    case answer do
      {:ok, %{status: status, body: resp}} when status in 200..299 ->
        case decode(resp) do
          %{"runId" => id} = run when is_binary(id) and id != "" ->
            # A run whose status is not final, or not one the gateway knows,
            # is under way: polled, and stopped at the route's timeout.
            if run["status"] in @terminal, do: interpret(run), else: {:async, id, %{}}

          _ ->
            {:error, "monid_unexpected_response: the run answer names no runId"}
        end

      {:error, :response_too_large} ->
        too_large()

      # The request may have reached Monid and its run be under way: it is
      # looked for, never sent again (a synchronous run would be waited for
      # a second time).
      {:error, :timeout} ->
        adopt(s, refused(answer))

      # The key's first request is still running: its run exists. Asked
      # again while there are tries and time, else looked up.
      {:ok, %{status: 409} = resp} ->
        cond do
          error_code(resp.body) != "IDEMPOTENCY_KEY_IN_USE" -> refused(answer)
          left.in_use > 0 -> again(s, %{left | in_use: left.in_use - 1}, wait_ms(resp, 2_000), fn -> adopt(s, refused(answer)) end)
          true -> adopt(s, refused(answer))
        end

      {:ok, %{status: 422} = resp} ->
        if error_code(resp.body) == "IDEMPOTENCY_KEY_REUSED", do: adopt(s, refused(answer)), else: refused(answer)

      # Monid's own rate limit only: a provider's 429 comes back with its run,
      # and another limit (a workspace cap) answers the same until it is lifted.
      {:ok, %{status: 429} = resp} ->
        if left.rate > 0 and not run_body?(resp.body) and error_code(resp.body) == "RATE_LIMITED" do
          again(s, %{left | rate: left.rate - 1}, wait_ms(resp, 1_000), fn -> refused(answer) end)
        else
          refused(answer)
        end

      # Monid's own fault, once more with the same key; a 502 is the provider
      # refusing, and a 5xx with a run body is the provider's answer.
      {:ok, %{status: status} = resp} when status >= 500 ->
        if left.transient > 0 and status != 502 and not run_body?(resp.body),
          do: send_submit(s, %{left | transient: 0}),
          else: refused(answer)

      # A connection refused or cut: the same request again with the same key.
      {:error, _} when left.transient > 0 ->
        send_submit(s, %{left | transient: 0})

      _ ->
        refused(answer)
    end
  end

  defp left_ms(s), do: s.deadline - System.os_time(:millisecond)

  # Wait `ms` and send again, unless that would pass the deadline.
  defp again(s, left, ms, give_up) do
    if ms < left_ms(s) do
      Process.sleep(ms)
      send_submit(s, left)
    else
      give_up.()
    end
  end

  # The newest run of this job on this endpoint, found by the job's tag, as
  # `{:async, id, %{}}`; else `fallback`.
  defp adopt(s, fallback) do
    case s.ctx[:job_id] do
      id when is_binary(id) and id != "" ->
        query = URI.encode_query(%{"tag" => "omnigate:" <> id, "limit" => "50"})

        case Http.request(:get, "#{s.up.base_url}/v1/runs?#{query}", headers(s.ctx), nil, timeout: @lookup_timeout_ms, max_body: 4 * 1024 * 1024) do
          {:ok, %{status: 200, body: body}} ->
            case newest_run(decode(body), s.provider, s.path) do
              nil -> fallback
              run_id -> {:async, run_id, %{}}
            end

          _ ->
            fallback
        end

      _ ->
        fallback
    end
  end

  @doc false
  def newest_run(%{"items" => items}, provider, path) when is_list(items) do
    items
    |> Enum.filter(fn
      %{"runId" => id} = run when is_binary(id) and id != "" ->
        Map.get(run, "provider", provider) == provider and Map.get(run, "endpoint", path) == path

      _ ->
        false
    end)
    |> Enum.max_by(&to_string(&1["createdAt"]), fn -> nil end)
    |> case do
      %{"runId" => id} -> id
      nil -> nil
    end
  end

  def newest_run(_, _provider, _path), do: nil

  defp run_body?(body) do
    case decode(body) do
      %{"runId" => id, "status" => _} when is_binary(id) -> true
      _ -> false
    end
  end

  defp error_code(body) do
    case decode(body) do
      %{"errorCode" => c} when is_binary(c) -> c
      _ -> nil
    end
  end

  # Retry-After in seconds, else `default`, never more than 30 s.
  defp wait_ms(resp, default) do
    header = (Map.get(resp, :headers) || %{}) |> Map.get("retry-after")

    case header && Integer.parse(String.trim(header)) do
      {s, ""} when s >= 0 -> min(s * 1_000, @longest_wait_ms)
      _ -> default
    end
  end

  # An answer larger than the gateway reads is not a passing fault: asking
  # again gets the same answer (and failing over would pay again).
  defp too_large, do: {:error, "monid_response_too_large: Monid's answer is larger than the gateway reads (max_inline_bytes)"}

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
    case Http.request(:get, "#{up.base_url}/v1/runs/#{URI.encode(id, &URI.char_unreserved?/1)}", headers(ctx), nil, max_body: Adapter.inline_cap(ctx)) do
      {:ok, %{status: 200, body: body}} -> interpret(decode(body))
      {:error, :response_too_large} -> too_large()
      other -> if transient?(other), do: {:transient, failure(other)}, else: {:error, failure(other)}
    end
  end

  # Monid's stop is asynchronous: 202 moves the run to STOPPING, and a
  # metered run is billed for what it made before the stop and may settle as
  # COMPLETED. So the answer is always `:not_canceled`, whatever the stop
  # request got back (202, 409 for a run already final, an error): the
  # runner goes on asking how the run ends, settles nothing for STOPPED (or
  # any other failure) and bills a run that COMPLETED.
  @impl true
  def cancel(up, _model, id, _state, ctx) do
    _ = Http.request(:post, "#{up.base_url}/v1/runs/#{URI.encode(id, &URI.char_unreserved?/1)}/stop", headers(ctx), "{}")
    :not_canceled
  end

  @impl true
  def async_stop?, do: true

  @impl true
  def poll_interval_ms(base, polls) do
    cap = max(base, @steady_poll_ms)
    min(round(base * :math.pow(1.5, min(polls, 30))), cap)
  end

  @doc false
  def interpret(%{"status" => status}) when status in @pending, do: :pending

  def interpret(%{"status" => "COMPLETED"} = run) do
    http = dig(run, ["providerResponse", "httpStatus"])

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

  # A status Monid may add later: under way. The route's timeout ends it, and
  # the runner stops the run then instead of leaving it running.
  def interpret(%{"status" => status}) when is_binary(status), do: :pending
  def interpret(_), do: {:error, "monid_unexpected_response: no run status"}

  defp done(outputs, output) do
    case measured_seconds(output) do
      s when s > 0 -> {:done, outputs, %{seconds: s}}
      _ -> {:done, outputs}
    end
  end

  @doc """
  The seconds a finished run says it made: the largest `duration` or
  `video_duration` anywhere in its output (ByteDance at the top, Kling's
  `"5"` inside its task result, ...), a number or a numeric string. The
  largest, so that a small figure somewhere in the answer never lowers the
  bill below the length that was made.
  """
  def measured_seconds(%{} = map) do
    map
    |> Enum.map(fn
      {k, v} when k in ["duration", "video_duration"] and not is_map(v) and not is_list(v) -> Adapter.quantity(v)
      {_k, v} -> measured_seconds(v)
    end)
    |> Enum.max(fn -> 0 end)
  end

  def measured_seconds(list) when is_list(list), do: list |> Enum.map(&measured_seconds/1) |> Enum.max(fn -> 0 end)
  def measured_seconds(_), do: 0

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
      seconds: requested_seconds(input)
    }
  end

  @doc """
  The seconds a run asks for, wherever Monid's providers take a length:
  `duration`/`seconds` at the top, in `parameters` (Wan's DashScope-style
  body), and a `--dur N` or `--duration N` flag in the prompt text
  (Seedance reads those). The largest counts.
  """
  def requested_seconds(input) when is_map(input) do
    params = if is_map(input["parameters"]), do: input["parameters"], else: %{}
    Enum.max([Adapter.seconds(input, ~w(duration seconds)), Adapter.seconds(params, ~w(duration seconds)), prompt_seconds(input)])
  end

  def requested_seconds(_), do: 0

  @doc """
  A reason when `input` asks for a length the gateway cannot price (a frame
  count, at the top, in `parameters`, or as `--frames` in the prompt), else
  nil. A target priced per second refuses such a job.
  """
  def unpriced_duration(input) when is_map(input) do
    params = if is_map(input["parameters"]), do: input["parameters"], else: %{}

    cond do
      Map.has_key?(input, "frames") or Map.has_key?(params, "frames") or Map.has_key?(params, "num_frames") or Map.has_key?(input, "num_frames") ->
        "a length given in frames cannot be priced per second: send \"input.duration\" in seconds"

      Enum.any?(texts(input), &Regex.match?(~r/--(frames|fr)\b/, &1)) ->
        "a --frames flag in the prompt cannot be priced per second: send \"input.duration\" in seconds"

      true ->
        nil
    end
  end

  def unpriced_duration(_), do: nil

  defp prompt_seconds(input) do
    input
    |> texts()
    |> Enum.flat_map(&Regex.scan(~r/--(?:dur|duration)[ =]+(\d+(?:\.\d+)?)/, &1, capture: :all_but_first))
    |> Enum.map(fn [n] -> Adapter.quantity(n) end)
    |> Enum.max(fn -> 0 end)
  end

  defp texts(input) do
    prompt = if is_binary(input["prompt"]), do: [input["prompt"]], else: []

    content =
      case input["content"] do
        list when is_list(list) -> for %{"text" => t} when is_binary(t) <- list, do: t
        _ -> []
      end

    prompt ++ content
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

  # The provider's error body is its own: any shape, so only text or a
  # number is ever taken from it, never a map or a list.
  defp detail(run) do
    [run["reason"], dig(run, ["providerResponse", "error"]), dig(run, ["output", "error"]), dig(run, ["output", "message"]), run["message"]]
    |> Enum.find_value("no detail", &said/1)
  end

  defp said(s) when is_binary(s) and s != "", do: s
  defp said(%{} = m), do: Enum.find_value([m["message"], m["code"], m["detail"]], &leaf/1)
  defp said(_), do: nil

  defp leaf(s) when is_binary(s) and s != "", do: s
  defp leaf(n) when is_integer(n), do: Integer.to_string(n)
  defp leaf(_), do: nil

  # get_in that answers nil where a value on the way is not a map.
  defp dig(value, []), do: value
  defp dig(%{} = map, [key | rest]), do: dig(Map.get(map, key), rest)
  defp dig(_, _), do: nil

  defp headers(ctx), do: [{"authorization", "Bearer #{ctx.api_key}"}]
end
