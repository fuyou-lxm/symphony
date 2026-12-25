# Test 回归就绪后唤醒原 Lead

适用范围为明确启用 QA 的工作流。GitHub Project 保留状态，KOMP 提供归档，ming 的单一编排器负责调度，原 Lead 负责交接。此功能需要为编排器显式传入 `--qa-inbox`。只升级程序不会改变日常巡检。

## KOMP 发布约定

1. 原 Lead 在回归开始前冻结完整 Issue、当前 Project 的 `Merging → Test` 事件、已合并 SHA、指定实例和必测范围。保存原 Lead 的 worker 与 thread ID。待评审归档的计划还须包含 GitHub 的 `projectItemId` 和原 Lead 的 `leadThreadId`。若计划指定了非空的 `projectId`，须与 GitHub Project 一致。后续 master、单项指标和失败归因标签均不能替代冻结记录。
2. Verifier 核对实际部署、真实业务、上下游构建、完整结果和清理。沿用 [归档要求](README.md#真实环境回归证据)，先运行 KOMP 的 `check-evidence-archive.mjs <归档绝对路径>`。只有真实回归 PASS 且必测项全通过，才能发布就绪标记。采集器保留 `review: {"decision":"pending","reviewer":null,"artifacts":[]}`，不得自行批准。待评审归档只允许唤醒原 Lead 复核。已经过评审的完整 `accepted` 归档也可沿用。
3. 在原 Lead 主机保留 KOMP 的不可变原件 `runs/<runId>/`。为 ming 的唯一控制目录准备一份完整副本。若原 Lead 在 kang，先把相同归档交付到 kang 并核验，再把可供检查的完整副本交给 ming。只传路径、摘要、Jenkins 链接或聊天消息均不足以触发。子目录应使用规范绝对路径，目录权限 0700，文件 0600。运行 ID、实例和线程标识使用字母数字及 `_:.%=-`，路径段使用字母数字及 `_.+-`。
4. 在收件箱的隐藏暂存目录完成副本写入和校验。最后添加下列 `ready.json`，再把目录原子改名为控制目录下的可见直接子目录。封存后不可覆写。标记不列入清单，`manifestSha256` 是原始 `manifest.json` 文件字节的小写 SHA-256。保留原始凭据在受保护的执行环境中，归档只收脱敏证据。

### 从 KOMP 生成标记

取 KOMP `collect` 返回的单条 JSON 结果或索引中对应的一条记录。原件须在原 Lead 主机通过 KOMP 校验，且原 Lead 可读。在控制机的 `t3/` 目录执行以下命令。传入的 `stage` 是已经复制完整、尚未发布的独立隐藏目录。使用工作流中的 GitHub Project 节点和已核实的原 Lead 机器 ID，单机无 workers 时使用 `default`。

```bash
umask 077
marker=$(node scripts/qa-ready.mjs "$project_id" "$worker" "$stage" < "$projection") &&
  (set -C && printf '%s\n' "$marker" > "$stage/ready.json")
```

仅在命令退出 0 且复核副本通过后原子发布。生成器从冻结计划获取 `threadId`，核对投影、计划与清单摘要，只输出标记。它不复制附件、不操作看板、不发送消息。禁止向原始归档添加 `ready.json`，KOMP 会拒绝清单外的文件。原 Lead 从 `archiveDirectory` 评审原件并在原有目录结构中创建副本。

以下为虚构示例。实际字段须取自本轮观测。

```json
{
  "schemaVersion": 1,
  "projectId": "PVT_example",
  "issueRef": "Acme/PowerAgent#248",
  "testEventId": "PVTISC_example",
  "runId": "run-248-01",
  "mergedSha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "instanceId": "stage-a",
  "manifestSha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "reviewDecision": "pending",
  "planSha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
  "outcome": "PASS",
  "worker": "kang",
  "threadId": "mcp:launch:original",
  "archiveDirectory": "/private/qa/runs/run-248-01"
}
```

待评审归档必须提供原 Lead 主机上的绝对路径。兼容旧的 `workerArchive`，同时提供两个字段时要求一致。ming 为原 Lead 主机时，规划和领取均校验原件与副本，拒绝收件箱内部路径、附件变化和清单摘要不一致。kang 为原 Lead 主机时，ming 校验本地副本，原 Lead 在 kang 复核原件及摘要。旧的本地已评审归档未指定路径时，仍使用原有的本地交接方式。线程快照内的 `projectId` 对应该机器的 T3 项目，与标记里的 GitHub Project 节点分开核验。

## 编排器与原 Lead

```bash
symphony-t3 --workflow "$wf" plan --threads - --qa-inbox "$inbox" < "$snapshot"
# 仅在正式执行且取到新快照后，才可领取本次唤醒
symphony-t3 --workflow "$wf" qa claim "$claim_id" --threads - --qa-inbox "$inbox" < "$fresh_snapshot"
```

- 只在 ming 执行。按随包编排 skill 读取所有分页、原生绑定和启动标记。多机快照外层增加 `"observedWorkers":["ming","kang"]`，只列读全的 worker。任一机器不可达、缺页或归属不唯一时不唤醒。不要同时在 kang 启用第二套控制目录。
- 按原 Lead 的机器扣一个普通槽位，排在 Rework 后、Todo 前。原 Lead 在忙、等待输入、存在未完成请求或后台任务时不发消息，不抢占、不改派。Test 不使用全局 Merging 通道。
- `plan` 只读。每个 `qa_ready` 候选的 `tool_calls` 为空。执行时重新观察全量快照，用原 `claim_id` 调用 `qa claim`。该命令重新计算计划、复核单条 Project 事件并排他创建一次尝试记录，成功后只返回一条给原 Lead 的 `t3_thread_send`。立即复读空闲状态，若有变化则停止并对账。T3 没有原子式的仅空闲发送，最后一次读取与发送之间仍可能发生状态变化。不得在已知忙碌时排队或插话。
- 请求 ID 绑定 Project、Issue、Test 事件、run ID。同一归档复制多份只产生一个候选。不同结果冲突时报告 `qa_ambiguous_evidence`。变更版本、附件或必测项无法通过校验。不能把手工编辑的标记作为可信执行证明。
- 单个控制目录通过 `.qa-attempt-<周期摘要>` 跨进程排他，整轮 Test 最多自动领取一次。保留记录和原归档。回执不明或已领取仍停留在 Test 时报告 `qa_outcome_pending`，先对照原线程中的 `SYMPHONY_T3_QA_V1` 请求 ID、执行回执、Project 事件和归档。禁止删除凭据、替换事件 ID 或自动重发。领取后尚未发送即中断也按此处理。若确认未送达，由负责人单独裁定恢复。不同目录间无分布式互斥。
- 原 Lead 对照 Workpad、真实运行实例、合并 SHA、完整必测范围和原始附件。若 `review_decision=pending`，保留原归档只读。评审通过后在收件目录之外另存同一运行的副本，保留计划、部署与业务证据，将 `previous.id` 设为同一运行 ID，并核对 `previous.manifestSha256` 与原始摘要一致。评审记录 `review/lead-review.json` 须列入清单和 `review.artifacts`。CLI 核验运行 ID、摘要格式和评审附件完整性，KOMP 与原 Lead 负责比对原件。禁止将副本放回收件目录。
- 原 Lead 对已评审归档运行 `check-evidence-archive.mjs <已评审归档绝对路径> --require-pass`。核实评审人、评审附件和清理结果。通过后用该归档执行 [Test → QA 交接](README.md#可选的独立-qa-验收)，读回新的 QA 事件。交接存疑时保留 Test 并报告。已确认的失败沿用现有返修流程。编排器不写看板，研发不操作 Done 或关单。

## 只读盘点与旧单

`symphony-t3 --workflow "$wf" qa inventory` 只读取开放的 Test 单，不读取归档，不领取、不发消息。返回各类数量和每单的完整引用、原事件 ID、前态及状态更新时间。

| classification | 处理 |
| --- | --- |
| `from_merging` | 有可验证的当前事件。仍须取得本轮完整真实回归证据。 |
| `missing_previous` | 事件存在但前态为空，保留 Test。 |
| `other_source` | 例如从 In Review 直接进入，保留 Test。 |
| `unverified_event` | 未查到可信当前事件，或存在冲突、歧义。先复查单条时间线。 |

后面三类逐单核对 Project、历史记录、实际合并提交、Workpad、原 Lead 和部署情况。若无法恢复可信事件，须单独取得该单重新交测的授权，由负责人按受控流程重新核验合并并产生真实的新 Test 周期。重新冻结计划、部署核验和执行回归。禁止伪造事件、将旧报告绑定新周期、批量挪列或直接关闭。

## 已授权外部回归的直接完成

受信工作流可用下列独立选项授权外部回归账号。普通研发交接仍沿用上文的 Test → QA。

```yaml
t3:
  test_completion_login: xxh890324
```

仅在本轮真实回归全部通过且有权收口时，由该外部脚本按完成关闭 Issue。GitHub Project 将 Test 同步为 Done 后，Symphony 用最新 ClosedEvent 的账号与时间核对并归档原会话。关闭事件须位于当前状态事件前 15 秒内，关闭原因必须为 COMPLETED。失败、未执行或证据存疑不能关闭。脚本保存验收证据，Symphony 不从评论中的 PASS 文字推断结论。

该选项信任 GitHub 账号，无法区分同账号下的不同程序。其他账号、非 Test 来源或缺失关闭事件继续对账。QA → Done 的现有路径保留，开发 CLI 的 Done 禁写保持生效。对已获该例外授权的历史关单可只读核对原事件，不补写 QA、不重开或再次关闭。

## ming 定时巡检接入

在 `~/.config/symphony-t3/poweragent/reconcile.json` 中设置 `qaInbox` 为同目录下 `qa-inbox` 的绝对路径。目录由当前用户持有，权限 0700，禁止符号链接。KOMP 发布方的 `qaPilot.inbox` 必须使用同一路径。`reconcile/inbox.json` 只记录桌面通知。

- `/usr/bin/python3 -B scripts/reconcile.py` 只读试算。定时任务沿用原有 `--apply`，可从 `reconcile/latest.json` 的 `qaInboxEnabled` 确认接入。试算不会领取。
- 仅为 ming 原 Lead 自动领取。必须成功观察 ming 和 kang，确认唯一归属。每次只处理一个 QA 候选，其他任务下轮重新规划。领取前刷新双机快照，领取前后检查原 Lead，执行器在发送前再次读取。若结果不明，按上文核对尝试记录。kang 原 Lead 尚未接入自动领取。
- 停用时在控制器空闲且没有在途任务时移除配置中的 `qaInbox`，保留收件箱、原件和全部尝试记录。不要同时开启旧调度器。

## 人工交接

在已启用 QA 的项目中，只有原 Lead 能用原来的 `issue status` 命令主动交接。此路径不发布 `ready.json`，不触发领取、唤醒、重新派发或发布。没有人工复核文件的完整通过路径保持原规则。

1. 核对原 Lead、开放的项目条目和当前唯一的 `Merging → Test` 事件。KOMP 校验同一次运行的主计划、实际计划、版本、实例、消费记录、业务原件、恢复、独立零残留和撤权证明。两份计划保留原始必测标记。只支持 v2 精确版本下真实双身份通过，问答在提交前失败且持久化未运行，两者经人类明确批准延期。缺失的运行证据不得补写为成功。
2. 独立复核人确认原始失败、延期范围及清理结果，KOMP 生成独立私有目录。交接记录 `manual-qa.json` 包含原事件、项目、原 Lead、合并与部署版本、运行标识、两份计划摘要、独立复核人及结论。交接范围只把双身份列为必测。附件表将同层文件名映射到原始字节 SHA-256。保留原始附件，禁止在看板或仓库中披露私有回执。
3. 协调方在核验授权、独立复核结果及 KOMP 交接前检查后，独占新建 `~/.config/symphony-t3/manual-qa/<事件摘要>.sha256`。文件名使用原 Test 事件 ID 的 UTF-8 字节（无换行）的 SHA-256，内容为记录文件原始字节的 SHA-256 加一个 LF。摘要均为小写十六进制。登记目录与归档分开保存，目录 0700、文件 0600，均归本机操作账号所有。协调方须核实原 Lead 的会话归属及本次调用身份。CLI 比对计划中的 Lead 绑定，无法区分共用本机账号的不同会话。登记目录和归档不得嵌套，各级路径不得含链接。CLI 只读登记，不接受从归档或命令参数指定信任来源。不得自行批准、覆盖登记或从失败归档自动生成批准。
4. 原 Lead 使用原事件 ID 和私有目录绝对路径运行 [Test → QA 交接](README.md#可选的独立-qa-验收)。CLI 验证已登记的决定、项目事件、两份计划、结果与原始附件摘要，写入前再查原事件。人工材料无效时拒绝。保留意图和回执，独立回读同一条目的新 `Test → QA` 事件，核验 `changed=true` 后归档登记及复核材料。结果不明停止对账，禁止重发。QA 仅表示交由人工验收。
