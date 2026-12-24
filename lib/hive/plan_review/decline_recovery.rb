require "digest"
require "hive/plan_review"
require "hive/secret_patterns"

module Hive
  module PlanReview
    module DeclineRecovery
      module_function

      def conflict(review)
        return unless review && review["state"] == "blocked"

        Array(review["blockers"]).find do |blocker|
          blocker.is_a?(Hash) && blocker["reason"] == "decline_alternative_conflict"
        end
      end

      def required_action(decision_id, command)
        "Add `Replace #{decision_id}: <replacement>` as inline feedback in plan.md, then run `#{command}`."
      end

      # Read the operator's input before giving plan.md to the planner.
      # Only a single nonblank replacement naming the conflicted receipt
      # can supersede it for this linked generation.
      def replacement(record, blocker, plan_path, max_bytes:)
        fingerprint = blocker.fetch("finding_fingerprint")
        decision = record["decisions"].find do |entry|
          entry["action"] == "decline_finding" && entry["target_fingerprint"] == fingerprint
        end
        raise InvalidRecord, "plan review conflict lacks a declined decision" unless decision

        decision_id = decision.fetch("decision_id")
        bytes = File.open(plan_path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          raise InvalidPlan, "plan feedback requires a regular plan.md" unless file.stat.file?
          file.read(max_bytes + 1).to_s
        end
        raise InvalidPlan, "plan feedback exceeds the size limit" if bytes.bytesize > max_bytes
        bytes.force_encoding(Encoding::UTF_8)
        raise InvalidPlan, "plan feedback must be valid UTF-8" unless bytes.valid_encoding?

        pattern = /\A[ \t]*(?:[-*][ \t]+)?Replace #{Regexp.escape(decision_id)}:[ \t]*(.*)\z/
        matches = bytes.each_line.filter_map { |line| pattern.match(line.chomp)&.[](1)&.strip }
        return unless matches.one? && !matches.first.empty? && matches.first != "<replacement>"

        {
          "prior_review_id" => record.review_id, "decision_id" => decision_id,
          "replacement" => Hive::SecretPatterns.redact(matches.first),
          "source" => "plan.md", "feedback_plan_digest" => Digest::SHA256.hexdigest(bytes)
        }
      rescue Errno::ENOENT
        nil
      end
    end
  end
end
