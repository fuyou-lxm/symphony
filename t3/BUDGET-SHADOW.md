# PowerAgent 返修预算影子仲裁

目标是验证在什么情况下，多给一轮返修值得尝试。现有 4 / 2 / 3 分阶段预算、10 轮总上限、同 SHA 验证次数、FindPower 回填熔断和原会话人类授权规则保持不变。只读工具只从标准输入读取 JSON，向标准输出打印建议或一次派单参数。它不能调用模型、操作看板、写 Workpad 或发放额度。

## 接入边界

默认关闭。仅在 PowerAgent 的 TEAM、Lead 协议和 Workpad 已支持影子仲裁，且执行机获准启用后，在受信工作流正文中将 `Budget shadow adapter` 明确设为该机安装包内脚本的绝对路径。不要修改 `team-models.md` 或新增派发器。ming 仍负责调度，只有实际持有原 Lead 的机器评估。脚本缺失、版本不同或工作流未明确指定路径时按现行人工流程停手。

启用 QA 后，`plan` 对明确的 `Test -> Rework` 返回携带 `rework_event_id` 的原 Lead 唤醒。直接用原消息中带 `--from-event` 的认领命令。该参数只在认领时校验来源，事件不匹配或重复认领退出 3。不能移除参数重试。先保存退出码与成功回执，再用独立 `issues get` 核对同一条目的 `Rework -> In Progress` 事件。普通人工返修、QA 打回、来源缺失和未确认接单都不申请预算仲裁。

## 原 Lead 输入

在触及返修 3 轮或整单累计 10 轮时，使用**已保存**的材料。无证据时不再跑一次业务或验证。原 Lead 核对 FindPower 归因、测试窗口、候选与合入关系、Workpad 所属和人类授权。脚本不具备访问这些系统的凭证，输入应来自受信工具回读，不能采信模型自报或直接转发 Issue 正文。

| 字段 | 来源与约束 |
|---|---|
| `claim`, `claimExitCode` | 本轮认领命令的 `data`、退出码。要求 `changed=true`、`rework_event_id`、`rework_created_at` 和 `project_item_id`。 |
| `claimEventId` | 首次成功回读保存的 In Progress 事件 ID。冻结后禁止替换。 |
| `current`, `readbackExitCode` | 此刻独立执行 `issues get` 的 `data` 和退出码。必须仍是同一接单事件。 |
| `leadThreadId`, `candidateSha` | 原 Lead ID 和当前完整候选 SHA。首轮未动工时使用已核对的修复基线。 |
| `rounds` | `phase` 是本次返修已用轮次，`total` 是含此前所有阶段的累计值，`exceptionUsed` 表示是否已消费过预算例外。未知填 null，禁止用本阶段轮号猜累计值。 |
| `workpad` | PowerAgent 的 `node scripts/t3-workpad.mjs read <number>` 原输出，包含头部原 Lead 标识、唯一 gate、评论 ID、URL 和 revision。 |
| `testStartedAt`, `failure` | 此轮进入 Test 的 UTC 时间，以及对应失败评论的 `id, html_url, created_at, body`。仅接受明确返修通知，排除只分诊的熔断评论。 |
| `evidence` | 从核对过的真机 FAIL 归档提取，格式见下。摘要仅限脱敏文字，单项最多 2048 字符。 |

示例为虚构的证据片段。完整可运行的输入见 [离线用例](test/poweragent-budget.test.mjs)。

```json
{
  "realFailure": true, "containsMerge": true,
  "testId": "perf.qax.streaming-render",
  "runId": "<64 位运行摘要>", "mergedSha": "<40 位合入提交>", "testedSha": "<40 位运行提交>",
  "environment": "同一真机、浏览器版本、负载和测量窗口",
  "trend": "配对轨迹 A/B 的测量结果和证据引用",
  "attempts": "已合并 token 写入，仍有每批一次布局读取",
  "gap": "28 FPS，门槛 35 FPS",
  "risk": "LOW", "reviewDispute": false, "comparable": true,
  "progress": "attributable", "newHypothesis": true,
  "hypothesis": "写入后读取容器高度导致同步布局",
  "experiment": "固定负载，对照减少布局读取前后的轨迹",
  "stopWhen": "强制布局未下降或其他指标退化时停止"
}
```

只在可归因的改善下填 `attributable`，持续无进展填 `stalled`，无法区分环境波动时填 `unknown`。接近阈值或同一份应用代码重复测得较好数值，都不能单独证明改善。证据冲突按不可比处理。

## 评估与回放

1. `node "$adapter" prepare < input.json`。只有输出 `request` 才有候选派单。其余不派发。输入解析或进程失败，直接按人工流程停手。
2. 原 Lead 核对本机可用模型、T3 已有派单及原 Workpad。使用返回的固定 `clientRequestId`，同一键只允许一次全新、只读、独立的 Astra High 任务。已有任务、结果未知、模型不可用时不重发、不切 Carbon。不得给子任务任何写权限。超时不继续占用开发槽位。
3. 重新核对候选、归档和 Workpad，刷新 `current` 与退出码。在输入中增加 `response`，由宿主派单记录提供 `clientRequestId, providerInstanceId, model, reasoningEffort, status`。仅 `reply` 取模型返回的 JSON，含 `digest, recommendation, rationale`。执行 `node "$adapter" review < response.json`。不能用模型生成执行元数据。缺少可核验回执时不采用其意见。
4. `STALE` 只对账，`SKIP` 不重复派单或记账。触顶时 `EXTEND` 只建议追加一轮，`STOP` 建议停止，`HUMAN` 请求人工判断。**全部结果均为 `authorized=false, grantedRounds=0`**。请求只在准备阶段出现，回放时不执行请求。
5. 在正常暂停更新时原样保留已有标记，附上新的 `marker`（若有）、累计轮次、脱敏依据及证据引用。只把摘要写到 Workpad，模型原文留在 T3。按原 revision 写入并回读，未知结果只对账。暂停在 In Review，等待原会话人类明确授权。去重依赖单写者、稳定请求 ID 和保留的记录，未提供跨机原子事务。

本地运行 `node --test test/poweragent-budget.test.mjs`。完整 `make all` 还覆盖本地 GraphQL 模拟、真实 escript 认领与建议工具衔接。两者均不调用线上模型或看板。
