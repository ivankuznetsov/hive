require "test_helper"
require "hive/config"

class ConfigTest < Minitest::Test
  def test_proposal_defaults_are_fail_closed_and_configuration_is_closed
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir).fetch("proposals")

      assert_equal({}, cfg.fetch("evaluators"))
      assert_equal({}, cfg.fetch("authorities"))
      assert_equal "restricted", cfg.dig("evidence", "visibility")
      assert_equal "task", cfg.dig("evidence", "retention")
      assert_equal [ "https" ], cfg.dig("evidence", "allowed_link_schemes")
      assert_equal 256, cfg.dig("limits", "max_pending_sources")

      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        proposals:
          evaluators:
            benchmark-reviewer:
              workflows: [coding]
              stages: [4-execute]
              agent_profiles: [codex]
          authorities:
            proposal-operator:
              kind: operator
              capabilities: [decide, supersede, rollback]
              version: 1
              revoked: false
      YAML
      assert_equal [ "coding" ],
                   Hive::Config.load(dir).dig("proposals", "evaluators", "benchmark-reviewer", "workflows")
      assert_equal %w[decide supersede rollback],
                   Hive::Config.load(dir).dig("proposals", "authorities", "proposal-operator", "capabilities")

      {
        "surprise: true" => /unknown field.*surprise/i,
        "evidence: { visibility: public }" => /visibility.*restricted.*project/i,
        "limits: { max_pending_sources: 0 }" => /max_pending_sources.*positive/i,
        "evaluators: { bad: { workflows: nope } }" => /workflows.*array/i,
        "authorities: { bad: { kind: agent, capabilities: [], version: 1, revoked: false } }" =>
          /kind.*operator.*policy/i,
        "authorities: { bad: { kind: operator, capabilities: [publish], version: 1, revoked: false } }" =>
          /capabilities.*malformed/i,
        "authorities: { bad: { kind: operator, capabilities: [], version: 0, revoked: false } }" =>
          /version.*positive/i
      }.each do |fragment, pattern|
        File.write(config_path, "proposals:\n  #{fragment}\n")
        assert_match pattern, assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }.message
      end
    end
  end

  def test_proposal_configuration_rejects_every_nested_shape_and_policy_boundary
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      reject_fragment = lambda do |yaml, pattern|
        File.write(config_path, "proposals:\n#{yaml.lines.map { |line| "  #{line}" }.join}")
        error = assert_raises(Hive::ConfigError, "expected rejection for #{yaml.inspect}") do
          Hive::Config.load(dir)
        end
        assert_match(pattern, error.message)
      end

      reject_fragment.call("evaluators: []\n", /evaluators.*bounded Hash/i)
      reject_fragment.call("evaluators:\n  'Bad Identity': {}\n", /evaluators identity.*malformed/i)
      reject_fragment.call("authorities: []\n", /authorities.*bounded Hash/i)
      reject_fragment.call("authorities:\n  'Bad Identity': {}\n", /authorities identity.*malformed/i)
      reject_fragment.call(<<~YAML, /revoked.*boolean/i)
        authorities:
          bad:
            kind: operator
            capabilities: []
            version: 1
            revoked: nope
      YAML
      reject_fragment.call(<<~YAML, /validity timestamp.*ISO 8601/i)
        authorities:
          bad:
            kind: operator
            capabilities: []
            version: 1
            revoked: false
            valid_from: 'not-a-time'
      YAML
      reject_fragment.call(<<~YAML, /empty validity interval/i)
        authorities:
          bad:
            kind: operator
            capabilities: []
            version: 1
            revoked: false
            valid_from: '2026-08-30T12:00:00Z'
            valid_until: '2026-08-30T12:00:00Z'
      YAML
      reject_fragment.call("evidence: nope\n", /evidence.*must be a Hash/i)
      reject_fragment.call("evidence: { retention: forever }\n", /retention.*invalid/i)
      reject_fragment.call("evidence: { allowed_link_schemes: ['not valid'] }\n", /link_schemes.*malformed/i)
      reject_fragment.call("limits: nope\n", /limits.*must be a Hash/i)
      reject_fragment.call("limits: { max_project_events: 10, max_proposal_events: 11 }\n",
                           /proposal-level limits.*cannot exceed/i)
      reject_fragment.call("context: nope\n", /context.*must be a Hash/i)
      reject_fragment.call("context: { max_items: 0 }\n", /context.max_items.*positive/i)

      File.write(config_path, <<~YAML)
        proposals:
          authorities:
            timed:
              kind: operator
              capabilities: [decide]
              version: 1
              revoked: false
              valid_from: '2026-08-30T12:00:00Z'
              valid_until: '2026-08-31T12:00:00Z'
      YAML
      assert_equal "2026-08-31T12:00:00Z",
                   Hive::Config.load(dir).dig("proposals", "authorities", "timed", "valid_until")
    end
  end

  def test_plan_review_defaults_are_closed_and_conservative
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)
      review = cfg.fetch("plan_review")

      assert_equal true, review.fetch("enabled")
      assert_equal "skip", review.fetch("minimum_level")
      assert_equal "skip", review.dig("coding", "minimum_level")
      assert_equal 5, review.dig("skip", "max_files")
      assert_equal 2, review.dig("attempts", "max_transient")
      assert_equal 1800, review.dig("attempts", "timeout_sec")
      assert_equal "ce_doc_review", review.fetch("adapter")
      assert_equal "grok-4.6", review.dig("routes", "adversarial", "model")
      assert_equal "native_grok_build", review.dig("routes", "adversarial", "route")
      assert_equal [], review.fetch("approval_policies")
    end
  end

  def test_load_validates_plan_review_levels_paths_attempts_and_closed_keys
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        plan_review:
          minimum_level: standard
          coding:
            minimum_level: mandatory
          protected_paths: ["config/**"]
          attempts:
            max_transient: 3
            timeout_sec: 120
      YAML

      cfg = Hive::Config.load(dir)
      assert_equal "standard", cfg.dig("plan_review", "minimum_level")
      assert_equal "mandatory", cfg.dig("plan_review", "coding", "minimum_level")
      assert_equal [ "config/**" ], cfg.dig("plan_review", "protected_paths")

      {
        "minimum_level: lower" => /minimum_level.*one of/i,
        "protected_paths: ['../secret']" => /protected_paths.*relative path glob/i,
        "attempts: { max_transient: -1 }" => /max_transient.*at least 0/i,
        "surprise: true" => /unknown field.*surprise/i
      }.each do |fragment, pattern|
        File.write(config_path, "plan_review:\n  #{fragment}\n")
        error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_match pattern, error.message
      end
    end
  end

  def test_load_rejects_unknown_plan_review_approval_action_and_risk
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      policy = <<~YAML
        plan_review:
          approval_policies:
            - id: bounded_policy
              version: 1
              action: approve_finding
              risk: low
              paths: ["lib/hive/parser.rb"]
              valid_from: "2026-08-12T00:00:00Z"
              valid_until: "2026-08-13T00:00:00Z"
              revoked: false
      YAML
      File.write(config_path, policy.sub("approve_finding", "approve_everything"))
      assert_match(/action.*approve_finding/i,
                   assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }.message)

      File.write(config_path, policy.sub("risk: low", "risk: catastrophic"))
      assert_match(/risk.*low.*critical/i,
                   assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }.message)
    end
  end

  def test_load_rejects_every_closed_plan_review_configuration_boundary
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      invalid_documents = {
        "plan_review:\n  enabled: false\n" => /cannot be disabled/i,
        "plan_review:\n  coding: nope\n" => /coding.*must be a Hash/i,
        "plan_review:\n  adapter: unknown\n" => /adapter.*must be one of/i,
        "plan_review:\n  reviewers:\n    primary: unknown_route\n" => /must name a registered model route/i,
        "plan_review:\n  coverage:\n    required: nope\n" => /required.*must be an Array/i,
        "plan_review:\n  coverage:\n    required: [correctness, correctness]\n" => /contains duplicates/i,
        "plan_review:\n  coverage:\n    required: [correctness]\n    optional: [correctness]\n" => /cannot be both required and optional/i,
        "plan_review:\n  routes:\n    primary: nope\n" => /routes\.primary.*must be a Hash/i,
        "plan_review:\n  routes:\n    fallbacks: nope\n" => /fallbacks.*must be an Array/i,
        "plan_review:\n  routes:\n    fallbacks: [nope]\n" => /fallbacks\[0\].*must be a Hash/i,
        "plan_review:\n  routes:\n    planner_revision_fallback: nope\n" => /planner_revision_fallback.*must be a Hash/i,
        "plan_review:\n  routes:\n    decision_triage: nope\n" => /decision_triage.*must be a Hash/i,
        "plan_review:\n  routes:\n    primary:\n      model: ''\n" => /primary\.model.*must be non-empty/i,
        "plan_review:\n  routes:\n    primary:\n      effort: impossible\n" => /primary\.effort.*must be one of/i,
        "plan_review:\n  approval_policies: nope\n" => /approval_policies.*must be an Array/i,
        "plan_review:\n  approval_policies: [nope]\n" => /approval_policies\[0\].*must be a Hash/i,
        "plan_review:\n  adversarial_min_level: skip\n" => /adversarial_min_level.*"standard", "mandatory" or "off"/i,
        "plan_review:\n  max_revision_rounds:\n    standard: 0\n" => /max_revision_rounds\.standard.*at least 1/i,
        "plan_review:\n  max_revision_rounds:\n    other: 1\n" => /max_revision_rounds/i,
        "review:\n  severity_gate_from_pass: 0\n" => /severity_gate_from_pass.*positive integer/i
      }
      invalid_documents.each do |document, pattern|
        File.write(config_path, document)
        assert_match pattern, assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }.message
      end

      File.write(config_path, <<~YAML)
        plan_review:
          routes:
            fallbacks:
              - agent: codex
                model: gpt-5.6-sol
                family: openai
                effort: high
                route: fallback-codex
      YAML
      assert_equal "fallback-codex",
                   Hive::Config.load(dir).dig("plan_review", "routes", "fallbacks", 0, "route")

      File.write(config_path, <<~YAML)
        plan_review:
          routes:
            planner_revision_fallback:
              agent: codex
              model: gpt-5.6-sol
              family: openai
              effort: high
              route: native_codex
      YAML
      assert_equal "gpt-5.6-sol",
                   Hive::Config.load(dir).dig(
                     "plan_review", "routes", "planner_revision_fallback", "model"
                   )

      File.write(config_path, <<~YAML)
        plan_review:
          routes:
            decision_triage:
              agent: claude
              model: claude-sonnet-5-5
              family: anthropic
              effort: low
              route: claude-code/v1
      YAML
      assert_equal "claude-sonnet-5-5",
                   Hive::Config.load(dir).dig("plan_review", "routes", "decision_triage", "model")

      policy = {
        "id" => "bounded_policy", "version" => 1, "action" => "approve_finding",
        "risk" => "low", "paths" => [ "lib/**" ],
        "valid_from" => "2026-08-12T00:00:00Z",
        "valid_until" => "2026-08-13T00:00:00Z", "revoked" => false
      }
      [
        [ [ policy, JSON.parse(JSON.generate(policy)) ], /unique lowercase identifier/i ],
        [ [ policy.merge("revoked" => "no") ], /revoked.*true or false/i ],
        [ [ policy.merge("valid_from" => "yesterday") ], /valid_from.*ISO-8601/i ],
        [ [ policy.merge("valid_until" => nil) ], /valid_until.*ISO-8601/i ]
      ].each do |policies, pattern|
        File.write(config_path, { "plan_review" => { "approval_policies" => policies } }.to_yaml)
        assert_match pattern, assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }.message
      end
    end
  end

  def test_load_accepts_disabled_plan_review_only_for_explicit_benchmark_runtime
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, "plan_review:\n  enabled: false\n")

      with_env("HIVE_BENCH_ALLOW_DISABLED_PLAN_REVIEW" => "1") do
        assert_equal false, Hive::Config.load(dir).dig("plan_review", "enabled")
      end

      assert_match(/cannot be disabled/i,
                   assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }.message)
    end
  end

  def test_registry_round_trips_repository_identity
    with_tmp_global_config do
      with_tmp_git_repo do |repo|
        remote = File.join(File.dirname(repo), "remote.git")
        FileUtils.mkdir_p(remote)
        run!("git", "-C", repo, "remote", "add", "origin", remote)

        Hive::Config.register_project(name: "sample", path: repo)
        entry = Hive::Config.registered_projects.find { |candidate| candidate["name"] == "sample" }

        assert_equal Hive::RepositoryIdentity.normalize(remote), entry["repository_identity"]
      end
    end
  end

  def test_registry_preserves_project_identity_but_rotates_registration_on_path_replacement
    with_tmp_global_config do
      first = Hive::Config.register_project(name: "sample", path: "/tmp/first")
      second = Hive::Config.register_project(name: "sample", path: "/tmp/second")

      assert_match(Hive::Config::PROJECT_UUID, first.fetch("project_id"))
      assert_equal first.fetch("project_id"), second.fetch("project_id")
      refute_equal first.fetch("registration_id"), second.fetch("registration_id")
      refute_equal first.fetch("registered_at"), second.fetch("registered_at")

      repeated = Hive::Config.register_project(name: "sample", path: "/tmp/second")
      assert_equal second.fetch("registration_id"), repeated.fetch("registration_id")
      assert_equal second.fetch("registered_at"), repeated.fetch("registered_at")
    end
  end

  def test_membership_history_rebuilds_a_missing_event_id_index
    existing = {
      "event_id" => "existing-event", "kind" => "registered",
      "occurred_at" => "2026-08-30T09:00:00Z", "before" => {}, "after" => {}
    }
    data = { "project_membership_history" => [ existing ] }

    appended = Hive::Config.send(
      :append_membership_history!, data,
      kind: "unregistered", occurred_at: "2026-08-30T10:00:00Z",
      before: { "project_id" => "project-1" }, after: {}
    )

    assert_equal true, data.dig("project_membership_event_ids", "existing-event")
    assert_equal true,
                 data.dig("project_membership_event_ids", appended.fetch("event_id"))
  end

  def test_registry_projects_are_synchronized_into_the_active_control_plane
    with_tmp_global_config do
      with_tmp_dir do |project|
        entry = Hive::Config.register_project(name: "sample", path: project)
        row = Hive::RuntimeControlPlane.database.read do |db|
          db[:projects].where(project_id: entry.fetch("project_id")).first
        end

        assert_equal entry.fetch("registration_id"), row.fetch(:registration_id)
        assert_equal "sample", row.fetch(:name)
        assert_equal project, row.fetch(:observed_path)
        assert_equal File.join(project, ".hive-state"), row.fetch(:state_root_path)
        assert_equal 1, row.fetch(:active)

        Hive::Config.unregister_project(name: "sample")
        active = Hive::RuntimeControlPlane.database.read do |db|
          db[:projects].where(project_id: entry.fetch("project_id")).get(:active)
        end
        assert_equal 0, active
      end
    end
  end

  def test_deregistered_project_reuses_its_sql_identity_when_registered_again
    with_tmp_global_config do
      with_tmp_dir do |project|
        original = Hive::Config.register_project(name: "sample", path: project)
        Hive::Config.unregister_project(name: "sample")

        restored = Hive::Config.register_project(name: "sample", path: project)

        assert_equal original.fetch("project_id"), restored.fetch("project_id")
        assert_equal original.fetch("registration_id"), restored.fetch("registration_id")
        assert_equal original.fetch("registered_at"), restored.fetch("registered_at")
        rows = Hive::RuntimeControlPlane.database.read do |db|
          db[:projects].where(name: "sample").all
        end
        assert_equal 1, rows.length
        assert_equal 1, rows.first.fetch(:active)
      end
    end
  end

  def test_registry_retry_reconciles_a_stale_runtime_projection
    with_tmp_global_config do |home|
      with_tmp_dir do |project|
        entry = Hive::Config.register_project(name: "sample", path: project)
        File.write(File.join(home, "config.yml"), { "registered_projects" => [] }.to_yaml)

        assert_nil Hive::Config.unregister_project(name: "sample")
        active = Hive::RuntimeControlPlane.database.read do |db|
          db[:projects].where(project_id: entry.fetch("project_id")).get(:active)
        end
        assert_equal 0, active
      end
    end
  end

  def test_registry_does_not_create_a_runtime_database_before_activation
    with_tmp_global_config(runtime: false) do
      Hive::Config.register_project(name: "sample", path: "/tmp/sample")

      refute File.exist?(Hive::Paths.runtime_control_plane_path)
    end
  end

  def test_missing_registry_file_deactivates_runtime_projects
    with_tmp_global_config do |home|
      timestamp = Hive::RuntimeControlPlane::Codec.dump_time(Time.now.utc)
      Hive::RuntimeControlPlane.database.transaction do |db|
        installation = db[:installations].get(:installation_id)
        db[:projects].insert(
          project_id: "orphan-project", installation_id: installation,
          registration_id: "orphan-project", name: "orphan",
          observed_path: "/tmp/orphan", state_root_path: "/tmp/orphan/.hive-state",
          active: 1, registered_at: timestamp, last_observed_at: timestamp
        )
      end
      File.delete(File.join(home, "config.yml"))

      Hive::Config.send(:sync_runtime_projects!)

      active = Hive::RuntimeControlPlane.database.read do |db|
        db[:projects].where(project_id: "orphan-project").get(:active)
      end
      assert_equal 0, active
    end
  end

  def test_runtime_registry_sync_wraps_database_errors
    with_tmp_global_config do
      database = Object.new
      database.define_singleton_method(:transaction) { |**| raise Sequel::DatabaseError, "offline" }

      error = with_replaced_singleton_method(
        Hive::RuntimeControlPlane, :database, -> { database }
      ) do
        assert_raises(Hive::ConfigError) { Hive::Config.send(:sync_runtime_projects!) }
      end
      assert_includes error.message, "registry synchronization failed"
    end
  end

  def test_retired_runtime_identity_is_ambiguous_or_unavailable_fail_closed
    with_tmp_global_config do
      timestamp = Hive::RuntimeControlPlane::Codec.dump_time(Time.now.utc)
      Hive::RuntimeControlPlane.database.transaction do |db|
        installation = db[:installations].get(:installation_id)
        [ [ "retired", "/tmp/retired-0/.hive-state" ],
          [ "other", "/tmp/retired/.hive-state" ] ].each_with_index do |(name, state_root), index|
          db[:projects].insert(
            project_id: "retired-#{index}", installation_id: installation,
            registration_id: "retired-#{index}", name: name,
            observed_path: "/tmp/retired-#{index}",
            state_root_path: state_root,
            active: 0, registered_at: timestamp, last_observed_at: timestamp
          )
        end
      end

      error = assert_raises(Hive::ConfigError) do
        Hive::Config.send(
          :inactive_runtime_project_identity,
          name: "retired", state_root_path: "/tmp/retired/.hive-state"
        )
      end
      assert_includes error.message, "ambiguous"

      database = Object.new
      database.define_singleton_method(:read) { raise Sequel::DatabaseError, "offline" }
      error = with_replaced_singleton_method(
        Hive::RuntimeControlPlane, :database, -> { database }
      ) do
        assert_raises(Hive::ConfigError) do
          Hive::Config.send(
            :inactive_runtime_project_identity,
            name: "retired", state_root_path: "/tmp/retired/.hive-state"
          )
        end
      end
      assert_includes error.message, "identity is unavailable"
    end
  end

  def test_legacy_registry_identity_backfill_is_explicit_and_emits_no_event
    with_tmp_global_config do |home|
      path = File.join(home, "config.yml")
      File.write(path, { "registered_projects" => [ { "name" => "old", "path" => "/tmp/old" } ] }.to_yaml)

      assert Hive::Config.ensure_project_identities!(now: Time.utc(2026, 7, 22))
      row = YAML.safe_load(File.read(path)).fetch("registered_projects").first
      assert_match(Hive::Config::PROJECT_UUID, row.fetch("project_id"))
      before_backfill = Hive::Config.send(:registry_project_id, {
        "name" => "old", "path" => "/tmp/old"
      })
      assert_equal before_backfill, row.fetch("project_id")
      assert_equal "legacy:#{row.fetch('project_id')}", row.fetch("registration_id")
      assert_equal false, Hive::Config.ensure_project_identities!(now: Time.utc(2026, 7, 23))
    end
  end

  def test_registry_backfill_repairs_missing_epoch_with_existing_project_identity
    with_tmp_global_config do
      project_id = SecureRandom.uuid
      registered_at = "2026-01-01T00:00:00Z"
      row = { "name" => "old", "path" => "/missing/old", "project_id" => project_id,
              "registered_at" => registered_at }
      File.write(Hive::Config.global_config_path, { "registered_projects" => [ row ] }.to_yaml)

      assert Hive::Config.ensure_project_identities!(now: Time.utc(2026, 7, 22))
      persisted = YAML.safe_load_file(Hive::Config.global_config_path)
      repaired = persisted.fetch("registered_projects").first
      assert_equal project_id, repaired.fetch("project_id")
      assert_equal "legacy:#{project_id}", repaired.fetch("registration_id")
      assert_equal registered_at, repaired.fetch("registered_at")
      refute persisted.key?("project_membership_history")
      refute Hive::Config.ensure_project_identities!(now: Time.utc(2026, 7, 23))
    end
  end

  def test_registry_backfill_adds_canonical_path_even_when_project_id_exists
    with_tmp_global_config do |home|
      project = Dir.mktmpdir("hive-registry-real-path")
      path = File.join(home, "config.yml")
      project_id = SecureRandom.uuid
      File.write(
        path,
        {
          "registered_projects" => [
            {
              "name" => "old",
              "path" => project,
              "project_id" => project_id
            }
          ]
        }.to_yaml
      )

      assert Hive::Config.ensure_project_identities!
      row = YAML.safe_load(
        File.read(path)
      ).fetch("registered_projects").first
      assert_equal project_id, row.fetch("project_id")
      assert_equal File.realpath(project), row.fetch("real_path")
      assert_equal File.realpath(project),
                   Hive::Config.registered_projects.first
                               .fetch("real_path")
    ensure
      FileUtils.rm_rf(project) if project
    end
  end

  include HiveTestHelper

  def test_load_returns_defaults_when_no_config_file
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)
      assert_nil cfg["max_review_passes"],
                 "deprecated max_review_passes key must be absent from DEFAULTS"
      # Generous defaults bumped ~5x in plan 2026-05-04-001 / ADR-023.
      assert_equal 50, cfg["budget_usd"]["brainstorm"]
      assert_equal 500, cfg["budget_usd"]["execute_implementation"]
      assert_nil cfg["budget_usd"]["execute_review"],
                 "deprecated execute_review key must be absent from DEFAULTS"
      assert_equal 100, cfg["budget_usd"]["patrol"]
      assert_equal 3600, cfg["timeout_sec"]["patrol"]
      refute cfg["budget_usd"].key?("digest")
      refute cfg["timeout_sec"].key?("digest")
      assert_equal "8-finalize", cfg["dependency_gate_stage"]
      assert_equal "coding", cfg["default_workflow"]
      assert_equal true, cfg.dig("daemon", "auto_retry", "enabled")
      assert_equal 5, cfg["attempt_heartbeat_sec"]
      assert_equal 30, cfg["attempt_stale_sec"]
      assert_equal 30, cfg["attempt_launch_timeout_sec"]
      assert_equal 30, cfg["attempt_first_heartbeat_timeout_sec"]
      assert_equal 30, cfg["attempt_bookkeeping_timeout_sec"]
      assert_nil cfg.dig("review", "adhoc", "reviewers")
      assert_equal false, cfg.dig("review", "adhoc", "fix")
      assert_nil cfg.dig("open_pr", "agent")
      assert_nil cfg.dig("review", "ci", "agent")
      assert_nil cfg.dig("review", "fix", "agent")
      refute cfg.key?("models"),
             "an absent models map must not change the serialized config shape"
      assert_equal dir, cfg["project_root"]
    end
  end

  def test_load_parses_project_owned_models_without_collapsing_absent_fields
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        models:
          plan:
            model: " gpt-5.6-sol "
          review:
            effort: xhigh
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal({ "model" => "gpt-5.6-sol" }, cfg.dig("models", "plan"))
      assert_equal({ "effort" => "xhigh" }, cfg.dig("models", "review"))
      refute cfg.dig("models", "plan").key?("effort")
      refute cfg.dig("models", "review").key?("model")
    end
  end

  def test_load_rejects_project_models_before_emitting_legacy_config_warning
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        review:
          reviewers: []
        models:
          plan:
            agent: codex
      YAML

      _out, err = capture_io do
        error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_match(/models\.plan.*unknown field.*agent/i, error.message)
      end

      assert_empty err, "structural model validation must run before warnings"
    end
  end

  def test_load_rejects_removed_digest_model_route
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        models:
          digest:
            model: gpt-5.6-sol
      YAML

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_match(/models\.digest.*unknown/i, error.message)
      assert_includes error.message, config_path
    end
  end

  def test_load_rejects_reachable_unsupported_model_control_before_warnings
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        review:
          reviewers: []
        plan:
          agent: pi
        models:
          plan:
            effort: high
      YAML

      _out, err = capture_io do
        error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_match(/models\.plan\.effort/i, error.message)
        assert_match(/agent profile :pi.*does not support reasoning effort/i, error.message)
      end

      assert_empty err, "capability validation must run before legacy warnings"
    end
  end

  def test_load_skips_capability_validation_for_disabled_patrol
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        patrol:
          enabled: false
          agent: pi
        models:
          patrol:
            effort: high
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "high", cfg.dig("models", "patrol", "effort")
    end
  end

  def test_load_validates_enabled_patrol_profile
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        patrol:
          enabled: true
          agent: pi
        models:
          patrol:
            effort: high
      YAML

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_match(/models\.patrol\.effort.*effective for patrol_review/i, error.message)
      assert_match(/agent profile :pi.*does not support reasoning effort/i, error.message)
    end
  end

  def test_load_accepts_a_dedicated_opencode_patrol_fix_identity
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        models:
          patrol_review:
            model: gpt-5.6-sol
            effort: xhigh
        patrol:
          enabled: true
          agent: codex
          fix:
            agent: opencode
            model: openrouter/stealth/ox-alpha
            effort: high
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "codex", cfg.dig("patrol", "agent")
      assert_equal "gpt-5.6-sol", cfg.dig("models", "patrol_review", "model")
      assert_equal "opencode", cfg.dig("patrol", "fix", "agent")
      assert_equal "openrouter/stealth/ox-alpha", cfg.dig("patrol", "fix", "model")
      assert_equal "high", cfg.dig("patrol", "fix", "effort")
    end
  end

  def test_load_rejects_malformed_or_unknown_patrol_fix_identity
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, "patrol:\n  fix: opencode\n")

      malformed = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/patrol\.fix.*must be a Hash/, malformed.message)

      File.write(config_path, "patrol:\n  fix:\n    agent: missing\n")
      unknown = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/patrol\.fix\.agent.*not a registered AgentProfile/, unknown.message)

      File.write(
        config_path,
        "patrol:\n  fix:\n    agent: opencode\n    model: ox-alpha\n    effort: high\n"
      )
      invalid = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/patrol\.fix identity.*exact provider\/model route/, invalid.message)
    end
  end

  def test_load_accepts_incompatible_coarse_field_fully_shadowed_for_reachable_calls
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        models:
          review:
            effort: minimal
          review_triage:
            effort: high
          review_fix:
            effort: high
          review_ci:
            effort: high
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "minimal", cfg.dig("models", "review", "effort")
    end
  end

  def test_load_rejects_incompatible_coarse_field_when_one_reachable_call_is_unshadowed
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        models:
          review:
            effort: minimal
          review_triage:
            effort: high
          review_ci:
            effort: high
      YAML

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_match(/models\.review\.effort.*effective for review_fix/i, error.message)
      assert_match(/agent profile :claude/i, error.message)
    end
  end

  def test_load_treats_string_and_argv_review_ci_commands_as_reachable
    [ "bundle exec rake test", [ "bundle", "exec", "rake", "test" ] ].each do |command|
      with_tmp_dir do |dir|
        config_path = File.join(dir, ".hive-state", "config.yml")
        FileUtils.mkdir_p(File.dirname(config_path))
        File.write(
          config_path,
          {
            "review" => {
              "ci" => {
                "agent" => "pi",
                "command" => command
              }
            },
            "models" => {
              "review_ci" => {
                "effort" => "high"
              }
            }
          }.to_yaml
        )

        error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

        assert_match(/models\.review_ci\.effort/i, error.message)
        assert_match(/agent profile :pi.*does not support reasoning effort/i, error.message)
      end
    end
  end

  def test_load_treats_hosted_checks_as_reachable_without_a_local_ci_command
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(
        config_path,
        {
          "review" => {
            "ci" => { "agent" => "pi", "command" => nil },
            "github_checks" => { "enabled" => true }
          },
          "models" => { "review_ci" => { "effort" => "high" } }
        }.to_yaml
      )

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_match(/models\.review_ci\.effort/i, error.message)
      assert_match(/agent profile :pi.*does not support reasoning effort/i, error.message)
    end
  end

  def test_load_reports_unsupported_keys_before_expanding_an_invalid_hive_state_path
    [ "bad\0state", "~hive-user-that-does-not-exist/.hive-state" ].each do |hive_state_path|
      with_tmp_dir do |dir|
        config_path = File.join(dir, ".hive-state", "config.yml")
        FileUtils.mkdir_p(File.dirname(config_path))
        File.write(config_path, {
          "hive_state_path" => hive_state_path,
          "reviewers" => [],
          "unknown_stage_typo" => {}
        }.to_yaml)

        error = nil
        capture_io do
          error = assert_raises(Hive::UnsupportedProjectConfigError) { Hive::Config.load(dir) }
        end

        assert_includes error.message, "Unknown top-level key `unknown_stage_typo`"
      end
    end
  end

  def test_load_aggregates_unknown_top_level_keys_in_deterministic_order
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, <<~YAML)
        zeta_typo: true
        17: numeric
        alpha_typo: true
      YAML

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      expected_findings = [
        "Unknown top-level key `alpha_typo`.",
        "Unknown top-level key `zeta_typo`.",
        "Unknown top-level key 17."
      ]
      expected_findings.each { |finding| assert_equal 1, error.message.scan(finding).length }
      positions = expected_findings.map { |finding| error.message.index(finding) }
      assert_equal positions.sort, positions
      assert_includes error.message, config_path
    end
  end

  def test_project_key_rendering_survives_an_inspect_failure
    key = Object.new
    key.define_singleton_method(:inspect) { raise "broken inspect" }

    assert_equal "<Object>", Hive::Config.send(:safe_project_key_inspect, key)
  end

  def test_load_accepts_all_static_project_keys_plus_gh
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      raw = Hive::Config.deep_dup(Hive::Config::DEFAULTS)
      raw["gh"] = { "network_timeout_sec" => 60 }
      raw["conditions"] = { "authority" => "markers", "stages" => { "4-execute" => "shadow" } }
      raw["attempt_heartbeat_sec"] = 2
      raw["attempt_stale_sec"] = 3
      raw["attempt_launch_timeout_sec"] = 4
      raw["attempt_first_heartbeat_timeout_sec"] = 5
      File.write(config_path, raw.to_yaml)

      cfg = Hive::Config.load(dir)

      assert_equal raw.keys.sort, (cfg.keys.grep(String) - [ "project_root" ]).sort
      assert_equal 60, cfg.dig("gh", "network_timeout_sec")
      assert_equal "shadow", cfg.dig("conditions", "stages", "4-execute")
    end
  end

  def test_load_accepts_builtin_workflow_stage_override
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, { "inbox" => { "timeout_sec" => 12 } }.to_yaml)

      cfg = Hive::Config.load(dir)

      assert_equal({ "timeout_sec" => 12 }, cfg.fetch("inbox"))
    end
  end

  def test_load_preserves_exact_nested_reviewer_entry
    reviewer = {
      "name" => "codex-native-review",
      "kind" => "codex_review",
      "agent" => "codex",
      "output_basename" => "codex-native-review",
      "prompt_template" => "reviewer_codex_native_review.md.erb",
      "timeout_sec" => 5400
    }

    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, { "review" => { "reviewers" => [ reviewer ] } }.to_yaml)

      cfg = Hive::Config.load(dir)

      assert_equal reviewer, cfg.dig("review", "reviewers", 0)
    end
  end

  def test_shared_value_validation_still_accepts_global_only_keys
    global = Hive::Config.merge_defaults("registered_projects" => [])

    assert_nil Hive::Config.send(:validate!, global, "global config")
  end

  def test_load_records_frozen_field_level_implementation_identity_provenance
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        execute:
          agent: codex
          model: gpt-5.6-sol
        open_pr:
          effort: low
        review:
          ci:
            model: gpt-5.6-terra
          fix:
            agent: claude
            effort: high
      YAML

      cfg = Hive::Config.load(dir)
      provenance = cfg.fetch(Hive::Config::IMPLEMENTATION_IDENTITY_PROVENANCE_KEY)

      assert_equal({ "agent" => "codex", "model" => "gpt-5.6-sol" },
                   provenance.fetch("execute"))
      assert_equal({ "effort" => "low" }, provenance.fetch("open_pr"))
      assert_equal({ "model" => "gpt-5.6-terra" }, provenance.fetch("review.ci"))
      assert_equal({ "agent" => "claude", "effort" => "high" },
                   provenance.fetch("review.fix"))
      assert provenance.frozen?
      assert provenance.values.all?(&:frozen?)
    end
  end

  def test_implementation_identity_fields_use_raw_provenance_not_merged_defaults
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)

      assert_equal({}, Hive::Config.implementation_identity_fields(cfg, "open_pr"))
      assert_equal({}, Hive::Config.implementation_identity_fields(cfg, "review.fix"))

      synthetic = { "review" => { "fix" => { "agent" => "claude" } } }
      assert_equal({ "agent" => "claude" },
                   Hive::Config.implementation_identity_fields(synthetic, "review.fix"))
    end
  end

  def test_deep_freeze_recurses_into_arrays
    value = { "nested" => [ { "model" => "gpt" } ] }

    Hive::Config.deep_freeze(value)

    assert value.frozen?
    assert value.fetch("nested").frozen?
    assert value.dig("nested", 0).frozen?
  end

  def test_load_validates_attempt_timer_relationships
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        attempt_heartbeat_sec: 10
        attempt_stale_sec: 9
      YAML

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes error.message, "attempt_stale_sec"
      assert_includes error.message, "attempt_heartbeat_sec"
    end
  end

  def test_attempt_container_reaping_defaults_on_and_accepts_only_a_boolean_opt_out
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      path = File.join(dir, ".hive-state", "config.yml")
      File.write(path, "{}\n")
      assert_equal true, Hive::Config.load(dir).fetch("attempt_reap_containers")

      File.write(path, "attempt_reap_containers: false\n")
      assert_equal false, Hive::Config.load(dir).fetch("attempt_reap_containers")

      File.write(path, "attempt_reap_containers: \"no\"\n")
      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes error.message, "attempt_reap_containers"
      assert_includes error.message, "true or false"
    end
  end

  def test_load_rejects_non_positive_attempt_timers
    %w[
      attempt_heartbeat_sec
      attempt_stale_sec
      attempt_launch_timeout_sec
      attempt_first_heartbeat_timeout_sec
    ].each do |key|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), "#{key}: 0\n")
        error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_includes error.message, key
        assert_includes error.message, "positive integer"
      end
    end
  end

  def test_bookkeeping_budget_is_independent_of_shorter_lifecycle_windows
    [ 30, 2.5, 60 ].each do |budget|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), {
          "attempt_bookkeeping_timeout_sec" => budget,
          "attempt_launch_timeout_sec" => 1,
          "attempt_first_heartbeat_timeout_sec" => 1
        }.to_yaml)
        cfg = Hive::Config.load(dir)
        assert_equal budget, cfg["attempt_bookkeeping_timeout_sec"]
        assert_equal 1, cfg["attempt_launch_timeout_sec"]
        assert_equal 1, cfg["attempt_first_heartbeat_timeout_sec"]
      end
    end
  end

  def test_bookkeeping_budget_rejects_nonpositive_and_nonfinite_values
    [ 0, -1, Float::INFINITY, -Float::INFINITY, Float::NAN, "30", nil ].each do |budget|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), {
          "attempt_bookkeeping_timeout_sec" => budget
        }.to_yaml)
        error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_includes error.message, "attempt_bookkeeping_timeout_sec"
        assert_includes error.message, "positive finite number"
      end
    end
  end

  def test_load_rewraps_malformed_project_yaml_as_config_error
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, "daemon: [\n")

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_includes error.message, config_path
      assert_includes error.message, "not valid YAML"
    end
  end

  def test_load_rewraps_disallowed_project_yaml_class_as_config_error
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, "daemon: !ruby/object:Object {}\n")

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_includes error.message, config_path
      assert_includes error.message, "not valid YAML"
    end
  end

  def test_load_rewraps_unreadable_project_config_as_config_error
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(config_path)

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_includes error.message, config_path
      assert_includes error.message, "not readable"
    end
  end

  def test_load_rewraps_inaccessible_project_config_parent_as_config_error
    skip "permission bits are not enforced for root" if Process.uid.zero?

    with_tmp_dir do |dir|
      state_dir = File.join(dir, ".hive-state")
      config_path = File.join(state_dir, "config.yml")
      FileUtils.mkdir_p(state_dir)
      File.write(config_path, "daemon:\n  enabled: true\n")
      File.chmod(0o000, state_dir)

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_includes error.message, config_path
      assert_includes error.message, "not readable"
    ensure
      File.chmod(0o700, state_dir) if state_dir && File.exist?(state_dir)
    end
  end

  def test_load_rewraps_project_config_symlink_loop_as_config_error
    with_tmp_dir do |dir|
      state_dir = File.join(dir, ".hive-state")
      config_path = File.join(state_dir, "config.yml")
      FileUtils.mkdir_p(state_dir)
      File.symlink("config.yml", config_path)

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_includes error.message, config_path
      assert_includes error.message, "not readable"
    end
  end

  def test_load_accepts_unquoted_off_for_adversarial_min_level
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        plan_review:
          adversarial_min_level: off
      YAML

      assert_equal "off", Hive::Config.load(dir).dig("plan_review", "adversarial_min_level"),
                   "YAML 1.1 parses bare off as false; it must still mean the off level"
    end
  end

  def test_load_allows_daemon_auto_retry_enabled_override
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          auto_retry:
            enabled: false
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal false, cfg.dig("daemon", "auto_retry", "enabled")
      assert_equal 30, cfg.dig("daemon", "poll_interval_sec"),
                   "nested daemon auto_retry override must deep-merge without dropping siblings"
    end
  end

  def test_load_rejects_non_hash_daemon_auto_retry
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          auto_retry: nope
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_includes err.message, "daemon.auto_retry"
      assert_includes err.message, "must be a hash"
    end
  end

  def test_load_rejects_non_boolean_daemon_auto_retry_enabled
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          auto_retry:
            enabled: sometimes
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_includes err.message, "daemon.auto_retry.enabled"
      assert_includes err.message, "must be a boolean"
    end
  end

  def test_load_accepts_default_workflow_override
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        default_workflow: research
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "research", cfg["default_workflow"]
    end
  end

  def test_load_keeps_default_workflow_when_other_keys_override
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        dependency_gate_stage: 9-done
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "coding", cfg["default_workflow"]
      assert_equal "9-done", cfg["dependency_gate_stage"]
    end
  end

  def test_load_accepts_dependency_gate_stage_done_override
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        dependency_gate_stage: 9-done
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "9-done", cfg["dependency_gate_stage"]
    end
  end

  def test_load_rejects_invalid_dependency_gate_stage
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        dependency_gate_stage: 7-artifacts
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_includes err.message, "dependency_gate_stage"
      assert_includes err.message, "8-finalize"
      assert_includes err.message, "9-done"
    end
  end

  # Patrol is OPT-IN: a project with NO config file (and thus no patrol
  # section) must resolve to disabled. `medium` is the `mode` carried by
  # DEFAULTS for validation, but its `enabled: true` knob is NOT injected
  # because no explicit `mode:` was written — `enabled` falls through to
  # DEFAULTS["patrol"]["enabled"] = false.
  def test_load_leaves_patrol_disabled_when_no_config
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)

      assert_equal "medium", cfg.dig("patrol", "mode")
      assert_equal false, cfg.dig("patrol", "enabled"),
                   "patrol must be opt-in: no config section means disabled"
      assert_equal "continuous", cfg.dig("patrol", "trigger")
      assert_equal 600, cfg.dig("patrol", "poll_interval_sec")
      assert_equal "claude", cfg.dig("patrol", "agent")
      assert_equal "medium", cfg.dig("patrol", "min_confidence_to_fix")
      assert_equal 3, cfg.dig("patrol", "max_findings_per_feature")
      assert_equal 12, cfg.dig("patrol", "max_features_per_cycle")
      assert_equal 70, cfg.dig("patrol", "min_alpha_to_fix")
      assert_equal 1, cfg.dig("patrol", "max_fixes_per_feature_per_cycle")
      assert_equal 6, cfg.dig("patrol", "max_fix_attempts_per_cycle")
      assert_equal 3, cfg.dig("patrol", "max_prs_per_cycle")
      assert_equal 2, cfg.dig("patrol", "max_rework_cycles")
      assert_equal false, cfg.dig("patrol", "draft_prs")
      assert_equal true, cfg.dig("patrol", "review_prs")
      assert_equal({}, cfg.dig("patrol", "fix"))
      assert_equal [], cfg.dig("patrol", "include")
      assert_includes cfg.dig("patrol", "exclude"), "node_modules"
      assert_nil cfg.dig("patrol", "commands", "test")
      refute cfg.dig("patrol", "commands").key?("public_contract"),
             "architecture-patrol validation must not alter ordinary patrol"
      assert_equal 4, cfg.dig("patrol", "review", "max_owned_files")
      assert_equal 4, cfg.dig("patrol", "review", "max_context_files")
      assert_equal %w[codex-native-review],
                   cfg.dig("patrol", "review", "reviewers").map { |entry| entry.fetch("name") }
      native = cfg.dig("patrol", "review", "reviewers").first
      assert_equal "codex_review", native["kind"]
      assert_equal "codex", native["agent"]
      assert_equal "reviewer_codex_native_review.md.erb", native["prompt_template"]
      refute native.key?("skill"), "the codex-native patrol reviewer takes no CE skill"
    end
  end

  def test_load_keeps_refactor_patrol_inert_when_no_config
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)

      assert_equal false, cfg.dig("refactor_patrol", "enabled")
      assert_equal false, cfg.dig("refactor_patrol", "auto_fix", "enabled")
      refute cfg.dig("refactor_patrol", "auto_fix").key?("agent")
      assert_equal false, cfg.dig("refactor_patrol", "issue_filing", "enabled")
      refute cfg.dig("refactor_patrol", "issue_filing").key?("min_leverage_score")
      refute cfg.fetch("refactor_patrol").key?("agent")
      refute cfg.fetch("refactor_patrol").key?("min_leverage_score")
      assert_equal "medium", cfg.dig("refactor_patrol", "min_confidence")
      assert_equal 1, cfg.dig("refactor_patrol", "max_theses_per_feature")
      assert_equal 10, cfg.dig("refactor_patrol", "max_theses_per_run")
      assert_equal 3600, cfg.dig("refactor_patrol", "max_review_seconds_per_run")
      assert_includes cfg.dig("refactor_patrol", "exclude"), "node_modules"
      assert_nil cfg.dig("refactor_patrol", "commands", "test")
      assert_nil cfg.dig("refactor_patrol", "commands", "docs")
      assert cfg.dig("refactor_patrol", "commands").key?("public_contract")
      assert_nil cfg.dig("refactor_patrol", "commands", "public_contract")
      refute cfg.dig("refactor_patrol", "caps").key?("max_files")
      refute cfg.dig("refactor_patrol", "caps").key?("max_diff_lines")
      assert_equal false, cfg.dig("refactor_patrol", "caps", "single_feature_only")
      assert_equal true, cfg.dig("refactor_patrol", "caps", "allow_cross_feature")
      refute cfg.fetch("refactor_patrol").key?("leverage")
      assert_equal 6, cfg.dig("refactor_patrol", "review", "max_owned_files")
      assert_equal 6, cfg.dig("refactor_patrol", "review", "max_context_files")
    end
  end

  def test_load_does_not_grant_auto_fix_to_legacy_discovery_only_config
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          enabled: true
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal true, cfg.dig("refactor_patrol", "enabled")
      assert_equal false, cfg.dig("refactor_patrol", "auto_fix", "enabled")
      assert_equal false, cfg.dig("refactor_patrol", "issue_filing", "enabled")
    end
  end

  def test_load_merges_refactor_patrol_overrides
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          mode: off
          max_agent_spawns_per_day: 11
        refactor_patrol:
          enabled: true
          auto_fix:
            enabled: true
            agent: codex
          issue_filing:
            enabled: true
          agent: codex
          min_confidence: high
          max_theses_per_run: 4
          max_review_seconds_per_run: 600
          commands:
            test: bundle exec rake test
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal false, cfg.dig("patrol", "enabled")
      assert_equal 11, cfg.dig("patrol", "max_agent_spawns_per_day")
      assert_equal 4, cfg.dig("patrol", "scheduled_discovery_launches_per_engine_per_day")
      assert_equal true, cfg.dig("refactor_patrol", "enabled")
      assert_equal true, cfg.dig("refactor_patrol", "auto_fix", "enabled")
      assert_equal "codex", cfg.dig("refactor_patrol", "auto_fix", "agent")
      assert_equal true, cfg.dig("refactor_patrol", "issue_filing", "enabled")
      assert_equal "codex", cfg.dig("refactor_patrol", "agent")
      assert_equal "high", cfg.dig("refactor_patrol", "min_confidence")
      assert_equal 4, cfg.dig("refactor_patrol", "max_theses_per_run")
      assert_equal 600, cfg.dig("refactor_patrol", "max_review_seconds_per_run")
      assert_equal "bundle exec rake test", cfg.dig("refactor_patrol", "commands", "test")
      refute cfg.dig("refactor_patrol", "caps").key?("max_files")
      refute cfg.dig("refactor_patrol", "caps").key?("max_diff_lines")
      refute cfg.fetch("refactor_patrol").key?("leverage")
    end
  end

  def test_load_rejects_invalid_refactor_patrol_caps_and_confidence
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          min_confidence: bogus
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.min_confidence"
      assert_includes err.message, "low"
      assert_includes err.message, "medium"
      assert_includes err.message, "high"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          model: gpt-5.6-sol
          effort: HIGH
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol identity"
      assert_includes err.message, "effort"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          caps:
            allow_cross_feature: sometimes
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.caps.allow_cross_feature"
      assert_includes err.message, "must be a boolean"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          commands: nope
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.commands"
      assert_includes err.message, "must be a Hash"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          commands:
            test: " "
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.commands.test"
      assert_includes err.message, "non-empty String"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          commands:
            docs: " "
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.commands.docs"
      assert_includes err.message, "non-empty String"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          commands:
            public_contract: " "
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.commands.public_contract"
      assert_includes err.message, "non-empty String"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          caps: nope
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.caps"
      assert_includes err.message, "must be a Hash"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          review: nope
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.review"
      assert_includes err.message, "must be a Hash"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          review:
            max_context_files: -1
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.review.max_context_files"
      assert_includes err.message, "must be an integer"
      assert_includes err.message, ">= 0"
    end

    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        refactor_patrol:
          enabled: maybe
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_includes err.message, "refactor_patrol.enabled"
      assert_includes err.message, "must be a boolean"
    end

    %w[auto_fix issue_filing].each do |gate|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
          refactor_patrol:
            #{gate}: nope
        YAML

        err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_includes err.message, "refactor_patrol.#{gate}"
        assert_includes err.message, "must be a Hash"
      end

      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
          refactor_patrol:
            #{gate}:
              enabled: maybe
        YAML

        err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_includes err.message, "refactor_patrol.#{gate}.enabled"
        assert_includes err.message, "must be a boolean"
      end
    end
  end

  # An unset `mode` must NOT inject medium's knobs (opt-in). A patrol
  # section that only overrides `agent` (no `mode:`) stays disabled.
  def test_load_leaves_patrol_disabled_when_mode_unset
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          agent: codex
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "medium", cfg.dig("patrol", "mode")
      assert_equal false, cfg.dig("patrol", "enabled"),
                   "unset mode must not inject medium's enabled: true knob"
      assert_equal "continuous", cfg.dig("patrol", "trigger")
      assert_equal 600, cfg.dig("patrol", "poll_interval_sec")
      assert_equal "codex", cfg.dig("patrol", "agent")
      assert_equal 3, cfg.dig("patrol", "max_findings_per_feature")
      assert_equal 12, cfg.dig("patrol", "max_features_per_cycle")
      assert_equal 70, cfg.dig("patrol", "min_alpha_to_fix")
      assert_equal 1, cfg.dig("patrol", "max_fixes_per_feature_per_cycle")
      assert_equal 6, cfg.dig("patrol", "max_fix_attempts_per_cycle")
      assert_equal 3, cfg.dig("patrol", "max_prs_per_cycle")
      assert_equal "medium", cfg.dig("patrol", "min_confidence_to_fix")
    end
  end

  # Explicit `mode: medium` (what `hive init` writes) DOES enable patrol
  # and derive the timer/14400 frequency knobs — unchanged behavior.
  def test_load_enables_patrol_on_explicit_medium_mode
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          mode: medium
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "medium", cfg.dig("patrol", "mode")
      assert_equal true, cfg.dig("patrol", "enabled"),
                   "explicit mode: medium must enable patrol"
      assert_equal "timer", cfg.dig("patrol", "trigger")
      assert_equal 14_400, cfg.dig("patrol", "poll_interval_sec")
    end
  end

  # Explicit `mode: off` disables patrol.
  def test_load_disables_patrol_on_explicit_off_mode
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          mode: off
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "off", cfg.dig("patrol", "mode")
      assert_equal false, cfg.dig("patrol", "enabled"),
                   "explicit mode: off must disable patrol"
    end
  end

  # A quoted `mode: "off"` arrives as the literal string "off" (not the
  # YAML boolean false the bareword form produces), so it exercises the
  # PATROL_MODES path directly rather than the `mode == false` coercion.
  def test_load_disables_patrol_on_quoted_off_mode
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          mode: "off"
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "off", cfg.dig("patrol", "mode")
      assert_equal false, cfg.dig("patrol", "enabled"),
                   "quoted mode: \"off\" must disable patrol"
    end
  end

  # A config with no `mode` but an explicit `enabled: true` stays enabled:
  # the explicit knob is preserved through merge_defaults even though no
  # mode knobs are injected.
  def test_load_keeps_explicit_enabled_true_without_mode
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          enabled: true
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "medium", cfg.dig("patrol", "mode")
      assert_equal true, cfg.dig("patrol", "enabled"),
                   "explicit enabled: true must survive even without a mode"
    end
  end

  # An explicit `mode: "medium"` round-trips to enabled medium patrol with the
  # timer/14400 cadence. (`hive init` defaults the prompt to `low`, but a user
  # can pick `medium`; this locks medium's derivation either way.)
  def test_load_enables_patrol_on_explicit_medium_round_trip
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          mode: "medium"
          min_confidence_to_fix: medium
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "medium", cfg.dig("patrol", "mode")
      assert_equal true, cfg.dig("patrol", "enabled")
      assert_equal "timer", cfg.dig("patrol", "trigger")
      assert_equal 14_400, cfg.dig("patrol", "poll_interval_sec")
    end
  end

  def test_load_resolves_patrol_frequency_modes
    cases = {
      "ultrapatrol" => [ "timer", 1800, true, 16 ],
      "high" => [ "timer", 7200, true, 8 ],
      "medium" => [ "timer", 14_400, true, 4 ],
      "low" => [ "new_commits", 600, true, 2 ],
      "off" => [ "continuous", 600, false, 4 ]
    }

    cases.each do |mode, (trigger, poll_interval_sec, enabled, max_spawns)|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
          patrol:
            mode: #{mode}
        YAML

        cfg = Hive::Config.load(dir)

        assert_equal mode, cfg.dig("patrol", "mode")
        assert_equal trigger, cfg.dig("patrol", "trigger")
        assert_equal poll_interval_sec, cfg.dig("patrol", "poll_interval_sec")
        assert_equal enabled, cfg.dig("patrol", "enabled")
        assert_equal 3, cfg.dig("patrol", "max_findings_per_feature"),
                     "#{mode} must not change the findings cap"
        assert_equal 12, cfg.dig("patrol", "max_features_per_cycle"),
                     "#{mode} must not change the feature review cap"
        assert_equal 70, cfg.dig("patrol", "min_alpha_to_fix"),
                     "#{mode} must not change the alpha gate"
        assert_equal 3, cfg.dig("patrol", "max_prs_per_cycle"),
                     "#{mode} must not change the PR cap"
        assert_equal 6, cfg.dig("patrol", "max_fix_attempts_per_cycle"),
                     "#{mode} must not change the fix-attempt cap"
        assert_equal max_spawns,
                     cfg.dig("patrol", "scheduled_discovery_launches_per_engine_per_day")
        refute cfg.fetch("patrol").key?("max_tokens_per_agent")
        assert_equal "medium", cfg.dig("patrol", "min_confidence_to_fix"),
                     "#{mode} must not change the confidence gate"
      end
    end
  end

  def test_load_keeps_frequency_override_but_legacy_shared_allowance_is_inert
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          mode: medium
          poll_interval_sec: 600
          max_agent_spawns_per_day: 13
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "medium", cfg.dig("patrol", "mode")
      assert_equal true, cfg.dig("patrol", "enabled")
      assert_equal "timer", cfg.dig("patrol", "trigger")
      assert_equal 600, cfg.dig("patrol", "poll_interval_sec")
      assert_equal 13, cfg.dig("patrol", "max_agent_spawns_per_day")
      assert_equal 4, cfg.dig("patrol", "scheduled_discovery_launches_per_engine_per_day")
    end
  end

  def test_load_treats_null_patrol_knob_as_unset_for_selected_mode
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          mode: high
          scheduled_discovery_launches_per_engine_per_day:
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "high", cfg.dig("patrol", "mode")
      assert_equal 8, cfg.dig("patrol", "scheduled_discovery_launches_per_engine_per_day")
    end
  end

  def test_load_preserves_legacy_explicit_patrol_granular_knobs_without_mode
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          enabled: false
          trigger: continuous
          poll_interval_sec: 600
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "medium", cfg.dig("patrol", "mode")
      assert_equal false, cfg.dig("patrol", "enabled")
      assert_equal "continuous", cfg.dig("patrol", "trigger")
      assert_equal 600, cfg.dig("patrol", "poll_interval_sec")
    end
  end

  def test_load_deep_merges_patrol_overrides
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          mode: medium
          enabled: true
          trigger: continuous
          commands:
            test: bundle exec rake test
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal true, cfg.dig("patrol", "enabled")
      assert_equal "continuous", cfg.dig("patrol", "trigger")
      assert_equal 14_400, cfg.dig("patrol", "poll_interval_sec"),
                   "mode-derived patrol frequency must fill missing sibling keys"
      assert_equal "bundle exec rake test", cfg.dig("patrol", "commands", "test")
      assert_nil cfg.dig("patrol", "commands", "lint")
    end
  end

  def test_load_rejects_invalid_patrol_config
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          enabled: true
          trigger: cron
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/patrol\.trigger/, err.message)
      assert_match(/new_commits/, err.message)
      assert_match(/timer/, err.message)
      assert_match(/continuous/, err.message)
    end
  end

  def test_load_rejects_invalid_patrol_mode
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        patrol:
          mode: bogus
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/patrol\.mode/, err.message)
      assert_match(/ultrapatrol/, err.message)
      assert_match(/medium/, err.message)
      assert_match(/off/, err.message)
    end
  end

  def test_load_rejects_invalid_patrol_field_shapes
    cases = [
      "mode: bogus",
      "enabled: maybe",
      "draft_prs: sometimes",
      "review_prs: sometimes",
      "min_confidence_to_fix: certain",
      "min_alpha_to_fix: 101",
      "max_features_per_cycle: 0",
      "max_fixes_per_feature_per_cycle: 0",
      "max_fix_attempts_per_cycle: 0",
      "scheduled_discovery_launches_per_engine_per_day: 1",
      "scheduled_discovery_launches_per_engine_per_day: 0",
      "poll_interval_sec: 30",
      "commands: []",
      "commands:\n    test: ''",
      "review:",
      "review: []",
      "review:\n    max_owned_files: 0",
      "review:\n    reviewers:",
      "review:\n    reviewers: nope",
      "review:\n    reviewers:\n      - name: codex-ce-code-review\n        kind: agent"
    ]

    cases.each do |body|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
          patrol:
            #{body}
        YAML

        assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      end
    end
  end

  # Plan U1 explicit test scenarios for the 7-artifacts stage defaults
  # (see .hive-state/stages/.../we-need-to-collect-artifacts/plan.md, U1).
  # Without these assertions a silent drift on the artifact stage defaults
  # goes undetected.
  def test_load_returns_artifacts_stage_defaults
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)
      assert_equal 100, cfg.dig("budget_usd", "artifacts"),
                   "artifacts budget must default to 100 USD per plan U1"
      assert_equal 3600, cfg.dig("timeout_sec", "artifacts"),
                   "artifacts timeout must default to 3600 seconds per plan U1"
      assert_equal "claude", cfg.dig("artifacts", "agent"),
                   "artifacts agent must default to claude per plan U1"
      assert_equal "read-only", cfg.dig("artifacts", "evidence", "inference", "permissions")
      assert_equal 2, cfg.dig("artifacts", "evidence", "max_recaptures")
      assert_equal "codex", cfg.dig("artifacts", "evidence", "producer", "agent")
      assert_nil cfg.dig("artifacts", "evidence", "producer", "permissions")
      assert_equal true, cfg.dig("artifacts", "evidence", "reviewer", "capabilities", "temporal_video")
      assert_nil cfg.dig("artifacts", "capture", "provider")
    end
  end

  def test_load_accepts_independent_outcome_evidence_role_overrides
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        artifacts:
          evidence:
            max_recaptures: 1
            inference:
              agent: codex
              model: gpt-5.6-sol
              effort: high
              permissions: read-only
            producer:
              agent: claude
            reviewer:
              agent: codex
              permissions: read-only
              capabilities:
                proof_kinds: [video, document]
                temporal_video: true
      YAML

      evidence = Hive::Config.load(dir).dig("artifacts", "evidence")
      assert_equal 1, evidence.fetch("max_recaptures")
      assert_equal "codex", evidence.dig("inference", "agent")
      assert_equal "claude", evidence.dig("producer", "agent")
      assert_equal "codex", evidence.dig("reviewer", "agent")
      assert_equal %w[video document], evidence.dig("reviewer", "capabilities", "proof_kinds")
    end
  end

  def test_load_rejects_open_or_invalid_outcome_evidence_role_configuration
    cases = [
      "artifacts:\n  evidence: nope",
      "artifacts:\n  evidence:\n    fourth_role: {}",
      "artifacts:\n  evidence:\n    producer:\n      shell: true",
      "artifacts:\n  evidence:\n    producer:\n      permissions: yolo",
      "artifacts:\n  evidence:\n    inference: nope",
      "artifacts:\n  evidence:\n    producer:\n      model: ''",
      "artifacts:\n  evidence:\n    reviewer:\n      capabilities: nope",
      "artifacts:\n  evidence:\n    max_recaptures: -1",
      "artifacts:\n  evidence:\n    max_recaptures: 3",
      "artifacts:\n  evidence:\n    max_recaptures: two",
      "artifacts:\n  evidence:\n    reviewer:\n      capabilities:\n        proof_kinds: [storyboard]\n        temporal_video: true",
      "artifacts:\n  evidence:\n    reviewer:\n      capabilities:\n        proof_kinds: [video]\n        temporal_video: maybe"
    ]
    cases.each do |yaml|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), yaml)
        assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      end
    end
  end

  def test_load_accepts_a_closed_project_capture_provider_declaration
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        artifacts:
          capture:
            provider:
              name: rails
              command: [bin/hive-capture, --format, hive-v1]
              timeout_sec: 90
      YAML

      provider = Hive::Config.load(dir).dig("artifacts", "capture", "provider")

      assert_equal "rails", provider.fetch("name")
      assert_equal [ "bin/hive-capture", "--format", "hive-v1" ], provider.fetch("command")
      assert_equal 90, provider.fetch("timeout_sec")
    end
  end

  def test_load_rejects_malformed_or_open_ended_capture_provider_declarations
    cases = {
      "capture must be a mapping" => "artifacts:\n  capture: provider",
      "capture keys are closed" => "artifacts:\n  capture:\n    mystery: true",
      "provider must be a mapping" => "artifacts:\n  capture:\n    provider: bin/capture",
      "provider keys are closed" => <<~YAML,
        artifacts:
          capture:
            provider:
              name: rails
              command: [bin/capture]
              shell: true
      YAML
      "name is required" => <<~YAML,
        artifacts:
          capture:
            provider:
              command: [bin/capture]
      YAML
      "command must be argv" => <<~YAML,
        artifacts:
          capture:
            provider:
              name: rails
              command: bin/capture --unsafe
      YAML
      "executable cannot traverse" => <<~YAML,
        artifacts:
          capture:
            provider:
              name: rails
              command: [../bin/capture]
      YAML
      "timeout is bounded" => <<~YAML
        artifacts:
          capture:
            provider:
              name: rails
              command: [bin/capture]
              timeout_sec: 0
      YAML
    }

    cases.each do |label, yaml|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), yaml)

        assert_raises(Hive::ConfigError, label) { Hive::Config.load(dir) }
      end
    end
  end

  def test_load_rejects_capture_provider_argv_over_the_total_budget
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(
        File.join(dir, ".hive-state", "config.yml"),
        {
          "artifacts" => {
            "capture" => {
              "provider" => {
                "name" => "rails",
                "command" => [ "bin/capture", *Array.new(4, "x" * 4096) ]
              }
            }
          }
        }.to_yaml
      )

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_match(/total argv.*16384 bytes/, error.message)
    end
  end

  def test_hive_state_dir_uses_default_and_custom_name
    assert_equal File.join("/repo", ".hive-state"), Hive::Config.hive_state_dir("/repo")
    assert_equal File.join("/repo", ".custom-state"), Hive::Config.hive_state_dir("/repo", ".custom-state")
  end

  def test_load_merges_per_project_overrides
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        default_branch: main
        review:
          max_passes: 6
        budget_usd:
          brainstorm: 20
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal "main", cfg["default_branch"]
      assert_equal 6, cfg.dig("review", "max_passes")
      assert_equal 20, cfg["budget_usd"]["brainstorm"], "explicit override must win"
      assert_equal 100, cfg["budget_usd"]["plan"], "plan budget should fall back to bumped default"
    end
  end

  # Legacy projects that still carry execute_review explicitly must keep it
  # via deep-merge — DEFAULTS no longer ships the key but user-supplied
  # values survive untouched.
  def test_load_preserves_user_supplied_execute_review_when_legacy
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        budget_usd:
          execute_review: 50
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal 50, cfg["budget_usd"]["execute_review"],
                   "legacy explicit execute_review must survive deep-merge"
    end
  end

  # ADR-023: stage-level agent keys for brainstorm / plan / execute.
  # Defaults are "claude" so legacy configs without these keys keep
  # the same runtime behavior as before this plan landed.
  def test_load_returns_default_stage_agents_when_keys_absent
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)
      assert_equal "claude", cfg.dig("brainstorm", "agent"), "brainstorm agent must default to claude"
      assert_equal "claude", cfg.dig("plan", "agent"), "plan agent must default to claude"
      assert_equal "claude", cfg.dig("execute", "agent"), "execute agent must default to claude"
      refute cfg.fetch("claude").key?("mode"), "claude.mode is retired and has no default"
      assert_equal false, Hive::Config.obsolete_claude_mode_key?(cfg),
                   "a config without claude.mode leaves the obsolete-key flag unset"
      assert_equal "bypassPermissions", Hive::Config.claude_permission_mode(cfg),
                   "claude.permission_mode must default to bypassPermissions"
      assert_nil cfg.dig("brainstorm", "runtime")
    end
  end

  # `claude.mode` is retired (Claude is headless-only). Any leftover value,
  # including one the old validator rejected, loads, is ignored, and sets
  # the obsolete-key flag `hive doctor` reads.
  def test_load_tolerates_retired_claude_mode_key_and_flags_it
    [ "tmux", "headless", "bogus", 42 ].each do |mode|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), { "claude" => { "mode" => mode } }.to_yaml)
        cfg = Hive::Config.load(dir)
        assert_equal true, Hive::Config.obsolete_claude_mode_key?(cfg), "mode=#{mode.inspect} must set the flag"
        assert_equal "bypassPermissions", Hive::Config.claude_permission_mode(cfg)
      end
    end
  end

  def test_obsolete_claude_mode_key_is_absent_on_synthesised_cfg
    assert_equal false, Hive::Config.obsolete_claude_mode_key?("claude" => { "mode" => "tmux" })
  end

  def test_load_honors_claude_permission_mode_override
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        claude:
          permission_mode: auto
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal "auto", Hive::Config.claude_permission_mode(cfg)
      assert_equal "auto", cfg.dig("claude", "permission_mode")
    end
  end

  def test_permission_spec_defaults_to_yolo
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)

      assert_equal "yolo", cfg["permissions"]
      assert_equal "yolo", Hive::Config.permission_spec(cfg, "plan")
      assert_equal "yolo", Hive::Config.permission_spec(cfg, "review.triage")
    end
  end

  def test_permission_spec_uses_project_default_when_stage_is_silent
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        permissions: read-only
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "read-only", Hive::Config.permission_spec(cfg, "plan")
      assert_equal "read-only", Hive::Config.permission_spec(cfg, "execute")
      assert_equal "read-only", Hive::Config.permission_spec(cfg, "review.fix")
    end
  end

  def test_stage_permission_spec_fully_replaces_project_default
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        permissions:
          preset: scoped
          tools: [Read]
          dirs:
            - shared
        execute:
          permissions:
            preset: scoped
            tools: [Read, Write]
      YAML

      cfg = Hive::Config.load(dir)

      execute_permissions = Hive::Config.permission_spec(cfg, "execute")
      assert_equal({ "preset" => "scoped", "tools" => [ "Read", "Write" ] }, execute_permissions)
      refute execute_permissions.key?("dirs"), "stage override must not inherit dirs from project default"
      assert_equal [ "shared" ], Hive::Config.permission_spec(cfg, "plan")["dirs"]
    end
  end

  def test_nested_review_permission_spec_is_read_by_dot_stage_name
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        permissions: yolo
        review:
          triage:
            permissions: read-only
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "read-only", Hive::Config.permission_spec(cfg, "review.triage")
      assert_equal "yolo", Hive::Config.permission_spec(cfg, "review.fix")
    end
  end

  def test_review_level_permissions_key_is_rejected_at_load
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          permissions: read-only
      YAML

      # A bare `review.permissions` is never resolved (only review.<role>
      # and per-reviewer entries are), so honoring it silently would be a
      # fail-open downgrade. Load must reject it loudly.
      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.permissions/, error.message)
      assert_match(/not a supported/, error.message)
      assert_match(/review\.\{ci,triage,fix,browser_test\}/, error.message)
    end
  end

  def test_per_role_review_permissions_still_load_when_review_has_no_bare_key
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          ci:
            permissions: read-only
          triage:
            permissions:
              preset: scoped
              tools: [Read, Write, Edit]
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "read-only", Hive::Config.permission_spec(cfg, "review.ci")
      assert_equal({ "preset" => "scoped", "tools" => %w[Read Write Edit] },
                   Hive::Config.permission_spec(cfg, "review.triage"))
    end
  end

  def test_nested_review_provider_routing_is_rejected_at_load
    cases = {
      "review.ci" => "review:\n  ci:\n    routing: { pool: [] }\n",
      "review.triage" => "review:\n  triage:\n    routing: { pool: [] }\n",
      "review.fix" => "review:\n  fix:\n    routing: { pool: [] }\n",
      "review.browser_test" => "review:\n  browser_test:\n    routing: { pool: [] }\n",
      "review.reviewers[0]" => <<~YAML,
        review:
          reviewers:
            - routing: { pool: [] }
      YAML
      "review.adhoc.reviewers[0]" => <<~YAML,
        review:
          adhoc:
            reviewers:
              - routing: { pool: [] }
      YAML
      "patrol.review.reviewers[0]" => <<~YAML
        patrol:
          review:
            reviewers:
              - routing: { pool: [] }
      YAML
    }

    cases.each do |label, yaml|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), yaml)

        error = assert_raises(Hive::ConfigError, label) { Hive::Config.load(dir) }
        assert_includes error.message, "#{label}.routing"
        assert_includes error.message, label.start_with?("patrol.") ? "patrol.routing" : "review.routing"
      end
    end
  end

  def test_permission_config_errors_fail_closed_at_load
    cases = [
      [ "permissions: reckless\n", /unknown preset "reckless"/ ],
      [ "plan:\n  permissions:\n    tools: [Read]\n", /map must include preset/ ],
      [ "execute:\n  permissions:\n    preset: scoped\n    tools: [Read, Bash]\n    bash: true\n", /express Bash via tools/ ],
      [ "review:\n  triage:\n    permissions:\n      preset: scoped\n", /scoped requires tools: or bash:/ ],
      # Mirror the resolver table's malformed shapes at the operator-facing
      # load path: an unknown key for the preset, and a non-string/non-map
      # scalar spec.
      [ "plan:\n  permissions:\n    preset: read-only\n    dirs: [tmp]\n", /unknown key/ ],
      [ "permissions: 42\n", /must be a preset string or a map/ ]
    ]

    cases.each do |yaml, pattern|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), yaml)

        error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_match(/permissions/, error.message)
        assert_match(pattern, error.message)
      end
    end
  end

  # Fail-closed: a present-but-blank `permissions:` (YAML key with no value →
  # nil) must hard-error at load, NOT silently resolve to yolo. permission_at
  # returns the literal nil (not the MISSING_PERMISSION sentinel), so the
  # value is the operator's explicit-but-empty scope, which we reject.
  def test_blank_stage_permissions_fails_closed_at_load
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        execute:
          permissions:
      YAML

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/present but blank/, error.message)
      assert_match(/yolo/, error.message)
    end
  end

  def test_blank_project_level_permissions_fails_closed_at_load
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        permissions:
      YAML

      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/present but blank/, error.message)
      assert_match(/yolo/, error.message)
    end
  end

  # Guard against over-correcting: a fully-ABSENT permissions key must still
  # default to yolo with NO error. Only a present-but-blank key fails closed.
  def test_absent_permissions_still_defaults_to_yolo_without_error
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        default_branch: main
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal "yolo", cfg["permissions"]
      assert_equal "yolo", Hive::Config.permission_spec(cfg, "plan")
      assert_equal "yolo", Hive::Config.permission_spec(cfg, "execute")
      assert_equal "yolo", Hive::Config.permission_spec(cfg, "review.triage")
    end
  end

  def test_load_raises_when_claude_permission_mode_is_unknown
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        claude:
          permission_mode: reckless
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/claude\.permission_mode/, err.message)
      assert_match(/bypassPermissions/, err.message)
      assert_match(/auto/, err.message)
    end
  end

  def test_load_raises_when_claude_permission_mode_is_not_a_string
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        claude:
          permission_mode: 42
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/claude\.permission_mode/, err.message)
      assert_match(/Integer/, err.message)
    end
  end

  def test_load_honors_per_project_stage_agent_overrides
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        brainstorm:
          agent: codex
        plan:
          agent: pi
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal "codex", cfg.dig("brainstorm", "agent")
      assert_equal "pi",    cfg.dig("plan", "agent")
      assert_nil cfg.dig("brainstorm", "runtime")
      assert_equal "claude", cfg.dig("execute", "agent"),
                   "execute agent must fall back to default when not overridden"
    end
  end

  def test_load_raises_when_brainstorm_runtime_is_unknown
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        brainstorm:
          runtime: warm_pool
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/brainstorm\.runtime/, err.message)
      assert_match(/brainstorm\.agent/, err.message)
      refute_match(/claude\.mode/, err.message)
    end
  end

  def test_load_rejects_obsolete_reviewers_and_brainstorm_runtime
    [ { "reviewers" => [] }, { "brainstorm" => { "runtime" => "headless" } } ].each do |data|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), data.to_yaml)
        assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      end
    end
  end

  def test_stage_skill_uses_agent_specific_plan_defaults
    assert_equal "/plan",
      Hive::Config.stage_skill({ "plan" => { "agent" => "claude" } }, "plan")
    assert_equal "/llm-wiki:wiki-plan",
      Hive::Config.stage_skill({ "plan" => { "agent" => "codex" } }, "plan")
    assert_equal "/llm-wiki:wiki-plan",
      Hive::Config.stage_skill({ "plan" => { "agent" => "pi" } }, "plan")
  end

  def test_stage_skill_maps_legacy_plan_alias_for_non_claude_agents
    cfg = { "plan" => { "agent" => "codex", "skill" => "/plan" } }

    assert_equal "/llm-wiki:wiki-plan", Hive::Config.stage_skill(cfg, "plan")
  end

  def test_stage_skill_keeps_non_legacy_plan_override
    cfg = { "plan" => { "agent" => "codex", "skill" => "/compound-engineering:ce-plan" } }

    assert_equal "/compound-engineering:ce-plan", Hive::Config.stage_skill(cfg, "plan")
  end

  def test_load_rejects_non_hash_stage_skill_by_agent
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        plan:
          skill_by_agent: wiki-plan
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/plan\.skill_by_agent.*must be a Hash/, err.message)
    end
  end

  def test_load_rejects_non_string_stage_skill_by_agent_value
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        plan:
          skill_by_agent:
            codex: 42
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/plan\.skill_by_agent\.codex.*must be a String/, err.message)
    end
  end

  def test_load_raises_when_stage_agent_is_unknown_profile
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        execute:
          agent: nonexistent_profile
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/execute\.agent "nonexistent_profile"/, err.message)
      assert_match(/registered:/, err.message, "error must list registered profiles")
    end
  end

  # ADR-023 shape-validation gap (ce-code-review F1): non-Hash overrides on
  # the new top-level keys would otherwise survive deep_merge (because
  # deep_merge returns the override unchanged when it is not a Hash) and
  # crash later as TypeError/NoMethodError in stage code. validate! now
  # rejects them at load time with a typed ConfigError.
  def test_load_raises_when_stage_block_is_a_scalar_instead_of_hash
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        brainstorm: claude
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/brainstorm.*must be a Hash/, err.message)
      assert_match(/got "claude"/, err.message)
    end
  end

  def test_load_raises_when_budget_usd_is_nil
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        budget_usd: ~
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/budget_usd.*must be a Hash/, err.message)
    end
  end

  def test_load_raises_when_timeout_sec_is_a_scalar
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        timeout_sec: 600
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/timeout_sec.*must be a Hash/, err.message)
    end
  end

  # AgentProfiles.registered?(name) calls name.to_sym; non-String values
  # (Integer, Hash, Array, Boolean) crash with NoMethodError. validate_agent_name!
  # type-checks first so a typo like `execute.agent: 42` surfaces as
  # ConfigError, not NoMethodError. Closes ce-code-review F2 (P2).
  def test_load_raises_when_stage_agent_is_an_integer
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        execute:
          agent: 42
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/execute\.agent.*must be a String/, err.message)
      assert_match(/got 42 \(Integer\)/, err.message)
    end
  end

  def test_load_raises_when_stage_agent_is_a_hash
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        plan:
          agent:
            name: claude
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/plan\.agent.*must be a String/, err.message)
    end
  end

  # Symbol agents (e.g. from a Ruby-injected config) should still pass —
  # AgentProfiles.registered? handles both symbols and strings.
  def test_load_accepts_symbol_stage_agent
    with_tmp_dir do |dir|
      cfg = Hive::Config.send(:merge_defaults, { "execute" => { "agent" => :claude } })
      cfg["project_root"] = dir
      Hive::Config.send(:validate!, cfg, "synthetic")
      assert_equal :claude, cfg.dig("execute", "agent")
    end
  end

  # Table-driven coverage so every key in HASH_SHAPED_KEYS — not just the
  # 3 we sampled in the original tests — is defended against scalar
  # overrides. A future refactor that subsetted the constant (e.g.
  # conditionalised the check per-key) would otherwise pass tests while
  # silently letting `agents: claude` or `review: foo` bypass validation.
  def test_load_rejects_scalar_override_on_every_hash_shaped_key
    Hive::Config::HASH_SHAPED_KEYS.each do |key|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), "#{key}: scalar-value\n")
        err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_match(/#{key}.*must be a Hash/, err.message,
                     "HASH_SHAPED_KEYS member #{key.inspect} must reject scalar overrides")
      end
    end
  end

  # Table-driven coverage for the type-check in validate_agent_name!.
  # Every path in ROLE_AGENT_PATHS — including all four review.* paths —
  # must reject non-String/non-Symbol values with ConfigError, not crash
  # with NoMethodError on `name.to_sym`.
  def test_load_rejects_non_string_agent_value_on_every_role_agent_path
    Hive::Config::ROLE_AGENT_PATHS.each do |path|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        # Build a nested YAML hash matching the path with the leaf as
        # an Integer (the canonical NoMethodError trigger for to_sym).
        yaml = path.reverse.reduce(42) { |acc, key| { key => acc } }.to_yaml
        File.write(File.join(dir, ".hive-state", "config.yml"), yaml)
        err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        label = path.join(".")
        assert_match(/#{Regexp.escape(label)}.*must be a String/, err.message,
                     "#{label} must reject Integer agent values with ConfigError, not crash on to_sym")
      end
    end
  end

  # Boolean is the documented crash class in validate_agent_name!'s
  # comment but isn't exercised anywhere else. Pin it explicitly.
  def test_load_rejects_boolean_agent_value
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          ci:
            agent: true
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.ci\.agent.*must be a String/, err.message)
    end
  end

  def test_register_and_lookup_project
    with_tmp_global_config do |home|
      Hive::Config.register_project(name: "foo", path: "/tmp/foo")
      Hive::Config.register_project(name: "bar", path: "/tmp/bar")
      projects = Hive::Config.registered_projects
      assert_equal 2, projects.size, "two projects should be registered"
      assert_equal "/tmp/foo", projects.first["path"]
      assert Hive::Config.find_project("bar"), "find_project should locate registered project by name"
      refute Hive::Config.find_project("missing"), "find_project should return nil for unknown project"
      assert File.exist?(File.join(home, "config.yml"))
    end
  end

  def test_registered_projects_normalizes_relative_and_empty_state_paths
    with_tmp_global_config do |home|
      relative_root = File.join(home, "relative-project")
      default_root = File.join(home, "default-project")
      FileUtils.mkdir_p([ relative_root, default_root ])
      File.write(
        Hive::Config.global_config_path,
        {
          "registered_projects" => [
            { "name" => "relative", "path" => relative_root, "hive_state_path" => "state" },
            { "name" => "default", "path" => default_root, "hive_state_path" => "" }
          ]
        }.to_yaml
      )

      projects = Hive::Config.registered_projects.to_h { |project| [ project.fetch("name"), project ] }

      assert_equal File.join(relative_root, "state"), projects.fetch("relative").fetch("hive_state_path")
      assert_equal File.join(default_root, ".hive-state"), projects.fetch("default").fetch("hive_state_path")
    end
  end

  def test_registration_state_identity_fails_closed_and_skips_malformed_legacy_rows
    with_tmp_dir do |root|
      candidate = {
        "name" => "candidate",
        "path" => root,
        "hive_state_path" => root,
        "project_id" => "11111111-1111-4111-a111-111111111111"
      }
      malformed = {
        "name" => "malformed",
        "path" => "\0",
        "project_id" => "22222222-2222-4222-a222-222222222222"
      }
      registrations = [ malformed ]

      assert_same registrations, Hive::Config.send(
        :assert_registration_state_root_available!,
        candidate,
        registrations,
        replacing: nil
      )

      socket_path = File.join(root, "state.sock")
      socket = UNIXServer.new(socket_path)
      unsafe = assert_raises(Hive::ConfigError) do
        Hive::Config.send(
          :canonical_registration_state_path, socket_path
        )
      end
      assert_match(/unsafe Hive state path/, unsafe.message)
    ensure
      socket&.close
      FileUtils.rm_f(socket_path) if socket_path
    end

    missing = with_replaced_singleton_method(
      File,
      :realpath,
      ->(_path) { raise Errno::ENOENT }
    ) do
      assert_raises(Hive::ConfigError) do
        Hive::Config.send(
          :canonical_registration_state_path, "/never-resolves"
        )
      end
    end
    assert_match(/cannot establish the Hive state path identity/,
                 missing.message)

    unavailable = with_replaced_singleton_method(
      File,
      :realpath,
      ->(_path) { raise Errno::EACCES }
    ) do
      assert_raises(Hive::ConfigError) do
        Hive::Config.send(
          :canonical_registration_state_path, "/unavailable"
        )
      end
    end
    assert_match(/Errno::EACCES/, unavailable.message)
  end

  def test_project_for_path_resolves_registered_repo_from_cwd
    with_tmp_global_config do
      with_tmp_dir do |repo|
        FileUtils.mkdir_p(File.join(repo, ".hive-state"))
        Hive::Config.register_project(name: "repo", path: repo)

        project = Hive::Config.project_for_path(repo)

        assert_equal "repo", project["name"]
        assert_equal File.expand_path(repo), project["path"]
      end
    end
  end

  def test_project_for_path_resolves_nested_subdirectory
    with_tmp_global_config do
      with_tmp_dir do |repo|
        nested = File.join(repo, "lib", "hive")
        FileUtils.mkdir_p([ File.join(repo, ".hive-state"), nested ])
        Hive::Config.register_project(name: "repo", path: repo)

        project = Hive::Config.project_for_path(nested)

        assert_equal "repo", project["name"]
      end
    end
  end

  def test_project_for_path_uses_most_specific_registered_prefix
    with_tmp_global_config do
      with_tmp_dir do |parent|
        child = File.join(parent, "child")
        FileUtils.mkdir_p([ File.join(parent, ".hive-state"), File.join(child, ".hive-state") ])
        Hive::Config.register_project(name: "parent", path: parent)
        Hive::Config.register_project(name: "child", path: child)

        project = Hive::Config.project_for_path(File.join(child, "subdir"))

        assert_equal "child", project["name"]
      end
    end
  end

  def test_registered_project_resolves_by_project_name_override
    with_tmp_global_config do
      with_tmp_dir do |repo|
        FileUtils.mkdir_p(File.join(repo, ".hive-state"))
        Hive::Config.register_project(name: "repo", path: repo)

        project = Hive::Config.registered_project!(name: "repo", cwd: "/tmp/not-inside")

        assert_equal "repo", project["name"]
      end
    end
  end

  def test_registered_project_rejects_unknown_project_name
    with_tmp_global_config do
      err = assert_raises(Hive::ConfigError) do
        Hive::Config.registered_project!(name: "missing", cwd: "/tmp/not-inside")
      end

      assert_includes err.message, "not a hive-invited repo"
      assert_includes err.message, "hive init"
    end
  end

  def test_registered_project_rejects_cwd_outside_registered_repos
    with_tmp_global_config do
      with_tmp_dir do |outside|
        err = assert_raises(Hive::ConfigError) do
          Hive::Config.registered_project!(cwd: outside)
        end

        assert_includes err.message, "not a hive-invited repo"
        assert_includes err.message, "--project NAME"
      end
    end
  end

  def test_registered_project_rejects_missing_hive_state_directory
    with_tmp_global_config do
      with_tmp_dir do |repo|
        Hive::Config.register_project(name: "repo", path: repo)

        err = assert_raises(Hive::ConfigError) do
          Hive::Config.registered_project!(cwd: repo)
        end

        # Distinct from the not-invited message: the project is registered but
        # its hive state directory is gone.
        assert_includes err.message, "registered but its hive state directory"
        assert_includes err.message, "is missing"
        assert_includes err.message, "hive init"
        refute_includes err.message, "not a hive-invited repo"
      end
    end
  end

  def test_register_project_replaces_existing_by_name
    with_tmp_global_config do
      Hive::Config.register_project(name: "foo", path: "/tmp/old")
      Hive::Config.register_project(name: "foo", path: "/tmp/new")
      projects = Hive::Config.registered_projects
      assert_equal 1, projects.size
      assert_equal "/tmp/new", projects.first["path"]
    end
  end

  def test_register_project_rejects_distinct_identities_sharing_state_root
    with_tmp_global_config do |home|
      project = File.join(home, "project")
      project_alias = File.join(home, "project-alias")
      FileUtils.mkdir_p(project)
      File.symlink(project, project_alias)
      Hive::Config.register_project(name: "primary", path: project)

      error = assert_raises(
        Hive::Config::ProjectRegistrationCollision
      ) do
        Hive::Config.register_project(
          name: "alias", path: project_alias
        )
      end

      assert_match(/would share Hive state/, error.message)
      assert_equal project, error.existing_path
      assert_equal [ "primary" ],
                   Hive::Config.registered_projects.map { |row| row["name"] }
    end
  end

  def test_register_project_preserves_malformed_registry_container_for_prune
    with_tmp_global_config do |home|
      File.write(
        File.join(home, "config.yml"),
        {
          "registered_projects" => { "bad" => "shape" },
          "daemon" => { "autostart" => false }
        }.to_yaml
      )

      Hive::Config.register_project(name: "good", path: "/tmp/good")

      data = YAML.safe_load(File.read(File.join(home, "config.yml")))
      rows = data.fetch("registered_projects")
      assert rows.any? { |row| !row.is_a?(Hash) },
             "malformed registry content must stay visible to prune"
      assert_includes rows.select { |row| row.is_a?(Hash) }.map { |row| row["name"] }, "good"
      assert_equal false, data.dig("daemon", "autostart"),
                   "register_project must preserve sibling global config blocks"
    end
  end

  def test_concurrent_register_project_preserves_all_entries
    with_tmp_global_config do |home|
      count = 8
      roots = count.times.map do |i|
        File.join(home, "project-#{i}").tap { |dir| FileUtils.mkdir_p(dir) }
      end

      run_concurrent_global_config_writers(count) do |i|
        Hive::Config.register_project(name: "p#{i}", path: roots.fetch(i))
      end

      names = Hive::Config.registered_projects.map { |project| project["name"] }.sort
      assert_equal count.times.map { |i| "p#{i}" }, names
    end
  end

  def test_concurrent_register_and_unregister_preserves_both_mutations
    with_tmp_global_config do |home|
      count = 6
      new_roots = count.times.map do |i|
        File.join(home, "new-project-#{i}").tap { |dir| FileUtils.mkdir_p(dir) }
      end
      Hive::Config.register_project(name: "keep", path: File.join(home, "keep").tap { |dir| FileUtils.mkdir_p(dir) })
      count.times do |i|
        Hive::Config.register_project(name: "drop#{i}", path: "/tmp/hive-drop-#{Process.pid}-#{i}")
      end

      run_concurrent_global_config_writers(count * 2) do |i|
        if i < count
          Hive::Config.register_project(name: "new#{i}", path: new_roots.fetch(i))
        else
          Hive::Config.unregister_project(name: "drop#{i - count}")
        end
      end

      data = YAML.safe_load(File.read(File.join(home, "config.yml")))
      names = Array(data["registered_projects"]).map { |entry| entry["name"] }.sort
      assert_equal [ "keep", *count.times.map { |i| "new#{i}" } ], names
    end
  end

  def test_concurrent_register_and_prune_preserves_added_entries_and_removed_stale_rows
    with_tmp_global_config do |home|
      count = 6
      live = File.join(home, "live").tap { |dir| FileUtils.mkdir_p(dir) }
      new_roots = count.times.map do |i|
        File.join(home, "prune-new-#{i}").tap { |dir| FileUtils.mkdir_p(dir) }
      end
      Hive::Config.register_project(name: "live", path: live)
      count.times do |i|
        Hive::Config.register_project(name: "dead#{i}", path: "/tmp/hive-dead-#{Process.pid}-#{i}")
      end

      run_concurrent_global_config_writers(count * 2) do |i|
        if i < count
          Hive::Config.register_project(name: "new#{i}", path: new_roots.fetch(i))
        else
          Hive::Config.prune_missing_projects!
        end
      end

      data = YAML.safe_load(File.read(File.join(home, "config.yml")))
      names = Array(data["registered_projects"]).map { |entry| entry["name"] }.sort
      assert_equal [ "live", *count.times.map { |i| "new#{i}" } ], names
    end
  end

  def test_load_raises_on_non_hash_yaml
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), "- a\n- b\n")
      assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
    end
  end

  # --- Deep-merge semantics (closes doc-review F3) -----------------------

  def test_deep_merge_keeps_siblings_at_three_levels_nested
    # Pre-U2 bug: a partial override at review.ci.command would wipe every
    # other key under review.ci. The recursive deep-merge keeps siblings.
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          ci:
            command: bin/ci
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal "bin/ci", cfg.dig("review", "ci", "command")
      assert_equal 3,        cfg.dig("review", "ci", "max_attempts"), "max_attempts must fall back to default"
      assert_nil cfg.dig("review", "ci", "agent"),
                 "implementation-owning CI agent stays absent for execute inheritance"
      assert_equal "ci_fix_prompt.md.erb", cfg.dig("review", "ci", "prompt_template")
      # Other sibling blocks at review.* must also stay intact.
      assert_equal "courageous", cfg.dig("review", "triage", "bias")
      assert_equal 2,            cfg.dig("review", "max_passes")
    end
  end

  def test_deep_merge_partial_triage_override_keeps_other_triage_defaults
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          triage:
            bias: safetyist
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal "safetyist", cfg.dig("review", "triage", "bias")
      assert_equal "claude",    cfg.dig("review", "triage", "agent"),   "agent default must persist"
      assert_equal true,        cfg.dig("review", "triage", "enabled"), "enabled default must persist"
    end
  end

  def test_deep_merge_partial_agents_override_keeps_other_profiles
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        agents:
          codex:
            min_version: "0.5.0"
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal "0.5.0", cfg.dig("agents", "codex", "min_version")
      assert_equal "codex", cfg.dig("agents", "codex", "bin"),          "codex.bin default must persist"
      assert_equal "claude", cfg.dig("agents", "claude", "bin"),        "claude profile must stay intact"
      assert_equal "pi", cfg.dig("agents", "pi", "bin"),                "pi profile must stay intact"
    end
  end

  def test_review_reviewers_replaces_wholesale_not_per_element
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: only-one
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: only-one
              prompt_template: reviewer_claude_ce_code_review.md.erb
      YAML
      cfg = Hive::Config.load(dir)
      reviewers = cfg.dig("review", "reviewers")
      assert_equal 1, reviewers.size
      assert_equal "only-one", reviewers.first["name"]
    end
  end

  def test_review_adhoc_reviewers_accepts_reviewer_entries
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          adhoc:
            fix: true
            reviewers:
              - name: adhoc-one
                kind: agent
                agent: claude
                skill: ce-code-review
                output_basename: adhoc-one
                prompt_template: reviewer_claude_ce_code_review.md.erb
                permissions: yolo
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal true, cfg.dig("review", "adhoc", "fix")
      assert_equal [ "adhoc-one" ], cfg.dig("review", "adhoc", "reviewers").map { |entry| entry.fetch("name") }
    end
  end

  # --- review.limit_fallback ---------------------------------------------

  def load_limit_fallback_yaml(yaml)
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), yaml)
      return Hive::Config.load(dir)
    end
  end

  def test_review_limit_fallback_defaults_to_disabled
    cfg = load_limit_fallback_yaml("{}\n")

    assert_equal({ "enabled" => false, "min_wait_sec" => 3600, "agents" => {} },
                 cfg.dig("review", "limit_fallback"))
  end

  def test_review_limit_fallback_accepts_a_provider_map
    cfg = load_limit_fallback_yaml(<<~YAML)
      review:
        limit_fallback:
          enabled: true
          min_wait_sec: 0
          agents:
            codex: claude
    YAML

    assert_equal({ "enabled" => true, "min_wait_sec" => 0, "agents" => { "codex" => "claude" } },
                 cfg.dig("review", "limit_fallback"))
  end

  def test_review_limit_fallback_rejects_invalid_shapes
    {
      "review:\n  limit_fallback: yes\n" => /review\.limit_fallback .*must be a Hash/,
      "review:\n  limit_fallback:\n    agent: claude\n" => /unknown field\(s\): agent/,
      "review:\n  limit_fallback:\n    enabled: maybe\n" => /limit_fallback\.enabled .*must be a boolean/,
      "review:\n  limit_fallback:\n    min_wait_sec: -1\n" => /limit_fallback\.min_wait_sec .*Integer at least 0/,
      "review:\n  limit_fallback:\n    agents: claude\n" => /limit_fallback\.agents .*must be a Hash/,
      "review:\n  limit_fallback:\n    agents:\n      codex: nonesuch\n" => /limit_fallback\.agents\.codex "nonesuch".*not a registered/,
      "review:\n  limit_fallback:\n    agents:\n      nonesuch: claude\n" => /limit_fallback\.agents key "nonesuch"/,
      "review:\n  limit_fallback:\n    agents:\n      codex: codex\n" => /cannot fall back to itself/,
      "review:\n  limit_fallback:\n    agents:\n      codex:\n" => /cannot fall back to itself/
    }.each do |yaml, pattern|
      err = assert_raises(Hive::ConfigError, yaml) { load_limit_fallback_yaml(yaml) }
      assert_match pattern, err.message, yaml
    end
  end

  # --- implementation.limit_fallback --------------------------------------

  def test_implementation_limit_fallback_defaults_to_disabled
    cfg = load_limit_fallback_yaml("{}\n")

    assert_equal({ "enabled" => false, "min_wait_sec" => 3600, "agents" => {} },
                 cfg.dig("implementation", "limit_fallback"))
  end

  def test_implementation_limit_fallback_accepts_a_provider_map_beside_review
    cfg = load_limit_fallback_yaml(<<~YAML)
      implementation:
        limit_fallback:
          enabled: true
          min_wait_sec: 7200
          agents:
            codex: grok
            muse: grok
    YAML

    assert_equal(
      { "enabled" => true, "min_wait_sec" => 7200, "agents" => { "codex" => "grok", "muse" => "grok" } },
      cfg.dig("implementation", "limit_fallback")
    )
    assert_equal false, cfg.dig("review", "limit_fallback", "enabled")
  end

  def test_implementation_limit_fallback_rejects_invalid_shapes
    {
      "implementation: yes\n" => /implementation .*must be a Hash/,
      "implementation:\n  limit_fallbacks: {}\n" => /implementation .*unknown field\(s\): limit_fallbacks/,
      "implementation:\n  limit_fallback: yes\n" => /implementation\.limit_fallback .*must be a Hash/,
      "implementation:\n  limit_fallback:\n    agent: grok\n" => /unknown field\(s\): agent/,
      "implementation:\n  limit_fallback:\n    enabled: maybe\n" => /implementation\.limit_fallback\.enabled .*must be a boolean/,
      "implementation:\n  limit_fallback:\n    min_wait_sec: -1\n" => /implementation\.limit_fallback\.min_wait_sec/,
      "implementation:\n  limit_fallback:\n    agents:\n      codex: nonesuch\n" =>
        /implementation\.limit_fallback\.agents\.codex "nonesuch".*not a registered/,
      "implementation:\n  limit_fallback:\n    agents:\n      codex: codex\n" => /cannot fall back to itself/
    }.each do |yaml, pattern|
      err = assert_raises(Hive::ConfigError, yaml) { load_limit_fallback_yaml(yaml) }
      assert_match pattern, err.message, yaml
    end
  end

  # --- Validation --------------------------------------------------------

  def test_load_raises_when_reviewers_is_not_an_array
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            this: is_a_hash_not_an_array
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers/, err.message)
      assert_match(/must be an Array/, err.message)
    end
  end

  def test_load_raises_when_reviewer_entry_is_not_a_hash
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - not-a-hash
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers\[0\].*must be a Hash/, err.message)
    end
  end

  def test_load_raises_when_review_adhoc_is_not_a_hash
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          adhoc: false
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_match(/review\.adhoc/, err.message)
      assert_match(/must be a Hash/, err.message)
    end
  end

  def test_load_raises_when_review_adhoc_reviewers_is_not_array_or_nil
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          adhoc:
            reviewers:
              name: not-array
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_match(/review\.adhoc\.reviewers/, err.message)
      assert_match(/must be an Array/, err.message)
    end
  end

  def test_load_raises_when_review_adhoc_fix_is_not_boolean
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          adhoc:
            fix: yes-please
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_match(/review\.adhoc\.fix/, err.message)
      assert_match(/must be a boolean/, err.message)
    end
  end

  def test_load_rejects_review_adhoc_permissions_block
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          adhoc:
            permissions: yolo
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }

      assert_match(/review\.adhoc\.permissions/, err.message)
      assert_match(/review\.adhoc\.reviewers/, err.message)
    end
  end

  def test_load_raises_on_duplicate_reviewer_name
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: dup-reviewer
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: a
              prompt_template: reviewer_claude_ce_code_review.md.erb
            - name: dup-reviewer
              kind: agent
              agent: codex
              skill: ce-code-review
              output_basename: b
              prompt_template: reviewer_codex_ce_code_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/duplicate name "dup-reviewer"/, err.message)
    end
  end

  def test_load_raises_on_duplicate_output_basename
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: a
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: collision
              prompt_template: reviewer_claude_ce_code_review.md.erb
            - name: b
              kind: agent
              agent: codex
              skill: ce-code-review
              output_basename: collision
              prompt_template: reviewer_codex_ce_code_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/duplicate output_basename "collision"/, err.message)
    end
  end

  def test_load_accepts_codex_review_reviewer_without_skill
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: codex-native-review
              kind: codex_review
              agent: codex
              output_basename: codex-native-review
              prompt_template: reviewer_codex_native_review.md.erb
      YAML
      cfg = Hive::Config.load(dir)
      reviewer = cfg.dig("review", "reviewers").first
      assert_equal "codex_review", reviewer["kind"]
      refute reviewer.key?("skill"), "codex_review needs no skill"
    end
  end

  def test_load_still_requires_name_and_basename_uniqueness_for_codex_review
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: dup-native
              kind: codex_review
              agent: codex
              output_basename: a
              prompt_template: reviewer_codex_native_review.md.erb
            - name: dup-native
              kind: codex_review
              agent: codex
              output_basename: b
              prompt_template: reviewer_codex_native_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/duplicate name "dup-native"/, err.message)
    end
  end

  def test_load_requires_prompt_template_for_codex_review
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: codex-native-review
              kind: codex_review
              agent: codex
              output_basename: codex-native-review
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers\[0\]\.prompt_template.*is missing/, err.message)
    end
  end

  def test_load_requires_agent_for_codex_review
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      # codex_review resolves the codex binary via
      # Hive::AgentProfiles.lookup(spec.fetch("agent")); a spec missing
      # `agent` would crash mid-dispatch with KeyError, so it must fail at
      # config load. (The generic validate_agent_name! returns early on nil,
      # so without `agent` in the required list this entry would pass load.)
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: codex-native-review
              kind: codex_review
              output_basename: codex-native-review
              prompt_template: reviewer_codex_native_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers\[0\]\.agent.*is missing/, err.message)
    end
  end

  def test_load_requires_name_for_codex_review
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - kind: codex_review
              agent: codex
              output_basename: codex-native-review
              prompt_template: reviewer_codex_native_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers\[0\]\.name.*is missing/, err.message)
    end
  end

  def test_load_accepts_linter_reviewer_kind_at_config_load
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      # `linter` is deliberately accepted at config-load time and rejected
      # only at dispatch (Hive::Reviewers.dispatch) so the more actionable
      # dispatch-time error — pointing at review.ci.command — is what the
      # user sees. Pin that design: load must NOT raise and the kind must
      # round-trip.
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: my-linter
              kind: linter
              skill: ce-code-review
              output_basename: my-linter
              prompt_template: reviewer_codex_native_review.md.erb
      YAML
      cfg = Hive::Config.load(dir)
      reviewer = cfg.dig("review", "reviewers").first
      assert_equal "linter", reviewer["kind"],
                   "linter kind is accepted at config load and rejected only at dispatch"
    end
  end

  def test_load_rejects_unknown_reviewer_kind
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: bogus
              kind: nonsense
              agent: codex
              output_basename: bogus
              prompt_template: reviewer_codex_native_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/kind.*must be one of/, err.message)
    end
  end

  # ce-review P2 #6 — output_basename starting with a reserved
  # orchestrator prefix would silently have its per-pass file (e.g.
  # `errors-01.md`) classified as orchestrator-owned by
  # `Hive::Stages::Review.reviewer_file?`, hidden from triage's
  # `discover_reviewer_files`, and (for `output_basename: "errors"`
  # specifically) overwritten by the U2 errors sink.
  def test_load_raises_when_output_basename_collides_with_reserved_prefix
    %w[errors escalations fix-guardrail fix-success browser ci-blocked ci-error].each do |reserved|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
          review:
            reviewers:
              - name: bad
                kind: agent
                agent: claude
                skill: ce-code-review
                output_basename: #{reserved}
                prompt_template: reviewer_claude_ce_code_review.md.erb
        YAML
        err = assert_raises(Hive::ConfigError, "output_basename #{reserved.inspect} must be rejected") do
          Hive::Config.load(dir)
        end
        assert_match(/output_basename .* reserved orchestrator-owned prefix/, err.message,
                     "error message must explain why #{reserved.inspect} was rejected")
      end
    end
  end

  # ce-review P3 #8 — max_attempts is parsed by the adapter at spawn
  # time but should also fail loudly at config-load when malformed,
  # so operators don't discover a typo deep in a 6-review pass.
  def test_load_raises_when_max_attempts_is_zero
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: bad
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: ok
              prompt_template: reviewer_claude_ce_code_review.md.erb
              max_attempts: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/max_attempts .* positive Integer/, err.message)
    end
  end

  def test_load_raises_when_max_attempts_is_negative
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: bad
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: ok
              prompt_template: reviewer_claude_ce_code_review.md.erb
              max_attempts: -1
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/max_attempts .* positive Integer/, err.message)
    end
  end

  def test_load_raises_when_max_attempts_is_string
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: bad
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: ok
              prompt_template: reviewer_claude_ce_code_review.md.erb
              max_attempts: "two"
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/max_attempts .* positive Integer/, err.message)
    end
  end

  # ce-review round-3 P1 #2 — output_basename containing path
  # separators or `.`/`..` flows into `reviews/<basename>-NN.md` and
  # the retry-loop cleanup `File.delete(output_path)` could then
  # delete files outside the reviews/ dir.
  def test_load_raises_when_output_basename_contains_path_separator
    %w[../escape foo/bar foo\\bar . .. \0nul].each do |bad|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
          review:
            reviewers:
              - name: bad
                kind: agent
                agent: claude
                skill: ce-code-review
                output_basename: #{bad.inspect}
                prompt_template: reviewer_claude_ce_code_review.md.erb
        YAML
        err = assert_raises(Hive::ConfigError, "output_basename #{bad.inspect} must be rejected") do
          Hive::Config.load(dir)
        end
        assert_match(/single filename component|path separators|'\.\.'|'\.'/, err.message,
                     "error message must explain why #{bad.inspect} was rejected")
      end
    end
  end

  def test_load_accepts_auto_commit_scope_check_override
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          fix:
            auto_commit:
              scope_check:
                enabled: false
                allowed_paths:
                  - custom/**
                denied_paths:
                  - forbidden/**
      YAML
      cfg = Hive::Config.load(dir)
      scope = cfg.dig("review", "fix", "auto_commit", "scope_check")

      assert_equal false, scope["enabled"]
      assert_equal [ "custom/**" ], scope["allowed_paths"]
      assert_equal [ "forbidden/**" ], scope["denied_paths"]
    end
  end

  def test_load_rejects_malformed_auto_commit_scope_check
    cases = [
      [ "scope_check: nope\n", /scope_check.*must be a Hash/ ],
      [ "scope_check:\n  enabled: maybe\n", /scope_check\.enabled.*must be true or false/ ],
      [ "scope_check:\n  allowed_paths: lib/**\n", /allowed_paths.*must be an Array/ ],
      [ "scope_check:\n  allowed_paths:\n", /allowed_paths.*must be an Array/ ],
      [ "scope_check:\n  denied_paths:\n", /denied_paths.*must be an Array/ ],
      [ "scope_check:\n  allowed_paths:\n    - ' '\n", /allowed_paths\[0\].*non-empty String/ ],
      [ "scope_check:\n  denied_paths:\n    - /abs/**\n", /denied_paths\[0\].*relative path glob/ ],
      [ "scope_check:\n  denied_paths:\n    - ../**\n", /denied_paths\[0\].*relative path glob/ ],
      [ "scope_check:\n  denied_paths:\n    - 'C:\\secrets\\**'\n", /denied_paths\[0\].*relative path glob/ ]
    ]

    cases.each do |body, pattern|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
          review:
            fix:
              auto_commit:
                #{body.gsub("\n", "\n                ")}
        YAML

        err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_match pattern, err.message
      end
    end
  end

  def test_load_rejects_malformed_review_fix_container
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          fix: false
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.fix.*must be a Hash/, err.message)
    end
  end

  def test_load_rejects_malformed_auto_commit_container
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          fix:
            auto_commit: false
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.fix\.auto_commit.*must be a Hash/, err.message)
      assert_match(/scope_check\.enabled/, err.message)
    end
  end

  def test_load_accepts_max_attempts_one_and_three
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: a
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: a
              prompt_template: reviewer_claude_ce_code_review.md.erb
              max_attempts: 1
            - name: b
              kind: agent
              agent: codex
              skill: ce-code-review
              output_basename: b
              prompt_template: reviewer_codex_ce_code_review.md.erb
              max_attempts: 3
      YAML
      assert Hive::Config.load(dir),
             "positive Integer max_attempts (1, 3) must load cleanly"
    end
  end

  def test_load_raises_when_role_agent_is_unknown_profile
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          triage:
            agent: nonexistent_profile
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.triage\.agent "nonexistent_profile"/, err.message)
      assert_match(/not a registered AgentProfile/, err.message)
    end
  end

  # ── Required fields on each reviewer entry (closes AC-6) ───────────────
  # validate_reviewers! must reject missing name / skill / prompt_template
  # at config-load time; otherwise a misconfigured reviewer NoMethodError-s
  # mid-spawn instead of raising Hive::ConfigError at `hive run` startup.

  def test_load_raises_when_reviewer_name_is_missing
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: bad
              prompt_template: reviewer_claude_ce_code_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers\[0\]\.name/, err.message)
      assert_match(/is missing/, err.message)
    end
  end

  def test_load_raises_when_reviewer_skill_is_missing
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: needs-skill
              kind: agent
              agent: claude
              output_basename: needs-skill
              prompt_template: reviewer_claude_ce_code_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers\[0\]\.skill/, err.message)
      assert_match(/is missing/, err.message)
    end
  end

  def test_load_raises_when_reviewer_prompt_template_is_missing
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: needs-template
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: needs-template
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers\[0\]\.prompt_template/, err.message)
      assert_match(/is missing/, err.message)
    end
  end

  def test_load_raises_when_reviewer_skill_is_blank_string
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: blank-skill
              kind: agent
              agent: claude
              skill: "   "
              output_basename: blank-skill
              prompt_template: reviewer_claude_ce_code_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers\[0\]\.skill/, err.message)
      assert_match(/is missing/, err.message)
    end
  end

  def test_load_raises_when_reviewer_agent_is_unknown_profile
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: bad-reviewer
              kind: agent
              agent: nonexistent_profile
              skill: ce-code-review
              output_basename: bad-reviewer
              prompt_template: reviewer_claude_ce_code_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers\[0\]\.agent "nonexistent_profile"/, err.message)
    end
  end

  def test_load_raises_when_reviewers_key_is_nil
    # User typed `reviewers:` with no value — YAML parses to nil. Without
    # this guard the early-return swallowed the typo and downstream code
    # NoMethodError'd on .each. Closes ce-code-review #12.
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.reviewers/, err.message)
      assert_match(/is nil/, err.message)
    end
  end

  def test_load_raises_on_empty_output_basename
    # output_basename: "" would yield reviews/-NN.md filenames. Closes
    # ce-code-review #11.
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: empty-basename
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: ""
              prompt_template: reviewer_claude_ce_code_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/output_basename/, err.message)
      assert_match(/must not be empty/, err.message)
    end
  end

  def test_load_raises_on_whitespace_only_output_basename
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          reviewers:
            - name: ws-basename
              kind: agent
              agent: claude
              skill: ce-code-review
              output_basename: "   "
              prompt_template: reviewer_claude_ce_code_review.md.erb
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/output_basename/, err.message)
      assert_match(/must not be empty/, err.message)
    end
  end

  def test_validation_error_message_notes_when_no_config_file_present
    # When there is no config.yml on disk, validation errors mentioning
    # the source path should call that out so the user isn't sent to a
    # phantom file. Closes ce-code-review #13.
    #
    # Reproducing the no-file-present validation failure requires the
    # defaults to themselves fail validation, which they don't by design
    # (only user input fails validation). So we exercise the
    # `describe_source` helper indirectly by registering a tampered
    # claude profile name and writing a config that picks an unknown
    # agent — but the source_path describe applies regardless.
    #
    # Direct unit test of the helper:
    msg = Hive::Config.send(:describe_source, "/no/such/file.yml")
    assert_match %r{/no/such/file\.yml \(defaults; no file present\)}, msg
    error = assert_raises(Hive::ConfigError) do
      Hive::Proposals::ConfigValidator.validate!(
        { "unexpected" => true }, source_path: "/no/such/proposals.yml"
      )
    end
    assert_match %r{/no/such/proposals\.yml \(defaults; no file present\)}, error.message
    # When the file does exist, no annotation:
    Tempfile.create([ "config", ".yml" ]) do |f|
      f.write("---\n")
      f.flush
      assert_equal f.path, Hive::Config.send(:describe_source, f.path)
    end
  end

  # --- Positive-integer review knobs --------------------------------------
  # 0 / negative / non-integer values yield degenerate runner behavior:
  #   review.ci.max_attempts: 0           → CiFix runs once and bails
  #   review.browser_test.max_attempts: 0 → BrowserTest writes blocked.md without spawn
  #   review.max_passes: 0                → pass loop exits before Phase 2
  #   review.max_wall_clock_sec: 0        → wall_clock_exceeded? trips immediately
  # Validation catches each at config-load time so misconfig fails at
  # `hive run` startup, not silently mid-loop.

  def test_load_raises_when_review_ci_max_attempts_is_zero
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          ci:
            max_attempts: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.ci\.max_attempts/, err.message)
      assert_match(/positive integer/, err.message)
    end
  end

  def test_load_raises_when_review_ci_max_attempts_is_negative
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          ci:
            max_attempts: -1
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.ci\.max_attempts/, err.message)
    end
  end

  def test_load_raises_when_review_ci_max_attempts_is_non_integer
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          ci:
            max_attempts: 1.5
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.ci\.max_attempts/, err.message)
    end
  end

  def test_load_raises_when_review_triage_max_attempts_is_zero
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          triage:
            max_attempts: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.triage\.max_attempts/, err.message)
      assert_match(/positive integer/, err.message)
    end
  end

  def test_load_raises_when_review_triage_max_attempts_is_negative
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          triage:
            max_attempts: -1
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.triage\.max_attempts/, err.message)
    end
  end

  def test_load_raises_when_review_triage_max_attempts_is_non_integer
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          triage:
            max_attempts: 1.5
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.triage\.max_attempts/, err.message)
    end
  end

  def test_load_raises_when_review_browser_test_max_attempts_is_zero
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          browser_test:
            max_attempts: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.browser_test\.max_attempts/, err.message)
    end
  end

  def test_load_raises_when_review_max_passes_is_zero
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          max_passes: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.max_passes/, err.message)
    end
  end

  def test_load_raises_when_review_max_wall_clock_sec_is_zero
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          max_wall_clock_sec: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.max_wall_clock_sec/, err.message)
    end
  end

  def test_load_accepts_review_knobs_at_default_positive_values
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          ci:
            max_attempts: 5
          browser_test:
            max_attempts: 3
          max_passes: 6
          max_wall_clock_sec: 7200
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal 5, cfg.dig("review", "ci", "max_attempts")
      assert_equal 3, cfg.dig("review", "browser_test", "max_attempts")
      assert_equal 6, cfg.dig("review", "max_passes")
      assert_equal 7200, cfg.dig("review", "max_wall_clock_sec")
    end
  end

  # --- New defaults present ----------------------------------------------

  def test_new_review_defaults_are_present
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)
      assert_equal 3,         cfg.dig("review", "ci", "max_attempts")
      assert_nil cfg.dig("review", "ci", "agent")
      assert_equal "courageous", cfg.dig("review", "triage", "bias")
      assert_equal false,     cfg.dig("review", "browser_test", "enabled")
      assert_equal 2,         cfg.dig("review", "max_passes")
      assert_equal 2,         cfg.dig("review", "severity_gate_from_pass")
      assert_equal "mandatory", cfg.dig("plan_review", "adversarial_min_level")
      assert_equal({ "standard" => 1, "mandatory" => 3 }, cfg.dig("plan_review", "max_revision_rounds"))
      assert_equal 28_800,    cfg.dig("review", "max_wall_clock_sec")
      assert_equal "claude",  cfg.dig("agents", "claude", "bin")
      assert_equal "codex",   cfg.dig("agents", "codex", "bin")
      assert_equal "pi",      cfg.dig("agents", "pi", "bin")
    end
  end

  # --- HIVE_HOME explicit-but-nonexistent validation --------------------
  # Silent `[]` on a typo'd HIVE_HOME hid the misconfiguration and made
  # `hive status --json | jq .ok` falsely report `true`. The validation
  # fires only when ENV["HIVE_HOME"] is explicitly set AND the directory
  # doesn't exist — the default path (env unset) and the legitimate
  # first-install state (dir exists, no config.yml yet) must continue to
  # work without raising.

  def test_registered_projects_raises_when_hive_home_explicitly_nonexistent
    prev = ENV["HIVE_HOME"]
    ENV["HIVE_HOME"] = "/tmp/hive-test-definitely-does-not-exist-#{rand(1_000_000)}"
    err = assert_raises(Hive::ConfigError) { Hive::Config.registered_projects }
    assert_match(/HIVE_HOME is set to a path that does not exist/, err.message)
    assert_includes err.message, ENV["HIVE_HOME"]
  ensure
    ENV["HIVE_HOME"] = prev
  end

  def test_registered_projects_returns_empty_when_hive_home_unset
    prev = ENV["HIVE_HOME"]
    ENV.delete("HIVE_HOME")
    # Default ~/Dev/hive may or may not have a config.yml; what matters is
    # that the validation doesn't fire and the call returns an Array. Stub
    # global_config_path to a guaranteed-missing file so we exercise the
    # "no config.yml" branch deterministically.
    Hive::Config.singleton_class.alias_method(:__orig_global_config_path, :global_config_path)
    Hive::Config.define_singleton_method(:global_config_path) { "/nonexistent-#{rand(1_000_000)}/config.yml" }
    begin
      assert_equal [], Hive::Config.registered_projects
    ensure
      Hive::Config.singleton_class.alias_method(:global_config_path, :__orig_global_config_path)
      Hive::Config.singleton_class.send(:remove_method, :__orig_global_config_path)
      ENV["HIVE_HOME"] = prev
    end
  end

  def test_registered_projects_returns_empty_when_hive_home_dir_exists_but_no_config
    Dir.mktmpdir("hive-empty-home") do |dir|
      prev = ENV["HIVE_HOME"]
      ENV["HIVE_HOME"] = dir
      begin
        assert_equal [], Hive::Config.registered_projects,
                     "directory exists but no config.yml is the legitimate fresh-install state"
      ensure
        ENV["HIVE_HOME"] = prev
      end
    end
  end

  def test_register_project_still_works_on_first_call_with_fresh_hive_home
    # `register_project` must continue to lazy-create config.yml on first
    # use even though `registered_projects` now validates HIVE_HOME. The
    # validation guards READ paths only; register_project does its own
    # mkdir_p and reads the YAML file directly without going through
    # registered_projects.
    Dir.mktmpdir("hive-fresh-home") do |dir|
      prev = ENV["HIVE_HOME"]
      ENV["HIVE_HOME"] = dir
      begin
        entry = Hive::Config.register_project(name: "first", path: "/tmp/first")
        assert_equal "first", entry["name"]
        assert File.exist?(File.join(dir, "config.yml")),
               "register_project must lazy-create config.yml on first use"
        # registered_projects after registration still works (directory now
        # exists AND config.yml is now there).
        projects = Hive::Config.registered_projects
        assert_equal 1, projects.size
        assert_equal "first", projects.first["name"]
      ensure
        ENV["HIVE_HOME"] = prev
      end
    end
  end

  def test_unregister_project_removes_named_entry_and_returns_it
    with_tmp_global_config do
      Hive::Config.register_project(name: "keep", path: "/tmp/keep")
      Hive::Config.register_project(name: "drop", path: "/tmp/drop")

      removed = Hive::Config.unregister_project(name: "drop")
      assert_equal "drop", removed["name"]
      assert_equal "/tmp/drop", removed["path"]

      remaining = Hive::Config.registered_projects.map { |p| p["name"] }
      assert_equal [ "keep" ], remaining
    end
  end

  def test_unregister_project_returns_nil_for_unknown_name
    with_tmp_global_config do
      Hive::Config.register_project(name: "keep", path: "/tmp/keep")
      assert_nil Hive::Config.unregister_project(name: "ghost"),
                 "unregister_project must return nil for an unknown name (idempotent inverse of register)"
      assert_equal 1, Hive::Config.registered_projects.size,
                   "config must be untouched when no entry matched"
    end
  end

  def test_unregister_project_returns_nil_when_no_global_config_file
    Dir.mktmpdir("hive-no-config") do |dir|
      prev = ENV["HIVE_HOME"]
      ENV["HIVE_HOME"] = dir
      begin
        assert_nil Hive::Config.unregister_project(name: "anything")
        refute File.exist?(File.join(dir, "config.yml")),
               "unregister must not lazy-create config.yml when there's nothing to remove"
      ensure
        ENV["HIVE_HOME"] = prev
      end
    end
  end

  def test_prune_missing_projects_drops_entries_whose_path_is_gone
    with_tmp_global_config do
      Dir.mktmpdir("hive-live-project") do |live_dir|
        Hive::Config.register_project(name: "live", path: live_dir)
        Hive::Config.register_project(name: "dead", path: "/tmp/hive-prune-#{rand(1_000_000)}-gone")
        Hive::Config.register_project(name: "dead2", path: "/tmp/hive-prune-#{rand(1_000_000)}-also-gone")

        result = Hive::Config.prune_missing_projects!
        names = result.fetch(:removed).map { |e| e["name"] }.sort
        assert_equal [ "dead", "dead2" ], names
        assert_equal 1, result.fetch(:kept_count),
                     "kept_count must reflect rows surviving the prune"

        kept = Hive::Config.registered_projects.map { |p| p["name"] }
        assert_equal [ "live" ], kept
      end
    end
  end

  def test_prune_missing_projects_dry_run_returns_targets_without_writing
    with_tmp_global_config do |home|
      Dir.mktmpdir("hive-live-project") do |live_dir|
        Hive::Config.register_project(name: "live", path: live_dir)
        Hive::Config.register_project(name: "dead", path: "/tmp/hive-prune-#{rand(1_000_000)}-gone")

        before = File.read(File.join(home, "config.yml"))
        result = Hive::Config.prune_missing_projects!(dry_run: true)
        after = File.read(File.join(home, "config.yml"))

        assert_equal [ "dead" ], result.fetch(:removed).map { |e| e["name"] }
        assert_equal 1, result.fetch(:kept_count)
        assert_equal before, after, "dry-run must not rewrite config.yml"
        assert_equal 2, Hive::Config.registered_projects.size,
                     "registry must still contain both entries after a dry-run"
      end
    end
  end

  def test_prune_missing_projects_returns_empty_removed_when_all_paths_exist
    with_tmp_global_config do
      Dir.mktmpdir("hive-live-1") do |a|
        Dir.mktmpdir("hive-live-2") do |b|
          Hive::Config.register_project(name: "a", path: a)
          Hive::Config.register_project(name: "b", path: b)
          result = Hive::Config.prune_missing_projects!
          assert_empty result.fetch(:removed),
                       "no rows should be dropped when every path exists"
          assert_equal 2, result.fetch(:kept_count)
          assert_equal 2, Hive::Config.registered_projects.size
        end
      end
    end
  end

  def test_prune_missing_projects_ignores_malformed_private_real_path_metadata
    with_tmp_global_config do |home|
      Dir.mktmpdir("hive-live-project") do |live_dir|
        File.write(
          File.join(home, "config.yml"),
          {
            "registered_projects" => [
              {
                "name" => "live",
                "path" => live_dir,
                "hive_state_path" => File.join(live_dir, ".hive-state"),
                "real_path" => 123
              }
            ]
          }.to_yaml
        )

        result = Hive::Config.prune_missing_projects!

        assert_empty result.fetch(:removed),
                     "invalid private real_path metadata must fall back to legacy path-existence behavior"
        assert_equal 1, result.fetch(:kept_count)
        assert_equal [ "live" ], Hive::Config.registered_projects.map { |project| project["name"] }
      end
    end
  end

  def test_prune_missing_projects_ignores_unexpandable_private_real_path_metadata
    with_tmp_global_config do |home|
      Dir.mktmpdir("hive-live-project") do |live_dir|
        File.write(
          File.join(home, "config.yml"),
          {
            "registered_projects" => [
              {
                "name" => "live",
                "path" => live_dir,
                "hive_state_path" => File.join(live_dir, ".hive-state"),
                "real_path" => [ "bad", "path" ].join(0.chr)
              }
            ]
          }.to_yaml
        )

        result = Hive::Config.prune_missing_projects!

        assert_empty result.fetch(:removed),
                     "unexpandable private real_path metadata must fall back to legacy path-existence behavior"
        assert_equal 1, result.fetch(:kept_count)
        assert_equal [ "live" ], Hive::Config.registered_projects.map { |project| project["name"] }
      end
    end
  end

  # Regression for the P0 Array#- subtraction bug: two registry rows
  # with identical content (same name + same path) used to be both
  # deleted by `entries - [removed]` because Array# uses Hash#==
  # equality. Index-based delete removes exactly the row at the matched
  # index. We can't reach this state via register_project (which dedups
  # by name) but a hand-edited config.yml or a write race can produce
  # it, and the loader's tolerance for malformed rows means it survives
  # to runtime.
  def test_unregister_project_with_identical_duplicate_entries_removes_only_one
    with_tmp_global_config do |home|
      File.write(
        File.join(home, "config.yml"),
        {
          "registered_projects" => [
            { "name" => "dup", "path" => "/tmp/hive-dup", "hive_state_path" => "/tmp/hive-dup/.hive-state" },
            { "name" => "dup", "path" => "/tmp/hive-dup", "hive_state_path" => "/tmp/hive-dup/.hive-state" }
          ]
        }.to_yaml
      )

      removed = Hive::Config.unregister_project(name: "dup")
      refute_nil removed
      assert_equal "dup", removed["name"]

      remaining = YAML.safe_load(File.read(File.join(home, "config.yml")))["registered_projects"]
      assert_equal 1, remaining.size,
                   "Array#- subtraction would have cleared both identical rows; index-based delete must keep one"
      assert_equal "dup", remaining.first["name"]
    end
  end

  # Loader tolerance: a hand-edited row (non-Hash, missing path, nil
  # path) used to crash `registered_projects` and brick every command.
  # Now the loader skips invalid rows so the rest of the surface stays
  # usable; `hive prune` operates below the loader and drops them.
  def test_registered_projects_skips_malformed_rows_instead_of_raising
    with_tmp_global_config do |home|
      File.write(
        File.join(home, "config.yml"),
        {
          "registered_projects" => [
            { "name" => "good", "path" => "/tmp/hive-good" },
            "not-a-hash",
            { "name" => "missing-path" },
            { "name" => nil, "path" => "/tmp/hive-anon" },
            { "name" => "nil-path", "path" => nil }
          ]
        }.to_yaml
      )

      assert_equal [ "good" ], Hive::Config.registered_projects.map { |p| p["name"] }
    end
  end

  def test_prune_drops_malformed_rows_and_reports_them
    with_tmp_global_config do |home|
      Dir.mktmpdir("hive-live") do |live_dir|
        File.write(
          File.join(home, "config.yml"),
          {
            "registered_projects" => [
              { "name" => "live", "path" => live_dir, "hive_state_path" => File.join(live_dir, ".hive-state") },
              "not-a-hash",
              { "name" => "missing-path" }
            ]
          }.to_yaml
        )

        result = Hive::Config.prune_missing_projects!
        assert_equal 2, result.fetch(:removed).size,
                     "the non-Hash row and the missing-path row must both be dropped"
        assert_equal 1, result.fetch(:kept_count)
      end
    end
  end

  # Psych::SyntaxError on malformed YAML used to leak as InternalError
  # (exit 70) — schemas promise exit 78 (CONFIG) for "bad config".
  def test_registered_projects_rewraps_psych_syntax_error_as_config_error
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), "registered_projects: [\nthis: is: not: yaml")

      err = assert_raises(Hive::ConfigError) { Hive::Config.registered_projects }
      assert_match(/not valid YAML/, err.message)
    end
  end

  # NEW-1: unregister_project must validate $HIVE_HOME first so a typoed
  # env var surfaces as ConfigError (exit 78), not as a missing-name
  # USAGE error (exit 64) that masks the real problem.
  def test_unregister_project_validates_hive_home_when_explicitly_missing
    prev = ENV["HIVE_HOME"]
    ENV["HIVE_HOME"] = "/tmp/hive-does-not-exist-#{Process.pid}-#{rand(1_000_000)}"
    err = assert_raises(Hive::ConfigError) { Hive::Config.unregister_project(name: "anything") }
    assert_match(/HIVE_HOME/, err.message)
  ensure
    ENV["HIVE_HOME"] = prev
  end

  def test_prune_missing_projects_validates_hive_home_when_explicitly_missing
    prev = ENV["HIVE_HOME"]
    ENV["HIVE_HOME"] = "/tmp/hive-does-not-exist-#{Process.pid}-#{rand(1_000_000)}"
    err = assert_raises(Hive::ConfigError) { Hive::Config.prune_missing_projects! }
    assert_match(/HIVE_HOME/, err.message)
  ensure
    ENV["HIVE_HOME"] = prev
  end

  # P3 #21: a hand-edited row with `name: 42` (Integer) used to be
  # invisible to `hive forget 42` because String != Integer. Stringify
  # both sides so CLI registry cleanup can still target it.
  def test_unregister_project_matches_integer_named_entry_via_string_coercion
    with_tmp_global_config do |home|
      File.write(
        File.join(home, "config.yml"),
        {
          "registered_projects" => [
            { "name" => 42, "path" => "/tmp/hive-int", "hive_state_path" => "/tmp/hive-int/.hive-state" }
          ]
        }.to_yaml
      )

      removed = Hive::Config.unregister_project(name: "42")
      refute_nil removed, "Integer name must be reachable via the String passed by the CLI"
      assert_equal 42, removed["name"]
    end
  end

  # P3 #22: EACCES on the config file used to surface as
  # `internal error: Errno::EACCES: ...` at exit 70. Now: ConfigError
  # (exit 78) — the root cause is a configuration-access problem, not
  # a Hive bug.
  def test_load_global_config_rewraps_eacces_as_config_error
    with_tmp_global_config do |home|
      path = File.join(home, "config.yml")
      File.write(path, { "registered_projects" => [] }.to_yaml)
      File.chmod(0o000, path)

      err = assert_raises(Hive::ConfigError) { Hive::Config.registered_projects }
      assert_match(/not readable/, err.message)
    ensure
      File.chmod(0o644, path) if path && File.exist?(path)
    end
  end

  # P3 #22 (write half): ENOSPC / EACCES on the config write surface
  # as ConfigError, not InternalError. This mirrors the read-side
  # classification so an agent's error envelope is consistent across
  # the two failure paths.
  def test_write_global_config_rewraps_eacces_as_config_error
    with_tmp_global_config do |home|
      path = File.join(home, "config.yml")
      File.write(path, { "registered_projects" => [] }.to_yaml)
      FileUtils.chmod(0o500, home)

      err = assert_raises(Hive::ConfigError) do
        Hive::Config.send(:write_global_config!, { "registered_projects" => [ { "name" => "x", "path" => "/tmp/x" } ] })
      end
      assert_match(/could not be locked/, err.message)
    ensure
      FileUtils.chmod(0o700, home) if home && File.directory?(home)
      File.chmod(0o644, path) if path && File.exist?(path)
    end
  end

  def test_write_global_config_preserves_existing_file_mode
    with_tmp_global_config do |home|
      path = File.join(home, "config.yml")
      File.write(path, { "registered_projects" => [] }.to_yaml)
      File.chmod(0o600, path)

      Hive::Config.send(:write_global_config!, { "registered_projects" => [ { "name" => "x", "path" => "/tmp/x" } ] })

      assert_equal 0o600, File.stat(path).mode & 0o777
      assert_equal [ "x" ], Hive::Config.registered_projects.map { |project| project["name"] }
    end
  end

  def test_write_global_config_preserves_existing_file_mode_under_restrictive_umask
    with_tmp_global_config do |home|
      path = File.join(home, "config.yml")
      File.write(path, { "registered_projects" => [] }.to_yaml)
      File.chmod(0o644, path)
      previous_umask = File.umask(0o077)

      Hive::Config.send(:write_global_config!, { "registered_projects" => [ { "name" => "x", "path" => "/tmp/x" } ] })

      assert_equal 0o644, File.stat(path).mode & 0o777,
                   "atomic rewrite must restore the previous mode after tempfile creation applies umask"
    ensure
      File.umask(previous_umask) if previous_umask
    end
  end

  def test_write_global_config_rewraps_config_path_directory_as_config_error
    with_tmp_global_config do |home|
      path = File.join(home, "config.yml")
      FileUtils.rm_f(path)
      FileUtils.mkdir_p(path)

      err = assert_raises(Hive::ConfigError) do
        Hive::Config.send(:write_global_config!, { "registered_projects" => [] })
      end

      assert_match(/could not be written/, err.message)
    end
  end

  def test_global_config_lock_rewraps_lock_path_directory_as_config_error
    with_tmp_global_config do |home|
      FileUtils.mkdir_p(File.join(home, "config.yml.lock"))

      err = assert_raises(Hive::ConfigError) do
        Hive::Config.register_project(name: "x", path: "/tmp/x")
      end

      assert_match(/could not be locked/, err.message)
    end
  end

  def test_global_config_lock_rewraps_flock_errors_and_closes_lock
    with_tmp_global_config do |home|
      lock_path = File.join(home, "config.yml.lock")
      fake_lock = Object.new
      closed = false
      fake_lock.define_singleton_method(:flock) { |_mode| raise Errno::EIO, "flock failed" }
      fake_lock.define_singleton_method(:close) { closed = true }
      original_open = File.method(:open)
      replacement = lambda do |*args, &block|
        args.first == lock_path ? fake_lock : original_open.call(*args, &block)
      end

      err = nil
      with_replaced_singleton_method(File, :open, replacement) do
        err = assert_raises(Hive::ConfigError) do
          Hive::Config.send(:with_global_config_lock) { flunk "lock body must not run" }
        end
      end

      assert_match(/could not be locked/, err.message)
      assert_equal true, closed, "flock failure must still close the lock fd"
    end
  end

  def test_write_global_config_cleans_tempfile_when_rename_fails
    with_tmp_global_config do |home|
      path = File.join(home, "config.yml")
      File.write(path, { "registered_projects" => [] }.to_yaml)
      original_rename = File.method(:rename)
      replacement = lambda do |*args|
        raise Errno::ENOSPC, "full" if args.last == path

        original_rename.call(*args)
      end

      err = nil
      with_replaced_singleton_method(File, :rename, replacement) do
        err = assert_raises(Hive::ConfigError) do
          Hive::Config.send(:write_global_config!, { "registered_projects" => [ { "name" => "x", "path" => "/tmp/x" } ] })
        end
      end

      assert_match(/could not be written/, err.message)
      assert_empty Dir.glob(File.join(home, ".config.yml.tmp.*")), "failed atomic writes must clean tempfiles"
      assert_equal [], Hive::Config.registered_projects
    end
  end

  # ── ADR-024: daemon settings ──────────────────────────────────────────

  # Per-project default `daemon.enabled` is `false` so legacy projects
  # whose YAML predates the `daemon:` block don't silently flip on. Same
  # pattern ADR-023 used for stage agents.
  def test_load_returns_default_daemon_disabled_when_key_absent
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)
      assert_equal false, cfg.dig("daemon", "enabled"),
                   "legacy projects without daemon: key must default to disabled"
    end
  end

  def test_load_returns_default_babysitter_disabled_when_key_absent
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)

      assert_equal(
        {
          "enabled" => false,
          "interval" => "10m",
          "max_concurrent_prs" => 2,
          "labels_ignore" => %w[wip do-not-merge draft],
          "dry_run" => false,
          "auto_rebase" => true,
          "budget_minutes" => 30,
          "budget_usd" => 50,
          "sweep" => {
            "enabled" => false,
            "interval" => "6h",
            "dry_run" => true,
            "max_prs_per_sweep" => 10,
            "max_llm_evals_per_sweep" => 3,
            "llm_eval" => false,
            "agent" => nil,
            "budget_minutes" => 5,
            "budget_usd" => 2,
            "post_comments" => true,
            "post_ready_cards" => false,
            "stale_days" => 14,
            "draft_stale_days" => 21,
            "max_changed_lines" => 5000,
            "sensitive_paths" => [
              ".github/workflows/release*.yml",
              ".github/actions/**",
              "packaging/**"
            ],
            "auto_close" => {
              "enabled" => false,
              "allowed_verdicts" => [ "SUPERSEDED" ],
              "human_cooldown_hours" => 72,
              "proposal_wait_hours" => 24,
              "never_close_authors" => [],
              "require_deterministic_proof" => true
            }
          }
        },
        cfg.fetch("babysitter")
      )
    end
  end

  def test_load_merges_and_validates_babysitter_sweep_config
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        babysitter:
          enabled: true
          sweep:
            enabled: true
            interval: 1d
            dry_run: false
            agent: codex
            max_llm_evals_per_sweep: 0
            auto_close:
              allowed_verdicts: [SUPERSEDED, STALE_WAIT]
              never_close_authors: [alice]
      YAML

      cfg = Hive::Config.load(dir)
      sweep = cfg.dig("babysitter", "sweep")
      assert_equal true, sweep["enabled"]
      assert_equal "1d", sweep["interval"]
      assert_equal false, sweep["dry_run"]
      assert_equal "codex", sweep["agent"]
      assert_equal 0, sweep["max_llm_evals_per_sweep"]
      assert_equal %w[SUPERSEDED STALE_WAIT], sweep.dig("auto_close", "allowed_verdicts")
      assert_equal %w[alice], sweep.dig("auto_close", "never_close_authors")
    end
  end

  def test_load_rejects_invalid_babysitter_sweep_settings
    cases = [
      [ { "sweep" => "bad" }, /babysitter\.sweep.*must be a mapping/ ],
      [ { "sweep" => { "unknown_knob" => true } }, /babysitter\.sweep.*unknown field/ ],
      [ { "sweep" => { "enabled" => "yes" } }, /babysitter\.sweep\.enabled.*must be a boolean/ ],
      [ { "sweep" => { "interval" => "0d" } }, /babysitter\.sweep\.interval.*must be positive/ ],
      [ { "sweep" => { "max_prs_per_sweep" => 0 } }, /babysitter\.sweep\.max_prs_per_sweep.*integer >= 1/ ],
      [ { "sweep" => { "max_llm_evals_per_sweep" => -1 } }, /babysitter\.sweep\.max_llm_evals_per_sweep.*integer >= 0/ ],
      [ { "sweep" => { "agent" => "not-an-agent" } }, /babysitter\.sweep\.agent/ ],
      [ { "sweep" => { "sensitive_paths" => [ "" ] } }, /babysitter\.sweep\.sensitive_paths.*non-empty Strings/ ],
      [ { "sweep" => { "auto_close" => "bad" } }, /babysitter\.sweep\.auto_close.*must be a mapping/ ],
      [ { "sweep" => { "auto_close" => { "bogus" => true } } }, /babysitter\.sweep\.auto_close.*unknown field/ ],
      [ { "sweep" => { "auto_close" => { "enabled" => "no" } } }, /babysitter\.sweep\.auto_close\.enabled.*must be a boolean/ ],
      [ { "sweep" => { "auto_close" => { "proposal_wait_hours" => 0 } } }, /babysitter\.sweep\.auto_close\.proposal_wait_hours.*integer >= 1/ ],
      [ { "sweep" => { "auto_close" => { "allowed_verdicts" => [ "UNSAFE_DEP" ] } } }, /babysitter\.sweep\.auto_close\.allowed_verdicts/ ],
      [
        { "sweep" => { "auto_close" => { "never_close_authors" => [ "" ] } } },
        /babysitter\.sweep\.auto_close\.never_close_authors.*non-empty Strings/
      ]
    ]

    cases.each do |babysitter_cfg, pattern|
      with_tmp_dir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".hive-state"))
        File.write(File.join(dir, ".hive-state", "config.yml"), { "babysitter" => babysitter_cfg }.to_yaml)
        err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
        assert_match pattern, err.message
      end
    end
  end

  def test_load_merges_partial_babysitter_config_with_defaults
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        babysitter:
          enabled: true
      YAML

      cfg = Hive::Config.load(dir)

      assert_equal true, cfg.dig("babysitter", "enabled")
      assert_equal "10m", cfg.dig("babysitter", "interval")
      assert_equal 2, cfg.dig("babysitter", "max_concurrent_prs")
      assert_equal %w[wip do-not-merge draft], cfg.dig("babysitter", "labels_ignore")
    end
  end

  def test_load_babysitter_auto_rebase_defaults_true_and_round_trips
    with_tmp_dir do |dir|
      assert_equal true, Hive::Config.load(dir).dig("babysitter", "auto_rebase")

      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        babysitter:
          auto_rebase: false
      YAML
      assert_equal false, Hive::Config.load(dir).dig("babysitter", "auto_rebase")
    end
  end

  def test_load_rejects_non_boolean_babysitter_auto_rebase
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        babysitter:
          auto_rebase: "yes"
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/babysitter\.auto_rebase.*must be a boolean/, err.message)
    end
  end

  def test_load_rejects_non_boolean_babysitter_enabled
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        babysitter:
          enabled: "yes"
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/babysitter\.enabled.*must be a boolean/, err.message)
    end
  end

  def test_load_rejects_invalid_babysitter_interval
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        babysitter:
          interval: 10x
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/babysitter\.interval/, err.message)
    end
  end

  def test_load_rejects_non_string_babysitter_labels
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        babysitter:
          labels_ignore:
            - wip
            - 123
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/babysitter\.labels_ignore.*Array of Strings/, err.message)
    end
  end

  def test_load_returns_documented_daemon_numeric_defaults
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)
      assert_equal 30,    cfg.dig("daemon", "poll_interval_sec")
      assert_equal 1,     cfg.dig("daemon", "fast_poll_sec")
      assert_equal 30,    cfg.dig("daemon", "edit_debounce_sec")
      assert_equal 300,   cfg.dig("daemon", "pr_merge_poll_interval_sec")
      assert_equal 3,     cfg.dig("daemon", "max_concurrent_runs")
      assert_equal 3,     cfg.dig("daemon", "max_concurrent_per_project")
      assert_equal 50,    cfg.dig("daemon", "max_runs_per_day_per_project")
      assert_equal 60,    cfg.dig("daemon", "transient_retry_backoff_sec")
      assert_equal 600,   cfg.dig("daemon", "shutdown_grace_sec")
      # R-02 per-child timeout knobs.
      assert_equal 0,     cfg.dig("daemon", "child_timeout_sec")
      assert_equal 30,    cfg.dig("daemon", "child_kill_grace_sec")
      # Answer-digest ships a non-zero default cap so a wedged child cannot
      # pin the single global digest slot forever.
      assert_equal({ "answer-digest" => 3600, "digest" => 3600 },
                   cfg.dig("daemon", "child_verb_timeouts"))
      assert_equal(
        {
          "daily_digest_refresh" => 900,
          "daily_digest_close" => 3600,
          "daily_digest_delivery" => 300
        },
        cfg.dig("daemon", "child_stage_timeouts")
      )
    end
  end

  def test_load_rejects_negative_daemon_child_timeout_sec
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          child_timeout_sec: -1
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.child_timeout_sec.*>= 0/, err.message)
    end
  end

  def test_load_honors_daemon_child_verb_timeouts_override
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          child_verb_timeouts:
            review: 10800
            develop: 5400
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal 10800, cfg.dig("daemon", "child_verb_timeouts", "review")
      assert_equal 5400,  cfg.dig("daemon", "child_verb_timeouts", "develop")
      # A user override deep-merges with the seeded default.
      assert_equal 3600, cfg.dig("daemon", "child_verb_timeouts", "answer-digest")
      assert_equal 3600, cfg.dig("daemon", "child_verb_timeouts", "digest")
    end
  end

  def test_load_rejects_non_integer_daemon_child_verb_timeout
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          child_verb_timeouts:
            review: forever
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.child_verb_timeouts\["review"\].*integer >= 0/, err.message)
    end
  end

  def test_load_rejects_non_hash_daemon_child_verb_timeouts
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          child_verb_timeouts: 600
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.child_verb_timeouts.*must be a Hash/, err.message)
    end
  end

  def test_daily_digest_stage_timeouts_are_positive_and_closed_by_identity
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          child_stage_timeouts:
            daily_digest_refresh: 0
      YAML
      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daily_digest_refresh.*positive integer/, error.message)

      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          child_stage_timeouts: disabled
      YAML
      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/child_stage_timeouts.*must be a Hash/, error.message)

      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          child_stage_timeouts:
            daily_digest_close: forever
      YAML
      error = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daily_digest_close.*integer >= 0/, error.message)
    end
  end

  def test_load_honors_per_project_daemon_enabled_true
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          enabled: true
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal true, cfg.dig("daemon", "enabled")
      # Other daemon defaults should still come from DEFAULTS via deep-merge.
      assert_equal 30, cfg.dig("daemon", "poll_interval_sec")
      assert_equal 1, cfg.dig("daemon", "fast_poll_sec")
    end
  end

  def test_load_honors_per_project_daemon_partial_override
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          enabled: true
          poll_interval_sec: 15
          max_concurrent_runs: 5
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal true, cfg.dig("daemon", "enabled")
      assert_equal 15,   cfg.dig("daemon", "poll_interval_sec")
      assert_equal 5,    cfg.dig("daemon", "max_concurrent_runs")
      # Unspecified keys still fall back to defaults via deep-merge.
      assert_equal 50,   cfg.dig("daemon", "max_runs_per_day_per_project")
    end
  end

  def test_load_rejects_non_boolean_daemon_enabled
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          enabled: "yes"
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.enabled.*must be a boolean/, err.message)
    end
  end

  def test_load_rejects_too_small_daemon_poll_interval
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          poll_interval_sec: 2
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.poll_interval_sec.*>= 5/, err.message)
    end
  end

  def test_load_rejects_too_small_daemon_fast_poll
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          fast_poll_sec: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.fast_poll_sec.*>= 1/, err.message)
    end
  end

  def test_load_rejects_too_small_pr_merge_poll_interval
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          pr_merge_poll_interval_sec: 30
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.pr_merge_poll_interval_sec.*>= 60/, err.message)
    end
  end

  def test_load_rejects_zero_max_concurrent_runs
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          max_concurrent_runs: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.max_concurrent_runs.*>= 1/, err.message)
    end
  end

  def test_load_rejects_negative_edit_debounce
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          edit_debounce_sec: -1
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.edit_debounce_sec.*>= 0/, err.message)
    end
  end

  def test_load_accepts_zero_edit_debounce
    # 0 is a valid choice (operator wants instant dispatch on first
    # mtime move, no debounce window).
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          edit_debounce_sec: 0
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal 0, cfg.dig("daemon", "edit_debounce_sec")
    end
  end

  def test_load_rejects_non_hash_daemon_section
    # daemon: enabled    (scalar; user forgot the nested mapping)
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon: enabled
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.*must be a Hash/, err.message)
    end
  end

  def test_load_rejects_non_boolean_daemon_autostart
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        daemon:
          autostart: sometimes
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/daemon.autostart.*must be a boolean/, err.message)
    end
  end

  # PR-40 review P1 #2: load_global_daemon merges the operator's
  # ~/Dev/hive/config.yml `daemon:` overrides over Config::DEFAULTS,
  # so `hive daemon start` actually honours configured caps.

  def test_load_global_daemon_returns_defaults_when_no_global_config
    with_tmp_global_config do |home|
      # Default with_tmp_global_config writes an empty registered_projects.
      # With no `daemon:` block in the global yaml, defaults flow through.
      File.write(File.join(home, "config.yml"), { "registered_projects" => [] }.to_yaml)
      cfg = Hive::Config.load_global_daemon
      assert_equal 30, cfg["poll_interval_sec"]
      assert_equal 1, cfg["fast_poll_sec"]
      assert_equal 3, cfg["max_concurrent_runs"]
      assert_equal 50, cfg["max_runs_per_day_per_project"]
    end
  end

  def test_load_global_daemon_honors_global_config_overrides
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        daemon:
          poll_interval_sec: 60
          fast_poll_sec: 2
          max_concurrent_runs: 8
          log_max_bytes: 524288
      YAML
      cfg = Hive::Config.load_global_daemon
      assert_equal 60,     cfg["poll_interval_sec"]
      assert_equal 2,      cfg["fast_poll_sec"]
      assert_equal 8,      cfg["max_concurrent_runs"]
      assert_equal 524_288, cfg["log_max_bytes"]
      # Unspecified keys still pull from defaults
      assert_equal 50, cfg["max_runs_per_day_per_project"]
      assert_equal 3,  cfg["max_concurrent_per_project"]
    end
  end

  def test_load_global_daemon_validates_overrides
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        daemon:
          poll_interval_sec: 1
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_daemon }
      assert_match(/daemon.poll_interval_sec.*>= 5/, err.message)
    end
  end

  def test_load_global_daemon_validates_fast_poll
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        daemon:
          fast_poll_sec: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_daemon }
      assert_match(/daemon.fast_poll_sec.*>= 1/, err.message)
    end
  end

  def test_load_global_daemon_rejects_null_concurrency_limits
    %w[
      max_concurrent_runs
      max_concurrent_per_project
      max_concurrent_patrol_scans
      max_runs_per_day_per_project
    ].each do |key|
      with_tmp_global_config do |home|
        File.write(
          File.join(home, "config.yml"),
          { "registered_projects" => [], "daemon" => { key => nil } }.to_yaml
        )

        err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_daemon }
        assert_match(/daemon\.#{Regexp.escape(key)}.*integer >= 1/, err.message)
      end
    end
  end

  def test_load_global_daemon_defaults_and_overrides_attempt_memory_cap
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), { "registered_projects" => [] }.to_yaml)
      cfg = Hive::Config.load_global_daemon
      assert_equal "6G", cfg["attempt_memory_max"]
      assert_equal "0", cfg["attempt_memory_swap_max"]

      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        daemon:
          attempt_memory_max: false
          attempt_memory_swap_max: 0
      YAML
      cfg = Hive::Config.load_global_daemon
      assert_equal false, cfg["attempt_memory_max"]
      assert_equal 0, cfg["attempt_memory_swap_max"]
    end
  end

  def test_load_global_daemon_rejects_invalid_attempt_memory_caps
    {
      "attempt_memory_max" => [ "6 GB", 0, nil, true ],
      "attempt_memory_swap_max" => [ "lots", -1 ]
    }.each do |key, values|
      values.each do |value|
        with_tmp_global_config do |home|
          File.write(
            File.join(home, "config.yml"),
            { "registered_projects" => [], "daemon" => { key => value } }.to_yaml
          )

          err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_daemon }
          assert_match(/daemon\.#{key} .*systemd size/, err.message)
        end
      end
    end
  end

  def test_daemon_validation_skips_memory_keys_absent_from_a_partial_block
    Hive::Config.send(:validate_daemon_memory_limits!, {}, "inline")
  end

  def test_load_global_daemon_rejects_non_hash_daemon_block
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        daemon: enabled
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_daemon }
      assert_match(/daemon.*must be a Hash/, err.message)
    end
  end

  def test_load_global_daemon_falls_back_to_defaults_when_no_file
    # No ~/Dev/hive/config.yml at all (first-run before any project
    # was registered): return bare DEFAULTS["daemon"] without raising.
    Dir.mktmpdir do |dir|
      old = ENV["HIVE_HOME"]
      ENV["HIVE_HOME"] = dir
      cfg = Hive::Config.load_global_daemon
      assert_equal 30, cfg["poll_interval_sec"]
      assert_equal 1, cfg["fast_poll_sec"]
    ensure
      ENV["HIVE_HOME"] = old
    end
  end

  def test_load_global_update_defaults_on
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), { "registered_projects" => [] }.to_yaml)
      cfg = Hive::Config.load_global_update
      assert_equal true, cfg["check"]
      assert_equal true, cfg["auto"]
    end
  end

  def test_load_global_update_honors_overrides
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        update:
          auto: false
      YAML
      cfg = Hive::Config.load_global_update
      assert_equal false, cfg["auto"], "operator opt-out of auto-update must take effect"
      assert_equal true, cfg["check"], "unspecified keys fall back to defaults"
    end
  end

  def test_load_global_update_falls_back_to_defaults_when_no_file
    Dir.mktmpdir do |dir|
      old = ENV["HIVE_HOME"]
      ENV["HIVE_HOME"] = dir
      cfg = Hive::Config.load_global_update
      assert_equal true, cfg["check"]
      assert_equal true, cfg["auto"]
    ensure
      ENV["HIVE_HOME"] = old
    end
  end

  def test_load_global_update_rejects_non_hash_block
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        update: enabled
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_update }
      assert_match(/update.*must be a Hash/, err.message)
    end
  end

  def test_load_global_update_rejects_non_boolean
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        update:
          check: sometimes
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_update }
      assert_match(/update\.check.*must be true or false/, err.message)
    end
  end

  def test_load_global_screenote_honors_base_url_config_and_env_override
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        screenote:
          base_url: https://screenote.example
      YAML

      with_env("HIVE_SCREENOTE_BASE_URL" => "https://screenote.env") do
        cfg = Hive::Config.load_global_screenote

        assert_equal "https://screenote.env", cfg["base_url"]
        refute cfg.key?("api_token")
      end
    end
  end

  def test_load_global_screenote_defaults_to_screenote_ai
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), { "registered_projects" => [] }.to_yaml)
      cfg = Hive::Config.load_global_screenote

      assert_equal "https://screenote.ai", cfg["base_url"]
      refute cfg.key?("api_token")
    end
  end

  def test_load_global_screenote_validates_shape_and_url
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        screenote:
          base_url: ftp://screenote.example
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_screenote }
      assert_match(/screenote\.base_url.*http\(s\) URL/, err.message)

      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        screenote: enabled
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_screenote }
      assert_match(/screenote.*must be a Hash/, err.message)

      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        screenote:
          api_token: old-secret
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_screenote }
      assert_match(/remove `screenote\.api_token`/, err.message)
      assert_match(/hive connect screenote/, err.message)
    end
  end

  def test_load_global_screenote_tolerates_blank_or_null_api_token_leftover
    # A bare `api_token:` (null) or empty string is inert config the old
    # config.example.yml shipped, so it must NOT fail. The catch-22 (the
    # prescribed `hive connect screenote` loads this same validation) is lifted
    # ONLY for these blank leftovers: a non-blank token still raises, so a
    # genuine leftover token keeps bricking bare connect until the key is
    # removed — that intended hard failure is covered by the sibling
    # rejects-non-blank test above.
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        screenote:
          base_url: https://screenote.example
          api_token: null
      YAML

      cfg = Hive::Config.load_global_screenote
      assert_equal "https://screenote.example", cfg["base_url"]

      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        screenote:
          api_token: ""
      YAML
      assert Hive::Config.load_global_screenote
    end
  end

  def test_project_config_with_screenote_api_token_gets_migration_error
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        screenote:
          api_token: old-secret
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/remove `screenote\.api_token`/, err.message)
      assert_match(/hive connect screenote/, err.message)
    end
  end

  # ── Answer digest global settings ────────────────────────────────────

  def test_load_returns_documented_answer_digest_defaults_when_key_absent
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)

      refute cfg.key?("digest")
      assert_equal false, cfg.dig("answer_digest", "enabled")
      assert_equal 9, cfg.dig("answer_digest", "hour")
    end
  end

  def test_load_global_answer_digest_block_honors_overrides
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        answer_digest:
          enabled: true
          hour: 11
      YAML

      cfg = Hive::Config.load_global_answer_digest_block

      assert_equal true, cfg["enabled"]
      assert_equal 11, cfg["hour"]
    end
  end

  def test_load_global_answer_digest_block_rejects_bad_shapes_and_values
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        answer_digest: enabled
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_answer_digest_block }
      assert_match(/answer_digest.*must be a Hash/, err.message)

      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        answer_digest:
          enabled: sometimes
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_answer_digest_block }
      assert_match(/answer_digest\.enabled.*must be a boolean/, err.message)

      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        answer_digest:
          hour: 24
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_answer_digest_block }
      assert_match(/answer_digest\.hour.*between 0 and 23/, err.message)

      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        answer_digest:
          hour: -1
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_answer_digest_block }
      assert_match(/answer_digest\.hour.*between 0 and 23/, err.message)
    end
  end

  def test_load_rejects_removed_digest_configuration
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        digest:
          enabled: true
      YAML

      error = assert_raises(Hive::ConfigError) { Hive::Config.load_global_daemon }
      assert_match(/digest configuration is no longer supported/, error.message)
      assert_match(/prdigest prose --deliver/, error.message)
      assert_match(/prdigest facts/, error.message)
    end
  end

  # ── Telegram bot global settings ──────────────────────────────────────

  def test_telegram_recipient_uses_first_allowlisted_chat
    assert_equal 123, Hive::Config.telegram_chat_id!("chat_id_allowlist" => [ 123, 456 ])

    error = assert_raises(Hive::ConfigError) do
      Hive::Config.telegram_chat_id!("chat_id_allowlist" => [])
    end
    assert_match(/chat_id_allowlist\[0\]/, error.message)
  end

  def test_telegram_token_can_be_resolved_from_an_explicit_environment
    assert_equal "secret", Hive::Config.telegram_bot_token!(
      env: { "HIVE_TELEGRAM_BOT_TOKEN" => "secret" }
    )
    assert_raises(Hive::ConfigError) { Hive::Config.telegram_bot_token!(env: {}) }
  end

  def test_load_returns_documented_bot_defaults_when_key_absent
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)

      assert_equal false, cfg.dig("bot", "enabled")
      assert_equal false, cfg.dig("bot", "pairing_enabled")
      assert_equal [], cfg.dig("bot", "chat_id_allowlist")
      assert_equal 30, cfg.dig("bot", "poll_interval_sec")
      assert_equal 25, cfg.dig("bot", "long_poll_timeout_sec")
      assert_nil cfg.dig("bot", "notification_dedupe_window_sec"),
                 "notification_dedupe_window_sec is deprecated and must be absent from DEFAULTS"
      assert_equal File.join(Hive::Paths.state_home, ".bot.alert_state.json"), cfg.dig("bot", "alert_state_file")
      assert_equal 28_800, cfg.dig("bot", "recovery_reminder_window_sec")
      assert_equal 3600, cfg.dig("bot", "conversation_ttl_sec")
      assert_equal true, cfg.dig("bot", "transcription", "enabled")
      assert_equal "https://api.openai.com/v1/audio/transcriptions", cfg.dig("bot", "transcription", "endpoint")
      assert_equal "whisper-1", cfg.dig("bot", "transcription", "model")
      assert_equal "HIVE_WHISPER_API_KEY", cfg.dig("bot", "transcription", "api_key_env")
      assert_equal 3, cfg.dig("bot", "transcription", "max_retries")
      assert_equal 2, cfg.dig("bot", "transcription", "retry_backoff_sec")
      assert_equal 120, cfg.dig("bot", "transcription", "timeout_sec")
      assert_equal 0.6, cfg.dig("bot", "transcription", "no_speech_threshold")
      assert_equal %w[en ru], cfg.dig("bot", "transcription", "supported_languages")
    end
  end

  def test_load_global_bot_rejects_non_hash_bot_block
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot: enabled
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot.*must be a Hash/, err.message)
    end
  end

  def test_load_global_bot_rejects_non_boolean_enabled
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          enabled: sometimes
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.enabled.*must be a boolean/, err.message)
    end
  end

  def test_load_global_bot_rejects_non_boolean_pairing_enabled
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          pairing_enabled: sometimes
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.pairing_enabled.*must be a boolean/, err.message)
    end
  end

  def test_load_global_bot_rejects_non_array_allowlist
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          chat_id_allowlist: 12345
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.chat_id_allowlist.*must be an Array/, err.message)
    end
  end

  def test_load_global_bot_rejects_blank_path
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          pid_file: " "
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.pid_file.*non-empty String path/, err.message)
    end
  end

  def test_load_global_bot_honors_global_config_overrides
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          enabled: true
          chat_id_allowlist: [12345]
          poll_interval_sec: 10
          log_max_files: 2
      YAML

      cfg = Hive::Config.load_global_bot

      assert_equal true, cfg["enabled"]
      assert_equal [ 12_345 ], cfg["chat_id_allowlist"]
      assert_equal 10, cfg["poll_interval_sec"]
      assert_equal 2, cfg["log_max_files"]
      assert_equal 25, cfg["long_poll_timeout_sec"]
    end
  end

  def test_load_global_bot_uses_hive_home_for_default_paths
    Dir.mktmpdir do |dir|
      old = ENV["HIVE_HOME"]
      ENV["HIVE_HOME"] = dir

      cfg = Hive::Config.load_global_bot

      assert_equal File.join(dir, ".bot.pid"), cfg["pid_file"]
      assert_equal File.join(dir, "logs", "bot.log"), cfg["log_file"]
      assert_equal File.join(dir, ".bot.alert_state.json"), cfg["alert_state_file"]
      assert_equal File.join(dir, ".bot.last_seen_update_id"), cfg["last_seen_state_file"]
    ensure
      ENV["HIVE_HOME"] = old
    end
  end

  def test_load_global_bot_rejects_string_chat_id
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          chat_id_allowlist: ["12345"]
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot.chat_id_allowlist\[0\].*Integer/, err.message)
    end
  end

  def test_load_global_bot_rejects_too_large_long_poll_timeout
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          long_poll_timeout_sec: 100
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot.long_poll_timeout_sec.*between 5 and 50/, err.message)
    end
  end

  def test_load_global_bot_rejects_non_hash_transcription_block
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription: enabled
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.transcription.*must be a Hash/, err.message)
    end
  end

  def test_load_global_bot_rejects_bad_transcription_max_retries
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription:
            max_retries: -1
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.transcription\.max_retries.*integer >= 0/, err.message)
    end
  end

  def test_load_global_bot_rejects_non_boolean_transcription_enabled
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription:
            enabled: sometimes
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.transcription\.enabled.*boolean/, err.message)
    end
  end

  def test_load_global_bot_rejects_transcription_no_speech_threshold_above_one
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription:
            no_speech_threshold: 1.2
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.transcription\.no_speech_threshold.*between 0 and 1/, err.message)
    end
  end

  def test_load_global_bot_rejects_bad_transcription_timeout_and_backoff_bounds
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription:
            timeout_sec: -1
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.transcription\.timeout_sec.*integer >= 0/, err.message)

      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription:
            retry_backoff_sec: -1
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.transcription\.retry_backoff_sec.*integer >= 0/, err.message)
    end
  end

  def test_load_global_bot_rejects_scalar_transcription_languages
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription:
            supported_languages: en
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.transcription\.supported_languages.*Array of Strings/, err.message)
    end
  end

  def test_load_global_bot_rejects_blank_transcription_language_entries
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription:
            supported_languages: ["en", " "]
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.transcription\.supported_languages\[1\].*non-empty String/, err.message)
    end
  end

  def test_load_global_bot_rejects_blank_transcription_endpoint
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription:
            endpoint: " "
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot\.transcription\.endpoint.*non-empty String/, err.message)
    end
  end

  def test_load_global_bot_deep_merges_transcription_override
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          transcription:
            model: whisper-large-v3
            supported_languages: []
      YAML

      cfg = Hive::Config.load_global_bot

      assert_equal "whisper-large-v3", cfg.dig("transcription", "model")
      assert_equal [], cfg.dig("transcription", "supported_languages")
      assert_equal "https://api.openai.com/v1/audio/transcriptions", cfg.dig("transcription", "endpoint")
      assert_equal "HIVE_WHISPER_API_KEY", cfg.dig("transcription", "api_key_env")
    end
  end

  def test_load_global_bot_rejects_parent_directory_path_segments
    with_tmp_global_config do |home|
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          pid_file: ../etc/passwd
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot }
      assert_match(/bot.pid_file.*must not contain '\.\.'/, err.message)
    end
  end

  def test_load_global_bot_runtime_requires_token
    with_tmp_global_config do |home|
      old = ENV.delete("HIVE_TELEGRAM_BOT_TOKEN")
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          chat_id_allowlist: [12345]
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot(require_runtime: true) }
      assert_match(/HIVE_TELEGRAM_BOT_TOKEN/, err.message)
    ensure
      ENV["HIVE_TELEGRAM_BOT_TOKEN"] = old if old
    end
  end

  def test_load_global_bot_runtime_requires_non_empty_allowlist
    with_tmp_global_config do
      old = ENV["HIVE_TELEGRAM_BOT_TOKEN"]
      ENV["HIVE_TELEGRAM_BOT_TOKEN"] = "token"

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot(require_runtime: true) }
      assert_match(/bot.chat_id_allowlist.*at least one chat_id/, err.message)
    ensure
      if old
        ENV["HIVE_TELEGRAM_BOT_TOKEN"] = old
      else
        ENV.delete("HIVE_TELEGRAM_BOT_TOKEN")
      end
    end
  end

  def test_load_global_bot_runtime_allows_empty_allowlist_when_pairing_enabled
    with_tmp_global_config do |home|
      old = ENV["HIVE_TELEGRAM_BOT_TOKEN"]
      ENV["HIVE_TELEGRAM_BOT_TOKEN"] = "token"
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          pairing_enabled: true
          chat_id_allowlist: []
      YAML

      cfg = Hive::Config.load_global_bot(require_runtime: true)

      assert_equal true, cfg["pairing_enabled"]
      assert_equal [], cfg["chat_id_allowlist"]
    ensure
      if old
        ENV["HIVE_TELEGRAM_BOT_TOKEN"] = old
      else
        ENV.delete("HIVE_TELEGRAM_BOT_TOKEN")
      end
    end
  end

  def test_load_global_bot_runtime_pairing_still_requires_token
    with_tmp_global_config do |home|
      old = ENV.delete("HIVE_TELEGRAM_BOT_TOKEN")
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          pairing_enabled: true
          chat_id_allowlist: []
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot(require_runtime: true) }
      assert_match(/HIVE_TELEGRAM_BOT_TOKEN/, err.message)
    ensure
      ENV["HIVE_TELEGRAM_BOT_TOKEN"] = old if old
    end
  end

  def test_load_global_bot_runtime_pairing_still_requires_integer_allowlist_entries
    with_tmp_global_config do |home|
      old = ENV["HIVE_TELEGRAM_BOT_TOKEN"]
      ENV["HIVE_TELEGRAM_BOT_TOKEN"] = "token"
      File.write(File.join(home, "config.yml"), <<~YAML)
        registered_projects: []
        bot:
          pairing_enabled: true
          chat_id_allowlist: ["12345"]
      YAML

      err = assert_raises(Hive::ConfigError) { Hive::Config.load_global_bot(require_runtime: true) }
      assert_match(/bot.chat_id_allowlist\[0\].*Integer/, err.message)
    ensure
      if old
        ENV["HIVE_TELEGRAM_BOT_TOKEN"] = old
      else
        ENV.delete("HIVE_TELEGRAM_BOT_TOKEN")
      end
    end
  end

  # ---- Auto-rebase `rebase:` block (plan
  # docs/plans/2026-05-14-001-feat-hive-auto-rebase-stale-worktree-plan.md U5) ----

  def test_review_fix_auto_commit_sign_policy_defaults_to_inherit
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)
      assert_equal "inherit", cfg.dig("review", "fix", "auto_commit", "sign_policy")
    end
  end

  def test_review_fix_auto_commit_sign_policy_override_is_respected
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          fix:
            auto_commit:
              sign_policy: bypass
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal "bypass", cfg.dig("review", "fix", "auto_commit", "sign_policy")
    end
  end

  def test_review_fix_must_be_hash_for_auto_commit_config
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          fix: claude
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.fix.*must be a Hash/, err.message)
    end
  end

  def test_review_fix_auto_commit_must_be_hash
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          fix:
            auto_commit: inherit
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.fix\.auto_commit.*must be a Hash/, err.message)
    end
  end

  def test_review_fix_auto_commit_sign_policy_must_be_known
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          fix:
            auto_commit:
              sign_policy: always
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.fix\.auto_commit\.sign_policy.*must be one of/, err.message)
      assert_match(/inherit/, err.message)
      assert_match(/bypass/, err.message)
      assert_match(/fail/, err.message)
    end
  end

  def test_review_fix_auto_commit_sign_policy_must_be_string
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        review:
          fix:
            auto_commit:
              sign_policy: true
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/review\.fix\.auto_commit\.sign_policy.*must be one of/, err.message)
      assert_match(/TrueClass/, err.message)
    end
  end

  def test_rebase_defaults_when_block_absent
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), "")
      cfg = Hive::Config.load(dir)
      assert_equal true, cfg.dig("rebase", "enabled")
      assert_equal 2700, cfg.dig("rebase", "conflict_resolution_timeout_sec")
    end
  end

  def test_rebase_enabled_false_override_is_respected
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        rebase:
          enabled: false
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal false, cfg.dig("rebase", "enabled")
      assert_equal 2700, cfg.dig("rebase", "conflict_resolution_timeout_sec"),
                   "other keys keep their defaults when only `enabled` is overridden"
    end
  end

  def test_rebase_timeout_override_is_respected
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        rebase:
          conflict_resolution_timeout_sec: 600
      YAML
      cfg = Hive::Config.load(dir)
      assert_equal 600, cfg.dig("rebase", "conflict_resolution_timeout_sec")
    end
  end

  def test_rebase_enabled_must_be_boolean
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        rebase:
          enabled: "yes"
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/rebase\.enabled.*must be a boolean/, err.message)
    end
  end

  def test_rebase_timeout_must_be_positive_integer
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        rebase:
          conflict_resolution_timeout_sec: 0
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/conflict_resolution_timeout_sec.*must be an integer >= 60/, err.message)
    end
  end

  def test_rebase_timeout_must_be_integer_not_string
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        rebase:
          conflict_resolution_timeout_sec: "five"
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/conflict_resolution_timeout_sec.*must be an integer/, err.message)
    end
  end

  def test_rebase_block_must_be_hash_shaped
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state", "config.yml"), <<~YAML)
        rebase: true
      YAML
      err = assert_raises(Hive::ConfigError) { Hive::Config.load(dir) }
      assert_match(/rebase.*must be a Hash/, err.message)
    end
  end

  def test_claude_permission_mode_rejects_unknown_value
    err = assert_raises(Hive::ConfigError) do
      Hive::Config.claude_permission_mode("claude" => { "permission_mode" => "reckless" })
    end

    assert_match(/claude\.permission_mode must be one of/, err.message)
    assert_match(/reckless/, err.message)
  end

  # ── deprecated_bot_keys ──────────────────────────────────────────────────

  def test_deprecated_bot_keys_returns_empty_array_when_bot_is_nil
    result = Hive::Config.deprecated_bot_keys(nil)
    assert_equal [], result,
                   "nil bot config must return empty deprecated list"
  end

  def test_deprecated_bot_keys_returns_empty_array_when_key_absent
    result = Hive::Config.deprecated_bot_keys({})
    assert_equal [], result,
                   "bot config without notification_dedupe_window_sec must return empty deprecated list"
  end

  def test_deprecated_bot_keys_flags_non_default_notification_dedupe_window_sec
    result = Hive::Config.deprecated_bot_keys({ "notification_dedupe_window_sec" => 600 })
    assert_equal 1, result.size,
                 "non-default notification_dedupe_window_sec must appear in deprecated list"
    assert_equal "bot.notification_dedupe_window_sec", result.first[:key]
    assert_includes result.first[:replacement], "alert_state_file"
  end

  def test_warn_deprecated_bot_dedupe_writes_one_stderr_line_per_deprecated_entry
    captured = +""
    Hive::Config.singleton_class.send(:public, :warn_deprecated_bot_dedupe!)
    $stderr = StringIO.new(captured)
    Hive::Config.warn_deprecated_bot_dedupe!({ "notification_dedupe_window_sec" => 600 }, "/tmp/hive-config.yml")
    assert_match(/hive: bot\.notification_dedupe_window_sec.*deprecated.*alert_state_file/,
                 captured,
                 "warn_deprecated_bot_dedupe! must emit one stderr line per deprecated key")
  ensure
    $stderr = STDERR
    Hive::Config.singleton_class.send(:private, :warn_deprecated_bot_dedupe!)
  end

  def test_opencode_is_reachable_on_every_registered_role_without_changing_defaults
    assert_equal %w[claude codex], Hive::Config::DEFAULT_GLOBAL_AGENTS
    assert_equal "claude", Hive::Config::DEFAULTS.dig("execute", "agent")
    assert_equal "claude", Hive::Config::DEFAULTS.dig("plan", "agent")

    Hive::Config::ROLE_AGENT_PATHS.each do |path|
      with_tmp_dir do |project|
        state = File.join(project, ".hive-state")
        FileUtils.mkdir_p(state)
        File.write(
          File.join(project, "opencode.json"),
          JSON.generate(
            "model" => "anthropic/claude-sonnet-4-5",
            "provider" => { "anthropic" => { "npm" => "@ai-sdk/anthropic" } }
          )
        )
        role = path.reverse.reduce("opencode") { |value, key| { key => value } }
        config = role.merge(
          "permissions" => "read-only",
          "agents" => {
            "opencode" => {
              "config_path" => "opencode.json",
              "credential_env" => [ "ANTHROPIC_API_KEY" ]
            }
          }
        )
        File.write(File.join(state, "config.yml"), config.to_yaml)

        loaded = Hive::Config.load(project)

        assert_equal "opencode", loaded.dig(*path), path.join(".")
        assert_equal File.join(project, "opencode.json"),
                     Hive::AgentProfiles.lookup(:opencode, cfg: loaded)
                       .support_configuration.configuration_path
      end
    end
  end

  def test_agent_override_validation_rejects_unknown_profiles_and_non_hash_values
    unknown = assert_raises(Hive::ConfigError) do
      Hive::Config.send(
        :validate_agent_overrides!,
        { "agents" => { "future-agent" => {} } }, "/tmp/config.yml"
      )
    end
    assert_match(/is not a registered AgentProfile/, unknown.message)

    malformed = assert_raises(Hive::ConfigError) do
      Hive::Config.send(
        :validate_agent_overrides!,
        { "agents" => { "opencode" => [] } }, "/tmp/config.yml"
      )
    end
    assert_match(/agents\.opencode.*must be a Hash/, malformed.message)
  end

  def test_opencode_plan_uses_native_compound_engineering_skill
    assert_equal "/ce-plan",
                 Hive::Config.stage_skill(
                   { "plan" => { "agent" => "opencode" } }, "plan"
                 )
  end

  # Built-in budget defaults do not count as set; only the project's own
  # budget_usd entries do.
  def test_configured_budget_usd_ignores_built_in_defaults
    with_tmp_dir do |dir|
      config_path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, "budget_usd:\n  plan: 12\n")
      cfg = Hive::Config.load(dir)

      assert_equal 12, Hive::Config.configured_budget_usd(cfg, "plan")
      assert_equal 500, cfg.dig("budget_usd", "execute_implementation")
      assert_nil Hive::Config.configured_budget_usd(cfg, "execute_implementation")
    end

    assert_equal 7, Hive::Config.configured_budget_usd({ "budget_usd" => { "plan" => 7 } }, "plan")
    assert_nil Hive::Config.configured_budget_usd({}, "plan")
  end

  def test_stage_resource_limit_resolution_retains_value_source_and_scope
    explicit = {
      "budget_usd" => { "execute" => 12 },
      Hive::Config::EXPLICIT_RESOURCE_LIMITS_KEY => { "budget_usd" => [ "execute" ] }
    }
    project = Hive::Config.stage_resource_limit_resolution(
      explicit, "budget_usd", "execute", descriptor_default: 50
    )
    assert_equal 12, project.value
    assert_equal "project_config", project.source
    assert_equal "stage", project.scope

    descriptor = Hive::Config.stage_resource_limit_resolution(
      {}, "budget_usd", "execute", descriptor_default: 50
    )
    assert_equal 50, descriptor.value
    assert_equal "workflow_descriptor", descriptor.source
    assert_equal 50, Hive::Config.stage_resource_limit(
      {}, "budget_usd", "execute", descriptor_default: 50
    )

    fallback = Hive::Config.stage_resource_limit_resolution(
      {}, "timeout_sec", "execute", descriptor_default: nil, fallback: 1_800
    )
    assert_equal 1_800, fallback.value
    assert_equal "runtime_fallback", fallback.source

    merged = Hive::Config.stage_resource_limit_resolution(
      {
        "budget_usd" => { "execute" => 42 },
        Hive::Config::EXPLICIT_RESOURCE_LIMITS_KEY => { "budget_usd" => [] }
      },
      "budget_usd", "execute", descriptor_default: nil
    )
    assert_equal 42, merged.value
    assert_equal "merged_default", merged.source
  end

  def test_daily_digest_validator_rejects_each_invalid_initialization_shape
    path = "/tmp/config.yml"
    base = {
      "enabled" => false,
      "materialization_interval_sec" => 300,
      "freshness_budget_sec" => 900,
      "telegram" => { "enabled" => false, "hour" => 9 }
    }
    invalid = [
      "scalar",
      base.merge("telegram" => []),
      base.merge("telegram" => { "enabled" => false, "hour" => 24 }),
      base.merge("initial_membership" => [ "bad" ]),
      base.merge("time_zone" => ""),
      base.merge("time_zone" => "Mars/Olympus"),
      base.merge("coverage_started_at" => "not-a-time"),
      base.merge("first_interval" => []),
      base.merge("first_interval" => { "local_date" => "2026-08-30" }),
      base.merge("agent" => "no-such-agent"),
      base.merge("agent" => "codex", "model" => ""),
      base.merge("agent" => "codex", "effort" => "extreme"),
      base.merge("fallback_agents" => {}),
      base.merge("fallback_agents" => [ { "model" => "gpt-6-astra" } ]),
      base.merge("fallback_agents" => [ { "agent" => "nope" } ])
    ]

    invalid.each do |daily|
      assert_raises(Hive::ConfigError) do
        Hive::Config.send(:validate_daily_digest!, { "daily_digest" => daily }, path)
      end
    end

    Hive::Config.send(:validate_daily_digest!, { "daily_digest" => base }, path)
    Hive::Config.send(:validate_daily_digest!, { "daily_digest" => base.merge(
      "agent" => "codex", "model" => "gpt-6-astra", "effort" => "medium",
      "fallback_agents" => [ { "agent" => "opencode", "model" => "opencode-go/deepseek-v4.1-flash" } ]
    ) }, path)

    enabled = base.merge("enabled" => true)
    Hive::Config.send(:validate_daily_digest!, { "daily_digest" => enabled }, path)
    Hive::Config.send(:validate_daily_digest!, { "daily_digest" => enabled.merge("time_zone" => "UTC") }, path)
    assert_raises(Hive::ConfigError) do
      Hive::Config.send(:validate_daily_digest!, { "daily_digest" => enabled.merge("initial_membership" => []) }, path)
    end

    initialized = enabled.merge(
      "time_zone" => "UTC",
      "coverage_started_at" => "2026-08-30T00:00:00Z",
      "initial_membership" => [],
      "first_interval" => {
        "local_date" => "2026-08-30", "time_zone" => "UTC",
        "starts_at" => "2026-08-30T00:00:00Z", "ends_at" => "2026-08-31T00:00:00Z"
      }
    )
    %w[time_zone coverage_started_at first_interval].each do |key|
      assert_raises(Hive::ConfigError) do
        Hive::Config.send(
          :validate_daily_digest!,
          { "daily_digest" => initialized.merge(key => false) }, path
        )
      end
    end
  end

  def test_daily_digest_membership_helpers_preserve_arrays_and_type_time_errors
    nested = [ { project_id: "one", paths: [ "a", "b" ] } ]
    assert_equal [ { "project_id" => "one", "paths" => [ "a", "b" ] } ],
                 Hive::Config.send(:canonical_membership_value, nested)
    assert_raises(Hive::ConfigError) do
      Hive::Config.send(:normalize_membership_time, "not-a-time")
    end

    with_tmp_global_config do
      history = [ { "event_id" => "event-1", "kind" => "registered" } ]
      File.write(
        Hive::Config.global_config_path,
        { "project_membership_history" => history }.to_yaml
      )
      assert_equal history, Hive::Config.load_global_project_membership_history
    end
  end

  def load_mcp_project(project)
    with_tmp_dir do |dir|
      path = File.join(dir, ".hive-state", "config.yml")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, project.to_yaml)
      yield path, -> { Hive::Config.load(dir) }
    end
  end

  def test_mcp_defaults_grant_nothing
    with_tmp_dir do |dir|
      cfg = Hive::Config.load(dir)

      assert_equal({ "inherit_user" => false, "use" => [] }, cfg.fetch("mcp"))
      assert_nil cfg.fetch(Hive::Config::MCP_INHERIT_USER_PROVENANCE_KEY)
    end
  end

  def test_mcp_records_raw_project_inherit_user
    load_mcp_project({ "mcp" => { "inherit_user" => true } }) do |_path, load|
      assert_equal true, load.call.fetch(Hive::Config::MCP_INHERIT_USER_PROVENANCE_KEY)
    end
  end

  def test_mcp_grants_accepted_on_stage_plan_review_workflow_and_nested_role_blocks
    with_tmp_global_config(runtime: false) do |home|
      File.write(File.join(home, "config.yml"),
                 { "mcp" => { "servers" => { "linear" => { "url" => "https://mcp.linear.app/mcp" } } } }.to_yaml)
      project = {
        "mcp" => { "use" => %w[linear] },
        "execute" => { "mcp" => { "use" => [] } },
        "plan_review" => { "mcp" => { "use" => %w[linear] } },
        "inbox" => { "mcp" => {} },
        "review" => { "fix" => { "mcp" => { "use" => %w[linear] } } },
        "patrol" => { "fix" => { "mcp" => { "use" => [] } } }
      }
      load_mcp_project(project) do |_path, load|
        cfg = load.call

        assert_equal %w[linear], cfg.dig("plan_review", "mcp", "use")
        assert_equal({}, cfg.dig("inbox", "mcp"))
        assert_equal %w[linear], cfg.dig("review", "fix", "mcp", "use")
      end
    end
  end

  def test_mcp_rejects_project_server_definitions_with_an_import_pointer
    [
      { "mcp" => { "servers" => { "linear" => { "url" => "https://mcp.linear.app/mcp" } } } },
      { "execute" => { "mcp" => { "servers" => {} } } }
    ].each do |project|
      load_mcp_project(project) do |path, load|
        error = assert_raises(Hive::ConfigError) { load.call }

        assert_includes error.message, path
        assert_includes error.message, "defined only in the global catalog"
        assert_includes error.message, "hive mcp import"
      end
    end
  end

  def test_mcp_rejects_malformed_project_grants
    {
      { "mcp" => { "enabled" => true } } => "mcp in",
      { "mcp" => { "inherit_user" => "yes" } } => "mcp.inherit_user",
      { "mcp" => { "use" => "linear" } } => "mcp.use",
      { "mcp" => { "use" => nil } } => "mcp.use",
      { "mcp" => { "use" => [ "bad name" ] } } => "mcp.use",
      { "mcp" => { "use" => [ 7 ] } } => "mcp.use",
      { "execute" => { "mcp" => [ "linear" ] } } => "execute.mcp",
      { "execute" => { "mcp" => { "inherit_user" => true } } } => "execute.mcp",
      { "execute" => { "mcp" => { "use" => [ "-dash" ] } } } => "execute.mcp.use",
      { "review" => { "fix" => { "mcp" => "linear" } } } => "review.fix.mcp",
      { "patrol" => { "fix" => { "mcp" => { "use" => "x" } } } } => "patrol.fix.mcp.use"
    }.each do |project, label|
      load_mcp_project(project) do |path, load|
        error = assert_raises(Hive::ConfigError, project.inspect) { load.call }

        assert_includes error.message, label, project.inspect
        assert_includes error.message, path
      end
    end
  end

  def test_mcp_grant_names_must_exist_in_a_readable_catalog
    with_tmp_global_config(runtime: false) do |home|
      load_mcp_project({ "mcp" => { "use" => %w[linear] } }) do |path, load|
        error = assert_raises(Hive::ConfigError) { load.call }
        assert_includes error.message, "MCP grants in #{path} name server(s) missing"
        assert_includes error.message, File.join(home, "config.yml")

        with_replaced_singleton_method(Hive::Config, :global_mcp_catalog_readable?, -> { false }) do
          assert_equal %w[linear], load.call.dig("mcp", "use")
        end
      end
    end
  end

  def test_load_global_mcp_defaults_and_validates
    with_tmp_global_config(runtime: false) do |home|
      assert_equal({ "inherit_user" => false, "servers" => {} }, Hive::Config.load_global_mcp)

      catalog = {
        "inherit_user" => true,
        "servers" => {
          "openaiDeveloperDocs" => {
            "url" => "https://developers.openai.com/mcp", "imported_from" => "codex", "enabled" => true,
            "oauth_resource" => "https://developers.openai.com/mcp", "oauth_client_id" => "client",
            "oauth_scopes" => %w[read], "oauth_logins" => %w[codex claude], "bearer_token_env" => "DOCS_TOKEN",
            "headers" => { "X-Org" => "hive" }, "headers_env" => { "X-Team" => "TEAM_ID" }
          },
          "context7" => {
            "command" => "npx", "args" => [], "cwd" => "/tmp",
            "env" => { "LOG_LEVEL" => "info" }, "env_from" => { "CONTEXT7_API_KEY" => "HOST_KEY" }
          }
        }
      }
      File.write(File.join(home, "config.yml"), { "mcp" => catalog }.to_yaml)

      assert_equal catalog, Hive::Config.load_global_mcp
    end
  end

  def test_load_global_mcp_rejects_malformed_catalogs
    http = { "url" => "https://mcp.example.com/mcp" }
    stdio = { "command" => "npx" }
    {
      { "use" => [] } => "unknown field(s): use",
      { "inherit_user" => "no" } => "mcp.inherit_user",
      { "servers" => [] } => "mcp.servers in",
      { "servers" => { "bad name" => http } } => "invalid server name",
      { "servers" => { "x" => "https://x" } } => "mcp.servers.x in",
      { "servers" => { "x" => http.merge(stdio) } } => "exactly one of `url` (HTTP) or `command` (stdio)",
      { "servers" => { "x" => {} } } => "exactly one of",
      { "servers" => { "x" => http.merge("args" => []) } } => "unknown field(s): args",
      { "servers" => { "x" => stdio.merge("headers" => {}) } } => "unknown field(s): headers",
      { "servers" => { "x" => { "url" => "ftp://x" } } } => "mcp.servers.x.url",
      { "servers" => { "x" => http.merge("oauth_resource" => "nope") } } => "mcp.servers.x.oauth_resource",
      { "servers" => { "x" => http.merge("oauth_client_id" => " ") } } => "mcp.servers.x.oauth_client_id",
      { "servers" => { "x" => http.merge("oauth_scopes" => []) } } => "mcp.servers.x.oauth_scopes",
      { "servers" => { "x" => http.merge("oauth_logins" => %w[vim]) } } => "mcp.servers.x.oauth_logins",
      { "servers" => { "x" => http.merge("oauth_logins" => "codex") } } => "mcp.servers.x.oauth_logins",
      { "servers" => { "x" => stdio.merge("oauth_logins" => []) } } => "unknown field(s): oauth_logins",
      { "servers" => { "x" => http.merge("bearer_token_env" => "Bearer abc") } } => "mcp.servers.x.bearer_token_env",
      { "servers" => { "x" => http.merge("headers" => "Authorization: x") } } => "mcp.servers.x.headers in",
      { "servers" => { "x" => http.merge("headers" => { "Bad Header" => "v" }) } } => "invalid entry",
      { "servers" => { "x" => http.merge("headers" => { "authorization" => "Bearer abc" }) } } => "literal credential",
      { "servers" => { "x" => http.merge("headers" => { "X-Api_Key" => "abc" }) } } => "literal credential",
      { "servers" => { "x" => http.merge("headers" => { "X-Api-Key" => "abc" }) } } => "literal credential",
      { "servers" => { "x" => http.merge("headers_env" => { "X-Org" => "not-a-var" }) } } => "mcp.servers.x.headers_env",
      { "servers" => { "x" => http.merge("imported_from" => "vim") } } => "mcp.servers.x.imported_from",
      { "servers" => { "x" => http.merge("enabled" => "yes") } } => "mcp.servers.x.enabled",
      { "servers" => { "x" => { "command" => "" } } } => "mcp.servers.x.command",
      { "servers" => { "x" => stdio.merge("args" => "-y") } } => "mcp.servers.x.args",
      { "servers" => { "x" => stdio.merge("args" => [ "" ]) } } => "mcp.servers.x.args",
      { "servers" => { "x" => stdio.merge("cwd" => 1) } } => "mcp.servers.x.cwd",
      { "servers" => { "x" => stdio.merge("env" => { "1BAD" => "v" }) } } => "mcp.servers.x.env",
      { "servers" => { "x" => stdio.merge("env" => { "GITHUB_TOKEN" => "ghp_x" }) } } => "looks like a secret",
      { "servers" => { "x" => stdio.merge("env" => { "OPENAI_API_KEY" => "sk-x" }) } } => "env_from",
      { "servers" => { "x" => stdio.merge("env_from" => { "KEY" => 5 }) } } => "mcp.servers.x.env_from"
    }.each do |block, fragment|
      with_tmp_global_config(runtime: false) do |home|
        path = File.join(home, "config.yml")
        File.write(path, { "mcp" => block }.to_yaml)

        error = assert_raises(Hive::ConfigError, block.inspect) { Hive::Config.load_global_mcp }

        assert_includes error.message, fragment, block.inspect
        assert_includes error.message, path, block.inspect
      end
    end
  end

  def test_load_global_mcp_rejects_a_scalar_block
    with_tmp_global_config(runtime: false) do |home|
      File.write(File.join(home, "config.yml"), { "mcp" => "none" }.to_yaml)

      error = assert_raises(Hive::ConfigError) { Hive::Config.load_global_mcp }

      assert_includes error.message, "mcp in"
      assert_includes error.message, "must be a Hash"
    end
  end

  private

  def run_concurrent_global_config_writers(count)
    skip "fork unavailable" unless Process.respond_to?(:fork)

    reader, writer = IO.pipe
    pids = count.times.map do |i|
      Hive::RuntimeControlPlane::ProcessGuard.fork do
        writer.close
        reader.read(1)
        yield i
        exit! 0
      rescue Exception => e # rubocop:disable Lint/RescueException
        warn e.full_message
        exit! 1
      ensure
        reader&.close unless reader&.closed?
      end
    end

    reader.close
    count.times { writer.write(".") }
    writer.close
    statuses = pids.map { |pid| Process.wait2(pid).last }
    assert statuses.all?(&:success?), "all child config writers must exit cleanly"
  ensure
    reader&.close unless reader&.closed?
    writer&.close unless writer&.closed?
    pids&.each do |pid|
      Process.wait(pid)
    rescue Errno::ECHILD
      nil
    end
  end
end
