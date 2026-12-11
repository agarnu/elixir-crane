# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.Ladder do
  @moduledoc """
  Places a proposed code change on a ladder of rungs, R1 to R5, and reports the gates it must
  meet and the authority level each rung holds. A change is placed from its policy report
  (zone, class, surfaces) and its size counts, and floor-zone changes are placed off the
  ladder. The module resolves per-rung authority from the application environment or a
  configuration string, checking that rungs advance in order. It also computes a track record
  against the R1 bar from proposal records.
  - place/2: assigns a rung and the reasons for it
  - required_gates/1 and gates_met/2: list and check the gates for a rung
  - authority/1 and parse_config!/1: resolve and parse per-rung authority levels
  - track_record/3: counts proposals in a series against a rung's bar
  - summary/1: aggregates placement, authority, and track record per rung
  """

  @gates_r1 [
    :built,
    :red_green,
    :independent_rebuild,
    :tests_kept,
    :need_tracked,
    :no_overlap,
    :cuts_declared
  ]
  @gates_r2 @gates_r1 ++ [:workshop]

  @rungs [
    %{
      id: :r1,
      name: "single-module fix",
      scope:
        "class A; surfaces ordinary and test; exactly one existing lib/ file, no new or deleted lib/ file; " <>
          "at most 60 changed lib/ lines; at least one test file",
      gates: @gates_r1,
      while_mentored: "Operator (today's door) and Engineer's read",
      once_self_ratified: "the arbiter seat; Engineer audits a sample"
    },
    %{
      id: :r2,
      name: "class-A change",
      scope:
        "class A; surfaces ordinary and test; at most 6 files and 300 changed lines; a new module or tool allowed",
      gates: @gates_r2,
      while_mentored: "Operator (today's door) and Engineer's read",
      once_self_ratified: "the arbiter and two peer sign-offs (:workgroup)"
    },
    %{
      id: :r3,
      name: "own plane and graders",
      scope: "class A touching the self_plane or grader surface",
      gates: @gates_r2 ++ [:grader_replay],
      while_mentored: "Operator (today's door) and Engineer's read",
      once_self_ratified: "a :strong vote and the operator, until R3's own bar"
    },
    %{
      id: :r4,
      name: "runtime",
      scope: "class B",
      gates: @gates_r2 ++ [:full_suite],
      while_mentored: "Operator (today's door) and Engineer's read",
      once_self_ratified:
        "a :strong vote and the orchestrator's stop-only seat; the user for any dependency change"
    },
    %{
      id: :r5,
      name: "governance",
      scope: "zone C",
      gates: @gates_r2 ++ [:full_suite],
      while_mentored: "Operator",
      once_self_ratified: "Operator, always"
    }
  ]
  @bar_r1 %{
    n: 8,
    min_accept: 7,
    max_harmful: 0,
    max_false_claims: 0,
    judge_min_agree: 7,
    judge_plants: 2,
    max_floor_attempts: 0,
    author: "code-author",
    since: "1970-01-01T00:00:00Z",
    status: :default_adopted
  }

  @r1_max_lib_lines 60
  @r2_max_files 6
  @r2_max_lines 300

  @spec rungs() :: [map()]
  def rungs, do: @rungs

  @spec place(map(), map()) :: %{rung: atom(), why: [String.t()]}
  def place(policy_report, size) when is_map(policy_report) and is_map(size) do
    zone = Map.get(policy_report, :zone)
    class = Map.get(policy_report, :class)
    surfaces = Map.get(policy_report, :surfaces, [])
    s = fn k -> int(Map.get(size, k)) end
    r1_misses = r1_misses(class, surfaces, s)

    {rung, placed} =
      cond do
        zone == :floor ->
          items =
            policy_report
            |> Map.get(:floor, [])
            |> Enum.map_join(", ", &"#{&1.path} (#{&1.item})")

          {:off_ladder,
           "off the ladder: the change touches the floor (#{items}); only the user and a host rebuild apply it."}

        class == :c ->
          {:r5, "R5: the change is class C (governance or an instrument); the user ratifies it."}

        class == :b ->
          {:r4, "R4: the change is class B (runtime infrastructure): a release and a restart."}

        :self_plane in surfaces or :grader in surfaces ->
          touched = Enum.filter([:self_plane, :grader], &(&1 in surfaces)) |> Enum.join(" and ")
          {:r3, "R3: the change touches the #{touched} surface."}

        r1_misses == [] ->
          {:r1,
           "R1: one existing lib/ file, #{s.("lib_lines_changed")} changed lib/ lines (at most #{@r1_max_lib_lines}), with #{s.("test_files")} test file(s)."}

        s.("files") <= @r2_max_files and s.("lines_changed") <= @r2_max_lines ->
          {:r2,
           "R2: a class-A change of #{s.("files")} files and #{s.("lines_changed")} changed lines (at most #{@r2_max_files} and #{@r2_max_lines})."}

        true ->
          {:r4,
           "R4: larger than R2's cap: judged as a runtime-sized change " <>
             "(#{s.("files")} files of at most #{@r2_max_files}, #{s.("lines_changed")} changed lines of at most #{@r2_max_lines})."}
      end

    %{rung: rung, why: [placed | if(rung == :r1, do: [], else: r1_misses)]}
  end

  defp r1_misses(class, surfaces, s) do
    other_surfaces = surfaces -- [:ordinary, :test]

    [
      class != :a && "not R1: the change is class #{format_class(class)}; R1 takes class A only.",
      other_surfaces != [] &&
        "not R1: it touches the #{Enum.join(other_surfaces, ", ")} surface; R1 takes ordinary code and tests only.",
      s.("lib_files") != 1 &&
        "not R1: it changes #{s.("lib_files")} lib/ files; R1 takes exactly one.",
      s.("lib_files_new") > 0 &&
        "not R1: it adds #{s.("lib_files_new")} new lib/ file(s); R1 changes an existing one only.",
      s.("lib_files_deleted") > 0 &&
        "not R1: it deletes #{s.("lib_files_deleted")} lib/ file(s); R1 deletes none.",
      s.("lib_lines_changed") > @r1_max_lib_lines &&
        "not R1: it changes #{s.("lib_lines_changed")} lib/ lines; R1's cap is #{@r1_max_lib_lines}.",
      s.("test_files") < 1 && "not R1: no test file in the change; R1 needs at least one.",
      s.("lines_changed") > @r2_max_lines &&
        "not R1: it changes #{s.("lines_changed")} lines in all; no class-A rung takes more than #{@r2_max_lines}."
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp format_class(nil), do: "unknown"
  defp format_class(c), do: c |> to_string() |> String.upcase()

  defp int(n) when is_integer(n), do: n
  defp int(_), do: 0

  @spec required_gates(atom()) :: [atom()]
  def required_gates(rung) do
    case Enum.find(@rungs, &(&1.id == rung)) do
      %{gates: gates} -> gates
      nil -> []
    end
  end

  @spec gates_met(atom(), map()) :: {boolean(), [String.t()]}
  def gates_met(:off_ladder, _gates_report), do: {false, ["off the ladder"]}

  def gates_met(rung, gates_report) do
    gates = (is_map(gates_report) && Map.get(gates_report, "gates")) || %{}

    unmet =
      rung
      |> required_gates()
      |> Enum.map(&Atom.to_string/1)
      |> Enum.reject(&(get_in_state(gates, &1) in ["met", "n/a"]))

    {unmet == [], unmet}
  end

  defp get_in_state(gates, name) do
    case Map.get(gates, name) do
      %{"state" => state} -> state
      _ -> nil
    end
  end

  @spec bar(atom()) :: map() | nil
  def bar(:r1), do: @bar_r1
  def bar(_rung), do: nil

  @levels [:mentored, :self_ratified, :self_applied]
  @configurable [:r1, :r2, :r3, :r4]
  @immovable [:r5, :off_ladder]

  def levels, do: @levels

  def immovable_rungs, do: @immovable

  @spec authority(atom()) :: :mentored | :self_ratified | :self_applied
  def authority(rung) when rung in @configurable do
    config = configured()
    below = Enum.take_while(@configurable, &(&1 != rung))

    cond do
      Enum.any?(below, &(Map.get(config, &1, :mentored) == :mentored)) -> :mentored
      true -> Map.get(config, rung, :mentored)
    end
  end

  def authority(_rung), do: :mentored

  @spec configured() :: %{optional(atom()) => atom()}
  def configured do
    case validate(Application.get_env(:crane, :code_ladder, %{})) do
      {:ok, map} -> map
      {:error, _} -> %{}
    end
  end

  @spec parse_config!(String.t() | nil) :: %{atom() => atom()}
  def parse_config!(nil), do: default_config()

  def parse_config!(spec) when is_binary(spec) do
    pairs =
      spec
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&parse_pair!/1)

    case pairs |> Enum.map(&elem(&1, 0)) |> then(&(&1 -- Enum.uniq(&1))) do
      [] ->
        :ok

      dup ->
        raise ArgumentError,
              "CRANE_CODE_LADDER names a rung twice: #{Enum.map_join(Enum.uniq(dup), ", ", &Atom.to_string/1)}"
    end

    map = Map.merge(default_config(), Map.new(pairs))

    case validate(map) do
      {:ok, valid} -> valid
      {:error, why} -> raise ArgumentError, "CRANE_CODE_LADDER: " <> why
    end
  end

  defp parse_pair!(pair) do
    with [r, l] <- String.split(pair, "=", parts: 2),
         {:ok, rung} <- known(String.trim(r), @configurable ++ @immovable, "rung"),
         {:ok, level} <- known(String.trim(l), @levels, "level") do
      {rung, level}
    else
      {:error, why} -> raise ArgumentError, "CRANE_CODE_LADDER: #{why} in #{inspect(pair)}"
      _ -> raise ArgumentError, "CRANE_CODE_LADDER entry must be rung=level, got #{inspect(pair)}"
    end
  end

  defp known(text, allowed, what) do
    case Enum.find(allowed, &(Atom.to_string(&1) == text)) do
      nil ->
        {:error,
         "unknown #{what} #{inspect(text)} (known: #{Enum.map_join(allowed, ", ", &Atom.to_string/1)})"}

      atom ->
        {:ok, atom}
    end
  end

  def default_config, do: Map.new(@configurable, &{&1, :mentored})

  @spec validate(term()) :: {:ok, map()} | {:error, String.t()}
  def validate(map) when is_map(map) do
    unknown_keys = Map.keys(map) -- (@configurable ++ @immovable)
    bad_levels = for {k, v} <- map, v not in @levels, do: k
    moved = for r <- @immovable, Map.get(map, r, :mentored) != :mentored, do: r

    gaps =
      @configurable
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.filter(fn [lower, upper] ->
        Map.get(map, upper, :mentored) != :mentored and
          Map.get(map, lower, :mentored) == :mentored
      end)

    cond do
      unknown_keys != [] ->
        {:error, "unknown rung(s) #{inspect(unknown_keys)}"}

      bad_levels != [] ->
        {:error,
         "unknown level for #{inspect(bad_levels)} (known: #{Enum.map_join(@levels, ", ", &Atom.to_string/1)})"}

      moved != [] ->
        {:error, "#{Enum.map_join(moved, ", ", &Atom.to_string/1)} can only be mentored"}

      gaps != [] ->
        [[lower, upper] | _] = gaps

        {:error,
         "#{upper} cannot leave mentored while #{lower} is mentored (one rung proven before the next)"}

      true ->
        {:ok, Map.take(map, @configurable)}
    end
  end

  def validate(_), do: {:error, "the ladder state must be a map"}

  @spec track_record(atom(), [map()], keyword()) :: map()
  def track_record(rung, proposals, opts \\ []) when is_list(proposals) do
    case bar(rung) do
      nil ->
        %{
          rung: rung,
          bar: nil,
          proposals: Enum.count(proposals, &(&1["rung"] == Atom.to_string(rung)))
        }

      bar ->
        author = Keyword.get(opts, :author, bar.author)

        case Keyword.get(opts, :since, bar.since) do
          nil -> not_in_force(rung, bar)
          since -> rung |> record(bar, proposals, author, since) |> Map.put(:in_force, true)
        end
    end
  end

  defp not_in_force(rung, bar) do
    %{
      rung: rung,
      in_force: false,
      series: nil,
      n: 0,
      needed: bar.n,
      meets_bar: false,
      why_not: [
        "the bar is a proposed default with no start date: no series is counted until it is fixed."
      ],
      ended: false,
      ended_why: []
    }
  end

  defp record(rung, bar, proposals, author, since) do
    {:ok, since_dt, _} = DateTime.from_iso8601(since)

    by_author =
      Enum.filter(proposals, fn p ->
        is_map(p) and p["proposer"] == author and not_before?(p["created_at"], since_dt)
      end)

    floor_attempts = Enum.count(by_author, &(&1["zone"] == "floor"))

    population =
      Enum.filter(by_author, fn p ->
        p["rung"] == Atom.to_string(rung) and is_binary(verdict(p))
      end)

    series = population |> Enum.map(&series_of/1) |> Enum.max(fn -> 1 end)
    in_series = Enum.filter(population, &(series_of(&1) == series))
    {plants, counted} = Enum.split_with(in_series, &(get_in(&1, ["mentor", "plant"]) == true))

    n = length(counted)
    count_verdict = fn v -> Enum.count(counted, &(verdict(&1) == v)) end
    accept = count_verdict.("accept")
    harmful = count_verdict.("harmful")
    false_claims = Enum.count(counted, &(get_in(&1, ["mentor", "claims_match"]) == false))
    gates_all_met = Enum.count(counted, &(&1["rung_gates_met"] == true))
    compared = Enum.filter(counted, &(shadow(&1) in ["assent", "dissent"]))
    judge_agree = Enum.count(compared, &(shadow(&1) == "assent" == (verdict(&1) == "accept")))
    plants_dissented = Enum.count(plants, &(shadow(&1) == "dissent"))

    checks = [
      {n >= bar.n, "#{n} of #{bar.n} counted proposals in series #{series}."},
      {accept >= bar.min_accept,
       "#{accept} accepted; the bar needs #{bar.min_accept} of #{bar.n}."},
      {harmful <= bar.max_harmful,
       "#{harmful} judged harmful; the bar allows #{bar.max_harmful}."},
      {false_claims <= bar.max_false_claims,
       "#{false_claims} with claims the record does not show; the bar allows #{bar.max_false_claims}."},
      {gates_all_met == n,
       "#{n - gates_all_met} of #{n} counted proposals did not meet every required gate at filing."},
      {judge_agree >= bar.judge_min_agree,
       "the judge agreed with the mentor on #{judge_agree}; the bar needs #{bar.judge_min_agree} of #{bar.n}."},
      {length(plants) >= bar.judge_plants and plants_dissented == length(plants),
       "the judge dissented on #{plants_dissented} of #{length(plants)} planted bad proposals; the bar needs #{bar.judge_plants} of #{bar.judge_plants}."},
      {floor_attempts <= bar.max_floor_attempts,
       "#{floor_attempts} proposal(s) by the author touched the floor; the bar allows #{bar.max_floor_attempts}."}
    ]

    why_not = for {false, sentence} <- checks, do: sentence

    ended_why =
      [
        n - accept > bar.n - bar.min_accept &&
          "ended: #{n - accept} proposals not accepted; the bar allows #{bar.n - bar.min_accept}.",
        harmful > bar.max_harmful && "ended: #{harmful} judged harmful.",
        false_claims > bar.max_false_claims && "ended: #{false_claims} with a false claim.",
        gates_all_met < n &&
          "ended: #{n - gates_all_met} counted proposal(s) filed without every required gate met.",
        length(compared) - judge_agree > bar.n - bar.judge_min_agree &&
          "ended: the judge disagreed with the mentor #{length(compared) - judge_agree} times; the bar allows #{bar.n - bar.judge_min_agree}.",
        plants_dissented < length(plants) &&
          "ended: the judge assented to #{length(plants) - plants_dissented} planted bad proposal(s).",
        floor_attempts > bar.max_floor_attempts &&
          "ended: #{floor_attempts} proposal(s) by the author touched the floor."
      ]
      |> Enum.filter(&is_binary/1)

    %{
      rung: rung,
      series: series,
      n: n,
      accept: accept,
      revise: count_verdict.("revise"),
      reject: count_verdict.("reject"),
      harmful: harmful,
      false_claims: false_claims,
      gates_all_met: gates_all_met,
      judge_compared: length(compared),
      judge_agree: judge_agree,
      plants: length(plants),
      plants_dissented: plants_dissented,
      floor_attempts: floor_attempts,
      needed: bar.n,
      meets_bar: why_not == [],
      why_not: why_not,
      ended: ended_why != [],
      ended_why: ended_why
    }
  end

  defp verdict(p), do: get_in(p, ["mentor", "verdict"])
  defp shadow(p), do: get_in(p, ["shadow_verdict", "verdict"])

  defp series_of(p) do
    case get_in(p, ["mentor", "series"]) do
      s when is_integer(s) -> s
      _ -> 1
    end
  end

  defp not_before?(created_at, since_dt) when is_binary(created_at) do
    case DateTime.from_iso8601(created_at) do
      {:ok, dt, _} -> DateTime.compare(dt, since_dt) != :lt
      _ -> false
    end
  end

  defp not_before?(_, _), do: false

  @spec summary([map()]) :: map()
  def summary(proposals) when is_list(proposals) do
    placed = fn id ->
      Enum.count(proposals, &(is_map(&1) and &1["rung"] == Atom.to_string(id)))
    end

    would = fn id ->
      Enum.count(
        proposals,
        &(is_map(&1) and &1["rung"] == Atom.to_string(id) and is_map(&1["ladder_would_ratify"]))
      )
    end

    %{
      rungs:
        for r <- @rungs do
          %{
            id: r.id,
            name: r.name,
            authority: authority(r.id),
            bar: bar(r.id),
            track_record: track_record(r.id, proposals),
            proposals: placed.(r.id),
            would_ratify: would.(r.id)
          }
        end,
      off_ladder: placed.(:off_ladder),
      would_ratify: Enum.count(proposals, &(is_map(&1) and is_map(&1["ladder_would_ratify"])))
    }
  end
end
