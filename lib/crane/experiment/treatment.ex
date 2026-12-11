# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiment.Treatment do
  @moduledoc """
  Applies experiment treatments to jobs as they reach their first step. It caches open
  experiments from the experiment ledger, then for each incoming job checks actor membership,
  channel, goal prefix, activation filtering and any prefetch guard. An admitted job claims a
  slot under the experiment's max_units through an atomic counter, the assignment is appended
  to the experiment's event stream, and arm metadata is merged into the job. Variant arms may
  also run a prefetch or carry a role-doc override or hint line. Errors are recorded through
  the fail-soft path and produce no assignment.
  - refresh/1 reloads open experiments into the cache and returns counts.
  - at_step_one/3 assigns a job to an arm, returning :none, {:full, ids} or {:assigned, id,
    arm}.
  - assignments/2 tallies assignments per arm for one experiment.
  - role_override/2 and hint_line/2 read treatment text stored in a job's metadata.
  """

  require Logger

  alias Crane.Experiment

  @cache {__MODULE__, :open}
  @activation_channels ["activation", "activation_ext"]
  @hint_meta :experiment_hint
  @role_meta :role_doc_override

  @spec stream(String.t()) :: String.t()
  def stream(id), do: "experiment:" <> id

  @spec cached() :: [map()]
  def cached, do: :persistent_term.get(@cache, [])

  @doc false
  def put_cache(entries) when is_list(entries) do
    if entries != cached(), do: :persistent_term.put(@cache, entries)
    :ok
  end

  @doc false
  def clear_cache, do: put_cache([])

  @spec refresh(keyword()) :: map()
  def refresh(opts \\ []) do
    ledger =
      case Keyword.fetch(opts, :ledger) do
        {:ok, l} -> {:ok, l}
        :error -> Experiment.current(Keyword.take(opts, [:fetch_fn]))
      end

    case ledger do
      {:ok, l} ->
        old = Map.new(cached(), &{&1.id, &1})
        count_fn = Keyword.get(opts, :count_fn, &count_assigned/2)

        entries =
          l
          |> Map.values()
          |> Enum.filter(&(&1.status == "open" and Experiment.runtime_opened?(&1)))
          |> Enum.sort_by(& &1.id)
          |> Enum.flat_map(&entry(&1, old[&1.id], count_fn, opts))

        put_cache(entries)

        %{
          open: length(entries),
          full: Enum.count(entries, &(:atomics.get(&1.counter, 1) >= &1.max_units))
        }

      {:error, reason} ->
        Crane.FailSoft.record("experiment_treatment.refresh", reason)
        %{error: inspect(reason) |> String.slice(0, 200)}
    end
  rescue
    e ->
      Crane.FailSoft.record("experiment_treatment.refresh", e)
      %{error: Exception.message(e)}
  catch
    kind, reason ->
      Crane.FailSoft.record("experiment_treatment.refresh", {kind, reason})
      %{error: inspect({kind, reason})}
  end

  defp entry(%{design: d} = x, old, count_fn, opts) do
    treatment = d["treatment"] || %{}

    prefetch =
      case treatment do
        %{"kind" => "prefetch", "key" => key} ->
          profile_fn =
            Keyword.get(opts, :profile_fn, &Crane.Improvement.RoutineProfile.newest_row/1)

          case Experiment.prefetch_form(profile_fn.(key), Keyword.take(opts, [:manifest_fn])) do
            {:ok, form} -> form
            _ -> :unsupported
          end

        _ ->
          nil
      end

    if prefetch == :unsupported do
      Crane.FailSoft.record("experiment_treatment.prefetch_unsupported", x.id)
      []
    else
      counter = (old && old.counter) || :atomics.new(1, [])
      seeded = count_fn.(x.id, d["max_units"])

      if is_integer(seeded) and seeded > :atomics.get(counter, 1),
        do: :atomics.put(counter, 1, seeded)

      names = d["arms"]["names"]
      weights = d["arms"]["weights"] || List.duplicate(1, length(names))

      [
        %{
          id: x.id,
          members: d["members"],
          max_units: d["max_units"],
          arms: Enum.zip(names, weights),
          baseline: hd(names),
          channel: d["channel"],
          goal_prefix: d["goal_prefix"],
          include_activation: d["include_activation"] == true,
          treatment: treatment,
          prefetch_form: prefetch,
          counter: counter
        }
      ]
    end
  end

  defp count_assigned(id, max_units) do
    case Crane.EventLog.fetch(stream(id), max_units + 1) do
      {:ok, events, _} -> Enum.count(events, &(&1.type == Experiment.assigned_event()))
      _ -> nil
    end
  end

  @spec assignments(map(), keyword()) :: map()
  def assignments(%{id: id, design: d}, opts \\ []) do
    fetch =
      Keyword.get(opts, :fetch_fn, fn ->
        Crane.EventLog.fetch(stream(id), (d["max_units"] || 0) + 1)
      end)

    case fetch.() do
      {:ok, events, _} ->
        base = Map.new(d["arms"]["names"], &{&1, 0})

        events
        |> Enum.filter(&(&1.type == Experiment.assigned_event()))
        |> Enum.reduce(base, fn e, acc ->
          Map.update(acc, e.payload["arm"] || e.payload[:arm], 1, &(&1 + 1))
        end)

      other ->
        %{"error" => inspect(other) |> String.slice(0, 200)}
    end
  rescue
    e -> %{"error" => Exception.message(e)}
  end

  @spec at_step_one(String.t(), map(), keyword()) ::
          :none | {:full, [String.t()]} | {:assigned, String.t(), String.t()}
  def at_step_one(job_id, payload, opts \\ []) do
    with :on <- Keyword.get(opts, :mode, Experiment.mode()),
         [_ | _] = open <- Keyword.get(opts, :cached, cached()),
         actor when is_binary(actor) <- field(payload, :actor_id),
         [_ | _] = admitting <- Enum.filter(open, &admits?(&1, actor, payload)),
         true <- Keyword.get(opts, :demand_fn, &demand?/1).(job_id),
         meta = Keyword.get(opts, :meta_fn, &job_meta/1).(job_id) || %{},
         nil <- meta[:experiment] do
      assign(job_id, payload, actor, admitting, meta, opts)
    else
      _ -> :none
    end
  rescue
    e ->
      Crane.FailSoft.record("experiment_treatment.at_step_one", e)
      :none
  catch
    kind, reason ->
      Crane.FailSoft.record("experiment_treatment.at_step_one", {kind, reason})
      :none
  end

  @doc false
  def admits?(e, actor, payload) do
    channel = field(payload, :channel)
    goal = field(payload, :goal) || ""
    root = field(payload, :correlation_root)

    actor in e.members and
      (is_nil(e.channel) or e.channel == channel) and
      (is_nil(e.goal_prefix) or String.starts_with?(goal, e.goal_prefix)) and
      (e.include_activation or
         not (channel in @activation_channels or
                (is_binary(root) and String.starts_with?(root, "workshop:")))) and
      prefetch_instance?(e, goal)
  end

  defp prefetch_instance?(%{prefetch_form: %{guard: %{goal_prefix: p}}}, goal),
    do: String.starts_with?(goal, p)

  defp prefetch_instance?(%{prefetch_form: nil}, _goal), do: true
  defp prefetch_instance?(_, _), do: false

  defp assign(job_id, payload, actor, admitting, meta, opts) do
    case Enum.find(admitting, &take_slot?/1) do
      nil ->
        {:full, Enum.map(admitting, & &1.id)}

      e ->
        arm = Experiment.arm(e.id, job_id, e.arms)
        corr = meta[:correlation_id] || "job:" <> job_id
        append = Keyword.get(opts, :append, &default_append/4)

        append.(
          stream(e.id),
          Experiment.assigned_event(),
          %{"experiment" => e.id, "job_id" => job_id, "actor" => actor, "arm" => arm},
          correlation_id: corr
        )

        merge = Keyword.get(opts, :merge_fn, &Crane.ContextBuffer.merge_job_meta/2)
        variant? = arm != e.baseline

        merge.(
          job_id,
          Map.merge(
            %{experiment: e.id, experiment_arm: arm},
            if(variant?, do: meta_treatment(e.treatment), else: %{})
          )
        )

        if variant? and e.treatment["kind"] == "prefetch" do
          prefetch =
            Keyword.get(
              opts,
              :prefetch_fn,
              &run_prefetch(&1, &2, &3, &4, Keyword.get(opts, :prefetch_opts, []))
            )

          prefetch.(job_id, payload, e.treatment["key"], e.prefetch_form)
        end

        {:assigned, e.id, arm}
    end
  end

  defp take_slot?(e) do
    if :atomics.add_get(e.counter, 1, 1) <= e.max_units do
      true
    else
      :atomics.sub(e.counter, 1, 1)
      false
    end
  end

  defp meta_treatment(%{"kind" => "role_doc", "body" => body}), do: %{@role_meta => body}
  defp meta_treatment(%{"kind" => "hint", "line" => line}), do: %{@hint_meta => line}
  defp meta_treatment(_), do: %{}

  defp run_prefetch(job_id, payload, key, form, extra) do
    Crane.Improvement.RoutinePrefetch.at_step_one(
      job_id,
      payload,
      Keyword.merge(
        [
          keys_fn: fn _caller -> [{key, form}] end,
          applied_fn: fn _, _ -> :ok end,
          fallback_fn: fn _, _, _ -> :ok end,
          escalate_fn: fn _, _, _ -> :ok end
        ],
        extra
      )
    )
  end

  defp default_append(stream, type, payload, opts) do
    Crane.EventLog.append(stream, type, Crane.JsonSafe.sanitize(payload), opts)
  end

  @spec role_override(String.t() | nil, keyword()) :: String.t() | nil
  def role_override(job_id, opts \\ []), do: meta_value(job_id, "role_doc", @role_meta, opts)

  @spec hint_line(String.t() | nil, keyword()) :: String.t() | nil
  def hint_line(job_id, opts \\ []), do: meta_value(job_id, "hint", @hint_meta, opts)

  defp meta_value(job_id, kind, key, opts) when is_binary(job_id) do
    open = Keyword.get(opts, :cached, cached())

    if Enum.any?(open, &(&1.treatment["kind"] == kind)) do
      case Keyword.get(opts, :meta_fn, &job_meta/1).(job_id) do
        %{^key => v} when is_binary(v) and v != "" -> v
        _ -> nil
      end
    end
  rescue
    e ->
      Crane.FailSoft.record("experiment_treatment.#{kind}", e)
      nil
  catch
    kind2, reason ->
      Crane.FailSoft.record("experiment_treatment.#{kind}", {kind2, reason})
      nil
  end

  defp meta_value(_, _, _, _), do: nil

  defp job_meta(job_id) do
    Crane.ContextBuffer.get_job_meta(job_id)
  rescue
    e ->
      Crane.FailSoft.record("experiment_treatment.job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("experiment_treatment.job_meta", {:exit, reason})
      %{}
  end

  defp demand?(job_id), do: Crane.Context.Provenance.counts_job?(job_id, :demand)

  defp field(payload, k) when is_map(payload),
    do: Map.get(payload, k) || Map.get(payload, Atom.to_string(k))

  defp field(_, _), do: nil
end
