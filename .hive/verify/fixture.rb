require "hive/config"
require "hive/git_ops"
require "hive/runtime_control_plane/installation"
require "hive/stages"
require "hive/task_meta"
require "hive/task_journal"
require_relative "plan_review_fixture"

class HiveVerification
  class Fixture
    PROJECT = "fixture-repo"
    SLUG = "verify-brainstorm-lifecycle-261128-cafe"

    def initialize(workspace)
      @workspace = workspace
      @repo = File.join(workspace, PROJECT)
      @hive_home = File.join(workspace, "hive-home")
    end

    def environment
      { "HIVE_HOME" => @hive_home, "HIVE_VERIFY_PROJECT" => PROJECT, "HIVE_VERIFY_TASK_SLUG" => SLUG,
        "HIVE_VERIFY_PLAN_SLUG" => PlanReviewFixture::SLUG, "HIVE_VERIFY_FIXTURE_REPO" => @repo }
    end

    def writable_paths = [ @hive_home, @repo ]

    def seed!(env)
      # All library registration and Git calls inherit a private environment in
      # this short-lived process. No install, setup or service command runs.
      return if File.directory?(@workspace)
      Dir.mkdir(@workspace, 0o700)
      pid = fork do
        ENV.replace(env)
        begin
          bootstrap!
        rescue StandardError => error
          warn error.message
          exit! 1
        end
        exit! 0
      end
      raise "fixture bootstrap failed" unless Process.waitpid2(pid).last.success?
    end

    private

    def bootstrap!
      FileUtils.mkdir_p(writable_paths, mode: 0o700)
      git = ->(*args) do
        out, status = Open3.capture2e("git", "-C", @repo, *args)
        raise "fixture git #{args.first} failed: #{out[0, 512]}" unless status.success?
      end
      git.call("init", "--quiet", "-b", "main")
      git.call("config", "user.name", "Hive Verification")
      git.call("config", "user.email", "verify@hive.local")
      File.write(File.join(@repo, ".gitignore"), "/.hive-state/\n")
      git.call("add", ".gitignore")
      git.call("commit", "-qm", "Initialize verification fixture")
      ops = Hive::GitOps.new(@repo)
      ops.hive_state_init
      state = ops.hive_state_path
      File.write(File.join(state, "config.yml"), "default_branch: main\n")
      folder = File.join(state, "stages", "2-brainstorm", SLUG)
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, "idea.md"), "# Verify the persisted brainstorm answer\n")
      File.write(File.join(folder, "brainstorm.md"), <<~MD)
        # Brainstorm

        ## Round 1

        ### Q1. Which result should survive a restart?

        ### A1.

        <!-- WAITING -->
      MD
      Hive::TaskMeta.write(folder, id: 1, slug: SLUG, display_name: "Verify brainstorm lifecycle", workflow: "coding")
      Hive::TaskJournal::Writer.new(task_folder: folder).append(
        event_type: "legacy_baseline", task: { id: 1, slug: SLUG }, workflow: "coding", stage: "2-brainstorm",
        attempt_id: "legacy", task_generation: 0, reason: "Seed the waiting verification task", payload: {}
      )
      Hive::Config.register_project(name: PROJECT, path: @repo, repository_identity: nil)
      Hive::RuntimeControlPlane::Installation.setup(state_home: @hive_home)
      Hive::Config.sync_runtime_projects!
      PlanReviewFixture.new.seed!(state, @repo)
      git.call("-C", state, "add", "config.yml", "stages")
      git.call("-C", state, "commit", "-qm", "Seed the brainstorm and plan review journeys")
    end
  end
end
