require "fileutils"
require "digest"
require "json"
require "securerandom"
require "tempfile"
require "timeout"
require "uri"

module Hive
  module Artifacts
    # A narrow controller-owned command boundary in front of agent-browser.
    # Producers never receive the browser daemon socket. The gateway admits
    # browser interaction commands, constrains navigation to the issued
    # origin, and publishes screenshot/video output into the attempt root
    # without letting the daemon resolve producer-supplied filesystem paths.
    class BrowserGateway
      MAX_REQUEST_BYTES = 64 * 1024
      MAX_OUTPUT_BYTES = 256 * 1024
      COMMAND_TIMEOUT_SECONDS = 60
      MAX_ARGUMENTS = 64
      MAX_ARGUMENT_BYTES = 8 * 1024
      MAX_VIDEO_DURATION_SECONDS = 30
      AUTO_STOP_VIDEO_SECONDS = 25
      MEDIA_NAME = /\A[a-z][a-z0-9_-]{0,63}\.(?:png|webm)\z/
      ENV_KEY_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
      MIN_AMBIENT_SCRUB_BYTES = 4
      INTERACTION_COMMANDS = %w[
        snapshot click dblclick fill type press keydown keyup hover focus check
        uncheck select scroll scrollintoview wait get is find errors
      ].freeze
      SAFE_OPTIONS = %w[
        -i --interactive -c --compact --json --full --annotate --exact --name
      ].freeze
      GET_COMMANDS = %w[text html value attr title url count box styles].freeze

      class GatewayError < Hive::Error; end

      def initialize(environment:, argv_prefix:, writable_root:, origin:,
                     runner: nil, on_publish: nil, verify_env: {},
                     max_media_bytes: 256 * 1024 * 1024,
                     ffprobe_path: nil, video_duration_probe: nil,
                     recording_deadline_seconds: AUTO_STOP_VIDEO_SECONDS)
        @environment = environment.to_h
        @argv_prefix = Array(argv_prefix).map(&:to_s).freeze
        @writable_root = File.realpath(writable_root)
        @origin = URI.parse(origin.to_s)
        @runner = runner || method(:run_command)
        @on_publish = on_publish
        @verify_env_source = verify_env.respond_to?(:call) ? verify_env : normalize_verify_env(verify_env)
        @filled_secrets = []
        @max_media_bytes = Integer(max_media_bytes)
        @ffprobe_path = ffprobe_path&.to_s
        @video_duration_probe = video_duration_probe ||
          (@ffprobe_path && method(:probe_video_duration))
        @recording_deadline_seconds = Float(recording_deadline_seconds)
        unless @recording_deadline_seconds.positive? &&
               @recording_deadline_seconds <= MAX_VIDEO_DURATION_SECONDS
          raise ArgumentError, "recording deadline must be within the video duration limit"
        end
        @recording_mutex = Mutex.new
        @recording_timer = nil
        @pending_record = nil
      end

      def start!
        @private_root = Dir.mktmpdir("hive-browser-output-")
        File.chmod(0o700, @private_root)
        self
      rescue SystemCallError => e
        close
        raise GatewayError, "browser gateway is unavailable: #{e.message}"
      end

      def close
        clear_pending_record!
        remove_owned_root(@private_root)
        true
      rescue SystemCallError
        false
      ensure
        @private_root = nil
      end

      def call(argv)
        verify_env = nil
        argv = validate_argv!(argv)
        if argv.first == "fill-env"
          verify_env = current_verify_env
          stdout, stderr, status = execute_fill_env(argv, verify_env)
        else
          stdout, stderr, status = execute(argv)
        end
        note_action_after_auto_stop! unless argv.first == "record"
        {
          "ok" => status.zero?, "status" => status,
          "stdout" => bounded(scrub_output(stdout, verify_env: verify_env)),
          "stderr" => bounded(scrub_output(stderr, verify_env: verify_env))
        }
      rescue TypeError, GatewayError => e
        {
          "ok" => false, "status" => 64, "stdout" => "",
          "stderr" => bounded(scrub_output(e.message, verify_env: verify_env))
        }
      rescue StandardError
        {
          "ok" => false, "status" => 70, "stdout" => "",
          "stderr" => "browser gateway command failed"
        }
      end

      def collect_page_errors!
        stdout, _stderr, status = execute(%w[errors --json])
        payload = JSON.parse(bounded(stdout)) if status.zero?
        errors = payload.dig("data", "errors") if payload.is_a?(Hash) && payload["success"] == true
        return scrub_value(errors) if errors.is_a?(Array)

        raise Hive::ConfigError, "browser page errors could not be inspected"
      rescue Hive::ConfigError
        raise
      rescue StandardError
        raise Hive::ConfigError, "browser page errors could not be inspected"
      end

      private

      def validate_argv!(value)
        argv = Array(value)
        unless value.is_a?(Array) && argv.any? && argv.length <= MAX_ARGUMENTS
          raise GatewayError, "browser command has an invalid argument count"
        end
        argv = argv.map do |argument|
          text = argument.to_s
          if text.empty? || text.bytesize > MAX_ARGUMENT_BYTES || text.include?("\0") ||
             text.match?(/[\r\n]/)
            raise GatewayError, "browser command contains an invalid argument"
          end
          text
        end
        command = argv.first
        return validate_open!(argv) if command == "open"
        return validate_screenshot!(argv) if command == "screenshot"
        return validate_record!(argv) if command == "record"
        return validate_fill_env!(argv) if command == "fill-env"
        unless INTERACTION_COMMANDS.include?(command)
          raise GatewayError, "browser command #{command.inspect} is not admitted"
        end
        if command == "errors" && argv != %w[errors] && argv != %w[errors --json]
          raise GatewayError, "only read-only browser errors are admitted"
        end
        if command == "get" && !GET_COMMANDS.include?(argv[1])
          raise GatewayError, "browser get command is not admitted"
        end
        unknown_options = argv.grep(/\A-/) - SAFE_OPTIONS
        unless unknown_options.empty?
          raise GatewayError,
                "browser command options are not admitted: #{unknown_options.join(', ')}"
        end
        argv
      end

      def validate_open!(argv)
        raise GatewayError, "browser open requires one issued-origin URL" unless argv.length == 2

        validate_url!(argv.last)
        argv
      end

      def validate_screenshot!(argv)
        options = argv.drop(2)
        unless argv.length.between?(2, 4) &&
               options.uniq.length == options.length &&
               options.all? { |item| %w[--full --annotate].include?(item) }
          raise GatewayError,
                "browser screenshot requires NAME.png and optional --full/--annotate"
        end
        name = safe_media_name!(argv.fetch(1), extension: ".png")
        [ "screenshot", private_media_path(name), *argv.drop(2) ]
      end

      def validate_record!(argv)
        action = argv[1]
        if action == "stop"
          raise GatewayError, "browser record stop takes no arguments" unless argv.length == 2
          unless @recording_mutex.synchronize { @pending_record }
            raise GatewayError, "browser recording is not active"
          end
          return argv
        end
        unless action == "start" && argv.length.between?(3, 4)
          raise GatewayError, "browser record requires start NAME.webm [URL] or stop"
        end

        name = safe_media_name!(argv.fetch(2), extension: ".webm")
        validate_url!(argv.fetch(3)) if argv[3]
        abandoned_private = nil
        private_path = nil
        @recording_mutex.synchronize do
          if @pending_record
            raise GatewayError, "browser recording is already active" unless @pending_record[:auto_stopped]

            cancel_recording_deadline_locked!
            abandoned_private = @pending_record[:private]
          end
          private_path = private_media_path(name)
          @pending_record = {
            name: name,
            private: private_path,
            public: public_media_path(name),
            auto_stopped: false,
            actions_after_auto_stop: 0
          }
        end
        remove_private_file(abandoned_private) if abandoned_private
        [ "record", "start", private_path, *argv.drop(3) ]
      end

      def validate_fill_env!(argv)
        unless argv.length == 3
          raise GatewayError, "browser fill-env requires SELECTOR and ENV_KEY"
        end
        selector = argv.fetch(1)
        env_key = argv.fetch(2)
        if selector.start_with?("-")
          raise GatewayError, "browser fill-env selector must not start with '-'"
        end
        unless env_key.match?(ENV_KEY_NAME)
          raise GatewayError, "browser fill-env key #{env_key.inspect} is invalid"
        end
        argv
      end

      def execute_fill_env(argv, verify_env)
        selector = argv.fetch(1)
        env_key = argv.fetch(2)
        value = resolve_verify_env_value!(verify_env, env_key)
        @filled_secrets << value unless @filled_secrets.include?(value)
        payload = JSON.generate([ [ "fill", selector, value ] ])
        stdout, stderr, status = @runner.call(
          @environment, @argv_prefix + %w[batch --bail], stdin_data: payload
        )
        [ stdout.to_s, stderr.to_s, Integer(status) ]
      end

      def resolve_verify_env_value!(verify_env, env_key)
        value = verify_env[env_key]
        if value.nil? || value.empty?
          raise GatewayError,
                "browser fill-env key #{env_key.inspect} is not available in verification environment"
        end
        if value.bytesize > MAX_ARGUMENT_BYTES || value.include?("\0")
          raise GatewayError, "browser fill-env value for #{env_key.inspect} is invalid"
        end
        value
      end

      def current_verify_env
        return @verify_env_source unless @verify_env_source.respond_to?(:call)

        normalize_verify_env(@verify_env_source.call)
      end

      def normalize_verify_env(source)
        source.to_h.each_with_object({}) do |(key, value), normalized|
          normalized[key.to_s.dup.freeze] = value.to_s.dup.freeze
        end.freeze
      end

      def scrub_output(source, verify_env: nil)
        text = source.to_s.dup.force_encoding(Encoding::UTF_8).scrub
        secrets = secret_values_for_scrubbing(verify_env)
        return text if secrets.empty?

        secrets.reduce(text) { |result, secret| result.gsub(secret, "[REDACTED]") }
      end

      def scrub_value(value)
        case value
        when String
          scrub_output(value)
        when Array
          value.map { |item| scrub_value(item) }
        when Hash
          value.transform_values { |item| scrub_value(item) }
        else
          value
        end
      end

      def secret_values_for_scrubbing(verify_env)
        raw = @filled_secrets.dup
        if verify_env
          verify_env.each_value do |value|
            raw << value if value.bytesize >= MIN_AMBIENT_SCRUB_BYTES
          end
        end
        candidates = raw.flat_map do |value|
          escaped = JSON.generate(value)[1..-2]
          escaped == value ? [ value ] : [ value, escaped ]
        end
        candidates.reject(&:empty?).uniq.sort_by { |value| -value.bytesize }
      end

      def validate_url!(source)
        uri = URI.parse(source.to_s)
        valid = uri.scheme == @origin.scheme && uri.host == @origin.host &&
          uri.port == @origin.port && uri.userinfo.nil?
        raise GatewayError, "browser navigation must stay on the issued origin" unless valid
      rescue URI::InvalidURIError
        raise GatewayError, "browser navigation URL is invalid"
      end

      def safe_media_name!(source, extension:)
        name = source.to_s
        unless name.match?(MEDIA_NAME) && name.end_with?(extension)
          raise GatewayError, "browser media name is invalid"
        end
        name
      end

      def private_media_path(name)
        File.join(@private_root, "#{SecureRandom.hex(12)}-#{name}")
      end

      def public_media_path(name)
        File.join(@writable_root, name)
      end

      def execute(argv)
        media = if argv.first == "screenshot"
          { private: argv.fetch(1), public: public_media_path(File.basename(argv.fetch(1)).sub(/\A[0-9a-f]{24}-/, "")) }
        elsif argv == %w[record stop]
          @recording_mutex.synchronize { @pending_record }
        end
        stdout, stderr, status = if argv == %w[record stop]
          stop_recording
        else
          @runner.call(@environment, @argv_prefix + argv)
        end
        if status.zero? && media
          begin
            validate_recording_duration!(media.fetch(:private)) if argv == %w[record stop]
            publish_media!(media.fetch(:private), media.fetch(:public))
            stdout = stdout.to_s.gsub(media.fetch(:private), media.fetch(:public))
          ensure
            # A successful `record stop` has already closed the browser's
            # recording even when duration validation or publication fails.
            # Clear the logical session so the producer can immediately make
            # a shorter replacement instead of getting "already active".
            clear_pending_record! if argv == %w[record stop]
          end
        elsif argv.first == "record" && argv[1] == "start" && !status.zero?
          clear_pending_record!
        elsif argv.first == "record" && argv[1] == "start"
          arm_recording_deadline!
        end
        [ stdout.to_s, stderr.to_s, Integer(status) ]
      end

      # Model latency is outside the producer's control: a model can issue a
      # timely `record stop` intent and spend minutes waiting for its next turn
      # while ffmpeg keeps capturing. Stop the browser process from the
      # controller, then retain its result until the producer's eventual stop
      # call publishes the private media through the normal validation path.
      # The five-second margin absorbs command startup and encoder finalization
      # without weakening the 30-second admission limit.
      def arm_recording_deadline!
        @recording_mutex.synchronize do
          cancel_recording_deadline_locked!
          recording = @pending_record
          @recording_timer = Thread.new(recording) do |expected|
            Thread.current.report_on_exception = false
            sleep(@recording_deadline_seconds)
            @recording_mutex.synchronize do
              next unless @pending_record.equal?(expected)

              result = @runner.call(@environment, @argv_prefix + %w[record stop])
              if Integer(result.fetch(2)).zero?
                expected[:stopped_result] = result
                expected[:auto_stopped] = true
              end
            rescue StandardError
              # A failed deadline stop remains retryable by the producer's
              # explicit stop call; the ordinary command boundary reports it.
              nil
            ensure
              @recording_timer = nil if @recording_timer == Thread.current
            end
          end
        end
      end

      def stop_recording
        @recording_mutex.synchronize do
          cancel_recording_deadline_locked!
          recording = @pending_record
          if recording&.key?(:stopped_result)
            stdout, stderr, status = recording.delete(:stopped_result)
            stdout = append_auto_stop_notice(
              stdout,
              name: recording.fetch(:name),
              missed: recording.fetch(:actions_after_auto_stop)
            )
            [ stdout, stderr, status ]
          else
            @runner.call(@environment, @argv_prefix + %w[record stop])
          end
        end
      end

      def note_action_after_auto_stop!
        @recording_mutex.synchronize do
          return unless @pending_record&.fetch(:auto_stopped, false)

          @pending_record[:actions_after_auto_stop] += 1
        end
      end

      def append_auto_stop_notice(stdout, name:, missed:)
        notice = if missed.positive?
          "WARNING: recording auto-stopped at the #{AUTO_STOP_VIDEO_SECONDS}s deadline " \
            "before record stop; #{missed} subsequent browser command(s) were NOT captured " \
            "in #{name} — retake a tighter or chained clip under a new filename."
        else
          "Note: recording auto-stopped at the #{AUTO_STOP_VIDEO_SECONDS}s deadline " \
            "before record stop (0 subsequent browser commands missed)."
        end
        "#{[ stdout.to_s.chomp, notice ].reject(&:empty?).join("\n")}\n"
      end

      def clear_pending_record!
        @recording_mutex.synchronize do
          cancel_recording_deadline_locked!
          @pending_record = nil
        end
      end

      def cancel_recording_deadline_locked!
        timer = @recording_timer
        @recording_timer = nil
        timer&.kill unless timer == Thread.current
      end

      def validate_recording_duration!(path)
        return unless @video_duration_probe

        duration = Float(@video_duration_probe.call(path), exception: false)
        unless duration&.positive? && duration.finite?
          raise GatewayError, "browser recording duration could not be inspected"
        end
        return if duration <= MAX_VIDEO_DURATION_SECONDS

        raise GatewayError,
              "browser recording exceeds #{MAX_VIDEO_DURATION_SECONDS} seconds; " \
              "record a shorter take"
      rescue GatewayError
        FileUtils.rm_f(path)
        raise
      rescue StandardError
        FileUtils.rm_f(path)
        raise GatewayError, "browser recording duration could not be inspected"
      end

      def probe_video_duration(path)
        stdout, _stderr, status = run_command(
          {},
          [ @ffprobe_path, "-v", "error", "-show_entries", "format=duration",
            "-of", "json", path ]
        )
        raise GatewayError, "browser recording duration could not be inspected" unless status.zero?

        JSON.parse(stdout).dig("format", "duration")
      rescue JSON::ParserError, TypeError
        raise GatewayError, "browser recording duration could not be inspected"
      end

      def publish_media!(source, destination)
        destination_created = false
        stat = File.lstat(source)
        unless stat.file? && !stat.symlink? && stat.uid == Process.uid &&
               stat.size.between?(1, @max_media_bytes)
          raise GatewayError, "browser did not produce owned regular media"
        end
        flags = File::WRONLY | File::CREAT | File::EXCL
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        File.open(destination, flags, 0o600) do |output|
          destination_created = true
          total = 0
          digest = Digest::SHA256.new
          File.open(source, File::RDONLY | File::NOFOLLOW) do |input|
            while (chunk = input.read(1024 * 1024))
              total += chunk.bytesize
              raise GatewayError, "browser media exceeds its byte limit" if total > @max_media_bytes

              digest << chunk
              output.write(chunk)
            end
          end
          unless total == stat.size
            raise GatewayError, "browser media changed while it was published"
          end
          output.flush
          output.fsync
          @on_publish&.call(
            "path" => destination, "bytes" => total, "sha256" => digest.hexdigest,
            "media_type" => File.extname(destination) == ".png" ? "image/png" : "video/webm"
          )
        end
      rescue Errno::EEXIST, Errno::ELOOP
        raise GatewayError, "browser media destination already exists"
      rescue Errno::ENOENT
        raise GatewayError, "browser did not produce media"
      rescue GatewayError
        FileUtils.rm_f(destination) if destination_created
        raise
      rescue StandardError
        FileUtils.rm_f(destination) if destination_created
        raise
      ensure
        remove_private_file(source)
      end

      def remove_private_file(path)
        File.unlink(path) if path && File.file?(path) && !File.symlink?(path)
      rescue Errno::ENOENT
        nil
      end

      def run_command(environment, argv, stdin_data: nil)
        stdin = write_stdin_file(stdin_data) if stdin_data
        stdout = Tempfile.new([ "browser-stdout", ".log" ], @private_root)
        stderr = Tempfile.new([ "browser-stderr", ".log" ], @private_root)
        pid = Process.spawn(
          environment, *argv, chdir: @private_root, pgroup: true,
          in: stdin || File::NULL, out: stdout, err: stderr, unsetenv_others: true
        )
        status = Timeout.timeout(COMMAND_TIMEOUT_SECONDS) { Process.wait2(pid).last }
        [ read_output(stdout), read_output(stderr), status.exitstatus || 1 ]
      rescue Timeout::Error
        terminate_process_group(pid)
        [ "", "browser command timed out", 124 ]
      rescue Errno::ENOENT => e
        [ "", "browser command failed: #{e.message}", 127 ]
      ensure
        begin
          Process.wait(pid, Process::WNOHANG) if pid
        rescue Errno::ECHILD
          nil
        end
        stdin&.close!
        stdout&.close!
        stderr&.close!
      end

      def write_stdin_file(data)
        file = Tempfile.new([ "browser-stdin", ".json" ], @private_root)
        file.binmode
        file.write(data)
        file.flush
        file.rewind
        file
      end

      def read_output(file)
        file.flush
        file.rewind
        bounded(file.read(MAX_OUTPUT_BYTES + 1))
      end

      def bounded(source)
        text = source.to_s.b
        suffix = text.bytesize > MAX_OUTPUT_BYTES ? "\n[hive: output truncated]\n" : ""
        text.byteslice(0, MAX_OUTPUT_BYTES).to_s.force_encoding(Encoding::UTF_8).scrub + suffix
      end

      def terminate_process_group(pid)
        Process.kill("TERM", -pid)
        Process.kill("KILL", -pid)
      rescue Errno::ESRCH
        nil
      end

      def remove_owned_root(path)
        return unless path && File.directory?(path) && !File.symlink?(path)

        stat = File.lstat(path)
        FileUtils.remove_entry_secure(path) if stat.uid == Process.uid
      rescue Errno::ENOENT
        nil
      end
    end
  end
end
