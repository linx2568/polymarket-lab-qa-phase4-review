# D4 API Schema 与列表分页（仅设计）

- 配套：`D4-persistence-architecture-proposal-revised.md`、`D4-schema-draft.sql`
- 原则：保留既有 6 条回测接口的请求方法/路径/必填响应字段/正常路径状态码；所有新字段为 additive；新增 `GET /api/runs`。没有持久化记录时（store 禁用/旧 Runner），行为与原接口一致；新前端调用不存在的 `GET /api/runs` 收到 404/405 时隐藏历史区并回退。
- 第五阶段修订（2027-01-01）：本文件 API 字段/错误码/JSON 响应结构不变；仅明确 `GET /api/runs` 列表快照与状态迁移的一致边界（DB commit + 内存发布同处 `db_write_lock`，`list_and_snapshot` 在同一锁内复制 live/live_ids 后查 DB）；tombstone 阶段简化为 `prepared`/`committed`，不暴露为 API 字段；retention 清理只影响历史记录可见性，不改变既有接口契约。

## 1. 状态与结果字段

`status`: `"queued" | "running" | "done" | "failed" | "cancelled" | "interrupted"`

`resultPersistence`: `"none" | "saved" | "failed" | "skipped" | "corrupt" | "evicted"`

`resultAvailable`: boolean，严格语义 = 持久化结果文件当前可读（仅 `resultPersistence="saved"` 为 true）。

`resultSource`（仅 `/results` 响应与 live 状态可选）：`"memory" | "artifact" | null`。

`cancelledPartial`: boolean（仅 cancelled 可能 true）。

`resumable`: 恒 false。

`identityMatchesCurrent`: `true | false | null`（null = 当前身份不可用/stale，无法比较，不冒充匹配）。

## 2. 既有接口兼容扩展

### 2.1 `POST /api/runs?timeframe=5m|15m`

- 请求体：保持现状（校验/错误码不变：非法 timeframe/参数/缺失小时 400 等）。
- 成功响应：`202 {"runId": "...", "status": "queued", "timeframe": "5m"}`（字段不变）。
- 持久化启用时事务：`INSERT jobs(queued, sanitized request) + INSERT job_state_events(NULL→queued)` 在返回前提交；若事务失败返回 `503 {"error":"persistence_write_failed","code":"persistence_write_failed"}`（fail-closed，不创建无持久化记录的任务）。`BACKTEST_PERSISTENCE=0` 保持纯内存行为。**第五阶段修订 B**：创建在同一个 `db_write_lock` 临界区内完成 DB 事务 commit 与 live Job 发布（预构造内存记录，发布阶段不可失败），`list_and_snapshot` 不会在边界间看到“DB 有行但 live 缺失”或不完整状态（详见提案 §5.4）。
- 可选 additive 响应字段（获批后）：`persisted: true`；不强制旧前端。

### 2.2 `GET /api/runs/{runId}`

- 先查当前进程内存 Job（live，实时状态）；未命中查持久化 `jobs`（历史只读）；都无 → `404 {"error":"runId 不存在"}`。
- 200 响应（既有字段保持）：
  ```json
  {
    "runId": "run_...",
    "name": "...",
    "status": "done",
    "progress": 1.0,
    "timeframe": "5m",
    "createdAt": 0,
    "startedAt": 0,
    "finishedAt": 0,
    "summary": {},
    "error": null,
    "persisted": true,
    "readOnly": true,
    "resumable": false,
    "cancelledPartial": false,
    "resultAvailable": true,
    "resultPersistence": "saved",
    "resultPersistenceReason": null,
    "resultError": null,
    "interruptedAt": null,
    "interruptedFromStatus": null,
    "resultSource": "memory",
    "identity": {
      "runnerVersion": "0.2.0",
      "gitCommit": "...",
      "sourceSha256": "...",
      "loadedGitCommit": "...",
      "loadedSourceSha256": "...",
      "sourceHashVersion": 2,
      "sourceHashFiles": ["__init__.py", "data.py", "engine.py", "manifest.py", "runner.py", "strategies.py", "strategy-manifest.json"],
      "strategyManifestSha256": "...",
      "pythonVersion": "3.13.16",
      "pythonExecutable": "..."
    },
    "identityMatchesCurrent": true
  }
  ```
