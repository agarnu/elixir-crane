# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SelfModel do
  @moduledoc """
  Provides introspection over the modules loaded for this application. It lists loaded
  modules, checks whether a module exports a function or defines a local one by reading BEAM
  chunks, and extracts the first paragraph of a module's documentation. It also fingerprints
  modules by md5 and export list, diffs two fingerprints, and builds a cross-module caller
  index from import chunks so callers and caller chains can be queried. Names can be resolved
  from full or short module names.
  - modules/0 lists the application's loaded modules.
  - fingerprint/1 and diff/2 compare md5 hashes and export sets between snapshots.
  - xref/1 maps each module to the own modules that import it; callers/2 and caller_chain/3
    query that map.
  - summary/2 returns the first paragraph of a module's docs, truncated to a maximum length.
  - resolve/2 maps a full or short module name to a loaded module.
  """

  @type fingerprint :: %{optional(String.t()) => %{String.t() => term()}}

  @spec modules() :: [module()]
  def modules do
    case :application.get_key(:crane, :modules) do
      {:ok, mods} -> Enum.filter(mods, &Code.ensure_loaded?/1)
      _ -> []
    end
  end

  @spec module_exists?(module()) :: boolean()
  def module_exists?(mod) when is_atom(mod), do: mod in modules()

  @spec export?(module(), atom(), non_neg_integer() | nil) :: boolean()
  def export?(mod, fun, nil) do
    Code.ensure_loaded?(mod) and Enum.any?(mod.__info__(:functions), fn {f, _} -> f == fun end)
  rescue
    _ -> false
  end

  def export?(mod, fun, arity) do
    Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)
  end

  @spec local_status(module(), atom(), non_neg_integer() | nil) :: :yes | :no | :unknown
  def local_status(mod, fun, arity) do
    with path when is_list(path) <- :code.which(mod),
         {:ok, {^mod, [locals: locals]}} <- :beam_lib.chunks(path, [:locals]) do
      if Enum.any?(locals, fn {f, a} -> f == fun and (is_nil(arity) or a == arity) end),
        do: :yes,
        else: :no
    else
      _ -> :unknown
    end
  end

  @spec summary(module(), pos_integer()) :: String.t() | nil
  def summary(mod, max \\ 300) do
    case Code.fetch_docs(mod) do
      {:docs_v1, _, _, _, %{"en" => doc}, _, _} when is_binary(doc) ->
        doc
        |> String.split(~r/\n\s*\n/, parts: 2)
        |> hd()
        |> String.replace(~r/\s+/, " ")
        |> String.trim()
        |> String.slice(0, max)

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  @spec fingerprint([module()]) :: fingerprint()
  def fingerprint(mods \\ modules()) do
    Map.new(mods, fn m ->
      exports =
        m.module_info(:exports)
        |> Enum.reject(fn {f, _} -> f in [:module_info, :__info__] end)
        |> Enum.map(fn {f, a} -> "#{f}/#{a}" end)
        |> Enum.sort()

      {inspect(m),
       %{"md5" => Base.encode16(m.module_info(:md5), case: :lower), "exports" => exports}}
    end)
  end

  @spec diff(fingerprint(), fingerprint()) :: map()
  def diff(old, new) do
    old_keys = MapSet.new(Map.keys(old))
    new_keys = MapSet.new(Map.keys(new))
    added = new_keys |> MapSet.difference(old_keys) |> Enum.sort()
    removed = old_keys |> MapSet.difference(new_keys) |> Enum.sort()

    changed =
      old_keys
      |> MapSet.intersection(new_keys)
      |> Enum.filter(&(old[&1]["md5"] != new[&1]["md5"]))
      |> Enum.sort()

    export_changes =
      changed
      |> Enum.map(fn m ->
        o = MapSet.new(old[m]["exports"] || [])
        n = MapSet.new(new[m]["exports"] || [])

        {m,
         %{
           "added" => n |> MapSet.difference(o) |> Enum.sort(),
           "removed" => o |> MapSet.difference(n) |> Enum.sort()
         }}
      end)
      |> Enum.reject(fn {_m, %{"added" => a, "removed" => r}} -> a == [] and r == [] end)
      |> Map.new()

    %{"added" => added, "removed" => removed, "changed" => changed, "exports" => export_changes}
  end

  @spec xref([module()]) :: %{module() => MapSet.t()}
  def xref(mods \\ modules()) do
    own = MapSet.new(mods)

    Enum.reduce(mods, %{}, fn caller, acc ->
      with path when is_list(path) <- :code.which(caller),
           {:ok, {^caller, [imports: imports]}} <- :beam_lib.chunks(path, [:imports]) do
        imports
        |> Enum.map(fn {m, _f, _a} -> m end)
        |> Enum.uniq()
        |> Enum.filter(&(&1 != caller and MapSet.member?(own, &1)))
        |> Enum.reduce(acc, fn callee, a ->
          Map.update(a, callee, MapSet.new([caller]), &MapSet.put(&1, caller))
        end)
      else
        _ -> acc
      end
    end)
  end

  @spec callers(map(), module()) :: [module()]
  def callers(index, mod), do: index |> Map.get(mod, MapSet.new()) |> Enum.sort()

  @spec caller_chain(map(), module(), pos_integer()) :: [module()]
  def caller_chain(index, mod, depth \\ 3), do: do_chain(index, mod, depth, MapSet.new([mod]))

  defp do_chain(_index, _mod, 0, _seen), do: []

  defp do_chain(index, mod, depth, seen) do
    case index |> callers(mod) |> Enum.reject(&MapSet.member?(seen, &1)) do
      [] -> []
      [next | _] -> [next | do_chain(index, next, depth - 1, MapSet.put(seen, next))]
    end
  end

  @spec resolve(String.t(), [module()]) :: module() | nil
  def resolve(name, mods \\ modules())

  def resolve("Crane." <> _ = name, mods) do
    Enum.find(mods, &(inspect(&1) == name))
  end

  def resolve(short, mods) when is_binary(short) do
    case Enum.filter(mods, &String.ends_with?(inspect(&1), "." <> short)) do
      [one] -> one
      _ -> nil
    end
  end
end
