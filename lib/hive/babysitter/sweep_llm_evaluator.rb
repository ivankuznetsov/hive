require "fileutils"
require "json"
require "time"
require "tmpdir"
require "hive/agent_limit"
require "hive/agent_profile"
require "hive/agent_profiles"
require "hive/agent_support"
require "hive/artifact_firewall"
require "hive/atomic_file"
require "hive/babysitter/comment_card"
require "hive/babysitter/dry_run_env"
require "hive/babysitter/failure_classifier"
require "hive/babysitter/sweep_evaluator"
require "hive/config"
require "hive/gh"
require "hive/reviewers/synthetic_task"
require "hive/secret_patterns"
require "hive/stages/base"

module Hive
  module Babysitter
    # Optional, strictly read-only LLM PR sweep evaluator.
    #
    # Runs ONLY when `babysitter.sweep.llm_eval` is explicitly true (false by
    # default). ALWAYS enforces a hermetic read-only boundary (`DryRunEnv`,
    # `Hive::ArtifactFirewall::AgentCustody`, `user_supplied_tag`, native
    # read-only tool scoping where supported, `isolate_environment: true`,
    # `pin_git_config: false`, and closed JSON schema validation) — even when
    # `babysitter.sweep.dry_run` is false.
    #
    # Performs ZERO GitHub mutations and keeps all provider/quota/operational
    # errors strictly local.
    class SweepLlmEvaluator
      class SchemaError < StandardError; end

      SCHEMA_VERSION = 1
      ALLOWED_KEYS = %w[
        schema_version
        verdict
        confidence
        headline
        summary
        next_action
        findings
      ].freeze
      CONFIDENCE_VALUES = %w[low medium high].freeze
      MAX_FINDINGS = 10
      MAX_HEADLINE_BYTES = 200
      MAX_TEXT_BYTES = 500
      MAX_FINDING_BYTES = 400
      MAX_DIFF_BYTES = 32 * 1024
      MAX_BODY_BYTES = 8 * 1024
      MAX_JSON_BYTES = 64 * 1024
      MAX_SKIP_LOG_BYTES = 4 * 1024
      MAX_FILES_LISTED = 200
      LIMIT_HOLD_FILE = "agent-limit-hold.json".freeze
      TRANSIENT_HOLD_COOLDOWN_SEC = 300

      Outcome = Struct.new(
        :status,
        :verdict,
        :confidence,
        :headline,
        :summary,
        :next_action,
        :findings,
        :provider,
        :reason,
        :message,
        :skipped_commands,
        :tampered_labels,
        keyword_init: true
      ) do
        def ok?
          status == :ok
        end

        def provider_halted?
          %i[limits_reached provider_error held].include?(status)
        end
      end

      class << self
        def parse_response(raw_text)
          text = raw_text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("").strip
          raise SchemaError, "LLM returned empty response" if text.empty?
          raise SchemaError, "LLM response exceeds #{MAX_JSON_BYTES} bytes" if text.bytesize > MAX_JSON_BYTES

          doc = parse_strict_json(text)
          raise SchemaError, "LLM response must be a JSON object" unless doc.is_a?(Hash)

          unknown = doc.keys - ALLOWED_KEYS
          raise SchemaError, "LLM response contains unknown field(s): #{unknown.sort.join(', ')}" unless unknown.empty?

          missing = ALLOWED_KEYS - doc.keys
          raise SchemaError, "LLM response is missing required field(s): #{missing.sort.join(', ')}" unless missing.empty?

          unless doc["schema_version"].is_a?(Integer) && doc["schema_version"] == SCHEMA_VERSION
            raise SchemaError, "LLM response schema_version must be #{SCHEMA_VERSION}"
          end

          verdict = doc["verdict"]
          unless verdict.is_a?(String) && SweepEvaluator::VERDICTS.include?(verdict)
            raise SchemaError, "LLM response verdict #{verdict.inspect} is outside closed taxonomy"
          end

          confidence = doc["confidence"]
          unless confidence.is_a?(String) && CONFIDENCE_VALUES.include?(confidence)
            raise SchemaError, "LLM response confidence #{confidence.inspect} must be one of #{CONFIDENCE_VALUES.join(', ')}"
          end

          headline = validate_required_string(doc["headline"], field: "headline", max_bytes: MAX_HEADLINE_BYTES)
          summary = validate_required_string(doc["summary"], field: "summary", max_bytes: MAX_TEXT_BYTES)
          next_action = validate_required_string(doc["next_action"], field: "next_action", max_bytes: MAX_TEXT_BYTES)
          findings = validate_findings(doc["findings"])

          {
            verdict: verdict,
            confidence: confidence,
            headline: headline,
            summary: summary,
            next_action: next_action,
            findings: findings
          }
        end

        # Merges a verified read-only LLM review into the deterministic
        # `SweepEvaluator::Result`.
        #
        # Security invariants:
        # - LLM can ONLY raise verdict severity (higher precedence in VERDICTS)
        #   or add advisory evidence; it can NEVER downgrade deterministic
        #   blockers such as UNSAFE_DEP, SUPERSEDED, or NEEDS_POLISH.
        # - LLM can NEVER fabricate `deterministic_proof`. Only trusted Ruby
        #   git/archive proofs survive in `deterministic_proof`.
        def merge_result(deterministic_result:, llm_outcome:, sweep_cfg:)
          return deterministic_result unless llm_outcome&.ok?

          det_rank = SweepEvaluator::VERDICTS.index(deterministic_result.verdict) || SweepEvaluator::VERDICTS.length
          llm_rank = SweepEvaluator::VERDICTS.index(llm_outcome.verdict) || SweepEvaluator::VERDICTS.length
          upgraded = llm_rank < det_rank

          verdict = upgraded ? llm_outcome.verdict : deterministic_result.verdict
          headline = upgraded ? llm_outcome.headline : deterministic_result.headline
          detail = upgraded ? llm_outcome.summary : deterministic_result.detail
          next_action = upgraded ? llm_outcome.next_action : deterministic_result.next_action
          proof = verdict == "UNSAFE_DEP" ? nil : deterministic_result.deterministic_proof

          evidence = Array(deterministic_result.evidence).dup
          evidence << "**LLM review (read-only, #{llm_outcome.confidence} confidence, verdict `#{llm_outcome.verdict}`):** #{llm_outcome.summary}"
          Array(llm_outcome.findings).each do |finding|
            evidence << "**LLM finding:** #{finding}"
          end

          auto_close = sweep_cfg["auto_close"] || {}
          allowed = Array(auto_close["allowed_verdicts"])
          require_proof = auto_close["require_deterministic_proof"] != false
          close_eligible = verdict != "UNSAFE_DEP" &&
                           Hive::Config::BABYSITTER_SWEEP_CLOSEABLE_VERDICTS.include?(verdict) &&
                           allowed.include?(verdict) &&
                           (!require_proof || !proof.nil?)

          SweepEvaluator::Result.new(
            verdict: verdict,
            headline: headline,
            detail: detail,
            next_action: next_action,
            evidence: evidence,
            deterministic_proof: proof,
            sensitive_paths: deterministic_result.sensitive_paths,
            signals: deterministic_result.signals,
            close_eligible_verdict: close_eligible
          )
        end

        private

        def parse_strict_json(text)
          JSON.parse(text, allow_duplicate_key: false)
        rescue JSON::ParserError => original_error
          fenced = text.match(/\A(?<preamble>.*?)```json[ \t]*\r?\n(?<json>.*?)\r?\n```[ \t]*\z/m)
          raise SchemaError, "LLM response is not valid JSON: #{original_error.message}" unless fenced && !fenced[:preamble].include?("```")

          begin
            JSON.parse(fenced[:json], allow_duplicate_key: false)
          rescue JSON::ParserError => e
            raise SchemaError, "LLM response is not valid JSON: #{e.message}"
          end
        end

        def validate_required_string(value, field:, max_bytes:)
          raise SchemaError, "LLM response #{field} must be a non-empty string" unless value.is_a?(String)

          cleaned = Hive::SecretPatterns.redact(value).gsub(/[\r\n\0]+/, " ").strip
          raise SchemaError, "LLM response #{field} must be a non-empty string" if cleaned.empty?

          return cleaned if cleaned.bytesize <= max_bytes

          "#{cleaned.byteslice(0, max_bytes - 3).to_s.scrub('')}..."
        end

        def validate_findings(value)
          raise SchemaError, "LLM response findings must be an array of strings" unless value.is_a?(Array)
          raise SchemaError, "LLM response findings exceeds #{MAX_FINDINGS} entries" if value.length > MAX_FINDINGS

          value.map do |entry|
            validate_required_string(entry, field: "findings entry", max_bytes: MAX_FINDING_BYTES)
          end
        end
      end

      def initialize(project_entry:, cfg:, now: Time.now.utc, logger: nil)
        @project_entry = project_entry
        @repo_root = project_entry.fetch("path")
        @cfg = cfg || {}
        @sweep_cfg = Hive::Config.deep_merge(
          Hive::Config.deep_dup(Hive::Config::DEFAULTS.dig("babysitter", "sweep")),
          @cfg.dig("babysitter", "sweep") || {}
        )
        @now = now.utc
        @logger = logger
      end

      def evaluate(pr:, status:, changed_files:, deterministic_result:, correlation: nil,
                   admission_open: -> { true }, observe_only: false)
        profile = resolve_profile
        provider_name = profile.name.to_s
        return Outcome.new(status: :shutdown, provider: provider_name) unless admission_open?(admission_open)

        hold = active_provider_hold(provider_name)
        if hold
          return Outcome.new(
            status: :held,
            provider: provider_name,
            reason: hold["reason"] || hold["outcome"] || "provider_held",
            message: hold["message"]
          )
        end

        pr_number = pr.fetch("number").to_i
        task = synthetic_task(pr_number)
        sandbox_dir = Dir.mktmpdir("hive-babysitter-sweep-llm-pr-#{pr_number}-")
        File.chmod(0o700, sandbox_dir)

        context = build_prompt_context(
          pr: pr,
          status: status,
          changed_files: changed_files,
          deterministic_result: deterministic_result,
          correlation: correlation
        )
        input_path = write_readonly_input(sandbox_dir, context)
        manifest = build_custody_manifest(task: task, pr_number: pr_number, input_path: input_path)
        agent_custody = Hive::ArtifactFirewall::AgentCustody.new(manifest)
        prompt = render_prompt(context)

        spawn_result = nil
        skipped_commands = []
        # ALWAYS enforce DryRunEnv read-only PATH wrappers — even when sweep.dry_run: false.
        Hive::Babysitter::DryRunEnv.with_env(sandbox_dir) do
          return Outcome.new(status: :shutdown, provider: provider_name) unless admission_open?(admission_open)

          spawn_result = Hive::Stages::Base.spawn_agent(
            task,
            prompt: prompt,
            max_budget_usd: budget_usd,
            timeout_sec: timeout_sec,
            add_dirs: [ sandbox_dir ],
            cwd: sandbox_dir,
            log_label: "babysitter-sweep-pr-#{pr_number}",
            profile: profile,
            cfg: @cfg,
            **model_launch_arguments(profile),
            **read_only_security_kwargs(task, profile, sandbox_dir),
            status_mode: :exit_code_only,
            terminate_on_parent_signal: false,
            isolate_environment: true,
            agent_custody: agent_custody,
            mcp_scope: "babysitter",
            pin_git_config: false
          )
          skipped_commands = read_skip_log(sandbox_dir)
        end

        interpret_spawn_result(
          spawn_result: spawn_result,
          custody_report: agent_custody.report,
          provider_name: provider_name,
          skipped_commands: skipped_commands,
          observe_only: observe_only
        )
      rescue Hive::ArtifactFirewall::Error => e
        Outcome.new(
          status: :tampered,
          provider: provider_name,
          reason: "artifact_firewall_error",
          message: bounded_message(e.message),
          skipped_commands: skipped_commands || [],
          tampered_labels: []
        )
      rescue Hive::AgentError => e
        Outcome.new(
          status: :provider_error,
          provider: provider_name,
          reason: "agent_error",
          message: bounded_message(e.message),
          skipped_commands: skipped_commands || []
        )
      ensure
        FileUtils.rm_rf(sandbox_dir) if sandbox_dir
      end

      private

      def hive_state_path
        path = @project_entry["hive_state_path"].to_s
        path.empty? ? File.join(@repo_root, ".hive-state") : path
      end

      def admission_open?(predicate)
        predicate.call == true
      rescue StandardError
        false
      end

      def resolve_profile
        name = @sweep_cfg["agent"] || @cfg.dig("babysitter", "agent") || @cfg.dig("execute", "agent") || "claude"
        Hive::AgentProfiles.lookup(name, cfg: @cfg)
      end

      def model_launch_arguments(profile)
        repair_agent = (@cfg.dig("babysitter", "agent") || @cfg.dig("execute", "agent") || "claude").to_s
        return {} if @sweep_cfg["agent"] && @sweep_cfg["agent"].to_s != repair_agent

        Hive::Stages::Base.model_launch_arguments(
          @cfg, "babysitter", profile,
          current: Hive::Stages::Base.model_routing_current(@cfg["babysitter"])
        )
      end

      def read_only_security_kwargs(task, profile, sandbox_dir)
        if Hive::AgentSupport.supports?(profile, :Launch) ||
           Hive::AgentSupport.supports?(profile, :LaunchPolicy)
          scope = Hive::Stages::Base.stage_permission_scope(
            @cfg, "babysitter.sweep", task, profile,
            base_add_dirs: [ sandbox_dir ],
            explicit_permission_spec: "read-only"
          )
          return Hive::Stages::Base.tool_scope_kwargs(scope)
        end

        if profile.read_only_supported?
          return { permission_mode: Hive::AgentProfile::READ_ONLY_PERMISSION_MODE }
        end

        {}
      end

      def budget_usd
        (@sweep_cfg["budget_usd"] || 2).to_i
      end

      def timeout_sec
        (@sweep_cfg["budget_minutes"] || 5).to_i * 60
      end

      def synthetic_task(pr_number)
        folder = File.join(hive_state_path, "babysitter", "sweep-llm", "pr-#{pr_number}")
        FileUtils.mkdir_p(folder)
        state_file = File.join(folder, "task.md")
        File.write(state_file, "# Babysitter Sweep LLM PR #{pr_number}\n") unless File.exist?(state_file)
        Hive::Reviewers::SyntheticTask.new(
          folder: folder,
          state_file: state_file,
          log_dir: File.join(folder, "logs"),
          stage_name: "babysitter",
          project_root: @repo_root
        )
      end

      def write_readonly_input(sandbox_dir, context)
        path = File.join(sandbox_dir, "sweep-input.json")
        File.write(path, "#{JSON.pretty_generate(context)}\n")
        File.chmod(0o400, path)
        path
      end

      def build_custody_manifest(task:, pr_number:, input_path:)
        babysitter_dir = File.join(hive_state_path, "babysitter")
        anchors = Hive::ArtifactFirewall::ORCHESTRATOR_OWNED.to_h do |name|
          [ name, File.join(task.folder, name) ]
        end
        anchors["sweep-state.json"] = File.join(babysitter_dir, "sweep-state.json")
        anchors["events.jsonl"] = File.join(babysitter_dir, "events.jsonl")
        anchors["agent-limit-hold.json"] = File.join(babysitter_dir, LIMIT_HOLD_FILE)
        anchors["project-config.yml"] = File.join(hive_state_path, "config.yml")
        anchors["sweep-report.md"] = File.join(babysitter_dir, "sweep-reports", "pr-#{pr_number}.md")
        anchors["sweep-input.json"] = input_path

        Hive::ArtifactFirewall::Manifest.new(
          root: task.folder,
          protected_anchors: anchors,
          permitted_writable_roots: [],
          required_outputs: {}
        )
      end

      def build_prompt_context(pr:, status:, changed_files:, deterministic_result:, correlation:)
        signals = deterministic_result.signals
        {
          pr_number: pr.fetch("number").to_i,
          pr_url: sanitize_inline(pr["url"]),
          pr_title: sanitize_inline(pr["title"]),
          pr_body: sanitize_block(pr["body"], max_bytes: MAX_BODY_BYTES),
          author: sanitize_inline(signals[:author]),
          head_ref: sanitize_inline(pr["headRefName"]),
          head_sha: sanitize_inline(signals[:head_sha]),
          base_ref: sanitize_inline(signals[:base_ref]),
          is_draft: signals[:is_draft] == true,
          is_fork: signals[:is_fork] == true,
          mergeable: sanitize_inline(signals[:mergeable]),
          merge_state: sanitize_inline(signals[:merge_state]),
          review_decision: sanitize_inline(signals[:review_decision]),
          labels: Array(signals[:labels]).map { |l| sanitize_inline(l) }.join(", "),
          additions: signals[:additions].to_i,
          deletions: signals[:deletions].to_i,
          changed_files_count: signals[:changed_files_count].to_i,
          changed_files: Array(changed_files).first(MAX_FILES_LISTED).map { |path| sanitize_inline(path) },
          deterministic_verdict: deterministic_result.verdict,
          deterministic_headline: sanitize_inline(deterministic_result.headline),
          deterministic_detail: sanitize_inline(deterministic_result.detail),
          deterministic_evidence: Array(deterministic_result.evidence).map { |line| sanitize_inline(line) },
          correlation_summary: format_correlation(correlation),
          diff_preview: collect_diff_preview(pr: pr, status: status, signals: signals)
        }
      end

      def format_correlation(correlation)
        return "untracked" unless correlation&.tracked?

        "status=#{correlation.status} stage=#{correlation.stage} slug=#{correlation.slug} borrowed=#{correlation.borrowed_pr?}"
      end

      def collect_diff_preview(pr:, status:, signals:)
        head_sha = (status && status["headRefOid"]) || pr["headRefOid"]
        base_ref = signals[:base_ref].to_s
        diff = local_git_diff(base_ref: base_ref, head_sha: head_sha) ||
               gh_pr_diff(pr.fetch("number").to_i)
        return "(diff unavailable)" if diff.to_s.strip.empty?

        sanitize_block(diff, max_bytes: MAX_DIFF_BYTES)
      end

      def local_git_diff(base_ref:, head_sha:)
        return nil unless File.directory?(@repo_root)
        return nil unless SweepEvaluator::FULL_OID_RE.match?(head_sha.to_s) && !base_ref.empty?

        base_commit = [ "refs/remotes/origin/#{base_ref}", "refs/heads/#{base_ref}" ].find do |ref|
          _o, _e, st = Hive::Gh.capture3("git", "rev-parse", "--verify", "--quiet", "#{ref}^{commit}", chdir: @repo_root, cfg: @cfg)
          st.success?
        end
        return nil unless base_commit

        out, _err, status = Hive::Gh.capture3(
          "git", "diff", "--no-ext-diff", "--no-textconv", "#{base_commit}...#{head_sha}",
          chdir: @repo_root,
          cfg: @cfg,
          max_stdout_bytes: MAX_DIFF_BYTES * 2
        )
        status.success? ? out : nil
      rescue Hive::GhError
        nil
      end

      def gh_pr_diff(pr_number)
        out, _err, status = Hive::Gh.capture3(
          "gh", "pr", "diff", pr_number.to_s,
          chdir: @repo_root,
          cfg: @cfg,
          max_stdout_bytes: MAX_DIFF_BYTES * 2
        )
        status.success? ? out : nil
      rescue Hive::GhError
        nil
      end

      def render_prompt(context)
        bindings = Hive::Stages::Base::TemplateBindings.new(
          context.merge(user_supplied_tag: Hive::Stages::Base.user_supplied_tag)
        )
        Hive::Stages::Base.render("babysitter_sweep_eval_prompt.md.erb", bindings)
      end

      def read_skip_log(sandbox_dir)
        path = File.join(sandbox_dir, Hive::Babysitter::DryRunEnv::SKIP_LOG_BASENAME)
        return [] unless File.file?(path) && !File.symlink?(path)

        content = File.binread(path, MAX_SKIP_LOG_BYTES).to_s.dup.force_encoding(Encoding::UTF_8).scrub("")
        content.lines.map(&:strip).reject(&:empty?)
      rescue SystemCallError, IOError
        []
      end

      def interpret_spawn_result(spawn_result:, custody_report:, provider_name:, skipped_commands:, observe_only:)
        if custody_report&.tampered?
          detail = custody_report.restored? ? "tampered and restored" : "tampered; restore failed: #{custody_report.restore_diagnostic}"
          return Outcome.new(
            status: :tampered,
            provider: provider_name,
            reason: "artifact_custody_tampered",
            message: bounded_message("sweep LLM modified protected artifacts (#{custody_report.tampered_labels.join(', ')}): #{detail}"),
            skipped_commands: skipped_commands,
            tampered_labels: custody_report.tampered_labels
          )
        end

        if !custody_report && spawn_result.is_a?(Hash) && spawn_result[:status] == :ok
          return Outcome.new(
            status: :tampered,
            provider: provider_name,
            reason: "artifact_custody_missing",
            message: "sweep LLM artifact custody was not invoked",
            skipped_commands: skipped_commands,
            tampered_labels: []
          )
        end

        if FailureClassifier.model_unsupported?(spawn_result)
          return Outcome.new(
            status: :model_unsupported,
            provider: provider_name,
            reason: "model_unsupported",
            message: bounded_message(spawn_result[:error_message]),
            skipped_commands: skipped_commands
          )
        end

        classification = FailureClassifier.classify(spawn_result)
        if classification
          record_provider_hold(provider_name, spawn_result, classification) unless observe_only
          return Outcome.new(
            status: classification.outcome,
            provider: provider_name,
            reason: classification.reason,
            message: classification.message,
            skipped_commands: skipped_commands
          )
        end

        if spawn_result[:status] == :timeout || spawn_result[:timed_out]
          return Outcome.new(
            status: :timeout,
            provider: provider_name,
            reason: "timeout",
            message: bounded_message(spawn_result[:error_message] || "sweep LLM timed out"),
            skipped_commands: skipped_commands
          )
        end

        if budget_exhausted?(spawn_result)
          return Outcome.new(
            status: :budget_exhausted,
            provider: provider_name,
            reason: "budget_exhausted",
            message: bounded_message(spawn_result[:error_message] || "sweep LLM budget exhausted"),
            skipped_commands: skipped_commands
          )
        end

        unless spawn_result[:status] == :ok
          return Outcome.new(
            status: :failure,
            provider: provider_name,
            reason: spawn_result[:error_reason].to_s.empty? ? "agent_failed" : spawn_result[:error_reason].to_s,
            message: bounded_message(spawn_result[:error_message] || "sweep LLM exited with failure"),
            skipped_commands: skipped_commands
          )
        end

        parsed = self.class.parse_response(spawn_result[:final_message])
        Outcome.new(
          status: :ok,
          verdict: parsed.fetch(:verdict),
          confidence: parsed.fetch(:confidence),
          headline: parsed.fetch(:headline),
          summary: parsed.fetch(:summary),
          next_action: parsed.fetch(:next_action),
          findings: parsed.fetch(:findings),
          provider: provider_name,
          skipped_commands: skipped_commands
        )
      rescue SchemaError => e
        Outcome.new(
          status: :invalid_output,
          provider: provider_name,
          reason: "invalid_schema",
          message: bounded_message(e.message),
          skipped_commands: skipped_commands
        )
      end

      def budget_exhausted?(result)
        %i[budget_exceeded budget_exhausted].include?(result[:status]) ||
          %w[budget_exceeded budget_exhausted].include?(result[:reason].to_s) ||
          result[:failure_origin].to_s == "budget_exhausted"
      end

      def limit_hold_path
        File.join(hive_state_path, "babysitter", LIMIT_HOLD_FILE)
      end

      def limit_holds
        data = JSON.parse(File.read(limit_hold_path))
        data.is_a?(Hash) ? data : {}
      rescue Errno::ENOENT, JSON::ParserError
        {}
      end

      def active_provider_hold(provider)
        hold = limit_holds[provider]
        return nil unless hold.is_a?(Hash)

        if hold["outcome"] == "provider_error"
          return hold if @now < Time.iso8601(hold["hold_until"].to_s)
        else
          limited_at = Time.iso8601(hold["limited_at"].to_s)
          return hold unless Hive::AgentLimit.retry_due?(limited_at: limited_at, now: @now)
        end
        nil
      rescue ArgumentError
        nil
      end

      def record_provider_hold(provider, result, classification)
        holds = limit_holds
        if classification.outcome == :limits_reached
          holds[provider] = {
            "limited_at" => @now.iso8601,
            "retry_after" => result[:retry_at] || Hive::AgentLimit.retry_after(text: classification.retry_after_text),
            "outcome" => "limits_reached",
            "reason" => classification.reason,
            "message" => classification.message
          }.compact
        else
          hold_until = (@now + TRANSIENT_HOLD_COOLDOWN_SEC).iso8601
          holds[provider] = {
            "limited_at" => @now.iso8601,
            "hold_until" => hold_until,
            "retry_after" => hold_until,
            "outcome" => "provider_error",
            "reason" => classification.reason,
            "message" => classification.message
          }.compact
        end
        FileUtils.mkdir_p(File.dirname(limit_hold_path))
        Hive::AtomicFile.write(limit_hold_path, "#{JSON.pretty_generate(holds)}\n")
      end

      def sanitize_inline(value)
        utf8 = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("")
        Hive::SecretPatterns.redact(utf8).gsub(/[\r\n\0]+/, " ").strip
      end

      def sanitize_block(value, max_bytes:)
        utf8 = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("")
        redacted = Hive::SecretPatterns.redact(utf8).strip
        return redacted if redacted.bytesize <= max_bytes

        "#{redacted.byteslice(0, max_bytes).to_s.scrub('')}\n...[truncated]"
      end

      def bounded_message(text)
        text && Hive::SecretPatterns.redact(text.to_s).byteslice(0, MAX_TEXT_BYTES).to_s.scrub("")
      end
    end
  end
end
