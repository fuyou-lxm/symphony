defmodule SymphonyT3.ManualQATest do
  use ExUnit.Case, async: true

  alias SymphonyT3.{ManualQA, Regression}

  @moduletag :tmp_dir
  @core "poweragent.auth.distinct-roles"
  @deferred "poweragent.chat.quick-answer"
  @event "PVTISC_fixture"
  @commit String.duplicate("a", 40)
  @time "2026-01-01T01:00:00Z"
  @issue %{
    ref: "org/repo#77",
    project_item_id: "item",
    project_id: "project",
    state: "Test",
    issue_state: "OPEN",
    status_updated_at: @time,
    status_transition: %{id: @event, status: "Test", previous_status: "Merging", created_at: @time}
  }
  @identity %{
    "issueRef" => @issue.ref,
    "projectId" => "project",
    "projectItemId" => "item",
    "testEventId" => @event,
    "statusUpdatedAt" => @time,
    "testEventCreatedAt" => @time,
    "leadThreadId" => "lead",
    "mergedSha" => @commit,
    "deploySha" => @commit,
    "instanceId" => "instance"
  }

  setup %{tmp_dir: home} do
    on_exit(fn -> File.rm_rf!(home) end)
    root = Path.join(home, "review")
    dir = Path.join(home, ".config/symphony-t3/manual-qa")

    for path <- [dir, root] do
      File.mkdir_p!(path)
      File.chmod!(path, 0o700)
    end

    pin = Path.join(dir, sha(@event) <> ".sha256")
    plan = Jason.encode!(Map.merge(@identity, %{"schemaVersion" => 2, "versionPolicy" => "exact"}))

    failure = %{
      "runId" => "run",
      "sha" => @commit,
      "planSha256" => sha(plan),
      "resultStatus" => "FAIL",
      "tests" => %{@core => "PASS", @deferred => "FAIL"},
      "assertions" => %{@core => %{"distinct-roles" => true}},
      "sourceSha256" => %{"result.json" => sha("result"), "evidence.json" => sha("evidence")}
    }

    files =
      Map.merge(
        Map.new(
          ~w(runtime-before.json runtime-after.json recovery-receipt.json noobjects.json deferral.json review.json),
          &{&1, "{}"}
        ),
        %{
          "primary.json" => plan <> "\n",
          "issue-plan.json" => plan,
          "result.json" => "result",
          "evidence.json" => "evidence",
          "staging-failure.json" => Jason.encode!(failure)
        }
      )

    Enum.each(files, fn {k, v} -> write(Path.join(root, k), v) end)

    record =
      Map.merge(@identity, %{
        "schemaVersion" => 1,
        "kind" => "manual-qa",
        "runId" => "run",
        "planSha256" => sha(plan),
        "primaryPlanSha256" => sha(files["primary.json"]),
        "decision" => "accepted",
        "reviewer" => "verifier",
        "cases" => [
          %{"id" => @core, "required" => true, "status" => "PASS"},
          %{"id" => @deferred, "required" => false, "status" => "FAIL"}
        ],
        "artifacts" => Map.new(files, fn {k, v} -> {k, sha(v)} end)
      })

    ctx = %{root: root, home: home, pin: pin, record: record}
    register(ctx, record)
    ctx
  end

  test "a registered manual decision never becomes a wake or a self-authorizing archive", c do
    assert :ok == verify(c)
    assert ManualQA.present?(c.root)
    refute ManualQA.present?(nil)
    assert {:error, :transition_not_allowed, _, _} = Regression.wake_evidence(c.root, @issue, %{})
    assert {:error, :transition_not_allowed, _, _} = Regression.verify(c.root, @issue)
    File.rename!(c.pin, Path.join(c.root, "pin"))
    assert denied?(c)
  end

  test "current board cycle must still match", c do
    for issue <- [
          %{@issue | ref: "org/repo#78"},
          %{@issue | project_id: "other"},
          %{@issue | project_item_id: "other"},
          %{@issue | status_updated_at: "changed"},
          %{@issue | issue_state: "CLOSED"},
          put_in(@issue, [:status_transition, :previous_status], "In Review"),
          put_in(@issue, [:status_transition, :id], "later"),
          put_in(@issue, [:status_transition, :created_at], "later")
        ] do
      assert {:error, :transition_not_allowed, _, _} = ManualQA.verify(c.root, issue, c.home)
    end
  end

  test "rejects inconsistent scope, changed identity or incomplete evidence even with a matching pin", c do
    [core, defer] = c.record["cases"]

    for {k, v} <- [
          {"unapproved", true},
          {"reviewer", "lead"},
          {"decision", "pending"},
          {"leadThreadId", "other"},
          {"planSha256", "other"},
          {"primaryPlanSha256", "other"},
          {"deploySha", String.duplicate("b", 40)},
          {"runId", "wrong"},
          {"cases", [%{core | "required" => false}, defer]},
          {"cases", [core, %{defer | "status" => "PASS"}]},
          {"artifacts", nil},
          {"artifacts", Map.delete(c.record["artifacts"], "noobjects.json")},
          {"artifacts", Map.put(c.record["artifacts"], "../outside", sha("data"))}
        ] do
      register(c, Map.put(c.record, k, v))
      assert denied?(c), k
    end
  end

  test "rejects linked or public files and replacement bytes", c do
    File.chmod!(c.pin, 0o644)
    assert denied?(c)
    File.chmod!(c.pin, 0o600)
    path = Path.join(c.root, "review.json")
    File.ln!(path, path <> ".link")
    assert denied?(c)
    File.rm!(path)
    File.ln_s!(path <> ".link", path)
    assert denied?(c)
    File.rm!(path)
    write(path, "changed")
    assert denied?(c)
    write(path, "{}")
    assert :ok == verify(c)
    File.write!(Path.join(c.root, "manual-qa.json"), " ", [:append])
    assert denied?(c)
  end

  test "rejects nesting, directory aliases and symlinks in parents", c do
    alias_path = Path.join(c.home, "alias")
    File.ln_s!(c.home, alias_path)
    assert denied?(%{c | root: Path.join(alias_path, "review")})
    nested = Path.join(Path.dirname(c.pin), "nested")
    File.rename!(c.root, nested)
    assert denied?(%{c | root: nested})
    File.rename!(nested, c.root)
    File.chmod!(c.root, 0o755)
    assert denied?(c)
  end

  test "a changed core result cannot be accepted by resealing the attachment list", c do
    path = Path.join(c.root, "staging-failure.json")

    bytes =
      File.read!(path) |> Jason.decode!() |> put_in(["assertions", @core, "distinct-roles"], false) |> Jason.encode!()

    write(path, bytes)
    register(c, put_in(c.record, ["artifacts", "staging-failure.json"], sha(bytes)))
    assert denied?(c)
  end

  defp write(path, bytes) do
    File.write!(path, bytes)
    File.chmod!(path, 0o600)
  end

  defp register(c, r) do
    bytes = Jason.encode!(r)
    write(Path.join(c.root, "manual-qa.json"), bytes)
    write(c.pin, sha(bytes) <> "\n")
  end

  defp sha(b), do: :crypto.hash(:sha256, b) |> Base.encode16(case: :lower)
  defp verify(c), do: ManualQA.verify(c.root, @issue, c.home)
  defp denied?(c), do: match?({:error, :transition_not_allowed, _, _}, verify(c))
end
