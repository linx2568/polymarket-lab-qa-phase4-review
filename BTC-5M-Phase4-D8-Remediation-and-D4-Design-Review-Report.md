# BTC 5M 第四阶段 D8 修复与 D4 设计修订报告

- 报告日期：2027-01-01（UTC+8）
- 项目仓库：`D:\dev\projects\polymarket-lab`
- 分支：`qa/d8-review-remediation`（本地独立分支，**未 push、未部署**）
- 基线：`3af80d9ef46c601b4b3dc2e7c06272278465a273`
- D8 修复本地提交：**`ea28fb519a3c7da82f7566fc66b4fc0508818809`**（`fix(d8): 修复独立审查 R1-R8 并补齐合成测试`）
- 工作区状态：提交后 `git status --porcelain` 为空；`deliverables/` 被仓库 `.gitignore` 忽略，D4 设计文件在本机 deliverables 目录（未进入代码提交，符合仓库既有忽略规则）
- 对应决策记录：ADR-061（ACCEPTED，已追加到 `.ai/DECISIONS.md`）；D4 设计草案号 ADR-062（**PROPOSED**，未写入已接受决策区、仅 `deliverables/qa-phase4-2027-01-01/ADR-062-...草案.md`）；ADR-042 原文未修改
- 证据目录：`deliverables/qa-phase4-2027-01-01/evidence/`

---

## 1. 执行摘要

1. **D8 R1～R8 全部实现并有独立合成测试证据，全部实际执行通过**（无 FAIL/UNKNOWN）。
2. **测试矩阵**：Zig Debug **248/248 pass**（exit 0）；Zig ReleaseFast **248/248 pass**（exit 0）；`bookAudit` 前端单测 **20 pass / 0 fail / 92 expects**（exit 0）；完整前端 `bun test web/src` **104 pass / 0 fail / 525 expects / 13 文件**（exit 0）；`bun run verify` **17/17 步通过**（exit 0，205.07s）。D1–D7 相关既有测试全部包含并保持通过。
3. **D4 仅提交设计（未写持久化代码）**：基于方案 C（SQLite 元数据 + 独立原子 JSON.GZ 结果文件）产出 7 份修订设计/ADR/矩阵/测试计划文件；DDL 草案在临时 SQLite 中验证语法、约束、触发器与 `auto_vacuum=INCREMENTAL`（建表前设置返回 2 / 建表后仍 2）、WAL 生效（仅设计校验，不是实现测试）。
4. **生产边界**：本轮未启动/重启正式 Vite、Runner、Sync Watcher；未启动/重启/部署 VPS 服务；未执行任何 VPS/SSH 操作；未写入/修改/清理任何正式 archive、recordings、session、raw 数据；未创建正式回测任务；未 push；未实施 D4 代码；未修改 ADR-042 原文。
5. **SKIP 如实标注**：`bun run smoke` 与新的 Playwright 浏览器截图本阶段未执行（原因见 §4）；没有把 SKIP 标成 PASS，也没有删除/降低既有断言。

---

## 2. 基线与操作边界

| 检查项 | 结果 |
| --- | --- |
| 起始分支/HEAD | `main` / `3af80d9ef46c601b4b3dc2e7c06272278465a273` |
| 起始工作区 | `git status --porcelain` 为空（干净） |
| 独立分支 | 从基线创建 `qa/d8-review-remediation`；**未**触碰审查材料仓库 `polymarket-lab-qa-phase3-review` |
| 提交 | `ea28fb519a3c7da82f7566fc66b4fc0508818809`（本地，未 push） |
| 修改范围 | 仅 D8 相关 Zig/前端/脚本/测试/文档；D4 设计文件位于被 `.gitignore` 忽略的 `deliverables/qa-phase4-2027-01-01/`（本地可评审） |
| 禁项执行情况 | 未启动/重启正式 Vite、Runner、Sync Watcher；无 VPS 操作/部署/push；无正式 archive/recordings/session/raw 读写；无正式回测任务；无 D4 持久化代码；未改 ADR-042 原文 |

---

## 3. D8-R1～R8 逐项结果与证据

> 全部 R 项结论：**PASS**（实现+新增合成测试实际执行通过；另有静态代码审查）。源码/测试行号均对应提交 `ea28fb5`。

