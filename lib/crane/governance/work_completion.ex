# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.WorkCompletion do
  @moduledoc """
  Proposes and tracks votes on whether a scope's work is complete. Before opening a vote it
  checks that the scope is not already complete and has no open pipeline, then builds the
  electorate from a workgroup's members (when a group is given) or from the scope's
  participants. When roster escalation is enabled, the roster may be widened from eligible
  actors, and the vote opens only if enough judging seats are staffed; otherwise it returns a
  vote-collapse error and records the collapse. The resulting pipeline is a quorum vote whose
  required count is a simple majority or is derived from the castable seats, with the scope,
  subject, and any job record references attached. Lifecycle helpers handle enactment,
  ticking, reissue, deadlock and staleness checks, and status reporting.
  - propose_completion/3 opens the vote for a scope, or for a workgroup when the group option
    is set.
  - stale?/3 and stale_seconds/0 read the work_complete_stale_seconds key, which defaults to
    seven days.
  """

  require Logger

  alias Crane.Governance.{Pipeline, PipelineServer, RosterEscalation, Workgroup}
  alias Crane.{GroupsServer, JobQueue, PhaseState}

  @kind :work_complete
  @system_proposer "system:cycle_rollover"

  @spec kind() :: atom()
  def kind, do: @kind

  @spec propose_completion(term(), String.t(), keyword()) ::
          {:ok, Pipeline.t()} | {:error, term()}
  def propose_completion(scope, proposed_by, opts \\ []) do
    with :ok <- check_not_complete(scope, opts),
         :ok <- check_no_open_pipeline(scope, opts) do
      case Keyword.get(opts, :group) do
        nil -> propose_for_scope(scope, proposed_by, opts)
        group_id -> propose_for_group(scope, group_id, proposed_by, opts)
      end
    end
  end

  defp propose_for_group(scope, group_id, proposed_by, opts) do
    with {:ok, group} <- fetch_group(group_id, opts),
         :ok <- check_member(group, proposed_by),
         :ok <- Workgroup.check_constituted(group, opts),
         :ok <- check_group_in_scope(group, scope, opts) do
      roster = group.members

      scope_desc = %{
        descriptor: %{
          "resolver" => "group_members",
          "electorate" => "roster",
          "group" => group.id,
          "roster" => roster
        },
        member?: fn a -> a in roster end
      }

      note_activity(group.id, opts)

      levels = RosterEscalation.levels_for(%{planes: Map.get(group, :planes, [])})

      open_pipeline(
        scope,
        proposed_by,
        roster,
        scope_desc,
        Keyword.put_new(opts, :levels, levels),
        group_id
      )
    end
  end

  defp propose_for_scope(scope, proposed_by, opts) do
    participants = participants(scope, opts)

    cond do
      participants == [] ->
        {:error, :no_participants}

      proposed_by != @system_proposer and proposed_by not in participants ->
        {:error, {:not_a_participant, proposed_by}}

      true ->
        scope_desc = %{
          descriptor: %{
            "electorate" => "scope_participants",
            "scope" => to_string(scope),
            "roster" => participants
          },
          member?: fn a -> a in participants end
        }

        levels = RosterEscalation.levels_for(%{actors: participants})

        open_pipeline(
          scope,
          proposed_by,
          participants,
          scope_desc,
          Keyword.put_new(opts, :levels, levels),
          nil
        )
    end
  end

  defp open_pipeline(scope, proposed_by, base, scope_desc, opts, group_id) do
    case escalate(base, scope_desc, scope, proposed_by, opts) do
      {:collapse, info} ->
        {:error, {:vote_collapse, info}}

      {:ok, roster, scope_desc, required} ->
        propose_pipeline(scope, proposed_by, roster, scope_desc, required, opts, group_id)
    end
  end

  defp propose_pipeline(scope, proposed_by, roster, scope_desc, required, opts, group_id) do
    subject =
      %{
        "scope" => to_string(scope),
        "question" => "is this scope's work complete?",
        "roster_size" => length(roster),
        "proposed_by" => proposed_by
      }
      |> put_present("group", group_id)
      |> put_present("summary", Keyword.get(opts, :summary))
      |> put_present("why", Keyword.get(opts, :why))
      |> put_present("context", scope_records(scope))

    PipelineServer.propose(
      pipelines_server(opts),
      @kind,
      subject,
      proposed_by,
      threshold: {:quorum, %{rule: :simple_majority, required: required}},
      scope: scope_desc
    )
  end

  defp majority(roster), do: div(length(roster), 2) + 1

  defp escalate(base, scope_desc, scope, proposed_by, opts) do
    if RosterEscalation.mode(opts) == :off do
      {:ok, base, scope_desc, majority(base)}
    else
      seats = seat_predicates(opts)
      floor = Workgroup.min_agentic()

      result =
        RosterEscalation.widen(base,
          enough?: &staffed?(&1, seats, floor),
          levels: Keyword.get(opts, :levels, []),
          exclude: [proposed_by],
          eligible?: fn id -> seats.judging?.(id) and seats.castable?.(id) end,
          sampler: Keyword.get(opts, :sampler, &Enum.shuffle/1)
        )

      roster = result.roster
      block = staffing_block(roster, seats, floor)

      if length(block["judging"]) >= floor do
        descriptor =
          scope_desc.descriptor
          |> RosterEscalation.put_descriptor(result)
          |> Map.put("eligibility", block)

        {:ok, roster, %{scope_desc | descriptor: descriptor, member?: fn a -> a in roster end},
         block["required"]}
      else
        reason = if block["judging"] == [], do: "no_eligible_voters", else: "below_floor"

        info = %{
          reason: reason,
          judging: length(block["judging"]),
          floor: floor,
          roster: roster,
          drawn: result.drawn,
          levels: Enum.map(Keyword.get(opts, :levels, []), &elem(&1, 0))
        }

        RosterEscalation.note_collapse(
          Map.merge(info, %{
            principal: proposed_by,
            kind: to_string(@kind),
            scope: to_string(scope),
            escalation: "exhausted"
          }),
          Keyword.take(opts, [:docket])
        )

        {:collapse, info}
      end
    end
  end

  defp seat_predicates(opts) do
    castable? =
      Keyword.get(opts, :eligible?, fn id ->
        RosterEscalation.seat_class(id) in [:judging, :functional]
      end)

    judging? =
      Keyword.get_lazy(opts, :judging?, fn ->
        if Keyword.has_key?(opts, :eligible?), do: castable?, else: &RosterEscalation.judging?/1
      end)

    %{castable?: castable?, judging?: judging?}
  end

  defp staffed?(roster, seats, floor) do
    Enum.count(roster, seats.judging?) >= floor and
      rem(Enum.count(roster, seats.castable?), 2) == 1
  end

  defp staffing_block(roster, seats, floor) do
    castable = Enum.filter(roster, seats.castable?)
    judging = Enum.filter(castable, seats.judging?)

    %{
      "floor" => floor,
      "judging" => judging,
      "castable" => castable,
      "not_castable" => roster -- castable,
      "required" => if(castable == [], do: majority(roster), else: div(length(castable), 2) + 1),
      "parity" => if(rem(length(castable), 2) == 1, do: "odd", else: "even")
    }
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, []), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp scope_records(scope) do
    ~r/job-\d+-[0-9a-f]{4,}/
    |> Regex.scan(to_string(scope))
    |> Enum.map(&hd/1)
    |> Enum.uniq()
  end

  @spec declare_completion(String.t(), String.t(), term(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def declare_completion(group_id, leader, scope, opts \\ []) do
    with {:ok, group} <- fetch_group(group_id, opts),
         :ok <- check_sitting_leader(group_id, leader, opts),
         :ok <- Workgroup.check_constituted(group, opts),
         :ok <- check_group_in_scope(group, scope, opts) do
      authority =
        %{type: :leader, leader: leader, group: group_id}
        |> maybe_put(:summary, Keyword.get(opts, :summary))

      note_activity(group_id, opts)

      PhaseState.register_complete(phase_server(opts), scope, authority)
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @spec enact(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def enact(pipeline_id, opts \\ []) when is_binary(pipeline_id) do
    pipelines = pipelines_server(opts)

    with {:ok, p} <- fetch_passed(pipelines, pipeline_id),
         {:ok, _} <- PipelineServer.enact(pipelines, pipeline_id) do
      scope = p.subject["scope"]

      authority =
        %{type: :vote, pipeline: p.id}
        |> maybe_put(:group, p.subject["group"])
        |> maybe_put(:summary, p.subject["summary"])

      try do
        case PhaseState.register_complete(phase_server(opts), scope, authority) do
          {:ok, completed} ->
            {:ok, %{kind: @kind, scope: scope, applied: :work_complete, completed: completed}}

          {:error, :already_complete} ->
            {:ok, %{kind: @kind, scope: scope, applied: :already_complete}}
        end
      rescue
        e -> applied_failed(p, Exception.message(e))
      catch
        :exit, reason -> applied_failed(p, reason)
      end
    end
  end

  defp applied_failed(p, reason) do
    Logger.warning(
      "[work_completion] pipeline #{p.id} passed and was claimed, but registering the " <>
        "completion was refused: #{inspect(reason)} — the durable record holds the " <>
        "verdict; re-apply manually if it should still stand"
    )

    {:error, {:apply_refused, reason}}
  end

  defp fetch_passed(pipelines, pipeline_id) do
    case PipelineServer.get(pipelines, pipeline_id) do
      %Pipeline{kind: @kind, status: :passed, enacted_at: nil} = p -> {:ok, p}
      %Pipeline{kind: kind} when kind != @kind -> {:error, :not_a_work_complete_pipeline}
      %Pipeline{enacted_at: at} when not is_nil(at) -> {:error, :already_enacted}
      %Pipeline{status: status} -> {:error, {:not_passed, status}}
      nil -> {:error, :not_found}
    end
  end

  @stale_withdrawer "system:work_completion-ttl"

  @spec tick(keyword()) :: %{
          required(:enacted | :withdrawn | :examined) => non_neg_integer(),
          optional(:reopened | :deadlocked | :second_round | :collapsed) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick(opts \\ []) do
    pipelines = pipelines_server(opts)
    mine = pipelines |> PipelineServer.list() |> Enum.filter(&(&1.kind == @kind))

    enacted =
      mine
      |> Enum.filter(fn p -> p.status == :passed and is_nil(p.enacted_at) end)
      |> Enum.count(fn p -> match?({:ok, _}, enact(p.id, opts)) end)

    now = Keyword.get(opts, :now, DateTime.utc_now())
    ttl = stale_seconds()

    {stale, live} =
      mine |> Enum.filter(&(&1.status == :open)) |> Enum.split_with(&stale?(&1, now, ttl))

    withdrawn =
      Enum.count(stale, fn p ->
        case PipelineServer.withdraw(
               pipelines,
               p.id,
               @stale_withdrawer,
               stale_reason(p, ttl, opts)
             ) do
          {:ok, _} ->
            note_unanswered(p, opts)
            true

          _ ->
            false
        end
      end)

    {deadlocked, live} = split_deadlocked(live, opts)

    {owed_round, to_close} =
      Enum.split_with(deadlocked, fn {p, info} -> second_round_due?(p, info, opts) end)

    second_rounds =
      Enum.count(owed_round, fn {p, info} ->
        match?({:ok, _}, open_second_round(p, info, opts))
      end)

    closed =
      Enum.count(to_close, fn {p, info} -> match?({:ok, _}, close_deadlocked(p, info, opts)) end)

    outcomes = Enum.map(live, &reissue_if_unreachable(&1, opts))
    reopened = Enum.count(outcomes, &match?({:ok, _}, &1))
    collapsed = Enum.count(outcomes, &match?({:collapsed, _}, &1))

    %{
      examined: length(mine),
      enacted: enacted,
      withdrawn: withdrawn,
      reopened: reopened,
      deadlocked: closed,
      second_round: second_rounds,
      collapsed: collapsed
    }
  rescue
    e ->
      Logger.warning("[work_completion] tick failed: #{Exception.message(e)}")
      %{enacted: 0, withdrawn: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[work_completion] tick failed: #{inspect(reason)}")
      %{enacted: 0, withdrawn: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  @reissue_withdrawer "system:roster-escalation"

  @spec reissue_if_unreachable(Pipeline.t(), keyword()) ::
          {:ok, map()} | {:collapsed, map()} | :noop | {:error, term()}
  def reissue_if_unreachable(p, opts \\ [])

  def reissue_if_unreachable(%Pipeline{kind: @kind, status: :open} = p, opts) do
    descriptor = descriptor_of(p)
    base = Map.get(descriptor, "roster", [])

    cond do
      RosterEscalation.mode(opts) == :off -> :noop
      Map.has_key?(descriptor, "escalation") -> :noop
      Map.has_key?(descriptor, "eligibility") -> :noop
      p.positions != [] -> :noop
      not is_list(base) or base == [] -> :noop
      staffed?(base, seat_predicates(opts), Workgroup.min_agentic()) -> :noop
      true -> reissue(p, descriptor, base, opts)
    end
  end

  def reissue_if_unreachable(_p, _opts), do: :noop

  defp reissue(p, descriptor, base, opts) do
    pipelines = pipelines_server(opts)
    scope = p.subject["scope"]
    group_id = p.subject["group"]

    levels =
      Keyword.get_lazy(opts, :levels, fn ->
        case group_id do
          nil -> RosterEscalation.levels_for(%{actors: base})
          _ -> RosterEscalation.levels_for(%{planes: group_planes(group_id, opts)})
        end
      end)

    scope_desc = %{descriptor: descriptor, member?: fn a -> a in base end}

    reopen_opts =
      opts
      |> Keyword.put(:levels, levels)
      |> Keyword.put(:summary, p.subject["summary"])
      |> Keyword.put(:why, p.subject["why"])

    case open_pipeline(scope, p.proposed_by, base, scope_desc, reopen_opts, group_id) do
      {:error, {:vote_collapse, info}} ->
        with {:ok, _} <-
               PipelineServer.withdraw(
                 pipelines,
                 p.id,
                 @reissue_withdrawer,
                 "its roster (#{Enum.join(base, ", ")}) has #{info.judging} judging seat(s) against a floor of " <>
                   "#{info.floor}, and widening to every aggregation level found no more: vote collapse " <>
                   "(#{info.reason}), filed on the audit docket"
               ) do
          {:collapsed, %{withdrawn: p.id, reason: info.reason}}
        end

      {:error, _} = error ->
        error

      {:ok, fresh} ->
        reissue_withdraw(pipelines, p, base, fresh)
    end
  rescue
    e -> {:error, {:reissue_failed, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:reissue_failed, reason}}
  end

  defp reissue_withdraw(pipelines, p, base, fresh) do
    with {:ok, _} <-
           PipelineServer.withdraw(
             pipelines,
             p.id,
             @reissue_withdrawer,
             "its roster (#{Enum.join(base, ", ")}) was not staffed — fewer judging seats than the floor, or an " <>
               "even electorate that an honest split could tie; reopened as #{fresh.id} over the same roster " <>
               "widened by random sample from the next aggregation level"
           ) do
      Logger.info("[work_completion] #{p.id} reopened as #{fresh.id} with a widened electorate")
      {:ok, %{withdrawn: p.id, opened: fresh.id}}
    end
  end

  @deadlock_withdrawer "system:work_completion-deadlock"

  @spec deadlock(Pipeline.t(), keyword()) :: :live | {:deadlocked, map()}
  def deadlock(p, opts \\ [])

  def deadlock(
        %Pipeline{
          kind: @kind,
          status: :open,
          positions: [_ | _],
          threshold: {:quorum, %{rule: :simple_majority, required: r}}
        } = p,
        opts
      ) do
    t = Pipeline.tally(p)
    castable = castable_seats(p, opts)

    owed =
      if second_round_open?(p, opts),
        do: Enum.filter(p.second_round.members, &Pipeline.owes_second_round?(p, &1)),
        else: []

    uncast = Enum.uniq((castable -- Map.keys(t.effective)) ++ owed)
    u = length(uncast)

    if t.assent + u < r and t.dissent + u < r do
      cause = if t.abstain > 0, do: :abstention, else: :split
      abstainers = for {a, %{stance: :abstain}} <- t.effective, a in castable, do: a
      k = length(abstainers)

      {:deadlocked,
       %{
         cause: cause,
         assent: t.assent,
         dissent: t.dissent,
         abstain: t.abstain,
         uncast: uncast,
         required: r,
         abstainers: Enum.sort(abstainers),
         movable_by_abstainers: t.assent + u + k >= r or t.dissent + u + k >= r,
         second_round: if(p.second_round, do: :held, else: :none)
       }}
    else
      :live
    end
  end

  def deadlock(_p, _opts), do: :live

  defp castable_seats(p, opts) do
    descriptor = descriptor_of(p)

    case descriptor do
      %{"eligibility" => %{"castable" => castable}} when is_list(castable) ->
        castable

      _ ->
        may_cast? =
          Keyword.get(opts, :eligible?, fn id ->
            RosterEscalation.seat_class(id, Keyword.take(opts, [:soul_reader])) != :uncastable
          end)

        descriptor
        |> Map.get("roster", [])
        |> List.wrap()
        |> Enum.filter(&is_binary/1)
        |> Enum.filter(may_cast?)
    end
  end

  defp split_deadlocked(live, opts) do
    mode =
      Keyword.get(
        opts,
        :work_complete_deadlock,
        Application.get_env(:crane, :work_complete_deadlock_mode, :close)
      )

    if mode == :off or RosterEscalation.mode(opts) == :off do
      {[], live}
    else
      Enum.reduce(live, {[], []}, fn p, {dead, alive} ->
        case deadlock(p, opts) do
          {:deadlocked, info} -> {dead ++ [{p, info}], alive}
          :live -> {dead, alive ++ [p]}
        end
      end)
    end
  end

  defp close_deadlocked(p, info, opts) do
    reason =
      case info.cause do
        :split ->
          "honest split: #{info.assent} assent, #{info.dissent} dissent, #{info.required} needed, and no seat " <>
            "left that could move it" <>
            second_round_clause(p, info) <>
            " — the question did not pass (normal functioning, not a collapse)"

        :abstention ->
          "deadlocked by abstention: #{info.assent} assent, #{info.dissent} dissent, #{info.abstain} abstain, " <>
            "#{info.required} needed, and no seat left that could move it" <>
            second_round_clause(p, info) <>
            " — vote collapse, filed on the audit docket"
      end

    with {:ok, _} = ok <-
           PipelineServer.withdraw(pipelines_server(opts), p.id, @deadlock_withdrawer, reason) do
      if info.cause == :abstention do
        RosterEscalation.note_collapse(
          %{
            principal: p.proposed_by,
            kind: to_string(@kind),
            scope: to_string(p.subject["scope"]),
            pipeline: p.id,
            reason: "abstention",
            tally: Map.take(info, [:assent, :dissent, :abstain, :required]),
            roster: Map.get(descriptor_of(p), "roster", [])
          }
          |> put_present(:second_round, second_round_note(p)),
          Keyword.take(opts, [:docket])
        )
      end

      Logger.info("[work_completion] #{p.id} withdrawn as deadlocked (#{info.cause})")
      ok
    end
  end

  @second_round_opener "system:work_completion-second-round"

  @spec second_round_mode(keyword()) :: :enact | :off
  def second_round_mode(opts \\ []) do
    case Keyword.get(
           opts,
           :second_round_mode,
           Application.get_env(:crane, :work_complete_second_round_mode, :enact)
         ) do
      :off -> :off
      _ -> :enact
    end
  end

  @spec second_round_seconds() :: pos_integer()
  def second_round_seconds,
    do: Application.get_env(:crane, :work_complete_second_round_seconds, 24 * 3600)

  defp second_round_due?(
         %Pipeline{second_round: nil},
         %{cause: :abstention, abstainers: [_ | _], movable_by_abstainers: true},
         opts
       ),
       do: second_round_mode(opts) == :enact

  defp second_round_due?(_p, _info, _opts), do: false

  defp second_round_open?(%Pipeline{second_round: %{until: until}}, opts) when is_binary(until) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    case DateTime.from_iso8601(until) do
      {:ok, at, _} -> DateTime.compare(now, at) == :lt
      _ -> false
    end
  end

  defp second_round_open?(%Pipeline{second_round: %{}}, _opts), do: true
  defp second_round_open?(_p, _opts), do: false

  defp open_second_round(p, info, opts) do
    server = pipelines_server(opts)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    until = now |> DateTime.add(second_round_seconds(), :second) |> DateTime.to_iso8601()

    with {:ok, p2} <-
           PipelineServer.open_second_round(server, p.id, info.abstainers, @second_round_opener,
             until: until
           ) do
      woken =
        Keyword.get(opts, :wake_second_round, &Crane.Governance.Wake.wake_second_round/2).(
          p2,
          server
        )

      Logger.info(
        "[work_completion] #{p.id} deadlocked by abstention (#{info.assent} assent, #{info.dissent} dissent, " <>
          "#{info.abstain} abstain, #{info.required} needed): second round over #{Enum.join(info.abstainers, ", ")} " <>
          "until #{until}, abstention not allowed; woke #{inspect(woken)}"
      )

      {:ok, p2}
    end
  rescue
    e -> {:error, {:second_round_failed, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:second_round_failed, reason}}
  end

  defp second_round_clause(%Pipeline{second_round: %{members: members}} = p, _info) do
    still = Enum.filter(members, &Pipeline.owes_second_round?(p, &1))

    case still do
      [] ->
        ", after a second round over the abstainers (#{Enum.join(members, ", ")}), every one of whom took a side"

      _ ->
        ", after a second round over the abstainers (#{Enum.join(members, ", ")}); no answer from #{Enum.join(still, ", ")}"
    end
  end

  defp second_round_clause(_p, _info), do: ""

  defp second_round_note(%Pipeline{second_round: %{members: m, until: until}} = p),
    do: %{
      members: m,
      until: until,
      unanswered: Enum.filter(m, &Pipeline.owes_second_round?(p, &1))
    }

  defp second_round_note(_p), do: nil

  defp note_unanswered(p, opts) do
    case descriptor_of(p) do
      %{"eligibility" => %{"castable" => castable}} = d ->
        spoken = p |> Pipeline.tally() |> Map.get(:effective) |> Map.keys()

        RosterEscalation.note_collapse(
          %{
            principal: p.proposed_by,
            kind: to_string(@kind),
            scope: to_string(p.subject["scope"]),
            pipeline: p.id,
            reason: "unanswered",
            silent: castable -- spoken,
            roster: Map.get(d, "roster", [])
          },
          Keyword.take(opts, [:docket])
        )

      _ ->
        :ok
    end
  end

  defp descriptor_of(%Pipeline{scope: %{descriptor: d}}) when is_map(d), do: d
  defp descriptor_of(_), do: %{}

  defp group_planes(group_id, opts) do
    case GroupsServer.get(groups_server(opts), group_id) do
      %{planes: planes} when is_list(planes) -> planes
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("work_completion.group_planes", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("work_completion.group_planes", {:exit, reason})
      []
  end

  @spec stale_seconds() :: pos_integer()
  def stale_seconds, do: Application.get_env(:crane, :work_complete_stale_seconds, 7 * 24 * 3600)

  @spec stale?(Pipeline.t(), DateTime.t(), pos_integer()) :: boolean()
  def stale?(%Pipeline{status: :open, kind: @kind} = p, now, ttl) do
    last = last_activity(p)

    case DateTime.from_iso8601(last) do
      {:ok, at, _} -> DateTime.diff(now, at, :second) > ttl
      _ -> false
    end
  end

  def stale?(_, _, _), do: false

  defp last_activity(%Pipeline{positions: [], proposed_at: at}), do: to_string(at)

  defp last_activity(%Pipeline{positions: positions}) do
    positions |> Enum.map(&to_string(&1.at)) |> Enum.max()
  end

  defp stale_reason(p, ttl, opts) do
    active? = Keyword.get(opts, :active_fun, &JobQueue.active_in_scope?/1)

    scope_state =
      try do
        if active?.(p.subject["scope"]), do: "still active", else: "quiescent"
      rescue
        _ -> "unknown"
      catch
        :exit, _ -> "unknown"
      end

    "no position within #{ttl}s (automatic withdrawal window); " <>
      "#{length(p.positions)} position(s) cast; scope #{scope_state} at withdrawal"
  end

  @spec status(term(), keyword()) ::
          :in_progress | {:complete, :work_in_process | :quiescent, map()}
  def status(scope, opts \\ []) do
    case PhaseState.completion(phase_server(opts), scope) do
      nil ->
        :in_progress

      registration ->
        active? = Keyword.get(opts, :active_fun, &JobQueue.active_in_scope?/1)

        if active?.(scope) do
          {:complete, :work_in_process, registration}
        else
          {:complete, :quiescent, registration}
        end
    end
  end

  @spec maybe_propose_on_rollover(term(), keyword()) :: {:ok, Pipeline.t()} | :noop
  def maybe_propose_on_rollover(scope, opts \\ []) do
    opts =
      Keyword.put_new(
        opts,
        :why,
        "the scope's phase cycle rolled over (all five phases marked) — the control law's hint that the work " <>
          "may be done, never a finding that it is. Judge from the scope's own record: what it was asked, " <>
          "what it did, how it ended"
      )

    case reask_hold(scope, opts) do
      {:hold, held} ->
        note_reask_held(scope, held, opts)
        :noop

      :ok ->
        case propose_completion(scope, @system_proposer, opts) do
          {:ok, pipeline} ->
            Logger.info(
              "[work_completion] cycle rollover opened completion ballot #{pipeline.id} " <>
                "for scope #{scope}"
            )

            {:ok, pipeline}

          {:error, _reason} ->
            :noop
        end
    end
  rescue
    _ -> :noop
  catch
    _, _ -> :noop
  end

  @spec reask_seconds() :: non_neg_integer()
  def reask_seconds do
    case Application.get_env(:crane, :work_complete_reask_seconds, 0) do
      n when is_integer(n) and n > 0 -> n
      _ -> 0
    end
  end

  @spec reask_hold(term(), keyword()) :: :ok | {:hold, map()}
  def reask_hold(scope, opts \\ []) do
    wait = Keyword.get(opts, :reask_seconds, reask_seconds())

    if is_integer(wait) and wait > 0 do
      key = scope |> to_string() |> String.replace_prefix("job:", "")
      now = Keyword.get(opts, :now, DateTime.utc_now())

      last =
        pipelines_server(opts)
        |> PipelineServer.list()
        |> Enum.filter(fn p ->
          p.kind == @kind and is_map(p.subject) and
            p.subject["scope"] |> to_string() |> String.replace_prefix("job:", "") == key
        end)
        |> Enum.max_by(&to_string(&1.proposed_at), fn -> nil end)

      with %Pipeline{status: :rejected} <- last,
           since when is_integer(since) <-
             Crane.Governance.AskedBefore.seconds_between(
               Crane.Governance.AskedBefore.settled_at(last),
               DateTime.to_iso8601(now)
             ),
           true <- since < wait do
        {:hold, %{rejected: last.id, seconds_since: since, wait_seconds: wait}}
      else
        _ -> :ok
      end
    else
      :ok
    end
  rescue
    e ->
      Crane.FailSoft.record("work_completion.reask_hold", e)
      :ok
  catch
    kind, reason ->
      Crane.FailSoft.record("work_completion.reask_hold", {kind, reason})
      :ok
  end

  defp note_reask_held(scope, held, opts) do
    append = Keyword.get(opts, :append, &Crane.EventLog.append/3)

    append.(
      "governance:work_completion",
      "work_complete_reask_held",
      Crane.JsonSafe.sanitize(Map.put(held, :scope, to_string(scope)))
    )

    :ok
  rescue
    e ->
      Crane.FailSoft.record("work_completion.note_reask_held", e)
      :ok
  catch
    kind, reason ->
      Crane.FailSoft.record("work_completion.note_reask_held", {kind, reason})
      :ok
  end

  defp check_not_complete(scope, opts) do
    case PhaseState.completion(phase_server(opts), scope) do
      nil -> :ok
      _ -> {:error, :already_complete}
    end
  rescue
    e -> {:error, {:phase_state_unavailable, Exception.message(e)}}
  catch
    :exit, _ -> {:error, :phase_state_unavailable}
  end

  defp check_no_open_pipeline(scope, opts) do
    scope_str = to_string(scope)

    pipelines_server(opts)
    |> PipelineServer.list()
    |> Enum.find(fn p ->
      p.kind == @kind and p.status == :open and p.subject["scope"] == scope_str
    end)
    |> case do
      nil -> :ok
      p -> {:error, {:vote_already_open, p.id}}
    end
  rescue
    e -> {:error, {:pipelines_unavailable, Exception.message(e)}}
  catch
    :exit, _ -> {:error, :pipelines_unavailable}
  end

  defp participants(scope, opts) do
    phase_server(opts)
    |> PhaseState.phases(scope)
    |> Enum.reject(fn {actor, mark} -> self_mark?(actor, mark) end)
    |> Enum.map(&elem(&1, 0))
  rescue
    e ->
      Crane.FailSoft.record("work_completion.participants", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("work_completion.participants", {:exit, reason})
      []
  end

  defp self_mark?(actor, %{evidence: %{context_ref: %{job_id: job_id}}}) when is_binary(job_id),
    do: actor == job_id

  defp self_mark?(_actor, _mark), do: false

  defp fetch_group(group_id, opts) do
    case GroupsServer.get(groups_server(opts), group_id) do
      nil -> {:error, {:unknown_group, group_id}}
      %{status: status} = group when status in [:open, :dormant] -> {:ok, group}
      %{status: status} -> {:error, {:group_not_live, status}}
    end
  rescue
    e -> {:error, {:groups_unavailable, Exception.message(e)}}
  catch
    :exit, _ -> {:error, :groups_unavailable}
  end

  defp check_member(group, actor) do
    if actor in group.members, do: :ok, else: {:error, {:not_a_member, actor}}
  end

  defp check_group_in_scope(group, scope, opts) do
    case participants(scope, opts) do
      [] ->
        {:error, :no_participants}

      participants ->
        if Enum.any?(group.members, &(&1 in participants)) do
          :ok
        else
          {:error, {:group_not_in_scope, group.id}}
        end
    end
  end

  defp check_sitting_leader(group_id, actor, opts) do
    case GroupsServer.leader_of(groups_server(opts), group_id) do
      ^actor -> :ok
      nil -> {:error, :no_leader}
      leader -> {:error, {:not_the_leader, leader}}
    end
  end

  defp note_activity(group_id, opts) do
    GroupsServer.note_activity(groups_server(opts), group_id)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp pipelines_server(opts), do: Keyword.get(opts, :pipelines, PipelineServer)
  defp groups_server(opts), do: Keyword.get(opts, :groups, GroupsServer)
  defp phase_server(opts), do: Keyword.get(opts, :phase_state, Crane.PhaseState)
end
