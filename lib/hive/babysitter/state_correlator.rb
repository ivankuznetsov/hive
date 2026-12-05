require "date"
require "json"
require "yaml"
require "hive/gh"
require "hive/markers"
require "hive/stages"
require "hive/task_meta"
require "hive/workflows"
require "hive/worktree"

module Hive
  module Babysitter
    # Scans `<hive_state_path>/stages/*/*` (including `9-done`) and correlates
    # an open GitHub PR to its Hive task state, stalled `6-review` recovery
    # pointer, archived delivery/supersession receipt, or fail-closed borrowed
    # PR ownership (matching PR #1696 in `Hive::Commands::Drop`).
    class StateCorrelator
      # coding-scoped (block): coding-workflow stage directory identifiers for sweep state correlation
      REVIEW_STAGE_DIR = "6-review".freeze
      FINALIZE_STAGE_DIR = "8-finalize".freeze
      DONE_STAGE_DIR = "9-done".freeze

      STALLED_REVIEW_MARKERS = %i[review_stale review_error review_waiting error].freeze
      SUPERSEDED_CLOSURE_REASONS = %w[already_delivered superseded].freeze
      OWNERSHIP_FILES = %w[task.md idea.md].freeze
      # coding-scoped (block): primary stage markdown filenames for coding-workflow state correlation
      STAGE_STATE_FILES = {
        "1-inbox" => "idea.md",
        "2-brainstorm" => "brainstorm.md",
        "3-plan" => "plan.md",
        "4-execute" => "task.md",
        "5-open-pr" => "pr.md",
        "6-review" => "task.md",
        "7-artifacts" => "artifact.md",
        "8-finalize" => "pr.md",
        "9-done" => "task.md"
      }.freeze

      SECONDS_PER_DAY = 86_400

      Correlation = Struct.new(
        :status,
        :stage,
        :slug,
        :folder,
        :workflow,
        :marker,
        :marker_summary,
        :borrowed_pr,
        :ownership_unreadable,
        :closure_reason,
        :recovery_command,
        :last_activity_at,
        :matched_by,
        keyword_init: true
      ) do
        def tracked?
          status != :none
        end

        def active_pipeline?
          %i[active stalled_review].include?(status)
        end

        def stalled_review?
          status == :stalled_review
        end

        def archived_superseded?
          !borrowed_pr? && status == :archived_done &&
            SUPERSEDED_CLOSURE_REASONS.include?(closure_reason.to_s)
        end

        def borrowed_pr?
          borrowed_pr == true
        end
      end

      def initialize(project_entry, stale_days: 14, now: Time.now.utc)
        @project_entry = project_entry
        @stale_days = stale_days.to_i
        @now = now.utc
      end

      def correlate(pr)
        pr_number = positive_int(pr["number"])
        raw_url = utf8_strip(pr["url"])
        pr_identity = parse_pr_url(raw_url)
        pr_url = canonical_url(raw_url, parsed: pr_identity)
        branch = utf8_strip(pr["headRefName"])
        is_fork = pr["isCrossRepository"] == true

        candidates = []
        records.each do |record|
          match_kind = match_record(
            record,
            pr_number: pr_number,
            pr_url: pr_url,
            pr_identity: pr_identity,
            branch: branch,
            is_fork: is_fork
          )
          next unless match_kind

          candidates << [ record, match_kind ]
        end

        return untracked_correlation if candidates.empty?

        best_record, matched_by = candidates.min_by do |record, match_kind|
          [
            record[:terminal] ? 1 : 0,
            match_priority(match_kind),
            record[:stage],
            record[:slug]
          ]
        end

        build_correlation(best_record, matched_by: matched_by)
      end

      def records
        @records ||= scan_stages
      end

      # Fail-closed `.hive-state/` & `borrowed_pr?` audit for Gate 7 before
      # auto-close proposal or execution. Aborts if `.hive-state/stages` exists
      # and is symlinked/unreadable, if any matched task is active/finalized/
      # stalled/borrowed/unreadable, or if any non-terminal task folder has
      # unreadable ownership or worktree metadata (since it could own the PR).
      def close_safety_audit(pr)
        records
        return { safe: false, reason: "state_unreadable", correlation: untracked_correlation } if @scan_unreadable

        corr = correlate(pr)
        if corr.tracked?
          return { safe: false, reason: "ownership_unreadable", correlation: corr } if corr.ownership_unreadable
          return { safe: false, reason: "borrowed_pr", correlation: corr } if corr.borrowed_pr?
          return { safe: false, reason: "active_pipeline_task", correlation: corr } unless corr.status == :archived_done
        end

        unreadable_active = records.find do |record|
          !record[:terminal] && (record[:ownership_unreadable] || record[:worktree_unreadable])
        end
        if unreadable_active
          return { safe: false, reason: "ownership_unreadable", correlation: corr }
        end

        { safe: true, reason: nil, correlation: corr }
      end

      private

      def hive_state_path
        path = @project_entry["hive_state_path"].to_s
        path.empty? ? File.join(@project_entry.fetch("path"), ".hive-state") : path
      end

      def scan_stages
        @scan_unreadable = false
        stages_root = File.join(hive_state_path, "stages")
        return [] unless path_exists_lstat?(stages_root)

        confined_root = confined_root_dir(stages_root)
        unless confined_root
          @scan_unreadable = true
          return []
        end

        terminal_dirs = terminal_stage_dirs
        entries = []
        stage_names = list_dir_children_strict(confined_root)
        unless stage_names
          @scan_unreadable = true
          return []
        end

        stage_names.each do |stage_dir|
          stage_path = File.join(confined_root, stage_dir)
          unless confined_directory?(stage_path, confined_root)
            @scan_unreadable = true if symlink_or_dir_entry?(stage_path)
            next
          end

          task_names = list_dir_children_strict(stage_path)
          unless task_names
            @scan_unreadable = true
            next
          end

          task_names.each do |slug|
            task_folder = File.join(stage_path, slug)
            unless confined_directory?(task_folder, confined_root)
              @scan_unreadable = true if symlink_or_dir_entry?(task_folder)
              next
            end

            entries << inspect_task_folder(
              stage: stage_dir,
              slug: slug,
              folder: task_folder,
              terminal: terminal_dirs.include?(stage_dir)
            )
          end
        end
        entries
      end

      def path_exists_lstat?(path)
        File.lstat(path)
        true
      rescue Errno::ENOENT
        false
      rescue SystemCallError
        @scan_unreadable = true
        false
      end

      def symlink_or_dir_entry?(path)
        stat = File.lstat(path)
        stat.symlink? || stat.directory?
      rescue SystemCallError
        true
      end

      def list_dir_children_strict(dir)
        Dir.children(dir).sort
      rescue SystemCallError
        nil
      end

      def confined_root_dir(path)
        lstat = File.lstat(path)
        return nil unless lstat.directory? && !lstat.symlink?

        File.realpath(path)
      rescue SystemCallError
        nil
      end

      def confined_directory?(path, root)
        lstat = File.lstat(path)
        return false unless lstat.directory? && !lstat.symlink?

        path_within_root?(File.realpath(path), root)
      rescue SystemCallError
        false
      end

      def confined_regular_file?(path, root)
        lstat = File.lstat(path)
        return false unless lstat.file? && !lstat.symlink?

        path_within_root?(File.realpath(path), root)
      rescue SystemCallError
        false
      end

      def path_within_root?(real_path, root)
        real_path == root || real_path.start_with?("#{root}#{File::SEPARATOR}")
      end

      def terminal_stage_dirs
        dirs = Hive::Workflows.all_terminal_stage_dirs
        dirs.include?(DONE_STAGE_DIR) ? dirs : (dirs + [ DONE_STAGE_DIR ])
      end

      def inspect_task_folder(stage:, slug:, folder:, terminal:)
        pr_md_path = File.join(folder, "pr.md")
        pr_fm = read_frontmatter_strict(pr_md_path, folder)
        meta_result = Hive::TaskMeta.read_for_admission(folder)
        ownership_fms = OWNERSHIP_FILES.map { |filename| read_frontmatter_strict(File.join(folder, filename), folder) }

        ownership_unreadable = pr_fm.nil? || !meta_result.ok? || ownership_fms.any?(&:nil?)
        workflow = meta_result.ok? ? meta_result.data[:workflow] : nil
        borrowed_pr = ownership_unreadable ||
                      adhoc_source?(pr_fm) ||
                      workflow.to_s.strip.casecmp?("pr-review") ||
                      ownership_fms.any? { |fm| adhoc_source?(fm) }

        safe_pr_fm = pr_fm || {}
        pr_identity = parse_pr_url(safe_pr_fm["pr_url"])
        pr_url = canonical_url(safe_pr_fm["pr_url"], parsed: pr_identity)
        pr_number = positive_int(safe_pr_fm["pr_number"]) || pr_identity&.fetch("number")
        branch, worktree_unreadable = task_branch_strict(folder)

        state_file = resolve_state_file(stage, folder)
        marker_state = state_file ? Hive::Markers.current(state_file) : Hive::Markers::State.new(name: :none, attrs: {}, raw: nil)
        closure_reason = terminal ? read_closure_reason(folder, safe_pr_fm) : nil

        {
          stage: stage,
          slug: slug,
          folder: folder,
          terminal: terminal,
          workflow: workflow,
          branch: branch,
          worktree_unreadable: worktree_unreadable,
          pr_number: pr_number,
          pr_url: pr_url,
          pr_identity: pr_identity,
          marker: marker_state.name,
          marker_summary: Hive::Markers.summary(marker_state),
          borrowed_pr: borrowed_pr,
          ownership_unreadable: ownership_unreadable,
          closure_reason: closure_reason,
          last_activity_at: latest_mtime(state_file, pr_md_path, folder, root: folder)
        }
      end

      def adhoc_source?(frontmatter)
        frontmatter.nil? || frontmatter["source"].to_s.strip.casecmp?("ad-hoc")
      end

      # Strict frontmatter reader: missing file or plain markdown without
      # frontmatter returns `{}`. Symlinks, files escaping the task folder,
      # unreadable files, or malformed/non-Hash frontmatter return `nil` so
      # callers fail closed on ownership checks.
      def read_frontmatter_strict(path, folder_root)
        begin
          lstat = File.lstat(path)
        rescue Errno::ENOENT
          return {}
        end
        return nil unless lstat.file? && !lstat.symlink?
        return nil unless path_within_root?(File.realpath(path), folder_root)

        content = File.read(path)
        return {} unless content =~ Hive::Gh::FRONTMATTER_DELIMITER

        parsed = YAML.safe_load(Regexp.last_match(1), permitted_classes: [ Date, Time ])
        return {} if parsed.nil?

        parsed.is_a?(Hash) ? parsed : nil
      rescue Psych::Exception, SystemCallError, IOError
        nil
      end

      def task_branch_strict(folder)
        pointer_path = File.join(folder, "worktree.yml")
        begin
          File.lstat(pointer_path)
        rescue Errno::ENOENT
          return [ nil, false ]
        rescue SystemCallError
          return [ nil, true ]
        end
        return [ nil, true ] unless confined_regular_file?(pointer_path, folder)

        pointer = Hive::Worktree.read_pointer(folder)
        return [ nil, true ] unless pointer.is_a?(Hash)

        branch = pointer["branch"].to_s.strip
        [ branch.empty? ? nil : branch, false ]
      rescue StandardError
        [ nil, true ]
      end

      def resolve_state_file(stage, folder)
        preferred = STAGE_STATE_FILES[stage]
        if preferred
          candidate = File.join(folder, preferred)
          return candidate if confined_regular_file?(candidate, folder)
        end

        %w[task.md pr.md].each do |fallback|
          candidate = File.join(folder, fallback)
          return candidate if confined_regular_file?(candidate, folder)
        end
        nil
      end

      def read_closure_reason(folder, pr_frontmatter)
        receipt_path = File.join(folder, "closure.json")
        if confined_regular_file?(receipt_path, folder)
          doc = JSON.parse(File.read(receipt_path))
          reason = doc.is_a?(Hash) ? doc["reason"].to_s.strip : ""
          return reason unless reason.empty?
        end

        fm_reason = pr_frontmatter["closure_reason"].to_s.strip
        fm_reason.empty? ? nil : fm_reason
      rescue JSON::ParserError, SystemCallError, IOError
        nil
      end

      def latest_mtime(*paths, root:)
        mtimes = paths.compact.filter_map do |path|
          lstat = File.lstat(path)
          next if lstat.symlink?
          next unless path_within_root?(File.realpath(path), root)

          lstat.mtime.utc
        rescue SystemCallError
          nil
        end
        mtimes.max
      end

      def match_record(record, pr_number:, pr_url:, pr_identity:, branch:, is_fork:)
        return :pr_url if pr_url && record[:pr_url] == pr_url

        if pr_number && record[:pr_number] == pr_number &&
           (record[:pr_url].nil? || same_repo?(record[:pr_identity], pr_identity))
          return :pr_number
        end

        if !is_fork && !branch.empty? &&
           record[:pr_number].nil? && record[:pr_url].nil? &&
           record[:branch] == branch
          return :branch
        end

        nil
      end

      def same_repo?(left, right)
        return false unless left && right

        left.fetch("host").casecmp?(right.fetch("host")) &&
          left.fetch("repository").casecmp?(right.fetch("repository"))
      end

      def match_priority(kind)
        case kind
        when :pr_url then 0
        when :pr_number then 1
        else 2
        end
      end

      def build_correlation(record, matched_by:)
        stalled_review = record[:stage] == REVIEW_STAGE_DIR &&
                         (STALLED_REVIEW_MARKERS.include?(record[:marker]) || stale_by_age?(record[:last_activity_at]))

        status = if record[:borrowed_pr]
          :borrowed
        elsif record[:terminal]
          :archived_done
        elsif record[:stage] == FINALIZE_STAGE_DIR && record[:marker] == :complete
          :finalized
        elsif stalled_review
          :stalled_review
        else
          :active
        end

        Correlation.new(
          status: status,
          stage: record[:stage],
          slug: record[:slug],
          folder: record[:folder],
          workflow: record[:workflow],
          marker: record[:marker],
          marker_summary: record[:marker_summary],
          borrowed_pr: record[:borrowed_pr],
          ownership_unreadable: record[:ownership_unreadable],
          closure_reason: record[:closure_reason],
          recovery_command: stalled_review ? "hive task #{record[:slug]}" : nil,
          last_activity_at: record[:last_activity_at],
          matched_by: matched_by
        )
      end

      def stale_by_age?(timestamp)
        return false unless timestamp && @stale_days.positive?

        (@now - timestamp) >= (@stale_days * SECONDS_PER_DAY)
      end

      def untracked_correlation
        Correlation.new(
          status: :none,
          marker: :none,
          borrowed_pr: false,
          ownership_unreadable: false
        )
      end

      def positive_int(value)
        num = Integer(value, exception: false)
        num&.positive? ? num : nil
      end

      def utf8_strip(value)
        value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("").strip
      end

      def parse_pr_url(value)
        raw = utf8_strip(value)
        return nil if raw.empty?

        Hive::Gh.parse_pull_request_url(raw)
      end

      def canonical_url(value, parsed: nil)
        raw = utf8_strip(value)
        return nil if raw.empty?

        info = parsed || parse_pr_url(raw)
        info ? info.fetch("url") : raw
      end
    end
  end
end
