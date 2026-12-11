# 2026-12-11 — Validate candidate claim IDs at producer admission and self-heal poisoned unfinalized candidates

- Added `Hive::Artifacts::OutcomeEvidence::CandidateClaimError < StoreError`
  and `Hive::Artifacts::OutcomeEvidence::Contract.validate_evidence_claims!`
  (reused by `Contract.review!`, `Store#retain_candidate!`,
  `Store#record_candidate!`, `Store#purge_unfinalized_candidates!`,
  `Store#pending_candidate`, and `Stages::Artifacts.validate_producer_candidate!`)
  so every candidate entry must be nonempty, reference only `requirement.claims`
  IDs (never `requirement.exclusions` or unlisted IDs), and on targeted
  recapture target only claims requested for revision.
- Wired `validate_producer_candidate!` into the `run_producer!` admission block
  in `lib/hive/stages/artifacts.rb` before mailbox drain and candidate
  retention so unknown/exclusion claim IDs, empty evidence, or non-revision
  recapture targets trigger the bounded `repair_json` turn with explicit
  invalid, exclusion, and allowed-ID guidance instead of persisting an
  unreviewable `candidate.json` and burning a full semantic review.
- Updated `Store#purge_unfinalized_candidates!` and `Store#pending_candidate`
  in `lib/hive/artifacts/outcome_evidence/store.rb` to keep all custody,
  symlink, schema, digest, containment, and canonicality checks fail-closed
  while discarding/ignoring custody-intact unfinalized candidates that fail
  `CandidateClaimError` (without touching finalized attempts), breaking the
  infinite retry deadlock on pre-fix poisoned candidates with zero manual
  `.hive-state` edits.
- Updated `templates/artifacts_producer_prompt.md.erb` to explicitly require
  `evidence[].claims` to contain only `requirement.claims` IDs and never
  `requirement.exclusions`, updated `wiki/stages/artifacts.md`, and added unit
  and end-to-end regression tests in
  `test/unit/artifacts/outcome_evidence/contract_test.rb`,
  `test/unit/artifacts/outcome_evidence/store_test.rb`, and
  `test/unit/stages/artifacts_test.rb`.
- Pages: [[stages/artifacts]].
