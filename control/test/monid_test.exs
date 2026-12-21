defmodule OmnigateControl.MonidTest do
  @moduledoc """
  The Monid adapter's pure parts: which endpoint a model names, the body
  that is sent, how a run is read, where the file is found, and the
  configuration. The HTTP exchange is covered by tools/e2e.py against
  tools/mock_media.py. None of this has met the real service.
  """
  use ExUnit.Case, async: true

  alias OmnigateControl.ConfigStore
  alias OmnigateControl.Jobs.Adapter
  alias OmnigateControl.Jobs.Adapters.Monid

  describe "which endpoint" do
    test "a model is \"<provider>#<endpoint>\"" do
      assert Monid.endpoint("bytedance#/v1/video/seedance-2.5") == {"bytedance", "/v1/video/seedance-2.5"}
      assert Monid.endpoint("exa#search") == {"exa", "search"}
      # only the first # splits
      assert Monid.endpoint("p#a#b") == {"p", "a#b"}
      for bad <- ["seedance", "#search", "exa#", "", nil], do: assert(Monid.endpoint(bad) == nil)
    end

    test "a model without a provider fails the attempt before anything is sent" do
      assert {:error, "monid_bad_model: " <> _} = Monid.submit(%{base_url: "http://127.0.0.1:9"}, "seedance", %{}, %{api_key: "k"})
    end

    test "the kind is known, takes a duration and has a default base URL" do
      assert Adapter.for_kind("monid") == Monid
      assert "monid" in Adapter.kinds()
      assert Adapter.takes_duration?("monid")
    end
  end

  describe "what is sent" do
    test "the input is the run's body; the job is tagged, and maxCost is sent when the target has one" do
      input = %{"prompt" => "a boat", "duration" => 5}
      body = Monid.request_body("kling", "/v1/video/kling-4.0", input, %{job_id: "job_1", max_cost_usd: 1.5})

      assert body == %{
               "provider" => "kling",
               "endpoint" => "/v1/video/kling-4.0",
               "input" => %{"body" => input},
               "maxCost" => 1.5,
               "tag" => "omnigate:job_1"
             }

      refute Map.has_key?(Monid.request_body("kling", "/x", input, %{}), "maxCost")
      refute Map.has_key?(Monid.request_body("kling", "/x", input, %{}), "tag")
    end

    test "for ByteDance a prompt and an image become Seedance's content list" do
      input = %{"prompt" => "paper boat", "image" => "https://img.example/a.png", "duration" => 5, "resolution" => "720p"}
      %{"input" => %{"body" => body}} = Monid.request_body("bytedance", "/v1/video/seedance-2.5", input, %{})

      assert body == %{
               "content" => [
                 %{"type" => "text", "text" => "paper boat"},
                 %{"type" => "image_url", "image_url" => %{"url" => "https://img.example/a.png"}}
               ],
               "duration" => 5,
               "resolution" => "720p"
             }

      # a content list the client wrote is sent as it is
      own = %{"content" => [%{"type" => "text", "text" => "x"}], "prompt" => "ignored here"}
      assert %{"input" => %{"body" => ^own}} = Monid.request_body("bytedance", "/v1/video/seedance-2.5", own, %{})
      # other providers get the input unchanged
      assert %{"input" => %{"body" => ^input}} = Monid.request_body("alibaba", "/v1/video/wan-3.0", input, %{})
    end

    test "the idempotency key is stable for a job and attempt, and differs between them" do
      a = Monid.idempotency_key(%{job_id: "job_1", attempt: 0})
      assert a == Monid.idempotency_key(%{job_id: "job_1", attempt: 0})
      assert a != Monid.idempotency_key(%{job_id: "job_1", attempt: 1})
      assert a != Monid.idempotency_key(%{job_id: "job_2", attempt: 0})
      assert a =~ ~r/\Aog-[0-9a-f]{48}\z/
    end

    test "billable: text in the prompt and in a content list, and the duration asked for" do
      assert Monid.billable(%{"prompt" => "abcd", "duration" => 6}) == %{chars: 4, seconds: 6}
      assert Monid.billable(%{"content" => [%{"type" => "text", "text" => "abc"}], "duration" => "auto"}) == %{chars: 3, seconds: 0}
    end
  end

  describe "a run" do
    test "a run that is not final is pending" do
      for s <- ~w(READY RUNNING STOPPING), do: assert(Monid.interpret(%{"status" => s}) == :pending)
    end

    test "ByteDance's task answer: the video at content.video_url, with its duration" do
      run = %{
        "status" => "COMPLETED",
        "providerResponse" => %{"httpStatus" => 200},
        "output" => %{"id" => "cgt-1", "status" => "succeeded", "duration" => 5, "content" => %{"video_url" => "https://cdn.example/v.mp4"}}
      }

      assert Monid.interpret(run) == {:done, [{:url, "https://cdn.example/v.mp4", nil}], %{seconds: 5}}
    end

    test "artifact links come first, an expired one is skipped, and they carry their content type" do
      output = %{
        "audio" => %{"download_link" => "https://files.monid.example/a.mp3", "content_type" => "audio/mpeg"},
        "old" => %{"download_link" => "https://files.monid.example/old.mp3", "expired" => true},
        "video_url" => "https://cdn.example/not-this.mp4"
      }

      assert Monid.media(output) == [{:url, "https://files.monid.example/a.mp3", "audio/mpeg"}]
    end

    test "without artifacts or a video_url, any url is taken; links that are not http(s) never are" do
      assert Monid.media(%{"video" => %{"url" => "https://x.example/v.mp4"}}) == [{:url, "https://x.example/v.mp4", nil}]
      assert Monid.media(%{"video" => %{"url" => "file:///etc/passwd"}, "image_url" => "https://in.example/ref.png"}) == []
      assert Monid.media(nil) == []
    end

    test "a completed run without a file fails" do
      assert {:error, "monid_no_media: " <> _} =
               Monid.interpret(%{"status" => "COMPLETED", "providerResponse" => %{"httpStatus" => 200}, "output" => %{"items" => []}})
    end

    test "a provider error behind Monid fails with its status and message" do
      run = %{"status" => "COMPLETED", "providerResponse" => %{"httpStatus" => 400, "error" => %{"message" => "prompt refused"}}, "output" => nil}
      assert Monid.interpret(run) == {:error, "monid_provider_http_400: prompt refused"}
    end

    test "failed, blocked, stopped and timed-out runs fail with Monid's reason" do
      assert Monid.interpret(%{"status" => "BLOCKED", "reason" => %{"code" => "BUDGET", "message" => "workspace budget reached"}}) ==
               {:error, "monid_blocked: workspace budget reached"}

      assert Monid.interpret(%{"status" => "FAILED", "reason" => "infrastructure"}) == {:error, "monid_failed: infrastructure"}
      assert Monid.interpret(%{"status" => "STOPPED"}) == {:error, "monid_stopped: no detail"}
      assert Monid.interpret(%{"status" => "TIMED_OUT"}) == {:error, "monid_timed_out: no detail"}
      # a status Monid may add later: still under way; the route's timeout ends it and the run is stopped
      assert Monid.interpret(%{"status" => "WEIRD"}) == :pending
    end
  end

  describe "configuration" do
    defp raw(target, upstream \\ %{}) do
      %{
        "media" => %{
          "upstreams" => [Map.merge(%{"name" => "u", "kind" => "monid", "api_key_env" => "MONID_API_KEY"}, upstream)],
          "routes" => [%{"model" => "m", "targets" => [Map.merge(%{"upstream" => "u", "model" => "bytedance#/v1/video/seedance-2.5"}, target)]}]
        }
      }
    end

    test "the base URL has a default; max_cost_usd is carried to the target" do
      config = ConfigStore.normalize(raw(%{"max_cost_usd" => 2}))
      assert hd(config.media.upstreams).base_url == "https://api.monid.ai"
      assert hd(hd(config.media.routes).targets).max_cost_usd == 2
      refute Map.has_key?(hd(hd(ConfigStore.normalize(raw(%{})).media.routes).targets), :max_cost_usd)
    end

    test "max_cost_usd must be a positive number, and only on a monid target" do
      for bad <- [0, -1, "2", nil, true],
          do: assert_raise(ArgumentError, ~r/"max_cost_usd" is a number/, fn -> ConfigStore.normalize(raw(%{"max_cost_usd" => bad})) end)

      assert_raise ArgumentError, ~r/"max_cost_usd" is a setting of monid targets/, fn ->
        ConfigStore.normalize(raw(%{"max_cost_usd" => 1}, %{"kind" => "fal", "base_url" => "http://x"}))
      end
    end
  end
end
