# 2026-12-10 — Exclude transient `reviews/ci-error-NN.md` logs from `ReviewBudget` evidence

- Excluded transient Hive-emitted CI error logs (`/\Aci-error-\d{2,}\.md\z/`,
  written by `Hive::Stages::Review.write_ci_error` on `ci_unrunnable` /
  timeout failures) from `Hive::ReviewBudget#artifact_digests` and legacy
  artifact binding checks (`check_bound_artifacts!`, `check_observation_binding!`)
  so a resumed granted pass that hits a CI timeout does not falsely fail
  recovery with `review_grant_evidence_changed`.
- Added `ci-error-` to `Hive::Stages::Review::ORCHESTRATOR_OWNED_PREFIXES` so
  `reviews/ci-error-NN.md` is never treated as a reviewer file and no reviewer
  config can use `output_basename: "ci-error"` to bypass tamper detection.
- All reviewer reports, `escalations-NN.md`, `fix-guardrail-NN.md`,
  `fix-success-NN.md`, `errors-NN.md`, `browser-blocked-NN.md`, and lookalike
  filenames remain strictly bound and fail closed on tampering.
- Pages: [[commands/review-grant]].
