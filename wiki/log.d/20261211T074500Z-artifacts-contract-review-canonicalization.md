# 2026-12-11 — Canonicalize outcome-evidence reviews before attempt append and allow supporting multi-surface proof

- Updated `Hive::Stages::Artifacts.run_outcome_evidence!` to canonicalize the
  independent reviewer output through `Hive::Artifacts::OutcomeEvidence::Contract.review!`
  before deriving attempt `status` and `diagnostic` and before calling
  `store.append_attempt!`. Any controller downgrade (such as a reviewer
  `"accepted"` verdict on a claim lacking its required `proof_kind`) now
  records a durable `"revise"` attempt with controller recapture guidance
  instead of raising `StoreError` (`"attempt status contradicts the independent semantic review"`).
- Updated `Hive::Artifacts::OutcomeEvidence::Contract.review!` to gate the
  `wrong_kind` downgrade on `covered[target_id].zero?` (and `.strip` the
  bounded controller guidance for strict canonical idempotence). Claims that
  already have admitted proof of their required `proof_kind` (`covered > 0`)
  may also carry supporting admitted entries of another kind (such as
  `terminal` CLI/API transcripts alongside required `video` proof on a
  multi-surface claim), while claims lacking their required `proof_kind`
  (`covered == 0`) still fail closed and downgrade `"accepted"` to `"revise"`.
- Aligned `templates/artifacts_producer_prompt.md.erb` and
  `wiki/stages/artifacts.md`, and added unit and end-to-end stage regression
  tests in `test/unit/artifacts/outcome_evidence/contract_test.rb` and
  `test/unit/stages/artifacts_test.rb`.
- Pages: [[stages/artifacts]].