| 项 | 结果 | 目标要求与实现摘要 | 新增/相关测试与实际证据 |
| --- | --- | --- | --- |
| **R1 审计饥饿与调度公平性** | **PASS** | `OrderBookState` 增加资产级 `audit_next_due_at`/`audit_consecutive_deferred`/`audit_first_deferred_at`/`audit_last_deferred_at`/`audit_last_defer_reason`/`audit_starved`（`orderbook.zig` ~242-249）。`stepAudit` 在 `subscribed_assets` 中选最早到期资产（同到期按 assetId 字典序），一次只发一个资产请求；deferred 后 1s→2s→4s→8s 封顶补偿退避（`book_audit_compensation_base_ms=1000`/`max=8000`），成功后回 30s 正常间隔，失败后 5s 重试；全局 REST 审计最小间距改为 1s（`book_audit_min_spacing_ms=1000`），不会为消除 deferred 强制比较不一致快照。连续 deferred ≥5 或从首次延后 ≥60s 置 `audit_starved=true`，仅状态跃迁时 warn，恢复时 info 清空。`/api/state`、`/api/health` 的 `bookAudit` 输出 `auditStarved`/`starvedCount`/`starvedAssets[]`（含 assetId、consecutiveDeferred、firstDeferredAt、lastDeferredAt、lastDeferReason）；前端增加 `starved` 状态、在途/饥饿事实与摘要。 | 测试：`monitor_service.zig:4251`「D8-R1 sustained high-frequency WS updates…」：5 轮高频 WS 更新期间必 deferred 且无 audit-mismatch、starved 置位、到期前 1ms 发 stepAudit 为 no-op 不请求/不增计数、停止更新后补偿到期无需等 30s 即完成一次严格审计并清零；`:4360`「D8-R1 shared scheduler audits quiet 5m/15m peer…」：活跃 5m 资产高频更新 starving 的同时安静 15m peer 被审计，`/api/state` JSON 暴露 starved 资产；前端 `bookAudit.test.ts` 20 pass 含 starved/inFlight 展示与非法值。日志：`evidence/zig-debug.log`、`evidence/zig-releasefast.log`（均 248/248）。 |
| **R2 缺失时间戳禁止 mismatch** | **PASS** | 新增 `AuditDeferReason` 7 个原因：`unstable_at_start`、`unstable_at_return`、`version_changed`、`snapshot_older`、`missing_local_timestamp`、`missing_rest_timestamp`、`invalid_timestamp`（`orderbook.zig:155-176`）。起始本地时间戳缺失/非法直接 deferred（不发 REST）；REST 返回后依次检查本地时间戳、REST 时间戳（含 `timestamp_invalid`）、`isAuditStable`、`content_version` 是否改变、`rest_ts < local_ts`，任一失败 deferred；strict 与 degraded 比较共用此屏障，不产生虚假 mismatch；`isBookTradable` 的 fail-closed 行为保持不变。 | 测试：`monitor_service.zig:4544`（10 个合成 case：local null、local 0、local -1、REST null quiet/active degraded、REST invalid string quiet/active degraded、REST invalid 0、REST older quiet/active degraded），断言请求数、`attempted/executed/deferred/failed`、未发出 audit-mismatch、不 tradable。日志同 R1。 |
| **R3 REST/WS 时间戳归一化** | **PASS** | 新建 `src/monitor/timestamp.zig`：唯一输出 **UTC epoch ms**；合法窗口固定 2000-01-01T00:00:00Z（含）至 2100-01-01T00:00:00Z（不含）；秒级窗 `[946_684_800, 4_102_444_800)` ×1000，毫秒窗 `[946_684_800_000, 4_102_444_800_000)` 保持不变；支持字符串/整数/浮点整数/number_string；非整数、NaN/Inf、负数、溢出、窗口外、bool/数组/对象一律 invalid，不做 magnitude 猜测。`clob_messages.parseTimestamp` 委托共享解析；REST `/books` 复用 `RestBookSnapshot.timestamp_invalid` 区分 missing/invalid。 | 测试：`timestamp.zig` 2 个测试（字符串/数字秒/毫秒/浮点整数；边界 946684800、4102444799、946684800000、4102444799999；非法边界与类型）；`rest.zig:882`「REST /books uses shared timestamp normalization…」；`monitor_service.zig:4571`「D8-R3 REST seconds timestamp normalizes to ms…」：REST 秒级 `"1797907353"` 归一化为 `1797907353000`，与 WS 毫秒一致并 executed=1、deferred=0。日志同 R1。 |
| **R4 计数生命周期** | **PASS** | `Service` 新增 `audit_in_flight`（gauge，仅在持 `Service.mutex` 时更新）：发起 REST 前 `inFlight += 1`；每个终态在 `finishAuditLocked` 原子执行 `inFlight -= 1`（仅曾发起请求）、`attempted += 1` 并进入且只进入 `executed`/`deferred`/`failed` 中一个分支（`executed = strict + degraded`）；起始即延后（不稳定/时间戳缺失非法）不发 REST，直接 `attempted++/deferred++`。终态分区 `attempted = executed + deferred + failed` 在任意读取时点成立；`/api/state` 与 `/api/health` 输出 `inFlight`；前端 `bookAudit.ts` 同步增加字段并在 UI 显示，**不把 inFlight 计入分区，也不判 invalid**（仅 inFlight 且无终态时判 empty）。 | 测试：`monitor_service.zig:4602`「D8-R4 in-flight REST audit…」：hold 假 REST 响应期间读取 `/api/state` 与 `/api/health` 得 `inFlight=1, attempted=0, executed/deferred/failed=0`；释放后 `inFlight=0, attempted=1, executed=1` 且分区相等；`bookAudit.test.ts` 6 个新增测试覆盖 inFlight 不判 invalid/仅 inFlight 判 empty/旧服务端缺字段显示「—」。日志：`evidence/zig-debug.log`、`zig-releasefast.log`、`frontend-bookAudit.log`。 |
| **R5 `/api/state` 缓存刷新** | **PASS** | `finishAuditLocked` 末尾 `notifyChange()`；`stepAudit` 发起 REST 前 `inFlight++` 后 `notifyChange()`；`applyResyncSnapshotsLocked` 的 incomplete/replay error/恢复与 `noteInternalErrorLocked` 均 `notifyChange()`；`notifyChange()` 只做无锁原子 `change_version.fetchAdd`，不会递归锁。`/api/state` 用 `change_version` 判定缓存，因此所有可见 bookAudit 计数变化（attempted/executed/degraded/deferred/failed/inFlight/internalErrors/resync 等）都会立即使缓存失效，不依赖下一次行情事件。 | 测试：`monitor_service.zig:4684`「D8-R5 state cache refreshes for executed, deferred and failed…」：无任何新 feed 事件下连续调用 `/api/state`，执行正常审计→看到 executed 增加；制造 deferred→看到 deferred 增加；制造 REST 失败→看到 failed 增加且分区仍成立。日志同 R1。 |
| **R6 `noteInternalError` 数据竞争** | **PASS** | 改为 `noteInternalErrorLocked`（要求已持 `Service.mutex`：递增 `internal_errors` + `notifyChange()` + 60s 限频日志）和 `noteInternalError`（自行 acquire→locked helper→release，不递归）；全仓生产代码共 13 类标签 / 15 处调用（`stepAudit.compare` 3 处）全部使用 locked helper，无调用点在已持锁时调用会再次加锁的函数；`getStateJson`/`getHealthJson`/`getDiagnosticsJson` 持同一 `Service.mutex` 读取。完整静态审查表见 `evidence/R6-调用点同步审查表.md`。 | 测试：`monitor_service.zig:4795`「D8-R6 noteInternalError is synchronized…」：2 个 unlocked 线程×200 次 + 2 个 locked 线程×200 次并发写，2 个 reader 线程×120 次并发读 health/state JSON；无失败，最终 `internal_errors=800` 且两个 JSON 的 `bookAudit.internalErrors=800`。日志同 R1。 |
| **R7 `resyncDropped` 向后兼容** | **PASS** | `resyncIncomplete` 仅计 `.incomplete` **事件次数**；`resyncOverflowChanges` 仅计真实缓冲溢出/异常清理移交的**实际丢弃增量条数**；旧 `resyncDropped` 保留旧混合口径 = `resyncIncomplete + resyncOverflowChanges`（bookAudit 与 `/api/health` 顶层一致），并输出 `resyncDroppedDeprecated: true`；前端类型/文案明确 deprecated，优先使用两个精确字段，不把 legacy 当精确值。 | 测试：`monitor_service.zig:4839`「D8-R7 legacy resyncDropped equals incomplete events + overflow changes across 5m/15m assets」：5m 溢出 +3 条（incomplete +1）、15m 溢出 +4 条（incomplete +1）、5m epoch_changed（incomplete +1、overflow +0）→ `resyncIncomplete=3`、`resyncOverflowChanges=7`、`resyncDropped=10`，health 顶层与 bookAudit/state 三处一致且 deprecated 标记 true；`bookAudit.test.ts:333` 验证前端摘要分别展示事件次数/丢弃条数且不把 legacy 混用。日志同 R1。 |
| **R8 replay 异常清理与计数** | **PASS** | `replayPendingChangesDetailed` 增加 `errdefer`：把 `book.pending_dropped_changes` 保存到 `last_replay_error_dropped_changes`，`clearPending` 清空 pending/`pending_overflow`/`pending_epoch_changed`，`synced=false`，`resync_state=.dropped`，`last_incomplete_reason=.replay_error`，`markContentChanged()`（`orderbook.zig:1147-1158`）；`applyResyncSnapshotsLocked` 异常分支读取并清零交接字段、`resync_incomplete_total += 1` 一次、`resync_overflow_changes_total += dropped`、1s 退避、同资产同原因告警去重；retry 不再消费旧 pending，必须新权威快照成功 replay 才复位 `.none`（`monitor_service.zig:1498-1524`）。 | 测试：`orderbook.zig:2273`（`FailingAllocator` 循环 fail_index 覆盖 before-partial 与 after-partial 两类错误：验证 pending 清空、标志清除、synced=false、resync_state=dropped、reason=replay_error、content_version 递增、tradable=false、不丢 dropped 交接；新快照重试 empty 后恢复）；`monitor_service.zig:5054`（service 级 fail_index 0..80：断言 before/after partial 两类路径均命中、`resyncIncomplete` 恰好 1、`resyncOverflowChanges=0`、重试后 synced/none、pending_count=0、incomplete 仍为 1）。日志同 R1。 |