- 关键场景：
  - `done` + `resultPersistence="failed"|"skipped"|"corrupt"|"evicted"` 时 `status` 仍为 `"done"`、`resultAvailable=false`、`progress=1.0`；`resultError`/`resultPersistenceReason` 给出原因；绝不改写成 `failed`。
  - `cancelled` + `cancelledPartial=true` 可 `resultAvailable=true`（saved）或 false（failed/skipped/corrupt/evicted）；`cancelledPartial=false` 必 `resultPersistence="none", resultAvailable=false`。
  - `interrupted`：`resumable=false`、`resultAvailable=false`、`resultPersistence="none"`、带 `interruptedAt`/`interruptedFromStatus`（`queued|running`），无结果。
  - 历史只读记录 `readOnly=true`；live 记录 `persisted` 可为 true（若 DB 镜像已提交），当前进程内 live 结果仍通过内存优先。

### 2.3 `GET /api/runs/{runId}/results?page=&pageSize=`

- 参数：`page>=1`、`pageSize` 1..500（同现状；非法 400）。
- 解析顺序：
  1. `runId` 不存在 → 404；
  2. live 内存 Job 有 `result`（终态计算完成或 cancelled partial）→ 200，保持既有字段结构（`runId,page,pageSize,total,rows,grid,split,fillModel,...,status,cancelled...`），追加 `persisted`（是否已 saved）、`readOnly:false`、`resultSource:"memory"`、`resultPersistence`、`resultAvailable`（持久化文件可读性）。**即使 resultPersistence=failed/skipped，当前进程 live 结果仍可返回**（旧前端正常查看；新前端据 `persisted=false` 显示未保存警示）。
  3. 无 live 结果时查持久化 `jobs`：
     - 状态必须为 `done` 或 `cancelled` 且 `cancelledPartial=true`，且 `resultPersistence="saved"`、`resultAvailable=true`；否则 409：
       - `failed`/`interrupted`/无结果 cancelled → `409 {"error":"该任务无可用结果","code":"no_result","runId":...,"status":...}`；
       - `resultPersistence="failed"` → `409 code:"result_unavailable", reason:"failed"`；
       - `"skipped"` → `409 code:"result_unavailable", reason:"skipped"`；
       - `"corrupt"` → `409 code:"result_corrupt", reason:"corrupt"`；
       - `"evicted"` → `409 code:"result_evicted", reason:"evicted"`；
       - `queued/running` → `409 code:"job_not_finished"`。
     - 读取 artifact 前校验路径在 canonical `results/` 下、`artifact_sha256`/大小/gzip 解压/`envelope_sha256`/`runId`；失败按损坏流程标记 `corrupt`（不改 status）并返回 409 `result_corrupt`；不返回半截 rows。
     - 成功响应：既有 `/results` 全部字段保持（从 envelope.result 提取），追加 `persisted:true, readOnly:true, resultSource:"artifact", identity, identityMatchesCurrent, resultPersistence:"saved"`；分页从完整 rows 切片（page/pageSize 语义同现状），不改变字段名称；rows 数据不裁剪/不补造。
- 错误响应统一 `{"error": "...", "code": "...", ...context}`，HTTP 状态码 400/404/409/503；旧前端读取 `error` 字符串仍可用。

### 2.4 `POST /api/runs/{runId}/cancel`

- live queued：内存取消 + 单事务 `UPDATE jobs status='cancelled', cancelled_partial=0, result_persistence='none', finished_at_ms=...` + `job_state_events(queued→cancelled, actor='http')`；返回 200 `{"runId":..., "status":"cancelled"}`。**第五阶段修订 B**：该事务 commit 与 live 状态更新在同一个 `db_write_lock` 临界区内完成，list 不会看到中间态。
- live running：设置内存 cancel_event（`JobManager._lock` 内 `cancel_requested` 标志，不改 status、不写 DB）；HTTP 立即返回当前 status（仍 running）或按现有行为；最终由 worker 安全点在同一个 `db_write_lock` 边界内提交 `cancelled`（若有 partial 则 `cancelled_partial=1` + artifact 写入/失败状态）或 `done` + event 并发布内存终态。HTTP 线程绝不直接提交 running 的终态。
- 持久化终态只读记录（无当前 live 内存任务）：`409 {"error":"任务已终态，历史记录只读，不能取消","code":"job_terminal_read_only","runId":...,"status":...}`，不改任何状态/事件；`interrupted` 同样 409。
- 未知 runId → 404。

