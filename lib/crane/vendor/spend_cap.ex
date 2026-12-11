# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.SpendCap do
  @moduledoc """
  Enforces hard per-profile spend ceilings, measured in micro-USD, for prepaid usage pots.
  Each capped profile has a lifetime limit and an optional rolling 24-hour limit, and spend
  already recorded since the cap's start date is seeded from the event store the first time a
  profile is seen or its start date changes. Callers reserve an estimated amount before work,
  then settle the actual amount or release the hold, so in-flight estimates count against the
  limits. Reservations are refused when a limit would be exceeded, when prior spend cannot be
  read, or when the server cannot be reached. Profiles without a spend cap pass through
  uncapped.
  - reserve/2 places a hold or returns a denial naming the window that was exceeded.
  - settle/2 records actual spend and removes the hold.
  - release/1 removes a hold without recording spend.
  - status/0 reports limit, spent, 24-hour spend, held amount, and remaining balance per
    profile.
  """

  use GenServer

  use Crane.Introspectable,
    name: "vendor_spend_cap",
    summary: "per-profile hard spend ceilings for prepaid pots: limit, spent, held, last 24 h",
    via: :status

  require Logger

  @day_ms 86_400_000

  @type token :: {:capped, atom(), reference()} | :uncapped
  @type denial :: %{
          profile: atom(),
          window: :lifetime | :daily | :total_unknown | :unavailable,
          limit: non_neg_integer() | nil,
          spent: non_neg_integer() | nil,
          held: non_neg_integer() | nil,
          requested: non_neg_integer()
        }

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @spec reserve(map(), non_neg_integer()) :: {:ok, token()} | {:error, {:spend_cap, denial()}}
  def reserve(profile, est_micro_usd)

  def reserve(%{spend_cap: %{} = cap, id: id}, est) when is_integer(est) and est >= 0 do
    GenServer.call(__MODULE__, {:reserve, id, normalize_cap(cap), est}, 30_000)
  catch
    :exit, _ ->
      {:error,
       {:spend_cap,
        %{profile: id, window: :unavailable, limit: nil, spent: nil, held: nil, requested: est}}}
  end

  def reserve(_profile, _est), do: {:ok, :uncapped}

  @spec settle(token(), non_neg_integer()) :: :ok
  def settle(:uncapped, _amount), do: :ok

  def settle({:capped, _id, _ref} = token, amount) when is_integer(amount) and amount >= 0 do
    GenServer.call(__MODULE__, {:settle, token, amount}, 30_000)
  catch
    :exit, _ -> :ok
  end

  @spec release(token()) :: :ok
  def release(:uncapped), do: :ok

  def release({:capped, _id, _ref} = token) do
    GenServer.call(__MODULE__, {:release, token}, 30_000)
  catch
    :exit, _ -> :ok
  end

  @spec status() :: map()
  def status, do: GenServer.call(__MODULE__, :status)

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(_opts), do: {:ok, %{profiles: %{}}}

  @impl true
  def handle_call({:reserve, id, cap, est}, _from, state) do
    case ensure_seeded(state, id, cap) do
      {:error, reason, state} ->
        Logger.error("[spend_cap] #{id}: spent total unreadable (#{inspect(reason)}) — refusing")
        {:reply, {:error, {:spend_cap, denial(id, :total_unknown, nil, nil, nil, est)}}, state}

      {:ok, p, state} ->
        now = now_ms()
        p = %{p | cap: cap, recent: prune(p.recent, now)}
        held = p.holds |> Map.values() |> Enum.sum()
        daily_spent = p.recent |> Enum.map(&elem(&1, 1)) |> Enum.sum()

        cond do
          p.settled + held + est > cap.limit ->
            Logger.warning(
              "[spend_cap] #{id}: lifetime cap reached (#{p.settled}+#{held}+#{est} > #{cap.limit})"
            )

            {:reply,
             {:error, {:spend_cap, denial(id, :lifetime, cap.limit, p.settled, held, est)}},
             put(state, id, p)}

          is_integer(cap.daily) and daily_spent + held + est > cap.daily ->
            Logger.warning(
              "[spend_cap] #{id}: 24h cap reached (#{daily_spent}+#{held}+#{est} > #{cap.daily})"
            )

            {:reply,
             {:error, {:spend_cap, denial(id, :daily, cap.daily, daily_spent, held, est)}},
             put(state, id, p)}

          true ->
            ref = make_ref()
            p = %{p | holds: Map.put(p.holds, ref, est)}
            {:reply, {:ok, {:capped, id, ref}}, put(state, id, p)}
        end
    end
  end

  def handle_call({:settle, {:capped, id, ref}, amount}, _from, state) do
    case Map.fetch(state.profiles, id) do
      {:ok, %{holds: holds} = p} when is_map_key(holds, ref) ->
        p = %{
          p
          | holds: Map.delete(holds, ref),
            settled: p.settled + amount,
            recent: [{now_ms(), amount} | p.recent]
        }

        {:reply, :ok, put(state, id, p)}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:release, {:capped, id, ref}}, _from, state) do
    case Map.fetch(state.profiles, id) do
      {:ok, p} -> {:reply, :ok, put(state, id, %{p | holds: Map.delete(p.holds, ref)})}
      :error -> {:reply, :ok, state}
    end
  end

  def handle_call(:status, _from, state) do
    now = now_ms()

    reply =
      Map.new(state.profiles, fn {id, p} ->
        recent = prune(p.recent, now)

        {id,
         %{
           limit_micro_usd: p.cap.limit,
           daily_micro_usd: p.cap.daily,
           since: p.cap.since,
           spent_micro_usd: p.settled,
           spent_24h_micro_usd: recent |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
           held_micro_usd: p.holds |> Map.values() |> Enum.sum(),
           remaining_micro_usd: max(p.cap.limit - p.settled, 0)
         }}
      end)

    {:reply, reply, state}
  end

  def handle_call(:reset, _from, _state), do: {:reply, :ok, %{profiles: %{}}}

  defp ensure_seeded(state, id, cap) do
    case Map.fetch(state.profiles, id) do
      {:ok, %{cap: %{since: since}} = p} when since == cap.since ->
        {:ok, p, state}

      _ ->
        case seed_fn().(id, cap.since) do
          {:ok, %{total: total, recent: recent}} when is_integer(total) and total >= 0 ->
            Logger.info(
              "[spend_cap] #{id}: seeded #{total} micro-USD spent since #{DateTime.to_iso8601(cap.since)}"
            )

            p = %{cap: cap, settled: total, recent: recent, holds: %{}}
            {:ok, p, put(state, id, p)}

          other ->
            {:error, other, state}
        end
    end
  end

  defp put(state, id, p), do: %{state | profiles: Map.put(state.profiles, id, p)}

  defp denial(id, window, limit, spent, held, est),
    do: %{profile: id, window: window, limit: limit, spent: spent, held: held, requested: est}

  defp prune(recent, now), do: Enum.filter(recent, fn {at, _} -> now - at < @day_ms end)

  defp now_ms, do: System.system_time(:millisecond)

  @doc false
  def normalize_cap(cap) do
    %{
      limit: Map.fetch!(cap, :limit_micro_usd),
      daily: Map.get(cap, :daily_micro_usd),
      since: parse_since(Map.fetch!(cap, :since))
    }
  end

  defp parse_since(%DateTime{} = dt), do: dt

  defp parse_since(iso) when is_binary(iso) do
    {:ok, dt, _} = DateTime.from_iso8601(iso)
    dt
  end

  defp seed_fn, do: Application.get_env(:crane, :spend_cap_seed_fn, &default_seed/2)

  @doc false
  def default_seed(profile_id, %DateTime{} = since) do
    base =
      "FROM eventstore.events e " <>
        "JOIN eventstore.stream_events se ON se.event_id = e.event_id " <>
        "JOIN eventstore.streams s ON s.stream_id = se.stream_id " <>
        "WHERE s.stream_uuid = 'cost:usage' AND e.event_type = 'metered' " <>
        "AND e.data->>'profile' = $1 AND e.created_at >= $2"

    p = Atom.to_string(profile_id)

    %{rows: [[total]]} =
      Crane.Repo.query!("SELECT coalesce(sum((e.data->>'micro_usd')::bigint), 0) " <> base, [
        p,
        since
      ])

    %{rows: rows} =
      Crane.Repo.query!(
        "SELECT e.created_at, (e.data->>'micro_usd')::bigint " <>
          base <> " AND e.created_at > now() - interval '24 hours'",
        [p, since]
      )

    recent =
      for [at, amount] <- rows,
          is_integer(amount),
          do: {DateTime.to_unix(at, :millisecond), amount}

    {:ok, %{total: to_int(total), recent: recent}}
  rescue
    e -> {:error, {:seed_failed, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:seed_failed, reason}}
  end

  defp to_int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp to_int(n) when is_integer(n), do: n
end
