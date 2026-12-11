# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.BinaryDetach do
  @moduledoc """
  Detaches binaries from the larger binaries they reference, so a small term does not keep a
  large parent binary in memory. A binary is copied when the bytes it references exceed its
  own size by more than a fixed slack of 1024 bytes. The module also walks arbitrary terms and
  applies this copy to every binary inside lists, maps (keys and values), and tuples. Structs
  are returned unchanged and are not traversed.
  - binary/1 copies a single binary when its referenced size is more than 1024 bytes larger
    than its own size.
  - deep/1 recursively detaches binaries inside lists, maps, and tuples and returns the
    rebuilt term.
  - deep/1 returns structs and other non-container terms unchanged.
  """
  @slack 1024

  @spec binary(binary()) :: binary()
  def binary(bin) when is_binary(bin) do
    if :binary.referenced_byte_size(bin) > byte_size(bin) + @slack,
      do: :binary.copy(bin),
      else: bin
  end

  @spec deep(term()) :: term()
  def deep(bin) when is_binary(bin), do: binary(bin)
  def deep(list) when is_list(list), do: deep_list(list)
  def deep(%_{} = struct), do: struct
  def deep(map) when is_map(map), do: Map.new(map, fn {k, v} -> {deep(k), deep(v)} end)

  def deep(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> deep_list() |> List.to_tuple()

  def deep(other), do: other
  defp deep_list([h | t]) when is_list(t), do: [deep(h) | deep_list(t)]
  defp deep_list([h | t]), do: [deep(h) | deep(t)]
  defp deep_list([]), do: []
end
