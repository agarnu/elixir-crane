# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.CastPosition do
  @moduledoc """
  Agent-facing tool that lets the acting job cast a governance position: a vote on an open
  decision pipeline (assent, dissent, or abstain, with an optional rationale), or a standing
  stance on a council topic, optionally scoped and with an optional note. It can also retract
  a standing stance. The actor is always taken from the job's context, and a self-reported
  actor parameter is ignored. Before a pipeline vote is recorded, the module checks that the
  pipeline reference resolves to one id, that the job has read the required material, and that
  abstention is allowed in the current round. A reasoned dissent on a code change proposal
  places a hold on that proposal.
  - manifest/0 declares the governance permissions the tool needs.
  - describe/0 gives the tool name, capabilities, and parameter schema.
  - execute/1 dispatches to the pipeline vote, topic stance, or topic retraction path.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:governance, :governance_read])
  end

  alias Crane.ContextBuffer
  alias Crane.Governance.CouncilServer
  alias Crane.Governance.{PipelineServer, VoteContext}

  @impl true
  def describe do
    %{
      name: "cast_position",
      capabilities: ["cast-position", "governance-voting"],
      description:
        "Cast your governance position. Either vote on an open decision pipeline " <>
          "(pipeline + position: assent/dissent/abstain, optional rationale), or " <>
          "state/revise your standing stance on a council topic (topic + stance, " <>
          "plus scope like 'plane:P2' for plane-scoped topics, optional note). " <>
          "Use governance_board first to see what is open and what stances a " <>
          "topic accepts. Pass retract=true with topic (+scope) to withdraw " <>
          "your standing stance instead. Your identity is taken from your " <>
          "job context; you cannot vote as anyone else.",
      params: [
        %{
          name: "pipeline",
          type: "string",
          required: false,
          description:
            "the FULL pipeline id, shaped 'pipe-<kind>-' + 8 hex characters, e.g. " <>
              "'pipe-mandate-0a1b2c3d' — copy it whole, prefix included (mutually exclusive " <>
              "with topic). governance_board lists the open ones with their ids.",
          default: nil
        },
        %{
          name: "position",
          type: "string",
          required: false,
          description: "assent | dissent | abstain (required with pipeline)",
          default: nil
        },
        %{
          name: "rationale",
          type: "string",
          required: false,
          description: "optional defense of a pipeline position",
          default: nil
        },
        %{
          name: "topic",
          type: "string",
          required: false,
          description: "council topic id to take a stance on (mutually exclusive with pipeline)",
          default: nil
        },
        %{
          name: "stance",
          type: "string",
          required: false,
          description: "one of the topic's declared stances (required with topic)",
          default: nil
        },
        %{
          name: "scope",
          type: "string",
          required: false,
          description: "scope for plane-scoped topics, e.g. 'plane:P2'",
          default: nil
        },
        %{
          name: "note",
          type: "string",
          required: false,
          description: "optional short rationale for a council stance (max 500 bytes)",
          default: nil
        },
        %{
          name: "retract",
          type: "boolean",
          required: false,
          description:
            "with topic (+scope): withdraw your current stance on that topic instead of casting one",
          default: false
        }
      ]
    }
  end

  @impl true
  def execute(%{"pipeline" => _, "topic" => _}) do
    {:error, :schema, "give either 'pipeline' or 'topic', not both"}
  end

  def execute(%{"pipeline" => pipeline_ref} = params) when is_binary(pipeline_ref) do
    with {:ok, actor} <- acting_actor(params),
         {:ok, stance} <- pipeline_stance(params["position"]),
         {:ok, pipeline_id} <- resolve_pipeline(pipeline_ref),
         :ok <- informed(pipeline_id, stance, params["__job_id__"], actor) do
      opts =
        case params["rationale"] do
          d when is_binary(d) and d != "" -> [defense: d]
          _ -> []
        end

      case PipelineServer.position(PipelineServer, pipeline_id, actor, stance, opts) do
        {:ok, p} ->
          {:ok,
           flag_ignored_actor(
             code_hold(p, stance)
             |> Map.merge(%{
               cast: true,
               kind: "pipeline",
               pipeline: pipeline_id,
               actor: actor,
               position: to_string(stance),
               status: to_string(p.status),
               outcome: display(p.outcome),
               next:
                 "your position is recorded and final; do not cast again — call done with status \"success\" and your position"
             }),
             params
           )}

        {:error, :closed} ->
          {:error, :execution, closed_message(pipeline_id, actor)}

        {:error, :abstention_not_allowed} ->
          {:error, :execution,
           "nothing was cast: #{pipeline_id} is in its second round, held over the members whose abstention " <>
             "deadlocked it, and you are one of them — abstention is not a legal move in this round. Cast " <>
             "assent or dissent (after reading the proposal and the record it points to)."}

        {:error, reason} ->
          {:error, "pipeline rejected the position: #{inspect(reason)}"}
      end
    end
  end

  defp closed_message(pipeline_id, actor) do
    {status, mine} =
      case PipelineServer.get(PipelineServer, pipeline_id) do
        %Crane.Governance.Pipeline{} = p ->
          {to_string(p.status), Crane.Governance.Pipeline.effective_position(p, actor)}

        _ ->
          {"closed", nil}
      end

    yours =
      case mine do
        %{stance: stance} -> " Your #{stance} is on its record — that vote counted."
        _ -> " You have no position on its record."
      end

    "nothing was cast: pipeline #{pipeline_id} is no longer open (status: #{status}) — it has been decided and " <>
      "takes no more positions.#{yours} Casting again cannot change it."
  rescue
    _ ->
      "nothing was cast: pipeline #{pipeline_id} is no longer open — it takes no more positions."
  catch
    :exit, _ ->
      "nothing was cast: pipeline #{pipeline_id} is no longer open — it takes no more positions."
  end

  def execute(%{"topic" => topic_id, "retract" => true} = params) when is_binary(topic_id) do
    with {:ok, actor} <- acting_actor(params) do
      opts = maybe_opt([], :scope, params["scope"])

      case CouncilServer.retract(CouncilServer, topic_id, actor, opts) do
        :ok ->
          {:ok,
           flag_ignored_actor(
             %{
               retracted: true,
               kind: "topic",
               topic: topic_id,
               actor: actor,
               scope: params["scope"] || "global"
             },
             params
           )}

        {:error, reason} ->
          {:error, "council rejected the retraction: #{inspect(reason)}"}
      end
    end
  end

  def execute(%{"topic" => topic_id} = params) when is_binary(topic_id) do
    stance = params["stance"]

    with {:ok, actor} <- acting_actor(params),
         :ok <- require_string(stance, "stance") do
      opts =
        []
        |> maybe_opt(:scope, params["scope"])
        |> maybe_opt(:note, params["note"])

      base = %{
        cast: true,
        kind: "topic",
        topic: topic_id,
        actor: actor,
        stance: stance,
        scope: params["scope"] || "global"
      }

      case CouncilServer.cast(CouncilServer, topic_id, actor, stance, opts) do
        :ok ->
          {:ok, flag_ignored_actor(base, params)}

        {:ok, %{pruned: pruned}} ->
          result =
            Map.put(base, :pruned, %{
              reason:
                "you reached the active-position cap; your least-recently-" <>
                  "affirmed position was pruned to make room (re-cast it if " <>
                  "you still hold it)",
              positions: Enum.map(pruned, &Map.take(&1, ["topic", "scope", "stance", "cap"]))
            })

          {:ok, flag_ignored_actor(result, params)}

        {:error, reason} ->
          {:error, "council rejected the position: #{inspect(reason)}"}
      end
    end
  end

  def execute(_),
    do: {:error, :schema, "give either 'pipeline'+'position' or 'topic'+'stance'"}

  defp resolve_pipeline(ref) do
    case PipelineServer.resolve(PipelineServer, ref) do
      {:ok, id} ->
        {:ok, id}

      {:error, {:ambiguous, ids}} ->
        {:error,
         "'#{ref}' matches more than one pipeline (#{Enum.join(ids, ", ")}) — nothing was cast. " <>
           "Call again with the full id."}

      {:error, :not_found} ->
        {:error,
         "no open or closed pipeline matches '#{ref}' — nothing was cast. Pipeline ids are " <>
           "shaped 'pipe-<kind>-' + 8 hex characters; if you shortened one, pass it whole. " <>
           "Use governance_board to see what is open."}
    end
  end

  defp informed(_pipeline_id, :abstain, _job_id, _actor), do: :ok

  defp informed(pipeline_id, stance, job_id, actor) do
    case PipelineServer.get(PipelineServer, pipeline_id) do
      %Crane.Governance.Pipeline{} = p ->
        if VoteContext.reads_required?(p) and not VoteContext.informed?(p, reads_of(job_id)) do
          {:error, :execution, unread_message(p, stance, actor)}
        else
          :ok
        end

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp reads_of(job_id) when is_binary(job_id) do
    job_id |> ContextBuffer.get() |> Crane.Jobs.ReadCoverage.of_turns()
  rescue
    e ->
      Crane.FailSoft.record("cast_position.reads_of", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("cast_position.reads_of", {:exit, reason})
      %{}
  end

  defp reads_of(_), do: %{}

  defp unread_message(%Crane.Governance.Pipeline{id: id} = p, stance, actor) do
    reads =
      case VoteContext.job_refs(p) do
        [] ->
          "pipeline_read pipeline=\"#{id}\""

        [job | _] ->
          "pipeline_read pipeline=\"#{id}\" (the proposal whole), then pipeline_read pipeline=\"#{id}\" job=\"#{job}\" (the record it is about)"
      end

    "nothing was cast: an #{stance} on #{id} needs a read of what it is about, and this job has read neither the " <>
      "proposal nor any record it points to. Read first — #{reads} — then cast" <>
      if(Crane.Governance.Pipeline.second_round_member?(p, actor),
        do: " (this is the second round, where abstention is not a legal move for you).",
        else: "; or cast abstain, which needs no read."
      )
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — " <>
           "governance positions require attributable identity"}
    end
  end

  defp acting_actor(_),
    do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_actor_id(job_id) do
    ContextBuffer.get_job_meta(job_id)[:actor_id]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp flag_ignored_actor(result, %{"actor" => _}),
    do:
      Map.put(
        result,
        :note,
        "self-reported 'actor' param ignored; identity comes from job context"
      )

  defp flag_ignored_actor(result, _params), do: result

  defp pipeline_stance("assent"), do: {:ok, :assent}
  defp pipeline_stance("dissent"), do: {:ok, :dissent}
  defp pipeline_stance("abstain"), do: {:ok, :abstain}

  defp pipeline_stance(_),
    do: {:error, :schema, "'position' must be one of: assent, dissent, abstain"}

  defp require_string(v, _name) when is_binary(v) and v != "", do: :ok
  defp require_string(_, name), do: {:error, :schema, "missing required param '#{name}' (string)"}

  defp maybe_opt(opts, _key, nil), do: opts
  defp maybe_opt(opts, _key, ""), do: opts
  defp maybe_opt(opts, key, val), do: [{key, val} | opts]
  defp display(nil), do: nil
  defp display(v) when is_atom(v) or is_binary(v), do: to_string(v)
  defp display(v), do: inspect(v)

  defp code_hold(%{subject: %{"action" => "code_change:ratify"} = subject}, :dissent) do
    with id when is_binary(id) <- code_proposal_id(subject),
         {:ok, %{"status" => "held"} = cp} <-
           Crane.Governance.CodeProposal.hold_on_vote_dissents(id) do
      %{
        code_proposal: id,
        code_proposal_status: "held",
        held_by: cp["held_by"],
        hold:
          "on a code change a reasoned dissent holds the proposal: it cannot be ratified until its author " <>
            "files a corrected one or the operator overrides your dissent"
      }
    else
      _ -> %{}
    end
  rescue
    e ->
      Crane.FailSoft.record("cast_position.code_hold", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("cast_position.code_hold", {:exit, reason})
      %{}
  end

  defp code_hold(_p, _stance), do: %{}

  defp code_proposal_id(subject) do
    Enum.find_value(["instance", "mandate_instance"], fn k ->
      case subject[k] do
        %{"proposal" => id} when is_binary(id) ->
          id

        s when is_binary(s) ->
          case Jason.decode(s) do
            {:ok, %{"proposal" => id}} when is_binary(id) -> id
            _ -> nil
          end

        _ ->
          nil
      end
    end)
  end
end
