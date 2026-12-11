# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.WithdrawalAlert do
  @moduledoc """
  Watches vendor catalogue refreshes for models that have newly been withdrawn. It compares
  the current withdrawn list with the one recorded by the previous refresh in the event log,
  then works out which routing roles those models belong to. For each newly withdrawn set it
  appends a vendor_model_withdrawn event and creates one board item, skipped if a pending item
  with the same source already exists. Roles are reported as emptied or thin, and the item is
  high priority when a role has no listed model or only one left. Absence from a listing is
  treated as a warning, not a retirement notice. Failures are logged and reported as quiet
  rather than raised. Setting the :mode config to :off disables the check.
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.EventLog
  alias Crane.Vendor.ModelRegistry

  @stream "vendor"
  @lookback 200

  @type outcome ::
          :off | :baseline | :quiet | {:alerted, [String.t()], %{String.t() => [String.t()]}}

  @spec new_withdrawals([String.t()] | nil, [String.t()]) :: :baseline | [String.t()]
  def new_withdrawals(nil, _current), do: :baseline

  def new_withdrawals(previous, current) when is_list(previous) and is_list(current) do
    seen = MapSet.new(previous)
    current |> Enum.reject(&MapSet.member?(seen, &1)) |> Enum.uniq() |> Enum.sort()
  end

  @spec previous_withdrawn(atom(), (-> term())) :: [String.t()] | nil
  def previous_withdrawn(profile, fetch \\ fn -> EventLog.fetch(@stream, @lookback) end) do
    name = to_string(profile)

    case fetch.() do
      {:ok, events, _} ->
        Enum.find_value(events, fn ev ->
          payload = Map.get(ev, :payload) || %{}

          if Map.get(ev, :type) == "vendor_catalog_refreshed" and field(payload, :profile) == name do
            case field(payload, :withdrawn) do
              list when is_list(list) -> list
              _ -> nil
            end
          end
        end)

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec routed_by(atom(), [String.t()]) :: %{String.t() => [String.t()]}
  def routed_by(profile, models) do
    wanted = MapSet.new(models)

    reasons(profile)
    |> Enum.filter(fn {m, _} -> MapSet.member?(wanted, m) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp reasons(profile) do
    weighted(profile, nil, "workhorse") ++
      weighted(profile, :stronger, "stronger") ++
      fallback_order(profile) ++
      vision_chain(profile) ++
      escalation(profile) ++
      profile_default(profile)
  end

  @spec roles(atom()) :: %{String.t() => [String.t()]}
  def roles(profile) do
    reasons(profile)
    |> Enum.group_by(
      fn {_m, r} -> r |> String.split([":", "#"], parts: 2) |> hd() end,
      &elem(&1, 0)
    )
    |> Map.new(fn {role, ms} -> {role, Enum.uniq(ms)} end)
    |> then(fn roles ->
      case roles do
        %{"profile_default" => d} ->
          Map.put(roles, "profile_default", Enum.uniq(d ++ Map.get(roles, "fallback_order", [])))

        _ ->
          roles
      end
    end)
  end

  @spec assess(%{String.t() => [String.t()]}, [String.t()], [String.t()]) ::
          %{emptied: %{String.t() => [String.t()]}, thin: %{String.t() => String.t()}}
  def assess(roles, new, current) do
    gone = MapSet.new(current)
    new = MapSet.new(new)

    touched = for {role, ms} <- roles, Enum.any?(ms, &MapSet.member?(new, &1)), do: {role, ms}

    Enum.reduce(touched, %{emptied: %{}, thin: %{}}, fn {role, ms}, acc ->
      case Enum.reject(ms, &MapSet.member?(gone, &1)) do
        [] -> put_in(acc, [:emptied, role], ms)
        [one] -> put_in(acc, [:thin, role], one)
        _ -> acc
      end
    end)
  end

  @spec observe(atom(), [String.t()] | nil, [String.t()], keyword()) :: outcome()
  def observe(profile, previous, current, opts \\ []) do
    if Keyword.get(opts, :mode, mode()) == :off do
      :off
    else
      case new_withdrawals(previous, current) do
        :baseline ->
          Logger.warning(
            "[withdrawal_alert] #{profile}: no previous withdrawn list to compare with " <>
              "(first refresh with an empty or unreadable store); baseline of #{length(current)} taken"
          )

          :baseline

        [] ->
          :quiet

        new ->
          routed = Keyword.get_lazy(opts, :routed, fn -> routed_by(profile, new) end)
          roles = Keyword.get_lazy(opts, :roles, fn -> roles(profile) end)
          alert(profile, new, routed, assess(roles, new, current), length(current), opts)
          {:alerted, new, routed}
      end
    end
  rescue
    e ->
      Logger.warning("[withdrawal_alert] #{profile}: check failed: #{Exception.message(e)}")
      :quiet
  catch
    :exit, reason ->
      Logger.warning("[withdrawal_alert] #{profile}: check failed: #{inspect(reason)}")
      :quiet
  end

  @spec urgent?(%{emptied: map(), thin: map()}) :: boolean()
  def urgent?(%{emptied: e, thin: t}), do: map_size(e) > 0 or map_size(t) > 0

  @spec source_id(atom(), [String.t()]) :: String.t()
  def source_id(profile, models),
    do: "vendor-withdrawn:#{profile}:#{Enum.join(Enum.sort(models), ",")}"

  @spec board_attrs(atom(), [String.t()], %{String.t() => [String.t()]}, %{
          emptied: map(),
          thin: map()
        }) :: map()
  def board_attrs(profile, models, routed, assessment \\ %{emptied: %{}, thin: %{}}) do
    lines =
      Enum.map_join(models, "\n", fn m ->
        case Map.get(routed, m) do
          nil ->
            "  - #{m}: not routed (registry/price-book entry only)"

          rs ->
            "  - #{m}: listed in #{Enum.join(rs, ", ")}; each of these skips a withdrawn model on its own"
        end
      end)

    role_lines =
      Enum.map(assessment.emptied, fn {role, ms} ->
        "  - #{role}: NO listed model left (had #{Enum.join(ms, ", ")}); it now falls back to its withdrawn members, fail-open"
      end) ++
        Enum.map(assessment.thin, fn {role, m} -> "  - #{role}: one listed model left (#{m})" end)

    roles_text =
      if role_lines == [],
        do: "Every role these models were in still has two or more listed models.",
        else: "Short of listed models now:\n" <> Enum.join(role_lines, "\n")

    urgent = urgent?(assessment)

    %{
      "title" =>
        "[vendor] #{profile} withdrew #{Enum.join(models, ", ")}" <>
          if(urgent, do: " (a role is short of models)", else: ""),
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => if(urgent, do: "high", else: "normal"),
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "system:vendor_withdrawal_alert",
      "source_id" => source_id(profile, models),
      "context" =>
        "The #{profile} catalogue refresh no longer lists these models, which crane still registers or prices " <>
          "(Crane.Vendor.Catalog.drift/1 `withdrawn`, new since the previous refresh):\n#{lines}\n#{roles_text}\n" <>
          "Absence from the listing is not a retirement notice: a model can be delisted and listed again, " <>
          "and a delisted model may keep answering for days or stop within hours.",
      "next_step" =>
        if(not urgent,
          do:
            "Nothing is routed to it any more. Leave the registry/price-book entries (they are what brings the " <>
              "model back when it is listed again) or retire them on purpose.",
          else:
            "A role is down to one listed model or none. Pick a measured, listed replacement for it " <>
              "(Catalog.drift/1 `unregistered` lists the candidates); until then it runs on what is left, fail-open."
        ),
      "tags" => ["crane", "vendor", "withdrawn", to_string(profile)]
    }
  end

  defp alert(profile, models, routed, assessment, count, opts) do
    append = Keyword.get(opts, :append, &EventLog.append/3)

    append.(@stream, "vendor_model_withdrawn", %{
      profile: to_string(profile),
      models: models,
      routed: routed,
      emptied: assessment.emptied,
      thin: assessment.thin,
      withdrawn_count: count
    })

    attrs = board_attrs(profile, models, routed, assessment)
    pending = Keyword.get(opts, :board_pending, &AddressBoard.all_pending/0)
    create = Keyword.get(opts, :board_create, &AddressBoard.create/1)

    if Enum.any?(pending.(), &(Map.get(&1, "source_id") == attrs["source_id"])) do
      :duplicate
    else
      case create.(attrs) do
        {:ok, item} ->
          Logger.warning(
            "[withdrawal_alert] #{profile}: #{Enum.join(models, ", ")} newly withdrawn -> #{item["id"]}"
          )

        {:error, reason} ->
          Logger.warning("[withdrawal_alert] #{profile}: board create failed: #{inspect(reason)}")
      end
    end
  end

  defp weighted(profile, tier_profile, label) do
    for {m, w} <- ModelRegistry.tier_weights(profile, :mid_tier_workhorse, tier_profile),
        w > 0,
        do: {m, "#{label}:#{w}"}
  rescue
    e ->
      Crane.FailSoft.record("withdrawal_alert.weighted", e)
      []
  end

  defp fallback_order(profile) do
    Application.get_env(:crane, Crane.Vendor.HealthGate, [])
    |> Keyword.get(:fallback_order, %{})
    |> Map.get(profile, [])
    |> Enum.with_index(1)
    |> Enum.map(fn {m, i} -> {m, "fallback_order##{i}"} end)
  rescue
    e ->
      Crane.FailSoft.record("withdrawal_alert.fallback_order", e)
      []
  end

  defp vision_chain(profile) do
    case Crane.ModelProfile.vision_models("vision-remote", prefer: false) do
      {:ok, %{chain: chain}} -> for {^profile, m} <- chain, do: {m, "vision_chain"}
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("withdrawal_alert.vision_chain", e)
      []
  end

  defp profile_default(profile) do
    case Crane.Vendor.Profiles.fetch(profile) do
      {:ok, %{default_model: m}} when is_binary(m) and m != "" -> [{m, "profile_default"}]
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("withdrawal_alert.profile_default", e)
      []
  end

  defp escalation(profile) do
    for e <- ModelRegistry.escalation_entries(profile), do: {e.model, "escalation"}
  rescue
    e ->
      Crane.FailSoft.record("withdrawal_alert.escalation", e)
      []
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, to_string(key)))

  @spec enabled?() :: boolean()
  def enabled?, do: mode() != :off

  defp mode, do: Application.get_env(:crane, __MODULE__, []) |> Keyword.get(:mode, :on)
end
