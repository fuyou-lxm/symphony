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

## `WORKFLOW.md` Schema

`symphony-t3` reads the strict `t3` map from YAML front matter (unknown keys under `t3`, `t3.states`, or `t3.model_selection` are rejected) and renders the Markdown body as a strict Liquid template (`{{ issue.identifier }}`, `{{ issue.title }}`, `{{ issue.description }}`, `{{ issue.url }}`, `{{ issue.state }}`, `{{ issue.labels }}`, `{{ attempt }}`).

```yaml
---
t3:
  repository: owner/repo
  project_id: PVT_kwDOExample
  # t3_project_id: <target-code-project-id>
  # assignees: [fuyou-lxm, roadray1999]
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
./symphony-t3 [--workflow PATH] issue status <owner/repo#number> --from <S> --to <T>
```

### `plan --threads <path|->`

- **Input**: Pass a JSON file path or `-` to read from `stdin`. Accepts either a JSON array `[...]` or a raw `t3_thread_list` response object `{"currentThreadId": "...", "threads": [...]}` (automatically excluding any thread matching `currentThreadId`).
- **Thread fields**: Accepts both snake_case (`thread_id`, `issue_ref`, `updated_at`) and native T3 camelCase (`threadId`, `issueRef`, `updatedAt`, falling back to `[owner/repo#N]` in `title`). Conflicting snake_case/camelCase values or invalid ISO-8601 timestamps fail with `invalid_threads` (exit `2`).
- **Status normalization**: Normalizes `preparing`, `queued`, `starting`, `running`, `waiting` -> `running`; `idle`, `completed`, `interrupted`, `cancelled`, `rolled_back` -> `idle`; `failed`, `error` -> `error`; `archived` -> `archived`.
- **Stateless `resume_unclaimed` guard**: When an open issue in a `resume` state (`Rework`) has no `running`/`error` blocker and its selected `idle` thread has `updated_at > issue.status_updated_at`, `plan` emits a `report` action with `reason: "resume_unclaimed"` instead of re-sending `resume`, without consuming a concurrency slot.
- **Ready-to-execute `tool_calls`**: Every returned action includes `tool_calls` (`[{"tool": "...", "arguments": {...}}]`):
  - `dispatch`: renders the `WORKFLOW.md` prompt inline and emits `t3_thread_launch` (with `workspaceStrategy` and optional `baseRef`, `modelSelection`, and `projectId`) followed by `link_issue` (`{"threadId": "$launched.threadId", "url": ...}` plus optional `projectId`).
  - `resume`: emits `t3_thread_send` (`mode: "queue"`) instructing the Run to claim `In Progress` before editing code and move to `In Review` afterward.
  - `release`: emits `t3_thread_organize` (`action: "archive"`).
  - `report`: emits `tool_calls: []` for operator Inbox reporting (`thread_error`, `missing_thread_for_resume`, `orphan_thread_error`, `dispatch_thread_idle`, `resume_unclaimed`).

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
- PowerAgent workflow template: `priv/agent/templates/WORKFLOW.poweragent.md`

## Testing & Quality Gates

Run the full validation suite (formatting, warnings-as-errors compile, public `@spec` check, `credo --strict`, 100% ExUnit coverage, Dialyzer, and compiled escript smoke tests):

```bash
cd t3
MISE_TRUSTED_CONFIG_PATHS="$PWD" mise exec -- make all
```
