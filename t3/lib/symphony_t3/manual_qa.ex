defmodule SymphonyT3.ManualQA do
  @moduledoc false

  # KOMP verifies raw observations and recovery. Only an independently registered,
  # exact copy of that decision can be used by the explicit status command.
  @record "manual-qa.json"
  @identity ~w(issueRef projectId projectItemId testEventId testEventCreatedAt statusUpdatedAt leadThreadId mergedSha deploySha instanceId)
  @fields ~w(schemaVersion kind runId planSha256 primaryPlanSha256 reviewer decision cases artifacts) ++ @identity
  @required ~w(primary.json issue-plan.json staging-failure.json runtime-before.json runtime-after.json result.json evidence.json recovery-receipt.json noobjects.json deferral.json review.json)
  @core "poweragent.auth.distinct-roles"
  @deferred "poweragent.chat.quick-answer"
  @cases [
    %{"id" => @core, "required" => true, "status" => "PASS"},
    %{"id" => @deferred, "required" => false, "status" => "FAIL"}
  ]

  @spec present?(term()) :: boolean()
  def present?(root) do
    is_binary(root) and Path.type(root) == :absolute and
      File.lstat(Path.join(root, @record)) != {:error, :enoent}
  end

  @spec verify(Path.t(), map(), Path.t()) :: :ok | {:error, :transition_not_allowed, String.t(), map()}
  def verify(root, issue, home) do
    pins = Path.join(home, ".config/symphony-t3/manual-qa")

    with %{state: "Test", issue_state: "OPEN", status_transition: %{id: id, previous_status: "Merging", status: "Test"}} <-
           issue,
         true <- text?(id) and Path.type(root) == :absolute and Path.expand(root) == root,
         {:ok, %{uid: uid}} <- File.lstat(home),
         true <- separate_dirs?(root, pins, uid),
         {:ok, pin} <- read(pins, sha(id) <> ".sha256", uid),
         {:ok, bytes} <- read(root, @record, uid),
         true <- pin == sha(bytes) <> "\n",
         {:ok, record} <- Jason.decode(bytes),
         true <- decision?(record, issue),
         {:ok, files} <- artifacts(root, record["artifacts"], uid),
         true <- bound?(record, files) do
      :ok
    else
      _ ->
        {:error, :transition_not_allowed, "Manual QA requires a registered independent review for this Test cycle",
         %{ref: issue.ref}}
    end
  end

  defp decision?(%{"schemaVersion" => 1, "kind" => "manual-qa", "decision" => "accepted", "cases" => @cases} = r, i) do
    Enum.sort(Map.keys(r)) == Enum.sort(@fields) and
      Enum.all?(["reviewer", "runId" | @identity], &text?(r[&1])) and r["reviewer"] != r["leadThreadId"] and
      r["mergedSha"] == r["deploySha"] and Regex.match?(~r/\A[0-9a-f]{40}\z/, r["mergedSha"]) and
      Map.merge(r, cycle(i)) == r
  end

  defp decision?(_, _), do: false

  defp cycle(i) do
    %{
      "issueRef" => i.ref,
      "projectId" => i.project_id,
      "projectItemId" => i.project_item_id,
      "testEventId" => i.status_transition.id,
      "testEventCreatedAt" => i.status_transition.created_at,
      "statusUpdatedAt" => i.status_updated_at
    }
  end

  defp bound?(r, files) do
    identity = Map.take(r, @identity)
    run = r["runId"]
    plan = r["planSha256"]
    deploy = r["deploySha"]

    with true <- sha(files["primary.json"]) == r["primaryPlanSha256"] and sha(files["issue-plan.json"]) == plan,
         {:ok, %{"schemaVersion" => 2, "versionPolicy" => "exact"} = primary} <- Jason.decode(files["primary.json"]),
         {:ok, %{"schemaVersion" => 2, "versionPolicy" => "exact"} = actual} <- Jason.decode(files["issue-plan.json"]),
         true <- Map.take(primary, @identity) == identity and Map.take(actual, @identity) == identity,
         {:ok,
          %{
            "runId" => ^run,
            "sha" => ^deploy,
            "planSha256" => ^plan,
            "resultStatus" => "FAIL",
            "tests" => %{@core => "PASS", @deferred => "FAIL"},
            "assertions" => %{@core => %{"distinct-roles" => true}},
            "sourceSha256" => refs
          }} <-
           Jason.decode(files["staging-failure.json"]) do
      is_map(refs) and refs["result.json"] == sha(files["result.json"]) and
        refs["evidence.json"] == sha(files["evidence.json"])
    else
      _ -> false
    end
  end

  defp artifacts(root, entries, uid) when is_map(entries) do
    if Enum.all?(@required, &Map.has_key?(entries, &1)) do
      Enum.reduce_while(entries, {:ok, %{}}, &artifact(&1, &2, root, uid))
    end
  end

  defp artifacts(_, _, _), do: :invalid

  defp artifact({name, digest}, {:ok, files}, root, uid) do
    with true <- name != @record and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/, name),
         {:ok, bytes} <- read(root, name, uid),
         true <- sha(bytes) == digest do
      {:cont, {:ok, Map.put(files, name, bytes)}}
    else
      _ -> {:halt, :invalid}
    end
  end

  # Compare directory identities as well as paths. Case-insensitive filesystems
  # can spell the same private directory in more than one way.
  defp separate_dirs?(root, pins, uid) do
    with {:ok, archive} <- private_tree(root, uid),
         {:ok, registry} <- private_tree(pins, uid) do
      hd(archive) not in registry and hd(registry) not in archive
    else
      _ -> false
    end
  end

  defp private_tree(path, uid) do
    pieces = path |> Path.split() |> Enum.scan(&Path.join(&2, &1))

    if match?({:ok, %{mode: 0o40700, uid: ^uid}}, File.lstat(path)) do
      Enum.reduce_while(pieces, {:ok, []}, &directory/2)
    end
  end

  defp directory(part, {:ok, ids}) do
    case File.lstat(part) do
      {:ok, %{type: :directory, major_device: dev, inode: ino}} -> {:cont, {:ok, [{dev, ino} | ids]}}
      _ -> {:halt, :invalid}
    end
  end

  defp read(dir, name, uid) do
    path = Path.join(dir, name)

    case File.lstat(path) do
      {:ok, %{type: :regular, uid: ^uid, links: 1, mode: 0o100600, size: size}} when size > 0 -> File.read(path)
      _ -> :invalid
    end
  end

  defp text?(v), do: is_binary(v) and String.trim(v) != ""
  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
