# Symphony T3 (`symphony-t3`)

`symphony-t3` 是一个独立的 Elixir 命令行工具（`app: :symphony_t3`），用于把 GitHub Issues 和 GitHub Projects V2 看板接入 T3 Code 会话调度：

1. 通过 GitHub GraphQL 读取仓库 Issue 与 Project V2 单选 `Status` 字段。
2. 根据观测到的看板 Issue 与 T3 线程快照，纯函数、确定性地计算调度计划（`plan`），常规动作直接返回 T3 `tool_calls`。可选的 Test 回归唤醒需要发送前复查。
3. 复用上游 `SymphonyElixir.PromptBuilder` 从 `WORKFLOW.md` 渲染任务 Prompt，不启动 `:symphony_elixir`、`:phoenix` 或 `SymphonyElixir.Orchestrator`。
4. 提供带写前校验、关单保护、幂等判断与写后读回核验的建单、入板与状态流转命令（`issue create`、`issue enroll`、`issue status`）。

`SymphonyT3.Core` 是 `t3/lib` 中唯一引用 `SymphonyElixir.*` 的模块。

## 5 分钟团队上手

### 1. 一键安装 CLI 与 Skill

需要 `mise`（推荐）或本机 Elixir（`mix` 与 `escript`）。

```bash
git clone https://github.com/fuyou-lxm/symphony.git
cd symphony/t3
./scripts/install.sh
```

`install.sh` 会完成以下四件事：

- 构建 `symphony-t3` 可执行文件。
- 安装包装脚本到 `~/.local/bin/symphony-t3`。
- 自动把 `symphony-orchestrator` 和 `symphony-issue` 软链到本机已安装的 Agent Skill 目录（`~/.agents/skills`、`~/.claude/skills`、`~/.codex/skills`、`~/.gemini/config/skills` 及 T3 Code Antigravity 配置目录）。
- 拷贝示例配置到 `~/.config/symphony-t3/WORKFLOW.example.md`（不会覆盖已有文件）。

### 2. 配置 `WORKFLOW.md` 与 GitHub Token

1. 准备包含 `repo` 和 `project` 权限的 GitHub Token，并导出环境变量 `GITHUB_TOKEN`（或在 `WORKFLOW.md` 里通过 `t3.token_env` 指定自定义变量名）。
2. 复制 `~/.config/symphony-t3/WORKFLOW.example.md` 为 `~/.config/symphony-t3/<项目名>/WORKFLOW.md`（若接入 PowerAgent，可直接复制 `priv/agent/templates/WORKFLOW.poweragent.md`），填写 `repository`、`project_id`、`base_ref` 与 `assignees`。
3. 执行连通性与看板字段校验：
   ```bash
   symphony-t3 --workflow ~/.config/symphony-t3/<项目名>/WORKFLOW.md doctor
   ```

### 3. 多人共用同一个 GitHub Project V2 看板

- **只用 `$symphony-issue` 提单 / 补单**：完成第 2 步且 `doctor` 返回 `ok: true` 后，在任意 T3 会话里直接发送：
  - `$symphony-issue 提单`：新建待开发 Issue 并入板 `Todo` 或 `Backlog`。
  - `$symphony-issue` 或 `$symphony-issue 补单`：做完活后轻量补建收口 Issue（默认 `In Review`；未启用 Merging 时也可为 `Test`，`Done` 仅限人类在看板操作），不改线程标题、不进分组，并在当前会话输出简短完成汇报。
  - `$symphony-issue 托管`：在补单基础上改短标题并加入 `Symphony` 分组，交由 Symphony 跟进后续 `Rework` 唤醒与 `Done` 归档。
  不需要开启定时调度线程。
- **各自运行 `Symphony` 定时调度器**：如果多名同事在同一块看板上各自运行 `Symphony`，每个人的 `WORKFLOW.md` **必须配置互斥的 `t3.assignees` 列表**（例如同事 A 写 `assignees: [alice]`，同事 B 写 `assignees: [bob]`），防止两台机器同时派发同一个 `Todo` Issue。

### PowerAgent 定时巡检

ming 的 LaunchAgent 每 180 秒运行一次 `scripts/reconcile.py --apply`，原 T3 定时任务保持停用。脚本按 ming、kang 的最新快照计算一次计划。只有报告或没有动作时，不调用模型。

1. 主控会话使用 Claude 通道的 DeepSeek 4.1 Flash（`claudeAgent`、`group/auto-deepseek-v4-1-flash[1m]`、`effort=high`）。Flash 调用 `--inspect` 读取本轮动作摘要，确认状态为 `ready` 且有可执行动作后，才委派一次。
2. Gemini 4 Neon（`antigravity`、`gemini-4-neon`、`thought_level=high`）用 `--execute` 领取完整计划，按原顺序执行。领取时校验它是主控的活动子任务。QA 仅在领取时消耗尝试，发送前仍需复查原 Lead。
3. 两步共用 180 秒有效期。主控模型不符、票据过期或执行结果不明时，停止本轮，等下轮重新观察。日志的 `sent` 仅表示主控收到请求，可用 `controllerRunId` 核对实际执行结果。

