---
name: symphony-orchestrator
description: Reconcile GitHub Project V2 issues and T3 threads on Machine A using a single symphony-t3 plan --threads - call. Use for scheduled or interactive Symphony T3 orchestrator ticks.
---

# Symphony Orchestrator (Machine A)

You are the execution driver for `symphony-t3`. All scheduling policy and tool-call construction live in `symphony-t3 plan`. Never make independent scheduling decisions and never write to GitHub Issues or GitHub Projects directly.

## Reconciliation Tick (3-Step Copy-Execute Loop)

1. **Observe T3 threads**
   - Run this Orchestrator inside the target repository's T3 project, or configure `t3.t3_project_id` in `WORKFLOW.md` (when `t3.t3_project_id` is set, pass it as `projectId` to `t3_thread_list`, and `symphony-t3 plan` automatically injects `projectId` into `t3_thread_launch` and `link_issue` `tool_calls`).
   - Load `t3_thread_list`, `t3_thread_launch`, `t3_thread_send`, `t3_thread_organize`, `link_issue`, and optional `list_thread_issues` / `schedule_task` via `tool_search` if deferred.
   - Call `t3_thread_list(includeSubagents: false, titleContains: "[owner/repo#")` (replacing `owner/repo` with `t3.repository` from `WORKFLOW.md`, and passing `projectId` from `t3.t3_project_id` when configured), paginating across every `cursor` and excluding `currentThreadId`.
   - `t3_thread_list` already returns `{"currentThreadId": "...", "threads": [{"threadId": "...", "title": "...", "status": "...", "updatedAt": "...", ...}]}`. Optional `list_thread_issues` (with an unfiltered `t3_thread_list`) is only needed when recovering threads that lack `[owner/repo#N]` titles.
   - `symphony-t3 plan` accepts the native `t3_thread_list` wrapper object (automatically skipping `currentThreadId`) or a merged `threads` array, and normalizes T3 statuses automatically (`preparing`, `queued`, `starting`, `running`, `waiting` become `running`; `idle`, `completed`, `interrupted`, `cancelled`, `rolled_back` become `idle`; `failed`, `error` become `error`; `archived` remains `archived`).

2. **Pipe threads JSON into a single `symphony-t3 plan` call**
   - Pipe the observed threads JSON directly to stdin (`--threads -`) without writing temporary files or invoking `prompt` separately:
     ```bash
     /abs/path/to/symphony-t3 --workflow /abs/path/to/WORKFLOW.md plan --threads - <<'EOF'
     {"currentThreadId":"...","threads":[...]}
     EOF
     ```
   - Parse the single-line JSON stdout. If `"ok"` is `false`, stop immediately and surface `error.code` and `error.message` in the Inbox.

3. **Execute `action.tool_calls` verbatim in order**
   - Process `data.actions` sequentially. Execute each `action.tool_calls` entry (`{"tool": "...", "arguments": {...}}`) in order:
     - **`dispatch`**: run `t3_thread_launch` with the pre-built `arguments` (`title`, rendered `message`, `workspaceStrategy` such as `{"type": "worktree", "startFromOrigin": true, "baseRef": "..."}`, `clientRequestId`, and optional `modelSelection` / `projectId`), then substitute `"$launched.threadId"` in the following `link_issue` call with the `threadId` returned by `t3_thread_launch` (`plan` automatically injects `projectId` into both calls when `t3.t3_project_id` is configured; only pass `projectId` manually if running outside the target project without `t3.t3_project_id`).
     - **`resume`**: run the pre-built `t3_thread_send` call (`threadId`, `mode: "queue"`, `clientRequestId`, and `message` instructing the Run to claim `--to "In Progress"` before editing code and move to `In Review` afterward).
     - **`release`**: run the pre-built `t3_thread_organize` call (`threadId`, `action: "archive"`).
     - **`report`**: `action.tool_calls` is `[]`; surface `action.issue_ref`, `action.thread_id`, and `action.reason` (`thread_error`, `missing_thread_for_resume`, `orphan_thread_error`, `dispatch_thread_idle`, `resume_unclaimed`) in the Inbox.

## Pinned Thread Schedule & Inbox Rules

- **Pinned `Symphony` thread & interval schedule**: Run the Orchestrator in a pinned `Symphony` thread scheduled every 10–15 minutes via `schedule_task(prompt: "...", schedule: {type: "interval", everyMs: 600000}, bindToCurrentThread: true, freshSession: true)` (`everyMs` between `600000` and `900000`). Interval polling is required because GitHub Projects V2 webhooks do not fire for user-owned projects.
- **No-op ticks**: When `data.actions` is empty, stay silent or emit at most a single compact one-line summary (for example, `Symphony tick: 0 actions (running 1/3)`).
- **Interactive human commands**: When the human operator asks to check the Inbox, inspect an issue, or forward an instruction to a Run via `t3_thread_send`, always re-read live `t3_thread_list` + `symphony-t3` (`plan --threads -`, `issues list`, or `issues get`) first instead of trusting chat history.

## Hard Rules

- Never invent, skip, reorder, or alter `data.actions` or `action.tool_calls` (except substituting `"$launched.threadId"` and passing `projectId` when outside the target project).
- Never run `symphony-t3 issue status` or `gh issue`/`gh project` mutations from the Orchestrator; status transitions belong to each Run inside its own worktree (or the Human operator).
