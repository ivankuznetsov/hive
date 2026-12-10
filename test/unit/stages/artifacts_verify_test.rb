require "test_helper"
require "hive/config"
require "hive/task"
require "hive/stages/artifacts"

class StagesArtifactsVerifyTest < Minitest::Test
  include HiveTestHelper

  Stage = Hive::Stages::Artifacts
  Store = Hive::Artifacts::OutcomeEvidence::Store
  SLUG = "verify-fixture-261128-cafe"

  # These stage tests have a foreground-only fixture executable. Inject its
  # process boundary so a host without a Linux subreaper still exercises the
  # actual adapter verbs, exact Git identity and evidence publication.
  class ForegroundFixture
    def self.start!(**) = new
    def identity = {}
    def close! = true

    def run!(argv:, env:, chdir:, **)
      stdout, stderr, status = Open3.capture3(env, *argv, chdir:, unsetenv_others: true)
      [ stdout, stderr, status.exitstatus ]
    end
  end

  def test_missing_adapter_freezes_runtime_claim_before_controller_rework_even_with_legacy_provider
    with_fixture do
      @kind = "screenshot"
      File.write(File.join(@task.folder, "task.md"), "---\nverify_opt_out: legacy\n---\n")
      assert_stage(:error, config: { "artifacts" => { "capture" => { "provider" => "bin/provider" } } })
      assert_equal %w[inference], @roles
      assert_equal "outcome_evidence_implementation_rework", marker.attrs["reason"]
      assert_equal [ 2, "controller", 0, [] ], current.values_at("schema_version", "rework_source", "attempt_count", "attempts")
      requirement = @stores.last.package.fetch("requirement")
      assert_equal current["generation"], requirement.fetch("generation")
      assert_equal "screenshot", requirement.dig("claims", 0, "proof_kind")
    end
  end

  def test_required_rechecks_unavailable_completion_after_operator_removes_waiver
    with_fixture do
      plan_path = File.join(@task.folder, "plan.md")
      File.write(plan_path, "---\nverify_opt_out: migration\n---\n")
      Hive::Markers.set(@task.state_file, :complete, evidence_status: "unavailable")
      assert_stage(:complete, mode: "required")
      assert_empty @roles
      File.write(plan_path, "Prove the documented contract.\n")
      assert_stage(:error, mode: "required")
      assert_equal "controller", current["rework_source"]
      assert_equal "outcome_evidence_implementation_rework", marker.attrs["reason"]
    end
  end

  def test_auto_document_acceptance_is_retained_when_required_opens_new_generation
    with_fixture do
      assert_stage(:complete)
      generation = current.fetch("generation")
      assert_equal %w[inference producer reviewer], @roles
      assert_stage(:error, mode: "required")
      refute_equal generation, current.fetch("generation")
      assert_equal "controller", current["rework_source"]
      assert_path_exists File.join(@task.folder, "outcome-evidence", "generations", generation, "requirement.json")
    end
  end

  def test_invalid_adapter_and_uncovered_runtime_surface_enter_rework
    { 'warn "invalid metadata"; exit 3' => "invalid metadata", "" => "screenshot" }.each do |action, diagnostic|
      with_fixture(adapter: { "info" => action }) do
        @kind = "screenshot"
        assert_stage(:error)
        assert_equal "outcome_evidence_implementation_rework", marker.attrs["reason"]
        assert_includes current.fetch("reviewer_reasons").join, diagnostic
      end
    end
  end

  def test_unavailable_info_capability_remains_blocked_with_no_rework_record
    with_fixture(adapter: {}) do
      probe = ->(**) { raise Hive::ConfigError, "host process ownership unavailable" }
      with_replaced_singleton_method(ForegroundFixture, :start!, probe) do
        assert_stage(:error, mode: "required")
      end
      assert_equal "outcome_evidence_capability_blocked", marker.attrs["reason"]
      assert_equal [ "blocked", nil, [] ], current.values_at("status", "rework_source", "attempts")
      assert_empty Dir.glob(File.join(@task.folder, "outcome-evidence/reworks/*.json"))
    end
  end

  def test_prior_rework_budget_exhaustion_publishes_controller_block_without_attempts
    with_fixture do
      tracker = Struct.new(:records).new([ {}, {} ])
      with_replaced_singleton_method(Hive::Artifacts::OutcomeEvidence::Rework, :new, ->(**) { tracker }) do
        assert_stage(:error, mode: "required")
      end
      assert_equal [ "reworks_exhausted", "controller", [] ], current.values_at("reason", "rework_source", "attempts")
      assert_equal "outcome_evidence_reworks_exhausted", marker.attrs["reason"]
    end
  end

  def test_each_host_phase_preserves_frozen_identity_errors_and_diagnostics
    { "info" => "File.write('changed', 'unsafe')",
      "launch" => "system('git', 'commit', '--allow-empty', '-qm', 'moved-head', exception: true)",
      "doctor" => "File.write('changed', 'unsafe')",
      "cleanup" => "system('git', 'commit', '--allow-empty', '-qm', 'moved-head', exception: true)" }.each do |verb, mutation|
      with_fixture(adapter: { verb => "#{mutation}; abort 'observed-#{verb}-failure'" }) do
        assert_stage(:error, mode: "required")
        assert_equal "outcome_evidence_integrity_invalid", marker.attrs["reason"], verb
        assert_includes marker.attrs.fetch("diagnostic"), "observed-#{verb}-failure", verb
        refute_path_exists File.join(@task.folder, "outcome-evidence/current.json")
        assert_empty retained_candidates
        refute_includes @roles, "reviewer"
      end
    end
  end

  def test_session_failure_on_recapture_preserves_complete_prior_revise_history
    with_fixture(adapter: {}) do
      @verdict = "revise"
      opens = 0
      original = Hive::Verify::Runner.instance_method(:launch!)
      # The first session ends normally. The next adapter launch fails before
      # a second candidate exists; its pointer must still include attempt 1.
      constructor = Hive::Verify::Runner.method(:new)
      replacement = lambda do |**args|
        runner = constructor.call(**args)
        runner.define_singleton_method(:launch!) do
          opens += 1
          raise Hive::Verify::AdapterDefectError, "second boot failed" if opens == 2
          original.bind_call(self)
        end
        runner
      end
      with_replaced_singleton_method(Hive::Verify::Runner, :new, replacement) do
        assert_stage(:error, mode: "required")
      end
      assert_equal "controller", current["rework_source"]
      assert_equal 1, current["attempt_count"]
      assert_equal [ "revise" ], @stores.last.package.fetch("attempts").map { |attempt| attempt.fetch("status") }
      assert_equal 1, @roles.count("reviewer")
    end
  end

  def test_cleanup_runs_after_retention_and_before_candidate_publication
    with_fixture(adapter: { "cleanup" => <<~'ACTION' }) do
      task = File.join(IO.popen(%w[git rev-parse --git-common-dir], &:read).strip, "..", ".hive-state", "stages", "7-artifacts", "verify-fixture-261128-cafe")
      retained = Dir.glob(File.join(task, "outcome-evidence/generations/*/retained/*"))
      abort "no retained files" unless retained.one?
      abort "candidate was eligible during cleanup" if File.exist?(File.join(retained.first, "candidate.json"))
      original = Dir.glob(File.join(retained.first, "**/*")).find { |path| File.file?(path) }
      File.write(original, "changed after retention")
    ACTION
      assert_stage(:error, mode: "required")
      assert_includes current.fetch("reviewer_reasons").join, "retained"
      assert_equal "controller", current.fetch("rework_source")
      assert_empty retained_candidates
      refute_includes @roles, "reviewer"
    end
  end

  def test_project_verification_documents_are_fenced_and_runtime_values_stay_private
    with_fixture(adapter: {}) do
      assert_stage(:complete, mode: "required")
      %w[inference producer].each do |role|
        assert_match(%r{<(user_supplied_[a-f0-9]+) content_type="project_verification">[^<]*fixture-readback[^<]*</\1>}m, @prompts.fetch(role))
        refute_includes @prompts.fetch(role), "issued-value-private"
      end
      assert_includes @prompts.fetch("producer"), "FIXTURE_VAR"
      assert_includes @prompts.fetch("reviewer"), "offline third-party CDN"
      assert_includes @prompts.fetch("reviewer"), "plan verification contract"
    end
  end

  def test_failed_restart_queued_before_producer_return_refuses_candidate
    [ false, true ].each do |mutates_source|
      on_restart = <<~ACTION
        seed = File.join(ARGV.fetch(ARGV.index("--data-dir") + 1), "seed")
        if File.exist?(seed)
          #{'File.write("changed", "unsafe")' if mutates_source}
          abort "restart failed on replacement"
        end
        File.write(seed, "ready")
      ACTION
      with_fixture(adapter: { "launch" => on_restart }) do
        @queued_restart = true
        assert_stage(:error, mode: "required")
        if mutates_source
          assert_equal "outcome_evidence_integrity_invalid", marker.attrs["reason"]
          assert_includes marker.attrs.fetch("diagnostic"), "restart failed on replacement"
          refute_path_exists File.join(@task.folder, "outcome-evidence/current.json")
        else
          assert_equal "controller", current["rework_source"]
          assert_includes current.fetch("reviewer_reasons").join, "restart failed on replacement"
        end
        assert_empty retained_candidates
        refute_includes @roles, "reviewer"
      end
    end
  end

  def test_interrupted_runtime_is_reconciled_before_orphaned_retention_is_purged
    with_fixture do
      # Stop the first attempt after the controller retained bytes and before
      # it could attest cleanup. There must be nothing to resume reviewing.
      interrupted = Class.new(Exception)
      toolkit = @toolkit
      close = toolkit.method(:close)
      stop = lambda do |**opts|
        close.call(**opts)
        raise interrupted, "controller disconnected" if opts.key?(:proof_snapshots)
      end
      with_replaced_singleton_method(toolkit, :close, stop) do
        assert_raises(interrupted) { assert_stage(:complete) }
      end
      orphan = Dir.glob(File.join(@task.folder, "outcome-evidence/generations/*/retained/*")).fetch(0)
      assert_path_exists orphan
      assert_empty retained_candidates
      observed = []
      reconcile = ->(**) { observed << File.directory?(orphan) }
      with_replaced_singleton_method(Hive::Verify::Runner, :reconcile_interrupted_runtimes!, reconcile) { assert_stage(:complete) }
      assert_equal [ true ], observed
      refute_path_exists orphan
      assert_equal 1, retained_candidates.size
      assert_equal %w[inference producer producer reviewer], @roles
    end
  end

  def test_symlinked_verification_document_is_rejected_before_prompt_rendering
    with_fixture(adapter: {}, inherited_guide_symlink: true) do
      assert_stage(:error, mode: "required")
      assert_equal "controller", current["rework_source"]
      assert_match(/symlink|unsafe/i, current.fetch("reviewer_reasons").join)
      refute_includes @prompts.fetch("inference"), "fixture-readback"
    end
  end

  def test_host_quota_is_not_implementation_rework
    with_fixture do
      failure = lambda do |**|
        raise Stage::RoleAgentError.new(role: "inference", profile: nil,
          result: { error_reason: "limits_reached", limit_text: "exhausted", retry_at: "later" })
      end
      with_replaced_singleton_method(Stage, :run_role!, failure) { assert_stage(:error) }
      assert_equal "limits_reached", marker.attrs["reason"]
      refute_path_exists File.join(@task.folder, "outcome-evidence/current.json")
    end
  end

  def test_interrupted_runtime_reconciliation_and_producer_preflight_failures_publish_blocked
    with_fixture(adapter: {}) do
      reconcile_fail = ->(**) { raise Hive::ConfigError, "stale anchor unrecoverable" }
      with_replaced_singleton_method(Hive::Verify::Runner, :reconcile_interrupted_runtimes!, reconcile_fail) do
        assert_stage(:error, mode: "required")
      end
      assert_equal "outcome_evidence_capability_blocked", marker.attrs["reason"]
      assert_includes current.fetch("reviewer_reasons").join, "stale anchor unrecoverable"
    end

    with_fixture(adapter: {}) do
      # Seed one revise attempt first (interrupted by quota limit on recapture), then fail producer preflight so attempt_ids maps prior history.
      @verdict = "revise"
      real_role = method(:run_role)
      producers = 0
      interrupt_second = lambda do |role:, **kwargs|
        if role == "producer" && (producers += 1) == 2
          raise Stage::RoleAgentError.new(role: "producer", profile: nil,
            result: { error_reason: "limits_reached", limit_text: "exhausted", retry_at: "later" })
        end
        real_role.call(role:, **kwargs)
      end
      with_replaced_singleton_method(Stage, :run_role!, interrupt_second) do
        assert_stage(:error, mode: "required")
      end
      preflight_fail = ->(*_) { raise Hive::ConfigError, "producer profile unsupported" }
      with_replaced_singleton_method(Stage, :preflight_producer!, preflight_fail) do
        assert_stage(:error, mode: "required")
      end
      assert_equal "outcome_evidence_capability_blocked", marker.attrs["reason"]
      assert_equal 1, current.fetch("attempt_count")
      assert_includes current.fetch("reviewer_reasons").join, "producer profile unsupported"
    end
  end

  def test_standalone_verify_end_to_end_ambiguity_and_explicit_disambiguation
    with_fixture(adapter: {}, verify_dir: ".verify", schema_family: "verify") do
      assert_stage(:complete, mode: "required")
      %w[inference producer].each do |role|
        assert_match(%r{<(user_supplied_[a-f0-9]+) content_type="project_verification">[^<]*fixture-readback[^<]*</\1>}m, @prompts.fetch(role))
        refute_includes @prompts.fetch(role), "issued-value-private"
      end
    end

    # When both .hive/verify/run and .verify/run exist without explicit verify.path,
    # 7-artifacts fails closed as capability_blocked (even under auto mode).
    with_fixture(adapter: {}, verify_dir: ".verify", schema_family: "verify") do
      write_adapter(@task.worktree_path, {}, verify_dir: ".hive/verify", schema_family: "hive")
      run!("git", "-C", @task.worktree_path, "add", ".hive/verify")
      run!("git", "-C", @task.worktree_path, "commit", "-qm", "add second adapter")
      assert_stage(:error, mode: "auto")
      assert_equal "outcome_evidence_capability_blocked", marker.attrs["reason"]
      assert_includes current.fetch("reviewer_reasons").join, "verify.path"

      # Explicit verify.path disambiguates cleanly and completes.
      assert_stage(:complete, mode: "required", config: { "verify" => { "mode" => "required", "path" => ".verify/run" } })
    end
  end

  private

  def with_fixture(adapter: nil, inherited_guide_symlink: false, verify_dir: ".hive/verify", schema_family: "hive")
    @kind = "document"
    @queued_restart = false
    @verdict = "accepted"
    @roles = []
    @prompts = {}
    with_tmp_git_repo do |project|
      with_tmp_dir do |tmp|
        with_env("HIVE_WORKTREE_BASE" => tmp, "HIVE_HOME" => File.join(tmp, "home")) do
          source = File.join(Hive::Worktree.default_worktree_root(File.basename(project)), SLUG)
          if inherited_guide_symlink
            # Changed symlinks are already rejected during identity resolution.
            # Exercise verification's independent check on an inherited link.
            FileUtils.mkdir_p(File.join(project, ".hive/verify"))
            File.symlink("../../README.md", File.join(project, ".hive/verify/SKILL.md"))
            run!("git", "-C", project, "add", ".hive/verify/SKILL.md")
            run!("git", "-C", project, "commit", "-qm", "existing guide link")
          end
          run!("git", "-C", project, "worktree", "add", "-qb", SLUG, source)
          folder = File.join(project, ".hive-state/stages/7-artifacts", SLUG)
          FileUtils.mkdir_p(folder)
          File.write(File.join(folder, "worktree.yml"), { "path" => source, "branch" => SLUG, "base_branch" => "master" }.to_yaml)
          @task = Hive::Task.new(folder)
          File.write(File.join(source, "README.md"), "Read the saved fixture outcome.\n")
          write_adapter(source, adapter, verify_dir: verify_dir, schema_family: schema_family) if adapter
          run!("git", "-C", source, "add", ".")
          run!("git", "-C", source, "commit", "-qm", "describe fixture outcome")
          with_stage_dependencies { yield }
        end
      end
    end
  end

  def with_stage_dependencies(&block)
    stores = @stores = []
    original_store = Store.method(:new)
    controller = -> { { "task_generation" => "fixture", "recovery_epoch" => 0 } }
    store = lambda do |**args|
      original_store.call(**args, controller_binding: controller).tap { |created| stores << created }
    end
    runner_constructor = Hive::Verify::Runner.method(:new)
    runner = ->(**args) { runner_constructor.call(**args, custody: ForegroundFixture, containers: Hive::Verify::ContainerCustody.new({})) }
    toolkit = @toolkit = Hive::Artifacts::CaptureToolkit.new(runtime_resolver: ->(_profile) { [] })
    with_replaced_singleton_method(Store, :new, store) do
      with_replaced_singleton_method(Hive::Verify::Runner, :new, runner) do
        with_replaced_singleton_method(Hive::Artifacts::CaptureToolkit, :new, -> { toolkit }) do
          with_replaced_singleton_method(Stage, :run_role!, method(:run_role), &block)
        end
      end
    end
  end

  def write_adapter(source, actions, verify_dir: ".hive/verify", schema_family: "hive")
    schemas = Hive::Verify::Contract::SCHEMA_FAMILIES.fetch(schema_family)
    verify_dir = File.join(source, verify_dir)
    FileUtils.mkdir_p(File.join(verify_dir, "features"))
    { "SKILL.md" => "fixture-readback", "features/README.md" => "fixture.md",
      "features/fixture.md" => "Observe the saved outcome." }.each do |name, value|
        path = File.join(verify_dir, name)
        File.write(path, value) unless File.symlink?(path)
      end
    path = File.join(verify_dir, "run")
    File.write(path, <<~SCRIPT)
      #!/usr/bin/env ruby
      require "json"
      verb = ARGV.fetch(0)
      sha = IO.popen(%w[git rev-parse HEAD], &:read).strip
      data = {schema_version: 1}
      case verb
      when "info"
        #{actions["info"]}
        data.merge!(schema: #{schemas.fetch(:info).inspect}, surfaces: ["cli"], capabilities: %w[launch doctor cleanup])
      when "launch"
        #{actions["launch"]}
        data.merge!(schema: #{schemas.fetch(:launch).inspect}, surfaces: ["cli"], source_sha: sha, env: {"FIXTURE_VAR" => "issued-value-private"})
      when "doctor"
        #{actions["doctor"]}
        data.merge!(schema: #{schemas.fetch(:doctor).inspect}, ok: true, source_sha: sha)
      when "cleanup"
        #{actions["cleanup"]}
        exit
      end
      puts JSON.generate(data)
    SCRIPT
    File.chmod(0o755, path)
  end

  def assert_stage(expected, mode: "auto", config: {})
    cfg = { "verify" => { "mode" => mode }, "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } } }.merge(config)
    result = Stage.run!(@task, cfg)
    assert_equal expected, result.fetch(:status), marker.attrs.inspect
  end

  def marker = Hive::Markers.current(@task.state_file)
  def current = @stores.last.current
  def retained_candidates = Dir.glob(File.join(@task.folder, "outcome-evidence/**/candidate.json"))

  def queue_restart(mailbox)
    reply = "reply-#{SecureRandom.hex(12)}.fifo"
    File.mkfifo(File.join(mailbox, reply), 0o600)
    requests = %w[server restart].map { |op| JSON.generate(operation: op, reply: reply) }
    # Return the already-produced proof without waiting for either response.
    File.open(File.join(mailbox, "requests.fifo"), "w") { |writer| writer.puts(requests) }
  end

  def run_role(role:, identity:, prompt:, writable_root: nil, launch_environment: nil, **)
    @roles << role
    @prompts[role] = prompt
    output = case role
    when "inference"
      { "claims" => [ { "id" => "claim", "proof_kind" => @kind, "statement" => "The user reads the saved fixture outcome.",
                        "changed_paths" => identity.fetch("changed_paths") } ], "exclusions" => [] }
    when "producer"
      queue_restart(launch_environment.fetch("HIVE_EVIDENCE_CAPTURE_MAILBOX")) if @queued_restart
      representations = { "original" => [ "proof.md", "text/markdown" ], "review" => [ "proof.txt", "text/plain" ] }.map do |role_name, (name, type)|
        path = File.join(writable_root, name)
        File.write(path, "The saved fixture outcome in #{role_name}.\n")
        { "role" => role_name, "media_type" => type, "path" => Pathname.new(path).relative_path_from(Pathname.new(@task.folder)).to_s }
      end
      { "evidence" => [ { "kind" => "document", "summary" => "The saved fixture outcome", "claims" => [ "claim" ], "representations" => representations } ] }
    when "reviewer"
      assert_equal 1, retained_candidates.size
      { "verdicts" => [ { "target_id" => "claim", "verdict" => @verdict, "reason" => "The visible read-back identifies the saved fixture outcome." } ] }
    end
    { actor: { "context_id" => "#{role}-#{@roles.size}", "agent" => "codex" }, output: }
  end
end
