defmodule SymphonyT3.Plan do
  @moduledoc """
  Pure deterministic scheduler that reconciles observed GitHub Project issues
  against observed T3 threads without performing IO.
  """

  alias SymphonyT3.Config
  alias SymphonyT3.IssueRef
  alias SymphonyT3.QAHandoff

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
  @max_summary_graphemes 24
  @ascii_tag_regex ~r/\A\[([^\[\]]*)\]/u
  @cjk_tag_regex ~r/\A【([^【】]*)】/u

  @type thread :: %{
          required(:thread_id) => String.t(),
          required(:status) => String.t(),
          required(:issue_ref) => String.t(),
          required(:managed) => boolean(),
          optional(:worker) => String.t(),
          optional(:qa_idle) => true,
          optional(:updated_at) => DateTime.t() | nil,
          optional(:last_merging_wake_at) => DateTime.t() | nil,
          optional(:repair) => :link | :rename,
          optional(:conflict) => :missing_primary_link
        }

  @type snapshot :: %{
          threads: [thread()],
          unavailable_workers: [String.t()]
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

  @type worker_summary :: %{
          id: String.t(),
          available: boolean(),
          used: non_neg_integer(),
          max_concurrent_agents: pos_integer(),
          available_slots_before: non_neg_integer(),
          available_slots_after: non_neg_integer()
        }

  @type result :: %{
          actions: [action()],
          summary: %{
            required(:running) => non_neg_integer(),
            required(:max_concurrent_agents) => pos_integer(),
            required(:available_slots_before) => non_neg_integer(),
            required(:available_slots_after) => non_neg_integer(),
            required(:dispatched) => non_neg_integer(),
            required(:resumed) => non_neg_integer(),
            required(:released) => non_neg_integer(),
            required(:reported) => non_neg_integer(),
            required(:skipped_capacity) => non_neg_integer(),
            optional(:workers) => [worker_summary()]
          }
        }

  @spec parse_threads(term(), Config.t()) ::
          {:ok, [thread()]} | {:error, :invalid_threads | :ambiguous_binding, String.t(), map()}
  def parse_threads(raw_threads, %Config{} = config) do
    with {:ok, %{threads: threads}} <- parse_snapshot(raw_threads, config) do
      {:ok, threads}
    end
  end

  @spec parse_snapshot(term(), Config.t()) ::
          {:ok, snapshot()} | {:error, :invalid_threads | :ambiguous_binding, String.t(), map()}
  def parse_snapshot(raw_threads, %Config{} = config) when is_list(raw_threads) do
    with {:ok, threads} <- parse_thread_entries(raw_threads, nil, config) do
      {:ok, %{threads: threads, unavailable_workers: []}}
    end
  end

  def parse_snapshot(%{"threads" => raw_threads} = wrapper, %Config{} = config) when is_list(raw_threads) do
    with {:ok, current_thread_id} <- parse_current_thread_id(wrapper),
         {:ok, unavailable_workers} <- parse_unavailable_workers(wrapper, config),
         {:ok, threads} <- parse_thread_entries(raw_threads, current_thread_id, config) do
      {:ok, %{threads: threads, unavailable_workers: unavailable_workers}}
    end
  end

  def parse_snapshot(_, %Config{}) do
    {:error, :invalid_threads, "Threads JSON must be an array of thread objects or a t3_thread_list response object",
     %{}}
  end

  @spec compute([map()], [thread()], Config.t(), keyword()) :: result()
  def compute(issues, threads, %Config{} = config, opts \\ [])
      when is_list(issues) and is_list(threads) and is_list(opts) do
    {archived_threads, raw_active} = Enum.split_with(threads, &(&1.status == "archived"))
    active_threads = Enum.sort_by(raw_active, & &1.thread_id)
    workers = Config.effective_workers(config)
    unavailable_set = MapSet.new(Keyword.get(opts, :unavailable_workers, []))

    archived_counts =
      archived_threads |> Enum.filter(&managed?/1) |> Enum.frequencies_by(& &1.issue_ref)

    owned_threads = Enum.filter(active_threads, &managed?/1)
    {conflicted_threads, healthy_owned} = Enum.split_with(owned_threads, &conflicted?/1)
    owned_by_ref = Enum.group_by(owned_threads, & &1.issue_ref)
    conflicted_refs = MapSet.new(conflicted_threads, & &1.issue_ref)

    linked_by_ref =
      healthy_owned
      |> Enum.reject(&(Map.get(&1, :repair) == :link or MapSet.member?(conflicted_refs, &1.issue_ref)))
      |> Enum.group_by(& &1.issue_ref)

    sorted_issues = Enum.sort_by(issues, & &1.number)
    {used_by_worker, total_used} = compute_wip_usage(sorted_issues, owned_threads, owned_by_ref, workers, config)
    initial_slots = initial_worker_slots(workers, used_by_worker, unavailable_set)

    release_actions = build_release_actions(sorted_issues, linked_by_ref, config, unavailable_set)
    conflict_reports = build_conflict_reports(conflicted_threads)
    report_actions = conflict_reports ++ build_report_actions(sorted_issues, healthy_owned, owned_by_ref, config)

    merging_actions =
      build_merging_actions(sorted_issues, owned_by_ref, config, unavailable_set)

    {resume_actions, slots_after_resume, skipped_resume} =
      build_resume_actions(sorted_issues, owned_by_ref, config, initial_slots, unavailable_set)

    {qa_actions, after_qa, skipped_qa} =
      build_qa_actions(
        sorted_issues,
        owned_by_ref,
        config,
        slots_after_resume,
        unavailable_set,
        Keyword.get(opts, :qa_ready, %{})
      )

    {dispatch_actions, final_slots, skipped_dispatch} =
      build_dispatch_actions(
        sorted_issues,
        owned_by_ref,
        archived_counts,
        config,
        workers,
        after_qa,
        unavailable_set
      )

    {repair_actions, repair_reports} = build_repair_actions(sorted_issues, owned_by_ref, config, unavailable_set)

    actions =
      repair_actions ++
        release_actions ++
        repair_reports ++ report_actions ++ merging_actions ++ resume_actions ++ qa_actions ++ dispatch_actions

    summary =
      build_summary(
        config,
        workers,
        unavailable_set,
        used_by_worker,
        total_used,
        initial_slots,
        final_slots,
        %{
          dispatched: length(dispatch_actions),
          resumed: length(resume_actions) + Enum.count(merging_actions, &(&1.action == "resume")),
          released: length(release_actions),
          reported:
            length(report_actions) + length(repair_reports) +
              Enum.count(merging_actions ++ qa_actions, &(&1.action == "report")),
          skipped_capacity: skipped_resume + skipped_qa + skipped_dispatch
        }
      )

    %{actions: actions, summary: summary}
  end

  defp managed?(thread), do: Map.get(thread, :managed, false) == true
  defp conflicted?(thread), do: not is_nil(Map.get(thread, :conflict))

  @spec format_short_title(map(), Config.t()) :: String.t()
  def format_short_title(%{number: number} = issue, %Config{} = config) when is_integer(number) do
    tag = format_issue_tag(number, config.thread_title_prefix)
    summary = clean_issue_summary(Map.get(issue, :title, ""))

    if summary != "" do
      "#{tag} · #{summary}"
    else
      "#{tag} · Issue #{number}"
    end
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

  defp parse_unavailable_workers(wrapper, config) do
    has_snake? = Map.has_key?(wrapper, "unavailable_workers")
    has_camel? = Map.has_key?(wrapper, "unavailableWorkers")

    cond do
      has_snake? and has_camel? ->
        {:error, :invalid_threads, "Snapshot cannot specify both unavailable_workers and unavailableWorkers", %{}}

      has_snake? ->
        validate_unavailable_workers_list(Map.get(wrapper, "unavailable_workers"), config)

      has_camel? ->
        validate_unavailable_workers_list(Map.get(wrapper, "unavailableWorkers"), config)

      true ->
        {:ok, []}
    end
  end

  defp validate_unavailable_workers_list(nil, _config), do: {:ok, []}

  defp validate_unavailable_workers_list(list, config) when is_list(list) do
    known_ids = config |> Config.effective_workers() |> MapSet.new(& &1.id)

    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      if is_binary(item) and MapSet.member?(known_ids, item) do
        {:cont, {:ok, [item | acc]}}
      else
        {:halt, {:error, :invalid_threads, "Unknown or invalid unavailable worker #{inspect(item)}", %{worker: item}}}
      end
    end)
    |> finalize_unavailable_workers()
  end

  defp validate_unavailable_workers_list(_, _config) do
    {:error, :invalid_threads, "unavailable_workers must be a list of configured worker IDs", %{}}
  end

  defp finalize_unavailable_workers({:ok, list}), do: {:ok, list |> Enum.reverse() |> Enum.uniq()}
  defp finalize_unavailable_workers(error), do: error

  defp validate_current_thread_id(nil), do: {:ok, nil}

  defp validate_current_thread_id("") do
    {:error, :invalid_threads, "current_thread_id/currentThreadId must be a non-empty string when provided", %{}}
  end

  defp validate_current_thread_id(id), do: {:ok, id}

  defp parse_thread_entries(raw_threads, current_thread_id, config) do
    raw_threads
    |> Enum.reduce_while({:ok, {[], MapSet.new()}}, fn entry, {:ok, {acc, seen_ids}} ->
      case parse_single_thread(entry, current_thread_id, config, seen_ids) do
        {:keep, threads, next_seen} -> {:cont, {:ok, {Enum.reverse(threads, acc), next_seen}}}
        {:skip, next_seen} -> {:cont, {:ok, {acc, next_seen}}}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
    |> finalize_threads()
  end

  defp finalize_threads({:ok, {threads, _seen_ids}}), do: {:ok, Enum.reverse(threads)}
  defp finalize_threads(error), do: error

  defp parse_single_thread(entry, current_thread_id, config, seen_ids) when is_map(entry) do
    with {:ok, worker} <- parse_thread_worker(entry, config),
         {:ok, thread_id} <- parse_thread_id(entry, seen_ids, worker.id) do
      next_seen = MapSet.put(seen_ids, {worker.id, thread_id})

      if is_nil(worker.environment_id) and thread_id == current_thread_id do
        {:skip, next_seen}
      else
        parse_non_current_thread(entry, thread_id, next_seen, worker, config)
      end
    end
  end

  defp parse_single_thread(_, _current_thread_id, _config, _seen_ids) do
    {:error, :invalid_threads, "Each thread entry must be a JSON object", %{}}
  end

  defp parse_non_current_thread(entry, thread_id, next_seen, worker, config) do
    remote? = is_binary(worker.environment_id)

    with {:ok, status} <- parse_thread_status(Map.get(entry, "status"), thread_id),
         {:ok, updated_at} <- parse_thread_updated_at(entry, thread_id),
         {:ok, merging_wake} <- parse_last_merging_wake_at(entry, thread_id),
         {:ok, managed} <- parse_managed(entry, thread_id),
         {:ok, {refs, repair, conflict}} <- resolve_thread_issue_ref(entry, config, thread_id, managed, remote?) do
      worker_tag = if Config.multi_worker?(config), do: worker.id, else: nil

      threads =
        Enum.map(refs, fn ref ->
          thread_record(thread_id, status, ref, updated_at, managed, repair, conflict, worker_tag)
          |> maybe_put_merging_wake(merging_wake)
          |> maybe_put_arg(:qa_idle, qa_idle(entry, ref, worker))
        end)

      {:keep, threads, next_seen}
    end
  end

  # A normalized "idle" may be an interrupted or cancelled run. Require
  # positive observations from an actual thread read for a QA wake.
  defp qa_idle(
         %{"status" => status, "activeRunId" => nil, "pendingRequestCount" => 0, "issue_ref" => ref} = entry,
         ref,
         worker
       )
       when status in ["idle", "completed"] do
    if entry["projectId"] == worker.t3_project_id and
         entry["pendingBackgroundTasks"] in [nil, []] and entry["pendingQuestionRequestIds"] in [nil, []] and
         not Enum.any?(~w(waitingForInput blockedOnThreadWait archived snoozed), &entry[&1]),
       do: true
  end

  defp qa_idle(_, _, _), do: nil

  defp thread_record(thread_id, status, ref, updated_at, managed, repair, conflict, worker_tag) do
    %{thread_id: thread_id, status: status, issue_ref: ref, updated_at: updated_at, managed: managed}
    |> maybe_put_arg(:worker, worker_tag)
    |> maybe_put_arg(:repair, repair)
    |> maybe_put_arg(:conflict, conflict)
  end

  defp maybe_put_merging_wake(record, :absent), do: record
  defp maybe_put_merging_wake(record, {:present, dt}), do: Map.put(record, :last_merging_wake_at, dt)

  defp parse_thread_worker(entry, config) do
    with {:ok, explicit_worker} <- extract_optional_worker_name(entry),
         {:ok, env_id} <- extract_dual_optional_string(entry, "environment_id", "environmentId", %{}) do
      resolve_worker_entry(explicit_worker, env_id, config)
    end
  end

  defp extract_optional_worker_name(entry) do
    case Map.get(entry, "worker") do
      nil -> {:ok, nil}
      value when is_binary(value) -> {:ok, String.trim(value)}
      _ -> {:error, :invalid_threads, "Thread worker must be a string when provided", %{}}
    end
  end

  defp resolve_worker_entry(worker_id, env_id, config) when is_binary(worker_id) and worker_id != "" do
    case Config.worker_by_id(config, worker_id) do
      nil ->
        {:error, :invalid_threads, "Unknown worker #{inspect(worker_id)} on thread entry", %{worker: worker_id}}

      worker ->
        if is_binary(env_id) and env_id != "" and worker.environment_id != env_id do
          {:error, :invalid_threads, "Conflicting worker and environmentId on thread entry",
           %{worker: worker_id, environment_id: env_id}}
        else
          {:ok, worker}
        end
    end
  end

  defp resolve_worker_entry("", _env_id, _config) do
    {:error, :invalid_threads, "Thread worker must be a non-empty string when provided", %{}}
  end

  defp resolve_worker_entry(nil, env_id, config) when is_binary(env_id) and env_id != "" do
    case Enum.find(Config.effective_workers(config), &(&1.environment_id == env_id)) do
      nil ->
        {:error, :invalid_threads, "No configured worker matches environmentId #{inspect(env_id)}",
         %{environment_id: env_id}}

      worker ->
        {:ok, worker}
    end
  end

  defp resolve_worker_entry(nil, _env_id, config) do
    case Enum.filter(Config.effective_workers(config), &is_nil(&1.environment_id)) do
      [local_worker] ->
        {:ok, local_worker}

      _ ->
        {:error, :invalid_threads, "Thread entry must specify worker when no unique local worker is configured", %{}}
    end
  end

  defp parse_managed(entry, thread_id) do
    case Map.get(entry, "managed", false) do
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, :invalid_threads, "Thread managed must be a boolean", %{thread_id: thread_id}}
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

  defp parse_thread_id(entry, seen_ids, worker_id) do
    with {:ok, maybe_id} <- extract_dual_optional_string(entry, "thread_id", "threadId", %{}) do
      validate_extracted_thread_id(maybe_id, seen_ids, worker_id)
    end
  end

  defp validate_extracted_thread_id(nil, _seen_ids, _worker_id) do
    {:error, :invalid_threads, "Thread entry is missing a string thread_id", %{}}
  end

  defp validate_extracted_thread_id("", _seen_ids, _worker_id) do
    {:error, :invalid_threads, "Thread entry has empty thread_id", %{}}
  end

  defp validate_extracted_thread_id(trimmed, seen_ids, worker_id) do
    if MapSet.member?(seen_ids, {worker_id, trimmed}) do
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

  defp parse_last_merging_wake_at(entry, thread_id) do
    if Map.has_key?(entry, "last_merging_wake_at") or Map.has_key?(entry, "lastMergingWakeAt") do
      details = %{thread_id: thread_id}

      with {:ok, maybe_ts} <-
             extract_dual_optional_string(entry, "last_merging_wake_at", "lastMergingWakeAt", details),
           {:ok, dt} <- parse_optional_thread_datetime(maybe_ts, thread_id) do
        {:ok, {:present, dt}}
      end
    else
      {:ok, :absent}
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

  defp resolve_thread_issue_ref(entry, config, thread_id, managed, remote?) do
    details = %{thread_id: thread_id}
    title = Map.get(entry, "title")

    with {:ok, explicit} <- extract_dual_optional_string(entry, "issue_ref", "issueRef", details),
         {:ok, issues} <- extract_optional_issues(entry, managed, remote?, details),
         :ok <- validate_optional_title(title, details),
         {:ok, identities} <- native_refs(issues, details) do
      reconcile_refs(explicit, identities, title, config, managed, remote?, details)
    end
  end

  defp extract_optional_issues(%{"issues" => issues}, _managed, _remote?, _details) when is_list(issues),
    do: {:ok, issues}

  defp extract_optional_issues(entry, false, _remote?, _details) when not is_map_key(entry, "issues"), do: {:ok, []}
  defp extract_optional_issues(entry, _managed, true, _details) when not is_map_key(entry, "issues"), do: {:ok, []}

  defp extract_optional_issues(_, _, _, details),
    do: {:error, :invalid_threads, "Thread issues observation must be a list", details}

  defp validate_optional_title(title, _details) when is_nil(title) or is_binary(title), do: :ok
  defp validate_optional_title(_, details), do: {:error, :invalid_threads, "Thread title must be a string", details}

  defp native_refs(issues, details) do
    Enum.reduce_while(issues, {:ok, []}, fn issue, {:ok, refs} ->
      case native_ref(issue) do
        {:ok, ref} -> {:cont, {:ok, [ref | refs]}}
        :error -> {:halt, {:error, :invalid_threads, "Malformed or inconsistent issue binding", details}}
      end
    end)
  end

  defp native_ref(issue) when is_map(issue) do
    tracker = Map.get(issue, "tracker", "github")
    host = Map.get(issue, "host", "github.com")
    url = Map.get(issue, "url")

    with true <- binding_token?(tracker) and binding_token?(host),
         true <- coherent_binding_host?(url, host),
         true <- String.downcase(host) != "github.com" or String.downcase(tracker) == "github" do
      if String.downcase(tracker) == "github" and String.downcase(host) == "github.com" do
        github_binding(Map.get(issue, "scope"), Map.get(issue, "key"), url)
      else
        foreign_binding(tracker, host, url, issue["scope"], issue["key"])
      end
    else
      _ -> :error
    end
  end

  defp native_ref(_), do: :error

  defp binding_text?(value), do: is_binary(value) and String.trim(value) != ""
  defp binding_token?(value), do: binding_text?(value) and not Regex.match?(~r/\s/u, value)

  defp foreign_binding(tracker, host, url, scope, key) do
    if binding_text?(scope) and binding_text?(key) do
      {:ok, {:foreign, String.downcase(tracker), String.downcase(host), url, scope, key}}
    else
      :error
    end
  end

  defp coherent_binding_host?(nil, _host), do: true

  defp coherent_binding_host?(url, host) when is_binary(url) do
    case URI.new(String.trim(url)) do
      {:ok, %URI{scheme: scheme, host: url_host, userinfo: nil}}
      when scheme in ["https", "http"] and is_binary(url_host) ->
        String.downcase(url_host) == String.downcase(host)

      _ ->
        false
    end
  end

  defp coherent_binding_host?(_, _), do: false

  defp github_binding(scope, key, url) do
    scoped = if is_binary(scope) and is_binary(key), do: String.trim(scope) <> "#" <> String.trim(key)
    url_ref = github_url_ref(url)

    cond do
      not is_nil(url) and is_nil(url_ref) -> :error
      not is_nil(scope) or not is_nil(key) -> scoped_binding(scoped, url_ref)
      is_binary(url_ref) -> {:ok, String.downcase(url_ref)}
      true -> :error
    end
  end

  defp scoped_binding(scoped, url_ref) when is_binary(scoped) do
    if Regex.match?(~r/\A[^\/#\s]+\/[^\/#\s]+#[1-9][0-9]*\z/, scoped) and
         (is_nil(url_ref) or String.downcase(scoped) == String.downcase(url_ref)) do
      {:ok, String.downcase(scoped)}
    else
      :error
    end
  end

  defp scoped_binding(_, _), do: :error

  defp github_url_ref(url) when is_binary(url) do
    with {:ok, %URI{scheme: scheme, host: host, port: port, userinfo: nil, path: path}} <- URI.new(String.trim(url)),
         true <- scheme in ["https", "http"] and is_binary(host) and is_binary(path),
         true <- String.downcase(host) == "github.com" and port == URI.default_port(scheme),
         [_, owner, repo, number] <- Regex.run(~r/\A\/([^\/\s#?]+)\/([^\/\s#?]+)\/issues\/([1-9][0-9]*)\z/, path) do
      "#{owner}/#{repo}##{number}"
    else
      _ -> nil
    end
  end

  defp github_url_ref(_), do: nil

  defp malformed_explicit?(explicit) when is_binary(explicit) do
    cond do
      String.starts_with?(explicit, ["http://", "https://"]) -> is_nil(github_url_ref(explicit))
      String.contains?(explicit, "#") -> not Regex.match?(~r/\A[^\/#\s]+\/[^\/#\s]+#[1-9][0-9]*\z/, explicit)
      true -> false
    end
  end

  defp malformed_explicit?(_), do: false

  defp reconcile_refs(explicit, identities, title, config, managed, remote?, details) do
    native = Enum.uniq(identities)
    explicit_ref = canonical_ref(explicit)
    title_ref = extract_title_ref(title)

    cond do
      malformed_explicit?(explicit) ->
        {:error, :invalid_threads, "Malformed explicit issue binding", details}

      managed and is_binary(explicit_ref) ->
        reconcile_explicit_managed(explicit_ref, title_ref, native, title, config, remote?, details)

      managed ->
        reconcile_implicit_managed(title_ref, native, title, config, details)

      true ->
        reconcile_unmanaged(explicit_ref, title_ref, native, config, details)
    end
  end

  defp extract_title_ref(title) do
    case IssueRef.extract_from_title(title) do
      {:ok, ref} -> String.downcase(ref)
      :error -> nil
    end
  end

  defp reconcile_explicit_managed(explicit_ref, title_ref, native, title, config, remote?, details) do
    cond do
      different_refs?(explicit_ref, title_ref) ->
        binding_error("Conflicting issue bindings for thread", details)

      match = parse_matching_ref(explicit_ref, config) ->
        resolve_explicit_managed_state(match, explicit_ref in native, temporary_title?(title, match), remote?)

      true ->
        binding_error("Managed thread has no matching issue identity", details)
    end
  end

  defp resolve_explicit_managed_state(match, _linked?, true, true), do: {:ok, {[match], :rename, nil}}
  defp resolve_explicit_managed_state(match, _linked?, false, true), do: {:ok, {[match], nil, nil}}
  defp resolve_explicit_managed_state(match, true, true, false), do: {:ok, {[match], :rename, nil}}
  defp resolve_explicit_managed_state(match, true, false, false), do: {:ok, {[match], nil, nil}}
  defp resolve_explicit_managed_state(match, false, true, false), do: {:ok, {[match], :link, nil}}
  defp resolve_explicit_managed_state(match, false, false, false), do: {:ok, {[match], nil, :missing_primary_link}}

  defp reconcile_implicit_managed(title_ref, native, title, config, details) do
    cond do
      length(native) > 1 ->
        binding_error("Multiple issue bindings for managed thread", details)

      native_conflict?(title_ref, native) ->
        binding_error("Conflicting issue bindings for thread", details)

      true ->
        refs =
          resolved_refs(nil, native, title_ref)
          |> Enum.map(&parse_matching_ref(&1, config))
          |> Enum.reject(&is_nil/1)

        finalize_implicit_managed(refs, native, title, details)
    end
  end

  defp finalize_implicit_managed([], _native, _title, details),
    do: binding_error("Managed thread has no matching issue identity", details)

  defp finalize_implicit_managed([match], [], title, details) do
    if temporary_title?(title, match) do
      {:ok, {[match], :link, nil}}
    else
      binding_error("Unlinked managed Run requires exact temporary title", details)
    end
  end

  defp finalize_implicit_managed([match], _native, title, _details) do
    repair = if temporary_title?(title, match), do: :rename, else: nil
    {:ok, {[match], repair, nil}}
  end

  defp temporary_title?(title, match) when is_binary(title),
    do: String.downcase(title) == "[#{String.downcase(match)}]"

  defp temporary_title?(_, _), do: false

  defp reconcile_unmanaged(explicit_ref, title_ref, native, config, details) do
    if native_conflict?(explicit_ref, native) or different_refs?(explicit_ref, title_ref) do
      binding_error("Conflicting issue bindings for thread", details)
    else
      refs =
        resolved_refs(explicit_ref, native, title_ref)
        |> Enum.map(&parse_matching_ref(&1, config))
        |> Enum.reject(&is_nil/1)

      {:ok, {refs, nil, nil}}
    end
  end

  defp native_conflict?(nil, _), do: false
  defp native_conflict?(_, []), do: false
  defp native_conflict?(ref, native), do: ref not in native

  defp different_refs?(nil, _), do: false
  defp different_refs?(_, nil), do: false
  defp different_refs?(left, right), do: left != right

  defp binding_error(message, details), do: {:error, :ambiguous_binding, message, details}
  defp resolved_refs(_explicit, [_ | _] = native, _title), do: Enum.filter(native, &is_binary/1)
  defp resolved_refs(explicit, [], _title) when is_binary(explicit), do: [explicit]
  defp resolved_refs(nil, [], title), do: List.wrap(title)

  defp canonical_ref(ref) when ref in [nil, ""], do: nil

  defp canonical_ref(ref) do
    if String.starts_with?(ref, ["http://", "https://"]) do
      case github_url_ref(ref) do
        nil -> nil
        full -> String.downcase(full)
      end
    else
      if Regex.match?(~r/\A[^\/#\s]+\/[^\/#\s]+#[1-9][0-9]*\z/, ref), do: String.downcase(ref)
    end
  end

  defp parse_matching_ref(ref, config) do
    parsed = canonical_ref(ref)

    case parsed && IssueRef.parse(parsed, config) do
      {:ok, %{ref: matching}} -> matching
      _ -> nil
    end
  end

  defp build_repair_actions(issues, threads_by_ref, config, unavailable_set) do
    actions =
      Enum.flat_map(issues, fn issue ->
        owned = Map.get(threads_by_ref, issue.ref, [])

        owned
        |> Enum.filter(&Map.has_key?(&1, :repair))
        |> Enum.flat_map(&repair_action(&1, issue, owned, config, unavailable_set))
      end)

    Enum.split_with(actions, &(&1.action == "repair"))
  end

  defp repair_action(%{repair: repair, thread_id: id} = thread, issue, owned, config, unavailable_set) do
    worker_id = thread_worker_id(thread, config)

    cond do
      MapSet.member?(unavailable_set, worker_id) ->
        []

      repair == :rename and closed_or_terminal?(issue, config) ->
        []

      length(owned) > 1 ->
        [%{action: "report", issue_ref: issue.ref, thread_id: id, reason: "ambiguous_repair"}]

      repairable_issue?(issue, config) ->
        [
          %{
            action: "repair",
            issue_ref: issue.ref,
            thread_id: id,
            url: issue.url,
            title: format_short_title(issue, config),
            link: repair == :link
          }
          |> maybe_put_worker(worker_id, config)
        ]

      repair == :link or role_for(issue, config) in [:resume, :merging] ->
        [%{action: "report", issue_ref: issue.ref, thread_id: id, reason: "repair_deferred"}]

      true ->
        []
    end
  end

  defp repairable_issue?(issue, config) do
    issue.issue_state == "OPEN" and role_for(issue, config) in [:dispatch, :in_progress, :hold] and
      issue_matches_assignees?(issue, config)
  end

  defp build_release_actions(sorted_issues, threads_by_ref, config, unavailable_set) do
    Enum.flat_map(sorted_issues, fn issue ->
      release_actions_for_issue(issue, threads_by_ref, config, unavailable_set)
    end)
  end

  defp release_actions_for_issue(issue, threads_by_ref, config, unavailable_set) do
    if closed_or_terminal?(issue, config) and not closure_mismatch?(issue, config) do
      reason = if issue.issue_state != "OPEN", do: "issue_closed", else: "terminal_state"

      threads_by_ref
      |> Map.get(issue.ref, [])
      |> Enum.reject(&MapSet.member?(unavailable_set, thread_worker_id(&1, config)))
      |> Enum.map(fn thread ->
        %{
          action: "release",
          issue_ref: issue.ref,
          thread_id: thread.thread_id,
          reason: reason
        }
        |> maybe_put_worker(thread_worker_id(thread, config), config)
      end)
    else
      []
    end
  end

  defp closure_mismatch?(issue, config) do
    Config.qa_enabled?(config) and not verified_closure?(issue, config)
  end

  defp verified_closure?(%{issue_state: "CLOSED", state_reason: "COMPLETED"} = issue, config) do
    named_state?(issue.state, "done") and role_for(issue, config) == :terminal and
      (previous_state?(issue, "qa") or trusted_test_completion?(issue, config))
  end

  defp verified_closure?(%{issue_state: "CLOSED", state_reason: reason} = issue, config)
       when reason in ["NOT_PLANNED", "DUPLICATE"] do
    role_for(issue, config) != :terminal
  end

  defp verified_closure?(_, _), do: false

  defp trusted_test_completion?(issue, %{test_completion_login: login}) when is_binary(login) do
    previous_state?(issue, "test") and
      named_state?(get_in(issue, [:status_transition, :closed_by]), String.downcase(login))
  end

  defp trusted_test_completion?(_issue, _config), do: false

  defp previous_state?(issue, name), do: named_state?(get_in(issue, [:status_transition, :previous_status]), name)
  defp named_state?(state, name) when is_binary(state), do: String.downcase(String.trim(state)) == name
  defp named_state?(_, _), do: false

  defp build_conflict_reports(conflicted_threads) do
    Enum.map(conflicted_threads, fn thread ->
      %{
        action: "report",
        issue_ref: thread.issue_ref,
        thread_id: thread.thread_id,
        reason: "binding_conflict"
      }
    end)
  end

  defp build_report_actions(sorted_issues, active_threads, threads_by_ref, config) do
    known_refs = MapSet.new(sorted_issues, & &1.ref)

    issue_reports =
      Enum.flat_map(sorted_issues, fn issue ->
        attached = Map.get(threads_by_ref, issue.ref, [])

        cond do
          not closed_or_terminal?(issue, config) -> report_for_open_issue(issue, attached, config)
          attached != [] and closure_mismatch?(issue, config) -> [issue_report(issue, "qa_closure_mismatch")]
          true -> []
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
      |> Enum.filter(&(&1.status == "error" and not conflicted?(&1)))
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

  defp issue_report(issue, reason), do: %{action: "report", issue_ref: issue.ref, thread_id: nil, reason: reason}

  defp role_specific_reports(issue, attached, config) do
    managed_qa = Config.qa_enabled?(config) and attached != []

    cond do
      managed_qa and unverified_qa?(issue) ->
        [issue_report(issue, "qa_handoff_unverified")]

      issue_matches_assignees?(issue, config) ->
        matching_role_reports(issue, attached, config)

      managed_qa and role_for(issue, config) == :resume ->
        [issue_report(issue, "rework_assignee_mismatch")]

      true ->
        []
    end
  end

  defp matching_role_reports(issue, attached, config) do
    case classify_resume_issue(issue, attached, config) do
      :invalid_event ->
        [issue_report(issue, "invalid_rework_event")]

      :ambiguous_owner ->
        [issue_report(issue, "ambiguous_rework_owner")]

      :missing_thread ->
        [issue_report(issue, "missing_thread_for_resume")]

      {:unclaimed, thread} ->
        [%{action: "report", issue_ref: issue.ref, thread_id: thread.thread_id, reason: "resume_unclaimed"}]

      _ ->
        dispatch_idle_reports(issue, attached, config)
    end
  end

  defp dispatch_idle_reports(issue, attached, config) do
    if role_for(issue, config) == :dispatch and attached != [] and
         Enum.all?(attached, &(&1.status == "idle" and not Map.has_key?(&1, :repair) and not conflicted?(&1))) do
      [%{action: "report", issue_ref: issue.ref, thread_id: hd(attached).thread_id, reason: "dispatch_thread_idle"}]
    else
      []
    end
  end

  defp build_merging_actions(issues, threads_by_ref, config, unavailable_set) do
    candidates =
      issues
      |> Enum.filter(&open_matching_role?(&1, config, :merging))
      |> Enum.sort_by(&{merging_revision(&1), &1.number})

    unresolved =
      issues
      |> Enum.filter(&tracked_open_merging?(&1, threads_by_ref, config))
      |> Enum.sort_by(&{merging_revision(&1), &1.number})
      |> Enum.find(&unresolved_merging_issue?(&1, threads_by_ref))

    unsettled_hold = Enum.find_value(issues, &unsettled_hold_owner(&1, threads_by_ref, config))

    case {candidates, unresolved} do
      {[], nil} ->
        []

      {[], blocking} ->
        [merging_pending_report(blocking, threads_by_ref)]

      {[first | _], blocking} ->
        decide_merging_candidate(first, blocking, unsettled_hold, threads_by_ref, config, unavailable_set)
    end
  end

  defp decide_merging_candidate(first, unresolved, unsettled_hold, threads_by_ref, config, unavailable_set) do
    cond do
      MapSet.size(unavailable_set) > 0 ->
        [merging_report(first, "merging_worker_unavailable")]

      unsettled_hold ->
        {issue, thread} = unsettled_hold
        [merging_report(issue, "merging_hold_activity_pending") |> Map.put(:thread_id, thread.thread_id)]

      unresolved ->
        [merging_pending_report(unresolved, threads_by_ref)]

      true ->
        schedule_merging(first, Map.get(threads_by_ref, first.ref, []), config)
    end
  end

  defp tracked_open_merging?(issue, threads_by_ref, config) do
    issue.issue_state == "OPEN" and role_for(issue, config) == :merging and
      (issue_matches_assignees?(issue, config) or Map.get(threads_by_ref, issue.ref, []) != [])
  end

  defp unresolved_merging_issue?(issue, threads_by_ref) do
    threads_by_ref
    |> Map.get(issue.ref, [])
    |> Enum.any?(&(not merging_thread_predates_entry?(issue, &1)))
  end

  defp merging_pending_report(unresolved, threads_by_ref) do
    blocking_thread =
      threads_by_ref
      |> Map.get(unresolved.ref, [])
      |> Enum.find(&(not merging_thread_predates_entry?(unresolved, &1)))

    merging_report(unresolved, "merging_outcome_pending")
    |> Map.put(:thread_id, blocking_thread.thread_id)
  end

  defp unsettled_hold_owner(issue, threads_by_ref, config) do
    if issue.issue_state == "OPEN" and
         role_for(issue, config) not in [:merging, :terminal] and
         not named_state?(issue.state, "test") and
         requires_merge_hold?(issue, config) do
      threads = Map.get(threads_by_ref, issue.ref, [])

      case Enum.find(threads, &(&1.status in ["running", "error"])) do
        nil -> nil
        thread -> {issue, thread}
      end
    end
  end

  defp unverified_qa?(issue), do: named_state?(issue.state, "qa") and not previous_state?(issue, "test")

  defp requires_merge_hold?(issue, config) do
    (Config.qa_enabled?(config) and unverified_qa?(issue)) or withdrawn_or_unknown?(issue, config)
  end

  defp withdrawn_or_unknown?(issue, config) do
    case Map.get(issue, :status_transition) do
      %{previous_status: previous} when is_binary(previous) ->
        match?({:ok, {:merging, _}}, Config.state_role(config, previous))

      _ ->
        true
    end
  end

  defp merging_revision(issue) do
    case parse_iso8601(Map.get(issue, :status_updated_at)) do
      %DateTime{} = revision -> DateTime.to_unix(revision, :microsecond)
      nil -> 0
    end
  end

  defp merging_thread_predates_entry?(issue, %{status: "idle"} = thread) do
    case parse_iso8601(Map.get(issue, :status_updated_at)) do
      %DateTime{} = status_dt ->
        merging_cycle_unwoken?(thread, status_dt)

      nil ->
        false
    end
  end

  defp merging_thread_predates_entry?(_issue, _thread), do: false

  defp merging_cycle_unwoken?(thread, status_dt) do
    case Map.fetch(thread, :last_merging_wake_at) do
      {:ok, nil} ->
        true

      {:ok, %DateTime{} = wake_dt} ->
        DateTime.compare(wake_dt, status_dt) == :lt

      :error ->
        case Map.get(thread, :updated_at) do
          %DateTime{} = thread_dt -> DateTime.compare(thread_dt, status_dt) == :lt
          _ -> false
        end
    end
  end

  defp schedule_merging(issue, [thread], config),
    do: schedule_merging_owner(issue, thread, config)

  defp schedule_merging(issue, _attached, _config),
    do: [merging_report(issue, "merging_owner_missing_or_ambiguous")]

  defp schedule_merging_owner(issue, thread, config) do
    worker_id = thread_worker_id(thread, config)

    if not resumable_owner?(thread) or Map.has_key?(thread, :repair) or conflicted?(thread) do
      [merging_report(issue, "merging_owner_conflict")]
    else
      action =
        %{
          action: "resume",
          phase: "merging",
          issue_ref: issue.ref,
          thread_id: thread.thread_id,
          status: issue.state,
          status_updated_at: issue.status_updated_at,
          client_request_id: "merge:#{issue.ref}:#{issue.status_updated_at}"
        }
        |> maybe_put_worker(worker_id, config)

      [action]
    end
  end

  defp merging_report(issue, reason) do
    %{action: "report", issue_ref: issue.ref, thread_id: nil, reason: reason}
  end

  defp build_resume_actions(sorted_issues, threads_by_ref, config, initial_slots, unavailable_set) do
    {reversed_actions, slots, skipped} =
      Enum.reduce(sorted_issues, {[], initial_slots, 0}, fn issue, {acc, slots, skipped} ->
        attached = Map.get(threads_by_ref, issue.ref, [])

        case classify_resume_issue(issue, attached, config) do
          {:resumable, thread} ->
            schedule_resume_for_thread(issue, thread, config, unavailable_set, acc, slots, skipped)

          _ ->
            {acc, slots, skipped}
        end
      end)

    {Enum.reverse(reversed_actions), slots, skipped}
  end

  defp schedule_resume_for_thread(issue, thread, config, unavailable_set, acc, slots, skipped) do
    worker_id = thread_worker_id(thread, config)

    cond do
      MapSet.member?(unavailable_set, worker_id) ->
        {acc, slots, skipped}

      Map.fetch!(slots, worker_id) > 0 ->
        event = rework_event(issue, config)
        revision = event || Map.get(issue, :status_updated_at) || Map.get(issue, :updated_at) || "none"

        action =
          %{
            action: "resume",
            issue_ref: issue.ref,
            thread_id: thread.thread_id,
            status: issue.state,
            client_request_id: "resume:#{issue.ref}:#{revision}"
          }
          |> maybe_put_arg(:rework_event_id, event)
          |> maybe_put_worker(worker_id, config)

        {[action | acc], Map.update!(slots, worker_id, &(&1 - 1)), skipped}

      true ->
        {acc, slots, skipped + 1}
    end
  end

  defp classify_resume_issue(issue, attached, config) do
    cond do
      not open_matching_role?(issue, config, :resume) -> :not_resume
      (Config.qa_enabled?(config) or config.budget_shadow) and length(attached) > 1 -> :ambiguous_owner
      rework_event(issue, config) == :invalid -> :invalid_event
      true -> classify_attached_resume_threads(issue, attached)
    end
  end

  # Only a witnessed Test return can be submitted for a budget opinion.
  # The opaque event ID is also interpolated into a shell command in the brief.
  defp rework_event(issue, config) do
    if config.budget_shadow and named_state?(issue.state, "rework") and previous_state?(issue, "test") do
      id = Map.get(issue.status_transition, :id)
      if is_binary(id) and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id), do: id, else: :invalid
    end
  end

  defp classify_attached_resume_threads(_issue, []), do: :missing_thread

  defp classify_attached_resume_threads(issue, attached) do
    has_blocker? = Enum.any?(attached, &(&1.status in ["running", "error"] or conflicted?(&1)))
    idle_thread = if has_blocker?, do: nil, else: Enum.find(attached, &resumable_owner?/1)

    case idle_thread do
      nil -> :blocked
      thread -> classify_idle_resume_thread(issue, thread)
    end
  end

  defp resumable_owner?(thread) do
    thread.status == "idle" and managed?(thread) and Map.get(thread, :repair) != :link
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

  defp build_qa_actions(issues, owners, config, slots, unavailable, ready) do
    candidates = Enum.filter(issues, &Map.has_key?(ready, &1.ref))

    {actions, free, skipped} =
      Enum.reduce(candidates, {[], slots, 0}, fn issue, acc ->
        owner = Map.get(owners, issue.ref, [])
        decision = qa_decision(issue, owner, ready[issue.ref], config, unavailable)
        schedule_qa(decision, issue, acc)
      end)

    {Enum.reverse(actions), free, skipped}
  end

  defp qa_decision(_, _, %{reason: reason}, _, _), do: {:report, reason}

  defp qa_decision(issue, [thread], ready, config, unavailable) do
    cond do
      not current_test?(issue, ready, config) ->
        {:report, "qa_ineligible"}

      MapSet.size(unavailable) > 0 ->
        {:report, "qa_incomplete_pool"}

      not qa_owner?(thread, ready, config) ->
        {:report, "qa_owner_conflict"}

      thread.status != "idle" or Map.get(thread, :qa_idle) != true ->
        :wait

      true ->
        {:ready, ready}
    end
  end

  defp qa_decision(_, _, _, _, _), do: {:report, "qa_owner_missing_or_ambiguous"}

  defp current_test?(issue, ready, config) do
    Config.qa_enabled?(config) and named_state?(issue.state, "test") and
      previous_state?(issue, "merging") and issue.issue_state == "OPEN" and
      issue.status_transition.id == ready.event_id and QAHandoff.eligible?(issue, config)
  end

  defp qa_owner?(thread, ready, config) do
    thread.thread_id == ready.thread_id and thread_worker_id(thread, config) == ready.worker and
      not conflicted?(thread) and is_nil(Map.get(thread, :repair))
  end

  defp schedule_qa(:wait, _, acc), do: acc

  defp schedule_qa({:report, reason}, issue, {acc, slots, skipped}),
    do: {[issue_report(issue, reason) | acc], slots, skipped}

  defp schedule_qa({:ready, ready}, issue, {acc, slots, skipped}) do
    if Map.fetch!(slots, ready.worker) > 0 do
      action =
        ready
        |> Map.delete(:identity)
        |> Map.merge(%{
          action: "qa_ready",
          issue_ref: issue.ref,
          item_id: issue.project_item_id,
          event: issue.status_transition
        })

      {[action | acc], Map.update!(slots, ready.worker, &(&1 - 1)), skipped}
    else
      {acc, slots, skipped + 1}
    end
  end

  defp build_dispatch_actions(
         sorted_issues,
         threads_by_ref,
         archived_counts,
         config,
         workers,
         initial_slots,
         unavailable_set
       ) do
    {reversed_actions, slots, skipped} =
      Enum.reduce(sorted_issues, {[], initial_slots, 0}, fn issue, {acc, slots, skipped} ->
        attached = Map.get(threads_by_ref, issue.ref, [])

        if dispatchable?(issue, attached, config) do
          schedule_dispatch_for_issue(issue, archived_counts, config, workers, unavailable_set, acc, slots, skipped)
        else
          {acc, slots, skipped}
        end
      end)

    {Enum.reverse(reversed_actions), slots, skipped}
  end

  defp schedule_dispatch_for_issue(issue, archived_counts, config, workers, unavailable_set, acc, slots, skipped) do
    case pick_dispatch_worker(workers, slots, unavailable_set) do
      nil ->
        {acc, slots, skipped + 1}

      worker ->
        action =
          %{
            action: "dispatch",
            issue_ref: issue.ref,
            launch_title: "[#{issue.ref}]",
            title: format_short_title(issue, config),
            url: issue.url,
            status: issue.state,
            client_request_id: dispatch_request_id(issue, archived_counts)
          }
          |> maybe_put_worker(worker.id, config)

        {[action | acc], Map.update!(slots, worker.id, &(&1 - 1)), skipped}
    end
  end

  defp pick_dispatch_worker(workers, slots, unavailable_set) do
    workers
    |> Enum.filter(fn worker ->
      not MapSet.member?(unavailable_set, worker.id) and Map.fetch!(slots, worker.id) > 0
    end)
    |> select_least_loaded_worker(slots)
  end

  defp select_least_loaded_worker([], _slots), do: nil

  defp select_least_loaded_worker(candidates, slots) do
    Enum.min_by(
      candidates,
      fn worker ->
        used = worker.max_concurrent_agents - Map.fetch!(slots, worker.id)
        {used, worker.max_concurrent_agents}
      end,
      fn {used_a, max_a}, {used_b, max_b} -> used_a * max_b <= used_b * max_a end
    )
  end

  defp compute_wip_usage(sorted_issues, owned_threads, owned_by_ref, workers, config) do
    open_in_progress_refs =
      sorted_issues
      |> Enum.filter(&open_in_progress?(&1, config))
      |> MapSet.new(& &1.ref)

    thread_pairs =
      owned_threads
      |> Enum.filter(fn thread ->
        thread.status == "running" or MapSet.member?(open_in_progress_refs, thread.issue_ref)
      end)
      |> Enum.map(fn thread -> {thread_worker_id(thread, config), thread.issue_ref} end)

    manual_pairs =
      sorted_issues
      |> Enum.filter(fn issue ->
        open_in_progress?(issue, config) and Map.get(owned_by_ref, issue.ref, []) == [] and
          issue_matches_assignees?(issue, config)
      end)
      |> Enum.map(fn issue -> {hd(workers).id, issue.ref} end)

    occupied_pairs = MapSet.new(thread_pairs ++ manual_pairs)

    used_by_worker =
      Map.new(workers, fn worker ->
        count = Enum.count(occupied_pairs, fn {wid, _ref} -> wid == worker.id end)
        {worker.id, count}
      end)

    {used_by_worker, MapSet.size(occupied_pairs)}
  end

  defp open_in_progress?(issue, config) do
    issue.issue_state == "OPEN" and role_for(issue, config) == :in_progress
  end

  defp initial_worker_slots(workers, used_by_worker, unavailable_set) do
    Map.new(workers, fn worker ->
      free =
        if MapSet.member?(unavailable_set, worker.id) do
          0
        else
          max(0, worker.max_concurrent_agents - Map.fetch!(used_by_worker, worker.id))
        end

      {worker.id, free}
    end)
  end

  defp build_summary(config, workers, unavailable_set, used_by_worker, total_used, initial_slots, final_slots, counts) do
    base = %{
      running: total_used,
      max_concurrent_agents: Config.total_max_concurrent_agents(config),
      available_slots_before: sum_slot_map(initial_slots),
      available_slots_after: sum_slot_map(final_slots),
      dispatched: counts.dispatched,
      resumed: counts.resumed,
      released: counts.released,
      reported: counts.reported,
      skipped_capacity: counts.skipped_capacity
    }

    if Config.multi_worker?(config) do
      worker_summaries =
        Enum.map(workers, fn worker ->
          %{
            id: worker.id,
            available: not MapSet.member?(unavailable_set, worker.id),
            used: Map.fetch!(used_by_worker, worker.id),
            max_concurrent_agents: worker.max_concurrent_agents,
            available_slots_before: Map.fetch!(initial_slots, worker.id),
            available_slots_after: Map.fetch!(final_slots, worker.id)
          }
        end)

      Map.put(base, :workers, worker_summaries)
    else
      base
    end
  end

  defp sum_slot_map(slots), do: slots |> Map.values() |> Enum.sum()

  defp thread_worker_id(thread, config) do
    Map.get(thread, :worker) || hd(Config.effective_workers(config)).id
  end

  defp maybe_put_worker(action, worker_id, config) do
    if Config.multi_worker?(config), do: Map.put(action, :worker, worker_id), else: action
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
    attached == [] and open_matching_role?(issue, config, :dispatch) and
      not issue_excluded_by_labels?(issue, config) and
      not issue_blocked_by_open?(issue)
  end

  defp issue_blocked_by_open?(issue) do
    issue
    |> Map.get(:blocked_by, [])
    |> List.wrap()
    |> Enum.any?(&(is_map(&1) and Map.get(&1, :state) != "CLOSED"))
  end

  defp issue_excluded_by_labels?(issue, config) do
    Config.excluded_by_labels?(config, List.wrap(Map.get(issue, :labels)))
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
    worker = Config.worker_by_id(config, Map.get(action, :worker))

    workspace_strategy =
      %{"type" => "worktree", "startFromOrigin" => true}
      |> maybe_put_arg("baseRef", config.base_ref)

    launch_args =
      %{
        "title" => Map.get(action, :launch_title) || action.title,
        "message" => launch_message(action, Map.fetch!(rendered_prompts, action.issue_ref), worker),
        "workspaceStrategy" => workspace_strategy,
        "clientRequestId" => action.client_request_id
      }
      |> maybe_put_arg("environmentId", worker.environment_id)
      |> maybe_put_arg("modelSelection", worker.model_selection)
      |> maybe_put_arg("projectId", worker.t3_project_id)

    rename_args =
      %{
        "threadId" => "$launched.threadId",
        "action" => "rename",
        "title" => action.title,
        "clientRequestId" => "rename:#{action.client_request_id}"
      }
      |> maybe_put_arg("environmentId", worker.environment_id)

    ungroup_args =
      %{
        "threadId" => "$launched.threadId",
        "action" => "ungroup"
      }
      |> maybe_put_arg("environmentId", worker.environment_id)

    unpin_args =
      %{
        "threadId" => "$launched.threadId",
        "action" => "unpin"
      }
      |> maybe_put_arg("environmentId", worker.environment_id)

    link_calls =
      if is_binary(worker.environment_id) do
        []
      else
        link_issue_args =
          %{"threadId" => "$launched.threadId", "url" => action.url}
          |> maybe_put_arg("projectId", worker.t3_project_id)

        [%{tool: "link_issue", arguments: link_issue_args}]
      end

    tool_calls =
      [%{tool: "t3_thread_launch", arguments: launch_args}] ++
        link_calls ++
        [
          %{tool: "t3_thread_update", arguments: rename_args},
          %{tool: "t3_thread_group", arguments: ungroup_args},
          %{tool: "t3_thread_organize", arguments: unpin_args}
        ]

    Map.put(action, :tool_calls, tool_calls)
  end

  defp attach_action_tool_calls(%{action: "repair"} = action, _prompts, config, _workflow_path) do
    worker = Config.worker_by_id(config, Map.get(action, :worker))

    link =
      if action.link and is_nil(worker.environment_id) do
        args =
          %{"threadId" => action.thread_id, "url" => action.url}
          |> maybe_put_arg("projectId", worker.t3_project_id)

        [%{tool: "link_issue", arguments: args}]
      else
        []
      end

    rename = %{
      tool: "t3_thread_update",
      arguments:
        %{
          "threadId" => action.thread_id,
          "action" => "rename",
          "title" => action.title,
          "clientRequestId" => "rename:repair:#{action.thread_id}"
        }
        |> maybe_put_arg("environmentId", worker.environment_id)
    }

    Map.put(action, :tool_calls, link ++ [rename])
  end

  defp attach_action_tool_calls(%{action: "resume"} = action, _rendered_prompts, config, workflow_path) do
    worker = Config.worker_by_id(config, Map.get(action, :worker))

    send_args =
      %{
        "threadId" => action.thread_id,
        "mode" => "queue",
        "clientRequestId" => action.client_request_id,
        "message" => build_resume_message(action, config, workflow_path, worker)
      }
      |> maybe_put_arg("environmentId", worker.environment_id)

    Map.put(action, :tool_calls, [%{tool: "t3_thread_send", arguments: send_args}])
  end

  defp attach_action_tool_calls(%{action: "release"} = action, _rendered_prompts, config, _workflow_path) do
    worker = Config.worker_by_id(config, Map.get(action, :worker))

    organize_args =
      %{"threadId" => action.thread_id, "action" => "archive"}
      |> maybe_put_arg("environmentId", worker.environment_id)

    Map.put(action, :tool_calls, [%{tool: "t3_thread_organize", arguments: organize_args}])
  end

  defp attach_action_tool_calls(%{action: type} = action, _rendered_prompts, _config, _workflow_path)
       when type in ["report", "qa_ready"] do
    Map.put(action, :tool_calls, [])
  end

  defp launch_message(action, prompt, worker) do
    marker = Jason.encode!(%{issue_ref: action.issue_ref, client_request_id: action.client_request_id})
    preamble = remote_worker_preamble(action, worker)
    "SYMPHONY_T3_RUN_V1 " <> marker <> "\n\n" <> preamble <> prompt
  end

  defp remote_worker_preamble(_action, %{environment_id: nil}), do: ""

  defp remote_worker_preamble(action, worker) do
    cli_note =
      case worker_cli_prefix(worker, nil) do
        "symphony-t3" -> ""
        prefix -> "Use this machine's Symphony CLI for status updates: `#{prefix}`.\n"
      end

    "Remote worker (`#{worker.id}`): before editing code, call local `link_issue(url: \"#{action.url}\")` so T3 displays the issue link on this thread.\n" <>
      cli_note <> "\n"
  end

  defp build_resume_message(%{phase: "merging"} = action, config, workflow_path, worker) do
    cli_prefix = worker_cli_prefix(worker, workflow_path)

    """
    Issue #{action.issue_ref} entered #{action.status} at status_updated_at #{action.status_updated_at}.
    Continue only in this original managed Lead thread #{action.thread_id} and its bound worktree. Keep the issue in #{action.status} during this merge attempt.
    Follow the repository WORKFLOW.md Merging contract, including the current candidate helper and guard bound to this exact status_updated_at and the exact current candidate.
    Fetch the target base branch first and run the authoritative merging guard from origin/master (never rely on a stale copy in the PR worktree).
    Read back the current board state and merge cycle. Validate the frozen PR candidate binding and guard checks for the repository, PR, base and head SHA before any merge. This wake-up and the board state alone do not bypass guard checks. Never grant or fabricate approval or candidate metadata.
    Do not introduce unapproved feature edits in Merging; sync the target base branch only as authorized by the repository WORKFLOW.md Merging contract when clean and re-verified, returning to In Review on conflicts or failed checks. Use power-land only when the contract authorizes it and all eligibility checks pass.
    Before any merge, reconcile prior attempts against the current remote PR and target branch. If an attempt's outcome is unknown, reconcile only. Do not retry or issue a duplicate merge after interruption.
    Use this worker's Symphony CLI for status updates: #{cli_prefix}
    Only a verified merge advances Merging to Test through the Symphony CLI. Changed source, conflicts or failed checks return to In Review as the contract requires; human-requested rework uses the Project board. Never advance to Done or close the issue.
    If authorization, candidate binding, guard evidence or outcome cannot be verified, keep Merging and report the blocker for reconciliation.
    #{regression_handoff(config, worker.workflow_path || workflow_path)}
    """
    |> String.trim()
  end

  defp build_resume_message(action, config, workflow_path, worker) do
    in_progress_state = List.first(config.states.in_progress)
    cli_prefix = worker_cli_prefix(worker, workflow_path)

    instructions = rework_delivery(config, action, cli_prefix, in_progress_state)

    """
    Issue #{action.issue_ref} entered #{action.status}.
    1. Before editing code, claim #{in_progress_state} (stop immediately on exit code 3 or 5; use the Machine A symphony-t3 binary path from the initial BRIEF if not on PATH):
       #{cli_prefix} issue status "#{action.issue_ref}" --from "#{action.status}" --to "#{in_progress_state}"#{rework_claim_suffix(action)}
    #{String.trim_trailing(instructions)}
    """
    |> String.trim()
  end

  defp rework_claim_suffix(%{rework_event_id: id}) do
    """
     --from-event "#{id}"
       Test -> Rework. Save this event and the claim receipt. Stop unless exit 0, changed=true and a fresh issues get confirms Rework -> In Progress. No opinion without a matching claim_event_id.
       At the repair or total cap follow the repository Lead budget protocol. Shadow Arbiter advice never grants rounds. Pause in In Review for human approval.
    """
    |> String.trim_trailing()
  end

  defp rework_claim_suffix(_action), do: ""

  defp regression_handoff(config, path) do
    if Config.qa_enabled?(config) do
      """
      After entering Test, read the current QA handoff in #{path}. Save the Test event ID before regression.
      Stay in Test until all required business paths pass on the real environment running the verified merge.
      Local checks, fixtures, CI builds, login or health checks alone cannot advance Test to QA.
      Preserve pending evidence unchanged. Review the originals and verify the accepted copy with --require-pass.
      Use --from-event and --regression-archive with the accepted copy only. Never manufacture evidence.
      """
    else
      ""
    end
  end

  defp rework_delivery(config, action, cli_prefix, in_progress_state) do
    case {Config.qa_enabled?(config) or Map.has_key?(action, :rework_event_id), config.states.hold} do
      {true, _} ->
        """
        2. Before editing, check the current failure evidence, merged version and remaining rounds. For Test or QA returns, use a new fix branch and new PR from the current target.
        3. Follow WORKFLOW.md for verification, review and a fresh Merging candidate. Never reuse an old approval, skip Test, advance to Done or close the issue.
        """

      {false, [next_state | _]} ->
        """
        2. Complete the requested rework in this worktree.
        3. Once verification passes, transition the issue to #{next_state}:
           #{cli_prefix} issue status "#{action.issue_ref}" --from "#{in_progress_state}" --to "#{next_state}"
        """

      {false, []} ->
        "2. Complete the requested rework in this worktree.\n3. Once verification passes, report completion in T3.\n"
    end
  end

  defp worker_cli_prefix(worker, fallback_workflow_path) do
    cli = worker.cli_path || "symphony-t3"
    wf = worker.workflow_path || fallback_workflow_path

    if is_binary(wf) and wf != "" do
      ~s(#{cli} --workflow "#{wf}")
    else
      cli
    end
  end

  defp format_issue_tag(number, prefix) when is_binary(prefix), do: "#{prefix}-#{number}"
  defp format_issue_tag(number, nil), do: "##{number}"

  defp clean_issue_summary(raw_title) when is_binary(raw_title) do
    trimmed = String.trim(raw_title)

    trimmed
    |> strip_leading_bracket_tags(nil, trimmed)
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> truncate_graphemes(@max_summary_graphemes)
  end

  defp strip_leading_bracket_tags(text, last_inner, original) do
    case match_leading_tag(text) do
      [full_match, inner] ->
        rest =
          text
          |> binary_part(byte_size(full_match), byte_size(text) - byte_size(full_match))
          |> String.trim_leading()

        strip_leading_bracket_tags(rest, String.trim(inner), original)

      nil ->
        choose_summary_source(text, last_inner, original)
    end
  end

  defp match_leading_tag("[" <> _ = text), do: Regex.run(@ascii_tag_regex, text)
  defp match_leading_tag("【" <> _ = text), do: Regex.run(@cjk_tag_regex, text)
  defp match_leading_tag(_text), do: nil

  defp choose_summary_source(text, _last_inner, _original) when text != "", do: text
  defp choose_summary_source("", last_inner, _original) when is_binary(last_inner) and last_inner != "", do: last_inner
  defp choose_summary_source("", _last_inner, _original), do: ""

  defp truncate_graphemes(text, max_len) do
    graphemes = String.graphemes(text)

    if length(graphemes) > max_len do
      prefix =
        graphemes
        |> Enum.take(max_len - 1)
        |> Enum.join()
        |> String.trim_trailing()

      prefix <> "…"
    else
      text
    end
  end

  defp maybe_put_arg(map, _key, nil), do: map
  defp maybe_put_arg(map, key, value), do: Map.put(map, key, value)
end
