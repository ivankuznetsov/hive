require "digest"
require "fileutils"
require "open3"
require "securerandom"
require "socket"
require "tmpdir"
require "hive/atomic_file"
require "hive/config"
require "hive/secret_patterns"
require "hive/verify"
require "hive/verify/contract"
require "hive/verify/custody"
require "hive/verify/container_custody"

module Hive
  module Verify
    # Each session has one custody anchor. The controller journals its identity
    # before the adapter can create a process or a labelled container.
    class Runner
      SAFE_AMBIENT_KEYS = %w[PATH LANG LC_ALL LC_CTYPE TZ SSL_CERT_FILE SSL_CERT_DIR].freeze
      DEADLINES = { "info" => 15, "doctor" => 30, "cleanup" => 30 }.freeze
      PRIVATE_DIRS = %w[HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME XDG_RUNTIME_DIR TMPDIR].freeze
      attr_reader :source_root, :path, :data_dir, :allocated_port, :receipt, :launch_timeout_sec, :info

      def initialize(source_root:, config:, source_sha: nil, custody_root: nil, custody: Custody,
                     containers: nil, identity_guard: nil, self_proof_manifest: nil, cache_root: nil)
        @source_root = File.realpath(source_root)
        @path = PathResolver.resolve!(source_root: @source_root, config: config).path
        @launch_timeout_sec = config.dig("verify", "launch_timeout_sec") || 120
        @source_sha = source_sha || git("rev-parse", "HEAD").strip
        @custody_root = custody_root && File.expand_path(custody_root)
        @custody = custody
        @containers = containers
        @identity_guard = identity_guard
        @self_proof_manifest = self_proof_manifest
        @cache_root = cache_root
      end

      def active? = !@anchor.nil?
      def env = @receipt.fetch("env", {})
      def writable_paths = @receipt.fetch("writable_paths", [])

      def info!
        @info = Contract.info!(invoke("info", "--json"))
        @schema_family = Contract.schema_family(@info.fetch("schema"))
        @info
      end

      def negative_doctor_probe!(surfaces:)
        port = available_port if network?(surfaces)
        Dir.mktmpdir("hive-verify-negative-") do |dir|
          raw = invoke("doctor", *runtime_args(dir, port), "--json", expected_exit: 1)
          document = Contract.doctor!(raw, source_sha: @source_sha, schema_family: @schema_family)
          raise AdapterDefectError, "doctor accepted an empty data directory" if document.fetch("ok")
        end
        true
      end

      def launch!
        raise AdapterDefectError, "verification runtime already active" if active?
        info! unless @info
        @containers ||= ContainerCustody.discover
        @run_id = SecureRandom.hex(16)
        @allocated_port = available_port if network?(@info.fetch("surfaces"))
        @custody_root ||= Dir.mktmpdir("hive-verify-custody-").tap { @temporary_root = true }
        self.class.private_directory!(@custody_root)
        @session_dir = File.join(@custody_root, @run_id)
        Dir.mkdir(@session_dir, 0o700)
        @data_dir = File.join(@session_dir, "data")
        Dir.mkdir(@data_dir, 0o700)
        @anchor = start_session_anchor
        @record = @anchor.identity.merge(
          "run_id" => @run_id, "runtime_endpoint" => @containers.endpoint,
          "source_root" => @source_root, "adapter_path" => @path, "source_sha" => @source_sha,
          "allocated_port" => @allocated_port, "data_dir" => @data_dir, "resources" => []
        )
        persist!
        launch_in_session!
      rescue StandardError
        if active?
          cleanup!
        elsif @session_dir
          discard_session!
        end
        raise
      end

      def doctor!(instance_id: @receipt["instance_id"])
        raw = invoke("doctor", *runtime_args(@data_dir, @allocated_port), "--json")
        document = Contract.doctor!(raw, source_sha: @source_sha, instance_id:, schema_family: @schema_family)
        raise AdapterDefectError, "doctor reported an unhealthy runtime" unless document.fetch("ok")
        if document.key?("port") && document["port"] != @allocated_port
          raise AdapterDefectError, "doctor port differs from launch"
        end
        verify_listener!
        document
      end

      def restart!
        raise AdapterDefectError, "verification runtime is inactive" unless active?
        if @info.fetch("capabilities").include?("restart")
          restart_via_verb!
        else
          previous = @receipt["instance_id"]
          launch_in_session!
          ensure_fresh_instance_id!(previous)
          doctor!
        end
        @receipt
      end

      def cleanup!(proof_snapshots: {})
        return unless active?
        errors = []
        if @record
          collect_error(errors) { invoke("cleanup", *runtime_args(@data_dir, @allocated_port)) }
        end
        collect_error(errors) { @anchor.close! }
        @anchor = nil
        if @record
          collect_error(errors) { reconcile_containers! }
          collect_error(errors) { self.class.port_released!(@allocated_port) }
          collect_error(errors) { self.class.verify_proofs!(proof_snapshots || {}) }
        end
        # An unavailable inspector cannot attest removal. Keep its journal
        # for the next reconciliation, including resources created before ready.
        unless errors.any? { |error| error.is_a?(Hive::ConfigError) }
          discard_session!
        end
        raise(errors.find { |error| error.is_a?(Hive::ConfigError) } || errors.first) unless errors.empty?
        true
      end

      def self.verify_proofs!(proofs)
        proofs.each do |path, (bytes, digest)|
          File.open(path, File::RDONLY | File::NOFOLLOW) do |io|
            actual = Digest::SHA256.new
            raise AdapterDefectError, "invalid retained proof file" unless io.stat.file? && io.stat.size == bytes
            while (chunk = io.read(64 * 1024))
              actual.update(chunk)
            end
            unless actual.hexdigest == digest
              raise AdapterDefectError, "retained verification proof changed during cleanup"
            end
          end
        end
      rescue SystemCallError => e
        raise AdapterDefectError, "retained verification proof unavailable after cleanup: #{e.message}"
      end

      def self.private_directory!(path)
        FileUtils.mkdir_p(path, mode: 0o700)
        stat = File.lstat(path)
        unless path == File.realpath(path) && stat.directory? && stat.uid == Process.uid && (stat.mode & 0o077).zero?
          raise Hive::ConfigError, "unsafe verification custody directory"
        end
      end

      def self.port_released!(port)
        TCPServer.open("127.0.0.1", port, &:close) if port
      rescue Errno::EADDRINUSE
        raise AdapterDefectError, "verification port #{port} still in use after cleanup"
      end

      def self.reconcile_interrupted_runtimes!(custody_root:, source_root:, config:, identity_guard: nil,
                                               custody: Custody, containers: nil)
        return unless File.exist?(custody_root)
        private_directory!(custody_root)
        Dir.children(custody_root).sort.each do |run_id|
          raise Hive::ConfigError, "invalid verification custody entry" unless run_id.match?(/\A[a-f0-9]{32}\z/)
          session = File.join(custody_root, run_id)
          private_directory!(session)
          path = File.join(session, "custody.json")
          unless File.exist?(path) || File.symlink?(path)
            # No adapter can start until this receipt is durable.
            FileUtils.remove_entry_secure(session)
            next
          end
          record = File.open(path, File::RDONLY | File::NOFOLLOW) do |file|
            unless file.stat.file? && file.stat.uid == Process.uid && (file.stat.mode & 0o077).zero?
              raise Hive::ConfigError, "unsafe verification custody record"
            end
            JSON.parse(file.read(65_537), allow_duplicate_key: false)
          end
          unless record["run_id"] == run_id && record["source_root"] == File.realpath(source_root) &&
                 record["data_dir"] == File.join(session, "data") && record["adapter_path"].is_a?(String)
            raise Hive::ConfigError, "verification custody record contradicts its directory or source"
          end
          runner = new(source_root:, config: Hive::Config.with_explicit_verify_path(config, record.fetch("adapter_path")),
                       custody_root:, custody:, containers: containers || ContainerCustody.new(record.fetch("runtime_endpoint")),
                       identity_guard:)
          runner.send(:recover!, session, record)
        end
      rescue JSON::ParserError, KeyError, SystemCallError => e
        raise Hive::ConfigError, "verification custody reconciliation failed: #{e.message}"
      end

      private

      def recover!(session, record)
        @custody.reconcile!(record)
        @session_dir, @record = session, record
        @run_id, @allocated_port, @data_dir = record.values_at("run_id", "allocated_port", "data_dir")
        if @source_sha != record.fetch("source_sha")
          reconcile_containers!
          raise Hive::ConfigError, "interrupted adapter cleanup requires its recorded source commit"
        end
        @anchor = start_session_anchor
        @record.merge!(@anchor.identity)
        persist!
        cleanup!
      end

      def start_session_anchor
        @custody.start!(receipt_path: File.join(@session_dir, "anchor-exit"), run_id: @run_id,
                       runtime_endpoint: @containers.endpoint)
      end

      def persist!
        Hive::AtomicFile.write(File.join(@session_dir, "custody.json"), JSON.generate(@record), mode: 0o600)
      end

      def discard_session!
        FileUtils.remove_entry_secure(@session_dir) if @session_dir && File.directory?(@session_dir)
        Dir.rmdir(@custody_root) if @temporary_root
        @session_dir = @record = @receipt = nil
      end

      def reconcile_containers!
        @containers.cleanup!(resources: @record.fetch("resources"), run_id: @run_id)
      end

      def collect_error(errors)
        yield
      rescue StandardError => e
        errors << e
      end

      def launch_in_session!
        raw = invoke("launch", *runtime_args(@data_dir, @allocated_port))
        apply_launch_receipt!(raw)
      end

      def restart_via_verb!
        raw = invoke("restart", *runtime_args(@data_dir, @allocated_port))
        if raw.strip.empty?
          verify_listener!
          health = doctor!(instance_id: nil)
          @receipt = @receipt.merge("instance_id" => health["instance_id"]) if health.key?("instance_id")
        else
          apply_launch_receipt!(raw)
          doctor!
        end
      end

      def apply_launch_receipt!(raw)
        @receipt = Contract.launch!(raw, source_sha: @source_sha, allocated_port: @allocated_port,
                                    data_dir: @data_dir, surfaces: @info.fetch("surfaces"),
                                    schema_family: @schema_family)
        @record["resources"] |= @receipt.fetch("resources", [])
        persist!
        verify_listener!
        @receipt
      end

      def ensure_fresh_instance_id!(previous)
        return unless previous && previous == @receipt["instance_id"]

        raise AdapterDefectError, "restart reused the previous instance_id"
      end

      def verify_listener!
        return unless @allocated_port
        resources = @receipt.fetch("resources", [])
        owned = !resources.empty? && @containers.owns_listener?(resources:, run_id: @run_id, port: @allocated_port)
        @anchor.verify_listener!(@allocated_port, container_owned: owned)
      end

      def available_port
        TCPServer.open("127.0.0.1", 0) { |server| server.local_address.ip_port }
      end

      def runtime_args(dir, port)
        args = [ "--data-dir", dir ]
        args.concat([ "--port", port.to_s ]) if port
        args
      end

      def network?(surfaces)
        surfaces.intersect?(%w[web api])
      end

      def invoke(verb, *args, expected_exit: 0)
        baseline = checkout_snapshot unless @identity_guard
        adapter = Contract.adapter!(@source_root, @path)
        ephemeral = @custody.start! unless active?
        stdout, stderr, code = Dir.mktmpdir("hive-verify-verb-") do |dir|
          environment = ENV.to_h.slice(*SAFE_AMBIENT_KEYS)
          PRIVATE_DIRS.each do |key|
            environment[key] = File.join(dir, key.downcase)
            Dir.mkdir(environment[key], 0o700)
          end
          environment["PATH"] = [ File.dirname(RbConfig.ruby), environment["PATH"] ].compact.join(File::PATH_SEPARATOR)
          # A private HOME hides user-installed Ruby gems. Supply the resolved
          # installation paths so a Ruby adapter can locate its locked Bundler.
          environment["HIVE_VERIFY_RUBY_GEM_PATH"] = (Gem.path + Gem.loaded_specs.values.map(&:base_dir)).uniq.join(File::PATH_SEPARATOR)
          if @run_id
            environment["HIVE_VERIFY_RUN_ID"] = @run_id
            environment["VERIFY_RUN_ID"] = @run_id
          end
          environment["HIVE_VERIFY_SELF_PROOF_MANIFEST"] = @self_proof_manifest if @self_proof_manifest
          environment["HIVE_VERIFY_BUNDLE_CACHE_ROOT"] = @cache_root if @cache_root
          environment.merge!(@containers.environment) if @containers && @run_id
          (@anchor || ephemeral).run!(argv: [ adapter, verb, *args ], env: environment, chdir: @source_root,
                                      timeout: DEADLINES.fetch(verb, @launch_timeout_sec))
        end
        unless code == expected_exit
          raise AdapterDefectError, "#{verb} exited #{code}: #{Hive::SecretPatterns.redact(stderr).strip}"
        end
        stdout
      ensure
        begin
          ephemeral&.close!
        ensure
          diagnostic = $! && "#{verb}: #{Hive::SecretPatterns.redact($!.message)}"
          if @identity_guard
            @identity_guard.call(diagnostic)
          elsif baseline && baseline != checkout_snapshot
            raise AdapterDefectError, [ "checkout changed during #{verb}", diagnostic ].compact.join(". ")
          end
        end
      end

      def checkout_snapshot
        files = git("ls-files", "--cached", "--others", "--exclude-standard", "-z").split("\0").uniq.sort
        digest = Digest::SHA256.new
        files.each do |relative|
          path = File.join(@source_root, relative)
          stat = File.lstat(path)
          contents = if stat.file?
            Digest::SHA256.file(path).hexdigest
          elsif stat.symlink?
            File.readlink(path)
          end
          digest << [ relative, stat.mode, contents ].join("\0") << "\0"
        rescue Errno::ENOENT, Errno::ENOTDIR
          digest << relative << "\0missing\0"
        end
        [ git("rev-parse", "HEAD"), git("rev-parse", "--abbrev-ref", "HEAD"),
         git("ls-files", "--stage", "-v", "-z"), digest.hexdigest ]
      end

      def git(*args)
        stdout, stderr, status = Open3.capture3("git", "-C", @source_root, *args)
        raise Hive::ConfigError, "cannot inspect verification checkout: #{stderr.strip}" unless status.success?
        stdout
      end
    end
  end
end
