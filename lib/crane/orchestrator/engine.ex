# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.Engine do
  @moduledoc """
  Coordinates the lifecycle of initiatives as a GenServer. It accepts plan submissions,
  records how each sub-goal's job ended and classifies those endings as success or failure,
  and handles replanning, discovery, abandonment, resumption, and restoration of stored plans.
  It selects a responsible actor for a ward from its capabilities and sends audit and grant
  requests to the auditor and governance ledger. A periodic poll checks running jobs, and
  reconsideration requests re-evaluate pending work.
  - submit_plan/3 stores sub-goal specs for an initiative
  - report_completion/3 and note_job_finished/3 record how a job ended
  - replan/2, abandon/2, and resume_sub_goal/3 change plan state
  - restore_plans/2 rebuilds plans from an event reader
  - responsible_actor/1 returns the actor for a ward's capabilities
  """

  use GenServer
  require Logger

  alias Crane.Orchestrator.{
    AssignmentRevision,
    CapabilityRouting,
    Plan,
    PlanFailureNotice,
    PlanReview,
    PlanStore,
    SubGoal,
    Ledger,
    VerificationMeans
  }

  alias Crane.Governance.Decision
  alias Crane.Governance.Ledger, as: GovernanceLedger
  alias Crane.CostLedger
  alias Crane.EventLog
  alias Crane.Needs.SpawnPolicy

  @stream "orchestrator:engine"
  @verification_stream "orchestrator:verification_means"
  @max_concurrent_initiatives 5
  @max_sub_goal_retries 2
  @max_replans 3
  @poll_interval_ms 30_000
  @reconsider_interval_ms 6 * 60 * 60 * 1_000
  @restore_wait_ms 100
  @restore_wait_max_attempts 600
  @sweep_lost_ticks 3

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec restore_plans((String.t(), pos_integer() -> [map()]), keyword()) :: %{
          restored: [String.t()],
          reconciled: non_neg_integer()
        }
  def restore_plans(reader, opts \\ []) when is_function(reader, 2) do
    GenServer.call(__MODULE__, {:restore_plans, reader, opts}, 30_000)
  end

  @spec note_job_killed(String.t(), String.t() | nil) :: :ok
  def note_job_killed(job_id, reason) when is_binary(job_id) do
    if Application.get_env(:crane, :orchestrator_completion_push, true) do
      GenServer.cast(
        __MODULE__,
        {:job_finished, job_id,
         {:failure, %{error: "job killed: #{reason || "no reason given"}", killed: true}}}
      )
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec submit_plan(String.t(), [map()], keyword()) ::
          {:ok, Plan.t()} | {:error, atom()}
  def submit_plan(initiative_id, sub_goal_specs, opts \\ []) do
    GenServer.call(__MODULE__, {:submit_plan, initiative_id, sub_goal_specs, opts})
  end

  @spec decompose_goal(String.t(), map(), keyword()) ::
          {:ok, map()} | {:ok, :refused, map()} | {:error, term()}
  defdelegate decompose_goal(initiative_id, goal_spec, opts \\ []),
    to: Crane.Orchestrator.Decompose

  @spec decompose_goal_multi(String.t(), map(), keyword()) ::
          {:ok, map()} | {:ok, :refused, map()} | {:error, term()}
  defdelegate decompose_goal_multi(initiative_id, goal_spec, opts \\ []),
    to: Crane.Orchestrator.Decompose

  @spec report_completion(String.t(), :success | :failure, map()) :: :ok | {:error, :not_found}
  def report_completion(job_id, outcome, result \\ %{}) do
    GenServer.call(__MODULE__, {:report_completion, job_id, outcome, result})
  end

  @spec note_job_finished(String.t(), map(), {:done, term()} | {:error, term()}) :: :ok
  def note_job_finished(job_id, payload, outcome) when is_binary(job_id) do
    sub_goal = payload_get(payload, :orchestrator_sub_goal)
    review = payload_get(payload, :orchestrator_review)

    cond do
      is_binary(sub_goal) and Application.get_env(:crane, :orchestrator_completion_push, true) ->
        GenServer.cast(__MODULE__, {:job_finished, job_id, classify_outcome(outcome)})

      is_binary(review) ->
        GenServer.cast(__MODULE__, {:review_finished, job_id, outcome})

      true ->
        :ok
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp payload_get(payload, key) when is_map(payload),
    do: Map.get(payload, key) || Map.get(payload, to_string(key))

  defp payload_get(_, _), do: nil

  @doc false
  def classify_outcome({:done, %{halted: true} = result}),
    do:
      {:failure,
       %{
         error: "halted: #{inspect(Map.get(result, :reason, :halted))}",
         result: safe_result(result)
       }}

  def classify_outcome({:done, result}) when is_map(result) do
    verified = Map.get(result, :verified) || %{}
    status = Map.get(verified, :done_status)

    cond do
      is_binary(status) and not Crane.Jobs.DoneStatus.claims_completion?(status) ->
        {:failure,
         %{
           error: "actor reported #{status}: #{inspect(Map.get(result, :result))}",
           result: safe_result(result),
           reported: status,
           remaining: stated_text(result, :remaining),
           missing: stated_text(result, :missing),
           blocked_on: stated_text(result, :blocked_on)
         }}

      Map.get(verified, :report_verdict) == "contradicted" ->
        {:failure,
         %{
           error:
             "actor's report was contradicted by its own record: " <>
               Enum.join(Map.get(verified, :report_evidence) || [], "; "),
           result: safe_result(result)
         }}

      true ->
        {:success, safe_result(result)}
    end
  end

  def classify_outcome({:done, result}), do: {:success, %{result: inspect(result)}}
  def classify_outcome({:error, reason}), do: {:failure, %{error: inspect(reason)}}

  defp stated_text(result, key) when is_map(result) do
    verified = Map.get(result, :verified) || Map.get(result, "verified") || %{}

    [
      Map.get(result, key),
      Map.get(result, to_string(key)),
      Map.get(verified, key),
      Map.get(verified, to_string(key))
    ]
    |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
  end

  defp stated_text(_, _), do: nil

  defp safe_result(result) when is_map(result) do
    result
    |> Map.take([:result, :steps, :verified, :halted, :reason, :job_id])
    |> Map.update(:result, nil, fn
      r when is_binary(r) -> String.slice(r, 0, 4_000)
      r -> r
    end)
  end

  @spec request_audit(term(), keyword()) ::
          {:ok, String.t()} | {:ok, String.t(), :already_running} | {:error, term()}
  def request_audit(scope, opts \\ []) do
    kind = Keyword.get(opts, :kind, :general_functioning)
    reason = Keyword.get(opts, :reason, "requested by the orchestrator engine")

    emit_event("audit_requested", %{scope: inspect(scope), kind: kind, reason: reason})

    Crane.Auditor.request(
      scope,
      Keyword.merge(opts,
        trigger: %{source: :orchestrator, ref: reason, by: "orchestrator:engine"}
      )
    )
  end

  @spec get_plan(String.t()) :: Plan.t() | nil
  def get_plan(initiative_id) do
    GenServer.call(__MODULE__, {:get_plan, initiative_id})
  end

  @spec progress(String.t()) :: map() | nil
  def progress(initiative_id) do
    GenServer.call(__MODULE__, {:progress, initiative_id})
  end

  @spec list_active() :: [%{initiative_id: String.t(), plan_status: atom()}]
  def list_active do
    GenServer.call(__MODULE__, :list_active)
  end

  @spec responsible_actor(String.t()) :: String.t() | nil
  def responsible_actor(ward_id) when is_binary(ward_id) do
    case ward_capabilities(ward_id) do
      [] -> nil
      capabilities -> GenServer.call(__MODULE__, {:responsible_actor, ward_id, capabilities})
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp ward_capabilities(ward_id) do
    case Crane.ExpertiseDirectoryServer.get_soul(ward_id) do
      nil -> []
      soul -> List.wrap(soul[:capabilities] || soul["capabilities"] || [])
    end
  end

  @spec replan(String.t(), keyword()) :: {:ok, Plan.t()} | {:error, atom()}
  def replan(initiative_id, opts \\ []) do
    GenServer.call(__MODULE__, {:replan, initiative_id, opts})
  end

  @spec discover(String.t(), String.t(), map(), keyword()) ::
          {:ok, SubGoal.t()}
          | {:ok, :observed, map()}
          | {:error,
             :not_found
             | :plan_not_active
             | :proposer_not_dispatched
             | :job_mismatch
             | :unknown_dependency
             | :invalid_spec
             | :discovery_envelope_exhausted}
  def discover(initiative_id, proposer_sub_goal_id, spec, opts \\ []) do
    GenServer.call(__MODULE__, {:discover, initiative_id, proposer_sub_goal_id, spec, opts})
  end

  @spec abandon(String.t(), keyword()) :: :ok | {:error, atom()}
  def abandon(initiative_id, opts \\ []) do
    GenServer.call(__MODULE__, {:abandon, initiative_id, opts})
  end

  @spec reconsider(String.t()) :: :ok
  def reconsider(reason) when is_binary(reason) do
    GenServer.cast(__MODULE__, {:reconsider, reason})
  catch
    :exit, _ -> :ok
  end

  @spec gap_closed(String.t(), map()) :: :ok
  def gap_closed(key, info \\ %{}) when is_binary(key) and is_map(info) do
    GenServer.cast(__MODULE__, {:gap_closed, key, info})
  catch
    :exit, _ -> :ok
  end

  @spec resume_sub_goal(String.t(), String.t(), keyword()) :: {:ok, Plan.t()} | {:error, atom()}
  def resume_sub_goal(initiative_id, sub_goal_id, opts \\ []) do
    GenServer.call(__MODULE__, {:resume_sub_goal, initiative_id, sub_goal_id, opts})
  end

  @spec request_self_use(:api | :local_shadow, non_neg_integer(), String.t()) ::
          {:ok, :auto_approved}
          | {:ok, :governance_proposed, Decision.t()}
          | {:error, term()}
  def request_self_use(category, est_micro_usd, reason)
      when category in [:api, :local_shadow] and is_integer(est_micro_usd) and est_micro_usd >= 0 do
    GenServer.call(__MODULE__, {:request_self_use, category, est_micro_usd, reason})
  end

  @spec request_grant(String.t(), String.t(), non_neg_integer(), String.t(), keyword()) ::
          {:ok, :granted}
          | {:ok, :governance_proposed, Decision.t()}
          | {:error, term()}
  def request_grant(initiative_id, beneficiary, est_micro_usd, why, opts \\ [])
      when is_binary(initiative_id) and is_binary(beneficiary) and
             is_integer(est_micro_usd) and est_micro_usd >= 0 do
    GenServer.call(
      __MODULE__,
      {:request_grant, initiative_id, beneficiary, est_micro_usd, why, opts}
    )
  end

  @impl true
  def init(opts) do
    Process.send_after(self(), :poll_jobs, @poll_interval_ms)

    state = %{
      plans: %{},
      job_to_plan: %{},
      dispatch_queue: [],
      snapshots: %{},
      stall_reported: MapSet.new(),
      sweep_lost: %{},
      sweep_pending: MapSet.new(),
      reviews: %{},
      review_counts: %{},
      last_reconsider_at: System.monotonic_time(:millisecond),
      ledger_reader: ledger_reader_from(opts)
    }

    Logger.info("[orchestrator] engine started")
    report_verification_means()

    case Keyword.get(opts, :replay) do
      reader when is_function(reader, 2) ->
        send(
          self(),
          {:restore_plans, reader, 0, System.monotonic_time(:millisecond), restore_gate(opts)}
        )

      _ ->
        :ok
    end

    {:ok, state}
  end

  defp report_verification_means do
    case VerificationMeans.insufficient() do
      [] ->
        :ok

      list ->
        Logger.warning("[orchestrator] " <> VerificationMeans.summary())

        Enum.each(list, fn {channel, denied} ->
          EventLog.append(@verification_stream, "verification_means_insufficient", %{
            channel: channel,
            denied_tools: denied,
            detail:
              "no verification tool is reachable on this channel; jobs here " <>
                "cannot check their own work. Widening the allowlist is a " <>
                "deliberate operator decision, not an orchestrator action."
          })
        end)
    end
  rescue
    e ->
      Logger.warning(
        "[orchestrator] verification-means self-check failed (non-fatal): #{Exception.message(e)}"
      )
  end

  @impl true
  def handle_call({:submit_plan, initiative_id, sub_goal_specs, opts}, _from, state) do
    active_count =
      state.plans
      |> Map.values()
      |> Enum.count(&(&1.status in [:drafting, :active]))

    cond do
      active_count >= @max_concurrent_initiatives ->
        {:reply, {:error, :too_many_initiatives}, state}

      Map.has_key?(state.plans, initiative_id) ->
        {:reply, {:error, :already_exists}, state}

      true ->
        plan_id = "plan-#{initiative_id}-v1"
        plan = Plan.new(plan_id, initiative_id, opts)

        plan =
          Enum.reduce(sub_goal_specs, plan, fn spec, acc ->
            sg =
              SubGoal.new(
                spec[:id] || spec["id"],
                spec[:goal] || spec["goal"],
                depends_on: spec[:depends_on] || spec["depends_on"] || [],
                capability: spec[:capability] || spec["capability"],
                actor_id: spec[:actor_id] || spec["actor_id"],
                priority: spec[:priority] || spec["priority"] || 5,
                max_retries: spec[:max_retries] || spec["max_retries"] || @max_sub_goal_retries,
                metadata: spec[:metadata] || spec["metadata"] || %{},
                constraints: spec[:constraints] || spec["constraints"] || %{}
              )

            case Plan.add_sub_goal(acc, sg) do
              {:ok, updated} -> updated
              {:error, _} -> acc
            end
          end)

        case Plan.activate(plan) do
          {:ok, active_plan} ->
            emit_event("plan_activated", %{
              initiative_id: initiative_id,
              plan: Plan.to_map(active_plan)
            })

            state = %{state | plans: Map.put(state.plans, initiative_id, active_plan)}
            state = dispatch_ready(state, initiative_id)

            {:reply, {:ok, active_plan}, snapshot_changed(state)}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  @impl true
  def handle_call({:report_completion, job_id, outcome, result}, _from, state) do
    case Map.get(state.job_to_plan, job_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      {initiative_id, sub_goal_id} ->
        plan = Map.get(state.plans, initiative_id)

        if plan == nil do
          {:reply, {:error, :not_found}, state}
        else
          state =
            handle_sub_goal_outcome(state, initiative_id, sub_goal_id, job_id, outcome, result)

          {:reply, :ok, snapshot_changed(state)}
        end
    end
  end

  @impl true
  def handle_call({:get_plan, initiative_id}, _from, state) do
    {:reply, Map.get(state.plans, initiative_id), state}
  end

  @impl true
  def handle_call({:progress, initiative_id}, _from, state) do
    case Map.get(state.plans, initiative_id) do
      nil -> {:reply, nil, state}
      plan -> {:reply, Plan.progress(plan), state}
    end
  end

  @impl true
  def handle_call(:list_active, _from, state) do
    active =
      state.plans
      |> Enum.filter(fn {_id, plan} -> plan.status in [:drafting, :active] end)
      |> Enum.map(fn {id, plan} ->
        %{initiative_id: id, plan_status: plan.status, progress: Plan.progress(plan)}
      end)

    {:reply, active, state}
  end

  @impl true
  def handle_call({:responsible_actor, ward_id, capabilities}, _from, state) do
    actor =
      state.plans
      |> Enum.filter(fn {_id, plan} -> plan.status == :active end)
      |> Enum.flat_map(fn {_id, plan} -> Map.values(plan.sub_goals) end)
      |> Enum.filter(fn sg ->
        sg.capability in capabilities and is_binary(sg.actor_id) and sg.actor_id != ward_id
      end)
      |> Enum.sort_by(fn sg ->
        {if(sg.status == :dispatched, do: 0, else: 1),
         if(sg.dispatched_at, do: -DateTime.to_unix(sg.dispatched_at, :millisecond), else: 0)}
      end)
      |> case do
        [sg | _] -> sg.actor_id
        [] -> nil
      end

    {:reply, actor, state}
  end

  @impl true
  def handle_call({:replan, initiative_id, opts}, _from, state) do
    requested_by = Keyword.get(opts, :requested_by, "unattributed")
    reason = Keyword.get(opts, :reason, "unspecified")

    case Map.get(state.plans, initiative_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      plan ->
        emit_event("replan_requested", %{
          initiative_id: initiative_id,
          requested_by: requested_by,
          reason: reason,
          replan_count: plan.replan_count
        })

        if plan.replan_count >= @max_replans do
          emit_event("replan_refused", %{
            initiative_id: initiative_id,
            requested_by: requested_by,
            reason: reason,
            replan_count: plan.replan_count,
            max_replans: @max_replans
          })

          escalate_to_governance(
            initiative_id,
            plan,
            "replan request by #{requested_by} refused: replan envelope exhausted " <>
              "(#{plan.replan_count}/#{@max_replans}) — repeated replanning without " <>
              "progress is a governance concern, needs human direction"
          )

          {:reply, {:error, :max_replans_exceeded}, state}
        else
          case Plan.replan(plan) do
            {:ok, replanned} ->
              emit_event("plan_replanned", %{
                initiative_id: initiative_id,
                version: replanned.version,
                replan_count: replanned.replan_count,
                requested_by: requested_by,
                reason: reason
              })

              state = %{state | plans: Map.put(state.plans, initiative_id, replanned)}
              state = dispatch_ready(state, initiative_id)
              {:reply, {:ok, replanned}, snapshot_changed(state)}
          end
        end
    end
  end

  @impl true
  def handle_call({:discover, initiative_id, proposer_sub_goal_id, spec, opts}, _from, state) do
    requested_by = Keyword.get(opts, :requested_by, proposer_sub_goal_id)
    job_id = Keyword.get(opts, :job_id)

    emit_event("sub_goal_discover_requested", %{
      "initiative_id" => initiative_id,
      "proposer" => proposer_sub_goal_id,
      "job_id" => job_id,
      "spec" => spec,
      "rationale" => Map.get(spec, "rationale"),
      "requested_by" => requested_by
    })

    case discover_gate(state, initiative_id, proposer_sub_goal_id, spec, job_id) do
      {:error, reason} ->
        plan = Map.get(state.plans, initiative_id)

        emit_event("sub_goal_discover_refused", %{
          "initiative_id" => initiative_id,
          "proposer" => proposer_sub_goal_id,
          "reason" => Atom.to_string(reason),
          "discovery_count" => plan && plan.discovery_count,
          "max_discoveries" => plan && max_discoveries(plan)
        })

        {:reply, {:error, reason}, state}

      {:ok, plan, proposer_sg} ->
        {mode, maturity} = effective_discover_mode(proposer_sg)
        discovery_id = "disc-#{proposer_sub_goal_id}-#{plan.discovery_count + 1}"

        if mode == :observe do
          emit_event("sub_goal_discover_observed", %{
            "initiative_id" => initiative_id,
            "proposer" => proposer_sub_goal_id,
            "spec" => spec,
            "discovery_id" => discovery_id,
            "verdict" => "would_accept",
            "discovery_count" => plan.discovery_count,
            "max_discoveries" => max_discoveries(plan),
            "maturity" => maturity
          })

          {:reply,
           {:ok, :observed,
            %{
              "verdict" => :would_accept,
              "discovery_id" => discovery_id,
              "discovery_count" => plan.discovery_count,
              "max_discoveries" => max_discoveries(plan),
              "maturity" => maturity
            }}, state}
        else
          new_sg =
            SubGoal.new(
              discovery_id,
              Map.fetch!(spec, "goal"),
              depends_on: Map.get(spec, "depends_on", [proposer_sub_goal_id]),
              capability: Map.get(spec, "capability"),
              priority: Map.get(spec, "priority", 5),
              origin: :discovered,
              constraints: proposer_sg.constraints,
              metadata: %{
                discovered_by: proposer_sub_goal_id,
                rationale: Map.get(spec, "rationale"),
                discovery_id: discovery_id
              }
            )

          case Plan.discover_sub_goal(plan, new_sg) do
            {:ok, updated_plan} ->
              emit_event("sub_goal_discovered", %{
                "initiative_id" => initiative_id,
                "proposer" => proposer_sub_goal_id,
                "discovery_id" => discovery_id,
                "sub_goal_id" => discovery_id,
                "depends_on" => new_sg.depends_on,
                "origin" => "discovered",
                "discovery_count" => updated_plan.discovery_count,
                "requested_by" => requested_by
              })

              state = %{state | plans: Map.put(state.plans, initiative_id, updated_plan)}
              state = dispatch_ready(state, initiative_id)

              {:reply, {:ok, new_sg}, snapshot_changed(state)}

            {:error, reason} ->
              emit_event("sub_goal_discover_refused", %{
                "initiative_id" => initiative_id,
                "proposer" => proposer_sub_goal_id,
                "reason" => Atom.to_string(reason),
                "discovery_count" => plan.discovery_count,
                "max_discoveries" => max_discoveries(plan)
              })

              {:reply, {:error, reason}, state}
          end
        end
    end
  end

  @impl true
  def handle_call({:abandon, initiative_id, opts}, _from, state) do
    case Map.get(state.plans, initiative_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      plan ->
        if Keyword.get(opts, :force, false) do
          abandoned = %{plan | status: :abandoned}
          emit_event("plan_abandoned", %{initiative_id: initiative_id, forced: true})
          state = %{state | plans: Map.put(state.plans, initiative_id, abandoned)}
          {:reply, :ok, snapshot_changed(state)}
        else
          escalate_to_governance(
            initiative_id,
            plan,
            "abandon requested — requires governance approval"
          )

          {:reply, :ok, state}
        end
    end
  end

  @impl true
  def handle_call({:resume_sub_goal, initiative_id, sub_goal_id, opts}, _from, state) do
    case Map.get(state.plans, initiative_id) do
      %Plan{status: :active} = plan ->
        case Map.get(plan.sub_goals, sub_goal_id) do
          %SubGoal{status: :suspended} = sg ->
            state =
              resume_node(
                state,
                initiative_id,
                plan,
                sg,
                Keyword.put_new(opts, :closed_by, "explicit resume"),
                "explicit"
              )

            {:reply, {:ok, Map.get(state.plans, initiative_id)}, snapshot_changed(state)}

          %SubGoal{} ->
            {:reply, {:error, :not_suspended}, state}

          nil ->
            {:reply, {:error, :not_found}, state}
        end

      %Plan{} ->
        {:reply, {:error, :not_active}, state}

      nil ->
        {:reply, {:error, :not_found}, state}
    end
  end

  @impl true
  def handle_call({:request_self_use, category, est_micro_usd, reason}, _from, state) do
    case CostLedger.check_orchestrator_self_use(category, est_micro_usd) do
      :within_self_use ->
        emit_event("self_use_auto_approved", %{
          category: category,
          est_micro_usd: est_micro_usd,
          reason: reason
        })

        Logger.info(
          "[orchestrator] self-use auto-approved: #{category} #{est_micro_usd} micro_usd (#{reason})"
        )

        {:reply, {:ok, :auto_approved}, state}

      {:needs_governance, why} ->
        {:reply, propose_self_use_governance(category, est_micro_usd, reason, why), state}
    end
  end

  @impl true
  def handle_call(
        {:request_grant, initiative_id, beneficiary, est_micro_usd, why, opts},
        _from,
        state
      ) do
    category = Keyword.get(opts, :category, :api)
    requested_by = Keyword.get(opts, :requested_by, "unattributed")

    cond do
      category not in [:api, :local_shadow] ->
        {:reply, {:error, :invalid_category}, state}

      not Map.has_key?(state.plans, initiative_id) ->
        {:reply, {:error, :not_found}, state}

      true ->
        payload = %{
          initiative_id: initiative_id,
          beneficiary: beneficiary,
          category: category,
          micro_usd: est_micro_usd,
          requested_by: requested_by,
          why: why
        }

        emit_event("grant_requested", payload)

        case CostLedger.check_orchestrator_grant(category, est_micro_usd) do
          :within_grant_envelope ->
            {:reply, issue_grant(payload), state}

          {:needs_governance, envelope_why} ->
            {:reply, propose_grant_governance(payload, envelope_why), state}
        end
    end
  end

  @impl true
  def handle_cast({:review_finished, job_id, outcome}, state) do
    case Map.get(state.reviews, job_id) do
      nil ->
        {:noreply, state}

      review ->
        state = %{state | reviews: Map.delete(state.reviews, job_id)}
        {:noreply, state |> apply_review_outcome(job_id, review, outcome) |> snapshot_changed()}
    end
  end

  @impl true
  def handle_cast({:reconsider, "gap_closed:" <> key}, state) when key != "" do
    {:noreply,
     state
     |> gap_closed_suspended(String.trim(key), %{how: "closed", by: "reconsider"})
     |> snapshot_changed()}
  end

  @impl true
  def handle_cast({:reconsider, reason}, state) do
    {:noreply, state |> reconsider_suspended(reason, :event) |> snapshot_changed()}
  end

  @impl true
  def handle_cast({:gap_closed, key, info}, state) do
    {:noreply, state |> gap_closed_suspended(key, info) |> snapshot_changed()}
  end

  @impl true
  def handle_cast({:job_finished, job_id, {kind, result}}, state) do
    case Map.get(state.job_to_plan, job_id) do
      nil ->
        {:noreply, state}

      {initiative_id, sub_goal_id} ->
        if Map.has_key?(state.plans, initiative_id) do
          state = handle_sub_goal_outcome(state, initiative_id, sub_goal_id, job_id, kind, result)
          {:noreply, snapshot_changed(state)}
        else
          {:noreply, state}
        end
    end
  end

  @impl true
  def handle_info(:poll_jobs, state) do
    state = sweep_finished_jobs(state)
    state = report_stalled_plans(state, "poll tick")
    state = maybe_reconsider_on_tick(state)

    Process.send_after(self(), :poll_jobs, @poll_interval_ms)
    {:noreply, snapshot_changed(state)}
  end

  @impl true
  def handle_info({:restore_plans, reader, attempt, started_at, gate}, state) do
    cond do
      gate.() ->
        waited_ms = System.monotonic_time(:millisecond) - started_at

        if attempt > 0 do
          Logger.info(
            "[orchestrator] restore waited #{waited_ms} ms (#{attempt} checks) for Crane.JobQueue"
          )

          emit_event("plan_restore_waited", %{
            waited_ms: waited_ms,
            checks: attempt,
            gave_up: false
          })
        end

        {_summary, state} = do_restore_plans(state, reader)
        {:noreply, state}

      attempt < @restore_wait_max_attempts ->
        if attempt == 0,
          do: Logger.info("[orchestrator] restore deferred: Crane.JobQueue is not up yet")

        Process.send_after(
          self(),
          {:restore_plans, reader, attempt + 1, started_at, gate},
          @restore_wait_ms
        )

        {:noreply, state}

      true ->
        waited_ms = System.monotonic_time(:millisecond) - started_at

        Logger.warning(
          "[orchestrator] Crane.JobQueue still not up after #{waited_ms} ms; restoring anyway (dispatches that cannot reach it stay :ready)"
        )

        emit_event("plan_restore_waited", %{waited_ms: waited_ms, checks: attempt, gave_up: true})
        {_summary, state} = do_restore_plans(state, reader)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:sweep_outcome, job_id, outcome}, state) do
    {:noreply, snapshot_changed(apply_sweep_outcome(state, job_id, outcome))}
  end

  @impl true
  def handle_info({:restore_plans, reader}, state) do
    {_summary, state} = do_restore_plans(state, reader)
    {:noreply, state}
  end

  @impl true
  def handle_call({:restore_plans, reader, opts}, _from, state) do
    state =
      if Keyword.get(opts, :adopt_reader, false),
        do: Map.put(state, :ledger_reader, reader),
        else: state

    {summary, state} = do_restore_plans(state, reader)
    {:reply, summary, state}
  end

  defp restore_gate(opts) do
    case Keyword.get(opts, :restore_gate) do
      gate when is_function(gate, 0) -> gate
      _ -> &job_queue_up?/0
    end
  end

  @doc false
  def job_queue_up?, do: is_pid(Process.whereis(Crane.JobQueue))

  defp job_live_here?(job_id) when is_binary(job_id) do
    case Crane.StepBudget.status(job_id) do
      {:error, :not_registered} -> false
      _ -> true
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp job_live_here?(_), do: false

  defp ledger_reader_from(opts) do
    case Keyword.get(opts, :replay) do
      reader when is_function(reader, 2) -> reader
      _ -> &EventLog.recent/2
    end
  end

  defp ledger_reader(state),
    do: Map.get(state, :restore_reader) || Map.get(state, :ledger_reader) || (&EventLog.recent/2)

  defp snapshot_changed(state) do
    {due, fingerprints} = PlanStore.changed(state.plans, Map.get(state, :snapshots, %{}))
    Enum.each(due, &PlanStore.snapshot/1)
    Map.put(state, :snapshots, fingerprints)
  rescue
    e ->
      Logger.warning("[orchestrator] plan snapshot failed (non-fatal): #{Exception.message(e)}")
      state
  end

  defp do_restore_plans(state, reader) do
    restored =
      PlanStore.replay(reader)
      |> Map.drop(Map.keys(state.plans))

    if map_size(restored) == 0 do
      {%{restored: [], reconciled: 0}, state}
    else
      index = PlanStore.job_index(restored)

      state = %{
        state
        | plans: Map.merge(state.plans, restored),
          job_to_plan: Map.merge(state.job_to_plan, index)
      }

      state = Map.put(state, :restore_reader, reader)

      for {initiative_id, plan} <- restored do
        emit_event("plan_restored", %{
          initiative_id: initiative_id,
          plan_id: plan.id,
          sub_goals: map_size(plan.sub_goals),
          dispatched: Enum.count(plan.sub_goals, fn {_, sg} -> sg.status == :dispatched end)
        })
      end

      state =
        Enum.reduce(index, state, fn {job_id, {initiative_id, sub_goal_id}}, acc ->
          if job_live_here?(job_id) do
            readopt_running_job(acc, initiative_id, sub_goal_id, job_id)
          else
            apply_job_stream_outcome(acc, initiative_id, sub_goal_id, job_id, reader)
          end
        end)

      state = Enum.reduce(Map.keys(restored), state, &dispatch_ready(&2, &1))

      Logger.info(
        "[orchestrator] restored #{map_size(restored)} plan(s) from #{PlanStore.stream()}, reconciled #{map_size(index)} job(s)"
      )

      state = Map.delete(state, :restore_reader)
      state = report_stalled_plans(state, "restore", Map.keys(restored))
      {%{restored: Map.keys(restored), reconciled: map_size(index)}, snapshot_changed(state)}
    end
  rescue
    e ->
      Logger.error(
        "[orchestrator] plan restore failed (starting without it): #{Exception.message(e)}"
      )

      {%{restored: [], reconciled: 0}, Map.delete(state, :restore_reader)}
  catch
    :exit, reason ->
      Logger.error("[orchestrator] plan restore exited (starting without it): #{inspect(reason)}")
      {%{restored: [], reconciled: 0}, Map.delete(state, :restore_reader)}
  end

  defp apply_job_stream_outcome(state, initiative_id, sub_goal_id, job_id, reader) do
    case PlanStore.job_outcome(job_id, reader) do
      {:success, result} ->
        handle_sub_goal_outcome(state, initiative_id, sub_goal_id, job_id, :success, result)

      {:failure, result} ->
        handle_sub_goal_outcome(state, initiative_id, sub_goal_id, job_id, :failure, result)

      :lost ->
        handle_sub_goal_outcome(
          state,
          initiative_id,
          sub_goal_id,
          job_id,
          :failure,
          PlanStore.lost_result(job_id)
        )
    end
  end

  defp readopt_running_job(state, initiative_id, sub_goal_id, job_id) do
    plan = Map.get(state.plans, initiative_id)

    plan =
      case plan && Map.get(plan.sub_goals, sub_goal_id) do
        %SubGoal{status: :ready} ->
          case Plan.mark_dispatched(plan, sub_goal_id, job_id) do
            {:ok, p} -> p
            {:error, _} -> plan
          end

        _ ->
          plan
      end

    if plan do
      Logger.info(
        "[orchestrator] re-adopted running job #{job_id} for #{sub_goal_id} (#{initiative_id})"
      )

      emit_event("sub_goal_readopted", %{
        initiative_id: initiative_id,
        sub_goal_id: sub_goal_id,
        job_id: job_id
      })

      %{
        state
        | plans: Map.put(state.plans, initiative_id, plan),
          job_to_plan: Map.put(state.job_to_plan, job_id, {initiative_id, sub_goal_id})
      }
    else
      state
    end
  end

  defp report_stalled_plans(state, where, only \\ nil) do
    reported = Map.get(state, :stall_reported, MapSet.new())

    {stalled, reported} =
      Enum.reduce(state.plans, {[], reported}, fn {initiative_id, plan}, {acc, rep} ->
        in_scope = only == nil or initiative_id in only
        ready = if plan.status == :active, do: Plan.ready_sub_goals(plan), else: []
        in_flight = Enum.any?(plan.sub_goals, fn {_, sg} -> sg.status == :dispatched end)

        if in_scope and ready != [] and not in_flight and not MapSet.member?(rep, initiative_id) do
          {[{initiative_id, Enum.map(ready, & &1.id)} | acc], MapSet.put(rep, initiative_id)}
        else
          {acc, rep}
        end
      end)

    for {initiative_id, ready_ids} <- stalled do
      Logger.warning(
        "[orchestrator] plan #{initiative_id} is stalled after #{where}: ready #{inspect(ready_ids)}, nothing in flight, nothing will move it (replan or abandon)"
      )

      emit_event("plan_stalled", %{
        initiative_id: initiative_id,
        ready: ready_ids,
        after: where
      })
    end

    Map.put(state, :stall_reported, reported)
  end

  defp handle_sub_goal_outcome(state, initiative_id, sub_goal_id, job_id, kind, result) do
    case Map.get(state.plans, initiative_id) do
      %Plan{status: status} when status in [:abandoned, :completed, :failed] ->
        Logger.info(
          "[orchestrator] ignoring #{kind} for #{sub_goal_id} (#{job_id}): plan #{initiative_id} is #{status}"
        )

        %{state | job_to_plan: Map.delete(state.job_to_plan, job_id)}

      nil ->
        %{state | job_to_plan: Map.delete(state.job_to_plan, job_id)}

      _ ->
        apply_sub_goal_outcome(state, initiative_id, sub_goal_id, job_id, kind, result)
    end
  end

  defp apply_sub_goal_outcome(state, initiative_id, sub_goal_id, job_id, :success, result) do
    plan = Map.get(state.plans, initiative_id)
    result = annotate_generic_result(plan, sub_goal_id, result)
    credit_actor(Map.get(plan.sub_goals, sub_goal_id), :success)

    case Plan.mark_completed(plan, sub_goal_id, result) do
      {:ok, updated_plan} ->
        emit_event("sub_goal_completed", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          job_id: job_id,
          plan_status: Atom.to_string(updated_plan.status)
        })

        state = %{
          state
          | plans: Map.put(state.plans, initiative_id, updated_plan),
            job_to_plan: Map.delete(state.job_to_plan, job_id)
        }

        settle_plan(state, initiative_id, updated_plan, "at #{sub_goal_id}")

      {:error, _} ->
        state
    end
  end

  defp apply_sub_goal_outcome(state, initiative_id, sub_goal_id, job_id, :failure, result) do
    plan = Map.get(state.plans, initiative_id)
    sg = Map.get(plan.sub_goals, sub_goal_id)
    reason = Map.get(result, :error, Map.get(result, "error", "unknown failure"))
    revision = revision_verdict(sg, result)
    credit_actor(sg, outcome_signal(result))

    emit_event("sub_goal_revision_observed", %{
      initiative_id: initiative_id,
      sub_goal_id: sub_goal_id,
      job_id: job_id,
      mode: Atom.to_string(AssignmentRevision.mode()),
      verdict: AssignmentRevision.render(revision)
    })

    {state, held?} = maybe_review(state, initiative_id, sub_goal_id, job_id, sg, result, revision)

    cond do
      held? ->
        state

      sg && revision.action == :remainder && AssignmentRevision.mode() == :enact ->
        apply_remainder(state, initiative_id, sub_goal_id, job_id, plan, sg, result, revision)

      sg && revision.action == :park && AssignmentRevision.mode() == :enact ->
        gap =
          if is_binary(revision[:condition]),
            do: %{kind: "condition", text: revision.condition},
            else: %{kind: "capability", name: revision.capability}

        park_node(
          state,
          initiative_id,
          sub_goal_id,
          job_id,
          plan,
          sg,
          result,
          gap,
          revision.reason,
          "ladder"
        )

      sg && revision.action == :reroute && AssignmentRevision.mode() == :enact ->
        rerouted_sg = AssignmentRevision.apply_reroute(sg, revision)

        updated_plan = %{
          plan
          | sub_goals: Map.put(plan.sub_goals, sub_goal_id, rerouted_sg),
            updated_at: DateTime.utc_now()
        }

        emit_event("sub_goal_rerouted", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          from_actor: AssignmentRevision.ran_as(sg),
          to_actor: rerouted_sg.actor_id,
          round: AssignmentRevision.record(rerouted_sg).round,
          retry_count: rerouted_sg.retry_count,
          reason: revision.reason
        })

        emit_event("sub_goal_retrying", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          retry_count: rerouted_sg.retry_count,
          reason: "rerouted to '#{rerouted_sg.actor_id}': " <> reason
        })

        state = %{
          state
          | plans: Map.put(state.plans, initiative_id, updated_plan),
            job_to_plan: Map.delete(state.job_to_plan, job_id)
        }

        dispatch_ready(state, initiative_id)

      sg && SubGoal.retryable?(sg) ->
        retried_sg = SubGoal.prepare_retry(sg)

        updated_plan = %{
          plan
          | sub_goals: Map.put(plan.sub_goals, sub_goal_id, retried_sg),
            updated_at: DateTime.utc_now()
        }

        emit_event("sub_goal_retrying", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          retry_count: retried_sg.retry_count,
          reason: reason
        })

        state = %{
          state
          | plans: Map.put(state.plans, initiative_id, updated_plan),
            job_to_plan: Map.delete(state.job_to_plan, job_id)
        }

        dispatch_ready(state, initiative_id)

      true ->
        mark_failed_and_assess(state, initiative_id, sub_goal_id, job_id, plan, reason)
    end
  end

  defp settle_plan(state, initiative_id, %Plan{} = plan, where) do
    case plan.status do
      :completed ->
        emit_event("plan_completed", %{
          initiative_id: initiative_id,
          progress: Plan.progress(plan)
        })

        state

      :failed ->
        failed =
          plan.sub_goals
          |> Map.values()
          |> Enum.filter(&(&1.status == :failed))
          |> Enum.map(& &1.id)
          |> Enum.sort()

        blocked =
          plan.sub_goals
          |> Map.values()
          |> Enum.filter(&(&1.status == :blocked))
          |> Enum.map(& &1.id)
          |> Enum.sort()

        reason =
          "nothing live after the last node completed #{where}: failed #{inspect(failed)}, blocked #{inspect(blocked)}"

        escalate? = blocked == []

        emit_event("plan_failed", %{
          initiative_id: initiative_id,
          reason: reason,
          failed: failed,
          blocked: blocked,
          escalated: escalate?,
          progress: Plan.progress(plan)
        })

        if escalate?, do: escalate_to_governance(initiative_id, plan, "plan failed — " <> reason)
        notify_plan_failed(initiative_id, plan, reason)
        state

      _ ->
        dispatch_ready(state, initiative_id)
    end
  end

  defp mark_failed_and_assess(state, initiative_id, sub_goal_id, job_id, plan, reason) do
    case Plan.mark_failed(plan, sub_goal_id, reason) do
      {:ok, updated_plan, :continue} ->
        emit_event("sub_goal_failed", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          reason: reason,
          impact: "continue"
        })

        state = %{
          state
          | plans: Map.put(state.plans, initiative_id, updated_plan),
            job_to_plan: Map.delete(state.job_to_plan, job_id)
        }

        dispatch_ready(state, initiative_id)

      {:ok, updated_plan, :blocked} ->
        emit_event("sub_goal_failed", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          reason: reason,
          impact: "blocked"
        })

        escalate_to_governance(
          initiative_id,
          updated_plan,
          "sub-goal '#{sub_goal_id}' failed and blocks downstream work: #{reason}"
        )

        %{
          state
          | plans: Map.put(state.plans, initiative_id, updated_plan),
            job_to_plan: Map.delete(state.job_to_plan, job_id)
        }

      {:ok, updated_plan, :failed} ->
        emit_event("plan_failed", %{
          initiative_id: initiative_id,
          reason: "critical path broken at #{sub_goal_id}: #{reason}"
        })

        escalate_to_governance(
          initiative_id,
          updated_plan,
          "plan failed — critical path broken at '#{sub_goal_id}': #{reason}"
        )

        notify_plan_failed(
          initiative_id,
          updated_plan,
          "critical path broken at #{sub_goal_id}: #{reason}"
        )

        %{
          state
          | plans: Map.put(state.plans, initiative_id, updated_plan),
            job_to_plan: Map.delete(state.job_to_plan, job_id)
        }

      {:error, _} ->
        state
    end
  end

  defp maybe_review(state, _initiative_id, _sub_goal_id, _job_id, nil, _result, _revision),
    do: {state, false}

  defp maybe_review(
         state,
         initiative_id,
         sub_goal_id,
         job_id,
         %SubGoal{} = sg,
         result,
         %{action: :stall} = revision
       ) do
    mode = AssignmentRevision.mode()
    plan = Map.get(state.plans, initiative_id)
    spent = Map.get(state.review_counts, initiative_id, 0)

    cond do
      spent >= PlanReview.max_reviews_per_plan() ->
        emit_event("plan_review_skipped", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          job_id: job_id,
          mode: Atom.to_string(mode),
          reason:
            "#{spent} reviewer jobs already spent on this plan (cap #{PlanReview.max_reviews_per_plan()})"
        })

        {state, false}

      true ->
        case PlanReview.triage(result) do
          {:defer, condition} ->
            emit_event("plan_review_deferred", %{
              initiative_id: initiative_id,
              sub_goal_id: sub_goal_id,
              job_id: job_id,
              mode: Atom.to_string(mode),
              condition: condition,
              stall_reason: revision.reason
            })

            if mode == :enact do
              gap = %{kind: "condition", text: condition}

              {park_node(
                 state,
                 initiative_id,
                 sub_goal_id,
                 job_id,
                 plan,
                 sg,
                 result,
                 gap,
                 revision.reason,
                 "triage"
               ), true}
            else
              {state, false}
            end

          :review ->
            request_review(
              state,
              initiative_id,
              sub_goal_id,
              job_id,
              plan,
              sg,
              result,
              revision,
              mode,
              spent,
              1
            )
        end
    end
  end

  defp maybe_review(state, _initiative_id, _sub_goal_id, _job_id, _sg, _result, _revision),
    do: {state, false}

  defp request_review(
         state,
         initiative_id,
         sub_goal_id,
         job_id,
         plan,
         sg,
         result,
         revision,
         mode,
         spent,
         attempt
       ) do
    recruit = PlanReview.recruit(sg, result)
    role_lines = acting_role_lines()
    attempts = review_attempts(sg, result)

    payload =
      PlanReview.payload(initiative_id, plan, sg, recruit,
        role_lines: role_lines,
        attempts: attempts
      )

    with :ok <- require_role_documents(payload),
         {:ok, review_job_id} <- enqueue_review(payload) do
      emit_event("plan_review_requested", %{
        initiative_id: initiative_id,
        sub_goal_id: sub_goal_id,
        failed_job_id: job_id,
        review_job_id: review_job_id,
        mode: Atom.to_string(mode),
        attempt: attempt,
        stall_reason: revision.reason,
        reviewer: recruit.actor_id || "one-occasion",
        reviewer_kind: Atom.to_string(recruit.kind),
        source: recruit.source,
        source_kind: recruit.source_kind && Atom.to_string(recruit.source_kind),
        recruited_by: Atom.to_string(recruit.how),
        passages: length(recruit.passages),
        roles: Map.get(payload, "roles", []),
        denied_tools:
          payload |> Map.get("constraints", %{}) |> Map.get("deny_tools", []) |> length()
      })

      Logger.info(
        "[orchestrator] plan review of #{sub_goal_id} (#{initiative_id}) dispatched as #{review_job_id} to #{recruit.actor_id || "a one-occasion specialist"} (#{mode})"
      )

      state = %{
        state
        | reviews:
            Map.put(state.reviews, review_job_id, %{
              initiative_id: initiative_id,
              sub_goal_id: sub_goal_id,
              failed_job_id: job_id,
              attempt: attempt,
              mode: mode,
              recruit: recruit,
              result: result
            }),
          review_counts: Map.put(state.review_counts, initiative_id, spent + 1)
      }

      if mode == :enact,
        do: hold_stalled(state, initiative_id, sub_goal_id, job_id, plan, result, review_job_id),
        else: {state, false}
    else
      {:error, %Crane.ActorRole.MissingRole{} = e} ->
        Logger.error(
          "[orchestrator] plan review of #{sub_goal_id} REFUSED: #{Exception.message(e)}"
        )

        Crane.FailSoft.record("engine.request_review", e)

        emit_event("plan_review_refused", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          job_id: job_id,
          mode: Atom.to_string(mode),
          reason: Exception.message(e),
          kind: Atom.to_string(e.kind),
          names: e.names,
          actor_id: e.actor_id
        })

        {state, false}

      {:error, reason} ->
        Logger.warning(
          "[orchestrator] plan review of #{sub_goal_id} could not be dispatched: #{inspect(reason)}"
        )

        emit_event("plan_review_failed", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          job_id: job_id,
          mode: Atom.to_string(mode),
          attempt: attempt,
          reason: inspect(reason)
        })

        {state, false}
    end
  end

  defp require_role_documents(payload) do
    names = Map.get(payload, "roles", [])
    actor = Map.get(payload, "delegate_actor")
    _ = Crane.ActorRole.bind!(Crane.ExpertiseDirectoryServer.actors_root(), actor, names)
    :ok
  rescue
    e in Crane.ActorRole.MissingRole -> {:error, e}
  end

  defp enqueue_review(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: PlanReview.max_steps()
    )
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp hold_stalled(state, initiative_id, sub_goal_id, job_id, plan, result, review_job_id) do
    case Plan.mark_stalled(plan, sub_goal_id, result) do
      {:ok, updated_plan, impact} ->
        emit_event("sub_goal_stalled", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          job_id: job_id,
          review_job_id: review_job_id,
          impact: Atom.to_string(impact)
        })

        {%{
           state
           | plans: Map.put(state.plans, initiative_id, updated_plan),
             job_to_plan: Map.delete(state.job_to_plan, job_id)
         }, true}

      {:error, _} ->
        {state, false}
    end
  end

  defp review_attempts(%SubGoal{} = sg, result) do
    rec = AssignmentRevision.record(sg)
    ran = AssignmentRevision.ran_as(sg)
    ending = Map.get(result, :error) || Map.get(result, "error") || "no report"
    earlier = Enum.reject(Enum.uniq(rec.attempted), &(&1 == ran))

    Enum.map(earlier, &%{actor: &1, ending: "tried in an earlier round (see the record)"}) ++
      [%{actor: ran, ending: to_string(ending)}]
  end

  defp acting_role_lines do
    Crane.ExpertiseDirectoryServer.acting_role_lines().lines
  rescue
    e ->
      Crane.FailSoft.record("engine.acting_role_lines", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("engine.acting_role_lines", {:exit, reason})
      []
  end

  defp apply_review_outcome(state, review_job_id, review, outcome) do
    %{initiative_id: initiative_id, sub_goal_id: sub_goal_id, mode: mode, attempt: attempt} =
      review

    verdict =
      case outcome do
        {:done, result} -> PlanReview.verdict(result)
        _ -> nil
      end

    plan = Map.get(state.plans, initiative_id)
    sg = plan && Map.get(plan.sub_goals, sub_goal_id)

    enact? =
      mode == :enact and match?(%Plan{status: :active}, plan) and
        match?(%SubGoal{status: :stalled}, sg)

    rendered = verdict && Map.new(verdict, fn {k, v} -> {to_string(k), v} end)
    echo = review_echo(outcome, verdict, plan, sg, review)

    emit_event("plan_review_verdict", %{
      initiative_id: initiative_id,
      sub_goal_id: sub_goal_id,
      review_job_id: review_job_id,
      mode: Atom.to_string(mode),
      attempt: attempt,
      reviewer: review.recruit.actor_id || "one-occasion",
      decided: verdict != nil,
      verdict: rendered,
      applied: enact? and verdict != nil,
      echoed: match?({:echoed, _}, echo)
    })

    case echo do
      {:echoed, span} ->
        emit_event("review_echoed_record", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          review_job_id: review_job_id,
          mode: Atom.to_string(mode),
          decided: verdict != nil,
          verdict: verdict && verdict[:verdict],
          span: String.slice(span, 0, 300),
          span_chars: String.length(span)
        })

      :none ->
        :ok
    end

    note_review_on_docket(review, review_job_id, verdict, enact? and verdict != nil)

    cond do
      not enact? ->
        state

      verdict == nil and attempt < 2 ->
        emit_event("plan_review_retrying", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          review_job_id: review_job_id,
          attempt: attempt + 1
        })

        spent = Map.get(state.review_counts, initiative_id, 0)

        {state, _} =
          request_review(
            state,
            initiative_id,
            sub_goal_id,
            review.failed_job_id,
            plan,
            sg,
            review.result,
            %{reason: "reviewer did not decide (attempt #{attempt})"},
            mode,
            spent,
            attempt + 1
          )

        state

      verdict == nil ->
        fail_stalled(
          state,
          initiative_id,
          sub_goal_id,
          review.failed_job_id,
          plan,
          "the plan reviewer did not decide in #{attempt} attempts (job #{review_job_id})"
        )

      true ->
        apply_review_verdict(
          state,
          initiative_id,
          sub_goal_id,
          review,
          review_job_id,
          plan,
          sg,
          verdict
        )
    end
  end

  defp review_echo({:done, result}, verdict, %Plan{} = plan, %SubGoal{} = sg, review) do
    own =
      [
        Map.get(result, :result) || Map.get(result, "result"),
        verdict && verdict[:why],
        verdict && verdict[:next_worker_instructions]
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join("\n")

    quoted = PlanReview.quoted_record(plan, sg, attempts: review_attempts(sg, review.result))
    PlanReview.echo(own, quoted)
  rescue
    e ->
      Crane.FailSoft.record("engine.review_echo", e)
      :none
  catch
    :exit, reason ->
      Crane.FailSoft.record("engine.review_echo", {:exit, reason})
      :none
  end

  defp review_echo(_, _, _, _, _), do: :none

  defp apply_review_verdict(
         state,
         initiative_id,
         sub_goal_id,
         review,
         review_job_id,
         plan,
         sg,
         %{verdict: v} = verdict
       ) do
    why = verdict[:why] || "(no reason stated)"
    next = verdict[:next_worker_instructions]

    case v do
      kind when kind in ["reassign", "workaround"] ->
        case PlanReview.dispatchable_actor(verdict, sg, &acting_agent?/1) do
          {:ok, actor} ->
            reroute = %{
              action: :reroute,
              actor_id: actor,
              attempted:
                AssignmentRevision.record(sg).attempted ++
                  List.wrap(AssignmentRevision.ran_as(sg)),
              reason: "plan reviewer (#{review_job_id}) #{kind}: #{why}"
            }

            released = AssignmentRevision.apply_reroute(sg, reroute)

            released =
              if kind == "workaround" or is_binary(verdict[:gap]) do
                rev = Map.get(released.metadata, :revision, %{})

                %{
                  released
                  | metadata:
                      Map.put(released.metadata, :revision, Map.put(rev, :gap, verdict[:gap]))
                }
              else
                released
              end

            released =
              if is_binary(next),
                do: %{
                  released
                  | metadata: Map.put(released.metadata, :reviewer_instructions, next)
                },
                else: released

            case Plan.release_stalled(plan, released) do
              {:ok, updated_plan} ->
                emit_event("sub_goal_rerouted", %{
                  initiative_id: initiative_id,
                  sub_goal_id: sub_goal_id,
                  from_actor: AssignmentRevision.ran_as(sg),
                  to_actor: actor,
                  round: AssignmentRevision.record(released).round,
                  retry_count: released.retry_count,
                  reason: reroute.reason,
                  by: "plan_reviewer",
                  gap: verdict[:gap]
                })

                emit_event("sub_goal_retrying", %{
                  initiative_id: initiative_id,
                  sub_goal_id: sub_goal_id,
                  retry_count: released.retry_count,
                  reason: "plan reviewer #{kind} → '#{actor}': " <> why
                })

                if is_binary(verdict[:gap]) do
                  emit_event("plan_gap_open", %{
                    initiative_id: initiative_id,
                    sub_goal_id: sub_goal_id,
                    capability: verdict[:gap],
                    by: "plan_reviewer",
                    review_job_id: review_job_id
                  })
                end

                state = %{state | plans: Map.put(state.plans, initiative_id, updated_plan)}
                dispatch_ready(state, initiative_id)

              {:error, reason} ->
                fail_stalled(
                  state,
                  initiative_id,
                  sub_goal_id,
                  review.failed_job_id,
                  plan,
                  "reviewer #{kind} could not be applied (#{inspect(reason)}): #{why}"
                )
            end

          {:error, reason} ->
            fail_stalled(
              state,
              initiative_id,
              sub_goal_id,
              review.failed_job_id,
              plan,
              "reviewer #{kind} names '#{verdict[:actor]}' which cannot be dispatched (#{reason}): #{why}"
            )
        end

      "accept_partial" ->
        done_part =
          case sg.result do
            %{} = r -> Map.get(r, :result) || Map.get(r, "result") || %{}
            _ -> %{}
          end

        accepted = %{
          "result" => done_part,
          "accepted_partial" => true,
          "reviewer_note" => why,
          "review_job_id" => review_job_id
        }

        case Plan.accept_stalled(plan, sub_goal_id, accepted) do
          {:ok, updated_plan} ->
            emit_event("sub_goal_completed", %{
              initiative_id: initiative_id,
              sub_goal_id: sub_goal_id,
              job_id: review.failed_job_id,
              plan_status: Atom.to_string(updated_plan.status),
              accepted_partial: true,
              review_job_id: review_job_id
            })

            state = %{state | plans: Map.put(state.plans, initiative_id, updated_plan)}

            settle_plan(
              state,
              initiative_id,
              updated_plan,
              "at #{sub_goal_id} (accepted partial)"
            )

          {:error, reason} ->
            fail_stalled(
              state,
              initiative_id,
              sub_goal_id,
              review.failed_job_id,
              plan,
              "reviewer accept_partial could not be applied (#{inspect(reason)}): #{why}"
            )
        end

      "abandon" ->
        fail_stalled(
          state,
          initiative_id,
          sub_goal_id,
          review.failed_job_id,
          plan,
          "abandoned by the plan reviewer (#{review_job_id}): #{why}"
        )

      "escalate" ->
        fail_stalled(
          state,
          initiative_id,
          sub_goal_id,
          review.failed_job_id,
          plan,
          "the plan reviewer (#{review_job_id}) says only a person can decide this: #{why}"
        )

      "park" ->
        gap =
          case AssignmentRevision.capability_name(verdict[:gap]) do
            name when is_binary(name) -> %{kind: "capability", name: name}
            nil -> %{kind: "condition", text: verdict[:gap] || verdict[:condition] || why}
          end

        park_node(
          state,
          initiative_id,
          sub_goal_id,
          review.failed_job_id,
          plan,
          sg,
          sg.result || %{},
          gap,
          "plan reviewer (#{review_job_id}) park: #{why}",
          "plan_reviewer"
        )

      "defer" ->
        gap = %{kind: "condition", text: verdict[:condition] || why}

        park_node(
          state,
          initiative_id,
          sub_goal_id,
          review.failed_job_id,
          plan,
          sg,
          sg.result || %{},
          gap,
          "plan reviewer (#{review_job_id}) defer: #{why}",
          "plan_reviewer"
        )

      "decompose" ->
        apply_decompose(
          state,
          initiative_id,
          sub_goal_id,
          review,
          review_job_id,
          plan,
          sg,
          verdict
        )

      other ->
        fail_stalled(
          state,
          initiative_id,
          sub_goal_id,
          review.failed_job_id,
          plan,
          "the plan reviewer (#{review_job_id}) decided '#{other}', which the Engine cannot apply: #{why}"
        )
    end
  end

  defp apply_remainder(state, initiative_id, sub_goal_id, job_id, plan, sg, result, revision) do
    remainder = AssignmentRevision.remainder_node(sg, revision)
    rec = AssignmentRevision.record(remainder)

    done_part = %{
      "result" => Map.get(result, :result) || Map.get(result, "result"),
      "reported" => "partial",
      "remainder" => remainder.id,
      "job_id" => job_id
    }

    with {:ok, with_remainder} <- Plan.insert_remainder(plan, sub_goal_id, remainder),
         {:ok, updated_plan} <- Plan.mark_completed(with_remainder, sub_goal_id, done_part) do
      emit_event("sub_goal_remainder_inserted", %{
        initiative_id: initiative_id,
        sub_goal_id: remainder.id,
        remainder_of: sub_goal_id,
        job_id: job_id,
        depth: rec.remainder_depth,
        goal: String.slice(remainder.goal, 0, 500),
        capability: remainder.capability,
        depends_on: Map.get(updated_plan.sub_goals, remainder.id).depends_on,
        dependents: dependents_of(updated_plan, remainder.id),
        discovery_count: updated_plan.discovery_count,
        reason: revision.reason
      })

      emit_event("sub_goal_completed", %{
        initiative_id: initiative_id,
        sub_goal_id: sub_goal_id,
        job_id: job_id,
        plan_status: Atom.to_string(updated_plan.status),
        partial: true,
        remainder: remainder.id
      })

      state = %{
        state
        | plans: Map.put(state.plans, initiative_id, updated_plan),
          job_to_plan: Map.delete(state.job_to_plan, job_id)
      }

      if Map.get(revision, :park) == true and
           (is_binary(revision[:capability]) or is_binary(revision[:condition])) do
        gap =
          if is_binary(revision[:condition]),
            do: %{kind: "condition", text: revision.condition},
            else: %{kind: "capability", name: revision.capability}

        remainder_sg = Map.get(updated_plan.sub_goals, remainder.id)

        park_node(
          state,
          initiative_id,
          remainder.id,
          job_id,
          updated_plan,
          remainder_sg,
          %{},
          gap,
          revision.reason,
          "ladder"
        )
      else
        settle_plan(
          state,
          initiative_id,
          updated_plan,
          "at #{sub_goal_id} (partial, remainder #{remainder.id})"
        )
      end
    else
      {:error, reason} ->
        Logger.warning(
          "[orchestrator] remainder of #{sub_goal_id} could not be inserted (#{inspect(reason)}); the node fails instead"
        )

        emit_event("sub_goal_remainder_refused", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          job_id: job_id,
          reason: Atom.to_string(reason)
        })

        mark_failed_and_assess(
          state,
          initiative_id,
          sub_goal_id,
          job_id,
          plan,
          "partial, remainder refused (#{reason}): " <> to_string(Map.get(result, :error) || "")
        )
    end
  end

  defp dependents_of(%Plan{sub_goals: sgs}, id),
    do:
      sgs
      |> Map.values()
      |> Enum.filter(&(id in &1.depends_on))
      |> Enum.map(& &1.id)
      |> Enum.sort()

  defp park_node(state, initiative_id, sub_goal_id, job_id, plan, sg, result, gap, reason, by) do
    noted = AssignmentRevision.note_attempt(sg)
    plan = %{plan | sub_goals: Map.put(plan.sub_goals, sub_goal_id, noted)}

    case Plan.suspend(plan, sub_goal_id, gap, result || %{}) do
      {:ok, updated_plan, impact} ->
        gap =
          Plan.gap_of(Map.get(updated_plan.sub_goals, sub_goal_id)) ||
            Map.new(gap, fn {k, v} -> {to_string(k), v} end)

        emit_event("sub_goal_suspended", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          job_id: job_id,
          by: by,
          gap: gap,
          impact: Atom.to_string(impact),
          reason: reason,
          round: AssignmentRevision.record(sg).round
        })

        emit_gap_open(initiative_id, updated_plan, gap, sub_goal_id, job_id, by)

        if gap["kind"] == "capability",
          do: record_assignment_gap(gap["name"], initiative_id, sg, job_id, by)

        if gap["kind"] == "condition" and by == "ladder",
          do: record_condition_gap(gap, initiative_id, sg, job_id)

        trace_gap_open(initiative_id, sub_goal_id, job_id, gap, by)

        state = %{
          state
          | plans: Map.put(state.plans, initiative_id, updated_plan),
            job_to_plan: Map.delete(state.job_to_plan, job_id)
        }

        dispatch_ready(state, initiative_id)

      {:error, why} ->
        Logger.warning(
          "[orchestrator] #{sub_goal_id} could not be parked (#{inspect(why)}); the failure path runs"
        )

        mark_failed_and_assess(
          state,
          initiative_id,
          sub_goal_id,
          job_id,
          plan,
          "park refused (#{why}): " <> reason
        )
    end
  end

  defp trace_gap_open(initiative_id, sub_goal_id, job_id, gap, by) do
    {kind, key, text} = trace_gap_identity(gap)

    if kind do
      Crane.Trace.open(kind, %{
        key: key,
        text: text,
        lineage_root: initiative_id,
        written_by: by,
        job_id: job_id,
        waiting_on: ["#{initiative_id}:#{sub_goal_id}"],
        source: %{
          stream: @stream,
          type: "plan_gap_open",
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id
        }
      })
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("engine.trace_gap_open", e)
      :ok
  end

  defp trace_gap_release(initiative_id, sub_goal_id, gap, closed_by, trigger) do
    {kind, key, _text} = trace_gap_identity(gap)

    if kind,
      do:
        Crane.Trace.release(kind, key, "#{initiative_id}:#{sub_goal_id}", %{
          by: "engine",
          closed_by: closed_by,
          trigger: to_string(trigger)
        })

    :ok
  rescue
    e ->
      Crane.FailSoft.record("engine.trace_gap_release", e)
      :ok
  end

  defp trace_gap_identity(%{"kind" => "capability", "name" => name})
       when is_binary(name) and name != "",
       do: {"gap:capability", Crane.Needs.GapName.key(name), name}

  defp trace_gap_identity(%{"kind" => "condition", "text" => text})
       when is_binary(text) and text != "",
       do:
         {"gap:condition",
          "cond-" <> Base.encode16(<<:erlang.phash2(text, 4_294_967_296)::32>>, case: :lower),
          text}

  defp trace_gap_identity(_), do: {nil, nil, nil}

  defp emit_gap_open(initiative_id, %Plan{} = plan, gap, sub_goal_id, job_id, by) do
    nodes =
      plan
      |> Plan.unmet()
      |> Enum.find_value([sub_goal_id], fn u ->
        if (u["name"] || u["text"]) == (gap["name"] || gap["text"]), do: u["nodes"]
      end)

    emit_event("plan_gap_open", %{
      initiative_id: initiative_id,
      sub_goal_id: sub_goal_id,
      job_id: job_id,
      by: by,
      kind: gap["kind"],
      capability: gap["name"],
      condition: gap["text"],
      key: gap["name"] && Crane.Needs.GapName.key(gap["name"]),
      since_round: gap["since_round"],
      nodes_waiting: nodes,
      unmet: Plan.unmet(plan)
    })
  end

  defp record_assignment_gap(capability, initiative_id, sg, job_id, by)
       when is_binary(capability) do
    at = DateTime.utc_now()

    EventLog.append(SpawnPolicy.capability_stream(), "capability_gap", %{
      capability: capability,
      key: Crane.Needs.GapName.key(capability),
      job_id: job_id,
      scope: if(is_binary(job_id), do: Crane.Context.Provenance.scope(job_id)),
      at: DateTime.to_iso8601(at),
      seam: "orchestrator",
      resolution: "parked",
      source: "assignment_revision",
      by: by,
      initiative_id: initiative_id,
      sub_goal_id: sg.id,
      round: AssignmentRevision.record(sg).round
    })

    if is_binary(job_id),
      do: SpawnPolicy.note_gap(capability, job_id, at, source: "assignment_revision")

    Crane.Needs.GapNotice.notice(%{
      kind: nil,
      need: capability,
      key: Crane.Needs.GapName.key(capability),
      finding: "a plan sub-goal is parked on it (#{initiative_id}/#{sg.id}, by #{by})",
      source: "assignment_revision",
      detected_by: Enum.filter([job_id, AssignmentRevision.ran_as(sg)], &is_binary/1),
      job_id: job_id,
      detail: String.slice(sg.goal || "", 0, 400)
    })

    :ok
  rescue
    e ->
      Crane.FailSoft.record("engine.record_assignment_gap", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("engine.record_assignment_gap", {:exit, reason})
      :ok
  end

  defp record_assignment_gap(_, _, _, _, _), do: :ok

  defp record_condition_gap(%{"text" => text} = gap, initiative_id, sg, job_id)
       when is_binary(text) and text != "" do
    {_kind, key, _} = trace_gap_identity(gap)

    Crane.Needs.GapNotice.notice(%{
      kind: "tool",
      need: text,
      key: key,
      finding:
        "a plan sub-goal is parked on a condition outside the plan (#{initiative_id}/#{sg.id}, stated by the actor): #{String.slice(text, 0, 200)}",
      source: "assignment_revision",
      detected_by: Enum.filter([job_id, AssignmentRevision.ran_as(sg)], &is_binary/1),
      job_id: job_id,
      detail: String.slice(sg.goal || "", 0, 400)
    })

    :ok
  rescue
    e ->
      Crane.FailSoft.record("engine.record_condition_gap", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("engine.record_condition_gap", {:exit, reason})
      :ok
  end

  defp record_condition_gap(_, _, _, _), do: :ok

  defp maybe_reconsider_on_tick(state) do
    now = System.monotonic_time(:millisecond)
    last = Map.get(state, :last_reconsider_at, now)

    any_parked? =
      Enum.any?(state.plans, fn {_, p} ->
        p.status == :active and Enum.any?(p.sub_goals, fn {_, sg} -> sg.status == :suspended end)
      end)

    if any_parked? and now - last >= reconsider_interval_ms(),
      do: reconsider_suspended(state, "interval", :tick),
      else: state
  end

  defp reconsider_interval_ms,
    do: Application.get_env(:crane, :plan_reconsider_interval_ms, @reconsider_interval_ms)

  defp reconsider_suspended(state, reason, trigger) do
    state = Map.put(state, :last_reconsider_at, System.monotonic_time(:millisecond))

    Enum.reduce(state.plans, state, fn {initiative_id, plan}, acc ->
      if plan.status != :active do
        acc
      else
        plan.sub_goals
        |> Map.values()
        |> Enum.filter(&(&1.status == :suspended))
        |> Enum.reduce(acc, fn sg, acc2 ->
          current = Map.get(acc2.plans, initiative_id)
          gap = Plan.gap_of(sg) || %{}

          attempted =
            AssignmentRevision.record(sg).attempted ++ List.wrap(AssignmentRevision.ran_as(sg))

          case gap["kind"] do
            "capability" ->
              case AssignmentRevision.candidates_for(gap["name"]) -- attempted do
                [actor | _] ->
                  resume_node(
                    acc2,
                    initiative_id,
                    current,
                    sg,
                    [
                      actor_id: actor,
                      closed_by: "'#{actor}' now declares '#{gap["name"]}' (#{reason})"
                    ],
                    Atom.to_string(trigger)
                  )

                [] ->
                  acc2
              end

            "condition" when trigger == :tick ->
              if parked_for_ms(gap) >= reconsider_interval_ms(),
                do:
                  resume_node(
                    acc2,
                    initiative_id,
                    current,
                    sg,
                    [
                      closed_by:
                        "reconsidered after the interval (#{reason}); condition: #{gap["text"]}"
                    ],
                    "interval"
                  ),
                else: acc2

            _ ->
              acc2
          end
        end)
      end
    end)
  end

  defp parked_for_ms(%{"at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> max(DateTime.diff(DateTime.utc_now(), dt, :millisecond), 0)
      _ -> 0
    end
  end

  defp parked_for_ms(_), do: 0

  defp resume_node(state, initiative_id, %Plan{} = plan, %SubGoal{} = sg, opts, trigger) do
    gap = Plan.gap_of(sg) || %{}

    case Plan.resume(plan, sg.id, opts) do
      {:ok, updated_plan} ->
        resumed = Map.get(updated_plan.sub_goals, sg.id)

        emit_event("sub_goal_resumed", %{
          initiative_id: initiative_id,
          sub_goal_id: sg.id,
          trigger: trigger,
          closed_by: Keyword.get(opts, :closed_by),
          actor_id: resumed.actor_id,
          gap: gap,
          round: AssignmentRevision.record(resumed).round,
          retry_count: resumed.retry_count
        })

        if gap != %{} do
          emit_event("plan_gap_closed", %{
            initiative_id: initiative_id,
            sub_goal_id: sg.id,
            kind: gap["kind"],
            capability: gap["name"],
            condition: gap["text"],
            key: gap["name"] && Crane.Needs.GapName.key(gap["name"]),
            closed_by: Keyword.get(opts, :closed_by),
            trigger: trigger,
            unmet: Plan.unmet(updated_plan)
          })

          trace_gap_release(initiative_id, sg.id, gap, Keyword.get(opts, :closed_by), trigger)
        end

        state = %{state | plans: Map.put(state.plans, initiative_id, updated_plan)}
        dispatch_ready(state, initiative_id)

      {:error, why} ->
        Logger.warning("[orchestrator] #{sg.id} could not be resumed: #{inspect(why)}")
        state
    end
  end

  defp gap_closed_suspended(state, key, info) when is_binary(key) do
    Enum.reduce(state.plans, state, fn {initiative_id, plan}, acc ->
      if plan.status != :active do
        acc
      else
        plan.sub_goals
        |> Map.values()
        |> Enum.filter(fn sg -> sg.status == :suspended and gap_key(Plan.gap_of(sg)) == key end)
        |> Enum.map(& &1.id)
        |> Enum.reduce(acc, fn sg_id, acc2 ->
          current = Map.get(acc2.plans, initiative_id)
          sg = current && Map.get(current.sub_goals, sg_id)

          if current && current.status == :active && sg && sg.status == :suspended,
            do: apply_gap_closed(acc2, initiative_id, current, sg, info),
            else: acc2
        end)
      end
    end)
  end

  defp gap_closed_suspended(state, _key, _info), do: state

  defp gap_key(%{"kind" => "capability", "name" => name}) when is_binary(name) and name != "",
    do: Crane.Needs.GapName.key(name)

  defp gap_key(_), do: nil

  defp apply_gap_closed(state, initiative_id, plan, %SubGoal{} = sg, info) do
    gap = Plan.gap_of(sg) || %{}
    name = gap["name"]
    how = to_string(info[:how] || info["how"] || "closed")
    by = to_string(info[:by] || info["by"] || "gap funnel")
    detail = gap_closed_detail(info)

    attempted =
      AssignmentRevision.record(sg).attempted ++ List.wrap(AssignmentRevision.ran_as(sg))

    case {how, AssignmentRevision.candidates_for(name) -- attempted} do
      {_, [actor | _]} ->
        resume_node(
          state,
          initiative_id,
          plan,
          sg,
          [
            actor_id: actor,
            closed_by: "'#{actor}' now declares '#{name}' (gap #{how} by #{by}: #{detail})"
          ],
          "gap_closed"
        )

      {"patched", []} ->
        resume_node(
          state,
          initiative_id,
          plan,
          sg,
          [closed_by: "'#{name}' patched (#{by}: #{detail})"],
          "gap_closed"
        )

      {_, []} ->
        stall_parked_node(state, initiative_id, plan, sg, gap, by, detail)
    end
  end

  defp gap_closed_detail(info) do
    [
      info[:remedy] || info["remedy"],
      info[:finding] || info["finding"],
      info[:detail] || info["detail"],
      info[:reason] || info["reason"]
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.join("; ")
    |> String.slice(0, 600)
    |> case do
      "" -> "no detail stated"
      d -> d
    end
  end

  defp stall_parked_node(state, initiative_id, plan, %SubGoal{} = sg, gap, by, detail) do
    name = gap["name"]
    closed_by = "the gap funnel closed '#{name}' (#{by}: #{detail})"
    job_id = sg.job_id

    case Plan.close_gap(plan, sg.id, closed_by) do
      {:ok, updated_plan} ->
        emit_event("plan_gap_closed", %{
          initiative_id: initiative_id,
          sub_goal_id: sg.id,
          kind: gap["kind"],
          capability: name,
          condition: gap["text"],
          key: name && Crane.Needs.GapName.key(name),
          closed_by: closed_by,
          trigger: "gap_closed",
          unmet: Plan.unmet(updated_plan)
        })

        trace_gap_release(initiative_id, sg.id, gap, closed_by, "gap_closed")

        state = %{state | plans: Map.put(state.plans, initiative_id, updated_plan)}
        sg = Map.get(updated_plan.sub_goals, sg.id)
        rec = AssignmentRevision.record(sg)
        prior = sg.result || %{}
        ending = Map.get(prior, :error) || Map.get(prior, "error") || "parked on '#{name}'"

        result =
          prior
          |> Map.put(
            :error,
            "#{ending} — the capability it named ('#{name}') is not one: #{closed_by}"
          )
          |> Map.put(:gap_closed, %{"capability" => name, "by" => by, "detail" => detail})

        revision = %{
          action: :stall,
          reason:
            "parked on '#{name}', which the gap funnel closed (#{by}: #{detail}); nothing will declare it, so the reviewer judges what the node needs",
          reported: nil,
          round: rec.round,
          attempted: rec.attempted,
          capability: name,
          gap_closed: true
        }

        emit_event("sub_goal_revision_observed", %{
          initiative_id: initiative_id,
          sub_goal_id: sg.id,
          job_id: job_id,
          mode: Atom.to_string(AssignmentRevision.mode()),
          verdict: AssignmentRevision.render(revision)
        })

        {state, held?} =
          case PlanReview.triage(result) do
            :review -> maybe_review(state, initiative_id, sg.id, job_id, sg, result, revision)
            {:defer, _} -> {state, false}
          end

        if held? do
          state
        else
          note =
            "\n\nNOTE FROM THE ORCHESTRATOR: this sub-goal was parked on '#{name}', which the gap funnel " <>
              "judged not a capability (#{by}: #{detail}). Do not wait for it or name it again: do the task with " <>
              "what exists, or name precisely what is missing."

          resume_node(
            state,
            initiative_id,
            Map.get(state.plans, initiative_id),
            sg,
            [
              closed_by: closed_by <> " — no reviewer could be had",
              goal: (sg.goal || "") <> note
            ],
            "gap_closed"
          )
        end

      {:error, why} ->
        Logger.warning(
          "[orchestrator] #{sg.id}: the closed gap '#{name}' could not be recorded (#{inspect(why)})"
        )

        state
    end
  end

  defp apply_decompose(
         state,
         initiative_id,
         sub_goal_id,
         review,
         review_job_id,
         plan,
         sg,
         verdict
       ) do
    why = verdict[:why] || "(no reason stated)"
    rec = AssignmentRevision.record(AssignmentRevision.note_attempt(sg))
    depth = rec.remainder_depth + 1
    pieces_text = verdict[:pieces] || []

    cond do
      pieces_text == [] ->
        fail_stalled(
          state,
          initiative_id,
          sub_goal_id,
          review.failed_job_id,
          plan,
          "the plan reviewer (#{review_job_id}) decided decompose with no pieces: #{why}"
        )

      depth > AssignmentRevision.max_remainder_depth() ->
        emit_event("plan_repair_climbed", %{
          initiative_id: initiative_id,
          sub_goal_id: sub_goal_id,
          review_job_id: review_job_id,
          depth: depth,
          cap: AssignmentRevision.max_remainder_depth(),
          pieces: pieces_text
        })

        fail_stalled(
          state,
          initiative_id,
          sub_goal_id,
          review.failed_job_id,
          plan,
          "the repair of '#{sub_goal_id}' has climbed to the plan's own goal (decompose at depth #{depth}, cap #{AssignmentRevision.max_remainder_depth()}); only the requester can reframe it. Reviewer (#{review_job_id}): #{why}; pieces: #{Enum.join(pieces_text, " | ")}"
        )

      true ->
        pieces =
          pieces_text
          |> Enum.with_index(1)
          |> Enum.map(fn {text, i} ->
            SubGoal.new("rem-#{sub_goal_id}-#{depth}.#{i}", text,
              capability: sg.capability,
              priority: sg.priority,
              max_retries: sg.max_retries,
              constraints: sg.constraints || %{},
              origin: :remainder,
              metadata: %{
                revision: %{
                  round: 0,
                  attempted: rec.attempted,
                  remainder_depth: depth,
                  remainder_of: sub_goal_id,
                  piece: i,
                  by: "plan_reviewer",
                  review_job_id: review_job_id
                }
              }
            )
          end)

        closed = %{
          "decomposed_into" => Enum.map(pieces, & &1.id),
          "reviewer_note" => why,
          "review_job_id" => review_job_id,
          "result" =>
            (sg.result && (Map.get(sg.result, :result) || Map.get(sg.result, "result"))) || nil
        }

        before =
          plan.sub_goals
          |> Map.values()
          |> Enum.filter(&(&1.status == :completed))
          |> Enum.map(& &1.id)
          |> Enum.sort()

        case Plan.decompose_stalled(plan, sub_goal_id, pieces, closed) do
          {:ok, updated_plan} ->
            emit_event("plan_repaired", %{
              initiative_id: initiative_id,
              sub_goal_id: sub_goal_id,
              review_job_id: review_job_id,
              depth: depth,
              added: Enum.map(pieces, & &1.id),
              rewired: dependents_of(updated_plan, List.last(pieces).id) -- [sub_goal_id],
              kept_completed: before,
              discovery_count: updated_plan.discovery_count,
              why: why
            })

            emit_event("sub_goal_completed", %{
              initiative_id: initiative_id,
              sub_goal_id: sub_goal_id,
              job_id: review.failed_job_id,
              plan_status: Atom.to_string(updated_plan.status),
              decomposed: true,
              review_job_id: review_job_id
            })

            state = %{state | plans: Map.put(state.plans, initiative_id, updated_plan)}
            settle_plan(state, initiative_id, updated_plan, "at #{sub_goal_id} (decomposed)")

          {:error, reason} ->
            fail_stalled(
              state,
              initiative_id,
              sub_goal_id,
              review.failed_job_id,
              plan,
              "reviewer decompose could not be applied (#{inspect(reason)}): #{why}"
            )
        end
    end
  end

  defp fail_stalled(state, initiative_id, sub_goal_id, job_id, plan, reason) do
    emit_event("plan_review_unresolved", %{
      initiative_id: initiative_id,
      sub_goal_id: sub_goal_id,
      reason: reason
    })

    mark_failed_and_assess(state, initiative_id, sub_goal_id, job_id, plan, reason)
  end

  defp note_review_on_docket(review, review_job_id, verdict, applied?) do
    Crane.Auditor.Docket.note(%{
      plan_review: true,
      principal: "orchestrator:engine",
      action: "plan_review",
      initiative_id: review.initiative_id,
      sub_goal_id: review.sub_goal_id,
      review_job_id: review_job_id,
      reviewer: review.recruit.actor_id || "one-occasion",
      reviewer_kind: Atom.to_string(review.recruit.kind),
      source: review.recruit.source,
      verdict: verdict && verdict.verdict,
      actor: verdict && verdict[:actor],
      applied: applied?,
      mode: Atom.to_string(review.mode)
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp acting_agent?(actor_id) when is_binary(actor_id) do
    soul = Crane.ExpertiseDirectoryServer.get_soul(actor_id)

    CapabilityRouting.kind_of(soul) == :agent and
      to_string(Map.get(soul, :status) || Map.get(soul, "status")) in ["active", "idle"]
  rescue
    _ -> false
  end

  defp acting_agent?(_), do: false

  defp credit_actor(%SubGoal{} = sg, signal) when signal in [:success, :failure, :partial] do
    actor = AssignmentRevision.ran_as(sg)
    capability = sg.capability

    if is_binary(actor) and actor != "" and is_binary(capability) and
         String.trim(capability) != "" do
      Crane.ExpertiseDirectoryServer.record_outcome(actor, capability, signal)
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("engine.credit_actor", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("engine.credit_actor", {:exit, reason})
      :ok
  end

  defp credit_actor(_, _), do: :ok

  @doc false
  def outcome_signal(result) when is_map(result) do
    reported = Map.get(result, :reported) || Map.get(result, "reported")
    missing = Map.get(result, :missing) || Map.get(result, "missing")

    cond do
      reported == "partial" -> :partial
      reported == "blocked" and is_binary(missing) and String.trim(missing) != "" -> :partial
      true -> :failure
    end
  end

  def outcome_signal(_), do: :failure

  defp revision_verdict(%SubGoal{} = sg, result) when is_map(result) do
    AssignmentRevision.decide(sg, result)
  rescue
    e ->
      Logger.warning(
        "[orchestrator] assignment revision failed for #{sg.id}: #{Exception.message(e)}"
      )

      %{
        action: :retry,
        reason: "revision raised: #{Exception.message(e)}",
        reported: nil,
        round: 0,
        attempted: []
      }
  catch
    :exit, reason ->
      %{
        action: :retry,
        reason: "revision exited: #{inspect(reason)}",
        reported: nil,
        round: 0,
        attempted: []
      }
  end

  defp revision_verdict(_sg, _result),
    do: %{action: :retry, reason: "no sub-goal to revise", reported: nil, round: 0, attempted: []}

  defp dispatch_ready(state, initiative_id) do
    plan = Map.get(state.plans, initiative_id)

    if plan == nil or plan.status != :active do
      state
    else
      ready = Plan.ready_sub_goals(plan)

      state =
        Enum.reduce(ready, state, fn sg, acc ->
          dispatch_sub_goal(acc, initiative_id, sg)
        end)

      updated_plan = Map.get(state.plans, initiative_id)

      if updated_plan && updated_plan.status == :active do
        newly_ready = Plan.ready_sub_goals(updated_plan) -- ready

        Enum.reduce(newly_ready, state, fn sg, acc ->
          dispatch_sub_goal(acc, initiative_id, sg)
        end)
      else
        state
      end
    end
  end

  defp dispatch_sub_goal(state, initiative_id, %SubGoal{} = sg) do
    case current_sub_goal(state, initiative_id, sg.id) do
      %SubGoal{status: :ready} = current ->
        if Ledger.consult?(current) do
          dispatch_sub_goal_via_ledger(state, initiative_id, current)
        else
          do_dispatch_sub_goal(state, initiative_id, current)
        end

      _ ->
        state
    end
  end

  defp current_sub_goal(state, initiative_id, sub_goal_id) do
    case Map.get(state.plans, initiative_id) do
      %Plan{sub_goals: sgs} -> Map.get(sgs, sub_goal_id)
      _ -> nil
    end
  end

  defp dispatch_sub_goal_via_ledger(state, initiative_id, %SubGoal{} = sg) do
    reader = ledger_reader(state)

    case Ledger.lookup(initiative_id, sg.id, reader) do
      {:completed, job_id} when is_binary(job_id) ->
        reconcile_from_job_stream(state, initiative_id, sg, job_id, reader, :completed)

      {:completed, nil} ->
        reconcile_completed_from_ledger(state, initiative_id, sg)

      {:dispatched, job_id} when is_binary(job_id) ->
        if job_live_here?(job_id) do
          readopt_running_job(state, initiative_id, sg.id, job_id)
        else
          reconcile_from_job_stream(state, initiative_id, sg, job_id, reader, :dispatched)
        end

      {:dispatched, nil} ->
        Logger.warning(
          "[orchestrator] skipping dispatch of #{sg.id} for #{initiative_id}: " <>
            "ledger shows already dispatched and names no job to reconcile from"
        )

        emit_event("sub_goal_dispatch_skipped", %{
          initiative_id: initiative_id,
          sub_goal_id: sg.id,
          reason: "ledger shows already dispatched, no job id to reconcile from"
        })

        state

      {:not_started, _} ->
        do_dispatch_sub_goal(state, initiative_id, sg)
    end
  end

  defp reconcile_from_job_stream(
         state,
         initiative_id,
         %SubGoal{} = sg,
         job_id,
         reader,
         ledger_said
       ) do
    plan = Map.get(state.plans, initiative_id)

    case Plan.mark_dispatched(plan, sg.id, job_id) do
      {:ok, dispatched_plan} ->
        outcome = PlanStore.job_outcome(job_id, reader)

        Logger.info(
          "[orchestrator] reconciling #{sg.id} for #{initiative_id} from job #{job_id} " <>
            "(ledger said #{ledger_said}, stream says #{elem_or_atom(outcome)})"
        )

        emit_event("sub_goal_reconciled_from_job", %{
          initiative_id: initiative_id,
          sub_goal_id: sg.id,
          job_id: job_id,
          ledger_said: Atom.to_string(ledger_said),
          stream_said: Atom.to_string(elem_or_atom(outcome))
        })

        state = %{state | plans: Map.put(state.plans, initiative_id, dispatched_plan)}

        case outcome do
          {:success, result} ->
            handle_sub_goal_outcome(state, initiative_id, sg.id, job_id, :success, result)

          {:failure, result} ->
            handle_sub_goal_outcome(state, initiative_id, sg.id, job_id, :failure, result)

          :lost ->
            handle_sub_goal_outcome(
              state,
              initiative_id,
              sg.id,
              job_id,
              :failure,
              PlanStore.lost_result(job_id)
            )
        end

      {:error, _} ->
        state
    end
  end

  defp elem_or_atom({kind, _}), do: kind
  defp elem_or_atom(atom) when is_atom(atom), do: atom

  defp reconcile_completed_from_ledger(state, initiative_id, %SubGoal{} = sg) do
    plan = Map.get(state.plans, initiative_id)

    with {:ok, dispatched_plan} <- Plan.mark_dispatched(plan, sg.id, "ledger-recovered"),
         {:ok, completed_plan} <-
           Plan.mark_completed(dispatched_plan, sg.id, %{"recovered_from_ledger" => true}) do
      Logger.info(
        "[orchestrator] reconciled #{sg.id} for #{initiative_id} from ledger (already completed)"
      )

      emit_event("sub_goal_reconciled_from_ledger", %{
        initiative_id: initiative_id,
        sub_goal_id: sg.id,
        capability: sg.capability,
        actor_id: sg.actor_id
      })

      %{state | plans: Map.put(state.plans, initiative_id, completed_plan)}
    else
      {:error, _} -> state
    end
  end

  defp do_dispatch_sub_goal(state, initiative_id, %SubGoal{} = sg) do
    case sub_goal_routing(sg) do
      %{outcome: :refused} = routing -> refuse_sub_goal(state, initiative_id, sg, routing)
      routing -> enqueue_sub_goal(state, initiative_id, sg, routing)
    end
  end

  defp sub_goal_routing(%SubGoal{actor_id: actor_id} = sg)
       when is_binary(actor_id) and actor_id != "" do
    %{
      outcome: :explicit,
      cause: :explicit,
      requested: sg.capability,
      actor_id: actor_id,
      flag: false,
      note: "explicit actor '#{actor_id}'"
    }
  end

  defp sub_goal_routing(%SubGoal{} = sg) do
    meta = sg.metadata || %{}

    offered =
      Map.get(
        meta,
        :capability_vocabulary_offered,
        Map.get(meta, "capability_vocabulary_offered")
      )

    CapabilityRouting.resolve(sg.capability, vocabulary_offered: offered)
  rescue
    e ->
      Logger.warning(
        "[orchestrator] capability routing failed for #{sg.id}: #{Exception.message(e)}"
      )

      %{
        outcome: :generic,
        cause: :routing_error,
        requested: sg.capability,
        flag: true,
        note: "capability routing raised; ran as a generic agent"
      }
  end

  defp enqueue_sub_goal(state, initiative_id, %SubGoal{} = sg, routing) do
    plan = Map.get(state.plans, initiative_id)
    routed_sg = %{sg | actor_id: Map.get(routing, :actor_id) || sg.actor_id}

    plane_resolution =
      Crane.PlaneResolver.resolve(%{
        initiative: initiative_id,
        sub_goal: sg.id,
        capability: sg.capability,
        actor: routed_sg.actor_id
      })

    payload = %{
      "goal" => sg.goal,
      "max_steps" => 20,
      "orchestrator_initiative" => initiative_id,
      "orchestrator_sub_goal" => sg.id
    }

    payload =
      case plane_resolution do
        {:ok, %{plane: plane}} -> Map.put(payload, "plane_id", plane.id)
        _ -> payload
      end

    payload =
      case routing do
        %{actor_id: id} when is_binary(id) -> Map.put(payload, "delegate_actor", id)
        _ -> payload
      end

    payload = bind_position_roles(payload, initiative_id, sg)

    payload =
      if routing.outcome in [:explicit, :unrouted],
        do: payload,
        else: Map.put(payload, "routing", CapabilityRouting.render(routing))

    payload =
      if sg.constraints && map_size(sg.constraints) > 0 do
        Map.put(payload, "constraints", SubGoal.constraints_payload(sg))
      else
        payload
      end

    payload =
      if plan do
        dep_results = Plan.dependency_results(plan, sg)

        if map_size(dep_results) > 0 do
          Map.put(payload, "dependency_results", dep_results)
        else
          payload
        end
      else
        payload
      end

    payload =
      if plan do
        siblings = Plan.sibling_context(plan, sg)

        if siblings != [] do
          Map.put(payload, "initiative_context", %{"sub_goals" => siblings})
        else
          payload
        end
      else
        payload
      end

    payload =
      case plan && Plan.unmet(plan) do
        [_ | _] = unmet ->
          Map.update(
            payload,
            "initiative_context",
            %{"waiting_on" => unmet},
            &Map.put(&1, "waiting_on", unmet)
          )

        _ ->
          payload
      end

    case enqueue_job(payload) do
      {:ok, job_id} ->
        Logger.info("[orchestrator] dispatched #{sg.id} as #{job_id} for #{initiative_id}")

        rendered = CapabilityRouting.render(routing)

        emit_event("sub_goal_dispatched", %{
          initiative_id: initiative_id,
          sub_goal_id: sg.id,
          job_id: job_id,
          capability: sg.capability,
          actor_id: routed_sg.actor_id,
          routing: rendered
        })

        note_unresolved_capability(routing, rendered, initiative_id, sg, job_id)
        observe_plane_resolution(plane_resolution, initiative_id, routed_sg, job_id)

        case Plan.mark_dispatched(plan, sg.id, job_id) do
          {:ok, updated_plan} ->
            updated_plan = put_sub_goal_routing(updated_plan, sg.id, rendered)

            %{
              state
              | plans: Map.put(state.plans, initiative_id, updated_plan),
                job_to_plan: Map.put(state.job_to_plan, job_id, {initiative_id, sg.id})
            }

          {:error, _} ->
            state
        end

      {:error, reason} ->
        Logger.error("[orchestrator] failed to dispatch #{sg.id}: #{inspect(reason)}")
        state
    end
  end

  defp enqueue_job(payload) do
    Crane.JobQueue.enqueue("llm_react", payload, handler: Crane.Jobs.LlmReact, max_steps: 20)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp annotate_generic_result(plan, sub_goal_id, result) when is_map(result) do
    with %{sub_goals: sgs} <- plan,
         %SubGoal{metadata: %{routing: routing}} <- Map.get(sgs, sub_goal_id),
         true <- CapabilityRouting.generic_flagged?(routing) do
      Map.put(
        result,
        "routing_note",
        "ran as a GENERIC agent, not a specialist: " <> routing["note"]
      )
    else
      _ -> result
    end
  end

  defp annotate_generic_result(_plan, _sub_goal_id, result), do: result

  defp put_sub_goal_routing(plan, sub_goal_id, rendered) do
    case Map.get(plan.sub_goals, sub_goal_id) do
      %SubGoal{} = sg ->
        sg = %{sg | metadata: Map.put(sg.metadata || %{}, :routing, rendered)}
        %{plan | sub_goals: Map.put(plan.sub_goals, sub_goal_id, sg)}

      _ ->
        plan
    end
  end

  defp note_unresolved_capability(%{flag: true} = routing, rendered, initiative_id, sg, job_id) do
    emit_event("sub_goal_capability_unresolved", %{
      initiative_id: initiative_id,
      sub_goal_id: sg.id,
      job_id: job_id,
      routing: rendered
    })

    case routing.cause do
      :unstaffed ->
        holders = Enum.map(routing[:holders] || [], &%{id: &1["id"], status: &1["status"]})
        capability = routing[:capability]

        Task.start(fn ->
          Crane.Governance.Admission.staff(holders,
            capability: capability,
            job_id: job_id,
            seam: :orchestrator
          )
        end)

      :specialist_gap ->
        record_specialist_gap(routing, initiative_id, sg, job_id)

      _ ->
        :ok
    end

    :ok
  end

  defp note_unresolved_capability(_routing, _rendered, _initiative_id, _sg, _job_id), do: :ok

  defp record_specialist_gap(routing, initiative_id, sg, job_id) do
    capability = String.trim(routing.requested)
    at = DateTime.to_iso8601(DateTime.utc_now())

    EventLog.append(SpawnPolicy.capability_stream(), "capability_gap", %{
      capability: capability,
      job_id: job_id,
      scope: if(is_binary(job_id), do: Crane.Context.Provenance.scope(job_id)),
      at: at,
      seam: "orchestrator",
      resolution: "orchestrator_gap",
      initiative_id: initiative_id,
      sub_goal_id: sg.id
    })

    if is_binary(job_id),
      do: SpawnPolicy.note_gap(capability, job_id, DateTime.utc_now(), source: "specialist_gap")

    assessment = SpawnPolicy.assess(capability)

    EventLog.append("governance", "specialist_gap", %{
      capability: capability,
      initiative_id: initiative_id,
      sub_goal_id: sg.id,
      job_id: job_id,
      goal: String.slice(sg.goal || "", 0, 500),
      spawn_assessment: render_assessment(assessment),
      at: at
    })

    case assessment do
      {:warranted, evidence} ->
        EventLog.append("governance", "spawn_warranted", %{
          capability: capability,
          evidence: evidence,
          job_id: job_id,
          actor_id: nil,
          channel: nil,
          seam: :orchestrator,
          shadowed_by: nil,
          candidates: nil,
          at: at
        })

      _ ->
        :ok
    end
  rescue
    e -> Logger.warning("[orchestrator] specialist-gap record failed: #{Exception.message(e)}")
  catch
    :exit, _ -> :ok
  end

  defp render_assessment({:warranted, evidence}), do: %{warranted: true, evidence: evidence}
  defp render_assessment({:not_warranted, reason}), do: %{warranted: false, reason: reason}
  defp render_assessment(_), do: %{warranted: false, reason: :unknown}

  defp refuse_sub_goal(state, initiative_id, %SubGoal{} = sg, routing) do
    plan = Map.get(state.plans, initiative_id)
    reason = "capability refused at dispatch: " <> routing.note
    rendered = CapabilityRouting.render(routing)

    emit_event("sub_goal_capability_refused", %{
      initiative_id: initiative_id,
      sub_goal_id: sg.id,
      capability: sg.capability,
      routing: rendered
    })

    case Plan.mark_failed(plan, sg.id, reason) do
      {:ok, updated_plan, impact} ->
        updated_plan = put_sub_goal_routing(updated_plan, sg.id, rendered)

        emit_event("sub_goal_failed", %{
          initiative_id: initiative_id,
          sub_goal_id: sg.id,
          reason: reason,
          impact: Atom.to_string(impact)
        })

        if impact == :failed do
          emit_event("plan_failed", %{
            initiative_id: initiative_id,
            reason: "critical path broken at #{sg.id}: #{reason}"
          })

          notify_plan_failed(
            initiative_id,
            updated_plan,
            "critical path broken at #{sg.id}: #{reason}"
          )
        end

        escalate_to_governance(
          initiative_id,
          updated_plan,
          "sub-goal '#{sg.id}' needs a person, not a job: #{routing.note}"
        )

        %{state | plans: Map.put(state.plans, initiative_id, updated_plan)}

      {:error, _} ->
        state
    end
  end

  defp bind_position_roles(payload, initiative_id, %SubGoal{id: sg_id}) do
    case Map.get(payload, "delegate_actor") do
      actor when is_binary(actor) and actor != "" ->
        case Crane.ActorRole.position_roles(
               Crane.ExpertiseDirectoryServer.actors_root(),
               actor,
               initiative_id,
               sg_id
             ) do
          [] -> payload
          names -> Map.put(payload, "roles", names)
        end

      _ ->
        payload
    end
  rescue
    e ->
      Crane.FailSoft.record("engine.bind_position_roles", e)
      payload
  end

  defp observe_plane_resolution(
         {:ok, %{plane: plane, binding: binding, specificity: spec}},
         initiative_id,
         sg,
         job_id
       ) do
    %{overlay: overlay, lineage: lineage, truncated: truncated} =
      Crane.PlaneResolver.effective_overlay(plane)

    role_stubs =
      if sg.actor_id, do: Crane.PlaneResolver.role_context(sg.actor_id, initiative_id), else: []

    emit_event("plane_overlay_resolved", %{
      mode: "observe",
      applied: false,
      job_id: job_id,
      initiative_id: initiative_id,
      sub_goal_id: sg.id,
      actor_id: sg.actor_id,
      plane_id: plane.id,
      matched_binding: binding,
      specificity: spec,
      lineage: lineage,
      lineage_truncated: truncated,
      would_apply: overlay,
      role_stubs: role_stubs
    })
  end

  defp observe_plane_resolution({:ambiguous, plane_ids}, initiative_id, sg, job_id) do
    emit_event("plane_resolution_ambiguous", %{
      mode: "observe",
      applied: false,
      job_id: job_id,
      initiative_id: initiative_id,
      sub_goal_id: sg.id,
      plane_ids: plane_ids
    })
  end

  defp observe_plane_resolution(:none, _initiative_id, _sg, _job_id), do: :ok

  defp escalate_to_governance(initiative_id, plan, reason) do
    subject = %{
      initiative_id: initiative_id,
      plan_id: plan.id,
      plan_status: Atom.to_string(plan.status),
      progress: Plan.progress(plan)
    }

    try do
      Crane.Auditor.Docket.note(%{
        orchestrator_escalation: true,
        principal: "orchestrator:engine",
        action: "escalate_human",
        initiative_id: initiative_id,
        plan_status: Atom.to_string(plan.status),
        reason: reason
      })
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end

    outcome =
      try do
        GovernanceLedger.propose(:escalate_human, subject, "orchestrator:engine",
          metadata: %{reason: reason}
        )
      rescue
        e -> {:error, {:raised, Exception.message(e)}}
      catch
        :exit, why -> {:error, {:exit, inspect(why, limit: 8)}}
      end

    case outcome do
      {:ok, _decision} ->
        Logger.warning("[orchestrator] escalating #{initiative_id}: #{reason}")

      other ->
        ledger_error = ledger_refusal(other)

        emit_event("escalation_requested", %{
          initiative_id: initiative_id,
          reason: reason,
          progress: Plan.progress(plan),
          ledger_error: ledger_error
        })

        Logger.warning(
          "[orchestrator] escalating #{initiative_id}: #{reason} " <>
            "(governance ledger did not take it: #{ledger_error}; escalation_requested row written)"
        )
    end
  end

  defp ledger_refusal({:error, why}) when is_atom(why), do: Atom.to_string(why)

  defp ledger_refusal({:error, {kind, detail}})
       when kind in [:raised, :exit] and is_binary(detail),
       do: "#{kind}: #{detail}"

  defp ledger_refusal(other), do: "unexpected reply: " <> inspect(other, limit: 8)

  defp notify_plan_failed(initiative_id, %Plan{} = plan, reason) do
    case PlanFailureNotice.post(plan, reason) do
      {:ok, item_id, how} ->
        emit_event("plan_failed_notice", %{
          initiative_id: initiative_id,
          plan_id: plan.id,
          board_item: item_id,
          posted: how == :created
        })

      {:error, why} ->
        Logger.warning(
          "[orchestrator] plan_failed notice for #{initiative_id} not posted: #{inspect(why, limit: 12)}"
        )

        emit_event("plan_failed_notice", %{
          initiative_id: initiative_id,
          plan_id: plan.id,
          board_item: nil,
          posted: false,
          error: inspect(why, limit: 12)
        })
    end
  end

  defp propose_self_use_governance(category, est_micro_usd, reason, why) do
    subject = %{
      category: category,
      est_micro_usd: est_micro_usd,
      reason: reason,
      why: Atom.to_string(why)
    }

    result =
      try do
        GovernanceLedger.propose(:resource_realloc, subject, "orchestrator:engine")
      rescue
        e -> {:error, {:governance_unreachable, e}}
      catch
        :exit, exit_reason -> {:error, {:governance_unreachable, exit_reason}}
      end

    case result do
      {:ok, decision} ->
        emit_event("self_use_governance_proposed", Map.put(subject, :decision_id, decision.id))

        Logger.warning(
          "[orchestrator] self-use draw needs governance (#{why}): proposed #{decision.id} " <>
            "for #{category} #{est_micro_usd} micro_usd (#{reason})"
        )

        {:ok, :governance_proposed, decision}

      {:error, {:governance_unreachable, _}} = err ->
        emit_event("self_use_governance_unavailable", subject)

        Logger.warning(
          "[orchestrator] self-use draw needs governance (#{why}) but the ledger is " <>
            "unreachable — logged only, not proposed: #{category} #{est_micro_usd} micro_usd (#{reason})"
        )

        err

      {:error, ledger_reason} ->
        emit_event(
          "self_use_governance_declined",
          Map.put(subject, :ledger_reason, ledger_reason)
        )

        Logger.warning(
          "[orchestrator] self-use governance proposal declined (#{inspect(ledger_reason)}): " <>
            "#{category} #{est_micro_usd} micro_usd (#{reason})"
        )

        {:error, ledger_reason}
    end
  end

  defp issue_grant(payload) do
    case CostLedger.record_grant(
           payload.category,
           payload.micro_usd,
           payload.beneficiary,
           payload.why
         ) do
      :ok ->
        emit_event("grant_issued", payload)

        Logger.info(
          "[orchestrator] grant issued: #{payload.micro_usd} micro_usd (#{payload.category}) " <>
            "to #{payload.beneficiary} for #{payload.initiative_id}, " <>
            "requested by #{payload.requested_by} (#{payload.why})"
        )

        Crane.Governance.GrantGuard.note_grant(payload)

        {:ok, :granted}

      {:error, :ledger_unreachable} = err ->
        emit_event("grant_record_failed", payload)

        Logger.warning(
          "[orchestrator] grant NOT issued — CostLedger unreachable, no durable record: " <>
            "#{payload.micro_usd} micro_usd to #{payload.beneficiary} (#{payload.why})"
        )

        err
    end
  end

  defp propose_grant_governance(payload, envelope_why) do
    subject = Map.put(payload, :envelope_why, Atom.to_string(envelope_why))

    result =
      try do
        GovernanceLedger.propose(:resource_realloc, subject, "orchestrator:engine")
      rescue
        e -> {:error, {:governance_unreachable, e}}
      catch
        :exit, exit_reason -> {:error, {:governance_unreachable, exit_reason}}
      end

    case result do
      {:ok, decision} ->
        emit_event("grant_governance_proposed", Map.put(subject, :decision_id, decision.id))

        Logger.warning(
          "[orchestrator] grant needs governance (#{envelope_why}): proposed #{decision.id} " <>
            "for #{payload.micro_usd} micro_usd to #{payload.beneficiary} (#{payload.why})"
        )

        {:ok, :governance_proposed, decision}

      {:error, {:governance_unreachable, _}} = err ->
        emit_event("grant_governance_unavailable", subject)

        Logger.warning(
          "[orchestrator] grant needs governance (#{envelope_why}) but the ledger is " <>
            "unreachable — logged only, not proposed: #{payload.micro_usd} micro_usd " <>
            "to #{payload.beneficiary} (#{payload.why})"
        )

        err

      {:error, ledger_reason} ->
        emit_event("grant_governance_declined", Map.put(subject, :ledger_reason, ledger_reason))

        Logger.warning(
          "[orchestrator] grant governance proposal declined (#{inspect(ledger_reason)}): " <>
            "#{payload.micro_usd} micro_usd to #{payload.beneficiary} (#{payload.why})"
        )

        {:error, ledger_reason}
    end
  end

  defp sweep_finished_jobs(state) do
    finished =
      state.job_to_plan
      |> Enum.filter(fn {job_id, _} ->
        case Crane.StepBudget.status(job_id) do
          {:error, :not_registered} -> true
          %{halted: true} -> true
          _ -> false
        end
      end)

    reader = ledger_reader(state)
    engine = self()

    Enum.reduce(finished, state, fn {job_id, _}, acc ->
      pending = Map.get(acc, :sweep_pending, MapSet.new())

      if MapSet.member?(pending, job_id) do
        acc
      else
        Task.start(fn ->
          outcome = PlanStore.job_outcome(job_id, reader)
          send(engine, {:sweep_outcome, job_id, outcome})
        end)

        Map.put(acc, :sweep_pending, MapSet.put(pending, job_id))
      end
    end)
  end

  defp apply_sweep_outcome(state, job_id, outcome) do
    state =
      Map.put(
        state,
        :sweep_pending,
        MapSet.delete(Map.get(state, :sweep_pending, MapSet.new()), job_id)
      )

    case Map.get(state.job_to_plan, job_id) do
      nil ->
        forget_sweep_lost(state, job_id)

      {initiative_id, sub_goal_id} ->
        case outcome do
          {:success, result} ->
            Logger.info("[orchestrator] sweep: job #{job_id} ended, stream says done")
            state = forget_sweep_lost(state, job_id)

            handle_sub_goal_outcome(
              state,
              initiative_id,
              sub_goal_id,
              job_id,
              :success,
              Map.put(result, :sweep_detected, true)
            )

          {:failure, result} ->
            Logger.info(
              "[orchestrator] sweep: job #{job_id} ended, stream says #{inspect(Map.get(result, :error))}"
            )

            state = forget_sweep_lost(state, job_id)

            handle_sub_goal_outcome(
              state,
              initiative_id,
              sub_goal_id,
              job_id,
              :failure,
              Map.put(result, :sweep_detected, true)
            )

          :lost ->
            seen = Map.get(Map.get(state, :sweep_lost, %{}), job_id, 0) + 1

            if seen >= @sweep_lost_ticks do
              Logger.warning(
                "[orchestrator] sweep: job #{job_id} ended with no terminal row on its stream after #{seen} ticks; failing the sub-goal"
              )

              state = forget_sweep_lost(state, job_id)

              handle_sub_goal_outcome(state, initiative_id, sub_goal_id, job_id, :failure, %{
                error:
                  "job #{job_id} ended (budget released) but its stream holds no terminal row after #{seen} sweep ticks",
                sweep_detected: true
              })
            else
              Logger.info(
                "[orchestrator] sweep: job #{job_id} ended, no terminal row yet (tick #{seen}/#{@sweep_lost_ticks})"
              )

              Map.put(state, :sweep_lost, Map.put(Map.get(state, :sweep_lost, %{}), job_id, seen))
            end
        end
    end
  end

  defp forget_sweep_lost(state, job_id),
    do: Map.put(state, :sweep_lost, Map.delete(Map.get(state, :sweep_lost, %{}), job_id))

  defp discover_gate(state, initiative_id, proposer_sub_goal_id, spec, job_id) do
    with {:plan, %Plan{} = plan} <- {:plan, Map.get(state.plans, initiative_id)},
         {:active, true} <- {:active, plan.status == :active},
         {:proposer, %SubGoal{status: :dispatched} = proposer_sg} <-
           {:proposer, Map.get(plan.sub_goals, proposer_sub_goal_id)},
         {:job, true} <- {:job, proposer_sg.job_id == job_id},
         {:spec, :ok} <- {:spec, validate_discover_spec(spec, plan, proposer_sg)},
         {:envelope, true} <- {:envelope, plan.discovery_count < max_discoveries(plan)} do
      {:ok, plan, proposer_sg}
    else
      {:plan, nil} ->
        {:error, :not_found}

      {:active, false} ->
        {:error, :plan_not_active}

      {:proposer, nil} ->
        {:error, :proposer_not_dispatched}

      {:proposer, %SubGoal{}} ->
        {:error, :proposer_not_dispatched}

      {:job, false} ->
        {:error, :job_mismatch}

      {:spec, {:error, reason}} ->
        {:error, reason}

      {:envelope, false} ->
        plan = Map.get(state.plans, initiative_id)

        escalate_to_governance(
          initiative_id,
          plan,
          "discovery envelope exhausted (#{plan.discovery_count}/#{max_discoveries(plan)}) — " <>
            "plan growing without converging, needs human direction"
        )

        {:error, :discovery_envelope_exhausted}
    end
  end

  defp effective_discover_mode(proposer_sg) do
    case Application.get_env(:crane, :discover_mode, :observe) do
      :auto ->
        actor_id = Map.get(proposer_sg, :actor_id)
        {status, version} = actor_maturity(actor_id)
        non_prototype = non_prototype?(status, version)

        {if(non_prototype, do: :enact, else: :observe),
         %{
           "gate" => "auto",
           "actor_id" => actor_id,
           "status" => status,
           "version" => version,
           "non_prototype" => non_prototype
         }}

      mode ->
        {mode, %{"gate" => to_string(mode)}}
    end
  end

  defp actor_maturity(actor_id) when is_binary(actor_id) and actor_id != "" do
    status =
      case Crane.ExpertiseDirectoryServer.get_soul(actor_id) do
        nil -> nil
        soul -> to_string(Map.get(soul, :status, "active"))
      end

    version = Crane.ExpertiseDirectoryServer.list_versions(actor_id).stable_version
    {status, to_string(version)}
  rescue
    _ -> {nil, nil}
  catch
    :exit, _ -> {nil, nil}
  end

  defp actor_maturity(_), do: {nil, nil}
  defp non_prototype?(nil, _version), do: false

  defp non_prototype?(status, version),
    do: status not in ["shadow", "spawning", "ossified"] and stable_version?(version)

  defp stable_version?(nil), do: true

  defp stable_version?(version) do
    case Integer.parse(to_string(version)) do
      {major, _rest} -> major >= 1
      :error -> true
    end
  end

  defp max_discoveries(%Plan{} = plan) do
    floor = Application.get_env(:crane, :discovery_floor, 3)
    factor = Application.get_env(:crane, :discovery_factor, 1.0)
    initial_count = max(map_size(plan.sub_goals) - plan.discovery_count, 1)
    max(floor, ceil(factor * initial_count))
  end

  defp validate_discover_spec(spec, plan, _proposer_sg) do
    cond do
      not is_binary(Map.get(spec, "goal")) or Map.get(spec, "goal") == "" ->
        {:error, :invalid_spec}

      not is_binary(Map.get(spec, "rationale")) or Map.get(spec, "rationale") == "" ->
        {:error, :invalid_spec}

      Map.has_key?(spec, "constraints") ->
        {:error, :invalid_spec}

      true ->
        deps = Map.get(spec, "depends_on", [])

        cond do
          not is_list(deps) ->
            {:error, :invalid_spec}

          Enum.any?(deps, &(not Map.has_key?(plan.sub_goals, &1))) ->
            {:error, :unknown_dependency}

          true ->
            :ok
        end
    end
  end

  defp emit_event(type, payload) do
    case Application.get_env(:crane, :orchestrator_event_observer) do
      pid when is_pid(pid) -> send(pid, {:orchestrator_event, type, payload})
      _ -> :ok
    end

    EventLog.append(@stream, type, payload)
  end
end
