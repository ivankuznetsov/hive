require "hive/config"
require "hive/git_ops"
require "hive/runtime_control_plane/installation"
require "hive/stages"
require "hive/task_meta"
require "hive/task_journal"
require "hive/worktree"

class HiveVerification
  class Fixture
    PROJECT = "fixture-repo"
    REPOSITORY = "github.com/verify/fixture-repo"
    SLUG = "verify-brainstorm-lifecycle-261128-cafe"
    PUBLICATION_NETWORK_SLUG = "verify-publication-network-261206-cafe"
    PUBLICATION_RATE_LIMIT_SLUG = "verify-publication-rate-limit-261206-cafe"

    def initialize(workspace)
      @workspace = workspace
      @repo = File.join(workspace, PROJECT)
      @hive_home = File.join(workspace, "hive-home")
      @worktrees_root = File.join(workspace, "#{PROJECT}.worktrees")
    end

    def environment
      {
        "HIVE_HOME" => @hive_home,
        "HIVE_VERIFY_PROJECT" => PROJECT,
        "HIVE_VERIFY_TASK_SLUG" => SLUG,
        "HIVE_VERIFY_FIXTURE_REPO" => @repo,
        "HIVE_VERIFY_PUBLICATION_NETWORK_SLUG" => PUBLICATION_NETWORK_SLUG,
        "HIVE_VERIFY_PUBLICATION_RATE_LIMIT_SLUG" => PUBLICATION_RATE_LIMIT_SLUG
      }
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
      git = lambda do |*args|
        out, status = Open3.capture2e("git", "-C", @repo, *args)
        raise "fixture git #{args.first} failed: #{out[0, 512]}" unless status.success?
        out
      end
      git.call("init", "--quiet", "-b", "main")
      git.call("config", "user.name", "Hive Verification")
      git.call("config", "user.email", "verify@hive.local")
      File.write(File.join(@repo, ".gitignore"), "/.hive-state/\n")
      git.call("add", ".gitignore")
      git.call("commit", "-qm", "Initialize verification fixture")
      base_oid = git.call("rev-parse", "HEAD").strip
      ops = Hive::GitOps.new(@repo)
      ops.hive_state_init
      state = ops.hive_state_path
      File.write(File.join(state, "config.yml"), "default_branch: main\nworktree_root: #{@worktrees_root}\n")
      seed_brainstorm_task!(state)
      seed_publication_task!(
        state, id: 2, slug: PUBLICATION_NETWORK_SLUG, pr_number: 42,
        title: "Verify GitHub transport error guidance", base_oid:
      )
      seed_publication_task!(
        state, id: 3, slug: PUBLICATION_RATE_LIMIT_SLUG, pr_number: 43,
        title: "Verify publication rate limit label", base_oid:
      )
      git.call("-C", state, "add", "config.yml", "stages")
      git.call("-C", state, "commit", "-qm", "Seed verification tasks")
      Hive::Config.register_project(name: PROJECT, path: @repo, repository_identity: REPOSITORY)
      Hive::RuntimeControlPlane::Installation.setup(state_home: @hive_home)
      Hive::Config.sync_runtime_projects!
    end

    def seed_brainstorm_task!(state)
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
    end

    def seed_publication_task!(state, id:, slug:, pr_number:, title:, base_oid:)
      folder = File.join(state, "stages", "6-review", slug)
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, "idea.md"), "# #{title}\n")
      File.write(File.join(folder, "task.md"), "# #{title}\n\n<!-- REVIEW_COMPLETE pass=1 -->\n")
      File.write(File.join(folder, "pr.md"), <<~MD)
        ---
        pr_url: https://#{REPOSITORY}/pull/#{pr_number}
        pr_number: #{pr_number}
        title: #{title}
        ---
        # #{title}
      MD
      worktree = Hive::Worktree.new(@repo, slug, worktree_root: @worktrees_root)
      worktree.create_exact!(slug, base_sha: base_oid)
      worktree.write_pointer!(folder, slug, base_branch: "main", base_oid: base_oid, repository: REPOSITORY)
      Hive::TaskMeta.write(folder, id: id, slug: slug, display_name: title, workflow: "coding")
      Hive::TaskJournal::Writer.new(task_folder: folder).append(
        event_type: "legacy_baseline", task: { id: id, slug: slug }, workflow: "coding", stage: "6-review",
        attempt_id: "legacy", task_generation: 0, reason: "Seed the publication verification task", payload: {}
      )
    end
  end
end
