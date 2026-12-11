# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Introspectable do
  @moduledoc """
  Defines a behaviour for modules that expose a self-description for introspection. A module
  that uses it must supply a :name and a :summary, and may supply :via (default :status), the
  zero-arity function it calls to gather its state. The generated introspect_subject/0 returns
  those values as a map, and introspect/0 calls the via function and normalizes its result
  with as_map/1. Normalization turns structs into plain maps, keeps other maps as they are,
  wraps lists with a count and their entries, and wraps any other value under a value key. The
  generated introspect/0 can be overridden.
  - use options: :name and :summary (required), :via (default :status)
  - introspect_subject/0: returns a map with name, summary, and via
  - introspect/0: calls the via function and normalizes the result
  - as_map/1: normalizes a term into a map
  """

  @type subject :: %{name: String.t(), summary: String.t(), via: atom() | nil}

  @callback introspect_subject() :: subject()

  @callback introspect() :: map()

  defmacro __using__(opts) do
    name = Keyword.fetch!(opts, :name)
    summary = Keyword.fetch!(opts, :summary)
    via = Keyword.get(opts, :via, :status)

    quote do
      @behaviour Crane.Introspectable

      @impl Crane.Introspectable
      def introspect_subject,
        do: %{name: unquote(name), summary: unquote(summary), via: unquote(via)}

      @impl Crane.Introspectable
      def introspect,
        do: __MODULE__ |> apply(unquote(via), []) |> Crane.Introspectable.as_map()

      defoverridable introspect: 0
    end
  end

  @spec as_map(term()) :: map()
  def as_map(%_{} = struct), do: struct |> Map.from_struct() |> as_map()
  def as_map(map) when is_map(map), do: map
  def as_map(list) when is_list(list), do: %{count: length(list), entries: list}
  def as_map(other), do: %{value: other}
end
