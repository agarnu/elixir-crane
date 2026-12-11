# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Background do
  @moduledoc """
  Runs fire-and-forget work beside jobs under a supervisor and reports how much of it is
  running. Each task is started under the background task supervisor as a temporary child and
  tagged with a label stored in its process dictionary. If the supervisor is not running, or
  starting a child under it fails, the work runs as an unsupervised task and a log message is
  written. The status function reports the number of running tasks, their counts grouped by
  label, and whether the supervisor is up.
  - start/2 launches a zero-arity function under an atom label.
  - status/0 returns running, by_label, and supervisor (:up or :down).
  - Processes without a readable label are counted as :unlabelled.
  """

  use Crane.Introspectable,
    name: "background",
    summary: "supervised fire-and-forget work beside jobs: how many run now, by label",
    via: :status

  require Logger

  @supervisor Crane.Background.TaskSupervisor

  def supervisor, do: @supervisor

  @spec start(atom(), (-> any())) :: :ok
  def start(label, fun) when is_atom(label) and is_function(fun, 0) do
    wrapped = fn ->
      Process.put(:crane_background_label, label)
      fun.()
    end

    case Process.whereis(@supervisor) do
      nil ->
        warn_once(label)
        _ = Task.start(wrapped)
        :ok

      _pid ->
        case Task.Supervisor.start_child(@supervisor, wrapped, restart: :temporary) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "[background] #{label} could not start under the supervisor (#{inspect(reason)}); running bare"
            )

            _ = Task.start(wrapped)
            :ok
        end
    end
  end

  @spec status() :: %{running: non_neg_integer(), by_label: %{atom() => non_neg_integer()}}
  def status do
    case Process.whereis(@supervisor) do
      nil ->
        %{running: 0, by_label: %{}, supervisor: :down}

      _ ->
        pids = Task.Supervisor.children(@supervisor)

        by_label =
          pids
          |> Enum.map(fn pid ->
            case Process.info(pid, :dictionary) do
              {:dictionary, d} -> Keyword.get(d, :crane_background_label, :unlabelled)
              _ -> :gone
            end
          end)
          |> Enum.reject(&(&1 == :gone))
          |> Enum.frequencies()

        %{running: length(pids), by_label: by_label, supervisor: :up}
    end
  end

  defp warn_once(label) do
    key = {:crane_background_warned, label}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.info(
        "[background] #{inspect(@supervisor)} is not running; #{label} runs as a bare task"
      )
    end
  end
end
