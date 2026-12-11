# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.OpinionServer do
  @moduledoc """
  This process holds governance opinions in memory, grouped by subject and attributed to the
  actor who shared each one. Sharing an opinion applies it through the Opinions module and
  returns any error to the caller. The resulting events are passed to an emitter function on
  the governance:opinions stream, and emitter failures are logged without stopping the server.
  On startup it can rebuild its state by replaying up to 2000 events from a reader function.
  If replay fails, it logs the error and starts empty.
  - share/5 records an opinion on a subject from an actor
  - for_subject/3 returns the opinions recorded for a subject
  - by_actor/2 returns the opinions recorded by an actor
  - subjects/1 lists the subjects that have opinions
  - discussion_summary/2 summarizes the opinions on a subject
  - Start options: :name, :replay, and :emitter
  """

  use GenServer
  require Logger

  alias Crane.Governance.Opinions

  @stream "governance:opinions"
  @replay_limit 2_000

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def share(server \\ __MODULE__, subject, actor, body, opts \\ []) do
    GenServer.call(server, {:share, subject, actor, body, opts})
  end

  def for_subject(server \\ __MODULE__, subject, opts \\ []) do
    GenServer.call(server, {:for_subject, subject, opts})
  end

  def by_actor(server \\ __MODULE__, actor), do: GenServer.call(server, {:by_actor, actor})

  def subjects(server \\ __MODULE__), do: GenServer.call(server, :subjects)

  def discussion_summary(server \\ __MODULE__, subject) do
    GenServer.call(server, {:discussion_summary, subject})
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       opinions: replay(Keyword.get(opts, :replay)),
       emitter: Keyword.get(opts, :emitter, fn _stream, _type, _payload -> :ok end)
     }}
  end

  @impl true
  def handle_call({:share, subject, actor, body, opts}, _from, state) do
    case Opinions.share(state.opinions, subject, actor, body, opts) do
      {:ok, opinions, events} ->
        emit_all(state, events)
        {:reply, :ok, %{state | opinions: opinions}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:for_subject, subject, opts}, _from, state),
    do: {:reply, Opinions.for_subject(state.opinions, subject, opts), state}

  def handle_call({:by_actor, actor}, _from, state),
    do: {:reply, Opinions.by_actor(state.opinions, actor), state}

  def handle_call(:subjects, _from, state),
    do: {:reply, Opinions.subjects(state.opinions), state}

  def handle_call({:discussion_summary, subject}, _from, state),
    do: {:reply, Opinions.discussion_summary(state.opinions, subject), state}

  defp emit_all(state, events) do
    Enum.each(events, fn {type, payload} ->
      try do
        state.emitter.(@stream, type, payload)
      rescue
        e -> Logger.warning("[opinions] emit failed (non-fatal): #{Exception.message(e)}")
      end
    end)
  end

  defp replay(nil), do: Opinions.new()

  defp replay(reader) when is_function(reader, 2) do
    reader.(@stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.map(fn e -> {Map.get(e, :type), Map.get(e, :payload) || %{}, Map.get(e, :at)} end)
    |> Opinions.from_events()
  rescue
    e ->
      Logger.error(
        "[opinions] replay from #{@stream} failed (starting without it): #{Exception.message(e)}"
      )

      Opinions.new()
  end
end
