defmodule SymphonyT3.Plan do
  @moduledoc """
  Pure deterministic scheduler that reconciles observed GitHub Project issues
  against observed T3 threads without performing IO.
  """

  alias SymphonyT3.Config
  alias SymphonyT3.IssueRef

  @valid_thread_statuses ["running", "idle", "error", "archived"]

  @type thread :: %{
          thread_id: String.t(),
          status: String.t(),
          issue_ref: String.t()
        }

  @type result :: %{
          actions: [map()],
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
    raw_threads
    |> Enum.reduce_while({:ok, {[], MapSet.new()}}, fn entry, {:ok, {acc, seen_ids}} ->
      case parse_single_thread(entry, config, seen_ids) do
        {:keep, thread, next_seen} -> {:cont, {:ok, {[thread | acc], next_seen}}}
        {:skip, next_seen} -> {:cont, {:ok, {acc, next_seen}}}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
    |> finalize_threads()
  end

  def parse_threads(_, %Config{}) do
    {:error, :invalid_threads, "Threads JSON must be an array of thread objects", %{}}
  end

  @spec compute([map()], [thread()], Config.t()) :: result()
  def compute(issues, threads, %Config{} = config) when is_list(issues) and is_list(threads) do
    active_threads =
      threads
      |> Enum.reject(&(&1.status == "archived"))
      |> Enum.sort_by(& &1.thread_id)

    running_count = Enum.count(active_threads, &(&1.status == "running"))
    initial_slots = max(0, config.max_concurrent_agents - running_count)
    threads_by_ref = Enum.group_by(active_threads, & &1.issue_ref)
    sorted_issues = Enum.sort_by(issues, & &1.number)

    release_actions = build_release_actions(sorted_issues, threads_by_ref, config)
    report_actions = build_report_actions(sorted_issues, threads_by_ref, config)

    {resume_actions, slots_after_resume, skipped_resume} =
      build_resume_actions(sorted_issues, threads_by_ref, config, initial_slots)

    {dispatch_actions, final_slots, skipped_dispatch} =
      build_dispatch_actions(sorted_issues, threads_by_ref, config, slots_after_resume)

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

  defp finalize_threads({:ok, {threads, _seen_ids}}), do: {:ok, Enum.reverse(threads)}
  defp finalize_threads(error), do: error

  defp parse_single_thread(entry, config, seen_ids) when is_map(entry) do
    with {:ok, thread_id} <- parse_thread_id(Map.get(entry, "thread_id"), seen_ids),
         {:ok, status} <- parse_thread_status(Map.get(entry, "status"), thread_id),
         {:ok, resolved_ref} <- resolve_thread_issue_ref(entry, config, thread_id) do
      next_seen = MapSet.put(seen_ids, thread_id)

      case resolved_ref do
        nil -> {:skip, next_seen}
        issue_ref -> {:keep, %{thread_id: thread_id, status: status, issue_ref: issue_ref}, next_seen}
      end
    end
  end

  defp parse_single_thread(_, _config, _seen_ids) do
    {:error, :invalid_threads, "Each thread entry must be a JSON object", %{}}
  end

  defp parse_thread_id(raw_id, seen_ids) when is_binary(raw_id) do
    trimmed = String.trim(raw_id)

    cond do
      trimmed == "" ->
        {:error, :invalid_threads, "Thread entry has empty thread_id", %{}}

      MapSet.member?(seen_ids, trimmed) ->
        {:error, :invalid_threads, "Duplicate thread_id #{inspect(trimmed)}", %{thread_id: trimmed}}

      true ->
        {:ok, trimmed}
    end
  end

  defp parse_thread_id(_, _seen_ids) do
    {:error, :invalid_threads, "Thread entry is missing a string thread_id", %{}}
  end

  defp parse_thread_status(status, _thread_id) when status in @valid_thread_statuses do
    {:ok, status}
  end

  defp parse_thread_status(status, thread_id) do
    {:error, :invalid_threads, "Invalid thread status #{inspect(status)} for thread #{thread_id}",
     %{thread_id: thread_id, status: status}}
  end

  defp resolve_thread_issue_ref(entry, config, thread_id) do
    raw_ref = Map.get(entry, "issue_ref")
    title = Map.get(entry, "title")

    if (is_nil(raw_ref) or is_binary(raw_ref)) and (is_nil(title) or is_binary(title)) do
      resolve_validated_ref_fields(raw_ref, title, config, thread_id)
    else
      {:error, :invalid_threads, "Thread issue_ref and title must be strings when provided", %{thread_id: thread_id}}
    end
  end

  defp resolve_validated_ref_fields(raw_ref, title, config, thread_id) do
    trimmed_ref = if is_binary(raw_ref), do: String.trim(raw_ref), else: ""

    if trimmed_ref != "" do
      parse_explicit_issue_ref(trimmed_ref, config, thread_id)
    else
      {:ok, extract_matching_title_ref(title, config)}
    end
  end

  defp parse_explicit_issue_ref(trimmed_ref, config, thread_id) do
    case IssueRef.parse(trimmed_ref, config) do
      {:ok, %{ref: ref}} ->
        {:ok, ref}

      {:error, :not_found} ->
        {:ok, nil}

      {:error, :usage} ->
        {:error, :invalid_threads, "Invalid issue_ref #{inspect(trimmed_ref)} on thread #{thread_id}",
         %{thread_id: thread_id, issue_ref: trimmed_ref}}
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

  defp build_report_actions(sorted_issues, threads_by_ref, config) do
    Enum.flat_map(sorted_issues, fn issue ->
      if closed_or_terminal?(issue, config) do
        []
      else
        attached = Map.get(threads_by_ref, issue.ref, [])
        report_for_open_issue(issue, attached, config)
      end
    end)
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

    if attached == [] and role_for(issue, config) == :resume do
      error_reports ++
        [
          %{
            action: "report",
            issue_ref: issue.ref,
            thread_id: nil,
            reason: "missing_thread_for_resume"
          }
        ]
    else
      error_reports
    end
  end

  defp build_resume_actions(sorted_issues, threads_by_ref, config, initial_slots) do
    {reversed_actions, slots, skipped} =
      Enum.reduce(sorted_issues, {[], initial_slots, 0}, fn issue, {acc, slots, skipped} ->
        attached = Map.get(threads_by_ref, issue.ref, [])

        case resumable_thread(issue, attached, config) do
          {:ok, thread} when slots > 0 ->
            action = %{
              action: "resume",
              issue_ref: issue.ref,
              thread_id: thread.thread_id,
              status: issue.state,
              client_request_id: "resume:#{issue.ref}:#{issue.updated_at || "none"}"
            }

            {[action | acc], slots - 1, skipped}

          {:ok, _thread} ->
            {acc, slots, skipped + 1}

          :none ->
            {acc, slots, skipped}
        end
      end)

    {Enum.reverse(reversed_actions), slots, skipped}
  end

  defp resumable_thread(issue, attached, config) do
    has_blocker? = Enum.any?(attached, &(&1.status in ["running", "error"]))

    if issue.issue_state == "OPEN" and role_for(issue, config) == :resume and not has_blocker? do
      case Enum.find(attached, &(&1.status == "idle")) do
        nil -> :none
        thread -> {:ok, thread}
      end
    else
      :none
    end
  end

  defp build_dispatch_actions(sorted_issues, threads_by_ref, config, initial_slots) do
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
              client_request_id: issue.ref
            }

            {[action | acc], slots - 1, skipped}

          true ->
            {acc, slots, skipped + 1}
        end
      end)

    {Enum.reverse(reversed_actions), slots, skipped}
  end

  defp dispatchable?(issue, attached, config) do
    issue.issue_state == "OPEN" and attached == [] and role_for(issue, config) == :dispatch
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
end
