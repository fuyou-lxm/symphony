defmodule SymphonyT3.Regression do
  @moduledoc """
  Checks the verifier's evidence for a single Test cycle before handing off to QA.
  The verifier owns runtime observations. The CLI checks their binding and integrity.
  """

  @spec verify(Path.t() | nil, map()) :: :ok | {:error, :transition_not_allowed, String.t(), map()}
  def verify(root, issue) do
    with {:ok, _identity} <- check(root, issue, false), do: :ok
  end

  @spec evidence(Path.t() | nil, map()) ::
          {:ok, map()} | {:error, :transition_not_allowed, String.t(), map()}
  def evidence(root, issue), do: check(root, issue, true)

  defp check(root, %{ref: ref, status_transition: event}, for_wake?) do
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
         true <- not for_wake? or reviewed?(manifest["review"], files),
         true <- passed?(plan["cases"], manifest["results"], Map.drop(files, [plan_path, "runtime.json"])) do
      {:ok, %{"runId" => run, "mergedSha" => sha, "instanceId" => instance, "manifestSha256" => sha256(manifest_bytes)}}
    else
      _ ->
        {:error, :transition_not_allowed,
         "Test -> QA requires --regression-archive with passing real-environment business evidence for this Test cycle",
         %{ref: ref}}
    end
  end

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
