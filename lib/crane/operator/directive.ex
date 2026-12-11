# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Operator.Directive do
  @moduledoc """
  Handles operator directives, where a verified operator restates an instruction that crane
  has already objected to and confirms it in the next message. It checks the operator channel
  and trust level, then either overrides a pending pipeline vote for an in-scope action or
  files the case as a deviation for the self-improvement queue. Overrides are limited to a
  fixed set of actions and reach classes, and each outcome is recorded to the event log.
  - confirmed?/1 matches the confirmation phrases case-insensitively.
  - evaluate/5 requires operator authority, a pending pushback, and a confirmation.
  - apply_directive/2 forces the vote or files a deviation topic.
  - describe_requirement/0 summarizes what a directive needs.
  """

  require Logger

  alias Crane.Improvement.CuriosityLoop
  alias Crane.Mandate.{Registry, Standing}
  alias Crane.Operator.Pushback
  alias Crane.Permissions.{ChannelPolicy, Reach}

  @override_action "pipeline:override"
  @confirmations [
    "proceed anyway",
    "do it anyway",
    "identify this as deviation",
    "identify it as deviation",
    "i am adamant",
    "i'm adamant",
    "my view stands",
    "override the objection",
    "do it regardless"
  ]
  @overridable_actions %{
    "global_soul:amend" => "amend the GLOBAL soul — the act the self-improvement plane votes on",
    "improvement_topics" =>
      "write the self-improvement queue (already operator-reachable without a vote)"
  }
  @permitted_reach ~w(pure eventlog_append improvement_read improvement_topic
                      governance_read governance_petition soul_mutation)a

  @type outcome :: %{atom() => term()}

  @spec confirmations() :: [String.t()]
  def confirmations, do: @confirmations

  @spec overridable_actions() :: %{String.t() => String.t()}
  def overridable_actions, do: @overridable_actions

  @spec permitted_reach() :: [atom()]
  def permitted_reach, do: @permitted_reach

  @spec confirmed?(term()) :: boolean()
  def confirmed?(text) when is_binary(text) do
    down = String.downcase(text)
    Enum.any?(@confirmations, &String.contains?(down, &1))
  end

  def confirmed?(_), do: false

  @spec operator_authority() :: String.t()
  def operator_authority, do: Application.get_env(:crane, :operator_authority_id, "operator")

  @spec evaluate(String.t() | nil, term(), term(), term(), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def evaluate(channel, conversation_id, principal, text, opts \\ []) do
    with :ok <- check_operator(channel, principal),
         %{} = pushback <-
           Pushback.pending(channel, conversation_id, opts) || {:error, :no_pushback},
         true <- confirmed?(text) or {:error, :not_confirmed} do
      {:ok,
       %{
         pushback: pushback,
         channel: channel,
         conversation_id: conversation_id,
         principal: principal,
         confirmation: text
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, :not_confirmed}
    end
  end

  @spec directive_trust() :: [atom()]
  def directive_trust, do: [:operator_verified]

  defp check_operator(channel, principal) do
    profile = if is_binary(channel), do: ChannelPolicy.profile(channel), else: nil

    if Standing.operator_admits?(profile, principal) and
         Map.get(profile || %{}, :trust) in directive_trust(),
       do: :ok,
       else: {:error, :not_operator}
  rescue
    _ -> {:error, :not_operator}
  end

  @spec apply_directive(map(), keyword()) :: {:ok, outcome()} | {:error, term()}
  def apply_directive(%{pushback: pushback} = directive, opts \\ []) do
    case in_scope(pushback) do
      {:ok, subject, pipeline} -> override_vote(directive, subject, pipeline, opts)
      {:error, reason} -> file_deviation(directive, reason, opts)
    end
  rescue
    e ->
      Logger.warning("[operator_directive] apply crashed: #{Exception.message(e)}")
      {:error, :apply_failed}
  catch
    :exit, _ -> {:error, :apply_failed}
  end

  defp in_scope(%{"kind" => "vote_pending", "pipeline" => id, "subject_action" => action} = p)
       when is_binary(id) and is_binary(action) do
    reach = Enum.map(p["subject_reach"] || [], &to_string/1)
    permitted = Enum.map(@permitted_reach, &to_string/1)

    cond do
      not Map.has_key?(@overridable_actions, action) ->
        {:error, {:action_out_of_scope, action}}

      Enum.any?(reach, &(&1 not in permitted)) ->
        {:error, {:reach_out_of_scope, Enum.reject(reach, &(&1 in permitted))}}

      true ->
        {:ok, p, id}
    end
  end

  defp in_scope(%{"kind" => "tool_denial"}), do: {:error, :refusal_not_a_vote}
  defp in_scope(_), do: {:error, :no_act}

  defp override_vote(directive, subject, pipeline, opts) do
    server = Keyword.get(opts, :server, Crane.Governance.PipelineServer)
    registry = Keyword.get(opts, :registry, Registry)
    principal = directive.principal
    reason = "operator directive: #{String.slice(to_string(directive.confirmation), 0, 200)}"

    with {:ok, _key} <-
           grant(
             registry,
             @override_action,
             %{"pipeline" => pipeline},
             principal,
             %{type: :action, ref: pipeline},
             nil,
             directive
           ),
         {:ok, _} <-
           Crane.Governance.PipelineServer.override(server, pipeline, principal, :forced, reason,
             attested_seam: :operator_directive
           ),
         {:ok, act_key} <- grant_act(registry, subject, directive) do
      _ = Crane.Mandate.Gate.complete(@override_action, %{"pipeline" => pipeline}, principal)

      record(directive, "operator_directive_override", %{
        pipeline: pipeline,
        action: subject["subject_action"],
        mandate: act_key && act_key.id
      })

      {:ok,
       %{
         kind: :vote_overridden,
         pipeline: pipeline,
         action: subject["subject_action"],
         mandate: act_key && act_key.id,
         holder: act_key && act_key.holder,
         objection: pushback_line(directive),
         note:
           "Your directive stands. The #{subject["subject_action"]} vote on #{pipeline} was " <>
             "forced to your decision after crane's objection was raised and heard, and the " <>
             "mandate that vote would have minted was issued. Recorded for the audit layer."
       }}
    else
      {:error, reason} ->
        Logger.warning("[operator_directive] override of #{pipeline} failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp grant_act(registry, subject, directive) do
    with action when is_binary(action) <- subject["subject_action"],
         {:ok, instance} <- decode_instance(subject) do
      grant(
        registry,
        action,
        instance,
        subject["subject_holder"] || directive.principal,
        cycle_of(subject),
        subject["subject_ttl_seconds"],
        directive
      )
    else
      _ -> {:ok, nil}
    end
  end

  defp cycle_of(subject) do
    type =
      case to_string(subject["subject_cycle_type"] || "action") do
        "job" -> :job
        "pipeline" -> :pipeline
        "window" -> :window
        _ -> :action
      end

    %{type: type, ref: subject["subject_cycle_ref"]}
  end

  defp grant(registry, action, instance, holder, cycle, ttl, directive) do
    Registry.issue(registry, %{
      action: action,
      instance: instance,
      holder: holder,
      source: %{type: :authority, ref: operator_authority()},
      cycle: cycle,
      ttl_seconds: ttl,
      issued_by: "operator_directive:#{directive.channel}",
      note:
        "the verified operator restated this after crane's objection was raised and heard: " <>
          pushback_line(directive)
    })
  end

  defp decode_instance(subject) do
    raw = subject["subject_mandate_instance"] || subject["subject_instance"] || "{}"

    with {:ok, decoded} <- Jason.decode(to_string(raw)),
         {:ok, instance} <- Crane.Mandate.decode_pattern(decoded) do
      {:ok, instance}
    else
      _ -> :error
    end
  end

  defp file_deviation(directive, reason, _opts) do
    pushback = directive.pushback
    title = "operator-reported deviation: #{deviation_title(pushback)}"

    result =
      CuriosityLoop.add_topic(%{
        title: title,
        source: "operator_directive:#{directive.channel}",
        priority: 2,
        sub_claims: deviation_claims(pushback, reason)
      })

    topic_id =
      case result do
        {:ok, id} -> id
        {:duplicate, id} -> id
        _ -> nil
      end

    record(directive, "operator_directive_deviation", %{
      topic: topic_id,
      reason: inspect(reason),
      tool: pushback["tool"]
    })

    {:ok,
     %{
       kind: :deviation_filed,
       topic: topic_id,
       reason: reason,
       objection: pushback_line(directive),
       note:
         "Your directive is recorded. This obstruction is not one a confirmed directive " <>
           "decides here (#{scope_phrase(reason)}), so it is filed as a deviation for the " <>
           "self-improvement plane to investigate and correct at the source" <>
           if(topic_id, do: " (#{topic_id})", else: "") <> "."
     }}
  end

  @doc false
  def deviation_claims(pushback, reason) do
    job_id = pushback["job_id"]
    objection = String.slice(to_string(pushback["objection"]), 0, 400)

    refused =
      "the operator was refused and restated the instruction after hearing crane's objection: " <>
        "\"#{objection}\"" <>
        if(is_binary(job_id),
          do:
            " — read #{job_id} with job_record get and quote the denial entry (step #{pushback["step"] || "?"}, " <>
              "tool #{pushback["tool"] || "?"}). KEEP if the record shows the runtime refused a tool the policy " <>
              "denies on that channel; DISCARD if the refusal came from the model's own account, not the runtime; " <>
              "GENUINELY_OPEN if you read no record.",
          else: "."
        )

    first =
      if is_binary(job_id),
        do: %{
          "id" => "d-1",
          "status" => "open",
          "kind" => "checkable",
          "referents" => [job_id],
          "instrument" => "job_record",
          "text" => refused
        },
        else: %{"id" => "d-1", "status" => "open", "kind" => "guidance", "text" => refused}

    [
      first,
      %{
        "id" => "d-2",
        "status" => "open",
        "kind" => "guidance",
        "text" => "why it was not decided here: #{inspect(reason)}"
      },
      %{
        "id" => "d-3",
        "status" => "open",
        "kind" => "guidance",
        "text" =>
          "investigate the source of the refusal and correct it, or explain why it must stand"
      }
    ]
  end

  defp deviation_title(%{"kind" => "tool_denial", "tool" => tool}) when is_binary(tool),
    do: "#{tool} refused the operator"

  defp deviation_title(%{"subject_action" => action}) when is_binary(action),
    do: "#{action} could not be decided by directive"

  defp deviation_title(_), do: "an operator instruction was refused"

  defp scope_phrase({:action_out_of_scope, action}),
    do: "#{action} is outside the actions a directive may decide"

  defp scope_phrase({:reach_out_of_scope, classes}),
    do: "it reaches #{Enum.join(classes, ", ")}, outside a directive's scope"

  defp scope_phrase(:refusal_not_a_vote), do: "it was a refusal, not a vote"
  defp scope_phrase(other), do: inspect(other)

  defp pushback_line(%{pushback: p}), do: Pushback.describe(p)
  defp pushback_line(_), do: ""

  defp record(directive, type, payload) do
    Crane.EventLog.append(
      "operator:directive",
      type,
      Map.merge(payload, %{
        channel: directive.channel,
        principal: directive.principal,
        objection: pushback_line(directive),
        confirmation: String.slice(to_string(directive.confirmation), 0, 300),
        at: DateTime.to_iso8601(DateTime.utc_now())
      })
    )

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec describe_requirement() :: String.t()
  def describe_requirement do
    "a confirmed operator directive needs all three: a real objection crane already raised " <>
      "(a tool refusal or a vote that has not passed), an explicit confirmation in the very " <>
      "next message (#{Enum.join(Enum.take(@confirmations, 3), " / ")}), and the verified " <>
      "operator channel. Reach classes a directive may decide: " <>
      Enum.map_join(@permitted_reach, ", ", &to_string/1) <> "."
  end

  @doc false
  @spec permitted_tiers() :: [atom()]
  def permitted_tiers, do: @permitted_reach |> Enum.map(&Reach.tier([&1])) |> Enum.uniq()
end
