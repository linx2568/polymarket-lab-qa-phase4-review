# R6 `noteInternalError` 调用点同步审查表（静态审查 + 运行时测试）

- 审查提交：`ea28fb519a3c7da82f7566fc66b4fc0508818809`
- 结论：全仓仅 `src/server/monitor_service.zig` 定义/调用；生产代码全部使用 `noteInternalErrorLocked`（要求已持 `Service.mutex`），无已持锁再调用加锁包装/无递归锁；`noteInternalError` 包装只用于未持锁上下文（当前仅测试 `.unlocked` 线程调用）。`noteInternalErrorLocked` 内只做受锁字段递增、`notifyChange()`（无锁原子 `change_version.fetchAdd`）与 60s 限频 `std.log.warn`，不获取其它锁。

| # | 调用点（what 标签） | 代码位置（约） | 调用函数上下文 | 调用时是否持 `Service.mutex` | 依据 |
| --- | --- | --- | --- | --- | --- |
| 1 | `price_change.group` | `monitor_service.zig:842` | `handleFeedEvents`（WS 事件处理）锁内分组分配 | 是 | 函数开始 `self.mutex.acquire()` 一直持有到批处理结束/释放路径；调用为 `catch |err| self.noteInternalErrorLocked` |
| 2 | `price_change.buffer` | `monitor_service.zig:870` | `handleFeedEvents` 锁内缓冲增量 append | 是 | 同上锁作用域 |
| 3 | `stepPoll.upsert` | `monitor_service.zig:1093` | `stepPoll` 重锚/窗口更新 | 是 | 调用前 1091 行 `self.mutex.acquire()`，成功后释放 |
| 4 | `stepPoll.closed_upsert` | `monitor_service.zig:1139` | `stepPoll` closed 历史加载更新 | 是 | 调用前 1137 行 `self.mutex.acquire()` |
| 5 | `reconcile.sig_capacity` | `monitor_service.zig:1195` | `stepReconcile` 状态签名数组容量 | 是 | 调用前 1191 行 `self.mutex.acquire()` |
| 6 | `reconcile.sig_append` | `monitor_service.zig:1199` | `stepReconcile` 状态签名追加 | 是 | 同上锁作用域 |
| 7 | `reconcile.desired_up` | `monitor_service.zig:1225` | `stepReconcile` 订阅资产列表 | 是 | 同上锁作用域 |
| 8 | `reconcile.desired_down` | `monitor_service.zig:1226` | `stepReconcile` 订阅资产列表 | 是 | 同上锁作用域 |
| 9 | `reconcile.live_up` | `monitor_service.zig:1231` | `stepReconcile` LIVE 资产列表 | 是 | 同上锁作用域 |
| 10 | `reconcile.live_down` | `monitor_service.zig:1232` | `stepReconcile` LIVE 资产列表 | 是 | 同上锁作用域 |
| 11 | `reconcile.added_asset` | `monitor_service.zig:1270` | `stepReconcile` 新增资产列表 | 是 | 同上锁作用域 |
| 12 | `resync.replay` | `monitor_service.zig:1503` | `applyResyncSnapshotsLocked` replay 异常 | 是 | 函数契约调用方须持 `self.mutex`（`stepResync` 1418-1423 / `handleFeedEvents` 等锁内；测试亦持锁调用）；函数内不再加锁 |
| 13 | `stepAudit.compare`（strict 分支） | `monitor_service.zig:1748` | `stepAudit` 返回比较分配错误 | 是 | 调用前 1726 行 `self.mutex.acquire()`，1780 行释放 |
| 14 | `stepAudit.compare`（strict 外层错误） | `monitor_service.zig:1753` | `stepAudit` compare 错误 | 是 | 同上锁作用域 |
| 15 | `stepAudit.compare`（degraded 分支） | `monitor_service.zig:1770` | `stepAudit` mark mismatch 分配错误 | 是 | 同上锁作用域 |
| 16 | `noteInternalErrorLocked` 定义 | `monitor_service.zig:514` | 受锁 helper（递增 `internal_errors` + notifyChange + 60s 限频 warn） | 调用方必须持 | 文档注释 + 调用点审查；`notifyChange()` 为原子操作（402-404），不取锁 |
| 17 | `noteInternalError` 包装 | `monitor_service.zig:524` | 自行 `acquire` → locked helper → `release` | 自身加锁（不递归） | 仅测试 `InternalErrorThreadMode.unlocked`（4750）调用；生产无调用点 |
| 18 | 测试 `test.locked` | `monitor_service.zig:4753` | R6 并发测试 locked 线程 | 是（4752 acquire/4754 release） | 合成测试 |
| 19 | JSON 读取同步 | `getStateJson` 2204-2220；`getHealthJson`（在锁内读取 `internal_errors`/写 bookAudit） | API 读取 | 是（同一把 `Service.mutex`） | R6 测试 2 个 reader 线程各 120 次无失败、最终 JSON `internalErrors=800` |

## 调用点之外的共享字段写入审查

- `internal_errors`：仅 `noteInternalErrorLocked` 写入；`last_internal_error_log_ms` 仅同 helper 在锁内读写；无其他写入点。
- `audit_in_flight` / `audit_attempted` / `audit_executed` / `audit_degraded` / `audit_deferred` / `audit_failed` / `resync_*`：均仅在 `Service.mutex` 持有期写；`json_out.writeBookAuditJson` 由持锁的 `getStateJson`/`getHealthJson`/`getDiagnostics` 等读取。
- `notifyChange()` 只做 `change_version.fetchAdd(1, .monotonic)`，可在锁内/锁外调用，不会递归加锁或死锁。

## 验证

- 静态：Grep 全仓 `noteInternalError\(|noteInternalErrorLocked\(` 仅命中上述定义/调用；无遗漏。
- 动态：`monitor_service.zig:4795` R6 并发测试在 Debug 与 ReleaseFast 全量测试中均通过（248/248）。
