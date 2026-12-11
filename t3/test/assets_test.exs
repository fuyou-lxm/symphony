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
    assert String.contains?(rendered, "In Review -> Test")
    assert String.contains?(rendered, "Test -> Done")
    assert String.contains?(rendered, "gh project item-edit")
    assert String.contains?(rendered, "machine-profile.md")
    assert String.contains?(rendered, "symphony-t3")
  end
end
