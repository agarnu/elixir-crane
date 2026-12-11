# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.VerificationMeans do
  @moduledoc """
  Reports whether each verification channel can reach at least one verification tool. It
  covers the nil channel plus every gated channel listed by the expertise directory, and asks
  the verification gate for each channel's means. Channels that cannot verify are reported
  with the tools their allowlist denies, sorted by channel name, and can be rendered as a
  summary string.
  - report/0 maps each channel to its available or insufficient status.
  - insufficient/0 lists the channels that cannot verify, with their denied tools.
  - summary/0 renders the insufficient channels as readable text.
  """

  alias Crane.ExpertiseDirectoryServer
  alias Crane.Jobs.VerificationGate

  @type channel_status :: :available | {:insufficient, [String.t()]}

  @spec report() :: %{(String.t() | nil) => channel_status()}
  def report do
    [nil | ExpertiseDirectoryServer.gated_channels()]
    |> Map.new(fn channel -> {channel, VerificationGate.means(channel, %{})} end)
  end

  @spec insufficient() :: [{String.t() | nil, [String.t()]}]
  def insufficient do
    report()
    |> Enum.flat_map(fn
      {channel, {:insufficient, denied}} -> [{channel, denied}]
      {_channel, :available} -> []
    end)
    |> Enum.sort_by(fn {channel, _} -> to_string(channel) end)
  end

  @spec summary() :: String.t()
  def summary do
    case insufficient() do
      [] ->
        "Verification means: every channel can reach at least one verification tool."

      list ->
        lines =
          Enum.map(list, fn {channel, denied} ->
            "Channel #{inspect(channel)}: cannot verify — #{Enum.join(denied, "/")} denied by allowlist."
          end)

        Enum.join(["Verification means insufficient:" | lines], "\n")
    end
  end
end
