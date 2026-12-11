# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.SoulPatch do
  @moduledoc """
  Governs proposed changes to a section of an actor's soul document on a named branch.
  propose/1 validates the request, opens a soul_patch pipeline, and routes it to an arbiter
  chosen by arbiter_for/2 (the configured judging seat, then its deputy, then the operator).
  When a pipeline passes, enact/1 merges the branch through SkillForge after a mandate gate
  check on the soul:merge action. Rejection notifies the proposer and deletes the proposed
  branch. Undecided proposals past a timeout get address-board backstop items, and tick/0
  syncs those and enacts passed in-system patches.
  - propose/1: opens a soul_patch pipeline for a section of a branch.
  - enact/1: merges a passed pipeline; returns an error if it was already enacted.
  - arbiter_for/2: selects the decider and records why.
  - backstop_items_to_create/3: lists overdue open proposals that need a board item.
  - tick/0: syncs backstops and enacts passed patches in batches.
  """

  require Logger

  alias Crane.{SkillForge, ExpertiseDirectoryServer, AddressBoard}
  alias Crane.Governance.{PipelineServer, Pipeline}

  @quorum_of_one {:quorum, %{rule: :simple_majority, required: 1}}
  @outside_deciders ["engineer", "operator"]

  @spec propose(map()) :: {:ok, map()} | {:error, term()}
  def propose(attrs) do
    attrs = atomize_top_level(attrs)

    with {:ok, requesting_actor} <- require_field(attrs, :requesting_actor),
         {:ok, target_actor} <- require_field(attrs, :target_actor),
         {:ok, branch} <- require_field(attrs, :branch),
         {:ok, section} <- require_field(attrs, :section),
         {:ok, _body} <- read_branch(target_actor, branch),
         :ok <- check_section_exists(target_actor, branch, section, attrs) do
      route = arbiter_for(target_actor, requesting_actor)
      arbiter = route.arbiter

      subject =
        Map.merge(
          %{
            "requesting_actor" => requesting_actor,
            "target_actor" => target_actor,
            "branch" => branch,
            "section" => section,
            "direction" => to_string(Map.get(attrs, :direction, "add")),
            "why" => Map.get(attrs, :why, ""),
            "evidence" => stringify_top_level(Map.get(attrs, :evidence, %{}))
          },
          stringify_top_level(Map.get(attrs, :subject_extra, %{}))
        )

      case PipelineServer.propose(PipelineServer, :soul_patch, subject, requesting_actor,
             threshold: @quorum_of_one,
             scope: %{
               descriptor: descriptor(route, target_actor),
               member?: fn a -> a == arbiter end
             }
           ) do
        {:ok, pipeline} ->
          SkillForge.stamp_pipeline(target_actor, branch, section, pipeline.id)
          route_notification(pipeline, route, subject)

          {:ok,
           %{
             pipeline_id: pipeline.id,
             routed_to: arbiter,
             seat: route.seat,
             branch: branch,
             section: section
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  @spec enact(String.t()) :: {:ok, map()} | {:error, term()}
  def enact(pipeline_id) do
    case PipelineServer.get(pipeline_id) do
      %Pipeline{kind: :soul_patch, status: :passed, enacted_at: at} when not is_nil(at) ->
        {:error, :already_enacted}

      %Pipeline{kind: :soul_patch, status: :passed, subject: subject} = p ->
        target_actor = subject["target_actor"]
        branch = subject["branch"]
        decider = decider(p)

        with :ok <- admit_merge(p, decider),
             {:ok, result} <- SkillForge.execute_merge(target_actor, branch) do
          case PipelineServer.enact(pipeline_id) do
            {:ok, _p} ->
              if in_system?(p), do: after_merge(p, decider, result)
              {:ok, result}

            {:error, _} = err ->
              err
          end
        else
          {:error, _} = err -> err
        end

      %Pipeline{kind: :soul_patch} ->
        {:error, :not_passed}

      %Pipeline{} ->
        {:error, :not_soul_patch}

      nil ->
        {:error, :not_found}
    end
  end

  @spec on_pipeline_passed(term()) :: :ok
  def on_pipeline_passed(
        %Pipeline{kind: :soul_patch, status: :passed, enacted_at: nil, id: id} = p
      ) do
    if in_system?(p) do
      spawn(fn ->
        outcome =
          try do
            enact(id)
          rescue
            e -> {:error, {:raised, Exception.message(e)}}
          catch
            :exit, reason -> {:error, {:exit, reason}}
          end

        Logger.info("[soul_patch] enact on pass #{id}: #{inspect(outcome, limit: 10)}")
      end)
    end

    :ok
  rescue
    _ -> :ok
  end

  def on_pipeline_passed(_), do: :ok

  @spec on_pipeline_resolved(term()) :: :ok
  def on_pipeline_resolved(%Pipeline{kind: :soul_patch, status: :rejected} = p) do
    if in_system?(p), do: spawn(fn -> after_rejection(p) end)
    :ok
  rescue
    _ -> :ok
  end

  def on_pipeline_resolved(_), do: :ok

  defp decider(%Pipeline{} = p) do
    p
    |> Pipeline.effective_positions()
    |> Enum.find_value(fn {actor, %{stance: stance}} -> if stance == :assent, do: actor end) ||
      p.scope.descriptor["arbiter"]
  end

  defp in_system?(%Pipeline{scope: %{descriptor: %{"seat" => seat}}}) when is_binary(seat),
    do: true

  defp in_system?(_), do: false

  @merge_action "soul:merge"
  defp admit_merge(%Pipeline{} = p, decider) do
    cond do
      not in_system?(p) -> :ok
      decider in @outside_deciders -> :ok
      true -> gate_merge(p, decider)
    end
  end

  defp gate_merge(%Pipeline{id: id, subject: subject} = p, decider) do
    instance = %{"pipeline" => id, "actor_id" => subject["target_actor"]}

    result =
      case Crane.Mandate.Gate.require(@merge_action, instance, decider,
             record: false,
             channel: nil
           ) do
        {:ok, _probe} ->
          Crane.Mandate.Gate.require(@merge_action, instance, decider,
            record: true,
            channel: nil,
            context: %{
              pipeline: id,
              target_actor: subject["target_actor"],
              section: subject["section"],
              requesting_actor: subject["requesting_actor"]
            }
          )

        {:error, _} = err ->
          err
      end

    case result do
      {:ok, _admission} ->
        :ok

      {:error, reason} ->
        refused_board_item(p, decider, reason)
        {:error, {:merge_not_admitted, reason}}
    end
  end

  @spec merge_refused_source_id(String.t()) :: String.t()
  def merge_refused_source_id(pipeline_id), do: "soul-merge-refused:#{pipeline_id}"

  defp refused_board_item(%Pipeline{id: id, subject: subject}, decider, reason) do
    source_id = merge_refused_source_id(id)

    unless Enum.any?(AddressBoard.all_pending(), &(&1["source_id"] == source_id)) do
      create_item(%{
        "title" =>
          "Soul review passed but its merge was refused: #{subject["target_actor"]} (#{subject["section"]})",
        "role" => "user",
        "channel" => "cron",
        "status" => "pending",
        "priority" => "normal",
        "source_id" => source_id,
        "context" =>
          "#{decider} assented to pipeline #{id} (#{subject["requesting_actor"]}'s change to " <>
            "#{subject["target_actor"]}'s #{subject["section"]}, branch #{subject["branch"]}), but the " <>
            "#{@merge_action} gate refused #{decider}: #{inspect(reason, limit: 10)}. The pipeline stays " <>
            "passed and un-enacted; nothing was merged.",
        "next_step" =>
          "Restore the seat's #{@merge_action} privilege, or decide it yourself and enact pipeline #{id}, " <>
            "or leave it un-merged.",
        "tags" => ["crane", "governance", "soul-patch", "self-improvement"]
      })
    end

    :ok
  rescue
    _ -> :ok
  end

  defp after_merge(%Pipeline{id: id, subject: subject, scope: scope}, decider, result) do
    proposer = subject["requesting_actor"]
    target = subject["target_actor"]
    section = subject["section"]

    Crane.EventLog.append("governance", "soul_review_enacted", %{
      pipeline: id,
      proposer: proposer,
      arbiter: decider,
      seat: scope.descriptor["seat"],
      target: target,
      section: section,
      new_version: result[:new_version]
    })

    tell_proposer(
      proposer,
      id,
      "merged",
      "Your proposed change to #{section} of #{target}'s soul was MERGED by #{decider} " <>
        "(pipeline #{id}); #{target} is now on v#{result[:new_version]}."
    )
  rescue
    e -> Logger.warning("[soul_patch] after_merge #{id}: #{Exception.message(e)}")
  end

  @rationale_clip 300

  defp after_rejection(%Pipeline{id: id, subject: subject} = p) do
    decider =
      p
      |> Pipeline.effective_positions()
      |> Enum.find(fn {_a, r} -> r.stance == :dissent end)

    {who, why} =
      case decider do
        {actor, %{defense: d}} when is_binary(d) and d != "" ->
          {actor, ": \"" <> clip(d, @rationale_clip) <> "\""}

        {actor, _} ->
          {actor, " (no rationale given)"}

        nil ->
          {p.scope.descriptor["arbiter"], " (no rationale given)"}
      end

    tell_proposer(
      subject["requesting_actor"],
      id,
      "rejected",
      "Your proposed change to #{subject["section"]} of #{subject["target_actor"]}'s soul was REJECTED by " <>
        "#{who} (pipeline #{id})#{why}. Nothing was merged; the branch #{subject["branch"]} was deleted."
    )

    delete_branch(subject["target_actor"], subject["branch"])
  rescue
    e -> Logger.warning("[soul_patch] after_rejection #{id}: #{Exception.message(e)}")
  end

  defp clip(s, n) do
    if String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s
  end

  defp tell_proposer(proposer, pipeline_id, outcome, text) when is_binary(proposer) do
    if ExpertiseDirectoryServer.get_soul(proposer) do
      Crane.ActorNotebook.add(proposer, "lesson", text, %{
        by: "system",
        auto: true,
        key: "soul-review:#{pipeline_id}:#{outcome}",
        tags: ["soul-review", outcome]
      })
    end

    :ok
  rescue
    _ -> :ok
  end

  defp tell_proposer(_, _, _, _), do: :ok

  @doc false
  def delete_branch(target, branch) when is_binary(target) and is_binary(branch) do
    if Regex.match?(~r/^(stable|upstream|v\d+\.\d+(-demoted)?)$/, branch) do
      :ok
    else
      Path.join([
        SkillForge.local_merges_path(target) |> Path.dirname(),
        "versions",
        "#{branch}.md"
      ])
      |> File.rm()

      :ok
    end
  end

  def delete_branch(_, _), do: :ok

  @spec arbiter_for(String.t(), String.t() | nil) :: %{
          arbiter: String.t(),
          seat: String.t(),
          seat_reason: String.t()
        }
  def arbiter_for(target_actor, proposer \\ nil) do
    seat = Application.get_env(:crane, :soul_arbiter, "critic")
    deputy = Application.get_env(:crane, :soul_arbiter_deputy, "doubt")

    if seat == "engineer" do
      cond do
        not Crane.Principals.engineer_enabled?() ->
          %{
            arbiter: "operator",
            seat: "legacy",
            seat_reason: "legacy engineer seat; the engineer channel is not enabled"
          }

        target_actor == "engineer" ->
          %{
            arbiter: "operator",
            seat: "legacy",
            seat_reason: "legacy engineer seat; engineer cannot arbitrate its own soul"
          }

        true ->
          %{arbiter: "engineer", seat: "legacy", seat_reason: "legacy engineer seat"}
      end
    else
      [{seat, "arbiter"}, {deputy, "deputy"}]
      |> Enum.reduce_while([], fn {id, role}, skipped ->
        case seat_skip(id, proposer, target_actor) do
          nil -> {:halt, {:found, id, role, skipped}}
          why -> {:cont, skipped ++ ["#{role} #{inspect(id)} #{why}"]}
        end
      end)
      |> case do
        {:found, id, role, []} ->
          %{arbiter: id, seat: role, seat_reason: "the configured #{role} seat"}

        {:found, id, role, skipped} ->
          %{
            arbiter: id,
            seat: role,
            seat_reason: Enum.join(skipped, "; ") <> "; so the #{role} decides"
          }

        skipped ->
          %{
            arbiter: "operator",
            seat: "operator",
            seat_reason:
              Enum.join(skipped, "; ") <>
                "; no in-system arbiter can take it, so the operator decides"
          }
      end
    end
  end

  defp seat_skip(id, _proposer, _target) when not is_binary(id) or id == "",
    do: "is not configured"

  defp seat_skip(id, proposer, _target) when id == proposer, do: "is the proposer"

  defp seat_skip(id, _proposer, target) when id == target,
    do: "is the target (an arbiter never decides a change to its own soul)"

  defp seat_skip(id, _proposer, _target) do
    case Crane.Governance.RosterEscalation.seat_class(id) do
      :judging -> nil
      other -> "is not a judging seat (#{other})"
    end
  end

  defp descriptor(%{seat: "legacy", arbiter: a}, target),
    do: %{"arbiter" => a, "target_actor" => target}

  defp descriptor(%{arbiter: a, seat: seat, seat_reason: why}, target) do
    %{
      "arbiter" => a,
      "roster" => [a],
      "target_actor" => target,
      "seat" => seat,
      "seat_reason" => why
    }
  end

  defp route_notification(pipeline, %{seat: "legacy", arbiter: "operator"}, subject) do
    create_backstop_item(operator_routing_attrs(pipeline, subject))
  end

  defp route_notification(pipeline, %{seat: "legacy", arbiter: "engineer"}, subject) do
    Crane.Attention.blocked(%{
      question:
        "Soul-patch proposal pipeline #{pipeline.id}: #{subject["requesting_actor"]} " <>
          "proposes patching #{subject["target_actor"]}'s #{subject["section"]} " <>
          "(branch #{subject["branch"]}). " <> Crane.Attention.decide_hint(pipeline.id, "engineer"),
      context: %{
        pipeline_id: pipeline.id,
        target_actor: subject["target_actor"],
        branch: subject["branch"],
        section: subject["section"]
      },
      to: "engineer"
    })

    :ok
  end

  defp route_notification(pipeline, %{seat: "operator"} = route, subject) do
    create_backstop_item(operator_routing_attrs(pipeline, subject, route.seat_reason))
  end

  defp route_notification(_pipeline, _route, _subject), do: :ok

  @spec backstop_source_id(String.t()) :: String.t()
  def backstop_source_id(pipeline_id), do: "soul-patch-backstop:#{pipeline_id}"

  @doc false
  def operator_routing_attrs(pipeline, subject) do
    %{
      "title" =>
        "Soul-patch needs Operator: #{subject["target_actor"]} (engineer cannot self-arbitrate)",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => backstop_source_id(pipeline.id),
      "context" =>
        "#{subject["requesting_actor"]} proposes patching #{subject["target_actor"]}'s " <>
          "#{subject["section"]} (branch #{subject["branch"]}, pipeline #{pipeline.id}). " <>
          "target_actor == \"engineer\" — engineer cannot arbitrate a patch to its own soul, " <>
          "routed to you directly instead of the Engineer outbox. " <>
          "Why: #{subject["why"]}",
      "next_step" =>
        "Review pipeline #{pipeline.id} (GET /governance/pipelines) and decide: " <>
          "POST /governance/pipelines/#{pipeline.id}/position " <>
          "{\"actor\": \"operator\", \"stance\": \"assent\"|\"dissent\"}.",
      "tags" => ["crane", "governance", "soul-patch", "self-improvement"]
    }
  end

  @doc false
  def operator_routing_attrs(pipeline, subject, seat_reason) do
    %{
      "title" =>
        "Soul review needs Operator: #{subject["target_actor"]} (no in-system arbiter could take it)",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => backstop_source_id(pipeline.id),
      "context" =>
        "#{subject["requesting_actor"]} proposes changing #{subject["target_actor"]}'s " <>
          "#{subject["section"]} (branch #{subject["branch"]}, pipeline #{pipeline.id}). " <>
          "Why no in-system arbiter: #{seat_reason}. Why the change: #{subject["why"]}",
      "next_step" =>
        "Read pipeline #{pipeline.id} (GET /governance/pipelines — draft_before/draft_after and the facts " <>
          "are on its subject) and decide: POST /governance/pipelines/#{pipeline.id}/position " <>
          "{\"actor\": \"operator\", \"stance\": \"assent\"|\"dissent\"}. An assent merges it.",
      "tags" => ["crane", "governance", "soul-patch", "self-improvement"]
    }
  end

  @doc false
  def backstop_attrs(pipeline) do
    subject = pipeline.subject
    arbiter = arbiter_name(pipeline)

    %{
      "title" =>
        "Soul-patch awaiting #{arbiter}: #{subject["target_actor"]} (no decision after timeout)",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => backstop_source_id(pipeline.id),
      "context" =>
        "#{subject["requesting_actor"]} proposed patching #{subject["target_actor"]}'s " <>
          "#{subject["section"]} (branch #{subject["branch"]}, pipeline #{pipeline.id}) " <>
          "#{proposed_at_words(pipeline)}. #{arbiter} has not decided yet.",
      "next_step" =>
        "Review pipeline #{pipeline.id} (GET /governance/pipelines) and decide directly, " <>
          "or prompt #{arbiter}: POST /governance/pipelines/#{pipeline.id}/position " <>
          "{\"actor\": \"#{String.downcase(arbiter)}\"|\"operator\", \"stance\": \"assent\"|\"dissent\"}.",
      "tags" => ["crane", "governance", "soul-patch", "self-improvement"]
    }
  end

  defp arbiter_name(%{scope: %{descriptor: %{"arbiter" => a, "seat" => s}}})
       when is_binary(a) and is_binary(s),
       do: a

  defp arbiter_name(_), do: "Engineer"

  defp proposed_at_words(%{proposed_at: at}) when is_binary(at), do: "on #{at}"
  defp proposed_at_words(_), do: ""

  @spec backstop_items_to_create([Pipeline.t()], [map()], non_neg_integer()) :: [map()]
  def backstop_items_to_create(pipelines, pending_items, backstop_timeout_hours) do
    pending_source_ids =
      pending_items
      |> Enum.map(&Map.get(&1, "source_id"))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    pipelines
    |> Enum.filter(fn p -> p.kind == :soul_patch and p.status == :open end)
    |> Enum.filter(&overdue?(&1, backstop_timeout_hours))
    |> Enum.map(&backstop_attrs/1)
    |> Enum.reject(&MapSet.member?(pending_source_ids, &1["source_id"]))
  end

  defp overdue?(%{proposed_at: at}, timeout_hours) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, proposed_at, _offset} ->
        DateTime.diff(DateTime.utc_now(), proposed_at, :second) >= timeout_hours * 3600

      _ ->
        false
    end
  end

  defp overdue?(_pipeline, _timeout_hours), do: false

  @spec sync_backstops() :: [map()]
  def sync_backstops do
    {_examined, created} = run_backstops()
    created
  rescue
    e ->
      Logger.warning("[soul_patch] sync_backstops failed: #{Exception.message(e)}")
      []
  end

  @spec tick() :: map()
  def tick do
    {examined, created} = run_backstops()
    {enacted, failed} = enact_passed()
    %{examined: examined, created: length(created), enacted: enacted, enact_failed: failed}
  rescue
    e ->
      Logger.warning("[soul_patch] sync_backstops failed: #{Exception.message(e)}")
      %{examined: 0, created: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[soul_patch] sync_backstops exited: #{inspect(reason)}")
      %{examined: 0, created: 0, error: "exit: #{inspect(reason)}"}
  end

  @max_enact_per_tick 5
  defp enact_passed do
    PipelineServer.list()
    |> Enum.filter(
      &(&1.kind == :soul_patch and &1.status == :passed and is_nil(&1.enacted_at) and
          in_system?(&1))
    )
    |> Enum.take(@max_enact_per_tick)
    |> Enum.reduce({0, 0}, fn p, {ok, bad} ->
      case enact(p.id) do
        {:ok, _} -> {ok + 1, bad}
        _ -> {ok, bad + 1}
      end
    end)
  end

  defp run_backstops do
    timeout_hours = Application.get_env(:crane, :soul_patch_backstop_timeout_hours, 24)
    pipelines = PipelineServer.list()
    pending_items = AddressBoard.all_pending()
    open = Enum.count(pipelines, &(&1.kind == :soul_patch and &1.status == :open))

    created =
      pipelines
      |> backstop_items_to_create(pending_items, timeout_hours)
      |> Enum.flat_map(&create_item/1)

    {open, created}
  end

  defp create_backstop_item(attrs) do
    case create_item(attrs) do
      [item] -> {:ok, item}
      [] -> {:error, :backstop_create_failed}
    end
  end

  defp create_item(attrs) do
    case AddressBoard.create(attrs) do
      {:ok, item} ->
        [item]

      {:error, reason} ->
        Logger.warning(
          "[soul_patch] AddressBoard.create failed for source_id=#{attrs["source_id"]}: #{inspect(reason)}"
        )

        []
    end
  end

  defp read_branch(target_actor, branch) do
    case ExpertiseDirectoryServer.read_branch(target_actor, branch) do
      {:ok, body} -> {:ok, body}
      {:error, _} -> {:error, {:branch_not_found, target_actor, branch}}
    end
  end

  defp check_section_exists(target_actor, _branch, section, %{lane: "review", direction: "retire"}) do
    with {:ok, body} <- read_branch(target_actor, "stable") do
      case SkillForge.resolve_section(body, section) do
        {:ok, _} -> :ok
        {:error, _} = err -> err
      end
    end
  end

  defp check_section_exists(target_actor, branch, section, _attrs) do
    {:ok, body} = read_branch(target_actor, branch)

    case SkillForge.resolve_section(body, section) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp require_field(attrs, key) do
    case Map.get(attrs, key) do
      nil -> {:error, {:missing_field, key}}
      "" -> {:error, {:missing_field, key}}
      v -> {:ok, v}
    end
  end

  defp atomize_top_level(attrs) do
    Map.new(attrs, fn
      {k, v} when is_binary(k) -> {safe_to_atom(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp stringify_top_level(m) when is_map(m) do
    Map.new(m, fn {k, v} -> {to_string(k), v} end)
  end

  defp stringify_top_level(s) when is_binary(s), do: s
  defp stringify_top_level(_), do: %{}

  defp safe_to_atom(v) when is_binary(v) do
    String.to_existing_atom(v)
  rescue
    ArgumentError -> String.to_atom(v)
  end
end
