# BTC 5M 第五阶段 D8 源码独立审查报告

- 日期：2027-01-01
- 项目仓库：`<LOCAL_REPO_ROOT>`
- 分支：`qa/d8-review-remediation`（本地，未 push）
- 审查基线：`3af80d9ef46c601b4b3dc2e7c06272278465a273`（`main`）
- 第四阶段 D8 修复提交（审查对象）：`ea28fb519a3c7da82f7566fc66b4fc0508818809`
- 第五阶段 R1 展示排序小提交：`88a02db0f753fd2054bc9fdeca4b71fa21dcbeb1`
- 第四阶段 DDL/设计文档（只作为 D4 背景，不在本报告源码审查范围）：`deliverables/qa-phase4-2027-01-01/`

## 0. 审查方法、独立性与证据分类

- **实际审查对象**：使用 `git diff 3af80d9..ea28fb5` 与当前工作区源码逐文件阅读，不以第四阶段实现报告或测试通过代替代码检查；重点逐项检查 `timestamp.zig`、`orderbook.zig`、`clob_messages.zig`、`rest.zig`、`monitor_service.zig`、`json_out.zig`、`bookAudit.ts`、`types.ts`、`SystemStatusView.tsx` 9 个文件；同时核对 `scripts/smoke.ts`、`bookAudit.test.ts` 与 8 个文档变更。
- **关于第二独立 reviewer**：本环境工具清单没有独立的代码审查子代理/独立 reviewer 工具（`tool_search` 未提供此类工具）；**未伪造“独立 reviewer 已审查”结论**。本报告是对原始 diff 的只读静态复核 + 实际测试证据核对，不等同于第二独立 Agent 的审查。该限制本身标记为 **UNKNOWN（独立 reviewer 工具不可用）**，供 ChatGPT 评审时决定是否需要另行人工/外部 reviewer 复核。
- **证据分类约定**（每个结论标注）：
  - `[静态]`：直接阅读源码/diff/DDL 得到的结论；
  - `[测试]`：本阶段实际运行命令的结果（日志在 `deliverables/qa-phase5-2027-01-01/evidence/`）；
  - `[推断]`：基于代码路径/测试做的风险或性能推断，未经生产流量验证。
- **判定标签**：`PASS` / `FAIL` / `UNKNOWN` / `NOT APPLICABLE` / `UNREACHABLE`。

## 1. 变更文件总览（`3af80d9..ea28fb5`，17 个文件）

`git diff --name-status 3af80d9..ea28fb5`：

| # | 状态 | 文件 | 类别 | 审查说明 |
| --- | --- | --- | --- | --- |
| 1 | M | `.ai/CURRENT_STATE.md` | 文档 | 第四阶段状态记录 |
| 2 | M | `.ai/DECISIONS.md` | 文档 | 追加 ADR-061（R1–R8 修复记录） |
| 3 | M | `.ai/DESIGN.md` | 文档 | 前端审计展示自查记录 |
| 4 | M | `.ai/HANDOFF.md` | 文档 | 第四阶段交接 |
| 5 | M | `.ai/TASKS.md` | 文档 | 第四阶段任务勾选 |
| 6 | M | `README.md` | 文档 | 测试计数/说明更新（本阶段 R1 后计数再 +2，见 §6） |
| 7 | M | `scripts/smoke.ts` | 脚本 | `HealthShape`/`bookAudit` 新字段适配与 starved/error 分支；仅 typecheck/build，未见运行期 smoke（本阶段 SKIP） |
| 8 | M | `src/monitor/clob_messages.zig` | Zig | `parseTimestamp` 委托共享 `timestamp.zig`；见 §2.3 |
| 9 | M | `src/monitor/orderbook.zig` | Zig | 审计原因/资产状态字段、content_version、R8 errdefer 与测试；见 §2.2 |
| 10 | A | `src/monitor/timestamp.zig` | Zig（新增） | 统一时间戳解析/窗口/测试；见 §2.1 |
| 11 | M | `src/net/rest.zig` | Zig | REST `timestamp_invalid` 与共享解析；见 §2.4 |
| 12 | M | `src/server/json_out.zig` | Zig | `bookAudit` 新字段/旧混合字段/`starvedAssets` 输出（本阶段 R1 排序修改）；见 §2.6 |
| 13 | M | `src/server/monitor_service.zig` | Zig | R1–R8 核心逻辑、线程安全、计数与测试；见 §2.5 |
| 14 | M | `web/src/__tests__/bookAudit.test.ts` | 前端测试 | D8 口径 + R1/R4/R7 合成测试（20 pass/92 expects） |
| 15 | M | `web/src/bookAudit.ts` | 前端 | 纯函数指标口径/状态/摘要；见 §2.7 |
| 16 | M | `web/src/components/SystemStatusView.tsx` | 前端 | 在途/饥饿展示与文案；见 §2.9 |
| 17 | M | `web/src/types.ts` | 前端类型 | additive 字段类型；见 §2.8 |

