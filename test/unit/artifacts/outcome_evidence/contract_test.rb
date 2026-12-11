require "test_helper"
require "hive/artifacts/outcome_evidence/contract"

class OutcomeEvidenceContractTest < Minitest::Test
  Contract = Hive::Artifacts::OutcomeEvidence::Contract

  def test_accepts_bounded_outcome_claims_and_exclusions_with_full_path_traceability
    paths = (1..12).map { |number| "app/feature_#{number}.rb" }
    requirement = Contract.requirement!(
      implementation: { "changed_paths" => paths },
      claims: [
        claim("claim-flow", "A buyer can finish checkout and see the confirmation state.", "video", paths.first(5)),
        claim("claim-history", "The order history shows the completed purchase after checkout.", "screenshot", paths.slice(5, 4))
      ],
      exclusions: [
        exclusion("exclude-support", "Supporting test and refactor paths do not add another user outcome.", paths.last(3))
      ],
      inference: { "context_id" => "inference-1", "agent" => "claude" }
    )

    assert_equal %w[claim-flow claim-history], requirement.fetch("claims").map { |item| item.fetch("id") }
    assert_equal paths.sort, requirement.fetch("traceability").keys.sort
  end

  def test_rejects_fragmented_requirements_with_more_than_five_outcome_claims
    paths = (1..6).map { |number| "app/outcome_#{number}.rb" }
    claims = paths.each_with_index.map do |path, index|
      claim(
        "claim-outcome-#{index + 1}",
        "The user can observe outcome number #{index + 1} clearly.",
        "document", [ path ]
      )
    end

    error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(
        implementation: { "changed_paths" => paths }, claims: claims,
        exclusions: [], inference: { "context_id" => "inference-1", "agent" => "claude" }
      )
    end

    assert_match(/at most 5 claims/, error.message)
  end

  def test_rejects_missing_coverage_unsupported_exclusions_vague_claims_and_wrong_proof_kinds
    paths = %w[app/checkout.rb test/checkout_test.rb]
    base = {
      implementation: { "changed_paths" => paths },
      claims: [ claim("claim-flow", "A buyer can finish checkout and see confirmation.", "video", [ paths.first ]) ],
      exclusions: [ exclusion("exclude-tests", "The regression test supports the checkout outcome without adding one.", [ paths.last ]) ],
      inference: { "context_id" => "inference-1", "agent" => "claude" }
    }

    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(**base.merge(exclusions: []))
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(**base.merge(claims: [ claim("claim-flow", "Works as expected.", "video", [ paths.first ]) ]))
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(**base.merge(claims: [ claim("claim-flow", "A buyer can finish checkout and see confirmation.", "archive", [ paths.first ]) ]))
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      bad = exclusion("exclude-tests", "The regression test supports the checkout outcome without adding one.", [ paths.last ])
      bad["reason"] = "Not relevant."
      Contract.requirement!(**base.merge(exclusions: [ bad ]))
    end
  end

  def test_acceptance_requires_distinct_contexts_complete_claim_proof_and_review_scope_hashes
    requirement = Contract.requirement!(
      implementation: { "changed_paths" => %w[app/checkout.rb] },
      claims: [ claim("claim-flow", "A buyer can finish checkout and see confirmation.", "video", %w[app/checkout.rb]) ],
      exclusions: [],
      inference: { "context_id" => "inference-1", "agent" => "claude" }
    )
    evidence = [
      {
        "kind" => "video", "claims" => [ "claim-flow" ],
        "representations" => [
          { "sha256" => "a" * 64 }, { "sha256" => "b" * 64 }
        ]
      }
    ]
    producer = { "context_id" => "producer-1", "agent" => "claude" }
    reviewer = { "context_id" => "reviewer-1", "agent" => "claude" }
    output = {
      "review_scope_hashes" => [ "a" * 64, "b" * 64 ],
      "verdicts" => [
        { "target_id" => "claim-flow", "verdict" => "accepted", "reason" => "The temporal recording shows the checkout transition and confirmation." }
      ]
    }

    canonical = Contract.review!(
      requirement: requirement, evidence: evidence,
      producer: producer, reviewer: reviewer, output: output
    )
    assert canonical.fetch("accepted")
    assert_equal "accepted", canonical.fetch("status")

    revising = Contract.review!(
      requirement: requirement, evidence: evidence,
      producer: producer, reviewer: reviewer,
      output: output.merge(
        "verdicts" => [
          {
            "target_id" => "claim-flow", "verdict" => "revise",
            "reason" => "The recording does not show the final confirmation state clearly enough."
          }
        ]
      )
    )
    refute revising.fetch("accepted")
    assert_equal "revise", revising.fetch("status")

    blocked = Contract.review!(
      requirement: requirement, evidence: evidence,
      producer: producer, reviewer: reviewer,
      output: output.merge(
        "verdicts" => [
          {
            "target_id" => "claim-flow", "verdict" => "blocked",
            "reason" => "The required environment cannot render the checkout state without operator access."
          }
        ]
      )
    )
    assert_equal "blocked", blocked.fetch("status")

    rework = Contract.review!(
      requirement: requirement, evidence: evidence,
      producer: producer, reviewer: reviewer,
      output: output.merge(
        "verdicts" => [
          {
            "target_id" => "claim-flow", "verdict" => "rework",
            "reason" => "The implementation obscures the confirmation state and needs a source change."
          }
        ]
      )
    )
    refute rework.fetch("accepted")
    assert_equal "rework", rework.fetch("status")

    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.review!(
        requirement: requirement, evidence: evidence,
        producer: producer, reviewer: reviewer,
        output: output.merge(
          "verdicts" => [
            {
              "target_id" => "claim-flow", "verdict" => "rejected",
              "reason" => "This legacy verdict must not silently become a revision."
            }
          ]
        )
      )
    end

    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.review!(requirement: requirement, evidence: evidence, producer: producer,
                       reviewer: producer, output: output)
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.review!(requirement: requirement, evidence: evidence, producer: producer,
                       reviewer: reviewer, output: output.merge("review_scope_hashes" => [ "a" * 64 ]))
    end
  end

  def test_missing_claim_proof_can_be_durably_revised_but_never_accepted
    paths = %w[app/checkout.rb app/receipt.rb]
    requirement = Contract.requirement!(
      implementation: { "changed_paths" => paths },
      claims: [
        claim("claim-flow", "A buyer can finish checkout and see confirmation.", "document", [ paths.first ]),
        claim("claim-receipt", "The completed purchase retains its visible receipt details.", "document", [ paths.last ])
      ],
      exclusions: [],
      inference: { "context_id" => "inference-1", "agent" => "claude" }
    )
    evidence = [
      {
        "kind" => "document", "claims" => [ "claim-flow" ],
        "representations" => [ { "sha256" => "a" * 64 }, { "sha256" => "b" * 64 } ]
      }
    ]
    actors = {
      producer: { "context_id" => "producer-1", "agent" => "claude" },
      reviewer: { "context_id" => "reviewer-1", "agent" => "claude" }
    }
    output = {
      "review_scope_hashes" => [ "a" * 64, "b" * 64 ],
      "verdicts" => [
        {
          "target_id" => "claim-flow", "verdict" => "accepted",
          "reason" => "The retained document directly demonstrates the completed checkout state."
        },
        {
          "target_id" => "claim-receipt", "verdict" => "revise",
          "reason" => "No admitted representation demonstrates the completed receipt details yet."
        }
      ]
    }

    review = Contract.review!(
      requirement: requirement, evidence: evidence, **actors, output: output
    )
    assert_equal "revise", review.fetch("status")

    output.fetch("verdicts").last["verdict"] = "accepted"
    error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.review!(
        requirement: requirement, evidence: evidence, **actors, output: output
      )
    end
    assert_match(/cannot accept a claim without admitted proof/, error.message)
  end

  def test_wrong_proof_kind_can_be_durably_revised_but_never_accepted
    requirement = Contract.requirement!(
      implementation: { "changed_paths" => %w[app/checkout.rb] },
      claims: [
        claim(
          "claim-flow", "A buyer can finish checkout and see confirmation.",
          "video", %w[app/checkout.rb]
        )
      ],
      exclusions: [],
      inference: { "context_id" => "inference-1", "agent" => "claude" }
    )
    evidence = [
      {
        "kind" => "screenshot", "claims" => [ "claim-flow" ],
        "representations" => [ { "sha256" => "a" * 64 } ]
      }
    ]
    actors = {
      producer: { "context_id" => "producer-1", "agent" => "pi" },
      reviewer: { "context_id" => "reviewer-1", "agent" => "pi" }
    }
    output = {
      "review_scope_hashes" => [ "a" * 64 ],
      "verdicts" => [
        {
          "target_id" => "claim-flow", "verdict" => "revise",
          "reason" => "The screenshot cannot prove the required temporal checkout transition."
        }
      ]
    }

    review = Contract.review!(
      requirement: requirement, evidence: evidence, **actors, output: output
    )
    assert_equal "revise", review.fetch("status")

    # An accepted verdict on wrong-kind proof is downgraded to revise with
    # guidance, so the round is recorded and the next producer recaptures.
    output.fetch("verdicts").first["verdict"] = "accepted"
    downgraded = Contract.review!(
      requirement: requirement, evidence: evidence, **actors, output: output
    )
    assert_equal "revise", downgraded.fetch("status")
    refute downgraded.fetch("accepted")
    verdict = downgraded.fetch("verdicts").first
    assert_equal "revise", verdict.fetch("verdict")
    assert_match(/requires video proof, but the evidence supplied screenshot/, verdict.fetch("reason"))

    output.fetch("verdicts").first["verdict"] = "rework"
    kept = Contract.review!(
      requirement: requirement, evidence: evidence, **actors, output: output
    )
    assert_equal "rework", kept.fetch("status")
  end

  def test_supporting_admitted_entries_remain_accepted_when_required_proof_kind_is_covered
    paths = %w[app/checkout.rb app/status.rb test/checkout_test.rb]
    requirement = Contract.requirement!(
      implementation: { "changed_paths" => paths },
      claims: [
        claim("claim-flow", "A buyer can finish checkout and see confirmation.", "video", [ paths[0] ]),
        claim("claim-status", "Status read-back exposes the completed checkout state.", "video", [ paths[1] ])
      ],
      exclusions: [
        exclusion("exclude-tests", "Supporting test helpers add no separate user surface.", [ paths[2] ])
      ],
      inference: { "context_id" => "inference-1", "agent" => "codex" }
    )
    actors = {
      producer: { "context_id" => "producer-1", "agent" => "codex" },
      reviewer: { "context_id" => "reviewer-1", "agent" => "codex" }
    }
    video_flow = {
      "kind" => "video", "claims" => [ "claim-flow" ],
      "representations" => [ { "sha256" => "a" * 64 }, { "sha256" => "b" * 64 } ]
    }
    terminal_flow = {
      "kind" => "terminal", "claims" => [ "claim-flow" ],
      "representations" => [ { "sha256" => "c" * 64 }, { "sha256" => "d" * 64 } ]
    }
    video_status = {
      "kind" => "video", "claims" => [ "claim-status" ],
      "representations" => [ { "sha256" => "e" * 64 }, { "sha256" => "f" * 64 } ]
    }
    terminal_status = {
      "kind" => "terminal", "claims" => [ "claim-status" ],
      "representations" => [ { "sha256" => "1" * 64 }, { "sha256" => "2" * 64 } ]
    }
    screenshot_status = {
      "kind" => "screenshot", "claims" => [ "claim-status" ],
      "representations" => [ { "sha256" => "3" * 64 } ]
    }
    accepted_verdicts = [
      {
        "target_id" => "claim-flow", "verdict" => "accepted",
        "reason" => "The video and supporting terminal transcript verify the checkout flow."
      },
      {
        "target_id" => "claim-status", "verdict" => "accepted",
        "reason" => "The video and supporting terminal read-back confirm the status state."
      },
      {
        "target_id" => "exclude-tests", "verdict" => "accepted",
        "reason" => "The exclusion covers only supporting test helper changes."
      }
    ]

    # Required video plus supporting terminal stays accepted regardless of entry order.
    [
      [ video_flow, terminal_flow, video_status, terminal_status ],
      [ terminal_flow, video_flow, terminal_status, video_status ]
    ].each do |entries|
      hashes = entries.flat_map { |entry| entry.fetch("representations").map { |rep| rep.fetch("sha256") } }
      review = Contract.review!(
        requirement: requirement, evidence: entries, **actors,
        output: { "review_scope_hashes" => hashes, "verdicts" => accepted_verdicts }
      )
      assert review.fetch("accepted")
      assert_equal "accepted", review.fetch("status")
      assert_equal %w[accepted accepted accepted], review.fetch("verdicts").map { |item| item.fetch("verdict") }
    end

    # When one claim has required video + supporting terminal (covered > 0) and
    # another video claim supplies only terminal/screenshot (covered == 0), only
    # the uncovered claim is downgraded to revise.
    [
      [ video_flow, terminal_flow, terminal_status ],
      [ video_flow, terminal_flow, screenshot_status, terminal_status ]
    ].each do |entries|
      hashes = entries.flat_map { |entry| entry.fetch("representations").map { |rep| rep.fetch("sha256") } }
      review = Contract.review!(
        requirement: requirement, evidence: entries, **actors,
        output: { "review_scope_hashes" => hashes, "verdicts" => accepted_verdicts }
      )
      refute review.fetch("accepted")
      assert_equal "revise", review.fetch("status")
      by_target = review.fetch("verdicts").to_h { |item| [ item.fetch("target_id"), item ] }
      assert_equal "accepted", by_target.fetch("claim-flow").fetch("verdict")
      assert_equal "accepted", by_target.fetch("exclude-tests").fetch("verdict")
      assert_equal "revise", by_target.fetch("claim-status").fetch("verdict")
      assert_match(/requires video proof, but the evidence supplied/, by_target.fetch("claim-status").fetch("reason"))

      # Canonicalizing an already-downgraded review is strictly idempotent.
      replayed = Contract.review!(
        requirement: requirement, evidence: entries, **actors,
        output: review.slice("review_scope_hashes", "verdicts")
      )
      assert_equal review, replayed
    end

    # A long reviewer reason sliced onto trailing whitespace at MAX_STATEMENT_BYTES
    # still canonicalizes idempotently on replay.
    prefix = "Controller: this claim requires video proof, but the evidence " \
             "supplied terminal; recapture it as video. Reviewer note: "
    pad = "a" * (Contract::MAX_STATEMENT_BYTES - prefix.bytesize - 1)
    boundary_verdicts = accepted_verdicts.map do |item|
      item.fetch("target_id") == "claim-status" ? item.merge("reason" => "#{pad} extra words here") : item
    end
    entries = [ video_flow, terminal_status ]
    hashes = entries.flat_map { |entry| entry.fetch("representations").map { |rep| rep.fetch("sha256") } }
    downgraded = Contract.review!(
      requirement: requirement, evidence: entries, **actors,
      output: { "review_scope_hashes" => hashes, "verdicts" => boundary_verdicts }
    )
    assert_equal downgraded, Contract.review!(
      requirement: requirement, evidence: entries, **actors,
      output: downgraded.slice("review_scope_hashes", "verdicts")
    )
  end

  def test_rejects_secret_shaped_semantic_claims_exclusions_and_verdicts
    secret = "ghp_#{"aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"}"
    input = {
      implementation: { "changed_paths" => %w[app/checkout.rb] },
      claims: [
        claim(
          "claim-flow", "A buyer sees #{secret} after completing checkout.",
          "document", %w[app/checkout.rb]
        )
      ],
      exclusions: [],
      inference: { "context_id" => "inference-1", "agent" => "claude" }
    }
    error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(**input)
    end
    assert_match(/secret-shaped/, error.message)
    refute_includes error.message, "abcdefghijklmnopqrstuvwxyz"

    requirement = Contract.requirement!(
      **input.merge(
        claims: [
          claim(
            "claim-flow", "A buyer sees confirmation after completing checkout.",
            "document", %w[app/checkout.rb]
          )
        ]
      )
    )
    evidence = [
      {
        "kind" => "document", "claims" => [ "claim-flow" ],
        "representations" => [ { "sha256" => "a" * 64 }, { "sha256" => "b" * 64 } ]
      }
    ]
    error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.review!(
        requirement: requirement, evidence: evidence,
        producer: { "context_id" => "producer-1", "agent" => "claude" },
        reviewer: { "context_id" => "reviewer-1", "agent" => "claude" },
        output: {
          "review_scope_hashes" => [ "a" * 64, "b" * 64 ],
          "verdicts" => [
            {
              "target_id" => "claim-flow", "verdict" => "accepted",
              "reason" => "The proof exposes #{secret} in its completed state."
            }
          ]
        }
      )
    end
    assert_match(/secret-shaped/, error.message)
    refute_includes error.message, "abcdefghijklmnopqrstuvwxyz"
  end

  def test_rejects_malformed_requirements_actor_identities_and_review_outputs
    paths = %w[app/checkout.rb]
    valid_claim = claim(
      "claim-flow", "A buyer can finish checkout and see confirmation.",
      "video", paths
    )
    inference = { "context_id" => "inference-1", "agent" => "claude" }

    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(
        implementation: {}, claims: [ valid_claim ], exclusions: [], inference: inference
      )
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(
        implementation: { "changed_paths" => paths },
        claims: [ valid_claim.except("statement") ], exclusions: [], inference: inference
      )
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(
        implementation: { "changed_paths" => paths },
        claims: [ valid_claim.merge("changed_paths" => paths * 2) ],
        exclusions: [], inference: inference
      )
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(
        implementation: { "changed_paths" => paths }, claims: [ valid_claim ],
        exclusions: [], inference: { "context_id" => "inference-1" }
      )
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.requirement!(
        implementation: { "changed_paths" => paths }, claims: [ valid_claim ],
        exclusions: [], inference: inference.merge("model" => "\n")
      )
    end

    requirement = Contract.requirement!(
      implementation: { "changed_paths" => paths }, claims: [ valid_claim ],
      exclusions: [], inference: inference
    )
    producer = { "context_id" => "producer-1", "agent" => "claude" }
    reviewer = { "context_id" => "reviewer-1", "agent" => "claude" }
    evidence = [
      {
        "kind" => "video", "claims" => [ "claim-flow" ],
        "representations" => [ { "sha256" => "a" * 64 }, { "sha256" => "b" * 64 } ]
      }
    ]
    output = {
      "review_scope_hashes" => [ "a" * 64, "b" * 64 ],
      "verdicts" => [
        {
          "target_id" => "claim-flow", "verdict" => "accepted",
          "reason" => "The temporal proof shows checkout reaching confirmation successfully."
        }
      ]
    }

    wrong_kind = Contract.review!(
      requirement: requirement,
      evidence: [ evidence.first.merge("kind" => "screenshot") ],
      producer: producer, reviewer: reviewer, output: output
    )
    assert_equal "revise", wrong_kind.fetch("status"), "wrong-kind proof can never be accepted"
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.review!(
        requirement: requirement, evidence: evidence,
        producer: producer, reviewer: reviewer, output: output.merge("verdicts" => [])
      )
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.review!(
        requirement: requirement, evidence: evidence,
        producer: producer, reviewer: reviewer, output: output.except("review_scope_hashes")
      )
    end
    assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.review!(
        requirement: requirement, evidence: evidence,
        producer: producer, reviewer: reviewer,
        output: output.merge("verdicts" => [ output.fetch("verdicts").first.except("reason") ])
      )
    end
  end

  def test_verdicts_validate_without_persisting_so_a_reviewer_can_be_repaired
    contract = Hive::Artifacts::OutcomeEvidence::Contract
    bounded = {
      "verdicts" => [
        {
          "target_id" => "claim-flow", "verdict" => "accepted",
          "reason" => "The retained document proves the requested flow."
        }
      ]
    }

    verdicts = contract.verdicts!(bounded)
    assert_equal 1, verdicts.length
    assert_equal "claim-flow", verdicts.first.fetch("target_id")

    # 1500 bytes, past the 1024-byte statement cap.
    overlong = {
      "verdicts" => [
        {
          "target_id" => "claim-flow", "verdict" => "accepted",
          "reason" => "word " * 300
        }
      ]
    }

    error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      contract.verdicts!(overlong)
    end
    assert_match(/review verdict reason must be a meaningful bounded explanation/, error.message)

    missing = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      contract.verdicts!({})
    end
    assert_equal "review output is missing verdicts", missing.message
  end

  def test_validate_evidence_claims_rejects_unknown_exclusions_missing_claims_and_non_revision_targets
    paths = %w[app/checkout.rb test/checkout_test.rb]
    requirement = Contract.requirement!(
      implementation: { "changed_paths" => paths },
      claims: [
        claim("claim-flow", "A buyer can finish checkout and see confirmation.", "document", [ paths.first ]),
        claim("claim-receipt", "The completed purchase retains its visible receipt details.", "document", [ paths.first ])
      ],
      exclusions: [
        exclusion("exclude-tests", "The regression test supports the checkout outcome without adding one.", [ paths.last ])
      ],
      inference: { "context_id" => "inference-1", "agent" => "codex" }
    )

    assert_nil Contract.validate_evidence_claims!(
      requirement: requirement,
      evidence: [ { "kind" => "document", "claims" => [ "claim-flow" ] } ]
    )
    assert_nil Contract.validate_evidence_claims!(
      requirement: requirement,
      evidence: [ { "kind" => "document", "claims" => [ "claim-flow" ] } ],
      revision_targets: [ "claim-flow" ]
    )

    exclusion_error = assert_raises(Hive::Artifacts::OutcomeEvidence::CandidateClaimError) do
      Contract.validate_evidence_claims!(
        requirement: requirement,
        evidence: [
          { "kind" => "document", "claims" => %w[claim-flow exclude-tests] },
          { "kind" => "document", "claims" => %w[ghost-claim] }
        ]
      )
    end
    assert_kind_of Hive::Artifacts::OutcomeEvidence::StoreError, exclusion_error
    assert_includes exclusion_error.message, '"exclude-tests", "ghost-claim"'
    assert_includes exclusion_error.message, 'requirement.exclusions IDs ("exclude-tests") must not appear in evidence[].claims'
    assert_includes exclusion_error.message, 'allowed requirement.claims IDs: "claim-flow", "claim-receipt"'

    unknown_only = assert_raises(Hive::Artifacts::OutcomeEvidence::CandidateClaimError) do
      Contract.validate_evidence_claims!(
        requirement: requirement,
        evidence: [ { "kind" => "document", "claims" => [ "ghost-claim" ] } ]
      )
    end
    assert_includes unknown_only.message, '"ghost-claim"'
    refute_includes unknown_only.message, "requirement.exclusions"
    assert_includes unknown_only.message, 'allowed requirement.claims IDs: "claim-flow", "claim-receipt"'

    recapture_error = assert_raises(Hive::Artifacts::OutcomeEvidence::CandidateClaimError) do
      Contract.validate_evidence_claims!(
        requirement: requirement,
        evidence: [ { "kind" => "document", "claims" => %w[claim-flow claim-receipt] } ],
        revision_targets: [ "claim-flow" ]
      )
    end
    assert_includes recapture_error.message, 'unexpected "claim-receipt"'
    assert_includes recapture_error.message, 'allowed revision targets: "claim-flow"'

    empty_recapture = assert_raises(Hive::Artifacts::OutcomeEvidence::CandidateClaimError) do
      Contract.validate_evidence_claims!(
        requirement: requirement,
        evidence: [ { "kind" => "document", "claims" => [] } ],
        revision_targets: [ "claim-flow" ]
      )
    end
    assert_equal "targeted recapture may replace only claims requested for revision", empty_recapture.message

    missing_claims = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
      Contract.validate_evidence_claims!(requirement: requirement, evidence: [ { "kind" => "document" } ])
    end
    assert_equal "outcome evidence is missing claims", missing_claims.message

    review_error = assert_raises(Hive::Artifacts::OutcomeEvidence::CandidateClaimError) do
      Contract.review!(
        requirement: requirement,
        evidence: [
          {
            "kind" => "document", "claims" => [ "exclude-tests" ],
            "representations" => [ { "sha256" => "a" * 64 } ]
          }
        ],
        producer: { "context_id" => "producer-1", "agent" => "codex" },
        reviewer: { "context_id" => "reviewer-1", "agent" => "codex" },
        output: { "review_scope_hashes" => [ "a" * 64 ], "verdicts" => [] }
      )
    end
    assert_includes review_error.message, '"exclude-tests"'
  end

  private

  def claim(id, statement, proof_kind, paths)
    { "id" => id, "statement" => statement, "proof_kind" => proof_kind, "changed_paths" => paths }
  end

  def exclusion(id, statement, paths)
    {
      "id" => id, "statement" => statement, "changed_paths" => paths,
      "reason" => "These paths only support the named outcomes and require no separate proof."
    }
  end
end
