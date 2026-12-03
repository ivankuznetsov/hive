require "test_helper"
require "sqlite3"
require "hive/usage_db"

class UsageDbTest < Minitest::Test
  include HiveTestHelper

  def setup
    @old_database = Hive::UsageDb.instance_variable_get(:@database)
    @old_env = ENV["HIVE_USAGE_DB_PATH"]
  end

  def teardown
    Hive::UsageDb.database = @old_database
    @old_env.nil? ? ENV.delete("HIVE_USAGE_DB_PATH") : ENV["HIVE_USAGE_DB_PATH"] = @old_env
  end

  def with_usage_db
    with_tmp_dir do |dir|
      path = File.join(dir, "runtime-control-plane.sqlite3")
      @usage_database = Hive::RuntimeControlPlane::Database.new(path: path).migrate!
      Hive::UsageDb.database = @usage_database
      yield
    ensure
      @usage_database&.disconnect
      @usage_database = nil
    end
  end

  def record(agent: "claude", project_slug: "alpha", task_slug: "task-a",
             stage: "2-brainstorm", started_at: Time.utc(2026, 5, 24, 10),
             input: 100, output: 50, cached: 10, attempt_id: nil,
             session_id: nil, task_generation: nil)
    Hive::UsageDb.record!(
      agent: agent,
      model: "test-model",
      project_slug: project_slug,
      task_slug: task_slug,
      stage: stage,
      started_at: started_at,
      ended_at: started_at + 60,
      input: input,
      output: output,
      cached: cached,
      attempt_id: attempt_id, session_id: session_id,
      task_generation: task_generation, source: session_id && "runtime_receipt"
    )
  end

  def usage_at(aggregate, agent, bucket)
    aggregate.fetch(:agents).fetch(agent).fetch(bucket)
  end

  def patrol_at(aggregate, bucket)
    aggregate.fetch(:patrol).fetch(bucket)
  end

  def test_record_followed_by_aggregate_counts_today_rolling_and_all
    with_usage_db do
      now = Time.utc(2026, 5, 24, 12)
      record(started_at: Time.utc(2026, 5, 24, 11), input: 1200, output: 300, cached: 40)

      aggregate = Hive::UsageDb.aggregate(scope: {}, now: now)

      %i[today 7d 30d all].each do |bucket|
        assert_equal({ input: 1200, output: 300, cached: 40 }, usage_at(aggregate, :claude, bucket))
        assert_equal({ input: 1200, output: 300, cached: 40 }, aggregate.fetch(:total).fetch(bucket))
        assert_equal({ input: 0, output: 0, cached: 0 }, patrol_at(aggregate, bucket))
      end
    end
  end

  def test_project_scope_excludes_other_projects
    with_usage_db do
      now = Time.utc(2026, 5, 24, 12)
      record(project_slug: "alpha", input: 10, output: 5, cached: 1)
      record(project_slug: "beta", input: 999, output: 999, cached: 999)

      aggregate = Hive::UsageDb.aggregate(scope: { project_slug: "alpha" }, now: now)

      assert_equal({ input: 10, output: 5, cached: 1 }, usage_at(aggregate, :claude, :all))
      assert_equal({ input: 10, output: 5, cached: 1 }, aggregate.fetch(:total).fetch(:all))
    end
  end

  def test_grok_is_present_in_zero_aggregate_and_recorded_totals
    with_usage_db do
      now = Time.utc(2026, 5, 24, 12)
      record(agent: "grok", started_at: now - 60, input: 12, output: 4, cached: 0)

      aggregate = Hive::UsageDb.aggregate(scope: {}, now: now)

      assert_equal({ input: 12, output: 4, cached: 0 }, usage_at(aggregate, :grok, :all))
    end
  end

  def test_opencode_persists_nested_route_and_nil_versus_zero_usage
    with_usage_db do
      Hive::UsageDb.record!(
        agent: "opencode",
        model: "anthropic/claude-sonnet-4-5-20250929",
        requested_route: "anthropic/claude-sonnet-4-5",
        actual_route: "anthropic/claude-sonnet-4-5-20250929",
        project_slug: "alpha",
        task_slug: "task-a",
        stage: "4-execute",
        started_at: Time.utc(2026, 8, 12, 12),
        ended_at: Time.utc(2026, 8, 12, 12, 1),
        input: nil,
        output: 0,
        cached: nil,
        cache_read: nil,
        cache_write: 0,
        reasoning: nil,
        cost: 0.0
      )

      db = SQLite3::Database.new(@usage_database.path)
      db.results_as_hash = true
      row = db.get_first_row("SELECT * FROM token_usage WHERE agent = 'opencode'")

      assert_equal "anthropic", row.fetch("requested_backend")
      assert_equal "claude-sonnet-4-5", row.fetch("requested_model")
      assert_equal "anthropic", row.fetch("actual_backend")
      assert_equal "claude-sonnet-4-5-20250929", row.fetch("actual_model")
      assert_equal 0, row.fetch("input_available")
      assert_equal 1, row.fetch("output_available")
      assert_equal 0, row.fetch("cache_read_available")
      assert_equal 1, row.fetch("cache_write_available")
      assert_equal 0, row.fetch("reasoning_available")
      assert_equal 1, row.fetch("cost_available")
      assert_equal 0.0, row.fetch("cost")
    ensure
      db&.close
    end
  end

  def test_session_persists_billing_and_disjoint_usage_evidence_without_guessing
    with_usage_db do
      Hive::UsageDb.record!(
        agent: "opencode", harness: "opencode",
        model: "anthropic/claude-sonnet-4-5",
        requested_route: "anthropic/claude-sonnet-4-5",
        actual_route: "anthropic/claude-sonnet-4-5-20250929",
        billing_route: "subscription",
        billing_evidence_source: "provider_account_config",
        project_slug: "alpha", task_slug: "task-a", stage: "4-execute",
        started_at: Time.utc(2026, 8, 12, 12),
        ended_at: Time.utc(2026, 8, 12, 12, 1),
        input: nil, output: 0, cached: nil,
        cache_read: nil, cache_write: 0, reasoning: nil,
        input_includes_cache_read: false,
        input_includes_cache_write: false,
        output_includes_reasoning: nil,
        provider_reported_cost: 0.0,
        attempt_id: "attempt-1", session_id: "session-1",
        task_generation: 3, source: "runtime_receipt"
      )

      session = Hive::UsageDb.exact_attempt(
        attempt_id: "attempt-1", task_generation: 3
      ).fetch(:sessions).fetch(0)
      assert_equal "opencode", session.fetch(:harness)
      assert_equal "subscription", session.fetch(:billing_route)
      assert_equal "provider_account_config", session.fetch(:billing_evidence_source)
      assert_equal false, session.fetch(:input_includes_cache_read)
      assert_equal false, session.fetch(:input_includes_cache_write)
      assert_nil session[:output_includes_reasoning]
      assert_equal 0.0, session.fetch(:provider_reported_cost)
      assert_equal 0, session.fetch(:cache_write)
      assert_equal false, session.fetch(:cache_read_available)
      refute session.key?(:cache_write_available)
    end
  end

  def test_session_persists_observed_direct_provider_identity_without_route_inference
    with_usage_db do
      Hive::UsageDb.record!(
        agent: "codex", harness: "codex", model: "gpt-5.6-sol",
        actual_provider: "openai", actual_model: "gpt-5.6-sol",
        billing_route: "subscription",
        billing_evidence_source: "agent_profile_contract",
        project_slug: "alpha", task_slug: "task-a", stage: "4-execute",
        started_at: Time.utc(2026, 8, 16, 12), ended_at: Time.utc(2026, 8, 16, 12, 1),
        input: 10, output: 5, cached: 0,
        attempt_id: "attempt-direct", session_id: "session-direct",
        task_generation: 4, source: "runtime_receipt"
      )

      session = Hive::UsageDb.exact_attempt(
        attempt_id: "attempt-direct", task_generation: 4
      ).fetch(:sessions).fetch(0)
      assert_equal "openai", session.fetch(:actual_backend)
      assert_equal "gpt-5.6-sol", session.fetch(:actual_model)
      assert_equal "codex", session.fetch(:harness)
    end
  end

  def test_aggregate_preserves_unknown_usage_in_agent_and_total_buckets
    with_usage_db do
      now = Time.utc(2026, 8, 12, 12)
      Hive::UsageDb.record!(
        agent: "opencode", model: "anthropic/model", project_slug: "alpha",
        task_slug: "task-a", stage: "4-execute", started_at: now - 60,
        ended_at: now, input: nil, output: 0, cached: nil
      )

      aggregate = Hive::UsageDb.aggregate(scope: {}, now: now)
      usage = usage_at(aggregate, :opencode, :all)

      assert_equal 0, usage.fetch(:input)
      assert_equal false, usage.fetch(:input_available)
      refute usage.key?(:output_available), "measured zero must remain distinguishable from unknown"
      assert_equal false, usage.fetch(:cached_available)
      assert_equal false, aggregate.dig(:total, :all, :input_available)
      assert_equal false, aggregate.dig(:total, :all, :cached_available)
    end
  end

  def test_task_scope_excludes_other_tasks
    with_usage_db do
      now = Time.utc(2026, 5, 24, 12)
      record(task_slug: "task-a", input: 22, output: 11, cached: 3)
      record(task_slug: "task-b", input: 999, output: 999, cached: 999)

      aggregate = Hive::UsageDb.aggregate(scope: { task_slug: "task-a" }, now: now)

      assert_equal({ input: 22, output: 11, cached: 3 }, usage_at(aggregate, :claude, :all))
      assert_equal({ input: 22, output: 11, cached: 3 }, aggregate.fetch(:total).fetch(:all))
    end
  end

  def test_rolling_windows_use_supplied_now
    with_usage_db do
      now = Time.utc(2026, 5, 24, 12)
      record(started_at: now - (6 * 24 * 60 * 60), input: 6, output: 1, cached: 0)
      record(started_at: now - (8 * 24 * 60 * 60), input: 8, output: 1, cached: 0)
      record(started_at: now - (31 * 24 * 60 * 60), input: 31, output: 1, cached: 0)

      aggregate = Hive::UsageDb.aggregate(scope: {}, now: now)

      assert_equal 0, usage_at(aggregate, :claude, :today).fetch(:input)
      assert_equal 6, usage_at(aggregate, :claude, :"7d").fetch(:input)
      assert_equal 14, usage_at(aggregate, :claude, :"30d").fetch(:input)
      assert_equal 45, usage_at(aggregate, :claude, :all).fetch(:input)
    end
  end

  def test_missing_db_returns_zero_tree_without_creating_file
    with_tmp_dir do |dir|
      path = File.join(dir, "usage.db")
      Hive::UsageDb.database = Hive::RuntimeControlPlane::Database.new(path: path)

      aggregate = Hive::UsageDb.aggregate(scope: {}, now: Time.utc(2026, 5, 24, 12))

      assert_equal({ input: 0, output: 0, cached: 0 }, usage_at(aggregate, :claude, :all))
      refute File.exist?(path)
    end
  end

  def test_legacy_usage_path_environment_no_longer_overrides_the_control_plane
    with_tmp_dir do |dir|
      Hive::UsageDb.database = nil
      ENV["HIVE_USAGE_DB_PATH"] = File.join(dir, "custom.db")

      assert_equal Hive::Paths.runtime_control_plane_path, Hive::UsageDb.database.path
    end
  end

  def test_record_with_broken_path_raises_typed_authoritative_failure
    with_tmp_dir do |dir|
      Hive::UsageDb.database = Hive::RuntimeControlPlane::Database.new(path: dir)

      error = assert_raises(Hive::RuntimeControlPlane::IntegrityError) do
        record
      end
      assert_equal :database_custody_invalid, error.code
    end
  end

  def test_schema_creation_is_idempotent
    with_usage_db do
      record(input: 1, output: 1, cached: 1)
      record(input: 2, output: 2, cached: 2)

      aggregate = Hive::UsageDb.aggregate(scope: {}, now: Time.utc(2026, 5, 24, 12))

      assert_equal({ input: 3, output: 3, cached: 3 }, usage_at(aggregate, :claude, :all))
    end
  end

  def test_existing_legacy_usage_database_is_not_migrated_at_runtime
    with_tmp_dir do |dir|
      path = File.join(dir, "legacy-usage.db")
      Hive::UsageDb.database = Hive::RuntimeControlPlane::Database.new(path: path)
      db = SQLite3::Database.new(path)
      db.execute_batch(<<~SQL)
        CREATE TABLE token_usage (
          id TEXT PRIMARY KEY, agent TEXT NOT NULL, model TEXT,
          project_slug TEXT, task_slug TEXT, stage TEXT,
          started_at TEXT NOT NULL, ended_at TEXT,
          input INTEGER NOT NULL DEFAULT 0,
          output INTEGER NOT NULL DEFAULT 0,
          cached INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO token_usage (
          id, agent, started_at, input, output, cached
        ) VALUES ('legacy', 'codex', '2026-08-12T00:00:00Z', 1, 2, 3);
      SQL
      db.close
      db = nil
      File.chmod(0o600, path)

      error = assert_raises(Hive::RuntimeControlPlane::IntegrityError) { record }
      assert_equal :application_id_mismatch, error.code
    ensure
      db&.close
    end
  end

  def test_session_record_is_idempotently_upserted_without_double_counting
    with_usage_db do
      common = {
        agent: "codex", model: "gpt-test", project_slug: "alpha",
        task_slug: "task-a", stage: "4-execute",
        started_at: Time.utc(2026, 5, 24, 10), ended_at: Time.utc(2026, 5, 24, 10, 1),
        attempt_id: "attempt-1", session_id: "session-1", task_generation: 3,
        source: "runtime_receipt"
      }
      assert Hive::UsageDb.record!(**common, input: 10, output: 2, cached: 1)
      assert Hive::UsageDb.record!(**common, input: 12, output: 4, cached: 2)

      exact = Hive::UsageDb.exact_attempt(attempt_id: "attempt-1", task_generation: 3)
      assert_equal 1, exact.fetch(:sessions).length
      assert_equal({ input: 12, output: 4, cached: 2 }, exact.fetch(:totals))
      assert_equal "session-1", exact.fetch(:sessions).first.fetch(:session_id)
    end
  end

  def test_patrol_discovery_reservation_is_atomic_idempotent_and_daily
    with_usage_db do
      now = Time.utc(2026, 8, 20, 12)
      2.times do |index|
        result = Hive::UsageDb.reserve_patrol_discovery!(
          session_id: "ordinary-#{index}", agent: "codex", project_slug: "alpha",
          stage: "patrol-review", started_at: now, limit: 2
        )
        assert result.fetch(:reserved)
        assert_equal index + 1, result.fetch(:used)
      end

      repeat = Hive::UsageDb.reserve_patrol_discovery!(
        session_id: "ordinary-0", agent: "codex", project_slug: "alpha",
        stage: "patrol-review", started_at: now, limit: 2
      )
      assert repeat.fetch(:reserved)
      assert repeat.fetch(:existing)

      refused = Hive::UsageDb.reserve_patrol_discovery!(
        session_id: "ordinary-2", agent: "codex", project_slug: "alpha",
        stage: "patrol-review", started_at: now, limit: 2
      )
      refute refused.fetch(:reserved)
      assert_equal 2, refused.fetch(:used)

      tomorrow = Hive::UsageDb.reserve_patrol_discovery!(
        session_id: "ordinary-next-day", agent: "codex", project_slug: "alpha",
        stage: "patrol-review", started_at: now + 86_400, limit: 2
      )
      assert tomorrow.fetch(:reserved)
      assert_equal 1, tomorrow.fetch(:used)
      assert_equal 3, @usage_database.read { |db| db[:token_usage].count }
    end
  end

  def test_patrol_discovery_count_is_scoped_by_project_engine_source_and_utc_day
    with_usage_db do
      now = Time.utc(2026, 8, 20, 12)
      [
        [ "ordinary", "alpha", "patrol-review", now ],
        [ "architecture", "alpha", "refactor-patrol-review", now ],
        [ "other-project", "beta", "patrol-review", now ],
        [ "yesterday", "alpha", "patrol-review", now - 86_400 ]
      ].each do |session_id, project, stage, started_at|
        Hive::UsageDb.reserve_patrol_discovery!(
          session_id: session_id, agent: "codex", project_slug: project,
          stage: stage, started_at: started_at, limit: 4
        )
      end
      record(
        project_slug: "alpha", stage: "patrol-review", started_at: now,
        session_id: "not-a-reservation"
      )

      assert_equal 1, Hive::UsageDb.patrol_discovery_count(
        project_slug: "alpha", stage: "patrol-review", at: now
      )
      assert_equal 1, Hive::UsageDb.patrol_discovery_count(
        project_slug: "alpha", stage: "refactor-patrol-review", at: now
      )
      assert_equal 1, Hive::UsageDb.patrol_discovery_count(
        project_slug: "alpha", stage: "patrol-review", at: now.iso8601
      )
    end
  end

  def test_patrol_reservations_fail_closed_on_identity_and_storage_errors
    with_usage_db do
      Hive::UsageDb.reserve_patrol_discovery!(
        session_id: "same-session", agent: "codex", project_slug: "alpha",
        stage: "patrol-review", started_at: Time.utc(2026, 8, 20, 12), limit: 2
      )
      assert_raises(Hive::RuntimeControlPlane::IntegrityError) do
        Hive::UsageDb.reserve_patrol_discovery!(
          session_id: "same-session", agent: "codex", project_slug: "other",
          stage: "patrol-review", started_at: Time.utc(2026, 8, 20, 12), limit: 2
        )
      end
      assert_raises(ArgumentError) do
        Hive::UsageDb.reserve_patrol_discovery!(
          session_id: "", agent: "codex", project_slug: "alpha",
          stage: "patrol-review", started_at: Time.utc(2026, 8, 20, 12), limit: 2
        )
      end
      assert_raises(ArgumentError) do
        Hive::UsageDb.patrol_discovery_count(
          project_slug: "", stage: "patrol-review", at: Time.utc(2026, 8, 20, 12)
        )
      end
    end

    broken = Object.new
    broken.define_singleton_method(:transaction) { |**| raise IOError, "write failed" }
    error = assert_raises(Hive::RuntimeControlPlane::Unavailable) do
      Hive::UsageDb.reserve_patrol_discovery!(
        session_id: "session", agent: "codex", project_slug: "alpha",
        stage: "patrol-review", started_at: Time.utc(2026, 8, 20, 12), limit: 2,
        database: broken
      )
    end
    assert_equal :usage_persistence_failed, error.code

    broken.define_singleton_method(:read) { |**| raise IOError, "read failed" }
    error = assert_raises(Hive::RuntimeControlPlane::Unavailable) do
      Hive::UsageDb.patrol_discovery_count(
        project_slug: "alpha", stage: "patrol-review",
        at: Time.utc(2026, 8, 20, 12), database: broken
      )
    end
    assert_equal :usage_read_failed, error.code
  end

  def test_session_merge_preserves_the_first_authoritative_billing_evidence
    with_usage_db do
      common = {
        agent: "codex", model: "gpt-test", project_slug: "alpha",
        task_slug: "task-a", stage: "4-execute",
        started_at: Time.utc(2026, 5, 24, 10), ended_at: Time.utc(2026, 5, 24, 10, 1),
        attempt_id: "attempt-1", session_id: "billing-session", task_generation: 3,
        source: "runtime_receipt"
      }
      Hive::UsageDb.record!(
        **common, input: 10, output: 2, cached: 1,
        billing_route: "api", billing_evidence_source: "provider_account_config"
      )
      Hive::UsageDb.record!(
        **common, input: 12, output: 3, cached: 1,
        billing_route: "unknown", billing_evidence_source: "unavailable"
      )

      sessions = Hive::UsageDb.exact_attempt(
        attempt_id: "attempt-1", task_generation: 3
      ).fetch(:sessions)
      assert_equal 1, sessions.length
      assert_equal "api", sessions.first.fetch(:billing_route)
      assert_equal "provider_account_config", sessions.first.fetch(:billing_evidence_source)
    end
  end

  def test_concurrent_session_writers_converge
    with_usage_db do
      ready = Queue.new
      release = Queue.new
      threads = 2.times.map do |index|
        Thread.new do
          ready << true
          release.pop
          Hive::UsageDb.record!(
            agent: "codex", model: "gpt-test", project_slug: "alpha",
            task_slug: "task-a", stage: "4-execute",
            started_at: Time.utc(2026, 5, 24, 10), ended_at: Time.utc(2026, 5, 24, 10, 1),
            input: 10 + index, output: 2, cached: 1,
            attempt_id: "attempt-1", session_id: "session-#{index}",
            task_generation: 3, source: "runtime_receipt"
          )
        end
      end
      2.times { ready.pop }
      2.times { release << true }
      assert threads.map(&:value).all?

      exact = Hive::UsageDb.exact_attempt(attempt_id: "attempt-1", task_generation: 3)
      assert_equal 2, exact.fetch(:sessions).length
      assert_equal 21, exact.dig(:totals, :input)
    end
  end

  def test_session_identity_cannot_move_between_attempts
    with_usage_db do
      common = {
        agent: "codex", model: "gpt-test", project_slug: "alpha",
        task_slug: "task-a", stage: "4-execute",
        started_at: Time.utc(2026, 5, 24, 10), ended_at: Time.utc(2026, 5, 24, 10, 1),
        input: 10, output: 2, cached: 1, session_id: "session-1",
        task_generation: 3, source: "runtime_receipt"
      }
      assert Hive::UsageDb.record!(**common, attempt_id: "attempt-1")
      error = assert_raises(Hive::RuntimeControlPlane::IntegrityError) do
        Hive::UsageDb.record!(**common, attempt_id: "attempt-2")
      end
      assert_equal :usage_session_conflict, error.code

      assert_equal 1,
                   Hive::UsageDb.exact_attempt(
                     attempt_id: "attempt-1", task_generation: 3
                   ).fetch(:sessions).length
      assert_empty Hive::UsageDb.exact_attempt(
        attempt_id: "attempt-2", task_generation: 3
      ).fetch(:sessions)
    end
  end

  def test_exact_attempt_marks_missing_or_failed_storage_unavailable_not_zero
    with_tmp_dir do |dir|
      Hive::UsageDb.database = Hive::RuntimeControlPlane::Database.new(path: File.join(dir, "missing.db"))
      missing = Hive::UsageDb.exact_attempt(attempt_id: "attempt-1")
      refute missing.fetch(:available)
      assert_nil missing.fetch(:totals)

      Hive::UsageDb.database = Hive::RuntimeControlPlane::Database.new(path: dir)
      _out, _err = capture_io do
        broken = Hive::UsageDb.exact_attempt(attempt_id: "attempt-1")
        refute broken.fetch(:available)
        assert_nil broken.fetch(:totals)
      end
    end
  end

  def test_exact_attempt_scopes_legacy_rows_by_project_and_task
    with_usage_db do
      record(project_slug: "alpha", task_slug: "task-a", input: 10)
      record(project_slug: "alpha", task_slug: "task-b", input: 20)
      record(project_slug: "beta", task_slug: "task-a", input: 30)

      exact = Hive::UsageDb.exact_attempt(
        attempt_id: "missing", project_slug: "alpha", task_slug: "task-a"
      )
      assert exact.fetch(:available)
      assert_equal 1, exact.fetch(:unattributed_count)
      assert_equal "alpha", exact.fetch(:unattributed).first.fetch(:project_slug)
      assert_equal "task-a", exact.fetch(:unattributed).first.fetch(:task_slug)
    end
  end

  def test_direct_api_usage_counts_in_each_scope_without_counting_as_a_spawn_or_legacy_session
    with_usage_db do
      now = Time.utc(2026, 11, 28, 12)
      Hive::UsageDb.record!(
        agent: "openai_decisions", model: "gpt-6-luna", actual_provider: "openai",
        project_slug: "alpha", task_slug: "task-a", session_id: "decision-uuid",
        stage: nil, started_at: now, ended_at: now, input: 19, output: 0, cached: 2,
        billing_route: "api", billing_evidence_source: "direct_api_transport", source: "decision-client"
      )
      record(project_slug: "alpha", task_slug: "task-a", input: 10, started_at: now)
      [ {}, { project_slug: "alpha" }, { project_slug: "alpha", task_slug: "task-a" } ].each do |scope|
        aggregate = Hive::UsageDb.aggregate(scope:, now:)
        Hive::UsageDb::BUCKETS.each do |bucket|
          assert_equal 19, usage_at(aggregate, :openai_decisions, bucket).fetch(:input)
          assert_equal 29, aggregate.fetch(:total).fetch(bucket).fetch(:input)
        end
        assert_equal 0, Hive::UsageDb.patrol_activity(scope:, now:).fetch(:agent_spawns)
        exact = Hive::UsageDb.exact_attempt(attempt_id: "unrelated", **scope)
        assert_equal 1, exact.fetch(:unattributed_count)
        assert_nil exact.fetch(:unattributed).first.fetch(:source)
      end
      @usage_database.read do |db|
        row = db[:token_usage].where(session_id: "decision-uuid").first
        assert_equal "direct_api_transport", row.fetch(:billing_evidence_source)
        assert_nil row.fetch(:attempt_id)
      end
    end
  end

  def test_failed_direct_usage_transaction_reports_persistence_unavailable
    broken = Object.new
    broken.define_singleton_method(:transaction) { |**| raise Errno::ENOSPC }
    Hive::UsageDb.database = broken
    error = assert_raises(Hive::RuntimeControlPlane::Unavailable) do
      Hive::UsageDb.record!(
        agent: "openai_decisions", model: "gpt-6-luna", stage: nil, project_slug: nil, task_slug: nil,
        started_at: Time.now.utc, ended_at: Time.now.utc, input: 1, output: 0, cached: 0,
        billing_route: "api", billing_evidence_source: "direct_api_transport", source: "decision-client"
      )
    end
    assert_equal :usage_persistence_failed, error.code
  end

  def test_exact_attempt_corrupt_store_is_reported_as_unavailable
    with_tmp_dir do |dir|
      path = File.join(dir, "usage.db")
      Hive::UsageDb.database = Hive::RuntimeControlPlane::Database.new(path: path)
      File.write(path, "not a sqlite database")

      _out, err = capture_io do
        exact = Hive::UsageDb.exact_attempt(attempt_id: "attempt-1")
        refute exact.fetch(:available)
        assert_equal "read_failed", exact.fetch(:reason)
      end
      assert_match(/exact attempt usage failed/, err)
    end
  end

  def test_exact_attempt_caps_session_rows_and_honors_an_expired_deadline
    with_usage_db do
      common = {
        project_slug: "alpha", task_slug: "task-a", attempt_id: "attempt-1",
        task_generation: 3
      }
      record(**common, session_id: "session-1", input: 10)
      record(**common, session_id: "session-2", input: 20)

      exact = Hive::UsageDb.exact_attempt(
        attempt_id: "attempt-1", task_generation: 3, session_limit: 1
      )

      assert exact.fetch(:available)
      assert exact.fetch(:truncated)
      assert_equal 1, exact.fetch(:sessions).length

      expired = Hive::UsageDb.exact_attempt(
        attempt_id: "attempt-1", deadline: 9.0,
        monotonic_clock: -> { 10.0 }
      )
      refute expired.fetch(:available)
      assert_equal "deadline_exhausted", expired.fetch(:reason)
    end
  end

  def test_aggregate_returns_patrol_bucket_for_patrol_stage_rows
    with_usage_db do
      now = Time.utc(2026, 5, 24, 12)
      record(stage: "patrol-review", input: 10, output: 5, cached: 1, started_at: now - 3600)
      record(stage: "refactor-patrol-review", input: 4, output: 2, cached: 1, started_at: now - 3600)
      record(agent: "codex", stage: "patrol-fix", input: 20, output: 7, cached: 2, started_at: now - (8 * 24 * 60 * 60))
      record(stage: "2-brainstorm", input: 100, output: 50, cached: 10, started_at: now - 3600)
      record(project_slug: "beta", stage: "patrol-review", input: 999, output: 999, cached: 999, started_at: now - 3600)

      aggregate = Hive::UsageDb.aggregate(scope: { project_slug: "alpha" }, now: now)

      assert_equal({ input: 14, output: 7, cached: 2 }, patrol_at(aggregate, :today))
      assert_equal({ input: 14, output: 7, cached: 2 }, patrol_at(aggregate, :"7d"))
      assert_equal({ input: 34, output: 14, cached: 4 }, patrol_at(aggregate, :"30d"))
      assert_equal({ input: 34, output: 14, cached: 4 }, patrol_at(aggregate, :all))
      assert_equal({ input: 134, output: 64, cached: 14 }, aggregate.fetch(:total).fetch(:all),
                   "TOTAL remains the real per-agent sum and does not add the patrol row twice")
    end
  end

  def test_patrol_activity_counts_metered_and_unmetered_launches_across_patrol_types
    with_usage_db do
      now = Time.utc(2026, 5, 24, 12)
      record(stage: "patrol-review", input: 10, output: 5, cached: 1, started_at: now - 60)
      record(stage: "refactor-patrol-review", input: 0, output: 0, cached: 7, started_at: now - 45)
      record(stage: "refactor-patrol-fix-unmetered", input: 0, output: 0, cached: 0, started_at: now - 30)
      record(stage: "2-brainstorm", input: 999, output: 999, cached: 999, started_at: now - 30)

      activity = Hive::UsageDb.patrol_activity(
        scope: { project_slug: "alpha" }, now: now
      )

      assert_equal 10, activity.fetch(:input)
      assert_equal true, activity.fetch(:available)
      assert_equal 5, activity.fetch(:output)
      assert_equal 8, activity.fetch(:cached)
      assert_equal 15, activity.fetch(:tokens)
      assert_equal 3, activity.fetch(:agent_spawns)
      assert_equal 1, activity.fetch(:unmetered_spawns)
      assert_equal 1, activity.fetch(:ordinary_agent_spawns)
      assert_equal 2, activity.fetch(:architecture_agent_spawns)
      assert_equal 1, activity.fetch(:architecture_review_spawns)
      assert_equal 0, activity.fetch(:ordinary_unmetered_spawns)
      assert_equal 1, activity.fetch(:architecture_unmetered_spawns)
    end
  end

  def test_patrol_activity_marks_an_unavailable_store_instead_of_claiming_zero_usage
    with_tmp_dir do |dir|
      Hive::UsageDb.database = Hive::RuntimeControlPlane::Database.new(path: dir)

      _out, err = capture_io do
        activity = Hive::UsageDb.patrol_activity(scope: {}, now: Time.utc(2026, 5, 24, 12))

        assert_equal false, activity.fetch(:available)
        assert_equal 0, activity.fetch(:tokens)
      end

      assert_match(/patrol usage aggregate failed/, err)
    end
  end

  def test_aggregate_with_missing_control_plane_returns_zero_tree
    with_tmp_dir do |dir|
      Hive::UsageDb.database = Hive::RuntimeControlPlane::Database.new(path: dir)

      aggregate = Hive::UsageDb.aggregate(scope: {}, now: Time.utc(2026, 5, 24, 12))
      assert_equal({ input: 0, output: 0, cached: 0 }, usage_at(aggregate, :claude, :all))
    end
  end

  def test_aggregate_fails_closed_when_the_database_read_fails
    broken = Struct.new(:path) do
      def read = raise(IOError, "unreadable")
    end.new(__FILE__)
    Hive::UsageDb.database = broken

    _out, err = capture_io do
      aggregate = Hive::UsageDb.aggregate(scope: {}, now: Time.utc(2026, 5, 24, 12))
      assert_equal({ input: 0, output: 0, cached: 0 }, usage_at(aggregate, :claude, :all))
    end
    assert_match(/usage aggregate failed: IOError: unreadable/, err)
  end

  def test_iso8601_returns_original_text_when_parse_fails
    assert_equal "not-a-time", Hive::UsageDb.iso8601("not-a-time")
  end

  def test_usage_identity_deadlines_and_boolean_evidence_fail_closed
    with_usage_db do
      assert_raises(ArgumentError) do
        Hive::UsageDb.record!(
          agent: "codex", harness: "opencode", model: "gpt",
          project_slug: "project", task_slug: "task", stage: "4-execute",
          started_at: Time.utc(2026, 8, 17), ended_at: Time.utc(2026, 8, 17),
          input: 1, output: 1, cached: 0
        )
      end
      invalid_deadline = Hive::UsageDb.exact_attempt(
        attempt_id: "attempt", deadline: "bad", monotonic_clock: -> { 1.0 }
      )
      assert_equal "deadline_exhausted", invalid_deadline.fetch(:reason)

      record(
        attempt_id: "attempt", session_id: "session", task_generation: 1
      )
      future_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      default_clock = Hive::UsageDb.exact_attempt(
        attempt_id: "attempt", task_generation: 1, deadline: future_deadline
      )
      assert default_clock.fetch(:available)

      assert_raises(ArgumentError) do
        Hive::UsageDb.send(:nullable_boolean, "yes")
      end
    end
  end
end