统计：17 files changed，1912 insertions(+)，228 deletions(-)（`ea28fb5` 提交）。

## 2. 关键文件逐项源码审查（含文件/函数/行号）

### 2.1 `src/monitor/timestamp.zig`（新增，141 行）— R3

- `[静态]` 注释（L1–11）明确唯一输出单位为 **UTC epoch milliseconds**；合法窗口 2000-01-01T00:00:00Z（含）到 2100-01-01T00:00:00Z（不含）；窗口外不按 magnitude 猜测。
- `[静态]` 常量 L17–23：`MIN_EPOCH_SECONDS=946_684_800`、`MAX_EPOCH_SECONDS=4_102_444_800`、`MIN_EPOCH_MS=946_684_800_000`、`MAX_EPOCH_MS=4_102_444_800_000`。
- `[静态]` `normalizeEpochValue` L45–53：秒分支 `>= MIN_EPOCH_SECONDS and < MAX_EPOCH_SECONDS` → `raw*1000`；毫秒分支 `>= MIN_EPOCH_MS and < MAX_EPOCH_MS` → 原值；其余 `.invalid`。两窗不重叠且端点规则一致（下界含、上界不含）。
- `[静态]` `isValidTimestampMs` L39–41 与毫秒窗口完全一致；`parseJson` L64–78 处理 null→missing、integer、整数值 float（finite/floor 检查/越界检查）、number_string/string（trim+parseInt64）、其他类型 invalid；`parseJsonOptional` L81–83 仅兼容旧调用。
- `[测试]` 两个 `TEST DATA ONLY` 测试 L85–141：字符串/数字秒与毫秒/浮点整数；边界 `946684800`/`4102444799`/`946684800000`/`4102444799999` 合法，`4102444800`/`4102444800000` 等非法；实际随 Debug/ReleaseFast 250/250 通过。
- `[静态]` R3 检查结论：内部单位、秒/毫秒窗、inclusive/exclusive 注释与测试一致、清晰；**未扩大窗口**。`[推断]` 若未来需要 2000 年前/2100 年后历史数据，应单独修订协议契约/常量/测试（ADR-061/接口契约变更），当前代码没有隐式扩展点。**R3：PASS**。

### 2.2 `src/monitor/orderbook.zig` — R1/R2/R8 数据结构与 replay 异常

- `[静态]` `AuditDeferReason` L156–176：7 种原因与 `wire()` 字符串；`OrderBookState` L178–251：`content_version` L211、`pending_dropped_changes` L233、`last_replay_error_dropped_changes` L241、审计调度/饥饿字段 L242–249。
- `[静态]` `markContentChanged` L253–255、`isAuditStable` L258–260：`synced && gap == null && invalid_reason == null && resync_state == .none`；mutation 点（applySnapshot L530、gap/seq/applyPriceChanges L821/863/899、tick_size L955、audit-mismatch L1035、resync 分支 L1157/1165/1172/1192/1224/1240/1268）均递增 content_version；`best_bid_ask`/`last_trade_price` 不递增（符合 R1 设计，不至于活跃行情被无意义延后）。
- `[静态]` `replayPendingChangesDetailed` L1147–1270 与 `applyRestResyncBaselineDetailed` L1278–1280：errdefer L1151–1158 保存交接 dropped、`clearPending`、`synced=false`、`resync_state=.dropped`、`last_incomplete_reason=.replay_error`、`markContentChanged()`；只有 `.empty`/`.replayed` 才复位 `.none`。
- `[测试]` `D8-H` L2187（缓冲恰好 512 不溢出）、`D8-I` L2226（超过容量精确计数 7 且 fail-closed）、`D8-R8` L2273（allocator failure 覆盖 before/after partial）实际在 Debug/ReleaseFast 250/250 通过。
- **R8 overflow+exception 控制流分析（见 §4）**：`last_replay_error_dropped_changes` 在可达错误路径恒为 0；判定为**防御性交接字段（当前对非零 overflow error 不可达/非活跃统计字段）**，不建议把它当作已生效的 overflow 异常计数；子场景标记 **UNREACHABLE**。

