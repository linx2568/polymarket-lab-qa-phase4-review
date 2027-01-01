# 第四阶段测试矩阵与证据索引

- 分支：`qa/d8-review-remediation`
- 基线：`3af80d9ef46c601b4b3dc2e7c06272278465a273`
- D8 修复提交：`ea28fb519a3c7da82f7566fc66b4fc0508818809`（本地分支，未 push）
- 所有时间：2027-01-01（本地 UTC+8）；日志位于本目录 `evidence/`。

| # | 命令/验证 | 类别 | 退出码 | 结果 | 日志 | 备注 |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | `zig build test --summary all` | Zig Debug，实际运行，合成 `TEST DATA ONLY` | 0 | **5/5 steps succeeded; 248/248 tests passed**（248 total） | `zig-debug.log` | 27.77s（compile 21s + run 5s，MaxRSS 16M）；含 R1 预到期 no-op 断言与 `json_out` starved 遍历改动后的复跑 |
| 2 | `zig build test -Doptimize=ReleaseFast --summary all` | Zig ReleaseFast，实际运行 | 0 | **5/5 steps succeeded; 248/248 tests passed**（248 total） | `zig-releasefast.log` | 150.63s（compile 2m + run 5s，MaxRSS 12M）；与 Debug 一致 |
| 3 | `bun test web/src/__tests__/bookAudit.test.ts` | 前端 bookAudit 单测，实际运行 | 0 | **20 pass / 0 fail / 92 expect() calls**（1 文件） | `frontend-bookAudit.log` | 含 D1 既有测试全部保留 + R1/R4/R7 新增 6 个 |
| 4 | `bun test web/src` | 完整前端单测，实际运行 | 0 | **104 pass / 0 fail / 525 expect() calls / 13 files** | `frontend-all.log` | 全量前端测试；bookAudit 20 包含在内 |
| 5 | `bun run verify` | 统一 17 步门禁，实际运行 | 0 | **17 步：通过 17 · 跳过 0 · 失败 0**（205.07s） | `bun-verify.log` | 步骤明细见下；含 Zig 测试收集核验、Debug/ReleaseFast、Python parity/stats、双版本 PS 同步器/local-services、Vite 门控、前端构建 |
| 6 | `bun run format:check` | 文档更新后格式复查，实际运行 | 0 | All 83 files are formatted + zig fmt --check 通过 | 未单独存盘（终端输出） | `.ai`/README 更新后执行；bun fmt 不检查或已排 docs，退出 0 |
| 7 | D4 DDL 草案临时 SQLite 校验（Python 3.13.16 `sqlite3` in-memory/temp） | D4 设计草案校验（**不是实现测试**） | 0 | `auto_vacuum` 建表前=2、建表后=2；`journal_mode=wal`；终态 status 改写/state event 改删/job_results 更新/非 partial cancelled saved/无资格 job_results 均被拒绝；`done+corrupt`（resultAvailable=0）可存；tombstone prepared 可插入 | `d4-ddl-check.log` | 仅验证 `D4-schema-draft.sql` 语法/约束/触发器与 PRAGMA 时机，不代表 D4 持久化已实现；临时目录已自动删除 |
| 8 | `bun run smoke` | 全栈 smoke | — | **SKIP（本阶段未执行）** | — | 第四阶段要求聚焦 D8/D4 且不操作 VPS/生产服务；未运行读生产 API 的 smoke，不将其标为 PASS |
| 9 | Playwright/浏览器视觉截图 | 前端视觉检查 | — | **SKIP（本阶段未执行）**；前端为最小增量展示，仅做单测/typecheck/lint/build | — | 非本阶段要求；已在 `.ai/DESIGN.md` 如实注明未做新浏览器截图 |

## `bun run verify` 17 步明细（实际输出摘要）

