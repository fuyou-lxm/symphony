# Symphony T3 (`symphony-t3`)

`symphony-t3` is a standalone Elixir CLI (`app: :symphony_t3`) for Machine A that connects GitHub Issues and GitHub Projects V2 to T3 Code threads:

1. Reads GitHub Issues and Project V2 single-select `Status` values over GraphQL.
2. Computes a pure, deterministic reconciliation plan (`plan`) from observed issues and observed T3 threads, emitting ready-to-execute T3 `tool_calls` in a single CLI invocation.
3. Renders Run prompts from `WORKFLOW.md` through upstream `SymphonyElixir.PromptBuilder` without starting `:symphony_elixir`, `:phoenix`, or `SymphonyElixir.Orchestrator`.
4. Executes guarded Project V2 status transitions (`issue status`) with read-before-write validation, closed-issue protection, idempotency, and read-after-write verification.

`SymphonyT3.Core` is the only module in `t3/lib` that references `SymphonyElixir.*`.

## Build

Requires Erlang/OTP 28, Elixir `1.19.x` (managed via `mise`), and Node.js (for `test/cli_smoke.mjs`).

```bash
cd t3
MISE_TRUSTED_CONFIG_PATHS="$PWD" mise exec -- mix deps.get
MISE_TRUSTED_CONFIG_PATHS="$PWD" mise exec -- mix escript.build
```

This writes `./symphony-t3`. Keep `symphony-t3` and `WORKFLOW.md` on Machine A and pass their absolute paths (or install `symphony-t3` on `PATH`) so Runs executing inside isolated target-repo worktrees can invoke `issue status` without modifying the target repository.

## Team Quick Start (5 Minutes)

### 1. Install the CLI and skills

Requires `mise` (recommended) or Elixir (`mix` and `escript`).

```bash
git clone https://github.com/fuyou-lxm/symphony.git
cd symphony/t3
./scripts/install.sh
```

`install.sh` builds `symphony-t3`, installs a wrapper to `~/.local/bin/symphony-t3`, symlinks `symphony-orchestrator` and `symphony-issue` into your detected agent skill directories (`~/.agents/skills`, `~/.claude/skills`, `~/.codex/skills`, `~/.gemini/config/skills`, and T3 Code Antigravity if present), and copies a starter `~/.config/symphony-t3/WORKFLOW.example.md`.

### 2. Configure your workflow and token

1. Export a GitHub token with `repo` and `project` scopes (`GITHUB_TOKEN`, or a custom `t3.token_env`).
2. Copy `~/.config/symphony-t3/WORKFLOW.example.md` to `~/.config/symphony-t3/<project>/WORKFLOW.md` (or copy `priv/agent/templates/WORKFLOW.poweragent.md` if joining PowerAgent) and fill `repository`, `project_id`, `base_ref`, and `assignees`.
3. Verify connectivity and board options:
   ```bash
   symphony-t3 --workflow ~/.config/symphony-t3/<project>/WORKFLOW.md doctor
   ```

### 3. Share a GitHub Project V2 board safely across teammates

- **Filing and backfilling only (`$symphony-issue`)**: After `doctor` passes, open any T3 thread in your repo and run `$symphony-issue 提单` (new work), `$symphony-issue` or `$symphony-issue 补单` (lightweight backfill after finishing code), or `$symphony-issue 托管` (hand the thread into Symphony management). No scheduled orchestrator thread is required.
- **Running your own `Symphony` scheduler on a shared board**: Each teammate **must** configure mutually exclusive `t3.assignees` lists in their own `WORKFLOW.md` (for example, teammate A sets `assignees: [alice]` and teammate B sets `assignees: [bob]`). Disjoint assignee lists guarantee two machines never dispatch or resume the same issue.

## `WORKFLOW.md` Schema

`symphony-t3` reads the strict `t3` map from YAML front matter (unknown keys under `t3`, `t3.states`, or `t3.model_selection` are rejected) and renders the Markdown body as a strict Liquid template (`{{ issue.identifier }}`, `{{ issue.title }}`, `{{ issue.description }}`, `{{ issue.url }}`, `{{ issue.state }}`, `{{ issue.labels }}`, `{{ attempt }}`).

```yaml
---
t3:
  repository: owner/repo
  project_id: PVT_kwDOExample
  # t3_project_id: <target-code-project-id>
  # thread_title_prefix: K
  # assignees: [alice, bob]
  status_field: Status
  # status_field_id: PVTSSF_lADOExample
  # endpoint: https://api.github.com/graphql
  # token_env: GITHUB_TOKEN
  base_ref: origin/master
  # model_selection:
  #   provider: codex
  #   model: gpt-5.4
  #   # instance_id: default   # or instanceId (cannot specify both)
  #   options:
  #     reasoningEffort: high
  max_concurrent_agents: 3
  states:
    dispatch: [Todo]
    in_progress: [In Progress]
    resume: [Rework]
    hold: [In Review, Test]
    terminal: [Done]
---
Prompt body for {{ issue.identifier }} ({{ issue.url }})
```

