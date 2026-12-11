# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.PetitionWatch do
  @moduledoc """
  Parks jobs that are waiting on mandate petitions, the governance pipelines that must resolve
  before a gated action can run. It keeps a GenServer registry of which job is parked on which
  pipeline handles and watches those pipelines for terminal outcomes such as passed, rejected,
  withdrawn, overridden, or lapsed. When every handle a job waits on has resolved, it records
  the outcomes in the job's context and resumes the job's worker. If the worker exits or the
  job is rescoped, it releases the park instead, and it opens and releases matching trace
  records while appending park, resume, release, and drop events to the event log.
  - start_link/1 starts the watcher under its module name.
  - note_job_awaiting/3 parks a job on the given pipeline handles.
  - rescoped/3 withdraws the job's petitions and releases it, requiring a non-empty reason.
  - reconcile/0 runs a pass that resolves finished pipelines and drops parked jobs whose
    workers are gone.
  - status/0 reports the parked jobs, their petitions, and their await ceilings.
  """

  use GenServer

  use Crane.Introspectable,
    name: "petition_watch",
    summary: "jobs parked on a mandate petition, waiting for the vote to resolve",
    via: :status

  @behaviour Crane.Jobs.AwaitWatcher

  require Logger

  alias Crane.{ContextBuffer, EventLog}
  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.Jobs.Obligations

  @stream "governance:mandate"
  @opener "request_mandate"
  @trace_kind "gap:permission"
  @default_reconcile_ms 60_000
  @default_ceiling_ms 7 * 24 * 60 * 60_000
  @ceiling_margin_ms 60 * 60_000
  @terminal ~w(passed rejected withdrawn overridden lapsed)a

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl Crane.Jobs.AwaitWatcher
  def running?, do: GenServer.whereis(__MODULE__) != nil

  def trace_kind, do: @trace_kind

  def trace_key(pipeline_id) when is_binary(pipeline_id), do: "petition:" <> pipeline_id

  @impl Crane.Jobs.AwaitWatcher
  def watchable?(entry, opts \\ []) do
    opens_fn = Keyword.get(opts, :opens_fn, &Obligations.declared_opens/1)
    settles_fn = Keyword.get(opts, :settles_fn, &Obligations.declared_settles/1)

    with %{status: :open, tool: tool} <- entry,
         %{handle: key} <- opens_fn.(tool),
         %{handle: ^key} <- settles_fn.(@opener) do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  @impl Crane.Jobs.AwaitWatcher
  def note_job_awaiting(job_id, payload, handles)
      when is_binary(job_id) and is_map(payload) and is_list(handles) do
    case GenServer.whereis(__MODULE__) do
      nil -> {:error, :watch_down}
      pid -> GenServer.call(pid, {:park, job_id, payload, handles, self()}, 10_000)
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  def note_job_awaiting(_, _, _), do: {:error, :bad_args}

  @impl Crane.Jobs.AwaitWatcher
  def await_ceiling_ms(handles) when is_list(handles) do
    now = DateTime.utc_now()

    handles
    |> Enum.map(&ttl_remaining_ms(&1, now))
    |> Enum.max(fn -> default_ceiling_ms() end)
    |> Kernel.+(@ceiling_margin_ms)
    |> max(@ceiling_margin_ms)
  rescue
    _ -> default_ceiling_ms()
  catch
    :exit, _ -> default_ceiling_ms()
  end

  def default_ceiling_ms,
    do: Application.get_env(:crane, :petition_await_ceiling_ms, @default_ceiling_ms)

  @spec on_pipeline_resolved(Pipeline.t() | term()) :: :ok
  def on_pipeline_resolved(%Pipeline{kind: :mandate, status: status} = p)
      when status in @terminal do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:resolved, p})
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  def on_pipeline_resolved(_), do: :ok

  @spec rescoped(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def rescoped(job_id, by, reason)
      when is_binary(job_id) and is_binary(by) and is_binary(reason) and reason != "" do
    case GenServer.whereis(__MODULE__) do
      nil -> {:error, :watch_down}
      pid -> GenServer.call(pid, {:rescoped, job_id, by, reason}, 15_000)
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  def rescoped(_job_id, _by, _reason), do: {:error, :reason_required}

  @spec status() :: map()
  def status do
    case GenServer.whereis(__MODULE__) do
      nil -> %{running: false, awaiting: []}
      pid -> GenServer.call(pid, :status)
    end
  end

  def reconcile, do: GenServer.call(__MODULE__, :reconcile)

  @spec parked_on?(String.t(), String.t()) :: boolean()
  def parked_on?(job_id, pipeline_id) when is_binary(job_id) and is_binary(pipeline_id) do
    case GenServer.whereis(__MODULE__) do
      nil -> false
      pid -> GenServer.call(pid, {:parked_on?, job_id, pipeline_id}, 5_000)
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @impl GenServer
  def init(opts) do
    {:ok, %{groups: %{}, by_handle: %{}, timer: nil, opts: opts}}
  end

  @impl GenServer
  def handle_call({:park, job_id, payload, handles, worker}, _from, state) do
    {state, watched} = register(state, job_id, payload, handles, worker)
    {:reply, {:ok, self(), watched}, schedule(state)}
  rescue
    e ->
      Crane.FailSoft.record("petition_watch.park", e)
      {:reply, {:error, Exception.message(e)}, state}
  end

  def handle_call(:status, _from, state) do
    awaiting =
      Enum.map(state.groups, fn {job_id, g} ->
        %{
          job_id: job_id,
          actor_id: g.actor_id,
          channel: g.channel,
          pipelines:
            Enum.map(g.handles, fn h ->
              Map.merge(%{pipeline: h}, Map.get(g.petitions, h, %{}))
            end),
          since: g.since,
          ceiling_ms: g.ceiling_ms,
          traces: Map.values(g.traces)
        }
      end)

    {:reply, %{running: true, awaiting: awaiting, count: map_size(state.groups)}, state}
  end

  def handle_call({:parked_on?, job_id, pipeline_id}, _from, state) do
    {:reply, Map.get(state.by_handle, pipeline_id) == job_id, state}
  end

  def handle_call(:reconcile, _from, state), do: {:reply, :ok, reconcile_all(state)}

  def handle_call({:rescoped, job_id, by, reason}, _from, state) do
    case Map.get(state.groups, job_id) do
      nil ->
        {:reply, {:error, :not_awaiting}, state}

      group ->
        {state, info} = release_rescoped(state, job_id, group, by, reason)
        {:reply, {:ok, info}, state}
    end
  rescue
    e ->
      Crane.FailSoft.record("petition_watch.rescoped", e)
      {:reply, {:error, Exception.message(e)}, state}
  end

  @impl GenServer
  def handle_cast({:resolved, %Pipeline{id: id} = p}, state) do
    case Map.get(state.by_handle, id) do
      nil -> {:noreply, state}
      job_id -> {:noreply, resolve_handle(state, job_id, p)}
    end
  rescue
    e ->
      Crane.FailSoft.record("petition_watch.resolved", e)
      {:noreply, state}
  end

  @impl GenServer
  def handle_info(:reconcile, state) do
    {:noreply, state |> Map.put(:timer, nil) |> reconcile_all() |> schedule()}
  rescue
    e ->
      Crane.FailSoft.record("petition_watch.reconcile", e)
      {:noreply, schedule(%{state | timer: nil})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.groups, fn {_job, g} -> g.monitor == ref end) do
      nil -> {:noreply, state}
      {job_id, group} -> {:noreply, drop_group(state, job_id, group, "job_gone")}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp register(state, job_id, payload, handles, worker) do
    root = Obligations.root_for(payload, job_id)
    meta = safe_meta(job_id)
    wanted = MapSet.new(handles)

    entries =
      root
      |> Obligations.open()
      |> Enum.filter(&(watchable?(&1) and MapSet.member?(wanted, &1.handle)))

    pipelines_now = entries |> Enum.map(& &1.handle) |> Enum.uniq()

    if pipelines_now == [] do
      {state, 0}
    else
      actor_id = get(payload, :actor_id) || Map.get(meta, :actor_id)
      channel = get(payload, :channel) || Map.get(meta, :channel)
      conversation_id = get(payload, :conversation_id) || Map.get(meta, :conversation_id)
      now = DateTime.utc_now()
      since = DateTime.to_iso8601(now)

      petitions = Map.new(pipelines_now, &{&1, petition_facts(&1)})

      traces =
        Map.new(pipelines_now, fn h ->
          {h, open_trace(h, job_id, root, conversation_id, actor_id, Map.get(petitions, h, %{}))}
        end)

      group = %{
        handles: pipelines_now,
        worker: worker,
        monitor: if(is_pid(worker), do: Process.monitor(worker)),
        root: root,
        actor_id: actor_id,
        channel: channel,
        conversation_id: conversation_id,
        since: since,
        ceiling_ms: await_ceiling_ms(pipelines_now),
        petitions: petitions,
        traces: traces,
        results: []
      }

      ContextBuffer.merge_job_meta(job_id, %{
        petition_await: %{
          pipelines: pipelines_now,
          since: since,
          actions: Enum.map(pipelines_now, &get_in(petitions, [&1, :action]))
        }
      })

      EventLog.append("job:#{job_id}", "petition_await_started", %{
        pipelines: pipelines_now,
        actions: Enum.map(pipelines_now, &get_in(petitions, [&1, :action])),
        traces: Map.values(traces)
      })

      EventLog.append(@stream, "petition_await_started", %{
        job: job_id,
        holder: actor_id,
        pipelines: pipelines_now,
        channel: channel,
        roster_widened:
          Enum.any?(pipelines_now, &(get_in(petitions, [&1, :roster_widened]) == true))
      })

      Logger.info("[petition-watch] #{job_id} parked on #{Enum.join(pipelines_now, ", ")}")

      by_handle = Enum.reduce(pipelines_now, state.by_handle, &Map.put(&2, &1, job_id))
      state = %{state | groups: Map.put(state.groups, job_id, group), by_handle: by_handle}
      send(self(), :reconcile)
      {state, length(pipelines_now)}
    end
  end

  defp resolve_handle(state, job_id, %Pipeline{id: id} = p) do
    case Map.get(state.groups, job_id) do
      nil ->
        %{state | by_handle: Map.delete(state.by_handle, id)}

      group ->
        result = outcome_of(p, Map.get(group.petitions, id, %{}))
        remaining = List.delete(group.handles, id)

        if result.outcome != "passed" do
          Obligations.observe(
            group.root,
            job_id,
            @opener,
            %{"pipeline" => id},
            %{ok: true, value: %{pipeline: id, petition_state: result.outcome}},
            nil
          )
        end

        release_trace(id, job_id, %{by: "petition_watch", outcome: result.outcome})

        group = %{group | handles: remaining, results: group.results ++ [result]}
        state = %{state | by_handle: Map.delete(state.by_handle, id)}

        if remaining == [] do
          resume(state, job_id, group)
        else
          %{state | groups: Map.put(state.groups, job_id, group)}
        end
    end
  end

  defp resume(state, job_id, group) do
    results = group.results
    outcomes = Enum.map(results, & &1.outcome)
    note = resume_note(results)

    ContextBuffer.push(
      job_id,
      "observation",
      %{ok: true, value: %{awaited: results, note: note}},
      %{step: nil, tool_name: "resume", failure_class: nil, recovered: false}
    )

    ContextBuffer.merge_job_meta(job_id, %{petition_await: nil})
    _ = ContextBuffer.get_job_meta(job_id)

    handles = Enum.map(results, & &1.pipeline)

    case resume_worker(job_id, group.worker, %{
           from: "petition-watch",
           handles: handles,
           outcomes: outcomes
         }) do
      :ok ->
        EventLog.append("job:#{job_id}", "petition_await_resumed", %{
          pipelines: handles,
          outcomes: outcomes
        })

        EventLog.append(@stream, "petition_await_resumed", %{
          job: job_id,
          holder: group.actor_id,
          pipelines: handles,
          outcomes: outcomes
        })

        Logger.info("[petition-watch] #{job_id} resumed: #{Enum.join(outcomes, ", ")}")

      {:error, reason} ->
        EventLog.append("job:#{job_id}", "petition_await_resume_failed", %{
          pipelines: handles,
          outcomes: outcomes,
          reason: inspect(reason)
        })

        EventLog.append(@stream, "petition_await_resume_failed", %{
          job: job_id,
          pipelines: handles,
          reason: inspect(reason)
        })

        Logger.info("[petition-watch] resume of #{job_id}: #{inspect(reason)}")
    end

    if group.monitor, do: Process.demonitor(group.monitor, [:flush])
    %{state | groups: Map.delete(state.groups, job_id)}
  end

  defp release_rescoped(state, job_id, group, by, reason) do
    withdrawn =
      Enum.flat_map(group.handles, fn h ->
        case PipelineServer.withdraw(
               PipelineServer,
               h,
               "system:rescope:" <> by,
               "job rescoped by #{by}: " <> reason
             ) do
          {:ok, _} ->
            [h]

          {:error, why} ->
            Logger.info("[petition-watch] withdraw of #{h} on rescope: #{inspect(why)}")
            []
        end
      end)

    Enum.each(group.handles, fn h ->
      Obligations.observe(
        group.root,
        job_id,
        @opener,
        %{"pipeline" => h},
        %{ok: true, value: %{pipeline: h, petition_state: "withdrawn"}},
        nil
      )

      release_trace(h, job_id, %{by: by, outcome: "rescoped", reason: reason})
    end)

    ContextBuffer.merge_job_meta(job_id, %{petition_await: nil})

    EventLog.append("job:#{job_id}", "petition_await_released", %{
      pipelines: group.handles,
      withdrawn: withdrawn,
      by: by,
      reason: reason,
      outcome: "rescoped"
    })

    EventLog.append(@stream, "petition_await_released", %{
      job: job_id,
      holder: group.actor_id,
      pipelines: group.handles,
      withdrawn: withdrawn,
      by: by,
      reason: reason
    })

    note =
      "This job was parked on mandate petition(s) #{Enum.join(group.handles, ", ")}; #{by} rescoped the job " <>
        "(#{reason}), so the mandate is no longer needed: the petition(s) were withdrawn and the park is released."

    _ =
      case worker_of(job_id, group.worker) do
        nil -> {:error, :worker_missing}
        pid -> safe_release(pid, %{reason: :rescoped, by: by, note: note, handles: group.handles})
      end

    Logger.info("[petition-watch] #{job_id} released by #{by}: #{reason}")

    if group.monitor, do: Process.demonitor(group.monitor, [:flush])
    by_handle = Enum.reduce(group.handles, state.by_handle, &Map.delete(&2, &1))
    state = %{state | groups: Map.delete(state.groups, job_id), by_handle: by_handle}
    {state, %{handles: group.handles, withdrawn: withdrawn}}
  end

  defp safe_release(pid, meta) do
    Crane.JobWorker.rescope_awaiting(pid, meta)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp drop_group(state, job_id, group, why) do
    Enum.each(group.handles, &release_trace(&1, job_id, %{by: "petition_watch", outcome: why}))

    EventLog.append(@stream, "petition_await_dropped", %{
      job: job_id,
      pipelines: group.handles,
      reason: why
    })

    by_handle = Enum.reduce(group.handles, state.by_handle, &Map.delete(&2, &1))
    %{state | groups: Map.delete(state.groups, job_id), by_handle: by_handle}
  end

  defp reconcile_all(state) do
    Enum.reduce(state.groups, state, fn {job_id, group}, acc ->
      case Map.get(acc.groups, job_id) do
        nil ->
          acc

        g ->
          cond do
            not worker_alive?(job_id, g.worker) ->
              drop_group(acc, job_id, g, "job_gone")

            true ->
              Enum.reduce(group.handles, acc, fn h, acc2 ->
                case safe_get(h) do
                  %Pipeline{status: status} = p when status in @terminal ->
                    if Map.get(acc2.by_handle, h) == job_id,
                      do: resolve_handle(acc2, job_id, p),
                      else: acc2

                  _ ->
                    acc2
                end
              end)
          end
      end
    end)
  end

  defp schedule(%{timer: nil, groups: g} = state) when map_size(g) > 0 do
    %{state | timer: Process.send_after(self(), :reconcile, reconcile_ms(state))}
  end

  defp schedule(state), do: state

  defp reconcile_ms(%{opts: opts}),
    do:
      Keyword.get(
        opts,
        :reconcile_ms,
        Application.get_env(:crane, :petition_watch_reconcile_ms, @default_reconcile_ms)
      )

  defp outcome_of(%Pipeline{status: status, subject: subject, positions: positions} = p, facts) do
    subject = subject || %{}

    outcome =
      if status == :passed and not is_nil(p.enacted_at),
        do: "claimed",
        else: Atom.to_string(status)

    %{
      pipeline: p.id,
      outcome: outcome,
      action: subject["action"] || facts[:action],
      holder: subject["holder"],
      resolved_by: p.resolved_by,
      positions:
        (positions || [])
        |> Enum.reverse()
        |> Enum.map(&%{actor: &1.actor, stance: &1.stance, defense: Map.get(&1, :defense)}),
      reason: resolution_reason(p)
    }
  end

  defp resolution_reason(%Pipeline{events: events}) when is_list(events) do
    events
    |> Enum.reverse()
    |> Enum.find_value(fn
      {_type, %{reason: r}} when is_binary(r) -> r
      {_type, %{"reason" => r}} when is_binary(r) -> r
      %{reason: r} when is_binary(r) -> r
      _ -> nil
    end)
  rescue
    _ -> nil
  end

  defp resolution_reason(_), do: nil

  @doc false
  def resume_note(results) when is_list(results) do
    per =
      Enum.map_join(results, " ", fn r ->
        case r.outcome do
          "passed" ->
            "Petition #{r.pipeline} PASSED: nothing has run under it yet — call request_mandate with " <>
              "action='claim' and pipeline '#{r.pipeline}', then retry your original '#{r.action || "petitioned"}' " <>
              "call with the SAME parameters."

          "rejected" ->
            "Petition #{r.pipeline} was REJECTED" <>
              defenses(r) <>
              ". The permission will not come from this petition: do not reopen it unchanged. Continue the task by " <>
              "another route if one exists, or end honestly (status partial or blocked) naming the petition and the reason."

          other ->
            "Petition #{r.pipeline} is #{other}" <>
              if(r.reason, do: " (#{r.reason})", else: "") <>
              ": the permission was not granted. Continue the task without it if you can, or end honestly " <>
              "(status partial or blocked) naming the petition."
        end
      end)

    "The mandate petition(s) this job was waiting on resolved while it was parked. You have been RESUMED in the " <>
      "SAME job with your prior context intact. " <>
      per <>
      " The park is released because the vote resolved: you are not obliged to succeed, only to move the task " <>
      "forward now, and to say what happened when you call done."
  end

  defp defenses(%{positions: positions}) when is_list(positions) and positions != [] do
    " (" <>
      Enum.map_join(positions, " | ", fn p ->
        "#{p.actor} (#{p.stance})" <>
          if(is_binary(p.defense) and p.defense != "", do: ": #{p.defense}", else: "")
      end) <> ")"
  end

  defp defenses(_), do: ""

  defp open_trace(pipeline_id, job_id, root, conversation_id, actor_id, facts) do
    text =
      "#{actor_id || "a job"} is parked on mandate petition #{pipeline_id}: '#{facts[:action] || "an action"}' " <>
        "needs a vote (#{facts[:strength_rule] || "electorate undecided"})" <>
        if(facts[:roster_widened], do: "; roster widened by escalation", else: "")

    case Crane.Trace.open(@trace_kind, %{
           key: trace_key(pipeline_id),
           text: text,
           lineage_root: root,
           conversation_id: conversation_id,
           written_by: actor_id,
           job_id: job_id,
           waiting_on: [job_id],
           source: %{
             stream: @stream,
             type: "petition_await",
             pipeline: pipeline_id,
             action: facts[:action],
             holder: facts[:holder],
             roster_widened: facts[:roster_widened] == true
           }
         }) do
      {:ok, %{id: id}, _} -> id
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp release_trace(pipeline_id, job_id, resolution) do
    Crane.Trace.release(@trace_kind, trace_key(pipeline_id), job_id, resolution)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp petition_facts(pipeline_id) do
    case safe_get(pipeline_id) do
      %Pipeline{subject: subject, scope: scope, proposed_at: at} ->
        subject = subject || %{}
        descriptor = scope_descriptor(scope)

        %{
          action: subject["action"],
          holder: subject["holder"],
          strength_rule: subject["strength_rule"],
          proposed_at: at,
          roster_widened:
            is_map(descriptor["escalation"]) and
              descriptor["escalation"]["status"] not in [nil, "sufficient"]
        }

      _ ->
        %{}
    end
  end

  defp scope_descriptor(%{descriptor: d}) when is_map(d), do: d
  defp scope_descriptor(%{"descriptor" => d}) when is_map(d), do: d
  defp scope_descriptor(_), do: %{}

  defp ttl_remaining_ms(pipeline_id, now) do
    case safe_get(pipeline_id) do
      %Pipeline{proposed_at: raw} = p when not is_nil(raw) ->
        at =
          case raw do
            %DateTime{} = dt ->
              dt

            s when is_binary(s) ->
              with({:ok, dt, _} <- DateTime.from_iso8601(s), do: dt, else: (_ -> now))

            _ ->
              now
          end

        window =
          if Crane.Mandate.OperatorSignoff.operator_seated?(p),
            do: Application.get_env(:crane, :mandate_petition_operator_stale_seconds),
            else: Application.get_env(:crane, :mandate_petition_stale_seconds, 7 * 24 * 3600)

        case window do
          s when is_integer(s) and s > 0 ->
            max(0, s * 1000 - DateTime.diff(now, at, :millisecond))

          _ ->
            default_ceiling_ms()
        end

      _ ->
        default_ceiling_ms()
    end
  rescue
    _ -> default_ceiling_ms()
  catch
    :exit, _ -> default_ceiling_ms()
  end

  defp safe_get(pipeline_id) do
    PipelineServer.get(PipelineServer, pipeline_id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp resume_worker(job_id, worker, meta) do
    case worker_of(job_id, worker) do
      nil -> {:error, :worker_missing}
      pid -> Crane.JobWorker.resume_awaiting(pid, meta)
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp worker_of(job_id, worker) do
    pid =
      case worker do
        pid when is_pid(pid) ->
          pid

        _ ->
          case Registry.lookup(Crane.JobRegistry, job_id) do
            [{pid, _}] -> pid
            _ -> nil
          end
      end

    if is_pid(pid) and Process.alive?(pid), do: pid, else: nil
  end

  defp worker_alive?(job_id, worker), do: worker_of(job_id, worker) != nil

  defp safe_meta(job_id) do
    case ContextBuffer.get_job_meta(job_id) do
      %{} = m -> m
      _ -> %{}
    end
  rescue
    e ->
      Crane.FailSoft.record("petition_watch.safe_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("petition_watch.safe_meta", {:exit, reason})
      %{}
  end

  defp get(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
  defp get(_, _), do: nil
end
