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

## 3. 正常完成写入时序（成功；第五阶段修订 B：DB commit 与内存发布同一 `db_write_lock` 边界）

```
HTTP/worker          writer_conn (db_write_lock)        filesystem              list/read API
    │                       │                              │                       │
    │ (计算完成，内存 result)│                              │                       │
    │ build sanitized       │                              │                       │
    │ envelope (allowlist)  │                              │                       │
    │──(锁外)───────────────┼─────────────────────────────▶ write .tmp-* / fsync   │
    │                       │                              │ os.replace → results/<runId>.json.gz
    │                       │                              │ reopen verify size/SHA
    │ acquire db_write_lock │                              │                       │
    │  BEGIN IMMEDIATE      │                              │                       │
    │  UPDATE jobs status=done, progress=1.0,             │                       │
    │   result_persistence='saved', result_available=1 ...│                       │
    │  INSERT job_results(...)                             │                       │
    │  INSERT job_state_events(running→done)              │                       │
    │  COMMIT               │                              │                       │
    │ (仍持 db_write_lock，不持 JobManager._lock)          │                       │
    │  acquire JobManager._lock → 发布内存终态 done → release JobManager._lock      │
    │ release db_write_lock │                              │                       │
    │                       │                              │                       │ list_and_snapshot waits
    │                       │                              │                       │ on db_write_lock; after
    │                       │                              │                       │ release sees done (live+DB consistent)
```

状态迁移+事件同事务点：`UPDATE jobs ...` 与 `INSERT job_state_events` 在同一 `BEGIN IMMEDIATE ... COMMIT`；失败任何一步回滚，artifact 成孤儿由启动/维护隔离，不出现 done 但无 `job_results`/无事件行。**`db_write_lock` 覆盖从 `BEGIN IMMEDIATE` 到内存发布完成的全过程**（文件 I/O/fsync 在锁外）；`list_and_snapshot` 在 `db_write_lock` 内先短暂 `JobManager._lock` 复制 live/live_ids，再查询 DB，故不会看到“DB 新 done + live 旧 running 且 DB 行被 live_ids 排除”的中间态（详见提案 §5.4 与 `evidence/list-snapshot-consistency.log`）。

Partial cancelled 同理：`status='cancelled', cancelled_partial=1, result_persistence='saved'` + `job_results` + `job_state_events(running→cancelled)` 同一事务，并在同一 `db_write_lock` 边界发布内存 cancelled；`cancelled_partial=0` 的取消事务只更新 jobs/事件，`result_persistence='none'`，同样在同一边界更新/移除内存状态。

### 3.1 创建 / queued→running / 取消的一致性边界（第五阶段修订 B）

| 迁移 | DB 事务（`db_write_lock` 内，`BEGIN IMMEDIATE`） | 内存发布（同一 `db_write_lock` 临界区、短暂 `JobManager._lock`） | 说明 |
| --- | --- | --- | --- |
| 创建 POST /api/runs | `INSERT jobs(queued)` + `job_state_events(NULL→queued)` commit | 插入 live Job(queued)（内存记录/字符串预先构造，发布为不可失败字段赋值） | 列表在边界内看不到“DB 有行但 live 缺”的不完整状态；边界后只看到一个新 queued（live 排除 DB 行，无重复） |
| queued→running | `UPDATE jobs status=running` + `queued→running` event commit | live.status=running | 列表边界前完整旧 queued，边界后完整新 running |
| 取消 queued | `UPDATE jobs status=cancelled,cancelled_partial=0,result_persistence='none'` + event commit | live 标 cancelled / 移出活跃队列（由边界内一致更新） | 取消结果 single snapshot 一致 |
| 取消 running | HTTP 只设置 `cancel_requested`（`JobManager._lock`，不改 status、不写 DB） | worker 在安全点执行终态边界（cancelled partial/none）或正常 done | 禁止 HTTP 直接写 running 终态，避免双重写者 |
| done / failed / cancelled 终态 | DB 终态事务 commit | 同一 `db_write_lock` 内发布 live 终态/结果元数据 | 旧阶段“commit→释放 db_write_lock→再 JobManager._lock”竞态已消除 |
| 启动恢复 interrupted | 启动事务标旧 queued/running→interrupted + events commit（HTTP 前单线程） | 无并发读者；内存初始化时即按 interrupted 历史只读 | 不自动恢复/不重跑 |

