require "open3"
require "fileutils"
require "shellwords"
require "digest"
require "hive/agent_limit"
require "hive/artifact_firewall"
require "hive/stages/review/unrun_high"
require "hive/output_pulse"
require "hive/project_command_environment"
require "hive/agent_profiles"
require "hive/claude_launcher"
require "hive/reviewers/synthetic_task"
require "hive/stages/base"
require "hive/stages/review/limit_fallback"

module Hive
  module Stages
    module Review
      # CI-fix loop for the 6-review stage.
      #
      # Runs the project's local CI command (review.ci.command) and, on
      # failure, spawns a fix agent with the captured failure log so the
      # agent can read the error, edit the offending files, commit, and
      # let the loop re-run CI. Loops up to review.ci.max_attempts.
      # After the cap, returns :stale; the U9 runner writes
      # reviews/ci-blocked.md with the final failure log and sets
      # REVIEW_CI_STALE — reviewers do NOT run on red CI per the plan's
      # hard-block contract.
      #
      # Hive does NOT know what the project's CI does. The user owns the
      # `bin/ci` (or `bin/rails test`, or `npm run check`, or whatever)
      # contract; hive shells out and parses exit code + last-N lines of
      # combined stdout+stderr. ANSI color codes are stripped before
      # tailing so the agent sees plain text. This keeps hive
      # ecosystem-agnostic while letting projects pick their own
      # tooling.
      module CiFix
        Result = Data.define(:status, :attempts, :last_output, :error_message, :limit_text)
        # Agent label on hosted-check limit errors; distinguishes a hosted CI
        # account wall from the CI-fix agent's own provider limit.
        HOSTED_CI_LIMIT_AGENT = "hosted-ci".freeze

        def self.hosted_limit?(error_message)
          error_message.to_s.start_with?(Hive::AgentLimit.error_message("", agent: HOSTED_CI_LIMIT_AGENT))
        end

        # ANSI escape sequence regex — matches CSI sequences (ESC [ ... letter)
        # which cover colors, cursor movement, text styling. Some CI
        # tools (rspec, jest, cargo) emit these by default even when
        # stdout isn't a TTY.
        ANSI_RE = /\e\[[0-9;]*[a-zA-Z]/

        DEFAULT_TAIL_LINES = 200
        DEFAULT_MAX_LOG_BYTES = 256 * 1024 # 256 KB hard cap on captured output
        PROTECTED_FILES = Hive::ArtifactFirewall::ORCHESTRATOR_OWNED

        module_function

        def run!(cfg:, ctx:, started_at: nil, max_wall_clock_sec: nil,
                 command: nil, command_runner: nil, no_repair: false)
          command ||= cfg.dig("review", "ci", "command")
          if command.nil? || command.to_s.strip.empty?
            return Result.new(
              status: :skipped,
              attempts: 0,
              last_output: nil,
              error_message: nil,
              limit_text: nil
            )
          end

          max_attempts = cfg.dig("review", "ci", "max_attempts") || 3
          tail_lines = cfg.dig("review", "ci", "tail_lines") || DEFAULT_TAIL_LINES
          max_bytes = cfg.dig("review", "ci", "max_log_bytes") || DEFAULT_MAX_LOG_BYTES
          # Per-attempt timeout for the CI subprocess itself. Reuses the
          # same review_ci budget that gates fix-agent spawns; a single
          # knob covers both halves of the loop. Default 600s matches
          # Config::DEFAULTS.timeout_sec.review_ci.
          timeout_sec = cfg.dig("timeout_sec", "review_ci") || 600
          # Optional idle-output deadline (same split as patrol's
          # timeout_sec.patrol_idle): the wall clock above is the runaway
          # backstop, while a CI child that prints nothing for this long is
          # treated as wedged and killed immediately. Unset disables.
          idle_timeout_sec = cfg.dig("timeout_sec", "review_ci_idle")

          attempts = 0
          last_output = nil

          loop do
            # DP2: enforce the runner's wall-clock cap between attempts so
            # a slow CI command can't blow the per-task budget. Skip the
            # check on attempt 1 — at least one CI invocation is always
            # allowed once we've decided to enter the loop.
            if attempts.positive? && started_at && max_wall_clock_sec &&
               (Time.now - started_at) >= max_wall_clock_sec
              return Result.new(
                status: :stale,
                attempts: attempts,
                last_output: last_output,
                error_message: "wall_clock_exceeded",
                limit_text: nil
              )
            end

            attempts += 1
            run_result = if command_runner
              command_runner.call(max_bytes: max_bytes, timeout_sec: timeout_sec)
            else
              run_ci_once(
                command, ctx.worktree_path, max_bytes, timeout_sec,
                idle_timeout_sec: idle_timeout_sec
              )
            end
            if run_result.is_a?(CommandError)
              # A timed-out or idle-killed run keeps what it printed so the
              # operator can see where it stalled.
              if run_result.output && !run_result.output.empty?
                run_result = CommandError.new(
                  run_result.reason, clean_output(run_result.output, tail_lines)
                )
              end
              return run_result.to_result(attempts: attempts)
            end

            output = clean_output(run_result.combined, tail_lines)
            last_output = output

            # exit_code can be nil when the subprocess was killed by a
            # signal (e.g., SIGPIPE after the reader hit max_bytes and
            # closed the pipe). Treat nil as non-zero so the loop falls
            # through to the :stale / fix-agent path; only a clean
            # exit-0 counts as :green.
            return Result.new(
              status: :green,
              attempts: attempts,
              last_output: output,
              error_message: nil,
              limit_text: nil
            ) if run_result.exit_code && run_result.exit_code.zero?

            # Hosted check runners can report account, billing, or quota
            # walls in their diagnostics. Those cannot be repaired by code,
            # so return the existing typed limit result before spending an
            # agent attempt. Local CI output is deliberately excluded: test
            # suites can legitimately exercise and print limit-like strings.
            if command_runner && Hive::AgentLimit.limit_reached?(output)
              return Result.new(
                status: :error,
                attempts: attempts,
                last_output: output,
                error_message: Hive::AgentLimit.error_message(output, agent: HOSTED_CI_LIMIT_AGENT),
                limit_text: output
              )
            end

            if no_repair || attempts >= max_attempts
              return Result.new(
                status: :stale,
                attempts: attempts,
                last_output: output,
                error_message: nil,
                limit_text: nil
              )
            end

            fix_identity = Hive::Stages::Base.implementation_stage_identity(
              synthetic_task(ctx), cfg, "review.ci"
            )
            custody_manifest = Hive::ArtifactFirewall::Manifest.new(
              root: ctx.task_folder,
              protected_anchors: PROTECTED_FILES + UnrunHigh.anchors(ctx),
              permitted_writable_roots: [ ctx.task_folder, ctx.worktree_path ]
            )
            agent_custody = Hive::ArtifactFirewall::AgentCustody.new(custody_manifest)
            spawn_result = spawn_fix_agent(
              cfg: cfg,
              ctx: ctx,
              command: command,
              attempt: attempts,
              max_attempts: max_attempts,
              captured_output: output,
              identity: fix_identity,
              agent_custody: agent_custody
            )
            custody_failure = custody_failure_result(agent_custody.report, spawn_result, attempts, output)
            return custody_failure if custody_failure

            Hive::Stages::Base.record_deferred_agent_observation(
              synthetic_task(ctx), cfg, "review.ci", spawn_result
            )

            decision = spawn_result[:status] != :ok &&
                       limit_fallback_decision(cfg, fix_identity, spawn_result)
            if decision
              fallback_result = run_limit_fallback(
                cfg: cfg, ctx: ctx, command: command, attempt: attempts,
                max_attempts: max_attempts, captured_output: output, decision: decision
              )
              return fallback_result if fallback_result.is_a?(Result)

              # A failed substitute keeps the primary's limit result so the
              # gate is marked limits_reached exactly as without it.
              spawn_result = fallback_result if fallback_result[:status] == :ok
            end

            if spawn_result[:status] != :ok
              return Result.new(
                status: :error,
                attempts: attempts,
                last_output: output,
                error_message: spawn_result[:error_message] || "fix agent failed (#{spawn_result[:status]})",
                limit_text: spawn_result[:limit_text]
              )
            end

            if git_worktree?(ctx.worktree_path) && worktree_dirty?(ctx.worktree_path)
              return Result.new(
                status: :error,
                attempts: attempts,
                last_output: output,
                error_message: "ci fix agent left uncommitted worktree changes",
                limit_text: nil
              )
            end
          end
        end

        # Strip ANSI color codes and trailing whitespace, then take the
        # last `tail_lines` lines. Most agent prompts have a token
        # budget; sending megabytes of CI log fails the spawn.
        def clean_output(raw, tail_lines)
          text = raw.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?")
          stripped = text.gsub(ANSI_RE, "")
          lines = stripped.lines
          return stripped if lines.size <= tail_lines

          tail = lines.last(tail_lines).join
          truncated_count = lines.size - tail_lines
          "[... #{truncated_count} earlier lines truncated; showing last #{tail_lines} ...]\n#{tail}"
        end

        # Run the CI command once with a per-attempt timeout, streaming
        # combined stdout+stderr through a pipe and capping at max_bytes
        # *during* the read so a runaway CI command can't OOM the host.
        # On timeout the subprocess group is TERM'd then KILL'd (same
        # pattern as Hive::Agent#spawn_and_wait) and a CommandError is
        # returned so the caller's :error path covers it. When
        # idle_timeout_sec is positive, a child that produces no output for
        # that long is killed the same way — the wall clock stays the
        # runaway backstop while the idle deadline fails wedges fast.
        def run_ci_once(command, cwd, max_bytes, timeout_sec, idle_timeout_sec: nil)
          # Always exec directly — no `sh -c` indirection. A String
          # command is shellword-split (so `bin/ci --flag` works as
          # YAML); an Array is exec'd as-is (so paths with spaces or
          # injected args are safe). Direct exec means a missing
          # binary raises ENOENT cleanly instead of returning shell's
          # exit-127, letting the caller distinguish "binary doesn't
          # exist" from "CI ran but failed."
          cmd = command.is_a?(Array) ? command : Shellwords.split(command.to_s)
          return CommandError.new("CI command is empty after parsing") if cmd.empty?

          begin
            pipe_r, pipe_w = IO.pipe
            # The project's CI must resolve its own Ruby toolchain, never the
            # load path Hive's attempt worker inherited for itself.
            pid = Process.spawn(
              Hive::ProjectCommandEnvironment.overrides, *cmd,
              chdir: cwd, pgroup: true, out: pipe_w, err: pipe_w
            )
            pipe_w.close
          rescue Errno::ENOENT, Errno::EACCES => e
            pipe_r&.close unless pipe_r&.closed?
            pipe_w&.close unless pipe_w&.closed?
            return CommandError.new(
              "CI command not runnable: #{cmd.first.inspect} " \
              "(#{e.class.name.split('::').last}: #{e.message})"
            )
          rescue StandardError => e
            pipe_r&.close unless pipe_r&.closed?
            pipe_w&.close unless pipe_w&.closed?
            return CommandError.new("CI command failed to launch: #{e.message}")
          end

          idle = idle_timeout_sec.to_f
          idle = nil unless idle.positive?
          pulse = idle ? Hive::OutputPulse.new : nil
          # Reader keeps draining the pipe so the producer doesn't block
          # or die with SIGPIPE, but appends only up to max_bytes into
          # the captured buffer. Once the cap is hit we read-and-drop
          # remaining bytes — bound memory, clean subprocess exit. The
          # downstream consumer tail-truncates by line count in
          # clean_output. The buffer is shared (under a mutex) so a
          # timeout that kills the reader still has the output so far.
          buf = +""
          buf_lock = Mutex.new
          captured = lambda do
            text = buf_lock.synchronize { buf.dup }
            text.force_encoding(Encoding::UTF_8)
            text.scrub("?")
          end
          reader = Thread.new do
            capped = false
            loop do
              chunk = pipe_r.read_nonblock(4096, exception: false)
              if chunk == :wait_readable
                IO.select([ pipe_r ], nil, nil, 0.1)
                next
              end
              break if chunk.nil?

              # Even capped-and-dropped bytes are proof of life for the
              # idle-output deadline.
              pulse&.touch

              next if capped

              buf_lock.synchronize do
                remaining = max_bytes - buf.bytesize
                if remaining <= 0
                  capped = true
                else
                  buf << (chunk.bytesize > remaining ? chunk.byteslice(0, remaining) : chunk)
                end
              end
            end
          rescue EOFError, IOError
            nil
          ensure
            pipe_r.close unless pipe_r.closed?
          end

          pgid = begin
            Process.getpgid(pid)
          rescue Errno::ESRCH
            pid
          end

          deadline = Time.now + timeout_sec
          status = nil
          loop do
            if Time.now > deadline
              kill_process_group(pgid, pid)
              reader.join(2)
              reader.kill if reader.alive?
              return CommandError.new("CI command timed out after #{timeout_sec}s", captured.call)
            end
            if pulse && pulse.idle_for >= idle
              kill_process_group(pgid, pid)
              reader.join(2)
              reader.kill if reader.alive?
              return CommandError.new(
                "CI command produced no output for #{idle_timeout_sec}s (idle-output timeout)",
                captured.call
              )
            end
            _, status = Process.wait2(pid, Process::WNOHANG)
            break if status

            sleep 0.1
          end
          reader.join(2)
          reader.kill if reader.alive?

          Run.new(captured.call, status.exitstatus) # invalid UTF-8 scrubbed
        end

        # TERM the process group, give it 3s to drain, then KILL.
        # Mirrors Hive::Agent#sleep_grace_then_kill so a hung CI
        # subprocess can't survive the timeout window.
        def kill_process_group(pgid, pid)
          begin
            Process.kill("TERM", -pgid)
          rescue Errno::ESRCH, Errno::EPERM
            nil
          end
          grace_deadline = Time.now + 3
          until Time.now >= grace_deadline
            reaped =
              begin
                Process.wait(pid, Process::WNOHANG)
              rescue Errno::ECHILD
                pid
              end
            return if reaped

            sleep 0.1
          end
          begin
            Process.kill("KILL", -pgid)
          rescue Errno::ESRCH, Errno::EPERM
            nil
          end
          begin
            Process.wait(pid)
          rescue Errno::ECHILD
            nil
          end
        end

        Run = Struct.new(:combined, :exit_code)

        # Wrap a launch failure as a Result :error directly so the
        # caller doesn't have to distinguish "command exited non-zero"
        # from "command couldn't even start."
        # +output+ is what a killed run printed before its timeout (nil
        # when the command never started).
        CommandError = Struct.new(:reason, :output) do
          def to_result(attempts: 0)
            CiFix::Result.new(
              status: :error,
              attempts: attempts,
              last_output: output,
              error_message: reason,
              limit_text: nil
            )
          end
        end

        def git_worktree?(path)
          _out, _err, status = Open3.capture3("git", "-C", path, "rev-parse", "--is-inside-work-tree")
          status.success?
        end

        def worktree_dirty?(path)
          out, _err, status = Open3.capture3("git", "-C", path, "status", "--porcelain")
          status.success? && !out.empty?
        end

        # A custody failure Result for a CI-fix spawn, or nil when custody
        # was invoked and clean (or the agent itself failed first).
        def custody_failure_result(custody_report, spawn_result, attempts, output)
          if !custody_report && spawn_result[:status] == :ok
            return Result.new(
              status: :error, attempts: attempts, last_output: output,
              error_message: "ci fix agent custody was not invoked",
              limit_text: nil
            )
          end
          return nil unless custody_report&.tampered?

          Result.new(
            status: :error,
            attempts: attempts,
            last_output: output,
            error_message: "ci fix agent modified protected files: " \
                           "#{custody_report.tampered_labels.join(', ')}; " \
                           "restored=#{custody_report.restored?}" \
                           "#{": #{custody_report.restore_diagnostic}" if custody_report.restore_diagnostic}",
            limit_text: nil
          )
        end

        # See Review::LimitFallback. The CI-fix provider pinned in the task's
        # implementation identity for its current input generation is
        # bypassed (not re-pinned, not observed) for the one substitute run.
        def limit_fallback_decision(cfg, identity, spawn_result)
          return nil unless Hive::Stages::Review::LimitFallback.settings(cfg)

          primary = identity&.provider || cfg.dig("review", "ci", "agent") || "claude"
          decision = Hive::Stages::Review::LimitFallback.decide(
            cfg, phase: "ci", primary: primary,
            limit_text: spawn_result[:limit_text], error_message: spawn_result[:error_message]
          )
          if decision && identity
            Hive::Stages::Review::LimitFallback.log(
              "ci: bypassing #{identity.provider} pinned for the task's current input generation " \
              "for this one #{decision.fallback} run; the pin is unchanged"
            )
          end
          decision
        end

        # Run the substitute CI-fix agent once. Returns a terminal Result on
        # a custody failure, else the substitute's spawn result hash.
        def run_limit_fallback(cfg:, ctx:, command:, attempt:, max_attempts:, captured_output:, decision:)
          agent_custody = Hive::ArtifactFirewall::AgentCustody.new(
            Hive::ArtifactFirewall::Manifest.new(
              root: ctx.task_folder,
              protected_anchors: PROTECTED_FILES + UnrunHigh.anchors(ctx),
              permitted_writable_roots: [ ctx.task_folder, ctx.worktree_path ]
            )
          )
          spawn_result = spawn_fix_agent(
            cfg: cfg, ctx: ctx, command: command, attempt: attempt,
            max_attempts: max_attempts, captured_output: captured_output,
            agent_custody: agent_custody, limit_fallback: decision
          )
          custody_failure = custody_failure_result(agent_custody.report, spawn_result, attempt, captured_output)
          return custody_failure if custody_failure

          Hive::Stages::Review::LimitFallback.record!(
            task_folder: ctx.task_folder, pass: ctx.pass, decision: decision,
            outcome: fallback_outcome(spawn_result),
            error: spawn_result[:error_message]
          )
          spawn_result
        end

        def fallback_outcome(spawn_result)
          Hive::Stages::Review::LimitFallback.outcome(
            ok: spawn_result[:status] == :ok,
            limit_text: spawn_result[:limit_text], error_message: spawn_result[:error_message]
          )
        end

        def spawn_fix_agent(cfg:, ctx:, command:, attempt:, max_attempts:, captured_output:,
                            identity: nil, agent_custody: nil, limit_fallback: nil)
          task = synthetic_task(ctx)
          identity ||= Hive::Stages::Base.implementation_stage_identity(task, cfg, "review.ci") unless limit_fallback
          profile_name = limit_fallback&.fallback || identity&.provider || cfg.dig("review", "ci", "agent") || "claude"
          profile = Hive::AgentProfiles.lookup(profile_name, cfg: cfg)

          template = cfg.dig("review", "ci", "prompt_template") || "ci_fix_prompt.md.erb"
          template_path = Hive::Stages::Base.resolve_template_path(
            template,
            hive_state_dir: Hive::Stages::Base.hive_state_dir_for_task_folder(ctx.task_folder)
          )
          tag = Hive::Stages::Base.user_supplied_tag

          prompt = Hive::Stages::Base.render_resolved_path(
            template_path,
            Hive::Stages::Base::TemplateBindings.new(
              project_name: File.basename(ctx.worktree_path),
              worktree_path: ctx.worktree_path,
              task_folder: ctx.task_folder,
              task_slug: File.basename(ctx.task_folder),
              command: Array(command).join(" "),
              attempt: attempt,
              max_attempts: max_attempts,
              captured_output: captured_output,
              user_supplied_tag: tag
            )
          )

          scope = Hive::Stages::Base.stage_permission_scope(
            cfg, "review.ci", task, profile,
            default_allowed_tools: Hive::ClaudeLauncher::IMPLEMENTER_ALLOWED_TOOLS
          )
          kwargs = {
            prompt: prompt,
            add_dirs: scope.fetch(:add_dirs),
            cwd: ctx.worktree_path,
            max_budget_usd: Hive::Stages::Base.stage_budget_usd(cfg, "review_ci", profile, default: 25),
            timeout_sec: cfg.dig("timeout_sec", "review_ci") || 600,
            log_label: "review-ci-fix-attempt#{format('%02d', attempt)}" \
                       "#{"-fallback-#{limit_fallback.fallback}" if limit_fallback}",
            profile: profile,
            implementation_stage: (limit_fallback ? nil : "review.ci"),
            mcp_scope: "review.ci",
            agent_custody: agent_custody,
            **Hive::Stages::Base.tool_scope_kwargs(scope),
            status_mode: :exit_code_only,
            **Hive::Stages::Base.implementation_launch_arguments(identity, profile)
          }
          if Hive::AgentSupport.supports?(profile, :Launch)
            Hive::Stages::Base.spawn_claude!(task, cfg, **kwargs)
          else
            Hive::Stages::Base.spawn_agent(
              task, **kwargs, cfg: cfg,
              defer_implementation_observation: true
            )
          end
        end

        def synthetic_task(ctx)
          Hive::Reviewers.synthetic_task_for(ctx)
        end
      end
    end
  end
end
