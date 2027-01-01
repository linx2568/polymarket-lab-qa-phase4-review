-- D4 回测结果持久化 — SQLite schema v1 草案（仅设计，未实施；ADR-062 PROPOSED）
-- 所有时间戳均为 UTC epoch milliseconds（INTEGER）。
--
-- 初始化顺序（关键，尤其 auto_vacuum）：
-- 1) 新数据库：在创建任何表/写入任何页之前，依次执行
--      PRAGMA page_size = 4096;
--      PRAGMA auto_vacuum = INCREMENTAL;
--    然后执行本文件 DDL；完成后执行 `PRAGMA auto_vacuum;` 必须返回 2。
-- 2) 再执行（这些不是 DDL 事务的一部分）：
--      PRAGMA journal_mode = WAL;
-- 3) 每个连接打开后执行（连接级设置）：
--      PRAGMA foreign_keys = ON;
--      PRAGMA synchronous = FULL;
--      PRAGMA busy_timeout = 5000;
-- 已有数据库若不是 auto_vacuum=INCREMENTAL，只能在独占启动、无其他连接、无活跃事务时
-- 执行 `PRAGMA auto_vacuum = INCREMENTAL; VACUUM;`（必要时先退出 WAL/checkpoint），不能假定
-- 在普通连接里设置后立即生效；细节见《D4-持久化架构技术提案-修订版.md》§PRAGMA 时机。

CREATE TABLE schema_migrations (
  version       INTEGER PRIMARY KEY CHECK (version > 0),
  applied_at_ms INTEGER NOT NULL CHECK (applied_at_ms > 0),
  description   TEXT NOT NULL CHECK (length(description) BETWEEN 1 AND 200)
);

CREATE TABLE meta (
  key   TEXT PRIMARY KEY CHECK (length(key) BETWEEN 1 AND 80),
  value TEXT NOT NULL CHECK (length(value) <= 4096)
);

-- 每次 Runner 进程启动一行；用于崩溃/强杀追踪和 interrupted 归因。
-- 生命周期：
--   * 启动恢复（HTTP 监听前，持 store.lock）INSERT 当前实例 clean_shutdown=0, stopped_at_ms=NULL；
--     同事务把旧实例中 clean_shutdown=0 且 stopped_at_ms IS NULL 的行的 abandoned_detected_at_ms 设为 now。
--   * 维护线程定期更新 last_seen_at_ms（仅当前实例）。
--   * 优雅关闭：所有内存任务已收敛（终态或已取消）后 UPDATE clean_shutdown=1, stopped_at_ms=now, exit_reason。
--     宽限期后仍有 running 任务未收敛时保持 clean_shutdown=0, stopped_at_ms=NULL，下次启动会识别为 abandoned。
--   * 保留：只要有 jobs 引用该 instance_id，FK RESTRICT 禁止删除；任务元数据清理后，超过保留期的实例行才可删除。
CREATE TABLE runner_instances (
  instance_id              TEXT PRIMARY KEY CHECK (length(instance_id) BETWEEN 8 AND 64),
  pid                      INTEGER NOT NULL CHECK (pid > 0),
  process_started_at_ms    INTEGER NOT NULL CHECK (process_started_at_ms > 0),
  started_at_ms            INTEGER NOT NULL CHECK (started_at_ms > 0),
  last_seen_at_ms          INTEGER NOT NULL CHECK (last_seen_at_ms >= started_at_ms),
  stopped_at_ms            INTEGER,
  clean_shutdown           INTEGER NOT NULL DEFAULT 0 CHECK (clean_shutdown IN (0, 1)),
  exit_reason              TEXT CHECK (exit_reason IS NULL OR length(exit_reason) <= 200),
  abandoned_detected_at_ms INTEGER,
  runner_version           TEXT NOT NULL CHECK (length(runner_version) BETWEEN 1 AND 32),
  CHECK (stopped_at_ms IS NULL OR stopped_at_ms >= started_at_ms),
  CHECK (clean_shutdown = 0 OR stopped_at_ms IS NOT NULL),
  CHECK (abandoned_detected_at_ms IS NULL OR abandoned_detected_at_ms >= started_at_ms)
);

