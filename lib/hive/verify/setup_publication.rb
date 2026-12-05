require "json"
require "tmpdir"
require "yaml"
require "hive/lock"
require "hive/verify/setup_manifest"

module Hive
  module Verify
    # The journal lives in the state worktree's private Git directory. Both
    # commit IDs are prepared before either ref moves, so even SIGKILL between
    # the ref updates leaves exact, recognizable before and after states.
    class SetupPublication
      CONFIG = "config.yml"
      OWNERSHIP = SetupManifest::STATE_FILE

      def initialize(source:, state:, manifest:, commit:)
        @source, @state = source, state
        @manifest, @commit = manifest, commit
      end

      def observe!
        check_worktrees!
        Hive::Lock.with_commit_lock(@state.root) do
          recover!
          observation
        end
      end

      def publish!(observation:, images:, new_claims:, verify:)
        check_worktrees!
        Hive::Lock.with_commit_lock(@state.root) do
          recover!
          current = self.observation
          unless current.except(:manifest_reader) == observation.except(:manifest_reader)
            raise Hive::ConfigError, "verification setup observation changed during self-proof"
          end
          validate_paths!(current, images, new_claims)
          source_index = images.transform_values { |image| @source.index_entry(image) } if @commit
          source = prepare(@source, ref: current[:head_ref], head: current[:head_sha], before: current[:manifest],
                           images: images, staging: source_index, committing: source_index)
          state = prepare_state(current, images, verify)
          record = { "version" => 1, "source" => source, "state" => state }
          # Recheck all preimages after constructing the two commit objects.
          # No live index, working file or ref has been changed yet.
          check_images!(record, recover: false)
          unless @source.index == current[:pre_index_snapshot] && @state.index == current[:pre_state_index_snapshot]
            raise Hive::ConfigError, "verification setup index changed during publication"
          end
          install_journal(record)
          begin
            apply_work(@source, source)
            apply_work(@state, state)
            apply_index(@source, source)
            apply_index(@state, state)
            move_head(@state, state, "head", "next_head")
            move_head(@source, source, "head", "next_head")
            clear_journal
          rescue StandardError, Interrupt
            recover!
            raise
          end
        end
      end

      private

      def check_worktrees!
        dirs = [ @source, @state ].map do |repo|
          unless File.realpath(repo.git("rev-parse", "--show-toplevel").strip) == repo.root
            raise Hive::ConfigError, "verification setup requires separate source and state Git worktrees"
          end
          File.realpath(repo.git("rev-parse", "--absolute-git-dir").strip)
        end
        raise Hive::ConfigError, "verification setup requires separate source and state indexes" if dirs[0] == dirs[1]
        if @source.ref != "HEAD" && @source.ref == @state.ref &&
           @source.git("rev-parse", "--path-format=absolute", "--git-common-dir") == @state.git("rev-parse", "--path-format=absolute", "--git-common-dir")
          raise Hive::ConfigError, "verification setup worktrees cannot share a branch"
        end
        @journal = File.join(dirs.last, "hive-verify-publication.json")
      end

      def observation
        state_files = [ CONFIG, OWNERSHIP ].to_h { |path| [ path, @state.image(path) ] }
        raise Hive::ConfigError, "verification setup requires .hive-state/config.yml" unless state_files.fetch(CONFIG)
        # A previous process might have crashed after replacing the ownership
        # file. Always derive the authority again after recovery, under lock.
        config = YAML.safe_load(Base64.strict_decode64(state_files.fetch(CONFIG).fetch("bytes"))) || {}
        unless config.is_a?(Hash) && config.fetch("verify", {}).is_a?(Hash)
          raise Hive::ConfigError, "verification setup requires a YAML config mapping"
        end
        manifest = SetupManifest.new(@source, @state, config.fetch("verify", {}).fetch("path", @manifest.adapter))
        baseline = manifest.baseline
        manifest.bounded!(baseline)
        unmerged = @source.git("ls-files", "--unmerged", "-z").split("\0").map { |row| row.split("\t", 2).last }
        if (@commit && !unmerged.empty?) || unmerged.any? { |path| manifest.within?(path) }
          raise Hive::ConfigError, "unmerged source index in verification setup"
        end
        unless @state.git("ls-files", "--unmerged", "-z", "--", CONFIG, OWNERSHIP).empty?
          raise Hive::ConfigError, "unmerged verification setup state index"
        end
        staged = @source.git("diff", "--cached", "--ita-visible-in-index", "--no-renames", "--name-only", "-z").split("\0") if @commit
        if staged&.any? { |path| !manifest.within?(path) }
          raise Hive::ConfigError, "--commit requires zero unrelated staged files"
        end
        {
          head_ref: @source.ref, head_sha: @source.head, manifest: baseline, manifest_reader: manifest,
          pre_index_snapshot: @source.index, pre_state_index_snapshot: @state.index,
          state_head_ref: @state.ref, state_head_sha: @state.head, config_baseline: state_files, staged: staged
        }
      rescue Psych::Exception => e
        raise Hive::ConfigError, "invalid verification setup config: #{e.message}"
      end

      def validate_paths!(obs, images, claims)
        manifest = obs.fetch(:manifest_reader)
        manifest.bounded!(images)
        if @commit && !(obs.fetch(:staged) - images.keys).empty?
          raise Hive::ConfigError, "--commit requires all staged files to belong to the proved manifest"
        end
        unless (obs.fetch(:manifest).keys - images.keys).empty? &&
               images.keys.all? { |path| manifest.within?(path) || claims.include?(path) }
          raise Hive::ConfigError, "verification setup proposal does not match its ownership manifest"
        end
        # ls-files includes intent-to-add and every unmerged stage. An indexed
        # ancestor also blocks a new file even when absent on the filesystem.
        indexed = @source.git("ls-files", "-z").split("\0")
        claims.each do |path|
          file = @source.path(path)
          if File.exist?(file) || indexed.any? { |entry| entry == path || entry.start_with?(path + "/") || path.start_with?(entry + "/") }
            raise Hive::ConfigError, "new verification path already exists in the source worktree or index: #{path}"
          end
        end
      end

      def prepare_state(obs, images, verify)
        # Apply the verify setting independently to HEAD, the index and the
        # worktree. Their unrelated YAML fields may have three distinct values.
        working = { CONFIG => with_verify(obs.fetch(:config_baseline).fetch(CONFIG), verify) }
        head_config = head_image(@state, obs.fetch(:state_head_sha), CONFIG)
        index_config = @state.index_image(CONFIG)
        committed = { CONFIG => @state.index_entry(with_verify(head_config, verify)) }
        staged = if index_config
                   @state.index_entry(with_verify(work_image(index_config), verify))
        elsif head_config.nil?
                   committed.fetch(CONFIG)
        end
        index = { CONFIG => staged }
        unless obs.fetch(:manifest_reader).dedicated?
          paths = images.select { |_path, image| image }.keys.sort
          contents = JSON.pretty_generate("verify_path" => obs.fetch(:manifest_reader).adapter, "paths" => paths) + "\n"
          working[OWNERSHIP] = { "mode" => 0o644, "bytes" => Base64.strict_encode64(contents) }
          committed[OWNERSHIP] = index[OWNERSHIP] = @state.index_entry(working[OWNERSHIP])
        end
        prepare(@state, ref: obs[:state_head_ref], head: obs[:state_head_sha], before: obs[:config_baseline],
                images: working, staging: index, committing: committed)
      end

      def with_verify(image, verify)
        content = image ? Base64.strict_decode64(image.fetch("bytes")).force_encoding(Encoding::UTF_8) : ""
        config = YAML.safe_load(content) || {}
        raise Hive::ConfigError, "verification setup requires a YAML config mapping" unless config.is_a?(Hash)
        return image if image && config["verify"] == verify

        # Keep the project's comments, ordering and formatting outside the
        # changed setting. The parsed result also covers flow-style YAML.
        parsed = Psych.parse(content)
        root = parsed ? parsed.root : nil
        lines = content.lines
        node = root&.children&.each_slice(2)&.find { |key, _value| key.respond_to?(:value) && key.value == "verify" }
        new_field = YAML.dump({ "verify" => verify }).delete_prefix("---\n")
        if root.is_a?(Psych::Nodes::Mapping) && root.style == Psych::Nodes::Mapping::FLOW
          # Psych positions are character offsets. Replace only the named
          # entry, including in an inline mapping following a comment block.
          offset = ->(line, column) { lines.take(line).sum(&:size) + column }
          field = %("verify": #{JSON.generate(verify)})
          if node
            key, value = node
            content[offset.call(key.start_line, key.start_column)...offset.call(value.end_line, value.end_column)] = field
          else
            field += ", " unless root.children.empty?
            content.insert(offset.call(root.start_line, root.start_column) + 1, field)
          end
          lines = [ content ]
        elsif node && root.style == Psych::Nodes::Mapping::BLOCK && node.first.start_column.zero?
          key, last = node
          while last.children && !last.children.empty? && last.style == Psych::Nodes::Mapping::BLOCK
            last = last.children.last
          end
          finish = last.end_line + (last.end_column.zero? ? 0 : 1)
          lines[key.start_line...finish] = [ new_field ]
        elsif root.is_a?(Psych::Nodes::Mapping) && root.style == Psych::Nodes::Mapping::BLOCK && !node
          lines.insert(root.start_line, new_field)
        elsif root.nil?
          lines << "\n" unless content.empty? || content.end_with?("\n")
          lines << new_field
        end
        updated = lines.join
        expected = config.merge("verify" => verify)
        updated = YAML.dump(expected) unless YAML.safe_load(updated) == expected
        { "mode" => image&.fetch("mode") || 0o644, "bytes" => Base64.strict_encode64(updated) }
      rescue Psych::Exception => e
        raise Hive::ConfigError, "invalid verification setup config: #{e.message}"
      end

      def head_image(repo, head, path)
        row = repo.git("ls-tree", "-z", head, "--", path)
        return if row.empty?
        mode, type, oid = row.split("\t", 2).first.split
        raise Hive::ConfigError, "verification setup expects a regular #{path}" unless type == "blob" && %w[100644 100755].include?(mode)
        raise Hive::ConfigError, "oversized verification setup config" if Integer(repo.git("cat-file", "-s", oid)) > 8 * 1024 * 1024
        { "mode" => mode.to_i(8) & 0o777, "bytes" => Base64.strict_encode64(repo.git("cat-file", "blob", oid)) }
      end

      def work_image(index)
        { "mode" => index.fetch("mode").to_i(8) & 0o777, "bytes" => index.fetch("bytes") }
      end

      def prepare(repo, ref:, head:, before:, images:, staging:, committing:)
        missing_dirs = []
        paths = images.to_h do |path, after|
          parent = File.dirname(path)
          while after && !before[path] && parent != "." && !File.directory?(repo.path(parent))
            missing_dirs << parent
            parent = File.dirname(parent)
          end
          index = repo.index_image(path)
          [ path, { "work" => before[path], "next_work" => after, "index" => index, "next_index" => staging ? staging.fetch(path) : index } ]
        end
        {
          "root" => repo.root, "ref" => ref, "head" => head,
          "next_head" => committing ? prepare_commit(repo, head, committing) : head,
          "paths" => paths, "missing_dirs" => missing_dirs.uniq
        }
      end

      def prepare_commit(repo, head, entries)
        Dir.mktmpdir("hive-verify-index") do |tmp|
          env = { "GIT_INDEX_FILE" => File.join(tmp, "index") }
          repo.git("read-tree", head, environment: env)
          entries.each { |path, entry| repo.set_index(path, entry, environment: env) }
          tree = repo.git("write-tree", environment: env).strip
          return head if tree == repo.git("rev-parse", "#{head}^{tree}").strip
          repo.git("commit-tree", tree, "-p", head, "-m", "hive: set up project verification").strip
        end
      end

      def install_journal(record)
        Hive::AtomicFile.create(@journal, JSON.generate(record), mode: 0o600)
      end

      def clear_journal
        File.unlink(@journal)
        Hive::AtomicFile.fsync_directory(File.dirname(@journal))
      end

      def apply_work(repo, section)
        section.fetch("paths").each do |path, entry|
          repo.write(path, entry["next_work"]) unless entry["work"] == entry["next_work"]
        end
      end

      def apply_index(repo, section)
        section.fetch("paths").each do |path, entry|
          repo.set_index(path, entry["next_index"]) unless entry["index"] == entry["next_index"]
        end
      end

      def move_head(repo, section, from, to)
        before, after = section.values_at(from, to)
        return if before == after
        raise Hive::ConfigError, "verification setup branch changed" unless repo.ref == section.fetch("ref")
        repo.git("update-ref", "-m", "hive: project verification", "HEAD", after, before)
      end

      def recover!
        return unless File.exist?(@journal) || File.symlink?(@journal)
        record = File.open(@journal, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |io|
          stat = io.stat
          unless stat.file? && stat.uid == Process.uid && (stat.mode & 0o077).zero?
            raise Hive::ConfigError, "unsafe verification setup recovery record"
          end
          JSON.parse(io.read)
        end
        raise Hive::ConfigError, "unknown verification recovery record version" unless record.fetch("version") == 1
        check_images!(record, recover: true)
        each_repo(record) do |repo, section|
          move_head(repo, section, "next_head", "head") unless repo.head == section.fetch("head")
          section.fetch("paths").each do |path, entry|
            unless repo.index_image(path) == entry["index"]
              original = entry["index"]
              if original && (original["intent"] || original.fetch("tag") != "H")
                # Recreating extended flags takes several Git commands. Record
                # the one path for which an interrupted flag restore is legal.
                record["restoring_flags"] = [ repo.root, path ]
                Hive::AtomicFile.write(@journal, JSON.generate(record), mode: 0o600)
                Hive::AtomicFile.fsync_directory(File.dirname(@journal))
              end
              repo.set_index(path, original)
            end
            repo.write(path, entry["work"]) unless repo.image(path) == entry["work"]
          end
          section.fetch("missing_dirs").sort_by { |path| -path.count("/") }.each do |path|
            dir = repo.path(path)
            Dir.rmdir(dir) if File.directory?(dir) && Dir.empty?(dir)
          end
        end
        clear_journal
      rescue JSON::ParserError, KeyError => e
        raise Hive::ConfigError, "invalid verification setup recovery record: #{e.message}"
      end

      def check_images!(record, recover:)
        each_repo(record) do |repo, section|
          heads = recover ? section.values_at("head", "next_head") : [ section.fetch("head") ]
          unless repo.root == section.fetch("root") && repo.ref == section.fetch("ref") && heads.include?(repo.head)
            raise Hive::ConfigError, "verification setup repository or HEAD changed"
          end
          section.fetch("paths").each do |path, entry|
            work = repo.image(path)
            index = repo.index_image(path)
            known_work = work == entry["work"] || (recover && work == entry["next_work"])
            known_index = index == entry["index"] || (recover && index == entry["next_index"])
            if recover && record["restoring_flags"] == [ repo.root, path ]
              original = entry.fetch("index")
              known_index ||= (original["intent"] && index.nil?) ||
                              (index && %w[H S].include?(index["tag"]) && index.except("tag") == original.except("tag"))
            end
            next if known_work && known_index

            raise Hive::ConfigError, "verification setup refuses to overwrite changed path #{path}"
          end
        end
      end

      def each_repo(record)
        yield @source, record.fetch("source")
        yield @state, record.fetch("state")
      end
    end
  end
end