### 3.1 R1–R8 证据文件索引

- 测试矩阵（含命令、退出码、通过数、来源区分、日志映射）：`evidence/test-matrix.md`
- R6 全调用点同步审查表：`evidence/R6-调用点同步审查表.md`
- Zig Debug 完整日志（含 PASS 汇总）：`evidence/zig-debug.log`
- Zig ReleaseFast 完整日志：`evidence/zig-releasefast.log`
- 前端完整单测日志：`evidence/frontend-all.log`
- bookAudit 单测日志：`evidence/frontend-bookAudit.log`
- `bun run verify` 17 步完整日志：`evidence/bun-verify.log`
- D4 DDL 草案临时 SQLite 校验日志：`evidence/d4-ddl-check.log`

---

## 4. 完整测试矩阵

| 测试 | 命令 | 类别 | 退出码 | 结果 | 日志 |
| --- | --- | --- | --- | --- | --- |
| Zig Debug 全量 | `zig build test --summary all` | 实际运行，合成 `TEST DATA ONLY` | 0 | **248/248 pass**（5/5 steps succeeded，248 total；27.77s） | `evidence/zig-debug.log` |
| Zig ReleaseFast 全量 | `zig build test -Doptimize=ReleaseFast --summary all` | 实际运行 | 0 | **248/248 pass**（5/5 steps succeeded，248 total；150.63s） | `evidence/zig-releasefast.log` |
| 前端 bookAudit 单测 | `bun test web/src/__tests__/bookAudit.test.ts` | 实际运行 | 0 | **20 pass / 0 fail / 92 expects**（1 文件） | `evidence/frontend-bookAudit.log` |
| 完整前端单测 | `bun test web/src` | 实际运行 | 0 | **104 pass / 0 fail / 525 expects / 13 文件** | `evidence/frontend-all.log` |
| 完整门禁 | `bun run verify` | 实际运行 | 0 | **17/17 步通过 · 0 跳过 · 0 失败**（205.07s） | `evidence/bun-verify.log` |
| 文档更新后格式复查 | `bun run format:check` | 实际运行 | 0 | All 83 files are formatted + `zig fmt --check` 通过 | 终端输出（退出 0） |
| D4 DDL 草案校验 | Python 3.13.16 临时 SQLite（in-memory/temp 文件） | 设计草案校验（非实现测试） | 0 | 语法/约束/触发器通过；auto_vacuum 建表前后均为 2；WAL 生效；非法终态改写/事件改删等被拒 | `evidence/d4-ddl-check.log` |
| `bun run smoke` | — | 未执行 | — | **SKIP**：本阶段不操作 VPS/生产服务，未运行读生产 API 的 smoke；不标 PASS | — |
| Playwright/浏览器视觉截图 | — | 未执行 | — | **SKIP**：前端为最小增量展示，仅做单测/typecheck/lint/build；未做新浏览器截图，不标 PASS | — |

