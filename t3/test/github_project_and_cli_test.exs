defmodule SymphonyT3.GitHubProjectAndCLITest do
  use ExUnit.Case, async: false

  alias SymphonyT3.CLI
  alias SymphonyT3.Config
  alias SymphonyT3.GitHubProject

  defmodule FakeGitHubServer do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, agent) do
      {:ok, raw_body, conn} = read_body(conn)
      %{"query" => query, "variables" => vars} = Jason.decode!(raw_body)

      {http_status, payload} =
        Agent.get_and_update(agent, fn state ->
          next_state = %{state | queries: [{query, vars} | state.queries]}
          {reply, updated_state} = handle(query, vars, next_state)
          {reply, updated_state}
        end)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(http_status, Jason.encode!(payload))
    end

    defp handle(query, vars, state) do
      cond do
        state.mode == :http_500 ->
          {{500, %{"message" => "server error"}}, state}

        state.mode == :transport_gql_error ->
          {{200, %{"errors" => [%{"message" => "rate limited"}, %{"code" => 99}]}}, state}

        String.contains?(query, "T3ProjectFields") ->
          {handle_project_fields(vars, state), state}

        String.contains?(query, "T3ProjectItems") ->
          {handle_project_items(vars, state), state}

        String.contains?(query, "T3GetIssue") ->
          {handle_get_issue(vars, state), state}

        String.contains?(query, "T3UpdateStatus") ->
          handle_update_status(vars, state)
      end
    end

    defp handle_project_fields(vars, state) do
      cond do
        state.project_missing ->
          {200, %{"data" => %{"node" => nil}}}

        state.bad_fields_cursor ->
          node = %{
            "__typename" => "ProjectV2",
            "id" => state.project_id,
            "title" => "PowerAgent Roadmap",
            "fields" => %{"pageInfo" => %{"hasNextPage" => true, "endCursor" => nil}, "nodes" => []}
          }

          {200, %{"data" => %{"node" => node}}}

        vars["after"] == nil ->
          node = %{
            "__typename" => "ProjectV2",
            "id" => state.project_id,
            "title" => "PowerAgent Roadmap",
            "fields" => %{
              "pageInfo" => %{"hasNextPage" => true, "endCursor" => "fields-p2"},
              "nodes" => [%{"__typename" => "ProjectV2Field", "id" => "PVTF_text", "name" => "Notes"}]
            }
          }

          {200, %{"data" => %{"node" => node}}}

        vars["after"] == "fields-p2" ->
          node = %{
            "__typename" => "ProjectV2",
            "id" => state.project_id,
            "title" => "PowerAgent Roadmap",
            "fields" => %{
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil},
              "nodes" => state.fields
            }
          }

          {200, %{"data" => %{"node" => node}}}
      end
    end

    defp handle_project_items(vars, state) do
      cond do
        state.project_missing ->
          {200, %{"data" => %{"node" => nil}}}

        state.bad_items_cursor ->
          node = %{
            "__typename" => "ProjectV2",
            "id" => state.project_id,
            "items" => %{"pageInfo" => %{"hasNextPage" => true, "endCursor" => ""}, "nodes" => []}
          }

          {200, %{"data" => %{"node" => node}}}

        vars["after"] == nil ->
          non_issue_nodes = [
            %{
              "id" => "PVTI_draft",
              "fieldValueByName" => %{"name" => "Todo", "optionId" => "opt-todo"},
              "content" => %{"__typename" => "DraftIssue"}
            },
            %{
              "id" => "PVTI_pr",
              "fieldValueByName" => %{"name" => "In Review", "optionId" => "opt-review"},
              "content" => %{"__typename" => "PullRequest"}
            },
            %{
              "id" => "PVTI_other_repo",
              "fieldValueByName" => %{"name" => "Todo", "optionId" => "opt-todo"},
              "content" => issue_content(999, "Other/Repo", "OPEN", "Other", false)
            },
            Enum.at(state.items, 0)
          ]

          node = %{
            "__typename" => "ProjectV2",
            "id" => state.project_id,
            "items" => %{
              "pageInfo" => %{"hasNextPage" => true, "endCursor" => "items-p2"},
              "nodes" => Enum.reject(non_issue_nodes, &is_nil/1)
            }
          }

          {200, %{"data" => %{"node" => node}}}

        vars["after"] == "items-p2" ->
          node = %{
            "__typename" => "ProjectV2",
            "id" => state.project_id,
            "items" => %{
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil},
              "nodes" => Enum.drop(state.items, 1)
            }
          }

          {200, %{"data" => %{"node" => node}}}
      end
    end

    defp handle_get_issue(vars, state) do
      if is_function(state.on_get_issue, 0), do: state.on_get_issue.()
      number = vars["number"]

      cond do
        state.mode == :gql_not_found ->
          {200,
           %{
             "data" => %{"repository" => %{"issue" => nil}},
             "errors" => [%{"type" => "NOT_FOUND", "message" => "Could not resolve issue"}]
           }}

        Map.has_key?(state.extra_repo_issues, number) ->
          {issue_node, items} = Map.fetch!(state.extra_repo_issues, number)
          respond_get_issue_pages(vars["after"], issue_node, items, state.bad_issue_items_cursor)

        true ->
          respond_from_stored_items(vars["after"], number, state)
      end
    end

    defp respond_from_stored_items(after_cursor, number, state) do
      case Enum.filter(state.items, &(get_in(&1, ["content", "number"]) == number)) do
        [] ->
          {200, %{"data" => %{"repository" => %{"issue" => nil}}}}

        matching_items ->
          issue_node = Map.fetch!(hd(matching_items), "content")
          project_items = Enum.map(matching_items, &to_issue_project_item(&1, state.project_id))
          respond_get_issue_pages(after_cursor, issue_node, project_items, state.bad_issue_items_cursor)
      end
    end

    defp to_issue_project_item(item, project_id) do
      %{
        "id" => item["id"],
        "project" => %{"id" => project_id},
        "fieldValueByName" => item["fieldValueByName"]
      }
    end

    defp respond_get_issue_pages(after_cursor, issue_node, project_items, bad_cursor?) do
      project_items_conn =
        cond do
          bad_cursor? ->
            %{"pageInfo" => %{"hasNextPage" => true, "endCursor" => nil}, "nodes" => []}

          after_cursor == nil ->
            %{
              "pageInfo" => %{"hasNextPage" => true, "endCursor" => "pi-p2"},
              "nodes" => [
                %{
                  "id" => "PVTI_unrelated_proj",
                  "project" => %{"id" => "PVT_other"},
                  "fieldValueByName" => %{"name" => "Todo", "optionId" => "opt-todo"}
                }
              ]
            }

          after_cursor == "pi-p2" ->
            %{"pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}, "nodes" => project_items}
        end

      full_issue = Map.put(issue_node, "projectItems", project_items_conn)
      {200, %{"data" => %{"repository" => %{"issue" => full_issue}}}}
    end

    defp handle_update_status(vars, state) do
      cond do
        state.mutation_nil_item ->
          reply = {200, %{"data" => %{"updateProjectV2ItemFieldValue" => %{"projectV2Item" => nil}}}}
          {reply, %{state | mutations: [vars | state.mutations]}}

        state.skip_mutation_apply ->
          reply =
            {200, %{"data" => %{"updateProjectV2ItemFieldValue" => %{"projectV2Item" => %{"id" => vars["itemId"]}}}}}

          {reply, %{state | mutations: [vars | state.mutations]}}

        true ->
          option_name = find_option_name(state.fields, vars["fieldId"], vars["optionId"])

          updated_items =
            Enum.map(state.items, &update_matching_item(&1, vars["itemId"], option_name, vars["optionId"]))

          reply =
            {200, %{"data" => %{"updateProjectV2ItemFieldValue" => %{"projectV2Item" => %{"id" => vars["itemId"]}}}}}

          {reply, %{state | items: updated_items, mutations: [vars | state.mutations]}}
      end
    end

    defp update_matching_item(item, item_id, option_name, option_id) do
      if item["id"] == item_id do
        Map.put(item, "fieldValueByName", %{"name" => option_name, "optionId" => option_id})
      else
        item
      end
    end

    defp find_option_name(fields, field_id, option_id) do
      field = Enum.find(fields, &(&1["id"] == field_id))
      option = Enum.find(field["options"], &(&1["id"] == option_id))
      option["name"]
    end

    def issue_content(number, repo_with_owner, issue_state, title, labels_truncated?) do
      %{
        "__typename" => "Issue",
        "id" => "I_#{number}",
        "number" => number,
        "title" => title,
        "body" => "Description for ##{number}",
        "url" => "https://github.com/#{repo_with_owner}/issues/#{number}",
        "state" => issue_state,
        "stateReason" => if(issue_state == "CLOSED", do: "COMPLETED", else: nil),
        "createdAt" => "2026-12-09T01:00:00Z",
        "updatedAt" => "2026-12-09T02:00:00Z",
        "repository" => %{"nameWithOwner" => repo_with_owner},
        "labels" => %{
          "pageInfo" => %{"hasNextPage" => labels_truncated?},
          "nodes" => [%{"name" => "p1"}]
        }
      }
    end
  end

  defp default_fields do
    [
      %{
        "__typename" => "ProjectV2SingleSelectField",
        "id" => "PVTSSF_status",
        "name" => "Status",
        "options" => [
          %{"id" => "opt-todo", "name" => "Todo"},
          %{"id" => "opt-progress", "name" => "In Progress"},
          %{"id" => "opt-rework", "name" => "Rework"},
          %{"id" => "opt-review", "name" => "In Review"},
          %{"id" => "opt-test", "name" => "Test"},
          %{"id" => "opt-done", "name" => "Done"}
        ]
      }
    ]
  end

  defp project_item(id, number, status_name, opts \\ []) do
    repo = Keyword.get(opts, :repo, "Acme/PowerAgent")
    issue_state = Keyword.get(opts, :issue_state, "OPEN")
    title = Keyword.get(opts, :title, "Issue #{number}")
    truncated? = Keyword.get(opts, :labels_truncated, false)

    field_val =
      if is_binary(status_name) do
        %{"name" => status_name, "optionId" => "opt-#{String.downcase(status_name)}"}
      else
        nil
      end

    %{
      "id" => id,
      "fieldValueByName" => field_val,
      "content" => FakeGitHubServer.issue_content(number, repo, issue_state, title, truncated?)
    }
  end

  setup do
    initial_state = %{
      project_id: "PVT_1",
      fields: default_fields(),
      items: [
        project_item("PVTI_20", 20, "In Progress"),
        project_item("PVTI_10", 10, "Todo", title: "Implement V3"),
        project_item("PVTI_30", 30, "Done", issue_state: "CLOSED"),
        project_item("PVTI_40", 40, nil, title: nil)
      ],
      extra_repo_issues: %{},
      mode: :normal,
      project_missing: false,
      bad_fields_cursor: false,
      bad_items_cursor: false,
      bad_issue_items_cursor: false,
      skip_mutation_apply: false,
      mutation_nil_item: false,
      on_get_issue: nil,
      queries: [],
      mutations: []
    }

    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, agent} = Agent.start_link(fn -> initial_state end)
    {:ok, server} = Bandit.start_link(plug: {FakeGitHubServer, agent}, ip: {127, 0, 0, 1}, port: 0, startup_log: false)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    endpoint = "http://127.0.0.1:#{port}/graphql"

    dir = Path.join(System.tmp_dir!(), "t3-gh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    workflow_path = Path.join(dir, "WORKFLOW.md")
    File.write!(workflow_path, workflow_markdown(endpoint))

    orig_token = System.get_env("GITHUB_TOKEN")
    System.put_env("GITHUB_TOKEN", "test-gh-token")

    on_exit(fn ->
      if orig_token, do: System.put_env("GITHUB_TOKEN", orig_token), else: System.delete_env("GITHUB_TOKEN")
      if Process.alive?(agent), do: Agent.stop(agent)
      File.rm_rf!(dir)
    end)

    {:ok, config} =
      Config.from_workflow(%{
        "t3" => %{
          "repository" => "Acme/PowerAgent",
          "project_id" => "PVT_1",
          "endpoint" => endpoint,
          "max_concurrent_agents" => 2,
          "states" => %{
            "dispatch" => ["Todo"],
            "in_progress" => ["In Progress"],
            "resume" => ["Rework"],
            "hold" => ["In Review", "Test"],
            "terminal" => ["Done"]
          }
        }
      })

    {:ok, agent: agent, endpoint: endpoint, dir: dir, workflow_path: workflow_path, config: config}
  end

  defp workflow_markdown(endpoint, extra_t3 \\ "") do
    """
    ---
    t3:
      repository: Acme/PowerAgent
      project_id: PVT_1
      endpoint: #{endpoint}
      max_concurrent_agents: 2
    #{extra_t3}  states:
        dispatch: [Todo]
        in_progress: [In Progress]
        resume: [Rework]
        hold: [In Review, Test]
        terminal: [Done]
    ---
    Execute lead skill for {{ issue.url }} ({{ issue.identifier }}) attempt={{ attempt }}
    """
  end

  test "doctor verifies paginated project fields, status_field_id, options, runtime, and failure modes", ctx do
    assert {:ok, report} = CLI.evaluate(["--workflow", ctx.workflow_path, "doctor"])
    assert report.project_id == "PVT_1"
    assert report.project_title == "PowerAgent Roadmap"
    assert report.status_field_id == "PVTSSF_status"
    assert report.status_field_name == "Status"
    assert length(report.options) == 6
    assert report.runtime == %{symphony_started: false, phoenix_started: false, orchestrator_started: false}

    by_id_cfg = %{ctx.config | status_field_id: "PVTSSF_status"}
    assert {:ok, %{status_field_id: "PVTSSF_status"}} = GitHubProject.doctor(by_id_cfg)

    missing_field_cfg = %{ctx.config | status_field_id: "PVTSSF_absent"}
    assert {:error, :ambiguous_binding, _, _} = GitHubProject.doctor(missing_field_cfg)

    Agent.update(ctx.agent, fn s ->
      [field] = s.fields
      %{s | fields: [%{field | "options" => [%{"id" => "opt-todo", "name" => "Todo"}]}]}
    end)

    assert {:error, :ambiguous_binding, msg, %{missing_states: missing}} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "doctor"])

    assert String.contains?(msg, "In Progress")
    assert "Done" in missing

    Agent.update(ctx.agent, &%{&1 | bad_fields_cursor: true})
    assert {:error, :tracker_error, _, _} = GitHubProject.doctor(ctx.config)

    Agent.update(ctx.agent, &%{&1 | bad_fields_cursor: false, project_missing: true})
    assert {:error, :not_found, _, _} = GitHubProject.doctor(ctx.config)

    orig_gh = System.get_env("GH_TOKEN")
    System.delete_env("GITHUB_TOKEN")
    System.delete_env("GH_TOKEN")
    on_exit(fn -> if orig_gh, do: System.put_env("GH_TOKEN", orig_gh) end)
    assert {:error, :invalid_config, _, _} = GitHubProject.doctor(ctx.config)
  end

  test "issues list paginates, skips non-issues and other repos, filters, sorts, and handles truncation", ctx do
    assert {:ok, open_issues} = CLI.evaluate(["issues", "list", "--workflow", ctx.workflow_path])
    assert Enum.map(open_issues, & &1.number) == [10, 20, 40]
    assert Enum.at(open_issues, 2).state == nil
    assert Enum.at(open_issues, 2).title == ""

    assert {:ok, all_issues} = CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "list", "--all"])
    assert Enum.map(all_issues, & &1.number) == [10, 20, 30, 40]

    assert {:ok, filtered} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "list", "--open", "--status", "todo,IN PROGRESS"])

    assert Enum.map(filtered, & &1.number) == [10, 20]

    Agent.update(ctx.agent, fn s ->
      %{s | items: [project_item("PVTI_50", 50, "Todo", labels_truncated: true) | s.items]}
    end)

    assert {:error, :tracker_error, _, %{number: 50}} = GitHubProject.list_issues(ctx.config)

    Agent.update(ctx.agent, &%{&1 | bad_items_cursor: true})
    assert {:error, :tracker_error, _, _} = GitHubProject.list_issues(ctx.config)

    Agent.update(ctx.agent, &%{&1 | bad_items_cursor: false, project_missing: true})
    assert {:error, :not_found, _, _} = GitHubProject.list_issues(ctx.config)
  end

  test "issues get handles found, wrong repo, not in project, ambiguous items, and GraphQL errors", ctx do
    assert {:ok, issue} = CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "get", "acme/poweragent#10"])
    assert issue.ref == "Acme/PowerAgent#10"
    assert issue.identifier == "Acme/PowerAgent#10"
    assert issue.state == "Todo"
    assert issue.project_item_id == "PVTI_10"

    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "get", "bad-ref"])

    assert {:error, :not_found, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "get", "other/repo#10"])

    assert {:error, :not_found, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "get", "Acme/PowerAgent#404"])

    Agent.update(ctx.agent, fn s ->
      unattached = {FakeGitHubServer.issue_content(77, "Acme/PowerAgent", "OPEN", "Orphan", false), []}

      ambiguous_items = [
        %{"id" => "PVTI_88a", "project" => %{"id" => "PVT_1"}, "fieldValueByName" => %{"name" => "Todo"}},
        %{"id" => "PVTI_88b", "project" => %{"id" => "PVT_1"}, "fieldValueByName" => %{"name" => "Todo"}}
      ]

      ambiguous = {FakeGitHubServer.issue_content(88, "Acme/PowerAgent", "OPEN", "Dup", false), ambiguous_items}
      %{s | extra_repo_issues: %{77 => unattached, 88 => ambiguous}}
    end)

    assert {:error, :not_found, _, _} = GitHubProject.get_issue(ctx.config, "Acme/PowerAgent#77")
    assert {:error, :ambiguous_binding, _, %{count: 2}} = GitHubProject.get_issue(ctx.config, "Acme/PowerAgent#88")

    Agent.update(ctx.agent, &%{&1 | bad_issue_items_cursor: true})
    assert {:error, :tracker_error, _, _} = GitHubProject.get_issue(ctx.config, "Acme/PowerAgent#10")

    Agent.update(ctx.agent, &%{&1 | bad_issue_items_cursor: false, mode: :gql_not_found})
    assert {:error, :not_found, _, _} = GitHubProject.get_issue(ctx.config, "Acme/PowerAgent#10")

    Agent.update(ctx.agent, &%{&1 | mode: :transport_gql_error})
    assert {:error, :tracker_error, _, _} = GitHubProject.get_issue(ctx.config, "Acme/PowerAgent#10")

    Agent.update(ctx.agent, &%{&1 | mode: :http_500})
    assert {:error, :tracker_error, _, %{status: 500}} = GitHubProject.get_issue(ctx.config, "Acme/PowerAgent#10")

    broken_cfg = %{ctx.config | endpoint: "http://127.0.0.1:1/graphql"}
    assert {:error, :tracker_error, _, _} = GitHubProject.get_issue(broken_cfg, "Acme/PowerAgent#10")
  end

  test "issue status enforces read-before-write, idempotency, conflict, closed guard, and readback verification", ctx do
    assert {:ok, %{ref: "Acme/PowerAgent#10", from: "Todo", to: "In Progress", status: "In Progress", changed: true}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#10",
               "--from",
               "todo",
               "--to",
               "in progress"
             ])

    assert length(Agent.get(ctx.agent, & &1.mutations)) == 1

    assert {:ok, %{changed: false, status: "In Progress"}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#10",
               "--from",
               "Todo",
               "--to",
               "In Progress"
             ])

    assert length(Agent.get(ctx.agent, & &1.mutations)) == 1

    assert {:error, :state_conflict, _, %{current: "In Progress", expected_from: "Todo", to: "In Review"}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#10",
               "--from",
               "Todo",
               "--to",
               "In Review"
             ])

    assert {:error, :state_conflict, _, %{current: nil, expected_from: "Todo", to: "In Progress"}} =
             GitHubProject.set_status(ctx.config, "Acme/PowerAgent#40", "Todo", "In Progress")

    assert {:error, :issue_closed, _, _} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#30",
               "--from",
               "Done",
               "--to",
               "Todo"
             ])

    assert {:error, :transition_not_allowed, _, _} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#10",
               "--from",
               "In Progress",
               "--to",
               "Nonexistent"
             ])

    Agent.update(ctx.agent, &%{&1 | skip_mutation_apply: true})

    assert {:error, :readback_mismatch, _, %{expected: "In Review", actual: "In Progress"}} =
             GitHubProject.set_status(ctx.config, "Acme/PowerAgent#10", "In Progress", "In Review")

    Agent.update(ctx.agent, &%{&1 | skip_mutation_apply: false, mutation_nil_item: true})

    assert {:error, :tracker_error, _, _} =
             GitHubProject.set_status(ctx.config, "Acme/PowerAgent#10", "In Progress", "In Review")

    Agent.update(ctx.agent, fn s ->
      [field] = s.fields
      %{s | mutation_nil_item: false, fields: [%{field | "options" => []}]}
    end)

    assert {:error, :ambiguous_binding, _, _} =
             GitHubProject.set_status(ctx.config, "Acme/PowerAgent#10", "In Progress", "In Review")
  end

  test "plan command computes deterministic actions end-to-end and prompt renders with attempt", ctx do
    threads_path = Path.join(ctx.dir, "threads.json")

    File.write!(
      threads_path,
      Jason.encode!([
        %{"thread_id" => "t-30", "status" => "idle", "title" => "[Acme/PowerAgent#30] Old closed work"},
        %{"thread_id" => "t-20", "status" => "running", "issue_ref" => "Acme/PowerAgent#20"}
      ])
    )

    assert {:ok, plan} = CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads", threads_path])

    assert plan.actions == [
             %{action: "release", issue_ref: "Acme/PowerAgent#30", thread_id: "t-30", reason: "issue_closed"},
             %{
               action: "dispatch",
               issue_ref: "Acme/PowerAgent#10",
               title: "[Acme/PowerAgent#10] Implement V3",
               url: "https://github.com/Acme/PowerAgent/issues/10",
               status: "Todo",
               client_request_id: "Acme/PowerAgent#10"
             }
           ]

    assert {:ok, %{ref: "Acme/PowerAgent#10", attempt: nil, prompt: prompt_first}} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "prompt", "Acme/PowerAgent#10"])

    assert String.contains?(prompt_first, "https://github.com/Acme/PowerAgent/issues/10")

    assert {:ok, %{ref: "Acme/PowerAgent#10", attempt: 3, prompt: prompt_retry}} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "prompt", "Acme/PowerAgent#10", "--attempt", "3"])

    assert String.contains?(prompt_retry, "attempt=3")
  end

  test "CLI validates usage, invalid workflows, invalid threads files, prompt template errors, logger, and exit codes",
       ctx do
    assert {:ok, %{name: "symphony-t3"}} = CLI.evaluate(["--help"])
    assert {:ok, {:ok, %{config: %{type: :standard_error}}}} = {:ok, :logger.get_handler_config(:default)}

    assert {:error, :usage, _, _} = CLI.evaluate([])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", "   ", "doctor"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", ctx.workflow_path, "unknown"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "list", "--bad"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "list", "--open", "--all"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "list", "--no-open"])

    assert {:error, :usage, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "list", "--status", "Todo,"])

    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", ctx.workflow_path, "plan"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--bad"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads", "  "])

    assert {:error, :usage, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "prompt", "Acme/PowerAgent#10", "--bad"])

    assert {:error, :usage, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "prompt", "Acme/PowerAgent#10", "--attempt", "0"])

    assert {:error, :usage, _, _} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "prompt",
               "Acme/PowerAgent#10",
               "--attempt",
               "1",
               "--attempt",
               "2"
             ])

    assert {:error, :usage, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "issue", "status", "Acme/PowerAgent#10"])

    assert {:error, :usage, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "issue", "status", "Acme/PowerAgent#10", "--bad"])

    assert {:error, :usage, _, _} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#10",
               "--from",
               " ",
               "--to",
               "Done"
             ])

    assert {:error, :invalid_threads, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads", Path.join(ctx.dir, "missing.json")])

    bad_json = Path.join(ctx.dir, "bad.json")
    File.write!(bad_json, "{not-json")

    assert {:error, :invalid_threads, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads", bad_json])

    assert {:error, :invalid_config, _, _} =
             CLI.evaluate(["--workflow", Path.join(ctx.dir, "missing.md"), "doctor"])

    non_map_wf = Path.join(ctx.dir, "non_map.md")
    File.write!(non_map_wf, "---\n- item\n---\nPrompt\n")
    assert {:error, :invalid_config, _, _} = CLI.evaluate(["--workflow", non_map_wf, "doctor"])

    empty_prompt_wf = Path.join(ctx.dir, "empty_prompt.md")

    File.write!(
      empty_prompt_wf,
      "---\nt3:\n  repository: Acme/PowerAgent\n  project_id: PVT_1\n  endpoint: #{ctx.endpoint}\n  states:\n    dispatch: [Todo]\n---\n   \n"
    )

    assert {:error, :invalid_config, _, _} =
             CLI.evaluate(["--workflow", empty_prompt_wf, "prompt", "Acme/PowerAgent#10"])

    bad_liquid_wf = Path.join(ctx.dir, "bad_liquid.md")

    File.write!(
      bad_liquid_wf,
      "---\nt3:\n  repository: Acme/PowerAgent\n  project_id: PVT_1\n  endpoint: #{ctx.endpoint}\n  states:\n    dispatch: [Todo]\n---\n{{ missing_var }}\n"
    )

    assert {:error, :invalid_config, _, _} =
             CLI.evaluate(["--workflow", bad_liquid_wf, "prompt", "Acme/PowerAgent#10"])

    ephemeral_wf = Path.join(ctx.dir, "ephemeral.md")
    File.write!(ephemeral_wf, workflow_markdown(ctx.endpoint))
    Agent.update(ctx.agent, &%{&1 | on_get_issue: fn -> File.rm_rf!(ephemeral_wf) end})

    assert {:error, :invalid_config, _, _} =
             CLI.evaluate(["--workflow", ephemeral_wf, "prompt", "Acme/PowerAgent#10"])

    assert CLI.exit_code(:tracker_error) == 1
    assert CLI.exit_code(:readback_mismatch) == 1
    assert CLI.exit_code(:internal) == 1
    assert CLI.exit_code(:usage) == 2
    assert CLI.exit_code(:invalid_config) == 2
    assert CLI.exit_code(:invalid_threads) == 2
    assert CLI.exit_code(:state_conflict) == 3
    assert CLI.exit_code(:not_found) == 4
    assert CLI.exit_code(:transition_not_allowed) == 5
    assert CLI.exit_code(:issue_closed) == 5
    assert CLI.exit_code(:ambiguous_binding) == 6
  end
end
