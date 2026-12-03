require "rbconfig"

module Hive
  module E2E
    module Paths
      module_function

      def repo_root
        File.expand_path("../../..", __dir__)
      end

      def lib_dir
        File.join(repo_root, "lib")
      end

      def hive_command(args)
        boot = ENV.fetch("HIVE_TEST_STORAGE_BOOT") { File.join(repo_root, "test/support/non_btrfs_storage.rb") }
        [ RbConfig.ruby, "-I#{lib_dir}", "-r", boot, hive_bin, *args ]
      end

      def hive_bin
        File.join(repo_root, "bin", "hive")
      end

      def e2e_root
        File.expand_path("..", __dir__)
      end

      def sample_project
        File.join(e2e_root, "sample-project")
      end

      def scenarios_dir
        File.join(e2e_root, "scenarios")
      end

      def default_runs_dir
        File.join(e2e_root, "runs")
      end

      def runs_dir
        # `HIVE_E2E_RUNS_DIR` lets tests redirect the runs directory to a
        # temp dir so they cannot accidentally delete real forensic
        # artifacts via `hive-e2e clean`. Cleanup validates this path before
        # deleting anything.
        ENV["HIVE_E2E_RUNS_DIR"] || default_runs_dir
      end

      def fake_claude
        File.join(repo_root, "test", "fixtures", "fake-claude")
      end

      def editor_shim
        File.join(e2e_root, "fixtures", "editor-shim")
      end

      def fixtures_dir
        File.join(e2e_root, "fixtures")
      end

      def gh_shim
        File.join(fixtures_dir, "gh")
      end
    end
  end
end
