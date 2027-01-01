# D4 回测结果持久化架构技术提案（修订版，仅设计不实施）

- 日期：2027-01-01（第五阶段设计闭环修订）
- 状态：PROPOSED（第五阶段修订版；提交 ChatGPT 测试负责人评审；**本阶段不实施任何 D4 持久化代码**，不修改 ADR-042 原文，ADR-062 保持 PROPOSED）
- 基线：Git `3af80d9` + 第四阶段 D8 修复 `ea28fb5` + 第五阶段 R1 展示稳定性小提交 `88a02db`（另见 ADR-061）；`backtest/runner.py`、`backtest/engine.py`、`backtest/data.py`、`web/src/components/BacktestView.tsx`、`web/src/backtestContract.ts` 与现有 6 条回测接口。
- ADR 编号：开始第四阶段时 `.ai/DECISIONS.md` 最后编号为 **ADR-060**；D8 修复记录为 ADR-061（ACCEPTED），因此本 D4 草案使用 **ADR-062（PROPOSED）**。ADR-042 保持原文不变，本提案是对其“内存保留 32、重启丢失属预期”的有意有限修订。
- 第五阶段设计闭环修订摘要：解决第四阶段审查发现的 **A：`job_state_events` 保留/删除冲突**、**B：`list_and_snapshot` DB commit 与内存发布竞态**、**C：`result_tombstones` 未使用的 `quarantined` 状态**；对应修订见 §1.1、§3、§5、§6、§7、§8、§10，并在 `evidence/` 提供合成临时 SQLite/并发屏障测试日志（不代表 D4 已实现）。
- 配套文件：
  - 完整 DDL：`D4-schema-draft.sql`
  - 状态机/崩溃时序/失败恢复矩阵：`D4-state-machine-and-crash-recovery.md`
  - API schema 与分页合并算法：`D4-API-schema.md`
  - ADR 草案：`ADR-062-D4-persistence-and-interrupted-semantics-draft.md`
  - ADR-042 逐项影响矩阵：`D4-ADR-042-impact-matrix.md`
  - 测试计划与待决策事项：`D4-test-plan-and-open-decisions.md`
  - 第五阶段 D8 独立源码审查报告：`D8-source-independent-review.md`

## 1. 结论与相对上一版的关键修订

推荐仍为 **方案 C：Python 标准库 `sqlite3` 元数据/状态库 + 独立不可变 `.json.gz` 结果文件**（所有标准库：`sqlite3`/`json`/`gzip`/`hashlib`/`os`/`pathlib`/`threading`；若评审不接受 `sqlite3`，方案 B 纯 JSON/JSONL 文件为备选）。本版逐项修复上一版评审缺口：

1. **`runner_instances` 完整 DDL/索引/约束/生命周期**（§3、DDL 文件）：UUID 实例、PID、进程/注册时间、`last_seen_at_ms`、`stopped_at_ms`、`clean_shutdown`、`exit_reason`、`abandoned_detected_at_ms`、`runner_version`，CHECK 保证“干净退出必须有停止时间、abandoned 不早于注册”，FK `jobs.runner_instance_id -> runner_instances(instance_id) ON DELETE RESTRICT`，索引覆盖未关闭实例/启动时间查询。
2. **终态与结果文件状态统一拆分**：
   - `status = done` 仅表示**计算完成**；
   - `resultAvailable` 表示**持久化结果文件当前可读**（仅 `resultPersistence=saved` 时为 true）；
   - `resultPersistence = none|saved|failed|skipped|corrupt|evicted` 描述结果持久化结局；
   - `cancelled` 可带 partial artifact：新增 `cancelledPartial` 标志；**只有 `cancelledPartial=true` 的 cancelled 才允许结果文件**；
   - **终态不可变**：结果文件损坏/清理只改 `resultPersistence=corrupt/evicted` 与 `resultAvailable=false`，**绝不把 `done` 偷偷改成 `failed` 或另一个终态**（DB 触发器 + CHECK + 恢复流程三重约束）。
3. **矛盾修复**：撤销上一版“只有 done 可关联结果”的不变量，改为“结果可读的终态 ∈ {done, cancelled 且 cancelledPartial=true}”，并用表约束/触发器/状态机一致表达；`failed`/`interrupted`/无部分结果的 `cancelled` 永远无 artifact。
4. **同事务**：所有 `jobs.status` 更新与对应 `job_state_events` 插入强制在同一个 `BEGIN IMMEDIATE ... COMMIT` 中；触发器/测试防止只改 jobs 不写事件或反之（§5）。
5. **连接与锁**：单写者连接（`db_write_lock` 串行全部写事务）+ HTTP 只读连接；明确 HTTP / worker / maintenance 的 connection 归属、事务边界、锁顺序与禁止反向加锁；compute 与 artifact I/O 不持 DB 写锁（§6）。
6. **PRAGMA 时机**：新库在任何建表/写页前设置 `auto_vacuum=INCREMENTAL` 并验证返回 2，再 `journal_mode=WAL`；已有库切换需独占启动 `PRAGMA auto_vacuum=INCREMENTAL; VACUUM;`（必要时先退出 WAL/checkpoint）；每连接设置 `foreign_keys/synchronous/busy_timeout`（§6.2）。
7. **分页合并**：修正 live + SQLite 合并的 `limit/cursor`：live 与 DB 差异集在写锁内取得一致快照；SQL 明确 `run_id NOT IN (live_ids)` 去重并取 `limit+1`，live 列表也按同一游标筛选并排序，两个**互斥**有序流做 top-(limit+1) 归并；不再因 DB 先取 `limit+1` 后去重不足而漏项；游标绑定过滤条件指纹（§7 / API 文档）。
8. **清理 tombstone/隔离（第五阶段修订 C）**：`result_tombstones` 只保留实际写入的 **`prepared` → `committed`** 两个阶段（移除从未写入的 `quarantined`）；`prepared` 涵盖文件仍在 `results/` 与已 `os.replace` 到 `quarantine/` 两个时点（DB 不区分，恢复时同时检查两处）；先隔离文件再提交 DB 驱逐；崩溃恢复按两阶段幂等续作，缺失文件但有 tombstone 不会被误判 corrupt；损坏结果隔离并把持久化状态置 `corrupt` 不改 status（§8）。
9. **存储路径 canonical 校验**：`os.path.realpath` + Windows reparse point/junction 解析；对 canonical root 与 archive/源码/录制/同步目录比较（不只在字符串层比较）；创建后二次 canonical 校验，拒绝 `results`/`quarantine` 子目录为符号链接或逃逸（§4）。
10. **request/effectiveConfig allowlist**：显式字段白名单与嵌套清洗，未知字段丢弃，绝不保存任意请求头、环境变量、凭据、dataDir/绝对归档路径；写入前 canonical JSON + 大小限制（§9）。
11. **失败状态/API/UI**：磁盘写失败、DB 事务失败、损坏、容量超限都有明确 `resultPersistence`/`resultPersistenceReason`/`errorCode` 和前端显示（§5/API/失败矩阵）。
12. **配额初始配置**：32 份 / 50 MiB 总结果 / 16 MiB 单结果 / 500 行 / 90 天标注为**初始配置默认值**（可配置；需按实测调优并更新 ADR/测试，不是永久常量）（§10）。
13. **保留 6 条既有 API 契约 + 新增 `GET /api/runs` 游标分页**，定义 `interrupted`、partial cancelled、只读历史；`GET /api/runs/{id}` 与 `/results` 为 additive 扩展（API 文档）。
14. **ADR-042 有意修订**：完成结果受保护、非终态启动标 `interrupted`（`resumable=false`）、**不支持 checkpoint/resume**；需批准 ADR-062 草案后方可实施（兼容矩阵文档）。

### 1.1 第五阶段设计闭环修订（A/B/C）

