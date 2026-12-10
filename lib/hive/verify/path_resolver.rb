require "hive/config"
require "hive/verify"

module Hive
  module Verify
    # Single authoritative resolver for project verification adapter paths.
    # Precedence (fail-closed):
    #   1. Explicit verify.path in .hive-state/config.yml -> honor verbatim.
    #   2. Only .hive/verify/run exists -> .hive/verify/run.
    #   3. Only .verify/run exists -> .verify/run (standalone agent-verify).
    #   4. Both .hive/verify/run and .verify/run exist -> fail closed (ambiguous).
    #   5. Neither exists -> unconfigured default (.hive/verify/run).
    module PathResolver
      HIVE_PATH = ".hive/verify/run".freeze
      STANDALONE_PATH = ".verify/run".freeze
      DEDICATED_DIRECTORIES = %w[.hive/verify .verify].freeze
      AMBIGUOUS_PATH_LABEL = "#{HIVE_PATH}, #{STANDALONE_PATH}".freeze
      AMBIGUOUS_MESSAGE =
        "Ambiguous verification adapters: both #{HIVE_PATH} and #{STANDALONE_PATH} exist; " \
        "set verify.path explicitly in .hive-state/config.yml".freeze

      Result = Data.define(:path, :source, :unconfigured, :error) do
        def standalone? = source == :standalone
        def ambiguous? = source == :ambiguous
        def unconfigured? = unconfigured == true
        def directory = path && File.dirname(path)
      end

      module_function

      def resolve(source_root:, config: {})
        explicit = Hive::Config.explicit_verify_path(config)
        if explicit
          state = source_root && File.directory?(source_root) ? entry_state(File.realpath(source_root), explicit) : :absent
          return Result.new(path: explicit, source: :configured, unconfigured: state == :absent, error: nil)
        end

        unless source_root && File.directory?(source_root)
          return Result.new(path: HIVE_PATH, source: :default, unconfigured: true, error: nil)
        end

        root = File.realpath(source_root)
        hive_state = entry_state(root, HIVE_PATH)
        standalone_state = entry_state(root, STANDALONE_PATH)
        hive_exists = present_or_symlink?(hive_state)
        standalone_exists = present_or_symlink?(standalone_state)

        if hive_exists && standalone_exists
          Result.new(path: nil, source: :ambiguous, unconfigured: false, error: AMBIGUOUS_MESSAGE)
        elsif hive_exists
          Result.new(path: HIVE_PATH, source: :hive, unconfigured: false, error: nil)
        elsif standalone_exists
          Result.new(path: STANDALONE_PATH, source: :standalone, unconfigured: false, error: nil)
        elsif hive_state == :blocked
          Result.new(path: HIVE_PATH, source: :default, unconfigured: false, error: nil)
        elsif standalone_state == :blocked
          Result.new(path: STANDALONE_PATH, source: :standalone, unconfigured: false, error: nil)
        else
          Result.new(path: HIVE_PATH, source: :default, unconfigured: true, error: nil)
        end
      end

      def resolve!(source_root:, config: {})
        result = resolve(source_root:, config:)
        raise AmbiguousAdapterError, result.error if result.ambiguous?

        result
      end

      def present_or_symlink?(state)
        state == :present || state == :symlink
      end
      private_class_method :present_or_symlink?

      def entry_state(root, relative)
        current = root
        relative.split("/").each do |component|
          current = File.join(current, component)
          return :symlink if File.lstat(current).symlink?
        end
        :present
      rescue Errno::ENOENT
        :absent
      rescue SystemCallError
        :blocked
      end
      private_class_method :entry_state
    end
  end
end
