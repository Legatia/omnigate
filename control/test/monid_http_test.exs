defmodule OmnigateControl.MonidHttpTest.Stub do
  @moduledoc """
  A stand-in for Monid's run API, steered per test: what the submit and the
  stop answer, how long the submit takes, and what is recorded.
  """
  use Plug.Router

  @table :omnigate_monid_stub

  plug(:match)
  plug(:dispatch)

  def setup do
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public, :set])
    :ets.delete_all_objects(@table)
  end

  def set(key, value), do: :ets.insert(@table, {key, value})

  def val(key, default \\ nil) do
    case :ets.lookup(@table, key) do
      [{_, v}] -> v
      [] -> default
    end
  end

  def record(name, value), do: set(name, val(name, []) ++ [value])

  defp reply(conn, {status, body}), do: reply(conn, {status, body, []})

  defp reply(conn, {status, body, headers}) do
    headers
    |> Enum.reduce(conn, fn {k, v}, c -> put_resp_header(c, k, v) end)
    |> put_resp_content_type("application/json")
    |> send_resp(status, if(is_binary(body), do: body, else: JSON.encode!(body)))
  end

  post "/v1/run" do
    record(:submit_keys, get_req_header(conn, "idempotency-key") |> List.first())
    if delay = val(:submit_delay_ms), do: Process.sleep(delay)

    case val(:submit_answers, []) do
      [next | rest] ->
        set(:submit_answers, rest)
        reply(conn, next)

      [] ->
        reply(conn, {202, %{runId: "run_1", status: "READY"}})
    end
  end

  post "/v1/runs/:id/stop" do
    record(:stops, id)
    reply(conn, val(:stop_answer, {202, %{runId: id, status: "STOPPING"}}))
  end

  get "/v1/runs/:id" do
    reply(conn, val(:run_answer, {200, %{runId: id, status: "RUNNING"}}))
  end
end

