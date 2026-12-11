# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EventLog.ConsistencyChecker do
  @moduledoc """
  Checks the consistency of causation links in the event log. It subscribes to all streams,
  remembers the type of each event by its ID, and flags events whose causation ID refers to an
  unknown event or whose type does not match the parent type required by its rules (a
  tool_result must follow a tool_call). Each violation is logged, counted, and kept in a list
  capped at 500 entries. Failed subscriptions are retried every 5 seconds, and events are
  acknowledged after they are checked.
  - start_link/1 accepts :name, :subscription_name (default "consistency_checker") and
    :start_from (default :origin)
  - violation_count/1, violations/1 and subscribed?/1 query the running checker
  """

  use GenServer
  require Logger

  alias EventStore.RecordedEvent

  @parent_type_rules %{
    "tool_result" => "tool_call"
  }
  @max_violations 500

  defstruct subscription: nil,
            subscribed?: false,
            event_types: %{},
            violation_count: 0,
            violations: []

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec violation_count(GenServer.server()) :: non_neg_integer()
  def violation_count(server \\ __MODULE__), do: GenServer.call(server, :violation_count)

  @spec violations(GenServer.server()) :: [map()]
  def violations(server \\ __MODULE__), do: GenServer.call(server, :violations)

  @spec subscribed?(GenServer.server()) :: boolean()
  def subscribed?(server \\ __MODULE__), do: GenServer.call(server, :subscribed?)

  @impl true
  def init(opts) do
    subscription_name =
      opts |> Keyword.get(:subscription_name, "consistency_checker") |> to_string()

    start_from = Keyword.get(opts, :start_from, :origin)

    send(self(), {:subscribe, subscription_name, start_from})
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_info({:subscribe, subscription_name, start_from}, state) do
    case Crane.EventStore.subscribe_to_all_streams(subscription_name, self(),
           start_from: start_from
         ) do
      {:ok, subscription} ->
        {:noreply, %{state | subscription: subscription}}

      {:error, reason} ->
        Logger.warning(
          "[consistency_checker] subscribe failed (#{inspect(reason)}), retrying in 5s"
        )

        Process.send_after(self(), {:subscribe, subscription_name, start_from}, 5_000)
        {:noreply, state}
    end
  rescue
    e ->
      Logger.warning(
        "[consistency_checker] subscribe crashed: #{Exception.message(e)}, retrying in 5s"
      )

      Process.send_after(self(), {:subscribe, subscription_name, start_from}, 5_000)
      {:noreply, state}
  catch
    :exit, reason ->
      Logger.warning("[consistency_checker] subscribe exited: #{inspect(reason)}, retrying in 5s")
      Process.send_after(self(), {:subscribe, subscription_name, start_from}, 5_000)
      {:noreply, state}
  end

  @impl true
  def handle_info({:subscribed, subscription}, state) do
    Logger.info("[consistency_checker] all-streams subscription live")
    {:noreply, %{state | subscription: subscription, subscribed?: true}}
  end

  @impl true
  def handle_info({:events, events}, state) do
    state = Enum.reduce(events, state, &check_event/2)

    if state.subscription do
      Crane.EventStore.ack(state.subscription, events)
    end

    {:noreply, state}
  end

  @impl true
  def handle_call(:violation_count, _from, state), do: {:reply, state.violation_count, state}
  def handle_call(:violations, _from, state), do: {:reply, state.violations, state}
  def handle_call(:subscribed?, _from, state), do: {:reply, state.subscribed?, state}

  defp check_event(%RecordedEvent{causation_id: nil} = event, state) do
    remember_type(event, state)
  end

  defp check_event(%RecordedEvent{causation_id: causation_id} = event, state) do
    state =
      case Map.fetch(state.event_types, causation_id) do
        :error ->
          flag(state, :orphaned_causation, event, %{causation_id: causation_id})

        {:ok, parent_type} ->
          check_type_sequencing(state, event, parent_type)
      end

    remember_type(event, state)
  end

  defp check_type_sequencing(state, %RecordedEvent{event_type: event_type} = event, parent_type) do
    case Map.fetch(@parent_type_rules, event_type) do
      {:ok, ^parent_type} ->
        state

      {:ok, expected} ->
        flag(state, :wrong_type_sequence, event, %{
          expected_parent_type: expected,
          actual_parent_type: parent_type
        })

      :error ->
        state
    end
  end

  defp remember_type(%RecordedEvent{event_id: event_id, event_type: event_type}, state) do
    %{state | event_types: Map.put(state.event_types, event_id, event_type)}
  end

  defp flag(state, kind, %RecordedEvent{} = event, extra) do
    violation =
      Map.merge(
        %{
          kind: kind,
          event_id: event.event_id,
          event_type: event.event_type,
          stream_uuid: event.stream_uuid,
          causation_id: event.causation_id,
          detected_at: DateTime.utc_now()
        },
        extra
      )

    Logger.warning("[consistency_checker] violation: #{inspect(violation)}")

    %{
      state
      | violation_count: state.violation_count + 1,
        violations: Enum.take([violation | state.violations], @max_violations)
    }
  end
end
