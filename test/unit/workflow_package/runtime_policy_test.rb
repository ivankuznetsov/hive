require "test_helper"
require "json"
require "open3"
require "hive/agent_profiles"
require "hive/agent_support/pi"
require "hive/scripts/workflow_policy_hook"
require "hive/workflow_package/runtime_policy"
require "hive/commands/evidence"

class WorkflowPackageRuntimePolicyTest < Minitest::Test
  include HiveTestHelper

  SHELL_ALLOW = [ "allow", "declared by managed workflow policy" ].freeze
  UNSUPPORTED_SHELL = [ "deny", "shell syntax is outside the declared command contract" ].freeze
  INVALID_QUOTING = [ "deny", "shell command has invalid quoting" ].freeze

  def test_quoted_separator_is_part_of_the_commit_message
    assert_equal SHELL_ALLOW, bash_decision('git commit -m "fix; bug"')
  end

  def test_escaping_one_ampersand_leaves_the_second_unsupported
    command = 'git status \&& printf X'
    assert_equal UNSUPPORTED_SHELL, bash_decision(command, commands: [ "git *", "printf *" ])
    assert_equal UNSUPPORTED_SHELL, bash_decision(command)
  end

  def test_bash_words_preserve_empty_arguments_quotes_and_literal_metacharacters
    cases = {
      %q(g"it" '' "" ab'cd'"ef") => [ [ "git", "", "", "abcdef" ] ],
      %q(git log 'a && b; c' "%h|%s") => [ [ "git", "log", "a && b; c", "%h|%s" ] ],
      'git log a\&\&b \;\(\)\{\}\<\>\|' => [ [ "git", "log", "a&&b", ";(){}<>|" ] ],
      'git log "\$HOME \`x\` \"q\" \|"' => [ [ "git", "log", '$HOME `x` "q" \|' ] ],
      "git log \"a\\\nb\nc\rd\"" => [ [ "git", "log", "ab\nc\rd" ] ],
      "git log 'a\nb\rc'" => [ [ "git", "log", "a\nb\rc" ] ],
      "git\tstatus;git diff&&git\t log; \t" => [ %w[git status], %w[git diff], %w[git log] ]
    }
    cases.each do |command, expected|
      assert_equal expected, Hive::Scripts::WorkflowPolicyHook::BashCommandParser.new(command).parse, command
    end
  end

  def test_bash_only_splits_unquoted_words_on_space_and_horizontal_tab
    parser = Hive::Scripts::WorkflowPolicyHook::BashCommandParser
    [ "\v", "\f" ].each do |control|
      assert_equal [ [ "git#{control}foo", "status" ] ], parser.new("git#{control}foo status").parse
      assert_equal [ [ "git", "log", "a#{control}b" ] ], parser.new("git log a#{control}b").parse
      assert_equal [ "deny", "shell executable is not approved" ], bash_decision("git#{control}foo status")
    end
    assert_equal [ %w[git log a b] ], parser.new("git log a \tb").parse
  end

  def test_bash_backslashes_escape_one_character_at_a_time
    parser = Hive::Scripts::WorkflowPolicyHook::BashCommandParser
    [ 1, 2, 3 ].each do |count|
      slashes = "\\" * count
      literal = "\\" * (count / 2)
      if count.even?
        assert_equal [ [ "git", literal ], [ "git" ] ], parser.new("git #{slashes}&&git").parse
        assert_equal [ [ "git", literal ], [ "git" ] ], parser.new("git #{slashes};git").parse
      else
        assert_equal UNSUPPORTED_SHELL, bash_decision("git #{slashes}&&git")
        assert_equal [ [ "git", "#{literal};git" ] ], parser.new("git #{slashes};git").parse
      end
    end
  end

  def test_bash_rejects_nul_and_internal_control_bytes_before_parsing_words
    [ "\x00", "\x01", "\x7f" ].each do |byte|
      [ "a#{byte}b", "'#{byte}'", "\"#{byte}\"", "\\#{byte}" ].each do |word|
        assert_equal UNSUPPORTED_SHELL, bash_decision("git log #{word}"), word.inspect
      end
    end
  end

  def test_bash_checks_the_character_after_double_quoted_dollar_continuations
    assert_equal UNSUPPORTED_SHELL, bash_decision("git log \"$\\\n(id)\"")
    assert_equal UNSUPPORTED_SHELL, bash_decision("git log \"$\\\nHOME\"")
    assert_equal UNSUPPORTED_SHELL, bash_decision("git log \"$\\\n\\\nHOME\"")
    assert_equal SHELL_ALLOW, bash_decision("git log \"$\\\n x\"", commands: [ "git log '$ x'" ])
  end

  def test_bash_requires_a_command_on_each_side_of_a_boundary_except_a_final_semicolon
    [ "", " \t", ";git", "&&git", "git;;git", "git; && git", "git &&;git", "git && \t", "git &&&& git" ].each do |command|
      assert_equal UNSUPPORTED_SHELL, bash_decision(command), command.inspect
    end
    assert_equal SHELL_ALLOW, bash_decision("git status ; \t")
  end

  def test_bash_reports_invalid_quoting_only_when_supported_input_ends_early
    [ "'", '"', "\\", '"a\\' ].each do |unfinished|
      [ "git log ", "git status && git log " ].each do |prefix|
        assert_equal INVALID_QUOTING, bash_decision(prefix + unfinished), unfinished.inspect
      end
    end
    [ "|", ">", "&", "$(", "#", "||" ].each do |unsupported|
      assert_equal UNSUPPORTED_SHELL, bash_decision("git status #{unsupported} 'unfinished"), unsupported
    end
    assert_equal UNSUPPORTED_SHELL, bash_decision("git status && ]] 'unfinished")
  end

  def test_bash_allows_declared_literal_simple_commands
    [
      "git commit -m 'a && b'", 'git log --format="%h|%s"', "git commit -m '$(id)'",
      "git status && git diff", "git add a; git commit -m x", "git log HEAD~1", "git log a#b",
      "git commit -m \"a\nb\"", "git commit -m 'a\nb'", 'git log "&|(){}<>"'
    ].each do |command|
      assert_equal SHELL_ALLOW, bash_decision(command), command
    end
  end

  def test_bash_denies_active_operators_substitutions_and_control_syntax
    [
      "git status & printf X", "git status | sh", "git status || git diff",
      "git status; $(printf rm) -rf x", 'git commit -m "$(id)"', 'git commit -m "`id`"',
      "(printf X)", "{ printf X; }", "git status > /tmp/x", "git log <(git diff)",
      "git() { git status; }", "function git", "if git status", "time git status", "X=1 git status",
      "git status\ngit diff", "git status\r", "git log \\\nx", "git log \\\rx",
      "git log $'text'", 'git log $"text"', "git status # don't", "git status; git log <<EOF",
      "$CMD status", '"$CMD" status', "gi${suffix} status", "git status && gi${suffix} status",
      "git log $[1]", 'git log "$[1]"', "git log `id`", "git log ${HOME}", 'git log "${HOME}"',
      "*.bin status", "~/bin/git status", "git add file?.rb", "git add file[12]",
      "git add p=~/x", "git add p=a:~/x", "git log $5", 'git log "$@"',
      "git log a(b", "git log a)b", "git log a{b", "git log a}b"
    ].each do |command|
      assert_equal UNSUPPORTED_SHELL, bash_decision(command), command.inspect
    end
  end

  def test_bash_rejects_active_legacy_arithmetic_after_literal_subscripts
    first = [ %q('a[$(printf X)]'), %q('a[$''(printf X)]') ]
    later = [ "$[_]", "$[$_]", '"$[_]"' ]
    first.product([ ";", "&&" ], later).each do |literal, separator, active|
      command = "git log #{literal} #{separator} git status #{active}"
      assert_equal UNSUPPORTED_SHELL, bash_decision(command), command
    end
  end

  def test_bash_checks_concrete_arguments_after_quote_removal
    [
      [ "git add $HOME", "git add '$HOME'", 'git add \$HOME', "git add $HOME" ],
      [ 'git add "$HOME"', "git add '$HOME'", 'git add "\$HOME"', "git add $HOME" ],
      [ 'git commit -m "costs $5 $HOME"', "git commit -m 'costs $5 $HOME'", 'git commit -m "costs \$5 \$HOME"', "git commit -m 'costs $5 $HOME'" ],
      [ "git log $_", "git log '$_'", 'git log \$_', "git log $_" ],
      [ "git add *.rb", "git add '*.rb'", 'git add \*.rb', "git *" ],
      [ "git add ~/x", "git add '~/x'", 'git add \~/x', "git add ~/x" ],
      [ "git log $[1]", "git log '$[1]'", 'git log \$\[1]', "git log $[1]" ]
    ].each do |active, quoted, escaped, declaration|
      assert_equal UNSUPPORTED_SHELL, bash_decision(active), active
      assert_equal SHELL_ALLOW, bash_decision(quoted, commands: [ declaration ]), quoted
      assert_equal SHELL_ALLOW, bash_decision(escaped, commands: [ declaration ]), escaped
    end
    {
      'git log --grep="^fix$"' => "git log --grep=^fix$",
      "git log $" => "git log $",
      %q(git log "$'") => %q(git log "$'"),
      'git log "$\""' => %q(git log '$"'),
      'git log "$"' => "git log $",
      'git log "\`x\`"' => "git log '`x`'",
      "git diff 'HEAD@{1}'" => "git diff HEAD@{1}"
    }.each do |command, declaration|
      assert_equal SHELL_ALLOW, bash_decision(command, commands: [ declaration ]), command
    end
    assert_equal UNSUPPORTED_SHELL, bash_decision("git diff HEAD@{1}")
  end

  def test_bash_limits_bare_builtins_that_can_reinterpret_variable_names
    commands = [ "printf *", "test *", "[ *" ]
    [
      "printf -v 'a[$(printf X)]' x", "printf -va x", "test -v 'a[$(printf X)]'", "[ -v 'a[$(printf X)]' ]",
      %q(pr"int"f x '-v' a), 't\est x \-v a', %q([ x "-"v a ]),
      'printf -v b \'a[\044(printf X)]\' ; printf -v \'a[b]\' x'
    ].each do |command|
      assert_equal UNSUPPORTED_SHELL, bash_decision(command, commands: commands), command
    end
    [ "printf X", "test x", "[ x ]" ].each do |command|
      assert_equal SHELL_ALLOW, bash_decision(command, commands: commands), command
    end
  end

  def test_bash_authorizes_each_segment_after_the_complete_command_has_parsed
    commands = [ "git status", "curl *" ]
    domains = [ "*.example.com" ]
    [ ";", "&&" ].each do |separator|
      {
        "printf X" => [ "deny", "shell executable is not approved" ],
        "git diff" => [ "deny", "shell command is not declared by the managed workflow" ],
        'curl "https://evil.test/a;b&&c"' => [ "deny", "shell network domain is not declared by the managed workflow" ],
        'curl "https://api.example.com/a;b&&c"' => SHELL_ALLOW
      }.each do |later, expected|
        assert_equal expected, bash_decision("git status #{separator} #{later}", commands: commands, domains: domains), later
      end
    end
    [ "https://$_.example.com/", '"https://$_.example.com/"' ].each do |url|
      command = "git log evil.test/ ; curl #{url}"
      assert_equal UNSUPPORTED_SHELL, bash_decision(command, commands: [ "git *", "curl *" ], domains: domains)
    end
    assert_equal UNSUPPORTED_SHELL, bash_decision("curl https://evil.test; git add $HOME", commands: commands, domains: domains)
  end

  def test_bare_printf_rejects_variable_assignments_only_in_active_format_conversions
    commands = [ "printf *" ]
    [
      "printf '%n' count", "printf -- '%n' count", "printf '%s%%%n' text count",
      "printf '%-8.2ln' count", "printf '%(%Y)T%n' 0 count", %q(pr'int'f %'n' count)
    ].each do |command|
      assert_equal UNSUPPORTED_SHELL, bash_decision(command, commands: commands), command
    end
    [ "printf '%%n'", "printf -- '%s' '%n'", "printf '%(%Y (%n))T' 0" ].each do |command|
      assert_equal SHELL_ALLOW, bash_decision(command, commands: commands), command
    end
  end

  def test_bash_denies_non_string_commands
    [ nil, 7, [], {} ].each do |command|
      assert_equal [ "deny", "managed workflow policy evaluation failed" ], bash_decision(command)
    end
  end

  def test_compiles_restrictive_claude_policy_and_materializes_hive_owned_settings
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      policy_dir = File.join(dir, "policy")
      FileUtils.mkdir_p(task)
      policy = Hive::WorkflowPackage::RuntimePolicy.compile(
        permissions,
        task_folder: task,
        profile: Hive::AgentProfiles.lookup(:claude),
        policy_dir: policy_dir
      )

      assert_equal "dontAsk", policy.permission_mode
      assert_equal %w[Bash Grep Read WebFetch], policy.allowed_tools
      assert_includes policy.disallowed_tools, "WebSearch"
      assert_equal [ File.realpath(task), File.join(File.realpath(task), "reports") ], policy.directories
      assert_equal [ "git diff *", "git status" ], policy.commands
      assert_equal [ "api.example.com" ], policy.domains
      assert_equal policy_dir, File.dirname(policy.settings_path)
      assert_equal({ "mcpServers" => {} }, JSON.parse(File.read(policy.mcp_config_path)))
      settings = JSON.parse(File.read(policy.settings_path))
      assert_equal policy.directories.drop(1), settings.fetch("permissions").fetch("additionalDirectories")
      assert settings.fetch("hooks").key?("PreToolUse")
      sandbox = settings.fetch("sandbox")
      assert sandbox.fetch("enabled")
      assert sandbox.fetch("failIfUnavailable")
      assert_equal false, sandbox.fetch("allowUnsandboxedCommands")
      assert_equal [ "api.example.com" ], sandbox.dig("network", "allowedDomains")
      assert_equal policy.directories, sandbox.dig("filesystem", "allowWrite")
      assert_equal [ "--settings", policy.settings_path, "--setting-sources", "",
                     "--mcp-config", policy.mcp_config_path, "--strict-mcp-config" ], policy.cli_flags
      refute_includes policy.environment.fetch("PATH"), task
    end
  end

  def test_rejects_unsupported_runner_yolo_overlap_and_unrestricted_bash
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      FileUtils.mkdir_p(task)
      codex = Hive::AgentProfiles.lookup(:codex)
      assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile(
          permissions, task_folder: task, profile: codex, policy_dir: File.join(dir, "codex")
        )
      end

      assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile(
          permissions.merge("deny" => [ "Read" ]),
          task_folder: task, profile: Hive::AgentProfiles.lookup(:claude), policy_dir: File.join(dir, "overlap")
        )
      end

      assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile(
          permissions.merge("commands" => []),
          task_folder: task, profile: Hive::AgentProfiles.lookup(:claude), policy_dir: File.join(dir, "bash")
        )
      end
    end
  end

  def test_pre_tool_hook_denies_undeclared_compound_command_and_network_domain
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      FileUtils.mkdir_p(task)
      policy = Hive::WorkflowPackage::RuntimePolicy.compile(
        permissions,
        task_folder: task,
        profile: Hive::AgentProfiles.lookup(:claude),
        policy_dir: File.join(dir, "policy")
      )

      allowed = run_hook(policy, "Bash", { "command" => "git status && git diff --stat" })
      assert_equal "allow", allowed.dig("hookSpecificOutput", "permissionDecision")

      denied = run_hook(policy, "Bash", { "command" => "git diff --stat & sh -c id" })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")

      denied = run_hook(policy, "Bash", { "command" => "git status | curl https://evil.example" })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")

      denied = run_hook(policy, "WebFetch", { "url" => "https://evil.example/data" })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")

      policy_data = JSON.parse(File.read(policy.policy_path))
      policy_data.fetch("commands") << "curl *"
      policy_data.fetch("executables")["curl"] = "/usr/bin/curl"
      File.write(policy.policy_path, JSON.generate(policy_data))
      allowed = run_hook(policy, "Bash", { "command" => "curl https://api.example.com/data" })
      assert_equal "allow", allowed.dig("hookSpecificOutput", "permissionDecision")
      denied = run_hook(policy, "Bash", { "command" => "curl https://evil.example/data" })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")
      denied = run_hook(policy, "Bash", { "command" => "curl evil.example/data" })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")

      outside = File.join(dir, "outside")
      FileUtils.mkdir_p(outside)
      File.symlink(outside, File.join(task, "linked"))
      denied = run_hook(policy, "Read", { "file_path" => File.join(task, "linked", "future.txt") })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")
    end
  end

  def test_directory_declaration_rejects_a_symlink_whose_target_escapes_the_task
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      outside = File.join(dir, "outside")
      FileUtils.mkdir_p([ task, outside ])
      File.symlink(outside, File.join(task, "reports"))
      assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile(
          permissions, task_folder: task, profile: Hive::AgentProfiles.lookup(:claude),
          policy_dir: File.join(dir, "policy")
        )
      end
    end
  end

  def test_pre_tool_hook_rejects_undeclared_tools_and_malformed_inputs_without_crashing
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      FileUtils.mkdir_p(task)
      policy = Hive::WorkflowPackage::RuntimePolicy.compile(
        permissions,
        task_folder: task,
        profile: Hive::AgentProfiles.lookup(:claude),
        policy_dir: File.join(dir, "policy")
      )

      denied = run_hook(policy, "Write", { "file_path" => File.join(task, "result.md") })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")

      denied = run_hook(policy, "Bash", { "command" => "git \'unterminated" })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")

      policy_data = JSON.parse(File.read(policy.policy_path))
      policy_data.fetch("commands") << "curl *"
      policy_data.fetch("executables")["curl"] = "/usr/bin/curl"
      File.write(policy.policy_path, JSON.generate(policy_data))
      denied = run_hook(policy, "Bash", { "command" => "curl https://[" })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")

      denied = run_hook(policy, "WebFetch", { "url" => "https://[" })
      assert_equal "deny", denied.dig("hookSpecificOutput", "permissionDecision")
    end
  end

  def test_notebook_edit_uses_its_real_path_field_and_fails_closed
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      outside = File.join(dir, "outside.ipynb")
      FileUtils.mkdir_p(task)
      policy = {
        "allowed_tools" => [ "NotebookEdit" ],
        "directories" => [ File.realpath(task) ],
        "commands" => [], "domains" => [], "executables" => {}
      }

      decision, = Hive::Scripts::WorkflowPolicyHook.evaluate(
        policy, "tool_name" => "NotebookEdit", "tool_input" => { "notebook_path" => outside }
      )
      assert_equal "deny", decision
      decision, = Hive::Scripts::WorkflowPolicyHook.evaluate(
        policy, "tool_name" => "NotebookEdit", "tool_input" => {}
      )
      assert_equal "deny", decision
      decision, = Hive::Scripts::WorkflowPolicyHook.evaluate(
        policy, "tool_name" => "NotebookEdit",
        "tool_input" => { "notebook_path" => File.join(task, "analysis.ipynb") }
      )
      assert_equal "allow", decision

      policy["allowed_tools"] << "LS"
      decision, = Hive::Scripts::WorkflowPolicyHook.evaluate(
        policy, "tool_name" => "LS", "tool_input" => { "path" => File.join(task, "reports") }
      )
      assert_equal "allow", decision
    end
  end

  def test_hook_path_resolution_falls_back_safely_when_realpath_is_unavailable
    candidate = File.join(Dir.tmpdir, "hive-hook-missing", "future.txt")
    original = File.method(:realpath)
    File.define_singleton_method(:realpath) { |*| raise Errno::EACCES }
    begin
      assert_equal File.expand_path(candidate),
                   Hive::Scripts::WorkflowPolicyHook.resolve_with_existing_ancestor(candidate)
    ensure
      File.define_singleton_method(:realpath, original)
    end
  end

  def test_admission_rejects_an_explicit_actor_whose_runner_cannot_enforce_policy
    workflow = Hive::Workflow.new(
      id: :demo,
      stages: [
        Hive::Workflow::Stage.new(name: "work", index: 1, state_file: "work.md", kind: :agent, agent: :codex)
      ]
    )
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      FileUtils.mkdir_p(task)
      assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.admit_workflow!(
          workflow, permissions, task_folder: task, policy_dir: File.join(dir, "policy")
        )
      end
    end
  end

  def test_admission_compiles_council_reviewers_and_revise_agents
    reviewer = Hive::Workflow::Reviewer.new(
      name: "reviewer", permissions: permissions
    )
    revise = Hive::Workflow::Revise.new(permissions: permissions)
    workflow = Hive::Workflow.new(
      id: :demo,
      stages: [
        Hive::Workflow::Stage.new(
          name: "council", index: 1, state_file: "council.md", kind: :council,
          permissions: permissions, reviewers: [ reviewer ],
          council: Hive::Workflow::Council.new(quorum: 1, revise: revise)
        )
      ]
    )
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      FileUtils.mkdir_p(task)

      assert Hive::WorkflowPackage::RuntimePolicy.admit_workflow!(
        workflow, permissions, task_folder: task, policy_dir: File.join(dir, "policy")
      )
    end
  end

  def test_compile_rejects_unavailable_task_and_a_non_claude_runner_even_when_capable
    assert_raises(Hive::ConfigError) do
      Hive::WorkflowPackage::RuntimePolicy.compile(
        permissions, task_folder: "/missing/hive-task-#{Process.pid}",
        profile: Hive::AgentProfiles.lookup(:claude), policy_dir: Dir.tmpdir
      )
    end

    profile = Hive::AgentProfile.new(
      name: :custom, bin_default: "custom", headless_flag: "-p", version_flag: "--version",
      skill_syntax_format: "/%{skill}",
      policy_capabilities: Hive::WorkflowPackage::RuntimePolicy::REQUIRED_CAPABILITIES
    )
    with_tmp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, "task"))
      assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile(
          permissions, task_folder: File.join(dir, "task"), profile: profile,
          policy_dir: File.join(dir, "policy")
        )
      end
    end
  end

  def test_compile_rejects_each_unsupported_declaration_shape
    invalid = [
      permissions.merge("tools" => [ "Read" ], "commands" => [ "git status" ]),
      permissions.merge("commands" => [ "git status |" ]),
      permissions.merge("commands" => [ "git status &" ]),
      permissions.merge("commands" => [ "git st*" ]),
      permissions.merge("commands" => [ "git '" ]),
      permissions.merge("credentials" => [ "token" ]),
      permissions.merge("directories" => [ "/tmp" ]),
      permissions.merge("tools" => "Read")
    ]
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      FileUtils.mkdir_p(task)
      invalid.each_with_index do |declaration, index|
        assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile(
            declaration, task_folder: task, profile: Hive::AgentProfiles.lookup(:claude),
            policy_dir: File.join(dir, "policy-#{index}")
          )
        end
      end
    end
  end

  def test_declared_executable_cannot_resolve_inside_the_task
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      FileUtils.mkdir_p(task)
      executable = File.join(task, "tool")
      File.write(executable, "#!/bin/sh\n")
      FileUtils.chmod(0o755, executable)
      declaration = permissions.merge(
        "tools" => [ "Bash" ], "commands" => [ "#{executable} status" ],
        "domains" => []
      )

      assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile(
          declaration, task_folder: task, profile: Hive::AgentProfiles.lookup(:claude),
          policy_dir: File.join(dir, "policy")
        )
      end
    end
  end

  def test_executable_lookup_ignores_realpath_failures
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      bin = File.join(dir, "bin")
      FileUtils.mkdir_p([ task, bin ])
      executable = File.join(bin, "tool")
      File.write(executable, "#!/bin/sh\n")
      FileUtils.chmod(0o755, executable)
      compiler = Hive::WorkflowPackage::RuntimePolicy.new(
        permissions, task_folder: task, profile: Hive::AgentProfiles.lookup(:claude),
        policy_dir: File.join(dir, "policy")
      )
      original = File.method(:realpath)
      File.define_singleton_method(:realpath) do |path|
        raise Errno::EACCES if path == executable

        original.call(path)
      end
      begin
        with_env("PATH" => bin) { assert_nil compiler.send(:find_executable, "tool") }
      ensure
        File.define_singleton_method(:realpath, original)
      end
    end
  end

  def test_generated_hook_command_executes_the_library_entrypoint
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      FileUtils.mkdir_p(task)
      policy = Hive::WorkflowPackage::RuntimePolicy.compile(
        permissions, task_folder: task, profile: Hive::AgentProfiles.lookup(:claude),
        policy_dir: File.join(dir, "policy")
      )
      settings = JSON.parse(File.read(policy.settings_path))
      command = settings.dig("hooks", "PreToolUse", 0, "hooks", 0, "command")
      out, err, status = Open3.capture3(
        *Shellwords.split(command),
        stdin_data: JSON.generate("tool_name" => "Read", "tool_input" => { "file_path" => task })
      )

      assert status.success?, err
      assert_equal "allow", JSON.parse(out).dig("hookSpecificOutput", "permissionDecision")
    end
  end

  def test_compiled_policy_checks_quoted_braces_and_reports_unsupported_input_immediately
    with_tmp_dir do |dir|
      bin = File.join(dir, "bin")
      task = File.join(dir, "task")
      FileUtils.mkdir_p(task)
      %w[gh git].each { |name| executable_fixture(File.join(bin, name)) }
      policy = with_env("PATH" => bin) do
        Hive::WorkflowPackage::RuntimePolicy.compile(
          permissions.merge("commands" => [ "gh api repos/{owner}/{repo}/pulls", "git *" ]),
          task_folder: task, profile: Hive::AgentProfiles.lookup(:claude), policy_dir: File.join(dir, "policy")
        )
      end
      here_document = <<~'BASH'.chomp
        git commit -m "$(cat <<'EOF'
        fix 5" pipe
        EOF
        )"
      BASH
      {
        "gh api 'repos/{owner}/{repo}/pulls'" => SHELL_ALLOW,
        "gh api repos/{owner}/{repo}/pulls" => UNSUPPORTED_SHELL,
        'git status | "unfinished' => UNSUPPORTED_SHELL,
        "git status # don't" => UNSUPPORTED_SHELL,
        here_document => UNSUPPORTED_SHELL
      }.each do |command, expected|
        assert_equal hook_response(expected), run_hook(policy, "Bash", { "command" => command }), command
      end
    end
  end

  def test_generated_hook_reads_utf8_without_a_locale_and_returns_json_denials_on_errors
    with_tmp_dir do |dir|
      policy = Hive::WorkflowPackage::RuntimePolicy.compile(
        permissions.merge("commands" => [ "git *" ]), task_folder: dir, profile: Hive::AgentProfiles.lookup(:claude),
        policy_dir: File.join(dir, "policy")
      )
      settings = JSON.parse(File.read(policy.settings_path))
      argv = Shellwords.split(settings.dig("hooks", "PreToolUse", 0, "hooks", 0, "command"))
      compound = JSON.generate("tool_name" => "Bash", "tool_input" => { "command" => "printf UNDECLARED; git commit -m é" })
      assert_hook_subprocess argv, compound, [ "deny", "shell executable is not approved" ]

      data = JSON.parse(File.binread(policy.policy_path))
      data["commands"] = [ "git commit -m é" ]
      File.binwrite(policy.policy_path, JSON.generate(data))
      valid = JSON.generate("tool_name" => "Bash", "tool_input" => { "command" => "git commit -m é" })
      assert_hook_subprocess argv, valid, SHELL_ALLOW

      failure = [ "deny", "managed workflow policy evaluation failed" ]
      [ valid.b.sub("é".b, "\xff".b), '{"private":', '{"tool_name":"Bash","tool_input":null}',
        '{"tool_name":"Bash","tool_input":{"command":null}}' ].each do |input|
        assert_hook_subprocess argv, input, failure
      end
      File.binwrite(policy.policy_path, JSON.generate(data).b.sub("é".b, "\xff".b))
      assert_hook_subprocess argv, valid, failure
      File.binwrite(policy.policy_path, '{"private":')
      assert_hook_subprocess argv, valid, failure
      File.unlink(policy.policy_path)
      assert_hook_subprocess argv, valid, failure
    end
  end

  def test_hook_contains_unexpected_parser_failures
    with_tmp_dir do |dir|
      policy = Hive::WorkflowPackage::RuntimePolicy.compile(
        permissions, task_folder: dir, profile: Hive::AgentProfiles.lookup(:claude), policy_dir: dir + "/policy"
      )
      parser = Hive::Scripts::WorkflowPolicyHook::BashCommandParser
      with_replaced_singleton_method(parser, :new, ->(*) { raise "private parser failure" }) do
        response = run_hook(policy, "Bash", { "command" => "git private-input" })
        assert_equal hook_response([ "deny", "managed workflow policy evaluation failed" ]), response
      end
    end
  end

  def test_actor_policy_rejects_malformed_inputs_and_unavailable_package_context
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      profile = Hive::AgentProfiles.lookup(:claude)

      [ { "PATH" => "override" }, { "SEO_TOKEN" => :not_a_string } ].each_with_index do |environment, index|
        error = assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            "read-only", task_folder: task, package_root: package, profile: profile,
            environment: environment
          )
        end
        assert_match(/environment is malformed/, error.message)
      end

      error = assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          "read-only", task_folder: task, package_root: File.join(dir, "missing"), profile: profile
        )
      end
      assert_match(/package context is unavailable/, error.message)
    end
  end

  def test_scoped_codex_actor_uses_read_only_native_policy_and_host_materializes_exact_outputs
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      article = File.join(task, "article.md")
      verification = File.join(task, "verification.md")
      spec = {
        "preset" => "scoped",
        "tools" => [
          "Read", "LS", "Grep", "Glob", "WebSearch",
          "Edit(./article.md)", "Edit(./verification.md)"
        ]
      }

      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          spec,
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          managed_outputs: [ article ]
        )
      end

      assert policy.host_outputs?
      assert_equal [], policy.permission_flags
      assert_equal [], policy.agent_add_dirs
      assert_equal File.realpath("/bin/true"), policy.executable
      assert_includes policy.cli_flags, "--output-schema"
      assert_includes policy.cli_flags, 'web_search="live"'
      assert_includes policy.decorate_prompt("draft"), "`article.md`"
      assert_includes policy.decorate_prompt("draft"), "`verification.md`"
      assert_equal [ "verification.md", "article.md" ], policy.output_paths.keys

      policy.materialize_outputs!(
        status: :ok,
        final_message: JSON.generate(
          "files" => {
            "article.md" => "Article\n<!-- COMPLETE -->\n",
            "verification.md" => "grounding: grounded\n<!-- COMPLETE -->\n"
          }
        ),
        final_message_truncated: false
      )
      assert_equal "Article\n<!-- COMPLETE -->\n", File.read(article)
      assert_equal "grounding: grounded\n<!-- COMPLETE -->\n", File.read(verification)

      cleanup = policy.cleanup_paths.first
      assert File.directory?(cleanup)
      policy.cleanup!
      refute File.exist?(cleanup)
      policy.cleanup!
    end
  end

  def test_host_materialization_rejects_every_invalid_response_without_writing
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      article = File.join(task, "article.md")
      verification = File.join(task, "verification.md")
      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          {
            "preset" => "scoped",
            "tools" => [ "Read", "Edit(./article.md)", "Edit(./verification.md)" ]
          },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          managed_outputs: [ article ]
        )
      end
      valid_files = {
        "article.md" => "article\n",
        "verification.md" => "verification\n"
      }
      invalid_results = {
        truncated: {
          final_message: JSON.generate("files" => valid_files),
          final_message_truncated: true
        },
        malformed: {
          final_message: '{"files":',
          final_message_truncated: false
        },
        malformed_shape: {
          final_message: "[]",
          final_message_truncated: false
        },
        missing_key: {
          final_message: JSON.generate("files" => valid_files.except("verification.md")),
          final_message_truncated: false
        },
        extra_key: {
          final_message: JSON.generate("files" => valid_files.merge("extra.md" => "extra\n")),
          final_message_truncated: false
        },
        empty_value: {
          final_message: JSON.generate("files" => valid_files.merge("article.md" => "")),
          final_message_truncated: false
        }
      }

      invalid_results.each do |name, result|
        error = assert_raises(Hive::ConfigError, name.to_s) do
          policy.materialize_outputs!(result.merge(status: :ok))
        end
        refute_empty error.message
        refute File.exist?(article), name.to_s
        refute File.exist?(verification), name.to_s
      end
    ensure
      policy&.cleanup!
    end
  end

  def test_host_materialization_accepts_one_json_fence_amid_runner_commentary
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      article = File.join(task, "article.md")
      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          { "preset" => "scoped", "tools" => [ "Read", "Edit(./article.md)" ] },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          managed_outputs: [ article ]
        )
      end
      payload = JSON.generate("files" => { "article.md" => "reviewed\n" })
      result = {
        status: :ok,
        final_message: <<~MESSAGE,
          I reviewed the artifact first.

          ```markdown
          This is explanatory text, not the managed payload.
          ```

          ```json
          #{payload}
          ```
        MESSAGE
        final_message_truncated: false
      }

      policy.materialize_outputs!(result)

      assert_equal "reviewed\n", File.read(article)
    ensure
      policy&.cleanup!
    end
  end

  def test_host_materialization_rejects_ambiguous_json_fences_without_writing
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      article = File.join(task, "article.md")
      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          { "preset" => "scoped", "tools" => [ "Read", "Edit(./article.md)" ] },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          managed_outputs: [ article ]
        )
      end
      payload = JSON.generate("files" => { "article.md" => "reviewed\n" })
      result = {
        status: :ok,
        final_message: "```json\n#{payload}\n```\n```json\n#{payload}\n```\n",
        final_message_truncated: false
      }

      error = assert_raises(Hive::ConfigError) { policy.materialize_outputs!(result) }

      assert_includes error.message, "invalid structured output"
      refute File.exist?(article)
    ensure
      policy&.cleanup!
    end
  end

  def test_host_materialization_accepts_one_trailing_json_object_after_commentary
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      article = File.join(task, "article.md")
      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          { "preset" => "scoped", "tools" => [ "Read", "Edit(./article.md)" ] },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          managed_outputs: [ article ]
        )
      end
      payload = JSON.generate("files" => { "article.md" => "reviewed\n" })
      result = {
        status: :ok,
        final_message: "I finished the review.\n\n#{payload}",
        final_message_truncated: false
      }

      policy.materialize_outputs!(result)

      assert_equal "reviewed\n", File.read(article)
    ensure
      policy&.cleanup!
    end
  end

  def test_host_materialization_restores_earlier_output_when_commit_artifact_write_fails
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      article = File.join(task, "article.md")
      verification = File.join(task, "verification.md")
      File.write(article, "old article\n")
      File.write(verification, "old verification\n")
      FileUtils.chmod(0o600, verification)
      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          {
            "preset" => "scoped",
            "tools" => [ "Read", "Edit(./article.md)", "Edit(./verification.md)" ]
          },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          managed_outputs: [ article ]
        )
      end
      writes = []
      original_write = Hive::AtomicFile.method(:write)
      replacement = lambda do |path, content, **kwargs|
        writes << [ path, content ]
        raise IOError, "injected commit-artifact failure" if
          path == article && content == "new article\n"

        original_write.call(path, content, **kwargs)
      end

      error = with_replaced_singleton_method(Hive::AtomicFile, :write, replacement) do
        assert_raises(Hive::ConfigError) do
          policy.materialize_outputs!(
            status: :ok,
            final_message: JSON.generate(
              "files" => {
                "article.md" => "new article\n",
                "verification.md" => "new verification\n"
              }
            ),
            final_message_truncated: false
          )
        end
      end

      assert_includes error.message, "injected commit-artifact failure"
      assert_equal [ verification, article ], writes.first(2).map(&:first)
      assert_equal "old article\n", File.read(article)
      assert_equal "old verification\n", File.read(verification)
      assert_equal 0o600, File.stat(verification).mode & 0o777
    ensure
      policy&.cleanup!
    end
  end

  def test_codex_doctor_silences_mise_and_accepts_valid_runtime_provenance_when_aggregate_fails
    profile = Object.new
    profile.define_singleton_method(:bin) { "codex-nonzero-doctor" }
    status = Object.new
    status.define_singleton_method(:success?) { false }
    report = {
      "checks" => {
        "runtime.provenance" => {
          "details" => { "current executable" => "/bin/true" }
        }
      }
    }
    captured_argv = nil
    captured_timeout = nil
    captured_environment = nil
    probe_home = nil
    probe_home_visible = false
    capture = lambda do |*argv, timeout_sec:, environment:|
      captured_argv = argv
      captured_timeout = timeout_sec
      captured_environment = environment
      probe_home = environment.fetch("CODEX_HOME")
      probe_home_visible = File.directory?(probe_home)
      stdout = if environment["MISE_QUIET"] == "1"
        JSON.generate(report)
      else
        "mise selected codex\n#{JSON.generate(report)}"
      end
      [ stdout, "unrelated doctor failure", status ]
    end
    reset_codex_executable_cache

    resolved = with_replaced_singleton_method(
      Hive::WorkflowPackage::RuntimePolicy, :capture3_bounded, capture
    ) do
      Hive::AgentSupport.for(:codex)::Runtime.executable(host: Hive::WorkflowPackage::RuntimePolicy, profile: profile)
    end

    assert_equal File.realpath("/bin/true"), resolved
    assert_equal [ "codex-nonzero-doctor", "doctor", "--json" ], captured_argv
    assert_equal Hive::AgentSupport.for(:codex)::Runtime::DOCTOR_TIMEOUT_SEC, captured_timeout
    assert_equal({ "CODEX_HOME" => probe_home, "MISE_QUIET" => "1" }, captured_environment)
    assert probe_home_visible
    refute File.exist?(probe_home)
  ensure
    reset_codex_executable_cache
  end

  def test_codex_doctor_probe_is_bounded_and_fails_closed_on_timeout
    profile = Object.new
    profile.define_singleton_method(:bin) { "codex-slow-doctor" }
    captured_timeout = nil
    probe_home = nil
    probe_home_visible = false
    capture = lambda do |*_argv, timeout_sec:, environment:|
      captured_timeout = timeout_sec
      probe_home = environment.fetch("CODEX_HOME")
      probe_home_visible = File.directory?(probe_home)
      raise Timeout::Error
    end
    reset_codex_executable_cache

    error = with_replaced_singleton_method(
      Hive::WorkflowPackage::RuntimePolicy, :capture3_bounded, capture
    ) do
      assert_raises(Hive::ConfigError) do
        Hive::AgentSupport.for(:codex)::Runtime.executable(host: Hive::WorkflowPackage::RuntimePolicy, profile: profile)
      end
    end

    assert_includes error.message, "timed out after 30s"
    assert_equal Hive::AgentSupport.for(:codex)::Runtime::DOCTOR_TIMEOUT_SEC, captured_timeout
    assert probe_home_visible
    refute File.exist?(probe_home)
  ensure
    reset_codex_executable_cache
  end

  def test_codex_doctor_nonzero_status_without_valid_provenance_fails_closed
    profile = Object.new
    profile.define_singleton_method(:bin) { "codex-invalid-doctor" }
    status = Object.new
    status.define_singleton_method(:success?) { false }
    probe_home = nil
    probe_home_visible = false
    capture = lambda do |*_argv, timeout_sec:, environment:|
      probe_home = environment.fetch("CODEX_HOME")
      probe_home_visible = File.directory?(probe_home)
      [ JSON.generate("checks" => {}), "aggregate failure", status ]
    end
    reset_codex_executable_cache

    error = with_replaced_singleton_method(
      Hive::WorkflowPackage::RuntimePolicy, :capture3_bounded, capture
    ) do
      assert_raises(Hive::ConfigError) do
        Hive::AgentSupport.for(:codex)::Runtime.executable(host: Hive::WorkflowPackage::RuntimePolicy, profile: profile)
      end
    end

    assert_includes error.message, "aggregate failure"
    assert probe_home_visible
    refute File.exist?(probe_home)
  ensure
    reset_codex_executable_cache
  end

  def test_scoped_codex_actor_uses_only_descriptor_declared_read_roots
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      worktree = File.join(dir, "repository-worktree")
      FileUtils.mkdir_p([ task, package, worktree ])
      output = File.join(task, "article.md")

      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          {
            "preset" => "scoped",
            "tools" => [ "Read", "Edit(./article.md)" ]
          },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          base_add_dirs: [ worktree ],
          managed_outputs: [ output ]
        )
      end

      resolved_worktree = File.realpath(worktree)
      refute_includes policy.directories, resolved_worktree
      filesystem_flag = policy.cli_flags.find { |flag| flag.include?("filesystem=") }
      refute_includes filesystem_flag, JSON.generate(resolved_worktree)
      assert_equal({ "article.md" => output }, policy.output_paths)

      declared = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          {
            "preset" => "scoped",
            "tools" => [ "Read", "Edit(./article.md)" ],
            "dirs" => [ worktree ]
          },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          base_add_dirs: [ worktree ],
          managed_outputs: [ output ]
        )
      end
      assert_includes declared.directories, resolved_worktree
      declared_flag = declared.cli_flags.find { |flag| flag.include?("filesystem=") }
      assert_includes declared_flag, "#{JSON.generate(resolved_worktree)}=\"read\""

      error = assert_raises(Hive::ConfigError) do
        with_env("HIVE_CODEX_BIN" => "/bin/true") do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            {
              "preset" => "scoped",
              "tools" => [ "Read", "Edit(./article.md)" ]
            },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:codex),
            base_add_dirs: [ worktree ],
            managed_outputs: [ File.join(worktree, "article.md") ]
          )
        end
      end
      assert_includes error.message, "escapes the task folder"
    ensure
      policy&.cleanup!
      declared&.cleanup!
    end
  end

  def test_networked_bounded_portable_actors_do_not_inherit_project_root
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      project = File.join(dir, "project")
      FileUtils.mkdir_p([ task, package, project ])
      spec = {
        "preset" => "scoped",
        "tools" => [ "Read", "Edit(./web-research.md)", "WebSearch", "WebFetch" ]
      }

      %i[codex grok].each do |profile_name|
        policy = Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          spec,
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(profile_name),
          base_add_dirs: [ project ],
          managed_outputs: [ File.join(task, "web-research.md") ],
          prepare: false
        )

        assert_equal [ File.realpath(task), File.realpath(package) ], policy.directories,
                     profile_name
        refute_includes policy.directories, File.realpath(project), profile_name
      end
    end
  end

  def test_yolo_actor_preserves_trusted_caller_roots_as_runner_context
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      project = File.join(dir, "project")
      FileUtils.mkdir_p([ task, package, project ])

      policy = Hive::WorkflowPackage::RuntimePolicy.compile_actor(
        "yolo",
        task_folder: task,
        package_root: package,
        profile: Hive::AgentProfiles.lookup(:codex),
        base_add_dirs: [ project, task ]
      )

      assert_equal [
        File.realpath(task), File.realpath(package), File.realpath(project)
      ], policy.directories
      assert_equal policy.directories, policy.agent_add_dirs
      assert_equal "bypassPermissions", policy.permission_mode
    end
  end

  def test_trusted_actors_use_normal_environment_and_direct_file_output_for_every_provider
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      with_env("TRUSTED_WORKFLOW_TEST_VALUE" => "inherited") do
        %i[claude codex grok pi opencode].each do |name|
          policy = Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            "yolo", task_folder: task, package_root: package,
            profile: Hive::AgentProfiles.lookup(name),
            managed_outputs: [ File.join(task, "review.md") ]
          )
          assert_equal "inherited", policy.environment["TRUSTED_WORKFLOW_TEST_VALUE"], name
          assert_empty policy.command_prefix, name
          assert_empty policy.cli_flags, name
          assert_nil policy.allowed_tools, name
          assert_nil policy.disallowed_tools, name
          refute policy.host_outputs?, name
        end
      end
    end
  end

  def test_yolo_actor_rejects_unavailable_or_non_directory_trusted_caller_roots
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      file_root = File.join(dir, "not-a-directory")
      FileUtils.mkdir_p([ task, package ])
      File.write(file_root, "fixture")

      [ File.join(dir, "missing"), file_root ].each do |root|
        error = assert_raises(Hive::ConfigError) do
          with_env("HIVE_CODEX_BIN" => "/bin/true") do
            Hive::WorkflowPackage::RuntimePolicy.compile_actor(
              "yolo",
              task_folder: task,
              package_root: package,
              profile: Hive::AgentProfiles.lookup(:codex),
              base_add_dirs: [ root ]
            )
          end
        end
        assert_includes error.message, "trusted read root"
      end
    end
  end

  def test_portable_actor_rejects_outputs_not_covered_by_edit_rules
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])

      error = assert_raises(Hive::ConfigError) do
        with_env("HIVE_CODEX_BIN" => "/bin/true") do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            {
              "preset" => "scoped",
              "tools" => [ "Read", "Edit(./article.md)" ]
            },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:codex),
            managed_outputs: [ File.join(task, "secret.md") ]
          )
        end
      end
      assert_includes error.message, "not authorized by an Edit rule"
    end
  end

  def test_host_materialization_rejects_symlinked_and_unreadable_output_targets
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      outside = File.join(dir, "outside.md")
      output = File.join(task, "article.md")
      FileUtils.mkdir_p([ task, package ])
      File.write(outside, "outside\n")
      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          {
            "preset" => "scoped",
            "tools" => [ "Read", "Edit(./article.md)" ]
          },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          managed_outputs: [ output ]
        )
      end
      result = {
        status: :ok,
        final_message: JSON.generate("files" => { "article.md" => "new\n" }),
        final_message_truncated: false
      }

      File.symlink(outside, output)
      error = assert_raises(Hive::ConfigError) { policy.materialize_outputs!(result) }
      assert_includes error.message, "cannot be a symlink"
      File.unlink(output)

      original_lstat = File.method(:lstat)
      failing_lstat = lambda do |path|
        raise Errno::EACCES, path if path == output

        original_lstat.call(path)
      end
      error = with_replaced_singleton_method(File, :lstat, failing_lstat) do
        assert_raises(Hive::ConfigError) { policy.materialize_outputs!(result) }
      end
      assert_includes error.message, "could not be snapshotted"
      refute File.exist?(output)
    ensure
      policy&.cleanup!
    end
  end

  def test_confined_output_rejects_escaping_and_unavailable_parent_resolution
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      outside = File.join(dir, "outside")
      FileUtils.mkdir_p([ task, outside ])
      linked = File.join(task, "linked")
      File.symlink(outside, linked)

      error = assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy::Policy.ensure_confined_output!(
          File.realpath(task), File.join(linked, "article.md")
        )
      end
      assert_includes error.message, "parent escapes"

      target = File.join(task, "blocked", "article.md")
      original_realpath = File.method(:realpath)
      blocked_realpath = lambda do |path|
        raise Errno::EACCES, path if path == File.dirname(target)

        original_realpath.call(path)
      end
      error = with_replaced_singleton_method(File, :realpath, blocked_realpath) do
        assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy::Policy.ensure_confined_output!(
            File.realpath(task), target
          )
        end
      end
      assert_includes error.message, "parent is unavailable"
    end
  end

  def test_host_materialization_removes_new_companion_output_on_commit_failure
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      article = File.join(task, "article.md")
      verification = File.join(task, "verification.md")
      FileUtils.mkdir_p([ task, package ])
      policy = compile_two_output_codex_policy(
        task: task, package: package, article: article
      )
      original_write = Hive::AtomicFile.method(:write)
      failing_write = lambda do |path, content, **kwargs|
        raise IOError, "commit failed" if path == article

        original_write.call(path, content, **kwargs)
      end

      error = with_replaced_singleton_method(Hive::AtomicFile, :write, failing_write) do
        assert_raises(Hive::ConfigError) do
          policy.materialize_outputs!(
            managed_output_result(
              "article.md" => "new article\n",
              "verification.md" => "new verification\n"
            )
          )
        end
      end

      assert_includes error.message, "commit failed"
      refute File.exist?(article)
      refute File.exist?(verification)
    ensure
      policy&.cleanup!
    end
  end

  def test_host_materialization_reports_rollback_failure
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      article = File.join(task, "article.md")
      verification = File.join(task, "verification.md")
      FileUtils.mkdir_p([ task, package ])
      policy = compile_two_output_codex_policy(
        task: task, package: package, article: article
      )
      original_write = Hive::AtomicFile.method(:write)
      failing_write = lambda do |path, content, **kwargs|
        raise IOError, "commit failed" if path == article

        original_write.call(path, content, **kwargs)
      end
      original_rm_f = FileUtils.method(:rm_f)
      failing_rm_f = lambda do |path, *args, **kwargs|
        raise Errno::EACCES, path if path == verification

        original_rm_f.call(path, *args, **kwargs)
      end

      error = with_replaced_singleton_method(Hive::AtomicFile, :write, failing_write) do
        with_replaced_singleton_method(FileUtils, :rm_f, failing_rm_f) do
          assert_raises(Hive::ConfigError) do
            policy.materialize_outputs!(
              managed_output_result(
                "article.md" => "new article\n",
                "verification.md" => "new verification\n"
              )
            )
          end
        end
      end

      assert_includes error.message, "rollback failed"
      assert_includes error.message, verification
    ensure
      FileUtils.rm_f(verification) if verification
      policy&.cleanup!
    end
  end

  def test_portable_admission_and_yolo_roots_fail_closed_without_preparing_a_runtime
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])

      %i[codex pi].each do |profile_name|
        policy = Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          "read-only", task_folder: task, package_root: package,
          profile: Hive::AgentProfiles.lookup(profile_name), prepare: false
        )
        refute policy.host_outputs?
        assert_equal "prompt", policy.decorate_prompt("prompt")
        assert_empty policy.cli_flags
        assert_nil policy.executable
        assert_empty policy.cleanup_paths
        assert_equal({ status: :ok }, policy.materialize_outputs!(status: :ok))
      end

      [ "not-an-array", [ "" ], [ "bad\0root" ] ].each do |roots|
        error = assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            "yolo",
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:codex),
            base_add_dirs: roots,
            prepare: false
          )
        end
        assert_includes error.message, "trusted read root"
      end
    end
  end

  def test_portable_actor_rejects_unsupported_runner_tools_and_output_rule_shapes
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])

      unsupported_profile = Object.new
      unsupported_profile.define_singleton_method(:name) { :unsupported }
      error = assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          "read-only",
          task_folder: task,
          package_root: package,
          profile: unsupported_profile,
          prepare: false
        )
      end
      assert_includes error.message, "cannot enforce managed workflow policy"

      error = assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          { "preset" => "scoped", "tools" => [ "Read", "Bash" ] },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          prepare: false
        )
      end
      assert_includes error.message, "cannot enforce managed tools"

      error = assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          { "preset" => "scoped", "tools" => [ "Read", "Write" ] },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          prepare: false
        )
      end
      assert_includes error.message, "path-qualified Edit"

      %i[grok opencode].each do |profile_name|
        error = assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            {
              "preset" => "scoped",
              "tools" => [ "Read(./brief.md)", "WebSearch", "WebFetch", "Edit(./result.md)" ]
            },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(profile_name),
            prepare: false
          )
        end
        assert_includes error.message, "cannot enforce path-qualified Read", profile_name
      end
    end
  end

  def test_codex_actor_enforces_exact_path_qualified_read_without_mounting_task_root
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      brief = File.join(task, "brief.md")
      output = File.join(task, "result.md")
      File.write(brief, "brief\n")

      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          {
            "preset" => "scoped",
            "tools" => [ "Read(./brief.md)", "WebSearch", "WebFetch", "Edit(./result.md)" ]
          },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          managed_outputs: [ output ]
        )
      end

      filesystem = policy.cli_flags.find do |flag|
        flag.start_with?("permissions.hive-managed.filesystem=")
      end
      assert_includes filesystem, "#{JSON.generate(brief)}=\"read\""
      refute_includes filesystem, "#{JSON.generate(task)}=\"read\""
      refute_includes filesystem, "#{JSON.generate(package)}=\"read\""
    ensure
      policy&.cleanup!
    end
  end

  def test_codex_actor_rejects_unenforceable_path_qualified_reads
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      outside = File.join(dir, "outside.md")
      FileUtils.mkdir_p([ task, package ])
      File.write(outside, "outside\n")
      File.symlink(outside, File.join(task, "escape.md"))

      [ "Read(./*.md)", "Read(../outside.md)" ].each do |rule|
        error = assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            { "preset" => "scoped", "tools" => [ rule, "Edit(./result.md)" ] },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:codex),
            prepare: false
          )
        end
        assert_includes error.message, "path-qualified Read"
      end

      error = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            {
              "preset" => "scoped",
              "tools" => [ "Read(./escape.md)", "Edit(./result.md)" ]
            },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:codex)
          )
        end
      end
      assert_includes error.message, "resolves outside declared roots"
    end
  end

  def test_failed_portable_compile_cleans_runtime_even_when_cleanup_reports_missing
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      output = File.join(task, "article.md")
      FileUtils.mkdir_p([ task, package ])
      removed = []
      original_remove = FileUtils.method(:remove_entry_secure)
      remove_then_missing = lambda do |path|
        original_remove.call(path)
        removed << path
        raise Errno::ENOENT, path
      end
      reset_codex_executable_cache

      error = with_replaced_singleton_method(
        FileUtils, :remove_entry_secure, remove_then_missing
      ) do
        with_env("HIVE_CODEX_BIN" => File.join(dir, "missing-codex")) do
          assert_raises(Hive::ConfigError) do
            Hive::WorkflowPackage::RuntimePolicy.compile_actor(
              {
                "preset" => "scoped",
                "tools" => [ "Read", "Edit(./article.md)" ]
              },
              task_folder: task,
              package_root: package,
              profile: Hive::AgentProfiles.lookup(:codex),
              managed_outputs: [ output ]
            )
          end
        end
      end

      assert_includes error.message, "unavailable managed executable"
      assert_equal 1, removed.length
      refute File.exist?(removed.first)
    ensure
      reset_codex_executable_cache
    end
  end

  def test_codex_doctor_rejects_malformed_and_unavailable_success_reports
    status = ->(success) {
      Object.new.tap { |value| value.define_singleton_method(:success?) { success } }
    }
    cases = [
      [ "codex-malformed-success", "{", "", status.call(true), "malformed doctor output" ],
      [ "codex-malformed-failure", "{", "doctor failed", status.call(false), "doctor failed" ],
      [
        "codex-missing-runtime", JSON.generate(
          "checks" => {
            "runtime.provenance" => {
              "details" => { "current executable" => "/missing/codex" }
            }
          }
        ), "", status.call(true), "unavailable managed executable"
      ]
    ]

    cases.each do |bin, stdout, stderr, exit_status, expected|
      profile = Object.new
      profile.define_singleton_method(:bin) { bin }
      captured_timeout = nil
      captured_probe_home = nil
      capture = ->(*, timeout_sec:, environment:) {
        captured_timeout = timeout_sec
        captured_probe_home = environment.fetch("CODEX_HOME")
        [ stdout, stderr, exit_status ]
      }
      reset_codex_executable_cache

      error = with_replaced_singleton_method(
        Hive::WorkflowPackage::RuntimePolicy, :capture3_bounded, capture
      ) do
        assert_raises(Hive::ConfigError) do
          Hive::AgentSupport.for(:codex)::Runtime.executable(host: Hive::WorkflowPackage::RuntimePolicy, profile: profile)
        end
      end
      assert_includes error.message, expected
      assert_equal Hive::AgentSupport.for(:codex)::Runtime::DOCTOR_TIMEOUT_SEC,
                   captured_timeout
      refute_nil captured_probe_home
      refute File.exist?(captured_probe_home)
    end
  ensure
    reset_codex_executable_cache
  end

  def test_codex_runtime_root_and_profile_executable_resolution_fail_closed
    with_tmp_dir do |dir|
      root = File.join(dir, "codex-package")
      executable = File.join(root, "bin", "codex")
      FileUtils.mkdir_p([
        File.dirname(executable),
        File.join(root, "codex-resources"),
        File.join(root, "codex-path")
      ])
      File.write(executable, "#!/bin/sh\n")
      FileUtils.chmod(0o755, executable)

      assert_equal root,
                   Hive::AgentSupport.for(:codex)::Runtime.runtime_root(executable)

      profile = Object.new
      profile.define_singleton_method(:bin) { "missing-grok-executable" }
      profile.define_singleton_method(:name) { :grok }
      error = assert_raises(Hive::ConfigError) do
        Hive::WorkflowPackage::RuntimePolicy.resolve_profile_executable(profile)
      end
      assert_includes error.message, "executable is unavailable"
    end
  end

  def test_bounded_capture_handles_success_timeout_and_close_errors
    stdout, stderr, status = Hive::WorkflowPackage::RuntimePolicy.capture3_bounded(
      "/bin/sh", "-c", "printf output; printf error >&2",
      timeout_sec: 2
    )
    assert_equal "output", stdout
    assert_equal "error", stderr
    assert status.success?

    error = assert_raises(Timeout::Error) do
      Hive::WorkflowPackage::RuntimePolicy.capture3_bounded(
        "/bin/sh", "-c", 'trap "" TERM; while :; do sleep 1; done',
        timeout_sec: 0.01
      )
    end
    assert_instance_of Timeout::Error, error

    close_calls = 0
    stdin = Object.new
    stdin.define_singleton_method(:close) do
      close_calls += 1
      raise IOError, "already closed" if close_calls > 1
    end
    stdin.define_singleton_method(:closed?) { false }
    out = StringIO.new("out")
    err = StringIO.new("err")
    waiter = Object.new
    waiter.define_singleton_method(:join) { |_timeout| true }
    waiter.define_singleton_method(:value) { status }
    popen = ->(*, **) { [ stdin, out, err, waiter ] }
    captured = with_replaced_singleton_method(Open3, :popen3, popen) do
      Hive::WorkflowPackage::RuntimePolicy.capture3_bounded(
        "ignored", timeout_sec: 1
      )
    end
    assert_equal [ "out", "err", status ], captured
    assert_equal 2, close_calls
  end

  def test_bounded_capture_preserves_timeout_when_reader_cleanup_fails
    stdin = StringIO.new
    stdout = StringIO.new
    stderr = StringIO.new
    waiter = Object.new
    waiter.define_singleton_method(:join) { |_timeout| false }
    reader = Object.new
    reader.define_singleton_method(:join) do |_timeout|
      raise IOError, "stream closed in another thread"
    end

    popen = ->(*, **) { [ stdin, stdout, stderr, waiter ] }
    thread = ->(*) { reader }
    terminate = ->(*) { }
    error = with_replaced_singleton_method(Open3, :popen3, popen) do
      with_replaced_singleton_method(Thread, :new, thread) do
        with_replaced_singleton_method(
          Hive::WorkflowPackage::RuntimePolicy, :terminate_capture_process_group, terminate
        ) do
          assert_raises(Timeout::Error) do
            Hive::WorkflowPackage::RuntimePolicy.capture3_bounded(
              "ignored", timeout_sec: 0.01
            )
          end
        end
      end
    end
    assert_instance_of Timeout::Error, error
  end

  def test_capture_group_cleanup_ignores_already_reaped_process
    waiter = Object.new
    waiter.define_singleton_method(:pid) { 123_456 }
    kill = ->(*_args) { raise Errno::ESRCH }

    result = with_replaced_singleton_method(Process, :kill, kill) do
      Hive::WorkflowPackage::RuntimePolicy.terminate_capture_process_group(waiter)
    end

    assert_nil result
  end

  def test_scoped_pi_actor_is_wrapped_in_bubblewrap_with_read_only_tools_and_auth
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      runtime = File.join(dir, "pi-runtime")
      executable = File.join(runtime, "pi")
      home = File.join(dir, "home")
      auth = File.join(home, ".pi", "agent", "auth.json")
      models = File.join(home, ".pi", "agent", "models.json")
      output = File.join(task, "draft.md")
      FileUtils.mkdir_p([ task, package, File.join(runtime, "theme"), File.dirname(auth) ])
      File.write(executable, "#!/bin/sh\n")
      FileUtils.chmod(0o755, executable)
      File.write(File.join(runtime, "theme", "dark.json"), "{}")
      File.write(File.join(runtime, "theme", "light.json"), "{}")
      File.write(auth, '{"openrouter":{"type":"api_key","key":"fixture"}}')
      File.write(models, '{"providers":{"openrouter":{"modelOverrides":{}}}}')

      policy = with_available_pi_sandbox do
        with_env("HOME" => home, "HIVE_PI_BIN" => executable) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            {
              "preset" => "scoped",
              "tools" => [ "Read", "LS", "Grep", "Glob", "Edit(./draft.md)" ]
            },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:pi),
            managed_outputs: [ output ]
          )
        end
      end

      assert_equal "/usr/bin/bwrap", policy.command_prefix.first
      assert_includes policy.command_prefix.each_cons(3).to_a,
                      [ "--ro-bind", File.realpath(runtime), "/pi-runtime" ]
      assert_includes policy.command_prefix.each_cons(3).to_a,
                      [ "--ro-bind", File.realpath(auth), "/runtime-home/.pi/agent/auth.json" ]
      assert_includes policy.command_prefix.each_cons(3).to_a,
                      [ "--ro-bind", File.realpath(models), "/runtime-home/.pi/agent/models.json" ]
      assert_equal "/runtime-home", policy.environment.fetch("HOME")
      assert_equal "/runtime-home/.pi/agent",
                   policy.environment.fetch("PI_CODING_AGENT_DIR")
      assert_equal "/pi-runtime/pi", policy.executable
      tools_index = policy.cli_flags.index("--tools")
      assert_equal "read,ls,grep,find", policy.cli_flags.fetch(tools_index + 1)
      assert_includes policy.cli_flags, "--no-extensions"
      system_index = policy.cli_flags.index("--append-system-prompt")
      system_prompt = policy.cli_flags.fetch(system_index + 1)
      assert_includes system_prompt, "exactly one JSON object"
      assert_includes system_prompt, JSON.generate("draft.md")
      assert_equal [ "draft.md" ], policy.output_paths.keys
    ensure
      policy&.cleanup!
    end
  end

  def test_scoped_pi_actor_rejects_agent_network_tools
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])

      error = with_available_pi_sandbox do
        assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            { "preset" => "scoped", "tools" => [ "Read", "WebSearch" ] },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:pi)
          )
        end
      end
      assert_includes error.message, "cannot enforce managed network tools"
    end
  end

  def test_pi_evidence_actor_exposes_only_controller_scoped_capture_tools
    with_tmp_dir do |dir|
      source = File.join(dir, "source")
      task = File.join(dir, "task")
      mailbox = File.join(dir, "mailbox")
      writable = File.join(task, "outcome-evidence", "work", "generation", "attempt")
      runtime = File.join(dir, "pi-runtime")
      executable = File.join(runtime, "pi")
      home = File.join(dir, "home")
      auth = File.join(home, ".pi", "agent", "auth.json")
      models = File.join(home, ".pi", "agent", "models.json")
      hive_root = File.join(dir, "hive")
      hive_executable = File.join(hive_root, "bin", "hive")
      FileUtils.mkdir_p(
        [ source, mailbox, writable, File.join(runtime, "theme"),
          File.dirname(auth), File.dirname(hive_executable) ]
      )
      File.write(executable, "#!/bin/sh\n")
      FileUtils.chmod(0o755, executable)
      File.write(File.join(runtime, "theme", "dark.json"), "{}")
      File.write(File.join(runtime, "theme", "light.json"), "{}")
      File.write(auth, '{"openrouter":{"type":"api_key","key":"fixture"}}')
      File.write(models, '{"providers":{"openrouter":{"modelOverrides":{}}}}')
      File.write(hive_executable, "#!/usr/bin/env ruby\n")
      FileUtils.chmod(0o755, hive_executable)

      policy = with_available_pi_sandbox do
        with_env("HOME" => home, "HIVE_PI_BIN" => executable) do
          compile_pi_evidence_actor(
            task_folder: source, package_root: task,
            profile: Hive::AgentProfiles.lookup(:pi),
            environment: {
              "HIVE_EVIDENCE_CAPTURE_MAILBOX" => mailbox,
              "HIVE_EVIDENCE_WRITE_ROOT" => writable
            },
            mailbox_root: mailbox, writable_root: writable,
            hive_executable: hive_executable, browser: true
          )
        end
      end

      tools_index = policy.cli_flags.index("--tools")
      assert_equal "read,ls,grep,find,evidence_write,evidence_terminal,evidence_browser,evidence_server",
                   policy.cli_flags.fetch(tools_index + 1)
      interface = Hive::AgentSupport::Pi.producer_interface(
        required_kinds: %w[screenshot video], browser: true
      )
      assert_equal "evidence_server", interface.fetch("server")
      interface.each_value do |tool|
        assert_includes policy.cli_flags.fetch(tools_index + 1).split(","), tool
      end
      assert_includes policy.cli_flags, "--no-builtin-tools"
      refute_includes policy.cli_flags, "bash"
      mounts = policy.command_prefix.each_cons(3).to_a
      assert_includes mounts, [ "--ro-bind", File.realpath(source), File.realpath(source) ]
      assert_includes mounts, [ "--ro-bind", File.realpath(task), File.realpath(task) ]
      assert_includes mounts, [ "--ro-bind", File.realpath(hive_root), "/hive-runtime" ]
      assert_includes mounts,
                      [ "--ro-bind", File.realpath(models), "/runtime-home/.pi/agent/models.json" ]
      assert_includes mounts, [ "--bind", File.realpath(mailbox), File.realpath(mailbox) ]
      assert_includes mounts, [ "--bind", File.realpath(writable), File.realpath(writable) ]
      assert_equal Gem.path.select { |path| File.directory?(path) }.map { |path| File.realpath(path) }
                   .join(File::PATH_SEPARATOR), policy.environment.fetch("GEM_PATH")
      extension = File.read(File.join(policy.cleanup_paths.fetch(0), "evidence-tools.ts"))
      assert_includes extension, "read path escapes the frozen source and task roots"
      assert_includes extension, 'name: "evidence_write"'
      assert_includes extension, 'name: "evidence_terminal"'
      assert_includes extension, 'name: "evidence_browser"'
      assert_includes extension, "fill-env <selector> <ENV_KEY>"
      assert_includes extension, 'name: "evidence_server"'
      assert_includes extension,
                      '["evidence", "browser", ...params.argv]'
      refute_includes extension, "params.command"
      assert_includes extension,
                      '["evidence", "server", executable, "--json", "--", ...argv]'
      server_timeout = extension[/runHive\(\["evidence", "server"[^\n]+signal, (\d+)\)/, 1]
      refute_nil server_timeout
      assert_operator server_timeout.to_i, :>, Hive::Commands::Evidence::SERVER_GATEWAY_TIMEOUT_SECONDS * 1000
      refute_includes extension, "createBashTool"
      refute_includes extension, "createWriteTool"
      assert_equal writable, policy.environment.fetch("HIVE_EVIDENCE_WRITE_ROOT")
    ensure
      policy&.cleanup!
    end
  end

  def test_pi_managed_runtime_exposes_restart_in_place_of_server
    interface = Hive::AgentSupport::Pi.producer_interface(
      required_kinds: %w[terminal screenshot], browser: true, verify_runner_active: true
    )
    assert_equal "evidence_restart", interface.fetch("restart")
    refute interface.key?("server")
    extension = Hive::AgentSupport::Pi::Runtime.evidence_extension(
      source_root: "/source", task_root: "/task", writable_root: "/task/out",
      task_relative_write_root: "out", hive_executable: "/bin/hive",
      browser: true, verify_runner_active: true, restart_timeout_sec: 645
    )
    assert_includes extension, 'name: "evidence_restart"'
    assert_includes extension, '["evidence", "restart", "--json"], signal, 655000'
    refute_includes extension, 'name: "evidence_server"'
  end

  def test_pi_evidence_actor_rejects_wrong_profile_missing_sandbox_and_unconfined_roots
    wrong = Struct.new(:name).new(:codex)
    error = assert_raises(Hive::ConfigError) do
      compile_pi_evidence_actor(
        task_folder: "/missing", package_root: "/missing", profile: wrong,
        environment: {}, mailbox_root: "/missing", writable_root: "/missing",
        hive_executable: "/missing"
      )
    end
    assert_includes error.message, "requires the Pi agent"

    sandbox = Hive::AgentSupport::Pi::Runtime::SANDBOX_PATH
    original_file = File.method(:file?)
    file_check = ->(path) { path == sandbox ? false : original_file.call(path) }
    error = with_replaced_singleton_method(File, :file?, file_check) do
      assert_raises(Hive::ConfigError) do
        compile_pi_evidence_actor(
          task_folder: "/missing", package_root: "/missing",
          profile: Hive::AgentProfiles.lookup(:pi), environment: {},
          mailbox_root: "/missing", writable_root: "/missing",
          hive_executable: "/missing"
        )
      end
    end
    assert_includes error.message, "requires bubblewrap"

    with_tmp_dir do |dir|
      source = File.join(dir, "source")
      task = File.join(dir, "task")
      mailbox = File.join(dir, "mailbox")
      outside = File.join(dir, "outside")
      FileUtils.mkdir_p([ source, task, mailbox, outside ])
      error = with_available_pi_sandbox do
        assert_raises(Hive::ConfigError) do
          compile_pi_evidence_actor(
            task_folder: source, package_root: task,
            profile: Hive::AgentProfiles.lookup(:pi), environment: {},
            mailbox_root: mailbox, writable_root: outside,
            hive_executable: "/missing"
          )
        end
      end
      assert_includes error.message, "unavailable or unconfined"
    end
  end

  def test_pi_evidence_actor_rejects_missing_auth_and_malformed_environment
    with_tmp_dir do |dir|
      source = File.join(dir, "source")
      task = File.join(dir, "task")
      mailbox = File.join(dir, "mailbox")
      writable = File.join(task, "work")
      runtime = pi_runtime_fixture(File.join(dir, "pi-runtime"))
      executable = File.join(runtime, "pi")
      home = File.join(dir, "home")
      hive_executable = executable_fixture(File.join(dir, "hive", "bin", "hive"))
      FileUtils.mkdir_p([ source, mailbox, writable, home ])

      error = with_available_pi_sandbox do
        with_env("HOME" => home, "HIVE_PI_BIN" => executable) do
          assert_raises(Hive::ConfigError) do
            compile_pi_evidence_actor(
              task_folder: source, package_root: task,
              profile: Hive::AgentProfiles.lookup(:pi), environment: {},
              mailbox_root: mailbox, writable_root: writable,
              hive_executable: hive_executable
            )
          end
        end
      end
      assert_includes error.message, "auth file is unavailable"

      auth = File.join(home, ".pi", "agent", "auth.json")
      FileUtils.mkdir_p(File.dirname(auth))
      File.write(auth, "{}")
      error = with_available_pi_sandbox do
        with_env("HOME" => home, "HIVE_PI_BIN" => executable) do
          assert_raises(Hive::ConfigError) do
            compile_pi_evidence_actor(
              task_folder: source, package_root: task,
              profile: Hive::AgentProfiles.lookup(:pi),
              environment: { "NOT_CONTROLLER_OWNED" => "value" },
              mailbox_root: mailbox, writable_root: writable,
              hive_executable: hive_executable
            )
          end
        end
      end
      assert_includes error.message, "environment is malformed"
    end
  end

  def test_pi_evidence_actor_cleans_a_partially_removed_runtime
    with_tmp_dir do |dir|
      source = File.join(dir, "source")
      task = File.join(dir, "task")
      mailbox = File.join(dir, "mailbox")
      writable = File.join(task, "work")
      runtime = pi_runtime_fixture(File.join(dir, "pi-runtime"))
      executable = File.join(runtime, "pi")
      home = File.join(dir, "home")
      auth = File.join(home, ".pi", "agent", "auth.json")
      hive_executable = executable_fixture(File.join(dir, "hive", "bin", "hive"))
      FileUtils.mkdir_p([ source, mailbox, writable, File.dirname(auth) ])
      File.write(auth, "{}")
      failed_write = lambda do |path, _content, mode:|
        FileUtils.remove_entry_secure(File.dirname(path))
        raise Hive::ConfigError, "synthetic extension write failure"
      end

      error = with_available_pi_sandbox do
        with_env("HOME" => home, "HIVE_PI_BIN" => executable) do
          with_replaced_singleton_method(Hive::AtomicFile, :write, failed_write) do
            assert_raises(Hive::ConfigError) do
              compile_pi_evidence_actor(
                task_folder: source, package_root: task,
                profile: Hive::AgentProfiles.lookup(:pi), environment: {},
                mailbox_root: mailbox, writable_root: writable,
                hive_executable: hive_executable
              )
            end
          end
        end
      end
      assert_includes error.message, "synthetic extension write failure"
      refute_includes Hive::AgentSupport::Pi::Runtime.evidence_extension(
        source_root: source, task_root: task, writable_root: writable,
        task_relative_write_root: "work", hive_executable: "/hive/bin/hive",
        browser: false
      ), 'name: "evidence_browser"'
    end
  end

  def test_scoped_grok_actor_rejects_missing_auth_and_supports_read_only_web_mode
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      auth = File.join(dir, "grok-auth.json")
      FileUtils.mkdir_p([ task, package ])

      error = with_available_grok_sandbox do
        with_env(
          "HIVE_GROK_BIN" => "/bin/true",
          "GROK_AUTH_PATH" => File.join(dir, "missing-auth.json")
        ) do
          assert_raises(Hive::ConfigError) do
            Hive::WorkflowPackage::RuntimePolicy.compile_actor(
              "read-only",
              task_folder: task,
              package_root: package,
              profile: Hive::AgentProfiles.lookup(:grok)
            )
          end
        end
      end
      assert_includes error.message, "auth file is unavailable"

      File.write(auth, '{"token":"fixture"}')
      policy = with_available_grok_sandbox do
        with_env(
          "HIVE_GROK_BIN" => "/bin/true",
          "GROK_AUTH_PATH" => auth
        ) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            {
              "preset" => "scoped",
              "tools" => [ "Read", "WebSearch" ]
            },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:grok)
          )
        end
      end

      refute policy.host_outputs?
      refute_includes policy.cli_flags, "--disable-web-search"
      refute_includes policy.cli_flags, "--json-schema"
      assert_equal 1, policy.cleanup_paths.length
      assert File.directory?(policy.cleanup_paths.first)
    ensure
      policy&.cleanup!
    end
  end

  def test_scoped_grok_actor_rejects_missing_bubblewrap
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])

      sandbox = Hive::AgentSupport.for(:grok)::Runtime::SANDBOX_PATH
      original_file = File.method(:file?)
      file_check = ->(path) { path == sandbox ? false : original_file.call(path) }

      error = with_replaced_singleton_method(File, :file?, file_check) do
        assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            "read-only",
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:grok)
          )
        end
      end
      assert_includes error.message, "requires bubblewrap"
    end
  end

  def test_scoped_grok_actor_is_wrapped_in_bubblewrap_with_isolated_home
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      worktree = File.join(dir, "repository-worktree")
      auth = File.join(dir, "grok-auth.json")
      FileUtils.mkdir_p([ task, package, worktree ])
      File.write(auth, '{"token":"fixture"}')
      output = File.join(task, "reviews", "adversarial-01.md")

      policy = with_available_grok_sandbox do
        with_env(
          "HIVE_GROK_BIN" => "/bin/true",
          "GROK_AUTH_PATH" => auth
        ) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            {
              "preset" => "scoped",
              "tools" => [ "Read", "LS", "Grep", "Glob", "Edit(./reviews/**)" ],
              "dirs" => [ worktree ]
            },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:grok),
            base_add_dirs: [ worktree ],
            managed_outputs: [ output ]
          )
        end
      end

      assert_equal "/usr/bin/bwrap", policy.command_prefix.first
      assert_includes policy.command_prefix, "--ro-bind"
      assert_includes policy.command_prefix, File.realpath(task)
      worktree_mount = policy.command_prefix.each_cons(3).find do |flag, source, target|
        flag == "--ro-bind" && source == File.realpath(worktree) && target == source
      end
      refute_nil worktree_mount, "the repository worktree must be mounted read-only"
      assert_equal "/runtime-home", policy.environment.fetch("HOME")
      assert_equal "/usr/local/bin/grok", policy.executable
      assert_includes policy.cli_flags, "--json-schema"
      assert_includes policy.cli_flags, "--disable-web-search"
      assert_equal [ "reviews/adversarial-01.md" ], policy.output_paths.keys
    ensure
      policy&.cleanup!
    end
  end

  def test_host_materialization_ignores_a_malformed_fence_beside_the_managed_payload
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])
      article = File.join(task, "article.md")
      policy = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        Hive::WorkflowPackage::RuntimePolicy.compile_actor(
          { "preset" => "scoped", "tools" => [ "Read", "Edit(./article.md)" ] },
          task_folder: task,
          package_root: package,
          profile: Hive::AgentProfiles.lookup(:codex),
          managed_outputs: [ article ]
        )
      end
      payload = JSON.generate("files" => { "article.md" => "reviewed\n" })
      result = {
        status: :ok,
        final_message: <<~MESSAGE,
          Here is the shape I am about to emit:

          ```json
          { "files": { "article.md": <the reviewed body> } }
          ```

          And here is the real payload:

          ```json
          #{payload}
          ```
        MESSAGE
        final_message_truncated: false
      }

      policy.materialize_outputs!(result)

      assert_equal "reviewed\n", File.read(article)
    ensure
      policy&.cleanup!
    end
  end

  def test_codex_actor_rejects_a_path_qualified_read_target_that_cannot_be_resolved
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])

      error = with_env("HIVE_CODEX_BIN" => "/bin/true") do
        assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            {
              "preset" => "scoped",
              "tools" => [ "Read(./missing-brief.md)", "Edit(./result.md)" ]
            },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:codex),
            managed_outputs: [ File.join(task, "result.md") ]
          )
        end
      end

      assert_includes error.message, "path-qualified Read target is unavailable"
    end
  end

  def test_scoped_pi_actor_rejects_missing_bubblewrap
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      FileUtils.mkdir_p([ task, package ])

      sandbox = Hive::AgentSupport::Pi::Runtime::SANDBOX_PATH
      original_file = File.method(:file?)
      file_check = ->(path) { path == sandbox ? false : original_file.call(path) }

      error = with_replaced_singleton_method(File, :file?, file_check) do
        assert_raises(Hive::ConfigError) do
          Hive::WorkflowPackage::RuntimePolicy.compile_actor(
            { "preset" => "scoped", "tools" => [ "Read" ] },
            task_folder: task,
            package_root: package,
            profile: Hive::AgentProfiles.lookup(:pi)
          )
        end
      end
      assert_includes error.message, "requires bubblewrap"
    end
  end

  def test_scoped_pi_actor_rejects_an_unavailable_auth_file
    with_tmp_dir do |dir|
      task = File.join(dir, "task")
      package = File.join(dir, "package")
      runtime = pi_runtime_fixture(File.join(dir, "pi-runtime"))
      home = File.join(dir, "home")
      FileUtils.mkdir_p([ task, package, home ])

      error = with_available_pi_sandbox do
        with_env(
          "HOME" => home,
          "PI_CODING_AGENT_DIR" => File.join(home, ".pi", "agent"),
          "HIVE_PI_BIN" => File.join(runtime, "pi")
        ) do
          assert_raises(Hive::ConfigError) do
            Hive::WorkflowPackage::RuntimePolicy.compile_actor(
              { "preset" => "scoped", "tools" => [ "Read" ] },
              task_folder: task,
              package_root: package,
              profile: Hive::AgentProfiles.lookup(:pi)
            )
          end
        end
      end
      assert_includes error.message, "auth file is unavailable"
    end
  end

  def test_pi_executable_falls_back_to_mise_when_the_configured_binary_is_not_managed
    with_tmp_dir do |dir|
      runtime = pi_runtime_fixture(File.join(dir, "pi-runtime"))
      shim = executable_fixture(File.join(dir, "shims", "pi"))
      path_dir = File.dirname(executable_fixture(File.join(dir, "bin", "mise")))
      captured_argv = nil
      captured_timeout = nil
      captured_environment = nil
      # The replacement runs with RuntimePolicy as self, so the probe result has
      # to be built out here where the test's own helpers are still reachable.
      probe = [ "#{File.join(runtime, 'pi')}\n", "", pi_exit_status(true) ]
      capture = lambda do |*argv, timeout_sec:, environment:|
        captured_argv = argv
        captured_timeout = timeout_sec
        captured_environment = environment
        probe
      end

      resolved = with_env("PATH" => path_dir, "HIVE_PI_BIN" => shim) do
        with_replaced_singleton_method(
          Hive::WorkflowPackage::RuntimePolicy, :capture3_bounded, capture
        ) do
          pi_executable(
            Hive::AgentProfiles.lookup(:pi)
          )
        end
      end

      assert_equal File.realpath(File.join(runtime, "pi")), resolved
      assert_equal [ File.join(path_dir, "mise"), "which", "pi" ], captured_argv
      assert_equal Hive::AgentSupport::Pi::Runtime::RESOLVE_TIMEOUT_SEC,
                   captured_timeout
      assert_equal({ "MISE_QUIET" => "1" }, captured_environment)
    end
  end

  def test_pi_executable_fails_closed_when_mise_cannot_name_a_managed_runtime
    with_tmp_dir do |dir|
      shim = executable_fixture(File.join(dir, "shims", "pi"))
      empty_path = File.join(dir, "empty-bin")
      FileUtils.mkdir_p(empty_path)

      error = with_env("PATH" => empty_path, "HIVE_PI_BIN" => shim) do
        assert_raises(Hive::ConfigError) do
          pi_executable(
            Hive::AgentProfiles.lookup(:pi)
          )
        end
      end
      assert_includes error.message, "unavailable managed executable"

      path_dir = File.dirname(executable_fixture(File.join(dir, "bin", "mise")))
      unmanaged = executable_fixture(File.join(dir, "unmanaged", "pi"))
      [
        [ "#{unmanaged}\n", pi_exit_status(true) ],
        [ "#{File.join(dir, 'pi-runtime', 'pi')}\n", pi_exit_status(false) ],
        [ "pi\n", pi_exit_status(true) ]
      ].each do |stdout, status|
        capture = ->(*_argv, timeout_sec:, environment:) { [ stdout, "", status ] }
        error = with_env("PATH" => path_dir, "HIVE_PI_BIN" => shim) do
          with_replaced_singleton_method(
            Hive::WorkflowPackage::RuntimePolicy, :capture3_bounded, capture
          ) do
            assert_raises(Hive::ConfigError) do
              pi_executable(
                Hive::AgentProfiles.lookup(:pi)
              )
            end
          end
        end
        assert_includes error.message, "unavailable managed executable"
      end
    end
  end

  def test_pi_executable_probe_is_bounded_and_fails_closed_on_a_broken_mise
    with_tmp_dir do |dir|
      shim = executable_fixture(File.join(dir, "shims", "pi"))
      path_dir = File.dirname(executable_fixture(File.join(dir, "bin", "mise")))

      timeout = ->(*_argv, timeout_sec:, environment:) { raise Timeout::Error }
      error = with_env("PATH" => path_dir, "HIVE_PI_BIN" => shim) do
        with_replaced_singleton_method(
          Hive::WorkflowPackage::RuntimePolicy, :capture3_bounded, timeout
        ) do
          assert_raises(Hive::ConfigError) do
            pi_executable(
              Hive::AgentProfiles.lookup(:pi)
            )
          end
        end
      end
      assert_includes error.message, "probe timed out after 30s"

      missing = ->(*_argv, timeout_sec:, environment:) { raise Errno::ENOENT }
      error = with_env("PATH" => path_dir, "HIVE_PI_BIN" => shim) do
        with_replaced_singleton_method(
          Hive::WorkflowPackage::RuntimePolicy, :capture3_bounded, missing
        ) do
          assert_raises(Hive::ConfigError) do
            pi_executable(
              Hive::AgentProfiles.lookup(:pi)
            )
          end
        end
      end
      assert_includes error.message, "unavailable managed executable"
    end
  end

  private

  def hook_response(decision)
    {
      "hookSpecificOutput" => {
        "hookEventName" => "PreToolUse", "permissionDecision" => decision.first, "permissionDecisionReason" => decision.last
      }
    }
  end

  def assert_hook_subprocess(argv, input, expected)
    out, err, status = Open3.capture3({ "LANG" => nil, "LC_ALL" => nil, "LC_CTYPE" => nil }, *argv, stdin_data: input, binmode: true)
    assert_predicate status, :success?, err
    assert_empty err
    assert_equal hook_response(expected), JSON.parse(out)
  end

  def bash_decision(command, commands: [ "git *" ], domains: [])
    executables = commands.to_h do |declaration|
      name = Shellwords.split(declaration).first
      [ name, "/usr/bin/#{name}" ]
    end
    policy = { "allowed_tools" => [ "Bash" ], "commands" => commands, "executables" => executables, "domains" => domains }
    Hive::Scripts::WorkflowPolicyHook.evaluate(policy, "tool_name" => "Bash", "tool_input" => { "command" => command })
  end

  def compile_pi_evidence_actor(**options)
    Hive::AgentSupport::Pi::Runtime.compile_evidence_actor(
      host: Hive::WorkflowPackage::RuntimePolicy, **options
    )
  end

  def pi_executable(profile)
    Hive::AgentSupport::Pi::Runtime.executable(
      host: Hive::WorkflowPackage::RuntimePolicy, profile:
    )
  end

  def permissions
    {
      "tools" => %w[Read Grep Bash WebFetch],
      "deny" => %w[Write Edit WebSearch],
      "directories" => [ "reports" ],
      "commands" => [ "git status", "git diff *" ],
      "domains" => [ "api.example.com" ],
      "credentials" => [],
      "shell_justification" => "inspect repository state",
      "network_justification" => "fetch the declared API"
    }
  end

  def run_hook(policy, tool_name, tool_input)
    input = JSON.generate("tool_name" => tool_name, "tool_input" => tool_input)
    output = StringIO.new
    Hive::Scripts::WorkflowPolicyHook.run(
      policy.policy_path, input: StringIO.new(input), output: output
    )
    JSON.parse(output.string)
  end

  def reset_codex_executable_cache
    Hive::AgentSupport.for(:codex)::Runtime.instance_variable_set(:@executables, {})
  end

  def compile_two_output_codex_policy(task:, package:, article:)
    with_env("HIVE_CODEX_BIN" => "/bin/true") do
      Hive::WorkflowPackage::RuntimePolicy.compile_actor(
        {
          "preset" => "scoped",
          "tools" => [ "Read", "Edit(./article.md)", "Edit(./verification.md)" ]
        },
        task_folder: task,
        package_root: package,
        profile: Hive::AgentProfiles.lookup(:codex),
        managed_outputs: [ article ]
      )
    end
  end

  def managed_output_result(files)
    {
      status: :ok,
      final_message: JSON.generate("files" => files),
      final_message_truncated: false
    }
  end

  def with_available_grok_sandbox
    sandbox = Hive::AgentSupport.for(:grok)::Runtime::SANDBOX_PATH
    original_file = File.method(:file?)
    original_executable = File.method(:executable?)
    file_check = ->(path) { path == sandbox || original_file.call(path) }
    executable_check = ->(path) { path == sandbox || original_executable.call(path) }

    with_replaced_singleton_method(File, :file?, file_check) do
      with_replaced_singleton_method(File, :executable?, executable_check) { yield }
    end
  end

  def executable_fixture(path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#!/bin/sh\n")
    FileUtils.chmod(0o755, path)
    path
  end

  # A managed pi runtime is recognized by its adjacent theme files, so a
  # believable fixture needs the binary and both themes in the same directory.
  def pi_runtime_fixture(root)
    executable_fixture(File.join(root, "pi"))
    FileUtils.mkdir_p(File.join(root, "theme"))
    File.write(File.join(root, "theme", "dark.json"), "{}")
    File.write(File.join(root, "theme", "light.json"), "{}")
    root
  end

  def pi_exit_status(successful)
    status = Object.new
    status.define_singleton_method(:success?) { successful }
    status
  end

  def with_available_pi_sandbox
    sandbox = Hive::AgentSupport::Pi::Runtime::SANDBOX_PATH
    original_file = File.method(:file?)
    original_executable = File.method(:executable?)
    file_check = ->(path) { path == sandbox || original_file.call(path) }
    executable_check = ->(path) { path == sandbox || original_executable.call(path) }

    with_replaced_singleton_method(File, :file?, file_check) do
      with_replaced_singleton_method(File, :executable?, executable_check) { yield }
    end
  end
end
