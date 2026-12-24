require "hive/plan_review/orchestrator"
require "hive/task"

class HiveVerification
  # Two independent gates keep the review waiting after the journey's one
  # operator action. Only seed-time review and triage use this local adapter.
  class PlanReviewFixture
    SLUG = "verify-decline-sidecar-261224-cafe"
    PLAN = <<~MD.freeze
      # Plan for SQLite quiesce
      Record sidecar state while read-only connections remain open.
      The operator must choose the report retention period.
      <!-- WAITING -->
    MD
    CHOICES = [
      [ "Require absent WAL sidecars", 2, "Wait for WAL and SHM files to disappear.", "Keep readers connected." ],
      [ "Choose report retention", 3, "Keep the report for seven days.", "Keep the report for thirty days." ]
    ].freeze

    def seed!(state, repo)
      folder = File.join(state, "stages", "3-plan", SLUG)
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, "idea.md"), "# Quiesce a SQLite database with active readers\n")
      File.write(File.join(folder, "plan.md"), PLAN)
      Hive::TaskMeta.write(folder, id: 2, slug: SLUG, display_name: "Verify a declined plan finding", workflow: "coding")
      Hive::TaskJournal::Writer.new(task_folder: folder).append(
        event_type: "legacy_baseline", task: { id: 2, slug: SLUG }, workflow: "coding", stage: "3-plan",
        attempt_id: "legacy", task_generation: 0, reason: "Seed the plan review journey", payload: {}
      )
      cfg = Hive::Config.load(repo)
      review = Hive::PlanReview::Orchestrator.new(
        task: Hive::Task.new(folder), cfg:, planner_identity: { "family" => "fixture-planner" },
        adapter: self, route_resolver: method(:resolve_route)
      ).advance!
      unless review.record.state == "awaiting_decision" && review.summary.dig("finding_counts", "open_gated") == 2
        raise "fixture review did not publish two open gates"
      end
    end

    def call(request)
      Hive::PlanReview::Adapters::Base::Result.new(
        outcome: "success",
        coverage: request.required_coverage.map { |name| { "name" => name, "required" => true, "status" => "completed" } },
        findings: request.kind == "primary" ? findings : [],
        decision_assessments: request.kind == "decision_triage" ? assessments(request.pending_findings) : []
      )
    end

    private

    def resolve_route(role:, planner_identity:)
      reviewer = { "provider" => "fixture", "model" => "offline", "family" => "fixture-reviewer", "route" => "offline", "effort" => "low" }
      Hive::PlanReview::RouteResolver.resolve(
        role:, planner_identity:, candidates: [ reviewer ],
        probe: ->(candidate) { { "status" => "present", "actual" => candidate } }
      )
    end

    def findings
      CHOICES.map do |title, line, recommendation, _alternative|
        anchor = PLAN.lines(chomp: true).fetch(line - 1)
        Hive::PlanReview::Finding.new(
          "source" => "fixture", "classification" => "gated_auto", "risk" => "medium",
          "lifecycle" => "open", "display_order" => line, "title" => title, "description" => recommendation,
          "evidence" => { "path" => "plan.md", "start_line" => line, "end_line" => line,
                          "anchor_digest" => Digest::SHA256.hexdigest(anchor), "excerpt" => anchor }
        )
      end
    end

    def assessments(pending)
      pending.map do |finding|
        title, line, recommendation, alternative = CHOICES.find { |row| row.first == finding.fetch("title") }
        { "sources" => [ finding.fetch("fingerprint") ], "classification" => "gated_auto", "title" => title,
          "disposition" => recommendation, "rationale" => "The operator owns this choice.",
          "boundary" => { "requirement" => PLAN.lines(chomp: true).fetch(line - 1), "change" => recommendation,
                          "alternatives" => [ recommendation, alternative ] } }
      end
    end
  end
end