### 2.3 `src/monitor/clob_messages.zig` — R3

- `[静态]` 导入 `timestamp.zig` L9；`parseTimestamp` L121–123 由旧 `parseNumeric + magnitude` 改为 `timestamp_mod.parseJsonOptional(value)`。
- `[静态]` 变更删除了旧 `parsed < 100_000_000_000` 猜测逻辑；缺失/非法均返回 null（旧行为兼容），调用方 `applySnapshot`/`handleFeedEvents` 对 null 维持既有处理；旧窗口外值不再被猜测转换（R2/R3 所需 fail-closed）。**PASS**。

### 2.4 `src/net/rest.zig` — R2/R3

- `[静态]` `RestBookSnapshot.timestamp_invalid` L29（默认 false，additive）；`fetchBooks` L275–291：`obj.get("timestamp")` 缺失 → `.missing`，存在则 `timestamp_mod.parseJson`；`ts_invalid = ts_parse == .invalid`；写入 snapshot。
- `[静态]` 行为区分：字段缺失/显式 null → `timestamp=null, timestamp_invalid=false`（审计 `missing_rest_timestamp`）；存在但非法 → `timestamp=null, timestamp_invalid=true`（审计 `invalid_timestamp`）；秒/毫秒合法 → 归一化 ms。
- `[测试]` `rest.zig:882` 测试 A–F 六种输入（秒字符串、毫秒数字、非法字符串、0、缺失、带小数秒）已在 250/250 中通过；**PASS**。

### 2.5 `src/server/monitor_service.zig` — R1–R8 核心

