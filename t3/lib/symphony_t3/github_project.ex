defmodule SymphonyT3.GitHubProject do
  @moduledoc """
  GitHub Issues and Projects V2 GraphQL adapter with read-before-write
  and read-after-write status verification.
  """

  alias SymphonyT3.Config
  alias SymphonyT3.Core
  alias SymphonyT3.IssueRef
  alias SymphonyT3.Regression

  @max_status_event_lag_ms 15_000
  @status_timeline_batch_size 25

  @status_timeline_fields """
  timelineItems(last: 5, itemTypes: [PROJECT_V2_ITEM_STATUS_CHANGED_EVENT]) {
    nodes {
      ... on ProjectV2ItemStatusChangedEvent {
        id
        project { id }
        createdAt
        status
        previousStatus
      }
    }
  }
  """

  @completion_fields """
  completion: timelineItems(last: 1, itemTypes: [CLOSED_EVENT]) {
    nodes {
      ... on ClosedEvent {
        id
        createdAt
        actor { login }
      }
    }
  }
  """

  @issue_status_timelines_query """
  query T3IssueStatusTimelines($ids: [ID!]!) {
    nodes(ids: $ids) {
      ... on Issue {
        id
        __T3_COMPLETION__
        timelineItems(last: 5, itemTypes: [PROJECT_V2_ITEM_STATUS_CHANGED_EVENT]) {
          nodes {
            ... on ProjectV2ItemStatusChangedEvent {
              id
              project { id }
              createdAt
              status
              previousStatus
            }
          }
        }
      }
    }
  }
  """

  @project_fields_query """
  query T3ProjectFields($projectId: ID!, $after: String) {
    node(id: $projectId) {
      __typename
      ... on ProjectV2 {
        id
        title
        fields(first: 100, after: $after) {
          pageInfo {
            hasNextPage
            endCursor
          }
          nodes {
            __typename
            ... on ProjectV2SingleSelectField {
              id
              name
              options {
                id
                name
              }
            }
          }
        }
      }
    }
  }
  """

  @project_items_query """
  query T3ProjectItems($projectId: ID!, $statusFieldName: String!, $after: String) {
    node(id: $projectId) {
      __typename
      ... on ProjectV2 {
        id
        items(first: 100, after: $after) {
          pageInfo {
            hasNextPage
            endCursor
          }
          nodes {
            id
            fieldValueByName(name: $statusFieldName) {
              ... on ProjectV2ItemFieldSingleSelectValue {
                name
                optionId
                updatedAt
                field {
                  ... on ProjectV2SingleSelectField {
                    id
                  }
                }
              }
            }
            content {
              __typename
              ... on Issue {
                id
                number
                title
                body
                url
                state
                stateReason
                createdAt
                updatedAt
                repository {
                  nameWithOwner
                }
                assignees(first: 20) {
                  nodes {
                    login
                  }
                }
                labels(first: 100) {
                  pageInfo {
                    hasNextPage
                  }
                  nodes {
                    name
                  }
                }
                blockedBy(first: 20) {
                  pageInfo {
                    hasNextPage
                  }
                  nodes {
                    number
                    state
                    repository {
                      nameWithOwner
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
  """

  @get_issue_query """
  query T3GetIssue($owner: String!, $name: String!, $number: Int!, $statusFieldName: String!, $after: String) {
    repository(owner: $owner, name: $name) {
      issue(number: $number) {
        id
        number
        title
        body
        url
        state
        stateReason
        __T3_STATUS_TIMELINE__
        createdAt
        updatedAt
        repository {
          nameWithOwner
        }
        assignees(first: 20) {
          nodes {
            login
          }
        }
        labels(first: 100) {
          pageInfo {
            hasNextPage
          }
          nodes {
            name
          }
        }
        blockedBy(first: 20) {
          pageInfo {
            hasNextPage
          }
          nodes {
            number
            state
            repository {
              nameWithOwner
            }
          }
        }
        projectItems(first: 100, after: $after) {
          pageInfo {
            hasNextPage
            endCursor
          }
          nodes {
            id
            project {
              id
            }
            fieldValueByName(name: $statusFieldName) {
              ... on ProjectV2ItemFieldSingleSelectValue {
                name
                optionId
                updatedAt
                field {
                  ... on ProjectV2SingleSelectField {
                    id
                  }
                }
              }
            }
          }
        }
      }
    }
  }
  """

  @repo_metadata_query """
  query T3RepoCreateMetadata($owner: String!, $name: String!, $labelsAfter: String) {
    repository(owner: $owner, name: $name) {
      id
      labels(first: 100, after: $labelsAfter) {
        pageInfo {
          hasNextPage
          endCursor
        }
        nodes {
          id
          name
        }
      }
    }
  }
  """

  @user_by_login_query """
  query T3UserByLogin($login: String!) {
    user(login: $login) {
      id
      login
    }
  }
  """

  @create_issue_mutation """
  mutation T3CreateIssue(
    $repositoryId: ID!
    $title: String!
    $body: String!
    $labelIds: [ID!]
    $assigneeIds: [ID!]
  ) {
    createIssue(
      input: {
        repositoryId: $repositoryId
        title: $title
        body: $body
        labelIds: $labelIds
        assigneeIds: $assigneeIds
      }
    ) {
      issue {
        id
        number
        title
        url
      }
    }
  }
  """

  @add_project_item_mutation """
  mutation T3AddProjectItem($projectId: ID!, $contentId: ID!) {
    addProjectV2ItemById(input: { projectId: $projectId, contentId: $contentId }) {
      item {
        id
      }
    }
  }
  """

  @update_status_mutation """
  mutation T3UpdateStatus($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
    updateProjectV2ItemFieldValue(
      input: {
        projectId: $projectId
        itemId: $itemId
        fieldId: $fieldId
        value: { singleSelectOptionId: $optionId }
      }
    ) {
      projectV2Item {
        id
      }
    }
  }
  """

  @type error_tuple :: {:error, atom(), String.t(), map()}

  @spec doctor(Config.t()) :: {:ok, map()} | error_tuple()
  def doctor(%Config{} = config) do
    with {:ok, token} <- fetch_token(config),
         {:ok, project} <- fetch_project_fields(config, token, nil, []),
         {:ok, field} <- select_status_field(project.fields, config),
         {:ok, options} <- verify_all_options(field, config) do
      {:ok,
       %{
         project_id: project.id,
         project_title: project.title,
         t3_project_id: config.t3_project_id,
         thread_title_prefix: config.thread_title_prefix,
         assignees: config.assignees,
         exclude_labels: config.exclude_labels,
         workers: config.workers,
         status_field_id: field["id"],
         status_field_name: field["name"],
         options: options,
         runtime: Core.runtime_status()
       }}
    end
  end

  @spec list_issues(Config.t(), keyword()) :: {:ok, [map()]} | error_tuple()
  def list_issues(%Config{} = config, opts \\ []) when is_list(opts) do
    open_only = Keyword.get(opts, :open_only, true)
    statuses = Keyword.get(opts, :statuses)

    with {:ok, token} <- fetch_token(config),
         {:ok, field} <- resolve_status_field(config, token),
         {:ok, items} <- fetch_project_items(config, token, field["name"], nil, []),
         {:ok, issues} <- normalize_project_items(items, config, field) do
      issues
      |> filter_and_sort_issues(open_only, statuses)
      |> hydrate_status_transitions(config, token, opts)
    end
  end

  @spec get_issue(Config.t(), String.t()) :: {:ok, map()} | error_tuple()
  def get_issue(%Config{} = config, raw_ref) when is_binary(raw_ref) do
    with {:ok, parsed} <- parse_issue_ref(raw_ref, config),
         {:ok, token} <- fetch_token(config),
         {:ok, field} <- resolve_status_field(config, token) do
      fetch_single_project_issue(config, token, parsed, field)
    end
  end

  @spec set_status(Config.t(), String.t(), String.t(), String.t()) :: {:ok, map()} | error_tuple()
  @spec set_status(Config.t(), String.t(), String.t(), String.t(), String.t() | nil) :: {:ok, map()} | error_tuple()
  @spec set_status(Config.t(), String.t(), String.t(), String.t(), String.t() | nil, Path.t() | nil) ::
          {:ok, map()} | error_tuple()
  def set_status(%Config{} = config, raw_ref, from, to, event \\ nil, archive \\ nil)
      when is_binary(raw_ref) and is_binary(from) and is_binary(to) do
    with {:ok, canonical_from, canonical_to} <- validate_transition_states(config, from, to),
         :ok <- validate_qa_move(config, canonical_from, canonical_to, event, archive),
         {:ok, parsed} <- parse_issue_ref(raw_ref, config),
         {:ok, token} <- fetch_token(config),
         :ok <- authorize_qa_rework(config, token, canonical_from, canonical_to),
         {:ok, field} <- resolve_status_field(config, token),
         {:ok, issue} <- fetch_single_project_issue(config, token, parsed, field),
         :ok <- ensure_issue_open(issue),
         :ok <- check_handoff_event(issue, canonical_from, canonical_to, event),
         :ok <-
           check_regression(config, issue, canonical_from, canonical_to, archive, fn ->
             fetch_single_project_issue(config, token, parsed, field)
           end),
         {:ok, data, readback} <-
           apply_or_skip_transition(config, token, parsed, field, issue, canonical_from, canonical_to) do
      {:ok, bind_rework_claim(data, issue, event, readback)}
    end
  end

  defp bind_rework_claim(receipt, issue, event, readback) do
    if is_binary(event) and same_name?(receipt.from, "Rework") do
      cycle = confirmed_claim(readback, issue, event)

      Map.merge(receipt, %{
        rework_event_id: event,
        rework_created_at: issue.status_transition.created_at,
        claim_event_id: cycle[:id],
        test_started_at: get_in(cycle, [:rework, :test_started_at]),
        project_item_id: issue.project_item_id
      })
    else
      receipt
    end
  end

  defp confirmed_claim(readback, issue, event) do
    item = issue.project_item_id

    case readback do
      %{project_item_id: ^item, status_transition: %{rework: %{id: ^event}} = cycle} -> cycle
      _ -> nil
    end
  end

  @spec create_issue(Config.t(), map()) :: {:ok, map()} | error_tuple()
  def create_issue(%Config{} = config, %{title: title, body: body, status: raw_status} = attrs)
      when is_binary(title) and is_binary(body) and is_binary(raw_status) do
    labels = normalize_requested_values(Map.get(attrs, :labels, []))
    assignees = normalize_requested_values(Map.get(attrs, :assignees, []))

    with :ok <- ensure_initial_status_allowed(config, raw_status),
         {:ok, token} <- fetch_token(config),
         {:ok, field} <- resolve_status_field(config, token),
         {:ok, option} <- select_field_option(field, raw_status),
         {:ok, {repo_id, repo_labels}} <- fetch_repo_metadata(config, token, labels != [], nil, []),
         {:ok, label_ids} <- resolve_label_ids(labels, repo_labels),
         {:ok, assignee_ids} <- resolve_assignee_ids(config, token, assignees),
         {:ok, created} <- execute_create_issue(config, token, repo_id, title, body, label_ids, assignee_ids) do
      enroll_created_issue(config, token, field, option, created)
    end
  end

  @spec enroll_issue(Config.t(), String.t(), String.t()) :: {:ok, map()} | error_tuple()
  def enroll_issue(%Config{} = config, raw_ref, raw_status)
      when is_binary(raw_ref) and is_binary(raw_status) do
    with :ok <- ensure_initial_status_allowed(config, raw_status),
         {:ok, parsed} <- parse_issue_ref(raw_ref, config),
         {:ok, token} <- fetch_token(config),
         {:ok, field} <- resolve_status_field(config, token),
         {:ok, option} <- select_field_option(field, raw_status),
         {:ok, {issue_node, project_items}} <- fetch_issue_with_items(config, token, parsed, field["name"], nil, []),
         :ok <- check_issue_connections_complete(issue_node),
         :ok <- ensure_issue_open(%{ref: parsed.ref, issue_state: issue_node["state"]}) do
      apply_or_skip_enrollment(config, token, parsed, field, option, issue_node, project_items)
    end
  end

  defp resolve_status_field(config, token) do
    with {:ok, project} <- fetch_project_fields(config, token, nil, []) do
      select_status_field(project.fields, config)
    end
  end

  defp fetch_single_project_issue(config, token, parsed, field) do
    with {:ok, {issue_node, project_items}} <- fetch_issue_with_items(config, token, parsed, field["name"], nil, []),
         :ok <- check_issue_connections_complete(issue_node) do
      match_single_project_item(config, issue_node, project_items, field)
    end
  end

  defp fetch_token(config) do
    case Config.resolve_token(config) do
      {:ok, token} ->
        {:ok, token}

      {:error, :missing_token} ->
        {:error, :invalid_config, "Missing GitHub token in environment",
         %{token_env: config.token_env || "GITHUB_TOKEN"}}
    end
  end

  defp parse_issue_ref(raw_ref, config) do
    case IssueRef.parse(raw_ref, config) do
      {:ok, parsed} ->
        {:ok, parsed}

      {:error, :usage} ->
        {:error, :usage, "Invalid issue reference #{inspect(raw_ref)}; expected owner/repo#number", %{ref: raw_ref}}

      {:error, :not_found} ->
        {:error, :not_found, "Issue #{raw_ref} does not belong to #{config.repository}",
         %{ref: raw_ref, repository: config.repository}}
    end
  end

  defp run_graphql(config, token, query, variables) do
    case Core.graphql(config.endpoint, token, query, variables) do
      {:ok, data} ->
        {:ok, data}

      {:error, {:graphql_errors, errors}} ->
        classify_graphql_errors(errors)

      {:error, {:http_status, status}} ->
        {:error, :tracker_error, "GitHub GraphQL returned HTTP #{status}", %{status: status}}

      {:error, reason} ->
        {:error, :tracker_error, "GitHub GraphQL request failed", %{reason: inspect(reason)}}
    end
  end

  defp classify_graphql_errors(errors) do
    message = graphql_error_message(errors)

    if Enum.all?(errors, &(is_map(&1) and Map.get(&1, "type") == "NOT_FOUND")) do
      {:error, :not_found, message, %{}}
    else
      {:error, :tracker_error, message, %{}}
    end
  end

  defp graphql_error_message(errors) do
    errors
    |> Enum.map_join("; ", fn
      %{"message" => msg} when is_binary(msg) -> msg
      other -> inspect(other)
    end)
  end

  defp fetch_project_fields(config, token, cursor, acc) do
    vars = %{projectId: config.project_id, after: cursor}

    with {:ok, data} <- run_graphql(config, token, @project_fields_query, vars) do
      extract_project_fields_page(config, token, data, acc)
    end
  end

  defp extract_project_fields_page(config, token, data, acc) do
    case Map.get(data, "node") do
      %{"__typename" => "ProjectV2", "id" => id, "title" => title, "fields" => %{"nodes" => nodes, "pageInfo" => page}} ->
        single_selects =
          Enum.filter(List.wrap(nodes), &(is_map(&1) and &1["__typename"] == "ProjectV2SingleSelectField"))

        next_acc = acc ++ single_selects

        case next_cursor(page) do
          :done -> {:ok, %{id: id, title: title, fields: next_acc}}
          {:next, next} -> fetch_project_fields(config, token, next, next_acc)
          :invalid_cursor -> pagination_cursor_error()
        end

      _ ->
        {:error, :not_found, "GitHub Project #{config.project_id} was not found", %{project_id: config.project_id}}
    end
  end

  defp select_status_field(fields, config) do
    found =
      if is_binary(config.status_field_id) do
        Enum.find(fields, &(&1["id"] == config.status_field_id))
      else
        Enum.find(fields, &same_name?(&1["name"], config.status_field))
      end

    case found do
      nil ->
        {:error, :ambiguous_binding, "Configured status field was not found on GitHub Project",
         %{project_id: config.project_id, status_field: config.status_field, status_field_id: config.status_field_id}}

      field ->
        {:ok, field}
    end
  end

  defp verify_all_options(field, config) do
    options = List.wrap(Map.get(field, "options"))
    configured = all_configured_states(config)
    missing = Enum.reject(configured, fn state -> Enum.any?(options, &same_name?(&1["name"], state)) end)

    if missing == [] do
      {:ok, Enum.map(options, &%{id: &1["id"], name: &1["name"]})}
    else
      {:error, :ambiguous_binding,
       "GitHub Project status field is missing configured options: #{Enum.join(missing, ", ")}",
       %{missing_states: missing, status_field: field["name"]}}
    end
  end

  defp all_configured_states(%Config{states: states}) do
    [:dispatch, :in_progress, :resume, :merging, :hold, :terminal]
    |> Enum.flat_map(&Map.fetch!(states, &1))
  end

  defp fetch_project_items(config, token, status_field_name, cursor, acc) do
    vars = %{projectId: config.project_id, statusFieldName: status_field_name, after: cursor}

    with {:ok, data} <- run_graphql(config, token, @project_items_query, vars) do
      extract_project_items_page(config, token, status_field_name, data, acc)
    end
  end

  defp extract_project_items_page(config, token, status_field_name, data, acc) do
    case Map.get(data, "node") do
      %{"__typename" => "ProjectV2", "items" => %{"nodes" => nodes, "pageInfo" => page}} ->
        next_acc = acc ++ Enum.filter(List.wrap(nodes), &is_map/1)

        case next_cursor(page) do
          :done -> {:ok, next_acc}
          {:next, next} -> fetch_project_items(config, token, status_field_name, next, next_acc)
          :invalid_cursor -> pagination_cursor_error()
        end

      _ ->
        {:error, :not_found, "GitHub Project #{config.project_id} was not found", %{project_id: config.project_id}}
    end
  end

  defp normalize_project_items(items, config, field) do
    items
    |> Enum.reduce_while({:ok, {[], MapSet.new()}}, fn item, {:ok, {acc, seen_refs}} ->
      case maybe_normalize_item(item, config, field) do
        {:ok, nil} -> {:cont, {:ok, {acc, seen_refs}}}
        {:ok, issue} -> append_unique_issue(issue, acc, seen_refs, config)
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
    |> finalize_normalized_issues()
  end

  defp append_unique_issue(issue, acc, seen_refs, config) do
    if MapSet.member?(seen_refs, issue.ref) do
      {:halt,
       {:error, :ambiguous_binding, "Issue #{issue.ref} matched multiple items in GitHub Project #{config.project_id}",
        %{ref: issue.ref, project_id: config.project_id}}}
    else
      {:cont, {:ok, {[issue | acc], MapSet.put(seen_refs, issue.ref)}}}
    end
  end

  defp finalize_normalized_issues({:ok, {issues, _seen_refs}}), do: {:ok, issues}
  defp finalize_normalized_issues(error), do: error

  defp maybe_normalize_item(item, config, field) do
    content = Map.get(item, "content")

    if repo_issue?(content, config) do
      with :ok <- check_issue_connections_complete(content) do
        {:ok, build_normalized_issue(config, content, item, field)}
      end
    else
      {:ok, nil}
    end
  end

  defp repo_issue?(%{"__typename" => "Issue"} = content, config) do
    repo_name = get_in(content, ["repository", "nameWithOwner"])
    same_name?(repo_name, config.repository)
  end

  defp repo_issue?(_, _config), do: false

  defp check_issue_connections_complete(issue_node) do
    cond do
      get_in(issue_node, ["labels", "pageInfo", "hasNextPage"]) == true ->
        {:error, :tracker_error, "Issue labels exceeded single-page GraphQL limit", %{number: issue_node["number"]}}

      get_in(issue_node, ["blockedBy", "pageInfo", "hasNextPage"]) == true ->
        {:error, :tracker_error, "Issue blockedBy exceeded single-page GraphQL limit", %{number: issue_node["number"]}}

      true ->
        :ok
    end
  end

  defp build_normalized_issue(config, issue_node, project_item, field) do
    number = issue_node["number"]
    ref = "#{config.owner}/#{config.repo}##{number}"
    {status_name, status_updated_at} = extract_status(project_item, field)

    labels =
      issue_node
      |> get_in(["labels", "nodes"])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(& &1["name"])

    %{
      id: issue_node["id"],
      number: number,
      ref: ref,
      identifier: ref,
      title: issue_node["title"] || "",
      description: issue_node["body"],
      url: issue_node["url"],
      state: status_name,
      status_updated_at: status_updated_at,
      status_transition: status_transition(issue_node, config, status_name, status_updated_at),
      issue_state: issue_node["state"],
      state_reason: issue_node["stateReason"],
      assignees: extract_assignees(issue_node),
      labels: labels,
      blocked_by: extract_blocked_by(issue_node),
      project_item_id: project_item["id"],
      created_at: issue_node["createdAt"],
      updated_at: issue_node["updatedAt"]
    }
  end

  defp hydrate_status_transitions(issues, %{states: %{merging: []}}, _token, _managed_refs), do: {:ok, issues}

  defp hydrate_status_transitions(issues, config, token, opts) do
    target_ids =
      issues
      |> Enum.filter(&needs_status_timeline?(&1, config, opts))
      |> Enum.map(& &1.id)

    with {:ok, timeline_by_id} <- fetch_status_timeline_batches(target_ids, config, token, %{}) do
      {:ok, Enum.map(issues, &apply_timeline_node(&1, timeline_by_id, config))}
    end
  end

  defp apply_timeline_node(issue, timeline_by_id, config) do
    case Map.fetch(timeline_by_id, issue.id) do
      {:ok, node} -> %{issue | status_transition: status_transition(node, config, issue.state, issue.status_updated_at)}
      :error -> issue
    end
  end

  defp needs_status_timeline?(%{issue_state: "CLOSED"} = issue, config, opts) do
    managed_refs = Keyword.get(opts, :managed_refs, MapSet.new())
    Config.qa_enabled?(config) and same_name?(issue.state, "Done") and MapSet.member?(managed_refs, issue.ref)
  end

  defp needs_status_timeline?(issue, config, opts) do
    issue.issue_state == "OPEN" and is_binary(issue.id) and is_binary(issue.state) and
      not match?({:ok, {:terminal, _}}, Config.state_role(config, issue.state)) and
      relevant_history?(issue, config, opts)
  end

  defp relevant_history?(issue, config, opts) do
    refs = opts[:plan_test_refs]

    if same_name?(issue.state, "Test") do
      Config.qa_enabled?(config) and
        if refs, do: MapSet.member?(refs, issue.ref), else: Keyword.get(opts, :test_events, false)
    else
      is_nil(refs) or MapSet.member?(opts[:managed_refs], issue.ref) or Config.state_role(config, issue.state) != :error
    end
  end

  defp fetch_status_timeline_batches([], _config, _token, acc), do: {:ok, acc}

  defp fetch_status_timeline_batches(ids, config, token, acc) do
    {batch, rest} = Enum.split(ids, @status_timeline_batch_size)

    with {:ok, data} <-
           run_graphql(config, token, status_timeline_query(@issue_status_timelines_query, config), %{ids: batch}) do
      merged =
        data
        |> Map.get("nodes")
        |> List.wrap()
        |> Enum.reduce(acc, &collect_timeline_node/2)

      fetch_status_timeline_batches(rest, config, token, merged)
    end
  end

  defp collect_timeline_node(%{"id" => id} = node, acc) when is_binary(id), do: Map.put(acc, id, node)
  defp collect_timeline_node(_, acc), do: acc

  defp status_timeline_query(query, config) do
    fields = if config.states.merging == [], do: "", else: @status_timeline_fields
    completion = if is_nil(config.test_completion_login), do: "", else: @completion_fields

    query
    |> String.replace("__T3_STATUS_TIMELINE__", fields <> "\n__T3_COMPLETION__")
    |> String.replace("__T3_COMPLETION__", completion)
  end

  defp status_transition(_node, %{states: %{merging: []}}, _status, _updated_at), do: nil

  defp status_transition(node, config, status, updated_at) do
    observed = node |> get_in(["timelineItems", "nodes"]) |> List.wrap()

    events =
      observed
      |> Enum.filter(&(is_map(&1) and get_in(&1, ["project", "id"]) == config.project_id))

    with {:ok, field_time, _} <- DateTime.from_iso8601(updated_at || ""),
         false <- Enum.any?(observed, &(not match?(%{"project" => %{"id" => id}} when is_binary(id), &1))),
         false <- Enum.any?(events, &(not valid_status_event?(&1))),
         [latest | rest] <- Enum.sort_by(events, & &1["createdAt"], :desc),
         false <- Enum.any?(rest, &(&1["createdAt"] == latest["createdAt"])),
         true <- same_name?(latest["status"], status),
         true <- valid_event_id?(latest["id"]) and valid_previous_status?(latest["previousStatus"]),
         {:ok, event_time, _} <- DateTime.from_iso8601(latest["createdAt"]),
         true <- DateTime.diff(event_time, field_time, :millisecond) in 0..@max_status_event_lag_ms do
      %{
        id: latest["id"],
        previous_status: latest["previousStatus"],
        status: latest["status"],
        created_at: latest["createdAt"]
      }
      |> attach_rework_cycle(rest, config)
      |> attach_test_completion(node, config)
    else
      _ -> nil
    end
  end

  defp attach_test_completion(event, _node, %{test_completion_login: nil}), do: event

  defp attach_test_completion(event, node, _config) do
    with [%{"id" => id, "createdAt" => at, "actor" => %{"login" => login}}]
         when is_binary(at) and is_binary(login) <- get_in(node, ["completion", "nodes"]),
         true <- valid_event_id?(id),
         {:ok, closed_at, _} <- DateTime.from_iso8601(at),
         {:ok, status_at, _} <- DateTime.from_iso8601(event.created_at),
         true <- DateTime.diff(status_at, closed_at, :millisecond) in 0..@max_status_event_lag_ms do
      Map.put(event, :closed_by, login)
    else
      _ -> event
    end
  end

  # The write may succeed before GitHub exposes its timeline. Withhold the
  # opinion in that case; a later In Progress event cannot stand in for it.
  defp attach_rework_cycle(
         %{previous_status: "Rework", status: "In Progress"} = current,
         [
           %{"previousStatus" => "Test", "status" => "Rework"} = back,
           %{"previousStatus" => "Merging", "status" => "Test"} = test | older
         ],
         %{budget_shadow: true}
       ) do
    if valid_event_id?(back["id"]) and test["createdAt"] < back["createdAt"] and
         Enum.all?(older, &(&1["createdAt"] < test["createdAt"])) do
      Map.put(current, :rework, %{id: back["id"], test_started_at: test["createdAt"]})
    else
      current
    end
  end

  defp attach_rework_cycle(current, _, _), do: current

  defp valid_event_id?(id) when is_binary(id), do: String.trim(id) != ""
  defp valid_event_id?(_), do: false

  defp valid_previous_status?(""), do: true
  defp valid_previous_status?(prev) when is_binary(prev), do: String.trim(prev) != ""
  defp valid_previous_status?(_), do: false

  defp valid_status_event?(event) do
    is_binary(event["createdAt"]) and match?({:ok, _, _}, DateTime.from_iso8601(event["createdAt"]))
  end

  defp extract_blocked_by(issue_node) do
    issue_node
    |> get_in(["blockedBy", "nodes"])
    |> List.wrap()
    |> Enum.flat_map(&normalize_blocker/1)
  end

  defp normalize_blocker(%{"number" => number, "state" => state, "repository" => %{"nameWithOwner" => repo}})
       when is_integer(number) and is_binary(state) and is_binary(repo) do
    [%{ref: "#{repo}##{number}", number: number, state: state}]
  end

  defp normalize_blocker(_), do: []

  defp extract_assignees(issue_node) do
    issue_node
    |> get_in(["assignees", "nodes"])
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.map(&Map.get(&1, "login"))
    |> Enum.filter(&non_empty_login?/1)
    |> Enum.map(&String.trim/1)
  end

  defp non_empty_login?(login) when is_binary(login), do: String.trim(login) != ""
  defp non_empty_login?(_), do: false

  defp extract_status(project_item, resolved_field) do
    expected_id = resolved_field["id"]

    case Map.get(project_item, "fieldValueByName") do
      %{"name" => name, "field" => %{"id" => ^expected_id}} = value when is_binary(name) ->
        {name, Map.get(value, "updatedAt")}

      _ ->
        {nil, nil}
    end
  end

  defp filter_and_sort_issues(issues, open_only, statuses) do
    issues
    |> Enum.filter(fn issue -> not open_only or issue.issue_state == "OPEN" end)
    |> filter_by_statuses(statuses)
    |> Enum.sort_by(& &1.number)
  end

  defp filter_by_statuses(issues, nil), do: issues

  defp filter_by_statuses(issues, statuses) when is_list(statuses) do
    allowed = MapSet.new(statuses, &normalize_name/1)

    Enum.filter(issues, fn issue ->
      is_binary(issue.state) and MapSet.member?(allowed, normalize_name(issue.state))
    end)
  end

  defp fetch_issue_with_items(config, token, parsed, status_field_name, cursor, acc) do
    vars = %{
      owner: config.owner,
      name: config.repo,
      number: parsed.number,
      statusFieldName: status_field_name,
      after: cursor
    }

    with {:ok, data} <- run_graphql(config, token, status_timeline_query(@get_issue_query, config), vars) do
      extract_issue_items_page(config, token, parsed, status_field_name, data, acc)
    end
  end

  defp extract_issue_items_page(config, token, parsed, status_field_name, data, acc) do
    case get_in(data, ["repository", "issue"]) do
      %{"projectItems" => %{"nodes" => nodes, "pageInfo" => page}} = issue_node ->
        next_acc = acc ++ Enum.filter(List.wrap(nodes), &is_map/1)

        case next_cursor(page) do
          :done -> {:ok, {issue_node, next_acc}}
          {:next, next} -> fetch_issue_with_items(config, token, parsed, status_field_name, next, next_acc)
          :invalid_cursor -> pagination_cursor_error()
        end

      _ ->
        {:error, :not_found, "Issue #{parsed.ref} was not found", %{ref: parsed.ref}}
    end
  end

  defp match_single_project_item(config, issue_node, project_items, field) do
    matches = Enum.filter(project_items, &(get_in(&1, ["project", "id"]) == config.project_id))

    case matches do
      [item] ->
        {:ok, build_normalized_issue(config, issue_node, item, field)}

      [] ->
        ref = "#{config.owner}/#{config.repo}##{issue_node["number"]}"

        {:error, :not_found, "Issue #{ref} is not attached to GitHub Project #{config.project_id}",
         %{ref: ref, project_id: config.project_id}}

      many ->
        ref = "#{config.owner}/#{config.repo}##{issue_node["number"]}"

        {:error, :ambiguous_binding, "Issue #{ref} matched multiple items in GitHub Project #{config.project_id}",
         %{ref: ref, project_id: config.project_id, count: length(many)}}
    end
  end

  defp validate_transition_states(config, from, to) do
    with {:ok, {from_role, canonical_from}} <- Config.state_role(config, from),
         {:ok, {to_role, canonical_to}} <- Config.state_role(config, to),
         :ok <- ensure_test_entry(config, from_role, canonical_from, canonical_to),
         :ok <- ensure_merging_entry(from_role, canonical_from, to_role, canonical_to),
         :ok <- ensure_review_exit(config, canonical_from, to_role, canonical_to),
         :ok <- ensure_merging_exit(from_role, canonical_from, to_role, canonical_to) do
      if to_role == :terminal do
        {:error, :transition_not_allowed,
         "Transition #{inspect(from)} -> #{inspect(to)} into #{to_role} state #{inspect(canonical_to)} is human-only",
         %{from: from, to: to, role: to_role}}
      else
        {:ok, canonical_from, canonical_to}
      end
    else
      :error ->
        {:error, :transition_not_allowed, "Transition #{inspect(from)} -> #{inspect(to)} uses an unconfigured state",
         %{from: from, to: to}}

      {:error, _, _, _} = error ->
        error
    end
  end

  defp check_regression(config, issue, from, to, archive, refresh) do
    if regression_move?(config, {String.downcase(from), String.downcase(to)}) and same_name?(issue.state, from) do
      # Large archives may take time to hash. Recheck the source cycle before writing.
      with :ok <- Regression.verify(archive, Map.put(issue, :project_id, config.project_id)),
           {:ok, current} <- refresh.(),
           :ok <- ensure_issue_open(current) do
        confirm_test_cycle(issue, current)
      end
    else
      :ok
    end
  end

  defp confirm_test_cycle(issue, current) do
    if current.project_item_id == issue.project_item_id and current.state == issue.state and
         current.status_transition == issue.status_transition do
      :ok
    else
      handoff_conflict(current)
    end
  end

  defp validate_qa_move(config, from, to, event, archive) do
    move = {String.downcase(from), String.downcase(to)}

    cond do
      invalid_archive_flag?(config, move, archive) ->
        {:error, :usage, "--regression-archive applies only to Test -> QA", %{}}

      Config.qa_enabled?(config) and move in [{"test", "qa"}, {"qa", "rework"}] ->
        if valid_event_id?(event) do
          :ok
        else
          {:error, :transition_not_allowed, "QA handoff requires --from-event for the observed source cycle",
           %{from: from, to: to}}
        end

      not is_nil(event) ->
        validate_rework_claim(config, from, to)

      Config.qa_enabled?(config) and restricted_qa_move?(move) ->
        {:error, :transition_not_allowed, "QA requires Test and may only return to Rework through the CLI",
         %{from: from, to: to}}

      true ->
        :ok
    end
  end

  defp validate_rework_claim(config, from, to) do
    if config.budget_shadow and same_name?(from, "Rework") and
         match?({:ok, {:in_progress, _}}, Config.state_role(config, to)) do
      :ok
    else
      {:error, :usage, "--from-event applies only to Test -> QA, QA -> Rework or a Test return claim", %{}}
    end
  end

  defp regression_move?(config, move), do: Config.qa_enabled?(config) and move == {"test", "qa"}
  defp invalid_archive_flag?(config, move, archive), do: not is_nil(archive) and not regression_move?(config, move)

  defp restricted_qa_move?({same, same}), do: false
  defp restricted_qa_move?({"test", target}), do: target != "rework"
  defp restricted_qa_move?({from, to}), do: from == "qa" or to == "qa"

  defp authorize_qa_rework(config, token, from, to) do
    if Config.qa_enabled?(config) and same_name?(from, "QA") and same_name?(to, "Rework") do
      with login when is_binary(login) <- config.qa_rework_login,
           {:ok, data} <- run_graphql(config, token, "query T3QAViewer { viewer { login } }", %{}),
           true <- same_name?(get_in(data, ["viewer", "login"]), login) do
        :ok
      else
        {:error, _, _, _} = error -> error
        _ -> {:error, :transition_not_allowed, "QA rework requires the configured QA account", %{from: from, to: to}}
      end
    else
      :ok
    end
  end

  defp check_handoff_event(_issue, _from, _to, nil), do: :ok

  defp check_handoff_event(issue, from, to, event) do
    expected = if same_name?(from, "Test"), do: "Merging", else: "Test"

    case issue.status_transition do
      %{id: ^event, previous_status: previous} ->
        if same_name?(previous, expected), do: :ok, else: handoff_conflict(issue)

      _ ->
        if not same_name?(from, "Rework") and same_name?(issue.state, to), do: :ok, else: handoff_conflict(issue)
    end
  end

  defp handoff_conflict(issue) do
    {:error, :state_conflict, "Missing, invalid or stale status event", %{ref: issue.ref, current: issue.state}}
  end

  defp ensure_merging_entry(from_role, from, to_role, to) do
    allowed_from? =
      from_role == :in_progress or
        (from_role == :hold and same_name?(from, "In Review")) or
        same_name?(from, to)

    if to_role == :merging and not allowed_from? do
      {:error, :transition_not_allowed, "Merging requires a transition from In Progress or In Review through the CLI",
       %{from: from, to: to, role: :merging, required_from_role: :in_progress}}
    else
      :ok
    end
  end

  defp ensure_review_exit(config, from, to_role, to) do
    if config.states.merging != [] and same_name?(from, "In Review") and
         not same_name?(from, to) and to_role not in [:in_progress, :terminal, :merging] do
      {:error, :transition_not_allowed,
       "In Review can only transition to In Progress or Merging through the CLI; other exits require the human Project board",
       %{from: from, to: to, required_to_role: :in_progress}}
    else
      :ok
    end
  end

  defp ensure_merging_exit(from_role, from, to_role, to) do
    if from_role == :merging and to_role not in [:merging, :terminal] and
         not (to_role == :hold and (same_name?(to, "Test") or same_name?(to, "In Review"))) do
      {:error, :transition_not_allowed,
       "Merging can only advance to Test or return to In Review through the CLI; other exits require the human Project board",
       %{from: from, to: to, required_to_role: :hold}}
    else
      :ok
    end
  end

  defp ensure_initial_status_allowed(config, status) do
    case Config.state_role(config, status) do
      {:ok, {role, canonical}} when role in [:merging, :terminal] ->
        {:error, :transition_not_allowed, "Setting #{inspect(canonical)} is human-only on the Project board",
         %{to: status, role: role}}

      _ ->
        if same_name?(status, "QA") and config.states.merging != [] do
          {:error, :transition_not_allowed, "QA cannot be an initial status", %{to: status}}
        else
          ensure_test_entry(config, nil, nil, status)
        end
    end
  end

  defp ensure_test_entry(config, from_role, from, target) do
    if config.states.merging != [] and same_name?(target, "Test") and
         not same_name?(from, target) and from_role != :merging do
      {:error, :transition_not_allowed, "Test requires a transition from the configured Merging role",
       %{to: target, required_from_role: :merging}}
    else
      :ok
    end
  end

  defp ensure_issue_open(%{issue_state: "OPEN"}), do: :ok

  defp ensure_issue_open(issue) do
    {:error, :issue_closed, "Issue #{issue.ref} is #{issue.issue_state} and cannot change status",
     %{ref: issue.ref, issue_state: issue.issue_state}}
  end

  defp apply_or_skip_transition(config, token, parsed, field, issue, canonical_from, canonical_to) do
    cond do
      same_name?(issue.state, canonical_to) ->
        {:ok, %{ref: issue.ref, from: canonical_from, to: canonical_to, status: issue.state, changed: false}, issue}

      not same_name?(issue.state, canonical_from) ->
        {:error, :state_conflict, "Issue #{issue.ref} status is #{inspect(issue.state)}, expected #{canonical_from}",
         %{ref: issue.ref, current: issue.state, expected_from: canonical_from, to: canonical_to}}

      true ->
        mutate_and_verify_status(config, token, parsed, field, issue, canonical_from, canonical_to)
    end
  end

  defp mutate_and_verify_status(config, token, parsed, field, issue, canonical_from, canonical_to) do
    with {:ok, option} <- select_field_option(field, canonical_to),
         :ok <- execute_status_mutation(config, token, issue.project_item_id, field["id"], option["id"]),
         {:ok, readback} <- fetch_single_project_issue(config, token, parsed, field),
         {:ok, receipt} <- verify_readback(issue.ref, canonical_from, canonical_to, readback.state) do
      {:ok, receipt, readback}
    end
  end

  defp verify_readback(ref, canonical_from, canonical_to, readback_state) do
    if same_name?(readback_state, canonical_to) do
      {:ok, %{ref: ref, from: canonical_from, to: canonical_to, status: readback_state, changed: true}}
    else
      {:error, :readback_mismatch, "Readback status #{inspect(readback_state)} did not match #{canonical_to}",
       %{ref: ref, expected: canonical_to, actual: readback_state}}
    end
  end

  defp select_field_option(field, canonical_to) do
    options = List.wrap(Map.get(field, "options"))

    case Enum.find(options, &same_name?(&1["name"], canonical_to)) do
      nil ->
        {:error, :ambiguous_binding, "Option #{inspect(canonical_to)} was not found on status field #{field["name"]}",
         %{status_field: field["name"], option: canonical_to}}

      option ->
        {:ok, option}
    end
  end

  defp execute_status_mutation(config, token, item_id, field_id, option_id) do
    vars = %{
      projectId: config.project_id,
      itemId: item_id,
      fieldId: field_id,
      optionId: option_id
    }

    with {:ok, data} <- run_graphql(config, token, @update_status_mutation, vars) do
      case get_in(data, ["updateProjectV2ItemFieldValue", "projectV2Item", "id"]) do
        updated_id when is_binary(updated_id) ->
          :ok

        _ ->
          {:error, :tracker_error, "GitHub status update mutation returned no project item", %{item_id: item_id}}
      end
    end
  end

  defp normalize_requested_values(values) do
    values
    |> List.wrap()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
  end

  defp fetch_repo_metadata(config, token, need_labels?, cursor, acc) do
    vars = %{owner: config.owner, name: config.repo, labelsAfter: cursor}

    with {:ok, data} <- run_graphql(config, token, @repo_metadata_query, vars) do
      extract_repo_metadata_page(config, token, need_labels?, data, acc)
    end
  end

  defp extract_repo_metadata_page(config, token, need_labels?, data, acc) do
    case Map.get(data, "repository") do
      %{"id" => repo_id, "labels" => %{"nodes" => nodes, "pageInfo" => page}} when is_binary(repo_id) ->
        collect_repo_labels(config, token, need_labels?, repo_id, nodes, page, acc)

      _ ->
        {:error, :not_found, "Repository #{config.repository} was not found", %{repository: config.repository}}
    end
  end

  defp collect_repo_labels(_config, _token, false, repo_id, _nodes, _page, _acc), do: {:ok, {repo_id, []}}

  defp collect_repo_labels(config, token, true, repo_id, nodes, page, acc) do
    next_acc = acc ++ Enum.filter(List.wrap(nodes), &(is_map(&1) and is_binary(&1["name"])))

    case next_cursor(page) do
      :done -> {:ok, {repo_id, next_acc}}
      {:next, next} -> fetch_repo_metadata(config, token, true, next, next_acc)
      :invalid_cursor -> pagination_cursor_error()
    end
  end

  defp resolve_label_ids([], _repo_labels), do: {:ok, nil}

  defp resolve_label_ids(requested, repo_labels) do
    by_name = Map.new(repo_labels, &{normalize_name(&1["name"]), &1["id"]})

    {ids, missing} =
      Enum.reduce(requested, {[], []}, fn name, {found, absent} ->
        case Map.get(by_name, normalize_name(name)) do
          id when is_binary(id) -> {[id | found], absent}
          _ -> {found, [name | absent]}
        end
      end)

    if missing == [] do
      {:ok, Enum.reverse(ids)}
    else
      ordered = Enum.reverse(missing)

      {:error, :not_found, "Repository labels not found: #{Enum.join(ordered, ", ")}", %{missing_labels: ordered}}
    end
  end

  defp resolve_assignee_ids(_config, _token, []), do: {:ok, nil}

  defp resolve_assignee_ids(config, token, logins) do
    logins
    |> Enum.reduce_while({:ok, []}, fn login, {:ok, acc} ->
      case fetch_user_id(config, token, login) do
        {:ok, id} -> {:cont, {:ok, [id | acc]}}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
    |> finalize_resolved_ids()
  end

  defp finalize_resolved_ids({:ok, ids}), do: {:ok, Enum.reverse(ids)}
  defp finalize_resolved_ids(error), do: error

  defp fetch_user_id(config, token, login) do
    with {:ok, data} <- run_graphql(config, token, @user_by_login_query, %{login: login}) do
      case get_in(data, ["user", "id"]) do
        id when is_binary(id) ->
          {:ok, id}

        _ ->
          {:error, :not_found, "GitHub user #{login} was not found", %{login: login}}
      end
    end
  end

  defp execute_create_issue(config, token, repo_id, title, body, label_ids, assignee_ids) do
    vars = %{
      repositoryId: repo_id,
      title: title,
      body: body,
      labelIds: label_ids,
      assigneeIds: assignee_ids
    }

    with {:ok, data} <- run_graphql(config, token, @create_issue_mutation, vars) do
      case get_in(data, ["createIssue", "issue"]) do
        %{"id" => id, "number" => number, "url" => url} when is_binary(id) and is_integer(number) and is_binary(url) ->
          ref = "#{config.owner}/#{config.repo}##{number}"
          {:ok, %{id: id, number: number, ref: ref, url: url}}

        _ ->
          {:error, :tracker_error, "GitHub createIssue mutation returned no issue", %{repository: config.repository}}
      end
    end
  end

  defp enroll_created_issue(config, token, field, option, created) do
    parsed = %{owner: config.owner, repo: config.repo, number: created.number, ref: created.ref}

    with {:ok, item_id} <- execute_add_project_item(config, token, created.id),
         :ok <- execute_status_mutation(config, token, item_id, field["id"], option["id"]),
         {:ok, readback} <- fetch_single_project_issue(config, token, parsed, field),
         {:ok, result} <- verify_enrollment_readback(readback, option["name"], true) do
      {:ok, result}
    else
      {:error, code, message, details} ->
        {:error, code, message,
         Map.put(details, :created_issue, %{ref: created.ref, number: created.number, url: created.url})}
    end
  end

  defp apply_or_skip_enrollment(config, token, parsed, field, option, issue_node, project_items) do
    case find_project_items(project_items, config.project_id) do
      [] ->
        with {:ok, item_id} <- execute_add_project_item(config, token, issue_node["id"]) do
          mutate_and_verify_enrollment(config, token, parsed, field, option, item_id, true)
        end

      [%{"id" => item_id} = existing_item] when is_binary(item_id) ->
        {current_status, _} = extract_status(existing_item, field)

        cond do
          same_name?(current_status, option["name"]) ->
            {:ok, build_enrollment_result(build_normalized_issue(config, issue_node, existing_item, field), false)}

          config.states.merging != [] and is_binary(current_status) ->
            {:error, :transition_not_allowed,
             "Enroll cannot change status of an attached issue; use issue status with --from",
             %{ref: parsed.ref, from: current_status, to: option["name"]}}

          true ->
            mutate_and_verify_enrollment(config, token, parsed, field, option, item_id, false)
        end

      many ->
        {:error, :ambiguous_binding,
         "Issue #{parsed.ref} matched multiple items in GitHub Project #{config.project_id}",
         %{ref: parsed.ref, project_id: config.project_id, count: length(many)}}
    end
  end

  defp find_project_items(project_items, project_id) do
    Enum.filter(project_items, &(get_in(&1, ["project", "id"]) == project_id))
  end

  defp mutate_and_verify_enrollment(config, token, parsed, field, option, item_id, enrolled?) do
    with :ok <- execute_status_mutation(config, token, item_id, field["id"], option["id"]),
         {:ok, readback} <- fetch_single_project_issue(config, token, parsed, field) do
      verify_enrollment_readback(readback, option["name"], enrolled?)
    end
  end

  defp execute_add_project_item(config, token, content_id) do
    vars = %{projectId: config.project_id, contentId: content_id}

    with {:ok, data} <- run_graphql(config, token, @add_project_item_mutation, vars) do
      case get_in(data, ["addProjectV2ItemById", "item", "id"]) do
        item_id when is_binary(item_id) ->
          {:ok, item_id}

        _ ->
          {:error, :tracker_error, "GitHub addProjectV2ItemById mutation returned no project item",
           %{project_id: config.project_id, content_id: content_id}}
      end
    end
  end

  defp verify_enrollment_readback(readback, expected_status, enrolled?) do
    if same_name?(readback.state, expected_status) do
      {:ok, build_enrollment_result(readback, enrolled?)}
    else
      {:error, :readback_mismatch, "Readback status #{inspect(readback.state)} did not match #{expected_status}",
       %{ref: readback.ref, expected: expected_status, actual: readback.state}}
    end
  end

  defp build_enrollment_result(issue, enrolled?) do
    %{
      ref: issue.ref,
      number: issue.number,
      title: issue.title,
      url: issue.url,
      status: issue.state,
      labels: issue.labels,
      assignees: issue.assignees,
      project_item_id: issue.project_item_id,
      enrolled: enrolled?
    }
  end

  defp next_cursor(%{"hasNextPage" => true, "endCursor" => cursor}) when is_binary(cursor) and cursor != "" do
    {:next, cursor}
  end

  defp next_cursor(%{"hasNextPage" => true}), do: :invalid_cursor
  defp next_cursor(_), do: :done

  defp pagination_cursor_error do
    {:error, :tracker_error, "GitHub GraphQL returned hasNextPage without a valid endCursor", %{}}
  end

  defp same_name?(left, right) when is_binary(left) and is_binary(right) do
    normalize_name(left) == normalize_name(right)
  end

  defp same_name?(_, _), do: false

  defp normalize_name(value) do
    trimmed = String.trim(value)
    String.downcase(trimmed)
  end
end
