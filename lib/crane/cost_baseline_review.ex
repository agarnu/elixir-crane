# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.CostBaselineReview do
  @moduledoc """
  Periodically reviews crane's spend status against configured envelopes, budget band, grant
  pool, and orchestrator self-use caps, and flags divergences from baseline. It runs on a
  timer whose interval comes from the cost_baseline_review_interval_hours config key (default
  24) and can also be triggered on demand. Each review appends a baseline_review event to the
  cost:baseline stream and creates pending address-board items for decision-worthy findings,
  skipping any whose source_id is already pending. Baselines are never adjusted automatically.
  - run_review/0 runs a review now; last_review_at/0 returns the time of the last one.
  - evaluate/1 turns a cost status map into findings, or a single insufficient_data finding
    when monthly API spend is below the data floor.
  - decision_worthy?/1 is true for breach, over_pace, grant_pool_saturation, and
    self_use_saturation verdicts.
  - source_id/1 and build_item_attrs/1 build the stable identifier and item attributes for a
    finding.
  """

  use GenServer
  require Logger

  alias Crane.EventLog

  @stream "cost:baseline"
  @min_data_floor_micro_usd 500_000
  @alert_utilization 0.8

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def run_review, do: GenServer.call(__MODULE__, :run_review, :timer.seconds(30))

  def last_review_at, do: GenServer.call(__MODULE__, :last_review_at)

  @spec evaluate(map()) :: [map()]
  def evaluate(status) do
    api_monthly = get_in(status, [:spend_micro_usd, :api, :monthly]) || 0

    if api_monthly < @min_data_floor_micro_usd do
      [
        %{
          check: :data_floor,
          verdict: :insufficient_data,
          category: :api,
          window: :monthly,
          spend_micro_usd: api_monthly,
          floor_micro_usd: @min_data_floor_micro_usd
        }
      ]
    else
      envelope_findings(status) ++
        under_band_findings(status, api_monthly) ++
        grant_pool_findings(status) ++
        self_use_findings(status)
    end
  end

  @spec decision_worthy?(map()) :: boolean()
  def decision_worthy?(%{verdict: verdict}) do
    verdict in [:breach, :over_pace, :grant_pool_saturation, :self_use_saturation]
  end

  @spec source_id(map()) :: String.t()
  def source_id(%{check: check, category: category, window: window}) do
    "cost-baseline:#{check}:#{category}:#{window}"
  end

  @spec build_item_attrs(map()) :: map()
  def build_item_attrs(finding) do
    %{
      "title" =>
        "Cost baseline divergence: #{finding.verdict} (#{finding.category}/#{finding.window})",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => source_id(finding),
      "context" =>
        "CostBaselineReview found #{finding.verdict} on #{finding.category}/#{finding.window}: " <>
          "#{inspect(Map.drop(finding, [:check, :verdict, :category, :window]))}. " <>
          "Full history on the cost:baseline event stream.",
      "next_step" =>
        "Review crane spend vs baseline (CostLedger.status/0, cost:baseline stream) and decide " <>
          "whether to adjust envelopes/shares via config or accept the pace. Baselines are never " <>
          "auto-adjusted.",
      "tags" => ["crane", "cost-baseline", "budget"]
    }
  end

  @impl true
  def init(opts) do
    interval_hours =
      Keyword.get(
        opts,
        :interval_hours,
        Application.get_env(:crane, :cost_baseline_review_interval_hours, 24)
      )

    state = %{last_review_at: nil, interval_ms: interval_hours * 3_600_000}
    state = replay_last_review(state)
    schedule_review(state)

    Logger.info("[cost_baseline_review] started, last review: #{inspect(state.last_review_at)}")
    {:ok, state}
  end

  @impl true
  def handle_info(:review, state) do
    state = do_review(state)
    schedule_review(state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:run_review, _from, state) do
    {:reply, :ok, do_review(state)}
  end

  def handle_call(:last_review_at, _from, state) do
    {:reply, state.last_review_at, state}
  end

  defp do_review(state) do
    status = Crane.CostLedger.status()
    findings = evaluate(status)

    EventLog.append(@stream, "baseline_review", %{
      findings: findings,
      finding_count: length(findings),
      call_cost_profile: status[:call_cost_profile]
    })

    findings
    |> Enum.filter(&decision_worthy?/1)
    |> create_missing_items()

    %{state | last_review_at: DateTime.utc_now()}
  rescue
    e ->
      Logger.warning("[cost_baseline_review] review failed: #{inspect(e)}")
      %{state | last_review_at: DateTime.utc_now()}
  catch
    :exit, reason ->
      Logger.warning("[cost_baseline_review] review failed: #{inspect(reason)}")
      %{state | last_review_at: DateTime.utc_now()}
  end

  defp create_missing_items([]), do: :ok

  defp create_missing_items(findings) do
    pending_source_ids =
      Crane.AddressBoard.all_pending()
      |> Enum.map(&Map.get(&1, "source_id"))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    findings
    |> Enum.map(&build_item_attrs/1)
    |> Enum.reject(&MapSet.member?(pending_source_ids, &1["source_id"]))
    |> Enum.each(fn attrs ->
      case Crane.AddressBoard.create(attrs) do
        {:ok, item} ->
          Logger.warning("[cost_baseline_review] flagged #{attrs["source_id"]} as #{item["id"]}")

        {:error, reason} ->
          Logger.warning(
            "[cost_baseline_review] create failed for #{attrs["source_id"]}: #{inspect(reason)}"
          )
      end
    end)
  end

  defp envelope_findings(status) do
    for {category, windows} <- status.spend_micro_usd || %{},
        {window, spend} <- windows,
        cap = get_in(status, [:envelopes, category, window]),
        is_integer(cap) and cap > 0,
        spend / cap >= @alert_utilization do
      %{
        check: :envelope_pace,
        verdict: if(spend > cap, do: :breach, else: :over_pace),
        category: category,
        window: window,
        spend_micro_usd: spend,
        cap_micro_usd: cap,
        utilization: Float.round(spend / cap, 4)
      }
    end
  end

  defp under_band_findings(status, api_monthly) do
    case get_in(status, [:budget_band_micro_usd, :min]) do
      band_min when is_integer(band_min) and api_monthly < band_min ->
        [
          %{
            check: :budget_band,
            verdict: :under_band,
            category: :api,
            window: :monthly,
            spend_micro_usd: api_monthly,
            band_min_micro_usd: band_min
          }
        ]

      _ ->
        []
    end
  end

  defp grant_pool_findings(status) do
    pool_share = status[:orchestrator_grant_pool_share]

    for {category, windows} <- status[:grants_micro_usd] || %{},
        is_number(pool_share) and pool_share > 0,
        {window, granted} <- windows,
        cap = get_in(status, [:envelopes, category, window]),
        is_integer(cap) and cap > 0,
        pool = round(cap * pool_share),
        pool > 0 and granted / pool >= @alert_utilization do
      %{
        check: :grant_pool,
        verdict: :grant_pool_saturation,
        category: category,
        window: window,
        granted_micro_usd: granted,
        pool_micro_usd: pool,
        utilization: Float.round(granted / pool, 4)
      }
    end
  end

  defp self_use_findings(status) do
    caps = status[:orchestrator_self_use_envelope_micro_usd] || %{}

    for {category, windows} <- status[:spend_by_role_micro_usd] || %{},
        {window, by_role} <- windows,
        orch = Map.get(by_role, :orchestrator, 0),
        cap = Map.get(caps, window),
        is_integer(cap) and cap > 0,
        orch / cap >= @alert_utilization do
      %{
        check: :self_use,
        verdict: :self_use_saturation,
        category: category,
        window: window,
        orchestrator_spend_micro_usd: orch,
        self_use_cap_micro_usd: cap,
        utilization: Float.round(orch / cap, 4)
      }
    end
  end

  defp replay_last_review(state) do
    case EventLog.recent(@stream, 1) do
      [%{at: at} | _] -> %{state | last_review_at: at}
      _ -> state
    end
  end

  defp schedule_review(state) do
    delay =
      case state.last_review_at do
        nil ->
          state.interval_ms

        last ->
          elapsed = DateTime.diff(DateTime.utc_now(), last, :millisecond)
          max(state.interval_ms - elapsed, :timer.seconds(5))
      end

    Process.send_after(self(), :review, delay)
  end
end