- **配置/计数定义**：L62–68 审计补偿默认值（base 1000ms、max 8000ms、failure retry 5000ms、starve after 5 次/60000ms）；L288–314 计数器注释（inFlight gauge、attempted 终态计数、resync 精确单位）；L300 `audit_in_flight`、L313–314 `resync_incomplete_total`/`resync_overflow_changes_total`。
- **R6 内部错误同步**：`noteInternalErrorLocked` L514–521（`self.internal_errors += 1`、`notifyChange()`、60s 限频日志、调用方必须持锁）；`noteInternalError` L524–528（自行 acquire/release，不递归）。全仓生产调用点全部 locked helper（行号/调用上下文表见第四阶段 `R6-调用点同步审查表.md`，本阶段复核调用点未增加）；`getStateJson` L2204 起、`getHealthJson` L2281 起持同一 `Service.mutex` 读取。无已持锁再加锁路径；`notifyChange` 为无锁原子 `fetchAdd`（L402–404），不会死锁。**PASS（静态+既有 synthetic 并发测试 `monitor_service.zig:4795` 实际通过）**。
- **R8 replay 异常计数**：`applyResyncSnapshotsLocked` L1428–1526：正常 `.empty/.replayed` 恢复日志+notify；`.incomplete` L1466–1495 `resync_incomplete_total +=1`、`resync_overflow_changes_total += replay.dropped_changes`、1s 退避、同原因去重告警；异常分支 L1498–1524 读取/清零 `last_replay_error_dropped_changes`、`noteInternalErrorLocked("resync.replay")`、synced=false、退避、incomplete 恰好 +1、overflow += dropped、同原因去重告警。`[静态+测试]` `monitor_service.zig:5054` service 级 allocator failure 循环测试通过，确认重试不再消费旧 pending，incomplete 保持 1。
- **R1 审计补偿/饥饿/公平**：`auditCompensationBackoffMs` L1528–1537（base 到 max 翻倍封顶）；`resetAuditDeferralLocked` L1539–1545；`recordAuditDeferredLocked` L1547–1569（首次延后时间、计数 `+|=`、末次时间/原因、阈值 5 次或 60s 置 starved、仅跃迁 warn、设置 `next_due = now + backoff`）；`recordAuditSuccessLocked` L1571–1578（清零 + 正常 30s + 恢复 info）；`recordAuditFailureLocked` L1580–1583（失败 5s 重试）；`stepAudit` L1638–1785（持锁扫描 `subscribed_assets` 选最早 `audit_next_due_at <= now`、同 due 按 assetId 字典序；start-defer 不发 REST；全局最小间距检查；发起前 `audit_in_flight+=1` + notify；锁外 `fetchBooksWithTimeout`；返回后持锁做屏障判断/比较）。
- **R2 时间戳屏障**：`auditLocalTimestampReason` L1610–1614；`auditStartDeferReason` L1616–1620（本地缺失/非法优先 deferred，不发 REST）；`auditReturnDeferReason` L1622–1636（本地时间戳、REST invalid/missing、`isAuditStable`、`content_version`、`rest_ts < local_ts` 顺序检查，任一失败 deferred）；`stepAudit` L1725–1775 对 strict/degraded 共用此屏障，仅两者都不触发才比较；真正内容差异仍走 `markBookAuditMismatch` → `audit-mismatch` 事件（L1741–1745、1763–1767、1781–1784），未关闭检测。**PASS（静态+测试 `monitor_service.zig:4544`）**。
- **R4 计数生命周期**：`finishAuditLocked` L1585–1608：若 request_started 且 inFlight>0 则 -1；`audit_attempted += 1`；唯一 switch 到 executed_strict/executed_degraded/deferred/failed，分别更新对应计数；deferred/failed 设置资产补偿/重试；最后 `notifyChange()`。`stepAudit` 起始即延后（L1674–1678）调用 finish(... request_started=false)，不发 REST、inFlight 不变但 attempted/deferred 增加；REST 发起时 L1689 `audit_in_flight += 1`、L1691 notify；返回三个终止分支（错误、缺快照、返回后处理）均 `request_started=true`。`[静态]` 分区不变量在每次 finish 提交中原子保持（单一 mutex）；`[测试]` `monitor_service.zig:4602` hold REST 中间态/结束态 API 读取通过；**PASS**。
- **R5 缓存失效**：`finishAuditLocked` 末尾 L1607 `notifyChange()`；stepAudit 发起请求 L1691 notify；`applyResyncSnapshotsLocked` 恢复/不完整/异常路径 L1463/1473/1508 notify；`noteInternalErrorLocked` L516 notify；`getStateJson` L2208–2210 用 `change_version` 判定缓存。`[测试]` `monitor_service.zig:4684` 无新 feed 事件下连续 state 读取覆盖 executed/deferred/failed；**PASS**。
- **R7 兼容**：`json_out.zig` legacy 公式见 §2.6；`monitor_service.zig:4839` 5m/15m 多资产 3 events + 7 overflow → legacy 10 测试通过；**PASS**。
- **静态风险/边界**：`stepAudit` 起始即延后路径在锁内调用 `finishAuditLocked`（其中 `notifyChange` 无锁原子、无 DB 调用）安全，但该分支仍为 `asset_copy` 做了堆分配再释放（L1669 附近，性能小开销，非缺陷）；REST 等待期间不持 `Service.mutex`（L1692 release → L1726 reacquire），满足行情不被阻塞要求。[推断] 生产负载下公平性/延迟需后续实盘观测，不由合成测试证明。

### 2.6 `src/server/json_out.zig` — R1 展示排序/R4/R7

