# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.Gates do
  @moduledoc """
  Evaluates a code proposal against a fixed set of named verification gates and reports each
  gate's state and evidence. It reads the proposal's filed build record, file baselines, and
  open proposals through replaceable lookup functions, so the checks can run with substituted
  sources. The module owns the gate names and the rules that decide each gate's state, but not
  the builds or proposals themselves. The full_suite gate is always reported as unmet here,
  because its receipt comes from elsewhere.
  - names/0 lists the gate names.
  - grader_paths/0 lists the grader source paths.
  - report/2 builds the gate map, size, and timestamp for one proposal.
  - states/1 reduces a report to a map of gate name to state.
  """

  alias Crane.Code.{Builder, Source}
  alias Crane.Governance.CodeProposal

  @gate_names ~w(built red_green independent_rebuild tests_kept need_tracked no_overlap cuts_declared grader_replay workshop full_suite)
  @passed ~w(passed passed_with_baseline_failures)
  @open_statuses ~w(proposed held ratified)
  @graders ~w(lib/crane/jobs/report_check.ex lib/crane/jobs/verification_gate.ex lib/crane/jobs/done_status.ex
              lib/crane/improvement/reply_audit.ex lib/crane/improvement/cycle_grounding.ex lib/crane/improvement/trigger_grade.ex)

  def names, do: @gate_names

  def grader_paths, do: @graders

  @spec report(map(), keyword()) :: map()
  def report(proposal, opts \\ []) when is_map(proposal) do
    s = seams(opts)
    files = proposal["files"] || []
    baselines = Map.new(files, fn f -> {f["path"], safe_baseline(s.baseline, f["path"])} end)
    build = fetch_build(proposal, s.build_fetch)
    size = size(files, baselines)

    gates = %{
      "built" => built(proposal, build),
      "red_green" => red_green(proposal, files, build),
      "independent_rebuild" => independent_rebuild(proposal),
      "tests_kept" => tests_kept(files, baselines),
      "need_tracked" => need_tracked(proposal, s.resolve),
      "no_overlap" => no_overlap(proposal, files, s),
      "cuts_declared" => cuts_declared(proposal, files, baselines),
      "grader_replay" => grader_replay(proposal, files, s.resolve),
      "workshop" => workshop(proposal, files, size, build, s.workshops),
      "full_suite" =>
        gate(
          "unmet",
          "the builder runs selected tests only; a full-suite receipt is the mentor's"
        )
    }

    %{"gates" => gates, "size" => size, "at" => DateTime.utc_now() |> DateTime.to_iso8601()}
  end

  @spec states(map() | nil) :: map() | nil
  def states(%{"gates" => g}) when is_map(g), do: Map.new(g, fn {k, v} -> {k, v["state"]} end)
  def states(%{"error" => e}), do: %{"error" => e}
  def states(_), do: nil

  defp seams(opts) do
    %{
      build_fetch: Keyword.get(opts, :build_fetch, &Builder.fetch/1),
      baseline: Keyword.get(opts, :baseline, &default_baseline/1),
      open_proposals: Keyword.get(opts, :open_proposals, &CodeProposal.list/0),
      resolve: Keyword.get(opts, :resolve, &default_resolve/1),
      running_base: Keyword.get(opts, :running_base, &Builder.base/0),
      workshops: Keyword.get(opts, :workshops, &default_workshops/1)
    }
  end

  defp gate(state, evidence), do: %{"state" => state, "evidence" => evidence}

  defp fetch_build(%{"evidence" => %{"build_id" => id}}, fetch) when is_binary(id) do
    case fetch.(id) do
      {:ok, %{} = b} -> {:ok, b}
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp fetch_build(_, _), do: :none

  defp built(%{"evidence" => %{} = ev}, build) do
    id = ev["build_id"]

    nums =
      "compile exit #{inspect(ev["compile_exit"])}, #{inspect(ev["tests"])} tests, #{inspect(ev["failures"])} failures, status #{ev["status"]}"

    concerns = build_concerns(build)

    cond do
      ev["matches"] != true ->
        gate(
          "unmet",
          "build #{id} was not of these bytes (matches #{inspect(ev["matches"])}, status #{ev["status"]})."
        )

      ev["compile_exit"] != 0 ->
        gate("unmet", "build #{id} did not compile cleanly (#{nums}).")

      not (is_integer(ev["tests"]) and ev["tests"] > 0) ->
        gate("unmet", "build #{id}: no tests ran (#{nums}).")

      not ((ev["failures"] == 0 and ev["status"] == "passed") or
               ev["status"] == "passed_with_baseline_failures") ->
        gate("unmet", "build #{id} has failures the baseline does not share (#{nums}).")

      match?({:error, _}, build) ->
        gate(
          "unmet",
          "build #{id}'s record could not be read, so its checks are unknown (#{nums})."
        )

      concerns != [] ->
        gate("unmet", "build #{id} carries #{Enum.join(concerns, ", ")} in its checks (#{nums}).")

      true ->
        gate(
          "met",
          "build #{id}: bytes match, compile exit 0, #{ev["tests"]} tests#{in_files(ev)}, #{ev["failures"]} failures, " <>
            "status #{ev["status"]}#{capped(build)}."
        )
    end
  end

  defp built(_, _), do: gate("unmet", "no build evidence was filed with this proposal.")

  defp in_files(%{"test_files" => [_ | _] = fs}), do: " in #{length(fs)} files"
  defp in_files(_), do: ""

  defp capped({:ok, %{"tests" => %{"capped" => n}}}) when is_integer(n) and n > 0,
    do: "; #{n} more selected test files did not run (cap)"

  defp capped(_), do: ""

  defp build_concerns({:ok, b}) do
    found = get_in(b, ["checks", "concerns"]) || []
    Enum.filter(~w(module_removed no_tests_selected), &(&1 in found))
  end

  defp build_concerns(_), do: []

  defp red_green(proposal, files, build) do
    has_lib = Enum.any?(files, &String.starts_with?(&1["path"], "lib/"))
    has_test = Enum.any?(files, &String.starts_with?(&1["path"], "test/"))

    cond do
      not has_lib and not has_test ->
        gate("n/a", "the change has no lib/ file and no test file.")

      build == :none ->
        gate("unmet", "no build evidence was filed, so no control run exists.")

      match?({:error, _}, build) ->
        gate(
          "unmet",
          "build #{get_in(proposal, ["evidence", "build_id"])}'s record could not be read."
        )

      true ->
        {:ok, b} = build
        id = b["id"]

        case b["control"] do
          nil ->
            gate(
              "unmet",
              "build #{id} is an older build, no control run recorded (it predates the control run); red/green is unknown."
            )

          %{"ran" => true, "red" => true} = c ->
            ran = get_in(b, ["tests", "files"]) || []
            missing = Enum.reject(c["files"] || [], &(&1 in ran))

            cond do
              b["status"] not in @passed ->
                gate(
                  "unmet",
                  "build #{id}: the control went red but the build itself did not pass (status #{b["status"]})."
                )

              missing != [] ->
                gate(
                  "unmet",
                  "build #{id}: the main run did not run #{Enum.join(missing, ", ")}."
                )

              true ->
                gate(
                  "met",
                  "build #{id}: the change's tests fail without it (#{c["kind"]}, #{inspect(c["failures"])} failures) and pass with it (status #{b["status"]})."
                )
            end

          %{"ran" => true} ->
            gate(
              "unmet",
              "build #{id}: the change's tests pass without it, so they do not test the change."
            )

          %{"ran" => false} = c ->
            gate(
              "unmet",
              "build #{id}: the control run did not run (#{c["why"] || "no reason recorded"})."
            )

          other ->
            gate(
              "unmet",
              "build #{id}: the control record is unreadable (#{inspect(other, limit: 5)})."
            )
        end
    end
  end

  defp independent_rebuild(proposal) do
    proposer = proposal["proposer"]

    review =
      Enum.find(proposal["reviews"] || [], fn r ->
        r["verdict"] == "pass" and r["reviewer"] != proposer and good_build?(r["build"])
      end)

    rebuild = proposal["rebuild"]

    cond do
      review ->
        gate(
          "met",
          "#{review["reviewer"]} passed it on their own rebuild #{review["build"]["build_id"]} (status #{review["build"]["status"]}, bytes match)."
        )

      is_map(rebuild) and rebuild["by"] != proposer and good_build?(rebuild) ->
        gate(
          "met",
          "#{rebuild["by"]} rebuilt the filed bytes as #{rebuild["build_id"]} (status #{rebuild["status"]}, bytes match)."
        )

      true ->
        gate(
          "unmet",
          "no passing review with a matching rebuild by someone other than #{proposer}, and #{rebuild_line(rebuild)}."
        )
    end
  end

  defp good_build?(%{"matches" => true, "status" => s}) when s in @passed, do: true
  defp good_build?(_), do: false

  defp rebuild_line(nil), do: "no system rebuild is recorded"
  defp rebuild_line(%{"error" => e}), do: "the system rebuild failed (#{e})"

  defp rebuild_line(%{} = r),
    do:
      "the system rebuild #{r["build_id"]} did not pass on these bytes (status #{r["status"]}, matches #{inspect(r["matches"])})"

  defp tests_kept(files, baselines) do
    test_files = Enum.filter(files, &String.starts_with?(&1["path"], "test/"))

    if test_files == [] do
      gate("n/a", "the proposal carries no test/ file.")
    else
      problems =
        Enum.flat_map(test_files, fn f ->
          p = f["path"]

          case {f["delete"] == true, baselines[p]} do
            {true, {:ok, _}} ->
              ["#{p} is deleted"]

            {true, :error} ->
              ["#{p} is deleted and its baseline is not readable"]

            {true, :absent} ->
              []

            {false, :absent} ->
              []

            {false, :error} ->
              ["#{p}: baseline not readable"]

            {false, {:ok, base}} ->
              if String.ends_with?(p, ".exs"), do: weakened(p, base, f["content"] || ""), else: []
          end
        end)

      if problems == [],
        do:
          gate(
            "met",
            "no test file is deleted, none has fewer tests or assertions than its baseline, and every baseline test is still there with at least its assertions (#{length(test_files)} test/ file(s))."
          ),
        else: gate("unmet", Enum.join(problems, "; ") <> ".")
    end
  end

  defp weakened(path, base, new) do
    {bt, ba} = test_counts(base)
    {nt, na} = test_counts(new)

    totals =
      if nt < bt or na < ba,
        do: [
          "#{path} has #{nt} tests and #{na} assertions against the baseline's #{bt} and #{ba}"
        ],
        else: []

    totals ++ weakened_by_test(path, base, new)
  end

  defp weakened_by_test(path, base, new) do
    case Crane.Code.ChangeDigest.test_changes(base, new) do
      {:ok, changes} ->
        gone =
          case changes["removed"] do
            [_ | _] = names ->
              [
                "#{path}: #{length(names)} baseline test(s) are gone (removed or renamed): " <>
                  Enum.map_join(names, "; ", &inspect/1)
              ]

            _ ->
              []
          end

        fewer =
          for %{"test" => name, "asserts_before" => b, "asserts_after" => a} <-
                changes["rewritten"] || [],
              a < b do
            "#{path}: test #{inspect(name)} has #{a} assertions against the baseline's #{b}"
          end

        gone ++ fewer

      :error ->
        []
    end
  end

  @spec test_counts(String.t()) :: {non_neg_integer(), non_neg_integer()}
  def test_counts(text) do
    lines =
      text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&String.starts_with?(&1, "#"))

    tests = Enum.count(lines, &Regex.match?(~r/^test(\s+"|\()/, &1))

    asserts =
      lines
      |> Enum.map(&length(Regex.scan(~r/(?<![\w.:@])(?:assert|refute)\w*(?=[\s(])/, &1)))
      |> Enum.sum()

    {tests, asserts}
  end

  defp need_tracked(proposal, resolve) do
    case proposal["need"] do
      %{"id" => id} when is_binary(id) ->
        case safe_resolve(resolve, id) do
          {:found, detail} -> gate("met", "need #{id}: #{detail}.")
          {:missing, why} -> gate("unmet", "need #{id} does not resolve: #{why}.")
        end

      _ ->
        gate("unmet", "the proposal names no need (a job, board item or topic it answers).")
    end
  end

  defp safe_resolve(resolve, id) do
    case resolve.(id) do
      {:found, d} -> {:found, d}
      {:missing, w} -> {:missing, w}
      other -> {:missing, "the resolver answered #{inspect(other, limit: 5)}"}
    end
  rescue
    e -> {:missing, "the resolver failed (#{Exception.message(e)})"}
  catch
    :exit, _ -> {:missing, "the resolver exited"}
  end

  @job_id ~r/\Ajob-\d+-[0-9a-f]{4,}\z/i
  @topic_id ~r/\Atopic-\d+(?:-[A-Za-z0-9_-]+)?\z/
  @open_question ~r/\A#\d+\z/
  @trace_id ~r/\Atrace-[a-z0-9_-]+\z/
  @change_id ~r/\Achg-[0-9a-f]{12}\z/

  @spec kind_of(String.t()) :: String.t()
  def kind_of(id) do
    cond do
      Regex.match?(@job_id, id) -> "job"
      Regex.match?(@topic_id, id) -> "topic"
      Regex.match?(@open_question, id) -> "open_question"
      Regex.match?(@trace_id, id) -> "trace"
      Regex.match?(@change_id, id) -> "change"
      true -> "board"
    end
  end

  @spec default_resolve(String.t()) :: {:found, String.t()} | {:missing, String.t()}
  def default_resolve(id) when is_binary(id) do
    case kind_of(id) do
      "job" ->
        case Crane.Governance.SoulPatch.Facts.resolve_evidence([id], "system:code-gates") do
          {1, text} -> {:found, text}
          {_, text} -> {:missing, text}
        end

      "topic" ->
        case Crane.Improvement.CuriosityLoop.fetch_topics() do
          {:ok, topics} ->
            case Enum.find(topics, &(&1["topic_id"] == id)) do
              nil -> {:missing, "no such self-improvement topic"}
              t -> {:found, "self-improvement topic, #{t["status"] || "?"}: #{t["title"] || "?"}"}
            end

          {:error, _} ->
            {:missing, "the self-improvement topic store could not be read"}
        end

      "open_question" ->
        {:missing, "an issue in an external tracker; not resolvable here"}

      "trace" ->
        case Crane.Trace.get(id) do
          nil ->
            {:missing, "no such open trace"}

          t ->
            {:found,
             "trace, #{field(t, "kind") || "?"}, #{field(t, "status") || "?"}: #{field(t, "key") || "?"}"}
        end

      "change" ->
        case Crane.Evolution.Ledger.get(id) do
          nil ->
            {:missing, "no such evolution change"}

          c ->
            {:found,
             "evolution change, door #{field(c, "door") || "?"}, #{field(c, "status") || "?"}"}
        end

      "board" ->
        case Crane.AddressBoard.get(id) do
          %{} = item ->
            {:found,
             "board item, #{item["status"] || "?"}: #{item["title"] || item["summary"] || "?"}"}

          nil ->
            {:missing, "no such board item"}
        end
    end
  rescue
    _ -> {:missing, "the store that holds it could not be read"}
  catch
    :exit, _ -> {:missing, "the store that holds it could not be read"}
  end

  defp no_overlap(proposal, files, s) do
    mine = MapSet.new(files, & &1["path"])
    id = proposal["id"]

    others =
      safe_call(s.open_proposals, [])
      |> Enum.filter(&(&1["id"] != id and &1["status"] in @open_statuses))
      |> Enum.flat_map(fn o ->
        shared =
          (o["files"] || []) |> Enum.map(& &1["path"]) |> Enum.filter(&MapSet.member?(mine, &1))

        if shared == [],
          do: [],
          else: ["#{o["id"]} (#{o["status"]}) also names #{Enum.join(shared, ", ")}"]
      end)

    base = get_in(proposal, ["evidence", "base"])
    running = safe_call(s.running_base, nil)

    base_problem =
      cond do
        not is_binary(base) or not is_binary(running) ->
          "base not known (build base #{inspect(base)}, running base #{inspect(running)})"

        base != running ->
          "the build's base #{base} is not the running base #{running}"

        true ->
          nil
      end

    problems = others ++ List.wrap(base_problem)

    if problems == [],
      do:
        gate(
          "met",
          "no other open proposal names these paths, and the build's base #{base} is the running base."
        ),
      else: gate("unmet", Enum.join(problems, "; ") <> ".")
  end

  defp safe_call(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end

  defp cuts_declared(proposal, files, baselines) do
    declared = get_in(proposal, ["declares", "cuts"])
    declared? = is_binary(declared) and String.trim(declared) != ""

    results =
      for f <- files,
          String.starts_with?(f["path"], "lib/"),
          String.ends_with?(f["path"], ".ex"),
          is_binary(f["content"]),
          f["delete"] != true do
        p = f["path"]

        with {:ok, new} <- count_cuts(f["content"]),
             {:ok, old} <- baseline_cuts(baselines[p]) do
          if new > old, do: {:rose, "#{p}: #{old} → #{new} cut calls"}, else: :ok
        else
          {:error, :unparseable} -> {:problem, "#{p} does not parse"}
          {:error, :baseline_unparseable} -> {:problem, "#{p}'s baseline does not parse"}
          {:error, :baseline_unreadable} -> {:problem, "#{p}: baseline not readable"}
        end
      end

    problems = for {:problem, t} <- results, do: t
    rises = for {:rose, t} <- results, do: t

    cond do
      problems != [] -> gate("unmet", Enum.join(problems ++ rises, "; ") <> ".")
      rises == [] -> gate("met", "no lib/ file adds a slice/take/split call.")
      declared? -> gate("met", "#{Enum.join(rises, "; ")}; declared: #{declared}")
      true -> gate("unmet", "#{Enum.join(rises, "; ")}, and the proposal declares no cut.")
    end
  end

  defp baseline_cuts(:absent), do: {:ok, 0}

  defp baseline_cuts({:ok, text}),
    do: with({:error, _} <- count_cuts(text), do: {:error, :baseline_unparseable})

  defp baseline_cuts(_), do: {:error, :baseline_unreadable}

  @spec count_cuts(String.t()) :: {:ok, non_neg_integer()} | {:error, :unparseable}
  def count_cuts(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} ->
        {_, n} =
          Macro.prewalk(ast, 0, fn node, acc -> {node, if(cut?(node), do: acc + 1, else: acc)} end)

        {:ok, n}

      _ ->
        {:error, :unparseable}
    end
  rescue
    _ -> {:error, :unparseable}
  end

  @remote_cuts [
    {[:String], :slice},
    {[:Enum], :take},
    {[:Enum], :slice},
    {[:Stream], :take},
    {[:String], :split_at},
    {[:Kernel], :binary_part}
  ]

  defp cut?({{:., _, [{:__aliases__, _, mod}, fun]}, _, args}) when is_list(args),
    do: {mod, fun} in @remote_cuts

  defp cut?({{:., _, [:binary, :part]}, _, args}) when is_list(args), do: true
  defp cut?({:binary_part, _, args}) when is_list(args), do: true
  defp cut?(_), do: false

  defp grader_replay(proposal, files, resolve) do
    touched = files |> Enum.map(& &1["path"]) |> Enum.filter(&(&1 in @graders))

    if touched == [] do
      gate("n/a", "no grader file is touched.")
    else
      replay = proposal["replay"] || %{}

      fixtures? =
        Enum.any?(
          files,
          &(String.starts_with?(&1["path"], "test/fixtures/") and &1["delete"] != true)
        )

      checks =
        for side <- ~w(pass fail) do
          case replay[side] do
            id when is_binary(id) ->
              case safe_resolve(resolve, id) do
                {:found, _} -> :ok
                {:missing, why} -> "the #{side} case #{id} does not resolve (#{why})"
              end

            _ ->
              "no real #{side} case is named"
          end
        end

      problems =
        Enum.reject(checks, &(&1 == :ok)) ++
          if(fixtures?, do: [], else: ["no fixture under test/fixtures/ rides the proposal"])

      if problems == [],
        do:
          gate(
            "met",
            "grader #{Enum.join(touched, ", ")}: pass #{replay["pass"]} and fail #{replay["fail"]} both resolve, with fixtures."
          ),
        else:
          gate(
            "unmet",
            "grader #{Enum.join(touched, ", ")}: " <> Enum.join(problems, "; ") <> "."
          )
    end
  end

  @workshop_failed_outcomes ~w(rejected abandoned unmet)

  defp workshop(proposal, files, size, build, workshops_fn) do
    rung = ladder_rung(files, size)

    cond do
      rung in [:r1, :off_ladder] ->
        gate("n/a", "#{rung_name(rung)} requires no workshop.")

      rung == nil ->
        gate(
          "unmet",
          "the change could not be placed on a rung, so the sign-offs it needs are unknown."
        )

      true ->
        need = get_in(proposal, ["need", "id"])
        needed = if rung == :r2, do: 1, else: 2

        if is_binary(need) do
          case safe_workshops(workshops_fn, need) do
            {:error, why} ->
              gate("unmet", "the workshops on need #{need} could not be read (#{why}).")

            {:ok, []} ->
              gate(
                "unmet",
                "no workshop on this need (#{need}); #{rung} needs #{needed} sign-off(s) on the intent before the first build."
              )

            {:ok, ws} ->
              first_build = first_build_at(proposal, build)

              changed =
                files |> Enum.map(& &1["path"]) |> Enum.filter(&is_binary/1) |> Enum.uniq()

              judged =
                Enum.map(
                  ws,
                  &judge_workshop(&1, proposal["proposer"], first_build, needed, changed)
                )

              case Enum.find(judged, &match?({:met, _}, &1)) do
                {:met, line} ->
                  gate("met", line)

                nil ->
                  gate(
                    "unmet",
                    judged
                    |> Enum.map(fn {:unmet, l} -> l end)
                    |> Enum.join("; ")
                    |> Kernel.<>(".")
                  )
              end
          end
        else
          gate(
            "unmet",
            "the proposal names no need, so no workshop on it can be found; #{rung} needs one."
          )
        end
    end
  end

  defp ladder_rung(files, size) do
    Crane.Code.Ladder.place(Crane.Code.Policy.report(files), size).rung
  rescue
    _ -> nil
  end

  defp rung_name(:off_ladder), do: "a change off the ladder"
  defp rung_name(:r1), do: "R1 (a single-module fix)"

  defp safe_workshops(fun, need) do
    case fun.(need) do
      l when is_list(l) -> {:ok, l |> Enum.filter(&is_map/1) |> Enum.uniq_by(&field(&1, "id"))}
      other -> {:error, "the reader answered #{inspect(other, limit: 5)}"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, _ -> {:error, "the reader exited"}
  end

  defp first_build_at(proposal, {:ok, %{"at" => at}}) when is_binary(at),
    do: earliest([at, proposal["created_at"]])

  defp first_build_at(proposal, _), do: earliest([proposal["created_at"]])

  defp earliest(times) do
    times
    |> Enum.flat_map(fn t ->
      case is_binary(t) && DateTime.from_iso8601(t) do
        {:ok, dt, _} -> [dt]
        _ -> []
      end
    end)
    |> Enum.min(DateTime, fn -> nil end)
  end

  defp judge_workshop(w, proposer, first_build, needed, changed) do
    id = field(w, "id") || "?"
    final = field(w, "final")
    outcome = to_s(field(w, "outcome"))
    door = final && get_door(field(final, "product"))
    reviewed_paths = if is_map(final), do: product_paths(field(final, "product")), else: []
    uncovered = Enum.reject(changed, &(&1 in reviewed_paths))

    cond do
      outcome in @workshop_failed_outcomes ->
        {:unmet, "workshop #{id} closed #{outcome}"}

      not is_map(final) ->
        {:unmet, "workshop #{id} has no finalised product"}

      door != "code" ->
        {:unmet, "workshop #{id} finalised a #{door || "untyped"} product, not a code change"}

      not is_binary(field(final, "proposal")) ->
        {:unmet, "workshop #{id} finalised a merge, which no member reviewed as written"}

      uncovered != [] ->
        {:unmet,
         "workshop #{id}'s reviewed product does not name #{Enum.join(uncovered, ", ")}, which the proposal changes"}

      first_build == nil ->
        {:unmet, "the proposal's first build time is unknown"}

      true ->
        sound =
          (field(w, "reviews") || [])
          |> Enum.filter(
            &(is_map(&1) and to_s(field(&1, "verdict")) == "sound" and
                field(&1, "proposal") == field(final, "proposal"))
          )

        by_proposer = Enum.filter(sound, &(field(&1, "by") == proposer))

        before =
          sound
          |> Enum.filter(&(field(&1, "by") != proposer and before?(field(&1, "at"), first_build)))
          |> Enum.map(&field(&1, "by"))
          |> Enum.uniq()

        cond do
          by_proposer != [] ->
            {:unmet,
             "workshop #{id}: a sound review of the final proposal is by the proposer #{proposer}"}

          length(before) < needed ->
            later = length(Enum.uniq(Enum.map(sound, &field(&1, "by")))) - length(before)

            {:unmet,
             "workshop #{id}: #{length(before)} sound review(s) of the final proposal predate the first build " <>
               "(#{DateTime.to_iso8601(first_build)}); this rung needs #{needed}" <>
               if(later > 0, do: " (#{later} came after it)", else: "")}

          true ->
            {:met,
             "workshop #{id}: #{length(before)} sound review(s) of the final code proposal before the first build, none by the proposer (#{Enum.join(before, ", ")})."}
        end
    end
  end

  defp product_paths(%{} = product) do
    case field(product, "paths") do
      l when is_list(l) -> l |> Enum.filter(&is_binary/1) |> Enum.map(&String.trim/1)
      _ -> []
    end
  end

  defp product_paths(_), do: []

  defp get_door(%{} = product), do: to_s(field(product, "door"))
  defp get_door(_), do: nil

  defp before?(at, %DateTime{} = limit) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.compare(dt, limit) == :lt
      _ -> false
    end
  end

  defp before?(_, _), do: false

  defp to_s(nil), do: nil
  defp to_s(v) when is_binary(v), do: v
  defp to_s(v) when is_atom(v), do: Atom.to_string(v)
  defp to_s(v), do: inspect(v)

  defp field(m, key) when is_map(m) and is_binary(key) do
    case Map.fetch(m, key) do
      {:ok, v} -> v
      :error -> Map.get(m, String.to_atom(key))
    end
  end

  defp field(_, _), do: nil

  @spec default_workshops(String.t()) :: [map()]
  def default_workshops(need) when is_binary(need) do
    case kind_of(need) do
      "trace" -> trace_workshops(need)
      "change" -> change_workshops(Crane.Evolution.Ledger.get(need))
      _ -> []
    end
  end

  defp trace_workshops(trace_id) do
    open = List.wrap(Crane.Workshop.for_trace(trace_id))

    via_changes =
      trace_id |> Crane.Evolution.Ledger.for_trace() |> Enum.flat_map(&change_workshop/1)

    Enum.filter(open ++ via_changes, &is_map/1)
  end

  defp change_workshops(nil), do: []

  defp change_workshops(change) do
    trace = field(change, "trace")
    change_workshop(change) ++ if(is_binary(trace), do: trace_workshops(trace), else: [])
  end

  defp change_workshop(change) do
    case field(change, "workshop") do
      id when is_binary(id) -> List.wrap(Crane.Workshop.get(id))
      _ -> []
    end
  end

  defp size(files, baselines) do
    per =
      Enum.map(files, fn f ->
        p = f["path"]
        b = baselines[p]
        new = if f["delete"] == true, do: nil, else: f["content"] || ""

        diff =
          case {b, new} do
            {:error, _} -> :unreadable
            {:absent, nil} -> {0, 0}
            {:absent, n} -> {length(lines(n)), 0}
            {{:ok, old}, nil} -> {0, length(lines(old))}
            {{:ok, old}, n} -> line_diff(old, n)
          end

        %{
          path: p,
          lib: String.starts_with?(p, "lib/"),
          test: String.starts_with?(p, "test/"),
          delete: f["delete"] == true,
          new: b == :absent,
          diff: diff
        }
      end)

    readable = Enum.reject(per, &(&1.diff == :unreadable))
    added = readable |> Enum.map(&elem(&1.diff, 0)) |> Enum.sum()
    removed = readable |> Enum.map(&elem(&1.diff, 1)) |> Enum.sum()

    lib_changed =
      readable |> Enum.filter(& &1.lib) |> Enum.map(fn %{diff: {a, r}} -> a + r end) |> Enum.sum()

    %{
      "files" => length(files),
      "lib_files" => Enum.count(per, & &1.lib),
      "lib_files_new" => Enum.count(per, &(&1.lib and &1.new and not &1.delete)),
      "lib_files_deleted" => Enum.count(per, &(&1.lib and &1.delete)),
      "test_files" => Enum.count(per, &(&1.test and not &1.delete)),
      "lines_added" => added,
      "lines_removed" => removed,
      "lines_changed" => added + removed,
      "lib_lines_changed" => lib_changed,
      "baseline_unreadable" => for(%{diff: :unreadable, path: p} <- per, do: p)
    }
  end

  defp lines(text), do: String.split(text, "\n")

  @spec line_diff(String.t(), String.t()) :: {non_neg_integer(), non_neg_integer()}
  def line_diff(old, new) do
    List.myers_difference(lines(old), lines(new))
    |> Enum.reduce({0, 0}, fn
      {:ins, l}, {a, r} -> {a + length(l), r}
      {:del, l}, {a, r} -> {a, r + length(l)}
      {:eq, _}, acc -> acc
    end)
  end

  defp safe_baseline(fun, path) do
    case fun.(path) do
      {:ok, t} when is_binary(t) -> {:ok, t}
      :absent -> :absent
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  @spec default_baseline(String.t()) :: {:ok, String.t()} | :absent | :error
  def default_baseline(path) do
    case Source.text(path) do
      {:ok, t, _where} ->
        {:ok, t}

      :error ->
        src = Source.src_root()

        cond do
          not Source.in_scope?(path) -> :error
          File.dir?(src) -> if File.exists?(Path.join(src, path)), do: :error, else: :absent
          String.starts_with?(path, "lib/") -> :absent
          true -> :error
        end
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end
end
