defmodule SymphonyT3.AssetsTest do
  use ExUnit.Case, async: false

  alias SymphonyT3.Config
  alias SymphonyT3.Core

  test "shipped orchestrator skill and WORKFLOW.poweragent.md parse and render cleanly" do
    skill_path = Path.expand("../priv/agent/skills/symphony-orchestrator/SKILL.md", __DIR__)
    assert {:ok, %{config: skill_meta, prompt_template: skill_body}} = Core.load_workflow(skill_path)
    assert skill_meta["name"] == "symphony-orchestrator"
    assert is_binary(skill_meta["description"]) and skill_meta["description"] != ""
    assert String.contains?(skill_body, "includeSubagents: false")
    assert String.contains?(skill_body, ~s(Do NOT filter by `titleContains: "[owner/repo#"`))
    assert String.contains?(skill_body, "currentThreadId")
    assert String.contains?(skill_body, "`t3.t3_project_id`")
    assert String.contains?(skill_body, "`projectId`")
    assert String.contains?(skill_body, "`t3_thread_list`")
    assert String.contains?(skill_body, "`list_thread_issues`")
    assert String.contains?(skill_body, "`t3_thread_launch`")
    assert String.contains?(skill_body, "`link_issue`")
    assert String.contains?(skill_body, "`t3_thread_update`")
    assert String.contains?(skill_body, ~s(`action: "rename"`))
    assert String.contains?(skill_body, "only after `link_issue` succeeds")
    assert String.contains?(skill_body, "`running`, `waiting` become `running`")
    assert String.contains?(skill_body, "plan --threads -")
    assert String.contains?(skill_body, "`action.tool_calls`")
    assert String.contains?(skill_body, ~s("$launched.threadId"))
    assert String.contains?(skill_body, ~s({"type": "worktree"))
    assert String.contains?(skill_body, ~s(`action: "archive"`))
    assert String.contains?(skill_body, "resume_unclaimed")
    assert String.contains?(skill_body, "binding_conflict")
    assert String.contains?(skill_body, ~s(`createdBy == "user"` / `creationSource == "web"`))
    assert String.contains?(skill_body, "do NOT filter out `settled: true`")
    assert String.contains?(skill_body, "do not skip candidates with empty `issues`")
    assert String.contains?(skill_body, ~s(`group.name == "Symphony"`))
    assert String.contains?(skill_body, "zero or multiple configured-repository issues")
    assert String.contains?(skill_body, "t3.workers")
    assert String.contains?(skill_body, "unavailableWorkers")
    assert String.contains?(skill_body, "t3_environment_links")

    issue_skill_path = Path.expand("../priv/agent/skills/symphony-issue/SKILL.md", __DIR__)
    assert {:ok, %{config: issue_meta, prompt_template: issue_body}} = Core.load_workflow(issue_skill_path)
    assert issue_meta["name"] == "symphony-issue"
    assert is_binary(issue_meta["description"]) and issue_meta["description"] != ""
    assert String.contains?(issue_body, "technical-writing")
    assert String.contains?(issue_body, "unslop")
    assert String.contains?(issue_body, "Template A")
    assert String.contains?(issue_body, "Template B")
    assert String.contains?(issue_body, "triage:follow-up")
    assert String.contains?(issue_body, "t3.assignees")
    assert String.contains?(issue_body, "issue create")
    assert String.contains?(issue_body, "issue enroll")
    assert String.contains?(issue_body, "t3_thread_group")
    assert String.contains?(issue_body, ~s(action: "ungroup"))
    assert String.contains?(issue_body, ~s(name: "Symphony"))
    assert String.contains?(issue_body, "Return a completion handoff in T3")
    assert String.contains?(issue_body, "Next human gate")
    assert String.contains?(issue_body, "提单")
    assert String.contains?(issue_body, "补单")
    assert String.contains?(issue_body, "托管")
    assert String.contains?(issue_body, "Locate the CLI and workflow")
    assert String.contains?(issue_body, "git remote get-url origin")
    assert String.contains?(issue_body, "Never set `--status Todo` in `补单` mode")
    assert String.contains?(issue_body, "addBlockedBy")

    example_path = Path.expand("../priv/agent/templates/WORKFLOW.example.md", __DIR__)
    assert {:ok, %{config: example_fm}} = Core.load_workflow(example_path)
    assert {:ok, example_cfg} = Config.from_workflow(example_fm)
    assert example_cfg.repository == "your-org/your-repo"
    assert example_cfg.base_ref == "origin/main"
    assert example_cfg.max_concurrent_agents == 2
    assert example_cfg.states.dispatch == ["Todo"]
    assert example_cfg.states.in_progress == ["In Progress"]
    assert example_cfg.states.resume == ["Rework"]
    assert example_cfg.states.hold == ["In Review"]
    assert example_cfg.states.terminal == ["Done"]

    assert {:ok, example_rendered} =
             Core.render_prompt(
               %{
                 id: "I_1",
                 number: 1,
                 ref: "your-org/your-repo#1",
                 identifier: "your-org/your-repo#1",
                 title: "Example task",
                 description: "Example body",
                 state: "Todo",
                 url: "https://github.com/your-org/your-repo/issues/1",
                 labels: [],
                 project_item_id: "PVTI_1",
                 issue_state: "OPEN",
                 state_reason: nil,
                 created_at: "2026-12-09T00:00:00Z",
                 updated_at: "2026-12-09T01:00:00Z"
               },
               attempt: 1
             )

    assert String.contains?(example_rendered, "https://github.com/your-org/your-repo/issues/1")
    assert String.contains?(example_rendered, "symphony-t3 --workflow")

    assert String.contains?(
             skill_body,
             ~s[schedule_task(prompt: "...", schedule: {type: "interval", everyMs: 600000}, bindToCurrentThread: true, freshSession: true)]
           )

    template_path = Path.expand("../priv/agent/templates/WORKFLOW.poweragent.md", __DIR__)
    raw_template = File.read!(template_path)
    assert String.contains?(raw_template, "# t3_project_id: <target-code-project-id>")
    assert String.contains?(raw_template, "# thread_title_prefix: K")
    assert String.contains?(raw_template, "# assignees: [fuyou-lxm, roadray1999]")
    assert String.contains?(raw_template, "KOMP")
    assert {:ok, %{config: front_matter}} = Core.load_workflow(template_path)
    assert {:ok, config} = Config.from_workflow(front_matter)
    assert config.repository == "fuyou-lxm/PowerAgent"
    assert config.t3_project_id == nil
    assert config.thread_title_prefix == nil
    assert config.assignees == nil
    assert config.exclude_labels == ["triage:follow-up", "triage:needs-info", "triage:needs-decision"]
    assert config.base_ref == "origin/master"
    assert config.model_selection == nil
    assert config.max_concurrent_agents == 3
    assert config.states.dispatch == ["Todo"]
    assert config.states.in_progress == ["In Progress"]
    assert config.states.resume == ["Rework"]
    assert config.states.hold == ["In Review", "Test"]
    assert config.states.terminal == ["Done"]

    issue = %{
      id: "I_9",
      number: 9,
      ref: "fuyou-lxm/PowerAgent#9",
      identifier: "fuyou-lxm/PowerAgent#9",
      title: "Add V3 planner",
      description: "Implement deterministic plan",
      state: "Todo",
      url: "https://github.com/fuyou-lxm/PowerAgent/issues/9",
      labels: ["feature"],
      project_item_id: "PVTI_9",
      issue_state: "OPEN",
      state_reason: nil,
      created_at: "2026-12-09T00:00:00Z",
      updated_at: "2026-12-09T01:00:00Z"
    }

    assert {:ok, rendered} = Core.render_prompt(issue, attempt: 2)

    for section <- ["BRIEF FOR:", "ROLE", "GOAL", "CONTEXT", "DONE WHEN", "DO NOT", "RETURN"] do
      assert String.contains?(rendered, section)
    end

    assert String.contains?(rendered, ".agents/skills/lead/SKILL.md")
    assert String.contains?(rendered, "https://github.com/fuyou-lxm/PowerAgent/issues/9")
    assert String.contains?(rendered, "Backlog -> Todo")
    assert String.contains?(rendered, "Arbiter")
    refute String.contains?(rendered, "Arbiter has no fallback")
    assert String.contains?(rendered, "Never switch models to overturn a verdict")
    assert String.contains?(rendered, "Escalate high risk")
    assert String.contains?(rendered, "fresh independent Reviewer")
    assert String.contains?(rendered, "scripts/poweragent-budget.mjs prepare and review")
    assert String.contains?(rendered, "Shadow EXTEND grants zero rounds")
    assert String.contains?(rendered, "No Carbon fallback for budget opinions")

    assert String.contains?(
             rendered,
             "codex/gpt-6.3-astra @high -> codex/gpt-6.2-astra @high -> antigravity/gemini-4-carbon @high"
           )

    target = %{
      "providerInstanceId" => "codex",
      "model" => "gpt-6.3-astra",
      "options" => %{"reasoningEffort" => "high"}
    }

    for {name, role} <- [{"Arbiter", "research"}, {"Reviewer", "review"}] do
      [_, raw] = Regex.run(~r/^- #{name} dispatch: `(.+)`$/m, rendered)
      assert %{"role" => ^role, "target" => ^target, "isolation" => "shared"} = Jason.decode!(raw)
    end

    assert [[raw_fallback]] =
             Regex.scan(~r/^- Arbiter fallback: `(.+)`$/m, rendered, capture: :all_but_first)

    assert Jason.decode!(raw_fallback) == %{
             "role" => "research",
             "isolation" => "shared",
             "target" => %{
               "providerInstanceId" => "antigravity",
               "model" => "gemini-4-carbon",
               "options" => %{"thought_level" => "high"}
             }
           }

    assert String.contains?(
             rendered,
             "`Backlog`, `Todo`, `In Progress`, `In Review`, `Merging`, `Test`, `Rework`, `Done`"
           )

    assert String.contains?(rendered, "In Review -> In Progress")
    assert String.contains?(rendered, "Initial delivery (`Todo -> In Review`) allows 4 rounds")
    assert String.contains?(rendered, "`origin/master` merge-conflict sync allows 2 independent rounds")
    assert String.contains?(rendered, "Each post-merge regression (`Test -> Rework`) allows 3 rounds")
    assert String.contains?(rendered, "hard cap of 10 rounds")
    assert String.contains?(rendered, "when they leave no business code changes")
    assert String.contains?(rendered, "2 consecutive infrastructure interruptions")
    assert String.contains?(rendered, "stage or total round limit")
    assert String.contains?(rendered, "verification passes and review reports `0 P1`")
    assert String.contains?(rendered, "Do not add rounds solely for `P2/P3`")
    assert String.contains?(rendered, "After 2 review repair rounds")
    assert String.contains?(rendered, "first use `power-deliver`")
    assert String.contains?(rendered, "[REVIEW-DISPUTE]")
    assert String.contains?(rendered, "Then pause in `In Review` for human resolution")

    assert String.contains?(
             rendered,
             "Do not prepare a merge candidate or write a `t3-merging:v1` marker until the dispute is resolved"
           )

    assert String.contains?(rendered, "eligible ready PR with no unresolved review dispute")
    assert String.contains?(rendered, ~s(guarded `--from "In Review"`))
    assert String.contains?(rendered, "target repository's `TEAM.md` and Lead skill")
    refute rendered =~ ~r/\bsix[- ]round/
    assert String.contains?(rendered, "BLOCKED")
    assert String.contains?(rendered, "Automated transitions stop at `Test`")
    assert String.contains?(rendered, "Do NOT transition any issue to `Done`")
    assert String.contains?(rendered, "Test -> Done")
    assert String.contains?(rendered, "gh project item-edit")
    assert String.contains?(rendered, "machine-profile.md")
    assert String.contains?(rendered, "symphony-t3")
  end

  test "install.sh installs wrapper, symlinks skills into detected homes, and preserves existing sample workflow" do
    tmp = Path.join(System.tmp_dir!(), "t3-install-test-#{System.unique_integer([:positive])}")
    fake_home = Path.join(tmp, "home")
    bin_dir = Path.join(fake_home, ".local/bin")
    config_dir = Path.join(fake_home, ".config/symphony-t3")
    File.mkdir_p!(Path.join(fake_home, ".claude"))
    File.mkdir_p!(Path.join(fake_home, ".codex"))
    File.mkdir_p!(Path.join(fake_home, ".gemini"))
    File.mkdir_p!(Path.join(fake_home, ".t3/userdata/providers/antigravity/inst1/config"))
    on_exit(fn -> File.rm_rf!(tmp) end)

    installer = Path.expand("../scripts/install.sh", __DIR__)
    t3_dir = Path.expand("..", __DIR__)

    {out1, 0} =
      System.cmd(installer, ["--skip-build", "--bin-dir", bin_dir, "--config-dir", config_dir],
        env: [{"HOME", fake_home}]
      )

    assert String.contains?(out1, "Installation complete.")
    wrapper = Path.join(bin_dir, "symphony-t3")
    assert File.regular?(wrapper)
    assert String.contains?(File.read!(wrapper), "#{t3_dir}/symphony-t3")

    for dir <- [
          Path.join(fake_home, ".agents/skills"),
          Path.join(fake_home, ".claude/skills"),
          Path.join(fake_home, ".codex/skills"),
          Path.join(fake_home, ".gemini/config/skills"),
          Path.join(fake_home, ".t3/userdata/providers/antigravity/inst1/config/skills")
        ],
        skill <- ["symphony-orchestrator", "symphony-issue"] do
      link_path = Path.join(dir, skill)
      assert {:ok, target} = File.read_link(link_path)
      assert target == Path.join([t3_dir, "priv/agent/skills", skill])
    end

    sample_path = Path.join(config_dir, "WORKFLOW.example.md")
    assert File.regular?(sample_path)
    File.write!(sample_path, "custom-content")

    {out2, 0} =
      System.cmd(installer, ["--skip-build", "--bin-dir", bin_dir, "--config-dir", config_dir],
        env: [{"HOME", fake_home}]
      )

    assert String.contains?(out2, "Kept existing sample workflow")
    assert File.read!(sample_path) == "custom-content"
  end
end
