# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Delegation.Authority do
  @moduledoc """
  Decides how far delegated jobs may use tools as their delegation depth grows. Each tool's
  static reach yields a number of free hops, and the module determines the depth at which a
  call is denied unless a mandate or a direct internal authority extends it. It also computes
  the depth, inherited effects, and inherited mandates for a child job, along with the hop
  budget a mandate receives.
  - free_hops_table/0, max_hops_table/0, max_derivations/0, authority_bonus_hops/0: limits and
    tables that can be overridden through the :crane application environment.
  - depth_denial/5 and depth_denial_for_job/3: return a denial with an explanatory message
    when a tool call exceeds its free hops at the current depth.
  - provision_child/3: computes the child's depth, merged completed effects, and mandates
    inherited by the child actor.
  - hop_budget/1: returns the maximum hops for a mandate, based on the tier of its action.
  """

  require Logger

  alias Crane.{ContextBuffer, Mandate, Permissions}
  alias Crane.Jobs.EffectLedger
  alias Crane.Mandate.{Registry, Strength}
  alias Crane.Permissions.ChannelPolicy
  @class_free_hops %{media_out: 1, actor_spawn: 1, delegation: 2}
  @tier_max_hops %{
    workgroup: 3,
    peer: 3,
    majority: 2,
    qualified: 2,
    strong: 1,
    unanimous: 0,
    economic: 0
  }
  @max_derivations 3
  @authority_bonus_hops 1

  @spec free_hops_table() :: %{atom() => non_neg_integer()}
  def free_hops_table do
    Map.merge(@class_free_hops, Application.get_env(:crane, :authority_free_hops, %{}))
  end

  @spec max_hops_table() :: %{atom() => non_neg_integer()}
  def max_hops_table do
    Map.merge(@tier_max_hops, Application.get_env(:crane, :mandate_max_hops, %{}))
  end

  @spec max_derivations() :: non_neg_integer()
  def max_derivations do
    Application.get_env(:crane, :mandate_max_derivations, @max_derivations)
  end

  @spec authority_bonus_hops() :: non_neg_integer()
  def authority_bonus_hops do
    Application.get_env(:crane, :authority_bonus_hops, @authority_bonus_hops)
  end

  @spec hop_cost(:reasoning | :executor) :: non_neg_integer()
  def hop_cost(:executor), do: 0
  def hop_cost(_reasoning), do: 1

  @spec depth_of(String.t() | nil) :: non_neg_integer()
  def depth_of(job_id) when is_binary(job_id) do
    case safe_meta(job_id)[:delegation_depth] do
      d when is_integer(d) and d >= 0 -> d
      _ -> 0
    end
  end

  def depth_of(_), do: 0

  @spec free_hops(String.t()) :: non_neg_integer() | nil
  def free_hops(tool_name) when is_binary(tool_name) do
    case Permissions.manifest_for(tool_name) do
      {:ok, m} ->
        table = free_hops_table()

        (m.reach ++ Enum.flat_map(m.locks, & &1.reach))
        |> Enum.uniq()
        |> Enum.map(&Map.get(table, &1))
        |> Enum.reject(&is_nil/1)
        |> case do
          [] -> nil
          hops -> Enum.min(hops)
        end

      _ ->
        nil
    end
  end

  @spec depth_denial(String.t(), map(), non_neg_integer(), String.t() | nil, keyword()) ::
          nil | {non_neg_integer(), String.t()}
  def depth_denial(tool_name, params, depth, principal, opts \\ [])
      when is_binary(tool_name) and is_integer(depth) do
    with free when is_integer(free) <- free_hops(tool_name),
         true <- depth > free,
         {:error, _} <- Registry.check(tool_name, params || %{}, principal),
         :denied <- authority_extension(tool_name, params, free, depth, principal, opts) do
      {free, denial_message(tool_name, free, depth, principal, opts)}
    else
      _ -> nil
    end
  end

  @spec depth_denial_for_job(String.t() | nil, String.t(), map()) ::
          nil | {non_neg_integer(), String.t()}
  def depth_denial_for_job(job_id, tool_name, params) do
    case depth_of(job_id) do
      0 ->
        nil

      depth ->
        meta = safe_meta(job_id)

        depth_denial(tool_name, params, depth, meta[:actor_id],
          channel: meta[:channel],
          job_id: job_id
        )
    end
  end

  defp authority_extension(tool_name, params, free, depth, principal, opts) do
    if direct_authority?(principal, opts) and depth <= free + authority_bonus_hops() do
      if Keyword.get(opts, :record, true) do
        record_extension(tool_name, params, free, depth, principal, opts)
      end

      :extended
    else
      :denied
    end
  end

  defp direct_authority?(principal, opts) do
    case Keyword.fetch(opts, :channel) do
      {:ok, channel} -> Mandate.authority?(principal) and ChannelPolicy.internal?(channel)
      :error -> false
    end
  end

  defp record_extension(tool_name, params, free, depth, principal, opts) do
    Registry.note_authority_bypass(%{
      principal: principal,
      authority: principal,
      action: tool_name,
      instance: audit_params(params),
      job: Keyword.get(opts, :job_id),
      reason:
        "authority extended a static grant past its free hops (#{free}) to delegation depth " <>
          "#{depth} with no mandate",
      democratic_reversal: false,
      delegation_depth: depth,
      free_hops: free
    })

    Logger.warning(
      "[authority] #{principal} extended '#{tool_name}' past #{free} free hop(s) to depth " <>
        "#{depth} on an internal call — audit required"
    )

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp audit_params(params) when is_map(params) do
    params
    |> Map.drop(["__job_id__"])
    |> Enum.take(8)
    |> Map.new(fn {k, v} -> {to_string(k), truncate(v)} end)
  end

  defp audit_params(_), do: %{}

  defp truncate(v) when is_binary(v) and byte_size(v) > 120, do: binary_part(v, 0, 120) <> "…"
  defp truncate(v) when is_binary(v), do: v
  defp truncate(v), do: inspect(v)

  defp denial_message(tool_name, free, depth, principal, opts) do
    spent =
      if direct_authority?(principal, opts) do
        " Your standing as a direct authority already extended this by " <>
          "#{authority_bonus_hops()} hop(s) beyond the static grant, under audit; that " <>
          "extension is spent at this depth."
      else
        ""
      end

    route =
      if is_binary(principal) and principal != "" do
        " — or, if acting from here is genuinely necessary, a mandate whose key fits this " <>
          "exact use opens it (request_mandate, or one inherited from your delegating job)."
      else
        ". This job carries no actor identity, so it cannot hold or petition for a mandate " <>
          "either; returning your result is the only move that can succeed."
      end

    "tool '#{tool_name}' carries authority that decays with delegation depth: it is " <>
      "statically reachable down to #{free} delegation hop(s), and this job runs at depth " <>
      "#{depth}.#{spent} Retrying with different parameters will fail identically. Finish and " <>
      "return your result via done — the job that delegated to you holds the authority to act " <>
      "on it" <> route
  end

  @spec provision_child(String.t(), String.t() | nil, keyword()) :: %{
          depth: non_neg_integer(),
          completed_effects: [map()],
          effect_provenance: %{
            inherited: non_neg_integer(),
            own: non_neg_integer(),
            merged: non_neg_integer()
          },
          inherited: [String.t()]
        }
  def provision_child(parent_job_id, child_actor, opts \\ []) do
    meta = safe_meta(parent_job_id)
    parent_depth = if is_integer(meta[:delegation_depth]), do: meta[:delegation_depth], else: 0
    depth = parent_depth + hop_cost(Keyword.get(opts, :hop_kind, :reasoning))

    {effects, provenance} = lineage_effects(parent_job_id, meta)

    %{
      depth: depth,
      completed_effects: effects,
      effect_provenance: provenance,
      inherited: inherit_mandates(parent_job_id, meta[:actor_id], child_actor)
    }
  end

  defp lineage_effects(parent_job_id, meta) do
    inherited =
      case meta[:completed_effects] do
        effects when is_list(effects) -> effects
        _ -> []
      end

    own =
      try do
        EffectLedger.completed(ContextBuffer.get(parent_job_id))
      rescue
        e ->
          Crane.FailSoft.record("authority.lineage_effects", e)
          []
      catch
        :exit, reason ->
          Crane.FailSoft.record("authority.lineage_effects", {:exit, reason})
          []
      end

    merged =
      Enum.uniq_by(inherited ++ own, &{&1[:tool] || &1["tool"], &1[:identity] || &1["identity"]})

    {merged, %{inherited: length(inherited), own: length(own), merged: length(merged)}}
  end

  @travelling_cycles [:job, :window, :pipeline]

  @spec travelling_cycles() :: [atom()]
  def travelling_cycles, do: @travelling_cycles

  defp inherit_mandates(parent_job_id, parent_actor, child_actor)
       when is_binary(parent_actor) and is_binary(child_actor) and parent_actor != child_actor do
    now = DateTime.utc_now()

    Registry.list(holder: parent_actor, status: :active)
    |> Enum.filter(fn m -> Crane.Mandate.live?(m, now) and m.cycle.type in @travelling_cycles end)
    |> Enum.flat_map(fn m ->
      case Registry.inherit(m.id, %{
             holder: child_actor,
             cycle: %{type: :job, ref: parent_job_id},
             max_hops: hop_budget(m),
             max_derivations: max_derivations(),
             by: parent_actor
           }) do
        {:ok, child} ->
          Logger.info(
            "[authority] mandate #{m.id} (#{m.action}) inherited as #{child.id} by " <>
              "#{child_actor} at hop #{child.hops}"
          )

          [child.id]

        {:error, reason} ->
          Logger.debug("[authority] mandate #{m.id} not inherited: #{inspect(reason)}")
          []
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("authority.inherit_mandates", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("authority.inherit_mandates", {:exit, reason})
      []
  end

  defp inherit_mandates(_parent_job_id, _parent_actor, _child_actor), do: []

  @spec hop_budget(Crane.Mandate.t()) :: non_neg_integer()
  def hop_budget(%Crane.Mandate{action: action}) do
    tier =
      case Permissions.manifest_for(action) do
        {:ok, m} ->
          (m.reach ++ Enum.flat_map(m.locks, & &1.reach)) |> Enum.uniq() |> Strength.of_reach()

        :unclassified ->
          :strong

        :unknown_tool ->
          Map.get(Strength.governance_actions(), action, :strong)
      end

    Map.get(max_hops_table(), tier, 0)
  end

  defp safe_meta(job_id) when is_binary(job_id) do
    ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("authority.safe_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("authority.safe_meta", {:exit, reason})
      %{}
  end

  defp safe_meta(_), do: %{}
end
