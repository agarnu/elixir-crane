# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.CouncilServer do
  @moduledoc """
  Holds the governance council state for voting topics in a GenServer. It declares topics,
  records and retracts actor stances, merges topics, and answers tally, position, and
  similarity queries. On start it replays recent events from the council stream and seeds a
  standing stance topic if that topic is absent. Each state change is published as an event
  through a configurable emitter, and emit failures are logged without stopping the server.
  For plane and group scopes, tallies take live membership from an electorate check when the
  caller does not supply it.
  - declare_topic/3 registers a topic with its question and stances
  - cast/5 records an actor's stance on a topic and reports any pruned positions
  - retract/4 removes an actor's stance
  - merge_topics/4 folds a source topic into a target topic
  - tally/4 counts stances for a scope, with optional :live_members
  """

  use GenServer
  require Logger

  alias Crane.Governance.Council
  alias Crane.Governance.Electorate

  @stream "governance:council"
  @replay_limit 2_000

  @seed_topic_id "governance-stance"
  @seed_topic [
    question:
      "Where on the anarchy–central-authority spectrum should this plane operate, internally, right now?",
    stances: ["anarchic", "stigmergic", "deliberative", "delegated", "directed"],
    scope_kind: :plane,
    ordinal: true,
    declared_by: "system",
    meta: %{"seeded" => true}
  ]

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def declare_topic(server \\ __MODULE__, id, attrs) do
    GenServer.call(server, {:declare_topic, id, attrs})
  end

  def cast(server \\ __MODULE__, topic_id, actor, stance, opts \\ []) do
    GenServer.call(server, {:cast, topic_id, actor, stance, opts})
  end

  def retract(server \\ __MODULE__, topic_id, actor, opts \\ []) do
    GenServer.call(server, {:retract, topic_id, actor, opts})
  end

  def merge_topics(server \\ __MODULE__, source_id, target_id, opts \\ []) do
    GenServer.call(server, {:merge_topics, source_id, target_id, opts})
  end

  def actor_loads(server \\ __MODULE__), do: GenServer.call(server, :actor_loads)

  def topic_activity(server \\ __MODULE__), do: GenServer.call(server, :topic_activity)

  def similar_topics(server \\ __MODULE__, question, opts \\ []) do
    GenServer.call(server, {:similar_topics, question, opts})
  end

  def tally(server \\ __MODULE__, topic_id, scope, opts \\ []) do
    GenServer.call(server, {:tally, topic_id, scope, opts})
  end

  def position_of(server \\ __MODULE__, topic_id, actor, scope) do
    GenServer.call(server, {:position_of, topic_id, actor, scope})
  end

  def topics(server \\ __MODULE__), do: GenServer.call(server, :topics)

  def scopes(server \\ __MODULE__, topic_id), do: GenServer.call(server, {:scopes, topic_id})

  @impl true
  def init(opts) do
    state = %{
      council: replay(Keyword.get(opts, :replay)),
      emitter: Keyword.get(opts, :emitter, fn _stream, _type, _payload -> :ok end)
    }

    {:ok, seed(state)}
  end

  @impl true
  def handle_call({:declare_topic, id, attrs}, _from, state) do
    run_core(state, &Council.declare_topic(&1, id, attrs))
  end

  def handle_call({:cast, topic_id, actor, stance, opts}, _from, state) do
    case Council.cast(state.council, topic_id, actor, stance, opts) do
      {:ok, council, events} ->
        emit_all(state, events)

        reply =
          case for {"position_pruned", payload} <- events, do: payload do
            [] -> :ok
            pruned -> {:ok, %{pruned: pruned}}
          end

        {:reply, reply, %{state | council: council}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:retract, topic_id, actor, opts}, _from, state) do
    run_core(state, &Council.retract(&1, topic_id, actor, opts))
  end

  def handle_call({:merge_topics, source_id, target_id, opts}, _from, state) do
    run_core(state, &Council.merge_topics(&1, source_id, target_id, opts))
  end

  def handle_call({:tally, topic_id, scope, opts}, _from, state) do
    opts =
      if Keyword.has_key?(opts, :live_members) do
        opts
      else
        case live_members(scope) do
          nil -> opts
          live -> Keyword.put(opts, :live_members, live)
        end
      end

    {:reply, Council.tally(state.council, topic_id, scope, opts), state}
  end

  def handle_call({:position_of, topic_id, actor, scope}, _from, state) do
    {:reply, Council.position_of(state.council, topic_id, actor, scope), state}
  end

  def handle_call(:topics, _from, state), do: {:reply, Council.topics(state.council), state}

  def handle_call(:actor_loads, _from, state),
    do: {:reply, Council.actor_loads(state.council), state}

  def handle_call(:topic_activity, _from, state),
    do: {:reply, Council.topic_activity(state.council), state}

  def handle_call({:similar_topics, question, opts}, _from, state),
    do: {:reply, Council.similar_topics(state.council, question, opts), state}

  def handle_call({:scopes, topic_id}, _from, state),
    do: {:reply, Council.scopes(state.council, topic_id), state}

  defp run_core(state, op) do
    case op.(state.council) do
      {:ok, council, events} ->
        emit_all(state, events)
        {:reply, :ok, %{state | council: council}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  defp emit_all(state, events) do
    Enum.each(events, fn {type, payload} ->
      try do
        state.emitter.(@stream, type, payload)
      rescue
        e -> Logger.warning("[council] emit failed (non-fatal): #{Exception.message(e)}")
      end
    end)
  end

  defp seed(state) do
    if Map.has_key?(state.council.topics, @seed_topic_id) do
      state
    else
      case Council.declare_topic(state.council, @seed_topic_id, @seed_topic) do
        {:ok, council, events} ->
          emit_all(state, events)
          Logger.info("[council] seeded standing topic #{@seed_topic_id}")
          %{state | council: council}

        {:error, reason} ->
          Logger.error("[council] failed to seed #{@seed_topic_id}: #{inspect(reason)}")
          state
      end
    end
  end

  defp live_members("plane:" <> plane_id) do
    case Electorate.check(%{"roster" => [], "plane" => plane_id}) do
      {:drift, %{live: live}} -> live
      :in_sync -> []
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp live_members("group:" <> group_id) do
    case Electorate.check(%{"roster" => [], "resolver" => "group_members", "group" => group_id}) do
      {:drift, %{live: live}} -> live
      :in_sync -> []
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp live_members(_scope), do: nil
  defp replay(nil), do: Council.new()

  defp replay(reader) when is_function(reader, 2) do
    reader.(@stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.map(fn e -> {Map.get(e, :type), Map.get(e, :payload) || %{}, Map.get(e, :at)} end)
    |> Council.from_events()
  rescue
    e ->
      Logger.error(
        "[council] replay from #{@stream} failed (starting without it): #{Exception.message(e)}"
      )

      Council.new()
  end
end
