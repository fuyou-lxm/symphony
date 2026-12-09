---
t3:
  repository: PowerAgentOrg/PowerAgent
  project_id: PVT_kwDOExamplePowerAgent
  status_field: Status
  max_concurrent_agents: 3
  states:
    dispatch:
      - Todo
    in_progress:
      - In Progress
    resume:
      - Rework
    hold:
      - In Review
      - Test
    terminal:
      - Done
---
You are assigned to resolve GitHub Issue `{{ issue.identifier }}`: {{ issue.title }}
Issue URL: {{ issue.url }}
Current Project Status: `{{ issue.state }}`
{% if attempt %}Retry Attempt: {{ attempt }}
{% endif %}
## Issue Description

{{ issue.description }}

## Execution Protocol

1. Immediately claim the issue on the GitHub Project board before editing code:
   ```bash
   symphony-t3 --workflow WORKFLOW.md issue status "{{ issue.identifier }}" --from "{{ issue.state }}" --to "In Progress"
   ```
   If this command exits with code `3` (`state_conflict`) or `5` (`issue_closed`), stop immediately and report the conflict.

2. Read and execute `.agents/skills/lead/SKILL.md` end-to-end for `{{ issue.url }}` inside this isolated worktree.

3. Once implementation, verification, and pull request checks are ready for review, transition the issue to `In Review`:
   ```bash
   symphony-t3 --workflow WORKFLOW.md issue status "{{ issue.identifier }}" --from "In Progress" --to "In Review"
   ```

4. Never transition an issue directly to `Done` unless explicitly authorized by repository workflow policy.
