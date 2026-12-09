require "find"
require "json"
require "json_schemer"
require "hive/artifacts/outcome_evidence/document"
require "hive/verify"

module Hive
  module Verify
    module Contract
      DEFAULT_PATH = ".hive/verify/run"
      STANDALONE_PATH = ".verify/run"
      SCHEMA_FAMILIES = {
        "hive" => {
          info: "hive-verify-adapter",
          launch: "hive-verify-launch",
          doctor: "hive-verify-adapter-doctor"
        }.freeze,
        "verify" => {
          info: "verify-adapter",
          launch: "verify-launch",
          doctor: "verify-adapter-doctor"
        }.freeze
      }.freeze
      REQUIRED_SURFACES = {
        "screenshot" => %w[web], "video" => %w[web], "terminal" => %w[cli api worker]
      }.freeze
      SCHEMA_VALIDATORS_LOCK = Mutex.new

      module_function

      def adapter!(source_root, path = DEFAULT_PATH)
        absolute = checked_path(source_root, path)
        stat = File.lstat(absolute)
        unless stat.file? && stat.uid == Process.uid && stat.executable? && (stat.mode & 0o002).zero?
          raise AdapterDefectError, "adapter must be a regular, executable, owner-matched, non-world-writable file: #{path}"
        end

        absolute
      rescue SystemCallError => e
        raise AdapterDefectError, "invalid adapter: #{e.message}"
      end

      def schema_family(schema_name)
        SCHEMA_FAMILIES.each do |family, schemas|
          return family if schemas.values.include?(schema_name)
        end
        nil
      end

      def info!(raw)
        parse(raw, :info)
      end

      def launch!(raw, source_sha:, allocated_port:, data_dir:, surfaces: nil, custody_root: nil, schema_family: nil)
        receipt = parse(raw, :launch, schema_family:).to_h
        raise AdapterDefectError, "launch source_sha differs from HEAD" unless receipt.fetch("source_sha") == source_sha
        if surfaces && receipt.fetch("surfaces").sort != surfaces.sort
          raise AdapterDefectError, "launch surfaces differ from info"
        end
        unless receipt["port"] == allocated_port
          raise AdapterDefectError, "launch port differs from the controller allocation"
        end
        if receipt.key?("base_url") && receipt.fetch("base_url") != "http://127.0.0.1:#{allocated_port}"
          raise AdapterDefectError, "base_url must match the allocated loopback endpoint"
        end
        if receipt.key?("writable_paths")
          receipt["writable_paths"] = receipt.fetch("writable_paths").map do |path|
            writable_directory!(data_dir, path, custody_root: custody_root)
          end
        end
        receipt
      end

      def doctor!(raw, source_sha:, instance_id: nil, schema_family: nil)
        receipt = parse(raw, :doctor, schema_family:)
        if receipt.fetch("ok")
          raise AdapterDefectError, "doctor source_sha differs from HEAD" unless receipt.fetch("source_sha") == source_sha
          if instance_id && receipt["instance_id"] != instance_id
            raise AdapterDefectError, "doctor instance_id differs from launch"
          end
        end
        receipt
      end

      def proof_kinds_missing_surfaces(kinds, surfaces)
        kinds.uniq.select { |kind| REQUIRED_SURFACES.key?(kind) && (REQUIRED_SURFACES.fetch(kind) & surfaces).empty? }
      end

      def prompt_safe_receipt_metadata(receipt)
        receipt.slice("surfaces", "capabilities", "source_sha", "base_url", "instance_id")
               .merge("env_keys" => receipt.fetch("env", {}).keys.sort)
      end

      def read_verify_docs(source_root, verify_dir, max_file_bytes: 32 * 1024, max_total_bytes: 128 * 1024)
        dir = checked_path(source_root, verify_dir, allow_root: true)
        features = checked_path(dir, "features")
        names = %w[SKILL.md features/README.md]
        Dir.each_child(features) do |name|
          next unless name.end_with?(".md") && name != "README.md"
          names << "features/#{name}"
          raise AdapterDefectError, "verification documents exceed aggregate limit" if names.length > max_total_bytes
        end

        remaining = max_total_bytes
        names.sort.to_h do |name|
          path = checked_path(dir, name)
          # NONBLOCK prevents a substituted FIFO from hanging a static probe.
          bytes = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
            raise AdapterDefectError, "#{name} must be a regular file" unless file.stat.file?
            file.read([ max_file_bytes, remaining ].min + 1) || +""
          end
          if bytes.bytesize > max_file_bytes || bytes.bytesize > remaining
            raise AdapterDefectError, "#{name} exceeds verification document byte limit"
          end
          remaining -= bytes.bytesize
          [ name, bytes.force_encoding(Encoding::UTF_8).scrub ]
        end
      rescue SystemCallError => e
        raise AdapterDefectError, "unreadable verification document: #{e.message}"
      end

      def writable_directory!(data_dir, path, custody_root: nil)
        root = File.realpath(data_dir)
        raw_root = File.expand_path(data_dir)
        normalized = if path.is_a?(String) && raw_root != root && path.start_with?(raw_root + "/")
          root + "/" + path.delete_prefix(raw_root + "/")
        else
          path
        end
        absolute = checked_path(root, normalized)
        reserved = [ File.join(root, "control"), custody_root ].compact
        if reserved.any? { |other| overlap?(absolute, File.expand_path(other)) }
          raise AdapterDefectError, "writable path overlaps reserved controller state: #{path}"
        end
        stat = File.lstat(absolute)
        unless stat.directory? && stat.uid == Process.uid
          raise AdapterDefectError, "writable path must be an owner-matched directory: #{path}"
        end
        Find.find(absolute, ignore_error: false) do |entry|
          if %w[lifecycle.json .hive-web-capture-owner.json].include?(File.basename(entry))
            raise AdapterDefectError, "writable path contains reserved lifecycle metadata: #{path}"
          end
        end
        absolute
      rescue SystemCallError => e
        raise AdapterDefectError, "unusable writable path: #{e.message}"
      end

      def overlap?(left, right)
        left == right || left.start_with?(right + "/") || right.start_with?(left + "/")
      end
      private_class_method :overlap?

      def checked_path(root, path, allow_root: false)
        base = File.realpath(root)
        return base if allow_root && [ ".", base ].include?(path)

        unless path.is_a?(String) && !path.include?("\0")
          raise AdapterDefectError, "invalid verification path"
        end
        relative = path.delete_prefix(base + "/")
        segments = relative.split("/", -1)
        if relative.empty? || segments.any? { |name| name.empty? || name == "." || name == ".." }
          raise AdapterDefectError, "path must be strictly beneath #{base}: #{path}"
        end
        segments.reduce(base) do |dir, segment|
          child = File.join(dir, segment)
          raise AdapterDefectError, "symlink in verification path: #{child}" if File.lstat(child).symlink?
          child
        end
      end
      private_class_method :checked_path

      def parse(raw, kind, schema_family: nil)
        base_schema = SCHEMA_FAMILIES.fetch("hive").fetch(kind)
        label = schema_family ? SCHEMA_FAMILIES.fetch(schema_family).fetch(kind) : base_schema
        schemer = schema_validator(kind, schema_family)
        Artifacts::OutcomeEvidence::Document.parse(raw, schema: base_schema, label: label) { schemer }
      rescue Artifacts::OutcomeEvidence::StoreError => e
        # JSON syntax diagnostics may quote raw receipt values.
        raise AdapterDefectError, "#{label} is invalid JSON" if e.cause.is_a?(JSON::ParserError)
        raise AdapterDefectError, e.message
      end
      private_class_method :parse

      def schema_validator(kind, schema_family)
        SCHEMA_VALIDATORS_LOCK.synchronize do
          @schema_validators ||= {}
          @schema_validators[[ kind, schema_family ]] ||= begin
            base_schema = SCHEMA_FAMILIES.fetch("hive").fetch(kind)
            document = JSON.parse(File.read(Hive::Schemas.schema_path(base_schema)))
            document["properties"]["schema"] = if schema_family
              { "const" => SCHEMA_FAMILIES.fetch(schema_family).fetch(kind) }
            else
              { "enum" => SCHEMA_FAMILIES.values.map { |entry| entry.fetch(kind) } }
            end
            JSONSchemer.schema(document)
          end
        end
      end
      private_class_method :schema_validator
    end
  end
end
