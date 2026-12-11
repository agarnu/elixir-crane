# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.TutorTransfer do
  @moduledoc """
  Handles proposals to transfer tutelage of a ward actor to a different tutor actor. A
  proposal is checked against registration, agency level, ossification and incumbency rules,
  then opened as a governance pipeline vote with a single-member quorum. The arbiter is the
  ward's responsible actor when one qualifies, otherwise a fixed fallback. The arbiter and the
  incumbent each get a notification item, and an engineer arbiter is routed to the attention
  queue instead. The tutor is reassigned only after the pipeline has passed.
  - propose/1: validates a transfer request and opens the pipeline.
  - enact/1: assigns the proposed tutor for a passed pipeline and marks it enacted.
  - source_id/2: builds the source identifier used on governance notifications.
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{Pipeline, PipelineServer}

  @quorum_of_one {:quorum, %{rule: :simple_majority, required: 1}}

  @spec source_id(String.t(), String.t()) :: String.t()
  def source_id(kind, pipeline_id), do: "tutor-transfer-#{kind}:#{pipeline_id}"

  @spec propose(map()) :: {:ok, map()} | {:error, term()}
  def propose(attrs) do
    attrs = normalize(attrs)

    with {:ok, ward} <- require_field(attrs, "ward"),
         {:ok, proposed_tutor} <- require_field(attrs, "proposed_tutor"),
         {:ok, requesting_actor} <- require_field(attrs, "requesting_actor"),
         :ok <- check_transferable(ward, proposed_tutor, requesting_actor) do
      incumbent = EDS.tutor(ward)
      arbiter = arbiter_for(ward, incumbent, proposed_tutor, requesting_actor)

      subject = %{
        "ward" => ward,
        "proposed_tutor" => proposed_tutor,
        "incumbent" => incumbent,
        "requesting_actor" => requesting_actor,
        "arbiter" => arbiter,
        "why" => to_string(Map.get(attrs, "why", "")),
        "ward_ossified" => ossified?(ward)
      }

      case PipelineServer.propose(PipelineServer, :tutor_transfer, subject, requesting_actor,
             threshold: @quorum_of_one,
             scope: %{
               descriptor: %{"arbiter" => arbiter, "ward" => ward},
               member?: fn a -> a == arbiter end
             }
           ) do
        {:ok, pipeline} ->
          route_notification(pipeline, arbiter, subject)
          notify_incumbent(pipeline, subject)

          {:ok,
           %{
             pipeline_id: pipeline.id,
             routed_to: arbiter,
             ward: ward,
             proposed_tutor: proposed_tutor,
             incumbent: incumbent
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  @spec enact(String.t()) :: {:ok, map()} | {:error, term()}
  def enact(pipeline_id) do
    case PipelineServer.get(pipeline_id) do
      %Pipeline{kind: :tutor_transfer, status: :passed, subject: subject} ->
        ward = subject["ward"]
        proposed_tutor = subject["proposed_tutor"]

        case EDS.governance_assign_tutor(ward, proposed_tutor, "governance:#{pipeline_id}") do
          :ok ->
            case PipelineServer.enact(pipeline_id) do
              {:ok, _p} ->
                Logger.info(
                  "[tutor_transfer] #{pipeline_id}: #{proposed_tutor} now speaks for #{ward}" <>
                    incumbent_suffix(subject["incumbent"])
                )

                {:ok,
                 %{
                   ward: ward,
                   tutor: proposed_tutor,
                   previous_tutor: subject["incumbent"]
                 }}

              {:error, _} = err ->
                err
            end

          {:error, _} = err ->
            err
        end

      %Pipeline{kind: :tutor_transfer} ->
        {:error, :not_passed}

      %Pipeline{} ->
        {:error, :not_tutor_transfer}

      nil ->
        {:error, :not_found}
    end
  end

  defp check_transferable(ward, proposed_tutor, requesting_actor) do
    incumbent = EDS.tutor(ward)

    cond do
      ward == proposed_tutor ->
        {:error, :self_tutelage}

      not registered?(ward) ->
        {:error, {:unknown_actor, ward}}

      not registered?(proposed_tutor) ->
        {:error, {:unknown_actor, proposed_tutor}}

      agentic?(ward) ->
        {:error, :not_a_ward}

      not agentic?(proposed_tutor) ->
        {:error, :not_agentic_tutor}

      ossified?(proposed_tutor) ->
        {:error, :ossified_tutor}

      incumbent == proposed_tutor ->
        {:error, :already_the_tutor}

      is_nil(incumbent) and not ossified?(ward) ->
        {:error, :claimable_without_governance}

      requesting_actor == incumbent ->
        {:error, :incumbent_may_transfer_directly}

      true ->
        :ok
    end
  end

  defp arbiter_for(ward, incumbent, proposed_tutor, requesting_actor) do
    case engine_arbiter(ward, [incumbent, proposed_tutor, requesting_actor]) do
      nil -> static_arbiter_for(incumbent, proposed_tutor)
      actor -> actor
    end
  end

  defp engine_arbiter(ward, parties) do
    case Crane.Orchestrator.Engine.responsible_actor(ward) do
      actor when is_binary(actor) and actor != "" ->
        if actor not in parties and agentic?(actor) and not ossified?(actor),
          do: actor,
          else: nil

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp static_arbiter_for("engineer", _proposed_tutor), do: "operator"
  defp static_arbiter_for(_incumbent, "engineer"), do: "operator"
  defp static_arbiter_for(_incumbent, _proposed_tutor), do: Crane.Principals.responsible()

  defp route_notification(pipeline, "operator", subject) do
    create_item(operator_routing_attrs(pipeline, subject))
    :ok
  end

  defp route_notification(pipeline, "engineer", subject) do
    Crane.Attention.blocked(%{
      question:
        "Tutor-transfer proposal pipeline #{pipeline.id}: #{subject["requesting_actor"]} " <>
          "proposes that #{subject["proposed_tutor"]} take over tutelage of " <>
          "#{subject["ward"]}#{incumbent_suffix(subject["incumbent"])}. " <>
          "Why: #{subject["why"]}. " <> Crane.Attention.decide_hint(pipeline.id, "engineer"),
      context: %{
        pipeline_id: pipeline.id,
        ward: subject["ward"],
        proposed_tutor: subject["proposed_tutor"],
        incumbent: subject["incumbent"]
      },
      to: "engineer"
    })

    :ok
  rescue
    e ->
      Logger.warning("[tutor_transfer] outbox notify failed: #{Exception.message(e)}")
      :ok
  end

  defp route_notification(pipeline, arbiter, subject) do
    create_item(%{
      "title" => "You arbitrate the tutor transfer of #{subject["ward"]}",
      "role" => "actor",
      "addressee" => arbiter,
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => source_id("arbiter", pipeline.id),
      "ward" => subject["ward"],
      "proposed_tutor" => subject["proposed_tutor"],
      "context" =>
        "#{subject["requesting_actor"]} proposes that #{subject["proposed_tutor"]} take over " <>
          "tutelage of #{subject["ward"]}#{incumbent_suffix(subject["incumbent"])} " <>
          "(pipeline #{pipeline.id}). You are the arbiter because you are currently responsible " <>
          "for work depending on this ward's capabilities. Why: #{subject["why"]}",
      "next_step" =>
        "Review with the governance_board tool, then decide with cast_position " <>
          "{\"pipeline\": \"#{pipeline.id}\", \"position\": \"assent\"|\"dissent\"}, " <>
          "optionally with a rationale.",
      "tags" => ["crane", "governance", "tutelage", "connections"]
    })

    :ok
  end

  @doc false
  def operator_routing_attrs(pipeline, subject) do
    %{
      "title" =>
        "Tutor transfer needs Operator: #{subject["ward"]} (engineer cannot self-arbitrate)",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => source_id("arbiter", pipeline.id),
      "context" =>
        "#{subject["requesting_actor"]} proposes that #{subject["proposed_tutor"]} take over " <>
          "tutelage of #{subject["ward"]}#{incumbent_suffix(subject["incumbent"])} " <>
          "(pipeline #{pipeline.id}). engineer is #{collapse_reason(subject)} here, so it cannot " <>
          "arbitrate its own case — routed to you directly instead of the Engineer outbox. " <>
          "Why: #{subject["why"]}",
      "next_step" =>
        "Review pipeline #{pipeline.id} (GET /governance/pipelines) and decide: " <>
          "POST /governance/pipelines/#{pipeline.id}/position " <>
          "{\"actor\": \"operator\", \"stance\": \"assent\"|\"dissent\"}.",
      "tags" => ["crane", "governance", "tutelage", "connections"]
    }
  end

  defp collapse_reason(%{"proposed_tutor" => "engineer"}), do: "the proposed tutor"
  defp collapse_reason(_), do: "the incumbent tutor"

  defp notify_incumbent(_pipeline, %{"incumbent" => nil}), do: :ok

  defp notify_incumbent(pipeline, subject) do
    incumbent = subject["incumbent"]

    create_item(%{
      "title" => "Tutelage of #{subject["ward"]} is being contested",
      "role" => "actor",
      "addressee" => incumbent,
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => source_id("incumbent", pipeline.id),
      "ward" => subject["ward"],
      "proposed_tutor" => subject["proposed_tutor"],
      "context" =>
        "#{subject["requesting_actor"]} has proposed that #{subject["proposed_tutor"]} take " <>
          "over tutelage of your ward #{subject["ward"]} (pipeline #{pipeline.id}, arbiter " <>
          "#{subject["arbiter"]}). You are being told, not asked: the decision rests with the " <>
          "arbiter, because an incumbent cannot adjudicate its own dispossession. " <>
          "Why: #{subject["why"]}",
      "next_step" =>
        "If you agree, hand it over yourself — `EDS.assign_tutor(\"#{subject["ward"]}\", " <>
          "\"#{subject["proposed_tutor"]}\", \"#{incumbent}\")` still works for you and makes " <>
          "the vote moot. If you disagree, state why to the arbiter (#{subject["arbiter"]}); " <>
          "your ward's connections survive either outcome.",
      "tags" => ["crane", "governance", "tutelage", "connections"]
    })

    :ok
  end

  defp create_item(attrs) do
    case AddressBoard.create(attrs) do
      {:ok, item} ->
        [item]

      {:error, reason} ->
        Logger.warning(
          "[tutor_transfer] AddressBoard.create failed for #{attrs["source_id"]}: #{inspect(reason)}"
        )

        []
    end
  rescue
    e ->
      Logger.warning("[tutor_transfer] AddressBoard.create raised: #{Exception.message(e)}")
      []
  end

  defp incumbent_suffix(nil), do: " (currently untutored)"
  defp incumbent_suffix(incumbent), do: " (currently #{incumbent})"

  defp normalize(attrs), do: Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

  defp require_field(attrs, key) do
    case Map.get(attrs, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, {:missing_field, key}}
    end
  end

  defp registered?(actor_id), do: EDS.get_soul(actor_id) != nil

  defp agentic?(actor_id) do
    case EDS.get_soul(actor_id) do
      nil -> false
      soul -> Map.get(soul, :agency_level, 0) >= 1
    end
  end

  defp ossified?(actor_id) do
    case EDS.get_soul(actor_id) do
      nil -> false
      soul -> Map.get(soul, :status, "active") == "ossified"
    end
  end
end
