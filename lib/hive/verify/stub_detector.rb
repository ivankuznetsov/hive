require "hive/verify"

module Hive
  module Verify
    module StubDetector
      MARKER = /\b(?:TODO|FIXME|IMPLEMENT ME|REPLACE ME|YOUR_COMMAND_HERE)\b/i

      module_function

      def check!(adapter_path, docs)
        File.open(adapter_path, File::RDONLY | File::NOFOLLOW) do |file|
          script = file.read.to_s.b
          body = script.lines.map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
          if body.empty? || body.all? { |line| %w[: true].include?(line) || /\Aexit(?:\s+0)?\z/.match?(line) } || script.match?(MARKER)
            raise AdapterDefectError, "verification adapter contains a placeholder or no implementation"
          end
        end
        docs.each do |name, text|
          if text.strip.empty? || text.match?(MARKER)
            raise AdapterDefectError, "#{name} contains empty or placeholder instructions"
          end
        end
        true
      end
    end
  end
end
