---
t3:
  repository: fuyou-lxm/PowerAgent
  project_id: PVT_kwDOExamplePowerAgent
  status_field: Status
  # t3_project_id: <target-code-project-id>
  # thread_title_prefix: K
  # assignees: [fuyou-lxm, roadray1999]
  exclude_labels:
    - triage:follow-up
    - triage:needs-info
    - triage:needs-decision
  base_ref: origin/master # target code repository default branch (e.g., KOMP uses origin/master)
  # model_selection:
  #   provider: codex
  #   model: gpt-5.4
  #   # instance_id: default
  #   options:
  #     reasoningEffort: high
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
BRIEF FOR: `{{ issue.identifier }}` — {{ issue.title }}

ROLE
Lead agent for `{{ issue.identifier }}`, executing `.agents/skills/lead/SKILL.md` end-to-end inside this isolated T3 worktree.

GOAL
Deliver and verify a review-ready resolution for GitHub Issue `{{ issue.identifier }}` ({{ issue.url }}), keeping GitHub Project V2 `Status` synchronized exclusively through `symphony-t3 issue status`.

CONTEXT
- Issue: `{{ issue.identifier }}` — {{ issue.title }}
- Issue URL: {{ issue.url }}
- Observed Project Status at launch: `{{ issue.state }}`
{% if attempt %}- Retry Attempt: {{ attempt }}
{% endif %}- Machine A CLI: replace `/abs/path/to/symphony-t3` and `/abs/path/to/WORKFLOW.md` with the Machine A paths (or invoke `symphony-t3` from `PATH` once `WORKFLOW.md` lives in the target repository).
- Local PowerAgent profile: do NOT configure `dispatcher` in PowerAgent's `machine-profile.md` when Symphony T3 drives scheduling; rely on PowerAgent's no-local-Dispatcher fallback.
- State ownership split:
  - `Backlog -> Todo`: Human on Project board.
  - `Todo / Rework -> In Progress` and `In Progress -> In Review`: Run (Lead) via `symphony-t3 issue status`.
  - `In Review -> Test` (after merge verification) and `Test -> Done` / issue close: Lead (following PowerAgent's no-local-Dispatcher fallback when `dispatcher` is not configured in `machine-profile.md`) or Human, via `symphony-t3 issue status` or Project board.

### Issue Description

{{ issue.description }}

### Execution Protocol

1. Claim `In Progress` before editing any code (both on initial `Todo` dispatch and on `Rework` resume):
   ```bash
   /abs/path/to/symphony-t3 --workflow /abs/path/to/WORKFLOW.md issue status "{{ issue.identifier }}" --from "{{ issue.state }}" --to "In Progress"
   ```
   If this command exits with code `3` (`state_conflict`) or `5` (`issue_closed` / `transition_not_allowed`), stop immediately and report the conflict in T3.
2. Read and execute `.agents/skills/lead/SKILL.md` end-to-end for `{{ issue.url }}` inside this isolated worktree. Keep approvals and feedback in T3 rather than GitHub Issue comments.
3. Once implementation, verification, and pull request checks are ready for review, transition the issue to `In Review`:
   ```bash
   /abs/path/to/symphony-t3 --workflow /abs/path/to/WORKFLOW.md issue status "{{ issue.identifier }}" --from "In Progress" --to "In Review"
   ```
4. After human approval and merge verification (following PowerAgent's no-local-Dispatcher fallback when `dispatcher` is not configured in `machine-profile.md`), advance `In Review -> Test` and, once post-merge verification passes, `Test -> Done` via `symphony-t3 issue status` (or hand off to the Human when manual testing is required).

DONE WHEN
- `{{ issue.identifier }}` was claimed into `In Progress` via `symphony-t3 issue status` before editing code.
- Implementation, automated verification, and pull request checks required by `.agents/skills/lead/SKILL.md` pass.
- Project `Status` is transitioned to `In Review` via `symphony-t3 issue status` (and only advanced to `Test` or `Done` after merge verification and post-merge test gates or explicit human direction in T3).

DO NOT
- Do NOT run `gh project item-edit` or mutate GitHub Project V2 fields directly; always use `symphony-t3 issue status`.
- Do NOT configure `dispatcher` in PowerAgent's `machine-profile.md`.
- Do NOT use GitHub Issue comments for approvals or review feedback; keep human-in-the-loop interaction in T3.
- Do NOT edit code if `symphony-t3 issue status` exits with code `3` or `5`, and do NOT move an issue directly to `Done` without merge/test verification or explicit human authorization in T3.

RETURN
Concise status handoff in T3 including:
- Issue reference (`{{ issue.identifier }}`) and current Project `Status`
- Pull request URL, branch name, and head commit SHA
- Verification results and any open human review or post-merge test gate
