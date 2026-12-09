require "tmpdir"
require "hive/config"
require "hive/verify/setup_manifest"

module Hive
  module Verify
    # Author, proof, and publication each see a different checkout. Only the
    # controller copies bytes between them, using an exact per-file manifest.
    class Setup
      def initialize(source_root:, config:, agent: nil, force: false, commit: false, author: nil, proof: nil)
        @source = SetupRepository.new(source_root)
        @config = config
        @agent = agent
        @force = force
        @commit = commit
        @author = author
        @proof = proof
      end

      def call
        require "hive/verify/setup_publication"
        require "hive/verify/setup_author" unless @author
        require "hive/verify/setup_proof" unless @proof

        state = state_repository!
        resolved_path = resolve_setup_path!(@config)
        reader = SetupManifest.new(@source, state, resolved_path)
        publication = SetupPublication.new(source: @source, state:, manifest: reader, commit: @commit)
        observed = publication.observe!
        unless @force || @source.git("status", "--porcelain=v1", "--untracked-files=normal").empty?
          raise Hive::ConfigError, "verification setup requires a clean working tree, including untracked files (or --force)"
        end
        config = Hive::Config.load(@source.root)
        Doctor.producer!(config)
        resolved_after = resolve_setup_path!(config)
        verify = config.fetch("verify").merge("path" => resolved_after)
        manifest = observed.fetch(:manifest_reader)
        raise Hive::ConfigError, "verification path changed during setup" unless manifest.adapter == resolved_after
        sha = observed.fetch(:head_sha)
        before = observed.fetch(:manifest)
        manifest.bounded!(before)
        author = @agent || config.dig("execute", "agent") || "codex"

        Dir.mktmpdir("hive-verify-init-") do |scratch|
          checkout = @source.independent_checkout(File.join(scratch, "author"), sha)
          if File.exist?(File.join(checkout.root, ".hive-state")) || File.symlink?(File.join(checkout.root, ".hive-state"))
            raise Hive::ConfigError, "author checkout contains tracked .hive-state"
          end
          outdir = File.join(scratch, "output")
          Dir.mkdir(outdir, 0o700)
          output = SetupRepository.new(outdir)
          before.each do |file, image|
            checkout.write(file, image)
            output.write(file, image)
          end
          baseline = snapshot(checkout)
          (@author || SetupAuthor).call(checkout:, output:, config:, agent: author, manifest:)
          assert_snapshot!(checkout, baseline, "author")
          images, claims, journeys = manifest.proposal(output, before)

          proof_checkout = @source.independent_checkout(File.join(scratch, "proof"), sha)
          images.each { |file, image| proof_checkout.write(file, image) }
          descriptor = manifest.descriptor(sha, images, claims, journeys)
          manifest_path = File.join(scratch, "manifest.json")
          Hive::AtomicFile.write(manifest_path, JSON.generate(descriptor), mode: 0o400)
          baseline = snapshot(proof_checkout)
          (@proof || SetupProof).call(checkout: proof_checkout, config:, descriptor:, manifest_path:)
          assert_snapshot!(proof_checkout, baseline, "proof")
          publication.publish!(observation: observed, images:, new_claims: claims, verify:)
          { "ok" => true, "source_sha" => sha, "path" => manifest.adapter, "committed" => @commit,
            "files" => images.keys.sort }
        end
      end

      private

      def resolve_setup_path!(cfg)
        resolution = PathResolver.resolve!(source_root: @source.root, config: cfg)
        if resolution.standalone?
          raise Hive::ConfigError,
                "standalone verification adapter already exists at #{resolution.path} and is auto-discovered by Hive; " \
                "run `hive verify doctor` to validate it, or set verify.path explicitly in .hive-state/config.yml " \
                "to manage it with hive verify init"
        end
        resolution.path
      end

      def state_repository!
        @source.head
        path = File.join(@source.root, ".hive-state")
        unless !File.symlink?(path) && File.directory?(path) && File.file?(File.join(path, "config.yml"))
          raise Hive::ConfigError, "initialize this project with hive init before setting up verification"
        end
        state = SetupRepository.new(path)
        unless state.root == File.realpath(state.git("rev-parse", "--show-toplevel").strip) &&
            state.ref == "refs/heads/hive/state"
          raise Hive::ConfigError, ".hive-state must be an initialized hive/state checkout"
        end
        state
      end

      # Compare ignored and untracked files as well as the entire index.
      # git status alone cannot distinguish edits to an already dirty file.
      def snapshot(repo)
        files = repo.git("ls-files", "--cached", "--others", "-z").split("\0").uniq.sort
        digest = Digest::SHA256.new
        files.each do |file|
          path = File.join(repo.root, file)
          begin
            stat = File.lstat(path)
            data = if stat.file?
              Digest::SHA256.file(path).hexdigest
            elsif stat.symlink?
              File.readlink(path)
            end
            digest << [ file, stat.mode, data ].join("\0") << "\0"
          rescue Errno::ENOENT, Errno::ENOTDIR
            digest << file << "\0missing\0"
          end
        end
        [ repo.head, repo.ref, repo.index, digest.hexdigest ]
      end

      def assert_snapshot!(repo, baseline, phase)
        raise Hive::ConfigError, "#{phase} changed its frozen source, HEAD, or Git index" unless snapshot(repo) == baseline
      end
    end
  end
end
