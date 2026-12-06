require "json"
require "digest"
require "hive/atomic_file"
require "hive/findings"
require "hive/review_escalations"
require "hive/stages/review/suppression"

module Hive
  module Stages
    module Review
      # The controller records original findings before triage can rewrite
      # them. A bound answer names one finding on one pass. Neither a checkbox
      # nor an answer supplied by the triage agent authorizes its repair.
      class UnrunHigh
        def self.path(ctx)
          File.join(ctx.task_folder, "reviews", format("unrun-high-%02d.json", ctx.pass))
        end

        def self.anchors(ctx)
          (Dir.glob(File.join(ctx.task_folder, "reviews", "unrun-high-*.json")) + [ path(ctx) ]).uniq
        end

        def self.load(ctx)
          registry = File.open(path(ctx), File::RDONLY | File::NOFOLLOW) { |file| JSON.parse(file.read) }
          new(ctx, registry)
        rescue Errno::ENOENT
          nil
        end

        def self.capture(ctx, head:)
          records = Triage.discover_reviewer_files(ctx).flat_map do |path|
            name = File.basename(path)
            doc = Hive::Findings::Document.new(path)
            doc.findings.map do |finding|
              line = doc.lines.fetch(finding.line_index)
              text = line[Hive::Findings::FINDING_RE, 3]
              {
                "source" => name, "slot" => finding.id, "severity" => finding.severity,
                "text" => text,
                "id" => Digest::SHA256.hexdigest(JSON.generate([ ctx.pass, name, finding.id, finding.severity, text ]))
              }
            end
          end
          previous = load(ctx)
          # A failed triage may already have edited a reused reviewer's file.
          # Keep its unsettled requirements across retries at this commit.
          if previous && previous.registry["head"] == head && !previous.registry["bindings"]
            records = (previous.registry.fetch("findings") + records).uniq { |row| row.fetch("id") }
          end
          guard = new(ctx, { "head" => head, "findings" => records })
          unless guard.required.any?
            File.unlink(path(ctx)) if previous
            return
          end
          guard.persist!
          guard
        end

        attr_reader :registry, :required

        def initialize(ctx, registry)
          @ctx = ctx
          @registry = registry
          @required = registry.fetch("findings").select do |row|
            row.fetch("severity") == "high" && row.fetch("text").match?(/\[unrun\]/i)
          end
        end

        def persist!
          Hive::AtomicFile.write(self.class.path(@ctx), JSON.generate(registry) + "\n", mode: 0o600)
        end

        def reconcile!
          # Re-run when recovering an interruption between the two writes.
          # Before binding, every answer attached to an unrun High is untrusted.
          restrict_checked_findings!
          path = Triage.escalations_path(@ctx)
          text = File.exist?(path) ? File.read(path) : "# Escalations for pass #{@ctx.pass}\n"
          lines = text.lines
          starts = lines.each_index.select { |index| Hive::ReviewEscalations::QUESTION.match?(lines[index]) }
          blocks = starts.each_with_index.map { |start, i| lines[start...(starts[i + 1] || lines.size)] }
          preamble = lines.take(starts.first || lines.size).join
          used = {}
          number = blocks.map { |block| question_number(block) }.max || 0
          bindings = {}
          required.each do |row|
            index = blocks.each_index.find do |i|
              !used[i] && question_matches?(blocks[i], row) &&
                blocks.count { |other| question_number(other) == question_number(blocks[i]) } == 1
            end
            if index
              block = blocks.fetch(index)
              num = question_number(block)
              body = block.take_while { |line| !answer_heading?(line, num) }.join.rstrip
            else
              index = blocks.size
              num = number += 1
              body = "### Q#{num}. How should Hive handle this unrun High finding?\nSource: #{row.fetch('source')}"
            end
            original = row.fetch("text")
            body += "\nFinding: #{original}" unless body.lines.any? { |line| line.chomp == "Finding: #{original}" }
            body = body.lines.reject { |line| line.start_with?("Finding ID: ") }.join.rstrip
            body += "\nFinding ID: #{row.fetch('id')}\n"
            blocks[index] = [ body, "### A#{num}.\n\n" ]
            used[index] = true
            bindings[row.fetch("id")] = Digest::SHA256.hexdigest(body)
          end
          Hive::AtomicFile.write(path, ([ preamble ] + blocks.map(&:join)).map(&:rstrip).join("\n\n") + "\n")
          registry["bindings"] = bindings
          persist!
        end

        def resume!
          if registry.key?("bindings")
            restrict_checked_findings!
          else
            reconcile!
          end
        end

        def pending_count
          questions = Hive::ReviewEscalations.questions(Triage.escalations_path(@ctx))
          required.count do |row|
            digest = registry.fetch("bindings").fetch(row.fetch("id"))
            matches = questions.select do |question|
              original = "### Q#{question[:number]}. #{question[:question]}\n#{question[:body]}"
              Digest::SHA256.hexdigest(original) == digest
            end
            !matches.one? || questions.count { |q| q[:number] == matches.first[:number] } != 1 ||
              !Hive::ReviewEscalations.answered?(matches.first)
          end
        end

        private

        def question_number(block)
          Hive::ReviewEscalations::QUESTION.match(block.first)[1].to_i
        end

        def answer_heading?(line, num)
          (match = Hive::ReviewEscalations::ANSWER.match(line)) && match[1].to_i == num
        end

        def question_matches?(block, row)
          body = block.take_while { |line| !answer_heading?(line, question_number(block)) }
          source = body.find { |line| line.start_with?("Source: ") }&.delete_prefix("Source: ")&.strip
          return false unless source&.delete("`") == row.fetch("source")

          finding = body.find { |line| line.start_with?("Finding: ") }&.delete_prefix("Finding: ")
          return false unless finding

          original = normalize(row.fetch("text"))
          summary = normalize(finding)
          summary == original || (summary == Suppression.title_region(original) &&
            required.count { |r| r["source"] == source && Suppression.title_region(normalize(r["text"])) == summary } == 1)
        end

        def normalize(text)
          Suppression.clean_finding_text(text).gsub(/\[unrun\]/i, "").strip
        end

        def restrict_checked_findings!
          safe = registry.fetch("findings") - required
          Triage.discover_reviewer_files(@ctx).each do |path|
            doc = Hive::Findings::Document.new(path)
            allowed = safe.select { |row| row.fetch("source") == File.basename(path) }
            changed = false
            doc.findings.each do |finding|
              next unless finding.accepted

              line = doc.lines.fetch(finding.line_index)
              # Triage owns dispositions. Preserve any checked original
              # unrelated finding. A rewrite or merge with no such identity
              # cannot carry new instructions into the fix prompt.
              next if allowed.any? { |row| row["severity"] == finding.severity && normalize(line) == normalize(row["text"]) }

              doc.lines[finding.line_index] = line.sub(/\[[xX]\]/, "[ ]")
              changed = true
            end
            Hive::AtomicFile.write(path, doc.lines.join) if changed
          end
        end
      end
    end
  end
end
