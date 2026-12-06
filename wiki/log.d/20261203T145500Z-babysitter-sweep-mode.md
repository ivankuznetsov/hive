# 2026-12-03 — Babysitter deterministic conservative PR sweep mode (dry-run default)

- Extended `Hive::Babysitter::Interval.parse` (`lib/hive/babysitter/interval.rb`)
  to accept day durations (`\d+d`) alongside `s`/`m`/`h` with custom error labels,
  and added strict closed-schema `babysitter.sweep` + `babysitter.sweep.auto_close`
  defaults and validators to `Hive::Config` (`lib/hive/config.rb`) with safe
  defaults (`enabled: false`, `dry_run: true`, `llm_eval: false`,
  `post_ready_cards: false`, `auto_close.enabled: false`).
- Extended `Hive::Babysitter::Events` with sweep actions (`sweep-eval`,
  `sweep-card`, `sweep-close-propose`, `sweep-close`) and verdict outcomes
  (`ready_to_merge`, `needs_polish`, `superseded`, `needs_redesign`,
  `unsafe_dep`, `stale_wait`, `close_blocked`). Extended `Hive::Gh.list_open_prs`
  JSON fields (`headRefOid`, `title`, `createdAt`, `mergeable`,
  `reviewDecision`, `additions`, `deletions`, `changedFiles`) and added
  `Hive::Gh.pr_changed_files`.
- Added `Hive::Babysitter::StateCorrelator`
  (`lib/hive/babysitter/state_correlator.rb`) to correlate open PRs against
  `.hive-state/stages/*/*` (`worktree.yml`, strict frontmatter, `TaskMeta`,
  `Markers.current`, `9-done/closure.json`), surfacing `hive task <slug>`
  recovery hints for stalled `6-review` tasks while applying PR #1696's
  fail-closed `borrowed_pr?` ownership rule.
- Added `Hive::Babysitter::SweepEvaluator`
  (`lib/hive/babysitter/sweep_evaluator.rb`) implementing deterministic
  6-verdict evaluation (`UNSAFE_DEP` > `SUPERSEDED` > `NEEDS_REDESIGN` >
  `NEEDS_POLISH` > `STALE_WAIT` > `READY_TO_MERGE`) using read-only git proof
  (`git cherry` / `git merge-tree --write-tree`), workflow trigger blind-spot
  inspection, sensitive-path glob matching, bot supply-chain checks, and missing
  required-check detection — with zero LLM spend and zero `gh pr close` calls.
- Added `Hive::Babysitter::SweepPass` (`lib/hive/babysitter/sweep_pass.rb`),
  wired low-frequency cadence sweeps into `ProjectTick.run`, added the
  `UNSAFE_DEP` `auto_rebase` guard in `PrFixer`, and added the
  `hive babysit sweep PROJECT [--dry-run] [--json]` CLI subcommand.
- See [[modules/babysitter]], [[commands/babysit]], and [[modules/config]].
