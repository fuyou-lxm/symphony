defmodule SymphonyT3.QAHandoff do
  @moduledoc """
  Observes sealed verifier archives on the single controller. Planning never
  writes. An exclusive claim fences a Test cycle before the first send attempt.
  """

  alias SymphonyT3.Config
  alias SymphonyT3.GitHubProject
  alias SymphonyT3.Regression

  @spec inventory(Config.t()) :: tuple()
  def inventory(config) do
    with :ok <- enabled(config),
         {:ok, issues} <- GitHubProject.list_issues(config, statuses: ["Test"], test_events: true) do
      items = Enum.map(issues, &inventory_item/1)
      {:ok, %{project_id: config.project_id, items: items, counts: Enum.frequencies_by(items, & &1.classification)}}
    end
  end

  defp inventory_item(issue) do
    %{
      issue_ref: issue.ref,
      classification: classify(issue.status_transition),
      event_id: get_in(issue, [:status_transition, :id]),
      previous_status: get_in(issue, [:status_transition, :previous_status]),
      status_updated_at: issue.status_updated_at
    }
  end

  defp classify(nil), do: "unverified_event"
  defp classify(%{previous_status: ""}), do: "missing_previous"

  defp classify(%{previous_status: prior}) do
    if String.downcase(String.trim(prior)) == "merging", do: "from_merging", else: "other_source"
  end

  defp enabled(config) do
    if Config.qa_enabled?(config),
      do: :ok,
      else: {:error, :invalid_config, "QA handoff requires the opt-in QA workflow", %{}}
  end

  @spec markers(Config.t(), Path.t() | nil) :: tuple()
  def markers(_config, nil), do: {:ok, []}

  def markers(config, inbox) do
    with :ok <- enabled(config),
         {:ok, entries} <- entries(inbox) do
      markers =
        for name <- Enum.sort(entries),
            not String.starts_with?(name, "."),
            root = Path.join(inbox, name),
            {:ok, %{"schemaVersion" => 1, "projectId" => project, "issueRef" => _, "testEventId" => _} = marker} <-
              [Regression.ready_marker(root)],
            project == config.project_id,
            do: {root, marker}

      {:ok, markers}
    end
  end

  @spec observe(Config.t(), [map()], Path.t() | nil, term(), list()) :: tuple()
  def observe(config, issues, inbox, snapshot, markers) do
    current =
      for issue <- issues,
          issue.issue_state == "OPEN",
          String.downcase(issue.state || "") == "test",
          classify(issue.status_transition) == "from_merging",
          into: %{},
          do: {{issue.ref, issue.status_transition.id}, issue}

    ready =
      for {root, %{"issueRef" => ref, "testEventId" => event} = marker} <- markers,
          issue = current[{ref, event}],
          do: {ref, candidate(inbox, root, marker, issue, config)}

    if complete_pool?(snapshot, config) do
      {:ok, ready |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.new(&unique/1)}
    else
      {:ok, Map.new(ready, fn {ref, _} -> {ref, %{reason: "qa_incomplete_pool"}} end)}
    end
  end

  # Missing workers are not evidence that there is only one Lead.
  defp complete_pool?(%{"nextCursor" => cursor}, _) when not is_nil(cursor), do: false
  defp complete_pool?(_, %Config{workers: nil}), do: true

  defp complete_pool?(%{"observedWorkers" => ids}, config) when is_list(ids),
    do: Enum.sort(ids) == Enum.sort(Enum.map(config.workers, & &1.id))

  defp complete_pool?(_, _), do: false

  defp entries(inbox) do
    with true <- Path.type(inbox) == :absolute,
         {:ok, %{type: :directory}} <- File.lstat(inbox),
         {:ok, names} <- File.ls(inbox) do
      {:ok, names}
    else
      _ -> {:error, :invalid_config, "QA inbox must be an accessible absolute directory", %{}}
    end
  end

  defp unique({ref, candidates}) do
    case Enum.uniq_by(candidates, &Map.get(&1, :identity, &1)) do
      [one] -> {ref, one}
      _ -> {ref, %{reason: "qa_ambiguous_evidence"}}
    end
  end

  defp candidate(inbox, root, marker, issue, config) do
    event = issue.status_transition.id
    cycle = digest([config.project_id, issue.ref, event])
    issue = Map.put(issue, :project_id, config.project_id)

    with {:error, :enoent} <- File.lstat(receipt(inbox, cycle)),
         {:ok, evidence, decision} <- Regression.wake_evidence(root, issue, marker),
         true <- Map.take(marker, Map.keys(evidence)) == evidence,
         %{"worker" => worker, "threadId" => thread, "runId" => run} <- marker,
         true <- Enum.all?([worker, thread, run, event, marker["instanceId"]], &safe_id?/1),
         %{environment_id: env, t3_project_id: project} <- Config.worker_by_id(config, worker),
         source = Map.get(marker, "archiveDirectory", marker["workerArchive"]),
         true <- Map.get(marker, "workerArchive", source) == source,
         archive = if(is_nil(env) and is_nil(source) and decision == "accepted", do: root, else: source),
         true <- safe_archive?(archive),
         true <- not is_nil(env) or local_source?(source, inbox, issue, marker, evidence, decision) do
      request = "qa:" <> digest([cycle, run])
      identity = [request, worker, thread, evidence["manifestSha256"], source]

      %{
        identity: identity,
        cycle: cycle,
        thread_id: thread,
        worker: worker,
        archive: archive,
        event_id: event,
        run_id: run,
        merged_sha: evidence["mergedSha"],
        instance_id: evidence["instanceId"],
        manifest_sha256: evidence["manifestSha256"],
        review_decision: decision,
        client_request_id: request,
        claim_id: digest([identity, archive, issue.project_item_id, env, project])
      }
    else
      {:ok, %File.Stat{}} -> %{reason: "qa_outcome_pending"}
      _ -> %{reason: "qa_invalid_evidence"}
    end
  end

  # A pending KOMP run must be reviewed in its original location. The
  # controller copy includes ready.json, which is not a sealed artifact.
  defp local_source?(nil, _inbox, _issue, _marker, _evidence, "accepted"), do: true

  defp local_source?(path, inbox, issue, marker, evidence, decision) do
    not String.starts_with?(path <> "/", Path.expand(inbox) <> "/") and
      File.lstat(Path.join(path, "ready.json")) == {:error, :enoent} and
      Regression.wake_evidence(path, issue, marker) == {:ok, evidence, decision}
  end

  defp safe_id?(id), do: is_binary(id) and Regex.match?(~r/\A[A-Za-z0-9_:.%=-]+\z/, id)

  defp safe_archive?(path) do
    is_binary(path) and Regex.match?(~r/\A\/[A-Za-z0-9_.\/+\-]+\z/, path) and Path.expand(path) == path
  end

  defp digest(values), do: :crypto.hash(:sha256, Jason.encode!(values)) |> Base.encode16(case: :lower)
  defp receipt(inbox, cycle), do: Path.join(inbox, ".qa-attempt-" <> cycle)

  @spec claim(map(), String.t(), Path.t(), Config.t(), Path.t()) :: tuple()
  def claim(plan, id, inbox, config, workflow_path) do
    with %{action: "qa_ready", claim_id: ^id} = action <- Enum.find(plan.actions, &(Map.get(&1, :claim_id) == id)),
         {:ok, current} <- GitHubProject.get_issue(config, action.issue_ref),
         true <- current.issue_state == "OPEN" and current.status_transition == action.event,
         true <- current.project_item_id == action.item_id and eligible?(current, config),
         args = send_arguments(action, config, workflow_path),
         attempt =
           Map.take(action, [:issue_ref, :event_id, :run_id, :worker, :thread_id, :client_request_id, :manifest_sha256]),
         :ok <- File.write(receipt(inbox, action.cycle), Jason.encode!(attempt), [:exclusive, :sync]) do
      {:ok, %{tool_calls: [%{tool: "t3_thread_send", arguments: args}]}}
    else
      {:error, code, msg, details} -> {:error, code, msg, details}
      _ -> {:error, :state_conflict, "QA wake unavailable or already attempted. Reconcile before retrying.", %{}}
    end
  end

  @spec eligible?(map(), Config.t()) :: boolean()
  def eligible?(issue, config) do
    Config.matches_assignees?(config, issue.assignees) and not Config.excluded_by_labels?(config, issue.labels)
  end

  defp send_arguments(action, config, workflow_path) do
    worker = Config.worker_by_id(config, action.worker)

    {instructions, reviewed_path} = handoff_review(action)

    message = """
    SYMPHONY_T3_QA_V1 #{action.client_request_id}
    Resume only the original Lead of #{action.issue_ref} in Test. Read #{worker.workflow_path || workflow_path}.
    Recheck open Project item #{action.item_id}, Merging -> Test event #{action.event_id}, ownership, Workpad merge #{action.merged_sha},
    frozen required scope, deployment on #{action.instance_id}, and original business observations for run #{action.run_id}.
    Verify manifest.json SHA256 #{action.manifest_sha256} in #{action.archive}. Never reconstruct evidence.
    #{instructions}
    Only after every required real-environment path passes and the accepted archive passes --require-pass, run:
    #{worker.cli_path || "symphony-t3"} --workflow "#{worker.workflow_path || workflow_path}" issue status "#{action.issue_ref}" --from Test --to QA --from-event "#{action.event_id}" --regression-archive "#{reviewed_path}"
    Read back issues get for this Issue and require the new Test -> QA event. No blind retries on unknown outcomes.
    If stale, incomplete or blocked, stop and report. Do not change the event, rerun development, close or set Done.
    """

    args = %{
      "threadId" => action.thread_id,
      "clientRequestId" => action.client_request_id,
      "mode" => "queue",
      "message" => message
    }

    if worker.environment_id, do: Map.put(args, "environmentId", worker.environment_id), else: args
  end

  defp handoff_review(%{review_decision: "pending"}) do
    {"""
     This archive is pending review. Never submit or edit it. Do not claim In Progress.
     Follow the repository review process. Only on actual acceptance create a separate reviewed copy.
     Check its previous manifest digest against the original SHA256 above. Verify the same frozen plan, run,
     deployment, original observations and cleanup. Set reviewed_archive to that copy's absolute path.
     If the review cannot be completed or the evidence has changed, stop in Test.
     """, "$reviewed_archive"}
  end

  defp handoff_review(%{review_decision: "accepted", archive: archive}),
    do: {"Recheck the accepted review and its evidence before handoff.", archive}
end
