defmodule SymphonyT3.CLI do
  @moduledoc """
  Single-line JSON command-line interface for Symphony T3.
  """

  alias SymphonyT3.Config
  alias SymphonyT3.Core
  alias SymphonyT3.GitHubProject
  alias SymphonyT3.Plan

  @default_workflow "WORKFLOW.md"

  @type evaluation :: {:ok, term()} | {:error, atom(), String.t(), map()}

  @spec main([String.t()]) :: no_return()
  def main(args) when is_list(args) do
    {payload, status} =
      case evaluate(args) do
        {:ok, data} ->
          {%{ok: true, data: data}, 0}

        {:error, code, message, details} ->
          {%{ok: false, error: %{code: code, message: message, details: details}}, exit_code(code)}
      end

    IO.puts(Jason.encode!(payload))
    exit({:shutdown, status})
  end

  @spec evaluate([String.t()]) :: evaluation()
  def evaluate(args) when is_list(args) do
    configure_logger()

    with {:ok, {workflow_path, rest}} <- split_workflow_arg(args, nil, []),
         {:ok, command} <- parse_command(rest) do
      dispatch_command(workflow_path || @default_workflow, command)
    end
  rescue
    error -> {:error, :internal, Exception.message(error), %{}}
  end

  @spec exit_code(atom()) :: pos_integer()
  def exit_code(code) when code in [:tracker_error, :readback_mismatch, :internal], do: 1
  def exit_code(code) when code in [:usage, :invalid_config, :invalid_threads], do: 2
  def exit_code(:state_conflict), do: 3
  def exit_code(:not_found), do: 4
  def exit_code(code) when code in [:transition_not_allowed, :issue_closed], do: 5
  def exit_code(:ambiguous_binding), do: 6

  defp configure_logger do
    case :logger.get_handler_config(:default) do
      {:ok, %{config: %{type: :standard_error}}} ->
        :ok

      {:ok, handler} ->
        :ok = :logger.remove_handler(:default)
        cleaned = Map.drop(handler, [:id, :module])
        config = put_in(cleaned, [:config, :type], :standard_error)
        :ok = :logger.add_handler(:default, :logger_std_h, config)

      {:error, _} ->
        :ok
    end
  end

  defp split_workflow_arg([], workflow_path, acc), do: {:ok, {workflow_path, Enum.reverse(acc)}}

  defp split_workflow_arg(["--workflow" | _rest], existing, _acc) when is_binary(existing) do
    {:error, :usage, "--workflow may only be specified once", %{}}
  end

  defp split_workflow_arg(["--workflow=" <> _path | _rest], existing, _acc) when is_binary(existing) do
    {:error, :usage, "--workflow may only be specified once", %{}}
  end

  defp split_workflow_arg(["--workflow=" <> path | rest], nil, acc) do
    validate_workflow_path(path, rest, acc)
  end

  defp split_workflow_arg(["--workflow", path | rest], nil, acc) do
    if String.starts_with?(path, "-") do
      {:error, :usage, "--workflow requires a file path", %{}}
    else
      validate_workflow_path(path, rest, acc)
    end
  end

  defp split_workflow_arg(["--workflow"], nil, _acc) do
    {:error, :usage, "--workflow requires a file path", %{}}
  end

  defp split_workflow_arg([arg | rest], workflow_path, acc) do
    split_workflow_arg(rest, workflow_path, [arg | acc])
  end

  defp validate_workflow_path(path, rest, acc) do
    trimmed = String.trim(path)

    if trimmed == "" do
      {:error, :usage, "--workflow requires a non-empty file path", %{}}
    else
      split_workflow_arg(rest, trimmed, acc)
    end
  end

  defp parse_command([flag]) when flag in ["--help", "-h"], do: {:ok, :help}

  defp parse_command([]) do
    {:error, :usage, "Missing command; run symphony-t3 --help for usage", %{}}
  end

  defp parse_command(["doctor"]), do: {:ok, :doctor}

  defp parse_command(["issues", "list" | flag_args]) do
    with {:ok, list_opts} <- parse_issues_list_flags(flag_args) do
      {:ok, {:issues_list, list_opts}}
    end
  end

  defp parse_command(["issues", "get", ref]), do: {:ok, {:issues_get, ref}}

  defp parse_command(["plan" | flag_args]) do
    with {:ok, threads_path} <- parse_plan_flags(flag_args) do
      {:ok, {:plan, threads_path}}
    end
  end

  defp parse_command(["prompt", ref | flag_args]) do
    with {:ok, prompt_opts} <- parse_prompt_flags(flag_args) do
      {:ok, {:prompt, ref, prompt_opts}}
    end
  end

  defp parse_command(["issue", "status", ref | flag_args]) do
    with {:ok, {from, to}} <- parse_status_flags(flag_args) do
      {:ok, {:issue_status, ref, from, to}}
    end
  end

  defp parse_command(args) do
    {:error, :usage, "Invalid command or arguments: #{Enum.join(args, " ")}", %{}}
  end

  defp dispatch_command(_workflow_path, :help) do
    {:ok,
     %{
       name: "symphony-t3",
       default_workflow: @default_workflow,
       commands: [
         "doctor",
         "issues list [--status S1,S2] [--open | --all]",
         "issues get <ref>",
         "plan --threads <path|->",
         "prompt <ref> [--attempt N]",
         "issue status <ref> --from <state> --to <state>"
       ]
     }}
  end

  defp dispatch_command(workflow_path, command) do
    with {:ok, config} <- load_config(workflow_path) do
      execute_command(command, config, Path.expand(workflow_path))
    end
  end

  defp load_config(workflow_path) do
    case Core.load_workflow(workflow_path) do
      {:ok, %{config: front_matter}} ->
        Config.from_workflow(front_matter)

      {:error, {:missing_workflow_file, path, reason}} ->
        {:error, :invalid_config, "Unable to read workflow file #{path}: #{inspect(reason)}", %{path: path}}

      {:error, reason} ->
        {:error, :invalid_config, "Invalid workflow file #{workflow_path}: #{inspect(reason)}", %{path: workflow_path}}
    end
  end

  defp execute_command(:doctor, config, _workflow_path), do: GitHubProject.doctor(config)

  defp execute_command({:issues_list, list_opts}, config, _workflow_path) do
    GitHubProject.list_issues(config, list_opts)
  end

  defp execute_command({:issues_get, ref}, config, _workflow_path), do: GitHubProject.get_issue(config, ref)

  defp execute_command({:plan, threads_path}, config, workflow_path) do
    with {:ok, raw_threads} <- read_threads_json(threads_path),
         {:ok, threads} <- Plan.parse_threads(raw_threads, config),
         {:ok, issues} <- GitHubProject.list_issues(config, open_only: false),
         plan = Plan.compute(issues, threads, config),
         {:ok, rendered_prompts} <- render_dispatch_prompts(plan.actions, issues) do
      {:ok, Plan.attach_tool_calls(plan, rendered_prompts, config, workflow_path: workflow_path)}
    end
  end

  defp execute_command({:prompt, ref, prompt_opts}, config, _workflow_path) do
    with {:ok, issue} <- GitHubProject.get_issue(config, ref),
         {:ok, prompt} <- render_issue_prompt(issue, prompt_opts) do
      {:ok, %{ref: issue.ref, attempt: Keyword.get(prompt_opts, :attempt), prompt: prompt}}
    end
  end

  defp execute_command({:issue_status, ref, from, to}, config, _workflow_path) do
    GitHubProject.set_status(config, ref, from, to)
  end

  defp render_dispatch_prompts(actions, issues) do
    issues_by_ref = Map.new(issues, &{&1.ref, &1})

    actions
    |> Enum.filter(&(&1.action == "dispatch"))
    |> Enum.reduce_while({:ok, %{}}, fn action, {:ok, acc} ->
      issue = Map.fetch!(issues_by_ref, action.issue_ref)

      case render_issue_prompt(issue, []) do
        {:ok, prompt} -> {:cont, {:ok, Map.put(acc, action.issue_ref, prompt)}}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
  end

  defp parse_issues_list_flags(args) do
    case OptionParser.parse(args, strict: [status: :keep, open: :boolean, all: :boolean]) do
      {opts, [], []} ->
        build_issues_list_opts(opts)

      _ ->
        {:error, :usage, "Usage: issues list [--status S1,S2] [--open | --all]", %{}}
    end
  end

  defp build_issues_list_opts(opts) do
    has_open? = Keyword.get(opts, :open, false)
    has_all? = Keyword.get(opts, :all, false)
    explicit_false? = Keyword.get(opts, :open) == false or Keyword.get(opts, :all) == false

    if (has_open? and has_all?) or explicit_false? do
      {:error, :usage, "Cannot combine --open and --all or negate boolean flags", %{}}
    else
      open_only = not has_all?

      with {:ok, statuses} <- parse_status_csv_values(Keyword.get_values(opts, :status)) do
        {:ok, [open_only: open_only, statuses: statuses]}
      end
    end
  end

  defp parse_status_csv_values([]), do: {:ok, nil}

  defp parse_status_csv_values(raw_values) do
    segments =
      raw_values
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.map(&String.trim/1)

    if segments != [] and Enum.all?(segments, &(&1 != "")) do
      {:ok, segments}
    else
      {:error, :usage, "--status requires one or more non-empty comma-separated status names", %{}}
    end
  end

  defp parse_plan_flags(args) do
    case OptionParser.parse(args, strict: [threads: :keep]) do
      {opts, [], []} ->
        case Keyword.get_values(opts, :threads) do
          [path] -> validate_non_empty_flag(path, "--threads")
          _ -> {:error, :usage, "Usage: plan --threads <path|->", %{}}
        end

      _ ->
        {:error, :usage, "Usage: plan --threads <path|->", %{}}
    end
  end

  defp read_threads_json("-") do
    case IO.read(:stdio, :eof) do
      content when is_binary(content) ->
        decode_threads_json(content, "-")

      :eof ->
        {:error, :invalid_threads, "Threads stdin (-) does not contain valid JSON", %{path: "-"}}

      {:error, reason} ->
        {:error, :invalid_threads, "Unable to read threads from stdin (-): #{inspect(reason)}", %{path: "-"}}
    end
  end

  defp read_threads_json(path) do
    case File.read(path) do
      {:ok, content} ->
        decode_threads_json(content, path)

      {:error, reason} ->
        {:error, :invalid_threads, "Unable to read threads file #{path}: #{inspect(reason)}", %{path: path}}
    end
  end

  defp decode_threads_json(content, path) do
    case Jason.decode(content) do
      {:ok, decoded} ->
        {:ok, decoded}

      {:error, _} ->
        source = if path == "-", do: "stdin (-)", else: "file #{path}"
        {:error, :invalid_threads, "Threads #{source} does not contain valid JSON", %{path: path}}
    end
  end

  defp parse_prompt_flags(args) do
    case OptionParser.parse(args, strict: [attempt: :keep]) do
      {opts, [], []} ->
        case Keyword.get_values(opts, :attempt) do
          [] -> {:ok, []}
          [raw_attempt] -> parse_positive_attempt(raw_attempt)
          _ -> {:error, :usage, "Usage: prompt <ref> [--attempt N]", %{}}
        end

      _ ->
        {:error, :usage, "Usage: prompt <ref> [--attempt N]", %{}}
    end
  end

  defp parse_positive_attempt(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {attempt, ""} when attempt > 0 ->
        {:ok, [attempt: attempt]}

      _ ->
        {:error, :usage, "--attempt must be a positive integer", %{attempt: raw}}
    end
  end

  defp render_issue_prompt(issue, prompt_opts) do
    case Core.render_prompt(issue, prompt_opts) do
      {:ok, prompt} ->
        {:ok, prompt}

      {:error, :empty_prompt_template} ->
        {:error, :invalid_config, "Workflow prompt template must not be empty", %{}}

      {:error, {:prompt_render_error, message}} ->
        {:error, :invalid_config, "Failed to render workflow prompt: #{message}", %{}}

      {:error, reason} ->
        {:error, :invalid_config, "Workflow prompt unavailable: #{inspect(reason)}", %{}}
    end
  end

  defp parse_status_flags(args) do
    case OptionParser.parse(args, strict: [from: :keep, to: :keep]) do
      {opts, [], []} ->
        extract_from_and_to(Keyword.get_values(opts, :from), Keyword.get_values(opts, :to))

      _ ->
        {:error, :usage, "Usage: issue status <ref> --from <state> --to <state>", %{}}
    end
  end

  defp extract_from_and_to([raw_from], [raw_to]) do
    with {:ok, from} <- validate_non_empty_flag(raw_from, "--from"),
         {:ok, to} <- validate_non_empty_flag(raw_to, "--to") do
      {:ok, {from, to}}
    end
  end

  defp extract_from_and_to(_, _) do
    {:error, :usage, "Usage: issue status <ref> --from <state> --to <state>", %{}}
  end

  defp validate_non_empty_flag(value, flag_name) do
    trimmed = String.trim(value)

    if trimmed != "" do
      {:ok, trimmed}
    else
      {:error, :usage, "#{flag_name} requires a non-empty value", %{}}
    end
  end
end
