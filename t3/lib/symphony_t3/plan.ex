defmodule SymphonyT3.Plan do
  @moduledoc """
  Pure deterministic scheduler that reconciles observed GitHub Project issues
  against observed T3 threads without performing IO.
  """

  alias SymphonyT3.Config
  alias SymphonyT3.IssueRef

  @status_map %{
    "running" => "running",
    "preparing" => "running",
    "queued" => "running",
    "starting" => "running",
    "waiting" => "running",
    "idle" => "idle",
    "completed" => "idle",
    "interrupted" => "idle",
    "cancelled" => "idle",
    "rolled_back" => "idle",
    "error" => "error",
    "failed" => "error",
    "archived" => "archived"
  }

  @type thread :: %{
          required(:thread_id) => String.t(),
          required(:status) => String.t(),
          required(:issue_ref) => String.t(),
          optional(:updated_at) => DateTime.t() | nil
        }

  @type tool_call :: %{
          tool: String.t(),
          arguments: map()
        }

  @type action :: %{
          required(:action) => String.t(),
          optional(:tool_calls) => [tool_call()],
          optional(atom()) => term()
        }

  @type result :: %{
          actions: [action()],
          summary: %{
            running: non_neg_integer(),
            max_concurrent_agents: pos_integer(),
            available_slots_before: non_neg_integer(),
            available_slots_after: non_neg_integer(),
            dispatched: non_neg_integer(),
            resumed: non_neg_integer(),
            released: non_neg_integer(),
            reported: non_neg_integer(),
            skipped_capacity: non_neg_integer()
          }
        }

  @spec parse_threads(term(), Config.t()) ::
          {:ok, [thread()]} | {:error, :invalid_threads, String.t(), map()}
  def parse_threads(raw_threads, %Config{} = config) when is_list(raw_threads) do
    parse_thread_entries(raw_threads, nil, config)
  end

  def parse_threads(%{"threads" => raw_threads} = wrapper, %Config{} = config) when is_list(raw_threads) do
    with {:ok, current_thread_id} <- parse_current_thread_id(wrapper) do
      parse_thread_entries(raw_threads, current_thread_id, config)
    end
  end

  def parse_threads(_, %Config{}) do
    {:error, :invalid_threads, "Threads JSON must be an array of thread objects or a t3_thread_list response object",
     %{}}
  end

  @spec compute([map()], [thread()], Config.t()) :: result()
  def compute(issues, threads, %Config{} = config) when is_list(issues) and is_list(threads) do
    {archived_threads, raw_active} = Enum.split_with(threads, &(&1.status == "archived"))
    active_threads = Enum.sort_by(raw_active, & &1.thread_id)
    archived_counts = Enum.frequencies_by(archived_threads, & &1.issue_ref)

    running_count = Enum.count(active_threads, &(&1.status == "running"))
    initial_slots = max(0, config.max_concurrent_agents - running_count)
    threads_by_ref = Enum.group_by(active_threads, & &1.issue_ref)
    sorted_issues = Enum.sort_by(issues, & &1.number)

    release_actions = build_release_actions(sorted_issues, threads_by_ref, config)
    report_actions = build_report_actions(sorted_issues, active_threads, threads_by_ref, config)

    {resume_actions, slots_after_resume, skipped_resume} =
      build_resume_actions(sorted_issues, threads_by_ref, config, initial_slots)

    {dispatch_actions, final_slots, skipped_dispatch} =
      build_dispatch_actions(sorted_issues, threads_by_ref, archived_counts, config, slots_after_resume)

    actions = release_actions ++ report_actions ++ resume_actions ++ dispatch_actions

    %{
      actions: actions,
      summary: %{
        running: running_count,
        max_concurrent_agents: config.max_concurrent_agents,
        available_slots_before: initial_slots,
        available_slots_after: final_slots,
        dispatched: length(dispatch_actions),
        resumed: length(resume_actions),
        released: length(release_actions),
        reported: length(report_actions),
        skipped_capacity: skipped_resume + skipped_dispatch
      }
    }
  end

  @spec attach_tool_calls(result(), %{String.t() => String.t()}, Config.t(), keyword()) :: result()
  def attach_tool_calls(%{actions: actions} = plan, rendered_prompts, %Config{} = config, opts \\ [])
      when is_list(actions) and is_map(rendered_prompts) and is_list(opts) do
    workflow_path = Keyword.get(opts, :workflow_path)
    %{plan | actions: Enum.map(actions, &attach_action_tool_calls(&1, rendered_prompts, config, workflow_path))}
  end

  defp parse_current_thread_id(wrapper) do
    with {:ok, maybe_id} <- extract_dual_optional_string(wrapper, "current_thread_id", "currentThreadId", %{}) do
      validate_current_thread_id(maybe_id)
    end
  end

  defp validate_current_thread_id(nil), do: {:ok, nil}

  defp validate_current_thread_id("") do
    {:error, :invalid_threads, "current_thread_id/currentThreadId must be a non-empty string when provided", %{}}
  end

  defp validate_current_thread_id(id), do: {:ok, id}

  defp parse_thread_entries(raw_threads, current_thread_id, config) do
    raw_threads
    |> Enum.reduce_while({:ok, {[], MapSet.new()}}, fn entry, {:ok, {acc, seen_ids}} ->
      case parse_single_thread(entry, current_thread_id, config, seen_ids) do
        {:keep, thread, next_seen} -> {:cont, {:ok, {[thread | acc], next_seen}}}
        {:skip, next_seen} -> {:cont, {:ok, {acc, next_seen}}}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
    |> finalize_threads()
  end

  defp finalize_threads({:ok, {threads, _seen_ids}}), do: {:ok, Enum.reverse(threads)}
  defp finalize_threads(error), do: error

  defp parse_single_thread(entry, current_thread_id, config, seen_ids) when is_map(entry) do
    with {:ok, thread_id} <- parse_thread_id(entry, seen_ids) do
      next_seen = MapSet.put(seen_ids, thread_id)

      if thread_id == current_thread_id do
        {:skip, next_seen}
      else
        parse_non_current_thread(entry, thread_id, next_seen, config)
      end
    end
  end

  defp parse_single_thread(_, _current_thread_id, _config, _seen_ids) do
    {:error, :invalid_threads, "Each thread entry must be a JSON object", %{}}
  end

  defp parse_non_current_thread(entry, thread_id, next_seen, config) do
    with {:ok, status} <- parse_thread_status(Map.get(entry, "status"), thread_id),
         {:ok, updated_at} <- parse_thread_updated_at(entry, thread_id),
         {:ok, resolved_ref} <- resolve_thread_issue_ref(entry, config, thread_id) do
      case resolved_ref do
        nil ->
          {:skip, next_seen}

        issue_ref ->
          {:keep, %{thread_id: thread_id, status: status, issue_ref: issue_ref, updated_at: updated_at}, next_seen}
      end
    end
  end

  defp extract_dual_optional_string(entry, snake_key, camel_key, details) do
    has_snake? = Map.has_key?(entry, snake_key)
    has_camel? = Map.has_key?(entry, camel_key)
    snake_val = Map.get(entry, snake_key)
    camel_val = Map.get(entry, camel_key)

    cond do
      not valid_optional_string?(snake_val) or not valid_optional_string?(camel_val) ->
        {:error, :invalid_threads, "Thread #{snake_key}/#{camel_key} must be a string when provided", details}

      has_snake? and has_camel? ->
        reconcile_both_optional_strings(snake_val, camel_val, snake_key, camel_key, details)

      true ->
        {:ok, trim_optional_string(snake_val || camel_val)}
    end
  end

  defp valid_optional_string?(value), do: is_nil(value) or is_binary(value)

  defp trim_optional_string(nil), do: nil
  defp trim_optional_string(value) when is_binary(value), do: String.trim(value)

  defp reconcile_both_optional_strings(snake_val, camel_val, snake_key, camel_key, details) do
    trimmed_snake = trim_optional_string(snake_val)
    trimmed_camel = trim_optional_string(camel_val)

    if trimmed_snake == trimmed_camel do
      {:ok, trimmed_snake}
    else
      {:error, :invalid_threads, "Conflicting #{snake_key} and #{camel_key} on thread entry", details}
    end
  end

  defp parse_thread_id(entry, seen_ids) do
    with {:ok, maybe_id} <- extract_dual_optional_string(entry, "thread_id", "threadId", %{}) do
      validate_extracted_thread_id(maybe_id, seen_ids)
    end
  end

  defp validate_extracted_thread_id(nil, _seen_ids) do
    {:error, :invalid_threads, "Thread entry is missing a string thread_id", %{}}
  end

  defp validate_extracted_thread_id("", _seen_ids) do
    {:error, :invalid_threads, "Thread entry has empty thread_id", %{}}
  end

  defp validate_extracted_thread_id(trimmed, seen_ids) do
    if MapSet.member?(seen_ids, trimmed) do
      {:error, :invalid_threads, "Duplicate thread_id #{inspect(trimmed)}", %{thread_id: trimmed}}
    else
      {:ok, trimmed}
    end
  end

  defp parse_thread_status(status, thread_id) when is_binary(status) do
    case Map.fetch(@status_map, status) do
      {:ok, normalized} ->
        {:ok, normalized}

      :error ->
        {:error, :invalid_threads, "Invalid thread status #{inspect(status)} for thread #{thread_id}",
         %{thread_id: thread_id, status: status}}
    end
  end

  defp parse_thread_status(status, thread_id) do
    {:error, :invalid_threads, "Invalid thread status #{inspect(status)} for thread #{thread_id}",
     %{thread_id: thread_id, status: status}}
  end

  defp parse_thread_updated_at(entry, thread_id) do
    details = %{thread_id: thread_id}

    with {:ok, maybe_ts} <- extract_dual_optional_string(entry, "updated_at", "updatedAt", details) do
      parse_optional_thread_datetime(maybe_ts, thread_id)
    end
  end

  defp parse_optional_thread_datetime(nil, _thread_id), do: {:ok, nil}

  defp parse_optional_thread_datetime(raw_ts, thread_id) do
    case DateTime.from_iso8601(raw_ts) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      {:error, _reason} ->
        {:error, :invalid_threads, "Invalid ISO-8601 updated_at #{inspect(raw_ts)} for thread #{thread_id}",
         %{thread_id: thread_id, updated_at: raw_ts}}
    end
  end

  defp resolve_thread_issue_ref(entry, config, thread_id) do
    details = %{thread_id: thread_id}
    title = Map.get(entry, "title")

    with {:ok, maybe_ref} <- extract_dual_optional_string(entry, "issue_ref", "issueRef", details),
         :ok <- validate_optional_title(title, details) do
      {:ok, resolve_validated_ref_fields(maybe_ref, title, config)}
    end
  end

  defp validate_optional_title(title, _details) when is_nil(title) or is_binary(title), do: :ok

  defp validate_optional_title(_title, details) do
    {:error, :invalid_threads, "Thread title must be a string when provided", details}
  end

  defp resolve_validated_ref_fields(maybe_ref, title, config) do
    trimmed_ref = maybe_ref || ""

    case parse_matching_ref(trimmed_ref, config) do
      {:ok, ref} -> ref
      :none -> extract_matching_title_ref(title, config)
    end
  end

  defp parse_matching_ref("", _config), do: :none

  defp parse_matching_ref(trimmed_ref, config) do
    case IssueRef.parse(trimmed_ref, config) do
      {:ok, %{ref: ref}} ->
        {:ok, ref}

      _ ->
        parse_matching_url(trimmed_ref, config)
    end
  end

  defp parse_matching_url(trimmed_ref, config) do
    case IssueRef.parse_url(trimmed_ref, config) do
      {:ok, %{ref: ref}} -> {:ok, ref}
      _ -> :none
    end
  end

  defp extract_matching_title_ref(title, config) do
    with {:ok, extracted} <- IssueRef.extract_from_title(title),
         {:ok, %{ref: ref}} <- IssueRef.parse(extracted, config) do
      ref
    else
      _ -> nil
    end
  end

  defp build_release_actions(sorted_issues, threads_by_ref, config) do
    Enum.flat_map(sorted_issues, fn issue ->
      release_actions_for_issue(issue, threads_by_ref, config)
    end)
  end

  defp release_actions_for_issue(issue, threads_by_ref, config) do
    if closed_or_terminal?(issue, config) do
      reason = if issue.issue_state != "OPEN", do: "issue_closed", else: "terminal_state"

      threads_by_ref
      |> Map.get(issue.ref, [])
      |> Enum.map(fn thread ->
        %{
          action: "release",
          issue_ref: issue.ref,
          thread_id: thread.thread_id,
          reason: reason
        }
      end)
    else
      []
    end
  end

  defp build_report_actions(sorted_issues, active_threads, threads_by_ref, config) do
    known_refs = MapSet.new(sorted_issues, & &1.ref)

    issue_reports =
      Enum.flat_map(sorted_issues, fn issue ->
        if closed_or_terminal?(issue, config) do
          []
        else
          attached = Map.get(threads_by_ref, issue.ref, [])
          report_for_open_issue(issue, attached, config)
        end
      end)

    orphan_reports =
      active_threads
      |> Enum.filter(fn thread -> thread.status == "error" and not MapSet.member?(known_refs, thread.issue_ref) end)
      |> Enum.map(fn thread ->
        %{
          action: "report",
          issue_ref: thread.issue_ref,
          thread_id: thread.thread_id,
          reason: "orphan_thread_error"
        }
      end)

    issue_reports ++ orphan_reports
  end

  defp report_for_open_issue(issue, attached, config) do
    error_reports =
      attached
      |> Enum.filter(&(&1.status == "error"))
      |> Enum.map(fn thread ->
        %{
          action: "report",
          issue_ref: issue.ref,
          thread_id: thread.thread_id,
          reason: "thread_error"
        }
      end)

    error_reports ++ role_specific_reports(issue, attached, config)
  end

  defp role_specific_reports(issue, attached, config) do
    if issue_matches_assignees?(issue, config) do
      matching_role_reports(issue, attached, config)
    else
      []
    end
  end

  defp matching_role_reports(issue, attached, config) do
    case classify_resume_issue(issue, attached, config) do
      :missing_thread ->
        [%{action: "report", issue_ref: issue.ref, thread_id: nil, reason: "missing_thread_for_resume"}]

      {:unclaimed, thread} ->
        [%{action: "report", issue_ref: issue.ref, thread_id: thread.thread_id, reason: "resume_unclaimed"}]

      _ ->
        dispatch_idle_reports(issue, attached, config)
    end
  end

  defp dispatch_idle_reports(issue, attached, config) do
    if role_for(issue, config) == :dispatch and attached != [] and Enum.all?(attached, &(&1.status == "idle")) do
      [%{action: "report", issue_ref: issue.ref, thread_id: hd(attached).thread_id, reason: "dispatch_thread_idle"}]
    else
      []
    end
  end

  defp build_resume_actions(sorted_issues, threads_by_ref, config, initial_slots) do
    {reversed_actions, slots, skipped} =
      Enum.reduce(sorted_issues, {[], initial_slots, 0}, fn issue, {acc, slots, skipped} ->
        attached = Map.get(threads_by_ref, issue.ref, [])

        case classify_resume_issue(issue, attached, config) do
          {:resumable, thread} when slots > 0 ->
            revision = Map.get(issue, :status_updated_at) || Map.get(issue, :updated_at) || "none"

            action = %{
              action: "resume",
              issue_ref: issue.ref,
              thread_id: thread.thread_id,
              status: issue.state,
              client_request_id: "resume:#{issue.ref}:#{revision}"
            }

            {[action | acc], slots - 1, skipped}

          {:resumable, _thread} ->
            {acc, slots, skipped + 1}

          _ ->
            {acc, slots, skipped}
        end
      end)

    {Enum.reverse(reversed_actions), slots, skipped}
  end

  defp classify_resume_issue(issue, attached, config) do
    if open_matching_role?(issue, config, :resume) do
      classify_attached_resume_threads(issue, attached)
    else
      :not_resume
    end
  end

  defp classify_attached_resume_threads(_issue, []), do: :missing_thread

  defp classify_attached_resume_threads(issue, attached) do
    has_blocker? = Enum.any?(attached, &(&1.status in ["running", "error"]))
    idle_thread = if has_blocker?, do: nil, else: Enum.find(attached, &(&1.status == "idle"))

    case idle_thread do
      nil -> :blocked
      thread -> classify_idle_resume_thread(issue, thread)
    end
  end

  defp classify_idle_resume_thread(issue, thread) do
    if resume_unclaimed?(issue, thread), do: {:unclaimed, thread}, else: {:resumable, thread}
  end

  defp resume_unclaimed?(issue, thread) do
    case {Map.get(thread, :updated_at), parse_iso8601(Map.get(issue, :status_updated_at))} do
      {%DateTime{} = thread_dt, %DateTime{} = status_dt} ->
        DateTime.compare(thread_dt, status_dt) == :gt

      _ ->
        false
    end
  end

  defp parse_iso8601(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      {:error, _} -> nil
    end
  end

  defp parse_iso8601(_), do: nil

  defp build_dispatch_actions(sorted_issues, threads_by_ref, archived_counts, config, initial_slots) do
    {reversed_actions, slots, skipped} =
      Enum.reduce(sorted_issues, {[], initial_slots, 0}, fn issue, {acc, slots, skipped} ->
        attached = Map.get(threads_by_ref, issue.ref, [])

        cond do
          not dispatchable?(issue, attached, config) ->
            {acc, slots, skipped}

          slots > 0 ->
            action = %{
              action: "dispatch",
              issue_ref: issue.ref,
              title: "[#{issue.ref}] #{issue.title}",
              url: issue.url,
              status: issue.state,
              client_request_id: dispatch_request_id(issue, archived_counts)
            }

            {[action | acc], slots - 1, skipped}

          true ->
            {acc, slots, skipped + 1}
        end
      end)

    {Enum.reverse(reversed_actions), slots, skipped}
  end

  defp dispatch_request_id(issue, archived_counts) do
    base =
      case Map.get(issue, :status_updated_at) do
        ts when is_binary(ts) and ts != "" -> "#{issue.ref}:#{ts}"
        _ -> issue.ref
      end

    case Map.get(archived_counts, issue.ref, 0) do
      0 -> base
      count -> "#{base}:re:#{count}"
    end
  end

  defp dispatchable?(issue, attached, config) do
    attached == [] and open_matching_role?(issue, config, :dispatch)
  end

  defp open_matching_role?(issue, config, expected_role) do
    issue.issue_state == "OPEN" and role_for(issue, config) == expected_role and
      issue_matches_assignees?(issue, config)
  end

  defp issue_matches_assignees?(issue, config) do
    Config.matches_assignees?(config, List.wrap(Map.get(issue, :assignees)))
  end

  defp closed_or_terminal?(issue, config) do
    issue.issue_state != "OPEN" or role_for(issue, config) == :terminal
  end

  defp role_for(issue, config) do
    case Config.state_role(config, issue.state) do
      {:ok, {role, _canonical}} -> role
      :error -> nil
    end
  end

  defp attach_action_tool_calls(%{action: "dispatch"} = action, rendered_prompts, config, _workflow_path) do
    workspace_strategy =
      %{"type" => "worktree", "startFromOrigin" => true}
      |> maybe_put_arg("baseRef", config.base_ref)

    launch_args =
      %{
        "title" => action.title,
        "message" => Map.fetch!(rendered_prompts, action.issue_ref),
        "workspaceStrategy" => workspace_strategy,
        "clientRequestId" => action.client_request_id
      }
      |> maybe_put_arg("modelSelection", config.model_selection)
      |> maybe_put_arg("projectId", config.t3_project_id)

    link_issue_args =
      %{"threadId" => "$launched.threadId", "url" => action.url}
      |> maybe_put_arg("projectId", config.t3_project_id)

    tool_calls = [
      %{tool: "t3_thread_launch", arguments: launch_args},
      %{tool: "link_issue", arguments: link_issue_args}
    ]

    Map.put(action, :tool_calls, tool_calls)
  end

  defp attach_action_tool_calls(%{action: "resume"} = action, _rendered_prompts, config, workflow_path) do
    send_args = %{
      "threadId" => action.thread_id,
      "mode" => "queue",
      "clientRequestId" => action.client_request_id,
      "message" => build_resume_message(action, config, workflow_path)
    }

    Map.put(action, :tool_calls, [%{tool: "t3_thread_send", arguments: send_args}])
  end

  defp attach_action_tool_calls(%{action: "release"} = action, _rendered_prompts, _config, _workflow_path) do
    organize_args = %{"threadId" => action.thread_id, "action" => "archive"}
    Map.put(action, :tool_calls, [%{tool: "t3_thread_organize", arguments: organize_args}])
  end

  defp attach_action_tool_calls(%{action: "report"} = action, _rendered_prompts, _config, _workflow_path) do
    Map.put(action, :tool_calls, [])
  end

  defp build_resume_message(action, config, workflow_path) do
    in_progress_state = List.first(config.states.in_progress)
    next_state = List.first(config.states.hold) || List.first(config.states.terminal)
    cli_prefix = resume_cli_prefix(workflow_path)

    step_three =
      if is_binary(next_state) do
        """
        3. Once verification passes, transition the issue to #{next_state}:
           #{cli_prefix} issue status "#{action.issue_ref}" --from "#{in_progress_state}" --to "#{next_state}"
        """
      else
        "3. Once verification passes, report completion in T3.\n"
      end

    """
    Issue #{action.issue_ref} entered #{action.status}.
    1. Before editing code, claim #{in_progress_state} (stop immediately on exit code 3 or 5; use the Machine A symphony-t3 binary path from the initial BRIEF if not on PATH):
       #{cli_prefix} issue status "#{action.issue_ref}" --from "#{action.status}" --to "#{in_progress_state}"
    2. Complete the requested rework in this worktree.
    #{String.trim_trailing(step_three)}
    """
    |> String.trim()
  end

  defp resume_cli_prefix(workflow_path) when is_binary(workflow_path) and workflow_path != "" do
    ~s(symphony-t3 --workflow "#{workflow_path}")
  end

  defp resume_cli_prefix(_), do: "symphony-t3"

  defp maybe_put_arg(map, _key, nil), do: map
  defp maybe_put_arg(map, key, value), do: Map.put(map, key, value)
end
