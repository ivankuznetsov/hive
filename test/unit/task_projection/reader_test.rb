require "test_helper"
require "hive/task_projection/reader"
require "hive/task_workspace/limits"
require "weakref"

class TaskProjectionReaderTest < Minitest::Test
  include HiveTestHelper

  def test_journal_replay_is_self_contained_and_does_not_publish_projection_files
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1") ])
      store = Hive::TaskProjection::Reader.new(task_folder: dir)
      projection = store.read

      assert_equal "satisfied", projection.current_condition("AgentHealthy").fetch("state")
      refute File.exist?(File.join(dir, "task-projection.json"))
      refute File.exist?(File.join(dir, "task-projection.checkpoint.json"))
    end
  end

  def test_missing_journal_projects_pristine_state_without_writing
    with_tmp_dir do |dir|
      store = Hive::TaskProjection::Reader.new(task_folder: dir)

      result = store.read_routine

      assert_equal "current", result.state
      assert result.current?
      assert_equal 0, result.journal_cursor
      assert result.projection["conditions"].fetch("current").all? do |condition|
        condition.fetch("state") == "pending"
      end
      assert_empty Dir.children(dir)
    end
  end

  def test_read_rejects_malformed_journal_and_bounded_read_reports_it
    with_tmp_dir do |dir|
      File.write(File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME), "{\n")
      store = Hive::TaskProjection::Reader.new(task_folder: dir)

      assert_raises(Hive::TaskProjection::InvalidJournal) { store.read }
      bounded = store.read_bounded
      assert_equal "invalid", bounded.state
      assert_equal "journal_invalid", bounded.diagnostics.first.fetch("reason")
    end
  end

  def test_bounded_read_enforces_byte_and_event_limits_without_a_cache_fallback
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1"), condition_event("event-2") ])
      store = Hive::TaskProjection::Reader.new(task_folder: dir)

      bytes = store.read_bounded(journal_suffix_max_bytes: 1)
      events = store.read_bounded(journal_event_limit: 1)

      assert bytes.truncated
      assert events.truncated
      assert_equal "invalid", bytes.state
      assert_equal "invalid", events.state
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   bytes.diagnostics.first.dig("details", "error_class")
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   events.diagnostics.first.dig("details", "error_class")
    end
  end

  def test_invalid_error_that_mentions_limit_is_not_reported_as_truncation
    with_tmp_dir do |dir|
      File.write(
        File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME),
        "{\"message\":\"limit\"\n"
      )

      result = Hive::TaskProjection::Reader.new(task_folder: dir).read_bounded

      assert_equal "invalid", result.state
      refute result.truncated
      assert_equal "Hive::TaskProjection::InvalidJournal",
                   result.diagnostics.first.dig("details", "error_class")
    end
  end

  def test_routine_read_caches_an_unchanged_invalid_journal
    with_tmp_dir do |dir|
      File.write(File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME), "{\n")

      first = Hive::TaskProjection::Reader.new(task_folder: dir).read_routine
      second = Hive::TaskProjection::Reader.new(task_folder: dir).read_routine

      assert_equal "invalid", first.state
      assert_same first, second
    end
  end

  def test_default_and_routine_reads_fold_history_beyond_workspace_event_and_byte_limits
    with_tmp_dir do |dir|
      events = 2_001.times.map { |index| condition_event("event-#{index}") }
      write_journal(dir, events)
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)

      assert_operator File.size(reader.journal_path), :>, 1024 * 1024

      workspace = reader.read_bounded(limits: Hive::TaskWorkspace::Limits.new)
      assert_equal "invalid", workspace.state
      assert workspace.truncated
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   workspace.diagnostics.first.dig("details", "error_class")

      bounded = reader.read_bounded
      assert bounded.current?
      refute bounded.truncated
      assert_equal 2_001, bounded.journal_records.size

      routine = reader.read_routine
      assert routine.current?
      assert_equal 2_001, routine.journal_record_count
    end
  end

  def test_repeated_reads_do_not_create_derived_files
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1") ])
      store = Hive::TaskProjection::Reader.new(task_folder: dir)

      assert_equal store.read.to_h, store.read.to_h
      assert_equal [ Hive::TaskJournal::JOURNAL_BASENAME ], Dir.children(dir)
    end
  end

  def test_routine_read_reuses_a_fold_across_reader_instances
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1") ])
      projector = counting_projector
      first_reader = Hive::TaskProjection::Reader.new(
        task_folder: dir, projector: projector
      )
      second_reader = Hive::TaskProjection::Reader.new(
        task_folder: dir, projector: projector
      )

      first = first_reader.read_routine
      second = second_reader.read_routine

      refute_same first_reader, second_reader
      assert_same first, second
      assert_equal 1, projector.calls
    end
  end

  def test_routine_cache_retains_the_projection_but_releases_replay_inputs
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1"), condition_event("event-2") ])
      replay_inputs = []
      projector = Object.new
      projector.define_singleton_method(:project) do |**attributes|
        projection = Hive::TaskProjection.project(**attributes)
        replay_inputs << WeakRef.new(attributes.fetch(:records))
        replay_inputs << WeakRef.new(projection)
        projection
      end
      reader = Hive::TaskProjection::Reader.new(task_folder: dir, projector: projector)

      routine = reader.read_routine
      expected = Hive::TaskProjection::Reader.new(task_folder: dir).read.to_h
      GC.start(full_mark: true, immediate_sweep: true)

      assert_equal expected, routine.projection.to_h
      assert_same routine, reader.read_routine
      assert replay_inputs.none?(&:weakref_alive?), "cached reads must release journal replay inputs"
      assert_equal 2, routine.journal_record_count
    end
  end

  def test_routine_record_count_distinguishes_empty_history_from_a_nonzero_byte_cursor
    with_tmp_dir do |dir|
      File.write(File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME), "\n\n")

      result = Hive::TaskProjection::Reader.new(task_folder: dir).read_routine

      assert result.current?
      assert_equal 2, result.journal_cursor
      assert_equal 0, result.journal_record_count
    end
  end

  def test_bounded_workspace_read_still_returns_the_full_journal_records
    with_tmp_dir do |dir|
      events = [ condition_event("event-1"), condition_event("event-2") ]
      write_journal(dir, events)

      result = Hive::TaskProjection::Reader.new(task_folder: dir).read_bounded

      assert_equal events, result.journal_records
      assert result.journal_records.frozen?
    end
  end

  def test_routine_cache_invalidates_when_the_journal_is_appended_or_replaced
    with_tmp_dir do |dir|
      path = File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME)
      write_journal(dir, [ condition_event("event-1") ])
      projector = counting_projector

      first = Hive::TaskProjection::Reader.new(
        task_folder: dir, projector: projector
      ).read_routine
      File.open(path, "a") { |journal| journal.puts(JSON.generate(condition_event("event-2"))) }
      appended = Hive::TaskProjection::Reader.new(
        task_folder: dir, projector: projector
      ).read_routine
      replacement = "#{path}.replacement"
      body = [
        condition_event("event-1"), condition_event("event-2"), condition_event("event-3")
      ].map { |event| JSON.generate(event) }.join("\n")
      File.write(replacement, "#{body}\n")
      File.rename(replacement, path)
      replaced = Hive::TaskProjection::Reader.new(
        task_folder: dir, projector: projector
      ).read_routine

      assert_equal 1, first.journal_record_count
      assert_equal 2, appended.journal_record_count
      assert_equal 3, replaced.journal_record_count
      assert_equal 3, projector.calls
    end
  end

  def test_routine_cache_keys_the_marker_semantics
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1") ])
      projector = counting_projector
      waiting = Hive::Markers::State.new(name: :waiting, attrs: { "reason" => "input" }, raw: nil)
      complete = Hive::Markers::State.new(name: :complete, attrs: {}, raw: nil)

      first = Hive::TaskProjection::Reader.new(
        task_folder: dir, projector: projector
      ).read_routine(marker: waiting)
      equivalent = Hive::TaskProjection::Reader.new(
        task_folder: dir, projector: projector
      ).read_routine(
        marker: Hive::Markers::State.new(
          name: :waiting, attrs: { "reason" => "input" }, raw: "ignored raw bytes"
        )
      )
      changed = Hive::TaskProjection::Reader.new(
        task_folder: dir, projector: projector
      ).read_routine(marker: complete)

      assert_same first, equivalent
      refute_same first, changed
      assert_equal 2, projector.calls
    end
  end

  def test_routine_cache_evicts_entries_beyond_the_source_byte_budget
    with_tmp_dir do |dir|
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)
      max_bytes = Hive::TaskProjection::Reader::ROUTINE_CACHE_MAX_SOURCE_BYTES
      key = [ reader.journal_path, [ 0, 0, max_bytes + 1 ], nil, nil, 0 ].freeze

      reader.send(:routine_cache_store, key, Object.new)

      assert_nil reader.send(:routine_cache_fetch, key)
    end
  end

  def test_busy_writer_bypasses_a_routine_cache_hit
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1") ])
      projector = counting_projector
      options = { task_folder: dir, projector: projector }
      assert Hive::TaskProjection::Reader.new(**options).read_routine.current?
      lock_path = File.join(dir, Hive::TaskJournal::LOCK_BASENAME)
      File.write(lock_path, "")
      lock = File.open(lock_path, File::RDWR)
      lock.flock(File::LOCK_EX)
      result = nil
      read = Thread.new do
        result = Hive::TaskProjection::Reader.new(**options).read_routine
      end

      assert read.join(1), "routine task-history cache lookup blocked behind a writer"
      assert_equal "busy", result.state
      assert_equal "journal_lock_busy", result.diagnostics.first.fetch("reason")
      assert_equal 1, projector.calls
    ensure
      lock&.flock(File::LOCK_UN)
      lock&.close
      read&.join(1)
      read&.kill
    end
  end

  def test_marker_is_overlaid_without_mutating_the_journal
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1") ])
      path = File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME)
      before = File.binread(path)
      marker = Hive::Markers::State.new(
        name: :execute_complete, attrs: { "mode" => "research" }, raw: nil
      )

      projection = Hive::TaskProjection::Reader.new(task_folder: dir).read(marker: marker)

      assert_equal "execute_complete", projection.to_h.dig("compatibility", "marker", "name")
      assert_equal before, File.binread(path)
    end
  end

  def test_reader_does_not_create_storage
    with_tmp_dir do |root|
      with_env("HIVE_HOME" => root, "HIVE_ATTEMPT_STORE_ROOT" => nil) do
        Hive::TaskProjection::Reader.new(task_folder: root).read
      end
      assert_empty Dir.children(root)
    end
  end

  def test_reader_rejects_symlinked_journal_and_lock
    with_tmp_dir do |dir|
      target = File.join(dir, "target")
      File.write(target, "")
      journal = File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME)
      File.symlink(target, journal)
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)

      assert_raises(Hive::TaskProjection::InvalidJournal) { reader.read }

      File.unlink(journal)
      File.symlink(target, File.join(dir, Hive::TaskJournal::LOCK_BASENAME))
      assert_raises(Hive::TaskProjection::InvalidJournal) { reader.read }
    end
  end

  def test_reader_rejects_non_regular_journal_and_lock_paths
    with_tmp_dir do |dir|
      journal_path = File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME)
      lock_path = File.join(dir, Hive::TaskJournal::LOCK_BASENAME)
      Dir.mkdir(journal_path)
      journal_result = Hive::TaskProjection::Reader.new(task_folder: dir).read_bounded

      assert_equal "invalid", journal_result.state
      assert_includes journal_result.diagnostics.first.fetch("message"), "not a regular file"

      Dir.rmdir(journal_path)
      Dir.mkdir(lock_path)
      lock_result = Hive::TaskProjection::Reader.new(task_folder: dir).read_bounded

      assert_equal "invalid", lock_result.state
      assert_includes lock_result.diagnostics.first.fetch("message"), "not a regular file"
    end
  end

  def test_reader_rejects_a_valid_journal_bound_to_another_task
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1") ])
      workflow = Struct.new(:id).new(:coding)
      task = Struct.new(:slug, :id, :workflow).new("other-task", "99", workflow)
      reader = Hive::TaskProjection::Reader.new(task_folder: dir, task: task)

      error = assert_raises(Hive::TaskProjection::InvalidJournal) { reader.read }
      assert_includes error.message, "different task"

      matching_task = Struct.new(:slug, :id, :workflow).new("task", "42", workflow)
      matched = Hive::TaskProjection::Reader.new(task_folder: dir, task: matching_task).read_routine
      mismatched = Hive::TaskProjection::Reader.new(task_folder: dir, task: task).read_routine

      assert matched.current?
      assert_equal "invalid", mismatched.state
      assert_includes mismatched.diagnostics.first.fetch("message"), "different task"
    end
  end

  def test_reader_rejects_attempt_identity_changes_inside_one_journal
    with_tmp_dir do |dir|
      changed = condition_event("event-2").merge("ownership_generation" => "other-owner")
      write_journal(dir, [ condition_event("event-1"), changed ])

      error = assert_raises(Hive::TaskProjection::InvalidJournal) do
        Hive::TaskProjection::Reader.new(task_folder: dir).read
      end
      assert_includes error.message, "changes identity"
    end
  end

  def test_first_append_lock_appearance_forces_a_locked_retry
    with_tmp_dir do |dir|
      lock_path = File.join(dir, Hive::TaskJournal::LOCK_BASENAME)
      journal_path = File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME)
      writer_lock = nil
      reader_class = Class.new(Hive::TaskProjection::Reader) do
        define_method(:initialize) do |on_missing_lock:, **options|
          @on_missing_lock = on_missing_lock
          @missing_lock_observed = false
          super(**options)
        end

        private

        define_method(:open_regular) do |path, label, missing:|
          file = super(path, label, missing: missing)
          if path == lock_path && file.nil? && !@missing_lock_observed
            @missing_lock_observed = true
            @on_missing_lock.call
          end
          file
        end
      end
      reader = reader_class.new(
        task_folder: dir,
        on_missing_lock: lambda do
          writer_lock = File.open(lock_path, File::RDWR | File::CREAT, 0o644)
          writer_lock.flock(File::LOCK_EX)
          File.binwrite(journal_path, "{partial")
        end
      )

      result = reader.read_bounded

      assert_equal "busy", result.state
      assert_equal "journal_lock_busy", result.diagnostics.first.fetch("reason")
    ensure
      writer_lock&.flock(File::LOCK_UN)
      writer_lock&.close
    end
  end

  def test_bounded_read_reports_a_busy_writer_without_waiting_or_calling_it_corrupt
    with_tmp_dir do |dir|
      lock_path = File.join(dir, Hive::TaskJournal::LOCK_BASENAME)
      File.write(lock_path, "")
      lock = File.open(lock_path, File::RDWR)
      lock.flock(File::LOCK_EX)
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)
      result = nil
      read = Thread.new { result = reader.read_bounded }

      assert read.join(1), "bounded task-history read blocked behind a writer"
      assert_equal "busy", result.state
      refute result.current?
      assert_equal "journal_lock_busy", result.diagnostics.first.fetch("reason")
    ensure
      lock&.flock(File::LOCK_UN)
      lock&.close
      read&.join(1)
      read&.kill
    end
  end

  def test_reader_releases_shared_lock_before_folding_snapshot
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1") ])
      lock_path = File.join(dir, Hive::TaskJournal::LOCK_BASENAME)
      File.write(lock_path, "")
      projector = Object.new
      projector.define_singleton_method(:project) do |**attributes|
        File.open(lock_path, File::RDWR) do |lock|
          raise "journal lock retained during projection" unless
            lock.flock(File::LOCK_EX | File::LOCK_NB)
        end
        Hive::TaskProjection.project(**attributes)
      end

      projection = Hive::TaskProjection::Reader.new(
        task_folder: dir, projector: projector
      ).read

      assert_equal "satisfied", projection.current_condition("AgentHealthy").fetch("state")
    end
  end

  def test_reader_enforces_hard_journal_byte_ceiling_across_all_read_modes
    with_tmp_dir do |dir|
      path = File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME)
      max_bytes = Hive::TaskProjection::Reader::MAX_JOURNAL_BYTES
      File.open(path, "wb") { |file| file.truncate(max_bytes + 1) }
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)

      assert_raises(Hive::TaskProjection::JournalTooLarge) { reader.read }

      bounded = reader.read_bounded
      assert_equal "invalid", bounded.state
      assert bounded.truncated
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   bounded.diagnostics.first.dig("details", "error_class")

      clamped = reader.read_bounded(journal_suffix_max_bytes: max_bytes + 4096)
      assert_equal "invalid", clamped.state
      assert clamped.truncated
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   clamped.diagnostics.first.dig("details", "error_class")

      routine = reader.read_routine
      assert_equal "invalid", routine.state
      assert routine.truncated
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   routine.diagnostics.first.dig("details", "error_class")
    end
  end

  def test_reader_enforces_per_line_byte_bound_incrementally_without_reading_tail
    with_tmp_dir do |dir|
      path = File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME)
      max_line = Hive::TaskProjection::Reader::MAX_LINE_BYTES
      oversized = "{\"pad\":\"#{'x' * (max_line + 1024)}\"}\n"
      tail = "{\"pad\":\"#{'y' * (512 * 1024)}\"}\n"
      File.binwrite(path, oversized + tail)
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)

      error = assert_raises(Hive::TaskProjection::JournalTooLarge) { reader.read }
      assert_includes error.message, "line 1 exceeds #{max_line} bytes"

      bounded = reader.read_bounded
      assert_equal "invalid", bounded.state
      assert bounded.truncated
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   bounded.diagnostics.first.dig("details", "error_class")

      routine = reader.read_routine
      assert_equal "invalid", routine.state
      assert routine.truncated
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   routine.diagnostics.first.dig("details", "error_class")

      clamped = reader.read_bounded(max_line_bytes: max_line * 2)
      assert_equal "invalid", clamped.state
      assert clamped.truncated

      # Verify incremental streaming stops near the line cap rather than reading the tail.
      observed_pos = nil
      File.open(path, "rb") do |io|
        assert_raises(Hive::TaskProjection::JournalTooLarge) do
          reader.send(:read_journal_stream, io)
        end
        observed_pos = io.pos
      end
      assert_operator observed_pos, :<, oversized.bytesize
    end
  end

  def test_reader_accepts_exact_line_limit_and_rejects_one_byte_over
    with_tmp_dir do |dir|
      event = condition_event("event-exact")
      encoded = JSON.generate(event)
      File.binwrite(File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME), "#{encoded}\n")
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)

      exact = reader.read_bounded(max_line_bytes: encoded.bytesize)
      assert exact.current?
      refute exact.truncated

      over = reader.read_bounded(max_line_bytes: encoded.bytesize - 1)
      assert_equal "invalid", over.state
      assert over.truncated
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   over.diagnostics.first.dig("details", "error_class")

      # Final line without trailing newline is also bounded identically.
      File.binwrite(File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME), encoded)
      exact_eof = reader.read_bounded(max_line_bytes: encoded.bytesize)
      assert exact_eof.current?

      over_eof = reader.read_bounded(max_line_bytes: encoded.bytesize - 1)
      assert_equal "invalid", over_eof.state
      assert over_eof.truncated
    end
  end

  def test_reader_enforces_streaming_byte_bound_when_file_grows_past_stat_size
    with_tmp_dir do |dir|
      write_journal(dir, [ condition_event("event-1"), condition_event("event-2") ])
      path = File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME)
      byte_limit = 128
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)

      File.open(path, "rb") do |io|
        underreported = Struct.new(:size).new(0)
        io.define_singleton_method(:stat) { underreported }
        error = assert_raises(Hive::TaskProjection::JournalTooLarge) do
          reader.send(:read_journal_stream, io, byte_limit: byte_limit)
        end
        assert_includes error.message, "exceeds #{byte_limit} bytes"
      end
    end
  end

  def test_reader_enforces_hard_line_ceiling_against_blank_line_floods
    with_tmp_dir do |dir|
      max_lines = Hive::TaskProjection::Reader::MAX_JOURNAL_LINES
      File.binwrite(File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME), "\n" * (max_lines + 1))
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)

      error = assert_raises(Hive::TaskProjection::JournalTooLarge) { reader.read }
      assert_includes error.message, "exceeds #{max_lines} lines"

      bounded = reader.read_bounded
      assert_equal "invalid", bounded.state
      assert bounded.truncated
      assert_equal "Hive::TaskProjection::JournalTooLarge",
                   bounded.diagnostics.first.dig("details", "error_class")
    end
  end

  def test_bounded_read_rejects_non_positive_explicit_limits
    with_tmp_dir do |dir|
      reader = Hive::TaskProjection::Reader.new(task_folder: dir)

      assert_raises(ArgumentError) { reader.read_bounded(journal_suffix_max_bytes: 0) }
      assert_raises(ArgumentError) { reader.read_bounded(journal_event_limit: 0) }
      assert_raises(ArgumentError) { reader.read_bounded(max_line_bytes: 0) }
    end
  end

  private

  def counting_projector
    Object.new.tap do |projector|
      projector.define_singleton_method(:calls) { @calls || 0 }
      projector.define_singleton_method(:project) do |**attributes|
        @calls = calls + 1
        Hive::TaskProjection.project(**attributes)
      end
    end
  end

  def write_journal(dir, records)
    body = records.map { |record| JSON.generate(record) }.join("\n")
    File.write(File.join(dir, Hive::TaskJournal::JOURNAL_BASENAME), "#{body}\n")
  end

  def condition_event(event_id)
    {
      "schema" => Hive::TaskJournal::Envelope::SCHEMA,
      "schema_version" => Hive::TaskJournal::Envelope::SCHEMA_VERSION,
      "event_id" => event_id,
      "event_type" => "condition_observed",
      "occurred_at" => "2026-07-17T12:00:00.000000Z",
      "observed_at" => "2026-07-17T12:00:00.000000Z",
      "task" => { "id" => "42", "slug" => "task" },
      "workflow" => "coding",
      "stage" => "4-execute",
      "attempt_id" => "attempt-1",
      "task_generation" => 1,
      "ownership_generation" => "owner-1",
      "commit_generation" => 0,
      "reason" => "lease_observed",
      "evidence" => [ {
        "type" => "attempt_lease", "attempt_id" => "attempt-1",
        "lease_version" => 1, "state" => "running"
      } ],
      "provenance" => { "source" => "test" },
      "payload" => { "condition" => "AgentHealthy", "state" => "satisfied" }
    }
  end
end
