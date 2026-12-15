defmodule SymphonyT3.MergePreflight do
  @moduledoc """
  Simulates a Git merge using pinned commits. The caller's object database
  is an alternate for a temporary bare repository. No checkout or fetch.
  """

  @sha ~r/\A[0-9a-f]{40}\z/

  @spec check(Path.t(), String.t(), String.t()) :: {:ok, map()} | {:error, atom(), String.t(), map()}
  def check(repo, source, target) do
    if source =~ @sha and target =~ @sha do
      dir = Path.join(System.tmp_dir!(), "symphony-merge-" <> Base.url_encode64(:crypto.strong_rand_bytes(16)))
      File.mkdir!(dir)

      try do
        inspect_commits(Path.expand(repo), dir, source, target)
      after
        File.rm_rf!(dir)
      end
    else
      {:error, :usage, "Preflight requires two full lowercase commit SHAs", %{}}
    end
  end

  defp inspect_commits(repo, dir, source, target) do
    with true <- File.exists?(Path.join(repo, ".git")),
         {path, 0} <- git(repo, ["rev-parse", "--path-format=absolute", "--git-path", "objects"]),
         {_, 0} <- git(dir, ["init", "--bare", "--quiet", "--template="]) do
      # Git reads one literal path per line. Never inherit a local merge driver.
      objects = String.trim_trailing(path, "\n")
      merge_in_scratch(dir, objects, source, target)
    else
      _ -> unavailable()
    end
  end

  defp merge_in_scratch(dir, objects, source, target) do
    with true <- Path.type(objects) == :absolute and not String.contains?(objects, "\n"),
         :ok <- File.write(Path.join(dir, "objects/info/alternates"), objects <> "\n"),
         {"commit\n", 0} <- git(dir, ["cat-file", "-t", source]),
         {"commit\n", 0} <- git(dir, ["cat-file", "-t", target]),
         {bases, 0} <- git(dir, ["merge-base", "--all", source, target]),
         base = String.trim(bases),
         true <- base =~ @sha,
         {out, code} when code in [0, 1] <-
           git(dir, ["merge-tree", "--write-tree", "--name-only", "-z", source, target]),
         [tree | rest] <- :binary.split(out, <<0>>, [:global]),
         true <- tree =~ @sha,
         paths = Enum.take_while(rest, &(&1 != "")),
         true <- Enum.all?(paths, &String.valid?/1) do
      {:ok,
       %{
         source_sha: source,
         target_sha: target,
         merge_base: base,
         merge_authorized: false,
         status: if(code == 0, do: "clean", else: "conflict"),
         conflict_paths: paths
       }}
    else
      _ -> unavailable()
    end
  end

  defp unavailable do
    {:error, :preflight_error, "Cannot verify both commits, a single merge base and a three-way merge", %{}}
  end

  defp git(dir, args) do
    cleared = for {"GIT_" <> _ = name, _} <- System.get_env(), do: {name, nil}
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_ATTR_NOSYSTEM", "1"}]
    System.cmd("git", ["-C", dir | args], env: cleared ++ env, stderr_to_stdout: true)
  end
end
