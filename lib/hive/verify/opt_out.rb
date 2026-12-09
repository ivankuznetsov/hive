require "digest"
require "hive/verify"
require "hive/plan_frontmatter"
require "hive/config"

module Hive
  module Verify
    module OptOut
      KEY = "verify_opt_out"
      # Include the literal spelling so planner revisions cannot rewrite an
      # operator's declaration while producing the same decoded YAML value.
      Declaration = Data.define(:reason, :source)
      LIMIT = Hive::PlanFrontmatter::MAX_FRONTMATTER_BYTES
      DELIMITER = /\A---[ \t]*(?:\r?\n|\z)/

      module_function

      def read(task_folder)
        declarations = %w[idea.md plan.md].filter_map { |name| read_file(File.join(task_folder, name)) }
        declarations.first&.reason unless declarations.any? { |declaration| declaration.reason.nil? }
      end

      def read_file(path)
        File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          return invalid("non-regular file") unless file.stat.file?

          read_content(file.read(LIMIT + 16))
        end
      rescue Errno::ENOENT
        nil
      rescue SystemCallError, IOError => error
        invalid(error.class.name)
      end

      def read_content(content)
        return unless content&.b&.start_with?("---")

        prefix = content.byteslice(0, LIMIT + 16).dup.force_encoding(Encoding::BINARY)
        lines = prefix.lines
        return invalid(prefix) unless DELIMITER.match?(lines.shift)

        yaml = +"".b
        lines.each do |line|
          if DELIMITER.match?(line)
            return invalid(prefix) if prefix.bytesize == LIMIT + 16 && !line.end_with?("\n")

            return parse(yaml.force_encoding(Encoding::UTF_8))
          end
          return invalid(prefix) if yaml.bytesize + line.bytesize > LIMIT

          yaml << line
        end
        invalid(prefix)
      end

      def parse(yaml)
        return invalid(yaml) unless yaml.valid_encoding?

        data = YAML.safe_load(yaml, permitted_classes: [ Time, Date ], aliases: false)
        return if data.nil?
        return invalid(yaml) unless data.is_a?(Hash)
        return unless data.key?(KEY)

        pairs = Psych.parse(yaml).root.children.each_slice(2).select do |key, _value|
          key.is_a?(Psych::Nodes::Scalar) && key.value == KEY
        end
        reason = data.fetch(KEY)
        return invalid(yaml) unless pairs.one? && reason.is_a?(String) && reason.match?(/[^[:space:]]/)

        key, value = pairs.first
        # Psych's positions count characters and treat NEL, LS, PS, CR and
        # CRLF as line breaks. Keep their original bytes in the selected span.
        lines = yaml.scan(/[^\r\n\u0085\u2028\u2029]*(?:\r\n|[\r\n\u0085\u2028\u2029]|\z)/)
        first = lines.take(key.start_line).sum(&:size) + key.start_column
        last = lines.take(value.end_line).sum(&:size) + value.end_column
        Declaration.new(reason: reason.freeze, source: yaml[first...last].freeze)
      rescue Psych::Exception, ArgumentError
        invalid(yaml)
      end
      private_class_method :parse

      def invalid(source)
        Declaration.new(reason: nil, source: ::Digest::SHA256.hexdigest(source))
      end
      private_class_method :invalid
    end

    Policy = Data.define(:mode, :path, :opt_out, :ambiguous, :error) do
      def self.resolve(config:, task_folder:, source_root: nil)
        verify = Hive::Config::DEFAULTS.fetch("verify").merge(config.fetch("verify", {}))
        mode = verify.fetch("mode")
        opt_out = OptOut.read(task_folder)
        if mode != "disabled" && opt_out.nil?
          resolution = PathResolver.resolve(source_root:, config:)
          if resolution.ambiguous?
            return new(mode:, path: PathResolver::AMBIGUOUS_PATH_LABEL, opt_out:, ambiguous: true, error: resolution.error)
          end
          return new(mode:, path: resolution.path, opt_out:, ambiguous: false, error: nil)
        end

        path = Hive::Config.explicit_verify_path(config) || verify.fetch("path")
        new(mode:, path:, opt_out:, ambiguous: false, error: nil)
      end

      def enforced? = mode != "disabled" && opt_out.nil?
      def ambiguous? = ambiguous == true

      def directory!
        raise AmbiguousAdapterError, error if enforced? && ambiguous?

        File.dirname(path)
      end

      def binding
        "verify-v1:#{mode}:#{ambiguous? ? 'ambiguous' : path}" if enforced?
      end
    end
  end
end
