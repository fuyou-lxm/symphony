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

  test "budget shadow requires explicit opt-in and a verifiable Test cycle, independently of QA" do
    base = valid_front_matter()
    assert {:ok, %{budget_shadow: false}} = Config.from_workflow(base)

    for invalid <- ["true", 1, true] do
      assert {:error, :invalid_config, _, %{field: "t3.budget_shadow"}} =
               Config.from_workflow(put_in(base, ["t3", "budget_shadow"], invalid))
    end

    enabled = base |> put_in(["t3", "budget_shadow"], true) |> put_in(["t3", "states", "merging"], ["Merging"])
    assert {:ok, %{budget_shadow: true} = config} = Config.from_workflow(enabled)
    refute Config.qa_enabled?(config)
    assert {:error, :invalid_config, _, _} = Config.from_workflow(put_in(enabled, ["t3", "states", "hold"], ["Test"]))
  end

  test "Test completion trusts only an explicit optional account" do
    assert {:ok, %{test_completion_login: nil}} = Config.from_workflow(valid_front_matter())

    assert {:ok, %{test_completion_login: "qa-bot"}} =
             Config.from_workflow(valid_front_matter(%{"test_completion_login" => " qa-bot "}))

    for bad <- ["", 42, true, ["qa-bot"]] do
      assert {:error, :invalid_config, _, _} =
               Config.from_workflow(valid_front_matter(%{"test_completion_login" => bad}))
    end
  end

  test "parses defaults and canonical state role lookups" do
    assert {:ok, config} = Config.from_workflow(valid_front_matter())
    assert config.repository == "Acme/PowerAgent"
    assert config.owner == "Acme"
    assert config.repo == "PowerAgent"
    assert config.project_id == "PVT_kwDOExample"
    assert config.t3_project_id == nil
    assert config.thread_title_prefix == nil
    assert config.assignees == nil
    assert config.status_field == "Status"
    assert config.status_field_id == nil
    assert config.endpoint == "https://api.github.com/graphql"
    assert config.token_env == nil
    assert config.base_ref == nil
    assert config.states.merging == []
    assert config.model_selection == nil
    assert config.max_concurrent_agents == 1
    assert Config.matches_assignees?(config, [])
    assert Config.matches_assignees?(config, ["anyone"])

    assert {:ok, {:dispatch, "Todo"}} = Config.state_role(config, "  todo ")
    assert {:ok, {:in_progress, "In Progress"}} = Config.state_role(config, "IN PROGRESS")
    assert {:ok, {:resume, "Rework"}} = Config.state_role(config, "rework")
    assert {:ok, {:hold, "In Review"}} = Config.state_role(config, "in review")
    assert {:ok, {:terminal, "Done"}} = Config.state_role(config, "DONE")
    assert :error = Config.state_role(config, "Backlog")
    assert :error = Config.state_role(config, nil)
  end

  test "QA handoff requires consistent roles and preserves generic hold workflows" do
    front = valid_front_matter()
    roles = Map.put(front["t3"]["states"], "hold", ["In Review", "Test", "QA"])
    assert {:ok, generic} = Config.from_workflow(valid_front_matter(%{"states" => roles}))
    refute Config.qa_enabled?(generic)
    roles = Map.put(roles, "merging", ["Merging"])
    assert {:ok, config} = Config.from_workflow(valid_front_matter(%{"states" => roles}))
    assert Config.qa_enabled?(config)

    invalid = Map.merge(roles, %{"hold" => ["Test", "In Review"], "dispatch" => ["QA"]})
    assert {:error, :invalid_config, _, _} = Config.from_workflow(valid_front_matter(%{"states" => invalid}))

    for key <- ["hold", "terminal", "resume", "merging"] do
      assert {:error, :invalid_config, _, _} =
               Config.from_workflow(
                 valid_front_matter(%{"states" => Map.delete(roles, key), "qa_rework_login" => "qa-bot"})
               )
    end
  end

  test "merging is an optional disjoint state category" do
    front = valid_front_matter()
    states = Map.put(front["t3"]["states"], "merging", ["Merging"])
    assert {:ok, config} = Config.from_workflow(put_in(front, ["t3", "states"], states))
    assert {:ok, {:merging, "Merging"}} = Config.state_role(config, " merging ")

    for invalid <- ["Merging", nil, [""], [42], ["Merging", " merging "], ["In Review"]] do
      assert {:error, :invalid_config, _, _} =
               Config.from_workflow(put_in(front, ["t3", "states"], Map.put(states, "merging", invalid)))
    end
  end

  test "parses explicit optional fields under t3 including base_ref and model_selection" do
    front_matter = %{
      "t3" => %{
        "repository" => "org/repo",
        "project_id" => " PVT_123 ",
        "t3_project_id" => " proj-komp-1 ",
        "thread_title_prefix" => "K",
        "assignees" => ["fuyou-lxm", "RoadRay1999", "FUYOU-LXM", "roadray1999"],
        "status_field" => " Stage ",
        "status_field_id" => " PVTSSF_9 ",
        "endpoint" => " http://127.0.0.1:4000/graphql ",
        "token_env" => " CUSTOM_GH_TOKEN ",
        "base_ref" => "origin/master",
        "model_selection" => %{
          "model" => " gpt-5.4 ",
          "provider" => " codex ",
          "instance_id" => " inst-1 ",
          "options" => %{
            "reasoningEffort" => "high",
            "retries" => 2,
            "nested" => %{"flag" => true, "tags" => ["a", nil]}
          }
        },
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
    assert config.t3_project_id == "proj-komp-1"
    assert config.thread_title_prefix == "K"
    assert config.assignees == ["fuyou-lxm", "RoadRay1999"]
    assert config.status_field == "Stage"
    assert config.status_field_id == "PVTSSF_9"
    assert config.endpoint == "http://127.0.0.1:4000/graphql"
    assert config.token_env == "CUSTOM_GH_TOKEN"
    assert config.base_ref == "origin/master"

    assert config.model_selection == %{
             "model" => "gpt-5.4",
             "provider" => "codex",
             "instanceId" => "inst-1",
             "options" => %{
               "reasoningEffort" => "high",
               "retries" => 2,
               "nested" => %{"flag" => true, "tags" => ["a", nil]}
             }
           }

    assert config.max_concurrent_agents == 4

    assert config.states == %{
             dispatch: ["Todo"],
             in_progress: ["Working"],
             resume: [],
             merging: [],
             hold: [],
             terminal: ["Done"]
           }

    assert {:ok, minimal_model_cfg} =
             Config.from_workflow(
               valid_front_matter(%{
                 "base_ref" => nil,
                 "model_selection" => %{"model" => "claude-opus-4-6", "instanceId" => " camel-inst "}
               })
             )

    assert minimal_model_cfg.base_ref == nil
    assert minimal_model_cfg.model_selection == %{"model" => "claude-opus-4-6", "instanceId" => "camel-inst"}

    assert {:ok, model_only_cfg} =
             Config.from_workflow(valid_front_matter(%{"model_selection" => %{"model" => "gemini-4-carbon"}}))

    assert model_only_cfg.model_selection == %{"model" => "gemini-4-carbon"}
  end

  test "validates t3_project_id, thread_title_prefix, assignees, and matches_assignees?/2" do
    assert {:ok, nil_opts_cfg} =
             Config.from_workflow(
               valid_front_matter(%{"t3_project_id" => nil, "thread_title_prefix" => nil, "assignees" => nil})
             )

    assert nil_opts_cfg.t3_project_id == nil
    assert nil_opts_cfg.thread_title_prefix == nil
    assert nil_opts_cfg.assignees == nil
    assert Config.matches_assignees?(nil_opts_cfg, [])
    assert Config.matches_assignees?(nil_opts_cfg, ["teammate"])

    for valid_prefix <- ["K", "PA", "知", "KOMP_2026-v1", String.duplicate("A", 16)] do
      assert {:ok, prefix_cfg} = Config.from_workflow(valid_front_matter(%{"thread_title_prefix" => valid_prefix}))
      assert prefix_cfg.thread_title_prefix == valid_prefix
    end

    for bad_prefix <- [
          "",
          "  ",
          " K",
          "K ",
          "K 1",
          "K\t1",
          "K\n1",
          "K\u00A01",
          "K#1",
          "K/1",
          "[K]",
          "K[",
          "K]",
          String.duplicate("A", 17),
          123,
          ["K"],
          %{}
        ] do
      assert {:error, :invalid_config, _, %{field: "t3.thread_title_prefix"}} =
               Config.from_workflow(valid_front_matter(%{"thread_title_prefix" => bad_prefix}))
    end

    for bad_t3_pid <- ["", "   ", 123, ["proj-1"], %{}] do
      assert {:error, :invalid_config, _, %{field: "t3.t3_project_id"}} =
               Config.from_workflow(valid_front_matter(%{"t3_project_id" => bad_t3_pid}))
    end

    for bad_assignees <- [
          [],
          "fuyou-lxm",
          123,
          %{},
          [""],
          ["   "],
          [" fuyou-lxm"],
          ["fuyou-lxm "],
          ["two words"],
          ["fuyou\nlxm"],
          ["\u00A0"],
          ["fuyou-lxm", 42],
          [nil]
        ] do
      assert {:error, :invalid_config, _, %{field: "t3.assignees"}} =
               Config.from_workflow(valid_front_matter(%{"assignees" => bad_assignees}))
    end

    assert {:ok, filtered_cfg} =
             Config.from_workflow(valid_front_matter(%{"assignees" => ["fuyou-lxm", "RoadRay1999", "FUYOU-LXM"]}))

    assert filtered_cfg.assignees == ["fuyou-lxm", "RoadRay1999"]
    refute Config.matches_assignees?(filtered_cfg, [])
    refute Config.matches_assignees?(filtered_cfg, ["someone-else"])
    refute Config.matches_assignees?(filtered_cfg, ["   "])
    assert Config.matches_assignees?(filtered_cfg, ["FUYOU-LXM"])
    assert Config.matches_assignees?(filtered_cfg, ["  FUYOU-LXM  "])
    assert Config.matches_assignees?(filtered_cfg, ["someone-else", "roadray1999"])

    assert {:ok, nil_labels_cfg} = Config.from_workflow(valid_front_matter(%{"exclude_labels" => nil}))
    assert nil_labels_cfg.exclude_labels == nil
    refute Config.excluded_by_labels?(nil_labels_cfg, ["triage:follow-up"])

    for bad_labels <- [[], "triage:follow-up", 123, %{}, [""], ["   "], ["ok", 42], [nil]] do
      assert {:error, :invalid_config, _, %{field: "t3.exclude_labels"}} =
               Config.from_workflow(valid_front_matter(%{"exclude_labels" => bad_labels}))
    end

    assert {:ok, labels_cfg} =
             Config.from_workflow(
               valid_front_matter(%{
                 "exclude_labels" => [" triage:follow-up ", "TRIAGE:FOLLOW-UP", "needs decision"]
               })
             )

    assert labels_cfg.exclude_labels == ["triage:follow-up", "needs decision"]
    refute Config.excluded_by_labels?(labels_cfg, [])
    refute Config.excluded_by_labels?(labels_cfg, ["bug", "scope:agent"])
    assert Config.excluded_by_labels?(labels_cfg, ["TRIAGE:FOLLOW-UP"])
    assert Config.excluded_by_labels?(labels_cfg, ["bug", "  Needs Decision  "])
  end

  test "validates base_ref and model_selection edge cases" do
    for bad_base_ref <- ["", "   ", " origin/master", "origin/master ", "origin/my branch", "origin/main\n", 123, %{}] do
      assert {:error, :invalid_config, _, %{field: "t3.base_ref"}} =
               Config.from_workflow(valid_front_matter(%{"base_ref" => bad_base_ref}))
    end

    for bad_ms <- ["gpt-5.4", 123, ["gpt-5.4"]] do
      assert {:error, :invalid_config, _, %{field: "t3.model_selection"}} =
               Config.from_workflow(valid_front_matter(%{"model_selection" => bad_ms}))
    end

    assert {:error, :invalid_config, _, %{field: "t3.model_selection", unknown_keys: ["extra"]}} =
             Config.from_workflow(valid_front_matter(%{"model_selection" => %{"model" => "gpt-5.4", "extra" => 1}}))

    for bad_model <- [nil, "", "   ", 42] do
      assert {:error, :invalid_config, _, %{field: "t3.model_selection.model"}} =
               Config.from_workflow(valid_front_matter(%{"model_selection" => %{"model" => bad_model}}))
    end

    for bad_provider <- ["", "  ", 42] do
      assert {:error, :invalid_config, _, %{field: "t3.model_selection.provider"}} =
               Config.from_workflow(
                 valid_front_matter(%{"model_selection" => %{"model" => "gpt-5.4", "provider" => bad_provider}})
               )
    end

    for bad_inst <- ["", "  ", 42] do
      assert {:error, :invalid_config, _, %{field: "t3.model_selection.instance_id"}} =
               Config.from_workflow(
                 valid_front_matter(%{"model_selection" => %{"model" => "gpt-5.4", "instance_id" => bad_inst}})
               )

      assert {:error, :invalid_config, _, %{field: "t3.model_selection.instanceId"}} =
               Config.from_workflow(
                 valid_front_matter(%{"model_selection" => %{"model" => "gpt-5.4", "instanceId" => bad_inst}})
               )
    end

    assert {:error, :invalid_config, _, %{field: "t3.model_selection"}} =
             Config.from_workflow(
               valid_front_matter(%{
                 "model_selection" => %{"model" => "gpt-5.4", "instance_id" => "a", "instanceId" => "a"}
               })
             )

    for bad_opts <- [
          "high",
          ["a"],
          123,
          ~U[2026-12-09 00:00:00Z],
          %{1 => "a"},
          %{"" => "a"},
          %{" " => "a"},
          %{"nested" => ~U[2026-12-09 00:00:00Z]},
          %{"bad" => {:tuple, 1}}
        ] do
      assert {:error, :invalid_config, _, %{field: "t3.model_selection.options"}} =
               Config.from_workflow(
                 valid_front_matter(%{"model_selection" => %{"model" => "gpt-5.4", "options" => bad_opts}})
               )
    end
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

  test "parses and validates multi-worker pools and exposes worker lookup helpers" do
    assert {:ok, single} = Config.from_workflow(valid_front_matter(%{"max_concurrent_agents" => 4}))
    refute Config.multi_worker?(single)
    assert [%{id: "default", environment_id: nil, max_concurrent_agents: 4}] = Config.effective_workers(single)
    assert Config.worker_by_id(single, nil).id == "default"
    assert Config.worker_by_id(single, "default").id == "default"
    assert Config.worker_by_id(single, "missing") == nil
    assert Config.total_max_concurrent_agents(single) == 4

    fm =
      valid_front_matter(%{
        "t3_project_id" => "proj-local",
        "assignees" => ["fuyou-lxm", "roadray1999"],
        "max_concurrent_agents" => 5,
        "model_selection" => %{"model" => "gemini-4-neon"},
        "workers" => [
          %{
            "id" => "ming"
          },
          %{
            "id" => "kang",
            "environmentId" => "env-kang",
            "t3_project_id" => "proj-kang",
            "max_concurrent_agents" => 2,
            "cli_path" => "/Users/kang/.local/bin/symphony-t3",
            "workflow_path" => "/Users/kang/.config/symphony-t3/poweragent/WORKFLOW.md",
            "model_selection" => %{"provider" => "codex", "model" => "gpt-6.2-sol"}
          }
        ]
      })

    assert {:ok, multi} = Config.from_workflow(fm)
    assert Config.multi_worker?(multi)
    assert Config.total_max_concurrent_agents(multi) == 7

    [ming, kang] = Config.effective_workers(multi)
    assert ming.id == "ming"
    assert ming.environment_id == nil
    assert ming.t3_project_id == "proj-local"
    assert ming.max_concurrent_agents == 5
    assert ming.model_selection == %{"model" => "gemini-4-neon"}

    assert kang.id == "kang"
    assert kang.environment_id == "env-kang"
    assert kang.t3_project_id == "proj-kang"
    assert kang.max_concurrent_agents == 2
    assert kang.cli_path == "/Users/kang/.local/bin/symphony-t3"
    assert kang.workflow_path == "/Users/kang/.config/symphony-t3/poweragent/WORKFLOW.md"
    assert kang.model_selection == %{"provider" => "codex", "model" => "gpt-6.2-sol"}
    assert Config.worker_by_id(multi, "kang") == kang

    assert {:error, :invalid_config, _, %{field: "t3.workers"}} =
             Config.from_workflow(valid_front_matter(%{"workers" => []}))

    assert {:error, :invalid_config, _, %{field: "t3.workers"}} =
             Config.from_workflow(valid_front_matter(%{"workers" => "ming"}))

    assert {:error, :invalid_config, _, %{field: "t3.workers[0]"}} =
             Config.from_workflow(valid_front_matter(%{"workers" => ["ming"]}))

    assert {:error, :invalid_config, _, %{field: "t3.workers[0]", unknown_keys: ["preferred_assignees"]}} =
             Config.from_workflow(
               valid_front_matter(%{"workers" => [%{"id" => "ming", "preferred_assignees" => ["fuyou-lxm"]}]})
             )

    for bad_id <- [nil, "", "bad id", 123] do
      assert {:error, :invalid_config, _, %{field: "t3.workers[0].id"}} =
               Config.from_workflow(valid_front_matter(%{"workers" => [%{"id" => bad_id}]}))
    end

    assert {:error, :invalid_config, _, %{field: "t3.workers[1].id"}} =
             Config.from_workflow(valid_front_matter(%{"workers" => [%{"id" => "ming"}, %{"id" => "MING"}]}))

    assert {:error, :invalid_config, _, %{field: "t3.workers[0]"}} =
             Config.from_workflow(
               valid_front_matter(%{
                 "workers" => [
                   %{"id" => "kang", "environment_id" => "a", "environmentId" => "b", "t3_project_id" => "p"}
                 ]
               })
             )

    assert {:error, :invalid_config, _, %{field: "t3.workers[0].t3_project_id"}} =
             Config.from_workflow(
               valid_front_matter(%{"workers" => [%{"id" => "kang", "environment_id" => "env-kang"}]})
             )

    assert {:error, :invalid_config, _, %{field: "t3.workers[0].max_concurrent_agents"}} =
             Config.from_workflow(valid_front_matter(%{"workers" => [%{"id" => "ming", "max_concurrent_agents" => 0}]}))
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

    assert {:error, :invalid_config, _, %{field: "t3.states.in_progress"}} =
             Config.from_workflow(
               valid_front_matter(%{"states" => %{"dispatch" => ["Todo"], "in_progress" => [], "resume" => ["Rework"]}})
             )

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
