# ADR-062 草案：本机回测 Runner 结果持久化、结果文件状态与 `interrupted` 语义（PROPOSED）

- 状态：**PROPOSED**（草案，仅供评审；未写持久化代码、未修改 ADR-042 原文、未修改任何已接受 ADR）
- 日期：2027-01-01（第五阶段设计闭环修订；对应第五阶段 `D4-persistence-architecture-proposal-revised.md`）
- 编号依据：第四阶段开始时 `.ai/DECISIONS.md` 最后编号为 ADR-060；D8 独立审查问题修复记录为 ADR-061（ACCEPTED，见本阶段代码提交）；本草案占用下一编号 **ADR-062**。若评审决定 D8 记录改用其他编号，本草案编号相应后移，不改变内容。
- 关系：**有意有限修订 ADR-042** 中“内存保留最近 32 个任务（重启丢失属预期）/否决把 runner 任务持久化到磁盘”的默认模型；保留 ADR-042 的其余全部约束（本机回环 Python 标准库、单 worker、现有 6 条路由、只读归档、数据完整性 fail-closed、双轨引擎口径、前端 #backtest 交互）。
- 提案全文：`D4-persistence-architecture-proposal-revised.md`、`D4-schema-draft.sql`、`D4-state-machine-and-crash-recovery.md`、`D4-api-schema.md`、`D4-ADR-042-impact-matrix.md`、`D4-test-plan-and-open-decisions.md`。

## 背景

ADR-042 阶段 B 的 Runner 将任务与结果仅保存在内存，重启全部丢失，页面刷新也丢失任务列表（`BacktestView` jobs 仅局部 state）；随着回测耗时增长与结果价值提升，需要在不引入外部服务的前提下保护**已完成结果**、明确失败/取消/异常退出语义，避免未完成结果被误认为完成，同时不破坏现有回测口径与前端接口。

第三阶段评审发现原 D4 草案存在若干未决设计缺口：`runner_instances` 生命周期不完整；`done` 与 `cancelled` partial artifact 的互斥关系矛盾；终态可能因结果文件损坏被暗改为 failed；jobs 状态与事件未强制同事务；连接/锁/PRAGMA（尤其 `auto_vacuum`）时机未定义；live+DB 分页合并在先取 DB limit+1 后可能漏项；清理缺少 tombstone 崩溃恢复；路径安全未处理 Windows junction/reparse canonical 化；request/effectiveConfig 缺少敏感字段 allowlist；失败状态与 API/UI 映射不完整。本草案与修订版提案逐项补齐。

第五阶段评审进一步发现三个必须闭环的设计问题：**A** `job_state_events` 的 `ON DELETE CASCADE` + 无条件 `BEFORE DELETE` 触发器拒绝所有删除，与 90 天/500 行 job 元数据清理冲突（旧 DDL 实测删除过期 job 被 `job_state_events is append-only` 拒绝）；**B** `list_and_snapshot` 在 worker “DB commit → 释放 `db_write_lock` → 再发布内存终态”窗口可能读到旧 live 状态并把新 DB 终态以 `live_ids` 排除；**C** `result_tombstones` 声明 `quarantined` 阶段但流程永不写入。以下决定 13–15 分别修复 A/B/C。

## 决定