- `[静态]` `lessThanAssetId` L583–585 + `writeBookAuditJson` L587–641：现在扫描 `subscribed_assets` 时把 `audit_starved` 资产的 assetId 收集到 `std.ArrayList([]const u8)`（L592–598），`std.mem.sort` 升序（L600），`starved_count` 等于该列表长度（L601），`starvedAssets[]` 按排序列表输出（L622）；`auditStarved=starved_count>0`；之前业务字段/旧混合字段公式 `legacy_resync_dropped = incomplete +| overflow`（L591/607）未变。
- `[静态]` `writeBookAuditJson` 增加 `alloc` 参数；`writeMonitorState` L545 传入已有 `alloc`；`writeHealth` L673 增加 `alloc` 参数并在 L738 调用；调用点 `monitor_service.zig:2289` 与 `json_out.zig:1894` 测试更新，编译/全量测试通过。
- `[静态]` 性能/分配：无 starved 资产时 `ArrayList` 不分配；k 个 starved 时每次序列化一次 O(k) 指针数组分配 + O(k log k) 排序；k 受当前订阅资产数约束（服务窗口/订单簿有界；新增 128 资产 stress 测试实际通过且 `std.testing.allocator` 无泄漏）。`/api/state` 有缓存，仅缓存失效时重新序列化；`/api/health` 每次请求序列化，O(k log k) 对百级资产为微秒级。[推断] 极端订阅数极大时每次 health 有一次性分配，但受有界资产数保护，不构成无界增长。
- `[测试]` 新增 `monitor_service.zig:5106`（插入顺序反序/混杂，state/health 重复 5 轮解析 `starvedAssets` 严格升序）与 `:5144`（128 资产置换插入，3 轮均升序、无泄漏）；实际随 250/250 通过。**R1 展示顺序 PASS（小提交 `88a02db`）**；R7/PASS。
- `[静态]` 未改变调度算法/计数语义：R1 改动只触及展示排序、计数改由排序列表长度得出（与原计数同一集合）、`writeHealth` 参数传递；`stepAudit`/`recordAuditDeferredLocked`/counters 未改。

### 2.7 `web/src/bookAudit.ts` — R1/R4/R7

- `[静态]` 头注释 L1–17 明确单位/gauge/分区/延后原因/starved 语义/旧字段 deprecated；接口 L20–52；`BookAuditStatus` L54–62 增 `starved`；`computeBookAuditDegrade` L104–223：
  - `inFlight` L115 仅 `countOrNull` 并放 `base`，不参与 `partitionInvalid`（L164–168）/`countsValid` 只要求非负整数（L159），符合 R4 不判 invalid；
  - `starvedInvalid` L169–171：`starvedCount>0 && auditStarved===false` 或 `starvedAssets.length>0 && starvedCount===0` → invalid；`isStarved` L192–193：count>0 或 `auditStarved===true && starvedCount!==0`；executed==0 时 error 优先于 starved 优先于 empty（L195–204），executed>0 时 error > starved > full_degraded > watch > normal（L207–213）；
  - `deferredRate = deferred/attempted` 零分母 null（L188–191）；旧服务端 missing 字段返回 null/空数组，不伪造 0；旧 `executed/skipped` 路径保留。
- `[静态观察，非阻塞]` `auditStarved===true` 且 `starvedCount===0` 且 `starvedAssets=[]` 的互相矛盾 payload：`starvedInvalid` 当前不判 invalid，`isStarved` 也为 false（会按 normal/empty 显示）。后端 `json_out` 恒以 `starved_count>0` 导出 `auditStarved`，旧服务端则两者均缺省，因此正常同构数据不会触发；属前端对损坏/第三方不完整 payload 的边界校验缺口，风险低，本阶段未扩大范围修改，记录供后续决定。**R1/R4/R7 前端 PASS（带此观察项）**。
- `[测试]` `bookAudit.test.ts` 20 pass/92 expects（含 D1 旧用例全部保留）；`[推断]` 纯函数无运行时副作用。

### 2.8 `web/src/types.ts` — 兼容类型

- `[静态]` 新增 `BookAuditStarvedAsset` L282–288；`MonitorState.bookAudit` L305 起 additive `inFlight`/`auditStarved`/`starvedCount`/`starvedAssets`/`resyncDroppedDeprecated`；`HealthResponse.bookAudit` L407–413 与顶层 L422；旧字段保留；全部新字段 optional，旧服务端 JSON 可继续解析。`BookAuditStarvedAsset` 与 `bookAudit.ts` L20–26 结构一致（轻微重复定义，维护需同步，非缺陷）。**PASS**。

