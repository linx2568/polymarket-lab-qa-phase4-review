# D4 状态机、崩溃时序与失败/恢复矩阵（仅设计）

- 配套：`D4-持久化架构技术提案-修订版.md`、`D4-schema-draft.sql`、`D4-API-schema.md`
- 状态集：`queued / running / done / failed / cancelled / interrupted`；`interrupted` 仅由启动恢复从旧进程遗留的 `queued|running` 写入，`resumable=0`，无恢复边。
- 结果持久化状态：`none / saved / failed / skipped / corrupt / evicted`；与 `status` 正交（见下表），`resultAvailable` 仅在 `saved` 时为 true。

## 1. 状态机（status）

```
                        POST /api/runs（校验通过；事务：INSERT jobs queued + state_event NULL→queued）
                                      │
                                      ▼
                                  ┌────────┐
             cancel（HTTP 事务）   │ queued │
        ┌─────────────────────────│        │──────────────────────────┐
        │                         └────────┘                          │
        ▼                                │ worker 事务 queued→running  │ 进程崩溃/强杀/未干净退出
   ┌───────────┐                         ▼                              ▼
   │ cancelled │                    ┌─────────┐                 ┌─────────────┐
   │(无 partial│                    │ running │                 │ interrupted │
   │ 时无结果) │                    └─────────┘                 │ resumable=0 │
   └───────────┘                     │   │   │                   │ 无结果       │
                                     │   │   └─ 安全点取消 → cancelled ──┐        └─────────────┘
                                     │   │       （partial=true 时可有结果）│
                                     │   │                               ▼
                                     │   │                          ┌───────────┐
                                     │   └─ 计算/数据错误 → failed ─▶│ cancelled │
                                     └─ 计算完成 → done（artifact 保存/失败/超限）
                                                  │
                                                  ▼
                                             ┌──────┐
                                             │ done │  status 永久不变；结果状态可 saved→corrupt/evicted
                                             └──────┘
```

终态集合 = `{done, failed, cancelled, interrupted}`；触发器 `trg_jobs_terminal_status_immutable` 拒绝对其 `UPDATE status`。

## 2. 状态 × 结果持久化状态（合法组合）

| status | cancelledPartial | resultPersistence | resultAvailable | job_results | /results（当前进程 live） | /results（重启后/持久化路径） |
| --- | --- | --- | --- | --- | --- | --- |
| queued/running | 0 | none | 0 | 无 | 409 `job_not_finished` | 409 |
| done | 0 | saved | 1 | 1 行 | 200（内存或已校验 artifact） | 200（校验通过） |
| done | 0 | failed | 0 | 无 | 200 仅当内存结果仍在（`persisted=false,resultSource=memory`） | 409 `result_unavailable`（reason=failed） |
| done | 0 | skipped | 0 | 无 | 200 仅内存（`persisted=false`） | 409 `result_unavailable`（reason=skipped） |
| done | 0 | corrupt | 0 | 无（已隔离） | 200 仅当内存仍在；否则 409 | 409 `result_corrupt` |
| done | 0 | evicted | 0 | 无 | 若内存仍保留可读，否则 409 | 409 `result_evicted` |
| cancelled | 0 | none | 0 | 无 | 409 `no_result` | 409 |
| cancelled | 1 | saved/failed/skipped/corrupt/evicted | 1 仅 saved | 仅 saved 时 1 行 | 同 done 对应行 | 同 done 对应行 |
| failed | 0 | none | 0 | 无 | 409（旧错误文案/`error`） | 409 |
| interrupted | 0 | none | 0 | 无 | （启动后不在内存活跃队列） | 409 `interrupted_no_result` |

**关键语义**：`done` 不会因为 `resultPersistence` 变为 `failed/skipped/corrupt/evicted` 而改写成 `failed` 或 `interrupted`；`GET /api/runs/{id}` 同时展示 `status=done` 与 `resultAvailable=false/resultPersistence=corrupt`，`/results` 返回明确 409 而不是伪造数据。

## 3. 正常完成写入时序（成功）

```
HTTP/worker          writer_conn (db_write_lock)        filesystem              read API
    │                       │                              │                       │
    │ (计算完成，内存 result)│                              │                       │
    │ build sanitized       │                              │                       │
    │ envelope (allowlist)  │                              │                       │
    │───────────────────────┼─────────────────────────────▶ write .tmp-* / fsync   │
    │                       │                              │ os.replace → results/<runId>.json.gz
    │                       │                              │ reopen verify size/SHA
    │  BEGIN IMMEDIATE      │                              │                       │
    │  UPDATE jobs status=done, progress=1.0,             │                       │
    │   result_persistence='saved', result_available=1 ...│                       │
    │  INSERT job_results(...)                             │                       │
    │  INSERT job_state_events(running→done)              │                       │
    │  COMMIT               │                              │                       │
    │ release db_write_lock │                              │                       │
    │ 短持 JobManager._lock 发布内存终态                    │                       │
    │                       │                              │                       │ GET reads DB snapshot;
    │                       │                              │                       │ read_conn sees done only after COMMIT
```

