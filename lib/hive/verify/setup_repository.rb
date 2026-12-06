require "base64"
require "digest"
require "fileutils"
require "open3"
require "tempfile"
require "hive/atomic_file"
require "hive/secret_patterns"
require "hive/verify"

module Hive
  module Verify
    # Git plumbing used for isolated checkouts and exact-path publication.
    class SetupRepository
      attr_reader :root

      def initialize(root)
        @root = File.realpath(root)
      end

      def git(*args, input: "", environment: {})
        # Never let an enclosing git hook redirect a source operation into the
        # state index (or vice versa).
        env = ENV.keys.grep(/\AGIT_/).to_h { |key| [ key, nil ] }.merge(environment)
        out, err, status = Open3.capture3(
          env, "git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
          "--literal-pathspecs", "-C", root, *args, stdin_data: input, binmode: true
        )
        raise Hive::ConfigError, "verification setup git #{args.first}: #{Hive::SecretPatterns.redact(err)[0, 512]}" unless status.success?
        out
      end

      def head = git("rev-parse", "--verify", "HEAD").strip
      def ref = git("rev-parse", "--symbolic-full-name", "HEAD").strip
      # Index stat-cache timestamps may refresh during a read. Keep every
      # staged path, blob, mode, stage and extended flag (including add -N).
      def index
        git("ls-files", "--stage", "--debug", "-v", "-z").gsub(
          /\x00  ctime: [^\n]*\n  mtime: [^\n]*\n  dev: [^\n]*\n  uid: [^\n]*\n  size: [^\t]*\tflags: /) { "\0" }
      end
      def changed = git("diff", "--name-only", "--no-renames", "-z", "HEAD").split("\0") | git("ls-files", "--others", "-z").split("\0")
      def staged = git("diff", "--cached", "--name-only", "--no-renames", "-z").split("\0")
      def tracked = git("ls-tree", "-rz", "--name-only", "HEAD").split("\0")

      def independent_checkout(destination, sha)
        Dir.mkdir(destination, 0o700)
        copy = self.class.new(destination)
        copy.git("init", "--quiet")
        # A depth-one fetch transfers only this commit and its tree. Local
        # clone hardlinks, alternates, other branches and unreachable staged
        # blobs must never enter an author checkout.
        copy.git("-c", "protocol.file.allow=always", "fetch", "--quiet", "--no-tags", "--depth=1", root, sha)
        copy.git("checkout", "--quiet", "--detach", sha)
        File.unlink(File.join(destination, ".git", "FETCH_HEAD"))
        raise Hive::ConfigError, "independent checkout differs from requested commit" unless copy.head == sha
        copy
      end

      def path(relative)
        if relative.empty? || relative.match?(/[[:cntrl:]\\]/) ||
           relative.split("/", -1).any? { |part| [ "", ".", "..", ".git", ".hive-state" ].include?(part) }
          raise Hive::ConfigError, "unsafe verification setup path #{relative.inspect}"
        end
        current = root
        relative.split("/").each do |part|
          current = File.join(current, part)
          raise Hive::ConfigError, "symlink in verification setup path #{relative.inspect}" if File.symlink?(current)
          if current != File.join(root, relative) && File.exist?(current) && !File.directory?(current)
            raise Hive::ConfigError, "non-directory in verification setup path #{relative.inspect}"
          end
        end
        current
      end

      def image(relative)
        file = path(relative)
        return unless File.exist?(file)
        File.open(file, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |io|
          stat = io.stat
          unless stat.file? && stat.size <= 8 * 1024 * 1024
            raise Hive::ConfigError, "verification setup needs a bounded regular file: #{relative}"
          end
          { "mode" => stat.mode & 0o777, "bytes" => Base64.strict_encode64(io.read) }
        end
      end

      def write(relative, image)
        file = path(relative)
        if image
          parent = File.dirname(file)
          FileUtils.mkdir_p(parent)
          Tempfile.create([ ".verify-", ".tmp" ], parent) do |tmp|
            tmp.binmode
            tmp.write(Base64.strict_decode64(image.fetch("bytes")))
            tmp.flush
            tmp.chmod(image.fetch("mode"))
            tmp.fsync
            File.rename(tmp.path, file)
          end
        elsif File.exist?(file)
          File.unlink(file)
        end
        Hive::AtomicFile.fsync_directory(File.dirname(file)) if File.directory?(File.dirname(file))
      end

      def index_image(relative)
        row = git("ls-files", "--stage", "-v", "-z", "--", relative)
        return if row.empty?
        rows = row.split("\0")
        tag, mode, oid, stage = rows.first.split("\t", 2).first.split
        raise Hive::ConfigError, "unmerged index entry at #{relative}" unless rows.one? && stage == "0"
        if Integer(git("cat-file", "-s", oid)) > 8 * 1024 * 1024
          raise Hive::ConfigError, "oversized staged verification file #{relative}"
        end
        bytes = git("cat-file", "blob", oid)
        entry = { "mode" => mode, "oid" => oid, "tag" => tag, "bytes" => Base64.strict_encode64(bytes) }
        flags = git("ls-files", "--debug", "-z", "--", relative).split("\0", 2).last[/flags: (\h+)$/, 1]
        entry["intent"] = true if (Integer(flags, 16) & 0x20000000).positive?
        entry
      end

      def index_entry(image)
        return unless image
        oid = git("hash-object", "-w", "--stdin", input: Base64.strict_decode64(image.fetch("bytes"))).strip
        { "mode" => (image.fetch("mode") & 0o111).zero? ? "100644" : "100755",
          "oid" => oid, "tag" => "H", "bytes" => image.fetch("bytes") }
      end

      def set_index(relative, entry, environment: {})
        unless entry
          git("update-index", "--force-remove", "--", relative, environment:)
          return
        end
        oid = git("hash-object", "-w", "--stdin", input: Base64.strict_decode64(entry.fetch("bytes"))).strip
        raise Hive::ConfigError, "invalid index blob in verification recovery record" unless oid == entry.fetch("oid")
        if entry["intent"]
          # add -N derives its mode from a real file. Use a private worktree
          # to restore this flag even if the user's working file is absent.
          require "tmpdir"
          Dir.mktmpdir("hive-index-intent-") do |temp|
            worktree = self.class.new(temp)
            worktree.write(relative, { "bytes" => "", "mode" => entry.fetch("mode").to_i(8) & 0o777 })
            git("update-index", "--force-remove", "--", relative, environment:)
            git("add", "--intent-to-add", "--force", "--", relative,
                environment: environment.merge("GIT_WORK_TREE" => temp,
                                                "GIT_DIR" => git("rev-parse", "--absolute-git-dir").strip))
          end
        else
          git("update-index", "--add", "--cacheinfo", entry.fetch("mode"), oid, relative, environment:)
        end
        tag = entry.fetch("tag")
        git("update-index", "--skip-worktree", "--", relative, environment:) if tag.upcase == "S"
        git("update-index", "--assume-unchanged", "--", relative, environment:) if tag == tag.downcase
      end
    end
  end
end
