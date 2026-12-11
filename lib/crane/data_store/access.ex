# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataStore.Access do
  @moduledoc """
  Decides who may read, write, or administer a data store, and records each grant, denial, and
  operator bypass as an event. Access is derived from the store's soul: its owners, its access
  grants, and an open-read flag. The levels are none, read, write, and owner, and operator
  channels pass the check with their basis recorded. The module also implements the stance
  driver behaviour, deriving stances and policy from pipelines of this kind and applying them
  when a pipeline passes.
  - authorize/4 checks a needed level against the actor's level and returns a permission error
    with guidance when access is denied.
  - grant/4 and revoke/3 change grants, and set_open_read/3 toggles open reads.
  - request/5 opens a petition to the owners, and open_petitions/2 lists them.
  - drives/1, stances/1, orchestrator_stance/3, and policy/3 are the stance driver callbacks.
  - on_pipeline_passed/1, apply_passed/2, and tick/1 apply passed pipelines.
  """

  @behaviour Crane.Governance.StanceDriver

  require Logger

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{Pipeline, PipelineServer}

  @kind :store_access
  @orchestrator "orchestrator:data_store"
  @operator_channels ~w(engineer operator telegram_operator)
  @rank %{none: 0, read: 1, write: 2, owner: 3}
  @channel_prefix ~s(channel:)
  @grantee_re ~r/\A(channel:[a-z][a-z0-9_]{0,40}|[a-z0-9][a-z0-9_.:-]{0,80})\z/

  @type ctx :: %{required(:actor) => String.t(), required(:channel) => String.t() | nil}
  @type need :: :none | :read | :write | :owner

  def kind, do: @kind
  def orchestrator, do: @orchestrator
  def operator_channels, do: @operator_channels

  @spec owners(map()) :: [String.t()]
  def owners(soul) when is_map(soul) do
    case field(soul, :owners) do
      list when is_list(list) ->
        list |> Enum.filter(&is_binary/1) |> Enum.uniq()

      _ ->
        soul
        |> field(:created_by)
        |> List.wrap()
        |> Enum.filter(&(is_binary(&1) and &1 not in ["", "unknown"]))
    end
  end

  @spec grants(map()) :: [%{access: String.t(), grantee: String.t()}]
  def grants(soul) when is_map(soul) do
    soul
    |> field(:access_grants)
    |> List.wrap()
    |> Enum.flat_map(fn
      entry when is_binary(entry) ->
        case String.split(entry, ":", parts: 2) do
          [access, grantee] when access in ["read", "write"] and grantee != "" ->
            [%{access: access, grantee: grantee}]

          _ ->
            []
        end

      _ ->
        []
    end)
  end

  @spec open_read?(map()) :: boolean()
  def open_read?(soul) when is_map(soul), do: field(soul, :open_read) in [true, "true"]

  @spec operator?(map()) :: boolean()
  def operator?(%{channel: channel} = ctx) when is_binary(channel),
    do: channel in @operator_channels and Map.get(ctx, :operator_standing, true) == true

  def operator?(_), do: false

  @spec standing_from_meta(map() | nil) :: boolean()
  def standing_from_meta(%{} = meta) do
    case Map.get(meta, :operator_store_scope) do
      true -> true
      false -> false
      _ -> not is_binary(Map.get(meta, :parent_job))
    end
  end

  def standing_from_meta(_), do: false

  @spec operator_meta?(map() | nil) :: boolean()
  def operator_meta?(%{} = meta),
    do:
      operator?(%{channel: Map.get(meta, :channel), operator_standing: standing_from_meta(meta)})

  def operator_meta?(_), do: false

  @spec lineage_scope(map() | nil) :: boolean() | nil
  def lineage_scope(%{} = meta) do
    if is_nil(Map.get(meta, :operator_store_scope)) and not is_binary(Map.get(meta, :parent_job)),
      do: nil,
      else: standing_from_meta(meta)
  end

  def lineage_scope(_), do: nil

  defp operator_basis(ctx),
    do: if(ctx[:operator_scope] == true, do: "operator_scoped", else: "operator")

  @spec level(map(), map()) :: {:owner | :write | :read | :none, String.t() | nil}
  def level(soul, ctx) when is_map(soul) do
    actor = Map.get(ctx, :actor)
    channel = Map.get(ctx, :channel)

    cond do
      is_binary(actor) and actor in owners(soul) ->
        {:owner, "owner"}

      true ->
        mine =
          soul
          |> grants()
          |> Enum.filter(
            &(&1.grantee == actor or
                (is_binary(channel) and &1.grantee == @channel_prefix <> channel))
          )

        cond do
          g = Enum.find(mine, &(&1.access == "write")) -> {:write, "grant:" <> g.grantee}
          g = Enum.find(mine, &(&1.access == "read")) -> {:read, "grant:" <> g.grantee}
          open_read?(soul) -> {:read, "open_read"}
          true -> {:none, nil}
        end
    end
  end

  @spec authorize(String.t(), need(), map(), String.t()) ::
          {:ok, String.t() | :no_store} | {:error, :permission, String.t()}
  def authorize(store, need, ctx, action) when need in [:none, :read, :write, :owner] do
    case store_soul(store) do
      nil ->
        {:ok, :no_store}

      soul ->
        {have, basis} = level(soul, ctx)

        cond do
          operator?(ctx) ->
            basis = operator_basis(ctx)

            emit(store, "store_access", %{
              actor: ctx[:actor],
              channel: ctx[:channel],
              action: action,
              basis: basis,
              held: to_string(have),
              parent_job: ctx[:parent_job]
            })

            {:ok, basis}

          @rank[have] >= @rank[need] ->
            {:ok, basis || "none needed"}

          true ->
            emit(store, "store_access_denied", %{
              actor: ctx[:actor],
              channel: ctx[:channel],
              action: action,
              needed: to_string(need),
              held: to_string(have)
            })

            {:error, :permission, refusal(store, soul, action, need, have)}
        end
    end
  end

  defp refusal(store, soul, action, need, have) do
    owners = owners(soul)

    how =
      case need do
        :owner ->
          "only the store's owners (#{Enum.join(owners, ", ") |> none_if_empty()}) or an operator may #{action}; " <>
            "an owner can make you a co-owner with grant access='owner'"

        _ ->
          "ask for it: data_store action='request_access' store='#{store}' access='#{need}' " <>
            "(add scope='channel' to ask for your whole channel). That opens a petition to the owners " <>
            "(#{Enum.join(owners, ", ") |> none_if_empty()}); an owner can also grant it directly"
      end

    "NOT PERMITTED: #{action} on store #{store} needs #{need} access and you hold #{have}. #{how}."
  end

  defp none_if_empty(""), do: "none recorded"
  defp none_if_empty(s), do: s

  @spec grant(String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, atom(), String.t()}
  def grant(store, grantee, access, ctx) do
    with {:ok, soul} <- active_store(store),
         :ok <- may_administer(store, soul, ctx, "grant"),
         {:ok, grantee} <- normalize_grantee(grantee),
         :ok <- policy_or_error(store, grantee, access) do
      via = if(ctx[:actor] in owners(soul), do: "owner", else: "operator")

      case record_grant(store, soul, grantee, access) do
        :ok ->
          emit(store, "store_access_granted", %{
            grantee: grantee,
            access: access,
            by: ctx[:actor],
            channel: ctx[:channel],
            via: via
          })

          {:ok,
           %{
             store: store,
             grantee: grantee,
             access: access,
             via: via,
             receipt: "ds:#{store}:grant:#{access}:#{grantee}@#{now()}"
           }}

        {:error, reason} ->
          {:error, :execution,
           "the grant could not be written to #{store}'s soul: #{inspect(reason)}"}
      end
    end
  end

  @spec revoke(String.t(), String.t(), map()) :: {:ok, map()} | {:error, atom(), String.t()}
  def revoke(store, grantee, ctx) do
    with {:ok, soul} <- active_store(store),
         :ok <- may_administer(store, soul, ctx, "revoke"),
         {:ok, grantee} <- normalize_grantee(grantee) do
      owners = owners(soul)
      grants = grants(soul)
      held_grants = Enum.filter(grants, &(&1.grantee == grantee))

      cond do
        grantee in owners and length(owners) == 1 ->
          {:error, :schema,
           "#{grantee} is #{store}'s only owner; make someone else an owner first (grant access='owner'), " <>
             "or drop the store"}

        grantee not in owners and held_grants == [] ->
          {:ok,
           %{
             store: store,
             grantee: grantee,
             revoked: [],
             note: "#{grantee} held no access on #{store}; nothing changed"
           }}

        true ->
          updates = %{
            owners: List.delete(owners, grantee),
            access_grants:
              grants |> Enum.reject(&(&1.grantee == grantee)) |> Enum.map(&encode_grant/1)
          }

          case EDS.governance_update(store, updates) do
            :ok ->
              revoked =
                Enum.map(held_grants, & &1.access) ++
                  if(grantee in owners, do: ["owner"], else: [])

              emit(store, "store_access_revoked", %{
                grantee: grantee,
                revoked: revoked,
                by: ctx[:actor],
                channel: ctx[:channel]
              })

              {:ok,
               %{
                 store: store,
                 grantee: grantee,
                 revoked: revoked,
                 receipt: "ds:#{store}:revoke:#{grantee}@#{now()}"
               }}

            {:error, reason} ->
              {:error, :execution,
               "the revocation could not be written to #{store}'s soul: #{inspect(reason)}"}
          end
      end
    end
  end

  @spec set_open_read(String.t(), boolean(), map()) :: {:ok, map()} | {:error, atom(), String.t()}
  def set_open_read(store, open?, ctx) when is_boolean(open?) do
    with {:ok, soul} <- active_store(store),
         :ok <- may_administer(store, soul, ctx, "set_open_read") do
      case EDS.governance_update(store, %{open_read: open?}) do
        :ok ->
          emit(store, "store_open_read_set", %{
            open_read: open?,
            by: ctx[:actor],
            channel: ctx[:channel]
          })

          {:ok,
           %{store: store, open_read: open?, receipt: "ds:#{store}:open_read:#{open?}@#{now()}"}}

        {:error, reason} ->
          {:error, :execution,
           "open_read could not be written to #{store}'s soul: #{inspect(reason)}"}
      end
    end
  end

  @spec describe_access(String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, atom(), String.t()}
  def describe_access(store, ctx, opts \\ []) do
    with {:ok, soul} <- active_store(store) do
      {have, basis} = level(soul, ctx)
      {have, basis} = if operator?(ctx), do: {:owner, "operator"}, else: {have, basis}

      {:ok,
       %{
         store: store,
         owners: owners(soul),
         grants: Enum.map(grants(soul), &encode_grant/1),
         open_read: open_read?(soul),
         your_access: to_string(have),
         basis: basis,
         open_petitions:
           for(
             p <- open_petitions(store, opts),
             do: %{pipeline: p.id, grantee: p.subject["grantee"], access: p.subject["access"]}
           )
       }}
    end
  end

  @spec request(String.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, atom(), String.t()}
  def request(store, access, scope, ctx, opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)
    actor = ctx[:actor]

    with {:ok, soul} <- active_store(store),
         :ok <- attributable(actor),
         :ok <- requestable_access(access),
         {:ok, grantee} <- request_grantee(scope, ctx) do
      {have, _} = level(soul, ctx)
      held_by_grantee = grantee_level(soul, grantee)

      cond do
        operator?(ctx) ->
          {:ok,
           %{
             opened: false,
             needed: false,
             store: store,
             note:
               "operator channels have blanket, logged access to every store; nothing to request"
           }}

        have == :owner ->
          {:ok,
           %{
             opened: false,
             needed: false,
             store: store,
             note:
               "you own #{store}; grant it directly with action='grant' grantee='#{grantee}' access='#{access}'"
           }}

        @rank[held_by_grantee] >= @rank[String.to_existing_atom(access)] ->
          {:ok,
           %{
             opened: false,
             needed: false,
             store: store,
             grantee: grantee,
             note: "#{grantee} already holds #{held_by_grantee} access on #{store}"
           }}

        true ->
          with :ok <- policy_or_error(store, grantee, access),
               {:ok, voters} <- voting_owners(store, soul, actor) do
            case Enum.find(
                   open_petitions(store, opts),
                   &(&1.subject["grantee"] == grantee and &1.subject["access"] == access)
                 ) do
              %Pipeline{} = p ->
                {:ok, petition_answer(p, true)}

              nil ->
                open_petition(server, store, grantee, access, voters, ctx, opts)
            end
          end
      end
    end
  end

  defp open_petition(server, store, grantee, access, voters, ctx, opts) do
    roster = voters ++ [@orchestrator]
    required = div(length(voters), 2) + 1

    subject = %{
      "store" => store,
      "grantee" => grantee,
      "access" => access,
      "requested_by" => ctx[:actor],
      "channel" => ctx[:channel],
      "rationale" => opts |> Keyword.get(:rationale, "") |> to_string() |> String.slice(0, 600),
      "summary" => "grant #{grantee} #{access} access to data store #{store}",
      "rule" =>
        "#{required} of #{length(voters)} owner(s) assent; the orchestrator seat abstains when the policy check " <>
          "passes and holds (blocks) when it fails",
      "then" =>
        "a PASSED petition records the grant in #{store}'s soul (Crane.DataStore.Access), after the policy is re-checked"
    }

    scope = %{
      descriptor: %{
        "electorate" => "roster",
        "roster" => roster,
        "roster_source" => "store_owners",
        "store" => store,
        "orchestrator" => @orchestrator
      },
      member?: fn a -> a in roster end
    }

    threshold = {:quorum, %{rule: :simple_majority, required: required}}

    case PipelineServer.propose(server, @kind, subject, ctx[:actor],
           threshold: threshold,
           scope: scope
         ) do
      {:ok, %Pipeline{} = p} ->
        ensure_orchestrator_position(server, p.id)
        p = PipelineServer.get(server, p.id) || p

        emit(store, "store_access_requested", %{
          pipeline: p.id,
          grantee: grantee,
          access: access,
          requested_by: ctx[:actor],
          channel: ctx[:channel],
          voters: voters,
          required: required
        })

        {:ok, petition_answer(p, false)}

      {:error, reason} ->
        {:error, :execution, "the petition could not be opened: #{inspect(reason)}"}
    end
  end

  defp petition_answer(%Pipeline{} = p, already_open?) do
    {:quorum, %{required: required}} = p.threshold
    seat = Pipeline.effective_positions(p)[@orchestrator]

    %{
      opened: not already_open?,
      already_open: already_open?,
      pipeline: p.id,
      status: p.status,
      store: p.subject["store"],
      grantee: p.subject["grantee"],
      access: p.subject["access"],
      voters: p.scope.descriptor["roster"],
      required: required,
      orchestrator: seat && %{stance: seat.stance, defense: seat.defense},
      note:
        "petition #{p.id} is #{p.status}: the owners vote with cast_position; a pass records the grant. " <>
          "Do not re-request — the same request returns this petition. Check it with action='access'."
    }
  end

  defp ensure_orchestrator_position(server, id) do
    case PipelineServer.get(server, id) do
      %Pipeline{status: :open} = p ->
        unless Map.has_key?(Pipeline.effective_positions(p), @orchestrator) do
          [s] = stances(p)
          PipelineServer.position(server, id, @orchestrator, s.stance, position_opts(s))
        end

      _ ->
        :ok
    end
  rescue
    e -> Logger.warning("[data_store] orchestrator position for #{id}: #{Exception.message(e)}")
  catch
    :exit, reason ->
      Logger.warning("[data_store] orchestrator position for #{id}: #{inspect(reason)}")
  end

  defp position_opts(s),
    do: [defense: s.defense, evidence: s.evidence, hold: Map.get(s, :hold, false)]

  @spec open_petitions(String.t(), keyword()) :: [Pipeline.t()]
  def open_petitions(store, opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)

    server
    |> PipelineServer.list()
    |> Enum.filter(&(&1.kind == @kind and &1.status == :open and &1.subject["store"] == store))
  rescue
    e ->
      Crane.FailSoft.record("access.open_petitions", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("access.open_petitions", {:exit, reason})
      []
  end

  @impl true
  def drives(%Pipeline{kind: @kind, scope: %{descriptor: %{"roster" => roster}}})
      when is_list(roster),
      do: if(@orchestrator in roster, do: [@orchestrator], else: [])

  def drives(_), do: []

  @impl true
  def stances(
        %Pipeline{
          kind: @kind,
          subject: %{"store" => store, "grantee" => grantee, "access" => access}
        } = p
      ) do
    if drives(p) == [], do: [], else: [orchestrator_stance(store, grantee, access)]
  end

  def stances(_), do: []

  def orchestrator_stance(store, grantee, access) do
    case policy(store, grantee, access) do
      {:ok, why} ->
        %{
          actor: @orchestrator,
          stance: :abstain,
          defense:
            "policy check passed (#{why}). This seat does not judge the merits — the store's owners decide; " <>
              "it holds only when the policy fails.",
          evidence: %{
            "policy" => "pass",
            "store" => store,
            "grantee" => grantee,
            "access" => access
          }
        }

      {:error, why} ->
        %{
          actor: @orchestrator,
          stance: :dissent,
          hold: true,
          defense: "policy check failed: #{why}",
          evidence: %{
            "policy" => "fail",
            "store" => store,
            "grantee" => grantee,
            "access" => access
          }
        }
    end
  end

  @spec policy(String.t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def policy(store, grantee, access) do
    cond do
      store_soul(store) == nil ->
        {:error, "no active data store #{inspect(store)}"}

      access not in ["read", "write", "owner"] ->
        {:error, "access must be read, write or owner"}

      not (is_binary(grantee) and Regex.match?(@grantee_re, grantee)) ->
        {:error,
         "grantee #{inspect(grantee) |> String.slice(0, 60)} is not an actor id or channel:<name>"}

      String.starts_with?(grantee, @channel_prefix) ->
        channel_policy(String.replace_prefix(grantee, @channel_prefix, ""), access)

      true ->
        actor_policy(grantee)
    end
  end

  defp channel_policy(_channel, "owner"),
    do: {:error, "ownership is held by actors, not channels"}

  defp channel_policy(channel, access) do
    case Crane.Permissions.allowed_tools(channel) do
      {:ok, tools} ->
        if "data_store" in tools,
          do:
            {:ok, "channel #{channel} can call data_store; #{access} on its jobs' own standing"},
          else:
            {:error,
             "channel #{channel} cannot call data_store at all (its ceiling or an omission), so the grant would be dead"}

      :ungated ->
        {:error, "#{channel} is not a known channel"}
    end
  rescue
    _ -> {:error, "channel #{channel} could not be checked"}
  end

  defp actor_policy(@orchestrator), do: {:error, "the orchestrator seat is a role, not a grantee"}

  defp actor_policy(actor) do
    case EDS.get_soul(actor) do
      nil ->
        {:error, "#{actor} is not a registered actor"}

      soul ->
        if to_string(field(soul, :type)) == "store",
          do: {:error, "#{actor} is a store, not an actor that can call data_store"},
          else: {:ok, "#{actor} is a registered actor"}
    end
  rescue
    _ -> {:error, "#{actor} could not be looked up"}
  end

  @spec on_pipeline_passed(term()) :: :ok
  def on_pipeline_passed(%Pipeline{kind: @kind, status: :passed, id: id}) do
    spawn(fn -> apply_passed(id) end)
    :ok
  end

  def on_pipeline_passed(_), do: :ok

  @spec apply_passed(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply_passed(id, opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)

    case PipelineServer.get(server, id) do
      %Pipeline{kind: @kind, status: :passed, enacted_at: nil, subject: s} ->
        store = s["store"]

        outcome =
          with {:ok, soul} <- active_store(store),
               :ok <- policy_or_error(store, s["grantee"], s["access"]),
               :ok <- record_grant(store, soul, s["grantee"], s["access"]) do
            emit(store, "store_access_granted", %{
              grantee: s["grantee"],
              access: s["access"],
              by: "petition",
              via: "petition:" <> id,
              requested_by: s["requested_by"]
            })

            {:ok, %{applied: true}}
          else
            {:error, _, why} -> {:ok, %{applied: false, why: why}}
            {:error, why} -> {:ok, %{applied: false, why: inspect(why)}}
          end

        with {:ok, %{applied: false, why: why}} <- outcome do
          emit(store, "store_access_not_applied", %{
            pipeline: id,
            grantee: s["grantee"],
            access: s["access"],
            why: why
          })
        end

        PipelineServer.enact(server, id)
        outcome

      %Pipeline{kind: @kind} = p ->
        {:error, {:not_applicable, p.status, p.enacted_at}}

      _ ->
        {:error, :not_found}
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec tick(keyword()) :: %{
          required(:applied | :rederived | :withdrawn | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick(opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    ttl = Application.get_env(:crane, :mandate_petition_stale_seconds, 7 * 24 * 3600)
    mine = server |> PipelineServer.list() |> Enum.filter(&(&1.kind == @kind))

    applied =
      mine
      |> Enum.filter(&(&1.status == :passed and is_nil(&1.enacted_at)))
      |> Enum.count(&match?({:ok, _}, apply_passed(&1.id, server: server)))

    rederived =
      mine
      |> Enum.filter(&(&1.status == :open))
      |> Enum.count(&rederive_seat(server, &1))

    withdrawn =
      server
      |> PipelineServer.list()
      |> Enum.filter(
        &(&1.kind == @kind and &1.status == :open and stale?(&1.proposed_at, now, ttl))
      )
      |> Enum.count(fn p ->
        match?(
          {:ok, _},
          PipelineServer.withdraw(
            server,
            p.id,
            "system:store-access-ttl",
            "no resolution within #{ttl}s (the petition's automatic withdrawal window)"
          )
        )
      end)

    %{examined: length(mine), applied: applied, rederived: rederived, withdrawn: withdrawn}
  rescue
    e ->
      Logger.warning("[data_store] access tick failed: #{Exception.message(e)}")
      %{applied: 0, rederived: 0, withdrawn: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[data_store] access tick exited: #{inspect(reason)}")
      %{applied: 0, rederived: 0, withdrawn: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  defp rederive_seat(server, %Pipeline{id: id} = p) do
    with [s] <- stances(p),
         current = Pipeline.effective_positions(p)[@orchestrator],
         true <-
           is_nil(current) or current.stance != s.stance or
             current.hold != Map.get(s, :hold, false),
         {:ok, _} <-
           PipelineServer.position(server, id, @orchestrator, s.stance, position_opts(s)) do
      true
    else
      _ -> false
    end
  end

  defp stale?(%DateTime{} = at, now, ttl), do: DateTime.diff(now, at) > ttl

  defp stale?(at, now, ttl) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> stale?(dt, now, ttl)
      _ -> false
    end
  end

  defp stale?(_, _, _), do: false

  defp record_grant(store, soul, grantee, "owner") do
    EDS.governance_update(store, %{owners: Enum.uniq(owners(soul) ++ [grantee])})
  end

  defp record_grant(store, soul, grantee, access) do
    kept = soul |> grants() |> Enum.reject(&(&1.grantee == grantee))

    EDS.governance_update(store, %{
      access_grants: Enum.map(kept ++ [%{access: access, grantee: grantee}], &encode_grant/1)
    })
  end

  defp encode_grant(%{access: a, grantee: g}), do: a <> ":" <> g

  defp grantee_level(soul, grantee) do
    if grantee in owners(soul) do
      :owner
    else
      soul
      |> grants()
      |> Enum.filter(&(&1.grantee == grantee))
      |> Enum.map(&String.to_existing_atom(&1.access))
      |> Enum.max_by(&@rank[&1], fn -> :none end)
    end
  end

  defp may_administer(store, soul, ctx, action) do
    cond do
      operator?(ctx) ->
        emit(store, "store_access", %{
          actor: ctx[:actor],
          channel: ctx[:channel],
          action: action,
          basis: operator_basis(ctx),
          parent_job: ctx[:parent_job]
        })

        :ok

      is_binary(ctx[:actor]) and ctx[:actor] in owners(soul) ->
        :ok

      true ->
        {have, _} = level(soul, ctx)

        emit(store, "store_access_denied", %{
          actor: ctx[:actor],
          channel: ctx[:channel],
          action: action,
          needed: "owner",
          held: to_string(have)
        })

        {:error, :permission, refusal(store, soul, action, :owner, have)}
    end
  end

  defp policy_or_error(store, grantee, access) do
    case policy(store, grantee, access) do
      {:ok, _} -> :ok
      {:error, why} -> {:error, :schema, "refused by the orchestrator's policy check: #{why}"}
    end
  end

  defp normalize_grantee(g) when is_binary(g) do
    g = String.trim(g)

    if Regex.match?(@grantee_re, g),
      do: {:ok, g},
      else:
        {:error, :schema,
         "grantee must be an actor id or channel:<name> (lower-case), got #{inspect(g) |> String.slice(0, 60)}"}
  end

  defp normalize_grantee(_),
    do: {:error, :schema, "grantee is required: an actor id, or channel:<name>"}

  defp attributable(actor) when is_binary(actor) and actor not in ["", "unknown"], do: :ok

  defp attributable(_),
    do:
      {:error, :execution,
       "this job carries no attributable actor identity; a request for access must belong to someone"}

  defp requestable_access(a) when a in ["read", "write"], do: :ok

  defp requestable_access(_),
    do:
      {:error, :schema,
       "access must be read or write (ownership is granted by an owner, not requested)"}

  defp request_grantee(scope, ctx) when scope in [nil, "", "actor"], do: {:ok, ctx[:actor]}

  defp request_grantee("channel", %{channel: c}) when is_binary(c) and c != "",
    do: {:ok, @channel_prefix <> c}

  defp request_grantee("channel", _),
    do: {:error, :execution, "this job has no channel to ask for"}

  defp request_grantee(other, _),
    do:
      {:error, :schema,
       "scope must be actor or channel, got #{inspect(other) |> String.slice(0, 30)}"}

  defp voting_owners(store, soul, petitioner) do
    case List.delete(owners(soul), petitioner) do
      [] ->
        {:error, :execution,
         "#{store} has no owner who could vote on a request, so none was opened; an operator " <>
           "(engineer / telegram_operator) can grant it directly"}

      voters ->
        {:ok, voters}
    end
  end

  defp active_store(store) do
    case store_soul(store) do
      nil ->
        {:error, :not_found,
         Crane.Naming.message(
           "no data store #{inspect(String.slice(store, 0, 60))}",
           store,
           Enum.map(Crane.DataStore.store_souls(), &elem(&1, 0)),
           kind: :store
         )}

      soul ->
        {:ok, soul}
    end
  end

  defp store_soul(store) when is_binary(store) do
    case EDS.get_soul(store) do
      %{} = soul ->
        if to_string(field(soul, :type)) == "store" and
             to_string(field(soul, :status)) == "active",
           do: soul

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp store_soul(_), do: nil

  defp field(soul, key), do: Map.get(soul, key, Map.get(soul, to_string(key)))

  defp emit(store, type, payload) do
    Crane.EventLog.append("datastore:#{store}", type, Map.put(payload, :store, store))
  rescue
    e -> Logger.warning("[data_store] #{type} record failed: #{Exception.message(e)}")
  catch
    :exit, _ -> :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
