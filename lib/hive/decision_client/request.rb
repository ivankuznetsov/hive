require "base64"
require "digest"
require "json"
require "uri"

module Hive
  class DecisionClient
    class Request
      class Invalid < StandardError; end
      class TooLarge < Invalid
        attr_reader :request_bytes

        def initialize(request_bytes)
          @request_bytes = request_bytes
          super("request_too_large")
        end
      end

      FIELD_LIMIT = 1_048_576
      TEXT_LIMIT = 10_485_760
      attr_reader :body, :digest, :questions

      def initialize(model:, state:, questions:, images: [], max_input_bytes:)
        raise Invalid unless questions.is_a?(Array) && questions.size.between?(1, 400)
        @questions = normalize(questions)
        @questions.each { |question| validate_question!(question) }
        raise Invalid unless @questions.uniq { |question| question.fetch("name") }.size == questions.size

        input = build_input(state, images)
        @body = JSON.generate({ "input" => input, "model" => string(model), "questions" => @questions }).freeze
        raise TooLarge, @body.bytesize if @body.bytesize > max_input_bytes
        @digest = ::Digest::SHA256.hexdigest(@body).freeze
      end

      private

      def build_input(state, images)
        raise Invalid unless images.is_a?(Array) && images.size < 16_384
        if state.is_a?(String)
          text = string(state, TEXT_LIMIT)
          return text if images.empty?
          first = { "text" => text, "type" => "input_text" }
        else
          raise Invalid unless state.is_a?(Hash) || (state.is_a?(Array) && state.all?(Hash))
          @state_values = 0
          data = normalize(state)
          raise Invalid if JSON.generate(data).bytesize > 262_144
          first = { "data" => data, "type" => "input_json" }
        end
        content = [ first ] + images.map { |url| { "image_url" => image_url(url), "type" => "input_image" } }
        [ { "content" => content, "role" => "user", "type" => "message" } ]
      end

      def string(value, limit = FIELD_LIMIT)
        raise Invalid unless value.is_a?(String)
        text = value.dup.force_encoding(Encoding::UTF_8)
        raise Invalid unless text.valid_encoding? && text.length <= limit
        text.freeze
      end

      def image_url(value)
        url = string(value, 1_073_741_824)
        if url.start_with?("data:")
          header, encoded = url.split(",", 2)
          raise Invalid unless header.match?(%r{\Adata:image/(?:png|jpeg|webp|gif);base64\z}) && encoded && !encoded.empty?
          Base64.strict_decode64(encoded)
        else
          uri = URI.parse(url)
          raise Invalid unless uri.is_a?(URI::HTTPS) && !uri.host.to_s.empty? && uri.userinfo.nil?
        end
        url
      rescue URI::InvalidURIError, ArgumentError
        raise Invalid
      end

      # The depth bound also terminates cycles before recursion can exhaust the stack.
      def normalize(value, depth = 0)
        raise Invalid if @state_values && (@state_values += 1) > 10_000
        case value
        when Hash, Array
          raise Invalid if depth >= 32
          return value.map { |child| normalize(child, depth + 1) }.freeze if value.is_a?(Array)
          object = {}
          value.each do |key, child|
            key = key.to_s if key.is_a?(Symbol)
            key = string(key, TEXT_LIMIT)
            raise Invalid if object.key?(key)
            object[key] = normalize(child, depth + 1)
          end
          object.sort.to_h.freeze
        when String then string(value, TEXT_LIMIT)
        when Float
          raise Invalid unless value.finite?
          value
        when Integer, true, false, nil then value
        else raise Invalid
        end
      end

      def validate_question!(question)
        raise Invalid unless question.is_a?(Hash)
        name = string(question["name"])
        raise Invalid if name.empty?
        string(question["instructions"])
        fields = %w[instructions name type]
        case question["type"]
        when "predicate" then nil
        when "choice"
          fields << "choices"
          validate_options!(question["choices"], "value", 255)
        when "score"
          fields << "levels"
          validate_options!(question["levels"], "label", 10)
        else raise Invalid
        end
        raise Invalid unless (question.keys - fields).empty?
      end

      def validate_options!(options, key, limit)
        raise Invalid unless options.is_a?(Array) && options.size.between?(2, limit)
        values = options.map do |option|
          raise Invalid unless option.is_a?(Hash) && (option.keys - [ key, "description" ]).empty?
          string(option["description"]) if option.key?("description")
          value = option[key]
          next value if key == "value" && [ true, false ].include?(value)
          string(value)
        end
        raise Invalid if key == "value" && values.uniq.size != values.size
      end
    end
  end
end
