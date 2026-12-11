# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Context.Provenance do
  @moduledoc """
  This module classifies jobs by provenance. It derives each job's scope (live, mentor, or
  probe), channel, and conversation from job metadata, falling back to the stored job_asked
  event and walking parent and fork lineage up to a fixed hop limit. It decides whether a job
  counts toward the behaviour, experience, or demand reader, excluding probe jobs from
  experience and demand and mentor jobs from demand. Scope lookups are memoized in a named ETS
  table, and failed store reads are remembered for 30 seconds.
  - stamp/1 returns a job's channel, conversation id, and scope.
  - durable_scope/2 and counts_job?/3 resolve scope and reader eligibility.
  - durable_channel/2 and conversation_known/2 resolve channel and conversation, returning
    :unknown when unresolved.
  - offerable?/2 hides probe-scoped records from requesters outside the probe scope.
  """

  alias Crane.ContextBuffer

  @probe_tag "probe"
  @probe_label "[probe"
  @mentor_tag "mentor"
  @mentor_label "[mentor"
  @probe_deliver_tag "probe-deliver-"
  @scopes ~w(live mentor probe)
  @readers [:behaviour, :experience, :demand]
  @max_parent_hops 8
  @memo :crane_provenance_durable_scope
  @durable_window 8

  @type stamp :: %{
          channel: String.t() | nil,
          conversation_id: String.t() | nil,
          scope: String.t() | nil
        }
  @type reader :: :behaviour | :experience | :demand

  @spec scopes() :: [String.t()]
  def scopes, do: @scopes

  @spec readers() :: [reader()]
  def readers, do: @readers

  @spec counts?(String.t() | nil, reader()) :: boolean()
  def counts?(_scope, :behaviour), do: true
  def counts?("probe", reader) when reader in [:experience, :demand], do: false
  def counts?("mentor", :demand), do: false
  def counts?(_scope, reader) when reader in [:experience, :demand], do: true

  @spec counts_job?(String.t() | nil, reader(), keyword()) :: boolean()
  def counts_job?(job_id, reader, opts \\ []) when reader in @readers,
    do: counts?(durable_scope(job_id, opts), reader)

  @spec stamp(String.t()) :: stamp()
  def stamp(job_id) when is_binary(job_id) do
    meta = meta(job_id)
    conv = conversation(job_id, 0)

    %{
      channel: meta && to_string_or_nil(meta[:channel]),
      conversation_id: conv,
      scope: scope_of(meta, conv, job_id)
    }
  end

  def stamp(_), do: %{channel: nil, conversation_id: nil, scope: nil}

  @spec scope(String.t()) :: String.t() | nil
  def scope(job_id), do: stamp(job_id).scope

  @spec durable_scope(String.t() | nil, keyword()) :: String.t() | nil
  def durable_scope(job_id, opts \\ [])

  def durable_scope(job_id, opts) when is_binary(job_id) and job_id != "" do
    case scope(job_id) do
      nil -> stored_scope(job_id, Keyword.get(opts, :fetch, &asked_event/1), 0)
      s -> s
    end
  end

  def durable_scope(_, _), do: nil

  @spec probe?(String.t() | nil, keyword()) :: boolean()
  def probe?(job_id, opts \\ []), do: durable_scope(job_id, opts) == "probe"

  @spec mentor?(String.t() | nil, keyword()) :: boolean()
  def mentor?(job_id, opts \\ []), do: durable_scope(job_id, opts) == "mentor"

  @spec probe_text?(term()) :: boolean()
  def probe_text?(text) when is_binary(text) do
    text
    |> Crane.Channels.Intake.original_message()
    |> String.downcase()
    |> String.starts_with?(@probe_label)
  end

  def probe_text?(_), do: false

  @spec text_scope(term()) :: String.t() | nil
  def text_scope(text) when is_binary(text) do
    opening = text |> Crane.Channels.Intake.original_message() |> String.downcase()

    cond do
      String.starts_with?(opening, @probe_label) -> "probe"
      String.starts_with?(opening, @mentor_label) -> "mentor"
      true -> nil
    end
  end

  def text_scope(_), do: nil

  @spec conversation_scope(term()) :: String.t() | nil
  def conversation_scope(conv) when is_binary(conv) do
    conv = String.downcase(conv)

    cond do
      String.starts_with?(conv, @probe_tag) -> "probe"
      String.starts_with?(conv, @mentor_tag) -> "mentor"
      true -> nil
    end
  end

  def conversation_scope(_), do: nil

  @spec delivery_opt_in?(term()) :: boolean()
  def delivery_opt_in?(conv) when is_binary(conv),
    do: String.starts_with?(String.downcase(conv), @probe_deliver_tag)

  def delivery_opt_in?(_), do: false

  @spec stricter(String.t() | nil, String.t() | nil) :: String.t() | nil
  def stricter(a, b) do
    cond do
      a == "probe" or b == "probe" -> "probe"
      a == "mentor" or b == "mentor" -> "mentor"
      true -> nil
    end
  end

  @spec probe_conversation?(term()) :: boolean()
  def probe_conversation?(conv) when is_binary(conv),
    do: String.starts_with?(String.downcase(conv), @probe_tag)

  def probe_conversation?(_), do: false

  @spec offerable?(map(), String.t() | nil) :: boolean()
  def offerable?(record, requester_scope) when is_map(record) do
    case Map.get(record, "scope") || Map.get(record, :scope) do
      "probe" -> requester_scope == "probe"
      _ -> true
    end
  end

  defp scope_of(nil, _, _), do: nil

  defp scope_of(_meta, conv, job_id) do
    stricter(conversation_scope(conv), label_in_lineage(job_id, 0)) || "live"
  end

  defp label_in_lineage(job_id, hops) do
    case meta(job_id) do
      %{} = m ->
        case text_scope(m[:goal]) do
          "probe" ->
            "probe"

          own ->
            if is_binary(m[:parent_job]) and hops < @max_parent_hops,
              do: stricter(own, label_in_lineage(m[:parent_job], hops + 1)),
              else: own
        end

      _ ->
        nil
    end
  end

  defp stored_scope(job_id, fetch, hops) do
    memo(job_id, fn ->
      case fetch.(job_id) do
        :none ->
          :none

        %{} = asked ->
          parent = asked["parent_job"]

          own =
            asked["scope"]
            |> stricter(nil)
            |> stricter(text_scope(asked["goal"]))
            |> stricter(conversation_scope(asked["conversation_id"]))

          cond do
            own == "probe" ->
              "probe"

            is_binary(parent) and parent != "" and hops < @max_parent_hops ->
              stricter(own, stored_scope(parent, fetch, hops + 1)) || "live"

            true ->
              own || "live"
          end

        _ ->
          nil
      end
    end)
  end

  defp memo(job_id, fun) do
    ensure_memo()

    case :ets.lookup(@memo, job_id) do
      [{_, :none}] ->
        nil

      [{_, s}] ->
        s

      [] ->
        case fun.() do
          nil -> nil
          :none -> :ets.insert(@memo, {job_id, :none}) && nil
          s -> :ets.insert(@memo, {job_id, s}) && s
        end
    end
  rescue
    _ -> nil
  end

  @spec durable_channel(String.t() | nil, keyword()) :: {:ok, String.t() | nil} | :unknown
  def durable_channel(job_id, opts \\ [])

  def durable_channel(job_id, opts) when is_binary(job_id) and job_id != "",
    do: channel_walk(job_id, Keyword.get(opts, :fetch, &asked_event_guarded/1), 0)

  def durable_channel(_, _), do: :unknown

  defp channel_walk(job_id, fetch, hops) do
    case meta(job_id) do
      %{} = m ->
        cond do
          not is_nil(m[:channel]) ->
            {:ok, to_string_or_nil(m[:channel])}

          is_binary(m[:parent_job]) and hops < @max_parent_hops ->
            channel_walk(m[:parent_job], fetch, hops + 1)

          true ->
            {:ok, nil}
        end

      nil ->
        stored_channel(job_id, fetch, hops)
    end
  end

  defp stored_channel(job_id, fetch, hops) do
    asked =
      memo({:channel, job_id}, fn ->
        case fetch.(job_id) do
          %{} = a -> {:asked, a["channel"] || a[:channel], a["parent_job"] || a[:parent_job]}
          :none -> :none
          _ -> nil
        end
      end)

    case asked do
      {:asked, ch, _} when is_binary(ch) and ch != "" ->
        {:ok, ch}

      {:asked, _, parent} when is_binary(parent) and parent != "" and hops < @max_parent_hops ->
        channel_walk(parent, fetch, hops + 1)

      {:asked, _, _} ->
        {:ok, nil}

      _ ->
        :unknown
    end
  end

  def init_table, do: ensure_memo()

  defp ensure_memo do
    if :ets.whereis(@memo) == :undefined do
      :ets.new(@memo, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @store_unreadable_ms 30_000
  @store_unreadable_key :__asked_unreadable_until__

  @doc false
  def asked_event_guarded(
        job_id,
        inner \\ &asked_event/1,
        now \\ System.monotonic_time(:millisecond)
      ) do
    ensure_memo()

    case :ets.lookup(@memo, @store_unreadable_key) do
      [{_, until}] when is_integer(until) and now < until ->
        nil

      _ ->
        case inner.(job_id) do
          nil ->
            :ets.insert(@memo, {@store_unreadable_key, now + @store_unreadable_ms})
            nil

          answer ->
            answer
        end
    end
  rescue
    _ -> nil
  end

  @doc false
  def forget_store_unreadable do
    ensure_memo()
    :ets.delete(@memo, @store_unreadable_key)
    :ok
  rescue
    _ -> :ok
  end

  @doc false
  def asked_event(job_id) do
    case Crane.EventStore.read_stream_forward("job:#{job_id}", 0, @durable_window) do
      {:ok, events} ->
        Enum.find_value(events, :none, fn e ->
          if e.event_type == "job_asked" and is_map(e.data), do: e.data
        end)

      {:error, :stream_not_found} ->
        :none

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec conversation_id(String.t() | nil) :: String.t() | nil
  def conversation_id(job_id) when is_binary(job_id), do: conversation(job_id, 0)
  def conversation_id(_), do: nil

  @spec conversation_known(String.t() | nil, keyword()) :: {:ok, String.t() | nil} | :unknown
  def conversation_known(job_id, opts \\ [])

  def conversation_known(job_id, opts) when is_binary(job_id) and job_id != "" do
    asked = Keyword.get(opts, :asked_fn, &asked_event/1)

    case conversation_id(job_id) do
      conv when is_binary(conv) -> {:ok, conv}
      nil -> stored_conversation(job_id, asked, 0, not is_nil(meta(job_id)))
    end
  end

  def conversation_known(_job_id, _opts), do: :unknown

  defp stored_conversation(job_id, asked, hops, in_memory?) do
    case asked.(job_id) do
      %{} = d ->
        conv = Map.get(d, "conversation_id") || Map.get(d, :conversation_id)
        parent = Map.get(d, "parent_job") || Map.get(d, :parent_job)

        cond do
          is_binary(conv) and conv != "" ->
            {:ok, conv}

          is_binary(parent) and parent != "" and hops < @max_parent_hops ->
            stored_conversation(parent, asked, hops + 1, false)

          true ->
            {:ok, nil}
        end

      _ ->
        if in_memory?, do: {:ok, nil}, else: :unknown
    end
  end

  defp conversation(job_id, hops) do
    case meta(job_id) do
      %{conversation_id: conv} when is_binary(conv) and conv != "" ->
        conv

      %{parent_job: parent} when is_binary(parent) and hops < @max_parent_hops ->
        conversation(parent, hops + 1)

      %{fork_of: origin} when is_binary(origin) and hops < @max_parent_hops ->
        conversation(origin, hops + 1)

      _ ->
        nil
    end
  end

  defp meta(job_id) do
    case ContextBuffer.get_job_meta(job_id) do
      m when is_map(m) and map_size(m) > 0 -> m
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(x) when is_binary(x), do: x
  defp to_string_or_nil(x) when is_atom(x), do: Atom.to_string(x)
  defp to_string_or_nil(_), do: nil
end
