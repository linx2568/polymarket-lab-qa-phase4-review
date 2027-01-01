# D4 测试计划与待决策事项（仅设计，待获批实施后执行）

- 配套：`D4-persistence-architecture-proposal-revised.md`、`D4-schema-draft.sql`、`D4-API-schema.md`、`D4-state-machine-and-crash-recovery.md`、`ADR-062-D4-persistence-and-interrupted-semantics-draft.md`
- 所有测试仅用临时目录、随机回环端口、合成数据；不在 VPS/正式 archive/正式 Runner/正式 8765 运行；不修改 Golden Dataset/回测口径。
- **第五阶段修订（2027-01-01）**：本计划已同步 A（`job_state_events` 受控 retention + `retention_batch` + 旧 runner_instances 清理）、B（`db_write_lock` 覆盖 DB commit + 内存发布的一致性边界/`list_and_snapshot` 屏障）、C（tombstone 仅 `prepared`/`committed`）。部分设计级合成测试已在本阶段临时 SQLite/线程模型执行（见 §1.11）；D4 实现仍未开始。

## 1. 测试矩阵（获批实现后新增 `backtest/test_persistence.py` 并接入 `bun run verify`）

### 1.1 Schema / DDL / PRAGMA（临时 SQLite 文件或 `:memory:`；新库）
- 执行 `D4-schema-draft.sql` 成功；插入/更新/删除触发表约束与索引存在性检查。
- 新库在建表前设置 `auto_vacuum=INCREMENTAL` → `PRAGMA auto_vacuum` 返回 2；若先建表再设置则不生效的负例用于证明初始化顺序必要；迁移路径从旧库（非 incremental）在独占启动执行 `auto_vacuum + VACUUM` 后验证返回 2；`journal_mode=wal` 校验。
- `jobs` CHECK 覆盖：非法 status/timeframe/result_persistence、done 无持久化结局、saved 与 available 不一致、cancelled 非 partial 带 saved、interrupted 非 queued/running 来源、终态 progress 非法、未终态 progress=1.0 等全部拒绝。
- 触发器/FK：终态 status UPDATE 被拒；queued/running DELETE 被拒；`job_results` 在非 saved 或非合法终态插入被拒；`job_results` UPDATE 被拒；`job_state_events` UPDATE 永远被拒；`DELETE job_state_events` 无 grant 被拒、有 grant 但 job 非终态被拒、有 grant 且 job 终态且同事务允许；直接删除仍有事件的 job 被 `job_state_events.run_id` FK `ON DELETE RESTRICT` 拒绝；`runner_instances` 被 jobs 引用时 DELETE 被 FK RESTRICT 拒绝；`result_tombstones.phase` 仅接受 `prepared`/`committed`，拒绝 `quarantined` 等。
- **第五阶段旧 DDL 冲突复现**：phase4 DDL 删除带 `job_state_events` 的过期 job 必须被 `job_state_events is append-only` 拒绝；phase5 DDL 通过受控 retention 事务成功清理（证据 `evidence/job-state-events-retention-repro-and-test.log`）。

### 1.2 状态机与同事务（合成 JobManager + 临时 store）
- 合法迁移：queued→running→done/failed/cancelled；queued→cancelled；queued/running→interrupted（仅启动恢复）；不存在终态→其他状态/终态→running。
- **每次 status 更新与 `job_state_events` 插入同一事务**：注入 commit 前异常（mock connection / 磁盘错误/触发器失败）确认二者都回滚；注入事件插入失败确认 status 更新回滚；事务后 seq 连续、from_status 等于旧 status、to_status 等于新 status、actor 正确。
- `done` 终态写入要求 artifact 发布 + 双 SHA 校验 + 单事务包含 jobs 更新 + job_results 插入 + event；`cancelled(partial=true)` 同理；无 partial 的 cancelled 无 job_results。
- 终态结果损坏后 status 不变：把已 saved 的 done/cancelled 文件截断/改字节/删除，启动对账或 `/results` 读取触发 → `status` 仍 done/cancelled、`resultPersistence=corrupt`、`resultAvailable=false`、job_results 删除、文件隔离/记录；绝不变 failed/interrupted。
- 同 runId 二次终态提交失败/受影响行数 0：不覆盖旧记录、无重复 job_results、无重复终态事件。
- **受控 retention（修订 A）**：创建过期终态 job + 多个 events、未到期 job、`queued` job、`saved` 结果保护 job、被未到期 job 引用的旧 runner_instance、无引用旧实例/活跃实例；执行正常 90 天/500 行 retention 事务：过期 job/events 删除、未到期/queued/`saved` 保留、无引用旧实例删除、被引用/活跃实例保留、grant 清空；直接删事件/删 job/给非终态 job grant 删除均失败；子进程 `os._exit` 在 COMMIT 前崩溃后重启回滚完好、重跑清理一次、再次重跑幂等（已由 phase5 合成测试覆盖，见 §1.11）。

