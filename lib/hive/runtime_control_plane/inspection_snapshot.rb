require "tmpdir"

module Hive
  module RuntimeControlPlane
    # Even SQLite's readonly open can initialize a WAL index on a writable
    # filesystem. Give doctor a private, consistent copy for those opens.
    module InspectionSnapshot
      def with_inspection_snapshot
        ensure_process_owner!
        present = read_inspection_source { lstat_if_present(path) }
        return yield self, diagnosis(:missing) unless present
        if confirmed_read_only_storage?
          journal = read_inspection_source { lstat_if_present("#{path}-journal") }
          inspection_unavailable!("rollback journal present") if journal
          return yield self
        end

        parent = read_inspection_source do
          validate_database_custody!
          File.realpath(File.dirname(path))
        end
        temporary = create_inspection_directory(parent)
        read_inspection_source { copy_inspection_source(parent, temporary) }
        snapshot = self.class.new(
          path: File.join(temporary, File.basename(path)), migrations_dir: @migrations_dir,
          busy_timeout_ms: @busy_timeout_ms, sqlite_version: @sqlite_version, feature_probe: @feature_probe,
          clock: @clock, uuid_generator: @uuid_generator, proc_root: @proc_root, platform: @platform,
          transaction_observer: @transaction_observer, checkpoint_role: @checkpoint_role
        )
        yield snapshot
      ensure
        begin
          snapshot&.disconnect
        ensure
          with_inspection_scratch { FileUtils.remove_entry(temporary) } if temporary
        end
      end

      private

      def read_inspection_source
        yield
      rescue Errno::ENOENT => error
        inspection_unavailable!(error.message)
      rescue SystemCallError => error
        storage_error = storage_error_for(error)
        raise storage_error if storage_error
        inspection_unavailable!(error.message)
      rescue FileFence::Busy, Hive::ConfigError, IOError => error
        inspection_unavailable!(error.message)
      end

      def with_inspection_scratch
        yield
      rescue SystemCallError, IOError, ArgumentError => error
        inspection_unavailable!("temporary storage unavailable (#{error.class})")
      end

      def create_inspection_directory(parent)
        with_inspection_scratch do
          preferred = begin
            Dir.tmpdir
          rescue ArgumentError
            nil
          end
          [ preferred, "/tmp" ].compact.uniq.each do |dir|
            next unless File.directory?(dir)
            root = File.realpath(dir)
            next if root == parent || root.start_with?(File.join(parent, ""))

            return Dir.mktmpdir("hive-doctor-", root)
          end
          inspection_unavailable!("no temporary directory outside the state root")
        end
      end

      def copy_inspection_source(parent, temporary)
        writer_fence(timeout_sec: [ 0.5, @busy_timeout_ms / 1000.0 ].min).observe_exclusively do
          directory = File.stat(parent)
          before = inspection_source
          flags = File::RDONLY | File::NONBLOCK
          flags |= File::NOFOLLOW if File.const_defined?(:NOFOLLOW)
          before.each do |source, signature|
            File.open(source, flags) do |input|
              inspection_unavailable!("source changed: #{source}") unless inspection_signature(input.stat) == signature
              with_inspection_scratch do
                File.open(File.join(temporary, File.basename(source)), "wx", 0o600) do |output|
                  IO.copy_stream(input, output)
                end
              end
            end
          end
          current = File.lstat(File.dirname(path))
          unless [ directory.dev, directory.ino ] == [ current.dev, current.ino ] && before == inspection_source
            inspection_unavailable!("source changed during copy")
          end
        end
      end

      def inspection_source
        validate_database_custody!
        inspection_unavailable!("rollback journal present") if lstat_if_present("#{path}-journal")
        files = [ path, "#{path}-wal", "#{path}-shm" ].to_h do |file|
          status = lstat_if_present(file)
          validate_file_custody!(file, status) if status
          [ file, status && inspection_signature(status) ]
        end
        inspection_unavailable!("database disappeared") unless files[path]
        inspection_unavailable!("unpaired WAL/SHM") if files.values_at("#{path}-wal", "#{path}-shm").compact.one?
        files.compact
      end

      def inspection_signature(stat) = [ stat.dev, stat.ino, stat.size, stat.mtime, stat.ctime ]

      def inspection_unavailable!(reason)
        raise Unavailable.new("Could not inspect #{path}: #{reason}",
                              code: :inspection_unavailable, action: "retry hive doctor when storage is stable")
      end
    end
  end
end
