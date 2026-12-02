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
      assert gateway.call(%w[record stop]).fetch("ok")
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
      assert gateway.call(%w[record stop]).fetch("ok")
      assert_equal 1, calls.count { |argv| argv.last(2) == %w[record stop] }
      assert_equal "bounded-webm-evidence", File.binread(File.join(root, "delayed.webm"))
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
      Timeout.timeout(1) { stop_attempted.pop }
      assert gateway.call(%w[record stop]).fetch("ok")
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
end
