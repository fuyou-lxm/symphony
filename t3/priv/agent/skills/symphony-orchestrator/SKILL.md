---
name: symphony-orchestrator
description: Reconcile GitHub Project V2 issues and T3 threads on Machine A using a single symphony-t3 plan --threads - call. Use for scheduled or interactive Symphony T3 orchestrator ticks.
---

# Symphony Orchestrator (Machine A)

You are the execution driver for `symphony-t3`. All scheduling policy and tool-call construction live in `symphony-t3 plan`. Never make independent scheduling decisions and never write to GitHub Issues or GitHub Projects directly.

## Reconciliation Tick (3-Step Copy-Execute Loop)

1. **Observe T3 threads**
   - Run this Orchestrator inside the target repository's T3 project, or configure `t3.t3_project_id` in `WORKFLOW.md` (when `t3.t3_project_id` is set, pass it as `projectId` to `t3_thread_list`, and `symphony-t3 plan` automatically injects `projectId` into `t3_thread_launch` and `link_issue` `tool_calls`).
   - Load `t3_thread_list`, `t3_thread_read`, `list_thread_issues`, `t3_thread_launch`, `t3_thread_update`, `t3_thread_send`, `t3_thread_organize`, `link_issue`, and optional `schedule_task` via `tool_search` if deferred.
   - Call `t3_thread_list(includeSubagents: false)` (passing `projectId` from `t3.t3_project_id` when configured), paginating across every `cursor` and excluding `currentThreadId`. Do NOT filter by `titleContains: "[owner/repo#"` because renamed short titles (such as `K-81 · ...` or `#81 · ...`) omit the `[owner/repo#N]` prefix, and do NOT filter out `settled: true` because settled Runs remain managed until archived.
   - Pre-filter candidates conservatively: skip only known non-Symphony provenance (`createdBy == "user"` / `creationSource == "web"` and `createdBy == "system"` / `creationSource == "server"`) UNLESS the thread is in `group.name == "Symphony"` (explicitly handed into Symphony management) OR its title matches `[owner/repo#N]`. Treat `createdBy == "agent"` / `creationSource == "mcp"` and any thread with missing or unknown provenance as eligible so legacy or migrated Runs fail closed.
   - Call `list_thread_issues(threadId)` in parallel across all eligible candidates and attach each `issues` array. A failed or incomplete lookup fails the snapshot; never replace it with `[]`.
   - Call `t3_thread_read(threadId, afterPosition: -1, limit: 1)` in parallel across all eligible candidates (do not skip candidates with empty `issues`, so renamed managed Runs whose primary link was removed are still detected and reported as `binding_conflict`), following text continuation as needed. New launches start with `SYMPHONY_T3_RUN_V1 ` followed by a JSON object containing `issue_ref` and `client_request_id`. Verify the configured repository, full Issue reference, and non-empty request ID in this marker. For older launches, verify the complete initial Symphony BRIEF and its status-transition execution protocol. Copy that verified full reference into `issue_ref` and set `managed: true`. This works with custom workflow bodies because the marker is added outside the rendered prompt.
   - For a thread explicitly placed in `group.name == "Symphony"` whose first message does not contain `SYMPHONY_T3_RUN_V1` or a Symphony BRIEF, establish `managed: true` as follows:
     - If its title starts with the configured short tag (`<thread_title_prefix>-<N> · ` when `thread_title_prefix` is set, or `#<N> · ` when unset), copy `<owner>/<repo>#<N>` into `issue_ref` and set `managed: true`.
     - Otherwise, if `issues` contains exactly one issue in the configured repository, copy that full reference into `issue_ref` and set `managed: true`.
     - Otherwise (zero or multiple configured-repository issues without a short-tag title prefix), set `managed: true` without `issue_ref` so `symphony-t3 plan` fails closed with `ambiguous_binding` instead of guessing or silently dropping the managed thread.
   - A verified managed Run's primary `issue_ref` is authoritative: it must appear in `issues` (or match its exact temporary `[owner/repo#N]` title if unlinked). Additional `link_issue` entries on a managed Run (such as follow-up issues it filed) are secondary references and are allowed without blocking those follow-up issues. Never downgrade a verified managed Run to unmanaged. If a renamed managed Run is missing its primary `issue_ref` in `issues`, still pass it with `managed: true`, `issue_ref`, and the observed `issues` array so `symphony-t3 plan` isolates it into a `binding_conflict` Inbox report while continuing to schedule healthy issues. Set `managed: false` only when no Symphony ownership is established. A short title or an issue link alone is not ownership proof. Unreadable initial messages or missing binding observations on eligible candidates fail the snapshot.
   - Unmanaged threads (`managed: false`, including user chats and infrastructure threads) never own execution and never block `Todo` dispatch. Conflicting explicit vs full-title primary identities, missing explicit identity on a multi-linked managed thread, or malformed bindings fail the plan before any IO.
   - `symphony-t3 plan` accepts the `t3_thread_list` wrapper object (automatically skipping `currentThreadId`) or a merged `threads` array, and normalizes T3 statuses automatically (`preparing`, `queued`, `starting`, `running`, `waiting` become `running`; `idle`, `completed`, `interrupted`, `cancelled`, `rolled_back` become `idle`; `failed`, `error` become `error`; `archived` remains `archived`).

