# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Discovery.Corpus do
  @moduledoc """
  Builds the discovery corpus: a sorted list of searchable entries for tools, actors, and
  published scripts. Entries come from the expertise directory and the script listing, and
  merge a module's declared metadata (name, capabilities, params, examples, interface) with
  fields from the directory document. Modules that are not executable at agency level 0 are
  skipped. Each entry is also split into tagged text chunks, which chunk_texts/0 returns
  deduplicated. If listing scripts fails, the failure is recorded through the fail-soft
  handler and an empty list is returned.
  - entries/0: all corpus entries, sorted by name
  - entry/1: one entry looked up by name or id
  - chunk_texts/0: deduplicated text chunks across tools, actors, and scripts
  - script_entries/0: entries for published scripts
  - declared_capabilities/1 and declared_neighborhood/1: capability and neighbor names
    declared by a module's describe/0
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS

  @type entry :: %{
          id: String.t(),
          name: String.t(),
          kind: :tool | :actor | :script,
          type: String.t(),
          module: module() | nil,
          agency_level: non_neg_integer(),
          status: String.t(),
          description: String.t(),
          capabilities: [String.t()],
          tags: [String.t()],
          params: [%{name: String.t(), description: String.t()}],
          neighborhood: [String.t()],
          examples: [String.t()],
          needs: Crane.Discovery.Fit.needs(),
          gives: [String.t()] | nil,
          chunks: [{atom(), String.t()}]
        }

  @spec entries() :: [entry()]
  def entries do
    EDS.directory_entries()
    |> Enum.map(fn {id, soul} -> build(id, soul) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1.name)
  end

  @spec chunk_texts() :: [String.t()]
  def chunk_texts do
    (entries() ++ script_entries())
    |> Enum.flat_map(& &1.chunks)
    |> Enum.map(fn {_f, text} -> text end)
    |> Enum.uniq()
  end

  @spec script_entries() :: [entry()]
  def script_entries do
    Crane.Scripts.list()
    |> Enum.map(&script_entry/1)
  rescue
    e ->
      Crane.FailSoft.record("corpus.script_entries", e)
      []
  end

  @doc false
  def script_entry(s) do
    entry = %{
      id: "script:#{s.owner}/#{s.name}",
      name: "script:#{s.owner}/#{s.name}",
      script: s.name,
      owner: s.owner,
      kind: :script,
      type: "published-script",
      module: nil,
      agency_level: 0,
      status: "active",
      description: to_string(Map.get(s, :description) || ""),
      capabilities: s |> Map.get(:capabilities) |> listify() |> Enum.map(&to_string/1),
      tags: ["published-script", to_string(s.runtime)],
      params: [],
      neighborhood: ["run_script"],
      examples: s |> Map.get(:examples) |> listify() |> Enum.map(&to_string/1),
      needs: nil,
      gives: nil
    }

    Map.put(entry, :chunks, chunks(%{entry | name: s.name}))
  end

  @spec entry(String.t()) :: entry() | nil
  def entry(name) when is_binary(name) do
    id = String.replace(name, "_", "-")

    case EDS.directory_entries() |> Enum.find(fn {eid, _} -> eid == id or eid == name end) do
      {eid, soul} -> build(eid, soul)
      nil -> nil
    end
  end

  @spec declared_capabilities(module() | nil) :: [String.t()]
  def declared_capabilities(module) when is_atom(module) and not is_nil(module) do
    case describe(module) do
      %{capabilities: caps} when is_list(caps) -> Enum.map(caps, &to_string/1)
      _ -> []
    end
  end

  def declared_capabilities(_), do: []

  @spec declared_neighborhood(module() | nil) :: [String.t()]
  def declared_neighborhood(module) when is_atom(module) and not is_nil(module) do
    case describe(module) do
      %{neighborhood: ns} when is_list(ns) -> Enum.map(ns, &tool_name/1)
      _ -> []
    end
  end

  def declared_neighborhood(_), do: []
  @doc false
  def tool_name(id), do: id |> to_string() |> String.replace("-", "_")

  @doc false
  def build(id, soul) when is_binary(id) and is_map(soul) do
    module = field(soul, :module)
    agency = field(soul, :agency_level, 0) || 0

    if agency == 0 and not is_nil(module) and not EDS.executable_module?(module) do
      nil
    else
      build_entry(id, soul, module, agency)
    end
  end

  defp build_entry(id, soul, module, agency) do
    desc = if module, do: describe(module), else: nil
    kind = if module && agency == 0, do: :tool, else: :actor

    name =
      case {kind, desc} do
        {:tool, %{name: n}} when is_binary(n) -> n
        {:tool, _} -> String.replace(id, "-", "_")
        _ -> id
      end

    description =
      case desc do
        %{description: d} when is_binary(d) -> d
        _ -> to_string(field(soul, :description, "") || "")
      end

    capabilities =
      (declared_capabilities(module) ++ listify(field(soul, :capabilities, [])))
      |> Enum.map(&to_string/1)
      |> Enum.uniq()

    tags = soul |> field(:tags, []) |> listify() |> Enum.map(&to_string/1)

    params =
      case desc do
        %{params: ps} when is_list(ps) ->
          Enum.map(ps, fn p ->
            %{
              name: to_string(Map.get(p, :name, "")),
              description: to_string(Map.get(p, :description, ""))
            }
          end)

        _ ->
          []
      end

    neighborhood =
      (declared_neighborhood(module) ++
         (soul |> field(:neighborhood, []) |> listify() |> Enum.map(&tool_name/1)))
      |> Enum.uniq()

    interface = (desc && Map.get(desc, :interface)) || %{}

    examples =
      ((desc && Map.get(desc, :examples)) || field(soul, :examples, []))
      |> listify()
      |> Enum.map(&to_string/1)

    needs = Crane.Discovery.Fit.parse_needs(Map.get(interface, :needs) || field(soul, :needs))

    gives =
      case Map.get(interface, :gives) || field(soul, :gives) do
        nil -> nil
        g -> g |> listify() |> Enum.map(&to_string/1)
      end

    entry = %{
      id: id,
      name: name,
      kind: kind,
      type: to_string(field(soul, :type, if(kind == :tool, do: "tool", else: "actor"))),
      module: module,
      agency_level: agency,
      status: to_string(field(soul, :status, "unknown")),
      description: description,
      capabilities: capabilities,
      tags: tags,
      params: params,
      neighborhood: neighborhood,
      examples: examples,
      needs: needs,
      gives: gives
    }

    Map.put(entry, :chunks, chunks(entry))
  end

  defp chunks(entry) do
    title = String.replace(entry.name, ["_", "-"], " ")

    [
      {:name, String.trim("#{title}: #{entry.description}")},
      Enum.map(
        entry.capabilities,
        &{:capability, "capability - " <> String.replace(&1, ["-", "_"], " ")}
      ),
      Enum.map(Map.get(entry, :examples, []), &{:example, "example request - " <> &1}),
      if(entry.tags != [], do: {:tags, "tags - " <> Enum.join(entry.tags, ", ")})
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  defp describe(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :describe, 0) do
      module.describe()
    else
      nil
    end
  rescue
    _ -> nil
  end

  defp field(soul, key, default \\ nil) do
    case Map.fetch(soul, key) do
      {:ok, v} -> v
      :error -> Map.get(soul, to_string(key), default)
    end
  end

  defp listify(nil), do: []
  defp listify(list) when is_list(list), do: list
  defp listify(other), do: [other]
end
