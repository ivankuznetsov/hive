require "test_helper"
require "hive/decision_client/receipt_store"
require "time"

class DecisionReceiptStoreTest < Minitest::Test
  include HiveTestHelper
  Store = Hive::DecisionClient::ReceiptStore
  DIGEST = "a" * 64

  def test_preflight_checks_and_cleans_both_probe_locations
    with_tmp_dir do |dir|
      root = File.join(dir, "receipts")
      store = Store.new(project_slug: nil, receipt_root: root, logger: ->(_) { })
      links = []
      link = File.method(:link)
      intercept = ->(src, dst) { links << [ src, dst ]; link.call(src, dst) }
      previous_umask = File.umask(0)
      begin
        with_replaced_singleton_method(File, :link, intercept) { store.preflight!(DIGEST) }
      ensure
        File.umask(previous_umask)
      end
      assert_equal [ ".probe", DIGEST ], Dir.children(root).sort
      [ root, File.join(root, ".probe"), File.join(root, DIGEST) ].each do |path|
        assert_equal 0o700, File.stat(path).mode & 0o777
      end
      assert_empty Dir.children(File.join(root, ".probe"))
      assert_empty Dir.children(File.join(root, DIGEST))
      assert_equal 1, links.size
      assert_match(/\.link-probe\./, File.basename(links.first.last))
      assert_equal File.join(root, DIGEST), File.dirname(links.first.last)
    end
  end
  def test_probe_file_is_synced_privately_outside_digest_and_removed_on_failure
    with_store do |store, root, _logs|
      open_file = File.method(:open)
      observed = []
      fault = lambda do |path, *args, **kwargs, &block|
        open_file.call(path, *args, **kwargs) do |io|
          if File.dirname(path) == File.join(root, ".probe")
            observed << [ File.basename(path), io.stat.mode & 0o777 ]
            io.define_singleton_method(:fsync) { raise Errno::ENOSPC }
          end
          block.call(io)
        end
      end
      with_replaced_singleton_method(File, :open, fault) do
        assert_raises(Errno::ENOSPC) { store.preflight!(DIGEST) }
      end
      assert_match(/\Aprobe\./, observed.fetch(0).first)
      assert_equal 0o600, observed.first.last
      assert_empty Dir.children(File.join(root, ".probe"))
      refute_path_exists File.join(root, DIGEST)
    end
  end

  def test_link_failures_and_directory_sync_failures_leave_no_staging_or_probe_files
    [ Errno::EPERM, Errno::EOPNOTSUPP, Errno::EXDEV ].each do |error|
      with_store do |store, root, _logs|
        with_replaced_singleton_method(File, :link, ->(*) { raise error }) do
          assert_raises(error) { store.preflight!(DIGEST) }
        end
        assert_empty Dir.children(File.join(root, DIGEST))
      end
    end
    with_store do |store, root, _logs|
      with_replaced_singleton_method(Hive::AtomicFile, :fsync_directory, ->(*) { raise Errno::EDQUOT }) do
        assert_raises(Errno::EDQUOT) { store.preflight!(DIGEST) }
      end
      assert_empty Dir.children(File.join(root, DIGEST))
    end
  end

  def test_symlinks_unsafe_modes_and_foreign_owners_rejected_at_each_owned_level
    with_tmp_dir do |parent|
      with_tmp_dir do |other|
        name = "a" * 241
        root = Hive::Paths.decision_receipts_root(name, parent)
        levels = Pathname.new(root).ascend.map(&:to_s).take_while { |path| path != parent }.reverse
        with_replaced_singleton_method(Hive::Paths, :state_home, -> { parent }) do
          store = Store.new(project_slug: name, logger: ->(_) { })
          [ *levels, File.join(root, ".probe"), File.join(root, DIGEST) ].each do |path|
            File.symlink(other, path)
            assert_raises(Store::Unavailable) { store.preflight!(DIGEST) }
            assert_empty Dir.children(other)
            File.unlink(path)
            Dir.mkdir(path, 0o755)
            File.chmod(0o755, path)
            assert_raises(Store::Unavailable) { store.preflight!(DIGEST) }
            File.chmod(0o700, path)
            lstat = File.method(:lstat)
            foreign = lambda do |candidate|
              stat = lstat.call(candidate)
              stat.define_singleton_method(:uid) { Process.uid + 1 } if candidate == path
              stat
            end
            with_replaced_singleton_method(File, :lstat, foreign) do
              assert_raises(Store::Unavailable) { store.preflight!(DIGEST) }
            end
          end
          store.preflight!(DIGEST)
          assert_empty Dir.children(File.join(root, DIGEST))
        end
      end
    end
  end

  def test_read_only_probe_directory_fails_before_creating_digest
    skip "root bypasses directory permissions" if Process.euid.zero?

    with_store do |store, root, _logs|
      Dir.mkdir(root, 0o700)
      probe = File.join(root, ".probe")
      Dir.mkdir(probe, 0o500)
      assert_raises(Errno::EACCES) { store.preflight!(DIGEST) }
      refute_path_exists File.join(root, DIGEST)
      File.chmod(0o700, probe)
      Dir.mkdir(File.join(root, DIGEST), 0o500)
      assert_raises(Errno::EACCES) { store.preflight!(DIGEST) }
      assert_empty Dir.children(File.join(root, DIGEST))
    end
  end

  def test_immutable_files_are_published_concurrently_and_cannot_overwrite
    with_store do |store, root, _logs|
      threads = Array.new(5) do
        Thread.new do
          record = receipt
          store.preflight!(DIGEST)
          store.publish(record)
        end
      end
      files = threads.map(&:value)
      assert_equal 5, files.uniq.size
      assert_equal files.sort, Dir.glob(File.join(root, DIGEST, "*")).sort
      assert files.all? { |path| (File.stat(path).mode & 0o777) == 0o600 }
      first = File.read(files.first)
      assert_raises(Errno::EEXIST) { store.publish(JSON.parse(first)) }
      assert_equal first, File.read(files.first)
      assert_raises(Store::Unavailable) { store.publish(receipt.merge("attempt_id" => "../escape")) }
      assert_raises(Store::Unavailable) { store.preflight!("../escape") }
    end
  end

  def test_snapshot_validates_once_and_chooses_newest_by_time_then_uuid
    with_store do |store, root, logs|
      assert_empty store.snapshot
      refute_path_exists root
      store.preflight!(DIGEST)
      records = 3.times.map { |i| receipt(id: format("00000000-0000-4000-a000-%012d", i)) }
      records.last["timestamp"] = "2026-01-01T00:00:00Z"
      records.reverse_each { |record| store.publish(record) }
      target = File.join(root, DIGEST)
      [ File.join(root, "other"), File.join(root, ".probe", "probe.123.ab"),
        File.join(target, ".link-probe.123"), File.join(target, ".id.json.create.123.ab") ].each do |path|
        File.write(path, "unused")
      end
      Dir.mkdir(File.join(target, ".probe"))
      snapshot = store.snapshot
      record = snapshot.fetch(DIGEST)
      assert_equal records[1], record
      assert snapshot.frozen? && record.frozen? && record.fetch("questions").first.frozen?
      assert logs.all? { |log| log == "replay_skipped_entry" }
      File.unlink(File.join(target, "#{records[1].fetch('attempt_id')}.json"))
      assert_equal records[1], snapshot.fetch(DIGEST)
      assert_equal records.first, store.snapshot.fetch(DIGEST)
    end
  end

  def test_canonical_corruption_poisons_digest_even_with_other_valid_entries
    with_store do |store, root, logs|
      store.preflight!(DIGEST)
      store.publish(receipt)
      victim = receipt
      path = store.publish(victim)
      [ "_bad", JSON.generate(victim.merge("request_digest" => "b" * 64)),
        JSON.generate(victim.merge("attempt_id" => SecureRandom.uuid)),
        JSON.generate(victim.merge("schema_version" => 2)) ].each do |raw|
        File.write(path, raw)
        assert_equal :corrupt, store.snapshot[DIGEST]
      end
      File.unlink(path)
      File.symlink(root, path)
      assert_equal :corrupt, store.snapshot[DIGEST]
      assert_includes logs, "replay_corrupt"
      File.chmod(0o755, root)
      assert_empty store.snapshot
      assert_includes logs, "replay_store_unavailable"
    end
  end

  def test_os_path_length_failure_and_invalid_project_override
    with_tmp_dir do |parent|
      with_replaced_singleton_method(Hive::Paths, :state_home, -> { parent }) do
        store = Store.new(project_slug: "a" * 3000, logger: ->(_) { })
        assert_raises(Errno::ENAMETOOLONG) { store.preflight!(DIGEST) }
        assert_raises(ArgumentError) { Store.new(project_slug: "", receipt_root: parent, logger: ->(_) { }) }
      end
    end
  end

  private

  def with_store
    with_tmp_dir do |dir|
      root = File.join(dir, "corpus")
      logs = []
      yield Store.new(project_slug: nil, receipt_root: root, logger: ->(code) { logs << code }), root, logs
    end
  end

  def receipt(id: SecureRandom.uuid)
    {
      "schema" => "hive-decision-receipt", "schema_version" => 1,
      "redaction_version" => 1, "request_digest" => DIGEST, "attempt_id" => id,
      "timestamp" => "2026-11-28T00:00:00Z", "elapsed_ms" => 1,
      "questions" => [ { "type" => "predicate", "name" => "a", "instructions" => "OK?", "position" => 0 } ],
      "answers" => nil, "requested_model" => "m", "actual_model" => nil,
      "usage" => nil, "cost" => nil, "outcome" => "timeout",
      "error_class" => "timeout", "http_status" => nil
    }
  end
end