### `bun run verify` 17 步实际汇总

`[1]` manifest 单源校验通过；`[2]` `zig fmt --check` 通过；`[3]` Bun 格式化通过（83 files）；`[4]` TypeScript typecheck 通过（53 files）；`[5]` Lint 通过（59 files）；`[6]` Zig 测试收集核验通过（入口可达 43 文件；40 个含测试文件 / 248 条 test 声明可达，四策略模块均可达）；`[7]` Zig Debug 通过；`[8]` Zig ReleaseFast 通过；`[9]` 前端单测通过（104 pass/0 fail，13 files）；`[10]` Python `backtest.test_parity` 通过（Ran 107 tests）；`[11]` Python `backtest.test_stats` 通过（Ran 11 tests）；`[12]` PS 5.1 同步器测试通过（135 pass / 0 fail）；`[13]` PowerShell 7 同步器测试通过（135 pass / 0 fail）；`[14]` PS 5.1 本机服务测试通过（38 pass / 0 fail）；`[15]` PS 7 本机服务测试通过（38 pass / 0 fail）；`[16]` Vite 门控测试通过（79 pass / 0 fail）；`[17]` 前端构建通过（`vite build --config web/vite.config.ts`，54 modules，dist 生成）。

> 说明：verify 中的 Zig Debug/ReleaseFast 步骤为构建缓存命中（`cached`），但此前独立命令已完整重新编译并实际执行 248/248 通过并保存日志；不把 verify 的缓存步骤单独当成执行计数证据。