### 1.3 连接/锁/PRAGMA 行为
- writer_conn 由 `db_write_lock` 串行：多线程并发 `POST` 创建/取消/worker 终态更新/maintenance 写事务不出现 `SQLITE_BUSY` 未处理错误/死锁；事务短小；计算/文件 fsync 期间不持 `db_write_lock`（可用锁探测断言）。
- 只读连接在 WAL 下可与 writer 并发；写事务提交前读不到未提交状态；HTTP 读不阻塞 worker/写请求超过可接受阈值。
- **一致边界（修订 B）**：所有状态迁移（创建、queued→running、取消、done/failed/cancelled 终态、启动恢复）在同一 `db_write_lock` 临界区完成 DB commit + 短暂 `JobManager._lock` 内存发布；`JobManager._lock` 内不做 SQL/等待/fsync；`list_and_snapshot` 在同一 `db_write_lock` 内复制 live/live_ids 后查询 DB；禁止 `JobManager._lock → db_write_lock` 逆序（运行时 hook/静态检查）。
- **屏障测试**：人工暂停在 DB commit 后、内存 publish 前（仍持 `db_write_lock`），同时发起 list，断言读者阻塞直到发布完成且只看到完整新快照（status 新、无重复/漏项）；对创建和终态提交分别覆盖；旧阶段协议（commit 后释放 `db_write_lock` 再发布）必须被检测为不一致（list 旧 running 而 DB done 被 live_id 排除）；多线程重复 create/transition/list 无死锁/重复项/漏项/状态单调；phase5 合成 harness 已通过 5/0（`evidence/list-snapshot-consistency.log`），实现阶段仍需对真实 store/HTTP 路由复测。
- 优雅退出/异常退出：优雅写 `clean_shutdown=1/stopped_at_ms`；强制终止（模拟或子进程 kill）保持 `clean_shutdown=0`；下次启动插入当前实例并把旧实例标 `abandoned_detected_at_ms`；FK RESTRICT 保留有任务引用的实例；无引用超期旧实例仅由 retention 清理。

### 1.4 写入/崩溃点注入（临时目录 + 合成结果，可 mock fsync/replace/commit）
- 覆盖《状态机与崩溃恢复》表每个崩溃点：
  1. queued 提交后未取：重启→interrupted + event，不执行/不排队；
  2. running 中退出/临时文件残留：interrupted，tmp 隔离；
  3. artifact `os.replace` 完成但 DB 终态事务未提交：jobs→interrupted，完整孤儿文件移入 `orphans/` 不认领为 done；
  4. 终态事务 COMMIT 后崩溃：保留 done/cancelled，重启校验通过只读；
  5. 终态事务内 jobs update 后、job_results/event 前失败：全回滚，不出现半终态；
  6. 清理 tombstone committed 崩溃：重启删除 quarantine 文件/tombstone，幂等；
  7. 清理 prepared 后崩溃（文件在 results 或已到 quarantine 两种，均仍为 prepared；无 quarantined 状态）：恢复驱逐，不误判 corrupt；
  8. 清理 T2 后删文件前崩溃：重启完成删除，job evicted；
  9. 无 tombstone 文件缺失/损坏：标 corrupt，status 不变；
  10. 孤儿文件/未知文件/tmp：隔离不删除未知文件、不提升为 done；
  11. retention 事务 COMMIT 前子进程崩溃（含 `os._exit`）：SQLite 回滚 grant/事件删除/job 删除/实例删除，重启重跑幂等；COMMIT 后崩溃重跑为空集。
- `results/` 临时文件写入失败（磁盘满/权限）、`fsync` 失败、`os.replace` 失败、DB commit 失败：jobs 终态分别 `resultPersistence=failed`；内存 live 结果保留；DB commit 失败时内存 `persisted=false`；重启后不伪造 saved。
- 单结果超限（压缩后 >16MiB / 解压后 >128MiB / gzip bomb）：`skipped`、不写裁剪结果、不 OOM/不无限解压；内存结果当前进程可用；重启后 409 `result_unavailable` reason skipped。

