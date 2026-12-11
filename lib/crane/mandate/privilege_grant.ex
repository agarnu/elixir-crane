# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.PrivilegeGrant do
  @moduledoc """
  Governs how standing privileges are conferred and how privileged actors are admitted. A
  proposal opens a governance vote whose electorate excludes the holder, the proposer, and
  their engine pair. A passed vote is forwarded to a configured ratifier before anything is
  enacted. Direct conferral is allowed only for protected principals. The module also builds
  the vote subject, resolves the electorate and roster minimums from strength tier settings,
  and reports ratification state.

  - propose/3 opens a vote to grant a privilege after validating it against the actuator
  - propose_admission/3 opens a vote to admit an actor classified as privileged
  - forward/2, ratify/3, decline/3 and enact/2 move a passed vote through ratification
  - ratifier/0 and min_roster/1 read the ratifier and roster minimum from application config
  """

  require Logger

  alias Crane.Auditor.Scope
  alias Crane.Governance.{Pipeline, PipelineServer, Protected}
  alias Crane.Mandate.{Privilege, PrivilegeRegistry, Strength}

  @kind :privilege_grant
  @tier :strong
  @quorum_of_one {:quorum, %{rule: :simple_majority, required: 1}}
  @stream "governance"
  @system "system:privilege-grant"
  @resolver "privilege_grant_electorate"

  def kind, do: @kind

  def tier, do: @tier

  @spec ratifier() :: String.t()
  def ratifier do
    Application.get_env(
      :crane,
      :privilege_grant_ratifier,
      Application.get_env(:crane, :mandate_petition_conflict_arbiter, "operator")
    )
  end

  def min_roster, do: min_roster(@tier)

  def min_roster(tier),
    do:
      Strength.vote_roster_min(
        tier,
        Application.get_env(:crane, :privilege_grant_min_roster, Strength.min_roster(tier))
      )

  @spec direct_conferral(term(), [String.t()]) ::
          :ok | {:error, {:operator_signoff_required, [String.t()]}}
  def direct_conferral(principal, reasons) when is_list(reasons) do
    if Protected.principal?(principal),
      do: :ok,
      else: {:error, {:operator_signoff_required, reasons}}
  end

  @spec grant_reason(map()) :: String.t()
  def grant_reason(attrs) when is_map(attrs) do
    holder = Map.get(attrs, :holder) || Map.get(attrs, "holder")
    action = Map.get(attrs, :action) || Map.get(attrs, "action")

    "a standing privilege for #{inspect(holder)} over #{inspect(action)} is conferred by the operator only — " <>
      "the electorate votes first (Crane.Mandate.PrivilegeGrant.propose/3), then #{ratifier()} ratifies"
  end

  @spec propose(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose(attrs, proposed_by, opts \\ []) when is_map(attrs) and is_binary(proposed_by) do
    with {:ok, privilege} <-
           Privilege.new(Map.put(atomize(attrs), :source, %{type: :pipeline, ref: "pending"})),
         :ok <- Crane.Mandate.Actuator.validate_grant(privilege) do
      grant =
        privilege
        |> Privilege.to_payload()
        |> Map.drop(~w(id source granted_at status uses revoked_at revoked_by revoked_reason))

      subject = %{
        "grant_kind" => "privilege",
        "holder" => privilege.holder,
        "action" => privilege.action,
        "instance" => Jason.encode!(grant["instance"] || %{}),
        "grant_json" => Jason.encode!(grant),
        "summary" =>
          "grant #{privilege.holder} a STANDING privilege (#{privilege.kind}) over '#{privilege.action}' " <>
            "#{inspect(privilege.instance)} — a mandate-bound action it could then take without petitioning"
      }

      open_vote(subject, [privilege.holder | engine_pair(privilege.holder)], proposed_by, opts)
    end
  end

  @spec propose_admission(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose_admission(actor_id, proposed_by, opts \\ [])
      when is_binary(actor_id) and is_binary(proposed_by) do
    case Crane.Governance.Admission.classify(actor_id) do
      %{class: :privileged, reasons: reasons} ->
        subject = %{
          "grant_kind" => "admission",
          "actor" => actor_id,
          "holder" => actor_id,
          "action" => "admit_actor",
          "instance" => Jason.encode!(%{"actor" => actor_id}),
          "privileged_because" => Enum.join(reasons, "; "),
          "summary" =>
            "admit #{actor_id} (shadow → active): " <>
              Enum.join(reasons, "; ") <>
              " — admission puts a dispatchable, agentic actor behind that privilege"
        }

        open_vote(subject, [actor_id | engine_pair(actor_id)], proposed_by, opts)

      %{class: :plain} ->
        {:error, {:not_privileged, actor_id}}
    end
  end

  defp open_vote(subject, beneficiaries, proposed_by, opts) do
    server = Keyword.get(opts, :server, PipelineServer)

    case open_for(subject, server) do
      %Pipeline{} = p ->
        {:ok, already_open(p)}

      nil ->
        excluded = Enum.uniq([proposed_by | beneficiaries] ++ engine_pair(proposed_by))
        tier = Keyword.get(opts, :tier, @tier)

        case regime(excluded, proposed_by, beneficiaries, tier)
             |> roster_required(Keyword.get(opts, :require_roster, false)) do
          {:error, _} = err ->
            err

          {threshold, scope, regime, required} ->
            rat = ratifier()

            subject =
              Map.merge(subject, %{
                "stage" => "vote",
                "proposed_by" => proposed_by,
                "rationale" => to_string(Keyword.get(opts, :rationale, "")),
                "channel" => Keyword.get(opts, :channel),
                "job_id" => Keyword.get(opts, :job_id),
                "ratifier" => rat,
                "electorate" => regime,
                "tier" => to_string(tier),
                "strength_rule" =>
                  Strength.describe_in_force(tier, regime, %{
                    arbiter: scope.descriptor["arbiter"],
                    eligible: length(scope.descriptor["roster"] || [])
                  }),
                "then" =>
                  "a PASSED vote is forwarded to #{rat} for ratification; a failed one never reaches the ratifier"
              })
              |> then(fn s ->
                case Keyword.get(opts, :evidence) do
                  %{} = ev ->
                    Map.merge(s, %{
                      "escalation" => "recurring_to_standing",
                      "evidence_json" => Jason.encode!(ev)
                    })

                  _ ->
                    s
                end
              end)

            case PipelineServer.propose(server, @kind, subject, proposed_by,
                   threshold: threshold,
                   scope: scope
                 ) do
              {:ok, %Pipeline{} = p} ->
                Logger.info(
                  "[privilege-grant] vote #{p.id}: #{proposed_by} proposes #{subject["summary"]} " <>
                    "(#{regime}, required #{required}, #{p.status} at open)"
                )

                if regime == "arbiter" and p.status == :open,
                  do: notify_stage_one_arbiter(p, scope.descriptor)

                emit("privilege_grant_vote_opened", %{
                  pipeline: p.id,
                  grant_kind: subject["grant_kind"],
                  holder: subject["holder"],
                  action: subject["action"],
                  proposed_by: proposed_by,
                  electorate: regime,
                  required: required,
                  roster: scope.descriptor["roster"],
                  ratifier: rat
                })

                {:ok,
                 %{
                   pipeline: p.id,
                   stage: "vote",
                   status: p.status,
                   electorate: regime,
                   required: required,
                   voters: scope.descriptor["roster"] || [],
                   arbiter: scope.descriptor["arbiter"],
                   ratifier: rat,
                   strength_rule: subject["strength_rule"],
                   already_open: false
                 }}

              {:error, _} = err ->
                err
            end
        end
    end
  end

  defp already_open(%Pipeline{} = p) do
    %{
      pipeline: p.id,
      stage: p.subject["stage"],
      status: p.status,
      electorate: p.subject["electorate"],
      required: required_of(p),
      voters: (p.scope && p.scope.descriptor["roster"]) || [],
      arbiter: p.scope && p.scope.descriptor["arbiter"],
      ratifier: p.subject["ratifier"] || ratifier(),
      strength_rule: p.subject["strength_rule"],
      proposed_by: p.subject["proposed_by"] || p.proposed_by,
      already_open: true
    }
  end

  @spec vote_regime([String.t()], String.t(), [String.t()]) :: tuple() | {:error, term()}
  def vote_regime(excluded, proposed_by, beneficiaries),
    do: regime(excluded, proposed_by, beneficiaries, @tier)

  @spec vote_regime([String.t()], String.t(), [String.t()], atom()) :: tuple() | {:error, term()}
  def vote_regime(excluded, proposed_by, beneficiaries, tier),
    do: regime(excluded, proposed_by, beneficiaries, tier)

  defp roster_required({_t, _s, "arbiter", _r}, true) do
    {:error,
     {:electorate_too_small,
      "a standing escalation needs a roster vote; the electorate is below the tier's minimum roster, " <>
        "so it would degrade to a single arbiter — keep petitioning per use until the electorate is large enough"}}
  end

  defp roster_required(regime, _), do: regime

  defp regime(excluded, proposed_by, beneficiaries, tier) do
    roster = electorate(excluded)
    min = min_roster(tier)

    if length(roster) >= min do
      {:quorum, %{required: required}} = threshold = Strength.threshold(tier, length(roster))

      {threshold,
       %{
         descriptor: %{
           "electorate" => "roster",
           "roster" => roster,
           "roster_source" => "global",
           "resolver" => @resolver,
           "excluded" => excluded
         },
         member?: fn a -> a in roster end
       }, "roster", required}
    else
      arbiter = Application.get_env(:crane, :mandate_petition_arbiter, Crane.Principals.responsible())

      cond do
        Protected.principal?(arbiter) or arbiter in [proposed_by | beneficiaries] ->
          {:error,
           {:no_electorate,
            %{
              eligible: length(roster),
              min_roster: min,
              arbiter: arbiter,
              why:
                "the electorate is below the '#{tier}' tier's minimum roster and the only non-operator arbiter " <>
                  "(#{arbiter}) is the proposer or the beneficiary; the operator ratifies a vote and does not stand in for one"
            }}}

        true ->
          {@quorum_of_one,
           %{
             descriptor: %{
               "electorate" => "arbiter",
               "arbiter" => arbiter,
               "roster" => roster,
               "roster_source" => "global",
               "excluded" => excluded
             },
             member?: fn a -> a == arbiter end
           }, "arbiter", 1}
      end
    end
  end

  @spec electorate([String.t()]) :: [String.t()]
  def electorate(excluded) when is_list(excluded) do
    Scope.members(:global)
    |> Enum.reject(&(&1 in excluded or Protected.principal?(&1)))
    |> Enum.uniq()
    |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("privilege_grant.electorate", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("privilege_grant.electorate", {:exit, reason})
      []
  end

  @doc false
  def electorate_ids(%{"excluded" => excluded}) when is_list(excluded),
    do: {:ok, electorate(excluded)}

  def electorate_ids(_descriptor), do: {:ok, electorate([])}

  @spec forward(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def forward(vote_id, opts \\ []) when is_binary(vote_id) do
    server = Keyword.get(opts, :server, PipelineServer)

    with %Pipeline{kind: @kind, subject: %{"stage" => "vote"} = subject} = vote <-
           PipelineServer.get(server, vote_id),
         :ok <- forwardable(vote),
         rat = ratifier(),
         :ok <- ratifier_protected(rat),
         {:ok, _} <- PipelineServer.enact(server, vote_id) do
      tally = Pipeline.tally(vote)
      t = tally_line(vote, tally)

      why =
        "the electorate PASSED #{vote_id} (#{t}); a standing privilege is the operator's to ratify — " <>
          (subject["privileged_because"] || subject["summary"] || "")

      rsubject =
        subject
        |> Map.take(
          ~w(grant_kind actor holder action instance grant_json privileged_because summary rationale channel job_id escalation evidence_json)
        )
        |> Map.merge(%{
          "stage" => "ratification",
          "vote" => vote_id,
          "vote_tally" => t,
          "proposed_by" => subject["proposed_by"] || vote.proposed_by,
          "ratifier" => rat,
          "electorate" => "arbiter",
          "strength_rule" =>
            "the ratifier #{rat} decides alone — a sign-off on a vote the electorate already passed, not a vote"
        })

      case PipelineServer.propose(server, @kind, rsubject, @system,
             threshold: @quorum_of_one,
             scope: %{
               descriptor: %{
                 "arbiter" => rat,
                 "electorate" => "arbiter",
                 "vote" => vote_id,
                 "operator_signoff" => why
               },
               member?: fn a -> a == rat end
             }
           ) do
        {:ok, %Pipeline{} = r} ->
          notify_ratifier(r, rat, why)

          emit("privilege_grant_forwarded", %{
            vote: vote_id,
            ratification: r.id,
            grant_kind: subject["grant_kind"],
            holder: subject["holder"],
            action: subject["action"],
            tally: t,
            ratifier: rat
          })

          Logger.info(
            "[privilege-grant] vote #{vote_id} passed (#{t}) → ratification #{r.id} for #{rat}"
          )

          {:ok, %{vote: vote_id, ratification: r.id, ratifier: rat}}

        {:error, reason} ->
          Logger.error(
            "[privilege-grant] vote #{vote_id} enacted but the ratification could not be opened: #{inspect(reason)}"
          )

          emit("privilege_grant_forward_failed", %{vote: vote_id, reason: inspect(reason)})
          {:error, {:ratification_not_opened, reason}}
      end
    else
      nil -> {:error, :not_found}
      %Pipeline{kind: @kind} -> {:error, :not_a_vote}
      %Pipeline{} -> {:error, :not_a_privilege_grant}
      {:error, _} = err -> err
    end
  end

  defp forwardable(%Pipeline{status: :passed, enacted_at: nil}), do: :ok

  defp forwardable(%Pipeline{enacted_at: at}) when not is_nil(at),
    do: {:error, :already_forwarded}

  defp forwardable(%Pipeline{status: status}), do: {:error, {:not_passed, status}}

  defp ratifier_protected(rat) do
    if Protected.principal?(rat), do: :ok, else: {:error, {:ratifier_not_protected, rat}}
  end

  @spec enact(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def enact(ratification_id, opts \\ []) when is_binary(ratification_id) do
    server = Keyword.get(opts, :server, PipelineServer)

    with %Pipeline{kind: @kind, subject: %{"stage" => "ratification"} = subject} = p <-
           PipelineServer.get(server, ratification_id),
         :ok <- enactable(p),
         {:ok, applied} <- apply_grant(p, subject, opts) do
      case PipelineServer.enact(server, ratification_id) do
        {:ok, _} ->
          emit("privilege_grant_enacted", %{
            ratification: ratification_id,
            vote: subject["vote"],
            grant_kind: subject["grant_kind"],
            holder: subject["holder"],
            action: subject["action"],
            ratified_by: subject["ratifier"],
            applied: Crane.JsonSafe.sanitize(applied)
          })

          Logger.info(
            "[privilege-grant] #{ratification_id} ratified by #{subject["ratifier"]}: #{subject["summary"]}"
          )

          {:ok, Map.merge(applied, %{ratification: ratification_id, vote: subject["vote"]})}

        {:error, reason} ->
          unmint(applied, reason, opts)
          {:error, {:enact_failed, reason}}
      end
    else
      nil -> {:error, :not_found}
      %Pipeline{kind: @kind} -> {:error, :not_a_ratification}
      %Pipeline{} -> {:error, :not_a_privilege_grant}
      {:error, _} = err -> err
    end
  end

  defp enactable(%Pipeline{status: :passed, enacted_at: nil}), do: :ok
  defp enactable(%Pipeline{enacted_at: at}) when not is_nil(at), do: {:error, :already_enacted}
  defp enactable(%Pipeline{status: status}), do: {:error, {:not_ratified, status}}

  defp apply_grant(%Pipeline{id: id}, %{"grant_kind" => "privilege", "grant_json" => json}, opts) do
    registry = Keyword.get(opts, :registry, PrivilegeRegistry)

    with {:ok, grant} <- Jason.decode(json),
         {:ok, %Privilege{} = g} <-
           Privilege.from_payload(Map.put(grant, "source", %{"type" => "pipeline", "ref" => id})),
         {:ok, privilege} <-
           PrivilegeRegistry.grant(registry, %{
             action: g.action,
             instance: g.instance,
             holder: g.holder,
             channels: g.channels,
             audit: g.audit,
             kind: g.kind,
             bounds: g.bounds,
             excludes: g.excludes,
             repeat: g.repeat,
             expected_rate: g.expected_rate,
             purpose: g.purpose,
             source: g.source,
             note: g.note
           }) do
      {:ok, %{privilege: privilege.id, holder: privilege.holder, action: privilege.action}}
    else
      {:error, _} = err -> err
      other -> {:error, {:bad_grant, other}}
    end
  end

  defp apply_grant(
         %Pipeline{id: id},
         %{"grant_kind" => "admission", "actor" => actor} = subject,
         _opts
       ) do
    rat = subject["ratifier"] || ratifier()

    case Crane.Governance.Admission.admit(actor, rat,
           reason:
             "ratified by #{rat} on #{id} after vote #{subject["vote"]} (#{subject["vote_tally"]}): " <>
               (subject["rationale"] || ""),
           on_behalf_of: subject["proposed_by"],
           channel: nil,
           job_id: subject["job_id"]
         ) do
      {:ok, r} -> {:ok, %{actor: actor, admitted: r.admitted, via: r.via}}
      {:error, _} = err -> err
    end
  end

  defp apply_grant(_p, subject, _opts),
    do: {:error, {:bad_ratification_subject, Map.keys(subject)}}

  defp unmint(%{privilege: pid}, reason, opts) do
    PrivilegeRegistry.revoke(
      Keyword.get(opts, :registry, PrivilegeRegistry),
      pid,
      @system,
      "enact failed: #{inspect(reason)}"
    )
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp unmint(_applied, _reason, _opts), do: :ok

  @spec ratify(String.t(), String.t(), keyword()) :: {:ok, Pipeline.t()} | {:error, term()}
  def ratify(ratification_id, by, opts \\ []), do: decide(ratification_id, by, :assent, opts)

  @spec decline(String.t(), String.t(), keyword()) :: {:ok, Pipeline.t()} | {:error, term()}
  def decline(ratification_id, by, opts \\ []), do: decide(ratification_id, by, :dissent, opts)

  defp decide(ratification_id, by, stance, opts) do
    server = Keyword.get(opts, :server, PipelineServer)

    case PipelineServer.get(server, ratification_id) do
      %Pipeline{kind: @kind, subject: %{"stage" => "ratification"} = subject} ->
        case PipelineServer.position(
               server,
               ratification_id,
               by,
               stance,
               Keyword.take(opts, [:defense, :reason]) |> as_defense()
             ) do
          {:ok, %Pipeline{status: :rejected} = p} ->
            emit("privilege_grant_declined", %{
              ratification: ratification_id,
              vote: subject["vote"],
              grant_kind: subject["grant_kind"],
              holder: subject["holder"],
              action: subject["action"],
              declined_by: by,
              reason: Keyword.get(opts, :reason) || Keyword.get(opts, :defense)
            })

            {:ok, p}

          other ->
            other
        end

      nil ->
        {:error, :not_found}

      %Pipeline{} ->
        {:error, :not_a_ratification}
    end
  end

  defp as_defense(opts) do
    case Keyword.get(opts, :defense) || Keyword.get(opts, :reason) do
      nil -> []
      d -> [defense: to_string(d)]
    end
  end

  @spec on_pipeline_passed(term()) :: :ok
  def on_pipeline_passed(%Pipeline{
        kind: @kind,
        status: :passed,
        id: id,
        subject: %{"stage" => stage}
      }) do
    spawn(fn ->
      outcome =
        try do
          case stage do
            "vote" -> forward(id)
            "ratification" -> enact(id)
            _ -> {:error, {:unknown_stage, stage}}
          end
        rescue
          e -> {:error, {:raised, Exception.message(e)}}
        catch
          :exit, reason -> {:error, {:exit, reason}}
        end

      case outcome do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning("[privilege-grant] on_passed for #{id} (#{stage}): #{inspect(reason)}")
      end
    end)

    :ok
  end

  def on_pipeline_passed(_), do: :ok

  @spec tick(keyword()) :: %{
          required(:forwarded | :enacted | :withdrawn | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick(opts \\ []) do
    server = Keyword.get(opts, :server, PipelineServer)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    ttl = Application.get_env(:crane, :mandate_petition_stale_seconds, 7 * 24 * 3600)

    mine = Enum.filter(PipelineServer.list(server), &(&1.kind == @kind))

    forwarded =
      mine
      |> Enum.filter(
        &(&1.status == :passed and is_nil(&1.enacted_at) and &1.subject["stage"] == "vote")
      )
      |> Enum.count(&match?({:ok, _}, forward(&1.id, server: server)))

    enacted =
      mine
      |> Enum.filter(
        &(&1.status == :passed and is_nil(&1.enacted_at) and &1.subject["stage"] == "ratification")
      )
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
            "system:privilege-grant-ttl",
            "no resolution within #{ttl}s (automatic withdrawal window)"
          )
        )
      end)

    %{examined: length(mine), forwarded: forwarded, enacted: enacted, withdrawn: withdrawn}
  rescue
    e ->
      Logger.warning("[privilege-grant] tick failed: #{Exception.message(e)}")
      %{forwarded: 0, enacted: 0, withdrawn: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[privilege-grant] tick exited: #{inspect(reason)}")
      %{forwarded: 0, enacted: 0, withdrawn: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  @spec open_for(map(), GenServer.server()) :: Pipeline.t() | nil
  def open_for(subject, server \\ PipelineServer) when is_map(subject) do
    PipelineServer.list(server)
    |> Enum.find(fn
      %Pipeline{kind: @kind, status: :open, subject: s} -> same_grant?(s, subject)
      _ -> false
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec open_admission(String.t(), GenServer.server()) :: Pipeline.t() | nil
  def open_admission(actor_id, server \\ PipelineServer) when is_binary(actor_id),
    do: open_for(%{"grant_kind" => "admission", "actor" => actor_id}, server)

  @spec ratification_of(String.t(), GenServer.server()) :: Pipeline.t() | nil
  def ratification_of(vote_id, server \\ PipelineServer) when is_binary(vote_id) do
    PipelineServer.list(server)
    |> Enum.find(fn
      %Pipeline{kind: @kind, subject: %{"stage" => "ratification", "vote" => v}} -> v == vote_id
      _ -> false
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp same_grant?(%{"grant_kind" => "admission", "actor" => a}, %{
         "grant_kind" => "admission",
         "actor" => b
       }),
       do: a == b

  defp same_grant?(%{"grant_kind" => "privilege"} = s, %{"grant_kind" => "privilege"} = t),
    do:
      s["holder"] == t["holder"] and s["action"] == t["action"] and s["instance"] == t["instance"]

  defp same_grant?(_, _), do: false

  defp notify_ratifier(%Pipeline{id: id, subject: subject}, rat, why) do
    decide =
      "as #{rat} — over RPC, Crane.Mandate.PrivilegeGrant.ratify(\"#{id}\", \"#{rat}\") to grant or " <>
        "Crane.Mandate.PrivilegeGrant.decline(\"#{id}\", \"#{rat}\", reason: \"…\") to decline " <>
        "(equivalently PipelineServer.position(PipelineServer, \"#{id}\", \"#{rat}\", :assent | :dissent))"

    ask =
      "#{subject["proposed_by"]} proposed: #{subject["summary"]}. The electorate passed it on #{subject["vote"]} " <>
        "(#{subject["vote_tally"]}). Why: #{subject["rationale"]}" <> evidence_line(subject)

    if Protected.principal?(rat) do
      Crane.AddressBoard.create(%{
        "title" =>
          "Ratify or decline: #{subject["grant_kind"]} for #{subject["holder"]} (#{subject["action"]})",
        "role" => "user",
        "channel" => "cron",
        "status" => "pending",
        "priority" => "normal",
        "source_id" => "privilege-grant:#{id}",
        "context" =>
          ask <>
            " You are asked because: #{why}. Your sign-off is a check on top of the vote — a declined grant " <>
            "stays ungranted; it lapses by itself if left.",
        "next_step" => "Decide pipeline #{id}: " <> decide,
        "tags" => ["crane", "governance", "privilege-grant"]
      })
    end

    Crane.Attention.blocked(%{
      question:
        "Privilege grant #{id} awaits ratification: " <>
          ask <> " You are asked because: #{why}. Decide " <> decide <> ".",
      context: %{pipeline_id: id, holder: subject["holder"], action: subject["action"]},
      to: rat
    })

    :ok
  rescue
    e ->
      Logger.warning(
        "[privilege-grant] ratifier notification for #{id} failed (non-fatal): #{Exception.message(e)}"
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning(
        "[privilege-grant] ratifier notification for #{id} exited (non-fatal): #{inspect(reason)}"
      )

      :ok
  end

  defp notify_stage_one_arbiter(%Pipeline{id: id, subject: subject}, %{"arbiter" => arbiter}) do
    Crane.Attention.blocked(%{
      question:
        "Privilege-grant vote #{id} (electorate too small for a roster vote, you arbitrate stage one): " <>
          "#{subject["summary"]}. Why: #{subject["rationale"]}. " <>
          Crane.Attention.decide_hint(id, arbiter) <>
          " A pass is forwarded to #{subject["ratifier"]} to ratify.",
      context: %{pipeline_id: id, holder: subject["holder"], action: subject["action"]},
      to: arbiter
    })

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp notify_stage_one_arbiter(_p, _descriptor), do: :ok

  defp evidence_line(%{"evidence_json" => json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, ev} ->
        " Recurrence evidence (#{ev["rule_text"]}): #{ev["occasions"]} occasions on #{ev["distinct_days"]} days " <>
          "(#{ev["first"]} → #{ev["last"]}); jobs #{Enum.join(Enum.take(ev["jobs"] || [], 8), ", ")}."

      _ ->
        ""
    end
  end

  defp evidence_line(_), do: ""

  defp tally_line(
         %Pipeline{threshold: {:quorum, %{rule: rule, required: required}}, scope: scope},
         t
       ) do
    "#{t.assent} assent / #{t.dissent} dissent / #{t.abstain} abstain of #{length((scope && scope.descriptor["roster"]) || [])} eligible, " <>
      "rule #{rule}, required #{required}"
  end

  defp tally_line(_p, t), do: "#{t.assent} assent / #{t.dissent} dissent / #{t.abstain} abstain"

  defp required_of(%Pipeline{threshold: {:quorum, %{required: n}}}), do: n
  defp required_of(_), do: 1

  defp engine_pair(id) when is_binary(id) do
    case String.split(id, ":engine") do
      [base, ""] -> [base]
      _ -> [id <> ":engine"]
    end
  end

  defp atomize(attrs) do
    Map.new(attrs, fn
      {k, v} when is_binary(k) -> {String.to_existing_atom(k), v}
      {k, v} -> {k, v}
    end)
  rescue
    _ -> attrs
  end

  defp stale?(proposed_at, now, ttl) when is_binary(proposed_at) do
    case DateTime.from_iso8601(proposed_at) do
      {:ok, at, _} -> DateTime.diff(now, at, :second) > ttl
      _ -> false
    end
  end

  defp stale?(_, _, _), do: false

  defp emit(type, payload) do
    emitter = Application.get_env(:crane, :admission_emitter, &Crane.EventLog.append/3)
    emitter.(@stream, type, Crane.JsonSafe.sanitize(payload))
    :ok
  rescue
    e ->
      Logger.warning("[privilege-grant] #{type} record failed: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[privilege-grant] #{type} record failed: #{inspect(reason)}")
      :ok
  end
end
