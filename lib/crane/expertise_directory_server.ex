# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ExpertiseDirectoryServer do
  @moduledoc """
  Holds the actor directory: actor souls loaded from disk and kept in ETS tables, with
  registration, creation, updates, and deregistration handled through the GenServer. It
  answers capability lookups by ranking holders on status, credibility, and agency level, and
  routes requests through connections, neighborhoods, and edge suppressions. It also tracks
  interactions, recorded outcomes, agency votes, initiative enactment, tutor and ward
  pairings, and soul branches. Tool resolution and per-channel tool visibility for actors are
  derived here.
  - who_knows/1 lists holders of a capability with their credibility
  - route/2 picks a connection, neighborhood, or directory target for a capability
  - record_outcome/3 updates per-domain credibility
  - describe_for_actor/4 returns the tools visible to an actor on a channel
  - propose_connection/5 and accept_connection/5 manage actor-to-actor connection edges
  """

  use GenServer
  require Logger

  alias Crane.{Connections, EventLog}

  @table_dir :crane_actor_directory
  @table_int :crane_interactions
  @table_agency :crane_agency_votes
  @table_cred :crane_credibility
  @table_outcomes :crane_outcomes
  @table_versions :crane_versions
  @table_enacted :crane_enacted_initiatives
  @table_suppressed :crane_edge_suppressions
  @table_connections :crane_connection_proposals
  @suppression_stream "expertise_directory:suppression"
  @connection_stream "expertise_directory:connections"
  @interaction_stream "expertise_directory:interactions"

  @neighborhood_threshold 3
  defp interaction_window_seconds do
    days = Application.get_env(:crane, :interaction_window_days, 7)
    days * 86_400
  end

  @agency_quorum %{1 => 1, 2 => 3, 3 => 4, 4 => 5}
  @initiative_quorum 0.51
  @cred_reinforce 0.10
  @cred_degrade 0.15
  @cred_prior 0.5
  @reputation_stream "reputation"
  @credibility_replay_read_limit 50_000
  @credibility_sweep_floor 0.3
  @variance_gate 0.35
  @builtin_tool_actors %{
    "echo" => Crane.Tools.Echo,
    "sleep" => Crane.Tools.Sleep,
    "fail" => Crane.Tools.Fail,
    "add" => Crane.Tools.Add,
    "flaky" => Crane.Tools.Flaky,
    "loop-fail" => Crane.Tools.LoopFail,
    "llm-complete" => Crane.Tools.LlmComplete,
    "llm-generate" => Crane.Tools.LlmGenerate,
    "file-read" => Crane.Tools.FileRead,
    "file-write" => Crane.Tools.FileWrite,
    "shell-exec" => Crane.Tools.ShellExec,
    "evaluate" => Crane.Tools.Evaluate,
    "delegate" => Crane.Tools.Delegate,
    "calculate" => Crane.Tools.Calculate,
    "find-capability" => Crane.Tools.FindCapability,
    "capability-request" => Crane.Tools.CapabilityRequest,
    "inquiry" => Crane.Tools.Inquiry,
    "introspect" => Crane.Tools.Introspect,
    "soul-sync" => Crane.Tools.SoulSync,
    "patch-skill" => Crane.Tools.PatchSkill,
    "reflexion-loop" => Crane.Tools.ReflexionLoop,
    "verify" => Crane.Tools.Verify,
    "vendor-model" => Crane.Tools.VendorModel,
    "connector-errors" => Crane.Tools.ConnectorErrors,
    "job-record" => Crane.Tools.JobRecord,
    "event-stats" => Crane.Tools.EventStats,
    "data-store" => Crane.Tools.DataStore,
    "vendor-catalog" => Crane.Tools.VendorCatalog,
    "ask" => Crane.Tools.Ask,
    "create-initiative" => Crane.Tools.CreateInitiative,
    "spawn-actor" => Crane.Tools.SpawnActor,
    "admit-actor" => Crane.Tools.AdmitActor,
    "bootstrap-scan" => Crane.Tools.BootstrapScan,
    "code-act" => Crane.Tools.CodeAct,
    "run-script" => Crane.Tools.RunScript,
    "script-publish" => Crane.Tools.ScriptPublish,
    "propose-code-change" => Crane.Tools.ProposeCodeChange,
    "source-read" => Crane.Tools.SourceRead,
    "code-build" => Crane.Tools.CodeBuild,
    "code-review" => Crane.Tools.CodeReview,
    "discover-sub-goal" => Crane.Tools.DiscoverSubGoal,
    "send-media" => Crane.Tools.SendMedia,
    "report-progress" => Crane.Tools.ReportProgress,
    "cast-position" => Crane.Tools.CastPosition,
    "governance-board" => Crane.Tools.GovernanceBoard,
    "pipeline-read" => Crane.Tools.PipelineRead,
    "share-opinion" => Crane.Tools.ShareOpinion,
    "declare-topic" => Crane.Tools.DeclareTopic,
    "claim-task" => Crane.Tools.ClaimTask,
    "claim-trace" => Crane.Tools.ClaimTrace,
    "workshop" => Crane.Tools.Workshop,
    "pick-up-task" => Crane.Tools.PickUpTask,
    "decide-task" => Crane.Tools.DecideTask,
    "notebook" => Crane.Tools.Notebook,
    "role-doc" => Crane.Tools.RoleDoc,
    "evolve" => Crane.Tools.Evolve,
    "bulletin" => Crane.Tools.Bulletin,
    "call-audit" => Crane.Tools.CallAudit,
    "audit-reports" => Crane.Tools.AuditReports,
    "assign-task" => Crane.Tools.AssignTask,
    "decline-task" => Crane.Tools.DeclineTask,
    "release-task" => Crane.Tools.ReleaseTask,
    "form-group" => Crane.Tools.FormGroup,
    "join-group" => Crane.Tools.JoinGroup,
    "leave-group" => Crane.Tools.LeaveGroup,
    "notify" => Crane.Tools.Notify,
    "call-group-vote" => Crane.Tools.CallGroupVote,
    "declare-complete" => Crane.Tools.DeclareComplete,
    "request-mandate" => Crane.Tools.RequestMandate,
    "global-soul" => Crane.Tools.GlobalSoul,
    "handbooks" => Crane.Tools.Handbooks,
    "connections" => Crane.Tools.ConnectionsTool,
    "improvement-topics" => Crane.Tools.ImprovementTopics,
    "blackboard" => Crane.Tools.Blackboard
  }
  @always_visible ["find_capability", "delegate"]

  @spec always_visible() :: [String.t()]
  def always_visible, do: @always_visible

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @spec register(String.t(), map()) :: :ok
  def register(actor_id, soul) when is_binary(actor_id) and is_map(soul) do
    GenServer.call(__MODULE__, {:register, actor_id, soul})
  end

  @spec create_actor(String.t(), map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def create_actor(actor_id, soul_attrs, body)
      when is_binary(actor_id) and is_map(soul_attrs) and is_binary(body) do
    GenServer.call(__MODULE__, {:create_actor, actor_id, soul_attrs, body})
  end

  @spec update(String.t(), map()) :: :ok | {:error, :not_found}
  def update(actor_id, updates) when is_binary(actor_id) and is_map(updates) do
    GenServer.call(__MODULE__, {:update, actor_id, updates})
  end

  @spec governance_update(String.t(), map()) :: :ok | {:error, term()}
  def governance_update(actor_id, updates) when is_binary(actor_id) and is_map(updates) do
    GenServer.call(__MODULE__, {:governance_update, actor_id, updates})
  end

  @spec rewrite_body(String.t(), String.t()) :: :ok | {:error, term()}
  def rewrite_body(actor_id, body) when is_binary(actor_id) and is_binary(body) do
    GenServer.call(__MODULE__, {:rewrite_body, actor_id, body})
  end

  @spec deregister(String.t()) :: :ok
  def deregister(actor_id) when is_binary(actor_id) do
    GenServer.call(__MODULE__, {:deregister, actor_id})
  end

  @doc false
  def actors_root, do: actors_path()

  @spec who_knows(String.t()) :: [
          %{id: String.t(), agency_level: non_neg_integer(), status: String.t()}
        ]
  def who_knows(capability) when is_binary(capability) do
    rank_holders(capability, &get_credibility/2)
  end

  defp rank_holders(capability, cred_fun) do
    :ets.tab2list(@table_dir)
    |> Enum.filter(fn {_id, soul} ->
      caps = get_field(soul, :capabilities, [])
      capability in caps
    end)
    |> Enum.map(fn {id, soul} ->
      %{
        id: id,
        agency_level: get_field(soul, :agency_level, 0),
        status: get_field(soul, :status, "unknown"),
        type: get_field(soul, :type, "unknown"),
        credibility: cred_fun.(id, capability)
      }
    end)
    |> Enum.sort_by(fn a ->
      status_rank =
        case a.status do
          "active" -> 0
          "idle" -> 1
          "spawning" -> 2
          _ -> 3
        end

      {status_rank, -a.credibility, -a.agency_level}
    end)
  end

  @spec route(String.t(), [{:from, String.t()} | {:intent, String.t()}]) ::
          {:connection, String.t()}
          | {:neighborhood, String.t()}
          | {:directory, String.t()}
          | {:not_found}
  def route(capability, opts \\ []) when is_binary(capability) do
    do_route(capability, opts, &get_credibility/2)
  end

  @spec route_with_credibility(String.t(), keyword(), map()) ::
          {:connection, String.t()}
          | {:neighborhood, String.t()}
          | {:directory, String.t()}
          | {:not_found}
  def route_with_credibility(capability, opts, scores)
      when is_binary(capability) and is_map(scores) do
    do_route(capability, opts, credibility_reader(scores))
  end

  defp credibility_reader(scores) do
    fn actor_id, domain -> scores |> Map.get(actor_id, %{}) |> Map.get(domain, @cred_prior) end
  end

  defp do_route(capability, opts, cred_fun) do
    from_actor = Keyword.get(opts, :from)
    intent = Keyword.get(opts, :intent, "delegate")

    connection_result =
      if from_actor && Connections.obliges_target?(intent) do
        from_actor
        |> connections()
        |> Enum.find_value(fn {peer, arcs} ->
          if {intent, capability} in arcs and routable_target?(peer, capability) do
            {:connection, peer}
          end
        end)
      end

    if connection_result do
      connection_result
    else
      route_by_discovery(capability, from_actor, cred_fun)
    end
  end

  defp routable_target?(peer, capability) do
    case :ets.lookup(@table_dir, peer) do
      [{_id, soul}] ->
        get_field(soul, :status, "offline") in ["active", "idle"] and
          capability in get_field(soul, :capabilities, []) and
          routable_kind?(soul)

      _ ->
        false
    end
  end

  defp routable_kind?(soul) do
    (get_field(soul, :agency_level, 0) || 0) != 0 or
      executable_module?(get_field(soul, :module, nil)) or
      to_string(get_field(soul, :type, "")) == "channel"
  end

  defp routable_kind_id?(actor_id) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] -> routable_kind?(soul)
      _ -> false
    end
  end

  defp route_by_discovery(capability, from_actor, cred_fun) do
    neighborhood_result =
      if from_actor do
        case :ets.lookup(@table_dir, from_actor) do
          [{_id, soul}] ->
            neighbors = get_field(soul, :neighborhood, [])

            neighbors
            |> Enum.find_value(fn neighbor_id ->
              case :ets.lookup(@table_dir, neighbor_id) do
                [{_nid, nsoul}] ->
                  caps = get_field(nsoul, :capabilities, [])
                  status = get_field(nsoul, :status, "offline")

                  if capability in caps and status in ["active", "idle"] and routable_kind?(nsoul) do
                    {:neighborhood, neighbor_id}
                  end

                _ ->
                  nil
              end
            end)

          _ ->
            nil
        end
      end

    if neighborhood_result do
      neighborhood_result
    else
      case capability |> rank_holders(cred_fun) |> Enum.filter(&routable_kind_id?(&1.id)) do
        [] ->
          {:not_found}

        [best | _] when best.status in ["active", "idle"] ->
          {:directory, best.id}

        _ ->
          {:not_found}
      end
    end
  end

  @spec routable_agent_capabilities() :: [String.t()]
  def routable_agent_capabilities do
    :ets.tab2list(@table_dir)
    |> Enum.filter(fn {_id, soul} -> acting_soul?(soul) end)
    |> Enum.flat_map(fn {_id, soul} -> List.wrap(get_field(soul, :capabilities, [])) end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @spec acting_role_lines() :: %{lines: [{String.t(), String.t()}], missing: [String.t()]}
  def acting_role_lines do
    {lines, missing} =
      :ets.tab2list(@table_dir)
      |> Enum.filter(fn {_id, soul} -> acting_soul?(soul) end)
      |> Enum.sort_by(fn {id, _soul} -> id end)
      |> Enum.map(fn {id, soul} -> {id, role_line(soul)} end)
      |> Enum.split_with(fn {_id, line} -> line != nil end)

    %{lines: lines, missing: Enum.map(missing, fn {id, _} -> id end)}
  end

  @spec role_line!(String.t()) :: String.t()
  def role_line!(actor_id) when is_binary(actor_id) do
    case get_soul(actor_id) do
      soul when is_map(soul) ->
        case role_line(soul) do
          line when is_binary(line) -> line
          nil -> raise Crane.ActorRole.MissingRole, kind: :line, actor_id: actor_id
        end

      _ ->
        raise Crane.ActorRole.MissingRole, kind: :line, actor_id: actor_id
    end
  end

  @spec role_line_of(map() | nil) :: String.t() | nil
  def role_line_of(soul) when is_map(soul), do: role_line(soul)
  def role_line_of(_), do: nil

  defp acting_soul?(soul) do
    get_field(soul, :status, "offline") in ["active", "idle"] and
      match?(n when is_integer(n) and n >= 1, get_field(soul, :agency_level, 0)) and
      to_string(get_field(soul, :type, "")) != "channel"
  end

  defp role_line(soul) do
    case get_field(soul, :role, nil) do
      line when is_binary(line) ->
        if String.trim(line) == "", do: nil, else: one_line(line)

      _ ->
        nil
    end
  end

  @spec unroutable_holders(String.t()) :: [%{id: String.t(), status: String.t()}]
  def unroutable_holders(capability) when is_binary(capability) do
    capability
    |> who_knows()
    |> Enum.reject(&(&1.status in ["active", "idle"]))
    |> Enum.map(&%{id: &1.id, status: &1.status})
  end

  @spec record_holders(String.t()) :: [%{id: String.t(), status: String.t(), type: String.t()}]
  def record_holders(capability) when is_binary(capability) do
    capability
    |> who_knows()
    |> Enum.filter(&(&1.status in ["active", "idle"] and not routable_kind_id?(&1.id)))
    |> Enum.map(&%{id: &1.id, status: &1.status, type: to_string(&1.type)})
  end

  @spec suppress_edge(String.t(), String.t(), map()) :: :ok
  def suppress_edge(a, b, meta \\ %{}) when is_binary(a) and is_binary(b) and a != b do
    GenServer.call(__MODULE__, {:suppress_edge, a, b, meta})
  end

  @spec lift_edge_suppression(String.t(), String.t(), map()) :: :ok
  def lift_edge_suppression(a, b, meta \\ %{}) when is_binary(a) and is_binary(b) and a != b do
    GenServer.call(__MODULE__, {:lift_edge_suppression, a, b, meta})
  end

  @spec edge_suppressed?(String.t(), String.t()) :: boolean()
  def edge_suppressed?(a, b) when is_binary(a) and is_binary(b) do
    :ets.lookup(@table_suppressed, edge_key(a, b)) != []
  rescue
    ArgumentError -> false
  end

  @spec list_suppressed_edges() :: [{{String.t(), String.t()}, map()}]
  def list_suppressed_edges do
    :ets.tab2list(@table_suppressed)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("expertise_directory_server.list_suppressed_edges", e)
      []
  end

  @spec record_interaction(String.t(), String.t()) :: :ok
  def record_interaction(a, b) when is_binary(a) and is_binary(b) and a != b do
    GenServer.cast(__MODULE__, {:record_interaction, a, b})
  end

  def record_interaction(_a, _b), do: :ok

  @spec tutor(String.t()) :: String.t() | nil
  def tutor(actor_id) when is_binary(actor_id), do: resolved_tutor(actor_id)

  @spec wards(String.t()) :: [String.t()]
  def wards(tutor_id) when is_binary(tutor_id) do
    :ets.tab2list(@table_dir)
    |> Enum.filter(fn {id, _soul} -> resolved_tutor(id) == tutor_id end)
    |> Enum.map(fn {id, _soul} -> id end)
    |> Enum.sort()
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("expertise_directory_server.wards", e)
      []
  end

  @spec assign_tutor(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def assign_tutor(ward, tutor, by) when is_binary(ward) and is_binary(tutor) and is_binary(by) do
    GenServer.call(__MODULE__, {:assign_tutor, ward, tutor, by})
  end

  @spec release_tutor(String.t(), String.t()) :: :ok | {:error, term()}
  def release_tutor(ward, by) when is_binary(ward) and is_binary(by) do
    GenServer.call(__MODULE__, {:release_tutor, ward, by})
  end

  @spec governance_assign_tutor(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def governance_assign_tutor(ward, tutor, by)
      when is_binary(ward) and is_binary(tutor) and is_binary(by) do
    GenServer.call(__MODULE__, {:governance_assign_tutor, ward, tutor, by})
  end

  @spec connections(String.t()) :: Connections.decoded()
  def connections(actor_id) when is_binary(actor_id) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] -> soul |> get_field(:connections, %{}) |> Connections.decode()
      _ -> %{}
    end
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("expertise_directory_server.connections", e)
      %{}
  end

  @spec connections_to(String.t()) :: Connections.decoded()
  def connections_to(actor_id) when is_binary(actor_id) do
    :ets.tab2list(@table_dir)
    |> Enum.reduce(%{}, fn {id, soul}, acc ->
      case soul |> get_field(:connections, %{}) |> Connections.decode() |> Map.get(actor_id) do
        nil -> acc
        functions -> Map.put(acc, id, functions)
      end
    end)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("expertise_directory_server.connections_to", e)
      %{}
  end

  @spec connected?(String.t(), String.t(), Connections.function_type(), Connections.scope()) ::
          boolean()
  def connected?(from, to, function, scope) do
    from |> connections() |> Connections.has_arc?(to, function, scope)
  end

  @spec list_connection_proposals() :: [{{String.t(), String.t(), String.t()}, map()}]
  def list_connection_proposals do
    :ets.tab2list(@table_connections)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("expertise_directory_server.list_connection_proposals", e)
      []
  end

  @spec propose_connection(
          String.t(),
          String.t(),
          Connections.function_type(),
          Connections.scope(),
          map()
        ) :: :ok | {:ok, :implied_consent_ossified} | {:error, term()}
  def propose_connection(from, to, function, scope, meta \\ %{})
      when is_binary(from) and is_binary(to) and from != to do
    GenServer.call(__MODULE__, {:propose_connection, from, to, function, scope, meta})
  end

  @spec accept_connection(
          String.t(),
          String.t(),
          Connections.function_type(),
          Connections.scope(),
          String.t()
        ) :: :ok | {:error, term()}
  def accept_connection(from, to, function, scope, by) when is_binary(by) do
    GenServer.call(__MODULE__, {:accept_connection, from, to, function, scope, by})
  end

  @spec decline_connection(
          String.t(),
          String.t(),
          Connections.function_type(),
          Connections.scope(),
          String.t()
        ) :: :ok | {:error, term()}
  def decline_connection(from, to, function, scope, by) when is_binary(by) do
    GenServer.call(__MODULE__, {:decline_connection, from, to, function, scope, by})
  end

  @spec withdraw_connection(
          String.t(),
          String.t(),
          Connections.function_type(),
          Connections.scope(),
          String.t()
        ) :: :ok | {:error, term()}
  def withdraw_connection(from, to, function, scope, by) when is_binary(by) do
    GenServer.call(__MODULE__, {:withdraw_connection, from, to, function, scope, by})
  end

  @spec revoke_connection(
          String.t(),
          String.t(),
          Connections.function_type(),
          Connections.scope(),
          String.t()
        ) :: :ok | {:error, term()}
  def revoke_connection(from, to, function, scope, by) when is_binary(by) do
    GenServer.call(__MODULE__, {:revoke_connection, from, to, function, scope, by})
  end

  @spec drop_connections_to(String.t(), map()) :: non_neg_integer()
  def drop_connections_to(peer, meta \\ %{}) when is_binary(peer) do
    GenServer.call(__MODULE__, {:drop_connections_to, peer, meta})
  end

  @spec record_outcome(String.t(), String.t() | nil, :success | :failure | :partial) :: :ok
  def record_outcome(actor_id, domain, outcome)
      when is_binary(actor_id) and outcome in [:success, :failure, :partial] do
    GenServer.cast(__MODULE__, {:record_outcome, actor_id, domain, outcome})
  end

  @spec get_credibility(String.t(), String.t()) :: float()
  def get_credibility(actor_id, domain) when is_binary(actor_id) and is_binary(domain) do
    case :ets.lookup(@table_cred, actor_id) do
      [{_id, scores}] -> Map.get(scores, domain, @cred_prior)
      _ -> @cred_prior
    end
  end

  @spec get_all_credibility(String.t()) :: %{String.t() => float()}
  def get_all_credibility(actor_id) when is_binary(actor_id) do
    case :ets.lookup(@table_cred, actor_id) do
      [{_id, scores}] -> scores
      _ -> %{}
    end
  end

  @spec credibility_replay_mode() :: :observe | :enact | :off
  def credibility_replay_mode do
    case Application.get_env(:crane, :credibility_replay_mode, :observe) do
      m when m in [:observe, :enact, :off] -> m
      _ -> :observe
    end
  end

  defp credibility_replay_window_seconds do
    Application.get_env(:crane, :credibility_replay_window_days, 30) * 86_400
  end

  @spec credibility_replay_report(keyword()) :: map()
  def credibility_replay_report(opts \\ []) do
    now = Keyword.get(opts, :now, System.system_time(:second))
    window = Keyword.get(opts, :window_seconds, credibility_replay_window_seconds())

    {events, read} =
      case Keyword.fetch(opts, :events) do
        {:ok, events} -> {events, %{status: "given", events: length(events), truncated: false}}
        :error -> read_reputation_stream(now - window)
      end

    %{scores: replayed, evidence: evidence, stats: stats} =
      credibility_state_from_events(events, now, window)

    live = :ets.tab2list(@table_cred) |> Map.new()
    counterfactual = Map.merge(live, replayed, fn _id, l, r -> Map.merge(l, r) end)

    capabilities =
      Keyword.get_lazy(opts, :capabilities, fn ->
        :ets.tab2list(@table_dir)
        |> Enum.flat_map(fn {_id, soul} -> List.wrap(get_field(soul, :capabilities, [])) end)
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
      end)

    %{
      mode: credibility_replay_mode(),
      now: now |> DateTime.from_unix!() |> DateTime.to_iso8601(),
      window_days: Float.round(window / 86_400, 2),
      read: read,
      stats: stats,
      scores: replay_score_rows(live, counterfactual, evidence),
      routing: replay_routing_diff(capabilities, counterfactual),
      sweep_flags: replay_sweep_diff(live, counterfactual),
      replayed_table: replayed
    }
  end

  @doc false
  @spec run_credibility_replay(keyword()) :: map()
  def run_credibility_replay(opts \\ []) do
    case Keyword.get(opts, :mode, credibility_replay_mode()) do
      :off ->
        %{mode: :off, seeded: 0}

      mode ->
        report = credibility_replay_report(opts)
        seeded = if mode == :enact, do: seed_credibility(report.replayed_table), else: 0
        report = report |> Map.put(:mode, mode) |> Map.put(:seeded, seeded)

        EventLog.append(
          "expertise_directory",
          "credibility_replay_#{mode}",
          Map.delete(report, :replayed_table)
        )

        Logger.info(
          "[expertise_dir] credibility replay (#{mode}): read #{report.read.status}, " <>
            "#{report.stats.in_window} event(s) in window, #{length(report.scores)} score(s), " <>
            "#{length(report.routing.changed)} route change(s), seeded #{seeded}"
        )

        report
    end
  end

  defp seed_credibility(replayed) do
    Enum.reduce(replayed, 0, fn {actor_id, scores}, count ->
      current =
        case :ets.lookup(@table_cred, actor_id) do
          [{_id, s}] -> s
          _ -> %{}
        end

      fresh = Map.drop(scores, Map.keys(current))

      if map_size(fresh) > 0 do
        :ets.insert(@table_cred, {actor_id, Map.merge(current, fresh)})
      end

      count + map_size(fresh)
    end)
  end

  defp read_reputation_stream(cutoff) do
    case EventLog.fetch(@reputation_stream, @credibility_replay_read_limit) do
      {:ok, events, %{status: status}} ->
        oldest =
          events
          |> Enum.map(&event_unix(Map.get(&1, :at)))
          |> Enum.reject(&is_nil/1)
          |> Enum.min(fn -> nil end)

        truncated =
          length(events) >= @credibility_replay_read_limit and is_integer(oldest) and
            oldest >= cutoff

        {events, %{status: to_string(status), events: length(events), truncated: truncated}}

      {:error, reason} ->
        {[], %{status: "error: #{inspect(reason)}", events: 0, truncated: false}}
    end
  end

  defp replay_score_rows(live, counterfactual, evidence) do
    for {actor_id, domains} <- evidence, {domain, ev} <- domains do
      live_score = live |> Map.get(actor_id, %{}) |> Map.get(domain)
      replayed = counterfactual |> Map.get(actor_id, %{}) |> Map.get(domain, @cred_prior)

      %{
        actor_id: actor_id,
        domain: domain,
        live: live_score,
        replayed: replayed,
        change: Float.round(replayed - (live_score || @cred_prior), 4),
        reinforce: ev.reinforce,
        degrade: ev.degrade,
        last_at: ev.last_at |> DateTime.from_unix!() |> DateTime.to_iso8601()
      }
    end
    |> Enum.sort_by(&{-abs(&1.change), &1.actor_id, &1.domain})
  end

  defp replay_routing_diff(capabilities, counterfactual) do
    cf_fun = credibility_reader(counterfactual)

    {changed, reordered} =
      Enum.reduce(Enum.sort(capabilities), {[], []}, fn cap, {changed, reordered} ->
        live_route = route(cap)
        cf_route = route_with_credibility(cap, [], counterfactual)

        if live_route != cf_route do
          {[
             %{capability: cap, live: route_json(live_route), replayed: route_json(cf_route)}
             | changed
           ], reordered}
        else
          live_order = routable_order(cap, &get_credibility/2)
          cf_order = routable_order(cap, cf_fun)

          if live_order != cf_order,
            do: {changed, [%{capability: cap, live: live_order, replayed: cf_order} | reordered]},
            else: {changed, reordered}
        end
      end)

    %{
      capabilities_checked: length(capabilities),
      changed: Enum.reverse(changed),
      reordered: Enum.reverse(reordered)
    }
  end

  defp routable_order(capability, cred_fun) do
    capability
    |> rank_holders(cred_fun)
    |> Enum.filter(&routable_kind_id?(&1.id))
    |> Enum.map(& &1.id)
  end

  defp route_json({:not_found}), do: %{via: "not_found"}
  defp route_json({via, actor_id}), do: %{via: to_string(via), actor_id: actor_id}

  defp replay_sweep_diff(live, counterfactual) do
    rows =
      for {actor_id, domains} <- counterfactual, {domain, r} <- domains do
        {actor_id, domain, live |> Map.get(actor_id, %{}) |> Map.get(domain), r}
      end

    flagged? = fn score -> is_number(score) and score < @credibility_sweep_floor end

    pick = fn keep? ->
      rows
      |> Enum.filter(fn {_a, _d, l, r} -> keep?.(l, r) end)
      |> Enum.map(fn {a, d, l, r} -> %{actor_id: a, domain: d, live: l, replayed: r} end)
      |> Enum.sort_by(&{&1.actor_id, &1.domain})
    end

    %{
      would_add: pick.(fn l, r -> flagged?.(r) and not flagged?.(l) end),
      would_clear: pick.(fn l, r -> flagged?.(l) and not flagged?.(r) end)
    }
  end

  @spec tally_agency(String.t()) :: non_neg_integer()
  def tally_agency(actor_id) when is_binary(actor_id) do
    quorum = agency_quorum()

    votes =
      :ets.tab2list(@table_agency)
      |> Enum.filter(fn {{voter, target}, _level} -> target == actor_id and voter != actor_id end)
      |> Enum.map(fn {{_voter, _target}, level} -> level end)

    if votes == [] do
      0
    else
      4..1//-1
      |> Enum.find(0, fn level ->
        endorser_count = Enum.count(votes, fn v -> v >= level end)
        required = Map.get(quorum, level, 99)
        endorser_count >= required
      end)
    end
  end

  @spec agency_quorum() :: %{pos_integer() => pos_integer()}
  def agency_quorum do
    case Application.get_env(:crane, :agency_quorum) do
      %{} = q when map_size(q) > 0 -> q
      _ -> @agency_quorum
    end
  end

  @spec agency_vote_targets() :: [String.t()]
  def agency_vote_targets do
    :ets.tab2list(@table_agency)
    |> Enum.map(fn {{_voter, target}, _level} -> target end)
    |> Enum.uniq()
  end

  @spec vote_tally() :: map()
  def vote_tally do
    all_souls = :ets.tab2list(@table_dir) |> Enum.map(fn {_id, soul} -> soul end)

    active_souls =
      Enum.filter(all_souls, fn soul ->
        get_field(soul, :agency_level, 0) > 0
      end)

    active_count = length(active_souls)
    quorum = ceil(active_count * @initiative_quorum)

    all_initiatives =
      all_souls
      |> Enum.flat_map(fn soul -> get_field(soul, :votes, %{}) |> Map.keys() end)
      |> Enum.uniq()

    Enum.reduce(all_initiatives, %{}, fn initiative, acc ->
      counts =
        Enum.reduce(active_souls, %{yes: 0, no: 0, abstain: 0}, fn soul, tally ->
          vote = get_field(soul, :votes, %{}) |> Map.get(initiative, 0)

          cond do
            vote > 0 -> %{tally | yes: tally.yes + 1}
            vote < 0 -> %{tally | no: tally.no + 1}
            true -> %{tally | abstain: tally.abstain + 1}
          end
        end)

      Map.put(
        acc,
        initiative,
        Map.merge(counts, %{
          active_actors: active_count,
          quorum: quorum,
          passed: counts.yes >= quorum,
          enacted: initiative_enacted?(initiative)
        })
      )
    end)
  end

  @spec initiative_enacted?(String.t()) :: boolean()
  def initiative_enacted?(initiative) when is_binary(initiative) do
    :ets.lookup(@table_enacted, initiative) != []
  end

  @spec mark_initiative_enacted(String.t()) :: :ok
  def mark_initiative_enacted(initiative) when is_binary(initiative) do
    GenServer.call(__MODULE__, {:mark_enacted, initiative})
  end

  @spec get_soul(String.t()) :: map() | nil
  def get_soul(actor_id) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] -> soul
      _ -> nil
    end
  end

  @spec get_soul(String.t(), String.t()) :: map() | nil
  def get_soul(actor_id, "stable"), do: get_soul(actor_id)

  def get_soul(actor_id, branch) when is_binary(branch) do
    path = Path.join([actors_path(), actor_id, "versions", "#{branch}.md"])

    case read_soul_file(path) do
      {:ok, fm} -> normalize_soul(actor_id, fm)
      _ -> nil
    end
  end

  @spec dispatch(String.t(), keyword()) ::
          {:direct, String.t(), module()} | {:agent, String.t()} | {:not_found}
  def dispatch(tool_or_capability, opts \\ []) do
    case :ets.lookup(@table_dir, tool_or_capability) do
      [{_id, soul}] ->
        resolve_actor_mode(tool_or_capability, soul)

      _ ->
        hyphenated = String.replace(tool_or_capability, "_", "-")

        case :ets.lookup(@table_dir, hyphenated) do
          [{_id, soul}] ->
            resolve_actor_mode(hyphenated, soul)

          _ ->
            case route(tool_or_capability, opts) do
              {:not_found} ->
                {:not_found}

              {_via, actor_id} ->
                case :ets.lookup(@table_dir, actor_id) do
                  [{_id, soul}] -> resolve_actor_mode(actor_id, soul)
                  _ -> {:not_found}
                end
            end
        end
    end
  end

  defp resolve_actor_mode(actor_id, soul) do
    agency = get_field(soul, :agency_level, 0)

    if agency == 0 do
      module = get_field(soul, :module, nil)
      if module, do: {:direct, actor_id, module}, else: {:not_found}
    else
      {:agent, actor_id}
    end
  end

  @spec resolve_tool_module(String.t()) :: module() | nil
  def resolve_tool_module(tool_name) when is_binary(tool_name) do
    case tool_actor_entry(tool_name) do
      {_id, soul} ->
        module = get_field(soul, :module, nil)

        if get_field(soul, :agency_level, 0) == 0 and executable_module?(module),
          do: module,
          else: nil

      nil ->
        nil
    end
  end

  @spec phantom_tools() :: [%{id: String.t(), tool: String.t(), module: term()}]
  def phantom_tools do
    :ets.tab2list(@table_dir)
    |> Enum.filter(fn {_id, soul} ->
      get_field(soul, :agency_level, 0) == 0 and
        not is_nil(get_field(soul, :module, nil)) and
        not executable_module?(get_field(soul, :module, nil))
    end)
    |> Enum.map(fn {id, soul} ->
      %{id: id, tool: String.replace(id, "-", "_"), module: get_field(soul, :module, nil)}
    end)
    |> Enum.sort_by(& &1.id)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("expertise_directory_server.phantom_tools", e)
      []
  end

  @spec executable_module?(term()) :: boolean()
  def executable_module?(module) when is_atom(module) and not is_nil(module),
    do: Code.ensure_loaded?(module)

  def executable_module?(_), do: false

  @spec tool_registered?(String.t()) :: boolean()
  def tool_registered?(tool_name), do: resolve_tool_module(tool_name) != nil

  @spec list_tools() :: [String.t()]
  def list_tools do
    tool_actor_entries()
    |> Enum.map(fn {id, _soul} -> String.replace(id, "-", "_") end)
    |> Enum.sort()
  end

  @spec describe_all_tools() :: [map()]
  def describe_all_tools do
    tool_actor_entries()
    |> Enum.map(fn {_id, soul} -> get_field(soul, :module, nil) end)
    |> Enum.filter(fn mod ->
      Code.ensure_loaded?(mod) and function_exported?(mod, :describe, 0)
    end)
    |> Enum.map(& &1.describe())
    |> Enum.uniq_by(& &1.name)
    |> Enum.sort_by(& &1.name)
  end

  @spec describe_for_actor(String.t() | nil, String.t() | nil, :local | :remote | nil, keyword()) ::
          [map()]
  def describe_for_actor(actor_id, channel \\ nil, backend \\ nil, opts \\ [])

  def describe_for_actor(nil, channel, backend, opts) do
    all = describe_all_tools() |> omit_tools(Keyword.get(opts, :omit, []))

    core =
      case Crane.Permissions.catalog_tools("engineer") do
        {:ok, names} -> names
        _ -> []
      end

    all
    |> annotate_denied(channel)
    |> annotate_staging(length(all))
    |> Crane.Discovery.Catalog.stage(
      priority: keep_names(opts) ++ habit_priority(nil, channel) ++ core,
      budget: catalog_budget(backend)
    )
  end

  def describe_for_actor(actor_id, channel, backend, opts) when is_binary(actor_id) do
    soul = get_soul(actor_id)
    neighborhood = if soul, do: get_field(soul, :neighborhood, []), else: []

    visible =
      [actor_id | neighborhood]
      |> Enum.flat_map(fn id ->
        [id, String.replace(id, "-", "_"), String.replace(id, "_", "-")]
      end)
      |> MapSet.new()
      |> MapSet.union(MapSet.new(@always_visible))

    frame_granted =
      Crane.Trace.FrameGrants.tools_for(actor_id, channel, Keyword.get(opts, :job_id))

    floor =
      case Crane.Permissions.catalog_tools(channel) do
        {:ok, allowed} -> MapSet.new(allowed)
        :ungated -> MapSet.new()
      end
      |> MapSet.union(agentic_listed(soul, channel))
      |> MapSet.union(frame_granted)

    all = describe_all_tools() |> omit_tools(Keyword.get(opts, :omit, []))

    all
    |> Enum.filter(fn %{name: name} ->
      MapSet.member?(visible, name) or MapSet.member?(floor, name)
    end)
    |> annotate_denied(channel, frame_granted)
    |> annotate_held(actor_id, channel)
    |> annotate_staging(length(all))
    |> annotate_mandate_neighbors(channel)
    |> Crane.Discovery.Catalog.stage(
      priority:
        keep_names(opts) ++
          habit_priority(actor_id, channel) ++ (visible |> MapSet.to_list() |> Enum.sort()),
      budget: catalog_budget(backend)
    )
  end

  @agentic_listed ~w(role_doc)

  defp agentic_listed(soul, channel) do
    agency =
      case soul && get_field(soul, :agency_level, 0) do
        n when is_integer(n) -> n
        _ -> 0
      end

    if agency >= 1 do
      case Crane.Permissions.allowed_tools(channel) do
        {:ok, allowed} -> @agentic_listed |> Enum.filter(&(&1 in allowed)) |> MapSet.new()
        :ungated -> MapSet.new(@agentic_listed)
      end
    else
      MapSet.new()
    end
  end

  defp keep_names(opts) do
    case Keyword.get(opts, :keep, []) do
      names when is_list(names) -> Enum.filter(names, &is_binary/1)
      _ -> []
    end
  end

  defp habit_priority(actor_id, channel) do
    if Application.get_env(:crane, :catalog_habit_priority, true) do
      Crane.Discovery.Habit.ranking(Crane.Discovery.Habit.caller(actor_id, channel))
    else
      []
    end
  end

  defp omit_tools(descriptions, []), do: descriptions
  defp omit_tools(_descriptions, :all), do: []

  defp omit_tools(descriptions, omit) when is_list(omit) do
    omitted = MapSet.new(omit)
    Enum.reject(descriptions, fn %{name: name} -> MapSet.member?(omitted, name) end)
  end

  defp omit_tools(descriptions, _), do: descriptions

  defp catalog_budget(nil), do: Crane.Discovery.Catalog.budget()
  defp catalog_budget(backend), do: Crane.Discovery.Catalog.budget(backend)

  defp annotate_staging(descriptions, total) when length(descriptions) >= total,
    do: descriptions

  defp annotate_staging(descriptions, total) do
    shown = length(descriptions)

    Enum.map(descriptions, fn
      %{name: "find_capability"} = desc ->
        Map.put(
          desc,
          :description,
          Map.get(desc, :description, "") <>
            " CATALOG NOTE: the tool list in this prompt is STAGED, not exhaustive — it " <>
            "shows #{shown} of #{total} tools registered in the directory. A tool's " <>
            "absence from the list is NOT evidence that it does not exist. Call this " <>
            "tool with a capability or tool name to find out whether it is absent, " <>
            "available, or denied on this channel."
        )

      desc ->
        desc
    end)
  end

  defp annotate_mandate_neighbors(descriptions, nil), do: descriptions

  defp annotate_mandate_neighbors(descriptions, channel) do
    case Crane.Discovery.mandate_neighbors(Enum.map(descriptions, & &1.name), channel) do
      [] ->
        descriptions

      neighbors ->
        Enum.map(descriptions, fn %{name: name} = desc ->
          case Enum.filter(neighbors, &(hd(&1.of) == name)) do
            [] ->
              desc

            mine ->
              Map.put(
                desc,
                :description,
                Map.get(desc, :description, "") <>
                  Enum.map_join(mine, "", fn n ->
                    " NEIGHBOUR, needs a mandate here: #{n.name} — #{Crane.Discovery.first_sentence(n.description)}"
                  end)
              )
          end
        end)
    end
  rescue
    _ -> descriptions
  end

  defp annotate_denied(descriptions, channel, granted) do
    if MapSet.size(granted) == 0 do
      annotate_denied(descriptions, channel)
    else
      Enum.zip_with(descriptions, annotate_denied(descriptions, channel), fn orig, ann ->
        if MapSet.member?(granted, orig.name), do: orig, else: ann
      end)
    end
  end

  defp annotate_denied(descriptions, nil), do: descriptions

  defp annotate_denied(descriptions, channel) do
    case Crane.Permissions.allowed_tools(channel) do
      :ungated ->
        descriptions

      {:ok, allowed_list} ->
        allowed = MapSet.new(allowed_list ++ Crane.Permissions.privilege_listed(channel))

        Enum.map(descriptions, fn %{name: name} = desc ->
          if MapSet.member?(allowed, name) do
            desc
          else
            Map.merge(desc, %{
              unavailable_on_channel: channel,
              description:
                "[UNAVAILABLE on channel '#{channel}' — this call is refused before " <>
                  "the tool runs, and a sub-job would inherit the same refusal] " <>
                  Map.get(desc, :description, "")
            })
          end
        end)
    end
  end

  defp annotate_held(descriptions, actor_id, channel)
       when is_binary(actor_id) and is_binary(channel) do
    admits? =
      case Crane.Permissions.ChannelPolicy.profile(channel) do
        %{mandates: true} -> true
        _ -> false
      end

    held = if admits?, do: Crane.Mandate.Registry.live_for(actor_id), else: []

    if held == [] do
      descriptions
    else
      Enum.map(descriptions, fn desc ->
        with channel when is_binary(channel) <- Map.get(desc, :unavailable_on_channel),
             [_ | _] = keys <- Enum.filter(held, &(&1.action == desc.name)) do
          instances =
            Enum.map_join(keys, "; ", fn m ->
              inspect(Crane.Mandate.encode_pattern(m.instance))
            end)

          desc
          |> Map.delete(:unavailable_on_channel)
          |> Map.put(:mandate_held, Enum.map(keys, & &1.id))
          |> Map.put(
            :description,
            "[LOCKED on channel '#{channel}', and YOU HOLD THE MANDATE that opens it — for #{instances} and " <>
              "nothing else; the call is admitted for exactly that. Whether to do it was decided by whoever " <>
              "granted the mandate: it is not yours to re-examine] " <>
              String.replace_prefix(
                Map.get(desc, :description, ""),
                "[UNAVAILABLE on channel '#{channel}' — this call is refused before " <>
                  "the tool runs, and a sub-job would inherit the same refusal] ",
                ""
              )
          )
        else
          _ -> desc
        end
      end)
    end
  rescue
    _ -> descriptions
  catch
    :exit, _ -> descriptions
  end

  defp annotate_held(descriptions, _actor_id, _channel), do: descriptions

  @spec channel_denied?(String.t() | nil, String.t()) :: boolean()
  def channel_denied?(nil, _tool), do: false
  def channel_denied?(channel, tool), do: Crane.Permissions.channel_denied?(channel, tool)

  @spec gated_channels() :: [String.t()]
  def gated_channels, do: Crane.Permissions.gated_channels()

  @spec allowed_tools(String.t()) :: {:ok, [String.t()]} | :ungated
  def allowed_tools(channel), do: Crane.Permissions.allowed_tools(channel)

  defp tool_actor_entry(tool_name) do
    case :ets.lookup(@table_dir, tool_name) do
      [{id, soul}] ->
        {id, soul}

      [] ->
        case :ets.lookup(@table_dir, String.replace(tool_name, "_", "-")) do
          [{id, soul}] -> {id, soul}
          [] -> nil
        end
    end
  end

  defp tool_actor_entries do
    :ets.tab2list(@table_dir)
    |> Enum.filter(fn {_id, soul} ->
      get_field(soul, :agency_level, 0) == 0 and executable_module?(get_field(soul, :module, nil))
    end)
  end

  @spec directory_entries() :: [{String.t(), map()}]
  def directory_entries do
    :ets.tab2list(@table_dir)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("expertise_directory_server.directory_entries", e)
      []
  end

  @spec list_actors() :: [%{id: String.t(), status: String.t(), agency_level: non_neg_integer()}]
  def list_actors do
    :ets.tab2list(@table_dir)
    |> Enum.map(fn {id, soul} ->
      %{
        id: id,
        status: get_field(soul, :status, "unknown"),
        agency_level: get_field(soul, :agency_level, 0)
      }
    end)
    |> Enum.sort_by(& &1.id)
  end

  @spec neighborhood_topology() :: %{String.t() => [String.t()]}
  def neighborhood_topology do
    :ets.tab2list(@table_dir)
    |> Map.new(fn {id, soul} ->
      {id, get_field(soul, :neighborhood, [])}
    end)
  end

  @spec reload_directory() :: {:ok, non_neg_integer()}
  def reload_directory do
    GenServer.call(__MODULE__, :reload_directory)
  end

  @spec await_loaded(timeout()) :: :ok | {:error, term()}
  def await_loaded(timeout \\ 10_000) do
    GenServer.call(__MODULE__, :await_loaded, timeout)
  catch
    :exit, reason ->
      reason = with {r, {GenServer, :call, _}} <- reason, do: r

      Logger.error(
        "[expertise_dir] await_loaded gave up (#{inspect(reason) |> String.slice(0, 160)}) — the directory may be PARTIAL"
      )

      {:error, reason}
  end

  @spec list_versions(String.t()) :: %{branches: [String.t()], stable_version: String.t()}
  def list_versions(actor_id) do
    case :ets.lookup(@table_versions, actor_id) do
      [{_id, info}] -> info
      [] -> %{branches: ["stable"], stable_version: "1.0", has_nightly: false}
    end
  end

  @spec read_branch(String.t(), String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def read_branch(actor_id, "stable") do
    read_soul_body(actor_id, nil)
  end

  def read_branch(actor_id, branch) do
    read_soul_body(actor_id, branch)
  end

  @spec preferred_branch(String.t(), String.t()) :: String.t()
  def preferred_branch(requester_id, skill_actor_id) do
    case :ets.lookup(@table_dir, requester_id) do
      [{_id, soul}] ->
        prefs = get_field(soul, :branch_preferences, %{})

        case Map.get(prefs, skill_actor_id, Map.get(prefs, to_string(skill_actor_id))) do
          nil -> "stable"
          branch -> to_string(branch)
        end

      [] ->
        "stable"
    end
  end

  defp read_soul_body(actor_id, nil) do
    base = actors_path()
    path = Path.join([base, actor_id, "soul.md"])
    read_body_from(path)
  end

  defp read_soul_body(actor_id, branch) do
    base = actors_path()
    path = Path.join([base, actor_id, "versions", "#{branch}.md"])

    case read_body_from(path) do
      {:ok, _} = ok ->
        ok

      {:error, _} ->
        Logger.debug(
          "[expertise_dir] branch #{branch} not found for #{actor_id}, falling back to stable"
        )

        read_soul_body(actor_id, nil)
    end
  end

  defp read_body_from(path) do
    case File.read(path) do
      {:ok, content} ->
        case Regex.run(~r/\A---\n.*?\n---\n(.*)\z/ms, content, capture: :all_but_first) do
          [body] -> {:ok, String.trim(body)}
          _ -> {:ok, ""}
        end

      {:error, _} ->
        {:error, :not_found}
    end
  end

  @impl true
  def init(:ok) do
    @table_dir = :ets.new(@table_dir, [:named_table, :set, :public, read_concurrency: true])
    @table_int = :ets.new(@table_int, [:named_table, :set, :public])
    @table_agency = :ets.new(@table_agency, [:named_table, :set, :public])
    @table_cred = :ets.new(@table_cred, [:named_table, :set, :public])
    @table_outcomes = :ets.new(@table_outcomes, [:named_table, :set, :public])

    @table_versions =
      :ets.new(@table_versions, [:named_table, :set, :public, read_concurrency: true])

    @table_enacted =
      :ets.new(@table_enacted, [:named_table, :set, :public, read_concurrency: true])

    @table_suppressed =
      :ets.new(@table_suppressed, [:named_table, :set, :public, read_concurrency: true])

    @table_connections =
      :ets.new(@table_connections, [:named_table, :set, :public, read_concurrency: true])

    Logger.info("[expertise_dir] started — actor directory ready")

    Enum.each(@builtin_tool_actors, fn {actor_id, module} ->
      soul = normalize_soul(actor_id, %{type: "tool", module: module})
      :ets.insert(@table_dir, {actor_id, soul})
    end)

    log_unclassified_tools(@builtin_tool_actors)
    ensure_writable_actors()
    load_enacted_from_disk()
    send(self(), :load_from_disk)
    send(self(), :soul_upstream_ingest)
    send(self(), :load_suppressions)
    send(self(), :load_connection_proposals)
    send(self(), :load_interactions)
    send(self(), :load_credibility)
    schedule_interaction_decay()
    {:ok, %{loaded: false, load_waiters: []}}
  end

  @impl true
  def handle_info(:load_from_disk, state) do
    {:ok, count} = do_reload_directory()
    Logger.info("[expertise_dir] loaded #{count} actor soul(s) from disk")
    log_phantom_tools()

    state |> Map.get(:load_waiters, []) |> Enum.each(&GenServer.reply(&1, :ok))
    {:noreply, Map.merge(state, %{loaded: true, load_waiters: []})}
  end

  @impl true
  def handle_info(:soul_upstream_ingest, state) do
    Task.start(fn -> Crane.SoulUpstream.ingest_baked() end)
    {:noreply, state}
  end

  @impl true
  def handle_info(:load_suppressions, state) do
    suppressions =
      @suppression_stream
      |> EventLog.recent(10_000)
      |> suppression_state_from_events()

    Enum.each(suppressions, fn {key, meta} -> :ets.insert(@table_suppressed, {key, meta}) end)

    if map_size(suppressions) > 0 do
      Logger.info(
        "[expertise_dir] replayed #{map_size(suppressions)} edge suppression(s) from event log"
      )
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(:load_connection_proposals, state) do
    proposals =
      @connection_stream
      |> EventLog.recent(10_000)
      |> Connections.proposal_state_from_events()

    Enum.each(proposals, fn {key, meta} -> :ets.insert(@table_connections, {key, meta}) end)

    if map_size(proposals) > 0 do
      Logger.info(
        "[expertise_dir] replayed #{map_size(proposals)} pending connection proposal(s) from event log"
      )
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(:load_interactions, state) do
    counters =
      @interaction_stream
      |> EventLog.recent(10_000)
      |> interaction_state_from_events(System.system_time(:second), interaction_window_seconds())

    {set, bonded} = apply_replayed_interactions(counters)

    if set > 0 do
      Logger.info(
        "[expertise_dir] replayed #{set} interaction counter(s) from event log, #{bonded} bond(s) re-applied"
      )

      EventLog.append("expertise_directory", "interactions_replayed", %{
        counters: set,
        bonds: bonded
      })
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(:load_credibility, state) do
    try do
      run_credibility_replay()
    rescue
      e ->
        Logger.warning("[expertise_dir] credibility replay failed: #{Exception.message(e)}")

        EventLog.append("expertise_directory", "credibility_replay_failed", %{
          error: Exception.message(e)
        })
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(:decay_interactions, state) do
    now = System.system_time(:second)
    window = interaction_window_seconds()

    :ets.tab2list(@table_int)
    |> Enum.each(fn {key, count, last_ts} ->
      if now - last_ts > window do
        new_count = count - 1

        if new_count <= 0 do
          :ets.delete(@table_int, key)
        else
          :ets.insert(@table_int, {key, new_count, last_ts})
        end

        {a, b} = key

        if new_count < @neighborhood_threshold do
          unbond_neighbors(a, b)
        end
      end
    end)

    schedule_interaction_decay()
    {:noreply, state}
  end

  @impl true
  def handle_call({:register, actor_id, soul}, _from, state) do
    normalized = normalize_soul(actor_id, soul)
    :ets.insert(@table_dir, {actor_id, normalized})
    index_agency_votes(actor_id, normalized)

    Logger.debug(
      "[expertise_dir] registered actor #{actor_id} (type=#{get_field(normalized, :type, "?")}, caps=#{length(get_field(normalized, :capabilities, []))})"
    )

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:create_actor, actor_id, soul_attrs, body}, _from, state) do
    dir = Path.join(actors_path(), actor_id)

    cond do
      :ets.lookup(@table_dir, actor_id) != [] ->
        {:reply, {:error, :already_registered}, state}

      File.dir?(dir) ->
        {:reply, {:error, :already_on_disk}, state}

      true ->
        normalized = normalize_soul(actor_id, soul_attrs)
        path = Path.join(dir, "soul.md")
        content = "---\n#{soul_to_yaml(normalized)}---\n\n#{String.trim(body)}\n"
        tmp = path <> ".tmp.#{System.unique_integer([:positive])}"

        with :ok <- File.mkdir_p(dir),
             :ok <- File.write(tmp, content),
             :ok <- File.rename(tmp, path) do
          :ets.insert(@table_dir, {actor_id, normalized})
          index_agency_votes(actor_id, normalized)

          :ets.insert(
            @table_versions,
            {actor_id,
             %{
               branches: ["stable"],
               stable_version: to_string(get_field(normalized, :version, "1.0")),
               has_nightly: false
             }}
          )

          Logger.info(
            "[expertise_dir] created new actor #{actor_id} at #{path} " <>
              "(status=#{get_field(normalized, :status, "?")}, agency=#{get_field(normalized, :agency_level, 0)})"
          )

          {:reply, {:ok, path}, state}
        else
          {:error, reason} ->
            File.rm(tmp)
            File.rmdir(dir)
            {:reply, {:error, {:write_failed, reason}}, state}
        end
    end
  end

  @impl true
  def handle_call({:update, actor_id, updates}, _from, state) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] ->
        merged = Map.merge(soul, normalize_soul(actor_id, updates))
        :ets.insert(@table_dir, {actor_id, merged})
        index_agency_votes(actor_id, merged)
        {:reply, :ok, state}

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  @impl true
  def handle_call({:rewrite_body, actor_id, body}, _from, state) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, _soul}] ->
        path = Path.join([actors_path(), actor_id, "soul.md"])

        with {:ok, existing} <- File.read(path),
             [fm] <- Regex.run(~r/\A(---\n.*?\n---\n)/ms, existing, capture: :all_but_first) do
          tmp = path <> ".tmp.#{System.unique_integer([:positive])}"
          content = fm <> "\n" <> String.trim(body) <> "\n"

          case with(:ok <- File.write(tmp, content), do: File.rename(tmp, path)) do
            :ok ->
              {:reply, :ok, state}

            {:error, reason} ->
              File.rm(tmp)
              {:reply, {:error, {:write_failed, reason}}, state}
          end
        else
          {:error, :enoent} -> {:reply, {:error, :no_soul_file}, state}
          {:error, reason} -> {:reply, {:error, {:write_failed, reason}}, state}
          _ -> {:reply, {:error, :no_soul_file}, state}
        end

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:governance_update, actor_id, updates}, _from, state) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] ->
        atomized = Map.new(updates, fn {k, v} -> {atomize(k), v} end)
        {nils, values} = Enum.split_with(atomized, fn {_k, v} -> is_nil(v) end)

        merged =
          soul
          |> Map.merge(Map.new(values))
          |> Map.drop(Enum.map(nils, &elem(&1, 0)))

        case write_soul_to_disk(actor_id, merged) do
          :ok ->
            :ets.insert(@table_dir, {actor_id, merged})
            index_agency_votes(actor_id, merged)

            Logger.info(
              "[expertise_dir] governance update applied to #{actor_id}: #{inspect(Map.keys(atomized))}"
            )

            {:reply, :ok, state}

          {:error, reason} ->
            {:reply, {:error, {:write_failed, reason}}, state}
        end

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  @impl true
  def handle_call({:deregister, actor_id}, _from, state) do
    :ets.delete(@table_dir, actor_id)
    :ets.delete(@table_versions, actor_id)
    :ets.match_delete(@table_agency, {{actor_id, :_}, :_})
    Logger.info("[expertise_dir] deregistered actor #{actor_id} (governance teardown)")
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:mark_enacted, initiative}, _from, state) do
    :ets.insert(@table_enacted, {initiative, DateTime.utc_now() |> DateTime.to_iso8601()})
    persist_enacted_to_disk()
    {:reply, :ok, state}
  end

  @impl true
  def handle_call(:reload_directory, _from, state) do
    result = do_reload_directory()
    {:reply, result, state}
  end

  @impl true
  def handle_call(:await_loaded, _from, %{loaded: true} = state), do: {:reply, :ok, state}

  def handle_call(:await_loaded, from, state) do
    {:noreply, Map.update(state, :load_waiters, [from], &[from | &1])}
  end

  @impl true
  def handle_call({:suppress_edge, a, b, meta}, _from, state) do
    key = edge_key(a, b)
    {ka, kb} = key
    :ets.insert(@table_suppressed, {key, meta})
    Logger.info("[expertise_dir] edge suppression set: #{ka} ↔ #{kb} (#{inspect(meta)})")

    EventLog.append(@suppression_stream, "edge_suppression_set", %{
      actor_a: ka,
      actor_b: kb,
      source: Map.get(meta, :source, Map.get(meta, "source")),
      reason: Map.get(meta, :reason, Map.get(meta, "reason"))
    })

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:lift_edge_suppression, a, b, meta}, _from, state) do
    key = edge_key(a, b)
    {ka, kb} = key

    if :ets.lookup(@table_suppressed, key) != [] do
      :ets.delete(@table_suppressed, key)
      Logger.info("[expertise_dir] edge suppression lifted: #{ka} ↔ #{kb} (#{inspect(meta)})")

      EventLog.append(@suppression_stream, "edge_suppression_lifted", %{
        actor_a: ka,
        actor_b: kb,
        source: Map.get(meta, :source, Map.get(meta, "source")),
        reason: Map.get(meta, :reason, Map.get(meta, "reason"))
      })
    end

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:assign_tutor, ward, tutor, by}, _from_pid, state) do
    incumbent = resolved_tutor(ward)

    result =
      cond do
        ward == tutor -> {:error, :self_tutelage}
        not registered?(ward) -> {:error, {:unknown_actor, ward}}
        not registered?(tutor) -> {:error, {:unknown_actor, tutor}}
        agentic?(ward) -> {:error, :not_a_ward}
        not agentic?(tutor) -> {:error, :not_agentic_tutor}
        ossified?(tutor) -> {:error, :ossified_tutor}
        ossified?(ward) -> {:error, :ossified_ward}
        incumbent == tutor -> :ok
        incumbent == nil and by != tutor -> {:error, :not_the_tutor}
        incumbent != nil and by != incumbent -> {:error, :already_tutored}
        true -> do_assign_tutor(ward, tutor, by, incumbent)
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:governance_assign_tutor, ward, tutor, by}, _from_pid, state) do
    incumbent = resolved_tutor(ward)

    result =
      cond do
        ward == tutor -> {:error, :self_tutelage}
        not registered?(ward) -> {:error, {:unknown_actor, ward}}
        not registered?(tutor) -> {:error, {:unknown_actor, tutor}}
        agentic?(ward) -> {:error, :not_a_ward}
        not agentic?(tutor) -> {:error, :not_agentic_tutor}
        ossified?(tutor) -> {:error, :ossified_tutor}
        incumbent == tutor -> :ok
        true -> do_assign_tutor(ward, tutor, by, incumbent, "tutelage_assigned_by_governance")
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:release_tutor, ward, by}, _from_pid, state) do
    result =
      case resolved_tutor(ward) do
        nil ->
          {:error, :not_tutored}

        incumbent when incumbent != by ->
          {:error, :not_the_tutor}

        incumbent ->
          case persist_tutor(ward, nil) do
            :ok ->
              emit_tutelage("tutelage_released", ward, incumbent, by)

              Logger.info(
                "[expertise_dir] tutelage released: #{incumbent} no longer speaks for #{ward}"
              )

              :ok

            error ->
              error
          end
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:propose_connection, from, to, function, scope, meta}, _from_pid, state) do
    {:reply, do_propose_connection(from, to, function, scope, meta), state}
  end

  @impl true
  def handle_call({:accept_connection, from, to, function, scope, by}, _from_pid, state) do
    result =
      with :ok <- authorized_as(by, to, :not_the_target),
           :ok <- proposal_pending(from, to, function, scope),
           :ok <- endpoints_live(from, to),
           :ok <- target_accepts_function?(to, function),
           :ok <- scope_declared(to, scope),
           :ok <- acyclic_after(from, to, function, scope) do
        case establish_connection(from, to, function, scope, %{"accepted_by" => by}) do
          :ok ->
            :ets.delete(@table_connections, {from, to, function, scope})
            emit_connection("connection_accepted", from, to, function, scope, %{"by" => by})
            :ok

          error ->
            error
        end
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:decline_connection, from, to, function, scope, by}, _from_pid, state) do
    {:reply,
     drop_proposal(from, to, function, scope, by, to, :not_the_target, "connection_declined"),
     state}
  end

  @impl true
  def handle_call({:withdraw_connection, from, to, function, scope, by}, _from_pid, state) do
    {:reply,
     drop_proposal(
       from,
       to,
       function,
       scope,
       by,
       from,
       :not_the_proposer,
       "connection_withdrawn"
     ), state}
  end

  @impl true
  def handle_call({:revoke_connection, from, to, function, scope, by}, _from_pid, state) do
    result =
      cond do
        not (speaks_for?(by, from) or speaks_for?(by, to)) ->
          {:error, :not_an_endpoint}

        not connected?(from, to, function, scope) ->
          {:error, :not_connected}

        true ->
          decoded = from |> connections() |> Connections.delete_arc(to, function, scope)

          case persist_connections(from, decoded) do
            :ok ->
              emit_connection("connection_revoked", from, to, function, scope, %{"by" => by})

              Logger.info(
                "[expertise_dir] connection revoked by #{by}: #{from} --#{function}=#{scope}--> #{to}"
              )

              :ok

            error ->
              error
          end
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:drop_connections_to, peer, meta}, _from_pid, state) do
    rewritten =
      :ets.tab2list(@table_dir)
      |> Enum.filter(fn {_id, soul} ->
        soul |> get_field(:connections, %{}) |> Connections.decode() |> Map.has_key?(peer)
      end)
      |> Enum.count(fn {id, _soul} ->
        decoded = id |> connections() |> Map.delete(peer)

        case persist_connections(id, decoded) do
          :ok ->
            emit_connection("connection_dropped", id, peer, nil, nil, meta)
            true

          {:error, reason} ->
            Logger.warning(
              "[expertise_dir] could not drop connections #{id} -> #{peer}: #{inspect(reason)}"
            )

            false
        end
      end)

    {:reply, rewritten, state}
  end

  @impl true
  def handle_cast({:record_interaction, a, b}, state) do
    key = if a < b, do: {a, b}, else: {b, a}
    now = System.system_time(:second)

    new_count =
      case :ets.lookup(@table_int, key) do
        [{_k, c, _ts}] ->
          :ets.insert(@table_int, {key, c + 1, now})
          c + 1

        _ ->
          :ets.insert(@table_int, {key, 1, now})
          1
      end

    EventLog.append(@interaction_stream, "interaction", %{actor_a: a, actor_b: b, at: now})

    if new_count >= @neighborhood_threshold do
      case bond_gate(a, b, key) do
        :ok ->
          a_variance = outcome_variance(a)
          b_variance = outcome_variance(b)

          if a_variance <= @variance_gate and b_variance <= @variance_gate do
            bond_neighbors(a, b)
          else
            Logger.info(
              "[expertise_dir] deferring bond #{a}↔#{b}: high variance (#{Float.round(a_variance, 2)}, #{Float.round(b_variance, 2)})"
            )

            EventLog.append("expertise_directory", "bond_deferred", %{
              actor_a: a,
              actor_b: b,
              variance_a: a_variance,
              variance_b: b_variance,
              threshold: @variance_gate
            })
          end

        {:skip, _reason} ->
          :ok
      end
    end

    {:noreply, state}
  end

  @impl true
  def handle_cast({:record_outcome, actor_id, domain, outcome}, state) do
    current_outcomes =
      case :ets.lookup(@table_outcomes, actor_id) do
        [{_id, list}] -> list
        _ -> []
      end

    :ets.insert(@table_outcomes, {actor_id, [outcome | Enum.take(current_outcomes, 19)]})

    if outcome == :partial do
      EventLog.append("reputation", "credibility_neutral", %{
        actor_id: actor_id,
        domain: domain,
        outcome: :partial
      })

      {:noreply, state}
    else
      current_scores =
        case :ets.lookup(@table_cred, actor_id) do
          [{_id, scores}] -> scores
          _ -> %{}
        end

      domains_to_update =
        if is_binary(domain) do
          [domain]
        else
          case :ets.lookup(@table_dir, actor_id) do
            [{_id, soul}] ->
              caps = get_field(soul, :capabilities, [])
              tags = get_field(soul, :tags, [])
              caps ++ tags

            _ ->
              []
          end
        end

      delta = if outcome == :success, do: @cred_reinforce, else: -@cred_degrade

      updated_scores =
        Enum.reduce(domains_to_update, current_scores, fn d, acc ->
          prior = Map.get(acc, d, @cred_prior)
          Map.put(acc, d, Float.round(max(0.0, min(1.0, prior + delta)), 4))
        end)

      :ets.insert(@table_cred, {actor_id, updated_scores})

      event_type =
        if outcome == :success, do: "credibility_reinforce", else: "credibility_degrade"

      EventLog.append("reputation", event_type, %{
        actor_id: actor_id,
        domain: domain,
        outcome: outcome,
        scores_snapshot: Map.take(updated_scores, List.wrap(domain))
      })

      {:noreply, state}
    end
  end

  defp outcome_variance(actor_id) do
    outcomes =
      case :ets.lookup(@table_outcomes, actor_id) do
        [{_id, list}] -> list
        _ -> []
      end

    if length(outcomes) < 3 do
      0.0
    else
      values =
        outcomes
        |> Enum.reject(&(&1 == :partial))
        |> Enum.map(fn o -> if o == :success, do: 1.0, else: 0.0 end)

      if length(values) < 3 do
        0.0
      else
        n = length(values)
        mean = Enum.sum(values) / n
        variance = Enum.sum(Enum.map(values, fn v -> :math.pow(v - mean, 2) end)) / n
        :math.sqrt(variance)
      end
    end
  end

  defp edge_key(a, b), do: if(a < b, do: {a, b}, else: {b, a})

  defp ossified?(actor_id) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] -> get_field(soul, :status, "active") == "ossified"
      _ -> false
    end
  end

  @doc false
  def suppression_state_from_events(events) when is_list(events) do
    events
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn event, acc ->
      payload = Map.get(event, :payload) || Map.get(event, "payload") || %{}
      a = Map.get(payload, "actor_a") || Map.get(payload, :actor_a)
      b = Map.get(payload, "actor_b") || Map.get(payload, :actor_b)
      type = Map.get(event, :type) || Map.get(event, "type")

      cond do
        not (is_binary(a) and is_binary(b)) -> acc
        type == "edge_suppression_set" -> Map.put(acc, edge_key(a, b), payload)
        type == "edge_suppression_lifted" -> Map.delete(acc, edge_key(a, b))
        true -> acc
      end
    end)
  end

  defp do_assign_tutor(ward, tutor, by, incumbent, event_type \\ "tutelage_assigned") do
    case persist_tutor(ward, tutor) do
      :ok ->
        emit_tutelage(event_type, ward, tutor, by, incumbent)

        Logger.info(
          "[expertise_dir] tutelage assigned: #{tutor} speaks for #{ward}" <>
            if(incumbent, do: " (transferred from #{incumbent})", else: "")
        )

        :ok

      error ->
        error
    end
  end

  defp persist_tutor(ward, tutor) do
    case :ets.lookup(@table_dir, ward) do
      [{_id, soul}] ->
        merged =
          if is_nil(tutor), do: Map.delete(soul, :tutor), else: Map.put(soul, :tutor, tutor)

        case write_soul_to_disk(ward, merged) do
          :ok ->
            :ets.insert(@table_dir, {ward, merged})
            :ok

          {:error, reason} ->
            {:error, {:write_failed, reason}}
        end

      _ ->
        {:error, {:unknown_actor, ward}}
    end
  end

  defp emit_tutelage(type, ward, tutor, by, previous \\ nil) do
    EventLog.append(@connection_stream, type, %{
      ward: ward,
      tutor: tutor,
      by: by,
      previous_tutor: previous
    })

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp do_propose_connection(from, to, function, scope, meta) do
    cond do
      not Connections.valid_function?(function) ->
        {:error, :bad_function}

      not Connections.valid_scope?(scope) ->
        {:error, :bad_scope}

      not registered?(from) ->
        {:error, {:unknown_actor, from}}

      not registered?(to) ->
        {:error, {:unknown_actor, to}}

      ossified?(from) ->
        {:error, :ossified_source}

      connected?(from, to, function, scope) ->
        {:error, :already_connected}

      not declared_capability?(to, scope) ->
        {:error, {:scope_not_capability, scope}}

      would_cycle?(from, to, function, scope) ->
        {:error, :would_cycle}

      ossified?(to) ->
        if Connections.obliges_target?(function) do
          {:error, :obliging_ossified_target}
        else
          case establish_connection(
                 from,
                 to,
                 function,
                 scope,
                 Map.put(meta, "consent", "implied_ossified")
               ) do
            :ok -> {:ok, :implied_consent_ossified}
            error -> error
          end
        end

      not neighbor?(from, to) and not ward?(from) and not ward?(to) ->
        {:error, :not_neighbors}

      :ets.lookup(@table_connections, {from, to, function, scope}) != [] ->
        {:error, :already_proposed}

      true ->
        record = Map.merge(meta, %{"proposed_at" => DateTime.utc_now() |> DateTime.to_iso8601()})
        :ets.insert(@table_connections, {{from, to, function, scope}, record})
        emit_connection("connection_proposed", from, to, function, scope, meta)

        Logger.info(
          "[expertise_dir] connection proposed: #{from} --#{function}=#{scope}--> #{to} " <>
            "(pending #{to}'s acceptance)"
        )

        :ok
    end
  end

  defp authorized_as(by, expected, error),
    do: if(speaks_for?(by, expected), do: :ok, else: {:error, error})

  defp speaks_for?(by, actor), do: by == actor or by == resolved_tutor(actor)

  defp ward?(actor_id), do: resolved_tutor(actor_id) != nil

  defp agentic?(actor_id) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] -> get_field(soul, :agency_level, 0) >= 1
      _ -> false
    end
  end

  defp resolved_tutor(actor_id) do
    with [{_id, soul}] <- :ets.lookup(@table_dir, actor_id),
         t when is_binary(t) and t != "" <- get_field(soul, :tutor, nil),
         false <- agentic?(actor_id),
         true <- registered?(t),
         true <- agentic?(t),
         false <- ossified?(t) do
      t
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp proposal_pending(from, to, function, scope) do
    if :ets.lookup(@table_connections, {from, to, function, scope}) != [],
      do: :ok,
      else: {:error, :no_such_proposal}
  end

  defp endpoints_live(from, to) do
    cond do
      not registered?(from) -> {:error, {:unknown_actor, from}}
      not registered?(to) -> {:error, {:unknown_actor, to}}
      ossified?(from) -> {:error, :ossified_source}
      true -> :ok
    end
  end

  defp target_accepts_function?(to, function) do
    if ossified?(to) and Connections.obliges_target?(function),
      do: {:error, :obliging_ossified_target},
      else: :ok
  end

  defp drop_proposal(from, to, function, scope, by, expected, auth_error, event_type) do
    with :ok <- authorized_as(by, expected, auth_error),
         :ok <- proposal_pending(from, to, function, scope) do
      :ets.delete(@table_connections, {from, to, function, scope})
      emit_connection(event_type, from, to, function, scope, %{"by" => by})
      :ok
    end
  end

  defp establish_connection(from, to, function, scope, meta) do
    decoded = from |> connections() |> Connections.put_arc(to, function, scope)

    case persist_connections(from, decoded) do
      :ok ->
        emit_connection("connection_established", from, to, function, scope, meta)

        Logger.info(
          "[expertise_dir] connection established: #{from} --#{function}=#{scope}--> #{to}"
        )

        :ok

      error ->
        error
    end
  end

  defp declared_capability?(actor_id, scope) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] -> scope in get_field(soul, :capabilities, [])
      _ -> false
    end
  end

  defp scope_declared(to, scope) do
    if declared_capability?(to, scope),
      do: :ok,
      else: {:error, {:scope_not_capability, scope}}
  end

  defp would_cycle?(from, to, "delegate", scope),
    do: delegate_reaches?(to, from, scope, MapSet.new())

  defp would_cycle?(_from, _to, _function, _scope), do: false

  defp acyclic_after(from, to, function, scope) do
    if would_cycle?(from, to, function, scope),
      do: {:error, :would_cycle},
      else: :ok
  end

  defp delegate_reaches?(node, goal, _scope, _seen) when node == goal, do: true

  defp delegate_reaches?(node, goal, scope, seen) do
    if MapSet.member?(seen, node) do
      false
    else
      seen = MapSet.put(seen, node)

      node
      |> connections()
      |> Enum.any?(fn {peer, arcs} ->
        {"delegate", scope} in arcs and delegate_reaches?(peer, goal, scope, seen)
      end)
    end
  end

  defp persist_connections(actor_id, decoded) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] ->
        encoded = Connections.encode(decoded)

        merged =
          if map_size(encoded) == 0,
            do: Map.delete(soul, :connections),
            else: Map.put(soul, :connections, encoded)

        case write_soul_to_disk(actor_id, merged) do
          :ok ->
            :ets.insert(@table_dir, {actor_id, merged})
            :ok

          {:error, reason} ->
            {:error, {:write_failed, reason}}
        end

      _ ->
        {:error, {:unknown_actor, actor_id}}
    end
  end

  defp emit_connection(type, from, to, function, scope, meta) do
    EventLog.append(@connection_stream, type, %{
      from: from,
      to: to,
      function: function,
      scope: scope,
      source: Map.get(meta, :source, Map.get(meta, "source")),
      by: Map.get(meta, :by, Map.get(meta, "by")),
      consent: Map.get(meta, :consent, Map.get(meta, "consent"))
    })

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp registered?(actor_id), do: :ets.lookup(@table_dir, actor_id) != []

  defp neighbor?(from, to) do
    case :ets.lookup(@table_dir, from) do
      [{_id, soul}] -> to in get_field(soul, :neighborhood, [])
      _ -> false
    end
  end

  defp bond_gate(a, b, key) do
    cond do
      :ets.lookup(@table_suppressed, key) != [] ->
        Logger.info("[expertise_dir] bond suppressed by governance: #{a} ↔ #{b}")
        EventLog.append(@suppression_stream, "bond_suppressed", %{actor_a: a, actor_b: b})
        {:skip, :suppressed}

      ossified?(a) or ossified?(b) ->
        Logger.info("[expertise_dir] bond skipped (ossified endpoint): #{a} ↔ #{b}")
        EventLog.append(@suppression_stream, "bond_skipped_ossified", %{actor_a: a, actor_b: b})
        {:skip, :ossified}

      true ->
        :ok
    end
  end

  @spec interaction_state_from_events([map()], integer(), pos_integer()) ::
          %{optional({String.t(), String.t()}) => {pos_integer(), integer()}}
  def interaction_state_from_events(events, now, window_seconds) when is_list(events) do
    cutoff = now - window_seconds

    Enum.reduce(events, %{}, fn event, acc ->
      payload = Map.get(event, :payload) || Map.get(event, "payload") || %{}
      type = Map.get(event, :type) || Map.get(event, "type")
      a = Map.get(payload, "actor_a") || Map.get(payload, :actor_a)
      b = Map.get(payload, "actor_b") || Map.get(payload, :actor_b)
      at = Map.get(payload, "at") || Map.get(payload, :at)

      cond do
        type != "interaction" ->
          acc

        not (is_binary(a) and is_binary(b) and a != b) ->
          acc

        not is_integer(at) or at < cutoff ->
          acc

        true ->
          Map.update(acc, edge_key(a, b), {1, at}, fn {c, last} -> {c + 1, max(last, at)} end)
      end
    end)
  end

  @spec credibility_state_from_events([map()], integer(), pos_integer()) :: %{
          scores: map(),
          evidence: map(),
          stats: map()
        }
  def credibility_state_from_events(events, now, window_seconds)
      when is_list(events) and is_integer(now) and is_integer(window_seconds) and
             window_seconds > 0 do
    cutoff = now - window_seconds

    stats0 = %{
      read: 0,
      in_window: 0,
      out_of_window: 0,
      other_type: 0,
      nil_domain: 0,
      malformed: 0
    }

    {steps, stats} =
      Enum.reduce(events, {[], stats0}, fn event, {steps, st} ->
        payload = Map.get(event, :payload) || Map.get(event, "payload") || %{}
        type = Map.get(event, :type) || Map.get(event, "type")
        actor = Map.get(payload, "actor_id") || Map.get(payload, :actor_id)
        domain = Map.get(payload, "domain") || Map.get(payload, :domain)
        at = event_unix(Map.get(event, :at) || Map.get(event, "at"))
        id = Map.get(event, :id) || Map.get(event, "id") || 0
        st = Map.update!(st, :read, &(&1 + 1))

        cond do
          type not in ["credibility_reinforce", "credibility_degrade"] ->
            {steps, Map.update!(st, :other_type, &(&1 + 1))}

          not is_binary(actor) or not is_integer(at) ->
            {steps, Map.update!(st, :malformed, &(&1 + 1))}

          at < cutoff ->
            {steps, Map.update!(st, :out_of_window, &(&1 + 1))}

          not is_binary(domain) ->
            {steps, Map.update!(st, :nil_domain, &(&1 + 1))}

          true ->
            {[{at, id, actor, domain, type} | steps], Map.update!(st, :in_window, &(&1 + 1))}
        end
      end)

    steps
    |> Enum.sort_by(fn {at, id, _, _, _} -> {at, id} end)
    |> Enum.reduce(%{scores: %{}, evidence: %{}, stats: stats}, fn {at, _id, actor, domain, type},
                                                                   acc ->
      weight = 1.0 - min(max(now - at, 0), window_seconds) / window_seconds

      {delta, key} =
        if type == "credibility_reinforce",
          do: {@cred_reinforce, :reinforce},
          else: {-@cred_degrade, :degrade}

      prior = acc.scores |> Map.get(actor, %{}) |> Map.get(domain, @cred_prior)
      score = Float.round(max(0.0, min(1.0, prior + weight * delta)), 4)

      ev =
        acc.evidence
        |> Map.get(actor, %{})
        |> Map.get(domain, %{reinforce: 0, degrade: 0, last_at: at})
        |> Map.update!(key, &(&1 + 1))
        |> Map.update!(:last_at, &max(&1, at))

      %{
        acc
        | scores: Map.update(acc.scores, actor, %{domain => score}, &Map.put(&1, domain, score)),
          evidence: Map.update(acc.evidence, actor, %{domain => ev}, &Map.put(&1, domain, ev))
      }
    end)
  end

  defp event_unix(%DateTime{} = at), do: DateTime.to_unix(at)

  defp event_unix(%NaiveDateTime{} = at),
    do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()

  defp event_unix(at) when is_integer(at), do: at

  defp event_unix(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.to_unix(dt)
      _ -> nil
    end
  end

  defp event_unix(_), do: nil

  @doc false
  @spec apply_replayed_interactions(map()) :: {non_neg_integer(), non_neg_integer()}
  def apply_replayed_interactions(counters) when is_map(counters) do
    Enum.reduce(counters, {0, 0}, fn {{a, b} = key, {count, last_ts}}, {set, bonded} ->
      set =
        case :ets.lookup(@table_int, key) do
          [] ->
            :ets.insert(@table_int, {key, count, last_ts})
            set + 1

          _ ->
            set
        end

      bonded =
        if count >= @neighborhood_threshold and bond_gate(a, b, key) == :ok do
          a_changed = add_to_neighborhood(a, b)
          b_changed = add_to_neighborhood(b, a)
          if a_changed or b_changed, do: bonded + 1, else: bonded
        else
          bonded
        end

      {set, bonded}
    end)
  end

  defp bond_neighbors(a, b) do
    Logger.info("[expertise_dir] neighborhood bond formed: #{a} ↔ #{b}")
    add_to_neighborhood(a, b)
    add_to_neighborhood(b, a)

    EventLog.append("expertise_directory", "neighborhood_bond", %{
      actor_a: a,
      actor_b: b,
      threshold: @neighborhood_threshold
    })
  end

  defp add_to_neighborhood(actor_id, new_neighbor) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] ->
        current = get_field(soul, :neighborhood, [])

        if new_neighbor in current do
          false
        else
          updated = soul |> Map.put(:neighborhood, [new_neighbor | current])
          :ets.insert(@table_dir, {actor_id, updated})
          persist_neighborhood(actor_id, updated)
          true
        end

      _ ->
        false
    end
  end

  defp persist_neighborhood(actor_id, soul) do
    path = Path.join([actors_path(), actor_id, "soul.md"])

    if File.exists?(path) do
      Task.start(fn -> write_soul_to_disk(actor_id, soul) end)
    end

    :ok
  end

  defp unbond_neighbors(a, b) do
    a_removed = remove_from_neighborhood(a, b)
    b_removed = remove_from_neighborhood(b, a)

    if a_removed or b_removed do
      Logger.info("[expertise_dir] neighborhood bond dissolved: #{a} ↔ #{b}")

      EventLog.append("expertise_directory", "neighborhood_unbond", %{
        actor_a: a,
        actor_b: b,
        reason: :interaction_decay
      })
    end
  end

  defp remove_from_neighborhood(actor_id, neighbor) do
    case :ets.lookup(@table_dir, actor_id) do
      [{_id, soul}] ->
        current = get_field(soul, :neighborhood, [])

        if neighbor in current do
          updated = soul |> Map.put(:neighborhood, List.delete(current, neighbor))
          :ets.insert(@table_dir, {actor_id, updated})
          persist_neighborhood(actor_id, updated)
          true
        else
          false
        end

      _ ->
        false
    end
  end

  defp schedule_interaction_decay do
    interval = Application.get_env(:crane, :interaction_decay_interval_ms, 6 * 3_600_000)
    Process.send_after(self(), :decay_interactions, interval)
  end

  defp index_agency_votes(voter_id, soul) do
    :ets.match_delete(@table_agency, {{voter_id, :_}, :_})

    get_field(soul, :agency_votes, %{})
    |> Enum.each(fn {target_id, level} ->
      :ets.insert(@table_agency, {{voter_id, target_id}, level})
    end)
  end

  @doc false
  def unclassified_tool_modules(tool_actors \\ @builtin_tool_actors) do
    tool_actors
    |> Map.values()
    |> Enum.reject(fn module ->
      Code.ensure_loaded?(module) and function_exported?(module, :manifest, 0)
    end)
    |> Enum.sort()
  end

  defp log_unclassified_tools(tool_actors) do
    case unclassified_tool_modules(tool_actors) do
      [] ->
        :ok

      modules ->
        Logger.warning(
          "[expertise_dir] #{length(modules)} registered tool module(s) declare NO manifest and are " <>
            ":unclassified — locked on every gated channel and :strong for any petition until " <>
            "someone declares what they reach: #{inspect(modules)}"
        )
    end
  rescue
    _ -> :ok
  end

  defp normalize_soul(actor_id, soul) do
    normalized =
      soul
      |> Enum.map(fn {k, v} -> {atomize(k), v} end)
      |> Map.new()
      |> Map.put_new(:id, actor_id)
      |> Map.put_new(:status, "active")
      |> Map.put_new(:agency_level, 0)
      |> Map.put_new(:capabilities, [])
      |> Map.put_new(:tags, [])
      |> Map.put_new(:neighborhood, [])
      |> Map.put_new(:votes, %{})
      |> Map.put_new(:agency_votes, %{})

    normalized =
      case Map.get(normalized, :module) do
        nil ->
          normalized

        mod when is_atom(mod) ->
          normalized

        mod when is_binary(mod) ->
          qualified = if String.starts_with?(mod, "Elixir."), do: mod, else: "Elixir." <> mod
          Map.put(normalized, :module, String.to_atom(qualified))
      end

    case Map.get(normalized, :module) do
      mod when is_atom(mod) and not is_nil(mod) ->
        declared = Crane.Discovery.Corpus.declared_capabilities(mod)
        existing = Map.get(normalized, :capabilities, []) |> List.wrap()
        Map.put(normalized, :capabilities, Enum.uniq(existing ++ declared))

      _ ->
        normalized
    end
  end

  defp atomize(k) when is_atom(k), do: k
  defp atomize(k) when is_binary(k), do: safe_atom(k)
  @writable_actors_path "/data/actors"

  defp writable_actors_path,
    do: Application.get_env(:crane, :writable_actors_path, @writable_actors_path)

  defp actors_path do
    if File.dir?(writable_actors_path()) do
      writable_actors_path()
    else
      Application.get_env(:crane, :actors_path, "/tmp/crane-actors")
    end
  end

  @enacted_file "enacted_initiatives.json"

  defp enacted_file_path, do: Path.join(actors_path(), @enacted_file)
  @doc false
  def load_enacted_from_disk do
    case File.read(enacted_file_path()) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, map} when is_map(map) ->
            Enum.each(map, fn {initiative, enacted_at} ->
              :ets.insert(@table_enacted, {initiative, enacted_at})
            end)

          _ ->
            Logger.warning("[expertise_dir] enacted_initiatives.json unreadable, starting empty")
        end

      {:error, _} ->
        :ok
    end
  end

  defp persist_enacted_to_disk do
    File.mkdir_p(actors_path())
    all = :ets.tab2list(@table_enacted) |> Map.new()
    File.write(enacted_file_path(), Jason.encode!(all))
  end

  defp ensure_writable_actors do
    baked_path = Application.get_env(:crane, :actors_path, "/tmp/crane-actors")

    if not File.dir?(writable_actors_path()) or File.ls!(writable_actors_path()) == [] do
      if File.dir?(baked_path) do
        Logger.info(
          "[expertise_dir] copying baked actors to writable path #{writable_actors_path()}"
        )

        {_, 0} = System.cmd("cp", ["-r", baked_path, writable_actors_path()])

        case File.ls(writable_actors_path()) do
          {:ok, ["actors"]} ->
            {_, 0} =
              System.cmd("bash", [
                "-c",
                "mv #{writable_actors_path()}/actors/* #{writable_actors_path()}/ && rmdir #{writable_actors_path()}/actors"
              ])

          _ ->
            :ok
        end

        Logger.info("[expertise_dir] writable actors ready at #{writable_actors_path()}")
      end
    else
      if File.dir?(baked_path) do
        case {File.ls(baked_path), File.ls(writable_actors_path())} do
          {{:ok, baked}, {:ok, writable}} ->
            new_actors = baked -- writable

            Enum.each(new_actors, fn actor ->
              src = Path.join(baked_path, actor)
              dst = Path.join(writable_actors_path(), actor)

              if File.dir?(src) and not File.dir?(dst) do
                {_, 0} = System.cmd("cp", ["-r", src, dst])
                Logger.info("[expertise_dir] synced new actor #{actor} from baked image")
              end
            end)

          _ ->
            :ok
        end
      end
    end
  end

  defp log_phantom_tools do
    case phantom_tools() do
      [] ->
        :ok

      phantoms ->
        listed = Enum.map_join(phantoms, ", ", fn p -> "#{p.id} → #{inspect(p.module)}" end)

        Logger.warning(
          "[expertise_dir] #{length(phantoms)} tool soul(s) declare a module that does not exist in " <>
            "this release and are NOT registered as tools (soul kept on disk, actor-visible only): #{listed}"
        )
    end
  end

  defp do_reload_directory do
    base = actors_path()

    case File.ls(base) do
      {:ok, entries} ->
        count =
          Enum.reduce(entries, 0, fn entry, acc ->
            soul_path = Path.join([base, entry, "soul.md"])

            case read_soul_file(soul_path) do
              {:ok, soul} ->
                actor_id = Map.get(soul, :id, entry)
                normalized = normalize_soul(actor_id, soul)
                :ets.insert(@table_dir, {actor_id, normalized})
                index_agency_votes(actor_id, normalized)
                scan_versions(base, entry, actor_id, normalized)

                acc + 1

              {:error, _} ->
                acc
            end
          end)

        {:ok, count}

      {:error, reason} ->
        Logger.debug("[expertise_dir] actors path #{base} not readable: #{inspect(reason)}")
        {:ok, 0}
    end
  end

  defp scan_versions(base, entry, actor_id, soul) do
    versions_dir = Path.join([base, entry, "versions"])
    stable_version = get_field(soul, :version, "1.0")

    branches =
      case File.ls(versions_dir) do
        {:ok, files} ->
          files
          |> Enum.filter(&String.ends_with?(&1, ".md"))
          |> Enum.map(&String.replace(&1, ".md", ""))

        {:error, _} ->
          []
      end

    all_branches = Enum.uniq(["stable" | branches])

    :ets.insert(
      @table_versions,
      {actor_id,
       %{
         branches: all_branches,
         stable_version: stable_version,
         has_nightly: "nightly" in branches
       }}
    )
  end

  @doc false
  def read_soul_file(path) do
    with {:ok, content} <- File.read(path),
         {:ok, frontmatter} <- parse_frontmatter(content) do
      {:ok, frontmatter}
    else
      {:error, reason} ->
        Logger.debug("[expertise_dir] skipping #{path}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp parse_frontmatter(content) do
    case Regex.run(~r/\A---\n(.*?)\n---/ms, content, capture: :all_but_first) do
      [yaml_block] ->
        result =
          yaml_block
          |> String.split("\n")
          |> Enum.reduce(
            %{current_key: nil, current_is_list: false, acc: %{}},
            &parse_yaml_line/2
          )
          |> Map.get(:acc)

        {:ok, result}

      nil ->
        {:error, :no_frontmatter}
    end
  end

  defp strip_matching_quotes(<<q, rest::binary>> = s)
       when q in [?", ?'] and byte_size(rest) >= 1 do
    if String.ends_with?(rest, <<q>>), do: binary_part(rest, 0, byte_size(rest) - 1), else: s
  end

  defp strip_matching_quotes(s), do: s

  defp parse_yaml_line(line, state) do
    cond do
      String.trim(line) == "" or String.starts_with?(String.trim(line), "#") ->
        state

      String.match?(line, ~r/^  - /) and state.current_is_list ->
        item = line |> String.replace(~r/^  - /, "") |> String.trim() |> parse_scalar()
        acc = Map.update(state.acc, state.current_key, [item], fn list -> list ++ [item] end)
        %{state | acc: acc}

      String.match?(line, ~r/^  (?!- )\S/) and state.current_key != nil ->
        trimmed = String.trim(line)

        case Regex.run(~r/^(.+):(.*)$/, trimmed) do
          [_, k, v] ->
            k = k |> String.trim() |> strip_matching_quotes()
            v = String.trim(v)

            parsed_v =
              case Integer.parse(v) do
                {n, ""} -> n
                _ -> v
              end

            acc =
              Map.update(state.acc, state.current_key, %{k => parsed_v}, fn m ->
                Map.put(m, k, parsed_v)
              end)

            %{state | acc: acc}

          _ ->
            state
        end

      String.match?(line, ~r/^\S/) ->
        case String.split(line, ":", parts: 2) do
          [key, ""] ->
            atom_key = safe_atom(String.trim(key))
            %{state | current_key: atom_key, current_is_list: false}

          [key, value] ->
            atom_key = safe_atom(String.trim(key))
            v = String.trim(value)
            parsed_v = parse_scalar(v)
            acc = Map.put(state.acc, atom_key, parsed_v)
            %{state | acc: acc, current_key: atom_key, current_is_list: false}

          _ ->
            state
        end

      String.starts_with?(line, "  - ") ->
        item = String.replace(line, "  - ", "") |> String.trim() |> parse_scalar()

        if state.current_key do
          acc =
            Map.update(state.acc, state.current_key, [item], fn list ->
              list ++ [item]
            end)

          %{state | acc: acc, current_is_list: true}
        else
          state
        end

      true ->
        state
    end
  end

  defp parse_scalar("\"" <> rest), do: String.trim_trailing(rest, "\"")
  defp parse_scalar("'" <> rest), do: String.trim_trailing(rest, "'")
  defp parse_scalar("{}"), do: %{}
  defp parse_scalar("[]"), do: []
  defp parse_scalar("true"), do: true
  defp parse_scalar("false"), do: false
  defp parse_scalar("null"), do: nil
  defp parse_scalar("~"), do: nil

  defp parse_scalar(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> v
    end
  end

  defp safe_atom(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> String.to_atom(str)
  end

  defp write_soul_to_disk(actor_id, soul) do
    base = actors_path()
    dir = Path.join(base, actor_id)
    path = Path.join(dir, "soul.md")

    with :ok <- File.mkdir_p(dir),
         {:ok, existing} <- File.read(path),
         {:ok, _fm} <- parse_frontmatter(existing) do
      body =
        case Regex.run(~r/\A---\n.*?\n---\n(.*)\z/ms, existing, capture: :all_but_first) do
          [b] -> b
          _ -> ""
        end

      new_fm = soul_to_yaml(soul)
      File.write(path, "---\n#{new_fm}---\n#{body}")
    else
      _ ->
        File.mkdir_p(dir)
        File.write(path, "---\n#{soul_to_yaml(soul)}---\n")
    end
  end

  @persisted_fields [
    :id,
    :type,
    :role,
    :module,
    :capabilities,
    :tags,
    :neighborhood,
    :connections,
    :tutor,
    :agency_level,
    :status,
    :votes,
    :agency_votes,
    :confidence_scores,
    :prior_status,
    :version,
    :stable,
    :fork_of,
    :supersedes,
    :promoted_at,
    :model_profile,
    :platform,
    :media_supported,
    :handler,
    :curiosity_eligible,
    :updated_at,
    :description,
    :created_by,
    :created_at,
    :owners,
    :access_grants,
    :open_read,
    :upstream_sha,
    :upstream_source,
    :upstream_at,
    :interested_in
  ]

  @spec persisted_fields() :: [atom()]
  def persisted_fields, do: @persisted_fields
  defp one_line(v) when is_binary(v), do: String.replace(v, ~r/[\r\n]+/, " ")
  defp one_line(v), do: v

  defp soul_to_yaml(soul) do
    Enum.map_join(@persisted_fields, "", fn key ->
      case Map.get(soul, key) |> one_line() do
        nil ->
          ""

        [] ->
          "#{key}: []\n"

        v when is_list(v) ->
          items = Enum.map_join(v, "", fn item -> "  - #{one_line(item)}\n" end)
          "#{key}:\n#{items}"

        v when is_map(v) and map_size(v) == 0 ->
          "#{key}: {}\n"

        v when is_map(v) ->
          entries = Enum.map_join(v, "", fn {k, vv} -> "  #{one_line(k)}: #{one_line(vv)}\n" end)
          "#{key}:\n#{entries}"

        v when is_boolean(v) ->
          "#{key}: #{v}\n"

        v when is_atom(v) ->
          "#{key}: #{inspect(v)}\n"

        v ->
          "#{key}: #{v}\n"
      end
    end)
  end

  defp get_field(soul, key, default) do
    Map.get(soul, key, default)
  end
end