| 步骤 | 结果 | 耗时/计数 |
| --- | --- | --- |
| [1] 策略 manifest 单一源校验 | 通过 | 18.0s |
| [2] Zig 格式化检查 | 通过 | 102ms |
| [3] Bun 格式化检查 | 通过（83 files） | 58ms |
| [4] TypeScript 类型检查 | 通过（53 files） | 145ms |
| [5] Lint | 通过（59 files） | 42ms |
| [6] Zig 测试收集核验 | 通过（入口可达 43 文件；40 含测试文件 / 248 条 test 声明可达；四策略模块均可达） | 67ms |
| [7] Zig 单元测试 Debug | 通过（cached build，`zig build test` 实际在此前日志已跑 248/248） | 1.0s |
| [8] Zig 单元测试 ReleaseFast | 通过 | 1.0s |
| [9] 前端单测 | 通过（104 pass / 0 fail，13 files） | 144ms |
| [10] Python `backtest.test_parity` | 通过（Ran 107 tests） | 5.3s |
| [11] Python `backtest.test_stats` | 通过（Ran 11 tests） | 639ms |
| [12] PowerShell 5.1 同步器测试 | 通过（135 pass / 0 fail） | 10.6s |
| [13] PowerShell 7 同步器测试 | 通过（135 pass / 0 fail） | 9.6s |
| [14] 本机服务测试 PS5.1 | 通过（38 pass / 0 fail） | 1m19s |
| [15] 本机服务测试 PS7 | 通过（38 pass / 0 fail） | 1m19s |
| [16] Vite 门控测试 | 通过（79 pass / 0 fail） | 193ms |
| [17] 前端构建（`vite build --config web/vite.config.ts`） | 通过（54 modules，dist 生成） | 731ms |

## R1–R8 与证据映射

