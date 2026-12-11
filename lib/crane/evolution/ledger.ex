# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Ledger do
  @moduledoc """
  Owns the in-memory projection of evolution changes, which are proposals to alter the system.
  Each change is tracked by status from proposed through deciding and passed to enacted or a
  terminal state. Proposals are checked against their door's schema, the evolution mode, the
  proposer and trace basis, per-actor caps, and duplicates before they are recorded or opened,
  and the outcome is emitted as an event. On start the ledger replays recent change events
  into an ETS table that readers query directly, and it logs a warning when the replay window
  is full.
  - propose/3 validates and records a change, or returns an error tuple.
  - get/2 and list/2 read changes from the table, with filters on status, door, actor, trace,
    workshop, session, and origin.
  - for_trace/2 and for_workshop/2 filter by trace or workshop id.
  - tick/1 advances open changes, and poke/2 requests advancement of one change or one
    pipeline.
  - info/1 reports the replay count, whether the window filled, and the table size.
  """

  use GenServer
  require Logger

  alias Crane.Evolution
  alias Crane.Evolution.{Change, Door}

  @table :crane_evolution_changes
  @replay_limit 20_000
  @call_timeout 60_000
  @non_terminal ~w(proposed deciding passed enacted)
  @patch_keys [:artefact, :decision, :effect, :readback, :closed_at, :note]
  @waiting "waiting: evolution is not enactable (mode or freeze)"

  @type change :: map()

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec propose(map(), map(), keyword()) :: {:ok, change()} | {:error, atom(), String.t()}
  def propose(product, ctx, opts \\ [])

  def propose(product, ctx, opts) when is_map(product) and is_map(ctx) do
    GenServer.call(server(opts), {:propose, product, ctx}, @call_timeout)
  catch
    :exit, reason ->
      Crane.FailSoft.record("evolution_ledger.propose", {:exit, reason})

      {:error, :unavailable,
       "the evolution ledger is not running on this node; nothing was proposed. Try again later."}
  end

  def propose(_product, _ctx, _opts),
    do:
      {:error, :schema,
       "propose takes a product map (with \"door\") and a context map (with :by)"}

  @spec get(String.t(), keyword()) :: change() | nil
  def get(id, opts \\ [])

  def get(id, opts) when is_binary(id) do
    case :ets.lookup(table(opts), id) do
      [{_, c}] -> c
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def get(_, _), do: nil

  @spec list(map(), keyword()) :: [change()]
  def list(filter \\ %{}, opts \\ []) do
    filter = Map.new(filter, fn {k, v} -> {to_atom_key(k), v} end)

    all(opts)
    |> Enum.filter(fn c ->
      Enum.all?(filter, fn
        {:status, l} when is_list(l) ->
          c.status in Enum.map(l, &to_string/1)

        {k, v} when k in [:status, :door, :by, :trace, :workshop, :session, :origin] ->
          Map.get(c, k) == to_s(v)

        _ ->
          true
      end)
    end)
  end

  @spec for_trace(String.t(), keyword()) :: [change()]
  def for_trace(trace_id, opts \\ []), do: list(%{trace: trace_id}, opts)

  @spec for_workshop(String.t(), keyword()) :: [change()]
  def for_workshop(workshop_id, opts \\ []), do: list(%{workshop: workshop_id}, opts)

  @spec poke(String.t() | {:pipeline, String.t()}, keyword()) :: :ok
  def poke(ref, opts \\ []) do
    GenServer.cast(server(opts), {:poke, ref})
    :ok
  rescue
    _ -> :ok
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    GenServer.call(server(opts), :tick, @call_timeout)
  catch
    :exit, reason ->
      Crane.FailSoft.record("evolution_ledger.tick", {:exit, reason})
      %{examined: 0, error: "exit: #{inspect(reason, limit: 5)}"}
  end

  def info(opts \\ []), do: GenServer.call(server(opts), :info)

  defp server(opts), do: Keyword.get(opts, :server, __MODULE__)
  defp table(opts), do: Keyword.get(opts, :table, @table)

  defp all(opts) do
    :ets.tab2list(table(opts))
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort_by(&{&1.opened_at || "", &1.id}, :desc)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("evolution_ledger.all", e)
      []
  end

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    ^table = :ets.new(table, [:named_table, :public, :set, read_concurrency: true])

    state = %{
      table: table,
      emitter: Keyword.get(opts, :emitter, &Crane.EventLog.append/3),
      enactable_fn: Keyword.get(opts, :enactable_fn, &Evolution.enactable?/0),
      door_mode_fn: Keyword.get(opts, :door_mode_fn, &Evolution.door_mode/1),
      soul_fn: Keyword.get(opts, :soul_fn, &default_soul/1),
      trace_fn: Keyword.get(opts, :trace_fn, &default_trace/1),
      close_fn: Keyword.get(opts, :close_fn, &default_close/3),
      release_fn: Keyword.get(opts, :release_fn, &default_release/4),
      answered_fn: Keyword.get(opts, :answered_fn, &Crane.Trace.release_claim/4),
      credits_fn: Keyword.get(opts, :credits_fn, &default_credits/1),
      workshop_fn: Keyword.get(opts, :workshop_fn, &default_workshop/1),
      docket_fn: Keyword.get(opts, :docket_fn, &Crane.Auditor.Docket.note/1),
      board_fn: Keyword.get(opts, :board_fn, &default_board/1),
      query_fn: Keyword.get(opts, :query_fn, &default_query/2),
      now_fn: Keyword.get(opts, :now_fn, &DateTime.utc_now/0),
      replayed: 0,
      window_filled: false
    }

    {replayed, filled} = replay(Keyword.get(opts, :replay), table)

    if filled,
      do:
        Logger.warning(
          "[evolution] ledger replay filled its #{@replay_limit}-row window; older changes are not in the projection"
        )

    {:ok, %{state | replayed: replayed, window_filled: filled}}
  end

  @impl true
  def handle_call({:propose, product, ctx}, _from, state) do
    {:reply, do_propose(state, product, ctx), state}
  end

  def handle_call(:tick, _from, state) do
    {:reply, do_tick(state), state}
  end

  def handle_call(:info, _from, state) do
    {:reply,
     %{
       replayed: state.replayed,
       window_filled: state.window_filled,
       changes: :ets.info(state.table, :size)
     }, state}
  end

  @impl true
  def handle_cast({:poke, {:pipeline, pid}}, state) do
    state
    |> open_changes()
    |> Enum.filter(&match?(%{decision: %{id: ^pid}}, &1))
    |> Enum.each(&safe_advance(state, &1))

    {:noreply, state}
  end

  def handle_cast({:poke, id}, state) when is_binary(id) do
    case :ets.lookup(state.table, id) do
      [{_, c}] -> safe_advance(state, c)
      _ -> :ok
    end

    {:noreply, state}
  end

  def handle_cast(_, state), do: {:noreply, state}

  defp do_propose(state, product, ctx) do
    ctx = Map.new(ctx, fn {k, v} -> {to_atom_key(k), v} end)
    product = Map.new(product, fn {k, v} -> {to_string(k), v} end)
    ctx = Map.delete(ctx, :electorate)

    with {:ok, door, mod} <- check_schema(product, ctx),
         {:ok, mode} <- check_mode(state, door),
         :ok <- check_proposer(state, ctx),
         {:ok, basis} <- check_trace(state, ctx),
         ctx = Map.put(ctx, :trace_basis, basis),
         :ok <- check_cap(state, ctx.by),
         :ok <- check_daily_cap(state, ctx.by),
         :ok <- check_reviewed(ctx),
         {:ok, valid} <- call_door(fn -> mod.validate(product, ctx) end),
         :ok <- check_same_as_reviewed(door, valid, ctx),
         :ok <- check_duplicate(state, door, valid) do
      valid = Map.put(valid, "door", door)

      case mode do
        :observe -> record_observed(state, door, mod, valid, ctx)
        :enact -> open_and_record(state, door, mod, valid, ctx)
      end
    end
  rescue
    e ->
      Crane.FailSoft.record("evolution_ledger.propose", e)

      {:error, :failed,
       "nothing was proposed: the ledger failed while checking it (#{Exception.message(e)})."}
  end

  defp check_schema(product, ctx) do
    door = product["door"]

    cond do
      not is_binary(Map.get(ctx, :by)) or ctx.by == "" ->
        {:error, :schema, "a change needs the proposing actor (ctx.by); nothing was proposed."}

      not is_binary(door) ->
        {:error, :schema,
         "the product needs \"door\": one of #{Enum.join(Map.keys(Door.modules()), " | ")}."}

      true ->
        case Door.for_kind(door) do
          {:ok, mod} ->
            {:ok, door, mod}

          :error ->
            {:error, :schema,
             "no door #{inspect(door)} on this node; the doors are: #{Enum.join(Enum.sort(Map.keys(Door.modules())), ", ")}."}
        end
    end
  end

  defp check_mode(state, door) do
    case state.door_mode_fn.(door) do
      :off ->
        {:error, :off,
         "self-evolution is off on this node for the #{door} door; nothing was recorded."}

      m when m in [:observe, :enact] ->
        {:ok, m}

      _ ->
        {:error, :off,
         "self-evolution is off on this node for the #{door} door; nothing was recorded."}
    end
  end

  defp check_proposer(state, %{by: by} = ctx) do
    if Map.get(ctx, :origin) in [:outside_in, "outside_in"] and
         (by == "engineer" or Crane.Governance.Protected.principal?(by)) do
      :ok
    else
      case state.soul_fn.(by) do
        soul when is_map(soul) ->
          agency = int(field(soul, :agency_level))
          status = to_s(field(soul, :status) || "active")
          type = to_s(field(soul, :type))

          cond do
            type == "channel" ->
              {:error, :not_agentic,
               "#{by} is a channel persona: it relays, it does not change the system. Nothing was proposed."}

            agency < 1 ->
              {:error, :not_agentic,
               "#{by} has agency_level #{agency}; only an agentic actor (agency >= 1) proposes a change. " <>
                 "Record what you found with notebook action=lesson, or tell an agentic actor through bulletin."}

            status not in ["active", "idle"] ->
              {:error, :not_agentic,
               "#{by} is #{status}; only an acting actor (active or idle) proposes a change."}

            true ->
              :ok
          end

        _ ->
          {:error, :not_agentic,
           "#{by} is not a registered actor; a change must belong to one. Nothing was proposed."}
      end
    end
  end

  defp check_trace(_state, %{trace: nil}), do: {:ok, nil}

  defp check_trace(state, %{trace: trace} = ctx) when is_binary(trace) do
    case state.trace_fn.(trace) do
      nil ->
        {:error, :trace_not_found,
         "no open trace #{inspect(trace)}; propose without trace, or name an open one."}

      t ->
        cond do
          to_s(Map.get(t, :origin) || Map.get(t, "origin") || "internal") == "external" ->
            {:error, :external_origin,
             "this need came from an open channel; a change for it has to be proposed from an operator-side job"}

          basis = trace_basis(state, t, ctx) ->
            {:ok, basis}

          true ->
            {:error, :not_your_trace,
             "#{ctx.by} does not hold trace #{trace}: a change answers a need only for the actor who has taken it. " <>
               "Take it first with claim_trace action=claim trace=#{trace}, or propose without trace."}
        end
    end
  end

  defp check_trace(_state, _ctx), do: {:ok, nil}

  defp trace_basis(state, t, ctx) do
    now = state.now_fn.()
    holder = Map.get(t, :claimed_by) || Map.get(t, "claimed_by")

    standing? =
      Crane.Trace.claim_standing?(
        %{
          claimed_by: holder,
          claim_expires_at: Map.get(t, :claim_expires_at) || Map.get(t, "claim_expires_at")
        },
        now
      )

    workshop = Map.get(ctx, :workshop)

    cond do
      own_need?(t, ctx.by) ->
        "own_need"

      standing? and is_binary(workshop) and holder == "workshop:" <> workshop ->
        "workshop"

      standing? and holder == ctx.by and
          to_s(Map.get(t, :status) || Map.get(t, "status")) == "claimed" ->
        "claim"

      true ->
        nil
    end
  end

  defp own_need?(t, by) do
    kind = to_s(Map.get(t, :kind) || Map.get(t, "kind"))
    key = to_s(Map.get(t, :key) || Map.get(t, "key"))

    case kind do
      "self_review" ->
        key == by

      "routine" ->
        is_binary(key) and
          key |> Crane.Improvement.RoutineForm.caller_of() |> String.split("/") |> List.last() ==
            by

      _ ->
        false
    end
  end

  defp check_daily_cap(state, by) do
    max = Application.get_env(:crane, :evolution_proposals_per_day, 6)
    today = state.now_fn.() |> DateTime.to_date() |> Date.to_iso8601()

    n =
      :ets.tab2list(state.table)
      |> Enum.count(fn {_, c} -> c.by == by and String.starts_with?(c.opened_at || "", today) end)

    if n >= max,
      do:
        {:error, :too_many_today,
         "#{by} has opened #{n} changes today (UTC); at most #{max} a day. Propose again tomorrow."},
      else: :ok
  end

  defp check_reviewed(%{workshop: w} = ctx) when is_binary(w) do
    case Map.get(ctx, :expected_sha) do
      sha when is_binary(sha) and sha != "" ->
        :ok

      _ ->
        {:error, :unreviewed,
         "workshop #{w} handed over a product with no reviewed sha (expected_sha); nothing was proposed."}
    end
  end

  defp check_reviewed(_ctx), do: :ok

  defp check_same_as_reviewed(door, valid, %{workshop: w, expected_sha: expected})
       when is_binary(w) do
    now =
      valid |> Crane.Workshop.stringify_deep() |> Map.put("door", door) |> Crane.Workshop.sha256()

    if now == expected,
      do: :ok,
      else:
        {:error, :changed_since_review,
         "the product changed after it was reviewed: the members reviewed sha #{String.slice(expected, 0, 12)}, it now validates " <>
           "to sha #{String.slice(now, 0, 12)}; contribute it again so it can be reviewed as it is."}
  end

  defp check_same_as_reviewed(_door, _valid, _ctx), do: :ok

  defp check_cap(state, by) do
    max = Application.get_env(:crane, :evolution_open_per_actor, 3)
    open = Enum.filter(open_changes(state), &(&1.by == by))

    if length(open) >= max do
      ids = Enum.map_join(open, ", ", & &1.id)

      {:error, :too_many_open,
       "#{by} already has #{length(open)} changes waiting (#{ids}); at most #{max} at once. " <>
         "evolve action=list shows what each waits on; propose again when one is decided."}
    else
      :ok
    end
  end

  defp check_duplicate(state, door, valid) do
    key = valid["sha256"] || Change.fingerprint(Map.put(valid, "door", door))

    case Enum.find(open_changes(state), &(&1.door == door and dup_key_of(&1) == key)) do
      nil ->
        :ok

      c ->
        {:error, :duplicate,
         "change #{c.id} already carries this #{door} product and is #{c.status}; evolve action=status id=#{c.id} says what it waits on."}
    end
  end

  defp dup_key_of(c), do: c.product["sha256"] || c.fingerprint

  defp record_observed(state, door, mod, valid, ctx) do
    would =
      if function_exported?(mod, :dry_run, 2),
        do: safe_text(fn -> mod.dry_run(valid, ctx) end),
        else: "would open the #{door} door's decision"

    c =
      new_change(state, door, valid, ctx)
      |> Change.transition(
        "observed",
        "observe mode: " <> would <> "; nothing was opened",
        now(state)
      )
      |> Map.put(
        :note,
        "Recorded only (observe mode): " <> would <> ". Nothing was opened or changed."
      )

    put(state, c)
    emit(state, "change_observed", Change.to_payload(c))
    {:ok, c}
  end

  defp open_and_record(state, door, mod, valid, ctx) do
    id = Change.new_id()
    open_ctx = Map.put(ctx, :change_id, id)

    case call_door(fn -> mod.open(valid, open_ctx) end) do
      {:ok, %{decision: decision, artefact: artefact, note: note}} ->
        base = new_change(state, door, valid, Map.put(ctx, :id, id))
        patch = %{decision: decision, artefact: artefact, note: note}

        c =
          if is_nil(decision),
            do:
              Change.transition(
                base,
                "passed",
                note || "no decision needed: this change is the actor's own to make",
                now(state),
                patch
              ),
            else: Change.transition(base, "deciding", note, now(state), patch)

        put(state, c)
        emit(state, "change_proposed", Change.to_payload(c))
        {:ok, safe_advance(state, c)}

      {:error, _atom, _hint} = err ->
        err

      other ->
        {:error, :door_failed,
         "the #{door} door could not open its decision: #{inspect(other, limit: 8)}"}
    end
  end

  defp new_change(state, door, valid, ctx) do
    Change.new(
      %{
        id: Map.get(ctx, :id),
        door: door,
        by: ctx.by,
        product: valid,
        origin: Map.get(ctx, :origin),
        job_id: Map.get(ctx, :job_id),
        channel: Map.get(ctx, :channel),
        trace: Map.get(ctx, :trace),
        workshop: Map.get(ctx, :workshop),
        session: Map.get(ctx, :session),
        signers: Map.get(ctx, :signers),
        adversarial_seat: Map.get(ctx, :adversarial_seat),
        expected_sha: Map.get(ctx, :expected_sha),
        trace_basis: Map.get(ctx, :trace_basis)
      },
      now(state)
    )
  end

  defp do_tick(state) do
    open = open_changes(state)
    advanced = Enum.map(open, &safe_advance(state, &1))
    readbacks = run_readbacks(state)

    %{
      examined: length(open) + readbacks.examined,
      enacted: Enum.count(advanced, &(&1.status in ["verified", "read_back"])),
      waiting: Enum.count(advanced, &(&1.status == "passed")),
      failed: Enum.count(advanced, &(&1.status == "failed")),
      read_back: readbacks.read
    }
  rescue
    e ->
      Crane.FailSoft.record("evolution_ledger.tick", e)
      %{examined: 0, error: Exception.message(e)}
  end

  defp open_changes(state) do
    :ets.tab2list(state.table)
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(&(&1.status in @non_terminal))
  end

  defp safe_advance(state, c) do
    advance(state, c)
  rescue
    e ->
      Crane.FailSoft.record("evolution_ledger.advance", e)
      Logger.warning("[evolution] advancing #{c.id} raised: #{Exception.message(e)}")
      c
  catch
    :exit, reason ->
      Crane.FailSoft.record("evolution_ledger.advance", {:exit, reason})
      c
  end

  defp advance(state, %{status: "deciding"} = c) do
    case door_status(c) do
      :passed ->
        advance(state, move(state, c, "passed", "the decision is recorded as passed"))

      :rejected ->
        unmet(state, move(state, c, "rejected", "the decision is recorded as rejected"))

      :lapsed ->
        unmet(state, move(state, c, "lapsed", "the decision was withdrawn or lapsed"))

      {:held, why} ->
        c = note_once(state, c, "held: " <> to_string(why))
        maybe_lapse(state, c)

      _deciding ->
        maybe_lapse(state, c)
    end
  end

  defp advance(state, %{status: "passed"} = c) do
    if state.enactable_fn.() == true do
      enact(state, c)
    else
      note_once(state, c, @waiting)
    end
  end

  defp advance(state, %{status: "enacted"} = c) do
    if state.enactable_fn.() == true,
      do: verify(state, c, c.effect || %{}),
      else: note_once(state, c, @waiting)
  end

  defp advance(_state, c), do: c

  defp door_status(c) do
    case Door.for_kind(c.door) do
      {:ok, mod} -> mod.status(c)
      :error -> {:held, "the #{c.door} door is not loaded on this node"}
    end
  end

  defp maybe_lapse(state, c) do
    days = Application.get_env(:crane, :evolution_decision_days, 7)

    with at when is_binary(at) <- c.opened_at,
         {:ok, opened, _} <- DateTime.from_iso8601(at),
         true <- DateTime.diff(state.now_fn.(), opened, :second) > days * 86_400 do
      unmet(state, move(state, c, "lapsed", "no decision within #{days} days"))
    else
      _ -> c
    end
  end

  defp enact(state, c) do
    {:ok, mod} = Door.for_kind(c.door)

    case call_enact(fn -> mod.enact(c) end) do
      {:ok, effect} ->
        c =
          move(state, c, "enacted", "enacted by the runtime", %{
            effect: Crane.JsonSafe.sanitize(effect)
          })

        verify(state, c, effect)

      {:error, reason} ->
        fail(state, c, "enact failed: #{inspect(reason, limit: 10)}")
    end
  end

  defp verify(state, c, effect) do
    {:ok, mod} = Door.for_kind(c.door)

    case call_enact(fn -> mod.verify(c, effect) end) do
      :ok ->
        readback = readback_for(state, mod, c)
        c = move(state, c, "verified", "the artefact was checked", %{readback: readback})
        after_verified(state, c)

        case :ets.lookup(state.table, c.id) do
          [{_, latest}] -> latest
          _ -> c
        end

      {:error, reason} ->
        fail(state, c, "verify failed: #{inspect(reason, limit: 10)}")

      other ->
        fail(state, c, "verify failed: #{inspect(other, limit: 10)}")
    end
  end

  defp readback_for(state, mod, c) do
    if function_exported?(mod, :readback, 1) do
      case mod.readback(c) do
        %{} = spec ->
          days = int(spec["window_days"] || spec["after_days"] || 14)
          due = state.now_fn.() |> DateTime.add(days * 86_400, :second) |> DateTime.to_iso8601()
          %{spec: spec, due_at: due, result: nil}

        _ ->
          nil
      end
    end
  rescue
    _ -> nil
  end

  defp after_verified(state, c) do
    if is_binary(c.trace) do
      resolution = %{"verified_by" => "door:" <> c.door, "change" => c.id, "by" => c.by}

      case close_basis(c) do
        :close_credited ->
          side(state, "close", fn ->
            state.close_fn.(c.trace, resolution, state.credits_fn.(c))
          end)

        :close_uncredited ->
          side(state, "close", fn -> state.close_fn.(c.trace, resolution, []) end)

        :answered ->
          answered(state, c)
      end
    end

    if is_binary(c.workshop), do: side(state, "workshop", fn -> state.workshop_fn.(c) end)

    side(state, "docket", fn ->
      state.docket_fn.(%{
        self_change: true,
        principal: c.by,
        by: c.by,
        action: "self_change:" <> c.door,
        door: c.door,
        change: c.id,
        pathway: c.origin,
        artefact: c.artefact && c.artefact[:ref],
        instance: %{"change" => c.id}
      })
    end)
  end

  @doc false
  def close_basis(c) do
    cond do
      not is_nil(c.decision) ->
        :close_credited

      is_binary(c.workshop) and is_binary(c.adversarial_seat) and c.adversarial_seat != c.by and
          c.adversarial_seat in List.wrap(c.signers) ->
        :close_credited

      c.trace_basis == "own_need" ->
        :close_uncredited

      c.door == "close" ->
        :close_credited

      true ->
        :answered
    end
  end

  defp answered(state, c) do
    note =
      "answered by change #{c.id} (#{c.door} door, by #{c.by}); it stands, the need was not closed on one actor's word. " <>
        "To confirm it is met: evolve door=close product={resolution: already_met, evidence: #{c.id}}"

    if c.trace_basis == "claim" do
      side(state, "answered", fn -> state.answered_fn.(c.trace, c.by, "answered", note) end)
    end

    tell =
      "The need #{c.trace} stays open: your change stands, and the closer or a workshop can confirm the need is met."

    moved = Change.annotate(c, tell, now(state)) |> Map.put(:note, (c.note || "") <> " " <> tell)
    put(state, moved)

    emit(state, "change_status", %{
      id: c.id,
      status: c.status,
      note: tell,
      at: now(state),
      changed: %{"note" => moved.note}
    })
  end

  defp unmet(state, c) do
    release(state, c, "door_" <> c.status)
    if is_binary(c.workshop), do: side(state, "workshop", fn -> state.workshop_fn.(c) end)
    c
  end

  defp fail(state, c, why) do
    c = move(state, c, "failed", why, %{effect: %{"error" => why}})

    side(state, "board", fn ->
      state.board_fn.(%{
        "title" => "A passed self-change failed at the runtime: #{c.door} by #{c.by} (#{c.id})",
        "role" => "user",
        "channel" => "cron",
        "status" => "pending",
        "priority" => "normal",
        "source_id" => "evolution-change:" <> c.id,
        "context" =>
          "Change #{c.id} (#{c.door}, by #{c.by}) passed its decision and then failed: #{why}. " <>
            "Nothing further will be attempted for it.",
        "next_step" =>
          "Read GET /evolution/changes/#{c.id}; decide whether the proposer should propose it again.",
        "tags" => ["crane", "evolution", "self-change"]
      })
    end)

    unmet(state, c)
  end

  defp release(state, %{trace: trace} = c, outcome) when is_binary(trace) do
    side(state, "release", fn ->
      state.release_fn.(trace, "change:" <> c.id, outcome, mark: %{actor: c.by, outcome: outcome})
    end)
  end

  defp release(_state, _c, _outcome), do: :ok

  defp side(_state, what, fun) do
    fun.()
  rescue
    e -> Crane.FailSoft.record("evolution_ledger.#{what}", e)
  catch
    :exit, reason -> Crane.FailSoft.record("evolution_ledger.#{what}", {:exit, reason})
  end

  defp note_once(state, c, note) do
    if Change.noted?(c, note) do
      c
    else
      moved = Change.annotate(c, note, now(state))
      put(state, moved)

      emit(state, "change_status", %{
        id: c.id,
        status: c.status,
        note: note,
        at: now(state),
        changed: %{}
      })

      moved
    end
  end

  defp move(state, c, status, note, patch \\ %{}) do
    moved = Change.transition(c, status, note, now(state), patch)
    put(state, moved)

    emit(state, "change_status", %{
      id: c.id,
      status: status,
      note: note,
      at: now(state),
      changed: moved |> Map.take(@patch_keys) |> Map.new(fn {k, v} -> {to_string(k), v} end)
    })

    moved
  end

  defp run_readbacks(state) do
    now = state.now_fn.()

    due =
      :ets.tab2list(state.table)
      |> Enum.map(&elem(&1, 1))
      |> Enum.filter(fn c ->
        c.status == "verified" and is_map(c.readback) and is_nil(c.readback[:result]) and
          due?(c.readback[:due_at], now)
      end)

    read =
      Enum.count(due, fn c ->
        enacted =
          Change.reached_at(c, "enacted") || Change.reached_at(c, "verified") || c.opened_at

        case windows(enacted, c.readback[:spec]) do
          {:ok, w} ->
            case state.query_fn.(c.readback[:spec], w) do
              {:ok, %{} = numbers} ->
                result =
                  Map.merge(
                    %{"at" => DateTime.to_iso8601(now)},
                    Map.new(numbers, fn {k, v} -> {to_string(k), v} end)
                  )

                rb = Map.put(c.readback, :result, result)

                moved =
                  Change.transition(c, "read_back", "readback recorded", now(state), %{
                    readback: rb
                  })

                put(state, moved)
                emit(state, "change_readback", %{id: c.id, at: now(state), readback: rb})
                true

              _ ->
                false
            end

          _ ->
            false
        end
      end)

    %{examined: length(due), read: read}
  rescue
    e ->
      Crane.FailSoft.record("evolution_ledger.readback", e)
      %{examined: 0, read: 0}
  end

  defp due?(at, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, t, _} -> DateTime.compare(now, t) != :lt
      _ -> false
    end
  end

  defp due?(_, _), do: false

  defp windows(enacted, spec) when is_binary(enacted) and is_map(spec) do
    days = int(spec["window_days"] || 14)

    case DateTime.from_iso8601(enacted) do
      {:ok, t, _} ->
        {:ok,
         %{
           before_from: DateTime.add(t, -days * 86_400, :second),
           enacted_at: t,
           after_to: DateTime.add(t, days * 86_400, :second)
         }}

      _ ->
        :error
    end
  end

  defp windows(_, _), do: :error

  @readback_sql """
  SELECT count(*) FILTER (WHERE e.created_at < $3::text::timestamptz),
         count(*) FILTER (WHERE e.created_at >= $3::text::timestamptz)
  FROM eventstore.events e
  WHERE e.event_type = $1::text
    AND e.created_at >= $2::text::timestamptz
    AND e.created_at < $4::text::timestamptz
    AND e.data @> $5::text::jsonb
  """

  @doc false
  def readback_sql, do: @readback_sql

  defp default_query(%{"metric" => "event_count", "event_type" => type} = spec, w) do
    binds = [
      type,
      DateTime.to_iso8601(w.before_from),
      DateTime.to_iso8601(w.enacted_at),
      DateTime.to_iso8601(w.after_to),
      Jason.encode!(spec["match"] || %{})
    ]

    case Crane.Repo.query(@readback_sql, binds, timeout: 60_000) do
      {:ok, %{rows: [[before, after_n]]}} ->
        {:ok, %{"before" => before, "after" => after_n, "metric" => "event_count"}}

      other ->
        {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp default_query(_spec, _w), do: {:error, :unknown_metric}

  defp replay(nil, _table), do: {0, false}

  defp replay(reader, table) when is_function(reader, 2) do
    rows = reader.(Evolution.stream(), @replay_limit) || []

    rows
    |> Enum.reverse()
    |> Enum.each(fn e ->
      type = Map.get(e, :type) || Map.get(e, "type")
      payload = Map.get(e, :payload) || Map.get(e, "payload") || %{}
      fold(table, type, payload)
    end)

    {length(rows), length(rows) >= @replay_limit}
  rescue
    e ->
      Logger.error("[evolution] ledger replay failed (starting empty): #{Exception.message(e)}")
      {0, false}
  end

  @doc false
  def fold(table, type, payload) when type in ["change_proposed", "change_observed"] do
    c = Change.from_payload(payload)
    if is_binary(c.id), do: :ets.insert(table, {c.id, c})
  end

  def fold(table, "change_status", p) do
    id = p["id"] || p[:id]

    case :ets.lookup(table, id) do
      [{_, c}] ->
        status = p["status"] || p[:status]
        note = p["note"] || p[:note]
        at = p["at"] || p[:at]

        c =
          if status == c.status and note,
            do: Change.annotate(c, note, at),
            else: Change.transition(c, status, note, at)

        :ets.insert(table, {id, Change.apply_patch(c, p["changed"] || p[:changed] || %{})})

      _ ->
        :ok
    end
  end

  def fold(table, "change_readback", p) do
    id = p["id"] || p[:id]

    case :ets.lookup(table, id) do
      [{_, c}] ->
        c = Change.transition(c, "read_back", "readback recorded", p["at"] || p[:at])

        :ets.insert(
          table,
          {id, Change.apply_patch(c, %{"readback" => p["readback"] || p[:readback]})}
        )

      _ ->
        :ok
    end
  end

  def fold(_table, _type, _payload), do: :ok

  defp default_soul(id) do
    Crane.ExpertiseDirectoryServer.get_soul(id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp default_trace(id), do: Crane.Trace.Router.get(id)

  defp default_close(trace, resolution, credits) do
    if exported?(Crane.Trace, :close_verified, 3),
      do: apply(Crane.Trace, :close_verified, [trace, resolution, credits]),
      else: Crane.Trace.Router.close(trace, resolution)
  end

  defp default_release(trace, holder, outcome, opts) do
    if exported?(Crane.Trace, :release_hold, 4),
      do: apply(Crane.Trace, :release_hold, [trace, holder, outcome, opts]),
      else: :skipped
  end

  defp default_credits(c) do
    case Crane.Evolution.Door.for_kind(c.door) do
      {:ok, mod} ->
        if function_exported?(mod, :credits, 1),
          do: List.wrap(mod.credits(c)),
          else: earned_credits(c)

      _ ->
        earned_credits(c)
    end
  rescue
    _ -> earned_credits(c)
  end

  defp earned_credits(%{workshop: w} = c) when is_binary(w) do
    with true <- exported?(Crane.Workshop, :credits, 1),
         %{} = ws <- Crane.Workshop.get(w),
         [_ | _] = credits <- apply(Crane.Workshop, :credits, [ws]) do
      credits
    else
      _ -> [%{actor: c.by, weight: 1.0}]
    end
  end

  defp earned_credits(c), do: [%{actor: c.by, weight: 1.0}]

  defp default_workshop(c), do: Crane.Workshop.on_change(c)

  defp default_board(%{"source_id" => sid} = attrs) do
    unless Enum.any?(Crane.AddressBoard.all_pending(), &(&1["source_id"] == sid)),
      do: Crane.AddressBoard.create(attrs)
  end

  defp exported?(mod, fun, arity),
    do: Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)

  defp call_door(fun) do
    case fun.() do
      {:ok, _} = ok -> ok
      {:error, atom, hint} when is_atom(atom) and is_binary(hint) -> {:error, atom, hint}
      {:error, other} -> {:error, :refused, "the door refused: #{inspect(other, limit: 8)}"}
      other -> {:error, :door_failed, "the door returned #{inspect(other, limit: 8)}"}
    end
  rescue
    e -> {:error, :door_failed, "the door raised: #{Exception.message(e)}"}
  catch
    :exit, reason -> {:error, :door_failed, "the door exited: #{inspect(reason, limit: 5)}"}
  end

  defp call_enact(fun) do
    fun.()
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp safe_text(fun) do
    case fun.() do
      s when is_binary(s) -> s
      other -> inspect(other, limit: 5)
    end
  rescue
    _ -> "would open its decision"
  end

  defp put(state, c), do: :ets.insert(state.table, {c.id, c})

  defp emit(state, type, payload) do
    state.emitter.(Evolution.stream(), type, Crane.JsonSafe.sanitize(payload))
    :ok
  rescue
    e ->
      Logger.warning("[evolution] ledger emit #{type} failed: #{Exception.message(e)}")
      :ok
  end

  defp now(state), do: state.now_fn.() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp field(soul, k), do: Map.get(soul, k) || Map.get(soul, to_string(k))

  defp int(n) when is_integer(n), do: n

  defp int(s) when is_binary(s),
    do:
      (case Integer.parse(s) do
         {n, _} -> n
         :error -> 0
       end)

  defp int(f) when is_float(f), do: trunc(f)
  defp int(_), do: 0

  defp to_s(nil), do: nil
  defp to_s(v) when is_atom(v), do: Atom.to_string(v)
  defp to_s(v), do: to_string(v)

  @ctx_keys ~w(by job_id channel trace workshop session origin signers electorate status door experiment change_id id
               expected_sha adversarial_seat convener members trace_basis)a
  defp to_atom_key(k) when is_atom(k), do: k
  defp to_atom_key(k) when is_binary(k), do: Enum.find(@ctx_keys, k, &(Atom.to_string(&1) == k))
end
