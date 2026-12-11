require "tmpdir"
require "json"
require "digest"
require "open3"
require "hive"
require "hive/agent_git_gate"
require "hive/betterleaks"
require "hive/paths"

module Hive
  # Betterleaks owns detection. Hive owns the exact input, trusted configuration,
  # and failure policy. Scanner output is never copied into task logs.
  module SecretScanner
    class Unavailable < Hive::Error; end

    FINDINGS_EXIT = 42
    POLICY_VERSION = "betterleaks-#{Hive::Betterleaks::VERSION}".freeze
    FLAGS = %w[
      --no-banner --no-color --log-level=fatal --report-format=json --report-path=-
      --ignore-gitleaks-allow --validation=false --max-target-megabytes=0
    ].freeze

    module_function

    def match?(text, path: "")
      !scan(text, path: path).empty?
    end

    def scan(text, path: "")
      return [] if text.to_s.empty?

      Dir.mktmpdir("hive-secret-scan-") do |directory|
        run(directory, "stdin", "--set-attr", "path=#{path}", input: text)
      end.map { |hit| hit.except(:commit) }
    end

    def git_match?(path, base_oid:, head_oid:, upstream_branch: nil)
      !git_findings(path, base_oid: base_oid, head_oid: head_oid, upstream_branch: upstream_branch).empty?
    end

    # `upstream_branch` (the PR base branch) scopes the history scan to the
    # task's own content. Commits already on upstream are excluded, and a
    # finding attributed to a merge commit is dropped only when a parent of
    # that merge commit already carries that exact finding as a Git blob at
    # that path (same rule, secret digest, and at least as many occurrences)
    # and is not resurrecting a secret deleted between a merge-base boundary
    # and the maximal exclusion tips (`base_oid` / `upstream`).
    # `--diff-merges=separate` diffs every merge commit against each parent in
    # turn, re-emitting both upstream content and unmodified task-branch files
    # under the merge commit's new SHA. Requiring blob-only reads blocks tree
    # and gitlink impersonation, and checking the exclusion boundary keeps
    # resurrected secrets reported while preserving operator exact-commit
    # exceptions in `betterleaks.ignore` alongside unignored task/side-branch
    # commits, conflict resolutions, new occurrences, and moved/renamed paths.
    # An unresolvable upstream ref, no merge base, or a head already on
    # upstream keeps the full scan; Git failures while scoping raise
    # Unavailable.
    def git_findings(path, base_oid:, head_oid:, upstream_branch: nil)
      # These closed reads validate exact OIDs, repository custody, and unsafe
      # local Git helpers before Betterleaks invokes Git itself.
      [ base_oid, head_oid ].each do |oid|
        read!(path, :commit_oid, oid: oid)
      end
      upstream = scan_upstream_oid(path, upstream_branch, head_oid)
      exclusion = upstream ? " ^#{upstream}" : ""
      findings = git_scan(path, "--log-opts",
                          "--full-history --diff-merges=separate --text --no-ext-diff --no-textconv " \
                          "#{base_oid}..#{head_oid}#{exclusion} --")
      findings = drop_inherited_merge_findings(path, base_oid, upstream, findings)
      findings.map { |hit| hit.except(:commit) }
    end

    def scan_upstream_oid(path, branch, head_oid)
      return nil if branch.to_s.strip.empty?

      target = Hive::AgentGitGate.read(path, :branch_oid, branch: branch, remote: true)
      target = Hive::AgentGitGate.read(path, :branch_oid, branch: branch) unless target.success?
      return nil unless target.success?

      upstream = target.stdout.strip
      return nil unless Hive::AgentGitGate.read(path, :merge_base, base_oid: upstream, head_oid: head_oid).success?
      return nil if ancestor?(path, head_oid, upstream)

      upstream
    rescue Hive::AgentGitGate::Error
      nil
    end

    def drop_inherited_merge_findings(path, base_oid, upstream, findings)
      return findings if findings.empty?

      tips = boundary_tips(path, base_oid, upstream)
      merge_parents = Hash.new do |cache, commit|
        parents = commit_parents(path, commit)
        cache[commit] = parents.length < 2 ? [] : parents
      end
      merge_bases = Hash.new { |cache, (parent, tip)| cache[[ parent, tip ]] = merge_base_oids(path, parent, tip) }
      blobs = Hash.new { |cache, (oid, file)| cache[[ oid, file ]] = read_blob(path, oid, file) }
      counts = Hash.new { |cache, (oid, file)| cache[[ oid, file ]] = blob_finding_counts(blobs[[ oid, file ]], file) }

      findings.reject do |hit|
        merge_parents[hit[:commit]].any? do |parent|
          carried_by?(hit, parent, blobs, counts) &&
            inherited_safely?(hit, parent, tips, merge_bases, blobs, counts)
        end
      end
    end

    def boundary_tips(path, base_oid, upstream)
      return [ base_oid ] if upstream.nil? || ancestor?(path, upstream, base_oid)
      return [ upstream ] if ancestor?(path, base_oid, upstream)

      [ base_oid, upstream ]
    end

    def merge_base_oids(path, left, right)
      result = Hive::AgentGitGate.read(path, :merge_bases, base_oid: left, head_oid: right)
      return result.stdout.lines.map(&:strip).reject(&:empty?) if result.success?
      return [] if result.exitstatus == 1 && !result.overflow

      raise Unavailable, "secret scan Git merge-base is unavailable"
    rescue Hive::AgentGitGate::Error
      raise Unavailable, "secret scan Git input is invalid"
    end

    def commit_parents(path, commit)
      read!(path, :object_content, oid: commit).each_line.take_while { |line| line != "\n" }
                                                .filter_map { |line| line[/\Aparent ([0-9a-f]{40,64})$/, 1] }
    end

    def ancestor?(path, ancestor, descendant)
      result = Hive::AgentGitGate.read(path, :ancestor, base_oid: ancestor, head_oid: descendant)
      return result.success? if [ 0, 1 ].include?(result.exitstatus)

      raise Unavailable, "secret scan Git ancestry is unavailable"
    rescue Hive::AgentGitGate::Error
      raise Unavailable, "secret scan Git input is invalid"
    end

    def read_blob(path, oid, file)
      blob = Hive::AgentGitGate.read(path, :blob_content, oid: oid, path: file)
      return blob.stdout if blob.success?

      blob.overflow ? :unreadable : :missing
    rescue Hive::AgentGitGate::Error
      :unreadable
    end

    def blob_finding_counts(bytes, file)
      scan(bytes, path: file).each_with_object(Hash.new(0)) do |hit, tally|
        tally[hit.values_at(:name, :sha256)] += 1
      end
    end

    def inherited_safely?(hit, parent, tips, merge_bases, blobs, counts)
      return true if tips.any? { |tip| carried_by?(hit, tip, blobs, counts) }

      tips.none? do |tip|
        merge_bases[[ parent, tip ]].any? { |boundary| boundary_carries?(hit, boundary, blobs, counts) }
      end
    end

    # A missing, non-blob, or unreadable path on either side fails closed (keep
    # the finding). An identical blob was untouched relative to that commit; a
    # merged file must carry at least as many occurrences of the same rule and
    # secret digest on the target commit as on the merge commit.
    def carried_by?(hit, target, blobs, counts)
      commit = hit[:commit]
      file = hit.fetch(:path)
      commit_bytes = blobs[[ commit, file ]]
      target_bytes = blobs[[ target, file ]]
      return false unless commit_bytes.is_a?(String) && target_bytes.is_a?(String)
      return true if commit_bytes.b == target_bytes.b

      key = hit.values_at(:name, :sha256)
      commit_count = counts[[ commit, file ]][key]
      commit_count.positive? && counts[[ target, file ]][key] >= commit_count
    end

    # Fail closed on unreadable boundary blobs: only a proven missing/non-blob
    # path or a scanned boundary blob without the finding clears the boundary.
    def boundary_carries?(hit, boundary, blobs, counts)
      commit = hit[:commit]
      file = hit.fetch(:path)
      commit_bytes = blobs[[ commit, file ]]
      boundary_bytes = blobs[[ boundary, file ]]
      return false if boundary_bytes == :missing
      return true unless commit_bytes.is_a?(String) && boundary_bytes.is_a?(String)
      return true if commit_bytes.b == boundary_bytes.b

      counts[[ boundary, file ]][hit.values_at(:name, :sha256)].positive?
    end

    def staged_findings(path, entries:, head_objects:)
      entries.flat_map do |entry|
        file = entry.fetch(:path)
        current = scan(read!(path, :object_content, oid: entry.fetch(:object_id)), path: file)
        next [] if current.empty?

        previous_oid = head_objects[file]
        previous = previous_oid ? scan(read!(path, :object_content, oid: previous_oid), path: file) : []
        previous_keys = previous.map { |hit| hit.values_at(:name, :sha256) }
        current.reject { |hit| previous_keys.include?(hit.values_at(:name, :sha256)) }
               .map { |hit| hit.merge(path: file) }
      end
    end

    def git_scan(path, *arguments)
      git_dir = read!(path, :git_dir).strip
      # Use Betterleaks' native exact-fingerprint exceptions, owned by the
      # operator outside task worktrees. Repository suppressions stay ignored.
      ignore_path = File.join(Hive::Paths.config_home, "betterleaks.ignore")
      arguments += [ "--gitleaks-ignore-path", ignore_path ] if File.file?(ignore_path)
      Dir.mktmpdir("hive-secret-scan-") do |directory|
        # An empty view of the existing object database prevents task-authored
        # config/ignore files from becoming scanner policy. No checkout/copy.
        File.symlink(git_dir, File.join(directory, ".git"))
        run(directory, "git", directory, *arguments)
      end
    end

    def run(directory, *arguments, input: "")
      env = Hive::AgentGitGate.read_environment.merge(
        "PATH" => ENV.fetch("PATH"), "HOME" => directory,
        "BETTERLEAKS_CONFIG_TOML" => "prefilter = 'false'\n[extend]\nuseDefault = true\n"
      )
      output, _error, status = Open3.capture3(
        env, Hive::Betterleaks.executable, *arguments, *FLAGS, "--exit-code=#{FINDINGS_EXIT}",
        chdir: directory, unsetenv_others: true, stdin_data: input
      )
      unless status.success? || status.exitstatus == FINDINGS_EXIT
        raise Unavailable, "Betterleaks scan failed (exit #{status.exitstatus || 'signal'}); publication blocked"
      end
      # Raw findings remain in memory only. Callers get redacted labels and
      # hashes for comparing exact existing findings, never credential bytes.
      records = JSON.parse(output)
      records = [] if records.nil? && status.success?
      unless records.is_a?(Array) && (records.empty? == status.success?)
        raise Unavailable, "Betterleaks returned an inconsistent scan result"
      end
      records.map do |record|
        raise Unavailable, "Betterleaks returned an invalid finding" unless record.is_a?(Hash)

        { name: record.fetch("RuleID"), snippet: "[REDACTED]",
          line: record.fetch("StartLine"), column: record.fetch("StartColumn"),
          path: record.fetch("File"),
          fingerprint: record.fetch("Fingerprint", ""),
          sha256: Digest::SHA256.hexdigest(record.fetch("Secret")),
          commit: record.fetch("Commit", "").to_s }
      end

    rescue JSON::ParserError, KeyError, TypeError
      raise Unavailable, "Betterleaks returned an invalid scan result"
    rescue SystemCallError
      raise Unavailable, "Betterleaks could not run; repair the Hive installation and retry"
    end

    def read!(path, operation, **options)
      result = Hive::AgentGitGate.read(path, operation, **options)
      raise Unavailable, "secret scan Git input is unavailable" unless result.success?

      result.stdout
    rescue Hive::AgentGitGate::Error
      raise Unavailable, "secret scan Git input is invalid"
    end
    private_class_method :run, :read!, :git_scan, :scan_upstream_oid, :drop_inherited_merge_findings,
                         :boundary_tips, :merge_base_oids, :commit_parents, :ancestor?, :read_blob,
                         :blob_finding_counts, :inherited_safely?, :carried_by?, :boundary_carries?
  end
end
