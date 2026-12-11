# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Principals do
  @moduledoc """
  The people (or outside agents) the system answers to, and which of them is
  told about, and decides, what is waiting on a person.

  There are two principals:

    * `"operator"` — the person who owns the install. Always present.
    * `"engineer"` — an optional external engineering agent with its own
      authenticated HTTP channel. Present only when the engineer channel is
      enabled (`CRANE_ENGINEER_ENABLED=true`, read into the
      `:engineer_channel_enabled` application setting).

  `responsible/0` is the one place that answers "who is told, or who decides,
  where the code would otherwise name a party": the engineer when its channel
  is enabled, the operator otherwise. A missing or unreadable setting counts
  as "not enabled", so the operator is never left out.
  """

  @operator "operator"
  @engineer "engineer"

  @doc "The operator principal's id."
  @spec operator() :: String.t()
  def operator, do: @operator

  @doc "The engineer principal's id."
  @spec engineer() :: String.t()
  def engineer, do: @engineer

  @doc "Every principal id that can hold an outbox."
  @spec all() :: [String.t()]
  def all, do: [@operator, @engineer]

  @doc "True only when the engineer channel is explicitly enabled."
  @spec engineer_enabled?() :: boolean()
  def engineer_enabled?, do: Application.get_env(:crane, :engineer_channel_enabled, false) == true

  @doc "The principal who is told and decides by default: the engineer when enabled, else the operator."
  @spec responsible() :: String.t()
  def responsible, do: if(engineer_enabled?(), do: @engineer, else: @operator)
end
