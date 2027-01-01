# Polymarket Lab — QA Phase 4 Review + Phase 5 Follow-up (2027-01-01)

Public review snapshot for ChatGPT review. Source project branch: `qa/d8-review-remediation`; baseline: `3af80d9ef46c601b4b3dc2e7c06272278465a273`; phase 4 D8 fix commit: `ea28fb519a3c7da82f7566fc66b4fc0508818809`; phase 5 R1 display-order commit: `88a02db0f753fd2054bc9fdeca4b71fa21dcbeb1` (source repo branch not pushed). This repository contains sanitized review documents and evidence logs only; no project source diff is published and no production service/data was touched.

> **Sanitization (2027-01-01 cleanup)**: README control characters fixed; exact commit SHA confirmed `ea28fb519a3c7da82f7566fc66b4fc0508818809`; logs redacted (username `C:\Users\<REDACTED_USER>`, runtime path, temp dirs, PID placeholders) without changing test facts or pass/fail counts. See [SANITIZATION.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/SANITIZATION.md).

## Phase 5 review materials

| File | Raw |
| --- | --- |
| [D8-source-independent-review.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D8-source-independent-review.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D8-source-independent-review.md |
| [D4-persistence-architecture-proposal-revised.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-persistence-architecture-proposal-revised.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-persistence-architecture-proposal-revised.md |
| [D4-schema-draft.sql](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-schema-draft.sql) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-schema-draft.sql |
| [D4-state-machine-and-crash-recovery.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-state-machine-and-crash-recovery.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-state-machine-and-crash-recovery.md |
| [D4-api-schema.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-api-schema.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-api-schema.md |
| [ADR-062 draft](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/ADR-062-D4-persistence-and-interrupted-semantics-draft.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/ADR-062-D4-persistence-and-interrupted-semantics-draft.md |
| [D4-ADR-042-impact-matrix.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-ADR-042-impact-matrix.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-ADR-042-impact-matrix.md |
| [D4-test-plan-and-open-decisions.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-test-plan-and-open-decisions.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/D4-test-plan-and-open-decisions.md |
| [phase5/evidence/zig-debug.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/zig-debug.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/zig-debug.log |
| [phase5/evidence/zig-releasefast.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/zig-releasefast.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/zig-releasefast.log |
| [phase5/evidence/frontend-all.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/frontend-all.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/frontend-all.log |
| [phase5/evidence/frontend-bookAudit.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/frontend-bookAudit.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/frontend-bookAudit.log |
| [phase5/evidence/bun-verify.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/bun-verify.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/bun-verify.log |
| [retention repro + tests](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/job-state-events-retention-repro-and-test.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/job-state-events-retention-repro-and-test.log |
| [list/snapshot consistency harness](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/list-snapshot-consistency.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/phase5/evidence/list-snapshot-consistency.log |

Phase 5 summary: D8 R1–R8 independent source review (R1 stable starvedAssets order; R3 timestamp window verified; R8 overflow+exception marked UNREACHABLE/NOT APPLICABLE); Zig Debug/ReleaseFast 250/250; frontend bookAudit 20 pass / 92 expects; full frontend 104 pass / 525 expects / 13 files; `bun run verify` 17/17; D4 design closure A (retention_batch controlled cleanup), B (db_write_lock commit+publish boundary), C (tombstone two phases prepared/committed); `bun run smoke` and browser screenshots SKIP (not marked PASS).

## Phase 4 primary report (sanitized copy)

| File | Original attachment name | Raw |
| --- | --- | --- |
| [BTC-5M-Phase4-D8-Remediation-and-D4-Design-Review-Report.md]($https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/BTC-5M-Phase4-D8-Remediation-and-D4-Design-Review-Report.md) | BTC-5M-第四阶段-D8修复与D4设计修订报告.md | $https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/BTC-5M-Phase4-D8-Remediation-and-D4-Design-Review-Report.md |

## Phase 4 D4 design deliverables

| File | Raw |
| --- | --- |
| [D4-persistence-architecture-proposal-revised.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-persistence-architecture-proposal-revised.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-persistence-architecture-proposal-revised.md |
| [D4-schema-draft.sql](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-schema-draft.sql) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-schema-draft.sql |
| [D4-state-machine-and-crash-recovery.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-state-machine-and-crash-recovery.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-state-machine-and-crash-recovery.md |
| [D4-api-schema.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-api-schema.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-api-schema.md |
| [ADR-062 draft](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/ADR-062-D4-persistence-and-interrupted-semantics-draft.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/ADR-062-D4-persistence-and-interrupted-semantics-draft.md |
| [D4-ADR-042-impact-matrix.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-ADR-042-impact-matrix.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-ADR-042-impact-matrix.md |
| [D4-test-plan-and-open-decisions.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-test-plan-and-open-decisions.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/D4-test-plan-and-open-decisions.md |

## Phase 4 evidence logs (sanitized where needed)

| File | Raw |
| --- | --- |
| [evidence/test-matrix.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/test-matrix.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/test-matrix.md |
| [evidence/R6-call-site-synchronization-review.md](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/R6-call-site-synchronization-review.md) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/R6-call-site-synchronization-review.md |
| [evidence/zig-debug.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/zig-debug.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/zig-debug.log |
| [evidence/zig-releasefast.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/zig-releasefast.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/zig-releasefast.log |
| [evidence/frontend-all.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/frontend-all.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/frontend-all.log |
| [evidence/frontend-bookAudit.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/frontend-bookAudit.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/frontend-bookAudit.log |
| [evidence/bun-verify.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/bun-verify.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/bun-verify.log |
| [evidence/d4-ddl-check.log](https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/d4-ddl-check.log) | https://raw.githubusercontent.com/linx2568/polymarket-lab-qa-phase4-review/main/evidence/d4-ddl-check.log |