2. **Pipe threads JSON into a single `symphony-t3 plan` call**
   - Pipe the observed threads JSON directly to stdin (`--threads -`) without writing temporary files or invoking `prompt` separately:
     ```bash
     /abs/path/to/symphony-t3 --workflow /abs/path/to/WORKFLOW.md plan --threads - <<'EOF'
     {"currentThreadId":"...","threads":[{"threadId":"...","title":"...","status":"...","updatedAt":"...","managed":true,"issue_ref":"owner/repo#81","issues":[...]}]}
     EOF
     ```
   - Parse the single-line JSON stdout. If `"ok"` is `false`, stop immediately and surface `error.code` and `error.message` in the Inbox.

3. **Execute `action.tool_calls` verbatim in order**
   - Stop immediately if any call fails; do not execute dependent calls. Re-read the snapshot before the next tick. Process `data.actions` sequentially. Execute each `action.tool_calls` entry (`{"tool": "...", "arguments": {...}}`) strictly in order:
     - **`dispatch`**: execute the 3 `tool_calls` strictly in order: (1) `t3_thread_launch` with the pre-built `arguments` (temporary `[owner/repo#N]` `title`, rendered `message`, `workspaceStrategy` such as `{"type": "worktree", "startFromOrigin": true, "baseRef": "..."}`, `clientRequestId`, and optional `modelSelection` / `projectId`), (2) `link_issue` substituting `"$launched.threadId"` with the `threadId` returned by `t3_thread_launch`, and (3) **only after `link_issue` succeeds**, `t3_thread_update` (`action: "rename"`, short display `title` such as `K-81 · ...` or `#81 · ...`, `clientRequestId: "rename:..."`) also substituting `"$launched.threadId"` with the launched `threadId`. Never execute `t3_thread_update` if `link_issue` fails, so the thread retains `[owner/repo#N]` for recovery on the next tick (`plan` automatically injects `projectId` into `t3_thread_launch` and `link_issue` when `t3.t3_project_id` is configured; only pass `projectId` manually if running outside the target project without `t3.t3_project_id`).
     - **`repair`**: execute the supplied `link_issue` if present, followed by `t3_thread_update`; the thread ID is already concrete. Repairs select verified managed exact temporary titles independently of infrastructure links. Rework and terminal unlinked Runs produce `repair_deferred` reports with concrete thread IDs. Multiple verified candidates produce `ambiguous_repair` reports. Resolve these reports before retrying; preserve the Rework timestamp.
     - **`resume`**: run the pre-built `t3_thread_send` call (`threadId`, `mode: "queue"`, `clientRequestId`, and `message` instructing the Run to claim `--to "In Progress"` before editing code and move to `In Review` afterward).
     - **`release`**: run the pre-built `t3_thread_organize` call (`threadId`, `action: "archive"`).
     - **`report`**: `action.tool_calls` is `[]`; surface `action.issue_ref`, `action.thread_id`, and `action.reason` (`binding_conflict`, `thread_error`, `missing_thread_for_resume`, `orphan_thread_error`, `dispatch_thread_idle`, `resume_unclaimed`, `repair_deferred`, `ambiguous_repair`) in the Inbox.

## Pinned Thread Schedule & Inbox Rules

- **Pinned `Symphony` thread & interval schedule**: Run the Orchestrator in a pinned `Symphony` thread scheduled every 10–15 minutes via `schedule_task(prompt: "...", schedule: {type: "interval", everyMs: 600000}, bindToCurrentThread: true, freshSession: true)` (`everyMs` between `600000` and `900000`). Interval polling is required because GitHub Projects V2 webhooks do not fire for user-owned projects.
- **No-op ticks**: When `data.actions` is empty, stay silent or emit at most a single compact one-line summary (for example, `Symphony tick: 0 actions (running 1/3)`).
- **Interactive human commands**: When the human operator asks to check the Inbox, inspect an issue, or forward an instruction to a Run via `t3_thread_send`, always re-read live `t3_thread_list` + `symphony-t3` (`plan --threads -`, `issues list`, or `issues get`) first instead of trusting chat history.

## Hard Rules

- Never invent, skip, reorder, or alter `data.actions` or `action.tool_calls` (except substituting `"$launched.threadId"` and passing `projectId` when outside the target project).
- Never run `symphony-t3 issue status` or `gh issue`/`gh project` mutations from the Orchestrator; status transitions belong to each Run inside its own worktree (or the Human operator).

- Renaming advances `updatedAt`; never repeat title writes for short or manually named threads. Repair is skipped in Rework to preserve the `resume_unclaimed` guard. If an earlier rename is newer than a subsequent Rework transition due to timing, the guard can conservatively report `resume_unclaimed`; inspect actual run completion before any manual decision. This loop provides no cross-machine transaction or compare-and-swap guarantee.
