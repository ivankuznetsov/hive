require "digest"
require "fileutils"
require "json"
require "pathname"
require "hive/atomic_file"
require "hive/canonical_json"
require "hive/lock"
require "hive/plan_review/record"
require "hive/secret_patterns"
require "hive/task_meta"

module Hive
  module PlanReview
    class Store
      ROOT_BASENAME = "plan-review".freeze
      CURRENT_BASENAME = "current.json".freeze
      MAX_JSON_BYTES = 2 * 1024 * 1024
      REJECTED_OUTPUT_BASENAME = "rejected-output.md".freeze
      # Enough of a reviewer result to show the offending field; the parser
      # itself refuses anything above ResultParser::MAX_BYTES.
      MAX_REJECTED_OUTPUT_BYTES = 64 * 1024
      SAFE_SEGMENT = /\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,255}\z/

      attr_reader :task_folder, :root, :current_path

      def initialize(task_folder:)
        @task_folder = File.expand_path(task_folder)
        @root = File.join(@task_folder, ROOT_BASENAME)
        @current_path = File.join(@root, CURRENT_BASENAME)
      end

      def create_review!(record)
        record = coerce_record(record, kind: "manifest")
        path = File.join(review_root(record.review_id), "manifest.json")
        if optional_lstat(path)
          existing = ensure_review!(record.review_id)
          comparable = ->(value) { value.to_h.reject { |key, _entry| key == "created_at" } }
          unless comparable.call(existing) == comparable.call(record)
            raise InvalidRecord, "immutable plan review manifest already exists with different identity"
          end
          return existing
        end
        write_immutable(path, canonical_json(record.to_h), json: true)
        record
      end

      def write_attempt!(review_id:, attempt_id:, plan_bytes:, result:, coverage:, route_receipt:,
                         rejected_output: nil)
        ensure_review!(review_id)
        safe_segment!(attempt_id, "attempt id")
        directory = File.join(review_root(review_id), "attempts", attempt_id)
        ensure_directory!(directory)
        refs = {
          "input_plan" => write_immutable(
            File.join(directory, "input-plan.md"),
            Hive::SecretPatterns.redact(plan_bytes.to_s),
            json: false
          ),
          "result" => write_immutable(
            File.join(directory, "result.json"), canonical_json(sanitize(result)), json: true
          ),
          "coverage" => write_immutable(
            File.join(directory, "coverage.json"), canonical_json(sanitize(coverage)), json: true
          ),
          "route_receipt" => write_immutable(
            File.join(directory, "route-receipt.json"),
            canonical_json(sanitize(route_receipt)),
            json: true
          )
        }
        if rejected_output
          refs["rejected_output"] = write_immutable(
            File.join(directory, REJECTED_OUTPUT_BASENAME),
            rejected_output_document(rejected_output, result:, route_receipt:, attempt_id:),
            json: false
          )
        end
        refs.freeze
      end

      def write_review_artifact!(review_id:, basename:, content:, json: false)
        ensure_review!(review_id)
        safe_segment!(basename, "artifact basename")
        bytes = json ? canonical_json(sanitize(content)) : Hive::SecretPatterns.redact(content.to_s)
        write_immutable(File.join(review_root(review_id), basename), bytes, json:)
      end

      def write_decision!(review_id:, target_fingerprint:, decision_id:, data:)
        ensure_review!(review_id)
        path = decision_path(review_id, target_fingerprint, decision_id)
        if (prior = decision_for_target(review_id:, target_fingerprint:)) && prior.decision_id != decision_id
          raise ConflictingDecision, "plan review target already has decision #{prior.decision_id}"
        end
        write_immutable(path, canonical_json(sanitize(data)), json: true)
      end

      # The reference itself contributes to the serialized size of current.json.
      def decision_reference(review_id:, target_fingerprint:, decision_id:, data:)
        path = decision_path(review_id, target_fingerprint, decision_id)
        bytes = canonical_json(sanitize(data))
        check_json_size!(bytes)
        reference_for(path, bytes)
      end

      # Called under the decision locks. A receipt can own the target even
      # when a crash prevented publication of the projection that names it.
      def decision_for_target(review_id:, target_fingerprint:)
        directory = decision_directory(review_id, target_fingerprint)
        return unless existing_directory?(directory)

        receipts = Dir.each_child(directory).lazy.select { |name| name.end_with?(".json") }.first(2)
        return if receipts.empty?
        raise InvalidRecord, "multiple receipts for plan review target" unless receipts.one?

        filename = receipts.first
        path = File.join(directory, filename)
        validate_regular_file!(path, "decision receipt")
        bytes = File.binread(path, MAX_JSON_BYTES + 1)
        check_json_size!(bytes)
        data = JSON.parse(bytes)
        raise InvalidRecord, "invalid plan review decision receipt" unless data.is_a?(Hash)

        decision = Decision.new(data)
        unless decision["review_id"] == review_id && decision.target_fingerprint == target_fingerprint &&
               filename == "#{decision.decision_id}.json" && canonical_json(decision.to_h) == bytes
          raise InvalidRecord, "plan review decision receipt does not match its target or identity"
        end
        decision
      rescue InvalidAction, UnauthorizedAction, JSON::ParserError, SystemCallError, IOError
        raise InvalidRecord, "invalid plan review decision receipt"
      end

      def preflight_current!(record)
        sanitized = coerce_record(sanitize(coerce_record(record, kind: "projection").to_h), kind: "projection")
        bytes = canonical_json(sanitized.to_h)
        check_json_size!(bytes)
        [ sanitized, bytes ]
      end

      def publish_current!(record, expected_version:)
        with_current_lock do
          observed = current(optional: true)
          verify_cas!(observed, expected_version)
          sanitized, bytes = preflight_current!(record)
          next_version = observed ? observed.version + 1 : 1
          unless sanitized.version == next_version
            raise StaleObservation,
                  "projection version #{sanitized.version} does not follow #{observed&.version || 0}"
          end
          verify_lineage!(observed, sanitized)
          sanitized["artifacts"].each_value { |reference| validate_reference!(reference) }

          Hive::AtomicFile.write(current_path, bytes, mode: 0o600)
          File.chmod(0o600, current_path)
          Hive::AtomicFile.fsync_directory(root)
          sanitized
        end
      end

      def current(optional: false)
        validate_regular_file!(current_path, "current projection")
        bytes = File.binread(current_path, MAX_JSON_BYTES + 1)
        raise InvalidRecord, "current projection exceeds the size limit" if bytes.bytesize > MAX_JSON_BYTES

        Record.new(JSON.parse(bytes))
      rescue Errno::ENOENT
        return nil if optional

        raise InvalidRecord, "plan review current projection is missing"
      rescue JSON::ParserError => e
        raise InvalidRecord, "plan review current projection is invalid JSON: #{e.message}"
      end

      # Authority-bearing readers use this accessor so a syntactically valid
      # current.json cannot authorize execution while one of the artifacts it
      # names has been removed, replaced, or edited in place.
      def current_validated(optional: false)
        record = current(optional:)
        return nil unless record

        record["artifacts"].each_value { |reference| validate_reference!(reference) }
        record
      end

      # Semantic attempt progress owned by plan review. Attempt dispatch needs
      # only the identity and CAS version of the state machine, never a byte
      # hash of incidental formatting or diagnostics in current.json.
      def progress_token
        bytes = File.binread(current_path, MAX_JSON_BYTES + 1)
        raise InvalidRecord, "current projection is empty" if bytes.nil?
        raise InvalidRecord, "current projection exceeds the size limit" if bytes.bytesize > MAX_JSON_BYTES

        projection = JSON.parse(bytes)
        unless projection.is_a?(Hash) &&
               projection["review_id"].to_s.match?(/\Apr-[0-9a-f]{64}\z/) &&
               projection["version"].is_a?(Integer) && projection["version"].positive?
          raise InvalidRecord, "current projection identity is invalid"
        end
        Hive::CanonicalJSON.digest(
          "owner" => "plan_review",
          "review_id" => projection["review_id"],
          "version" => projection["version"]
        )
      rescue Errno::ENOENT, Errno::ENOTDIR
        Hive::CanonicalJSON.digest("owner" => "plan_review", "state" => "missing")
      rescue InvalidRecord, JSON::ParserError, SystemCallError, IOError, TypeError => e
        Hive::CanonicalJSON.digest(
          "owner" => "plan_review", "state" => "unreadable", "error" => e.class.name
        )
      end

      def read_reference(reference)
        validate_reference!(reference)
        path = reference_path(reference.fetch("path"))
        File.binread(path)
      end

      # Serialize the full observe/dispatch/publish lifecycle, not only the
      # current.json CAS write. A waiter re-reads the winner's route after the
      # lock and coalesces instead of spawning a duplicate reviewer.
      def with_orchestration_lock(observation:, timeout: Hive::Lock.commit_lock_timeout)
        Hive::TaskMeta.validate_observation!(task_folder, observation)
        ensure_directory!(root)
        Hive::TaskMeta.validate_observation!(task_folder, observation)
        path = File.join(root, ".orchestrator.lock")
        File.open(path, File::RDWR | File::CREAT, 0o600) do |lock|
          deadline = Hive::Lock.monotonic_now + timeout
          until lock.flock(File::LOCK_EX | File::LOCK_NB)
            if Hive::Lock.monotonic_now >= deadline
              raise Hive::ConcurrentRunError.new(
                "plan review orchestration lock at #{path} held longer than #{timeout}s",
                lock_path: path
              )
            end
            sleep [ 0.05, deadline - Hive::Lock.monotonic_now ].min.clamp(0, 0.05)
          end
          Hive::TaskMeta.validate_observation!(task_folder, observation)
          yield
        end
      end

      private

      def coerce_record(record, kind:)
        value = record.is_a?(Record) ? record : Record.new(record)
        raise InvalidRecord, "expected #{kind} record; got #{value.kind}" unless value.kind == kind

        value
      end

      def review_root(review_id)
        safe_segment!(review_id, "review id")
        File.join(root, "reviews", review_id)
      end

      def decision_directory(review_id, target)
        safe_segment!(target, "decision target")
        File.join(review_root(review_id), "decisions", target)
      end

      def decision_path(review_id, target, id)
        safe_segment!(id, "decision id")
        File.join(decision_directory(review_id, target), "#{id}.json")
      end

      def existing_directory?(directory)
        Pathname.new(directory).ascend.take_while { |path| path.to_s != task_folder }.reverse_each do |path|
          status = optional_lstat(path)
          return false unless status

          validate_directory_status!(path, status)
        end
        true
      end

      def check_json_size!(bytes)
        raise InvalidRecord, "plan review JSON artifact exceeds the size limit" if bytes.bytesize > MAX_JSON_BYTES
      end

      def ensure_review!(review_id)
        path = File.join(review_root(review_id), "manifest.json")
        validate_regular_file!(path, "review manifest")
        Record.new(JSON.parse(File.binread(path)))
      rescue JSON::ParserError => e
        raise InvalidRecord, "review manifest is invalid JSON: #{e.message}"
      end

      def write_immutable(path, bytes, json:)
        bytes = bytes.to_s
        check_json_size!(bytes) if json
        ensure_directory!(File.dirname(path))
        if (status = optional_lstat(path))
          validate_regular_file!(path, "plan review artifact", status:)
          existing = File.binread(path)
          return reference_for(path, existing) if existing == bytes

          raise InvalidRecord, "immutable plan review artifact already exists with different content"
        end
        Hive::AtomicFile.write(path, bytes, mode: 0o600)
        File.chmod(0o600, path)
        Hive::AtomicFile.fsync_directory(File.dirname(path))
        reference_for(path, bytes)
      rescue SystemCallError, IOError => e
        raise InvalidRecord, "plan review artifact could not be written: #{e.message}"
      end

      def reference_for(path, bytes)
        {
          "path" => Pathname.new(path).relative_path_from(Pathname.new(root)).to_s,
          "sha256" => Digest::SHA256.hexdigest(bytes),
          "bytes" => bytes.bytesize
        }.freeze
      end

      def validate_reference!(reference)
        unless reference.is_a?(Hash) && reference.keys.map(&:to_s).sort == %w[bytes path sha256]
          raise InvalidRecord, "invalid plan review artifact reference"
        end
        path = reference_path(reference.fetch("path"))
        validate_regular_file!(path, "referenced artifact")
        stat = File.stat(path)
        unless stat.size == reference.fetch("bytes") &&
               Digest::SHA256.file(path).hexdigest == reference.fetch("sha256")
          raise InvalidRecord, "plan review artifact hash or size mismatch"
        end
        true
      rescue KeyError, TypeError
        raise InvalidRecord, "invalid plan review artifact reference"
      end

      def reference_path(relative)
        value = relative.to_s.tr("\\", "/")
        if value.empty? || value.start_with?("/") || value.include?("\0") ||
           value.split("/").any? { |segment| segment.empty? || segment == "." || segment == ".." }
          raise InvalidRecord, "plan review artifact path is unsafe"
        end
        path = File.expand_path(value, root)
        unless path.start_with?("#{root}#{File::SEPARATOR}")
          raise InvalidRecord, "plan review artifact path escapes its root"
        end
        path
      end

      def verify_cas!(observed, expected_version)
        if expected_version.nil?
          raise StaleObservation, "plan review projection already exists" if observed
        elsif !observed || observed.version != expected_version
          raise StaleObservation,
                "plan review projection changed (expected version #{expected_version}, " \
                "observed #{observed&.version.inspect})"
        end
      end

      def verify_lineage!(observed, candidate)
        return unless observed

        if candidate.review_id == observed.review_id
          %w[task_id task_generation plan_digest policy_fingerprint created_at].each do |key|
            next if candidate[key] == observed[key]

            raise StaleObservation, "current review immutable identity changed: #{key}"
          end
          return
        end
        return if candidate.prior_review_id == observed.review_id

        raise StaleObservation, "new plan review does not link to the current review"
      end

      def with_current_lock
        ensure_directory!(root)
        lock_path = File.join(root, ".current.lock")
        File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          yield
        end
      end

      def ensure_directory!(path)
        expanded = File.expand_path(path)
        unless expanded == root || expanded.start_with?("#{root}#{File::SEPARATOR}") ||
               expanded == task_folder
          raise InvalidRecord, "plan review directory escapes the task"
        end
        relative = if expanded == root
          []
        else
          Pathname.new(expanded).relative_path_from(Pathname.new(root)).each_filename.to_a
        end
        cursor = root
        if expanded == root
          if (status = optional_lstat(root))
            validate_directory_status!(root, status)
          else
            # The task directory is a lifecycle boundary. A non-recursive
            # create fails if a forced deletion removed it, instead of
            # resurrecting the task while setting up review storage.
            Dir.mkdir(root, 0o700)
          end
          File.chmod(0o700, root)
          return root
        end
        ensure_directory!(root)
        relative.each do |segment|
          cursor = File.join(cursor, segment)
          if (status = optional_lstat(cursor))
            validate_directory_status!(cursor, status)
          else
            Dir.mkdir(cursor, 0o700)
          end
          File.chmod(0o700, cursor)
        end
        expanded
      rescue SystemCallError, IOError => e
        raise InvalidRecord, "plan review directory is unavailable: #{e.message}"
      end

      def validate_directory_status!(path, status)
        raise InvalidRecord, "plan review directory #{path} is a symlink" if status.symlink?
        raise InvalidRecord, "plan review path #{path} is not a directory" unless status.directory?
      end

      def validate_regular_file!(path, label, status: optional_lstat(path))
        raise Errno::ENOENT, path unless status
        raise InvalidRecord, "#{label} is a symlink" if status.symlink?
        raise InvalidRecord, "#{label} is not a regular file" unless status.file?
      end

      def optional_lstat(path)
        File.lstat(path)
      rescue Errno::ENOENT
        nil
      end

      def safe_segment!(value, label)
        return value if value.to_s.match?(SAFE_SEGMENT)

        raise InvalidRecord, "#{label} is unsafe"
      end

      # Bounded, redacted copy of reviewer output the result parser refused,
      # with the parse error, so a deterministic rejection is diagnosable.
      def rejected_output_document(bytes, result:, route_receipt:, attempt_id:)
        raw = bytes.to_s.b
        truncated = raw.bytesize > MAX_REJECTED_OUTPUT_BYTES
        text = raw.byteslice(0, MAX_REJECTED_OUTPUT_BYTES).force_encoding(Encoding::UTF_8).scrub
        role = route_receipt.to_h.transform_keys(&:to_s)["role"]
        diagnostic = result.to_h.transform_keys(&:to_s)["diagnostic"]
        note = truncated ? "first #{MAX_REJECTED_OUTPUT_BYTES} of #{raw.bytesize} bytes" : "#{raw.bytesize} bytes"
        Hive::SecretPatterns.redact(<<~MD)
          # Rejected plan review output (#{role}, attempt #{attempt_id})

          Parser error: #{diagnostic}

          The reviewer finished, but Hive's result parser refused its output,
          so the attempt counted as a retryable failure. The output below is
          redacted (#{note}).

          ````json
          #{text}
          ````
        MD
      end

      def sanitize(value)
        case value
        when Hash
          value.to_h { |key, child| [ key.to_s, sanitize(child) ] }
        when Array then value.map { |child| sanitize(child) }
        when String then Hive::SecretPatterns.redact(value)
        when Symbol then value.to_s
        else value
        end
      end

      def canonical_json(value)
        "#{Hive::CanonicalJSON.generate(value)}\n"
      end
    end
  end
end
