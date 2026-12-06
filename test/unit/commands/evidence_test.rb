require "test_helper"
require "hive/commands/evidence"
require "hive/commands/review_grant"
require_relative "../../support/review_grant_fixture"

class CommandsEvidenceTest < Minitest::Test
  include HiveTestHelper
  include ReviewGrantFixture

  FakeTask = Data.define(
    :folder, :slug, :project_root, :project_name, :state_file
  )

  def test_recover_requires_the_exact_blocked_marker_and_advances_one_epoch
    with_tmp_dir do |dir|
      task = fake_task(dir)
      pointer = blocked_package(task)
      Hive::Markers.set(
        task.state_file, :error,
        reason: "outcome_evidence_capability_blocked",
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest")
      )

      command = Hive::Commands::Evidence.new(
        "recover", task.slug,
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest"),
        task_resolver: -> { task }
      )
      out, = capture_io { command.call }

      assert_includes out, "recovery epoch advanced to 1"
      marker = Hive::Markers.current(task.state_file)
      assert_equal "outcome_evidence_recovery_ready", marker.attrs.fetch("reason")
      assert_equal "1", marker.attrs.fetch("recovery_epoch")

      stale = Hive::Commands::Evidence.new(
        "recover", task.slug,
        generation: pointer.fetch("generation"), recovery_digest: "a" * 64,
        task_resolver: -> { task }
      )
      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) { stale.call }
    end
  end

  def test_recover_revalidates_the_complete_blocked_package_before_advancing
    with_tmp_dir do |dir|
      task = fake_task(dir)
      pointer = blocked_package(task)
      Hive::Markers.set(
        task.state_file, :error,
        reason: "outcome_evidence_capability_blocked",
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest")
      )
      current_path = File.join(task.folder, "outcome-evidence", "current.json")
      tampered = JSON.parse(File.read(current_path))
      tampered["failed_targets"] = [ "claim-other" ]
      File.write(current_path, JSON.generate(tampered) << "\n")
      command = Hive::Commands::Evidence.new(
        "recover", task.slug,
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest"),
        task_resolver: -> { task }
      )

      assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) { command.call }
      refute File.exist?(File.join(task.folder, "outcome-evidence", "recovery.json"))
      marker = Hive::Markers.current(task.state_file)
      assert_equal "outcome_evidence_capability_blocked", marker.attrs.fetch("reason")
    end
  end

  def test_recover_validates_arguments_resolves_normally_and_emits_json
    digest = "a" * 64
    invalid = [
      [ "unknown", "demo-task", digest, digest ],
      [ "recover", nil, digest, digest ],
      [ "recover", "demo-task", "short", digest ],
      [ "recover", "demo-task", digest, "short" ]
    ]
    invalid.each do |subcommand, target, generation, recovery_digest|
      command = Hive::Commands::Evidence.new(
        subcommand, target, generation: generation, recovery_digest: recovery_digest,
        task_resolver: -> { flunk "invalid arguments must fail before task resolution" }
      )
      assert_raises(Hive::UsageError) { command.call }
    end

    with_tmp_dir do |dir|
      task = fake_task(dir)
      pointer = blocked_package(task)
      Hive::Markers.set(
        task.state_file, :error,
        reason: "outcome_evidence_capability_blocked",
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest")
      )
      resolver = Object.new
      resolver.define_singleton_method(:resolve) { task }
      calls = []
      factory = lambda do |target, project_filter:, stage_filter:|
        calls << [ target, project_filter, stage_filter ]
        resolver
      end
      command = Hive::Commands::Evidence.new(
        "recover", task.slug, project: "demo", stage: "7-artifacts", json: true,
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest")
      )

      out, = with_replaced_singleton_method(Hive::TaskResolver, :new, factory) do
        capture_io { command.call }
      end
      assert_equal "recovery_ready", JSON.parse(out).fetch("status")
      assert_equal [ [ task.slug, "demo", "7-artifacts" ] ], calls
    end
  end

  def test_recover_rejects_a_nonblocked_current_pointer
    with_tmp_dir do |dir|
      task = fake_task(dir)
      generation = "a" * 64
      recovery_digest = "b" * 64
      Hive::Markers.set(
        task.state_file, :error,
        reason: "outcome_evidence_capability_blocked",
        generation: generation, recovery_digest: recovery_digest
      )
      package = {
        "current" => { "status" => "accepted" },
        "requirement" => { "task_generation" => "1" }
      }
      store = Object.new
      store.define_singleton_method(:package) { package }
      command = Hive::Commands::Evidence.new(
        "recover", task.slug, generation: generation, recovery_digest: recovery_digest,
        task_resolver: -> { task }
      )

      replacement = ->(**) { store }
      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Store, :new, replacement
      ) do
        assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) { command.call }
      end
    end
  end

  def test_rework_exactly_revalidates_records_and_rewinds_through_approve
    with_tmp_dir do |dir|
      task = fake_task(dir)
      package = rework_package
      pointer = package.fetch("current")
      Hive::Markers.set(
        task.state_file, :error,
        reason: "outcome_evidence_implementation_rework",
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest")
      )
      reviews = File.join(task.folder, "reviews")
      FileUtils.mkdir_p(reviews)
      %w[codex-ce-code-review-01.md escalations-01.md fix-success-01.md codex-ce-code-review-02.md].each do |name|
        File.write(File.join(reviews, name), "pass\n")
      end
      File.write(File.join(reviews, "suppressed.md"), "kept\n")
      store = Object.new
      store.define_singleton_method(:package) { package }
      approve_calls = []
      approve_factory = lambda do |target, **options|
        approve_calls << [ target, options ]
        Object.new.tap do |command|
          command.define_singleton_method(:call) do
            options.fetch(:observation_guard).call(task)
            options.fetch(:post_rearm_mutation).call(task)
            { "ok" => true }
          end
        end
      end
      command = Hive::Commands::Evidence.new(
        "rework", task.slug, json: true,
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest"),
        task_resolver: -> { task }
      )

      out, = with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Store, :new, ->(**) { store }
      ) do
        with_replaced_singleton_method(
          Hive::Commands::Approve, :new, approve_factory
        ) do
          capture_io { command.call }
        end
      end
      payload = JSON.parse(out)

      assert_equal "rework_started", payload.fetch("status")
      assert_equal 1, payload.fetch("rework_sequence")
      assert_equal "4-execute", payload.fetch("stage")
      target, options = approve_calls.fetch(0)
      assert_equal task.folder, target
      assert_equal "7-artifacts", options.fetch(:from)
      assert_equal "4-execute", options.fetch(:to)
      assert options.fetch(:quiet)
      receipt = JSON.parse(File.read(File.join(
        task.folder, "outcome-evidence", "reworks", "rework-01.json"
      )))
      assert_equal pointer.fetch("generation"), receipt.fetch("generation")
      # The reworked code gets a fresh review: earlier passes leave the
      # pass-numbered top level (so max_passes restarts) but are kept.
      assert_empty Dir[File.join(reviews, "*-0*.md")]
      assert_equal %w[codex-ce-code-review-01.md codex-ce-code-review-02.md escalations-01.md fix-success-01.md],
                   Dir.children(File.join(reviews, "archive", "rework-01")).sort
      assert File.exist?(File.join(reviews, "suppressed.md")), "non-pass files stay in place"

      plain = Hive::Commands::Evidence.new("rework", task.slug)
      plain_out, = capture_io { plain.send(:emit_rework, payload) }
      assert_includes plain_out, "returned #{task.slug} to 4-execute"
      assert_includes plain_out, "rework sequence: 1"

      quiet = Hive::Commands::Evidence.new("rework", task.slug, quiet: true)
      assert_equal payload, quiet.send(:emit_rework, payload)
    end
  end

  def test_rework_rejects_a_rotated_marker_before_recording_or_rewinding
    with_tmp_dir do |dir|
      task = fake_task(dir)
      package = rework_package
      pointer = package.fetch("current")
      Hive::Markers.set(
        task.state_file, :error,
        reason: "outcome_evidence_review_blocked",
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest")
      )
      store = Object.new
      store.define_singleton_method(:package) { package }
      approve_factory = lambda do |_target, **options|
        Object.new.tap do |command|
          command.define_singleton_method(:call) do
            options.fetch(:observation_guard).call(task)
          end
        end
      end
      command = Hive::Commands::Evidence.new(
        "rework", task.slug,
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest"),
        task_resolver: -> { task }, approve_factory: approve_factory
      )

      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Store, :new, ->(**) { store }
      ) do
        assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) { command.call }
      end
      refute File.exist?(File.join(task.folder, "outcome-evidence", "reworks"))
    end
  end

  def test_archive_review_passes_includes_extended_passes_and_budget_receipts_but_retains_audit
    with_tmp_dir do |dir|
      task = fake_task(dir)
      reviews = File.join(task.folder, "reviews")
      FileUtils.mkdir_p(reviews)
      archived = [
        "codex-100.md", "escalations-0100.md", "fix-success-100.md",
        "review-grant-#{'a' * 64}.json", "review-completion-#{'b' * 64}-01.json"
      ]
      retained = [ "suppressed.md", "review-grant-malformed.json", "review-completion-malformed-01.json" ]
      (archived + retained).each { |name| File.write(File.join(reviews, name), name) }
      audit = File.join(task.folder, "review-budget", "audit.jsonl")
      FileUtils.mkdir_p(File.dirname(audit))
      File.write(audit, "retained audit\n")

      command = Hive::Commands::Evidence.new("rework", task.slug)
      expiries = []
      budget = Object.new
      budget.define_singleton_method(:record_expiry!) { |reason:| expiries << reason }
      with_replaced_singleton_method(Hive::ReviewBudget, :new, ->(**) { budget }) do
        command.send(:archive_review_passes!, task, 2)
      end

      assert_equal [ "review_reset" ], expiries
      assert_equal archived.sort, Dir.children(File.join(reviews, "archive", "rework-02")).sort
      assert_equal retained.sort, (Dir.children(reviews) - [ "archive" ]).sort
      assert_equal "retained audit\n", File.read(audit)
    end
  end

  def test_archive_review_passes_archives_budget_receipts_even_without_markdown_passes
    with_tmp_dir do |dir|
      task = fake_task(dir)
      reviews = File.join(task.folder, "reviews")
      FileUtils.mkdir_p(reviews)
      receipt = "review-grant-#{'a' * 64}.json"
      File.write(File.join(reviews, receipt), "grant\n")

      command = Hive::Commands::Evidence.new("rework", task.slug)
      budget = Object.new
      budget.define_singleton_method(:record_expiry!) { |reason:| reason }
      with_replaced_singleton_method(Hive::ReviewBudget, :new, ->(**) { budget }) do
        command.send(:archive_review_passes!, task, 1)
      end

      refute File.exist?(File.join(reviews, receipt))
      assert_equal "grant\n", File.read(File.join(reviews, "archive", "rework-01", receipt))
    end
  end

  def test_review_rework_records_expiry_before_archiving_an_intact_grant
    with_review_grant_task do |task, _cfg|
      budget = Hive::ReviewBudget.new(task: task, project: task.project_name)
      capture_io do
        Hive::Commands::ReviewGrant.new(task.folder, project: task.project_name,
          passes: 1, reason: "Finish accepted fixes", evidence_token: budget.observe.evidence_token).call
      end
      command = Hive::Commands::Evidence.new("rework", task.slug)
      Hive::Lock.with_task_lock(task.folder, create: false) do
        command.send(:archive_review_passes!, task, 1)
      end

      assert_equal %w[grant expiry], File.readlines(budget.audit_path).map { |line| JSON.parse(line).fetch("event") }
      refute budget.present?
      assert_equal 1, Dir[File.join(task.reviews_dir, "archive", "rework-01", "review-grant-*.json")].length
    end
  end

  def test_rework_rejects_a_mismatched_pointer_and_a_missing_authorization
    with_tmp_dir do |dir|
      task = fake_task(dir)
      package = rework_package
      pointer = package.fetch("current")
      Hive::Markers.set(
        task.state_file, :error,
        reason: "outcome_evidence_implementation_rework",
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest")
      )
      store = Object.new
      store.define_singleton_method(:package) do
        package.merge("current" => pointer.merge("reason" => "review_blocked"))
      end
      approve_factory = lambda do |_target, **options|
        Object.new.tap do |approve|
          approve.define_singleton_method(:call) do
            options.fetch(:observation_guard).call(task)
          end
        end
      end
      command = Hive::Commands::Evidence.new(
        "rework", task.slug,
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest"),
        task_resolver: -> { task }, approve_factory: approve_factory
      )

      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Store, :new, ->(**) { store }
      ) do
        error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) { command.call }
        assert_match(/does not match/, error.message)
      end
    end

    with_tmp_dir do |dir|
      task = fake_task(dir)
      package = rework_package
      pointer = package.fetch("current")
      Hive::Markers.set(
        task.state_file, :error,
        reason: "outcome_evidence_implementation_rework",
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest")
      )
      store = Object.new
      store.define_singleton_method(:package) { package }
      approve_factory = lambda do |_target, **options|
        Object.new.tap do |approve|
          approve.define_singleton_method(:call) do
            options.fetch(:observation_guard).call(task)
          end
        end
      end
      command = Hive::Commands::Evidence.new(
        "rework", task.slug,
        generation: pointer.fetch("generation"),
        recovery_digest: pointer.fetch("recovery_digest"),
        task_resolver: -> { task }, approve_factory: approve_factory
      )

      with_replaced_singleton_method(
        Hive::Artifacts::OutcomeEvidence::Store, :new, ->(**) { store }
      ) do
        error = assert_raises(Hive::Artifacts::OutcomeEvidence::StoreError) { command.call }
        assert_match(/did not record/, error.message)
      end
    end
  end

  def test_terminal_capture_is_controller_scoped_and_returns_ready_descriptors
    requests = []
    response = {
      "ok" => true, "status" => 0,
      "payload" => {
        "status" => "captured", "exit_status" => 0,
        "representations" => [
          { "role" => "original", "path" => "work/demo.cast" },
          { "role" => "review", "path" => "work/demo.txt" }
        ]
      }
    }
    with_capture_mailbox(->(request) { requests << request; response }) do |environment|
      command = Hive::Commands::Evidence.new(
        "terminal", "demo", json: true,
        command: [ RbConfig.ruby, "-e", "puts 'captured'" ],
        environment: environment
      )

      out, = capture_io { command.call }
      payload = JSON.parse(out)

      assert_equal "captured", payload.fetch("status")
      assert_equal 0, payload.fetch("exit_status")
      assert_equal %w[original review],
                   payload.fetch("representations").map { |row| row.fetch("role") }
      assert_equal "terminal", requests.first.fetch("operation")
      assert_equal "demo", requests.first.fetch("name")
      assert_equal [ RbConfig.ruby, "-e", "puts 'captured'" ],
                   requests.first.fetch("argv")
    end
  end

  def test_terminal_capture_validates_names_and_prints_plain_output
    response = {
      "ok" => true, "status" => 0,
      "payload" => {
        "status" => "captured", "exit_status" => 0,
        "representations" => [
          { "role" => "original", "path" => "work/plain.cast" },
          { "role" => "review", "path" => "work/plain.txt" }
        ]
      }
    }
    with_capture_mailbox(->(_request) { response }) do |environment|
      out, = capture_io do
        Hive::Commands::Evidence.new(
          "terminal", "plain", command: [ "true" ],
          environment: environment
        ).call
      end
      assert_includes out, "recorded terminal evidence"
      assert_includes out, "review:"
      assert_includes out, "exit: 0"
    end

    assert_raises(Hive::UsageError) do
      Hive::Commands::Evidence.new(
        "terminal", "../bad", command: [ "true" ], environment: {}
      ).call
    end
  end

  def test_restart_uses_the_controller_mailbox_and_bounded_launch_budget
    handler = ->(request) do
      assert_equal({ "operation" => "restart" }, request)
      { "ok" => true, "payload" => { "status" => "ready", "instance_id" => "second" } }
    end
    with_capture_mailbox(handler) do |environment|
      command = Hive::Commands::Evidence.new(
        "restart", nil, json: true, environment: environment.merge("HIVE_EVIDENCE_RESTART_TIMEOUT_SEC" => "645")
      )
      assert_equal 645, command.send(:gateway_timeout)
      out, = capture_io { command.call }
      assert_equal "second", JSON.parse(out).fetch("instance_id")
    end
    assert_equal 165, Hive::Commands::Evidence.new("restart", nil, environment: {}).send(:gateway_timeout)
    assert_raises(Hive::UsageError) { Hive::Commands::Evidence.new("restart", "unexpected").call }
    assert_raises(Hive::UsageError) do
      Hive::Commands::Evidence.new("restart", nil, environment: { "HIVE_EVIDENCE_RESTART_TIMEOUT_SEC" => "-1" }).send(:gateway_timeout)
    end
  end

  def test_project_server_is_controller_scoped_and_returns_readiness
    requests = []
    response = {
      "ok" => true, "status" => 0,
      "payload" => {
        "driver" => "hive-project-server", "status" => "ready",
        "app_port" => 45_678, "app_endpoint" => "http://127.0.0.1:45678"
      }
    }
    with_capture_mailbox(->(request) { requests << request; response }) do |environment|
      command = Hive::Commands::Evidence.new(
        "server", "bin/rails", json: true,
        command: [ "server", "-p", "45678" ], environment: environment
      )

      out, = capture_io { command.call }
      payload = JSON.parse(out)

      assert_equal "ready", payload.fetch("status")
      assert_equal "server", requests.first.fetch("operation")
      assert_equal [ "bin/rails", "server", "-p", "45678" ],
                   requests.first.fetch("argv")

      plain = Hive::Commands::Evidence.new(
        "server", "bin/rails", command: [ "server", "-p", "45678" ],
        environment: environment
      )

      out, = capture_io { plain.call }

      assert_includes out, "ready at http://127.0.0.1:45678"
    end

    assert_raises(Hive::UsageError) do
      Hive::Commands::Evidence.new("server", nil, environment: {}).call
    end
  end

  def test_terminal_and_browser_runtime_failures_are_usage_errors
    failed = ->(_request) do
      { "ok" => false, "status" => 64, "error" => "capture failed" }
    end
    with_capture_mailbox(failed) do |environment|
      error = assert_raises(Hive::UsageError) do
        Hive::Commands::Evidence.new(
          "terminal", "failed", command: [ "true" ], environment: environment
        ).call
      end
      assert_match(/capture failed/, error.message)

      error = assert_raises(Hive::UsageError) do
        Hive::Commands::Evidence.new(
          "browser", "snapshot", environment: environment
        ).call
      end
      assert_match(/capture failed/, error.message)
    end

    assert_raises(Hive::UsageError) do
      Hive::Commands::Evidence.new(
        "browser", "snapshot", environment: {}
      ).call
    end
  end

  def test_browser_gateway_response_is_bounded_complete_and_successful
    oversized = ->(_request) do
      { "ok" => true, "status" => 0, "stdout" => "x" * (600 * 1024), "stderr" => "" }
    end
    with_capture_mailbox(oversized) do |environment|
      error = assert_raises(Hive::UsageError) do
        Hive::Commands::Evidence.new(
          "browser", "snapshot", environment: environment
        ).call
      end
      assert_match(/oversized/, error.message)
    end

    incomplete = ->(_request) { { "ok" => true } }
    with_capture_mailbox(incomplete) do |environment|
      error = assert_raises(Hive::UsageError) do
        Hive::Commands::Evidence.new(
          "browser", "snapshot", environment: environment
        ).call
      end
      assert_match(/browser gateway is unavailable/, error.message)
    end

    success = ->(request) do
      assert_equal [ "snapshot", "-i" ], request.fetch("argv")
      { "ok" => true, "status" => 0, "stdout" => "ready\n", "stderr" => "" }
    end
    with_capture_mailbox(success) do |environment|
      out, = capture_io do
        Hive::Commands::Evidence.new(
          "browser", "snapshot", command: [ "-i" ], environment: environment
        ).call
      end
      assert_equal "ready\n", out
    end
  end

  private

  def fake_task(dir)
    folder = File.join(dir, ".hive-state", "stages", "7-artifacts", "demo-task")
    FileUtils.mkdir_p(folder)
    Hive::TaskMeta.write(folder, id: 42, slug: "demo-task", display_name: nil)
    prepare_test_task_lease_repository(folder)
    state_file = File.join(folder, "artifact.md")
    File.write(state_file, "")
    FakeTask.new(
      folder: folder, slug: "demo-task", project_root: dir,
      project_name: "demo", state_file: state_file
    )
  end

  def blocked_package(task)
    paths = [ "lib/feature.rb" ]
    identity = {
      "repository" => nil, "branch" => "demo", "implementation_base" => "a" * 40,
      "merge_base" => "a" * 40, "implementation_head" => "b" * 40,
      "changed_paths" => paths,
      "changed_paths_digest" => Digest::SHA256.hexdigest(paths.join("\0"))
    }
    store = Hive::Artifacts::OutcomeEvidence::Store.new(
      task: task, project: "demo",
      controller_binding: -> { { "task_generation" => "3", "recovery_epoch" => 0 } }
    )
    requirement = store.open_generation!(
      identity: identity,
      claims: [
        {
          "id" => "claim-feature", "statement" => "The feature exposes its new user outcome clearly.",
          "proof_kind" => "document", "changed_paths" => paths
        }
      ],
      exclusions: [],
      inference: { "context_id" => "inference-1", "agent" => "claude" }
    )
    store.publish_blocked!(
      generation: requirement.fetch("generation"), reason: "capability_blocked",
      failed_targets: [ "claim-feature" ],
      reviewer_reasons: [ "The configured reviewer cannot inspect the required proof kind." ],
      attempt_ids: []
    )
  end

  def rework_package
    {
      "current" => {
        "status" => "rework", "reason" => "implementation_rework",
        "generation" => "a" * 64, "recovery_digest" => "b" * 64,
        "failed_targets" => [ "claim-feature" ],
        "reviewer_reasons" => [
          "The implementation must expose the selected attachment state outside the overlay."
        ],
        "attempts" => [
          { "attempt_id" => "attempt-01", "attempt_sha256" => "e" * 64 }
        ]
      },
      "requirement" => {
        "generation" => "a" * 64, "task_generation" => "3",
        "implementation" => {
          "implementation_base" => "a" * 40,
          "implementation_head" => "b" * 40
        }
      },
      "attempts" => [ { "attempt_id" => "attempt-01" } ]
    }
  end

  def with_capture_mailbox(handler)
    mailbox = Hive::Artifacts::CaptureMailbox.new(handler: handler).start!
    yield({ "HIVE_EVIDENCE_CAPTURE_MAILBOX" => mailbox.root })
  ensure
    mailbox&.close
  end
end
