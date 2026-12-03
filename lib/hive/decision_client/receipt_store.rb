require "json"
require "pathname"
require "securerandom"
require "hive/atomic_file"
require "hive/paths"
require "hive/decision_client/receipt"

module Hive
  class DecisionClient
    class ReceiptStore
      class Unavailable < StandardError; end

      def initialize(project_slug:, receipt_root: nil, logger:)
        # Resolve the project even for injected stores to keep the attribution
        # domain identical in live and offline modes.
        home = Paths.state_home
        path = Paths.decision_receipts_root(project_slug, home)
        @root = receipt_root ? File.expand_path(receipt_root) : path
        @levels = if receipt_root
          [ @root ]
        else
          Pathname.new(path).ascend.map(&:to_s).take_while { |level| level != home }.reverse
        end
        @logger = logger
      end

      def preflight!(digest)
        raise Unavailable unless Receipt::DIGEST.match?(digest)
        @levels.each { |path| private_directory!(path, create: true) }
        probe_dir = File.join(@root, ".probe")
        private_directory!(probe_dir, create: true)
        probe_file!(probe_dir)
        target = File.join(@root, digest)
        private_directory!(target, create: true)
        probe_link!(target)
      end

      def publish(receipt)
        digest = receipt.fetch("request_digest")
        id = receipt.fetch("attempt_id")
        raise Unavailable unless Receipt::DIGEST.match?(digest) && Receipt::UUID.match?(id)
        @levels.each { |path| private_directory!(path) }
        directory = File.join(@root, digest)
        private_directory!(directory)
        AtomicFile.create(File.join(directory, "#{id}.json"), JSON.generate(receipt), mode: 0o600)
      end

      def snapshot
        @levels.each { |path| private_directory!(path) }
        index = {}
        Dir.each_child(@root, encoding: Encoding::BINARY) do |digest|
          unless Receipt::DIGEST.match?(digest)
            @logger.call("replay_skipped_entry")
            next
          end
          record = newest_record(digest)
          index[digest] = record if record
        end
        index.freeze
      rescue Errno::ENOENT
        {}.freeze
      rescue SystemCallError, IOError, Unavailable
        @logger.call("replay_store_unavailable")
        {}.freeze
      end

      private

      def private_directory!(path, create: false)
        if create
          begin
            Dir.mkdir(path, 0o700)
          rescue Errno::EEXIST
            # Another writer may have created it. Check the actual inode below.
          end
        end
        stat = File.lstat(path)
        raise Unavailable unless stat.directory? && stat.uid == Process.uid && (stat.mode & 0o077).zero?
      end

      def probe_file!(directory)
        path = File.join(directory, "probe.#{Process.pid}.#{SecureRandom.hex(12)}")
        File.open(path, File::WRONLY | File::EXCL | File::CREAT, 0o600) do |file|
          begin
            file.write("probe")
            file.fsync
          ensure
            File.unlink(path)
          end
        end
      end

      def probe_link!(directory)
        path = File.join(directory, ".link-probe.#{Process.pid}.#{SecureRandom.hex(12)}")
        AtomicFile.create(path, "probe", mode: 0o600)
      ensure
        # AtomicFile may have linked the file before a directory fsync failed.
        File.unlink(path) if path && File.exist?(path)
      end

      def newest_record(digest)
        directory = File.join(@root, digest)
        private_directory!(directory)
        latest_key = nil
        latest = nil
        Dir.each_child(directory, encoding: Encoding::BINARY) do |name|
          id = name.delete_suffix(".json")
          unless name.end_with?(".json") && Receipt::UUID.match?(id)
            @logger.call("replay_skipped_entry")
            next
          end
          path = File.join(directory, name)
          raise Unavailable unless File.lstat(path).file?
          record = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
            raise Unavailable unless file.stat.file?
            JSON.parse(file.read, freeze: true, allow_duplicate_key: false)
          end
          timestamp = Receipt.validate!(record, digest:, attempt_id: id)
          key = [ timestamp, id ]
          if latest_key.nil? || (key <=> latest_key).positive?
            latest_key = key
            latest = record
          end
        end
        latest
      rescue Unavailable, SystemCallError, IOError, JSON::ParserError, Receipt::Invalid
        @logger.call("replay_corrupt")
        :corrupt
      end
    end
  end
end
