# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Petition do
  @moduledoc """
  Opens and manages mandate petitions, in which a holder asks permission to perform an action
  on an instance. Each request is graded for strength and reach. Economic strengths are
  granted directly, while other requests open a vote pipeline whose electorate comes from the
  plane roster or an explicit list. The module also reuses an already-open petition or a
  covering preapproval, detects repeated identical rejections within the same cycle, and
  reports petition lifecycle, claims, withdrawals, and as-of views.
  - open/4 starts a petition or returns the one already open.
  - arbiter_for/1 picks the arbiter and substitutes a conflict arbiter when the proposer is
    the arbiter.
  - withdraw/3 and withdraw_stale/1 close open petitions.
  - list_for/2 and lifecycle/2 read petition state.
  - Config keys: :mandate_petition_min_roster, :mandate_petition_arbiter,
    :mandate_petition_conflict_arbiter.
  """

  require Logger

  alias Crane.Governance.{Pipeline, PipelineServer, RosterEscalation, Stakeholders, StanceDriver}
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Jobs.AsOf
  alias Crane.Mandate
  alias Crane.Mandate.{Proposal, Registry, Standing, Strength}
  alias Crane.{Planes, PlaneResolver}

  @kind :mandate
  @quorum_of_one {:quorum, %{rule: :simple_majority, required: 1}}
  @min_roster_for_vote 7

  def min_roster_for_vote,
    do: Application.get_env(:crane, :mandate_petition_min_roster, @min_roster_for_vote)

  @spec arbiter_for(String.t()) :: String.t()
  def arbiter_for(proposed_by) do
    arbiter = Application.get_env(:crane, :mandate_petition_arbiter, Crane.Principals.responsible())

    if proposed_by == arbiter,
      do: Application.get_env(:crane, :mandate_petition_conflict_arbiter, "operator"),
      else: arbiter
  end

  @spec open(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def open(holder, action, instance, opts \\ []) when is_binary(holder) and is_binary(action) do
    plane_id = Keyword.get(opts, :plane_id) || resolve_plane(holder)

    electorate =
      case Keyword.fetch(opts, :electorate) do
        {:ok, list} when is_list(list) ->
          list |> Enum.map(&to_string/1) |> Enum.uniq() |> List.delete(holder)

        _ ->
          roster = if plane_id, do: Planes.member_ids_of(plane_id), else: []
          List.delete(roster, holder)
      end

    depth = Keyword.get(opts, :depth, 0)
    route = Keyword.get(opts, :route)
    strength = action |> Strength.for_action(instance, route) |> Strength.escalate(depth)
    reach = Strength.reach_for(action, instance)

    if Strength.economic?(strength) do
      Crane.Mandate.Economic.grant(holder, action, instance, Keyword.put(opts, :reach, reach))
    else
      open_vote(holder, action, instance, opts, plane_id, electorate, strength, reach)
    end
  end

  defp existing_open(server, holder, action, instance) do
    encoded = Jason.encode!(Mandate.encode_pattern(instance))

    open = PipelineServer.list(server)

    Enum.find(open, fn
      %Pipeline{kind: @kind, status: :open, subject: s} ->
        s["holder"] == holder and s["action"] == action and s["instance"] == encoded

      _ ->
        false
    end) || Enum.find(open, &covering_preapproval?(&1, holder, action, instance))
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp covering_preapproval?(
         %Pipeline{kind: @kind, status: :open, subject: %{"preapproval" => %{}} = s},
         holder,
         action,
         instance
       ) do
    s["holder"] == holder and s["action"] == action and
      case Mandate.decode_pattern(Jason.decode!(s["mandate_instance"] || s["instance"] || "{}")) do
        {:ok, pattern} ->
          Crane.Tool.Lock.pattern_matches?(pattern, mandate_instance(action, instance))

        _ ->
          false
      end
  rescue
    _ -> false
  end

  defp covering_preapproval?(_p, _holder, _action, _instance), do: false

  defp open_vote(holder, action, instance, opts, plane_id, electorate, strength, reach) do
    server = Keyword.get(opts, :server, PipelineServer)

    case existing_open(server, holder, action, instance) do
      %Pipeline{} = p ->
        {:ok,
         %{
           pipeline: p.id,
           already_open: true,
           preapproval: is_map(p.subject["preapproval"]),
           electorate: p.subject["electorate"],
           required: required_of(p),
           voters: electorate,
           arbiter: if(p.subject["electorate"] == "arbiter", do: arbiter_for(holder), else: nil),
           strength: strength,
           strength_rule: p.subject["strength_rule"] || Strength.describe(strength),
           reach: reach
         }}

      nil ->
        case same_rejection(server, holder, action, instance, opts) do
          {:identical, prior, stances, history} ->
            {:ok, same_rejection_result(prior, stances, history, strength, reach)}

          {:different, n} ->
            case do_open_vote(
                   holder,
                   action,
                   instance,
                   opts,
                   plane_id,
                   electorate,
                   strength,
                   reach,
                   server
                 ) do
              {:ok, result} when n > 0 -> {:ok, Map.put(result, :prior_rejections, n)}
              other -> other
            end

          nil ->
            do_open_vote(
              holder,
              action,
              instance,
              opts,
              plane_id,
              electorate,
              strength,
              reach,
              server
            )
        end
    end
  end

  defp same_rejection(server, holder, action, instance, opts) do
    case cycle(opts) do
      %{ref: ref} when is_binary(ref) and ref != "" ->
        case rejected_priors(server, holder, action, ref) do
          [] ->
            nil

          priors ->
            roster = roster_of(List.last(priors))

            with true <- is_list(roster) and roster != [],
                 {:ok, stances} <- preflight_stances(holder, action, instance, roster) do
              sig = stance_signature(stances)
              sigs = Enum.map(priors, &stance_signature(&1.positions))

              case priors
                   |> Enum.reverse()
                   |> Enum.find(&(stance_signature(&1.positions) == sig)) do
                nil ->
                  {:different, length(priors)}

                prior ->
                  {:identical, prior, stances,
                   %{rejected: length(priors), distinct: sigs |> Enum.uniq() |> length()}}
              end
            else
              _ -> {:different, length(priors)}
            end
        end

      _ ->
        nil
    end
  rescue
    e ->
      Logger.warning(
        "[mandate] same-rejection preflight skipped for #{holder}/#{action}: #{Exception.message(e)}"
      )

      nil
  catch
    :exit, reason ->
      Logger.warning(
        "[mandate] same-rejection preflight skipped for #{holder}/#{action}: #{inspect(reason, limit: 10)}"
      )

      nil
  end

  defp rejected_priors(server, holder, action, ref) do
    PipelineServer.list(server)
    |> Enum.filter(fn
      %Pipeline{kind: @kind, status: :rejected, subject: s} ->
        s["holder"] == holder and s["action"] == action and s["cycle_ref"] == ref

      _ ->
        false
    end)
    |> Enum.sort_by(&to_string(&1.proposed_at))
  end

  defp roster_of(%Pipeline{scope: %{descriptor: %{"roster" => roster}}}) when is_list(roster),
    do: roster

  defp roster_of(_), do: nil

  defp preflight_stances(holder, action, instance, roster) do
    probe = %Pipeline{
      kind: @kind,
      subject: %{
        "action" => action,
        "holder" => holder,
        "instance" => Jason.encode!(Mandate.encode_pattern(instance))
      },
      scope: %{descriptor: %{"roster" => roster, "electorate" => "roster"}}
    }

    driven = StanceDriver.driven_members(probe, roster)

    if Enum.sort(Enum.map(driven, &elem(&1, 0))) == Enum.sort(roster) do
      driven
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Enum.reduce_while({:ok, []}, fn {mod, actors}, {:ok, acc} ->
        case StanceDriver.stances_of(mod, probe, actors) do
          {:ok, list} when length(list) == length(actors) -> {:cont, {:ok, acc ++ list}}
          _ -> {:halt, :error}
        end
      end)
    else
      :error
    end
  end

  defp stance_signature(positions) when is_list(positions) do
    positions
    |> Enum.map(fn x ->
      {to_string(field(x, :actor)), to_string(field(x, :stance)),
       to_string(field(x, :defense) || "")}
    end)
    |> Enum.sort()
  end

  defp stance_signature(_), do: []

  defp field(m, k) when is_map(m), do: Map.get(m, k) || Map.get(m, to_string(k))
  defp field(_, _), do: nil

  defp same_rejection_result(%Pipeline{} = prior, stances, history, strength, reach) do
    %{
      pipeline: prior.id,
      same_rejection: true,
      status: :rejected,
      positions: Enum.map(stances, &Map.take(&1, [:actor, :stance, :defense])),
      rejected_in_job: history.rejected,
      distinct_rejections_in_job: history.distinct,
      electorate: prior.subject["electorate"],
      required: required_of(prior),
      voters: roster_of(prior) || [],
      arbiter: nil,
      strength: strength,
      strength_rule: prior.subject["strength_rule"] || Strength.describe(strength),
      reach: reach
    }
  end

  defp required_of(%Pipeline{threshold: {:quorum, %{required: n}}}), do: n
  defp required_of(_), do: 1

  defp decoded_instance(%Pipeline{subject: %{"instance" => json}}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, m} when is_map(m) -> m
      _ -> %{}
    end
  end

  defp decoded_instance(_), do: %{}

  defp do_open_vote(holder, action, instance, opts, plane_id, electorate, strength, reach, server) do
    case regime_for(
           electorate,
           holder,
           action,
           plane_id,
           strength,
           opts |> Keyword.put(:instance, instance) |> Keyword.put(:reach, reach)
         ) do
      {:internal_process, arbiter} ->
        refuse_internal_process(holder, action, instance, strength, reach, arbiter, opts)

      {_threshold, _scope, _regime, _required} = seated ->
        propose(seated, holder, action, instance, opts, electorate, strength, reach, server)
    end
  end

  defp refuse_internal_process(holder, action, instance, strength, reach, arbiter, opts) do
    Registry.note_denied(%{
      principal: holder,
      action: action,
      instance: Mandate.encode_pattern(instance),
      lock_kind: :petition,
      job: cycle(opts).ref,
      reason: :internal_process_no_operator_signoff
    })

    Logger.info(
      "[mandate] no petition opened: #{holder} asks for #{action} #{inspect(instance)} " <>
        "(#{strength}, reach #{inspect(reach)}) — internal-process, and the only decider would be #{arbiter}"
    )

    {:error,
     {:internal_process, %{action: action, strength: strength, reach: reach, would_seat: arbiter}}}
  end

  defp propose(
         {threshold, scope, regime, required},
         holder,
         action,
         instance,
         opts,
         electorate,
         strength,
         reach,
         server
       ) do
    rule_in_force =
      Strength.describe_in_force(strength, regime, %{
        arbiter: scope.descriptor["arbiter"],
        eligible: length(electorate)
      })

    subject = %{
      "action" => action,
      "instance" => Jason.encode!(Mandate.encode_pattern(instance)),
      "mandate_instance" =>
        Jason.encode!(Mandate.encode_pattern(mandate_instance(action, instance))),
      "holder" => holder,
      "cycle_type" => to_string(cycle(opts).type),
      "cycle_ref" => cycle(opts).ref,
      "ttl_seconds" => ttl(opts),
      "rationale" => to_string(Keyword.get(opts, :rationale, "")),
      "electorate" => regime,
      "plane" => scope.descriptor["plane"],
      "strength" => to_string(strength),
      "strength_rule" => rule_in_force,
      "tier_rule" => Strength.describe(strength),
      "reach" => Enum.map(reach, &to_string/1)
    }

    subject =
      case Keyword.get(opts, :depth, 0) do
        d when is_integer(d) and d > 0 -> Map.put(subject, "depth", d)
        _ -> subject
      end

    subject =
      case Keyword.get(opts, :route) do
        r when is_binary(r) -> Map.put(subject, "route", r)
        _ -> subject
      end

    subject =
      case Keyword.get(opts, :origin) do
        %{kind: kind} = origin when is_binary(kind) ->
          subject
          |> Map.put("origin", kind)
          |> then(fn s ->
            case Map.get(origin, :detail) do
              d when is_binary(d) and d != "" -> Map.put(s, "origin_detail", d)
              _ -> s
            end
          end)

        _ ->
          subject
      end

    subject =
      Enum.reduce(
        [provenance: "provenance", change: "change", preapproval: "preapproval"],
        subject,
        fn {opt, key}, acc ->
          case Keyword.get(opts, opt) do
            %{} = m when map_size(m) > 0 -> Map.put(acc, key, m)
            _ -> acc
          end
        end
      )

    case PipelineServer.propose(server, @kind, subject, holder,
           threshold: threshold,
           scope: scope
         ) do
      {:ok, %Pipeline{} = p} ->
        Logger.info(
          "[mandate] petition #{p.id}: #{holder} asks for #{action} #{inspect(instance)} " <>
            "(#{regime}, required #{required}, strength #{strength}, #{p.status} at open)"
        )

        if regime == "arbiter" and p.status == :open, do: notify_arbiter(p, scope.descriptor)

        case scope.descriptor["collapse"] do
          %{} = collapse ->
            RosterEscalation.note_collapse(
              Map.merge(collapse, %{
                "principal" => holder,
                "kind" => "mandate",
                "pipeline" => p.id,
                "petition_action" => action,
                "strength" => to_string(strength),
                "arbiter" => scope.descriptor["arbiter"]
              }),
              Keyword.take(opts, [:docket])
            )

          _ ->
            :ok
        end

        {:ok,
         %{
           pipeline: p.id,
           status: p.status,
           positions:
             Enum.map(Enum.reverse(p.positions), &Map.take(&1, [:actor, :stance, :defense])),
           electorate: regime,
           required: required,
           voters: frozen_roster(scope, electorate),
           arbiter: if(regime == "arbiter", do: arbiter_for(holder), else: nil),
           strength: strength,
           strength_rule: rule_in_force,
           reach: reach
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def notify_arbiter(%Pipeline{} = p, descriptor) do
    arbiter = descriptor["arbiter"]
    subject = p.subject

    ask =
      "#{subject["holder"]} asks for a mandate to use '#{subject["action"]}' with " <>
        "#{subject["instance"]} (tier #{subject["strength"]}, reach #{inspect(subject["reach"])}). " <>
        "Why: #{subject["rationale"]}"

    decide =
      "as #{arbiter} — just say so in conversation (\"approve #{Proposal.line(p)}\", or any " <>
        "plain-language reference to it; `operator_signoff` resolves it). Or, mechanically: " <>
        "over RPC, PipelineServer.position(PipelineServer, \"#{p.id}\", " <>
        "\"#{arbiter}\", :assent | :dissent); over HTTP, POST /governance/pipelines/#{p.id}/position " <>
        "{\"stance\": \"assent\"|\"dissent\"} with #{arbiter}'s bearer token"

    if Crane.Governance.Protected.principal?(arbiter) do
      relayed? = Crane.Mandate.PetitionRelay.dispatcher_relayed?(subject)

      if relayed? do
        Crane.EventLog.append("governance:mandate", "petition_relay_held", %{
          pipeline: p.id,
          reason: "dispatcher",
          conversation: get_in(subject, ["provenance", "conversation"]),
          job: subject["cycle_ref"]
        })
      else
        propose_to_operator(p)
        surface_petition(p, ask, arbiter)
      end

      Crane.AddressBoard.create(%{
        "title" =>
          if(relayed?, do: "[relayed by the dispatcher] ", else: "") <>
            "Mandate petition needs #{arbiter}: #{subject["action"]} for #{subject["holder"]}",
        "role" => "user",
        "channel" => "cron",
        "status" => "pending",
        "priority" => "normal",
        "source_id" => "mandate-petition:#{p.id}",
        "context" =>
          ask <>
            " You are asked because: #{descriptor["operator_signoff"]}. #{subject["strength_rule"]}. " <>
            "It lapses by itself if left; you can also grant directly with your own privilege.",
        "next_step" => "Decide pipeline #{p.id}: " <> decide,
        "tags" => ["crane", "governance", "mandate-petition"]
      })
    else
      surface_petition(p, ask, arbiter)
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "[mandate] arbiter notification for #{p.id} failed (non-fatal): #{Exception.message(e)}"
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning(
        "[mandate] arbiter notification for #{p.id} exited (non-fatal): #{inspect(reason)}"
      )

      :ok
  end

  defp surface_petition(%Pipeline{id: id, subject: subject}, ask, arbiter) do
    Crane.Attention.blocked(%{
      question: "Mandate petition #{id}: " <> ask <> " " <> Crane.Attention.decide_hint(id, arbiter),
      context: %{
        pipeline_id: id,
        action: subject["action"],
        holder: subject["holder"],
        job_id: subject["cycle_ref"]
      },
      to: arbiter
    })
  end

  @spec close_decided_board_items(keyword()) :: [String.t()]
  def close_decided_board_items(opts \\ []) do
    {_examined, decided} = close_decided(opts)
    decided
  rescue
    e ->
      Logger.warning("[mandate] close_decided_board_items failed: #{Exception.message(e)}")
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("petition.close_decided_board_items", {:exit, reason})
      []
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    {examined, decided} = close_decided(opts)
    %{examined: examined, decided: length(decided)}
  rescue
    e ->
      Logger.warning("[mandate] close_decided_board_items failed: #{Exception.message(e)}")
      %{examined: 0, decided: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[mandate] close_decided_board_items exited: #{inspect(reason)}")
      %{examined: 0, decided: 0, error: "exit: #{inspect(reason)}"}
  end

  defp close_decided(opts) do
    items = Keyword.get_lazy(opts, :items, &Crane.AddressBoard.all/0)
    get = Keyword.get(opts, :get_fn, &PipelineServer.get(PipelineServer, &1))
    decide = Keyword.get(opts, :decide_fn, &Crane.AddressBoard.record_decision/3)

    open =
      for item <- items,
          pid <- [board_item_petition(item["source_id"])],
          is_binary(pid),
          not Crane.AddressBoard.terminal_status?(item["status"]),
          do: {item, pid}

    decided =
      for {item, pid} <- open,
          {status, resolution} <- [petition_decision(pid, get.(pid))],
          is_binary(status),
          decide.(item["id"], status, %{
            "resolution" => resolution,
            "decided_by" => "mandate-petition:closer"
          }) == :ok,
          do: item["id"]

    {length(open), decided}
  end

  defp board_item_petition("mandate-petition:" <> pid), do: pid

  defp board_item_petition("petition-query:" <> rest) do
    rest |> String.split(":", parts: 2) |> hd()
  end

  defp board_item_petition(_), do: nil

  @doc false
  def petition_decision(pid, %Pipeline{status: status} = p)
      when status in [:passed, :overridden, :rejected, :withdrawn, :lapsed] do
    board_status = if status in [:withdrawn, :lapsed], do: "dropped", else: "resolved"

    by =
      case p.resolved_by do
        nil -> ""
        who -> " by #{inspect(who)}"
      end

    {board_status,
     "Closed by the mandate-petition closer: pipeline #{pid} is #{status}#{by}" <>
       if(p.outcome, do: " (outcome #{inspect(p.outcome, limit: 5)})", else: "") <>
       ". The petition this item asked about is decided; nothing is waiting on it."}
  end

  def petition_decision(_pid, _open_or_unknown), do: {nil, nil}

  @spec operator_decides?(String.t()) :: boolean()
  def operator_decides?(ref) when is_binary(ref) do
    with {:ok, id} <- PipelineServer.resolve(PipelineServer, ref, kind: @kind),
         %Pipeline{} = p <- PipelineServer.get(PipelineServer, id) do
      Crane.Mandate.OperatorSignoff.operator_seated?(p)
    else
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def operator_decides?(_), do: false

  defp propose_to_operator(%Pipeline{} = p) do
    case Crane.Channels.StandingMedia.destination() do
      {:ok, chat_id} ->
        [explanation, decision] = Proposal.messages(p)

        with :ok <-
               Crane.Channels.Telegram.push_reply(chat_id, explanation, "mandate-petition",
                 record: %{kind: "signoff_explain", ref: %{"petition" => p.id}}
               ) do
          Crane.Channels.Telegram.push_reply(chat_id, decision, "mandate-petition",
            record: %{
              kind: "signoff_request",
              ref: %{"petition" => p.id},
              solicits_reply: true,
              summary: Proposal.transcript_line(p)
            }
          )
        end

        :ok

      {:error, reason} ->
        Logger.debug(
          "[mandate] petition #{p.id} goes to the operator outbox only (no chat destination: " <>
            "#{inspect(reason)})"
        )

        :ok
    end
  rescue
    e ->
      Logger.warning(
        "[mandate] operator proposal for #{p.id} failed (non-fatal): #{Exception.message(e)}"
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning(
        "[mandate] operator proposal for #{p.id} exited (non-fatal): #{inspect(reason)}"
      )

      :ok
  end

  @spec claim(String.t(), String.t(), keyword()) :: {:ok, Mandate.t()} | {:error, term()}
  def claim(pipeline_ref, claimant, opts \\ []) when is_binary(pipeline_ref) do
    server = Keyword.get(opts, :server, PipelineServer)
    registry = Keyword.get(opts, :registry, Registry)

    with {:ok, pipeline_id} <- PipelineServer.resolve(server, pipeline_ref, kind: @kind),
         %Pipeline{kind: @kind, subject: subject} = p <- PipelineServer.get(server, pipeline_id),
         :ok <- check_status(p),
         :ok <- check_claimant(subject, claimant),
         {:ok, instance} <-
           Mandate.decode_pattern(
             Jason.decode!(subject["mandate_instance"] || subject["instance"] || "{}")
           ),
         instance = mandate_instance(subject["action"], instance),
         {cycle, cycle_note} =
           claim_cycle(cycle_type(subject["cycle_type"]), subject["cycle_ref"], opts),
         {:ok, mandate} <-
           Registry.issue(registry, %{
             action: subject["action"],
             instance: instance,
             holder: subject["holder"],
             source: %{type: :pipeline, ref: pipeline_id},
             cycle: cycle,
             ttl_seconds: subject["ttl_seconds"],
             issued_by: "petition:#{pipeline_id}",
             note: to_string(subject["rationale"]) <> cycle_note
           }) do
      case PipelineServer.enact(server, pipeline_id) do
        {:ok, _} ->
          {:ok, mandate}

        {:error, reason} ->
          Registry.revoke(registry, mandate.id, "petition", "enact failed: #{inspect(reason)}")
          {:error, {:enact_failed, reason}}
      end
    else
      nil -> {:error, :not_found}
      %Pipeline{} -> {:error, :not_a_mandate_petition}
      {:error, _} = err -> err
    end
  end

  @spec claimed_state(String.t(), String.t(), keyword()) ::
          {:held, Mandate.t()}
          | {:spent, Mandate.t() | nil}
          | {:not_the_petitioner, String.t() | nil}
          | {:error, term()}
  def claimed_state(pipeline_ref, claimant, opts \\ []) when is_binary(pipeline_ref) do
    server = Keyword.get(opts, :server, PipelineServer)
    registry_opts = Keyword.take(opts, [:table, :now])

    with {:ok, pipeline_id} <- PipelineServer.resolve(server, pipeline_ref, kind: @kind),
         %Pipeline{kind: @kind, subject: subject} <- PipelineServer.get(server, pipeline_id) do
      if subject["holder"] != claimant do
        {:not_the_petitioner, subject["holder"]}
      else
        minted =
          registry_opts
          |> Keyword.take([:table])
          |> Registry.list()
          |> Enum.filter(&(source_ref(&1.source) == pipeline_id))
          |> List.last()

        now = Keyword.get(opts, :now, DateTime.utc_now())

        cond do
          minted && minted.holder == claimant && Mandate.live?(minted, now) ->
            {:held, minted}

          minted ->
            case Registry.check(minted.action, minted.instance, claimant, registry_opts) do
              {:ok, other} -> {:held, other}
              _ -> {:spent, minted}
            end

          true ->
            {:spent, nil}
        end
      end
    else
      nil -> {:error, :not_found}
      %Pipeline{} -> {:error, :not_a_mandate_petition}
      {:error, _} = err -> err
    end
  rescue
    _ -> {:error, :unresolvable}
  catch
    :exit, _ -> {:error, :unresolvable}
  end

  defp source_ref(%{ref: ref}), do: ref
  defp source_ref(%{"ref" => ref}), do: ref
  defp source_ref(_), do: nil

  @spec petitioner_waiting?(map(), keyword()) :: boolean()
  def petitioner_waiting?(subject, opts \\ [])

  def petitioner_waiting?(%{"cycle_type" => "job", "cycle_ref" => ref}, opts)
      when is_binary(ref) and ref != "",
      do: job_live?(ref, Keyword.get(opts, :job_live?))

  def petitioner_waiting?(_subject, _opts), do: true

  @spec lifecycle(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def lifecycle(pipeline_ref, opts \\ []) when is_binary(pipeline_ref) do
    server = Keyword.get(opts, :server, PipelineServer)

    as_of = Keyword.get(opts, :as_of)

    with {:ok, pipeline_id} <- PipelineServer.resolve(server, pipeline_ref, kind: @kind),
         %Pipeline{kind: @kind} = p <- PipelineServer.get(server, pipeline_id),
         %Pipeline{subject: subject} = p <- as_of_view(p, as_of) do
      decision = Enum.find(p.positions || [], &(&1.stance in [:assent, :dissent]))

      minted =
        if p.enacted_at do
          opts
          |> Keyword.take([:table])
          |> Registry.list()
          |> Enum.filter(&(source_ref(&1.source) == pipeline_id))
          |> List.last()
        end

      now = Keyword.get(opts, :now, as_of || DateTime.utc_now())

      waiting? =
        if as_of,
          do:
            petitioner_waiting?(
              subject,
              Keyword.put(opts, :job_live?, &job_running_at?(&1, as_of))
            ),
          else: petitioner_waiting?(subject, opts)

      job = if subject["cycle_type"] == "job", do: subject["cycle_ref"]

      {:ok,
       %{
         pipeline: p.id,
         status: p.status,
         holder: subject["holder"],
         action: subject["action"],
         instance: decoded_instance(p),
         decided_by:
           decision &&
             %{actor: decision.actor, stance: decision.stance, at: Map.get(decision, :at)},
         positions:
           (p.positions || [])
           |> Enum.reverse()
           |> Enum.map(&%{actor: &1.actor, stance: &1.stance, at: Map.get(&1, :at)}),
         claimed: not is_nil(p.enacted_at),
         claimed_at: p.enacted_at,
         mandate: minted && %{id: minted.id, live: Mandate.live?(minted, now)},
         petitioner_job: job,
         petitioner_job_running: if(job, do: waiting?),
         next: lifecycle_next(p, subject, minted, waiting?, job, now)
       }}
    else
      nil -> {:error, :not_found}
      {:not_yet, %DateTime{} = proposed_at} -> {:error, {:not_yet, proposed_at}}
      %Pipeline{} -> {:error, :not_a_mandate_petition}
      {:error, _} = err -> err
    end
  rescue
    _ -> {:error, :unresolvable}
  catch
    :exit, _ -> {:error, :unresolvable}
  end

  @spec as_of_view(Pipeline.t(), DateTime.t() | nil) :: Pipeline.t() | {:not_yet, term()}
  def as_of_view(%Pipeline{} = p, nil), do: p

  def as_of_view(%Pipeline{} = p, %DateTime{} = t) do
    if AsOf.after?(p.proposed_at, t) do
      {:not_yet, p.proposed_at}
    else
      positions = Enum.reject(p.positions || [], &AsOf.after?(Map.get(&1, :at), t))
      decided? = Enum.any?(positions, &(&1.stance in [:assent, :dissent]))
      enacted_at = if AsOf.after?(p.enacted_at, t), do: nil, else: p.enacted_at
      reopen? = p.status in [:passed, :rejected] and not decided?

      %{
        p
        | positions: positions,
          enacted_at: enacted_at,
          status: if(reopen?, do: :open, else: p.status),
          outcome: if(reopen?, do: nil, else: p.outcome),
          resolved_by: if(reopen?, do: nil, else: p.resolved_by)
      }
    end
  end

  defp job_running_at?(job_id, %DateTime{} = t) do
    case Crane.EventLog.fetch("job:" <> job_id, 500) do
      {:ok, newest_first, _} ->
        {kept, _} = AsOf.cut(Enum.reverse(newest_first), t, & &1.at)
        kept != [] and not Enum.any?(kept, &(&1.type in ["done", "failed", "auto_done"]))

      _ ->
        true
    end
  rescue
    _ -> true
  end

  defp lifecycle_next(%Pipeline{status: :open}, subject, _minted, _waiting?, _job, _now) do
    who =
      case subject["electorate"] do
        "arbiter" -> "its arbiter (#{arbiter_for(subject["holder"])})"
        _ -> "its electorate (governance_board shows who)"
      end

    "Still OPEN: nobody has decided it yet; it is waiting on #{who}. Nothing can use it until it passes."
  end

  defp lifecycle_next(
         %Pipeline{status: :passed, enacted_at: nil},
         subject,
         _minted,
         true,
         job,
         _now
       ) do
    "PASSED, not claimed yet. Its petitioner's job #{job || "(no job cycle)"} is still running and can " <>
      "claim it as #{subject["holder"]}."
  end

  defp lifecycle_next(
         %Pipeline{status: :passed, enacted_at: nil},
         subject,
         _minted,
         false,
         job,
         _now
       ) do
    "PASSED but NOT CLAIMED, and nothing will claim it on its own: the job that asked for it " <>
      "(#{job}) has already ended, and only #{subject["holder"]}'s own call can claim it. No mandate " <>
      "was issued, so the '#{subject["action"]}' call it was for has NOT run under it. To use it, " <>
      "the original task has to run again as #{subject["holder"]}; that run can claim it. " <>
      "job_record action=get job_id=#{job} shows how the asking job ended."
  end

  defp lifecycle_next(%Pipeline{enacted_at: at}, subject, minted, _waiting?, job, now)
       when not is_nil(at) do
    key =
      case minted do
        nil ->
          "no mandate record found for it"

        m ->
          "mandate #{m.id} is #{if Mandate.live?(m, now), do: "live", else: "no longer live (used up, expired or revoked)"}"
      end

    "CLAIMED by #{subject["holder"]}; #{key}. Whether the '#{subject["action"]}' call then ran is in " <>
      "the claiming job's record" <>
      if(job, do: " (job_record action=get job_id=#{job}).", else: ".")
  end

  defp lifecycle_next(%Pipeline{status: status}, _subject, _minted, _waiting?, _job, _now) do
    "It is #{status}: no mandate was issued and nothing will run under it."
  end

  @spec list_for(String.t(), keyword()) :: [map()]
  def list_for(holder, opts \\ []) when is_binary(holder) do
    server = Keyword.get(opts, :server, PipelineServer)

    as_of = Keyword.get(opts, :as_of)

    PipelineServer.list(server)
    |> Enum.filter(fn
      %Pipeline{kind: @kind, subject: %{"holder" => h}} -> h == holder
      _ -> false
    end)
    |> Enum.map(&as_of_view(&1, as_of))
    |> Enum.filter(&match?(%Pipeline{}, &1))
    |> Enum.map(fn %Pipeline{} = p ->
      %{
        pipeline: p.id,
        status: p.status,
        action: p.subject["action"],
        instance: decoded_instance(p),
        electorate: p.subject["electorate"],
        arbiter: if(p.subject["electorate"] == "arbiter", do: arbiter_for(holder), else: nil),
        strength: p.subject["strength"],
        claimable: p.status == :passed and is_nil(p.enacted_at)
      }
    end)
  rescue
    e ->
      Crane.FailSoft.record("petition.list_for", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("petition.list_for", {:exit, reason})
      []
  end

  @spec withdraw(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def withdraw(pipeline_ref, by, opts \\ []) when is_binary(pipeline_ref) and is_binary(by) do
    server = Keyword.get(opts, :server, PipelineServer)
    reason = Keyword.get(opts, :reason, "withdrawn by #{by}")

    with {:ok, pipeline_id} <- PipelineServer.resolve(server, pipeline_ref, kind: @kind),
         %Pipeline{kind: @kind} = p <- PipelineServer.get(server, pipeline_id),
         :ok <- may_withdraw(p, by, opts) do
      case PipelineServer.withdraw(server, pipeline_id, by, reason) do
        {:ok, %Pipeline{} = after_op} ->
          if by != subject_holder(p) and by != p.proposed_by do
            Crane.Mandate.Gate.complete("petition:withdraw", %{"pipeline" => p.id}, by)
          end

          {:ok,
           %{
             pipeline: after_op.id,
             status: after_op.status,
             withdrawn_by: by,
             override_flagged_for_rereview: p.status == :overridden
           }}

        {:error, _} = err ->
          err
      end
    else
      nil -> {:error, :not_found}
      %Pipeline{} -> {:error, :not_a_mandate_petition}
      {:error, _} = err -> err
    end
  end

  defp subject_holder(%Pipeline{subject: %{"holder" => h}}), do: h
  defp subject_holder(_), do: nil

  defp may_withdraw(%Pipeline{subject: subject} = p, by, opts) do
    cond do
      by == subject["holder"] or by == p.proposed_by ->
        :ok

      Keyword.get(opts, :self_only, false) ->
        {:error, :not_the_petitioner}

      true ->
        case Crane.Mandate.Gate.require("petition:withdraw", %{"pipeline" => p.id}, by,
               channel: Keyword.get(opts, :channel),
               context: %{pipeline: p.id, holder: subject["holder"]}
             ) do
          {:ok, _admission} -> :ok
          {:error, reason} -> {:error, {:not_authorized, reason}}
        end
    end
  end

  @spec withdraw_stale(keyword()) :: [String.t()]
  def withdraw_stale(opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    ttl = Application.get_env(:crane, :mandate_petition_stale_seconds, 7 * 24 * 3600)
    operator_ttl = Application.get_env(:crane, :mandate_petition_operator_stale_seconds)

    PipelineServer.list(server)
    |> Enum.flat_map(fn
      %Pipeline{kind: @kind, status: :open, proposed_at: at} = p ->
        window = if Crane.Mandate.OperatorSignoff.operator_seated?(p), do: operator_ttl, else: ttl
        if is_integer(window) and stale?(at, now, window), do: [{p, window}], else: []

      _ ->
        []
    end)
    |> Enum.flat_map(fn {%Pipeline{id: id}, window} ->
      case PipelineServer.withdraw(
             server,
             id,
             "system:petition-ttl",
             "no acceptance within #{window}s (automatic withdrawal window)"
           ) do
        {:ok, _} ->
          Logger.info("[mandate] petition #{id} auto-withdrawn: stale past #{window}s")
          [id]

        {:error, reason} ->
          Logger.debug("[mandate] stale petition #{id} not withdrawn: #{inspect(reason)}")
          []
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("petition.withdraw_stale", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("petition.withdraw_stale", {:exit, reason})
      []
  end

  defp stale?(proposed_at, now, ttl) when is_binary(proposed_at) do
    case DateTime.from_iso8601(proposed_at) do
      {:ok, at, _} -> DateTime.diff(now, at, :second) > ttl
      _ -> false
    end
  end

  defp stale?(_, _, _), do: false

  def kind, do: @kind

  defp regime_for(electorate, holder, action, plane_id, strength, opts) do
    min =
      Strength.vote_roster_min(
        strength,
        Keyword.get(opts, :min_roster) || Strength.min_roster(strength)
      )

    extra =
      [
        {"roster_source", Keyword.get(opts, :roster_source)},
        {"resolver", Keyword.get(opts, :resolver)}
      ]
      |> Enum.filter(fn {_, v} -> is_binary(v) end)
      |> Map.new()

    resolved =
      StanceDriver.stakeholders_for(%{
        action: action,
        holder: holder,
        plane_id: plane_id,
        instance: Keyword.get(opts, :instance, %{})
      })

    cond do
      match?({_, %{roster: r}} when length(r) >= min, resolved) ->
        {mod, resolution} = resolved

        spec =
          if function_exported?(mod, :stakeholder_spec, 1),
            do: mod.stakeholder_spec(%{holder: holder, plane_id: plane_id}),
            else: %{}

        roster_regime(
          resolution.roster,
          plane_id,
          strength,
          Map.merge(extra, %{
            "roster_source" => "stakeholders",
            "resolver" => "stakeholders",
            "stakeholders" => Stakeholders.descriptor_block(resolution, spec)
          })
        )

      length(electorate) >= min ->
        roster_regime(electorate, plane_id, strength, extra)

      strength == :workgroup ->
        case with_capability_peers(neighborhood_electorate(holder), holder, action, min) do
          {peers, drawn} when length(peers) >= min ->
            descriptor = if drawn == [], do: %{}, else: %{"capability_peers" => drawn}

            roster_regime(
              peers,
              plane_id,
              strength,
              Map.put(descriptor, "roster_source", "neighborhood")
            )

          {peers, drawn} ->
            descriptor = if drawn == [], do: %{}, else: %{"capability_peers" => drawn}

            escalate_or_arbiter(
              peers,
              holder,
              plane_id,
              electorate,
              action,
              strength,
              min,
              opts,
              Map.put(descriptor, "roster_source", "neighborhood")
            )
        end

      true ->
        escalate_or_arbiter(
          electorate,
          holder,
          plane_id,
          electorate,
          action,
          strength,
          min,
          opts,
          extra
        )
    end
  end

  defp escalate_or_arbiter(base, holder, plane_id, electorate, action, strength, min, opts, extra) do
    arbiter = arbiter_for(holder)

    if RosterEscalation.mode(opts) == :off or Crane.Governance.Protected.principal?(arbiter) do
      arbiter_regime(holder, plane_id, electorate, action, strength, opts)
    else
      eligible? = Keyword.get(opts, :eligible?, &RosterEscalation.eligible?/1)

      recruit? =
        Keyword.get(
          opts,
          :judging?,
          if(Keyword.has_key?(opts, :eligible?),
            do: eligible?,
            else: &RosterEscalation.judging?/1
          )
        )

      levels =
        Keyword.get_lazy(opts, :levels, fn ->
          RosterEscalation.levels_for(%{planes: List.wrap(plane_id)})
        end)

      result =
        RosterEscalation.widen(base,
          enough?: fn r ->
            length(r) >= min and
              RosterEscalation.eligible_count(r, eligible?) >= supporters_needed(strength, r)
          end,
          levels: levels,
          exclude: [holder, arbiter],
          eligible?: recruit?,
          sampler: Keyword.get(opts, :sampler, &Enum.shuffle/1)
        )

      case result.status do
        :exhausted ->
          collapse = %{
            "reason" => "escalation_exhausted",
            "base_roster" => result.base,
            "drawn" => result.drawn,
            "levels" => Enum.map(levels, &elem(&1, 0))
          }

          arbiter_regime(
            holder,
            plane_id,
            electorate,
            action,
            strength,
            Keyword.put(opts, :collapse, collapse)
          )

        _widened_or_sufficient ->
          {threshold, scope, regime, required} =
            roster_regime(result.roster, plane_id, strength, escalated_source(extra))

          {threshold,
           %{scope | descriptor: RosterEscalation.put_descriptor(scope.descriptor, result)},
           regime, required}
      end
    end
  end

  defp escalated_source(%{"roster_source" => base} = extra),
    do: extra |> Map.put("roster_source", "escalated") |> Map.put("base_roster_source", base)

  defp escalated_source(extra), do: Map.put(extra, "roster_source", "escalated")

  defp supporters_needed(strength, roster) do
    case Strength.threshold(strength, length(roster)) do
      {:quorum, spec} -> max(Map.get(spec, :required, 1), Map.get(spec, :min_assent) || 0)
      _ -> length(roster) + 1
    end
  end

  defp roster_regime(electorate, plane_id, strength, extra_descriptor) do
    {:quorum, %{required: required}} =
      threshold = Strength.threshold(strength, length(electorate))

    {threshold,
     %{
       descriptor:
         Map.merge(
           %{
             "electorate" => "roster",
             "plane" => plane_id,
             "roster" => electorate
           },
           extra_descriptor
         ),
       member?: fn a -> a in electorate end
     }, "roster", required}
  end

  defp arbiter_regime(holder, plane_id, electorate, action, strength, opts) do
    arbiter = arbiter_for(holder)

    descriptor =
      %{
        "arbiter" => arbiter,
        "electorate" => "arbiter",
        "plane" => plane_id,
        "roster" => electorate
      }
      |> then(fn d ->
        case Keyword.get(opts, :collapse) do
          %{} = collapse -> Map.put(d, "collapse", collapse)
          _ -> d
        end
      end)

    seat = fn descriptor ->
      {@quorum_of_one, %{descriptor: descriptor, member?: fn a -> a == arbiter end}, "arbiter", 1}
    end

    if Crane.Governance.Protected.principal?(arbiter) do
      case Strength.operator_signoff(action, strength, Keyword.get(opts, :reach, [])) do
        {:required, why} -> seat.(Map.put(descriptor, "operator_signoff", why))
        :internal_process -> {:internal_process, arbiter}
      end
    else
      seat.(descriptor)
    end
  end

  @spec stakeholder_actions() :: %{String.t() => module()}
  def stakeholder_actions, do: StanceDriver.stakeholder_actions()

  @spec known_actions() :: [String.t()]
  def known_actions do
    tools =
      try do
        EDS.list_tools()
      rescue
        e ->
          Crane.FailSoft.record("petition.known_actions", e)
          []
      catch
        :exit, reason ->
          Crane.FailSoft.record("petition.known_actions", {:exit, reason})
          []
      end

    (tools ++
       Map.keys(Strength.tool_action_strength()) ++
       Map.keys(Strength.governance_actions()) ++
       Map.keys(stakeholder_actions()))
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
  end

  @spec near_miss(String.t(), [String.t()]) ::
          {:known, String.t()} | {:near_miss, String.t(), float()} | :unknown
  def near_miss(for_action, known \\ known_actions())
      when is_binary(for_action) and is_list(known) do
    n = canon(for_action)

    case Enum.find(known, &(canon(&1) == n)) do
      registered when is_binary(registered) ->
        {:known, registered}

      nil ->
        case Crane.Naming.best(for_action, known, kind: :action) do
          %{name: best, score: score} -> {:near_miss, best, score}
          _ -> :unknown
        end
    end
  end

  defp canon(s),
    do: s |> to_string() |> String.trim() |> String.downcase() |> String.replace("-", "_")

  defp neighborhood_electorate(holder) do
    case safe_soul(holder) do
      soul when is_map(soul) ->
        (Map.get(soul, :neighborhood) || Map.get(soul, "neighborhood") || [])
        |> Enum.map(&to_string/1)
        |> Enum.uniq()
        |> List.delete(holder)
        |> Enum.filter(&Standing.attested?/1)

      _ ->
        []
    end
  end

  defp with_capability_peers(peers, holder, action, min) do
    short = Strength.workgroup_approvals() - Enum.count(peers, &agentic?/1)

    if short <= 0 or length(peers) < min do
      {peers, []}
    else
      candidates =
        safe_list_actors()
        |> Enum.filter(&(&1.agency_level >= 1 and to_string(&1.status) in ~w(active idle)))
        |> Enum.reject(&(&1.id == holder or &1.id in peers))
        |> Enum.filter(&Standing.attested?(&1.id))
        |> Enum.map(&%{id: &1.id, capabilities: own_capabilities(&1.id)})

      drawn =
        rank_capability_peers(
          own_capabilities(holder) ++ action_capabilities(action),
          candidates,
          short
        )

      {peers ++ drawn, drawn}
    end
  end

  @doc false
  def rank_capability_peers(wanted, candidates, n) do
    wanted = cap_tokens(wanted)

    candidates
    |> Enum.map(&{&1.id, MapSet.size(MapSet.intersection(wanted, cap_tokens(&1.capabilities)))})
    |> Enum.filter(fn {_id, shared} -> shared > 0 end)
    |> Enum.sort_by(fn {id, shared} -> {-shared, id} end)
    |> Enum.take(n)
    |> Enum.map(&elem(&1, 0))
  end

  defp agentic?(id) do
    case safe_soul(id) do
      soul when is_map(soul) ->
        (Map.get(soul, :agency_level) || Map.get(soul, "agency_level") || 0) >= 1

      _ ->
        false
    end
  end

  defp own_capabilities(id) do
    case safe_soul(id) do
      soul when is_map(soul) ->
        List.wrap(Map.get(soul, :capabilities) || Map.get(soul, "capabilities") || [])

      _ ->
        []
    end
  end

  defp action_capabilities(action) do
    case EDS.resolve_tool_module(action) do
      nil -> []
      mod -> List.wrap(Map.get(mod.describe(), :capabilities, []))
    end
  rescue
    e ->
      Crane.FailSoft.record("petition.action_capabilities", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("petition.action_capabilities", {:exit, reason})
      []
  end

  defp cap_tokens(caps) do
    caps
    |> Enum.flat_map(&String.split(String.downcase(to_string(&1)), ~r/[^a-z0-9]+/, trim: true))
    |> Enum.filter(&(String.length(&1) >= 3))
    |> MapSet.new()
  end

  defp safe_list_actors do
    EDS.list_actors()
  rescue
    e ->
      Crane.FailSoft.record("petition.safe_list_actors", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("petition.safe_list_actors", {:exit, reason})
      []
  end

  defp safe_soul(holder) do
    EDS.get_soul(holder)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc false
  @spec mandate_instance(String.t(), map()) :: map()
  def mandate_instance(action, instance) when is_binary(action) and is_map(instance) do
    case Crane.Permissions.manifest_for(action) do
      {:ok, %Crane.Tool.Manifest{} = manifest} ->
        case Enum.filter(key_fields(manifest, instance), &Map.has_key?(instance, &1)) do
          [] -> instance
          key -> Map.take(instance, key)
        end

      _ ->
        instance
    end
  rescue
    _ -> instance
  catch
    :exit, _ -> instance
  end

  defp key_fields(%Crane.Tool.Manifest{key: key, locks: locks}, instance) do
    manifest_key = if is_list(key), do: key, else: []

    lock_keys =
      (locks || [])
      |> Enum.filter(&Crane.Tool.Lock.matches?(&1, instance))
      |> Enum.flat_map(fn %Crane.Tool.Lock{key: k} -> if is_list(k), do: k, else: [] end)

    Enum.uniq(manifest_key ++ lock_keys)
  end

  defp frozen_roster(%{descriptor: %{"roster" => roster}}, _fallback) when is_list(roster),
    do: roster

  defp frozen_roster(_scope, fallback), do: fallback

  defp cycle(opts) do
    case Keyword.get(opts, :cycle) do
      %{type: t, ref: r} -> %{type: t, ref: r}
      {t, r} -> %{type: t, ref: r}
      nil -> %{type: :window, ref: nil}
    end
  end

  defp ttl(opts), do: Keyword.get(opts, :ttl_seconds) || Mandate.default_ttl_seconds()

  defp cycle_type(t) when t in ["job", "pipeline", "action", "window"],
    do: String.to_existing_atom(t)

  defp cycle_type(_), do: :window

  @doc false
  def claim_cycle(:job, ref, opts) when is_binary(ref) do
    if job_live?(ref, Keyword.get(opts, :job_live?)) do
      {%{type: :job, ref: ref}, ""}
    else
      {%{type: :window, ref: nil},
       " [cycle: job #{ref} had already ended at claim time; issued as a :window " <>
         "bounded by its TTL, because that job's close event has already fired]"}
    end
  end

  def claim_cycle(:job, _ref, _opts) do
    {%{type: :window, ref: nil},
     " [cycle: a :job cycle naming no job cannot be closed by one; issued as a :window]"}
  end

  def claim_cycle(type, ref, _opts), do: {%{type: type, ref: ref}, ""}
  defp job_live?(job_id, nil), do: job_live?(job_id, &default_job_live?/1)

  defp job_live?(job_id, fun) when is_function(fun, 1) do
    fun.(job_id)
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  defp job_live?(_job_id, _), do: true
  defp default_job_live?(job_id), do: Elixir.Registry.lookup(Crane.JobRegistry, job_id) != []

  defp check_status(%Pipeline{status: :passed, enacted_at: nil}), do: :ok
  defp check_status(%Pipeline{enacted_at: at}) when not is_nil(at), do: {:error, :already_claimed}
  defp check_status(%Pipeline{status: status}), do: {:error, {:not_passed, status}}

  defp check_claimant(%{"holder" => holder}, claimant) when holder == claimant, do: :ok
  defp check_claimant(_, _), do: {:error, :not_the_petitioner}

  defp resolve_plane(actor_id) do
    case PlaneResolver.planes_for_actor(actor_id) do
      [%{id: id} | _] -> id
      [id | _] when is_binary(id) -> id
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