状态迁移+事件同事务点：`UPDATE jobs ...` 与 `INSERT job_state_events` 在同一 `BEGIN IMMEDIATE ... COMMIT`；失败任何一步回滚，artifact 成孤儿由启动/维护隔离，不出现 done 但无 `job_results`/无事件行。

Partial cancelled 同理：`status='cancelled', cancelled_partial=1, result_persistence='saved'` + `job_results` + `job_state_events(running→cancelled)` 同一事务。`cancelled_partial=0` 的取消事务只更新 jobs/事件，`result_persistence='none'`。

## 4. 启动恢复时序与崩溃点

启动恢复在 HTTP 监听/worker 启动之前、持有 `store.lock` 时完成：

```
open DB (new: PRAGMA page_size, auto_vacuum=INCREMENTAL, DDL, verify=2, WAL; existing: verify/migrate)
  → BEGIN IMMEDIATE
      INSERT runner_instances(current clean_shutdown=0)
      UPDATE old instances abandoned_detected_at_ms
      UPDATE jobs SET status='interrupted', interrupted_from_status=status,
        interrupted_at_ms=now, finished_at_ms=COALESCE(finished,now), progress=MIN(progress,0.99),
        resumable=0, result_available=0, result_persistence='none', error=...
        WHERE status IN ('queued','running')
      INSERT job_state_events(old→interrupted, actor='startup_recovery') 每行一条
    COMMIT
  → 处理 tombstone 队列（prepared/quarantined/committed）
  → 对账 job_results：校验路径/存在/大小/SHA/gzip/envelope；失败→标记 corrupt（status 不变）并隔离
  → 隔离 results 孤儿与 *.tmp-*（不认领为 done）
  → 清理配额/过期/checkpoint/incremental_vacuum
  → 计算 /health.persistence 摘要 → 启动 HTTP/worker
```

| 崩溃点 | 持久化状态/文件事实 | 下次启动动作 | 是否伪造完成/恢复 |
| --- | --- | --- | --- |
| queued 行已提交，worker 未取 | jobs=queued + event NULL→queued | 标 interrupted + event queued→interrupted；不重排/不执行 | 否 |
| worker 已取 running，计算中退出 | jobs=running；无 artifact/临时文件 | 标 interrupted；progress clamp ≤0.99；临时文件隔离 | 否；不恢复 checker/partial |
| artifact tmp 写到一半崩溃 | jobs=running；`results/*.tmp-*` 残留 | 标 interrupted；tmp 移 orphans/删除；无 job_results | 否 |
| artifact `os.replace` 完成但 DB 事务未提交 | jobs=running；`results/<runId>.json.gz` 完整但无引用 | jobs→interrupted；扫描为孤儿移入 orphans；不提升为 done | 否（严格不认领） |
| artifact 发布 + DB 终态事务 COMMIT 成功 | done/cancelled(partial) + saved + job_results + event | 保留终态；启动校验通过，只读可查 | 是真实完成 |
| DB 终态事务 COMMIT 前崩溃（包含 INSERT job_state_events 前/后） | 事务回滚：jobs 仍 running；无 job_results/events | 同上标 interrupted；artifact 孤儿隔离 | 否 |
| 清理 tombstone T1 prepared 后崩溃 | jobs=saved/available=1；job_results 仍在；tombstone prepared；文件在 results 或已到 quarantine | 恢复：若 results 存在→rename quarantine；执行 T2 标 evicted/删除 job_results/committed；删文件/tombstone | 不改变 status；无 corrupt 误报 |
| 清理 T2 后、删隔离文件前崩溃 | jobs=evicted/available=0；job_results 已删；tombstone committed；quarantine 文件在 | 删除 quarantine 文件 + tombstone | 否；/results 返回 409 evicted |
| 清理 T2 后、删除 tombstone 前崩溃 | 同上、tombstone committed | 同上，幂等 | 否 |
| 清理中 job_results 文件损坏/缺失且无 tombstone | jobs=saved/available=1；job_results 行在但文件坏/缺 | 标记 corrupt、available=0、reason；删除 job_results；合法损坏文件隔离；**status 保持 done/cancelled** | 不改 status；API 409 corrupt |
| 优雅退出时宽限期结束仍有 running | 可能 jobs=running；instance clean_shutdown=0 | 下次启动标 interrupted（不显示 running） | 否 |

## 5. 清理 tombstone 时序（配额驱逐示例）

```
Maintenance                        DB                              Filesystem
    │ pick victim (terminal, saved, old) │                              │
    │ BEGIN IMMEDIATE                    │                              │
    │ INSERT result_tombstones(phase='prepared', paths, sha)             │
    │ COMMIT (T1)                        │                              │
    │ (db_write_lock released)           │                              │
    │ canonical check paths              │                              │
    │ os.replace(results/<id>.json.gz → quarantine/<id>.<ts>.json.gz)    │
    │ (rename fails → keep prepared; no DB eviction; retry later)        │
    │ BEGIN IMMEDIATE                    │                              │
    │ UPDATE jobs SET result_persistence='evicted', result_available=0,  │
    │   result_persistence_reason='quota_count', result_updated_at_ms=.. │
    │   WHERE run_id=? AND status IN ('done','cancelled');              │
    │ DELETE FROM job_results WHERE run_id=?                             │
    │ UPDATE result_tombstones SET phase='committed' WHERE run_id=?      │
    │ COMMIT (T2)                        │                              │
    │ delete quarantine file (failed → retain committed tombstone)       │
    │ DELETE FROM result_tombstones (T3, after file removed)             │
```

