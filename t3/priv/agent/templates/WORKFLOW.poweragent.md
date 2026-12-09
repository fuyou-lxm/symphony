---
t3:
  repository: fuyou-lxm/PowerAgent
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

Replace `/abs/path/to/symphony-t3` and `/abs/path/to/WORKFLOW.md` with the Machine A paths (or put `symphony-t3` on `PATH` once `WORKFLOW.md` lives in the target repository).

1. Claim the issue on the GitHub Project board before editing code (both on initial `Todo` dispatch and on `Rework` resume):
   ```bash
   /abs/path/to/symphony-t3 --workflow /abs/path/to/WORKFLOW.md issue status "{{ issue.identifier }}" --from "{{ issue.state }}" --to "In Progress"
   ```
   If this command exits with code `3` (`state_conflict`) or `5` (`issue_closed`), stop immediately and report the conflict in T3.

2. Read and execute `.agents/skills/lead/SKILL.md` end-to-end for `{{ issue.url }}` inside this isolated worktree. Keep approvals and feedback in T3 rather than GitHub Issue comments.

3. Once implementation, verification, and pull request checks are ready for review, move the issue to `In Review`:
   ```bash
   /abs/path/to/symphony-t3 --workflow /abs/path/to/WORKFLOW.md issue status "{{ issue.identifier }}" --from "In Progress" --to "In Review"
   ```

4. Never move an issue directly to `Done` unless explicitly authorized by the human operator in T3.
