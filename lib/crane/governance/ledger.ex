# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Ledger do
  @moduledoc """
  Holds the in-memory ledger of governance decisions and is the process that updates them.
  Every state change is appended to the event log under one stream, and startup rebuilds state
  from the most recent events of that stream. Proposals are refused when too many decisions
  are active or when the subject already has an active decision. A periodic sweep
  auto-escalates decisions still proposed or voting after 24 hours. When routing is enabled,
  decisions are posted to a board through a configurable function and the outcome is stored in
  their metadata.

  - propose/4 and vote/3 create decisions and record votes, with checks on active count and
    subject
  - escalate/2 and mark_enacted/1 move a decision to escalated or enacted
  - get/1, list_active/0, list_all/1 and active_for_subject?/1 read the ledger
  - config keys governance_ledger_route and governance_ledger_route_fn under the crane
    application
  """

  use GenServer
  require Logger

  alias Crane.Governance.Decision
  alias Crane.EventLog

  @stream "governance:ledger"
  @max_active_decisions 20
  @voting_timeout_ms 24 * 60 * 60 * 1000
  @sweep_interval_ms 5 * 60 * 1000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec propose(Decision.decision_type(), map(), String.t(), keyword()) ::
          {:ok, Decision.t()} | {:error, :too_many_active | :duplicate_subject}
  def propose(type, subject, proposed_by, opts \\ []) do
    GenServer.call(__MODULE__, {:propose, type, subject, proposed_by, opts})
  end

  @spec vote(String.t(), String.t(), :approve | :reject | :abstain) ::
          {:ok, Decision.t()} | {:error, atom()}
  def vote(decision_id, voter_id, vote) do
    GenServer.call(__MODULE__, {:vote, decision_id, voter_id, vote})
  end

  @spec escalate(String.t(), String.t()) ::
          {:ok, Decision.t()} | {:error, :not_found | :already_decided}
  def escalate(decision_id, reason) do
    GenServer.call(__MODULE__, {:escalate, decision_id, reason})
  end

  @spec mark_enacted(String.t()) :: {:ok, Decision.t()} | {:error, atom()}
  def mark_enacted(decision_id) do
    GenServer.call(__MODULE__, {:mark_enacted, decision_id})
  end

  @spec get(String.t()) :: Decision.t() | nil
  def get(decision_id) do
    GenServer.call(__MODULE__, {:get, decision_id})
  end

  @spec list_active() :: [Decision.t()]
  def list_active do
    GenServer.call(__MODULE__, :list_active)
  end

  @spec list_all(keyword()) :: [Decision.t()]
  def list_all(opts \\ []) do
    GenServer.call(__MODULE__, {:list_all, opts})
  end

  @spec active_for_subject?(map()) :: boolean()
  def active_for_subject?(subject) do
    GenServer.call(__MODULE__, {:active_for_subject, subject})
  end

  @impl true
  def init(_opts) do
    Process.send_after(self(), :sweep_stale, @sweep_interval_ms)

    state = %{
      decisions: %{},
      enacted: MapSet.new(),
      event_count: 0
    }

    state = replay_from_event_log(state)

    Logger.info("[governance] ledger started with #{map_size(state.decisions)} decisions")
    {:ok, state}
  end

  @impl true
  def handle_call({:propose, type, subject, proposed_by, opts}, _from, state) do
    active_count = count_active(state)

    cond do
      active_count >= @max_active_decisions ->
        {:reply, {:error, :too_many_active}, state}

      has_active_for_subject?(state, subject) ->
        {:reply, {:error, :duplicate_subject}, state}

      true ->
        decision = Decision.propose(type, subject, proposed_by, opts)
        emit_event("decision_proposed", Decision.to_event_payload(decision))

        decision = route(decision)
        state = put_decision(state, decision)
        {:reply, {:ok, decision}, state}
    end
  end

  @impl true
  def handle_call({:vote, decision_id, voter_id, vote}, _from, state) do
    case Map.get(state.decisions, decision_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      decision ->
        case Decision.record_vote(decision, voter_id, vote) do
          {:ok, updated} ->
            emit_event("decision_vote_recorded", %{
              decision_id: decision_id,
              voter_id: voter_id,
              vote: Atom.to_string(vote),
              new_status: Atom.to_string(updated.status),
              outcome: updated.outcome && Atom.to_string(updated.outcome)
            })

            if updated.status == :decided do
              emit_event("decision_resolved", Decision.to_event_payload(updated))
            end

            state = put_decision(state, updated)
            {:reply, {:ok, updated}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  @impl true
  def handle_call({:escalate, decision_id, reason}, _from, state) do
    case Map.get(state.decisions, decision_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %Decision{status: status} when status in [:decided, :enacted, :rejected, :escalated] ->
        {:reply, {:error, :already_decided}, state}

      decision ->
        updated = Decision.escalate(decision, reason)

        emit_event("decision_escalated", %{
          decision_id: decision_id,
          reason: reason,
          decision: Decision.to_event_payload(updated)
        })

        state = put_decision(state, updated)
        {:reply, {:ok, updated}, state}
    end
  end

  @impl true
  def handle_call({:mark_enacted, decision_id}, _from, state) do
    case Map.get(state.decisions, decision_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      decision ->
        case Decision.mark_enacted(decision) do
          {:ok, updated} ->
            emit_event("decision_enacted", %{
              decision_id: decision_id,
              decision: Decision.to_event_payload(updated)
            })

            state = %{
              state
              | decisions: Map.put(state.decisions, decision_id, updated),
                enacted: MapSet.put(state.enacted, decision_id)
            }

            {:reply, {:ok, updated}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  @impl true
  def handle_call({:get, decision_id}, _from, state) do
    {:reply, Map.get(state.decisions, decision_id), state}
  end

  @impl true
  def handle_call(:list_active, _from, state) do
    active =
      state.decisions
      |> Map.values()
      |> Enum.filter(&(&1.status in [:proposed, :voting]))
      |> Enum.sort_by(& &1.proposed_at, {:desc, DateTime})

    {:reply, active, state}
  end

  @impl true
  def handle_call({:list_all, opts}, _from, state) do
    limit = Keyword.get(opts, :limit, 50)

    decisions =
      state.decisions
      |> Map.values()
      |> Enum.sort_by(& &1.proposed_at, {:desc, DateTime})
      |> Enum.take(limit)

    {:reply, decisions, state}
  end

  @impl true
  def handle_call({:active_for_subject, subject}, _from, state) do
    {:reply, has_active_for_subject?(state, subject), state}
  end

  @impl true
  def handle_info(:sweep_stale, state) do
    now = DateTime.utc_now()
    timeout_threshold = DateTime.add(now, -div(@voting_timeout_ms, 1000), :second)

    stale_decisions =
      state.decisions
      |> Map.values()
      |> Enum.filter(fn d ->
        d.status in [:proposed, :voting] and
          DateTime.compare(d.proposed_at, timeout_threshold) == :lt
      end)

    state =
      Enum.reduce(stale_decisions, state, fn decision, acc ->
        Logger.info(
          "[governance] auto-escalating stale decision #{decision.id} (>24h without quorum)"
        )

        updated =
          Decision.escalate(decision, "auto-escalated: voting timeout (>24h without quorum)")

        emit_event("decision_auto_escalated", %{
          decision_id: decision.id,
          reason: "voting_timeout",
          decision: Decision.to_event_payload(updated)
        })

        put_decision(acc, if(routed?(updated), do: updated, else: route(updated)))
      end)

    Process.send_after(self(), :sweep_stale, @sweep_interval_ms)
    {:noreply, state}
  end

  defp routed?(%Decision{metadata: m}) when is_map(m), do: is_binary(m["board_item"])
  defp routed?(_), do: false

  defp route(%Decision{} = decision) do
    if Application.get_env(:crane, :governance_ledger_route, true) == true do
      poster =
        Application.get_env(
          :crane,
          :governance_ledger_route_fn,
          &Crane.Governance.Escalation.post/1
        )

      result =
        try do
          poster.(decision)
        rescue
          e -> {:error, {:raised, Exception.message(e)}}
        catch
          kind, reason -> {:error, {kind, inspect(reason, limit: 8)}}
        end

      routing =
        case result do
          {:ok, item} when is_binary(item) ->
            %{"board_item" => item, "owner" => Crane.Governance.Escalation.owner()}

          other ->
            %{"board_error" => inspect(other, limit: 12)}
        end

      if routing["board_error"],
        do:
          Logger.warning(
            "[governance] #{decision.id} not routed to the board: #{routing["board_error"]}"
          )

      emit_event("decision_routed", Map.put(routing, "decision_id", decision.id))
      %{decision | metadata: Map.merge(decision.metadata || %{}, routing)}
    else
      decision
    end
  end

  defp put_decision(state, %Decision{} = decision) do
    %{state | decisions: Map.put(state.decisions, decision.id, decision)}
  end

  defp count_active(state) do
    state.decisions
    |> Map.values()
    |> Enum.count(&(&1.status in [:proposed, :voting]))
  end

  defp has_active_for_subject?(state, subject) do
    state.decisions
    |> Map.values()
    |> Enum.any?(fn d ->
      d.status in [:proposed, :voting] and d.subject == subject
    end)
  end

  defp emit_event(type, payload) do
    EventLog.append(@stream, type, payload)
  end

  defp replay_from_event_log(state) do
    events = EventLog.recent(@stream, 200)

    Enum.reduce(Enum.reverse(events), state, fn event, acc ->
      apply_event(acc, event)
    end)
  end

  defp apply_event(state, %{type: "decision_proposed", payload: payload}) do
    decision = Decision.from_event_payload(payload)
    put_decision(state, decision)
  end

  defp apply_event(state, %{type: "decision_vote_recorded", payload: payload}) do
    decision_id = payload["decision_id"]
    voter_id = payload["voter_id"]
    vote = String.to_existing_atom(payload["vote"])

    case Map.get(state.decisions, decision_id) do
      nil ->
        state

      decision ->
        case Decision.record_vote(decision, voter_id, vote) do
          {:ok, updated} -> put_decision(state, updated)
          _ -> state
        end
    end
  rescue
    ArgumentError -> state
  end

  defp apply_event(state, %{type: type, payload: payload})
       when type in ["decision_resolved", "decision_escalated", "decision_auto_escalated"] do
    decision_payload = payload["decision"] || payload
    decision = Decision.from_event_payload(decision_payload)
    put_decision(state, decision)
  end

  defp apply_event(state, %{type: "decision_enacted", payload: payload}) do
    decision_id = payload["decision_id"]
    decision_payload = payload["decision"] || payload
    decision = Decision.from_event_payload(decision_payload)

    %{
      state
      | decisions: Map.put(state.decisions, decision_id, decision),
        enacted: MapSet.put(state.enacted, decision_id)
    }
  end

  defp apply_event(state, %{type: "decision_routed", payload: payload}) do
    case Map.get(state.decisions, payload["decision_id"]) do
      nil ->
        state

      decision ->
        routing = Map.take(payload, ["board_item", "board_error", "owner"])
        put_decision(state, %{decision | metadata: Map.merge(decision.metadata || %{}, routing)})
    end
  end

  defp apply_event(state, _unknown_event), do: state
end
