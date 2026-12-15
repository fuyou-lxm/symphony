defmodule SymphonyT3.Config do
  @moduledoc """
  Parses and validates the `t3` front-matter configuration from `WORKFLOW.md`.
  """

  @default_status_field "Status"
  @default_endpoint "https://api.github.com/graphql"
  @default_max_concurrent_agents 1
  @state_categories [:dispatch, :in_progress, :resume, :merging, :hold, :terminal]
  @allowed_t3_keys [
    "repository",
    "project_id",
    "t3_project_id",
    "thread_title_prefix",
    "assignees",
    "exclude_labels",
    "status_field",
    "status_field_id",
    "endpoint",
    "token_env",
    "qa_rework_login",
    "test_completion_login",
    "budget_shadow",
    "base_ref",
    "model_selection",
    "max_concurrent_agents",
    "workers",
    "states"
  ]
  @allowed_state_keys ["dispatch", "in_progress", "resume", "merging", "hold", "terminal"]
  @allowed_model_selection_keys ["model", "provider", "instance_id", "instanceId", "options"]
  @allowed_worker_keys [
    "id",
    "environment_id",
    "environmentId",
    "t3_project_id",
    "max_concurrent_agents",
    "model_selection",
    "cli_path",
    "workflow_path"
  ]

  @type role :: :dispatch | :in_progress | :resume | :merging | :hold | :terminal

  @type worker :: %{
          id: String.t(),
          environment_id: String.t() | nil,
          t3_project_id: String.t() | nil,
          max_concurrent_agents: pos_integer(),
          model_selection: map() | nil,
          cli_path: String.t() | nil,
          workflow_path: String.t() | nil
        }

  @type states_map :: %{
          dispatch: [String.t()],
          in_progress: [String.t()],
          resume: [String.t()],
          merging: [String.t()],
          hold: [String.t()],
          terminal: [String.t()]
        }

  @enforce_keys [
    :repository,
    :owner,
    :repo,
    :project_id,
    :status_field,
    :endpoint,
    :max_concurrent_agents,
    :states,
    :state_roles
  ]
  defstruct [
    :repository,
    :owner,
    :repo,
    :project_id,
    :t3_project_id,
    :thread_title_prefix,
    :assignees,
    :exclude_labels,
    :status_field,
    :status_field_id,
    :endpoint,
    :token_env,
    :qa_rework_login,
    :test_completion_login,
    :budget_shadow,
    :base_ref,
    :model_selection,
    :max_concurrent_agents,
    :workers,
    :states,
    :state_roles
  ]

  @type t :: %__MODULE__{
          repository: String.t(),
          owner: String.t(),
          repo: String.t(),
          project_id: String.t(),
          t3_project_id: String.t() | nil,
          thread_title_prefix: String.t() | nil,
          assignees: [String.t()] | nil,
          exclude_labels: [String.t()] | nil,
          status_field: String.t(),
          status_field_id: String.t() | nil,
          endpoint: String.t(),
          token_env: String.t() | nil,
          qa_rework_login: String.t() | nil,
          test_completion_login: String.t() | nil,
          budget_shadow: boolean(),
          base_ref: String.t() | nil,
          model_selection: map() | nil,
          max_concurrent_agents: pos_integer(),
          workers: [worker()] | nil,
          states: states_map(),
          state_roles: %{String.t() => {role(), String.t()}}
        }

  @spec from_workflow(term()) :: {:ok, t()} | {:error, :invalid_config, String.t(), map()}
  def from_workflow(%{"t3" => t3}) when is_map(t3) do
    with :ok <- reject_unknown_keys(t3, @allowed_t3_keys, "t3"),
         {:ok, {repository, owner, repo}} <- parse_repository(Map.get(t3, "repository")),
         {:ok, project_id} <- parse_required_string(Map.get(t3, "project_id"), "t3.project_id"),
         {:ok, t3_project_id} <- parse_optional_string(Map.get(t3, "t3_project_id"), "t3.t3_project_id"),
         {:ok, thread_title_prefix} <- parse_thread_title_prefix(Map.get(t3, "thread_title_prefix")),
         {:ok, assignees} <- parse_assignees(Map.get(t3, "assignees")),
         {:ok, exclude_labels} <- parse_exclude_labels(Map.get(t3, "exclude_labels")),
         {:ok, status_field} <-
           parse_defaulted_string(Map.get(t3, "status_field"), @default_status_field, "t3.status_field"),
         {:ok, status_field_id} <- parse_optional_string(Map.get(t3, "status_field_id"), "t3.status_field_id"),
         {:ok, endpoint} <- parse_endpoint(Map.get(t3, "endpoint")),
         {:ok, token_env} <- parse_optional_string(Map.get(t3, "token_env"), "t3.token_env"),
         {:ok, qa_rework_login} <- parse_optional_string(t3["qa_rework_login"], "t3.qa_rework_login"),
         {:ok, test_completion_login} <- parse_optional_string(t3["test_completion_login"], "t3.test_completion_login"),
         {:ok, base_ref} <- parse_base_ref(Map.get(t3, "base_ref")),
         {:ok, model_selection} <- parse_model_selection(Map.get(t3, "model_selection")),
         {:ok, max_concurrent_agents} <- parse_max_concurrent_agents(Map.get(t3, "max_concurrent_agents")),
         {:ok, workers} <-
           parse_workers(Map.get(t3, "workers"), %{
             t3_project_id: t3_project_id,
             max_concurrent_agents: max_concurrent_agents,
             model_selection: model_selection
           }),
         {:ok, {states, state_roles}} <- parse_states(t3),
         :ok <- validate_shadow(Map.get(t3, "budget_shadow", false), states),
         :ok <- validate_qa_states(state_roles, qa_rework_login) do
      {:ok,
       %__MODULE__{
         repository: repository,
         owner: owner,
         repo: repo,
         project_id: project_id,
         t3_project_id: t3_project_id,
         thread_title_prefix: thread_title_prefix,
         assignees: assignees,
         exclude_labels: exclude_labels,
         status_field: status_field,
         status_field_id: status_field_id,
         endpoint: endpoint,
         token_env: token_env,
         qa_rework_login: qa_rework_login,
         test_completion_login: test_completion_login,
         budget_shadow: Map.get(t3, "budget_shadow", false),
         base_ref: base_ref,
         model_selection: model_selection,
         max_concurrent_agents: max_concurrent_agents,
         workers: workers,
         states: states,
         state_roles: state_roles
       }}
    end
  end

  def from_workflow(_) do
    {:error, :invalid_config, "Workflow front matter must include a t3 configuration map", %{field: "t3"}}
  end

  defp validate_shadow(false, _states), do: :ok

  defp validate_shadow(true, %{merging: ["Merging"], in_progress: ["In Progress"], resume: ["Rework"], hold: hold})
       when is_list(hold) do
    if "Test" in hold and "In Review" in hold, do: :ok, else: shadow_config_error()
  end

  defp validate_shadow(_, _states), do: shadow_config_error()

  defp shadow_config_error do
    {:error, :invalid_config,
     "t3.budget_shadow must be a boolean. Enabling it requires the PowerAgent Merging and Test workflow.",
     %{field: "t3.budget_shadow"}}
  end

  @spec qa_enabled?(t()) :: boolean()
  def qa_enabled?(%__MODULE__{state_roles: roles}), do: qa_roles?(roles)

  defp qa_roles?(roles), do: match?({:hold, _}, roles["qa"]) and match?({:merging, _}, roles["merging"])

  defp validate_qa_states(roles, login) do
    required = %{
      "qa" => :hold,
      "test" => :hold,
      "in review" => :hold,
      "merging" => :merging,
      "rework" => :resume,
      "done" => :terminal
    }

    merging = Enum.any?(roles, fn {_, {role, _}} -> role == :merging end)
    enabled = (merging and Map.has_key?(roles, "qa")) or not is_nil(login)

    if enabled and not Enum.all?(required, fn {name, role} -> match?({^role, _}, roles[name]) end) do
      {:error, :invalid_config,
       "QA requires Merging, Rework, Done and hold states In Review, Test and QA in their respective roles",
       %{field: "t3.states"}}
    else
      :ok
    end
  end

  @spec resolve_token(t()) :: {:ok, String.t()} | {:error, :missing_token}
  def resolve_token(%__MODULE__{token_env: token_env}) do
    env_names = if is_binary(token_env), do: [token_env], else: ["GITHUB_TOKEN", "GH_TOKEN"]
    Enum.find_value(env_names, {:error, :missing_token}, &non_empty_env_token/1)
  end

  defp non_empty_env_token(env_name) do
    case System.get_env(env_name) do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed != "", do: {:ok, trimmed}

      nil ->
        nil
    end
  end

  @spec state_role(t(), String.t() | nil) :: {:ok, {role(), String.t()}} | :error
  def state_role(%__MODULE__{state_roles: state_roles}, state_name) when is_binary(state_name) do
    key = normalize_key(state_name)
    Map.fetch(state_roles, key)
  end

  def state_role(%__MODULE__{}, nil), do: :error

  @spec matches_assignees?(t(), [String.t()]) :: boolean()
  def matches_assignees?(%__MODULE__{assignees: nil}, issue_assignees) when is_list(issue_assignees), do: true

  def matches_assignees?(%__MODULE__{assignees: allowed}, issue_assignees)
      when is_list(allowed) and is_list(issue_assignees) do
    allowed_set = MapSet.new(allowed, &normalize_key/1)
    Enum.any?(issue_assignees, &MapSet.member?(allowed_set, normalize_key(&1)))
  end

  @spec excluded_by_labels?(t(), [String.t()]) :: boolean()
  def excluded_by_labels?(%__MODULE__{exclude_labels: nil}, issue_labels) when is_list(issue_labels), do: false

  def excluded_by_labels?(%__MODULE__{exclude_labels: excluded}, issue_labels)
      when is_list(excluded) and is_list(issue_labels) do
    excluded_set = MapSet.new(excluded, &normalize_key/1)
    Enum.any?(issue_labels, &(is_binary(&1) and MapSet.member?(excluded_set, normalize_key(&1))))
  end

  @spec multi_worker?(t()) :: boolean()
  def multi_worker?(%__MODULE__{workers: workers}), do: is_list(workers)

  @spec effective_workers(t()) :: [worker()]
  def effective_workers(%__MODULE__{workers: workers}) when is_list(workers), do: workers

  def effective_workers(%__MODULE__{} = config) do
    [
      %{
        id: "default",
        environment_id: nil,
        t3_project_id: config.t3_project_id,
        max_concurrent_agents: config.max_concurrent_agents,
        model_selection: config.model_selection,
        cli_path: nil,
        workflow_path: nil
      }
    ]
  end

  @spec worker_by_id(t(), String.t() | nil) :: worker() | nil
  def worker_by_id(%__MODULE__{} = config, nil), do: hd(effective_workers(config))

  def worker_by_id(%__MODULE__{} = config, id) when is_binary(id) do
    Enum.find(effective_workers(config), &(&1.id == id))
  end

  @spec total_max_concurrent_agents(t()) :: pos_integer()
  def total_max_concurrent_agents(%__MODULE__{} = config) do
    config |> effective_workers() |> Enum.reduce(0, &(&1.max_concurrent_agents + &2))
  end

  defp parse_repository(raw) when is_binary(raw) do
    if String.match?(raw, ~r/\s/) do
      {:error, :invalid_config, "t3.repository must be owner/repo without whitespace", %{field: "t3.repository"}}
    else
      split_repository_segments(raw)
    end
  end

  defp parse_repository(_) do
    {:error, :invalid_config, "t3.repository must be a non-empty owner/repo string", %{field: "t3.repository"}}
  end

  defp split_repository_segments(raw) do
    case String.split(raw, "/") do
      [owner, repo] when owner != "" and repo != "" ->
        {:ok, {"#{owner}/#{repo}", owner, repo}}

      _ ->
        {:error, :invalid_config, "t3.repository must have exact form owner/repo", %{field: "t3.repository"}}
    end
  end

  defp parse_required_string(value, field) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed != "" do
      {:ok, trimmed}
    else
      {:error, :invalid_config, "#{field} must be a non-empty string", %{field: field}}
    end
  end

  defp parse_required_string(_, field) do
    {:error, :invalid_config, "#{field} must be a non-empty string", %{field: field}}
  end

  defp parse_defaulted_string(nil, default, _field), do: {:ok, default}
  defp parse_defaulted_string(value, _default, field), do: parse_required_string(value, field)

  defp parse_optional_string(nil, _field), do: {:ok, nil}
  defp parse_optional_string(value, field), do: parse_required_string(value, field)

  defp parse_thread_title_prefix(nil), do: {:ok, nil}

  defp parse_thread_title_prefix(value) when is_binary(value) do
    if valid_thread_title_prefix?(value) do
      {:ok, value}
    else
      thread_title_prefix_error()
    end
  end

  defp parse_thread_title_prefix(_), do: thread_title_prefix_error()

  defp valid_thread_title_prefix?(value) do
    value != "" and String.length(value) <= 16 and not String.match?(value, ~r/[\s#\/\[\]]/u)
  end

  defp thread_title_prefix_error do
    {:error, :invalid_config,
     "t3.thread_title_prefix must be a 1..16 character string without whitespace, #, /, [, or ]",
     %{field: "t3.thread_title_prefix"}}
  end

  defp parse_assignees(nil), do: {:ok, nil}

  defp parse_assignees(raw) when is_list(raw) and raw != [] do
    if Enum.all?(raw, &valid_assignee_login?/1) do
      {:ok, Enum.uniq_by(raw, &String.downcase/1)}
    else
      {:error, :invalid_config, "t3.assignees must contain non-empty GitHub logins without whitespace",
       %{field: "t3.assignees"}}
    end
  end

  defp parse_assignees(_) do
    {:error, :invalid_config, "t3.assignees must be a non-empty list of GitHub logins without whitespace",
     %{field: "t3.assignees"}}
  end

  defp valid_assignee_login?(item) when is_binary(item) do
    item != "" and not String.match?(item, ~r/\s/u)
  end

  defp valid_assignee_login?(_), do: false

  defp parse_exclude_labels(nil), do: {:ok, nil}

  defp parse_exclude_labels(raw) when is_list(raw) and raw != [] do
    if Enum.all?(raw, &(is_binary(&1) and String.trim(&1) != "")) do
      {:ok, raw |> Enum.map(&String.trim/1) |> Enum.uniq_by(&normalize_key/1)}
    else
      {:error, :invalid_config, "t3.exclude_labels must contain non-empty label strings", %{field: "t3.exclude_labels"}}
    end
  end

  defp parse_exclude_labels(_) do
    {:error, :invalid_config, "t3.exclude_labels must be a non-empty list of label strings",
     %{field: "t3.exclude_labels"}}
  end

  defp reject_unknown_keys(map, allowed, scope) do
    unknown =
      map
      |> Map.keys()
      |> Enum.reject(&(&1 in allowed))
      |> Enum.sort()

    if unknown == [] do
      :ok
    else
      {:error, :invalid_config, "Unknown keys in #{scope}: #{Enum.join(unknown, ", ")}",
       %{field: scope, unknown_keys: unknown}}
    end
  end

  defp parse_endpoint(nil), do: {:ok, @default_endpoint}

  defp parse_endpoint(value) do
    with {:ok, endpoint} <- parse_required_string(value, "t3.endpoint") do
      case URI.parse(endpoint) do
        %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) and host != "" ->
          {:ok, endpoint}

        _ ->
          {:error, :invalid_config, "t3.endpoint must be a valid http or https URL", %{field: "t3.endpoint"}}
      end
    end
  end

  defp parse_base_ref(nil), do: {:ok, nil}

  defp parse_base_ref(raw) when is_binary(raw) do
    if raw != "" and not String.match?(raw, ~r/\s/) do
      {:ok, raw}
    else
      {:error, :invalid_config, "t3.base_ref must be a non-empty string without whitespace", %{field: "t3.base_ref"}}
    end
  end

  defp parse_base_ref(_) do
    {:error, :invalid_config, "t3.base_ref must be a non-empty string without whitespace", %{field: "t3.base_ref"}}
  end

  defp parse_model_selection(nil), do: {:ok, nil}

  defp parse_model_selection(raw) when is_map(raw) do
    with :ok <- reject_unknown_keys(raw, @allowed_model_selection_keys, "t3.model_selection"),
         {:ok, model} <- parse_required_string(Map.get(raw, "model"), "t3.model_selection.model"),
         {:ok, provider} <- parse_optional_string(Map.get(raw, "provider"), "t3.model_selection.provider"),
         {:ok, instance_id} <- parse_model_instance_id(raw),
         {:ok, options} <- parse_model_options(Map.get(raw, "options")) do
      {:ok, build_model_selection(model, provider, instance_id, options)}
    end
  end

  defp parse_model_selection(_) do
    {:error, :invalid_config, "t3.model_selection must be a map", %{field: "t3.model_selection"}}
  end

  defp parse_model_instance_id(raw) do
    cond do
      Map.has_key?(raw, "instance_id") and Map.has_key?(raw, "instanceId") ->
        {:error, :invalid_config, "t3.model_selection cannot specify both instance_id and instanceId",
         %{field: "t3.model_selection"}}

      Map.has_key?(raw, "instanceId") ->
        parse_optional_string(Map.get(raw, "instanceId"), "t3.model_selection.instanceId")

      true ->
        parse_optional_string(Map.get(raw, "instance_id"), "t3.model_selection.instance_id")
    end
  end

  defp parse_model_options(nil), do: {:ok, nil}

  defp parse_model_options(options) when is_map(options) and not is_struct(options) do
    if valid_json_object?(options) do
      {:ok, options}
    else
      {:error, :invalid_config, "t3.model_selection.options must be a JSON-encodable object with non-empty string keys",
       %{field: "t3.model_selection.options"}}
    end
  end

  defp parse_model_options(_) do
    {:error, :invalid_config, "t3.model_selection.options must be a map", %{field: "t3.model_selection.options"}}
  end

  defp valid_json_object?(map) when is_map(map) and not is_struct(map) do
    Enum.all?(map, fn {k, v} ->
      is_binary(k) and String.trim(k) != "" and valid_json_value?(v)
    end)
  end

  defp valid_json_object?(_), do: false

  defp valid_json_value?(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: true
  defp valid_json_value?(v) when is_list(v), do: Enum.all?(v, &valid_json_value?/1)
  defp valid_json_value?(v) when is_map(v), do: valid_json_object?(v)
  defp valid_json_value?(_), do: false

  defp build_model_selection(model, provider, instance_id, options) do
    %{"model" => model}
    |> maybe_put_entry("provider", provider)
    |> maybe_put_entry("instanceId", instance_id)
    |> maybe_put_entry("options", options)
  end

  defp maybe_put_entry(map, _key, nil), do: map
  defp maybe_put_entry(map, key, value), do: Map.put(map, key, value)

  defp parse_max_concurrent_agents(nil), do: {:ok, @default_max_concurrent_agents}

  defp parse_max_concurrent_agents(value) when is_integer(value) and value > 0 do
    {:ok, value}
  end

  defp parse_max_concurrent_agents(_) do
    {:error, :invalid_config, "t3.max_concurrent_agents must be a positive integer",
     %{field: "t3.max_concurrent_agents"}}
  end

  defp parse_workers(nil, _defaults), do: {:ok, nil}

  defp parse_workers(raw_workers, defaults) when is_list(raw_workers) and raw_workers != [] do
    raw_workers
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, {[], MapSet.new()}}, fn {entry, idx}, {:ok, {acc, seen}} ->
      case parse_single_worker(entry, idx, defaults, seen) do
        {:ok, worker, next_seen} -> {:cont, {:ok, {[worker | acc], next_seen}}}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
    |> finalize_workers()
  end

  defp parse_workers(_, _defaults) do
    {:error, :invalid_config, "t3.workers must be a non-empty list of worker maps", %{field: "t3.workers"}}
  end

  defp finalize_workers({:ok, {workers, _seen}}), do: {:ok, Enum.reverse(workers)}
  defp finalize_workers(error), do: error

  defp parse_single_worker(entry, idx, defaults, seen) when is_map(entry) do
    scope = "t3.workers[#{idx}]"

    with :ok <- reject_unknown_keys(entry, @allowed_worker_keys, scope),
         {:ok, id, next_seen} <- parse_worker_id(Map.get(entry, "id"), scope, seen),
         {:ok, environment_id} <- parse_worker_environment_id(entry, scope),
         {:ok, t3_project_id} <- parse_worker_project_id(entry, environment_id, defaults.t3_project_id, scope),
         {:ok, max_agents} <- parse_worker_max_agents(Map.get(entry, "max_concurrent_agents"), defaults, scope),
         {:ok, model_selection} <- parse_worker_model_selection(entry, defaults.model_selection),
         {:ok, cli_path} <- parse_optional_string(Map.get(entry, "cli_path"), "#{scope}.cli_path"),
         {:ok, workflow_path} <- parse_optional_string(Map.get(entry, "workflow_path"), "#{scope}.workflow_path") do
      {:ok,
       %{
         id: id,
         environment_id: environment_id,
         t3_project_id: t3_project_id,
         max_concurrent_agents: max_agents,
         model_selection: model_selection,
         cli_path: cli_path,
         workflow_path: workflow_path
       }, next_seen}
    end
  end

  defp parse_single_worker(_, idx, _defaults, _seen) do
    field = "t3.workers[#{idx}]"
    {:error, :invalid_config, "#{field} must be a map", %{field: field}}
  end

  defp parse_worker_id(raw, scope, seen) when is_binary(raw) do
    trimmed = String.trim(raw)
    key = String.downcase(trimmed)

    cond do
      trimmed == "" or String.match?(trimmed, ~r/\s/u) ->
        {:error, :invalid_config, "#{scope}.id must be a non-empty string without whitespace", %{field: "#{scope}.id"}}

      MapSet.member?(seen, key) ->
        {:error, :invalid_config, "Duplicate worker id #{inspect(trimmed)} in t3.workers", %{field: "#{scope}.id"}}

      true ->
        {:ok, trimmed, MapSet.put(seen, key)}
    end
  end

  defp parse_worker_id(_, scope, _seen) do
    {:error, :invalid_config, "#{scope}.id must be a non-empty string without whitespace", %{field: "#{scope}.id"}}
  end

  defp parse_worker_environment_id(entry, scope) do
    cond do
      Map.has_key?(entry, "environment_id") and Map.has_key?(entry, "environmentId") ->
        {:error, :invalid_config, "#{scope} cannot specify both environment_id and environmentId", %{field: scope}}

      Map.has_key?(entry, "environmentId") ->
        parse_optional_string(Map.get(entry, "environmentId"), "#{scope}.environmentId")

      true ->
        parse_optional_string(Map.get(entry, "environment_id"), "#{scope}.environment_id")
    end
  end

  defp parse_worker_project_id(entry, environment_id, default_project_id, scope) do
    case Map.get(entry, "t3_project_id") do
      nil when is_binary(environment_id) ->
        {:error, :invalid_config, "#{scope}.t3_project_id is required when environment_id is set",
         %{field: "#{scope}.t3_project_id"}}

      nil ->
        {:ok, default_project_id}

      value ->
        parse_required_string(value, "#{scope}.t3_project_id")
    end
  end

  defp parse_worker_max_agents(nil, defaults, _scope), do: {:ok, defaults.max_concurrent_agents}

  defp parse_worker_max_agents(value, _defaults, _scope) when is_integer(value) and value > 0 do
    {:ok, value}
  end

  defp parse_worker_max_agents(_, _defaults, scope) do
    field = "#{scope}.max_concurrent_agents"
    {:error, :invalid_config, "#{field} must be a positive integer", %{field: field}}
  end

  defp parse_worker_model_selection(entry, default_model) do
    case Map.get(entry, "model_selection") do
      nil -> {:ok, default_model}
      raw -> parse_model_selection(raw)
    end
  end

  defp parse_states(t3) do
    with {:ok, source} <- extract_states_source(t3),
         {:ok, parsed_lists} <- parse_all_state_lists(source),
         :ok <- ensure_non_empty_dispatch(parsed_lists),
         :ok <- ensure_resume_has_in_progress(parsed_lists),
         {:ok, state_roles} <- build_state_roles(parsed_lists) do
      {:ok, {Map.new(parsed_lists), state_roles}}
    end
  end

  defp extract_states_source(t3) do
    case Map.get(t3, "states") do
      states when is_map(states) ->
        with :ok <- reject_unknown_keys(states, @allowed_state_keys, "t3.states") do
          {:ok, states}
        end

      _ ->
        {:error, :invalid_config, "t3.states must be a map", %{field: "t3.states"}}
    end
  end

  defp parse_all_state_lists(source) do
    @state_categories
    |> Enum.reduce_while({:ok, []}, fn role, {:ok, acc} ->
      key = Atom.to_string(role)
      raw_list = Map.get(source, key, [])

      case parse_state_list(raw_list, "t3.states.#{key}") do
        {:ok, list} -> {:cont, {:ok, [{role, list} | acc]}}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
    |> finalize_reversed_list()
  end

  defp finalize_reversed_list({:ok, list}), do: {:ok, Enum.reverse(list)}
  defp finalize_reversed_list(error), do: error

  defp parse_state_list(raw_list, field) when is_list(raw_list) do
    raw_list
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case parse_required_string(item, field) do
        {:ok, cleaned} -> {:cont, {:ok, [cleaned | acc]}}
        {:error, _, _, _} = err -> {:halt, err}
      end
    end)
    |> finalize_reversed_list()
  end

  defp parse_state_list(_, field) do
    {:error, :invalid_config, "#{field} must be a list of non-empty strings", %{field: field}}
  end

  defp ensure_non_empty_dispatch(parsed_lists) do
    case Keyword.fetch!(parsed_lists, :dispatch) do
      [] ->
        {:error, :invalid_config, "t3.states.dispatch must contain at least one state", %{field: "t3.states.dispatch"}}

      _ ->
        :ok
    end
  end

  defp ensure_resume_has_in_progress(parsed_lists) do
    resume_states = Keyword.fetch!(parsed_lists, :resume)
    in_progress_states = Keyword.fetch!(parsed_lists, :in_progress)

    if resume_states != [] and in_progress_states == [] do
      {:error, :invalid_config,
       "t3.states.in_progress must contain at least one state when t3.states.resume is configured",
       %{field: "t3.states.in_progress"}}
    else
      :ok
    end
  end

  defp build_state_roles(parsed_lists) do
    entries =
      for {role, states} <- parsed_lists,
          state <- states do
        {role, state}
      end

    Enum.reduce_while(entries, {:ok, %{}}, fn {role, state}, {:ok, acc} ->
      key = normalize_key(state)

      if Map.has_key?(acc, key) do
        {:halt,
         {:error, :invalid_config, "Overlapping or duplicate state name #{inspect(state)} across categories",
          %{state: state}}}
      else
        {:cont, {:ok, Map.put(acc, key, {role, state})}}
      end
    end)
  end

  defp normalize_key(value) do
    trimmed = String.trim(value)
    String.downcase(trimmed)
  end
end
