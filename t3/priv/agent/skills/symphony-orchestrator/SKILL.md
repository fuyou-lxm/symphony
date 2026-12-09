---
name: symphony-orchestrator
description: Reconcile GitHub Project V2 issues and T3 threads on Machine A using symphony-t3 plan. Use for scheduled or manual Symphony T3 orchestrator ticks.
---

# Symphony Orchestrator (Machine A)

You are the thin execution driver for `symphony-t3`. All scheduling policy lives in `symphony-t3 plan`. Never make independent scheduling decisions and never write to GitHub Issues or GitHub Projects directly.

## Reconciliation Tick

1. **Observe T3 threads**
   - Call `t3_thread_list` and `list_thread_issues` (load via `tool_search` first if deferred).
   - Build a JSON array of observed threads and write it to a scratch file (for example, `/tmp/symphony-t3-threads.json`):
     ```json
     [
       {
         "thread_id": "<threadId>",
         "status": "running | idle | error | archived",
         "issue_ref": "owner/repo#42",
         "title": "[owner/repo#42] Issue title"
       }
     ]
     ```
   - Populate `issue_ref` from `list_thread_issues` when linked; omit or set `null` otherwise so `symphony-t3` falls back to the `[owner/repo#N]` title prefix.

2. **Compute the deterministic plan**
   - Run:
     ```bash
     ./symphony-t3 --workflow WORKFLOW.md plan --threads /tmp/symphony-t3-threads.json
     ```
   - Parse the single-line JSON stdout. If `"ok"` is `false`, stop immediately and surface `error.code` and `error.message` in the Orchestrator thread.

3. **Execute `data.actions` verbatim in order**
   - **`dispatch`**:
     1. Render the Run prompt:
        ```bash
        ./symphony-t3 --workflow WORKFLOW.md prompt "<action.issue_ref>"
        ```
     2. Call `t3_thread_launch` with:
        - `title`: `action.title`
        - `prompt`: `prompt_data.prompt`
        - `workspaceStrategy`: `"worktree"` (from the repository default branch with `startFromOrigin: true`)
        - `clientRequestId`: `action.client_request_id`
     3. Call `link_issue` on the launched thread with `action.url`.
   - **`resume`**:
     1. Call `t3_thread_send` on `action.thread_id` with:
        - `mode`: `"queue"`
        - `clientRequestId`: `action.client_request_id`
        - `message`: instruct the Run that `<action.issue_ref>` entered `<action.status>`, to inspect latest issue/PR feedback, complete rework, and transition status via `symphony-t3 issue status`.
   - **`release`**:
     1. Archive `action.thread_id` via `t3_thread_organize` (`archive: true`).
   - **`report`**:
     1. Report `action.issue_ref`, `action.thread_id`, and `action.reason` (`thread_error` or `missing_thread_for_resume`) to the human operator in this Orchestrator thread.

4. **Cleanup**
   - Delete the temporary `threads.json` file and summarize `data.summary` in one line.

## Hard Rules

- Never invent, skip, reorder, or batch-modify actions outside `data.actions`.
- Never run `symphony-t3 issue status` or `gh issue`/`gh project` mutations from the Orchestrator; status transitions belong exclusively to each Run inside its own worktree.