### 2.9 `web/src/components/SystemStatusView.tsx` — 展示

- `[静态]` `auditToneAndLabel` 增 `starved` → warn「审计饥饿」(L362)；`BookAuditSection` 解构新字段；新增「在途审计请求」事实行 L478（字段缺失显示旧服务端提示，不判异常）；延后文案补充时间戳缺失/非法/快照更旧；新增「审计饥饿资产」事实行 L530（说明覆盖不足、不伪造 mismatch/executed；旧服务端显示未上报）；旧 `resyncDropped` 文案改 deprecated 说明 L548–549；invalid 区块说明 `inFlight` 不参与分区；`starved` 告警块 L599 起展示 starvedCount 与前 4 个 `starvedAssets`（后端已排序，展示稳定，超出显示“等 N 个”），无新图标库/渐变/UI 库。
- `[静态]` 若 `starvedCount==null` 且 `auditStarved==true`（异常 payload）告警文案首项显示 `—`；正常后端不会产生（见 §2.7 观察项）。**R1/R4/PASS（展示层；本阶段未做新浏览器截图，见 §5）**。

## 3. R1–R8 逐项判定

| 项 | 判定 | 静态审查要点 | 实际测试证据（phase5 重新执行） |
| --- | --- | --- | --- |
| R1 审计饥饿/公平调度/展示排序 | **PASS** | 资产级 due/补偿/starved；最早到期+字典序公平；展示排序仅 json_out 变更（`88a02db`）；`starvedAssets` 稳定升序；不改调度/计数 | Debug 250/250、ReleaseFast 250/250；`monitor_service.zig:4251/4360/5106/5144` 全部通过 |
| R2 缺失/非法/更旧时间戳禁止 mismatch | **PASS** | 起始/返回双重时间戳检查，strict/degraded 共用；无 REST 请求起始延后；tradable fail-closed 未改 | `monitor_service.zig:4544` 10 case 通过 |
| R3 时间戳归一化 | **PASS** | 唯一 UTC epoch ms；窗口/端点一致清晰；无 magnitude 猜测；WS/REST 共用；未来历史窗需单独改契约 | `timestamp.zig` 2 tests、`rest.zig:882`、`monitor_service.zig:4571` 通过 |
| R4 计数生命周期 | **PASS** | inFlight gauge + attempted 终态分区；finish 原子唯一分支；API/前端不把 inFlight 计 invalid | `monitor_service.zig:4602` 中间态/结束态验证通过；bookAudit 20 pass/92 expects |
| R5 `/api/state` 缓存刷新 | **PASS** | finish/发起/重锚/内部错误均 notifyChange(atomic)；缓存按 change_version 失效 | `monitor_service.zig:4684` 无新 feed 事件 executed/deferred/failed 刷新通过 |
| R6 `noteInternalError` 数据竞争 | **PASS** | locked helper + 非递归包装；生产调用点全部持锁；JSON 读取同锁；无 DB/其他锁在临界区 | `monitor_service.zig:4795` 并发读写 800 次计数精确通过；静态调用表复核 |
| R7 `resyncDropped` 向后兼容 | **PASS** | legacy=incomplete+overflow 混合口径 + deprecated 标志；bookAudit/health 顶层一致；前端不冒充精确值 | `monitor_service.zig:4839` 3/7→10 多资产通过；bookAudit:333 通过 |
| R8 replay 异常清理/计数（before/after partial allocator failure） | **PASS** | errdefer 清 pending/标志、fail-closed、不重复消费；异常 incomplete 只计一次；重试需新快照恢复 | `orderbook.zig:2273` + `monitor_service.zig:5054` 循环 fail_index before/after partial 通过 |
| R8 子场景：非零 overflow + replay exception | **UNREACHABLE / NOT APPLICABLE** | 控制流证明见 §4；非零 `pending_dropped_changes` 只在 overflow 分支，而该分支在可失败分配前已返回 `.incomplete`；错误路径 dropped 恒 0；未用非零 overflow 实测，不声称覆盖 | 测试只覆盖 dropped=0 的 allocator failure；`D8-I` 覆盖 overflow 无异常；无“非零 overflow + exception”测试（因为不可达） |

