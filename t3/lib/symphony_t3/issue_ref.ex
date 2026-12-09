defmodule SymphonyT3.IssueRef do
  @moduledoc """
  Parses and normalizes `owner/repo#number` issue references and T3 thread title tags.
  """

  alias SymphonyT3.Config

  @ref_regex ~r/\A([^\/\s#]+)\/([^\/\s#]+)#([1-9][0-9]*)\z/
  @url_ref_regex ~r/\Ahttps?:\/\/[^\/\s]+\/([^\/\s#]+)\/([^\/\s#]+)\/issues\/([1-9][0-9]*)(?:[?#].*)?\z/i
  @title_ref_regex ~r/\A\s*\[([^\/\s#\[\]]+\/[^\/\s#\[\]]+#[1-9][0-9]*)\]/

  @type parsed :: %{
          owner: String.t(),
          repo: String.t(),
          number: pos_integer(),
          ref: String.t()
        }

  @spec parse(String.t(), Config.t()) :: {:ok, parsed()} | {:error, :usage | :not_found}
  def parse(raw_ref, %Config{} = config) when is_binary(raw_ref) do
    case Regex.run(@ref_regex, raw_ref) do
      [_, owner, repo, number_str] ->
        match_repo_ref(owner, repo, number_str, config)

      nil ->
        {:error, :usage}
    end
  end

  @spec parse_url(String.t(), Config.t()) :: {:ok, parsed()} | {:error, :usage | :not_found}
  def parse_url(raw_url, %Config{} = config) when is_binary(raw_url) do
    case Regex.run(@url_ref_regex, raw_url) do
      [_, owner, repo, number_str] ->
        match_repo_ref(owner, repo, number_str, config)

      nil ->
        {:error, :usage}
    end
  end

  @spec extract_from_title(String.t() | nil) :: {:ok, String.t()} | :error
  def extract_from_title(title) when is_binary(title) do
    case Regex.run(@title_ref_regex, title) do
      [_, ref] -> {:ok, ref}
      nil -> :error
    end
  end

  def extract_from_title(nil), do: :error

  defp match_repo_ref(owner, repo, number_str, config) do
    if same_repo?(owner, repo, config) do
      number = String.to_integer(number_str)

      {:ok, %{owner: config.owner, repo: config.repo, number: number, ref: "#{config.owner}/#{config.repo}##{number}"}}
    else
      {:error, :not_found}
    end
  end

  defp same_repo?(owner, repo, %Config{owner: expected_owner, repo: expected_repo}) do
    String.downcase(owner) == String.downcase(expected_owner) and
      String.downcase(repo) == String.downcase(expected_repo)
  end
end
