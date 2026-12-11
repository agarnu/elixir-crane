# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Mix.Tasks.Crane.Switches.Doc do
  @moduledoc """
  Writes `docs/SWITCHES.md` from the switch table in `Crane.Switches`.

      mix crane.switches.doc            # write docs/SWITCHES.md
      mix crane.switches.doc --stdout   # print it instead
  """
  @shortdoc "Generates docs/SWITCHES.md from Crane.Switches"

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("compile")
    text = Crane.Switches.markdown()

    if "--stdout" in args do
      IO.write(text)
    else
      File.mkdir_p!("docs")
      File.write!("docs/SWITCHES.md", text)
      Mix.shell().info("wrote docs/SWITCHES.md (#{length(Crane.Switches.all())} switches)")
    end
  end
end