### 1.5 清理/配额/tombstone
- 配额边界：恰好 32 份/恰好 50 MiB 不驱逐；第 33 份或超出 1 字节触发最旧保存结果 eviction；单结果 16 MiB 边界；500 行边界；90 天边界（使用可控时钟，不依赖真实墙钟）；活跃 queued/running 永不驱逐/删除；失败终态无结果不占 artifact 配额。
- 驱逐后：jobs.status 不变、resultPersistence=evicted、resultAvailable=false、job_results 行删除、`/results` 409 `result_evicted`；tombstone 状态最终清理（仅 prepared/committed）；quarantine 无泄漏；`DB_SOFT_LIMIT_BYTES` 超限触发 WAL checkpoint + `incremental_vacuum` 后 DB 体积下降（auto_vacuum=INCREMENTAL 生效证据）。
- 清理时 rename 失败：保留 tombstone prepared，job 仍 saved/可读，下轮重试成功；清理时源文件不存在：按 evicted 处理并记录 reason，不误标 corrupt；rename 成功但 T2 前崩溃仍为 prepared，重启按 quarantine 文件继续 T2。
- 手工清理/过期元数据：先按 §8 tombstone 驱逐 saved artifact 为 evicted，再按 §5.3 受控 retention 清理终态非 saved job 元数据（grant → 删 events → 删 jobs → 清无引用旧实例）；未到期/queued/`saved` 不受影响；崩溃回滚/幂等已由 phase5 临时 SQLite 合成测试覆盖。

### 1.6 分页合并（live + DB）
- 构造 live 任务与 DB 历史任务按 `(created_at_ms, run_id)` 交错的数据集：live 位于第 1/中间/最后/超出 limit；DB 中同一 runId 不能重复（live 已镜像）；验证 `GET /api/runs` 每页 items 不重不漏、与对全量并集排序切片结果逐一相等，覆盖 `limit=1,2,5,20`、最后页不足、恰好整页、空结果。
- 游标：非法 base64/版本/字段类型/filterHash 不匹配 → 400；翻页中途新增/删除任务不导致跳过旧项目（按游标键稳定）；切换 timeframe/status/scope 旧游标拒绝；`limit` 越界 400；`scope=live/persisted/all` 过滤正确；`timeframe 5m/15m` 不串。
- **回归上一版缺陷**：DB 流前 `limit+1` 行与 live 重叠的构造（在修复前会导致漏项；新算法 SQL 排除 live_ids 后必须返回完整页）；live 任务被淘汰/新创建与列表快照的并发竞态测试（重复调用 list 验证无重无漏或按快照一致；不出现 live_ids 排除掉已被淘汰任务的漏项）。
- **一致快照边界（修订 B）**：屏障暂停在 writer DB commit 后、内存 publish 前，同时 list 不得返回“旧 live status 且 DB 新行被排除”；必须得到完整旧快照或完整新快照（固定协议下等待后只得到完整新快照）；创建与终态两条路径分别测试；多线程重复测试无死锁/重复/漏项/非单调；旧阶段协议必须被测试检出（phase5 合成 harness 已覆盖，见 §1.11）。
- 列表项不含 rows/大结果；`/health.persistence` 摘要计数与 store 实际一致；`activeRunId` 不包含 interrupted/终态。

### 1.7 路径安全（临时目录 + 符号链接/Windows junction）
- canonical root 位于 archive/recordings/raw/shadow/源码仓库/`.git` 内（字符串看似普通目录）→ 拒绝启动且不创建文件；root 为上述目录祖先 → 拒绝。
- Windows 上创建 symlink（需权限）或 junction（`mklink /J` 或 Python os junction 能力）指向 archive/源码目录作为 root 或 `results`/`quarantine`/`orphans` 子目录 → `realpath` 解析后拒绝；指向安全临时目录的 junction 若最终 canonical 在允许区则按 canonical 判定（验证实际写入目标正确）。
- root 不存在→创建后 canonical 在禁止区（父路径为 junction）→ fail-closed 并报告；运行期替换根目录为 junction 后维护操作拒绝并计 `persistErrors`。
- path traversal 文件名（`../archive/...`、绝对路径、反斜杠/斜杠、非 `.json.gz`、runId 非法字符）在 artifact 读取/清理/DB 约束全部拒绝；不删除未知文件。

