require "json"
require "strscan"
require "tempfile"
require "time"
require "uri"
require "hive/babysitter/comment_card"
require "hive/gh"

module Hive
  module Babysitter
    module GhOps
      GIVE_UP_LABEL = "babysitter/needs-human".freeze
      GIVE_UP_LABEL_COLOR = "D73A4A".freeze
      GIVE_UP_LABEL_DESCRIPTION = "Hive babysitter requires human intervention".freeze
      VIEWER_LOGIN_MAX_BYTES = 4 * 1024
      COMMENTS_MAX_BYTES = 2 * 1024 * 1024
      LABEL_NOT_PRESENT_RE = /\(HTTP 404\)|\bHTTP\s+404\b|label does not exist/i

      # Outcome of an auto-rebase attempt. `status` is one of :success
      # (fetch + rebase clean), :conflict (rebase failed and was aborted —
      # left for a human), or :failure (some other git error, e.g. the
      # fetch failed). `success?` and `conflict?` keep call sites readable.
      RebaseResult = Struct.new(:status, :stdout, :stderr, keyword_init: true) do
        def success?
          status == :success
        end

        def conflict?
          status == :conflict
        end
      end

      # Outcome of an idempotent PR status-card upsert. `action` is one of
      # :created, :updated, :unchanged, :dry_run, or :failed.
      CommentResult = Struct.new(:success, :action, :comment_id, :stdout, :stderr, keyword_init: true) do
        def success?
          success
        end

        def unchanged?
          action == :unchanged
        end
      end

      module_function

      # Force-push the worktree's HEAD to origin/<branch>. When `expected_oid`
      # is given (the PR head's current OID), use the explicit lease form
      # `--force-with-lease=<branch>:<oid>` — this protects against clobbering
      # a concurrent push WITHOUT needing a local remote-tracking ref for the
      # branch (the bare `--force-with-lease` form fails with "stale info"
      # when no such ref exists). When absent, fall back to the bare form.
      def force_push_with_lease(worktree, branch, cfg:, dry_run:, expected_oid: nil)
        return result(true, "[dry-run] git push skipped", "") if dry_run

        lease = expected_oid.to_s.empty? ? "--force-with-lease" : "--force-with-lease=#{branch}:#{expected_oid}"
        out, err, status = Hive::Gh.capture3(
          "git", "push", lease, "origin", "HEAD:#{branch}",
          chdir: worktree,
          cfg: cfg
        )
        result(status.success?, out, err)
      end

      # Rebase the worktree's HEAD onto the base ref so a green-but-BEHIND
      # PR becomes up-to-date with its base. Fetches the base first (a stale
      # local origin/<base> would rebase onto the wrong commit), then rebases
      # onto FETCH_HEAD.
      #
      # The fetch targets the remote's effective *push* URL rather than the
      # bare `origin` remote. Origin's fetch URL may be SSH (git@github.com:…),
      # which fails headless: the babysitter's systemd --user service has no
      # SSH agent (SSH_AUTH_SOCK unset) and Hive::Gh.capture3 forces
      # GIT_SSH_COMMAND="ssh -o BatchMode=yes", so an SSH fetch dies with
      # "Permission denied (publickey)". The push URL is HTTPS (resolved via
      # gh's credential helper) and already works for the force-push, so if we
      # can push to a remote we can fetch the base over that same transport.
      # If the push URL can't be resolved we fall back to bare `origin` so
      # non-github / unusual setups behave as before.
      #
      # A rebase that hits conflicts is aborted (best-effort) and reported as
      # :conflict so the caller leaves it for a human rather than force-pushing
      # a half-rebased branch.
      def rebase_onto_base(worktree, base_ref, cfg:, dry_run:)
        return rebase_result(:success, "[dry-run] git rebase skipped", "") if dry_run

        src = fetch_source(worktree, cfg: cfg)
        fetch_out, fetch_err, fetch_status = Hive::Gh.capture3(
          "git", "fetch", src, base_ref,
          chdir: worktree,
          cfg: cfg
        )
        return rebase_result(:failure, fetch_out, fetch_err) unless fetch_status.success?

        out, err, status = Hive::Gh.capture3(
          "git", "rebase", "FETCH_HEAD",
          chdir: worktree,
          cfg: cfg
        )
        return rebase_result(:success, out, err) if status.success?

        abort_out, abort_err, _abort_status = Hive::Gh.capture3(
          "git", "rebase", "--abort",
          chdir: worktree,
          cfg: cfg
        )
        rebase_result(:conflict, "#{out}\n#{abort_out}", "#{err}\n#{abort_err}")
      end

      # Resolve the remote's effective push URL so the base fetch uses the
      # same (working, HTTPS) transport as the force-push. Falls back to the
      # literal "origin" when the push URL can't be resolved (command failed
      # or returned empty) so non-github / unusual remotes behave as before.
      def fetch_source(worktree, cfg:)
        out, _err, status = Hive::Gh.capture3(
          "git", "remote", "get-url", "--push", "origin",
          chdir: worktree,
          cfg: cfg
        )
        push_url = out.to_s.strip
        return "origin" unless status.success? && !push_url.empty?

        push_url
      end

      def add_label(worktree, pr_number, label, cfg:, dry_run:)
        return result(true, "[dry-run] gh pr edit --add-label skipped", "") if dry_run
        return result(true, "already labelled", "") if pr_has_label?(worktree, pr_number, label, cfg: cfg)

        if label.to_s.casecmp(GIVE_UP_LABEL).zero?
          provisioned = ensure_give_up_label(worktree, cfg: cfg)
          return provisioned unless provisioned.success?
        end

        out, err, status = Hive::Gh.capture3(
          "gh", "pr", "edit", pr_number.to_s, "--add-label", label,
          chdir: worktree,
          cfg: cfg
        )
        result(status.success?, out, err)
      rescue Hive::GhError => e
        result(false, "", e.message)
      end

      def remove_label(repo_root:, pr_number:, label:, cfg: nil, dry_run: false)
        return result(true, "[dry-run] gh api label delete skipped", "") if dry_run

        name = label.to_s.strip
        return result(false, "", "label must not be empty") if name.empty?

        number = validated_positive_id(pr_number, label: "pull request number")
        repo_identity = Hive::Gh.repository_identity(repo_root, cfg: cfg)
        host = Hive::Gh::RepositoryIdentity.validated_github_host(repo_identity.fetch("host"))
        repository = Hive::Gh::RepositoryIdentity.validated_repository_slug(repo_identity.fetch("repository"))
        endpoint = "repos/#{repository}/issues/#{number}/labels/#{URI.encode_uri_component(name)}"
        out, err, status = Hive::Gh.capture3(
          "gh", "api", "--hostname", host, "-X", "DELETE", endpoint,
          chdir: repo_root,
          cfg: cfg
        )
        return result(true, out, err) if status.success?

        detail = "#{err}\n#{out}"
        return result(true, "label not present", "") if detail.match?(LABEL_NOT_PRESENT_RE)

        result(false, out, err)
      rescue Hive::GhError => e
        result(false, "", e.message)
      end

      def ensure_give_up_label(worktree, cfg:)
        exists, lookup_error = give_up_label_exists(worktree, cfg: cfg)
        return lookup_error if lookup_error
        return result(true, "repository label already exists", "") if exists

        out, err, status = Hive::Gh.capture3(
          "gh", "label", "create", GIVE_UP_LABEL,
          "--color", GIVE_UP_LABEL_COLOR,
          "--description", GIVE_UP_LABEL_DESCRIPTION,
          chdir: worktree,
          cfg: cfg
        )
        return result(true, out, err) if status.success?

        exists, = give_up_label_exists(worktree, cfg: cfg)
        return result(true, "repository label was created concurrently", "") if exists

        result(false, out, err)
      end

      def give_up_label_exists(worktree, cfg:)
        out, err, status = Hive::Gh.capture3(
          "gh", "label", "list", "--search", GIVE_UP_LABEL, "--limit", "100", "--json", "name",
          chdir: worktree,
          cfg: cfg
        )
        return [ nil, result(false, out, err) ] unless status.success?

        labels = out.to_s.strip.empty? ? [] : JSON.parse(out)
        unless labels.is_a?(Array)
          return [ nil, result(false, out, "gh label list returned an unexpected response") ]
        end

        exists = labels.any? do |entry|
          entry.is_a?(Hash) && entry["name"].to_s.casecmp(GIVE_UP_LABEL).zero?
        end
        [ exists, nil ]
      rescue JSON::ParserError => e
        [ nil, result(false, out, "invalid gh label list response: #{e.message}") ]
      end

      def viewer_login(repo_root:, host: nil, cfg: nil, cache: nil)
        resolved_host = host || Hive::Gh.repository_identity(repo_root, cfg: cfg).fetch("host")
        validated_host = Hive::Gh::RepositoryIdentity.validated_github_host(resolved_host)
        return cache[validated_host] if cache && cache.key?(validated_host)

        out, err, status = Hive::Gh.capture3(
          "gh", "api", "--hostname", validated_host, "user", "--jq", ".login // \"\"",
          chdir: repo_root,
          cfg: cfg,
          max_stdout_bytes: VIEWER_LOGIN_MAX_BYTES
        )
        unless status.success?
          detail = err.to_s.strip.empty? ? out.to_s.strip : err.strip
          raise Hive::GhError, "`gh api user` failed: #{detail}"
        end

        login = validated_viewer_login(out, error_message: "`gh api user` returned an invalid GitHub login")

        cache[validated_host] = login if cache
        login
      end

      # Paginated, viewer-owned status-card lookup (fail-closed on transport or
      # parse errors). Matches only comments authored by the authenticated
      # viewer so untrusted commenters cannot spoof HTML markers to hijack edits.
      # Prefers the latest v=1 status card, falling back to the latest viewer-
      # owned legacy give-up comment for seamless in-place upgrade.
      def find_status_comment(repo_root:, pr_number:, cfg: nil, viewer_login: nil,
                              identity: nil, viewer_cache: nil)
        number = validated_positive_id(pr_number, label: "pull request number")
        repo_identity = identity || Hive::Gh.repository_identity(repo_root, cfg: cfg)
        host = Hive::Gh::RepositoryIdentity.validated_github_host(repo_identity.fetch("host"))
        repository = Hive::Gh::RepositoryIdentity.validated_repository_slug(repo_identity.fetch("repository"))
        raw_login = viewer_login || GhOps.viewer_login(
          repo_root: repo_root, host: host, cfg: cfg, cache: viewer_cache
        )
        login = validated_viewer_login(raw_login, error_message: "authenticated GitHub login is empty")

        endpoint = "repos/#{repository}/issues/#{number}/comments?per_page=100"
        out, err, status = Hive::Gh.capture3(
          "gh", "api", "--hostname", host, "--paginate", endpoint,
          "--jq", "[.[] | {id: .id, login: .user.login, body: .body}]",
          chdir: repo_root,
          cfg: cfg,
          max_stdout_bytes: COMMENTS_MAX_BYTES
        )
        unless status.success?
          detail = err.to_s.strip.empty? ? out.to_s.strip : err.strip
          raise Hive::GhError, "`gh api #{endpoint}` failed: #{detail}"
        end

        comments = parse_comment_pages(out)
        owned = comments.select do |entry|
          id = Integer(entry["id"], exception: false)
          id&.positive? && entry["login"].to_s.casecmp?(login)
        end

        card = owned.reverse.find { |entry| CommentCard.babysitter_card?(entry["body"]) }
        return comment_record(card, legacy: false) if card

        legacy = owned.reverse.find { |entry| CommentCard.legacy_give_up_comment?(entry["body"]) }
        return comment_record(legacy, legacy: true) if legacy

        nil
      end

      def upsert_pr_comment(repo_root:, pr_number:, body:, cfg: nil, dry_run: false,
                            viewer_login: nil, identity: nil, viewer_cache: nil,
                            existing_comment: :lookup)
        return comment_result(true, :dry_run, nil, "[dry-run] gh api comment upsert skipped", "") if dry_run

        number = validated_positive_id(pr_number, label: "pull request number")
        if existing_comment != :lookup && existing_comment &&
           !existing_comment[:legacy] && CommentCard.same_state?(existing_comment[:body], body)
          return comment_result(true, :unchanged, existing_comment[:id], "status card unchanged", "")
        end

        repo_identity = identity || Hive::Gh.repository_identity(repo_root, cfg: cfg)
        host = Hive::Gh::RepositoryIdentity.validated_github_host(repo_identity.fetch("host"))
        repository = Hive::Gh::RepositoryIdentity.validated_repository_slug(repo_identity.fetch("repository"))

        existing = if existing_comment == :lookup
          find_status_comment(
            repo_root: repo_root, pr_number: number, cfg: cfg,
            viewer_login: viewer_login, identity: repo_identity, viewer_cache: viewer_cache
          )
        else
          existing_comment
        end

        if existing && !existing[:legacy] && CommentCard.same_state?(existing[:body], body)
          return comment_result(true, :unchanged, existing[:id], "status card unchanged", "")
        end

        with_comment_body_file(body) do |path|
          if existing
            comment_id = validated_positive_id(existing.fetch(:id), label: "comment id")
            endpoint = "repos/#{repository}/issues/comments/#{comment_id}"
            args = [ "gh", "api", "--hostname", host, "-X", "PATCH", endpoint, "-F", "body=@#{path}" ]
            action = :updated
          else
            comment_id = nil
            endpoint = "repos/#{repository}/issues/#{number}/comments"
            args = [ "gh", "api", "--hostname", host, "-X", "POST", endpoint, "-F", "body=@#{path}" ]
            action = :created
          end

          out, err, status = Hive::Gh.capture3(*args, chdir: repo_root, cfg: cfg)
          if status.success?
            comment_result(true, action, comment_id || parsed_comment_id(out), out, err)
          else
            comment_result(false, :failed, comment_id, out, err)
          end
        end
      rescue Hive::GhError => e
        comment_result(false, :failed, nil, "", e.message)
      end

      def post_pr_comment(worktree, pr_number, body, cfg:, dry_run:)
        upsert_pr_comment(repo_root: worktree, pr_number: pr_number, body: body, cfg: cfg, dry_run: dry_run)
      end

      def pr_has_label?(worktree, pr_number, label, cfg:)
        out, _err, status = Hive::Gh.capture3(
          "gh", "pr", "view", pr_number.to_s, "--json", "labels",
          chdir: worktree,
          cfg: cfg
        )
        return false unless status.success?

        doc = JSON.parse(out)
        Array(doc["labels"]).any? { |entry| entry.is_a?(Hash) && entry["name"].to_s.casecmp(label).zero? }
      rescue JSON::ParserError
        false
      end

      # Parses concatenated JSON array pages emitted by `gh api --paginate --jq '[...]'`
      # whether formatted compact (one array per line) or pretty-printed across lines
      # (for example when GH_FORCE_TTY is set in the operator environment).
      def parse_comment_pages(stdout)
        text = stdout.to_s.strip
        return [] if text.empty?

        entries = []
        scanner = StringScanner.new(text)
        until scanner.eos?
          scanner.skip(/\s+/)
          start = scanner.pos
          raise Hive::GhError, "unexpected GitHub comment list response" unless scanner.peek(1) == "["

          depth = 0
          in_string = false
          until scanner.eos?
            if in_string
              scanner.skip(/[^"\\]+/)
              token = scanner.getch
              if token == "\\"
                scanner.getch
              elsif token == "\""
                in_string = false
              end
            else
              scanner.skip(/[^"\[\]]+/)
              token = scanner.getch
              if token == "\""
                in_string = true
              elsif token == "["
                depth += 1
              elsif token == "]"
                depth -= 1
                break if depth.zero?
              end
            end
          end

          raise Hive::GhError, "invalid GitHub comment list response: truncated JSON" unless depth.zero? && !in_string

          page = JSON.parse(text.byteslice(start, scanner.pos - start))
          entries.concat(validate_comment_entries(page))
        end
        entries
      rescue JSON::ParserError => e
        raise Hive::GhError, "invalid GitHub comment list response: #{e.message}"
      end

      def validate_comment_entries(value)
        unless value.is_a?(Array) && value.all? { |entry| entry.is_a?(Hash) }
          raise Hive::GhError, "unexpected GitHub comment list response"
        end

        value
      end

      def comment_record(entry, legacy:)
        {
          id: Integer(entry.fetch("id")),
          login: entry["login"].to_s,
          body: entry["body"].to_s,
          legacy: legacy
        }
      end

      def with_comment_body_file(body)
        Tempfile.create([ "hive-babysitter-comment-", ".md" ], mode: File::RDWR, perm: 0o600) do |file|
          file.write(body.to_s)
          file.flush
          yield file.path
        end
      end

      def parsed_comment_id(stdout)
        doc = JSON.parse(stdout.to_s)
        id = doc.is_a?(Hash) ? Integer(doc["id"], exception: false) : nil
        id&.positive? ? id : nil
      rescue JSON::ParserError
        nil
      end

      def validated_viewer_login(raw, error_message:)
        utf8 = raw.to_s.dup.force_encoding(Encoding::UTF_8)
        raise Hive::GhError, error_message unless utf8.valid_encoding?

        login = utf8.strip
        if login.empty? || login == "null" || login.match?(/[\s\0]/)
          raise Hive::GhError, error_message
        end

        login
      end

      def validated_positive_id(value, label:)
        id = Integer(value)
        raise Hive::GhError, "#{label} must be positive" unless id.positive?

        id
      rescue ArgumentError, TypeError
        raise Hive::GhError, "#{label} must be positive"
      end

      def result(success, stdout, stderr)
        Hive::Gh::PushResult.new(success: success, stdout: stdout.to_s, stderr: stderr.to_s)
      end

      def comment_result(success, action, comment_id, stdout, stderr)
        CommentResult.new(
          success: success,
          action: action,
          comment_id: comment_id,
          stdout: stdout.to_s,
          stderr: stderr.to_s
        )
      end

      def rebase_result(status, stdout, stderr)
        RebaseResult.new(status: status, stdout: stdout.to_s, stderr: stderr.to_s)
      end
    end
  end
end
