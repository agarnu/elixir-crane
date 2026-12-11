# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ClaimTrace do
  @moduledoc """
  Implements the claim_trace tool, which lets an acting actor take an open trace (a recorded
  need) so others are not offered it, and later end its hold. Each call resolves the actor and
  job from the job context, requires the tool to be enacted on the job's channel, and checks
  the trace's origin against the job's least-trusted origin, failing closed on errors. Trace
  state is read and changed through the Trace module.
  - claim (default): take the trace and report its details and claim expiry
  - release: drop the caller's claim, optionally marked found_nothing
  - close: request closure with a resolution and optional evidence, holder only
  - pass_on: hand the trace to another eligible actor with a reason
  """

  @behaviour Crane.Tool

  alias Crane.ContextBuffer
  alias Crane.Trace

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:board_write, :eventlog_append, :registry_read])
  end

  @impl true
  def describe do
    %{
      name: "claim_trace",
      capabilities: ["claim-trace"],
      description:
        "Take an open trace (a need crane wrote down) so nobody else is offered it. The holder ends it: " <>
          "'close' (a request; the runtime checks the job had an effect), 'pass_on' to another actor, " <>
          "or 'release' (found_nothing=true if you looked and there is nothing).",
      params: [
        %{name: "trace", type: "string", required: true, description: "trace id", default: nil},
        %{
          name: "action",
          type: "string",
          required: false,
          description: "claim (default) | release | close | pass_on",
          default: "claim"
        },
        %{
          name: "note",
          type: "string",
          required: false,
          description: "intent, or why you release",
          default: nil
        },
        %{
          name: "resolution",
          type: "string",
          required: false,
          description: "close: what you did",
          default: nil
        },
        %{
          name: "evidence",
          type: "string",
          required: false,
          description: "close: an id, path or event",
          default: nil
        },
        %{
          name: "to",
          type: "string",
          required: false,
          description: "pass_on: the actor id",
          default: nil
        },
        %{
          name: "why",
          type: "string",
          required: false,
          description: "pass_on: why them",
          default: nil
        },
        %{
          name: "found_nothing",
          type: "boolean",
          required: false,
          description: "release: looked, nothing here",
          default: false
        }
      ]
    }
  end

  @impl true
  def execute(%{"trace" => id} = params) when is_binary(id) and id != "" do
    with {:ok, actor, job_id, channel} <- acting(params),
         :ok <- enacted(channel),
         :ok <- same_origin(id, job_id, channel) do
      case Map.get(params, "action", "claim") do
        "release" -> release(id, actor, params["note"], truthy?(params["found_nothing"]))
        "close" -> close(id, actor, job_id, params["resolution"], params["evidence"])
        "pass_on" -> pass_on(id, actor, params["to"], params["why"])
        _ -> claim(id, actor, job_id, params["note"])
      end
    end
  end

  def execute(_), do: {:error, :schema, "requires 'trace' (string): the trace id to claim"}

  defp same_origin(id, job_id, channel) do
    job = Trace.least_trusted([Trace.channel_origin(channel), Trace.job_origin(job_id)])

    case Trace.get(id) do
      %{} = trace when job == "external" ->
        if Trace.origin(trace) == "external",
          do: :ok,
          else:
            {:error,
             "trace '#{id}' is crane's own need and this job answers a request from an open channel: " <>
               "it may act only on needs that came from an open channel. Leave this trace; if it matters to your task, say so in your final answer"}

      _ ->
        :ok
    end
  rescue
    _ ->
      {:error,
       "could not read the origin of trace '#{id}' or of this job: refusing (fail closed)"}
  end

  defp claim(id, actor, job_id, note) do
    case Trace.get(id) do
      nil ->
        {:error,
         "trace '#{id}' is not open (closed, expired from the projection, or never existed)"}

      trace ->
        case Trace.claim(id, actor, job_id, note) do
          {:ok, claimed} ->
            {:ok,
             %{
               claimed: true,
               trace: id,
               kind: claimed.kind,
               key: claimed.key,
               text: claimed.text,
               claimed_by: actor,
               expires_at: claimed.claim_expires_at,
               recurrences: claimed.recurrences,
               waiting_on: claimed.waiting_on,
               attempted:
                 Enum.map(
                   claimed.attempted,
                   &Map.take(&1, [:actor, :outcome, :note, "actor", "outcome", "note"])
                 ),
               open_hours: Float.round(Trace.open_hours(trace, DateTime.utc_now()), 1),
               next_step:
                 "act on the need in this job; the trace closes when the need is met (a triage " <>
                   "verdict, a board claim, a resolved question) or your claim lapses in two hours"
             }}

          {:error, {:claimed, holder}} ->
            {:error,
             "trace '#{id}' is already claimed by #{holder} — coordination information, not a retry"}

          {:error, :not_found} ->
            {:error, "trace '#{id}' is not open"}

          {:error, reason} ->
            {:error, "could not claim trace '#{id}': #{inspect(reason)}"}
        end
    end
  end

  defp truthy?(v), do: v in [true, "true", "yes", 1, "1"]

  defp release(id, actor, note, found_nothing?) do
    extra = if found_nothing?, do: %{found_nothing: true}, else: %{}

    case Trace.release_claim(id, actor, "released", note, extra) do
      :ok ->
        {:ok,
         %{
           released: true,
           trace: id,
           by: actor,
           note: note,
           found_nothing: found_nothing?,
           marked: "attempted"
         }}

      {:error, :not_holder} ->
        {:error, "you do not hold a claim on trace '#{id}'"}

      {:error, :not_found} ->
        {:error, "trace '#{id}' is not open"}

      {:error, reason} ->
        {:error, "could not release trace '#{id}': #{inspect(reason)}"}
    end
  end

  defp close(_id, _actor, _job_id, r, _e) when not (is_binary(r) and r != ""),
    do: {:error, :schema, "action 'close' requires 'resolution' (string): what you did"}

  defp close(id, actor, job_id, resolution, evidence) do
    resolution = clip(resolution)
    evidence = if is_binary(evidence) and evidence != "", do: clip(evidence), else: nil

    case Trace.request_close(id, actor, job_id, resolution, evidence) do
      :ok ->
        {:ok,
         %{
           close_requested: true,
           trace: id,
           by: actor,
           resolution: resolution,
           evidence: evidence,
           next_step:
             "recorded as your answer. At the end of this job the runtime checks that the job had an effect; the need is then " <>
               "closed by its closer or a workshop confirming your answer (at once when it is your own review or routine, or " <>
               "when you are its closer). Call done."
         }}

      {:error, :not_holder} ->
        {:error, "you do not hold a claim on trace '#{id}' — only the holder can close it"}

      {:error, :not_found} ->
        {:error, "trace '#{id}' is not open"}

      {:error, reason} ->
        {:error, "could not record the close of trace '#{id}': #{inspect(reason)}"}
    end
  end

  defp pass_on(_id, _actor, to, why)
       when not (is_binary(to) and to != "" and is_binary(why) and why != ""),
       do: {:error, :schema, "action 'pass_on' requires 'to' (an actor id) and 'why' (string)"}

  defp pass_on(id, actor, to, why) do
    case Trace.get(id) do
      nil ->
        {:error, "trace '#{id}' is not open"}

      %{status: "claimed", claimed_by: ^actor} = trace ->
        reason = if to == actor, do: :self, else: Trace.ineligible_reason(soul_of(to), trace)

        if reason == nil do
          case Trace.pass_on(id, actor, to, clip(why)) do
            :ok ->
              {:ok,
               %{
                 passed_on: true,
                 trace: id,
                 from: actor,
                 to: to,
                 why: clip(why),
                 marked: "attempted"
               }}

            {:error, :not_holder} ->
              {:error, "you do not hold a claim on trace '#{id}'"}

            {:error, other} ->
              {:error, "could not pass trace '#{id}' on: #{inspect(other)}"}
          end
        else
          {:error,
           "cannot pass trace '#{id}' to '#{to}': #{ineligible_text(reason)}. When no single actor is the right holder, workshop action=convene trace=#{id} gathers a group instead."}
        end

      _ ->
        {:error, "you do not hold a claim on trace '#{id}' — only the holder can pass it on"}
    end
  end

  defp ineligible_text(:self), do: "that is you"
  defp ineligible_text(:unknown), do: "no such actor in the directory"
  defp ineligible_text(:channel), do: "a channel identity never holds a trace"
  defp ineligible_text(:not_acting), do: "that actor is not active or idle"
  defp ineligible_text(:not_agentic), do: "that actor has agency 0 (a tool, not an agent)"
  defp ineligible_text(:detector), do: "that actor wrote or detected this trace"
  defp ineligible_text(:attempted), do: "that actor already tried this trace"
  defp ineligible_text(:probe), do: "a probe trace is held by nobody"
  defp ineligible_text(other), do: inspect(other)

  defp soul_of(id) do
    Application.get_env(:crane, :claim_trace_soul_fn, &Crane.ExpertiseDirectoryServer.get_soul/1).(
      id
    )
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp clip(t) when is_binary(t) do
    max = Trace.text_max()
    if String.length(t) > max, do: String.slice(t, 0, max) <> " [… cut at #{max} chars]", else: t
  end

  defp clip(t), do: t

  defp enacted(channel) do
    if Trace.enacted_on?(channel),
      do: :ok,
      else:
        {:error,
         "claim_trace is not enacted on channel #{inspect(channel)} (propagation substrate S2: rows are observed here, claims are live on #{inspect(Trace.enact_channels())})"}
  end

  defp acting(%{"__job_id__" => job_id}) when is_binary(job_id) do
    meta = job_meta(job_id)

    case meta[:actor_id] do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor, job_id, meta[:channel] && to_string(meta[:channel])}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — claiming shared work requires attributable identity"}
    end
  end

  defp acting(_), do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_meta(job_id) do
    ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("claim_trace.job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("claim_trace.job_meta", {:exit, reason})
      %{}
  end
end