defmodule OmnigateControl.MonidHttpTest do
  @moduledoc """
  The Monid adapter over HTTP against a stand-in written from Monid's API
  reference, and the admission of per-second Monid jobs. None of this has
  met the real service.
  """
  use ExUnit.Case, async: false

  alias OmnigateControl.{ConfigStore, Jobs}
  alias OmnigateControl.Jobs.Adapters.Monid
  alias OmnigateControl.MonidHttpTest.Stub

  setup_all do
    {:ok, server} = Bandit.start_link(plug: Stub, ip: {127, 0, 0, 1}, port: 0, startup_log: false)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    original = ConfigStore.get().media
    on_exit(fn -> ConfigStore.put_media(original) end)
    {:ok, base: "http://127.0.0.1:#{port}"}
  end

  setup do
    Stub.setup()
    :ok
  end

  defp up(base), do: %{base_url: base}
  defp ctx(extra \\ %{}), do: Map.merge(%{api_key: "monid_live_test", job_id: "job_1", attempt: 0, timeout_ms: 5_000}, extra)
  defp submit(base, extra \\ %{}), do: Monid.submit(up(base), "bytedance#/v1/video/seedance-2.5", %{"prompt" => "a boat"}, ctx(extra))

  describe "stopping a run" do
    test "the answer is :not_canceled whatever the stop got back, so the runner polls on to the run's end", %{base: base} do
      for answer <- [{202, %{status: "STOPPING"}}, {409, %{code: 409, message: "terminal"}}, {500, %{code: 500, message: "boom"}}, {403, %{code: 403}}] do
        Stub.set(:stop_answer, answer)
        assert Monid.cancel(up(base), "m", "run_9", %{}, ctx()) == :not_canceled
      end

      assert Stub.val(:stops) == ["run_9", "run_9", "run_9", "run_9"]
      # nobody listening
      assert Monid.cancel(up("http://127.0.0.1:9"), "m", "run_9", %{}, ctx()) == :not_canceled
    end
  end

  describe "sending a run" do
    test "a synchronous run is waited for as long as the route allows", %{base: base} do
      Stub.set(:submit_delay_ms, 1_500)
      assert {:async, "run_1", _} = submit(base, %{timeout_ms: 5_000})
      # a route that allows less than the run takes: the gateway stops waiting
      assert {:error, _} = submit(base, %{timeout_ms: 300})
    end

    test "while Monid says the key's first request is still running, it is sent again with the same key", %{base: base} do
      in_use = {409, %{code: 409, errorCode: "IDEMPOTENCY_KEY_IN_USE", message: "retry shortly with the same key"}, [{"retry-after", "0"}]}
      Stub.set(:submit_answers, [in_use, in_use])
      assert {:async, "run_1", _} = submit(base)
      [k1, k2, k3] = Stub.val(:submit_keys)
      assert k1 == k2 and k2 == k3
    end

    test "another 409 is a refusal, not a resend", %{base: base} do
      Stub.set(:submit_answers, [{409, %{code: 409, errorCode: "SOMETHING_ELSE", message: "no"}}])
      assert {:error, "monid_http_409: no"} = submit(base)
      assert length(Stub.val(:submit_keys)) == 1
    end

    test "a 429 waits for Retry-After and sends again", %{base: base} do
      Stub.set(:submit_answers, [{429, %{code: 429, message: "slow down"}, [{"retry-after", "1"}]}])
      started = System.monotonic_time(:millisecond)
      assert {:async, "run_1", _} = submit(base)
      assert System.monotonic_time(:millisecond) - started >= 900
      assert length(Stub.val(:submit_keys)) == 2
    end

    test "an answer larger than the gateway reads is final: not sent again", %{base: base} do
      Stub.set(:submit_answers, [{200, String.duplicate("x", 5_000)}])
      assert {:error, "monid_response_too_large: " <> _} = submit(base, %{max_inline_bytes: 1_000})
      assert length(Stub.val(:submit_keys)) == 1

      Stub.set(:run_answer, {200, String.duplicate("y", 5_000)})
      assert {:error, "monid_response_too_large: " <> _} = Monid.poll(up(base), "m", "run_1", %{}, ctx(%{max_inline_bytes: 1_000}))
    end
  end

  describe "a provider's error of any shape" do
    test "a map, a list or a string where text was expected gives a line, never a crash" do
      shapes = [
        %{"status" => "COMPLETED", "providerResponse" => %{"httpStatus" => 400, "error" => %{"message" => %{"detail" => "deep"}}}},
        %{"status" => "COMPLETED", "providerResponse" => "upstream exploded", "output" => nil},
        %{"status" => "FAILED", "providerResponse" => ["a", "list"], "reason" => %{"message" => ["x"], "code" => 7}},
        %{"status" => "FAILED", "output" => [1, 2, 3]},
        %{"status" => "BLOCKED", "reason" => %{"message" => nil, "code" => nil, "detail" => "budget"}}
      ]

      for run <- shapes, do: assert({:error, "monid_" <> _} = Monid.interpret(run))
      assert Monid.interpret(Enum.at(shapes, 2)) == {:error, "monid_failed: 7"}
      assert Monid.interpret(Enum.at(shapes, 4)) == {:error, "monid_blocked: budget"}
    end
  end

  describe "the length asked for" do
    test "duration, seconds, parameters.duration and a --dur flag in the prompt all count; the largest wins" do
      assert Monid.requested_seconds(%{"duration" => 5}) == 5
      assert Monid.requested_seconds(%{"duration" => 5, "parameters" => %{"duration" => 12}}) == 12
      assert Monid.requested_seconds(%{"prompt" => "a boat --dur 8"}) == 8.0
      assert Monid.requested_seconds(%{"content" => [%{"type" => "text", "text" => "x --duration=9"}]}) == 9.0
      assert Monid.billable(%{"prompt" => "a --dur 7", "duration" => 3}).seconds == 7.0
      assert Monid.unpriced_duration(%{"frames" => 121}) =~ "frames"
      assert Monid.unpriced_duration(%{"parameters" => %{"num_frames" => 81}}) =~ "frames"
      assert Monid.unpriced_duration(%{"prompt" => "x --frames 121"}) =~ "--frames"
      assert Monid.unpriced_duration(%{"prompt" => "a framed picture", "duration" => 5}) == nil
    end

    test "the seconds made are read wherever the output carries them; the largest counts" do
      assert Monid.measured_seconds(%{"duration" => 5}) == 5
      assert Monid.measured_seconds(%{"data" => %{"task_result" => %{"videos" => [%{"url" => "u", "duration" => "10.0"}]}}}) == 10.0
      assert Monid.measured_seconds(%{"duration" => 2, "video" => %{"video_duration" => 8}}) == 8
      assert Monid.measured_seconds(%{"duration" => "auto"}) == 0
      assert Monid.measured_seconds(nil) == 0

      run = %{
        "status" => "COMPLETED",
        "providerResponse" => %{"httpStatus" => 200},
        "output" => %{"data" => %{"videos" => [%{"url" => "https://cdn.example/v.mp4", "duration" => "10"}]}}
      }

      assert Monid.interpret(run) == {:done, [{:url, "https://cdn.example/v.mp4", nil}], %{seconds: 10.0}}
    end

    test "a per-second Monid route refuses a length past its maximum or one it cannot price", %{base: base} do
      ConfigStore.put_media(media(base))
      key = "monidkey-#{System.unique_integer([:positive])}"

      for input <- [
            %{"prompt" => "x", "parameters" => %{"duration" => 30}},
            %{"prompt" => "x --dur 30", "duration" => 5}
          ] do
        assert {:error, 400, "invalid_request", message} = Jobs.create(key, %{"model" => "m-video", "input" => input})
        assert message =~ "at most 10 seconds"
      end

      assert {:error, 400, "invalid_request", message} = Jobs.create(key, %{"model" => "m-video", "input" => %{"prompt" => "x", "frames" => 121}})
      assert message =~ "frames"
      assert Stub.val(:submit_keys) == nil
    end
  end

  describe "configuration" do
    defp raw(target) do
      %{
        "media" => %{
          "upstreams" => [%{"name" => "u", "kind" => "monid", "api_key_env" => "MONID_API_KEY"}],
          "routes" => [%{"model" => "m", "targets" => [Map.merge(%{"upstream" => "u", "model" => "bytedance#/v1/video/seedance-2.5"}, target)]}]
        }
      }
    end

    test "a monid target's model must name \"<provider>#<endpoint>\"" do
      assert_raise ArgumentError, ~r/"<provider>#<endpoint>"/, fn -> ConfigStore.normalize(raw(%{"model" => "seedance-2.5"})) end
    end

    test "max_cost_usd has at most 6 decimals" do
      assert_raise ArgumentError, ~r/at most 6 decimals/, fn -> ConfigStore.normalize(raw(%{"max_cost_usd" => 0.1234567})) end
      assert hd(hd(ConfigStore.normalize(raw(%{"max_cost_usd" => 0.123456})).media.routes).targets).max_cost_usd == 0.123456
    end
  end

  defp media(base) do
    price = %{per_job_usd: 0.0, per_output_usd: 0.0, per_input_char_usd: 0.0, per_second_usd: 0.1, variants: []}

    %{
      public_base_url: "http://gateway.test",
      poll_interval_ms: 10,
      max_output_bytes: 1_000_000,
      max_input_bytes: 1_048_576,
      max_open_jobs: 100,
      upstreams: [%{name: "monid", kind: "monid", base_url: base, api_key_env: "OMNIGATE_TEST_MONID_KEY"}],
      routes: [
        %{
          model: "m-video",
          cache_ttl_s: nil,
          timeout_s: 30,
          targets: [%{upstream: "monid", model: "alibaba#/v1/video/wan-3.0", price: price, max_seconds: 10, default_seconds: 5}]
        }
      ],
      storage: %{kind: "local", dir: Application.fetch_env!(:omnigate_control, :media_dir), url_ttl_s: 600},
      webhooks: %{retry_schedule_ms: [30], max_attempts: 2, timeout_ms: 2_000, allow_private: true, secret: "s"}
    }
  end
end
