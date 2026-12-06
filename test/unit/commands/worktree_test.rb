require "test_helper"
require "base64"
require "digest"
require "json"
require "hive/commands/worktree"
require "hive/runtime_control_plane/operational_inspection"

class HiveCommandsWorktreeTest < Minitest::Test
  include HiveTestHelper

  FakeTask = Struct.new(
    :slug, :stage_index, :stage_name, :folder, :state_file, :project_root, :project_name,
    keyword_init: true
  )

  def setup
    @root = Dir.mktmpdir("hive-worktree-command")
    @worktree = File.join(@root, "worktree")
    FileUtils.mkdir_p(@worktree)
    run!("git", "-C", @worktree, "init", "-b", "main", "--quiet")
    run!("git", "-C", @worktree, "config", "user.email", "t@example.com")
    run!("git", "-C", @worktree, "config", "user.name", "T")
    run!("git", "-C", @worktree, "config", "commit.gpgsign", "false")
    File.write(File.join(@worktree, "seed.txt"), "seed\n")
    run!("git", "-C", @worktree, "add", ".")
    run!("git", "-C", @worktree, "commit", "-m", "seed", "--quiet")

    folder = File.join(@root, ".hive-state", "stages", "6-review", "demo-260813-abcd")
    FileUtils.mkdir_p(folder)
    Hive::TaskMeta.write(folder, id: 42, slug: "demo-260813-abcd", display_name: nil)
    prepare_test_task_lease_repository(folder)
    @task = FakeTask.new(
      slug: "demo-260813-abcd", stage_index: 6, stage_name: "review",
      folder: folder, state_file: File.join(folder, "task.md"),
      project_root: @root, project_name: "demo"
    )
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "ensure_clean_on_exit_failed", residue_paths: "wiki/residue.md"
    )
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def test_status_emits_exact_machine_readable_residue
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "residue.md"), "residue\n")

    payload = run_command("status")

    assert_equal "hive-worktree", payload.fetch("schema")
    assert_equal "status", payload.fetch("action")
    assert_equal [ "wiki/residue.md" ], payload.fetch("residue_paths")
    assert_equal 1, payload.fetch("untracked_count")
    assert_equal "hive status --operational --json", payload.dig("next_action", "command")
  end

  def test_status_renders_human_readable_recovery_details
    out, = capture_io do
      with_resolved_task do
        Hive::Commands::Worktree.new(
          "status", @task.slug,
          pointer_resolver: ->(_task, _cfg) { @worktree }
        ).call
      end
    end

    assert_includes out, "demo-260813-abcd: status"
    assert_includes out, "worktree: #{@worktree}"
    assert_includes out, "branch: main"
    assert_match(/head: [0-9a-f]+/, out)
    assert_includes out, "residue: (clean)"
    assert_includes out, "next: hive status --operational --json"
  end

  def test_status_resolves_the_strict_owned_pointer_by_default
    canonical_input = nil
    canonical_config = nil
    pointer_args = nil
    worktree = @worktree
    canonical_root = "/canonical/worktrees"

    with_replaced_singleton_method(Hive::Worktree, :canonical_root, lambda { |path, config:|
      canonical_input = path
      canonical_config = config
      canonical_root
    }) do
      with_replaced_singleton_method(Hive::Worktree, :read_owned_pointer, lambda { |folder, **kwargs|
        pointer_args = [ folder, kwargs ]
        { "path" => worktree }
      }) do
        out, = capture_io do
          with_resolved_task do
            Hive::Commands::Worktree.new("status", @task.slug, json: true).call
          end
        end

        assert_equal @worktree, JSON.parse(out).fetch("worktree_path")
      end
    end

    assert_equal @task.project_root, canonical_input
    assert_same Hive::Config::DEFAULTS, canonical_config
    assert_equal(
      [
        @task.folder,
        {
          project_root: @task.project_root, slug: @task.slug,
          expected_root: canonical_root
        }
      ],
      pointer_args
    )
  end

  def test_status_honors_configured_root_with_real_resolver_and_owned_pointer
    project_root = File.join(@root, "configured-project")
    hive_home = File.join(@root, "hive-home")
    configured_root = File.join(@root, "custom-worktrees")
    slug = "configured-root-260824-abcd"
    task_folder = File.join(project_root, ".hive-state", "stages", "6-review", slug)
    worktree_path = File.join(configured_root, slug)
    FileUtils.mkdir_p(task_folder)

    run!("git", "-C", project_root, "init", "-b", "main", "--quiet")
    run!("git", "-C", project_root, "config", "user.email", "t@example.com")
    run!("git", "-C", project_root, "config", "user.name", "T")
    File.write(File.join(project_root, "seed.txt"), "seed\n")
    run!("git", "-C", project_root, "add", ".")
    run!("git", "-C", project_root, "commit", "-m", "seed", "--quiet")
    File.write(
      File.join(project_root, ".hive-state", "config.yml"),
      { "worktree_root" => configured_root }.to_yaml
    )
    run!("git", "-C", project_root, "worktree", "add", "-b", slug, worktree_path, "main")
    Hive::Worktree.new(project_root, slug, worktree_root: configured_root)
                  .write_pointer!(task_folder, slug)
    Hive::Markers.set(File.join(task_folder, "task.md"), :review_error, reason: "probe")

    with_env("HIVE_HOME" => hive_home) do
      Hive::Config.register_project(
        name: File.basename(project_root), path: project_root, repository_identity: nil
      )

      out, = capture_io do
        Hive::Commands::Worktree.new(
          "status", slug, project: File.basename(project_root), json: true
        ).call
      end
      payload = JSON.parse(out)

      assert_equal worktree_path, payload.fetch("worktree_path")
      refute_includes payload.fetch("worktree_path"), ".worktrees.worktrees"
    end
  end

  # hivedev's read-only workspace audit: on a confirmed read-only state root
  # bin/hive activates operational inspection for `worktree status`, which
  # must then leave the runtime database, task folder, and git index untouched.
  def test_status_under_read_only_inspection_writes_nothing
    with_tmp_global_config do |state_home|
      project_root = File.join(@root, "audited-project")
      worktree_root = File.join(@root, "audited-worktrees")
      slug = "audited-261030-abcd"
      task_folder = File.join(project_root, ".hive-state", "stages", "6-review", slug)
      FileUtils.mkdir_p(task_folder)
      run!("git", "-C", project_root, "init", "-b", "main", "--quiet")
      run!("git", "-C", project_root, "config", "user.email", "t@example.com")
      run!("git", "-C", project_root, "config", "user.name", "T")
      File.write(File.join(project_root, "seed.txt"), "seed\n")
      run!("git", "-C", project_root, "add", ".")
      run!("git", "-C", project_root, "commit", "-m", "seed", "--quiet")
      File.write(File.join(project_root, ".hive-state", "config.yml"), { "worktree_root" => worktree_root }.to_yaml)
      run!("git", "-C", project_root, "worktree", "add", "--quiet", "-b", slug, File.join(worktree_root, slug), "main")
      Hive::Worktree.new(project_root, slug, worktree_root: worktree_root).write_pointer!(task_folder, slug)
      Hive::Markers.set(File.join(task_folder, "task.md"), :review_error, reason: "probe")
      Hive::Config.register_project(name: "audited", path: project_root, repository_identity: nil)
      File.write(File.join(worktree_root, slug, "residue.txt"), "residue\n")
      # A stat-only change makes plain `git status` rewrite the index.
      FileUtils.touch(File.join(worktree_root, slug, "seed.txt"), mtime: Time.now + 5)

      database_path = Hive::Paths.runtime_control_plane_path(state_home)
      database = Hive::RuntimeControlPlane::Database.new(path: database_path)
      database.checkpoint!
      database.disconnect
      %w[-wal -shm].each { |suffix| FileUtils.rm_f("#{database_path}#{suffix}") }
      inventory = lambda do
        [ state_home, project_root, worktree_root ].flat_map do |root|
          Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).map do |path|
            [ path, File.lstat(path).then { |stat| [ stat.size, stat.mtime.to_r ] } ]
          end
        end.to_h
      end
      before = inventory.call

      failure = Hive::RuntimeControlPlane::Unavailable.new(
        "Hive state is mounted read-only", code: :state_storage_read_only,
        action: Hive::RuntimeControlPlane::Database::STORAGE_ACTION
      )
      confirmed = Struct.new(:path) { def confirmed_read_only_storage? = true }.new(database_path)
      assert Hive::RuntimeControlPlane::OperationalInspection.activate_from_failure(
        error: failure, argv: [ "worktree", "status", slug, "--project", "audited", "--json" ],
        state_home: state_home, database: confirmed
      )

      out, = capture_io do
        Hive::Commands::Worktree.new("status", slug, project: "audited", json: true).call
      end
      payload = JSON.parse(out)

      assert_equal [ true, "status", File.join(worktree_root, slug), [ "residue.txt" ] ],
                   payload.values_at("ok", "action", "worktree_path", "residue_paths")
      %w[-wal -shm].each { |suffix| refute_path_exists "#{database_path}#{suffix}" }
      after = inventory.call
      assert_empty (before.keys | after.keys).reject { |path| before[path] == after[path] }
    ensure
      Hive::RuntimeControlPlane::OperationalInspection.clear!
    end
  end

  def test_error_envelope_kinds_preserve_resolution_and_lock_failures
    errors = {
      Hive::AmbiguousSlug.new("ambiguous", slug: @task.slug, candidates: []) => "ambiguous_slug",
      Hive::InvalidTaskPath.new("invalid") => "invalid_task_path",
      Hive::ConcurrentRunError.new("locked") => "task_locked",
      StandardError.new("unexpected") => "error"
    }

    errors.each do |error, expected|
      assert_equal expected, command("status").envelope_error_kind(error), error.class.name
    end
  end

  def test_commit_residue_uses_clean_exit_guards_and_keeps_marker_for_coordinator
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "residue.md"), "residue\n")

    payload = run_command("commit-residue")

    assert_equal "commit-residue", payload.fetch("action")
    assert_equal [ "wiki/residue.md" ], payload.fetch("committed_paths")
    assert payload.fetch("clean")
    assert_equal "ensure_clean_on_exit_failed",
                 Hive::Markers.current(@task.state_file).attrs.fetch("reason")
    assert_equal "chore(6-review): commit residual worktree changes",
                 `git -C #{@worktree} log -1 --pretty=%s`.strip
  end

  def test_commit_residue_accepts_error_dirty_worktree_from_execute
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "dirty_worktree", marker_id: "execute-dirty-1", attempt_id: "attempt-1"
    )
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "residue.md"), "residue\n")

    payload = run_command("commit-residue")

    assert_equal "commit-residue", payload.fetch("action")
    assert_equal [ "wiki/residue.md" ], payload.fetch("committed_paths")
    assert payload.fetch("clean")
    marker = Hive::Markers.current(@task.state_file)
    assert_equal :error, marker.name
    assert_equal "dirty_worktree", marker.attrs.fetch("reason")
    assert_equal "execute-dirty-1", marker.attrs.fetch("marker_id")
  end

  def test_commit_residue_can_complete_validated_execute_recovery
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "dirty_worktree", marker_id: "execute-dirty-2", attempt_id: "attempt-2"
    )
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "residue.md"), "residue\n")
    recovered = nil
    recovery = lambda do |task, cfg, worktree_path|
      recovered = [ task, cfg, worktree_path ]
      Hive::Markers.set(task.state_file, :execute_complete)
      { commit: "execute_complete", status: :execute_complete }
    end

    payload = with_replaced_singleton_method(
      Hive::Stages::Execute, :recover_committed_residue!, recovery
    ) do
      run_command("commit-residue", complete_execute: true)
    end

    assert_equal [ @task, Hive::Config::DEFAULTS, @worktree ], recovered
    assert payload.fetch("execute_completed")
    assert payload.fetch("clean")
    assert_equal :execute_complete, Hive::Markers.current(@task.state_file).name
  end

  def test_complete_execute_requires_the_dirty_worktree_error_marker
    @task.stage_index = 4
    @task.stage_name = "execute"
    Hive::Markers.set(@task.state_file, :error, reason: "ensure_clean_on_exit_failed")
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "residue.md"), "residue\n")

    out, error = run_command_error("commit-residue", complete_execute: true)

    payload = JSON.parse(out)
    assert_instance_of Hive::WorktreeError, error
    assert_equal "worktree_error", payload.fetch("error_kind")
    assert_match(/requires ERROR reason=dirty_worktree/, payload.fetch("message"))
  end

  def test_complete_execute_recovery_preserves_out_of_scope_implementation_paths
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "dirty_worktree", marker_id: "execute-dirty-scope", attempt_id: "attempt-scope"
    )
    FileUtils.mkdir_p(File.join(@worktree, "web", "config"))
    File.write(File.join(@worktree, "web", "config", "routes.rb"), "# planned route\n")
    recovery = lambda do |task, _cfg, _worktree_path|
      Hive::Markers.set(task.state_file, :execute_complete)
    end

    payload = with_replaced_singleton_method(
      Hive::Stages::Execute, :recover_committed_residue!, recovery
    ) do
      run_command("commit-residue", complete_execute: true)
    end

    assert_equal [ "web/config/routes.rb" ], payload.fetch("committed_paths")
    assert payload.fetch("execute_completed")
    body = `git -C #{@worktree} log -1 --pretty=%B`
    assert_includes body, "Hive-Auto-Commit-Reason: execute_residue_recovery"
  end

  def test_complete_execute_recovery_keeps_secret_content_gate
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "dirty_worktree", marker_id: "execute-dirty-secret", attempt_id: "attempt-secret"
    )
    FileUtils.mkdir_p(File.join(@worktree, "web", "config"))
    secret = "ghp_" + "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"
    File.write(File.join(@worktree, "web", "config", "routes.rb"), "#{secret}\n")
    recovered = false
    recovery = ->(*) { recovered = true }

    out, error = with_replaced_singleton_method(
      Hive::Stages::Execute, :recover_committed_residue!, recovery
    ) do
      run_command_error("commit-residue", complete_execute: true)
    end

    payload = JSON.parse(out)
    assert_instance_of Hive::WorktreeError, error
    assert_equal "worktree_error", payload.fetch("error_kind")
    refute_includes payload.fetch("message"), secret
    refute recovered
    assert_equal "seed", `git -C #{@worktree} log -1 --pretty=%s`.strip
  end

  def test_commit_residue_rejects_secret_content_without_committing_or_leaking_it
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    secret = "ghp_" + "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"
    File.write(File.join(@worktree, "wiki", "residue.md"), "#{secret}\n")

    out, error = run_command_error("commit-residue")
    payload = JSON.parse(out)

    assert_instance_of Hive::WorktreeError, error
    assert_equal "worktree_error", payload.fetch("error_kind")
    refute_includes payload.fetch("message"), secret
    assert_equal "seed", `git -C #{@worktree} log -1 --pretty=%s`.strip
    assert File.exist?(File.join(@worktree, "wiki", "residue.md"))
  end

  def test_existing_secret_shaped_filename_is_redacted_from_status_and_commit_output
    secret = "AKIAABCDEFGHIJKLMNOP"
    path = "wiki/#{secret}.md"
    FileUtils.mkdir_p(File.dirname(File.join(@worktree, path)))
    File.write(File.join(@worktree, path), "baseline\n")
    run!("git", "-C", @worktree, "add", "--", path)
    run!("git", "-C", @worktree, "commit", "-m", "add legacy fixture", "--quiet")
    File.write(File.join(@worktree, path), "changed\n")

    status_payload = run_command("status")
    status_json = JSON.generate(status_payload)
    refute_includes status_json, secret
    assert_equal [ "wiki/[REDACTED:aws_access_key].md" ], status_payload.fetch("residue_paths")
    assert_equal "wiki/[REDACTED:aws_access_key].md",
                 status_payload.fetch("porcelain").fetch(0).fetch("path")

    commit_payload = run_command("commit-residue")
    commit_json = JSON.generate(commit_payload)
    refute_includes commit_json, secret
    assert_equal [ "wiki/[REDACTED:aws_access_key].md" ], commit_payload.fetch("committed_paths")
  end

  def test_discard_residue_removes_only_marker_recorded_paths
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    FileUtils.mkdir_p(File.join(@worktree, "lib"))
    File.write(File.join(@worktree, "wiki", "residue.md"), "discard\n")
    File.write(File.join(@worktree, "lib", "keep.rb"), "keep\n")

    payload = run_command("discard-residue")

    assert_equal [ "wiki/residue.md" ], payload.fetch("discarded_paths")
    refute File.exist?(File.join(@worktree, "wiki", "residue.md"))
    assert File.exist?(File.join(@worktree, "lib", "keep.rb"))
    assert_equal [ "lib/keep.rb" ], payload.fetch("residue_paths")
  end

  def test_discard_residue_treats_pathspec_magic_as_a_literal_filename
    File.write(File.join(@worktree, "*"), "discard\n")
    File.write(File.join(@worktree, "operator-note"), "keep\n")
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "ensure_clean_on_exit_failed", residue_paths: "*"
    )

    payload = run_command("discard-residue")

    assert_equal [ "*" ], payload.fetch("discarded_paths")
    refute File.exist?(File.join(@worktree, "*"))
    assert File.exist?(File.join(@worktree, "operator-note"))
  end

  def test_discard_residue_preserves_comma_in_explicit_path
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "a,b.md"), "discard\n")

    payload = run_command("discard-residue", paths: [ "wiki/a,b.md" ])

    assert_equal [ "wiki/a,b.md" ], payload.fetch("discarded_paths")
    refute File.exist?(File.join(@worktree, "wiki", "a,b.md"))
  end

  def test_discard_residue_reads_large_lossless_marker_sidecar
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    paths = [ "wiki/a,b.md" ] + 24.times.map do |index|
      "wiki/#{format('%02d', index)}-#{'generated-baseline-' * 9}.md"
    end
    paths.each { |path| File.write(File.join(@worktree, path), "discard\n") }
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(
      { status: :safety_violation, paths: paths, message: "generated baselines" },
      task_folder: @task.folder
    )
    Hive::Markers.set(
      @task.state_file, :error,
      **attrs
    )
    marker = Hive::Markers.current(@task.state_file)
    assert_equal Hive::Stages::CleanExit::RESIDUE_PATHS_FILE,
                 marker.attrs.fetch("residue_paths_file")
    refute marker.attrs.key?("residue_paths_b64")

    run_command("discard-residue")

    paths.each { |path| refute File.exist?(File.join(@worktree, path)), path }
  end

  def test_discard_residue_decodes_legacy_base64_marker_paths
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "a,b.md"), "discard\n")
    encoded = Base64.strict_encode64(JSON.generate([ "wiki/a,b.md" ]))
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "ensure_clean_on_exit_failed", residue_paths: "wiki/a,b.md",
      residue_paths_b64: encoded
    )

    payload = run_command("discard-residue")

    assert_equal [ "wiki/a,b.md" ], payload.fetch("discarded_paths")
    refute File.exist?(File.join(@worktree, "wiki", "a,b.md"))
  end

  def test_discard_residue_reads_canonical_inline_marker_paths
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    paths = [ "wiki/a,b.md", "wiki/small.md" ]
    paths.each { |path| File.write(File.join(@worktree, path), "discard\n") }
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(
      { status: :safety_violation, paths: paths, message: "generated baselines" },
      task_folder: @task.folder
    )
    assert attrs.key?(:residue_paths_b64)
    assert_equal paths.length, attrs.fetch(:residue_paths_count)
    assert_match(/\A[0-9a-f]{64}\z/, attrs.fetch(:residue_paths_sha256))
    Hive::Markers.set(@task.state_file, :error, **attrs)

    run_command("discard-residue")

    paths.each { |path| refute File.exist?(File.join(@worktree, path)), path }
  end

  def test_discard_residue_recovers_large_list_from_matching_current_identity
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    paths = 25.times.map do |index|
      "wiki/#{format('%02d', index)}-#{'generated-baseline-' * 9}.md"
    end
    paths.each { |path| File.write(File.join(@worktree, path), "discard\n") }
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(
      { status: :safety_violation, paths: paths, message: "generated baselines" }
    )
    refute attrs.key?(:residue_paths_b64)
    refute attrs.key?(:residue_paths_file)
    Hive::Markers.set(@task.state_file, :error, **attrs)

    run_command("discard-residue")

    paths.each { |path| refute File.exist?(File.join(@worktree, path)), path }
  end

  def test_discard_residue_falls_back_when_sidecar_identity_is_corrupt
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    paths = 25.times.map do |index|
      "wiki/#{format('%02d', index)}-#{'generated-baseline-' * 9}.md"
    end
    paths.each { |path| File.write(File.join(@worktree, path), "discard\n") }
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(
      { status: :safety_violation, paths: paths, message: "generated baselines" },
      task_folder: @task.folder
    )
    File.write(
      File.join(@task.folder, Hive::Stages::CleanExit::RESIDUE_PATHS_FILE),
      JSON.generate([ "wiki/different.md" ])
    )
    Hive::Markers.set(@task.state_file, :error, **attrs)

    run_command("discard-residue")

    paths.each { |path| refute File.exist?(File.join(@worktree, path)), path }
  end

  def test_discard_residue_rejects_changed_current_identity_without_exact_payload
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "actual.md"), "keep\n")
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "ensure_clean_on_exit_failed",
      residue_paths_count: 1,
      residue_paths_sha256: Digest::SHA256.hexdigest(JSON.generate([ "wiki/other.md" ]))
    )

    out, error = run_command_error("discard-residue")

    assert_instance_of Hive::WorktreeError, error
    assert_equal "worktree_error", JSON.parse(out).fetch("error_kind")
    assert_match(/identity does not match current residue/, error.message)
    assert File.exist?(File.join(@worktree, "wiki", "actual.md"))
  end

  def test_discard_residue_rejects_untrusted_sidecar_reference
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "actual.md"), "keep\n")
    paths = [ "wiki/actual.md" ]
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "ensure_clean_on_exit_failed",
      residue_paths_file: "../outside.json",
      residue_paths_count: paths.length,
      residue_paths_sha256: Digest::SHA256.hexdigest(JSON.generate(paths))
    )

    out, error = run_command_error("discard-residue")

    assert_instance_of Hive::WorktreeError, error
    assert_equal "worktree_error", JSON.parse(out).fetch("error_kind")
    assert_match(/invalid path reference/, error.message)
    assert File.exist?(File.join(@worktree, "wiki", "actual.md"))
  end

  def test_discard_residue_round_trips_clean_exit_sign_policy_failure
    File.write(File.join(@worktree, "seed.txt"), "changed\n")
    run!("git", "-C", @worktree, "config", "commit.gpgsign", "true")
    cfg = JSON.parse(JSON.generate(Hive::Config::DEFAULTS))
    cfg["review"]["fix"]["auto_commit"]["sign_policy"] = "fail"
    result = Hive::Stages::CleanExit.run!(
      worktree_path: @worktree, stage: "6-review", task: @task, cfg: cfg,
      reason: :pre_fix_dirty_worktree
    )
    assert_equal :git_failed, result.fetch(:status)
    assert_equal [ "seed.txt" ], result.fetch(:recovery_paths)
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(
      result, origin: :review_pre_fix, task_folder: @task.folder
    )
    Hive::Markers.set(@task.state_file, :error, **attrs)

    run_command("discard-residue")

    assert_equal "seed\n", File.read(File.join(@worktree, "seed.txt"))
  end

  def test_pre_safety_failure_redacts_full_path_before_bounding_diagnostic
    prefix = "p" * 105
    secret_name = "aws_secret_access_key=#{'A' * 40}.dat"
    FileUtils.mkdir_p(File.join(@worktree, prefix))
    path = File.join(prefix, secret_name)
    File.write(File.join(@worktree, path), "discard\n")
    run!("git", "-C", @worktree, "config", "commit.gpgsign", "true")
    cfg = JSON.parse(JSON.generate(Hive::Config::DEFAULTS))
    cfg["review"]["fix"]["auto_commit"]["sign_policy"] = "fail"
    result = Hive::Stages::CleanExit.run!(
      worktree_path: @worktree, stage: "6-review", task: @task, cfg: cfg,
      reason: :pre_fix_dirty_worktree
    )
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(
      result, origin: :review_pre_fix, task_folder: @task.folder
    )
    assert_includes attrs.fetch(:residue_paths), "[REDACTED:"
    refute_includes attrs.fetch(:residue_paths), "aws_secret_access_key=#{'A' * 38}"
    refute attrs.key?(:residue_paths_b64)
    Hive::Markers.set(@task.state_file, :error, **attrs)

    run_command("discard-residue")

    refute File.exist?(File.join(@worktree, path))
  end

  def test_discard_residue_uses_private_exact_identity_for_redacted_filename
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    FileUtils.mkdir_p(File.join(@worktree, "lib"))
    secret = "ghp_" + "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6"
    secret_path = "wiki/#{secret}.md"
    meaningful_path = "lib/repair.rb"
    File.write(File.join(@worktree, secret_path), "generated baseline\n")
    File.write(File.join(@worktree, meaningful_path), "meaningful change\n")
    result = Hive::Stages::CleanExit.run!(
      worktree_path: @worktree, stage: "6-review", task: @task,
      cfg: Hive::Config::DEFAULTS, reason: :pre_fix_dirty_worktree
    )
    assert_equal :safety_violation, result.fetch(:status)
    assert_equal [ secret_path ], result.fetch(:recovery_paths)
    refute_includes result.fetch(:paths).join(","), secret
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(
      result, origin: :review_pre_fix, task_folder: @task.folder
    )
    refute attrs.key?(:residue_paths_b64)
    refute_includes attrs.fetch(:residue_paths), secret
    assert_equal Hive::Stages::CleanExit::RESIDUE_PATHS_FILE,
                 attrs.fetch(:residue_paths_file)
    Hive::Markers.set(@task.state_file, :error, **attrs)

    run_command("discard-residue")

    refute File.exist?(File.join(@worktree, secret_path))
    assert File.exist?(File.join(@worktree, meaningful_path))
  end

  def test_discard_residue_round_trips_literal_backslash_path_on_posix
    skip "backslash is a path separator on this platform" if File::ALT_SEPARATOR

    path = "odd\\name.dat"
    File.write(File.join(@worktree, path), "discard\n")
    result = Hive::Stages::CleanExit.run!(
      worktree_path: @worktree, stage: "6-review", task: @task,
      cfg: Hive::Config::DEFAULTS
    )
    assert_equal :scope_violation, result.fetch(:status)
    assert_equal [ path ], result.fetch(:recovery_paths)
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(
      result, task_folder: @task.folder
    )
    Hive::Markers.set(@task.state_file, :error, **attrs)

    run_command("discard-residue")

    refute File.exist?(File.join(@worktree, path))
  end

  def test_discard_residue_round_trips_whitespace_filename_bytes
    paths = [ "odd\nname.dat", "odd\tname.dat", " leading.dat", "trailing.dat " ]
    paths.each { |path| File.write(File.join(@worktree, path), "discard\n") }
    result = Hive::Stages::CleanExit.run!(
      worktree_path: @worktree, stage: "6-review", task: @task,
      cfg: Hive::Config::DEFAULTS
    )
    assert_equal :scope_violation, result.fetch(:status)
    assert_equal paths.sort, result.fetch(:recovery_paths).sort
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(
      result, task_folder: @task.folder
    )
    Hive::Markers.set(@task.state_file, :error, **attrs)

    run_command("discard-residue")

    paths.each { |path| refute File.exist?(File.join(@worktree, path)), path.inspect }
  end

  def test_discard_residue_restores_a_tracked_path_from_head
    File.write(File.join(@worktree, "seed.txt"), "changed\n")

    payload = run_command("discard-residue", paths: [ "seed.txt" ])

    assert_equal [ "seed.txt" ], payload.fetch("discarded_paths")
    assert_equal "seed\n", File.read(File.join(@worktree, "seed.txt"))
    assert payload.fetch("clean")
  end

  def test_discard_residue_rejects_paths_that_are_not_currently_dirty
    out, error = run_command_error("discard-residue", paths: [ "not-dirty.txt" ])

    assert_instance_of Hive::UsageError, error
    assert_equal "invalid_arguments", JSON.parse(out).fetch("error_kind")
    assert_match(/not currently reported as residue/, error.message)
  end

  def test_discard_residue_rejects_non_normalized_paths
    out, error = run_command_error("discard-residue", paths: [ "../outside" ])

    assert_instance_of Hive::UsageError, error
    assert_equal "invalid_arguments", JSON.parse(out).fetch("error_kind")
    assert_match(/normalized repository-relative paths/, error.message)
  end

  def test_discard_residue_rejects_invalid_encoded_marker_paths
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "ensure_clean_on_exit_failed",
      residue_paths_b64: "not-base64"
    )

    out, error = run_command_error("discard-residue")

    assert_instance_of Hive::WorktreeError, error
    assert_equal "worktree_error", JSON.parse(out).fetch("error_kind")
    assert_match(/invalid encoded paths/, error.message)
  end

  def test_discard_residue_rejects_legacy_base64_scalar
    Hive::Markers.set(
      @task.state_file, :error,
      reason: "ensure_clean_on_exit_failed",
      residue_paths_b64: Base64.strict_encode64(JSON.generate("wiki/residue.md"))
    )

    out, error = run_command_error("discard-residue")

    assert_instance_of Hive::WorktreeError, error
    assert_equal "worktree_error", JSON.parse(out).fetch("error_kind")
    assert_match(/invalid encoded paths/, error.message)
  end

  def test_mutation_requires_durable_residue_marker
    Hive::Markers.set(@task.state_file, :review_complete)
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "residue.md"), "residue\n")

    out, error = run_command_error("commit-residue")

    assert_instance_of Hive::WorktreeError, error
    assert_equal "worktree_error", JSON.parse(out).fetch("error_kind")
    assert_equal "seed", `git -C #{@worktree} log -1 --pretty=%s`.strip
  end

  def test_repair_requires_an_explicit_strategy
    out, error = run_command_error("repair")

    assert_instance_of Hive::UsageError, error
    assert_equal "invalid_arguments", JSON.parse(out).fetch("error_kind")
  end

  def test_argument_validation_rejects_cross_action_options
    cases = [
      [ "future", {}, /unknown worktree subcommand/ ],
      [ "status", { paths: [ "wiki/a.md" ] }, /status does not accept/ ],
      [ "commit-residue", { strategy: "commit" }, /strategy applies only/ ],
      [ "commit-residue", { paths: [ "wiki/a.md" ] }, /paths applies only/ ],
      [ "discard-residue", { complete_execute: true }, /complete-execute applies only/ ],
      [ "discard-residue", { message: "commit this" }, /message applies only/ ]
    ]

    cases.each do |subcommand, options, expected_message|
      out, error = run_command_error(subcommand, **options)

      assert_instance_of Hive::UsageError, error
      assert_equal "invalid_arguments", JSON.parse(out).fetch("error_kind")
      assert_match expected_message, error.message
    end
  end

  def test_commit_message_rejects_control_characters
    out, error = run_command_error("commit-residue", message: "fix residue\rfor me")

    assert_instance_of Hive::UsageError, error
    assert_equal "invalid_arguments", JSON.parse(out).fetch("error_kind")
  end

  def test_status_rejects_malformed_porcelain_records
    captured_argv = nil
    capture = lambda do |argv, **_kwargs|
      captured_argv = argv
      { success: true, stdout: "M malformed\0" }
    end

    with_replaced_singleton_method(Hive::Stages::AutoCommit, :capture_git_with_timeout, capture) do
      error = assert_raises(Hive::WorktreeError) do
        command("status").send(:worktree_status, @worktree)
      end

      assert_match(/malformed porcelain data/, error.message)
    end
    assert_includes captured_argv, "status"
    assert_operator captured_argv.index("--no-optional-locks"), :<, captured_argv.index("status")
    assert_includes captured_argv, "--ignore-submodules=none"
  end

  def test_status_returns_pathless_json_worktree_error_on_invalid_utf8_filename
    bad_path = File.join(@worktree.b, "bad-\xFF-name.txt".b)
    begin
      File.binwrite(bad_path, "keep these bytes\n")
    rescue Errno::EINVAL, Errno::EILSEQ => e
      skip "filesystem rejects raw non-UTF-8 filenames: #{e.class}"
    end
    head_before = run!("git", "-C", @worktree, "rev-parse", "HEAD").strip

    out, error = run_command_error("status")
    payload = JSON.parse(out)

    assert_instance_of Hive::WorktreeError, error
    assert_equal false, payload.fetch("ok")
    assert_equal "worktree_error", payload.fetch("error_kind")
    assert_includes payload.fetch("message"), "non-UTF-8"
    refute_includes out.b, "\xFF".b
    refute_includes payload.fetch("message"), "bad-"
    assert_equal head_before, run!("git", "-C", @worktree, "rev-parse", "HEAD").strip
    assert_equal "keep these bytes\n", File.binread(bad_path)
  end

  def test_status_surfaces_ignore_configured_dirty_submodule
    sub_path = add_local_submodule(@worktree, ignore_all: true)
    File.write(File.join(@worktree, sub_path, "nested.txt"), "dirty nested\n")
    assert_empty run!("git", "-C", @worktree, "status", "--porcelain")

    payload = run_command("status")

    assert_equal false, payload.fetch("clean")
    assert_equal [ sub_path ], payload.fetch("residue_paths")
    assert_equal [ { "status" => " M", "path" => sub_path } ], payload.fetch("porcelain")
    assert_equal "hive status --operational --json", payload.dig("next_action", "command")
    assert_includes payload.dig("next_action", "instructions"), "workflow.retry"
  end

  def test_commit_residue_error_bounds_redacts_and_strips_controls_with_failed_reset
    FileUtils.mkdir_p(File.join(@worktree, "lib"))
    File.write(File.join(@worktree, "lib", "ok.rb"), "module Ok; end\n")
    secret_path = "ghp_#{'aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hI6'}"
    secret_reset = "ghp_#{'zY9wV6tS3qP0nM7kJ4hG1eD8bA5yX2vU9sR6'}"
    tricky_path = "sub/\e[31m#{secret_path}\n\u009b31m.dat"
    unsafe_reset_message = "git reset HEAD -- failed: \e[2J\e]0;pwn\a\r\n#{secret_reset} #{'x' * 500}\u009b0m"

    status_calls = 0
    original_capture = Hive::Stages::AutoCommit.method(:capture_git_with_timeout)
    out, error = with_replaced_singleton_method(
      Hive::Stages::AutoCommit, :capture_git_with_timeout,
      lambda { |argv, **kwargs|
        if argv.include?("status")
          status_calls += 1
          if status_calls == 2
            next {
              success: true, timed_out: false,
              stdout: "A  lib/ok.rb\0 M #{tricky_path}\0", stderr: ""
            }
          end
        elsif argv.include?("reset")
          next {
            success: false, timed_out: false,
            message: unsafe_reset_message, stdout: "", stderr: ""
          }
        end
        original_capture.call(argv, **kwargs)
      }
    ) do
      run_command_error("commit-residue")
    end

    payload = JSON.parse(out)
    assert_instance_of Hive::WorktreeError, error
    assert_equal "worktree_error", payload.fetch("error_kind")
    [ error.message, payload.fetch("message") ].each do |text|
      assert text.valid_encoding?
      assert_operator text.bytesize, :<=, Hive::Stages::CleanExit::MAX_ERROR_MESSAGE_BYTES
      refute_includes text, secret_path
      refute_includes text, secret_reset
      refute_match(/[\u0000-\u001f\u007f-\u009f]/, text)
      assert_includes text, "[REDACTED:github_token]"
    end
  end

  def test_discard_refuses_dirty_submodule_before_any_mutation_across_entry_points_and_recursion_modes
    [ false, true ].each do |recurse_enabled|
      [ :tracked_edit, :untracked_only ].each do |dirt_kind|
        [
          [ "discard-residue", {} ],
          [ "repair", { strategy: "discard" } ],
          [ "discard-residue", { paths: [ "seed.txt", "vendor/sub" ] } ],
          [ "repair", { strategy: "discard", paths: [ "seed.txt", "vendor/sub" ] } ]
        ].each do |subcommand, extra_opts|
          with_tmp_dir do |dir|
            wt = File.join(dir, "wt")
            FileUtils.mkdir_p(wt)
            run!("git", "-C", wt, "init", "-b", "main", "--quiet")
            run!("git", "-C", wt, "config", "user.email", "t@example.com")
            run!("git", "-C", wt, "config", "user.name", "T")
            run!("git", "-C", wt, "config", "commit.gpgsign", "false")
            File.write(File.join(wt, "seed.txt"), "seed\n")
            run!("git", "-C", wt, "add", ".")
            run!("git", "-C", wt, "commit", "-m", "seed", "--quiet")
            sub_path = add_local_submodule(wt, sub_rel: "vendor/sub")
            run!("git", "-C", wt, "config", "submodule.recurse", "true") if recurse_enabled

            # Ordinary edit placed FIRST in explicit selections plus nested dirt in submodule.
            File.write(File.join(wt, "seed.txt"), "edited ordinary\n")
            nested_file = if dirt_kind == :tracked_edit
              File.join(wt, sub_path, "nested.txt").tap { |p| File.write(p, "modified nested\n") }
            else
              File.join(wt, sub_path, "untracked.txt").tap { |p| File.write(p, "untracked nested\n") }
            end
            expected_nested = File.read(nested_file)

            result = Hive::Stages::CleanExit.run!(
              worktree_path: wt, stage: "6-review", task: @task, cfg: Hive::Config::DEFAULTS
            )
            assert_equal :git_failed, result[:status]
            assert_equal [ sub_path ], result[:recovery_paths]
            attrs = Hive::Stages::CleanExit.failure_marker_attrs(result, task_folder: @task.folder)
            Hive::Markers.set(@task.state_file, :error, **attrs)

            head_before = run!("git", "-C", wt, "rev-parse", "HEAD").strip
            index_before = File.binread(File.join(wt, ".git", "index"))
            marker_before = Hive::Markers.current(@task.state_file).raw

            saved_wt = @worktree
            begin
              @worktree = wt
              out, error = run_command_error(subcommand, **extra_opts)
              payload = JSON.parse(out)

              label = "recurse=#{recurse_enabled} kind=#{dirt_kind} cmd=#{subcommand} opts=#{extra_opts.inspect}"
              assert_instance_of Hive::WorktreeError, error, label
              assert_equal "worktree_error", payload.fetch("error_kind"), label
              refute payload.key?("discarded_paths"), label
              assert_match(/inside the submodule/i, payload.fetch("message"), label)
              assert_equal "edited ordinary\n", File.read(File.join(wt, "seed.txt")),
                           "ordinary edit must remain untouched when mixed discard is refused (#{label})"
              assert_equal expected_nested, File.read(nested_file), label
              assert_equal head_before, run!("git", "-C", wt, "rev-parse", "HEAD").strip, label
              assert_equal index_before, File.binread(File.join(wt, ".git", "index")), label
              assert_equal marker_before, Hive::Markers.current(@task.state_file).raw, label

              status_after = run_command("status")
              assert_equal false, status_after.fetch("clean"), label
            ensure
              @worktree = saved_wt
            end
          end
        end
      end
    end
  end

  def test_ordinary_tracked_restore_passes_no_recurse_submodules_and_clean_pointer_restores_safely
    sub_path = add_local_submodule(@worktree, sub_rel: "vendor/sub")
    sub_dir = File.join(@worktree, sub_path)
    run!("git", "-C", sub_dir, "config", "user.email", "t@example.com")
    run!("git", "-C", sub_dir, "config", "user.name", "T")
    run!("git", "-C", sub_dir, "config", "commit.gpgsign", "false")
    File.write(File.join(sub_dir, "nested.txt"), "v2\n")
    run!("git", "-C", sub_dir, "add", "nested.txt")
    run!("git", "-C", sub_dir, "commit", "-m", "v2", "--quiet")
    run!("git", "-C", @worktree, "add", sub_path)
    File.write(File.join(@worktree, "seed.txt"), "edited\n")

    restore_argvs = []
    original_capture = Hive::Stages::AutoCommit.method(:capture_git_with_timeout)
    payload = with_replaced_singleton_method(
      Hive::Stages::AutoCommit, :capture_git_with_timeout,
      lambda { |argv, **kwargs|
        restore_argvs << argv if argv.include?("restore")
        original_capture.call(argv, **kwargs)
      }
    ) do
      run_command("discard-residue", paths: [ "seed.txt", sub_path ])
    end

    assert_equal [ "seed.txt", sub_path ], payload.fetch("discarded_paths")
    assert_equal 1, restore_argvs.length
    assert_includes restore_argvs.first, "--no-recurse-submodules"
    assert_equal "seed\n", File.read(File.join(@worktree, "seed.txt"))
    assert_equal "v2\n", File.read(File.join(sub_dir, "nested.txt")),
                 "non-recursive pointer restore must keep the clean nested checkout intact"
  end

  def test_status_and_discard_preflight_reject_malformed_porcelain_data
    cmd = command("status")
    [ " M missing-nul", "\0", " M \0", "\xFFM a\0".b, " M bad\xFF.txt\0".b ].each do |bad|
      with_replaced_singleton_method(
        Hive::Stages::AutoCommit, :capture_git_with_timeout,
        ->(_argv, **_kw) { { success: true, stdout: bad } }
      ) do
        assert_raises(Hive::WorktreeError, bad.inspect) { cmd.send(:worktree_status, @worktree) }
      end
    end

    [
      "1 .M N... 100644 100644 100644 a b no-nul",
      "1x .M N... 100644 100644 100644 a b path\0",
      "1 .M N... short\0",
      "1 .M XXXX 100644 100644 100644 a b path\0",
      "1 .M N... 100644 100644 100644 a b \0",
      "?x\0",
      "? bad\xFF\0".b,
      "! ignored\0"
    ].each do |bad_v2|
      assert_raises(Hive::WorktreeError, bad_v2.inspect) do
        cmd.send(:parse_dirty_submodules_v2_z, bad_v2, { "path" => true })
      end
    end
    assert_equal [], cmd.send(:parse_dirty_submodules_v2_z, "", {})
    assert_equal [ " spaced sub" ], cmd.send(
      :parse_dirty_submodules_v2_z,
      "1 .M S.M. 160000 160000 160000 a b  spaced sub\0",
      { " spaced sub" => true }
    )
    assert_equal [ "vendor/sub" ], cmd.send(
      :parse_dirty_submodules_v2_z,
      "u UU S..U 160000 160000 160000 160000 a b c vendor/sub\0",
      { "vendor/sub" => true }
    )
  end

  def test_cleaned_submodule_recovers_through_normal_status_and_commit_without_migration
    sub_path = add_local_submodule(@worktree, sub_rel: "vendor/sub", ignore_all: true)
    FileUtils.mkdir_p(File.join(@worktree, "wiki"))
    File.write(File.join(@worktree, "wiki", "residue.md"), "keep me\n")
    File.write(File.join(@worktree, sub_path, "nested.txt"), "dirty nested\n")

    failed = Hive::Stages::CleanExit.run!(
      worktree_path: @worktree, stage: "6-review", task: @task, cfg: Hive::Config::DEFAULTS
    )
    assert_equal :git_failed, failed[:status]
    assert_equal [ sub_path ], failed[:recovery_paths]
    attrs = Hive::Stages::CleanExit.failure_marker_attrs(failed, task_folder: @task.folder)
    Hive::Markers.set(@task.state_file, :error, **attrs)

    # Operator manually cleans inside the submodule, preserving wiki/residue.md.
    File.write(File.join(@worktree, sub_path, "nested.txt"), "nested\n")
    status = run_command("status")
    assert_equal [ "wiki/residue.md" ], status.fetch("residue_paths")

    committed = run_command("commit-residue")
    assert committed.fetch("clean")
    assert_equal [ "wiki/residue.md" ], committed.fetch("committed_paths")
  end

  def test_discard_succeeds_with_status_show_stash_enabled_and_stash_present
    File.write(File.join(@worktree, "seed.txt"), "stashed change\n")
    run!("git", "-C", @worktree, "stash", "push", "--quiet", "-m", "saved")
    run!("git", "-C", @worktree, "config", "status.showStash", "true")

    File.write(File.join(@worktree, "seed.txt"), "edited\n")
    payload = run_command("discard-residue", paths: [ "seed.txt" ])

    assert_equal [ "seed.txt" ], payload.fetch("discarded_paths")
    assert payload.fetch("clean")
    assert_equal "seed\n", File.read(File.join(@worktree, "seed.txt"))
  end

  private

  def add_local_submodule(worktree, sub_rel: "vendor/sub", ignore_all: false)
    sub_origin = Dir.mktmpdir("worktree-sub-origin-", @root)
    run!("git", "-C", sub_origin, "init", "-b", "main", "--quiet")
    run!("git", "-C", sub_origin, "config", "user.email", "t@example.com")
    run!("git", "-C", sub_origin, "config", "user.name", "T")
    run!("git", "-C", sub_origin, "config", "commit.gpgsign", "false")
    File.write(File.join(sub_origin, "nested.txt"), "nested\n")
    run!("git", "-C", sub_origin, "add", ".")
    run!("git", "-C", sub_origin, "commit", "-m", "init sub", "--quiet")
    run!(
      "git", "-C", worktree, "-c", "protocol.file.allow=always",
      "submodule", "add", "--quiet", sub_origin, sub_rel
    )
    run!("git", "-C", worktree, "commit", "-m", "add submodule", "--quiet")
    if ignore_all
      run!("git", "-C", worktree, "config", "-f", ".gitmodules", "submodule.#{sub_rel}.ignore", "all")
      run!("git", "-C", worktree, "add", ".gitmodules")
      run!("git", "-C", worktree, "commit", "-m", "ignore submodule", "--quiet")
    end
    sub_rel
  end

  def command(subcommand, **options)
    Hive::Commands::Worktree.new(
      subcommand,
      @task.slug,
      json: true,
      pointer_resolver: ->(_task, _cfg) { @worktree },
      **options
    )
  end

  def run_command(subcommand, **options)
    out, = capture_io do
      with_resolved_task { command(subcommand, **options).call }
    end
    JSON.parse(out)
  end

  def run_command_error(subcommand, **options)
    error = nil
    out, = capture_io do
      with_resolved_task do
        error = assert_raises(Hive::Error) { command(subcommand, **options).call }
      end
    end
    [ out, error ]
  end

  def with_resolved_task
    original_resolve = Hive::TaskResolver.instance_method(:resolve)
    original_load = Hive::Config.method(:load)
    task = @task
    Hive::TaskResolver.define_method(:resolve) { task }
    Hive::Config.define_singleton_method(:load) { |_root| Hive::Config::DEFAULTS }
    yield
  ensure
    Hive::TaskResolver.define_method(:resolve, original_resolve)
    Hive::Config.define_singleton_method(:load, original_load)
  end
end
