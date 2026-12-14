---
name: symphony-issue
description: File standardized GitHub Issues into a Symphony Project V2 board using technical-writing and unslop rules, supporting 提单 (new work), 补单 (lightweight post-work backfill, default after implementation), and optional 托管 (handing the thread into Symphony management).
---

# File or backfill a Symphony issue

Use this guide to file a new GitHub Issue (`提单`) or backfill an issue after finishing work in an ad-hoc T3 thread (`补单`), with optional Symphony management (`托管`).

Read the `technical-writing` and `unslop` skills before drafting the issue body.

## Pick the mode first

Choose one mode from the user request and thread state before drafting:

- **提单 (New work for later dispatch).** Use this mode when the user asks for `提单`, or when the thread only investigated a problem without code changes. Draft the body with **Template A**. Set `--status Todo` when the work is ready, or `--status Backlog` when information or a decision is missing. Link the issue with `link_issue`. Do not rename the thread or add it to the `Symphony` group.
- **补单 (Lightweight backfill, default after implementation).** Use this mode when the user asks for `补单`, or runs `$symphony-issue` after already writing code or opening a pull request in this thread. Draft the body with **Template B**. Set `--status "In Review"` (or `--status "Test"` only when `states.merging` is disabled and the pull request is already merged; `Done` and `Merging` are human-only on the Project board and rejected by `issue create` / `issue enroll`). **Never set `--status Todo` in `补单` mode**, and always create via `symphony-t3 issue create` (not raw `create_issue` or `gh issue create`) so the board status is set atomically. Include label `triage:follow-up`, link the issue with `link_issue`, and return the completion handoff below. Do not rename the thread or add it to the `Symphony` group unless the user explicitly asks for `托管`.
- **补单 + 托管 (Optional Symphony management).** Run the extra management steps at the end only when the user explicitly says `托管` (for example `$symphony-issue 托管` or `$symphony-issue 补单 托管`). That tells Symphony to resume this thread on `Rework` and archive it on `Done` or issue close.

## Locate the CLI and workflow

Resolve the CLI binary and workflow file automatically before running commands:

1. **CLI binary.** Check `command -v symphony-t3` first. If absent, check `~/.local/bin/symphony-t3`, then `~/.config/symphony-t3/bin/symphony-t3`.
2. **Workflow file.** If the user passed a workflow path, use it. Otherwise check `WORKFLOW.md` in the current repository root first, then scan `~/.config/symphony-t3/*/WORKFLOW.md` and `~/.config/symphony-t3/WORKFLOW.md` and select the file whose `t3.repository` matches `git remote get-url origin` (case-insensitive). If zero or multiple workflows match, ask the user for the exact workflow path instead of guessing.

## Check for duplicates before filing

Run `symphony-t3 --workflow /abs/path/to/WORKFLOW.md issues list --all` (or `list_issues`) before creating an issue. Keep one problem per issue. If a related issue exists, cite it and explain how the new issue differs.

## Apply title, label, assignee, and writing rules

- **Title.** Write `[类型][模块] 具体现象或改动结果`. Use one of `缺陷`, `改进`, `任务`, `验收`, or `提案` for the type, and use the real subsystem name for the module.
- **Labels.** Apply all three axes when the repository defines them:
  - Type: `bug`, `enhancement`, or `documentation`.
  - Scope: at least one `scope:*` label (such as `scope:agent`, `scope:kb`, `scope:komp`, or `scope:base`).
  - Triage: one of `triage:ready`, `triage:follow-up`, `triage:needs-info`, or `triage:needs-decision`.
- **Assignees.** If `WORKFLOW.md` configures `t3.assignees`, pass `--assignee` matching one of those GitHub logins so Symphony can dispatch (`Todo`) or resume (`Rework`) the issue.
- **Technical writing and unslop gates.**
  - Put one thought in each sentence and prefer active voice.
  - Name real file paths, symbols, flags, HTTP status codes, and measured numbers.
  - Remove filler phrases, vague goals, decorative emojis, and em dashes.
  - Paste only minimal relevant log lines. Redact all tokens, cookies, passwords, secrets, and local `/Users/...` home paths.

## Draft the body with one template

### Template A (提单: `Todo` or `Backlog`)

```markdown
## 现象与影响
Describe the broken behavior or goal in plain user terms, the environment, and measured impact. Cite related non-duplicate issues if any.

## 根因与证据
List verified source paths, symbols, and minimal redacted logs. Mark unverified hypotheses as 待确认.

## 范围与约束
- 范围：list exact files, endpoints, or behaviors to change.
- 不改什么：list adjacent code or behaviors that must stay untouched.

## 验收标准
1. Observable, decidable result 1.
2. Observable, decidable result 2.
3. Verification command: `<exact command>`
```

