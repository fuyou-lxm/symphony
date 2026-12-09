defmodule SymphonyT3.AssetsTest do
  use ExUnit.Case, async: false

  alias SymphonyT3.Config
  alias SymphonyT3.Core

  test "shipped orchestrator skill and WORKFLOW.poweragent.md parse and render cleanly" do
    skill_path = Path.expand("../priv/agent/skills/symphony-orchestrator/SKILL.md", __DIR__)
    assert File.regular?(skill_path)

    template_path = Path.expand("../priv/agent/templates/WORKFLOW.poweragent.md", __DIR__)
    assert {:ok, %{config: front_matter}} = Core.load_workflow(template_path)
    assert {:ok, config} = Config.from_workflow(front_matter)
    assert config.max_concurrent_agents == 3
    assert config.states.dispatch == ["Todo"]
    assert config.states.in_progress == ["In Progress"]
    assert config.states.resume == ["Rework"]
    assert config.states.hold == ["In Review", "Test"]
    assert config.states.terminal == ["Done"]

    issue = %{
      id: "I_9",
      number: 9,
      ref: "PowerAgentOrg/PowerAgent#9",
      identifier: "PowerAgentOrg/PowerAgent#9",
      title: "Add V3 planner",
      description: "Implement deterministic plan",
      state: "Todo",
      url: "https://github.com/PowerAgentOrg/PowerAgent/issues/9",
      labels: ["feature"],
      project_item_id: "PVTI_9",
      issue_state: "OPEN",
      state_reason: nil,
      created_at: "2026-12-09T00:00:00Z",
      updated_at: "2026-12-09T01:00:00Z"
    }

    assert {:ok, rendered} = Core.render_prompt(issue, attempt: 2)
    assert String.contains?(rendered, ".agents/skills/lead/SKILL.md")
    assert String.contains?(rendered, "https://github.com/PowerAgentOrg/PowerAgent/issues/9")
    assert String.contains?(rendered, "symphony-t3")
  end
end