### 1.8 allowlist/敏感信息
- 提交带额外字段的合成请求（`env`、`headers`、`token`、`apiKey`、`password`、`dataDir`、`archiveRoot`、`pythonExecutable?` 等）→ 持久化 `request_json`/`effective_config_json` 只含白名单字段，未知字段值从不落盘；摘要/identity/dataset 不包含环境变量、请求头、凭据、绝对 archive 路径（仅允许 pythonExecutable 等已批准身份字段）。
- 超长字段、NaN/Infinity、嵌套对象类型非法 → 请求 400 或持久化 skipped/failed 明确原因；不写非法 JSON、不静默截断；canonical JSON 哈希稳定（键顺序无关）。
- 数据集证据只含相对文件名/大小/SHA256/hour/lookahead；lookahead 小时标记独立；与 `data.py` 现有 manifest 校验结果一致。

### 1.9 API 兼容/前端契约（获批前端阶段）
- 旧 6 路由：正常路径响应必填字段/状态码与基线一致（契约测试/旧前端 smoke）；`interrupted`、`resultPersistence` 新字段 additive；旧前端解析不报错；`GET /api/runs` 旧 Runner 404/405 时新前端回退。
- `/results` 分页 1..500、pageSize 边界；live 内存优先；持久化只读结果字段与内存结果一致；损坏/驱逐/未保存/interrupted/failed 返回正确 409 code 与 `resultPersistence`；`GET /api/runs/{id}` 对 done+corrupt 显示 status=done 不显示 failed。
- `/health` 既有字段保持、`activeRunId` 语义不变、`persistence` additive 完整；空库/只有 live/历史/错误计数场景。
- 新前端（另阶段）`#backtest`：刷新后从 `GET /api/runs` 恢复历史；只读徽标；`interrupted` 标签与禁止取消/结果；partial cancelled 结果警示；结果损坏/未保存/evicted 文案；身份不匹配警示；桌面 1440/移动 390 无溢出、错误 `role=alert`、不使用假数据/新组件库。

### 1.10 迁移/容量/性能（实测后校准初始配额）
- 空库初始化 → schema_migrations=1；`user_version`/版本高于程序支持 → 拒绝启动不写坏库；迁移失败回滚；`BACKTEST_PERSISTENCE=0` 不创建/打开任何存储路径；切换回 1 读取原历史；旧版无 store 升级不恢复旧内存任务（按空历史开始，旧 runId 404）。迁移如涉及旧 `job_state_events` 外键/触发器变更，必须在独占启动事务中重建表/索引并验证直接删除仍被拒绝、受控 grant 清理可执行。
- 容量/延迟实测：记录 32 份×16 MiB（压缩后）边界、500 行 metadata、500 个每任务 24h/744h 小时证据的 DB 体积、列表查询延迟、结果读取/解压、启动恢复时间；据此校准 `MAX_*` 初始值并更新 ADR/测试；任何超过 `DB_SOFT_LIMIT_BYTES` 的清理行为有数据支撑。
- 全量回归：`bun run verify` 全绿，既有 Zig/Python stats/parity/PS/Vite/前端/build 测试不回归；D1–D8 相关测试保留；不修改 Golden Dataset/策略口径。

### 1.11 第五阶段设计级合成测试（已实际执行，非 D4 实现）
- `tests/job_state_events_retention_test.py` → **3 pass / 0 fail**，日志 `evidence/job-state-events-retention-repro-and-test.log`：旧 phase4 DDL 冲突复现（删除带 events 的过期 job 被 append-only 拒绝）；phase5 DDL 正常 90 天 retention 清理（2 job/6 events）、未到期/queued/`saved` 结果保护、非终态 grant 拒绝、无引用旧 runner_instance 清理/被引用/活跃实例保留、tombstone phase 仅 `prepared`/`committed` 拒绝 `quarantined`；子进程 `os._exit(42)` 在 COMMIT 前崩溃后 SQLite 回滚完好，重跑清理一次、再次重跑幂等。
- `tests/list_snapshot_consistency_test.py` → **5 pass / 0 fail**，日志 `evidence/list-snapshot-consistency.log`：固定终态屏障（commit 后/内存 publish 前暂停，读者阻塞直到发布完成，仅见完整新快照一次）；固定创建屏障（仅一个 `queued` 无重复）；旧 phase4 协议被检测为 list 旧 `running` + DB `done` 被 `live_id` 排除的不一致；3 轮多线程 create/transition/list 每轮 48 jobs，无死锁/重复/漏项/非单调；逆序 `JobManager._lock → db_write_lock` 被检测。
- 限制：仅临时 SQLite + 线程行为模型；未实现/未改动生产 D4 代码；真实 Runner/HTTP 集成、文件 rename 崩溃点、配额真实体积/延迟仍需获批后实施阶段补测。

