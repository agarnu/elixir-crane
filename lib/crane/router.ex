# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Router do
  use Plug.Router
  require Logger
  plug(Crane.Plugs.NetworkOrigin)

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason,
    body_reader: {Crane.Mcp.RawBodyReader, :read_body, []}
  )

  plug(:match)
  plug(:dispatch)

  alias Crane.{EmbeddingServer, ExpertiseDirectoryServer}

  post "/embed" do
    text = conn.body_params["text"] || ""

    case EmbeddingServer.embed_document(text) do
      {:ok, vec} ->
        json(conn, 200, %{ok: true, embedding: vec, dims: length(vec), prefix: "search_document"})

      {:error, r} ->
        json(conn, 503, %{ok: false, error: inspect(r)})
    end
  end

  post "/embed/query" do
    text = conn.body_params["text"] || ""

    case EmbeddingServer.embed_query(text) do
      {:ok, vec} ->
        json(conn, 200, %{ok: true, embedding: vec, dims: length(vec), prefix: "search_query"})

      {:error, r} ->
        json(conn, 503, %{ok: false, error: inspect(r)})
    end
  end

  get "/actors" do
    json(conn, 200, %{actors: ExpertiseDirectoryServer.list_actors()})
  end

  get "/actors/route" do
    capability = conn.query_params["capability"] || ""
    from = conn.query_params["from"]
    opts = if from, do: [from: from], else: []
    result = ExpertiseDirectoryServer.route(capability, opts)

    case result do
      {:connection, id} -> json(conn, 200, %{found: true, via: "connection", actor_id: id})
      {:neighborhood, id} -> json(conn, 200, %{found: true, via: "neighborhood", actor_id: id})
      {:directory, id} -> json(conn, 200, %{found: true, via: "directory", actor_id: id})
      {:not_found} -> json(conn, 404, %{found: false, action: "spawn"})
    end
  end

  get "/actors/votes" do
    tally = ExpertiseDirectoryServer.vote_tally()

    merge_results =
      tally
      |> Enum.filter(fn {initiative, info} ->
        info.passed and not info.enacted and
          (String.starts_with?(initiative, "merge:") or String.starts_with?(initiative, "demote:"))
      end)
      |> Enum.map(fn {initiative, _info} ->
        execute_governance_initiative(initiative)
      end)

    json(conn, 200, %{votes: tally, auto_merges: merge_results})
  end

  get "/actors/reload" do
    {:ok, count} = ExpertiseDirectoryServer.reload_directory()
    json(conn, 200, %{ok: true, loaded: count})
  end

  get "/actors/:id" do
    case ExpertiseDirectoryServer.get_soul(id) do
      nil ->
        json(conn, 404, %{error: "actor not found"})

      soul ->
        json(conn, 200, %{
          id: id,
          soul: soul,
          credibility: ExpertiseDirectoryServer.get_all_credibility(id),
          agency_granted: ExpertiseDirectoryServer.tally_agency(id),
          versions: ExpertiseDirectoryServer.list_versions(id)
        })
    end
  end

  get "/credibility/replay" do
    report = ExpertiseDirectoryServer.credibility_replay_report()
    json(conn, 200, Map.delete(report, :replayed_table))
  end

  get "/actors/:id/versions" do
    json(conn, 200, ExpertiseDirectoryServer.list_versions(id))
  end

  get "/actors/:id/notebook" do
    json(conn, 200, %{
      actor_id: id,
      path: Crane.ActorNotebook.path_for(id),
      stats: Crane.ActorNotebook.stats(id),
      entries: Crane.ActorNotebook.entries(id)
    })
  end

  get "/notebooks" do
    notebooks =
      for id <- Crane.ActorNotebook.actors_with_notebooks() do
        %{actor_id: id, stats: Crane.ActorNotebook.stats(id)}
      end

    json(conn, 200, %{notebooks: notebooks})
  end

  post "/actors/:id/notebook/settle" do
    with {:ok, who} <- principal_identity(conn, "notebook", "notebook_settle") do
      b = conn.body_params
      str = fn v -> if is_binary(v), do: String.trim(v), else: "" end
      entry_id = str.(b["entry_id"])
      note = str.(b["note"])
      meta = %{by: tag_writer(who, b["session"])}
      live = Crane.ActorNotebook.entries(id)

      result =
        cond do
          entry_id == "" or note == "" ->
            {:invalid, "entry_id and note are required"}

          b["op"] == "supersede" ->
            by_id = str.(b["superseded_by"])

            cond do
              by_id == entry_id ->
                {:invalid, "an entry cannot supersede itself"}

              not Enum.any?(live, &(&1["id"] == by_id)) ->
                {:invalid, "superseded_by must name a live entry of #{id}'s notebook"}

              true ->
                Crane.ActorNotebook.supersede(id, entry_id, by_id, note, meta)
            end

          b["op"] == "retract" ->
            Crane.ActorNotebook.retract(id, entry_id, note, meta)

          b["op"] == "expire" ->
            Crane.ActorNotebook.expire(id, entry_id, note, meta)

          true ->
            {:invalid, "op must be one of supersede | retract | expire"}
        end

      case result do
        {:ok, entry} ->
          json(conn, 200, %{ok: true, entry: entry, shown_in_blocks: false})

        {:invalid, why} ->
          json(conn, 422, %{ok: false, error: why})

        {:error, :not_found} ->
          json(conn, 404, %{ok: false, error: "no entry #{inspect(entry_id)} in #{id}'s notebook"})

        {:error, status} when is_atom(status) ->
          json(conn, 409, %{ok: false, error: to_string(status)})
      end
    end
  end

  get "/priors" do
    evidence = Crane.Priors.Evidence.rows()

    priors =
      Enum.map(Crane.Priors.all(), fn p ->
        p
        |> Map.delete("anchors")
        |> Map.put(
          "anchors",
          Enum.map(
            p["anchors"] || [],
            &%{job_id: &1["job_id"], chars: String.length(&1["text"] || "")}
          )
        )
        |> then(
          &if(p["verification"] == "verified",
            do: &1,
            else: Map.put(&1, "evidence", Crane.Priors.Evidence.tally(p["id"], evidence))
          )
        )
      end)

    json(conn, 200, %{
      enabled: Crane.Priors.enabled?(),
      path: Crane.Priors.path(),
      seed_dir: Crane.Priors.seed_dir(),
      thresholds: Crane.Priors.thresholds(),
      evidence_thresholds: Crane.Priors.Evidence.thresholds(),
      count: length(priors),
      by_verification: Enum.frequencies_by(priors, & &1["verification"]),
      priors: priors
    })
  end

  post "/priors/match" do
    case conn.body_params["goal"] do
      goal when is_binary(goal) and goal != "" ->
        {selected, meta} = Crane.Priors.relevant(goal)

        json(conn, 200, %{
          query: Crane.Priors.query_text(goal) |> String.slice(0, 300),
          semantic: meta[:semantic] == true,
          considered: meta[:considered] || 0,
          selected:
            Enum.map(
              selected,
              &%{
                id: &1.prior["id"],
                matched_on: &1.matched_on,
                score: &1.score,
                anchor: &1.anchor
              }
            ),
          block: Crane.Priors.block(selected)
        })

      _ ->
        json(conn, 422, %{error: "body must carry a non-empty \"goal\" string"})
    end
  end

  post "/priors" do
    with {:ok, who} <- principal_identity(conn, "priors", "prior_add") do
      replaced =
        if is_binary(conn.body_params["supersedes"]),
          do: Crane.Priors.get(conn.body_params["supersedes"])

      case Crane.Priors.add(conn.body_params, by: who) do
        {:ok, prior} ->
          Crane.Priors.Evidence.close_surfaced(replaced)

          json(conn, 201, %{
            ok: true,
            prior: Map.delete(prior, "anchors"),
            anchors: Enum.map(prior["anchors"], & &1["job_id"])
          })

        {:duplicate, prior} ->
          json(conn, 200, %{ok: true, duplicate: true, prior: Map.delete(prior, "anchors")})

        {:error, {:unresolved_anchors, bad}} ->
          json(conn, 422, %{ok: false, error: "unresolved anchors", anchors: bad})

        {:error, reason} ->
          json(conn, 422, %{ok: false, error: prior_error(reason)})
      end
    end
  end

  post "/priors/:id/retract" do
    with {:ok, who} <- principal_identity(conn, "priors", "prior_retract") do
      before = Crane.Priors.get(id)

      case Crane.Priors.retract(id, conn.body_params["note"], by: who) do
        {:ok, prior} ->
          Crane.Priors.Evidence.close_surfaced(before)
          json(conn, 200, %{ok: true, id: prior["id"], status: prior["status"]})

        {:error, :not_found} ->
          json(conn, 404, %{ok: false, error: "no active prior #{id}"})

        {:error, reason} ->
          json(conn, 500, %{ok: false, error: prior_error(reason)})
      end
    end
  end

  post "/priors/:id/verification" do
    with {:ok, who} <- principal_identity(conn, "priors", "prior_verification") do
      before = Crane.Priors.get(id)
      v = conn.body_params["verification"]

      case Crane.Priors.set_verification(id, v, conn.body_params["note"],
             by: who,
             hold_reason: conn.body_params["hold_reason"]
           ) do
        {:ok, prior} ->
          if v in ["verified", "untested"], do: Crane.Priors.Evidence.close_surfaced(before)
          json(conn, 200, %{ok: true, id: prior["id"], verification: prior["verification"]})

        {:error, :not_found} ->
          json(conn, 404, %{ok: false, error: "no active prior #{id}"})

        {:error, reason} ->
          json(conn, 422, %{ok: false, error: prior_error(reason)})
      end
    end
  end

  get "/actors/:id/bulletin" do
    json(conn, 200, %{
      actor_id: id,
      path: Crane.ActorBulletin.path_for(id),
      stats: Crane.ActorBulletin.stats(id),
      correspondents: Crane.ActorBulletin.correspondents(id),
      messages: Crane.ActorBulletin.entries(id)
    })
  end

  get "/actors/:id/branch/:branch" do
    case ExpertiseDirectoryServer.read_branch(id, branch) do
      {:ok, body} -> json(conn, 200, %{actor_id: id, branch: branch, body: body})
      {:error, _} -> json(conn, 404, %{error: "branch not found"})
    end
  end

  post "/actors/:id/upstream" do
    case authorize(conn, ["operator", "engineer"]) do
      :missing ->
        Crane.Audit.log("engineer", "soul_upstream_push_denied", %{
          actor_id: id,
          token_present: false
        })

        json(conn, 401, %{error: "missing bearer token"})

      auth ->
        if match?({:ok, _}, auth) do
          {:ok, who} = auth
          content = conn.body_params["content"]
          source = "push:" <> (conn.body_params["source"] || who)

          if is_binary(content) do
            push_opts = [
              source: source,
              create: conn.body_params["create"] == true,
              pushed_by: who,
              door: :operator_push,
              operator?: true,
              basis: "bearer",
              admit: conn.body_params["admit"] != false,
              acceptance_goal: conn.body_params["acceptance_goal"],
              acceptance_expect: conn.body_params["acceptance_expect"]
            ]

            case Crane.SoulUpstream.push(id, content, push_opts) do
              {:ok, :unchanged} ->
                json(conn, 200, %{ok: true, actor_id: id, result: "unchanged"})

              {:ok, :already_staged} ->
                json(conn, 200, %{ok: true, actor_id: id, result: "already_staged"})

              {:ok, %{created: outcome, decision: decision}} ->
                json(conn, 200, Crane.JsonSafe.sanitize(soul_created_view(id, outcome, decision)))

              {:ok, %{vote: vote}} ->
                json(
                  conn,
                  200,
                  Crane.JsonSafe.sanitize(%{
                    ok: true,
                    actor_id: id,
                    result: "decision_open",
                    decision: vote
                  })
                )

              {:ok, staged} ->
                json(conn, 200, %{
                  ok: true,
                  actor_id: id,
                  result: "staged",
                  sha: staged.sha,
                  summary: staged.summary
                })

              {:error, {:unknown_actor, _}} ->
                json(conn, 404, %{
                  ok: false,
                  error: "unknown actor",
                  hint: "to CREATE it from this soul, push with \"create\": true"
                })

              {:error, {:soul, problems}} ->
                json(conn, 400, %{
                  ok: false,
                  error: "the soul cannot be created as pushed",
                  problems: problems
                })

              {:error, reason} ->
                json(conn, 400, %{ok: false, error: inspect(reason)})
            end
          else
            json(conn, 400, %{ok: false, error: "content (the whole soul.md text) is required"})
          end
        else
          Crane.Audit.log("engineer", "soul_upstream_push_denied", %{
            actor_id: id,
            token_present: true
          })

          json(conn, 403, %{error: "not allowed"})
        end
    end
  end

  put "/actors/:id/roles/:name" do
    role_doc_operator(conn, id, "role_doc_put_denied", fn by ->
      attrs = %{
        body: conn.body_params["content"],
        purpose: conn.body_params["purpose"],
        by: by,
        door: :operator
      }

      case Crane.ActorRole.write(Crane.ExpertiseDirectoryServer.actors_root(), id, name, attrs) do
        {:ok, w} ->
          json(conn, 200, %{
            ok: true,
            actor_id: id,
            name: name,
            replaced: w.replaced?,
            chars: w.chars,
            sha: w.sha,
            max_chars: Crane.ActorRole.max_chars(),
            standing: name == Crane.ActorRole.standing_name()
          })

        {:error, reason} ->
          role_doc_refused(conn, reason)
      end
    end)
  end

  delete "/actors/:id/roles/:name" do
    role_doc_operator(conn, id, "role_doc_delete_denied", fn by ->
      case Crane.ActorRole.remove(
             Crane.ExpertiseDirectoryServer.actors_root(),
             id,
             name,
             by,
             :operator
           ) do
        {:ok, _} -> json(conn, 200, %{ok: true, actor_id: id, name: name, removed: true})
        {:error, reason} -> role_doc_refused(conn, reason)
      end
    end)
  end

  get "/actors/:id/roles" do
    role_doc_operator(conn, id, "role_doc_list_denied", fn _by ->
      docs =
        Crane.ExpertiseDirectoryServer.actors_root()
        |> Crane.ActorRole.documents(id)
        |> Enum.map(
          &%{
            name: &1.name,
            source: &1.fields["source"],
            written_at: &1.fields["written_at"],
            chars: &1.chars,
            content: &1.content?
          }
        )

      json(conn, 200, %{
        ok: true,
        actor_id: id,
        documents: docs,
        shared: Crane.ActorRole.shared_names(),
        caps: %{max_chars: Crane.ActorRole.max_chars(), max_files: Crane.ActorRole.max_files()}
      })
    end)
  end

  defp role_doc_operator(conn, id, denied_event, fun) do
    case authorize(conn, ["operator", "engineer"]) do
      :missing ->
        Crane.Audit.log("engineer", denied_event, %{actor_id: id, token_present: false})
        json(conn, 401, %{error: "missing bearer token"})

      {:ok, who} ->
        if Crane.ExpertiseDirectoryServer.get_soul(id) == nil,
          do: json(conn, 404, %{ok: false, error: "unknown actor"}),
          else: fun.(who)

      _ ->
        Crane.Audit.log("engineer", denied_event, %{actor_id: id, token_present: true})
        json(conn, 403, %{error: "not allowed"})
    end
  end

  defp role_doc_refused(conn, reason) do
    {status, error} =
      case reason do
        {:shared_name, n} ->
          {409, "#{n} is a shared-library role (upstream-only, priv/roles)"}

        {:declares_group_scope, n} ->
          {409, "#{n} declares group_scope and is not rewritten through this door"}

        {:too_long, n, max} ->
          {413, "content is #{n} characters; the cap is #{max} (refused, not cut)"}

        {:too_many, n, max} ->
          {409, "this would be role document #{n}; the cap is #{max}"}

        {:flagged, findings} ->
          {422, "flagged by the skill guard: " <> Enum.map_join(findings, ", ", & &1.label)}

        :body_has_frontmatter ->
          {400,
           "content starts with '---': send only the body, the frontmatter is written by code"}

        :empty_body ->
          {400, "content (the body text) is required; DELETE removes a document"}

        {:bad_purpose, why} ->
          {400, "purpose must be one line of at most 200 characters (#{inspect(why)})"}

        :invalid_name ->
          {400, "name must be a bare file stem"}

        :invalid_actor ->
          {400, "actor id is not a valid stem"}

        :not_found ->
          {404, "no such role document"}

        other ->
          {400, inspect(other)}
      end

    json(conn, status, %{ok: false, error: error})
  end

  get "/actors/upstream/pending" do
    json(conn, 200, %{pending: Crane.SoulUpstream.pending(), config: Crane.SoulUpstream.config()})
  end

  post "/actors/:id/register" do
    soul = conn.body_params["soul"] || %{}
    ExpertiseDirectoryServer.register(id, soul)
    json(conn, 200, %{ok: true, actor_id: id})
  end

  post "/actors/interaction" do
    a = conn.body_params["actor_a"] || ""
    b = conn.body_params["actor_b"] || ""
    ExpertiseDirectoryServer.record_interaction(a, b)
    json(conn, 200, %{ok: true})
  end

  post "/actors/:id/outcome" do
    outcome =
      case conn.body_params["outcome"] do
        "success" -> :success
        "failure" -> :failure
        "partial" -> :partial
        _ -> :partial
      end

    domain = conn.body_params["domain"]
    ExpertiseDirectoryServer.record_outcome(id, domain, outcome)
    json(conn, 200, %{ok: true})
  end

  get "/channel/standing-media" do
    json(conn, 200, Crane.Channels.StandingMedia.status())
  end

  get "/operator/switches" do
    json(conn, 200, %{ok: true, switches: Crane.Permissions.Switches.snapshot()})
  end

  post "/operator/switches/:name" do
    with {:ok, who} <- principal_identity(conn, "governance", "switch_set") do
      case Crane.Permissions.Switches.set(name, conn.body_params["state"],
             by: who,
             reason: conn.body_params["reason"]
           ) do
        {:ok, result} ->
          json(conn, 200, Map.put(result, :ok, true))

        {:error, :unknown_switch} ->
          json(conn, 404, %{ok: false, error: "unknown switch #{inspect(name)}"})

        {:error, :bad_state} ->
          json(conn, 400, %{ok: false, error: "state must be on|off"})

        {:error, reason} ->
          json(conn, 503, %{ok: false, error: inspect(reason)})
      end
    end
  end

  post "/operator/switches/:name/jobs/:job_id" do
    with {:ok, _who} <- principal_identity(conn, "governance", "switch_job_override") do
      case Crane.Permissions.Switches.set_job_override(job_id, name, conn.body_params["state"]) do
        :ok ->
          json(conn, 200, %{
            ok: true,
            job_id: job_id,
            switch: name,
            state: conn.body_params["state"]
          })

        {:error, :unknown_switch} ->
          json(conn, 404, %{ok: false, error: "unknown switch #{inspect(name)}"})

        {:error, :no_such_job} ->
          json(conn, 404, %{ok: false, error: "no such job #{inspect(job_id)}"})

        {:error, reason} ->
          json(conn, 400, %{ok: false, error: inspect(reason)})
      end
    end
  end

  get "/operator/profile-grants" do
    json(conn, 200, Map.put(Crane.Vendor.ProfileGrant.status(), :ok, true))
  end

  get "/governance/code-proposals" do
    json(conn, 200, %{ok: true, proposals: Crane.Governance.CodeProposal.list()})
  end

  get "/governance/code-proposals/:id" do
    case Crane.Governance.CodeProposal.fetch(id) do
      {:ok, p} -> json(conn, 200, %{ok: true, proposal: p})
      {:error, :not_found} -> json(conn, 404, %{ok: false, error: "not found"})
    end
  end

  post "/governance/code-proposals/:id/ratify" do
    with {:ok, who} <- principal_identity(conn, "governance", "code_proposal_ratify") do
      case Crane.Governance.CodeProposal.ratify(id, conn.body_params["by"] || "", relayed_by: who) do
        {:ok, p} ->
          json(conn, 200, %{ok: true, proposal: Crane.Governance.CodeProposal.summary(p)})

        {:error, {:wrong_status, "held", _} = reason} ->
          json(conn, 403, %{
            ok: false,
            error: inspect(reason),
            hint:
              "held by a reviewer's dissent; to ratify over it, POST /governance/code-proposals/#{id}/ratify-over-dissent " <>
                "with \"by\" and an optional \"reason\" (recorded as an override), or /reject it"
          })

        {:error, reason} ->
          json(conn, 403, %{ok: false, error: inspect(reason)})
      end
    end
  end

  post "/governance/code-proposals/:id/ratify-over-dissent" do
    with {:ok, who} <- principal_identity(conn, "governance", "code_proposal_ratify_over_dissent") do
      case Crane.Governance.CodeProposal.ratify_over_dissent(id, conn.body_params["by"] || "",
             relayed_by: who,
             reason: conn.body_params["reason"]
           ) do
        {:ok, p} ->
          json(conn, 200, %{ok: true, proposal: Crane.Governance.CodeProposal.summary(p)})

        {:error, reason} ->
          json(conn, 403, %{ok: false, error: inspect(reason)})
      end
    end
  end

  get "/governance/code-ladder" do
    json(conn, 200, %{
      ok: true,
      ladder: Crane.Code.Ladder.summary(Crane.Governance.CodeProposal.list())
    })
  end

  post "/governance/code-proposals/:id/mentor" do
    with {:ok, who} <- principal_identity(conn, "governance", "code_proposal_mentor_verdict") do
      b = conn.body_params

      opts =
        [revisions: b["revisions"], notes: b["notes"], series: b["series"], plant: b["plant"]]
        |> Enum.reject(fn {_, v} -> is_nil(v) end)
        |> then(
          &if(Map.has_key?(b, "claims_match"),
            do: [{:claims_match, b["claims_match"]} | &1],
            else: &1
          )
        )

      case Crane.Governance.CodeProposal.mentor_verdict(id, who, b["verdict"] || "", opts) do
        {:ok, p} ->
          json(conn, 200, %{ok: true, proposal: Crane.Governance.CodeProposal.summary(p)})

        {:error, :not_found} ->
          json(conn, 404, %{ok: false, error: "not found"})

        {:error, reason} ->
          json(conn, 422, %{ok: false, error: inspect(reason)})
      end
    end
  end

  post "/governance/code-proposals/:id/shadow-verdict" do
    with {:ok, who} <- principal_identity(conn, "governance", "code_proposal_shadow_verdict") do
      b = conn.body_params

      opts =
        Enum.reject([notes: b["notes"], job: b["job"], recorded_by: who], fn {_, v} ->
          is_nil(v)
        end)

      judge = if is_binary(b["judge"]), do: b["judge"], else: ""

      case Crane.Governance.CodeProposal.shadow_verdict(id, judge, b["verdict"] || "", opts) do
        {:ok, p} ->
          json(conn, 200, %{ok: true, proposal: Crane.Governance.CodeProposal.summary(p)})

        {:error, :not_found} ->
          json(conn, 404, %{ok: false, error: "not found"})

        {:error, reason} ->
          json(conn, 422, %{ok: false, error: inspect(reason)})
      end
    end
  end

  post "/governance/code-proposals/:id/reject" do
    with {:ok, who} <- principal_identity(conn, "governance", "code_proposal_reject") do
      case Crane.Governance.CodeProposal.reject(id, conn.body_params["by"] || "",
             reason: conn.body_params["reason"],
             relayed_by: who
           ) do
        {:ok, p} ->
          json(conn, 200, %{ok: true, proposal: Crane.Governance.CodeProposal.summary(p)})

        {:error, reason} ->
          json(conn, 403, %{ok: false, error: inspect(reason)})
      end
    end
  end

  post "/channel/standing-media/mode" do
    with {:ok, _who} <- principal_identity(conn, "governance", "standing_media_mode") do
      case conn.body_params["mode"] do
        "on" ->
          Crane.Channels.StandingMedia.set_mode(:on)
          json(conn, 200, %{ok: true, mode: "on"})

        "off" ->
          Crane.Channels.StandingMedia.set_mode(:off)
          json(conn, 200, %{ok: true, mode: "off"})

        other ->
          json(conn, 400, %{ok: false, error: "mode must be on|off, got #{inspect(other)}"})
      end
    end
  end

  get "/jobs/fix-memory" do
    json(conn, 200, Crane.Jobs.FixMemory.AutoFlip.status())
  end

  post "/jobs/fix-memory/mode" do
    with {:ok, _who} <- principal_identity(conn, "governance", "fix_memory_mode") do
      case conn.body_params["mode"] do
        m when m in ["off", "observe", "enact"] ->
          {:ok, decision} =
            Crane.Jobs.FixMemory.AutoFlip.set_mode(String.to_existing_atom(m),
              by: :operator,
              note: conn.body_params["note"]
            )

          json(conn, 200, %{ok: true, mode: m, decision: decision})

        other ->
          json(conn, 400, %{
            ok: false,
            error: "mode must be off|observe|enact, got #{inspect(other)}"
          })
      end
    end
  end

  get "/improvement/trigger-grades" do
    days =
      case Integer.parse(conn.query_params["days"] || "30") do
        {n, _} when n > 0 -> n
        _ -> 30
      end

    case Crane.Improvement.TriggerGrade.summary(days) do
      {:ok, summary} -> json(conn, 200, summary)
      {:error, reason} -> json(conn, 503, %{ok: false, error: inspect(reason)})
    end
  end

  post "/improvement/trigger-grades/run" do
    case Crane.Improvement.TriggerGrade.run() do
      {:ok, counts} -> json(conn, 200, Map.put(counts, :ok, true))
      {:error, reason} -> json(conn, 503, %{ok: false, error: inspect(reason)})
    end
  end

  post "/improvement/curiosity/review" do
    p = conn.body_params

    case Crane.Improvement.CuriosityLoop.record_review(
           p["job_id"],
           p["grade"],
           p["note"],
           p["by"]
         ) do
      {:ok, job_id} -> json(conn, 200, %{ok: true, job_id: job_id})
      {:error, reason} -> json(conn, 400, %{ok: false, error: inspect(reason)})
    end
  end

  get "/improvement/gaps" do
    limit =
      conn.query_params["limit"]
      |> then(&if(is_binary(&1), do: Integer.parse(&1), else: :error))
      |> case do
        {n, _} when n > 0 -> min(n, 500)
        _ -> 50
      end

    notices =
      for %{type: "gap_noticed", payload: p} <-
            Crane.EventLog.recent(Crane.Needs.GapNotice.stream(), limit),
          do: p

    denials =
      for %{type: t, payload: p} <-
            Crane.EventLog.recent(Crane.Governance.DenialRecurrence.stream(), limit),
          do: Map.put(p, "event", t)

    json(
      conn,
      200,
      Crane.JsonSafe.sanitize(%{
        gap_notice_mode: Crane.Needs.GapNotice.mode(),
        denial_recurrence_mode: Crane.Governance.DenialRecurrence.mode(),
        denial_rule: Crane.Governance.DenialRecurrence.rule(),
        by_disposition: Enum.frequencies_by(notices, & &1["disposition"]),
        notices: notices,
        denial_recurrence: denials
      })
    )
  end

  get "/improvement/evolution/status" do
    json(conn, 200, Crane.JsonSafe.sanitize(Crane.Evolution.Session.status()))
  end

  get "/improvement/evolution/reports/:date" do
    case Crane.Evolution.Report.read(date) do
      {:ok, r} ->
        json(conn, 200, r)

      {:error, :bad_date} ->
        json(conn, 400, %{ok: false, error: "the date is YYYY-MM-DD"})

      {:error, :not_found} ->
        json(conn, 404, %{ok: false, error: "no report for #{date}"})

      {:error, reason} ->
        json(conn, 503, %{ok: false, error: "the report could not be read: #{inspect(reason)}"})
    end
  end

  post "/improvement/evolution/run" do
    case authorize(conn, ["operator", "engineer"]) do
      :missing ->
        json(conn, 401, %{error: "missing bearer token"})

      auth ->
        if match?({:ok, _}, auth) do
          {:ok, who} = auth
          by = "http:" <> String.slice(to_string(conn.body_params["by"] || who), 0, 60)

          case Crane.Evolution.Session.run_now(by: by) do
            {:ok, r} -> json(conn, 200, Crane.JsonSafe.sanitize(Map.put(r, :ok, true)))
            {:error, reason} -> json(conn, 409, %{ok: false, error: inspect(reason)})
          end
        else
          Crane.Audit.log("engineer", "request_denied", %{
            token_present: true,
            route: "improvement/evolution/run"
          })

          json(conn, 403, %{error: "not allowed"})
        end
    end
  end

  get "/budget/allocation" do
    json(conn, 200, Crane.ResourceBudget.status())
  end

  post "/budget/allocation/mode" do
    case conn.body_params["mode"] do
      "observe" ->
        Crane.ResourceBudget.set_mode(:observe)
        json(conn, 200, %{ok: true, mode: "observe"})

      "enforce" ->
        Crane.ResourceBudget.set_mode(:enforce)
        json(conn, 200, %{ok: true, mode: "enforce"})

      other ->
        json(conn, 400, %{ok: false, error: "mode must be observe|enforce, got #{inspect(other)}"})
    end
  end

  get "/routing" do
    json(conn, 200, Crane.Routing.posture())
  end

  post "/routing/mode" do
    case conn.body_params["mode"] do
      "clear" ->
        Crane.Routing.clear_mode()

        json(conn, 200, %{
          ok: true,
          mode: Crane.Routing.effective_mode(),
          set_by: Crane.Routing.mode_source()
        })

      mode when mode in ["local_only", "remote_only", "both"] ->
        :ok = Crane.Routing.set_mode(String.to_existing_atom(mode))
        json(conn, 200, %{ok: true, mode: Crane.Routing.effective_mode(), set_by: :runtime})

      other ->
        json(conn, 400, %{
          ok: false,
          error: "mode must be local_only|remote_only|both|clear, got #{inspect(other)}"
        })
    end
  end

  get "/budget/cost" do
    json(conn, 200, Crane.CostLedger.status())
  end

  post "/budget/cost/mode" do
    case conn.body_params["mode"] do
      "observe" ->
        Crane.CostLedger.set_mode(:observe)
        json(conn, 200, %{ok: true, mode: "observe"})

      "alert" ->
        Crane.CostLedger.set_mode(:alert)
        json(conn, 200, %{ok: true, mode: "alert"})

      "enforce" ->
        Crane.CostLedger.set_mode(:enforce)
        json(conn, 200, %{ok: true, mode: "enforce"})

      other ->
        json(conn, 400, %{
          ok: false,
          error: "mode must be observe|alert|enforce, got #{inspect(other)}"
        })
    end
  end

  get "/board" do
    items =
      case conn.query_params["addressee"] do
        nil -> Crane.AddressBoard.all_pending()
        addressee -> Crane.AddressBoard.for_addressee(addressee)
      end

    json(conn, 200, %{items: items})
  end

  get "/board/:id" do
    case Crane.AddressBoard.get(id) do
      nil -> json(conn, 404, %{error: "not found"})
      item -> json(conn, 200, item)
    end
  end

  patch "/board/:id" do
    status = conn.body_params["status"]
    next_step = conn.body_params["next_step"]

    result =
      cond do
        status -> Crane.AddressBoard.update_status(id, status)
        next_step -> Crane.AddressBoard.update_next_step(id, next_step)
        true -> {:error, :no_fields}
      end

    case result do
      :ok -> json(conn, 200, %{ok: true})
      {:error, :not_found} -> json(conn, 404, %{error: "not found"})
      {:error, reason} -> json(conn, 400, %{error: inspect(reason)})
    end
  end

  forward("/mcp", to: Crane.Mcp.Endpoint)
  forward("/channel/engineer/message", to: Crane.Channels.EngineerEndpoint)
  forward("/channel/operator/message", to: Crane.Channels.OperatorEndpoint)

  get "/channel/engineer/outbox" do
    if engineer_channel_enabled?() do
      do_engineer_outbox_get(conn)
    else
      json(conn, 404, %{error: "not found"})
    end
  end

  defp do_engineer_outbox_get(conn) do
    case engineer_bearer_token(conn) do
      nil ->
        Crane.Audit.log("engineer", "outbox_denied", %{token_present: false})
        json(conn, 401, %{error: "unauthorized"})

      token ->
        if Crane.SenderAllowlist.allowed?("engineer", token) do
          messages = Crane.Channels.EngineerOutbox.pending()
          json(conn, 200, %{messages: messages, count: length(messages)})
        else
          Crane.Audit.log("engineer", "outbox_denied", %{token_present: true})
          json(conn, 401, %{error: "unauthorized"})
        end
    end
  end

  post "/channel/engineer/outbox/ack" do
    if engineer_channel_enabled?() do
      do_engineer_outbox_ack(conn)
    else
      json(conn, 404, %{error: "not found"})
    end
  end

  defp do_engineer_outbox_ack(conn) do
    case engineer_bearer_token(conn) do
      nil ->
        json(conn, 401, %{error: "unauthorized"})

      token ->
        if Crane.SenderAllowlist.allowed?("engineer", token) do
          case conn.body_params do
            %{"id" => id} ->
              case Crane.Channels.EngineerOutbox.ack(id) do
                :ok -> json(conn, 200, %{ok: true})
                {:error, :not_found} -> json(conn, 404, %{error: "message not found"})
              end

            %{"all" => true} ->
              Crane.Channels.EngineerOutbox.ack_all()
              json(conn, 200, %{ok: true})

            _ ->
              json(conn, 400, %{error: "provide 'id' (string) or 'all' (true)"})
          end
        else
          json(conn, 401, %{error: "unauthorized"})
        end
    end
  end

  get "/channel/operator/outbox" do
    with {:ok, _} <- operator_identity(conn, "outbox_read") do
      messages = Crane.Channels.Outbox.pending("operator")
      json(conn, 200, %{messages: messages, count: length(messages)})
    end
  end

  post "/channel/operator/outbox/ack" do
    with {:ok, _} <- operator_identity(conn, "outbox_ack") do
      case conn.body_params do
        %{"id" => id} when is_binary(id) ->
          case Crane.Channels.Outbox.ack("operator", id) do
            :ok -> json(conn, 200, %{ok: true})
            {:error, :not_found} -> json(conn, 404, %{error: "message not found"})
            {:error, reason} -> json(conn, 503, %{error: inspect(reason)})
          end

        %{"all" => true} ->
          case Crane.Channels.Outbox.ack_all("operator") do
            :ok -> json(conn, 200, %{ok: true})
            {:error, reason} -> json(conn, 503, %{error: inspect(reason)})
          end

        _ ->
          json(conn, 400, %{error: "provide 'id' (string) or 'all' (true)"})
      end
    end
  end

  get "/operator/pending" do
    with {:ok, _} <- operator_identity(conn, "pending_read") do
      json(conn, 200, Crane.Operator.Console.pending())
    end
  end

  post "/operator/decisions" do
    with {:ok, who} <- operator_identity(conn, "decide") do
      b = conn.body_params
      stance = b["stance"]
      ref = if is_binary(b["ref"]), do: String.trim(b["ref"]), else: ""
      reason = if is_binary(b["reason"]), do: String.trim(b["reason"]), else: ""

      cond do
        stance not in ["assent", "dissent"] ->
          json(conn, 400, %{ok: false, error: "stance must be one of: assent, dissent"})

        ref == "" ->
          json(conn, 400, %{ok: false, error: "missing required field 'ref' (petition or pipeline id)"})

        true ->
          {status, body} =
            Crane.Operator.Console.decide(ref, String.to_existing_atom(stance), reason)

          Crane.Audit.log("operator", "decision", %{
            by: who,
            ref: ref,
            stance: stance,
            status: status,
            error: body[:error]
          })

          json(conn, status, body)
      end
    end
  end

  get "/tools" do
    json(conn, 200, %{tools: Crane.ExpertiseDirectoryServer.list_tools()})
  end

  get "/tools/describe" do
    json(conn, 200, %{tools: Crane.ExpertiseDirectoryServer.describe_all_tools()})
  end

  get "/models" do
    json(conn, 200, %{models: Crane.ModelProfile.list()})
  end

  get "/models/:name" do
    case Crane.ModelProfile.get(name) do
      nil -> json(conn, 404, %{error: "model not found"})
      profile -> json(conn, 200, profile)
    end
  end

  post "/jobs" do
    type = conn.body_params["type"] || "echo"
    payload = conn.body_params["payload"] || %{}
    max_steps = conn.body_params["max_steps"] || Crane.JobQueue.default_max_steps()

    handler =
      case type do
        "echo" -> Crane.Jobs.Echo
        "infinite" -> Crane.Jobs.Infinite
        "crasher" -> Crane.Jobs.Crasher
        "reason_act" -> Crane.Jobs.ReasonAct
        "llm_react" -> Crane.Jobs.LlmReact
        _ -> Crane.Jobs.Echo
      end

    payload =
      case type do
        "llm_react" ->
          goal = conn.body_params["goal"] || Map.get(payload, "goal", "No goal specified")

          Map.put(payload, "goal", goal)
          |> Map.put("max_steps", max_steps)

        _ ->
          payload
      end

    payload = stamp_http_identity(payload)

    case Crane.JobQueue.enqueue(type, payload, handler: handler, max_steps: max_steps) do
      {:ok, job_id} -> json(conn, 201, %{ok: true, job_id: job_id})
      {:error, reason} -> json(conn, 500, %{error: inspect(reason)})
    end
  end

  get "/jobs" do
    json(conn, 200, %{running: Crane.JobQueue.running()})
  end

  get "/jobs/:job_id/events" do
    limit = String.to_integer(conn.query_params["limit"] || "50")
    stream = "job:#{job_id}"

    case Crane.EventLog.fetch(stream, limit) do
      {:ok, events, %{status: status}} ->
        json(conn, 200, %{job_id: job_id, events: events, status: status})

      {:error, reason} ->
        json(conn, 503, %{
          job_id: job_id,
          error: "event store unavailable",
          detail: inspect(reason)
        })
    end
  end

  post "/tasks" do
    case task_bearer_token(conn) do
      nil ->
        Crane.Audit.log("tasks", "request_denied", %{token_present: false})
        json(conn, 401, %{error: "unauthorized"})

      token ->
        if Crane.SenderAllowlist.allowed?("tasks", token) do
          conn |> stamp_task_identity(token) |> handle_task_submission()
        else
          Crane.Audit.log("tasks", "request_denied", %{token_present: true})
          json(conn, 401, %{error: "unauthorized"})
        end
    end
  end

  post "/operator/tasks" do
    with {:ok, _} <- operator_identity(conn, "task_submit") do
      handle_task_submission(conn, "operator")
    end
  end

  get "/budget" do
    json(conn, 200, Crane.StepBudget.all())
  end

  get "/context/:job_id" do
    turns = Crane.ContextBuffer.get(job_id)
    json(conn, 200, %{job_id: job_id, turns: length(turns), context: turns})
  end

  delete "/context/:job_id" do
    Crane.ContextBuffer.clear(job_id)
    json(conn, 200, %{ok: true})
  end

  get "/context/:job_id/history" do
    chunks = Crane.ContextHistory.read_all_chunks(job_id)
    json(conn, 200, %{job_id: job_id, chunks: length(chunks), history: chunks})
  end

  get "/context/:job_id/gaps" do
    gaps = Crane.ContextHistory.gap_analysis(job_id)
    json(conn, 200, %{job_id: job_id, unseen_tools: gaps})
  end

  get "/context/index/search" do
    opts =
      [
        query: conn.query_params["q"],
        job_id: conn.query_params["job_id"],
        tool: conn.query_params["tool"],
        failure_class: conn.query_params["failure_class"],
        mode: if(conn.query_params["mode"] == "precise", do: :precise, else: :recall),
        limit: String.to_integer(conn.query_params["limit"] || "20")
      ]
      |> Enum.reject(fn {_, v} -> is_nil(v) end)

    results = Crane.ContextIndex.search(opts)
    json(conn, 200, %{results: results, count: length(results)})
  end

  get "/context/index/graph/:chunk_id" do
    edge_type = conn.query_params["edge_type"] || :any

    case Crane.ContextIndex.graph_neighbors(chunk_id, edge_type) do
      {:ok, neighbors} ->
        json(conn, 200, %{chunk_id: chunk_id, neighbors: neighbors})

      {:error, reason} ->
        json(conn, 503, %{ok: false, chunk_id: chunk_id, error: Crane.FailSoft.describe(reason)})
    end
  end

  get "/context/index/count" do
    job_id = conn.query_params["job_id"]
    count = Crane.ContextIndex.count(job_id)
    json(conn, 200, %{count: count, job_id: job_id})
  end

  post "/context/index/promote/:job_id" do
    Crane.ContextWorker.promote(job_id)
    json(conn, 202, %{ok: true, job_id: job_id, status: "promotion_queued"})
  end

  post "/tools/call" do
    job_id = conn.body_params["job_id"] || "direct"
    tool_name = conn.body_params["tool"] || ""
    params = conn.body_params["params"] || %{}

    case Crane.ToolRunner.call(job_id, tool_name, params, channel: "http") do
      {:ok, value} ->
        json(conn, 200, %{
          ok: true,
          result: Crane.ToolRunner.stored_value(value, by: "Crane.Router", whole_to: nil)
        })

      {:error, fc, reason} ->
        json(conn, 400, %{ok: false, failure_class: fc, error: inspect(reason)})
    end
  end

  post "/experiments/crash_recovery" do
    result = Crane.Experiments.CrashRecovery.run()
    json(conn, 200, result)
  end

  get "/experiments/crash_recovery" do
    job_id = conn.query_params["job_id"] || ""
    json(conn, 200, Crane.Experiments.CrashRecovery.result(job_id))
  end

  post "/experiments/coordination_race" do
    result = Crane.Experiments.CoordinationRace.run()
    json(conn, 200, result)
  end

  get "/experiments/coordination_race" do
    job_a = conn.query_params["job_a"] || ""
    job_b = conn.query_params["job_b"] || ""
    json(conn, 200, Crane.Experiments.CoordinationRace.result(job_a, job_b))
  end

  post "/experiments/loop_termination" do
    result = Crane.Experiments.LoopTermination.run()
    json(conn, 200, result)
  end

  get "/experiments/loop_termination" do
    job_id = conn.query_params["job_id"] || ""
    json(conn, 200, Crane.Experiments.LoopTermination.result(job_id))
  end

  post "/experiments/context_persistence" do
    result = Crane.Experiments.ContextPersistence.run()
    json(conn, 200, result)
  end

  get "/experiments/context_persistence" do
    job_id = conn.query_params["job_id"] || ""
    json(conn, 200, Crane.Experiments.ContextPersistence.result(job_id))
  end

  post "/experiments/backpressure" do
    result = Crane.Experiments.Backpressure.run()
    json(conn, 200, result)
  end

  get "/experiments/backpressure" do
    raw_ids = conn.query_params["job_ids"] || ""
    job_ids = String.split(raw_ids, ",", trim: true)
    json(conn, 200, Crane.Experiments.Backpressure.result(job_ids))
  end

  post "/llm/arm" do
    max_calls = conn.body_params["max_calls"] || 1000
    window_min = conn.body_params["window_minutes"] || 120
    window_ms = trunc(window_min * 60_000)

    {:ok, state} = Crane.LlmBudget.arm(max_calls, window_ms)

    json(conn, 200, %{
      ok: true,
      armed: true,
      max_calls: max_calls,
      window_minutes: window_min,
      calls_remaining: state.calls_remaining
    })
  end

  post "/llm/disarm" do
    Crane.LlmBudget.disarm()
    json(conn, 200, %{ok: true, armed: false})
  end

  post "/llm/relax" do
    Crane.LlmBudget.relax()
    json(conn, 200, %{ok: true, enforcing: false})
  end

  get "/llm/budget" do
    json(conn, 200, Crane.LlmBudget.status())
  end

  get "/llm/health" do
    json(
      conn,
      200,
      case Crane.LlmAdapter.health() do
        {:ok, :healthy} -> %{ok: true, status: "healthy"}
        {:error, reason} -> %{ok: false, error: inspect(reason)}
      end
    )
  end

  post "/llm/complete" do
    prompt = conn.body_params["prompt"] || ""
    max_tokens = conn.body_params["max_tokens"] || 100
    temp = conn.body_params["temperature"] || 0.3

    case Crane.LlmAdapter.complete(nil, prompt, %{max_tokens: max_tokens, temperature: temp}) do
      {:ok, result} -> json(conn, 200, result)
      {:error, r} -> json(conn, 500, %{error: inspect(r)})
    end
  end

  post "/experiments/tool_recovery" do
    result = Crane.Experiments.ToolRecovery.run()
    json(conn, 200, result)
  end

  get "/experiments/tool_recovery" do
    job_id = conn.query_params["job_id"] || ""
    json(conn, 200, Crane.Experiments.ToolRecovery.result(job_id))
  end

  post "/experiments/loop_halt" do
    result = Crane.Experiments.LoopHalt.run()
    json(conn, 200, result)
  end

  get "/experiments/loop_halt" do
    job_id = conn.query_params["job_id"] || ""
    json(conn, 200, Crane.Experiments.LoopHalt.result(job_id))
  end

  get "/experiments" do
    case Crane.Experiment.view() do
      {:ok, body} ->
        json(conn, 200, body)

      {:error, reason} ->
        json(conn, 503, %{
          error: "experiment ledger unreadable: " <> (inspect(reason) |> String.slice(0, 200))
        })
    end
  end

  get "/experiments/:id" do
    case Crane.Experiment.view(id) do
      {:ok, body} ->
        json(conn, 200, body)

      {:error, :not_found} ->
        json(conn, 404, %{error: "no experiment #{id} on the ledger", see: "GET /experiments"})

      {:error, reason} ->
        json(conn, 503, %{
          error: "experiment ledger unreadable: " <> (inspect(reason) |> String.slice(0, 200))
        })
    end
  end

  get "/reflexion" do
    principles = Crane.TrajectoryExtractor.list_all()

    scored =
      Enum.map(principles, fn p ->
        Map.put(p, "score", Crane.TrajectoryExtractor.score(p))
      end)

    json(conn, 200, %{principles: scored, count: length(scored)})
  end

  get "/reflexion/stats" do
    json(conn, 200, Crane.TrajectoryExtractor.stats())
  end

  post "/reflexion/prune" do
    {:ok, pruned} = Crane.TrajectoryExtractor.prune()
    json(conn, 200, %{ok: true, pruned: pruned})
  end

  get "/reflexion/reconcile" do
    json(
      conn,
      200,
      Map.merge(
        Crane.Improvement.MemoryReconciler.preview(),
        %{
          mode: Crane.Improvement.MemoryReconciler.mode(),
          last_run_at: Crane.Improvement.MemoryReconciler.last_run_at()
        }
      )
    )
  end

  post "/reflexion/reconcile" do
    json(conn, 200, Crane.Improvement.MemoryReconciler.run_now())
  end

  get "/reflexion/bridge" do
    alias Crane.Improvement.ReflexionBridge

    last =
      try do
        ReflexionBridge.Scheduler.last_run_at()
      catch
        :exit, _ -> nil
      end

    case ReflexionBridge.preview() do
      {:ok, preview} ->
        json(conn, 200, Map.merge(preview, %{mode: ReflexionBridge.mode(), last_run_at: last}))

      {:error, reason} ->
        json(conn, 503, %{
          error: "evidence unavailable",
          reason: inspect(reason),
          mode: ReflexionBridge.mode()
        })
    end
  end

  get "/self/changes" do
    json(conn, 200, %{build: Crane.Improvement.SelfKnowledgeDrift.last_build_record()})
  end

  get "/self/drift" do
    findings = Crane.Improvement.SelfKnowledgeDrift.check()

    json(conn, 200, %{
      findings: findings,
      by_kind: Enum.frequencies_by(findings, & &1["kind"]),
      by_store: Enum.frequencies_by(findings, & &1["store"])
    })
  end

  get "/reflexion/retracted" do
    rows = Crane.TrajectoryExtractor.list_retracted()
    json(conn, 200, %{count: length(rows), retracted: rows})
  end

  get "/reflexion/tags" do
    active = Crane.Reflexion.LessonTags.all_active()
    live = Map.new(Crane.TrajectoryExtractor.list_all(), &{&1["principle_id"], &1})

    rows =
      for {id, entries} <- active do
        p = Map.get(live, id)

        %{
          principle_id: id,
          live: p != nil,
          principle: p && p["principle"],
          outcome: p && p["outcome"],
          use_count: p && p["use_count"],
          shown_as: Crane.Reflexion.LessonTags.render(entries),
          tags: entries
        }
      end

    json(conn, 200, %{
      count: length(rows),
      vocabulary: Crane.Reflexion.LessonTags.vocabulary(),
      tagged: Enum.sort_by(rows, & &1.principle_id)
    })
  end

  get "/reflexion/tags/:principle_id" do
    json(conn, 200, %{
      principle_id: principle_id,
      active: Crane.Reflexion.LessonTags.active(principle_id),
      history: Crane.Reflexion.LessonTags.history(principle_id)
    })
  end

  post "/reflexion/tags" do
    with {:ok, who} <- principal_identity(conn, "reflexion", "lesson_tag") do
      b = conn.body_params

      attrs =
        b |> Map.take(~w(reason evidence scope)) |> Map.put("by", tag_writer(who, b["session"]))

      case Crane.Reflexion.LessonTags.tag(to_string(b["principle_id"] || ""), b["tag"], attrs) do
        {:ok, :unchanged} ->
          json(conn, 200, %{ok: true, unchanged: true})

        {:ok, entry} ->
          json(conn, 200, %{
            ok: true,
            tag: entry,
            shown_as: Crane.Reflexion.LessonTags.marker(entry)
          })

        {:error, :not_found} ->
          json(conn, 404, %{
            ok: false,
            error:
              "no live lesson has this principle_id (a retracted lesson is reinstated first, TrajectoryExtractor.reinstate/4)"
          })

        {:error, {:invalid, why}} ->
          json(conn, 422, %{ok: false, error: why})
      end
    end
  end

  post "/reflexion/tags/clear" do
    with {:ok, who} <- principal_identity(conn, "reflexion", "lesson_tag_clear") do
      b = conn.body_params
      attrs = b |> Map.take(~w(reason scope)) |> Map.put("by", tag_writer(who, b["session"]))

      case Crane.Reflexion.LessonTags.clear(to_string(b["principle_id"] || ""), b["tag"], attrs) do
        {:ok, n} ->
          json(conn, 200, %{ok: true, cleared: n})

        {:error, :not_tagged} ->
          json(conn, 404, %{
            ok: false,
            error:
              "this lesson carries no such active tag (a scoped tag is cleared with its scope)"
          })

        {:error, {:invalid, why}} ->
          json(conn, 422, %{ok: false, error: why})
      end
    end
  end

  get "/training/stats" do
    {:ok, _examples, stats} = Crane.TrainingData.from_all()
    json(conn, 200, stats)
  end

  get "/training/decoupled/stats" do
    stats = Crane.TrajectoryExtractor.training_stats()
    json(conn, 200, stats)
  end

  post "/training/decoupled/backfill" do
    {:ok, count} = Crane.TrajectoryExtractor.backfill_training_data()
    json(conn, 200, %{ok: true, examples: count})
  end

  post "/training/export" do
    output = conn.body_params["output"] || "/data/reflexion/training-data.jsonl"
    {:ok, examples, stats} = Crane.TrainingData.from_all()

    case Crane.TrainingData.export(output, examples) do
      :ok -> json(conn, 200, %{ok: true, output: output, stats: stats})
      {:error, reason} -> json(conn, 500, %{error: inspect(reason)})
    end
  end

  post "/orchestrator/plans" do
    initiative_id = conn.body_params["initiative_id"]
    sub_goals = conn.body_params["sub_goals"] || []

    if is_nil(initiative_id) or initiative_id == "" do
      json(conn, 400, %{error: "initiative_id required"})
    else
      case Crane.Orchestrator.Engine.submit_plan(initiative_id, sub_goals) do
        {:ok, plan} ->
          json(conn, 201, %{
            ok: true,
            initiative_id: initiative_id,
            plan_id: plan.id,
            status: Atom.to_string(plan.status),
            progress: Crane.Orchestrator.Plan.progress(plan)
          })

        {:error, reason} ->
          json(conn, 409, %{ok: false, error: inspect(reason)})
      end
    end
  end

  get "/orchestrator/plans" do
    active = Crane.Orchestrator.Engine.list_active()
    json(conn, 200, %{plans: active})
  end

  get "/orchestrator/plans/:initiative_id" do
    case Crane.Orchestrator.Engine.progress(initiative_id) do
      nil -> json(conn, 404, %{error: "initiative not found"})
      progress -> json(conn, 200, progress)
    end
  end

  post "/orchestrator/plans/:initiative_id/completion" do
    job_id = conn.body_params["job_id"] || ""

    outcome =
      case conn.body_params["outcome"] do
        "success" -> :success
        "failure" -> :failure
        _ -> :success
      end

    result = conn.body_params["result"] || %{}

    case Crane.Orchestrator.Engine.report_completion(job_id, outcome, result) do
      :ok -> json(conn, 200, %{ok: true})
      {:error, reason} -> json(conn, 404, %{ok: false, error: inspect(reason)})
    end
  end

  post "/jobs/:job_id/await/release" do
    by = to_string(conn.body_params["by"] || "http:operator")
    reason = to_string(conn.body_params["reason"] || "")

    if String.trim(reason) == "" do
      json(conn, 400, %{
        ok: false,
        error:
          "reason required: a park on a petition is released only when the job no longer needs that mandate"
      })
    else
      case Crane.Mandate.PetitionWatch.rescoped(job_id, by, reason) do
        {:ok, info} ->
          json(conn, 200, Map.merge(%{ok: true, job_id: job_id, by: by}, info))

        {:error, :not_awaiting} ->
          json(conn, 404, %{ok: false, error: "job #{job_id} is not parked on a petition"})

        {:error, reason} ->
          json(conn, 500, %{ok: false, error: inspect(reason)})
      end
    end
  end

  get "/jobs/awaiting-petitions" do
    json(conn, 200, Crane.Mandate.PetitionWatch.status())
  end

  get "/governance/decisions" do
    limit =
      case Integer.parse(to_string(conn.query_params["limit"] || "50")) do
        {n, _} when n > 0 -> min(n, 200)
        _ -> 50
      end

    decisions =
      Crane.Governance.Ledger.list_all(limit: limit)
      |> Enum.map(fn d ->
        payload = Crane.Governance.Decision.to_event_payload(d)

        item =
          is_binary(d.metadata["board_item"]) && Crane.AddressBoard.get(d.metadata["board_item"])

        Map.put(
          payload,
          "board",
          if(item,
            do: Map.take(item, ~w(id status addressee resolution decided_by decided_at)),
            else: nil
          )
        )
      end)

    json(conn, 200, %{decisions: decisions, limit: limit})
  end

  post "/governance/decisions" do
    with {:ok, proposed_by} <- principal_identity(conn, "governance", "propose_decision") do
      type_str = conn.body_params["type"] || ""
      subject = conn.body_params["subject"] || %{}

      valid_types = ~w(skill_merge skill_demote initiative_approve initiative_abandon
                       resource_realloc actor_promote actor_demote actor_capability_change
                       escalate_human)

      if type_str in valid_types do
        type = String.to_existing_atom(type_str)

        case Crane.Governance.Ledger.propose(type, subject, proposed_by) do
          {:ok, decision} ->
            json(
              conn,
              201,
              body_identity_note(
                %{ok: true, decision: Crane.Governance.Decision.to_event_payload(decision)},
                conn,
                "proposed_by",
                proposed_by
              )
            )

          {:error, reason} ->
            json(conn, 409, %{ok: false, error: inspect(reason)})
        end
      else
        json(conn, 400, %{error: "invalid type, must be one of: #{Enum.join(valid_types, ", ")}"})
      end
    end
  end

  post "/governance/decisions/:decision_id/vote" do
    with {:ok, voter_id} <- principal_identity(conn, "governance", "vote") do
      vote_str = conn.body_params["vote"] || ""

      valid_votes = ~w(approve reject abstain)

      if vote_str in valid_votes do
        vote = String.to_existing_atom(vote_str)

        case Crane.Governance.Ledger.vote(decision_id, voter_id, vote) do
          {:ok, decision} ->
            json(
              conn,
              200,
              body_identity_note(
                %{
                  ok: true,
                  voter_id: voter_id,
                  decision: Crane.Governance.Decision.to_event_payload(decision)
                },
                conn,
                "voter_id",
                voter_id
              )
            )

          {:error, reason} ->
            json(conn, 400, %{ok: false, error: inspect(reason)})
        end
      else
        json(conn, 400, %{error: "vote must be one of: approve, reject, abstain"})
      end
    end
  end

  get "/evolution/changes" do
    conn = Plug.Conn.fetch_query_params(conn)
    filter = Map.take(conn.query_params, ["status", "door", "by", "trace", "workshop"])
    changes = Crane.Evolution.Ledger.list(filter)
    shown = Enum.take(changes, 200)

    json(conn, 200, %{
      changes: Enum.map(shown, &Crane.Evolution.Change.to_payload/1),
      count: length(changes),
      shown: length(shown),
      mode: Crane.Evolution.mode()
    })
  end

  get "/evolution/changes/:id" do
    case Crane.Evolution.Ledger.get(id) do
      nil -> json(conn, 404, %{error: "no change #{id}"})
      c -> json(conn, 200, Crane.Evolution.Change.to_payload(c))
    end
  end

  get "/governance/pipelines" do
    pipelines = Crane.Governance.PipelineServer.list()
    json(conn, 200, %{pipelines: Enum.map(pipelines, &Crane.Governance.Pipeline.broadcast/1)})
  end

  post "/governance/pipelines/:pipeline_id/position" do
    with {:ok, actor} <- principal_identity(conn, "governance", "position") do
      stance_str = conn.body_params["stance"] || ""

      if stance_str in ~w(assent dissent abstain) do
        stance = String.to_existing_atom(stance_str)

        opts =
          Enum.reject(
            [defense: conn.body_params["defense"], hold: conn.body_params["hold"] == true],
            fn {_k, v} -> v in [nil, false] end
          )

        case Crane.Governance.PipelineServer.position(
               Crane.Governance.PipelineServer,
               pipeline_id,
               actor,
               stance,
               opts
             ) do
          {:ok, p} ->
            json(
              conn,
              200,
              body_identity_note(
                %{ok: true, actor: actor, pipeline: Crane.Governance.Pipeline.broadcast(p)},
                conn,
                "actor",
                actor
              )
            )

          {:error, reason} ->
            json(conn, 400, %{ok: false, error: inspect(reason)})
        end
      else
        json(conn, 400, %{error: "stance must be one of: assent, dissent, abstain"})
      end
    end
  end

  post "/auditor/audits" do
    case authorize(conn, ["operator", "engineer"]) do
      :missing ->
        Crane.Audit.log("auditor", "request_denied", %{token_present: false})
        json(conn, 401, %{error: "missing bearer token"})

      auth ->
        if match?({:ok, _}, auth) do
          body = conn.body_params
          scope = body["scope"] || "global"
          kind = safe_kind(body["kind"])

          opts = [
            kind: kind,
            trigger: %{source: :operator, ref: "http", by: body["by"] || "operator:http"},
            question: body["question"],
            items: List.wrap(body["items"] || [])
          ]

          case Crane.Auditor.request(scope, opts) do
            {:ok, id} ->
              json(conn, 200, %{ok: true, audit: id, status: "opened"})

            {:ok, id, :already_running} ->
              json(conn, 200, %{ok: true, audit: id, status: "already_running"})

            {:error, reason} ->
              json(conn, 400, %{ok: false, error: inspect(reason)})
          end
        else
          Crane.Audit.log("auditor", "request_denied", %{token_present: true})
          json(conn, 403, %{error: "not allowed"})
        end
    end
  end

  get "/auditor/audits" do
    json(conn, 200, %{
      audits: Crane.Auditor.sessions(),
      status: Crane.Auditor.status() |> Map.drop([:sessions])
    })
  end

  get "/auditor/audits/:audit_id" do
    case Crane.Auditor.get(audit_id) do
      nil -> json(conn, 404, %{error: "no live audit #{audit_id}"})
      status -> json(conn, 200, status)
    end
  end

  get "/auditor/reports" do
    json(conn, 200, %{
      reports:
        Crane.Auditor.reports()
        |> Enum.map(
          &Map.take(&1, ["id", "kind", "scope", "verdict", "basis", "published_at", "summary"])
        )
    })
  end

  get "/auditor/reports/:report_id" do
    case Crane.Auditor.report(report_id) do
      nil -> json(conn, 404, %{error: "no report #{report_id}"})
      report -> json(conn, 200, report)
    end
  end

  get "/auditor/docket" do
    json(conn, 200, %{
      pending: Crane.Auditor.Docket.pending(),
      status: Crane.Auditor.Docket.status()
    })
  end

  get "/governance/mandates" do
    mandates =
      Crane.Mandate.Registry.list()
      |> Enum.map(&Crane.Mandate.to_payload/1)

    json(conn, 200, %{mandates: mandates})
  end

  post "/governance/mandates" do
    case authorize(conn, ["operator", "engineer"]) do
      :missing ->
        Crane.Audit.log("mandate", "issue_denied", %{token_present: false})
        json(conn, 401, %{error: "missing bearer token"})

      {:ok, who} ->
        issue_mandate(conn, who)

      _ ->
        Crane.Audit.log("mandate", "issue_denied", %{token_present: true})
        json(conn, 403, %{error: "not allowed"})
    end
  end

  post "/governance/mandates/:mandate_id/revoke" do
    case authorize(conn, ["operator", "engineer"]) do
      :missing ->
        json(conn, 401, %{error: "missing bearer token"})

      auth ->
        if match?({:ok, _}, auth) do
          {:ok, by} = auth
          reason = conn.body_params["reason"] || "revoked via HTTP"

          case Crane.Mandate.Registry.revoke(mandate_id, by, reason) do
            {:ok, m} ->
              json(
                conn,
                200,
                body_identity_note(
                  %{ok: true, mandate: Crane.Mandate.to_payload(m)},
                  conn,
                  "by",
                  by
                )
              )

            {:error, reason} ->
              json(conn, 400, %{ok: false, error: inspect(reason)})
          end
        else
          json(conn, 403, %{error: "not allowed"})
        end
    end
  end

  get "/governance/petitions/relay" do
    entries = Crane.Mandate.PetitionRelay.compile()

    json(conn, 200, %{
      petitions: entries,
      digest: Crane.Mandate.PetitionRelay.digest(entries),
      note:
        "Still the operator's to decide; nothing here decides, withdraws or re-seats. An engineer " <>
          "session withdraws the ones its own probes raised that it no longer needs, and relays the rest."
    })
  end

  post "/governance/preapprovals" do
    with_engineer_bearer(conn, ["engineer"], fn conn, _who ->
      case Crane.Mandate.Preapproval.open(conn.body_params, "engineer") do
        {:ok, result} ->
          json(conn, 201, Crane.JsonSafe.sanitize(Map.put(result, :ok, true)))

        {:error, {:not_operator_class, info}} ->
          json(conn, 409, %{
            ok: false,
            error: "not_operator_class",
            note:
              "No petition opened: this ask is not one the operator is seated for, so crane's own " <>
                "governance decides it at use time. Nothing to pre-approve.",
            detail: inspect(info) |> String.slice(0, 600)
          })

        {:error, reason} ->
          json(conn, 400, %{ok: false, error: inspect(reason)})
      end
    end)
  end

  post "/governance/privileges/:privilege_id/veto" do
    with_engineer_bearer(conn, ["operator", "engineer"], fn conn, who ->
      pattern = conn.body_params["instance"] || %{}
      reason = conn.body_params["reason"] || "vetoed via HTTP"

      case Crane.Mandate.PrivilegeRegistry.veto(privilege_id, pattern, who, reason) do
        {:ok, veto} ->
          json(conn, 201, %{
            ok: true,
            veto: %{
              id: veto.id,
              privilege: veto.privilege,
              pattern: Crane.Mandate.encode_pattern(veto.pattern),
              by: veto.by,
              at: veto.at
            }
          })

        {:error, reason} ->
          json(conn, 400, %{ok: false, error: inspect(reason)})
      end
    end)
  end

  get "/probe-grants" do
    grants =
      Crane.Mandate.Registry.list()
      |> Enum.filter(&match?(%{source: %{type: :probe}}, &1))
      |> Enum.map(&Crane.Mandate.to_payload/1)

    json(conn, 200, %{catalog: Crane.Mandate.ProbeGrant.catalog(), grants: grants})
  end

  post "/probe-grants/:capability" do
    with {:ok, who} <- principal_identity(conn, "mandate", "probe_grant_issue") do
      p = conn.body_params

      opts =
        Enum.reject(
          [by: who, reason: p["reason"], ttl_seconds: p["ttl_seconds"], channel: p["channel"]],
          fn {_, v} -> is_nil(v) end
        )

      case Crane.Mandate.ProbeGrant.issue(capability, opts) do
        {:ok, m} ->
          Crane.Audit.log("mandate", "probe_grant_issued", %{
            id: m.id,
            capability: capability,
            issued_by: who
          })

          json(conn, 201, %{ok: true, grant: Crane.Mandate.to_payload(m)})

        {:error, {:probe_not_sanctioned, _}} ->
          json(conn, 404, %{
            ok: false,
            error: "no sanctioned probe capability #{inspect(capability)}",
            catalog: Map.keys(Crane.Mandate.ProbeGrant.catalog())
          })

        {:error, reason} ->
          json(conn, 400, %{ok: false, error: inspect(reason)})
      end
    end
  end

  get "/governance/council/topics" do
    topics =
      Enum.map(Crane.Governance.CouncilServer.topics(), fn t ->
        %{
          id: t.id,
          question: t.question,
          stances: t.stances,
          scope_kind: to_string(t.scope_kind),
          ordinal: t.ordinal,
          declared_by: t.declared_by,
          declared_at: t.declared_at,
          scopes: Crane.Governance.CouncilServer.scopes(t.id)
        }
      end)

    json(conn, 200, %{topics: topics})
  end

  get "/governance/council/topics/:topic_id/tally" do
    scope = conn.params["scope"] || "global"

    case Crane.Governance.CouncilServer.tally(topic_id, scope) do
      {:ok, tally} -> json(conn, 200, %{ok: true, tally: tally})
      {:error, reason} -> json(conn, 404, %{ok: false, error: inspect(reason)})
    end
  end

  post "/governance/council/topics/:topic_id/position" do
    with {:ok, actor} <- principal_identity(conn, "governance", "council_position") do
      stance = conn.body_params["stance"]

      opts =
        Enum.reject(
          [scope: conn.body_params["scope"], note: conn.body_params["note"]],
          fn {_k, v} -> v in [nil, ""] end
        )

      if is_binary(stance) and stance != "" do
        case Crane.Governance.CouncilServer.cast(
               Crane.Governance.CouncilServer,
               topic_id,
               actor,
               stance,
               opts
             ) do
          :ok ->
            json(conn, 200, body_identity_note(%{ok: true, actor: actor}, conn, "actor", actor))

          {:ok, %{pruned: pruned}} ->
            json(
              conn,
              200,
              body_identity_note(%{ok: true, actor: actor, pruned: pruned}, conn, "actor", actor)
            )

          {:error, reason} ->
            json(conn, 400, %{ok: false, error: inspect(reason)})
        end
      else
        json(conn, 400, %{error: "stance is required (one of the topic's declared stances)"})
      end
    end
  end

  @doc false
  def soul_upstream_status do
    cfg = Crane.SoulUpstream.config()

    pending =
      Crane.SoulUpstream.pending()
      |> Enum.map(fn e ->
        grace = if e.agentic, do: cfg.agentic_grace_hours, else: cfg.grace_hours

        %{
          actor_id: e.actor_id,
          staged_at: e.staged_at,
          age_hours: e.age_hours,
          agentic: e.agentic,
          sha: e.sha,
          source: e.source,
          grace_hours: grace,
          due_in_hours: Float.round(max(grace - e.age_hours, 0) * 1.0, 1)
        }
      end)

    half_live =
      Enum.map(
        Crane.SoulUpstream.half_live(),
        &Map.take(&1, [
          :actor_id,
          :sha,
          :source,
          :staged_at,
          :age_hours,
          :agentic,
          :live_version,
          :live_sha
        ])
      )

    %{
      count: length(pending),
      pending: pending,
      mode: to_string(cfg.mode),
      half_live: half_live,
      boot_ingest: Crane.SoulUpstream.boot_ingest()
    }
  rescue
    e -> %{count: nil, pending: [], half_live: nil, error: Exception.message(e)}
  catch
    :exit, r -> %{count: nil, pending: [], half_live: nil, error: inspect(r)}
  end

  @doc false
  def role_lines_status do
    %{lines: lines, missing: missing} = Crane.ExpertiseDirectoryServer.acting_role_lines()
    %{acting: length(lines) + length(missing), missing: length(missing), missing_ids: missing}
  rescue
    e -> %{acting: nil, missing: nil, error: Exception.message(e)}
  catch
    :exit, r -> %{acting: nil, missing: nil, error: inspect(r)}
  end

  get "/switches" do
    json(conn, 200, %{switches: Crane.Switches.inventory()})
  end

  get "/health" do
    llm = llm_posture()
    pids = pids_status()
    hardening = hardening_status()
    sweep_ticks = Crane.Improvement.SweepTicks.health()
    {uptime_ms, _} = :erlang.statistics(:wall_clock)

    json(conn, 200, %{
      status: "ok",
      degraded:
        Map.get(llm, :degraded, []) ++
          Crane.Runtime.Pids.degraded_reasons(pids) ++
          Crane.Runtime.Hardening.degraded_reasons(hardening) ++
          Crane.Improvement.SweepTicks.degraded_reasons(sweep_ticks, div(uptime_ms, 1000)) ++
          Crane.Vendor.BillingAlert.degraded_reasons() ++
          Crane.CostLedger.Alert.degraded_reasons() ++
          Crane.Vendor.ProfileHealth.degraded_reasons() ++
          Crane.Vendor.RoleHealth.degraded_reasons() ++
          Crane.AddressBoard.degraded_reasons() ++
          Crane.FailSoft.degraded_reasons(),
      pids: pids,
      fail_soft: Crane.FailSoft.summary(),
      hardening: hardening,
      sweep_ticks: sweep_ticks,
      vendor_roles: Crane.Vendor.RoleHealth.summary(),
      provenance: %{
        scopes: Crane.Context.Provenance.scopes(),
        readers: Crane.Context.Provenance.readers()
      },
      llm: llm,
      node: Node.self(),
      active_jobs: length(Crane.JobQueue.running()),
      active_budgets: map_size(Crane.StepBudget.all()),
      context_table: :ets.info(:crane_context, :size),
      tools_registered: length(Crane.ExpertiseDirectoryServer.list_tools()),
      tools_phantom: Enum.map(Crane.ExpertiseDirectoryServer.phantom_tools(), & &1.tool),
      soul_upstream: soul_upstream_status(),
      role_lines: role_lines_status(),
      event_log_durable_failures: Crane.EventLog.durable_failure_count(),
      event_log: %{durable_count_24h: Crane.EventLog.durable_count_24h()},
      event_log_fallback: Crane.EventLog.FallbackBuffer.health(),
      cost_ledger: Crane.CostLedger.status(),
      consistency_checker: %{
        subscribed: Crane.EventLog.ConsistencyChecker.subscribed?(),
        violation_count: Crane.EventLog.ConsistencyChecker.violation_count()
      },
      persistence: Crane.PersistencePaths.summary(),
      runtime: Crane.Runtime.Clock.status(),
      sandbox: Crane.Sandbox.status()
    })
  end

  match _ do
    json(conn, 404, %{error: "not found"})
  end

  defp pids_status do
    Crane.Runtime.Pids.status()
  rescue
    e ->
      %{
        current: nil,
        max: nil,
        pct: nil,
        zombies: nil,
        near_limit: false,
        reason: "pids_status_unavailable (#{inspect(e.__struct__)})"
      }
  end

  defp hardening_status do
    Crane.Runtime.Hardening.status()
  rescue
    e ->
      %{
        beam_dumpable: nil,
        boot: "hardening_status_unavailable (#{inspect(e.__struct__)})",
        fence_present: nil,
        release_cookie: :unknown
      }
  end

  defp llm_posture do
    Crane.Routing.posture()
  rescue
    e -> %{degraded: ["llm_posture_unavailable (#{inspect(e.__struct__)})"], error: inspect(e)}
  catch
    :exit, reason -> %{degraded: ["llm_posture_unavailable (exit)"], error: inspect(reason)}
  end

  defp execute_governance_initiative(initiative) do
    run = fn fun ->
      ExpertiseDirectoryServer.mark_initiative_enacted(initiative)

      case fun.() do
        {:ok, result} -> %{initiative: initiative, status: "executed", result: result}
        {:error, reason} -> %{initiative: initiative, status: "failed", error: inspect(reason)}
      end
    end

    cond do
      match = Regex.run(~r/^merge:(.+):(.+)→stable$/, initiative) ->
        [_, actor_id, branch] = match
        run.(fn -> Crane.SkillForge.execute_merge(actor_id, branch) end)

      match = Regex.run(~r/^demote:(.+):v.+$/, initiative) ->
        [_, actor_id] = match
        run.(fn -> Crane.SkillForge.execute_demote(actor_id) end)

      true ->
        %{initiative: initiative, status: "malformed"}
    end
  end

  defp soul_created_view(id, {:ok, built}, decision) do
    %{
      ok: true,
      actor_id: id,
      result: "created",
      regime: decision.regime,
      pipeline: decision.pipeline,
      pre_check: decision.pre_check,
      ignored_fields: decision.ignored,
      status: if(built.admitted && built.admitted[:live], do: "active", else: "shadow"),
      admission:
        built.admitted ||
          (built.spawned[:admission] &&
             Map.take(built.spawned[:admission], [:pipeline, :arbiter, :status, :error])),
      postcheck: %{
        passed: built.postcheck.passed,
        failed: for(c <- built.postcheck.checks, not c.ok, do: c.check)
      }
    }
  end

  defp soul_created_view(id, :pending, decision),
    do: %{
      ok: true,
      actor_id: id,
      result: "building",
      regime: decision.regime,
      pipeline: decision.pipeline,
      pre_check: decision.pre_check
    }

  defp soul_created_view(id, {:error, reason}, decision),
    do: %{
      ok: false,
      actor_id: id,
      result: "failed",
      regime: decision.regime,
      pipeline: decision.pipeline,
      error: inspect(reason)
    }

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(Crane.JsonSafe.sanitize(body)))
  end

  defp safe_kind(kind) when is_binary(kind) do
    Enum.find(Crane.Auditor.kinds(), :general_functioning, &(to_string(&1) == kind))
  end

  defp safe_kind(_), do: :general_functioning
  @tasks_anonymous_identity "tasks-webhook"

  @doc false
  def stamp_http_identity(payload) when is_map(payload) do
    payload
    |> Map.drop(["actor_id", :actor_id])
    |> Map.put("channel", "http")
  end

  @doc false
  def stamp_task_identity(conn, token) do
    identity = Crane.SenderAllowlist.identify("tasks", token) || @tasks_anonymous_identity

    params =
      (conn.body_params || %{})
      |> Map.drop(["actor_id", :actor_id, "source_id", :source_id])
      |> Map.put("actor_id", identity)
      |> Map.put("source_id", identity)

    %{conn | body_params: params}
  end

  defp engineer_channel_enabled? do
    Application.get_env(:crane, :engineer_channel_enabled, false)
  end

  defp issue_mandate(conn, issued_by) do
    p = conn.body_params

    case authority_issue_check(p, issued_by) do
      {:refused, status, body} -> json(conn, status, body)
      {:admitted, carve_out} -> do_issue_mandate(conn, p, issued_by, carve_out)
    end
  end

  defp authority_issue_check(p, issued_by) do
    action = p["action"]
    instance = if is_map(p["instance"]), do: p["instance"], else: %{}

    if is_binary(action) do
      case Crane.Mandate.AuthorityIssue.check(action, instance, issued_by, p["ttl_seconds"]) do
        :ok ->
          {:admitted, nil}

        {:ok, {:standing, privilege}} ->
          {:admitted, privilege}

        {:error, {:operator_signoff_required, _} = reason} ->
          refused_issue(action, p, issued_by, reason, "operator_signoff_required")

        {:error, reason} ->
          refused_issue(action, p, issued_by, reason, "carve_out_ttl")
      end
    else
      {:admitted, nil}
    end
  end

  defp refused_issue(action, p, issued_by, reason, error) do
    why = elem(reason, 1)

    Crane.Audit.log("mandate", "issue_refused", %{
      action: action,
      holder: p["holder"],
      issued_by: issued_by,
      error: error,
      why: inspect(why)
    })

    Crane.EventLog.append("governance:mandate", "mandate_issue_refused", %{
      action: action,
      holder: p["holder"],
      issued_by: issued_by,
      error: error,
      why: inspect(why)
    })

    {:refused, 403,
     %{
       ok: false,
       error: error,
       operator_signoff: if(is_binary(why), do: why),
       message: Crane.Mandate.AuthorityIssue.refusal_message(action, reason)
     }}
  end

  defp do_issue_mandate(conn, p, issued_by, carve_out) do
    attrs = %{
      action: p["action"],
      instance: p["instance"] || %{},
      holder: p["holder"],
      source: %{type: :authority, ref: issued_by},
      cycle: %{type: cycle_type(p["cycle_type"]), ref: p["cycle_ref"]},
      ttl_seconds: p["ttl_seconds"],
      issued_by: issued_by,
      note: p["note"]
    }

    case Crane.Mandate.Registry.issue(attrs) do
      {:ok, m} ->
        Crane.Audit.log("mandate", "issued", %{
          id: m.id,
          action: m.action,
          holder: m.holder,
          issued_by: issued_by,
          carve_out: carve_out && carve_out.id
        })

        if carve_out do
          Crane.Mandate.PrivilegeRegistry.note_used(carve_out, %{
            mandate: m.id,
            action: m.action,
            holder: m.holder,
            expires_at: m.expires_at
          })
        end

        body =
          %{ok: true, mandate: Crane.Mandate.to_payload(m)}
          |> then(&if(carve_out, do: Map.put(&1, :carve_out, carve_out.id), else: &1))

        json(conn, 201, body_identity_note(body, conn, "issued_by", issued_by))

      {:error, {:not_an_authority, who}} ->
        json(conn, 403, %{
          ok: false,
          error: "#{inspect(who)} is not a configured mandate authority"
        })

      {:error, reason} ->
        json(conn, 400, %{ok: false, error: inspect(reason)})
    end
  end

  defp cycle_type(t) when t in ["job", "pipeline", "action", "window"],
    do: String.to_existing_atom(t)

  defp cycle_type(_), do: :window

  defp engineer_bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> String.trim(token)
      _ -> nil
    end
  end

  defp with_engineer_bearer(conn, principals, fun) do
    case authorize(conn, principals) do
      :missing -> json(conn, 401, %{error: "missing bearer token"})
      {:ok, who} -> fun.(conn, who)
      _ -> json(conn, 403, %{error: "not allowed"})
    end
  end

  defp prior_error(reason) when is_binary(reason), do: reason
  defp prior_error(reason), do: inspect(reason)

  defp tag_writer(who, session) when is_binary(session) do
    case String.trim(session) do
      "" -> who
      label -> "#{who}:#{label}"
    end
  end

  defp tag_writer(who, _), do: who

  defp principal_identity(conn, audit_channel, act) do
    case authorize(conn, ["operator", "engineer"]) do
      {:ok, who} ->
        {:ok, who}

      :missing ->
        Crane.Audit.log(audit_channel, "identity_denied", %{act: act, token_present: false})
        json(conn, 401, %{ok: false, error: "missing bearer token"})

      _ ->
        Crane.Audit.log(audit_channel, "identity_denied", %{act: act, token_present: true})
        json(conn, 403, %{ok: false, error: "not allowed"})
    end
  end

  defp operator_identity(conn, act) do
    case authorize(conn, ["operator"]) do
      {:ok, who} ->
        {:ok, who}

      :missing ->
        Crane.Audit.log("operator", "identity_denied", %{act: act, token_present: false})
        json(conn, 401, %{ok: false, error: "unauthorized"})

      :header_mismatch ->
        Crane.Audit.log("operator", "identity_denied", %{act: act, principal_header: true})
        json(conn, 403, %{ok: false, error: "not allowed"})

      :denied ->
        Crane.Audit.log("operator", "identity_denied", %{act: act, token_present: true})
        json(conn, 401, %{ok: false, error: "unauthorized"})
    end
  end

  defp authorize(conn, principals) do
    case engineer_bearer_token(conn) do
      nil ->
        :missing

      token ->
        operator? = Crane.SenderAllowlist.allowed?("operator", token)
        engineer? = Crane.SenderAllowlist.allowed?("engineer", token)

        who =
          cond do
            operator? and engineer? ->
              Logger.error(
                "[router] one token is configured for both the operator and the engineer; refused"
              )

              nil

            operator? ->
              "operator"

            engineer? ->
              "engineer"

            true ->
              nil
          end

        cond do
          who == nil or who not in principals -> :denied
          get_req_header(conn, "x-crane-principal") not in [[], [who]] -> :header_mismatch
          true -> {:ok, who}
        end
    end
  end

  defp body_identity_note(payload, conn, key, actual) do
    case conn.body_params[key] do
      claimed when is_binary(claimed) and claimed != actual ->
        Map.put(
          payload,
          :note,
          "body-supplied #{key} #{inspect(claimed)} ignored; acted as #{inspect(actual)} (the bearer token's identity)"
        )

      _ ->
        payload
    end
  end

  defp task_bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> String.trim(token)
      _ -> nil
    end
  end

  defp handle_task_submission(conn, channel \\ "tasks") do
    goal = conn.body_params["goal"]

    if is_binary(goal) and String.trim(goal) != "" do
      {submitter, actor_id} =
        if channel == "operator",
          do: {"operator", Crane.Permissions.ChannelPolicy.channel_actor("operator")},
          else: {conn.body_params["submitter"] || "sibling-container", conn.body_params["actor_id"]}

      source_id = conn.body_params["source_id"]
      max_steps = conn.body_params["max_steps"] || 35

      role =
        case conn.body_params["role"] do
          r when r in ["agent", "user"] -> r
          _ -> "agent"
        end

      case Crane.AddressBoard.create(%{
             "title" => String.slice(goal, 0, 200),
             "role" => role,
             "channel" => channel,
             "submitter" => submitter,
             "context" => goal
           }) do
        {:ok, item} ->
          payload = %{
            "goal" => goal,
            "max_steps" => max_steps,
            "channel" => channel,
            "actor_id" => actor_id,
            "dialogue" => false
          }

          case Crane.JobQueue.enqueue("llm_react", payload,
                 handler: Crane.Jobs.LlmReact,
                 max_steps: max_steps
               ) do
            {:ok, job_id} ->
              Crane.Audit.log(channel, "job_dispatched", %{
                submitter: submitter,
                source_id: source_id,
                job_id: job_id,
                blackboard_id: item["id"]
              })

              json(conn, 201, %{ok: true, job_id: job_id, blackboard_id: item["id"]})

            {:error, reason} ->
              json(conn, 500, %{error: inspect(reason)})
          end

        {:error, reason} ->
          json(conn, 500, %{error: inspect(reason)})
      end
    else
      json(conn, 400, %{error: "missing or empty required field 'goal' (string)"})
    end
  end
end
