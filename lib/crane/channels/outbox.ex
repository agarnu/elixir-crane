# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.Outbox do
  @moduledoc """
  A durable message outbox per principal (`"operator"`, `"engineer"`).

  The system pushes a message for a principal; the principal reads the
  un-acknowledged messages over HTTP (`GET /channel/<principal>/outbox`) and
  acknowledges them (`POST /channel/<principal>/outbox/ack`). One process runs
  per principal, each owning one JSON file.

  ## Configuration

    * `:outbox_dir` — directory holding `<principal>.json` (default
      `/data/outbox`). Writes are atomic (temporary file, then rename).
    * `:outbox_max_messages` — bound on the messages kept per principal,
      acknowledged and not (default 500). When a push exceeds it, the oldest
      acknowledged messages are dropped first. An un-acknowledged message is
      never dropped: if only un-acknowledged messages remain over the bound,
      all are kept and an error is logged.

  A message's `text` is clipped at 8000 characters; a clipped text ends
  with `" [truncated]"`. A file that cannot be parsed at start is moved aside
  to `<file>.unreadable-<unix time>` and the outbox starts empty, with an
  error logged.
  """

  use GenServer
  require Logger

  alias Crane.Principals

  @default_dir "/data/outbox"
  @default_max 500
  @text_max 8_000
  @truncated " [truncated]"
  @known_keys ~w(id principal text source kind initiative_id conversation_id context generated_at acked_at)

  @doc "Child spec for one principal's outbox; pass `principal:` (and optionally `name:`, `path:`, `max:`)."
  def child_spec(opts) do
    principal = Keyword.fetch!(opts, :principal)

    %{
      id: {__MODULE__, principal},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  @doc "Starts the outbox for `opts[:principal]`."
  def start_link(opts) do
    principal = Keyword.fetch!(opts, :principal)
    name = Keyword.get(opts, :name, server(principal))
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The registered process name of a principal's outbox."
  @spec server(String.t()) :: atom()
  def server("engineer"), do: Crane.Channels.EngineerOutbox
  def server("operator"), do: Crane.Channels.Outbox.Operator

  @doc "The file a principal's outbox is kept in."
  @spec path_for(String.t()) :: String.t()
  def path_for(principal),
    do: Path.join(Application.get_env(:crane, :outbox_dir, @default_dir), "#{principal}.json")

  @doc "Queues a message (`text` required; `source`, `kind`, `initiative_id`, `conversation_id`, `context` optional)."
  @spec push(String.t() | GenServer.server(), map()) :: :ok | {:error, term()}
  def push(principal_or_server, message) when is_map(message) do
    call(principal_or_server, {:push, message})
  end

  @doc "Un-acknowledged messages, oldest first."
  @spec pending(String.t() | GenServer.server()) :: [map()]
  def pending(principal_or_server) do
    case call(principal_or_server, :pending) do
      list when is_list(list) -> list
      {:error, _} -> []
    end
  end

  @doc "Every kept message, acknowledged or not, oldest first."
  @spec all(String.t() | GenServer.server()) :: [map()]
  def all(principal_or_server) do
    case call(principal_or_server, :all) do
      list when is_list(list) -> list
      {:error, _} -> []
    end
  end

  @doc "Acknowledges one message by id."
  @spec ack(String.t() | GenServer.server(), String.t()) :: :ok | {:error, :not_found | term()}
  def ack(principal_or_server, id), do: call(principal_or_server, {:ack, to_string(id)})

  @doc "Acknowledges every pending message."
  @spec ack_all(String.t() | GenServer.server()) :: :ok | {:error, term()}
  def ack_all(principal_or_server), do: call(principal_or_server, :ack_all)

  @doc "Count of un-acknowledged messages."
  @spec count(String.t() | GenServer.server()) :: non_neg_integer()
  def count(principal_or_server), do: length(pending(principal_or_server))

  defp call(principal, msg) when is_binary(principal) do
    if principal in Principals.all(),
      do: call(server(principal), msg),
      else: {:error, {:unknown_principal, principal}}
  end

  defp call(server, msg) do
    GenServer.call(server, msg)
  catch
    :exit, reason ->
      Logger.error("[outbox] #{inspect(server)} unavailable: #{inspect(reason, limit: 10)}")
      {:error, {:unavailable, server}}
  end

  @impl true
  def init(opts) do
    principal = Keyword.fetch!(opts, :principal)
    path = Keyword.get(opts, :path, path_for(principal))

    max =
      Keyword.get(opts, :max, Application.get_env(:crane, :outbox_max_messages, @default_max))

    _ = File.mkdir_p(Path.dirname(path))
    messages = load(path)

    Logger.info(
      "[outbox] #{principal}: #{Enum.count(messages, &is_nil(&1.acked_at))} pending, path #{path}"
    )

    {:ok, %{principal: principal, path: path, max: max, messages: messages}}
  end

  @impl true
  def handle_call({:push, message}, _from, state) do
    entry = build(state.principal, message)
    messages = bound(state.messages ++ [entry], state)
    state = %{state | messages: messages}
    persist(state)

    Logger.info(
      "[outbox] #{state.principal}: queued #{entry.id}" <>
        if(entry.initiative_id, do: " (initiative: #{entry.initiative_id})", else: "")
    )

    {:reply, :ok, state}
  end

  def handle_call(:pending, _from, state),
    do: {:reply, Enum.filter(state.messages, &is_nil(&1.acked_at)), state}

  def handle_call(:all, _from, state), do: {:reply, state.messages, state}

  def handle_call({:ack, id}, _from, state) do
    if Enum.any?(state.messages, &(&1.id == id)) do
      now = now()

      messages =
        Enum.map(state.messages, fn
          %{id: ^id, acked_at: nil} = m -> %{m | acked_at: now}
          m -> m
        end)

      state = %{state | messages: messages}
      persist(state)
      {:reply, :ok, state}
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call(:ack_all, _from, state) do
    now = now()

    state = %{
      state
      | messages: Enum.map(state.messages, &if(is_nil(&1.acked_at), do: %{&1 | acked_at: now}, else: &1))
    }

    persist(state)
    {:reply, :ok, state}
  end

  defp build(principal, message) do
    get = fn key -> Map.get(message, key, Map.get(message, Atom.to_string(key))) end

    extra =
      message
      |> Enum.reject(fn {k, _} -> to_string(k) in @known_keys end)
      |> Map.new(fn {k, v} -> {to_string(k), v} end)

    context =
      case get.(:context) do
        %{} = c -> Map.merge(extra, Map.new(c, fn {k, v} -> {to_string(k), v} end))
        _ -> extra
      end

    %{
      id: new_id(),
      principal: principal,
      text: clip(to_string(get.(:text) || "")),
      source: string_or_nil(get.(:source)),
      kind: string_or_nil(get.(:kind)),
      initiative_id: string_or_nil(get.(:initiative_id)),
      conversation_id: string_or_nil(get.(:conversation_id)),
      context: Crane.JsonSafe.sanitize(context),
      generated_at: now(),
      acked_at: nil
    }
  end

  defp bound(messages, %{max: max, principal: principal}) when length(messages) > max do
    excess = length(messages) - max

    {kept, _dropped} =
      Enum.reduce(messages, {[], 0}, fn m, {acc, dropped} ->
        if dropped < excess and not is_nil(m.acked_at),
          do: {acc, dropped + 1},
          else: {[m | acc], dropped}
      end)

    kept = Enum.reverse(kept)

    if length(kept) > max do
      Logger.error(
        "[outbox] #{principal}: #{length(kept)} messages kept over the bound of #{max}; " <>
          "they are un-acknowledged and none was dropped"
      )
    end

    kept
  end

  defp bound(messages, _state), do: messages

  defp clip(text), do: clip(text, @text_max)

  @doc false
  @spec clip(String.t(), pos_integer()) :: String.t()
  def clip(text, limit) when is_binary(text) and is_integer(limit) and limit > 0 do
    if String.length(text) > limit,
      do: String.slice(text, 0, max(limit - String.length(@truncated), 0)) <> @truncated,
      else: text
  end

  defp string_or_nil(nil), do: nil
  defp string_or_nil(v) when is_binary(v), do: v
  defp string_or_nil(v), do: to_string(v)

  defp new_id do
    "ob-" <>
      Integer.to_string(System.os_time(:microsecond), 36) <>
      "-" <> Integer.to_string(System.unique_integer([:positive, :monotonic]), 36)
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp load(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, %{"messages" => list}} when is_list(list) <- Jason.decode(raw) do
      list |> Enum.filter(&is_map/1) |> Enum.map(&from_json/1)
    else
      {:error, :enoent} ->
        []

      other ->
        aside = path <> ".unreadable-#{System.os_time(:second)}"
        _ = File.rename(path, aside)

        Logger.error(
          "[outbox] could not read #{path} (#{inspect(other, limit: 5)}); moved aside to #{aside}, starting empty"
        )

        []
    end
  end

  defp from_json(m) do
    %{
      id: to_string(m["id"]),
      principal: m["principal"],
      text: to_string(m["text"] || ""),
      source: m["source"],
      kind: m["kind"],
      initiative_id: m["initiative_id"],
      conversation_id: m["conversation_id"],
      context: if(is_map(m["context"]), do: m["context"], else: %{}),
      generated_at: m["generated_at"],
      acked_at: m["acked_at"]
    }
  end

  defp persist(%{path: path, messages: messages, principal: principal}) do
    data = %{"version" => 1, "principal" => principal, "messages" => messages}

    case Jason.encode(data, pretty: true) do
      {:ok, json} ->
        tmp = path <> ".tmp.#{System.unique_integer([:positive])}"

        try do
          File.write!(tmp, json <> "\n")
          File.rename!(tmp, path)
        rescue
          e ->
            File.rm(tmp)
            Logger.error("[outbox] #{principal}: persist failed: #{Exception.message(e)}")
        end

      {:error, reason} ->
        Logger.error("[outbox] #{principal}: JSON encode failed: #{inspect(reason)}")
    end
  end
end
