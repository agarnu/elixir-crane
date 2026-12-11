# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tool do
  @moduledoc """
  Defines the behaviour that each tool module implements: describe/0 for its name,
  description, parameters and discovery metadata, and execute/1 for running it. Optional
  callbacks are manifest/0, repeat_key/1 and normalize_params/1. The module also holds the
  reference text for the optional describe/0 keys that discovery reads, returned by
  moduledoc_capabilities/0.

  - describe/0: name, description and params, plus optional capabilities, neighborhood,
    examples and interface
  - execute/1: returns {:ok, term} or an error tuple
  - manifest/0: optional, declares what the tool touches
  - normalize_params/1: optional, returns normalized params or an error
  - repeat_key/1: optional callback that takes the call params
  """

  @callback describe() :: %{
              optional(:capabilities) => [String.t()],
              optional(:neighborhood) => [String.t()],
              optional(:examples) => [String.t()],
              optional(:interface) => %{
                optional(:needs) => term(),
                optional(:gives) => [String.t()]
              },
              name: String.t(),
              description: String.t(),
              params: [
                %{
                  name: String.t(),
                  type: String.t(),
                  required: boolean(),
                  description: String.t(),
                  default: term() | nil
                }
              ]
            }

  @callback execute(map()) :: {:ok, term()} | {:error, atom(), term()} | {:error, term()}

  @callback manifest() :: Crane.Tool.Manifest.t()

  @callback repeat_key(map()) :: term()

  @callback normalize_params(map()) :: {:ok, map()} | {:error, atom(), term()}

  @optional_callbacks manifest: 0, repeat_key: 1, normalize_params: 1

  @moduledoc_capabilities """
  ## `capabilities` in `describe/0` — what the tool is ABOUT

  `describe/0` may carry `capabilities: ["file-reading", ...]`: short
  kebab-case phrases naming what the tool does, in the caller's terms rather
  than the implementation's. This is the discovery-side twin of `manifest/0`:
  reach declares what a tool *touches*, capabilities declare what it is
  *for*, both beside the code. `Crane.ExpertiseDirectoryServer` unions them
  into the tool-actor's directory entry, and `Crane.Discovery` searches them
  lexically and semantically, so a natural-language ask ("open that file")
  can find `file_read` without anyone maintaining a synonym list. The
  discovery audit test requires every registered tool to declare at least
  one, from `describe/0` or its soul.md — a tool nobody can find is not
  onboarded.

  ## `neighborhood` in `describe/0` — what the tool is USED WITH

  `describe/0` may also carry `neighborhood: ["file_write", ...]`: the
  tools this one works beside. It is the declared twin of the organic bonds
  the directory grows from repeated interaction, and `Crane.Discovery.Corpus`
  unions the two at read time (nothing is written back into a soul). Its one
  consumer today is `Crane.Discovery.mandate_neighbors/3`: a tool a channel
  can reach only by mandate is pointed at wherever a neighbour of it is
  already in front of the caller — the planning catalog and
  `find_capability`'s answers — because a mandate route nobody can see is
  not a route. Declare it only for a real working relation; every declared
  edge costs a line in some prompt.

  ## `examples` in `describe/0` — what the tool is ASKED FOR

  `describe/0` may carry `examples: ["add up these three numbers", ...]`:
  a few requests the tool answers, in a requester's words — concrete where
  `capabilities` are abstract. `Crane.Discovery.Corpus` embeds each as its
  own chunk, so a concrete ask ("what is 12% of 340") meets query-shaped
  text instead of an abstract class ("arithmetic") the embedding model may
  not connect it to. Write requests the tool really serves, varied in verb,
  and not the one phrasing you are testing with — an example that only
  repeats a known query proves nothing about the next one. Actors declare
  the same in soul frontmatter (`examples:`).
  Discovery only: never rendered in the planning catalog, never an
  electorate input.

  ## `interface` in `describe/0` — what the tool NEEDS and GIVES

  `describe/0` may carry `interface: %{needs: %{"file" => 2}, gives: ["text"]}`:
  the inputs a caller must supply and what comes out. `Crane.Discovery.Fit`
  renders it on every candidate line and, when the caller says what it has
  (`find_capability(have: "1 file")`), ranks an entry it cannot feed below
  the rest. Unknown when absent — not "needs nothing" (`needs: %{}` is that).
  Actors declare `needs:`/`gives:` in soul frontmatter.
  """
  @doc false
  def moduledoc_capabilities, do: @moduledoc_capabilities
end