---

## 5. Debug / ReleaseFast 对比与 flaky 记录

| 维度 | Debug | ReleaseFast |
| --- | --- | --- |
| 命令 | `zig build test --summary all` | `zig build test -Doptimize=ReleaseFast --summary all` |
| 退出码 | 0 | 0 |
| 步骤 | 5/5 steps succeeded | 5/5 steps succeeded |
| 实际执行测试 | **248/248 pass**（248 total） | **248/248 pass**（248 total） |
| 测试执行耗时 | 5s | 5s |
| 编译耗时 | 21s（总 27.77s） | 约 2m（总 150.63s） |
| 运行 MaxRSS | 16M | 12M |
| 差异 | 无失败、无跳过；用例数与结果一致 | 无失败、无跳过；用例数与结果一致 |
| 观察到的 flaky test | 本轮未观察到（Debug 与 ReleaseFast 均一次通过） | 同左 |

---

## 6. D1–D7 相关测试不回归证据

- **D1（bookAudit 公式/前端）**：`web/src/__tests__/bookAudit.test.ts` 原有 D1 用例全部保留（未删除/未降低断言），文件实际运行 **20 pass / 0 fail / 92 expects**（新增 R1/R4/R7 用例在内）；`monitor_service.zig` 既有 D1/JSON 契约测试实际通过（248/248 内）。
- **D2（重启前端不误杀 Runner / 本机服务动作隔离）**：`scripts/tests/local-services.Tests.ps1` 在 PS5.1 与 PS7 各 **38 pass / 0 fail**（verify 步骤 14–15）。
- **D3（15m 默认参数/网格建议）**：`web/src/__tests__/backtestStrategies.test.ts` 与全量前端测试通过（104 pass/0 fail）。
- **D4（取消、队列管理）**：`backtest.test_parity` 实际运行 **107 tests 通过**（verify 步骤 10），包含 Runner 取消/队列相关既有单测。
- **D5（Runner 版本指纹过期）**：`backtest.test_parity` 107 通过；`scripts/smoke.ts` 适配新审计字段未破坏类型检查（verify 步骤 4 通过；本阶段未执行 smoke）。
- **D6（Python/Node 运行时路径）**：`local-services.Tests.ps1` 双版本各 38/0 通过。
- **D7（测试门禁遗漏/收集问题）**：`bun run verify` 17/17 步通过；`scripts/check-zig-test-collection.ts` 通过（43 入口文件、40 含测试文件、248 条 test 声明可达，四策略文件可达）；实际执行数 248 与声明可达数一致（非仅用声明数代替）。
- **D8（本阶段 R1–R8）**：新增合成测试全部随 Debug/ReleaseFast 实际执行通过，见 §3。

