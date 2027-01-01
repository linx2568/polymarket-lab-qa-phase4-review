# D4 修订版与 ADR-042 逐项影响矩阵（草案评审）

- ADR-042 原文位置：`.ai/DECISIONS.md` 第 746–774 行（保持原文不修改）。
- 基线：ADR-042 为 ACCEPTED（2026-12-26）；D4 修订版为 ADR-062 PROPOSED。
- 结论：**不是无变更兼容**；是对 ADR-042 中“仅内存保留 32、重启丢失属预期、否决持久化”的**有意、有限修订**，需 ADR-062 获批后实施。回测口径、数据读取边界、双轨引擎、6 条路由必填字段与前端现有操作保持兼容。

## 1. ADR-042 原文关键决定核对

| # | ADR-042 决定 | 原文要点 |
| --- | --- | --- |
| A1 | 本地 Python Runner 仅标准库/仅回环 | `runner.py` 默认 `http://127.0.0.1:8765`，阶段 A 6 条契约路由，additive metadata |
| A2 | 异步单 worker 队列 + 进度/取消 | 缺失/损坏小时 400；**内存保留最近 32 个任务（重启丢失属预期）** |
| A3 | 只读已封口归档 | `sync-status.json` + `recordings/archive/<YYYYMMDDTHH>/`；manifest/A/C/D/B/E；缺失/损坏/无样本进 `dataIntegrity`，不静默跳 |
| A4 | 双轨引擎复刻 Zig 口径 | 内容门、REST 锚点、FOK/IOC 深度、手续费、延迟、IS/OOS、网格 ≤400、低样本、sampleSufficiency |
| A5 | 前端 #backtest | `BacktestView.tsx` 控制台/轮询/取消/结果/警示；无 UI 组件库；`#backtest` 页面 |
| A6 | 本机服务接入 | `local-services.ps1` 启停 Runner；只绑定回环，不触碰 VPS |
| A7 | 明确否决持久化 | 备选方案④：“把 runner 任务持久化到磁盘——当前 5h 数据与单机实验阶段无必要，先内存保留 32 个任务，后续按需再加重启恢复” |
| A8 | 后果 | “内存保留最近 32 个任务，重启丢失属预期”；“runner 内存任务重启丢失” |
| A9 | 安全/范围边界 | 无凭证/私钥/钱包；服务端 Zig 只读；未改 VPS |

## 2. 逐项影响矩阵

| ADR-042 项 | D4 修订版行为（ADR-062 草案） | 影响判定 | 说明/补偿措施 |
| --- | --- | --- | --- |
| A1 本地 Python 标准库/回环/6 路由 | 仍本机回环 Python 标准库（新增 `sqlite3/json/gzip/hashlib/os/pathlib/threading`），保留 6 条既有路由；新增仅 GET `/api/runs`；`/health` additive | **兼容（additive）** | 无新网络监听/无第三方依赖；`store.lock` 只保护本机目录；`POST /api/runs` 正常路径 202 字段不变；创建时 DB 写失败返回 503 为新增失败路径（仅启用持久化且故障时） |
| A2 单 worker、队列/取消 | 单 worker/内存队列/取消逻辑不变；额外持久化 queued/running 元数据；queued/running 状态迁移与事件同事务；running 取消安全点不变；`MAX_IN_FLIGHT_RUNS=16` 只统计当前进程 queued/running | **兼容** | 历史终态记录不占队列/活跃 ID；历史只读取消返回 409 `job_terminal_read_only`；旧前端不会取消历史 |
| A2/A7/A8 内存保留 32、重启丢失属预期、否决持久化 | live 内存仍最多 32；新增持久化：完成/terminal 结果受保护、重启只读可查；旧 queued/running 启动标 `interrupted`（不可恢复）；`BACKTEST_PERSISTENCE=0` 保留纯内存回退 | **有意修订（核心冲突点）** | 必须由 ADR-062 明确替代该子决定；不是实现细节；未实施前不改变现状。旧内存任务在首次启用时无法恢复（无证据，按空历史开始）；不迁移旧内存任务 |
| A3 只读归档/数据完整性 | 读取/校验逻辑不动；只把校验通过的逐小时 manifest/文件哈希作为证据写入 `job_dataset_hours`；不写归档、不 skips、不放宽 400；结果 envelope 记录数据指纹 | **兼容** | 不存 archive 绝对路径（只存 hour/相对文件名/size/SHA）；启动不扫描归档（仅校验本机 results ≤50 MiB） |
| A4 双轨引擎/统计口径 | 引擎/策略/费率/延迟/内容门/低样本/数据完整性完全不变；持久化只保存 `engine.run_grid` 完整返回结果与摘要，不重算不改口径/Golden Dataset | **兼容** | 持久化失败不改计算结果与策略；`/results` 响应字段保持，additive `persisted/readOnly/...`；不因结果持久化改变交易/回测统计 |
| A5 前端 #backtest 现有交互 | 现有提交/轮询/取消/结果/错误路径保持；新前端（获批后）增量扩展历史列表、`interrupted`、partial cancelled、损坏/未保存提示；旧前端忽略 additive 字段、未知状态字符串仍可运行；不引入 UI 组件库 | **兼容（additive，需前端适配）** | 旧前端不调用 `GET /api/runs`；页面刷新前旧行为不变；新前端调用 404/405 时回退；`interrupted` 不会被旧前端轮询到（仅新查询历史出现） |
| A6 本机服务接入/回环 | `local-services.ps1` 启停/探测不变；新增持久化目录默认在 `%LOCALAPPDATA%\polymarket-lab\backtest-runs`；不触 VPS | **兼容** | 启动 store 失败 fail-fast（不让“假持久化”运行）；`BACKTEST_PERSISTENCE=0` 显式回退；不自动创建 VPS/归档目录 |
| A9 安全边界/数据保护 | 仍无凭证/私钥/钱包；不写 archive/recordings/session/raw；request/effectiveConfig/identity 使用字段 allowlist，拒存请求头/环境变量/凭据/绝对归档路径；canonical path 防 junction 指向禁止区 | **兼容且增强** | 新增本机元数据/结果文件属于用户目录；不触碰生产数据；无网络外发 |
| ADR-042 “不引入数据库”精神（内存-only） | 引入标准库 `sqlite3` 元数据 DB（非外部服务）+ 独立结果文件 | **需明确批准** | 若评审认为 `sqlite3` 仍违反轻量原则，则选方案 B（JSON/JSONL + 原子替换 + 重建索引）；ADR-062 草案给出选择项 |
| A2 重启后的状态展示 | 旧 queued/running → `interrupted`（`resumable=false`，`resultAvailable=false`）；仅启动恢复可写；无自动重跑 | **新语义（修订）** | 新增 `interrupted` 状态与 UI 文案；旧前端按未知字符串显示但不会崩溃；不伪造 done/failed |
| A8 结果只存内存 | 结果 artifact 独立 `.json.gz` 持久化；终态 `done`/partial `cancelled` 受保护；`failed/skipped/corrupt/evicted` 显式状态；损坏不改 status | **修订/扩展** | 结果损坏只改 `resultPersistence=corrupt`，status 保持 done/cancelled；`/results` 返回 409 而不是假 rows；配额初始值可校准 |

