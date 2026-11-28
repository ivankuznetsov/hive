require "test_helper"
require "hive/decision_client/accounting"

class DecisionClientAccountingTest < Minitest::Test
  include HiveTestHelper
  Accounting = Hive::DecisionClient::Accounting
  STARTED = Time.utc(2026, 11, 29)
  SESSION = "12c4d521-7fee-4d03-8779-3ca51daab207"

  def setup
    directory = File.expand_path("../../fixtures/decisions", __dir__)
    @recorded = JSON.parse(File.read(File.join(directory, "recorded_response.json"))).fetch("usage")
  end

  def test_prices_recorded_cache_write_as_disjoint_from_input
    accounting = observe(@recorded)
    expected = { "input" => 9374, "output" => 0, "cache_read" => 0, "cached" => 0,
                 "cache_write" => 7729, "reasoning" => 0, "total_tokens" => 9374, "classification" => "complete" }
    assert_equal expected, accounting.usage
    # (1,645 * $0.10 + 7,729 * $0.125) per million tokens.
    assert_equal({ "coverage" => "complete", "subtotal_usd" => "0.001130625", "observed_subtotal_usd" => nil },
                 accounting.cost)
  end

  def test_partial_and_complete_rows_preserve_availability_and_direct_api_identity
    with_database do |db|
      store(observe(@recorded))
      complete = db.read { |connection| connection[:token_usage].first }
      assert_equal [ 1, 1, 1, 1, 1, 1, 0 ], complete.values_at(
        :input_available, :output_available, :cached_available, :cache_read_available, :cache_write_available,
        :reasoning_available, :cost_available
      )
      assert_equal [ 0, 7729, 0, 1, 1, 1 ], complete.values_at(
        :cache_read, :cache_write, :reasoning, :input_includes_cache_read, :input_includes_cache_write, :output_includes_reasoning
      )
      assert_equal [ "openai_decisions", "openai", "gpt-6-luna", SESSION, "api", "direct_api_transport",
                     "decision-client", "alpha", "task", nil, nil, nil, nil ], complete.values_at(
        :agent, :actual_backend, :actual_model, :session_id, :billing_route, :billing_evidence_source, :source,
        :project_slug, :task_slug, :stage, :attempt_id, :task_generation, :cost
      )

      observation = observe({ "input_tokens" => 110, "output_tokens" => 0 })
      assert_equal "partial", observation.usage.fetch("classification")
      assert_nil observation.usage.fetch("cached")
      assert_equal "partial", observation.cost.fetch("coverage")
      store(observation, session: "different")
      partial = db.read { |connection| connection[:token_usage].where(session_id: "different").first }
      assert_equal [ 1, 1, 0, 0, 0 ], partial.values_at(
        :input_available, :output_available, :cached_available, :cache_read_available, :cache_write_available
      )
      total = Hive::UsageDb.aggregate(scope: { project_slug: "alpha" }, now: STARTED + 60).fetch(:total)
      assert_equal false, total.fetch(:all).fetch(:cached_available)
      assert_equal 0, Hive::UsageDb.patrol_activity(scope: {}, now: STARTED + 60).fetch(:agent_spawns)
    end
  end

  def test_usage_missing_malformed_or_total_only_writes_no_rows
    with_database do |db|
      store(observe(@recorded))
      [ nil, "unavailable", {}, { "total_tokens" => "42" }, { "total_tokens" => -1 },
        { "input_tokens_details" => nil }, { "output_tokens_details" => 0 } ].each do |raw|
        accounting = observe(raw)
        assert_nil accounting.usage
        assert_equal "unavailable", accounting.cost.fetch("coverage")
        store(accounting)
      end
      total_only = observe({ "total_tokens" => 42 })
      assert_equal "non_storable", total_only.usage.fetch("classification")
      assert_equal 42, total_only.usage.fetch("total_tokens")
      assert_nil total_only.usage.fetch("input")
      assert_equal "unavailable", total_only.cost.fetch("coverage")
      store(total_only)
      assert_equal 1, db.read { |connection| connection[:token_usage].count }
      Hive::UsageDb.aggregate(scope: {}, now: STARTED + 60).fetch(:total).each_value do |row|
        assert_equal({ input: 9374, output: 0, cached: 0 }, row)
      end
    end
  end

  def test_validates_all_present_counters_before_coercion_or_pricing
    paths = [
      %w[input_tokens], %w[output_tokens], %w[total_tokens], %w[input_tokens_details cached_tokens],
      %w[input_tokens_details cache_write_tokens], %w[output_tokens_details reasoning_tokens]
    ]
    paths.each do |path|
      [ "1", -1, 0.5, true, false, nil ].each do |bad|
        raw = Marshal.load(Marshal.dump(@recorded))
        parent = path.size == 1 ? raw : raw.fetch(path.first)
        parent[path.last] = bad
        observation = observe(raw)
        assert_nil observation.usage
        assert_equal "unavailable", observation.cost.fetch("coverage")
      end
    end
    [ { "input_tokens" => 2, "input_tokens_details" => { "cached_tokens" => 3 } },
      { "input_tokens" => 2, "input_tokens_details" => { "cache_write_tokens" => 3 } },
      { "input_tokens" => 2, "input_tokens_details" => { "cached_tokens" => 2, "cache_write_tokens" => 1 } },
      { "output_tokens" => 0, "output_tokens_details" => { "reasoning_tokens" => 1 } } ].each do |raw|
      assert_nil observe(raw).usage
    end
    partial = observe({ "input_tokens_details" => { "cache_write_tokens" => 10 } })
    assert_equal "partial", partial.usage.fetch("classification")
  end

  def test_estimates_degrade_when_price_basis_or_output_is_unknown
    assert_equal "unavailable", observe(@recorded, model: "unlisted").cost.fetch("coverage")
    assert_equal "partial", observe(@recorded, tier: "unknown").cost.fetch("coverage")
    assert_equal "partial", observe(@recorded.except("output_tokens")).cost.fetch("coverage")
    nonzero_output = observe(@recorded.merge("output_tokens" => 3))
    assert_equal "complete", nonzero_output.usage.fetch("classification")
    assert_equal "unavailable", nonzero_output.cost.fetch("coverage")
    with_replaced_singleton_method(Hive::ModelPricing, :new, -> { raise Hive::ModelPricing::CatalogError }) do
      accounting = observe(@recorded)
      assert_equal 9374, accounting.usage.fetch("input")
      assert_equal "unavailable", accounting.cost.fetch("coverage")
    end
  end

  private

  def with_database
    with_tmp_dir do |dir|
      previous = Hive::UsageDb.instance_variable_get(:@database)
      db = Hive::RuntimeControlPlane::Database.new(path: File.join(dir, "usage.sqlite3")).migrate!
      Hive::UsageDb.database = db
      yield db
    ensure
      Hive::UsageDb.database = previous
      db&.disconnect
    end
  end

  def store(observation, session: SESSION)
    observation.record!(attempt_id: session, attribution: { "project_slug" => "alpha", "task_slug" => "task", "stage" => "patrol-review" },
                        ended_at: STARTED + 1)
  end

  def observe(raw, model: "gpt-6-luna", tier: nil)
    Accounting.new(raw_usage: raw, model:, requested_model: "gpt-6-luna", started_at: STARTED, service_tier: tier)
  end
end
