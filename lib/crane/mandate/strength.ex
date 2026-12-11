# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Strength do
  @moduledoc """
  Works out how much approval a mandated action needs, as an ordered set of strength tiers
  running from economic (no vote, granted by the vendor budget) up to unanimous. It derives an
  action's tier from its tool manifest reach, from per-action, per-route, and per-instance
  overrides, and from governance action defaults, reading configuration from the application
  environment. It also turns tiers into vote thresholds and minimum roster sizes, escalates
  tiers with repeated attempts, describes tiers in plain language, and decides whether an
  operator sign-off is required.
  - rank/1 and of_class/1 order tiers and capability classes
  - for_action/3 resolves the tier for an action, optionally scoped to a route
  - threshold/2 returns the quorum rule for a tier and electorate size
  - escalate/2 raises a tier by attempt depth along its ladder
  - operator_signoff/3 reports whether an action needs operator approval
  """

  alias Crane.Permissions
  alias Crane.Permissions.Reach
  alias Crane.Tool.Manifest

  @tiers [:economic, :workgroup, :peer, :majority, :qualified, :strong, :unanimous]
  @economic_covered [
    :vendor_egress,
    :network_egress,
    :eventlog_append,
    :llm_local,
    :llm_routed,
    :pure,
    :registry_read
  ]

  @class_strength %{
    pure: :peer,
    eventlog_append: :peer,
    llm_local: :peer,
    llm_routed: :peer,
    delegation: :peer,
    runtime_build: :peer,
    registry_read: :peer,
    test_fixture: :peer,
    board_write: :peer,
    soul_adoption: :peer,
    actor_notebook: :peer,
    actor_notebook_read: :peer,
    actor_role_doc: :peer,
    actor_bulletin: :peer,
    actor_bulletin_read: :peer,
    job_record_read: :peer,
    vendor_catalog_read: :peer,
    improvement_topic: :peer,
    improvement_read: :peer,
    board_read: :peer,
    filesystem_read: :peer,
    filesystem_write_scoped: :peer,
    filesystem_write_bounded: :peer,
    code_exec_sandboxed: :peer,
    script_exec_sandboxed: :peer,
    script_exec_foreign_runtime: :peer,
    script_publish: :peer,
    code_change_proposal: :peer,
    source_read: :peer,
    code_build: :peer,
    code_review: :peer,
    data_store_read: :peer,
    data_store_write: :peer,
    data_store_ddl: :peer,
    data_store_access_request: :peer,
    process_inspect: :peer,
    media_out: :peer,
    operator_surface: :peer,
    governance_petition: :peer,
    governance_read: :peer,
    board_decide: :peer,
    governance_operator_signoff: :peer,
    runtime_state_read: :peer,
    network_egress: :peer,
    vendor_egress: :economic,
    spend_amplifier: :peer,
    job_preempt: :peer,
    breaker_control: :qualified,
    routing_mode: :peer,
    process_exec: :qualified,
    shell: :qualified,
    code_exec: :qualified,
    plan_mutation: :qualified,
    vendor_onboarding: :qualified,
    filesystem_write: :strong,
    soul_mutation: :strong,
    skill_mutation: :strong,
    governance: :strong,
    actor_spawn: :strong,
    credential: :strong
  }

  @governance_actions %{
    "graph_patch:erase" => :unanimous,
    "vision:verify" => :peer,
    "cascade:intervene" => :peer,
    "privilege:derogate" => :majority,
    "pipeline:override" => :strong,
    "audit:call" => :strong,
    "global_soul:amend" => :majority,
    "code_change:ratify" => :strong,
    "model_tier:escalate" => :qualified,
    "vendor_profile:route" => :strong
  }
  @action_route_strength %{
    {"global_soul:amend", "plane"} => :workgroup
  }
  @tool_action_strength %{
    "script_publish" => :workgroup,
    "routine_form:embed" => :workgroup,
    "global_soul" => :strong,
    "admit_actor" => :strong
  }
  @tool_instance_strength [
    %{
      action: "vendor_model",
      tier: :workgroup,
      pattern: {__MODULE__, :vision_model_pattern, []},
      note:
        "general-purpose calls naming one of the approved vision models: actors whose role " <>
          "is agentic vision work may hold a privilege for this without a vote; any other " <>
          "caller needs the workgroup tier's peer sign-offs. The privileged vision path (the vision-intake " <>
          "principal of Crane.Channels.Intake) does not go through this tool."
    },
    %{
      action: "code_act",
      tier: :workgroup,
      pattern: %{"capabilities" => {:contains, "subprocess"}},
      note:
        "a code_act run requesting the subprocess capability — two peer sign-offs on the specific request"
    },
    %{
      action: "code_act",
      tier: :workgroup,
      pattern: %{"capabilities" => {:contains, "network"}},
      note:
        "a code_act run requesting the network capability — two peer sign-offs; " <>
          "the egress firewall still bounds what 'network' can reach"
    },
    %{
      action: "code_act",
      tier: :workgroup,
      pattern: %{"sandbox" => "none"},
      note:
        "a code_act run outside the Landlock write scope — two peer sign-offs on " <>
          "the code that will write outside the workspace"
    }
  ]

  @default_peer_approvals 5
  @default_workgroup_approvals 2
  @default_min_supporters %{majority: 5, qualified: 5, strong: 6, unanimous: 7}

  @spec tiers() :: [atom()]
  def tiers, do: @tiers

  @spec rank(atom()) :: integer()
  def rank(:economic), do: -1
  def rank(:workgroup), do: 0
  def rank(:peer), do: 1
  def rank(:majority), do: 2
  def rank(:qualified), do: 3
  def rank(:strong), do: 4
  def rank(:unanimous), do: 5
  def rank(_), do: 4

  @spec of_class(atom()) :: atom()
  def of_class(class), do: Map.get(class_strength(), class, :strong)

  @spec of_reach([atom()]) :: atom()
  def of_reach([]), do: :peer

  def of_reach(classes) when is_list(classes) do
    strongest = classes |> Enum.max_by(&rank(of_class(&1))) |> of_class()

    if :vendor_egress in classes and Enum.all?(classes, &(&1 in @economic_covered)) and
         rank(strongest) <= rank(:peer) do
      :economic
    else
      strongest
    end
  end

  @spec economic?(atom()) :: boolean()
  def economic?(tier), do: tier == :economic

  @spec escalate(atom(), non_neg_integer()) :: atom()
  def escalate(tier, depth) when is_integer(depth) and depth > 0 do
    every = Application.get_env(:crane, :mandate_strength_escalate_every, 2)
    ladder = escalation_ladder(tier)
    cap = length(ladder) - 1

    case Enum.find_index(ladder, &(&1 == tier)) do
      nil -> tier
      idx -> Enum.at(ladder, min(idx + div(depth, every), cap))
    end
  end

  def escalate(tier, _depth), do: tier

  defp escalation_ladder(:majority), do: [:majority, :qualified, :strong]
  defp escalation_ladder(_tier), do: [:workgroup, :peer, :qualified, :strong]

  @spec reach_for(String.t(), map()) :: [atom()]
  def reach_for(action, instance) when is_binary(action) and is_map(instance) do
    case Permissions.manifest_for(action) do
      {:ok, %Manifest{} = m} ->
        lock_reach = m |> Manifest.matching_locks(instance) |> Enum.flat_map(& &1.reach)
        (m.reach ++ lock_reach) |> Enum.uniq() |> Enum.sort()

      :unclassified ->
        [:unclassified]

      :unknown_tool ->
        []
    end
  end

  @spec for_action(String.t(), map()) :: atom()
  def for_action(action, instance) when is_binary(action) and is_map(instance),
    do: for_action(action, instance, nil)

  @spec for_action(String.t(), map(), String.t() | nil) :: atom()
  def for_action(action, instance, route) when is_binary(action) and is_map(instance) do
    case route_tier(action, route) do
      nil -> derived_for_action(action, instance)
      tier -> tier
    end
  end

  @spec route_tier(String.t(), String.t() | nil) :: atom() | nil
  def route_tier(_action, nil), do: nil

  def route_tier(action, route) when is_binary(route),
    do: Map.get(action_route_strength(), {action, route})

  def route_tier(_action, _route), do: nil

  defp derived_for_action(action, instance) do
    assigned =
      [Map.get(tool_action_strength(), action) | instance_strengths(action, instance)]
      |> Enum.reject(&is_nil/1)

    case assigned do
      [_ | _] ->
        Enum.max_by(assigned, &rank/1)

      [] ->
        case Permissions.manifest_for(action) do
          {:ok, _} ->
            of_reach(reach_for(action, instance))

          :unclassified ->
            :strong

          :unknown_tool ->
            Map.get(governance_actions(), action, :strong)
        end
    end
  end

  @spec threshold(atom(), pos_integer()) :: {:quorum, map()} | {:economic, map()}
  def threshold(:economic, _size) do
    {:economic, %{gate: :vendor_budget, rule: :no_vote}}
  end

  def threshold(:workgroup, _size) do
    {:quorum, %{rule: :simple_majority, required: workgroup_approvals()}}
  end

  def threshold(:peer, _size) do
    {:quorum, %{rule: :simple_majority, required: peer_approvals()}}
  end

  def threshold(:majority, size) do
    floored(:majority, %{
      rule: :majority,
      required: max(ceil(size * tier_fraction(:majority, 0.5)), 1)
    })
  end

  def threshold(:qualified, size) do
    rule = Application.get_env(:crane, :mandate_petition_rule, :supermajority)
    fraction = Application.get_env(:crane, :mandate_petition_turnout_fraction, 0.5)
    floored(:qualified, %{rule: rule, required: max(ceil(size * fraction), 1)})
  end

  def threshold(:strong, size) do
    floored(:strong, %{
      rule: :supermajority,
      required: max(ceil(size * tier_fraction(:strong, 2 / 3)), 1)
    })
  end

  def threshold(:unanimous, size) do
    floored(:unanimous, %{
      rule: :unanimous,
      required: max(ceil(size * tier_fraction(:unanimous, 0.5)), 1)
    })
  end

  defp floored(tier, spec) do
    case min_supporters(tier) do
      n when is_integer(n) and n > 0 -> {:quorum, Map.put(spec, :min_assent, n)}
      _ -> {:quorum, spec}
    end
  end

  @spec min_supporters(atom()) :: pos_integer() | nil
  def min_supporters(tier), do: Map.get(min_supporters_table(), tier)

  def min_supporters_table do
    Map.merge(
      @default_min_supporters,
      Application.get_env(:crane, :mandate_strength_min_supporters, %{})
    )
  end

  @spec vote_roster_min(atom(), non_neg_integer()) :: non_neg_integer()
  def vote_roster_min(tier, base) when is_integer(base), do: max(base, min_supporters(tier) || 0)

  @spec min_roster(atom()) :: non_neg_integer()
  def min_roster(:economic), do: 0
  def min_roster(:workgroup), do: workgroup_approvals()
  def min_roster(:peer), do: peer_approvals()
  def min_roster(tier), do: vote_roster_min(tier, Crane.Mandate.Petition.min_roster_for_vote())

  @spec describe(atom()) :: String.t()
  def describe(:economic),
    do: "no vote: granted by the economic system iff VendorBudget is armed with calls remaining"

  def describe(:workgroup),
    do:
      "#{workgroup_approvals()} peer sign-offs, flat — a coordination sign-off by relevant " <>
        "specialists, not a security vote"

  def describe(:peer),
    do: "#{peer_approvals()} peer approvals, flat, regardless of electorate size"

  def describe(:majority),
    do:
      "more than half of a turnout of at least half the electorate (a tie fails)" <>
        floor_clause(:majority)

  def describe(:qualified),
    do: "two-thirds of a turnout of at least half the electorate" <> floor_clause(:qualified)

  def describe(:strong),
    do:
      "two-thirds of a turnout of at least two-thirds of the electorate" <> floor_clause(:strong)

  def describe(:unanimous),
    do: "no dissent, from a turnout of at least half the electorate" <> floor_clause(:unanimous)

  def describe(other), do: to_string(other)

  defp floor_clause(tier) do
    case min_supporters(tier) do
      n when is_integer(n) and n > 0 -> ", with at least #{n} supporters"
      _ -> ""
    end
  end

  @spec operator_signoff(String.t(), atom(), [atom()]) ::
          {:required, String.t()} | :internal_process
  def operator_signoff(action, strength, reach) when is_binary(action) and is_list(reach) do
    cond do
      Crane.Permissions.ChannelPolicy.held?(action) ->
        {:required, "structure: '#{action}' is on hold until the operator decides it"}

      rank(strength) > rank(:peer) ->
        {:required, "security/structure: the '#{strength}' tier (#{describe(strength)})"}

      reach == [] or :unclassified in reach ->
        {:required,
         "governance: '#{action}' is not a classified tool, so nothing bounds what it reaches"}

      Reach.rank(Reach.tier(reach)) > Reach.rank(:trusted) ->
        locked = Enum.filter(reach, &(Reach.rank(Reach.tier([&1])) > Reach.rank(:trusted)))

        {:required,
         "security: reaches #{Enum.map_join(locked, ", ", &inspect/1)}, locked on every channel"}

      true ->
        :internal_process
    end
  end

  @spec describe_in_force(atom(), String.t(), map()) :: String.t()
  def describe_in_force(strength, "arbiter", %{arbiter: arbiter, eligible: eligible}) do
    "the arbiter #{arbiter} decides alone (a quorum of one, not a vote): the '#{strength}' tier's " <>
      "own rule needs at least #{min_roster(strength)} eligible voters and this petitioner has #{eligible}"
  end

  def describe_in_force(strength, _regime, _info), do: describe(strength)

  def class_strength do
    Map.merge(@class_strength, Application.get_env(:crane, :mandate_strength_classes, %{}))
  end

  def governance_actions do
    Map.merge(@governance_actions, Application.get_env(:crane, :mandate_strength_actions, %{}))
  end

  def peer_approvals,
    do: Application.get_env(:crane, :mandate_strength_peer_approvals, @default_peer_approvals)

  def workgroup_approvals,
    do:
      Application.get_env(
        :crane,
        :mandate_strength_workgroup_approvals,
        @default_workgroup_approvals
      )

  def tool_action_strength do
    Map.merge(
      @tool_action_strength,
      Application.get_env(:crane, :mandate_strength_tool_actions, %{})
    )
  end

  def action_route_strength do
    Map.merge(
      @action_route_strength,
      Application.get_env(:crane, :mandate_strength_action_routes, %{})
    )
  end

  def tool_instance_strength do
    @tool_instance_strength ++ Application.get_env(:crane, :mandate_strength_tool_instances, [])
  end

  @spec vision_model_pattern() :: map()
  def vision_model_pattern do
    models = Crane.Vendor.ModelRegistry.greenlit(:vision_analysis) |> Enum.map(& &1.model)
    %{"model" => {:in, models}}
  end

  defp instance_strengths(action, instance) do
    tool_instance_strength()
    |> Enum.filter(&(&1.action == action))
    |> Enum.flat_map(fn entry ->
      case resolve_pattern(entry) do
        {:ok, pattern} ->
          if Crane.Tool.Lock.pattern_matches?(pattern, instance), do: [entry.tier], else: []

        :error ->
          require Logger

          Logger.error(
            "[mandate] per-instance strength entry for #{action} has an unresolvable " <>
              "pattern (#{inspect(entry[:pattern])}); it is NOT gating this call"
          )

          []
      end
    end)
  end

  defp resolve_pattern(%{pattern: {m, f, a}}) do
    case apply(m, f, a) do
      pattern when is_map(pattern) -> {:ok, pattern}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp resolve_pattern(%{pattern: pattern}) when is_map(pattern), do: {:ok, pattern}
  defp resolve_pattern(_), do: :error

  def unmapped_classes do
    Reach.classes() |> Map.keys() |> Enum.reject(&Map.has_key?(class_strength(), &1))
  end

  defp tier_fraction(tier, default) do
    Application.get_env(:crane, :mandate_strength_tiers, %{}) |> Map.get(tier, default)
  end
end