**锁顺序**：`db_write_lock` → `JobManager._lock`（仅短暂内存发布/复制）；**严禁 `JobManager._lock` → `db_write_lock`**；禁止在 `JobManager._lock` 内做 SQL/等待/文件 fsync。并发测试 `evidence/list-snapshot-consistency.log` 覆盖：DB commit 后/内存 publish 前人工暂停 + 同时 list（固定协议读者阻塞直到发布，返回完整新快照）、创建边界（仅一个 queued 无重复）、旧阶段协议被检测为不一致、3 轮多线程重复测试（无死锁/重复/漏项/非单调）、逆序锁检测。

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
  → 处理 tombstone 队列（仅实际写入的两个状态：prepared / committed；见 §5）
  → 对账 job_results：校验路径/存在/大小/SHA/gzip/envelope；失败→标记 corrupt（status 不变）并隔离
  → 隔离 results 孤儿与 *.tmp-*（不认领为 done）
  → 受控 retention：先驱逐仍 saved 的过期结果 → 清理到期终态 job 元数据（grant → 删 events → 删 jobs）→ 清理无引用旧 runner_instances（§4.1）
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
| 清理 tombstone T1 prepared 后、文件 rename 前崩溃 | jobs=saved/available=1；job_results 仍在；tombstone prepared；文件在 results/ | 恢复：results 存在 → canonical 校验后 `os.replace` 到 quarantine → T2 标 evicted/删除 job_results/committed → 删 quarantine 文件/tombstone；job status 不变 | 不改变 status；无 corrupt 误报 |
| 清理 tombstone T1 prepared 后、文件 rename 后/T2 前崩溃（仍 prepared，无 quarantined 中间态） | jobs=saved/available=1；job_results 仍在；tombstone prepared；文件已在 quarantine/，results/ 不存在 | 恢复：检测到 quarantine 已存在视为已隔离 → 执行 T2 标 evicted/删除 job_results/committed → 删文件/tombstone；幂等 | 不改变 status；不误判 corrupt |
| 清理 T2 后、删隔离文件前崩溃 | jobs=evicted/available=0；job_results 已删；tombstone committed；quarantine 文件在 | 删除 quarantine 文件 + tombstone | 否；/results 返回 409 evicted |
| 清理 T2 后、删除 tombstone 前崩溃 | 同上、tombstone committed | 同上，幂等 | 否 |
| 清理中 job_results 文件损坏/缺失且无 tombstone | jobs=saved/available=1；job_results 行在但文件坏/缺 | 标记 corrupt、available=0、reason；删除 job_results；合法损坏文件隔离；**status 保持 done/cancelled** | 不改 status；API 409 corrupt |
| 元数据 retention 事务 COMMIT 前进程崩溃（含 `os._exit`） | 事务未提交：SQLite 回滚 grant、event 删除、job 删除、旧实例删除；jobs/events/instances 完整保留 | 重启后按同一筛选条件幂等重试；删除同一批；再次运行返回空集 | 不伪造完成；不误删未到期/saved/活跃记录 |
| 元数据 retention 事务 COMMIT 后崩溃 | 已完整清理（job/event/实例/grant 原子生效） | 重启重跑返回空集（幂等）；仍保留未到期/queued/`saved` job 与引用其的 runner_instance | 否 |
| 优雅退出时宽限期结束仍有 running | 可能 jobs=running；instance clean_shutdown=0 | 下次启动标 interrupted（不显示 running） | 否 |

### 4.1 Job 元数据保留期清理与 `runner_instances` 处理（第五阶段修订 A）

```
Maintenance (db_write_lock)
  │ BEGIN IMMEDIATE
  │ 选出到期/超 500 行终态 jobs（status in done/failed/cancelled/interrupted, finished_at < cutoff,
  │   result_persistence <> 'saved', 无 result_tombstones 行）→ 未到期/queued/running/saved 不选
  │ INSERT INTO retention_batch(batch_id, run_id, reason, created_at_ms)  (每个选中 runId 一条 grant)
  │ DELETE FROM job_state_events WHERE run_id IN (SELECT run_id FROM retention_batch WHERE batch_id=?)
  │   ↳ BEFORE DELETE 触发器校验：存在 grant 且关联 job 为终态；否则 ABORT
  │ DELETE FROM jobs WHERE run_id IN (...)
  │   ↳ job_state_events 已空（FK ON DELETE RESTRICT 不阻止）；job_dataset_hours/job_results/retention_batch 随 FK 清理
  │   ↳ result_tombstones FK RESTRICT 仍会阻止（若存在未清理 tombstone，整事务回滚）
  │ DELETE FROM runner_instances
  │   WHERE instance_id NOT IN (SELECT runner_instance_id FROM jobs)
  │     AND stopped_at_ms IS NOT NULL AND stopped_at_ms < cutoff_ms
  │     AND (clean_shutdown = 1 OR abandoned_detected_at_ms IS NOT NULL)
  │ COMMIT
```

- 未到期记录保护：正常清理 SQL 只选 `finished_at_ms < cutoff`（或超过 500 行的最旧部分）的终态且非 `saved` job；受 trigger 保护的 event 删除还需终态 job 的 grant；测试断言未到期 job 及其全部 events、`saved` 结果 job 及其 `job_results`/events、queued job、仍被未到期 job 引用的旧 runner_instance 均保持不变。
- 一致性：事件与 job 元数据同保留期并在同一事务清理，不产生孤立事件或不可解释 job；`retention_batch` 随 job 删除自动清除；旧 runner_instance 仅在无任何 job 引用且已停止/超期时删除，活跃实例（`stopped_at_ms IS NULL`）与仍被引用实例保留。
- 测试证据：`evidence/job-state-events-retention-repro-and-test.log`（旧 phase4 DDL 冲突复现；phase5 DDL 3 pass / 0 fail，含子进程 `os._exit(42)` 崩溃回滚与幂等重跑）。

