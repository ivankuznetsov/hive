require "json"
require "time"
require "fileutils"

module Hive
  module Babysitter
    module Events
      ACTIONS = %w[
        list-prs
        noop
        skipped
        agent-fix
        rebase
        force-push
        pr-comment
        label-apply
        label-remove
        give-up
        dry_run
        sweep-eval
        sweep-llm
        sweep-card
        sweep-close-propose
        sweep-close
      ].freeze

      OUTCOMES = %w[
        success
        failure
        unchanged
        conflict
        timeout
        budget_exhausted
        limits_reached
        provider_error
        model_unsupported
        gh-error
        already-green
        label_ignored
        draft_pr
        pipeline_owned
        fork_pr
        ci_blocked
        dry_run
        shutdown
        ready_to_merge
        needs_polish
        superseded
        needs_redesign
        unsafe_dep
        stale_wait
        close_blocked
      ].freeze

      module_function

      def emit(project:, pr: nil, action:, outcome:, duration_ms: nil, **attrs)
        action = action.to_s
        outcome = outcome.to_s
        raise ArgumentError, "unknown babysitter action #{action.inspect}" unless ACTIONS.include?(action)
        raise ArgumentError, "unknown babysitter outcome #{outcome.inspect}" unless OUTCOMES.include?(outcome)

        record = {
          "ts" => Time.now.utc.iso8601,
          "stage" => "babysitter",
          "project" => project.fetch("name"),
          "pr" => pr,
          "action" => action,
          "outcome" => outcome,
          "duration_ms" => duration_ms
        }.merge(attrs.transform_keys(&:to_s)).compact

        path = File.join(project.fetch("hive_state_path"), "babysitter", "events.jsonl")
        FileUtils.mkdir_p(File.dirname(path))
        File.open(path, File::WRONLY | File::APPEND | File::CREAT, 0o644, encoding: "UTF-8") do |file|
          file.syswrite("#{JSON.generate(record)}\n")
        end
        record
      end
    end
  end
end
