require "cgi"
require "json"
require "net/http"
require "open3"
require "pathname"
require "socket"
require "yaml"
require "hive/artifacts/capture_toolkit"
require "hive/artifacts/outcome_evidence/store"
require "hive/artifacts/project_command_sandbox"
require "hive/invoked_binary"
require "hive/markers"
require "hive/stages/artifacts"
require "hive/task"
require "hive/verify/container_custody"
require "hive/verify/runner"
require "hive/worktree"

module VerifyVerticalController
  VERTICAL_SLUG = "verify-vertical-controller-261128-cafe"

  def test_portable_product_and_controller_artifacts_stage_accepts_independent_evidence
    puts "[portable_product_and_controller] 7-artifacts controller acceptance with injected custody and capture"
    with_vertical_artifacts_task do |task, worktree, cache|
      roles = []
      prompts = {}
      stores = []
      launched = []
      state = {}

      original_store = Hive::Artifacts::OutcomeEvidence::Store.method(:new)
      store_factory = lambda do |**args|
        binding_reader = -> { { "task_generation" => "vertical-proof", "recovery_epoch" => 0 } }
        original_store.call(**args, controller_binding: binding_reader).tap { |store| stores << store }
      end

      original_runner = Hive::Verify::Runner.method(:new)
      runner_factory = lambda do |**args|
        custody = VerticalProofCustody.new
        original_runner.call(
          **args,
          custody: custody,
          cache_root: cache,
          containers: Hive::Verify::ContainerCustody.new({})
        ).tap { |runner| launched << runner }
      end

      toolkit = Hive::Artifacts::CaptureToolkit.new(runtime_resolver: ->(_profile) { [] })
      test = self

      role_handler = lambda do |**kwargs|
        test.send(:handle_vertical_artifacts_role, roles:, prompts:, launched:, state:, task:, worktree:, **kwargs)
      end

      cfg = {
        "verify" => { "mode" => "required", "launch_timeout_sec" => 240 },
        "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } }
      }
      result = with_replaced_singleton_method(Hive::Artifacts::OutcomeEvidence::Store, :new, store_factory) do
        with_replaced_singleton_method(Hive::Verify::Runner, :new, runner_factory) do
          with_replaced_singleton_method(Hive::Artifacts::CaptureToolkit, :new, -> { toolkit }) do
            with_replaced_singleton_method(Hive::Stages::Artifacts, :run_role!, role_handler) do
              Hive::Stages::Artifacts.run!(task, cfg)
            end
          end
        end
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal :complete, result.fetch(:status), marker&.attrs.inspect
      assert_equal %w[inference producer reviewer], roles
      current = stores.last.current
      assert_equal [ 2, "accepted", nil ], current.values_at("schema_version", "status", "rework_source")
      assert_equal run!("git", "-C", worktree, "rev-parse", "HEAD").strip,
                   stores.last.package.dig("requirement", "implementation", "implementation_head")
      assert_empty run!("git", "-C", worktree, "status", "--porcelain", "--untracked-files=all")
    end
  end

  def test_real_host_capture_terminal_sandbox_isolates_control_dir_and_bridges_endpoint
    capabilities = detect_capture_capabilities
    puts "[real_host_capture] capabilities: #{capabilities.map { |k, v| "#{k}=#{v}" }.join(' ')}"
    skip "real_host_capture requires working Linux bubblewrap" unless capabilities.fetch(:bwrap)

    with_vertical_source do |source, cache|
      runner = if RUBY_PLATFORM.include?("linux")
        build_runner(source, cache)
      else
        build_runner(source, cache, custody: VerticalProofCustody.new)
      end
      other_server = TCPServer.new("127.0.0.1", 0)
      other_port = other_server.local_address.ip_port
      sandbox = nil
      begin
        receipt = runner.launch!
        assert runner.doctor!.fetch("ok")
        sandbox = Hive::Artifacts::ProjectCommandSandbox.new(
          source_root: source,
          data_dir: runner.data_dir,
          extra_writable_mounts: runner.writable_paths,
          extra_environment: runner.env,
          loopback_endpoint_port: runner.allocated_port,
          share_network: false
        )
        assert sandbox.preflight!

        probe = <<~'RUBY_SCRIPT'
          require "json"
          require "net/http"
          require "open3"
          require "socket"
          control_dir, app_port, other_port, source_root = ARGV
          health = JSON.parse(Net::HTTP.get(URI("http://127.0.0.1:#{app_port}/health")))
          other_blocked = begin
            Socket.tcp("127.0.0.1", Integer(other_port), connect_timeout: 1, &:close)
            false
          rescue SystemCallError
            true
          end
          out, err, status = Open3.capture3(
            RbConfig.ruby, File.join(source_root, "bin/hive"),
            "status", "--operational", "--project", ENV.fetch("HIVE_VERIFY_PROJECT"), "--json"
          )
          abort "sandbox status failed: #{err}" unless status.success?
          tasks = JSON.parse(out).fetch("tasks")
          puts JSON.generate(
            control_visible: File.exist?(control_dir),
            health_ok: health["ok"],
            deployment_id: health.dig("runtime", "deployment_id"),
            build_sha: health.dig("runtime", "build_sha"),
            other_blocked: other_blocked,
            saw_waiting_task: tasks.any? { |row| row.dig("identity", "slug") == ENV.fetch("HIVE_VERIFY_TASK_SLUG") }
          )
        RUBY_SCRIPT

        argv = sandbox.command_argv([
          RbConfig.ruby, "-e", probe,
          File.join(runner.data_dir, "control"),
          runner.allocated_port.to_s,
          other_port.to_s,
          source
        ])
        stdout, stderr, status = Open3.capture3({}, *argv, chdir: source, unsetenv_others: true)
        assert status.success?, "sandbox probe failed (#{status.exitstatus}): #{stderr}\n#{stdout}"
        observed = JSON.parse(stdout)
        assert_equal false, observed.fetch("control_visible")
        assert_equal true, observed.fetch("health_ok")
        assert_equal receipt.fetch("instance_id"), observed.fetch("deployment_id")
        assert_equal receipt.fetch("source_sha"), observed.fetch("build_sha")
        assert_equal true, observed.fetch("other_blocked")
        assert_equal true, observed.fetch("saw_waiting_task")
      ensure
        sandbox&.close
        other_server.close unless other_server.closed?
        runner.cleanup! if runner.active?
      end
    end
  end

  def test_real_host_capture_restricted_host_reports_capability_blocked_without_rework
    puts "[real_host_capture] restricted host capability_blocked check (no silent unavailable completion or rework)"
    with_vertical_artifacts_task do |task, _worktree, cache|
      stores = []
      original_store = Hive::Artifacts::OutcomeEvidence::Store.method(:new)
      store_factory = lambda do |**args|
        binding_reader = -> { { "task_generation" => "vertical-restricted", "recovery_epoch" => 0 } }
        original_store.call(**args, controller_binding: binding_reader).tap { |store| stores << store }
      end

      original_runner = Hive::Verify::Runner.method(:new)
      runner_factory = lambda do |**args|
        original_runner.call(
          **args,
          custody: VerticalProofCustody.new,
          cache_root: cache,
          containers: Hive::Verify::ContainerCustody.new({})
        )
      end

      restricted_toolkit = Hive::Artifacts::CaptureToolkit.new(
        tool_resolver: ->(_name) { nil },
        runtime_resolver: ->(_profile) { [] }
      )

      role_handler = lambda do |role:, identity:, **|
        raise "producer/reviewer must not run when capture tools are unavailable" unless role == "inference"

        {
          actor: { "context_id" => "inference-1", "agent" => "codex" },
          output: {
            "claims" => [
              {
                "id" => "visual-claim",
                "proof_kind" => "screenshot",
                "statement" => "The waiting brainstorm task renders on Hive Web.",
                "changed_paths" => identity.fetch("changed_paths")
              }
            ],
            "exclusions" => []
          }
        }
      end

      cfg = {
        "verify" => { "mode" => "required", "launch_timeout_sec" => 240 },
        "artifacts" => { "evidence" => { "producer" => { "agent" => "codex" } } }
      }
      result = with_replaced_singleton_method(Hive::Artifacts::OutcomeEvidence::Store, :new, store_factory) do
        with_replaced_singleton_method(Hive::Verify::Runner, :new, runner_factory) do
          with_replaced_singleton_method(Hive::Artifacts::CaptureToolkit, :new, -> { restricted_toolkit }) do
            with_replaced_singleton_method(Hive::Stages::Artifacts, :run_role!, role_handler) do
              Hive::Stages::Artifacts.run!(task, cfg)
            end
          end
        end
      end

      marker = Hive::Markers.current(task.state_file)
      assert_equal :error, result.fetch(:status), marker&.attrs.inspect
      assert_equal "outcome_evidence_capability_blocked", marker.attrs["reason"]
      current = stores.last.current
      assert_equal [ "blocked", "capability_blocked", nil, [] ],
                   current.values_at("status", "reason", "rework_source", "attempts")
      assert_empty Dir.glob(File.join(task.folder, "outcome-evidence/reworks/*.json"))
    end
  end

  private

  def handle_vertical_artifacts_role(roles:, prompts:, launched:, state:, task:, worktree:,
                                     role:, identity:, prompt:, writable_root: nil, launch_environment: nil, **)
    roles << role
    prompts[role] = prompt
    output = case role
    when "inference"
      assert_includes prompt, "fixture-repo"
      {
        "claims" => [
          {
            "id" => "vertical-brainstorm",
            "proof_kind" => "document",
            "statement" => "The seeded brainstorm answer survives a controller-managed Hive Web restart.",
            "changed_paths" => identity.fetch("changed_paths")
          }
        ],
        "exclusions" => []
      }
    when "producer"
      assert_includes prompt, "task-status-and-brainstorm-lifecycle"
      runner = launched.last
      assert runner&.active?, "expected active verify runner during producer execution"
      state[:data_dir] = runner.data_dir
      state[:port] = runner.allocated_port
      cli = runner.env
      project = cli.fetch("HIVE_VERIFY_PROJECT")
      slug = cli.fetch("HIVE_VERIFY_TASK_SLUG")
      inventory = [ "answer", slug, "--project", project, "--json" ]

      before = JSON.parse(vertical_cli(worktree, cli, *inventory))
      assert_equal 1, before.fetch("unanswered_count")
      binding_token = before.fetch("slots").fetch(0).fetch("binding")
      wrote = JSON.parse(vertical_cli(worktree, cli, *inventory, "--binding", binding_token, input: HiveVerifyVerticalProofTest::ANSWER))
      assert wrote.fetch("ok"), wrote.inspect

      previous_lifecycle = lifecycle(runner)
      restart_env = launch_environment.merge("HIVE_HOME" => cli.fetch("HIVE_HOME"))
      restart_out = vertical_cli(worktree, restart_env, "evidence", "restart", "--json")
      restart_payload = JSON.parse(restart_out)
      assert_equal "ready", restart_payload.fetch("status"), restart_payload.inspect
      replacement = check_replacement(runner, previous_lifecycle)
      state[:replacement_instance_id] = replacement.fetch("instance_id")

      saved = JSON.parse(vertical_cli(worktree, runner.env, *inventory))
      assert_equal 0, saved.fetch("unanswered_count")
      assert_equal HiveVerifyVerticalProofTest::ANSWER, saved.fetch("slots").fetch(0).fetch("answer")
      html = fetch_page(runner, "/tasks/#{project}/#{slug}")
      assert_includes html, "All questions answered"
      assert_includes CGI.unescapeHTML(html), HiveVerifyVerticalProofTest::ANSWER

      summary_text = <<~TEXT
        Project: #{project}
        Task: #{slug}
        Replacement instance: #{state.fetch(:replacement_instance_id)}
        CLI answer read-back: #{saved.dig("slots", 0, "answer")}
        Web read-back: All questions answered — #{HiveVerifyVerticalProofTest::ANSWER}
      TEXT
      representations = { "original" => [ "readback.md", "text/markdown" ], "review" => [ "readback.txt", "text/plain" ] }.map do |rep_role, (file_name, media_type)|
        path = File.join(writable_root, file_name)
        File.write(path, summary_text)
        {
          "role" => rep_role,
          "media_type" => media_type,
          "path" => Pathname.new(path).relative_path_from(Pathname.new(task.folder)).to_s
        }
      end
      {
        "evidence" => [
          {
            "kind" => "document",
            "summary" => "Verified brainstorm answer persistence across a managed Hive Web restart",
            "claims" => [ "vertical-brainstorm" ],
            "representations" => representations
          }
        ]
      }
    when "reviewer"
      refute_path_exists state.fetch(:data_dir)
      TCPServer.open("127.0.0.1", state.fetch(:port), &:close)
      candidates = Dir.glob(File.join(task.folder, "outcome-evidence/**/candidate.json"))
      assert_equal 1, candidates.size
      candidate = JSON.parse(File.read(candidates.first))
      review_rep = candidate.fetch("evidence").fetch(0).fetch("representations").find { |rep| rep.fetch("role") == "review" }
      assert review_rep, "candidate missing review representation"
      retained_path = File.join(task.folder, review_rep.fetch("path"))
      assert_equal review_rep.fetch("sha256"), Digest::SHA256.file(retained_path).hexdigest
      retained_text = File.read(retained_path)
      assert_includes retained_text, HiveVerifyVerticalProofTest::ANSWER
      assert_includes retained_text, state.fetch(:replacement_instance_id)
      {
        "verdicts" => [
          {
            "target_id" => "vertical-brainstorm",
            "verdict" => "accepted",
            "reason" => "Retained post-restart CLI and Web read-back survived cleanup and matches the saved answer."
          }
        ]
      }
    end
    { actor: { "context_id" => "#{role}-#{roles.size}", "agent" => "codex" }, output: output }
  end

  def with_vertical_artifacts_task
    with_vertical_source do |project, cache|
      with_tmp_dir do |tmp|
        with_env("HIVE_WORKTREE_BASE" => tmp, "HIVE_HOME" => File.join(tmp, "home")) do
          run!("git", "-C", project, "checkout", "-qb", "main")
          worktree = File.join(Hive::Worktree.default_worktree_root(File.basename(project)), VERTICAL_SLUG)
          run!("git", "-C", project, "worktree", "add", "-qb", VERTICAL_SLUG, worktree, "main")
          File.write(File.join(worktree, "VERTICAL_PROOF_NOTE.md"), "Exercises Hive's project verification contract.\n")
          run!("git", "-C", worktree, "add", "VERTICAL_PROOF_NOTE.md")
          run!("git", "-C", worktree, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "Record vertical proof note")
          folder = File.join(project, ".hive-state", "stages", "7-artifacts", VERTICAL_SLUG)
          FileUtils.mkdir_p(folder)
          File.write(
            File.join(folder, "worktree.yml"),
            { "path" => worktree, "branch" => VERTICAL_SLUG, "base_branch" => "main" }.to_yaml
          )
          task = Hive::Task.new(folder)
          yield task, worktree, cache
        end
      end
    end
  end

  def detect_capture_capabilities
    bwrap = Hive::InvokedBinary.which("bwrap")
    bwrap_ok = RUBY_PLATFORM.include?("linux") && !bwrap.nil? &&
               system(bwrap, "--unshare-all", "--ro-bind", "/", "/", "--", "/bin/true", out: File::NULL, err: File::NULL)
    {
      bwrap: bwrap_ok,
      ffmpeg: !Hive::InvokedBinary.which("ffmpeg").nil?,
      ffprobe: !Hive::InvokedBinary.which("ffprobe").nil?,
      tesseract: !Hive::InvokedBinary.which("tesseract").nil?,
      agent_browser: !Hive::InvokedBinary.which("agent-browser").nil?
    }
  end
end