CREATE INDEX idx_runner_instances_open
  ON runner_instances(clean_shutdown, stopped_at_ms, started_at_ms DESC);
CREATE INDEX idx_runner_instances_started
  ON runner_instances(started_at_ms DESC);

-- 任务元数据与终态权威表。
-- 状态：queued / running / done / failed / cancelled / interrupted；终态不可迁移（由触发器强制）。
-- 结果文件语义拆分：
--   status             = 计算生命周期终态（done = 计算完成；不会因结果文件损坏/驱逐而改成 failed）。
--   result_available   = 持久化结果文件当前可读（仅 result_persistence='saved' 时为 1）。
--   result_persistence = none | saved | failed | skipped | corrupt | evicted。
--   cancelled_partial  = cancelled 任务是否产出了部分结果（仅此时 cancelled 可带 artifact）。
-- 所有 job 状态迁移与 job_state_events 追加必须在同一 SQLite 事务（BEGIN IMMEDIATE ... COMMIT）内。
CREATE TABLE jobs (
  run_id                    TEXT PRIMARY KEY CHECK (length(run_id) BETWEEN 8 AND 64),
  name                      TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 200),
  timeframe                 TEXT NOT NULL CHECK (timeframe IN ('5m', '15m')),
  status                    TEXT NOT NULL CHECK (status IN
                              ('queued', 'running', 'done', 'failed', 'cancelled', 'interrupted')),
  cancelled_partial         INTEGER NOT NULL DEFAULT 0 CHECK (cancelled_partial IN (0, 1)),
  progress                  REAL NOT NULL DEFAULT 0.0 CHECK (progress >= 0.0 AND progress <= 1.0),
  created_at_ms             INTEGER NOT NULL CHECK (created_at_ms > 0),
  started_at_ms             INTEGER,
  finished_at_ms            INTEGER,
  interrupted_at_ms         INTEGER,
  updated_at_ms             INTEGER NOT NULL CHECK (updated_at_ms > 0),
  error                     TEXT CHECK (error IS NULL OR length(error) <= 2000),
  error_code                TEXT CHECK (error_code IS NULL OR length(error_code) <= 80),
  request_json              TEXT NOT NULL CHECK (length(request_json) BETWEEN 2 AND 65536),
  request_allowlist_version INTEGER NOT NULL DEFAULT 1 CHECK (request_allowlist_version >= 1),
  effective_config_json     TEXT CHECK (effective_config_json IS NULL OR length(effective_config_json) <= 65536),
  summary_json              TEXT CHECK (summary_json IS NULL OR length(summary_json) <= 65536),
  result_available          INTEGER NOT NULL DEFAULT 0 CHECK (result_available IN (0, 1)),
  result_persistence        TEXT NOT NULL DEFAULT 'none' CHECK (result_persistence IN
                              ('none', 'saved', 'failed', 'skipped', 'corrupt', 'evicted')),
  result_persistence_reason TEXT CHECK (result_persistence_reason IS NULL OR length(result_persistence_reason) <= 200),
  result_updated_at_ms      INTEGER,
  resumable                 INTEGER NOT NULL DEFAULT 0 CHECK (resumable = 0),
  interrupted_from_status   TEXT CHECK (interrupted_from_status IS NULL OR interrupted_from_status IN ('queued', 'running')),
  runner_instance_id        TEXT NOT NULL REFERENCES runner_instances(instance_id) ON DELETE RESTRICT,
  git_commit                TEXT CHECK (git_commit IS NULL OR length(git_commit) <= 64),
  source_sha256             TEXT CHECK (source_sha256 IS NULL OR length(source_sha256) = 64),
  loaded_git_commit         TEXT CHECK (loaded_git_commit IS NULL OR length(loaded_git_commit) <= 64),
  loaded_source_sha256      TEXT CHECK (loaded_source_sha256 IS NULL OR length(loaded_source_sha256) = 64),
  source_stale_at_run       INTEGER CHECK (source_stale_at_run IS NULL OR source_stale_at_run IN (0, 1)),
  runner_version            TEXT NOT NULL CHECK (length(runner_version) BETWEEN 1 AND 32),
  python_version            TEXT CHECK (python_version IS NULL OR length(python_version) <= 32),
  python_executable         TEXT CHECK (python_executable IS NULL OR length(python_executable) <= 512),
  strategy_manifest_sha256  TEXT CHECK (strategy_manifest_sha256 IS NULL OR length(strategy_manifest_sha256) = 64),
  dataset_fingerprint_sha256 TEXT CHECK (dataset_fingerprint_sha256 IS NULL OR length(dataset_fingerprint_sha256) = 64),
  CHECK (started_at_ms IS NULL OR started_at_ms >= created_at_ms),
  CHECK (finished_at_ms IS NULL OR finished_at_ms >= created_at_ms),
  CHECK (updated_at_ms >= created_at_ms),
  CHECK (status <> 'running' OR started_at_ms IS NOT NULL),
  CHECK (status NOT IN ('done', 'failed', 'cancelled', 'interrupted') OR finished_at_ms IS NOT NULL),
  CHECK (status <> 'failed' OR (error IS NOT NULL AND length(error) > 0)),
  CHECK (status NOT IN ('queued', 'running') OR (progress >= 0.0 AND progress <= 0.99)),
  CHECK (status <> 'done' OR progress = 1.0),
  CHECK (cancelled_partial = 0 OR status = 'cancelled'),
  CHECK ((status = 'interrupted') = (interrupted_from_status IS NOT NULL)),
  CHECK (status <> 'interrupted' OR (interrupted_at_ms IS NOT NULL AND resumable = 0)),
  -- 非 done/cancelled 不允许持有任何结果文件状态
  CHECK (status IN ('done', 'cancelled') OR (result_available = 0 AND result_persistence = 'none')),
  -- result_available 与 saved 严格等价；saved 只允许 done 或带 partial 的 cancelled
  CHECK ((result_available = 1 AND result_persistence = 'saved') OR
         (result_available = 0 AND result_persistence <> 'saved')),
  CHECK (result_available = 0 OR
         (status IN ('done', 'cancelled') AND (status = 'done' OR cancelled_partial = 1))),
  -- done 的计算完成必须有明确的持久化结局（成功/失败/超限/损坏/已清理），不能停在 none
  CHECK (status <> 'done' OR result_persistence IN ('saved', 'failed', 'skipped', 'corrupt', 'evicted')),
  CHECK (cancelled_partial = 0 OR result_persistence IN ('saved', 'failed', 'skipped', 'corrupt', 'evicted')),
  CHECK (status <> 'cancelled' OR cancelled_partial = 1 OR result_persistence = 'none'),
  CHECK (result_persistence = 'none' OR result_updated_at_ms IS NOT NULL),
  CHECK (result_persistence <> 'saved' OR result_updated_at_ms IS NOT NULL)
);

