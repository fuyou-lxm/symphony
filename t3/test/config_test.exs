defmodule SymphonyT3.ConfigTest do
  use ExUnit.Case, async: false

  alias SymphonyT3.Config

  defp valid_front_matter(overrides \\ %{}) do
    base = %{
      "repository" => "Acme/PowerAgent",
      "project_id" => "PVT_kwDOExample",
      "states" => %{
        "dispatch" => ["Todo"],
        "in_progress" => ["In Progress"],
        "resume" => ["Rework"],
        "hold" => ["In Review", "Test"],
        "terminal" => ["Done"]
      }
    }

    %{"t3" => Map.merge(base, overrides)}
  end

  test "parses defaults and canonical state role lookups" do
    assert {:ok, config} = Config.from_workflow(valid_front_matter())
    assert config.repository == "Acme/PowerAgent"
    assert config.owner == "Acme"
    assert config.repo == "PowerAgent"
    assert config.project_id == "PVT_kwDOExample"
    assert config.status_field == "Status"
    assert config.status_field_id == nil
    assert config.endpoint == "https://api.github.com/graphql"
    assert config.token_env == nil
    assert config.max_concurrent_agents == 1

    assert {:ok, {:dispatch, "Todo"}} = Config.state_role(config, "  todo ")
    assert {:ok, {:in_progress, "In Progress"}} = Config.state_role(config, "IN PROGRESS")
    assert {:ok, {:resume, "Rework"}} = Config.state_role(config, "rework")
    assert {:ok, {:hold, "In Review"}} = Config.state_role(config, "in review")
    assert {:ok, {:terminal, "Done"}} = Config.state_role(config, "DONE")
    assert :error = Config.state_role(config, "Backlog")
    assert :error = Config.state_role(config, nil)
  end

  test "parses explicit optional fields under t3" do
    front_matter = %{
      "t3" => %{
        "repository" => "org/repo",
        "project_id" => " PVT_123 ",
        "status_field" => " Stage ",
        "status_field_id" => " PVTSSF_9 ",
        "endpoint" => " http://127.0.0.1:4000/graphql ",
        "token_env" => " CUSTOM_GH_TOKEN ",
        "max_concurrent_agents" => 4,
        "states" => %{
          "dispatch" => ["Todo"],
          "in_progress" => ["Working"],
          "resume" => [],
          "hold" => [],
          "terminal" => ["Done"]
        }
      }
    }

    assert {:ok, config} = Config.from_workflow(front_matter)
    assert config.project_id == "PVT_123"
    assert config.status_field == "Stage"
    assert config.status_field_id == "PVTSSF_9"
    assert config.endpoint == "http://127.0.0.1:4000/graphql"
    assert config.token_env == "CUSTOM_GH_TOKEN"
    assert config.max_concurrent_agents == 4
    assert config.states == %{dispatch: ["Todo"], in_progress: ["Working"], resume: [], hold: [], terminal: ["Done"]}
  end

  test "validates malformed workflow and invalid fields" do
    assert {:error, :invalid_config, _, _} = Config.from_workflow(nil)
    assert {:error, :invalid_config, _, _} = Config.from_workflow(%{"t3" => "bad"})

    for bad_repo <- [nil, 123, "", "owner", "owner/", "/repo", "a/b/c", "owner /repo", " owner/repo"] do
      assert {:error, :invalid_config, _, %{field: "t3.repository"}} =
               Config.from_workflow(valid_front_matter(%{"repository" => bad_repo}))
    end

    assert {:error, :invalid_config, _, %{field: "t3.project_id"}} =
             Config.from_workflow(valid_front_matter(%{"project_id" => "   "}))

    assert {:error, :invalid_config, _, %{field: "t3.project_id"}} =
             Config.from_workflow(valid_front_matter(%{"project_id" => 42}))

    assert {:error, :invalid_config, _, %{field: "t3.status_field"}} =
             Config.from_workflow(valid_front_matter(%{"status_field" => ""}))

    assert {:error, :invalid_config, _, %{field: "t3.status_field_id"}} =
             Config.from_workflow(valid_front_matter(%{"status_field_id" => "  "}))

    for bad_endpoint <- ["", "notaurl", "ftp://example.com/graphql", "https:///graphql"] do
      assert {:error, :invalid_config, _, %{field: "t3.endpoint"}} =
               Config.from_workflow(valid_front_matter(%{"endpoint" => bad_endpoint}))
    end

    assert {:error, :invalid_config, _, %{field: "t3", unknown_keys: ["typo_key"]}} =
             Config.from_workflow(valid_front_matter(%{"typo_key" => true}))

    assert {:error, :invalid_config, _, %{field: "t3.states", unknown_keys: ["dispatch_states"]}} =
             Config.from_workflow(
               valid_front_matter(%{"states" => %{"dispatch" => ["Todo"], "dispatch_states" => ["Todo"]}})
             )

    assert {:error, :invalid_config, _, %{field: "t3.token_env"}} =
             Config.from_workflow(valid_front_matter(%{"token_env" => ""}))

    for bad_max <- [0, -2, "3", 1.5] do
      assert {:error, :invalid_config, _, %{field: "t3.max_concurrent_agents"}} =
               Config.from_workflow(valid_front_matter(%{"max_concurrent_agents" => bad_max}))
    end
  end

  test "validates state lists, non-empty dispatch, and overlapping state names" do
    assert {:error, :invalid_config, _, %{field: "t3.states"}} =
             Config.from_workflow(valid_front_matter(%{"states" => "invalid"}))

    assert {:error, :invalid_config, _, %{field: "t3.states.hold"}} =
             Config.from_workflow(valid_front_matter(%{"states" => %{"dispatch" => ["Todo"], "hold" => "In Review"}}))

    assert {:error, :invalid_config, _, %{field: "t3.states.dispatch"}} =
             Config.from_workflow(valid_front_matter(%{"states" => %{"dispatch" => ["  "]}}))

    assert {:error, :invalid_config, _, %{field: "t3.states.dispatch"}} =
             Config.from_workflow(valid_front_matter(%{"states" => %{"dispatch" => []}}))

    assert {:error, :invalid_config, _, %{state: "todo"}} =
             Config.from_workflow(valid_front_matter(%{"states" => %{"dispatch" => ["Todo"], "terminal" => ["todo"]}}))
  end

  test "resolves token from custom token_env or GITHUB_TOKEN then GH_TOKEN" do
    orig_github = System.get_env("GITHUB_TOKEN")
    orig_gh = System.get_env("GH_TOKEN")
    orig_custom = System.get_env("SYMPHONY_TEST_TOKEN")

    on_exit(fn ->
      restore_env("GITHUB_TOKEN", orig_github)
      restore_env("GH_TOKEN", orig_gh)
      restore_env("SYMPHONY_TEST_TOKEN", orig_custom)
    end)

    {:ok, default_cfg} = Config.from_workflow(valid_front_matter())
    {:ok, custom_cfg} = Config.from_workflow(valid_front_matter(%{"token_env" => "SYMPHONY_TEST_TOKEN"}))

    System.delete_env("GITHUB_TOKEN")
    System.delete_env("GH_TOKEN")
    System.delete_env("SYMPHONY_TEST_TOKEN")
    assert {:error, :missing_token} = Config.resolve_token(default_cfg)
    assert {:error, :missing_token} = Config.resolve_token(custom_cfg)

    System.put_env("GITHUB_TOKEN", "   ")
    System.put_env("GH_TOKEN", " gh-fallback ")
    assert {:ok, "gh-fallback"} = Config.resolve_token(default_cfg)
    assert {:error, :missing_token} = Config.resolve_token(custom_cfg)

    System.put_env("GITHUB_TOKEN", "gh-primary")
    assert {:ok, "gh-primary"} = Config.resolve_token(default_cfg)

    System.put_env("SYMPHONY_TEST_TOKEN", "custom-secret")
    assert {:ok, "custom-secret"} = Config.resolve_token(custom_cfg)
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
