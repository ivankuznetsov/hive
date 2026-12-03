require "test_helper"
require_relative "../support/changed_coverage"

module TestChangedCoverage
  class MappingTest < Minitest::Test
    def test_mirrored_tests_and_exact_require_consumers_are_both_selected
      Dir.mktmpdir do |directory|
        Dir.chdir(directory) do
          FileUtils.mkdir_p("test/unit/commands")
          FileUtils.mkdir_p("test/integration")
          File.write("test/unit/commands/run_test.rb", 'require "hive/commands/run"')
          File.write("test/integration/run_error_test.rb", 'require "hive/commands/run"')
          File.write("test/unit/unrelated_test.rb", 'require "hive/commands/other"')

          assert_equal %w[test/integration/run_error_test.rb test/unit/commands/run_test.rb],
                       HiveChangedCoverage.test_files_for("lib/hive/commands/run.rb")
        end
      end
    end

    def test_basename_only_match_is_rejected_without_an_owner
      Dir.mktmpdir do |directory|
        Dir.chdir(directory) do
          FileUtils.mkdir_p("test/unit/unrelated")
          File.write("test/unit/unrelated/widget_test.rb", "")
          assert_raises(HiveChangedCoverage::MappingError) do
            HiveChangedCoverage.test_files_for("lib/new/widget.rb")
          end
        end
      end
    end

    def test_nested_source_maps_to_nearest_owner_and_exact_require
      Dir.mktmpdir do |directory|
        Dir.chdir(directory) do
          FileUtils.mkdir_p("test/unit")
          File.write("test/unit/owner_test.rb", "")
          File.write("test/unit/consumer_test.rb", 'require "hive/elsewhere/widget"')
          assert_equal [ "test/unit/owner_test.rb" ], HiveChangedCoverage.test_files_for("lib/hive/owner/part.rb")
          assert_equal [ "test/unit/consumer_test.rb" ], HiveChangedCoverage.test_files_for("lib/hive/elsewhere/widget.rb")
        end
      end
    end

    def test_explicit_override_can_require_only_the_coverage_bootstrap
      files = HiveChangedCoverage.test_files_for_sources([ "lib/hive/version.rb" ])

      assert_empty files
    end

    def test_override_table_takes_precedence_over_conventions
      HiveChangedCoverage::SOURCE_TEST_OVERRIDES.each_key do |source|
        expected = HiveChangedCoverage::SOURCE_TEST_OVERRIDES.fetch(source)

        assert_equal expected.sort, HiveChangedCoverage.test_files_for(source).sort,
                     "override must be authoritative for #{source}"
      end
    end

    def test_indirect_owner_tests_supplement_mirrored_tests
      files = HiveChangedCoverage.test_files_for("lib/hive/commands/status.rb")
      assert_includes files, "test/unit/commands/status_test.rb"
      assert_includes files, "test/unit/cli_usage_contracts_test.rb"
    end

    def test_deduplicates_shared_test_files_across_sources
      files = HiveChangedCoverage.test_files_for_sources(
        [ "lib/hive/commands/run.rb", "lib/hive/commands/run.rb" ]
      )

      assert_equal files.uniq.sort, files
    end
  end

  class EnforcementTest < Minitest::Test
    def test_exact_coverage_holds_when_all_changed_lines_covered
      report = {
        "files" => [
          { "file" => "lib/hive/a.rb", "line_total" => 5, "line_covered" => 5, "uncovered_lines" => [] },
          { "file" => "lib/hive/b.rb", "line_total" => 9, "line_covered" => 7, "uncovered_lines" => [ 3, 4 ] }
        ]
      }

      failures = HiveChangedCoverage.enforce(report, sources: [ "lib/hive/a.rb" ])

      assert_empty failures
    end

    def test_uncovered_lines_fail_with_line_numbers
      report = {
        "files" => [
          { "file" => "lib/hive/b.rb", "uncovered_lines" => [ 3, 4 ] }
        ]
      }

      failures = HiveChangedCoverage.enforce(report, sources: [ "lib/hive/b.rb" ])

      assert_equal [ "lib/hive/b.rb: uncovered lines 3, 4" ], failures
    end

    def test_explicit_unloaded_entry_and_collector_errors_fail
      report = { "files" => [ { "file" => "lib/hive/a.rb", "loaded" => false, "uncovered_lines" => [] } ],
                 "result_errors" => [ "invalid shard" ] }
      assert_equal [ "coverage result: invalid shard", "lib/hive/a.rb: never loaded by the focused run" ],
                   HiveChangedCoverage.enforce(report, sources: [ "lib/hive/a.rb" ])
    end

    def test_never_loaded_source_is_a_failure_even_if_tests_passed
      report = { "files" => [] }

      failures = HiveChangedCoverage.enforce(report, sources: [ "lib/hive/never_required.rb" ])

      assert_equal [ "lib/hive/never_required.rb: never loaded by the focused run" ], failures
    end
  end
end
