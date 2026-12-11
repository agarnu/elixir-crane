# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.AwaitWatcher do
  @moduledoc """
  Resolves which await watchers should hold a job that is waiting on open obligations. It
  defines the behaviour that watcher modules implement and the lookup helpers that use it. The
  watcher list comes from the application's :await_watchers setting, with a default watcher
  used when none is configured. Open obligations for a job are grouped under the first running
  watcher that reports them as watchable, and watcher failures are recorded through the
  fail-soft mechanism rather than raised. The module also supplies each watcher's await
  ceiling in milliseconds, falling back to 65 minutes when a watcher gives no valid value.
  - table/0 returns the configured watcher modules.
  - awaitable/2 maps a job's open obligation handles to the watchers that cover them.
  - group/1 buckets obligation entries by watcher.
  - watcher_for/1 finds the first watcher that accepts an entry.
  - ceiling_ms/2 returns a watcher's await ceiling in milliseconds.
  """

  @callback watchable?(Crane.Jobs.Obligations.entry()) :: boolean()

  @callback running?() :: boolean()

  @callback note_job_awaiting(String.t(), map(), [String.t()]) ::
              {:ok, pid(), non_neg_integer()} | {:error, term()}

  @callback await_ceiling_ms([String.t()]) :: pos_integer()
end

defmodule Crane.Jobs.AwaitWatchers do
  @moduledoc false

  @default [Crane.Mandate.PetitionWatch]

  @spec table() :: [module()]
  def table, do: Application.get_env(:crane, :await_watchers, @default)

  @spec awaitable(String.t(), map()) :: %{optional(module()) => [String.t()]}
  def awaitable(job_id, payload) do
    open =
      payload
      |> Crane.Jobs.Obligations.root_for(job_id)
      |> Crane.Jobs.Obligations.open_for(job_id)

    group(open)
  rescue
    e ->
      Crane.FailSoft.record("await_watchers.awaitable", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("await_watchers.awaitable", {:exit, reason})
      %{}
  end

  @spec group([Crane.Jobs.Obligations.entry()]) :: %{optional(module()) => [String.t()]}
  def group(entries) when is_list(entries) do
    watchers = Enum.filter(table(), &safe_running?/1)

    entries
    |> Enum.reduce(%{}, fn entry, acc ->
      case Enum.find(watchers, &safe_watchable?(&1, entry)) do
        nil -> acc
        mod -> Map.update(acc, mod, [entry.handle], &Enum.uniq(&1 ++ [entry.handle]))
      end
    end)
  end

  @spec watcher_for(Crane.Jobs.Obligations.entry()) :: module() | nil
  def watcher_for(entry), do: Enum.find(table(), &safe_watchable?(&1, entry))

  @spec ceiling_ms(module(), [String.t()]) :: pos_integer()
  def ceiling_ms(mod, handles) do
    case mod.await_ceiling_ms(handles) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> 65 * 60_000
    end
  rescue
    _ -> 65 * 60_000
  catch
    :exit, _ -> 65 * 60_000
  end

  defp safe_running?(mod) do
    mod.running?()
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp safe_watchable?(mod, entry) do
    mod.watchable?(entry) == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end
end
