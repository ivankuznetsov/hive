module Hive
  class DecisionClient
    module Answers
      class Invalid < StandardError; end
      class Refusal < StandardError; end

      module_function

      # Keep positions and validated numbers. Provider-supplied strings,
      # including error text and additional fields, never enter this projection.
      def from_wire(questions, answers)
        map_batch(questions, answers) do |question, answer, index|
          raise Invalid unless answer["name"].nil? || answer["name"] == question["name"]
          raise Refusal if answer["type"] == "refusal"
          type = question.fetch("type")
          raise Invalid unless answer["type"] == type

          row = { "position" => index, "type" => type }
          if type == "predicate"
            row["probability"] = number!(answer["probability"], 1)
          else
            options = options_for(question)
            if type == "choice"
              row["choice_position"] = choice_position!(options, answer["choice"])
            else
              row["score"] = number!(answer["score"], options.size - 1)
            end
            row["confidence"] = number!(answer["confidence"], 1)
            row["probabilities"] = distribution(answer, options.size) do |entry|
              if type == "choice"
                choice_position!(options, entry["value"])
              else
                position = index!(entry["value"], options.size)
                raise Invalid unless entry["label"] == options[position].fetch("label")
                position
              end
            end
          end
          row
        end
      end

      # Recover names, values, and labels exclusively from the digest-matched
      # request. Display strings in a receipt may have been redacted identically.
      def restore(questions, answers)
        map_batch(questions, answers) do |question, answer, index|
          type = question.fetch("type")
          raise Invalid unless answer["type"] == type && index.eql?(answer["position"])
          row = { "type" => type }
          if type == "predicate"
            row["probability"] = number!(answer["probability"], 1)
          else
            options = options_for(question)
            if type == "choice"
              selected = index!(answer["choice_position"], options.size)
              row["choice"] = options[selected].fetch("value")
            else
              row["score"] = number!(answer["score"], options.size - 1)
            end
            row["confidence"] = number!(answer["confidence"], 1)
            pairs = distribution(answer, options.size) { |entry| entry["position"] }
            row["probabilities"] = pairs.map do |pair|
              position = pair.fetch("position")
              entry = if type == "choice"
                { "value" => options[position].fetch("value") }
              else
                { "value" => position, "label" => options[position].fetch("label") }
              end
              entry.merge("probability" => pair.fetch("probability"))
            end
          end
          [ question.fetch("name"), row ]
        end.to_h
      end

      def map_batch(questions, answers)
        raise Invalid unless answers.is_a?(Array) && answers.length == questions.length
        questions.each_with_index.map do |question, index|
          answer = answers[index]
          raise Invalid unless answer.is_a?(Hash)
          yield question, answer, index
        end
      end
      private_class_method :map_batch

      def options_for(question)
        case question.fetch("type")
        when "choice" then question.fetch("choices")
        when "score" then question.fetch("levels")
        else raise Invalid
        end
      end
      private_class_method :options_for

      def choice_position!(choices, value)
        choices.index { |choice| choice.fetch("value").eql?(value) } || raise(Invalid)
      end
      private_class_method :choice_position!

      def distribution(answer, count)
        entries = answer["probabilities"]
        raise Invalid unless entries.is_a?(Array) && entries.length <= count
        probabilities = {}
        entries.each do |entry|
          raise Invalid unless entry.is_a?(Hash)
          position = index!(yield(entry), count)
          raise Invalid if probabilities.key?(position)
          probabilities[position] = number!(entry["probability"], 1)
        end
        probabilities.sort.map { |position, probability| { "position" => position, "probability" => probability } }
      end
      private_class_method :distribution

      def index!(value, count)
        raise Invalid unless value.is_a?(Integer) && value.between?(0, count - 1)
        value
      end
      private_class_method :index!

      def number!(value, maximum)
        raise Invalid unless (value.is_a?(Integer) || value.is_a?(Float)) && value.finite? && value.between?(0, maximum)
        value
      end
      private_class_method :number!
    end
  end
end
