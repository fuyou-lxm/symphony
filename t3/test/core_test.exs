defmodule SymphonyT3.CoreTest do
  use ExUnit.Case, async: false

  alias SymphonyT3.Core

  defmodule FakeGraphQLPlug do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, agent) do
      {:ok, raw_body, conn} = read_body(conn)

      request = %{
        headers: Map.new(conn.req_headers),
        body: Jason.decode!(raw_body)
      }

      response_spec =
        Agent.get_and_update(agent, fn state ->
          {state.responder.(request), %{state | requests: [request | state.requests]}}
        end)

      conn
      |> put_resp_content_type(Map.get(response_spec, :content_type, "application/json"), nil)
      |> send_resp(Map.get(response_spec, :status, 200), Map.fetch!(response_spec, :body))
    end
  end

  defp start_fake_server(responder) do
    {:ok, _} = Application.ensure_all_started(:bandit)
    agent = start_supervised!({Agent, fn -> %{requests: [], responder: responder} end})
    {:ok, server} = Bandit.start_link(plug: {FakeGraphQLPlug, agent}, ip: {127, 0, 0, 1}, port: 0, startup_log: false)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {"http://127.0.0.1:#{port}/graphql", agent}
  end

  test "only SymphonyT3.Core references SymphonyElixir in t3/lib" do
    lib_files = Path.wildcard(Path.expand("../lib/**/*.ex", __DIR__))
    assert lib_files != []

    referencing =
      lib_files
      |> Enum.filter(fn path ->
        content = File.read!(path)
        String.contains?(content, "SymphonyElixir")
      end)
      |> Enum.map(&Path.relative_to(&1, Path.expand("..", __DIR__)))

    assert referencing == ["lib/symphony_t3/core.ex"]
  end

  test "runtime_status confirms upstream OTP apps and orchestrator are not started" do
    assert Core.runtime_status() == %{
             symphony_started: false,
             phoenix_started: false,
             orchestrator_started: false
           }
  end

  test "load_workflow and render_prompt render Liquid templates and reject empty or broken templates" do
    dir = Path.join(System.tmp_dir!(), "t3-core-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    valid_path = Path.join(dir, "WORKFLOW.md")

    File.write!(
      valid_path,
      """
      ---
      t3:
        repository: Acme/PowerAgent
      ---
      Ref={{ issue.identifier }} Title={{ issue.title }} Attempt={{ attempt }} Created={{ issue.created_at }}
      """
    )

    assert {:ok, %{config: %{"t3" => %{"repository" => "Acme/PowerAgent"}}, prompt_template: template}} =
             Core.load_workflow(valid_path)

    assert String.contains?(template, "{{ issue.identifier }}")

    sample_issue = %{
      id: "I_1",
      number: 42,
      ref: "Acme/PowerAgent#42",
      identifier: "Acme/PowerAgent#42",
      title: "Ship V3",
      description: "Details",
      state: "Todo",
      url: "https://github.com/Acme/PowerAgent/issues/42",
      labels: ["bug"],
      project_item_id: "PVTI_1",
      issue_state: "OPEN",
      state_reason: nil,
      created_at: "2026-12-09T10:00:00Z",
      updated_at: "not-a-timestamp"
    }

    assert {:ok, rendered} = Core.render_prompt(sample_issue, attempt: 2)
    assert rendered == "Ref=Acme/PowerAgent#42 Title=Ship V3 Attempt=2 Created=2026-12-09T10:00:00Z"

    assert {:ok, rendered_default} = Core.render_prompt(Map.put(sample_issue, :created_at, nil))
    assert rendered_default == "Ref=Acme/PowerAgent#42 Title=Ship V3 Attempt= Created="

    empty_path = Path.join(dir, "EMPTY.md")
    File.write!(empty_path, "---\nt3:\n  repository: Acme/PowerAgent\n---\n   \n")
    assert {:ok, _} = Core.load_workflow(empty_path)
    assert {:error, :empty_prompt_template} = Core.render_prompt(sample_issue)

    broken_path = Path.join(dir, "BROKEN.md")
    File.write!(broken_path, "---\nt3:\n  repository: Acme/PowerAgent\n---\n{{ undefined_variable }}\n")
    assert {:ok, _} = Core.load_workflow(broken_path)
    assert {:error, {:prompt_render_error, _}} = Core.render_prompt(sample_issue)

    missing_path = Path.join(dir, "MISSING.md")
    assert {:error, {:missing_workflow_file, ^missing_path, :enoent}} = Core.load_workflow(missing_path)
    assert {:error, {:prompt_render_error, _}} = Core.render_prompt(sample_issue)

    File.rm!(broken_path)
    assert {:error, {:missing_workflow_file, ^broken_path, :enoent}} = Core.render_prompt(sample_issue)
  end

  test "graphql sends auth headers and handles json, binary bodies, errors, status codes, SSL_CERT_FILE, and transport failures" do
    {endpoint, agent} =
      start_fake_server(fn req ->
        case req.body["variables"]["mode"] do
          "ok" ->
            %{status: 200, body: Jason.encode!(%{"data" => %{"viewer" => "ok"}})}

          "text_json" ->
            %{status: 200, content_type: "text/plain", body: Jason.encode!(%{"data" => %{"plain" => true}})}

          "text_bad" ->
            %{status: 200, content_type: "text/plain", body: "not-json"}

          "json_list" ->
            %{status: 200, body: Jason.encode!([1, 2, 3])}

          "null_data" ->
            %{status: 200, body: Jason.encode!(%{"data" => nil})}

          "gql_errors" ->
            %{status: 200, body: Jason.encode!(%{"errors" => [%{"message" => "bad query"}]})}

          "http_502" ->
            %{status: 502, body: "Bad Gateway"}
        end
      end)

    orig_cert = System.get_env("SSL_CERT_FILE")

    on_exit(fn ->
      if orig_cert, do: System.put_env("SSL_CERT_FILE", orig_cert), else: System.delete_env("SSL_CERT_FILE")
    end)

    System.delete_env("SSL_CERT_FILE")
    assert {:ok, %{"viewer" => "ok"}} = Core.graphql(endpoint, "tok-123", "query Q { viewer }", %{"mode" => "ok"})

    [captured] = Agent.get(agent, & &1.requests)
    assert captured.headers["authorization"] == "Bearer tok-123"
    assert captured.headers["user-agent"] == "symphony-t3"

    System.put_env("SSL_CERT_FILE", "   ")
    assert {:ok, %{"plain" => true}} = Core.graphql(endpoint, "tok-123", "query Q { plain }", %{"mode" => "text_json"})
    assert {:error, :invalid_graphql_response} = Core.graphql(endpoint, "tok-123", "query Q", %{"mode" => "text_bad"})
    assert {:error, :invalid_graphql_response} = Core.graphql(endpoint, "tok-123", "query Q", %{"mode" => "json_list"})
    assert {:error, :invalid_graphql_response} = Core.graphql(endpoint, "tok-123", "query Q", %{"mode" => "null_data"})

    assert {:error, {:graphql_errors, [%{"message" => "bad query"}]}} =
             Core.graphql(endpoint, "tok-123", "query Q", %{"mode" => "gql_errors"})

    assert {:error, {:http_status, 502}} = Core.graphql(endpoint, "tok-123", "query Q", %{"mode" => "http_502"})

    assert {:error, {:transport_error, _}} =
             Core.graphql("http://127.0.0.1:1/graphql", "tok-123", "query Q", %{})

    System.put_env("SSL_CERT_FILE", " /nonexistent/symphony-t3-ca.pem ")

    assert {:error, {:transport_error, _}} =
             Core.graphql("https://127.0.0.1:1/graphql", "tok-123", "query Q", %{})

    assert {:error, {:transport_error, _}} = Core.graphql("notaurl", "tok-123", "query Q", %{})
  end

  test "build_connect_options resolves HTTPS/HTTP proxy, auth headers, NO_PROXY, and SSL_CERT_FILE" do
    env = fn map -> fn key -> Map.get(map, key) end end

    assert Core.build_connect_options("https://api.github.com/graphql", env.(%{})) == []

    assert Core.build_connect_options(
             "https://api.github.com/graphql",
             env.(%{"HTTPS_PROXY" => "http://127.0.0.1:7890", "SSL_CERT_FILE" => " /ca.pem "})
           ) == [
             connect_options: [
               transport_opts: [cacertfile: "/ca.pem"],
               proxy: {:http, "127.0.0.1", 7890, []}
             ]
           ]

    assert Core.build_connect_options(
             "https://api.github.com/graphql",
             env.(%{"https_proxy" => "https://user:pass@proxy.local:8443"})
           ) == [
             connect_options: [
               proxy: {:https, "proxy.local", 8443, []},
               proxy_headers: [{"proxy-authorization", "Basic " <> Base.encode64("user:pass")}]
             ]
           ]

    assert Core.build_connect_options(
             "http://127.0.0.1:4000/graphql",
             env.(%{"HTTP_PROXY" => "proxy.local:8080"})
           ) == [
             connect_options: [proxy: {:http, "proxy.local", 8080, []}]
           ]

    assert Core.build_connect_options(
             "https://api.github.com/graphql",
             env.(%{"HTTPS_PROXY" => "http://127.0.0.1:7890", "NO_PROXY" => "localhost, .github.com"})
           ) == []

    assert Core.build_connect_options(
             "https://api.github.com/graphql",
             env.(%{"HTTPS_PROXY" => "http://127.0.0.1:7890", "no_proxy" => "*"})
           ) == []

    assert Core.build_connect_options(
             "https://api.github.com/graphql",
             env.(%{"HTTPS_PROXY" => "http://127.0.0.1:7890", "NO_PROXY" => "api.github.com"})
           ) == []

    assert Core.build_connect_options(
             "https://api.github.com/graphql",
             env.(%{"HTTPS_PROXY" => "   ", "HTTP_PROXY" => "socks5://127.0.0.1:1080"})
           ) == []
  end

  test "graphql retries read-only queries on transient transport errors and never retries mutations" do
    orig_delay = Application.get_env(:symphony_t3, :graphql_retry_delay_ms)

    on_exit(fn ->
      if is_nil(orig_delay),
        do: Application.delete_env(:symphony_t3, :graphql_retry_delay_ms),
        else: Application.put_env(:symphony_t3, :graphql_retry_delay_ms, orig_delay)
    end)

    Application.put_env(:symphony_t3, :graphql_retry_delay_ms, 1)

    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen_socket)
    parent = self()

    {server, ref} =
      spawn_monitor(fn ->
        # First connection: drop socket immediately to trigger {:transport_error, "socket closed"}
        {:ok, sock1} = :gen_tcp.accept(listen_socket)
        :gen_tcp.close(sock1)
        send(parent, :dropped_first)

        # Second connection: return valid GraphQL JSON response
        {:ok, sock2} = :gen_tcp.accept(listen_socket)
        {:ok, _req} = :gen_tcp.recv(sock2, 0, 2000)
        body = Jason.encode!(%{"data" => %{"retried" => true}})

        resp =
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
            body

        :ok = :gen_tcp.send(sock2, resp)
        :gen_tcp.close(sock2)
        :gen_tcp.close(listen_socket)
      end)

    assert {:ok, %{"retried" => true}} =
             Core.graphql("http://127.0.0.1:#{port}/graphql", "tok-123", "query Q { ok }", %{})

    assert_receive :dropped_first, 1000
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}, 1000

    # Mutation must not retry when transport fails; also exercise 0ms retry delay
    Application.put_env(:symphony_t3, :graphql_retry_delay_ms, 0)

    assert {:error, {:transport_error, _}} =
             Core.graphql("http://127.0.0.1:1/graphql", "tok-123", "query Q { fail }", %{})

    assert {:error, {:transport_error, _}} =
             Core.graphql("http://127.0.0.1:1/graphql", "tok-123", "mutation M { update }", %{})
  end
end
