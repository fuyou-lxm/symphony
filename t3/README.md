# Symphony T3 (`symphony-t3`)

`symphony-t3` is a standalone Elixir CLI (`app: :symphony_t3`) for Machine A that connects GitHub Issues and GitHub Projects V2 to T3 Code threads:

1. Reads GitHub Issues and Project V2 single-select `Status` values over GraphQL.
2. Computes a pure, deterministic reconciliation plan (`plan`) from observed issues and observed T3 threads.
3. Renders first-turn Run prompts from `WORKFLOW.md` through upstream `SymphonyElixir.PromptBuilder` without starting `:symphony_elixir`, `:phoenix`, or `SymphonyElixir.Orchestrator`.
4. Executes guarded Project V2 status transitions (`issue status`) with read-before-write validation, closed-issue protection, idempotency, and read-after-write verification.

`SymphonyT3.Core` is the only module in `t3/lib` that references `SymphonyElixir.*`.

## Build

Requires Erlang/OTP 28, Elixir `1.19.x` (managed via `mise`), and Node.js (for `test/cli_smoke.mjs`).

```bash
cd t3
MISE_TRUSTED_CONFIG_PATHS="$PWD" mise exec -- mix deps.get
MISE_TRUSTED_CONFIG_PATHS="$PWD" mise exec -- mix escript.build
```

This writes `./symphony-t3`. In v1, keep `symphony-t3` and `WORKFLOW.md` on Machine A and pass their absolute paths (or install `symphony-t3` on `PATH`) so Runs executing inside isolated target-repo worktrees can invoke `issue status` without modifying the target repository.

## `WORKFLOW.md` Schema

`symphony-t3` reads the strict `t3` map from YAML front matter (unknown keys under `t3` or `t3.states` are rejected) and renders the Markdown body as a strict Liquid template (`{{ issue.identifier }}`, `{{ issue.title }}`, `{{ issue.description }}`, `{{ issue.url }}`, `{{ issue.state }}`, `{{ issue.labels }}`, `{{ attempt }}`).

```yaml
---
t3:
  repository: owner/repo
  project_id: PVT_kwDOExample
  status_field: Status
  # status_field_id: PVTSSF_lADOExample
  # endpoint: https://api.github.com/graphql
  # token_env: GITHUB_TOKEN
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
./symphony-t3 [--workflow PATH] plan --threads <threads.json>
./symphony-t3 [--workflow PATH] prompt <owner/repo#number> [--attempt N]
./symphony-t3 [--workflow PATH] issue status <owner/repo#number> --from <S> --to <T>
```

`plan` accepts both canonical thread statuses (`running`, `idle`, `error`, `archived`) and raw T3 thread statuses (`preparing`, `queued`, `starting`, `waiting`, `completed`, `interrupted`, `cancelled`, `rolled_back`, `failed`), plus `owner/repo#number` or GitHub issue URLs in `issue_ref`.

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
