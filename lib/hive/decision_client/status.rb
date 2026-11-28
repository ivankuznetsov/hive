module Hive
  class DecisionClient
    module Status
      module_function

      def key_state(value)
        return :unset if value.nil?
        return :malformed unless value.is_a?(String)
        text = value.dup.force_encoding(Encoding::UTF_8)
        return :malformed unless text.valid_encoding?
        return :unset if text.match?(/\A[[:space:]]*\z/)
        return :malformed if text.bytesize > 4096 || text.match?(/[[:space:]\x00-\x1f\x7f]/)
        :present
      end
    end
  end
end
