# 2026-12-03 — Babysitter visual single-comment status card and recovery updates

- Added `Hive::Babysitter::CommentCard` (`lib/hive/babysitter/comment_card.rb`)
  rendering pure-GFM, offline/GHE-safe status cards with a two-marker contract
  (`<!-- hive-babysitter:status v=1 -->` top anchor and bottom
  `<!-- hive-babysitter:meta head=... verdict=... mode=<repair|sweep> content_hash=... updated_at=... -->`).
  Supports repair escalation (`NEEDS_POLISH`), fork PR explanation, rebase
  conflict explanation, recovered/resolved (`READY_TO_MERGE`), and generic
  sweep cards (`render_sweep`), with `Hive::SecretPatterns.redact`,
  `<!--`/`-->` and triple-backtick neutralization, 2 KiB diagnostic tail
  clipping, and a hard 16 KiB body cap.
- Upgraded `Hive::Babysitter::GhOps` (`lib/hive/babysitter/gh_ops.rb`) with
  fail-closed `viewer_login` (per-tick host cache), paginated viewer-owned
  `find_status_comment` (anti-spoofing, >100-comment pagination, legacy
  `<!-- hive-babysitter:give-up:` in-place upgrade), `0600` tempfile-backed
  `upsert_pr_comment` (`-F body=@<path>` instead of `--body` argv, zero-write
  `content_hash` no-op skip), and 404-tolerant `remove_label`.
- Updated `Hive::Babysitter::PrFixer`, `Events`, and `ProjectTick` so give-up,
  fork PR, and rebase-conflict explanations share one in-place card, repeat
  `rebase_conflict` ticks for the same `headRefOid` skip redundant worktree
  materialization/rebase churn, recovered green PRs gate lookup on
  `babysitter/needs-human` or unresolved local `events.jsonl` history (making
  zero comment/label API calls on healthy untouched PRs) and edit repair-owned
  or legacy cards in place to `READY_TO_MERGE` without clobbering `mode=sweep`
  cards while preserving `#1698` operational-error silence.
- Fixed `Hive::Gh.failing_jobs_from_rollup` to share
  `Hive::Gh::FAILING_CHECK_CONCLUSIONS` (`ACTION_REQUIRED` and
  `STARTUP_FAILURE` included alongside `FAILURE`/`TIMED_OUT`/`CANCELLED`).
- See [[modules/babysitter]] and [[commands/babysit]].
