# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Workshop.Server do
  @moduledoc """
  Runs one workshop as a gen_statem process registered under its workshop id, moving it
  through proposing, reviewing, converging and deciding rounds. Each round launches jobs for
  the members it calls on, follows their outcomes by polling, and advances once the round is
  complete or its deadline passes. Member actions are checked and recorded as contributions,
  declines, reviews or a final pick. In deciding, the final product is submitted to the
  evolution ledger, and the workshop closes with an outcome: enacted changes bond their
  members, and other outcomes release holds and dissolve the group.
  - act/4 accepts the actions contribute, decline, critique and finalize.
  - child_spec/1 and start_link/1 register the process under its workshop id.
  - Timing and limits come from Workshop.params/0, including round_ms, decision_ms and
    max_jobs.
  - The opts keyword can override launch_fn, propose_fn, change_fn and bond_fn.
  """

  @behaviour :gen_statem

  require Logger

  alias Crane.Workshop
  alias Crane.Workshop.Goal

  @poll_ms 5_000

  def child_spec({record, opts}) do
    %{
      id: {__MODULE__, record["id"]},
      start: {__MODULE__, :start_link, [{record, opts}]},
      restart: :transient,
      type: :worker
    }
  end

  def start_link({record, opts}),
    do: :gen_statem.start_link(via(record["id"]), __MODULE__, {record, opts}, [])

  @doc false
  def via(id), do: {:via, Registry, {Crane.Workshop.Registry, id}}

  def whereis(id) do
    case Registry.lookup(Crane.Workshop.Registry, id) do
      [{pid, _}] -> if Process.alive?(pid), do: pid
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def act(id, actor, action, args \\ %{}) do
    :gen_statem.call(via(id), {:act, actor, action, args}, 15_000)
  catch
    :exit, _ -> {:error, :not_running}
  end

  def job_finished(id, job_id, result), do: cast(id, {:job_finished, job_id, result})

  def change(id, change), do: cast(id, {:change, change})

  defp cast(id, msg) do
    case whereis(id) do
      nil -> :ok
      pid -> :gen_statem.cast(pid, msg)
    end
  end

  @impl true
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl true
  def init({record, opts}) do
    opts = Workshop.with_env(opts)

    w =
      case Workshop.get(record["id"]) do
        %{"state" => s} = projected when s != "closed" -> projected
        _ -> record
      end

    case w["state"] do
      "convening" ->
        {:ok, :proposing, %{w: w, opts: opts, resumed?: false}}

      s when s in ["proposing", "reviewing", "converging", "deciding"] ->
        {:ok, String.to_existing_atom(s), %{w: w, opts: opts, resumed?: true}}

      _ ->
        :ignore
    end
  end

  @impl true
  def handle_event(:enter, _old, state, data)
      when state in [:proposing, :reviewing, :converging] do
    round = Atom.to_string(state)

    if data.resumed? and data.w["state"] == round,
      do: resume_round(round, %{data | resumed?: false}),
      else: start_round(round, %{data | resumed?: false})
  end

  def handle_event(:enter, _old, :deciding, data) do
    if data.resumed? and data.w["state"] == "deciding" and is_binary(data.w["change_id"]),
      do: resume_deciding(%{data | resumed?: false}),
      else: enter_deciding(%{data | resumed?: false})
  end

  def handle_event(:state_timeout, :round_over, state, data), do: advance(state, data)

  def handle_event(:state_timeout, :decision_over, :deciding, data) do
    close(
      data,
      "unmet",
      "the product waited #{Workshop.params().decision_hours} h at its door without a decision"
    )
  end

  def handle_event(:cast, {:job_finished, job_id, result}, state, data) do
    w = data.w

    case Enum.find(w["jobs"], &(&1["job_id"] == job_id and &1["ended"] != true)) do
      nil ->
        :keep_state_and_data

      job ->
        data =
          record(data, "workshop_job_ended", %{
            "job_id" => job_id,
            "actor" => job["actor"],
            "round" => job["round"],
            "ending" => ending_for(w, job),
            "status" => job_status(result)
          })

        if job["round"] == Atom.to_string(state) and
             Workshop.round_complete?(data.w, job["round"]),
           do: advance(state, data),
           else: {:keep_state, data}
    end
  end

  def handle_event(:cast, {:change, change}, :deciding, data) do
    cid = Workshop.field(change, :id)

    if is_binary(data.w["change_id"]) and is_binary(cid) and cid != data.w["change_id"] do
      :keep_state_and_data
    else
      case terminal(change) do
        nil -> :keep_state_and_data
        {outcome, reason} -> close(data, outcome, reason)
      end
    end
  end

  def handle_event({:call, from}, {:act, actor, action, args}, _state, data) do
    case Workshop.check_act(data.w, actor, action, args) do
      :ok -> apply_act(from, actor, action, args, data)
      {:error, reason} -> {:keep_state_and_data, [{:reply, from, {:error, reason, data.w}}]}
    end
  end

  def handle_event({:call, from}, _other, _state, data),
    do: {:keep_state_and_data, [{:reply, from, {:error, :unknown_call, data.w}}]}

  def handle_event(_type, _msg, _state, _data), do: :keep_state_and_data

  defp start_round(round, data) do
    p = Workshop.params()
    ms = p.round_ms
    deadline = DateTime.add(Workshop.now(data.opts), ms, :millisecond)

    data =
      record(data, "workshop_state_entered", %{
        "state" => round,
        "deadline" => Workshop.iso(deadline)
      })

    data =
      case round do
        "proposing" ->
          declare_cascade(data, p.max_jobs)
          launch(data, round, [data.w["convener"] | Workshop.invited_ids(data.w)])

        "reviewing" ->
          data = seat_adversary(data)
          w = data.w

          authors =
            w["proposals"]
            |> Enum.map(& &1["by"])
            |> Enum.filter(&(Workshop.reviewable(w, &1) != []))

          launch(data, round, authors ++ List.wrap(Workshop.adversary_of(w)))

        "converging" ->
          launch(data, round, [data.w["convener"]])
      end

    {:keep_state, data,
     [{:state_timeout, if(Workshop.round_complete?(data.w, round), do: 0, else: ms), :round_over}]}
  end

  defp resume_round(round, data) do
    data.w
    |> Workshop.round_jobs(round)
    |> Enum.reject(&(&1["ended"] == true))
    |> Enum.each(&follow(data, &1["job_id"]))

    ms = Workshop.params().round_ms

    {:keep_state, data,
     [{:state_timeout, if(Workshop.round_complete?(data.w, round), do: 0, else: ms), :round_over}]}
  end

  defp advance(:proposing, data) do
    data = end_unended(data, "proposing")

    if data.w["proposals"] == [],
      do:
        close(
          data,
          "unmet",
          "no proposals: every member declined or ended without contributing (#{declined_summary(data.w)})"
        ),
      else: {:next_state, :reviewing, data}
  end

  defp advance(:reviewing, data), do: {:next_state, :converging, end_unended(data, "reviewing")}

  defp advance(:converging, data) do
    data = end_unended(data, "converging")
    w = data.w

    cond do
      is_map(w["final"]) ->
        {:next_state, :deciding, data}

      (leader = Workshop.runtime_leader(w)) != nil ->
        prop = Workshop.proposal(w, leader)

        final = %{
          "proposal" => leader,
          "product" => prop["product"],
          "sha256" => prop["sha256"],
          "by" => "runtime",
          "summary" => "the convener did not finalise; #{leader} led the tally"
        }

        {:next_state, :deciding, record(data, "workshop_finalized", %{"final" => final})}

      true ->
        close(
          data,
          "unmet",
          "the convener did not finalise and no proposal led with at least 2 sound and no flawed review"
        )
    end
  end

  defp advance(_state, _data), do: :keep_state_and_data

  defp end_unended(data, round) do
    data.w
    |> Workshop.round_jobs(round)
    |> Enum.reject(&(&1["ended"] == true))
    |> Enum.reduce(data, fn job, data ->
      record(data, "workshop_job_ended", %{
        "job_id" => job["job_id"],
        "actor" => job["actor"],
        "round" => round,
        "ending" => "round_over:" <> ending_for(data.w, job),
        "status" => "running at the round's end"
      })
    end)
  end

  defp seat_adversary(data) do
    adv = Workshop.adversarial_seat()
    w = data.w
    soul_fn = Keyword.get(data.opts, :soul_fn, &Crane.ExpertiseDirectoryServer.get_soul/1)

    cond do
      not is_binary(adv) or adv in Workshop.member_ids(w) ->
        data

      not Workshop.judging?(adv, fn id -> safe(fn -> soul_fn.(id) end, nil) end) ->
        data

      true ->
        Workshop.join_group(w, adv, data.opts)
        record(data, "workshop_member_joined", %{"actor" => adv, "role" => "adversarial"})
    end
  end

  defp enter_deciding(data) do
    p = Workshop.params()
    deadline = DateTime.add(Workshop.now(data.opts), p.decision_ms, :millisecond)

    data =
      record(data, "workshop_state_entered", %{
        "state" => "deciding",
        "deadline" => Workshop.iso(deadline)
      })

    w = data.w
    by = Workshop.final_author(w)

    ctx = %{
      by: by,
      trace: w["trace_id"],
      workshop: w["id"],
      expected_sha: get_in(w, ["final", "sha256"]),
      signers: Workshop.signers(w),
      adversarial_seat: Workshop.adversary_of(w),
      convener: w["convener"],
      members: Workshop.member_ids(w)
    }

    propose_fn = Keyword.get(data.opts, :propose_fn, &Crane.Evolution.Ledger.propose/2)
    door = get_in(w, ["final", "product", "door"])

    case safe(
           fn -> propose_fn.(w["final"]["product"], ctx) end,
           {:error, :raised, "the ledger raised"}
         ) do
      {:ok, change} ->
        data =
          record(data, "workshop_proposed", %{
            "change_id" => Workshop.field(change, :id),
            "status" => to_string(Workshop.field(change, :status))
          })

        case terminal(change) do
          nil -> {:keep_state, data, [{:state_timeout, p.decision_ms, :decision_over}]}
          {outcome, reason} -> close(data, outcome, reason)
        end

      {:error, reason, hint} when reason in [:changed_since_review, :unreviewed] ->
        data =
          record(data, "workshop_refused_at_door", %{
            "reason" => to_string(reason),
            "hint" => Workshop.clip(to_string(hint), 400),
            "expected_sha" => get_in(w, ["final", "sha256"])
          })

        close(data, "rejected", "the ledger refused the product (#{reason}): #{hint}")

      {:error, reason, hint} ->
        close(data, "rejected", "the #{door} door refused the product (#{reason}): #{hint}")

      other ->
        close(data, "rejected", "the ledger refused the product: #{Workshop.short(other)}")
    end
  end

  defp resume_deciding(data) do
    change_fn = Keyword.get(data.opts, :change_fn, &Crane.Evolution.Ledger.get/1)

    case safe(fn -> change_fn.(data.w["change_id"]) end, nil)
         |> then(&(is_map(&1) && terminal(&1))) do
      {outcome, reason} ->
        close(data, outcome, reason)

      _ ->
        left =
          case DateTime.from_iso8601(to_string(get_in(data.w, ["deadlines", "deciding"]))) do
            {:ok, dt, _} -> max(DateTime.diff(dt, Workshop.now(data.opts), :millisecond), 0)
            _ -> Workshop.params().decision_ms
          end

        {:keep_state, data, [{:state_timeout, left, :decision_over}]}
    end
  end

  defp terminal(change) do
    status = to_string(Workshop.field(change, :status))
    note = Workshop.field(change, :note)
    tail = if is_binary(note) and note != "", do: ": " <> Workshop.clip(note, 200), else: ""

    cond do
      status in ["verified", "read_back"] ->
        {"enacted", "its door passed it and the change was enacted and verified (#{status})"}

      status in ["rejected", "failed", "reverted"] ->
        {"rejected", "its door ended it #{status}" <> tail}

      status == "lapsed" ->
        {"unmet", "its door's decision lapsed" <> tail}

      status == "observed" ->
        {"unmet",
         "evolution is in observe mode: the change was recorded as observed and nothing was opened"}

      true ->
        nil
    end
  end

  defp apply_act(from, actor, :contribute, args, data) do
    w = data.w
    existing = Workshop.proposal_by(w, actor)
    new_member? = actor not in Workshop.member_ids(w)

    prop = %{
      "id" => (existing && existing["id"]) || "p#{length(w["proposals"]) + 1}",
      "by" => actor,
      "door" => args["product"]["door"],
      "product" => args["product"],
      "summary" => args["summary"],
      "sha256" => args["sha256"],
      "at" => Workshop.iso(Workshop.now(data.opts))
    }

    data = record(data, "workshop_contributed", %{"proposal" => prop})
    if new_member?, do: Workshop.join_group(data.w, actor, data.opts)
    {:keep_state, data, [{:reply, from, {:ok, data.w}}]}
  end

  defp apply_act(from, actor, :decline, args, data) do
    data = record(data, "workshop_declined", %{"actor" => actor, "why" => args["why"]})
    {:keep_state, data, [{:reply, from, {:ok, data.w}}]}
  end

  defp apply_act(from, actor, :critique, args, data) do
    review = %{
      "by" => actor,
      "proposal" => args["proposal"],
      "verdict" => args["verdict"],
      "note" => args["note"],
      "unreasoned" => not Workshop.reasoned?(args["note"]),
      "at" => Workshop.iso(Workshop.now(data.opts))
    }

    data = record(data, "workshop_reviewed", %{"review" => review})
    {:keep_state, data, [{:reply, from, {:ok, data.w}}]}
  end

  defp apply_act(from, actor, :finalize, args, data) do
    w = data.w

    final =
      case args["proposal"] do
        pid when is_binary(pid) ->
          prop = Workshop.proposal(w, pid)

          %{
            "proposal" => pid,
            "product" => prop["product"],
            "sha256" => prop["sha256"],
            "by" => actor,
            "summary" => args["summary"]
          }

        _ ->
          %{
            "merged" => true,
            "product" => args["product"],
            "sha256" => args["sha256"],
            "by" => actor,
            "summary" => args["summary"]
          }
      end

    data = record(data, "workshop_finalized", %{"final" => final})
    :gen_statem.reply(from, {:ok, data.w})
    {:next_state, :deciding, data}
  end

  defp close(data, outcome, reason) do
    w = data.w

    summary = %{
      "proposals" => length(w["proposals"]),
      "reviews" => length(w["reviews"]),
      "declined" => length(w["declined"]),
      "final" => w["final"] && Map.take(w["final"], ["proposal", "merged", "by", "sha256"]),
      "change_id" => w["change_id"],
      "jobs" =>
        Map.new(Workshop.rounds(), fn r ->
          {r,
           w
           |> Workshop.round_jobs(r)
           |> Enum.map(&%{"actor" => &1["actor"], "ending" => &1["ending"]})}
        end)
    }

    data =
      record(data, "workshop_closed", %{
        "outcome" => outcome,
        "reason" => reason,
        "closed_at" => Workshop.iso(Workshop.now(data.opts)),
        "summary" => summary
      })

    if outcome == "enacted" do
      bond_pairs(data)
    else
      Workshop.release_hold(data.w, outcome, data.opts)
    end

    Workshop.dissolve_group(data.w, data.opts, outcome)
    {:stop, :normal, data}
  end

  defp bond_pairs(data) do
    bond_fn =
      Keyword.get(data.opts, :bond_fn, &Crane.ExpertiseDirectoryServer.record_interaction/2)

    members =
      data.w |> Workshop.member_ids() |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort()

    for {a, i} <- Enum.with_index(members), b <- Enum.drop(members, i + 1) do
      safe(fn -> bond_fn.(a, b) end, :ok)
    end

    :ok
  end

  defp launch(data, round, actors) do
    p = Workshop.params()
    launch_fn = Keyword.get(data.opts, :launch_fn, &default_launch/1)
    already = data.w |> Workshop.round_jobs(round) |> Enum.map(& &1["actor"])

    actors
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.reject(&(&1 in already))
    |> Enum.reduce(data, fn actor, data ->
      if Workshop.launched(data.w) >= p.max_jobs do
        record(data, "workshop_job_skipped", %{
          "actor" => actor,
          "round" => round,
          "reason" => "job_cap",
          "cap" => p.max_jobs
        })
      else
        payload = job_payload(data.w, actor, round, data.opts)

        case safe(fn -> launch_fn.(payload) end, {:error, :raised}) do
          {:ok, job_id} when is_binary(job_id) ->
            data =
              record(data, "workshop_job_launched", %{
                "job_id" => job_id,
                "actor" => actor,
                "round" => round,
                "max_steps" => payload["max_steps"]
              })

            follow(data, job_id)
            data

          other ->
            record(data, "workshop_launch_failed", %{
              "actor" => actor,
              "round" => round,
              "error" => Workshop.short(other)
            })
        end
      end
    end)
  end

  def job_payload(w, actor, round, opts \\ []) do
    id = w["id"]

    channel =
      if w["origin"] == "external", do: "activation_ext", else: Crane.Trace.activation_channel()

    goal =
      apply(Goal, String.to_existing_atom(round), [
        w,
        actor,
        %{now: Workshop.now(opts), roles: roles(w, opts)}
      ])

    %{
      "goal" => goal,
      "max_steps" => Workshop.round_steps(round),
      "channel" => channel,
      "actor_id" => actor,
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: channel},
      "workshop" => %{"id" => id, "round" => round},
      "trace_activation" => %{
        "trace_id" => w["trace_id"],
        "trace_kind" => w["trace_kind"],
        "activation" => true,
        "frame" => "workshop:" <> round,
        "workshop" => id
      },
      "correlation_root" => "workshop:" <> id,
      "correlation_id" => "workshop:" <> id
    }
  end

  defp roles(w, opts) do
    role_fn = Keyword.get(opts, :role_fn, &default_role/1)
    ids = Enum.uniq([w["convener"] | Workshop.invited_ids(w)] ++ Workshop.member_ids(w))
    Map.new(ids, &{&1, safe(fn -> role_fn.(&1) end, nil)})
  end

  defp default_role(id) do
    case Crane.ExpertiseDirectoryServer.get_soul(id) do
      soul when is_map(soul) ->
        soul
        |> Workshop.field(:role)
        |> then(&(is_binary(&1) && &1 |> String.split("\n") |> hd()))

      _ ->
        nil
    end
  end

  defp default_launch(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  defp declare_cascade(data, width) do
    f = Keyword.get(data.opts, :cascade_fn, &Crane.CascadeLedger.declare_expectation/2)
    safe(fn -> f.("workshop:" <> data.w["id"], width) end, :ok)
  end

  defp follow(data, job_id) do
    if Keyword.get(data.opts, :follow, true) != false and is_binary(job_id) do
      server = self()
      id = data.w["id"]
      job_fn = Keyword.get(data.opts, :job_fn, &Crane.Governance.SpawnProposal.builder_outcome/1)
      interval = Keyword.get(data.opts, :follow_interval_ms, @poll_ms)
      deadline = System.monotonic_time(:millisecond) + Workshop.params().round_ms + 120_000

      spawn(fn ->
        follower(server, id, job_id, job_fn, interval, deadline, Process.monitor(server))
      end)
    end

    :ok
  end

  defp follower(server, id, job_id, job_fn, interval, deadline, ref) do
    r = safe(fn -> job_fn.(job_id) end, :running)

    cond do
      r != :running ->
        :gen_statem.cast(server, {:job_finished, job_id, r})

      System.monotonic_time(:millisecond) > deadline ->
        :gen_statem.cast(server, {:job_finished, job_id, :timeout})

      true ->
        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          interval -> follower(server, id, job_id, job_fn, interval, deadline, ref)
        end
    end
  end

  defp ending_for(w, %{"actor" => actor, "round" => round}) do
    case round do
      "proposing" ->
        cond do
          Workshop.proposal_by(w, actor) -> "contributed"
          Enum.any?(w["declined"], &(&1["actor"] == actor)) -> "declined"
          true -> "no_act"
        end

      "reviewing" ->
        if Enum.any?(w["reviews"], &(&1["by"] == actor)), do: "reviewed", else: "no_act"

      "converging" ->
        if is_map(w["final"]) and w["final"]["by"] == actor, do: "finalized", else: "no_act"

      _ ->
        "no_act"
    end
  end

  defp job_status({:done, status, _}), do: to_string(status)
  defp job_status(:timeout), do: "timeout"
  defp job_status(other), do: Workshop.short(other) |> String.slice(0, 80)

  defp declined_summary(w) do
    endings =
      w |> Workshop.round_jobs("proposing") |> Enum.map(&"#{&1["actor"]}: #{&1["ending"]}")

    if endings == [], do: "no job ran", else: Enum.join(endings, ", ")
  end

  defp record(data, type, payload) do
    w = data.w

    payload =
      Map.merge(
        %{
          "id" => w["id"],
          "trace_id" => w["trace_id"],
          "at" => Workshop.iso(Workshop.now(data.opts))
        },
        payload
      )

    w = Workshop.apply_event(w, {type, payload})
    Workshop.emit(data.opts, type, payload)
    Workshop.put(w)
    %{data | w: w}
  end

  defp safe(fun, default) do
    fun.()
  rescue
    e ->
      Crane.FailSoft.record("workshop.server", e)
      default
  catch
    :exit, reason ->
      Crane.FailSoft.record("workshop.server", {:exit, reason})
      default
  end
end
