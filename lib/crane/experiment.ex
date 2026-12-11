# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiment do
  @moduledoc """
  Defines, validates and tracks controlled experiments over job outcomes. A design map is
  checked for its arms, population, primary outcome, decision rule and stop conditions, and
  accepted designs are recorded as events on the improvement experiments stream. State is
  rebuilt by folding those events. Arms are assigned from a recorded field or by weighted
  hashing, and readouts compare arms on the primary outcome. Mode and thresholds come from
  application config.
  - check/1 validates a design map and returns its normalized form
  - open/2 and close/2 record experiment lifecycle events
  - fold/1 rebuilds experiment state from a list of events
  - collect/3 and readout/3 gather outcome rows and evaluate the arms
  - params/0 returns alpha, check_hours, reread_days, overdue_days, ledger_read and read_limit
  """

  require Logger

  alias Crane.Experiment.Stats

  @stream "improvement:experiments"
  @schema "crane-experiment/1"
  @opened "experiment_opened"
  @amended "experiment_amended"
  @regime "experiment_regime"
  @readout "experiment_readout"
  @overdue "experiment_overdue"
  @closed "experiment_closed"

  @proposed "experiment_proposed"
  @consented "experiment_consented"
  @acted "experiment_acted"
  @assigned "experiment_assigned"
  @baseline "baseline"
  @own_scope "own_jobs"
  @runtime_by "runtime:experiment"
  @hint_max 200

  @kinds ~w(count sum share)
  @sources ~w(recorded hash)
  @directions ~w(less greater either)
  @origins [:outside_in, :top_down, :bottom_up, :inside_out]
  @id_re ~r/\A[a-z0-9][a-z0-9_-]{2,63}\z/
  @field_re ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/
  @checked {__MODULE__, :checked}

  def mode do
    case Application.get_env(:crane, :experiment_mode, :on) do
      v when v in [:off, "off"] -> :off
      _ -> :on
    end
  end

  @doc false
  def params do
    conf = Application.get_env(:crane, :experiment, [])

    %{
      ledger_read: Keyword.get(conf, :ledger_read, 2_000),
      read_limit: Keyword.get(conf, :read_limit, 50_000),
      check_hours: Keyword.get(conf, :check_hours, 24),
      reread_days: Keyword.get(conf, :reread_days, 7),
      overdue_days: Keyword.get(conf, :overdue_days, 7),
      alpha: Keyword.get(conf, :alpha, 0.05)
    }
  end

  def stream, do: @stream

  @spec check(map()) :: {:ok, map()} | {:error, term()}
  def check(design) when is_map(design) do
    d = stringify(design)

    with :ok <- check_head(d),
         {:ok, arms} <- check_arms(d["arms"]),
         {:ok, population} <- check_population(d["population"]),
         {:ok, outcome} <- check_outcome(d["outcome"]),
         {:ok, rule} <- check_rule(d["rule"], arms["names"]),
         :ok <- check_stop(d),
         {:ok, own} <- check_own(d),
         {:ok, treatment} <- check_treatment(d["treatment"], own) do
      {:ok,
       Map.merge(
         %{
           "schema" => @schema,
           "id" => d["id"],
           "question" => text_or_nil(d["question"]),
           "hypothesis" => String.trim(d["hypothesis"]),
           "unit" => "job",
           "arms" => arms,
           "population" => population,
           "outcome" => outcome,
           "rule" => rule,
           "min_n" => d["min_n"],
           "readout_by" => d["readout_by"],
           "launched" => text_or_nil(d["launched"]),
           "treatment" => treatment,
           "pool" => if(d["pool"] == "all", do: "all", else: "regime")
         },
         own
       )}
    end
  end

  def check(_), do: {:error, :bad_schema}

  defp check_head(d) do
    cond do
      d["schema"] != @schema ->
        {:error, :bad_schema}

      not (is_binary(d["id"]) and Regex.match?(@id_re, d["id"])) ->
        {:error, :bad_id}

      not (is_binary(d["hypothesis"]) and String.length(String.trim(d["hypothesis"])) >= 20) ->
        {:error, :no_hypothesis}

      d["unit"] != "job" ->
        {:error, {:unit_not_supported, d["unit"]}}

      true ->
        :ok
    end
  end

  defp check_arms(%{} = a) do
    names = a["names"]

    cond do
      a["source"] not in @sources ->
        {:error, {:bad_arms, "source is recorded or hash"}}

      not (is_list(names) and length(names) >= 2 and Enum.all?(names, &name?/1) and
               Enum.uniq(names) == names) ->
        {:error, {:bad_arms, "names: two or more distinct names"}}

      a["source"] == "recorded" and
          not (name?(a["event"]) and field?(a["field"]) and map_or_nil?(a["match"])) ->
        {:error, {:bad_arms, "a recorded arm names its event, its field and an optional match"}}

      a["source"] == "recorded" and not (is_nil(a["default"]) or a["default"] in names) ->
        {:error, {:bad_arms, "default: one of the names"}}

      a["source"] == "hash" and not weights?(a["weights"], names) ->
        {:error, {:bad_arms, "weights: one positive integer per name"}}

      a["source"] == "recorded" ->
        {:ok,
         %{
           "source" => "recorded",
           "names" => names,
           "event" => a["event"],
           "field" => a["field"],
           "default" => a["default"],
           "match" => a["match"] || %{}
         }}

      true ->
        {:ok,
         %{
           "source" => "hash",
           "names" => names,
           "weights" => a["weights"] || List.duplicate(1, length(names))
         }}
    end
  end

  defp check_arms(_), do: {:error, :no_arms}

  defp check_population(nil), do: {:ok, %{"match" => %{}, "exclude" => []}}

  defp check_population(%{} = p) do
    with true <- map_or_nil?(p["match"]),
         {:ok, exclude} <- excludes(p["exclude"]) do
      {:ok, %{"match" => p["match"] || %{}, "exclude" => exclude}}
    else
      _ -> {:error, {:bad_arms, "population: match is a map, exclude a map or a list of maps"}}
    end
  end

  defp check_population(_), do: {:error, {:bad_arms, "population is a map"}}

  defp check_outcome(%{} = o) do
    cond do
      o["kind"] not in @kinds ->
        {:error, {:bad_outcome, "kind is count, sum or share"}}

      not (name?(o["name"]) and name?(o["event"])) ->
        {:error, {:bad_outcome, "an outcome has a name and an event"}}

      o["kind"] == "sum" and not field?(o["field"]) ->
        {:error, {:bad_outcome, "a sum names its field"}}

      not (map_or_nil?(o["match"]) and match?({:ok, _}, excludes(o["exclude"]))) ->
        {:error, {:bad_outcome, "match is a map, exclude a map or a list of maps"}}

      true ->
        {:ok,
         %{
           "name" => o["name"],
           "kind" => o["kind"],
           "event" => o["event"],
           "match" => o["match"] || %{},
           "exclude" => elem(excludes(o["exclude"]), 1),
           "field" => if(o["kind"] == "sum", do: o["field"])
         }}
    end
  end

  defp check_outcome(_), do: {:error, :no_primary_outcome}

  defp check_rule(%{} = r, names) do
    cond do
      not match?([a, b] when a != b, r["compare"]) or not Enum.all?(r["compare"], &(&1 in names)) ->
        {:error, {:bad_rule, "compare: two different arms of this experiment"}}

      r["direction"] not in @directions ->
        {:error, {:bad_rule, "direction is less, greater or either"}}

      not (is_number(r["min_effect"]) and r["min_effect"] > 0) ->
        {:error, {:bad_rule, "min_effect: a positive number"}}

      not (name?(r["if_met"]) and name?(r["if_null"])) ->
        {:error, {:bad_rule, "if_met and if_null say what follows, before the data"}}

      true ->
        {:ok, Map.take(r, ~w(compare direction min_effect if_met if_null))}
    end
  end

  defp check_rule(_, _), do: {:error, :no_rule}

  defp check_stop(d) do
    cond do
      not (is_integer(d["min_n"]) and d["min_n"] >= 2) ->
        {:error, :no_min_n}

      not match?({:ok, _}, parse_date(d["readout_by"])) ->
        {:error, :no_readout_by}

      not (is_nil(d["launched"]) or match?(%DateTime{}, to_datetime(d["launched"]))) ->
        {:error, :bad_launched}

      true ->
        :ok
    end
  end

  defp check_treatment(%{} = t, %{"scope" => @own_scope}), do: {:ok, t}
  defp check_treatment(nil, _), do: {:ok, []}

  defp check_treatment(list, _) when is_list(list) do
    if Enum.all?(list, &name?/1),
      do: {:ok, list},
      else: {:error, {:bad_arms, "treatment: a list of module names"}}
  end

  defp check_treatment(_, _), do: {:error, {:bad_arms, "treatment: a list of module names"}}
  defp check_own(%{"scope" => nil}), do: {:ok, %{}}
  defp check_own(%{"scope" => @own_scope} = d), do: own_block(d)
  defp check_own(%{"scope" => s}) when is_binary(s), do: {:ok, %{"scope" => s}}
  defp check_own(%{"scope" => _}), do: {:error, {:bad_own, "scope is \"own_jobs\""}}
  defp check_own(_), do: {:ok, %{}}

  defp own_block(d) do
    members = d["members"]

    cond do
      not (is_list(members) and members != [] and Enum.all?(members, &name?/1) and
               Enum.uniq(members) == members) ->
        {:error, {:bad_own, "members: a list of distinct actor ids, the opener first"}}

      not (is_integer(d["max_units"]) and d["max_units"] > 0) ->
        {:error, {:bad_own, "max_units: a positive whole number of jobs"}}

      not (is_nil(d["channel"]) or name?(d["channel"])) ->
        {:error, {:bad_own, "channel: a channel name, or leave it out"}}

      not (is_nil(d["goal_prefix"]) or
               (name?(d["goal_prefix"]) and String.length(d["goal_prefix"]) <= 200)) ->
        {:error,
         {:bad_own,
          "goal_prefix: the opening words of the goals (at most 200 characters), or leave it out"}}

      not (is_nil(d["include_activation"]) or is_boolean(d["include_activation"])) ->
        {:error, {:bad_own, "include_activation: true or false"}}

      not (is_nil(d["if_met"]) or is_map(d["if_met"])) ->
        {:error, {:bad_own, "if_met: the product to propose when the rule is met"}}

      true ->
        {:ok,
         %{
           "scope" => @own_scope,
           "members" => members,
           "max_units" => d["max_units"],
           "channel" => d["channel"],
           "goal_prefix" => d["goal_prefix"],
           "include_activation" => d["include_activation"] == true,
           "if_met" => d["if_met"]
         }}
    end
  end

  defp excludes(nil), do: {:ok, []}
  defp excludes(%{} = m), do: {:ok, if(map_size(m) == 0, do: [], else: [m])}

  defp excludes(list) when is_list(list) do
    if Enum.all?(list, &is_map/1),
      do: {:ok, Enum.reject(list, &(map_size(&1) == 0))},
      else: :error
  end

  defp excludes(_), do: :error

  defp name?(v), do: is_binary(v) and String.trim(v) != ""
  defp field?(v), do: is_binary(v) and Regex.match?(@field_re, v)
  defp map_or_nil?(v), do: is_nil(v) or is_map(v)
  defp text_or_nil(v), do: if(name?(v), do: v)

  defp weights?(nil, _), do: true

  defp weights?(w, names),
    do: is_list(w) and length(w) == length(names) and Enum.all?(w, &(is_integer(&1) and &1 > 0))

  @spec digest(map()) :: String.t()
  def digest(design) when is_map(design) do
    :crypto.hash(:sha256, :erlang.term_to_binary(canonical(stringify(design))))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp canonical(%{} = m), do: m |> Enum.map(fn {k, v} -> {k, canonical(v)} end) |> Enum.sort()
  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v

  @spec arm(String.t(), String.t(), [String.t() | {String.t(), pos_integer()}]) ::
          String.t() | nil
  def arm(id, unit, arms) when is_binary(id) and is_binary(unit) and is_list(arms) do
    weighted =
      Enum.flat_map(arms, fn
        {name, w} when is_binary(name) and is_integer(w) and w > 0 -> [{name, w}]
        name when is_binary(name) -> [{name, 1}]
        _ -> []
      end)

    case Enum.sum(Enum.map(weighted, &elem(&1, 1))) do
      0 -> nil
      total -> pick(weighted, :erlang.phash2({:crane_experiment, id, unit}, total))
    end
  end

  def arm(_, _, _), do: nil

  defp pick([{name, w} | rest], slot), do: if(slot < w, do: name, else: pick(rest, slot - w))
  defp pick([], _), do: nil

  @spec fold([map()]) :: %{String.t() => map()}
  def fold(events) when is_list(events), do: Enum.reduce(events, %{}, &apply_event(&2, &1))

  defp apply_event(st, %{type: @opened, payload: %{"id" => id} = p} = e) do
    Map.put(st, id, %{
      id: id,
      design: p["design"],
      digest: p["digest"],
      via: p["via"],
      origin: p["origin"],
      by: p["by"],
      acted: nil,
      opened_at: at_of(e),
      status: "open",
      amended: 0,
      boundaries: [],
      treatment: nil,
      last_readout: nil,
      final: nil,
      last_overdue_at: nil,
      closed: nil
    })
  end

  defp apply_event(st, %{type: @amended, payload: %{"id" => id} = p}) do
    update(st, id, &%{&1 | design: p["design"], digest: p["digest"], amended: &1.amended + 1})
  end

  defp apply_event(st, %{type: @regime, payload: %{"id" => id} = p} = e) do
    update(st, id, fn x ->
      boundaries = if is_nil(p["was"]), do: x.boundaries, else: x.boundaries ++ [at_of(e)]
      %{x | treatment: p["treatment"], boundaries: boundaries}
    end)
  end

  defp apply_event(st, %{type: @readout, payload: %{"id" => id} = p} = e) do
    update(st, id, fn x ->
      row = Map.put(p, "at", at_of(e))

      final =
        x.final ||
          if(p["final"] == true,
            do: %{
              "at" => at_of(e),
              "state" => p["state"],
              "since" => p["since"],
              "says" => p["says"]
            }
          )

      %{x | last_readout: row, final: final}
    end)
  end

  defp apply_event(st, %{type: @overdue, payload: %{"id" => id}} = e),
    do: update(st, id, &%{&1 | last_overdue_at: at_of(e)})

  defp apply_event(st, %{type: @closed, payload: %{"id" => id} = p} = e) do
    update(
      st,
      id,
      &%{
        &1
        | status: "closed",
          closed: %{"decision" => p["decision"], "reason" => p["reason"], "at" => at_of(e)}
      }
    )
  end

  defp apply_event(st, %{type: @acted, payload: %{"id" => id} = p} = e) do
    update(st, id, &Map.put(&1, :acted, Map.put(p, "at", at_of(e))))
  end

  defp apply_event(st, _), do: st

  @spec pooled([map()]) :: %{String.t() => map()}
  def pooled(events) when is_list(events) do
    Enum.reduce(events, %{}, fn
      %{type: @proposed, payload: %{"id" => id} = p} = e, acc ->
        Map.put_new(acc, id, %{
          id: id,
          design: p["design"],
          members: p["members"] || [],
          by: p["by"],
          at: at_of(e),
          consented: []
        })

      %{type: @consented, payload: %{"id" => id, "member" => m}}, acc ->
        case acc do
          %{^id => x} ->
            if m in x.members and m != x.by and m not in x.consented,
              do: Map.put(acc, id, %{x | consented: x.consented ++ [m]}),
              else: acc

          _ ->
            acc
        end

      _, acc ->
        acc
    end)
  end

  @spec consents(keyword()) :: {:ok, %{String.t() => [String.t()]}} | {:error, term()}
  def consents(opts \\ []) do
    with {:ok, events} <- ledger_events(opts) do
      {:ok,
       Enum.reduce(events, %{}, fn
         %{type: @consented, payload: %{"id" => id, "member" => m}}, acc when is_binary(m) ->
           Map.update(acc, id, [m], &Enum.uniq(&1 ++ [m]))

         _, acc ->
           acc
       end)}
    end
  end

  @spec pooled_current(keyword()) :: {:ok, map()} | {:error, term()}
  def pooled_current(opts \\ []) do
    with {:ok, events} <- ledger_events(opts), do: {:ok, pooled(events)}
  end

  defp ledger_events(opts) do
    fetch =
      Keyword.get(opts, :fetch_fn, fn -> Crane.EventLog.fetch(@stream, params().ledger_read) end)

    case fetch.() do
      {:ok, events, _} -> {:ok, Enum.sort_by(events, &(&1[:id] || 0))}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp update(st, id, fun) do
    case st do
      %{^id => x} -> Map.put(st, id, fun.(x))
      _ -> st
    end
  end

  defp at_of(%{at: at}), do: to_datetime(at)
  defp at_of(_), do: nil

  @spec current(keyword()) :: {:ok, map()} | {:error, term()}
  def current(opts \\ []) do
    fetch =
      Keyword.get(opts, :fetch_fn, fn -> Crane.EventLog.fetch(@stream, params().ledger_read) end)

    case fetch.() do
      {:ok, events, _} -> {:ok, events |> Enum.sort_by(&(&1[:id] || 0)) |> fold()}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec open(map(), map()) :: {:ok, map()} | {:error, term()}
  def open(design, attrs) when is_map(design) and is_map(attrs) do
    with {:ok, door} <- door(attrs, design),
         {:ok, d} <- check(design),
         {:ok, ledger} <- ledger(attrs) do
      dig = digest(d)

      case ledger[d["id"]] do
        nil ->
          write(
            attrs,
            @opened,
            Map.merge(door, %{
              "id" => d["id"],
              "design" => d,
              "digest" => dig
            })
          )

          {:ok, %{id: d["id"], digest: dig, event: :opened}}

        %{status: "closed"} ->
          {:error, :closed}

        %{digest: ^dig} ->
          {:ok, %{id: d["id"], digest: dig, event: :unchanged}}

        x ->
          write(
            attrs,
            @amended,
            Map.merge(door, %{"id" => d["id"], "design" => d, "digest" => dig, "was" => x.digest})
          )

          {:ok, %{id: d["id"], digest: dig, event: :amended}}
      end
    end
  end

  @spec close(String.t(), map()) :: {:ok, atom()} | {:error, term()}
  def close(id, attrs) when is_binary(id) and is_map(attrs) do
    with {:ok, door} <- close_door(attrs),
         {:ok, ledger} <- ledger(attrs) do
      case ledger[id] do
        nil ->
          {:error, :not_found}

        %{status: "closed"} ->
          {:ok, :already_closed}

        x ->
          inside_out_ok? = attrs.by == @runtime_by and own_jobs?(Map.get(x, :design))

          cond do
            attrs.origin == :inside_out and not inside_out_ok? ->
              {:error, :self_open}

            name?(attrs[:decision]) and name?(attrs[:reason]) ->
              write(
                attrs,
                @closed,
                Map.merge(door, %{
                  "id" => id,
                  "decision" => attrs[:decision],
                  "reason" => attrs[:reason]
                })
              )

              {:ok, :closed}

            true ->
              {:error, :no_decision}
          end
      end
    end
  end

  defp door(attrs, design) do
    case base_door(attrs) do
      {:ok, %{"origin" => "inside_out"} = door} ->
        case admit_own_jobs(design, attrs) do
          {:ok, _} -> {:ok, door}
          {:error, :self_open, _reason} -> {:error, :self_open}
        end

      other ->
        other
    end
  end

  defp close_door(attrs), do: base_door(attrs)

  defp base_door(attrs) do
    origin = attrs[:origin]

    if origin not in @origins or not name?(attrs[:via]) or not name?(attrs[:by]),
      do: {:error, :door_required},
      else: {:ok, %{"origin" => to_string(origin), "via" => attrs[:via], "by" => attrs[:by]}}
  end

  @spec admit_own_jobs(map(), map()) :: {:ok, map()} | {:error, :self_open, term()}
  def admit_own_jobs(design, attrs) when is_map(design) and is_map(attrs) do
    now = Map.get(attrs, :now) || DateTime.utc_now()

    with :ok <-
           if(Map.get(design, "scope", Map.get(design, :scope)) in [@own_scope, :own_jobs],
             do: :ok,
             else: {:error, :not_own_jobs}
           ),
         {:ok, d} <- refuse(check(design), &{:check, &1}),
         :ok <- own_shape(d, attrs[:by]),
         :ok <- arms_rule(d["arms"]),
         :ok <- stop_rule(d, now),
         {:ok, t} <-
           refuse(treatment_rule(d["treatment"], d["members"], attrs), &{:treatment, &1}),
         :ok <- if_met_rule(d["if_met"], t),
         :ok <- id_rule(d, attrs),
         {:ok, consented} <- consent_rule(d, attrs),
         :ok <- cap_rule(d, consented, attrs) do
      {:ok, Map.put(d, "treatment", t)}
    else
      {:error, reason} -> {:error, :self_open, reason}
    end
  end

  def admit_own_jobs(_, _), do: {:error, :self_open, {:check, :bad_schema}}

  defp refuse({:error, reason}, wrap), do: {:error, wrap.(reason)}
  defp refuse(ok, _), do: ok

  defp own_shape(d, by) do
    members = d["members"] || []
    pop = (d["population"] || %{})["match"] || %{}
    named = for k <- ["actor", "actor_id"], v = pop[k], not is_nil(v), do: v

    cond do
      d["scope"] != @own_scope -> {:error, :not_own_jobs}
      not name?(by) or List.first(members) != by -> {:error, :opener_not_first_member}
      Enum.any?(named, &(&1 not in members)) -> {:error, :population_outside_members}
      true -> :ok
    end
  end

  defp arms_rule(%{"source" => "hash", "names" => [first, _second]}) when first == @baseline,
    do: :ok

  defp arms_rule(%{"source" => "hash", "names" => [_, _]}), do: {:error, :first_arm_not_baseline}
  defp arms_rule(%{"source" => "hash"}), do: {:error, :arms_not_two}
  defp arms_rule(_), do: {:error, :arms_not_hash}

  defp stop_rule(d, now) do
    {:ok, by} = parse_date(d["readout_by"])
    today = DateTime.to_date(now)

    cond do
      d["min_n"] < 10 -> {:error, :min_n_below_10}
      Date.compare(by, today) != :gt -> {:error, :readout_by_past}
      Date.diff(by, today) > 30 -> {:error, :readout_by_too_far}
      d["max_units"] < 2 * d["min_n"] -> {:error, :max_units_below_two_min_n}
      true -> :ok
    end
  end

  @spec treatment_rule(term(), [String.t()], map()) :: {:ok, map()} | {:error, term()}
  def treatment_rule(%{"kind" => "role_doc"} = t, _members, _attrs) do
    body = if is_binary(t["body"]), do: String.trim(t["body"]), else: ""
    max = Crane.ActorRole.max_chars()

    cond do
      body == "" ->
        {:error, "role_doc: body is the variant text of your role document"}

      String.starts_with?(body, "---") ->
        {:error, "role_doc: the body starts with a --- block; send the text only"}

      String.length(body) > max ->
        {:error, "role_doc: body is #{String.length(body)} characters, at most #{max}"}

      true ->
        with :ok <- scan_text(body), do: {:ok, %{"kind" => "role_doc", "body" => body}}
    end
  end

  def treatment_rule(%{"kind" => "hint"} = t, _members, _attrs) do
    line = if is_binary(t["line"]), do: String.trim(t["line"]), else: ""

    cond do
      line == "" ->
        {:error, "hint: line is the one line added to each step of a variant job"}

      String.contains?(line, ["\n", "\r"]) ->
        {:error, "hint: line must be ONE line"}

      String.length(line) > @hint_max ->
        {:error, "hint: line is #{String.length(line)} characters, at most #{@hint_max}"}

      true ->
        with :ok <- scan_text(line), do: {:ok, %{"kind" => "hint", "line" => line}}
    end
  end

  def treatment_rule(%{"kind" => "prefetch"} = t, members, attrs) do
    key = t["key"]
    profile_fn = Map.get(attrs, :profile_fn, &Crane.Improvement.RoutineProfile.newest_row/1)
    form_fn = Map.get(attrs, :form_fn, &Crane.Improvement.RoutineForm.current/1)

    cond do
      not name?(key) ->
        {:error, "prefetch: key is the routine key (\"<channel>/<actor>:<hash>\")"}

      routine_actor(key) not in members ->
        {:error, "prefetch: the routine #{key} is not one of the members' own"}

      match?(%{form: "prefetch"}, form_fn.(key)) ->
        {:error, "prefetch: the routine #{key} is already in the prefetch form"}

      true ->
        case prefetch_form(profile_fn.(key), Keyword.new(Map.take(attrs, [:manifest_fn]))) do
          {:ok, _form} ->
            {:ok, %{"kind" => "prefetch", "key" => key}}

          {:error, _} ->
            {:error,
             "prefetch: the routine #{key}'s profile cannot support a prefetch (it needs a \"prefetch\" recommendation, a guard and a read-only rule)"}
        end
    end
  end

  def treatment_rule(%{"kind" => kind}, _, _),
    do: {:error, "the kind #{inspect(kind)} is not one of role_doc, prefetch, hint"}

  def treatment_rule(_, _, _),
    do: {:error, "a treatment is %{\"kind\" => \"role_doc\" | \"prefetch\" | \"hint\", ...}"}

  defp scan_text(text) do
    case Crane.SkillGuard.scan(text) do
      :ok ->
        :ok

      {:error, {:flagged, findings}} ->
        {:error, "flagged by the content scan: " <> Enum.map_join(findings, ", ", & &1.label)}
    end
  end

  defp routine_actor(key) do
    key |> Crane.Improvement.RoutineForm.caller_of() |> String.split("/", parts: 2) |> List.last()
  end

  @spec prefetch_form(map() | nil, keyword()) :: {:ok, map()} | {:error, atom()}
  def prefetch_form(row, opts \\ [])

  def prefetch_form(%{} = row, opts) do
    rec = row["recommend"] || row[:recommend] || %{}
    guard = Crane.Improvement.RoutineForm.normalize_guard(row["guard"] || row[:guard])

    rules =
      (row["rules"] || row[:rules] || [])
      |> Enum.map(&Crane.Improvement.RoutineProfile.normalize_rule/1)
      |> Enum.reject(&is_nil/1)

    read_only = Enum.filter(rules, &Crane.Improvement.RoutineProfile.read_only?(&1, opts))

    cond do
      (rec["label"] || rec[:label]) != "prefetch" -> {:error, :not_recommended}
      is_nil(guard) -> {:error, :no_guard}
      read_only == [] -> {:error, :no_read_only_rule}
      true -> {:ok, %{guard: guard, rules: Enum.map(read_only, &%{&1 | read_only: true})}}
    end
  end

  def prefetch_form(_, _), do: {:error, :no_profile}

  defp if_met_rule(nil, _t), do: {:error, :no_if_met}

  defp if_met_rule(%{"door" => "role"}, %{"kind" => kind}) when kind in ["role_doc", "hint"],
    do: :ok

  defp if_met_rule(%{"door" => "role"}, _),
    do: {:error, {:if_met_mismatch, "a role change follows a role_doc or hint treatment"}}

  defp if_met_rule(%{"door" => "form", "key" => k}, %{"kind" => "prefetch", "key" => k}), do: :ok

  defp if_met_rule(%{"door" => "form"}, _),
    do: {:error, {:if_met_mismatch, "a form change follows a prefetch treatment of the same key"}}

  defp if_met_rule(_, _),
    do: {:error, {:if_met_mismatch, "if_met names the role or the form door"}}

  defp id_rule(d, attrs) do
    priv = Map.get_lazy(attrs, :priv_ids, fn -> priv_ids() end)

    with :ok <- if(d["id"] in priv, do: {:error, :id_taken_by_operator}, else: :ok),
         {:ok, ledger} <- own_ledger(attrs) do
      dig = digest(d)

      case ledger[d["id"]] do
        nil -> member_rule(d, ledger)
        %{digest: ^dig, status: "open"} -> member_rule(d, ledger)
        _ -> {:error, :already_registered}
      end
    end
  end

  defp own_ledger(%{ledger: %{} = l}), do: {:ok, l}

  defp own_ledger(attrs) do
    case current(Keyword.new(Map.take(attrs, [:fetch_fn]))) do
      {:ok, l} -> {:ok, l}
      {:error, _} -> {:error, :ledger_unreadable}
    end
  end

  defp member_rule(d, ledger) do
    ledger
    |> Map.values()
    |> Enum.filter(&(&1.status == "open" and &1.id != d["id"] and own_jobs?(&1.design)))
    |> Enum.find_value(:ok, fn x ->
      case Enum.find(d["members"], &(&1 in (x.design["members"] || []))) do
        nil -> nil
        m -> {:error, {:member_has_open_experiment, m, x.id}}
      end
    end)
  end

  defp consent_rule(d, attrs) do
    [opener | others] = d["members"]

    recorded =
      cond do
        attrs[:assume_consent] == true ->
          {:ok, others}

        is_list(attrs[:consented]) ->
          {:ok, attrs[:consented]}

        true ->
          with {:ok, all} <- consents(Keyword.new(Map.take(attrs, [:fetch_fn]))),
               do: {:ok, Map.get(all, d["id"], [])}
      end

    case recorded do
      {:ok, list} ->
        case Enum.reject(others, &(&1 in list)) do
          [] -> {:ok, [opener | others]}
          missing -> {:error, {:consent_missing, missing}}
        end

      {:error, _} ->
        {:error, :ledger_unreadable}
    end
  end

  defp cap_rule(d, consented, attrs) do
    cap =
      Map.get_lazy(attrs, :unit_cap, fn -> Crane.Evolution.params().own_jobs_unit_cap end) *
        length(consented)

    if d["max_units"] <= cap, do: :ok, else: {:error, {:over_unit_cap, d["max_units"], cap}}
  end

  @spec own_jobs?(term()) :: boolean()
  def own_jobs?(%{"scope" => @own_scope}), do: true
  def own_jobs?(_), do: false

  @spec runtime_opened?(map()) :: boolean()
  def runtime_opened?(x) when is_map(x),
    do: Map.get(x, :origin) == "inside_out" and own_jobs?(Map.get(x, :design))

  def runtime_opened?(_), do: false

  @spec priv_ids() :: [String.t()]
  def priv_ids do
    for {_f, %{"id" => id}} <- read_designs(default_dir()), is_binary(id), do: id
  end

  def baseline, do: @baseline

  def assigned_event, do: @assigned

  defp ledger(%{ledger: %{} = l}), do: {:ok, l}
  defp ledger(attrs), do: current(Keyword.new(Map.take(attrs, [:fetch_fn])))

  defp write(attrs, type, payload) do
    append = Map.get(attrs, :append, &Crane.EventLog.append/3)
    append.(@stream, type, payload)
  end

  @spec declared(String.t() | nil) :: [{String.t(), map() | {:error, term()}}]
  def declared(dir \\ nil)
  def declared(nil), do: Enum.map(declared_sources(), fn {f, body, _source} -> {f, body} end)
  def declared(dir), do: read_designs(dir)

  defp declared_sources do
    operator = read_designs(default_dir())

    taken =
      MapSet.new(for {f, body} <- operator, do: (is_map(body) && body["id"]) || Path.rootname(f))

    runtime =
      for {f, body} <- read_designs(runtime_dir()),
          not MapSet.member?(taken, (is_map(body) && body["id"]) || Path.rootname(f)),
          do: {f, body, :runtime}

    Enum.map(operator, fn {f, body} -> {f, body, :operator} end) ++ runtime
  end

  @spec runtime_dir() :: String.t()
  def runtime_dir,
    do: Application.get_env(:crane, :experiment_runtime_dir, "/data/governance/experiments")

  @spec write_runtime(map(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def write_runtime(design, by, opts \\ []) do
    dir = Keyword.get(opts, :runtime_dir, runtime_dir())

    cond do
      not own_jobs?(design) ->
        {:error, :not_own_jobs}

      not (is_binary(design["id"]) and Regex.match?(@id_re, design["id"])) ->
        {:error, :bad_id}

      design["id"] in Keyword.get_lazy(opts, :priv_ids, &priv_ids/0) ->
        {:error, :id_taken_by_operator}

      true ->
        path = Path.join(dir, design["id"] <> ".json")
        File.mkdir_p!(dir)
        tmp = path <> ".tmp-#{System.unique_integer([:positive])}"

        File.write!(
          tmp,
          Jason.encode!(Map.merge(design, %{"opened_by" => by, "origin" => "inside_out"}),
            pretty: true
          )
        )

        File.rename!(tmp, path)
        {:ok, path}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp read_designs(dir) do
    case File.ls(dir) do
      {:ok, files} ->
        for f <- Enum.sort(files), String.ends_with?(f, ".json") do
          with {:ok, body} <- File.read(Path.join(dir, f)),
               {:ok, %{} = map} <- Jason.decode(body) do
            {f, map}
          else
            {:error, reason} -> {f, {:error, reason}}
            _ -> {f, {:error, :not_a_map}}
          end
        end

      _ ->
        []
    end
  end

  defp default_dir do
    case :code.priv_dir(:crane) do
      path when is_list(path) -> Path.join(to_string(path), "experiments")
      _ -> "priv/experiments"
    end
  end

  @spec sync(keyword()) :: map()
  def sync(opts \\ []) do
    attrs =
      opts
      |> Keyword.take([:ledger, :append])
      |> Map.new()
      |> Map.merge(%{origin: :outside_in, via: "operator:file", by: "operator"})

    empty = %{opened: [], amended: [], closed: [], refused: []}

    sources =
      case Keyword.get(opts, :designs_dir) do
        nil -> declared_sources()
        dir -> Enum.map(read_designs(dir), fn {f, body} -> {f, body, :operator} end)
      end

    Enum.reduce(sources, empty, fn
      {file, {:error, reason}, _}, acc ->
        %{acc | refused: acc.refused ++ [{file, reason}]}

      {file, %{} = map, :runtime}, acc ->
        ledger = Map.get(attrs, :ledger) || %{}

        if Map.has_key?(ledger, map["id"]) do
          acc
        else
          own = Map.merge(attrs, %{origin: :inside_out, via: "evolve", by: map["opened_by"]})
          own = Map.merge(own, Map.new(Keyword.take(opts, [:fetch_fn, :now])))

          case open(Map.drop(map, ["opened_by", "origin"]), own) do
            {:ok, %{id: id, event: :opened}} -> %{acc | opened: acc.opened ++ [id]}
            {:ok, _} -> acc
            {:error, :closed} -> acc
            {:error, reason} -> %{acc | refused: acc.refused ++ [{file, reason}]}
          end
        end

      {file, %{} = map, :operator}, acc ->
        {closing, design} = Map.pop(map, "closed")

        case open(design, attrs) do
          {:ok, %{id: id, event: event}} ->
            acc =
              if event in [:opened, :amended],
                do: Map.update!(acc, event, &(&1 ++ [id])),
                else: acc

            close_declared(acc, id, closing, attrs)

          {:error, :closed} ->
            acc

          {:error, reason} ->
            %{acc | refused: acc.refused ++ [{file, reason}]}
        end
    end)
  end

  defp close_declared(acc, id, %{"decision" => decision, "reason" => reason}, attrs) do
    case close(id, Map.merge(attrs, %{decision: decision, reason: reason})) do
      {:ok, :closed} -> %{acc | closed: acc.closed ++ [id]}
      _ -> acc
    end
  end

  defp close_declared(acc, _, _, _), do: acc

  @spec regime(map()) :: %{digest: String.t() | nil, modules: map()}
  def regime(%{"treatment" => [_ | _] = names}) do
    modules = Map.new(names, &{&1, module_md5(&1)})

    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(modules)))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    %{digest: digest, modules: modules}
  end

  def regime(_), do: %{digest: nil, modules: %{}}

  defp module_md5(name) do
    mod = Module.concat([name])

    if Code.ensure_loaded?(mod) do
      mod.module_info(:md5) |> Base.encode16(case: :lower)
    else
      "absent"
    end
  rescue
    _ -> "absent"
  end

  @spec readout(map(), [map()], keyword()) :: map()
  def readout(design, rows, opts \\ []) when is_map(design) and is_list(rows) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    alpha = Keyword.get(opts, :alpha, params().alpha)
    since = Keyword.get(opts, :since) || to_datetime(design["launched"])
    names = design["arms"]["names"]
    kind = design["outcome"]["kind"]
    rule = design["rule"]
    [a, b] = rule["compare"]

    units =
      rows
      |> Enum.map(&unit_row/1)
      |> Enum.filter(fn r ->
        r.arm in names and is_number(r.value) and
          (is_nil(since) or is_nil(r.at) or DateTime.compare(r.at, since) != :lt)
      end)

    by_arm = Enum.group_by(units, & &1.arm, & &1.value)
    arms = Map.new(names, fn name -> {name, arm_stats(Map.get(by_arm, name, []), kind)} end)

    week_ago = DateTime.add(now, -7, :day)

    recent =
      Enum.count(units, fn r -> not is_nil(r.at) and DateTime.compare(r.at, week_ago) != :lt end)

    xa = Map.get(by_arm, a, [])
    xb = Map.get(by_arm, b, [])
    {effect, p, mde} = compare(kind, xa, xb)

    powered = length(xa) >= design["min_n"] and length(xb) >= design["min_n"]
    past_date = past?(design["readout_by"], now)
    final = powered or past_date

    state =
      cond do
        not final -> "waiting"
        not powered -> "underpowered"
        met?(rule, effect, p, alpha) -> "met"
        true -> "null"
      end

    %{
      "id" => design["id"],
      "since" => since && DateTime.to_iso8601(since),
      "pool" => design["pool"],
      "arms" => arms,
      "compare" => [a, b],
      "outcome" => design["outcome"]["name"],
      "effect" => round4(effect),
      "p" => round4(p),
      "detectable_share" => round4(mde),
      "min_n" => design["min_n"],
      "powered" => powered,
      "past_date" => past_date,
      "final" => final,
      "state" => state,
      "says" =>
        case state do
          "met" -> rule["if_met"]
          "null" -> rule["if_null"]
          _ -> nil
        end,
      "recent_units" => recent,
      "capped" => Keyword.get(opts, :capped, false)
    }
  end

  defp unit_row(r) do
    %{
      arm: r[:arm] || r["arm"],
      value: r[:value] || r["value"],
      at: to_datetime(r[:at] || r["at"])
    }
  end

  defp arm_stats(values, "share") do
    n = length(values)
    %{"n" => n, "share" => if(n > 0, do: round4(Enum.count(values, &(&1 > 0)) / n))}
  end

  defp arm_stats(values, _),
    do: %{
      "n" => length(values),
      "median" => Stats.median(values),
      "mean" => round4(Stats.mean(values))
    }

  defp compare(_, [], _), do: {nil, nil, nil}
  defp compare(_, _, []), do: {nil, nil, nil}

  defp compare("share", xa, xb) do
    ka = Enum.count(xa, &(&1 > 0))
    kb = Enum.count(xb, &(&1 > 0))
    na = length(xa)
    nb = length(xb)
    %{p: p} = Stats.two_proportions(ka, na, kb, nb)
    {kb / nb - ka / na, p, Stats.detectable_share((ka + kb) / (na + nb), min(na, nb))}
  end

  defp compare(_, xa, xb) do
    %{p: p} = Stats.mann_whitney(xa, xb)
    {Stats.median(xb) - Stats.median(xa), p, nil}
  end

  defp met?(_, nil, _, _), do: false
  defp met?(_, _, nil, _), do: false

  defp met?(rule, effect, p, alpha) do
    size =
      case rule["direction"] do
        "less" -> effect
        "greater" -> -effect
        _ -> abs(effect)
      end

    size >= rule["min_effect"] and p < alpha
  end

  defp past?(date, now) do
    case parse_date(date) do
      {:ok, d} -> Date.compare(DateTime.to_date(now), d) == :gt
      _ -> false
    end
  end

  defp round4(nil), do: nil
  defp round4(v) when is_integer(v), do: v
  defp round4(v) when is_float(v), do: Float.round(v, 4)

  def collect_sql do
    """
    WITH arm AS (
      SELECT DISTINCT ON (e.metadata->>'correlation')
             e.metadata->>'correlation' AS unit,
             coalesce(e.data->>$3::text, nullif($11::text, '')) AS arm,
             e.created_at AS at
      FROM eventstore.events e
      WHERE e.event_type = $1::text
        AND e.created_at >= $2::text::timestamptz
        AND e.metadata->>'correlation' LIKE 'job:%'
        AND e.data @> $4::text::jsonb
        AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements($5::text::jsonb) AS x(m) WHERE e.data @> x.m)
      ORDER BY e.metadata->>'correlation', e.created_at
    ),
    outcome AS (
      SELECT e.metadata->>'correlation' AS unit,
             count(*) AS n,
             sum(CASE WHEN $9::text <> '' AND (e.data->>$9::text) ~ '^-?[0-9]+([.][0-9]+)?$'
                      THEN (e.data->>$9::text)::numeric ELSE 0 END) AS total
      FROM eventstore.events e
      WHERE e.event_type = $6::text
        AND e.created_at >= $2::text::timestamptz
        AND e.metadata->>'correlation' LIKE 'job:%'
        AND e.data @> $7::text::jsonb
        AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements($8::text::jsonb) AS x(m) WHERE e.data @> x.m)
      GROUP BY 1
    )
    SELECT a.unit, a.arm, a.at, coalesce(o.n, 0), coalesce(o.total, 0)
    FROM arm a LEFT JOIN outcome o USING (unit)
    ORDER BY a.at
    LIMIT $10::bigint
    """
  end

  def own_collect_sql do
    """
    WITH arm AS (
      SELECT DISTINCT ON (e.metadata->>'correlation')
             e.metadata->>'correlation' AS unit,
             coalesce(e.data->>$3::text, nullif($11::text, '')) AS arm,
             e.created_at AS at
      FROM eventstore.events e
      WHERE e.event_type = $1::text
        AND e.created_at >= $2::text::timestamptz
        AND e.metadata->>'correlation' LIKE 'job:%'
        AND e.data @> $4::text::jsonb
        AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements($5::text::jsonb) AS x(m) WHERE e.data @> x.m)
      ORDER BY e.metadata->>'correlation', e.created_at
    ),
    outcome AS (
      SELECT e.metadata->>'correlation' AS unit,
             count(*) AS n,
             sum(CASE WHEN $9::text <> '' AND (e.data->>$9::text) ~ '^-?[0-9]+([.][0-9]+)?$'
                      THEN (e.data->>$9::text)::numeric ELSE 0 END) AS total
      FROM eventstore.events e
      WHERE e.event_type = $6::text
        AND e.created_at >= $2::text::timestamptz
        AND e.metadata->>'correlation' LIKE 'job:%'
        AND e.data @> $7::text::jsonb
        AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements($8::text::jsonb) AS x(m) WHERE e.data @> x.m)
      GROUP BY 1
    ),
    ending AS (
      SELECT e.metadata->>'correlation' AS unit,
             true AS ended,
             bool_or(e.event_type = 'done' AND e.data @> '{"claimed": true, "evidence": "fresh"}'::jsonb) AS verified
      FROM eventstore.events e
      WHERE e.event_type IN ('done', 'error', 'killed')
        AND e.created_at >= $2::text::timestamptz
        AND e.metadata->>'correlation' IN (SELECT unit FROM arm)
      GROUP BY 1
    )
    SELECT a.unit, a.arm, a.at, coalesce(o.n, 0), coalesce(o.total, 0), coalesce(t.ended, false), coalesce(t.verified, false)
    FROM arm a LEFT JOIN outcome o USING (unit) LEFT JOIN ending t USING (unit)
    ORDER BY a.at
    LIMIT $10::bigint
    """
  end

  @spec collect_binds(map(), DateTime.t(), pos_integer()) :: [term()]
  def collect_binds(design, %DateTime{} = since, limit) do
    arms = design["arms"]
    pop = design["population"]
    o = design["outcome"]

    [
      arms["event"],
      DateTime.to_iso8601(since),
      arms["field"],
      Jason.encode!(Map.merge(arms["match"], pop["match"])),
      Jason.encode!(pop["exclude"]),
      o["event"],
      Jason.encode!(o["match"]),
      Jason.encode!(o["exclude"]),
      o["field"] || "",
      limit,
      arms["default"] || ""
    ]
  end

  @spec collect(map(), DateTime.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def collect(design, since, opts \\ [])

  def collect(%{"arms" => %{"source" => "recorded"}} = design, %DateTime{} = since, opts) do
    limit = Keyword.get(opts, :read_limit, params().read_limit)

    query =
      Keyword.get(opts, :query_fn, fn sql, binds ->
        Crane.Repo.query(sql, binds, timeout: 60_000)
      end)

    case query.(collect_sql(), collect_binds(design, since, limit)) do
      {:ok, %{rows: rows}} ->
        kind = design["outcome"]["kind"]

        units =
          Enum.map(rows, fn [unit, arm, at, n, total] ->
            %{unit: unit, arm: arm, at: at, value: value(kind, n, total)}
          end)

        {:ok, %{rows: units, capped: length(rows) >= limit}}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  def collect(
        %{"arms" => %{"source" => "hash"}, "scope" => @own_scope} = design,
        %DateTime{} = since,
        opts
      ) do
    limit = Keyword.get(opts, :read_limit, params().read_limit)

    query =
      Keyword.get(opts, :query_fn, fn sql, binds ->
        Crane.Repo.query(sql, binds, timeout: 60_000)
      end)

    case query.(own_collect_sql(), collect_binds(assigned_design(design), since, limit)) do
      {:ok, %{rows: rows}} ->
        kind = design["outcome"]["kind"]

        units =
          Enum.map(rows, fn
            [unit, arm, at, n, total, ended, verified] ->
              %{
                unit: unit,
                arm: arm,
                at: at,
                value: value(kind, n, total),
                ended: ended == true,
                verified: verified == true
              }

            [unit, arm, at, n, total] ->
              %{unit: unit, arm: arm, at: at, value: value(kind, n, total)}
          end)

        {:ok, %{rows: units, capped: length(rows) >= limit}}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  def collect(_, _, _), do: {:error, :no_reader}

  @spec assigned_design(map()) :: map()
  def assigned_design(%{"id" => id, "arms" => %{"names" => names}} = design) do
    Map.put(design, "arms", %{
      "source" => "recorded",
      "event" => @assigned,
      "match" => %{"experiment" => id},
      "field" => "arm",
      "default" => nil,
      "names" => names
    })
  end

  defp value("count", n, _), do: number(n)
  defp value("sum", _, total), do: number(total)
  defp value("share", n, _), do: if(number(n) > 0, do: 1, else: 0)

  defp number(v) when is_number(v), do: v
  defp number(%Decimal{} = v), do: Decimal.to_float(v)
  defp number(_), do: 0

  @spec read(map(), keyword()) :: {:ok, map(), [String.t()]} | {:error, term()}
  def read(%{design: design} = x, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    p = Keyword.get(opts, :params, params())
    attrs = opts |> Keyword.take([:append]) |> Map.new()
    since = since_of(x)
    collect = Keyword.get(opts, :collect_fn, &collect/2)

    case collect.(design, since) do
      {:ok, %{rows: rows} = got} ->
        out =
          readout(design, rows,
            now: now,
            since: since,
            alpha: p.alpha,
            capped: got[:capped] == true
          )

        out = if x.final, do: Map.put(out, "after_final", true), else: out
        last = x.last_readout

        changed =
          is_nil(x.final) and
            (is_nil(last) or last["state"] != out["state"] or last["final"] != out["final"])

        stale = not is_nil(last) and days_between(last["at"], now) >= p.reread_days

        wrote =
          if changed or stale do
            write(attrs, @readout, out)
            [@readout]
          else
            []
          end

        overdue =
          not is_nil(x.final) and out["recent_units"] > 0 and
            days_between(x.final["at"], now) >= p.overdue_days and
            (is_nil(x.last_overdue_at) or days_between(x.last_overdue_at, now) >= p.overdue_days)

        wrote =
          if overdue do
            write(attrs, @overdue, %{
              "id" => x.id,
              "state" => x.final["state"],
              "final_at" => x.final["at"] |> to_datetime() |> DateTime.to_iso8601(),
              "days" => days_between(x.final["at"], now),
              "recent_units" => out["recent_units"],
              "says" => x.final["says"]
            })

            wrote ++ [@overdue]
          else
            wrote
          end

        {:ok, out, wrote}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  end

  defp since_of(%{final: %{"since" => since}} = x) when is_binary(since),
    do: to_datetime(since) || since_of(%{x | final: nil})

  defp since_of(%{design: design} = x) do
    launched = to_datetime(design["launched"]) || x.opened_at || ~U[2000-01-01 00:00:00Z]

    case {design["pool"], List.last(x.boundaries || [])} do
      {"regime", %DateTime{} = b} ->
        if DateTime.compare(b, launched) == :gt, do: b, else: launched

      _ ->
        launched
    end
  end

  @spec describe(map()) :: String.t()
  def describe(out) do
    [a, b] = out["compare"]
    sa = out["arms"][a]
    sb = out["arms"][b]

    figure = fn s ->
      if Map.has_key?(s, "share"),
        do: "share #{inspect(s["share"])}",
        else: "median #{inspect(s["median"])}"
    end

    "#{out["state"]}: #{out["outcome"]}, #{a} #{figure.(sa)} (n=#{sa["n"]}) against #{b} #{figure.(sb)} (n=#{sb["n"]}), " <>
      "difference #{inspect(out["effect"])}, p=#{inspect(out["p"])}" <>
      if(out["says"], do: ". Registered next step: #{out["says"]}", else: "")
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    if Keyword.get(opts, :mode, mode()) == :off do
      %{disabled: "experiment_mode off"}
    else
      run(opts)
    end
  rescue
    e ->
      Logger.warning("[experiment] tick crashed: #{Exception.message(e)}")
      %{examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[experiment] tick exited: #{inspect(reason)}")
      %{examined: 0, error: "exit: #{inspect(reason)}"}
  end

  defp run(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    p = Keyword.get(opts, :params, params())
    seams = Keyword.take(opts, [:append, :fetch_fn])

    with {:ok, before} <- current(seams) do
      synced =
        sync(Keyword.merge(seams, designs_dir: Keyword.get(opts, :designs_dir), ledger: before))

      changed? = synced.opened != [] or synced.amended != [] or synced.closed != []
      {:ok, ledger} = if changed?, do: current(seams), else: {:ok, before}

      open =
        ledger |> Map.values() |> Enum.filter(&(&1.status == "open")) |> Enum.sort_by(& &1.id)

      acc0 = %{regimes: [], readouts: [], overdue: [], errors: [], acted: []}

      acc =
        Enum.reduce(open, acc0, fn x, acc ->
          {x, acc} = check_regime(x, acc, now, opts)

          cond do
            runtime_opened?(x) ->
              look(x, acc, now, p, opts)

            due?(x.id, now, p, opts) ->
              hold(x.id, now)

              case read(
                     x,
                     Keyword.merge(Keyword.take(opts, [:append, :collect_fn]),
                       now: now,
                       params: p
                     )
                   ) do
                {:ok, _readout, wrote} ->
                  acc =
                    if @readout in wrote, do: %{acc | readouts: acc.readouts ++ [x.id]}, else: acc

                  if @overdue in wrote, do: %{acc | overdue: acc.overdue ++ [x.id]}, else: acc

                {:error, reason} ->
                  Crane.FailSoft.record("experiment.read", {x.id, reason})
                  %{acc | errors: acc.errors ++ [x.id]}
              end

            true ->
              acc
          end
        end)

      Keyword.get(opts, :refresh_fn, &Crane.Experiment.Treatment.refresh/1).(
        Keyword.take(opts, [:fetch_fn])
      )

      Map.merge(acc, %{
        examined: length(open),
        opened: synced.opened,
        amended: synced.amended,
        closed: synced.closed,
        refused: Enum.map(synced.refused, fn {file, reason} -> "#{file}: #{inspect(reason)}" end)
      })
    else
      {:error, reason} ->
        Crane.FailSoft.record("experiment.ledger", reason)
        %{examined: 0, error: "ledger unreadable: #{inspect(reason) |> String.slice(0, 120)}"}
    end
  end

  defp look(x, acc, now, p, opts) do
    cond do
      not is_nil(Map.get(x, :acted)) ->
        acc

      is_map(x.final) and is_map(x.last_readout) and x.last_readout["final"] == true ->
        act(x, x.last_readout, acc, opts)

      true ->
        collect = Keyword.get(opts, :collect_fn, &collect/2)
        since = since_of(x)
        attrs = opts |> Keyword.take([:append]) |> Map.new()

        case collect.(x.design, since) do
          {:ok, %{rows: rows} = got} ->
            out =
              own_readout(x.design, rows,
                now: now,
                since: since,
                alpha: p.alpha,
                capped: got[:capped] == true
              )

            last = x.last_readout
            changed = is_nil(last) or last["state"] != out["state"]
            stale = not is_nil(last) and days_between(last["at"], now) >= p.reread_days

            acc =
              if changed or stale do
                write(attrs, @readout, out)
                %{acc | readouts: acc.readouts ++ [x.id]}
              else
                acc
              end

            if out["final"], do: act(x, out, acc, opts), else: acc

          {:error, reason} ->
            Crane.FailSoft.record("experiment.read", {x.id, reason})
            %{acc | errors: acc.errors ++ [x.id]}

          other ->
            Crane.FailSoft.record("experiment.read", {x.id, other})
            %{acc | errors: acc.errors ++ [x.id]}
        end
    end
  end

  @harm_points 0.10

  @spec own_readout(map(), [map()], keyword()) :: map()
  def own_readout(design, rows, opts \\ []) do
    ended = Enum.filter(rows, &ended?/1)
    out = readout(design, ended, opts)
    names = design["arms"]["names"]
    by_arm = Enum.group_by(ended, &(&1[:arm] || &1["arm"]))

    completion =
      Map.new(names, fn name ->
        units = Map.get(by_arm, name, [])
        n = length(units)
        k = Enum.count(units, &((&1[:verified] || &1["verified"]) == true))
        {name, %{"ended" => n, "verified" => k, "share" => if(n > 0, do: Float.round(k / n, 4))}}
      end)

    out =
      Map.merge(out, %{
        "completion" => completion,
        "units_running" => length(rows) - length(ended)
      })

    if out["final"] do
      [base, variant] = names
      bs = completion[base]["share"]
      vs = completion[variant]["share"]
      harm? = is_number(bs) and is_number(vs) and bs - vs > @harm_points

      out = Map.put(out, "looks", 1)

      if harm?,
        do:
          Map.merge(out, %{
            "state" => "harm",
            "says" => nil,
            "harm" => %{
              "baseline_share" => bs,
              "variant_share" => vs,
              "points" => Float.round((bs - vs) * 100, 1)
            }
          }),
        else: out
    else
      blind = Map.new(out["arms"], fn {name, s} -> {name, %{"n" => s["n"]}} end)

      Map.merge(out, %{
        "arms" => blind,
        "effect" => nil,
        "p" => nil,
        "detectable_share" => nil,
        "completion" => Map.new(completion, fn {k, v} -> {k, Map.take(v, ["ended"])} end)
      })
    end
  end

  defp ended?(r) do
    case Map.get(r, :ended, Map.get(r, "ended")) do
      false -> false
      _ -> true
    end
  end

  defp act(x, out, acc, opts) do
    verdict = x.final || if(out["final"] == true, do: %{"state" => out["state"]})

    cond do
      not runtime_opened?(x) or not is_nil(Map.get(x, :acted)) or is_nil(verdict) ->
        acc

      verdict["state"] == "met" ->
        propose = Keyword.get(opts, :propose_fn, &Crane.Evolution.Ledger.propose/2)
        product = if_met_product(x.design, x.by)

        ctx = %{
          by: x.by,
          origin: :inside_out,
          experiment: x.id,
          rationale: "Experiment #{x.id} met its pre-registered rule. " <> describe(out),
          readout: out
        }

        case safe_propose(propose, product, ctx) do
          {:ok, change} ->
            change_id = change_id(change)

            write(Map.new(Keyword.take(opts, [:append])), @acted, %{
              "id" => x.id,
              "state" => "met",
              "action" => "proposed through the #{product["door"]} door",
              "door" => product["door"],
              "change" => change_id,
              "looks" => 1
            })

            close_runtime(
              x,
              "if_met: #{product["door"]} change #{change_id || "proposed"}",
              describe(out),
              opts
            )

            %{acc | acted: acc.acted ++ [x.id]}

          {:error, why} ->
            Crane.FailSoft.record("experiment.act", {x.id, why})
            %{acc | errors: acc.errors ++ [x.id]}
        end

      true ->
        action =
          case verdict["state"] do
            "harm" ->
              "none (harm guard: the variant's verified-completion share fell by #{get_in(out, ["harm", "points"])} points; the baseline held)"

            _ ->
              "none (the baseline held)"
          end

        write(Map.new(Keyword.take(opts, [:append])), @acted, %{
          "id" => x.id,
          "state" => verdict["state"],
          "action" => action,
          "looks" => 1
        })

        close_runtime(x, action, describe(out), opts)
        %{acc | acted: acc.acted ++ [x.id]}
    end
  end

  defp safe_propose(propose, product, ctx) do
    case propose.(product, ctx) do
      {:ok, change} -> {:ok, change}
      {:error, reason, hint} -> {:error, {reason, hint}}
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp change_id(%{} = c), do: c[:id] || c["id"]
  defp change_id(_), do: nil

  defp close_runtime(x, decision, reason, opts) do
    attrs =
      opts
      |> Keyword.take([:append])
      |> Map.new()
      |> Map.merge(%{
        origin: :inside_out,
        via: "experiment:verdict",
        by: @runtime_by,
        decision: decision,
        reason: reason,
        ledger: %{x.id => x}
      })

    close(x.id, attrs)
  end

  @spec if_met_product(map(), String.t() | nil, (String.t() -> String.t() | nil)) :: map()
  def if_met_product(design, opener \\ nil, standing_fn \\ &standing_body/1)

  def if_met_product(
        %{
          "if_met" => %{"door" => "role"} = m,
          "treatment" => %{"kind" => "role_doc", "body" => body}
        },
        _,
        _
      ),
      do:
        Map.merge(m, %{
          "door" => "role",
          "name" => Crane.ActorRole.standing_name(),
          "body" => body
        })

  def if_met_product(
        %{
          "if_met" => %{"door" => "role"} = m,
          "treatment" => %{"kind" => "hint", "line" => line}
        },
        opener,
        standing_fn
      ) do
    body =
      case is_binary(opener) && standing_fn.(opener) do
        b when is_binary(b) and b != "" -> b <> "\n\n" <> line
        _ -> line
      end

    Map.merge(m, %{"door" => "role", "name" => Crane.ActorRole.standing_name(), "body" => body})
  end

  def if_met_product(
        %{
          "if_met" => %{"door" => "form"} = m,
          "treatment" => %{"kind" => "prefetch", "key" => key}
        },
        _,
        _
      ),
      do: Map.merge(m, %{"door" => "form", "key" => key, "kind" => "prefetch"})

  def if_met_product(%{"if_met" => %{} = m}, _, _), do: m
  def if_met_product(_, _, _), do: %{}

  defp standing_body(actor_id) do
    case Crane.ActorRole.standing(Crane.ExpertiseDirectoryServer.actors_root(), actor_id) do
      %{body: b} -> b
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp check_regime(%{design: design} = x, acc, now, opts) do
    %{digest: digest, modules: modules} = Keyword.get(opts, :regime_fn, &regime/1).(design)

    if is_nil(digest) or digest == x.treatment do
      {x, acc}
    else
      attrs = opts |> Keyword.take([:append]) |> Map.new()

      write(attrs, @regime, %{
        "id" => x.id,
        "treatment" => digest,
        "was" => x.treatment,
        "modules" => modules
      })

      boundaries = if is_nil(x.treatment), do: x.boundaries, else: x.boundaries ++ [now]
      {%{x | treatment: digest, boundaries: boundaries}, %{acc | regimes: acc.regimes ++ [x.id]}}
    end
  end

  defp due?(id, now, p, opts) do
    case {Keyword.get(opts, :force, false), Map.get(:persistent_term.get(@checked, %{}), id)} do
      {true, _} -> true
      {_, nil} -> true
      {_, %DateTime{} = at} -> DateTime.diff(now, at, :second) >= p.check_hours * 3600
    end
  end

  defp hold(id, now),
    do: :persistent_term.put(@checked, Map.put(:persistent_term.get(@checked, %{}), id, now))

  @spec status(keyword()) :: map()
  def status(opts \\ []) do
    case current(opts) do
      {:ok, ledger} ->
        %{
          mode: mode(),
          experiments:
            ledger
            |> Map.values()
            |> Enum.sort_by(& &1.id)
            |> Enum.map(fn x ->
              %{
                id: x.id,
                status: x.status,
                state: x.last_readout && x.last_readout["state"],
                final: x.final,
                amended: x.amended,
                regimes: length(x.boundaries),
                closed: x.closed
              }
            end)
        }

      {:error, reason} ->
        %{mode: mode(), error: inspect(reason) |> String.slice(0, 200)}
    end
  end

  @spec view(String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def view(id \\ nil, opts \\ []) do
    assignments = Keyword.get(opts, :assignments_fn, &Crane.Experiment.Treatment.assignments/1)

    row = fn x, with_design? ->
      base = %{
        id: x.id,
        status: x.status,
        origin: Map.get(x, :origin),
        by: Map.get(x, :by),
        opened_at: x.opened_at,
        state: x.last_readout && x.last_readout["state"],
        final: x.final,
        acted: Map.get(x, :acted),
        closed: x.closed,
        last_readout: x.last_readout,
        assignments: if(own_jobs?(x.design), do: assignments.(x)),
        hypothesis: x.design && x.design["hypothesis"]
      }

      if with_design?, do: Map.put(base, :design, x.design), else: base
    end

    with {:ok, ledger} <- current(Keyword.take(opts, [:fetch_fn])) do
      case id do
        nil ->
          {:ok,
           %{
             mode: mode(),
             experiments:
               ledger |> Map.values() |> Enum.sort_by(& &1.id) |> Enum.map(&row.(&1, false))
           }}

        id ->
          case ledger[id] do
            nil -> {:error, :not_found}
            x -> {:ok, row.(x, true)}
          end
      end
    end
  end

  defp stringify(map), do: map |> Jason.encode!() |> Jason.decode!()

  defp parse_date(v) when is_binary(v), do: Date.from_iso8601(v)
  defp parse_date(_), do: {:error, :no_date}

  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")

  defp to_datetime(v) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _} ->
        dt

      _ ->
        case NaiveDateTime.from_iso8601(v) do
          {:ok, n} -> DateTime.from_naive!(n, "Etc/UTC")
          _ -> nil
        end
    end
  end

  defp to_datetime(_), do: nil

  defp days_between(from, to) do
    case {to_datetime(from), to_datetime(to)} do
      {%DateTime{} = a, %DateTime{} = b} -> div(DateTime.diff(b, a, :second), 86_400)
      _ -> 0
    end
  end
end
