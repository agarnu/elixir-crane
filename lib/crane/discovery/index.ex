# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Discovery.Index do
  @moduledoc """
  Keeps an in-memory cache of text embeddings for discovery ranking. The server owns a named
  ETS table keyed by the SHA-256 hash of each chunk's text and fills it in background passes
  over texts supplied by configured sources. Scoring embeds a query and takes, for each entry,
  the maximum dot product against that entry's cached chunk vectors.
  - score/3 returns per-entry scores with covered and total counts, or {:unavailable, reason}.
  - warm_now/1 embeds uncached texts synchronously and stores the vectors.
  - warm_async/0 requests a background warm pass.
  - warm?/0 and size/0 report whether the cache is populated and how many vectors it holds.
  - The :discovery_warm_sources application key lists {module, function, args} tuples that
    return chunk texts.
  """

  use GenServer
  require Logger

  alias Crane.EmbeddingServer

  @table :crane_discovery_embeddings
  @default_warm_sources [
    {Crane.Discovery.Corpus, :chunk_texts, []},
    {Crane.Reflexion.Retrieval, :chunk_texts, []},
    {Crane.Priors, :chunk_texts, []},
    {Crane.Channels.ConversationHistory, :chunk_texts, []},
    {Crane.ActorNotebook, :chunk_texts, []}
  ]
  @warm_retry_ms 30_000
  @rescan_ms 5 * 60_000
  @initial_delay_ms 5_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec score(String.t(), [map()], keyword()) ::
          {:ok,
           %{
             scores: %{String.t() => float()},
             covered: non_neg_integer(),
             total: non_neg_integer()
           }}
          | {:unavailable, term()}
  def score(query, entries, opts \\ []) do
    embed_query = Keyword.get(opts, :embed_query, &EmbeddingServer.embed_query/1)

    case safe(fn -> embed_query.(query) end) do
      {:ok, qvec} when is_list(qvec) ->
        {scores, covered, missing} =
          Enum.reduce(entries, {%{}, 0, 0}, fn entry, {acc, cov, miss} ->
            sims =
              entry.chunks
              |> Enum.map(fn {_field, text} -> lookup(hash(text)) end)
              |> Enum.reject(&is_nil/1)
              |> Enum.map(&dot(qvec, &1))

            case sims do
              [] -> {acc, cov, miss + 1}
              _ -> {Map.put(acc, entry.name, Enum.max(sims)), cov + 1, miss}
            end
          end)

        if missing > 0, do: warm_async()
        {:ok, %{scores: scores, covered: covered, total: covered + missing}}

      {:error, reason} ->
        {:unavailable, reason}

      other ->
        {:unavailable, other}
    end
  end

  @spec warm?() :: boolean()
  def warm?, do: table_exists?() and :ets.info(@table, :size) > 0

  @spec size() :: non_neg_integer()
  def size, do: if(table_exists?(), do: :ets.info(@table, :size), else: 0)

  @spec warm_async() :: :ok
  def warm_async do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, :warm)
    :ok
  end

  @spec warm_now(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def warm_now(opts \\ []) do
    ensure_table()
    embed = Keyword.get(opts, :embed_document, &EmbeddingServer.embed_document/1)

    missing =
      Keyword.get_lazy(opts, :texts, &warm_texts/0)
      |> Enum.uniq()
      |> Enum.reject(&(lookup(hash(&1)) != nil))

    Enum.reduce_while(missing, {:ok, 0}, fn text, {:ok, n} ->
      case safe(fn -> embed.(text) end) do
        {:ok, vec} when is_list(vec) ->
          :ets.insert(@table, {hash(text), vec})
          {:cont, {:ok, n + 1}}

        {:error, reason} ->
          {:halt, {:error, reason}}

        other ->
          {:halt, {:error, other}}
      end
    end)
  end

  @spec warm_texts() :: [String.t()]
  def warm_texts do
    Application.get_env(:crane, :discovery_warm_sources, @default_warm_sources)
    |> Enum.flat_map(fn {m, f, a} ->
      case safe(fn -> apply(m, f, a) end) do
        texts when is_list(texts) -> Enum.filter(texts, &is_binary/1)
        _ -> []
      end
    end)
  end

  @doc false
  def clear do
    if table_exists?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  @doc false
  def hash(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  @impl true
  def init(opts) do
    ensure_table()
    delay = Keyword.get(opts, :initial_delay_ms, @initial_delay_ms)
    Process.send_after(self(), :warm, delay)
    Process.send_after(self(), :rescan, @rescan_ms)
    {:ok, %{warming: nil}}
  end

  @impl true
  def handle_cast(:warm, state), do: {:noreply, maybe_warm(state)}

  @impl true
  def handle_info(:warm, state), do: {:noreply, maybe_warm(state)}

  def handle_info(:rescan, state) do
    Process.send_after(self(), :rescan, @rescan_ms)
    {:noreply, maybe_warm(state)}
  end

  def handle_info({:warm_result, ref, result}, %{warming: %{ref: ref, monitor: mref}} = state) do
    Process.demonitor(mref, [:flush])

    case result do
      {:ok, 0} ->
        :ok

      {:ok, n} ->
        Logger.info("[discovery] memoised #{n} chunk embedding(s); #{size()} total")

      {:error, :model_unavailable} ->
        Process.send_after(self(), :warm, @warm_retry_ms)

      {:error, reason} ->
        Logger.debug(
          "[discovery] warm pass stopped: #{inspect(reason)}; retrying in #{@warm_retry_ms}ms"
        )

        Process.send_after(self(), :warm, @warm_retry_ms)
    end

    {:noreply, %{state | warming: nil}}
  end

  def handle_info({:DOWN, mref, :process, _pid, reason}, %{warming: %{monitor: mref}} = state) do
    if reason != :normal do
      Logger.debug("[discovery] warm pass died: #{inspect(reason)}")
      Process.send_after(self(), :warm, @warm_retry_ms)
    end

    {:noreply, %{state | warming: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp maybe_warm(%{warming: nil} = state) do
    parent = self()
    ref = make_ref()

    {_pid, mref} =
      spawn_monitor(fn ->
        result = safe(fn -> warm_now() end)
        send(parent, {:warm_result, ref, result})
      end)

    %{state | warming: %{ref: ref, monitor: mref}}
  end

  defp maybe_warm(state), do: state

  defp ensure_table do
    unless table_exists?() do
      try do
        :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp table_exists?, do: :ets.whereis(@table) != :undefined

  defp lookup(h) do
    if table_exists?() do
      case :ets.lookup(@table, h) do
        [{_, vec}] -> vec
        _ -> nil
      end
    end
  end

  defp dot(a, b) do
    Enum.zip_reduce(a, b, 0.0, fn x, y, acc -> acc + x * y end)
  end

  defp safe(fun) do
    fun.()
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end
end
