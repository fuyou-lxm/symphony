defmodule SymphonyT3.Regression do
  @moduledoc """
  Checks the verifier's evidence for a single Test cycle before handing off to QA.
  The verifier owns runtime observations. The CLI checks their binding and integrity.
  """

  @spec verify(Path.t() | nil, map()) :: :ok | {:error, :transition_not_allowed, String.t(), map()}
  def verify(root, issue) do
    if SymphonyT3.ManualQA.present?(root) do
      SymphonyT3.ManualQA.verify(root, issue, System.user_home!())
    else
      with {:ok, _identity, _review} <- check(root, issue, :handoff), do: :ok
    end
  end

  @spec wake_evidence(Path.t(), map(), map()) ::
          {:ok, map(), String.t()} | {:error, :transition_not_allowed, String.t(), map()}
  def wake_evidence(root, issue, marker), do: check(root, issue, {:wake, marker})

  defp check(root, %{ref: ref, status_transition: event} = issue, purpose) do
    with true <- is_binary(root) and Path.type(root) == :absolute,
         {:ok, manifest_bytes} <- read_file(root, "manifest.json"),
         {:ok, %{"schemaVersion" => 1, "id" => run, "candidate" => candidate} = manifest} <-
           Jason.decode(manifest_bytes),
         %{"commit" => sha, "dirty" => false} <- candidate,
         true <- is_binary(sha) and Regex.match?(~r/\A[0-9a-f]{40}\z/, sha),
         %{"artifact" => plan_path, "sha256" => digest} <- manifest["plan"],
         {:ok, files} <- artifacts(root, manifest["artifacts"], plan_path),
         bytes when is_binary(bytes) <- files[plan_path],
         true <- sha256(bytes) == digest,
         {:ok, %{"schemaVersion" => 1} = plan} <- Jason.decode(bytes),
         %{"issueRef" => ^ref, "testEventId" => id, "mergedSha" => ^sha, "instanceId" => instance} <- plan,
         true <- id == event.id and text?(instance) and text?(run),
         true <- runtime_matches?(files, instance, sha, run, event),
         true <- same_project?(plan, issue),
         true <- allowed_review?(purpose, manifest, plan, files),
         true <- passed?(plan["cases"], manifest["results"], Map.drop(files, [plan_path, "runtime.json"])) do
      identity = %{
        "runId" => run,
        "mergedSha" => sha,
        "instanceId" => instance,
        "manifestSha256" => sha256(manifest_bytes)
      }

      {:ok, identity, manifest["review"]["decision"]}
    else
      _ ->
        {:error, :transition_not_allowed,
         "Test -> QA requires --regression-archive with an accepted review of passing real-environment business evidence for this Test cycle",
         %{ref: ref}}
    end
  end

  defp same_project?(plan, issue) do
    plan["projectId"] in [nil, issue.project_id] and
      Map.get(plan, "projectItemId", issue.project_item_id) == issue.project_item_id
  end

  defp allowed_review?(:handoff, manifest, plan, files), do: accepted?(manifest, plan, files)

  defp allowed_review?({:wake, marker}, manifest, plan, files) do
    review = manifest["review"]

    with %{"decision" => decision} <- review,
         true <- Map.get(marker, "reviewDecision", decision) == decision,
         true <- Map.get(marker, "outcome", "PASS") == "PASS",
         true <- Map.get(marker, "planSha256", manifest["plan"]["sha256"]) == manifest["plan"]["sha256"],
         true <- Map.get(plan, "leadThreadId", marker["threadId"]) == marker["threadId"] do
      accepted?(manifest, plan, files) or pending_review?(review, plan)
    else
      _ -> false
    end
  end

  # The collector cannot approve its own work. The original Lead needs
  # the pending archive to create a separately reviewed copy.
  defp pending_review?(%{"decision" => "pending", "reviewer" => nil, "artifacts" => []}, plan),
    do: text?(plan["leadThreadId"]) and text?(plan["projectItemId"])

  defp pending_review?(_, _), do: false

  defp accepted?(manifest, plan, files) do
    reviewed?(manifest["review"], files) and review_copy?(manifest, plan)
  end

  # Lead-bound plans use the immutable KOMP review copy. KOMP and the Lead
  # compare the digest to the original, which may reside on another machine.
  defp review_copy?(manifest, %{"leadThreadId" => thread} = plan) do
    run = manifest["id"]

    case manifest["previous"] do
      %{"id" => ^run, "manifestSha256" => digest} when is_binary(digest) ->
        text?(thread) and text?(plan["projectItemId"]) and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest) and
          "review/lead-review.json" in manifest["review"]["artifacts"]

      _ ->
        false
    end
  end

  defp review_copy?(_, _), do: true

  defp reviewed?(%{"decision" => "accepted", "reviewer" => reviewer, "artifacts" => refs}, files) do
    text?(reviewer) and is_list(refs) and refs != [] and Enum.all?(refs, &(files[&1] == :verified))
  end

  defp reviewed?(_, _), do: false

  defp text?(value), do: is_binary(value) and String.trim(value) != ""

  @spec ready_marker(Path.t()) :: {:ok, term()} | :invalid | {:error, term()}
  def ready_marker(root) do
    with {:ok, bytes} <- read_file(root, "ready.json"), do: Jason.decode(bytes)
  end

  defp read_file(root, name) do
    with true <- text?(name) and Path.type(name) == :relative and not String.contains?(name, <<0>>),
         pieces = Path.split(name),
         true <- Path.join(pieces) == name and not Enum.any?(pieces, &(&1 in [".", ".."])),
         true <- safe_directories?(root, Enum.drop(pieces, -1)),
         path = Path.join(root, name),
         {:ok, %{type: :regular, links: 1, size: size}} when size > 0 <- File.lstat(path) do
      File.read(path)
    else
      _ -> :invalid
    end
  end

  defp safe_directories?(root, pieces) do
    [root | Enum.scan(pieces, root, &Path.join(&2, &1))]
    |> Enum.all?(&match?({:ok, %{type: :directory}}, File.lstat(&1)))
  end

  defp artifacts(root, entries, plan_path) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, files} ->
      with %{"path" => path, "sha256" => digest, "bytes" => size} <- entry,
           false <- Map.has_key?(files, path) or path == "manifest.json",
           {:ok, bytes} <- read_file(root, path),
           true <- byte_size(bytes) === size and sha256(bytes) == digest do
        {:cont, {:ok, Map.put(files, path, evidence(path, plan_path, bytes))}}
      else
        _ -> {:halt, :invalid}
      end
    end)
  end

  defp artifacts(_, _, _), do: :invalid

  defp evidence(path, plan_path, bytes) when path in [plan_path, "runtime.json"], do: bytes
  defp evidence(_, _, _), do: :verified

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp runtime_matches?(files, instance, sha, run, %{id: event_id, created_at: entered_at}) do
    with bytes when is_binary(bytes) <- files["runtime.json"],
         {:ok,
          %{
            "environment" => "real",
            "testEventId" => ^event_id,
            "outcome" => "PASS",
            "instanceId" => ^instance,
            "deployedSha" => ^sha,
            "runId" => ^run,
            "startedAt" => start,
            "finishedAt" => finish
          }} <- Jason.decode(bytes),
         {:ok, entered, _} <- DateTime.from_iso8601(entered_at),
         {:ok, started, _} <- DateTime.from_iso8601(to_timestamp(start)),
         {:ok, finished, _} <- DateTime.from_iso8601(to_timestamp(finish)) do
      DateTime.compare(started, entered) != :lt and DateTime.compare(finished, started) != :lt and
        DateTime.compare(finished, DateTime.utc_now()) != :gt
    else
      _ -> false
    end
  end

  defp to_timestamp(value) when is_binary(value), do: value
  defp to_timestamp(_), do: ""

  defp passed?(cases, results, files) when is_list(cases) and is_list(results) do
    with true <- Enum.all?(cases, &valid_case?/1) and Enum.all?(results, &is_map/1),
         true <- Enum.any?(cases, &(&1["required"] and &1["level"] in ["business", "browser"])),
         by_id = Map.new(results, &{&1["id"], &1}),
         true <- length(cases) == length(results) and length(results) == map_size(by_id),
         true <- length(Enum.uniq_by(cases, & &1["id"])) == length(cases) do
      Enum.all?(cases, &covered?(&1, by_id[&1["id"]], files))
    end
  end

  defp passed?(_, _, _), do: false

  defp valid_case?(%{"id" => id, "required" => required, "level" => level}),
    do: text?(id) and is_boolean(required) and text?(level)

  defp valid_case?(_), do: false

  defp covered?(%{"level" => level, "required" => false}, %{"level" => level}, _), do: true

  defp covered?(%{"level" => level}, %{"level" => level, "status" => "passed", "artifacts" => paths}, files) do
    is_list(paths) and paths != [] and Enum.all?(paths, &Map.has_key?(files, &1))
  end

  defp covered?(_, _, _), do: false
end
