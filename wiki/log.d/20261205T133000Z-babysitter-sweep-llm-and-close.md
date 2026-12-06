# 2026-12-05 — Babysitter read-only LLM sweep review & 9-gate guarded auto-close

- Added `Hive::Babysitter::SweepLlmEvaluator`
  (`lib/hive/babysitter/sweep_llm_evaluator.rb`) and
  `templates/babysitter_sweep_eval_prompt.md.erb` for optional, strictly
  read-only LLM PR sweep review (gated behind `babysitter.sweep.llm_eval: true`,
  default `false`, capped by `max_llm_evals_per_sweep`). Enforces
  `DryRunEnv.with_env`, `Hive::ArtifactFirewall::AgentCustody`,
  `user_supplied_tag`, native `read-only` tool scoping,
  `isolate_environment: true`, `pin_git_config: false`, and strict closed-JSON
  schema validation even when `sweep.dry_run: false`. Keeps all operational,
  provider, quota, custody, and schema errors strictly local (`sweep-llm`
  events and logs, zero PR comments or labels) and enforces a deterministic
  safety floor (`merge_result` can raise severity but never downgrades blockers
  or fabricates `deterministic_proof`).
- Added `Hive::Babysitter::SweepCloseGuard`
  (`lib/hive/babysitter/sweep_close_guard.rb`), `GhOps.close_pr` (strictly
  non-destructive, never passing `--delete-branch`), fail-closed
  `GhOps.pr_live_close_snapshot` (live PR metadata plus paginated issue
  comments, reviews, inline review comments, and commits with bot/`web-flow`
  classification and viewer status-card exclusion), `CommentCard.render_closed`
  (`⚫ Closed (<VERDICT>)` in-place status card with exact commit/archive proof),
  and `StateCorrelator#close_safety_audit`.
- Wired `SweepLlmEvaluator` and `SweepCloseGuard` into
  `Hive::Babysitter::SweepPass` (`lib/hive/babysitter/sweep_pass.rb`) and added
  `sweep-llm` to `Hive::Babysitter::Events::ACTIONS`
  (`lib/hive/babysitter/events.rb`).
- Added comprehensive unit, integration, and `dry_run_security_matrix_test.rb`
  coverage across all 9 auto-close gates and the hermetic LLM read-only
  boundary.
- See [[modules/babysitter]], [[commands/babysit]], and [[modules/config]].
