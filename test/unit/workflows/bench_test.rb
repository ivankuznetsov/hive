require "test_helper"
require "json"
require "open3"
require "sqlite3"
require "time"
require "hive/workflow_selection"
require "hive/workflows/bench"
require "hive/workflows/registry"

class WorkflowsBenchTest < Minitest::Test
  include HiveTestHelper

  def setup
    super
    Hive::Workflows::Project.reset!
  end

  def teardown
    Hive::Workflows::Project.reset!
    super
  end

  def descriptor
    Hive::Workflows::Registry.fetch(:bench)
  end

  def stages_by_name
    descriptor.stages.to_h { |stage| [ stage.name, stage ] }
  end

  def test_registry_exposes_bench_as_a_builtin_workflow
    assert_same Hive::Workflows::Bench::DESCRIPTOR, descriptor
    assert_includes Hive::Workflows::Registry.ids, :bench
    assert_includes Hive::WorkflowSelection.valid_names, "bench"
  end

  def test_descriptor_matches_the_native_benchmark_pipeline
    assert_equal :bench, descriptor.id
    assert_equal %w[inbox extract generate judge publish done], descriptor.stage_names
    assert_equal %w[1-inbox 2-extract 3-generate 4-judge 5-publish 6-done], descriptor.stage_dirs
    assert_equal [ :inert, :agent, :agent, :agent, :agent, :inert ],
                 descriptor.stages.map(&:kind)
    assert_equal [ "task.md", "extract.md", "generate.md", "judge.md", "publish.md", "task.md" ],
                 descriptor.stages.map(&:state_file)
  end

  def test_agent_stages_use_packaged_benchmark_instructions
    %w[extract generate judge publish].each do |name|
      stage = stages_by_name.fetch(name)

      assert_equal File.join(Hive::Workflows::Bench::INSTRUCTIONS_DIR, "#{name}.md"), stage.instruction
      assert_path_exists stage.instruction
      instruction = File.read(stage.instruction)
      assert_includes instruction, "<!-- bench-stage-script -->"
      assert_includes instruction, ".hive-state/bench-runtime"
      refute_includes instruction, "\$REPO_ROOT/harness/"
      assert_equal :state_file_marker, stage.status_mode
    end
  end

  def test_agent_stages_use_codex_control_plane_with_campaign_sized_timeouts
    expected_timeouts = {
      "extract" => 3600,
      "generate" => 604_800,
      "judge" => 604_800,
      "publish" => 3600
    }

    expected_timeouts.each do |name, timeout_sec|
      stage = stages_by_name.fetch(name)

      assert_equal "codex", stage.agent
      assert_nil stage.effort
      assert_equal timeout_sec, stage.timeout_sec
    end
  end

  def test_packaged_runtime_contains_campaign_driver_and_runner_image
    runtime = Hive::Workflows::Bench::RUNTIME_DIR

    assert_path_exists File.join(runtime, "harness", "hive_run.rb")
    assert_path_exists File.join(runtime, "harness", "lib", "campaign_contract.rb")
    assert_path_exists File.join(runtime, "harness", "lib", "judge_slate.rb")
    assert_path_exists File.join(runtime, "harness", "lib", "judge_process.rb")
    assert_path_exists File.join(runtime, "harness", "lib", "judge_process_worker.rb")
    assert_path_exists File.join(runtime, "harness", "lib", "controller_git.sh")
    assert_path_exists File.join(runtime, "harness", "lib", "opencode_bench_runtime.rb")
    assert_path_exists File.join(runtime, "harness", "lib", "opencode_bench_launcher.sh")
    assert_path_exists File.join(runtime, "harness", "lib", "pi_bench_launcher.sh")
    assert_path_exists File.join(runtime, "harness", "lib", "provider_egress_proxy.rb")
    assert_path_exists File.join(runtime, "harness", "lib", "token_report.rb")
    assert_path_exists File.join(runtime, "harness", "profiles", "pi_openrouter_models.json")
    assert_path_exists File.join(runtime, "campaign.yml.example")
    assert_path_exists File.join(runtime, "Dockerfile.runner")
  end

  def test_packaged_runtime_routes_ox_alpha_max_through_pi_without_plan_review
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    script = <<~'RUBY'
      require "json"
      require "profiles/candidates"
      require "lib/hive_config"
      candidate = HiveBench::Candidates.by_id("all-ox-alpha@max")
      abort "missing max candidate" unless candidate
      puts JSON.generate(
        "candidate" => candidate.to_h,
        "config" => HiveBench::HiveConfig.to_h(candidate)
      )
    RUBY

    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{harness}", "-e", script)

    assert status.success?, out + err
    payload = JSON.parse(out)
    candidate = payload.fetch("candidate")
    config = payload.fetch("config")
    assert_equal "glm-5.3-flash-max", candidate.fetch("model_version")
    assert_equal %w[pi pi pi], candidate.values_at("plan", "execute", "review")
    %w[plan execute open_pr review_ci review_triage review_fix].each do |stage|
      assert_equal "openrouter/z-ai/glm-5.3-flash:max", config.dig("models", stage, "model")
    end
    assert_equal false, config.dig("plan_review", "enabled")
  end

  def test_packaged_runtime_recovers_redacted_opencode_usage_from_hive_database
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    Dir.mktmpdir("hive-bench-opencode-usage") do |target|
      db_path = File.join(target, ".hb", "hive-home", "usage.db")
      FileUtils.mkdir_p(File.dirname(db_path))
      SQLite3::Database.new(db_path) do |db|
        db.execute <<~SQL
          CREATE TABLE token_usage (
            agent TEXT NOT NULL, model TEXT, actual_backend TEXT, actual_model TEXT,
            stage TEXT, input INTEGER, output INTEGER, cached INTEGER,
            cache_read INTEGER, cache_write INTEGER,
            input_available INTEGER, output_available INTEGER, cached_available INTEGER,
            cache_read_available INTEGER, cache_write_available INTEGER
          )
        SQL
        db.execute(
          "INSERT INTO token_usage VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
          [ "opencode", "openrouter/stealth/ox-alpha", "openrouter", "stealth/ox-alpha",
            "3-plan", 2_392, 130, 13_440, 13_440, 0, 1, 1, 1, 1, 1 ]
        )
      end
      script = <<~'RUBY'
        require "json"
        require "lib/token_report"
        puts JSON.generate(HiveBench::TokenReport.scan_cell(ARGV.fetch(0)))
      RUBY

      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{harness}", "-e", script, target
      )

      assert status.success?, out + err
      usage = JSON.parse(out).fetch("openrouter/stealth/ox-alpha")
      assert_equal 2_392, usage.fetch("input")
      assert_equal 130, usage.fetch("output")
      assert_equal 13_440, usage.fetch("cache_read")
      assert_equal 0, usage.fetch("cache_write")
    end
  end

  def test_packaged_runtime_gives_opencode_the_same_shell_capability_as_pi
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    script = <<~'RUBY'
      require "json"
      require "profiles/candidates"
      require "lib/hive_config"
      candidate = HiveBench::Candidates.by_id("all-ox-alpha-opencode@high")
      puts JSON.generate(HiveBench::HiveConfig.to_h(candidate).fetch("permissions"))
    RUBY

    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{harness}", "-e", script)

    assert status.success?, out + err
    permissions = JSON.parse(out)
    assert_equal "scoped", permissions.fetch("preset")
    assert_equal [ "Read", "Write", "Edit", "Bash(*)" ], permissions.fetch("tools")
  end

  def test_packaged_runtime_routes_ox_alpha_opencode_through_disclosed_model
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    script = <<~'RUBY'
      require "json"
      require "profiles/candidates"
      require "lib/hive_config"
      candidate = HiveBench::Candidates.by_id("all-ox-alpha-opencode@high")
      puts JSON.generate(HiveBench::HiveConfig.to_h(candidate))
    RUBY

    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{harness}", "-e", script)

    assert status.success?, out + err
    config = JSON.parse(out)
    assert config.dig("agents", "opencode", "config", "provider", "openrouter", "models", "z-ai/glm-5.3-flash")
    assert_equal "openrouter/z-ai/glm-5.3-flash", config.dig("models", "plan", "model")
    assert_equal "high", config.dig("models", "plan", "effort")
  end

  def test_pi_launcher_always_loads_the_packaged_tool_stream_extension
    launcher = File.join(
      Hive::Workflows::Bench::RUNTIME_DIR,
      "harness", "lib", "pi_bench_launcher.sh"
    )
    Dir.mktmpdir("hive-bench-pi-launcher") do |root|
      argv_path = File.join(root, "argv")
      real_pi = File.join(root, "pi")
      extension = File.join(root, "pi-tool-stream.ts")
      File.write(extension, "// fixture\n")
      File.write(real_pi, <<~SH)
        #!/bin/sh
        printf '%s\n' "$@" >#{argv_path}
      SH
      FileUtils.chmod(0o755, real_pi)

      _out, err, status = Open3.capture3(
        {
          "HB_PI_REAL_BIN" => real_pi,
          "HB_PI_TOOL_STREAM" => extension
        },
        "bash", launcher, "--model", "openrouter/z-ai/glm-5.3-flash:high"
      )

      assert status.success?, err
      assert_equal [
        "--extension", extension,
        "--model", "openrouter/z-ai/glm-5.3-flash:high"
      ], File.readlines(argv_path, chomp: true)
    end
  end

  def test_pi_tool_stream_extension_covers_the_current_disclosed_route
    extension = File.read(File.join(
                            Hive::Workflows::Bench::RUNTIME_DIR,
                            "harness", "lib", "pi_tool_stream.ts"
                          ))

    assert_includes extension, '"z-ai/glm-5.3-flash"'
    assert_includes extension, "tool_stream: true"
  end

  def test_packaged_runtime_seals_hive_source_from_pi_and_opencode
    runtime = Hive::Workflows::Bench::RUNTIME_DIR
    dockerfile = File.read(File.join(runtime, "Dockerfile.runner"))
    driver = File.read(File.join(runtime, "harness", "lib", "hive_driver.rb"))
    stages = File.read(File.join(runtime, "harness", "lib", "hive_stages.sh"))
    controller_git = File.read(File.join(runtime, "harness", "lib", "controller_git.sh"))
    pi_launcher = File.read(File.join(runtime, "harness", "lib", "pi_bench_launcher.sh"))
    opencode_launcher = File.read(File.join(runtime, "harness", "lib", "opencode_bench_launcher.sh"))

    assert_includes dockerfile, 'io.hive.bench.hive-build-sha="${HIVE_BUILD_SHA}"'
    assert_includes dockerfile, "chmod -R go-rwx /opt/hb/control-bundle"
    assert_includes dockerfile, "rm -rf /usr/local/bundle/gems/hive-cli-*"
    assert_includes dockerfile, "gem build agent-cli-runtime.gemspec"
    assert_includes dockerfile, "gem install ./agent-cli-runtime-*.gem --no-document"
    assert_includes dockerfile, "AgentCliRuntime.respond_to?(:extract_provider_error)"
    assert_includes dockerfile, "defined?(AgentCliRuntime::OpenCode::Permissions)"
    assert_includes driver, "HB_REQUIRE_SEALED_AGENT_RUNTIME"
    assert_includes driver, 'runner image #{image} is not the sealed Hive build'
    assert_includes driver, '"--user", "0:0"'
    assert_includes stages, "HB_ERROR hive_runtime_visible_to_candidate"
    assert_includes stages, "CONTROLLER_BIN=/opt/hb/controller-bin"
    assert_includes controller_git, "--reuid=1000"
    assert_includes controller_git, 'args[position]="$HB_CONTROLLER_ORIGIN"'
    assert_includes stages, 'cat >"$CONTROLLER_BIN/gh"'
    [ pi_launcher, opencode_launcher ].each do |launcher|
      assert_includes launcher, "--bounding-set=-all --inh-caps=-all --ambient-caps=-all"
      assert_includes launcher, "GEM_HOME=/usr/local/bundle"
    end

    harness = File.join(runtime, "harness")
    script = <<~'RUBY'
      require "json"
      require "profiles/candidates"
      require "lib/hive_driver"
      sha = "a" * 40
      labels = {
        "io.hive.bench.hive-build-sha" => sha,
        "io.hive.bench.runtime-visibility" => "sealed-control-bundle-v1"
      }
      hive_runtime = { root: "/host/hive", gem_home: "/host/gems", version: "0.7.2", build_sha: sha }
      driver = HiveBench::HiveDriver.new(
        reuse_existing: false,
        reuse_unverified: false,
        hive_runtime: hive_runtime,
        image_inspector: ->(_image) { labels }
      )
      candidate = HiveBench::Candidates.by_id("all-ox-alpha@max")
      driver.send(:verify_sealed_runtime!, candidate, hive_runtime)
      puts JSON.generate(driver.send(:hive_runtime_args, hive_runtime))
    RUBY
    out, err, status = Open3.capture3(
      { "HB_REQUIRE_SEALED_AGENT_RUNTIME" => "1" },
      RbConfig.ruby, "-I#{harness}", "-e", script
    )

    assert status.success?, err
    args = JSON.parse(out)
    assert_includes args, "GEM_HOME=/opt/hb/control-bundle"
    assert_includes args, "HB_SEALED_AGENT_RUNTIME=1"
    refute args.any? { |arg| arg.include?("/host/hive") || arg.include?("/host/gems") }
  end

  def test_packaged_runner_entrypoint_honors_both_command_protocols
    runtime = Hive::Workflows::Bench::RUNTIME_DIR
    entrypoint = File.join(runtime, "hb-entrypoint.sh")
    dockerfile = File.read(File.join(runtime, "Dockerfile.runner"))
    dockerignore = File.read(File.join(runtime, ".dockerignore"))

    # The image must ship the dispatching entrypoint, and the build context
    # must admit it (the .dockerignore excludes everything but the pinned
    # hive snapshot by default).
    assert_path_exists entrypoint
    assert File.executable?(entrypoint)
    assert_includes dockerfile, "COPY hb-entrypoint.sh /usr/local/bin/hb-entrypoint"
    assert_includes dockerfile, 'ENTRYPOINT ["/usr/local/bin/hb-entrypoint"]'
    assert_includes dockerignore, "!hb-entrypoint.sh"

    Dir.mktmpdir("hive-bench-entrypoint") do |root|
      # Docker runs the container argv as ENTRYPOINT-args + CMD-args; simulate
      # that assembly by exec'ing the script with the CMD arguments appended.
      # HOME is pointed at the temp dir so the login shell (-l) stays hermetic,
      # and the host bundler env is scrubbed — the runner image has none of it.
      container_env = {
        "HOME" => root,
        "PATH" => ENV.fetch("PATH")
      }
      ENV.each_key do |key|
        next unless key.start_with?("BUNDLE", "BUNDLER", "GEM_", "RUBY")

        container_env[key] = nil
      end
      run_container = lambda do |*cmd_args|
        Open3.capture3(container_env, entrypoint, *cmd_args, stdin_data: "")
      end

      # exec-style argv protocol (the previously broken case): every argument
      # must survive as its own argv element — bash's `-c` used to swallow only
      # the first word and discard the rest as positional parameters.
      proof = File.join(root, "proof")
      out, err, status = run_container.call(
        "sh", "-c", "printf passed > #{proof}"
      )
      assert status.success?, "argv protocol failed: #{out}#{err}"
      assert_equal "passed", File.read(proof)

      # The argv protocol preserves argument boundaries (no shell re-parsing).
      split_proof = File.join(root, "split-proof")
      out, err, status = run_container.call(
        "sh", "-c", 'printf "%s|%s" "$1" "$2" > ' + split_proof,
        "placeholder", "first", "second arg"
      )
      assert status.success?, "argv splitting failed: #{out}#{err}"
      assert_equal "first|second arg", File.read(split_proof)

      # Single shell-command-string protocol (isolation.sh gen/gate callers):
      # must keep working under the login shell.
      string_proof = File.join(root, "string-proof")
      out, err, status = run_container.call(
        "printf stringed > #{string_proof}"
      )
      assert status.success?, "command-string protocol failed: #{out}#{err}"
      assert_equal "stringed", File.read(string_proof)
    end
  end

  def test_runner_dockerfile_installs_entrypoint_before_dropping_to_runner_user
    dockerfile = File.read(
      File.join(Hive::Workflows::Bench::RUNTIME_DIR, "Dockerfile.runner")
    )
    lines = dockerfile.lines

    user_runner = lines.index { |line| line.start_with?("USER runner") }
    assert user_runner, "Dockerfile.runner must switch to USER runner"

    # /usr/local/bin is root-owned, so every build instruction touching the
    # entrypoint (COPY, chmod) must run while the build is still root. After
    # `USER runner`, the COPY succeeds but RUN chmod fails with
    # "chmod: changing permissions of /usr/local/bin/hb-entrypoint: Operation
    # not permitted" and the image never builds.
    installs = lines.each_index.select do |i|
      lines[i].include?("hb-entrypoint") &&
        (lines[i].start_with?("COPY") || lines[i].start_with?("RUN chmod"))
    end
    assert installs.any?, "Dockerfile.runner must install /usr/local/bin/hb-entrypoint"
    installs.each do |i|
      assert_operator i, :<, user_runner,
        "entrypoint install at Dockerfile line #{i + 1} must precede USER runner " \
        "at line #{user_runner + 1}: the runner user cannot chmod the root-owned copy"
    end
  end

  def test_sealed_controller_git_ignores_candidate_hooks_and_push_redirects
    wrapper = File.join(
      Hive::Workflows::Bench::RUNTIME_DIR,
      "harness", "lib", "controller_git.sh"
    )
    Dir.mktmpdir("hive-bench-controller-git") do |root|
      origin = File.join(root, "origin.git")
      redirected = File.join(root, "redirected.git")
      work = File.join(root, "work")
      controller_bin = File.join(root, "controller-bin")
      controller_id = File.join(controller_bin, "id")
      FileUtils.mkdir_p(controller_bin)
      # Host runner UIDs vary; the sealed runtime always invokes Git as uid 1000.
      File.write(controller_id, "#!/bin/sh\nprintf '1000\\n'\n")
      FileUtils.chmod(0o755, controller_id)
      controller_env = {
        "HB_CONTROLLER_ORIGIN" => origin,
        "PATH" => "#{controller_bin}:#{ENV.fetch("PATH")}"
      }
      run_git = lambda do |*argv|
        out, err, status = Open3.capture3("/usr/bin/git", *argv)
        assert status.success?, "git #{argv.join(' ')} failed: #{out}#{err}"
      end
      run_git.call("init", "-q", "--bare", origin)
      run_git.call("init", "-q", "--bare", redirected)
      run_git.call("init", "-q", "-b", "main", work)
      run_git.call("-C", work, "config", "user.email", "bench@example.test")
      run_git.call("-C", work, "config", "user.name", "Bench")
      File.write(File.join(work, "README.md"), "candidate\n")
      run_git.call("-C", work, "add", "README.md")
      run_git.call("-C", work, "commit", "-q", "-m", "candidate")
      run_git.call("-C", work, "remote", "add", "origin", origin)
      run_git.call("-C", work, "config", "remote.origin.pushurl", redirected)

      hook_marker = File.join(root, "pre-push-ran")
      hook = File.join(work, ".git", "hooks", "pre-push")
      File.write(hook, "#!/bin/sh\ntouch #{hook_marker}\n")
      FileUtils.chmod(0o755, hook)

      resolved, err, status = Open3.capture3(
        controller_env,
        "bash", wrapper, "-C", work, "remote", "get-url", "--push", "--all", "origin"
      )
      assert status.success?, err
      assert_equal origin, resolved.strip

      _out, err, status = Open3.capture3(
        controller_env,
        "bash", wrapper, "-C", work, "push", "-q", "origin", "main"
      )

      assert status.success?, err
      _out, _err, origin_status = Open3.capture3(
        "/usr/bin/git", "--git-dir", origin, "rev-parse", "main"
      )
      _out, _err, redirected_status = Open3.capture3(
        "/usr/bin/git", "--git-dir", redirected, "rev-parse", "main"
      )
      assert origin_status.success?, "controller origin did not receive main"
      refute redirected_status.success?, "candidate pushurl received main"
      refute_path_exists hook_marker
      File.symlink(wrapper, File.join(controller_bin, "git"))
      require "hive/managed_git"
      _out, err, status = Hive::ManagedGit.capture3(work, "rev-parse", "HEAD", env: controller_env)
      assert status.success?, "managed Git must work after environment scrubbing: #{err}"
      resolved, err, status = Hive::ManagedGit.capture3(work, "remote", "get-url", "origin", env: controller_env)
      assert status.success?, err
      assert_equal "/opt/hb/controller-state/origin.git", resolved.strip

      run_git.call("-C", work, "config", "url.#{redirected}.insteadOf", origin)
      _out, err, status = Open3.capture3(controller_env, "bash", wrapper, "-C", work, "push", origin, "main")
      refute status.success?
      assert_match(/refuses URL rewriting/, err)
    end
  end

  def test_unsealed_review_origin_accepts_shallow_candidate_history
    runtime = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness", "lib")
    stages = File.read(File.join(runtime, "hive_stages.sh"))
    setup = stages[/^  ORIGIN=.*?(?=^  cat >)/m]
    refute_nil setup
    Dir.mktmpdir("hive-bench-review-origin") do |root|
      source = File.join(root, "source")
      work = File.join(root, "work")
      state = File.join(root, "controller-state")
      FileUtils.mkdir_p(state)
      commands = [
        [ "init", "-q", "-b", "main", source ],
        [ "-C", source, "-c", "user.name=Bench", "-c", "user.email=bench@example.test",
          "commit", "--allow-empty", "-qm", "first" ],
        [ "-C", source, "-c", "user.name=Bench", "-c", "user.email=bench@example.test",
          "commit", "--allow-empty", "-qm", "second" ],
        [ "clone", "-q", "--depth=1", "file://#{source}", work ],
        [ "-C", work, "remote", "remove", "origin" ]
      ]
      commands.each do |args|
        _out, err, status = Open3.capture3("git", *args)
        assert status.success?, err
      end
      template = File.join(root, "candidate-template")
      FileUtils.mkdir_p(template)
      File.write(File.join(template, "candidate-file"), "must not be copied")
      File.write(File.join(root, ".gitconfig"), "[init]\n  templateDir = #{template}\n")
      env = { "CONTROLLER_STATE" => state, "BENCH_WORK" => work,
              "HB_CONTROLLER_ORIGIN" => nil, "HB_SEALED_AGENT_RUNTIME" => "0", "HOME" => root }
      2.times do
        _out, err, status = Open3.capture3(
          env, "bash", "-uc", setup.gsub("git -C /work", 'git -C "$BENCH_WORK"')
        )
        assert status.success?, err
      end
      origin, err, status = Open3.capture3("git", "-C", work, "remote", "get-url", "origin")
      assert status.success?, err
      assert_equal File.join(state, "origin.git"), origin.strip
      refute_path_exists File.join(origin.strip, "candidate-file")
      _out, err, status = Open3.capture3("git", "--git-dir=#{origin.strip}", "rev-parse", "main")
      assert status.success?, err
    end
  end

  def test_generate_exports_campaign_sealed_runtime_requirement
    instruction = File.read(stages_by_name.fetch("generate").instruction)
    contract = File.read(File.join(
                           Hive::Workflows::Bench::RUNTIME_DIR,
                           "harness", "lib", "campaign_contract.rb"
                         ))

    assert_includes contract, "isolation.sealed_agent_runtime must be true or false"
    assert_includes instruction,
                    'env << "HB_REQUIRE_SEALED_AGENT_RUNTIME=1" if isolation["sealed_agent_runtime"] == true'
  end

  def test_packaged_sealed_runtime_restores_host_ownership_after_container_exit
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    script = <<~'RUBY'
      require "json"
      require "profiles/candidates"
      require "lib/hive_driver"

      sha = "a" * 40
      labels = {
        "io.hive.bench.hive-build-sha" => sha,
        "io.hive.bench.runtime-visibility" => "sealed-control-bundle-v1"
      }
      hive_runtime = { root: "/host/hive", gem_home: "/host/gems", version: "0.7.2", build_sha: sha }
      captured = nil
      driver = HiveBench::HiveDriver.new(
        reuse_existing: false,
        reuse_unverified: false,
        hive_runtime: hive_runtime,
        image_inspector: ->(_image) { labels },
        runner: ->(command) { captured = command }
      )
      driver.define_singleton_method(:network_args) { [] }
      driver.define_singleton_method(:auth_mounts) { |_candidate, _out_dir| [] }
      driver.define_singleton_method(:env_args) { |_candidate| [] }
      driver.send(
        :run_container,
        "task-slug", "base-sha", "/host/work", HiveBench::Candidates.by_id("all-ox-alpha@max"),
        "/host/out", hive_runtime: hive_runtime
      )
      puts JSON.generate(captured)
    RUBY
    out, err, status = Open3.capture3(
      { "HB_REQUIRE_SEALED_AGENT_RUNTIME" => "1" },
      RbConfig.ruby, "-I#{harness}", "-e", script
    )

    assert status.success?, out + err
    command = JSON.parse(out)
    shell = command.last
    cleanup = "trap 'chown -R #{Process.uid}:#{Process.gid} /work 2>/dev/null || true' EXIT"
    assert_includes shell, cleanup
    assert_operator shell.index(cleanup), :<, shell.index("timeout ")
  end

  def test_packaged_runtime_emits_a_hive_valid_opencode_config
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    script = <<~'RUBY'
      require "profiles/candidates"
      require "lib/hive_config"
      puts HiveBench::HiveConfig.to_yaml(
        HiveBench::Candidates.by_id("all-ox-alpha-opencode@high")
      )
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{harness}", "-e", script)
    assert status.success?, out + err

    Dir.mktmpdir("hive-bench-opencode-config") do |project|
      state = File.join(project, ".hive-state")
      FileUtils.mkdir_p(state)
      File.write(File.join(state, "config.yml"), out)

      previous = ENV["HIVE_BENCH_ALLOW_DISABLED_PLAN_REVIEW"]
      ENV["HIVE_BENCH_ALLOW_DISABLED_PLAN_REVIEW"] = "1"
      config = Hive::Config.load(project)

      assert_equal [ "Read", "Write", "Edit", "Bash(*)" ], config.dig("permissions", "tools")
      refute config.dig("agents", "opencode").key?("isolation")
    ensure
      ENV["HIVE_BENCH_ALLOW_DISABLED_PLAN_REVIEW"] = previous
    end
  end

  def test_packaged_runtime_resolves_the_immutable_inherited_dogfood_deployment
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    Dir.mktmpdir("hive-bench-dogfood-runtime") do |tmp|
      state_root = File.join(tmp, "state", "hive")
      staging = File.join(state_root, "deployments", "staging")
      gem_home = File.join(tmp, "gem-home")
      wrapper_dir = File.join(tmp, "bin")
      FileUtils.mkdir_p([ File.join(staging, "bin"), File.join(staging, "lib"), gem_home, wrapper_dir ])
      File.write(File.join(staging, "bin", "hive"), "#!/bin/sh\nprintf '0.7.2\\n'\n")
      FileUtils.chmod(0o755, File.join(staging, "bin", "hive"))
      File.write(File.join(staging, "lib", "hive.rb"), "# complete runtime\n")
      File.write(File.join(wrapper_dir, "hive"), "#!/bin/sh\nexit 1\n")
      FileUtils.chmod(0o755, File.join(wrapper_dir, "hive"))
      system("git", "-C", staging, "init", "-q", "-b", "main", exception: true)
      system("git", "-C", staging, "config", "user.email", "bench@example.com", exception: true)
      system("git", "-C", staging, "config", "user.name", "Bench Test", exception: true)
      system("git", "-C", staging, "add", ".", exception: true)
      system("git", "-C", staging, "commit", "-qm", "dogfood runtime", exception: true)
      build_sha, = Open3.capture2("git", "-C", staging, "rev-parse", "HEAD")
      build_sha = build_sha.strip
      deployment_id = "hive-dogfood-#{build_sha[0, 9]}"
      deployment = File.join(state_root, "deployments", deployment_id)
      FileUtils.mv(staging, deployment)

      script = <<~'RUBY'
        require "json"
        require "lib/hive_driver"
        puts JSON.generate(HiveBench::HiveDriver.allocate.send(:active_hive_runtime))
      RUBY
      env = {
        "PATH" => "#{wrapper_dir}:#{ENV.fetch("PATH")}",
        "HB_HIVE_BIN" => nil,
        "HB_HIVE_GEM_HOME" => gem_home,
        "HIVE_RUNTIME_CHANNEL" => "dogfood",
        "HIVE_RUNTIME_DEPLOYMENT_ID" => deployment_id,
        "HIVE_RUNTIME_BUILD_SHA" => build_sha,
        "HIVE_DOGFOOD_STATE_ROOT" => state_root
      }
      out, err, status = Open3.capture3(env, RbConfig.ruby, "-I#{harness}", "-e", script)

      assert status.success?, out + err
      runtime = JSON.parse(out)
      assert_equal deployment, runtime.fetch("root")
      assert_equal gem_home, runtime.fetch("gem_home")
      assert_equal "0.7.2", runtime.fetch("version")
    end
  end

  def test_packaged_runtime_gives_candidates_only_the_historical_base_git_object
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    Dir.mktmpdir("hive-bench-source-history") do |source|
      git = lambda do |*args|
        out, err, status = Open3.capture3("git", "-C", source, *args)
        assert status.success?, err
        out.strip
      end
      git.call("init", "-q", "-b", "main")
      git.call("config", "user.email", "bench@example.com")
      git.call("config", "user.name", "Bench Test")
      File.write(File.join(source, "value.txt"), "base\n")
      git.call("add", "value.txt")
      git.call("commit", "-qm", "historical base")
      base = git.call("rev-parse", "HEAD")
      File.write(File.join(source, "value.txt"), "gold answer\n")
      git.call("commit", "-qam", "public reference solution")
      reference = git.call("rev-parse", "HEAD")
      target = File.join(source, "candidate")
      script = <<~'RUBY'
        require "lib/hive_driver"
        HiveBench::HiveDriver.allocate.send(:setup_repo, *ARGV)
      RUBY

      _out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{harness}", "-e", script, source, base, target
      )

      assert status.success?, err
      shallow, = Open3.capture2("git", "-C", target, "rev-parse", "--is-shallow-repository")
      assert_equal "true", shallow.strip
      visible, = Open3.capture2("git", "-C", target, "log", "--all", "--format=%H")
      assert_equal [ base ], visible.lines.map(&:strip)
      _missing, _err, reference_status = Open3.capture3(
        "git", "-C", target, "cat-file", "-e", "#{reference}^{commit}"
      )
      refute reference_status.success?, "reference solution object leaked into candidate clone"
      assert_equal [], Dir.glob(File.join(target, ".git", "refs", "remotes", "**", "*"))
    end
  end

  def test_packaged_runtime_records_and_enforces_provider_only_generation_egress
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    script = <<~'RUBY'
      require "json"
      require "profiles/candidates"
      require "lib/hive_driver"
      driver = HiveBench::HiveDriver.allocate
      candidate = HiveBench::Candidates.by_id("all-ox-alpha@max")
      identity = driver.send(
        :generation_identity,
        { "task_id" => "task" }, candidate, "base",
        hive_runtime: { version: "test" }
      )
      puts JSON.generate(
        "network" => driver.send(:network_args),
        "environment" => driver.send(:env_args, candidate),
        "identity" => identity
      )
    RUBY
    env = {
      "HB_REQUIRE_EGRESS_ALLOWLIST" => "1",
      "HB_GEN_NETWORK" => "bench-provider-only",
      "HB_GEN_HTTPS_PROXY" => "http://bench-egress:3128"
    }

    out, err, status = Open3.capture3(env, RbConfig.ruby, "-I#{harness}", "-e", script)

    assert status.success?, err
    payload = JSON.parse(out)
    assert_equal [ "--network", "bench-provider-only" ], payload.fetch("network")
    proxy_env = payload.fetch("environment")
    %w[HTTPS_PROXY HTTP_PROXY ALL_PROXY].each do |name|
      assert_includes proxy_env, "#{name}=http://bench-egress:3128"
    end
    assert_includes proxy_env, "NODE_USE_ENV_PROXY=1"
    assert_equal 3, payload.dig("identity", "schema_version")
    assert_equal "base-only-shallow", payload.dig("identity", "isolation", "source_history")
    assert_equal "provider-allowlist", payload.dig("identity", "isolation", "generation_egress")
    assert_equal "host-mounted", payload.dig("identity", "isolation", "runtime_visibility")

    _out, missing_err, missing_status = Open3.capture3(
      { "HB_REQUIRE_EGRESS_ALLOWLIST" => "1", "HB_GEN_NETWORK" => nil,
        "HB_GEN_HTTPS_PROXY" => nil },
      RbConfig.ruby, "-I#{harness}", "-e", script
    )
    refute missing_status.success?
    assert_includes missing_err, "benchmark requires provider-only generation egress"
  end

  def test_codex_judge_can_route_the_pinned_model_through_openrouter
    runtime = Hive::Workflows::Bench::RUNTIME_DIR
    harness = File.join(runtime, "harness")

    Dir.mktmpdir("hive-bench-codex-provider") do |root|
      argv_log = File.join(root, "argv.json")
      path_log = File.join(root, "path.txt")
      codex_home_log = File.join(root, "codex-home.txt")
      cwd_log = File.join(root, "cwd.txt")
      fake_codex = File.join(root, "codex")
      fake_codex_ruby = File.join(root, "codex.rb")
      File.write(fake_codex_ruby, <<~RUBY)
        require "json"
        File.write(ENV.fetch("ARGV_LOG"), JSON.generate(ARGV))
        File.write(ENV.fetch("CODEX_HOME_LOG"), ENV.fetch("CODEX_HOME"))
        File.write(ENV.fetch("CWD_LOG"), Dir.pwd)
        STDIN.read
        puts JSON.generate(score: 7.5, reason: "routed")
      RUBY
      File.write(fake_codex, <<~'SH')
        #!/bin/sh
        printf '%s' "$PATH" >"$PATH_LOG"
        exec ruby "$FAKE_CODEX_RUBY" "$@"
      SH
      FileUtils.chmod(0o755, fake_codex)

      script = <<~RUBY
        $LOAD_PATH.unshift(#{harness.inspect})
        require "lib/codex_judge"
        abort("wrong default timeout") unless HiveBench::CodexJudge::DEFAULT_TIMEOUT == 3600
        judge = HiveBench::CodexJudge.judge_fn(
          bin: #{fake_codex.inspect},
          model: "gpt-5.6-sol",
          effort: "ultra",
          provider: "openrouter",
          provider_model: "openai/gpt-5.6-sol"
        )
        verdict = judge.call(prompt: "judge this", seed: 1)
        abort("wrong verdict") unless verdict[:score] == 7.5
        require "lib/judge_provenance"
        metadata = HiveBench::JudgeProvenance.metadata(
          "gpt-5.6-sol",
          efforts: { "gpt-5.6-sol" => "ultra" },
          routes: {
            "gpt-5.6-sol" => {
              provider: "openrouter",
              provider_model: "openai/gpt-5.6-sol"
            }
          }
        )
        abort("missing provider provenance") unless metadata == {
          "reasoning_effort" => "ultra",
          "reasoning_effort_explicit" => true,
          "judge_provider" => "openrouter",
          "judge_provider_model" => "openai/gpt-5.6-sol"
        }
      RUBY
      env = {
        "ARGV_LOG" => argv_log,
        "PATH_LOG" => path_log,
        "CODEX_HOME_LOG" => codex_home_log,
        "CWD_LOG" => cwd_log,
        "FAKE_CODEX_RUBY" => fake_codex_ruby,
        "CODEX_HOME" => "/operator-profile-canary",
        "OPENROUTER_API_KEY" => "secret-canary"
      }

      _out, err, status = Open3.capture3(env, RbConfig.ruby, "-e", script)

      assert status.success?, err
      argv = JSON.parse(File.read(argv_log))
      assert_equal root, File.read(path_log).split(File::PATH_SEPARATOR).first
      judge_codex_home = File.read(codex_home_log)
      judge_cwd = File.read(cwd_log)
      refute_equal "/operator-profile-canary", judge_codex_home
      refute_equal root, judge_cwd
      refute_path_exists judge_codex_home
      refute_path_exists judge_cwd
      assert_equal "openai/gpt-5.6-sol", argv.fetch(argv.index("-m") + 1)
      assert_includes argv, "--ephemeral"
      assert_includes argv, "--ignore-user-config"
      assert_includes argv, "--ignore-rules"
      assert_includes argv, 'model_provider="openrouter"'
      assert_includes argv, 'model_providers.openrouter.base_url="https://openrouter.ai/api/v1"'
      assert_includes argv, 'model_providers.openrouter.env_key="OPENROUTER_API_KEY"'
      assert_includes argv, 'model_providers.openrouter.wire_api="responses"'
      assert_includes argv, "model_providers.openrouter.requires_openai_auth=false"
      assert_includes argv, "model_reasoning_effort=ultra"
      refute argv.any? { |arg| arg.include?("secret-canary") }
    end
  end

  def test_codex_judge_keeps_chatgpt_auth_home_but_uses_an_empty_ephemeral_workspace
    runtime = Hive::Workflows::Bench::RUNTIME_DIR
    harness = File.join(runtime, "harness")

    Dir.mktmpdir("hive-bench-codex-chatgpt") do |root|
      operator_codex_home = File.join(root, "operator-codex-home")
      FileUtils.mkdir_p(operator_codex_home)
      argv_log = File.join(root, "argv.json")
      codex_home_log = File.join(root, "codex-home.txt")
      cwd_log = File.join(root, "cwd.txt")
      fake_codex = File.join(root, "codex")
      fake_codex_ruby = File.join(root, "codex.rb")
      File.write(fake_codex_ruby, <<~RUBY)
        require "json"
        File.write(ENV.fetch("ARGV_LOG"), JSON.generate(ARGV))
        File.write(ENV.fetch("CODEX_HOME_LOG"), ENV.fetch("CODEX_HOME"))
        File.write(ENV.fetch("CWD_LOG"), Dir.pwd)
        STDIN.read
        puts JSON.generate(score: 8.0, reason: "subscription route")
      RUBY
      File.write(fake_codex, <<~'SH')
        #!/bin/sh
        exec ruby "$FAKE_CODEX_RUBY" "$@"
      SH
      FileUtils.chmod(0o755, fake_codex)

      script = <<~RUBY
        $LOAD_PATH.unshift(#{harness.inspect})
        require "lib/codex_judge"
        verdict = HiveBench::CodexJudge.judge_fn(
          bin: #{fake_codex.inspect},
          model: "gpt-5.6-sol",
          effort: "ultra",
          provider: "chatgpt"
        ).call(prompt: "judge this", seed: 1)
        abort("wrong verdict") unless verdict[:score] == 8.0
      RUBY
      env = {
        "ARGV_LOG" => argv_log,
        "CODEX_HOME_LOG" => codex_home_log,
        "CWD_LOG" => cwd_log,
        "FAKE_CODEX_RUBY" => fake_codex_ruby,
        "CODEX_HOME" => operator_codex_home
      }

      _out, err, status = Open3.capture3(env, RbConfig.ruby, "-e", script)

      assert status.success?, err
      argv = JSON.parse(File.read(argv_log))
      judge_cwd = File.read(cwd_log)
      assert_equal operator_codex_home, File.read(codex_home_log)
      assert_path_exists operator_codex_home
      refute_equal root, judge_cwd
      refute_path_exists judge_cwd
      assert_includes argv, "--ephemeral"
      assert_includes argv, "--ignore-user-config"
      assert_includes argv, "--ignore-rules"
      assert_equal "gpt-5.6-sol", argv.fetch(argv.index("-m") + 1)
      assert_includes argv, "model_reasoning_effort=ultra"
    end
  end

  def test_judge_stage_maps_codex_openrouter_campaign_fields_to_harness_arguments
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    require File.join(harness, "lib/campaign_contract")
    judges = {
      "claude" => { "model" => "claude-fable-5" },
      "codex" => {
        "model" => "gpt-5.6-sol", "reasoning_effort" => "ultra",
        "provider" => "openrouter", "provider_model" => "openai/gpt-5.6-sol"
      },
      "openrouter" => { "model" => "moonshotai/kimi-k2" }
    }

    common = [
      "--claude-judge", "--judge-model", "claude-fable-5",
      "--codex-judge", "--codex-judge-model", "gpt-5.6-sol",
      "--codex-judge-effort", "ultra",
      "--codex-judge-provider", "openrouter",
      "--codex-judge-provider-model", "openai/gpt-5.6-sol",
      "--openrouter-judge"
    ]
    assert_equal common + [ "--openrouter-model", "moonshotai/kimi-k2" ],
                 HiveBench::CampaignContract.judge_arguments(
      judges, openrouter_model_flag: "--openrouter-model"
    )
    assert_equal common + [ "--openrouter-judge-model", "moonshotai/kimi-k2" ],
                 HiveBench::CampaignContract.judge_arguments(
      judges, openrouter_model_flag: "--openrouter-judge-model"
    )
    assert HiveBench::CampaignContract.judges_require_openrouter?(judges)
  end

  def test_campaign_contract_requires_openrouter_for_opencode_candidates
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    require File.join(harness, "profiles/candidates")
    require File.join(harness, "lib/campaign_contract")
    campaign = {
      "candidates" => [ "all-ox-alpha-opencode@high" ],
      "judges" => {
        "claude" => { "model" => "claude-fable-5" },
        "codex" => {
          "model" => "gpt-5.6-sol", "reasoning_effort" => "ultra"
        }
      }
    }

    assert HiveBench::CampaignContract.campaign_requires_openrouter?(campaign)
  end

  def test_campaign_contract_canonicalizes_relative_source_before_marker_use
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    require File.join(harness, "lib/campaign_contract")
    repo = File.expand_path("../../..", __dir__)

    source = HiveBench::CampaignContract.source({ "source" => "." }, repo_root: repo)

    assert_equal repo, source
    assert_nil HiveBench::CampaignContract.validate_marker_runtime!(source)
  end

  def test_campaign_contract_judge_validation_does_not_require_current_generation_catalogs
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    require File.join(harness, "lib/campaign_contract")
    historical = {
      "campaign_id" => "historical-campaign",
      "source" => ".",
      "seeds" => 1,
      "judges" => {
        "claude" => { "model" => "claude-fable-5" },
        "codex" => { "model" => "gpt-5.6-sol", "reasoning_effort" => "high" }
      }
    }

    assert_same historical, HiveBench::CampaignContract.validate_judging!(historical)
  end

  def test_campaign_contract_verifies_strict_egress_before_parallel_cells_start
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    require File.join(harness, "lib/campaign_contract")
    campaign = {
      "isolation" => {
        "require_provider_egress" => true,
        "docker_network" => "bench-provider-only",
        "https_proxy" => "http://bench-egress:3128"
      }
    }
    inspector = lambda do |_network|
      {
        "Internal" => true,
        "Containers" => { "proxy" => { "Name" => "bench-egress" } }
      }
    end

    assert_nil HiveBench::CampaignContract.verify_generation_network!(
      campaign, inspector: inspector
    )
    _stdout, stderr = capture_io do
      assert_raises(SystemExit) do
        HiveBench::CampaignContract.verify_generation_network!(
          campaign,
          inspector: ->(_network) { { "Internal" => false, "Containers" => {} } }
        )
      end
    end
    assert_includes stderr, "must be an internal Docker network"
    instruction = File.read(stages_by_name.fetch("generate").instruction)
    assert_operator instruction.index("verify_generation_network!"), :<,
                    instruction.index("generate_pids=()")
  end

  def test_judge_runtime_guard_rejects_a_pre_retry_snapshot_with_refresh_guidance
    instruction = File.read(stages_by_name.fetch("judge").instruction)
    waiting = instruction.match(
      /(?<body>write_waiting\(\) \{.*?\n\})\n\nwrite_limits_reached\(\)/m
    )&.[](:body)
    guard = instruction.match(
      /(?<body>require_bench_judge_runtime\(\) \{.*?\n\})\n\nif ! require_bench_judge_runtime/m
    )&.[](:body)
    refute_nil waiting, "judge instruction must expose write_waiting"
    refute_nil guard, "judge instruction must expose its runtime capability guard"

    Dir.mktmpdir("hive-bench-old-runtime") do |root|
      harness = File.join(root, "harness")
      FileUtils.mkdir_p(harness)
      File.write(File.join(harness, "hive_run.rb"), "# old runtime\n")
      File.write(File.join(harness, "rejudge.rb"), "module HiveBench; module Rejudge; end; end\n")
      state_file = File.join(root, "judge.md")
      File.write(state_file, "# Judge\n<!-- AGENT_WORKING -->\n")
      shell = <<~BASH
        set -euo pipefail
        STATE_FILE="$1"
        BENCH_ROOT="$2"
        #{waiting}
        #{guard}
        require_bench_judge_runtime
      BASH

      _out, err, status = Open3.capture3(
        { "RUBYLIB" => File.expand_path("../../../lib", __dir__) },
        "bash", "-c", shell, "--", state_file, root
      )

      assert_equal 1, status.exitstatus, err
      body = File.read(state_file)
      assert_includes body, "predates automatic judge retries"
      assert_includes body, "hive init . --workflow bench"
      assert_equal :waiting, Hive::Markers.current(state_file).name
    end
  end

  def test_generate_and_judge_gate_stale_runtime_only_when_host_timeout_is_absent
    Dir.mktmpdir("bench-runtime-preflight") do |root|
      harness = File.join(root, ".hive-state", "bench-runtime", "harness")
      lib = File.join(harness, "lib")
      bin = File.join(root, "bin")
      FileUtils.mkdir_p([ lib, bin ])
      File.symlink(RbConfig.ruby, File.join(bin, "ruby"))
      File.symlink("/bin/rm", File.join(bin, "rm"))
      # This snapshot already supports the independent retry and routing guards.
      File.write(File.join(harness, "rejudge.rb"), <<~RUBY)
        module HiveBench
          module Rejudge; FAILURE_EVENT_VERSION = 1; end
          module Deliberation; FAILURE_EVENT_VERSION = 1; end
          module CodexJudge; PROVIDER_ROUTE_VERSION = 1; end
          module CampaignContract; VERSION = 1; end
        end
        File.write("launched", "judge") if __FILE__ == $PROGRAM_NAME
      RUBY
      File.write(File.join(harness, "hive_run.rb"), 'File.write("launched", "generate")')
      %w[deliberation campaign_contract].each { |name| File.write(File.join(lib, "#{name}.rb"), "") }
      helper = File.join(lib, "judge_process.rb")

      %w[generate judge].each do |stage|
        task = File.join(root, ".hive-state", "stages", stage, "fixture")
        FileUtils.mkdir_p(task)
        instruction = File.read(stages_by_name.fetch(stage).instruction)
        script = instruction.match(/<!-- bench-stage-script -->\n```bash\n(.*?)\n```/m)[1]
        %i[absent unversioned current].product([ false, true ]).each do |version, has_timeout|
          FileUtils.rm_f(helper)
          File.write(helper, "module HiveBench; class JudgeProcess; end; end") if version == :unversioned
          FileUtils.cp(File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness/lib/judge_process.rb"), helper) if version == :current
          timeout = File.join(bin, "timeout")
          FileUtils.rm_f(timeout)
          if has_timeout
            File.write(timeout, "#!/bin/sh\nexit 1\n")
            File.chmod(0o755, timeout)
          end
          state = File.join(task, "#{stage}.md")
          File.write(state, "")
          out, err, status = Open3.capture3({ "PATH" => bin }, "/bin/bash", "-c", script, chdir: task)
          assert status.success?, out + err
          assert_empty err
          assert_equal :waiting, Hive::Markers.current(state).name
          message = File.read(state)
          if version != :current && !has_timeout
            assert_includes message, "host PATH has no timeout"
            assert_includes message, "hive init . --workflow bench"
          else
            assert_includes message, "Missing campaign.yml", "expected to reach the next preflight"
          end
          refute_path_exists File.join(task, "launched")
        end
      end
    end
  end

  def test_packaged_runtime_uses_hive_model_routing_for_flagship_candidates
    runtime = Hive::Workflows::Bench::RUNTIME_DIR
    config = File.read(File.join(runtime, "harness", "lib", "hive_config.rb"))
    stages = File.read(File.join(runtime, "harness", "lib", "hive_stages.sh"))
    candidates = File.read(File.join(runtime, "harness", "profiles", "candidates.rb"))

    assert_includes config, 'config["models"] = models'
    assert_includes config, '"review_reviewers"'
    refute_includes stages, "HB_CODEX_MODEL_"
    refute_includes stages, "HB_GROK_MODEL"
    assert_includes candidates, "opus-5-plan@xhigh->sol-exec@high+sol-opus-review"
    assert_includes candidates, "fable-5-plan@xhigh->sol-exec@high+sol-opus-review"
  end

  def test_failed_rollback_warns_without_masking_the_original_install_error
    ops = Object.new
    ops.define_singleton_method(:hive_state_path) { "/unused/hive-state" }
    ops.define_singleton_method(:run_git!) { |*| raise "index reset failed" }

    _out, err = capture_io do
      Hive::Workflows::Bench.rollback_failed_install!(
        ops,
        destination: "/unused/bench-runtime",
        backup: "/unused/bench-runtime.previous",
        pathspecs: [ "bench-runtime" ],
        runtime_backed_up: false,
        runtime_installed: false
      )
    end

    assert_includes err, "failed to fully roll back bench runtime installation"
    assert_includes err, "RuntimeError: index reset failed"
  end

  def test_failed_runtime_removal_retains_backup_instead_of_nesting_it
    Dir.mktmpdir("hive-bench-rollback") do |hive_state|
      destination = File.join(hive_state, "bench-runtime")
      backup = File.join(hive_state, "bench-runtime.previous")
      FileUtils.mkdir_p(destination)
      FileUtils.mkdir_p(backup)
      File.write(File.join(destination, "new.txt"), "new runtime\n")
      File.write(File.join(backup, "old.txt"), "old runtime\n")
      events = []
      ops = Object.new
      ops.define_singleton_method(:hive_state_path) { hive_state }
      ops.define_singleton_method(:run_git!) { |*| events << :reset }
      original_rm_r = FileUtils.method(:rm_r)
      failing_rm_r = lambda do |path, *args, **kwargs|
        events << :remove
        raise Errno::EACCES, path if path == destination

        original_rm_r.call(path, *args, **kwargs)
      end

      _out, err = capture_io do
        with_replaced_singleton_method(FileUtils, :rm_r, failing_rm_r) do
          Hive::Workflows::Bench.rollback_failed_install!(
            ops,
            destination: destination,
            backup: backup,
            pathspecs: [ "bench-runtime" ],
            runtime_backed_up: true,
            runtime_installed: true
          )
        end
      end

      assert_equal :reset, events.first
      assert_equal "new runtime\n", File.read(File.join(destination, "new.txt"))
      assert_equal "old runtime\n", File.read(File.join(backup, "old.txt"))
      refute_path_exists File.join(destination, File.basename(backup))
      assert_includes err, "previous bench runtime retained at #{backup}"
      assert_includes err, "Errno::EACCES"
    end
  end

  def test_failed_rollback_reports_a_missing_previous_runtime_backup
    Dir.mktmpdir("hive-bench-missing-backup") do |hive_state|
      destination = File.join(hive_state, "bench-runtime")
      backup = File.join(hive_state, "bench-runtime.previous")
      ops = Object.new
      ops.define_singleton_method(:hive_state_path) { hive_state }
      ops.define_singleton_method(:run_git!) { |*| "" }

      _out, err = capture_io do
        Hive::Workflows::Bench.rollback_failed_install!(
          ops,
          destination: destination,
          backup: backup,
          pathspecs: [ "bench-runtime" ],
          runtime_backed_up: true,
          runtime_installed: false
        )
      end

      assert_includes err, "previous bench runtime backup is missing at #{backup}"
    end
  end

  def test_commit_detection_preserves_files_when_head_cannot_be_read
    ops = Object.new
    ops.define_singleton_method(:hive_state_path) { "/unused/hive-state" }
    ops.define_singleton_method(:run_git!) { |*| raise Hive::GitError, "head unavailable" }

    _out, err = capture_io do
      assert Hive::Workflows::Bench.commit_landed?(ops, "before")
    end

    assert_includes err, "could not determine whether bench runtime installation committed"
    assert_includes err, "head unavailable"
  end

  def test_install_retains_the_committed_runtime_when_commit_status_is_observed_after_failure
    with_tmp_dir do |hive_state|
      heads = [ "before\n", "after\n" ]
      ops = Object.new
      ops.define_singleton_method(:hive_state_path) { hive_state }
      ops.define_singleton_method(:run_git!) do |*argv|
        argv.include?("rev-parse") ? heads.shift : ""
      end
      ops.define_singleton_method(:hive_commit) { |**| raise "commit transport failed" }

      assert_raises(RuntimeError) do
        Hive::Workflows::Bench.install_runtime!(ops)
      end
      assert_path_exists File.join(hive_state, "bench-runtime")
    end
  end

  def test_generate_selects_the_sol_runner_for_stage_specific_5_6_models
    instruction = File.read(stages_by_name.fetch("generate").instruction)

    assert_includes instruction, "profile.codex_models"
    assert_includes instruction, 'start_with?("gpt-5.6-")'
    assert_includes instruction, "HB_RUNNER_IMAGE=hive-bench-runner:sol"
  end

  def test_generate_surfaces_provider_only_pending_cells_as_daemon_retryable_limits
    instruction = File.read(stages_by_name.fetch("generate").instruction)

    assert_includes instruction, "write_limits_reached()"
    assert_includes instruction, "exit(quota_only ? 75 : 2)"
    assert_includes instruction, 'if [ "$outcome_status" -eq 75 ]'
    assert_includes instruction, "Hive::Markers.set("
    assert_includes instruction, '"reason" => "limits_reached"'
    assert_includes instruction, '"retry_after" => ARGV.fetch(1)'
  end

  def test_generate_starts_every_unbought_cell_before_reaping_results
    instruction = File.read(stages_by_name.fetch("generate").instruction)
    launch = instruction.index('(cd "$REPO_ROOT" && bash -c "$command" </dev/null) 2>"$err_path" &')
    record_pid = instruction.index('generate_pids+=("$!")')
    launch_loop_end = instruction.index("done <.generate-commands", record_pid)
    wait_loop = instruction.index('for index in "${!generate_pids[@]}"', launch_loop_end)
    reap = instruction.index('wait "${generate_pids[$index]}"', wait_loop)

    refute_nil launch
    refute_nil record_pid
    refute_nil launch_loop_end
    refute_nil wait_loop
    refute_nil reap
    assert_operator launch, :<, launch_loop_end
    assert_operator record_pid, :<, launch_loop_end
    assert_operator launch_loop_end, :<, wait_loop
    assert_operator wait_loop, :<, reap
    assert_includes instruction, 'err_path=".generate-cmd-${generate_index}.err"'
    assert_includes instruction, "trap 'rm -f .generate-validate.out"
    assert_includes instruction, ".generate-cmd-*.err"
  end

  def test_generate_hands_a_preserved_nonterminal_patch_to_judge_without_regeneration
    instruction = File.read(stages_by_name.fetch("generate").instruction)
    validator = instruction.match(
      /set \+e\nruby -ryaml -rjson -e '\n(?<code>.*?)\n' "\$REPO_ROOT" >\.generate-outcome\.out/m
    )
    refute_nil validator, "generate instruction must expose its outcome validator"
    validator_code = validator[:code].gsub(%q('"'"'), "'")

    Dir.mktmpdir("hive-bench-paid-patch") do |root|
      task_dir = File.join(root, "task")
      run_dir = File.join(root, "runs", "paid-patch", "candidate-one--task-one")
      patch_dir = File.join(run_dir, "task-one", "candidate_one", "target")
      FileUtils.mkdir_p([ task_dir, patch_dir ])
      File.write(
        File.join(task_dir, "campaign.yml"),
        {
          "campaign_id" => "paid-patch",
          "tasks" => [ "task-one" ],
          "candidates" => [ "candidate-one" ],
          "exclusions" => []
        }.to_yaml
      )
      result = {
        "cells" => [ {
          "task_id" => "task-one",
          "agent_id" => "candidate-one",
          "run_status" => "execute_failed",
          "judges" => {}
        } ],
        "pending" => [],
        "failed" => []
      }
      results_path = File.join(run_dir, "results.json")
      File.write(results_path, JSON.generate(result))
      patch_path = File.join(patch_dir, "candidate.patch")
      File.write(patch_path, "diff --git a/file b/file\n")

      out, err, status = Open3.capture3(
        RbConfig.ruby, "-ryaml", "-rjson", "-e", validator_code, root,
        chdir: task_dir
      )

      assert status.success?, out + err
      assert_empty out
      assert_empty err

      File.write(patch_path, "")
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-ryaml", "-rjson", "-e", validator_code, root,
        chdir: task_dir
      )

      assert_equal 2, status.exitstatus, out + err
      assert_includes out, "UNFINISHED candidate-one/task-one: judges_pending"
      assert_empty err

      File.write(patch_path, "diff --git a/file b/file\n")
      File.write(results_path, JSON.generate(result.merge("failed" => [ { "reason" => "agent failed" } ])))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-ryaml", "-rjson", "-e", validator_code, root,
        chdir: task_dir
      )

      assert_equal 2, status.exitstatus, out + err
      assert_includes out, "agent failed"
      assert_empty err
    end
  end

  def test_generate_strict_execution_refuses_a_preserved_execute_failed_patch
    instruction = File.read(stages_by_name.fetch("generate").instruction)
    validator = instruction.match(
      /set \+e\nruby -ryaml -rjson -e '\n(?<code>.*?)\n' "\$REPO_ROOT" >\.generate-outcome\.out/m
    )
    refute_nil validator, "generate instruction must expose its outcome validator"
    validator_code = validator[:code].gsub(%q('"'"'), "'")

    Dir.mktmpdir("hive-bench-strict-execution") do |root|
      task_dir = File.join(root, "task")
      run_dir = File.join(root, "runs", "strict-run", "candidate-one--task-one")
      patch_dir = File.join(run_dir, "task-one", "candidate_one", "target")
      FileUtils.mkdir_p([ task_dir, patch_dir ])
      File.write(
        File.join(task_dir, "campaign.yml"),
        {
          "campaign_id" => "strict-run",
          "require_successful_execution" => true,
          "tasks" => [ "task-one" ],
          "candidates" => [ "candidate-one" ],
          "exclusions" => []
        }.to_yaml
      )
      File.write(
        File.join(run_dir, "results.json"),
        JSON.generate(
          "cells" => [ {
            "task_id" => "task-one",
            "agent_id" => "candidate-one",
            "run_status" => "execute_failed",
            "judges" => {}
          } ],
          "pending" => [],
          "failed" => []
        )
      )
      File.write(
        File.join(patch_dir, "candidate.patch"),
        "diff --git a/file b/file\n"
      )

      out, err, status = Open3.capture3(
        RbConfig.ruby, "-ryaml", "-rjson", "-e", validator_code, root,
        chdir: task_dir
      )

      assert_equal 2, status.exitstatus, out + err
      assert_includes out,
                      "UNFINISHED candidate-one/task-one: execute_failed — " \
                      "campaign requires successful execution"
      assert_empty err
    end
  end

  def test_generate_quota_marker_has_canonical_recovery_identity
    instruction = File.read(stages_by_name.fetch("generate").instruction)
    function = instruction.match(
      /(?<body>write_limits_reached\(\) \{.*?\n\})\n\nwrite_complete\(\)/m
    )&.[](:body)
    refute_nil function, "generate instruction must expose write_limits_reached"

    Dir.mktmpdir("hive-bench-quota-marker") do |dir|
      state_file = File.join(dir, "generate.md")
      File.write(state_file, "# Generate\n<!-- AGENT_WORKING -->\n")
      shell = <<~BASH
        set -euo pipefail
        STATE_FILE="$1"
        SOURCE="$2"
        #{function}
        write_limits_reached "provider limit"
      BASH

      _out, err, status = Open3.capture3(
        { "RUBYLIB" => nil, "HIVE_LIMITS_RETRY_COOLDOWN_SEC" => "60" },
        "bash", "-c", shell, "--", state_file, File.expand_path("../../..", __dir__)
      )

      assert status.success?, err
      marker = Hive::Markers.current(state_file)
      assert_equal :error, marker.name
      assert_equal "limits_reached", marker.attrs.fetch("reason")
      assert_match(/\A[0-9a-f]{16}\z/, marker.attrs.fetch("marker_id"))
      refute_nil Hive::Markers.recovery_match_attr(marker.attrs)
    end
  end

  def test_judge_pre_deliberation_gate_classifies_provider_limited_missing_slate_for_retry
    instruction = File.read(stages_by_name.fetch("judge").instruction)
    validator = instruction.match(
      /ruby -I"\$BENCH_ROOT\/harness" -ryaml -rjson -rlib\/judge_slate -e '\n(?<code>.*?)\n' "\$REPO_ROOT\/\$RESULTS" \.judge-rejudge\.err/m
    )
    refute_nil validator, "judge instruction must expose its pre-deliberation slate validator"

    gate_position = instruction.index(validator[0])
    deliberation_position = instruction.index("harness/deliberate.rb")
    refute_nil deliberation_position, "judge instruction must invoke deliberate.rb"
    assert_operator gate_position, :<, deliberation_position,
                    "the complete judge slate must be required before deliberation spends"

    Dir.mktmpdir("hive-bench-judge-slate") do |root|
      campaign = {
        "campaign_id" => "slate-test",
        "source" => "unused",
        "seeds" => 3,
        "tasks" => [ "task-one" ],
        "candidates" => [ "candidate-one" ],
        "exclusions" => [],
        "judges" => {
          "claude" => { "model" => "claude-fable-5" },
          "codex" => { "model" => "gpt-5.6-sol", "reasoning_effort" => "ultra" }
        }
      }
      results = {
        "cells" => [ {
          "task_id" => "task-one",
          "agent_id" => "candidate-one",
          "run_status" => "generated",
          "judges" => {
            "gpt-5.6-sol" => { "sample_count" => 3, "reasoning_effort" => "ultra" }
          }
        } ]
      }
      campaign_path = File.join(root, "campaign.yml")
      results_path = File.join(root, "results.json")
      stderr_path = File.join(root, "rejudge.err")
      File.write(campaign_path, campaign.to_yaml)
      File.write(results_path, bound_bench_fixture_json(results))
      failure_event = lambda do |judge, limits_reached|
        "HIVE_BENCH_JUDGE_FAILURE #{JSON.generate(
          "task_id" => "task-one",
          "agent_id" => "candidate-one",
          "judge" => judge,
          "limits_reached" => limits_reached,
          "detail" => "provider failure"
        )}\n"
      end
      File.write(stderr_path, failure_event.call("fable-5", true))
      runtime_harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")

      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )

      assert_equal 75, status.exitstatus, "provider quota must request daemon retry: #{out}#{err}"
      assert_empty err
      assert_includes out, "MISSING_JUDGES candidate-one task-one"

      File.write(stderr_path, failure_event.call("fable-5", false))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )

      assert_equal 2, status.exitstatus, "non-quota judge failures must remain manual: #{out}#{err}"
      assert_empty err

      sol_record = results.dig("cells", 0, "judges").delete("gpt-5.6-sol")
      File.write(results_path, bound_bench_fixture_json(results))
      File.write(
        stderr_path,
        failure_event.call("fable-5", true) + failure_event.call("gpt-5.6-sol", false)
      )
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )

      assert_equal 2, status.exitstatus,
                   "an unrelated quota must not excuse a non-quota incomplete judge: #{out}#{err}"
      assert_empty err

      results.dig("cells", 0, "judges")["gpt-5.6-sol"] = sol_record

      results.dig("cells", 0, "judges")["fable-5"] = {
        "sample_count" => 2,
        "reasoning_effort" => "unspecified"
      }
      File.write(results_path, bound_bench_fixture_json(results))
      File.write(stderr_path, failure_event.call("fable-5", true))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )
      assert_equal 75, status.exitstatus,
                   "matching quota evidence must retry an undersampled judge: #{out}#{err}"
      assert_includes out, "UNDERSAMPLED_JUDGE candidate-one task-one fable-5"

      File.write(stderr_path, "HIVE_BENCH_JUDGE_FAILURE 5\n")
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )
      assert_equal 2, status.exitstatus,
                   "an undersampled judge without exact quota evidence must remain manual: #{out}#{err}"

      results.dig("cells", 0, "judges", "gpt-5.6-sol")["reasoning_effort"] = "high"
      File.write(results_path, bound_bench_fixture_json(results))
      File.write(stderr_path, failure_event.call("fable-5", true))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )
      assert_equal 2, status.exitstatus,
                   "an effort mismatch must remain manual even beside quota evidence: #{out}#{err}"
      assert_includes out, "JUDGE_EFFORT_MISMATCH candidate-one task-one gpt-5.6-sol"
      results.dig("cells", 0, "judges", "gpt-5.6-sol")["reasoning_effort"] = "ultra"

      expected_cell = results.fetch("cells").first
      results["cells"] = []
      File.write(results_path, bound_bench_fixture_json(results))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )
      assert_equal 2, status.exitstatus, "a missing cell must remain manual: #{out}#{err}"
      assert_includes out, "MISSING_CELL candidate-one task-one"

      results["cells"] = [ expected_cell, expected_cell.merge("task_id" => "unexpected-task") ]
      File.write(results_path, bound_bench_fixture_json(results))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )
      assert_equal 2, status.exitstatus, "an unexpected cell must remain manual: #{out}#{err}"
      assert_includes out, "UNEXPECTED_CELL candidate-one unexpected-task"

      results["cells"] = [ expected_cell ]

      results.dig("cells", 0, "judges")["fable-5"] = {
        "sample_count" => 3,
        "reasoning_effort" => "unspecified"
      }
      File.write(results_path, bound_bench_fixture_json(results))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )

      assert status.success?, "a complete judge slate must pass: #{out}#{err}"
      assert_empty out
      assert_empty err

      campaign["require_successful_execution"] = true
      results.dig("cells", 0)["run_status"] = "execute_failed"
      File.write(campaign_path, campaign.to_yaml)
      File.write(results_path, bound_bench_fixture_json(results))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, stderr_path,
        chdir: root
      )

      assert_equal 2, status.exitstatus,
                   "strict campaigns must not judge failed execution: #{out}#{err}"
      assert_includes out, "INVALID_RUN_STATUS candidate-one task-one execute_failed"
      assert_empty err
    end
  end

  def test_judge_quota_marker_has_canonical_recovery_identity
    instruction = File.read(stages_by_name.fetch("judge").instruction)
    function = instruction.match(
      /(?<body>write_limits_reached\(\) \{.*?\n\})\n\nwrite_complete\(\)/m
    )&.[](:body)
    refute_nil function, "judge instruction must expose write_limits_reached"

    Dir.mktmpdir("hive-bench-judge-quota-marker") do |dir|
      state_file = File.join(dir, "judge.md")
      File.write(
        state_file,
        "# Judge\n<!-- AGENT_WORKING -->\n" +
          ("x" * (Hive::Markers::MAX_MARKER_SCAN_BYTES + 1))
      )
      shell = <<~BASH
        set -euo pipefail
        STATE_FILE="$1"
        SOURCE="$2"
        #{function}
        write_limits_reached "provider limit"
      BASH

      _out, err, status = Open3.capture3(
        { "RUBYLIB" => nil, "HIVE_LIMITS_RETRY_COOLDOWN_SEC" => "60" },
        "bash", "-c", shell, "--", state_file, File.expand_path("../../..", __dir__)
      )

      assert status.success?, err
      marker = Hive::Markers.current(state_file)
      assert_equal :error, marker.name
      assert_equal "limits_reached", marker.attrs.fetch("reason")
      assert_match(/\A[0-9a-f]{16}\z/, marker.attrs.fetch("marker_id"))
      refute_nil Hive::Markers.recovery_match_attr(marker.attrs)
      assert_operator Time.iso8601(marker.attrs.fetch("retry_after")), :>, Time.now.utc
    end
  end

  def test_rejudge_uses_typed_provider_limit_evidence_without_trusting_model_output
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    script = <<~RUBY
      require "rejudge"
      limits = ->(**) { raise HiveBench::ProviderLimitError, "provider usage limit" }
      prose = ->(**) { raise "judge output discussed HTTP 429 rate limit exceeded" }
      result = HiveBench::Rejudge.judge_all(
        { "fable-5" => limits, "gpt-5.6-sol" => prose }, "plan", "diff", nil,
        task_id: "task-one", agent_id: "candidate-one"
      )
      abort "judge should fail soft" unless result.empty?
    RUBY

    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{harness}", "-e", script)

    assert status.success?, out + err
    assert_empty out
    events = err.lines.filter_map do |line|
      next unless line.start_with?("HIVE_BENCH_JUDGE_FAILURE ")

      JSON.parse(line.delete_prefix("HIVE_BENCH_JUDGE_FAILURE "))
    end.to_h { |event| [ event.fetch("judge"), event ] }
    assert_equal %w[fable-5 gpt-5.6-sol], events.keys.sort
    assert_equal true, events.fetch("fable-5").fetch("limits_reached")
    assert_equal false, events.fetch("gpt-5.6-sol").fetch("limits_reached"),
                 "model-authored quota prose must not forge retry evidence"
  end

  def test_cli_judges_on_a_path_without_timeout
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    require File.join(harness, "lib/claude_judge")
    require File.join(harness, "lib/codex_judge")
    assert_equal 1200, HiveBench::ClaudeJudge::DEFAULT_TIMEOUT
    assert_equal 3600, HiveBench::CodexJudge::DEFAULT_TIMEOUT

    Dir.mktmpdir("bench-judge-path") do |root|
      fake = File.join(root, "judge")
      File.write(fake, <<~'SH')
        #!/bin/sh
        read -r prompt
        case "$prompt" in
          args) printf '{"score":7,"reason":"%s"}' "$*" ;;
          quota) printf "You've hit your session limit · resets 7:40pm (Europe/London)"; exit 1 ;;
          signal) kill -TERM "$$" ;;
          malformed) printf 'unscored' ;;
          *) printf 'ordinary failure' >&2; exit 124 ;;
        esac
      SH
      File.chmod(0o755, fake)
      with_env("PATH" => root) do
        claude = HiveBench::ClaudeJudge.judge_fn(bin: "judge")
        assert_equal "-p", claude.call(prompt: "args", seed: 1)[:reason]
        pinned = HiveBench::ClaudeJudge.judge_fn(bin: "judge", model: "opus")
        assert_equal "-p --model opus", pinned.call(prompt: "args", seed: 1)[:reason]
        quota = assert_raises(HiveBench::ProviderLimitError) { claude.call(prompt: "quota", seed: 0) }
        assert_includes quota.message, "You've hit your session limit · resets 7:40pm (Europe/London)"
        [ HiveBench::ClaudeJudge, HiveBench::CodexJudge ].each do |adapter|
          [ 0, 1.5, "0.5m" ].each do |duration|
            judge = adapter.judge_fn(bin: "judge", model: nil, timeout_s: duration)
            verdict = judge.call(prompt: "args", seed: 0)
            assert_equal 7, verdict[:score]
            refute_includes verdict[:reason].split, "-m"
          end
          judge = adapter.judge_fn(bin: "judge")
          error = assert_raises(adapter::Error) { judge.call(prompt: "ordinary", seed: 0) }
          assert_includes error.message, "exited 124: ordinary failure"
          error = assert_raises(adapter::Error) { judge.call(prompt: "signal", seed: 0) }
          assert_includes error.message, "terminated by signal #{Signal.list.fetch('TERM')}"
          error = assert_raises(adapter::Error) { judge.call(prompt: "malformed", seed: 0) }
          assert_includes error.message, "no parseable"
          error = assert_raises(adapter::Error) { adapter.judge_fn(bin: "missing-cli").call(prompt: "", seed: 0) }
          assert_match(/missing-cli.*No such file/i, error.message)
        end
      end
    end
  end

  def test_claude_judge_types_trusted_cli_quota_evidence_without_trusting_model_prose
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    script = <<~'RUBY'
      require "lib/claude_judge"
      status = HiveBench::JudgeProcess::Status.new(1, nil)
      responses = [
        [ "partial answer", "you've hit your usage limit", status ],
        [ "mise ~/.config/mise/config.toml tools: claude@2.1.233\n" \
          "You've hit your session limit · resets 7:40pm (Europe/London)\n", "", status ],
        [ "mise ~/.config/mise/config.toml tools: claude@2.1.233\n" \
          "You're out of usage credits. Switch to another model, or manage usage credits at " \
          "claude.ai/settings/usage?from=cc_cli_limit_message, to continue.\n", "", status ],
        [ JSON.generate(
          "type" => "result", "is_error" => true, "terminal_reason" => "api_error",
          "api_error_status" => 429,
          "result" => "You're out of usage credits. Switch to another model."
        ), "mise ~/.config/mise/config.toml tools: claude@2.1.233\n", status ],
        [ JSON.generate(
          "type" => "result", "is_error" => false, "terminal_reason" => "end_turn",
          "api_error_status" => 429,
          "result" => "the candidate handles HTTP 429 rate limit exceeded"
        ), "", status ],
        [ "analysis\nYou've hit your session limit · resets 7:40pm (Europe/London)\n", "", status ],
        [ "the candidate handles HTTP 429 rate limit exceeded", "", status ]
      ]
      HiveBench::JudgeProcess.define_singleton_method(:capture) do |*, **|
        out, err, status = responses.shift
        HiveBench::JudgeProcess::Result.new(stdout: out, stderr: err, status: status,
          cleanup: HiveBench::JudgeProcess::Cleanup.new(limitations: []))
      end
      judge = HiveBench::ClaudeJudge.judge_fn
      errors = 7.times.map do
        judge.call(prompt: "prompt", seed: 1)
      rescue StandardError => e
        [ e.class.name, e.message ]
      end
      abort errors.inspect unless errors.map(&:first) == [
        "HiveBench::ProviderLimitError", "HiveBench::ProviderLimitError", "HiveBench::ProviderLimitError",
        "HiveBench::ProviderLimitError",
        "HiveBench::JudgeOutput::Error",
        "HiveBench::JudgeOutput::Error",
        "HiveBench::JudgeOutput::Error"
      ]
      abort errors.inspect unless errors.first(4).all? { |error| error.last.start_with?("limits_reached: ") }
    RUBY

    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{harness}", "-e", script)

    assert status.success?, out + err
  end

  def test_deliberation_emits_typed_provider_limit_evidence_for_each_round
    harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
    script = <<~'RUBY'
      require "lib/deliberation"
      calls = Hash.new(0)
      fable = lambda do |**|
        calls[:fable] += 1
        raise HiveBench::ProviderLimitError, "provider usage limit" if calls[:fable] == 2

        { score: 7.0, reason: "initial" }
      end
      sol = ->(**) { { score: 4.0, reason: "strict", discussion: "checked" } }
      deliberation = HiveBench::Deliberation.new(
        judge_fns: { "fable-5" => fable, "gpt-5.6-sol" => sol },
        judge_template: "{{PLAN}}\n{{CANDIDATE}}\n{{REFERENCE_SECTION}}",
        deliberate_template: "{{PLAN}}\n{{CANDIDATE}}\n{{REFERENCE_SECTION}}\n{{OWN_SCORE}}\n{{OWN_REASON}}\n{{OTHER_VERDICTS}}"
      )
      verdicts = deliberation.call(
        plan: "plan", candidate_diff: "diff", reference: nil,
        task_id: "task-one", agent_id: "candidate-one"
      )
      abort verdicts.inspect unless verdicts.fetch("fable-5").final.nil?

      round_one_limit = ->(**) { raise HiveBench::ProviderLimitError, "provider usage limit" }
      round_one = HiveBench::Deliberation.new(
        judge_fns: { "fable-5" => round_one_limit, "gpt-5.6-sol" => sol },
        judge_template: "{{PLAN}}\n{{CANDIDATE}}\n{{REFERENCE_SECTION}}",
        deliberate_template: "{{PLAN}}\n{{CANDIDATE}}\n{{REFERENCE_SECTION}}\n{{OWN_SCORE}}\n{{OWN_REASON}}\n{{OTHER_VERDICTS}}"
      )
      verdicts = round_one.call(
        plan: "plan", candidate_diff: "diff", reference: nil,
        task_id: "task-two", agent_id: "candidate-one"
      )
      abort verdicts.inspect unless verdicts.empty?
    RUBY

    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{harness}", "-e", script)

    assert status.success?, out + err
    events = err.lines.filter_map do |line|
      next unless line.start_with?("HIVE_BENCH_JUDGE_FAILURE ")

      JSON.parse(line.delete_prefix("HIVE_BENCH_JUDGE_FAILURE "))
    end.to_h { |event| [ event.fetch("task_id"), event ] }
    assert_equal %w[task-one task-two], events.keys.sort
    assert_equal "candidate-one", events.fetch("task-one").fetch("agent_id")
    assert_equal "fable-5", events.fetch("task-one").fetch("judge")
    assert_equal true, events.fetch("task-one").fetch("limits_reached")
    assert_match(/round 2/, events.fetch("task-one").fetch("detail"))
    assert_equal "candidate-one", events.fetch("task-two").fetch("agent_id")
    assert_equal "fable-5", events.fetch("task-two").fetch("judge")
    assert_equal true, events.fetch("task-two").fetch("limits_reached")
    assert_match(/round 1/, events.fetch("task-two").fetch("detail"))
  end

  def test_judge_validation_rejects_a_missing_round_two_verdict
    instruction = File.read(stages_by_name.fetch("judge").instruction)
    skip_filter = instruction.match(
      /ruby -ryaml -rjson -e '\n(?<code>.*?)\n' "\$REPO_ROOT\/\$DELIB" "\$DELIB_SKIP"/m
    )
    refute_nil skip_filter, "judge instruction must classify retryable deliberations"
    validator_start = instruction.rindex(
      "ruby -I\"$BENCH_ROOT/harness\" -ryaml -rjson -rlib/judge_slate -e '\n"
    )
    refute_nil validator_start, "judge instruction must expose its final artifact validator"
    validator = instruction[validator_start..].match(
      /ruby -I"\$BENCH_ROOT\/harness" -ryaml -rjson -rlib\/judge_slate -e '\n(?<code>.*?)\n' "\$REPO_ROOT\/\$RESULTS" "\$REPO_ROOT\/\$DELIB" \.judge-deliberate\.err/m
    )
    refute_nil validator, "judge instruction must expose its final artifact validator"

    Dir.mktmpdir("hive-bench-judge-validator") do |root|
      campaign = {
        "campaign_id" => "validator-test",
        "source" => "unused",
        "seeds" => 1,
        "tasks" => [ "task-one" ],
        "candidates" => [ "candidate-one" ],
        "exclusions" => [],
        "judges" => {
          "claude" => { "model" => "claude-fable-5" },
          "codex" => { "model" => "gpt-5.6-sol", "reasoning_effort" => "ultra" }
        }
      }
      results = {
        "cells" => [ {
          "task_id" => "task-one",
          "agent_id" => "candidate-one",
          "run_status" => "generated",
          "judges" => {
            "fable-5" => { "sample_count" => 1, "reasoning_effort" => "unspecified" },
            "gpt-5.6-sol" => { "sample_count" => 1, "reasoning_effort" => "ultra" }
          }
        } ]
      }
      verdict = lambda do |effort|
        {
          "initial" => 7.0,
          "initial_reason" => "initial reason",
          "final" => 7.0,
          "final_reason" => "final reason",
          "discussion" => "checked the other referee's claims",
          "reasoning_effort" => effort
        }
      end
      deliberation = {
        "cells" => [ {
          "task_id" => "task-one",
          "agent_id" => "candidate-one",
          "judges" => {
            "fable-5" => verdict.call("unspecified"),
            "gpt-5.6-sol" => verdict.call("ultra")
          }
        } ]
      }
      bound_bench_fixture_json(results)
      deliberation["cells"].first.merge!(results["cells"].first.slice("generation_id", "record_kind", "artifact_binding", "evaluation_context"))
      campaign_path = File.join(root, "campaign.yml")
      results_path = File.join(root, "results.json")
      deliberation_path = File.join(root, "deliberation.json")
      stderr_path = File.join(root, "deliberate.err")
      runtime_harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
      File.write(campaign_path, campaign.to_yaml)
      File.write(results_path, bound_bench_fixture_json(results))
      File.write(deliberation_path, JSON.generate(deliberation))
      File.write(stderr_path, "")

      skip_path = File.join(root, "skip.json")
      _out, err, status = Open3.capture3(
        RbConfig.ruby, "-ryaml", "-rjson", "-e", skip_filter[:code], deliberation_path, skip_path,
        chdir: root
      )
      assert status.success?, err
      assert_equal 1, JSON.parse(File.read(skip_path)).fetch("cells").size
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path,
        chdir: root
      )
      assert status.success?, "complete deliberation should validate: #{out}#{err}"

      deliberation["cells"].first["generation_id"] = "retired-generation"
      File.write(deliberation_path, JSON.generate(deliberation))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path, chdir: root
      )
      assert_equal 2, status.exitstatus, out + err
      assert_includes out, "MISSING_DELIBERATION"
      deliberation["cells"].first["generation_id"] = results["cells"].first["generation_id"]

      deliberation.dig("cells", 0, "judges", "gpt-5.6-sol")["final"] = nil
      File.write(deliberation_path, JSON.generate(deliberation))
      _out, err, status = Open3.capture3(
        RbConfig.ruby, "-ryaml", "-rjson", "-e", skip_filter[:code], deliberation_path, skip_path,
        chdir: root
      )
      assert status.success?, err
      assert_empty JSON.parse(File.read(skip_path)).fetch("cells"),
                   "the incomplete cell must remain eligible for a deliberation retry"

      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path,
        chdir: root
      )

      refute status.success?, "a null final verdict must keep the judge stage incomplete"
      assert_empty err
      assert_includes out, "INCOMPLETE_DELIBERATION candidate-one task-one gpt-5.6-sol"
      assert_includes out, "final"

      failure_event = lambda do |judge, limits_reached|
        "HIVE_BENCH_JUDGE_FAILURE #{JSON.generate(
          "task_id" => "task-one",
          "agent_id" => "candidate-one",
          "judge" => judge,
          "limits_reached" => limits_reached,
          "detail" => "round 2 provider failure"
        )}\n"
      end
      File.write(stderr_path, failure_event.call("gpt-5.6-sol", true))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path,
        chdir: root
      )
      assert_equal 75, status.exitstatus, "matching quota evidence must schedule retry: #{out}#{err}"

      File.write(stderr_path, failure_event.call("gpt-5.6-sol", false))
      _out, _err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path,
        chdir: root
      )
      assert_equal 2, status.exitstatus, "non-quota round failure must remain manual"

      File.write(
        stderr_path,
        failure_event.call("gpt-5.6-sol", true) + failure_event.call("gpt-5.6-sol", false)
      )
      _out, _err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path,
        chdir: root
      )
      assert_equal 2, status.exitstatus, "mixed same-judge failures must remain manual"

      File.write(stderr_path, "HIVE_BENCH_JUDGE_FAILURE {malformed\n")
      _out, _err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path,
        chdir: root
      )
      assert_equal 2, status.exitstatus, "malformed failure evidence must remain manual"

      deliberation.dig("cells", 0, "judges", "gpt-5.6-sol")["reasoning_effort"] = "high"
      File.write(deliberation_path, JSON.generate(deliberation))
      File.write(stderr_path, failure_event.call("gpt-5.6-sol", true))
      _out, _err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path,
        chdir: root
      )
      assert_equal 2, status.exitstatus, "effort mismatch must remain manual"
      deliberation.dig("cells", 0, "judges", "gpt-5.6-sol")["reasoning_effort"] = "ultra"
      File.write(deliberation_path, JSON.generate(deliberation))

      File.write(
        stderr_path,
        failure_event.call("gpt-5.6-sol", true) + failure_event.call("fable-5", false)
      )
      _out, _err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path,
        chdir: root
      )
      assert_equal 2, status.exitstatus,
                   "a non-quota failure from the previously complete judge must make the retry manual"

      deliberation["cells"] = []
      File.write(deliberation_path, JSON.generate(deliberation))
      File.write(stderr_path, failure_event.call("fable-5", true))
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-ryaml", "-rjson", "-rlib/judge_slate",
        "-e", validator[:code], results_path, deliberation_path, stderr_path,
        chdir: root
      )
      assert_equal 75, status.exitstatus,
                   "a missing transcript caused by one typed quota failure must retry: #{out}#{err}"
    end
  end

  def test_descriptor_carries_transition_verbs_after_inbox
    assert_equal [ nil, "extract", "generate", "judge", "publish", nil ],
                 descriptor.stages.map { |stage| stage.advance_verb&.name }
  end
  def bound_bench_fixture_json(data)
    data.fetch("cells").each do |cell|
      cell["generation_id"] ||= "fixture-generation"
      cell["record_kind"] ||= "generation"
      cell["artifact_binding"] ||= { "task_id" => cell["task_id"], "base_commit" => "base", "patch_sha256" => "a" * 64, "plan_sha256" => "b" * 64 }
      cell["evaluation_context"] ||= { "plan_sha256" => "b" * 64, "reference_mode" => "withheld" }
      cell.fetch("judges", {}).each_value do |judge|
        judge["mean"] ||= 7.0
        judge["evidence_binding"] = cell.slice("generation_id", "artifact_binding", "evaluation_context")
      end
    end
    JSON.generate(data)
  end

  def test_publish_recomputes_mixed_and_all_ineligible_rankings_and_repeats_safely
    instruction = File.read(stages_by_name.fetch("publish").instruction)
    script = instruction.match(/<!-- bench-stage-script -->\n```bash\n(.*?)\n```/m)[1]
    Dir.mktmpdir("bench-publication") do |root|
      task = File.join(root, ".hive-state", "stages", "5-publish", "fixture")
      runtime = File.join(root, ".hive-state", "bench-runtime")
      run = File.join(root, "runs", "publication")
      FileUtils.mkdir_p([ task, run ])
      FileUtils.cp_r(Hive::Workflows::Bench::RUNTIME_DIR, runtime)
      File.write(File.join(task, "campaign.yml"), { "campaign_id" => "publication", "corpus_version" => "v" }.to_yaml)
      cell = { "task_id" => "t", "agent_id" => "A", "mode" => "hive", "run_status" => "generated", "subset" => "gated",
               "gate" => { "status" => "pass" }, "judges" => { "X" => { "mean" => 2.0 } }, "efficiency" => { "cost_usd" => 3.0 } }
      bound_bench_fixture_json("cells" => [ cell ])
      cell["gate"]["evidence_binding"] = cell.slice("generation_id", "artifact_binding")
      failed = Marshal.load(Marshal.dump(cell))
      failed.merge!("task_id" => "failed", "run_status" => "timed_out", "generation_id" => "failed-attempt")
      failed["artifact_binding"]["task_id"] = "failed"
      failed["judges"]["X"]["mean"] = 9.0
      bound_bench_fixture_json("cells" => [ failed ])
      failed["gate"]["evidence_binding"] = failed.slice("generation_id", "artifact_binding")
      [ [ cell, failed ], [ failed ] ].each do |cells|
        path = File.join(run, "results.json")
        File.write(path, JSON.generate("cells" => cells, "agents" => { "stale" => { "judged" => { "mean_quality" => { "X" => 10 } } } }))
        first = nil
        2.times do
          File.write(File.join(task, "publish.md"), "# Publication\n")
          out, err, status = Open3.capture3("bash", "-c", script, chdir: task)
          assert status.success?, out + err
          summary = File.read(File.join(task, "publish.md"))
          assert_includes summary, "<!-- COMPLETE -->"
          assert_includes summary, "Diagnostic judged"
          refute_includes summary, "X=9.0"
          refute_includes summary, "stale"
          merged = JSON.parse(File.read(path))
          assert_equal cells.size - 1, merged.dig("agents", "A", "judged", "scored_cells")
          assert_equal 3.0 * cells.size, merged.dig("agents", "A", "efficiency", "total_cost_usd")
          assert_equal first, merged["agents"] if first
          first = merged["agents"]
          assert_includes summary, "preliminary / unranked" if cells.size == 1
        end
      end
    end
  end

  def test_strict_judge_stage_rejects_partial_execution_before_any_judge_call
    instruction = File.read(stages_by_name.fetch("judge").instruction)
    script = instruction.match(/<!-- bench-stage-script -->\n```bash\n(.*?)\n```/m)[1]
    Dir.mktmpdir("bench-strict-judging") do |root|
      task = File.join(root, ".hive-state", "stages", "4-judge", "fixture")
      runtime = File.join(root, ".hive-state", "bench-runtime")
      run = File.join(root, "runs", "strict-judging")
      FileUtils.mkdir_p([ task, run ])
      FileUtils.cp_r(Hive::Workflows::Bench::RUNTIME_DIR, runtime)
      # The runtime capability probe loads rejudge without invoking it. A fake
      # adapter leaves a durable trace only if judging actually gets called.
      adapter = File.join(root, "judge_probe.rb")
      calls = File.join(root, "judge.calls")
      File.write(adapter, <<~RUBY)
        require #{File.join(runtime, 'harness/rejudge').inspect}
        module HiveBench::Rejudge
          def self.run(**)
            File.write(#{calls.inspect}, "called")
            raise "strict execution guard failed"
          end
        end
      RUBY
      campaign = { "campaign_id" => "strict-judging", "source" => root, "seeds" => 1,
                   "require_successful_execution" => true, "tasks" => [ "t" ], "candidates" => [ "A" ],
                   "judges" => { "claude" => { "model" => "claude-fable-5" },
                                 "codex" => { "model" => "gpt-5.6-sol", "reasoning_effort" => "ultra" } } }
      File.write(File.join(task, "campaign.yml"), campaign.to_yaml)
      File.write(File.join(run, "results.json"), JSON.generate("cells" => [ { "task_id" => "t", "agent_id" => "A", "run_status" => "execute_failed" } ]))
      out, err, status = Open3.capture3({ "RUBYOPT" => "-r#{adapter}" }, "bash", "-c", script, chdir: task)
      assert status.success?, out + err
      summary = File.read(File.join(task, "judge.md"))
      assert_includes summary, "campaign requires generated or empty_diff before judging"
      assert_includes summary, "<!-- WAITING -->"
      refute_path_exists calls
    end
  end

  def test_generate_passes_candidate_plan_source_to_hive_run
    instruction = File.read(stages_by_name.fetch("generate").instruction)
    assert_includes instruction, '"--plan-source", "candidate"'
  end

  def test_judge_deliberation_merge_averages_only_current_eligible_generations
    instruction = File.read(stages_by_name.fetch("judge").instruction)
    merger = instruction.match(
      /ruby -I"\$BENCH_ROOT\/harness" -rjson -rlib\/result_evidence -e '\n(?<code>.*?)\n' "\$REPO_ROOT\/\$DELIB" "\$REPO_ROOT\/\$DELIB\.next" "\$REPO_ROOT\/\$RESULTS"/m
    )
    refute_nil merger, "judge instruction must expose its deliberation union snippet"

    Dir.mktmpdir("bench-delib-merge") do |root|
      runtime_harness = File.join(Hive::Workflows::Bench::RUNTIME_DIR, "harness")
      old_path = File.join(root, "deliberation.json")
      new_path = File.join(root, "deliberation.json.next")
      results_path = File.join(root, "results.json")

      binding = { "task_id" => "t", "base_commit" => "base", "patch_sha256" => "a" * 64, "plan_sha256" => "b" * 64 }
      context = { "plan_sha256" => "b" * 64, "reference_mode" => "withheld" }
      retired = {
        "task_id" => "t", "agent_id" => "A", "generation_id" => "retired-gen",
        "record_kind" => "generation", "artifact_binding" => binding, "evaluation_context" => context,
        "judges" => {
          "fable-5" => { "initial" => 2.0, "final" => 2.0, "delta" => 0.0 },
          "gpt-5.6-sol" => { "initial" => 8.0, "final" => 8.0, "delta" => 0.0 }
        }
      }
      current = {
        "task_id" => "t", "agent_id" => "A", "generation_id" => "current-gen",
        "record_kind" => "generation", "artifact_binding" => binding, "evaluation_context" => context,
        "judges" => {
          "fable-5" => { "initial" => 7.0, "final" => 8.0, "delta" => 1.0 },
          "gpt-5.6-sol" => { "initial" => 9.0, "final" => 8.0, "delta" => -1.0 }
        }
      }
      File.write(old_path, JSON.generate("cells" => [ retired ]))
      File.write(new_path, JSON.generate("cells" => [ current ]))
      File.write(results_path, JSON.generate("cells" => [
        current.merge("run_status" => "generated")
      ]))

      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{runtime_harness}", "-rjson", "-rlib/result_evidence",
        "-e", merger[:code], old_path, new_path, results_path
      )
      assert status.success?, out + err

      merged = JSON.parse(File.read(old_path))
      assert_equal 2, merged.fetch("cells").size, "retired transcripts stay inspectable in cells[]"
      summary = merged.fetch("summary")
      assert_equal 1, summary.fetch("cells")
      assert_equal 2.0, summary.fetch("mean_spread_before")
      assert_equal 0.0, summary.fetch("mean_spread_after")
      assert_equal({ "fable-5" => 1.0, "gpt-5.6-sol" => -1.0 }, summary.fetch("mean_revision_by_judge"))
      assert_equal({ "fable-5" => 1.0, "gpt-5.6-sol" => 1.0 }, summary.fetch("mean_abs_revision_by_judge"))
    end
  end
end
