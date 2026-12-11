# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Doors.Close do
  @moduledoc """
  Validates and applies the close door of the evolution system, which closes an open trace (a
  need) without a code change. A close must give one of four resolutions (moot, duplicate,
  already_met, not_actionable) and evidence of 20 to 600 characters, and a duplicate must name
  a different trace that is still open.

  Who may close is decided in open/2. A close raised from a workshop needs a reasoned sound
  review from its adversarial seat, who must be a signer other than the author. Otherwise only
  a configured closer may close, read from the :trace_closers application env with a default
  of board-closer. Other callers get a message pointing to claim_trace release or workshop
  convene.

  - validate/2 checks the trace id, resolution, evidence length and duplicate_of target.
  - open/2 gates which actor may close the need.
  - enact/1 records the resolution; verify/2 confirms a duplicate target is still open.
  - closers/0 returns the configured closer ids.
  """

  @behaviour Crane.Evolution.Door

  @resolutions ~w(moot duplicate already_met not_actionable)
  @evidence_min 20
  @evidence_max 600

  @impl true
  def kind, do: "close"

  def resolutions, do: @resolutions

  def closers do
    case Application.get_env(:crane, :trace_closers, ["board-closer"]) do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end

  @impl true
  def validate(product, ctx) when is_map(product) do
    resolution = product["resolution"]
    evidence = product["evidence"]
    trace_id = ctx[:trace] || ctx["trace"]

    cond do
      not is_binary(trace_id) or trace_id == "" ->
        {:error, :no_trace,
         "a close answers one open need: pass trace=<its id>. " <> example_hint()}

      resolution not in @resolutions ->
        {:error, :schema,
         "resolution must be one of #{Enum.join(@resolutions, " | ")}. " <> example_hint()}

      not is_binary(evidence) or String.length(String.trim(evidence)) < @evidence_min ->
        {:error, :schema,
         "evidence must say what shows it (a job, trace or event id, a path, a count), at least #{@evidence_min} characters. " <>
           example_hint()}

      resolution == "duplicate" and not open_other?(product["duplicate_of"], trace_id, ctx) ->
        {:error, :schema,
         "a duplicate names the OPEN trace it duplicates: duplicate_of=<that trace's id> (not this one). " <>
           example_hint()}

      true ->
        {:ok,
         %{
           "door" => "close",
           "resolution" => resolution,
           "evidence" => clip(String.trim(evidence)),
           "duplicate_of" => if(resolution == "duplicate", do: product["duplicate_of"])
         }
         |> Map.reject(fn {_k, v} -> is_nil(v) end)}
    end
  end

  def validate(_product, _ctx),
    do: {:error, :schema, "the product must be an object. " <> example_hint()}

  @impl true
  def open(product, ctx) do
    by = ctx[:by] || ctx["by"]
    workshop = ctx[:workshop] || ctx["workshop"]
    seat = ctx[:adversarial_seat] || ctx["adversarial_seat"]

    signers =
      List.wrap(ctx[:signers] || ctx["signers"]) |> Enum.filter(&(is_binary(&1) and &1 != by))

    cond do
      is_binary(workshop) and is_binary(seat) and seat != by and seat in signers ->
        {:ok,
         %{
           decision: nil,
           artefact: artefact(product),
           note:
             "closed on the workshop's word: its adversarial seat (#{seat}) gave this exact close a reasoned sound review"
         }}

      is_binary(workshop) ->
        {:error, :no_second,
         "a workshop's close needs its adversarial seat's reasoned sound review of this exact product; " <>
           "this one has none (no such seat, the seat is the author, or it did not find the close sound). " <>
           "The need stays open; the plane's closer can close it with the evidence."}

      by in closers() ->
        {:ok,
         %{
           decision: nil,
           artefact: artefact(product),
           note:
             "closed by the plane's closer; the need comes back as a new trace if it occurs again"
         }}

      true ->
        {:error, :not_a_closer,
         "only the plane's closer or a workshop may close a need without a change. If you looked and there is nothing to do: " <>
           "claim_trace action=release found_nothing=true note=<why>. If it needs more than you: workshop action=convene trace=<id>."}
    end
  end

  @impl true
  def status(_change), do: :passed

  @impl true
  def enact(change) do
    product = change[:product] || change["product"] || %{}
    {:ok, %{"closed_as" => product["resolution"], "duplicate_of" => product["duplicate_of"]}}
  end

  @impl true
  def verify(change, _effect) do
    product = change[:product] || change["product"] || %{}
    trace_id = change[:trace] || change["trace"]

    if product["resolution"] == "duplicate" and
         not open_other?(product["duplicate_of"], trace_id, %{}),
       do: {:error, {:duplicate_of_not_open, product["duplicate_of"]}},
       else: :ok
  end

  def credits(_change), do: []

  defp artefact(product), do: %{ref: "close:" <> to_string(product["resolution"]), sha256: nil}

  defp open_other?(other, trace_id, ctx)
       when is_binary(other) and other != "" and other != trace_id do
    get = ctx[:trace_fn] || (&Crane.Trace.get/1)
    is_map(get.(other))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp open_other?(_other, _trace_id, _ctx), do: false
  @cut_mark " [… cut at #{@evidence_max} chars]"

  defp clip(text) do
    cond do
      String.length(text) <= @evidence_max ->
        text

      String.ends_with?(text, @cut_mark) and
          String.length(text) <= @evidence_max + String.length(@cut_mark) ->
        text

      true ->
        String.slice(text, 0, @evidence_max) <> @cut_mark
    end
  end

  def example do
    ~s({"resolution":"already_met","evidence":"<what shows it, e.g. the tool has not failed since <date>: event_stats …>"}) <>
      " (resolution: moot | duplicate | already_met | not_actionable; a duplicate adds duplicate_of=<the open trace id>)"
  end

  defp example_hint, do: "Example: " <> example()
end
