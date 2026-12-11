# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Hooks do
  @moduledoc """
  This module is the hook point that forwards audit events to the governance and audit
  subsystems. audited_act/1 passes each payload to the override guard and to the audit docket,
  while override/1 does the same but skips the docket when the act was issued by a committee.
  committee_act?/1 makes that decision by checking whether the authority field, read from an
  atom or string key, starts with the prefix auditor: or auditor-test:. Each downstream call
  is wrapped so that a raised error or exit is logged as a warning rather than propagated to
  the caller.
  - audited_act/1: forwards the payload to the override guard and the docket
  - override/1: forwards to the override guard, and to the docket unless the act is from a
    committee
  - committee_act?/1: returns true when the authority value has an auditor prefix
  """

  require Logger

  @spec audited_act(map()) :: :ok
  def audited_act(payload) when is_map(payload) do
    safely(fn -> Crane.Governance.OverrideGuard.note_override(payload) end, "override_guard")
    safely(fn -> Crane.Auditor.Docket.note(payload) end, "docket")
    :ok
  end

  @spec override(map()) :: :ok
  def override(payload) when is_map(payload) do
    safely(fn -> Crane.Governance.OverrideGuard.note_override(payload) end, "override_guard")

    if not committee_act?(payload),
      do: safely(fn -> Crane.Auditor.Docket.note(payload) end, "docket")

    :ok
  end

  @spec committee_act?(map()) :: boolean()
  def committee_act?(payload) when is_map(payload) do
    case Map.get(payload, :authority) || Map.get(payload, "authority") do
      a when is_binary(a) -> String.starts_with?(a, ["auditor:", "auditor-test:"])
      _ -> false
    end
  end

  def committee_act?(_), do: false

  defp safely(fun, who) do
    fun.()
  rescue
    e -> Logger.warning("[auditor] hook to #{who} failed: #{Exception.message(e)}")
  catch
    :exit, reason -> Logger.warning("[auditor] hook to #{who} exited: #{inspect(reason)}")
  end
end
