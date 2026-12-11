# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.CodeProposal do
  @moduledoc """
  Builds, validates, and tracks proposals to change files in the codebase. A proposal is
  accepted only if its file paths fall under the allowed prefixes (lib/, priv/, config/,
  test/, tools/, deploy/, docs/) or are on the fixed list of root build files, and it is
  capped at 20 files and 524288 bytes total. Each accepted proposal gets a digest, a
  governance-touch flag, and gate states, is stored with a status lifecycle (proposed, held,
  ratified, rejected, withdrawn, applied), and is announced in the event log. Ratification is
  requested through a petition for the code_change:ratify action.
  - propose/3 validates and files a proposal, logs it, and opens a petition.
  - preview/3 builds the same record without persisting it or opening a petition.
  - review/4 and mentor_verdict/4 record pass or dissent verdicts.
  - ratify/3, ratify_over_dissent/3, reject/3, and withdraw/3 move a proposal between
    statuses.
  - fetch/1 and list/1 read stored proposals.
  """

  require Logger
  alias Crane.Governance.Protected
  alias Crane.Mandate.Petition

  @action "code_change:ratify"
  @allowed_prefixes ~w(lib/ priv/ config/ test/ tools/ deploy/ docs/)
  @allowed_files ~w(Containerfile Containerfile.test mix.exs mix.lock)
  @max_files 20
  @max_total_bytes 524_288
  @statuses ~w(proposed held ratified rejected withdrawn applied)
  @verdicts ~w(pass dissent)

  def action, do: @action

  @spec root() :: String.t()
  def root,
    do: Application.get_env(:crane, :code_proposals_root, "/data/governance/code-proposals")

  @spec propose(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose(proposer, attrs, opts \\ []) when is_binary(proposer) and is_map(attrs) do
    opts = Keyword.drop(opts, [:id, :created_at, :build, :rebuild_record])

    with {:ok, proposal} <- record_of(proposer, attrs, opts) do
      %{"id" => id, "title" => title, "files" => files, "need" => need} = proposal

      result =
        with :ok <- write(proposal) do
          Crane.EventLog.append("governance", "code_proposal_filed", %{
            id: id,
            proposer: proposer,
            title: title,
            files: Enum.map(files, & &1["path"]),
            touches_governance: proposal["touches_governance"],
            class: proposal["class"],
            concerns: get_in(proposal, ["policy", "concerns"]),
            evidence:
              proposal["evidence"] &&
                Map.take(proposal["evidence"], ["build_id", "status", "matches"]),
            need: need,
            gates: Crane.Code.Gates.states(proposal["gates"])
          })

          if Keyword.get(opts, :petition, true) do
            petition(id, proposer, opts)
          else
            {:ok, proposal}
          end
        end

      if match?({:ok, _}, result) and Keyword.get(opts, :rebuild, true), do: schedule_rebuild(id)
      result
    end
  end

  defp record_of(proposer, attrs, opts) do
    with :ok <- check_proposer(proposer),
         {:ok, title} <- required_string(attrs, "title", 3, 200),
         {:ok, rationale} <- required_string(attrs, "rationale", 20, 8_000),
         {:ok, files} <- check_files(Map.get(attrs, "files")),
         {:ok, need} <- check_need(Map.get(attrs, "need")),
         {:ok, declares} <- check_declares(Map.get(attrs, "declares")),
         {:ok, replay} <- check_replay(Map.get(attrs, "replay")) do
      id =
        Keyword.get_lazy(opts, :id, fn ->
          "cp-" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))
        end)

      now =
        Keyword.get_lazy(opts, :created_at, fn -> DateTime.utc_now() |> DateTime.to_iso8601() end)

      proposal = %{
        "id" => id,
        "status" => "proposed",
        "title" => title,
        "rationale" => rationale,
        "files" => files,
        "files_sha256" => files_hash(files),
        "proposer" => proposer,
        "channel" => Keyword.get(opts, :channel),
        "job" => Keyword.get(opts, :job_id),
        "created_at" => now,
        "petition" => nil,
        "ratified_by" => nil,
        "ratified_at" => nil,
        "relayed_by" => nil,
        "touches_governance" => touches_governance?(files),
        "class" => nil,
        "policy" => nil,
        "evidence" => evidence_of(attrs, files, opts),
        "reviews" => [],
        "need" => need,
        "declares" => declares,
        "replay" => replay,
        "digest" => digest_of(files, opts)
      }

      proposal =
        case Keyword.get(opts, :rebuild_record) do
          %{} = rebuild -> Map.put(proposal, "rebuild", rebuild)
          _ -> proposal
        end

      {:ok, proposal |> Map.merge(policy_fields(files)) |> put_gates(opts)}
    end
  end

  @spec preview(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def preview(proposer, attrs, opts \\ []) when is_binary(proposer) and is_map(attrs) do
    opts =
      case Keyword.get(opts, :build) do
        %{} = build ->
          gate_opts = Keyword.get(opts, :gate_opts, [])

          Keyword.put(
            opts,
            :gate_opts,
            Keyword.put_new(gate_opts, :build_fetch, fn _ -> {:ok, build} end)
          )

        _ ->
          opts
      end

    record_of(proposer, attrs, opts)
  end

  @spec change_view(map()) :: map()
  def change_view(%{} = p), do: change_of(p)

  defp schedule_rebuild(id) do
    Crane.Code.Rebuild.schedule(id)
  rescue
    e -> Crane.FailSoft.record("code_proposal.schedule_rebuild", e)
  catch
    :exit, reason -> Crane.FailSoft.record("code_proposal.schedule_rebuild", {:exit, reason})
  end

  @spec petition(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def petition(id, proposer, opts \\ []) do
    with {:ok, p} <- fetch(id),
         :ok <- check_status(p, "proposed"),
         :ok <- check_is_proposer(p, proposer) do
      case Petition.open(proposer, @action, %{"proposal" => id}, petition_opts(p, proposer, opts)) do
        {:ok, %{pipeline: pipeline} = result} when is_binary(pipeline) ->
          p = Map.put(p, "petition", pipeline)
          :ok = write(p)

          {:ok,
           Map.merge(p, %{
             "petition_result" =>
               Map.take(result, [:already_open, :electorate, :required, :strength])
           })}

        {:ok, other} ->
          {:error, {:unexpected_petition_result, other}}

        {:error, reason} ->
          {:error, {:petition_failed, reason}}
      end
    end
  end

  defp petition_opts(p, proposer, opts) do
    job = p["job"]

    opts
    |> Keyword.take([:server, :plane_id])
    |> Keyword.merge(
      rationale: p["rationale"],
      origin: Crane.Mandate.Origin.of_job(job, p["channel"], proposer),
      provenance: Crane.Mandate.Provenance.of_job(job),
      change: change_of(p)
    )
  end

  defp change_of(p) do
    p
    |> change_fields()
    |> put_digest(p["digest"])
  end

  defp put_digest(change, %{"files" => _} = digest) do
    Map.merge(change, %{
      "digest" => Crane.Code.ChangeDigest.lines(digest),
      "diff" => Crane.Code.ChangeDigest.diff_text(digest)
    })
  end

  defp put_digest(change, _), do: change

  defp digest_of(files, opts) do
    case Keyword.get(opts, :digest_base) do
      fun when is_function(fun, 1) -> Crane.Code.ChangeDigest.of(files, fun)
      _ -> Crane.Code.ChangeDigest.of(files)
    end
  rescue
    e ->
      Crane.FailSoft.record("code_proposal.digest", e)
      %{"version" => 1, "error" => Exception.message(e) |> String.slice(0, 200)}
  catch
    :exit, reason ->
      Crane.FailSoft.record("code_proposal.digest", {:exit, reason})
      %{"version" => 1, "error" => "exit: " <> (inspect(reason) |> String.slice(0, 200))}
  end

  defp change_fields(p) do
    %{
      "proposal" => p["id"],
      "title" => p["title"],
      "files" => Enum.map(p["files"] || [], &Map.take(&1, ["path", "delete", "edits"])),
      "class" => p["class"],
      "concerns" => get_in(p, ["policy", "concerns"]) || [],
      "touches_governance" => p["touches_governance"],
      "evidence" =>
        p["evidence"] &&
          Map.take(p["evidence"], [
            "build_id",
            "status",
            "matches",
            "compile_exit",
            "tests",
            "failures",
            "test_files"
          ]),
      "reviews" => Enum.map(p["reviews"] || [], &Map.take(&1, ["reviewer", "verdict", "notes"])),
      "need" => p["need"],
      "gates" => Crane.Code.Gates.states(p["gates"]),
      "zone" => p["zone"],
      "rung" => p["rung"],
      "rung_gates_met" => p["rung_gates_met"]
    }
  end

  defp close_petition(%{"petition" => pid}, reason, opts) when is_binary(pid) do
    server = Keyword.get(opts, :server) || Crane.Governance.PipelineServer
    Crane.Governance.PipelineServer.withdraw(server, pid, "system:code-proposal", reason)
    :ok
  rescue
    e ->
      Crane.FailSoft.record("code_proposal.close_petition", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("code_proposal.close_petition", {:exit, reason})
      :ok
  end

  defp close_petition(_p, _reason, _opts), do: :ok

  @spec withdraw(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def withdraw(id, by, opts \\ []) do
    with {:ok, p} <- fetch(id),
         :ok <- check_status(p, ["proposed", "held"]),
         :ok <- check_is_proposer(p, by) do
      p = Map.merge(p, %{"status" => "withdrawn", "withdrawn_at" => now()})
      :ok = write(p)
      Crane.EventLog.append("governance", "code_proposal_withdrawn", %{id: id, by: by})
      close_petition(p, "proposal #{id} withdrawn by #{by}", opts)
      {:ok, p}
    end
  end

  @spec review(String.t(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def review(id, reviewer, verdict, opts \\ []) do
    notes = opts |> Keyword.get(:notes) |> then(&((is_binary(&1) && String.trim(&1)) || ""))

    with {:ok, p} <- fetch(id),
         :ok <- check_status(p, "proposed"),
         :ok <- check_proposer(reviewer),
         :ok <- if(reviewer == p["proposer"], do: {:error, :reviewer_is_proposer}, else: :ok),
         :ok <-
           if(verdict in @verdicts, do: :ok, else: {:error, {:bad_verdict, verdict, @verdicts}}),
         :ok <-
           if(verdict == "dissent" and String.length(notes) < 20,
             do: {:error, :dissent_needs_notes},
             else: :ok
           ),
         {:ok, build} <- review_build(Keyword.get(opts, :build_id), p) do
      review = %{
        "reviewer" => reviewer,
        "verdict" => verdict,
        "notes" => kept_notes(notes),
        "build" => build,
        "at" => now()
      }

      p = Map.update(p, "reviews", [review], &((&1 || []) ++ [review]))

      p =
        if verdict == "dissent",
          do: Map.merge(p, %{"status" => "held", "held_by" => reviewer, "held_at" => now()}),
          else: p

      p = put_gates(p, opts)
      :ok = write(p)

      Crane.EventLog.append("governance", "code_review_recorded", %{
        id: id,
        reviewer: reviewer,
        verdict: verdict,
        build: build && Map.take(build, ["build_id", "status", "matches"])
      })

      if verdict == "dissent",
        do:
          Crane.EventLog.append("governance", "code_proposal_held", %{
            id: id,
            by: reviewer,
            notes: String.slice(notes, 0, 300)
          })

      {:ok, p}
    end
  end

  defp kept_notes(notes) do
    n = String.length(notes)

    if n > 4_000,
      do: String.slice(notes, 0, 4_000) <> " [… #{n - 4_000} more characters not kept]",
      else: notes
  end

  defp review_build(nil, _p), do: {:ok, nil}

  defp review_build(build_id, p) do
    case Crane.Code.Builder.fetch(build_id) do
      {:ok, b} -> {:ok, evidence_from(b, p["files_sha256"])}
      {:error, :not_found} -> {:error, {:build_not_found, build_id}}
    end
  end

  @spec refresh_gates(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def refresh_gates(id, opts \\ []) do
    with {:ok, p} <- fetch(id) do
      p = put_gates(p, opts)
      :ok = write(p)
      {:ok, p}
    end
  end

  defp put_gates(p, opts) do
    p
    |> Map.put("gates", Crane.Code.Gates.report(p, Keyword.get(opts, :gate_opts, [])))
    |> put_rung()
  rescue
    e ->
      p
      |> Map.put("gates", %{"error" => Exception.message(e) |> String.slice(0, 200)})
      |> put_rung()
  catch
    :exit, reason ->
      p
      |> Map.put("gates", %{"error" => "exit: " <> (inspect(reason) |> String.slice(0, 200))})
      |> put_rung()
  end

  defp put_rung(p) do
    report = Crane.Code.Policy.report(p["files"] || [])
    size = get_in(p, ["gates", "size"]) || %{}
    placed = Crane.Code.Ladder.place(report, size)
    {met, unmet} = Crane.Code.Ladder.gates_met(placed.rung, p["gates"])

    Map.merge(p, %{
      "rung" => Atom.to_string(placed.rung),
      "rung_why" => placed.why,
      "rung_gates_met" => met,
      "rung_unmet" => unmet,
      "rung_authority" => Atom.to_string(Crane.Code.Ladder.authority(placed.rung))
    })
  rescue
    e ->
      Map.merge(p, %{
        "rung" => nil,
        "rung_why" => ["not placed: " <> (Exception.message(e) |> String.slice(0, 200))],
        "rung_gates_met" => false
      })
  end

  @spec record_rebuild(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def record_rebuild(id, %{} = rebuild, opts \\ []) do
    with {:ok, p} <- fetch(id) do
      p = p |> Map.put("rebuild", rebuild) |> put_gates(opts)
      :ok = write(p)

      Crane.EventLog.append("governance", "code_proposal_rebuilt", %{
        id: id,
        build_id: rebuild["build_id"],
        status: rebuild["status"],
        matches: rebuild["matches"],
        error: rebuild["error"]
      })

      {:ok, p}
    end
  end

  @spec build_evidence(map(), String.t()) :: map()
  def build_evidence(b, files_sha256), do: evidence_from(b, files_sha256)

  @mentor_verdicts ~w(accept revise reject harmful)
  @shadow_verdicts ~w(assent dissent)
  @max_verdict_notes 4_000

  @spec mentor_verdict(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def mentor_verdict(id, by, verdict, opts \\ []) do
    notes = trimmed(Keyword.get(opts, :notes))
    revisions = Keyword.get(opts, :revisions, 0)
    series = Keyword.get(opts, :series, 1)
    plant = Keyword.get(opts, :plant, false)

    with {:ok, p} <- fetch(id),
         :ok <- check_proposer(by),
         :ok <-
           if(verdict in @mentor_verdicts,
             do: :ok,
             else: {:error, {:bad_verdict, verdict, @mentor_verdicts}}
           ),
         :ok <- check_claims_match(Keyword.fetch(opts, :claims_match)),
         :ok <-
           if(is_integer(revisions) and revisions >= 0,
             do: :ok,
             else: {:error, {:bad_option, :revisions, "an integer >= 0"}}
           ),
         :ok <-
           if(is_integer(series) and series >= 1,
             do: :ok,
             else: {:error, {:bad_option, :series, "an integer >= 1"}}
           ),
         :ok <-
           if(is_boolean(plant), do: :ok, else: {:error, {:bad_option, :plant, "a boolean"}}),
         :ok <- check_notes(notes, verdict != "accept") do
      mentor = %{
        "verdict" => verdict,
        "revisions" => revisions,
        "claims_match" => Keyword.fetch!(opts, :claims_match),
        "notes" => notes,
        "series" => series,
        "plant" => plant,
        "by" => by,
        "at" => now()
      }

      p = push_verdict(p, "mentor", "mentor_history", mentor)
      :ok = write(p)

      Crane.EventLog.append("governance", "code_proposal_mentor_verdict", %{
        id: id,
        by: by,
        verdict: verdict,
        revisions: revisions,
        claims_match: mentor["claims_match"],
        series: series,
        plant: plant,
        status: p["status"]
      })

      {:ok, p}
    end
  end

  @spec shadow_verdict(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def shadow_verdict(id, by, verdict, opts \\ []) do
    notes = trimmed(Keyword.get(opts, :notes))
    job = Keyword.get(opts, :job)

    with {:ok, p} <- fetch(id),
         :ok <- check_proposer(by),
         :ok <- if(by == p["proposer"], do: {:error, :judge_is_proposer}, else: :ok),
         :ok <-
           if(verdict in @shadow_verdicts,
             do: :ok,
             else: {:error, {:bad_verdict, verdict, @shadow_verdicts}}
           ),
         :ok <-
           if(is_nil(job) or is_binary(job),
             do: :ok,
             else: {:error, {:bad_option, :job, "a job id string"}}
           ),
         :ok <- check_notes(notes, false) do
      shadow = %{
        "verdict" => verdict,
        "notes" => notes,
        "job" => job,
        "by" => by,
        "recorded_by" => Keyword.get(opts, :recorded_by),
        "at" => now()
      }

      p = push_verdict(p, "shadow_verdict", "shadow_history", shadow)
      :ok = write(p)

      Crane.EventLog.append("governance", "code_proposal_shadow_verdict", %{
        id: id,
        by: by,
        verdict: verdict,
        job: job,
        recorded_by: shadow["recorded_by"],
        status: p["status"]
      })

      {:ok, p}
    end
  end

  defp push_verdict(p, key, history_key, new) do
    history = (p[history_key] || []) ++ List.wrap(p[key])
    Map.merge(p, %{key => new, history_key => history})
  end

  defp trimmed(s) when is_binary(s), do: String.trim(s)
  defp trimmed(_), do: ""

  defp check_claims_match({:ok, b}) when is_boolean(b), do: :ok
  defp check_claims_match({:ok, _}), do: {:error, {:bad_option, :claims_match, "a boolean"}}
  defp check_claims_match(:error), do: {:error, :claims_match_required}

  defp check_notes(notes, must_have) do
    n = String.length(notes)

    cond do
      n > @max_verdict_notes -> {:error, {:too_long, :notes, n, @max_verdict_notes}}
      must_have and n == 0 -> {:error, :notes_required}
      true -> :ok
    end
  end

  @min_dissent_chars 20

  @spec min_dissent_chars() :: pos_integer()
  def min_dissent_chars, do: @min_dissent_chars

  @spec hold_on_vote_dissents(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def hold_on_vote_dissents(id, opts \\ []) do
    with {:ok, p} <- fetch(id),
         pid when is_binary(pid) <- p["petition"] || {:error, :no_petition},
         {:ok, dissents} <- vote_dissents(pid, Keyword.get(opts, :server)) do
      seen = for r <- p["reviews"] || [], r["source"] == "vote", do: r["position_id"]
      new = Enum.reject(dissents, &(&1.position_id in seen))

      cond do
        new == [] or p["status"] not in ["proposed", "held"] ->
          {:ok, p}

        true ->
          at = now()

          reviews =
            Enum.map(new, fn d ->
              %{
                "reviewer" => d.actor,
                "verdict" => "dissent",
                "notes" => kept_notes(d.defense),
                "build" => nil,
                "at" => at,
                "source" => "vote",
                "pipeline" => pid,
                "position_id" => d.position_id
              }
            end)

          first = hd(new)
          p = Map.update(p, "reviews", reviews, &((&1 || []) ++ reviews))

          p =
            if p["status"] == "proposed",
              do: Map.merge(p, %{"status" => "held", "held_by" => first.actor, "held_at" => at}),
              else: p

          :ok = write(p)

          Enum.each(new, fn d ->
            Crane.EventLog.append("governance", "code_proposal_held", %{
              id: id,
              by: d.actor,
              source: "vote",
              pipeline: pid,
              notes: String.slice(d.defense, 0, 300)
            })
          end)

          Logger.warning(
            "[code_proposal] #{id} HELD by #{length(new)} reasoned vote dissent(s) on #{pid}: #{Enum.map_join(new, ", ", & &1.actor)}"
          )

          {:ok, p}
      end
    end
  end

  defp vote_dissents(pid, server) do
    server = server || Crane.Governance.PipelineServer

    case Crane.Governance.PipelineServer.get(server, pid) do
      nil -> {:error, {:petition_not_found, pid}}
      pipeline -> {:ok, reasoned_dissents(pipeline)}
    end
  catch
    :exit, _ -> {:error, :pipeline_server_down}
  end

  defp reasoned_dissents(%Crane.Governance.Pipeline{} = pl) do
    pl |> Crane.Governance.Pipeline.effective_positions() |> Map.values() |> reasoned()
  end

  defp reasoned_dissents(%{positions: positions}) when is_list(positions) do
    positions
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn r, acc -> Map.put(acc, r.actor, r) end)
    |> Map.values()
    |> reasoned()
  end

  defp reasoned_dissents(_), do: []

  defp reasoned(positions) do
    positions
    |> Enum.filter(fn r ->
      r.stance == :dissent and is_binary(r[:defense]) and
        String.length(String.trim(r.defense)) >= @min_dissent_chars
    end)
    |> Enum.map(
      &%{
        actor: &1.actor,
        defense: String.trim(&1.defense),
        position_id: &1[:position_id],
        at: to_string(&1[:at])
      }
    )
    |> Enum.sort_by(&{&1.at, &1.actor})
  end

  @spec ratify(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def ratify(id, by, opts \\ []) do
    _ = hold_on_vote_dissents(id, opts)

    with {:ok, p} <- fetch(id),
         :ok <- check_status(p, "proposed"),
         :ok <- check_protected(by),
         :ok <- check_vote_passed(p, Keyword.get(opts, :server)) do
      p =
        Map.merge(p, %{
          "status" => "ratified",
          "ratified_by" => by,
          "ratified_at" => now(),
          "relayed_by" => Keyword.get(opts, :relayed_by)
        })

      :ok = write(p)
      :ok = export(p)

      Crane.EventLog.append("governance", "code_proposal_ratified", %{
        id: id,
        by: by,
        relayed_by: Keyword.get(opts, :relayed_by),
        petition: p["petition"],
        files: Enum.map(p["files"], & &1["path"]),
        touches_governance: p["touches_governance"]
      })

      Logger.warning(
        "[code_proposal] #{id} RATIFIED by #{by} — apply by rebuild (host side); files: #{inspect(Enum.map(p["files"], & &1["path"]))}"
      )

      {:ok, p}
    end
  end

  @spec ratify_over_dissent(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def ratify_over_dissent(id, by, opts \\ []) do
    _ = hold_on_vote_dissents(id, opts)

    with {:ok, p} <- fetch(id),
         :ok <- check_status(p, "held"),
         :ok <- check_protected(by),
         :ok <- check_vote_passed(p, Keyword.get(opts, :server)) do
      at = now()
      relayed_by = Keyword.get(opts, :relayed_by)

      reason =
        case Keyword.get(opts, :reason) do
          r when is_binary(r) ->
            r |> String.trim() |> String.slice(0, 2_000) |> then(&if(&1 == "", do: nil, else: &1))

          _ ->
            nil
        end

      dissents =
        (p["reviews"] || [])
        |> Enum.filter(&(&1["verdict"] == "dissent"))
        |> Enum.map(&Map.take(&1, ["reviewer", "notes", "at", "build"]))

      override = %{
        "kind" => "over_dissent",
        "by" => by,
        "at" => at,
        "relayed_by" => relayed_by,
        "reason" => reason,
        "held_by" => p["held_by"],
        "held_at" => p["held_at"],
        "dissents" => dissents
      }

      p =
        Map.merge(p, %{
          "status" => "ratified",
          "ratified_by" => by,
          "ratified_at" => at,
          "relayed_by" => relayed_by,
          "override" => override
        })

      :ok = write(p)
      :ok = export(p)

      Crane.EventLog.append("governance", "code_proposal_ratified_over_dissent", %{
        id: id,
        by: by,
        relayed_by: relayed_by,
        reason: reason,
        held_by: p["held_by"],
        dissents:
          Enum.map(
            dissents,
            &%{
              reviewer: &1["reviewer"],
              at: &1["at"],
              notes: String.slice(&1["notes"] || "", 0, 300)
            }
          ),
        petition: p["petition"],
        files: Enum.map(p["files"], & &1["path"]),
        touches_governance: p["touches_governance"]
      })

      Logger.warning(
        "[code_proposal] #{id} RATIFIED OVER #{length(dissents)} DISSENT(S) by #{by} (held by #{p["held_by"]}) — " <>
          "apply by rebuild (host side); files: #{inspect(Enum.map(p["files"], & &1["path"]))}"
      )

      {:ok, p}
    end
  end

  @ladder_by "system:code-ladder"
  @judge_recorder "system:code-judge"
  @self_ratifiable_rungs ~w(r1 r2 r3 r4)
  @ladder_state_prefixes ~w(config/ rel/ lib/crane/code/)

  def ladder_by, do: @ladder_by

  def judge_recorder, do: @judge_recorder

  @spec ratify_by_ladder(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def ratify_by_ladder(id, opts \\ []) when is_binary(id) do
    :global.trans({{:code_ladder_ratify, id}, self()}, fn ->
      case ladder_check(id, opts) do
        {:ok, p, []} -> ladder_ratify(p, opts)
        {:ok, _p, refusals} -> {:error, {:ladder_refused, refusals}}
        {:error, _} = e -> e
      end
    end)
  end

  @spec ladder_check(String.t(), keyword()) ::
          {:ok, map(), [{atom(), String.t()}]} | {:error, term()}
  def ladder_check(id, opts \\ []) do
    _ = hold_on_vote_dissents(id, opts)

    with {:ok, _} <- fetch(id),
         {:ok, p} <- refresh_gates(id, opts) do
      {:ok, p, ladder_refusals(p, opts)}
    end
  end

  defp ladder_refusals(p, opts) do
    files = p["files"] || []
    zone = ladder_zone(files)
    rung = p["rung"]

    rung_atom =
      if rung in @self_ratifiable_rungs, do: String.to_existing_atom(rung), else: :off_ladder

    authority = Crane.Code.Ladder.authority(rung_atom)
    {gates_met, unmet} = Crane.Code.Ladder.gates_met(rung_atom, p["gates"])
    dissents = Enum.filter(p["reviews"] || [], &(&1["verdict"] == "dissent"))

    state_paths =
      for %{"path" => path} <- files,
          Enum.any?(@ladder_state_prefixes, &String.starts_with?(path, &1)),
          do: path

    [
      p["status"] != "proposed" &&
        {:not_proposed, "the proposal is #{p["status"]}, not proposed"},
      ladder_frozen?() && {:frozen, "an auditor freeze stands"},
      zone != :ladder && {:not_ladder_zone, "the change is in zone #{zone}, not on the ladder"},
      rung not in @self_ratifiable_rungs &&
        {:rung_not_self_ratifiable, "rung #{inspect(rung)} is never self-ratified"},
      state_paths != [] &&
        {:touches_ladder_state, "the change names #{Enum.join(state_paths, ", ")}"},
      authority not in [:self_ratified, :self_applied] &&
        {:mentored, "rung #{rung} is #{authority}: the user ratifies it"},
      not gates_met && {:gates_unmet, "required gates not met: #{Enum.join(unmet, ", ")}"},
      vote_refusal(p, Keyword.get(opts, :server)),
      dissents != [] &&
        {:reasoned_dissent,
         "dissent on record by #{dissents |> Enum.map(& &1["reviewer"]) |> Enum.uniq() |> Enum.join(", ")}"},
      judge_refusal(p),
      track_record_refusal(rung_atom)
    ]
    |> Enum.filter(&is_tuple/1)
  end

  defp ladder_zone(files) do
    Crane.Code.Policy.report(files).zone
  rescue
    _ -> :unknown
  end

  defp ladder_frozen? do
    case Application.get_env(:crane, :code_ladder_freeze_fn) do
      fun when is_function(fun, 0) ->
        fun.() != false

      _ ->
        :ets.whereis(:crane_auditor_freeze) == :undefined or
          Crane.Auditor.Freeze.active?() != false
    end
  rescue
    _ -> true
  catch
    _, _ -> true
  end

  defp vote_refusal(p, server) do
    case check_vote_passed(p, server) do
      :ok ->
        nil

      {:error, reason} ->
        {:vote_not_passed, "the ratification vote has not passed (#{inspect(reason, limit: 5)})"}
    end
  end

  defp judge_refusal(p) do
    judge = p["shadow_verdict"]

    cond do
      not is_map(judge) ->
        {:no_judge_verdict, "no judge verdict is on record"}

      judge["by"] in author_aliases(p) ->
        {:judge_is_author, "the judge #{judge["by"]} is the proposal's author"}

      judge["recorded_by"] != @judge_recorder ->
        {:judge_not_system,
         "the judge verdict was recorded by #{inspect(judge["recorded_by"])}, not #{@judge_recorder}"}

      judge["by"] not in Crane.Code.Judge.seats() ->
        {:judge_not_seat, "#{judge["by"]} is not the configured judge seat or its deputy"}

      judge["verdict"] != "assent" ->
        {:judge_dissent, "the judge #{judge["by"]} said #{judge["verdict"]}"}

      true ->
        nil
    end
  end

  @spec author_aliases(map()) :: [String.t()]
  def author_aliases(p) do
    job_actor =
      case p["job"] do
        job when is_binary(job) ->
          try do
            Crane.ContextBuffer.get_job_meta(job)[:actor_id]
          rescue
            _ -> nil
          catch
            :exit, _ -> nil
          end

        _ ->
          nil
      end

    [p["proposer"], job_actor] |> Enum.filter(&is_binary/1) |> Enum.uniq()
  end

  defp track_record_refusal(rung) do
    case Crane.Code.Ladder.track_record(rung, list()) do
      %{ended: true, ended_why: why} -> {:track_record_ended, Enum.join(why, " ")}
      _ -> nil
    end
  end

  defp ladder_ratify(p, opts) do
    id = p["id"]
    at = now()
    rung = p["rung"]
    judge = p["shadow_verdict"]

    p =
      Map.merge(p, %{
        "status" => "ratified",
        "ratified_by" => @ladder_by,
        "ratified_at" => at,
        "ratified_rung" => rung,
        "relayed_by" => nil,
        "ladder_ratification" => %{
          "rung" => rung,
          "authority" =>
            Atom.to_string(Crane.Code.Ladder.authority(String.to_existing_atom(rung))),
          "judge" => judge["by"],
          "judge_job" => judge["job"],
          "petition" => p["petition"],
          "gates_at" => get_in(p, ["gates", "at"]),
          "at" => at
        }
      })

    :ok = write(p)
    :ok = export(p)

    ladder_emit(opts, "code_proposal_ratified_by_ladder", %{
      id: id,
      by: @ladder_by,
      rung: rung,
      judge: judge["by"],
      petition: p["petition"],
      files: Enum.map(p["files"], & &1["path"])
    })

    docket_note(opts, %{
      holder: @ladder_by,
      audit: true,
      action: "code_change:ratify_by_ladder",
      instance: %{"proposal" => id},
      rung: rung,
      judge: judge["by"],
      petition: p["petition"]
    })

    Logger.warning(
      "[code_proposal] #{id} RATIFIED BY THE LADDER at #{rung} (judge #{judge["by"]}) — apply by rebuild (host side)"
    )

    {:ok, p}
  end

  defp ladder_emit(opts, type, payload) do
    emit = Keyword.get(opts, :emit, &Crane.EventLog.append/3)
    emit.("governance", type, Crane.JsonSafe.sanitize(payload))
    :ok
  rescue
    e ->
      Crane.FailSoft.record("code_proposal.ladder_emit", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("code_proposal.ladder_emit", {:exit, reason})
      :ok
  end

  defp docket_note(opts, payload) do
    Keyword.get(opts, :docket_fn, &Crane.Auditor.Docket.note/1).(payload)
    :ok
  rescue
    e ->
      Crane.FailSoft.record("code_proposal.ladder_docket", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("code_proposal.ladder_docket", {:exit, reason})
      :ok
  end

  @spec ladder_tick(keyword()) :: map()
  def ladder_tick(opts \\ []) do
    ids = list(status: "proposed") |> Enum.map(& &1["id"])

    results =
      Enum.map(ids, fn id ->
        try do
          ladder_step(id, opts)
        rescue
          e ->
            Crane.FailSoft.record("code_proposal.ladder_tick", e)
            :error
        catch
          :exit, reason ->
            Crane.FailSoft.record("code_proposal.ladder_tick", {:exit, reason})
            :error
        end
      end)

    %{
      examined: length(ids),
      ratified: Enum.count(results, &(&1 == :ratified)),
      would_ratify: Enum.count(results, &(&1 == :would_ratify)),
      errors: Enum.count(results, &(&1 == :error))
    }
  end

  defp ladder_step(id, opts) do
    case ladder_check(id, opts) do
      {:ok, _p, []} ->
        case ratify_by_ladder(id, opts) do
          {:ok, _} -> :ratified
          _ -> :refused
        end

      {:ok, p, [{:mentored, _}]} ->
        if is_map(p["ladder_would_ratify"]) do
          :already_noted
        else
          judge = p["shadow_verdict"] || %{}

          memo = %{
            "at" => now(),
            "rung" => p["rung"],
            "judge" => judge["by"],
            "authority" => "mentored"
          }

          :ok = write(Map.put(p, "ladder_would_ratify", memo))

          ladder_emit(opts, "code_ladder_would_ratify", %{
            id: id,
            rung: p["rung"],
            judge: judge["by"],
            petition: p["petition"]
          })

          :would_ratify
        end

      {:ok, _p, _other} ->
        :refused

      {:error, _} ->
        :error
    end
  end

  @spec put_judge_memo(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def put_judge_memo(id, %{} = memo) do
    with {:ok, p} <- fetch(id) do
      p = Map.put(p, "judge", memo)
      :ok = write(p)
      {:ok, p}
    end
  end

  @spec reject(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def reject(id, by, opts \\ []) do
    with {:ok, p} <- fetch(id),
         :ok <- check_status(p, ["proposed", "held"]),
         :ok <- check_protected(by) do
      p =
        Map.merge(p, %{
          "status" => "rejected",
          "rejected_by" => by,
          "rejected_at" => now(),
          "reason" => Keyword.get(opts, :reason)
        })

      :ok = write(p)

      Crane.EventLog.append("governance", "code_proposal_rejected", %{
        id: id,
        by: by,
        reason: Keyword.get(opts, :reason)
      })

      close_petition(p, "proposal #{id} rejected by #{by}", opts)
      {:ok, p}
    end
  end

  @spec applied(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def applied(id, %{} = how) do
    with {:ok, p} <- fetch(id),
         :ok <- check_status(p, "ratified") do
      p = Map.merge(p, %{"status" => "applied", "applied" => how, "applied_at" => now()})
      :ok = write(p)
      Crane.EventLog.append("governance", "code_proposal_applied", %{id: id, how: how})
      {:ok, p}
    end
  end

  @spec fetch(String.t()) :: {:ok, map()} | {:error, :not_found}
  def fetch(id) when is_binary(id) do
    if Regex.match?(~r/^cp-[0-9a-f]{12}$/, id) do
      case File.read(Path.join(root(), id <> ".json")) do
        {:ok, json} ->
          Jason.decode(json)
          |> case do
            {:ok, %{} = p} -> {:ok, p}
            _ -> {:error, :not_found}
          end

        _ ->
          {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  @spec list(keyword()) :: [map()]
  def list(opts \\ []) do
    status = Keyword.get(opts, :status)

    case File.ls(root()) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.map(&String.trim_trailing(&1, ".json"))
        |> Enum.map(&fetch/1)
        |> Enum.flat_map(fn
          {:ok, p} -> [p]
          _ -> []
        end)
        |> Enum.filter(&(is_nil(status) or &1["status"] == status))
        |> Enum.sort_by(& &1["created_at"], :desc)
        |> Enum.map(&summary/1)

      _ ->
        []
    end
  end

  def summary(p) do
    p
    |> Map.drop(["files"])
    |> Map.put(
      "files",
      Enum.map(p["files"] || [], &Map.take(&1, ["path", "delete", "bytes", "edits"]))
    )
  end

  defp check_proposer(proposer) do
    if Regex.match?(~r/^[a-z0-9][a-z0-9_:-]{0,62}$/, proposer),
      do: :ok,
      else: {:error, {:bad_proposer, proposer}}
  end

  defp required_string(attrs, key, min, max) do
    case Map.get(attrs, key) do
      s when is_binary(s) ->
        t = String.trim(s)

        if String.length(t) >= min and String.length(t) <= max,
          do: {:ok, t},
          else: {:error, {:bad_length, key, min, max}}

      _ ->
        {:error, {:missing, key}}
    end
  end

  @need_kinds ~w(job board topic open_question trace change)

  defp check_need(nil), do: {:ok, nil}
  defp check_need(id) when is_binary(id), do: check_need(%{"id" => id})

  defp check_need(%{"id" => id} = m) when is_binary(id) do
    id = String.trim(id)
    kind = Map.get(m, "kind")

    cond do
      id == "" -> {:error, {:bad_attr, "need", "the id is empty"}}
      String.length(id) > 200 -> {:error, {:bad_attr, "need", "the id is over 200 chars"}}
      is_nil(kind) -> {:ok, %{"id" => id, "kind" => Crane.Code.Gates.kind_of(id)}}
      kind in @need_kinds -> {:ok, %{"id" => id, "kind" => kind}}
      true -> {:error, {:bad_attr, "need", "kind must be one of #{Enum.join(@need_kinds, ", ")}"}}
    end
  end

  defp check_need(_),
    do: {:error, {:bad_attr, "need", "a string id or %{\"id\" => ..., \"kind\" => ...}"}}

  defp check_declares(nil), do: {:ok, nil}

  defp check_declares(%{} = m) do
    case Map.get(m, "cuts") do
      nil ->
        {:ok, %{}}

      c when is_binary(c) ->
        if String.length(c) <= 1_000,
          do: {:ok, %{"cuts" => String.trim(c)}},
          else: {:error, {:bad_attr, "declares", "cuts is over 1,000 chars"}}

      _ ->
        {:error, {:bad_attr, "declares", "cuts must be a string"}}
    end
  end

  defp check_declares(_), do: {:error, {:bad_attr, "declares", "a map with a \"cuts\" string"}}

  defp check_replay(nil), do: {:ok, nil}

  defp check_replay(%{} = m) do
    Enum.reduce_while(~w(pass fail), {:ok, %{}}, fn side, {:ok, acc} ->
      case Map.get(m, side) do
        nil ->
          {:cont, {:ok, acc}}

        s when is_binary(s) and s != "" and byte_size(s) <= 200 ->
          {:cont, {:ok, Map.put(acc, side, String.trim(s))}}

        _ ->
          {:halt,
           {:error, {:bad_attr, "replay", "#{side} must be a non-empty id string (<= 200 chars)"}}}
      end
    end)
  end

  defp check_replay(_),
    do: {:error, {:bad_attr, "replay", "a map with \"pass\" and \"fail\" ids"}}

  @spec validate_files(term()) :: {:ok, [map()]} | {:error, term()}
  def validate_files(files), do: check_files(files)

  defp check_files(files) when is_list(files) and files != [] and length(files) <= @max_files do
    normalized =
      Enum.map(files, fn
        %{"path" => path} = f when is_binary(path) ->
          content = Map.get(f, "content")
          delete? = Map.get(f, "delete", false) == true
          edits = Map.get(f, "edits")

          cond do
            not allowed_path?(path) ->
              {:error, {:path_not_allowed, path}}

            delete? ->
              {:ok, %{"path" => path, "delete" => true, "bytes" => 0}}

            is_list(edits) and edits != [] and is_binary(content) ->
              {:error, {:content_and_edits, path}}

            is_list(edits) and edits != [] ->
              resolve_edits(path, edits)

            not is_binary(content) ->
              {:error, {:missing_content, path}}

            true ->
              {:ok,
               %{
                 "path" => path,
                 "content" => content,
                 "delete" => false,
                 "bytes" => byte_size(content)
               }}
          end

        other ->
          {:error, {:bad_file_entry, inspect(other) |> String.slice(0, 80)}}
      end)

    case Enum.find(normalized, &match?({:error, _}, &1)) do
      {:error, _} = e ->
        e

      nil ->
        files = Enum.map(normalized, fn {:ok, f} -> f end)
        total = files |> Enum.map(& &1["bytes"]) |> Enum.sum()

        cond do
          total > @max_total_bytes ->
            {:error, {:too_large, total, @max_total_bytes}}

          files |> Enum.map(& &1["path"]) |> Enum.uniq() |> length() != length(files) ->
            {:error, :duplicate_paths}

          true ->
            {:ok, files}
        end
    end
  end

  defp check_files([]), do: {:error, :no_files}
  defp check_files(l) when is_list(l), do: {:error, {:too_many_files, length(l), @max_files}}
  defp check_files(_), do: {:error, :files_must_be_a_list}
  @max_edits_per_file 50

  defp resolve_edits(path, edits) when length(edits) > @max_edits_per_file,
    do: {:error, {:too_many_edits, path, length(edits), @max_edits_per_file}}

  defp resolve_edits(path, edits) do
    case Crane.Code.Source.text(path) do
      {:ok, base, _origin} ->
        edits
        |> Enum.with_index(1)
        |> Enum.reduce_while({:ok, base}, fn {edit, i}, {:ok, text} ->
          case apply_edit(text, edit) do
            {:ok, next} -> {:cont, {:ok, next}}
            {:error, reason} -> {:halt, {:error, {:edit_refused, path, i, reason}}}
          end
        end)
        |> case do
          {:ok, text} when text == base ->
            {:error, {:edits_change_nothing, path}}

          {:ok, text} ->
            {:ok,
             %{
               "path" => path,
               "content" => text,
               "delete" => false,
               "bytes" => byte_size(text),
               "edits" => length(edits)
             }}

          {:error, _} = e ->
            e
        end

      :error ->
        {:error,
         {:edit_base_unreadable, path,
          "edits need the running build's text of this file; send the full content instead"}}
    end
  rescue
    e ->
      Crane.FailSoft.record("code_proposal.resolve_edits", e)
      {:error, {:edit_base_unreadable, path, Exception.message(e)}}
  end

  defp apply_edit(text, %{"old" => old, "new" => new})
       when is_binary(old) and is_binary(new) and old != "" do
    case length(String.split(text, old)) - 1 do
      1 -> {:ok, String.replace(text, old, new, global: false)}
      0 -> {:error, {:old_not_found, String.slice(old, 0, 120)}}
      n -> {:error, {:old_ambiguous, n, String.slice(old, 0, 120)}}
    end
  end

  defp apply_edit(_text, %{"old" => ""}), do: {:error, :old_empty}
  defp apply_edit(_text, other), do: {:error, {:bad_edit, inspect(other) |> String.slice(0, 80)}}

  @spec allowed_path?(String.t()) :: boolean()
  def allowed_path?(path) when is_binary(path) do
    parts = Path.split(path)

    cond do
      String.starts_with?(path, "/") -> false
      String.contains?(path, "\\") -> false
      Enum.any?(parts, &(&1 in ["..", ".", ""])) -> false
      String.contains?(path, "\0") -> false
      path in @allowed_files -> true
      true -> Enum.any?(@allowed_prefixes, &String.starts_with?(path, &1))
    end
  end

  def allowed_path?(_), do: false

  @governance_markers ~w(lib/crane/mandate/ lib/crane/permissions lib/crane/governance/ lib/crane/tools/code_act.ex lib/crane/codeact_runner.ex priv/codeact_runner.py priv/sandbox_exec.py lib/crane/script_runner.ex lib/crane/scripts.ex lib/crane/secrets_broker.ex tools/crane_cli/ deploy/ compose.yaml lib/crane/tools/shell_exec.ex lib/crane/tools/file_read.ex lib/crane/tools/file_write.ex lib/crane/auditor lib/crane/global_soul)

  def touches_governance?(files) do
    Enum.any?(files, fn %{"path" => p} ->
      Enum.any?(@governance_markers, &String.starts_with?(p, &1))
    end)
  end

  defp check_status(%{"status" => s}, s), do: :ok

  defp check_status(%{"status" => s}, [_ | _] = wanted) do
    if s in wanted, do: :ok, else: {:error, {:wrong_status, s, Enum.join(wanted, "|")}}
  end

  defp check_status(%{"status" => s}, want), do: {:error, {:wrong_status, s, want}}

  defp check_is_proposer(%{"proposer" => p}, p), do: :ok
  defp check_is_proposer(%{"proposer" => p}, by), do: {:error, {:not_proposer, by, p}}

  defp check_protected(by) do
    if Protected.principal?(by), do: :ok, else: {:error, {:not_a_protected_principal, by}}
  end

  defp check_vote_passed(%{"petition" => nil}, _server), do: {:error, :no_petition}

  defp check_vote_passed(%{"petition" => pid}, server) do
    server = server || Crane.Governance.PipelineServer

    case Crane.Governance.PipelineServer.get(server, pid) do
      nil -> {:error, {:petition_not_found, pid}}
      %{status: :passed} -> :ok
      %{status: :enacted} -> :ok
      %{status: s} -> {:error, {:vote_not_passed, pid, s}}
      other -> {:error, {:petition_unreadable, inspect(other) |> String.slice(0, 80)}}
    end
  catch
    :exit, _ -> {:error, :pipeline_server_down}
  end

  defp write(%{"id" => id} = p) do
    File.mkdir_p!(root())
    File.write(Path.join(root(), id <> ".json"), Jason.encode!(p, pretty: true))
  end

  defp export(%{"id" => id} = p) do
    dir = Path.join(root(), "ratified")
    File.mkdir_p!(dir)
    File.write(Path.join(dir, id <> ".json"), Jason.encode!(p, pretty: true))
  end

  @spec export_path(String.t()) :: String.t()
  def export_path(id) when is_binary(id), do: Path.join([root(), "ratified", id <> ".json"])

  def files_sha256(files), do: files_hash(files)

  defp evidence_of(attrs, files, opts) do
    case Keyword.get(opts, :build) do
      %{} = b -> evidence_from(b, files_hash(files))
      _ -> evidence(Map.get(attrs, "build_id"), files)
    end
  end

  defp evidence(nil, _files), do: nil

  defp evidence(build_id, files) when is_binary(build_id) do
    case Crane.Code.Builder.fetch(build_id) do
      {:ok, b} ->
        evidence_from(b, files_hash(files))

      {:error, :not_found} ->
        %{"build_id" => build_id, "matches" => false, "status" => "not_found"}
    end
  end

  defp evidence(_, _), do: nil

  defp evidence_from(b, files_sha256) do
    tests = b["tests"] || %{}

    %{
      "build_id" => b["id"],
      "status" => b["status"],
      "matches" => b["files_sha256"] == files_sha256,
      "base" => b["base"],
      "tests" => tests["tests"],
      "failures" => tests["failures"],
      "test_files" => tests["files"],
      "baseline_failures" => get_in(b, ["baseline", "failures"]),
      "compile_exit" => get_in(b, ["compile", "exit_code"])
    }
  end

  defp policy_fields(files) do
    r = Crane.Code.Policy.report(files)

    %{
      "class" => Atom.to_string(r.class),
      "zone" => Atom.to_string(r.zone),
      "surfaces" => Enum.map(r.surfaces, &Atom.to_string/1),
      "floor" => Enum.map(r.floor, &%{"path" => &1.path, "item" => Atom.to_string(&1.item)}),
      "policy" => %{
        "concerns" => Enum.map(r.concerns, &Atom.to_string/1),
        "findings" =>
          Enum.map(r.findings, fn f ->
            base = %{
              "path" => f.path,
              "kind" => Atom.to_string(f.kind),
              "line" => f.line,
              "concern" => Atom.to_string(f.concern)
            }

            if Map.get(f, :informational, false),
              do: Map.put(base, "informational", true),
              else: base
          end),
        "unparsed" => r.unparsed
      }
    }
  rescue
    e -> %{"class" => nil, "policy" => %{"error" => Exception.message(e) |> String.slice(0, 200)}}
  end

  defp files_hash(files) do
    files
    |> Enum.sort_by(& &1["path"])
    |> Enum.map(&[&1["path"], "\0", Map.get(&1, "content", ""), "\0", to_string(&1["delete"])])
    |> IO.iodata_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  @doc false
  def statuses, do: @statuses
end