## 4. R8 控制流与 `last_replay_error_dropped_changes` 判定

`replayPendingChangesDetailed`（`orderbook.zig:1147–1270`）顺序：

1. L1148 `last_replay_error_dropped_changes = 0` 重置交接字段。
2. L1160–1175：`pending_count==0 && !pending_overflow && !pending_epoch_changed` → 直接返回 `.empty` 或 `.incomplete(.unknown)`；无分配、无 `try`。
3. L1180–1200：`pending_overflow || pending_epoch_changed` → 取 `dropped = pending_dropped_changes`，`clearPending`，返回 `.incomplete(.pending_overflow/.epoch_changed, dropped_changes=...)`；发生在任何 `try upsertLevel`/`alloc.dupe` 之前，无 error 返回。
4. L1214–1235：pending seq 回退 → `clearPending`，返回 `.incomplete(.seq_regression)`；无分配。
5. L1236–1242：`!base_recovered` → 返回 `.incomplete(.unknown)`；无分配。
6. 仅剩 L1244–1252 `upsertLevel` 与 L1254–1264 `alloc.dupe` 可能返回 error；到达这些点时第 3 步必为 false（`pending_overflow=false` 且 `pending_epoch_changed=false`）。`pending_dropped_changes` 只在 `bufferPendingChange` 的 L634–640 分支与 `pending_overflow=true` 同时递增，且 `clearPending` L653–662 清零；因此到达可失败点时 `pending_dropped_changes` 必为 0。errdefer L1151–1158 读到的值恒为 0，`monitor_service.zig:1501` 读到的 `dropped` 也恒为 0。

**结论**：非零 overflow + replay exception 在现有控制流下 **UNREACHABLE（NOT APPLICABLE）**；不能把 `D8-I`（overflow 无异常）或 `D8-R8`（allocator failure dropped=0）当作“非零 overflow 异常实测”。`last_replay_error_dropped_changes` **是防御性交接字段，而非活跃统计字段**：它保留了“若未来在 overflow 判定前引入可失败分配路径时，errdefer 仍能记录已丢弃条数”的扩展点，但当前对可达错误路径恒为 0，API 不输出、监控不使用。保留该字段不改变业务控制流；本阶段未删除（避免扩大变更范围），建议在 D4/D8 后续清理时明确其防御占位注释或删除并令异常分支 dropped 恒 0。`D8-R8` 的有效测试（before-partial/after-partial allocator failure、pending 清理、重试不重复消费、`resyncIncomplete` 仅 1）保留且实际通过。

## 5. 本阶段实际测试与证据（源码变更后最终状态）

| 命令 | 退出码 | 结果 | 日志 |
| --- | --- | --- | --- |
| `zig build test --summary all`（Debug） | 0 | **5/5 steps succeeded; 250/250 tests passed**（27.62s，compile 21s + run 5s，MaxRSS 16M） | `evidence/zig-debug.log` |
| `zig build test -Doptimize=ReleaseFast --summary all` | 0 | **5/5 steps succeeded; 250/250 tests passed**（145.35s，compile 2m + run 4s，MaxRSS 12M） | `evidence/zig-releasefast.log` |
| `bun test web/src/__tests__/bookAudit.test.ts` | 0 | **20 pass / 0 fail / 92 expects**（1 file） | `evidence/frontend-bookAudit.log` |
| `bun test web/src` | 0 | **104 pass / 0 fail / 525 expects / 13 files** | `evidence/frontend-all.log` |
| `bun run verify` | 0 | **17/17 步通过 · 0 跳过 · 0 失败**（182.72s；Zig 收集核验 43 文件/40 含测试/250 声明；parity 107、stats 11、PS 同步器双版本各 135/0、local-services 双版本各 38/0、Vite 门控 79/0、前端构建通过） | `evidence/bun-verify.log` |
| `python deliverables/qa-phase5-2027-01-01/tests/job_state_events_retention_test.py` | 0 | **3 pass / 0 fail**（D4 设计级临时 SQLite） | `evidence/job-state-events-retention-repro-and-test.log` |
| `python deliverables/qa-phase5-2027-01-01/tests/list_snapshot_consistency_test.py` | 0 | **5 pass / 0 fail**（D4 设计级并发屏障 harness） | `evidence/list-snapshot-consistency.log` |
| `bun run smoke` | — | **SKIP**：本阶段禁止 VPS/生产服务操作，未执行生产只读 smoke；仅 `scripts/smoke.ts` 经 typecheck/build 覆盖，不标 PASS | — |
| Playwright/浏览器视觉截图 | — | **SKIP**：本阶段无前端展示结构改动（R1 排序为后端输出顺序稳定），未做浏览器截图；沿用第四阶段前端测试/typecheck/lint/build | — |

