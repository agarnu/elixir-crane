# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.Obligations do
  @moduledoc """
  Tracks obligations that tools open and later settle within a job lineage. A tool declares,
  through its manifest, that it opens a handle or settles one, and observe/7 matches each tool
  observation against those declarations. Entries are stored in the shared ETS table
  crane_obligations, keyed by root and handle, with status open, settled, or lost. Entries
  older than a 24-hour TTL are pruned when observations are recorded. The module also offers
  read views over a root, such as open, undelivered, and outstanding entries, plus snapshot
  and rendering helpers.
  - observe/7 records an open, a settle, or a delivery from one tool observation and returns
    the matching tuple or :none.
  - declared_opens/1 and declared_settles/1 return a tool's async manifest declarations, or
    nil.
  - entries/1, open/1, undelivered/1, and outstanding/1 query the entries recorded for a root.
  - snapshot/1 and fold_outstanding/1 convert entries into plain maps for reporting.
  - init_table/0 and reset/0 create the table and clear its contents.
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Tool.Manifest

  @table :crane_obligations
  @ttl_ms 24 * 60 * 60 * 1000

  @type entry :: %{
          handle: String.t(),
          tool: String.t(),
          root: String.t(),
          opened_by: String.t(),
          opened_step: integer() | nil,
          opened_at: String.t(),
          at_ms: integer(),
          status: :open | :settled | :lost,
          settled_by: String.t() | nil,
          settled_step: integer() | nil,
          settled_at: String.t() | nil,
          outcome: String.t() | nil,
          artefacts: [String.t()],
          delivered: [map()],
          reported: [map()],
          inherited_from: String.t() | nil,
          instructions: [map()]
        }

  @spec init_table() :: :ok
  def init_table, do: ensure_table()

  @doc false
  def ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
          :ok
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  @spec reset() :: :ok
  def reset do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _ -> :ets.delete_all_objects(@table) && :ok
    end
  end

  @spec root_for(map(), String.t()) :: String.t()
  def root_for(payload, job_id), do: Crane.Jobs.LineageEffects.root_for(payload, job_id)

  @spec declared_opens(String.t()) :: Manifest.opens_decl()
  def declared_opens(tool_name) when is_binary(tool_name) do
    case manifest_of(tool_name) do
      %Manifest{opens: %{kind: :async} = d} -> d
      _ -> nil
    end
  end

  def declared_opens(_), do: nil

  @spec declared_settles(String.t()) :: Manifest.settles_decl()
  def declared_settles(tool_name) when is_binary(tool_name) do
    case manifest_of(tool_name) do
      %Manifest{settles: %{kind: :async} = d} -> d
      _ -> nil
    end
  end

  def declared_settles(_), do: nil

  defp manifest_of(tool_name) do
    case EDS.dispatch(tool_name) do
      {:direct, _actor, module} -> Manifest.of(module)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec observe(
          String.t(),
          String.t(),
          String.t(),
          map() | nil,
          map(),
          integer() | nil,
          keyword()
        ) ::
          {:opened, entry()}
          | {:settled, entry()}
          | {:settled_many, [entry()]}
          | {:delivered, [entry()]}
          | :none
  def observe(root, job_id, tool_name, params, observation, step, opts \\ [])

  def observe(root, job_id, tool_name, params, observation, step, opts)
      when is_binary(root) and is_binary(job_id) and is_binary(tool_name) and is_map(observation) do
    ensure_table()
    now_ms = System.system_time(:millisecond)
    prune(root, now_ms)
    params = params || %{}
    opens_fn = Keyword.get(opts, :opens_fn, &declared_opens/1)
    settles_fn = Keyword.get(opts, :settles_fn, &declared_settles/1)
    effect_fn = Keyword.get(opts, :effect_fn, &Crane.Jobs.EffectLedger.declared_effect/1)

    with :none <-
           maybe_open(root, job_id, tool_name, observation, step, now_ms, opens_fn.(tool_name)),
         :none <-
           maybe_settle(
             root,
             job_id,
             tool_name,
             params,
             observation,
             step,
             settles_fn.(tool_name)
           ),
         :none <-
           maybe_deliver(
             root,
             job_id,
             tool_name,
             params,
             observation,
             step,
             effect_fn.(tool_name)
           ) do
      :none
    end
  rescue
    _ -> :none
  catch
    :exit, _ -> :none
  end

  def observe(_, _, _, _, _, _, _), do: :none

  defp maybe_open(_root, _job_id, _tool, _obs, _step, _now, nil), do: :none

  defp maybe_open(root, job_id, tool, obs, step, now_ms, %{handle: key} = decl) do
    if ok?(obs) and when_holds?(obs, Map.get(decl, :when)) do
      case value_field(obs, key) do
        handles when is_list(handles) and handles != [] ->
          opened =
            handles
            |> Enum.map(&canon/1)
            |> Enum.filter(&(is_binary(&1) and &1 != ""))
            |> Enum.uniq()
            |> Enum.flat_map(fn h ->
              case open_one(
                     root,
                     job_id,
                     tool,
                     %{ok: true, value: %{key => h}},
                     step,
                     now_ms,
                     decl
                   ) do
                {:opened, e} -> [e]
                :none -> []
              end
            end)

          case opened do
            [] -> :none
            [one] -> {:opened, one}
            many -> {:opened_many, many}
          end

        _ ->
          open_one(root, job_id, tool, obs, step, now_ms, decl)
      end
    else
      :none
    end
  end

  defp open_one(root, job_id, tool, obs, step, now_ms, %{handle: key}) do
    with true <- ok?(obs),
         handle when is_binary(handle) and handle != "" <- value_field(obs, key) |> canon() do
      case lookup(root, handle) do
        nil ->
          entry = %{
            handle: handle,
            tool: tool,
            root: root,
            opened_by: job_id,
            opened_step: step,
            opened_at: iso_now(),
            at_ms: now_ms,
            status: :open,
            settled_by: nil,
            settled_step: nil,
            settled_at: nil,
            outcome: nil,
            artefacts: [],
            delivered: [],
            reported: [],
            inherited_from: nil,
            instructions: []
          }

          :ets.insert(@table, {{root, handle}, entry})
          {:opened, entry}

        _existing ->
          :none
      end
    else
      _ -> :none
    end
  end

  defp maybe_settle(_root, _job_id, _tool, _params, _obs, _step, nil), do: :none

  defp maybe_settle(
         root,
         job_id,
         _tool,
         params,
         obs,
         step,
         %{handle: key, terminal: {status_key, values}} = decl
       ) do
    case named_handles(params, obs, key) do
      [] ->
        :none

      [handle] when not is_map_key(decl, :each) ->
        settle_one(root, job_id, obs, step, decl, lookup(root, handle), fn ->
          value_field(obs, status_key)
        end)

      handles ->
        settled =
          handles
          |> Enum.map(fn handle ->
            settle_one(root, job_id, obs, step, decl, lookup(root, handle), fn ->
              per_handle_status(obs, decl, handle, status_key)
            end)
          end)
          |> Enum.flat_map(fn
            {:settled, e} -> [e]
            _ -> []
          end)

        case settled do
          [] -> :none
          [e] -> {:settled, e}
          es -> {:settled_many, es}
        end
    end
  end

  defp settle_one(root, job_id, obs, step, decl, %{status: :open} = entry, read_status) do
    {_status_key, values} = decl.terminal

    cond do
      ok?(obs) ->
        case read_status.() |> canon() do
          v when is_binary(v) ->
            if v in values do
              artefacts = artefacts_of(obs, Map.get(decl, :artefacts, []))
              settle(root, entry, job_id, step, v, artefacts, :settled)
            else
              :none
            end

          _ ->
            :none
        end

      failure_class(obs) in Map.get(decl, :lost, [:execution]) ->
        settle(root, entry, job_id, step, "lost", [], :lost)

      true ->
        :none
    end
  end

  defp settle_one(_root, _job_id, _obs, _step, _decl, _entry, _read_status), do: :none

  defp named_handles(params, obs, key) do
    case fetch(params || %{}, key) do
      nil -> value_field(obs, key)
      v -> v
    end
    |> List.wrap()
    |> Enum.map(&canon/1)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp per_handle_status(obs, %{each: each, each_handle: each_handle}, handle, status_key) do
    case value_field(obs, each) do
      items when is_list(items) ->
        items
        |> Enum.find(fn item -> is_map(item) and fetch(item, each_handle) |> canon() == handle end)
        |> case do
          nil -> nil
          item -> fetch(item, status_key)
        end

      _ ->
        nil
    end
  end

  defp per_handle_status(obs, _decl, _handle, status_key), do: value_field(obs, status_key)

  defp settle(root, entry, job_id, step, outcome, artefacts, status) do
    updated = %{
      entry
      | status: status,
        settled_by: job_id,
        settled_step: step,
        settled_at: iso_now(),
        outcome: outcome,
        artefacts: artefacts
    }

    :ets.insert(@table, {{root, entry.handle}, updated})
    {:settled, updated}
  end

  defp maybe_deliver(_root, _job_id, _tool, _params, _obs, _step, nil), do: :none

  defp maybe_deliver(
         root,
         job_id,
         tool,
         params,
         obs,
         step,
         %{kind: :external, identity: keys} = decl
       ) do
    landed? =
      ok?(obs) and
        case Map.get(decl, :confirm) do
          nil -> true
          confirm -> truthy?(value_field(obs, confirm))
        end

    values = keys |> Enum.map(&(fetch(params, &1) |> canon())) |> Enum.filter(&is_binary/1)

    if landed? and values != [] do
      delivered =
        root
        |> entries()
        |> Enum.filter(fn e ->
          e.status == :settled and Enum.any?(e.artefacts, &(&1 in values))
        end)
        |> Enum.map(fn e ->
          d = %{
            tool: tool,
            job_id: job_id,
            step: step,
            at: iso_now(),
            identity: Map.new(Enum.zip(keys, values))
          }

          updated = %{e | delivered: e.delivered ++ [d]}
          :ets.insert(@table, {{root, e.handle}, updated})
          updated
        end)

      if delivered == [], do: :none, else: {:delivered, delivered}
    else
      :none
    end
  end

  @spec mark_reported([map()], String.t(), map()) :: {[map()], [String.t()]}
  def mark_reported(snapshot, text, mark)
      when is_list(snapshot) and is_binary(text) and is_map(mark) do
    snapshot
    |> Enum.map_reduce([], fn m, acc ->
      case reportable_name(m, text) do
        nil ->
          {m, acc}

        name ->
          {Map.put(m, "reported", [Map.put(stringify(mark), "name", name)]), [m["handle"] | acc]}
      end
    end)
    |> then(fn {s, hs} -> {s, Enum.reverse(hs)} end)
  rescue
    e ->
      Crane.FailSoft.record("obligations.mark_reported", e)
      {snapshot, []}
  end

  def mark_reported(snapshot, _text, _mark), do: {snapshot, []}

  defp reportable_name(
         %{"handle" => h, "status" => "settled", "artefacts" => [_ | _] = arts} = m,
         text
       )
       when is_binary(h) do
    if (m["delivered"] || []) == [] and (m["reported"] || []) == [] do
      arts
      |> Enum.filter(&is_binary/1)
      |> Enum.flat_map(&[&1, Path.basename(&1)])
      |> Enum.uniq()
      |> Enum.filter(&(String.length(&1) >= 8))
      |> Enum.find(&String.contains?(text, &1))
    end
  end

  defp reportable_name(_, _), do: nil

  @spec note_reported(String.t(), String.t(), map()) :: :ok
  def note_reported(root, handle, mark)
      when is_binary(root) and is_binary(handle) and is_map(mark) do
    ensure_table()

    case lookup(root, handle) do
      %{delivered: [], status: :settled} = e ->
        if (Map.get(e, :reported) || []) == [],
          do: :ets.insert(@table, {{root, handle}, Map.put(e, :reported, [stringify(mark)])})

        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  def note_reported(_, _, _), do: :ok

  @spec inherit(String.t(), String.t(), [map()]) :: [entry()]
  def inherit(root, _job_id, entries) when is_binary(root) and is_list(entries) do
    ensure_table()
    now_ms = System.system_time(:millisecond)

    entries
    |> Enum.map(&from_map/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.reject(&(lookup(root, &1.handle) != nil))
    |> Enum.map(fn e ->
      entry = %{e | root: root, at_ms: now_ms, inherited_from: e.inherited_from || e.root}
      :ets.insert(@table, {{root, e.handle}, entry})
      entry
    end)
  rescue
    e ->
      Crane.FailSoft.record("obligations.inherit", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("obligations.inherit", {:exit, reason})
      []
  end

  def inherit(_, _, _), do: []

  @spec assign(String.t(), String.t(), [map()]) :: {:ok, entry()} | :none
  def assign(root, handle, units) when is_binary(root) and is_binary(handle) and is_list(units) do
    ensure_table()

    case lookup(root, handle) do
      nil ->
        :none

      e ->
        have = Map.get(e, :instructions) || []
        fresh = Enum.reject(units, &(&1 in have))
        entry = Map.put(e, :instructions, have ++ fresh)
        :ets.insert(@table, {{root, handle}, entry})
        {:ok, entry}
    end
  rescue
    _ -> :none
  catch
    :exit, _ -> :none
  end

  def assign(_, _, _), do: :none

  @spec entries_for_handle(String.t()) :: [entry()]
  def entries_for_handle(handle) when is_binary(handle) do
    case :ets.whereis(@table) do
      :undefined -> []
      _ -> @table |> :ets.match_object({{:_, handle}, :_}) |> Enum.map(&elem(&1, 1))
    end
  rescue
    e ->
      Crane.FailSoft.record("obligations.entries_for_handle", e)
      []
  end

  def entries_for_handle(_), do: []

  @spec near_handle(String.t(), String.t(), pos_integer()) ::
          {:ok, String.t(), non_neg_integer()} | :none
  def near_handle(root, asked, max \\ 3)

  def near_handle(root, asked, max) when is_binary(root) and is_binary(asked) and asked != "" do
    asked = canon(asked)

    if entries_for_handle(asked) != [] do
      :none
    else
      near =
        for %{handle: h} <- entries(root),
            d = handle_distance(asked, h, max),
            d != nil,
            do: {h, d}

      case Enum.uniq(near) do
        [{h, d}] -> {:ok, h, d}
        _ -> :none
      end
    end
  rescue
    _ -> :none
  catch
    :exit, _ -> :none
  end

  def near_handle(_, _, _), do: :none

  defp handle_distance(asked, handle, max) do
    cond do
      byte_size(asked) >= 6 and asked != handle and String.starts_with?(handle, asked) ->
        byte_size(handle) - byte_size(asked)

      abs(byte_size(asked) - byte_size(handle)) > max ->
        nil

      true ->
        case edit_distance(String.to_charlist(asked), String.to_charlist(handle)) do
          d when d > 0 and d <= max -> d
          _ -> nil
        end
    end
  end

  defp edit_distance(a, b) do
    first = Enum.to_list(0..length(b))

    a
    |> Enum.with_index(1)
    |> Enum.reduce(first, fn {ca, i}, prev ->
      {row, _} =
        b
        |> Enum.zip(Enum.zip(prev, tl(prev)))
        |> Enum.reduce({[i], i}, fn {cb, {diag, up}}, {acc, left} ->
          v = Enum.min([up + 1, left + 1, diag + if(ca == cb, do: 0, else: 1)])
          {[v | acc], v}
        end)

      Enum.reverse(row)
    end)
    |> List.last()
  end

  @spec entries(String.t()) :: [entry()]
  def entries(root) when is_binary(root) do
    case :ets.whereis(@table) do
      :undefined ->
        []

      _ ->
        @table
        |> :ets.match_object({{root, :_}, :_})
        |> Enum.map(&elem(&1, 1))
        |> Enum.sort_by(&{&1.at_ms, &1.opened_step || 0})
    end
  rescue
    e ->
      Crane.FailSoft.record("obligations.entries", e)
      []
  end

  def entries(_), do: []

  @spec open(String.t()) :: [entry()]
  def open(root), do: root |> entries() |> Enum.filter(&(&1.status == :open))

  @spec entries_for(String.t(), String.t()) :: [entry()]
  def entries_for(root, job_id) when is_binary(root) and is_binary(job_id) do
    all = entries(root)

    if root_job?(root, job_id) do
      all
    else
      Enum.filter(all, &owned_by?(&1, job_id))
    end
  end

  def entries_for(root, _), do: entries(root)

  @spec open_for(String.t(), String.t()) :: [entry()]
  def open_for(root, job_id),
    do: root |> entries_for(job_id) |> Enum.filter(&(&1.status == :open))

  @spec undelivered_for(String.t(), String.t()) :: [entry()]
  def undelivered_for(root, job_id),
    do:
      root
      |> entries_for(job_id)
      |> Enum.filter(&(&1.status == :settled and &1.artefacts != [] and &1.delivered == []))

  @spec outstanding_for(String.t(), String.t()) :: [entry()]
  def outstanding_for(root, job_id), do: open_for(root, job_id) ++ undelivered_for(root, job_id)

  @spec started_count_for(String.t(), String.t()) :: non_neg_integer()
  def started_count_for(root, job_id), do: root |> entries_for(job_id) |> length()

  @spec artefact_count_for(String.t(), String.t()) :: non_neg_integer()
  def artefact_count_for(root, job_id),
    do: root |> entries_for(job_id) |> Enum.map(&length(&1.artefacts)) |> Enum.sum()

  defp root_job?(root, job_id) do
    root == "job:" <> job_id or root == job_id or parent_of(job_id) == nil
  end

  defp owned_by?(%{opened_by: opener}, job_id) when opener == job_id, do: true

  defp owned_by?(%{opened_by: opener}, job_id) when is_binary(opener) do
    job_id in Crane.WorkRegistry.lineage_of(opener) and opener != job_id
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp owned_by?(_, _), do: false

  defp parent_of(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{parent_job: p} when is_binary(p) and p != "" -> p
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec undelivered(String.t()) :: [entry()]
  def undelivered(root),
    do:
      root
      |> entries()
      |> Enum.filter(&(&1.status == :settled and &1.artefacts != [] and &1.delivered == []))

  @spec outstanding(String.t()) :: [entry()]
  def outstanding(root), do: open(root) ++ undelivered(root)

  @spec started_count(String.t()) :: non_neg_integer()
  def started_count(root), do: root |> entries() |> length()

  @spec artefact_count(String.t()) :: non_neg_integer()
  def artefact_count(root), do: root |> entries() |> Enum.map(&length(&1.artefacts)) |> Enum.sum()

  @spec snapshot(String.t()) :: [map()]
  def snapshot(root), do: root |> entries() |> Enum.map(&to_map/1)

  @spec fold_outstanding([[map()]]) :: [map()]
  def fold_outstanding(snapshots) when is_list(snapshots) do
    snapshots
    |> Enum.flat_map(fn s -> if is_list(s), do: s, else: [] end)
    |> Enum.map(&from_map/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.handle)
    |> Enum.filter(fn e ->
      e.status == :open or (e.status == :settled and e.artefacts != [] and e.delivered == [])
    end)
    |> Enum.map(&to_map/1)
  rescue
    e ->
      Crane.FailSoft.record("obligations.fold_outstanding", e)
      []
  end

  def fold_outstanding(_), do: []

  @spec fold_inheritable([[map()]], [[map()]]) :: [map()]
  def fold_inheritable(snapshots, history \\ []) do
    now_ms = System.system_time(:millisecond)
    accounted = accounted_handles(history)

    reported = reported_marks(history)

    snapshots
    |> fold_outstanding()
    |> Enum.reject(&stale?(&1, now_ms))
    |> Enum.reject(&MapSet.member?(accounted, &1["handle"]))
    |> Enum.map(fn m ->
      case {m["reported"] || [], Map.get(reported, m["handle"])} do
        {[], [_ | _] = marks} -> Map.put(m, "reported", marks)
        _ -> m
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("obligations.fold_inheritable", e)
      []
  end

  defp reported_marks(history) when is_list(history) do
    for snapshot <- history,
        is_list(snapshot),
        %{} = m <- snapshot,
        is_binary(m["handle"]),
        match?([_ | _], m["reported"]),
        reduce: %{} do
      acc -> Map.put_new(acc, m["handle"], m["reported"])
    end
  end

  defp reported_marks(_), do: %{}

  defp accounted_handles(history) when is_list(history) do
    for snapshot <- history,
        is_list(snapshot),
        %{} = m <- snapshot,
        e = from_map(m),
        not is_nil(e),
        e.delivered != [] or e.status == :lost,
        into: MapSet.new(),
        do: e.handle
  end

  defp accounted_handles(_), do: MapSet.new()

  defp stale?(%{"opened_at" => at}, now_ms) when is_binary(at) and at != "" do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> now_ms - DateTime.to_unix(dt, :millisecond) > @ttl_ms
      _ -> false
    end
  end

  defp stale?(_, _), do: false

  @spec render_outstanding([entry() | map()]) :: [String.t()]
  def render_outstanding(entries) when is_list(entries) do
    entries
    |> Enum.map(&from_map/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn
      %{status: :open} = e ->
        "#{handle_key(e)}=#{short(e.handle)} (#{e.tool}, started by #{e.opened_by}" <>
          if(e.opened_step, do: " step #{e.opened_step}", else: "") <>
          "#{clock(e.opened_at)}, not yet finished)"

      %{status: :settled} = e ->
        "#{Enum.join(e.artefacts, ", ")} (finished, from #{handle_key(e)}=#{short(e.handle)}, started by #{e.opened_by}" <>
          if(e.opened_step, do: " step #{e.opened_step}", else: "") <>
          "#{clock(e.opened_at)}, #{undelivered_note(e)})"

      %{status: :lost} = e ->
        "#{handle_key(e)}=#{short(e.handle)} (#{e.tool}, lost: the system that ran it no longer knows it)"
    end)
  rescue
    e ->
      Crane.FailSoft.record("obligations.render_outstanding", e)
      []
  end

  def render_outstanding(_), do: []

  @numbers %{
    "two" => 2,
    "three" => 3,
    "four" => 4,
    "five" => 5,
    "six" => 6,
    "seven" => 7,
    "eight" => 8,
    "nine" => 9,
    "ten" => 10,
    "both" => 2,
    "pair" => 2,
    "couple" => 2,
    "dozen" => 12
  }
  @artefact_noun "(?:files?|versions?|variants?|variations?|outputs?|samples?)"
  @count_re ~r/\b(two|three|four|five|six|seven|eight|nine|ten|dozen|[2-9]|1[0-2]|both|(?:a\s+)?(?:pair|couple)\s+of)\s+(?:(?!#{"(?:one|two|three|four|five|six|seven|eight|nine|ten)"})\w+\s+){0,3}?#{@artefact_noun}\b/i

  @spec requested_count_seam(map() | term()) :: :dialogue_reading | :none
  def requested_count_seam(%{dialogue: true}), do: :dialogue_reading
  def requested_count_seam(%{"dialogue" => true}), do: :dialogue_reading
  def requested_count_seam(_), do: :none

  @spec requested_outputs(String.t() | term()) :: pos_integer() | nil
  def requested_outputs(text) when is_binary(text) do
    case Regex.run(@count_re, text) do
      [_, word | _] ->
        w =
          word
          |> String.downcase()
          |> String.trim()
          |> String.replace(~r/^a\s+/, "")
          |> String.replace(~r/\s+of$/, "")

        case Integer.parse(w) do
          {n, ""} -> n
          _ -> Map.get(@numbers, w)
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  def requested_outputs(_), do: nil

  defp lookup(root, handle) do
    case :ets.lookup(@table, {root, handle}) do
      [{_, entry}] -> entry
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp prune(root, now_ms) do
    @table
    |> :ets.match_object({{root, :_}, :_})
    |> Enum.each(fn {key, e} ->
      if now_ms - e.at_ms > @ttl_ms, do: :ets.delete(@table, key)
    end)
  rescue
    _ -> :ok
  end

  defp artefacts_of(obs, keys) when is_list(keys) do
    keys
    |> Enum.flat_map(fn k ->
      case value_field(obs, k) do
        v when is_binary(v) -> [v]
        vs when is_list(vs) -> Enum.filter(vs, &is_binary/1)
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp artefacts_of(_, _), do: []

  defp ok?(%{ok: true}), do: true
  defp ok?(%{"ok" => true}), do: true
  defp ok?(_), do: false

  defp failure_class(%{failure_class: fc}), do: fc
  defp failure_class(%{"failure_class" => fc}) when is_binary(fc), do: safe_atom(fc)
  defp failure_class(%{"failure_class" => fc}), do: fc
  defp failure_class(_), do: nil

  defp value_field(obs, key) do
    value = Map.get(obs, :value) || Map.get(obs, "value")
    if is_map(value), do: fetch(value, key), else: nil
  end

  defp fetch(map, key) when is_map(map) and is_binary(key) do
    case Map.get(map, key) do
      nil ->
        case safe_atom(key) do
          nil -> nil
          atom -> Map.get(map, atom)
        end

      v ->
        v
    end
  end

  defp fetch(_, _), do: nil

  defp safe_atom(key) do
    String.to_existing_atom(key)
  rescue
    _ -> nil
  end

  defp when_holds?(_obs, nil), do: true
  defp when_holds?(_obs, []), do: true

  defp when_holds?(obs, conds) when is_list(conds) do
    Enum.all?(conds, fn {key, values} ->
      case value_field(obs, key) do
        nil -> false
        v when is_boolean(v) -> to_string(v) in values
        v -> canon(v) in values
      end
    end)
  end

  defp when_holds?(_obs, _), do: false

  defp canon(v) when is_binary(v), do: v
  defp canon(v) when is_atom(v) and not is_nil(v) and not is_boolean(v), do: Atom.to_string(v)
  defp canon(v) when is_number(v), do: to_string(v)
  defp canon(_), do: nil

  defp truthy?(nil), do: false
  defp truthy?(false), do: false
  defp truthy?("false"), do: false
  defp truthy?(_), do: true

  defp iso_now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp clock(at) when is_binary(at) and byte_size(at) >= 19 do
    day = String.slice(at, 0, 10)

    if day == Date.to_iso8601(Date.utc_today()) do
      " at #{String.slice(at, 11, 8)} UTC"
    else
      " at #{String.slice(at, 11, 8)} UTC on #{day}"
    end
  rescue
    _ -> " at #{String.slice(at, 11, 8)} UTC"
  end

  defp clock(_), do: ""

  defp undelivered_note(e) do
    case {Crane.Jobs.Instructions.withholding(Map.get(e, :instructions) || []),
          Map.get(e, :reported) || []} do
      {%{"quote" => q}, _} ->
        "not delivered — the sender said not to: \"#{q}\""

      {_, [%{} = r | _]} ->
        "not sent as a file; a reply#{clock(r["at"])} named its path to the sender"

      _ ->
        "not delivered"
    end
  end

  defp short(handle) when is_binary(handle), do: handle
  defp short(_), do: "?"

  defp handle_key(%{tool: tool}) do
    case declared_opens(tool) do
      %{handle: key} -> key
      _ -> "handle"
    end
  end

  @status_atoms %{"open" => :open, "settled" => :settled, "lost" => :lost}

  defp to_map(%{} = e) do
    %{
      "handle" => e.handle,
      "tool" => e.tool,
      "root" => e.root,
      "opened_by" => e.opened_by,
      "opened_step" => e.opened_step,
      "opened_at" => e.opened_at,
      "status" => Atom.to_string(e.status),
      "settled_by" => e.settled_by,
      "settled_step" => e.settled_step,
      "settled_at" => e.settled_at,
      "outcome" => e.outcome,
      "artefacts" => e.artefacts,
      "delivered" => Enum.map(e.delivered, &stringify/1),
      "reported" => Enum.map(Map.get(e, :reported) || [], &stringify/1),
      "inherited_from" => e.inherited_from,
      "instructions" => Enum.map(Map.get(e, :instructions) || [], &stringify/1)
    }
  end

  defp from_map(%{status: s} = e) when is_atom(s), do: e

  defp from_map(%{} = m) do
    handle = get(m, "handle")
    status = get(m, "status")

    if is_binary(handle) and handle != "" and Map.has_key?(@status_atoms, to_string(status || "")) do
      %{
        handle: handle,
        tool: get(m, "tool") || "?",
        root: get(m, "root") || "",
        opened_by: get(m, "opened_by") || "?",
        opened_step: get(m, "opened_step"),
        opened_at: get(m, "opened_at") || "",
        at_ms: System.system_time(:millisecond),
        status: Map.fetch!(@status_atoms, to_string(status)),
        settled_by: get(m, "settled_by"),
        settled_step: get(m, "settled_step"),
        settled_at: get(m, "settled_at"),
        outcome: get(m, "outcome"),
        artefacts: (get(m, "artefacts") || []) |> Enum.filter(&is_binary/1),
        delivered: get(m, "delivered") || [],
        reported: (get(m, "reported") || []) |> Enum.filter(&is_map/1),
        inherited_from: get(m, "inherited_from"),
        instructions: (get(m, "instructions") || []) |> Enum.filter(&is_map/1)
      }
    end
  end

  defp from_map(_), do: nil

  defp get(map, key) when is_binary(key),
    do: Map.get(map, key) || Map.get(map, safe_atom(key) || :__none__)

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), if(is_map(v), do: stringify(v), else: v)} end)

  defp stringify(v), do: v
end
