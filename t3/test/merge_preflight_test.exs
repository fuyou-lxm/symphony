defmodule SymphonyT3.MergePreflightTest do
  use ExUnit.Case, async: true

  alias SymphonyT3.CLI

  setup do
    dir = Path.join(System.tmp_dir!(), "merge-fixture-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, tmp_dir: dir}
  end

  defp git(dir, args) do
    cleared = for {"GIT_" <> _ = name, _} <- System.get_env(), do: {name, nil}

    {out, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "core.hooksPath=/dev/null",
          "-c",
          "commit.gpgSign=false",
          "-c",
          "user.name=Fixture",
          "-c",
          "user.email=test@example.invalid" | args
        ],
        cd: dir,
        env: cleared,
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  defp commit(dir, file, contents) do
    File.write!(Path.join(dir, file), contents)
    git(dir, ["add", "--", file])
    git(dir, ["commit", "-qm", "fixture"])
    git(dir, ["rev-parse", "HEAD"])
  end

  defp check(dir, source, target), do: CLI.evaluate(["merge", "preflight", dir, source, target])

  test "real three-way conflict returns full identities, paths and no authorization or repository writes", %{
    tmp_dir: dir
  } do
    git(dir, ["init", "-q", "-b", "main"])
    path = "输入 框\ncore.ex"
    base = commit(dir, path, "initial\n")
    git(dir, ["switch", "-qc", "topic"])
    source = commit(dir, path, "topic\n")
    git(dir, ["switch", "-q", "main"])
    clean = commit(dir, "other", "target")
    target = commit(dir, path, "target\n")
    File.write!(Path.join(dir, path), "local unsaved changes")
    before = Path.wildcard(Path.join(dir, ".git/objects/**/*"))
    index = File.read!(Path.join(dir, ".git/index"))

    assert {:ok,
            %{
              status: "conflict",
              source_sha: ^source,
              target_sha: ^target,
              merge_base: ^base,
              conflict_paths: [^path],
              merge_authorized: false
            }} = check(dir, source, target)

    assert {:ok, %{status: "clean", conflict_paths: [], merge_authorized: false}} = check(dir, source, clean)
    assert before == Path.wildcard(Path.join(dir, ".git/objects/**/*"))
    assert index == File.read!(Path.join(dir, ".git/index"))
    assert git(dir, ["rev-parse", "HEAD"]) == target
    assert File.read!(Path.join(dir, path)) == "local unsaved changes"
    refute File.exists?(Path.join(dir, ".git/MERGE_HEAD"))
  end

  test "rejects mutable names, missing objects, blobs and non-repositories", %{tmp_dir: dir} do
    missing = String.duplicate("a", 40)
    assert {:error, :usage, _, _} = check(dir, "HEAD", missing)
    assert {:error, :preflight_error, _, _} = check(dir, missing, missing)
    git(dir, ["init", "-q", "-b", "main"])
    sha = commit(dir, "file", "one")
    assert {:error, :preflight_error, _, _} = check(dir, sha, missing)
    blob = git(dir, ["rev-parse", "HEAD:file"])
    assert {:error, :preflight_error, _, _} = check(dir, blob, sha)
    assert CLI.exit_code(:preflight_error) == 1
  end
end