1. **存储方案（方案 C）**：采用 Python 标准库 `sqlite3` 保存元数据/状态（`runs.db`，WAL），结果本体写成独立不可变 gzip JSON 文件 `results/<runId>.json.gz`（同卷 tmp→fsync→`os.replace`→双 SHA256 校验）。全部标准库；默认根 `%LOCALAPPDATA%\polymarket-lab\backtest-runs`，`BACKTEST_RUNS_DIR` 仅测试/隔离覆盖。若评审否决 `sqlite3`，方案 B（纯 JSON/JSONL 文件 + 原子替换 + 重建索引）为备选，语义保持等价。
2. **默认开关与边界**：获批后 CLI Runner 默认启用持久化（`BACKTEST_PERSISTENCE=1`），`=0` 可显式回退纯内存旧行为；`JobManager(store=None)` 默认纯内存避免单测写真实目录；仅本机回环、独占 `store.lock`；不部署 VPS、不改 Zig/archive/recordings/session。
3. **状态机六态**：`queued → running → done|failed|cancelled`；异常退出后的 `queued|running` 仅由启动恢复（HTTP 监听前）转换为 `interrupted`（`interrupted_from_status`、`interrupted_at_ms`、`resumable=0`）；终态不可逆（DB 触发器）；**不实现 checkpoint/断点恢复**，`interrupted` 永不自动重跑或重新入队。
4. **结果状态拆分**：
   - `status=done` 仅表示计算完成（不可因文件问题改为 failed）；
   - `resultAvailable` 仅当持久化结果文件当前可读（`resultPersistence='saved'`）为 true；
   - `resultPersistence ∈ {none, saved, failed, skipped, corrupt, evicted}`；`resultPersistenceReason` 记录原因（磁盘失败/单结果超限/损坏/缺失/配额驱逐等）；
   - `cancelledPartial=1` 的 `cancelled` 可带 partial artifact（保存/失败/超限/损坏/驱逐），无 partial 的 cancelled 永远无结果；
   - 结果文件损坏/缺失/清理只改变结果持久化列，不改变 `status`；
   - 所有终态提交事务同时写入 `job_results`（仅 saved）、`job_state_events`，且所有 status 变更与事件插入强制同一事务；
   - `interrupted` 状态及 `done + resultPersistence=corrupt/evicted` 语义保持不变（第五阶段无 API 字段变更）。
