require "test_helper"
require "json"
require "open3"
require "rake"
require "yaml"
require_relative "../support/coverage"

class CiTestPartitionTest < Minitest::Test
  include HiveTestHelper

  ROOT = File.expand_path("../..", __dir__)
  UPLOAD_ARTIFACT_ACTION = "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9"
  DOWNLOAD_ARTIFACT_ACTION = "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333"
  RAKEFILE_CONSTANTS = %i[
    HIVE_CI_GATE_TESTS
    HIVE_CI_GATE_TEST_OPTIONS
    HIVE_SYSTEMD_USER_GATE_TESTS
    HIVE_DEFAULT_TEST_FILES
    HIVE_COVERAGE_SHARD_COUNT
    HIVE_COVERAGE_SHARDS
    HIVE_HOSTILE_TEST_FILES
  ].freeze

  def test_default_suite_excludes_the_expensive_ci_gates
    with_loaded_rakefile do
      gate_tests = Object.const_get(:HIVE_CI_GATE_TESTS)
      gate_files = gate_tests.values
      default_files = Object.const_get(:HIVE_DEFAULT_TEST_FILES).to_a

      assert_equal({
        "test:verify_vertical_proof" => "test/integration/hive_verify_vertical_proof_test.rb",
        "test:packaged_web_bootstrap" => "test/integration/web_packaged_bootstrap_test.rb",
        "test:tui_reactivity_perf" => "test/integration/tui_reactivity_perf_test.rb",
        "test:setup_agents_integration" => "test/integration/setup_agents_test.rb",
        "test:status_read_only" => "test/integration/status_read_only_test.rb",
        "test:runtime_database_contention" => "test/integration/runtime_database_contention_test.rb",
        "test:babysitter_dry_run_security_matrix" =>
          "test/unit/babysitter/dry_run_security_matrix_test.rb",
        "test:bench_isolation_proof" => "test/unit/bench_harness/isolation_proof_test.rb"
      }, gate_tests)
      gate_files.each { |file| assert_path_exists File.join(ROOT, file) }
      assert_empty default_files & gate_files
      assert_equal gate_tests.keys.sort, Rake::Task.tasks.filter_map { |task|
        task.name if task.name.start_with?("test:") && gate_tests.key?(task.name)
      }.sort

      assert_equal({
        "test:babysitter_dry_run_security_matrix" =>
          "--include=test_stubs_skip_unknown_and_mutating_commands_but_allow_read_only_commands"
      }, Object.const_get(:HIVE_CI_GATE_TEST_OPTIONS))
      assert gate_tests.keys.all? { |name|
        Rake::Task[name].prerequisites == [ "test:require_nonempty_ci_gate" ]
      }

      systemd_gate_files = Object.const_get(:HIVE_SYSTEMD_USER_GATE_TESTS)
      assert systemd_gate_files.all? { |file| default_files.include?(file) },
             "portable systemd gate tests must still enter the default coverage shards"
      systemd_gate_files.each { |file| assert_path_exists File.join(ROOT, file) }
      assert_equal [ "test:enable_systemd_user_gate" ],
                   Rake::Task["test:systemd_user_service"].prerequisites
      assert_equal [ "test:require_nonempty_ci_gate" ],
                   Rake::Task["test:enable_systemd_user_gate"].prerequisites
      assert_empty Rake::Task["test:hive"].prerequisites,
                   "the R8 diagnostic task must bypass component prerequisites"
    end
  end

  def test_split_test_companions_load_only_through_focused_entrypoints
    with_loaded_rakefile do
      default_files = Object.const_get(:HIVE_DEFAULT_TEST_FILES).to_a
      pairs = {
        "test/unit/process_kill_test.rb" =>
          "test/unit/process_kill_identity_escalation_cases.rb",
        "test/unit/commands/drop_test.rb" =>
          "test/unit/commands/drop_agent_cleanup_cases.rb"
      }

      pairs.each do |entrypoint, companion|
        assert_includes default_files, entrypoint
        refute_includes default_files, companion
        assert_path_exists File.join(ROOT, companion)
        assert_includes File.read(File.join(ROOT, entrypoint)),
                        %(require_relative "#{File.basename(companion, ".rb")}")
      end
    end
  end

  def test_coverage_shards_are_complete_disjoint_and_runtime_balanced
    with_loaded_rakefile do
      files = Object.const_get(:HIVE_DEFAULT_TEST_FILES)
      shard_count = Object.const_get(:HIVE_COVERAGE_SHARD_COUNT)
      shards = Object.const_get(:HIVE_COVERAGE_SHARDS)

      assert_equal 6, shard_count
      assert_equal shard_count, shards.length
      assert_equal files.sort, shards.flatten.sort
      assert_equal files.length, shards.flatten.uniq.length
      refute shards.any?(&:empty?)
      assert shards.all?(&:frozen?)
      assert shards.frozen?

      timings = HiveTestPartition.read_timings(HiveTestPartition::DEFAULT_TIMINGS)
      totals = shards.map { |shard| shard.sum { |path| timings.fetch(path, 0.0) } }
      assert_operator totals.max - totals.min, :<, 10,
                      "recorded runtimes should balance the complete suite: #{totals.inspect}"
      assert_equal shards, HiveTestPartition.partition(files.reverse, count: shard_count, root: ROOT)
    end
  end

  def test_ci_runs_each_expensive_test_as_a_named_merge_gate
    with_loaded_rakefile do
      workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
      gate_job = workflow.fetch("jobs").fetch("expensive-test-gates")
      matrix = gate_job.fetch("strategy").fetch("matrix").fetch("include")

      assert_equal [
        {
          "name" => "project verification CLI and Web lifecycle",
          "task" => "test:verify_vertical_proof"
        },
        {
          "name" => "packaged Hive web bootstrap",
          "task" => "test:packaged_web_bootstrap"
        },
        {
          "name" => "TUI reactivity performance",
          "task" => "test:tui_reactivity_perf"
        },
        {
          "name" => "multi-agent setup integration",
          "task" => "test:setup_agents_integration"
        },
        {
          "name" => "operational status read-only mounts",
          "task" => "test:status_read_only"
        },
        {
          "name" => "runtime database contention",
          "task" => "test:runtime_database_contention"
        },
        {
          "name" => "babysitter dry-run security matrix",
          "task" => "test:babysitter_dry_run_security_matrix"
        }
      ], matrix
      assert_equal "${{ matrix.name }}", gate_job.fetch("name")
      proof_job = workflow.fetch("jobs").fetch("bench-isolation-proof")
      assert_equal %w[ubuntu-24.04 macos-15], proof_job.dig("strategy", "matrix", "os")
      assert_equal "${{ matrix.os }}", proof_job.fetch("runs-on")
      assert proof_job.fetch("steps").any? { |step| step["run"] == "bundle exec rake test:bench_isolation_proof" }
      assert_equal Object.const_get(:HIVE_CI_GATE_TESTS).keys,
                   matrix.map { |entry| entry.fetch("task") } + [ "test:bench_isolation_proof" ]

      run_step = gate_job.fetch("steps").find { |step| step["name"] == "Run merge gate" }
      assert_equal 'bundle exec rake "$HIVE_CI_GATE_TASK"', run_step.fetch("run")
      assert_equal "${{ matrix.task }}", run_step.fetch("env").fetch("HIVE_CI_GATE_TASK")
      proof_upload = gate_job.fetch("steps").find do |step|
        step["name"] == "Retain read-only mount evidence"
      end
      assert_equal UPLOAD_ARTIFACT_ACTION, proof_upload.fetch("uses")
      assert_equal "${{ always() && matrix.task == 'test:status_read_only' }}",
                   proof_upload.fetch("if")
      assert_equal "operational-status-read-only-evidence", proof_upload.dig("with", "name")
      assert_equal "tmp/status-read-only-evidence.json", proof_upload.dig("with", "path")
      assert_equal "error", proof_upload.dig("with", "if-no-files-found")

      coverage_shards = workflow.fetch("jobs").fetch("coverage-shards")
      assert_equal "coverage shard ${{ matrix.label }}/6", coverage_shards.fetch("name")
      assert_equal [
        { "shard" => 0, "label" => 1 },
        { "shard" => 1, "label" => 2 },
        { "shard" => 2, "label" => 3 },
        { "shard" => 3, "label" => 4 },
        { "shard" => 4, "label" => 5 },
        { "shard" => 5, "label" => 6 }
      ], coverage_shards.dig("strategy", "matrix", "include")
      collect = coverage_shards.fetch("steps").find { |step| step["name"] == "Collect coverage shard" }
      assert_equal "bundle exec rake coverage:collect", collect.fetch("run")
      assert_equal "${{ matrix.shard }}", collect.fetch("env").fetch("HIVE_COVERAGE_SHARD_INDEX")
      assert_equal "6", collect.fetch("env").fetch("HIVE_COVERAGE_SHARD_COUNT")
      assert_equal "shard-${{ matrix.shard }}", collect.fetch("env").fetch("HIVE_COVERAGE_RUN_ID")
      assert_equal "${{ github.sha }}", collect.fetch("env").fetch("HIVE_COVERAGE_REVISION")
      assert_equal "${{ github.run_id }}",
                   collect.fetch("env").fetch("HIVE_COVERAGE_WORKFLOW_RUN_ID")

      upload = coverage_shards.fetch("steps").find { |step| step["name"] == "Retain raw coverage results" }
      assert_equal UPLOAD_ARTIFACT_ACTION, upload.fetch("uses")
      assert_equal "always()", upload.fetch("if")
      assert_equal "coverage-shard-${{ matrix.shard }}", upload.dig("with", "name")
      assert_equal "coverage/.resultset/shard-${{ matrix.shard }}", upload.dig("with", "path")
      assert_equal true, upload.dig("with", "include-hidden-files")
      assert_equal "error", upload.dig("with", "if-no-files-found")
      assert_equal true, upload.dig("with", "overwrite")

      coverage_gate = workflow.fetch("jobs").fetch("test")
      assert_equal "coverage (Ruby 3.4)", coverage_gate.fetch("name")
      assert_equal 20, coverage_gate.fetch("timeout-minutes")
      assert_equal "${{ always() }}", coverage_gate.fetch("if")
      assert_equal "coverage-shards", coverage_gate.fetch("needs")
      shard_verdict = coverage_gate.fetch("steps").find { |step| step["name"] == "Require every coverage collector" }
      assert_equal "bash", shard_verdict.fetch("shell")
      assert_equal "${{ needs.coverage-shards.result }}",
                   shard_verdict.dig("env", "HIVE_COVERAGE_SHARDS_RESULT")
      assert_equal 'test "$HIVE_COVERAGE_SHARDS_RESULT" = "success"', shard_verdict.fetch("run")
      coverage_notice = coverage_gate.fetch("steps").find { |step| step["name"] == "Aggregation-only notice (no tests run in this job)" }
      assert coverage_notice, "coverage merge job must self-describe as an aggregator"
      assert_includes coverage_notice.fetch("run"), "GITHUB_STEP_SUMMARY"
      download = coverage_gate.fetch("steps").find { |step| step["name"] == "Download coverage shards" }
      assert_equal DOWNLOAD_ARTIFACT_ACTION, download.fetch("uses")
      assert_equal "coverage-shard-*", download.dig("with", "pattern")
      assert_equal "coverage/.resultset/merged", download.dig("with", "path")
      refute download.fetch("with").key?("merge-multiple")
      merge = coverage_gate.fetch("steps").find { |step| step["name"] == "Merge shards and enforce exact coverage" }
      assert_equal "bundle exec rake coverage:report", merge.fetch("run")
      assert_equal "100", merge.fetch("env").fetch("HIVE_COVERAGE_MIN_LINE")
      assert_equal "merged", merge.fetch("env").fetch("HIVE_COVERAGE_RUN_ID")
      assert_equal "6", merge.fetch("env").fetch("HIVE_COVERAGE_EXPECTED_SHARDS")
      assert_equal "${{ github.sha }}", merge.fetch("env").fetch("HIVE_COVERAGE_REVISION")
      assert_equal "${{ github.run_id }}",
                   merge.fetch("env").fetch("HIVE_COVERAGE_WORKFLOW_RUN_ID")

      required_gate = workflow.fetch("jobs").fetch("required-test-gate")
      assert_equal "rake test (Ruby 3.4)", required_gate.fetch("name")
      assert_equal "${{ always() }}", required_gate.fetch("if")
      assert_equal %w[test expensive-test-gates e2e systemd-user-gate], required_gate.fetch("needs")

      required_step = required_gate.fetch("steps").find do |step|
        step["name"] == "Require coverage, functional e2e, systemd user, and expensive proof gates"
      end
      assert_equal "${{ needs.test.result }}",
                   required_step.fetch("env").fetch("HIVE_COVERAGE_RESULT")
      assert_equal "${{ needs.expensive-test-gates.result }}",
                   required_step.fetch("env").fetch("HIVE_EXPENSIVE_GATES_RESULT")
      assert_equal "${{ needs.e2e.result }}",
                   required_step.fetch("env").fetch("HIVE_E2E_RESULT")
      assert_equal "${{ needs.systemd-user-gate.result }}",
                   required_step.fetch("env").fetch("HIVE_SYSTEMD_USER_RESULT")
      assert_equal "bash", required_step.fetch("shell")
      assert_equal <<~SHELL, required_step.fetch("run")
        test "$HIVE_COVERAGE_RESULT" = "success"
        test "$HIVE_EXPENSIVE_GATES_RESULT" = "success"
        test "$HIVE_E2E_RESULT" = "success"
        test "$HIVE_SYSTEMD_USER_RESULT" = "success"
      SHELL
    end
  end

  def test_ci_linux_jobs_pin_the_supported_ubuntu_runner
    workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
    linux_jobs = workflow.fetch("jobs").values.filter_map { |job| job["runs-on"] }
                                             .grep(/\Aubuntu-/)

    assert_equal [ "ubuntu-24.04" ], linux_jobs.uniq
  end

  def test_required_proofs_do_not_use_path_based_shortcuts
    workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
    jobs = workflow.fetch("jobs")

    refute jobs.key?("changes"), "required CI must not classify broad path groups as proof-free"
    %w[coverage-shards expensive-test-gates bench-isolation-proof systemd-user-gate e2e web-tests].each do |job_name|
      job = jobs.fetch(job_name)
      refute_equal "changes", job["needs"]
      refute_includes job.fetch("if", ""), "needs.changes"
    end

    install_smoke = File.read(File.join(ROOT, ".github", "workflows", "install-smoke.yml"))
    refute_match(/^\s+paths:\s*$/, install_smoke,
                 "install smoke must report on every PR until branch protection and ownership are proven")
  end

  def test_every_root_minitest_job_retains_failure_evidence
    workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
    jobs = workflow.fetch("jobs")

    %w[coverage-shards expensive-test-gates bench-isolation-proof systemd-user-gate tui-reactivity-latency e2e launchd-macos].each do |job_name|
      upload = jobs.fetch(job_name).fetch("steps").find do |step|
        step["uses"] == UPLOAD_ARTIFACT_ACTION &&
          step.dig("with", "path").to_s.include?("tmp/ci-failure-evidence.json")
      end
      assert upload, "#{job_name} runs root Minitest but does not retain its failure evidence"
      if job_name == "tui-reactivity-latency"
        assert_equal "${{ steps.measure.outcome == 'failure' }}", upload.fetch("if")
      else
        assert_includes %w[failure() always()], upload.fetch("if")
      end
      assert_equal "warn", upload.dig("with", "if-no-files-found")
    end
  end

  def test_systemd_user_gate_provisions_a_required_non_skipping_session
    with_loaded_rakefile do
      gate_files = Object.const_get(:HIVE_SYSTEMD_USER_GATE_TESTS)
      shards = Object.const_get(:HIVE_COVERAGE_SHARDS)
      offline_test = "test/integration/systemd_user_service_offline_test.rb"

      assert_includes gate_files, offline_test
      assert_equal 1, shards.flatten.count(offline_test)

      workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
      job = workflow.fetch("jobs").fetch("systemd-user-gate")
      provision = job.fetch("steps").find { |step| step["name"] == "Provision a functional user manager" }
      run = job.fetch("steps").find { |step| step["name"] == "Verify templates and offline reconnect" }
      cleanup = job.fetch("steps").find { |step| step["name"] == "Disable test-session linger" }

      assert_equal "systemd user offline reconnect", job.fetch("name")
      assert_includes provision.fetch("run"), "loginctl enable-linger"
      assert_includes provision.fetch("run"), "user@$(id -u).service"
      assert_includes provision.fetch("run"), "XDG_RUNTIME_DIR"
      assert_equal "bundle exec rake test:systemd_user_service", run.fetch("run")
      assert_equal "${{ always() }}", cleanup.fetch("if")
      assert_includes cleanup.fetch("run"), "loginctl disable-linger"
    end
  end

  def test_nightly_sweep_validates_the_complete_matrix_before_final_verdict
    workflow = YAML.safe_load_file(
      File.join(ROOT, ".github", "workflows", "nightly-flake-sweep.yml"),
      aliases: true,
    )
    checkout = workflow.dig("jobs", "sweep", "steps").find do |step|
      step["uses"].to_s.start_with?("actions/checkout@")
    end
    assert_equal 0, checkout.dig("with", "fetch-depth"),
                 "nightly release contracts require full history and tags"
    analyze = workflow.fetch("jobs").fetch("analyze")
    steps = analyze.fetch("steps")
    merge = steps.find { |step| step["name"] == "Merge reports into candidates and timings" }
    issue = steps.find { |step| step["name"] == "File or update the flake-candidate issue" }
    retain = steps.find { |step| step["name"] == "Retain merged analysis" }
    verdict = steps.find { |step| step["name"] == "Enforce complete green sweep" }

    expected_seeds = workflow.dig("jobs", "sweep", "strategy", "matrix", "seed")
    assert_includes merge.fetch("run"), "--expected-seeds \"#{expected_seeds.join(',')}\""
    refute merge["continue-on-error"], "the wrapper must capture the analyzer status explicitly"
    assert_includes issue.fetch("if"), "steps.merge.outputs.artifacts"
    refute_includes issue.fetch("run"), "--search"
    assert_includes issue.fetch("run"), "--arg title"
    assert_includes issue.fetch("run"), ".title == $title"
    assert_equal "${{ always() }}", verdict.fetch("if")
    assert_includes verdict.fetch("run"), "HIVE_ANALYSIS_STATUS"
    assert_includes verdict.fetch("run"), "HIVE_SWEEP_RESULT"
    assert_operator steps.index(retain), :<, steps.index(verdict)
    assert_operator steps.index(issue), :<, steps.index(verdict)

    issue_renderer = File.read(File.join(ROOT, "script", "render_flake_issue.rb"))
    refute_includes issue_renderer, "flake_quarantine"
    refute_includes issue_renderer, "coverage:timings"
    assert_includes issue_renderer, "required CI does not consume it automatically"
  end

  def test_absolute_tui_latency_is_advisory_and_separate_from_required_scaling
    workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
    jobs = workflow.fetch("jobs")
    advisory = jobs.fetch("tui-reactivity-latency")
    run = advisory.fetch("steps").find { |step| step["name"] == "Measure absolute TUI latency" }
    report = advisory.fetch("steps").find { |step| step["name"] == "Report absolute TUI latency" }
    retain = advisory.fetch("steps").find { |step| step["name"] == "Retain failure evidence" }

    assert_equal "TUI reactivity absolute latency (advisory)", advisory.fetch("name")
    refute advisory.key?("continue-on-error"),
           "an advisory lane must finish green so exact-head automation can reach terminal success"
    assert_equal true, run.fetch("continue-on-error")
    assert_equal "1", run.fetch("env").fetch("HIVE_TUI_PERF_ABSOLUTE")
    assert_equal "bundle exec rake test:tui_reactivity_perf", run.fetch("run")
    assert_equal "${{ always() }}", report.fetch("if")
    assert_equal "${{ steps.measure.outcome }}",
                 report.fetch("env").fetch("HIVE_TUI_LATENCY_OUTCOME")
    assert_includes report.fetch("run"), "GITHUB_STEP_SUMMARY"
    assert_equal "${{ steps.measure.outcome == 'failure' }}", retain.fetch("if")

    required_needs = jobs.fetch("required-test-gate").fetch("needs")
    refute_includes required_needs, "tui-reactivity-latency"
    assert_includes required_needs, "expensive-test-gates"
  end

  def test_workflow_creator_hostile_campaign_is_opt_in
    with_loaded_rakefile do
      hostile_files = Object.const_get(:HIVE_HOSTILE_TEST_FILES)
      default_files = Object.const_get(:HIVE_DEFAULT_TEST_FILES)
      workflow = File.read(File.join(ROOT, ".github", "workflows", "ci.yml"))

      assert_equal %w[
        test/unit/packaging/workflow_creator_values_test.rb
      ], hostile_files.sort
      assert hostile_files.all? { |file| default_files.include?(file) },
             "core Workflow Creator coverage must remain in the default suite"
      assert_equal [ "test:enable_hostile" ], Rake::Task["test:hostile"].prerequisites
      refute_includes workflow, "test:hostile"
      refute_includes workflow, "HIVE_HOSTILE_TESTS"
    end
  end

  def test_every_workflow_sets_up_ruby_before_shelling_out_to_bundler
    offenders = Dir.glob(File.join(ROOT, ".github", "workflows", "*.yml")).sort.flat_map do |path|
      workflow = YAML.safe_load_file(path, aliases: true)
      workflow.fetch("jobs", {}).flat_map do |job_name, job|
        ruby_ready = false
        job.fetch("steps", []).filter_map do |step|
          ruby_ready ||= step["uses"].to_s.start_with?("ruby/setup-ruby")
          next if ruby_ready || !step["run"].to_s.match?(/(?:\A|[;&|\s])bundle\s/)

          "#{File.basename(path)} / #{job_name} / #{step["name"] || step["run"]}"
        end
      end
    end

    assert_empty offenders,
      "these steps shell out to bundler before their job sets up Ruby, so they die " \
        "with `bundle: command not found`"
  end

  def test_brakeman_reads_the_web_gemfile_while_scanning_the_repository_root
    workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
    brakeman = workflow.fetch("jobs").fetch("brakeman")
    command = brakeman.fetch("steps").filter_map { |step| step["run"] }.fetch(0)

    assert_equal(
      "bundle exec brakeman --gemfile web/Gemfile --force --no-pager --quiet --format github " \
        "--ignore-config config/brakeman.ignore",
      command
    )
    refute_includes command, "--path web"
  end

  def test_ci_runs_independent_web_suites_in_parallel_behind_the_existing_gate
    workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
    jobs = workflow.fetch("jobs")
    web_tests = jobs.fetch("web-tests")
    matrix = web_tests.dig("strategy", "matrix", "include")

    assert_equal [
      { "name" => "Hive web integration tests", "suite" => "integration" },
      { "name" => "Hive web system tests", "suite" => "system" },
      { "name" => "Hive web golden-path E2E", "suite" => "golden" }
    ], matrix
    assert_equal "${{ matrix.name }}", web_tests.fetch("name")
    assert_equal false, web_tests.dig("strategy", "fail-fast")

    steps = web_tests.fetch("steps")
    playwright = steps.find do |step|
      step["name"] == "Install Playwright chromium for Capybara system tests"
    end
    integration = steps.find { |step| step["name"] == "Rails integration tests" }
    system = steps.find { |step| step["name"] == "Rails system tests (Capybara + Playwright)" }
    golden = steps.find do |step|
      step["name"] == "Hive web golden-path E2E (claim → idea → Q&A → daemon → PR gate)"
    end
    golden_bundle = steps.find do |step|
      step["name"] == "Install the gem bundle (the golden-path E2E spawns a real daemon)"
    end
    lint = steps.find { |step| step["name"] == "rubocop (web)" }

    assert_equal "${{ matrix.suite != 'integration' }}", playwright.fetch("if")
    assert_equal "${{ matrix.suite == 'integration' }}", integration.fetch("if")
    assert_equal "bin/rails test", integration.fetch("run")
    assert_equal "${{ matrix.suite == 'system' }}", system.fetch("if")
    assert_equal "bin/rails test:system", system.fetch("run")
    assert_equal "${{ matrix.suite == 'golden' }}", golden.fetch("if")
    assert_equal "bin/rails test test/e2e/golden_path_e2e.rb", golden.fetch("run")
    assert_equal "${{ github.workspace }}/vendor/root-bundle",
                 golden.dig("env", "GOLDEN_E2E_BUNDLE_PATH")
    assert_equal "${{ matrix.suite == 'golden' }}", golden_bundle.fetch("if")
    assert_equal ".", golden_bundle.fetch("working-directory")
    assert_equal "bundle install --jobs 4", golden_bundle.fetch("run")
    assert_equal "${{ github.workspace }}/Gemfile", golden_bundle.dig("env", "BUNDLE_GEMFILE")
    assert_equal "${{ github.workspace }}/vendor/root-bundle",
                 golden_bundle.dig("env", "BUNDLE_PATH")
    assert_equal "${{ matrix.suite == 'integration' }}", lint.fetch("if")
    assert_equal "bin/rubocop --format github", lint.fetch("run")

    web_gate = jobs.fetch("web")
    assert_equal "Hive web (Rails tests + system)", web_gate.fetch("name")
    assert_equal "${{ always() }}", web_gate.fetch("if")
    assert_equal "web-tests", web_gate.fetch("needs")
    gate_step = web_gate.fetch("steps").find { |step| step["name"] == "Require Rails integration, system, and golden-path gates" }
    assert_equal "${{ needs.web-tests.result }}", gate_step.dig("env", "HIVE_WEB_TESTS_RESULT")
    assert_equal 'test "$HIVE_WEB_TESTS_RESULT" = "success"', gate_step.fetch("run")
    web_notice = web_gate.fetch("steps").find { |step| step["name"] == "Aggregation-only notice (no tests run in this job)" }
    assert web_notice, "web aggregate job must self-describe as an aggregator"
  end

  def test_incident_duration_budget_is_advisory_and_separate_from_functional_e2e
    workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
    jobs = workflow.fetch("jobs")
    e2e = jobs.fetch("e2e")
    advisory = jobs.fetch("incident-duration-budget")
    incident_budget_script = "test/e2e/check_incident_budget.rb"

    e2e_steps = e2e.fetch("steps")
    integrity_steps = e2e_steps.select do |step|
      step.fetch("run", "").include?(incident_budget_script)
    end
    assert_equal 1, integrity_steps.length
    integrity = integrity_steps.fetch(0)
    assert_equal(
      'ruby test/e2e/check_incident_budget.rb "$HIVE_E2E_RUNS_DIR" --integrity-only',
      integrity.fetch("run")
    )
    refute_includes integrity.fetch("run"), "--timing-only"
    assert_equal "incident duration budget (advisory)", advisory.fetch("name")
    assert_equal "e2e", advisory.fetch("needs")
    # Job-level continue-on-error still publishes a red check run, which Hive
    # review gates read as a CI failure; the tolerance must be step-level.
    refute advisory.key?("continue-on-error")

    ruby_setup = advisory.fetch("steps").find { |step| step["uses"] == "ruby/setup-ruby@v1" }
    assert_equal({ "ruby-version" => "3.4" }, ruby_setup.fetch("with"))
    refute advisory.fetch("steps").any? { |step| step.fetch("run", "").include?("bundle") }

    download = advisory.fetch("steps").find { |step| step["name"] == "Download e2e report" }
    assert_equal DOWNLOAD_ARTIFACT_ACTION, download.fetch("uses")
    assert_equal "hive-e2e-report", download.fetch("with").fetch("name")
    assert_equal "${{ runner.temp }}/hive-e2e-runs", download.fetch("with").fetch("path")

    enforce_steps = advisory.fetch("steps").select do |step|
      step.fetch("run", "").include?(incident_budget_script)
    end
    assert_equal 1, enforce_steps.length
    enforce = enforce_steps.fetch(0)
    assert_equal "budget", enforce.fetch("id")
    assert_equal(
      'ruby test/e2e/check_incident_budget.rb "$HIVE_E2E_RUNS_DIR" --timing-only',
      enforce.fetch("run")
    )
    refute_includes enforce.fetch("run"), "--integrity-only"
    assert_equal true, enforce.fetch("continue-on-error")
    report = advisory.fetch("steps").find { |step| step["name"] == "Report incident duration budget" }
    assert_equal "${{ always() }}", report.fetch("if")
    assert_equal "${{ steps.#{enforce.fetch('id')}.outcome }}",
                 report.fetch("env").fetch("HIVE_INCIDENT_BUDGET_OUTCOME")
    assert_includes report.fetch("run"), "GITHUB_STEP_SUMMARY"
    assert_operator advisory.fetch("steps").index(report), :>, advisory.fetch("steps").index(enforce)
    assert_equal(
      "${{ runner.temp }}/hive-e2e-runs",
      enforce.fetch("env").fetch("HIVE_E2E_RUNS_DIR")
    )

    scenario = e2e_steps.find { |step| step["name"] == "Run real-subprocess scenarios" }
    upload = e2e_steps.find { |step| step.dig("with", "name") == "hive-e2e-report" }
    assert_equal download.fetch("with").fetch("name"), upload.fetch("with").fetch("name")
    assert_equal scenario.fetch("env").fetch("HIVE_E2E_RUNS_DIR"), upload.dig("with", "path")
    assert_equal integrity.fetch("env").fetch("HIVE_E2E_RUNS_DIR"), upload.dig("with", "path")
    assert_equal(
      enforce.fetch("env").fetch("HIVE_E2E_RUNS_DIR"),
      download.fetch("with").fetch("path")
    )
    assert_operator e2e_steps.index(upload), :>, e2e_steps.index(scenario)
    assert_operator e2e_steps.index(upload), :>, e2e_steps.index(integrity)

    required_needs = jobs.fetch("required-test-gate").fetch("needs")
    assert_includes required_needs, "e2e"
    refute_includes required_needs, "incident-duration-budget"
  end

  def test_incident_duration_summary_reports_timing_outcomes_and_skipped_measurements
    workflow = YAML.safe_load_file(File.join(ROOT, ".github", "workflows", "ci.yml"), aliases: true)
    steps = workflow.fetch("jobs").fetch("incident-duration-budget").fetch("steps")
    report = steps.find { |step| step["name"] == "Report incident duration budget" }
    assert report, "timing overruns must remain visible in the job summary"

    Dir.mktmpdir("incident-summary") do |dir|
      { "failure" => "exceeded", "success" => "stayed within", "skipped" => "was not measured" }.each do |outcome, expected|
        summary = File.join(dir, "#{outcome}.md")
        output, status = Open3.capture2e(
          { "HIVE_INCIDENT_BUDGET_OUTCOME" => outcome, "GITHUB_STEP_SUMMARY" => summary },
          "bash", "-e", "-c", report.fetch("run")
        )

        assert status.success?, output
        assert_includes File.read(summary), "Incident duration #{expected}"
      end
    end
  end

  def test_ci_gate_tasks_fail_when_no_non_skipped_asserting_test_runs
    output, status = Open3.capture2e(
      {
        "HIVE_REQUIRE_TEST_RUNS" => "1",
        "GEM_PATH" => Gem.path.join(File::PATH_SEPARATOR)
      },
      RbConfig.ruby,
      "-I#{File.join(ROOT, "test")}",
      "-I#{File.join(ROOT, "lib")}",
      "-e",
      'require "test_helper"',
      chdir: ROOT
    )

    refute status.success?, output
    assert_includes output, "CI gate selected zero non-skipped tests with assertions"
  end

  def test_coverage_prepare_shard_rejects_invalid_metadata
    cases = [
      [ { "HIVE_COVERAGE_SHARD_INDEX" => nil }, "index, count, and run ID must be provided" ],
      [ { "HIVE_COVERAGE_SHARD_INDEX" => "nope" }, "index, count, and run ID must be provided" ],
      [ { "HIVE_COVERAGE_SHARD_INDEX" => "6" }, "coverage shard must be 0..5 of 6" ],
      [ { "HIVE_COVERAGE_SHARD_COUNT" => "5" }, "coverage shard must be 0..5 of 6" ],
      [ { "HIVE_COVERAGE_RUN_ID" => "" }, "HIVE_COVERAGE_RUN_ID must not be empty" ]
    ]
    baseline = {
      "HIVE_COVERAGE_SHARD_INDEX" => "0",
      "HIVE_COVERAGE_SHARD_COUNT" => "6",
      "HIVE_COVERAGE_RUN_ID" => "task-contract"
    }

    cases.each do |overrides, expected|
      output = capture_io do
        with_env(baseline.merge(overrides)) do
          with_loaded_rakefile do
            assert_raises(SystemExit) { Rake::Task["coverage:prepare_shard"].invoke }
          end
        end
      end.join
      assert_includes output, expected
    end
  end

  def test_coverage_prepare_shard_assigns_catalog_preload_to_first_collector_only
    { "0" => "1", "1" => "0", "5" => "0" }.each do |shard_index, expected|
      env = {
        "HIVE_COVERAGE_SHARD_INDEX" => shard_index,
        "HIVE_COVERAGE_SHARD_COUNT" => "6",
        "HIVE_COVERAGE_RUN_ID" => "preload-contract-#{shard_index}",
        "HIVE_COVERAGE" => nil,
        "HIVE_COVERAGE_ROOT" => nil,
        "HIVE_COVERAGE_COLLECT_ONLY" => nil,
        "HIVE_COVERAGE_LOAD_ALL" => nil,
        "HIVE_REQUIRE_TEST_RUNS" => nil,
        "RUBYOPT" => nil
      }

      with_env(env) do
        with_loaded_rakefile do
          with_replaced_singleton_method(FileUtils, :rm_rf, ->(_path) { }) do
            with_replaced_singleton_method(FileUtils, :rm_f, ->(_path) { }) do
              Rake::Task["coverage:prepare_shard"].invoke
            end
          end

          assert_equal expected, ENV.fetch("HIVE_COVERAGE_LOAD_ALL")
        end
      end
    end
  end

  def test_coverage_collect_rejects_missing_results_and_errors_then_writes_manifest
    coverage_state = coverage_state_snapshot
    run_id = "task-contract-#{Process.pid}"
    resultset = File.join(ROOT, "coverage", ".resultset", run_id)
    env = {
      "HIVE_COVERAGE_RUN_ID" => run_id,
      "HIVE_COVERAGE_SHARD_INDEX" => "0",
      "HIVE_COVERAGE_SHARD_COUNT" => "6",
      "HIVE_COVERAGE_REVISION" => "reviewed-head",
      "HIVE_COVERAGE_WORKFLOW_RUN_ID" => "1234"
    }
    FileUtils.rm_rf(resultset)
    FileUtils.mkdir_p(resultset)

    output = capture_io do
      with_env(env) do
        with_loaded_rakefile do
          task = Rake::Task["coverage:collect"]
          task.clear_prerequisites
          assert_raises(SystemExit) { task.invoke }
        end
      end
    end.join
    assert_includes output, "coverage shard wrote no process results"

    File.binwrite(File.join(resultset, "1-8.marshal"), Marshal.dump({}))
    File.write(File.join(resultset, "1-8.error.json"), JSON.dump(error_class: "IOError"))
    output = capture_io do
      with_env(env) do
        with_loaded_rakefile do
          task = Rake::Task["coverage:collect"]
          task.clear_prerequisites
          assert_raises(SystemExit) { task.invoke }
        end
      end
    end.join
    assert_includes output, "coverage shard recorded dump errors"

    FileUtils.rm_f(File.join(resultset, "1-8.error.json"))
    output = capture_io do
      with_env(env) do
        with_loaded_rakefile do
          task = Rake::Task["coverage:collect"]
          task.clear_prerequisites
          task.invoke
        end
      end
    end.join
    manifest = JSON.parse(File.read(File.join(resultset, "manifest.json")))
    assert_includes output, "Collected 1 coverage process result(s)"
    assert_equal HiveTestCoverage::SHARD_MANIFEST_SCHEMA, manifest.fetch("schema")
    assert_equal 0, manifest.fetch("shard_index")
    assert_equal [ "1-8.marshal" ], manifest.fetch("process_results")
    refute_empty manifest.fetch("test_files")
  ensure
    restore_coverage_state(coverage_state) if coverage_state
    FileUtils.rm_rf(resultset) if resultset
  end

  private

  def coverage_state_snapshot
    HiveTestCoverage.instance_variables.to_h do |ivar|
      [ ivar, HiveTestCoverage.instance_variable_get(ivar) ]
    end
  end

  def restore_coverage_state(snapshot)
    HiveTestCoverage.instance_variables.each do |ivar|
      HiveTestCoverage.remove_instance_variable(ivar) unless snapshot.key?(ivar)
    end
    snapshot.each { |ivar, value| HiveTestCoverage.instance_variable_set(ivar, value) }
  end

  def with_loaded_rakefile
    previous_application = Rake.application
    Rake.application = Rake::Application.new
    load File.join(ROOT, "Rakefile")
    yield
  ensure
    RAKEFILE_CONSTANTS.each do |name|
      Object.send(:remove_const, name) if Object.const_defined?(name, false)
    end
    Rake.application = previous_application
  end
end