Optional filtering and launch configuration keys under `t3`:

- `t3_project_id`: non-empty string identifying the target T3 Code project. When configured, `plan` injects `"projectId"` into `t3_thread_launch` and `link_issue` `tool_calls` (and the Orchestrator passes it as `projectId` to `t3_thread_list`).
- `thread_title_prefix`: optional `1..16` character string without Unicode whitespace, `#`, `/`, `[`, or `]` (for example `K`). Formats compact dispatched thread display titles as `<prefix>-<number> · <short summary>` (e.g. `K-81 · 内网环境打开智能问答台账页面加载失败`), or `#<number> · <short summary>` (e.g. `#81 · ...`) when omitted or `nil`. Leading `[...]` and `【...】` tags are stripped (falling back to the last stripped tag's inner text when bracket-only), whitespace is collapsed, and summaries longer than 24 graphemes are truncated to 23 graphemes plus `…` (using `Issue N` when no meaningful summary remains).
- `assignees`: non-empty list of non-empty, whitespace-free GitHub login strings (deduplicated case-insensitively). When configured, `plan` only dispatches, resumes, or emits open-issue role reports (`missing_thread_for_resume`, `resume_unclaimed`, `dispatch_thread_idle`) for issues with at least one matching assignee (case-insensitive), while still emitting `release` and `thread_error` / `orphan_thread_error` for attached threads.
- `base_ref`: non-empty git ref without whitespace (for example `origin/master`), emitted as `workspaceStrategy.baseRef` on `dispatch` actions.
- `model_selection`: map normalized to camelCase `modelSelection` (`model` required; optional `provider`, `instance_id`/`instanceId` normalized to `instanceId`, and `options` map) on `dispatch` actions.

### Authentication

`SymphonyT3.Config.resolve_token/1` reads `t3.token_env` when configured; otherwise it checks `GITHUB_TOKEN` and then `GH_TOKEN`. `SSL_CERT_FILE` is honored automatically for custom CA bundles.

## Commands

Every command writes a single-line JSON envelope to `stdout` and redirects Logger output to `stderr`:

- Success: `{"ok":true,"data":...}`
- Failure: `{"ok":false,"error":{"code":"...","message":"...","details":{...}}}`

`--workflow PATH` (or `--workflow=PATH`) defaults to `WORKFLOW.md`.

```bash
./symphony-t3 --help
./symphony-t3 [--workflow PATH] doctor
./symphony-t3 [--workflow PATH] issues list [--status S1,S2] [--open | --all]
./symphony-t3 [--workflow PATH] issues get <owner/repo#number>
./symphony-t3 [--workflow PATH] plan --threads <path|->
./symphony-t3 [--workflow PATH] prompt <owner/repo#number> [--attempt N]
./symphony-t3 [--workflow PATH] issue create --title <title> (--body <text> | --body-file <path|->) --status <state> [--label <name>] [--assignee <login>]
./symphony-t3 [--workflow PATH] issue enroll <owner/repo#number> --status <state>
./symphony-t3 [--workflow PATH] issue status <owner/repo#number> --from <S> --to <T>
```

### `plan --threads <path|->`

Native tracker and host tokens cannot contain whitespace. Foreign trackers require non-empty `scope` and `key`; URL-only observations are supported only for validated GitHub Issue URLs.

- **Input**: Pass a JSON file path or `-` to read from `stdin`. Accepts either a JSON array `[...]` or a raw `t3_thread_list` response object `{"currentThreadId": "...", "threads": [...]}` (automatically excluding any thread matching `currentThreadId`).
- **Thread fields**: Accepts `thread_id` / `threadId`, `issue_ref` / `issueRef`, `updated_at` / `updatedAt`, and an `issues` array from `list_thread_issues`. Managed Runs require a complete array observation, including `[]` for an unlinked Run. Full GitHub identities are validated before repository filtering and duplicate links deduplicated. Contradictory tracker, host, URL, scope, or key values fail closed. Unmanaged threads (`managed: false`) never own execution and never block `Todo` dispatch. Only explicitly managed threads can occupy concurrency slots or be dispatched, repaired, resumed, or archived, including direct `compute/3` calls. Missing ownership defaults to unmanaged.
- **Ownership**: Each new launch begins with `SYMPHONY_T3_RUN_V1 ` and a JSON object containing `issue_ref` and `client_request_id`, followed by the complete rendered workflow prompt. The snapshot producer verifies that immutable marker, an older complete Symphony BRIEF, or explicit thread handoff into the `Symphony` group (`group.name == "Symphony"` plus short-tag title or single repo link) and copies its full reference into `issue_ref` with `managed: true`. For a verified managed Run, its primary `issue_ref` is authoritative; additional `link_issue` entries (such as follow-up issues filed during execution) are secondary references and neither fail the plan nor block those follow-up issues. If a renamed managed Run is missing its primary `issue_ref` in `issues`, `plan` isolates it into a per-thread `binding_conflict` report (locking that issue and preserving capacity while healthy issues continue scheduling). Conflicting explicit vs full-title primary identities, or multi-linked managed threads without a verified explicit `issue_ref`, fail closed with exit code `6`. Custom workflow bodies need no ownership wording.
- **Stateless `resume_unclaimed` guard**: When an open issue in a `resume` state (`Rework`) has no `running`/`error` blocker and its selected `idle` thread has `updated_at > issue.status_updated_at`, `plan` emits a `report` action with `reason: "resume_unclaimed"` instead of re-sending `resume`, without consuming a concurrency slot.
- **Ready-to-execute `tool_calls`**: Every returned action includes `tool_calls` (`[{"tool": "...", "arguments": {...}}]`):
  - `dispatch`: emits both `launch_title` (`"[owner/repo#N]"`) and compact `title` (`"K-81 · ..."` or `"#81 · ..."`), renders the `WORKFLOW.md` prompt inline, and returns a 3-step `tool_calls` chain: (1) `t3_thread_launch` (using temporary `launch_title` `"[owner/repo#N]"` so a crash before `link_issue` is still recovered on the next tick via title fallback, plus `workspaceStrategy` and optional `baseRef`, `modelSelection`, and `projectId`), (2) `link_issue` (`{"threadId": "$launched.threadId", "url": ...}` plus optional `projectId`), and (3) `t3_thread_update` (`{"threadId": "$launched.threadId", "action": "rename", "title": ..., "clientRequestId": "rename:..."}`) executed after `link_issue` succeeds.
  - `repair`: for a verified managed exact temporary title, attach a missing issue link before renaming, or rename an already-linked thread. Infrastructure links do not suppress a verified repair. Rework and terminal unlinked Runs report `repair_deferred` with the thread ID. Multiple verified candidates report `ambiguous_repair`. Stop on failure and re-read before the next tick.
  - `resume`: emits `t3_thread_send` (`mode: "queue"`) instructing the Run to claim `In Progress` before editing code and move to `In Review` afterward.
  - `release`: emits `t3_thread_organize` (`action: "archive"`).
  - `report`: emits `tool_calls: []` for operator Inbox reporting (`binding_conflict`, `thread_error`, `missing_thread_for_resume`, `orphan_thread_error`, `dispatch_thread_idle`, `resume_unclaimed`, `repair_deferred`, `ambiguous_repair`).

`prompt <owner/repo#number> [--attempt N]` remains available for manual inspection and retry prompt rendering.

## Exit Codes

| Exit Code | Error Codes |
| --- | --- |
| `0` | `ok` |
| `1` | `tracker_error`, `readback_mismatch`, `internal` |
| `2` | `usage`, `invalid_config`, `invalid_threads` |
| `3` | `state_conflict` |
| `4` | `not_found` |
| `5` | `transition_not_allowed`, `issue_closed` |
| `6` | `ambiguous_binding` |

## Agent Assets

- Orchestrator skill: `priv/agent/skills/symphony-orchestrator/SKILL.md`
- Issue filing (`提单`), backfill (`补单`), and optional management (`托管`) skill: `priv/agent/skills/symphony-issue/SKILL.md`
- Generic workflow template: `priv/agent/templates/WORKFLOW.example.md`
- PowerAgent workflow template: `priv/agent/templates/WORKFLOW.poweragent.md`
- Installer script: `scripts/install.sh` (or `make install`)

## Testing & Quality Gates

Run the full validation suite (formatting, warnings-as-errors compile, public `@spec` check, `credo --strict`, 100% ExUnit coverage, Dialyzer, and compiled escript smoke tests):

```bash
cd t3
MISE_TRUSTED_CONFIG_PATHS="$PWD" mise exec -- make all
```

Renaming changes `updatedAt`. The Rework guard remains conservative and may report `resume_unclaimed` after a rename even if no later run occurred; inspect the actual latest run completion time before deciding. No transaction or multi-machine compare-and-swap is implied.