可在受保护的 `~/.config/symphony-t3/poweragent/reconcile.json` 配置一个 Codex 调度执行器备用模型：

```json
{
  "executorFallback": {
    "providerInstanceId": "codex",
    "model": "gpt-6.1-sol",
    "options": {"reasoningEffort": "high"}
  }
}
```

Neon 子任务明确因配额耗尽失败且尚未领取计划时，主控可用 `--fallback <执行票据> --failed-thread <原子任务ID>` 转交一次。命令核对原子任务归属、模型、失败回执及本轮领取命令，保留原计划与到期时间；备用子任务使用新票据领取。超时、认证错误、普通 HTTP 429、已领取、部分执行或结果不明均不切换。备用失败即停止，不再次转交。此配置只覆盖调度执行器，Issue Lead 仍使用各 Worker 的 `model_selection`。未配置时保持只使用 Neon。

配置备用执行器后，有任务时巡检会在唤醒主控前、主控检查 Neon 票据时只读查询 T3 的 `statev2.sqlite`。同一 Provider 实例、同一 Neon 模型的其他会话也能触发冷却。仅采信失败运行根节点的 `usage_limit`。Carbon 和其他实例独立处理。T3 的运行记录未提供独立的账号标识，同一实例内切换账号可能沿用原冷却时间。

优先读取 `failure.resetAt`，并将有效期限保存到 `reconcile/neon-quota.json`。数据库暂时不可读时仍可使用本机记录。更换 Codex 备用模型不清除冷却。当前子任务明确耗尽额度时，转交前先记下期限。缺少结构化时间时可用已核实的报错倒计时，仍无法确定则默认冷却 30 分钟。冷却期间直接选 Codex，不探测 Neon。到期后的下一项实际任务重新选 Neon。

巡检在直接降级时输出 `routing`，包含主备模型、原因、来源、UTC 恢复时间和剩余秒数。如果额度在唤醒后才耗尽，以 `--inspect` 返回的执行器和 `routing` 为准。其他会话的错误只能影响新派单，不能授权转交已发出的任务。

两个执行器共用 `scripts/execute-plan.cjs`。Neon 通过会话内 ACP 传递参数，Codex 在 `functions.exec` 中加载本机脚本，将领取结果作为 JSON 数据传入。模型只需返回执行回执。出现部分成功、结果不明或 QA 会话已变化时停止，由下一次巡检重新核对。升级时须同步更新两个执行脚本及巡检脚本。

## 手动构建

开发环境需要 Erlang/OTP 28、Elixir `1.19.x`（由 `mise` 管理）和 Node.js（用于 `test/cli_smoke.mjs`）。

```bash
cd t3
MISE_TRUSTED_CONFIG_PATHS="$PWD" mise exec -- mix deps.get
MISE_TRUSTED_CONFIG_PATHS="$PWD" mise exec -- mix escript.build
```

编译产物为 `./symphony-t3`。建议把 `symphony-t3` 和 `WORKFLOW.md` 放在目标开发机上并使用绝对路径（或将 `symphony-t3` 加入 `PATH`），这样在隔离 worktree 中执行的 Run 可以直接调用 `issue status`，不污染目标业务仓库。

## `WORKFLOW.md` 配置说明

`symphony-t3` 严格校验 YAML front matter 里的 `t3` 字段（任何未声明的键都会报错拒绝），并将正文按严格 Liquid 模板渲染（可用变量：`{{ issue.identifier }}`、`{{ issue.title }}`、`{{ issue.description }}`、`{{ issue.url }}`、`{{ issue.state }}`、`{{ issue.labels }}`、`{{ attempt }}`）。

