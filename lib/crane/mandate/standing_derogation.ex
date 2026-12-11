# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.StandingDerogation do
  @moduledoc """
  Revokes standing privileges, returning the holder to per-use petitions rather than banning
  the action. Derogation runs through a majority governance vote opened by propose_vote/4. A
  passed vote is enacted by enact/2, which revokes the privilege and records the vote as the
  source. The orchestrator can also derogate directly with orchestrator_derogate/3, which
  requires the Mandate gate to admit the action and flags the revocation for audit. Privileges
  held by protected principals, already revoked privileges, and privileges from non-pipeline
  sources cannot be derogated. A rejected proposal for the same privilege and trigger blocks
  re-proposal for seven days.
  - propose_vote/4 opens a derogation vote, or reports the one already open.
  - enact/2 revokes the privilege for a passed vote, once.
  - orchestrator_derogate/3 revokes directly under an authorized orchestrator.
  - tick/1 enacts pending passed votes and withdraws open votes past the staleness window.
  """

  require Logger

  alias Crane.EventLog
  alias Crane.Governance.{Pipeline, PipelineServer, Protected}
  alias Crane.Mandate.{PrivilegeGrant, PrivilegeRegistry, Privilege, Strength}

  @kind :privilege_derogation
  @tier :majority
  @stream "governance:privilege-review"
  @orchestrator "orchestrator:engine"
  @triggers ~w(abuse purpose_complete dormant other)
  @cooldown_s 7 * 86_400

  def kind, do: @kind
  def tier, do: @tier
  def stream, do: @stream
  def triggers, do: @triggers

  @spec propose_vote(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose_vote(id, proposed_by, trigger, opts \\ [])
      when is_binary(id) and is_binary(proposed_by) do
    server = Keyword.get(opts, :server, PipelineServer)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, p} <- lookup(id, opts),
         :ok <- derogable(p),
         {:ok, trigger} <- normalize_trigger(trigger),
         :ok <- not_cooling(id, trigger, server, now) do
      case open_for(id, server) do
        %Pipeline{} = open ->
          {:ok, %{pipeline: open.id, status: open.status, already_open: true}}

        nil ->
          excluded = Enum.uniq([proposed_by, p.holder])

          case PrivilegeGrant.vote_regime(excluded, proposed_by, [p.holder], @tier) do
            {:error, _} = err ->
              err

            {threshold, scope, regime, required} ->
              subject = %{
                "privilege" => id,
                "holder" => p.holder,
                "action" => p.action,
                "instance" => Jason.encode!(Crane.Mandate.encode_pattern(p.instance)),
                "purpose" => p.purpose && %{"kind" => p.purpose.kind, "ref" => p.purpose.ref},
                "trigger" => trigger["kind"],
                "detail" => trigger["detail"],
                "evidence_json" => Jason.encode!(trigger["evidence"] || %{}),
                "proposed_by" => proposed_by,
                "electorate" => regime,
                "tier" => to_string(@tier),
                "strength_rule" =>
                  Strength.describe_in_force(@tier, regime, %{
                    arbiter: scope.descriptor["arbiter"],
                    eligible: length(scope.descriptor["roster"] || [])
                  }),
                "summary" =>
                  "derogate #{id}: #{p.holder} would no longer hold standing '#{p.action}' " <>
                    "(#{trigger["kind"]}: #{trigger["detail"]}). It returns to per-use petitions; it is not a ban.",
                "then" =>
                  "a PASSED vote revokes the privilege at once; no ratification (the protective direction)"
              }

              case PipelineServer.propose(server, @kind, subject, proposed_by,
                     threshold: threshold,
                     scope: scope
                   ) do
                {:ok, %Pipeline{} = pl} ->
                  emit("privilege_derogation_vote_opened", %{
                    pipeline: pl.id,
                    privilege: id,
                    holder: p.holder,
                    action: p.action,
                    trigger: trigger["kind"],
                    proposed_by: proposed_by,
                    electorate: regime,
                    required: required
                  })

                  {:ok,
                   %{
                     pipeline: pl.id,
                     status: pl.status,
                     electorate: regime,
                     required: required,
                     already_open: false
                   }}

                {:error, _} = err ->
                  err
              end
          end
      end
    end
  end

  @spec enact(String.t(), keyword()) :: {:ok, Privilege.t()} | {:error, term()}
  def enact(pipeline_id, opts \\ []) when is_binary(pipeline_id) do
    server = Keyword.get(opts, :server, PipelineServer)
    revoke = Keyword.get(opts, :revoke_fn, &PrivilegeRegistry.revoke/3)

    with %Pipeline{kind: @kind, status: :passed, enacted_at: nil, subject: s} <-
           PipelineServer.get(server, pipeline_id),
         {:ok, _} <- PipelineServer.enact(server, pipeline_id) do
      reason = "derogated by vote #{pipeline_id} (#{s["trigger"]}): #{s["detail"]}"

      case revoke.(s["privilege"], "pipeline:" <> pipeline_id, reason) do
        {:ok, p} ->
          emit("privilege_derogated", %{
            privilege: s["privilege"],
            holder: s["holder"],
            action: s["action"],
            route: "vote",
            pipeline: pipeline_id,
            trigger: s["trigger"],
            detail: s["detail"],
            audit_required: false
          })

          {:ok, p}

        {:error, _} = err ->
          Logger.warning("[derogation] #{pipeline_id} passed but revoke failed: #{inspect(err)}")
          err
      end
    else
      %Pipeline{enacted_at: at} when not is_nil(at) -> {:error, :already_enacted}
      %Pipeline{status: status} -> {:error, {:not_passed, status}}
      nil -> {:error, :unknown_pipeline}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  end

  @spec on_pipeline_passed(term()) :: :ok
  def on_pipeline_passed(%Pipeline{kind: @kind, status: :passed, id: id}) do
    spawn(fn ->
      case safe(fn -> enact(id) end) do
        {:ok, _} -> :ok
        other -> Logger.warning("[derogation] on_passed for #{id}: #{inspect(other)}")
      end
    end)

    :ok
  end

  def on_pipeline_passed(_), do: :ok

  def tick(opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    ttl = Application.get_env(:crane, :mandate_petition_stale_seconds, 7 * 24 * 3600)
    mine = Enum.filter(PipelineServer.list(server), &(&1.kind == @kind))

    enacted =
      mine
      |> Enum.filter(&(&1.status == :passed and is_nil(&1.enacted_at)))
      |> Enum.count(&match?({:ok, _}, enact(&1.id, server: server)))

    withdrawn =
      mine
      |> Enum.filter(&(&1.status == :open and stale?(&1.proposed_at, now, ttl)))
      |> Enum.count(fn p ->
        match?(
          {:ok, _},
          PipelineServer.withdraw(
            server,
            p.id,
            "system:privilege-derogation-ttl",
            "no resolution within #{ttl}s (automatic withdrawal window)"
          )
        )
      end)

    %{examined: length(mine), enacted: enacted, withdrawn: withdrawn}
  rescue
    e ->
      Logger.warning("[derogation] tick failed: #{Exception.message(e)}")
      %{examined: 0, enacted: 0, withdrawn: 0, error: Exception.message(e)}
  catch
    :exit, reason -> %{examined: 0, enacted: 0, withdrawn: 0, error: "exit: #{inspect(reason)}"}
  end

  @spec orchestrator_derogate(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def orchestrator_derogate(id, trigger, opts \\ []) when is_binary(id) do
    authority = Keyword.get(opts, :authority, @orchestrator)
    require_fn = Keyword.get(opts, :require_fn, &Crane.Mandate.Gate.require/4)
    revoke = Keyword.get(opts, :revoke_fn, &PrivilegeRegistry.revoke/3)

    with {:ok, p} <- lookup(id, opts),
         :ok <- derogable(p),
         :ok <- not_seed(p),
         {:ok, trigger} <- normalize_trigger(trigger),
         {:ok, admitted} <- authorize(require_fn, id, authority, trigger),
         reason =
           "orchestrator derogation (#{trigger["kind"]}): #{trigger["detail"]} — intervene first; audited after",
         {:ok, revoked} <- revoke.(id, authority <> " (privilege:derogate)", reason) do
      emit("privilege_derogated", %{
        privilege: id,
        holder: p.holder,
        action: p.action,
        route: "orchestrator",
        by: authority,
        admitted_by: admitted,
        trigger: trigger["kind"],
        detail: trigger["detail"],
        evidence: trigger["evidence"] || %{},
        audit_required: true
      })

      {:ok, %{privilege: id, revoked_at: revoked.revoked_at, admitted_by: admitted}}
    end
  end

  defp authorize(require_fn, id, authority, trigger) do
    case require_fn.("privilege:derogate", %{"privilege" => id}, authority,
           context: %{trigger: trigger["kind"]}
         ) do
      {:ok, {:privilege, %Privilege{id: pid}}} -> {:ok, pid}
      {:ok, {:mandate, m}} -> {:ok, "mandate:" <> to_string(Map.get(m, :id))}
      {:ok, {route, _}} -> {:ok, to_string(route)}
      {:ok, other} -> {:ok, inspect(other)}
      {:error, reason} -> {:error, {:not_authorized, reason}}
      other -> {:error, {:not_authorized, other}}
    end
  end

  defp lookup(id, opts) do
    fetch = Keyword.get(opts, :privileges, &PrivilegeRegistry.get/1)

    case fetch.(id) do
      %Privilege{} = p -> {:ok, p}
      _ -> {:error, :unknown_privilege}
    end
  end

  defp derogable(%Privilege{status: :revoked, revoked_at: at}),
    do: {:error, {:already_revoked, at}}

  defp derogable(%Privilege{holder: h}) do
    if Protected.principal?(h), do: {:error, {:protected_holder, h}}, else: :ok
  end

  defp not_seed(%Privilege{source: %{type: :pipeline}}), do: :ok

  defp not_seed(%Privilege{source: %{type: type}, id: id}),
    do: {:error, {:not_orchestrator_reachable, type, id}}

  defp normalize_trigger(%{} = t) do
    t = Map.new(t, fn {k, v} -> {to_string(k), v} end)
    kind = to_string(t["kind"])

    if kind in @triggers and is_binary(t["detail"]) and t["detail"] != "",
      do: {:ok, Map.put(t, "kind", kind)},
      else: {:error, {:bad_trigger, t}}
  end

  defp normalize_trigger(t), do: {:error, {:bad_trigger, t}}

  defp open_for(id, server) do
    PipelineServer.list(server)
    |> Enum.find(&(&1.kind == @kind and &1.status == :open and &1.subject["privilege"] == id))
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp not_cooling(id, %{"kind" => kind}, server, now) do
    recent =
      PipelineServer.list(server)
      |> Enum.filter(
        &(&1.kind == @kind and &1.status == :rejected and &1.subject["privilege"] == id and
            &1.subject["trigger"] == kind)
      )
      |> Enum.map(&parse(&1.proposed_at))
      |> Enum.reject(&is_nil/1)
      |> Enum.filter(&(DateTime.diff(now, &1) < @cooldown_s))

    case recent do
      [] ->
        :ok

      ts ->
        {:error,
         {:cooldown,
          ts |> Enum.max(DateTime) |> DateTime.add(@cooldown_s) |> DateTime.to_iso8601()}}
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp stale?(proposed_at, now, ttl) do
    case parse(proposed_at) do
      %DateTime{} = t -> DateTime.diff(now, t) > ttl
      _ -> false
    end
  end

  defp parse(%DateTime{} = t), do: t

  defp parse(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end

  defp parse(_), do: nil

  defp safe(fun) do
    fun.()
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp emit(type, payload) do
    EventLog.append(@stream, type, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
