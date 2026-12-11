# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PhaseRejoin do
  @moduledoc """
  Tracks forked phase jobs and the offers that follow when a fork finishes. It records each
  fork and whether it completed, halted, or never ran, turns completed forks into rejoin or
  merge offers appended to the phase event log, and decays offers as the phase epoch advances
  or rolls over. Dissent-refusal and merge-window-missed offers are handled differently
  throughout.
  - list_offers returns the offers for a scope, filtered by status.
  - accept_offer applies a rejoin or merge acceptance, and may version a skill through a forge
    function.
  - decline_offer records a refusal or decline in the phase log.
  - handoff re-enqueues a fork's payload that has not completed and records the new job id.
  """

  use GenServer
  require Logger

  alias Crane.{EventLog, PhaseState}

  @decay_epochs 2
  @max_result_ref_chars 2_000

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def note_fork(server \\ __MODULE__, meta) when is_map(meta) do
    GenServer.cast(server, {:note_fork, meta})
    :ok
  end

  def note_completion(server \\ __MODULE__, job_id, payload, result) do
    meta = fork_meta_of(payload)

    if is_map(meta) do
      case Crane.Jobs.Ending.halt(result) do
        %{} = halt -> GenServer.cast(server, {:note_not_completed, job_id, meta, halt})
        nil -> GenServer.cast(server, {:note_completion, job_id, meta, summarize(result)})
      end
    end

    :ok
  end

  def note_advance(server \\ __MODULE__, scope, new_epoch) do
    GenServer.cast(server, {:note_advance, scope, new_epoch})
    :ok
  end

  def note_rollover(server \\ __MODULE__, scope, rolled_epoch) do
    GenServer.cast(server, {:note_rollover, scope, rolled_epoch})
    :ok
  end

  def list_offers(server \\ __MODULE__, scope, status) do
    GenServer.call(server, {:list_offers, scope, status})
  end

  def accept_offer(server \\ __MODULE__, scope, record_id, accepted_by, opts) do
    GenServer.call(server, {:accept_offer, scope, record_id, accepted_by, opts})
  end

  def decline_offer(server \\ __MODULE__, scope, record_id, declined_by) do
    GenServer.call(server, {:decline_offer, scope, record_id, declined_by})
  end

  def handoff(server \\ __MODULE__, record_id, opts) do
    GenServer.call(server, {:handoff, record_id, opts})
  end

  @impl true
  def init(opts) do
    {:ok,
     %{forks: %{}, offers: %{}, phase_state: Keyword.get(opts, :phase_state, Crane.PhaseState)}}
  end

  @impl true
  def handle_cast({:note_fork, meta}, state) do
    fork = Map.merge(meta, %{status: :running, handed_off: false})
    {:noreply, put_in(state.forks[meta.record_id], fork)}
  end

  def handle_cast({:note_completion, job_id, meta, result_ref}, state) do
    record_id = meta[:record_id] || meta["record_id"]
    scope = meta[:scope] || meta["scope"]
    reason = normalize_reason(meta[:reason] || meta["reason"])

    if record_id && scope && reason && not Map.has_key?(state.offers, record_id) do
      origin_epoch = current_epoch(state.phase_state, scope, meta)

      offer = %{
        record_id: record_id,
        scope: scope,
        reason: reason,
        fork_job_id: job_id,
        actor: meta[:actor] || meta["actor"],
        dissent_id: meta[:dissent_id] || meta["dissent_id"],
        result_ref: result_ref,
        origin_epoch: origin_epoch,
        rollover_epoch: get_in(state.forks, [record_id, :rollover_epoch]),
        status: :active
      }

      {event, payload} = offer_event(offer)
      EventLog.append("phase:#{scope}", event, payload)

      Logger.info(
        "[phase_rejoin] #{event} for #{record_id} (scope #{scope}, epoch #{origin_epoch})"
      )

      state = mark_fork(state, record_id, :completed)
      {:noreply, put_in(state.offers[record_id], offer)}
    else
      {:noreply, mark_fork(state, record_id, :completed)}
    end
  end

  def handle_cast({:note_not_completed, job_id, meta, halt}, state) do
    record_id = meta[:record_id] || meta["record_id"]
    scope = meta[:scope] || meta["scope"]
    fork = record_id && Map.get(state.forks, record_id)

    if scope && record_id do
      EventLog.append("phase:#{scope}", "fork_not_completed", %{
        record_id: record_id,
        actor: meta[:actor] || meta["actor"],
        dissent_id: meta[:dissent_id] || meta["dissent_id"],
        fork_job_id: job_id,
        halt: halt.halt,
        step: halt.step,
        ran: halt.ran,
        note: Crane.Jobs.Ending.describe(halt),
        handoff_available: fork != nil,
        offered: false
      })

      Logger.info(
        "[phase_rejoin] fork #{record_id} (job #{job_id}) ended on #{Crane.Jobs.Ending.describe(halt)}; no offer, not completed"
      )
    end

    forks =
      case fork do
        %{job_id: ^job_id} when halt.ran == false ->
          Map.put(state.forks, record_id, %{fork | status: :never_ran, handed_off: false})

        %{job_id: ^job_id} ->
          Map.put(state.forks, record_id, %{fork | status: :interrupted})

        _ ->
          state.forks
      end

    {:noreply, %{state | forks: forks}}
  end

  def handle_cast({:note_advance, scope, new_epoch}, state) do
    offers =
      Map.new(state.offers, fn
        {id, %{scope: ^scope, status: :active, origin_epoch: origin} = offer}
        when new_epoch - origin >= @decay_epochs ->
          if offer.reason == :merge_window_missed and offer[:rollover_epoch] != nil do
            {id, offer}
          else
            EventLog.append("phase:#{scope}", "offer_decayed", %{
              record_id: id,
              reason: offer.reason,
              origin_epoch: origin,
              decayed_at_epoch: new_epoch
            })

            {id, %{offer | status: :decayed}}
          end

        pair ->
          pair
      end)

    {:noreply, %{state | offers: offers}}
  end

  def handle_cast({:note_rollover, scope, rolled_epoch}, state) do
    forks =
      Map.new(state.forks, fn
        {id, %{scope: ^scope, reason: :merge_window_missed} = fork} ->
          if fork_epoch(fork) >= rolled_epoch - 2 and fork[:rollover_epoch] == nil do
            {id, Map.put(fork, :rollover_epoch, rolled_epoch)}
          else
            {id, fork}
          end

        pair ->
          pair
      end)

    offers =
      Map.new(state.offers, fn
        {id,
         %{scope: ^scope, status: :active, reason: :merge_window_missed, rollover_epoch: born} =
             offer}
        when is_integer(born) and born < rolled_epoch ->
          EventLog.append("phase:#{scope}", "offer_decayed", %{
            record_id: id,
            reason: offer.reason,
            origin_epoch: offer.origin_epoch,
            decayed_at_epoch: rolled_epoch,
            decay_horizon: "next_rollover"
          })

          {id, %{offer | status: :decayed}}

        pair ->
          pair
      end)

    {:noreply, %{state | forks: forks, offers: offers}}
  end

  @impl true
  def handle_call({:list_offers, scope, status}, _from, state) do
    offers =
      state.offers
      |> Map.values()
      |> Enum.filter(&(&1.scope == scope and (status == :all or &1.status == status)))

    {:reply, offers, state}
  end

  def handle_call({:accept_offer, scope, record_id, accepted_by, opts}, _from, state) do
    case active_offer(state, scope, record_id) do
      {:ok, offer} ->
        phase_state = Keyword.get(opts, :phase_state, state.phase_state)

        outcome =
          case offer.reason do
            :dissent_refused -> accept_a_offer(phase_state, offer, accepted_by)
            :merge_window_missed -> accept_b_offer(offer, accepted_by, opts)
          end

        case outcome do
          :ok ->
            note_merge_accepted(record_id)

            if offer.reason == :merge_window_missed and is_binary(offer.actor),
              do: note_merge_accepted(Crane.CascadeLedger.wip_lineage_key(scope, offer.actor))

            {:reply, {:ok, :accepted}, put_in(state.offers[record_id].status, :accepted)}

          {:error, _} = err ->
            {:reply, err, state}
        end

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:decline_offer, scope, record_id, declined_by}, _from, state) do
    case active_offer(state, scope, record_id) do
      {:ok, offer} ->
        event = if offer.reason == :dissent_refused, do: "rejoin_refused", else: "merge_declined"

        EventLog.append("phase:#{scope}", event, %{
          record_id: record_id,
          dissent_id: offer.dissent_id,
          declined_by: declined_by,
          final: offer.reason == :dissent_refused
        })

        {:reply, {:ok, :declined}, put_in(state.offers[record_id].status, :declined)}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:handoff, record_id, opts}, _from, state) do
    case Map.get(state.forks, record_id) do
      nil ->
        {:reply, {:error, :unknown_fork}, state}

      %{status: :completed} ->
        {:reply, {:error, :already_completed}, state}

      %{handed_off: true} ->
        {:reply, {:error, :already_handed_off}, state}

      fork ->
        enqueue = Keyword.get(opts, :enqueue_fn, &default_enqueue/1)

        case enqueue.(fork.payload) do
          {:ok, new_job_id} ->
            scope = fork.scope

            EventLog.append("phase:#{scope}", "fork_handoff", %{
              record_id: record_id,
              old_job_id: fork.job_id,
              new_job_id: new_job_id,
              reason: fork.reason
            })

            if fork.reason == :dissent_refused and fork[:dissent_id] do
              phase_state = Keyword.get(opts, :phase_state, state.phase_state)
              safe_attend(phase_state, scope, fork.dissent_id, "fork:#{new_job_id}")
            end

            fork = %{fork | job_id: new_job_id, handed_off: true}
            {:reply, {:ok, new_job_id}, put_in(state.forks[record_id], fork)}

          other ->
            {:reply, {:error, {:enqueue_failed, other}}, state}
        end
    end
  end

  defp note_merge_accepted(record_id) do
    Crane.CascadeLedger.note_merge_accepted(record_id)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp active_offer(state, scope, record_id) do
    case Map.get(state.offers, record_id) do
      %{scope: ^scope, status: :active} = offer -> {:ok, offer}
      %{scope: ^scope, status: status} -> {:error, {:offer_not_active, status}}
      _ -> {:error, :offer_not_found}
    end
  end

  defp accept_a_offer(phase_state, offer, _accepted_by) do
    safe_attend(
      phase_state,
      offer.scope,
      offer.dissent_id,
      "superseded_by:fork:#{offer.fork_job_id}"
    )

    safe_feedback(phase_state, offer.scope, :reopened)

    EventLog.append("phase:#{offer.scope}", "rejoin_accepted", %{
      record_id: offer.record_id,
      dissent_id: offer.dissent_id,
      fork_job_id: offer.fork_job_id
    })

    :ok
  end

  defp accept_b_offer(offer, accepted_by, opts) do
    versioned =
      case Keyword.get(opts, :skill_target) do
        {actor_id, branch} ->
          forge =
            Keyword.get(opts, :skill_forge_fn, fn a, b, by, ref, content ->
              Crane.SkillForge.author_from_reference(a, b, by, ref, content)
            end)

          case forge.(
                 actor_id,
                 branch,
                 accepted_by,
                 "phase-fork #{offer.record_id}",
                 offer.result_ref
               ) do
            {:ok, path} -> %{skill_branch: branch, skill_actor: actor_id, path: path}
            {:error, reason} -> {:error, reason}
          end

        nil ->
          nil
      end

    case versioned do
      {:error, reason} ->
        {:error, {:skill_versioning_failed, reason}}

      versioned ->
        EventLog.append("phase:#{offer.scope}", "merge_accepted", %{
          record_id: offer.record_id,
          actor: offer.actor,
          fork_job_id: offer.fork_job_id,
          accepted_by: accepted_by,
          skill_versioned: versioned
        })

        :ok
    end
  end

  defp offer_event(%{reason: :dissent_refused} = offer) do
    {"rejoin_offer",
     %{
       record_id: offer.record_id,
       dissent_id: offer.dissent_id,
       fork_job_id: offer.fork_job_id,
       result_ref: offer.result_ref,
       origin_epoch: offer.origin_epoch
     }}
  end

  defp offer_event(%{reason: :merge_window_missed} = offer) do
    {"merge_offer",
     %{
       record_id: offer.record_id,
       actor: offer.actor,
       fork_job_id: offer.fork_job_id,
       result_ref: offer.result_ref,
       origin_epoch: offer.origin_epoch
     }}
  end

  defp fork_epoch(fork), do: fork[:from_epoch] || fork["from_epoch"] || 0

  defp mark_fork(state, nil, _status), do: state

  defp mark_fork(state, record_id, status) do
    case Map.get(state.forks, record_id) do
      nil -> state
      fork -> put_in(state.forks[record_id], %{fork | status: status})
    end
  end

  defp current_epoch(phase_state, scope, meta) do
    PhaseState.epoch(phase_state, scope)
  catch
    :exit, _ -> (meta[:from_epoch] || meta["from_epoch"] || 0) + 1
  end

  defp safe_attend(phase_state, scope, dissent_id, tag) when is_binary(dissent_id) do
    PhaseState.attend_dissent(phase_state, scope, dissent_id, tag)
  catch
    :exit, _ -> {:error, :phase_state_down}
  end

  defp safe_attend(_phase_state, _scope, _dissent_id, _tag), do: {:error, :no_dissent_id}

  defp safe_feedback(phase_state, scope, outcome) do
    PhaseState.feedback(phase_state, scope, outcome)
  catch
    :exit, _ -> {:error, :phase_state_down}
  end

  defp default_enqueue(payload) do
    Crane.JobQueue.enqueue(
      :react,
      payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: Map.get(payload, :max_steps, 10),
      correlation_id: Map.get(payload, :correlation_id)
    )
  end

  defp fork_meta_of(payload) when is_map(payload) do
    payload[:phase_fork_meta] || payload["phase_fork_meta"]
  end

  defp fork_meta_of(_), do: nil

  defp normalize_reason(r) when r in [:dissent_refused, :merge_window_missed], do: r
  defp normalize_reason("dissent_refused"), do: :dissent_refused
  defp normalize_reason("merge_window_missed"), do: :merge_window_missed
  defp normalize_reason(_), do: nil

  defp summarize(result) when is_binary(result),
    do: String.slice(result, 0, @max_result_ref_chars)

  defp summarize(result), do: result |> inspect() |> String.slice(0, @max_result_ref_chars)
end
