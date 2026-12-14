defmodule SymphonyT3.MainTest do
  use ExUnit.Case, async: false

  defmodule MinimalGitHubPlug do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw_body, conn} = read_body(conn)
      %{"query" => query} = Jason.decode!(raw_body)

      payload =
        if String.contains?(query, "T3ProjectFields") do
          %{
            "data" => %{
              "node" => %{
                "__typename" => "ProjectV2",
                "id" => "PVT_main",
                "title" => "Main Test",
                "fields" => %{
                  "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil},
                  "nodes" => [
                    %{
                      "__typename" => "ProjectV2SingleSelectField",
                      "id" => "PVTSSF_1",
                      "name" => "Status",
                      "options" => [%{"id" => "opt-todo", "name" => "Todo"}]
                    }
                  ]
                }
              }
            }
          }
        else
          %{
            "data" => %{
              "node" => %{
                "__typename" => "ProjectV2",
                "id" => "PVT_main",
                "items" => %{
                  "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil},
                  "nodes" => [
                    %{
                      "id" => "PVTI_1",
                      "fieldValueByName" => %{
                        "name" => "Todo",
                        "optionId" => "opt-todo",
                        "updatedAt" => "2026-12-09T04:00:00Z",
                        "field" => %{"id" => "PVTSSF_1"}
                      },
                      "content" => %{
                        "__typename" => "Issue",
                        "id" => "I_1",
                        "number" => 1,
                        "title" => "Pipe stdin",
                        "body" => "Test stdin",
                        "url" => "https://github.com/Acme/PowerAgent/issues/1",
                        "state" => "OPEN",
                        "stateReason" => nil,
                        "createdAt" => "2026-12-09T01:00:00Z",
                        "updatedAt" => "2026-12-09T02:00:00Z",
                        "repository" => %{"nameWithOwner" => "Acme/PowerAgent"},
                        "labels" => %{"pageInfo" => %{"hasNextPage" => false}, "nodes" => []}
                      }
                    }
                  ]
                }
              }
            }
          }
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(payload))
    end
  end

  test "CLI.main/1 emits single-line JSON, reads --threads - over piped stdin, and maps exit codes" do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, server} = Bandit.start_link(plug: MinimalGitHubPlug, ip: {127, 0, 0, 1}, port: 0, startup_log: false)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    endpoint = "http://127.0.0.1:#{port}/graphql"

    dir = Path.join(System.tmp_dir!(), "t3-main-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    workflow_path = Path.join(dir, "WORKFLOW.md")

    File.write!(
      workflow_path,
      """
      ---
      t3:
        repository: Acme/PowerAgent
        project_id: PVT_main
        endpoint: #{endpoint}
        base_ref: origin/master
        states:
          dispatch: [Todo]
      ---
      Prompt for {{ issue.identifier }}
      """
    )

    stdin_json =
      Jason.encode!(%{
        "currentThreadId" => "t-self",
        "threads" => [
          %{"threadId" => "t-self", "status" => "running", "title" => "[Acme/PowerAgent#1] Self"}
        ]
      })

    cases = [
      {"help", ["--help"], nil, 0, true},
      {"missing", ["--workflow", Path.join(dir, "missing.md"), "doctor"], nil, 2, false},
      {"stdin_ok", ["--workflow", workflow_path, "plan", "--threads", "-"], stdin_json, 0, true},
      {"stdin_eof", ["--workflow", workflow_path, "plan", "--threads", "-"], "", 2, false}
    ]

    for {label, args, maybe_stdin, expected_status, expected_ok} <- cases do
      cover = Path.join(dir, "#{label}.coverdata")
      {output, status} = run_main_subprocess(args, maybe_stdin, cover)

      assert status == expected_status
      lines = output |> String.trim() |> String.split("\n")
      assert length(lines) == 1
      decoded = Jason.decode!(hd(lines))
      assert decoded["ok"] == expected_ok

      if label == "stdin_ok" do
        assert [
                 %{
                   "action" => "dispatch",
                   "tool_calls" => [
                     %{"tool" => "t3_thread_launch"},
                     %{"tool" => "link_issue"},
                     %{"tool" => "t3_thread_update"},
                     %{"tool" => "t3_thread_group", "arguments" => %{"action" => "ungroup"}},
                     %{"tool" => "t3_thread_organize", "arguments" => %{"action" => "unpin"}}
                   ]
                 }
               ] =
                 decoded["data"]["actions"]
      end

      if :cover.is_compiled(SymphonyT3.CLI) != false do
        assert :ok = :cover.import(String.to_charlist(cover))
      end
    end
  end

  defp run_main_subprocess(args, nil, cover) do
    System.cmd("mix", ["run", "--no-start", "test/support/cover_main.exs" | args],
      env: [
        {"T3_COVER_OUTPUT", cover},
        {"GITHUB_TOKEN", "test-main-token"},
        {"ERL_FLAGS", "+S 2:2"},
        {"MIX_ENV", "test"}
      ]
    )
  end

  defp run_main_subprocess(args, stdin_text, cover) when is_binary(stdin_text) do
    shell_cmd = ~s(printf "%s" "$T3_STDIN_JSON" | mix run --no-start test/support/cover_main.exs "$@")

    System.cmd("/bin/sh", ["-c", shell_cmd, "sh" | args],
      env: [
        {"T3_STDIN_JSON", stdin_text},
        {"T3_COVER_OUTPUT", cover},
        {"GITHUB_TOKEN", "test-main-token"},
        {"ERL_FLAGS", "+S 2:2"},
        {"MIX_ENV", "test"}
      ]
    )
  end
end
