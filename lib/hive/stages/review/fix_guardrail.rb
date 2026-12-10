require "open3"
require "digest"
require "set"
require "hive/secret_scanner"
require "hive/verify/path_resolver"
require "hive/stages/review/fix_guardrail/patterns"
require "hive/stages/review/guardrail_waivers"

module Hive
  module Stages
    module Review
      # Post-fix diff guardrail (ADR-020).
      #
      # After Phase 4 commits in the 6-review autonomous loop, scan the
      # new commits' diff for high-risk patterns. A :tripped result
      # short-circuits the loop with REVIEW_WAITING reason=fix_guardrail
      # and writes reviews/fix-guardrail-NN.md so the user inspects
      # before the loop continues. A :clean result lets the loop
      # proceed to the next Phase 2.
      #
      # Pattern set lives in lib/hive/stages/review/fix_guardrail/patterns.rb.
      # Per-project override via review.fix.guardrail.patterns_override.
      module FixGuardrail
        Result = Data.define(:status, :matches, :waived_matches)
        Match = Data.define(
          :pattern_name, :file, :line, :snippet, :severity, :match_sha256
        )
        module_function

        def run!(cfg:, ctx:, base_sha:, head_sha:)
          enabled = cfg.dig("review", "fix", "guardrail", "enabled")
          return Result.new(status: :skipped, matches: [], waived_matches: []) if enabled == false

          return Result.new(status: :clean, matches: [], waived_matches: []) if base_sha.nil? || head_sha.nil?
          return Result.new(status: :clean, matches: [], waived_matches: []) if base_sha == head_sha

          diff = capture_diff(ctx.worktree_path, base_sha, head_sha)
          return Result.new(status: :clean, matches: [], waived_matches: []) if diff.empty?

          patterns = resolve_patterns(cfg, source_root: ctx.worktree_path)
          waivers = resolve_waivers(cfg)
          found = scope_to_task_changes(ctx.worktree_path, ctx.default_branch, head_sha,
                                        scan_diff(diff, patterns), patterns, base: base_sha)
          matches, waived = found.partition do |match|
            !waivers.include?([ match.pattern_name, match.match_sha256 ])
          end

          if matches.empty?
            Result.new(status: :clean, matches: [], waived_matches: waived)
          else
            Result.new(status: :tripped, matches: matches, waived_matches: waived)
          end
        end

        # Capture the diff between two commits in the worktree. Returns
        # the raw `git diff` output (unified) so file-path scanning,
        # added-line scanning, and mode-change scanning can all share
        # one pass. `-c core.quotePath=false` so unicode paths are
        # emitted verbatim instead of as `"src/\303\251.rb"` octal-
        # escaped sequences (otherwise file_path patterns miss them).
        # On `git diff` failure, raise — we don't want to silently
        # short-circuit the guardrail to :clean and let a bad diff slip
        # through. The runner's top-level rescue maps the exception to
        # REVIEW_ERROR.
        def capture_diff(worktree_path, base, head)
          out, err, status = Open3.capture3("git", "-c", "core.quotePath=false",
                                            "-C", worktree_path,
                                            "diff", "--unified=0",
                                            "--src-prefix=a/", "--dst-prefix=b/",
                                            "#{base}..#{head}")
          unless status.success?
            raise Hive::AgentError,
                  "git diff failed in #{worktree_path}: #{err.to_s.strip}"
          end
          out
        end

        # `base..head` is a tree diff, so it over-reports in two shapes:
        # a base that is not an ancestor of head (a receipt head recorded
        # before a rebase) contributes its own changes in reverse, and a
        # head that merged the upstream default branch carries every
        # upstream change the merge brought in. Neither is fix content.
        #
        # Keep only matches that are also present in the task branch's
        # own diff against upstream (`merge-base(upstream, head)..head`),
        # i.e. content the branch itself carries. The scan stays a subset
        # filter over the real base..head matches, so anything the fix
        # introduced (including merge-resolution content) still trips.
        # Content-match keys include the matched text's digest; path and
        # header matches key on pattern + file only, so a fix's mode flip
        # on a file the task created (`new file mode` there vs `new mode`
        # here) is not dropped on a snippet mismatch.
        #
        # Falls back to the unfiltered matches (today's behavior, a
        # superset) when the upstream ref is unset or unresolvable, the
        # histories share no merge base, or head is already reachable
        # from upstream. git failure on the task diff itself raises.
        def scope_to_task_changes(worktree_path, upstream_ref, head, matches, patterns, base: nil)
          return matches if matches.empty?

          fork_point = task_fork_point(worktree_path, upstream_ref, head)
          return matches unless fork_point

          owned = scan_diff(capture_diff(worktree_path, fork_point, head), patterns)
                  .to_set { |match| task_match_key(match) }
          # A fix can delete the only copy of a task-authored adapter. Its
          # path is then visible only in the task tree preceding the fix.
          if base && matches.any? { |match| match.pattern_name == "verify_harness_edit" }
            base_fork = task_fork_point(worktree_path, upstream_ref, base)
            if base_fork
              scan_diff(capture_diff(worktree_path, base_fork, base), patterns).each do |match|
                owned.add(task_match_key(match)) if match.pattern_name == "verify_harness_edit"
              end
            end
          end
          matches.select { |match| owned.include?(task_match_key(match)) }
        end

        def task_fork_point(worktree_path, upstream_ref, head)
          ref = upstream_ref.to_s.strip
          return nil if ref.empty?

          out, _err, status = Open3.capture3("git", "-C", worktree_path, "merge-base",
                                             "--end-of-options", ref, head)
          return nil unless status.success?

          # Head already on upstream: the task diff would be empty and
          # filter every match away, so keep the unfiltered scan.
          _out, _err, reachable = Open3.capture3("git", "-C", worktree_path, "merge-base",
                                                 "--is-ancestor", head, ref)
          return nil if reachable.success?

          out.strip
        end

        def task_match_key(match)
          [ match.pattern_name, match.file, match.line && match.match_sha256 ]
        end

        # Apply config overrides on top of the default pattern set.
        # Strict schema (closes ce-code-review AC-7):
        #   - `false` (boolean) disables a default pattern.
        #   - Hash adds (or replaces) a custom pattern; must include
        #     `regex`. Replacement is total: a Hash override of any
        #     name — including `secrets_pattern_match` — swaps that
        #     descriptor for a plain regex detector, so the special
        #     SecretPatterns dispatch never survives an override.
        # Anything else (true, "false", integer, nil, …) raises
        # `Hive::ConfigError` so a typo at the YAML level fails fast at
        # `hive run` startup instead of silently no-op-ing the override.
        def resolve_patterns(cfg, source_root: nil)
          overrides = cfg.dig("review", "fix", "guardrail", "patterns_override") || {}
          patterns = Patterns::DEFAULTS.dup
          directory = Hive::Verify::PathResolver.resolve(source_root: source_root, config: cfg).directory
          if directory
            configured = directory == "." ? /./ : %r{\A#{Regexp.escape(directory)}/}
            patterns[:verify_harness_edit] = patterns.fetch(:verify_harness_edit).merge(
              regex: Regexp.union(patterns.fetch(:verify_harness_edit).fetch(:regex), configured)
            )
          end

          overrides.each do |name, value|
            sym = name.to_sym
            case value
            when false
              patterns.delete(sym)
            when Hash
              patterns[sym] = normalize_custom_pattern(name, value)
            else
              raise Hive::ConfigError,
                    "review.fix.guardrail.patterns_override.#{name}: must be `false` (to disable) " \
                    "or a Hash (to add custom); got #{value.inspect}"
            end
          end

          patterns.freeze
        end

        def normalize_custom_pattern(name, raw)
          regex = raw["regex"] || raw[:regex]
          severity = (raw["severity"] || raw[:severity] || "medium").to_sym
          targets = (raw["targets"] || raw[:targets] || "code").to_sym
          description = raw["description"] || raw[:description] || "custom pattern: #{name}"

          unless regex
            raise Hive::ConfigError,
                  "review.fix.guardrail.patterns_override.#{name} must have a `regex` key when adding a custom pattern"
          end

          {
            detector: :regex,
            regex: regex.is_a?(Regexp) ? regex : Regexp.new(regex.to_s),
            severity: severity,
            targets: targets,
            description: description
          }
        end

        # Waivers are exact finding fingerprints, not detector/value/path
        # allowlists. A changed pattern, path, or matched snippet therefore
        # requires a fresh auditable decision instead of inheriting a broad
        # exemption forever.
        def resolve_waivers(cfg)
          GuardrailWaivers.resolve(cfg)
        end

        # Walk the unified diff once, dispatching each line to whichever
        # pattern targets apply. Returns Match objects ordered by
        # appearance in the diff.
        def scan_diff(diff, patterns)
          matches = []
          secret_lines = Hash.new { |hash, path| hash[path] = [] }
          current_file = nil
          current_line = nil

          diff.each_line do |line|
            chomped = line.chomp

            # Re-seed current_file at the start of every file pair so a
            # subsequent +++ /dev/null (deletion) doesn't carry the
            # previous file's path forward. Seed it from the header's own
            # paths: mode lines (`new file mode 100755`) come BEFORE the
            # ---/+++ pair, and a pure chmod emits no pair at all, so
            # without this every permission_change finding had no file.
            if chomped.start_with?("diff --git ")
              current_file = diff_git_path(chomped.delete_prefix("diff --git "))
              # Don't `next` — fall through so other targets (e.g.
              # raw_diff_header for permission_change) can still match
              # on the diff-git header line.
            end

            # Track current file via BOTH "--- a/<path>" and "+++ b/<path>"
            # diff headers so deletion-vector attacks (a fix agent that
            # DELETES `.github/workflows/*.yml` — header reads `+++ /dev/null`,
            # path lives only on the `--- a/` side) trip :file_path
            # patterns just like additions and modifications do.
            # Pure renames/copies with no content change emit NO ---/+++
            # pair at all — git prints only `rename from <old>` /
            # `rename to <new>` (or `copy from/to`) extended headers, so a
            # `git mv innocent.yml .github/workflows/deploy.yml` fix would
            # slip past every :file_path pattern. Scan both sides of those
            # headers too, mirroring the ---/+++ handling above.
            # With diff.mnemonicPrefix enabled git emits c/ (commit), i/
            # (index), w/ (worktree), or o/ (object) instead of a/ and b/.
            # Accept either form so cached architecture-patrol diffs receive
            # the same file-path protections as commit-to-commit review diffs.
            # A path containing a control character (tab, newline, quote, …)
            # is emitted C-quoted with the a//b/ prefix inside the quotes
            # ("a/path\tname") — match that form too, or such paths would
            # silently bypass :file_path patterns.
            header_match = chomped.match(%r{\A--- [aciow]/(.+)\z}) ||
                           chomped.match(%r{\A--- "(?:[aciow]/)?(.+)"\z}) ||
                           chomped.match(%r{\A\+\+\+ [bciow]/(.+)\z}) ||
                           chomped.match(%r{\A\+\+\+ "(?:[bciow]/)?(.+)"\z})
            if header_match
              path = decode_git_path(header_match[1])
              current_file = path
              add_file_path_matches(matches, patterns, path)
              next
            end

            if (rename_match = chomped.match(/\A(?:rename|copy) (?:from|to) (.+)\z/))
              path = decode_git_path(rename_match[1])
              current_file = path
              add_file_path_matches(matches, patterns, path)
              # Fall through (don't `next`) so :raw_diff_header patterns
              # (e.g. a custom pattern watching `rename to`) can also see
              # the extended header, mirroring how `diff --git` lines
              # fall through above.
            end

            # Treat `+++ /dev/null` (and `--- /dev/null`) as nil so a
            # subsequent added/removed line isn't attributed to the
            # previous file.
            if chomped == "+++ /dev/null" || chomped == "--- /dev/null"
              current_file = nil
              next
            end

            # Track new-file line numbers via @@ -X,Y +A,B @@ headers.
            if (m = chomped.match(/\A@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@/))
              current_line = m[1].to_i
              next
            end

            if current_file && chomped.match?(/\A(?:new|old|deleted file|new file) mode /)
              add_file_path_matches(matches, patterns, current_file)
            end

            # Mode-change line: "new mode 100755" / "old mode 100644".
            patterns.each do |name, spec|
              next unless spec[:targets] == :raw_diff_header
              next unless spec[:regex] =~ chomped
              next if exempt_new_file?(spec, chomped, current_file)

              matches << build_match(
                pattern_name: name.to_s,
                file: current_file,
                line: nil,
                snippet: chomped,
                severity: spec[:severity]
              )
            end

            # Added-line content (lines starting with "+ ", excluding
            # "+++" file-header).
            next unless chomped.start_with?("+") && !chomped.start_with?("+++")

            added = chomped[1..]

            patterns.each do |name, spec|
              next unless spec[:targets] == :code
              next if spec[:file_regex] && !spec[:file_regex].match?(current_file.to_s)

              # Dispatch on the descriptor's explicit detector strategy,
              # not on the pattern name — a Hash override of any default
              # (including secrets_pattern_match) always lands in the
              # plain-regex arm below.
              case spec[:detector]
              when :secret_patterns
                secret_lines[current_file] << [ current_line, added, spec[:severity] ]
              when :regex
                if spec[:regex] && spec[:regex] =~ added
                  matched = Regexp.last_match[0]
                  matches << build_match(
                    pattern_name: name.to_s,
                    file: current_file,
                    line: current_line,
                    snippet: matched.length > 100 ? "#{matched[0, 100]}…" : matched,
                    severity: spec[:severity],
                    match_sha256: Digest::SHA256.hexdigest(matched)
                  )
                end
              else
                raise Hive::AgentError,
                      "fix guardrail pattern #{name.inspect} has unknown detector #{spec[:detector].inspect}"
              end
            end

            current_line += 1 if current_line
          end

          secret_lines.each do |path, lines|
            Hive::SecretScanner.scan(lines.map { |entry| entry[1] }.join("\n"), path: path.to_s).each do |hit|
              source = lines.fetch(hit.fetch(:line) - 1)
              matches << build_match(
                pattern_name: "secrets_pattern_match.#{hit[:name]}", file: path,
                line: source[0], snippet: hit[:snippet], severity: source[2],
                match_sha256: hit.fetch(:sha256)
              )
            end
          end
          matches.uniq
        end

        # Evaluate :file_path patterns against a path extracted from a
        # diff header (---/+++ or rename/copy extended header).
        def add_file_path_matches(matches, patterns, path)
          patterns.each do |name, spec|
            next unless spec[:targets] == :file_path
            next unless spec[:regex] =~ path

            matches << build_match(
              pattern_name: name.to_s,
              file: path,
              line: nil,
              snippet: path,
              severity: spec[:severity]
            )
          end
        end

        # Path of a `diff --git a/<old> b/<new>` header, preferring the new
        # side. Each side is C-quoted independently when it holds control
        # characters. Unquoted paths may contain spaces, so an unchanged
        # path is split symmetrically (backreference) before falling back
        # to the last ` b/` for renames.
        def diff_git_path(paths)
          match = paths.match(%r{\A"[aciow]/.+" "[bciow]/(.+)"\z}) ||
                  paths.match(%r{\A[aciow]/(.+) [bciow]/\1\z}) ||
                  paths.match(%r{.* "?[bciow]/(.+?)"?\z})
          match && decode_git_path(match[1])
        end

        # A pattern may exempt NEW files under matching paths (e.g. a fake
        # CLI stub under test/ must be executable to shadow the real one
        # on PATH). Mode flips on existing files are never exempt.
        def exempt_new_file?(spec, header, path)
          exempt = spec[:exempt_new_file_paths]
          return false unless exempt && path && header.start_with?("new file mode ")

          exempt.match?(path)
        end

        # Git C-quotes a path containing control characters (tab, newline,
        # quote, …) as `"path\tname"` regardless of core.quotePath, which
        # only covers non-ASCII bytes. Strip the surrounding double quotes
        # when present and decode the backslash escapes so pattern regexes
        # see the real path. Unquoted paths contain no backslashes (git
        # quotes any path holding one), so unescaping is a no-op for them.
        def decode_git_path(path)
          path = path[1..-2] if path.length >= 2 && path.start_with?("\"") && path.end_with?("\"")

          path.gsub(/\\(?:[abtnvfr"\\]|[0-7]{1,3})/) do |escape|
            case escape
            when "\\a" then "\a"
            when "\\b" then "\b"
            when "\\t" then "\t"
            when "\\n" then "\n"
            when "\\v" then "\v"
            when "\\f" then "\f"
            when "\\r" then "\r"
            when '\\"' then "\""
            when "\\\\" then "\\"
            else escape[1..].to_i(8).chr
            end
          end
        end

        def build_match(pattern_name:, file:, line:, snippet:, severity:,
                        match_sha256: Digest::SHA256.hexdigest(snippet.to_s))
          Match.new(pattern_name:, file:, line:, snippet:, severity:, match_sha256:)
        end
        private_class_method :add_file_path_matches, :diff_git_path, :exempt_new_file?,
                             :decode_git_path, :build_match, :task_fork_point, :task_match_key
      end
    end
  end
end
