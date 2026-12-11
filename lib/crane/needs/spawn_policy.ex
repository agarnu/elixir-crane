# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Needs.SpawnPolicy do
  @moduledoc """
  Owns the policy that decides whether a requested capability justifies spawning a new worker.
  It records gap observations per capability key in ETS tables, keeping bounded sets of
  distinct jobs, conversations, and source seams within a sliding window, and rebuilds that
  state from the capability-gap event stream at boot. Assessment declines when a holder or
  tool already exists or the name is not worker-shaped, and otherwise requires enough distinct
  occasions of recurrence.
  - note_gap: records a gap for a job unless it is a probe, mentor, or excluded-actor job
  - replay: rebuilds recent gaps from the event stream
  - assess: returns a warranted or not_warranted result with a reason
  - clusters: groups related gap entries with merged evidence
  - Config keys: needs_spawn_min_jobs, needs_spawn_window_hours, needs_spawn_occasion_gap_s,
    spawn_ledger_excluded_actors
  """

  alias Crane.ExpertiseDirectoryServer
  alias Crane.Needs.GapName

  require Logger

  @table :crane_capability_gap_recurrence
  @sources :crane_capability_gap_sources
  @goals :crane_capability_gap_goals
  @sources_known ~w(find_capability delegate request specialist_gap board_class assignment_revision)
  @min_distinct_jobs 3
  @window_hours 168
  @max_jobs_per_capability 64
  @max_spellings 16
  @occasion_gap_s 30 * 60
  @capability_stream "improvement:capability_gaps"
  @replay_limit 5000

  @type evidence :: %{
          gaps: non_neg_integer(),
          jobs: non_neg_integer(),
          occasions: non_neg_integer(),
          window_h: pos_integer(),
          first_seen: String.t() | nil,
          last_seen: String.t() | nil
        }

  @spec init_table() :: :ok
  def init_table, do: ensure_table()

  @doc false
  def ensure_table do
    Enum.each([@table, @sources, @goals], fn t ->
      case :ets.whereis(t) do
        :undefined ->
          try do
            :ets.new(t, [:named_table, :public, :set, read_concurrency: true])
          rescue
            ArgumentError -> :ok
          end

        _ ->
          :ok
      end
    end)

    :ok
  end

  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@sources)
    :ok
  end

  @spec note_gap(String.t(), String.t() | nil) :: :ok
  def note_gap(capability, job_id), do: note_gap(capability, job_id, DateTime.utc_now())

  @spec note_gap(String.t(), String.t() | nil, DateTime.t()) :: :ok
  def note_gap(capability, job_id, at), do: note_gap(capability, job_id, at, [])

  @spec note_gap(String.t(), String.t() | nil, DateTime.t(), keyword()) :: :ok
  def note_gap(capability, job_id, %DateTime{} = at, opts)
      when is_binary(capability) and is_binary(job_id) do
    if probe_job?(job_id, opts) or machinery_job?(job_id, opts) do
      :ok
    else
      record_gap(
        capability,
        job_id,
        at,
        conversation_of(Keyword.get(opts, :conversation)),
        source_of(Keyword.get(opts, :source))
      )

      unless Keyword.get(opts, :replay) == true do
        Crane.Trace.open("gap:need", %{
          key: GapName.key(capability),
          text: capability,
          job_id: job_id,
          conversation_id: Keyword.get(opts, :conversation),
          detected_by: List.wrap(Keyword.get(opts, :actor)),
          source: %{
            stream: @capability_stream,
            type: "capability_gap",
            source: source_of(Keyword.get(opts, :source))
          }
        })
      end

      :ok
    end
  end

  defp source_of(s) when is_atom(s) and not is_nil(s), do: source_of(Atom.to_string(s))
  defp source_of(s) when s in @sources_known, do: s
  defp source_of(_), do: "find_capability"
  defp conversation_of(c) when is_binary(c) and c != "", do: c
  defp conversation_of(_), do: nil

  def note_gap(_, _, _, _), do: :ok

  @spec machinery_job?(String.t(), keyword()) :: boolean()
  def machinery_job?(job_id, opts \\ []) when is_binary(job_id) do
    excluded = Application.get_env(:crane, :spawn_ledger_excluded_actors, ["gap-triage"])
    Keyword.get_lazy(opts, :actor, fn -> job_actor(job_id) end) in excluded
  rescue
    _ -> false
  end

  defp job_actor(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{actor_id: a} when is_binary(a) -> a
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp probe_job?(job_id, opts) do
    case Keyword.get(opts, :scope) do
      s when s in ["probe", "mentor"] -> true
      "live" -> false
      _ -> Keyword.get(opts, :probe_fn, &not_demand?/1).(job_id)
    end
  rescue
    _ -> false
  end

  defp not_demand?(job_id), do: not Crane.Context.Provenance.counts_job?(job_id, :demand)

  defp record_gap(capability, job_id, at, conv, source) do
    ensure_table()
    key = GapName.key(capability)
    spelling = String.trim(capability)

    {jobs, spellings, convs} =
      case :ets.lookup(@table, key) do
        [{^key, m, sp, cv}] when is_map(m) and is_map(sp) and is_map(cv) -> {m, sp, cv}
        [{^key, m, sp}] when is_map(m) and is_map(sp) -> {m, sp, %{}}
        [{^key, m}] when is_map(m) -> {m, %{}, %{}}
        _ -> {%{}, %{}, %{}}
      end

    jobs =
      jobs
      |> Map.update(job_id, at, fn old ->
        if DateTime.compare(at, old) == :gt, do: at, else: old
      end)
      |> Enum.sort_by(fn {_, at} -> at end, {:desc, DateTime})
      |> Enum.take(@max_jobs_per_capability)
      |> Map.new()

    convs =
      if(is_binary(conv), do: Map.put_new(convs, job_id, conv), else: convs)
      |> Map.take(Map.keys(jobs))

    spellings =
      if map_size(spellings) < @max_spellings or Map.has_key?(spellings, spelling),
        do: Map.update(spellings, spelling, 1, &(&1 + 1)),
        else: spellings

    if key != "" do
      :ets.insert(@table, {key, jobs, spellings, convs})

      seams =
        case :ets.lookup(@sources, key) do
          [{^key, m}] when is_map(m) -> m
          _ -> %{}
        end
        |> Map.update(job_id, source, fn old ->
          if old == "find_capability", do: source, else: old
        end)
        |> Map.take(Map.keys(jobs))

      :ets.insert(@sources, {key, seams})
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec capability_stream() :: String.t()
  def capability_stream, do: @capability_stream

  @spec replay(keyword()) :: %{
          rows: non_neg_integer(),
          noted: non_neg_integer(),
          capabilities: non_neg_integer()
        }
  def replay(opts \\ []) do
    source = Keyword.get(opts, :source, &Crane.EventLog.recent/2)
    stream = Keyword.get(opts, :stream, @capability_stream)
    limit = Keyword.get(opts, :limit, @replay_limit)
    probe_fn = Keyword.get(opts, :probe_fn, &not_demand?/1)
    cutoff = DateTime.add(DateTime.utc_now(), -window_hours() * 3600, :second)

    events = source.(stream, limit)

    noted =
      Enum.reduce(events, [], fn e, acc ->
        with t when t in ["capability_gap", "capability_demand"] <- type_of(e),
             {:ok, cap, job, at} <- gap_fields(e),
             :ok <- if(DateTime.compare(at, cutoff) == :lt, do: :old, else: :ok),
             false <- probe_job?(job, scope: row_scope(e), probe_fn: probe_fn) do
          note_gap(cap, job, at,
            scope: "live",
            conversation: row_conversation(e),
            source: row_source(e),
            actor: row_actor(e),
            replay: true
          )

          [GapName.key(cap) | acc]
        else
          _ -> acc
        end
      end)

    if length(events) >= limit do
      Logger.warning(
        "[spawn_policy] boot replay of #{stream} hit its #{limit}-event ceiling — reads are " <>
          "newest-first, so the OLDEST rows were truncated and the #{window_hours()} h window may under-count"
      )
    end

    summary = %{
      rows: length(events),
      noted: length(noted),
      capabilities: length(Enum.uniq(noted))
    }

    if summary.noted > 0 do
      Logger.info(
        "[spawn_policy] boot replay: #{summary.noted} capability_gap rows over #{window_hours()} h → " <>
          "#{summary.capabilities} capabilities (#{summary.rows} rows read)"
      )
    end

    summary
  rescue
    _ -> %{rows: 0, noted: 0, capabilities: 0}
  catch
    :exit, _ -> %{rows: 0, noted: 0, capabilities: 0}
  end

  defp type_of(e), do: e[:type] || e["type"]

  defp row_scope(e) do
    p = e[:payload] || e["payload"] || %{}
    stamped = p["scope"] || p[:scope]

    tagged =
      Crane.Context.Provenance.conversation_scope(p["conversation_id"] || p[:conversation_id])

    Crane.Context.Provenance.stricter(stamped, tagged) || stamped
  end

  defp row_conversation(e) do
    p = e[:payload] || e["payload"] || %{}

    case p["conversation_id"] || p[:conversation_id] || p["channel"] || p[:channel] do
      c when is_binary(c) and c != "" -> c
      _ -> nil
    end
  end

  defp row_actor(e) do
    p = e[:payload] || e["payload"] || %{}
    p["actor_id"] || p[:actor_id]
  end

  defp row_source(e) do
    p = e[:payload] || e["payload"] || %{}

    case p["source"] || p[:source] || p["seam"] || p[:seam] do
      "request" -> "request"
      "orchestrator" -> "specialist_gap"
      s when is_binary(s) -> s
      _ -> "find_capability"
    end
  end

  defp gap_fields(e) do
    p = e[:payload] || e["payload"] || %{}
    cap = p["capability"] || p[:capability]
    job = p["job_id"] || p[:job_id]

    at =
      case p["at"] || p[:at] do
        %DateTime{} = dt ->
          dt

        s when is_binary(s) ->
          case DateTime.from_iso8601(s) do
            {:ok, dt, _} -> dt
            _ -> nil
          end

        _ ->
          nil
      end || store_time(e[:at] || e["at"])

    if is_binary(cap) and cap != "" and is_binary(job) and job != "" and match?(%DateTime{}, at),
      do: {:ok, cap, job, at},
      else: :skip
  end

  defp store_time(%DateTime{} = dt), do: dt
  defp store_time(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")
  defp store_time(_), do: nil

  @spec recent_gaps() :: [map()]
  def recent_gaps do
    ensure_table()

    entries()
    |> Enum.flat_map(fn {cap, jobs, _spellings, convs} ->
      Enum.map(jobs, fn {job_id, at} ->
        %{
          type: "capability_gap",
          payload: %{capability: cap, job_id: job_id, at: at, conversation_id: convs[job_id]}
        }
      end)
    end)
  rescue
    e ->
      Crane.FailSoft.record("spawn_policy.recent_gaps", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_policy.recent_gaps", {:exit, reason})
      []
  end

  def min_distinct_jobs,
    do: Application.get_env(:crane, :needs_spawn_min_jobs, @min_distinct_jobs)

  def window_hours, do: Application.get_env(:crane, :needs_spawn_window_hours, @window_hours)

  def occasion_gap_s,
    do: Application.get_env(:crane, :needs_spawn_occasion_gap_s, @occasion_gap_s)

  @spec occasions([{String.t(), DateTime.t(), String.t() | nil}]) :: non_neg_integer()
  def occasions(notes) when is_list(notes) do
    gap = occasion_gap_s()
    {anon, convd} = Enum.split_with(notes, fn {_, _, c} -> is_nil(c) end)

    clustered =
      convd
      |> Enum.group_by(fn {_, _, c} -> c end, fn {_, at, _} -> at end)
      |> Enum.map(fn {_c, ats} ->
        ats
        |> Enum.sort(DateTime)
        |> Enum.reduce({0, nil}, fn at, {n, prev} ->
          if is_nil(prev) or DateTime.diff(at, prev) > gap, do: {n + 1, at}, else: {n, at}
        end)
        |> elem(0)
      end)
      |> Enum.sum()

    clustered + length(anon)
  end

  @spec assess(String.t(), keyword()) :: {:warranted, evidence()} | {:not_warranted, atom()}
  def assess(capability, opts \\ []) when is_binary(capability) do
    holders_fn = Keyword.get(opts, :holders_fn, &default_holders/1)
    tools_fn = Keyword.get(opts, :tools_fn, &default_tools/0)
    gaps_fn = Keyword.get(opts, :gaps_fn, &recent_gaps/0)

    cond do
      holders_fn.(capability) != [] -> {:not_warranted, :holders_exist}
      tool_name?(capability, tools_fn.()) -> {:not_warranted, :is_a_tool}
      not worker_shaped?(capability) -> {:not_warranted, :not_worker_shaped}
      true -> recurrence(capability, gaps_fn.())
    end
  rescue
    _ -> {:not_warranted, :error}
  catch
    :exit, _ -> {:not_warranted, :error}
  end

  @spec on_file(String.t(), keyword()) :: map() | nil
  def on_file(capability, opts \\ []) when is_binary(capability) do
    entries = Keyword.get_lazy(opts, :entries, &entries/0)

    entries
    |> Enum.map(&normalize_entry/1)
    |> Enum.filter(fn {key, _, _, _} -> GapName.related?(key, capability) end)
    |> merge_entries(GapName.key(capability))
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec relation(map() | nil, String.t() | nil) :: String.t()
  def relation(nil, _job_id), do: "new"

  def relation(%{all_job_ids: ids}, job_id) when is_binary(job_id) do
    if job_id in ids, do: "insist", else: "replicate"
  end

  def relation(_, _), do: "replicate"

  @spec clusters(keyword()) :: [map()]
  def clusters(opts \\ []) do
    entries = Keyword.get_lazy(opts, :entries, &entries/0) |> Enum.map(&normalize_entry/1)
    by_key = Map.new(entries, fn {k, _, _, _} = e -> {k, e} end)

    entries
    |> Enum.map(&elem(&1, 0))
    |> GapName.cluster()
    |> Enum.map(fn keys ->
      label_key =
        keys
        |> Enum.max_by(fn k -> map_size(elem(Map.fetch!(by_key, k), 1)) end, fn -> hd(keys) end)

      keys |> Enum.map(&Map.fetch!(by_key, &1)) |> merge_entries(label_key)
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(&{-&1.occasions, -&1.jobs, &1.key})
  rescue
    e ->
      Crane.FailSoft.record("spawn_policy.clusters", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_policy.clusters", {:exit, reason})
      []
  end

  @doc false
  def entries do
    ensure_table()
    :ets.tab2list(@table) |> Enum.map(&normalize_entry/1)
  rescue
    e ->
      Crane.FailSoft.record("spawn_policy.entries", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_policy.entries", {:exit, reason})
      []
  end

  defp normalize_entry({k, jobs, sp, cv}) when is_map(jobs) and is_map(sp) and is_map(cv),
    do: {k, jobs, sp, cv}

  defp normalize_entry({k, jobs, sp}) when is_map(jobs) and is_map(sp), do: {k, jobs, sp, %{}}
  defp normalize_entry({k, jobs}) when is_map(jobs), do: {k, jobs, %{}, %{}}

  defp merge_entries([], _key), do: nil

  defp merge_entries(entries, key) do
    entries = Enum.map(entries, &normalize_entry/1)
    cutoff = DateTime.add(DateTime.utc_now(), -window_hours() * 3600, :second)

    all_jobs =
      Enum.reduce(entries, %{}, fn {_, jobs, _, _}, acc ->
        Map.merge(acc, jobs, fn _, a, b -> if DateTime.compare(a, b) == :gt, do: a, else: b end)
      end)

    convs = Enum.reduce(entries, %{}, fn {_, _, _, cv}, acc -> Map.merge(cv, acc) end)

    live =
      all_jobs
      |> Enum.filter(fn {_, at} -> DateTime.compare(at, cutoff) != :lt end)
      |> Enum.sort_by(&elem(&1, 1), {:desc, DateTime})

    spellings =
      Enum.reduce(entries, %{}, fn {_, _, sp, _}, acc ->
        Map.merge(acc, sp, fn _, a, b -> a + b end)
      end)

    keys = entries |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    notes = Enum.map(live, fn {job, at} -> {job, at, convs[job]} end)

    need =
      case Enum.max_by(spellings, fn {s, n} -> {n, -String.length(s)} end, fn -> nil end) do
        {s, _} -> s
        nil -> key
      end

    ats = Enum.map(live, &elem(&1, 1))
    seams = Enum.reduce(entries, %{}, fn {k, _, _, _}, acc -> Map.merge(sources_of(k), acc) end)
    live_seams = live |> Enum.map(fn {job, _} -> Map.get(seams, job, "find_capability") end)

    %{
      need: need,
      key: key,
      keys: keys,
      spellings: spellings |> Enum.sort_by(fn {s, n} -> {-n, s} end) |> Enum.map(&elem(&1, 0)),
      jobs: length(live),
      occasions: occasions(notes),
      conversations:
        notes |> Enum.map(&elem(&1, 2)) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> length(),
      job_ids: live |> Enum.take(10) |> Enum.map(&elem(&1, 0)),
      all_job_ids: Map.keys(all_jobs),
      occurrences: spellings |> Map.values() |> Enum.sum() |> max(length(live)),
      first_seen: ats |> List.last() |> iso(),
      last_seen: ats |> List.first() |> iso(),
      window_h: window_hours(),
      sources: Enum.frequencies(live_seams),
      job_sources:
        live
        |> Enum.take(10)
        |> Map.new(fn {job, _} -> {job, Map.get(seams, job, "find_capability")} end)
    }
  end

  defp sources_of(key) do
    case :ets.whereis(@sources) do
      :undefined ->
        %{}

      _ ->
        case :ets.lookup(@sources, key) do
          [{^key, m}] when is_map(m) -> m
          _ -> %{}
        end
    end
  rescue
    e ->
      Crane.FailSoft.record("spawn_policy.sources_of", e)
      %{}
  end

  @spec durable_goal(String.t() | nil, keyword()) :: String.t() | nil
  def durable_goal(job_id, opts \\ [])

  def durable_goal(job_id, opts) when is_binary(job_id) and job_id != "" do
    ensure_table()

    case :ets.lookup(@goals, job_id) do
      [{_, g}] ->
        g

      [] ->
        goal =
          case buffer_goal(job_id) do
            g when is_binary(g) ->
              g

            _ ->
              case Keyword.get(opts, :fetch, &Crane.Context.Provenance.asked_event/1).(job_id) do
                %{} = asked -> asked["goal"] || asked[:goal]
                _ -> nil
              end
          end

        case clean_goal(goal) do
          nil -> nil
          g -> :ets.insert(@goals, {job_id, g}) && g
        end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def durable_goal(_, _), do: nil

  defp buffer_goal(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{goal: g} when is_binary(g) and g != "" -> g
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp clean_goal(g) when is_binary(g) do
    text =
      try do
        Crane.Channels.Intake.original_message(g)
      rescue
        _ -> g
      end

    case String.trim(to_string(text)) do
      "" -> nil
      t -> t
    end
  end

  defp clean_goal(_), do: nil

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  @doc false
  def worker_shaped?(capability) do
    c = String.trim(capability)

    String.length(c) in 3..48 and
      not Regex.match?(
        ~r/\?|^\s*(what|which|where|when|who|how|why|is|are|does|do|can|should)\b/i,
        c
      ) and
      length(String.split(c, ~r/[\s_-]+/)) <= 5
  end

  @doc false
  def tool_name?(capability, tools) when is_list(tools) do
    c = String.downcase(String.trim(capability))

    c in tools or String.replace(c, "-", "_") in tools or String.replace(c, "_", "-") in tools or
      GapName.key(c) in Enum.map(tools, &GapName.key/1)
  end

  defp recurrence(capability, gaps) do
    cutoff = DateTime.add(DateTime.utc_now(), -window_hours() * 3600, :second)

    rows =
      gaps
      |> Enum.filter(fn g -> (g[:type] || g["type"]) in ["capability_gap", :capability_gap] end)
      |> Enum.group_by(fn g -> payload_of(g)[:capability] || payload_of(g)["capability"] end)
      |> Enum.filter(fn {cap, _} -> is_binary(cap) and GapName.related?(cap, capability) end)
      |> Enum.flat_map(fn {_, gs} -> gs end)
      |> Enum.filter(fn g ->
        p = payload_of(g)
        within?(p[:at] || p["at"] || g[:at] || g["at"], cutoff)
      end)

    notes =
      rows
      |> Enum.map(fn g ->
        p = payload_of(g)

        {p[:job_id] || p["job_id"], at_dt(g),
         conversation_of(p[:conversation_id] || p["conversation_id"])}
      end)
      |> Enum.reject(fn {job, _at, _} -> is_nil(job) end)
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {job, ns} ->
        case Enum.reject(ns, fn {_, at, _} -> is_nil(at) end) do
          [] -> {job, nil, nil}
          timed -> Enum.max_by(timed, &elem(&1, 1), DateTime)
        end
      end)

    jobs = Enum.map(notes, &elem(&1, 0))
    ats = rows |> Enum.map(&at_of/1) |> Enum.reject(&is_nil/1) |> Enum.sort()
    {timed, untimed} = Enum.split_with(notes, fn {_, at, _} -> not is_nil(at) end)
    occ = occasions(timed) + length(untimed)

    if occ >= min_distinct_jobs() do
      {:warranted,
       %{
         gaps: length(rows),
         jobs: length(jobs),
         occasions: occ,
         window_h: window_hours(),
         first_seen: List.first(ats),
         last_seen: List.last(ats)
       }}
    else
      {:not_warranted, :not_recurrent}
    end
  end

  defp at_dt(g) do
    p = g[:payload] || g["payload"] || g[:data] || g["data"] || %{}

    case p[:at] || p["at"] || g[:at] || g["at"] do
      %DateTime{} = dt ->
        dt

      %NaiveDateTime{} = n ->
        DateTime.from_naive!(n, "Etc/UTC")

      s when is_binary(s) ->
        case DateTime.from_iso8601(s) do
          {:ok, dt, _} -> dt
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp payload_of(g), do: g[:payload] || g["payload"] || g[:data] || g["data"] || %{}

  defp at_of(g) do
    p = g[:payload] || g["payload"] || g[:data] || g["data"] || %{}

    case p[:at] || p["at"] || g[:at] || g["at"] do
      %DateTime{} = dt -> DateTime.to_iso8601(dt)
      s when is_binary(s) -> s
      _ -> nil
    end
  end

  defp within?(nil, _cutoff), do: true

  defp within?(%DateTime{} = at, cutoff), do: DateTime.compare(at, cutoff) != :lt

  defp within?(at, cutoff) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.compare(dt, cutoff) != :lt
      _ -> true
    end
  end

  defp within?(_, _), do: true

  defp default_holders(capability) do
    ExpertiseDirectoryServer.who_knows(capability)
  rescue
    e ->
      Crane.FailSoft.record("spawn_policy.default_holders", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_policy.default_holders", {:exit, reason})
      []
  end

  defp default_tools do
    ExpertiseDirectoryServer.list_tools() |> Enum.map(&String.downcase/1)
  rescue
    e ->
      Crane.FailSoft.record("spawn_policy.default_tools", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_policy.default_tools", {:exit, reason})
      []
  end
end
