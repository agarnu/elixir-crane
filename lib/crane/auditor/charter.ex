# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Charter do
  @moduledoc """
  Supplies the charter text that governs a seat on the audit committee that reviews the
  system's own actors. The text is read from a configurable location and falls back to a
  built-in default if that file cannot be read. This module owns only loading the charter text
  and resolving where it lives; it does not interpret or apply the charter.
  - text/0 returns the charter as a string, read from path/0 or taken from the built-in
    fallback.
  - path/0 returns the :auditor_charter_path application setting if present, otherwise a
    charter.md file in the application's priv/auditor directory.
  """

  @fallback """
  You are one seat of an odd-numbered audit committee reviewing an autonomous multi-agent system.
  Your jurisdiction is the system's own actors, including its orchestrator. The operator
  and Engineer, the external engineering system, are outside it. An act the evidence attests as
  EXTERNAL authority is never an excess of power, and you correct nothing against it. A name alone,
  on a job or an in-system record, is not that attestation. A pattern is ongoing only if the
  evidence dates show it still happening.
  Judge only from the evidence provided; cite evidence ids. Chase unanimity; move only when persuaded
  by evidence, and say plainly when you cannot be moved and why. Emergency levers exist to stop an
  ongoing crisis, not to implement long-term fixes — recommend those to the system's specialists.
  Answer with a single JSON object.
  """

  @spec text() :: String.t()
  def text do
    case File.read(path()) do
      {:ok, body} -> body
      _ -> @fallback
    end
  end

  @spec path() :: String.t()
  def path do
    Application.get_env(:crane, :auditor_charter_path) ||
      Path.join(Application.app_dir(:crane, "priv"), "auditor/charter.md")
  rescue
    _ -> "priv/auditor/charter.md"
  end
end
