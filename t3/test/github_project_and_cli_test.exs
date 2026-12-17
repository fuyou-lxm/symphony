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

    defp handle(_query, _vars, %{mode: :http_500} = state), do: {{500, %{"message" => "server error"}}, state}

    defp handle(_query, _vars, %{mode: :transport_gql_error} = state) do
      {{200, %{"errors" => [%{"message" => "rate limited"}, %{"code" => 99}]}}, state}
    end

    defp handle(query, vars, state) do
      if String.contains?(query, "mutation") do
        handle_mutation(query, vars, state)
      else
        {handle_query(query, vars, state), state}
      end
    end

    defp handle_query(query, vars, state) do
      cond do
        String.contains?(query, "T3QAViewer") -> {200, %{"data" => %{"viewer" => %{"login" => "qa-bot"}}}}
        String.contains?(query, "T3ProjectFields") -> handle_project_fields(vars, state)
        String.contains?(query, "T3ProjectItems") -> handle_project_items(vars, state)
        String.contains?(query, "T3GetIssue") -> handle_get_issue(vars, state)
        String.contains?(query, "T3IssueStatusTimelines") -> handle_issue_status_timelines(vars, state)
        String.contains?(query, "T3RepoCreateMetadata") -> handle_repo_metadata(vars, state)
        String.contains?(query, "T3UserByLogin") -> handle_user_by_login(vars, state)
      end
    end

    defp handle_mutation(query, vars, state) do
      cond do
        String.contains?(query, "T3CreateIssue") -> handle_create_issue(vars, state)
        String.contains?(query, "T3AddProjectItem") -> handle_add_project_item(vars, state)
        String.contains?(query, "T3UpdateStatus") -> handle_update_status(vars, state)
      end
    end

    defp handle_issue_status_timelines(vars, state) do
      by_id =
        state.items
        |> Enum.map(&Map.get(&1, "content"))
        |> Enum.filter(&(is_map(&1) and is_binary(&1["id"])))
        |> Map.new(&{&1["id"], &1})

      nodes =
        vars["ids"]
        |> List.wrap()
        |> Enum.map(fn id ->
          case Map.get(by_id, id) do
            nil ->
              nil

            issue_node ->
              %{
                "id" => id,
                "timelineItems" => Map.get(issue_node, "timelineItems", %{"nodes" => []}),
                "completion" => Map.get(issue_node, "completion")
              }
          end
        end)

      {200, %{"data" => %{"nodes" => [nil | nodes]}}}
    end

    defp handle_repo_metadata(vars, state) do
      cond do
        state.repo_missing ->
          {200, %{"data" => %{"repository" => nil}}}

        state.bad_labels_cursor ->
          repo = %{
            "id" => "R_1",
            "labels" => %{"pageInfo" => %{"hasNextPage" => true, "endCursor" => ""}, "nodes" => []}
          }

          {200, %{"data" => %{"repository" => repo}}}

        vars["labelsAfter"] == nil ->
          repo = %{
            "id" => "R_1",
            "labels" => %{
              "pageInfo" => %{"hasNextPage" => true, "endCursor" => "labels-p2"},
              "nodes" => Enum.take(state.repo_labels, 1)
            }
          }

          {200, %{"data" => %{"repository" => repo}}}

        vars["labelsAfter"] == "labels-p2" ->
          repo = %{
            "id" => "R_1",
            "labels" => %{
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil},
              "nodes" => Enum.drop(state.repo_labels, 1)
            }
          }

          {200, %{"data" => %{"repository" => repo}}}
      end
    end

    defp handle_user_by_login(vars, state) do
      login = vars["login"]

      cond do
        state.user_gql_not_found ->
          {200,
           %{
             "data" => %{"user" => nil},
             "errors" => [
               %{"type" => "NOT_FOUND", "message" => "Could not resolve to a User with the login of '#{login}'."}
             ]
           }}

        user = Enum.find(state.users, &(String.downcase(&1["login"]) == String.downcase(login))) ->
          {200, %{"data" => %{"user" => user}}}

        true ->
          {200, %{"data" => %{"user" => nil}}}
      end
    end

    defp handle_create_issue(vars, state) do
      if state.create_issue_nil do
        {{200, %{"data" => %{"createIssue" => %{"issue" => nil}}}}, state}
      else
        number = state.next_issue_number
        label_nodes = resolve_mock_label_nodes(vars["labelIds"], state.repo_labels)
        assignee_logins = resolve_mock_assignee_logins(vars["assigneeIds"], state.users)

        issue_node =
          issue_content(number, "Acme/PowerAgent", "OPEN", vars["title"], false, assignee_logins)
          |> Map.put("body", vars["body"])
          |> Map.put("labels", %{"pageInfo" => %{"hasNextPage" => false}, "nodes" => label_nodes})

        next_state = %{
          state
          | next_issue_number: number + 1,
            extra_repo_issues: Map.put(state.extra_repo_issues, number, {issue_node, []}),
            created_issues: [vars | state.created_issues]
        }

        reply =
          {200,
           %{
             "data" => %{
               "createIssue" => %{
                 "issue" => %{
                   "id" => issue_node["id"],
                   "number" => number,
                   "title" => issue_node["title"],
                   "url" => issue_node["url"]
                 }
               }
             }
           }}

        {reply, next_state}
      end
    end

    defp resolve_mock_label_nodes(nil, _repo_labels), do: []

    defp resolve_mock_label_nodes(ids, repo_labels) when is_list(ids) do
      by_id = Map.new(repo_labels, &{&1["id"], %{"name" => &1["name"]}})
      Enum.map(ids, &Map.fetch!(by_id, &1))
    end

    defp resolve_mock_assignee_logins(nil, _users), do: []

    defp resolve_mock_assignee_logins(ids, users) when is_list(ids) do
      by_id = Map.new(users, &{&1["id"], &1["login"]})
      Enum.map(ids, &Map.fetch!(by_id, &1))
    end

    defp handle_add_project_item(vars, state) do
      if state.add_item_nil do
        {{200, %{"data" => %{"addProjectV2ItemById" => %{"item" => nil}}}}, state}
      else
        content_id = vars["contentId"]

        {number, {issue_node, _existing_items}} =
          Enum.find(state.extra_repo_issues, fn {_num, {node, _}} -> node["id"] == content_id end)

        item_id = "PVTI_#{number}"

        new_item = %{
          "id" => item_id,
          "fieldValueByName" => nil,
          "content" => issue_node
        }

        next_state = %{
          state
          | items: state.items ++ [new_item],
            extra_repo_issues: Map.delete(state.extra_repo_issues, number)
        }

        {{200, %{"data" => %{"addProjectV2ItemById" => %{"item" => %{"id" => item_id}}}}}, next_state}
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

        state.mode == :new_test_cycle and
            Enum.count(state.queries, fn {q, _} -> String.contains?(q, "T3GetIssue") end) > 2 ->
          [item] = state.items
          item = update_in(item, ["content", "timelineItems", "nodes"], fn [event] -> [%{event | "id" => "E2"}] end)
          respond_from_stored_items(vars["after"], vars["statusFieldName"], number, %{state | items: [item]})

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

          readback = Map.get(state, :readback_items, updated_items)
          {reply, %{state | items: readback, mutations: [vars | state.mutations]}}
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

    def issue_content(number, repo_with_owner, issue_state, title, labels_truncated?, assignees \\ [], extra \\ %{}) do
      base =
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
        |> Map.merge(extra)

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
          %{"id" => "opt-backlog", "name" => "Backlog"},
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
    extra = Keyword.get(opts, :extra, %{})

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
      "content" => FakeGitHubServer.issue_content(number, repo, issue_state, title, truncated?, assignees, extra)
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
      repo_labels: [
        %{"id" => "L_enh", "name" => "enhancement"},
        %{"id" => "L_agent", "name" => "scope:agent"},
        %{"id" => "L_followup", "name" => "triage:follow-up"}
      ],
      users: [
        %{"id" => "U_fuyou", "login" => "fuyou-lxm"},
        %{"id" => "U_roadray", "login" => "roadray1999"}
      ],
      next_issue_number: 226,
      repo_missing: false,
      bad_labels_cursor: false,
      user_gql_not_found: false,
      create_issue_nil: false,
      add_item_nil: false,
      created_issues: [],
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

  test "Merging CLI writes allow In Progress/In Review/idempotent transitions and reject other sources, create, and enroll",
       ctx do
    text = File.read!(ctx.workflow_path)
    File.write!(ctx.workflow_path, String.replace(text, "resume: [Rework]", "resume: [Rework]\n    merging: [Merging]"))

    for status <- ["Merging", " merging ", "MERGING"] do
      for args <- [
            ["issue", "status", "Acme/PowerAgent#10", "--from", "Todo", "--to", status],
            ["issue", "status", "Acme/PowerAgent#10", "--from", "Rework", "--to", status],
            ["issue", "status", "Acme/PowerAgent#10", "--from", "Test", "--to", status],
            ["issue", "create", "--title", "Unauthorized merge", "--body", "Synthetic body", "--status", status],
            ["issue", "enroll", "Acme/PowerAgent#10", "--status", status]
          ] do
        assert {:error, :transition_not_allowed, _, %{role: :merging}} =
                 CLI.evaluate(["--workflow", ctx.workflow_path | args])
      end
    end

    assert Agent.get(ctx.agent, & &1.queries) == []
    assert Agent.get(ctx.agent, & &1.mutations) == []
    assert Agent.get(ctx.agent, & &1.created_issues) == []

    Agent.update(ctx.agent, fn state ->
      fields =
        Enum.map(state.fields, fn field ->
          Map.update!(field, "options", &(&1 ++ [%{"id" => "opt-merging", "name" => "Merging"}]))
        end)

      %{state | fields: fields}
    end)

    for from_status <- ["In Progress", "In Review"] do
      Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, from_status)], mutations: []})

      assert {:ok, %{from: ^from_status, to: "Merging", changed: true}} =
               CLI.evaluate([
                 "--workflow",
                 ctx.workflow_path,
                 "issue",
                 "status",
                 "Acme/PowerAgent#10",
                 "--from",
                 from_status,
                 "--to",
                 " merging "
               ])
    end

    Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, "Merging")], mutations: []})

    assert {:ok, %{from: "Merging", to: "Merging", changed: false}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#10",
               "--from",
               "Merging",
               "--to",
               "Merging"
             ])
  end

  test "enabled Merging requires its role for every CLI path into Test", ctx do
    File.write!(
      ctx.workflow_path,
      String.replace(File.read!(ctx.workflow_path), "resume: [Rework]", "resume: [Rework]\n    merging: [Merging]")
    )

    for target <- ["Test", " test ", "TEST"] do
      for args <- [
            ["issue", "status", "Acme/PowerAgent#10", "--from", "In Review", "--to", target],
            ["issue", "status", "Acme/PowerAgent#10", "--from", "In Progress", "--to", target],
            ["issue", "create", "--title", "No bypass", "--body", "Synthetic", "--status", target],
            ["issue", "enroll", "Acme/PowerAgent#10", "--status", target]
          ] do
        assert {:error, :transition_not_allowed, _, %{required_from_role: :merging}} =
                 CLI.evaluate(["--workflow", ctx.workflow_path | args])
      end
    end

    assert Agent.get(ctx.agent, & &1.queries) == []

    Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, "Merging")]})

    assert {:ok, %{to: "Test", changed: true}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#10",
               "--from",
               " merging ",
               "--to",
               " test "
             ])
  end

  test "disabled Merging preserves the legacy In Review to Test transition", ctx do
    Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, "In Review")]})

    assert {:ok, %{to: "Test", changed: true}} =
             GitHubProject.set_status(ctx.config, "Acme/PowerAgent#10", "In Review", "Test")
  end

  test "enabled Merging prevents enroll from changing any attached issue with a status and blocks terminal initial statuses",
       ctx do
    File.write!(
      ctx.workflow_path,
      String.replace(File.read!(ctx.workflow_path), "resume: [Rework]", "resume: [Rework]\n    merging: [Merging]")
    )

    for current <- ["In Review", " in REVIEW ", "Test", "Merging", "In Progress", "Todo", "Rework"],
        target <- ["Todo", " Rework ", "Done", "in progress", "Backlog"] do
      if String.downcase(String.trim(current)) != String.downcase(String.trim(target)) do
        item = project_item("PVTI_10", 10, current)
        Agent.update(ctx.agent, &%{&1 | items: [item], queries: [], mutations: []})

        assert {:error, :transition_not_allowed, _, _} =
                 CLI.evaluate([
                   "--workflow",
                   ctx.workflow_path,
                   "issue",
                   "enroll",
                   "Acme/PowerAgent#10",
                   "--status",
                   target
                 ])

        assert Agent.get(ctx.agent, & &1.items) == [item]
        assert Agent.get(ctx.agent, & &1.mutations) == []
        refute Agent.get(ctx.agent, &Enum.any?(&1.queries, fn {query, _} -> String.contains?(query, "mutation") end))
      end
    end

    assert {:error, :transition_not_allowed, _, %{role: :terminal}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "create",
               "--title",
               "No auto Done",
               "--body",
               "Body",
               "--status",
               "Done"
             ])

    Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, " in REVIEW ")], mutations: []})

    assert {:ok, %{status: " in REVIEW ", enrolled: false}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "enroll",
               "Acme/PowerAgent#10",
               "--status",
               " in review "
             ])

    assert Agent.get(ctx.agent, & &1.mutations) == []

    assert {:ok, %{to: "In Progress", changed: true}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#10",
               "--from",
               " in review ",
               "--to",
               "In Progress"
             ])
  end

  test "disabled Merging preserves non-terminal enroll exits from In Review while blocking Done", ctx do
    for target <- ["Todo", "Rework", "In Progress", "Test"] do
      Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, "In Review")], mutations: []})

      assert {:ok, %{status: ^target, enrolled: false}} =
               GitHubProject.enroll_issue(ctx.config, "Acme/PowerAgent#10", target)

      assert length(Agent.get(ctx.agent, & &1.mutations)) == 1
    end

    Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, "In Review")], mutations: []})

    assert {:error, :transition_not_allowed, _, %{role: :terminal}} =
             GitHubProject.enroll_issue(ctx.config, "Acme/PowerAgent#10", "Done")

    assert {:error, :transition_not_allowed, _, %{role: :terminal}} =
             GitHubProject.create_issue(ctx.config, %{title: "No auto Done", body: "Body", status: "Done"})

    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "enabled Merging preserves nil-status attached recovery and unattached enrollment", ctx do
    config = %{ctx.config | states: Map.put(ctx.config.states, :merging, ["Merging"])}

    nil_status_item = Map.put(project_item("PVTI_10", 10, "In Progress"), "fieldValueByName", nil)
    Agent.update(ctx.agent, &%{&1 | items: [nil_status_item], mutations: []})

    assert {:ok, %{status: "In Progress", enrolled: false}} =
             GitHubProject.enroll_issue(config, "Acme/PowerAgent#10", "In Progress")

    issue = FakeGitHubServer.issue_content(99, "Acme/PowerAgent", "OPEN", "Unattached", false)
    Agent.update(ctx.agent, &%{&1 | extra_repo_issues: %{99 => {issue, []}}})

    assert {:ok, %{status: "Rework", enrolled: true}} =
             GitHubProject.enroll_issue(config, "Acme/PowerAgent#99", "Rework")
  end

  test "Merging doctor requires its board option and human replies restore In Progress with a guarded from", ctx do
    config = %{
      ctx.config
      | states: Map.put(ctx.config.states, :merging, ["Merging"]),
        state_roles: Map.put(ctx.config.state_roles, "merging", {:merging, "Merging"})
    }

    assert {:error, :ambiguous_binding, _, %{missing_states: ["Merging"]}} = GitHubProject.doctor(config)

    for target <- ["Todo", "Rework"] do
      assert {:error, :transition_not_allowed, _, %{required_to_role: :in_progress}} =
               GitHubProject.set_status(config, "Acme/PowerAgent#10", "In Review", target)
    end

    for target <- ["Todo", "Rework", "In Progress"] do
      assert {:error, :transition_not_allowed, _, %{required_to_role: :hold}} =
               GitHubProject.set_status(config, "Acme/PowerAgent#10", "Merging", target)
    end

    Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, "Test")]})
    assert {:ok, %{changed: false}} = GitHubProject.set_status(config, "Acme/PowerAgent#10", "Test", "Test")

    Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, "In Review")]})
    assert {:ok, %{changed: false}} = GitHubProject.set_status(config, "Acme/PowerAgent#10", "In Review", "In Review")

    assert {:ok, %{changed: true, to: "In Progress"}} =
             GitHubProject.set_status(config, "Acme/PowerAgent#10", "In Review", "In Progress")

    assert {:ok, %{changed: false}} =
             GitHubProject.set_status(config, "Acme/PowerAgent#10", "In Review", "In Progress")

    Agent.update(ctx.agent, &%{&1 | items: [project_item("PVTI_10", 10, "Rework")]})

    assert {:error, :state_conflict, _, _} =
             GitHubProject.set_status(config, "Acme/PowerAgent#10", "In Review", "In Progress")
  end

  test "opt-in timeline evidence batches active hold issues, tolerates 15s lag and initial empty previousStatus", ctx do
    config = %{
      ctx.config
      | states: Map.put(ctx.config.states, :merging, ["Merging"]),
        state_roles: Map.put(ctx.config.state_roles, "merging", {:merging, "Merging"})
    }

    event = %{
      "id" => "PVTSCE_current",
      "project" => %{"id" => "PVT_1"},
      "previousStatus" => "In Progress",
      "status" => "In Review",
      "createdAt" => "2026-12-14T09:59:57Z"
    }

    older = %{
      event
      | "id" => "PVTSCE_old",
        "previousStatus" => nil,
        "status" => "Human Review",
        "createdAt" => "2026-12-14T09:00:00Z"
    }

    foreign = %{event | "project" => %{"id" => "PVT_other"}, "createdAt" => "2026-12-14T10:00:00Z"}
    item = project_item("PVTI_10", 10, "In Review", status_updated_at: "2026-12-14T09:59:54Z", assignees: ["fuyou-lxm"])

    todo_item =
      project_item("PVTI_11", 11, "Todo", status_updated_at: "2026-12-14T09:59:54Z", assignees: ["fuyou-lxm"])
      |> put_in(["content", "timelineItems"], %{
        "nodes" => [%{event | "status" => "Todo", "previousStatus" => "Merging"}]
      })

    rework_item =
      project_item("PVTI_12", 12, "Rework", status_updated_at: "2026-12-14T09:59:54Z", assignees: ["fuyou-lxm"])
      |> put_in(["content", "timelineItems"], %{
        "nodes" => [%{event | "status" => "Rework", "previousStatus" => "Merging"}]
      })

    test_item =
      project_item("PVTI_13", 13, "Test", status_updated_at: "2026-12-14T09:59:54Z", assignees: ["other"])

    backlog_item =
      project_item("PVTI_14", 14, "Backlog", status_updated_at: "2026-12-14T09:59:54Z", assignees: ["other"])
      |> put_in(["content", "timelineItems"], %{
        "nodes" => [%{event | "status" => "Backlog", "previousStatus" => "Merging"}]
      })

    Agent.update(
      ctx.agent,
      &%{
        &1
        | items: [
            put_in(item, ["content", "timelineItems"], %{"nodes" => [foreign, older, event]}),
            todo_item,
            rework_item,
            test_item,
            backlog_item
          ],
          queries: []
      }
    )

    scoped_config = %{config | assignees: ["fuyou-lxm"]}

    assert {:ok,
            [
              %{number: 10, status_transition: %{id: "PVTSCE_current", previous_status: "In Progress"}},
              %{number: 11, status_transition: %{previous_status: "Merging", status: "Todo"}},
              %{number: 12, status_transition: %{previous_status: "Merging", status: "Rework"}},
              %{number: 13, status_transition: nil},
              %{number: 14, status_transition: %{previous_status: "Merging", status: "Backlog"}}
            ]} = GitHubProject.list_issues(scoped_config)

    refute Enum.any?(Agent.get(ctx.agent, & &1.queries), fn {query, _} ->
             query =~ "T3ProjectItems" and query =~ "timelineItems"
           end)

    assert Enum.any?(Agent.get(ctx.agent, & &1.queries), fn {query, vars} ->
             query =~ "T3IssueStatusTimelines" and vars["ids"] == ["I_10", "I_11", "I_12", "I_14"]
           end)

    assert {:ok, %{status_transition: %{id: "PVTSCE_current"}}} = GitHubProject.get_issue(config, "Acme/PowerAgent#10")

    initial_review = %{event | "previousStatus" => "", "createdAt" => "2026-12-14T10:00:09Z"}

    Agent.update(
      ctx.agent,
      &%{&1 | items: [put_in(item, ["content", "timelineItems"], %{"nodes" => [initial_review]})]}
    )

    assert {:ok, [%{status_transition: %{previous_status: ""}}]} = GitHubProject.list_issues(config)

    withdrawal = %{event | "previousStatus" => "Merging"}
    Agent.update(ctx.agent, &%{&1 | items: [put_in(item, ["content", "timelineItems"], %{"nodes" => [withdrawal]})]})
    assert {:ok, [%{status_transition: %{previous_status: "Merging"}}]} = GitHubProject.list_issues(config)

    many_items =
      for num <- 1..27 do
        ev = %{event | "id" => "EV_#{num}"}

        project_item("PVTI_#{num}", num, "In Review", status_updated_at: "2026-12-14T09:59:54Z")
        |> put_in(["content", "timelineItems"], %{"nodes" => [ev]})
      end

    Agent.update(ctx.agent, &%{&1 | items: many_items, queries: []})
    assert {:ok, hydrated_many} = GitHubProject.list_issues(config)
    assert length(hydrated_many) == 27
    assert Enum.all?(hydrated_many, &(not is_nil(&1.status_transition)))

    timeline_batches =
      Agent.get(ctx.agent, & &1.queries)
      |> Enum.filter(fn {query, _} -> query =~ "T3IssueStatusTimelines" end)

    assert length(timeline_batches) == 2

    for events <- [
          [],
          [older],
          [foreign],
          [event, %{event | "project" => nil}],
          [event, nil],
          [event, %{event | "id" => "duplicate"}],
          [%{event | "createdAt" => "bad"}],
          [%{event | "createdAt" => nil}],
          [%{event | "status" => "Human Review"}],
          [event, %{event | "status" => "Merging", "createdAt" => "2026-12-14T09:59:58Z"}],
          [%{event | "previousStatus" => nil}],
          [%{event | "previousStatus" => "  "}],
          [%{event | "id" => nil}],
          [%{event | "id" => ""}],
          [%{event | "createdAt" => "2026-12-14T09:59:53Z"}],
          [%{event | "createdAt" => "2026-12-14T10:00:10Z"}]
        ] do
      Agent.update(ctx.agent, &%{&1 | items: [put_in(item, ["content", "timelineItems"], %{"nodes" => events})]})
      assert {:ok, [%{status_transition: nil}]} = GitHubProject.list_issues(config)
    end

    Agent.update(
      ctx.agent,
      &%{&1 | items: [project_item("PVTI_10", 10, "In Review", status_updated_at: nil)], queries: []}
    )

    assert {:ok, [%{status_transition: nil}]} = GitHubProject.list_issues(config)
    Agent.update(ctx.agent, &%{&1 | queries: []})
    assert {:ok, [_]} = GitHubProject.list_issues(ctx.config)
    assert {:ok, _} = GitHubProject.get_issue(ctx.config, "Acme/PowerAgent#10")
    assert Enum.all?(Agent.get(ctx.agent, & &1.queries), fn {query, _} -> not (query =~ "timelineItems") end)
  end

  test "Merging can leave only for Test or In Review through CLI, never Rework or Done", ctx do
    config = %{
      ctx.config
      | states: Map.put(ctx.config.states, :merging, ["Merging"]),
        state_roles: Map.put(ctx.config.state_roles, "merging", {:merging, "Merging"})
    }

    for target <- ["Test", "In Review"] do
      Agent.update(ctx.agent, fn state ->
        %{state | items: [project_item("PVTI_10", 10, "Merging")]}
      end)

      assert {:ok, %{to: ^target, changed: true}} =
               GitHubProject.set_status(config, "Acme/PowerAgent#10", "Merging", target)
    end

    for target <- ["Rework", "Todo", "In Progress"] do
      assert {:error, :transition_not_allowed, _, %{required_to_role: :hold}} =
               GitHubProject.set_status(config, "Acme/PowerAgent#10", "Merging", target)
    end

    transitional = %{
      config
      | states: Map.put(config.states, :hold, ["In Review", "Test", "Blocked"]),
        state_roles: Map.put(config.state_roles, "blocked", {:hold, "Blocked"})
    }

    assert {:error, :transition_not_allowed, _, %{required_to_role: :hold}} =
             GitHubProject.set_status(transitional, "Acme/PowerAgent#10", "Merging", "Blocked")

    assert {:error, :transition_not_allowed, _, %{role: :terminal}} =
             GitHubProject.set_status(config, "Acme/PowerAgent#10", "Merging", "Done")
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
    assert length(report.options) == 7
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

    Agent.update(ctx.agent, fn s ->
      blocked_item =
        project_item("PVTI_51", 51, "Todo",
          extra: %{
            "blockedBy" => %{
              "pageInfo" => %{"hasNextPage" => false},
              "nodes" => [
                %{"number" => 253, "state" => "OPEN", "repository" => %{"nameWithOwner" => "Acme/PowerAgent"}},
                nil,
                %{"number" => "bad"}
              ]
            }
          }
        )

      %{s | items: [blocked_item | tl(s.items)]}
    end)

    assert {:ok, listed_with_blockers} = GitHubProject.list_issues(ctx.config)
    blocked_51 = Enum.find(listed_with_blockers, &(&1.number == 51))
    assert blocked_51.blocked_by == [%{ref: "Acme/PowerAgent#253", number: 253, state: "OPEN"}]

    Agent.update(ctx.agent, fn s ->
      trunc_blocked =
        project_item("PVTI_52", 52, "Todo",
          extra: %{"blockedBy" => %{"pageInfo" => %{"hasNextPage" => true}, "nodes" => []}}
        )

      %{s | items: [trunc_blocked | tl(s.items)]}
    end)

    assert {:error, :tracker_error, _, %{number: 52}} = GitHubProject.list_issues(ctx.config)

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

    assert {:error, :transition_not_allowed, _, %{from: "In Progress", to: "Nonexistent"}} =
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

    assert {:error, :transition_not_allowed, _, %{from: "Test", to: "Done", role: :terminal}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "status",
               "Acme/PowerAgent#10",
               "--from",
               "Test",
               "--to",
               "Done"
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

  test "issue create and enroll validate inputs, create/enroll atomically with readback, and expose created_issue on partial failure",
       ctx do
    body_path = Path.join(ctx.dir, "issue_body.md")
    File.write!(body_path, "## 问题与背景\nBody from file.")

    prefixed_wf = Path.join(ctx.dir, "PREFIXED_WORKFLOW.md")

    File.write!(
      prefixed_wf,
      """
      ---
      t3:
        repository: Acme/PowerAgent
        project_id: PVT_1
        thread_title_prefix: K
        endpoint: #{ctx.endpoint}
        states:
          dispatch: [Todo]
          in_progress: [In Progress]
          resume: [Rework]
          hold: [In Review, Test]
          terminal: [Done]
      ---
      Prompt {{ issue.identifier }}
      """
    )

    assert {:ok, created} =
             CLI.evaluate([
               "--workflow",
               prefixed_wf,
               "issue",
               "create",
               "--title",
               "[改进][PowerAgent] 补齐建单入板命令",
               "--body-file",
               body_path,
               "--status",
               "in review",
               "--label",
               "ENHANCEMENT",
               "--label",
               "enhancement",
               "--label",
               "scope:agent",
               "--label",
               "triage:follow-up",
               "--assignee",
               "FUYOU-LXM",
               "--assignee",
               "fuyou-lxm"
             ])

    assert created == %{
             ref: "Acme/PowerAgent#226",
             number: 226,
             title: "[改进][PowerAgent] 补齐建单入板命令",
             short_title: "K-226 · 补齐建单入板命令",
             url: "https://github.com/Acme/PowerAgent/issues/226",
             status: "In Review",
             labels: ["enhancement", "scope:agent", "triage:follow-up"],
             assignees: ["fuyou-lxm"],
             project_item_id: "PVTI_226",
             enrolled: true
           }

    assert [
             %{
               "labelIds" => ["L_enh", "L_agent", "L_followup"],
               "assigneeIds" => ["U_fuyou"]
             }
           ] = Agent.get(ctx.agent, & &1.created_issues)

    {:ok, stdin_body} = StringIO.open("## 现象与影响\nBody from stdin.")

    stdin_created =
      with_group_leader(stdin_body, fn ->
        CLI.evaluate([
          "--workflow",
          ctx.workflow_path,
          "issue",
          "create",
          "--title",
          "Backlog issue without labels",
          "--body-file",
          "-",
          "--status",
          "Backlog"
        ])
      end)

    StringIO.close(stdin_body)

    assert {:ok,
            %{
              ref: "Acme/PowerAgent#227",
              short_title: "#227 · Backlog issue without l…",
              status: "Backlog",
              labels: [],
              assignees: [],
              enrolled: true
            }} = stdin_created

    assert %{"labelIds" => nil, "assigneeIds" => nil} = hd(Agent.get(ctx.agent, & &1.created_issues))

    assert {:ok, %{ref: "Acme/PowerAgent#228", status: "Todo", enrolled: true}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "create",
               "--title",
               "Inline body issue",
               "--body",
               "Inline body",
               "--status",
               "Todo"
             ])

    # Fail-fast before createIssue: unknown status, missing label/user/repo, bad cursor
    created_before_errors = length(Agent.get(ctx.agent, & &1.created_issues))

    assert {:error, :ambiguous_binding, _, %{option: "Bogus"}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "create",
               "--title",
               "Bad status",
               "--body",
               "Body",
               "--status",
               "Bogus"
             ])

    assert {:error, :not_found, _, %{missing_labels: ["nonexistent"]}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "create",
               "--title",
               "Bad label",
               "--body",
               "Body",
               "--status",
               "Todo",
               "--label",
               "enhancement",
               "--label",
               "nonexistent"
             ])

    assert {:error, :not_found, _, %{login: "ghost-user"}} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "create",
               "--title",
               "Bad assignee",
               "--body",
               "Body",
               "--status",
               "Todo",
               "--assignee",
               "ghost-user"
             ])

    Agent.update(ctx.agent, &%{&1 | user_gql_not_found: true})

    assert {:error, :not_found, _, _} =
             GitHubProject.create_issue(ctx.config, %{
               title: "Missing user GQL error",
               body: "Body",
               status: "Todo",
               assignees: ["ghost-gql"]
             })

    Agent.update(ctx.agent, &%{&1 | user_gql_not_found: false, repo_missing: true})

    assert {:error, :not_found, _, %{repository: "Acme/PowerAgent"}} =
             GitHubProject.create_issue(ctx.config, %{title: "X", body: "Y", status: "Todo"})

    Agent.update(ctx.agent, &%{&1 | repo_missing: false, bad_labels_cursor: true})

    assert {:error, :tracker_error, _, _} =
             GitHubProject.create_issue(ctx.config, %{title: "X", body: "Y", status: "Todo", labels: ["enhancement"]})

    Agent.update(ctx.agent, &%{&1 | bad_labels_cursor: false, create_issue_nil: true})

    assert {:error, :tracker_error, _, _} =
             GitHubProject.create_issue(ctx.config, %{title: "X", body: "Y", status: "Todo"})

    assert length(Agent.get(ctx.agent, & &1.created_issues)) == created_before_errors

    # Partial failure after createIssue exposes created_issue for safe enroll recovery
    Agent.update(ctx.agent, &%{&1 | create_issue_nil: false, add_item_nil: true})

    assert {:error, :tracker_error, _,
            %{
              created_issue: %{
                ref: "Acme/PowerAgent#229",
                number: 229,
                url: "https://github.com/Acme/PowerAgent/issues/229"
              }
            }} =
             GitHubProject.create_issue(ctx.config, %{title: "Recoverable issue", body: "Body", status: "In Review"})

    # Recover via issue enroll on unattached issue #229
    Agent.update(ctx.agent, &%{&1 | add_item_nil: false})

    assert {:ok,
            %{
              ref: "Acme/PowerAgent#229",
              short_title: "K-229 · Recoverable issue",
              status: "In Review",
              enrolled: true
            }} =
             CLI.evaluate([
               "--workflow",
               prefixed_wf,
               "issue",
               "enroll",
               "Acme/PowerAgent#229",
               "--status",
               "In Review"
             ])

    # Idempotent enroll when already at target status does not mutate or churn status_updated_at
    mutations_before_noop = length(Agent.get(ctx.agent, & &1.mutations))

    assert {:ok, %{ref: "Acme/PowerAgent#229", status: "In Review", enrolled: false}} =
             CLI.evaluate([
               "--workflow",
               prefixed_wf,
               "issue",
               "enroll",
               "Acme/PowerAgent#229",
               "--status",
               "in review"
             ])

    assert length(Agent.get(ctx.agent, & &1.mutations)) == mutations_before_noop

    # Re-enroll already attached issue #229 to a different status
    assert {:ok, %{ref: "Acme/PowerAgent#229", status: "Test", enrolled: false}} =
             CLI.evaluate(["--workflow", prefixed_wf, "issue", "enroll", "Acme/PowerAgent#229", "--status", "Test"])

    assert length(Agent.get(ctx.agent, & &1.mutations)) == mutations_before_noop + 1

    # Closed issue cannot be enrolled or moved
    assert {:error, :issue_closed, _, %{ref: "Acme/PowerAgent#30", issue_state: "CLOSED"}} =
             CLI.evaluate(["--workflow", prefixed_wf, "issue", "enroll", "Acme/PowerAgent#30", "--status", "Todo"])

    # Enroll readback mismatch and ambiguous duplicate project items
    Agent.update(ctx.agent, &%{&1 | skip_mutation_apply: true})

    assert {:error, :readback_mismatch, _, %{expected: "In Review", actual: "Test"}} =
             GitHubProject.enroll_issue(ctx.config, "Acme/PowerAgent#229", "In Review")

    Agent.update(ctx.agent, fn s ->
      ambiguous_items = [
        %{"id" => "PVTI_88a", "project" => %{"id" => "PVT_1"}, "fieldValueByName" => nil},
        %{"id" => "PVTI_88b", "project" => %{"id" => "PVT_1"}, "fieldValueByName" => nil}
      ]

      ambiguous = {FakeGitHubServer.issue_content(88, "Acme/PowerAgent", "OPEN", "Dup", false), ambiguous_items}
      %{s | skip_mutation_apply: false, extra_repo_issues: Map.put(s.extra_repo_issues, 88, ambiguous)}
    end)

    assert {:error, :ambiguous_binding, _, %{count: 2}} =
             GitHubProject.enroll_issue(ctx.config, "Acme/PowerAgent#88", "Todo")

    blank_body_path = Path.join(ctx.dir, "blank_body.md")
    File.write!(blank_body_path, "   \n\t ")

    # CLI usage validation for issue create and issue enroll
    for bad_args <- [
          ["issue", "create", "--unknown", "1"],
          ["issue", "create", "--body", "b", "--status", "Todo"],
          ["issue", "create", "--title", "a", "--title", "b", "--body", "b", "--status", "Todo"],
          ["issue", "create", "--title", "a", "--status", "Todo"],
          ["issue", "create", "--title", "a", "--body", "   ", "--status", "Todo"],
          ["issue", "create", "--title", "a", "--body", "b1", "--body", "b2", "--status", "Todo"],
          ["issue", "create", "--title", "a", "--body-file", body_path, "--body-file", body_path, "--status", "Todo"],
          ["issue", "create", "--title", "a", "--body", "b", "--body-file", body_path, "--status", "Todo"],
          ["issue", "create", "--title", "a", "--body-file", blank_body_path, "--status", "Todo"],
          ["issue", "create", "--title", "a", "--body", "b"],
          ["issue", "create", "--title", "a", "--body", "b", "--status", "   "],
          ["issue", "create", "--title", "a", "--body", "b", "--status", "Todo", "--status", "Done"],
          ["issue", "create", "--title", "a", "--body", "b", "--status", "Todo", "--label", "  "],
          ["issue", "create", "--title", "a", "--body", "b", "--status", "Todo", "--assignee", "  "],
          ["issue", "create", "--title", "a", "--body", "b", "--status", "Todo", "--assignee", "bad login"],
          ["issue", "create", "--title", "a", "--body-file", Path.join(ctx.dir, "missing.md"), "--status", "Todo"],
          ["issue", "enroll", "Acme/PowerAgent#10"],
          ["issue", "enroll", "Acme/PowerAgent#10", "--bad", "1"],
          ["issue", "enroll", "bad-ref", "--status", "Todo"]
        ] do
      assert {:error, :usage, _, _} = CLI.evaluate(["--workflow", ctx.workflow_path | bad_args])
    end

    assert {:error, :not_found, _, _} =
             CLI.evaluate(["--workflow", ctx.workflow_path, "issue", "enroll", "Other/Repo#10", "--status", "Todo"])

    assert {:error, :not_found, _, _} =
             CLI.evaluate([
               "--workflow",
               ctx.workflow_path,
               "issue",
               "enroll",
               "Acme/PowerAgent#404",
               "--status",
               "Todo"
             ])

    {:ok, empty_io} = StringIO.open("")

    empty_stdin_create =
      with_group_leader(empty_io, fn ->
        CLI.evaluate([
          "--workflow",
          ctx.workflow_path,
          "issue",
          "create",
          "--title",
          "Empty stdin",
          "--body-file",
          "-",
          "--status",
          "Todo"
        ])
      end)

    StringIO.close(empty_io)
    assert {:error, :usage, _, %{path: "-"}} = empty_stdin_create

    err_leader = spawn_failing_io_leader(:ebadf)

    err_stdin_create =
      with_group_leader(err_leader, fn ->
        CLI.evaluate([
          "--workflow",
          ctx.workflow_path,
          "issue",
          "create",
          "--title",
          "Err stdin",
          "--body-file",
          "-",
          "--status",
          "Todo"
        ])
      end)

    assert {:error, :usage, _, %{path: "-"}} = err_stdin_create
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
                 },
                 %{
                   tool: "t3_thread_group",
                   arguments: %{
                     "threadId" => "$launched.threadId",
                     "action" => "ungroup"
                   }
                 },
                 %{
                   tool: "t3_thread_organize",
                   arguments: %{
                     "threadId" => "$launched.threadId",
                     "action" => "unpin"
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

    assert {:ok, %{actions: [%{action: "dispatch", issue_ref: "Acme/PowerAgent#10", tool_calls: [_, _, _, _, _]}]}} =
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

    # Default board has 1 open In Progress issue (#20), leaving 1 of 2 slots for #10 (#11 skipped_capacity)
    assert {:ok, %{actions: [dispatch_10], summary: %{running: 1, available_slots_before: 1, skipped_capacity: 1}}} =
             multi_plan

    assert dispatch_10.issue_ref == "Acme/PowerAgent#10"
    assert String.contains?(hd(dispatch_10.tool_calls).arguments["message"], "Acme/PowerAgent#10")

    # With 3 slots (or multi-worker pool), both #10 and #11 dispatch cleanly
    multi_worker_wf = Path.join(ctx.dir, "MULTI_WORKER_WORKFLOW.md")

    File.write!(
      multi_worker_wf,
      """
      ---
      t3:
        repository: Acme/PowerAgent
        project_id: PVT_1
        endpoint: #{ctx.endpoint}
        workers:
          - id: ming
            t3_project_id: proj-ming
            max_concurrent_agents: 2
          - id: kang
            environment_id: env-kang
            t3_project_id: proj-kang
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

    assert {:ok, %{workers: [%{id: "ming"}, %{id: "kang"}]}} =
             CLI.evaluate(["--workflow", multi_worker_wf, "doctor"])

    {:ok, mw_io} = StringIO.open(~s({"threads":[],"unavailableWorkers":[]}))

    mw_plan =
      with_group_leader(mw_io, fn ->
        CLI.evaluate(["--workflow", multi_worker_wf, "plan", "--threads", "-"])
      end)

    StringIO.close(mw_io)

    # ming already holds manual In Progress #20 (1/2 = 50%) while kang is 0/2 (0%),
    # so balanced dispatch routes #10 to kang first (1/2) and #11 to ming (tie -> first worker)
    assert {:ok, %{actions: [mw_dispatch_10, mw_dispatch_11]}} = mw_plan
    assert mw_dispatch_10.issue_ref == "Acme/PowerAgent#10"
    assert mw_dispatch_10.worker == "kang"
    assert hd(mw_dispatch_10.tool_calls).arguments["environmentId"] == "env-kang"
    assert mw_dispatch_11.issue_ref == "Acme/PowerAgent#11"
    assert mw_dispatch_11.worker == "ming"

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
    [launch_call, link_call, rename_call, ungroup_call, unpin_call] = only_dispatch_10.tool_calls
    assert launch_call.arguments["title"] == "[Acme/PowerAgent#10]"
    assert launch_call.arguments["projectId"] == "proj-komp-target"
    assert link_call.arguments["projectId"] == "proj-komp-target"
    assert rename_call.arguments["action"] == "rename"
    assert rename_call.arguments["title"] == "K-10 · Implement V3"

    assert ungroup_call == %{
             tool: "t3_thread_group",
             arguments: %{"threadId" => "$launched.threadId", "action" => "ungroup"}
           }

    assert unpin_call == %{
             tool: "t3_thread_organize",
             arguments: %{"threadId" => "$launched.threadId", "action" => "unpin"}
           }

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
    assert "plan --threads <path|-> [--qa-inbox <dir>]" in commands
    assert Enum.any?(commands, &String.starts_with?(&1, "issue create "))
    assert "issue enroll <ref> --status <state>" in commands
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

  defp qa_workflow(ctx, login \\ nil) do
    text =
      workflow_markdown(ctx.endpoint)
      |> String.replace("hold: [In Review, Test]", "merging: [Merging]\n    hold: [In Review, Test, QA]")
      |> String.replace("  states:", "  qa_rework_login: #{login}\n  states:")

    File.write!(ctx.workflow_path, text)

    fields =
      update_in(
        hd(default_fields()),
        ["options"],
        &(&1 ++ [%{"id" => "opt-qa", "name" => "QA"}, %{"id" => "opt-merging", "name" => "Merging"}])
      )

    Agent.update(ctx.agent, &%{&1 | fields: [fields]})
    ["--workflow", ctx.workflow_path]
  end

  defp qa_item(ctx, from, to, id) do
    event = %{
      "project" => %{"id" => "PVT_1"},
      "id" => id,
      "createdAt" => "2026-12-09T03:00:01Z",
      "previousStatus" => from,
      "status" => to
    }

    item = project_item("PVTI_10", 10, to, extra: %{"timelineItems" => %{"nodes" => [event]}})
    Agent.update(ctx.agent, &%{&1 | items: [item]})
  end

  test "planning reads marked tests and active history without changing inventory", ctx do
    qa_workflow(ctx)
    {:ok, %{config: front}} = SymphonyT3.Core.load_workflow(ctx.workflow_path)
    {:ok, config} = Config.from_workflow(front)
    states = ["Test", "Test", "Backlog", "Backlog", "Merging", "Rework", "Todo"]
    items = for {state, n} <- Enum.with_index(states, 1), do: project_item("item#{n}", n, state)
    Agent.update(ctx.agent, &%{&1 | items: items, queries: []})
    opts = [plan_test_refs: MapSet.new(["Acme/PowerAgent#1"]), managed_refs: MapSet.new(["Acme/PowerAgent#4"])]
    assert {:ok, rows} = GitHubProject.list_issues(config, opts)
    assert length(rows) == 7

    timeline_ids = fn ->
      for {query, vars} <- Agent.get(ctx.agent, & &1.queries),
          query =~ "T3IssueStatusTimelines",
          id <- vars["ids"],
          into: MapSet.new(),
          do: id
    end

    ids = fn ns -> MapSet.new(ns, &Enum.at(items, &1 - 1)["content"]["id"]) end
    assert timeline_ids.() == ids.([1, 4, 5, 6, 7])
    Agent.update(ctx.agent, &%{&1 | queries: []})
    assert {:ok, _} = GitHubProject.list_issues(config, test_events: true)
    assert timeline_ids.() == ids.(1..7)
  end

  test "Test completion verifies the closing actor and the current closure event", ctx do
    prefix = qa_workflow(ctx)

    File.write!(
      ctx.workflow_path,
      String.replace(File.read!(ctx.workflow_path), "  states:", "  test_completion_login: qa-bot\n  states:")
    )

    {:ok, %{config: front}} = SymphonyT3.Core.load_workflow(ctx.workflow_path)
    {:ok, config} = Config.from_workflow(front)

    event = %{
      "project" => %{"id" => "PVT_1"},
      "id" => "Done1",
      "createdAt" => "2026-12-09T03:00:01Z",
      "previousStatus" => "Test",
      "status" => "Done"
    }

    closure = %{
      "nodes" => [%{"id" => "Closed1", "createdAt" => "2026-12-09T03:00:00Z", "actor" => %{"login" => "qa-bot"}}]
    }

    install = fn observed ->
      item =
        project_item("PVTI_10", 10, "Done",
          issue_state: "CLOSED",
          extra: %{"stateReason" => "COMPLETED", "timelineItems" => %{"nodes" => [event]}, "completion" => observed}
        )

      Agent.update(ctx.agent, &%{&1 | items: [item]})
    end

    install.(closure)
    assert {:ok, %{status_transition: %{closed_by: "qa-bot"}}} = GitHubProject.get_issue(config, "Acme/PowerAgent#10")
    opts = [open_only: false, managed_refs: MapSet.new(["Acme/PowerAgent#10"])]
    assert {:ok, [%{status_transition: %{closed_by: "qa-bot"}} = issue]} = GitHubProject.list_issues(config, opts)
    run = [%{managed: true, thread_id: "lead", status: "idle", issue_ref: issue.ref, updated_at: nil}]
    assert [%{action: "release"}] = SymphonyT3.Plan.compute([issue], run, config).actions
    queries = Agent.get(ctx.agent, & &1.queries)

    for name <- ["T3GetIssue", "T3IssueStatusTimelines"] do
      assert Enum.any?(queries, fn {q, _} -> q =~ name and q =~ "CLOSED_EVENT" and q =~ "actor { login }" end)
    end

    for observed <- [
          nil,
          %{"nodes" => []},
          %{"nodes" => [nil]},
          put_in(closure, ["nodes", Access.at(0), "actor"], nil),
          put_in(closure, ["nodes", Access.at(0), "id"], ""),
          put_in(closure, ["nodes", Access.at(0), "createdAt"], "invalid"),
          put_in(closure, ["nodes", Access.at(0), "createdAt"], "2026-12-09T02:00:00Z"),
          put_in(closure, ["nodes", Access.at(0), "createdAt"], "2026-12-09T03:00:02Z")
        ] do
      install.(observed)
      assert {:ok, i} = GitHubProject.get_issue(config, "Acme/PowerAgent#10")
      refute Map.has_key?(i.status_transition, :closed_by)
      assert [%{reason: "qa_closure_mismatch"}] = SymphonyT3.Plan.compute([i], run, config).actions
    end

    install.(put_in(closure, ["nodes", Access.at(0), "actor", "login"], "developer"))
    assert {:ok, i} = GitHubProject.get_issue(config, "Acme/PowerAgent#10")
    assert [%{reason: "qa_closure_mismatch"}] = SymphonyT3.Plan.compute([i], run, config).actions
    Agent.update(ctx.agent, &%{&1 | mutations: []})

    assert {:error, :transition_not_allowed, _, _} =
             CLI.evaluate(prefix ++ ["issue", "status", "Acme/PowerAgent#10", "--from", "Test", "--to", "Done"])

    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "QA cannot be created, enrolled, skipped or used to bypass rework", ctx do
    prefix = qa_workflow(ctx)
    ref = "Acme/PowerAgent#10"

    for target <- ["QA", " qa ", "Qa"] do
      for args <- [
            ["issue", "create", "--title", "blocked", "--body", "body", "--status", target],
            ["issue", "enroll", ref, "--status", target]
          ] do
        assert {:error, :transition_not_allowed, _, _} = CLI.evaluate(prefix ++ args)
      end
    end

    for {from, to} <- [
          {"In Progress", "QA"},
          {"Merging", "QA"},
          {"Todo", "QA"},
          {"In Review", "QA"},
          {"QA", "In Progress"},
          {"QA", "Done"},
          {"QA", "Test"},
          {"QA", "Todo"},
          {"Test", "Todo"},
          {"Test", "Done"},
          {"Test", "QA"},
          {"QA", "Rework"}
        ] do
      assert {:error, :transition_not_allowed, _, _} =
               CLI.evaluate(prefix ++ ["issue", "status", ref, "--from", from, "--to", to])
    end

    assert Agent.get(ctx.agent, & &1.queries) == []
    qa_item(ctx, "Test", "QA", "E2")

    assert {:error, :transition_not_allowed, _, _} =
             CLI.evaluate(prefix ++ ["issue", "enroll", ref, "--status", "Todo"])

    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "guarded Test return claims reject stale, duplicate and non-Test events", ctx do
    prefix = qa_workflow(ctx)

    claim =
      prefix ++
        ["issue", "status", "Acme/PowerAgent#10", "--from", "Rework", "--to", "In Progress", "--from-event", "return-1"]

    assert {:error, :usage, _, _} = CLI.evaluate(claim)

    File.write!(
      ctx.workflow_path,
      String.replace(File.read!(ctx.workflow_path), "  states:", "  budget_shadow: true\n  states:")
    )

    for {from, to, id} <- [
          {"Test", "Rework", "return-2"},
          {"QA", "Rework", "return-1"},
          {"In Review", "Rework", "return-1"},
          {"Rework", "In Progress", "claim-1"}
        ] do
      qa_item(ctx, from, to, id)
      assert {:error, :state_conflict, _, _} = CLI.evaluate(claim)
    end

    assert Agent.get(ctx.agent, & &1.mutations) == []
    qa_item(ctx, "Test", "Rework", "return-1")

    assert {:ok, %{changed: true, rework_event_id: "return-1", project_item_id: "PVTI_10", claim_event_id: nil}} =
             CLI.evaluate(claim)

    assert {:error, :state_conflict, _, _} = CLI.evaluate(claim)
    assert length(Agent.get(ctx.agent, & &1.mutations)) == 1
  end

  test "readback ties the claim to adjacent events from the same project", ctx do
    qa_workflow(ctx)
    config = %{ctx.config | states: Map.put(ctx.config.states, :merging, ["Merging"])}

    events =
      for {from, to, id, time} <- [
            {"Merging", "Test", "test-1", "01"},
            {"Test", "Rework", "return-1", "02"},
            {"Rework", "In Progress", "claim-1", "03"}
          ] do
        %{
          "previousStatus" => from,
          "status" => to,
          "id" => id,
          "createdAt" => "2026-12-09T#{time}:00:00Z",
          "project" => %{"id" => "PVT_1"}
        }
      end

    get = fn nodes ->
      item = project_item("PVTI_10", 10, "In Progress", extra: %{"timelineItems" => %{"nodes" => nodes}})
      Agent.update(ctx.agent, &%{&1 | items: [item]})
      {:ok, issue} = GitHubProject.get_issue(%{config | budget_shadow: true}, "Acme/PowerAgent#10")
      Map.get(issue.status_transition, :rework)
    end

    assert %{id: "return-1", test_started_at: "2026-12-09T01:00:00Z"} = get.(events)
    assert is_nil(get.(tl(events)))
    assert is_nil(get.(List.update_at(events, 0, &put_in(&1, ["project", "id"], "other"))))
    assert is_nil(get.(List.update_at(events, 1, &Map.put(&1, "previousStatus", "QA"))))
    assert is_nil(get.([hd(events) | events]))

    source =
      project_item("PVTI_10", 10, "Rework",
        status_updated_at: "2026-12-09T02:00:00Z",
        extra: %{"timelineItems" => %{"nodes" => Enum.take(events, 2)}}
      )

    readback = project_item("PVTI_10", 10, "In Progress", extra: %{"timelineItems" => %{"nodes" => events}})
    Agent.update(ctx.agent, &Map.merge(&1, %{items: [source], readback_items: [readback]}))

    assert {:ok, %{claim_event_id: "claim-1", test_started_at: "2026-12-09T01:00:00Z"}} =
             GitHubProject.set_status(
               %{config | budget_shadow: true},
               "Acme/PowerAgent#10",
               "Rework",
               "In Progress",
               "return-1"
             )
  end

  test "QA handoff verifies the source event, its predecessor and the QA writer before mutations", ctx do
    prefix = qa_workflow(ctx)

    status = fn from, to, event ->
      CLI.evaluate(
        prefix ++ ["issue", "status", "Acme/PowerAgent#10", "--from", from, "--to", to, "--from-event", event]
      )
    end

    assert {:error, :usage, _, _} = status.("Test", "QA", " ")

    assert {:error, :usage, _, _} =
             CLI.evaluate(
               prefix ++
                 [
                   "issue",
                   "status",
                   "Acme/PowerAgent#10",
                   "--from",
                   "Test",
                   "--to",
                   "QA",
                   "--from-event",
                   "E1",
                   "--from-event",
                   "E2"
                 ]
             )

    assert {:error, :usage, _, _} = status.("Todo", "In Progress", "E0")
    qa_item(ctx, "Todo", "Test", "E1")
    assert {:error, :state_conflict, _, _} = status.("Test", "QA", "E1")
    qa_item(ctx, "Merging", "Test", "E1")
    assert {:error, :state_conflict, _, _} = status.("Test", "QA", "old")
    assert {:error, :transition_not_allowed, _, _} = status.(" test ", "qa", "E1")
    assert Agent.get(ctx.agent, & &1.mutations) == []
    issue = prefix ++ ["issue", "status", "Acme/PowerAgent#10"]
    handoff = issue ++ ["--from", " test ", "--to", "qa", "--from-event", "E1", "--regression-archive", ctx.dir]
    assert {:error, :usage, _, _} = CLI.evaluate(handoff ++ ["--regression-archive", ctx.dir])

    assert {:error, :usage, _, _} =
             CLI.evaluate(issue ++ ["--from", "Test", "--to", "Rework", "--regression-archive", ctx.dir])

    assert {:error, :transition_not_allowed, _, _} = CLI.evaluate(handoff)
    regression_archive(ctx.dir, runtime: %{"environment" => "local"})
    assert {:error, :transition_not_allowed, _, _} = CLI.evaluate(handoff)
    assert Agent.get(ctx.agent, & &1.mutations) == []
    regression_archive(ctx.dir)
    Agent.update(ctx.agent, &%{&1 | queries: [], mode: :new_test_cycle})
    assert {:error, :state_conflict, _, _} = CLI.evaluate(handoff)
    assert Agent.get(ctx.agent, & &1.mutations) == []
    Agent.update(ctx.agent, &%{&1 | mode: :normal})
    assert {:ok, %{changed: true, to: "QA"}} = CLI.evaluate(handoff)
    qa_item(ctx, "Test", "QA", "E2")
    assert {:ok, %{changed: false}} = status.("Test", "QA", "E1")
    assert {:error, :transition_not_allowed, _, _} = status.("QA", "Rework", "E2")
    qa_workflow(ctx, "other")
    assert {:error, :transition_not_allowed, _, _} = status.("QA", "Rework", "E2")

    assert {:ok, %{changed: false}} =
             CLI.evaluate(prefix ++ ["issue", "status", "Acme/PowerAgent#10", "--from", "QA", "--to", "QA"])

    qa_workflow(ctx, "QA-bot")
    Agent.update(ctx.agent, &%{&1 | mode: :transport_gql_error})
    assert {:error, :tracker_error, _, _} = status.("QA", "Rework", "E2")
    Agent.update(ctx.agent, &%{&1 | mode: :normal})
    assert {:error, :state_conflict, _, _} = status.("QA", "Rework", "E1")
    assert length(Agent.get(ctx.agent, & &1.mutations)) == 1
    assert {:ok, %{changed: true, to: "Rework"}} = status.("QA", "Rework", "E2")
    assert length(Agent.get(ctx.agent, & &1.mutations)) == 2
  end

  defp regression_archive(dir, opts \\ []) do
    sha = String.duplicate("a", 40)
    definition = %{"id" => "send", "level" => "business", "required" => true}
    optional = %{"id" => "extra", "level" => "unit", "required" => false}
    result = %{"id" => "send", "level" => "business", "status" => "passed", "artifacts" => ["observations/send.txt"]}
    skipped = %{"id" => "extra", "level" => "unit", "status" => "not_run"}

    plan = %{
      "schemaVersion" => 1,
      "issueRef" => "Acme/PowerAgent#10",
      "testEventId" => "E1",
      "mergedSha" => sha,
      "instanceId" => "stage-a",
      "cases" => [definition, optional]
    }

    runtime = %{
      "environment" => "real",
      "testEventId" => "E1",
      "outcome" => "PASS",
      "instanceId" => "stage-a",
      "deployedSha" => sha,
      "runId" => "R1",
      "startedAt" => "2026-12-09T03:00:02Z",
      "finishedAt" => "2026-12-09T03:00:04Z"
    }

    File.mkdir_p!(Path.join(dir, "observations"))
    File.mkdir_p!(Path.join(dir, "review"))

    files =
      [
        {"frozen.json", Map.merge(plan, opts[:plan] || %{})},
        {"runtime.json", Map.merge(runtime, opts[:runtime] || %{})},
        {"observations/send.txt", "fixture business observation"}
      ] ++ Keyword.get(opts, :extra_files, [])

    artifacts =
      Enum.map(files, fn {path, value} ->
        bytes = Jason.encode!(value)
        File.write!(Path.join(dir, path), bytes)

        %{
          "path" => path,
          "bytes" => byte_size(bytes),
          "sha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
        }
      end)

    manifest = %{
      "schemaVersion" => 1,
      "id" => "R1",
      "candidate" => %{"commit" => sha, "dirty" => false},
      "artifacts" => artifacts,
      "plan" => %{"artifact" => "frozen.json", "sha256" => hd(artifacts)["sha256"]},
      "review" => %{"decision" => "accepted", "reviewer" => "Verifier", "artifacts" => ["observations/send.txt"]},
      "results" => [Map.merge(result, opts[:result] || %{}), skipped]
    }

    File.write!(Path.join(dir, "manifest.json"), Jason.encode!(Map.merge(manifest, opts[:manifest] || %{})))
  end

  test "only current, complete real-environment regression evidence can move Test to QA", ctx do
    prefix = qa_workflow(ctx)
    qa_item(ctx, "Merging", "Test", "E1")

    args =
      prefix ++
        [
          "issue",
          "status",
          "Acme/PowerAgent#10",
          "--from",
          "Test",
          "--to",
          "QA",
          "--from-event",
          "E1",
          "--regression-archive",
          ctx.dir
        ]

    reject = fn -> assert {:error, :transition_not_allowed, _, _} = CLI.evaluate(args) end

    for overrides <- [
          [plan: %{"testEventId" => "stale"}],
          [plan: %{"issueRef" => "Other/Repo#10"}],
          [plan: %{"mergedSha" => String.duplicate("b", 40)}],
          [plan: %{"cases" => nil}],
          [plan: %{"cases" => [%{}]}],
          [plan: %{"cases" => [%{"id" => "send", "level" => "unit", "required" => true}]}],
          [runtime: %{"environment" => "fixture"}],
          [runtime: %{"testEventId" => "stale"}],
          [runtime: %{"outcome" => "NOT_RUN"}],
          [runtime: %{"instanceId" => "other"}],
          [runtime: %{"deployedSha" => String.duplicate("c", 40)}],
          [runtime: %{"runId" => "wrong"}],
          [runtime: %{"startedAt" => "2026-12-09T03:00:00Z"}],
          [runtime: %{"finishedAt" => nil}],
          [runtime: %{"finishedAt" => "2026-12-09T03:00:01Z"}],
          [result: %{"status" => "failed"}],
          [result: %{"status" => "not_run"}],
          [result: %{"status" => "blocked"}],
          [result: %{"id" => "extra"}],
          [result: %{"artifacts" => ["frozen.json"]}],
          [result: %{"artifacts" => ["missing"]}],
          [manifest: %{"artifacts" => nil}],
          [manifest: %{"results" => []}],
          [manifest: %{"artifacts" => [%{"path" => "../escape", "bytes" => 1, "sha256" => "x"}]}]
        ] do
      regression_archive(ctx.dir, overrides)
      reject.()
    end

    regression_archive(ctx.dir)
    File.write!(Path.join(ctx.dir, "observations/send.txt"), "tampered")
    reject.()
    regression_archive(ctx.dir)
    File.rm!(Path.join(ctx.dir, "runtime.json"))
    File.ln_s!("frozen.json", Path.join(ctx.dir, "runtime.json"))
    reject.()
    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  defp qa_pool(ctx) do
    prefix = qa_workflow(ctx)

    workers = """
      workers:
        - id: ming
          t3_project_id: proj-ming
          max_concurrent_agents: 1
        - id: kang
          environment_id: env-kang
          t3_project_id: proj-kang
          workflow_path: /opt/worker/WORKFLOW.md
          cli_path: /opt/bin/symphony-t3
          max_concurrent_agents: 1
    """

    wf = File.read!(ctx.workflow_path)
    File.write!(ctx.workflow_path, String.replace(wf, "  states:", workers <> "  states:"))
    qa_item(ctx, "Merging", "Test", "E1")
    prefix
  end

  defp qa_lead(worker) do
    %{
      "worker" => worker,
      "projectId" => "proj-#{worker}",
      "threadId" => "original",
      "activeRunId" => nil,
      "pendingRequestCount" => 0,
      "status" => "completed",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#10",
      "issues" => [%{"scope" => "Acme/PowerAgent", "key" => "10"}]
    }
  end

  defp publish(ctx, worker, opts \\ []) do
    archive = Path.join(ctx.dir, opts[:name] || "bundle")
    regression_archive(archive, opts)
    hash = :crypto.hash(:sha256, File.read!(Path.join(archive, "manifest.json"))) |> Base.encode16(case: :lower)

    ready = %{
      "schemaVersion" => 1,
      "projectId" => "PVT_1",
      "issueRef" => "Acme/PowerAgent#10",
      "testEventId" => "E1",
      "instanceId" => "stage-a",
      "mergedSha" => String.duplicate("a", 40),
      "runId" => "R1",
      "manifestSha256" => hash,
      "worker" => worker,
      "threadId" => "original"
    }

    ready = if worker == "kang", do: Map.put(ready, "workerArchive", "/opt/archive/R1"), else: ready
    File.write!(Path.join(archive, "ready.json"), Jason.encode!(Map.merge(ready, opts[:marker] || %{})))
  end

  defp qa_args(ctx, threads, unavailable \\ []) do
    path = Path.join(ctx.dir, "snapshot.json")

    File.write!(
      path,
      Jason.encode!(%{"threads" => threads, "unavailableWorkers" => unavailable, "observedWorkers" => ["ming", "kang"]})
    )

    ["--threads", path, "--qa-inbox", ctx.dir]
  end

  test "only a unique, observed, idle original Lead can claim verified evidence once across the worker pool", ctx do
    prefix = qa_pool(ctx)
    owner = qa_lead("kang")
    local = qa_lead("ming")
    publish(ctx, "kang")
    publish(ctx, "kang", name: "copy")
    plan = fn threads -> CLI.evaluate(prefix ++ ["plan"] ++ qa_args(ctx, threads)) end
    assert {:ok, %{actions: [%{reason: "qa_owner_missing_or_ambiguous"}]}} = plan.([owner, local])
    assert {:ok, %{actions: [%{reason: "qa_owner_conflict"}]}} = plan.([local])
    assert {:ok, %{actions: [%{reason: "qa_owner_missing_or_ambiguous"}]}} = plan.([])

    assert {:ok, %{actions: [%{reason: "qa_incomplete_pool"}]}} =
             CLI.evaluate(prefix ++ ["plan"] ++ qa_args(ctx, [owner], ["ming"]))

    flags = qa_args(ctx, [owner])

    for partial <- [%{}, %{"observedWorkers" => ["kang"]}, %{"nextCursor" => 8, "observedWorkers" => ["ming", "kang"]}] do
      File.write!(Enum.at(flags, 1), Jason.encode!(Map.put(partial, "threads", [owner])))
      assert {:ok, %{actions: [%{reason: "qa_incomplete_pool"}]}} = CLI.evaluate(prefix ++ ["plan"] ++ flags)
    end

    for fields <- [
          %{"activeRunId" => "running"},
          %{"pendingRequestCount" => 1},
          %{"blockedOnThreadWait" => true},
          %{"pendingBackgroundTasks" => [%{}]},
          %{"waitingForInput" => true},
          %{"projectId" => "other"},
          %{"pendingQuestionRequestIds" => ["question"]},
          %{"archived" => true},
          %{"snoozed" => true}
        ] do
      assert {:ok, %{actions: []}} = plan.([Map.merge(owner, fields)])
    end

    for status <- ~w(preparing queued starting running waiting interrupted cancelled rolled_back) do
      assert {:ok, %{actions: []}} = plan.([%{owner | "status" => status}])
    end

    busy = %{owner | "threadId" => "other", "issue_ref" => "Acme/PowerAgent#22", "issues" => [], "status" => "running"}
    assert {:ok, %{actions: [], summary: %{skipped_capacity: 1}}} = plan.([owner, busy])
    assert {:ok, %{actions: [%{action: "qa_ready", tool_calls: []} = candidate], summary: summary}} = plan.([owner])
    assert candidate.worker == "kang"
    assert summary.available_slots_after == 1
    assert {:ok, %{actions: [^candidate]}} = plan.([owner])
    claim = prefix ++ ["qa", "claim", candidate.claim_id]
    assert {:error, :state_conflict, _, _} = CLI.evaluate(claim ++ qa_args(ctx, [%{owner | "status" => "queued"}]))

    args = claim ++ qa_args(ctx, [owner])
    outcomes = 1..2 |> Task.async_stream(fn _ -> CLI.evaluate(args) end, ordered: false) |> Enum.map(&elem(&1, 1))

    assert [{:ok, %{tool_calls: [%{tool: "t3_thread_send", arguments: args}]}}] =
             Enum.filter(outcomes, &(elem(&1, 0) == :ok))

    assert Enum.any?(outcomes, &match?({:error, :state_conflict, _, _}, &1))
    assert args["threadId"] == "original"
    assert args["environmentId"] == "env-kang"
    assert args["clientRequestId"] == candidate.client_request_id
    assert args["message"] =~ "/opt/bin/symphony-t3"
    assert args["message"] =~ ~s(--from Test --to QA --from-event "E1" --regression-archive "/opt/archive/R1")
    assert {:ok, %{actions: [%{reason: "qa_outcome_pending", tool_calls: []}]}} = plan.([owner])
    assert {:error, :state_conflict, _, _} = CLI.evaluate(claim ++ qa_args(ctx, [owner]))

    qa_item(ctx, "Merging", "Test", "E2")
    assert {:ok, %{actions: []}} = plan.([owner])
    change = %{"testEventId" => "E2"}
    publish(ctx, "kang", marker: change, plan: change, runtime: change)
    assert {:ok, %{actions: [%{action: "qa_ready"} = next]}} = plan.([owner])
    refute next.client_request_id == candidate.client_request_id
    assert {:error, :state_conflict, _, _} = CLI.evaluate(claim ++ qa_args(ctx, [owner]))
    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "planning ignores foreign, unsealed and stale archives and rejects wrong versions or incomplete journeys", ctx do
    prefix = qa_pool(ctx)
    args = qa_args(ctx, [qa_lead("ming")])
    plan = fn -> CLI.evaluate(prefix ++ ["plan"] ++ args) end
    assert {:ok, %{actions: []}} = plan.()

    for mismatch <- [%{"projectId" => "wrong"}, %{"issueRef" => "other/repo#10"}, %{"testEventId" => "old"}] do
      publish(ctx, "ming", marker: mismatch)
      assert {:ok, %{actions: []}} = plan.()
    end

    for overrides <- [
          [marker: %{"runId" => "R2"}],
          [marker: %{"threadId" => "bad\ntext"}],
          [marker: %{"worker" => "foreign"}],
          [marker: %{"instanceId" => "other"}],
          [marker: %{"manifestSha256" => "other"}],
          [marker: %{"mergedSha" => String.duplicate("b", 40)}],
          [runtime: %{"environment" => "mock"}],
          [runtime: %{"deployedSha" => String.duplicate("b", 40)}],
          [manifest: %{"results" => []}],
          [result: %{"status" => "failed"}],
          [plan: %{"issueRef" => "other/repo#10"}],
          [runtime: %{"testEventId" => "old"}]
        ] do
      publish(ctx, "ming", overrides)
      assert {:ok, %{actions: [%{reason: "qa_invalid_evidence"}]}} = plan.()
    end

    publish(ctx, "kang", marker: %{"workerArchive" => "/evil/../unsafe"})
    assert {:ok, %{actions: [%{reason: "qa_invalid_evidence"}]}} = plan.()
    publish(ctx, "ming")

    for previous <- ["", "Todo"] do
      qa_item(ctx, previous, "Test", "E1")
      assert {:ok, %{actions: []}} = plan.()
    end

    qa_item(ctx, "Merging", "Test", "E1")
    assert {:ok, %{actions: [%{claim_id: id}]}} = plan.()
    claim = prefix ++ ["qa", "claim", id] ++ args
    Agent.update(ctx.agent, &%{&1 | mode: :gql_not_found})
    assert {:error, :not_found, _, _} = CLI.evaluate(claim)
    Agent.update(ctx.agent, &%{&1 | mode: :normal})
    publish(ctx, "kang", name: "copy")
    assert {:ok, %{actions: [%{reason: "qa_ambiguous_evidence"}]}} = plan.()
    assert {:error, :state_conflict, _, _} = CLI.evaluate(claim)
    File.rm_rf!(Path.join(ctx.dir, "copy"))
    assert {:ok, %{tool_calls: [%{arguments: call}]}} = CLI.evaluate(claim)
    refute Map.has_key?(call, "environmentId")
    assert call["message"] =~ Path.join(ctx.dir, "bundle")
    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "a complete pending run can wake only its frozen Lead for review, never write QA", ctx do
    prefix = qa_pool(ctx)
    flags = qa_args(ctx, [qa_lead("kang")])
    frozen = %{"projectId" => nil, "projectItemId" => "PVTI_10", "leadThreadId" => "original"}
    pending = %{"review" => %{"decision" => "pending", "reviewer" => nil, "artifacts" => []}}

    for {changes, marker} <- [
          {%{"projectId" => "other"}, %{}},
          {%{"projectItemId" => "foreign"}, %{}},
          {%{"leadThreadId" => "another"}, %{}},
          {%{}, %{"reviewDecision" => "accepted"}},
          {%{}, %{"outcome" => "FAIL"}},
          {%{}, %{"planSha256" => "mismatch"}}
        ] do
      publish(ctx, "kang", plan: Map.merge(frozen, changes), manifest: pending, marker: marker)
      assert {:ok, %{actions: [%{reason: "qa_invalid_evidence"}]}} = CLI.evaluate(prefix ++ ["plan"] ++ flags)
    end

    publish(ctx, "kang", plan: frozen, manifest: pending, runtime: %{"outcome" => "NOT_RUN"})
    assert {:ok, %{actions: [%{reason: "qa_invalid_evidence"}]}} = CLI.evaluate(prefix ++ ["plan"] ++ flags)
    publish(ctx, "kang", plan: frozen, manifest: pending, marker: %{"reviewDecision" => "pending", "outcome" => "PASS"})

    assert {:ok, %{actions: [%{claim_id: id, review_decision: "pending", tool_calls: []}]}} =
             CLI.evaluate(prefix ++ ["plan"] ++ flags)

    assert {:ok, %{tool_calls: [%{arguments: args}]}} = CLI.evaluate(prefix ++ ["qa", "claim", id] ++ flags)
    assert args["message"] =~ "reviewed copy"
    refute args["message"] =~ ~s(--regression-archive "/opt/archive/R1")
    assert args["environmentId"] == "env-kang"
    assert {:ok, %{actions: [%{reason: "qa_outcome_pending"}]}} = CLI.evaluate(prefix ++ ["plan"] ++ flags)
    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "real PASS with no accepted evidence review cannot write QA even through direct CLI", ctx do
    prefix = qa_pool(ctx)

    command =
      prefix ++
        [
          "issue",
          "status",
          "Acme/PowerAgent#10",
          "--from",
          "Test",
          "--to",
          "QA",
          "--from-event",
          "E1",
          "--regression-archive",
          ctx.dir
        ]

    for review <- [
          %{"decision" => "pending", "reviewer" => nil, "artifacts" => []},
          nil,
          %{"decision" => "changes_requested"},
          %{"decision" => "accepted", "reviewer" => "a", "artifacts" => ["missing"]}
        ] do
      regression_archive(ctx.dir, manifest: %{"review" => review})
      assert {:error, :transition_not_allowed, _, _} = CLI.evaluate(command)
    end

    for bad_plan <- [%{"projectId" => "other"}, %{"projectItemId" => "PVTI_other"}] do
      regression_archive(ctx.dir, plan: bad_plan)
      assert {:error, :transition_not_allowed, _, _} = CLI.evaluate(command)
    end

    assert Agent.get(ctx.agent, & &1.mutations) == []
    regression_archive(ctx.dir, plan: %{"projectId" => "PVT_1", "projectItemId" => "PVTI_10"})
    assert {:ok, %{changed: true, to: "QA"}} = CLI.evaluate(command)
  end

  test "a KOMP projection points the remote Lead to the worker original", ctx do
    prefix = qa_pool(ctx)
    flags = qa_args(ctx, [qa_lead("kang")])
    remote = "/private/qa/runs/R1"

    publish(ctx, "kang",
      plan: %{"projectItemId" => "PVTI_10", "leadThreadId" => "original"},
      manifest: %{"review" => %{"decision" => "pending", "reviewer" => nil, "artifacts" => []}},
      marker: %{"archiveDirectory" => remote}
    )

    assert {:ok, %{actions: [%{reason: "qa_invalid_evidence"}]}} = CLI.evaluate(prefix ++ ["plan"] ++ flags)
    path = Path.join(ctx.dir, "bundle/ready.json")
    marker = path |> File.read!() |> Jason.decode!() |> Map.delete("workerArchive")
    File.write!(path, Jason.encode!(marker))
    assert {:ok, %{actions: [%{archive: ^remote, claim_id: id}]}} = CLI.evaluate(prefix ++ ["plan"] ++ flags)
    assert {:ok, %{tool_calls: [%{arguments: call}]}} = CLI.evaluate(prefix ++ ["qa", "claim", id] ++ flags)
    assert call["environmentId"] == "env-kang"
    assert call["message"] =~ remote
    refute call["message"] =~ ctx.dir
  end

  test "the local Lead must review the matching original outside the controller inbox", ctx do
    prefix = qa_pool(ctx)
    args = qa_args(ctx, [qa_lead("ming")])
    inbox = Path.join(ctx.dir, "inbox")
    flags = List.replace_at(args, -1, inbox)
    plan = fn -> CLI.evaluate(prefix ++ ["plan"] ++ flags) end
    original = Path.join(ctx.dir, "runs/R1")
    bundle = Path.join(inbox, "bundle")

    opts = [
      plan: %{"projectItemId" => "PVTI_10", "leadThreadId" => "original"},
      manifest: %{"review" => %{"decision" => "pending", "reviewer" => nil, "artifacts" => []}}
    ]

    regression_archive(original, opts)
    publish_local = fn marker -> publish(%{ctx | dir: inbox}, "ming", Keyword.put(opts, :marker, marker)) end

    for marker <- [
          %{},
          %{"archiveDirectory" => bundle},
          %{"archiveDirectory" => original <> "/../R1"},
          %{"archiveDirectory" => original, "workerArchive" => "/wrong"},
          %{"archiveDirectory" => original <> "-missing"}
        ] do
      publish_local.(marker)
      assert {:ok, %{actions: [%{reason: "qa_invalid_evidence"}]}} = plan.()
    end

    publish_local.(%{"archiveDirectory" => original})
    assert {:ok, %{actions: [%{archive: ^original, claim_id: id}]}} = plan.()
    command = prefix ++ ["qa", "claim", id] ++ flags

    File.write!(Path.join(original, "observations/send.txt"), "changed")
    assert {:error, :state_conflict, _, _} = CLI.evaluate(command)
    regression_archive(original, opts)
    File.write!(Path.join(original, "ready.json"), "{}")
    assert {:error, :state_conflict, _, _} = CLI.evaluate(command)
    File.rm!(Path.join(original, "ready.json"))

    regression_archive(original, Keyword.update!(opts, :manifest, &Map.put(&1, "scope", "changed")))
    assert {:error, :state_conflict, _, _} = CLI.evaluate(command)
    assert Path.wildcard(Path.join(inbox, ".qa-attempt-*")) == []
    regression_archive(original, opts)
    assert {:ok, %{tool_calls: [%{arguments: call}]}} = CLI.evaluate(command)
    assert call["message"] =~ original
    refute call["message"] =~ bundle
    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "a Lead-bound acceptance needs a separate review and a reference to the same run", ctx do
    prefix = qa_pool(ctx)
    flags = qa_args(ctx, [qa_lead("kang")])
    frozen = %{"projectItemId" => "PVTI_10", "leadThreadId" => "original"}
    previous = %{"id" => "R1", "manifestSha256" => String.duplicate("f", 64)}
    review = %{"decision" => "accepted", "reviewer" => "Lead", "artifacts" => ["review/lead-review.json"]}
    accepted = %{"previous" => previous, "review" => review}
    opts = [plan: frozen, extra_files: [{"review/lead-review.json", %{"decision" => "accepted"}}]]

    for invalid <- [
          Map.delete(accepted, "previous"),
          put_in(accepted, ["previous", "id"], "R2"),
          put_in(accepted, ["previous", "manifestSha256"], "invalid"),
          put_in(accepted, ["review", "artifacts"], ["observations/send.txt"])
        ] do
      publish(ctx, "kang", Keyword.put(opts, :manifest, invalid))
      assert {:ok, %{actions: [%{reason: "qa_invalid_evidence"}]}} = CLI.evaluate(prefix ++ ["plan"] ++ flags)
    end

    publish(ctx, "kang", Keyword.put(opts, :manifest, accepted))
    assert {:ok, %{actions: [%{review_decision: "accepted"}]}} = CLI.evaluate(prefix ++ ["plan"] ++ flags)
    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "single worker rechecks the item and archive after the dry plan", ctx do
    prefix = qa_workflow(ctx)
    qa_item(ctx, "Merging", "Test", "E1")
    lead = Map.drop(qa_lead("ming"), ["worker", "projectId"])
    args = qa_args(ctx, [lead])
    publish(ctx, "default", manifest: %{"review" => %{"decision" => "pending"}})
    assert {:ok, %{actions: [%{reason: "qa_invalid_evidence"}]}} = CLI.evaluate(prefix ++ ["plan"] ++ args)
    publish(ctx, "default")
    assert {:ok, %{actions: [%{claim_id: id}]}} = CLI.evaluate(prefix ++ ["plan"] ++ args)
    claim = prefix ++ ["qa", "claim", id] ++ args
    File.write!(Path.join(ctx.dir, "bundle/observations/send.txt"), "changed after plan")
    assert {:error, :state_conflict, _, _} = CLI.evaluate(claim)
    publish(ctx, "default")

    Agent.update(ctx.agent, fn state ->
      %{state | mode: :new_test_cycle, queries: [{"T3GetIssue", %{}}, {"T3GetIssue", %{}}]}
    end)

    assert {:error, :state_conflict, _, _} = CLI.evaluate(claim)
    assert Path.wildcard(Path.join(ctx.dir, ".qa-attempt-*")) == []
    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "no QA configuration or no explicit inbox leaves the ordinary planner alone", ctx do
    prefix = ["--workflow", ctx.workflow_path]
    assert {:error, :invalid_config, _, _} = CLI.evaluate(prefix ++ ["qa", "inventory"])
    assert {:error, :invalid_config, _, _} = CLI.evaluate(prefix ++ ["plan"] ++ qa_args(ctx, []))
    qa_pool(ctx)
    publish(ctx, "ming")
    args = qa_args(ctx, [qa_lead("ming")])
    assert {:ok, %{actions: []}} = CLI.evaluate(prefix ++ ["plan"] ++ Enum.take(args, 2))
    assert {:error, :usage, _, _} = CLI.evaluate(prefix ++ ["qa", "claim", "id"] ++ Enum.take(args, 2))
    assert {:error, :invalid_config, _, _} = CLI.evaluate(prefix ++ ["plan"] ++ List.replace_at(args, 3, "relative"))
    assert {:error, :usage, _, _} = CLI.evaluate(prefix ++ ["plan"] ++ args ++ ["--qa-inbox", ctx.dir])

    File.write!(
      ctx.workflow_path,
      String.replace(File.read!(ctx.workflow_path), "  states:", "  assignees: [someone]\n  states:")
    )

    assert {:ok, %{actions: [%{reason: "qa_ineligible"}]}} = CLI.evaluate(prefix ++ ["plan"] ++ args)
    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "read-only Test inventory separates event sources and does not require valid archives", ctx do
    prefix = qa_workflow(ctx)
    qa_item(ctx, "Merging", "Test", "E1")

    Agent.update(ctx.agent, fn s ->
      [item] = s.items
      event = hd(item["content"]["timelineItems"]["nodes"])

      extras =
        for {n, previous} <- [{11, ""}, {12, "Todo"}, {13, nil}] do
          nodes = if previous, do: [%{event | "previousStatus" => previous}], else: []
          project_item("PVTI_#{n}", n, "Test", extra: %{"timelineItems" => %{"nodes" => nodes}})
        end

      %{s | items: [item | extras] ++ [project_item("PVTI_14", 14, "Todo")]}
    end)

    assert {:ok, %{items: items, counts: counts}} = CLI.evaluate(prefix ++ ["qa", "inventory"])

    assert Enum.map(items, & &1.classification) == [
             "from_merging",
             "missing_previous",
             "other_source",
             "unverified_event"
           ]

    assert counts["from_merging"] == 1
    assert hd(items).event_id == "E1"
    assert Agent.get(ctx.agent, & &1.mutations) == []
  end

  test "plan reads QA closure events only for matching unarchived managed issues", ctx do
    prefix = qa_workflow(ctx)
    qa_item(ctx, "QA", "Done", "E3")

    Agent.update(ctx.agent, fn state ->
      [done] = state.items
      done = update_in(done, ["content"], &Map.merge(&1, %{"state" => "CLOSED", "stateReason" => "COMPLETED"}))
      %{state | items: [done, project_item("PVTI_11", 11, "Done", issue_state: "CLOSED")]}
    end)

    path = Path.join(ctx.dir, "threads.json")

    File.write!(
      path,
      Jason.encode!([
        %{
          "threadId" => "run",
          "managed" => true,
          "status" => "idle",
          "issues" => [
            %{
              "tracker" => "github",
              "host" => "github.com",
              "scope" => "Acme/PowerAgent",
              "key" => "10",
              "url" => "https://github.com/Acme/PowerAgent/issues/10"
            }
          ]
        }
      ])
    )

    assert {:ok, %{actions: [%{action: "release", thread_id: "run"}]}} =
             CLI.evaluate(prefix ++ ["plan", "--threads", path])

    assert [%{"ids" => ["I_10"]}] =
             for({query, vars} <- Agent.get(ctx.agent, & &1.queries), query =~ "T3IssueStatusTimelines", do: vars)

    assert Agent.get(ctx.agent, & &1.mutations) == []
  end
end