15. **修订 A：`job_state_events` 保留策略与 append-only 冲突（§3、§5.3、§10、DDL）**：保留 `job_state_events` append-only 语义，但改为**受控 retention 事务**清理，不关闭 `foreign_keys`、不绕过触发器：
   - `job_state_events.run_id` 外键改为 `ON DELETE RESTRICT`（直接删除仍有事件的 job 被外键拒绝）；
   - 新增 `retention_batch(batch_id, run_id, reason, created_at_ms)` 控制表（`run_id` FK → jobs ON DELETE CASCADE；仅 maintenance 清理事务写入 grant）；
   - `BEFORE DELETE ON job_state_events` 触发器仅当 `OLD.run_id` 存在对应 `retention_batch` grant 且关联 job 为**终态**（`done/failed/cancelled/interrupted`）时才允许删除；直接 `DELETE` 事件仍被拒绝；
   - 正常清理事务（同一 `BEGIN IMMEDIATE ... COMMIT`）：筛选到期/超限的终态且非 `saved`、无未完成 tombstone 的 jobs → 插入 batch grant → 显式删除这些 job 的 events → 删除 jobs（`job_dataset_hours`/`job_results`/`retention_batch` 按既有 FK 清理）→ 删除已无 job 引用且超过保留期的旧 `runner_instances` → `COMMIT`；
   - 删除顺序保证事件与 job 元数据同生命周期、无孤立事件/job；`saved` 结果必须先经 §8 tombstone 驱逐为 `evicted` 才可进入元数据清理；崩溃在 COMMIT 前时 SQLite 回滚全部 grant/删除，重启幂等重试；清理中 `os._exit` 子进程崩溃测试已通过（`evidence/job-state-events-retention-repro-and-test.log`）。
16. **修订 B：`list_and_snapshot` 与状态发布一致性边界（§5.4、§6.1、§6.3、§7、API 文档）**：
   - 所有影响持久化状态/列表可见性的状态迁移（创建、`queued→running`、取消、`done/failed/cancelled` 终态、恢复 `interrupted`）统一采用**同一 `db_write_lock` 临界区覆盖 DB 事务提交 + 内存发布**：`db_write_lock` → `BEGIN IMMEDIATE` → 写 jobs/事件/结果行 → `COMMIT` →（仍持 `db_write_lock`，不持 `JobManager._lock`）短暂获取 `JobManager._lock` 发布内存状态 → 释放 `JobManager._lock` → 释放 `db_write_lock`；
   - `list_and_snapshot` 在 `db_write_lock` 内先短暂持 `JobManager._lock` 复制 live 投影与 `live_ids`、释放 `JobManager._lock`，再在仍持 `db_write_lock` 时查只读 DB 并归并；因此不会出现“DB 已提交新状态、内存仍旧且 DB 新行被 live_ids 排除”的中间态；响应要么完整旧快照、要么完整新快照；
   - 严格锁顺序 `db_write_lock → JobManager._lock`，**禁止 `JobManager._lock → db_write_lock` 逆序**；`JobManager._lock` 临界区只做内存复制/发布，不包含 SQL 事务、SQLite 等待或文件 fsync；artifact 写入/fsync 在 `db_write_lock` 外完成；
   - 并发屏障与多线程重复测试（固定协议通过、旧阶段协议被检测为不一致）见 `evidence/list-snapshot-consistency.log`。
17. **修订 C：`result_tombstones` 状态集简化（§8、状态机、DDL、恢复矩阵、测试计划）**：DDL CHECK 与全部设计/流程/恢复矩阵只保留 `prepared` 与 `committed` 两个实际写入状态；`prepared` 阶段持久化覆盖 rename 前后，恢复时根据 `results/`/`quarantine/` 文件实际位置幂等处理；不再声称使用 `quarantined` 状态，DDL 测试确认写入 `quarantined` 被 CHECK 拒绝。

## 2. 范围与非目标

**目标**：本地 Windows Runner 对已完成/已取消 partial 结果提供持久化保护；重启后可只读查询状态/结果；进程异常退出留下的 queued/running 任务在下次启动明确标 `interrupted`；记录代码/数据集/参数/结果哈希证据；不改变回测数学、策略口径、数据完整性校验、Zig/VPS/归档边界。

**非目标**：不做真正的断点恢复/checkpoint（`interrupted` 永不自动重跑、`resumable` 恒 0）；不做多 Runner 共享存储（`store.lock` 独占）；不持久化每个进度 tick 的完整 rows；不引入第三方依赖/外部数据库服务；不改 ADR-042 原文；不写 VPS/archive/recordings/session 数据。

## 3. 存储布局、数据表与生命周期摘要

```
%LOCALAPPDATA%\polymarket-lab\backtest-runs\      # 默认根；BACKTEST_RUNS_DIR 仅测试/隔离覆盖
  runs.db + runs.db-wal + runs.db-shm             # SQLite 元数据（WAL）
  store.lock                                      # 单 Runner 独占文件锁
  results/<runId>.json.gz                         # 不可变已保存 artifact
  quarantine/<runId>.<ts>.<nonce>.json.gz         # 清理/损坏隔离区（待 tombstone 收尾）
  orphans/<runId>.<ts>.<nonce>.json.gz            # 无法归属的孤儿/未知文件隔离（不自动认领）
  results/*.tmp-<pid>-<nonce>                     # 仅本次写入临时文件；启动/维护隔离
```