---

## 7. D4 持久化设计修订交付物（仅设计，不实施）

全部路径（本机，仓库 `.gitignore` 忽略 `deliverables/`，故不在 `ea28fb5` 提交内）：

1. `deliverables/qa-phase4-2027-01-01/D4-持久化架构技术提案-修订版.md` — 方案 C 核心提案（相对第三阶段方案补齐 14 项评审缺口）
2. `deliverables/qa-phase4-2027-01-01/D4-schema-draft.sql` — 完整 SQLite DDL 草案（`runner_instances`/`jobs`/`job_dataset_hours`/`job_results`/`job_state_events`/`result_tombstones`、索引、CHECK、触发器与 PRAGMA 初始化顺序注释）
3. `deliverables/qa-phase4-2027-01-01/D4-状态机与崩溃恢复.md` — 六态状态机图、状态×结果状态合法组合表、完成/启动恢复/清理 tombstone 时序图、崩溃点与失败/恢复矩阵、不变量
4. `deliverables/qa-phase4-2027-01-01/D4-API-schema.md` — 既有 6 条 API 兼容扩展 + 新增 `GET /api/runs` 游标分页 schema、错误码、分页合并规范、兼容清单
5. `deliverables/qa-phase4-2027-01-01/ADR-062-D4持久化与interrupted语义-草案.md` — 新 ADR 草案（**PROPOSED**，编号取 ADR-060 之后的下一个 ADR-062；不修改 ADR-042 原文）
6. `deliverables/qa-phase4-2027-01-01/D4-ADR-042逐项影响矩阵.md` — ADR-042 原文逐项影响矩阵与审批门槛（明确“内存-only/重启丢失”为需批准的有意有限修订，其余回测口径/6 路由/数据完整性/运行边界兼容）
7. `deliverables/qa-phase4-2027-01-01/D4-测试计划与待决策.md` — 实施阶段测试计划（DDL/状态机/事务/锁/崩溃注入/清理/分页/路径安全/allowlist/API兼容/迁移/容量性能）与 10 项待决策事项
8. 设计校验证据：`deliverables/qa-phase4-2027-01-01/evidence/d4-ddl-check.log`（临时 SQLite 语法/触发器/auto_vacuum 验证；**不代表 D4 已实现**）

关键设计口径（详见各文档）：`done` 仅表示计算完成；`resultAvailable` 仅当 `resultPersistence='saved'`；`resultPersistence ∈ {none,saved,failed,skipped,corrupt,evicted}`；`cancelledPartial` 才允许 cancelled 带 partial artifact；终态 status 不可变（损坏/驱逐只改结果状态不改 status）；jobs 状态更新与 `job_state_events` 同事务；单 writer + `db_write_lock` + WAL 只读连接 + 明确锁顺序；新库建表前 `auto_vacuum=INCREMENTAL` 并验证返回 2；`GET /api/runs` 合并分页 SQL 排除 live_ids 取 limit+1 与互斥有序流归并；tombstone/quarantine 两阶段清理恢复；canonical path 解析处理 Windows junction/reparse 点并禁止落入 archive/源码；request/effectiveConfig/identity allowlist；初始配额 32 份/50 MiB 总结果/16 MiB 单结果/500 行/90 天为**可校准初始配置**（非永久常量）；ADR-042 原文不改、ADR-062 待批准、不实现 checkpoint/resume、非终态启动标记 `interrupted`（`resumable=false`）。

---

## 8. 本轮修改文件与 Git 信息

- 分支：`qa/d8-review-remediation`
- 基线：`3af80d9ef46c601b4b3dc2e7c06272278465a273`（`main`）
- 本地提交：**`ea28fb519a3c7da82f7566fc66b4fc0508818809`**
- 提交文件（17 个）：
  - Zig：`src/monitor/timestamp.zig`（新）、`src/monitor/orderbook.zig`、`src/monitor/clob_messages.zig`、`src/net/rest.zig`、`src/server/monitor_service.zig`、`src/server/json_out.zig`
  - 前端/脚本：`web/src/bookAudit.ts`、`web/src/types.ts`、`web/src/components/SystemStatusView.tsx`、`web/src/__tests__/bookAudit.test.ts`、`scripts/smoke.ts`
  - 文档：`README.md`、`.ai/CURRENT_STATE.md`、`.ai/DECISIONS.md`（追加 ADR-061）、`.ai/DESIGN.md`、`.ai/HANDOFF.md`、`.ai/TASKS.md`