## 5. 清理 tombstone 时序（配额驱逐示例；仅 `prepared`/`committed` 两状态）

```
Maintenance                        DB                              Filesystem
    │ pick victim (terminal, saved, old) │                              │
    │ BEGIN IMMEDIATE                    │                              │
    │ INSERT result_tombstones(phase='prepared', paths, sha)             │
    │ COMMIT (T1)                        │                              │
    │ (db_write_lock released)           │                              │
    │ canonical check paths              │                              │
    │ os.replace(results/<id>.json.gz → quarantine/<id>.<ts>.json.gz)    │
    │ (rename fails → keep phase=prepared; no DB eviction; retry later)  │
    │ (rename succeeds → still phase=prepared; DB does not write quarantined) │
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

- 持久化状态只有 `prepared`（T1 后、T2 前，文件可在 results/ 或已在 quarantine/）与 `committed`（T2 后）；不存在 `quarantined`。DDL CHECK 与测试均拒绝 `quarantined`。
- 崩溃恢复按 §4 规则：`prepared` 根据两处文件位置幂等完成 rename + T2；`committed` 完成文件/tombstone 清理；不会把已 rename 未 T2 的情况误判 corrupt 或 evicted。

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
| 元数据保留期清理（90 天/500 行） | 未到期/活跃/`saved` job 不变；到期终态非 saved job 删除 | 仅受影响 job 及其 events 删除；`evicted/corrupt` 等结果状态保留 | 0（终态删除后无行；历史结果已按驱逐状态处理） | 受控 retention 事务（grant → 删 events → 删 jobs → 清无引用旧实例） | 列表不再返回已清理 job；未到期/受保护记录仍可查 | 历史中已清理记录消失，属既定保留策略；不把清理失败说成成功 |
| 元数据清理中 DB 失败/崩溃 | 事务回滚，所有行保持原状 | 原状态不变 | 原值 | SQLite 回滚 grant/删除；重启幂等重试 | 与清理前一致 | 无数据丢失；维护记录 `persistErrors` 并在下轮重试 |
| 旧 runner_instance 清理 | 仅删除无 job 引用、已停止且超期（`clean_shutdown=1` 或 abandoned）的旧实例 | — | — | 同一 retention 事务内删除；活跃/仍被未到期 job 引用实例保留 | 历史 job 的 `runnerInstanceId` 仍可解析（若 job 仍在则实例 FK 保留） | 不显示在用实例被删 |

## 7. 不变量清单（测试断言）

1. 任一时刻 `attempted` 等不变量不适用于 D4；D4 不变量：`result_available=1 ⇔ result_persistence='saved'`，且仅 `done` 或 `cancelled_partial=1` 的 cancelled 可 saved。
2. 终态 `status` 不可逆；损坏/清理不改 status。
3. 每次 `jobs.status` 改变同一事务必有一条 `job_state_events`（含 from/to/seq/actor/at）；events 的 UPDATE 永远禁止，DELETE 仅在 `retention_batch` grant 且 job 为终态时允许；直接删除带事件的 job 被 FK/RESTRICT 或触发器拒绝；不存在绕过 `foreign_keys`/触发器的清理路径。
4. `interrupted` 仅由启动恢复产生且 `resumable=0, result_available=0, result_persistence='none'`。
5. 无 `job_results` 引用的孤儿结果文件永不提升为 done；tombstone 未 `committed` 前 job 保持 saved 可见；tombstone phase 只允许 `prepared`/`committed`（拒绝 `quarantined`）。
6. 同一 `runId` 不覆盖旧终态（条件 UPDATE 受影响行数必须为 1）。
7. 元数据保留期清理只在受控 retention 事务中进行：grant 先于 event 删除，event 删除先于 job 删除；同一事务中处理无引用旧 runner_instance；未到期/queued/running/`saved` 结果 job 不被选；COMMIT 前崩溃全回滚且重跑幂等。
8. 所有影响列表可见性的状态迁移（创建/queued→running/取消/终态/恢复）在同一个 `db_write_lock` 临界区完成 DB commit + 内存发布；`list_and_snapshot` 在同一 `db_write_lock` 内复制 live/live_ids 并查询 DB；禁止 `JobManager._lock → db_write_lock` 逆序；`JobManager._lock` 内不做 DB/fsync。
9. 列表合并结果在任一稳定边界上：每个 runId 最多出现一次（live 优先/SQL 排除 live_ids）、无漏项；读到的状态属于完整旧快照或完整新快照，不出现 live 旧状态与 DB 新状态被排除的组合。