## 6. 失败/恢复矩阵（状态/API/UI）

| 事件 | status | resultPersistence | resultAvailable | DB/tombstone | API 行为 | UI 显示 |
| --- | --- | --- | --- | --- | --- | --- |
| 计算完成 + artifact 成功 | done | saved | 1 | job_results 行 + event | `/results` 200 additive `persisted:true` | 已保存；可查看 |
| 计算完成 + 磁盘满/写失败 | done | failed | 0 | 无 job_results；event | live `/results` 200 `persisted:false,resultSource:"memory"`（当前进程）；重启后 409 `result_unavailable` | “计算完成，但结果未保存（重启后不可用）”；状态标签 warning，不显示“任务失败” |
| 单结果 > `MAX_SINGLE_RESULT_BYTES` | done/cancelled(partial) | skipped | 0 | 无 job_results | 同上（reason single_result_too_large）；重启后 409 | “结果超出持久化上限（16MiB 初始配置），未保存”；非失败 |
| 结果文件校验失败（读取/启动） | 保持 done/cancelled | corrupt | 0 | 删除 job_results；文件移 quarantine；事务短写 | 409 `result_corrupt`；`GET /runs/{id}` status=done + corrupt | “计算完成，但结果文件损坏/不可读”；不展示假 rows |
| 结果文件缺失且无 tombstone | 保持 done/cancelled | corrupt | 0 | 同上 reason artifact_missing | 409 `result_corrupt` | 同上（缺失） |
| 配额清理驱逐 | 保持 done/cancelled | evicted | 0 | tombstone 流程；删除 job_results | 409 `result_evicted` | “结果已因容量/过期清理（evicted）” |
| 配额清理 rename 失败 | 保持 saved | saved | 1 | tombstone prepared 保留重试 | 仍可正常读结果 | 管理日志/`persistErrors`；用户无感；下轮重试 |
| DB 终态事务提交失败 | 内存 live 终态；DB 行仍 running | failed（内存元数据） | 0 | 事务回滚；artifact 孤儿隔离 | 当前进程 live `/results` 可读（persisted=false）；重启按 interrupted | “结果仅内存可用，未持久化”；`persistErrors` 增加 |
| DB 损坏/无法打开 | 启动失败 | — | — | 不创建空库覆盖；报错退出 | 无 HTTP（fail-fast） | 启动日志明确修复建议 |
| 任务取消 queued | cancelled | none | 0 | 事务 + event | 200 `{runId,status:"cancelled"}`；`/results` 409 | “已取消（无结果）” |
| 任务取消 running（无 partial） | cancelled | none | 0 | 事务 + event | 同上 | “已取消” |
| 任务取消 running（有 partial） | cancelled cancelledPartial=1 | saved（或 failed/skipped） | 1 仅 saved | 同 done 事务 | 200；`/results` 返回 partial rows + `cancelled:true/partial:true` | “部分结果（取消前）”；若未保存标注原因 |
| 启动恢复旧 queued/running | interrupted | none | 0 | 事务 + event；`resumable=false` | `GET /runs/{id}` 200 status interrupted；`/results` 409 `interrupted_no_result` | “Runner 退出中断，未完成且不可恢复，请重新提交”；禁用取消/结果 |
| 历史结果身份不匹配 | 保持原终态 | saved（读取仍校验） | 1 | — | `/results` 200 + `identityMatchesCurrent:false`（或 null 不可比）+ reason | “历史版本结果（代码/数据指纹不同）”，警示但可读 |
| 列表/分页游标非法 | — | — | — | — | 400 `invalid_cursor` | 前端提示并重新加载第一页 |
| 配额超限但无可驱逐（全活跃） | 活跃任务照常 | — | — | 不驱逐 queued/running | 创建可能返回 503 队列满/持久化配额不足（按现有 MAX_IN_FLIGHT=16 先触发）；历史终态保留 | 表单错误提示（role=alert） |

## 7. 不变量清单（测试断言）

1. 任一时刻 `attempted` 等不变量不适用于 D4；D4 不变量：`result_available=1 ⇔ result_persistence='saved'`，且仅 `done` 或 `cancelled_partial=1` 的 cancelled 可 saved。
2. 终态 `status` 不可逆；损坏/清理不改 status。
3. 每次 `jobs.status` 改变同一事务必有一条 `job_state_events`（含 from/to/seq/actor/at）。
4. `interrupted` 仅由启动恢复产生且 `resumable=0, result_available=0, result_persistence='none'`。
5. 无 `job_results` 引用的孤儿结果文件永不提升为 done；tombstone 未 committed 前 job 保持 saved 可见。
6. 同一 `runId` 不覆盖旧终态（条件 UPDATE 受影响行数必须为 1）。