| 项 | 实现位置 | 新增/相关测试（均实际执行） | 日志证据 | 结论 |
| --- | --- | --- | --- | --- |
| R1 审计饥饿/公平调度 | `src/monitor/orderbook.zig`（审计状态字段 ~242-249）；`src/server/monitor_service.zig`（`auditCompensationBackoffMs`/`recordAuditDeferredLocked`/`stepAudit` ~1528-1785）；`src/server/json_out.zig`（`writeBookAuditJson` ~580-630）；`web/src/{bookAudit.ts,types.ts,components/SystemStatusView.tsx}` | `monitor_service.zig:4251` sustained（5 轮高频 WS 更新 deferred、无 mismatch、starved、停止更新后按补偿到期成功 strict；含到期前 1ms no-op 断言）；`:4360` 5m/15m 公平（活跃资产 starved 同时安静 peer 完成审计 + JSON starved 字段）；`bookAudit.test.ts` starved/inFlight 显示与非法值 6 项 | `zig-debug.log`、`zig-releasefast.log`、`frontend-bookAudit.log` | PASS |
| R2 缺失/非法时间戳禁止 mismatch | `orderbook.zig` `AuditDeferReason`（~155-176）；`monitor_service.zig` `auditLocalTimestampReason`/`auditStartDeferReason`/`auditReturnDeferReason`（~1610-1636） | `monitor_service.zig:4544`（10 组合成 case：local null/0/-1、REST null quiet+active degraded、REST invalid string quiet+active、REST invalid zero、REST older quiet+active degraded；均无 mismatch、未执行比较、不 tradable） | `zig-debug.log`、`zig-releasefast.log` | PASS |
| R3 时间戳归一化 | 新 `src/monitor/timestamp.zig`；`clob_messages.zig` `parseTimestamp` 改用共享解析；`src/net/rest.zig` `RestBookSnapshot.timestamp_invalid` 与共享解析 | `timestamp.zig` 2 个测试（字符串/数字秒/毫秒/浮点整数；边界 946684800 / 4102444799 / 946684800000 / 4102444799999；非法/窗口外/负数/溢出/类型错误 fail-closed）；`rest.zig:882` REST `/books` 秒/毫秒/字符串/数字/非法；`monitor_service.zig:4571` REST 秒级 `"1797907353"` vs WS 毫秒 `1797907353000` 严格审计 executed | `zig-debug.log`、`zig-releasefast.log` | PASS |
| R4 计数生命周期 | `monitor_service.zig` `audit_in_flight`（~288-300）、`finishAuditLocked`（~1585-1608）、`stepAudit`（~1673-1785）；`json_out.zig` 输出 `inFlight`；`web/src/bookAudit.ts`、`types.ts`、`SystemStatusView.tsx` | `monitor_service.zig:4602`（hold REST 响应期间 API/health 读取 inFlight=1、attempted/executed/deferred/failed 仍 0；结束后 inFlight=0、attempted=1、executed=1 且分区恒等）；`bookAudit.test.ts:217/233/313`（inFlight 不进入分区/不判 invalid、仅有 inFlight 判 empty、旧服务端缺字段显示 —） | `zig-debug.log`、`zig-releasefast.log`、`frontend-bookAudit.log` | PASS |
| R5 `/api/state` 缓存刷新 | `monitor_service.zig` `notifyChange()`（无锁原子 change_version ~398-404）；`finishAuditLocked`/发起 REST/`applyResyncSnapshotsLocked`/`noteInternalErrorLocked` 均触发；`getStateJson` 版本校验（~2204-2217） | `monitor_service.zig:4684`（在无任何新 feed 事件下连续调用 `/api/state` 分别看到 executed、deferred、failed 新计数）；D8-A/R5 等 | `zig-debug.log`、`zig-releasefast.log` | PASS |
| R6 `noteInternalError` 数据竞争 | `monitor_service.zig` `noteInternalErrorLocked`/`noteInternalError`（~512-528）；生产调用点全部 locked helper（见报告调用点审查表） | `monitor_service.zig:4795`（2 个 unlocked 线程×200 + 2 个 locked 线程×200 并发写 + 2 个 reader 线程×120 读 health/state JSON；无失败，internalErrors=800，按 60s 限频仍计数精确） | `zig-debug.log`、`zig-releasefast.log` | PASS |
| R7 `resyncDropped` 向后兼容 | `json_out.zig` legacy=`resyncIncomplete + resyncOverflowChanges` 并输出 `resyncDroppedDeprecated:true`（bookAudit ~584/592 与 health 顶层 ~728-731）；`web/src/bookAudit.ts`/`types.ts`/`SystemStatusView.tsx` 标明 deprecated | `monitor_service.zig:4839`（5m 溢出 +3、15m 溢出 +4 + 5m epoch_changed 一次 → `resyncIncomplete=3`、`resyncOverflowChanges=7`、legacy `resyncDropped=10`；health 顶层与 bookAudit/state 一致且 `resyncDroppedDeprecated=true`）；`bookAudit.test.ts:333`（前端分别展示事件次数/丢弃条数，不把 legacy 当精确值） | `zig-debug.log`、`zig-releasefast.log`、`frontend-bookAudit.log` | PASS |
| R8 replay 异常清理与计数 | `orderbook.zig` `replayPendingChangesDetailed` errdefer（~1147-1158）与 `last_replay_error_dropped_changes`（~240-241）；`monitor_service.zig` 异常分支（~1498-1524） | `orderbook.zig:2273`（allocator failure 遍历 fail_index 命中 before/after partial 两类错误：pending 清零、overflow/epoch 标志清除、synced=false、resync_state=.dropped、reason=replay_error、版本递增、不 tradable；新快照重试 empty 才能恢复 none）；`monitor_service.zig:5054`（service 级 fail_index 0..80 命中两类路径：incomplete 只 +1、overflow 不清零、重试不重复消费） | `zig-debug.log`、`zig-releasefast.log` | PASS |

## 说明

- 真实运行：上表 1–6 为实际执行命令；7 为 D4 设计草案在临时 SQLite 的校验（非实现代码）；8–9 如实标 SKIP，未伪装 PASS。
- 同步测试：R1–R8 全部使用合成 `TEST DATA ONLY` 数据/临时资源/随机本地假 REST 端口，不连接生产 API/8765/VPS/正式 archive。
- 无观察到的 flaky test；未删除或弱化既有断言。
