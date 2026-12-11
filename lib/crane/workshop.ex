# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Workshop do
  @moduledoc """
  Workshop lifecycle state for deliberation among invited actors on a trace. It keeps the
  ETS-backed table of workshops, folds workshop events into current state, and defines the
  rounds and open states a workshop moves through. Convening runs preflight checks, forms a
  group, takes a hold on the trace, and starts a server, or in observe mode only records what
  would happen. It also gates actor actions by state, tallies and selects proposals, and
  canonically hashes finalized products.

  - convene/3 opens a workshop on a trace, honoring the configured mode.
  - preflight/3 checks a trace and convener before creation.
  - get/1, all/0, list_open/0 read workshops from the table.
  - apply_event/2 and fold/1 rebuild state from events.
  - check_act/4 gates each actor action.
  """

  require Logger

  alias Crane.Trace

  @stream "governance:workshops"
  @table :crane_workshops
  @rounds ~w(proposing reviewing converging)
  @open_states ~w(convening proposing reviewing converging deciding)
  @never ~w(engineer operator telegram_operator orchestrator)
  @flawed_note_min 20
  @summary_max 300
  @round_steps %{"proposing" => 10, "reviewing" => 6, "converging" => 8}

  @type t :: map()

  def stream, do: @stream

  def table, do: @table

  def rounds, do: @rounds

  def round_steps(round), do: Map.fetch!(@round_steps, round)

  def flawed_note_min, do: @flawed_note_min

  def params do
    p = Crane.Evolution.params()

    %{
      max_invited: Map.get(p, :workshop_max_invited, 4),
      min_agentic: Map.get(p, :workshop_min_agentic, 3),
      max_jobs: Map.get(p, :workshop_max_jobs, 12),
      max_running: Map.get(p, :workshop_max_running, 2),
      round_seconds: Map.get(p, :workshop_round_seconds, 900),
      decision_hours: Map.get(p, :workshop_decision_hours, 48)
    }
    |> then(
      &Map.merge(&1, %{
        round_ms: trunc(&1.round_seconds * 1000),
        decision_ms: trunc(&1.decision_hours * 3_600_000)
      })
    )
  end

  def adversarial_seat, do: Application.get_env(:crane, :workshop_adversary, "doubt")

  def with_env(opts),
    do: Keyword.merge(Application.get_env(:crane, :workshop_opts, []), opts || [])

  @spec get(String.t()) :: t() | nil
  def get(id) when is_binary(id) do
    case :ets.lookup(@table, id) do
      [{_, w}] -> w
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def get(_), do: nil

  @spec all() :: [t()]
  def all do
    @table
    |> :ets.tab2list()
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort_by(&(&1["opened_at"] || ""), :desc)
  rescue
    e ->
      Crane.FailSoft.record("workshop.all", e)
      []
  end

  @spec for_trace(String.t()) :: t() | nil
  def for_trace(trace_id), do: Enum.find(list_open(), &(&1["trace_id"] == trace_id))

  @spec list_open() :: [t()]
  def list_open, do: Enum.filter(all(), &open?/1)

  @spec running_count() :: non_neg_integer()
  def running_count, do: length(list_open())

  def open?(%{"state" => s}), do: s in @open_states
  def open?(_), do: false

  @spec on_change(map()) :: :ok
  def on_change(change) when is_map(change) do
    case field(change, :workshop) do
      id when is_binary(id) -> Crane.Workshop.Server.change(id, change)
      _ -> :ok
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("workshop.on_change", e)
      :ok
  end

  def on_change(_), do: :ok

  @spec convene(String.t(), String.t() | nil, keyword()) :: {:ok, t()} | {:error, term()}
  def convene(trace_id, convener, opts \\ []) do
    opts = with_env(opts)

    case Keyword.get_lazy(opts, :mode, &Crane.Evolution.mode/0) do
      :enact -> serialized(fn -> do_convene(trace_id, convener, opts) end)
      :observe -> observe(trace_id, convener, opts)
      _ -> {:error, :off}
    end
  rescue
    e ->
      Crane.FailSoft.record("workshop.convene", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("workshop.convene", {:exit, reason})
      {:error, :failed}
  end

  defp serialized(fun) do
    if Process.whereis(Crane.Workshop.Store),
      do: Crane.Workshop.Store.serialize(fun),
      else: fun.()
  end

  defp observe(trace_id, convener, opts) do
    row =
      case preflight(trace_id, convener, Keyword.put(opts, :dry, true)) do
        {:ok, %{trace: t, convener: c, invited: invited}} ->
          %{
            trace_id: trace_id,
            kind: t.kind,
            key: t.key,
            convener: c,
            invited: invited,
            by: by_label(opts),
            would: true
          }

        {:error, reason} ->
          %{
            trace_id: trace_id,
            convener: convener,
            by: by_label(opts),
            would: false,
            refused: reason_label(reason)
          }
      end

    emit(opts, "workshop_would_convene", Map.put(row, :mode, "observe"))
    {:error, :observe}
  end

  defp do_convene(trace_id, convener, opts) do
    with {:ok, %{trace: trace, convener: convener, invited: invited}} <-
           preflight(trace_id, convener, opts) do
      p = params()
      w = new(trace, convener, Keyword.merge(opts, invited: invited))
      id = w["id"]
      holder = "workshop:" <> id
      until = DateTime.add(now(opts), p.round_ms * 3 + p.decision_ms, :millisecond)

      with {:group, :ok} <- {:group, form_group(w, opts)},
           w = %{w | "group_id" => "grp-" <> id},
           {:hold, :ok} <- {:hold, take_hold(trace, holder, until, hold_why(w), opts)} do
        w = %{w | "hold" => %{"holder" => holder, "until" => DateTime.to_iso8601(until)}}
        emit(opts, "workshop_convened", %{"id" => id, "trace_id" => trace_id, "workshop" => w})
        put(w)

        case Keyword.get(opts, :start_fn, &Crane.Workshop.Supervisor.start_server/2).(w, opts) do
          {:ok, _pid} ->
            {:ok, get(id) || w}

          other ->
            close_unstarted(w, opts, other)
            {:error, {:start, short(other)}}
        end
      else
        {:group, err} ->
          {:error, {:group, short(err)}}

        {:hold, err} ->
          dissolve_group(w, opts, "hold_failed")
          {:error, {:hold, short(err)}}
      end
    end
  end

  defp close_unstarted(w, opts, why) do
    release_hold(w, "abandoned", opts)
    dissolve_group(w, opts, "abandoned")

    payload = %{
      "id" => w["id"],
      "trace_id" => w["trace_id"],
      "outcome" => "abandoned",
      "reason" => "the server did not start: #{short(why)}",
      "closed_at" => iso(now(opts))
    }

    emit(opts, "workshop_closed", payload)
    put(apply_event(w, {"workshop_closed", payload}))
  end

  def preflight(trace_id, convener, opts) do
    opts = with_env(opts)
    trace = Keyword.get(opts, :trace_fn, &Trace.get/1).(trace_id)
    by = Keyword.get(opts, :by, :runtime)
    p = params()

    cond do
      not is_map(trace) ->
        {:error, :not_found}

      to_string(Map.get(trace, :status, "open")) not in ["open", "claimed"] ->
        {:error, :not_open}

      Map.get(trace, :probe) == true ->
        {:error, :probe}

      origin(trace) == "external" ->
        {:error, :external_origin}

      is_binary(by) and Trace.channel_origin(opts[:channel]) not in ["internal", "operator"] ->
        {:error, :external_channel}

      Keyword.get(opts, :open_fn, &for_trace/1).(trace_id) != nil ->
        {:error, :already_convened}

      Keyword.get(opts, :running_fn, &running_count/0).() >= p.max_running ->
        {:error, :max_running}

      claimed_by_other?(trace, convener) ->
        {:error, :claimed}

      true ->
        case invitees(trace, convener, opts) do
          {:ok, c, invited} ->
            if is_binary(by) and Keyword.get(opts, :dry, false) != true and
                 allowance(opts) != :ok,
               do: {:error, :allowance_exhausted},
               else: {:ok, %{trace: trace, convener: c, invited: invited}}

          {:error, _} = err ->
            err
        end
    end
  end

  def origin(trace),
    do: to_string(Map.get(trace, :origin) || Map.get(trace, "origin") || "internal")

  defp claimed_by_other?(trace, convener) do
    Trace.claimed?(trace) and Map.get(trace, :claimed_by) != convener
  rescue
    _ -> false
  end

  defp allowance(opts) do
    case Keyword.get(opts, :allowance_fn) do
      f when is_function(f, 0) ->
        f.()

      _ ->
        mod = Crane.Trace.Allowance

        if Code.ensure_loaded?(mod) and function_exported?(mod, :take, 1) do
          case apply(mod, :take, [:workshop]) do
            :ok -> :ok
            {:ok, _} -> :ok
            other -> other
          end
        else
          {:error, :allowance_unavailable}
        end
    end
  rescue
    e ->
      Crane.FailSoft.record("workshop.allowance", e)
      {:error, :allowance_unreadable}
  catch
    :exit, reason ->
      Crane.FailSoft.record("workshop.allowance", {:exit, reason})
      {:error, :allowance_unreadable}
  end

  @spec invitees(map(), String.t() | nil, keyword()) ::
          {:ok, String.t(), [map()]} | {:error, :no_quorum}
  def invitees(trace, convener, opts \\ []) do
    opts = with_env(opts)
    p = params()

    souls =
      safe_list(fn -> Keyword.get(opts, :souls_fn, &default_souls/0).() end, "workshop.souls")

    by_id = Map.new(souls, &{Trace.field(&1, :id), &1})
    soul_fn = Keyword.get(opts, :soul_fn, &default_soul/1)
    soul_of = fn id -> Map.get(by_id, id) || safe(fn -> soul_fn.(id) end, nil) end
    judging? = fn id -> judging?(id, soul_of) end
    kind = trace.kind
    detected = List.wrap(Map.get(trace, :detected_by))

    interest = Crane.Trace.Activation.interest_holders(souls, kind)

    learned =
      safe_list(
        fn -> Keyword.get(opts, :learned_fn, &Crane.Trace.Router.learned/1).(kind) end,
        "workshop.learned"
      )

    footholds =
      case safe(
             fn ->
               Crane.Needs.GapNotice.footholds(
                 Map.get(trace, :text),
                 detected,
                 Keyword.take(opts, [:footholds_fn])
               )
             end,
             {:ok, []}
           ) do
        {:ok, ids} when is_list(ids) -> ids
        _ -> []
      end

    sampler = Keyword.get(opts, :sampler, &Enum.shuffle/1)
    affected = trace |> Map.get(:source) |> affected_actors() |> sampler.()

    neighbours_fn = Keyword.get(opts, :neighbours_fn, fn id -> soul_neighbours(soul_of.(id)) end)

    neighbours =
      [convener | detected]
      |> Enum.filter(&is_binary/1)
      |> Enum.flat_map(&safe_list(fn -> neighbours_fn.(&1) end, "workshop.neighbours"))

    tried = trace |> Map.get(:attempted, []) |> List.wrap() |> Enum.map(&mark_actor/1)

    ranked =
      [
        {"interest", interest},
        {"learned", learned},
        {"affected", affected},
        {"foothold", footholds},
        {"neighbour", neighbours},
        {"tried", tried}
      ]
      |> Enum.flat_map(fn {via, ids} ->
        ids |> Enum.filter(&is_binary/1) |> Enum.map(&%{"actor" => &1, "via" => via})
      end)
      |> Enum.uniq_by(& &1["actor"])
      |> Enum.reject(&(&1["actor"] in @never or &1["actor"] == convener))
      |> Enum.filter(&judging?.(&1["actor"]))

    {convener, ranked} =
      case convener do
        c when is_binary(c) ->
          {c, ranked}

        _ ->
          closers =
            Keyword.get_lazy(opts, :closers, fn ->
              Application.get_env(:crane, :trace_closers, ["board-closer"])
            end)

          case Enum.find(
                 List.wrap(closers),
                 &(is_binary(&1) and &1 not in @never and judging?.(&1))
               ) do
            nil ->
              case ranked do
                [first | rest] -> {first["actor"], rest}
                [] -> {nil, []}
              end

            closer ->
              {closer, Enum.reject(ranked, &(&1["actor"] == closer))}
          end
      end

    invited = Enum.take(ranked, p.max_invited)

    seated =
      Enum.count(
        [convener | Enum.map(invited, & &1["actor"])],
        &(is_binary(&1) and judging?.(&1))
      )

    cond do
      not is_binary(convener) ->
        {:error, :no_quorum}

      seated >= p.min_agentic ->
        {:ok, convener, invited}

      true ->
        taken = MapSet.new([convener | Enum.map(invited, & &1["actor"])] ++ protected())

        pool =
          souls
          |> Enum.map(&Trace.field(&1, :id))
          |> Enum.filter(&(is_binary(&1) and &1 not in @never and not MapSet.member?(taken, &1)))
          |> Enum.filter(judging?)
          |> sampler.()

        drawn =
          pool
          |> Enum.take(p.min_agentic - seated)
          |> Enum.map(&%{"actor" => &1, "via" => "widened"})

        if seated + length(drawn) >= p.min_agentic,
          do: {:ok, convener, invited ++ drawn},
          else: {:error, :no_quorum}
    end
  end

  defp affected_actors(%{} = source) do
    case Map.get(source, "affected_actors") || Map.get(source, :affected_actors) do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end

  defp affected_actors(_), do: []

  def judging?(id, soul_of) when is_binary(id) do
    soul = soul_of.(id)

    is_map(soul) and id not in @never and
      Trace.ineligible_reason(soul, %{probe: false, attempted: [], detected_by: []}) == nil and
      Crane.Governance.RosterEscalation.seat_class(id, soul_reader: fn _ -> soul end) == :judging
  end

  def judging?(_, _), do: false

  defp protected do
    Crane.Governance.Protected.principals()
  rescue
    e ->
      Crane.FailSoft.record("workshop.protected", e)
      []
  end

  defp soul_neighbours(soul) when is_map(soul),
    do: soul |> Trace.field(:neighborhood) |> List.wrap() |> Enum.map(&to_string/1)

  defp soul_neighbours(_), do: []

  defp mark_actor(m) when is_map(m), do: Map.get(m, :actor) || Map.get(m, "actor")
  defp mark_actor(_), do: nil

  defp default_souls do
    Crane.ExpertiseDirectoryServer.list_actors()
    |> Enum.map(&Crane.ExpertiseDirectoryServer.get_soul(&1.id))
    |> Enum.reject(&is_nil/1)
  end

  defp default_soul(id), do: Crane.ExpertiseDirectoryServer.get_soul(id)

  @spec new(map(), String.t(), keyword()) :: t()
  def new(trace, convener, opts \\ []) do
    at = iso(now(opts))

    %{
      "id" => Keyword.get_lazy(opts, :id, &new_id/0),
      "trace_id" => trace.id,
      "trace_kind" => trace.kind,
      "trace_key" => trace.key,
      "need" => Map.get(trace, :text),
      "convener" => convener,
      "convened_by" => by_label(opts),
      "convened_from" => %{
        "job_id" => opts[:job_id],
        "channel" => opts[:channel] && to_string(opts[:channel])
      },
      "note" => clip(opts[:note], @summary_max),
      "group_id" => nil,
      "state" => "convening",
      "outcome" => nil,
      "close_reason" => nil,
      "invited" => Keyword.get(opts, :invited, []),
      "members" => [%{"actor" => convener, "joined_at" => at, "role" => "convener"}],
      "declined" => [],
      "proposals" => [],
      "reviews" => [],
      "final" => nil,
      "change_id" => nil,
      "jobs" => [],
      "deadlines" => %{},
      "hold" => nil,
      "origin" =>
        Trace.least_trusted([
          origin(trace),
          if(is_binary(opts[:by]), do: Trace.channel_origin(opts[:channel]))
        ]),
      "trace" => %{
        "opened_at" => Map.get(trace, :opened_at),
        "recurrences" => Map.get(trace, :recurrences, 0),
        "waiting_on" => length(List.wrap(Map.get(trace, :waiting_on))),
        "detected_by" => List.wrap(Map.get(trace, :detected_by)),
        "attempted" =>
          trace
          |> Map.get(:attempted, [])
          |> List.wrap()
          |> Enum.take(-6)
          |> Enum.map(fn m ->
            %{
              "actor" => mark_actor(m),
              "outcome" => m_get(m, :outcome),
              "note" => clip(m_get(m, :note), 200),
              "found_nothing" => m_get(m, :found_nothing) == true
            }
          end),
        "plane" => Map.get(trace, :plane)
      },
      "opened_at" => at,
      "closed_at" => nil
    }
  end

  defp m_get(m, k) when is_map(m), do: Map.get(m, k) || Map.get(m, Atom.to_string(k))
  defp m_get(_, _), do: nil

  def new_id, do: "wks-" <> (:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower))

  defp by_label(opts) do
    case Keyword.get(opts, :by, :runtime) do
      b when is_binary(b) -> b
      _ -> "runtime"
    end
  end

  @spec apply_event(t() | nil, {String.t(), map()}) :: t() | nil
  def apply_event(_w, {"workshop_convened", %{"workshop" => w}}) when is_map(w), do: stringify(w)
  def apply_event(nil, _), do: nil

  def apply_event(w, {"workshop_state_entered", p}) do
    %{
      w
      | "state" => p["state"],
        "deadlines" => Map.put(w["deadlines"] || %{}, p["state"], p["deadline"])
    }
  end

  def apply_event(w, {"workshop_member_joined", p}), do: join(w, p["actor"], p["role"], p["at"])

  def apply_event(w, {"workshop_job_launched", p}) do
    job = %{
      "job_id" => p["job_id"],
      "actor" => p["actor"],
      "round" => p["round"],
      "ended" => false,
      "ending" => nil
    }

    %{w | "jobs" => w["jobs"] ++ [job]}
  end

  def apply_event(w, {type, p}) when type in ["workshop_launch_failed", "workshop_job_skipped"] do
    ending =
      if type == "workshop_job_skipped", do: p["reason"] || "job_cap", else: "launch_failed"

    job = %{
      "job_id" => nil,
      "actor" => p["actor"],
      "round" => p["round"],
      "ended" => true,
      "ending" => ending
    }

    %{w | "jobs" => w["jobs"] ++ [job]}
  end

  def apply_event(w, {"workshop_job_ended", p}) do
    ended = p["job_id"]

    jobs =
      Enum.map(w["jobs"], fn
        %{"job_id" => j} = job when j == ended and is_binary(j) ->
          %{job | "ended" => true, "ending" => p["ending"]} |> Map.put("status", p["status"])

        job ->
          job
      end)

    %{w | "jobs" => jobs}
  end

  def apply_event(w, {"workshop_contributed", %{"proposal" => prop} = p}) do
    prop = stringify(prop)
    by = prop["by"]

    proposals =
      if Enum.any?(w["proposals"], &(&1["by"] == by)),
        do: Enum.map(w["proposals"], &if(&1["by"] == by, do: prop, else: &1)),
        else: w["proposals"] ++ [prop]

    w = %{
      w
      | "proposals" => proposals,
        "declined" => Enum.reject(w["declined"], &(&1["actor"] == by))
    }

    join(w, by, "contributor", p["at"] || prop["at"])
  end

  def apply_event(w, {"workshop_declined", p}) do
    row = %{"actor" => p["actor"], "why" => p["why"], "at" => p["at"]}
    %{w | "declined" => Enum.reject(w["declined"], &(&1["actor"] == p["actor"])) ++ [row]}
  end

  def apply_event(w, {"workshop_reviewed", %{"review" => r}}) do
    r = stringify(r)

    reviews =
      Enum.reject(w["reviews"], &(&1["by"] == r["by"] and &1["proposal"] == r["proposal"])) ++ [r]

    %{w | "reviews" => reviews}
  end

  def apply_event(w, {"workshop_finalized", %{"final" => f}}), do: %{w | "final" => stringify(f)}

  def apply_event(w, {"workshop_proposed", p}),
    do: %{w | "change_id" => p["change_id"]} |> Map.put("change_status", p["status"])

  def apply_event(w, {"workshop_closed", p}) do
    %{
      w
      | "state" => "closed",
        "outcome" => p["outcome"],
        "close_reason" => p["reason"],
        "closed_at" => p["closed_at"]
    }
  end

  def apply_event(w, _), do: w

  @spec fold([map() | tuple()]) :: %{String.t() => t()}
  def fold(rows) do
    Enum.reduce(rows, %{}, fn row, acc ->
      {type, p} =
        case row do
          {t, p} -> {to_string(t), stringify(p)}
          %{type: t, payload: p} -> {to_string(t), stringify(p)}
          %{"type" => t, "payload" => p} -> {to_string(t), stringify(p)}
          _ -> {nil, %{}}
        end

      id = p["id"] || get_in(p, ["workshop", "id"])

      case is_binary(id) and apply_event(Map.get(acc, id), {type, p}) do
        w when is_map(w) -> Map.put(acc, id, w)
        _ -> acc
      end
    end)
  end

  defp join(w, actor, role, at) when is_binary(actor) do
    if Enum.any?(w["members"], &(&1["actor"] == actor)),
      do: w,
      else: %{
        w
        | "members" => w["members"] ++ [%{"actor" => actor, "joined_at" => at, "role" => role}]
      }
  end

  defp join(w, _, _, _), do: w

  def round_jobs(w, round), do: Enum.filter(w["jobs"] || [], &(&1["round"] == round))

  @spec round_complete?(t(), String.t()) :: boolean()
  def round_complete?(w, round), do: Enum.all?(round_jobs(w, round), &(&1["ended"] == true))

  def launched(w), do: Enum.count(w["jobs"] || [], &is_binary(&1["job_id"]))

  def member_ids(w), do: Enum.map(w["members"] || [], & &1["actor"])

  def invited_ids(w), do: Enum.map(w["invited"] || [], & &1["actor"])

  def adversary_of(w),
    do: Enum.find_value(w["members"] || [], &(&1["role"] == "adversarial" && &1["actor"]))

  def proposal(w, id), do: Enum.find(w["proposals"] || [], &(&1["id"] == id))

  def proposal_by(w, actor), do: Enum.find(w["proposals"] || [], &(&1["by"] == actor))

  def reviewable(w, actor),
    do: w["proposals"] |> Enum.reject(&(&1["by"] == actor)) |> Enum.map(& &1["id"])

  def reviewer?(w, actor),
    do: proposal_by(w, actor) != nil or (is_binary(actor) and adversary_of(w) == actor)

  def tally(w) do
    Enum.map(w["proposals"] || [], fn prop ->
      rs = Enum.filter(w["reviews"] || [], &(&1["proposal"] == prop["id"]))

      %{
        "proposal" => prop["id"],
        "by" => prop["by"],
        "door" => prop["door"],
        "summary" => prop["summary"],
        "sound" => Enum.count(rs, &(&1["verdict"] == "sound")),
        "flawed" => Enum.count(rs, &(&1["verdict"] == "flawed"))
      }
    end)
  end

  @spec select(t()) :: String.t() | nil
  def select(w) do
    case w
         |> tally()
         |> Enum.map(&{&1["proposal"], &1["sound"] - &1["flawed"]})
         |> Enum.sort_by(&elem(&1, 1), :desc) do
      [] -> nil
      [{id, _}] -> id
      [{id, a}, {_, b} | _] when a > b -> id
      _ -> nil
    end
  end

  def runtime_leader(w) do
    with id when is_binary(id) <- select(w),
         %{"sound" => s, "flawed" => 0} when s >= 2 <-
           Enum.find(tally(w), &(&1["proposal"] == id)) do
      id
    else
      _ -> nil
    end
  end

  @spec signers(t()) :: [String.t()]
  def signers(%{"final" => %{"sha256" => sha}} = w) when is_binary(sha) do
    ids = for prop <- w["proposals"] || [], prop["sha256"] == sha, do: prop["id"]
    author = final_author(w)

    (w["reviews"] || [])
    |> Enum.filter(
      &(&1["verdict"] == "sound" and &1["proposal"] in ids and reasoned?(&1["note"]))
    )
    |> Enum.map(& &1["by"])
    |> Enum.reject(&(&1 == author))
    |> Enum.uniq()
  end

  def signers(_), do: []

  def reasoned?(note), do: String.length(String.trim(to_string(note || ""))) >= @flawed_note_min

  def final_author(%{"final" => %{"proposal" => pid}} = w) when is_binary(pid) do
    case proposal(w, pid) do
      %{"by" => by} -> by
      _ -> w["convener"]
    end
  end

  def final_author(%{"final" => %{}} = w), do: w["convener"]
  def final_author(_), do: nil

  @spec credits(t() | String.t()) :: [%{actor: String.t(), weight: float()}]
  def credits(id) when is_binary(id), do: credits(get(id) || %{})

  def credits(%{} = w) do
    author = final_author(w)

    others =
      Enum.map(w["proposals"] || [], & &1["by"]) ++
        Enum.map(w["reviews"] || [], & &1["by"]) ++ [w["convener"]]

    ([{author, 1.0}] ++ Enum.map(others, &{&1, 0.5}))
    |> Enum.filter(&is_binary(elem(&1, 0)))
    |> Enum.reduce(%{}, fn {a, wt}, acc -> Map.update(acc, a, wt, &max(&1, wt)) end)
    |> Enum.sort_by(fn {a, wt} -> {-wt, a} end)
    |> Enum.map(fn {a, wt} -> %{actor: a, weight: wt} end)
  end

  def credits(_), do: []

  def check_act(w, actor, action, args \\ %{})

  def check_act(%{"state" => s}, _actor, action, _args)
      when (action == :contribute and s != "proposing") or
             (action == :decline and s != "proposing") or
             (action == :critique and s != "reviewing") or
             (action == :finalize and s != "converging"),
      do: {:error, :wrong_state}

  def check_act(w, actor, action, _args) when action in [:contribute, :decline] do
    cond do
      actor != w["convener"] and actor not in invited_ids(w) -> {:error, :not_invited}
      action == :decline and proposal_by(w, actor) != nil -> {:error, :already_contributed}
      true -> :ok
    end
  end

  def check_act(w, actor, :critique, args) do
    prop = proposal(w, args["proposal"])

    cond do
      not reviewer?(w, actor) ->
        {:error, :not_reviewer}

      prop == nil ->
        {:error, :unknown_proposal}

      prop["by"] == actor ->
        {:error, :own_proposal}

      Enum.any?(w["reviews"] || [], &(&1["by"] == actor and &1["proposal"] == prop["id"])) ->
        {:error, :already_reviewed}

      args["verdict"] not in ["sound", "flawed"] ->
        {:error, :bad_verdict}

      args["verdict"] == "flawed" and not reasoned?(args["note"]) ->
        {:error, :note_too_short}

      true ->
        :ok
    end
  end

  def check_act(w, actor, :finalize, args) do
    cond do
      actor != w["convener"] ->
        {:error, :not_convener}

      is_binary(args["proposal"]) and proposal(w, args["proposal"]) == nil ->
        {:error, :unknown_proposal}

      not is_binary(args["proposal"]) and not is_map(args["product"]) ->
        {:error, :no_product}

      true ->
        :ok
    end
  end

  def check_act(_w, _actor, _action, _args), do: {:error, :wrong_state}

  @spec validate_product(term(), map()) :: {:ok, map(), String.t()} | {:error, atom(), String.t()}
  def validate_product(product, ctx) when is_map(product) do
    product = stringify_deep(product)
    door = product["door"]
    doors = Crane.Evolution.Door.modules() |> Map.keys() |> Enum.sort()

    case is_binary(door) && Crane.Evolution.Door.for_kind(door) do
      {:ok, mod} ->
        case mod.validate(product, ctx) do
          {:ok, valid} ->
            valid = valid |> stringify_deep() |> Map.put("door", door)
            {:ok, valid, sha256(valid)}

          {:error, reason, hint} ->
            {:error, reason, to_string(hint)}

          other ->
            {:error, :invalid, "the #{door} door refused the product: #{short(other)}"}
        end

      _ ->
        {:error, :unknown_door,
         "product.door must name a registered door; registered here: " <>
           if(doors == [],
             do: "none (no door is registered on this node)",
             else: Enum.join(doors, ", ")
           )}
    end
  rescue
    e ->
      {:error, :invalid,
       "the product could not be validated: " <> String.slice(Exception.message(e), 0, 200)}
  end

  def validate_product(_, _),
    do: {:error, :schema, "product must be an object with \"door\" and that door's fields"}

  def sha256(term), do: :crypto.hash(:sha256, canonical(term)) |> Base.encode16(case: :lower)

  def canonical(m) when is_map(m) do
    inner =
      m
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {k, v} -> [Jason.encode!(k), ":", canonical(v)] end)
      |> Enum.intersperse(",")

    IO.iodata_to_binary(["{", inner, "}"])
  end

  def canonical(l) when is_list(l),
    do: IO.iodata_to_binary(["[", l |> Enum.map(&canonical/1) |> Enum.intersperse(","), "]"])

  def canonical(a) when is_atom(a) and a not in [nil, true, false],
    do: Jason.encode!(Atom.to_string(a))

  def canonical(v), do: Jason.encode!(v)

  @doc false
  def emit(opts, type, payload) do
    emitter = Keyword.get(opts, :emit) || Application.get_env(:crane, :workshop_emitter)

    if is_function(emitter, 2),
      do: emitter.(type, Crane.JsonSafe.sanitize(payload)),
      else: Crane.EventLog.append(@stream, type, Crane.JsonSafe.sanitize(payload))

    :ok
  rescue
    e ->
      Crane.FailSoft.record("workshop.emit", e)
      :ok
  end

  @doc false
  def put(%{"id" => id} = w) do
    :ets.insert(@table, {id, w})
    :ok
  rescue
    e ->
      Crane.FailSoft.record("workshop.put", e)
      :ok
  end

  defp form_group(w, opts) do
    id = w["id"]

    attrs = %{
      name: "workshop:#{w["trace_kind"]}:#{String.slice(to_string(w["trace_key"]), 0, 40)}",
      purpose: clip_bytes(w["need"] || "workshop on #{w["trace_id"]}", 480),
      created_by: w["convener"],
      planes: List.wrap(get_in(w, ["trace", "plane"]))
    }

    case Keyword.get(opts, :group_form_fn, &Crane.GroupsServer.form/2).("grp-" <> id, attrs) do
      :ok ->
        :ok

      {:ok, _} ->
        :ok

      other ->
        other
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc false
  def group_id(w), do: w["group_id"] || "grp-" <> w["id"]

  @doc false
  def dissolve_group(w, opts, reason) do
    Keyword.get(opts, :group_dissolve_fn, fn gid, o ->
      Crane.GroupsServer.dissolve(Crane.GroupsServer, gid, o)
    end).(group_id(w), by: "workshop:" <> w["id"], reason: reason)

    :ok
  rescue
    e ->
      Crane.FailSoft.record("workshop.dissolve_group", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("workshop.dissolve_group", {:exit, reason})
      :ok
  end

  @doc false
  def join_group(w, actor, opts) do
    Keyword.get(opts, :group_join_fn, fn gid, a ->
      Crane.GroupsServer.join(Crane.GroupsServer, gid, a, [])
    end).(group_id(w), actor)

    :ok
  rescue
    e ->
      Crane.FailSoft.record("workshop.join_group", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("workshop.join_group", {:exit, reason})
      :ok
  end

  defp hold_why(w), do: "workshop #{w["id"]} convened by #{w["convened_by"]}"

  defp take_hold(trace, holder, until, why, opts) do
    result =
      case Keyword.get(opts, :hold_fn) do
        f when is_function(f, 4) -> f.(trace.id, holder, until, why)
        _ -> default_hold(trace, holder, until, why)
      end

    case result do
      :ok -> :ok
      {:ok, _} -> :ok
      other -> other
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp default_hold(trace, holder, until, why) do
    if Code.ensure_loaded?(Trace) and function_exported?(Trace, :hold_for, 4) do
      apply(Trace, :hold_for, [trace.id, holder, until, why])
    else
      case Trace.claim(trace.id, holder, nil, why) do
        {:error, {:claimed, other}} when is_binary(other) ->
          Trace.release_claim(trace.id, other, "convened_workshop", why)
          Trace.claim(trace.id, holder, nil, why)

        other ->
          other
      end
    end
  end

  def release_hold(w, outcome, opts) do
    holder = get_in(w, ["hold", "holder"]) || "workshop:" <> w["id"]
    mark = %{actor: w["convener"], outcome: "workshop_" <> outcome}

    note =
      "workshop #{w["id"]} closed #{outcome}" <>
        if(w["close_reason"], do: ": " <> to_string(w["close_reason"]), else: "")

    case Keyword.get(opts, :release_fn) do
      f when is_function(f, 4) ->
        f.(w["trace_id"], holder, "workshop_" <> outcome, mark: mark, note: note)

      _ ->
        if Code.ensure_loaded?(Trace) and function_exported?(Trace, :release_hold, 4) do
          apply(Trace, :release_hold, [
            w["trace_id"],
            holder,
            "workshop_" <> outcome,
            [mark: mark, note: note]
          ])
        else
          Trace.release_claim(w["trace_id"], holder, "workshop_" <> outcome, note)

          if is_binary(w["convener"]),
            do:
              Trace.attempted(
                w["trace_kind"],
                w["trace_key"],
                w["convener"],
                "workshop_" <> outcome
              )
        end
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("workshop.release_hold", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("workshop.release_hold", {:exit, reason})
      :ok
  end

  @doc false
  def field(m, k) when is_map(m) and is_atom(k),
    do: Map.get(m, k) || Map.get(m, Atom.to_string(k))

  def field(_, _), do: nil

  @doc false
  def now(opts), do: Keyword.get(opts || [], :now) || DateTime.utc_now()

  @doc false
  def iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  def clip(nil, _), do: nil

  def clip(t, max) when is_binary(t) do
    if String.length(t) > max, do: String.slice(t, 0, max) <> " [… cut at #{max} chars]", else: t
  end

  def clip(t, max), do: clip(to_string(t), max)

  defp clip_bytes(t, max) do
    t = to_string(t)
    if byte_size(t) <= max, do: t, else: clip_bytes(String.slice(t, 0, String.length(t) - 1), max)
  end

  @doc false
  def short(term), do: inspect(term, limit: 8, printable_limit: 160) |> String.slice(0, 200)

  defp reason_label(r) when is_atom(r), do: Atom.to_string(r)
  defp reason_label(r), do: short(r)

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(_), do: %{}

  @doc false
  def stringify_deep(m) when is_map(m) and not is_struct(m),
    do: Map.new(m, fn {k, v} -> {to_string(k), stringify_deep(v)} end)

  def stringify_deep(l) when is_list(l), do: Enum.map(l, &stringify_deep/1)
  def stringify_deep(v), do: v

  defp safe(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end

  defp safe_list(fun, tag) do
    case fun.() do
      l when is_list(l) -> l
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record(tag, e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record(tag, {:exit, reason})
      []
  end
end
