# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.BillingAlert do
  @moduledoc """
  Raises an operator alert when a model vendor refuses calls for lack of credit. observe/6
  records each refusal as a vendor_billing_exhausted event on the vendor stream, remembers the
  most recent refusal per profile, and opens a high-priority pending item on the address board
  unless one with the same source id is already pending. Failures in the alert path are logged
  and returned as error tuples rather than raised. degraded_reasons/1 reports profiles whose
  refusal falls within the recent window, and reset/0 clears the remembered state.
  - observe/6 records a refusal and returns :off, {:alerted, id}, :duplicate, or {:error,
    reason}
  - degraded_reasons/1 lists billing exhaustion seen within the recent window
  - last/0 returns the most recent refusal per profile
  - Config :mode (default :on; :off disables) and :recent_ms (default one hour)
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.EventLog

  @stream "vendor"
  @event "vendor_billing_exhausted"
  @default_recent_ms 60 * 60 * 1000
  @term {__MODULE__, :last}

  @spec source_id(atom() | String.t()) :: String.t()
  def source_id(profile), do: "vendor-billing:#{profile}"

  @spec observe(
          atom() | String.t(),
          String.t(),
          String.t() | nil,
          integer() | nil,
          map(),
          keyword()
        ) ::
          :off | {:alerted, String.t()} | :duplicate | {:error, term()}
  def observe(profile, model, job_id, status, failure, opts \\ []) do
    mode = Keyword.get(opts, :mode, mode())

    if mode == :off do
      :off
    else
      now_ms = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
      remember(profile, model, failure, now_ms)

      append = Keyword.get(opts, :append, &EventLog.append/3)

      append.(@stream, @event, %{
        profile: to_string(profile),
        model: model,
        job_id: job_id,
        status: status,
        required: failure[:required],
        available: failure[:available],
        currency: failure[:currency],
        message: failure[:message]
      })

      attrs = board_attrs(profile, model, failure)
      pending = Keyword.get(opts, :board_pending, &AddressBoard.all_pending/0)
      create = Keyword.get(opts, :board_create, &AddressBoard.create/1)

      if Enum.any?(pending.(), &(Map.get(&1, "source_id") == attrs["source_id"])) do
        :duplicate
      else
        case create.(attrs) do
          {:ok, item} ->
            Logger.warning(
              "[billing_alert] #{profile}: account out of credits (#{failure[:message]}) -> #{item["id"]}"
            )

            {:alerted, item["id"]}

          {:error, reason} ->
            Logger.warning("[billing_alert] #{profile}: board create failed: #{inspect(reason)}")
            {:error, reason}
        end
      end
    end
  rescue
    e ->
      Logger.warning("[billing_alert] #{profile}: alert failed: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[billing_alert] #{profile}: alert exited: #{inspect(reason)}")
      {:error, {:exit, reason}}
  end

  @spec board_attrs(atom() | String.t(), String.t(), map()) :: map()
  def board_attrs(profile, model, failure) do
    balance =
      case {failure[:available], failure[:currency]} do
        {nil, _} -> "balance not stated"
        {v, nil} -> "balance #{fmt(v)}"
        {v, cur} -> "balance #{fmt(v)} #{cur}"
      end

    %{
      "title" => "[vendor] #{profile} account out of credits (#{balance})",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "high",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "system:vendor_billing_alert",
      "source_id" => source_id(profile),
      "context" =>
        "The #{profile} vendor refused a call for lack of credit (HTTP #{failure[:status]}, " <>
          "#{failure[:code] || failure[:type] || "billing"}): #{failure[:message] || "no message"}. " <>
          "First seen on #{model}. Every call priced above the remaining balance now fails and its " <>
          "job halts llm_unavailable; cheaper calls may still go through, so the vendor does not look " <>
          "down. Each refusal is a `vendor_billing_exhausted` event on the `vendor` stream (profile, " <>
          "model, required, available).",
      "next_step" =>
        "Tell the operator the #{profile} account needs more credit (only the account holder can end this outage). " <>
          "Close this item once a call on the profile succeeds again; a later refusal opens a new one.",
      "tags" => ["crane", "vendor", "billing", to_string(profile)]
    }
  end

  @spec degraded_reasons(integer()) :: [String.t()]
  def degraded_reasons(now_ms \\ System.system_time(:millisecond)) do
    for {profile, %{at_ms: at, available: avail, currency: cur}} <-
          :persistent_term.get(@term, %{}),
        now_ms - at < recent_ms() do
      "vendor billing exhausted: #{profile} at #{iso(at)} (available #{if(avail, do: fmt(avail), else: "?")}#{if(cur, do: " " <> cur, else: "")})"
    end
    |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("billing_alert.degraded_reasons", e)
      []
  end

  @spec last() :: %{optional(String.t()) => map()}
  def last, do: :persistent_term.get(@term, %{})

  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@term)
    :ok
  end

  @spec enabled?() :: boolean()
  def enabled?, do: mode() != :off

  defp remember(profile, model, failure, now_ms) do
    last = :persistent_term.get(@term, %{})

    :persistent_term.put(
      @term,
      Map.put(last, to_string(profile), %{
        at_ms: now_ms,
        model: model,
        available: failure[:available],
        required: failure[:required],
        currency: failure[:currency]
      })
    )
  end

  defp recent_ms do
    case Application.get_env(:crane, __MODULE__, [])
         |> Keyword.get(:recent_ms, @default_recent_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_recent_ms
    end
  end

  defp mode, do: Application.get_env(:crane, __MODULE__, []) |> Keyword.get(:mode, :on)

  defp fmt(v) when is_number(v), do: :erlang.float_to_binary(v * 1.0, decimals: 4)
  defp fmt(v), do: inspect(v)

  defp iso(ms) when is_integer(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  rescue
    _ -> inspect(ms)
  end
end
