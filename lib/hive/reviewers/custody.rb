require "fileutils"
require "hive/artifact_firewall"
require "hive/markers"
require "hive/stages/review/unrun_high"

module Hive
  module Reviewers
    # Reviewers sharing a task folder share its original anchors until the
    # last overlapping spawn exits. No member can use output from a window
    # that observed a violation. The lock is held only for custody bookkeeping.
    module Custody
      class Tampered < StandardError; end

      Window = Struct.new(:manifest, :snapshot, :active, :condition, :outputs, :report, :error)
      @windows = {}
      @mutex = Mutex.new

      # These adapters guard each individual provider attempt, before parsing
      # or publishing it. The stage wraps all other implementations of run!.
      module PerAttempt
        def run!(deadline: nil)
          run_guarded_attempts(deadline: deadline)
        end
      end

      module_function

      def call(ctx, outputs:, phase: :reviewers)
        unless ctx&.respond_to?(:task_folder) && ctx.task_folder
          raise Hive::ArtifactFirewall::CaptureError, "reviewer custody requires a task folder"
        end
        root = File.realpath(ctx.task_folder)
        reviews = File.join(root, "reviews")
        FileUtils.mkdir_p(reviews)
        if File.realpath(reviews) != reviews
          raise Hive::ArtifactFirewall::CaptureError, "reviews directory must be inside the task folder"
        end
        output_manifest = Hive::ArtifactFirewall::Manifest.new(root: root, protected_anchors: outputs.compact.uniq)
        output_manifest.protected_anchors.each_value do |path|
          parent = File.realpath(File.dirname(path))
          unless parent == reviews || parent.start_with?(reviews + File::SEPARATOR)
            raise Hive::ArtifactFirewall::CaptureError, "reviewer output must be inside the reviews directory"
          end
        end
        window = @mutex.synchronize do
          output_snapshot = Hive::ArtifactFirewall.capture(output_manifest)
          current = @windows[root] ||= new_window(root, ctx)
          current.outputs << [ output_manifest, output_snapshot ]
          current.active += 1
          current
        end
        begin
          yield
        ensure
          finish(root, window, phase, ctx.pass)
          raise window.error if window.error
          raise Tampered, window.report.diagnostic if window.report
        end
      end

      def new_window(root, ctx)
        manifest = Hive::ArtifactFirewall::Manifest.new(
          root: root, protected_anchors: Hive::ArtifactFirewall::ORCHESTRATOR_OWNED + Hive::Stages::Review::UnrunHigh.anchors(ctx)
        )
        Window.new(manifest, Hive::ArtifactFirewall.capture(manifest), 0, ConditionVariable.new, [])
      end
      private_class_method :new_window

      def finish(root, window, phase, pass)
        @mutex.synchronize do
          begin
            report = Hive::ArtifactFirewall.validate_and_restore(window.manifest, window.snapshot)
            window.report = report if report.tampered?
          rescue Hive::ArtifactFirewall::Error => error
            window.error ||= error
          end

          window.active -= 1
          if window.active.positive?
            window.condition.wait(@mutex) until window.active.zero?
          else
            begin
              reject_outputs!(root, window, phase, pass) if window.report || window.error
            rescue StandardError => error
              window.error ||= error
            ensure
              @windows.delete(root)
              window.condition.broadcast
            end
          end
        end
      end

      def reject_outputs!(root, window, phase, pass)
        # Restore in reverse order when two callers used the same output.
        # The earliest preimage owns the final bytes (or initial absence).
        window.outputs.reverse_each do |manifest, snapshot|
          discarded = Hive::ArtifactFirewall.validate_and_restore(manifest, snapshot)
          unless discarded.valid? || discarded.restored?
            window.error ||= Tampered.new("could not restore reviewer output: #{discarded.diagnostic}")
          end
        end
        reason = phase == :browser ? "browser_tampered" : "reviewer_tampered"
        Hive::Markers.set(File.join(root, "task.md"), :review_error, phase: phase, pass: pass,
                          reason: reason, files: window.report&.tampered_labels&.join(","),
                          restored: window.report&.restored? || false)
      end
      private_class_method :reject_outputs!
      private_class_method :finish
    end
  end
end
