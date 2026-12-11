# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.FixMemory.AutoFlip do
  @moduledoc """
  Auto-flip controller for the FixMemory mode, which switches between :off, :observe and
  :enact. It reads recorded fix_recall and fix_recorded events, computes how often a recalled
  fix would mechanically have applied to a failing call, and flips the mode to :enact only
  when the row count and rate meet fixed thresholds and no operator decision is latched. Every
  mode change is persisted to a decision file, appended to the event log, and surfaced to the
  board and a notification channel. A GenServer runs a periodic check on a timer and exposes
  status and evidence for introspection.

  - check/1 evaluates the evidence and flips the mode when decide/1 returns :flip
  - evidence/1 queries recent fix_recall rows and fix_recorded changes
  - set_mode/2 changes the mode, persists the decision, and records the event
  - read_decision/0 loads the persisted decision file
  - status/0 reports the mode, thresholds, decision, and current evidence
  """

  use GenServer

  use Crane.Introspectable,
    name: "fix_memory_auto_flip",
    summary: "FixMemory mode (observe/enact), the auto-flip thresholds and evidence so far",
    via: :status

  require Logger

  alias Crane.{AddressBoard, EventLog, Repo}
  alias Crane.Jobs.FixMemory
  @min_rows 20
  @min_rate 0.80
  @scan_limit 5_000

  @stream "governance:fix_memory"
  @source_id "fix-memory-autoflip"
  @default_path "/data/governance/fix-memory-mode.json"
  @opaque_values ["(text changed)", "(id changed)"]

  @tick_ms 60 * 60 * 1000
  @notice_cap 4_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    apply_persisted_decision()

    if Keyword.get(opts, :tick, true), do: schedule_tick()
    {:ok, %{}}
  end

  @spec apply_persisted_decision() :: :env_pinned | :none | {:applied, atom()}
  def apply_persisted_decision do
    case {Application.fetch_env(:crane, :fix_memory_mode), read_decision()} do
      {{:ok, pinned}, _} ->
        Application.put_env(:crane, :fix_memory_env_pinned, true)

        Logger.info(
          "[fix-memory-autoflip] FIX_MEMORY_MODE pins mode=#{pinned}; persisted decision ignored"
        )

        :env_pinned

      {:error, %{"mode" => mode} = decision} when is_binary(mode) ->
        case parse_mode(mode) do
          nil ->
            :none

          parsed ->
            Application.put_env(:crane, :fix_memory_mode, parsed)

            Logger.info(
              "[fix-memory-autoflip] restored mode=#{parsed} from #{path()} " <>
                "(decided by #{decision["by"]} at #{decision["at"]})"
            )

            {:applied, parsed}
        end

      _ ->
        :none
    end
  rescue
    e ->
      Logger.warning("[fix-memory-autoflip] boot restore failed: #{Exception.message(e)}")
      :none
  end

  @impl true
  def handle_info(:tick, state) do
    check()
    schedule_tick()
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def handle_call(:check, _from, state), do: {:reply, check(), state}

  defp schedule_tick, do: Process.send_after(self(), :tick, tick_ms())

  defp tick_ms, do: Application.get_env(:crane, :fix_memory_autoflip_tick_ms, @tick_ms)

  @spec check(keyword()) :: {:flipped, map()} | {:hold, term(), map()}
  def check(opts \\ []) do
    evidence = evidence(opts)

    case decide(evidence) do
      :flip ->
        flip(evidence)
        {:flipped, evidence}

      {:hold, reason} ->
        {:hold, reason, evidence}
    end
  rescue
    e ->
      Logger.warning("[fix-memory-autoflip] check failed: #{Exception.message(e)}")
      {:hold, {:error, Exception.message(e)}, %{}}
  catch
    :exit, _ -> {:hold, :unavailable, %{}}
  end

  @spec decide(map()) :: :flip | {:hold, term()}
  def decide(%{error: reason}), do: {:hold, {:unavailable, reason}}
  def decide(%{mode: :off}), do: {:hold, :mode_off}
  def decide(%{mode: :enact}), do: {:hold, :already_enact}
  def decide(%{decided_by: "operator"}), do: {:hold, :operator_override}
  def decide(%{rows: rows}) when rows < @min_rows, do: {:hold, {:too_few_rows, rows, @min_rows}}
  def decide(%{rate: rate}) when rate < @min_rate, do: {:hold, {:rate_below, rate, @min_rate}}
  def decide(%{rows: _, rate: _}), do: :flip
  def decide(_), do: {:hold, :no_evidence}

  @spec evidence(keyword()) :: map()
  def evidence(opts \\ []) do
    since = Keyword.get(opts, :since)

    with {:ok, recalls} <- query_recalls(since),
         {:ok, changes_by_id} <- query_changes() do
      tally(recalls, changes_by_id)
      |> Map.merge(%{
        mode: FixMemory.mode(),
        decided_by: (read_decision() || %{})["by"],
        thresholds: %{min_rows: @min_rows, min_rate: @min_rate}
      })
    else
      {:error, reason} -> %{error: inspect(reason) |> String.slice(0, 200)}
    end
  end

  @spec tally([map()], %{optional(String.t()) => [map()]}) :: map()
  def tally(recalls, changes_by_id) do
    applicable =
      Enum.count(recalls, fn recall ->
        failed = Map.get(recall, "failed_params") || %{}

        recall
        |> Map.get("fixes")
        |> List.wrap()
        |> Enum.any?(fn id -> applicable?(failed, Map.get(changes_by_id, id, [])) end)
      end)

    rows = length(recalls)

    %{
      rows: rows,
      applicable: applicable,
      rate: if(rows == 0, do: 0.0, else: applicable / rows)
    }
  end

  @spec applicable?(map(), [map()]) :: boolean()
  def applicable?(failed_params, changes) when is_map(failed_params) and is_list(changes) do
    Enum.any?(changes, fn change ->
      path = value(change, "path")
      before = value(change, "before")

      is_binary(path) and is_binary(before) and before not in @opaque_values and
        Map.get(failed_params, path, "(absent)") == before
    end)
  end

  def applicable?(_failed_params, _changes), do: false
  defp value(%{"path" => v}, "path"), do: v
  defp value(%{path: v}, "path"), do: v
  defp value(%{"before" => v}, "before"), do: v
  defp value(%{before: v}, "before"), do: v
  defp value(_change, _key), do: nil

  defp flip(evidence) do
    set_mode(:enact, by: :auto, evidence: evidence)
  end

  @spec set_mode(:off | :observe | :enact, keyword()) :: {:ok, map()}
  def set_mode(new_mode, opts \\ []) when new_mode in [:off, :observe, :enact] do
    by = Keyword.get(opts, :by, :operator)
    evidence = Keyword.get(opts, :evidence, %{})
    previous = FixMemory.mode()

    Application.put_env(:crane, :fix_memory_mode, new_mode)

    decision = %{
      "mode" => to_string(new_mode),
      "from" => to_string(previous),
      "by" => to_string(by),
      "at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "rows" => Map.get(evidence, :rows),
      "applicable" => Map.get(evidence, :applicable),
      "rate" => Map.get(evidence, :rate),
      "note" => Keyword.get(opts, :note)
    }

    durable? = write_decision(decision)

    Logger.info(
      "[fix-memory-autoflip] mode #{previous} -> #{new_mode} by #{by} (durable: #{durable?})"
    )

    safely(fn ->
      EventLog.append(@stream, "fix_memory_mode_flip", %{
        from: to_string(previous),
        to: to_string(new_mode),
        by: to_string(by),
        durable: durable?,
        rows: Map.get(evidence, :rows),
        applicable: Map.get(evidence, :applicable),
        rate: Map.get(evidence, :rate),
        thresholds: %{min_rows: @min_rows, min_rate: @min_rate}
      })
    end)

    if by == :auto do
      safely(fn -> AddressBoard.create(board_attrs(previous, new_mode, evidence, durable?)) end)

      if previous != new_mode do
        safely(fn -> notify_flip(previous, new_mode, evidence, durable?) end)
      end
    end

    {:ok, Map.put(decision, "durable", durable?)}
  end

  defp notify_flip(previous, new_mode, evidence, durable?) do
    case destination_fn().() do
      {:ok, chat_id} ->
        text = flip_notice_text(previous, new_mode, evidence, durable?)

        case notify_fn().(chat_id, text, @source_id) do
          :ok ->
            Logger.info("[fix-memory-autoflip] flip notice sent to #{chat_id}")
            :ok

          other ->
            Logger.warning("[fix-memory-autoflip] flip notice not delivered: #{inspect(other)}")
            other
        end

      {:error, reason} ->
        Logger.warning(
          "[fix-memory-autoflip] flip notice has no destination (#{inspect(reason)}) — " <>
            "the mode change is live and on the board regardless"
        )

        {:error, reason}
    end
  end

  @spec flip_notice_text(atom(), atom(), map(), boolean()) :: String.t()
  def flip_notice_text(previous, new_mode, evidence, durable?) do
    attrs = board_attrs(previous, new_mode, evidence, durable?)

    ("crane changed one of its own behaviour modes: FixMemory :#{previous} -> :#{new_mode}.\n\n" <>
       attrs["context"] <> "\n\n" <> attrs["next_step"])
    |> String.slice(0, @notice_cap)
  end

  defp destination_fn do
    Application.get_env(
      :crane,
      :fix_memory_flip_destination_fn,
      fn -> Crane.Channels.StandingMedia.destination() end
    )
  end

  defp notify_fn do
    Application.get_env(
      :crane,
      :fix_memory_flip_notify_fn,
      &Crane.Channels.Telegram.push_reply/3
    )
  end

  @spec board_attrs(atom(), atom(), map(), boolean()) :: map()
  def board_attrs(previous, new_mode, evidence, durable?) do
    rows = Map.get(evidence, :rows, 0)
    applicable = Map.get(evidence, :applicable, 0)
    pct = evidence |> Map.get(:rate, 0.0) |> Kernel.*(100) |> Float.round(1)

    durability_note =
      if durable?,
        do: "The decision is persisted, so it survives the next rebuild.",
        else:
          "WARNING: the decision could NOT be persisted (#{path()} unwritable), so crane " <>
            "reverts to :observe at the next restart. The flip is live right now regardless."

    %{
      "title" => "crane flipped FixMemory :#{previous} -> :#{new_mode} on its own",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "high",
      "source_id" => @source_id,
      "context" =>
        "The FixMemory auto-flip thresholds are met: #{rows} fix_recall rows (>= #{@min_rows}), and in " <>
          "#{applicable} of them (#{pct}%, >= #{trunc(@min_rate * 100)}%) the recalled fix would " <>
          "mechanically have applied -- the failing call held exactly the value an earlier " <>
          "recorded fix changed away from. FixMemory now PUSHES that record into a failing job's " <>
          "context instead of only logging it, so parameter values written by one job can reach " <>
          "another job's prompt (short scalars only). The rate is a floor, not a verdict: it counts " <>
          "fixes that mechanically fit, not fixes that were right for the request. " <>
          durability_note,
      "next_step" =>
        "Read a few recalls and judge whether the fix genuinely suited the request: " <>
          "SELECT data->>'text', data->'failed_params' FROM eventstore.events WHERE " <>
          "event_type='fix_recall' ORDER BY created_at DESC LIMIT 20; " <>
          "To undo (this also permanently stops crane re-flipping it): " <>
          "POST /jobs/fix-memory/mode with {\"mode\":\"observe\"}",
      "tags" => ["crane", "fix-memory", "mode-change", "self-improvement"]
    }
  end

  @spec status() :: map()
  def status do
    decision = read_decision()

    %{
      mode: FixMemory.mode(),
      thresholds: %{min_rows: @min_rows, min_rate: @min_rate},
      decision: decision,
      env_pinned: Application.get_env(:crane, :fix_memory_env_pinned, false),
      auto_flip_latched_off: (decision || %{})["by"] == "operator",
      path: path(),
      evidence: evidence()
    }
  end

  defp query_recalls(since) do
    {clause, params} = if since, do: {"AND created_at >= $1", [since]}, else: {"", []}

    sql = """
    SELECT data->'fixes', data->'failed_params'
    FROM eventstore.events
    WHERE event_type = 'fix_recall' #{clause}
    ORDER BY created_at DESC
    LIMIT #{@scan_limit}
    """

    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [fixes, failed] -> %{"fixes" => fixes, "failed_params" => failed} end)}

      other ->
        {:error, other}
    end
  end

  defp query_changes do
    sql = """
    SELECT data->>'id', data->'changes'
    FROM eventstore.events
    WHERE event_type = 'fix_recorded' AND data->>'id' IS NOT NULL
    """

    case Repo.query(sql) do
      {:ok, %{rows: rows}} ->
        {:ok, Map.new(rows, fn [id, changes] -> {id, List.wrap(changes)} end)}

      other ->
        {:error, other}
    end
  end

  defp path, do: Application.get_env(:crane, :fix_memory_decision_path, @default_path)

  @doc false
  def read_decision do
    with p when is_binary(p) <- path(),
         {:ok, body} <- File.read(p),
         {:ok, %{"mode" => _} = decision} <- Jason.decode(body) do
      decision
    else
      _ -> nil
    end
  end

  defp write_decision(decision) do
    p = path()

    with true <- is_binary(p),
         :ok <- File.mkdir_p(Path.dirname(p)),
         {:ok, body} <- Jason.encode(decision, pretty: true),
         :ok <- File.write(p, body) do
      true
    else
      other ->
        Logger.warning(
          "[fix-memory-autoflip] could not persist decision to #{inspect(p)}: #{inspect(other)}"
        )

        false
    end
  rescue
    e ->
      Logger.warning("[fix-memory-autoflip] could not persist decision: #{Exception.message(e)}")
      false
  end

  defp parse_mode("off"), do: :off
  defp parse_mode("observe"), do: :observe
  defp parse_mode("enact"), do: :enact
  defp parse_mode(_), do: nil

  defp safely(fun) do
    fun.()
  rescue
    e -> Logger.warning("[fix-memory-autoflip] surfacing step failed: #{Exception.message(e)}")
  catch
    :exit, _ -> :ok
  end
end
