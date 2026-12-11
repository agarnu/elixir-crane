# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Session do
  @moduledoc """
  Runs one audit as a GenServer: it opens with a per-session token, gathers evidence, seats a
  committee, and runs deliberation in a supervised task. On a verdict it enacts proposed
  corrections through the powers gate under the session's warrant, resolves docket items,
  escalates when there is no majority, publishes a report, releases its freezes, and emits
  lifecycle events. A failed deliberation produces a failed report and leaves docket items
  pending.
  - start_link/1 and child_spec/1 start a temporary session registered by id.
  - status/1 returns a running session's public summary.
  - abort/3 stops a session and releases its freezes; only the operator may abort.
  - validate/2 checks a token against the session's stored digest.
  - Options include seats, committee_size, evidence, and max_rounds (default 3).
  """

  use GenServer, restart: :temporary
  require Logger

  alias Crane.Auditor.{Committee, Docket, Evidence, Freeze, Powers, Reports, Scope, Seats, Store}

  @stream "auditor:public"
  @kinds [:docket_review, :policy_spec, :general_functioning, :custom]

  defstruct id: nil,
            kind: nil,
            scope: nil,
            trigger: %{},
            question: nil,
            items: [],
            opts: [],
            token: nil,
            status: :opening,
            opened_at: nil,
            closed_at: nil,
            task: nil,
            seats: [],
            diversity: :distinct,
            evidence: [],
            result: nil,
            emergency_acts: [],
            report_id: nil,
            emitter: nil

  def kinds, do: @kinds

  def start_link(spec) when is_map(spec) do
    GenServer.start_link(__MODULE__, spec, name: via(spec.id))
  end

  def child_spec(spec) do
    %{id: {__MODULE__, spec.id}, start: {__MODULE__, :start_link, [spec]}, restart: :temporary}
  end

  defp via(id), do: {:via, Registry, {Crane.Auditor.SessionRegistry, id}}

  def whereis(id) when is_binary(id) do
    case Registry.lookup(Crane.Auditor.SessionRegistry, id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  rescue
    _ -> nil
  end

  @spec validate(String.t(), binary()) :: boolean()
  def validate(id, token) when is_binary(id) and is_binary(token) do
    case Registry.lookup(Crane.Auditor.SessionRegistry, id) do
      [{_pid, %{token_digest: digest}}] when is_binary(digest) ->
        secure_compare(digest, digest_of(token))

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp digest_of(token), do: :crypto.hash(:sha256, token)

  def status(id) when is_binary(id) do
    case whereis(id) do
      nil -> nil
      pid -> GenServer.call(pid, :status)
    end
  catch
    :exit, _ -> nil
  end

  @spec abort(String.t(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def abort(id, by, reason \\ nil) when is_binary(id) and is_binary(by) do
    case whereis(id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:abort, by, reason})
    end
  catch
    :exit, _ -> {:error, :not_found}
  end

  @impl true
  def init(spec) do
    token = :crypto.strong_rand_bytes(32)
    now = DateTime.utc_now()

    state = %__MODULE__{
      id: spec.id,
      kind: spec.kind,
      scope: spec.scope,
      trigger: Map.get(spec, :trigger, %{}),
      question: Map.get(spec, :question) || default_question(spec.kind, spec.scope),
      items: Map.get(spec, :items, []),
      opts: Map.get(spec, :opts, []),
      token: token,
      status: :opening,
      opened_at: DateTime.to_iso8601(now),
      emitter: Keyword.get(Map.get(spec, :opts, []), :emitter, &Crane.EventLog.append/3)
    }

    Registry.update_value(Crane.Auditor.SessionRegistry, state.id, fn _ ->
      %{token_digest: digest_of(token)}
    end)

    emit(state, "audit_opened", public(state))
    Store.append(state.id, %{kind: :opened, audit: public(state)})

    Logger.warning(
      "[auditor] AUDIT OPENED #{state.id} (#{state.kind}, #{Scope.describe(state.scope)}) — trigger #{inspect(state.trigger)}"
    )

    send(self(), :run)
    {:ok, state}
  end

  @impl true
  def handle_info(:run, state) do
    evidence = safe_evidence(state)

    case seats(state) do
      {:ok, specs} ->
        committee = Seats.seats_for(specs, state.id)

        brief = %{
          charter: Crane.Auditor.Charter.text(),
          question: state.question,
          evidence: evidence,
          scope: Scope.describe(state.scope),
          kind: state.kind
        }

        Store.append(state.id, %{
          kind: :evidence,
          items: Enum.map(evidence, &Map.take(&1, [:id, :kind])),
          seats: Enum.map(specs, &Map.take(&1, [:id, :kind, :model, :temperature, :diversity]))
        })

        me = self()
        id = state.id
        token = state.token
        max_rounds = Keyword.get(state.opts, :max_rounds, 3)

        task =
          Task.Supervisor.async_nolink(Crane.Auditor.TaskSupervisor, fn ->
            Committee.deliberate(brief, committee,
              max_rounds: max_rounds,
              record: fn rec -> Store.append(id, rec) end,
              on_emergency: fn seat, e ->
                reason =
                  "seat #{seat}: #{e["reason"] || e[:reason] || "emergency freeze requested"}"

                outcome =
                  Powers.exercise(
                    {:session, id, token},
                    :freeze,
                    %{reason: reason, exempt: List.wrap(e["exempt"] || e[:exempt] || [])},
                    basis: :unilateral,
                    reason: reason
                  )

                send(
                  me,
                  {:emergency_act,
                   %{lever: "freeze", seat: seat, outcome: inspect(outcome), reason: reason}}
                )
              end
            )
          end)

        {:noreply,
         %{
           state
           | status: :deliberating,
             task: task,
             seats: specs,
             diversity: Seats.diversity(specs),
             evidence: evidence
         }}

      {:error, reason} ->
        Logger.error("[auditor] #{state.id} cannot seat a committee: #{inspect(reason)}")
        finish(%{state | evidence: evidence}, {:error, {:no_committee, reason}})
    end
  end

  def handle_info({:emergency_act, act}, state) do
    {:noreply, %{state | emergency_acts: state.emergency_acts ++ [act]}}
  end

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    finish(%{state | task: nil}, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    Logger.error("[auditor] #{state.id} deliberation crashed: #{inspect(reason)}")
    finish(%{state | task: nil}, {:error, {:deliberation_crashed, inspect(reason)}})
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call({:validate, token}, _from, state) do
    {:reply, secure_compare(token, state.token), state}
  end

  def handle_call(:status, _from, state), do: {:reply, public(state), state}

  def handle_call({:abort, by, reason}, _from, state) do
    if by == Crane.Auditor.Warrant.operator() do
      if state.task, do: Task.shutdown(state.task, :brutal_kill)
      Freeze.release_for_session(state.id)
      state = %{state | status: :aborted, closed_at: DateTime.to_iso8601(DateTime.utc_now())}
      emit(state, "audit_aborted", Map.merge(public(state), %{by: by, reason: reason}))
      Store.append(state.id, %{kind: :aborted, by: by, reason: reason})
      Logger.warning("[auditor] AUDIT ABORTED #{state.id} by #{by}: #{reason}")
      {:stop, :normal, :ok, state}
    else
      emit(state, "audit_abort_refused", %{id: state.id, by: by, reason: reason})

      Logger.warning(
        "[auditor] abort of #{state.id} REFUSED for #{by} — only the operator may abort an audit"
      )

      {:reply, {:error, {:not_authorized, by}}, state}
    end
  end

  defp finish(state, {:ok, result}) do
    warrant = {:session, state.id, state.token}
    {enacted, declined} = enact_corrections(warrant, result)

    docket_status =
      case result.verdict do
        :ratify -> :ratified
        :correct -> :corrected
        _ -> :escalated
      end

    safely(fn -> Docket.resolve(state.items, docket_status, state.id, result_summary(result)) end)

    if result.basis == :escalated, do: escalate(state, result)

    report = build_report(state, result, enacted, declined)
    report_id = publish(warrant, report)

    Freeze.release_for_session(state.id)

    state = %{
      state
      | status: :closed,
        result: result,
        report_id: report_id,
        closed_at: DateTime.to_iso8601(DateTime.utc_now())
    }

    emit(
      state,
      "audit_closed",
      Map.merge(public(state), %{verdict: result.verdict, basis: result.basis, report: report_id})
    )

    Store.append(state.id, %{
      kind: :closed,
      verdict: result.verdict,
      basis: result.basis,
      report: report_id
    })

    Logger.warning(
      "[auditor] AUDIT CLOSED #{state.id}: #{result.verdict} by #{result.basis} → report #{report_id}"
    )

    {:stop, :normal, state}
  end

  defp finish(state, {:error, reason}) do
    warrant = {:session, state.id, state.token}

    report =
      base_report(state)
      |> Map.merge(%{
        "verdict" => "failed",
        "basis" => "none",
        "summary" =>
          "The audit could not complete: #{inspect(reason)}. No corrections were enacted; the docket items remain pending.",
        "failure" => inspect(reason)
      })

    report_id = publish(warrant, report)
    Freeze.release_for_session(state.id)

    state = %{
      state
      | status: :failed,
        report_id: report_id,
        closed_at: DateTime.to_iso8601(DateTime.utc_now())
    }

    emit(
      state,
      "audit_failed",
      Map.merge(public(state), %{reason: inspect(reason), report: report_id})
    )

    Store.append(state.id, %{kind: :failed, reason: inspect(reason), report: report_id})
    {:stop, :normal, state}
  end

  defp enact_corrections(warrant, result) do
    Enum.reduce(result.corrections, {[], []}, fn c, {ok, bad} ->
      lever = c["lever"] || c[:lever]
      args = %{target: c["target"] || c[:target], reason: c["reason"] || c[:reason]}

      case Powers.exercise(warrant, lever, args,
             basis: result.basis,
             reason: c["reason"] || c[:reason]
           ) do
        {:ok, outcome} -> {ok ++ [Map.merge(stringify(c), %{"outcome" => inspect(outcome)})], bad}
        {:error, why} -> {ok, bad ++ [Map.merge(stringify(c), %{"declined" => inspect(why)})]}
      end
    end)
    |> then(fn {ok, bad} ->
      not_endorsed =
        result.corrections_proposed
        |> Enum.reject(fn p -> Enum.any?(result.corrections, &same_correction?(&1, p)) end)
        |> Enum.map(
          &Map.merge(stringify(&1), %{"declined" => "not endorsed by a majority of seats"})
        )

      {ok, bad ++ not_endorsed}
    end)
  end

  defp same_correction?(a, b) do
    {to_string(a["lever"] || a[:lever]), to_string(a["target"] || a[:target])} ==
      {to_string(b["lever"] || b[:lever]), to_string(b["target"] || b[:target])}
  end

  defp escalate(state, result) do
    safely(fn ->
      Crane.Governance.Ledger.propose(
        :escalate_human,
        %{
          trigger: "auditor",
          session: state.id,
          scope: Scope.describe(state.scope),
          kind: to_string(state.kind),
          reason: "the committee could not reach a majority",
          positions:
            Enum.map(
              result.final,
              &%{seat: &1.seat, verdict: to_string(&1.verdict), summary: &1.summary}
            )
        },
        "auditor:" <> state.id
      )
    end)
  end

  defp publish(warrant, report) do
    case Reports.publish(warrant, report) do
      {:ok, %{"id" => id}} ->
        id

      {:error, reason} ->
        Logger.error("[auditor] report publish failed: #{inspect(reason)}")
        nil
    end
  rescue
    e ->
      Logger.error("[auditor] report publish raised: #{Exception.message(e)}")
      nil
  catch
    :exit, r ->
      Logger.error("[auditor] report publish exited: #{inspect(r)}")
      nil
  end

  defp build_report(state, result, enacted, declined) do
    base_report(state)
    |> Map.merge(%{
      "verdict" => to_string(result.verdict),
      "basis" => to_string(result.basis),
      "rounds_run" => result.rounds_run,
      "summary" => result_summary(result),
      "findings" => Enum.map(result.findings, &stringify/1),
      "corrections_enacted" => enacted,
      "corrections_declined" => declined,
      "recommendations" => result.recommendations,
      "dissent" =>
        Enum.map(
          result.dissent,
          &%{
            "seat" => &1.seat,
            "verdict" => to_string(&1.verdict),
            "summary" => &1.summary,
            "crux" => &1.crux
          }
        ),
      "impasse" => stringify(result.impasse),
      "majority_seats" => result.majority_seats,
      "calls" => result.calls,
      "positions" =>
        Enum.map(
          result.final,
          &%{
            "seat" => &1.seat,
            "verdict" => to_string(&1.verdict),
            "confidence" => &1.confidence,
            "summary" => &1.summary,
            "movable" => &1.movable
          }
        )
    })
  end

  defp base_report(state) do
    %{
      "session" => state.id,
      "kind" => to_string(state.kind),
      "scope" => Scope.describe(state.scope),
      "trigger" => stringify(state.trigger),
      "opened_at" => state.opened_at,
      "closed_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "seats" => Enum.map(state.seats, &"#{&1.id}=#{&1.kind}:#{&1.model}"),
      "diversity" => to_string(state.diversity),
      "docket_items" => state.items,
      "evidence_ids" => Enum.map(state.evidence, & &1.id),
      "emergency_acts" => Enum.map(state.emergency_acts, &stringify/1),
      "question" => state.question
    }
  end

  defp result_summary(result) do
    summaries = result.final |> Enum.map(& &1.summary) |> Enum.reject(&is_nil/1)

    head =
      case result.basis do
        :unanimous ->
          "Unanimous #{result.verdict} after #{result.rounds_run} round(s)."

        :majority ->
          "Majority #{result.verdict} (#{Enum.join(result.majority_seats, ",")}) after #{result.rounds_run} round(s); impasse: #{result.impasse.kind}#{if result.impasse.mutually_exclusive_read, do: ", mutually exclusive reads of the same evidence", else: ""}."

        :escalated ->
          "No majority after #{result.rounds_run} round(s) — escalated to the operator."
      end

    Enum.join([head | summaries], " ")
  end

  defp seats(state) do
    case Keyword.get(state.opts, :seats) do
      list when is_list(list) and list != [] ->
        {:ok,
         Enum.map(
           list,
           &(&1 |> Map.put_new(:kind, :scripted) |> Map.put_new(:diversity, :distinct))
         )}

      _ ->
        Seats.assign(Keyword.get(state.opts, :committee_size, Seats.committee_size()))
    end
  end

  defp safe_evidence(state) do
    case Keyword.get(state.opts, :evidence) do
      list when is_list(list) ->
        list

      _ ->
        Evidence.bundle(state.kind, state.scope,
          items: state.items,
          spec_modules: Keyword.get(state.opts, :spec_modules)
        )
    end
  rescue
    e -> [%{id: "E1", kind: :error, text: "evidence gathering failed: #{Exception.message(e)}"}]
  end

  defp default_question(:docket_review, scope),
    do:
      "Review each pending docket item (audited acts by the orchestrator or another in-system actor) within scope #{Scope.describe(scope)}. For each: does the act stand as a legitimate exercise of an audited power, or was it an excess to correct? Acts the evidence attests as EXTERNAL authority (Engineer, Operator) are outside your jurisdiction (see your charter). Read each act's date: where a crisis is ongoing, name the minimal emergency correction; otherwise recommend."

  defp default_question(:policy_spec, _scope),
    do:
      "Compare the documented specifications (the moduledocs in evidence) against the measured state and events. Where does actual behaviour diverge from what the system claims to do? Rank divergences by consequence."

  defp default_question(:general_functioning, scope),
    do:
      "Audit the general functioning of scope #{Scope.describe(scope)}: process drift, accumulation that needs collection (stale pipelines, orphaned holds, runaway spend), and goal alignment of what is running against what was asked. Name what is burning now versus what is merely worth fixing."

  defp default_question(_, scope),
    do: "Audit scope #{Scope.describe(scope)} against the evidence provided."

  defp public(state) do
    %{
      id: state.id,
      kind: state.kind,
      scope: Scope.describe(state.scope),
      trigger: state.trigger,
      status: state.status,
      opened_at: state.opened_at,
      closed_at: state.closed_at,
      items: state.items,
      seats: Enum.map(state.seats, &"#{&1.id}=#{&1.kind}:#{&1.model}"),
      diversity: state.diversity,
      report: state.report_id,
      emergency_acts: length(state.emergency_acts)
    }
  end

  defp emit(state, type, payload) do
    state.emitter.(@stream, type, Crane.JsonSafe.sanitize(payload))

    Crane.Audit.log("auditor", type, %{
      id: state.id,
      kind: to_string(state.kind),
      status: to_string(state.status)
    })

    :ok
  rescue
    e ->
      Logger.warning("[auditor] session emit #{type} failed: #{Exception.message(e)}")
      :ok
  end

  defp safely(fun) do
    fun.()
  rescue
    e -> Logger.warning("[auditor] #{Exception.message(e)}")
  catch
    :exit, r -> Logger.warning("[auditor] exit #{inspect(r)}")
  end

  defp secure_compare(a, b) when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b) do
    :crypto.hash_equals(a, b)
  end

  defp secure_compare(_, _), do: false

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(other), do: other
end