5. **`runner_instances` 生命周期**：启动恢复事务登记当前实例（UUID/PID/时间/版本/`clean_shutdown=0`）、标记旧未关实例 abandoned；维护更新 `last_seen_at_ms`；优雅退出写 `clean_shutdown=1/stopped_at_ms/exit_reason`（未收敛的 running 保持未干净退出）；FK RESTRICT 保留仍被 jobs 引用的实例；仅当无 job 引用、已停止且超期的旧实例才由受控 retention 事务清理。
6. **连接/锁/PRAGMA（第五阶段修订 B）**：单 writer 连接由 `db_write_lock` 串行所有写事务；HTTP 只读连接每请求/短连接，WAL 快照；worker 计算/artifact I/O 不持 DB 写锁；锁序 `store.lock`（启动）→ `db_write_lock` → SQLite `BEGIN IMMEDIATE ... COMMIT` → 短暂 `JobManager._lock`（仅在仍持 `db_write_lock` 时发布/复制内存）→ 释放 `db_write_lock`；**创建、queued→running、取消、done/failed/cancelled 终态、启动恢复统一在同一个 `db_write_lock` 边界内完成 DB commit + 内存发布**；`list_and_snapshot` 在同一 `db_write_lock` 内短暂复制 live/live_ids 后查询 DB；严禁 `JobManager._lock → db_write_lock` 逆序；`JobManager._lock` 内不做 SQL/等待/文件 fsync。新库建表前设置 `auto_vacuum=INCREMENTAL` 并验证=2，再设置 WAL；已有库切换需独占启动 `auto_vacuum + VACUUM`（必要时先退出 WAL/checkpoint）；连接级 `foreign_keys/synchronous/busy_timeout` 每连接设置。
7. **分页合并**：新增 `GET /api/runs`（keyset 游标 `(created_at_ms DESC, run_id DESC)` + filterHash）。`scope=all` 在写锁一致边界快照下取 live 投影（≤32）；SQL 显式 `run_id NOT IN (live_ids)` 排除重复并取 `limit+1`，live 过滤/游标后取 `limit+1`；两个互斥有序流做 top-(limit+1) 归并，避免去重后不足导致漏项；`hasMore`/`nextCursor` 由并集结果决定。
8. **安全清理 tombstone/quarantine（第五阶段修订 C）**：`result_tombstones` 仅保留实际写入的 **`prepared` → `committed`** 两状态（删除从未写入的 `quarantined`）；`prepared` 涵盖文件仍在 `results/` 与已 `os.replace` 到同卷 `quarantine/` 两个时点，恢复时按两处文件位置幂等续作；T2 提交 `committed` 后再删除隔离文件与 tombstone。无 tombstone 的损坏/缺失结果标 `corrupt`（status 不变）并隔离；孤儿文件不自动认领。
9. **路径 canonical 安全**：`os.path.realpath` + Windows junction/reparse point 解析并比较 canonical 路径；禁止存储根等于/位于/祖先于 archive、recordings、raw、shadow-sessions、同步目录、源码仓库/`.git`；创建后二次校验 `results/quarantine/orphans` 非链接且位于根内；运行期清理前复查，违规 fail-closed。
10. **字段 allowlist**：request/effectiveConfig/identity 使用显式白名单构造器（字段见提案 §9），未知字段丢弃、不保存请求头/环境变量/凭据/dataDir/绝对归档路径；canonical JSON + 长度上限；不得静默截断。
11. **初始配额（可校准，不是永久常量）**：32 份结果 / 50 MiB 总结果 / 16 MiB 单结果压缩后 / 500 行元数据 / 90 天；`DB_SOFT_LIMIT_BYTES=20 MiB`、quarantine 上限 100 MiB；需实测后校准并更新 ADR/测试。
12. **兼容性**：保留 6 条既有路由的请求/必填字段/正常状态码；`GET /api/runs/{id}`、`/results`、`/health` 仅 additive；新增 `GET /api/runs`；`status` 增 `interrupted`；旧前端不崩溃（未知状态字符串/忽略新字段），新前端（获批后）再实现历史只读区、partial cancelled、损坏/未保存提示与身份警示。`/results` 对 live 内存结果优先保持兼容，持久化只读路径基于 `saved`+校验通过，否则 409 明确 code。
13. **`job_state_events` 保留与受控清理（第五阶段修订 A）**：事件日志与所属 job 元数据保留同一保留期（90 天/500 行），保留期内 append-only 可完整解释状态迁移；新增 `retention_batch(batch_id, run_id, reason, created_at_ms)` 控制表，`job_state_events.run_id` 外键改 `ON DELETE RESTRICT`；`BEFORE DELETE ON job_state_events` 仅允许存在 grant 且关联 job 为终态时删除（UPDATE 永远禁止，直接删除仍拒绝）。受控 retention 事务在单个 `BEGIN IMMEDIATE ... COMMIT` 内：选到期/超限终态且非 `saved`、无 tombstone 的 job → 插 grant → 显式删 events → 删 jobs（及其 FK 子行/ grant）→ 清无 job 引用且已停止超期的旧 runner_instances；COMMIT 前崩溃全回滚、重启幂等重跑。不关闭 `foreign_keys`、不绕过触发器；未到期/queued/running/`saved` 保护记录不删。合成 DDL 测试 3/0 pass（`evidence/job-state-events-retention-repro-and-test.log`）。
14. **`list_and_snapshot` 一致性边界（第五阶段修订 B）**：所有持久化状态迁移统一“`db_write_lock` 内 DB 事务 commit → 仍持 `db_write_lock` 短暂 `JobManager._lock` 发布内存 → 释放 `db_write_lock`”；列表在同一 `db_write_lock` 内复制 live/live_ids 后查询 DB。消除旧顺序（commit 后释放 `db_write_lock` 再发布）导致的旧 live 状态与 DB 新状态被 `live_ids` 排除的竞态；严禁 `JobManager._lock → db_write_lock` 逆序；`JobManager._lock` 临界区只做不可失败的预构造状态替换/复制，不含 DB/SQLite 等待/fsync。合成屏障/多线程测试 5/0 pass（`evidence/list-snapshot-consistency.log`）。
15. **Tombstone 状态集合闭环（第五阶段修订 C）**：DDL CHECK、提案、状态机/崩溃恢复矩阵、API schema（无字段变化）、测试计划统一为 `result_tombstones.phase ∈ {prepared, committed}`；不再声明/写入 `quarantined`；`prepared` 覆盖 rename 前后，启动恢复按两处文件位置幂等续作。DDL 测试拒绝 `quarantined`。

## 理由

- 将强状态机/索引/事务交给标准库 SQLite，将大结果文件独立原子落盘，避免 BLOB 导致 DB/WAL 膨胀与写放大，同时保留崩溃一致性与分页能力。
- 明确区分“计算终态”与“结果持久化状态”，避免把结果文件损坏/驱逐误报为计算失败或伪造完成，符合项目“诚实数据、不伪造状态”的核心原则。
- 显式 `interrupted`（不可恢复）比把旧 running 留在 UI 或自动重跑更安全，不需要引入未设计的 checkpoint 复杂度。
- 全部变更限于本机标准库；不触碰生产服务、归档、VPS 与交易安全边界。