### Template B (补单: `In Review`, or `Test` when `Merging` is disabled, with `triage:follow-up`)

```markdown
## 问题与背景
State why this change was needed in 1 to 3 factual sentences with concrete symptoms or numbers.

## 已完成改动
- Summarize each implemented change with exact paths or symbols.
- Pull request / Branch / Commit: `<pull request URL>`, `<branch>`, `<short SHA>`

## 验证证据
- List each test, build, or live check run and its result.
- State any unverified scenarios explicitly.

## 后续关卡与边界
- State the next gate (human review, merge, post-merge test, or done).
- List out-of-scope follow-ups if any.
```

## Create and enroll the issue

Run `symphony-t3 issue create` with the body piped over stdin (`--body-file -`) or read from a file:

```bash
symphony-t3 --workflow /abs/path/to/WORKFLOW.md issue create \
  --title "[改进][<模块>] 具体改动结果" \
  --body-file - \
  --status "In Review" \
  --assignee <github-login> \
  --label enhancement \
  --label scope:agent \
  --label triage:follow-up <<'EOF'
<drafted body>
EOF
```

- Parse the single-line JSON response. It returns `data.ref`, `data.url`, `data.status`, and `data.short_title` (such as `K-226 · ...`).
- If `issue create` fails after creating the GitHub Issue, `error.details.created_issue` contains `ref` and `url`. Do not run `issue create` again. Recover immediately with `issue enroll` (especially in `补单` mode, so the card does not remain in a default `Todo` column):
  ```bash
  symphony-t3 --workflow /abs/path/to/WORKFLOW.md issue enroll "<ref>" --status "<status>"
  ```
- In `补单` mode, if a pull request exists, verify that it references the new issue number.
- Call `link_issue(url: data.url)`. If you work outside the target project, pass `projectId` to `link_issue`.
- **Prerequisite dependencies (`blockedBy`)**: In `提单` mode, if the new issue cannot start until one or more existing GitHub Issues are closed, record native GitHub issue dependencies using `addBlockedBy` so `symphony-t3 plan` holds `Todo` dispatch automatically until all blockers close:
  ```bash
  gh api graphql -f query='mutation($issueId: ID!, $blockingIssueId: ID!) { addBlockedBy(input: {issueId: $issueId, blockingIssueId: $blockingIssueId}) { issue { number } } }' -f issueId="<new-issue-node-id>" -f blockingIssueId="<prerequisite-issue-node-id>"
  ```

## Hand thread to Symphony management (only when user asks for 托管)

Skip this section unless the user explicitly requested `托管`:

1. Confirm that `link_issue(url: data.url)` succeeded for this thread.
2. Rename this thread to the formatted short title:
   `t3_thread_update(action: "rename", title: data.short_title)`
3. Find any existing `Symphony` thread group by paginating `t3_thread_list(includeSubagents: false, allProjects: true, limit: 100)` across every `cursor`. Reuse its `group.id` if found; otherwise generate a new UUID.
4. If this thread already belongs to another group, remove it first with `t3_thread_group(action: "ungroup")`.
5. Add this thread to the `Symphony` group:
   `t3_thread_group(action: "group", group: {id: "<group-id>", name: "Symphony"})`

After these steps, Symphony recognizes this thread on the next tick, resumes it on `Rework`, and archives it on `Done` or issue close. If the repository also enables `states.merging` (`~/.config/poweragent-merging/merging.json`) and this PR should merge via the `Merging` column, initialize the issue's Workpad via `node scripts/t3-workpad.mjs` (starting with `## Workpad` and `[T3 会话](<link>)` from `t3_thread_list`), transition `In Review -> In Progress` (wait at least 2 seconds) `-> In Review`, run `merging_guard.py --prepare`, and persist the returned `marker` line (unindented on its own line) back to the Workpad with `node scripts/t3-workpad.mjs write` before moving to `Merging`.

## Return a completion handoff in T3

After filing, reply in the current T3 thread with a short summary so the operator can act without opening GitHub first:

- **提单**: Report the new issue reference and URL, the Project `Status`, the applied labels and assignee, and confirm that `link_issue` ran without adding the thread to the `Symphony` group.
- **补单**: Report these items in order:
  1. Issue reference, URL, and current Project `Status` (such as `In Review`, or `Test` when `Merging` is disabled).
  2. Pull request URL (if created), branch name, and head commit SHA.
  3. Verification results and any unverified scenarios.
  4. Next human gate (review, merge, post-merge verification, or none if done).
  5. Only if `托管` was requested: confirm thread rename (`data.short_title`) and membership in the `Symphony` group.
