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
        state.project_missing or state.items_project_missing ->
          {200, %{"data" => %{"node" => nil}}}

        state.bad_items_cursor ->
          node = %{
            "__typename" => "ProjectV2",
            "id" => state.project_id,
            "items" => %{"pageInfo" => %{"hasNextPage" => true, "endCursor" => ""}, "nodes" => []}
          }

          {200, %{"data" => %{"node" => node}}}

        vars["after"] == nil ->
          first_item =
            case Enum.at(state.items, 0) do
              nil -> nil
              item -> apply_field_name_filter(item, vars["statusFieldName"], state.fields)
            end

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
            first_item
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
          rest_items =
            state.items
            |> Enum.drop(1)
            |> Enum.map(&apply_field_name_filter(&1, vars["statusFieldName"], state.fields))

          node = %{
            "__typename" => "ProjectV2",
            "id" => state.project_id,
            "items" => %{
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil},
              "nodes" => rest_items
            }
          }

          {200, %{"data" => %{"node" => node}}}
      end
    end

    defp apply_field_name_filter(item, queried_name, fields) do
      if Enum.any?(fields, &(&1["name"] == queried_name)) do
        item
      else
        Map.put(item, "fieldValueByName", nil)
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
          respond_from_stored_items(vars["after"], vars["statusFieldName"], number, state)
      end
    end

    defp respond_from_stored_items(after_cursor, queried_name, number, state) do
      case Enum.filter(state.items, &(get_in(&1, ["content", "number"]) == number)) do
        [] ->
          {200, %{"data" => %{"repository" => %{"issue" => nil}}}}

        matching_items ->
          issue_node = Map.fetch!(hd(matching_items), "content")

          project_items =
            matching_items
            |> Enum.map(&apply_field_name_filter(&1, queried_name, state.fields))
            |> Enum.map(&to_issue_project_item(&1, state.project_id))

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
            Enum.map(
              state.items,
              &update_matching_item(&1, vars["itemId"], vars["fieldId"], option_name, vars["optionId"])
            )

          reply =
            {200, %{"data" => %{"updateProjectV2ItemFieldValue" => %{"projectV2Item" => %{"id" => vars["itemId"]}}}}}

          {reply, %{state | items: updated_items, mutations: [vars | state.mutations]}}
      end
    end

    defp update_matching_item(item, item_id, field_id, option_name, option_id) do
      if item["id"] == item_id do
        Map.put(item, "fieldValueByName", %{
          "name" => option_name,
          "optionId" => option_id,
          "updatedAt" => "2026-12-09T12:00:00Z",
          "field" => %{"id" => field_id}
        })
      else
        item
      end
    end

    defp find_option_name(fields, field_id, option_id) do
      field = Enum.find(fields, &(&1["id"] == field_id))
      option = Enum.find(field["options"], &(&1["id"] == option_id))
      option["name"]
    end

    def issue_content(number, repo_with_owner, issue_state, title, labels_truncated?, assignees \\ []) do
      base = %{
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

      case assignees do
        :omit ->
          base

        list when is_list(list) ->
          nodes =
            Enum.map(list, fn
              login when is_binary(login) -> %{"login" => login}
              raw -> raw
            end)

          Map.put(base, "assignees", %{"nodes" => nodes})
      end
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
    field_id = Keyword.get(opts, :field_id, "PVTSSF_status")
    status_updated_at = Keyword.get(opts, :status_updated_at, "2026-12-09T03:00:00Z")
    assignees = Keyword.get(opts, :assignees, [])

    field_val =
      if is_binary(status_name) do
        %{
          "name" => status_name,
          "optionId" => "opt-#{String.downcase(status_name)}",
          "updatedAt" => status_updated_at,
          "field" => %{"id" => field_id}
        }
      else
        nil
      end

    %{
      "id" => id,
      "fieldValueByName" => field_val,
      "content" => FakeGitHubServer.issue_content(number, repo, issue_state, title, truncated?, assignees)
    }
  end

  setup do
    initial_state = %{
      project_id: "PVT_1",
      fields: default_fields(),
      items: [
        project_item("PVTI_20", 20, "In Progress", assignees: ["teammate"]),
        project_item("PVTI_10", 10, "Todo",
          title: "Implement V3",
          assignees: ["fuyou-lxm", %{"login" => "  "}, nil, %{}, %{"login" => "roadray1999"}]
        ),
        project_item("PVTI_30", 30, "Done", issue_state: "CLOSED", assignees: []),
        project_item("PVTI_40", 40, nil, title: nil, assignees: :omit)
      ],
      extra_repo_issues: %{},
      mode: :normal,
      project_missing: false,
      items_project_missing: false,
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
    agent = start_supervised!({Agent, fn -> initial_state end})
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

  defp workflow_markdown(endpoint) do
    """
    ---
    t3:
      repository: Acme/PowerAgent
      project_id: PVT_1
      endpoint: #{endpoint}
      max_concurrent_agents: 2
      states:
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
    assert report.t3_project_id == nil
    assert report.thread_title_prefix == nil
    assert report.assignees == nil
    assert report.status_field_id == "PVTSSF_status"
    assert report.status_field_name == "Status"
    assert length(report.options) == 6
    assert report.runtime == %{symphony_started: false, phoenix_started: false, orchestrator_started: false}

    by_id_cfg = %{
      ctx.config
      | status_field_id: "PVTSSF_status",
        t3_project_id: "proj-komp",
        thread_title_prefix: "K",
        assignees: ["fuyou-lxm"]
    }

    assert {:ok,
            %{
              status_field_id: "PVTSSF_status",
              t3_project_id: "proj-komp",
              thread_title_prefix: "K",
              assignees: ["fuyou-lxm"]
            }} = GitHubProject.doctor(by_id_cfg)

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
    assert Enum.at(open_issues, 0).assignees == ["fuyou-lxm", "roadray1999"]
    assert Enum.at(open_issues, 1).assignees == ["teammate"]
    assert Enum.at(open_issues, 2).assignees == []
    assert Enum.at(open_issues, 2).state == nil
    assert Enum.at(open_issues, 2).title == ""

    recorded_queries = Agent.get(ctx.agent, & &1.queries)

    assert Enum.any?(recorded_queries, fn {q, _} ->
             String.contains?(q, "T3ProjectItems") and String.contains?(q, "assignees(first: 20)")
           end)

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

    Agent.update(ctx.agent, &%{&1 | bad_items_cursor: false, items_project_missing: true})
    assert {:error, :not_found, _, _} = GitHubProject.list_issues(ctx.config)

    Agent.update(ctx.agent, fn s ->
      %{
        s
        | items_project_missing: false,
          items: [project_item("PVTI_10_dup", 10, "Todo"), project_item("PVTI_10", 10, "Todo")]
      }
    end)

    assert {:error, :ambiguous_binding, _, %{ref: "Acme/PowerAgent#10"}} = GitHubProject.list_issues(ctx.config)
  end

  test "status_field_id resolves renamed fields across list, get, and set_status, and fails loudly when missing", ctx do
    Agent.update(ctx.agent, fn s ->
      [field] = s.fields
      %{s | fields: [%{field | "name" => "Stage"}]}
    end)

    assert {:error, :ambiguous_binding, _, _} = GitHubProject.list_issues(ctx.config)
    assert {:error, :ambiguous_binding, _, _} = GitHubProject.get_issue(ctx.config, "Acme/PowerAgent#10")

    by_id_cfg = %{ctx.config | status_field_id: "PVTSSF_status"}
    assert {:ok, listed} = GitHubProject.list_issues(by_id_cfg)
    assert Enum.find(listed, &(&1.number == 10)).state == "Todo"
    assert Enum.find(listed, &(&1.number == 10)).status_updated_at == "2026-12-09T03:00:00Z"

    assert {:ok, fetched} = GitHubProject.get_issue(by_id_cfg, "Acme/PowerAgent#10")
    assert fetched.state == "Todo"

    assert {:ok, %{changed: true, status: "In Progress"}} =
             GitHubProject.set_status(by_id_cfg, "Acme/PowerAgent#10", "Todo", "In Progress")

    Agent.update(ctx.agent, fn s ->
      %{s | items: [project_item("PVTI_99", 99, "Todo", field_id: "PVTSSF_other")]}
    end)

    assert {:ok, [%{number: 99, state: nil, status_updated_at: nil}]} = GitHubProject.list_issues(by_id_cfg)
  end

  test "issues get handles found, wrong repo, not in project, ambiguous items, and GraphQL errors", ctx do
    assert {:ok, issue} = CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "get", "acme/poweragent#10"])
    assert issue.ref == "Acme/PowerAgent#10"
    assert issue.identifier == "Acme/PowerAgent#10"
    assert issue.state == "Todo"
    assert issue.assignees == ["fuyou-lxm", "roadray1999"]
    assert issue.project_item_id == "PVTI_10"

    assert {:ok, issue_no_assignees} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "issues", "get", "Acme/PowerAgent#40"])

    assert issue_no_assignees.assignees == []

    recorded_queries = Agent.get(ctx.agent, & &1.queries)

    assert Enum.any?(recorded_queries, fn {q, _} ->
             String.contains?(q, "T3GetIssue") and String.contains?(q, "assignees(first: 20)")
           end)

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

  defp with_group_leader(gl_pid, fun) do
    orig_gl = Process.group_leader()
    Process.group_leader(self(), gl_pid)

    try do
      fun.()
    after
      Process.group_leader(self(), orig_gl)
    end
  end

  defp spawn_failing_io_leader(reason) do
    spawn_link(fn ->
      receive do
        {:io_request, from, reply_as, _request} ->
          send(from, {:io_reply, reply_as, {:error, reason}})
      end
    end)
  end

  test "plan command computes deterministic actions with tool_calls, supports --threads -, and prompt renders with attempt",
       ctx do
    threads_path = Path.join(ctx.dir, "threads.json")

    File.write!(
      threads_path,
      Jason.encode!([
        %{
          "thread_id" => "t-30",
          "status" => "idle",
          "managed" => true,
          "issues" => [%{"scope" => "Acme/PowerAgent", "key" => "30"}],
          "title" => "[Acme/PowerAgent#30] Old closed work"
        },
        %{"thread_id" => "t-20", "status" => "running", "issue_ref" => "Acme/PowerAgent#20"}
      ])
    )

    assert {:ok, plan} = CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads", threads_path])

    expected_prompt =
      "Execute lead skill for https://github.com/Acme/PowerAgent/issues/10 (Acme/PowerAgent#10) attempt="

    launch_message =
      plan.actions |> List.last() |> Map.fetch!(:tool_calls) |> hd() |> Map.fetch!(:arguments) |> Map.fetch!("message")

    [marker, rendered_prompt] = String.split(launch_message, "\n\n", parts: 2)
    assert "SYMPHONY_T3_RUN_V1 " <> ownership = marker

    assert Jason.decode!(ownership) == %{
             "issue_ref" => "Acme/PowerAgent#10",
             "client_request_id" => "Acme/PowerAgent#10:2026-12-09T03:00:00Z"
           }

    assert rendered_prompt == expected_prompt

    assert plan.actions == [
             %{
               action: "release",
               issue_ref: "Acme/PowerAgent#30",
               thread_id: "t-30",
               reason: "issue_closed",
               tool_calls: [
                 %{tool: "t3_thread_organize", arguments: %{"threadId" => "t-30", "action" => "archive"}}
               ]
             },
             %{
               action: "dispatch",
               issue_ref: "Acme/PowerAgent#10",
               launch_title: "[Acme/PowerAgent#10]",
               title: "#10 · Implement V3",
               url: "https://github.com/Acme/PowerAgent/issues/10",
               status: "Todo",
               client_request_id: "Acme/PowerAgent#10:2026-12-09T03:00:00Z",
               tool_calls: [
                 %{
                   tool: "t3_thread_launch",
                   arguments: %{
                     "title" => "[Acme/PowerAgent#10]",
                     "message" => launch_message,
                     "workspaceStrategy" => %{"type" => "worktree", "startFromOrigin" => true},
                     "clientRequestId" => "Acme/PowerAgent#10:2026-12-09T03:00:00Z"
                   }
                 },
                 %{
                   tool: "link_issue",
                   arguments: %{
                     "threadId" => "$launched.threadId",
                     "url" => "https://github.com/Acme/PowerAgent/issues/10"
                   }
                 },
                 %{
                   tool: "t3_thread_update",
                   arguments: %{
                     "threadId" => "$launched.threadId",
                     "action" => "rename",
                     "title" => "#10 · Implement V3",
                     "clientRequestId" => "rename:Acme/PowerAgent#10:2026-12-09T03:00:00Z"
                   }
                 }
               ]
             }
           ]

    stdin_payload =
      Jason.encode!(%{
        "currentThreadId" => "t-orch",
        "threads" => [
          %{
            "threadId" => "t-orch",
            "status" => "running",
            "title" => "[Acme/PowerAgent#10] Should skip self",
            "updatedAt" => "2026-12-09T10:00:00Z"
          },
          %{
            "threadId" => "t-20",
            "status" => "waiting",
            "title" => "[Acme/PowerAgent#20] Running",
            "updatedAt" => "2026-12-09T10:00:00Z"
          }
        ]
      })

    {:ok, stdin_io} = StringIO.open(stdin_payload)

    stdin_plan =
      with_group_leader(stdin_io, fn ->
        CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads=-"])
      end)

    StringIO.close(stdin_io)

    assert {:ok, %{actions: [%{action: "dispatch", issue_ref: "Acme/PowerAgent#10", tool_calls: [_, _, _]}]}} =
             stdin_plan

    {:ok, bad_stdin_io} = StringIO.open("{bad-json")

    bad_stdin_result =
      with_group_leader(bad_stdin_io, fn ->
        CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads", "-"])
      end)

    StringIO.close(bad_stdin_io)

    assert {:error, :invalid_threads, "Threads stdin (-) does not contain valid JSON", %{path: "-"}} =
             bad_stdin_result

    {:ok, eof_io} = StringIO.open("")

    eof_result =
      with_group_leader(eof_io, fn ->
        CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads", "-"])
      end)

    StringIO.close(eof_io)
    assert {:error, :invalid_threads, "Threads stdin (-) does not contain valid JSON", %{path: "-"}} = eof_result

    err_leader = spawn_failing_io_leader(:ebadf)

    err_result =
      with_group_leader(err_leader, fn ->
        CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads", "-"])
      end)

    assert {:error, :invalid_threads, _, %{path: "-"}} = err_result

    Agent.update(ctx.agent, fn state ->
      item_11 =
        project_item("PVTI_11", 11, "Todo",
          title: "Second dispatch",
          status_updated_at: "2026-12-09T03:30:00Z",
          assignees: ["other-teammate"]
        )

      %{state | items: state.items ++ [item_11]}
    end)

    {:ok, multi_io} = StringIO.open("[]")

    multi_plan =
      with_group_leader(multi_io, fn ->
        CLI.evaluate(["--workflow", ctx.workflow_path, "plan", "--threads", "-"])
      end)

    StringIO.close(multi_io)

    assert {:ok, %{actions: [dispatch_10, dispatch_11]}} = multi_plan
    assert dispatch_10.issue_ref == "Acme/PowerAgent#10"
    assert dispatch_11.issue_ref == "Acme/PowerAgent#11"
    assert String.contains?(hd(dispatch_10.tool_calls).arguments["message"], "Acme/PowerAgent#10")
    assert String.contains?(hd(dispatch_11.tool_calls).arguments["message"], "Acme/PowerAgent#11")

    filtered_wf = Path.join(ctx.dir, "FILTERED_WORKFLOW.md")

    File.write!(
      filtered_wf,
      """
      ---
      t3:
        repository: Acme/PowerAgent
        project_id: PVT_1
        t3_project_id: proj-komp-target
        thread_title_prefix: K
        assignees: [FUYOU-LXM]
        endpoint: #{ctx.endpoint}
        max_concurrent_agents: 2
        states:
          dispatch: [Todo]
          in_progress: [In Progress]
          resume: [Rework]
          hold: [In Review, Test]
          terminal: [Done]
      ---
      Execute lead skill for {{ issue.url }} ({{ issue.identifier }})
      """
    )

    {:ok, filtered_io} = StringIO.open("[]")

    filtered_plan =
      with_group_leader(filtered_io, fn ->
        CLI.evaluate(["--workflow", filtered_wf, "plan", "--threads", "-"])
      end)

    StringIO.close(filtered_io)

    assert {:ok, %{actions: [only_dispatch_10]}} = filtered_plan
    assert only_dispatch_10.issue_ref == "Acme/PowerAgent#10"
    assert only_dispatch_10.launch_title == "[Acme/PowerAgent#10]"
    assert only_dispatch_10.title == "K-10 · Implement V3"
    [launch_call, link_call, rename_call] = only_dispatch_10.tool_calls
    assert launch_call.arguments["title"] == "[Acme/PowerAgent#10]"
    assert launch_call.arguments["projectId"] == "proj-komp-target"
    assert link_call.arguments["projectId"] == "proj-komp-target"
    assert rename_call.arguments["action"] == "rename"
    assert rename_call.arguments["title"] == "K-10 · Implement V3"

    assert {:ok, %{ref: "Acme/PowerAgent#10", attempt: nil, prompt: prompt_first}} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "prompt", "Acme/PowerAgent#10"])

    assert String.contains?(prompt_first, "https://github.com/Acme/PowerAgent/issues/10")

    assert {:ok, %{ref: "Acme/PowerAgent#10", attempt: 3, prompt: prompt_retry}} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "prompt", "Acme/PowerAgent#10", "--attempt", "3"])

    assert String.contains?(prompt_retry, "attempt=3")
  end

  test "CLI validates usage, invalid workflows, invalid threads files, prompt template errors, logger, rescue, and exit codes",
       ctx do
    assert {:ok, %{name: "symphony-t3", commands: commands}} = CLI.evaluate(["--help"])
    assert "plan --threads <path|->" in commands
    assert {:ok, %{name: "symphony-t3"}} = CLI.evaluate(["-h"])
    assert {:ok, {:ok, %{config: %{type: :standard_error}}}} = {:ok, :logger.get_handler_config(:default)}

    {:ok, saved_handler} = :logger.get_handler_config(:default)
    :ok = :logger.remove_handler(:default)

    try do
      assert {:ok, %{name: "symphony-t3"}} = CLI.evaluate(["--help"])
    after
      restored = Map.drop(saved_handler, [:id, :module])
      :ok = :logger.add_handler(:default, :logger_std_h, restored)
    end

    assert {:ok, _} = CLI.evaluate(["--workflow=#{ctx.workflow_path}", "doctor"])

    assert {:error, :usage, _, _} = CLI.evaluate([])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", "--help"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", "   ", "doctor"])
    assert {:error, :usage, _, _} = CLI.evaluate(["--workflow=", "doctor"])

    assert {:error, :usage, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "--workflow", ctx.workflow_path, "doctor"])

    assert {:error, :usage, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "--workflow=#{ctx.workflow_path}", "doctor"])

    assert {:error, :usage, _, _} = CLI.evaluate(["unknown"])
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

    empty_threads = Path.join(ctx.dir, "empty_threads.json")
    File.write!(empty_threads, "[]")

    assert {:error, :invalid_config, _, _} =
             CLI.evaluate(["--workflow", bad_liquid_wf, "plan", "--threads", empty_threads])

    assert {:error, :invalid_config, _, _} =
             CLI.evaluate(["--workflow", empty_prompt_wf, "plan", "--threads", empty_threads])

    ephemeral_wf = Path.join(ctx.dir, "ephemeral.md")
    File.write!(ephemeral_wf, workflow_markdown(ctx.endpoint))
    Agent.update(ctx.agent, &%{&1 | on_get_issue: fn -> File.rm_rf!(ephemeral_wf) end})

    assert {:error, :invalid_config, _, _} =
             CLI.evaluate(["--workflow", ephemeral_wf, "prompt", "Acme/PowerAgent#10"])

    assert {:error, :internal, _, _} = CLI.evaluate(["--workflow", :not_a_binary])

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