- Git 检查：提交后 `git status --porcelain` 为空；HEAD=`ea28fb519a3c7da82f7566fc66b4fc0508818809`；分支 `qa/d8-review-remediation`；未 push、未部署；`main` 基线未被污染。
- D4 设计文件位于本机 `deliverables/qa-phase4-2027-01-01/`，被 `.gitignore` 的 `deliverables/` 规则忽略，未进入代码 commit（按要求仅提交设计文件路径，不实施代码）。

---

## 9. 未解决问题与风险

1. **D4 仅为设计草案**：ADR-062 PROPOSED 需 ChatGPT/所有者评审批准；未写任何持久化代码、未执行持久化实现测试；配额（32/50MiB/16MiB/500 行/90 天等）为初始默认，需实现阶段实测校准。D4 DDL 仅在临时 SQLite 验证语法/部分约束/触发器/auto_vacuum PRAGMA 顺序，未覆盖全部运行时并发/崩溃恢复语义。
2. **本阶段未运行 smoke 与浏览器视觉截图**：已按 SKIP 标注；`scripts/smoke.ts` 做了 HealthShape/detail/switch/detail 字段适配但只通过 typecheck/build，未联调生产只读 API。前端 `SystemStatusView` 最小增量展示未做新浏览器截图（沿用既有 token/class，已通过单测/typecheck/lint/build）。
3. **R8 边界**：`last_replay_error_dropped_changes` 在“pending overflow 且后续 replay 分配失败”的控制流不可达（overflow 优先返回 `.incomplete`），字段仍为通用异常路径保留；现有测试覆盖 allocator failure before/after partial 且 dropped=0 的精确计数；若未来出现异常前已累计 overflow dropped 的路径需要新增测试。
4. **R1 展示顺序**：`starvedAssets[]` 遍历 `subscribed_assets` hash map，未保证按 assetId 字典序（调度选择本身同 due 时按字典序）；前端/API 无排序承诺。
5. **R3 时间戳窗口**：合法窗口固定 2000–2100，窗口外按 invalid fail-closed；若未来需要历史 2000 前数据须评审修改窗口与测试。
6. **R7 兼容字段语义**：`resyncDropped` 现在明确是 deprecated 混合和（事件次数+丢弃条数），旧调用方/日志若将其当单一精确指标会误读；新前端已改用精确字段并显示 deprecated 说明，历史日志诊断工具需按新口径理解（已在 API/schema/前端注释标明）。
7. **既有历史 flaky 记录**：第三阶段前后曾记录过 `net.rest.test...REST concurrent timeouts` 计时敏感偶发；本阶段 Debug/ReleaseFast 均一次通过，未观察到 flaky，未删除/放宽任何断言。

---

## 10. 生产未触碰确认

- 未启动、停止或重启正式 Vite、Runner、Sync Watcher；没有调用 `/__local/action/*`、没有点击「重启前端」/「重启 Runner」控件。
- 未执行任何 VPS/SSH/部署/push 操作；未触碰 `polymarket-lab-qa-phase3-review` 审查材料仓库。
- 未写入、修改或清理正式 archive（5m/15m）、recordings、raw、shadow sessions、sync-status.json。
- 未创建正式回测任务；未调用 127.0.0.1:8765 正式 Runner 或生产 API。
- 未实施 D4 持久化代码；未修改 ADR-042 原文；未修改 Golden Dataset 期望值或策略/回测统计口径。
- 所有新增测试使用合成 `TEST DATA ONLY`、临时目录、随机本地假 REST 端口；D4 DDL 校验使用系统临时目录并已自动清理；未清理任何历史临时目录。

---

## 11. 结论与停止点

- **D8-R1～R8：全部 PASS（实现 + 独立合成测试实际通过 + 证据已保存）**。
- **回归：Zig Debug/ReleaseFast 248/248；前端 104/104；`bun run verify` 17/17；无 D1–D7 相关回归；工作区干净，本地提交 `ea28fb5` 已生成。**
- **D4：7 份修订设计文档 + ADR-062 草案已产出，等待评审；未实施代码、未改 ADR-042 原文、未部署、未 push。**
- 本阶段到此停止，等待 ChatGPT 测试负责人验收；不自行进入 D4 代码实施、不部署 VPS、不 push。
