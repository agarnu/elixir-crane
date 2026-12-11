# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.InquiryServer do
  @moduledoc """
  Owns the lifecycle of inquiries, the questions one actor asks another. Inquiries are held in
  a protected ETS table and rebuilt at startup from the inquiries event stream, to which every
  state change is appended. Each question is capped per asker, collapsed when it repeats
  within a window, and routed to a responder module or to an answering job. Answers are
  validated, and those not from a responder are checked for grounding. Declines, expiry, and
  failed delivery close an inquiry with a reason.
  - ask/2 opens and delivers an inquiry; answer/4 and decline/4 accept only the addressee or
    its tutor
  - tick/1 expires overdue inquiries and prunes old closed ones
  - route/2 resolves an addressee to a responder, a job, or an error
  - Config keys: :inquiry_mode, :inquiry_ttl_seconds, :inquiry_max_open,
    :inquiry_repeat_window_seconds, :inquiry_responders
  """

  use GenServer
  require Logger

  alias Crane.{EventLog, Inquiry}
  alias Crane.ExpertiseDirectoryServer, as: EDS

  @table :crane_inquiries
  @stream "inquiries"
  @channel "wake"
  @answer_max_steps 6
  @replay_limit 500

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def stream, do: @stream
  def channel, do: @channel

  @spec mode() :: :off | :observe | :enact
  def mode do
    case Application.get_env(:crane, :inquiry_mode, :enact) do
      m when m in [:off, :observe, :enact] -> m
      _ -> :enact
    end
  end

  def ttl_seconds, do: Application.get_env(:crane, :inquiry_ttl_seconds, 24 * 3600)
  def max_open, do: Application.get_env(:crane, :inquiry_max_open, 5)
  def repeat_window_seconds, do: Application.get_env(:crane, :inquiry_repeat_window_seconds, 3600)

  @spec responders() :: %{String.t() => module()}
  def responders do
    Map.merge(
      %{"system:spawn-sweep" => Crane.Governance.SpawnProposal.SweepResponder},
      Application.get_env(:crane, :inquiry_responders, %{})
    )
  end

  @spec ask(map(), keyword()) :: {:ok, Inquiry.t()} | {:error, term()}
  def ask(attrs, opts \\ []) when is_map(attrs) do
    server = Keyword.get(opts, :server, __MODULE__)
    from = attrs |> Map.get(:from) |> clean()
    to = attrs |> Map.get(:to) |> clean()
    topic = attrs |> Map.get(:topic) |> clean()

    with :ok <- if(mode() == :off, do: {:error, :off}, else: :ok),
         :ok <- if(from, do: :ok, else: {:error, {:invalid, "from: the asking actor"}}),
         :ok <- if(to, do: :ok, else: {:error, {:invalid, "to: the actor asked"}}),
         :ok <-
           if(from != to,
             do: :ok,
             else: {:error, {:invalid, "an actor does not inquire of itself"}}
           ),
         :ok <-
           if(topic, do: :ok, else: {:error, {:invalid, "topic: what the questions are about"}}),
         {:ok, fields} <- tag(Inquiry.fields(Map.get(attrs, :fields)), :form) do
      now = DateTime.utc_now()

      inquiry = %Inquiry{
        id: "inq-" <> (:crypto.strong_rand_bytes(5) |> Base.encode16(case: :lower)),
        from: from,
        to: to,
        topic: String.slice(topic, 0, 200),
        fields: fields,
        context: Inquiry.bound_context(Map.get(attrs, :context)),
        ref: Map.get(attrs, :ref),
        from_job: Map.get(attrs, :from_job),
        asked_at: DateTime.to_iso8601(now),
        expires_at: now |> DateTime.add(ttl_seconds(), :second) |> DateTime.to_iso8601()
      }

      case GenServer.call(server, {:open, inquiry}) do
        {:ok, inquiry} -> {:ok, deliver(inquiry, server, opts)}
        {:repeat, prior} -> {:ok, prior}
        {:error, _} = err -> err
      end
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec answer(String.t(), String.t(), map(), keyword()) :: {:ok, Inquiry.t()} | {:error, term()}
  def answer(id, by, answers, opts \\ []) when is_binary(id) and is_binary(by) do
    GenServer.call(
      Keyword.get(opts, :server, __MODULE__),
      {:answer, id, by, answers, Keyword.get(opts, :via, "job"), Keyword.get(opts, :job_id),
       Keyword.get(opts, :evidence)}
    )
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec decline(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Inquiry.t()} | {:error, term()}
  def decline(id, by, reason, opts \\ []) when is_binary(id) and is_binary(by) do
    GenServer.call(Keyword.get(opts, :server, __MODULE__), {:decline, id, by, reason})
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec get(String.t()) :: Inquiry.t() | nil
  def get(id) when is_binary(id) do
    case :ets.lookup(@table, id) do
      [{_, q}] -> q
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def get(_), do: nil

  @spec inbox(String.t()) :: [Inquiry.t()]
  def inbox(actor) when is_binary(actor) do
    wards = wards_of(actor)
    all() |> Enum.filter(&(&1.status == :open and (&1.to == actor or &1.to in wards)))
  end

  @spec asked_by(String.t()) :: [Inquiry.t()]
  def asked_by(actor) when is_binary(actor), do: all() |> Enum.filter(&(&1.from == actor))

  @spec all() :: [Inquiry.t()]
  def all do
    @table |> :ets.tab2list() |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1.asked_at, :desc)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("inquiry_server.all", e)
      []
  end

  @spec await(String.t(), non_neg_integer()) :: Inquiry.t() | nil
  def await(id, timeout_ms) when is_binary(id) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await(id, deadline)
  end

  defp do_await(id, deadline) do
    case get(id) do
      %Inquiry{status: :open} = q ->
        if System.monotonic_time(:millisecond) >= deadline do
          q
        else
          Process.sleep(200)
          do_await(id, deadline)
        end

      other ->
        other
    end
  end

  @spec tick(keyword()) :: %{
          required(:expired | :open | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick(opts \\ []) do
    GenServer.call(
      Keyword.get(opts, :server, __MODULE__),
      {:expire, Keyword.get(opts, :now, DateTime.utc_now())}
    )
  rescue
    e ->
      Logger.warning("[inquiry] tick failed: #{Exception.message(e)}")
      %{expired: 0, open: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[inquiry] tick exited: #{inspect(reason)}")
      %{expired: 0, open: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  @spec route(String.t(), keyword()) ::
          {:responder, module()} | {:job, String.t()} | {:error, String.t()}
  def route(to, opts \\ []) do
    soul_fn = Keyword.get(opts, :soul_fn, &EDS.get_soul/1)
    tutor_fn = Keyword.get(opts, :tutor_fn, &safe_tutor/1)

    case Map.get(Keyword.get_lazy(opts, :responders, &responders/0), to) do
      mod when is_atom(mod) and not is_nil(mod) ->
        {:responder, mod}

      _ ->
        case soul_fn.(to) do
          nil ->
            {:error,
             "nobody is registered as '#{to}'" <>
               Crane.Naming.Actors.hint(to_string(to), prefix_length: 30)}

          soul ->
            status = to_string(soul[:status] || "unknown")
            agentic? = agency(soul) >= 1

            cond do
              status not in ["active", "idle"] ->
                {:error, "'#{to}' is #{status}: it is not acting and cannot answer"}

              agentic? ->
                {:job, to}

              is_binary(tutor = tutor_fn.(to)) ->
                {:job, tutor}

              true ->
                {:error, "'#{to}' is non-agentic and has no tutor to answer for it"}
            end
        end
    end
  end

  defp deliver(%Inquiry{} = q, server, opts) do
    routed = route(q.to, opts)

    case {mode(), routed} do
      {_, {:error, reason}} ->
        close(server, q.id, :undeliverable, reason)

      {:observe, routed} ->
        emit("inquiry_would_deliver", %{
          id: q.id,
          to: q.to,
          route: inspect(routed),
          mode: "observe"
        })

        close(
          server,
          q.id,
          :undeliverable,
          "inquiries are in observe mode: recorded, not delivered"
        )

      {_, {:responder, mod}} ->
        case safe_respond(mod, q) do
          {:ok, answers, evidence} ->
            case answer(q.id, q.to, answers,
                   server: server,
                   via: "responder:#{inspect(mod)}",
                   evidence: evidence
                 ) do
              {:ok, answered} ->
                answered

              {:error, reason} ->
                close(
                  server,
                  q.id,
                  :undeliverable,
                  "its responder's answer was refused: #{inspect(reason)}"
                )
            end

          {:ok, answers} ->
            case answer(q.id, q.to, answers, server: server, via: "responder:#{inspect(mod)}") do
              {:ok, answered} ->
                answered

              {:error, reason} ->
                close(
                  server,
                  q.id,
                  :undeliverable,
                  "its responder's answer was refused: #{inspect(reason)}"
                )
            end

          {:decline, reason} ->
            case decline(q.id, q.to, to_string(reason), server: server) do
              {:ok, declined} -> declined
              _ -> get(q.id) || q
            end

          {:error, reason} ->
            close(server, q.id, :undeliverable, "its responder failed: #{inspect(reason)}")
        end

      {_, {:job, answerer}} ->
        enqueue_fn =
          Keyword.get_lazy(opts, :enqueue_fn, fn ->
            Application.get_env(:crane, :inquiry_enqueue_fn, &default_enqueue/1)
          end)

        case enqueue_fn.(answer_job_payload(q, answerer)) do
          {:ok, job_id} ->
            GenServer.call(server, {:delivered, q.id, answerer, job_id})

          other ->
            close(
              server,
              q.id,
              :undeliverable,
              "the answering job could not be started: #{inspect(other)}"
            )
        end
    end
  rescue
    e -> close(server, q.id, :undeliverable, "delivery failed: #{Exception.message(e)}")
  catch
    :exit, reason -> close(server, q.id, :undeliverable, "delivery failed: #{inspect(reason)}")
  end

  defp close(server, id, status, reason), do: GenServer.call(server, {:close, id, status, reason})

  defp safe_respond(mod, q) do
    mod.answer(q)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec answer_job_payload(Inquiry.t(), String.t()) :: map()
  def answer_job_payload(%Inquiry{} = q, answerer) do
    %{
      "goal" => answer_goal(q, answerer),
      "max_steps" => @answer_max_steps,
      "channel" => @channel,
      "actor_id" => answerer,
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: @channel},
      "inquiry" => %{"id" => q.id, "from" => q.from, "to" => q.to}
    }
  end

  @doc false
  def answer_goal(%Inquiry{} = q, answerer) do
    behalf =
      if answerer == q.to,
        do: "",
        else: " You answer for #{q.to}, the non-agentic actor you tutor."

    """
    A QUESTION FOR YOU — inquiry #{q.id}. #{q.from} asks you, #{answerer}, about: #{q.topic}.#{behalf}

    #{if q.context, do: "What #{q.from} told you:\n#{q.context}\n", else: ""}
    The questions (answer by field name):
    #{Inquiry.render_form(q.fields)}

    Answer from what you know and from your own records. For each field there are two honest \
    answers, and only two:
    - It is stated in something you hold (your own guidance above, what #{q.from} told you): \
    give the value and, as the basis, QUOTE the sentence that states it, in quotation marks, \
    word for word. The quotation is looked up; a basis with no quotation that can be found \
    is recorded as your inference, whatever you call it.
    - Nothing you hold states it: answer {"unknown": true, "note": "…"}. That is a complete \
    answer. If you have a suggestion, put it in the note, where #{q.from} can see it is a \
    suggestion. "It is standard", "it would be reasonable", "the system uses" are not \
    knowing — they are this second case. An example inside a question is #{q.from}'s \
    illustration of what it is asking for, not a fact about you: do not answer with it.
    Do not do the work the questions are about, and do not ask anyone else.

    Call inquiry with action="answer", id="#{q.id}" and answers={<field name>: <value> or \
    {"value": …, "basis": …, "grounded": true|false} or {"unknown": true, "note": …}}. If it \
    returns problems, correct exactly those fields and call it once more. If the questions are \
    not yours to answer at all, call inquiry with action="decline", id="#{q.id}" and a reason. \
    When inquiry returns answered: true (or declined: true), call done with status "success" \
    and one sentence on what you answered.
    """
    |> String.trim()
  end

  defp default_enqueue(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  @impl true
  def init(opts) do
    table = :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    replayed = if Keyword.get(opts, :replay, true), do: replay(table), else: 0

    if replayed > 0,
      do: Logger.info("[inquiry] rehydrated #{replayed} open inquiry(ies) from #{@stream}")

    {:ok, %{table: table}}
  end

  @impl true
  def handle_call({:open, %Inquiry{} = q}, _from, state) do
    held = state.table |> :ets.tab2list() |> Enum.map(&elem(&1, 1))
    open = Enum.count(held, &(&1.from == q.from and &1.status == :open))
    names = q.fields |> Enum.map(& &1.name) |> Enum.sort()
    cutoff = DateTime.add(DateTime.utc_now(), -repeat_window_seconds(), :second)

    prior =
      held
      |> Enum.filter(fn i ->
        i.from == q.from and i.to == q.to and i.status in [:open, :answered] and
          i.fields |> Enum.map(& &1.name) |> Enum.sort() == names and
          ((is_binary(q.from_job) and i.from_job == q.from_job) or not past?(i.asked_at, cutoff))
      end)
      |> Enum.sort_by(& &1.asked_at, :desc)
      |> List.first()

    cond do
      prior != nil ->
        again = %{prior | repeats: prior.repeats + 1}
        :ets.insert(state.table, {again.id, again})

        emit("inquiry_repeated", %{
          id: again.id,
          from: q.from,
          to: q.to,
          from_job: q.from_job,
          status: again.status,
          repeats: again.repeats
        })

        {:reply, {:repeat, again}, state}

      open >= max_open() ->
        {:reply, {:error, {:too_many_open, open}}, state}

      true ->
        :ets.insert(state.table, {q.id, q})

        emit("inquiry_opened", %{
          id: q.id,
          from: q.from,
          to: q.to,
          topic: q.topic,
          from_job: q.from_job,
          ref: q.ref,
          fields: q.fields,
          context: q.context,
          asked_at: q.asked_at,
          expires_at: q.expires_at
        })

        {:reply, {:ok, q}, state}
    end
  end

  def handle_call({:delivered, id, answerer, job_id}, _from, state) do
    reply =
      update(state, id, fn q ->
        emit("inquiry_delivered", %{id: id, to: q.to, answerer: answerer, job_id: job_id})
        %{q | answer_job: job_id, via: "job:#{answerer}"}
      end)

    {:reply, reply || get(id), state}
  end

  def handle_call({:answer, id, by, answers, via, job_id, evidence}, _from, state) do
    reply =
      case :ets.lookup(state.table, id) do
        [{_, %Inquiry{status: :open} = q}] ->
          cond do
            not may_answer?(q, by) ->
              {:error, {:not_the_addressee, q.to}}

            true ->
              case Inquiry.validate_answers(q.fields, answers) do
                {:ok, %{answers: typed, unknown: unknown}} ->
                  typed =
                    if String.starts_with?(to_string(via), "responder:"),
                      do: typed,
                      else: Inquiry.verify_grounding(typed, sources_for(q, by))

                  now = DateTime.to_iso8601(DateTime.utc_now())

                  done = %{
                    q
                    | status: :answered,
                      answers: typed,
                      unknown: unknown,
                      answered_by: by,
                      via: via,
                      closed_at: now,
                      answer_job: job_id || q.answer_job,
                      evidence: evidence && Crane.JsonSafe.sanitize(evidence)
                  }

                  :ets.insert(state.table, {id, done})

                  emit("inquiry_answered", %{
                    id: id,
                    from: q.from,
                    to: q.to,
                    answered_by: by,
                    via: via,
                    job_id: job_id,
                    answers: typed,
                    unknown: unknown,
                    grounded: for({k, a} <- typed, a.grounded, do: k),
                    claimed_not_found:
                      for({k, a} <- typed, a[:claimed_grounded] == true and not a.grounded, do: k),
                    at: now
                  })

                  {:ok, done}

                {:error, problems} ->
                  {:error, {:answers, problems}}
              end
          end

        [{_, %Inquiry{status: status}}] ->
          {:error, {:closed, status}}

        _ ->
          {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call({:decline, id, by, reason}, _from, state) do
    reply =
      case :ets.lookup(state.table, id) do
        [{_, %Inquiry{status: :open} = q}] ->
          if may_answer?(q, by) do
            reason = reason |> to_string() |> String.trim() |> String.slice(0, 600)

            {:ok,
             do_close(
               state,
               q,
               :declined,
               if(reason == "", do: "no reason given", else: reason),
               by
             )}
          else
            {:error, {:not_the_addressee, q.to}}
          end

        [{_, %Inquiry{status: status}}] ->
          {:error, {:closed, status}}

        _ ->
          {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call({:close, id, status, reason}, _from, state) do
    reply =
      case :ets.lookup(state.table, id) do
        [{_, %Inquiry{status: :open} = q}] -> do_close(state, q, status, to_string(reason), nil)
        [{_, q}] -> q
        _ -> nil
      end

    {:reply, reply, state}
  end

  def handle_call({:expire, now}, _from, state) do
    all = state.table |> :ets.tab2list() |> Enum.map(&elem(&1, 1))

    expired =
      all
      |> Enum.filter(fn q -> q.status == :open and past?(q.expires_at, now) end)
      |> Enum.map(
        &do_close(state, &1, :expired, "nobody answered within #{ttl_seconds()} s", nil)
      )

    all
    |> Enum.filter(fn q ->
      q.status != :open and past?(q.expires_at, DateTime.add(now, -ttl_seconds(), :second))
    end)
    |> Enum.each(&:ets.delete(state.table, &1.id))

    {:reply,
     %{
       examined: length(all),
       expired: length(expired),
       open: Enum.count(all, &(&1.status == :open)) - length(expired)
     }, state}
  end

  defp do_close(state, q, status, reason, by) do
    now = DateTime.to_iso8601(DateTime.utc_now())
    closed = %{q | status: status, reason: reason, answered_by: by, closed_at: now}
    :ets.insert(state.table, {q.id, closed})

    emit("inquiry_#{status}", %{id: q.id, from: q.from, to: q.to, by: by, reason: reason, at: now})

    closed
  end

  defp update(state, id, fun) do
    case :ets.lookup(state.table, id) do
      [{_, q}] ->
        q = fun.(q)
        :ets.insert(state.table, {id, q})
        q

      _ ->
        nil
    end
  end

  defp sources_for(%Inquiry{} = q, by) do
    souls =
      for id <- Enum.uniq([by, q.to]) do
        case EDS.read_branch(id, "stable") do
          {:ok, body} -> body
          _ -> nil
        end
      end

    [q.context | souls]
  rescue
    _ -> [q.context]
  catch
    :exit, _ -> [q.context]
  end

  defp may_answer?(%Inquiry{to: to}, by) when by == to, do: true

  defp may_answer?(%Inquiry{to: to}, by) do
    case EDS.get_soul(to) do
      nil -> false
      soul -> agency(soul) == 0 and safe_tutor(to) == by
    end
  rescue
    _ -> false
  end

  defp replay(table) do
    events = EventLog.recent(@stream, @replay_limit)

    closed =
      for %{type: t, payload: p} <- events,
          t != "inquiry_opened" and t != "inquiry_delivered",
          into: MapSet.new(),
          do: p["id"] || p[:id]

    now = DateTime.utc_now()

    events
    |> Enum.filter(&(&1.type == "inquiry_opened"))
    |> Enum.count(fn %{payload: p} ->
      p = Map.new(p, fn {k, v} -> {to_string(k), v} end)

      with id when is_binary(id) <- p["id"],
           false <- MapSet.member?(closed, id),
           false <- past?(p["expires_at"], now),
           {:ok, fields} <- Inquiry.fields(p["fields"]) do
        :ets.insert(
          table,
          {id,
           %Inquiry{
             id: id,
             from: p["from"],
             to: p["to"],
             topic: p["topic"],
             fields: fields,
             context: p["context"],
             ref: p["ref"],
             from_job: p["from_job"],
             asked_at: p["asked_at"],
             expires_at: p["expires_at"]
           }}
        )
      else
        _ -> false
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("inquiry_server.replay", e)
      0
  catch
    :exit, reason ->
      Crane.FailSoft.record("inquiry_server.replay", {:exit, reason})
      0
  end

  defp past?(iso, %DateTime{} = now) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.compare(dt, now) != :gt
      _ -> false
    end
  end

  defp past?(_, _), do: false

  defp agency(soul) do
    case soul[:agency_level] do
      n when is_integer(n) -> n
      s when is_binary(s) -> s |> Integer.parse() |> elem(0)
      _ -> 0
    end
  rescue
    e ->
      Crane.FailSoft.record("inquiry_server.agency", e)
      0
  end

  defp safe_tutor(id) do
    EDS.tutor(id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp wards_of(actor) do
    EDS.wards(actor)
  rescue
    e ->
      Crane.FailSoft.record("inquiry_server.wards_of", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("inquiry_server.wards_of", {:exit, reason})
      []
  end

  defp clean(nil), do: nil

  defp clean(v) do
    case v |> to_string() |> String.trim() do
      "" -> nil
      s -> s
    end
  end

  defp tag({:ok, _} = ok, _), do: ok
  defp tag({:error, e}, t), do: {:error, {t, e}}

  defp emit(type, payload) do
    emitter = Application.get_env(:crane, :inquiry_emitter, &EventLog.append/3)
    emitter.(@stream, type, Crane.JsonSafe.sanitize(payload))
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
