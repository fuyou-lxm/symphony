---
t3:
  repository: your-org/your-repo
  project_id: PVT_kwDOExampleProject
  status_field: Status
  # Optional: exact GraphQL ProjectV2SingleSelectField ID from `symphony-t3 doctor`
  # status_field_id: PVTSSF_...
  # Optional: target T3 Code projectId when running Orchestrator from a separate Ops project
  # t3_project_id: <target-code-project-id>
  # Optional: compact thread title prefix, e.g. "P" -> "P-81 · ..." (omit for "#81 · ...")
  # thread_title_prefix: P
  # Optional: filter dispatch/resume by GitHub assignee logins.
  # REQUIRED when multiple teammates run Symphony against the same GitHub Project V2 board
  # (each teammate MUST configure disjoint logins to prevent duplicate dispatches).
  # assignees: [your-github-login]
  # Optional: never dispatch Todo issues that carry any of these labels (case-insensitive)
  # exclude_labels: [triage:follow-up, triage:needs-info, triage:needs-decision]
  base_ref: origin/main
  # Optional: pin the model used for newly launched Lead threads (omit to inherit Orchestrator model)
  # model_selection:
  #   provider: antigravity
  #   instance_id: antigravity
  #   model: gemini-4-neon
  #   options:
  #     thought_level: high
  max_concurrent_agents: 2
  # Optional: multi-machine worker pool orchestrated by one Machine A Symphony thread.
  # Assignees (`t3.assignees`) act purely as the intake/scan filter; workers are a decoupled execution pool
  # balanced by lowest WIP utilization (`used / max_concurrent_agents`, where WIP = In Progress union running).
  # workers:
  #   - id: primary
  #     t3_project_id: <local-t3-project-id>
  #     max_concurrent_agents: 5
  #   - id: remote-mac
  #     environment_id: <linked-environment-id>
  #     t3_project_id: <remote-t3-project-id>
  #     max_concurrent_agents: 2
  #     cli_path: /Users/teammate/.local/bin/symphony-t3
  #     workflow_path: /Users/teammate/.config/symphony-t3/your-project/WORKFLOW.md
  states:
    dispatch:
      - Todo
    in_progress:
      - In Progress
    resume:
      - Rework
    hold:
      - In Review
    terminal:
      - Done
---
BRIEF FOR: `{{ issue.identifier }}` — {{ issue.title }}

ROLE
Engineering lead for `{{ issue.identifier }}` working inside this isolated T3 worktree.

GOAL
Deliver and verify a review-ready solution for GitHub Issue `{{ issue.identifier }}` ({{ issue.url }}), keeping GitHub Project V2 `Status` synchronized exclusively through `symphony-t3 issue status`.

CONTEXT
- Issue: `{{ issue.identifier }}` — {{ issue.title }}
- Issue URL: {{ issue.url }}
- Observed Project Status at launch: `{{ issue.state }}`
{% if attempt %}- Retry Attempt: {{ attempt }}
{% endif %}- State ownership split:
  - `Backlog -> Todo`: Human on Project board.
  - `Todo / Rework -> In Progress` and `In Progress -> In Review`: Run via `symphony-t3 issue status`.
  - `In Review -> Done` / `Test -> Done` / issue close: Human only (automated transitions stop at `states.hold`; Symphony archives the thread once the Human moves the issue to `Done` or closes it).

### Issue Description

{{ issue.description }}

### Execution Protocol

1. Claim `In Progress` before editing any code (both on initial `Todo` dispatch and on `Rework` resume):
   ```bash
   symphony-t3 --workflow /abs/path/to/WORKFLOW.md issue status "{{ issue.identifier }}" --from "{{ issue.state }}" --to "In Progress"
   ```
   If this command exits with code `3` (`state_conflict`) or `5` (`issue_closed` / `transition_not_allowed`), stop immediately and report the conflict in T3.
2. Implement the smallest change that satisfies the acceptance criteria in this isolated worktree, run the repository's tests and linters, and open a pull request linked to `{{ issue.identifier }}`.
3. Once implementation, tests, and pull request checks are ready for review, transition the issue to `In Review`:
   ```bash
   symphony-t3 --workflow /abs/path/to/WORKFLOW.md issue status "{{ issue.identifier }}" --from "In Progress" --to "In Review"
   ```

DONE WHEN
- `{{ issue.identifier }}` was claimed into `In Progress` via `symphony-t3 issue status` before editing code.
- Automated verification and pull request checks pass.
- Project `Status` is transitioned to `In Review` via `symphony-t3 issue status`.

DO NOT
- Do NOT run `gh project item-edit` or mutate GitHub Project V2 fields directly; always use `symphony-t3 issue status`.
- Do NOT edit code if `symphony-t3 issue status` exits with code `3` or `5`.
- Do NOT transition any issue to `Done` (`symphony-t3 issue status` blocks transitions into `states.terminal`) and do NOT close GitHub Issues.

RETURN
Concise status handoff in T3 including:
- Issue reference (`{{ issue.identifier }}`) and current Project `Status`
- Pull request URL (if created), branch name, and head commit SHA
- Verification results and any open human review or post-merge gate