### 2.5 新增 `GET /api/runs`

- Query 参数：
  - `timeframe`: `5m|15m`，可省；非法 400 `invalid_timeframe`。
  - `status`: 六态之一，可省；非法 400 `invalid_status`。
  - `scope`: `all|live|persisted`，默认 `all`；非法 400 `invalid_scope`。
  - `limit`: 默认 20，范围 1..100；非法 400 `invalid_limit`。
  - `cursor`: 可省 opaque 字符串（base64url）；解码 JSON `{"v":1,"createdAtMs":int,"runId":str,"filterHash":hex16}`；`v!=1`/字段缺失/类型错/指纹不匹配 → 400 `invalid_cursor`。
- 排序：`created_at_ms DESC, run_id DESC`（游标稳定）；响应：
  ```json
  {
    "schemaVersion": 1,
    "items": [
      {
        "runId": "run_...",
        "name": "...",
        "status": "done",
        "cancelledPartial": false,
        "progress": 1.0,
        "timeframe": "5m",
        "createdAt": 0,
        "startedAt": 0,
        "finishedAt": 0,
        "summary": {},
        "persisted": true,
        "readOnly": true,
        "resumable": false,
        "resultAvailable": true,
        "resultPersistence": "saved",
        "resultPersistenceReason": null,
        "identityMatchesCurrent": true,
        "live": false
      }
    ],
    "limit": 20,
    "hasMore": false,
    "nextCursor": null,
    "persistence": {
      "enabled": true,
      "degraded": false,
      "resultCount": 1,
      "resultBytes": 12345,
      "persistErrors": 0,
      "persistLoadErrors": 0,
      "persistEvictions": 0,
      "persistSkipped": 0
    }
  }
  ```
- 列表不返回 rows；不包含 `queued/running` 的 result 字段。
- `scope=all` 合并算法（规范，防止漏项；第五阶段修订 B 一致边界）：
  1. **一致快照边界**：先获取 `db_write_lock`（若 writer 正处于“DB commit 后、内存 publish 前”则等待其完成整个边界）；在持锁期间短暂获取 `JobManager._lock` 复制 live 任务最小投影（≤32）→ `live_ids`，立即释放 `JobManager._lock`；**仍在 `db_write_lock` 内**用 `read_conn` 查询 DB。因所有状态迁移写路径均在 `db_write_lock` 内完成 DB commit + 内存发布，列表不会观察到旧 live 状态同时排除新 DB 状态；响应要么完整旧快照，要么完整新快照（`evidence/list-snapshot-consistency.log` 屏障测试覆盖创建、终态与多线程重复）。
  2. 规范化过滤：`timeframe/status` 对 live 投影和 DB 行采用同一判据；`scope=live` 仅 live；`scope=persisted` 仅 DB 且不合并；默认 `scope=all`。
  3. 游标条件（降序 keyset）：`(created_at_ms < c.createdAtMs) OR (created_at_ms = c.createdAtMs AND run_id < c.runId)`；对 live 与 DB 都应用同一条件。
  4. DB SQL（`live_ids` 非空时展开安全占位符；最多 32 个）：
     ```sql
     SELECT ... FROM jobs
     WHERE (:tf IS NULL OR timeframe = :tf)
       AND (:status IS NULL OR status = :status)
       AND (:has_cursor = 0 OR (created_at_ms < :c_created OR (created_at_ms = :c_created AND run_id < :c_run)))
       AND (:exclude_live = 0 OR run_id NOT IN (:live_0, :live_1, ...))
     ORDER BY created_at_ms DESC, run_id DESC
     LIMIT :limit_plus_one
     ```
     `limit_plus_one = limit + 1`。
  5. live 列表过滤 + 游标 + 排序后只保留前 `limit+1` 条。
  6. 两个**互斥**列表按 `(created_at_ms DESC, run_id DESC)` 归并，收集至多 `limit+1` 条；若异常重复 runId，live 优先并额外从 DB 取下一行补足（迭代直到凑满 limit+1 或无更多 DB 行；说明：正常 `NOT IN` 已保证互斥，此兜底只针对并发/不变量破坏）。
  7. `hasMore = len(merged) > limit`; `items = merged[:limit]`; `nextCursor = encode(items[-1], filterHash)` if hasMore else null。
  8. 为什么 DB 只取 `limit+1` 不再漏结果：DB 流显式排除了全部 live_ids，二者键空间不相交；有序流中超过 `limit+1` 的元素不可能进入并集 top-(limit+1)。与上一版不同，不需要“先 DB limit+1 再发现重复导致少项”；若 `live_ids` 为空 exclude 关掉，DB 取前 limit+1 即完整候选。
  9. 列表请求本身只读，但为与写路径“commit+发布”边界串行，需要短暂获取 `db_write_lock`（不修改任何数据、不持 `JobManager._lock` 查询 DB）；其他不需要 live+DB 合并的只读接口仍可在 WAL 下用独立只读连接，不获取 `db_write_lock`，也不得反向取锁。
