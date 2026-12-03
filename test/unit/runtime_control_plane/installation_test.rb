require "test_helper"
require "hive/runtime_control_plane/installation"
require "open3"

class RuntimeControlPlaneInstallationTest < Minitest::Test
  include HiveTestHelper

  def test_setup_creates_current_database_and_is_idempotent_without_manifests
    with_tmp_dir do |root|
      state = File.join(root, "state")
      first = Hive::RuntimeControlPlane::Installation.setup(state_home: state)
      path = Hive::Paths.runtime_control_plane_path(state)
      database = Hive::RuntimeControlPlane::Database.new(path: path)
      database.transaction { |db| db[:installations].update(next_task_id: 42) }
      database.disconnect
      inode = File.stat(path).ino
      assert_equal first, Hive::RuntimeControlPlane::Installation.setup(state_home: state)
      assert_equal inode, File.stat(path).ino
      assert_equal 42, database.installation_identity.fetch(:next_task_id)
      assert_equal "active", first.fetch("phase")
      refute_path_exists File.join(state, ".runtime-cutover")
    ensure
      database&.disconnect
    end
  end

  def test_setup_preserves_existing_cow_database
    with_tmp_dir do |state|
      first = Hive::RuntimeControlPlane::Installation.setup(state_home: state)
      path = Hive::Paths.runtime_control_plane_path(state)
      inode = File.stat(path).ino
      bytes = File.binread(path)
      warnings = []
      runner = lambda do |command, *args|
        case command
        when "stat" then "9123683e btrfs"
        when "lsattr" then "---------------------- #{args.last}"
        else flunk "unexpected #{command} on existing database"
        end
      end
      with_linux_storage(runner: runner) do
        again = Hive::RuntimeControlPlane::Installation.setup(state_home: state, on_warning: warnings.method(:<<))
        assert_equal first.fetch("installation_id"), again.fetch("installation_id")
      end
      assert_includes warnings.fetch(0), path
      assert_equal inode, File.stat(path).ino
      assert_equal bytes, File.binread(path)
    end
  end

  def test_preparation_precedes_activation_lock_and_staged_database_creation
    klass = Hive::RuntimeControlPlane::StorageAttributes
    [ false, true ].each do |populated|
      with_tmp_dir do |root|
        state = File.join(root, "custom state")
        Dir.mkdir(state, 0o700)
        File.write(File.join(state, ".shared"), "keep") if populated
        mutations = []
        runner = lambda do |command, *args|
          case command
          when "stat" then "9123683e btrfs"
          when "chattr"
            assert_empty Dir.children(state), "preparation must precede the activation lock"
            mutations << args.last
            ""
          when "lsattr"
            # Model btrfs inheritance from a flagged ancestor.
            flagged = mutations.any? { |p| args.last == p || args.last.start_with?(p + "/") }
            "----------------#{flagged ? 'C' : '-'}----- #{args.last}"
          end
        end
        warnings = []
        path = Hive::Paths.runtime_control_plane_path(state)
        rename = File.method(:rename)
        staged_flag = nil
        observe_publication = lambda do |source, target|
          if target == path
            raise "missing staging database" unless File.file?(source)
            result = klass.new(path: source, platform: "linux").inspect_storage
            staged_flag = result.fetch(:paths).find { |r| r[:role] == "database" }.fetch(:nocow)
          end
          rename.call(source, target)
        end
        with_linux_storage(runner: runner) do
          with_replaced_singleton_method(File, :rename, observe_publication) do
            Hive::RuntimeControlPlane::Installation.setup(state_home: state, on_warning: warnings.method(:<<))
          end
        end
        assert_equal !populated, staged_flag
        assert_equal(populated ? [] : [ state ], mutations)
        if populated
          assert_equal "keep", File.read(File.join(state, ".shared"))
          assert_match(/quiesce/i, warnings.fetch(0))
        else
          assert_empty warnings
        end
      end
    end
  end

  def test_preparation_failures_are_advisory_and_existing_custody_refusals_still_apply
    runner = lambda do |cmd, *args|
      case cmd
      when "stat" then "9123683e btrfs"
      when "lsattr" then "---------------------- #{args.last}"
      when "chattr" then raise Errno::EACCES
      end
    end
    with_linux_storage(runner: runner) do
      with_tmp_dir do |state|
        warnings = []
        result = Hive::RuntimeControlPlane::Installation.setup(state_home: state, on_warning: warnings.method(:<<))
        assert_equal "active", result.fetch("phase")
        assert_match(/chattr.*Permission denied/, warnings.fetch(0))
      end
    end
    calls = []
    with_linux_storage(runner: ->(cmd, *args) { calls << cmd; runner.call(cmd, *args) }) do
      with_tmp_dir do |state|
        File.chmod(0o770, state)
        assert_raises(Hive::ConfigError) { Hive::RuntimeControlPlane::Installation.setup(state_home: state, on_warning: nil) }
        File.chmod(0o700, state)
        wrong_uid = Process.uid + 1
        with_replaced_singleton_method(Process, :uid, -> { wrong_uid }) do
          assert_raises(Hive::ConfigError) { Hive::RuntimeControlPlane::Installation.setup(state_home: state, on_warning: nil) }
        end
        assert_empty Dir.children(state)
      end
      refute_includes calls, "chattr"
    end
  end

  def test_status_does_not_create_missing_storage
    with_tmp_dir do |root|
      state = File.join(root, "missing")
      [ false, true ].each do |non_creating|
        result = Hive::RuntimeControlPlane::Installation.status(state_home: state, non_creating: non_creating)
        assert_equal "absent", result.fetch("phase")
        assert_equal "hive setup", result.fetch("next_action")
        refute_path_exists state
      end
    end
  end

  def test_unsupported_existing_database_is_never_upgraded_or_replaced
    with_tmp_dir do |root|
      Hive::RuntimeControlPlane::Installation.setup(state_home: root)
      path = Hive::Paths.runtime_control_plane_path(root)
      database = Hive::RuntimeControlPlane::Database.new(path: path)
      database.transaction { |db| db[:schema_info].update(version: 0) }
      database.disconnect
      bytes = File.binread(path)
      error = assert_raises(Hive::RuntimeControlPlane::MigrationRequired) do
        Hive::RuntimeControlPlane::Installation.setup(state_home: root)
      end
      assert_equal :older_schema, error.code
      assert_raises(Hive::RuntimeControlPlane::MigrationRequired) { database.migrate! }
      assert_equal bytes, File.binread(path)
    ensure
      database&.disconnect
    end
  end

  def test_missing_installation_identity_is_rejected
    with_tmp_dir do |root|
      Hive::RuntimeControlPlane::Installation.setup(state_home: root)
      database = Hive::RuntimeControlPlane::Database.new(path: Hive::Paths.runtime_control_plane_path(root))
      database.transaction { |db| db[:installations].delete }
      database.disconnect
      error = assert_raises(Hive::RuntimeControlPlane::IntegrityError) do
        Hive::RuntimeControlPlane::Installation.setup(state_home: root)
      end
      assert_equal :installation_identity_missing, error.code
    ensure
      database&.disconnect
    end
  end

  def test_setup_recovers_from_process_death_at_database_publication
    %w[before after].each do |point|
      with_tmp_dir do |root|
        code = <<~'RUBY'
          require ENV.fetch("HIVE_TEST_STORAGE_BOOT")
          require "hive"
          require "hive/runtime_control_plane/installation"
          root, point = ARGV
          destination = Hive::Paths.runtime_control_plane_path(root)
          rename = File.method(:rename)
          File.define_singleton_method(:rename) do |source, target|
            publishing = target == destination
            Process.kill("KILL", Process.pid) if publishing && point == "before"
            result = rename.call(source, target)
            Process.kill("KILL", Process.pid) if publishing && point == "after"
            result
          end
          Hive::RuntimeControlPlane::Installation.setup(state_home: root)
        RUBY
        _output, errors, process = Open3.capture3(
          RbConfig.ruby, "-I", File.expand_path("../../../lib", __dir__), "-e", code, root, point
        )
        assert process.signaled?, errors
        assert_equal Signal.list.fetch("KILL"), process.termsig
        initial = Hive::RuntimeControlPlane::Installation.status(state_home: root)
        assert_equal point == "before" ? "absent" : "active", initial.fetch("phase")
        path = Hive::Paths.runtime_control_plane_path(root)
        inode = File.stat(path).ino if File.exist?(path)
        repaired = Hive::RuntimeControlPlane::Installation.setup(state_home: root)
        assert_equal "active", repaired.fetch("phase")
        assert_equal 1, File.stat(path).nlink
        assert_equal inode, File.stat(path).ino if inode
        assert_equal initial.fetch("installation_id"), repaired.fetch("installation_id") if inode
      end
    end
  end

  def test_simultaneous_setup_publishes_one_installation
    with_tmp_dir do |root|
      threads = 3.times.map do
        Thread.new { Hive::RuntimeControlPlane::Installation.setup(state_home: root) }
      end
      results = threads.map(&:value)
      assert_equal 1, results.map { |value| value.fetch("installation_id") }.uniq.size
      assert_equal "ok", results.first.dig("database", "status")
    end
  end

  def test_setup_rejects_a_database_that_appears_before_publication
    with_tmp_dir do |root|
      path = Hive::Paths.runtime_control_plane_path(root)
      original_exist = File.method(:exist?)

      with_replaced_singleton_method(File, :exist?, lambda { |candidate|
        if candidate == path
          true
        else
          original_exist.call(candidate)
        end
      }) do
        error = assert_raises(Hive::RuntimeControlPlane::IntegrityError) do
          Hive::RuntimeControlPlane::Installation.setup(state_home: root)
        end
        assert_equal :database_already_present, error.code
      end
    end
  end
  RECEIPT_PACKAGE = {
    version: "0.0.0-test", location: "https://example.invalid/compat.gem", sha256: "9" * 64
  }.freeze

  def test_receipt_installation_records_rollback_coordinates_and_keeps_the_original_record
    with_tmp_dir do |root|
      guard = Object.new
      guard.define_singleton_method(:verify!) { |**| true }
      first = Hive::RuntimeControlPlane::Installation.setup(
        state_home: root, install_command_receipts: true,
        rollback_package: RECEIPT_PACKAGE, writer_guard: guard
      )
      receipts = first.fetch("command_receipts")
      record_path = Hive::RuntimeControlPlane::Installation.command_receipt_installation_record_path(root)

      assert_equal "installed", receipts.fetch("status")
      assert_equal record_path, receipts.fetch("record_path")
      assert_equal RECEIPT_PACKAGE.transform_keys(&:to_s), receipts.fetch("rollback")
      record = JSON.parse(File.read(record_path))
      assert_equal "hive-command-receipts-installation.v1", record.fetch("schema")
      assert_equal RECEIPT_PACKAGE.transform_keys(&:to_s), record.fetch("rollback")
      assert_equal Hive::RuntimeControlPlane::CommandSchema::EXPECTED_SCHEMA_SHA256,
                   record.fetch("command_schema_sha256")
      assert_equal 0o600, File.stat(record_path).mode & 0o777

      other = RECEIPT_PACKAGE.merge(version: "0.0.1-test")
      again = Hive::RuntimeControlPlane::Installation.setup(
        state_home: root, install_command_receipts: true, rollback_package: other, writer_guard: guard
      ).fetch("command_receipts")
      assert_equal "already_installed", again.fetch("status")
      assert_equal record, again.fetch("record")

      File.write(record_path, "{")
      broken = Hive::RuntimeControlPlane::Installation.setup(
        state_home: root, install_command_receipts: true, rollback_package: other, writer_guard: guard
      ).fetch("command_receipts")
      assert_nil broken.fetch("record")
      assert_match(/JSON::ParserError/, broken.fetch("record_error"))

      refute Hive::RuntimeControlPlane::Installation.setup(state_home: root).key?("command_receipts")
    end
  end
end