## 2. 实施顺序建议（获批后）

1. 先提交本 ADR-062 批准记录（替换/修订 ADR-042 子决定）并创建 `backtest/test_persistence.py` 红测试（DDL/状态机/锁/崩溃点/分页/路径/allowlist/清理；包含第五阶段 A/B/C 回归）；
2. 实现存储层（路径校验、PRAGMA/DDL/迁移、writer/reader 连接与锁、tombstone 两状态、retention_batch 受控清理）；
3. 接入 `JobManager`/HTTP 6+1 路由与 `/health.persistence`（所有状态迁移遵循 §5.4 一致性边界）；
4. 新前端适配与视觉检查；
5. 实测容量/延迟校准配额，更新文档/ADR 状态，跑完整 `bun run verify` 与隔离全栈 smoke（临时目录/随机端口，绝不占正式 8765/5173）。

## 3. 待决策事项（需 ChatGPT/所有者批准）

1. **ADR 修订**：是否批准 ADR-062 作为 ADR-042 的有限修订（完成结果持久化保护、非终态启动标 `interrupted` 且不可恢复、无 checkpoint/自动重跑）？
2. **方案选择**：方案 C（SQLite 元数据 + 独立原子 JSON.GZ 结果文件）还是方案 B（纯 JSON/JSONL 文件）；是否接受 Python 标准库 `sqlite3` 作为“轻量标准库”而非外部数据库服务？
3. **默认开关**：获批后 Runner 默认开启持久化（`BACKTEST_PERSISTENCE=1` 可 `=0` 回退）还是先默认关闭灰度再开启？若灰度，验收目标“完成结果受保护”正式生效的时间点需明确。
4. **配额初始值**：32 份 / 50 MiB 总结果（压缩后）/ 16 MiB 单结果（压缩后）/ 500 行 / 90 天，及 DB 软上限 20 MiB / quarantine 100 MiB；是否同意作为初始配置，待实测校准？
5. **API 细节**：`GET /api/runs` 的 `scope=all|live|persisted`、`limit 1..100`、游标字段 `{v,createdAtMs,runId,filterHash}`；是否要求支持 `order`（created/finished）？是否要求返回 `live` 字段？
6. **`status=interrupted` 与旧前端**：是否接受旧前端仅将 `interrupted` 当未知状态字符串显示（不崩溃）？是否要求后端同时提供兼容映射（如旧 `error` 文案）？
7. **结果损坏语义**：确认 `status` 保持 `done/cancelled`、只把 `resultAvailable=false/resultPersistence=corrupt` 作为唯一表达（不改成 failed）；`/results` 返回 409 `result_corrupt` 是否满足验收？
8. **`cancelled` partial 语义**：确认 `cancelledPartial=true` 允许保存结果文件，且 `cancelledPartial=false` 永远无结果；`/results` 返回部分结果时需显式带 `cancelled:true`/`partial:true` additive 字段。
9. **清理触发/隔离区策略**：quarantine 立即删除 vs 保留 TTL（如 7 天）用于诊断？`orphans/` 是否允许人工清理/是否有容量上限？
10. **实现阶段授权**：本阶段只提交设计/ADR 草案；实现需后续单独授权，不在本阶段写 D4 代码、不改 ADR-042 原文、不部署。
11. **第五阶段已闭环（无需再选）**：修订 A 选择“事件与 job 元数据同保留期 + `retention_batch` 受控事务 + FK RESTRICT/grant 触发器 + 旧实例清理”（不关闭外键/不绕过触发器/不留孤立事件）；修订 B 选择“`db_write_lock` 覆盖 DB commit + 内存发布，`list_and_snapshot` 同锁一致快照”，禁止 `JobManager._lock → db_write_lock`；修订 C 选择简化 tombstone 为实际使用的 `prepared`/`committed` 两状态（移除 `quarantined`）。以上需随 ADR-062 一并评审确认。
