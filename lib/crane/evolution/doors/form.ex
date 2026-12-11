# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Doors.Form do
  @moduledoc """
  Door through which the evolution ledger proposes putting a routine into the prefetch form.
  It accepts only prefetch proposals for a routine key the caller owns, or a member's routine
  when raised inside a workshop, and requires the routine's newest profile to contain at least
  one read-only call and a common goal-prefix guard. Accepted proposals open a
  routine_form:embed petition for peer sign-off. Once it passes, the module claims the
  petition's mandate, gates the action, and embeds the form, then verifies the embedding and
  defines a fallback-event readback over 14 days.
  - validate/2: checks kind, key format, ownership, and profile
  - open/2: opens the routine_form:embed petition
  - status/1: maps petition state to a decision state
  - enact/1: embeds the form under the petition's mandate
  - verify/2 and readback/1: confirm the embedding and set the fallback metric
  """
  @behaviour Crane.Evolution.Door

  alias Crane.Governance.PipelineServer
  alias Crane.Improvement.{RoutineForm, RoutineProfile}
  alias Crane.Mandate.{Gate, Petition}

  @action "routine_form:embed"

  @fields ~s({"door": "form", "key": "curiosity_loop/your-id:1a2b3c4d", "kind": "prefetch"})

  @impl true
  def kind, do: "form"

  def action, do: @action

  def example, do: @fields

  @impl true
  def validate(product, ctx) do
    key = product["key"]
    kind = product["kind"] || "prefetch"
    row_fn = Application.get_env(:crane, :evolution_form_row_fn, &RoutineProfile.newest_row/1)

    cond do
      kind != "prefetch" ->
        {:error, :schema,
         "only the prefetch form is proposed through this door (got #{inspect(kind)}); other forms are the operator's."}

      not (is_binary(key) and Regex.match?(~r/\A.+:[0-9a-f]{8}\z/, key)) ->
        {:error, :schema,
         "key is required: a routine key \"<channel>/<actor>:<8 hex>\". A full form product: " <>
           @fields}

      not own_routine?(key, ctx) ->
        {:error, :schema,
         "routine #{key} is not yours (#{RoutineForm.caller_of(key)}): you may name only your own routines, " <>
           "or, from inside a workshop, a member's whose own sound review of this product is its consent."}

      RoutineForm.current(key).form == "prefetch" ->
        {:error, :schema, "routine #{key} is already in the prefetch form; nothing to propose."}

      true ->
        from_profile(key, row_fn.(key))
    end
  end

  defp own_routine?(key, ctx) do
    actor = key |> RoutineForm.caller_of() |> String.split("/") |> List.last()

    actor == ctx.by or
      (is_binary(Map.get(ctx, :workshop)) and actor in List.wrap(Map.get(ctx, :signers)))
  end

  defp from_profile(key, nil),
    do:
      {:error, :schema,
       "routine #{key} has no profile yet (no routine_profiled row): it has to recur before a form can be built for it."}

  defp from_profile(key, row) when is_map(row) do
    rules =
      (row["rules"] || row[:rules] || [])
      |> Enum.map(&RoutineProfile.normalize_rule/1)
      |> Enum.reject(&is_nil/1)

    read_only = Enum.filter(rules, &RoutineProfile.read_only?/1)
    guard = RoutineForm.normalize_guard(row["guard"] || row[:guard])

    cond do
      read_only == [] ->
        {:error, :schema,
         "routine #{key}'s profile has no predictable read-only call, so a prefetch would make nothing; nothing was proposed."}

      is_nil(guard) ->
        {:error, :schema,
         "routine #{key}'s goals share no common head (no guard), so a prefetch could not tell its jobs apart; nothing was proposed."}

      true ->
        {:ok,
         %{
           "key" => key,
           "kind" => "prefetch",
           "rules" => Enum.map(read_only, &stringify_rule/1),
           "guard" => %{"goal_prefix" => guard.goal_prefix},
           "signature" => row["signature"] || row[:signature],
           "jobs" => row["jobs"] || row[:jobs]
         }}
    end
  end

  defp stringify_rule(r) do
    %{
      "tool" => r.tool,
      "const_params" => r.const_params,
      "bind" => r.bind && Map.new(r.bind, fn {k, v} -> {to_string(k), v} end)
    }
  end

  @doc false
  def dry_run(p, _ctx),
    do:
      "would open a routine_form:embed petition for #{p["key"]} (#{length(p["rules"])} read-only call(s)) before two peers"

  @impl true
  def open(p, ctx) do
    opts =
      [
        rationale: facts(p, ctx),
        cycle: %{type: :action, ref: "evolution:" <> to_string(Map.get(ctx, :change_id))},
        server: server()
      ]

    case Petition.open(ctx.by, @action, %{"key" => p["key"], "kind" => "prefetch"}, opts) do
      {:ok, %{pipeline: pid}} when is_binary(pid) ->
        {:ok,
         %{
           decision: %{kind: :pipeline, id: pid},
           artefact: %{
             ref: "form:prefetch:" <> p["key"],
             sha256:
               Crane.Evolution.Change.fingerprint(%{"rules" => p["rules"], "guard" => p["guard"]})
           },
           note:
             "Petition #{pid} asks two peers to sign off putting #{p["key"]} in the prefetch form. If they pass it, the " <>
               "runtime embeds it; it reverts itself if it faults. evolve action=status shows where it stands."
         }}

      {:error, reason} ->
        {:error, :refused,
         "the routine_form:embed petition could not be opened: #{inspect(reason, limit: 6)}."}

      other ->
        {:error, :refused,
         "the routine_form:embed petition did not open a vote (#{inspect(other, limit: 6)})."}
    end
  end

  defp facts(p, ctx) do
    calls =
      Enum.map_join(p["rules"], "; ", fn r ->
        bound = if r["bind"], do: " + #{r["bind"]["param"]} from the goal", else: ""
        "#{r["tool"]} #{Jason.encode!(r["const_params"] || %{})}#{bound}"
      end)

    "Put routine #{p["key"]} in the prefetch form for #{ctx.by} (evolution change #{Map.get(ctx, :change_id)}). " <>
      "Facts from its newest profile: signature #{p["signature"]}; #{p["jobs"]} jobs profiled; guard: goals starting " <>
      "#{inspect(p["guard"]["goal_prefix"])}. At step 1 of each such job the runtime would make these read-only calls: #{calls}. " <>
      "It reverts itself after repeated faults."
  end

  @impl true
  def status(%{decision: %{id: pid}}) when is_binary(pid) do
    case PipelineServer.get(server(), pid) do
      %{status: :open} -> :deciding
      %{status: s} when s in [:passed, :overridden] -> :passed
      %{status: :rejected} -> :rejected
      %{status: s} when s in [:withdrawn, :lapsed] -> :lapsed
      nil -> {:held, "petition #{pid} is not on this node's pipeline server"}
      %{status: other} -> {:held, "petition #{pid} is #{other}"}
    end
  catch
    :exit, _ -> {:held, "the pipeline server could not be read"}
  end

  @impl true
  def enact(%{by: by, product: p, decision: %{id: pid}} = c) do
    key = p["key"]
    instance = %{"key" => key, "kind" => "prefetch"}

    case RoutineForm.current(key) do
      %{form: "prefetch", via: "petition:" <> ^pid} ->
        {:ok, %{"embedded" => key, "already" => true}}

      _ ->
        with {:ok, mandate} <- claim(pid, by),
             :ok <- admitted_by_mandate(instance, by, mandate),
             {:ok, {:mandate, _}} <-
               Gate.require(@action, instance, by, channel: nil, context: %{change: c.id}),
             {:ok, form} <-
               RoutineForm.embed_form(key, "prefetch", p["rules"], %{
                 origin: :bottom_up,
                 via: "petition:" <> pid,
                 by: by,
                 guard: p["guard"],
                 evidence: %{"source" => "evolution", "change" => c.id}
               }) do
          Gate.complete(@action, instance, by,
            reason: "embedded by the evolution ledger (#{c.id})"
          )

          {:ok, %{"embedded" => key, "form" => form.form, "mandate" => mandate.id}}
        else
          {:ok, other} -> {:error, {:not_admitted_by_the_petition_mandate, elem(other, 0)}}
          err -> err
        end
    end
  end

  @impl true
  def verify(%{product: %{"key" => key}}, _effect) do
    case RoutineForm.current(key) do
      %{form: "prefetch"} -> :ok
      other -> {:error, {:not_embedded, Map.get(other, :form)}}
    end
  end

  @impl true
  def readback(%{product: %{"key" => key}}) do
    %{
      "metric" => "event_count",
      "event_type" => "routine_form_fallback",
      "match" => %{"key" => key},
      "window_days" => 14
    }
  end

  defp claim(pid, by) do
    case Petition.claim(pid, by, server: server()) do
      {:ok, m} ->
        {:ok, m}

      {:error, :already_claimed} ->
        case Petition.claimed_state(pid, by, server: server()) do
          {:held, m} -> {:ok, m}
          other -> {:error, {:mandate_not_live, other}}
        end

      {:error, reason} ->
        {:error, {:claim_refused, reason}}
    end
  end

  defp admitted_by_mandate(instance, by, mandate) do
    case Gate.require(@action, instance, by, record: false, channel: nil) do
      {:ok, {:mandate, %{source: %{ref: ref}}}} when ref == mandate.source.ref -> :ok
      {:ok, other} -> {:error, {:not_admitted_by_the_petition_mandate, elem(other, 0)}}
      {:error, reason} -> {:error, {:not_admitted, reason}}
    end
  end

  defp server, do: Application.get_env(:crane, :evolution_pipeline_server, PipelineServer)
end
