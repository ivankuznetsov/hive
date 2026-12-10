require "find"
require "json"
require "hive/verify/setup_repository"

module Hive
  module Verify
    # A dedicated verification tree has directory-wide ownership. A custom
    # path in a shared tree has only the exact paths in the state manifest.
    class SetupManifest
      STATE_FILE = "verify-manifest.json".freeze
      DEDICATED_DIRECTORIES = PathResolver::DEDICATED_DIRECTORIES
      attr_reader :adapter, :directory, :source_root, :state_root

      def initialize(source, state, adapter)
        @source = source
        @source_root = source.root
        @state_root = state.root
        @adapter = adapter
        source.path(adapter)
        @directory = File.dirname(adapter)
        @dedicated = DEDICATED_DIRECTORIES.include?(directory)
        @owned = []
        return if @dedicated

        # An unstaged or staged state file cannot expand the set of source
        # documents Hive owns. Only the published state commit confers it.
        entry = state.git("ls-tree", "HEAD", "--", STATE_FILE)
        return if entry.empty?
        raise Hive::ConfigError, "invalid committed verification ownership manifest" unless entry.start_with?("100644 blob ")
        size = Integer(state.git("cat-file", "-s", "HEAD:#{STATE_FILE}"))
        raise Hive::ConfigError, "oversized verification ownership manifest" if size > 128 * 1024
        document = JSON.parse(state.git("show", "HEAD:#{STATE_FILE}"))
        if document.fetch("verify_path") == adapter
          @owned = document.fetch("paths")
          unless @owned.is_a?(Array) && @owned.all? { |file| file.is_a?(String) && (file == adapter || doc_path?(file)) }
            raise Hive::ConfigError, "invalid verification ownership manifest"
          end
        end
      rescue JSON::ParserError, KeyError, TypeError => e
        raise Hive::ConfigError, "invalid verification ownership manifest: #{e.message}"
      end

      def dedicated? = @dedicated
      def within?(file) = dedicated? ? file.start_with?("#{directory}/") : (@owned.include?(file) || file == adapter)
      def relative_to_repo(name) = directory == "." ? name : File.join(directory, name)

      def baseline
        names = @source.tracked.select { |file| within?(file) }
        if dedicated?
          root = @source.path(directory)
          names |= files_under(@source, directory) if File.exist?(root)
        else
          names |= @owned | [ adapter ]
        end
        names.to_h { |file| [ file, @source.image(file) ] }
      end

      def proposal(output, baseline)
        files = files_under(output)
        validate_count!(files)
        images = (files | baseline.keys).to_h { |file| [ file, output.image(file) ] }
        bounded!(images)
        readme = relative_to_repo("features/README.md")
        contents = images[readme]
        raise Hive::ConfigError, "verification setup requires #{readme}" unless contents
        links = Base64.strict_decode64(contents.fetch("bytes")).scan(/\]\((?:\.\/)?([a-z0-9][a-z0-9_-]*\.md)\)/i).flatten.uniq
        journeys = links.map { |name| relative_to_repo("features/#{name}") }.select { |file| images[file] }
        raise Hive::ConfigError, "feature index must link to a verification journey" if journeys.empty?

        tracked = @source.tracked
        new_claims = files.reject { |file| tracked.include?(file) || @owned.include?(file) || (dedicated? && baseline[file]) }
        unless dedicated?
          allowed = [ adapter, relative_to_repo("SKILL.md"), readme, *journeys ]
          files.each do |file|
            next if within?(file) || (allowed.include?(file) && !tracked.include?(file))
            raise Hive::ConfigError, "path outside verification setup ownership: #{file}"
          end
        else
          outside = files.reject { |file| within?(file) }
          raise Hive::ConfigError, "path outside verification setup ownership: #{outside.first}" unless outside.empty?
        end
        [ images, new_claims, journeys ]
      end

      def descriptor(sha, images, new_claims, journeys)
        files = images.transform_values do |image|
          next unless image
          { "mode" => image.fetch("mode"), "sha256" => Digest::SHA256.hexdigest(Base64.strict_decode64(image.fetch("bytes"))) }
        end
        { "source_sha" => sha, "verify_path" => adapter, "files" => files,
          "journeys" => journeys, "new_journeys" => (dedicated? ? [] : new_claims & journeys) }
      end

      def bounded!(images)
        validate_count!(images)
        if images.values.compact.sum { |image| image.fetch("bytes").bytesize } > 32 * 1024 * 1024
          raise Hive::ConfigError, "verification setup manifest exceeds 32 MiB"
        end
      end

      private

      def doc_path?(file)
        file == relative_to_repo("SKILL.md") ||
          /\A#{Regexp.escape(relative_to_repo("features/"))}(?:README|[a-z0-9][a-z0-9_-]*)\.md\z/i.match?(file)
      end

      def files_under(repo, prefix = nil)
        root = prefix ? repo.path(prefix) : repo.root
        files = []
        Find.find(root, ignore_error: false) do |entry|
          next if File.lstat(entry).directory?
          relative = entry.delete_prefix(repo.root + "/")
          repo.path(relative)
          files << relative
          validate_count!(files)
        end
        files
      end

      def validate_count!(files)
        raise Hive::ConfigError, "verification setup manifest exceeds 512 files" if files.length > 512
      end
    end
  end
end