- **默认开关**：建议获批后 CLI Runner 默认开启（`BACKTEST_PERSISTENCE=1` / 配置 `enabled=True`）；`BACKTEST_PERSISTENCE=0` 明确回退纯内存旧行为；`JobManager(store=None)` 默认保持现有单测纯内存。
- **单实例锁**：启动时获取 `store.lock`（Windows `msvcrt.locking` / POSIX `fcntl.flock`）；失败则拒绝启动持久化模式（不两实例写同一 store）。
- **表清单**（完整 DDL/CHECK/索引/触发器见 `D4-schema-draft.sql`）：
  - `schema_migrations(version, applied_at_ms, description)`；
  - `meta(key, value)`；
  - `runner_instances`：实例生命周期（见下）；
  - `jobs`：终态/进度/请求与生效配置/结果持久化状态/版本与数据指纹；终态 status 不可变触发器；
  - `job_dataset_hours(run_id,hour,is_lookahead,manifest_sha256,files_json)`：逐小时输入证据（相对 hour/文件名/大小/SHA；不存绝对路径）；
  - `job_results`：已校验 artifact 元数据（`relative_path` 强制 `run_id || '.json.gz'` 且无 `/`、`\`、`..`；`artifact_sha256`/`envelope_sha256`/bytes/schema）；只在 `jobs.result_persistence='saved' AND result_available=1 AND (status='done' OR (status='cancelled' AND cancelled_partial=1))` 时允许插入（触发器强制）；行不可 UPDATE；
  - `job_state_events`：状态迁移 append-only 审计日志（`run_id, seq` 唯一、`actor`、`from/to`、`reason`、`detail_json`）；`UPDATE` 永远禁止；`DELETE` 仅在受控 `retention_batch` grant（终态 job）下允许，FK `ON DELETE RESTRICT` 防止直接删除仍有事件的 job；事件与所属 job 元数据同一保留期（见 §5.3/§10）；
  - `retention_batch(batch_id, run_id, reason, created_at_ms)`：受控 retention grant（第五阶段修订 A）；仅在维护清理同一事务内插入，job 删除时随 FK ON DELETE CASCADE 移除；正常清理不选未到期/未超限/非终态/`saved` 结果 job；
  - `result_tombstones`：清理两阶段日志（`phase prepared|committed`、原路径/隔离路径/哈希/原因；第五阶段修订 C 移除未使用的 `quarantined`）。
- **`runner_instances` 生命周期**：
  1. 启动恢复开始时（HTTP 监听前、持有 `store.lock`）在同一恢复事务内插入当前实例：`instance_id=uuid4()`、`pid`、`process_started_at_ms`、`started_at_ms`、`last_seen_at_ms=started`、`clean_shutdown=0`、`stopped_at_ms=NULL`、`abandoned_detected_at_ms=NULL`、`runner_version`。
  2. 同一事务把旧实例中 `clean_shutdown=0 AND stopped_at_ms IS NULL` 的行标记 `abandoned_detected_at_ms=now`（异常退出/被强杀的诊断证据；不影响已存在 jobs 归属）。
  3. 运行期 maintenance 以低频（如 30s，单行 UPDATE，不阻塞 HTTP）更新当前实例 `last_seen_at_ms`。
  4. 优雅关闭：先停 HTTP accept → 取消/等待活跃任务收敛（宽限期内 queued 标 cancelled、running 在安全点 cancelled/结束）→ 若所有任务已终态则 `UPDATE runner_instances SET clean_shutdown=1, stopped_at_ms=now, exit_reason=? WHERE instance_id=?`；宽限期结束仍有 running 未收敛则**不写** `clean_shutdown=1/stopped_at_ms`（保持未干净退出），下次启动将其置 interrupted。
  5. 保留/清理：FK `jobs.runner_instance_id ON DELETE RESTRICT` 防止删除仍被任务引用的实例；仅当无 jobs 引用、已停止（`stopped_at_ms` 非空且 `clean_shutdown=1` 或已记 `abandoned_detected_at_ms`）且 `stopped_at_ms/last_seen_at_ms` 早于元数据保留期的旧实例由维护清理事务删除（§5.3/§10）。
- **状态/结果状态的合法组合**（`jobs` CHECK 同步强制）：

| status | 计算含义 | cancelledPartial | resultPersistence（允许值） | resultAvailable | job_results 行 |
| --- | --- | --- | --- | --- | --- |
| queued/running | 未终态 | 0 | none | 0 | 无 |
| done | 计算完成（不可变） | 0 | saved / failed / skipped / corrupt / evicted | 1 仅 saved | 仅 saved 时 1 行 |
| cancelled | 取消完成（不可变） | 0 | none | 0 | 无 |
| cancelled | 取消时已有 partial result | 1 | saved / failed / skipped / corrupt / evicted | 1 仅 saved | 仅 saved 时 1 行 |
| failed | 计算/数据/处理失败 | 0 | none | 0 | 无 |
| interrupted | 启动恢复发现旧进程非终态（不可恢复） | 0 | none | 0 | 无 |

> `resultPersistence` 在终态提交时确定初值；之后仅允许因真实文件事件从 `saved` → `corrupt`（校验失败/缺失无 tombstone）、`saved` → `evicted`（配额清理 tombstone 完成）或 `saved` → `corrupt/evicted`（隔离流程）；`failed/skipped/corrupt/evicted` 不自动重试成 saved（重跑需新 runId）。终态 `status` 永不因此变化。

## 4. 存储路径安全（canonical path / Windows reparse 点）

启动时（若启用持久化）与创建子目录前执行 `validate_store_layout(root)`：

1. **绝对化与 canonical 化**：
   - 取 `root = Path(config.root)`（默认 `%LOCALAPPDATA%\polymarket-lab\backtest-runs`），先 `absolute()` 去除相对路径歧义。
   - `canonical = Path(os.path.realpath(root))`（Python 3.13 在 Windows 上解析 symlink/junction/reparse point 到最终目标；对不存在的尾部路径解析已存在的最近祖先再补剩余段）。同时逐段检查已存在组件 `os.path.isjunction(p)`（3.12+）与 `lstat().st_file_attributes & FILE_ATTRIBUTE_REPARSE_POINT`（ctypes/stat），将解析后的真实路径作为比较依据；**不信任用户提供的未解析字符串**。
2. **禁止区域比较**（对双方都 canonical 化、Windows 下 `normcase`，用 `is_relative_to`/`samefile` 逻辑比较）：
   - 禁止等于/位于以下路径之内：5m archive（`...\recordings\archive`）、15m archive（`...\recordings-15m\archive`）、录制根 `recordings`/`recordings-15m`/`raw`、`shadow-sessions`、同步状态目录、项目源码仓库根（`Path(__file__).resolve().parents[1]`）及其 `.git`、VPS/部署目录（若显式配置）。
   - 额外禁止根目录是上述任一禁止目录的**祖先**（避免把存储直接铺进 `polymarket-lab` 根而混入 sync-status/录制；默认子目录 `backtest-runs` 不触发）。
   - 若 canonical 路径落在禁止区域内（包括“字符串路径看起来安全但 junction 指向 archive/源码”的情况）→ 启动失败，报 `persistence_root_forbidden`，**不自动换目录、不创建任何文件**。
3. **子目录验证**：对 `results/`、`quarantine/`、`orphans/`：
   - `mkdir(exist_ok=True)` 前检查路径不是 symlink/junction/reparse point；创建后 `canonical_child = Path(os.path.realpath(child))` 必须 `is_relative_to(canonical_root)` 且不等于根以外的禁止目录；否则拒绝启动。
   - 写 artifact 时用 `relative_path` 固定格式 `<runId>.json.gz`，打开前 `final_path.resolve(strict=False)` 必须位于 `results_canonical` 之下；拒绝任何绝对路径、`..`、分隔符或符号链接目标；文件名与 runId 统一正则 `[A-Za-z0-9_\-]+`。
4. **运行期复查**：维护清理/迁移前后再次 canonical 校验 `quarantine` 路径；若根目录被外部替换为 junction/指向禁止区，维护操作 fail-closed 并记录 `persistErrors`，不删除/移动文件。

## 5. 事务边界、终态提交与失败语义

### 5.1 不变量

- 任何 `jobs.status` 变更与一条 `job_state_events(run_id, seq, from_status, to_status, at_ms, actor, reason, detail_json)` 插入**必须同一 `BEGIN IMMEDIATE` 事务**；不允许单独 `UPDATE status`。`seq` 在事务内取 `COALESCE(MAX(seq),0)+1`（`UNIQUE(run_id,seq)` 串行保护）。
- 终态不可逆：触发器 `trg_jobs_terminal_status_immutable` 拒绝任何终态 status 改变；应用层 `WHERE run_id=? AND status=?` 条件迁移。
- `done` 或 `cancelled(partial=true)` 的最终提交事务顺序固定：
  1. 计算完成/取消返回 partial result（内存）；
  2. 构建 sanitized envelope；结果文件原子发布：`tmp` 写 → `flush` → `os.fsync` → close → `os.replace` 到 `results/<runId>.json.gz`（同卷原子）→ 重开校验大小与 SHA256；
  3. 单 SQLite 写事务在 `db_write_lock` 内执行（此时**不**持有 `JobManager._lock`）：
     - `UPDATE jobs SET status='done'|'cancelled', cancelled_partial=?, progress=1.0, finished_at_ms=?, updated_at_ms=?, summary_json=?, result_persistence='saved', result_available=1, result_persistence_reason=NULL, result_updated_at_ms=?, error=NULL... WHERE run_id=? AND status='running'`；
     - `INSERT INTO job_results(...)`；
     - `INSERT INTO job_state_events(...running→done/cancelled...)`；
     - `COMMIT`。
  4. **仍持有 `db_write_lock`**（尚未释放）短暂获取 `JobManager._lock` 更新内存可见状态并释放 `JobManager._lock`，然后才释放 `db_write_lock`；若受影响行数不为 1（已被取消/恢复）回滚并清理本次 artifact（走 tombstone/临时清理；绝不覆盖旧终态）。任何 `list_and_snapshot` 在步骤 3–4 之间都必须等待 `db_write_lock`，因而不会观察到“DB 新终态 + 内存旧 running”的中间态。
- **失败终态**（在 artifact 之前或之后失败）：
  - 计算/数据错误：单事务 `UPDATE jobs status='failed', error=?, error_code=?, result_persistence='none', result_available=0, ...` + `job_state_events`，`COMMIT`。
  - 无 partial 的取消：单事务 `status='cancelled', cancelled_partial=0, result_persistence='none', result_available=0` + event。
- **结果文件写入失败**（磁盘满/权限/IO 错误）：不改计算终态；单事务 `status='done'`（或 cancelled partial）`cancelled_partial=?`、`result_persistence='failed'`、`result_available=0`、`result_persistence_reason='disk_write_failed'|...`、`result_updated_at_ms=?`、`error` 保留计算错误（若无可为 null），另记 `error_code='result_persist_failed'`? 使用独立字段 `result_persistence_reason` 和 additive API `resultError`；写 `job_state_events`；`persistErrors+=1`。内存 live 结果仍可经 `/results` 读取（`persisted=false, resultSource='memory'`），但重启后该 runId 为 `done/resultAvailable=false/resultPersistence=failed`，`/results` 返回 409 `result_unavailable`。绝不因写盘失败把计算完成改说成 `failed`。
- **单结果超限**：不写/不裁剪 artifact；`resultPersistence='skipped'`, `resultPersistenceReason='single_result_too_large'`, `resultAvailable=0`, 终态 status 保持 done/cancelled；内存结果当前进程可用；API/UI 明确“超出持久化上限”。
- **DB 事务失败**（提交终态时磁盘/锁/SQLite 错误）：回滚事务；artifact 已落盘但无引用 → 登记/隔离为孤儿（不可被 `/results` 认领），内存 Job 标记 `persisted=false/resultPersistence='failed'`（或 `persistDegraded`）并保留内存结果；写日志/`persistErrors+=1`；不伪造已保存。此后该 runId 的 DB 行若仍是 `running`，重启恢复会标 `interrupted`（没有完成证据）；若进程继续运行，应用层不得再用同一 runId 写入新终态，标记 `persistenceFailed` 并只在内存可见。
- **创建任务时 DB 写失败**：启用持久化时 fail-closed 返回 `503 persistence_write_failed`（不创建无持久化记录的任务），避免“看起来成功但重启必丢”；`BACKTEST_PERSISTENCE=0` 时才是显式内存模式。
- **队列/状态事件事务**：`POST /api/runs` 事务插入 `jobs(queued)` + `job_state_events(NULL→queued, actor='http')`；worker 开始 `QUEUED→RUNNING` 事务；取消 `queued→cancelled` 事务；运行中取消仅设内存 cancel_event，最终由 worker 事务提交 cancelled/done + event；禁止 HTTP 线程直接写 running 的终态。上述所有持久化状态变化均遵循 §5.4 一致性边界。

### 5.3 Job 元数据保留期清理（第五阶段修订 A）

`job_state_events` 是 append-only 审计日志，但若只有“拒绝一切 DELETE”的触发器，会与 `MAX_JOB_ROWS=500` / `MAX_METADATA_AGE_DAYS=90` 的 job 元数据清理冲突（第四阶段 DDL 实测：删除带事件的过期 job 被 `job_state_events is append-only` 拒绝）。第五阶段选择**受控 retention 事务 + 与 job 同生命周期**方案（不关闭外键、不绕过触发器、不留下孤立事件或不可解释 job）：

1. **保留期与可解释性**：`job_state_events` 与所属 `jobs` 元数据保留同一保留期（90 天/500 行）；保留期内每次 status 迁移事件完整可查；超过保留期时事件与 job 元数据**同一事务**一起清理，不产生“有事件无 job”或“有 job 无事件”的割裂历史。清理后保留总数上限（500 行）和磁盘有界。
2. **资格筛选**（在 `db_write_lock` + `BEGIN IMMEDIATE` 内）：仅选 `status ∈ {done,failed,cancelled,interrupted}` 且 `finished_at_ms < cutoff`（或超过 500 行时按最旧 `finished_at_ms` 超出的部分）且 `result_persistence <> 'saved'` 且无 `result_tombstones` 行的 jobs；`queued/running` 永不选；仍为 `saved` 的结果必须先走 §8 tombstone 驱逐成为 `evicted` 后才可进入元数据清理。
3. **同一事务步骤**：
   - 为每个选中 runId 插入 `retention_batch(batch_id, run_id, reason='age'|'row_limit', created_at_ms=now)`（`batch_id` 本次清理唯一）；
   - 显式 `DELETE FROM job_state_events WHERE run_id IN (SELECT run_id FROM retention_batch WHERE batch_id=:batch_id)`：触发器校验存在对应 grant 且关联 job 为终态，才允许删除；直接删除仍被拒绝；
   - `DELETE FROM jobs WHERE run_id IN (...)`：`job_dataset_hours`/`job_results` 由既有 FK CASCADE 清理，`retention_batch` 亦随 FK CASCADE 清除；因事件已先删除，外键 `ON DELETE RESTRICT` 不阻止；若存在 `result_tombstones` 行（理论上已被资格筛选排除）会被 FK RESTRICT 阻止并整事务回滚；
   - 清理旧 `runner_instances`：仅删除已无任何 job 引用、`stopped_at_ms IS NOT NULL`、`stopped_at_ms < cutoff_ms` 且 (`clean_shutdown=1` 或 `abandoned_detected_at_ms IS NOT NULL`) 的实例；活跃/仍在运行的实例与仍被未到期 job 引用的实例保留；
   - `COMMIT`。
4. **崩溃与幂等**：若进程在 `COMMIT` 前退出（含子进程 `os._exit` 模拟），SQLite 事务回滚（grant、事件删除、job 删除、实例删除全部恢复）；重启后按同一条件重跑即可，已清理的记录不会重复返回（幂等）。若 `COMMIT` 后崩溃，清理已完整生效，重跑返回空集。
5. **不再使用的替代方案**：不采用“延长事件独立保留期但删 job”的方案（会产生孤儿事件且需独立配额）；不采用“永不删除 job”的方案（违反 500 行/总容量上限）；不以 `foreign_keys=OFF` 或删除触发器绕过冲突。DDL 测试证据：`evidence/job-state-events-retention-repro-and-test.log`（旧 DDL 冲突复现 + 新 DDL 正常清理/未到期保护/`saved` 保护/非终态 grant 拒绝/旧实例一致性/`os._exit` 崩溃回滚+幂等重跑）。

### 5.4 DB commit 与内存发布一致性边界（第五阶段修订 B）

`list_and_snapshot` 需要同时在 live 内存投影与 SQLite 查询之间去重（SQL 排除 `live_ids`）。第四阶段设计为“worker DB commit → 释放 `db_write_lock` → 再取 `JobManager._lock` 发布内存终态”，存在竞态：DB 已是新终态但内存仍为旧 `running`，`list_and_snapshot` 取到旧 live running 并把 runId 作为 `live_id` 从 DB 排除，响应显示旧状态且新 DB 终态被排除。第五阶段统一边界：

- **全局锁顺序**：`store.lock`（仅启动）→ `db_write_lock` → SQLite `BEGIN IMMEDIATE ... COMMIT` → `JobManager._lock`（短暂，仅内存发布/复制）；**任何路径禁止 `JobManager._lock → db_write_lock` 逆序**；`JobManager._lock` 临界区不执行 SQL 事务、不等待 SQLite 锁、不做文件 fsync。
- **写路径统一协议**（创建、`queued→running`、取消、`done/failed/cancelled` 终态、启动恢复 `interrupted`）：
  1. artifact 序列化/写盘/fsync/`os.replace`/SHA 校验在锁外完成（仅终态需要）；
  2. 获取 `db_write_lock`（不持 `JobManager._lock`）；
  3. `BEGIN IMMEDIATE`，执行 jobs/事件/结果表修改，`COMMIT`（或回滚）；
  4. **仍持 `db_write_lock`** 时短暂获取 `JobManager._lock` 发布内存状态（新增/更新 live 记录），释放 `JobManager._lock`；
  5. 释放 `db_write_lock`。
  - 创建时在进入 DB 事务前预分配/构造内存记录（若需复制字符串/容器容量），使步骤 4 的内存发布为不可失败的预构造状态替换/字段赋值；步骤 4 不得在临界区内做可能失败的分配；若步骤 3 失败则回滚且不发布内存；正常路径不存在“DB 已提交但内存发布失败”。
  - `cancel` queued：同一 DB 事务 `queued→cancelled` + 事件，随后同边界更新内存为 cancelled/移出活跃队列，再释放 `db_write_lock`；`cancel` running：HTTP 只在 `JobManager._lock` 下设置 `cancel_requested` 标志（不改变 status，无 DB 写），最终由 worker 在安全点通过终态边界提交 `cancelled`（若有 partial 结果按 `done/cancelled` 保存流程）或 `done`；不产生 HTTP 线程与 worker 的双重状态写入。
  - `queued→running`：worker 在开始执行前的同一个边界提交 DB 状态+事件并发布内存 running。
  - 启动恢复 `interrupted` 在 HTTP 监听前单线程完成，无并发 list；仍按相同顺序更新 DB+内存。
- **读路径统一协议** `list_and_snapshot`：
  1. 获取 `db_write_lock`（若写者正处于步骤 3–4 之间则等待，直到 DB 与内存都发布完成）；
  2. 获取 `JobManager._lock` 复制 live 任务最小投影与 `live_ids`，立即释放 `JobManager._lock`；
  3. 仍持 `db_write_lock` 用只读连接执行 DB 查询（排除 `live_ids`）并完成合并/分页；
  4. 释放 `db_write_lock`。
  - 因为所有写状态迁移都在 `db_write_lock` 内完成“commit + memory publish”，读路径不可能看到 DB 新状态+内存旧状态；它看到的要么是写者进入临界区前的完整旧快照（live 旧 + DB 旧），要么是写者离开临界区后的完整新快照（live 新 + DB 新）。`live_ids` 与 live 投影在同一稳定边界内复制，SQL 排除的 live 项与响应中的 live 项严格对应，不会出现“status 旧、DB 项又被排除”。
  - `GET /api/runs/{id}`、`/results` 等只读接口无需合并 `live_ids` 的，可在 WAL 下用独立只读连接，不获取 `db_write_lock`；若需与列表一致的最新状态，可重查或遵循同一快照边界（不得反向获取锁）。
- **测试证据**：`tests/list_snapshot_consistency_test.py` + `evidence/list-snapshot-consistency.log`：人工屏障暂停在 DB commit 后、内存 publish 前，同时发起 list，证明固定协议下读者阻塞至发布完成后只看到完整新快照；创建/终态两条路径均覆盖；旧阶段协议在该屏障下被检测为“list 旧 running / DB done 被 live_id 排除”的不一致；3 轮多线程 create/transition/list 重复无死锁、无重复项、无漏项、无非单调状态；逆序 `JobManager._lock → db_write_lock` 被检测。

## 6. 连接策略、PRAGMA 时机与锁顺序

### 6.1 连接策略

| 角色 | 连接 | 使用方式 | 事务边界 |
| --- | --- | --- | --- |
| 启动恢复 / migration | `bootstrap_conn`（单线程，HTTP 前） | 获取 `store.lock`、建库/迁移、恢复 interrupted/tombstones、核对 artifact、清理 | 每阶段 `BEGIN IMMEDIATE ... COMMIT`；失败回滚并拒绝启动 |
| HTTP 写入口（创建/取消/终态前置） | **共享 writer 连接** `writer_conn`（`sqlite3.connect(path, isolation_level=None, check_same_thread=False, timeout=5)`），所有访问都由 `db_write_lock` 保护 | `with db_write_lock: BEGIN IMMEDIATE; ...; COMMIT/ROLLBACK`；**同一次持有 `db_write_lock` 期间**完成 DB 事务提交 + 短暂 `JobManager._lock` 内存发布，再释放 `db_write_lock`；不持 `JobManager._lock` 做 SQL/等待；计算/artifact fsync 在锁外 | 每个 HTTP 请求一个短写事务；不嵌套；见 §5.4 一致性边界 |
| Worker（回测线程） | 通过同一个 `Store.write_tx()`（writer_conn + `db_write_lock`）写进度/终态；只读元数据用独立 `worker_read_conn`（或短连接） | 计算/`run_grid`/artifact 序列化/写盘均在 `db_write_lock` 外；终态事务在 `db_write_lock` 内完成提交 + 内存发布；进度仅内存更新时只拿 `JobManager._lock`，如需持久化进度先拿 `db_write_lock` 再拿 `JobManager._lock` | 终态一个事务包含 jobs update + job_results + job_state_events；同边界发布 |
| HTTP 读请求（GET state/results） | 每请求/线程局部 `read_conn`：`sqlite3.connect(f"file:{path}?mode=ro", uri=True, isolation_level=None)`；WAL 下读不阻塞写 | `BEGIN`（deferred 读快照）→ 查询 → `COMMIT`/close；不持 `db_write_lock`；不改 DB | 一个只读快照；不跨文件 I/O 持长事务 |
| HTTP 列表读（GET /api/runs / list_and_snapshot） | 短只读连接/共享读连接（在 `db_write_lock` 保护下查询） | **获取 `db_write_lock` → 短暂 `JobManager._lock` 复制 live/live_ids 并释放 → DB 查询（排除 live_ids）→ 释放 `db_write_lock`**；不持 `JobManager._lock` 查询 DB | 一次列表请求一个稳定的 live+DB 合并快照；见 §5.4/§7 |
| Maintenance（清理/tombstone/retention/统计/心跳） | 通过 `Store.write_tx()` 写元数据（`db_write_lock`）；读列表用 `read_conn`；文件操作在写锁外 | 单线程定时器（如 300s）或启动后触发；`retention_batch` 受控清理事务见 §5.3；不与 worker 并发破坏同一 artifact | 每个阶段独立短事务（见 §8 两阶段与 §5.3） |

- 所有连接设 `PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000; PRAGMA synchronous=FULL;`；`journal_mode=WAL` 持久化于 DB（启动时确保），不在每个连接反复切换。
- SQLite 连接不跨线程共享（除 writer_conn 由 `db_write_lock` 串行化）；读连接禁止写；`writer_conn` 单例避免多写连接互相 `SQLITE_BUSY`。
- **锁顺序（全局唯一，禁止逆序；第五阶段修订 B）**：
  `store.lock`（仅启动获取，进程生命周期） → `db_write_lock`（进程内写/列表边界串行） → SQLite `BEGIN IMMEDIATE ... COMMIT` → 短暂 `JobManager._lock`（仅在提交后、仍持 `db_write_lock` 时发布/复制内存状态）→ 释放 `JobManager._lock` → 释放 `db_write_lock`。
  - **写路径**（创建/queued→running/取消/终态/恢复）：`db_write_lock` 覆盖 DB 事务**以及**其后的内存发布；不得在 commit 后提前释放 `db_write_lock` 再拿 `JobManager._lock`（第四阶段竞态根因）。`JobManager._lock` 临界区只做预构造状态替换/字段复制，不含 DB 事务、SQLite 等待、文件 fsync/rename（artifact I/O 全部在 `db_write_lock` 外完成）。
  - **`list_and_snapshot()`**：顺序同样为 `db_write_lock` → `JobManager._lock`（短暂复制 live 投影与 `live_ids` 后立即释放）→ 仍持 `db_write_lock` 查 DB 并合并 → 释放 `db_write_lock`。因此对任何并发写者，读者要么在写者进入边界前读到完整旧快照，要么等写者完成“commit+发布”后读到完整新快照。
  - **严禁**在持有 `JobManager._lock` 时获取 `db_write_lock` 或执行任何 DB 操作/SQLite 等待/fsync；所有代码路径遵循同一顺序（并发测试 `evidence/list-snapshot-consistency.log` 含逆序检测）。
  - 文件操作锁：`maintenance_lock` 仅保护维护清理自身串行；artifact 写入用 runId 唯一临时文件 + `os.replace`，不与维护争用同一 runId（清理仅针对终态已存在 artifact）；若需同时持锁，顺序 `db_write_lock` → `maintenance_lock`，禁止反向。HTTP `/results` 读取不持写锁；打开失败时重查 DB 状态（可能已被 evict）并返回 409，不阻塞写。

### 6.2 PRAGMA 设置时机（尤其 auto_vacuum）

- **新数据库**（首次创建，无任何表/页）：
  1. `conn = sqlite3.connect(db_path, isolation_level=None)`；执行 `PRAGMA page_size=4096;` 与 `PRAGMA auto_vacuum=INCREMENTAL;` **在创建任何 schema 之前**（SQLite 文档：auto_vacuum 只有在数据库还没有表/页/空库或执行 VACUUM 时才生效）；
  2. 建表/索引/触发器（`D4-schema-draft.sql`）；
  3. 验证 `PRAGMA auto_vacuum` 返回 `2`（不满足则拒绝继续并报错）；
  4. 执行 `PRAGMA journal_mode=WAL;`（返回 `wal` 校验）；插入 `schema_migrations(version=1,...)`。
  5. 每个连接打开后设置 `PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL; PRAGMA busy_timeout=5000;`。
- **已有数据库**：
  - 若 `PRAGMA auto_vacuum` 已是 2，直接使用；若为 0/1：
    - 仅在**独占启动**（已持 `store.lock`、无其他连接/线程、无活跃事务）执行 `PRAGMA wal_checkpoint(TRUNCATE);`（若为 WAL）→ `PRAGMA journal_mode=DELETE;` → `PRAGMA auto_vacuum=INCREMENTAL;` → `VACUUM;` → 验证 `PRAGMA auto_vacuum=2` → `PRAGMA journal_mode=WAL;`。这是 schema 迁移/维护步骤，不在应用运行期任意连接上执行；VACUUM 可能耗时，启动日志记录。
    - 不得假设在一次普通 `PRAGMA auto_vacuum=INCREMENTAL` 后立即生效；迁移测试必须覆盖新库返回 2 与已有库切换/验证。
- `foreign_keys`/`synchronous`/`busy_timeout` 是连接级，不是持久化设置：每个新连接（含 read_conn）都要设置。`journal_mode=WAL`、`auto_vacuum` 是数据库文件属性，启动校验一次并断言。

## 7. 列表分页：live 内存 + SQLite 合并（limit/cursor 正确性）

- 排序键统一 `(created_at_ms DESC, run_id DESC)`；游标 opaque base64url JSON `{v:1, createdAtMs, runId, filterHash}`，`filterHash` 为规范化 `{timeframe,status,scope}` 的 SHA256 前 16 字节，防止换过滤条件复用旧游标造成漏项；非法/版本不支持/指纹不匹配 → `400 invalid_cursor`。
- 合并算法（纠正上一版“先 DB limit+1 再与 live 去重可能不足”）：
  1. 在 `db_write_lock` 内捕获一致快照（第五阶段修订 B）：先短暂获取 `JobManager._lock` 复制 live 任务最小投影（≤ `MAX_RETAINED_RUNS=32`）得到 `live_ids`，立即释放 `JobManager._lock`；**仍在 `db_write_lock` 内**用只读连接执行数据库查询。写路径在 `db_write_lock` 内完成 DB commit + 内存发布，因此本步骤取得的是稳定边界后的统一状态（要么完整旧快照，要么完整新快照），不会出现 live 旧 `running` 与 DB 新 `done` 被 `live_ids` 排除的组合。
  2. `scope=live`：仅对 live 列表应用过滤/游标/排序，取 `limit+1`；不查 DB。
  3. `scope=persisted`：SQL 过滤 + 游标 + `ORDER BY created_at_ms DESC, run_id DESC LIMIT limit+1`；不合并 live。
  4. `scope=all`（默认）：
     - live 列表先按 `timeframe/status` 过滤、按游标条件 `(created_at_ms, run_id)` 严格小于游标键筛选并排序，保留前 `limit+1` 条（先投影为与 DB item 同结构，标记 `live=true, readOnly=false`）。
     - 数据库查询显式排除 `live_ids`：`WHERE filters AND run_id NOT IN (:live_0, ...) AND cursor_predicate ORDER BY created_at_ms DESC, run_id DESC LIMIT limit+1`（live_ids 最多 32，参数安全绑定；`live_ids=[]` 时用 `AND 1=1`）。SQL 过滤条件/索引覆盖 `(timeframe,status,created_at_ms DESC,run_id DESC)`。
     - 两个结果集**键空间互斥**（SQL 已排除全部 live_ids）；各自截断到 `limit+1` 后按统一比较器做二路归并，收集至多 `limit+1` 条；若出现同 runId 重复（断言级错误，正常不应发生），按 live 优先并继续从 DB 流补足。
     - `hasMore = merged.len > limit`；`items = merged[0..min(limit,len)]`；若 `hasMore`，`nextCursor` 编码 `items[-1]` 的 `(created_at_ms,run_id,filterHash)`；否则 `null`。
  5. 为什么不会漏结果：任何有序流中排名超过 `limit+1` 的元素不可能进入并集 top-(limit+1)；live_ids 已从 DB 流排除，不会因“先取 DB limit+1 再发现与 live 重复”导致有效 DB 项不足；live 与 DB 都在同一 `db_write_lock` 快照下读取，不会出现 live 被淘汰/新建竞态造成重复或漏项。若 `scope=all` 期间新增任务在快照后才提交：下一次分页会看到；同一请求内以该快照为准（HTTP 列表响应附 `snapshotTime`? 可选 additive）。
- 响应仅返回摘要（不含 rows）；`/results` 仍按 page/pageSize 单独读取。完整 API schema 见 `D4-API-schema.md`。

## 8. 结果清理：tombstone/quarantine 两阶段流程与崩溃恢复（第五阶段修订 C）

- **原则**：配额清理/手工清理只针对终态（done/cancelled）且 `resultPersistence='saved'` 的最旧结果；清理只改结果持久化状态，不改 `status`；文件先隔离后提交 DB，最后删除，避免“DB 已驱逐但文件仍在”或“文件已删但 DB 仍 saved”导致误判 corrupt。
- **阶段集合（实际写入，仅两个）**：`result_tombstones.phase ∈ {'prepared','committed'}`（DDL CHECK 同）。`prepared` 从 T1 登记起持续到 T2 提交前，**同时覆盖**“文件仍在 `results/`”与“已 `os.replace` 到 `quarantine/`”两个文件位置（DB 不需要在 rename 后写中间状态；恢复时按两处文件是否存在幂等判断）。`committed` 表示 T2 已完成（jobs 已 evicted、job_results 已删）；若随后删除隔离文件/删除 tombstone 失败，保留 committed tombstone 供下轮/启动收尾。第四阶段 DDL/文档中的 `quarantined` 从未被任何流程写入，已从 DDL、流程、恢复矩阵、API/测试计划中删除；不再存在“文档声称使用、实际永不写入”的状态。
- **流程**（维护线程每次一个/小批，伪代码）：
  1. **选 victim**：按 `(finished_at_ms ASC, run_id)` 选超过数量/字节/年龄配额的 saved 终态任务；不选正在读取/活跃 runId。
  2. **登记 tombstone（事务 T1，phase=`prepared`）**：`BEGIN IMMEDIATE` 重查 job 仍为 saved；`INSERT INTO result_tombstones(run_id, artifact_relpath='results/<runId>.json.gz', quarantine_relpath='quarantine/<runId>.<ts>.<nonce>.json.gz', artifact_sha256, reason, phase='prepared', created_at_ms, updated_at_ms)`；`COMMIT`（`job_results` 行与 jobs 仍是 saved/available=1，尚未改变可见性）。
  3. **文件隔离（写锁外）**：校验 canonical 路径位于 `results/`、`quarantine/`；`os.replace(results_file, quarantine_file)`（同卷原子）；若源文件不存在且 quarantine 文件也不存在 → 记录 `artifact_missing_during_cleanup` 并继续（视为可驱逐）；若 rename 因权限/IO 失败 → 保持 tombstone phase=`prepared` 供下轮重试，不提交 DB 状态变更，`persistErrors+=1`；成功/已隔离（文件已在 quarantine/）后进入 T2，**不写额外中间 phase**。
  4. **提交驱逐（事务 T2）**：`BEGIN IMMEDIATE`：
     - `UPDATE jobs SET result_persistence='evicted', result_available=0, result_persistence_reason=?, result_updated_at_ms=? WHERE run_id=? AND status IN ('done','cancelled')`（**不改 status**；条件双保险）；
     - `DELETE FROM job_results WHERE run_id=?`；
     - `UPDATE result_tombstones SET phase='committed', updated_at_ms=? WHERE run_id=?`；
     - （不插入 job_state_events，因为 status 未变化；清理事实由 tombstone + jobs 列记录）；
     - `COMMIT`。
  5. **删除隔离文件（写锁外）**：删除 `quarantine` 文件（失败则保留 committed tombstone 供下轮/启动清理）；`DELETE FROM result_tombstones WHERE run_id=?` 事务 T3（仅在隔离文件已不存在后）；若删除失败/文件删不掉，保留 committed tombstone，下轮重试。
- **崩溃恢复（启动时、HTTP 前、顺序）**：
  1. `prepared` tombstone：若 `results/` 存在 → 校验 canonical 后 `os.replace` 到 quarantine；若 quarantine 已存在视为已移动（若两处都不存在记为 artifact_missing_during_cleanup 继续）；然后执行 T2 提交驱逐；随后文件清理/T3；若 rename 失败保持 prepared 并记录，不宣称 evicted（job 仍 saved 且文件在，安全）。rename 后崩溃同样落在 `prepared`，重启按 quarantine 已存在继续 T2，幂等。
  2. `committed`：删除 quarantine 文件（存在则删除/缺失可接受），删除 tombstone；失败保留待下轮。
  3. **无 tombstone 的 saved 记录核对**：检查 `job_results.relative_path` 合法、文件存在、大小/SHA256、gzip/解压、envelope SHA/runId 一致。失败：
     - 文件存在但损坏：移入 `quarantine/corrupt-...`（或保留并记录），事务 `UPDATE jobs SET result_persistence='corrupt', result_available=0, result_persistence_reason='artifact_corrupt', result_updated_at_ms=?` + `DELETE FROM job_results`；**status 保持不变（done 仍是 done）**；`persistLoadErrors+=1`。
     - 文件缺失且无 tombstone：`result_persistence='corrupt', reason='artifact_missing'`，同上；不把 status 改为 failed。
  4. **孤儿/未知文件**：`results/` 中不被任何 `job_results` 或 tombstone 引用的 `*.json.gz`（可能是终态事务失败或旧崩溃）：启动对账移入 `orphans/<name>.<ts>`，记录 `persistLoadErrors`，绝不自动认领为 done/cancelled；`results/*.tmp-*` 仅限本模块命名模式移入 `orphans/` 或安全删除（记录日志），不触碰未知文件。
  5. 清理阶段完成后才启动 HTTP；故障只影响对应任务结果状态，不影响其他历史任务。
- **读取时发现损坏**：`/api/runs/{id}/results` 校验失败同样按上款标记 `corrupt`（事务短写），返回 409 `{error.code:'result_corrupt', runId, status, resultPersistence:'corrupt'}`；不返回半截/伪造 rows；UI 显示“计算完成但结果损坏/不可读”。
- **测试证据**：DDL 仅允许 `prepared`/`committed`，`quarantined`/非法 phase 被 CHECK 拒绝（`evidence/job-state-events-retention-repro-and-test.log`；`prepared` 阶段文件在 results 或已到 quarantine 两种崩溃恢复点由 `D4-state-machine-and-crash-recovery.md` 与 `D4-test-plan-and-open-decisions.md` 覆盖）。

## 9. request / effectiveConfig / identity 字段 allowlist

- 所有持久化 JSON（`jobs.request_json`、`effective_config_json`、`summary_json`）由**显式 allowlist 构造器**生成，**绝不直接 `json.dumps(raw_body)` 或保存整个进程环境**；未知字段静默丢弃并记 `requestDroppedUnknownKeys`（仅计数/键名类别，不保存值）。
- **request allowlist（v1）**：`name`、`strategy`、`baseStrategy`、`executionMode`、`windowRange{fromHour,toHour}`、`tracks`（限定子集 `A/B/C/D/E` 字符串数组）、`fillModel{latencyMs,queueAheadFraction,feeRate,feeRateSource}`、`sweep{param,values:number[]}`、`sweepY{param,values:number[]}`、`splitRatio`、`contentPriceToleranceTicks`、`minSampleFills`、`stakeUsdc`。仅接受 JSON 基本类型/数值范围/长度上限（如 name ≤200、数组 ≤64 值），不在白名单的键（如 `env`、`headers`、`token`、`dataDir`、`archiveRoot`、任意未知字段）一律丢弃。
- **effectiveConfig allowlist（v1）**：从引擎生效配置/结果中仅取 `strategy`、`requestedStrategy`、`baseStrategy`、`executionMode`、`timeframe`、`windowRange`、`tracks`、`fillModel{feeRate,feeRateSource,feeRateArchive,feeRateRequested,latencyMs,queueAheadFraction}`、`splitRatio`、`contentPriceToleranceTicks`、`minSampleFills`、`stakeUsdc`、`sweep`、`sweepY`、`grid`、`feeRate`、`feeRateSource`、`feeRateArchive`、`feeRateRequested`（若引擎返回）。**排除**：环境变量、命令行参数、请求头、Cookie/Token/密钥、绝对文件系统路径、`dataDir`、`/health` 的原始对象、Python 环境映射等。
- **identity allowlist（v1）**：`runnerVersion`、`gitCommit`、`sourceSha256`、`loadedGitCommit`、`loadedSourceSha256`、`sourceHashVersion`、`sourceHashFiles`（固定 7 个文件名）、`strategyManifestSha256`、`pythonVersion`、`pythonExecutable`（如需隐私可仅存版本；路径不含凭据）。不存 `os.environ`、代理环境、私钥/API key。
- **dataset 证据**：只存 `timeframe`、`fingerprintSha256` 与小时项 `{hour,isLookahead,manifestSha256,files:[{name,size,sha256}]}`；文件 `name` 使用相对基名（如 `A_ref.bin.gz`），不存 archive 绝对路径或本机用户名路径。
- **序列化**：`json.dumps(obj, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)`；无法 JSON 序列化/NaN → 持久化失败按 §5 处理，不写非法 JSON；长度超限（request/effective/summary 各 64 KiB 文本上限）→ 持久化 `failed/skipped` 原因 `metadata_too_large` 并显式显示；不得静默截断字段。

## 10. 配额、清理与容量（初始配置，不是永久常量）

以下为**初始默认配置**（`PersistenceConfig` dataclass 字段，可经配置/环境变量覆盖；其数值需在获批实施后用实测结果校准并更新 ADR/测试，**不是不可变业务规则**）：

| 配置项 | 初始默认 | 说明 |
| --- | --- | --- |
| `MAX_PERSISTED_RESULTS` | 32 份 | 保留 recent saved 结果 artifact（按 `finished_at_ms` 淘汰最旧） |
| `MAX_RESULT_BYTES_TOTAL` | 50 MiB（压缩后） | `results/` 总字节上限（quarantine/orphans 不计入运行配额，但有独立维护上限，如 100 MiB/7 天） |
| `MAX_SINGLE_RESULT_BYTES` | 16 MiB（压缩后） | 超出不写 artifact，`resultPersistence='skipped', reason='single_result_too_large'`；解压上限 128 MiB 防 zip bomb（解压前校验 gzip 流式计数） |
| `MAX_JOB_ROWS` | 500 行 | 元数据保留上限；仅删除终态行，最旧优先（活跃/queued/running 永不删） |
| `MAX_METADATA_AGE_DAYS` | 90 天 | 终态 `finished_at_ms` 超期清理；清理前先按其 tombstone 驱逐仍 saved 的 artifact |
| `DB_SOFT_LIMIT_BYTES` | 20 MiB | 触发清理/`wal_checkpoint(TRUNCATE)`/`PRAGMA incremental_vacuum` 的软上限（不是硬限制，不静默丢活跃记录） |
| `QUARANTINE_MAX_BYTES` | 100 MiB | 隔离区上限；超限删除最旧 quarantine（tombstone 已 committed 的优先），不影响活跃/已保存结果 |
| `RESULT_CACHE_MAX_ENTRIES/BYTES` | 2 份 / 32 MiB | `/results` 解压 LRU 上限；失败/损坏立即逐出 |

- 清理触发：启动恢复完成、每次终态提交后、后台 maintenance 周期（例如 300s）、或配额逼近阈值；清理不阻塞计算/HTTP（短写事务 + 文件操作写锁外）。
- 清理顺序：先对仍 `saved` 的过期/超配额结果走 §8 tombstone 驱逐（saved → evicted）→ 按 §5.3 受控 retention 事务清理过期终态 job 元数据（先 grant、显式删 events、删 jobs、清理无引用旧 runner_instances；未到期/非终态/`saved` job 不选）→ 结果数量/总字节超限按最旧 finished_at 驱逐 → `PRAGMA wal_checkpoint(TRUNCATE)` → 若 DB > 软上限执行 `PRAGMA incremental_vacuum`（auto_vacuum=INCREMENTAL 才有效）→ 记录 `persistEvictions`/`persistErrors`。清理永不触碰未知文件、不删非终态、不修改 status；不关闭 `foreign_keys`、不绕过 append-only 触发器。
- 保留策略一致性（第五阶段修订 A）：`job_state_events` 与 job 元数据同保留期（90 天/500 行）；保留期内事件完整解释状态迁移；到期清理在同一事务内先删事件再删 job（`retention_batch` grant 控制），不存在“删 job 触发 append-only 失败”，也不存在孤立事件；`runner_instances` 仅清理已无 job 引用且超期的旧实例，仍被未到期 job 引用或活跃的实例保留。`retention_batch` 受控清理事务的 `os._exit` 崩溃回滚与幂等重跑测试见 `evidence/job-state-events-retention-repro-and-test.log`。
- 容量估算（设计估算，非实测基准）：单结果未压缩约 0.5–20 MiB → gzip 约 0.1–4 MiB；32 份 / 50 MiB 上限有界；DB 500 行 metadata + 每小时 ~0.4–1 KiB 证据通常 <5 MiB；启动恢复读 ≤50 MiB 文件校验估计 <1s；解压读取首次几十至数百 ms（本地 SSD，实测校准）。这些估算在执行阶段应测量并更新配置，不能当作永久承诺。

## 11. 版本、数据集与可重复验证

- 每次 run 在创建/派发时快照：Runner 版本、磁盘/已加载 Git 与源码指纹（7 文件）、strategy-manifest SHA256、Python 版本、请求与生效参数、逐小时 manifest/文件 SHA256、dataset 指纹、结果双 SHA256、schemaVersion；运行期间源码热更新不会混入已记录身份。
- 读取时返回 `identityMatchesCurrent`（对比当前源码指纹；当前不可用/stale → null + reason，不冒充匹配）；结果损坏/被驱逐/身份不一致分别有独立字段和 UI 提示；历史结果不可变，不自动重算/覆盖；重跑验证只能在新 runId 进行并对比差异。
- 旧 ADR-042 的数据读取/口径不变：只用已封口归档、缺失/损坏小时仍 HTTP 400 / dataIntegrity；结果对象原样保存到 envelope，不放宽任何数据完整性规则。

## 12. 前端与既有任务兼容性摘要

- 保留 6 条既有路由/方法/必填字段/状态码；`GET /api/runs/{id}` additive `interrupted` 状态及 `persisted/readOnly/resumable/resultAvailable/resultPersistence/resultPersistenceReason/cancelledPartial/identity*`；`/results` 对 live 内存结果优先保持旧行为，持久化只读读取仅 `saved` 且校验通过，否则 409 明确 code；`POST /api/runs` 正常路径不变；`cancel` 对 live 不变、持久化终态返回 409 `job_terminal_read_only`。
- 新 `GET /api/runs` 仅 GET 列表（游标分页）；旧 Runner 无该路由 → 新前端隐藏历史区回退当前行为；旧前端不认识 `interrupted` 仅按未知字符串显示但仍可运行；新前端（获批后）扩展 `BacktestRunStatus.status`、历史只读区、`interrupted`/partial cancelled/损坏/未保存标签与身份警示，不引入 UI 组件库；所有错误保持 `role=alert`/可聚焦，不伪造结果。
- `BacktestView` 现状：jobs 为页面局部 state、刷新丢失；新前端挂载/切周期时调用 `GET /api/runs?timeframe=...` 恢复列表，不覆盖正在编辑的表单；历史记录只读，`interrupted/failed/corrupt/evicted` 不调用或明确 409 展示；不影响当前轮询/取消/提交路径。

## 13. 实施前待决策与第五阶段验证

- 待决策见 `D4-test-plan-and-open-decisions.md` §待决策：是否批准 ADR-062 对本机内存-only 模型的有限修订；方案 C vs B；标准库 `sqlite3` 是否接受；默认开启/灰度策略；配额初始值校准；`GET /api/runs` 游标分页/过滤字段；旧前端的 `interrupted` 展示策略。本阶段不写任何持久化实现代码。
- **第五阶段（2027-01-01）设计闭环验证（合成临时 SQLite/线程模型；不是 D4 实现）**：
  - `tests/job_state_events_retention_test.py` → **3 pass / 0 fail**（`evidence/job-state-events-retention-repro-and-test.log`）：旧 phase4 DDL 删除带 events 的过期 job 被 `append-only` 拒绝（冲突复现）；新 DDL 受控 retention 事务清理 2 个过期 job/6 个 events、保留未到期/queued/`saved` 结果保护、删除无引用旧 runner_instance、非终态 grant 拒绝、`prepared/committed` 之外 phase 被 CHECK 拒绝；子进程 `os._exit(42)` 在 COMMIT 前崩溃后重启回滚完好，重跑清理一次，再次重跑幂等。
  - `tests/list_snapshot_consistency_test.py` → **5 pass / 0 fail**（`evidence/list-snapshot-consistency.log`）：固定终态边界（commit 后/内存 publish 前暂停，读者阻塞至发布完成，之后只看到完整新 `done` 一次）；创建边界（同屏障后仅一个 `queued`，无重复）；旧阶段协议（commit 后释放 `db_write_lock` 再发布）被检测为 list 旧 `running` + DB `done` 被 `live_id` 排除的不一致；3 轮多线程 create/transition/list 每轮 48 job、无死锁/重复/漏项/非单调；逆序锁被检测。
  - 共同限制：仅为设计契约验证，不改变项目任何生产代码/D4 未实现；后续实施时需按 `D4-test-plan-and-open-decisions.md` 补真实 Runner/store 的集成与崩溃注入测试。
