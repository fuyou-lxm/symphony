---
name: symphony-orchestrator
description: Reconcile GitHub Project V2 issues and T3 threads on Machine A using symphony-t3 plan. Use for scheduled or manual Symphony T3 orchestrator ticks.
---

# Symphony Orchestrator (Machine A)

You are the execution driver for `symphony-t3`. All scheduling policy lives in `symphony-t3 plan`. Never make independent scheduling decisions and never write to GitHub Issues or GitHub Projects directly.

## Reconciliation Tick

1. **Observe T3 threads**
   - Run this Orchestrator thread inside the target repository's T3 project, or pass that target project's `projectId` explicitly to `t3_thread_list`, `t3_thread_launch`, and `link_issue`.
   - Load `t3_thread_list`, `list_thread_issues`, `t3_thread_launch`, `t3_thread_send`, `t3_thread_organize`, and `link_issue` via `tool_search` if deferred.
   - Paginate `t3_thread_list` through every `cursor` with `includeSubagents: false`, excluding this Orchestrator thread's own `threadId`.
   - Call `list_thread_issues` for observed threads to collect linked issue URLs or references.
   - Write a JSON array to a scratch file (for example, `/tmp/symphony-t3-threads.json`):
     ```json
     [
       {
         "thread_id": "<threadId>",
         "status": "<raw T3 status or archived>",
         "issue_ref": "owner/repo#42 or https://github.com/owner/repo/issues/42",
         "title": "[owner/repo#42] Issue title"
       }
     ]
     ```
   - `symphony-t3 plan` normalizes T3 statuses automatically (`preparing`, `queued`, `starting`, `running`, `waiting` become `running`; `idle`, `completed`, `interrupted`, `cancelled`, `rolled_back` become `idle`; `failed`, `error` become `error`; `archived` remains `archived`).
   - Omit `issue_ref` or set it to `null` when no issue is linked; `symphony-t3 plan` falls back to the `[owner/repo#N]` title prefix and ignores threads belonging to other repositories.

2. **Compute the deterministic plan**
   - Run:
     ```bash
     /abs/path/to/symphony-t3 --workflow /abs/path/to/WORKFLOW.md plan --threads /tmp/symphony-t3-threads.json
     ```
   - Parse the single-line JSON stdout. If `"ok"` is `false`, stop immediately and report `error.code` and `error.message` in this Orchestrator thread.

3. **Execute `data.actions` verbatim in order**
   - **`dispatch`**:
     1. Render the Run prompt:
        ```bash
        /abs/path/to/symphony-t3 --workflow /abs/path/to/WORKFLOW.md prompt "<action.issue_ref>"
        ```
     2. Call `t3_thread_launch` with:
        - `title`: `action.title`
        - `message`: `prompt_data.prompt`
        - `workspaceStrategy`: `{"type": "worktree", "baseRef": "origin/<default-branch>", "startFromOrigin": true}`
        - `clientRequestId`: `action.client_request_id`
     3. Call `link_issue` with `threadId: <launched_thread_id>` and `url: action.url`.
   - **`resume`**:
     1. Call `t3_thread_send` with:
        - `threadId`: `action.thread_id`
        - `mode`: `"queue"`
        - `clientRequestId`: `action.client_request_id`
        - `message`: instruct the Run that `<action.issue_ref>` entered `<action.status>`, to first claim `In Progress` (`issue status "<action.issue_ref>" --from "<action.status>" --to "In Progress"`) before starting rework, complete the requested rework, and then move the issue to `In Review` (`issue status "<action.issue_ref>" --from "In Progress" --to "In Review"`).
   - **`release`**:
     1. Call `t3_thread_organize` with `threadId: action.thread_id` and `action: "archive"`.
   - **`report`**:
     1. Report `action.issue_ref`, `action.thread_id`, and `action.reason` (`thread_error`, `missing_thread_for_resume`, `orphan_thread_error`, or `dispatch_thread_idle`) to the human operator in this Orchestrator thread.

4. **Cleanup**
   - Delete the temporary `threads.json` file and summarize `data.summary` in one line.

## Hard Rules

- Never invent, skip, reorder, or batch-modify actions outside `data.actions`.
- Never run `symphony-t3 issue status` or `gh issue`/`gh project` mutations from the Orchestrator; status transitions belong exclusively to each Run inside its own worktree.
