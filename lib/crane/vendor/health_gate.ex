# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.HealthGate do
  @moduledoc """
  Tracks per-vendor model health for the orchestration system, keyed by a profile and model
  pair. A pair moves from healthy to degraded after a run of broken or withdrawn responses, or
  on an explicit degrade call, and returns to healthy when a reinstatement probe receives
  valid content. Callers can resolve a model through a configured fallback order. Transitions
  are appended to the vendor health event stream, and state can be rehydrated from that stream
  on start.
  - resolve_model/3 and resolve_model_excluding/4 return a usable model or all_models_degraded
  - record_result/4 counts broken and gone responses against the threshold
  - reinstatement_probe/2 and tick/1 run probes for degraded pairs
  - configure/2 and status/1 adjust and report threshold, fallback order and reinstatement
    delay
  """

  use GenServer

  use Crane.Introspectable,
    name: "vendor_health_gate",
    summary: "per-vendor health: which profiles are open, degraded or tripped",
    via: :status

  require Logger

  alias Crane.EventLog

  @default_threshold 3
  @rehydrate_window 2_000
  @default_reinstate_after_ms 3 * 24 * 60 * 60 * 1000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec classify_content(String.t() | nil) :: :ok | :broken
  def classify_content(nil), do: :broken

  def classify_content(content) when is_binary(content) do
    if String.trim(content) == "", do: :broken, else: :ok
  end

  @spec record_result(atom(), String.t(), :ok | :broken | :gone) :: :ok
  def record_result(server \\ __MODULE__, profile_id, model, result)

  def record_result(server, profile_id, model, result) when result in [:ok, :broken, :gone] do
    GenServer.cast(server, {:record, {profile_id, model}, result})
  end

  @spec resolve_model(atom(), String.t()) :: {:ok, String.t()} | {:error, :all_models_degraded}
  def resolve_model(server \\ __MODULE__, profile_id, model) do
    GenServer.call(server, {:resolve, profile_id, model})
  end

  @spec resolve_model_excluding(atom(), String.t(), [String.t()]) ::
          {:ok, String.t()} | {:error, :all_models_degraded}
  def resolve_model_excluding(server \\ __MODULE__, profile_id, model, exclude)
      when is_list(exclude) do
    GenServer.call(server, {:resolve, profile_id, model, exclude})
  end

  @spec degrade(atom(), String.t(), term()) :: :ok
  def degrade(server \\ __MODULE__, profile_id, model, reason) do
    GenServer.call(server, {:degrade, {profile_id, model}, reason})
  end

  @spec reinstatement_probe({atom(), String.t()}, keyword()) ::
          {:ok, :reinstated | :still_broken} | {:error, term()}
  def reinstatement_probe(pair, opts \\ [])

  def reinstatement_probe({profile_id, model} = pair, opts)
      when is_atom(profile_id) and is_binary(model) do
    server = Keyword.get(opts, :server, __MODULE__)

    with {:ok, {:due, claim}} <-
           GenServer.call(server, {:probe_due?, pair, Keyword.get(opts, :force, false)}) do
      probe_fn = Keyword.get(opts, :probe_fn, fn -> default_probe(pair) end)

      case probe_fn.() do
        {:error, {:not_probed, reason}} ->
          GenServer.call(server, {:probe_unclaim, pair, claim})
          {:error, {:not_probed, reason}}

        {:ok, content} ->
          GenServer.call(server, {:probe_result, pair, classify_content(content)})

        {:error, _reason} ->
          GenServer.call(server, {:probe_result, pair, :broken})
      end
    end
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    opts = Keyword.delete(opts, :force)

    degraded =
      for {pair, %{status: :degraded}} <- status(server), do: pair

    results = Enum.map(degraded, &{&1, probe_one(&1, opts)})

    count = fn pred -> Enum.count(results, fn {_, r} -> pred.(r) end) end

    raised =
      for {{profile_id, model}, {:raised, msg}} <- results, do: "#{profile_id}/#{model}: #{msg}"

    %{
      examined: length(degraded),
      probed: count.(&match?({:ok, _}, &1)),
      reinstated: count.(&(&1 == {:ok, :reinstated})),
      still_broken: count.(&(&1 == {:ok, :still_broken})),
      not_due: count.(&match?({:error, {:not_due, _}}, &1)),
      not_probed: count.(&match?({:error, {:not_probed, _}}, &1))
    }
    |> then(&if(raised == [], do: &1, else: Map.put(&1, :error, Enum.join(raised, "; "))))
  rescue
    e ->
      Logger.warning("[health_gate] reinstatement tick failed: #{Exception.message(e)}")
      %{examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[health_gate] reinstatement tick exited: #{inspect(reason)}")
      %{examined: 0, error: "exit: #{inspect(reason)}"}
  end

  defp probe_one(pair, opts) do
    reinstatement_probe(pair, opts)
  rescue
    e ->
      Logger.warning(
        "[health_gate] reinstatement probe raised for #{inspect(pair)}: #{Exception.message(e)}"
      )

      {:raised, Exception.message(e)}
  catch
    kind, reason -> {:raised, "#{kind}: #{inspect(reason)}"}
  end

  @spec note_relisted(atom(), [String.t()]) :: :ok
  def note_relisted(server \\ __MODULE__, profile_id, models)
      when is_atom(profile_id) and is_list(models) do
    GenServer.cast(server, {:relisted, profile_id, models})
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  def configure(server \\ __MODULE__, opts),
    do: GenServer.call(server, {:configure, Map.new(opts)})

  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  @impl true
  def init(opts) do
    config = Application.get_env(:crane, __MODULE__, [])

    threshold = Keyword.get(opts, :threshold, Keyword.get(config, :threshold, @default_threshold))

    reinstate_after_ms =
      Keyword.get(
        opts,
        :reinstate_after_ms,
        Keyword.get(config, :reinstate_after_ms, @default_reinstate_after_ms)
      )

    fallback_order =
      Keyword.get(opts, :fallback_order, Keyword.get(config, :fallback_order, %{}))

    initial_degraded =
      Keyword.get(opts, :initial_degraded, Keyword.get(config, :initial_degraded, []))

    models =
      Map.new(initial_degraded, fn {profile_id, model} ->
        Logger.info(
          "[health_gate] #{profile_id}/#{model} seeded DEGRADED from config (initial_degraded)"
        )

        {{profile_id, model}, degraded_entry(:initial_degraded, reinstate_after_ms)}
      end)

    state = %{
      threshold: threshold,
      reinstate_after_ms: reinstate_after_ms,
      fallback_order: fallback_order,
      models: models
    }

    if Keyword.get(opts, :rehydrate, Keyword.get(config, :rehydrate, false)),
      do: {:ok, state, {:continue, :rehydrate}},
      else: {:ok, state}
  end

  @impl true
  def handle_continue(:rehydrate, state) do
    events = EventLog.recent("vendor:health", @rehydrate_window)

    if length(events) >= @rehydrate_window,
      do:
        Logger.warning(
          "[health_gate] rehydrate read a full window of #{@rehydrate_window} events — older degradations not restored"
        )

    restored = rehydrate(events, state.reinstate_after_ms)
    {:noreply, %{state | models: Map.merge(restored, state.models)}}
  end

  @doc false
  def rehydrate(events, reinstate_after_ms, now_wall \\ System.system_time(:millisecond)) do
    now_mono = System.monotonic_time(:millisecond)

    events
    |> Enum.filter(
      &(&1.type in ["model_degraded", "model_reinstated", "model_probe_failed", "model_relisted"])
    )
    |> Enum.reduce(%{}, fn e, acc ->
      with %{} = pl <- e.payload,
           profile when is_atom(profile) and not is_nil(profile) <-
             profile_atom(pl["profile"] || pl[:profile]),
           model when is_binary(model) <- pl["model"] || pl[:model] do
        pair = {profile, model}
        seen = Map.get(acc, pair, %{verdict: nil, since: []})

        cond do
          seen.verdict != nil ->
            acc

          e.type in ["model_degraded", "model_reinstated"] ->
            Map.put(acc, pair, %{seen | verdict: e})

          true ->
            Map.put(acc, pair, %{seen | since: seen.since ++ [e]})
        end
      else
        _ -> acc
      end
    end)
    |> Enum.flat_map(fn
      {pair, %{verdict: %{type: "model_degraded", payload: pl, at: at}, since: since}} ->
        reason = pl["reason"] || pl[:reason] || "rehydrated"

        Logger.info(
          "[health_gate] #{inspect(pair)} rehydrated DEGRADED from the store (#{reason})"
        )

        probes = Enum.count(since, &(&1.type == "model_probe_failed"))

        due_wall =
          case since do
            [%{type: "model_relisted"} | _] ->
              now_wall

            [%{type: "model_probe_failed", at: probed_at} | _] ->
              wall_ms(probed_at, now_wall) + reinstate_after_ms

            _ ->
              wall_ms(at, now_wall) + reinstate_after_ms
          end

        entry = degraded_entry("rehydrated:#{reason}", 0)
        [{pair, %{entry | probes: probes, probe_after: now_mono + max(0, due_wall - now_wall)}}]

      _ ->
        []
    end)
    |> Map.new()
  rescue
    e ->
      Logger.warning("[health_gate] rehydrate failed: #{Exception.message(e)}")
      %{}
  end

  defp profile_atom(p) when is_atom(p), do: p

  defp profile_atom(p) when is_binary(p),
    do: Enum.find(Crane.Vendor.Profiles.configured_ids(), &(Atom.to_string(&1) == p))

  defp profile_atom(_), do: nil

  defp wall_ms(%DateTime{} = at, _now), do: DateTime.to_unix(at, :millisecond)

  defp wall_ms(%NaiveDateTime{} = at, _now),
    do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)

  defp wall_ms(_at, now), do: now

  @impl true
  def handle_cast({:record, pair, result}, state) do
    entry = Map.get(state.models, pair, new_entry())

    entry =
      case result do
        :ok ->
          %{entry | consecutive_broken: 0}

        broken when broken in [:broken, :gone] ->
          %{
            entry
            | consecutive_broken: entry.consecutive_broken + 1,
              broken_total: entry.broken_total + 1
          }
      end

    entry =
      if result == :gone and entry.status == :healthy do
        {profile_id, model} = pair

        Logger.warning(
          "[health_gate] #{profile_id}/#{model} DEGRADED — model_not_found and withdrawn from the catalogue"
        )

        emit("model_degraded", pair, %{
          reason: :model_not_found_and_withdrawn,
          streak: entry.consecutive_broken
        })

        role_health(pair, :degraded)
        to_degraded(entry, :model_not_found_and_withdrawn, state.reinstate_after_ms)
      else
        entry
      end

    entry =
      if entry.status == :healthy and entry.consecutive_broken >= state.threshold do
        {profile_id, model} = pair

        Logger.warning(
          "[health_gate] #{profile_id}/#{model} DEGRADED — #{entry.consecutive_broken} consecutive broken responses"
        )

        emit("model_degraded", pair, %{
          reason: :consecutive_broken,
          streak: entry.consecutive_broken
        })

        role_health(pair, :degraded)
        to_degraded(entry, :consecutive_broken, state.reinstate_after_ms)
      else
        entry
      end

    {:noreply, put_in(state.models[pair], entry)}
  end

  def handle_cast({:relisted, profile_id, models}, state) do
    now = System.monotonic_time(:millisecond)

    models =
      Enum.reduce(Enum.uniq(models), state.models, fn model, acc ->
        pair = {profile_id, model}

        case Map.get(acc, pair) do
          %{status: :degraded} = entry ->
            Logger.info(
              "[health_gate] #{profile_id}/#{model} is listed again — reinstatement probe due now"
            )

            emit("model_relisted", pair, %{})
            Map.put(acc, pair, %{entry | probe_after: now})

          _ ->
            acc
        end
      end)

    {:noreply, %{state | models: models}}
  end

  @impl true
  def handle_call({:resolve, profile_id, model}, from, state),
    do: handle_call({:resolve, profile_id, model, []}, from, state)

  def handle_call({:resolve, profile_id, model, exclude}, _from, state) do
    if degraded?(state, {profile_id, model}) do
      order = Map.get(state.fallback_order, profile_id, [])
      candidates = Enum.reject(order, &(&1 == model))
      preferred = Enum.reject(candidates, &(&1 in exclude))
      healthy = fn ms -> Enum.find(ms, fn m -> not degraded?(state, {profile_id, m}) end) end

      case healthy.(preferred) || healthy.(candidates) do
        nil ->
          {:reply, {:error, :all_models_degraded}, state}

        fallback ->
          emit("model_fallback", {profile_id, model}, %{
            fallback: fallback,
            excluded_ignored: fallback in exclude
          })

          Logger.info(
            "[health_gate] #{profile_id}/#{model} degraded — falling back to #{fallback}"
          )

          {:reply, {:ok, fallback}, state}
      end
    else
      {:reply, {:ok, model}, state}
    end
  end

  def handle_call({:degrade, pair, reason}, _from, state) do
    entry = Map.get(state.models, pair, new_entry())
    {profile_id, model} = pair

    if entry.status == :degraded do
      {:reply, :ok, state}
    else
      Logger.warning("[health_gate] #{profile_id}/#{model} DEGRADED (#{inspect(reason)})")
      emit("model_degraded", pair, %{reason: reason})
      role_health(pair, :degraded)

      {:reply, :ok,
       put_in(state.models[pair], to_degraded(entry, reason, state.reinstate_after_ms))}
    end
  end

  def handle_call({:probe_due?, pair, force}, _from, state) do
    case Map.get(state.models, pair) do
      %{status: :degraded, probe_after: at} = entry ->
        now = System.monotonic_time(:millisecond)

        if force or now >= at do
          claimed = now + state.reinstate_after_ms

          {:reply, {:ok, {:due, {at, claimed}}},
           put_in(state.models[pair], %{entry | probe_after: claimed})}
        else
          {:reply, {:error, {:not_due, at}}, state}
        end

      _ ->
        {:reply, {:error, :not_degraded}, state}
    end
  end

  def handle_call({:probe_unclaim, pair, {prior, claimed}}, _from, state) do
    case Map.get(state.models, pair) do
      %{status: :degraded, probe_after: ^claimed} = entry ->
        {:reply, :ok, put_in(state.models[pair], %{entry | probe_after: prior})}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:probe_result, pair, outcome}, _from, state) do
    case Map.get(state.models, pair) do
      %{status: :degraded} = entry -> apply_probe_result(pair, entry, outcome, state)
      _ -> {:reply, {:error, :not_degraded}, state}
    end
  end

  def handle_call({:configure, opts}, _from, state) do
    state =
      state
      |> maybe_put(opts, :fallback_order)
      |> maybe_put(opts, :threshold)
      |> maybe_put(opts, :reinstate_after_ms)

    {:reply, :ok, state}
  end

  def handle_call(:reset, _from, _state) do
    {:ok, fresh} = init(rehydrate: false)
    {:reply, :ok, fresh}
  end

  def handle_call(:status, _from, state) do
    now = System.monotonic_time(:millisecond)

    reply =
      Map.new(state.models, fn {pair, e} ->
        {pair,
         %{
           status: e.status,
           consecutive_broken: e.consecutive_broken,
           broken_total: e.broken_total,
           probes: e.probes,
           degraded_reason: e.degraded_reason,
           probe_due_in_ms: e.probe_after && max(0, e.probe_after - now)
         }}
      end)

    {:reply, reply, state}
  end

  defp apply_probe_result(pair, entry, outcome, state) do
    {profile_id, model} = pair

    case outcome do
      :ok ->
        Logger.info(
          "[health_gate] #{profile_id}/#{model} REINSTATED — probe returned valid content"
        )

        emit("model_reinstated", pair, %{})
        role_health(pair, :reinstated)

        {:reply, {:ok, :reinstated},
         put_in(state.models[pair], %{new_entry() | probes: entry.probes + 1})}

      :broken ->
        Logger.info(
          "[health_gate] #{profile_id}/#{model} still broken on probe — remains degraded"
        )

        emit("model_probe_failed", pair, %{probes: entry.probes + 1})

        entry = %{
          entry
          | probes: entry.probes + 1,
            probe_after: System.monotonic_time(:millisecond) + state.reinstate_after_ms
        }

        {:reply, {:ok, :still_broken}, put_in(state.models[pair], entry)}
    end
  end

  defp new_entry do
    %{
      status: :healthy,
      consecutive_broken: 0,
      broken_total: 0,
      probes: 0,
      degraded_reason: nil,
      probe_after: nil
    }
  end

  defp degraded_entry(reason, reinstate_after_ms),
    do: to_degraded(new_entry(), reason, reinstate_after_ms)

  defp to_degraded(entry, reason, reinstate_after_ms) do
    %{
      entry
      | status: :degraded,
        degraded_reason: reason,
        probe_after: System.monotonic_time(:millisecond) + reinstate_after_ms
    }
  end

  defp degraded?(state, pair), do: match?(%{status: :degraded}, Map.get(state.models, pair))

  defp maybe_put(state, opts, key) do
    case Map.fetch(opts, key) do
      {:ok, val} -> Map.put(state, key, val)
      :error -> state
    end
  end

  defp role_health({profile_id, model}, change),
    do: Crane.Vendor.RoleHealth.changed(profile_id, change, model)

  defp emit(type, {profile_id, model}, payload) do
    EventLog.append(
      "vendor:health",
      type,
      Map.merge(payload, %{profile: profile_id, model: model})
    )
  end

  defp default_probe({profile_id, _model} = pair) do
    case Crane.Tools.VendorModel.execute(%{
           "__job_id__" => "health-probe-#{:erlang.unique_integer([:positive])}",
           "prompt" => "Reply with the single word: ok",
           "profile" => Atom.to_string(profile_id),
           "model" => elem(pair, 1),
           "max_tokens" => 512,
           "__health_probe__" => true
         }) do
      {:ok, %{content: content}} ->
        {:ok, content}

      {:error, :timeout, reason} ->
        {:error, {:not_probed, reason}}

      {:error, class, reason} ->
        if refused_before_wire?(class, reason),
          do: {:error, {:not_probed, reason}},
          else: {:error, reason}
    end
  end

  @doc false
  def refused_before_wire?(:schema, _reason), do: true

  def refused_before_wire?(_class, reason) when is_binary(reason),
    do:
      String.starts_with?(reason, [
        "vendor_model",
        "shed by ",
        "blocked by ",
        "vendor billing exhausted"
      ])

  def refused_before_wire?(_class, _reason), do: false
end
