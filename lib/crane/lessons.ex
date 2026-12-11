# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Lessons do
  @moduledoc """
  The switch for crane's lesson memory.

  When on, a lesson is extracted from each finished job (`Crane.ContextWorker`) and the most
  relevant stored lessons are shown to later jobs (`Crane.Jobs.LlmReact`). When off, neither
  happens: no extraction, no retrieval, no model call on their behalf; lessons already stored
  are kept and are used again once the switch is turned back on.

  Configured by `CRANE_MEMORY_LESSONS=on|off` (application env `:memory_lessons`, default on).
  """

  @doc "True unless lesson memory has been switched off."
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:crane, :memory_lessons, true) != false
end