```yaml
---
t3:
  repository: owner/repo
  project_id: PVT_kwDOExample
  # t3_project_id: <target-code-project-id>
  # thread_title_prefix: K
  # assignees: [alice, bob]
  # exclude_labels: [triage:follow-up, triage:needs-info, triage:needs-decision]
  status_field: Status
  # status_field_id: PVTSSF_lADOExample
  # endpoint: https://api.github.com/graphql
  # token_env: GITHUB_TOKEN
  base_ref: origin/master
  # model_selection:
  #   provider: antigravity
  #   instance_id: antigravity   # 也支持 instanceId，但两者不能同时填写
  #   model: gemini-4-neon
  #   options:
  #     thought_level: high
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

`t3` 下的可选过滤与启动配置项：

- `t3_project_id`：非空字符串，指定目标代码仓在 T3 Code 中的 `projectId`。配置后，`plan` 会自动把 `"projectId"` 注入 `t3_thread_launch` 和 `link_issue` 的 `tool_calls` 参数（编排线程也会用它调用 `t3_thread_list`）。
- `thread_title_prefix`：可选 `1..16` 位字符串，不能包含空白字符、`#`、`/`、`[` 或 `]`（如 `K`）。用于生成短标题 `<prefix>-<number> · <摘要>`（例如 `K-81 · 内网环境打开智能问答台账页面加载失败`）；省略时格式为 `#<number> · <摘要>`。格式化时会剥离前导 `[...]` / `【...】` 标签、折叠空白，并将超过 24 字形的摘要截断为 23 字形加 `…`（无有效摘要时回退为 `Issue N`）。
- `assignees`：非空 GitHub 登录名列表，元素不能含空白（大小写不敏感去重）。配置后，`plan` 仅对命中该列表的 Issue 执行 `dispatch`、`resume` 与开放态角色报告（`missing_thread_for_resume`、`resume_unclaimed`、`dispatch_thread_idle`），同时仍为已关联的托管线程正常输出 `release`、`thread_error` 和 `orphan_thread_error`。
- `exclude_labels`：可选非空标签字符串列表（大小写不敏感去重）。配置后，带有其中任意标签的 `Todo` Issue 不会被 `plan` 派发新 Lead（适合屏蔽 `triage:follow-up` 补单或待决策单）；已由托管线程接管的 `Rework` 唤醒和 `Done` 归档不受影响。同时，`plan` 会自动读取 GitHub 原生 `blockedBy` 依赖，只要 `Todo` 存在任意未关闭（`OPEN`）前置单就不会提前派发，待前置单关闭后自动放行；PowerAgent 运行中遇到阻塞时进入 `In Review`，记录 `BLOCKED` 结论和具体原因；人类在原 T3 线程回复后由原 Lead 认领 `In Progress`，或在看板移入 `Rework` 唤醒原线程。通用自定义状态仍按各自配置执行。
- `base_ref`：不含空白的 git ref（如 `origin/master`），会写入 `dispatch` 动作的 `workspaceStrategy.baseRef`。
- `model_selection`：派发新 Lead 时使用的模型配置（`model` 必填；可选 `provider`、`instance_id` / `instanceId` 与 `options`），输出时统一规范化为驼峰 `modelSelection`。
- `workers`：可选多节点执行池配置（由单台调度机统一编排本机 + 远端 T3 Linked Environment 机器），与责任人完全解耦（`t3.assignees` 仅作为扫描范围过滤策略，不绑定任何机器）。每个节点支持 `id`、`environment_id`（远端必填，本机省略）、`t3_project_id`（远端必填）、`max_concurrent_agents`、`model_selection`、`cli_path` 与 `workflow_path`。新 `Todo` 统一按 `used / max_concurrent_agents` 最小占用率在所有在线空闲节点间均衡分配；槽位按节点分别以「`In Progress` ∪ 运行中托管线程」去重计数（推到 `In Review` / `Test` / `Done` 且线程空闲时释放）。

### 鉴权、代理与证书

`SymphonyT3.Config.resolve_token/1` 优先读取 `t3.token_env` 指定的环境变量，未配置时依次回退到 `GITHUB_TOKEN` 与 `GH_TOKEN`。HTTP 传输层自动支持 `HTTPS_PROXY` / `HTTP_PROXY` / `NO_PROXY`、`SSL_CERT_FILE`（`install.sh` 生成的包装脚本在 macOS 上未显式设置代理变量时自动读取 `scutil --proxy`），并对只读 GraphQL 查询的瞬态连接断开执行最多 2 次退避重试（写操作不重试）。

## 命令参考

所有命令均向 `stdout` 输出单行 JSON，并将 Logger 日志重定向到 `stderr`：

- 成功：`{"ok":true,"data":...}`
- 失败：`{"ok":false,"error":{"code":"...","message":"...","details":{...}}}`

`--workflow PATH`（或 `--workflow=PATH`）默认读取当前目录下的 `WORKFLOW.md`。

```bash
symphony-t3 --help
symphony-t3 [--workflow PATH] doctor
symphony-t3 [--workflow PATH] issues list [--status S1,S2] [--open | --all]
symphony-t3 [--workflow PATH] issues get <owner/repo#number>
symphony-t3 [--workflow PATH] plan --threads <path|-> [--qa-inbox <dir>]
symphony-t3 [--workflow PATH] qa inventory
symphony-t3 [--workflow PATH] qa claim <claim-id> --threads <path|-> --qa-inbox <dir>
symphony-t3 [--workflow PATH] prompt <owner/repo#number> [--attempt N]
symphony-t3 [--workflow PATH] issue create --title <title> (--body <text> | --body-file <path|->) --status <state> [--label <name>] [--assignee <login>]
symphony-t3 [--workflow PATH] issue enroll <owner/repo#number> --status <state>
symphony-t3 [--workflow PATH] issue status <owner/repo#number> --from <S> --to <T> [--from-event <id>] [--regression-archive <dir>]
```

### 可选 Merging 流程

