# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Naming.Actors do
  @moduledoc """
  Helper for naming actors in crane. It builds the list of candidate actor identifiers from
  the expertise directory, optionally narrowed by a caller-supplied predicate over directory
  entries. If the lookup raises an error or exits, the failure is recorded through the
  fail-soft recorder and an empty list is returned instead of crashing the caller. It also
  produces a naming hint for a given actor id by passing those candidates to the shared naming
  module with the kind set to actor.
  - candidates/1: returns actor ids from the directory, filtered by an optional predicate
  - hint/2: returns a naming hint for an actor id, consuming a :filter option and forwarding
    remaining options to the shared naming hint
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS

  @spec candidates((map() -> boolean()) | nil) :: [String.t()]
  def candidates(filter \\ nil) do
    EDS.list_actors()
    |> Enum.filter(fn e -> is_nil(filter) or filter.(e) end)
    |> Enum.map(& &1.id)
  rescue
    e ->
      Crane.FailSoft.record("actors.candidates", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("actors.candidates", {:exit, reason})
      []
  end

  @spec hint(String.t(), keyword()) :: String.t()
  def hint(actor_id, opts \\ []) when is_binary(actor_id) do
    {filter, opts} = Keyword.pop(opts, :filter)
    Crane.Naming.hint(actor_id, candidates(filter), Keyword.merge([kind: :actor], opts))
  end
end
