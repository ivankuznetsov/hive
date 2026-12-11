require "test_helper"
require "hive/artifacts/browser_gateway"

class ArtifactsBrowserGatewayTest < Minitest::Test
  def test_closed_gateway_confines_screenshot_and_recording_publication
    Dir.mktmpdir("hive-browser-gateway-test") do |root|
      calls = []
      recording = nil
      runner = lambda do |_environment, argv|
        calls << argv
        if (index = argv.index("screenshot"))
          File.binwrite(argv.fetch(index + 1), "png-evidence")
          [ "saved #{argv.fetch(index + 1)}\n", "", 0 ]
        elsif argv.last(3).first(2) == %w[record start]
          recording = argv[-1]
          [ "recording\n", "", 0 ]
        elsif argv.last(2) == %w[record stop]
          File.binwrite(recording, "webm-evidence")
          [ "saved #{recording}\n", "", 0 ]
        else
          [ "interactive output\n", "", 0 ]
        end
      end
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: %w[agent-browser --session evidence],
        writable_root: root, origin: "http://capture.invalid", runner: runner,
        video_duration_probe: ->(_) { 1.0 }
      ).start!

      response = gateway.call([ "snapshot", "-i" ])
      assert response.fetch("ok")
      assert_equal "interactive output\n", response.fetch("stdout")

      response = gateway.call([ "screenshot", "review.png", "--full" ])
      assert response.fetch("ok")
      assert_equal "png-evidence", File.binread(File.join(root, "review.png"))
      assert_includes response.fetch("stdout"), File.join(root, "review.png")
      refute_match(/hive-browser-output/, response.fetch("stdout"))

      assert gateway.call(%w[record start flow.webm]).fetch("ok")
      stop_response = gateway.call(%w[record stop])
      assert stop_response.fetch("ok")
      assert_equal "saved #{File.join(root, 'flow.webm')}\n", stop_response.fetch("stdout")
      refute_match(/auto-stopped/i, stop_response.fetch("stdout"))
      assert_equal "webm-evidence", File.binread(File.join(root, "flow.webm"))

      assert calls.any? { |argv| argv.include?("snapshot") }
      assert calls.none? { |argv| argv.any? { |item| item.include?("../") } }
    ensure
      private_root = gateway&.instance_variable_get(:@private_root)
      gateway&.close
      refute File.exist?(private_root) if private_root
    end
  end

  def test_page_errors_are_readable_without_allowing_a_producer_to_clear_them
    payload = { "success" => true, "data" => { "errors" => [ { "message" => "uncaught problem" } ] } }
    gateway = Hive::Artifacts::BrowserGateway.new(
      environment: {}, argv_prefix: [ "agent-browser" ], writable_root: Dir.pwd,
      origin: "http://capture.invalid", runner: ->(_, argv) {
        assert_equal %w[agent-browser errors --json], argv
        [ JSON.generate(payload), "", 0 ]
      }
    )
    assert_equal payload["data"]["errors"], gateway.collect_page_errors!
    refute gateway.call(%w[errors --clear]).fetch("ok")
    payload.delete("data")
    assert_raises(Hive::ConfigError) { gateway.collect_page_errors! }
  end

  def test_overlong_recording_is_rejected_early_and_can_be_replaced
    Dir.mktmpdir("hive-browser-gateway-duration") do |root|
      recording = nil
      runner = lambda do |_environment, argv|
        if argv.last(3).first(2) == %w[record start]
          recording = argv[-1]
          [ "recording\n", "", 0 ]
        elsif argv.last(2) == %w[record stop]
          File.binwrite(recording, "webm-evidence")
          [ "saved #{recording}\n", "", 0 ]
        else
          [ "", "", 0 ]
        end
      end
      duration = 31.0
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ], writable_root: root,
        origin: "http://capture.invalid", runner: runner,
        video_duration_probe: ->(_) { duration }
      ).start!

      assert gateway.call(%w[record start long.webm]).fetch("ok")
      rejected = gateway.call(%w[record stop])
      refute rejected.fetch("ok")
      assert_match(/exceeds 30 seconds/, rejected.fetch("stderr"))
      refute_path_exists File.join(root, "long.webm")

      duration = 5.0
      assert gateway.call(%w[record start short.webm]).fetch("ok")
      assert gateway.call(%w[record stop]).fetch("ok")
      assert_equal "webm-evidence", File.binread(File.join(root, "short.webm"))
    ensure
      gateway&.close
    end
  end

  def test_controller_stops_recording_at_deadline_before_delayed_model_turn
    Dir.mktmpdir("hive-browser-gateway-deadline") do |root|
      calls = []
      recording = nil
      stopped = Queue.new
      runner = lambda do |_environment, argv|
        calls << argv
        if argv.last(3).first(2) == %w[record start]
          recording = argv[-1]
          [ "recording\n", "", 0 ]
        elsif argv.last(2) == %w[record stop]
          File.binwrite(recording, "bounded-webm-evidence")
          stopped << true
          [ "saved #{recording}\n", "", 0 ]
        else
          [ "", "", 0 ]
        end
      end
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ], writable_root: root,
        origin: "http://capture.invalid", runner: runner,
        video_duration_probe: ->(_) { 25.0 }, recording_deadline_seconds: 0.01
      ).start!

      assert gateway.call(%w[record start delayed.webm]).fetch("ok")
      Timeout.timeout(1) { stopped.pop }
      response = gateway.call(%w[record stop])
      assert response.fetch("ok")
      assert_equal 0, response.fetch("status")
      assert_includes response.fetch("stdout"), "saved #{File.join(root, 'delayed.webm')}"
      assert_includes response.fetch("stdout"),
                      "Note: recording auto-stopped at the 25s deadline before record stop " \
                      "(0 subsequent browser commands missed)."
      refute_includes response.fetch("stdout"), "WARNING:"
      assert_equal 1, calls.count { |argv| argv.last(2) == %w[record stop] }
      assert_equal "bounded-webm-evidence", File.binread(File.join(root, "delayed.webm"))
    ensure
      gateway&.close
    end
  end

  def test_auto_stop_warns_with_exact_missed_command_count_and_ignores_internal_page_errors
    Dir.mktmpdir("hive-browser-gateway-autostop-warn") do |root|
      recording = nil
      stopped = Queue.new
      runner = lambda do |_environment, argv, stdin_data: nil|
        if argv.last(3).first(2) == %w[record start]
          recording = argv[-1]
          [ "recording\n", "", 0 ]
        elsif argv.last(2) == %w[record stop]
          File.binwrite(recording, "truncated-webm-evidence")
          stopped << true
          [ "saved #{recording}\n", "", 0 ]
        elsif argv.last(2) == %w[batch --bail]
          value = JSON.parse(stdin_data).fetch(0).fetch(2)
          [ "filled #{value}\n", "", 0 ]
        elsif argv.last(2) == %w[errors --json]
          [ JSON.generate("success" => true, "data" => { "errors" => [] }), "", 0 ]
        else
          [ "ok\n", "", 0 ]
        end
      end
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ], writable_root: root,
        origin: "http://capture.invalid", runner: runner,
        verify_env: { "VERIFY_FIELD" => "-fixture-input-value" },
        video_duration_probe: ->(_) { 25.0 }, recording_deadline_seconds: 0.01
      ).start!

      assert gateway.call(%w[record start flow.webm]).fetch("ok")
      timer = gateway.instance_variable_get(:@recording_timer)
      Timeout.timeout(1) { stopped.pop }
      refute_nil timer&.join(1)

      # Producer commands executed after auto-stop (regular + fill-env) are counted.
      assert gateway.call(%w[click @e1]).fetch("ok")
      fill_response = gateway.call(%w[fill-env @e2 VERIFY_FIELD])
      assert fill_response.fetch("ok")
      refute_includes fill_response.fetch("stdout"), "-fixture-input-value"

      # Rejected commands and controller-internal page error checks must NOT inflate the count.
      refute gateway.call(%w[open http://127.0.0.1/private]).fetch("ok")
      refute gateway.call(%w[fill-env @e2 MISSING_KEY]).fetch("ok")
      assert_equal [], gateway.collect_page_errors!

      assert gateway.call(%w[snapshot -i]).fetch("ok")

      stop_response = gateway.call(%w[record stop])
      assert stop_response.fetch("ok")
      assert_equal 0, stop_response.fetch("status")
      assert_includes stop_response.fetch("stdout"), "saved #{File.join(root, 'flow.webm')}"
      assert_includes stop_response.fetch("stdout"),
                      "WARNING: recording auto-stopped at the 25s deadline before record stop; " \
                      "3 subsequent browser command(s) were NOT captured in flow.webm — " \
                      "retake a tighter or chained clip under a new filename."
      refute_match(/hive-browser-output/, stop_response.fetch("stdout"))
      refute_includes stop_response.fetch("stdout"), "-fixture-input-value"
      assert_equal "truncated-webm-evidence", File.binread(File.join(root, "flow.webm"))
    ensure
      gateway&.close
    end
  end

  def test_new_record_start_after_unstopped_auto_stop_resets_state_and_removes_abandoned_file
    Dir.mktmpdir("hive-browser-gateway-autostop-reset") do |root|
      recordings = []
      stopped = Queue.new
      runner = lambda do |_environment, argv|
        if argv.last(3).first(2) == %w[record start]
          recordings << argv[-1]
          [ "recording\n", "", 0 ]
        elsif argv.last(2) == %w[record stop]
          current = recordings.last
          File.binwrite(current, File.basename(current))
          stopped << current
          [ "saved #{current}\n", "", 0 ]
        else
          [ "ok\n", "", 0 ]
        end
      end
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ], writable_root: root,
        origin: "http://capture.invalid", runner: runner,
        video_duration_probe: ->(_) { 5.0 }, recording_deadline_seconds: 0.01
      ).start!

      assert gateway.call(%w[record start stale.webm]).fetch("ok")
      timer = gateway.instance_variable_get(:@recording_timer)
      stale_private = Timeout.timeout(1) { stopped.pop }
      refute_nil timer&.join(1)
      assert_path_exists stale_private

      # Subsequent command after auto-stop increments counter, while invalid record start
      # leaves the abandoned auto-stopped recording intact.
      assert gateway.call(%w[click @e1]).fetch("ok")
      refute gateway.call(%w[record start bad.png]).fetch("ok")
      assert_path_exists stale_private

      # Starting a fresh recording without calling record stop cleans up the abandoned file
      # and resets auto-stop tracking completely.
      gateway.instance_variable_set(:@recording_deadline_seconds, 10.0)
      assert gateway.call(%w[record start fresh.webm]).fetch("ok")
      refute_path_exists stale_private
      refute_path_exists File.join(root, "stale.webm")

      stop_response = gateway.call(%w[record stop])
      assert stop_response.fetch("ok")
      assert_equal "saved #{File.join(root, 'fresh.webm')}\n", stop_response.fetch("stdout")
      refute_match(/auto-stopped/i, stop_response.fetch("stdout"))
      assert_match(/fresh\.webm\z/, File.binread(File.join(root, "fresh.webm")))
    ensure
      gateway&.close
    end
  end

  def test_closing_gateway_cancels_recording_deadline
    Dir.mktmpdir("hive-browser-gateway-deadline-close") do |root|
      calls = []
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ], writable_root: root,
        origin: "http://capture.invalid",
        runner: ->(_environment, argv) { calls << argv; [ "", "", 0 ] }
      ).start!

      assert gateway.call(%w[record start closing.webm]).fetch("ok")
      timer = gateway.instance_variable_get(:@recording_timer)
      assert gateway.close
      refute_nil timer.join(1), "closing must stop the pending recording timer"
      assert_equal 0, calls.count { |argv| argv.last(2) == %w[record stop] }
    ensure
      gateway&.close
    end
  end

  def test_rejects_an_invalid_controller_recording_deadline
    Dir.mktmpdir("hive-browser-gateway-deadline-invalid") do |root|
      error = assert_raises(ArgumentError) do
        Hive::Artifacts::BrowserGateway.new(
          environment: {}, argv_prefix: [ "agent-browser" ], writable_root: root,
          origin: "http://capture.invalid", recording_deadline_seconds: 31
        )
      end

      assert_match(/within the video duration limit/, error.message)
    end
  end

  def test_failed_controller_deadline_stop_remains_retryable_by_the_producer
    Dir.mktmpdir("hive-browser-gateway-deadline-retry") do |root|
      recording = nil
      stop_attempted = Queue.new
      stop_calls = 0
      runner = lambda do |_environment, argv|
        if argv.last(3).first(2) == %w[record start]
          recording = argv[-1]
          [ "recording\n", "", 0 ]
        elsif argv.last(2) == %w[record stop]
          stop_calls += 1
          if stop_calls == 1
            stop_attempted << true
            raise IOError, "encoder was still starting"
          end
          File.binwrite(recording, "retried-webm-evidence")
          [ "saved #{recording}\n", "", 0 ]
        else
          [ "", "", 0 ]
        end
      end
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ], writable_root: root,
        origin: "http://capture.invalid", runner: runner,
        video_duration_probe: ->(_) { 1.0 }, recording_deadline_seconds: 0.01
      ).start!

      assert gateway.call(%w[record start retry.webm]).fetch("ok")
      timer = gateway.instance_variable_get(:@recording_timer)
      Timeout.timeout(1) { stop_attempted.pop }
      refute_nil timer&.join(1)
      assert gateway.call(%w[click @e1]).fetch("ok")
      stop_response = gateway.call(%w[record stop])
      assert stop_response.fetch("ok")
      refute_match(/auto-stopped/i, stop_response.fetch("stdout"))
      assert_equal 2, stop_calls
      assert_equal "retried-webm-evidence", File.binread(File.join(root, "retry.webm"))
    ensure
      gateway&.close
    end
  end

  def test_gateway_rejects_other_origins_paths_and_unbounded_commands
    Dir.mktmpdir("hive-browser-gateway-test") do |root|
      calls = []
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ], writable_root: root,
        origin: "http://capture.invalid", runner: ->(_environment, argv) {
          calls << argv
          [ "", "", 0 ]
        }
      ).start!

      [
        [ "open", [ "http://127.0.0.1/private" ] ],
        [ "screenshot", [ "../escape.png" ] ],
        [ "pdf", [ "escape.pdf" ] ],
        [ "snapshot", [ "--socket", "/tmp/other.sock" ] ],
        [ "get", [ "cdp-url" ] ]
      ].each do |command, arguments|
        response = gateway.call([ command, *arguments ])
        refute response.fetch("ok")
        assert_equal 64, response.fetch("status")
      end

      assert_empty calls
      refute File.exist?(File.join(File.dirname(root), "escape.png"))
    ensure
      gateway&.close
    end
  end

  def test_fill_env_resolves_verify_env_via_stdin_batch_without_leaking_secrets
    Dir.mktmpdir("hive-browser-gateway-fill-env") do |root|
      calls = []
      verify_env = {
        "OWNER_PASSWORD" => +"-AbCdEf1234567890_-xyz",
        "FLAG_PASSWORD" => "--headed",
        "QUOTED_PASSWORD" => 'pw"with\\quote',
        "OTHER_SECRET" => "ambient-secret-token",
        "FLAG" => "1",
        "HIVE_VERIFY_PROJECT" => "fixture-repo"
      }
      runner = lambda do |_environment, argv, stdin_data: nil|
        calls << { argv: argv, stdin_data: stdin_data }
        if argv.last(2) == %w[batch --bail]
          command = JSON.parse(stdin_data).fetch(0)
          value = command.fetch(2)
          [
            "filled #{value} #{JSON.generate(value)} ambient-secret-token\n",
            "warn #{value} e1\n",
            0
          ]
        elsif argv.last(3) == %w[get value @e5]
          [ "-AbCdEf1234567890_-xyz\n", "", 0 ]
        elsif argv.last(2) == %w[errors --json]
          [ JSON.generate("success" => true, "data" => { "errors" => [ 'pw"with\\quote' ] }), "", 0 ]
        else
          [ "- link \"fixture-repo\" [ref=e1]\n", "", 0 ]
        end
      end
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: %w[agent-browser --session evidence],
        writable_root: root, origin: "http://capture.invalid",
        runner: runner, verify_env: verify_env
      ).start!

      # Mutating the original hash or value must not alter the gateway's snapshot.
      verify_env["OWNER_PASSWORD"] << "-mutated"
      verify_env["OWNER_PASSWORD"] = "tampered"

      # Before fill-env, ordinary verify_env fixture metadata stays intact in snapshots.
      snapshot = gateway.call(%w[snapshot -i])
      assert snapshot.fetch("ok")
      assert_includes snapshot.fetch("stdout"), "fixture-repo"

      response = gateway.call(%w[fill-env @e5 OWNER_PASSWORD])
      assert response.fetch("ok")
      assert_equal 0, response.fetch("status")
      assert_equal %w[agent-browser --session evidence batch --bail], calls.last.fetch(:argv)
      refute_includes calls.last.fetch(:argv).join(" "), "-AbCdEf1234567890_-xyz"
      assert_equal [ [ "fill", "@e5", "-AbCdEf1234567890_-xyz" ] ],
                   JSON.parse(calls.last.fetch(:stdin_data))
      refute_includes response.fetch("stdout"), "-AbCdEf1234567890_-xyz"
      refute_includes response.fetch("stdout"), "ambient-secret-token"
      refute_includes response.fetch("stderr"), "-AbCdEf1234567890_-xyz"
      assert_includes response.fetch("stdout"), "[REDACTED]"
      assert_includes response.fetch("stderr"), "e1"

      flag_response = gateway.call(%w[fill-env #pw FLAG_PASSWORD])
      assert flag_response.fetch("ok")
      assert_equal [ [ "fill", "#pw", "--headed" ] ],
                   JSON.parse(calls.last.fetch(:stdin_data))
      refute_includes flag_response.fetch("stdout"), "--headed"

      quoted_response = gateway.call(%w[fill-env #pw QUOTED_PASSWORD])
      assert quoted_response.fetch("ok")
      refute_includes quoted_response.fetch("stdout"), 'pw"with\\quote'
      refute_includes quoted_response.fetch("stdout"), 'pw\"with\\\\quote'

      # Previously filled secrets stay scrubbed on subsequent browser reads too.
      readback = gateway.call(%w[get value @e5])
      assert readback.fetch("ok")
      assert_equal "[REDACTED]\n", readback.fetch("stdout")

      errors = gateway.collect_page_errors!
      assert_equal [ "[REDACTED]" ], errors

      # GatewayError messages are scrubbed too.
      failing_gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ],
        writable_root: root, origin: "http://capture.invalid",
        verify_env: { "SECRET" => "top-secret-error-value" },
        runner: ->(*, **) { raise Hive::Artifacts::BrowserGateway::GatewayError, "failed with top-secret-error-value" }
      ).start!
      failed = failing_gateway.call(%w[fill-env @e5 SECRET])
      refute failed.fetch("ok")
      assert_equal 64, failed.fetch("status")
      refute_includes failed.fetch("stderr"), "top-secret-error-value"
      assert_includes failed.fetch("stderr"), "[REDACTED]"
    ensure
      gateway&.close
      failing_gateway&.close
    end
  end

  def test_fill_env_fails_closed_on_invalid_arity_selector_key_host_env_or_bad_values
    Dir.mktmpdir("hive-browser-gateway-fill-env-invalid") do |root|
      calls = []
      verify_env = {
        "OWNER_PASSWORD" => "super-secret-value",
        "EMPTY_KEY" => "",
        "NUL_KEY" => "bad\0secret",
        "HUGE_KEY" => "s" * (Hive::Artifacts::BrowserGateway::MAX_ARGUMENT_BYTES + 1)
      }
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ],
        writable_root: root, origin: "http://capture.invalid",
        verify_env: verify_env,
        runner: ->(_environment, argv, stdin_data: nil) {
          calls << [ argv, stdin_data ]
          [ "", "", 0 ]
        }
      ).start!

      # PATH is present in host ENV but absent from verify_env; fill-env must never read host ENV.
      refute_empty ENV["PATH"].to_s

      [
        [ "fill-env" ],
        [ "fill-env", "@e5" ],
        [ "fill-env", "@e5", "OWNER_PASSWORD", "extra" ],
        [ "fill-env", "--headed", "OWNER_PASSWORD" ],
        [ "fill-env", "-i", "OWNER_PASSWORD" ],
        [ "fill-env", "@e5", "--json" ],
        [ "fill-env", "@e5", "-v" ],
        [ "fill-env", "@e5", "$OWNER_PASSWORD" ],
        [ "fill-env", "@e5", "1BAD" ],
        [ "fill-env", "@e5", "OWNER_PASSWORD=1" ],
        [ "fill-env", "@e5", "PATH" ],
        [ "fill-env", "@e5", "UNKNOWN_KEY" ],
        [ "fill-env", "@e5", "EMPTY_KEY" ],
        [ "fill-env", "@e5", "NUL_KEY" ],
        [ "fill-env", "@e5", "HUGE_KEY" ]
      ].each do |argv|
        response = gateway.call(argv)
        refute response.fetch("ok"), argv.inspect
        assert_equal 64, response.fetch("status"), argv.inspect
        refute_includes response.fetch("stderr"), "super-secret-value"
        refute_includes response.fetch("stderr"), "bad\0secret"
        refute_includes response.fetch("stderr"), "ssssss"
      end

      assert_empty calls
    ensure
      gateway&.close
    end
  end

  def test_fill_env_reads_fresh_credentials_from_dynamic_verify_env_callable
    Dir.mktmpdir("hive-browser-gateway-fill-env-dynamic") do |root|
      current_env = { "PASSWORD" => "initial-secret-1" }
      filled = []
      runner = lambda do |_environment, argv, stdin_data: nil|
        if argv.last(2) == %w[batch --bail]
          filled << JSON.parse(stdin_data)
          [ "✓ Done\n", "", 0 ]
        else
          [ "leaked initial-secret-1 and -rotated-secret-2\n", "", 0 ]
        end
      end
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ],
        writable_root: root, origin: "http://capture.invalid",
        runner: runner, verify_env: -> { current_env }
      ).start!

      assert gateway.call(%w[fill-env @e5 PASSWORD]).fetch("ok")
      current_env = { "PASSWORD" => "-rotated-secret-2" }
      assert gateway.call(%w[fill-env @e5 PASSWORD]).fetch("ok")

      assert_equal [
        [ [ "fill", "@e5", "initial-secret-1" ] ],
        [ [ "fill", "@e5", "-rotated-secret-2" ] ]
      ], filled

      readback = gateway.call(%w[get value @e5])
      assert readback.fetch("ok")
      assert_equal "leaked [REDACTED] and [REDACTED]\n", readback.fetch("stdout")
    ensure
      gateway&.close
    end
  end

  def test_native_run_command_streams_fill_env_stdin_and_cleans_up_private_file
    Dir.mktmpdir("hive-browser-gateway-fill-env-native") do |root|
      capture_path = File.join(root, "captured.json")
      script = <<~RUBY
        require "json"
        payload = { "argv" => ARGV, "stdin" => $stdin.read }
        File.write(#{capture_path.inspect}, JSON.generate(payload))
        puts "echoed -native-secret-pw"
      RUBY
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {},
        argv_prefix: [ RbConfig.ruby, "-e", script ],
        writable_root: root,
        origin: "http://capture.invalid",
        verify_env: { "OWNER_PASSWORD" => "-native-secret-pw" }
      ).start!

      response = gateway.call(%w[fill-env @e5 OWNER_PASSWORD])
      assert response.fetch("ok")
      assert_equal "echoed [REDACTED]\n", response.fetch("stdout")

      captured = JSON.parse(File.read(capture_path))
      assert_equal %w[batch --bail], captured.fetch("argv")
      assert_equal [ [ "fill", "@e5", "-native-secret-pw" ] ],
                   JSON.parse(captured.fetch("stdin"))

      private_root = gateway.instance_variable_get(:@private_root)
      assert_empty Dir.children(private_root)
    ensure
      gateway&.close
    end
  end

  def test_collect_page_errors_parses_envelope_before_scrubbing_hash_and_string_entries
    Dir.mktmpdir("hive-browser-gateway-page-errors-scrub") do |root|
      page_errors = []
      runner = lambda do |_environment, argv, stdin_data: nil|
        if argv.last(2) == %w[batch --bail]
          [ "✓ Done\n", "", 0 ]
        elsif argv.last(2) == %w[errors --json]
          [ JSON.generate("success" => true, "data" => { "errors" => page_errors }), "", 0 ]
        else
          [ "", "", 0 ]
        end
      end
      gateway = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ],
        writable_root: root, origin: "http://capture.invalid",
        runner: runner,
        verify_env: {
          "BOOL_VAL" => "true",
          "DATA_VAL" => "data",
          "SECRET_PW" => "-AbC_secret_123"
        }
      ).start!

      assert gateway.call(%w[fill-env #flag BOOL_VAL]).fetch("ok")
      assert gateway.call(%w[fill-env #data DATA_VAL]).fetch("ok")
      assert gateway.call(%w[fill-env #pw SECRET_PW]).fetch("ok")

      # Filled values matching JSON envelope tokens ("true", "data") must not corrupt JSON.parse.
      assert_equal [], gateway.collect_page_errors!

      # Both Hash ({"message" => ...}) and String error entries are recursively scrubbed.
      page_errors = [
        { "message" => "boom -AbC_secret_123 on data", "timestamp" => 12345, "nested" => [ "-AbC_secret_123" ] },
        "raw -AbC_secret_123 true"
      ]
      assert_equal [
        { "message" => "boom [REDACTED] on [REDACTED]", "timestamp" => 12345, "nested" => [ "[REDACTED]" ] },
        "raw [REDACTED] [REDACTED]"
      ], gateway.collect_page_errors!

      # Execution errors from collect_page_errors! still normalize to Hive::ConfigError.
      failing = Hive::Artifacts::BrowserGateway.new(
        environment: {}, argv_prefix: [ "agent-browser" ],
        writable_root: root, origin: "http://capture.invalid",
        runner: ->(*) { raise RuntimeError, "daemon crashed" }
      )
      assert_raises(Hive::ConfigError) { failing.collect_page_errors! }
    ensure
      gateway&.close
    end
  end
end
