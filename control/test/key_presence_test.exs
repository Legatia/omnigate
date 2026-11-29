defmodule OmnigateControl.KeyPresenceTest do
  # Which provider keys the data planes lack: their reports, and what the
  # dashboard and the admin API say of each upstream's key.
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias OmnigateControl.{ConfigStore, KeyPresence, Router}

  @admin "test-admin-token-0123456789"
  @internal "test-internal-token"

  setup do
    original = :persistent_term.get({ConfigStore, :config})
    previous_token = System.get_env("OMNIGATE_INTERNAL_TOKEN")
    System.put_env("OMNIGATE_INTERNAL_TOKEN", @internal)

    on_exit(fn ->
      :persistent_term.put({ConfigStore, :config}, original)
      System.delete_env("OMNIGATE_TEST_KP_SET")
      System.delete_env("OMNIGATE_TEST_KP_MEDIA")
      if previous_token, do: System.put_env("OMNIGATE_INTERNAL_TOKEN", previous_token), else: System.delete_env("OMNIGATE_INTERNAL_TOKEN")
    end)

    server = :"key_presence_#{System.unique_integer([:positive])}"
    start_supervised!({KeyPresence, name: server})
    {:ok, server: server, original: original}
  end

  describe "the reports" do
    test "per name, how many of the data planes heard from lack it", %{server: s} do
      assert KeyPresence.summary(0, s) == %{reporting: 0, missing: %{}}
      assert :ok = KeyPresence.report("dp1", "ANTHROPIC_API_KEY,XAI_API_KEY", 0, s)
      assert :ok = KeyPresence.report("dp2", "XAI_API_KEY", 10, s)
      assert :ok = KeyPresence.report("dp3", "", 20, s)
      summary = KeyPresence.summary(30, s)
      assert summary == %{reporting: 3, missing: %{"ANTHROPIC_API_KEY" => 1, "XAI_API_KEY" => 2}}

      assert KeyPresence.state("XAI_API_KEY", summary) == %{state: "missing", missing_on: 2, data_planes: 3}
      assert KeyPresence.state("OPENAI_API_KEY", summary) == %{state: "set", data_planes: 3}
      assert KeyPresence.state("OPENAI_API_KEY", KeyPresence.summary(0, :no_such_server)) == %{state: "not reported"}

      # a data plane's new report replaces its last
      assert :ok = KeyPresence.report("dp1", "", 40, s)
      assert KeyPresence.summary(50, s).missing == %{"XAI_API_KEY" => 1}
    end

    test "a data plane not heard from for a minute is forgotten", %{server: s} do
      :ok = KeyPresence.report("old", "XAI_API_KEY", 0, s)
      :ok = KeyPresence.report("new", "", 50_000, s)
      assert KeyPresence.summary(55_000, s).reporting == 2
      assert KeyPresence.summary(61_000, s) == %{reporting: 1, missing: %{}}
    end

    test "what makes no sense is not kept", %{server: s} do
      assert {:error, _} = KeyPresence.report("", "X", 0, s)
      assert {:error, _} = KeyPresence.report("bad instance!", "X", 0, s)
      assert {:error, _} = KeyPresence.report("dp", nil, 0, s)
      assert {:error, _} = KeyPresence.report("dp", String.duplicate("A,", 40_000), 0, s)
      # names that are not variable names are left out of a report
      assert :ok = KeyPresence.report("dp", "GOOD_KEY,<script>,#{String.duplicate("L", 200)},", 0, s)
      assert KeyPresence.summary(1, s).missing == %{"GOOD_KEY" => 1}
    end

    test "at most 64 data planes", %{server: s} do
      for i <- 1..64, do: assert(:ok = KeyPresence.report("dp#{i}", "", 0, s))
      assert {:error, "too many data planes"} = KeyPresence.report("dp65", "", 0, s)
      assert :ok = KeyPresence.report("dp1", "X", 1, s)
    end
  end

  describe "through the router" do
    defp request(method, path, headers) do
      conn = Enum.reduce(headers, conn(method, path), fn {k, v}, c -> put_req_header(c, k, v) end)
      conn = Router.call(conn, Router.init([]))
      {conn.status, JSON.decode!(conn.resp_body), conn}
    end

    test "a data plane's poll reports its missing keys; the overview names each variable and its state, never a value", %{original: original} do
      System.put_env("OMNIGATE_TEST_KP_SET", "value-that-must-not-appear")
      System.delete_env("OMNIGATE_TEST_KP_MEDIA")

      upstreams = [
        %{
          name: "kp-set",
          kind: "openai",
          base_url: "https://set.example",
          api_key_env: "OMNIGATE_TEST_KP_SET",
          timeout_ms: 0,
          v1_path: "/api/v1",
          privacy_store_flag: nil,
          unwatermarked: false,
          attestation: nil
        },
        %{
          name: "kp-unset",
          kind: "openai",
          base_url: "https://unset.example",
          api_key_env: "OMNIGATE_TEST_KP_UNSET",
          timeout_ms: 5000,
          v1_path: nil,
          privacy_store_flag: true,
          unwatermarked: true,
          attestation: nil
        }
      ]

      media = %{original.media | upstreams: [%{name: "kp-media", kind: "replicate", base_url: "https://media.example", api_key_env: "OMNIGATE_TEST_KP_MEDIA"}]}

      :persistent_term.put({ConfigStore, :config}, %{original | upstreams: upstreams, media: media})

      instance = "kp#{System.unique_integer([:positive])}"

      {200, _, _} =
        request(:get, "/internal/config", [
          {"x-omnigate-internal", @internal},
          {"x-omnigate-instance", instance},
          {"x-omnigate-keys-missing", "OMNIGATE_TEST_KP_UNSET"}
        ])

      {200, o, conn} = request(:get, "/admin/overview", [{"authorization", "Bearer " <> @admin}])
      [set, unset] = o["config"]["upstreams"]
      assert %{"name" => "kp-set", "api_key_env" => "OMNIGATE_TEST_KP_SET", "key" => %{"state" => "set"}, "v1_path" => "/api/v1"} = set

      assert %{
               "name" => "kp-unset",
               "key" => %{"state" => "missing", "missing_on" => 1},
               "timeout_ms" => 5000,
               "unwatermarked" => true,
               "privacy_store_flag" => true,
               "attested" => false
             } = unset

      assert [%{"name" => "kp-media", "api_key_env" => "OMNIGATE_TEST_KP_MEDIA", "key" => %{"state" => "missing"}}] = o["config"]["media"]["upstreams"]
      refute conn.resp_body =~ "value-that-must-not-appear"

      # the dashboard says it too, above the tables
      cookie = OmnigateControl.AdminAuth.issue_session()
      {200, html} = dashboard(cookie)
      assert html =~ "Not set in the data plane's environment: OMNIGATE_TEST_KP_UNSET"
      assert html =~ "Not set in the control plane's environment: OMNIGATE_TEST_KP_MEDIA"
      assert html =~ "path /api/v1"
      assert html =~ "timeout 5000 ms, unwatermarked, store:false sent"
      refute html =~ "value-that-must-not-appear"

      # the media key set: that warning goes
      System.put_env("OMNIGATE_TEST_KP_MEDIA", "another-value")
      {200, html} = dashboard(cookie)
      refute html =~ "Not set in the control plane"
      refute html =~ "another-value"
    end
  end

  defp dashboard(session) do
    conn = conn(:get, "/") |> put_req_header("cookie", OmnigateControl.AdminAuth.cookie_name() <> "=" <> session) |> Router.call(Router.init([]))
    {conn.status, conn.resp_body}
  end
end
