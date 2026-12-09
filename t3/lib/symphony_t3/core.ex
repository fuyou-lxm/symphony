defmodule SymphonyT3.Core do
  @moduledoc """
  Isolated boundary to upstream `SymphonyElixir` workflow and prompt rendering,
  plus HTTP GraphQL transport.
  """

  alias SymphonyElixir.PromptBuilder
  alias SymphonyElixir.Tracker.Issue
  alias SymphonyElixir.Workflow

  @type runtime_status :: %{
          symphony_started: boolean(),
          phoenix_started: boolean(),
          orchestrator_started: boolean()
        }

  @type workflow_data :: %{
          config: map(),
          prompt_template: String.t()
        }

  @spec runtime_status() :: runtime_status()
  def runtime_status do
    started_apps = Application.started_applications()
    started = Enum.map(started_apps, &elem(&1, 0))

    %{
      symphony_started: :symphony_elixir in started,
      phoenix_started: :phoenix in started,
      orchestrator_started: is_pid(Process.whereis(SymphonyElixir.Orchestrator))
    }
  end

  @spec load_workflow(Path.t()) :: {:ok, workflow_data()} | {:error, term()}
  def load_workflow(path) when is_binary(path) do
    expanded = Path.expand(path)

    case Workflow.load(expanded) do
      {:ok, %{config: config, prompt_template: prompt_template}} ->
        :ok = Workflow.set_workflow_file_path(expanded)
        {:ok, %{config: config, prompt_template: prompt_template}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec render_prompt(map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def render_prompt(issue, opts \\ []) when is_map(issue) and is_list(opts) do
    case Workflow.current() do
      {:ok, %{prompt_template: prompt}} ->
        if String.trim(prompt) == "" do
          {:error, :empty_prompt_template}
        else
          render_tracker_issue(issue, opts)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec graphql(String.t(), String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def graphql(endpoint, token, query, variables)
      when is_binary(endpoint) and is_binary(token) and is_binary(query) and is_map(variables) do
    {:ok, _} = Application.ensure_all_started(:req)

    headers = [
      {"authorization", "Bearer #{token}"},
      {"user-agent", "symphony-t3"},
      {"accept", "application/json"}
    ]

    req_opts =
      [
        headers: headers,
        json: %{query: query, variables: variables},
        decode_body: false,
        redirect: false,
        retry: false
      ] ++ ssl_connect_options()

    try do
      case Req.post(endpoint, req_opts) do
        {:ok, %{status: status, body: body}} when status in 200..299 ->
          decode_graphql_body(body)

        {:ok, %{status: status}} ->
          {:error, {:http_status, status}}

        {:error, error} ->
          {:error, {:transport_error, Exception.message(error)}}
      end
    rescue
      error -> {:error, {:transport_error, Exception.message(error)}}
    end
  end

  defp render_tracker_issue(issue, opts) do
    tracker_issue = %Issue{
      id: Map.get(issue, :id),
      native_ref: %{
        number: Map.get(issue, :number),
        ref: Map.get(issue, :ref),
        project_item_id: Map.get(issue, :project_item_id),
        issue_state: Map.get(issue, :issue_state),
        state_reason: Map.get(issue, :state_reason)
      },
      identifier: Map.get(issue, :identifier),
      title: Map.get(issue, :title),
      description: Map.get(issue, :description),
      state: Map.get(issue, :state),
      url: Map.get(issue, :url),
      labels: Map.get(issue, :labels, []),
      created_at: parse_datetime(Map.get(issue, :created_at)),
      updated_at: parse_datetime(Map.get(issue, :updated_at))
    }

    {:ok, PromptBuilder.build_prompt(tracker_issue, opts)}
  rescue
    error -> {:error, {:prompt_render_error, Exception.message(error)}}
  end

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_), do: nil

  defp ssl_connect_options do
    case System.get_env("SSL_CERT_FILE") do
      path when is_binary(path) ->
        trimmed = String.trim(path)
        if trimmed != "", do: [connect_options: [transport_opts: [cacertfile: trimmed]]], else: []

      _ ->
        []
    end
  end

  defp decode_graphql_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> validate_graphql_payload(decoded)
      _ -> {:error, :invalid_graphql_response}
    end
  end

  defp validate_graphql_payload(%{"errors" => errors}) when is_list(errors) and errors != [] do
    {:error, {:graphql_errors, errors}}
  end

  defp validate_graphql_payload(%{"data" => data}) when is_map(data) do
    {:ok, data}
  end

  defp validate_graphql_payload(_) do
    {:error, :invalid_graphql_response}
  end
end
