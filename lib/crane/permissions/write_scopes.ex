# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions.WriteScopes do
  @moduledoc """
  Defines bounded write scopes, which limit what an agent may change in JSON files under
  declared root directories. Each scope names its roots, the top-level keys it may change, and
  a schema for every such key. A proposed edit is accepted only if the file was already a JSON
  object, the new content is a JSON object with no duplicate keys, every key outside the
  changeable set is unchanged, and each changed value conforms to its schema. Scope roots must
  be absolute, must not be /, and must not overlap. Each scope also declares who may use it,
  the reach classes it covers, and a mandatory ruling.
  - scopes/0 returns the configured scopes, validated; default_scopes/0 returns the built-in
    ones.
  - for_path/2 finds the scope whose roots contain a given path.
  - check/3 validates an edit from old file content to new content and lists the changed keys.
  - new!/1 validates and normalizes one scope entry.
  """

  alias Crane.Permissions.{Reach, Workspace}

  @type schema ::
          {:text, pos_integer()}
          | {:token, Regex.t(), pos_integer()}
          | {:list, schema(), pos_integer()}
          | {:object, %{String.t() => schema()}}

  @type t :: %{
          name: String.t(),
          roots: [String.t()],
          change: {:json_keys, [String.t()]},
          values: %{String.t() => schema()},
          who: nil | :standing | :operator,
          reach: [atom()],
          ruling: String.t()
        }
  defp default_entries, do: []

  @spec scopes() :: [t()]
  def scopes do
    (Application.get_env(:crane, :write_scopes) || default_entries())
    |> validate_all!()
  end

  @spec default_scopes() :: [t()]
  def default_scopes, do: validate_all!(default_entries())

  @spec roots([t()] | nil) :: [String.t()]
  def roots(scopes \\ nil), do: (scopes || scopes()) |> Enum.flat_map(& &1.roots) |> Enum.uniq()

  @spec for_path(String.t(), [t()] | nil) :: t() | nil
  def for_path(path, scopes \\ nil)

  def for_path(path, scopes) when is_binary(path) do
    canonical = Workspace.canonical(path)
    Enum.find(scopes || scopes(), fn s -> Enum.any?(s.roots, &under?(canonical, &1)) end)
  end

  def for_path(_, _), do: nil

  @spec check(t(), binary() | :enoent, binary()) :: {:ok, [String.t()]} | {:error, String.t()}
  def check(%{change: {:json_keys, keys}} = scope, old, new) when is_binary(new) do
    with {:ok, old_doc} <- existing_object(scope, old),
         {:ok, new_doc} <- new_object(new),
         :ok <- outside_region_unchanged(old_doc, new_doc, keys) do
      changed = Enum.filter(keys, &(Map.fetch(old_doc, &1) !== Map.fetch(new_doc, &1)))

      Enum.reduce_while(changed, {:ok, changed}, fn key, acc ->
        case Map.fetch(new_doc, key) do
          :error ->
            {:cont, acc}

          {:ok, value} ->
            case conform(Map.fetch!(scope.values, key), Map.get(old_doc, key), value, key) do
              :ok -> {:cont, acc}
              {:error, _} = e -> {:halt, e}
            end
        end
      end)
    end
  end

  defp existing_object(scope, :enoent),
    do:
      {:error,
       "scope '#{scope.name}' edits existing files only: there is no file at that path. " <>
         "Creating one is not a change this scope can bound"}

  defp existing_object(scope, old) when is_binary(old) do
    case Jason.decode(old) do
      {:ok, %{} = doc} ->
        {:ok, doc}

      _ ->
        {:error,
         "scope '#{scope.name}' only edits JSON objects, and the file at that path is not one; " <>
           "refusing rather than guessing what its unchanged part is"}
    end
  end

  defp new_object(new) do
    with {:ok, ordered} <- Jason.decode(new, objects: :ordered_objects),
         {:ok, %{} = doc} <- Jason.decode(new) do
      case duplicate_key(ordered) do
        nil ->
          {:ok, doc}

        key ->
          {:error, "content has the key #{inspect(key)} twice; refusing an ambiguous document"}
      end
    else
      {:ok, _} -> {:error, "content must be a JSON object"}
      {:error, e} -> {:error, "content is not valid JSON: " <> Exception.message(e)}
    end
  end

  defp duplicate_key(%Jason.OrderedObject{values: pairs}) do
    keys = Enum.map(pairs, &elem(&1, 0))

    case keys -- Enum.uniq(keys) do
      [dup | _] -> dup
      [] -> Enum.find_value(pairs, fn {_, v} -> duplicate_key(v) end)
    end
  end

  defp duplicate_key(list) when is_list(list), do: Enum.find_value(list, &duplicate_key/1)
  defp duplicate_key(_), do: nil

  defp outside_region_unchanged(old_doc, new_doc, keys) do
    differing =
      (Map.keys(old_doc) ++ Map.keys(new_doc))
      |> Enum.uniq()
      |> Enum.reject(&(&1 in keys))
      |> Enum.filter(&(Map.fetch(old_doc, &1) !== Map.fetch(new_doc, &1)))
      |> Enum.sort()

    case differing do
      [] ->
        :ok

      _ ->
        {:error,
         "this path is inside a write scope that may change only #{inspect(keys)}, and the content " <>
           "also changes #{inspect(differing)}. Keep every other key byte-for-byte as it is in the " <>
           "file (read it first), or use a tool whose act includes that change"}
    end
  end

  defp conform({:object, fields}, old, value, at) when is_map(value) do
    old = if is_map(old), do: old, else: %{}

    value
    |> Enum.reject(fn {k, v} -> Map.fetch(old, k) === {:ok, v} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while(:ok, fn {k, v}, :ok ->
      case Map.fetch(fields, k) do
        {:ok, schema} ->
          case conform(schema, nil, v, "#{at}.#{k}") do
            :ok -> {:cont, :ok}
            e -> {:halt, e}
          end

        :error ->
          {:halt,
           {:error,
            "#{at}.#{k} is not a field this scope may write (allowed: " <>
              "#{fields |> Map.keys() |> Enum.sort() |> Enum.join(", ")})"}}
      end
    end)
  end

  defp conform({:object, _}, _old, _value, at), do: {:error, "#{at} must be a JSON object"}

  defp conform({:text, max}, _old, value, at) when is_binary(value) do
    cond do
      not String.valid?(value) ->
        {:error, "#{at} is not valid UTF-8"}

      String.length(value) > max ->
        {:error, "#{at} is longer than #{max} characters"}

      value =~ ~r/[\x00-\x1F\x7F]/u ->
        {:error, "#{at} must be one line with no control characters"}

      true ->
        :ok
    end
  end

  defp conform({:token, re, max}, _old, value, at) when is_binary(value) do
    if String.length(value) <= max and Regex.match?(re, value),
      do: :ok,
      else:
        {:error,
         "#{at} value #{inspect(value)} must match #{inspect(Regex.source(re))} (at most #{max} characters)"}
  end

  defp conform({:list, elem, max}, _old, value, at) when is_list(value) do
    if length(value) > max do
      {:error, "#{at} has more than #{max} entries"}
    else
      value
      |> Enum.with_index()
      |> Enum.reduce_while(:ok, fn {v, i}, :ok ->
        case conform(elem, nil, v, "#{at}[#{i}]") do
          :ok -> {:cont, :ok}
          e -> {:halt, e}
        end
      end)
    end
  end

  defp conform({:text, _}, _old, _value, at), do: {:error, "#{at} must be a string"}
  defp conform({:token, _, _}, _old, _value, at), do: {:error, "#{at} must be a string"}
  defp conform({:list, _, _}, _old, _value, at), do: {:error, "#{at} must be a list"}

  defp validate_all!(entries) when is_list(entries) do
    scopes = Enum.map(entries, &new!/1)

    names = Enum.map(scopes, & &1.name)

    if names != Enum.uniq(names) do
      raise ArgumentError, "write scopes: duplicate name in #{inspect(names)}"
    end

    all = for s <- scopes, r <- s.roots, do: {s.name, r}

    for {n1, r1} <- all, {n2, r2} <- all, {n1, r1} != {n2, r2}, under?(r1, r2) do
      raise ArgumentError,
            "write scopes: root #{r1} (#{n1}) lies under #{r2} (#{n2}); roots must be disjoint"
    end

    scopes
  end

  defp validate_all!(other),
    do: raise(ArgumentError, "write scopes must be a list, got #{inspect(other)}")

  @spec new!(map()) :: t()
  def new!(%{} = e) do
    name = Map.get(e, :name)
    roots = Map.get(e, :roots)
    change = Map.get(e, :change)
    values = Map.get(e, :values, %{})
    who = Map.get(e, :who)
    reach = Map.get(e, :reach)
    ruling = Map.get(e, :ruling)

    unless is_binary(name) and name =~ ~r/^[a-z][a-z0-9_]*$/,
      do: bad!(e, "name must be a snake_case string")

    unless is_list(roots) and roots != [] and Enum.all?(roots, &valid_root?/1),
      do: bad!(e, "roots must be a non-empty list of absolute paths other than /, without ..")

    keys =
      case change do
        {:json_keys, [_ | _] = ks} ->
          if Enum.all?(ks, &(is_binary(&1) and &1 != "")), do: ks, else: bad!(e, "change keys")

        _ ->
          bad!(
            e,
            "change must be {:json_keys, [\"key\", ...]} (the only operation kind implemented)"
          )
      end

    unless is_map(values) and Enum.sort(Map.keys(values)) == Enum.sort(keys) and
             Enum.all?(Map.values(values), &valid_schema?/1),
           do:
             bad!(
               e,
               "values must give exactly one valid schema per changeable key #{inspect(keys)}"
             )

    unless who in [nil, :standing, :operator],
      do: bad!(e, "who must be nil, :standing or :operator (Crane.Tool.Lock's admit)")

    unless is_list(reach) and reach != [] and
             Enum.all?(reach, &Map.has_key?(Reach.classes(), &1)),
           do: bad!(e, "reach must be a non-empty list of known reach classes")

    unless is_binary(ruling) and String.trim(ruling) != "",
      do:
        bad!(
          e,
          "ruling is mandatory: an entry lowers a tier, so it cites the decision that allows it"
        )

    %{
      name: name,
      roots: Enum.map(roots, &normalize_root/1),
      change: change,
      values: values,
      who: who,
      reach: Enum.uniq(reach),
      ruling: ruling
    }
  end

  def new!(other), do: bad!(other, "an entry must be a map")

  defp bad!(e, why), do: raise(ArgumentError, "malformed write scope #{inspect(e)}: #{why}")

  defp valid_root?(r),
    do:
      is_binary(r) and String.starts_with?(r, "/") and not String.contains?(r, "..") and
        normalize_root(r) != "/"

  defp valid_schema?({:text, n}), do: is_integer(n) and n > 0
  defp valid_schema?({:token, %Regex{}, n}), do: is_integer(n) and n > 0
  defp valid_schema?({:list, elem, n}), do: is_integer(n) and n > 0 and valid_schema?(elem)

  defp valid_schema?({:object, fields}) when is_map(fields) and map_size(fields) > 0,
    do: Enum.all?(fields, fn {k, s} -> is_binary(k) and valid_schema?(s) end)

  defp valid_schema?(_), do: false

  defp under?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp normalize_root(root),
    do:
      root
      |> Path.expand("/")
      |> String.trim_trailing("/")
      |> then(&if(&1 == "", do: "/", else: &1))
end