默认不启用 Merging，现有 Rework 和 In Review 流程保持原行为。目标仓库先在 `WORKFLOW.md` 定义 Merging 合约、当前候选 helper 和合并前 guard，再在调度配置的 `t3.states` 添加 `merging: [Merging]`。Merging 与其他状态类别不能重叠。所有 `issue status`、`issue create` 和 `issue enroll` 命令都拒绝写入终态（如 `Done`），`issue create` 和 `issue enroll` 也拒绝直接写入 `Merging`；`issue status` 仅允许经 `--from "In Progress" --to "Merging"`（全绿交付直通串行合入）或 `--from "In Review" --to "Merging"`（人类在 T3 会话回复「合并」触发入队，及幂等 `Merging -> Merging`）进入 `Merging`，拒绝从 `Todo`、`Rework`、`Test`、`Done` 等其他状态直接写入 `Merging`，返回 `transition_not_allowed`，退出码为 `5`。人类也可继续在看板将 `In Review` 移到 `Merging`。

`plan` 仅扫描命中 `t3.assignees`（若已配置）的开放 Merging 候选，按 `status_updated_at`、Issue 编号选择最早候选，仅唤醒其唯一、空闲且关联完整的原托管 Lead，沿用其原 worker 并在独立全局串行合入通道运行（不占用也不受限于普通开发 `max_concurrent_agents` 并发槽位）。编排器对当前处于 `Merging` 的托管线程回读最新消息并传入 `last_merging_wake_at`（最新一次 `entered Merging at status_updated_at <ISO8601>` 唤醒时间戳，未唤醒过传 `null`），以准确区分「Lead 自己刚从 `In Progress -> Merging` 交单后停机」与「本轮 `Merging` 已唤醒但中断未收口」；未提供该字段时回退到保守的 `thread.updated_at < issue.status_updated_at` 判定。动作仍为 `resume`，附带 `phase: "merging"` 和 `status_updated_at`。`tool_calls` 仍为 `t3_thread_send` 的 `mode: "queue"`，`clientRequestId` 固定为 `merge:<issue_ref>:<status_updated_at>`。编排器必须原样执行这些参数，不重写消息、不启动新 Lead、不重新生成请求标识。单个项目配置的所有 worker 共用一个全局串行 Merging 名额。

任意 Merging 候选的线程正在运行、出错、缺少时间戳，或 `thread.updated_at >= issue.status_updated_at` 时，整个合并流程等待并报告实际阻塞的 Issue 和线程。即使较晚的候选已被唤醒，也不再唤醒最早候选。空闲或中断后仍停留在 Merging 的原 Lead 不会自动重发合并请求，须先核对远端 PR 和目标分支。缺少唯一原线程、关联冲突或缺少状态修订时不派发。任意 worker 离线时保守等待，因为无法排除离线节点存在未收齐的重复或未结束合并。启用 Merging 后（约定待审与交测 hold 状态使用 `"In Review"` 与 `"Test"`），对开放的非 `Test`、非终态条目（含 `Backlog` 等未配置状态）按每批最多 25 条（规避 GitHub 100 条主扫描静默截断）读取最新 5 条真实 GitHub Project 状态变更事件，按当前 project 和最新事件识别撤回。事件必须匹配当前状态及字段更新时间，事件时间必须等于字段更新时间或最多晚 15 秒（兼容直接建入 `In Review` 的初始空 `previousStatus`）；缺失、过期、早于字段更新时间、同刻多条或隐藏 Project 等歧义不视为已确认。若最新事件表明从 Merging 直接撤回到 `In Review` / `Rework` / `In Progress` / `Todo` / `Backlog`（或清空状态、或活动线程尚未落库/缺少有效时间线事件），且原托管线程仍在运行或出错，则报告 `merging_hold_activity_pending` 并保留全局合并通道；已关联本实例托管线程的开放 Merging 条目即使中途改派 `assignees` 也继续纳入 `merging_outcome_pending` 对账保护。普通 `In Review` / `Rework` / `In Progress` / `Backlog` 的运行和错误线程在时间线确认非 Merging 来源后不阻塞其他合并。`Test` 释放合并通道。其他 `In Progress` 开发工作不阻塞合并通道。未启用 Merging 时不查询时间线。Rework 与普通派单继续使用各自既有规则。

Merging 消息要求 Lead 保持 Merging，按目标仓库 `WORKFLOW.md` 验证明确的人类授权、精确当前候选和当前 `status_updated_at`，并执行 helper 与 guard。看板状态本身不授予合并权限。启用后，CLI 仅允许从 Merging 角色转入 `Test`（或幂等保持 `Test -> Test`），拒绝 `In Review -> Test` 及 create、enroll 直接写入 `Test`，状态名忽略大小写和首尾空白；从 Merging 迁出通过 CLI 仅允许进入 `Test` 或退回 `In Review`（拒绝 `Merging -> Rework / Todo / In Progress`，避免自写 `Rework` 触发 `resume_unclaimed` 死锁）。CLI 不验证远端合并事实，Lead 仍须先完成合并核验。未启用时保留原流转行为。启用后，CLI 从 `In Review` 仅允许回到 in_progress 角色或保持原状态；`Todo`、`Rework` 等其他出口留给人类看板，既有 `Merging`、`Test`、`Done` 门禁继续适用。Merging 内禁止新增未经批准的功能改动或自行批准；仅允许按目标仓库合约在无冲突且门禁复验通过时同步目标基线，冲突或门禁失败时退回 `In Review`。只有授权且符合门禁时使用 `power-land`，结果未知时只核对、不重试。确认合并后进入 `Test`，人工反馈按合约走看板 `Rework`，不会进入 `Done`。

