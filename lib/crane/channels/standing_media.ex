# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.StandingMedia do
  @moduledoc """
  Delivers standing media files to one allowlisted chat on the messaging channel, gated by an
  on/off mode and an hourly send cap. Destination resolution requires the configured chat ID
  to appear in the environment allowlist and pass the sender allowlist check. Send slots are
  counted per hour in a public ETS table, and a failed send releases its slot. Successful and
  failed deliveries are written to the audit log, and successful ones also go to the event
  log.
  - destination/1: resolves the target chat id or returns an error tuple
  - mode/0 and set_mode/1: read or change the :on or :off delivery mode
  - deliver/3: sends a file with a caption after mode, destination, and cap checks
  - status/0: reports mode, destination, hourly cap, and sends in the current hour
  - init_table/0: creates the counter table if it does not exist
  """

  require Logger

  alias Crane.Audit
  alias Crane.SenderAllowlist

  @channel "telegram"
  @table :crane_standing_media_window
  @default_hourly_cap 20

  @spec destination(atom()) :: {:ok, integer()} | {:error, atom()}
  def destination(chat_id_key \\ :standing_media_chat_id) do
    allowed =
      System.get_env("CRANE_TELEGRAM_ALLOWED_IDS", "")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    case {Application.get_env(:crane, chat_id_key), allowed} do
      {_, []} ->
        {:error, :no_allowlisted_sender}

      {nil, [single]} ->
        {:ok, String.to_integer(single)}

      {nil, _many} ->
        {:error, :ambiguous_destination}

      {configured, allowed} ->
        configured = to_string(configured)

        if configured in allowed and SenderAllowlist.allowed?(@channel, configured) do
          {:ok, String.to_integer(configured)}
        else
          {:error, :destination_not_allowlisted}
        end
    end
  rescue
    _ -> {:error, :bad_destination}
  end

  @spec mode() :: :on | :off
  def mode do
    case Application.get_env(:crane, :standing_media_mode, :on) do
      :off -> :off
      "off" -> :off
      _ -> :on
    end
  end

  @spec set_mode(:on | :off) :: :ok
  def set_mode(new_mode) when new_mode in [:on, :off] do
    previous = mode()

    if new_mode != previous do
      Logger.info("[standing-media] mode #{previous} -> #{new_mode}")
      Audit.log(@channel, "standing_media_mode", %{from: previous, to: new_mode})
    end

    Application.put_env(:crane, :standing_media_mode, new_mode)
  end

  @spec status() :: map()
  def status do
    %{
      mode: mode(),
      destination: format_destination(destination()),
      hourly_cap: hourly_cap(),
      sent_this_hour: window_count()
    }
  end

  @spec deliver(String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, atom() | tuple()}
  def deliver(file_path, caption \\ "", origin \\ %{}) do
    with :on <- mode(),
         {:ok, chat_id} <- destination(),
         :ok <- take_slot() do
      record = %{
        kind: "media",
        origin: "standing-media",
        ref: origin_ref(origin),
        solicits_reply: false
      }

      case send_fn().(chat_id, file_path, chat_id, caption: caption, record: record) do
        {:ok, meta} ->
          Crane.EventLog.append("channel:standing_media", "outbound_media", %{
            basename: Path.basename(file_path),
            source: "standing_media",
            caption: caption
          })

          Audit.log(@channel, "standing_media_sent", %{file: Path.basename(file_path)})

          {:ok, normalize(meta)}

        other ->
          release_slot()
          Audit.log(@channel, "standing_media_failed", %{file: Path.basename(file_path)})
          {:error, {:send_failed, inspect(other) |> String.slice(0, 120)}}
      end
    else
      :off -> {:error, :mode_off}
      {:error, _} = err -> err
    end
  end

  defp take_slot do
    ensure_table()
    key = current_hour()
    cap = hourly_cap()

    if :ets.update_counter(@table, key, {2, 1}, {key, 0}) <= cap do
      prune(key)
      :ok
    else
      :ets.update_counter(@table, key, {2, -1})
      {:error, :hourly_cap_reached}
    end
  end

  defp release_slot do
    ensure_table()
    :ets.update_counter(@table, current_hour(), {2, -1}, {current_hour(), 0})
    :ok
  end

  defp window_count do
    ensure_table()

    case :ets.lookup(@table, current_hour()) do
      [{_, n}] -> n
      [] -> 0
    end
  end

  defp prune(current) do
    :ets.select_delete(@table, [{{:"$1", :_}, [{:<, :"$1", current}], [true]}])
  end

  defp current_hour, do: div(System.system_time(:second), 3600)

  @spec init_table() :: :ok
  def init_table, do: ensure_table()

  defp ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp hourly_cap,
    do: Application.get_env(:crane, :standing_media_hourly_cap, @default_hourly_cap)

  defp send_fn do
    Application.get_env(
      :crane,
      :standing_media_send_fn,
      &Crane.Channels.Telegram.deliver_media/4
    )
  end

  defp origin_ref(%{} = origin) do
    for {k, v} <- origin, v = to_string(v), v != "", into: %{}, do: {to_string(k), v}
  end

  defp origin_ref(_), do: %{}

  defp normalize(%{message_id: id}) when is_integer(id), do: %{message_id: id}
  defp normalize(_), do: %{message_id: nil}

  defp format_destination({:ok, chat_id}), do: %{ok: true, chat_id: chat_id}
  defp format_destination({:error, reason}), do: %{ok: false, error: to_string(reason)}
end
