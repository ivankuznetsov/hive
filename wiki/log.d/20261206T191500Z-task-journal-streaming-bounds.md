# 2026-12-06 — Stream task-journal reads and decouple `read_bounded` from 1 MiB workspace cap

- Decoupled `Hive::TaskProjection::Reader#read_bounded` from defaulting
  `limits:` to `Hive::TaskWorkspace::Limits.new` (`1 MiB` / `2,000` events),
  which caused `Hive::ReviewBudget#read_evidence` (and therefore
  `hive review-grant` and `hive status --operational`) and
  `RecoveryCoordinator#preserve_review_grant_attempt_resume!` to fail closed
  with `JournalTooLarge` on legitimate multi-pass task journals exceeding 1 MiB.
- Replaced full-file `journal.read` across `read`, `read_routine`, and
  `read_bounded` with incremental line-by-line streaming (`read_journal_stream`)
  that enforces hard safety bounds (`MAX_JOURNAL_BYTES = 64 MiB`,
  `MAX_LINE_BYTES = 256 KiB`, `MAX_JOURNAL_LINES = 250,000`) plus TOCTOU
  streamed-byte and caller-specified limits while preserving symlink/regular-file
  checks, nonblocking lock contention, and `TaskWorkspace::Limits` presentation
  caps when explicitly passed by `TaskWorkspace::Builder`.
- Added unit coverage in `test/unit/task_projection/reader_test.rb` and
  `test/unit/review_budget_test.rb` for >1 MiB / >2,000-event journals, hard
  byte/line/count bounds, incremental early-stop reads, TOCTOU growth, and
  symlink/lock fail-closed behavior.
- Pages: [[modules/conditions]].