PowerAgent 基础模板使用 `Backlog / Todo / In Progress / In Review / Merging / Test / Rework / Done`。`In Review` 是统一人工决策暂停态，覆盖 PR 就绪、设计、权限、依赖阻塞及阶段或整单轮次上限；`BLOCKED` 仍是结论及原因，不再是看板状态。人类在原 T3 线程回复时，由原 Lead 使用带 `--from "In Review"` 的命令认领 `In Progress`，调度器不重复唤醒。人类看板 `Rework` 继续唤醒原 Lead。只有明确批准精确当前 PR 的 Project `In Review -> Merging` 才能进入合并门禁，KOMP 无候选时拒绝合并。未知已发送合并结果继续留在 `Merging` 核对，不重试。

模板轮次与 KOMP `TEAM.md`、Lead skill 对齐。首次交付（`Todo -> In Review`）最多 4 轮，`origin/master` 合并冲突同步独立 2 轮，合入后每次回归退回（`Test -> Rework`）独立 3 轮，整单累计硬上限 10 轮，拆子单元不重置。提供方容量不足、额度耗尽或冷工作树缺前置依赖，且未留下业务代码改动时不扣业务轮；连续 2 次基建中断无业务进展即暂停。具体计轮、自主推进与人工拍板边界以目标仓库当前规则为准。验证通过且审查返回 `0 P1` 时立即在已验 SHA 用 `power-deliver` 交待审 PR，不为 `P2/P3` 追加轮次。因审查返修 2 次后验证已绿但仍有争议性 `P1`，先推送标题、正文和 Workpad 标注 `[REVIEW-DISPUTE]` 及双方证据的待审 PR，再在 `In Review` 等人类裁决；争议解决前不准备合并候选、不写 `t3-merging:v1` marker。

本工具仍为纯计划器，没有额外队列、服务或数据库。每次计划需要完整、当前的全部线程及看板快照，并由单一编排器执行。同一旧快照会产生同一请求标识，执行层必须保留 T3 的请求幂等语义。快照检查不能代替跨机事务锁，不能阻止绕过编排器的手工合并，也不能独立证明人类授权或远端合并结果。模板中的 Merging 配置默认注释，启用时必须同步目标仓库合约。

### 可选的独立 QA 验收

PowerAgent 启用 `Merging` 后，可将 `QA` 加入 `hold`。`Test` 等待合并版本的真实环境业务回归，全部必测项通过后才交给独立 QA 验收。仅有本地测试、模拟环境、构建、部署成功、登录或健康检查时保持 `Test`。上线前先在看板添加 `QA`，指定唯一交接写入方，确认验收任务能消费对应版本，再同步各机器的配置并运行 `doctor`。存量 `Test` 逐单核对，无合并事件或无回归证据时不自动迁移。

```yaml
t3:
  # 仅在验收任务需要通过 CLI 打回时填写真实的独立 GitHub 登录名
  # qa_rework_login: your-qa-bot
  states:
    dispatch: [Todo]
    in_progress: [In Progress]
    resume: [Rework]
    merging: [Merging]
    hold: [In Review, Test, QA]
    terminal: [Done]
```

