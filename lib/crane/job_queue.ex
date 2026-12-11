# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.JobQueue do
  @moduledoc """
  Supervises job worker processes and serves as the entry point for enqueuing jobs. Enqueue
  assigns each job an id, registers its step budget, and passes it through the admission gate,
  which dispatches the job, holds it, or returns an error. Held dispatches are stored as
  JSON-serializable intents that can later be resolved into a dispatch function, after the
  handler module is checked to be a loaded job handler. Enqueued and dispatched jobs are
  recorded in the event log with causation and correlation identifiers. Each job worker tracks
  parked and awaiting states with timeouts and process monitors.
  - enqueue/3: creates and admits a job, with max_steps, handler, causation_id and
    correlation_id options
  - resolve_held_intent/1: turns a stored held intent back into a dispatch function
  - running/0, active_in_scope/1, kill_job/3: list or stop active jobs
  - resume_parked/2, resume_awaiting/2, rescope_awaiting/2: resume or rescope a parked or
    awaiting worker
  - default_max_steps/0: returns the default step limit
  """

  use DynamicSupervisor
  require Logger

  alias Crane.{StepBudget, EventLog, AddressBoard}

  def start_link(opts \\ []) do
    DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @default_max_steps 60

  @spec default_max_steps() :: pos_integer()
  def default_max_steps, do: @default_max_steps

  def enqueue(type, payload, opts \\ []) do
    suffix = :crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower)
    job_id = "job-#{:erlang.unique_integer([:positive, :monotonic])}-#{suffix}"
    max_steps = Keyword.get(opts, :max_steps, @default_max_steps)
    handler = Keyword.get(opts, :handler, Crane.Jobs.Echo)
    causation_id = Keyword.get(opts, :causation_id)
    correlation_id = Keyword.get(opts, :correlation_id)

    :ok = StepBudget.register(job_id, max_steps)

    spec =
      {Crane.JobWorker,
       %{
         job_id: job_id,
         type: type,
         payload: payload,
         handler: handler,
         max_steps: max_steps,
         correlation_id: correlation_id
       }}

    channel = channel_from_payload(payload)
    freeze_attrs = freeze_attrs(payload, channel, correlation_id)

    real_intent =
      held_intent(job_id, type, payload, handler, max_steps, causation_id, correlation_id)

    dispatch_fun = fn ->
      Crane.Auditor.Freeze.admit_or_dispatch(
        job_id,
        freeze_attrs,
        fn ->
          dispatch(job_id, type, payload, handler, max_steps, spec, causation_id, correlation_id)
        end,
        real_intent
      )
    end

    root = correlation_root_from(payload, correlation_id)
    edge = Crane.Governance.EdgeExemption.descriptor(payload)
    note_cascade_spawn(root, channel, edge)

    outcome =
      case Crane.AuditGate.check_admission(channel, root, edge) do
        :admit ->
          dispatch_fun.()

        :maybe_hold ->
          Crane.AuditGate.admit_or_hold(
            job_id,
            channel,
            root,
            dispatch_fun,
            held_intent(job_id, type, payload, handler, max_steps, causation_id, correlation_id),
            edge
          )
      end

    case outcome do
      :ok ->
        {:ok, job_id}

      :held ->
        EventLog.append(
          "job:#{job_id}",
          "enqueued",
          %{type: type, max_steps: max_steps, held: true},
          causation_id: causation_id,
          correlation_id: correlation_id
        )

        Logger.info(
          "[queue] job #{job_id} held: audit-mode admission gate active (channel=#{inspect(channel)})"
        )

        {:ok, job_id}

      {:error, reason} ->
        StepBudget.done(job_id)
        {:error, reason}
    end
  end

  defp dispatch(job_id, type, payload, handler, max_steps, spec, causation_id, correlation_id) do
    case DynamicSupervisor.start_child(__MODULE__, spec) do
      {:ok, _pid} ->
        EventLog.append("job:#{job_id}", "enqueued", %{type: type, max_steps: max_steps},
          causation_id: causation_id,
          correlation_id: correlation_id
        )

        Crane.ShadowRouter.log_dispatch(job_id, type, payload, handler)
        Logger.info("[queue] job #{job_id} enqueued (type=#{type}, handler=#{handler})")
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp held_intent(job_id, type, payload, handler, max_steps, causation_id, correlation_id) do
    intent = %{
      "kind" => "job_dispatch",
      "job_id" => job_id,
      "type" => type,
      "payload" => payload,
      "handler" => Atom.to_string(handler),
      "max_steps" => max_steps,
      "causation_id" => causation_id,
      "correlation_id" => correlation_id
    }

    if json_round_trips?(intent), do: intent, else: nil
  end

  defp json_round_trips?(term) do
    case Jason.encode(term) do
      {:ok, encoded} -> Jason.decode(encoded) == {:ok, term}
      _ -> false
    end
  end

  @spec resolve_held_intent(map()) :: {:ok, (-> :ok | {:error, term()})} | {:error, term()}
  def resolve_held_intent(%{"kind" => "job_dispatch"} = intent) do
    job_id = Map.get(intent, "job_id")
    type = Map.get(intent, "type")
    payload = Map.get(intent, "payload")
    max_steps = Map.get(intent, "max_steps")

    with true <- is_binary(job_id) and job_id != "",
         true <- is_binary(type),
         true <- is_map(payload),
         true <- is_integer(max_steps) and max_steps > 0,
         {:ok, handler} <- resolve_handler(Map.get(intent, "handler")) do
      causation_id = Map.get(intent, "causation_id")
      correlation_id = Map.get(intent, "correlation_id")

      spec =
        {Crane.JobWorker,
         %{
           job_id: job_id,
           type: type,
           payload: payload,
           handler: handler,
           max_steps: max_steps,
           correlation_id: correlation_id
         }}

      fun = fn ->
        case StepBudget.register(job_id, max_steps) do
          :ok ->
            :ok

          {:error, :already_registered} ->
            :ok

          other ->
            Logger.warning("[queue] recovered job #{job_id} budget register: #{inspect(other)}")
        end

        dispatch(job_id, type, payload, handler, max_steps, spec, causation_id, correlation_id)
      end

      {:ok, fun}
    else
      false -> {:error, :malformed_intent}
      {:error, _} = err -> err
    end
  end

  def resolve_held_intent(_), do: {:error, :unrecognized_intent}

  defp resolve_handler(name) when is_binary(name) do
    mod = String.to_existing_atom(name)

    if Code.ensure_loaded?(mod) and function_exported?(mod, :handle_step, 2) do
      {:ok, mod}
    else
      {:error, {:not_a_job_handler, name}}
    end
  rescue
    ArgumentError -> {:error, {:unknown_handler, name}}
  end

  defp resolve_handler(_), do: {:error, :missing_handler}

  defp channel_from_payload(payload) when is_map(payload) do
    Map.get(payload, "channel") || Map.get(payload, :channel)
  end

  defp channel_from_payload(_), do: nil
  @doc false
  def freeze_attrs(payload, channel, correlation_id) when is_map(payload) do
    %{
      channel: channel,
      actor_id:
        Map.get(payload, "actor_id") || Map.get(payload, :actor_id) ||
          Map.get(payload, "delegate_actor") || Map.get(payload, :delegate_actor),
      plane_id: Map.get(payload, "plane_id") || Map.get(payload, :plane_id),
      correlation_root: correlation_root_from(payload, correlation_id),
      initiative:
        Map.get(payload, "orchestrator_initiative") || Map.get(payload, :orchestrator_initiative),
      job_id: nil,
      delegation_depth:
        Map.get(payload, "delegation_depth") || Map.get(payload, :delegation_depth),
      parent_job: Map.get(payload, "parent_job") || Map.get(payload, :parent_job)
    }
  end

  def freeze_attrs(_payload, channel, correlation_id),
    do: %{
      channel: channel,
      actor_id: nil,
      plane_id: nil,
      correlation_root: correlation_id,
      initiative: nil,
      job_id: nil,
      delegation_depth: nil,
      parent_job: nil
    }

  defp correlation_root_from(payload, correlation_id) when is_map(payload) do
    Map.get(payload, "correlation_root") || Map.get(payload, :correlation_root) || correlation_id
  end

  defp correlation_root_from(_, correlation_id), do: correlation_id

  defp note_cascade_spawn(root, channel, edge) do
    if is_binary(root), do: Crane.CascadeLedger.note_descendant(root)
    Crane.Governance.CascadeGuard.note_enqueue(Crane.Governance.CascadeGuard, root, channel, edge)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec kill_job(String.t(), atom(), String.t()) :: :ok | {:error, :not_found}
  def kill_job(job_id, killer_role, reason) do
    case Registry.lookup(Crane.JobRegistry, job_id) do
      [{pid, _}] ->
        case DynamicSupervisor.terminate_child(__MODULE__, pid) do
          :ok ->
            EventLog.append("job:#{job_id}", "killed", %{killer_role: killer_role, reason: reason})

            StepBudget.done(job_id)
            Crane.KillGuard.note_kill(killer_role, job_id, reason)
            Crane.Orchestrator.Engine.note_job_killed(job_id, reason)
            :ok

          {:error, :not_found} ->
            {:error, :not_found}
        end

      [] ->
        {:error, :not_found}
    end
  end

  def running do
    DynamicSupervisor.which_children(__MODULE__)
    |> Enum.map(fn {_, pid, _, _} -> pid end)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn pid ->
      name =
        case Process.info(pid, :registered_name) do
          {:registered_name, []} -> nil
          {:registered_name, n} -> to_string(n)
          _ -> nil
        end

      %{pid: inspect(pid), name: name}
    end)
  end

  @spec active_in_scope(term()) :: [String.t()]
  def active_in_scope(scope) do
    Registry.select(Crane.JobRegistry, [
      {{:"$1", :_, :"$2"}, [{:==, :"$2", scope}], [:"$1"]}
    ])
  end

  @spec active_in_scope?(term()) :: boolean()
  def active_in_scope?(scope), do: active_in_scope(scope) != []

  @spec scope_of_job(String.t()) :: term()
  def scope_of_job(job_id) do
    case Registry.lookup(Crane.JobRegistry, job_id) do
      [{_pid, scope}] when not is_nil(scope) -> scope
      _ -> job_id
    end
  end

  @impl true
  def init(_opts) do
    DynamicSupervisor.init(strategy: :one_for_one, max_restarts: 3, max_seconds: 60)
  end
