#!/usr/bin/env ruby

require "json"
require "shellwords"
require "strscan"
require "uri"

module Hive
  module Scripts
    module WorkflowPolicyHook
      NETWORK_CLIENTS = %w[curl wget].freeze

      # Both command boundaries and policy arguments come from this restricted
      # grammar. No expansion or shell execution takes place here.
      class BashCommandParser
        class ParseError < StandardError; end

        WORD_END = /[ \t;&]|\z/
        ASSIGNMENT = /[a-zA-Z_][a-zA-Z0-9_]*\+?=/
        PRINTF_MODIFIERS = /[-+ '#0-9.*hlLjztZ]*/
        RESERVED = %w(if then elif else fi time for in until while do done case esac coproc select function ! ]]).freeze

        def initialize(command)
          @source = StringScanner.new(command)
        end

        def parse
          # Bash can discard NUL or treat CTLESC and CTLNUL specially while lexing.
          unsupported! if @source.string.match?(/[\x00\x01\x7f]/)
          commands = []
          loop do
            @source.skip(/[ \t]+/)
            words = []
            until @source.eos? || @source.check(/[;&]/)
              word = read_word(executable: words.empty?)
              # Bare builtins can evaluate variable subscripts in -v arguments.
              case words.first
              when "printf"
                unsupported! if word.start_with?("-v")
                check_printf_format(word) if words.length == 1 || words == [ "printf", "--" ]
              when "test", "[" then unsupported! if word == "-v"
              end
              words << word
              @source.skip(/[ \t]+/)
            end
            unsupported! if words.empty?
            commands << words
            break if @source.eos?

            separator = @source.scan(/&&|;/) || unsupported!
            break if separator == ";" && @source.check(/[ \t]*\z/)
          end
          commands
        end

        private

        def check_printf_format(format)
          return unless format.match?(/%#{PRINTF_MODIFIERS}n/o)

          scanner = StringScanner.new(format)
          while scanner.skip_until(/%/)
            next if scanner.skip(/%/)
            scanner.skip(PRINTF_MODIFIERS)
            unsupported! if scanner.skip(/n/)
            next unless scanner.skip(/\(/)

            # A %(...)T conversion passes its entire balanced format to strftime.
            depth = 1
            until depth.zero?
              unsupported! unless scanner.skip_until(/[()]/)
              depth += scanner.matched == "(" ? 1 : -1
            end
            unsupported! unless scanner.skip(/T/)
          end
        end

        def read_word(executable:)
          assignment = @source.check(ASSIGNMENT)
          unsupported! if executable && assignment
          word = +""
          start = @source.pos
          quoted = false
          until @source.check(WORD_END)
            initial = @source.pos == start
            char = @source.getch
            case char
            when "'"
              quoted = true
              word << @source.scan(/[^']*/)
              invalid_quoting! unless @source.skip(/'/)
            when '"'
              quoted = true
              read_double_quoted(word)
            when "\\"
              quoted = true
              literal = @source.getch || invalid_quoting!
              unsupported! if literal == "\n" || literal == "\r"
              word << literal
            when "$"
              word << literal_dollar(double_quoted: false)
            else
              unsupported! if char == "#" && initial
              unsupported! if char == "~" && (initial || (assignment && word.end_with?("=", ":")))
              unsupported! if char == "[" && !@source.check(WORD_END)
              unsupported! if char.match?(/[`|<>(){}*?\n\r]/)
              word << char
            end
          end
          unsupported! if executable && !quoted && RESERVED.include?(word)
          word
        end

        def read_double_quoted(word)
          loop do
            char = @source.getch || invalid_quoting!
            case char
            when '"' then return
            when "`" then unsupported!
            when "$" then word << literal_dollar(double_quoted: true)
            when "\\"
              escaped = @source.getch || invalid_quoting!
              next if escaped == "\n"
              word << "\\" unless escaped.match?(/[$`"\\]/)
              word << escaped
            else
              word << char
            end
          end
        end

        def literal_dollar(double_quoted:)
          @source.skip(/(?:\\\n)+/) if double_quoted
          unsupported! if @source.check(/[a-zA-Z0-9_@*#?$!\-({\[]/)
          unsupported! if !double_quoted && @source.check(/['"]/)
          "$"
        end

        def unsupported!
          raise ParseError, "shell syntax is outside the declared command contract"
        end

        def invalid_quoting!
          raise ParseError, "shell command has invalid quoting"
        end
      end

      module_function

      def run(policy_path, input: $stdin, output: $stdout)
        decision, reason = begin
          policy = parse_json(File.binread(policy_path))
          input.binmode if input.respond_to?(:binmode)
          evaluate(policy, parse_json(input.read))
        rescue StandardError
          denied("managed workflow policy evaluation failed")
        end

        output.puts JSON.generate(
          "hookSpecificOutput" => {
            "hookEventName" => "PreToolUse",
            "permissionDecision" => decision,
            "permissionDecisionReason" => reason
          }
        )
      end

      def parse_json(bytes)
        text = bytes.dup.force_encoding(Encoding::UTF_8)
        raise EncodingError unless text.valid_encoding?

        JSON.parse(text)
      end
      private_class_method :parse_json

      def evaluate(policy, event)
        tool = event.fetch("tool_name", "")
        input = event.fetch("tool_input", {})
        return denied("tool is not declared by the managed workflow") unless policy.fetch("allowed_tools").include?(tool)

        denial = bash_denial(policy, input) if tool == "Bash"
        denial ||= web_fetch_denial(policy, input) if tool == "WebFetch"
        denial ||= path_denial(policy, tool, input)
        denial || [ "allow", "declared by managed workflow policy" ]
      end

      def bash_denial(policy, input)
        command = input.fetch("command", "")
        return denied("managed workflow policy evaluation failed") unless command.is_a?(String)

        BashCommandParser.new(command).parse.each do |actual|
          executable = actual.first
          resolved = policy.fetch("executables")[executable]
          return denied("shell executable is not approved") unless executable_approved?(executable, resolved)
          return denied("shell command is not declared by the managed workflow") unless command_declared?(policy, actual)
          return denied("shell network domain is not declared by the managed workflow") unless domains_declared?(policy, actual)
        end
        nil
      rescue BashCommandParser::ParseError => e
        denied(e.message)
      end

      def executable_approved?(executable, resolved)
        resolved && (executable == File.basename(executable) || File.expand_path(executable) == resolved)
      end

      def command_declared?(policy, actual)
        policy.fetch("commands").any? do |declaration|
          expected = Shellwords.shellsplit(declaration)
          prefix = expected.last == "*"
          expected.pop if prefix
          prefix ? actual.first(expected.length) == expected : actual == expected
        end
      end

      def domains_declared?(policy, arguments)
        hosts = arguments.filter_map do |argument|
          next unless argument.match?(%r{\Ahttps?://}i)

          URI.parse(argument).host.to_s.downcase
        rescue URI::InvalidURIError
          ""
        end
        if hosts.empty? && policy.fetch("domains").any? &&
           NETWORK_CLIENTS.include?(File.basename(arguments.first.to_s))
          return false
        end
        hosts.all? { |host| !host.empty? && domain_allowed?(policy, host) }
      end

      def web_fetch_denial(policy, input)
        host = URI.parse(input.fetch("url", "").to_s).host.to_s.downcase
        return if domain_allowed?(policy, host)

        denied("network domain is not declared by the managed workflow")
      rescue URI::InvalidURIError
        denied("network domain is not declared by the managed workflow")
      end

      def domain_allowed?(policy, host)
        policy.fetch("domains").any? do |entry|
          normalized = entry.delete_prefix("*.")
          host == normalized || (entry.start_with?("*.") && host.end_with?(".#{normalized}"))
        end
      end

      def path_denial(policy, tool, input)
        path = case tool
        when "NotebookEdit"
          input["notebook_path"]
        when "Read", "Write", "Edit", "MultiEdit"
          input["file_path"]
        when "LS", "Grep", "Glob"
          input["path"]
        else
          return
        end
        return denied("managed workflow tool path is missing") unless path.is_a?(String) && !path.empty?

        resolved = resolve_with_existing_ancestor(path)
        allowed = policy.fetch("directories").any? do |directory|
          resolved == directory || resolved.start_with?(directory + File::SEPARATOR)
        end
        denied("path is outside the managed workflow directory scope") unless allowed
      end

      def resolve_with_existing_ancestor(path)
        candidate = File.expand_path(path)
        suffix = []
        cursor = candidate
        until File.exist?(cursor) || File.symlink?(cursor) || cursor == File.dirname(cursor)
          suffix.unshift(File.basename(cursor))
          cursor = File.dirname(cursor)
        end
        File.join(File.realpath(cursor), *suffix)
      rescue Errno::ENOENT, Errno::EACCES
        candidate
      end

      def denied(reason)
        [ "deny", reason ]
      end
    end
  end
end
