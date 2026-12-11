# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SoulUpstream do
  @moduledoc """
  Stages upstream revisions of actor soul documents as candidates beside each actor's stable
  soul file, leaving the stable version unchanged. Its essence fingerprint covers authored
  frontmatter and body while excluding runtime-owned and lifecycle fields, so bookkeeping
  changes do not count as edits. Each staged candidate is recorded as an event on the
  governance stream, and pushes for unknown actors are routed through a spawn proposal when
  creation is requested. The module also provides diffs and summaries of candidates, pending
  and adoption checks, and ingestion of baked actor definitions.
  - stage/3: stage a candidate, or report it as unchanged or already staged
  - push/3: stage an update, or propose a new actor
  - essence_sha/1: fingerprint of the authored content
  - parse/1: split frontmatter fields from the body
  - summarize/2: section-level differences between stable and candidate
  """

  require Logger
  alias Crane.{EventLog, ExpertiseDirectoryServer, SkillForge}

  @branch "upstream"
  @stream "governance"
  @marker ".soul-upstream-reconciled"
  @max_per_tick 20
  @runtime_owned ~w(neighborhood connections tutor agency_level status prior_status votes
                    agency_votes confidence_scores branch_preferences owners access_grants
                    open_read created_by created_at _tagged_by _endorsements)
  @lifecycle ~w(version stable fork_of supersedes promoted_at maintained_by updated_at contributors
                upstream_sha upstream_source upstream_at)

  def branch, do: @branch
  def runtime_owned_fields, do: @runtime_owned

  @doc false
  def actors_path do
    writable = Application.get_env(:crane, :writable_actors_path, "/data/actors")

    if File.dir?(writable),
      do: writable,
      else: Application.get_env(:crane, :actors_path, "/tmp/crane-actors")
  end

  @doc false
  def baked_path, do: Application.get_env(:crane, :actors_path, "/tmp/crane-actors")

  defp stable_path(id), do: Path.join([actors_path(), id, "soul.md"])
  defp candidate_path(id), do: Path.join([actors_path(), id, "versions", "#{@branch}.md"])

  @spec essence_sha(String.t()) :: String.t()
  def essence_sha(content) when is_binary(content) do
    {fields, body} = parse(content)

    authored =
      fields
      |> Enum.reject(fn {k, _} -> k in @runtime_owned or k in @lifecycle end)
      |> Enum.sort_by(fn {k, _} -> k end)
      |> Enum.map_join("\n", fn {k, block} -> "#{k}\n#{block}" end)

    :crypto.hash(:sha256, authored <> "\n=====\n" <> String.trim(body))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end

  @spec parse(String.t()) :: {[{String.t(), String.t()}], String.t()}
  def parse(content) do
    case Regex.run(~r/\A---\n(.*?)\n---\n?(.*)\z/ms, content, capture: :all_but_first) do
      [fm, body] -> {parse_fields(fm), body}
      _ -> {[], content}
    end
  end

  defp parse_fields(fm) do
    fm
    |> String.split("\n")
    |> Enum.reduce([], fn line, acc ->
      case Regex.run(~r/^([A-Za-z_][A-Za-z0-9_-]*):(.*)$/, line) do
        [_, key, _rest] ->
          [{key, line} | acc]

        nil ->
          case acc do
            [{key, block} | rest] when line != "" -> [{key, block <> "\n" <> line} | rest]
            _ -> acc
          end
      end
    end)
    |> Enum.reverse()
  end

  defp fm(content, key) do
    case Regex.run(~r/\A---\n(.*?)\n---/ms, content, capture: :all_but_first) do
      [front] -> SkillForge.fm_value(front, key)
      _ -> nil
    end
  end

  defp render(fields, body) do
    fm = Enum.map_join(fields, "\n", fn {_k, block} -> block end)
    "---\n" <> fm <> "\n---\n" <> body
  end

  @spec stage(String.t(), String.t(), keyword()) ::
          {:ok, :unchanged | :already_staged | map()} | {:error, term()}
  def stage(actor_id, content, opts \\ []) when is_binary(actor_id) and is_binary(content) do
    source = Keyword.get(opts, :source, "push")
    spath = stable_path(actor_id)
    cpath = candidate_path(actor_id)

    with :ok <- valid_id(actor_id),
         {:ok, stable} <- read_or(spath, {:unknown_actor, actor_id}),
         :ok <- valid_soul(content, actor_id) do
      new_sha = essence_sha(content)

      cond do
        new_sha == essence_sha(stable) or new_sha == fm(stable, "upstream_sha") ->
          if candidate_sha(cpath) == new_sha, do: File.rm(cpath)
          {:ok, :unchanged}

        candidate_sha(cpath) == new_sha ->
          {:ok, :already_staged}

        true ->
          stable_version = fm(stable, "version") || "1.0"
          now = DateTime.utc_now() |> DateTime.to_iso8601()

          staged =
            SkillForge.update_frontmatter(
              content,
              [
                {"version", ~s("#{stable_version}-#{@branch}")},
                {"stable", "false"},
                {"fork_of", ~s("#{actor_id}@#{stable_version}")},
                {"maintained_by", ~s("#{@branch}")},
                {"upstream_sha", ~s("#{new_sha}")},
                {"upstream_source", ~s("#{source}")},
                {"upstream_at", ~s("#{now}")}
              ],
              ["supersedes", "promoted_at", "contributors"]
            )

          File.mkdir_p!(Path.dirname(cpath))

          case File.write(cpath, staged) do
            :ok ->
              summary = summarize(stable, content)

              EventLog.append(@stream, "soul_candidate", %{
                actor_id: actor_id,
                sha: new_sha,
                stable_sha: essence_sha(stable),
                source: source,
                changed_sections: summary.changed_sections,
                added_sections: summary.added_sections,
                removed_sections: summary.removed_sections,
                frontmatter_changed: summary.frontmatter_changed,
                body_lines: summary.body_lines
              })

              Logger.info("[soul_upstream] staged #{actor_id} upstream #{new_sha} from #{source}")
              {:ok, %{actor_id: actor_id, sha: new_sha, source: source, summary: summary}}

            {:error, reason} ->
              {:error, {:write_failed, reason}}
          end
      end
    end
  end

  @spec push(String.t(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def push(actor_id, content, opts \\ []) when is_binary(actor_id) and is_binary(content) do
    alias Crane.Governance.SpawnProposal

    cond do
      valid_id(actor_id) != :ok ->
        valid_id(actor_id)

      File.exists?(stable_path(actor_id)) ->
        stage(actor_id, content, Keyword.take(opts, [:source]))

      Keyword.get(opts, :create) != true ->
        {:error, {:unknown_actor, actor_id}}

      not is_binary(Keyword.get(opts, :pushed_by)) ->
        {:error, :unattributable}

      true ->
        case SpawnProposal.propose_soul(actor_id, content, Keyword.fetch!(opts, :pushed_by), opts) do
          {:ok, %{regime: regime, status: :passed, pipeline: id, already_open: false} = proposal} ->
            if regime == SpawnProposal.discretion() do
              {:ok,
               %{
                 created: SpawnProposal.outcome(id, Keyword.get(opts, :await_ms, 15_000)),
                 decision: proposal
               }}
            else
              {:ok, %{vote: proposal}}
            end

          {:ok, proposal} ->
            {:ok, %{vote: proposal}}

          {:error, _} = err ->
            err
        end
    end
  end

  defp candidate_sha(cpath) do
    case File.read(cpath) do
      {:ok, c} -> fm(c, "upstream_sha") || essence_sha(c)
      _ -> nil
    end
  end

  defp valid_id(id) do
    if Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/, id),
      do: :ok,
      else: {:error, {:invalid_actor_id, id}}
  end

  defp valid_soul(content, actor_id) do
    {fields, _} = parse(content)

    cond do
      fields == [] ->
        {:error, :no_frontmatter}

      byte_size(content) > 512_000 ->
        {:error, :too_large}

      true ->
        case fm(content, "id") do
          nil -> :ok
          ^actor_id -> :ok
          other -> {:error, {:id_mismatch, other}}
        end
    end
  end

  defp read_or(path, err) do
    case File.read(path) do
      {:ok, c} -> {:ok, c}
      _ -> {:error, err}
    end
  end

  @spec summarize(String.t(), String.t()) :: map()
  def summarize(stable, candidate) do
    {sf, sb} = parse(stable)
    {cf, cb} = parse(candidate)
    ss = SkillForge.list_sections(sb)
    cs = SkillForge.list_sections(cb)
    s_sec = sections_map(sb)
    c_sec = sections_map(cb)

    changed =
      for h <- cs, h in ss, Map.get(s_sec, h) != Map.get(c_sec, h), do: h

    authored = fn fields ->
      fields
      |> Enum.reject(fn {k, _} -> k in @runtime_owned or k in @lifecycle end)
      |> Map.new()
    end

    sa = authored.(sf)
    ca = authored.(cf)

    fm_changed =
      (Map.keys(sa) ++ Map.keys(ca))
      |> Enum.uniq()
      |> Enum.filter(fn k -> Map.get(sa, k) != Map.get(ca, k) end)
      |> Enum.sort()

    %{
      changed_sections: changed,
      added_sections: cs -- ss,
      removed_sections: ss -- cs,
      frontmatter_changed: fm_changed,
      body_lines: %{stable: line_count(sb), candidate: line_count(cb)}
    }
  end

  defp line_count(""), do: 0
  defp line_count(s), do: s |> String.trim() |> String.split("\n") |> length()

  defp sections_map(body) do
    Regex.split(~r/(?=^## )/m, body, trim: true)
    |> Enum.map(fn part ->
      case String.split(part, "\n", parts: 2) do
        [h, rest] -> {String.trim(h), String.trim(rest)}
        [h] -> {String.trim(h), ""}
      end
    end)
    |> Map.new()
  end

  @spec diff(String.t()) :: {:ok, map()} | {:error, term()}
  def diff(actor_id) do
    with {:ok, stable} <- read_or(stable_path(actor_id), {:unknown_actor, actor_id}),
         {:ok, cand} <- read_or(candidate_path(actor_id), :no_candidate) do
      {:ok,
       summarize(stable, cand)
       |> Map.merge(%{
         actor_id: actor_id,
         sha: fm(cand, "upstream_sha"),
         source: fm(cand, "upstream_source"),
         staged_at: fm(cand, "upstream_at"),
         kept_from_stable: kept_fields(stable, cand),
         branch: @branch,
         would_drop_reviewed: reviewed_drops(stable, cand, SkillForge.local_merges(actor_id))
       })}
    end
  end

  defp kept_fields(stable, cand) do
    {sf, _} = parse(stable)
    {cf, _} = parse(cand)
    sm = Map.new(sf)
    cm = Map.new(cf)

    for k <- @runtime_owned, Map.has_key?(sm, k), Map.get(cm, k) != Map.get(sm, k), do: k
  end

  @spec reviewed_drops(String.t()) :: [map()]
  def reviewed_drops(actor_id) when is_binary(actor_id) do
    with {:ok, stable} <- File.read(stable_path(actor_id)),
         {:ok, cand} <- File.read(candidate_path(actor_id)) do
      reviewed_drops(stable, cand, SkillForge.local_merges(actor_id))
    else
      _ -> []
    end
  end

  @spec reviewed_drops(String.t(), String.t(), [map()]) :: [map()]
  def reviewed_drops(stable, candidate, records)
      when is_binary(stable) and is_binary(candidate) and is_list(records) do
    {_, sb} = parse(stable)
    {_, cb} = parse(candidate)

    records
    |> Enum.filter(&(is_map(&1) and is_binary(&1["section"])))
    |> Enum.reverse()
    |> Enum.uniq_by(& &1["section"])
    |> Enum.reverse()
    |> Enum.filter(fn r ->
      still_served?(r, SkillForge.section_text(sb, r["section"])) and
        dropped_by?(r, SkillForge.section_text(cb, r["section"]))
    end)
    |> Enum.map(
      &%{
        section: &1["section"],
        pipeline: &1["pipeline"],
        merged_at: &1["merged_at"],
        by: &1["by"]
      }
    )
  end

  def reviewed_drops(_stable, _candidate, _records), do: []

  defp still_served?(%{"absent" => true}, {:error, {:section_not_found, _}}), do: true
  defp still_served?(%{"absent" => true}, _), do: false

  defp still_served?(%{"sha" => sha}, {:ok, text}) when is_binary(sha),
    do: SkillForge.section_sha(text) == sha

  defp still_served?(_r, {:error, {:ambiguous_section, _, _}}), do: true
  defp still_served?(_r, _), do: false

  defp dropped_by?(%{"absent" => true}, {:error, {:section_not_found, _}}), do: false
  defp dropped_by?(%{"absent" => true}, _), do: true
  defp dropped_by?(%{"sha" => sha}, {:ok, text}), do: SkillForge.section_sha(text) != sha
  defp dropped_by?(_r, _absent_or_ambiguous), do: true

  defp record_hold(%{actor_id: id, sha: sha, would_drop: drops} = entry, trigger) do
    key = {__MODULE__, :held_noted}
    seen = :persistent_term.get(key, MapSet.new())

    unless MapSet.member?(seen, {id, sha}) do
      :persistent_term.put(key, MapSet.put(seen, {id, sha}))

      EventLog.append(@stream, "soul_sync_held", %{
        actor_id: id,
        sha: sha,
        source: entry[:source],
        trigger: trigger,
        would_drop: drops
      })
    end

    :ok
  end

  @spec pending?(String.t()) :: boolean()
  def pending?(actor_id), do: File.exists?(candidate_path(actor_id))

  @spec pending() :: [map()]
  def pending do
    base = actors_path()

    case File.ls(base) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.filter(&File.exists?(Path.join([base, &1, "versions", "#{@branch}.md"])))
        |> Enum.map(&pending_entry/1)

      _ ->
        []
    end
  end

  defp pending_entry(actor_id) do
    cand = File.read!(candidate_path(actor_id))
    staged_at = fm(cand, "upstream_at")

    age_hours =
      case staged_at && DateTime.from_iso8601(staged_at) do
        {:ok, dt, _} -> DateTime.diff(DateTime.utc_now(), dt, :second) / 3600
        _ -> 0.0
      end

    soul = safe_get_soul(actor_id)
    drops = reviewed_drops(actor_id)

    %{
      actor_id: actor_id,
      held: drops != [],
      would_drop: drops,
      sha: fm(cand, "upstream_sha"),
      source: fm(cand, "upstream_source"),
      staged_at: staged_at,
      age_hours: Float.round(age_hours * 1.0, 1),
      agentic: agentic?(soul),
      tutor: safe_tutor(actor_id),
      governed: governed?(actor_id)
    }
  end

  @spec half_live(String.t()) :: [map()]
  def half_live(baked_root \\ baked_path()) do
    for e <- pending(), e.sha != nil, e.sha == baked_sha(e.actor_id, baked_root) do
      stable = File.read(stable_path(e.actor_id))

      Map.merge(e, %{
        live_version: with({:ok, s} <- stable, do: fm(s, "version"), else: (_ -> nil)),
        live_sha: with({:ok, s} <- stable, do: essence_sha(s), else: (_ -> nil))
      })
    end
  end

  @spec baked_sha(String.t(), String.t()) :: String.t() | nil
  def baked_sha(actor_id, baked_root \\ baked_path()) do
    if Path.expand(baked_root) == Path.expand(actors_path()) do
      nil
    else
      case File.read(Path.join([baked_root, actor_id, "soul.md"])) do
        {:ok, content} -> essence_sha(content)
        _ -> nil
      end
    end
  end

  @spec boot_ingest() :: map() | nil
  def boot_ingest, do: :persistent_term.get({__MODULE__, :boot_ingest}, nil)

  defp record_boot_ingest(outcome, counts, error \\ nil) do
    :persistent_term.put({__MODULE__, :boot_ingest}, %{
      at: DateTime.utc_now() |> DateTime.to_iso8601(),
      outcome: outcome,
      counts: counts,
      error: error
    })
  end

  @spec governed?(String.t()) :: boolean()
  def governed?(actor_id) do
    dir = Path.join([actors_path(), actor_id, "versions"])

    archived? =
      case File.ls(dir) do
        {:ok, files} -> Enum.any?(files, &Regex.match?(~r/^v\d+\.\d+(-demoted)?\.md$/, &1))
        _ -> false
      end

    promoted? =
      case File.read(stable_path(actor_id)) do
        {:ok, c} -> fm(c, "promoted_at") != nil
        _ -> false
      end

    archived? or promoted?
  end

  defp agentic?(nil), do: false

  defp agentic?(soul) do
    case Map.get(soul, :agency_level, Map.get(soul, "agency_level", 0)) do
      n when is_integer(n) -> n >= 1
      s when is_binary(s) -> Integer.parse(s) |> elem(0) >= 1
      _ -> false
    end
  rescue
    _ -> false
  end

  defp safe_get_soul(actor_id) do
    ExpertiseDirectoryServer.get_soul(actor_id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp safe_tutor(actor_id) do
    ExpertiseDirectoryServer.tutor(actor_id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec adopt(String.t(), String.t(), atom(), keyword()) :: {:ok, map()} | {:error, term()}
  def adopt(actor_id, decided_by, route, _opts \\ [])
      when is_binary(actor_id) and is_binary(decided_by) and is_atom(route) do
    spath = stable_path(actor_id)
    cpath = candidate_path(actor_id)

    with {:ok, stable} <- read_or(spath, {:unknown_actor, actor_id}),
         {:ok, cand} <- read_or(cpath, :no_candidate) do
      %{content: merged, kept: kept, module_update: module_update} =
        merge_for_adoption(stable, cand)

      summary = summarize(stable, cand)
      dropped = reviewed_drops(stable, cand, SkillForge.local_merges(actor_id))
      guard = if fm(cand, "upstream_sha") == essence_sha(cand), do: :warn, else: :block

      with :ok <- File.write(cpath, merged),
           {:ok, res} <- SkillForge.execute_merge(actor_id, @branch, guard: guard) do
        module_result = apply_module_update(actor_id, module_update, decided_by)

        payload = %{
          actor_id: actor_id,
          decided_by: decided_by,
          route: to_string(route),
          from_version: String.replace_prefix(res.archived_as, "v", ""),
          new_version: res.new_version,
          archived_as: res.archived_as,
          upstream_sha: fm(cand, "upstream_sha"),
          source: fm(cand, "upstream_source"),
          staged_at: fm(cand, "upstream_at"),
          changed_sections: summary.changed_sections,
          added_sections: summary.added_sections,
          removed_sections: summary.removed_sections,
          frontmatter_changed: summary.frontmatter_changed,
          kept_from_stable: kept,
          module: module_result,
          guard: to_string(guard),
          dropped_reviewed: dropped
        }

        EventLog.append(@stream, "soul_adopted", payload)

        Logger.info(
          "[soul_upstream] #{decided_by} adopted #{actor_id} upstream (#{route}) → v#{res.new_version}"
        )

        {:ok, payload}
      else
        {:error, reason} ->
          EventLog.append(@stream, "soul_adoption_failed", %{
            actor_id: actor_id,
            decided_by: decided_by,
            route: to_string(route),
            reason: inspect(reason)
          })

          {:error, reason}
      end
    end
  end

  @spec merge_for_adoption(String.t(), String.t()) :: %{
          content: String.t(),
          kept: [String.t()],
          module_update: nil | {String.t(), String.t()}
        }
  def merge_for_adoption(stable, cand) do
    {sf, _sb} = parse(stable)
    {cf, cb} = parse(cand)
    sm = Map.new(sf)
    cm = Map.new(cf)

    kept =
      for k <- @runtime_owned, Map.has_key?(sm, k), Map.get(cm, k) != Map.get(sm, k), do: k

    from_stable = for k <- ~w(id module), Map.has_key?(sm, k), do: k

    fields =
      cf
      |> Enum.map(fn {k, block} ->
        cond do
          k in from_stable -> {k, Map.fetch!(sm, k)}
          k in @runtime_owned and Map.has_key?(sm, k) -> {k, Map.fetch!(sm, k)}
          true -> {k, block}
        end
      end)

    missing =
      for {k, block} <- sf, k in @runtime_owned, not Map.has_key?(cm, k), do: {k, block}

    module_update =
      case {scalar(cm, "module"), scalar(sm, "module")} do
        {nil, _} -> nil
        {same, same} -> nil
        {new, old} -> {old, new}
      end

    %{content: render(fields ++ missing, cb), kept: kept, module_update: module_update}
  end

  defp scalar(map, key) do
    case Map.get(map, key) do
      nil ->
        nil

      block ->
        case Regex.run(~r/^#{key}:\s*"?([^"\n]*)"?\s*$/m, block) do
          [_, ""] -> nil
          [_, "null"] -> nil
          [_, v] -> String.trim(v)
          _ -> nil
        end
    end
  end

  defp apply_module_update(_actor_id, nil, _by), do: "unchanged"

  defp apply_module_update(actor_id, {old, new}, decided_by) do
    mod = safe_module(new)

    if mod && Code.ensure_loaded?(mod) do
      case ExpertiseDirectoryServer.governance_update(actor_id, %{module: new}) do
        :ok ->
          EventLog.append(@stream, "soul_module_updated", %{
            actor_id: actor_id,
            from: old,
            to: new,
            decided_by: decided_by
          })

          "updated #{old} → #{new}"

        other ->
          "kept #{old} (governance_update: #{inspect(other)})"
      end
    else
      EventLog.append(@stream, "soul_module_kept", %{
        actor_id: actor_id,
        kept: old,
        candidate: new,
        reason: "not loadable"
      })

      "kept #{old} (candidate #{new} does not load)"
    end
  rescue
    e -> "kept #{old} (#{Exception.message(e)})"
  catch
    :exit, r -> "kept #{old} (exit #{inspect(r)})"
  end

  defp safe_module(name) when is_binary(name) do
    String.to_existing_atom("Elixir." <> String.trim_leading(name, "Elixir."))
  rescue
    ArgumentError -> nil
  end

  @spec route_for(
          String.t() | nil,
          boolean() | nil,
          String.t(),
          String.t() | nil,
          integer() | nil
        ) ::
          {:ok, atom()} | {:error, :not_authorized}
  def route_for(caller, operator?, target, tutor, agency_level) do
    cond do
      operator? == true -> {:ok, :operator}
      is_binary(caller) and caller == target -> {:ok, :self}
      is_binary(caller) and caller != "" and caller == tutor -> {:ok, :tutor}
      caller == "orchestrator" and (agency_level || 0) == 0 -> {:ok, :warden}
      true -> {:error, :not_authorized}
    end
  end

  @spec ingest(String.t(), keyword()) :: map()
  def ingest(baked_root, opts \\ []) do
    reconcile? = Keyword.get(opts, :reconcile, false)
    tool_boot? = Keyword.get(opts, :tool_boot, false) and tool_boot_enabled?()
    writable = actors_path()

    ids =
      case File.ls(baked_root) do
        {:ok, entries} ->
          entries
          |> Enum.sort()
          |> Enum.filter(fn id ->
            File.exists?(Path.join([baked_root, id, "soul.md"])) and
              File.exists?(Path.join([writable, id, "soul.md"]))
          end)

        _ ->
          []
      end

    outcomes =
      Enum.map(ids, fn id ->
        content = File.read!(Path.join([baked_root, id, "soul.md"]))

        case stage(id, content, source: "baked") do
          {:ok, :unchanged} ->
            {id, :unchanged}

          {:ok, :already_staged} ->
            {id, :already_staged}

          {:ok, %{}} ->
            if reconcile? and not governed?(id) do
              case adopt(id, "system:reconcile", :reconcile_boot) do
                {:ok, _} -> {id, :adopted}
                {:error, r} -> {id, {:adopt_failed, r}}
              end
            else
              {id, :staged}
            end

          {:error, r} ->
            {id, {:error, r}}
        end
      end)
      |> Enum.map(fn
        {id, outcome} when tool_boot? and outcome in [:staged, :already_staged] ->
          if tool_actor?(id), do: {id, adopt_tool_at_boot(id, outcome)}, else: {id, outcome}

        other ->
          other
      end)

    counts =
      Enum.reduce(
        outcomes,
        %{
          unchanged: 0,
          already_staged: 0,
          staged: 0,
          adopted: 0,
          tool_adopted: 0,
          held: 0,
          failed: 0
        },
        fn
          {_, :unchanged}, acc -> Map.update!(acc, :unchanged, &(&1 + 1))
          {_, :already_staged}, acc -> Map.update!(acc, :already_staged, &(&1 + 1))
          {_, :staged}, acc -> Map.update!(acc, :staged, &(&1 + 1))
          {_, :adopted}, acc -> Map.update!(acc, :adopted, &(&1 + 1))
          {_, {:tool_adopted, _}}, acc -> Map.update!(acc, :tool_adopted, &(&1 + 1))
          {_, {:held, _}}, acc -> Map.update!(acc, :held, &(&1 + 1))
          _, acc -> Map.update!(acc, :failed, &(&1 + 1))
        end
      )

    result = %{
      counts: counts,
      reconcile: reconcile?,
      tool_boot: tool_boot?,
      staged: for({id, :staged} <- outcomes, do: id),
      adopted: for({id, :adopted} <- outcomes, do: id),
      tool_adopted: for({id, {:tool_adopted, _}} <- outcomes, do: id),
      held: for({id, {:held, _}} <- outcomes, do: id),
      tool_adoptions:
        for(
          {_, {:tool_adopted, p}} <- outcomes,
          do:
            Map.take(p, [
              :actor_id,
              :decided_by,
              :route,
              :from_version,
              :new_version,
              :upstream_sha,
              :changed_sections
            ])
        ),
      failed:
        for(
          {id, {kind, r}} <- outcomes,
          kind not in [:tool_adopted, :held],
          do: %{actor_id: id, reason: inspect(r)}
        )
    }

    if counts.staged + counts.adopted + counts.tool_adopted + counts.failed > 0 do
      EventLog.append(@stream, "soul_upstream_ingest", Map.put(result, :baked_root, baked_root))
    end

    Logger.info(
      "[soul_upstream] ingest #{inspect(counts)} (reconcile=#{reconcile?}, tool_boot=#{tool_boot?})"
    )

    result
  end

  defp tool_boot_enabled?,
    do: Application.get_env(:crane, :soul_upstream_tool_boot_adopt, true) == true

  @spec tool_actor?(String.t()) :: boolean()
  def tool_actor?(actor_id) do
    case File.read(stable_path(actor_id)) do
      {:ok, stable} ->
        type = (fm(stable, "type") || "") |> String.trim()
        agency = (fm(stable, "agency_level") || "0") |> String.trim()
        type == "tool" and agency == "0"

      _ ->
        false
    end
  end

  defp adopt_tool_at_boot(id, outcome) do
    cond do
      not pending?(id) ->
        outcome

      (drops = reviewed_drops(id)) != [] ->
        record_hold(%{pending_entry(id) | would_drop: drops}, "tool_boot")
        {:held, drops}

      config().mode != :enact ->
        entry = pending_entry(id)

        EventLog.append(
          @stream,
          "soul_sync_would_adopt",
          Map.merge(entry, %{
            mode: to_string(config().mode),
            route: "warden",
            trigger: "tool_boot"
          })
        )

        outcome

      true ->
        case adopt(id, "system:tool_boot", :warden) do
          {:ok, payload} -> {:tool_adopted, payload}
          {:error, r} -> {:tool_adopt_failed, r}
        end
    end
  end

  @spec ingest_baked() :: map() | :skipped
  def ingest_baked do
    baked = baked_path()
    writable = actors_path()

    if baked != writable and File.dir?(baked) and File.dir?(writable) do
      marker = Path.join(writable, @marker)
      reconcile? = not File.exists?(marker)
      result = ingest(baked, reconcile: reconcile?, tool_boot: true)

      if reconcile? do
        File.write(marker, DateTime.utc_now() |> DateTime.to_iso8601())
      end

      record_boot_ingest("done", result.counts)
      result
    else
      record_boot_ingest("skipped", nil)
      :skipped
    end
  rescue
    e ->
      Logger.warning("[soul_upstream] ingest_baked failed: #{Exception.message(e)}")
      record_boot_ingest("failed", nil, Exception.message(e))
      :skipped
  end

  def config do
    %{
      grace_hours: Application.get_env(:crane, :soul_upstream_grace_hours, 24),
      agentic_grace_hours: Application.get_env(:crane, :soul_upstream_agentic_grace_hours, 168),
      mode: Application.get_env(:crane, :soul_upstream_sync_mode, :enact)
    }
  end

  @spec due?(map(), map()) :: boolean()
  def due?(%{age_hours: age, agentic: agentic?}, cfg) do
    grace = if agentic?, do: cfg.agentic_grace_hours, else: cfg.grace_hours
    age >= grace
  end

  @spec tick() :: map()
  def tick do
    cfg = config()

    examined =
      case File.ls(actors_path()) do
        {:ok, entries} -> length(entries)
        {:error, reason} -> raise "actors path #{actors_path()} unreadable: #{inspect(reason)}"
      end

    all = pending()

    {held, adoptable} =
      all |> Enum.filter(&due?(&1, cfg)) |> Enum.split_with(&(&1[:held] == true))

    Enum.each(held, &record_hold(&1, "sync_pass"))
    due = Enum.take(adoptable, @max_per_tick)

    results =
      Enum.map(due, fn entry ->
        case cfg.mode do
          :enact ->
            case adopt(entry.actor_id, "system:sync_pass", :sync_pass) do
              {:ok, _} -> {entry.actor_id, :adopted}
              {:error, r} -> {entry.actor_id, {:failed, r}}
            end

          _ ->
            EventLog.append(
              @stream,
              "soul_sync_would_adopt",
              Map.put(entry, :mode, to_string(cfg.mode))
            )

            {entry.actor_id, :would_adopt}
        end
      end)

    summary = %{
      examined: examined,
      pending: length(all),
      due: length(due),
      held: Enum.map(held, & &1.actor_id),
      adopted: for({id, :adopted} <- results, do: id),
      would_adopt: for({id, :would_adopt} <- results, do: id),
      failed: for({id, {:failed, r}} <- results, do: %{actor_id: id, reason: inspect(r)}),
      mode: to_string(cfg.mode)
    }

    if due != [], do: EventLog.append(@stream, "soul_sync_pass", summary)
    summary
  rescue
    e ->
      Logger.warning("[soul_upstream] tick failed: #{Exception.message(e)}")

      %{
        pending: 0,
        due: 0,
        adopted: [],
        would_adopt: [],
        failed: [],
        mode: "error",
        examined: 0,
        error: Exception.message(e)
      }
  catch
    :exit, reason ->
      Logger.warning("[soul_upstream] tick exited: #{inspect(reason)}")

      %{
        pending: 0,
        due: 0,
        adopted: [],
        would_adopt: [],
        failed: [],
        mode: "error",
        examined: 0,
        error: "exit: #{inspect(reason)}"
      }
  end

  @spec notice(String.t()) :: String.t() | nil
  def notice(actor_id) do
    own =
      if pending?(actor_id) do
        case diff(actor_id) do
          {:ok, d} ->
            cfg = config()

            grace =
              if agentic?(safe_get_soul(actor_id)),
                do: cfg.agentic_grace_hours,
                else: cfg.grace_hours

            closing =
              case d.would_drop_reviewed do
                [] ->
                  "when you judge it right — it is adopted for you after #{grace} h."

                drops ->
                  "only if you accept losing that: it would DROP your reviewed change to " <>
                    Enum.map_join(drops, "; ", fn x ->
                      "#{x.section} (merged #{String.slice(x.merged_at || "?", 0, 10)}, pipeline #{x.pipeline || "none"})"
                    end) <> ", so it will NOT be adopted for you."
              end

            "SOUL UPDATE STAGED: a newer version of your own soul.md is waiting (upstream #{d.sha || "?"}, " <>
              "from #{d.source || "?"}, staged #{d.staged_at || "?"}; " <>
              describe_changes(d) <>
              "). It is NOT live until adopted. " <>
              "Read it with soul_sync action=diff actor_id=#{actor_id}; bring it live with " <>
              "soul_sync action=adopt actor_id=#{actor_id} " <> closing

          _ ->
            nil
        end
      end

    wards =
      safe_wards(actor_id)
      |> Enum.filter(&pending?/1)

    ward_line =
      if wards != [] do
        "Staged soul updates for actors you tutor: #{Enum.join(wards, ", ")} — " <>
          "soul_sync action=diff / action=adopt actor_id=<ward>."
      end

    case Enum.reject([own, ward_line], &is_nil/1) do
      [] -> nil
      lines -> Enum.join(lines, "\n")
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp describe_changes(d) do
    parts =
      [
        if(d.changed_sections != [], do: "changed: #{Enum.join(d.changed_sections, ", ")}"),
        if(d.added_sections != [], do: "added: #{Enum.join(d.added_sections, ", ")}"),
        if(d.removed_sections != [], do: "removed: #{Enum.join(d.removed_sections, ", ")}"),
        if(d.frontmatter_changed != [],
          do: "frontmatter: #{Enum.join(d.frontmatter_changed, ", ")}"
        )
      ]
      |> Enum.reject(&is_nil/1)

    lines = "body #{d.body_lines.stable} → #{d.body_lines.candidate} lines"
    Enum.join([lines | parts], "; ")
  end

  defp safe_wards(actor_id) do
    ExpertiseDirectoryServer.wards(actor_id)
  rescue
    e ->
      Crane.FailSoft.record("soul_upstream.safe_wards", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("soul_upstream.safe_wards", {:exit, reason})
      []
  end
end
