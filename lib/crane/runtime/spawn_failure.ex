# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Runtime.SpawnFailure do
  @moduledoc """
  Recognizes failures in which the operating system refuses to create another process,
  identified by the errno values eagain, emfile, enfile, enomem, and system_limit. It defines
  a marker string for these failures, extracts the errno reason from several exception and
  tuple shapes, and builds an execution error whose text says the cause is the environment's
  process limit rather than the command, and that retrying will fail until the container is
  restarted.
  - marker/0 returns the marker string "process_spawn_failed"
  - marker?/1 reports whether a binary contains that marker
  - reason_of/1 returns the errno atom for a recognized spawn failure, or nil
  - message/1 builds the explanatory text for an errno atom
  - tool_error/1 returns an {:error, :execution, message} tuple, or nil when the term is not a
    spawn failure
  """

  @marker "process_spawn_failed"
  @errnos [:eagain, :emfile, :enfile, :enomem, :system_limit]

  def marker, do: @marker

  def marker?(s) when is_binary(s), do: String.contains?(s, @marker)
  def marker?(_), do: false

  @spec reason_of(term()) :: atom() | nil
  def reason_of(%ErlangError{original: e}) when e in @errnos, do: e
  def reason_of({%ErlangError{original: e}, _stack}) when e in @errnos, do: e
  def reason_of({:error, e}) when e in @errnos, do: e
  def reason_of(e) when e in @errnos, do: e
  def reason_of(_), do: nil

  @spec message(atom()) :: String.t()
  def message(e) do
    "#{@marker} (#{e}): the container could not create a new process — its " <>
      "pids/threads limit is reached (see `pids` on /health; every `bin/crane rpc` " <>
      "leaks ~4 pids while the container runs without an init process). This is not a " <>
      "fault of the command or its arguments, and retrying will fail the same way " <>
      "until the container is restarted: report it as blocked by the environment."
  end

  @spec tool_error(term()) :: {:error, :execution, String.t()} | nil
  def tool_error(term) do
    case reason_of(term) do
      nil -> nil
      e -> {:error, :execution, message(e)}
    end
  end
end