| 阶段 | 唯一写入方与要求 |
| --- | --- |
| `Merging → Test` | 原 Lead 核验实际合并提交，登记回归范围和版本。 |
| `Test → QA` | 原 Lead 核对 Verifier 在指定真实环境执行的业务回归记录，确认运行版本与合并 SHA 一致、必测项全部通过，保留研发负责人。仅经核准的[人工交接](QA-HANDOFF.md#人工交接)按复核范围判定，保留原始失败。已有受控 `Test → Rework` 路径继续有效。 |
| `QA → Rework` | QA 任务确认失败归因于当前交付，记录脱敏证据。CLI 使用当前令牌查询 GitHub `viewer.login`，未配置或身份不符时拒绝。 |
| `QA → Done` | 外部验收系统核对本轮全部证据，按完成关闭并回读 Issue 和看板。普通 CLI 禁止写入 Done，也不会关单。 |
| `BLOCKED`、`NOT_RUN` 或无法归因 | 保持当前阶段，只记录原因。 |

开始测试时用 `issues get <ref>` 读取并保存 `data.status_transition.id`。此 ID 必须来自当次测试开始前的快照。研发回归保存进入 Test 的事件，独立验收保存进入 QA 的新事件。任务结束后不得用新读出的事件 ID 替换旧值重试。

```bash
# Verifier 在真实环境回归通过后，由原 Lead 交接，使用本轮归档的绝对路径
symphony-t3 issue status "$ref" --from Test --to QA --from-event "$test_event" --regression-archive "$archive"
# 独立验收发现本次交付的缺陷
symphony-t3 issue status "$ref" --from QA --to Rework --from-event "$qa_event"
```

CLI 校验当前状态、同一 Project 的事件 ID 和前一状态。事件陈旧、缺失或歧义时停止。已在目标状态的 `changed=false` 只表明无需写入，不能证明本次任务成功流转。读写回读不提供原子比较交换。验收方必须串行提交同一 Issue 的结果，绑定完整 Issue、合并 SHA、实际测试版本、事件 ID、运行 ID 和证据链接。凭据与受信工作流由执行方隔离，CLI 检查无法约束直接修改看板的其他客户端。

#### 返修预算仲裁（只读试运行）

在显式设置 `t3.budget_shadow: true` 的 PowerAgent 工作流中，观察到明确的 `Test -> Rework` 后，`plan` 将这次事件的 ID 放入 `rework_event_id`、唤醒去重键和认领命令的 `--from-event`。原 Lead 使用该命令，重复或过期认领返回 3。只有成功认领且独立回读确认的返修才能进入 [PowerAgent 预算仲裁](BUDGET-SHADOW.md)。该开关独立于 QA，默认关闭。其他来源的返修沿用已有流程。试运行不发放预算，也不会使排队、合并或 QA 提前发生。

#### 真实环境回归证据

沿用 KOMP 的 `docs/testing/evidence-traceability.md` 归档，Verifier 在测试前冻结计划，运行时保存实际部署回读和脱敏业务附件。启用 QA 的 Lead 需同时更新交接指令，禁止用本地报告代填。完整通过路径的交接命令检查以下字段。

- `manifest.json` 的 `schemaVersion` 为 1，`id` 为运行 ID，`candidate.dirty` 为 false。将计划、`runtime.json` 和业务证据登记在 `artifacts`，包含相对路径 `path`、字节数 `bytes` 和小写 `sha256`。不允许链接、越界或重复路径。
- `plan.artifact` 及 `plan.sha256` 指向冻结计划。计划除原有 `schemaVersion: 1` 和 `cases` 外，记录 `issueRef`、`testEventId`、`mergedSha` 和目标 `instanceId`。至少有一个必测的 `business` 或 `browser` 业务场景。清单 `results` 必须逐项匹配计划的 ID 和证据层级，所有必测项均为 `passed`，并引用实际观察附件。
- 归档根目录的 `runtime.json` 记录 `environment: "real"`、`outcome: "PASS"`、`instanceId`、`testEventId`、`runId`、`deployedSha`、`startedAt`、`finishedAt`。实际运行 SHA 应与已核验的合并 SHA 和候选 commit 一致。时间为带时区的 ISO 8601，执行不能早于本轮进入 Test。
- 清单的 `review.decision` 必须为 `accepted`，`review.reviewer` 非空，`review.artifacts` 至少包含一个已核验的评审附件。待评审归档可触发原 Lead 复核，交接时须传入评审通过的独立副本。

证据缺失或不匹配时，交接命令退出 5 并保留 Test。CLI 校验归档的关联和完整性，真实环境观察由受信 Verifier 提供。Lead 仍需对照实际合并记录、部署回执和业务断言，禁止补造或改写报告。业务回归通过只允许移交 QA，正式验收和关单由外部验收方负责。

[回归就绪交接协议](QA-HANDOFF.md) 说明如何用 `node scripts/qa-ready.mjs` 在原件之外生成 `ready.json`，并介绍双机分工、去重、回执对账及旧单处理。`qa inventory` 只盘点 Test 事件。为 `plan` 显式传入 `--qa-inbox` 才会校验归档并选择空闲的原 Lead。只有执行阶段的 `qa claim` 会在控制目录写入尝试记录。

`plan` 不执行验收。QA 空闲时释放开发槽位，保留原会话。正常归档要求同时读到 `Done`、`CLOSED`、`COMPLETED` 和最近的 `QA → Done` 事件。已明确授权的外部回归脚本可配置 `t3.test_completion_login`，在真实回归通过后直接关单。此时也接受该账号触发的 `Test → Done`，无须补写 QA。选项默认关闭。身份依据 GitHub 的最新 ClosedEvent，而非将状态改为 Done 的 Project 自动化账号。关闭事件须在状态事件前 15 秒内，两者必须对应同一次完成。账号授权会覆盖同账号下的其他关单程序，应使用专用账号。缺少关闭事件、其他账号或其他来源状态仍报告异常。Symphony 信任该外部脚本的验收结论，不重新解析评论判定测试通过，开发 CLI 仍禁止写入 Done。非终态的 `NOT_PLANNED` / `DUPLICATE` 关闭按取消归档。异常时按下表对账。

| 报告 | 处理 |
| --- | --- |
| `qa_handoff_unverified` | 未确认最近一步来自 Test，核对来源。运行中或报错的原会话继续保护合并通道。 |
| `qa_closure_mismatch` | 关单、关闭原因、看板或事件不一致，保留会话，核对验收结果后补齐缺失动作。 |
| `rework_assignee_mismatch` | 研发负责人已超出扫描范围，核对原负责人。 |
| `ambiguous_rework_owner` | 有多个托管会话，核对唯一原 Lead 后再唤醒。 |

### PowerAgent 的 Arbiter 与 Reviewer

PowerAgent 模板将冲突仲裁和独立审查分成两次委派。Lead 仍由 worker 的 `model_selection` 选择，Builder 沿用目标仓库的配置。两次委派都只读，分别检查实际执行模型。

| 用途 | T3 role | 首选 | 备用 |
| --- | --- | --- | --- |
| Arbiter 在改动前判断双方意图和冲突风险 | `research` | GPT-6.3 Astra High | Gemini 4 Carbon High |
| Reviewer 审查验证后的候选 SHA | `review` | GPT-6.3 Astra High | 按仓库允许的条件依次使用 GPT-6.2 Astra High、Gemini 4 Carbon High |

仅当预检确认 Astra High 不可用，或服务方明确报告容量不足、额度耗尽时，Arbiter 才能切换到 Carbon High 一次。先确认原任务已停止或未启动，沿用相同的提交和证据，记录切换原因及实际模型。超时、认证失败、原因不明的 429 均不触发切换。高风险、意图不明、证据不足或无法确认执行结果时，转入 `In Review` 由人工决策，禁止换模型推翻已有裁决。

部署模板前，核对每台执行机上 KOMP 的 `team-models.md`。如存在 Reviewer 覆盖，整行使用以下顺序。Arbiter 是模板中的任务名，旧版 KOMP 不识别 `arbiter:` 配置键。

```text
reviewer: codex/gpt-6.3-astra @high -> codex/gpt-6.2-astra @high -> antigravity/gemini-4-carbon @high
```

模板只指导新启动的 Lead。更新模板不会替换已安装的工作流或切换在途会话。冲突裁决不能替代独立审查，也不改变已进入 Merging 的合并守卫。

### 只读合并预检

```bash
symphony-t3 merge preflight "$repo" "$source_sha" "$target_sha"
```

传工作树根目录及本地已有的两个完整小写 SHA-1 提交号。命令无需工作流或 GitHub 凭据，在临时裸库运行 `git merge-tree --write-tree`，仅读取目标仓库的对象，不切分支、不拉取、不执行项目自定义合并驱动。返回 `source_sha`、`target_sha`、唯一 `merge_base`、`conflict_paths` 和 `status`。两种已知结果均退出 0，调用方必须区分 `clean` 和 `conflict`。非零退出表示无法得出结论。

`clean` 只表示 Git 能完成三方合并，仍需语义审查、验证和权威合并守卫。两种结果均为 `merge_authorized: false`。任一 SHA 变化后必须重新预检。本命令不调用模型、不改码、不更新状态，不开放 `Merging → Rework`。

### `issue create` 与 `issue enroll`

- **`issue create`**：建单前先校验 `--status` 是否允许通过 CLI 写入（拒绝 `Merging`、终态 `Done` 及启用 Merging 时的 `Test`、`QA`）、是否存在于看板 `Status` 选项、仓库标签与指派人是否全部有效，校验失败直接中止，不留下孤儿 Issue。校验通过后依次完成创建 Issue、加入 Project V2、设置 `Status` 与读回核验，并在返回 JSON 中附带 `short_title`（如 `K-226 · ...`）。如果建单成功但入板或写状态失败，错误 `details.created_issue` 会带出已建 Issue 的 `ref`、`number` 与 `url`，便于用 `issue enroll` 幂等恢复而不重复建单。
- **`issue enroll`**：将已有的 `OPEN` 状态 Issue 加入 Project V2 并设置指定 `Status`（已关单返回 `issue_closed` 退出码 `5`；禁止写入 `Merging`、终态 `Done` 及启用 Merging 时的 `Test`、`QA`）。如果该 Issue 已在看板且处于目标状态，跳过写操作，避免无谓刷新 `status_updated_at`。启用 Merging 后，任何已入板且已有非空状态的 Issue 均不允许通过 enroll 跨状态改写（仅允许为空状态的半入板条目补写初始状态）；状态流转须使用带 `--from` 的 `issue status`。

### `plan --threads <path|->`

原生 `tracker` 和 `host` 令牌不允许包含空白字符；外部 tracker 必须提供非空 `scope` 和 `key`；仅合法的 GitHub Issue URL 支持纯 URL 绑定。

- **输入**：支持 JSON 文件路径或 `-`（从 `stdin` 读取）。既接受线程数组 `[...]`，也接受 `t3_thread_list` 原始响应对象 `{"currentThreadId": "...", "threads": [...]}`（自动跳过 `currentThreadId`）。
- **线程字段**：兼容 `thread_id` / `threadId`、`issue_ref` / `issueRef`、`updated_at` / `updatedAt` 以及 `list_thread_issues` 返回的 `issues` 数组。托管 Run 必须提供完整的 `issues` 数组（未关联时为 `[]`）。非托管线程（`managed: false`）不拥有执行权，也绝不阻塞 `Todo` 派单；只有显式 `managed: true` 的线程会占用并发槽位或参与 `dispatch`、`repair`、`resume`、`release`。
- **所有权与冲突隔离**：
  - 新派发的 Run 首条消息以 `SYMPHONY_T3_RUN_V1 ` 开头，后接含 `issue_ref` 与 `client_request_id` 的 JSON。编排层通过该不可变标记、旧版完整 Symphony BRIEF 或显式 `Symphony` 分组托管（`group.name == "Symphony"` 配合短标题前缀或唯一仓库关联）确认归属，并填入 `issue_ref` 与 `managed: true`。
  - 已校验主 `issue_ref` 的托管 Run 以主 `issue_ref` 为唯一权威，执行期间顺手关联的次级 `link_issue`（如 follow-up Issue）会被忽略，既不触发 `ambiguous_binding`，也不阻塞次级 Issue 独立派单。
  - 若已改名的托管 Run 丢失了主 `issue_ref` 关联，`plan` 不再全局中止，而是隔离为单线程 `binding_conflict` 报告（锁住该 Issue 防止重复派单、保留并发槽位并冻结自动变更，其他健康 Issue 正常调度）。
  - 显式主身份与完整标题冲突，或缺少显式主身份却挂了多个链接的托管线程，仍保守返回退出码 `6`（`ambiguous_binding`）。
- **无状态 `resume_unclaimed` 保护**：当处于 `Rework` 的开放 Issue 没有 `running` / `error` / 冲突阻塞，且其空闲托管线程的 `updated_at > issue.status_updated_at` 时，`plan` 输出 `report(reason: "resume_unclaimed")` 而不再重复发 `resume`，且不占用并发槽位。
- **可执行 `tool_calls`**：每个输出动作均附带可直接按序执行的 `tool_calls`：
  - `dispatch`：内联渲染 `WORKFLOW.md` Prompt，按序返回调用：`t3_thread_launch`（使用临时标题 `"[owner/repo#N]"`）、`link_issue`（本地 worker 专有，将 `"$launched.threadId"` 替换为真实线程 ID）、`t3_thread_update`（仅在 `link_issue` 成功后改名为 `K-N · ...` / `#N · ...`）、`t3_thread_group`（`action: "ungroup"`，移出继承的 `Schedules` 等分组）和 `t3_thread_organize`（`action: "unpin"`，保证不置顶）。
  - `repair`：针对仍停留在精确临时标题的托管 Run 补链和/或改短标题；处于 `Rework`、`Merging` 或终态的未关联 Run 上报 `repair_deferred`；多个候选上报 `ambiguous_repair`。
  - `qa_ready`：只读候选，`tool_calls` 为空。执行前按协议复查并领取。
  - `resume`：返回 `t3_thread_send`（`mode: "queue"`），Rework 提示原线程先认领 `In Progress` 再修改代码。Merging 提示原 Lead 执行上述合约。
  - `release`：返回 `t3_thread_organize`（`action: "archive"`）。
  - `report`：`tool_calls` 为 `[]`，供编排线程上报 Inbox（原因包括 `binding_conflict`、`thread_error`、`missing_thread_for_resume`、`orphan_thread_error`、`dispatch_thread_idle`、`resume_unclaimed`、`repair_deferred`、`ambiguous_repair`、`merging_worker_unavailable`、`merging_hold_activity_pending`、`merging_outcome_pending`、`merging_owner_missing_or_ambiguous`、`merging_owner_conflict`）。

`prompt <owner/repo#number> [--attempt N]` 保留用于手工检查和重试 Prompt 渲染。

## 退出码

| 退出码 | 错误码 |
| --- | --- |
| `0` | `ok` |
| `1` | `tracker_error`、`readback_mismatch`、`preflight_error`、`internal` |
| `2` | `usage`、`invalid_config`、`invalid_threads` |
| `3` | `state_conflict` |
| `4` | `not_found` |
| `5` | `transition_not_allowed`（含禁止自动流转到 `states.terminal` 如 `Done`）、`issue_closed` |
| `6` | `ambiguous_binding` |

## Agent 资产与脚本

- 定时编排 Skill：`priv/agent/skills/symphony-orchestrator/SKILL.md`
- 提单 / 补单 / 可选托管 Skill：`priv/agent/skills/symphony-issue/SKILL.md`
- 通用工作流模板：`priv/agent/templates/WORKFLOW.example.md`
- PowerAgent 工作流模板：`priv/agent/templates/WORKFLOW.poweragent.md`
- 团队一键安装脚本：`scripts/install.sh`（或 `make install`）

## 测试与质量门禁

运行完整验证套件（格式检查、警告即错误编译、公开 `@spec` 检查、`credo --strict`、100% ExUnit 行覆盖率、Dialyzer 与 escript 端到端冒烟测试）：

```bash
cd t3
MISE_TRUSTED_CONFIG_PATHS="$PWD" mise exec -- make all
```

注：改名会刷新线程的 `updatedAt`。在极少见的并发时序下，若改名时间晚于人工拖入 `Rework` 的时间，`resume_unclaimed` 保护会保守上报，人工核对最近一次运行完成时间后再决定是否介入即可。该无状态工具不提供跨机事务或 CAS 锁。