测试总数变化：第四阶段 Debug/ReleaseFast 248 → 本阶段 **250**（新增 R1 `starvedAssets` 排序 2 个测试，`monitor_service.zig:5106/5144`）；既有 248 项全部保留无删减。`bun run verify` 中 Zig 步骤因刚执行过直接测试而命中构建缓存，执行计数以直接 Debug/ReleaseFast 日志为准。

## 6. R1 展示顺序修复小结（独立小提交）

- 提交：`88a02db0f753fd2054bc9fdeca4b71fa21dcbeb1`（`fix(d8): 稳定排序 starvedAssets 输出顺序`，2 files changed, +119/-13）
- 变更：`json_out.zig` 收集 starved 资产→按 assetId 升序排序→输出；`writeHealth`/`writeBookAuditJson` 透传 allocator；`monitor_service.zig` 新增 2 个测试（重复 state/health 序列化顺序一致；128 资产置换插入仍升序且无泄漏）。
- 未改变：`stepAudit` 调度/补偿/计数、`bookAudit` 指标含义、API 字段名/字段值语义（仅数组顺序变稳定）；无新增持久化/无生产行为变更。
- 额外分配/性能检查：`[静态]` 仅当存在 starved 资产时一次性分配 `k` 个切片指针（O(k) 内存），排序 O(k log k)；无 starved 时零分配；`[测试]` 128 资产 stress 通过且 testing allocator 无泄漏；`[推断]` k 受订阅资产规模有界，相对 JSON 序列化成本可忽略。

## 7. R3 时间戳窗口检查结论

- 代码注释、常量、`normalizeEpochValue`、`isValidTimestampMs` 与测试对单位（UTC epoch milliseconds）、秒/毫秒窗、下界 inclusive/上界 exclusive 规则一致。
- 未扩大窗口；`[推断/契约要求]` 未来若需支持 2000 年前或 2100 年后历史数据，必须单独修改协议契约（常量/解析语义/测试/ADR），不得在调用方或局部测试中隐性放宽。

## 8. 未解决问题/风险与结论

1. **独立 reviewer 工具不可用**：本环境无第二独立 reviewer 工具；本报告是只读源码复核而非独立 Agent 审查；该元限制标 **UNKNOWN**。其余 R1–R8 代码结论基于静态检查+实际合成测试证据。
2. **R8 非零 overflow+exception**：**UNREACHABLE/NOT APPLICABLE**（控制流证明见 §4）；`last_replay_error_dropped_changes` 为防御性占位、当前错误路径恒 0；保留 before/after-partial allocator failure 测试有效。
3. **前端低风险观察**：`bookAudit.ts` 对 `auditStarved=true && starvedCount=0 && starvedAssets=[]` 未判 invalid；后端同构输出不会产生，旧服务端字段缺失兼容已通过；未在本阶段扩大改动范围。
4. **未运行项**：`bun run smoke` 与浏览器视觉截图按边界 SKIP；无生产运行时/真实行情负载验证（所有新测试为合成 `TEST DATA ONLY`/本地临时资源/假 REST 端口）。
5. **D4 仅为设计**：同目录的 D4 修订文档/DDL/测试 harness 是设计闭环材料，未实施 D4 持久化代码、未修改 ADR-042 原文、未将 ADR-062 标为 ACCEPTED。
