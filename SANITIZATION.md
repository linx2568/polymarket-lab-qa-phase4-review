# Public material sanitization record (2027-01-01)

This public review repository contains sanitized copies of local review artifacts. Local originals under the project's `deliverables/` directory are preserved unchanged. No project source code diff is published.

## Fixes applied

- Fixed phase-4 public README control characters (ESC/backspace) and reconfirmed the exact phase-4 commit SHA:
  `ea28fb519a3c7da82f7566fc66b4fc0508818809`
- Fixed mangled command text (`bun run verify`, `bun run smoke`) in the README.
- Stripped ANSI/control characters from logs (no lines or pass/fail counts changed).
- Redacted local identity/environment details in public copies only, with deterministic placeholders:
  - Windows user path `C:\Users\<local-user>` -> `C:\Users\<REDACTED_USER>`
  - DoubaoWork `sandbox_runtime` interpreter full path -> `<REDACTED_RUNTIME_PATH>`
  - synthetic `AppData\Local\Temp\pmlab-lsvc-test-<guid>` -> `<REDACTED_TEMP_DIR>`
  - user-local tool paths under `...\scoop\...` -> `<REDACTED_TOOL_PATH>`
  - JSON `"pid": <number>` -> `"pid":"<REDACTED_PID_<n>>"` (consistent per file)
  - local project absolute path `D:\dev\projects\polymarket-lab` -> `<LOCAL_REPO_ROOT>`

## Verification

- Automated scan before/after confirms no remaining control chars, local username paths, `DoubaoWork`/`sandbox_runtime` paths, synthetic temp dirs, or raw numeric JSON PIDs in public copies.
- Test facts and pass/fail summary tokens were compared before/after for every sanitized file: all unchanged.
- Public copies are in `README.md`, root report/D4 docs/evidence, and `phase5/`; local originals remain unmodified.
- Phase 5 raw evidence logs also include sanitized copies; no test counts changed (e.g. Zig 250/250, frontend 104 pass/0 fail, verify 17/17).
