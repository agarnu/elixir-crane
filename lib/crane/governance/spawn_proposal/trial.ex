# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.SpawnProposal.Trial do
  @moduledoc """
  Grades spawn acceptance trials, the repeated checks that decide whether a proposed spawn
  meets its stated acceptance criteria. It normalizes acceptance cases from a form, validates
  them, and fingerprints the case set with a truncated SHA-256 hash. Grading is
  substring-based: expected alternatives are separated by a pipe, and must-not phrases are
  matched against output. It also finds job, pipeline, and task identifiers quoted in a goal
  that appear in the soul text, and turns per-trial results into a verdict.
  - trials/0 and passes/0 read application config with defaults of 5 and 4; passes never
    exceeds trials.
  - cases/1 normalizes the form's acceptance_cases, or falls back to the single acceptance_*
    fields.
  - case_problems/1 reports empty goals or expectations and phrases longer than 8 words.
  - bar/3 maps trial results to passed, failed, or pending.
  """

  @max_words 8
  @default_trials 5
  @default_passes 4
  @max_case_steps 40
  @id_re ~r/\b(?:job-\d+-[0-9a-f]{6}|pipe-[a-z_]+-[0-9a-f]{8}|task-\d+)\b/u

  @type case_t :: %{required(String.t()) => term()}

  @spec trials() :: pos_integer()
  def trials,
    do:
      positive(
        Application.get_env(:crane, :spawn_acceptance_trials, @default_trials),
        @default_trials
      )

  @spec passes() :: pos_integer()
  def passes,
    do:
      min(
        positive(
          Application.get_env(:crane, :spawn_acceptance_passes, @default_passes),
          @default_passes
        ),
        trials()
      )

  @spec cases(map()) :: [case_t()]
  def cases(form) when is_map(form) do
    raw =
      case form["acceptance_cases"] do
        [_ | _] = list ->
          list

        _ ->
          [
            %{
              "goal" => form["acceptance_goal"],
              "expect" => form["acceptance_expect"],
              "must_not" => form["acceptance_must_not"],
              "routing_profile" => form["acceptance_routing_profile"],
              "max_steps" => form["acceptance_max_steps"]
            }
          ]
      end

    raw
    |> Enum.filter(&is_map/1)
    |> Enum.map(&normalize/1)
    |> Enum.reject(&(&1["goal"] == ""))
  end

  def cases(_), do: []

  @spec case_at(map(), non_neg_integer()) :: case_t() | nil
  def case_at(form, index) when is_integer(index) and index >= 0 do
    case cases(form) do
      [] -> nil
      cs -> Enum.at(cs, rem(index, length(cs)))
    end
  end

  @spec form_sha(map()) :: String.t()
  def form_sha(form) do
    form
    |> cases()
    |> Enum.map_join("\x1e", fn c ->
      Enum.join(
        [
          c["goal"],
          c["expect"],
          Enum.join(c["must_not"], "\x1d"),
          c["routing_profile"] || "",
          to_string(c["max_steps"] || "")
        ],
        "\x1f"
      )
    end)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end

  @spec alternatives(term()) :: [String.t()]
  def alternatives(expect) do
    expect
    |> to_string()
    |> String.split("|")
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
  end

  @spec expected?(String.t(), term()) :: boolean()
  def expected?(text, expect) do
    case alternatives(expect) do
      [] -> false
      alts -> Enum.any?(alts, &String.contains?(String.downcase(to_string(text)), &1))
    end
  end

  @spec must_not(term()) :: [String.t()]
  def must_not(l) when is_list(l), do: l |> Enum.flat_map(&must_not/1) |> Enum.uniq()
  def must_not(s) when is_binary(s), do: alternatives(s)
  def must_not(_), do: []

  @spec contradictions(String.t(), [String.t()]) :: [String.t()]
  def contradictions(text, phrases) do
    t = String.downcase(to_string(text))
    Enum.filter(phrases, &String.contains?(t, &1))
  end

  @spec phrase_problems(String.t(), [String.t()]) :: [String.t()]
  def phrase_problems(field, phrases) do
    for p <- phrases, (w = length(String.split(p, ~r/\s+/, trim: true))) > @max_words do
      "#{field} '#{String.slice(p, 0, 60)}…' is #{w} words; the grade is a substring, so name a phrase of at most #{@max_words} words"
    end
  end

  @spec case_problems(term()) :: [String.t()]
  def case_problems(cases) when is_list(cases) and cases != [] do
    cases
    |> Enum.with_index(1)
    |> Enum.flat_map(fn
      {c, i} when is_map(c) ->
        c = normalize(c)

        [
          c["goal"] == "" && "case #{i}: goal is empty",
          alternatives(c["expect"]) == [] &&
            "case #{i}: expect is empty — an empty expectation verifies nothing"
        ]
        |> Enum.filter(&is_binary/1)
        |> Kernel.++(phrase_problems("case #{i} expect", alternatives(c["expect"])))
        |> Kernel.++(phrase_problems("case #{i} must_not", c["must_not"]))

      {_, i} ->
        ["case #{i} is not a map of goal/expect/must_not"]
    end)
  end

  def case_problems(_), do: ["acceptance_cases must be a non-empty list of cases"]

  @spec quoted_ids(String.t(), String.t()) :: [String.t()]
  def quoted_ids(goal, soul_body) when is_binary(goal) and is_binary(soul_body) do
    @id_re
    |> Regex.scan(goal)
    |> Enum.map(&hd/1)
    |> Enum.uniq()
    |> Enum.filter(&String.contains?(soul_body, &1))
  end

  def quoted_ids(_, _), do: []

  @spec bar([map()], pos_integer(), pos_integer()) :: %{
          verdict: :passed | :failed | :pending,
          passes: non_neg_integer(),
          fails: non_neg_integer(),
          k: pos_integer(),
          n: pos_integer(),
          counted: non_neg_integer()
        }
  def bar(results, k \\ passes(), n \\ trials()) do
    counted = Enum.take(results, n)
    passes = Enum.count(counted, &(&1[:passed] == true or &1["passed"] == true))
    fails = length(counted) - passes

    verdict =
      cond do
        passes >= k -> :passed
        fails > n - k -> :failed
        true -> :pending
      end

    %{verdict: verdict, passes: passes, fails: fails, k: k, n: n, counted: length(counted)}
  end

  defp normalize(c) do
    c = Map.new(c, fn {k, v} -> {to_string(k), v} end)

    %{
      "goal" => c["goal"] |> to_s() |> String.trim(),
      "expect" => c["expect"] |> to_s() |> String.trim(),
      "must_not" => must_not(c["must_not"]),
      "routing_profile" => blank(c["routing_profile"]),
      "max_steps" => steps(c["max_steps"])
    }
  end

  defp steps(n) when is_integer(n) and n >= 1, do: min(n, @max_case_steps)

  defp steps(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, ""} -> steps(n)
      _ -> nil
    end
  end

  defp steps(_), do: nil

  defp blank(nil), do: nil

  defp blank(v) do
    case v |> to_string() |> String.trim() do
      "" -> nil
      s -> s
    end
  end

  defp to_s(nil), do: ""
  defp to_s(v) when is_binary(v), do: v
  defp to_s(v), do: to_string(v)

  defp positive(n, _) when is_integer(n) and n >= 1, do: n
  defp positive(_, default), do: default
end
