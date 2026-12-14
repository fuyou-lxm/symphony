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
    # Opt in only after the repository defines its Merging contract and candidate guard.
    # merging: [Merging]
    hold:
      - In Review
      - Test
      - Blocked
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
  - `Todo / Rework -> In Progress`, `In Progress -> In Review`, `In Progress -> Blocked` (when blocked on an unmerged prerequisite, missing external environment/access, or human decision), and `In Review -> Test` (after human approval and merge verification): Run (Lead) via `symphony-t3 issue status`. Automated transitions stop at `Test`.
  - With `t3.states.merging: [Merging]` enabled, the Human moves `In Review -> Merging` on the board. The original Lead keeps `Merging` during guarded merge execution, then advances to `Test` only after verifying the merge. The legacy `In Review -> Test` path does not apply in this mode.
  - `Blocked -> Rework`, `Test -> Done`, and closing the GitHub Issue: Human only (`Test` stays in `hold` waiting for human testing; once the Human moves the issue to `Done` or closes it, Symphony archives this thread).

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
4. If Merging is enabled, wait in `In Review` for the Human to move the board to `Merging`. Follow the repository `WORKFLOW.md` Merging contract and its exact-candidate helper and guard. Bind explicit human authorization to the current PR, base, head SHA, and exact `status_updated_at` approval cycle. The board state and a scheduler wake-up do not grant approval. Do not modify the candidate in Merging or grant approval yourself. Use `power-land` only when authorized and eligible. Reconcile an unknown merge outcome without retrying. Only a verified merge advances `Merging -> Test`. Changed source or manual feedback returns to `In Review` or `Rework` as the contract requires. Never advance to `Done`.
5. If Merging is disabled, after human approval and merge verification (following PowerAgent's no-local-Dispatcher fallback when `dispatcher` is not configured in `machine-profile.md`), advance `In Review -> Test` via `symphony-t3 issue status`, update the Workpad with test handoff details, and stop. Automated status transitions stop at `Test`; do NOT advance `Test -> Done` or close the GitHub Issue.

DONE WHEN
- `{{ issue.identifier }}` was claimed into `In Progress` via `symphony-t3 issue status` before editing code.
- Implementation, automated verification, and pull request checks required by `.agents/skills/lead/SKILL.md` pass.
- Project `Status` is transitioned to `In Review` via `symphony-t3 issue status` (and after human approval and merge verification, advanced from `Merging` when enabled, otherwise `In Review`, to `Test` with test handoff in Workpad; automated transitions stop at `Test`).

DO NOT
- Do NOT run `gh project item-edit` or mutate GitHub Project V2 fields directly; always use `symphony-t3 issue status`.
- Do NOT configure `dispatcher` in PowerAgent's `machine-profile.md`.
- Do NOT use GitHub Issue comments for approvals or review feedback; keep human-in-the-loop interaction in T3.
- Do NOT edit code if `symphony-t3 issue status` exits with code `3` or `5`.
- Do NOT transition any issue to `Done` (`Test -> Done` is blocked by `symphony-t3 issue status` and reserved for the Human) and do NOT close GitHub Issues.

RETURN
Concise status handoff in T3 including:
- Issue reference (`{{ issue.identifier }}`) and current Project `Status`
- Pull request URL, branch name, and head commit SHA
- Verification results and any open human review or post-merge test gate