## 3. 不需要修改/确认保持的 ADR-042 内容

- 6 条路由的方法、路径、必填字段与正常路径状态码；`/api/datasets` 和 `/health` 既有字段；`POST /api/runs` 校验/缺失小时 400。
- 双轨引擎/策略数学/手续费/延迟/内容门/IS-OOS/网格/Low sample/DataIntegrity 口径。
- 只读 archive 数据边界、只读 5m/15m 目录顺序、同步状态文件只读。
- 本地回环、无凭证、无 VPS 改动、无第三方依赖。
- ADR-042 原文保留不改；由 ADR-062 草案说明替代/修订范围。

## 4. 结论与审批门槛

| 维度 | 结论 |
| --- | --- |
| 业务正确性/回测口径/数据完整性 | **兼容**（不改引擎/统计/Golden/数据读取） |
| 运行边界（本机/标准库/回环/不触碰 VPS） | **兼容**（只增加本机用户目录存储与独占锁） |
| 既有 6 条 API 与旧前端 | **兼容（正常路径）**：additive 字段、旧前端可运行；`interrupted`/历史区需新前端阶段适配 |
| ADR-042 内存-only/重启丢失模型 | **有意修订，非默认兼容**：ADR-062 获批前不得实施；ADR-042 原文不修改 |
| 总体建议 | **可批准的有条件修订**：批准方案 C/ADR-062 并确认默认开启/回退/配额/API 细节后再进入实现；本阶段只提交设计文件，不写 D4 代码、不改 ADR-042 原文、不部署。 |

## 5. 第五阶段修订对 ADR-042 影响补充（2027-01-01）

第五阶段解决三个设计闭环问题（A `job_state_events` 保留冲突、B `list_and_snapshot` 一致性边界、C tombstone 两状态）均**不改变 ADR-042 的既有回测口径、6 条既有 API 契约、数据只读边界、前端现有交互或运行拓扑**：

| 第五阶段修订 | 对 ADR-042 的影响 | 说明 |
| --- | --- | --- |
| A `retention_batch` 受控清理、`job_state_events` FK RESTRICT/grant 触发器、旧 `runner_instances` 清理 | 仅扩展内部元数据保留实现；**兼容** | 保留事件审计可解释性与 500 行/90 天容量上限；不关闭外键/不绕过触发器；不触碰 archive/回测结果计算 |
| B DB commit + 内存发布同处 `db_write_lock`、`list_and_snapshot` 一致快照 | 仅内部并发协议与新增 `GET /api/runs` 列表一致性；**兼容** | 不改既有 6 条路由/响应字段；列表要么完整旧快照要么完整新快照；锁顺序不允许反向 |
| C tombstone 删除 `quarantined` 仅保留 `prepared`/`committed` | 内部清理状态简化；**兼容** | 对外 API 字段/状态码不变；仅清理持久化阶段集合与实际使用一致；崩溃恢复覆盖 prepared 文件在 results/quarantine 两位置 |
| 第五阶段新测试 | — | `evidence/job-state-events-retention-repro-and-test.log`（3 pass）、`evidence/list-snapshot-consistency.log`（5 pass）；均为设计级合成测试，非 D4 实现 |

仍需 ADR-062 批准方可实施；本阶段不修改 ADR-042 原文、不将 ADR-062 标为 ACCEPTED。
