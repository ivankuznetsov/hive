require "test_helper"
require "hive/babysitter/interval"

class BabysitterIntervalTest < Minitest::Test
  def test_parse_integer_seconds
    assert_equal 30, Hive::Babysitter::Interval.parse(30)
  end

  def test_parse_duration_strings
    assert_equal 30, Hive::Babysitter::Interval.parse("30s")
    assert_equal 600, Hive::Babysitter::Interval.parse("10m")
    assert_equal 7200, Hive::Babysitter::Interval.parse("2h")
    assert_equal 86_400, Hive::Babysitter::Interval.parse("1d")
    assert_equal 604_800, Hive::Babysitter::Interval.parse("7d")
  end

  def test_rejects_invalid_interval
    err = assert_raises(Hive::ConfigError) { Hive::Babysitter::Interval.parse("10x") }
    assert_match(/babysitter\.interval/, err.message)

    zero_err = assert_raises(Hive::ConfigError) do
      Hive::Babysitter::Interval.parse("0d", label: "babysitter.sweep.interval")
    end
    assert_match(/babysitter\.sweep\.interval must be positive/, zero_err.message)

    type_err = assert_raises(Hive::ConfigError) { Hive::Babysitter::Interval.parse(0) }
    assert_match(/babysitter\.interval must be an integer seconds value/, type_err.message)
  end
end
