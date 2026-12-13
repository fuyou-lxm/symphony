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

  @max_query_attempts 3
  @default_retry_delay_ms 200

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
      ] ++ build_connect_options(endpoint)

    max_attempts = if mutation_query?(query), do: 1, else: @max_query_attempts
    post_with_retry(endpoint, req_opts, 1, max_attempts)
  end

  @spec build_connect_options(String.t(), (String.t() -> String.t() | nil)) :: keyword()
  def build_connect_options(endpoint, env_fn \\ &System.get_env/1)
      when is_binary(endpoint) and is_function(env_fn, 1) do
    opts = ssl_connect_options(env_fn) ++ proxy_connect_options(endpoint, env_fn)
    if opts == [], do: [], else: [connect_options: opts]
  end

  defp post_with_retry(endpoint, req_opts, attempt, max_attempts) do
    case post_once(endpoint, req_opts) do
      {:error, {:transport_error, _}} when attempt < max_attempts ->
        sleep_retry_delay(attempt)
        post_with_retry(endpoint, req_opts, attempt + 1, max_attempts)

      result ->
        result
    end
  end

  defp post_once(endpoint, req_opts) do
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

  defp sleep_retry_delay(attempt) do
    delay = Application.get_env(:symphony_t3, :graphql_retry_delay_ms, @default_retry_delay_ms)
    if is_integer(delay) and delay > 0, do: Process.sleep(delay * attempt), else: :ok
  end

  defp mutation_query?(query) do
    String.match?(String.trim_leading(query), ~r/\Amutation\b/i)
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

  defp ssl_connect_options(env_fn) do
    case env_fn.("SSL_CERT_FILE") do
      path when is_binary(path) ->
        trimmed = String.trim(path)
        if trimmed != "", do: [transport_opts: [cacertfile: trimmed]], else: []

      _ ->
        []
    end
  end

  defp proxy_connect_options(endpoint, env_fn) do
    with %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) <- URI.parse(endpoint),
         false <- bypassed_by_no_proxy?(host, env_fn),
         proxy_url when is_binary(proxy_url) <- resolve_proxy_url(scheme, env_fn),
         {:ok, proxy_opts} <- parse_proxy_url(proxy_url) do
      proxy_opts
    else
      _ -> []
    end
  end

  defp bypassed_by_no_proxy?(host, env_fn) do
    raw = first_non_empty_env(["NO_PROXY", "no_proxy"], env_fn)
    downcased_host = String.downcase(host)

    case raw do
      nil ->
        false

      value ->
        value
        |> String.split(",", trim: true)
        |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
        |> Enum.any?(&no_proxy_entry_matches?(&1, downcased_host))
    end
  end

  defp no_proxy_entry_matches?("*", _host), do: true
  defp no_proxy_entry_matches?(entry, host) when entry == host, do: true

  defp no_proxy_entry_matches?(entry, host) do
    suffix = String.trim_leading(entry, ".")
    suffix != "" and (host == suffix or String.ends_with?(host, "." <> suffix))
  end

  defp resolve_proxy_url("https", env_fn) do
    first_non_empty_env(["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"], env_fn)
  end

  defp resolve_proxy_url("http", env_fn) do
    first_non_empty_env(["HTTP_PROXY", "http_proxy"], env_fn)
  end

  defp first_non_empty_env(keys, env_fn) do
    Enum.find_value(keys, &trimmed_env(&1, env_fn))
  end

  defp trimmed_env(key, env_fn) do
    case env_fn.(key) do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed != "", do: trimmed

      _ ->
        nil
    end
  end

  defp parse_proxy_url(raw_url) do
    normalized = if String.contains?(raw_url, "://"), do: raw_url, else: "http://" <> raw_url

    case URI.parse(normalized) do
      %URI{scheme: scheme, host: host, port: port, userinfo: userinfo}
      when scheme in ["http", "https"] and is_binary(host) and host != "" and is_integer(port) ->
        scheme_atom = if scheme == "https", do: :https, else: :http
        base = [proxy: {scheme_atom, host, port, []}]
        {:ok, base ++ proxy_auth_headers(userinfo)}

      _ ->
        :error
    end
  end

  defp proxy_auth_headers(userinfo) when is_binary(userinfo) and userinfo != "" do
    [proxy_headers: [{"proxy-authorization", "Basic " <> Base.encode64(userinfo)}]]
  end

  defp proxy_auth_headers(_), do: []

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
