defmodule SymphonyT3.CLI do
  @moduledoc """
  Single-line JSON command-line interface for Symphony T3.
  """

  alias SymphonyT3.Config
  alias SymphonyT3.Core
  alias SymphonyT3.GitHubProject
  alias SymphonyT3.MergePreflight
  alias SymphonyT3.Plan
  alias SymphonyT3.QAHandoff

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
  def exit_code(code) when code in [:tracker_error, :readback_mismatch, :internal, :preflight_error], do: 1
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

  defp parse_command(["merge", "preflight", repo, source, target]), do: {:ok, {:preflight, repo, source, target}}

  defp parse_command(["doctor"]), do: {:ok, :doctor}

  defp parse_command(["issues", "list" | flag_args]) do
    with {:ok, list_opts} <- parse_issues_list_flags(flag_args) do
      {:ok, {:issues_list, list_opts}}
    end
  end

  defp parse_command(["issues", "get", ref]), do: {:ok, {:issues_get, ref}}

  defp parse_command(["qa", "inventory"]), do: {:ok, :qa_inventory}
  defp parse_command(["qa", "claim", id | flags]), do: parse_plan_flags(flags, id)
  defp parse_command(["plan" | flags]), do: parse_plan_flags(flags, nil)

  defp parse_command(["prompt", ref | flag_args]) do
    with {:ok, prompt_opts} <- parse_prompt_flags(flag_args) do
      {:ok, {:prompt, ref, prompt_opts}}
    end
  end

  defp parse_command(["issue", "create" | flag_args]) do
    with {:ok, attrs} <- parse_create_flags(flag_args) do
      {:ok, {:issue_create, attrs}}
    end
  end

  defp parse_command(["issue", "enroll", ref | flag_args]) do
    with {:ok, status} <- parse_enroll_flags(flag_args) do
      {:ok, {:issue_enroll, ref, status}}
    end
  end

  defp parse_command(["issue", "status", ref | flag_args]) do
    with {:ok, {from, to, event, archive}} <- parse_status_flags(flag_args) do
      {:ok, {:issue_status, ref, from, to, event, archive}}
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
         "merge preflight <repo> <source-sha> <target-sha>",
         "issues list [--status S1,S2] [--open | --all]",
         "issues get <ref>",
         "plan --threads <path|-> [--qa-inbox <dir>]",
         "qa inventory",
         "qa claim <claim-id> --threads <path|-> --qa-inbox <dir>",
         "prompt <ref> [--attempt N]",
         "issue create --title <title> (--body <text> | --body-file <path|->) --status <state> [--label <name>] [--assignee <login>]",
         "issue enroll <ref> --status <state>",
         "issue status <ref> --from <state> --to <state> [--from-event <id>] [--regression-archive <dir>]"
       ]
     }}
  end

  defp dispatch_command(_workflow_path, {:preflight, repo, source, target}) do
    MergePreflight.check(repo, source, target)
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

  defp execute_command(:qa_inventory, config, _workflow_path), do: QAHandoff.inventory(config)

  defp execute_command({:plan, threads_path, inbox, claim}, config, workflow_path) do
    with {:ok, raw_threads} <- read_threads_json(threads_path),
         {:ok, %{threads: threads, unavailable_workers: unavailable_workers}} <-
           Plan.parse_snapshot(raw_threads, config),
         managed_refs =
           for(
             thread <- threads,
             thread.managed and thread.status != "archived",
             into: MapSet.new(),
             do: thread.issue_ref
           ),
         {:ok, markers} <- QAHandoff.markers(config, inbox),
         {:ok, issues} <-
           GitHubProject.list_issues(config,
             open_only: false,
             managed_refs: managed_refs,
             plan_test_refs: MapSet.new(markers, fn {_, marker} -> marker["issueRef"] end)
           ),
         {:ok, ready} <- QAHandoff.observe(config, issues, inbox, raw_threads, markers) do
      plan = Plan.compute(issues, threads, config, unavailable_workers: unavailable_workers, qa_ready: ready)

      if claim do
        QAHandoff.claim(plan, claim, inbox, config, workflow_path)
      else
        attach_tools(plan, issues, config, workflow_path)
      end
    end
  end

  defp execute_command({:prompt, ref, prompt_opts}, config, _workflow_path) do
    with {:ok, issue} <- GitHubProject.get_issue(config, ref),
         {:ok, prompt} <- render_issue_prompt(issue, prompt_opts) do
      {:ok, %{ref: issue.ref, attempt: Keyword.get(prompt_opts, :attempt), prompt: prompt}}
    end
  end

  defp execute_command({:issue_create, attrs}, config, _workflow_path) do
    with {:ok, body} <- resolve_create_body(attrs.body_source),
         {:ok, created} <- GitHubProject.create_issue(config, Map.put(attrs, :body, body)) do
      {:ok, Map.put(created, :short_title, Plan.format_short_title(created, config))}
    end
  end

  defp execute_command({:issue_enroll, ref, status}, config, _workflow_path) do
    with {:ok, enrolled} <- GitHubProject.enroll_issue(config, ref, status) do
      {:ok, Map.put(enrolled, :short_title, Plan.format_short_title(enrolled, config))}
    end
  end

  defp execute_command({:issue_status, ref, from, to, event, archive}, config, _workflow_path) do
    GitHubProject.set_status(config, ref, from, to, event, archive)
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

  defp attach_tools(plan, issues, config, workflow_path) do
    with {:ok, rendered_prompts} <- render_dispatch_prompts(plan.actions, issues) do
      {:ok, Plan.attach_tool_calls(plan, rendered_prompts, config, workflow_path: workflow_path)}
    end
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

  defp parse_plan_flags(args, claim) do
    with {opts, [], []} <- OptionParser.parse(args, strict: [threads: :keep, qa_inbox: :keep]),
         [path] <- Keyword.get_values(opts, :threads),
         {:ok, path} <- validate_non_empty_flag(path, "--threads"),
         dirs = Keyword.get_values(opts, :qa_inbox),
         true <- length(dirs) == 1 or (dirs == [] and is_nil(claim)) do
      {:ok, {:plan, path, opts[:qa_inbox], claim}}
    else
      _ -> {:error, :usage, "Specify --threads <path|-> once and --qa-inbox <dir> for QA claims", %{}}
    end
  end

  defp read_threads_json(path) do
    case read_input_text(path) do
      {:ok, content} ->
        decode_threads_json(content, path)

      {:error, :eof} ->
        {:error, :invalid_threads, "Threads stdin (-) does not contain valid JSON", %{path: "-"}}

      {:error, reason} ->
        source = if path == "-", do: "stdin (-)", else: "file #{path}"
        {:error, :invalid_threads, "Unable to read threads from #{source}: #{inspect(reason)}", %{path: path}}
    end
  end

  defp read_input_text("-") do
    case IO.read(:stdio, :eof) do
      content when is_binary(content) -> {:ok, content}
      :eof -> {:error, :eof}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_input_text(path), do: File.read(path)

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

  defp parse_create_flags(args) do
    strict = [title: :keep, body: :keep, body_file: :keep, status: :keep, label: :keep, assignee: :keep]

    case OptionParser.parse(args, strict: strict) do
      {opts, [], []} ->
        build_create_attrs(opts)

      _ ->
        {:error, :usage,
         "Usage: issue create --title <title> (--body <text> | --body-file <path|->) --status <state> [--label <name>] [--assignee <login>]",
         %{}}
    end
  end

  defp build_create_attrs(opts) do
    with {:ok, title} <- extract_single_required_flag(Keyword.get_values(opts, :title), "--title"),
         {:ok, body_source} <-
           extract_body_source(Keyword.get_values(opts, :body), Keyword.get_values(opts, :body_file)),
         {:ok, status} <- extract_single_required_flag(Keyword.get_values(opts, :status), "--status"),
         {:ok, labels} <- parse_unique_values(Keyword.get_values(opts, :label), "--label", false),
         {:ok, assignees} <- parse_unique_values(Keyword.get_values(opts, :assignee), "--assignee", true) do
      {:ok, %{title: title, body_source: body_source, status: status, labels: labels, assignees: assignees}}
    end
  end

  defp extract_single_required_flag([raw], flag_name), do: validate_non_empty_flag(raw, flag_name)

  defp extract_single_required_flag([], flag_name) do
    {:error, :usage, "#{flag_name} is required", %{flag: flag_name}}
  end

  defp extract_single_required_flag(_, flag_name) do
    {:error, :usage, "#{flag_name} may only be specified once", %{flag: flag_name}}
  end

  defp extract_body_source([raw_body], []) do
    with {:ok, body} <- validate_non_empty_flag(raw_body, "--body") do
      {:ok, {:inline, body}}
    end
  end

  defp extract_body_source([], [raw_path]) do
    with {:ok, path} <- validate_non_empty_flag(raw_path, "--body-file") do
      {:ok, {:file, path}}
    end
  end

  defp extract_body_source(_, _) do
    {:error, :usage, "Specify exactly one of --body or --body-file", %{}}
  end

  defp parse_unique_values(raw_values, flag_name, disallow_whitespace?) do
    raw_values
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc} ->
      case validate_list_item(raw, flag_name, disallow_whitespace?) do
        {:ok, cleaned} -> {:cont, {:ok, [cleaned | acc]}}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
    |> finalize_unique_values()
  end

  defp finalize_unique_values({:ok, values}), do: {:ok, values |> Enum.reverse() |> Enum.uniq_by(&String.downcase/1)}
  defp finalize_unique_values(error), do: error

  defp validate_list_item(raw, flag_name, disallow_whitespace?) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        {:error, :usage, "#{flag_name} requires a non-empty value", %{flag: flag_name}}

      disallow_whitespace? and String.match?(trimmed, ~r/\s/u) ->
        {:error, :usage, "#{flag_name} cannot contain whitespace", %{flag: flag_name, value: trimmed}}

      true ->
        {:ok, trimmed}
    end
  end

  defp resolve_create_body({:inline, body}), do: {:ok, body}

  defp resolve_create_body({:file, path}) do
    case read_input_text(path) do
      {:ok, content} ->
        validate_non_empty_flag(content, "--body-file")

      {:error, :eof} ->
        {:error, :usage, "--body-file (-) requires non-empty input on stdin", %{path: "-"}}

      {:error, reason} ->
        source = if path == "-", do: "stdin (-)", else: "file #{path}"
        {:error, :usage, "Unable to read body from #{source}: #{inspect(reason)}", %{path: path}}
    end
  end

  defp parse_enroll_flags(args) do
    case OptionParser.parse(args, strict: [status: :keep]) do
      {opts, [], []} ->
        extract_single_required_flag(Keyword.get_values(opts, :status), "--status")

      _ ->
        {:error, :usage, "Usage: issue enroll <ref> --status <state>", %{}}
    end
  end

  defp parse_status_flags(args) do
    flags = [from: :keep, to: :keep, from_event: :keep, regression_archive: :keep]

    with {opts, [], []} <- OptionParser.parse(args, strict: flags),
         [raw_from] <- Keyword.get_values(opts, :from),
         [raw_to] <- Keyword.get_values(opts, :to),
         {:ok, from} <- validate_non_empty_flag(raw_from, "--from"),
         {:ok, to} <- validate_non_empty_flag(raw_to, "--to"),
         {:ok, event} <- optional_flag(opts, :from_event),
         {:ok, archive} <- optional_flag(opts, :regression_archive) do
      {:ok, {from, to, event, archive}}
    else
      _ ->
        {:error, :usage,
         "Usage: issue status <ref> --from <state> --to <state> [--from-event <id>] [--regression-archive <dir>]", %{}}
    end
  end

  defp optional_flag(opts, key) do
    case Keyword.get_values(opts, key) do
      [] -> {:ok, nil}
      [value] -> validate_non_empty_flag(value, Atom.to_string(key))
      _ -> :error
    end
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