end

defmodule Crane.JobWorker do
  @moduledoc false

  use GenServer, restart: :transient
  require Logger

  alias Crane.{StepBudget, EventLog}

  def start_link(%{job_id: job_id} = state) do
    scope = Map.get(state, :correlation_id) || job_id
    GenServer.start_link(__MODULE__, state, name: via(job_id, scope))
  end

  defp via(job_id, scope), do: {:via, Registry, {Crane.JobRegistry, job_id, scope}}

  @impl true
  def init(%{job_id: job_id, type: type, payload: payload, handler: handler} = state) do
    Logger.info("[worker] #{job_id} starting (#{type})")

    EventLog.append("job:#{job_id}", "started", %{type: type},
      correlation_id: Map.get(state, :correlation_id)
    )

    Crane.WorkRegistry.register(job_id, payload)
    send(self(), :step)
    {:ok, Map.put(state, :step_count, 0)}
  end

  @freeze_poll_ms 1_000

  @impl true
  def handle_info(:step, %{job_id: job_id, payload: payload} = state) do
    if frozen?(job_id, payload, state) do
      state =
        if Map.get(state, :frozen_since) do
          state
        else
          EventLog.append("job:#{job_id}", "paused_by_freeze", %{
            step: Map.get(state, :step_count, 0)
          })

          Logger.info("[worker] #{job_id} paused at its step boundary by the auditor freeze")
          Map.put(state, :frozen_since, System.monotonic_time(:millisecond))
        end

      Process.send_after(self(), :step, @freeze_poll_ms)
      {:noreply, state}
    else
      state =
        case Map.pop(state, :frozen_since) do
          {nil, s} ->
            s

          {since, s} ->
            EventLog.append("job:#{job_id}", "resumed_after_freeze", %{
              paused_ms: System.monotonic_time(:millisecond) - since
            })

            s
        end

      run_step(state)
    end
  end

  def handle_info(:park_timeout, %{parked: %{}} = state), do: expire_park(state, :timeout)
  def handle_info(:park_timeout, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{parked: %{monitor: ref}} = state),
    do: expire_park(state, :requester_gone)

  def handle_info(:await_timeout, %{awaiting: %{}} = state), do: expire_await(state, :timeout)
  def handle_info(:await_timeout, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{awaiting: %{monitor: ref}} = state),
    do: expire_await(state, :watcher_gone)

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{awaiting: %{monitors: refs}} = state)
      when is_list(refs) do
    if ref in refs, do: expire_await(state, :watcher_gone), else: {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  defp frozen?(job_id, payload, state) do
    Crane.Auditor.Freeze.active?() and frozen_attrs?(job_id, payload, state)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp frozen_attrs?(job_id, payload, state) do
    meta =
      try do
        Crane.ContextBuffer.get_job_meta(job_id) || %{}
      rescue
        e ->
          Crane.FailSoft.record("job_worker.frozen_attrs?", e)
          %{}
      catch
        :exit, reason ->
          Crane.FailSoft.record("job_worker.frozen_attrs?", {:exit, reason})
          %{}
      end

    attrs = %{
      channel: meta[:channel] || Map.get(payload, "channel") || Map.get(payload, :channel),
      actor_id:
        meta[:actor_id] || Map.get(payload, "actor_id") || Map.get(payload, :actor_id) ||
          Map.get(payload, "delegate_actor"),
      plane_id: meta[:plane_id] || Map.get(payload, "plane_id") || Map.get(payload, :plane_id),
      correlation_root:
        meta[:correlation_root] || Map.get(payload, "correlation_root") ||
          Map.get(state, :correlation_id),
      initiative: meta[:orchestrator_initiative] || Map.get(payload, "orchestrator_initiative"),
      job_id: job_id
    }

    Crane.Auditor.Freeze.frozen_for?(attrs)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp run_step(%{job_id: job_id, handler: handler, payload: payload} = state) do
    retry? = Map.get(state, :retry_pending, false)

    case if retry?, do: :ok, else: StepBudget.increment(job_id) do
      {:halt, :budget_exceeded} ->
        Logger.warning("[worker] #{job_id} halted by budget")
        halted = {:error, :budget_exceeded}
        Crane.Channels.ConversationHistory.note_continuation(job_id, payload, halted)
        Crane.Orchestrator.Engine.note_job_finished(job_id, payload, halted)
        Crane.Improvement.CuriosityLoop.note_completion(job_id, payload, halted)
        Crane.Channels.Investigation.note_completion(job_id, payload, halted)
        Crane.Channels.ConversationLedger.Stale.note_completion(job_id, payload, halted)
        complete_mandate_cycle(job_id)
        {:stop, :normal, Map.put(state, :halted_by_budget, true)}

      {:error, :not_registered} ->
        {:stop, :normal, state}

      :ok ->
        step_count = if retry?, do: state.step_count, else: state.step_count + 1
        state = Map.put(state, :retry_pending, false)

        case handler.handle_step(job_id, Map.put(payload, :step, step_count)) do
          {:continue, new_payload} ->
            send(self(), :step)
            {:noreply, %{state | payload: new_payload, step_count: step_count}}

          {:retry, new_payload} ->
            send(self(), :step)

            {:noreply,
             %{state | payload: new_payload, step_count: step_count, retry_pending: true}}

          {:park, park_info, new_payload} ->
            enter_park(job_id, park_info, new_payload, %{state | step_count: step_count})

          {:await, await_info, new_payload} ->
            enter_await(job_id, await_info, new_payload, %{state | step_count: step_count})

          {:done, result} ->
            Logger.info("[worker] #{job_id} done after #{step_count} steps")

            EventLog.append(
              "job:#{job_id}",
              "done",
              Map.merge(
                %{
                  steps: step_count,
                  result:
                    Crane.ToolRunner.stored_value(result,
                      by: "Crane.JobQueue",
                      whole_to: "the job's caller"
                    )
                },
                Map.merge(verification_fields(result), answer_fields(result))
              )
            )

            StepBudget.done(job_id)
            Crane.ContextWorker.promote(job_id)
            Crane.PhaseRejoin.note_completion(job_id, payload, result)
            Crane.Channels.ConversationHistory.note_continuation(job_id, payload, {:done, result})
            Crane.Improvement.CuriosityLoop.note_completion(job_id, payload, result)
            Crane.Channels.Investigation.note_completion(job_id, payload, {:done, result})
            Crane.Channels.ConversationLedger.note_outcome(job_id, payload, {:done, result})

            Crane.Channels.ConversationLedger.Stale.note_completion(
              job_id,
              payload,
              {:done, result}
            )

            complete_mandate_cycle(job_id)
            Crane.Orchestrator.Engine.note_job_finished(job_id, payload, {:done, result})
            {:stop, :normal, state}

          {:error, reason} ->
            Logger.error("[worker] #{job_id} error: #{inspect(reason)}")

            EventLog.append("job:#{job_id}", "error", %{reason: inspect(reason), step: step_count})

            StepBudget.done(job_id)

            Crane.Channels.ConversationHistory.note_continuation(
              job_id,
              payload,
              {:error, reason}
            )

            Crane.Orchestrator.Engine.note_job_finished(job_id, payload, {:error, reason})
            Crane.Improvement.CuriosityLoop.note_completion(job_id, payload, {:error, reason})
            Crane.Channels.Investigation.note_completion(job_id, payload, {:error, reason})

            Crane.Channels.ConversationLedger.Stale.note_completion(
              job_id,
              payload,
              {:error, reason}
            )

            complete_mandate_cycle(job_id)
            {:stop, {:error, reason}, state}
        end
    end
  end

  @park_default_timeout_ms 600_000
  @park_resume_min_steps 3

  @spec resume_parked(pid(), map()) :: :ok | {:error, :not_parked}
  def resume_parked(pid, answer_meta) when is_pid(pid) and is_map(answer_meta) do
    GenServer.call(pid, {:resume_parked, answer_meta}, 10_000)
  end

  defp enter_park(job_id, park_info, new_payload, state) do
    parent = Map.get(park_info, :parent_job)
    question = Map.get(park_info, :question)

    case parent && Registry.lookup(Crane.JobRegistry, parent) do
      [{parent_pid, _}] ->
        timeout_ms = Application.get_env(:crane, :park_timeout_ms, @park_default_timeout_ms)
        monitor = Process.monitor(parent_pid)
        timer = Process.send_after(self(), :park_timeout, timeout_ms)

        Crane.ContextBuffer.merge_job_meta(job_id, %{
          parked: %{
            question: question,
            parent: parent,
            since: DateTime.to_iso8601(DateTime.utc_now()),
            timeout_ms: timeout_ms
          }
        })

        EventLog.append("job:#{job_id}", "parked", %{
          step: state.step_count,
          question: question,
          parent: parent,
          timeout_ms: timeout_ms
        })

        Logger.info(
          "[worker] #{job_id} parked at step #{state.step_count} awaiting #{parent}'s answer"
        )

        {:noreply,
         state
         |> Map.put(:payload, new_payload)
         |> Map.put(:parked, %{timer: timer, monitor: monitor, question: question, parent: parent})}

      _ ->
        Logger.info(
          "[worker] #{job_id} park skipped: requester #{inspect(parent)} is not running"
        )

        send(self(), :step)

        {:noreply,
         state
         |> Map.put(:payload, Map.put(new_payload, :park_expired, true))
         |> Map.put(:retry_pending, true)}
    end
  end

  @impl true
  def handle_call(
        {:resume_parked, answer_meta},
        _from,
        %{parked: %{} = parked, job_id: job_id} = state
      ) do
    if parked[:timer], do: Process.cancel_timer(parked.timer)
    if parked[:monitor], do: Process.demonitor(parked.monitor, [:flush])

    Crane.ContextBuffer.merge_job_meta(job_id, %{parked: nil})
    extra = park_budget_extension(job_id)
    if extra > 0, do: StepBudget.extend(job_id, extra)

    payload =
      state.payload
      |> Map.put(:park_state, nil)
      |> park_bump_max_steps(extra)

    EventLog.append("job:#{job_id}", "resumed", %{
      from: Map.get(answer_meta, :from),
      answer_chars: Map.get(answer_meta, :answer_chars)
    })

    Logger.info("[worker] #{job_id} resumed with its requester's answer")
    send(self(), :step)
    {:reply, :ok, state |> Map.delete(:parked) |> Map.put(:payload, payload)}
  end

  def handle_call({:resume_parked, _}, _from, state), do: {:reply, {:error, :not_parked}, state}

  def handle_call(
        {:resume_awaiting, meta},
        _from,
        %{awaiting: %{} = awaiting, job_id: job_id} = state
      ) do
    if awaiting[:timer], do: Process.cancel_timer(awaiting.timer)
    demonitor_await(awaiting)

    Crane.ContextBuffer.merge_job_meta(job_id, %{awaiting: nil})
    extra = await_budget_extension(job_id)
    if extra > 0, do: StepBudget.extend(job_id, extra)

    payload =
      state.payload
      |> Map.put(:park_state, nil)
      |> park_bump_max_steps(extra)

    EventLog.append("job:#{job_id}", "resumed", %{
      from: Map.get(meta, :from, "completion-watch"),
      kind: "await",
      handles: Map.get(meta, :handles, awaiting.handles),
      outcomes: Map.get(meta, :outcomes),
      budget_extended_by: extra
    })

    Logger.info("[worker] #{job_id} resumed: awaited operation(s) finished (budget +#{extra})")
    send(self(), :step)
    {:reply, :ok, state |> Map.delete(:awaiting) |> Map.put(:payload, payload)}
  end

  def handle_call({:resume_awaiting, _}, _from, state),
    do: {:reply, {:error, :not_awaiting}, state}

  def handle_call(
        {:rescope_awaiting, meta},
        _from,
        %{awaiting: %{} = awaiting, job_id: job_id} = state
      ) do
    if awaiting[:timer], do: Process.cancel_timer(awaiting.timer)
    demonitor_await(awaiting)

    Crane.ContextBuffer.merge_job_meta(job_id, %{awaiting: nil})

    note = Map.get(meta, :note)

    if is_binary(note) do
      Crane.ContextBuffer.push(
        job_id,
        "observation",
        %{
          ok: true,
          value: %{
            released: true,
            reason: to_string(Map.get(meta, :reason, :rescoped)),
            note: note
          }
        },
        %{step: nil, tool_name: "await_released", failure_class: nil, recovered: false}
      )
    end

    EventLog.append("job:#{job_id}", "await_released", %{
      reason: to_string(Map.get(meta, :reason, :rescoped)),
      by: Map.get(meta, :by),
      handles: Map.get(meta, :handles, awaiting[:handles])
    })

    Logger.info(
      "[worker] #{job_id} await released (#{Map.get(meta, :reason, :rescoped)} by #{Map.get(meta, :by)}) — finishing with the held ending"
    )

    send(self(), :step)

    {:reply, :ok,
     state
     |> Map.delete(:awaiting)
     |> Map.put(:payload, Map.put(state.payload, :park_expired, true))
     |> Map.put(:retry_pending, true)}
  end

  def handle_call({:rescope_awaiting, _}, _from, state),
    do: {:reply, {:error, :not_awaiting}, state}

  defp expire_park(%{parked: parked, job_id: job_id} = state, reason) do
    if parked[:timer], do: Process.cancel_timer(parked.timer)
    if parked[:monitor], do: Process.demonitor(parked.monitor, [:flush])

    Crane.ContextBuffer.merge_job_meta(job_id, %{parked: nil})

    EventLog.append("job:#{job_id}", "park_expired", %{
      reason: reason,
      question: parked[:question]
    })

    Logger.info("[worker] #{job_id} park expired (#{reason}) — finishing with the held ending")
    send(self(), :step)

    {:noreply,
     state
     |> Map.delete(:parked)
     |> Map.put(:payload, Map.put(state.payload, :park_expired, true))
     |> Map.put(:retry_pending, true)}
  end

  defp park_budget_extension(job_id) do
    case StepBudget.status(job_id) do
      %{used: used, max: max} -> max(0, @park_resume_min_steps - (max - used))
      _ -> 0
    end
  rescue
    e ->
      Crane.FailSoft.record("job_worker.park_budget_extension", e)
      0
  catch
    :exit, reason ->
      Crane.FailSoft.record("job_worker.park_budget_extension", {:exit, reason})
      0
  end

  defp park_bump_max_steps(payload, extra) when extra > 0 do
    case payload do
      %{max_steps: m} when is_integer(m) -> %{payload | max_steps: m + extra}
      _ -> payload
    end
  end

  defp park_bump_max_steps(payload, _), do: payload
  @await_resume_min_steps 12

  @spec resume_awaiting(pid(), map()) :: :ok | {:error, :not_awaiting}
  def resume_awaiting(pid, meta) when is_pid(pid) and is_map(meta) do
    GenServer.call(pid, {:resume_awaiting, meta}, 10_000)
  end

  @spec rescope_awaiting(pid(), map()) :: :ok | {:error, :not_awaiting}
  def rescope_awaiting(pid, meta) when is_pid(pid) and is_map(meta) do
    GenServer.call(pid, {:rescope_awaiting, meta}, 10_000)
  end

  defp enter_await(job_id, await_info, new_payload, state) do
    handles = Map.get(await_info, :handles, [])

    groups =
      case Map.get(await_info, :watchers) do
        %{} = g when map_size(g) > 0 -> g
        _ -> Crane.Jobs.AwaitWatchers.awaitable(job_id, new_payload)
      end

    registered =
      Enum.flat_map(groups, fn {mod, hs} ->
        hs = Enum.filter(hs, &(&1 in handles))

        case hs != [] and safe_note_awaiting(mod, job_id, new_payload, hs) do
          {:ok, pid, watched} when is_pid(pid) and watched > 0 -> [{mod, pid, watched, hs}]
          _ -> []
        end
      end)

    case registered do
      [_ | _] ->
        timeout_ms =
          registered
          |> Enum.map(fn {mod, _pid, _n, hs} -> Crane.Jobs.AwaitWatchers.ceiling_ms(mod, hs) end)
          |> Enum.max()

        monitors = Enum.map(registered, fn {_mod, pid, _n, _hs} -> Process.monitor(pid) end)
        timer = Process.send_after(self(), :await_timeout, timeout_ms)
        watched = Enum.reduce(registered, 0, fn {_m, _p, n, _h}, acc -> acc + n end)
        watcher_names = Enum.map(registered, fn {mod, _p, _n, _h} -> inspect(mod) end)

        Crane.ContextBuffer.merge_job_meta(job_id, %{
          awaiting: %{
            handles: handles,
            watchers: watcher_names,
            since: DateTime.to_iso8601(DateTime.utc_now()),
            timeout_ms: timeout_ms
          }
        })

        EventLog.append("job:#{job_id}", "awaiting", %{
          step: state.step_count,
          handles: handles,
          watched: watched,
          watchers: watcher_names,
          status: Map.get(await_info, :status),
          timeout_ms: timeout_ms
        })

        Logger.info(
          "[worker] #{job_id} awaiting #{watched} operation(s) at step #{state.step_count} (#{Enum.join(watcher_names, ", ")})"
        )

        {:noreply,
         state
         |> Map.put(:payload, new_payload)
         |> Map.put(:awaiting, %{
           timer: timer,
           monitors: monitors,
           handles: handles,
           watchers: watcher_names
         })}

      [] ->
        other =
          if groups == %{},
            do: {:error, :nothing_watchable},
            else: {:error, :no_watcher_confirmed}

        Logger.info(
          "[worker] #{job_id} await skipped (#{inspect(other)}) — finishing with the held ending"
        )

        EventLog.append("job:#{job_id}", "await_skipped", %{
          handles: handles,
          reason: inspect(other)
        })

        send(self(), :step)

        {:noreply,
         state
         |> Map.put(:payload, Map.put(new_payload, :park_expired, true))
         |> Map.put(:retry_pending, true)}
    end
  end

  defp safe_note_awaiting(mod, job_id, payload, handles) do
    mod.note_job_awaiting(job_id, payload, handles)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp demonitor_await(awaiting) do
    if awaiting[:monitor], do: Process.demonitor(awaiting.monitor, [:flush])
    for ref <- List.wrap(awaiting[:monitors]), do: Process.demonitor(ref, [:flush])
    :ok
  end

  defp expire_await(%{awaiting: awaiting, job_id: job_id} = state, reason) do
    if awaiting[:timer], do: Process.cancel_timer(awaiting.timer)
    demonitor_await(awaiting)

    Crane.ContextBuffer.merge_job_meta(job_id, %{awaiting: nil})

    EventLog.append("job:#{job_id}", "await_expired", %{
      reason: reason,
      handles: awaiting[:handles]
    })

    Logger.info("[worker] #{job_id} await expired (#{reason}) — finishing with the held ending")

    send(self(), :step)

    {:noreply,
     state
     |> Map.delete(:awaiting)
     |> Map.put(:payload, Map.put(state.payload, :park_expired, true))
     |> Map.put(:retry_pending, true)}
  end

  defp await_budget_extension(job_id) do
    min_steps = Application.get_env(:crane, :await_resume_min_steps, @await_resume_min_steps)

    case StepBudget.status(job_id) do
      %{used: used, max: max} -> max(0, min_steps - (max - used))
      _ -> 0
    end
  rescue
    e ->
      Crane.FailSoft.record("job_worker.await_budget_extension", e)
      0
  catch
    :exit, reason ->
      Crane.FailSoft.record("job_worker.await_budget_extension", {:exit, reason})
      0
  end

  defp complete_mandate_cycle(job_id) do
    Crane.Mandate.Registry.complete_cycle(%{type: :job, ref: job_id})
  rescue
    e ->
      Crane.FailSoft.record("job_worker.complete_mandate_cycle", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("job_worker.complete_mandate_cycle", {:exit, reason})
      []
  end

  @doc false
  @answer_max_chars 60_000

  defp answer_fields(%{} = result) do
    case Map.get(result, :result) || Map.get(result, "result") do
      text when is_binary(text) ->
        if String.length(text) > @answer_max_chars do
          %{answer: String.slice(text, 0, @answer_max_chars), answer_truncated: true}
        else
          %{answer: text, answer_truncated: false}
        end

      _ ->
        %{}
    end
  end

  defp answer_fields(_), do: %{}

  def verification_fields(%{verified: %{} = verified}) do
    %{
      evidence: Map.get(verified, :evidence),
      evidence_cause: Map.get(verified, :evidence_cause),
      done_status: Map.get(verified, :done_status),
      claimed: Map.get(verified, :claimed),
      halted: Map.get(verified, :halted),
      report_verdict: Map.get(verified, :report_verdict),
      report_evidence: Map.get(verified, :report_evidence),
      report_support: Map.get(verified, :report_support),
      steps_run: Map.get(verified, :steps_run),
      observations: Map.get(verified, :observations),
      failures_observed: Map.get(verified, :failures_observed)
    }
  end

  def verification_fields(%{halted: true} = result) do
    %{
      halted: true,
      halt_reason: halt_reason(Map.get(result, :reason)),
      halt_step: Map.get(result, :steps)
    }
  end

  def verification_fields(_), do: %{}

  defp halt_reason(reason) when is_atom(reason) and not is_nil(reason), do: Atom.to_string(reason)
  defp halt_reason(reason), do: inspect(reason) |> String.slice(0, 120)

  @impl true
  def terminate(reason, %{job_id: job_id} = state) do
    step_count = Map.get(state, :step_count, 0)

    case reason do
      :normal ->
        if Map.get(state, :halted_by_budget, false), do: StepBudget.done(job_id)

      r when r in [:shutdown, {:shutdown, :normal}] ->
        StepBudget.done(job_id)

      _ ->
        EventLog.append("job:#{job_id}", "error", %{reason: inspect(reason), step: step_count})
    end
  end
end

defmodule Crane.Jobs.Echo do
  @moduledoc false

  def handle_step(job_id, %{step: step} = payload) do
    finish_at = Map.get(payload, :finish_at, 3)
    delay_ms = Map.get(payload, :delay_ms, 100)

    :timer.sleep(delay_ms)

    if step >= finish_at do
      {:done, %{job_id: job_id, completed_steps: step}}
    else
      {:continue, payload}
    end
  end
end

defmodule Crane.Jobs.Crasher do
  @moduledoc false

  def handle_step(job_id, %{step: step} = payload) do
    crash_at = Map.get(payload, :crash_at, 2)
    finish_at = Map.get(payload, :finish_at, 5)

    :timer.sleep(50)

    is_restart =
      case Crane.StepBudget.status(job_id) do
        %{used: used} when used > step -> true
        _ -> false
      end

    cond do
      step == crash_at and not is_restart ->
        raise "intentional crash at step #{step} (job #{job_id})"

      step >= finish_at ->
        {:done, %{job_id: job_id, survived_crash: true, restarted: is_restart}}

      true ->
        {:continue, payload}
    end
  end
end