CREATE INDEX idx_jobs_list_created
  ON jobs(created_at_ms DESC, run_id DESC);
CREATE INDEX idx_jobs_list_tf_created
  ON jobs(timeframe, created_at_ms DESC, run_id DESC);
CREATE INDEX idx_jobs_list_status_created
  ON jobs(status, created_at_ms DESC, run_id DESC);
CREATE INDEX idx_jobs_list_tf_status_created
  ON jobs(timeframe, status, created_at_ms DESC, run_id DESC);
CREATE INDEX idx_jobs_finished
  ON jobs(finished_at_ms);
CREATE INDEX idx_jobs_result_cleanup
  ON jobs(result_persistence, finished_at_ms, run_id);
CREATE INDEX idx_jobs_instance
  ON jobs(runner_instance_id, created_at_ms DESC);

-- 逐小时输入证据：仅保存相对标识与哈希，不保存归档绝对路径或环境变量。
CREATE TABLE job_dataset_hours (
  run_id          TEXT NOT NULL REFERENCES jobs(run_id) ON DELETE CASCADE,
  hour            TEXT NOT NULL CHECK (length(hour) = 11 AND hour GLOB '[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9]'),
  is_lookahead    INTEGER NOT NULL DEFAULT 0 CHECK (is_lookahead IN (0, 1)),
  manifest_sha256 TEXT NOT NULL CHECK (length(manifest_sha256) = 64),
  files_json      TEXT NOT NULL CHECK (length(files_json) BETWEEN 2 AND 8192),
  PRIMARY KEY (run_id, hour, is_lookahead)
);

