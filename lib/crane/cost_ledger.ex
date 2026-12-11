# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.CostLedger do
  @moduledoc """
  Holds the real-money spend envelope for model calls, tracking reserved and settled micro-USD
  against daily, weekly and monthly caps for the api and local_shadow categories. Usage is
  written to event streams and replayed when the process starts. Callers reserve estimated
  spend before a call, then settle the actual cost or release the hold. The mode is observe,
  alert or enforce; if the ledger is unreachable, enforce mode denies and other modes allow.
  It also supplies the pricebook, self-use and grant limits, channel priority classes, and
  alert levels derived from the spend fraction.
  - meter/1 records usage; reserve/2, settle/4 and release/3 manage holds.
  - check_api_envelope/1 and check_orchestrator_self_use/2 test estimated spend against
    headroom.
  - set_mode/1 and configure/1 change the mode and envelope overrides.
  - status/0 reports spend and headroom per band.
  """

  use GenServer

  use Crane.Introspectable,
    name: "cost_ledger",
    summary: "real-money spend envelope: mode, spend so far and headroom per band",
    via: :status

  require Logger

  alias Crane.EventLog
  alias Crane.Permissions.ChannelPolicy

  @cost_stream "cost:usage"
  @envelope_stream "cost:envelope"
  @grant_stream "cost:grant"
  @mode_key {__MODULE__, :mode}

  @five_h_ms 5 * 3600 * 1000
  @thirty_d_ms 30 * 86_400_000
  @default_replay_limit 100_000
  @ledger_call_timeout_ms 15_000

  @pricebook_version "v0"
  @api_pricebook %{}
  @budget_band_min_micro_usd 10_000_000
  @budget_band_max_micro_usd 100_000_000
  @weekly_share_of_monthly 0.35
  @daily_share_of_weekly 0.30
  @self_use_weekly_share_of_monthly 0.35
  @self_use_daily_share_of_weekly 0.30
  @monthly_cap_micro_usd @budget_band_max_micro_usd
  @weekly_cap_micro_usd round(@monthly_cap_micro_usd * @weekly_share_of_monthly)
  @daily_cap_micro_usd round(@weekly_cap_micro_usd * @daily_share_of_weekly)

  @default_envelopes %{
    api: %{
      daily: @daily_cap_micro_usd,
      weekly: @weekly_cap_micro_usd,
      monthly: @monthly_cap_micro_usd
    },
    local_shadow: %{daily: :advisory, weekly: :advisory, monthly: :advisory}
  }
  @workhorse_call_micro_usd 250
  @escalation_call_micro_usd 5_000
  @default_escalation_ratio 0.10
  @default_priority_channels %{
    "telegram" => :interactive,
    "telegram_operator" => :interactive,
    "operator" => :interactive,
    "engineer" => :interactive,
    "repl" => :background,
    "tasks" => :background,
    "curiosity_loop" => :scheduled,
    "wake" => :scheduled,
    "activation" => :scheduled,
    "activation_ext" => :scheduled
  }
  @default_role_share_targets %{
    human_interface: 0.10,
    orchestrator: 0.10
  }
  @default_reserved_share_target 0.20
  @default_orchestrator_self_use_base_micro_usd 1_500_000
  @default_orchestrator_self_use_per_actor_micro_usd 300_000
  @default_orchestrator_self_use_auto_threshold_micro_usd 200_000
  @default_orchestrator_grant_pool_share 0.15
  @default_orchestrator_grant_auto_threshold_micro_usd 500_000
  @default_burn_rate_line_micro_usd 6_000_000
  @burn_window_ms 3_600_000
  @default_alert_thresholds %{elevated: 0.8, over: 1.0, overspend_step: 0.5}

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec meter(map()) :: :ok
  def meter(usage) when is_map(usage), do: GenServer.cast(__MODULE__, {:meter, usage})

  @spec check_api_envelope(non_neg_integer()) ::
          :ok | {:error, {:budget_envelope, atom(), integer() | nil}}
  def check_api_envelope(est_micro_usd) when is_integer(est_micro_usd) and est_micro_usd >= 0 do
    GenServer.call(__MODULE__, {:check_api, est_micro_usd}, @ledger_call_timeout_ms)
  catch
    :exit, _ -> if enforcing?(), do: {:error, {:budget_envelope, :ledger_down, nil}}, else: :ok
  end

  @spec reserve(:api | :local_shadow, non_neg_integer()) ::
          {:ok, reference()} | {:error, {:budget_envelope, atom(), integer() | nil}}
  def reserve(category, est_micro_usd)
      when category in [:api, :local_shadow] and is_integer(est_micro_usd) and est_micro_usd >= 0 do
    GenServer.call(__MODULE__, {:reserve, category, est_micro_usd}, @ledger_call_timeout_ms)
  catch
    :exit, _ ->
      if enforcing?(),
        do: {:error, {:budget_envelope, :ledger_down, nil}},
        else: {:ok, make_ref()}
  end

  @spec settle(reference(), :api | :local_shadow, non_neg_integer(), map()) :: :ok
  def settle(ref, category, settlement_micro_usd, extra_usage \\ %{})
      when is_reference(ref) and category in [:api, :local_shadow] and
             is_integer(settlement_micro_usd) and settlement_micro_usd >= 0 and
             is_map(extra_usage) do
    GenServer.call(
      __MODULE__,
      {:settle, ref, category, settlement_micro_usd, extra_usage},
      @ledger_call_timeout_ms
    )
  catch
    :exit, _ -> :ok
  end

  @spec release(reference(), :api | :local_shadow, atom()) :: :ok
  def release(ref, category, reason \\ :released)
      when is_reference(ref) and category in [:api, :local_shadow] do
    GenServer.call(__MODULE__, {:release, ref, category, reason}, @ledger_call_timeout_ms)
  catch
    :exit, _ -> :ok
  end

  @spec classify_priority(String.t() | nil) ::
          :interactive | :normal | :background | :scheduled
  def classify_priority(channel) do
    mapping =
      Application.get_env(:crane, :cost_ledger_priority_channels, @default_priority_channels)

    Map.get(mapping, channel, :normal)
  rescue
    _ -> :normal
  end

  def status, do: GenServer.call(__MODULE__, :status)

  def set_mode(mode) when mode in [:observe, :alert, :enforce] do
    GenServer.call(__MODULE__, {:set_mode, mode})
  end

  def configure(overrides) when is_map(overrides) do
    GenServer.call(__MODULE__, {:configure, overrides})
  end

  @doc """
  The pricebook the ledger starts with. Local compute is priced per GPU-second only when the
  install sets `config :crane, :cost_ledger, local_gpu_second_micro_usd: N`; the default is 0
  (no local-compute accounting). Queue wait is priced at the same rate per waiter-second.
  """
  def default_pricebook, do: pricebook_for(Application.get_env(:crane, :cost_ledger, []))

  defp pricebook_for(env) do
    gpu_second =
      case Keyword.get(env, :local_gpu_second_micro_usd, 0) do
        n when is_number(n) and n >= 0 -> n
        _ -> 0
      end

    %{
      version: @pricebook_version,
      api: @api_pricebook,
      local: %{gpu_second_micro_usd: gpu_second, queue_micro_usd_per_waiter_second: gpu_second}
    }
  end

  def default_envelopes, do: @default_envelopes

  @doc "Envelopes derived from a monthly cap in micro-USD: weekly and daily shares as in the defaults."
  @spec envelopes_for_monthly(pos_integer()) :: map()
  def envelopes_for_monthly(monthly) when is_integer(monthly) and monthly > 0 do
    weekly = round(monthly * @weekly_share_of_monthly)

    %{
      api: %{daily: round(weekly * @daily_share_of_weekly), weekly: weekly, monthly: monthly},
      local_shadow: @default_envelopes.local_shadow
    }
  end

  def default_role_share_targets, do: @default_role_share_targets
  def default_reserved_share_target, do: @default_reserved_share_target

  def default_orchestrator_self_use_threshold,
    do: @default_orchestrator_self_use_auto_threshold_micro_usd

  def default_orchestrator_self_use_base, do: @default_orchestrator_self_use_base_micro_usd

  def default_orchestrator_self_use_per_actor,
    do: @default_orchestrator_self_use_per_actor_micro_usd

  def budget_band_micro_usd,
    do: %{min: @budget_band_min_micro_usd, max: @budget_band_max_micro_usd}

  @spec call_cost_profile() :: %{
          escalation_ratio: float(),
          workhorse_call_micro_usd: non_neg_integer(),
          escalation_call_micro_usd: non_neg_integer(),
          blended_call_micro_usd: non_neg_integer()
        }
  def call_cost_profile do
    ratio = Application.get_env(:crane, :cost_ledger_escalation_ratio, @default_escalation_ratio)
    workhorse = @workhorse_call_micro_usd
    escalation = @escalation_call_micro_usd

    %{
      escalation_ratio: ratio,
      workhorse_call_micro_usd: workhorse,
      escalation_call_micro_usd: escalation,
      blended_call_micro_usd: round(workhorse * (1 - ratio) + escalation * ratio)
    }
  end

  @spec check_orchestrator_self_use(:api | :local_shadow, non_neg_integer()) ::
          :within_self_use
          | {:needs_governance, :above_auto_threshold | :self_use_envelope_exceeded}
  def check_orchestrator_self_use(category, est_micro_usd)
      when category in [:api, :local_shadow] and is_integer(est_micro_usd) and est_micro_usd >= 0 do
    GenServer.call(__MODULE__, {:check_orchestrator_self_use, category, est_micro_usd})
  catch
    :exit, _ -> :within_self_use
  end

  def default_orchestrator_grant_pool_share, do: @default_orchestrator_grant_pool_share

  def default_orchestrator_grant_threshold,
    do: @default_orchestrator_grant_auto_threshold_micro_usd

  @spec check_orchestrator_grant(:api | :local_shadow, non_neg_integer()) ::
          :within_grant_envelope
          | {:needs_governance,
             :above_auto_threshold | :grant_pool_exceeded | :ledger_unreachable}
  def check_orchestrator_grant(category, est_micro_usd)
      when category in [:api, :local_shadow] and is_integer(est_micro_usd) and est_micro_usd >= 0 do
    GenServer.call(__MODULE__, {:check_orchestrator_grant, category, est_micro_usd})
  catch
    :exit, _ -> {:needs_governance, :ledger_unreachable}
  end

  @spec record_grant(:api | :local_shadow, non_neg_integer(), String.t(), String.t()) ::
          :ok | {:error, :ledger_unreachable}
  def record_grant(category, micro_usd, beneficiary, why)
      when category in [:api, :local_shadow] and is_integer(micro_usd) and micro_usd >= 0 and
             is_binary(beneficiary) do
    GenServer.call(__MODULE__, {:record_grant, category, micro_usd, beneficiary, why})
  catch
    :exit, _ -> {:error, :ledger_unreachable}
  end

  @spec check_human_interface_funding(:api | :local_shadow, non_neg_integer()) ::
          :within_funding_threshold
          | {:over_funding_threshold, :share_headroom_exceeded}
  def check_human_interface_funding(category, est_micro_usd)
      when category in [:api, :local_shadow] and is_integer(est_micro_usd) and est_micro_usd >= 0 do
    GenServer.call(__MODULE__, {:check_human_interface_funding, category, est_micro_usd})
  catch
    :exit, _ -> :within_funding_threshold
  end

  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(opts) do
    env = Application.get_env(:crane, :cost_ledger, [])
    mode = Keyword.get(env, :mode, :observe)
    :persistent_term.put(@mode_key, mode)

    role_share_targets =
      Application.get_env(:crane, :cost_ledger_role_share_targets, @default_role_share_targets)

    reserved_share_target =
      Application.get_env(
        :crane,
        :cost_ledger_reserved_share_target,
        @default_reserved_share_target
      )

    orchestrator_self_use_threshold =
      Application.get_env(
        :crane,
        :cost_ledger_orchestrator_self_use_threshold_micro_usd,
        @default_orchestrator_self_use_auto_threshold_micro_usd
      )

    orchestrator_self_use_base =
      Application.get_env(
        :crane,
        :cost_ledger_orchestrator_self_use_base_micro_usd,
        @default_orchestrator_self_use_base_micro_usd
      )

    orchestrator_self_use_per_actor =
      Application.get_env(
        :crane,
        :cost_ledger_orchestrator_self_use_per_actor_micro_usd,
        @default_orchestrator_self_use_per_actor_micro_usd
      )

    orchestrator_grant_pool_share =
      Application.get_env(
        :crane,
        :cost_ledger_orchestrator_grant_pool_share,
        @default_orchestrator_grant_pool_share
      )

    orchestrator_grant_threshold =
      Application.get_env(
        :crane,
        :cost_ledger_orchestrator_grant_threshold_micro_usd,
        @default_orchestrator_grant_auto_threshold_micro_usd
      )

    {:ok,
     %{
       mode: mode,
       pricebook: Keyword.get(env, :pricebook) || pricebook_for(env),
       envelopes: Keyword.get(env, :envelopes, @default_envelopes),
       role_share_targets: role_share_targets,
       reserved_share_target: reserved_share_target,
       orchestrator_self_use_threshold: orchestrator_self_use_threshold,
       orchestrator_self_use_base: orchestrator_self_use_base,
       orchestrator_self_use_per_actor: orchestrator_self_use_per_actor,
       orchestrator_grant_pool_share: orchestrator_grant_pool_share,
       orchestrator_grant_threshold: orchestrator_grant_threshold,
       agentic_actor_count: nil,
       grants: %{api: [], local_shadow: []},
       replay_truncated: [],
       spend: %{api: [], local_shadow: []},
       window_5h_start: %{api: nil, local_shadow: nil},
       role_share_alerts: MapSet.new(),
       holds: %{},
       burn_rate_line_micro_usd:
         Application.get_env(
           :crane,
           :cost_ledger_burn_rate_line_micro_usd,
           @default_burn_rate_line_micro_usd
         ),
       alert_thresholds:
         Map.merge(
           @default_alert_thresholds,
           Application.get_env(:crane, :cost_ledger_alert_thresholds, %{})
         ),
       alert_state: %{},
       runaway: %{api: nil, local_shadow: nil},
       hour_models: %{api: [], local_shadow: []},
       alert_sink: Keyword.get(opts, :alert_sink, &Crane.CostLedger.Alert.deliver/1),
       replay_source: Keyword.get(opts, :replay_source, &EventLog.recent/2),
       replay_limit:
         Keyword.get(
           opts,
           :replay_limit,
           Application.get_env(:crane, :cost_ledger_replay_limit, @default_replay_limit)
         )
     }, {:continue, :replay}}
  end

  @impl true
  def handle_continue(:replay, state) do
    state = replay_persisted_state(state)
    {:noreply, seed_alert_state(state, System.system_time(:millisecond))}
  end

  @impl true
  def handle_cast({:meter, usage}, state) do
    now_ms = System.system_time(:millisecond)
    today = Date.utc_today()

    case value(usage, state.pricebook, today) do
      {:error, reason} ->
        Logger.warning(
          "[cost_ledger] meter/1 received unpriced usage (#{inspect(reason)}) — logging raw, not valuing"
        )

        record =
          usage
          |> Map.put(:pricing_error, inspect(reason))
          |> Map.put(:category, :unpriced)

        EventLog.append(@cost_stream, "metered_unpriced", record)

        {:noreply, state}

      {category, priced} ->
        state = record_priced_spend(state, category, round(priced), usage, now_ms)
        {:noreply, state}
    end
  end

  @impl true
  def handle_call({:check_api, est}, _from, state) do
    now_ms = System.system_time(:millisecond)
    entries = prune_old(Map.get(state.spend, :api, []), now_ms)
    state = put_in(state.spend[:api], entries)

    {reply, state} =
      case gate(:api, entries, est, state, now_ms) do
        :clear ->
          {:ok, maybe_close_runaway(state, :api, entries, now_ms)}

        {:runaway, burn} ->
          runaway_reply(state, :api, entries, burn, est, 0, now_ms)

        {:envelope, breach} ->
          {envelope_reply(breach, state, est, now_ms), state}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_call({:reserve, category, est_micro_usd}, _from, state) do
    now_ms = System.system_time(:millisecond)
    entries = prune_old(Map.get(state.spend, category, []), now_ms)
    state = put_in(state.spend[category], entries)

    outstanding = outstanding_holds_micro_usd(state.holds, category)

    case gate(category, entries, outstanding + est_micro_usd, state, now_ms) do
      :clear ->
        state = maybe_close_runaway(state, category, entries, now_ms)
        {ref, state} = put_hold(state, category, est_micro_usd, now_ms)
        {:reply, {:ok, ref}, state}

      {:runaway, burn} ->
        case runaway_reply(state, category, entries, burn, est_micro_usd, outstanding, now_ms) do
          {:ok, state} ->
            {ref, state} = put_hold(state, category, est_micro_usd, now_ms)
            {:reply, {:ok, ref}, state}

          {denied, state} ->
            {:reply, denied, state}
        end

      {:envelope, breach} ->
        reserve_envelope_reply(breach, state, category, est_micro_usd, outstanding, now_ms)
    end
  end

  @impl true
  def handle_call({:settle, ref, category, settlement_micro_usd, extra_usage}, _from, state) do
    now_ms = System.system_time(:millisecond)
    state = %{state | holds: Map.delete(state.holds, ref)}
    state = record_priced_spend(state, category, settlement_micro_usd, extra_usage, now_ms)
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:release, ref, category, reason}, _from, state) do
    case Map.get(state.holds, ref) do
      nil ->
        {:reply, :ok, state}

      hold ->
        EventLog.append(@envelope_stream, "hold_released", %{
          category: category,
          est_micro_usd: hold.est_micro_usd,
          reason: reason
        })

        {:reply, :ok, %{state | holds: Map.delete(state.holds, ref)}}
    end
  end

  @impl true
  def handle_call({:check_orchestrator_self_use, category, est_micro_usd}, _from, state) do
    now_ms = System.system_time(:millisecond)
    entries = prune_old(Map.get(state.spend, category, []), now_ms)
    base = Map.get(state, :orchestrator_self_use_base)
    per_actor = Map.get(state, :orchestrator_self_use_per_actor)

    reply =
      cond do
        base == nil or per_actor == nil ->
          {:needs_governance, :self_use_envelope_exceeded}

        est_micro_usd > Map.get(state, :orchestrator_self_use_threshold) ->
          {:needs_governance, :above_auto_threshold}

        within_self_use_envelope?(entries, state, category, now_ms, est_micro_usd) ->
          :within_self_use

        true ->
          {:needs_governance, :self_use_envelope_exceeded}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_call({:check_orchestrator_grant, category, est_micro_usd}, _from, state) do
    now_ms = System.system_time(:millisecond)
    pool_share = state.orchestrator_grant_pool_share

    reply =
      cond do
        pool_share == nil ->
          {:needs_governance, :grant_pool_exceeded}

        est_micro_usd > state.orchestrator_grant_threshold ->
          {:needs_governance, :above_auto_threshold}

        within_grant_pool?(state, category, now_ms, pool_share, est_micro_usd) ->
          :within_grant_envelope

        true ->
          {:needs_governance, :grant_pool_exceeded}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_call({:check_human_interface_funding, category, est_micro_usd}, _from, state) do
    now_ms = System.system_time(:millisecond)
    entries = prune_old(Map.get(state.spend, category, []), now_ms)
    target = Map.get(state.role_share_targets, :human_interface)

    reply =
      cond do
        target == nil ->
          {:over_funding_threshold, :share_headroom_exceeded}

        within_role_share_headroom?(
          entries,
          state,
          category,
          now_ms,
          :human_interface,
          target,
          est_micro_usd
        ) ->
          :within_funding_threshold

        true ->
          {:over_funding_threshold, :share_headroom_exceeded}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_call({:record_grant, category, micro_usd, beneficiary, why}, _from, state) do
    now_ms = System.system_time(:millisecond)

    entries =
      [{now_ms, micro_usd, beneficiary} | Map.get(state.grants, category, [])]
      |> prune_old(now_ms)

    EventLog.append(@grant_stream, "grant_issued", %{
      category: category,
      micro_usd: micro_usd,
      beneficiary: beneficiary,
      why: why
    })

    Logger.info(
      "[cost_ledger] grant_issued: orchestrator granted #{micro_usd} micro_usd " <>
        "(#{category}) to #{beneficiary} (#{why})"
    )

    {:reply, :ok, %{state | grants: Map.put(state.grants, category, entries)}}
  end

  @impl true
  def handle_call(:status, _from, state) do
    now_ms = System.system_time(:millisecond)

    state =
      maybe_close_runaway(state, :api, prune_old(Map.get(state.spend, :api, []), now_ms), now_ms)

    spend_snapshot =
      Map.new(state.spend, fn {category, entries} ->
        entries = prune_old(entries, now_ms)

        windows =
          Map.new([:daily, :weekly, :monthly], fn window ->
            {window, window_spend(entries, window_cutoff_ms(window, state, category, now_ms))}
          end)

        {category, windows}
      end)

    spend_by_role_snapshot =
      Map.new(state.spend, fn {category, entries} ->
        entries = prune_old(entries, now_ms)

        windows =
          Map.new([:daily, :weekly, :monthly], fn window ->
            {window,
             window_spend_by_role(entries, window_cutoff_ms(window, state, category, now_ms))}
          end)

        {category, windows}
      end)

    grants_snapshot =
      Map.new(state.grants, fn {category, entries} ->
        entries = prune_old(entries, now_ms)

        windows =
          Map.new([:daily, :weekly, :monthly], fn window ->
            {window, window_spend(entries, window_cutoff_ms(window, state, category, now_ms))}
          end)

        {category, windows}
      end)

    reply = %{
      mode: state.mode,
      pricebook_version: state.pricebook.version,
      pricebook: state.pricebook,
      envelopes: state.envelopes,
      spend_micro_usd: spend_snapshot,
      replay_truncated_streams: Map.get(state, :replay_truncated, []),
      spend_by_role_micro_usd: spend_by_role_snapshot,
      grants_micro_usd: grants_snapshot,
      window_5h_start_ms: state.window_5h_start,
      budget_band_micro_usd: %{min: @budget_band_min_micro_usd, max: @budget_band_max_micro_usd},
      call_cost_profile: call_cost_profile(),
      role_share_targets: state.role_share_targets,
      reserved_share_target: state.reserved_share_target,
      orchestrator_self_use_threshold_micro_usd: state.orchestrator_self_use_threshold,
      orchestrator_self_use_base_micro_usd: state.orchestrator_self_use_base,
      orchestrator_self_use_per_actor_micro_usd: state.orchestrator_self_use_per_actor,
      agentic_actor_count: effective_agentic_actor_count(state),
      orchestrator_self_use_envelope_micro_usd: self_use_caps(state),
      orchestrator_grant_pool_share: state.orchestrator_grant_pool_share,
      orchestrator_grant_threshold_micro_usd: state.orchestrator_grant_threshold,
      alert_thresholds: state.alert_thresholds,
      alerts: alert_snapshot(state, now_ms),
      burn_rate: burn_snapshot(state, now_ms)
    }

    {:reply, reply, state}
  end

  def handle_call({:set_mode, mode}, _from, state) do
    Logger.warning("[cost_ledger] mode → #{mode}")
    :persistent_term.put(@mode_key, mode)
    {:reply, :ok, %{state | mode: mode}}
  end

  def handle_call({:configure, overrides}, _from, state) do
    state =
      Map.merge(
        state,
        Map.take(overrides, [
          :pricebook,
          :envelopes,
          :role_share_targets,
          :reserved_share_target,
          :orchestrator_self_use_threshold,
          :orchestrator_self_use_base,
          :orchestrator_self_use_per_actor,
          :orchestrator_grant_pool_share,
          :orchestrator_grant_threshold,
          :agentic_actor_count,
          :burn_rate_line_micro_usd,
          :alert_thresholds,
          :alert_sink
        ])
      )

    {:reply, {:ok, state}, state}
  end

  def handle_call(:reset, _from, state) do
    Crane.CostLedger.Alert.note_runaway(nil)

    {:reply, :ok,
     %{
       state
       | spend: %{api: [], local_shadow: []},
         window_5h_start: %{api: nil, local_shadow: nil},
         role_share_alerts: MapSet.new(),
         holds: %{},
         grants: %{api: [], local_shadow: []},
         alert_state: %{},
         runaway: %{api: nil, local_shadow: nil},
         hour_models: %{api: [], local_shadow: []}
     }}
  end

  defp gate(:api, entries, extra, state, now_ms) do
    case burn_breach(entries, extra, state, now_ms) do
      {:burn_rate, _, _} = burn ->
        {:runaway, burn}

      nil ->
        case {state.mode, envelope_breach(:api, entries, extra, state, now_ms)} do
          {_, nil} -> :clear
          {:alert, _} -> :clear
          {_, breach} -> {:envelope, breach}
        end
    end
  end

  defp gate(_category, _entries, _extra, _state, _now_ms), do: :clear

  defp burn_breach(entries, extra, state, now_ms) do
    case state.burn_rate_line_micro_usd do
      line when is_integer(line) and line > 0 ->
        hour = hour_spend(entries, now_ms)
        if hour + extra > line, do: {:burn_rate, line, hour}, else: nil

      _ ->
        nil
    end
  end

  defp hour_spend(entries, now_ms) do
    cutoff = now_ms - @burn_window_ms

    entries
    |> Enum.take_while(fn {t, _, _} -> t >= cutoff end)
    |> Enum.reduce(0, fn {_, amount, _}, acc -> acc + amount end)
  end

  defp burn_retry_at(entries, extra, line, now_ms) do
    cutoff = now_ms - @burn_window_ms
    in_hour = entries |> Enum.take_while(fn {t, _, _} -> t >= cutoff end) |> Enum.reverse()
    excess = Enum.reduce(in_hour, 0, fn {_, a, _}, acc -> acc + a end) + extra - line

    in_hour
    |> Enum.reduce_while(0, fn {t, a, _}, dropped ->
      if dropped + a >= excess,
        do: {:halt, {:at, t + @burn_window_ms}},
        else: {:cont, dropped + a}
    end)
    |> case do
      {:at, at} -> at
      _ -> now_ms + @burn_window_ms
    end
  end

  defp runaway_reply(state, category, entries, {:burn_rate, line, hour}, est, outstanding, now_ms) do
    state = open_runaway(state, category, entries, hour, now_ms, 1)

    if state.mode == :observe do
      EventLog.append(@envelope_stream, "would_deny", %{
        window: :burn_rate,
        cap_micro_usd: line,
        spend_micro_usd: hour,
        est_micro_usd: est,
        outstanding_micro_usd: outstanding
      })

      {:ok, state}
    else
      retry_at = burn_retry_at(entries, outstanding + est, line, now_ms)

      EventLog.append(@envelope_stream, "denied", %{
        window: :burn_rate,
        cap_micro_usd: line,
        spend_micro_usd: hour,
        est_micro_usd: est,
        outstanding_micro_usd: outstanding,
        retry_at_ms: retry_at
      })

      Logger.warning(
        "[cost_ledger] DENIED api call: burn-rate line (#{hour} micro-USD in the last hour, line #{line}, est #{est})"
      )

      {{:error, {:budget_envelope, :burn_rate, retry_at}}, state}
    end
  end

  defp runaway_on_meter(state, :api, entries, now_ms) do
    case state.burn_rate_line_micro_usd do
      line when is_integer(line) and line > 0 ->
        hour = hour_spend(entries, now_ms)
        if hour >= line, do: open_runaway(state, :api, entries, hour, now_ms, 0), else: state

      _ ->
        state
    end
  end

  defp runaway_on_meter(state, _category, _entries, _now_ms), do: state

  defp open_runaway(state, category, _entries, hour, now_ms, denied) do
    case Map.get(state.runaway, category) do
      nil ->
        tops = top_models(state, category, now_ms)

        info = %{
          kind: :runaway,
          category: category,
          since_ms: now_ms,
          hour_micro_usd: hour,
          peak_micro_usd: hour,
          line_micro_usd: state.burn_rate_line_micro_usd,
          top_models: tops,
          mode: state.mode,
          denied: denied
        }

        EventLog.append(@envelope_stream, "runaway_detected", %{
          category: category,
          hour_micro_usd: hour,
          line_micro_usd: info.line_micro_usd,
          mode: state.mode,
          top_models: Enum.map(tops, fn {m, u} -> %{model: m, micro_usd: u} end)
        })

        Logger.error(
          "[cost_ledger] RUNAWAY: #{hour} micro-USD of #{category} spend in the last hour " <>
            "(line #{info.line_micro_usd}, mode #{state.mode}) top=#{inspect(tops)}"
        )

        Crane.CostLedger.Alert.note_runaway(info)
        safe_sink(state, info)
        put_in(state.runaway[category], info)

      ep ->
        put_in(state.runaway[category], %{
          ep
          | denied: ep.denied + denied,
            peak_micro_usd: max(ep.peak_micro_usd, hour),
            hour_micro_usd: hour
        })
    end
  end

  defp maybe_close_runaway(state, category, entries, now_ms) do
    case Map.get(state.runaway, category) do
      nil ->
        state

      ep ->
        hour = hour_spend(entries, now_ms)
        line = state.burn_rate_line_micro_usd

        if not (is_integer(line) and line > 0) or hour * 2 < line do
          info = %{
            kind: :runaway_cleared,
            category: category,
            since_ms: ep.since_ms,
            duration_ms: now_ms - ep.since_ms,
            denied: ep.denied,
            peak_micro_usd: ep.peak_micro_usd,
            hour_micro_usd: hour,
            line_micro_usd: line || ep.line_micro_usd
          }

          EventLog.append(@envelope_stream, "runaway_cleared", Map.delete(info, :kind))

          Logger.warning(
            "[cost_ledger] runaway episode over after #{info.duration_ms} ms, #{ep.denied} refused"
          )

          Crane.CostLedger.Alert.note_runaway(nil)
          safe_sink(state, info)
          put_in(state.runaway[category], nil)
        else
          state
        end
    end
  end

  defp note_hour_model(state, category, model, micro_usd, now_ms) do
    cutoff = now_ms - @burn_window_ms
    current = Map.get(state.hour_models, category, [])
    kept = Enum.take_while(current, fn {t, _, _} -> t >= cutoff end)
    label = if is_binary(model), do: model, else: inspect(model)

    %{
      state
      | hour_models: Map.put(state.hour_models, category, [{now_ms, label, micro_usd} | kept])
    }
  end

  defp top_models(state, category, now_ms) do
    cutoff = now_ms - @burn_window_ms

    state.hour_models
    |> Map.get(category, [])
    |> Enum.take_while(fn {t, _, _} -> t >= cutoff end)
    |> Enum.reduce(%{}, fn {_, m, u}, acc -> Map.update(acc, m, u, &(&1 + u)) end)
    |> Enum.sort_by(fn {_, u} -> -u end)
    |> Enum.take(3)
  end

  defp evaluate_envelope_alerts(state, category, entries, now_ms) do
    Enum.reduce([:daily, :weekly, :monthly], state, fn window, st ->
      case get_in(st.envelopes, [category, window]) do
        cap when is_integer(cap) and cap > 0 ->
          spend = window_spend(entries, window_cutoff_ms(window, st, category, now_ms))
          fraction = spend / cap
          {level, step} = alert_level(fraction, st.alert_thresholds)
          instance = alert_instance(window, st, category, now_ms)
          prev = Map.get(st.alert_state, {category, window})

          prev_rank =
            if prev && prev.instance == instance,
              do: {level_rank(prev.level), prev.step},
              else: {0, 0}

          new_rank = {level_rank(level), step}
          entry = %{instance: instance, level: level, step: step}

          cond do
            new_rank > prev_rank ->
              alert = %{
                kind: :envelope,
                category: category,
                window: window,
                level: level,
                step: step,
                fraction: Float.round(fraction, 3),
                spend_micro_usd: spend,
                cap_micro_usd: cap,
                window_start_ms: if(is_integer(instance), do: instance, else: nil),
                resets_at_ms:
                  if(window == :monthly, do: nil, else: retry_at_ms(window, st, now_ms)),
                projected_micro_usd: projection(window, instance, spend, now_ms),
                burn_line_micro_usd: st.burn_rate_line_micro_usd,
                mode: st.mode
              }

              EventLog.append(@envelope_stream, "envelope_alert", Map.delete(alert, :kind))

              if level == :elevated do
                Logger.info(
                  "[cost_ledger] #{window} #{category} spend at #{round(fraction * 100)}% of its envelope"
                )
              else
                Logger.warning(
                  "[cost_ledger] #{window} #{category} envelope #{level}: #{spend}/#{cap} micro-USD " <>
                    "(#{round(fraction * 100)}%) — alert only in #{st.mode} mode unless :enforce"
                )
              end

              safe_sink(st, alert)
              put_in(st.alert_state[{category, window}], entry)

            prev_rank > new_rank and window == :monthly ->
              put_in(st.alert_state[{category, window}], entry)

            prev == nil or prev.instance != instance ->
              put_in(st.alert_state[{category, window}], entry)

            true ->
              st
          end

        _ ->
          st
      end
    end)
  end

  defp seed_alert_state(state, now_ms) do
    entries = prune_old(Map.get(state.spend, :api, []), now_ms)

    alert_state =
      Enum.reduce([:daily, :weekly, :monthly], state.alert_state, fn window, acc ->
        case get_in(state.envelopes, [:api, window]) do
          cap when is_integer(cap) and cap > 0 ->
            spend = window_spend(entries, window_cutoff_ms(window, state, :api, now_ms))
            {level, step} = alert_level(spend / cap, state.alert_thresholds)
            instance = alert_instance(window, state, :api, now_ms)
            Map.put(acc, {:api, window}, %{instance: instance, level: level, step: step})

          _ ->
            acc
        end
      end)

    %{state | alert_state: alert_state}
  rescue
    _ -> state
  end

  @doc false
  def alert_level(fraction, thresholds \\ @default_alert_thresholds) do
    over = Map.fetch!(thresholds, :over)
    step = Map.fetch!(thresholds, :overspend_step)

    cond do
      step > 0 and fraction >= over + step ->
        {:overspend, trunc((fraction - over) / step + 1.0e-9)}

      fraction >= over ->
        {:over, 0}

      fraction >= Map.fetch!(thresholds, :elevated) ->
        {:elevated, 0}

      true ->
        {:ok, 0}
    end
  end

  defp level_rank(:ok), do: 0
  defp level_rank(:elevated), do: 1
  defp level_rank(:over), do: 2
  defp level_rank(:overspend), do: 3

  defp alert_instance(:daily, state, category, now_ms), do: live_5h_start(state, category, now_ms)

  defp alert_instance(:weekly, _state, _category, now_ms),
    do: week_start_ms(now_ms)

  defp alert_instance(:monthly, _state, _category, _now_ms), do: :rolling

  defp projection(:daily, start, spend, now_ms) when is_integer(start) do
    elapsed = now_ms - start
    if elapsed >= 30 * 60_000, do: round(spend * @five_h_ms / elapsed), else: nil
  end

  defp projection(:weekly, start, spend, now_ms) when is_integer(start) do
    elapsed = now_ms - start
    if elapsed >= 12 * 3_600_000, do: round(spend * 7 * 86_400_000 / elapsed), else: nil
  end

  defp projection(_, _, _, _), do: nil

  defp safe_sink(state, alert) do
    state.alert_sink.(alert)
  rescue
    e -> Logger.warning("[cost_ledger] alert sink raised: #{Exception.message(e)}")
  catch
    kind, reason -> Logger.warning("[cost_ledger] alert sink #{kind}: #{inspect(reason)}")
  end

  defp alert_snapshot(state, now_ms) do
    entries = prune_old(Map.get(state.spend, :api, []), now_ms)

    for window <- [:daily, :weekly, :monthly],
        cap <- [get_in(state.envelopes, [:api, window])],
        is_integer(cap) and cap > 0,
        into: %{} do
      instance = alert_instance(window, state, :api, now_ms)
      spend = window_spend(entries, window_cutoff_ms(window, state, :api, now_ms))
      {level, step} = alert_level(spend / cap, state.alert_thresholds)

      {window,
       %{
         level: level,
         step: step,
         fraction: Float.round(spend / cap, 3),
         spend_micro_usd: spend,
         envelope_micro_usd: cap,
         window_start_ms: if(is_integer(instance), do: instance, else: nil),
         resets_at_ms: if(window == :monthly, do: nil, else: retry_at_ms(window, state, now_ms)),
         projected_micro_usd: projection(window, instance, spend, now_ms)
       }}
    end
  end

  defp burn_snapshot(state, now_ms) do
    entries = Map.get(state.spend, :api, [])
    ep = Map.get(state.runaway, :api)

    %{
      last_hour_micro_usd: hour_spend(entries, now_ms),
      line_micro_usd: state.burn_rate_line_micro_usd,
      runaway:
        ep &&
          %{
            since_ms: ep.since_ms,
            peak_micro_usd: ep.peak_micro_usd,
            denied: ep.denied,
            top_models: Enum.map(ep.top_models, fn {m, u} -> %{model: m, micro_usd: u} end)
          }
    }
  end

  defp envelope_reply(breach, state, est, now_ms) do
    case {breach, state.mode} do
      {{window, cap, spend}, :observe} ->
        EventLog.append(@envelope_stream, "would_deny", %{
          window: window,
          cap_micro_usd: cap,
          spend_micro_usd: spend,
          est_micro_usd: est
        })

        Logger.warning(
          "[cost_ledger] would_deny api call (#{window} cap #{cap}, spend #{spend}, est #{est}) — observe mode"
        )

        :ok

      {{window, cap, spend}, :enforce} ->
        retry_at = retry_at_ms(window, state, now_ms)

        EventLog.append(@envelope_stream, "denied", %{
          window: window,
          cap_micro_usd: cap,
          spend_micro_usd: spend,
          est_micro_usd: est,
          retry_at_ms: retry_at
        })

        Logger.warning(
          "[cost_ledger] DENIED api call (#{window} cap #{cap}, spend #{spend}, est #{est})"
        )

        {:error, {:budget_envelope, window, retry_at}}
    end
  end

  defp reserve_envelope_reply(breach, state, category, est_micro_usd, outstanding, now_ms) do
    case {breach, state.mode} do
      {{window, cap, spend}, :observe} ->
        EventLog.append(@envelope_stream, "would_deny", %{
          window: window,
          cap_micro_usd: cap,
          spend_micro_usd: spend,
          est_micro_usd: est_micro_usd,
          outstanding_micro_usd: outstanding
        })

        Logger.warning(
          "[cost_ledger] would_deny api reserve (#{window} cap #{cap}, spend #{spend}, " <>
            "outstanding #{outstanding}, est #{est_micro_usd}) — observe mode"
        )

        {ref, state} = put_hold(state, category, est_micro_usd, now_ms)
        {:reply, {:ok, ref}, state}

      {{window, cap, spend}, :enforce} ->
        retry_at = retry_at_ms(window, state, now_ms)

        EventLog.append(@envelope_stream, "denied", %{
          window: window,
          cap_micro_usd: cap,
          spend_micro_usd: spend,
          est_micro_usd: est_micro_usd,
          outstanding_micro_usd: outstanding,
          retry_at_ms: retry_at
        })

        Logger.warning(
          "[cost_ledger] DENIED api reserve (#{window} cap #{cap}, spend #{spend}, " <>
            "outstanding #{outstanding}, est #{est_micro_usd})"
        )

        {:reply, {:error, {:budget_envelope, window, retry_at}}, state}
    end
  end

  defp value(%{backend: :anthropic_api} = usage, pricebook, today) do
    model = Map.fetch!(usage, :model)

    case Map.get(pricebook.api, model) do
      nil ->
        {:error, {:unknown_model, model}}

      tiers ->
        tier = tier_for_date(tiers, today)

        ti = Map.get(usage, :tokens_in, 0)
        to = Map.get(usage, :tokens_out, 0)

        {:api, ti * tier.input_micro_usd_per_tok + to * tier.output_micro_usd_per_tok}
    end
  end

  defp value(%{backend: :llamacpp} = usage, pricebook, _today) do
    gpu_ms = Map.get(usage, :gpu_ms, 0)
    queue_wait_ms = Map.get(usage, :queue_wait_ms, 0)
    waiters = Map.get(usage, :waiters, 0)

    gpu_micro_usd = gpu_ms / 1000 * pricebook.local.gpu_second_micro_usd

    queue_micro_usd =
      queue_wait_ms / 1000 * waiters * pricebook.local.queue_micro_usd_per_waiter_second

    {:local_shadow, gpu_micro_usd + queue_micro_usd}
  end

  defp tier_for_date(tiers, date) do
    tiers
    |> Enum.filter(&(Date.compare(&1.from, date) != :gt))
    |> List.last() || List.first(tiers)
  end

  defp envelope_breach(category, entries, extra_micro_usd, state, now_ms) do
    Enum.find_value([:daily, :weekly, :monthly], fn window ->
      case get_in(state.envelopes, [category, window]) do
        cap when is_integer(cap) ->
          cutoff = window_cutoff_ms(window, state, category, now_ms)
          spend = window_spend(entries, cutoff)
          if spend + extra_micro_usd > cap, do: {window, cap, spend}, else: nil

        _ ->
          nil
      end
    end)
  end

  defp outstanding_holds_micro_usd(holds, category) do
    holds
    |> Map.values()
    |> Enum.filter(&(&1.category == category))
    |> Enum.reduce(0, &(&1.est_micro_usd + &2))
  end

  defp put_hold(state, category, est_micro_usd, at_ms) do
    ref = make_ref()
    hold = %{category: category, est_micro_usd: est_micro_usd, at_ms: at_ms}
    {ref, %{state | holds: Map.put(state.holds, ref, hold)}}
  end

  defp record_priced_spend(state, category, priced_int, usage, now_ms) do
    record =
      usage
      |> Map.put(:micro_usd, priced_int)
      |> Map.put(:pricebook_version, state.pricebook.version)
      |> Map.put(:category, category)
      |> Map.update(:attribution, %{role: default_role(usage)}, fn attribution ->
        Map.put_new(attribution, :role, default_role(usage))
      end)

    EventLog.append(@cost_stream, "metered", record)

    role = get_in(record, [:attribution, :role])

    entries =
      [{now_ms, priced_int, role} | Map.get(state.spend, category, [])]
      |> prune_old(now_ms)

    spend = Map.put(state.spend, category, entries)

    window_5h_start =
      Map.put(state.window_5h_start, category, next_5h_start(state, category, now_ms))

    state = %{state | spend: spend, window_5h_start: window_5h_start}
    state = note_hour_model(state, category, Map.get(usage, :model), priced_int, now_ms)

    state
    |> check_role_shares(category, entries, now_ms)
    |> evaluate_envelope_alerts(category, entries, now_ms)
    |> runaway_on_meter(category, entries, now_ms)
  end

  defp default_role(usage) do
    attribution = Map.get(usage, :attribution, %{})

    cond do
      Map.get(attribution, :role) -> Map.get(attribution, :role)
      ChannelPolicy.base_channel(Map.get(attribution, :channel)) == "telegram" -> :human_interface
      true -> :actor
    end
  end

  defp check_role_shares(state, category, entries, now_ms) do
    Enum.reduce([:daily, :weekly, :monthly], state, fn window, state ->
      cutoff = window_cutoff_ms(window, state, category, now_ms)
      total = window_spend(entries, cutoff)

      if total > 0 do
        by_role = window_spend_by_role(entries, cutoff)

        state =
          Enum.reduce(state.role_share_targets, state, fn {role, target}, state ->
            role_spend = Map.get(by_role, role, 0)
            share = role_spend / total
            evaluate_role_share(state, category, window, role, share, target, role_spend, total)
          end)

        reserved_roles = Map.keys(state.role_share_targets)
        reserved_spend = reserved_roles |> Enum.map(&Map.get(by_role, &1, 0)) |> Enum.sum()
        reserved_share = reserved_spend / total

        evaluate_role_share(
          state,
          category,
          window,
          :reserved_total,
          reserved_share,
          state.reserved_share_target,
          reserved_spend,
          total
        )
      else
        state
      end
    end)
  end

  defp within_self_use_envelope?(entries, state, category, now_ms, est_micro_usd) do
    caps = self_use_caps(state)

    Enum.all?([:daily, :weekly, :monthly], fn window ->
      cutoff = window_cutoff_ms(window, state, category, now_ms)
      orchestrator_spend = entries |> window_spend_by_role(cutoff) |> Map.get(:orchestrator, 0)
      orchestrator_spend + est_micro_usd <= Map.fetch!(caps, window)
    end)
  end

  defp self_use_caps(state) do
    n = effective_agentic_actor_count(state)
    monthly = state.orchestrator_self_use_base + state.orchestrator_self_use_per_actor * n
    weekly = round(monthly * @self_use_weekly_share_of_monthly)
    daily = round(weekly * @self_use_daily_share_of_weekly)
    %{daily: daily, weekly: weekly, monthly: monthly}
  end

  defp effective_agentic_actor_count(state) do
    case Map.get(state, :agentic_actor_count) do
      n when is_integer(n) and n >= 0 -> n
      _ -> live_agentic_actor_count()
    end
  end

  defp live_agentic_actor_count do
    Crane.ExpertiseDirectoryServer.list_actors()
    |> Enum.count(fn a -> a.status == "active" and a.agency_level >= 1 end)
  rescue
    e ->
      Crane.FailSoft.record("cost_ledger.live_agentic_actor_count", e)
      0
  catch
    :exit, reason ->
      Crane.FailSoft.record("cost_ledger.live_agentic_actor_count", {:exit, reason})
      0
  end

  defp within_role_share_headroom?(entries, state, category, now_ms, role, target, est_micro_usd) do
    Enum.all?([:daily, :weekly, :monthly], fn window ->
      cutoff = window_cutoff_ms(window, state, category, now_ms)
      total = window_spend(entries, cutoff)

      if total == 0 do
        true
      else
        role_spend = entries |> window_spend_by_role(cutoff) |> Map.get(role, 0)
        est_micro_usd <= share_headroom_micro_usd(role_spend, total, target)
      end
    end)
  end

  defp share_headroom_micro_usd(subject_spend, total_spend, target) do
    raw = (target * total_spend - subject_spend) / (1 - target)
    max(round(raw), 0)
  end

  defp within_grant_pool?(state, category, now_ms, pool_share, est_micro_usd) do
    spend_entries = prune_old(Map.get(state.spend, category, []), now_ms)
    grant_entries = prune_old(Map.get(state.grants, category, []), now_ms)

    Enum.all?([:daily, :weekly, :monthly], fn window ->
      cutoff = window_cutoff_ms(window, state, category, now_ms)
      grant_total = window_spend(grant_entries, cutoff)

      case get_in(state.envelopes, [category, window]) do
        cap when is_integer(cap) ->
          grant_total + est_micro_usd <= round(cap * pool_share)

        _advisory_or_missing ->
          total = window_spend(spend_entries, cutoff) + grant_total
          total == 0 or est_micro_usd <= share_headroom_micro_usd(grant_total, total, pool_share)
      end
    end)
  end

  defp evaluate_role_share(state, category, window, subject, share, target, subject_spend, total) do
    key = {category, window, subject}
    breached? = share > target
    was_breached? = MapSet.member?(state.role_share_alerts, key)

    cond do
      breached? and not was_breached? ->
        EventLog.append(@envelope_stream, "role_share_exceeded", %{
          category: category,
          window: window,
          role: subject,
          share: share,
          target: target,
          spend_micro_usd: subject_spend,
          total_spend_micro_usd: total
        })

        Logger.warning(
          "[cost_ledger] role_share_exceeded #{category}/#{window} #{subject} " <>
            "share=#{Float.round(share, 4)} target=#{target}"
        )

        %{state | role_share_alerts: MapSet.put(state.role_share_alerts, key)}

      not breached? and was_breached? ->
        %{state | role_share_alerts: MapSet.delete(state.role_share_alerts, key)}

      true ->
        state
    end
  end

  defp replay_persisted_state(state) do
    now_ms = System.system_time(:millisecond)

    {spend, spend_cut?} = replay_stream(state, @cost_stream, "metered", now_ms, &replay_role/1)

    {grants, grants_cut?} =
      replay_stream(state, @grant_stream, "grant_issued", now_ms, &replay_beneficiary/1)

    truncated =
      for {stream, true} <- [{@cost_stream, spend_cut?}, {@grant_stream, grants_cut?}], do: stream

    window_5h_start =
      Map.new(spend, fn {category, entries} -> {category, fold_5h_start(entries)} end)

    totals =
      Map.new(spend, fn {c, entries} -> {c, window_spend(entries, now_ms - @thirty_d_ms)} end)

    event_count = Enum.sum(Enum.map(spend, fn {_, e} -> length(e) end))

    if event_count > 0 or Enum.any?(grants, fn {_, e} -> e != [] end) do
      Logger.info(
        "[cost_ledger] boot replay: #{event_count} metered events over 30d → " <>
          "#{inspect(totals)} micro_usd, 5h window starts #{inspect(window_5h_start)}"
      )
    end

    %{
      state
      | spend: spend,
        grants: grants,
        window_5h_start: window_5h_start,
        replay_truncated: truncated
    }
  end

  defp replay_stream(state, stream, type, now_ms, third_fun) do
    cutoff = now_ms - @thirty_d_ms
    {events, truncated?} = read_replay(state, stream)

    events
    |> Enum.filter(&(Map.get(&1, :type) == type))
    |> Enum.reduce(%{api: [], local_shadow: []}, fn event, acc ->
      payload = Map.get(event, :payload) || %{}

      with {:ok, category} <- replay_category(payload),
           {:ok, at_ms} when at_ms >= cutoff <- replay_at_ms(event),
           {:ok, amount} <- replay_amount(payload) do
        Map.update!(acc, category, &[{at_ms, amount, third_fun.(payload)} | &1])
      else
        _ -> acc
      end
    end)
    |> Map.new(fn {category, entries} -> {category, Enum.reverse(entries)} end)
    |> then(&{&1, truncated?})
  end

  defp read_replay(state, stream) do
    limit = state.replay_limit
    events = state.replay_source.(stream, limit)
    truncated? = length(events) >= limit

    if truncated? do
      Logger.warning(
        "[cost_ledger] boot replay of #{stream} hit its #{limit}-event ceiling — reads are " <>
          "newest-first, so the OLDEST events were truncated and the 30d window may under-count"
      )
    end

    {events, truncated?}
  rescue
    e ->
      Logger.warning("[cost_ledger] boot replay of #{stream} failed: #{Exception.message(e)}")
      {[], false}
  catch
    :exit, reason ->
      Logger.warning("[cost_ledger] boot replay of #{stream} exited: #{inspect(reason)}")
      {[], false}
  end

  defp replay_category(%{"category" => "api"}), do: {:ok, :api}
  defp replay_category(%{"category" => "local_shadow"}), do: {:ok, :local_shadow}
  defp replay_category(_), do: :error

  defp replay_amount(%{"micro_usd" => n}) when is_integer(n), do: {:ok, n}
  defp replay_amount(%{"micro_usd" => n}) when is_float(n), do: {:ok, round(n)}
  defp replay_amount(_), do: :error

  defp replay_at_ms(%{at: %DateTime{} = at}), do: {:ok, DateTime.to_unix(at, :millisecond)}

  defp replay_at_ms(%{at: %NaiveDateTime{} = at}),
    do: {:ok, at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)}

  defp replay_at_ms(_), do: :error

  defp replay_role(payload) do
    case get_in(payload, ["attribution", "role"]) do
      nil ->
        :actor

      role when is_binary(role) ->
        try do
          String.to_existing_atom(role)
        rescue
          ArgumentError -> role
        end

      role ->
        role
    end
  end

  defp replay_beneficiary(payload), do: Map.get(payload, "beneficiary", "unknown")
  defp fold_5h_start([]), do: nil

  defp fold_5h_start(entries) do
    entries
    |> Enum.reverse()
    |> Enum.reduce(nil, fn {t, _, _}, start ->
      cond do
        is_nil(start) -> t
        t - start >= @five_h_ms -> t
        true -> start
      end
    end)
  end

  defp prune_old(entries, now_ms) do
    cutoff = now_ms - @thirty_d_ms
    Enum.filter(entries, fn {t, _, _} -> t >= cutoff end)
  end

  defp window_spend(entries, cutoff_ms) do
    entries
    |> Enum.filter(fn {t, _, _} -> t >= cutoff_ms end)
    |> Enum.reduce(0, fn {_, amount, _}, acc -> acc + amount end)
  end

  defp window_spend_by_role(entries, cutoff_ms) do
    entries
    |> Enum.filter(fn {t, _, _} -> t >= cutoff_ms end)
    |> Enum.reduce(%{}, fn {_, amount, role}, acc ->
      Map.update(acc, role, amount, &(&1 + amount))
    end)
  end

  defp window_cutoff_ms(:monthly, _state, _category, now_ms), do: now_ms - @thirty_d_ms

  defp window_cutoff_ms(:weekly, _state, _category, now_ms),
    do: week_start_ms(now_ms)

  defp window_cutoff_ms(:daily, state, category, now_ms),
    do: live_5h_start(state, category, now_ms) || now_ms

  defp live_5h_start(state, category, now_ms) do
    case Map.get(state.window_5h_start, category) do
      start when is_integer(start) and now_ms - start < @five_h_ms -> start
      _ -> nil
    end
  end

  defp next_5h_start(state, category, now_ms) do
    case Map.get(state.window_5h_start, category) do
      nil -> now_ms
      start when now_ms - start >= @five_h_ms -> now_ms
      start -> start
    end
  end

  defp retry_at_ms(:daily, state, now_ms) do
    (live_5h_start(state, :api, now_ms) || now_ms) + @five_h_ms
  end

  defp retry_at_ms(:weekly, _state, now_ms) do
    week_start_ms(now_ms) + 7 * 86_400_000
  end

  defp retry_at_ms(:monthly, state, now_ms) do
    case Map.get(state.spend, :api, []) do
      [] -> now_ms
      entries -> (entries |> Enum.map(&elem(&1, 0)) |> Enum.min()) + @thirty_d_ms
    end
  end

  @doc "The start of the ISO week (Monday 00:00 UTC) containing `now_ms`, in milliseconds."
  @spec week_start_ms(integer()) :: integer()
  def week_start_ms(now_ms) do
    today = now_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_date()
    monday = Date.add(today, 1 - Date.day_of_week(today))
    monday |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)
  end

  defp enforcing?, do: :persistent_term.get(@mode_key, :observe) in [:alert, :enforce]
end
