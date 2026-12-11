# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Protected do
  @moduledoc """
  Defines the protected principals and channels that governance actions must never cut off,
  such as the operator's own channel. A fixed floor of principal and channel names is always
  included, and the application config keys protected_principals and protected_channels can
  add more. The module answers membership checks for principals, channels, and attribute maps
  that carry a channel. When an action aimed at a protected principal or channel is refused,
  it records the refusal to the governance event stream and the audit log, logs a warning, and
  returns a protected error tuple. Failures while recording a refusal are logged and do not
  raise.
  - principals/0 and channels/0: effective lists, the floor plus configured entries.
  - floor/0: the built-in lists only.
  - principal?/1, channel?/1, attrs?/1: membership checks; non-binary input returns false.
  - refuse/4: records and logs a refusal, then returns the protected error tuple.
  - stream/0: the event stream name, governance:protected.
  """

  require Logger

  @principals ["operator"]
  @channels ["engineer", "operator", "telegram", "telegram_operator"]

  @stream "governance:protected"

  @spec principals() :: [String.t()]
  def principals, do: Enum.uniq(@principals ++ configured(:protected_principals))

  @spec channels() :: [String.t()]
  def channels, do: Enum.uniq(@channels ++ configured(:protected_channels))

  @spec floor() :: %{principals: [String.t()], channels: [String.t()]}
  def floor, do: %{principals: @principals, channels: @channels}

  @spec principal?(term()) :: boolean()
  def principal?(principal) when is_binary(principal), do: principal in principals()
  def principal?(_), do: false

  @spec channel?(term()) :: boolean()
  def channel?(channel) when is_binary(channel), do: channel in channels()
  def channel?(_), do: false

  @spec attrs?(term()) :: boolean()
  def attrs?(attrs) when is_map(attrs) do
    channel?(Map.get(attrs, :channel) || Map.get(attrs, "channel"))
  end

  def attrs?(_), do: false

  @spec refuse(atom(), term(), map(), keyword()) :: {:error, {:protected, atom(), term()}}
  def refuse(act, subject, ctx \\ %{}, opts \\ []) when is_atom(act) and is_map(ctx) do
    payload =
      ctx
      |> Map.merge(%{act: act, subject: subject})
      |> Crane.JsonSafe.sanitize()

    emit(Keyword.get(opts, :emitter, &Crane.EventLog.append/3), payload)

    Logger.warning(
      "[protected] REFUSED #{act} aimed at #{inspect(subject)} — protected principal/channel " <>
        "(nothing in the audit/governance stack may cut off the operator's own channel). " <>
        "Context: #{inspect(Map.drop(payload, ["act", "subject", :act, :subject]))}"
    )

    {:error, {:protected, act, subject}}
  end

  defp emit(emitter, payload) when is_function(emitter, 3) do
    emitter.(@stream, "protected_refusal", payload)
    Crane.Audit.log("governance", "protected_refusal", payload)
    :ok
  rescue
    e -> Logger.warning("[protected] refusal record failed: #{Exception.message(e)}")
  end

  defp emit(_emitter, _payload), do: :ok

  def stream, do: @stream

  defp configured(key) do
    :crane
    |> Application.get_env(key, [])
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
  end
end
