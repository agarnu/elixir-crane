# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Doors.Experiment do
  @moduledoc """
  This module is the experiment door of the self-evolution system. It validates a proposed
  experiment design, admits it, and opens it so that an actor's own jobs are split by job id
  into a baseline arm and a variant arm. A design with several members is held until every
  other member consents through a join product, and it lapses after seven days without full
  consent. The door also reports status, enacts the opening on the experiment ledger, verifies
  the recorded entry, and builds the guidance text returned to proposers when a design is
  incomplete.
  - validate/2 checks a proposed design or join and returns an error with a hint when it is
    incomplete.
  - open/2 records consent or a pending proposal, or opens a one-member experiment.
  - enact/1 opens the experiment on the ledger and refreshes its treatment.
  - status/1 and verify/2 report whether an experiment is deciding, lapsed, open, or missing.
  - example/0 returns a complete design as JSON for the proposer to copy.
  """

  @behaviour Crane.Evolution.Door

  alias Crane.Experiment

  @lapse_days 7
  @if_null "drop: the baseline held, nothing changes"
  @advice "Restrict the units to ONE kind of request with goal_prefix (the opening words those goals share) or channel: " <>
            "different kinds of job in the two arms add their own differences to the noise between runs. " <>
            "With 20 to 40 jobs per arm only a large effect can meet the rule, and a null result means the baseline is kept. " <>
            "The rule is applied once, when both arms have min_n ended jobs or on readout_by; " <>
            "a variant whose share of verified completions is more than 10 points below the baseline's is not kept, whatever the outcome."
  @door_attrs [
    :fetch_fn,
    :ledger,
    :now,
    :profile_fn,
    :form_fn,
    :manifest_fn,
    :priv_ids,
    :unit_cap
  ]

  @impl true
  def kind, do: "experiment"

  @impl true
  def validate(product, ctx) when is_map(product) and is_map(ctx) do
    p = stringify(product)
    by = get(ctx, :by)

    cond do
      not (is_binary(by) and by != "") ->
        {:error, :no_proposer, "A product is proposed by an actor: ctx.by is missing."}

      is_binary(p["join"]) ->
        validate_join(p["join"], by, ctx)

      is_map(p["design"]) ->
        validate_design(p["design"], by, ctx)

      true ->
        {:error, :no_design,
         hint("there is no design: send {\"door\": \"experiment\", \"design\": {...}}")}
    end
  rescue
    e ->
      {:error, :invalid,
       "The product could not be read (#{Exception.message(e) |> String.slice(0, 200)}). " <>
         hint(nil)}
  end

  def validate(_, _), do: {:error, :invalid, hint(nil)}

  defp validate_join(id, by, ctx) do
    with {:ok, pooled} <- Experiment.pooled_current(seams(ctx)),
         %{} = x <- pooled[id] || {:error, :not_proposed} do
      cond do
        by == x.by ->
          {:error, :own_experiment,
           "You opened #{id}: your consent is your proposal. Nothing to send."}

        by not in x.members ->
          {:error, :not_a_member,
           "#{id} lists #{Enum.join(x.members, ", ")} as members; you are not one of them, so you cannot consent to it."}

        by in x.consented ->
          {:error, :already_consented,
           "Your consent to #{id} is already recorded. Nothing to send."}

        true ->
          {:ok, %{"door" => "experiment", "join" => id, "by" => by}}
      end
    else
      {:error, :not_proposed} ->
        {:error, :not_proposed,
         "No pooled experiment #{id} is waiting for consent. If you meant to open one, send {\"door\": \"experiment\", \"design\": {...}}."}

      {:error, _} ->
        {:error, :ledger_unreadable,
         "The experiment ledger could not be read; propose the same product again later."}
    end
  end

  defp validate_design(raw, by, ctx) do
    d = fill(raw, by, ctx)

    case Experiment.check(d) do
      {:error, reason} ->
        {:error, reason_atom(reason), hint(missing(reason))}

      {:ok, _} ->
        if d["include_activation"] == true and not is_nil(get(ctx, :workshop)),
          do:
            {:error, :include_activation_in_workshop,
             hint(
               "include_activation: leave it out; a workshop's experiment never splits activation or workshop jobs"
             )},
          else: admit_design(d, by, ctx)
    end
  end

  defp admit_design(d, by, ctx) do
    attrs = Map.merge(door_attrs(ctx), %{by: by, assume_consent: true})

    case Experiment.admit_own_jobs(d, attrs) do
      {:ok, checked} -> {:ok, %{"door" => "experiment", "design" => checked, "by" => by}}
      {:error, :self_open, reason} -> {:error, reason_atom(reason), hint(missing(reason))}
    end
  end

  defp fill(raw, by, ctx) do
    cap = Map.get(door_attrs(ctx), :unit_cap) || Crane.Evolution.params().own_jobs_unit_cap
    members = raw["members"] || [by]
    members = if is_list(members), do: members, else: [by]

    base = %{
      "schema" => "crane-experiment/1",
      "unit" => "job",
      "scope" => "own_jobs",
      "arms" => %{"source" => "hash", "names" => [Experiment.baseline(), "variant"]},
      "max_units" => cap * length(members)
    }

    d = base |> Map.merge(raw) |> Map.put("members", members)
    d = Map.put_new_lazy(d, "id", fn -> default_id(by, d) end)

    case d["rule"] do
      %{} = rule ->
        Map.put(
          d,
          "rule",
          Map.merge(rule, %{"if_met" => if_met_text(d["if_met"]), "if_null" => @if_null})
        )

      _ ->
        d
    end
  end

  defp default_id(by, d) do
    slug = by |> String.downcase() |> String.replace(~r/[^a-z0-9_-]/, "-") |> String.slice(0, 40)

    hex =
      :crypto.hash(:sha256, :erlang.term_to_binary(Experiment.digest(d)))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 8)

    "exp-#{slug}-#{hex}"
  end

  defp if_met_text(%{"door" => "role"}),
    do: "propose the variant for the standing role document (role door)"

  defp if_met_text(%{"door" => "form", "key" => k}),
    do: "propose the prefetch form for #{k} (form door, decided by peers)"

  defp if_met_text(%{"door" => d}) when is_binary(d), do: "propose through the #{d} door"
  defp if_met_text(_), do: "nothing is registered"

  @impl true
  def open(%{"join" => id} = p, ctx) do
    by = p["by"] || get(ctx, :by)

    append(ctx).(Experiment.stream(), "experiment_consented", %{
      "id" => id,
      "member" => by,
      "via" => "evolve"
    })

    {:ok,
     %{
       decision: nil,
       artefact: %{ref: "experiment:#{id}/consent/#{by}", sha256: nil},
       note:
         "Your consent to #{id} is recorded. The experiment opens once every member has consented; nothing more is needed from you."
     }}
  end

  def open(%{"design" => d} = p, ctx) do
    by = p["by"] || get(ctx, :by)
    [_ | others] = d["members"]
    ref = %{ref: "experiment:#{d["id"]}", sha256: sha(d)}

    cond do
      others == [] ->
        case admitted(d, open_attrs(d, by, [], ctx)) do
          {:ok, _} -> {:ok, %{decision: nil, artefact: ref, note: opened_note(d)}}
          {:error, reason} -> {:error, reason_atom(reason), hint(missing(reason))}
        end

      true ->
        append(ctx).(Experiment.stream(), "experiment_proposed", %{
          "id" => d["id"],
          "design" => d,
          "members" => d["members"],
          "by" => by
        })

        {:ok,
         %{
           decision: %{kind: :record, id: d["id"]},
           artefact: ref,
           note:
             "#{d["id"]} waits for the consent of #{Enum.join(others, ", ")}. Each of them consents by proposing " <>
               ~s({"door": "experiment", "join": "#{d["id"]}"}) <>
               ". If not all have consented within #{@lapse_days} days, it lapses and nothing opens."
         }}
    end
  end

  @impl true
  def status(change) do
    p = product(change)

    case p do
      %{"join" => _} ->
        :passed

      %{"design" => %{"members" => [_]}} ->
        :passed

      %{"design" => %{"id" => id}} ->
        case Experiment.pooled_current(seams(change)) do
          {:ok, pooled} ->
            case pooled[id] do
              nil -> {:held, "the proposal of #{id} is not on the experiment ledger yet"}
              x -> pooled_status(x, now(change))
            end

          {:error, _} ->
            {:held, "the experiment ledger could not be read"}
        end

      _ ->
        :rejected
    end
  end

  defp pooled_status(x, now) do
    cond do
      Enum.all?(x.members -- [x.by], &(&1 in x.consented)) ->
        :passed

      is_struct(x.at, DateTime) and DateTime.diff(now, x.at, :second) >= @lapse_days * 86_400 ->
        :lapsed

      true ->
        :deciding
    end
  end

  @impl true
  def enact(change) do
    case product(change) do
      %{"join" => id} ->
        {:ok, %{consented: id}}

      %{"design" => %{"members" => [_ | others]} = d} = p ->
        consented =
          if others == [] do
            []
          else
            case Experiment.pooled_current(seams(change)) do
              {:ok, pooled} -> (pooled[d["id"]] || %{consented: []}).consented
              _ -> []
            end
          end

        case open_now(d, p["by"] || get(change, :by), consented, change) do
          {:ok, event} -> {:ok, %{experiment: d["id"], event: event}}
          {:error, reason} -> {:error, reason}
        end

      _ ->
        {:error, :no_product}
    end
  end

  @impl true
  def verify(change, _result) do
    case product(change) do
      %{"join" => id} ->
        case Experiment.consents(seams(change)) do
          {:ok, all} ->
            if get(change, :by) in Map.get(all, id, []) or
                 product(change)["by"] in Map.get(all, id, []),
               do: :ok,
               else: {:error, :consent_not_recorded}

          {:error, r} ->
            {:error, r}
        end

      %{"design" => %{"id" => id}} ->
        case Experiment.current(seams(change)) do
          {:ok, %{^id => %{status: "open"}}} -> :ok
          {:ok, %{^id => %{status: s}}} -> {:error, {:not_open, s}}
          {:ok, _} -> {:error, :not_on_ledger}
          {:error, r} -> {:error, r}
        end

      _ ->
        {:error, :no_product}
    end
  end

  @impl true
  def readback(_change), do: nil

  defp open_now(d, by, consented, holder) do
    opts = opts(holder)
    attrs = open_attrs(d, by, consented, holder)

    with {:ok, _} <- admitted(d, attrs),
         {:ok, _path} <-
           Experiment.write_runtime(d, by, Keyword.take(opts, [:priv_ids]) ++ dir_opt(opts)),
         {:ok, %{event: event}} <- Experiment.open(d, attrs) do
      Keyword.get(opts, :refresh_fn, &Crane.Experiment.Treatment.refresh/1).(
        Keyword.take(opts, [:fetch_fn])
      )

      {:ok, event}
    end
  end

  defp open_attrs(_d, by, consented, holder) do
    attrs =
      Map.merge(door_attrs(holder), %{
        origin: :inside_out,
        via: "evolve",
        by: by,
        consented: consented
      })

    Map.merge(attrs, Map.new(Keyword.take(opts(holder), [:append])))
  end

  defp admitted(d, attrs) do
    case Experiment.admit_own_jobs(d, attrs) do
      {:ok, checked} -> {:ok, checked}
      {:error, :self_open, reason} -> {:error, reason}
    end
  end

  defp dir_opt(opts), do: Keyword.take(opts, [:runtime_dir])

  defp opened_note(d) do
    "#{d["id"]} is accepted and opens when the runtime enacts this change (not while self-evolution is held or frozen). " <>
      "From then your jobs#{scope_text(d)} fall into baseline or variant by job id until #{d["max_units"]} have; " <>
      "the rule is applied by #{d["readout_by"]} at the latest. If it is met, the runtime proposes: #{d["rule"]["if_met"]}. Otherwise nothing changes. " <>
      "To see it: GET /experiments/#{d["id"]}."
  end

  defp scope_text(d) do
    [
      if(d["channel"], do: " on #{d["channel"]}"),
      if(d["goal_prefix"], do: " whose goal starts \"#{d["goal_prefix"]}\"")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("")
  end

  defp missing(:no_hypothesis),
    do:
      "hypothesis: one sentence (20 characters or more) saying what you expect the variant to do"

  defp missing(:no_arms),
    do: "arms: leave them out (the default is baseline and variant, by job id)"

  defp missing(:no_primary_outcome), do: "outcome: what is counted per job (see the example)"

  defp missing(:no_rule),
    do:
      "rule: compare [\"baseline\", \"variant\"], direction (greater: the baseline's figure is higher; less: lower), min_effect"

  defp missing(:no_min_n), do: "min_n: units per arm before the rule is applied, at least 10"

  defp missing(:no_readout_by),
    do:
      "readout_by: a date (YYYY-MM-DD) within 30 days, when the rule is applied whatever the count"

  defp missing(:bad_id), do: "id: lower case a to z, digits, - and _ (or leave it out)"
  defp missing({:check, r}), do: missing(r)
  defp missing({:bad_arms, why}), do: "arms: #{why}"
  defp missing({:bad_outcome, why}), do: "outcome: #{why}"
  defp missing({:bad_rule, why}), do: "rule: #{why}"
  defp missing({:bad_own, why}), do: why

  defp missing(:not_own_jobs),
    do: "scope: \"own_jobs\" (or leave it out): an experiment you open splits only your own jobs"

  defp missing(:opener_not_first_member), do: "members: you first (or leave it out)"

  defp missing(:population_outside_members),
    do: "population: name no actor other than the members"

  defp missing(:arms_not_hash), do: "arms: leave them out (baseline and variant, by job id)"
  defp missing(:arms_not_two), do: "arms: exactly two, baseline and variant (or leave them out)"
  defp missing(:first_arm_not_baseline), do: "arms: the first is named \"baseline\""
  defp missing(:min_n_below_10), do: "min_n: at least 10"
  defp missing(:readout_by_past), do: "readout_by: a date after today"
  defp missing(:readout_by_too_far), do: "readout_by: at most 30 days from today"

  defp missing(:max_units_below_two_min_n),
    do: "max_units: at least twice min_n, or both arms cannot reach min_n"

  defp missing({:treatment, why}), do: "treatment: #{why}"

  defp missing(:no_if_met),
    do:
      "if_met: {\"door\": \"role\"} for a role_doc or hint treatment, or {\"door\": \"form\", \"key\": <the routine key>} for a prefetch"

  defp missing({:if_met_mismatch, why}), do: "if_met: #{why}"

  defp missing(:id_taken_by_operator),
    do: "id: an operator's experiment has this id; choose another or leave it out"

  defp missing(:already_registered),
    do:
      "id: an experiment with this id is already registered with another design; choose another id"

  defp missing(:ledger_unreadable),
    do: "nothing in your design: the experiment ledger could not be read; propose again later"

  defp missing({:member_has_open_experiment, m, id}),
    do:
      "#{m} already has #{id} open; one own-jobs experiment per actor at a time — wait for its readout"

  defp missing({:consent_missing, ms}),
    do: "consent: #{Enum.join(ms, ", ")} have not consented yet"

  defp missing({:over_unit_cap, n, cap}),
    do:
      "max_units: #{n} is over the cap of #{cap} (#{Crane.Evolution.params().own_jobs_unit_cap} per consenting member)"

  defp missing(other), do: inspect(other)

  defp hint(nil), do: "Send a design like this one: " <> example() <> " " <> @advice

  defp hint(first),
    do:
      "First thing missing — #{first}. " <>
        @advice <> " A complete design to copy and edit: " <> example()

  def example do
    Jason.encode!(%{
      "door" => "experiment",
      "design" => %{
        "hypothesis" =>
          "Jobs served the variant role document end in fewer model calls than jobs served my standing one.",
        "treatment" => %{
          "kind" => "role_doc",
          "body" => "<the variant text of your role document>"
        },
        "outcome" => %{
          "name" => "model calls per job",
          "kind" => "count",
          "event" => "vendor_llm_call"
        },
        "rule" => %{
          "compare" => ["baseline", "variant"],
          "direction" => "greater",
          "min_effect" => 1
        },
        "min_n" => 15,
        "max_units" => 40,
        "readout_by" => Date.to_iso8601(Date.add(Date.utc_today(), 21)),
        "goal_prefix" =>
          "<the opening words shared by the goals of ONE kind of request you receive>",
        "if_met" => %{"door" => "role"}
      }
    })
  end

  defp reason_atom(r) when is_atom(r), do: r

  defp reason_atom(r) when is_tuple(r) and is_atom(elem(r, 0)),
    do: if(elem(r, 0) == :check, do: reason_atom(elem(r, 1)), else: elem(r, 0))

  defp reason_atom(_), do: :invalid

  defp product(change) when is_map(change) do
    case get(change, :product) do
      %{} = p -> stringify(p)
      _ -> %{}
    end
  end

  defp product(_), do: %{}

  defp get(m, k) when is_map(m), do: Map.get(m, k) || Map.get(m, Atom.to_string(k))
  defp get(_, _), do: nil

  defp opts(holder) do
    case get(holder, :experiment_opts) do
      o when is_list(o) -> o
      _ -> []
    end
  end

  defp seams(holder), do: Keyword.take(opts(holder), [:fetch_fn])

  defp door_attrs(holder), do: opts(holder) |> Keyword.take(@door_attrs) |> Map.new()

  defp append(holder), do: Keyword.get(opts(holder), :append, &append_default/3)

  defp append_default(stream, type, payload),
    do: Crane.EventLog.append(stream, type, Crane.JsonSafe.sanitize(payload))

  defp now(holder), do: Keyword.get(opts(holder), :now) || DateTime.utc_now()

  defp sha(d), do: :crypto.hash(:sha256, Jason.encode!(d)) |> Base.encode16(case: :lower)

  defp stringify(map), do: map |> Jason.encode!() |> Jason.decode!()
end