## 备选方案与否决理由

- **方案 A（结果也存 SQLite BLOB）**：DB/WAL 膨胀、VACUUM 昂贵、清理写放大；否决。
- **方案 B（纯 JSON/JSONL + 文件锁）**：无外部依赖但状态机/事件/索引一致性需自研，半完成风险与恢复分支更多；作为评审拒绝 `sqlite3` 时的备选，不作为首选。
- **保持纯内存（不修订 ADR-042）**：已完成结果重启全丢、前端刷新丢失历史，无法满足“结果受保护/崩溃可解释”的目标；仅在 `BACKTEST_PERSISTENCE=0` 保留为回退。
- **强行把损坏结果映射为 failed**：会篡改已完成的计算事实并可能触发重跑；否决，改以 `status=done + resultPersistence=corrupt` 表达。
- **自动恢复 interrupted**：没有 checkpoint 时重跑无法保证幂等/结果一致，且会悄悄占用队列；否决，必须人工重新提交新 runId。
- **事件日志与 job 元数据解耦/独立长期保留**：会引入第二套配额与清理策略、易产生无 job 上下文的事件（损失可解释性）；不选，采用同保留期受控 retention 事务（修订 A）。
- **关闭 `foreign_keys` 或删除 `job_state_events` append-only 触发器以允许级联清理**：破坏完整性/审计防线；否决。
- **commit 后释放 `db_write_lock` 再发布内存**：第四阶段竞态根因；否决，采用同一 `db_write_lock` 覆盖 commit+publish 的边界（修订 B）。
- **把 `quarantined` 留作未来状态**：当前永不写入且无恢复逻辑，会误导评审/测试；否决，简化为实际使用的两状态（修订 C）。

## 后果

- **正向**：已完成/partial cancelled 结果跨重启可读；异常退出任务显式 interrupted；结果损坏/未保存/被清理可观测且不伪造；历史结果含代码/数据/参数/哈希证据；`GET /api/runs` 支持历史恢复与游标分页。
- **代价/风险**：Runner 新增 SQLite/文件存储、迁移/清理/锁逻辑与测试维护；启动恢复需校验 ≤32 结果文件（估计 <1s，需实测）；WAL/DB 文件需容量监控；实现前需新前端适配类型与展示；ADR-042 的“内存-only/重启丢失”文档须由本 ADR 正式替代该子决定（原文保留）。第五阶段修订增加了 retention_batch 表/受控清理事务、`db_write_lock` 覆盖 commit+publish 的更严格锁临界区和 tombstone 两状态约束；实现时需严格遵守锁序并补真实集成/崩溃注入测试。
- **验证要求**：获批实施前先补测试计划中的单测/集成/迁移/崩溃注入/分页合并/路径安全用例并接入 `bun run verify`；本阶段仅设计，不写实现代码、不改测试、不部署。第五阶段已完成设计级合成验证（仅临时 SQLite/线程模型，不代表实现）：`job_state_events` retention 旧冲突复现 + 新 DDL 3/0 pass；`list_and_snapshot` 屏障/并发 5/0 pass（日志在 `evidence/`）；D8 R1–R8 源码独立审查与最终测试结果见 `D8-source-independent-review.md`。

## 待批准事项

1. 是否批准 ADR-062 作为 ADR-042 的有限修订（完成结果受保护；非终态启动标记 interrupted 不可恢复；无 checkpoint）？
2. 方案 C vs B；是否接受标准库 `sqlite3` 作为轻量标准库存储（非外部数据库服务）？
3. 默认开启还是先 `BACKTEST_PERSISTENCE=0` 灰度；初始配额与 `/api/runs` 游标分页字段是否同意？
4. 是否接受 `status` 新增 `interrupted` 与 `done + resultPersistence=corrupt/evicted` 语义？
5. 实施阶段（另行授权）才写代码；先按测试计划落测、再实现、再全量回归并更新 ADR 状态为 ACCEPTED。
