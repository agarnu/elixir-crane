# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.CostLedger.Alert do
  @moduledoc """
  Formats and delivers spend alerts raised by the cost ledger. Envelope alerts are loud only
  at the over and overspend levels, while runaway and runaway-cleared alerts are always loud.
  Loud alerts run in a background task that creates a pending board item and sends a chat
  message, logging and returning each outcome. Runaway state is held in a persistent term so
  degraded reasons can be reported, and delivery is skipped entirely when the mode setting is
  off.
  - deliver/1 dispatches an alert and returns :off, :quiet, or :dispatched
  - loud?/1 decides whether an alert kind and level warrant delivery
  - message/1 renders the operator-facing text for each alert kind
  - board_attrs/1 builds the address board item for an alert
  - note_runaway/1 and degraded_reasons/0 record and report the active runaway state
  """

  require Logger

  @term {__MODULE__, :runaway}

  @type t :: %{
          required(:kind) => :envelope | :runaway | :runaway_cleared,
          optional(atom()) => term()
        }

  @spec mode() :: :on | :off
  def mode, do: Application.get_env(:crane, __MODULE__, []) |> Keyword.get(:mode, :on)

  @spec deliver(t()) :: :off | :quiet | :dispatched
  def deliver(alert) do
    cond do
      mode() == :off -> :off
      not loud?(alert) -> :quiet
      true -> spawn_delivery(alert)
    end
  rescue
    e ->
      Logger.warning("[cost_alert] deliver failed: #{Exception.message(e)}")
      :off
  end

  @spec loud?(t()) :: boolean()
  def loud?(%{kind: :envelope, level: level}), do: level in [:over, :overspend]
  def loud?(%{kind: kind}) when kind in [:runaway, :runaway_cleared], do: true
  def loud?(_), do: false

  defp spawn_delivery(alert) do
    fun = fn -> run_delivery(alert) end

    case Process.whereis(Crane.Background.TaskSupervisor) do
      nil -> Task.start(fun)
      _ -> Task.Supervisor.start_child(Crane.Background.TaskSupervisor, fun)
    end

    :dispatched
  end

  @doc false
  def run_delivery(alert, opts \\ []) do
    board = board(alert, opts)
    telegram = telegram(alert, opts)

    Logger.warning(
      "[cost_alert] #{alert.kind} #{inspect(Map.get(alert, :level))} -> board #{inspect(board)}, telegram #{inspect(telegram)}"
    )

    %{board: board, telegram: telegram}
  end

  defp board(%{kind: :runaway_cleared}, _opts), do: :skipped

  defp board(alert, opts) do
    attrs = board_attrs(alert)
    pending = Keyword.get(opts, :board_pending, &Crane.AddressBoard.all_pending/0)
    create = Keyword.get(opts, :board_create, &Crane.AddressBoard.create/1)

    if Enum.any?(pending.(), &(Map.get(&1, "source_id") == attrs["source_id"])) do
      :duplicate
    else
      case create.(attrs) do
        {:ok, item} -> {:created, item["id"]}
        other -> {:error, other}
      end
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp telegram(alert, opts) do
    destination =
      Keyword.get_lazy(opts, :destination, &Crane.Channels.StandingMedia.destination/0)

    push = Keyword.get(opts, :push_fn, &Crane.Channels.Telegram.push_reply/4)

    case destination do
      {:ok, chat_id} -> push.(chat_id, message(alert), "cost_ledger", record: false)
      other -> {:no_destination, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  @spec message(t()) :: String.t()
  def message(%{kind: :envelope} = a) do
    head =
      case a.level do
        :over ->
          "crane spend: the #{window_name(a.window)} API envelope is used up"

        :overspend ->
          "crane spend: the #{window_name(a.window)} API envelope is at #{pct(a.fraction)}"

        other ->
          "crane spend: #{other}, #{window_name(a.window)}"
      end

    pace =
      case Map.get(a, :projected_micro_usd) do
        p when is_integer(p) and p > 0 -> " At this pace the window ends near #{usd(p)}."
        _ -> ""
      end

    head <>
      " (#{usd(a.spend_micro_usd)} of #{usd(a.cap_micro_usd)}, resets #{when_utc(Map.get(a, :resets_at_ms))})." <>
      pace <>
      " Nothing is blocked: this is an alert, not a cap. The runaway line (#{usd(Map.get(a, :burn_line_micro_usd))}/hour) still stops a runaway." <>
      " [system notice, not part of the chat; ask Engineer about it]"
  end

  def message(%{kind: :runaway} = a) do
    "crane spend: RUNAWAY line crossed. #{usd(a.hour_micro_usd)} of API spend in the last hour " <>
      "(line #{usd(a.line_micro_usd)}/hour). " <>
      "New vendor calls are refused until the hour drains below the line." <>
      top_line(a) <>
      " To let it run anyway: POST /budget/cost/mode observe. [system notice, not part of the chat; ask Engineer about it]"
  end

  def message(%{kind: :runaway_cleared} = a) do
    "crane spend: runaway episode over. Last hour back to #{usd(a.hour_micro_usd)} " <>
      "(line #{usd(a.line_micro_usd)}/hour). #{a.denied} call(s) refused during it, " <>
      "#{minutes(a.duration_ms)} long. [system notice, not part of the chat]"
  end

  @spec board_attrs(t()) :: map()
  def board_attrs(%{kind: :runaway} = a) do
    %{
      "title" => "[cost] runaway spend line crossed: #{usd(a.hour_micro_usd)} in one hour",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "high",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "system:cost_ledger",
      "source_id" => "cost-runaway:#{a.category}:#{a.since_ms}",
      "context" =>
        "Crane.CostLedger's burn-rate line (#{usd(a.line_micro_usd)}/rolling hour) was crossed at " <>
          "#{when_utc(a.since_ms)}: #{usd(a.hour_micro_usd)} in the last hour." <>
          top_line(a) <>
          " New :api calls are refused while the hour stays above the line. The line is the only " <>
          "real spend gate; envelopes only alert.",
      "next_step" =>
        "Find what is spending (cost:usage `metered` rows of the last hour, by model and job) and " <>
          "whether it is a loop. Tell the operator. Lever: POST /budget/cost/mode observe lifts the line.",
      "tags" => ["crane", "cost", "runaway"]
    }
  end

  def board_attrs(%{kind: :envelope} = a) do
    %{
      "title" =>
        "[cost] #{window_name(a.window)} API envelope at #{pct(a.fraction)} " <>
          "(#{usd(a.spend_micro_usd)} of #{usd(a.cap_micro_usd)})",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "normal",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "system:cost_ledger",
      "source_id" => "cost-alert:#{a.category}:#{a.window}:#{a.window_start_ms}",
      "context" =>
        "The #{window_name(a.window)} :api envelope passed #{pct(a.fraction)}. " <>
          "This is an alert, not a cap: nothing is refused. Resets #{when_utc(Map.get(a, :resets_at_ms))}.",
      "next_step" =>
        "Check the week is ordinary work, not a pattern (cost:usage by model/job). Close once read.",
      "tags" => ["crane", "cost", "envelope"]
    }
  end

  @doc false
  @spec note_runaway(nil | map()) :: :ok
  def note_runaway(nil) do
    :persistent_term.erase(@term)
    :ok
  end

  def note_runaway(info) when is_map(info), do: :persistent_term.put(@term, info)

  @spec degraded_reasons() :: [String.t()]
  def degraded_reasons do
    case :persistent_term.get(@term, nil) do
      %{since_ms: since, line_micro_usd: line} ->
        [
          "cost runaway: :api spend passed #{usd(line)}/hour at #{when_utc(since)}; vendor calls refused"
        ]

      _ ->
        []
    end
  end

  defp top_line(a) do
    case Map.get(a, :top_models) do
      [_ | _] = tops ->
        " Top models in the hour: " <>
          Enum.map_join(tops, ", ", fn {m, u} -> "#{m} #{usd(u)}" end) <> "."

      _ ->
        ""
    end
  end

  defp window_name(:daily), do: "5-hour"
  defp window_name(:weekly), do: "weekly"
  defp window_name(:monthly), do: "30-day"
  defp window_name(other), do: to_string(other)

  @doc false
  def usd(n) when is_integer(n), do: "$" <> :erlang.float_to_binary(n / 1_000_000, decimals: 2)
  def usd(_), do: "$?"

  defp pct(f) when is_number(f), do: "#{round(f * 100)}%"
  defp pct(_), do: "?%"

  defp minutes(ms) when is_integer(ms), do: "#{max(div(ms, 60_000), 1)} min"
  defp minutes(_), do: "?"

  defp when_utc(ms) when is_integer(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%a %d %b %H:%MZ")
  end

  defp when_utc(_), do: "?"
end