- 第五阶段修订 C 对 API 无结构影响：tombstone `prepared`/`committed` 是内部持久化状态（`phase` 仅内部表字段），不输出字段；对外仍以 `resultPersistence`/`resultAvailable` 表达。Retention 清理到期历史 job 元数据/events 后，列表不再返回该 job（`GET /api/runs/{id}` 404），属既定 90 天/500 行保留策略；未到期、活跃、`saved` 结果保护任务保持可查。
- 旧 Runner 不实现该路由 → 新前端捕获 404/405 隐藏历史区并回退现有局部 jobs 行为，不阻塞当前控制台。

### 2.6 `GET /health` additive

保留全部现有字段（含 `ok`、`activeRunId` 仅表示当前内存 queued/running，不包含 interrupted/历史）；追加：
```json
"persistence": {
  "enabled": true,
  "degraded": false,
  "schemaVersion": 1,
  "resultCount": 0,
  "resultBytes": 0,
  "dbBytes": 0,
  "persistErrors": 0,
  "persistLoadErrors": 0,
  "persistEvictions": 0,
  "persistSkipped": 0,
  "config": {"maxPersistedResults": 32, "maxResultBytesTotal": 52428800, "maxSingleResultBytes": 16777216, "maxJobRows": 500, "maxMetadataAgeDays": 90, "note": "initial defaults; subject to empirical calibration"}
}
```
`storePath` 默认不返回，避免泄露本机路径；需要调试可通过显式配置开启。

## 3. 错误码总表

| HTTP | code | 场景 |
| --- | --- | --- |
| 400 | `invalid_timeframe` / `invalid_status` / `invalid_scope` / `invalid_limit` / `invalid_cursor` | GET /api/runs 参数/游标非法 |
| 400 | 既有参数校验错误 | POST /api/runs 保持原 400 |
| 404 | `run_not_found`（`error` 保持中文旧文案） | GET/POST cancel/结果未知 runId |
| 409 | `job_not_finished` | 未终态请求结果 |
| 409 | `no_result` / `result_unavailable` / `result_corrupt` / `result_evicted` | 结果状态不可用/损坏/已清理 |
| 409 | `interrupted_no_result` | interrupted 任务请求结果 |
| 409 | `job_terminal_read_only` | 对持久化终态调用 cancel |
| 503 | `persistence_write_failed` | 启用持久化时创建任务 DB 写失败（fail-closed） |
| 500 | `internal_error` | 非预期异常（不返回半截结果） |

## 4. 兼容性检查清单（实施阶段测试）

- 旧前端：仅调用 6 条旧路由，解析时忽略 additive 字段；`interrupted` 仅默认显示字符串；旧前端不调用 GET /api/runs；结果分页字段名不变。
- 新前端（获批后）：`BacktestRunStatus.status` 增 `"interrupted"`；新增列表/结果状态类型；遇到 `resultAvailable=false` 展示 `resultPersistence` 原因不调用结果；`GET /api/runs` 404/405 自动回退。
- 旧 Runner 无 `GET /api/runs` → 新前端隐藏历史区；旧 Runner 无 resultPersistence → 新前端按旧语义把 done/cancelled 视为可用内存结果。