-- 已通过校验的结果 artifact 索引；仅 status in (done, cancelled+partial) 且 saved 时存在。
-- 一旦判定 corrupt/evicted，删除本表行并更新 jobs.result_persistence；不修改 jobs.status。
CREATE TABLE job_results (
  run_id               TEXT PRIMARY KEY REFERENCES jobs(run_id) ON DELETE CASCADE,
  relative_path        TEXT NOT NULL UNIQUE,
  artifact_sha256      TEXT NOT NULL CHECK (length(artifact_sha256) = 64),
  envelope_sha256      TEXT NOT NULL CHECK (length(envelope_sha256) = 64),
  bytes                INTEGER NOT NULL CHECK (bytes >= 0),
  uncompressed_bytes   INTEGER NOT NULL CHECK (uncompressed_bytes >= 0),
  schema_version       INTEGER NOT NULL CHECK (schema_version > 0),
  created_at_ms        INTEGER NOT NULL CHECK (created_at_ms > 0),
  verified_at_ms       INTEGER NOT NULL CHECK (verified_at_ms >= created_at_ms),
  CHECK (relative_path = run_id || '.json.gz'),
  CHECK (instr(relative_path, '..') = 0 AND instr(relative_path, '/') = 0 AND instr(relative_path, '\') = 0)
);

CREATE INDEX idx_job_results_created
  ON job_results(created_at_ms, run_id);

-- 状态迁移追加日志：每次 jobs.status 变化必须在同一事务内插入一条；append-only。
-- 保留策略（第五阶段修订 A）：事件与所属 job 元数据保有同一保留期（90 天/500 行）；到期清理必须走
-- 受控 retention 事务：先在 retention_batch 登记 grant → 显式删除该 job 的 events → 再删除 job。
-- FK 使用 RESTRICT（不是 CASCADE）：直接删除仍有事件的 job 会被外键拒绝；直接删除事件会被下方
-- BEFORE DELETE 触发器拒绝（除非存在针对 terminal job 的 retention_batch grant）。不使用
-- `PRAGMA foreign_keys=OFF`、不删除/绕过触发器；不留下无事件可解释的孤立 job，也不留下无 job 的孤立事件。
CREATE TABLE job_state_events (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  run_id      TEXT NOT NULL REFERENCES jobs(run_id) ON DELETE RESTRICT,
  seq         INTEGER NOT NULL CHECK (seq > 0),
  from_status TEXT CHECK (from_status IS NULL OR from_status IN
                ('queued', 'running', 'done', 'failed', 'cancelled', 'interrupted')),
  to_status   TEXT NOT NULL CHECK (to_status IN
                ('queued', 'running', 'done', 'failed', 'cancelled', 'interrupted')),
  at_ms       INTEGER NOT NULL CHECK (at_ms > 0),
  actor       TEXT NOT NULL CHECK (actor IN ('http', 'worker', 'startup_recovery', 'maintenance', 'shutdown')),
  reason      TEXT CHECK (reason IS NULL OR length(reason) <= 500),
  detail_json TEXT CHECK (detail_json IS NULL OR length(detail_json) <= 4096),
  UNIQUE (run_id, seq),
  CHECK (from_status IS NULL OR from_status <> to_status)
);

CREATE INDEX idx_job_state_events_run
  ON job_state_events(run_id, seq);
CREATE INDEX idx_job_state_events_at
  ON job_state_events(at_ms);

-- 受控 retention grant（第五阶段修订 A）：仅允许 maintenance 在清理过期/超限终态元数据的同一
-- `BEGIN IMMEDIATE ... COMMIT` 事务内插入；记录待清理的 terminal job 与原因。job 删除时通过
-- ON DELETE CASCADE 自动消失；若清理事务在 COMMIT 前崩溃，SQLite 回滚 grant 与所有删除，重启后
-- 按同一筛选条件幂等重试。未登记 grant 的 job/event 不可被清理；未到期 job 不进入 grant。
CREATE TABLE retention_batch (
  batch_id      TEXT NOT NULL CHECK (length(batch_id) BETWEEN 1 AND 64),
  run_id        TEXT NOT NULL REFERENCES jobs(run_id) ON DELETE CASCADE,
  reason        TEXT NOT NULL CHECK (reason IN ('age', 'row_limit', 'manual')),
  created_at_ms INTEGER NOT NULL CHECK (created_at_ms > 0),
  PRIMARY KEY (batch_id, run_id)
);

CREATE INDEX idx_retention_batch_run
  ON retention_batch(run_id);

-- 清理 tombstone：两阶段隔离/驱逐的持久化日志，避免崩溃时把 cleanup 误判为 corrupt。
-- 第五阶段修订 C：只保留实际写入的两个持久化状态 `prepared`（T1 已登记，涵盖文件仍在 results/ 或
-- 已 os.replace 到 quarantine/ 两个时点；DB 不区分，恢复时同时检查两处）与 `committed`（T2 已标
-- job evicted/删除 job_results）。不再保留永远不写入的 `quarantined` 状态。
CREATE TABLE result_tombstones (
  run_id             TEXT PRIMARY KEY REFERENCES jobs(run_id) ON DELETE RESTRICT,
  artifact_relpath   TEXT NOT NULL CHECK (length(artifact_relpath) BETWEEN 1 AND 128),
  quarantine_relpath TEXT NOT NULL UNIQUE CHECK (length(quarantine_relpath) BETWEEN 1 AND 160),
  artifact_sha256    TEXT NOT NULL CHECK (length(artifact_sha256) = 64),
  reason             TEXT NOT NULL CHECK (reason IN ('quota_count', 'quota_bytes', 'metadata_age', 'manual', 'corrupt', 'missing')),
  phase              TEXT NOT NULL CHECK (phase IN ('prepared', 'committed')),
  created_at_ms      INTEGER NOT NULL CHECK (created_at_ms > 0),
  updated_at_ms      INTEGER NOT NULL CHECK (updated_at_ms >= created_at_ms)
);

CREATE INDEX idx_result_tombstones_phase
  ON result_tombstones(phase, created_at_ms);

-- 触发器：终态不可变、结果索引与终态一致、日志 append-only。
CREATE TRIGGER trg_jobs_terminal_status_immutable
BEFORE UPDATE OF status ON jobs
WHEN OLD.status IN ('done', 'failed', 'cancelled', 'interrupted') AND NEW.status <> OLD.status
BEGIN
  SELECT RAISE(ABORT, 'terminal job status is immutable');
END;

CREATE TRIGGER trg_jobs_running_not_deletable
BEFORE DELETE ON jobs
WHEN OLD.status IN ('queued', 'running')
BEGIN
  SELECT RAISE(ABORT, 'queued/running job cannot be deleted');
END;

CREATE TRIGGER trg_job_results_requires_terminal_partial_ok
BEFORE INSERT ON job_results
WHEN NOT EXISTS (
  SELECT 1 FROM jobs
  WHERE jobs.run_id = NEW.run_id
    AND jobs.result_persistence = 'saved'
    AND jobs.result_available = 1
    AND jobs.status IN ('done', 'cancelled')
    AND (jobs.status = 'done' OR jobs.cancelled_partial = 1)
)
BEGIN
  SELECT RAISE(ABORT, 'job_results requires saved terminal result with done or partial cancelled');
END;

CREATE TRIGGER trg_job_results_immutable_update
BEFORE UPDATE ON job_results
BEGIN
  SELECT RAISE(ABORT, 'job_results rows are immutable; delete via controlled tombstone flow');
END;

CREATE TRIGGER trg_job_state_events_no_update
BEFORE UPDATE ON job_state_events
BEGIN
  SELECT RAISE(ABORT, 'job_state_events is append-only');
END;

CREATE TRIGGER trg_job_state_events_delete_requires_retention_grant
BEFORE DELETE ON job_state_events
WHEN NOT EXISTS (
  SELECT 1
  FROM retention_batch rb
  JOIN jobs j ON j.run_id = rb.run_id
  WHERE rb.run_id = OLD.run_id
    AND j.status IN ('done', 'failed', 'cancelled', 'interrupted')
)
BEGIN
  SELECT RAISE(ABORT, 'job_state_events is append-only; deletion requires retention_batch grant for a terminal job');
END;

-- jobs 终态后不允许回到 queued/running；结果状态变化（saved→corrupt/evicted）仅改结果列、不改 status。
