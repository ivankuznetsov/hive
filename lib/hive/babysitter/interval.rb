module Hive
  module Babysitter
    module Interval
      REGEX = /\A(?<amount>\d+)(?<unit>[smhd])\z/.freeze
      UNIT_MULTIPLIERS = {
        "s" => 1,
        "m" => 60,
        "h" => 3600,
        "d" => 86_400
      }.freeze

      module_function

      def parse(value, label: "babysitter.interval")
        return value if value.is_a?(Integer) && value.positive?

        case value
        when String
          match = value.match(REGEX)
          raise Hive::ConfigError, "#{label} must look like 30s, 10m, 1h, or 1d; got #{value.inspect}" unless match

          amount = match[:amount].to_i
          raise Hive::ConfigError, "#{label} must be positive; got #{value.inspect}" unless amount.positive?

          amount * UNIT_MULTIPLIERS.fetch(match[:unit])
        else
          raise Hive::ConfigError, "#{label} must be an integer seconds value or duration string; got #{value.inspect}"
        end
      end
    end
  end
end
