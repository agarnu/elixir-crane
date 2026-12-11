# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.EngineerOutbox do
  @moduledoc """
  Outbox channel scoped to the engineer principal. It delegates every operation to the shared
  Crane.Channels.Outbox and supplies the principal name itself, so callers never pass it. The
  module keeps no state of its own; it wraps the generic outbox for queueing, listing,
  acknowledging, and counting messages, and its child_spec and start_link forward to the same
  outbox.

  - push/1 enqueues a message map and always returns :ok
  - pending/0 lists the queued messages for this principal
  - ack/1 acknowledges one message by id, returning {:error, :not_found} on failure
  - ack_all/0 acknowledges all pending messages
  - count/0 returns the number of pending messages
  """

  alias Crane.Channels.Outbox

  @principal "engineer"

  def child_spec(opts), do: Outbox.child_spec(Keyword.put(opts, :principal, @principal))

  def start_link(opts \\ []), do: Outbox.start_link(Keyword.put(opts, :principal, @principal))

  @spec push(map()) :: :ok
  def push(message) when is_map(message) do
    _ = Outbox.push(@principal, message)
    :ok
  end

  @spec pending() :: [map()]
  def pending, do: Outbox.pending(@principal)

  @spec ack(String.t()) :: :ok | {:error, :not_found}
  def ack(id) do
    case Outbox.ack(@principal, id) do
      :ok -> :ok
      _ -> {:error, :not_found}
    end
  end

  @spec ack_all() :: :ok
  def ack_all do
    _ = Outbox.ack_all(@principal)
    :ok
  end

  @spec count() :: non_neg_integer()
  def count, do: Outbox.count(@principal)
end
