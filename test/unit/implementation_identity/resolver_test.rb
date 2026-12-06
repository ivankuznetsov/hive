require "test_helper"
require "hive/config"
require "hive/implementation_identity/resolver"
require "hive/provider_routing/route"

class ImplementationIdentityResolverTest < Minitest::Test
  include HiveTestHelper

  def test_execute_resolution_is_concrete_and_profile_native
    cfg = config(
      execute: { "agent" => "codex", "model" => "gpt-5.6-sol", "effort" => "xhigh" }
    )

    selection = resolver(cfg).resolve_execute(generation: 3, attempt_id: "attempt-execute")

    assert_equal "execute", selection.stage
    assert_equal "codex", selection.provider
    assert_equal "gpt-5.6-sol", selection.model
    assert_equal "xhigh", selection.requested_effort
    assert_equal "xhigh", selection.effective_effort
    assert selection.effort_supported
    assert_equal 3, selection.generation
    assert_equal "attempt-execute", selection.originating_attempt
    assert_equal [ "--model", "gpt-5.6-sol", "-c", "model_reasoning_effort=xhigh" ],
                 selection.native_arguments
  end

  def test_automatic_downstream_policies_use_utility_model_and_exact_execute_model
    execute = resolver(config).resolve_execute(generation: 4, attempt_id: "exec-1")
    subject = resolver(config)

    open_pr = subject.resolve_stage("open_pr", execute_identity: execute, attempt_id: "pr-1")
    fix = subject.resolve_stage("review.fix", execute_identity: execute, attempt_id: "fix-1")
    ci = subject.resolve_stage("review.ci", execute_identity: execute, attempt_id: "ci-1")

    assert_equal [ "codex", "gpt-5.6-terra", "medium", "persisted_execute" ],
                 [ open_pr.provider, open_pr.model, open_pr.requested_effort, open_pr.source ]
    [ fix, ci ].each do |selection|
      assert_equal "codex", selection.provider
      assert_equal "gpt-5.6-sol", selection.model
      assert_equal "high", selection.requested_effort
      assert_equal "persisted_execute", selection.source
    end
  end

  def test_muse_execute_resolves_open_pr_on_its_own_provider
    # Production regression: a Muse-executed task failed at 5-open-pr with
    # "no open-PR utility model policy for provider :muse".
    cfg = config(execute: { "agent" => "muse", "model" => "muse-wonder-full-1.0", "effort" => "xhigh" })
    execute = resolver(cfg).resolve_execute(generation: 1, attempt_id: "exec-muse")

    open_pr = resolver(cfg).resolve_stage("open_pr", execute_identity: execute, attempt_id: "pr-muse")

    assert_equal [ "muse", "muse-wonder-full-1.0" ], [ open_pr.provider, open_pr.model ]
  end

  def test_field_level_overrides_apply_after_automatic_selection
    cfg = config(
      open_pr: { "effort" => "low" },
      review_fix: { "model" => "gpt-5.6-terra" }
    )
    execute = resolver(config).resolve_execute(generation: 1, attempt_id: "exec")
    subject = resolver(cfg)

    open_pr = subject.resolve_stage("open_pr", execute_identity: execute)
    fix = subject.resolve_stage("review.fix", execute_identity: execute)

    assert_equal [ "codex", "gpt-5.6-terra", "low", "explicit_override" ],
                 [ open_pr.provider, open_pr.model, open_pr.requested_effort, open_pr.source ]
    assert_equal [ "codex", "gpt-5.6-terra", "high", "explicit_override" ],
                 [ fix.provider, fix.model, fix.requested_effort, fix.source ]
  end

  def test_agent_only_cross_provider_review_override_uses_new_provider_default
    with_tmp_dir do |root|
      FileUtils.mkdir_p(File.join(root, ".claude"))
      File.write(File.join(root, ".claude", "settings.json"),
                 JSON.generate("model" => "claude-fable-5"))
      cfg = config(review_fix: { "agent" => "claude" }, project_root: root)
      execute = resolver(config).resolve_execute(generation: 2, attempt_id: "exec")

      fix = resolver(cfg).resolve_stage("review.fix", execute_identity: execute)

      assert_equal "claude", fix.provider
      assert_equal "claude-fable-5", fix.model
      assert_equal %w[--model claude-fable-5 --effort high], fix.native_arguments
      assert_equal "explicit_override", fix.source
    end
  end

  def test_pi_open_pr_uses_concrete_native_default_without_model_pin_or_fake_effort
    with_tmp_dir do |root|
      FileUtils.mkdir_p(File.join(root, ".pi"))
      File.write(File.join(root, ".pi", "settings.json"),
                 JSON.generate("provider" => "google", "model" => "gemini-2.5-pro"))
      cfg = config(
        execute: { "agent" => "pi", "model" => "google/gemini-2.5-pro" },
        project_root: root
      )
      subject = resolver(cfg)
      execute = subject.resolve_execute(generation: 1, attempt_id: "exec")

      open_pr = subject.resolve_stage("open_pr", execute_identity: execute)

      assert_equal "google/gemini-2.5-pro", open_pr.model
      refute open_pr.model_pinned
      refute open_pr.effort_supported
      assert_nil open_pr.effective_effort
      assert_equal [], open_pr.native_arguments
    end
  end

  def test_missing_execute_provider_and_unresolved_default_fail_visibly
    missing = config(execute: {})
    missing[Hive::Config::IMPLEMENTATION_IDENTITY_PROVENANCE_KEY] = { "execute" => {} }.freeze
    assert_raises(Hive::ImplementationIdentity::ResolutionError) do
      resolver(missing).resolve_execute(generation: 1, attempt_id: "exec")
    end

    with_tmp_dir do |root|
      unresolved = config(execute: { "agent" => "grok" }, project_root: root)
      with_replaced_singleton_method(Dir, :home, -> { root }) do
        assert_raises(Hive::ImplementationIdentity::ResolutionError) do
          resolver(unresolved).resolve_execute(generation: 1, attempt_id: "exec")
        end
      end
    end
  end

  def test_downstream_resolution_rejects_unknown_stage_and_blank_provider_override
    execute = resolver(config).resolve_execute(generation: 1, attempt_id: "exec")

    assert_raises(Hive::ImplementationIdentity::ResolutionError) do
      resolver(config).resolve_stage("artifacts", execute_identity: execute)
    end

    cfg = config(review_fix: { "agent" => "" })
    assert_raises(Hive::ImplementationIdentity::ResolutionError) do
      resolver(cfg).resolve_stage("review.fix", execute_identity: execute)
    end
  end

  def test_downstream_inherits_legacy_source
    execute = resolver(config).resolve_legacy(
      provider: "codex", model: "gpt-5.6-sol", effort: nil,
      generation: 1, attempt_id: "legacy-exec"
    )

    selection = resolver(config).resolve_stage("review.ci", execute_identity: execute)

    assert_equal "legacy_backfill", selection.source
  end

  def test_claude_execute_uses_explicit_global_model_and_effort
    cfg = config(execute: { "agent" => "claude" })
    cfg["claude"] = { "model" => "claude-fable-5", "effort" => "medium" }

    selection = resolver(cfg).resolve_execute(generation: 1, attempt_id: "exec")

    assert_equal "claude-fable-5", selection.model
    assert_equal "medium", selection.effective_effort
    assert_equal %w[--model claude-fable-5 --effort medium], selection.native_arguments
  end

  def test_execute_composes_exact_model_and_coarse_effort_into_frozen_routing
    cfg = config(
      execute: {
        "agent" => "codex", "model" => "gpt-5.6-terra", "effort" => "low"
      },
      models: {
        "execute" => { "effort" => "xhigh" },
        "execute_implementation" => { "model" => "gpt-5.6-sol" }
      }
    )

    selection = resolver(cfg).resolve_execute(generation: 2, attempt_id: "exec-routed")
    arguments = selection.routing_arguments(Hive::AgentProfiles.lookup(:codex))

    assert_equal "codex", selection.provider
    assert_equal "gpt-5.6-sol", selection.model
    assert_equal "xhigh", selection.requested_effort
    assert_empty selection.native_arguments
    assert_equal [ "--model", "gpt-5.6-sol", "-c", "model_reasoning_effort=xhigh" ],
                 arguments.global_arguments
    assert_empty arguments.subcommand_arguments
    assert_equal "execute_implementation", selection.routing.fetch("stage")
    assert_equal(
      { "kind" => "exact", "key" => "execute_implementation" },
      selection.routing.dig("provenance", "model")
    )
    assert_equal(
      { "kind" => "coarse", "key" => "execute" },
      selection.routing.dig("provenance", "effort")
    )
  end

  def test_downstream_composes_public_routes_over_existing_policy_fallbacks
    cfg = config(
      models: {
        "open_pr" => { "effort" => "xhigh" },
        "review" => { "effort" => "low" },
        "review_fix" => { "model" => "gpt-5.6-fix" },
        "review_ci" => { "model" => "gpt-5.6-ci" }
      }
    )
    execute = resolver(config).resolve_execute(generation: 3, attempt_id: "exec")
    subject = resolver(cfg)

    open_pr = subject.resolve_stage("open_pr", execute_identity: execute)
    fix = subject.resolve_stage("review.fix", execute_identity: execute)
    ci = subject.resolve_stage("review.ci", execute_identity: execute)

    assert_equal [ "codex", "gpt-5.6-terra", "xhigh" ],
                 [ open_pr.provider, open_pr.model, open_pr.requested_effort ]
    assert_equal [ "codex", "gpt-5.6-fix", "low" ],
                 [ fix.provider, fix.model, fix.requested_effort ]
    assert_equal [ "codex", "gpt-5.6-ci", "low" ],
                 [ ci.provider, ci.model, ci.requested_effort ]
    assert_equal "open_pr", open_pr.routing.fetch("stage")
    assert_equal "review_fix", fix.routing.fetch("stage")
    assert_equal "review_ci", ci.routing.fetch("stage")
    assert_equal "current", open_pr.routing.dig("provenance", "model", "kind")
    assert_equal "coarse", fix.routing.dig("provenance", "effort", "kind")
  end

  def test_routed_model_sentinel_is_concretized_before_durable_capture
    with_tmp_dir do |root|
      FileUtils.mkdir_p(File.join(root, ".codex"))
      File.write(
        File.join(root, ".codex", "config.toml"),
        "model = \"gpt-5.6-native\"\n"
      )
      cfg = config(
        execute: { "agent" => "codex", "model" => "gpt-5.6-sol" },
        project_root: root,
        models: {
          "execute_implementation" => { "model" => "inherit" }
        }
      )

      selection = resolver(cfg).resolve_execute(generation: 4, attempt_id: "exec")
      arguments = selection.routing_arguments(Hive::AgentProfiles.lookup(:codex))

      assert_equal "gpt-5.6-native", selection.model
      assert_equal "gpt-5.6-native", selection.routing.fetch("model")
      assert_equal [ "--model", "gpt-5.6-native" ], arguments.global_arguments
      assert_equal "exact", selection.routing.dig("provenance", "model", "kind")
    end
  end

  def test_routed_effort_is_validated_by_selected_provider
    cfg = config(
      execute: { "agent" => "pi", "model" => "provider/model-v1" },
      models: {
        "execute_implementation" => { "effort" => "high" }
      }
    )

    error = assert_raises(Hive::ConfigError) do
      resolver(cfg).resolve_execute(generation: 1, attempt_id: "pi-exec")
    end

    assert_match(/models\.execute_implementation\.effort/, error.message)
    assert_match(/profile :pi/, error.message)
  end

  def test_grok_routed_effort_is_persisted_and_rendered_natively
    cfg = config(
      execute: { "agent" => "grok", "model" => "grok-code-fast-1" },
      models: {
        "execute_implementation" => { "effort" => "high" }
      }
    )

    selection = resolver(cfg).resolve_execute(generation: 1, attempt_id: "grok-exec")
    arguments = selection.routing_arguments(Hive::AgentProfiles.lookup(:grok))

    assert_equal "high", selection.requested_effort
    assert_equal "high", selection.routing.fetch("effort")
    assert_equal [ "--model", "grok-code-fast-1", "--reasoning-effort", "high" ],
                 arguments.subcommand_arguments
  end

  def test_exact_downstream_model_does_not_resolve_a_shadowed_provider_default
    cfg = config(
      execute: { "agent" => "pi", "model" => "provider/execute-model" },
      models: {
        "open_pr" => { "model" => "provider/routed-model" }
      }
    )
    execute = resolver(cfg).resolve_execute(generation: 1, attempt_id: "pi-exec")

    selection = resolver(cfg).resolve_stage("open_pr", execute_identity: execute)
    arguments = selection.routing_arguments(Hive::AgentProfiles.lookup(:pi))

    assert_equal "provider/routed-model", selection.model
    assert selection.model_pinned
    assert_equal [ "--model", "provider/routed-model" ], arguments.subcommand_arguments
  end

  def test_exact_execute_model_does_not_resolve_a_shadowed_provider_default
    cfg = config(
      execute: { "agent" => "pi" },
      models: {
        "execute_implementation" => { "model" => "provider/routed-model" }
      }
    )

    selection = resolver(cfg).resolve_execute(generation: 1, attempt_id: "pi-exec")
    arguments = selection.routing_arguments(Hive::AgentProfiles.lookup(:pi))

    assert_equal "provider/routed-model", selection.model
    assert selection.model_pinned
    assert_equal [ "--model", "provider/routed-model" ], arguments.subcommand_arguments
  end

  def test_downstream_route_preserves_explicit_provider_selection
    cfg = config(
      review_fix: { "agent" => "claude" },
      models: {
        "review_fix" => { "model" => "claude-opus-4-6", "effort" => "high" }
      }
    )
    execute = resolver(config).resolve_execute(generation: 1, attempt_id: "exec")

    selection = resolver(cfg).resolve_stage("review.fix", execute_identity: execute)
    arguments = selection.routing_arguments(Hive::AgentProfiles.lookup(:claude))

    assert_equal "claude", selection.provider
    assert_equal "claude-opus-4-6", selection.model
    assert_equal %w[--model claude-opus-4-6 --effort high],
                 arguments.subcommand_arguments
    assert_empty arguments.global_arguments
  end

  def test_explicit_route_projects_adapter_not_provider_account_into_identity
    route = Hive::ProviderRouting::Route.new(
      id: "codex-team/gpt-5.6-sol",
      account: "codex-team",
      adapter: "codex",
      launch_binding: "team",
      model: "gpt-5.6-sol",
      effort: "high",
      order: 0,
      capabilities: {
        "context" => "large",
        "quality" => "high",
        "tools" => %w[shell filesystem],
        "permissions" => %w[read write]
      },
      model_routing: nil
    )

    selection = resolver(config).resolve_execute(
      generation: 8,
      attempt_id: "route-attempt",
      route: route
    )

    assert_equal "codex", selection.provider
    refute_equal route.account, selection.provider
    assert_equal "gpt-5.6-sol", selection.model
    assert_equal "high", selection.requested_effort
    assert_equal "route-attempt", selection.originating_attempt
  end

  def test_explicit_route_rejects_untyped_input
    error = assert_raises(Hive::ImplementationIdentity::ResolutionError) do
      resolver(config).resolve_execute(
        generation: 8,
        attempt_id: "route-attempt",
        route: Object.new
      )
    end

    assert_equal "explicit execute route must be a ProviderRouting::Route", error.message
  end

  def test_materialize_persisted_is_the_single_routed_and_flat_projection_authority
    routed_identity = {
      "stage" => "execute", "provider" => "codex", "model" => "gpt-5.6-sol",
      "profile_name" => "codex", "launcher_identity" => "codex-cli/v1",
      "source" => "persisted_execute", "generation" => 2,
      "originating_attempt" => "execute-2", "requested_effort" => "xhigh",
      "effective_effort" => "xhigh", "effort_supported" => true,
      "model_pinned" => true,
      "routing" => {
        "stage" => "execute_implementation",
        "model" => "gpt-5.6-sol",
        "effort" => "xhigh",
        "provenance" => {
          "model" => { "kind" => "exact", "key" => "execute_implementation" },
          "effort" => { "kind" => "coarse", "key" => "execute" }
        }
      }
    }.freeze
    subject = resolver(config)

    routed = subject.materialize_persisted(routed_identity)

    assert_empty routed.native_arguments
    assert_equal "gpt-5.6-sol", routed.routing.fetch("model")

    flat = subject.materialize_persisted(
      routed_identity.reject { |key, _| key == "routing" }
    )

    assert_nil flat.routing
    assert_equal [ "--model", "gpt-5.6-sol", "-c", "model_reasoning_effort=xhigh" ],
                 flat.native_arguments
  end

  def test_agy_downstream_stages_and_persisted_identities_avoid_model_effort_conflicts
    # Production regression: agy executes on a tier-suffixed model (explicitly or
    # via settings.json "Gemini 4 Neon (XHigh)"), while downstream review.ci /
    # review.fix inherit that model with DOWNSTREAM_EFFORT = "high". Emitting
    # `--model gemini-4-neon-xhigh --effort high` causes agy to fail immediately.
    with_tmp_dir do |home|
      settings = File.join(home, ".gemini", "antigravity-cli", "settings.json")
      FileUtils.mkdir_p(File.dirname(settings))
      File.write(settings, JSON.generate("model" => "Gemini 4 Neon (XHigh)"))

      with_replaced_singleton_method(Dir, :home, -> { home }) do
        cfg = config(execute: { "agent" => "agy" }, project_root: home)
        subject = resolver(cfg)
        execute = subject.resolve_execute(generation: 1, attempt_id: "exec-agy")

        assert_equal "gemini-4-neon-xhigh", execute.model
        assert_equal [ "--model", "gemini-4-neon-xhigh" ], execute.native_arguments

        ci = subject.resolve_stage("review.ci", execute_identity: execute, attempt_id: "ci-agy")
        fix = subject.resolve_stage("review.fix", execute_identity: execute, attempt_id: "fix-agy")
        open_pr = subject.resolve_stage("open_pr", execute_identity: execute, attempt_id: "pr-agy")

        [ ci, fix ].each do |selection|
          assert_equal "gemini-4-neon-xhigh", selection.model
          assert_equal "high", selection.requested_effort
          assert_equal "high", selection.effective_effort
          assert_equal [ "--model", "gemini-4-neon", "--effort", "high" ],
                       selection.native_arguments
        end
        refute open_pr.model_pinned
        assert_equal [ "--effort", "medium" ], open_pr.native_arguments

        # Limit fallback to agy on review.ci also pairs settings.json default
        # with DOWNSTREAM_EFFORT = "high" and must emit non-conflicting flags.
        fallback = subject.resolve_limit_fallback(
          "review.ci", provider: "agy", execute_identity: execute,
          generation: 1, attempt_id: "fallback-agy"
        )
        assert_equal [ "--model", "gemini-4-neon", "--effort", "high" ],
                     fallback.native_arguments
      end
    end

    # Existing journaled review.ci identities heal automatically on materialization.
    persisted_ci = {
      "stage" => "review.ci", "provider" => "agy", "model" => "gemini-4-neon-xhigh",
      "profile_name" => "agy", "launcher_identity" => "antigravity-cli/v1",
      "source" => "persisted_execute", "generation" => 1,
      "originating_attempt" => "ci-persisted", "requested_effort" => "high",
      "effective_effort" => "high", "effort_supported" => true,
      "model_pinned" => true
    }.freeze
    materialized = resolver(config(execute: { "agent" => "agy", "model" => "gemini-4-neon-xhigh" }))
      .materialize_persisted(persisted_ci)

    assert_equal "gemini-4-neon-xhigh", materialized.model
    assert_equal [ "--model", "gemini-4-neon", "--effort", "high" ],
                 materialized.native_arguments

    # Routed execute + downstream review.ci keeps frozen routing model equality
    # while rendering conflict-free routing_arguments.
    routed_cfg = config(
      execute: { "agent" => "agy" },
      models: {
        "execute" => { "model" => "gemini-4-neon-xhigh", "effort" => "xhigh" },
        "review_ci" => { "model" => "gemini-4-neon-xhigh", "effort" => "high" }
      }
    )
    routed_subject = resolver(routed_cfg)
    routed_exec = routed_subject.resolve_execute(generation: 2, attempt_id: "exec-routed")
    routed_ci = routed_subject.resolve_stage("review.ci", execute_identity: routed_exec)
    agy_profile = Hive::AgentProfiles.lookup(:agy)

    assert_equal "gemini-4-neon-xhigh", routed_ci.model
    assert_equal [ "--model", "gemini-4-neon", "--effort", "high" ],
                 routed_ci.routing_arguments(agy_profile).native_arguments
  end

  private

  def resolver(cfg)
    Hive::ImplementationIdentity::Resolver.new(cfg: cfg)
  end

  def config(execute: { "agent" => "codex", "model" => "gpt-5.6-sol" },
             open_pr: {}, review_fix: {}, review_ci: {}, project_root: nil,
             models: nil)
    fields = {
      "execute" => execute.dup.freeze,
      "open_pr" => open_pr.dup.freeze,
      "review.fix" => review_fix.dup.freeze,
      "review.ci" => review_ci.dup.freeze
    }.freeze
    value = {
      "project_root" => project_root,
      "execute" => execute.dup,
      "open_pr" => open_pr.dup,
      "review" => { "fix" => review_fix.dup, "ci" => review_ci.dup },
      Hive::Config::IMPLEMENTATION_IDENTITY_PROVENANCE_KEY => fields
    }
    value["models"] = models if models
    value
  end
end
