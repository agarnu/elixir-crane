# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.RoleHealth do
  @moduledoc """
  Computes, for each vendor profile, how many usable models each routed role has. A model is
  usable when the vendor still lists it and the health gate does not hold it degraded. Roles
  are classed as ok, single, thin, or empty, and short roles are those that are thin or empty.
  Each observation is appended to the event log, kept for summaries, and may raise a board
  item for newly short roles. Observation can be switched off by configuration, and internal
  failures are recorded instead of crashing.
  - gauge/2 and state/2 classify each role from its configured and unavailable models
  - short/1 and exposure/1 list short roles and which models each depends on
  - transition/2 compares current short roles with the previous observation
  - observe/3 runs one observation and appends it to the event log
  - summary/0 and degraded_reasons/0 expose the latest per-profile rows
  """

  use Crane.Introspectable,
    name: "vendor_role_health",
    summary:
      "per vendor profile: the usable (listed and healthy) models of each routed role, which roles are short, and which roles one model's loss would make short. States: ok = two or more usable; single = set up with one model, and it is usable; thin = one usable, fewer than set up; empty = none usable",
    via: :summary

  require Logger

  alias Crane.AddressBoard
  alias Crane.EventLog
  alias Crane.Vendor.HealthGate
  alias Crane.Vendor.ModelRegistry
  alias Crane.Vendor.WithdrawalAlert

  @stream "vendor:roles"
  @lookback 60

  @type state :: :ok | :single | :thin | :empty
  @type entry :: %{
          configured: [String.t()],
          available: [String.t()],
          lost: %{String.t() => atom()},
          state: state()
        }
  @type gauge :: %{String.t() => entry()}

  @spec gauge(%{String.t() => [String.t()]}, %{String.t() => atom()}) :: gauge()
  def gauge(roles, unavailable) when is_map(roles) and is_map(unavailable) do
    for {role, models} <- roles, models != [], into: %{} do
      models = Enum.uniq(models)
      {available, gone} = Enum.split_with(models, &(not Map.has_key?(unavailable, &1)))

      {role,
       %{
         configured: models,
         available: available,
         lost: Map.new(gone, &{&1, Map.fetch!(unavailable, &1)}),
         state: state(length(models), length(available))
       }}
    end
  end

  @spec state(non_neg_integer(), non_neg_integer()) :: state()
  def state(_configured, available) when available >= 2, do: :ok
  def state(configured, 1) when configured == 1, do: :single
  def state(_configured, 1), do: :thin
  def state(_configured, 0), do: :empty

  @spec short(gauge()) :: %{String.t() => :thin | :empty}
  def short(gauge) do
    for {role, %{state: st}} <- gauge, st in [:thin, :empty], into: %{}, do: {role, st}
  end

  @spec exposure(gauge()) :: %{String.t() => [String.t()]}
  def exposure(gauge) do
    pairs =
      for {role, %{available: available}} <- gauge,
          length(available) in 1..2,
          m <- available,
          do: {m, role}

    pairs
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {m, roles} -> {m, Enum.sort(roles)} end)
  end

  @spec transition(%{String.t() => String.t()} | nil, %{String.t() => :thin | :empty}) ::
          %{raised: [String.t()], recovered: [String.t()]}
  def transition(previous, short_now) do
    before = previous || %{}

    raised = for {role, st} <- short_now, worse?(Map.get(before, role), st), do: role

    %{
      raised: Enum.sort(raised),
      recovered:
        for({role, _} <- before, not Map.has_key?(short_now, role), do: role) |> Enum.sort()
    }
  end

  defp worse?(nil, _now), do: true
  defp worse?("thin", :empty), do: true
  defp worse?(_was, _now), do: false

  @spec roles(atom()) :: %{String.t() => [String.t()]}
  def roles(profile) do
    Map.merge(seats(profile), WithdrawalAlert.roles(profile))
  end

  defp seats(profile) do
    %{
      "code_readers" =>
        seat("role_health.code_readers", fn -> Crane.Code.Readers.qualified(profile) end),
      "teaching_draw" =>
        seat("role_health.teaching_draw", fn ->
          of_profile(profile, Crane.Routing.TeachingDraw.models())
        end),
      "relation_reading" =>
        seat("role_health.relation_reading", fn ->
          of_profile(profile, Crane.Priors.RelationReading.draw_models() || [])
        end)
    }
    |> Map.reject(fn {_role, models} -> models == [] end)
  end

  defp seat(site, read) do
    read.()
  rescue
    e ->
      Crane.FailSoft.record(site, e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record(site, {:exit, reason})
      []
  end

  defp of_profile(profile, models) do
    Enum.filter(models, &match?({:ok, _}, ModelRegistry.fetch(profile, &1)))
  end

  @spec observe(atom(), String.t(), keyword()) :: :off | {:ok, map()} | {:error, term()}
  def observe(profile, trigger, opts \\ []) do
    if Keyword.get(opts, :mode, mode()) == :off do
      :off
    else
      {listing, withdrawn} = read_withdrawn(profile, opts)
      {gate, degraded} = read_degraded(profile, opts)
      roles = Keyword.get_lazy(opts, :roles, fn -> roles(profile) end)

      unavailable =
        Map.merge(Map.new(degraded, &{&1, :degraded}), Map.new(withdrawn, &{&1, :withdrawn}))

      gauge = gauge(roles, unavailable)
      short = short(gauge)
      complete = listing == :read and gate == :read

      previous = Keyword.get_lazy(opts, :previous, fn -> previous_short(profile) end)
      change = transition(previous, short)
      recovered = if complete, do: change.recovered, else: []
      covered = Keyword.get(opts, :covered, [])
      to_raise = change.raised -- covered

      row = %{
        profile: to_string(profile),
        trigger: trigger,
        complete: complete,
        inputs: %{listing: listing, gate: gate},
        roles: Map.new(gauge, fn {role, e} -> {role, row_entry(e)} end),
        short: short,
        raised: to_raise,
        covered: Enum.filter(covered, &Map.has_key?(short, &1)),
        recovered: recovered,
        short_if_lost: exposure(gauge)
      }

      Keyword.get(opts, :append, &EventLog.append/3).(@stream, "vendor_role_health", row)
      keep(profile, row)

      if to_raise != [], do: raise_item(profile, gauge, to_raise, opts)

      if recovered != [],
        do:
          Logger.info("[role_health] #{profile}: no longer short: #{Enum.join(recovered, ", ")}")

      {:ok, row}
    end
  rescue
    e ->
      Crane.FailSoft.record("role_health.observe", e)
      {:error, Exception.message(e)}
  catch
    :exit, reason ->
      Crane.FailSoft.record("role_health.observe", {:exit, reason})
      {:error, {:exit, reason}}
  end

  @spec after_refresh(atom(), [String.t()], term()) :: :off | {:ok, map()} | {:error, term()}
  def after_refresh(profile, withdrawn, alert_outcome) do
    if mode() == :off do
      :off
    else
      covered =
        case alert_outcome do
          {:alerted, new, _routed} ->
            a = WithdrawalAlert.assess(WithdrawalAlert.roles(profile), new, withdrawn)
            Map.keys(a.emptied) ++ Map.keys(a.thin)

          _ ->
            []
        end

      observe(profile, "refresh", withdrawn: withdrawn, covered: covered)
    end
  rescue
    e ->
      Crane.FailSoft.record("role_health.after_refresh", e)
      {:error, Exception.message(e)}
  end

  @spec changed(atom(), :degraded | :reinstated, String.t()) :: :ok
  def changed(profile, change, model) do
    if mode() != :off do
      Task.Supervisor.start_child(Crane.Background.TaskSupervisor, fn ->
        observe(profile, "#{change}:#{model}")
      end)
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("role_health.changed", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("role_health.changed", {:exit, reason})
      :ok
  end

  @spec summary() :: %{String.t() => map()}
  def summary do
    for profile <- Crane.Vendor.Profiles.configured_ids(),
        row = :persistent_term.get({__MODULE__, profile}, nil),
        into: %{},
        do: {to_string(profile), row}
  end

  @spec degraded_reasons() :: [String.t()]
  def degraded_reasons do
    for {profile, %{short: short, roles: roles}} <- summary(), {role, st} <- short do
      e = Map.get(roles, role, %{})
      usable = Map.get(e, :usable, [])

      "vendor role short: #{profile}/#{role} #{st}, #{length(usable)} of #{length(Map.get(e, :configured, []))} usable" <>
        if(usable == [], do: "", else: " (#{Enum.join(usable, ", ")})")
    end
    |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("role_health.degraded_reasons", e)
      []
  end

  @spec reset() :: :ok
  def reset do
    for profile <- Crane.Vendor.Profiles.configured_ids(),
        do: :persistent_term.erase({__MODULE__, profile})

    :ok
  end

  @spec enabled?() :: boolean()
  def enabled?, do: mode() != :off

  @spec previous_short(atom(), (-> term())) :: %{String.t() => String.t()} | nil
  def previous_short(profile, fetch \\ fn -> EventLog.fetch(@stream, @lookback) end) do
    name = to_string(profile)

    case fetch.() do
      {:ok, events, _} ->
        Enum.find_value(events, fn ev ->
          payload = Map.get(ev, :payload) || %{}

          if Map.get(ev, :type) == "vendor_role_health" and field(payload, :profile) == name and
               field(payload, :complete) == true do
            case field(payload, :short) do
              %{} = short -> Map.new(short, fn {role, st} -> {to_string(role), to_string(st)} end)
              _ -> nil
            end
          end
        end)

      _ ->
        nil
    end
  rescue
    e ->
      Crane.FailSoft.record("role_health.previous_short", e)
      nil
  catch
    :exit, reason ->
      Crane.FailSoft.record("role_health.previous_short", {:exit, reason})
      nil
  end

  @spec source_id(atom(), gauge(), [String.t()]) :: String.t()
  def source_id(profile, gauge, raised) do
    "vendor-role-short:#{profile}:" <>
      Enum.map_join(Enum.sort(raised), ",", &"#{&1}=#{gauge[&1].state}")
  end

  @spec board_attrs(atom(), gauge(), [String.t()]) :: map()
  def board_attrs(profile, gauge, raised) do
    exposure = exposure(gauge)
    raised = Enum.sort(raised)
    entries = Enum.map(raised, &gauge[&1])

    lines =
      Enum.map_join(raised, "\n", fn role ->
        e = gauge[role]
        n = length(e.configured)

        usable =
          case e.available do
            [] ->
              "no usable model of #{n} configured; it now runs on the unavailable ones, fail-open"

            [m] ->
              "one usable model of #{n} configured, #{m}" <> also_carries(m, role, exposure)

            ms ->
              "usable: #{Enum.join(ms, ", ")}"
          end

        "  - #{role}: #{usable}. Lost: " <>
          Enum.map_join(e.lost, "; ", fn {m, why} -> "#{m} #{lost_because(why)}" end)
      end)

    one? = length(raised) == 1

    down_to =
      cond do
        Enum.all?(entries, &(&1.available == [])) ->
          if(one?, do: "has", else: "have") <> " no usable model"

        Enum.any?(entries, &(&1.available == [])) ->
          if(one?, do: "is", else: "are each") <> " down to one usable model or none"

        true ->
          if(one?, do: "is", else: "are each") <> " down to one usable model"
      end

    reasons = entries |> Enum.flat_map(&Map.values(&1.lost)) |> Enum.uniq()

    %{
      "title" => "[vendor] #{profile}: #{Enum.join(raised, ", ")} short of usable models",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "high",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "system:vendor_role_health",
      "source_id" => source_id(profile, gauge, raised),
      "context" =>
        "On the #{profile} profile, #{if(one?, do: "a role", else: "#{length(raised)} roles")} #{down_to} " <>
          "(usable = listed by the vendor and not held degraded by the health gate):\n#{lines}\n" <>
          "Nothing has failed yet and routing has not changed: every draw and chain already steps past an " <>
          "unavailable model, and uses the unavailable ones, fail-open, only when nothing else is left. " <>
          "This is the warning that one more loss would leave a role with nothing usable.",
      "next_step" =>
        Enum.join(
          Enum.reject(
            [
              if(:degraded in reasons,
                do:
                  "A model held degraded may clear without anyone acting: the reason is on the `vendor:health` stream " <>
                    "(`model_degraded`), it is probed again 3 days after it was degraded or last probed, and a probe " <>
                    "that answers reinstates it. `HealthGate.reinstatement_probe({profile, model}, force: true)` " <>
                    "runs that probe now (one billed call)."
              ),
              if(:withdrawn in reasons,
                do:
                  "A model the vendor no longer lists comes back by itself if it is listed again."
              ),
              "If a role should not stay short, pick a measured, listed replacement for each short role: " <>
                "`Catalog.drift/1` `unregistered` lists what the vendor offers that crane has not registered, and " <>
                "registering one is the operator's sign-off."
            ],
            &is_nil/1
          ),
          " "
        ),
      "tags" => ["crane", "vendor", "role-health", to_string(profile)]
    }
  end

  defp lost_because(:withdrawn), do: "is no longer listed by the vendor"
  defp lost_because(:degraded), do: "is held degraded by the health gate"
  defp lost_because(other), do: "is unavailable (#{other})"

  defp also_carries(model, role, exposure) do
    case Map.get(exposure, model, []) -- [role] do
      [] ->
        ""

      others ->
        " (#{Enum.join(others, ", ")} also depend on it: each has two usable models or fewer)"
    end
  end

  defp row_entry(e),
    do: %{configured: e.configured, usable: e.available, lost: e.lost, state: e.state}

  defp keep(profile, row) do
    :persistent_term.put(
      {__MODULE__, profile},
      Map.put(row, :at, DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601())
    )
  end

  defp raise_item(profile, gauge, raised, opts) do
    attrs = board_attrs(profile, gauge, raised)
    pending = Keyword.get(opts, :board_pending, &AddressBoard.all_pending/0)
    create = Keyword.get(opts, :board_create, &AddressBoard.create/1)

    if Enum.any?(pending.(), &(Map.get(&1, "source_id") == attrs["source_id"])) do
      :duplicate
    else
      case create.(attrs) do
        {:ok, item} ->
          Logger.warning(
            "[role_health] #{profile}: #{Enum.join(raised, ", ")} short of usable models -> #{item["id"]}"
          )

        {:error, reason} ->
          Logger.warning("[role_health] #{profile}: board create failed: #{inspect(reason)}")
      end
    end
  end

  defp read_withdrawn(profile, opts) do
    case Keyword.fetch(opts, :withdrawn) do
      {:ok, list} when is_list(list) ->
        {:read, list}

      _ ->
        case Crane.Vendor.Catalog.drift(profile) do
          {:ok, %{withdrawn: list}} when is_list(list) -> {:read, list}
          _ -> {:unknown, []}
        end
    end
  catch
    :exit, _ -> {:unknown, []}
  end

  defp read_degraded(profile, opts) do
    case Keyword.fetch(opts, :degraded) do
      {:ok, list} when is_list(list) ->
        {:read, list}

      _ ->
        {:read, for({{^profile, model}, %{status: :degraded}} <- HealthGate.status(), do: model)}
    end
  catch
    :exit, _ -> {:unknown, []}
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, to_string(key)))

  defp mode, do: Application.get_env(:crane, __MODULE__, []) |> Keyword.get(:mode, :on)
end
