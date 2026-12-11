# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.CuriosityLoop do
  @moduledoc """
  Background loop that proposes and dispatches exploratory investigation cycles, called
  topics, for the improvement subsystem. Topics are stored as events on a single event-log
  stream and reconstructed from it on read, so the stream is the source of truth. The module
  owns topic intake and validation, topic updates limited to priority, sub-claims, and open or
  abandoned status, recording of human reviews of completed cycles, and the timing gates that
  decide when a topic is dispatched. It also classifies cycle outcomes and detects topics that
  are stuck or held for review.
  - add_topic/1 validates and files a topic, returning a duplicate id when an open topic has
    the same title
  - update_topic/2 applies whitelisted changes and rejects anything else
  - record_review/4 stores a grade for a dispatched cycle
  - dispatch_now/2 triggers an immediate cycle
  - mode/0 reports observe, active, or off
  """

  use GenServer
  require Logger

  alias Crane.EventLog
  alias Crane.Improvement.CycleGrounding
  alias Crane.Improvement.SubClaim
  alias Crane.Improvement.ShadowGrade
  alias Crane.Improvement.AddressBoardBridge
  alias Crane.Improvement.GapDetector
  alias Crane.JobQueue

  @stream "improvement:curiosity"
  def stream, do: @stream
  @curiosity_max_steps 20
  @curiosity_actor_id "curiosity_loop"
  @replay_window 10_000
  @updatable_fields ~w(priority sub_claims status)
  @update_annotations ~w(reason decided_by)
  @settable_statuses ~w(open abandoned)
  @event_defaults [
    min_priority: 3,
    backlog_threshold: 7,
    debounce_ms: 120_000,
    daily_cap: 2,
    spacing_minutes: 180,
    quiet_minutes: 20
  ]
  @review_grades ~w(real restatement ungrounded blocked no-run harmful)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec dispatch_now(String.t() | nil, keyword()) :: :ok | {:skip, String.t()}
  def dispatch_now(topic_id \\ nil, opts \\ []) do
    trigger = %{"trigger" => "direct", "trigger_detail" => opts[:via] && to_string(opts[:via])}
    GenServer.call(__MODULE__, {:dispatch_now, topic_id, trigger}, :timer.seconds(30))
  end

  @spec record_review(String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, String.t()} | {:error, term()}
  def record_review(job_id, grade, note \\ nil, by \\ nil)

  def record_review(job_id, grade, note, by) when is_binary(job_id) and is_binary(grade) do
    grade = String.downcase(grade)

    with true <- grade in @review_grades || {:error, {:unknown_grade, grade, @review_grades}},
         {:ok, events, _} <- EventLog.fetch(@stream, @replay_window),
         %{} = dispatch <-
           Enum.find(events, &(&1.type == "dispatched" and &1.payload["job_id"] == job_id)) ||
             {:error, :unknown_job} do
      EventLog.append(@stream, "cycle_reviewed", %{
        "job_id" => job_id,
        "topic_id" => dispatch.payload["topic_id"],
        "grade" => grade,
        "note" => note && String.slice(note, 0, 2000),
        "by" => by,
        "reviewed_at" => DateTime.to_iso8601(DateTime.utc_now())
      })

      Crane.Improvement.ReviewWriteback.after_review(job_id, grade, note, by)

      {:ok, job_id}
    end
  end

  def record_review(_, _, _, _), do: {:error, :bad_arguments}

  @spec add_topic(map()) :: {:ok, String.t()} | {:duplicate, String.t()} | {:error, term()}
  def add_topic(attrs) when is_map(attrs) do
    case Map.get(attrs, :title) do
      title when is_binary(title) and title != "" ->
        existing =
          EventLog.recent(@stream, @replay_window)
          |> reconstruct_topics()
          |> Map.values()
          |> Enum.find(fn t -> topic_open?(t) and t["title"] == title end)

        case existing do
          %{"topic_id" => existing_id} ->
            {:duplicate, existing_id}

          nil ->
            raw = List.wrap(Map.get(attrs, :sub_claims, []))
            base = %{"title" => title, "source" => Map.get(attrs, :source)}
            claims = SubClaim.normalize(raw, base)

            case SubClaim.validate(claims, base, SubClaim.explicit?(raw)) do
              {:error, reason} ->
                Logger.warning("[curiosity_loop] topic refused (#{inspect(reason)}): #{title}")
                {:error, reason}

              :ok ->
                topic_id = Map.get(attrs, :topic_id) || new_topic_id()

                topic =
                  %{
                    "topic_id" => topic_id,
                    "title" => title,
                    "source" => Map.get(attrs, :source),
                    "priority" => Map.get(attrs, :priority, 0),
                    "sub_claims" => claims,
                    "added_at" => DateTime.to_iso8601(DateTime.utc_now())
                  }
                  |> put_shape_warning(SubClaim.shape_warning(claims, base))

                EventLog.append(@stream, "topic_added", topic)
                notify_loop({:topic_added, topic})

                {:ok, topic_id}
            end
        end

      _ ->
        {:error, :missing_title}
    end
  end

  defp put_shape_warning(topic, nil), do: topic

  defp put_shape_warning(topic, warning) do
    Logger.warning(
      "[curiosity_loop] #{warning}: \"#{topic["title"]}\" has no checkable claim and cannot resolve as filed"
    )

    Map.put(topic, "shape_warning", warning)
  end

  @spec fetch_topics() :: {:ok, [map()]} | {:error, term()}
  def fetch_topics do
    case EventLog.fetch(@stream, @replay_window) do
      {:ok, events, _meta} ->
        {:ok,
         events
         |> reconstruct_topics()
         |> Map.values()
         |> Enum.sort_by(& &1["added_at"], :desc)}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec list_topics() :: [map()]
  def list_topics do
    case fetch_topics() do
      {:ok, topics} -> topics
      {:error, _} -> []
    end
  end

  @spec update_topic(String.t(), map()) ::
          {:ok, String.t()}
          | {:error, :unknown_topic | {:unsupported_changes, [String.t()]} | term()}
  def update_topic(topic_id, changes) when is_binary(topic_id) and is_map(changes) do
    changes = Map.new(changes, fn {k, v} -> {to_string(k), v} end)

    case Map.keys(changes) -- (@updatable_fields ++ @update_annotations) do
      [] -> apply_update(topic_id, changes)
      unsupported -> {:error, {:unsupported_changes, Enum.sort(unsupported)}}
    end
  end

  defp apply_update(topic_id, changes) do
    if Map.take(changes, @updatable_fields) == %{},
      do: {:error, {:unsupported_changes, []}},
      else: apply_update_checked(topic_id, changes)
  end

  defp apply_update_checked(topic_id, changes) do
    case validate_status(Map.get(changes, "status")) do
      :ok -> append_update(topic_id, changes)
      {:error, _} = err -> err
    end
  end

  defp append_update(topic_id, changes) do
    case fetch_topics() do
      {:ok, topics} ->
        if Enum.any?(topics, &(&1["topic_id"] == topic_id)) do
          EventLog.append(@stream, "topic_updated", %{
            "topic_id" => topic_id,
            "changes" => changes,
            "updated_at" => DateTime.to_iso8601(DateTime.utc_now())
          })

          {:ok, topic_id}
        else
          {:error, :unknown_topic}
        end

      {:error, reason} ->
        {:error, {:queue_unreadable, reason}}
    end
  end

  defp validate_status(nil), do: :ok
  defp validate_status(s) when s in @settable_statuses, do: :ok
  defp validate_status(other), do: {:error, {:unsettable_status, to_string(other)}}

  defp new_topic_id do
    suffix = :crypto.strong_rand_bytes(4) |> Base.url_encode64(padding: false)
    "topic-#{System.unique_integer([:positive, :monotonic])}-#{suffix}"
  end

  @spec mode() :: :observe | :active | :off
  def mode, do: GenServer.call(__MODULE__, :mode)

  @spec last_dispatch_at() :: DateTime.t() | nil
  def last_dispatch_at, do: GenServer.call(__MODULE__, :last_dispatch_at)

  @impl true
  def init(opts) do
    mode =
      Keyword.get(
        opts,
        :mode,
        Application.get_env(:crane, :curiosity_loop_mode, :observe)
      )

    enqueue_fn =
      Keyword.get(opts, :enqueue_fn, &default_enqueue/2)

    last_dispatch_at = Keyword.get_lazy(opts, :last_dispatch_at, &recover_last_dispatch/0)

    state = %{
      fallback_hour:
        Keyword.get(
          opts,
          :fallback_hour,
          Application.get_env(:crane, :curiosity_loop_fallback_hour_utc, 12)
        ),
      fallback_quiet_hours:
        Keyword.get(
          opts,
          :fallback_quiet_hours,
          Application.get_env(:crane, :curiosity_loop_fallback_quiet_hours, 12)
        ),
      now_fn: Keyword.get(opts, :now_fn, &DateTime.utc_now/0),
      wake_timer: nil,
      next_wake_at: nil,
      last_dispatch_at: last_dispatch_at,
      mode: mode,
      enqueue_fn: enqueue_fn,
      event_mode:
        Keyword.get(
          opts,
          :event_mode,
          Application.get_env(:crane, :curiosity_event_trigger_mode, :off)
        ),
      event_cfg:
        Keyword.merge(
          @event_defaults,
          Keyword.get(opts, :event_cfg, Application.get_env(:crane, :curiosity_event_trigger, []))
        ),
      event_pending: %{},
      event_timer: nil,
      event_dispatched_at: [],
      stuck_timer: nil,
      grade_fn: Keyword.get(opts, :grade_fn, &Crane.Improvement.TriggerGrade.run/0),
      window_slots:
        Keyword.get(
          opts,
          :window_slots,
          Application.get_env(:crane, :curiosity_window_slots_utc, [{0, 0}, {12, 0}])
        ),
      window_quiet_hours: Keyword.get(opts, :window_quiet_hours, 3),
      window_dispatch_fn: Keyword.get(opts, :window_dispatch_fn, &do_dispatch/3),
      window_timer: nil,
      window_next: nil
    }

    state = state |> schedule_wake() |> schedule_window()

    Logger.info(
      "[curiosity_loop] started, mode: #{mode}, last dispatch: #{inspect(last_dispatch_at)}, " <>
        "fallback wake: #{DateTime.to_iso8601(state.next_wake_at)}"
    )

    {:ok, state}
  end

  @impl true
  def handle_info(:wake, state) do
    state = do_wake_cycle(state)
    {:noreply, schedule_wake(state)}
  end

  def handle_info({:window_slot, {h, m}}, state) do
    detail = "clock:" <> format_slot({h, m})

    state =
      case window_slot_decision(state.now_fn.(), state.last_dispatch_at, state.window_quiet_hours) do
        :dispatch ->
          case state.window_dispatch_fn.(state, nil, %{
                 "trigger" => "direct",
                 "trigger_detail" => detail
               }) do
            {:ok, state} -> state
            {:skip, _reason, state} -> state
          end

        {:skip, reason} ->
          emit_skip(reason)

          Logger.info(
            "[curiosity_loop] #{detail}: #{reason}, last dispatch #{inspect(state.last_dispatch_at)}"
          )

          state
      end

    {:noreply, schedule_window(%{state | window_timer: nil})}
  end

  def handle_info(:event_wake, state) do
    {:noreply, do_event_wake(%{state | event_timer: nil})}
  end

  def handle_info(:surface_stuck, state) do
    AddressBoardBridge.sync_stuck_topics()
    {:noreply, %{state | stuck_timer: nil}}
  end

  @impl true
  def handle_cast({:topic_added, _topic}, %{event_mode: :off} = state), do: {:noreply, state}

  def handle_cast({:topic_added, topic}, state) do
    open = EventLog.recent(@stream, @replay_window) |> reconstruct_topics() |> Map.values()
    decision = event_wake_reason(topic, open, state.event_cfg)

    EventLog.append(@stream, "event_trigger_evaluated", %{
      "topic_id" => topic["topic_id"],
      "source" => topic["source"],
      "priority" => topic["priority"],
      "decision" => elem(decision, 0) |> to_string(),
      "reason" => elem(decision, 1)
    })

    case decision do
      {:wake, reason} ->
        timer =
          state.event_timer ||
            Process.send_after(self(), :event_wake, state.event_cfg[:debounce_ms])

        {:noreply,
         %{
           state
           | event_pending: Map.put(state.event_pending, topic["topic_id"], reason),
             event_timer: timer
         }}

      {:decline, _} ->
        {:noreply, state}
    end
  end

  def handle_cast(:topic_stuck, %{event_mode: :off} = state), do: {:noreply, state}

  def handle_cast(:topic_stuck, state) do
    timer = state.stuck_timer || Process.send_after(self(), :surface_stuck, 5_000)
    {:noreply, %{state | stuck_timer: timer}}
  end

  @impl true
  def handle_call({:dispatch_now, topic_id}, from, state),
    do: handle_call({:dispatch_now, topic_id, %{"trigger" => "direct"}}, from, state)

  def handle_call({:dispatch_now, topic_id, trigger}, _from, state) do
    window_call? =
      state.window_slots not in [nil, []] and
        String.starts_with?(to_string(trigger["trigger_detail"]), "window")

    case window_call? &&
           window_slot_decision(state.now_fn.(), state.last_dispatch_at, state.window_quiet_hours) do
      {:skip, reason} ->
        emit_skip(reason)
        {:reply, {:skip, reason}, state}

      _ ->
        case do_dispatch(state, topic_id, trigger) do
          {:ok, state} -> {:reply, :ok, state}
          {:skip, reason, state} -> {:reply, {:skip, reason}, state}
        end
    end
  end

  def handle_call(:mode, _from, state) do
    {:reply, state.mode, state}
  end

  def handle_call(:last_dispatch_at, _from, state) do
    {:reply, state.last_dispatch_at, state}
  end

  defp do_wake_cycle(state) do
    state =
      case fallback_decision(state.now_fn.(), state.last_dispatch_at, state.fallback_quiet_hours) do
        :dispatch ->
          case do_dispatch(state, nil, %{"trigger" => "scheduled"}) do
            {:ok, state} -> state
            {:skip, _reason, state} -> state
          end

        {:skip, reason} ->
          Crane.LlmBudget.maybe_autoarm(:scheduled_session_start)
          Crane.VendorBudget.maybe_autoarm(:scheduled_session_start)
          emit_skip(reason)

          Logger.info(
            "[curiosity_loop] fallback wake: #{reason}, last dispatch #{inspect(state.last_dispatch_at)}"
          )

          state
      end

    AddressBoardBridge.sync_stuck_topics()
    Task.start(fn -> Crane.Priors.Evidence.review() end)
    grade_fn = state.grade_fn

    Task.start(fn ->
      case safe_grade(grade_fn) do
        {:ok, counts} -> Logger.info("[curiosity_loop] trigger grades: #{inspect(counts)}")
        other -> Logger.warning("[curiosity_loop] trigger grading failed: #{inspect(other)}")
      end
    end)

    state
  end

  defp safe_grade(fun) do
    fun.()
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec event_wake_reason(map(), [map()], keyword()) :: {:wake, map()} | {:decline, String.t()}
  def event_wake_reason(topic, open_topics, cfg \\ []) do
    cfg = Keyword.merge(@event_defaults, cfg)
    source = to_string(topic["source"])
    priority = topic["priority"] || 0

    backlog =
      open_topics
      |> Enum.reject(&(&1["topic_id"] == topic["topic_id"]))
      |> Enum.count(&backlog_topic?/1)
      |> Kernel.+(1)

    cond do
      not event_source?(source) ->
        {:decline, "source_not_eligible"}

      String.starts_with?(source, "operator") ->
        {:wake, %{"rule" => "operator", "source" => source}}

      is_number(priority) and priority >= cfg[:min_priority] ->
        {:wake,
         %{
           "rule" => "high_priority",
           "min_priority" => cfg[:min_priority],
           "priority" => priority
         }}

      backlog >= cfg[:backlog_threshold] ->
        {:wake,
         %{"rule" => "backlog", "threshold" => cfg[:backlog_threshold], "count" => backlog}}

      true ->
        {:decline, "below_bar"}
    end
  end

  defp event_source?(""), do: false
  defp event_source?("internal"), do: false
  defp event_source?("channel:" <> _), do: false
  defp event_source?(_), do: true

  @doc false
  def backlog_topic?(topic), do: topic_open?(topic) and (topic["dispatch_count"] || 0) == 0

  @spec event_gate([map()], [DateTime.t()], DateTime.t(), keyword()) ::
          :go | {:defer, pos_integer()} | {:decline, String.t()}
  def event_gate(events, local, now, cfg \\ []) do
    cfg = Keyword.merge(@event_defaults, cfg)

    dispatches =
      Enum.filter(events, &(&1.type == "dispatched" and &1.payload["mode"] == "active"))

    event_times =
      (dispatches
       |> Enum.filter(&(&1.payload["trigger"] == "event"))
       |> Enum.map(&Crane.Improvement.TriggerGrade.at/1)) ++ local

    ago = fn t -> DateTime.diff(now, t, :second) end
    in_24h = Enum.count(event_times, &(ago.(&1) < 86_400))
    last_event = event_times |> Enum.map(ago) |> Enum.min(fn -> nil end)

    last_any =
      dispatches
      |> Enum.map(&ago.(Crane.Improvement.TriggerGrade.at(&1)))
      |> Enum.min(fn -> nil end)

    quiet_s = cfg[:quiet_minutes] * 60

    cond do
      in_24h >= cfg[:daily_cap] -> {:decline, "daily_cap"}
      last_event != nil and last_event < cfg[:spacing_minutes] * 60 -> {:decline, "spacing"}
      last_any != nil and last_any < quiet_s -> {:defer, (quiet_s - last_any) * 1000}
      true -> :go
    end
  end

  @rule_rank %{"operator" => 0, "high_priority" => 1, "backlog" => 2}

  defp do_event_wake(%{event_pending: pending} = state) when map_size(pending) == 0, do: state

  defp do_event_wake(state) do
    {topic_id, reason} =
      Enum.min_by(state.event_pending, fn {_id, r} ->
        {Map.get(@rule_rank, r["rule"], 9), -(r["priority"] || 0)}
      end)

    now = DateTime.utc_now()
    ids = Map.keys(state.event_pending)

    record = fn decision, extra ->
      EventLog.append(
        @stream,
        "event_wake",
        Map.merge(
          %{"decision" => decision, "topic_ids" => ids, "chosen" => topic_id, "reason" => reason},
          extra
        )
      )
    end

    case event_gate(
           EventLog.recent(@stream, @replay_window),
           state.event_dispatched_at,
           now,
           state.event_cfg
         ) do
      {:defer, ms} ->
        record.("deferred", %{"defer_ms" => ms})
        %{state | event_timer: Process.send_after(self(), :event_wake, ms)}

      {:decline, why} ->
        record.("declined", %{"gate" => why})
        %{state | event_pending: %{}}

      :go when state.event_mode == :observe ->
        record.("would_dispatch", %{})
        %{state | event_pending: %{}}

      :go ->
        target = if reason["rule"] == "backlog", do: :never_dispatched, else: topic_id

        trigger = %{
          "trigger" => "event",
          "trigger_reason" => reason,
          "trigger_detail" => "topic_added:#{topic_id}"
        }

        case do_dispatch(state, target, trigger) do
          {:ok, state} ->
            record.("dispatched", %{})
            %{state | event_pending: %{}, event_dispatched_at: [now | state.event_dispatched_at]}

          {:skip, why, state} ->
            record.("skipped", %{"skip" => why})
            %{state | event_pending: %{}}
        end
    end
  end

  defp notify_loop(msg) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, msg)
    end
  end

  defp do_dispatch(%{mode: :off} = state, _requested_topic_id, _trigger) do
    Logger.info("[curiosity_loop] skipped: the loop is off (CRANE_CURIOSITY_MODE=off)")
    {:skip, "mode_off", state}
  end

  defp do_dispatch(state, requested_topic_id, trigger) do
    Crane.LlmBudget.maybe_autoarm(:scheduled_session_start)
    Crane.VendorBudget.maybe_autoarm(:scheduled_session_start)
    consumer = Crane.Planes.eligibility_consumer("self-improvement", :curiosity_loop)

    unless Crane.Eligibility.eligible?(consumer) do
      emit_skip("ineligible_window")

      Logger.info("[curiosity_loop] skipped: outside eligible time window")
      {:skip, "ineligible_window", state}
    else
      topics = EventLog.recent(@stream, @replay_window) |> reconstruct_topics()
      unless is_binary(requested_topic_id), do: flag_overdue_stuck(topics)

      topic =
        case requested_topic_id do
          :never_dispatched ->
            select_from(topics, nil, never_dispatched: true) || select_from(topics, nil, [])

          id ->
            select_from(topics, id, [])
        end

      case topic do
        nil ->
          emit_skip("empty_queue")
          Logger.info("[curiosity_loop] skipped: no dispatchable topics in queue")
          {:skip, "empty_queue", state}

        topic ->
          now = DateTime.utc_now()
          topic_id = topic["topic_id"]

          case state.mode do
            :active ->
              job_payload = build_job_payload(topic)

              case state.enqueue_fn.(topic, job_payload) do
                {:ok, job_id} ->
                  emit_dispatched(topic_id, job_id, "active", trigger)

                  Logger.info(
                    "[curiosity_loop] dispatched topic #{topic_id} " <>
                      "(title: #{topic["title"]}, job: #{job_id})"
                  )

                  {:ok, %{state | last_dispatch_at: now}}

                {:error, reason} ->
                  emit_skip("enqueue_failed")

                  Logger.warning(
                    "[curiosity_loop] enqueue failed for topic #{topic_id}: #{inspect(reason)}"
                  )

                  {:skip, "enqueue_failed", state}
              end

            :observe ->
              job_id = "observe-#{topic_id}-#{System.unique_integer([:positive])}"

              emit_dispatched(topic_id, job_id, "observe", trigger)

              Logger.info(
                "[curiosity_loop] [OBSERVE] would dispatch topic #{topic_id} " <>
                  "(title: #{topic["title"]}), no real job created"
              )

              {:ok, %{state | last_dispatch_at: now}}
          end
      end
    end
  end

  @spec select_topic(String.t() | nil, keyword()) :: map() | nil
  def select_topic(requested_topic_id, opts \\ []) do
    EventLog.recent(@stream, @replay_window)
    |> reconstruct_topics()
    |> select_from(requested_topic_id, opts)
  end

  defp select_from(topics, requested_topic_id, opts) do
    ineligible = fetch_ineligible_actor_sources()

    if requested_topic_id do
      Map.get(topics, requested_topic_id)
      |> case do
        nil ->
          nil

        topic ->
          if topic_open?(topic) and topic_source_eligible?(topic, ineligible),
            do: topic,
            else: nil
      end
    else
      topics |> queue(Keyword.put(opts, :ineligible, ineligible)) |> List.first()
    end
  end

  @spec queue(%{String.t() => map()} | [map()], keyword()) :: [map()]
  def queue(topics, opts \\ [])

  def queue(topics, opts) when is_map(topics), do: queue(Map.values(topics), opts)

  def queue(topics, opts) when is_list(topics) do
    ineligible = Keyword.get(opts, :ineligible, MapSet.new())
    include_stuck? = Keyword.get(opts, :include_stuck, false)
    never_dispatched? = Keyword.get(opts, :never_dispatched, false)

    topics
    |> Enum.filter(&topic_open?/1)
    |> Enum.reject(&topic_in_flight?(&1))
    |> Enum.filter(&topic_source_eligible?(&1, ineligible))
    |> Enum.reject(&(not include_stuck? and held_for_review?(&1)))
    |> Enum.filter(&(not never_dispatched? or (&1["dispatch_count"] || 0) == 0))
    |> sort_queue()
  end

  @spec reconstruct_topics([map()]) :: %{String.t() => map()}
  def reconstruct_topics(events) do
    events
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn event, topics ->
      apply_event(topics, event)
    end)
  end

  defp apply_event(topics, %{type: "topic_added", payload: payload}) do
    topic_id = payload["topic_id"]

    if topic_id do
      topic = %{
        "topic_id" => topic_id,
        "title" => payload["title"],
        "source" => payload["source"],
        "priority" => payload["priority"] || 0,
        "sub_claims" => SubClaim.normalize(payload["sub_claims"] || [], payload),
        "added_at" => payload["added_at"] || to_string(DateTime.utc_now()),
        "last_dispatched_at" => nil,
        "dispatch_count" => 0,
        "last_completed_outcome" => nil,
        "status" => "open",
        "in_flight" => false
      }

      Map.put(topics, topic_id, topic)
    else
      topics
    end
  end

  defp apply_event(topics, %{type: "topic_updated", payload: payload}) do
    topic_id = payload["topic_id"]
    changes = payload["changes"] || %{}

    case Map.get(topics, topic_id) do
      nil ->
        topics

      topic ->
        topic =
          topic
          |> maybe_update("priority", changes)
          |> maybe_update("sub_claims", changes)
          |> then(fn t ->
            if is_list(changes["sub_claims"]),
              do: Map.put(t, "sub_claims", SubClaim.normalize(changes["sub_claims"], t)),
              else: t
          end)
          |> reopen_if_claim_reset(changes)
          |> settle_awaited_close(payload)

        topic =
          if changes["status"] do
            topic
            |> Map.put("status", changes["status"])
            |> Map.put("reason", changes["reason"])
            |> Map.put("decided_by", changes["decided_by"])
            |> Map.put("decided_at", payload["updated_at"])
          else
            topic
          end

        topic =
          if is_binary(payload["reason"]) and payload["reason"] != "" do
            topic |> Map.put("stuck", false) |> Map.put("reviewed_since_dispatch", true)
          else
            topic
          end

        Map.put(topics, topic_id, topic)
    end
  end

  defp apply_event(topics, %{type: "dispatched", payload: payload}) do
    topic_id = payload["topic_id"]
    mode = payload["mode"]

    case Map.get(topics, topic_id) do
      nil ->
        topics

      topic ->
        dispatch_count =
          if mode == "active",
            do: topic["dispatch_count"] + 1,
            else: topic["dispatch_count"]

        topic =
          topic
          |> Map.put(
            "last_dispatched_at",
            payload["dispatched_at"] || to_string(DateTime.utc_now())
          )
          |> Map.put("dispatch_count", dispatch_count)
          |> Map.put("in_flight", mode == "active")
          |> then(fn t ->
            if mode == "active",
              do:
                t
                |> Map.put("reviewed_before_dispatch", t["reviewed_since_dispatch"])
                |> Map.put("reviewed_since_dispatch", false),
              else: t
          end)
          |> Map.delete("close_awaiting_verdicts")

        Map.put(topics, topic_id, topic)
    end
  end

  defp apply_event(topics, %{type: "cycle_completed", payload: %{"outcome" => "no_run"} = payload}) do
    topic_id = payload["topic_id"]

    case Map.get(topics, topic_id) do
      nil ->
        topics

      topic ->
        topic =
          topic
          |> Map.put("in_flight", false)
          |> Map.update("dispatch_count", 0, &max((&1 || 0) - 1, 0))
          |> Map.put("reviewed_since_dispatch", topic["reviewed_before_dispatch"] == true)
          |> Map.put("last_no_run", payload["job_id"])

        Map.put(topics, topic_id, topic)
    end
  end

  defp apply_event(topics, %{type: "cycle_completed", payload: payload}) do
    topic_id = payload["topic_id"]

    case Map.get(topics, topic_id) do
      nil ->
        topics

      topic ->
        outcome = payload["outcome"]

        topic =
          topic
          |> Map.put("last_completed_outcome", outcome)
          |> Map.put("in_flight", false)

        topic = Map.delete(topic, "close_awaiting_verdicts")

        topic =
          cond do
            Map.has_key?(payload, "grounding") and decisive?(outcome, payload) and
                all_sub_claims_resolved?(topic) ->
              Map.put(topic, "status", "resolved")

            Map.has_key?(payload, "grounding") and decisive?(outcome, payload) ->
              Map.put(topic, "close_awaiting_verdicts", payload["job_id"] || true)

            not Map.has_key?(payload, "grounding") and outcome == "succeeded" and
                all_claims_resolved_ungated?(topic) ->
              Map.put(topic, "status", "resolved")

            true ->
              topic
          end

        Map.put(topics, topic_id, topic)
    end
  end

  defp settle_awaited_close(%{"close_awaiting_verdicts" => job} = topic, payload) do
    topic = Map.delete(topic, "close_awaiting_verdicts")
    same_cycle? = job == true or payload["job_id"] in [nil, job]

    if verdict_sync?(payload) and same_cycle? and topic_open?(topic) and
         all_sub_claims_resolved?(topic),
       do: Map.put(topic, "status", "resolved"),
       else: topic
  end

  defp settle_awaited_close(topic, _payload), do: topic

  defp verdict_sync?(payload),
    do: not Map.has_key?(payload, "reason") and not Map.has_key?(payload, "updated_at")

  defp reopen_if_claim_reset(%{"status" => "resolved"} = topic, %{"sub_claims" => claims})
       when is_list(claims) do
    if all_sub_claims_resolved?(topic), do: topic, else: Map.put(topic, "status", "open")
  end

  defp reopen_if_claim_reset(topic, _changes), do: topic

  defp decisive?("succeeded", _payload), do: true
  defp decisive?("failed", _payload), do: false
  defp decisive?(_outcome, payload), do: payload["grounding"] == "grounded"

  defp apply_event(topics, %{type: "topic_stuck", payload: payload}) do
    topic_id = payload["topic_id"]

    case Map.get(topics, topic_id) do
      nil ->
        topics

      topic ->
        topic = Map.put(topic, "stuck", true)
        Map.put(topics, topic_id, topic)
    end
  end

  defp apply_event(topics, _event), do: topics

  defp maybe_update(topic, key, changes) do
    case Map.get(changes, key) do
      nil -> topic
      value -> Map.put(topic, key, value)
    end
  end

  defp topic_open?(%{"status" => status}) do
    status not in ["resolved", "abandoned"]
  end

  @doc false
  def topic_in_flight?(topic, now \\ DateTime.utc_now())

  def topic_in_flight?(%{"in_flight" => true} = topic, now) do
    timeout_h = Application.get_env(:crane, :curiosity_in_flight_timeout_hours, 6)

    case DateTime.from_iso8601(to_string(topic["last_dispatched_at"])) do
      {:ok, at, _} -> DateTime.diff(now, at, :second) < timeout_h * 3600
      _ -> true
    end
  end

  def topic_in_flight?(_, _), do: false

  defp all_sub_claims_resolved?(%{"sub_claims" => claims} = topic) when is_list(claims) do
    terminal =
      if record_topic?(topic),
        do: ["keep", "discard"],
        else: ["keep", "discard", "genuinely_open"]

    checkables = SubClaim.checkables(claims)
    checkables != [] and Enum.all?(checkables, fn claim -> claim["status"] in terminal end)
  end

  defp all_sub_claims_resolved?(_), do: false

  defp all_claims_resolved_ungated?(%{"sub_claims" => claims} = topic) when is_list(claims) do
    terminal =
      if record_topic?(topic),
        do: ["keep", "discard"],
        else: ["keep", "discard", "genuinely_open"]

    claims != [] and Enum.all?(claims, fn claim -> claim["status"] in terminal end)
  end

  defp all_claims_resolved_ungated?(_), do: false

  @doc false
  def record_topic?(topic), do: SubClaim.record_topic?(topic)

  defp sort_queue(topics) do
    Enum.sort_by(topics, fn topic ->
      priority = -(topic["priority"] || 0)
      last_dispatched = topic["last_dispatched_at"] || ""
      added_at = topic["added_at"] || ""

      {priority, last_dispatched, added_at}
    end)
  end

  @spec topic_source_eligible?(map(), MapSet.t()) :: boolean()
  def topic_source_eligible?(%{"source" => source}, ineligible_sources)
      when is_binary(source) do
    not MapSet.member?(ineligible_sources, source)
  end

  def topic_source_eligible?(_, _), do: true

  @spec fetch_ineligible_actor_sources() :: MapSet.t()
  def fetch_ineligible_actor_sources do
    Crane.ExpertiseDirectoryServer.list_actors()
    |> Enum.reject(fn %{id: id} ->
      soul = Crane.ExpertiseDirectoryServer.get_soul(id)
      soul != nil and Map.get(soul, :curiosity_eligible) == true
    end)
    |> Enum.map(& &1.id)
    |> MapSet.new()
  rescue
    e ->
      Crane.FailSoft.record("curiosity_loop.fetch_ineligible_actor_sources", e)
      MapSet.new()
  end

  @spec classify_outcome(non_neg_integer(), non_neg_integer(), String.t() | nil) :: String.t()
  def classify_outcome(sub_claims_resolved, artifacts_produced, result_text) do
    rationalization_hit = GapDetector.detect_research_rationalization(result_text)

    cond do
      rationalization_hit != nil ->
        "failed"

      sub_claims_resolved > 0 and artifacts_produced > 0 ->
        "succeeded"

      sub_claims_resolved > 0 and artifacts_produced == 0 ->
        "genuinely_open"

      true ->
        "wasted_motion"
    end
  end

  @spec record_cycle_completed(String.t(), String.t(), map()) :: String.t()
  def record_cycle_completed(topic_id, job_id, metrics) do
    sub_claims_resolved = Map.get(metrics, :sub_claims_resolved, 0)
    artifacts_produced = Map.get(metrics, :artifacts_produced, 0)
    result_text = Map.get(metrics, :result_text)

    rationalization_hits =
      if GapDetector.detect_research_rationalization(result_text),
        do: 1,
        else: 0

    halt = Map.get(metrics, :halt)

    outcome =
      classify_outcome(sub_claims_resolved, artifacts_produced, result_text) |> no_run(halt)

    cycle =
      %{
        "topic_id" => topic_id,
        "job_id" => job_id,
        "sub_claims_resolved" => sub_claims_resolved,
        "artifacts_produced" => artifacts_produced,
        "rationalization_hits" => rationalization_hits,
        "outcome" => outcome
      }
      |> Map.merge(grounding_fields(metrics))
      |> Map.merge(undecided_fields(metrics))
      |> Map.merge(halt_fields(halt))

    EventLog.append(@stream, "cycle_completed", cycle)

    if outcome != "no_run",
      do: maybe_emit_stuck(topic_id, cycle, Map.get(metrics, :synced_claims))

    outcome
  end

  defp no_run("wasted_motion", %{} = _halt), do: "no_run"
  defp no_run(outcome, _halt), do: outcome

  defp halt_fields(%{halt: halt, step: step, ran: ran}),
    do: %{"halt" => to_string(halt), "halt_step" => step, "ran" => ran}

  defp halt_fields(_), do: %{}

  @spec infrastructure_halt(String.t(), term(), [map()]) :: Crane.Jobs.Ending.halt() | nil
  def infrastructure_halt(job_id, result, events) do
    outcome = if is_map(result), do: {:done, result}, else: result

    Crane.Jobs.Ending.halt(outcome) ||
      if(Crane.Jobs.Ending.unanswered(outcome),
        do: Crane.Jobs.Ending.halt_of(job_id, events_fn: fn _ -> events end)
      )
  end

  @doc false
  @spec grounding_fields(map()) :: map()
  def grounding_fields(metrics) do
    case Map.get(metrics, :grounding) do
      nil ->
        %{}

      class ->
        %{
          "grounding" => to_string(class),
          "anchors_read" => Map.get(metrics, :anchors_read, []),
          "verdicts_unsupported" => Map.get(metrics, :verdicts_unsupported, 0),
          "verdicts_out_of_scope" => Map.get(metrics, :verdicts_out_of_scope, []),
          "verdicts_on_guidance" => Map.get(metrics, :verdicts_on_guidance, []),
          "effects_claimed_unrecorded" => Map.get(metrics, :effects_claimed_unrecorded, []),
          "named_unread" => Map.get(metrics, :named_unread, []),
          "cut_read" => Map.get(metrics, :cut_read, [])
        }
    end
  end

  @doc false
  def undecided_fields(metrics) do
    case Map.fetch(metrics, :undecided) do
      {:ok, list} ->
        %{
          "undecided" => list,
          "genuinely_open_unexplained" => Map.get(metrics, :genuinely_open_unexplained, []),
          "undecided_stray" => Map.get(metrics, :undecided_stray, [])
        }

      :error ->
        %{}
    end
  end

  @artifact_tools ~w(create_initiative report_gap notify)

  @spec note_completion(String.t(), map(), term()) :: :ok
  def note_completion(job_id, payload, result) do
    case curiosity_topic(payload) do
      nil -> :ok
      topic_id -> do_note_completion(job_id, topic_id, result, payload)
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "[curiosity_loop] note_completion failed for #{job_id}: #{Exception.message(e)}"
      )

      :ok
  end

  @spec curiosity_topic(map()) :: String.t() | nil
  def curiosity_topic(payload) when is_map(payload) do
    actor = Map.get(payload, "actor_id") || Map.get(payload, :actor_id)
    topic_id = Map.get(payload, "topic_id") || Map.get(payload, :topic_id)

    if actor == @curiosity_actor_id and is_binary(topic_id), do: topic_id, else: nil
  end

  def curiosity_topic(_), do: nil

  defp do_note_completion(job_id, topic_id, result, payload) do
    result_text = result_text(result)
    parsed = parse_verdicts(result_text)
    undecided = classify_undecided(parsed, parse_undecided(result_text))
    claims = topic_claims(topic_id)
    guidance_ids = claims |> SubClaim.guidance() |> Enum.map(& &1["id"])
    {on_guidance, verdicts} = Enum.split_with(parsed, fn {id, _} -> id in guidance_ids end)
    events = EventLog.recent("job:#{job_id}", 500)
    goal = Map.get(payload, "goal") || Map.get(payload, :goal)
    evidence = CycleGrounding.evidence(events, job_id)
    reads = Crane.Jobs.ReadCoverage.of_events(events)
    grounding = CycleGrounding.classify(result_text, evidence, goal, job_id, reads: reads)

    {resolving, unsupported} =
      if grounding.class == :grounded,
        do: {verdicts, []},
        else: Enum.split_with(verdicts, fn {_id, v} -> v == "genuinely_open" end)

    scoped =
      CycleGrounding.scope(
        resolving,
        result_text,
        goal,
        evidence,
        job_id,
        SubClaim.scope_referents(claims)
      )

    resolving = scoped.resolving

    out_of_scope =
      Enum.map(scoped.out_of_scope, fn %{id: id, reason: reason} -> "#{id}:#{reason}" end)

    synced =
      sync_sub_claim_statuses(
        topic_id,
        job_id,
        claims,
        resolving ++ on_guidance,
        Map.new(undecided.explained)
      )

    metrics = %{
      sub_claims_resolved:
        Enum.count(resolving, fn {_id, verdict} -> verdict in ["keep", "discard"] end),
      artifacts_produced: count_artifacts(events),
      result_text: result_text,
      grounding: grounding.class,
      anchors_read: Enum.take(grounding.read, 6),
      named_unread: grounding.named_unread,
      cut_read: grounding.cut_read,
      verdicts_unsupported: length(unsupported) + length(scoped.out_of_scope),
      verdicts_out_of_scope: out_of_scope,
      verdicts_on_guidance: Enum.map(on_guidance, fn {id, _} -> id end),
      synced_claims: synced,
      effects_claimed_unrecorded: CycleGrounding.claimed_effects(result_text, events),
      undecided: for({id, t} <- undecided.explained, do: %{"id" => id, "text" => t}),
      genuinely_open_unexplained: undecided.unexplained,
      undecided_stray: undecided.stray,
      halt: infrastructure_halt(job_id, result, events)
    }

    outcome = record_cycle_completed(topic_id, job_id, metrics)

    ShadowGrade.after_cycle(
      %{
        "job_id" => job_id,
        "topic_id" => topic_id,
        "outcome" => outcome,
        "sub_claims_resolved" => metrics.sub_claims_resolved,
        "goal" => goal,
        "close" => result_text,
        "events" => events
      }
      |> Map.merge(grounding_fields(metrics))
    )

    Logger.info(
      "[curiosity_loop] cycle completed for topic #{topic_id} (job #{job_id}): #{outcome}"
    )
  end

  @spec result_text(term()) :: String.t() | nil
  def result_text(%{result: text}) when is_binary(text), do: text
  def result_text(%{"result" => text}) when is_binary(text), do: text

  def result_text(%{halted: true} = result),
    do: "job halted: #{inspect(Map.get(result, :reason))}"

  def result_text({:error, reason}), do: "job error: #{inspect(reason)}"
  def result_text(_), do: nil

  @spec parse_verdicts(String.t() | nil) :: [{String.t(), String.t()}]
  def parse_verdicts(nil), do: []

  def parse_verdicts(text) when is_binary(text) do
    ~r/VERDICT\s+(\S+?):\s*(KEEP|DISCARD|GENUINELY_OPEN)/i
    |> Regex.scan(text)
    |> Enum.map(fn [_, id, verdict] -> {id, String.downcase(verdict)} end)
    |> Enum.uniq_by(fn {id, _} -> id end)
  end

  @undecided_clip 400

  @spec parse_undecided(String.t() | nil) :: [{String.t(), String.t()}]
  def parse_undecided(nil), do: []

  def parse_undecided(text) when is_binary(text) do
    ~r/^[ \t]*UNDECIDED\s+(\S+?):[ \t]*(\S[^\n]*)$/m
    |> Regex.scan(text)
    |> Enum.map(fn [_, id, t] -> {id, clip_undecided(String.trim(t))} end)
    |> Enum.reject(fn {_, t} -> t == "" end)
    |> Enum.uniq_by(fn {id, _} -> id end)
  end

  defp clip_undecided(t) when byte_size(t) > @undecided_clip,
    do: String.slice(t, 0, @undecided_clip) <> "…"

  defp clip_undecided(t), do: t

  @spec classify_undecided([{String.t(), String.t()}], [{String.t(), String.t()}]) :: map()
  def classify_undecided(verdicts, undecided) do
    open_ids = for {id, "genuinely_open"} <- verdicts, do: id
    {explained, stray} = Enum.split_with(undecided, fn {id, _} -> id in open_ids end)

    %{
      explained: explained,
      unexplained: open_ids -- Enum.map(explained, &elem(&1, 0)),
      stray: Enum.map(stray, &elem(&1, 0))
    }
  end

  @undecided_kept 3
  defp put_undecided(claim, nil, _job_id, _at), do: claim

  defp put_undecided(claim, text, job_id, at) do
    prior = claim["undecided"] |> List.wrap() |> Enum.filter(&is_map/1)

    Map.put(
      claim,
      "undecided",
      Enum.take([%{"text" => text, "job_id" => job_id, "at" => at} | prior], @undecided_kept)
    )
  end

  defp count_artifacts(events) when is_list(events) do
    Enum.count(events, fn e -> e.type == "tool_result" and artifact_result?(e.payload) end)
  end

  defp artifact_result?(payload) do
    tool = Map.get(payload, "tool") || Map.get(payload, :tool)
    ok = Map.get(payload, "ok") || Map.get(payload, :ok)

    ok == true and to_string(tool) in @artifact_tools
  end

  defp sync_sub_claim_statuses(topic_id, job_id, claims, verdicts, undecided \\ %{})
  defp sync_sub_claim_statuses(_topic_id, _job_id, _claims, [], _undecided), do: nil

  defp sync_sub_claim_statuses(topic_id, job_id, claims, verdicts, undecided) do
    verdict_map = Map.new(verdicts)
    at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    case claims do
      claims when is_list(claims) and claims != [] ->
        updated =
          Enum.map(claims, fn claim ->
            case Map.get(verdict_map, claim["id"]) do
              "genuinely_open" ->
                claim
                |> Map.put("status", "genuinely_open")
                |> put_undecided(Map.get(undecided, claim["id"]), job_id, at)

              verdict when verdict in ["keep", "discard"] ->
                Map.put(claim, "status", verdict)

              _ ->
                claim
            end
          end)

        if updated != claims do
          EventLog.append(@stream, "topic_updated", %{
            "topic_id" => topic_id,
            "job_id" => job_id,
            "changes" => %{"sub_claims" => updated}
          })

          updated
        end

      _ ->
        nil
    end
  end

  defp topic_claims(topic_id) do
    case EventLog.recent(@stream, @replay_window) |> reconstruct_topics() |> Map.get(topic_id) do
      %{"sub_claims" => claims} when is_list(claims) -> claims
      _ -> []
    end
  end

  @spec build_job_payload(map()) :: map()
  def build_job_payload(topic) do
    claims = SubClaim.normalize(List.wrap(topic["sub_claims"]), topic)
    checkables = SubClaim.checkables(claims)
    guidance = SubClaim.guidance(claims)

    sub_claims_text =
      case checkables do
        [] -> "(no sub-claims)"
        list -> Enum.map_join(list, "\n", &SubClaim.render/1)
      end

    undecided_text = undecided_block(checkables)

    guidance_text =
      case guidance do
        [] ->
          ""

        list ->
          "\n\nFurther questions (answer in your closing text where the sub-claims above hold; no VERDICT line for these):\n" <>
            Enum.map_join(list, "\n", fn g -> "- #{g["id"] || "?"}: #{g["text"]}" end)
      end

    goal = """
    Self-improvement research: #{topic["title"]}

    Sub-claims:
    #{sub_claims_text}#{undecided_text}#{guidance_text}

    Investigate this topic. For each sub-claim, state a verdict on its own \
    line in exactly this form: "VERDICT <sub-claim-id>: KEEP" (the claim \
    holds), "VERDICT <sub-claim-id>: DISCARD" (false or irrelevant), or \
    "VERDICT <sub-claim-id>: GENUINELY_OPEN" (insufficient evidence either \
    way). A KEEP or DISCARD counts only when your closing text names what you \
    read that decides it (a job id, a record line, a date from a record) — a \
    verdict that names nothing you read leaves the claim open. Under every \
    GENUINELY_OPEN add one line in exactly this form: "UNDECIDED <sub-claim-id>: \
    <the record, tool or capability that would decide it, and why this job could \
    not read it>" — a GENUINELY_OPEN without that line is recorded as no answer, \
    not as an open question. Produce \
    concrete artifacts for resolved claims — use the create_initiative tool \
    for work that deserves its own initiative. If you are blocked and need \
    Operator's or Engineer's input, call the notify tool to leave them an \
    addressed question instead of guessing.#{evidence_method(topic, sub_claims_text <> guidance_text)}
    """

    %{
      "goal" => String.trim(goal),
      "max_steps" => @curiosity_max_steps,
      "topic_id" => topic["topic_id"],
      "channel" => "curiosity_loop",
      "actor_id" => @curiosity_actor_id,
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: "curiosity_loop"},
      "routing_profile" => "stronger"
    }
  end

  @doc false
  def undecided_block(checkables) do
    lines =
      for c <- checkables,
          c["status"] == "genuinely_open",
          [u | _] <- [List.wrap(c["undecided"]) |> Enum.filter(&is_map/1)] do
        "- #{c["id"]} (#{u["job_id"]}, #{String.slice(to_string(u["at"]), 0, 10)}): #{u["text"]}"
      end

    case lines do
      [] ->
        ""

      _ ->
        "\n\nLeft undecided by earlier cycles — what they said would decide it:\n" <>
          Enum.join(lines, "\n") <>
          "\nStart from that record; if it still cannot be read from here, say so in your UNDECIDED line rather than repeating the earlier one."
    end
  end

  @doc false
  def evidence_method(topic, sub_claims_text) do
    text = to_string(topic["title"]) <> "\n" <> to_string(sub_claims_text)

    if Regex.match?(~r/\bjob-\d+-[0-9a-f]{4,}\b/, text) do
      "\n\n" <>
        "Method — work from records, not from memory: (1) The sub-claims name job ids. Call " <>
        "job_record with action \"get\" and each job_id ONCE to read what that job actually DID: its " <>
        "ending, the computed signals (repeated identical calls, failed calls, guard halts, the verdict " <>
        "on its report) and one STEPS line per call→result. Where a result is cut short and matters — " <>
        "above all the result of a call the job kept repeating — read it whole with event: <n>. " <>
        "job_record action \"conversation\" lists a conversation's turns and their job ids. " <>
        "(2) Name the mechanism in the record's own terms: what the call returned, and what in that " <>
        "result made repeating or stopping the job's next move — cite the job id and entry number. If " <>
        "several jobs failed the same way, say what they share. (3) KEEP or DISCARD must rest on a " <>
        "record you read in THIS job; if you read none, the verdict is GENUINELY_OPEN. (4) A record's " <>
        "denials and blockers happened to THAT job, not to you: do not escalate them as your own, and " <>
        "do not ask anyone how to find a record before you have tried job_record."
    else
      ""
    end
  end

  defp default_enqueue(_topic, job_payload) do
    JobQueue.enqueue("llm_react", job_payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: job_payload["max_steps"]
    )
  end

  defp schedule_wake(state) do
    if state.wake_timer, do: Process.cancel_timer(state.wake_timer)
    now = state.now_fn.()
    at = next_fallback_at(now, state.fallback_hour)
    timer = Process.send_after(self(), :wake, DateTime.diff(at, now, :millisecond))
    %{state | wake_timer: timer, next_wake_at: at}
  end

  @spec next_fallback_at(DateTime.t(), 0..23) :: DateTime.t()
  def next_fallback_at(now, hour) do
    today = DateTime.new!(DateTime.to_date(now), Time.new!(hour, 0, 0), "Etc/UTC")

    if DateTime.diff(today, now, :second) >= 60,
      do: today,
      else: DateTime.add(today, 86_400, :second)
  end

  @spec fallback_decision(DateTime.t(), DateTime.t() | nil, number()) ::
          :dispatch | {:skip, String.t()}
  def fallback_decision(_now, nil, _quiet_hours), do: :dispatch

  def fallback_decision(now, %DateTime{} = last, quiet_hours) do
    if DateTime.diff(now, last, :second) < quiet_hours * 3600,
      do: {:skip, "fallback_recent_dispatch"},
      else: :dispatch
  end

  defp schedule_window(%{window_slots: slots} = state) when is_list(slots) and slots != [] do
    if state.window_timer, do: Process.cancel_timer(state.window_timer)
    now = state.now_fn.()
    {at, slot} = next_window_at(now, slots)
    timer = Process.send_after(self(), {:window_slot, slot}, DateTime.diff(at, now, :millisecond))
    %{state | window_timer: timer, window_next: at}
  end

  defp schedule_window(state), do: %{state | window_timer: nil, window_next: nil}

  @spec next_window_at(DateTime.t(), [{0..23, 0..59}]) :: {DateTime.t(), {0..23, 0..59}}
  def next_window_at(now, slots) do
    slots
    |> Enum.map(fn {h, m} = slot ->
      today = DateTime.new!(DateTime.to_date(now), Time.new!(h, m, 0), "Etc/UTC")

      at =
        if DateTime.diff(today, now, :second) >= 60,
          do: today,
          else: DateTime.add(today, 86_400, :second)

      {at, slot}
    end)
    |> Enum.min_by(fn {at, _} -> DateTime.to_unix(at) end)
  end

  @spec window_slot_decision(DateTime.t(), DateTime.t() | nil, number()) ::
          :dispatch | {:skip, String.t()}
  def window_slot_decision(_now, nil, _quiet_hours), do: :dispatch

  def window_slot_decision(now, %DateTime{} = last, quiet_hours) do
    if DateTime.diff(now, last, :second) < quiet_hours * 3600,
      do: {:skip, "window_recent_dispatch"},
      else: :dispatch
  end

  defp format_slot({h, m}), do: :io_lib.format("~2..0B:~2..0B", [h, m]) |> to_string()

  @spec recover_last_dispatch() :: DateTime.t() | nil
  def recover_last_dispatch do
    EventLog.recent(@stream, 100)
    |> Enum.find(fn e -> e.type == "dispatched" end)
    |> case do
      nil -> nil
      event -> event.at
    end
  end

  defp emit_skip(reason) do
    EventLog.append(@stream, "skip", %{
      "reason" => reason
    })
  end

  defp emit_dispatched(topic_id, job_id, mode, trigger) do
    EventLog.append(
      @stream,
      "dispatched",
      Map.merge(
        %{
          "topic_id" => topic_id,
          "job_id" => job_id,
          "actor_id" => "curiosity_loop",
          "mode" => mode,
          "dispatched_at" => DateTime.to_iso8601(DateTime.utc_now())
        },
        Map.reject(trigger, fn {_k, v} -> is_nil(v) end)
      )
    )
  end

  defp flag_overdue_stuck(topics) do
    topics
    |> Map.values()
    |> Enum.filter(&(held_for_review?(&1) and &1["stuck"] != true and not topic_in_flight?(&1)))
    |> tap(fn overdue -> if overdue != [], do: notify_loop(:topic_stuck) end)
    |> Enum.each(fn topic ->
      EventLog.append(@stream, "topic_stuck", %{
        "topic_id" => topic["topic_id"],
        "dispatch_count" => topic["dispatch_count"],
        "last_resolution_at" => nil,
        "flagged_at" => "selection"
      })

      Logger.info(
        "[curiosity_loop] topic #{topic["topic_id"]} flagged stuck at selection (#{topic["dispatch_count"]} dispatches, last outcome #{inspect(topic["last_completed_outcome"])})"
      )
    end)
  rescue
    e -> Logger.warning("[curiosity_loop] flag_overdue_stuck failed: #{Exception.message(e)}")
  catch
    :exit, _ -> :ok
  end

  defp maybe_emit_stuck(topic_id, cycle, synced_claims) do
    topics = reconstruct_topics(EventLog.recent(@stream, @replay_window))

    case Map.get(topics, topic_id) do
      nil ->
        :ok

      topic ->
        if stuck_after_cycle?(topics, topic_id, cycle, synced_claims) do
          EventLog.append(@stream, "topic_stuck", %{
            "topic_id" => topic_id,
            "dispatch_count" => topic["dispatch_count"],
            "last_resolution_at" => nil
          })

          notify_loop(:topic_stuck)

          Logger.info(
            "[curiosity_loop] topic #{topic_id} is stuck (#{topic["dispatch_count"]} dispatches, no resolution)"
          )
        end
    end
  end

  @spec stuck_after_cycle?(map(), String.t(), String.t() | map(), [map()] | nil) :: boolean()
  def stuck_after_cycle?(topics, topic_id, cycle, synced_claims \\ nil)

  def stuck_after_cycle?(topics, topic_id, outcome, synced_claims) when is_binary(outcome),
    do: stuck_after_cycle?(topics, topic_id, %{"outcome" => outcome}, synced_claims)

  def stuck_after_cycle?(topics, topic_id, %{} = cycle, synced_claims) do
    topics
    |> then(fn ts ->
      if is_list(synced_claims),
        do:
          apply_event(ts, %{
            type: "topic_updated",
            payload: %{
              "topic_id" => topic_id,
              "job_id" => cycle["job_id"],
              "changes" => %{"sub_claims" => synced_claims}
            }
          }),
        else: ts
    end)
    |> apply_event(%{type: "cycle_completed", payload: Map.put(cycle, "topic_id", topic_id)})
    |> Map.get(topic_id)
    |> stuck_now?()
  end

  @spec stuck_now?(map()) :: boolean()
  def stuck_now?(%{} = topic) do
    topic_open?(topic) and (topic["dispatch_count"] || 0) >= 3 and
      topic["last_completed_outcome"] != "succeeded"
  end

  def stuck_now?(_), do: false

  @spec held_for_review?(map()) :: boolean()
  def held_for_review?(%{} = topic) do
    (topic["stuck"] == true or stuck_now?(topic)) and topic["reviewed_since_dispatch"] != true
  end

  def held_for_review?(_), do: false
end
