require "digest"
require "time"
require "hive/gh"
require "hive/secret_patterns"

module Hive
  module Babysitter
    # Pure GFM renderer and parser for the single, in-place PR status card
    # shared by babysitter repair and sweep passes. All dynamic strings are
    # secret-redacted, HTML-comment/fence neutralized, and hard-capped in bytes.
    module CommentCard
      STATUS_MARKER = "<!-- hive-babysitter:status v=1 -->".freeze
      META_REGEX = /<!--\s*hive-babysitter:meta\s+(?<attrs>[^\r\n>]+?)\s*-->/
      LEGACY_GIVE_UP_REGEX = /<!--\s*hive-babysitter:give-up:(?<ts>[^\s>]+)\s*-->/

      MAX_TAIL_BYTES = 2 * 1024
      MAX_FIELD_BYTES = 500
      MAX_BODY_BYTES = 16 * 1024
      TRUNCATION_NOTICE = "...[truncated]".freeze

      VERDICT_ICONS = {
        "READY_TO_MERGE" => "\u{1F7E2}",
        "NEEDS_POLISH" => "\u{1F534}",
        "UNSAFE_DEP" => "\u{1F7E0}",
        "NEEDS_REDESIGN" => "\u{1F7E0}",
        "SUPERSEDED" => "\u{1F7E1}",
        "STALE_WAIT" => "\u{1F7E1}",
        "CLOSED" => "\u26AB"
      }.freeze

      PASSING_CONCLUSIONS = %w[SUCCESS NEUTRAL SKIPPED].freeze
      FAILING_STATUS_STATES = %w[FAILURE ERROR].freeze
      PENDING_STATUSES = %w[QUEUED PENDING IN_PROGRESS].freeze
      PENDING_STATES = %w[PENDING EXPECTED].freeze

      module_function

      def babysitter_card?(body)
        body.to_s.each_line.any? { |line| line.strip == STATUS_MARKER }
      end

      def legacy_give_up_comment?(body)
        body.to_s.match?(LEGACY_GIVE_UP_REGEX)
      end

      def parse_meta(body)
        matches = body.to_s.scan(META_REGEX)
        return nil if matches.empty?

        attrs = matches.last.first.to_s.scan(/(?:\A|\s)([a-z_]+)=([^\s]+)/).to_h
        attrs.empty? ? nil : attrs
      end

      def same_state?(existing_body, new_body)
        return false unless babysitter_card?(existing_body) && babysitter_card?(new_body)

        old_meta = parse_meta(existing_body)
        new_meta = parse_meta(new_body)
        return false unless old_meta && new_meta

        %w[head verdict content_hash].all? do |key|
          !old_meta[key].to_s.empty? && old_meta[key] == new_meta[key]
        end
      end

      def resolved_card?(body)
        babysitter_card?(body) && parse_meta(body)&.dig("verdict") == "READY_TO_MERGE"
      end

      def repair_card?(body)
        babysitter_card?(body) && parse_meta(body)&.dig("mode") == "repair"
      end

      def rebase_conflict_for_head?(body, head_sha)
        head = normalize_head(head_sha)
        return false if head == "unknown" || !babysitter_card?(body)

        meta = parse_meta(body)
        return false unless meta

        meta["mode"] == "repair" &&
          meta["verdict"] == "NEEDS_POLISH" &&
          meta["head"] == head &&
          body.to_s.include?("| **Repair outcome** | `rebase_conflict` |")
      end

      def render_sweep(verdict:, headline:, summary:, rows:, next_action:, head_sha:,
                       details_summary: nil, details_body: nil, details_code: nil, now: Time.now.utc)
        render(
          verdict: verdict,
          mode: "sweep",
          headline: headline,
          summary: summary,
          rows: rows,
          next_action: next_action,
          head_sha: head_sha,
          details_summary: details_summary,
          details_body: details_body,
          details_code: details_code,
          now: now
        )
      end

      def render_closed(pr:, verdict:, head_sha:, proof: nil, proposed_at: nil,
                        proposal_wait_hours: 24, details_lines: [], now: Time.now.utc)
        closed_verdict = sanitize_token(verdict.to_s.upcase, fallback: "SUPERSEDED")
        base_ref = inline_code((pr && pr["baseRefName"]) || "main")
        head_token = normalize_head(head_sha)
        proof_summary = format_proof_summary(proof, base_ref: base_ref, head_sha: head_token)
        wait_hours = proposal_wait_hours.to_i

        summary = "Closed automatically as `#{closed_verdict}` after the #{wait_hours}h proposal wait " \
                  "with zero intervening human activity. #{proof_summary}"

        rows = [
          [ "**Close verdict**", "`#{closed_verdict}`", "Closed automatically without deleting branch" ],
          [ "**Commit proof**", proof_kind_label(proof), proof_summary ],
          [ "**Branch**", "Preserved", "Head `#{short_head(head_token)}` retained for 1-click GitHub Reopen" ]
        ]

        evidence = format_proof_lines(proof, base_ref: base_ref, head_sha: head_token)
        evidence << "**Proposal timestamp:** `#{inline_code(proposed_at)}`" unless proposed_at.to_s.strip.empty?
        evidence << "**Closed at:** `#{now.utc.iso8601}`"
        evidence << "**Branch deletion:** Never (`--delete-branch` is never passed)."
        Array(details_lines).each do |line|
          cleaned = line.to_s.strip
          evidence << cleaned unless cleaned.empty?
        end

        render(
          verdict: "CLOSED",
          mode: "sweep",
          headline: "Closed (#{closed_verdict})",
          heading: "### \u26AB Closed (#{closed_verdict}) \u00b7 Hive Babysitter",
          summary: summary,
          rows: rows,
          next_action: "No action required. The head branch was preserved; use GitHub's Reopen button to restore this PR in one click.",
          head_sha: head_token,
          details_summary: "Auto-close verification & commit proof",
          details_body: evidence.map { |line| "- #{line}" }.join("\n"),
          now: now
        )
      end

      def proof_kind_label(proof)
        return "Non-deterministic (policy-allowed)" unless proof.is_a?(Hash) && !proof[:kind].to_s.empty?

        "`#{inline_code(proof[:kind])}`"
      end

      def format_proof_summary(proof, base_ref:, head_sha:)
        return "Policy-allowed close on head `#{short_head(head_sha)}`." unless proof.is_a?(Hash)

        case proof[:kind].to_s
        when "hive_archive"
          "Hive task `#{inline_code(proof[:slug])}` archived in `#{inline_code(proof[:stage])}` (`#{inline_code(proof[:reason])}`)."
        when "git_ancestor"
          "Head `#{short_head(proof[:head_commit])}` is an ancestor of `#{base_ref}` (`#{short_head(proof[:base_commit])}`)."
        when "git_cherry"
          "All #{proof[:matched_commits]} commit(s) from `#{short_head(proof[:head_commit])}` already on " \
            "`#{base_ref}` (`#{short_head(proof[:base_commit])}`, tree `#{short_head(proof[:tree_oid])}`)."
        when "git_merge_tree"
          "Merging `#{short_head(proof[:head_commit])}` into `#{base_ref}` (`#{short_head(proof[:base_commit])}`) " \
            "matched `#{base_ref}^{tree}` (`#{short_head(proof[:tree_oid])}`)."
        else
          "Verified on head `#{short_head(head_sha)}`."
        end
      end

      def format_proof_lines(proof, base_ref:, head_sha:)
        return [ "**Head commit:** `#{head_sha}` (no deterministic git/archive proof required by config)." ] unless proof.is_a?(Hash)

        lines = [ "**Proof kind:** `#{inline_code(proof[:kind])}`" ]
        lines << "**Head commit:** `#{normalize_head(proof[:head_commit] || head_sha)}`"
        lines << "**Base commit (`#{base_ref}`):** `#{normalize_head(proof[:base_commit])}`" if proof[:base_commit]
        lines << "**Merged tree OID:** `#{normalize_head(proof[:tree_oid])}`" if proof[:tree_oid]
        lines << "**Matched commits (`git cherry`):** #{proof[:matched_commits]}" if proof[:matched_commits]
        if proof[:kind].to_s == "hive_archive"
          lines << "**Archive receipt:** `.hive-state/stages/#{inline_code(proof[:stage])}/#{inline_code(proof[:slug])}` (`#{inline_code(proof[:reason])}`)"
        end
        lines
      end

      def render_repair_escalation(outcome:, result:, pr:, status:, context: nil,
                                   label_applied: true, budget_minutes: nil, now: Time.now.utc)
        head_sha = extract_head_sha(pr, status)
        checks = summarize_checks(status && status["statusCheckRollup"])
        outcome_label = sanitize_token(outcome, fallback: "failure")
        label_note = label_applied ? "label `babysitter/needs-human`" : "label apply failed"
        head_ref = inline_code(pr["headRefName"] || "PR branch")

        rows = [
          [ "**Mergeability**", mergeability_state(status, pr), divergence_detail(pr, context) ],
          [ "**CI checks**", checks[:state], checks[:detail] ],
          [ "**Repair outcome**", "`#{outcome_label}`", "Head `#{short_head(head_sha)}` \u00b7 #{label_note}" ]
        ]

        details_lines = []
        error_text = bounded_line(result[:error_message], MAX_FIELD_BYTES)
        details_lines << "**Error:** `#{inline_code(error_text)}`" unless error_text.empty?
        failing_line = failing_jobs_line(context)
        details_lines << "**Failing jobs:** #{failing_line}" if failing_line

        tail_source = result[:final_message] || result[:error_message] || "agent exited without a final message"
        tail = clip_tail(tail_source, MAX_TAIL_BYTES)

        render(
          verdict: "NEEDS_POLISH",
          mode: "repair",
          headline: outcome.to_sym == :model_unsupported ? "Repair model unsupported" : "Automatic repair stopped",
          summary: escalation_summary(outcome.to_sym, checks: checks, budget_minutes: budget_minutes),
          rows: rows,
          next_action: escalation_next_action(outcome.to_sym, head_ref: head_ref),
          head_sha: head_sha,
          details_summary: "Failure diagnostics (classified error & redacted tail)",
          details_body: details_lines.join("\n"),
          details_code: tail,
          now: now
        )
      end

      def render_fork_pr(pr:, status:, label_applied: true, now: Time.now.utc)
        head_sha = extract_head_sha(pr, status)
        checks = summarize_checks(status && status["statusCheckRollup"])
        base_ref = inline_code(pr["baseRefName"] || "base")
        head_ref = inline_code(pr["headRefName"] || "fork branch")
        label_note = label_applied ? "label `babysitter/needs-human`" : "label apply failed"

        render(
          verdict: "NEEDS_POLISH",
          mode: "repair",
          headline: "Fork PR requires contributor update",
          summary: "This PR originates from a fork repository; Hive Babysitter cannot push repair commits or rebases to cross-repository branches.",
          rows: [
            [ "**Mergeability**", mergeability_state(status, pr), "Base `#{base_ref}`" ],
            [ "**CI checks**", checks[:state], checks[:detail] ],
            [ "**Repair outcome**", "`fork_pr`", "Head `#{short_head(head_sha)}` \u00b7 #{label_note}" ]
          ],
          next_action: "Update fork branch `#{head_ref}` directly to fix failing checks or rebase onto `#{base_ref}`, " \
                       "then remove `babysitter/needs-human`.",
          head_sha: head_sha,
          now: now
        )
      end

      def render_rebase_conflict(pr:, status:, rebase_result: nil, now: Time.now.utc)
        head_sha = extract_head_sha(pr, status)
        checks = summarize_checks(status && status["statusCheckRollup"])
        base_ref = inline_code(pr["baseRefName"] || "base")
        head_ref = inline_code(pr["headRefName"] || "PR branch")
        raw_output = [ rebase_result&.stderr, rebase_result&.stdout ].map { |part| part.to_s.strip }.reject(&:empty?).join("\n")

        render(
          verdict: "NEEDS_POLISH",
          mode: "repair",
          headline: "Auto-rebase hit merge conflicts",
          summary: "Checks passed, but `#{head_ref}` is behind `#{base_ref}` and automatic rebase hit merge conflicts. " \
                   "Rebase was aborted; no commits were pushed.",
          rows: [
            [ "**Mergeability**", mergeability_state(status, pr), "Behind `#{base_ref}`" ],
            [ "**CI checks**", checks[:state], checks[:detail] ],
            [ "**Repair outcome**", "`rebase_conflict`", "Head `#{short_head(head_sha)}` unchanged \u00b7 aborted cleanly" ]
          ],
          next_action: "Rebase `#{head_ref}` onto `#{base_ref}` locally, resolve conflicts, and push the updated branch " \
                       "(a new commit re-triggers evaluation).",
          head_sha: head_sha,
          details_summary: raw_output.empty? ? nil : "Rebase conflict output (redacted tail)",
          details_code: raw_output.empty? ? nil : clip_tail(raw_output, MAX_TAIL_BYTES),
          now: now
        )
      end

      def render_resolved(pr:, status:, mode: "repair", now: Time.now.utc)
        head_sha = extract_head_sha(pr, status)
        checks = summarize_checks(status && status["statusCheckRollup"])
        base_ref = inline_code(pr["baseRefName"] || "base")

        render(
          verdict: "READY_TO_MERGE",
          mode: mode,
          headline: "Checks green & up to date",
          summary: "All checks passed on `#{short_head(head_sha)}` and the branch is cleanly mergeable onto `#{base_ref}`.",
          rows: [
            [ "**Mergeability**", mergeability_state(status, pr), "Up to date with `#{base_ref}`" ],
            [ "**CI checks**", checks[:state], checks[:detail] ],
            [ "**Status**", "Resolved", "Head `#{short_head(head_sha)}` \u00b7 no active repair blockers" ]
          ],
          next_action: "Ready for maintainer review and merge.",
          head_sha: head_sha,
          now: now
        )
      end

      def render(verdict:, headline:, summary:, rows:, next_action:, head_sha:,
                 mode: "repair", details_summary: nil, details_body: nil, details_code: nil,
                 heading: nil, now: Time.now.utc)
        utc = now.utc
        verdict_token = sanitize_token(verdict.to_s.upcase, fallback: "NEEDS_POLISH")
        mode_token = %w[repair sweep].include?(mode.to_s) ? mode.to_s : "repair"
        head_token = normalize_head(head_sha)
        icon = VERDICT_ICONS.fetch(verdict_token, "\u26AA")

        core = build_core(
          icon: icon,
          verdict: verdict_token,
          headline: bounded_line(headline, MAX_FIELD_BYTES),
          heading: heading && bounded_line(heading, MAX_FIELD_BYTES),
          summary: bounded_line(summary, MAX_FIELD_BYTES),
          rows: rows,
          next_action: bounded_line(next_action, MAX_FIELD_BYTES)
        )
        details = build_details(
          summary: details_summary,
          body: details_body,
          code: details_code
        )

        footer = "<sub>Hive Babysitter \u00b7 #{mode_token} pass \u00b7 head `#{short_head(head_token)}` \u00b7 " \
                 "updated #{utc.strftime('%Y-%m-%d %H:%M UTC')}</sub>"
        meta_stub = meta_comment(
          head: head_token,
          verdict: verdict_token,
          mode: mode_token,
          content_hash: "0" * 12,
          updated_at: utc.iso8601
        )

        core, details = enforce_body_budget(
          core: core,
          details: details,
          overhead_bytes: STATUS_MARKER.bytesize + footer.bytesize + meta_stub.bytesize + 8
        )

        visible_parts = [ STATUS_MARKER, core, details ].compact
        canonical = [ *visible_parts, mode_token, head_token ].join("\n\n")
        hash = Digest::SHA256.hexdigest(canonical)[0, 12]
        meta = meta_comment(
          head: head_token,
          verdict: verdict_token,
          mode: mode_token,
          content_hash: hash,
          updated_at: utc.iso8601
        )

        [ *visible_parts, "#{footer}\n#{meta}" ].join("\n\n")
      end

      def summarize_checks(rollup)
        entries = Array(rollup).select { |entry| entry.is_a?(Hash) }
        return { state: "\u26AA No checks", detail: "No check runs reported", failing_names: [] } if entries.empty?

        failed_names = []
        passed = 0
        pending = 0
        entries.each do |entry|
          conclusion = entry["conclusion"].to_s.upcase
          status = entry["status"].to_s.upcase
          state = entry["state"].to_s.upcase
          if Hive::Gh::FAILING_CHECK_CONCLUSIONS.include?(conclusion) ||
             status == "FAILURE" || FAILING_STATUS_STATES.include?(state)
            failed_names << (entry["name"] || entry["context"] || "unnamed check").to_s
          elsif PENDING_STATUSES.include?(status) || PENDING_STATES.include?(state)
            pending += 1
          elsif PASSING_CONCLUSIONS.include?(conclusion) || state == "SUCCESS"
            passed += 1
          end
        end

        if failed_names.any?
          parts = [ "\u{1F534} #{failed_names.size} failed" ]
          parts << "#{passed} passed" if passed.positive?
          parts << "#{pending} pending" if pending.positive?
          shown = failed_names.first(3).map { |name| "`#{inline_code(name)}`" }.join(", ")
          extra = failed_names.size > 3 ? " (+#{failed_names.size - 3} more)" : ""
          { state: parts.join(" \u00b7 "), detail: "#{shown}#{extra}", failing_names: failed_names }
        elsif pending.positive?
          parts = [ "\u{1F7E1} #{pending} pending" ]
          parts << "#{passed} passed" if passed.positive?
          { state: parts.join(" \u00b7 "), detail: "#{entries.size} total checks", failing_names: [] }
        elsif passed == entries.size
          { state: "\u{1F7E2} #{passed}/#{entries.size} passed", detail: "All reported checks green", failing_names: [] }
        else
          { state: "\u26AA #{passed}/#{entries.size} passed", detail: "#{passed} of #{entries.size} checks passed", failing_names: [] }
        end
      end

      def sanitize_untrusted(text)
        redacted = Hive::SecretPatterns.redact(text)
        redacted
          .gsub("<!--", "< !--")
          .gsub("-->", "-- >")
          .gsub(/`{3,}|~{3,}/) { |fence| fence.chars.join(" ") }
      end

      def inline_code(text)
        sanitize_untrusted(text).gsub(/[\r\n]+/, " ").gsub("`", "'").strip
      end

      def table_cell(text)
        sanitize_untrusted(text).gsub(/[\r\n]+/, " ").gsub("|", "\\|").strip
      end

      def escape_html_summary(text)
        sanitize_untrusted(text).gsub(/[\r\n]+/, " ")
          .gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").strip
      end

      def sanitize_details_prose(text)
        sanitize_untrusted(text).gsub(%r{</?details\b}i, "[details]")
      end

      def bounded_line(text, max_bytes)
        cleaned = sanitize_untrusted(text).gsub(/[\r\n]+/, " ").strip
        return cleaned if cleaned.bytesize <= max_bytes

        "#{cleaned.byteslice(0, max_bytes - 3).to_s.scrub('')}..."
      end

      def clip_tail(text, max_bytes)
        cleaned = sanitize_untrusted(text).strip
        return cleaned if cleaned.bytesize <= max_bytes

        elided = cleaned.bytesize - max_bytes
        tail = cleaned.byteslice(-max_bytes, max_bytes).to_s.scrub("")
        "...[truncated, #{elided} bytes elided]\n#{tail}"
      end

      def build_core(icon:, verdict:, headline:, summary:, rows:, next_action:, heading: nil)
        table_lines = [ "| Signal | State | Detail |", "|---|---|---|" ]
        Array(rows).each do |signal, state, detail|
          table_lines << "| #{table_cell(signal)} | #{table_cell(state)} | #{table_cell(detail)} |"
        end

        header_line = heading || "### #{icon} Hive Babysitter \u00b7 `#{verdict}` \u2014 #{headline}"
        [
          header_line,
          "> #{summary}",
          table_lines.join("\n"),
          "**Next action:** #{next_action}"
        ].join("\n\n")
      end

      def build_details(summary:, body:, code:)
        return nil if summary.to_s.strip.empty?

        inner = []
        prose = sanitize_details_prose(body).strip
        inner << prose unless prose.empty?
        fenced = sanitize_untrusted(code).strip
        inner << "```text\n#{fenced}\n```" unless fenced.empty?
        return nil if inner.empty?

        "<details>\n<summary>#{escape_html_summary(summary)}</summary>\n\n#{inner.join("\n\n")}\n\n</details>"
      end

      def enforce_body_budget(core:, details:, overhead_bytes:)
        budget = MAX_BODY_BYTES - overhead_bytes
        combined_size = core.bytesize + (details ? details.bytesize + 2 : 0)
        return [ core, details ] if combined_size <= budget

        if details
          details_budget = budget - core.bytesize - 2
          details = shrink_details(details, details_budget)
        end

        if core.bytesize > budget
          details = nil
          limit = [ budget - TRUNCATION_NOTICE.bytesize - 1, 0 ].max
          core = "#{core.byteslice(0, limit).to_s.scrub('')}\n#{TRUNCATION_NOTICE}"
        end

        [ core, details ]
      end

      def shrink_details(details, max_bytes)
        close_tag = "\n\n</details>"
        summary_end = details.index("</summary>")
        header = details[0..(summary_end + "</summary>".length - 1)]
        min_bytes = header.bytesize + close_tag.bytesize + TRUNCATION_NOTICE.bytesize + 16
        return nil if max_bytes < min_bytes

        content = details[(summary_end + "</summary>".length)..].to_s.sub(%r{\n*</details>\z}, "").strip
        available = max_bytes - header.bytesize - close_tag.bytesize - TRUNCATION_NOTICE.bytesize - 10
        clipped = content.byteslice(0, available).to_s.scrub("").rstrip.sub(/(?:\A|\n)`{3,}[^\n]*\z/, "").rstrip
        closing_extra = clipped.match?(/^`{3,}/) ? "\n#{TRUNCATION_NOTICE}\n```" : "\n#{TRUNCATION_NOTICE}"
        "#{header}\n\n#{clipped}#{closing_extra}#{close_tag}"
      end

      def meta_comment(head:, verdict:, mode:, content_hash:, updated_at:)
        "<!-- hive-babysitter:meta head=#{head} verdict=#{verdict} mode=#{mode} " \
          "content_hash=#{content_hash} updated_at=#{updated_at} -->"
      end

      def normalize_head(head_sha)
        sanitize_token(head_sha.to_s.downcase, fallback: "unknown")
      end

      def short_head(head_sha)
        head = normalize_head(head_sha)
        head == "unknown" ? "unknown" : head[0, 7]
      end

      def sanitize_token(value, fallback:)
        token = value.to_s.strip.gsub(/[^A-Za-z0-9._-]/, "")
        token.empty? ? fallback : token
      end

      def extract_head_sha(pr, status)
        (status && status["headRefOid"]) || (pr && pr["headRefOid"]) || "unknown"
      end

      def mergeability_state(status, pr)
        mergeable = (status && status["mergeable"]).to_s.strip
        mergeable = "UNKNOWN" if mergeable.empty?
        merge_state = (status && status["mergeStateStatus"]) || (pr && pr["mergeStateStatus"])
        merge_state = merge_state.to_s.strip
        merge_state.empty? ? "`#{inline_code(mergeable)}`" : "`#{inline_code(mergeable)}` (`#{inline_code(merge_state)}`)"
      end

      def divergence_detail(pr, context)
        base_ref = inline_code((pr && pr["baseRefName"]) || "base")
        if context && !context.behind.nil? && !context.ahead.nil?
          "`#{context.behind}` behind \u00b7 `#{context.ahead}` ahead of `#{base_ref}`"
        else
          "Base `#{base_ref}`"
        end
      end

      def failing_jobs_line(context)
        jobs = Array(context&.failing_jobs).select { |job| job.is_a?(Hash) }
        return nil if jobs.empty?

        jobs.first(5).map do |job|
          name = "`#{inline_code(job['name'] || 'unnamed job')}`"
          job_id = job["job_id"].to_s.strip
          job_id.empty? ? name : "#{name} (job `##{inline_code(job_id)}`)"
        end.join(", ")
      end

      def escalation_summary(outcome, checks:, budget_minutes:)
        failing_ref = checks[:failing_names].any? ? " (`#{inline_code(checks[:failing_names].first)}`)" : ""
        case outcome
        when :timeout
          limit_note = budget_minutes.to_i.positive? ? " after #{budget_minutes.to_i}m" : ""
          "Could not repair PR#{failing_ref} within budget (`timeout`#{limit_note}). No commits were pushed."
        when :budget_exhausted
          "Automatic repair stopped after exhausting its per-run budget (`budget_exhausted`)."
        when :model_unsupported
          "Configured babysitter model was refused by the provider (`model_unsupported`). Update `models.babysitter` or `babysitter.agent`."
        else
          "Automatic repair did not resolve this PR#{failing_ref} (`failure`). Human intervention is required."
        end
      end

      def escalation_next_action(outcome, head_ref:)
        if outcome == :model_unsupported
          "Update `models.babysitter` or `babysitter.agent` in `.hive-state/config.yml`, then remove `babysitter/needs-human` to retry."
        else
          "Inspect the failure diagnostics below, push a fix to `#{head_ref}`, and remove `babysitter/needs-human` " \
            "(a new commit re-triggers evaluation)."
        end
      end
    end
  end
end
