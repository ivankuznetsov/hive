require "test_helper"
require "json"
require "shellwords"
require "hive/config"
require "hive/markers"
require "hive/stages/artifacts"
require "hive/task"
require "hive/task_action"
require "hive/task_journal"

class StagesArtifactsTest < Minitest::Test
  include HiveTestHelper

  def test_best_effort_capture_failure_completes_without_claiming_accepted_evidence
    Dir.mktmpdir("hive-artifacts-best-effort") do |dir|
      task = make_artifacts_task(dir)
      File.write(task.state_file, "Existing evidence notes\n")
      calls = 0
      collector = lambda do |*_|
        calls += 1
        raise Hive::Artifacts::OutcomeEvidence::StoreError, "screenshot has no matching controller capture receipt"
      end
      with_replaced_singleton_method(Hive::Stages::Artifacts, :run_outcome_evidence!, collector) do
        result = Hive::Stages::Artifacts.run!(task, { "verify" => { "mode" => "disabled" } })
        assert_equal :complete, result.fetch(:status)
        marker = Hive::Markers.current(task.state_file)
        assert_equal "unavailable", marker.attrs.fetch("evidence_status")
        assert_equal "outcome_evidence_invalid", marker.attrs.fetch("warning_reason")
        assert_includes marker.attrs.fetch("diagnostic"), "capture receipt"
        assert_includes File.read(task.state_file), "Existing evidence notes"
        assert_equal "ready_to_finalize", Hive::TaskAction.for(task, marker).key
        assert_equal :complete, Hive::Stages::Artifacts.run!(task, { "verify" => { "mode" => "disabled" } }).fetch(:status)
        assert_equal 1, calls
      end
    end
  end

  def test_best_effort_does_not_hide_source_integrity_failures_or_implementation_rework
    Dir.mktmpdir("hive-artifacts-best-effort") do |dir|
      task = make_artifacts_task(dir)
      [ Hive::Stages::Artifacts::IntegrityError,
        Hive::Artifacts::OutcomeEvidence::ResolutionError ].each do |error_class|
        with_replaced_singleton_method(Hive::Stages::Artifacts, :run_outcome_evidence!, ->(*_) { raise error_class, "source changed" }) do
          assert_equal :error, Hive::Stages::Artifacts.run!(task, { "verify" => { "mode" => "disabled" } }).fetch(:status)
          assert_equal "outcome_evidence_integrity_invalid", Hive::Markers.current(task.state_file).attrs.fetch("reason")
        end
      end
      %w[outcome_evidence_implementation_rework outcome_evidence_reworks_exhausted].each do |reason|
        rework = lambda do |*_|
          Hive::Markers.set(task.state_file, :error, reason: reason)
          { status: :error, commit: "rework" }
        end
        with_replaced_singleton_method(Hive::Stages::Artifacts, :run_outcome_evidence!, rework) do
          assert_equal :error, Hive::Stages::Artifacts.run!(task, { "verify" => { "mode" => "disabled" } }).fetch(:status)
        end
      end
    end
  end

  # After a reviewer sent the task back for implementation rework, the next
  # evidence round must be accepted: a malformed package cannot fall through
  # to best effort and skip the gate that caught real gaps.
  def test_best_effort_is_disabled_once_a_reviewer_rework_is_on_record
    Dir.mktmpdir("hive-artifacts-best-effort") do |dir|
      task = make_artifacts_task(dir)
      reworks = File.join(task.folder, "outcome-evidence", "reworks")
      FileUtils.mkdir_p(reworks)
      File.write(File.join(reworks, "rework-01.json"), "{}")
      invalid = ->(*_) { raise Hive::Artifacts::OutcomeEvidence::StoreError, "claim requires document proof, not terminal" }
      with_replaced_singleton_method(Hive::Stages::Artifacts, :run_outcome_evidence!, invalid) do
        assert_equal :error, Hive::Stages::Artifacts.run!(task, { "verify" => { "mode" => "disabled" } }).fetch(:status)
        marker = Hive::Markers.current(task.state_file)
        assert_equal :error, marker.name
        assert_equal "outcome_evidence_invalid", marker.attrs.fetch("reason")
        refute_equal "unavailable", marker.attrs["evidence_status"]
      end
    end
  end

  # Infrastructure limits still fall back to best effort after a rework; only
  # a malformed package is held back.
  def test_infrastructure_limits_keep_best_effort_after_a_reviewer_rework
    Dir.mktmpdir("hive-artifacts-best-effort") do |dir|
      task = make_artifacts_task(dir)
      reworks = File.join(task.folder, "outcome-evidence", "reworks")
      FileUtils.mkdir_p(reworks)
      File.write(File.join(reworks, "rework-01.json"), "{}")
      blocked = lambda do |*_|
        Hive::Markers.set(task.state_file, :error, reason: "outcome_evidence_capability_blocked")
        { status: :error, commit: "blocked" }
      end
      with_replaced_singleton_method(Hive::Stages::Artifacts, :run_outcome_evidence!, blocked) do
        assert_equal :complete, Hive::Stages::Artifacts.run!(task, { "verify" => { "mode" => "disabled" } }).fetch(:status)
        assert_equal "outcome_evidence_capability_blocked",
                     Hive::Markers.current(task.state_file).attrs.fetch("warning_reason")
      end
    end
  end

  def test_best_effort_continues_after_capture_quota_or_a_blocked_capture
    Dir.mktmpdir("hive-artifacts-best-effort") do |dir|
      %w[limits_reached outcome_evidence_capability_blocked outcome_evidence_recaptures_exhausted].each do |reason|
        task = make_artifacts_task(dir)
        File.write(task.state_file, "")
        failed = lambda do |*_|
          Hive::Markers.set(task.state_file, :error, reason: reason)
          { status: :error, commit: "error" }
        end
        with_replaced_singleton_method(Hive::Stages::Artifacts, :run_outcome_evidence!, failed) do
          assert_equal :complete, Hive::Stages::Artifacts.run!(task, { "verify" => { "mode" => "disabled" } }).fetch(:status)
          assert_equal reason, Hive::Markers.current(task.state_file).attrs.fetch("warning_reason")
        end
      end
    end
  end

  def test_controller_runs_three_distinct_roles_and_only_completes_after_publication
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      paths = [ "app/checkout.rb" ]
      identity = {
        "repository" => nil, "branch" => "demo", "implementation_base" => "a" * 40,
        "merge_base" => "a" * 40, "implementation_head" => "b" * 40,
        "changed_paths" => paths,
        "changed_paths_digest" => Digest::SHA256.hexdigest(paths.join("\0"))
      }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      calls = []
      published = []
      store = Object.new
      store.define_singleton_method(:accepted_for_identity?) { |_identity| false }
      store.define_singleton_method(:blocked_for_identity?) { |_identity| false }
      store.define_singleton_method(:requirement_for_identity) { |_identity| nil }
      store.define_singleton_method(:open_generation!) do |**input|
        {
          "generation" => "c" * 64, "claims" => input.fetch(:claims),
          "exclusions" => input.fetch(:exclusions), "inference" => input.fetch(:inference),
          "implementation" => input.fetch(:identity)
        }
      end
      store.define_singleton_method(:accepted?) { |generation:| false }
      store.define_singleton_method(:attempts) { |generation:| [] }
      store.define_singleton_method(:retain_candidate!) { |evidence:, **| evidence }
      store.define_singleton_method(:record_candidate!) { |**input| input }
      store.define_singleton_method(:append_attempt!) do |**input|
        calls << [ :append, input ]
        { "attempt_id" => input.fetch(:attempt_id) }
      end
      store.define_singleton_method(:publish_current!) do |generation:, attempt_id:|
        published << [ generation, attempt_id ]
        { "generation" => generation, "attempt_id" => attempt_id }
      end

      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, task:, writable_root: nil, **|
        calls << role
        case role
        when "inference"
          {
            actor: { "context_id" => "inference-1", "agent" => "claude" },
            output: {
              "claims" => [
                {
                  "id" => "claim-flow", "statement" => "A buyer can finish checkout and see confirmation.",
                  "proof_kind" => "document", "changed_paths" => paths
                }
              ],
              "exclusions" => []
            }
          }
        when "producer"
          relative = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
          {
            actor: { "context_id" => "producer-1", "agent" => "claude" },
            output: {
              "evidence" => [
                {
                  "kind" => "document", "claims" => [ "claim-flow" ],
                  "representations" => [
                    { "path" => "#{relative}/original.md", "sha256" => "d" * 64 },
                    { "path" => "#{relative}/review.txt", "sha256" => "e" * 64 }
                  ]
                }
              ]
            }
          }
        when "reviewer"
          {
            actor: { "context_id" => "reviewer-1", "agent" => "claude" },
            output: {
              "verdicts" => [
                {
                  "target_id" => "claim-flow", "verdict" => "accepted",
                  "reason" => "The retained document directly proves the checkout outcome."
                }
              ]
            }
          }
        end
      end

      result = Hive::Stages::Artifacts.run_outcome_evidence!(
        task, {}, identity_resolver: resolver, store: store
      )

      assert_equal({ commit: "artifacts_collected", status: :complete }, result)
      assert_equal %w[inference producer reviewer], calls.grep(String)
      appended = calls.find { |kind,| kind == :append }.last
      assert_equal [ "d" * 64, "e" * 64 ],
                   appended.dig(:review, "review_scope_hashes")
      assert_equal 1, published.length
      assert_equal :complete, Hive::Markers.current(task.state_file).name
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_reviewer_preflight_requires_actual_temporal_video_capability
    claims = [ { "proof_kind" => "video" } ]
    cfg = {
      "artifacts" => {
        "evidence" => {
          "reviewer" => {
            "capabilities" => {
              "proof_kinds" => %w[video], "temporal_video" => false
            }
          }
        }
      }
    }

    error = assert_raises(Hive::ConfigError) do
      Hive::Stages::Artifacts.preflight_reviewer!(cfg, claims)
    end
    assert_match(/retained temporal video/, error.message)
  end

  def test_invalid_inference_gets_one_fresh_bounded_repair_before_opening_generation
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = outcome_identity
      opens = []
      store = Object.new
      store.define_singleton_method(:open_generation!) do |**input|
        opens << input
        { "generation" => "c" * 64 }
      end
      calls = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, prompt:, **|
        calls << prompt
        number = calls.length
        statement = number == 1 ? "Works as expected." :
          "A buyer can finish checkout and see confirmation."
        {
          actor: { "context_id" => "inference-#{number}", "agent" => "claude" },
          output: {
            "claims" => [
              {
                "id" => "claim-flow", "statement" => statement,
                "proof_kind" => "document", "changed_paths" => [ "app/checkout.rb" ]
              }
            ],
            "exclusions" => []
          }
        }
      end

      requirement = Hive::Stages::Artifacts.infer_requirement!(
        task: task, cfg: {}, identity: identity, store: store, review_context: {}
      )

      assert_equal "c" * 64, requirement.fetch("generation")
      assert_equal 2, calls.length
      assert_includes calls.last, "claim statement must be a meaningful bounded explanation"
      assert_equal 1, opens.length
      assert_equal "inference-2", opens.first.dig(:inference, "context_id")
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_malformed_inference_gets_one_fresh_bounded_repair
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = outcome_identity
      prompts = []
      store = Object.new
      store.define_singleton_method(:open_generation!) do |**input|
        { "generation" => "c" * 64, "inference" => input.fetch(:inference) }
      end
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |prompt:, **|
        prompts << prompt
        if prompts.length == 1
          raise Hive::Stages::Artifacts::RoleOutputError,
                "inference output is invalid JSON: unexpected character: 'All' at line 1 column 1"
        end

        {
          actor: { "context_id" => "inference-2", "agent" => "pi" },
          output: {
            "claims" => [
              {
                "id" => "claim-flow",
                "statement" => "A buyer can finish checkout and see confirmation.",
                "proof_kind" => "document", "changed_paths" => [ "app/checkout.rb" ]
              }
            ],
            "exclusions" => []
          }
        }
      end

      requirement = Hive::Stages::Artifacts.infer_requirement!(
        task: task, cfg: {}, identity: identity, store: store, review_context: {}
      )

      assert_equal "c" * 64, requirement.fetch("generation")
      assert_equal 2, prompts.length
      assert_includes prompts.last, "inference output is invalid JSON"
      assert_includes prompts.last, '"previous_output": null'
      assert_equal "inference-2", requirement.dig("inference", "context_id")
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_empty_reviewer_output_gets_one_fresh_bounded_retry
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      prompts = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |prompt:, **|
        prompts << prompt
        if prompts.length == 1
          raise Hive::Stages::Artifacts::RoleOutputError,
                "reviewer output is missing or oversized"
        end

        {
          actor: { "context_id" => "reviewer-2", "agent" => "pi" },
          output: {
            "verdicts" => [
              {
                "target_id" => "claim-flow", "verdict" => "accepted",
                "reason" => "The retained document proves the requested flow."
              }
            ]
          }
        }
      end

      reviewer = Hive::Stages::Artifacts.run_reviewer!(
        task: task, cfg: {}, identity: outcome_identity,
        requirement: { "claims" => [], "exclusions" => [] }, evidence: [],
        review_context: {}
      )

      assert_equal "reviewer-2", reviewer.dig(:actor, "context_id")
      assert_equal 2, prompts.length
      assert_includes prompts.last, "reviewer output is missing or oversized"
      assert_includes prompts.last, "return the verdict JSON immediately"
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_rejected_producer_descriptor_gets_one_fresh_bounded_repair
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      writable_root = File.join(task.folder, "evidence")
      prompts = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |prompt:, **|
        prompts << prompt
        representation = {
          "role" => "original", "media_type" => "video/webm",
          "path" => "evidence/flow.webm"
        }
        representation["rendering"] = "temporal" if prompts.length == 1
        {
          actor: { "context_id" => "producer-#{prompts.length}", "agent" => "pi" },
          output: {
            "evidence" => [
              {
                "kind" => "video", "summary" => "The recording proves the flow.",
                "claims" => [ "claim-flow" ],
                "representations" => [ representation ]
              }
            ]
          }
        }
      end

      producer, retained = Hive::Stages::Artifacts.run_producer!(
        task: task, cfg: {}, identity: outcome_identity,
        prompt_values: {
          requirement_json: "{}", prior_evidence_json: "[]", revision_json: "[]",
          capture_tools_json: "{}", writable_root: writable_root,
          writable_relative_root: "evidence"
        },
        writable_root: writable_root, launch_environment: nil,
        producer_add_dirs: [], producer_permission_arguments: nil,
        producer_runtime_policy: nil
      ) do |candidate, _actor|
        representation = candidate.first.fetch("representations").first
        if representation.key?("rendering")
          raise Hive::Artifacts::OutcomeEvidence::StoreError,
                "producer outcome evidence representation contains unknown keys: rendering"
        end
        candidate
      end

      assert_equal "producer-2", producer.dig(:actor, "context_id")
      refute retained.first.fetch("representations").first.key?("rendering")
      assert_equal 2, prompts.length
      assert_includes prompts.last, "contains unknown keys: rendering"
      assert_includes prompts.last, '"rendering": "temporal"'
      assert_includes prompts.last, "Reuse successful controller-issued captures"
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_empty_producer_output_gets_one_fresh_bounded_repair
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      writable_root = File.join(task.folder, "evidence")
      FileUtils.mkdir_p(writable_root)
      capture = File.join(writable_root, "flow.webm")
      File.binwrite(capture, "captured-before-empty-output")
      prompts = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |prompt:, **|
        prompts << prompt
        if prompts.length == 1
          raise Hive::Stages::Artifacts::RoleOutputError,
                "producer output is missing or oversized"
        end

        {
          actor: { "context_id" => "producer-2", "agent" => "pi" },
          output: {
            "evidence" => [
              {
                "kind" => "video", "summary" => "The recording proves the flow.",
                "claims" => [ "claim-flow" ],
                "representations" => [
                  {
                    "role" => "original", "media_type" => "video/webm",
                    "path" => "evidence/flow.webm"
                  }
                ]
              }
            ]
          }
        }
      end

      producer, retained = Hive::Stages::Artifacts.run_producer!(
        task: task, cfg: {}, identity: outcome_identity,
        prompt_values: {
          requirement_json: "{}", prior_evidence_json: "[]", revision_json: "[]",
          capture_tools_json: "{}", writable_root: writable_root,
          writable_relative_root: "evidence"
        },
        writable_root: writable_root, launch_environment: nil,
        producer_add_dirs: [], producer_permission_arguments: nil,
        producer_runtime_policy: nil
      ) do |candidate, _actor|
        assert_path_exists capture,
                           "the repair turn must retain controller-issued captures"
        candidate
      end

      assert_equal "producer-2", producer.dig(:actor, "context_id")
      assert_equal 1, retained.length
      assert_equal 2, prompts.length
      assert_includes prompts.last, "producer output is missing or oversized"
      assert_includes prompts.last, '"previous_output": null'
      assert_includes prompts.last, "Reuse successful controller-issued captures"
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_producer_launch_store_failure_is_not_mislabeled_as_output_repair
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      writable_root = File.join(task.folder, "evidence")
      prompts = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |prompt:, **|
        prompts << prompt
        raise Hive::Artifacts::OutcomeEvidence::StoreError,
              "producer modified protected task state"
      end

      error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.run_producer!(
          task: task, cfg: {}, identity: outcome_identity,
          prompt_values: {
            requirement_json: "{}", prior_evidence_json: "[]", revision_json: "[]",
            capture_tools_json: "{}", writable_root: writable_root,
            writable_relative_root: "evidence"
          },
          writable_root: writable_root, launch_environment: nil,
          producer_add_dirs: [], producer_permission_arguments: nil,
          producer_runtime_policy: nil
        ) { |candidate, _actor| candidate }
      end

      assert_equal "producer modified protected task state", error.message
      assert_equal 1, prompts.length,
                   "launch and custody failures must not enter descriptor repair"
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_producer_output_with_extra_top_level_keys_gets_one_bounded_repair
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      writable_root = File.join(task.folder, "evidence")
      prompts = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |prompt:, **|
        prompts << prompt
        output = { "evidence" => [] }
        output["explanation"] = "captured successfully" if prompts.length == 1
        {
          actor: { "context_id" => "producer-#{prompts.length}", "agent" => "pi" },
          output: output
        }
      end

      producer, retained = Hive::Stages::Artifacts.run_producer!(
        task: task, cfg: {}, identity: outcome_identity,
        prompt_values: {
          requirement_json: "{}", prior_evidence_json: "[]", revision_json: "[]",
          capture_tools_json: "{}", writable_root: writable_root,
          writable_relative_root: "evidence"
        },
        writable_root: writable_root, launch_environment: nil,
        producer_add_dirs: [], producer_permission_arguments: nil,
        producer_runtime_policy: nil
      ) { |candidate, _actor| candidate }

      assert_equal "producer-2", producer.dig(:actor, "context_id")
      assert_empty retained
      assert_equal 2, prompts.length
      assert_includes prompts.last, "producer output must contain only evidence"
      assert_includes prompts.last, '"explanation": "captured successfully"'
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_overlong_verdict_reason_gets_one_repair_round_before_the_append
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      prompts = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |prompt:, **|
        prompts << prompt
        # 1920 bytes, over the contract's 1024-byte statement cap. Without
        # in-loop validation this only fails inside append_attempt!, which
        # runs after run_reviewer! returns — so the reviewer never gets told.
        reason = if prompts.length == 1
          "The retained document proves the requested flow. " * 40
        else
          "The retained document proves the requested flow."
        end

        {
          actor: { "context_id" => "reviewer-#{prompts.length}", "agent" => "pi" },
          output: {
            "verdicts" => [
              { "target_id" => "claim-flow", "verdict" => "accepted", "reason" => reason }
            ]
          }
        }
      end

      reviewer = Hive::Stages::Artifacts.run_reviewer!(
        task: task, cfg: {}, identity: outcome_identity,
        requirement: { "claims" => [], "exclusions" => [] }, evidence: [],
        review_context: {}
      )

      assert_equal "reviewer-2", reviewer.dig(:actor, "context_id")
      assert_equal 2, prompts.length
      assert_includes prompts.last,
                      "review verdict reason must be a meaningful bounded explanation"
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_reviewer_custody_violation_is_terminal_without_a_repair_round
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      calls = 0
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |**|
        calls += 1
        raise Hive::Artifacts::OutcomeEvidence::StoreError,
              "reviewer modified protected task state: task.md changed"
      end

      error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.run_reviewer!(
          task: task, cfg: {}, identity: outcome_identity,
          requirement: { "claims" => [], "exclusions" => [] }, evidence: [],
          review_context: {}
        )
      end

      assert_equal 1, calls
      assert_includes error.message, "modified protected task state"
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_retained_pending_candidate_skips_producer_and_resumes_review
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = outcome_identity
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      generation = "c" * 64
      evidence = [
        {
          "kind" => "document", "summary" => "The retained document proves the flow.",
          "claims" => [ "claim-flow" ],
          "representations" => [
            { "sha256" => "d" * 64 }, { "sha256" => "e" * 64 }
          ]
        }
      ]
      requirement = {
        "generation" => generation,
        "claims" => [
          {
            "id" => "claim-flow", "proof_kind" => "document",
            "statement" => "A buyer can finish checkout and see confirmation.",
            "changed_paths" => [ "app/checkout.rb" ]
          }
        ],
        "exclusions" => [],
        "inference" => { "context_id" => "inference-1", "agent" => "pi" }
      }
      appended = nil
      store = Object.new
      store.define_singleton_method(:accepted_for_identity?) { |_| false }
      store.define_singleton_method(:blocked_for_identity?) { |_| false }
      store.define_singleton_method(:requirement_for_identity) { |_| requirement }
      store.define_singleton_method(:accepted?) { |generation:| false }
      store.define_singleton_method(:attempts) { |generation:| [] }
      store.define_singleton_method(:pending_candidate) do |generation:|
        {
          "attempt_id" => "attempt-resume",
          "producer" => { "context_id" => "producer-1", "agent" => "pi" },
          "evidence" => evidence
        }
      end
      store.define_singleton_method(:append_attempt!) do |**input|
        appended = input
        { "attempt_id" => input.fetch(:attempt_id), "status" => input.fetch(:status) }
      end
      store.define_singleton_method(:publish_current!) do |generation:, attempt_id:|
        { "generation" => generation, "attempt_id" => attempt_id }
      end

      roles = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, **|
        roles << role
        {
          actor: { "context_id" => "reviewer-1", "agent" => "pi" },
          output: {
            "verdicts" => [
              {
                "target_id" => "claim-flow", "verdict" => "accepted",
                "reason" => "The retained document proves the requested checkout flow."
              }
            ]
          }
        }
      end

      result = Hive::Stages::Artifacts.run_outcome_evidence!(
        task, {}, identity_resolver: resolver, store: store
      )

      assert_equal({ commit: "artifacts_collected", status: :complete }, result)
      assert_equal [ "reviewer" ], roles
      assert_equal "attempt-resume", appended.fetch(:attempt_id)
      assert_equal evidence, appended.fetch(:evidence)
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_targeted_recapture_preserves_accepted_hashes_and_reviews_the_full_package
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      paths = %w[app/checkout.rb app/receipt.rb]
      identity = {
        "repository" => nil, "branch" => "demo", "implementation_base" => "a" * 40,
        "merge_base" => "a" * 40, "implementation_head" => "b" * 40,
        "changed_paths" => paths,
        "changed_paths_digest" => Digest::SHA256.hexdigest(paths.join("\0"))
      }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      attempts = []
      store = Object.new
      store.define_singleton_method(:accepted_for_identity?) { |_identity| false }
      store.define_singleton_method(:blocked_for_identity?) { |_identity| false }
      store.define_singleton_method(:requirement_for_identity) { |_identity| nil }
      store.define_singleton_method(:open_generation!) do |**input|
        {
          "generation" => "c" * 64, "claims" => input.fetch(:claims),
          "exclusions" => input.fetch(:exclusions), "inference" => input.fetch(:inference),
          "implementation" => input.fetch(:identity)
        }
      end
      store.define_singleton_method(:accepted?) { |generation:| false }
      store.define_singleton_method(:attempts) { |generation:| attempts }
      store.define_singleton_method(:retain_candidate!) { |evidence:, **| evidence }
      store.define_singleton_method(:record_candidate!) { |**input| input }
      store.define_singleton_method(:append_attempt!) do |**input|
        document = input.transform_keys(&:to_s).merge("attempt_id" => input.fetch(:attempt_id))
        attempts << document
        document
      end
      published = []
      store.define_singleton_method(:publish_current!) do |generation:, attempt_id:|
        published << [ generation, attempt_id ]
        { "generation" => generation, "attempt_id" => attempt_id }
      end

      role_counts = Hash.new(0)
      producer_prompts = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, task:, prompt:, writable_root: nil, **|
        role_counts[role] += 1
        case role
        when "inference"
          {
            actor: { "context_id" => "inference-1", "agent" => "claude" },
            output: {
              "claims" => [
                {
                  "id" => "claim-flow", "statement" => "A buyer can finish checkout and see confirmation.",
                  "proof_kind" => "document", "changed_paths" => [ paths.first ]
                },
                {
                  "id" => "claim-receipt", "statement" => "The receipt preserves the completed order details.",
                  "proof_kind" => "document", "changed_paths" => [ paths.last ]
                }
              ],
              "exclusions" => []
            }
          }
        when "producer"
          producer_prompts << prompt
          relative = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
          if role_counts[role] == 1
            evidence = [
              StagesArtifactsTest.evidence_descriptor(relative, "claim-flow", "a"),
              StagesArtifactsTest.evidence_descriptor(relative, "claim-receipt", "b")
            ]
          else
            evidence = [ StagesArtifactsTest.evidence_descriptor(relative, "claim-flow", "c") ]
          end
          {
            actor: { "context_id" => "producer-#{role_counts[role]}", "agent" => "claude" },
            output: { "evidence" => evidence }
          }
        when "reviewer"
          verdicts = if role_counts[role] == 1
            [
              {
                "target_id" => "claim-flow", "verdict" => "revise",
                "reason" => "The first document omits the final confirmation state."
              },
              {
                "target_id" => "claim-receipt", "verdict" => "accepted",
                "reason" => "The retained receipt document clearly shows the completed order details."
              }
            ]
          else
            %w[claim-flow claim-receipt].map do |id|
              {
                "target_id" => id, "verdict" => "accepted",
                "reason" => "The complete retained package now demonstrates this outcome directly."
              }
            end
          end
          {
            actor: { "context_id" => "reviewer-#{role_counts[role]}", "agent" => "claude" },
            output: { "verdicts" => verdicts }
          }
        end
      end

      result = Hive::Stages::Artifacts.run_outcome_evidence!(
        task, {}, identity_resolver: resolver, store: store
      )

      assert_equal({ commit: "artifacts_collected", status: :complete }, result)
      assert_equal 2, role_counts.fetch("producer")
      assert_equal 2, role_counts.fetch("reviewer")
      assert_equal %w[accepted revise].sort, attempts.map { |attempt| attempt.fetch("status") }.sort
      second = attempts.last.fetch("evidence")
      preserved = second.find { |entry| entry.fetch("claims") == [ "claim-receipt" ] }
      assert preserved
      assert_equal "b" * 64, preserved.dig("representations", 0, "sha256")
      assert_includes producer_prompts.last, "claim-flow"
      assert_includes producer_prompts.last, "omits the final confirmation state"
      assert_equal 1, published.length
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_producer_source_mutation_is_rejected_even_after_a_successful_process_exit
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      source = File.join(dir, "worktree")
      FileUtils.mkdir_p(source)
      File.write(File.join(source, "app.rb"), "before\n")
      task.define_singleton_method(:worktree_path) { source }
      identity = { "implementation_head" => "a" * 40 }
      changed = { "implementation_head" => "b" * 40 }
      resolver = Struct.new(:value) { def resolve = value }.new(changed)
      isolated = nil
      spawn = lambda do |_task, **kwargs|
        isolated = kwargs[:isolate_environment]
        kwargs.fetch(:agent_custody).call do
          File.write(File.join(source, "app.rb"), "mutated\n")
          { status: :ok, final_message: '{"evidence":[]}' }
        end
      end

      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Identity, :new,
        ->(**_kwargs) { resolver }
      ) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, spawn) do
          error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
            Hive::Stages::Artifacts.run_role!(
              role: "producer", task: task, cfg: {}, prompt: "produce",
              identity: identity, writable_root: File.join(task.folder, "evidence")
            )
          end
          assert_match(/changed the frozen implementation source/, error.message)
          assert_equal true, isolated
        end
      end
    end
  end

  def test_role_receipt_uses_provider_defaults_when_no_model_route_is_configured
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = { "implementation_head" => "a" * 40 }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      spawn = lambda do |_task, agent_custody:, **|
        agent_custody.call do
          {
            status: :ok, final_message: '{"claims":[],"exclusions":[]}',
            final_message_truncated: false
          }
        end
      end

      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Identity, :new,
        ->(**_kwargs) { resolver }
      ) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, spawn) do
          result = Hive::Stages::Artifacts.run_role!(
            role: "inference", task: task, cfg: {}, prompt: "infer",
            identity: identity
          )

          assert_equal "provider-default", result.dig(:actor, "model")
          assert_equal "default", result.dig(:actor, "effort")
        end
      end
    end
  end

  def test_pi_producer_leaves_runtime_policy_cleanup_to_capture_toolkit
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = { "implementation_head" => "a" * 40 }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      policy = Struct.new(
        :permission_mode, :allowed_tools, :disallowed_tools
      ).new(nil, %w[Read], %w[Bash Write Edit])
      captured = nil
      spawn = lambda do |_task, agent_custody:, **kwargs|
        captured = kwargs
        agent_custody.call do
          {
            status: :ok, final_message: '{"evidence":[]}',
            final_message_truncated: false
          }
        end
      end

      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Identity, :new, ->(**) { resolver }
      ) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, spawn) do
          Hive::Stages::Artifacts.run_role!(
            role: "producer", task: task,
            cfg: { "artifacts" => { "evidence" => { "producer" => { "agent" => "pi" } } } },
            prompt: "produce", identity: identity,
            writable_root: File.join(task.folder, "evidence"),
            producer_runtime_policy: policy
          )
        end
      end

      assert_equal false, captured.fetch(:cleanup_runtime_policy)
      assert_same policy, captured.fetch(:runtime_policy)
    end
  end

  def test_role_inherits_stage_local_model_when_it_uses_the_stage_agent
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = { "implementation_head" => "a" * 40 }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      captured = nil
      spawn = lambda do |_task, agent_custody:, **kwargs|
        captured = kwargs
        agent_custody.call do
          {
            status: :ok, final_message: '{"claims":[],"exclusions":[]}',
            final_message_truncated: false
          }
        end
      end
      cfg = {
        "artifacts" => {
          "agent" => "codex", "model" => "gpt-5.6-sol", "effort" => "xhigh",
          "evidence" => { "inference" => { "permissions" => "read-only" } }
        }
      }

      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Identity, :new, ->(**) { resolver }
      ) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, spawn) do
          result = Hive::Stages::Artifacts.run_role!(
            role: "inference", task: task, cfg: cfg, prompt: "infer", identity: identity
          )

          assert_equal "gpt-5.6-sol", captured.fetch(:model)
          assert_equal "xhigh", captured.fetch(:effort)
          assert_equal "gpt-5.6-sol", result.dig(:actor, "model")
          assert_equal "xhigh", result.dig(:actor, "effort")
        end
      end
    end
  end

  def test_role_agent_override_does_not_inherit_an_incompatible_stage_model
    cfg = {
      "artifacts" => {
        "agent" => "pi", "model" => "openrouter/deepseek/deepseek-v4-pro:xhigh",
        "effort" => "xhigh"
      }
    }

    launch = Hive::Stages::Artifacts.evidence_role_launch_config(
      cfg, { "agent" => "codex" }
    )

    assert_equal({}, launch)
  end

  def test_role_custody_excludes_controller_session_activity_from_the_agent_interval
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = { "implementation_head" => "a" * 40 }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      journal = File.join(task.folder, "task-journal.jsonl")
      spawn = lambda do |_task, agent_custody:, **|
        File.write(journal, "controller session start\n")
        result = agent_custody.call do
          { status: :ok, final_message: '{"claims":[],"exclusions":[]}' }
        end
        File.open(journal, "ab") { |file| file.write("controller session finish\n") }
        result
      end

      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Identity, :new,
        ->(**_kwargs) { resolver }
      ) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, spawn) do
          result = Hive::Stages::Artifacts.run_role!(
            role: "inference", task: task, cfg: {}, prompt: "infer",
            identity: identity
          )

          assert_equal [], result.dig(:output, "claims")
          assert_equal "controller session start\ncontroller session finish\n",
                       File.binread(journal)
        end
      end
    end
  end

  # Regression (hivedev C6/C14, 2026-11-06): the daemon's GitHub observer
  # journaled the PR merge while the producer/reviewer ran, and custody
  # failed the stage with "protected anchor 'task-journal.jsonl' changed".
  def test_role_custody_admits_controller_journal_appends_and_rejects_agent_rewrites
    %w[producer reviewer].each do |role|
      [ :controller_append, :agent_truncation ].each do |writer|
        Dir.mktmpdir("hive-artifacts-stage") do |dir|
          task = make_artifacts_task(dir)
          identity = { "implementation_head" => "a" * 40 }
          resolver = Struct.new(:value) { def resolve = value }.new(identity)
          journal = File.join(task.folder, Hive::TaskJournal::JOURNAL_BASENAME)
          artifacts_journal_append(task.folder, "before-#{role}")
          baseline = File.binread(journal)
          writable_root = File.join(task.folder, "outcome-evidence", "work", "g", "a")
          append = method(:artifacts_journal_append)
          spawn = lambda do |_task, agent_custody:, **|
            agent_custody.call do
              File.write(journal, "") if writer == :agent_truncation
              append.call(task.folder, "github-pr-merged")
              { status: :ok, final_message: "{}", final_message_truncated: false }
            end
          end
          cfg = { "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } } }
          run = lambda do
            Hive::Stages::Artifacts.run_role!(
              role: role, task: task, cfg: cfg, prompt: role, identity: identity,
              writable_root: (writable_root if role == "producer")
            )
          end

          with_replaced_singleton_method(
            Hive::Artifacts::OutcomeEvidence::Identity, :new, ->(**) { resolver }
          ) do
            with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, spawn) do
              if writer == :controller_append
                assert_equal({}, run.call.fetch(:output), role)
              else
                error = assert_raises(Hive::Stages::Artifacts::IntegrityError, role) { run.call }
                assert_includes error.message, "#{role} modified protected task state"
                assert_includes error.message, "append-only anchor"
              end
            end
          end
          assert File.binread(journal).start_with?(baseline), "#{role} #{writer}"
          assert_includes File.binread(journal), "github-pr-merged", "#{role} #{writer}"
        end
      end
    end
  end

  def test_explicit_durable_route_is_reported_as_the_actual_role_actor
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = { "implementation_head" => "a" * 40 }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      context = Hive::Attempts::Context.send(
        :new,
        attempt_id: "attempt-routed", task_generation: 1,
        routing: {
          "mode" => "explicit", "decision" => {},
          "route" => {
            "adapter" => "codex", "launch_binding_id" => "codex-default",
            "provider_account_id" => "codex-account", "model" => "gpt-5.6",
            "effort" => "high"
          },
          "circuit_generations" => [], "probe_bindings" => []
        }
      )
      captured = nil
      spawn = lambda do |_task, **kwargs|
        captured = kwargs
        kwargs.fetch(:agent_custody).call do
          { status: :ok, final_message: '{"claims":[],"exclusions":[]}' }
        end
      end
      cfg = {
        "artifacts" => {
          "evidence" => {
            "inference" => { "agent" => "claude", "model" => "claude-opus-4-1" }
          }
        }
      }

      with_replaced_singleton_method(Hive::Attempts::Context, :current, -> { context }) do
        with_replaced_singleton_method(
          Hive::Artifacts::OutcomeEvidence::Identity, :new, ->(**) { resolver }
        ) do
          with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, spawn) do
            result = Hive::Stages::Artifacts.run_role!(
              role: "inference", task: task, cfg: cfg, prompt: "infer", identity: identity
            )
            assert_equal "codex", result.dig(:actor, "agent")
            assert_equal "gpt-5.6", result.dig(:actor, "model")
            assert_equal "high", result.dig(:actor, "effort")
            assert_nil captured.fetch(:routing_arguments)
          end
        end
      end
    end
  end

  def test_symlinked_producer_evidence_is_rejected_before_reviewer_launch
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      paths = [ "app/checkout.rb" ]
      identity = {
        "repository" => nil, "branch" => "demo",
        "implementation_base" => "a" * 40, "merge_base" => "a" * 40,
        "implementation_head" => "b" * 40, "changed_paths" => paths,
        "changed_paths_digest" => Digest::SHA256.hexdigest(paths.join("\0"))
      }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      store = Hive::Artifacts::OutcomeEvidence::Store.new(
        task: task, project: File.basename(task.project_root),
        controller_binding: -> { { "task_generation" => "1", "recovery_epoch" => 0 } }
      )
      store.define_singleton_method(:materialize_review_context!) { |**| {} }
      reviewer_launched = false
      producer_root = nil
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, writable_root: nil, **|
        case role
        when "inference"
          {
            actor: { "context_id" => "inference-1", "agent" => "claude" },
            output: {
              "claims" => [
                {
                  "id" => "claim-flow",
                  "statement" => "A buyer finishes checkout and sees confirmation.",
                  "proof_kind" => "document", "changed_paths" => paths
                }
              ],
              "exclusions" => []
            }
          }
        when "producer"
          producer_root = writable_root
          FileUtils.mkdir_p(writable_root)
          target = File.join(writable_root, "target.md")
          link = File.join(writable_root, "original.md")
          review = File.join(writable_root, "review.txt")
          unless File.exist?(target)
            File.write(target, "# Checkout\n\nConfirmation is visible.\n")
            File.symlink(target, link)
            File.write(review, "Checkout confirmation is visible.\n")
          end
          relative = ->(path) { Pathname.new(path).relative_path_from(Pathname.new(task.folder)).to_s }
          representation = lambda do |path, role_name, media_type|
            {
              "role" => role_name, "media_type" => media_type,
              "path" => relative.call(path), "bytes" => File.size(path),
              "sha256" => Digest::SHA256.file(path).hexdigest
            }
          end
          {
            actor: { "context_id" => "producer-1", "agent" => "claude" },
            output: {
              "evidence" => [
                {
                  "kind" => "document", "summary" => "Checkout confirmation proof",
                  "claims" => [ "claim-flow" ],
                  "source" => {
                    "type" => "task", "name" => "artifact-agent",
                    "source_sha" => identity.fetch("implementation_head")
                  },
                  "representations" => [
                    representation.call(link, "original", "text/markdown"),
                    representation.call(review, "review", "text/plain")
                  ]
                }
              ]
            }
          }
        when "reviewer"
          reviewer_launched = true
          flunk "reviewer must not receive unadmitted producer evidence"
        end
      end

      error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.run_outcome_evidence!(
          task, {}, identity_resolver: resolver, store: store
        )
      end
      assert_match(/regular file/, error.message)
      refute reviewer_launched
      refute File.exist?(producer_root)
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_producer_permissions_are_controller_scoped_to_the_evidence_root
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      source = File.join(dir, "worktree")
      evidence = File.join(task.folder, "outcome-evidence", "work", "generation", "attempt")
      FileUtils.mkdir_p([ source, evidence ])
      task.define_singleton_method(:worktree_path) { source }

      kwargs = Hive::Stages::Artifacts.role_security_kwargs(
        "producer", task: task, cfg: {}, profile: Hive::AgentProfiles.lookup(:claude),
        actor_cfg: {}, writable_root: evidence
      )

      assert_equal "dontAsk", kwargs.fetch(:permission_mode)
      edit_rule = Array(kwargs.fetch(:allowed_tools)).find { |rule| rule.start_with?("Edit(") }
      assert_includes edit_rule, File.expand_path(evidence)
      assert_includes kwargs.fetch(:disallowed_tools), "Bash"
      refute_includes edit_rule, File.expand_path(source)
    end
  end

  def test_workspace_producer_can_run_the_controller_issued_browser_cli
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      evidence = File.join(task.folder, "outcome-evidence", "work", "generation", "attempt")
      FileUtils.mkdir_p(evidence)
      codex = Hive::AgentProfiles.lookup(:codex)

      assert Hive::Stages::Artifacts.preflight_producer!(
        { "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } } },
        [ { "proof_kind" => "video" } ]
      )
      kwargs = Hive::Stages::Artifacts.role_security_kwargs(
        "producer", task: task, cfg: {}, profile: codex,
        actor_cfg: { "agent" => "codex" }, writable_root: evidence
      )
      assert_equal Hive::AgentProfile::WORKSPACE_WRITE_PERMISSION_MODE,
                   kwargs.fetch(:permission_mode)

      error = assert_raises(Hive::ConfigError) do
        Hive::Stages::Artifacts.preflight_producer!(
          {}, [ { "proof_kind" => "screenshot" } ]
        )
      end
      assert_match(/managed agent-browser capture boundary/, error.message)
    end
  end

  def test_pi_producer_uses_the_controller_compiled_evidence_runtime
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      evidence = File.join(task.folder, "outcome-evidence", "work", "generation", "attempt")
      FileUtils.mkdir_p(evidence)
      pi = Hive::AgentProfiles.lookup(:pi)
      policy = Struct.new(
        :permission_mode, :allowed_tools, :disallowed_tools, :directories,
        keyword_init: true
      ).new(
        permission_mode: nil, allowed_tools: %w[Read LS Grep Glob],
        disallowed_tools: %w[Bash Write Edit], directories: [ task.folder ]
      )

      assert_equal pi, Hive::Stages::Artifacts.preflight_producer!(
        { "artifacts" => { "evidence" => { "producer" => { "agent" => "pi" } } } },
        [ { "proof_kind" => "terminal" } ]
      )
      kwargs = Hive::Stages::Artifacts.role_security_kwargs(
        "producer", task: task, cfg: {}, profile: pi,
        actor_cfg: { "agent" => "pi" }, writable_root: evidence,
        producer_runtime_policy: policy
      )

      assert_same policy, kwargs.fetch(:runtime_policy)
      assert_equal %w[Read LS Grep Glob], kwargs.fetch(:allowed_tools)
      assert_includes kwargs.fetch(:disallowed_tools), "Bash"
      assert_includes kwargs.fetch(:disallowed_tools), "Write"
    end
  end

  def test_collection_touches_state_and_translates_controller_errors_to_a_durable_marker
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      FileUtils.rm_f(task.state_file)
      replacement = ->(_task, _cfg) { { commit: "done", status: :complete } }
      result = with_replaced_singleton_method(
        Hive::Stages::Artifacts, :run_outcome_evidence!, replacement
      ) do
        Hive::Stages::Artifacts.collect!(task, nil)
      end
      assert_equal({ commit: "done", status: :complete }, result)
      assert File.exist?(task.state_file)

      replacement = lambda do |_task, _cfg|
        raise Hive::Artifacts::OutcomeEvidence::StoreError, "contradictory evidence"
      end
      result = with_replaced_singleton_method(
        Hive::Stages::Artifacts, :run_outcome_evidence!, replacement
      ) do
        Hive::Stages::Artifacts.collect!(task, {})
      end
      assert_equal({ commit: "error", status: :error }, result)
      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "outcome_evidence_invalid", marker.attrs.fetch("reason")
    end
  end

  def test_collection_preserves_role_provider_limits_as_a_cooldown_marker
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      retry_at = "2026-08-21T10:15:00Z"
      failure = Hive::Stages::Artifacts::RoleAgentError.new(
        role: "inference",
        profile: Struct.new(:name).new(:pi),
        result: {
          status: :error,
          error_reason: "limits_reached",
          error_message:
            '402: {"message":"Prompt tokens limit exceeded: 25770 > 8471","code":402}',
          limit_text: "Prompt tokens limit exceeded: 25770 > 8471",
          retry_at: retry_at,
          provider_error: { provider: :pi, status_code: 402 }
        }
      )
      replacement = ->(_task, _cfg) { raise failure }

      result = with_replaced_singleton_method(
        Hive::Stages::Artifacts, :run_outcome_evidence!, replacement
      ) do
        Hive::Stages::Artifacts.collect!(task, {})
      end

      assert_equal({ commit: "limits_reached", status: :error }, result)
      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, marker.name
      assert_equal "limits_reached", marker.attrs.fetch("reason")
      assert_equal "pi", marker.attrs.fetch("provider")
      assert_equal retry_at, marker.attrs.fetch("retry_after")
      assert_includes marker.attrs.fetch("message"), "25770 > 8471"
    end
  end

  def test_collection_preserves_non_limit_role_provider_errors
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      failure = Hive::Stages::Artifacts::RoleAgentError.new(
        role: "reviewer",
        profile: Struct.new(:name).new(:pi),
        result: {
          status: :error,
          error_reason: "provider_error",
          error_message: "upstream refused the request",
          provider_error: { provider: :pi, status_code: 503 }
        }
      )
      replacement = ->(_task, _cfg) { raise failure }

      result = with_replaced_singleton_method(
        Hive::Stages::Artifacts, :run_outcome_evidence!, replacement
      ) do
        Hive::Stages::Artifacts.collect!(task, {})
      end

      assert_equal({ commit: "error", status: :error }, result)
      marker = Hive::Markers.current(task.state_file)
      assert_equal "provider_error", marker.attrs.fetch("reason")
      assert_equal "pi", marker.attrs.fetch("provider")
      assert_equal "503", marker.attrs.fetch("status_code")
      assert_equal "upstream refused the request", marker.attrs.fetch("message")
    end
  end

  def test_controller_replays_accepted_blocked_capability_and_attempt_terminal_states
    scenarios = %i[
      accepted_identity blocked_identity rework_identity accepted_generation
      accepted_attempt capability
    ]
    scenarios.each do |scenario|
      Dir.mktmpdir("hive-artifacts-stage") do |dir|
        task = make_artifacts_task(dir)
        identity = outcome_identity
        resolver = Struct.new(:value) { def resolve = value }.new(identity)
        requirement = outcome_requirement(identity)
        pointer = if %i[blocked_identity rework_identity capability].include?(scenario)
          blocked_pointer(
            requirement.fetch("generation"),
            reason: if scenario == :blocked_identity
                      "review_blocked"
                    elsif scenario == :rework_identity
                      "implementation_rework"
                    else
                      "capability_blocked"
                    end
          )
        else
          accepted_pointer(requirement.fetch("generation"))
        end
        accepted_attempt = {
          "attempt_id" => "attempt-accepted", "status" => "accepted"
        }
        store = Object.new
        store.define_singleton_method(:accepted_for_identity?) { |_value| scenario == :accepted_identity }
        store.define_singleton_method(:blocked_for_identity?) { |_value| scenario == :blocked_identity }
        store.define_singleton_method(:rework_for_identity?) { |_value| scenario == :rework_identity }
        store.define_singleton_method(:current) { pointer }
        store.define_singleton_method(:requirement_for_identity) { |_value| requirement }
        store.define_singleton_method(:accepted?) do |generation:|
          scenario == :accepted_generation
        end
        store.define_singleton_method(:attempts) do |generation:|
          scenario == :accepted_attempt ? [ accepted_attempt ] : []
        end
        store.define_singleton_method(:publish_current!) do |generation:, attempt_id:|
          pointer
        end
        store.define_singleton_method(:publish_blocked!) do |**|
          pointer
        end
        cfg = if scenario == :capability
          {
            "artifacts" => {
              "evidence" => {
                "reviewer" => {
                  "capabilities" => {
                    "proof_kinds" => %w[document], "temporal_video" => true
                  }
                }
              }
            }
          }
        else
          {}
        end
        if scenario == :capability
          requirement["claims"].first["proof_kind"] = "screenshot"
          cfg["verify"] = { "mode" => "disabled" }
        end

        result = Hive::Stages::Artifacts.run_outcome_evidence!(
          task, cfg, identity_resolver: resolver, store: store
        )

        expected = %i[blocked_identity rework_identity capability].include?(scenario) ? :error : :complete
        assert_equal expected, result.fetch(:status), scenario
        assert_equal(expected == :error ? :error : :complete,
                     Hive::Markers.current(task.state_file).name, scenario)
      end
    end
  end

  def test_controller_blocks_prior_blocked_unrecapturable_and_exhausted_reviews
    scenarios = {
      blocked: {
        "status" => "blocked",
        "review" => {
          "verdicts" => [
            {
              "target_id" => "claim-flow", "verdict" => "blocked",
              "reason" => "The environment cannot render the required state safely."
            }
          ]
        }
      },
      unrecapturable: {
        "status" => "revise",
        "review" => {
          "verdicts" => [
            {
              "target_id" => "excluded-target", "verdict" => "revise",
              "reason" => "The exclusion needs semantic clarification before acceptance."
            }
          ]
        }
      },
      exhausted: {
        "status" => "revise",
        "review" => {
          "verdicts" => [
            {
              "target_id" => "claim-flow", "verdict" => "revise",
              "reason" => "The document needs one clearer bounded outcome statement."
            }
          ]
        }
      }
    }
    scenarios.each do |name, attempt|
      Dir.mktmpdir("hive-artifacts-stage") do |dir|
        task = make_artifacts_task(dir)
        identity = outcome_identity
        resolver = Struct.new(:value) { def resolve = value }.new(identity)
        requirement = outcome_requirement(identity)
        attempt = plain_hash(attempt).merge("attempt_id" => "attempt-1")
        published = []
        store = terminal_store(requirement, [ attempt ], published)
        cfg = name == :exhausted ? {
          "artifacts" => { "evidence" => { "max_recaptures" => 0 } }
        } : {}

        result = Hive::Stages::Artifacts.run_outcome_evidence!(
          task, cfg, identity_resolver: resolver, store: store
        )

        assert_equal :error, result.fetch(:status), name
        assert_equal 1, published.length, name
        expected_reason = name == :exhausted ? "recaptures_exhausted" : "review_blocked"
        assert_equal expected_reason, published.first.fetch(:reason), name
      end
    end
  end

  def test_controller_routes_reviewed_implementation_defects_to_bounded_rework
    attempt = {
      "attempt_id" => "attempt-rework", "status" => "rework",
      "review" => {
        "verdicts" => [
          {
            "target_id" => "claim-flow", "verdict" => "rework",
            "reason" => "The implementation must expose the completed state before proof can exist."
          }
        ]
      }
    }
    [ 0, Hive::Artifacts::OutcomeEvidence::Rework::MAX_REWORKS ].each do |count|
      Dir.mktmpdir("hive-artifacts-stage") do |dir|
        task = make_artifacts_task(dir)
        identity = outcome_identity
        resolver = Struct.new(:value) { def resolve = value }.new(identity)
        requirement = outcome_requirement(identity)
        published = []
        store = terminal_store(requirement, [ attempt ], published)
        tracker = Struct.new(:records).new(Array.new(count) { {} })

        result = Hive::Stages::Artifacts.run_outcome_evidence!(
          task, {}, identity_resolver: resolver, store: store,
          rework_tracker: tracker
        )

        assert_equal :error, result.fetch(:status)
        publication = published.fetch(0)
        if count.zero?
          assert_equal :rework, publication.fetch(:publication)
          assert_equal "implementation_rework", publication.fetch(:reason)
          assert_equal "outcome_evidence_implementation_rework",
                       Hive::Markers.current(task.state_file).attrs.fetch("reason")
        else
          assert_equal :blocked, publication.fetch(:publication)
          assert_equal "reworks_exhausted", publication.fetch(:reason)
          assert_equal "outcome_evidence_reworks_exhausted",
                       Hive::Markers.current(task.state_file).attrs.fetch("reason")
        end
      end
    end
  end

  def test_controller_preserves_prior_recapture_attempts_when_later_review_requires_rework
    revise = {
      "attempt_id" => "attempt-revise", "status" => "revise",
      "review" => {
        "verdicts" => [
          {
            "target_id" => "claim-flow", "verdict" => "revise",
            "reason" => "The evidence must show the completed state more directly."
          }
        ]
      }
    }
    rework = {
      "attempt_id" => "attempt-rework", "status" => "rework",
      "review" => {
        "verdicts" => [
          {
            "target_id" => "claim-flow", "verdict" => "rework",
            "reason" => "The implementation must expose the completed state before proof can exist."
          }
        ]
      }
    }

    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = outcome_identity
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      requirement = outcome_requirement(identity)
      published = []
      store = terminal_store(requirement, [ revise, rework ], published)

      result = Hive::Stages::Artifacts.run_outcome_evidence!(
        task, {}, identity_resolver: resolver, store: store,
        rework_tracker: Struct.new(:records).new([])
      )

      assert_equal :error, result.fetch(:status)
      assert_equal %w[attempt-revise attempt-rework],
                   published.fetch(0).fetch(:attempt_ids)
      assert_equal :rework, published.fetch(0).fetch(:publication)
    end
  end

  def test_controller_publishes_fresh_blocked_and_rework_review_attempts
    { "blocked" => "review_blocked", "rework" => "implementation_rework" }.each do |verdict, reason|
      Dir.mktmpdir("hive-artifacts-stage") do |dir|
        task = make_artifacts_task(dir)
        identity = outcome_identity
        resolver = Struct.new(:value) { def resolve = value }.new(identity)
        requirement = outcome_requirement(identity)
        published = []
        store = terminal_store(requirement, [], published)
        store.define_singleton_method(:retain_candidate!) { |evidence:, **| evidence }
        store.define_singleton_method(:record_candidate!) { |**input| input }
        store.define_singleton_method(:append_attempt!) do |**input|
          input.transform_keys(&:to_s).merge("attempt_id" => input.fetch(:attempt_id))
        end
        original = Hive::Stages::Artifacts.method(:run_role!)
        Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, task:, writable_root: nil, **|
          if role == "producer"
            relative = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
            {
              actor: { "context_id" => "producer-1", "agent" => "claude" },
              output: {
                "evidence" => [
                  {
                    "kind" => "document", "claims" => [ "claim-flow" ],
                    "representations" => [ { "path" => "#{relative}/proof.md", "sha256" => "d" * 64 } ]
                  }
                ]
              }
            }
          else
            {
              actor: { "context_id" => "reviewer-1", "agent" => "claude" },
              output: {
                "verdicts" => [
                  {
                    "target_id" => "claim-flow", "verdict" => verdict,
                    "reason" => "The implementation or runtime cannot prove the bounded state."
                  }
                ]
              }
            }
          end
        end

        result = Hive::Stages::Artifacts.run_outcome_evidence!(
          task, {}, identity_resolver: resolver, store: store
        )
        assert_equal :error, result.fetch(:status)
        assert_equal reason, published.first.fetch(:reason)
      ensure
        Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
      end
    end
  end

  def test_capture_capability_failure_publishes_a_durable_blocked_pointer
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = outcome_identity
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      requirement = outcome_requirement(identity)
      published = []
      prior = {
        "attempt_id" => "attempt-01-prior", "status" => "revise",
        "evidence" => [],
        "review" => {
          "verdicts" => [
            {
              "target_id" => "claim-flow", "verdict" => "revise",
              "reason" => "The retained proof needs the final state."
            }
          ]
        }
      }
      store = terminal_store(requirement, [ prior ], published)
      store.define_singleton_method(:review_context_for_identity) do |_value|
        { "path" => "outcome-evidence/context.diff" }
      end
      failed_root = nil
      closed = false
      toolkit = Object.new
      toolkit.define_singleton_method(:prepare!) do |writable_root:, **|
        failed_root = writable_root
        FileUtils.mkdir_p(writable_root)
        File.write(File.join(writable_root, "partial-capture"), "private")
        raise Hive::ConfigError, "ffmpeg unavailable"
      end
      toolkit.define_singleton_method(:close) { |proof_snapshots:| closed = true }

      result = Hive::Stages::Artifacts.run_outcome_evidence!(
        task, {}, identity_resolver: resolver, store: store, capture_toolkit: toolkit
      )

      assert_equal :error, result.fetch(:status)
      assert_equal "capability_blocked", published.first.fetch(:reason)
      assert_equal [ "claim-flow" ], published.first.fetch(:failed_targets)
      assert_equal :error, Hive::Markers.current(task.state_file).name
      assert closed, "partially prepared capture tooling must be closed"
      refute_path_exists failed_root,
                         "capability failure must not leave a private attempt directory"
    end
  end

  def test_existing_capability_block_is_reprobed_without_operator_recovery
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = outcome_identity
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      requirement = outcome_requirement(identity)
      published = []
      pointer = blocked_pointer(requirement.fetch("generation"))
      store = terminal_store(requirement, [], published)
      store.define_singleton_method(:blocked_for_identity?) { |_value| true }
      store.define_singleton_method(:current) { pointer }
      toolkit = Object.new
      toolkit.define_singleton_method(:close) { |proof_snapshots:| true }
      probes = 0
      toolkit.define_singleton_method(:prepare!) do |**|
        probes += 1
        raise Hive::ConfigError, "capture is still unavailable"
      end
      producer = Struct.new(:name).new(:codex)

      result = with_replaced_singleton_method(
        Hive::Stages::Artifacts, :preflight_reviewer!, ->(*) { true }
      ) do
        with_replaced_singleton_method(
          Hive::Stages::Artifacts, :preflight_producer!, ->(*) { producer }
        ) do
          Hive::Stages::Artifacts.run_outcome_evidence!(
            task, {}, identity_resolver: resolver, store: store, capture_toolkit: toolkit
          )
        end
      end

      assert_equal :error, result.fetch(:status)
      assert_equal 1, probes
      assert_equal "capture is still unavailable",
                   published.first.fetch(:reviewer_reasons).first
    end
  end

  def test_initial_capture_capability_failure_names_all_required_claims
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = outcome_identity
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      requirement = outcome_requirement(identity)
      published = []
      store = terminal_store(requirement, [], published)
      toolkit = Object.new
      toolkit.define_singleton_method(:close) { |proof_snapshots:| true }
      toolkit.define_singleton_method(:prepare!) do |**|
        raise Hive::ConfigError, "capture unavailable"
      end

      result = Hive::Stages::Artifacts.run_outcome_evidence!(
        task, {}, identity_resolver: resolver, store: store, capture_toolkit: toolkit
      )
      assert_equal :error, result.fetch(:status)
      assert_equal [ "claim-flow" ], published.first.fetch(:failed_targets)
    end
  end

  def test_reviewer_output_rejects_extra_top_level_authority
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = outcome_identity
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      requirement = outcome_requirement(identity)
      store = terminal_store(requirement, [], [])
      store.define_singleton_method(:retain_candidate!) { |evidence:, **| evidence }
      store.define_singleton_method(:record_candidate!) { |**input| input }
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, task:, writable_root: nil, **|
        if role == "producer"
          relative = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
          {
            actor: { "context_id" => "producer-1", "agent" => "claude" },
            output: {
              "evidence" => [
                {
                  "kind" => "document", "claims" => [ "claim-flow" ],
                  "representations" => [ { "path" => "#{relative}/proof.md" } ]
                }
              ]
            }
          }
        else
          {
            actor: { "context_id" => "reviewer-1", "agent" => "claude" },
            output: { "verdicts" => [], "extra" => true }
          }
        end
      end

      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.run_outcome_evidence!(
          task, {}, identity_resolver: resolver, store: store
        )
      end
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_producer_process_cleanup_and_visual_profile_preflight_are_fail_closed
    kills = []
    with_replaced_singleton_method(Process, :kill, ->(signal, pgid) { kills << [ signal, pgid ] }) do
      Hive::Stages::Artifacts.cleanup_producer_process_group(pgid: 123)
    end
    assert_equal [ [ "TERM", -123 ], [ "KILL", -123 ] ], kills
    with_replaced_singleton_method(Process, :kill, ->(*) { raise Errno::ESRCH }) do
      assert_nil Hive::Stages::Artifacts.cleanup_producer_process_group(pgid: 123)
    end

    profile = Object.new
    profile.define_singleton_method(:name) { :codex }
    profile.define_singleton_method(:workspace_write_supported?) { false }
    profile.define_singleton_method(:add_dir_flag) { nil }
    with_replaced_singleton_method(Hive::Stages::Base, :stage_profile, ->(*) { profile }) do
      assert_raises(Hive::ConfigError) do
        Hive::Stages::Artifacts.preflight_producer!(
          { "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } } },
          [ { "proof_kind" => "video" } ]
        )
      end
    end
  end

  def test_role_process_boundary_rejects_agent_firewall_status_and_truncation_failures
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = { "implementation_head" => "a" * 40 }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Identity, :new, ->(**) { resolver }
      ) do
        raising = ->(*) { raise Hive::AgentError, "provider failed" }
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, raising) do
          assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
            Hive::Stages::Artifacts.run_role!(
              role: "inference", task: task, cfg: {}, prompt: "infer", identity: identity
            )
          end
        end

        custody_missing = lambda do |_task, **|
          { status: :ok, final_message: '{"claims":[],"exclusions":[]}' }
        end
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, custody_missing) do
          error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
            Hive::Stages::Artifacts.run_role!(
              role: "inference", task: task, cfg: {}, prompt: "infer", identity: identity
            )
          end
          assert_includes error.message, "agent custody was not invoked"
        end

        report = Object.new
        report.define_singleton_method(:valid?) { false }
        report.define_singleton_method(:diagnostic) { "task.md changed" }
        spawn = lambda do |_task, agent_custody:, **|
          agent_custody.call do
            { status: :ok, final_message: '{"claims":[],"exclusions":[]}' }
          end
        end
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, spawn) do
          with_replaced_singleton_method(
            Hive::ArtifactFirewall, :validate_and_restore, ->(*) { report }
          ) do
            assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
              Hive::Stages::Artifacts.run_role!(
                role: "inference", task: task, cfg: {}, prompt: "infer", identity: identity
              )
            end
          end
        end

        failing_spawn = lambda do |_task, agent_custody:, **|
          agent_custody.call { raise Hive::AgentError, "provider failed after tamper" }
        end
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, failing_spawn) do
          with_replaced_singleton_method(
            Hive::ArtifactFirewall, :validate_and_restore, ->(*) { report }
          ) do
            error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
              Hive::Stages::Artifacts.run_role!(
                role: "inference", task: task, cfg: {}, prompt: "infer", identity: identity
              )
            end
            assert_includes error.message, "inference modified protected task state"
            assert_includes error.message, "task.md changed"
          end
        end

        [
          [ { status: :error, final_message: "{}" }, Hive::Stages::Artifacts::RoleAgentError ],
          [
            {
              status: :ok, final_message: '{"claims":[],"exclusions":[]}',
              final_message_truncated: true
            },
            Hive::Artifacts::OutcomeEvidence::StoreError
          ]
        ].each do |result, error_class|
          with_replaced_singleton_method(
            Hive::Stages::Base, :spawn_agent, lambda { |_task, agent_custody:, **|
              agent_custody.call { result }
            }
          ) do
            assert_raises(error_class) do
              Hive::Stages::Artifacts.run_role!(
                role: "inference", task: task, cfg: {}, prompt: "infer", identity: identity
              )
            end
          end
        end
      end
    end
  end

  def test_workspace_producer_launches_only_with_controller_owned_writable_roots
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      identity = { "implementation_head" => "a" * 40 }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      writable_root = File.join(task.folder, "outcome-evidence", "work", "generation", "attempt")
      captured = nil
      spawn = lambda do |_task, **kwargs|
        captured = kwargs
        kwargs.fetch(:agent_custody).call do
          { status: :ok, final_message: '{"evidence":[]}', final_message_truncated: false }
        end
      end
      cfg = {
        "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } }
      }

      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Identity, :new, ->(**) { resolver }
      ) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, spawn) do
      Hive::Stages::Artifacts.run_role!(
            role: "producer", task: task, cfg: cfg, prompt: "produce",
            identity: identity, writable_root: writable_root,
            producer_permission_arguments: [ "--permission-profile", "hive-evidence" ]
          )
        end
      end
      assert_equal [ writable_root ], captured.fetch(:add_dirs)
      assert_equal Hive::AgentProfile::WORKSPACE_WRITE_PERMISSION_MODE,
                   captured.fetch(:permission_mode)
      assert_equal [ "--permission-profile", "hive-evidence" ],
                   captured.fetch(:permission_arguments)
    end
  end

  def test_role_security_preflight_semantic_and_recapture_contracts_fail_closed
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      claude = Hive::AgentProfiles.lookup(:claude)
      codex = Hive::AgentProfiles.lookup(:codex)
      no_scope = Object.new
      no_scope.define_singleton_method(:name) { :unsupported }
      no_scope.define_singleton_method(:workspace_write_supported?) { false }
      no_scope.define_singleton_method(:read_only_supported?) { false }

      assert_raises(Hive::ConfigError) do
        Hive::Stages::Artifacts.role_security_kwargs(
          "producer", task: task, cfg: {}, profile: claude, actor_cfg: {}
        )
      end
      assert_raises(Hive::ConfigError) do
        Hive::Stages::Artifacts.role_security_kwargs(
          "producer", task: task, cfg: {}, profile: no_scope, actor_cfg: {},
          writable_root: File.join(task.folder, "proof")
        )
      end
      assert_raises(Hive::ConfigError) do
        Hive::Stages::Artifacts.role_security_kwargs(
          "inference", task: task, cfg: {}, profile: claude,
          actor_cfg: { "permissions" => "yolo" }
        )
      end
      assert_raises(Hive::ConfigError) do
        Hive::Stages::Artifacts.role_security_kwargs(
          "reviewer", task: task, cfg: {}, profile: no_scope, actor_cfg: {}
        )
      end
      assert_equal Hive::AgentProfile::READ_ONLY_PERMISSION_MODE,
                   Hive::Stages::Artifacts.role_security_kwargs(
                     "reviewer", task: task, cfg: {}, profile: codex, actor_cfg: {}
                   ).fetch(:permission_mode)

      assert_raises(Hive::ConfigError) do
        Hive::Stages::Artifacts.preflight_reviewer!(
          {
            "artifacts" => {
              "evidence" => {
                "reviewer" => {
                  "capabilities" => {
                    "proof_kinds" => %w[document], "temporal_video" => true
                  }
                }
              }
            }
          },
          [ { "proof_kind" => "screenshot" } ]
        )
      end
      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.semantic_review_status!([])
      end
      assert_equal "rework", Hive::Stages::Artifacts.semantic_review_status!(
        [ { "verdict" => "blocked" }, { "verdict" => "rework" } ]
      )
      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.merge_candidate_evidence!(
          { "evidence" => [] },
          [ { "claims" => [ "claim-other" ] } ],
          [ { "target_id" => "claim-flow" } ]
        )
      end

      merged = Hive::Stages::Artifacts.merge_candidate_evidence!(
        {
          "evidence" => [
            { "claims" => %w[claim-flow claim-receipt], "summary" => "old" }
          ]
        },
        [ { "claims" => [ "claim-flow" ], "summary" => "new" } ],
        [ { "target_id" => "claim-flow" }, { "target_id" => "claim-receipt" } ]
      )
      assert_equal [
        { "claims" => [ "claim-receipt" ], "summary" => "old" },
        { "claims" => [ "claim-flow" ], "summary" => "new" }
      ], merged

      # Returning replacement evidence for a revised claim replaces ALL prior entries
      # for that claim rather than appending, while leaving unaddressed claims intact.
      multi_replaced = Hive::Stages::Artifacts.merge_candidate_evidence!(
        {
          "evidence" => [
            { "claims" => [ "claim-flow" ], "summary" => "old-part-1" },
            { "claims" => [ "claim-flow" ], "summary" => "old-part-2" },
            { "claims" => [ "claim-receipt" ], "summary" => "accepted" }
          ]
        },
        [ { "claims" => [ "claim-flow" ], "summary" => "complete-replacement" } ],
        [ { "target_id" => "claim-flow" } ]
      )
      assert_equal [
        { "claims" => [ "claim-receipt" ], "summary" => "accepted" },
        { "claims" => [ "claim-flow" ], "summary" => "complete-replacement" }
      ], multi_replaced

      prompt = Hive::Stages::Artifacts.send(
        :render_role_prompt,
        "artifacts_producer_prompt.md.erb",
        task,
        requirement_json: "{}",
        prior_evidence_json: "[]",
        revision_json: "[]",
        verify_metadata_json: "{}",
        capture_tools_json: "{}",
        repair_json: "{}",
        writable_root: File.join(task.folder, "outcome-evidence", "work", "gen", "attempt-02"),
        writable_relative_root: "outcome-evidence/work/gen/attempt-02"
      )
      assert_includes prompt, "25-second wall-clock auto-stop"
      assert_includes prompt, "<web.argv_prefix> record start NAME.webm && <web.argv_prefix> <actions> && <web.argv_prefix> record stop"
      assert_includes prompt, "multiple short focused `video` recordings"
      assert_includes prompt, "a\n`screenshot` alone never substitutes for a `video` claim"
      assert_includes prompt, "supporting\nadmitted entries of another kind"
      assert_includes prompt, "required `proof_kind`"
      refute_includes prompt, "supporting screenshots"
      assert_includes prompt, "retake a tighter or chained clip"
      assert_includes prompt, "new basename"
      assert_includes prompt, "replaces ALL prior evidence entries for that claim ID"
      assert_includes prompt, "does not append"
      assert_includes prompt, "complete evidence set"
      assert_includes prompt, "newly produced under `outcome-evidence/work/gen/attempt-02/`"
      assert_includes prompt, "do not cite prior"
      assert_includes prompt, "prior_evidence_json"
      assert_includes prompt, "current-attempt controller"
      assert_includes prompt, "evidence[].claims"
      assert_includes prompt, "requirement.claims"
      assert_includes prompt, "requirement.exclusions"
      assert_includes prompt, "must NEVER contain IDs from `requirement.exclusions`"
    end
  end

  def test_pi_read_only_roles_use_the_portable_runtime_sandbox
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      worktree = File.join(dir, "worktree")
      FileUtils.mkdir_p(worktree)
      task.define_singleton_method(:worktree_path) { worktree }
      profile = Hive::AgentProfiles.lookup(:pi)
      policy = Struct.new(:permission_mode, :allowed_tools, :disallowed_tools).new(
        nil, %w[Read LS Grep Glob], %w[Edit Write Bash]
      )
      captured = nil
      compile = lambda do |spec, **kwargs|
        captured = { spec: spec, **kwargs }
        policy
      end

      security = with_replaced_singleton_method(
        Hive::WorkflowPackage::RuntimePolicy, :compile_actor, compile
      ) do
        Hive::Stages::Artifacts.role_security_kwargs(
          "inference", task: task, cfg: {}, profile: profile, actor_cfg: {}
        )
      end

      assert_equal "read-only", captured.fetch(:spec)
      assert_equal worktree, captured.fetch(:task_folder)
      assert_equal task.folder, captured.fetch(:package_root)
      assert_same profile, captured.fetch(:profile)
      assert_same policy, security.fetch(:runtime_policy)
      assert_equal %w[Read LS Grep Glob], security.fetch(:allowed_tools)
      assert_equal %w[Edit Write Bash], security.fetch(:disallowed_tools)
    end
  end

  def test_opencode_read_only_roles_use_the_typed_permission_document
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      worktree = File.join(dir, "worktree")
      FileUtils.mkdir_p(worktree)
      task.define_singleton_method(:worktree_path) { worktree }
      profile = Hive::AgentProfiles.lookup(:opencode)

      %w[inference reviewer].each do |role|
        security = Hive::Stages::Artifacts.role_security_kwargs(
          role, task: task, cfg: {}, profile: profile, actor_cfg: {}
        )

        assert_equal Hive::AgentProfile::READ_ONLY_PERMISSION_MODE,
                     security.fetch(:permission_mode), role
        assert_nil security.fetch(:allowed_tools), role
        assert_nil security.fetch(:disallowed_tools), role
        assert_equal [ task.folder, worktree ],
                     security.fetch(:additional_read_roots), role
        assert_empty security.fetch(:additional_write_roots), role
        assert_empty security.fetch(:edit_patterns), role
        assert_empty security.fetch(:bash_patterns), role
      end
    end
  end

  def test_role_json_producer_paths_and_cleanup_roots_are_bounded
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.parse_role_output!("", "inference")
      end
      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.parse_role_output!("{", "inference")
      end
      fenced = <<~OUTPUT
        Evidence for `./bin/verify` captured successfully.

        ```json
        {"evidence":[]}
        ```
      OUTPUT
      assert_equal(
        { "evidence" => [] },
        Hive::Stages::Artifacts.parse_role_output!(fenced, "producer")
      )
      prefixed = <<~OUTPUT
        Capture is complete. Final evidence:

        {"evidence":[]}
      OUTPUT
      assert_equal(
        { "evidence" => [] },
        Hive::Stages::Artifacts.parse_role_output!(prefixed, "producer")
      )
      assert_raises(Hive::Stages::Artifacts::RoleOutputError) do
        Hive::Stages::Artifacts.parse_role_output!(
          "```json\n{\"evidence\":[]}\n```\ntrailing prose", "producer"
        )
      end
      assert_raises(Hive::Stages::Artifacts::RoleOutputError) do
        Hive::Stages::Artifacts.parse_role_output!(
          "Capture is complete.\n\n{\"evidence\":[]}\ntrailing prose", "producer"
        )
      end
      assert_raises(Hive::Stages::Artifacts::RoleOutputError) do
        Hive::Stages::Artifacts.parse_role_output!(
          "```json\n{\"evidence\":[]}\n```\n```json\n{}\n```", "producer"
        )
      end

      writable_root = File.join(task.folder, "outcome-evidence", "work", "generation", "attempt")
      FileUtils.mkdir_p(writable_root)
      evidence = [
        {
          "source" => { "type" => "task" },
          "representations" => [ { "path" => "outside/proof.md" } ]
        }
      ]
      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.ensure_producer_paths!(task, writable_root, evidence)
      end
      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) do
        Hive::Stages::Artifacts.remove_producer_work!(task, task.folder)
      end

      outside = File.join(dir, "outside-proof")
      File.write(outside, "keep")
      link = File.join(writable_root, "link")
      File.symlink(outside, link)
      Hive::Stages::Artifacts.remove_producer_work!(task, link)
      refute File.exist?(link)
      assert_equal "keep", File.read(outside)
      assert_nil Hive::Stages::Artifacts.remove_producer_work!(task, link)
    end
  end

  def test_wrong_kind_accepted_verdict_records_revise_and_recaptures_cleanly
    with_fake_proof_media_tools do
      Dir.mktmpdir("hive-artifacts-stage") do |dir|
        task = make_artifacts_task(dir)
        identity = outcome_identity
        resolver = Struct.new(:value) { def resolve = value }.new(identity)
        store = Hive::Artifacts::OutcomeEvidence::Store.new(
          task: task, project: File.basename(task.project_root),
          controller_binding: -> { { "task_generation" => "1", "recovery_epoch" => 0 } }
        )
        store.define_singleton_method(:materialize_review_context!) { |**| {} }
        toolkit = stub_capture_toolkit
        cfg = {
          "verify" => { "mode" => "disabled" },
          "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } }
        }

        role_counts = Hash.new(0)
        producer_prompts = []
        original = Hive::Stages::Artifacts.method(:run_role!)
        Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, task:, prompt:, writable_root: nil, **|
          role_counts[role] += 1
          case role
          when "inference"
            {
              actor: { "context_id" => "inference-1", "agent" => "codex" },
              output: {
                "claims" => [
                  {
                    "id" => "claim-flow",
                    "statement" => "A buyer finishes checkout and sees confirmation across states.",
                    "proof_kind" => "video",
                    "changed_paths" => identity.fetch("changed_paths")
                  }
                ],
                "exclusions" => []
              }
            }
          when "producer"
            producer_prompts << prompt
            FileUtils.mkdir_p(writable_root)
            relative = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
            evidence = if role_counts[role] == 1
              screenshot_path = File.join(writable_root, "wrong-kind.png")
              FileUtils.cp(File.expand_path("../../fixtures/composer/screenshot-1.png", __dir__), screenshot_path)
              [
                {
                  "kind" => "screenshot",
                  "summary" => "Static screenshot showing the final checkout page.",
                  "claims" => [ "claim-flow" ],
                  "representations" => [
                    { "role" => "original", "media_type" => "image/png", "path" => "#{relative}/wrong-kind.png" },
                    { "role" => "review", "media_type" => "image/png", "path" => "#{relative}/wrong-kind.png" }
                  ]
                }
              ]
            else
              video_path = File.join(writable_root, "flow.webm")
              File.binwrite(video_path, [ 0x1A, 0x45, 0xDF, 0xA3 ].pack("C*") + "hive-webm-fixture")
              [
                {
                  "kind" => "video",
                  "summary" => "Temporal recording showing the full checkout transition.",
                  "claims" => [ "claim-flow" ],
                  "representations" => [
                    { "role" => "original", "media_type" => "video/webm", "path" => "#{relative}/flow.webm" },
                    { "role" => "review", "media_type" => "video/webm", "path" => "#{relative}/flow.webm" }
                  ]
                }
              ]
            end
            {
              actor: { "context_id" => "producer-#{role_counts[role]}", "agent" => "codex" },
              output: { "evidence" => evidence }
            }
          when "reviewer"
            {
              actor: { "context_id" => "reviewer-#{role_counts[role]}", "agent" => "codex" },
              output: {
                "verdicts" => [
                  {
                    "target_id" => "claim-flow",
                    "verdict" => "accepted",
                    "reason" => "The captured evidence clearly shows the checkout confirmation state."
                  }
                ]
              }
            }
          end
        end

        result = Hive::Stages::Artifacts.run_outcome_evidence!(
          task, cfg, identity_resolver: resolver, store: store, capture_toolkit: toolkit
        )

        assert_equal({ commit: "artifacts_collected", status: :complete }, result)
        assert_equal 2, role_counts.fetch("producer")
        assert_equal 2, role_counts.fetch("reviewer")
        assert_equal :complete, Hive::Markers.current(task.state_file).name

        package = store.package
        attempts = package.fetch("attempts")
        assert_equal %w[revise accepted], attempts.map { |attempt| attempt.fetch("status") }
        assert_match(/requires video proof, but the evidence supplied screenshot/, attempts.first.fetch("diagnostic"))
        assert_equal "revise", attempts.first.dig("review", "verdicts", 0, "verdict")
        assert_includes producer_prompts.last, "requires video proof, but the evidence supplied screenshot"
        assert_equal "accepted", package.dig("current", "status")
        assert_equal "accepted", store.current.fetch("status")
      ensure
        Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
      end
    end
  end

  def test_video_claim_with_admitted_video_and_supporting_terminal_is_accepted
    with_fake_proof_media_tools do
      Dir.mktmpdir("hive-artifacts-stage") do |dir|
        task = make_artifacts_task(dir)
        identity = outcome_identity
        resolver = Struct.new(:value) { def resolve = value }.new(identity)
        store = Hive::Artifacts::OutcomeEvidence::Store.new(
          task: task, project: File.basename(task.project_root),
          controller_binding: -> { { "task_generation" => "1", "recovery_epoch" => 0 } }
        )
        store.define_singleton_method(:materialize_review_context!) { |**| {} }
        toolkit = stub_capture_toolkit
        cfg = {
          "verify" => { "mode" => "disabled" },
          "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } }
        }

        roles = []
        original = Hive::Stages::Artifacts.method(:run_role!)
        Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, task:, writable_root: nil, **|
          roles << role
          case role
          when "inference"
            {
              actor: { "context_id" => "inference-1", "agent" => "codex" },
              output: {
                "claims" => [
                  {
                    "id" => "claim-flow",
                    "statement" => "Checkout updates browser status and CLI read-back consistently.",
                    "proof_kind" => "video",
                    "changed_paths" => identity.fetch("changed_paths")
                  }
                ],
                "exclusions" => []
              }
            }
          when "producer"
            FileUtils.mkdir_p(writable_root)
            relative = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
            File.binwrite(
              File.join(writable_root, "flow.webm"),
              [ 0x1A, 0x45, 0xDF, 0xA3 ].pack("C*") + "hive-webm-fixture"
            )
            File.write(
              File.join(writable_root, "readback.cast"),
              %({"version":2,"width":80,"height":24,"timestamp":1}\n[0.1,"o","status=confirmed\\r\\n"]\n)
            )
            File.write(File.join(writable_root, "readback.txt"), "status=confirmed\n")
            {
              actor: { "context_id" => "producer-1", "agent" => "codex" },
              output: {
                "evidence" => [
                  {
                    "kind" => "video",
                    "summary" => "Browser video proving the checkout transition and confirmation.",
                    "claims" => [ "claim-flow" ],
                    "representations" => [
                      { "role" => "original", "media_type" => "video/webm", "path" => "#{relative}/flow.webm" },
                      { "role" => "review", "media_type" => "video/webm", "path" => "#{relative}/flow.webm" }
                    ]
                  },
                  {
                    "kind" => "terminal",
                    "summary" => "Supporting CLI transcript confirming status read-back.",
                    "claims" => [ "claim-flow" ],
                    "representations" => [
                      {
                        "role" => "original",
                        "media_type" => "application/x-asciinema+json",
                        "path" => "#{relative}/readback.cast"
                      },
                      { "role" => "review", "media_type" => "text/plain", "path" => "#{relative}/readback.txt" }
                    ]
                  }
                ]
              }
            }
          when "reviewer"
            {
              actor: { "context_id" => "reviewer-1", "agent" => "codex" },
              output: {
                "verdicts" => [
                  {
                    "target_id" => "claim-flow",
                    "verdict" => "accepted",
                    "reason" => "The video and supporting terminal read-back both confirm the checkout outcome."
                  }
                ]
              }
            }
          end
        end

        result = Hive::Stages::Artifacts.run_outcome_evidence!(
          task, cfg, identity_resolver: resolver, store: store, capture_toolkit: toolkit
        )

        assert_equal({ commit: "artifacts_collected", status: :complete }, result)
        assert_equal %w[inference producer reviewer], roles
        assert_equal :complete, Hive::Markers.current(task.state_file).name

        package = store.package
        assert_equal "accepted", package.dig("current", "status")
        assert_equal 1, package.fetch("attempts").length
        attempt = package.fetch("attempts").first
        assert_equal "accepted", attempt.fetch("status")
        assert_equal %w[video terminal], attempt.fetch("evidence").map { |entry| entry.fetch("kind") }
        expected_hashes = attempt.fetch("evidence").flat_map do |entry|
          entry.fetch("representations").map { |rep| rep.fetch("sha256") }
        end.uniq.sort
        assert_equal expected_hashes, attempt.dig("review", "review_scope_hashes")
        assert_equal "accepted", store.current.fetch("status")
      ensure
        Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
      end
    end
  end

  def test_producer_unknown_and_exclusion_claim_ids_route_into_bounded_repair_before_retention
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      paths = %w[app/checkout.rb test/checkout_test.rb]
      identity = {
        "repository" => nil, "branch" => "demo",
        "implementation_base" => "a" * 40, "merge_base" => "a" * 40,
        "implementation_head" => "b" * 40, "changed_paths" => paths,
        "changed_paths_digest" => Digest::SHA256.hexdigest(paths.join("\0"))
      }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      store = Hive::Artifacts::OutcomeEvidence::Store.new(
        task: task, project: File.basename(task.project_root),
        controller_binding: -> { { "task_generation" => "1", "recovery_epoch" => 0 } }
      )
      store.define_singleton_method(:materialize_review_context!) { |**| {} }
      toolkit = stub_capture_toolkit
      retain_calls = 0
      real_retain = store.method(:retain_candidate!)
      store.define_singleton_method(:retain_candidate!) do |**kwargs|
        retain_calls += 1
        real_retain.call(**kwargs)
      end

      cfg = {
        "verify" => { "mode" => "disabled" },
        "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } }
      }
      producer_prompts = []
      role_counts = Hash.new(0)
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, task:, prompt:, writable_root: nil, **|
        role_counts[role] += 1
        case role
        when "inference"
          {
            actor: { "context_id" => "inference-1", "agent" => "codex" },
            output: {
              "claims" => [
                {
                  "id" => "claim-flow",
                  "statement" => "A buyer can finish checkout and see confirmation.",
                  "proof_kind" => "document",
                  "changed_paths" => [ paths.first ]
                }
              ],
              "exclusions" => [
                {
                  "id" => "exclude-tests",
                  "statement" => "Unit tests support checkout without adding another user surface.",
                  "reason" => "Supporting tests require no standalone artifact.",
                  "changed_paths" => [ paths.last ]
                }
              ]
            }
          }
        when "producer"
          producer_prompts << prompt
          FileUtils.mkdir_p(writable_root)
          relative = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
          if role_counts[role] == 1
            File.write(File.join(writable_root, "proof.md"), "# Checkout proof\n\nConfirmed.\n")
            File.write(File.join(writable_root, "proof.txt"), "Checkout proof: confirmed.\n")
            File.write(File.join(writable_root, "excl.md"), "# Exclusion notes\n\nTests.\n")
            File.write(File.join(writable_root, "excl.txt"), "Exclusion notes.\n")
            evidence = [
              {
                "kind" => "document",
                "summary" => "Document covering the checkout claim and an exclusion ID.",
                "claims" => %w[claim-flow exclude-tests],
                "representations" => [
                  { "role" => "original", "media_type" => "text/markdown", "path" => "#{relative}/proof.md" },
                  { "role" => "review", "media_type" => "text/plain", "path" => "#{relative}/proof.txt" }
                ]
              },
              {
                "kind" => "document",
                "summary" => "Unneeded document targeting an unknown ID.",
                "claims" => %w[unknown-id],
                "representations" => [
                  { "role" => "original", "media_type" => "text/markdown", "path" => "#{relative}/excl.md" },
                  { "role" => "review", "media_type" => "text/plain", "path" => "#{relative}/excl.txt" }
                ]
              }
            ]
          else
            # Reuse the already-written files in writable_root and return only valid requirement.claims IDs.
            evidence = [
              {
                "kind" => "document",
                "summary" => "Document covering the checkout claim.",
                "claims" => %w[claim-flow],
                "representations" => [
                  { "role" => "original", "media_type" => "text/markdown", "path" => "#{relative}/proof.md" },
                  { "role" => "review", "media_type" => "text/plain", "path" => "#{relative}/proof.txt" }
                ]
              }
            ]
          end
          {
            actor: { "context_id" => "producer-#{role_counts[role]}", "agent" => "codex" },
            output: { "evidence" => evidence }
          }
        when "reviewer"
          {
            actor: { "context_id" => "reviewer-1", "agent" => "codex" },
            output: {
              "verdicts" => [
                {
                  "target_id" => "claim-flow", "verdict" => "accepted",
                  "reason" => "The retained document verifies the bounded checkout outcome."
                },
                {
                  "target_id" => "exclude-tests", "verdict" => "accepted",
                  "reason" => "The exclusion covers only supporting tests in the frozen diff."
                }
              ]
            }
          }
        end
      end

      result = Hive::Stages::Artifacts.run_outcome_evidence!(
        task, cfg, identity_resolver: resolver, store: store, capture_toolkit: toolkit
      )

      assert_equal({ commit: "artifacts_collected", status: :complete }, result)
      assert_equal 2, role_counts.fetch("producer")
      assert_equal 1, role_counts.fetch("reviewer")
      assert_equal 1, retain_calls, "retain_candidate! must not run on rejected claim IDs"
      assert_includes producer_prompts.last, "exclude-tests"
      assert_includes producer_prompts.last, "unknown-id"
      assert_includes producer_prompts.last, "requirement.exclusions"
      assert_includes producer_prompts.last, "claim-flow"
      assert_equal "accepted", store.package.dig("current", "status")
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_producer_empty_evidence_and_recapture_non_revision_claims_route_into_bounded_repair
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      paths = %w[app/checkout.rb app/receipt.rb]
      identity = {
        "repository" => nil, "branch" => "demo",
        "implementation_base" => "a" * 40, "merge_base" => "a" * 40,
        "implementation_head" => "b" * 40, "changed_paths" => paths,
        "changed_paths_digest" => Digest::SHA256.hexdigest(paths.join("\0"))
      }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      store = Hive::Artifacts::OutcomeEvidence::Store.new(
        task: task, project: File.basename(task.project_root),
        controller_binding: -> { { "task_generation" => "1", "recovery_epoch" => 0 } }
      )
      store.define_singleton_method(:materialize_review_context!) { |**| {} }
      toolkit = stub_capture_toolkit
      cfg = {
        "verify" => { "mode" => "disabled" },
        "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } }
      }
      producer_prompts = []
      role_counts = Hash.new(0)
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, task:, prompt:, writable_root: nil, **|
        role_counts[role] += 1
        case role
        when "inference"
          {
            actor: { "context_id" => "inference-1", "agent" => "codex" },
            output: {
              "claims" => [
                {
                  "id" => "claim-flow", "statement" => "A buyer can finish checkout and see confirmation.",
                  "proof_kind" => "document", "changed_paths" => [ paths.first ]
                },
                {
                  "id" => "claim-receipt", "statement" => "The receipt preserves the completed order details.",
                  "proof_kind" => "document", "changed_paths" => [ paths.last ]
                }
              ],
              "exclusions" => []
            }
          }
        when "producer"
          producer_prompts << prompt
          FileUtils.mkdir_p(writable_root)
          relative = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
          File.write(File.join(writable_root, "doc.md"), "# Proof\n\nVerified.\n")
          File.write(File.join(writable_root, "doc.txt"), "Proof: verified.\n")
          evidence = case role_counts[role]
          when 1
            []
          when 2
            [
              {
                "kind" => "document", "summary" => "Initial proof covering both claims.",
                "claims" => %w[claim-flow claim-receipt],
                "representations" => [
                  { "role" => "original", "media_type" => "text/markdown", "path" => "#{relative}/doc.md" },
                  { "role" => "review", "media_type" => "text/plain", "path" => "#{relative}/doc.txt" }
                ]
              }
            ]
          when 3
            # Recapture erroneously includes already-accepted claim-receipt.
            [
              {
                "kind" => "document", "summary" => "Recapture naming an already-accepted claim.",
                "claims" => %w[claim-flow claim-receipt],
                "representations" => [
                  { "role" => "original", "media_type" => "text/markdown", "path" => "#{relative}/doc.md" },
                  { "role" => "review", "media_type" => "text/plain", "path" => "#{relative}/doc.txt" }
                ]
              }
            ]
          else
            [
              {
                "kind" => "document", "summary" => "Repaired recapture targeting only claim-flow.",
                "claims" => %w[claim-flow],
                "representations" => [
                  { "role" => "original", "media_type" => "text/markdown", "path" => "#{relative}/doc.md" },
                  { "role" => "review", "media_type" => "text/plain", "path" => "#{relative}/doc.txt" }
                ]
              }
            ]
          end
          {
            actor: { "context_id" => "producer-#{role_counts[role]}", "agent" => "codex" },
            output: { "evidence" => evidence }
          }
        when "reviewer"
          verdicts = if role_counts[role] == 1
            [
              { "target_id" => "claim-flow", "verdict" => "revise", "reason" => "Needs clearer confirmation details." },
              { "target_id" => "claim-receipt", "verdict" => "accepted", "reason" => "Receipt details are clearly proven." }
            ]
          else
            [
              { "target_id" => "claim-flow", "verdict" => "accepted", "reason" => "Recaptured confirmation details are proven." },
              { "target_id" => "claim-receipt", "verdict" => "accepted", "reason" => "Receipt details remain clearly proven." }
            ]
          end
          { actor: { "context_id" => "reviewer-#{role_counts[role]}", "agent" => "codex" }, output: { "verdicts" => verdicts } }
        end
      end

      result = Hive::Stages::Artifacts.run_outcome_evidence!(
        task, cfg, identity_resolver: resolver, store: store, capture_toolkit: toolkit
      )

      assert_equal({ commit: "artifacts_collected", status: :complete }, result)
      assert_equal 4, role_counts.fetch("producer")
      assert_equal 2, role_counts.fetch("reviewer")
      assert_includes producer_prompts[1], "at least one evidence entry"
      assert_includes producer_prompts[3], "claim-receipt"
      assert_includes producer_prompts[3], "allowed revision targets"
      assert_equal "accepted", store.package.dig("current", "status")
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_prefixed_poisoned_unfinalized_candidate_self_heals_and_runs_fresh_producer_on_retry
    Dir.mktmpdir("hive-artifacts-stage") do |dir|
      task = make_artifacts_task(dir)
      paths = %w[app/checkout.rb test/checkout_test.rb]
      identity = {
        "repository" => nil, "branch" => "demo",
        "implementation_base" => "a" * 40, "merge_base" => "a" * 40,
        "implementation_head" => "b" * 40, "changed_paths" => paths,
        "changed_paths_digest" => Digest::SHA256.hexdigest(paths.join("\0"))
      }
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      store = Hive::Artifacts::OutcomeEvidence::Store.new(
        task: task, project: File.basename(task.project_root),
        controller_binding: -> { { "task_generation" => "1", "recovery_epoch" => 0 } }
      )
      store.define_singleton_method(:materialize_review_context!) { |**| {} }
      requirement = store.open_generation!(
        identity: identity,
        claims: [
          {
            "id" => "claim-flow",
            "statement" => "A buyer can finish checkout and see confirmation.",
            "proof_kind" => "document", "changed_paths" => [ paths.first ]
          }
        ],
        exclusions: [
          {
            "id" => "exclude-tests",
            "statement" => "Unit tests support checkout without adding another user surface.",
            "reason" => "Supporting tests require no standalone artifact.",
            "changed_paths" => [ paths.last ]
          }
        ],
        inference: { "context_id" => "inference-1", "agent" => "codex" }
      )
      generation = requirement.fetch("generation")

      # Persist a valid candidate then rewrite its claims to simulate a pre-fix
      # binary that admitted an exclusion ID in candidate.json.
      seed_root = File.join(task.folder, "seed")
      FileUtils.mkdir_p(seed_root)
      File.write(File.join(seed_root, "seed.md"), "# Seed\n\nBody.\n")
      File.write(File.join(seed_root, "seed.txt"), "Seed body.\n")
      store.retain_candidate!(
        generation: generation, attempt_id: "attempt-01-prefixed-poison",
        evidence: [
          {
            "kind" => "document", "summary" => "Pre-fix poisoned candidate.",
            "claims" => %w[claim-flow],
            "representations" => [
              { "role" => "original", "media_type" => "text/markdown", "path" => "seed/seed.md" },
              { "role" => "review", "media_type" => "text/plain", "path" => "seed/seed.txt" }
            ]
          }
        ],
        producer: { "context_id" => "producer-old", "agent" => "codex" }
      )
      poison_dir = File.join(
        task.folder, "outcome-evidence", "generations", generation,
        "retained", "attempt-01-prefixed-poison"
      )
      poison_path = File.join(poison_dir, "candidate.json")
      poison_doc = JSON.parse(File.read(poison_path))
      poison_doc["evidence"][0]["claims"] = %w[claim-flow exclude-tests]
      File.write(poison_path, "#{JSON.generate(poison_doc)}\n")

      toolkit = stub_capture_toolkit
      cfg = {
        "verify" => { "mode" => "disabled" },
        "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } }
      }
      roles = []
      original = Hive::Stages::Artifacts.method(:run_role!)
      Hive::Stages::Artifacts.define_singleton_method(:run_role!) do |role:, task:, writable_root: nil, **|
        roles << role
        case role
        when "producer"
          FileUtils.mkdir_p(writable_root)
          relative = Pathname.new(writable_root).relative_path_from(Pathname.new(task.folder)).to_s
          File.write(File.join(writable_root, "fresh.md"), "# Fresh\n\nVerified.\n")
          File.write(File.join(writable_root, "fresh.txt"), "Fresh verified.\n")
          {
            actor: { "context_id" => "producer-fresh", "agent" => "codex" },
            output: {
              "evidence" => [
                {
                  "kind" => "document", "summary" => "Fresh producer proof.",
                  "claims" => %w[claim-flow],
                  "representations" => [
                    { "role" => "original", "media_type" => "text/markdown", "path" => "#{relative}/fresh.md" },
                    { "role" => "review", "media_type" => "text/plain", "path" => "#{relative}/fresh.txt" }
                  ]
                }
              ]
            }
          }
        when "reviewer"
          {
            actor: { "context_id" => "reviewer-fresh", "agent" => "codex" },
            output: {
              "verdicts" => [
                {
                  "target_id" => "claim-flow", "verdict" => "accepted",
                  "reason" => "The fresh retained document verifies the bounded outcome."
                },
                {
                  "target_id" => "exclude-tests", "verdict" => "accepted",
                  "reason" => "The exclusion covers only supporting test helpers."
                }
              ]
            }
          }
        end
      end

      result = Hive::Stages::Artifacts.run_outcome_evidence!(
        task, cfg, identity_resolver: resolver, store: store, capture_toolkit: toolkit
      )

      assert_equal({ commit: "artifacts_collected", status: :complete }, result)
      assert_equal %w[producer reviewer], roles
      refute File.exist?(poison_dir), "poisoned unfinalized candidate must be purged on retry"
      assert_equal "accepted", store.package.dig("current", "status")
      assert_equal 1, store.package.fetch("attempts").length
    ensure
      Hive::Stages::Artifacts.define_singleton_method(:run_role!, original) if original
    end
  end

  def test_outcome_evidence_roles_and_repair_turns_pass_max_document_bytes_to_spawn_agent
    Dir.mktmpdir("hive-artifacts-cap") do |dir|
      task = make_artifacts_task(dir)
      identity = outcome_identity
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      expected_cap = Hive::Artifacts::OutcomeEvidence::Store::MAX_DOCUMENT_BYTES
      observed = []

      # 1. Inference initial + repair_json turn.
      inference_calls = 0
      valid_inference = JSON.generate(
        "claims" => [
          {
            "id" => "claim-1",
            "statement" => "The requested demo feature is visible in the committed source.",
            "proof_kind" => "document",
            "changed_paths" => [ "app/checkout.rb" ]
          }
        ],
        "exclusions" => []
      )
      inference_spawn = lambda do |_task, agent_custody:, **kwargs|
        inference_calls += 1
        observed << [ :inference, inference_calls, kwargs.fetch(:final_message_max_bytes) ]
        agent_custody.call do
          {
            status: :ok,
            final_message: inference_calls == 1 ? "{not-json" : valid_inference,
            final_message_truncated: false
          }
        end
      end
      store = Object.new
      store.define_singleton_method(:open_generation!) { |**attrs| attrs }

      with_replaced_singleton_method(Hive::Artifacts::OutcomeEvidence::Identity, :new, ->(**) { resolver }) do
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, inference_spawn) do
          Hive::Stages::Artifacts.infer_requirement!(
            task: task, cfg: {}, identity: identity, store: store, review_context: {}
          )
        end

        # 2. Producer initial + repair_json turn.
        producer_calls = 0
        producer_spawn = lambda do |_task, agent_custody:, **kwargs|
          producer_calls += 1
          observed << [ :producer, producer_calls, kwargs.fetch(:final_message_max_bytes) ]
          agent_custody.call do
            {
              status: :ok,
              final_message: producer_calls == 1 ? '{"wrong":[]}' : '{"evidence":[]}',
              final_message_truncated: false
            }
          end
        end
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, producer_spawn) do
          Hive::Stages::Artifacts.run_producer!(
            task: task, cfg: {}, identity: identity,
            prompt_values: {
              requirement_json: "{}", prior_evidence_json: "[]", revision_json: "[]",
              capture_tools_json: "{}", verify_metadata_json: "{}",
              writable_root: File.join(task.folder, "evidence"),
              writable_relative_root: "evidence"
            },
            writable_root: File.join(task.folder, "evidence"),
            launch_environment: nil, producer_add_dirs: [],
            producer_permission_arguments: nil, producer_runtime_policy: nil
          ) { |candidate, _actor| candidate }
        end

        # 3. Reviewer initial + repair_json turn.
        reviewer_calls = 0
        valid_review = JSON.generate(
          "verdicts" => [
            {
              "target_id" => "claim-1",
              "verdict" => "accepted",
              "reason" => "Retained proof matches the frozen implementation head and covers the claim."
            }
          ]
        )
        reviewer_spawn = lambda do |_task, agent_custody:, **kwargs|
          reviewer_calls += 1
          observed << [ :reviewer, reviewer_calls, kwargs.fetch(:final_message_max_bytes) ]
          agent_custody.call do
            {
              status: :ok,
              final_message: reviewer_calls == 1 ? "{not-json" : valid_review,
              final_message_truncated: false
            }
          end
        end
        with_replaced_singleton_method(Hive::Stages::Base, :spawn_agent, reviewer_spawn) do
          Hive::Stages::Artifacts.run_reviewer!(
            task: task, cfg: {}, identity: identity,
            requirement: { "claims" => [] }, evidence: [], review_context: {}
          )
        end
      end

      assert_equal(
        [
          [ :inference, 1, expected_cap ],
          [ :inference, 2, expected_cap ],
          [ :producer, 1, expected_cap ],
          [ :producer, 2, expected_cap ],
          [ :reviewer, 1, expected_cap ],
          [ :reviewer, 2, expected_cap ]
        ],
        observed
      )
    end
  end

  def test_run_role_and_collect_handle_large_json_up_to_256kib_and_fail_closed_above
    Dir.mktmpdir("hive-artifacts-real-cap") do |dir|
      task = make_artifacts_task(dir)
      source = File.join(dir, "worktree")
      FileUtils.mkdir_p(source)
      task.define_singleton_method(:worktree_path) { source }
      identity = outcome_identity
      resolver = Struct.new(:value) { def resolve = value }.new(identity)
      limit = Hive::Artifacts::OutcomeEvidence::Store::MAX_DOCUMENT_BYTES
      payload_file = File.join(dir, "codex-payload.jsonl")
      bin = File.join(dir, "fake-codex-artifacts")
      File.write(bin, <<~RUBY)
        #!/usr/bin/env ruby
        if ARGV.include?("--version")
          puts "codex-cli 0.147.0"
          exit 0
        end
        $stdin.read
        print File.binread(#{payload_file.inspect})
      RUBY
      File.chmod(0o755, bin)
      cfg = {
        "artifacts" => { "agent" => "codex" },
        "agents" => { "codex" => { "bin" => bin } }
      }

      build_inference_json = lambda do |target_bytes, utf8_tail: ""|
        prefix = '{"claims":[],"exclusions":[],"padding":"'
        suffix = '"}'
        filler_len = target_bytes - prefix.bytesize - utf8_tail.bytesize - suffix.bytesize
        "#{prefix}#{'x' * filler_len}#{utf8_tail}#{suffix}"
      end

      with_replaced_singleton_method(Hive::Artifacts::OutcomeEvidence::Identity, :new, ->(**) { resolver }) do
        # > 64 KiB and exact 256 KiB (including multi-byte UTF-8) succeed end-to-end through spawn_agent + Agent.
        [
          build_inference_json.call(100 * 1024),
          build_inference_json.call(limit, utf8_tail: "é€🚀")
        ].each do |valid_json|
          File.binwrite(
            payload_file,
            "#{JSON.generate("type" => "item.completed", "item" => { "type" => "agent_message", "text" => valid_json })}\n"
          )
          result = Hive::Stages::Artifacts.run_role!(
            role: "inference", task: task, cfg: cfg, prompt: "infer", identity: identity
          )
          assert_equal [], result.dig(:output, "claims")
          assert_equal [], result.dig(:output, "exclusions")
        end

        # > 256 KiB (including multi-byte UTF-8 boundary) triggers :structured_truncated -> outcome_evidence_invalid.
        oversized_json = build_inference_json.call(limit + 1, utf8_tail: "🚀")
        assert_equal limit + 1, oversized_json.bytesize
        assert_operator oversized_json.length, :<, limit
        File.binwrite(
          payload_file,
          "#{JSON.generate("type" => "item.completed", "item" => { "type" => "agent_message", "text" => oversized_json })}\n"
        )
        store = Object.new
        store.define_singleton_method(:accepted_for_identity?) { |_| false }
        store.define_singleton_method(:blocked_for_identity?) { |_| false }
        store.define_singleton_method(:rework_for_identity?) { |_| false }
        store.define_singleton_method(:requirement_for_identity) { |_| nil }
        store.define_singleton_method(:materialize_review_context!) { |**| {} }

        with_replaced_singleton_method(Hive::Artifacts::OutcomeEvidence::Store, :new, ->(**) { store }) do
          outcome = Hive::Stages::Artifacts.collect!(task, cfg)
          assert_equal({ commit: "error", status: :error }, outcome)
          marker = Hive::Markers.current(task.state_file)
          assert_equal :error, marker.name
          assert_equal "outcome_evidence_invalid", marker.attrs.fetch("reason")
          assert_includes marker.attrs.fetch("diagnostic"), "inference output was truncated"
        end
      end
    end
  end

  private

  def stub_capture_toolkit
    toolkit = Object.new
    toolkit.define_singleton_method(:prepare!) { |**| {} }
    toolkit.define_singleton_method(:launch_environment) { nil }
    toolkit.define_singleton_method(:producer_add_dirs) { [] }
    toolkit.define_singleton_method(:producer_permission_arguments) { nil }
    toolkit.define_singleton_method(:producer_runtime_policy) { nil }
    toolkit.define_singleton_method(:drain_mailbox!) { nil }
    toolkit.define_singleton_method(:verify_session_health!) { |_candidate| true }
    toolkit.define_singleton_method(:verify_captures!) { |_candidate| true }
    toolkit.define_singleton_method(:close) { |proof_snapshots: {}| true }
    toolkit
  end

  def with_fake_proof_media_tools
    Dir.mktmpdir("hive-artifacts-media-tools") do |root|
      fake_bin = File.join(root, "bin")
      FileUtils.mkdir_p(fake_bin)
      fixture_png = File.expand_path("../../fixtures/composer/screenshot-1.png", __dir__)
      tool = <<~SH
        #!/bin/sh
        name=$(basename "$0")
        [ "$name" = "tesseract" ] && exit 0
        input=""
        prev=""
        for arg in "$@"; do
          [ "$prev" = "-i" ] && input="$arg"
          prev="$arg"
          last="$arg"
        done
        [ -z "$input" ] && input="$last"
        magic=$(od -An -tx1 -N4 "$input" 2>/dev/null | tr -d ' \\n')
        case "$magic" in
          89504e47) type=png ;;
          1a45dfa3) type=webm ;;
          *) exit 1 ;;
        esac
        if [ "$name" = "ffprobe" ]; then
          if [ "$type" = "png" ]; then
            printf '{"streams":[{"codec_name":"png","codec_type":"video"}],"format":{"format_name":"png_pipe","duration":"0"}}\\n'
          else
            printf '{"streams":[{"codec_name":"vp8","codec_type":"video"}],"format":{"format_name":"matroska,webm","duration":"0.2"}}\\n'
          fi
        elif [ "$name" = "ffmpeg" ]; then
          case "$last" in
            *.png)
              out=$(printf '%s' "$last" | sed 's/%03d/001/')
              cp #{Shellwords.escape(fixture_png)} "$out"
              ;;
          esac
        fi
      SH
      %w[ffprobe ffmpeg tesseract].each do |name|
        path = File.join(fake_bin, name)
        File.write(path, tool)
        FileUtils.chmod(0o755, path)
      end
      with_env("PATH" => [ fake_bin, ENV.fetch("PATH", "") ].join(File::PATH_SEPARATOR)) { yield }
    end
  end

  def outcome_identity
    paths = [ "app/checkout.rb" ]
    {
      "repository" => nil, "branch" => "demo",
      "implementation_base" => "a" * 40, "merge_base" => "a" * 40,
      "implementation_head" => "b" * 40, "changed_paths" => paths,
      "changed_paths_digest" => Digest::SHA256.hexdigest(paths.join("\0"))
    }
  end

  def outcome_requirement(identity)
    {
      "generation" => "c" * 64, "implementation" => identity,
      "claims" => [
        {
          "id" => "claim-flow",
          "statement" => "A buyer can finish checkout and see confirmation.",
          "proof_kind" => "document", "changed_paths" => [ "app/checkout.rb" ]
        }
      ],
      "exclusions" => [],
      "inference" => { "context_id" => "inference-1", "agent" => "claude" }
    }
  end

  def accepted_pointer(generation)
    { "generation" => generation, "attempt_id" => "attempt-accepted" }
  end

  def blocked_pointer(generation, reason: "capability_blocked")
    {
      "generation" => generation, "reason" => reason,
      "recovery_digest" => "d" * 64, "attempt_count" => 0,
      "failed_targets" => [ "claim-flow" ]
    }
  end

  def terminal_store(requirement, attempts, published)
    store = Object.new
    store.define_singleton_method(:accepted_for_identity?) { |_value| false }
    store.define_singleton_method(:blocked_for_identity?) { |_value| false }
    store.define_singleton_method(:rework_for_identity?) { |_value| false }
    store.define_singleton_method(:requirement_for_identity) { |_value| requirement }
    store.define_singleton_method(:accepted?) { |generation:| false }
    store.define_singleton_method(:attempts) { |generation:| attempts }
    store.define_singleton_method(:publish_blocked!) do |**input|
      published << input.merge(publication: :blocked)
      blocked_pointer = {
        "generation" => input.fetch(:generation), "reason" => input.fetch(:reason),
        "recovery_digest" => "d" * 64,
        "attempt_count" => input.fetch(:attempt_ids).length,
        "failed_targets" => input.fetch(:failed_targets)
      }
      blocked_pointer
    end
    store.define_singleton_method(:publish_rework!) do |**input|
      published << input.merge(
        publication: :rework,
        reason: Hive::Artifacts::OutcomeEvidence::Store::REWORK_REASON
      )
      {
        "generation" => input.fetch(:generation),
        "reason" => Hive::Artifacts::OutcomeEvidence::Store::REWORK_REASON,
        "recovery_digest" => "d" * 64,
        "attempt_count" => input.fetch(:attempt_ids).length,
        "failed_targets" => input.fetch(:failed_targets)
      }
    end
    store
  end

  def plain_hash(value)
    JSON.parse(JSON.generate(value), object_class: Hash)
  end

  def self.evidence_descriptor(relative, claim_id, digest_char)
    {
      "kind" => "document", "claims" => [ claim_id ],
      "representations" => [
        { "path" => "#{relative}/#{claim_id}.md", "sha256" => digest_char * 64 },
        { "path" => "#{relative}/#{claim_id}.txt", "sha256" => digest_char.next * 64 }
      ]
    }
  end

  def artifacts_journal_append(task_folder, event_id)
    record = Hive::TaskJournal::Envelope.authoritative(
      {
        event_id: event_id, event_type: "activity_recorded",
        task: { "slug" => File.basename(task_folder) }, stage: "7-artifacts",
        attempt_id: "attempt-1", task_generation: 1, reason: "observed",
        provenance: { "source" => "github" }
      }
    )
    Hive::WorkLedger.journal(
      path: File.join(task_folder, Hive::TaskJournal::JOURNAL_BASENAME),
      lock_path: File.join(task_folder, Hive::TaskJournal::LOCK_BASENAME),
      record_id: ->(entry) { entry.fetch("event_id") }
    ).append([ record ])
  end

  def make_artifacts_task(dir)
    folder = File.join(dir, ".hive-state", "stages", "7-artifacts", "demo-260522-aaaa")
    FileUtils.mkdir_p(folder)
    Hive::Task.new(folder)
  end

  def media_manifest_path(task)
    File.join(task.folder, "media", "manifest.json")
  end

  def write_manifest(task, manifest)
    media_dir = File.join(task.folder, "media")
    FileUtils.mkdir_p(media_dir)
    File.write(media_manifest_path(task), "#{JSON.pretty_generate(manifest)}\n")
  end
end
