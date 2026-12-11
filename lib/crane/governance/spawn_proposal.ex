# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.SpawnProposal do
  @moduledoc """
  Governance module that turns a request for a new actor into a reviewable spawn proposal. It
  owns the questionnaire a proposer fills in and the validation of the resulting form,
  including a kebab-case actor id that is not already taken, a one-line role, and tools that
  must resolve. It also drives proposals through a governance pipeline: admission votes, a
  builder job, enactment, and a periodic sweep. Behavior is set by application config.
  - validate_form/2 checks a proposal form.
  - propose/3 and propose_from_triage/2 create proposals.
  - tick/1 advances pending proposals.
  - revise_acceptance/5 changes acceptance-test fields.
  """

  require Logger

  alias Crane.{ContextBuffer, EventLog}
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.Mandate.{Gate, PrivilegeGrant, Registry}
  alias Crane.Needs.{GapName, SpawnPolicy}
  alias __MODULE__.Trial

  @kind :actor_spawn
  @stream "governance"
  @forms_stream "governance:spawn_forms"
  @trials_stream "governance:spawn_trials"
  @system "system:spawn-sweep"
  @builder "system:actor-builder"
  @triage_proposer "system:gap-triage"
  @id_format ~r/^[a-z0-9][a-z0-9-]{0,62}$/
  @max_proposals_per_tick 1
  @cooldown_days 14
  @min_body 200
  @min_role_chars 12
  @max_role_chars 200
  @acceptance_max_steps 12
  @acceptance_timeout_s 2 * 3600
  @acceptance_infra_relaunches 2
  @memo :crane_spawn_proposal_memo
  @discretion "operator_discretion"
  @builder_actor "actor-builder"
  @build_max_steps 14
  @build_timeout_s 30 * 60
  @max_soul_bytes 64_000
  @max_expect_words 8
  @revisable ~w(acceptance_expect acceptance_goal acceptance_must_not acceptance_cases)
  @posture ~w(status prior_status agency_level tutor votes agency_votes confidence_scores branch_preferences
              connections curiosity_eligible owners access_grants open_read created_by created_at updated_at
              version stable fork_of supersedes promoted_at maintained_by contributors upstream_sha
              upstream_source upstream_at _tagged_by _endorsements)

  @questionnaire [
    %{
      name: "need",
      required: true,
      description:
        "the capability the new actor supplies, as a lookup would name it (e.g. 'pdf table extraction')"
    },
    %{
      name: "actor_id",
      required: true,
      description:
        "kebab-case id for the new actor (e.g. 'inpainting-specialist'); must not exist yet"
    },
    %{
      name: "purpose",
      required: true,
      description: "1-3 sentences: what the actor does, and for whom"
    },
    %{
      name: "role",
      required: true,
      description:
        "ONE line, 12-200 chars, what the actor does as a 'who does what' list would read it " <>
          "(a verb phrase, e.g. 'engraves music notation from a score description')"
    },
    %{
      name: "example_tasks",
      required: true,
      description:
        "one or more REAL requests it would have served, separated by ' | ' (the jobs that hit the gap)"
    },
    %{
      name: "how_to_work",
      required: true,
      description: "how it does the work: the steps, and which existing tool it calls for each"
    },
    %{
      name: "tools",
      required: false,
      description:
        "comma-separated EXISTING tools or actors it needs (its neighborhood), e.g. 'code_act, file_read'"
    },
    %{
      name: "acceptance_goal",
      required: true,
      description:
        "the goal of ONE test job it must pass once admitted: a small, real instance of the need"
    },
    %{
      name: "acceptance_expect",
      required: false,
      description:
        "a word or SHORT phrase (at most #{@max_expect_words} words) a passing answer must contain, case-insensitive — " <>
          "a path, an id, 'called no tool'; not a description of the answer. Empty = the test is run and recorded " <>
          "completed, NOT verified"
    },
    %{
      name: "boundaries",
      required: false,
      description: "what it must NOT do (other actors' work, outward sends, …)"
    }
  ]

  def kind, do: @kind

  @spec mode() :: :off | :observe
  def mode do
    case Application.get_env(:crane, :spawn_proposal_mode, :observe) do
      m when m in [:off, "off"] ->
        :off

      m when m in [:propose, "propose"] ->
        if :persistent_term.get({__MODULE__, :propose_retired_noted}, false) == false do
          :persistent_term.put({__MODULE__, :propose_retired_noted}, true)

          Logger.warning(
            "[spawn-proposal] :spawn_proposal_mode :propose is not supported — reading it as :observe; gap triage is the front door"
          )
        end

        :observe

      _ ->
        :observe
    end
  end

  @spec creation_route() :: :triage | :vote
  def creation_route do
    case Application.get_env(:crane, :spawn_creation_route, :triage) do
      m when m in [:vote, "vote"] -> :vote
      _ -> :triage
    end
  end

  @spec admission_vote?() :: boolean()
  def admission_vote?, do: Application.get_env(:crane, :spawn_admission_vote, false) == true

  @spec triage_arbiter() :: String.t()
  def triage_arbiter,
    do:
      Application.get_env(
        :crane,
        :spawn_triage_arbiter,
        Application.get_env(:crane, :graph_patch_arbiter, Crane.Principals.responsible())
      )

  def triage_proposer, do: @triage_proposer

  def builder, do: Application.get_env(:crane, :spawn_builder, @builder)

  @spec builder_mode() :: :mechanical | :llm
  def builder_mode do
    case Application.get_env(:crane, :spawn_builder_mode, :mechanical) do
      m when m in [:llm, "llm"] -> :llm
      _ -> :mechanical
    end
  end

  def builder_actor, do: Application.get_env(:crane, :spawn_builder_actor, @builder_actor)

  @spec trial_before_admission?() :: boolean()
  def trial_before_admission?,
    do: Application.get_env(:crane, :spawn_trial_before_admission, true) == true

  def cooldown_days,
    do: Application.get_env(:crane, :spawn_proposal_cooldown_days, @cooldown_days)

  @spec questionnaire() :: [map()]
  def questionnaire, do: @questionnaire

  @spec validate_form(map(), keyword()) :: {:ok, map()} | {:error, [String.t()]}
  def validate_form(form, opts \\ []) when is_map(form) do
    exists_fn = Keyword.get(opts, :exists_fn, &actor_exists?/1)
    resolves_fn = Keyword.get(opts, :resolves_fn, &resolves?/1)
    f = Map.new(form, fn {k, v} -> {to_string(k), v} end)
    text = fn k -> f |> Map.get(k) |> stringify() |> String.trim() end

    missing =
      for %{name: n, required: true} <- @questionnaire,
          text.(n) == "",
          do: "#{n} is required: " <> field_doc(n)

    id = text.("actor_id")

    id_problems =
      cond do
        id == "" ->
          []

        not Regex.match?(@id_format, id) or String.ends_with?(id, "-") ->
          [
            "actor_id '#{id}' is not kebab-case ([a-z0-9-], starts and ends alphanumeric, max 63 chars)"
          ]

        exists_fn.(id) ->
          ["actor_id '#{id}' already exists — a spawn never overwrites; pick another id"]

        true ->
          []
      end

    short =
      for k <- ~w(purpose how_to_work),
          (t = text.(k)) != "",
          String.length(t) < 20,
          do: "#{k} is too short to build from (#{String.length(t)} chars): " <> field_doc(k)

    role_problems = role_line_problems(text.("role"))

    tools =
      f |> Map.get("tools") |> list_of() |> Enum.map(&String.replace(&1, "_", "-")) |> Enum.uniq()

    unknown = Enum.reject(tools, resolves_fn)

    tool_problems =
      if unknown == [],
        do: [],
        else: [
          "tools names entries no registered tool or actor answers to: #{Enum.join(unknown, ", ")} — list only existing tools (find_capability finds them)"
        ]

    case missing ++
           id_problems ++
           short ++ role_problems ++ tool_problems ++ expect_problems(text.("acceptance_expect")) do
      [] ->
        {:ok,
         f
         |> Map.new(fn {k, v} ->
           {k, if(k == "tools", do: tools, else: v |> stringify() |> String.trim())}
         end)
         |> Map.put("tools", tools)}

      problems ->
        {:error, problems}
    end
  end

  @spec expect_problems(term()) :: [String.t()]
  def expect_problems(expect) do
    e = expect |> stringify() |> String.trim()
    words = e |> String.split(~r/\s+/, trim: true) |> length()

    if words > @max_expect_words do
      [
        "acceptance_expect is a #{words}-word description; the test grades it as a substring of the answer, so it " <>
          "would fail an actor that did the work. Name a word or short phrase " <>
          "(at most #{@max_expect_words} words) the passing answer will carry verbatim — a path, an id, a class name"
      ]
    else
      []
    end
  end

  @spec form_from_record(map()) :: map()
  def form_from_record(%{need: need} = record) do
    goals =
      record
      |> Map.get(:job_ids, [])
      |> Enum.map(&goal_of/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.take(3)

    examples =
      case goals do
        [] ->
          Enum.map_join(
            Enum.take(Map.get(record, :spellings, [need]), 3),
            " | ",
            &"a request for '#{&1}'"
          )

        gs ->
          Enum.map_join(gs, " | ", &String.slice(&1, 0, 240))
      end

    %{
      "need" => need,
      "actor_id" => suggested_id(need),
      "role" =>
        String.slice(
          "supplies '#{need}' (role line derived from the gap record by the sweep)",
          0,
          @max_role_chars
        ),
      "purpose" =>
        "Supplies '#{need}', which #{record.jobs} distinct job(s) on #{recurrence_of(record)} occasion(s) looked for " <>
          "in the last #{record.window_h} h and no actor or tool provided (also filed as: " <>
          "#{Enum.join(Enum.take(Map.get(record, :spellings, []), 5), ", ")}).",
      "example_tasks" => examples,
      "how_to_work" =>
        "Read the request, find the existing tools that can do the work with find_capability, call them " <>
          "with their own parameters, and report exactly what was produced and where. If the work needs a " <>
          "tool nobody has, say which in the answer instead of improvising.",
      "tools" => ["find-capability", "file-read"],
      "acceptance_goal" =>
        List.first(goals) ||
          "Explain, concretely, how you would supply '#{need}' with the tools you can call.",
      "acceptance_expect" => "",
      "boundaries" => "",
      "filled_by" =>
        "#{@system} (pre-filled from the gap record; no requester answered the questionnaire)"
    }
  end

  @spec pre_check(String.t(), keyword()) :: map()
  def pre_check(need, opts \\ []) when is_binary(need) do
    source = Keyword.get(opts, :source, :sweep)
    rec = Keyword.get_lazy(opts, :on_file, fn -> SpawnPolicy.on_file(need) end)
    spellings = Enum.uniq([need | (rec && rec.spellings) || []])
    holders_fn = Keyword.get(opts, :holders_fn, &related_holders/1)
    tools_fn = Keyword.get(opts, :tools_fn, &default_tools/0)
    mentioned_fn = Keyword.get(opts, :mentioned_fn, &default_mentioned/1)
    covered_fn = Keyword.get(opts, :covered_fn, &default_covered/1)
    open_fn = Keyword.get(opts, :open_fn, &open_or_declined/1)
    tools = tools_fn.()

    {rung, detail} =
      cond do
        source == :sweep and is_nil(rec) ->
          {:no_record, "nothing on file for '#{need}' in the window"}

        (h = Enum.flat_map(spellings, holders_fn) |> Enum.uniq_by(& &1.id)) != [] and
            (source in [:sweep, :triage] or Enum.any?(h, &(&1.status not in ["active", "idle"]))) ->
          {:holders_exist,
           "declared by " <>
             Enum.map_join(h, ", ", &"#{&1.id} (#{&1.status})") <>
             if(Enum.any?(h, &(&1.status not in ["active", "idle"])),
               do:
                 " — a declared, unroutable holder is admitted or staffed (Crane.Governance.Admission), never cloned",
               else:
                 " — routable already: a lookup miss on it is a naming problem, not a missing worker"
             )}

        (t = Enum.find(spellings, &SpawnPolicy.tool_name?(&1, tools))) != nil ->
          {:is_a_tool, "'#{t}' names a registered tool — a naming problem, not a missing worker"}

        (m = Enum.flat_map(spellings, mentioned_fn)) != [] ->
          {:parameter_value,
           "a tool parameter names it (" <>
             Enum.map_join(Enum.take(m, 3), ", ", &"#{&1.tool}.#{&1.param}") <>
             ") — a model/template/value, not a missing worker"}

        (c = covered_fn.(need)) != nil ->
          {:covered, "discovery resolves '#{need}' confidently to #{inspect(c)}, callable today"}

        not SpawnPolicy.worker_shaped?(need) ->
          {:not_worker_shaped,
           "'#{String.slice(need, 0, 80)}' reads as a question or sentence, not a capability"}

        source == :sweep and recurrence_of(rec) < SpawnPolicy.min_distinct_jobs() ->
          {:not_recurrent,
           "#{recurrence_of(rec)} occasion(s) (#{rec.jobs} job(s)) in #{rec.window_h} h; the floor is " <>
             "#{SpawnPolicy.min_distinct_jobs()} occasions — a conversation's turns are one occasion"}

        (o = open_fn.(need)) != nil ->
          {:already_proposed, o}

        true ->
          active = spellings |> Enum.flat_map(holders_fn) |> Enum.uniq_by(& &1.id)

          {:warranted,
           if(rec,
             do:
               "#{recurrence_of(rec)} occasion(s), #{rec.jobs} distinct job(s), in #{rec.window_h} h under " <>
                 "#{length(rec.spellings)} spelling(s)",
             else: "an explicit request"
           ) <>
             case active do
               [] ->
                 "; nobody declares it"

               hs ->
                 "; ALSO declared by " <>
                   Enum.map_join(hs, ", ", &"#{&1.id} (#{&1.status})") <>
                   " — the voters judge whether a second specialist is needed"
             end}
      end

    result = %{
      verdict: if(rung == :warranted, do: :warranted, else: :refused),
      rung: rung,
      need: need,
      source: source,
      detail: detail,
      record: rec && Map.drop(rec, [:all_job_ids])
    }

    if Keyword.get(opts, :record, true), do: emit("spawn_precheck", precheck_payload(result))
    result
  rescue
    e ->
      Logger.warning(
        "[spawn-proposal] pre-check failed for #{inspect(need)}: #{Exception.message(e)}"
      )

      %{
        verdict: :refused,
        rung: :error,
        need: need,
        source: Keyword.get(opts, :source, :sweep),
        detail: Exception.message(e),
        record: nil
      }
  end

  @spec sweep(keyword()) :: map()
  def sweep(opts \\ []) do
    mode = Keyword.get(opts, :mode, mode())

    if mode == :off do
      %{mode: :off, assessed: 0, warranted: 0, proposed: 0, observed: 0}
    else
      ensure_memo()
      floor = SpawnPolicy.min_distinct_jobs()

      clusters =
        Keyword.get_lazy(opts, :clusters, fn -> SpawnPolicy.clusters() end)
        |> Enum.filter(&(recurrence_of(&1) >= floor))

      checked =
        Enum.map(clusters, fn c ->
          pre = pre_check(c.need, Keyword.merge(opts, source: :sweep, on_file: c, record: false))
          if changed?(c, pre), do: emit("spawn_precheck", precheck_payload(pre))
          {c, pre}
        end)

      warranted = Enum.filter(checked, fn {_c, pre} -> pre.verdict == :warranted end)

      acted =
        warranted
        |> Enum.take(@max_proposals_per_tick)
        |> Enum.map(fn {c, _pre} ->
          form = form_from_record(c)

          if memo_once({:would_propose, c.key}) do
            emit("spawn_would_propose", %{
              need: c.need,
              key: c.key,
              jobs: c.jobs,
              occasions: recurrence_of(c),
              form: form,
              mode: to_string(mode)
            })
          end

          :observed
        end)

      %{
        mode: mode,
        assessed: length(checked),
        warranted: length(warranted),
        proposed: Enum.count(acted, &match?({:ok, %{already_open: false}}, &1)),
        observed: Enum.count(acted, &(&1 == :observed))
      }
    end
  rescue
    e ->
      Logger.warning("[spawn-proposal] sweep failed: #{Exception.message(e)}")
      %{mode: mode(), assessed: 0, warranted: 0, proposed: 0, observed: 0}
  end

  @spec propose(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose(form, proposed_by, opts \\ []) when is_map(form) and is_binary(proposed_by) do
    server = Keyword.get(opts, :server, PipelineServer)
    source = Keyword.get(opts, :source, :request)

    with :ok <- if(Keyword.get(opts, :mode, mode()) == :off, do: {:error, :off}, else: :ok),
         {:ok, form} <- tag(validate_form(form, opts), :form),
         need = form["need"],
         :vote <- route_request(form, proposed_by, opts),
         existing when is_nil(existing) <- open_vote_for(need, server),
         pre = pre_check(need, Keyword.merge(opts, source: source)),
         :warranted <-
           if(pre.verdict == :warranted,
             do: :warranted,
             else: {:error, {:pre_check, pre.rung, pre.detail}}
           ),
         {threshold, scope, regime, required} <-
           PrivilegeGrant.vote_regime([proposed_by], proposed_by, []) do
      rec = pre.record
      id = form["actor_id"]

      subject = %{
        "stage" => "vote",
        "need" => need,
        "need_key" => GapName.key(need),
        "actor_id" => id,
        "action" => "spawn_actor",
        "holder" => builder(),
        "form_json" => Jason.encode!(form),
        "evidence" => precheck_payload(pre),
        "source" => to_string(source),
        "group" => Keyword.get(opts, :group),
        "proposed_by" => proposed_by,
        "job_id" => Keyword.get(opts, :job_id),
        "channel" => Keyword.get(opts, :channel),
        "electorate" => regime,
        "tier" => "strong",
        "summary" =>
          "create a new specialist actor '#{id}' to supply '#{need}'" <>
            if(rec,
              do: " (#{rec.jobs} distinct job(s) in #{rec.window_h} h hit this gap)",
              else: " (requested by #{proposed_by})"
            ) <>
            ". Purpose: #{String.slice(form["purpose"], 0, 300)}",
        "then" =>
          "a PASSED vote mints one spawn_actor mandate for #{builder()} keyed to '#{id}'; the actor is built from " <>
            "the questionnaire, starts shadow, proposes its own admission, and is post-checked. No operator " <>
            "ratification: it is granted no standing privilege."
      }

      case PipelineServer.propose(server, @kind, subject, proposed_by,
             threshold: threshold,
             scope: scope
           ) do
        {:ok, %Pipeline{} = p} ->
          emit("actor_spawn_proposed", %{
            pipeline: p.id,
            need: need,
            actor_id: id,
            proposed_by: proposed_by,
            source: to_string(source),
            electorate: regime,
            required: required,
            roster: scope.descriptor["roster"],
            status: p.status
          })

          Logger.info(
            "[spawn-proposal] vote #{p.id}: #{proposed_by} proposes '#{id}' for '#{need}' (#{regime}, required #{required})"
          )

          {:ok,
           %{
             pipeline: p.id,
             status: p.status,
             electorate: regime,
             required: required,
             voters: scope.descriptor["roster"] || [],
             actor_id: id,
             already_open: false
           }}

        {:error, _} = err ->
          err
      end
    else
      %Pipeline{} = p ->
        {:ok,
         %{
           pipeline: p.id,
           status: p.status,
           electorate: p.subject["electorate"],
           required: nil,
           voters: (p.scope && p.scope.descriptor["roster"]) || [],
           actor_id: p.subject["actor_id"],
           already_open: true
         }}

      {:routed, r} ->
        {:ok, r}

      {:error, _} = err ->
        err
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp llm_build?(%Pipeline{id: vote_id, subject: s}, opts) do
    soul_fn = Keyword.get(opts, :soul_fn, &EDS.get_soul/1)

    Keyword.get(opts, :builder_mode, builder_mode()) == :llm and not is_binary(s["soul_content"]) and
      :ets.lookup(@memo, {:build_tried, vote_id}) == [] and
      case soul_fn.(builder_actor()) do
        nil -> false
        soul -> soul[:status] in ["active", "idle"] and (soul[:agency_level] || 0) >= 1
      end
  rescue
    _ -> false
  end

  defp build_state(vote_id) do
    case :ets.lookup(@memo, {:build, vote_id}) do
      [{_, st}] -> st
      _ -> nil
    end
  end

  @doc false
  def builder_outcome(job_id) do
    case Crane.StepBudget.status(job_id) do
      {:error, :not_registered} ->
        case acceptance_outcome(job_id) do
          :running -> {:done, :no_ending, "the job is gone and wrote no ending"}
          done -> done
        end

      _ ->
        :running
    end
  rescue
    _ -> :running
  catch
    :exit, _ -> :running
  end

  defp build_over?(%{job: job, since: since}, opts) do
    job_fn = Keyword.get(opts, :job_fn, &builder_outcome/1)
    job_fn.(job) != :running or DateTime.diff(DateTime.utc_now(), since) > @build_timeout_s
  end

  defp launch_builder(%Pipeline{id: vote_id, subject: s} = p, opts) do
    registry = Keyword.get(opts, :registry, Registry)
    holder = builder_actor()
    id = s["actor_id"]

    enqueue_fn =
      Keyword.get_lazy(opts, :builder_enqueue_fn, fn ->
        Application.get_env(:crane, :spawn_builder_enqueue_fn, &enqueue_builder/1)
      end)

    :ets.insert(@memo, {{:build_tried, vote_id}, true})

    with {:ok, form} <- Jason.decode(s["form_json"] || "{}"),
         {:ok, mandate} <-
           Registry.issue(registry, %{
             action: "spawn_actor",
             instance: %{"actor_id" => id},
             holder: holder,
             source: %{type: :pipeline, ref: vote_id},
             cycle: %{type: :pipeline, ref: vote_id},
             ttl_seconds: 24 * 3600,
             issued_by: "actor_spawn:#{vote_id}",
             note: "the electorate passed #{vote_id}: #{holder} builds '#{id}' for '#{s["need"]}'"
           }),
         {:ok, job_id} <- enqueue_fn.(builder_job_payload(p, form)) do
      st = %{job: job_id, since: DateTime.utc_now(), mandate: mandate.id, holder: holder}
      :ets.insert(@memo, {{:build, vote_id}, st})

      emit("actor_spawn_building", %{
        pipeline: vote_id,
        actor_id: id,
        need: s["need"],
        builder: holder,
        job_id: job_id,
        mandate: mandate.id,
        asks: asker_of(s)
      })

      Logger.info("[spawn-proposal] #{vote_id}: #{holder} is building '#{id}' in #{job_id}")

      unless Keyword.get(opts, :watch, true) == false,
        do: spawn(fn -> watch_build(vote_id, job_id, opts) end)

      {:ok, %{building: job_id, actor_id: id, mandate: mandate.id, builder: holder}}
    else
      other ->
        emit("actor_spawn_builder_fallback", %{
          pipeline: vote_id,
          actor_id: id,
          need: s["need"],
          reason: "could not launch: #{inspect(other, limit: 8)}"
        })

        revoke_builder_keys(registry, id, holder, "the builder job could not be launched")
        build_mechanically(p, opts)
    end
  end

  @doc false
  def watch_build(vote_id, job_id, opts \\ []) do
    job_fn = Keyword.get(opts, :job_fn, &builder_outcome/1)
    deadline = System.monotonic_time(:millisecond) + @build_timeout_s * 1000

    Stream.repeatedly(fn ->
      cond do
        job_fn.(job_id) != :running -> :ended
        System.monotonic_time(:millisecond) > deadline -> :timeout
        true -> Process.sleep(Keyword.get(opts, :watch_interval_ms, 1_000)) && nil
      end
    end)
    |> Enum.find(&(&1 != nil))

    enact(vote_id, Keyword.put(opts, :conclude, true))
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp conclude_build(%Pipeline{id: vote_id, subject: s} = p, st, opts) do
    server = Keyword.get(opts, :server, PipelineServer)
    registry = Keyword.get(opts, :registry, Registry)
    soul_fn = Keyword.get(opts, :soul_fn, &EDS.get_soul/1)
    job_fn = Keyword.get(opts, :job_fn, &builder_outcome/1)
    id = s["actor_id"]
    :ets.delete(@memo, {:build, vote_id})

    case soul_fn.(id) do
      nil ->
        ending =
          case job_fn.(st.job) do
            {:done, status, text} ->
              "its job #{st.job} ended #{inspect(status)} without building: #{String.slice(to_string(text), 0, 300)}"

            other ->
              "its job #{st.job} did not end in time (#{inspect(other)})"
          end

        revoke_builder_keys(
          registry,
          id,
          st.holder,
          "the builder did not build: the questionnaire is rendered instead"
        )

        emit("actor_spawn_builder_fallback", %{
          pipeline: vote_id,
          actor_id: id,
          need: s["need"],
          builder: st.holder,
          job_id: st.job,
          reason: ending
        })

        Logger.warning(
          "[spawn-proposal] #{vote_id}: #{st.holder} did not build '#{id}' (#{ending}); rendering the questionnaire"
        )

        build_mechanically(p, opts)

      _soul ->
        {:ok, form} = Jason.decode(s["form_json"] || "{}")
        path = Path.join([EDS.actors_root(), id, "soul.md"])

        admission =
          case Crane.Governance.Admission.open_admission(id) do
            %Pipeline{id: ref, subject: subject} ->
              %{pipeline: ref, arbiter: subject["arbiter"], status: :open, error: nil}

            _ ->
              %{
                pipeline: nil,
                arbiter: nil,
                status: :not_proposed,
                error: "no open admission for #{id}"
              }
          end

        spawned = %{actor_id: id, path: path, admission: admission, created_by: st.holder}
        tutor = hand_over(id, s, st.holder)

        post =
          postcheck(id, s["need"], form, Keyword.merge(opts, stage: :spawned, spawned: spawned))

        _ = PipelineServer.enact(server, vote_id)

        emit("actor_spawn_enacted", %{
          pipeline: vote_id,
          actor_id: id,
          need: s["need"],
          mandate: st.mandate,
          regime: s["electorate"],
          built_from: "a soul #{st.holder} wrote in #{st.job}",
          built_by: st.holder,
          builder_job: st.job,
          inquiries: inquiries_of(st.job),
          admission: Map.take(admission, [:pipeline, :arbiter, :status, :error]),
          requested_by: s["proposed_by"],
          tutor: tutor,
          postcheck_passed: post.passed
        })

        remember(
          vote_id,
          {:ok,
           %{
             actor_id: id,
             mandate: st.mandate,
             postcheck: post,
             spawned: spawned,
             admitted: nil,
             built_by: st.holder,
             builder_job: st.job
           }}
        )
    end
  end

  defp hand_over(id, %{"source" => "request", "proposed_by" => by}, builder)
       when is_binary(by) and by != builder do
    case EDS.assign_tutor(id, by, builder) do
      :ok -> by
      {:error, reason} -> "#{builder} (hand-over to #{by} refused: #{inspect(reason)})"
    end
  rescue
    e -> "#{builder} (#{Exception.message(e)})"
  catch
    :exit, r -> "#{builder} (#{inspect(r)})"
  end

  defp hand_over(_id, _s, builder), do: builder

  defp revoke_builder_keys(registry, id, holder, reason) do
    case Registry.check("spawn_actor", %{"actor_id" => id}, holder) do
      {:ok, m} -> Registry.revoke(registry, m.id, holder, reason)
      _ -> :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp inquiries_of(job_id) do
    for q <- Crane.InquiryServer.all(), q.from_job == job_id do
      %{
        id: q.id,
        to: q.to,
        status: q.status,
        answered_by: q.answered_by,
        via: q.via,
        answered: Map.keys(q.answers),
        unknown: Enum.map(q.unknown, & &1.name)
      }
    end
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.inquiries_of", e)
      []
  end

  defp asker_of(%{"source" => "sweep"}), do: @system
  defp asker_of(%{"proposed_by" => by}) when is_binary(by), do: by
  defp asker_of(_), do: @system

  defp enqueue_builder(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  @spec builder_job_payload(Pipeline.t(), map()) :: map()
  def builder_job_payload(%Pipeline{id: vote_id, subject: s} = p, form) do
    channel = Application.get_env(:crane, :spawn_builder_channel, "curiosity_loop")

    %{
      "goal" => builder_goal(p, form),
      "max_steps" => @build_max_steps,
      "channel" => channel,
      "actor_id" => builder_actor(),
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: channel},
      "routing_profile" => "stronger",
      "spawn_build" => %{"pipeline" => vote_id, "actor_id" => s["actor_id"], "need" => s["need"]}
    }
  end

  @doc false
  def builder_goal(%Pipeline{id: vote_id, subject: s}, form) do
    id = s["actor_id"]
    need = s["need"]
    asker = asker_of(s)
    sweep? = asker == @system

    field = fn k ->
      case form[k] |> stringify() |> String.trim() do
        "" -> "(empty)"
        v -> String.slice(v, 0, 500)
      end
    end

    """
    BUILD AN ACTOR. The electorate passed #{vote_id}: a new specialist "#{id}" is to be built to supply \
    "#{need}". You are #{builder_actor()} and you hold the one spawn_actor mandate for "#{id}" — nothing \
    else can be created with it.

    What was voted on — the questionnaire, filled by #{form["filled_by"] || asker}:
      purpose: #{field.("purpose")}
      example_tasks: #{field.("example_tasks")}
      how_to_work: #{field.("how_to_work")}
      tools: #{field.("tools")}
      boundaries: #{field.("boundaries")}
      acceptance_goal: #{field.("acceptance_goal")}
      acceptance_expect: #{field.("acceptance_expect")}

    What the record shows: #{String.slice(to_string(evidence(s, :detail)), 0, 400)}

    #{if sweep? do
      "Nobody asked for this actor: the sweep proposed it because the need recurred, and it filled the form from " <> "its records. It answers questions from those records — the real requests of the jobs that needed this, " <> "the names they used, what they called — and says \"unknown\" for what the records do not hold, which " <> "includes how the work should be done. Ask it with inquiry: action=\"ask\", to=\"#{asker}\", " <> "ref={\"need\": \"#{need}\"}, topic, questions. Its answer also carries the whole record (\"evidence\")."
    else
      "#{asker} asked for this actor and knows what it is for. Ask with inquiry: action=\"ask\", to=\"#{asker}\", " <> "topic, questions."
    end}

    This job is two calls: inquiry, once, then spawn_actor. In order:
    1. Read the form as the model that will have to WORK from the soul. What would it not know? Usually: what \
    exactly it produces and for whom, the steps and which tool does each, what it must not do, one real test.
    2. Ask for exactly that in ONE inquiry, at most 6 questions, each a field {name, question, type}. Do not ask \
    what the form already answers, and put no example answers in a question. When inquiry returns status \
    "answered" you HOLD the answers: asking again returns the same ones. Your next call is spawn_actor.
    3. Read the answers. A field that came back "unknown" was NOT answered: decide it yourself from the rest, \
    and in the soul say that it is your decision. Never write an unknown as if it had been given. An answer \
    that is not "grounded" is the answerer's inference: you may use it, and say in the soul that it is one.
    4. Write the whole soul.md and create the actor: spawn_actor with actor_id="#{id}", rationale (one sentence: \
    the vote and the need), and soul — a "---" block with id: #{id}, capabilities (a list; the first is \
    "#{need}"), tags, neighborhood (the tools the form names: #{field.("tools")}), then "---" and the body: what \
    the actor does; when it is asked; how it works, step by step, naming the tool for each step; its boundaries; \
    its acceptance test. Do not look the tools up: spawn_actor checks that each exists and says which do not. \
    Whether a tool is open to you on this channel does not matter — the new actor runs in its own jobs.
    5. If spawn_actor returns problems, fix exactly those and call it once more.
    6. When spawn_actor returns the actor, call done with status "success", the actor's id, and which parts of \
    the soul came from answers and which you decided.
    """
    |> String.trim()
  end

  def discretion, do: @discretion

  @spec from_soul(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, [String.t()]}
  def from_soul(actor_id, content, opts \\ []) when is_binary(actor_id) and is_binary(content) do
    exists_fn = Keyword.get(opts, :exists_fn, &actor_exists?/1)
    resolves_fn = Keyword.get(opts, :resolves_fn, &resolves?/1)
    {fields, body} = Crane.SoulUpstream.parse(content)
    fm = Map.new(fields)
    body = String.trim(body)
    caps = yaml_list(fm["capabilities"])

    neighborhood =
      fm["neighborhood"] |> yaml_list() |> Enum.map(&String.replace(&1, "_", "-")) |> Enum.uniq()

    declared_id = yaml_scalar(fm["id"])
    type = yaml_scalar(fm["type"])
    role_line = yaml_scalar(fm["role"]) |> blank_to_nil()
    code = Enum.filter(~w(module handler), &Map.has_key?(fm, &1))
    unresolved = Enum.reject(neighborhood, resolves_fn)

    problems =
      [
        fields == [] &&
          "the text has no frontmatter: a soul.md opens with a `---` block naming at least `capabilities`",
        byte_size(content) > @max_soul_bytes &&
          "the text is #{byte_size(content)} bytes; a new actor's soul is at most #{@max_soul_bytes}",
        (not Regex.match?(@id_format, actor_id) or String.ends_with?(actor_id, "-")) &&
          "actor_id '#{actor_id}' is not kebab-case ([a-z0-9-], starts and ends alphanumeric, max 63 chars)",
        declared_id not in [nil, actor_id] &&
          "the soul's own `id: #{declared_id}` is not the id it was pushed for ('#{actor_id}')",
        exists_fn.(actor_id) &&
          "actor '#{actor_id}' already exists — a soul pushed for an existing actor is staged as its upstream candidate, never created over it",
        type not in [nil, "specialist"] &&
          "type '#{type}' cannot be created by a push: a pushed soul is a specialist's guidance (tool, store, channel and service actors arrive with the release or the door that builds them)",
        code != [] &&
          "remove #{inspect(code)}: a pushed soul never names executable code — tool code is a release artefact and its soul arrives with the rebuild that ships it",
        fields != [] and caps == [] &&
          "capabilities is required: at least one capability a lookup would name",
        fields != [] and role_line == nil &&
          "role is required: one `role:` line in the frontmatter saying what the actor does, as a 'who does what' list reads it",
        is_binary(role_line) and role_line_problems(role_line) != [] &&
          hd(role_line_problems(role_line)),
        String.length(body) < @min_body &&
          "the body is #{String.length(body)} characters; a soul under #{@min_body} is a shell — say what the actor does, when, and how",
        unresolved != [] &&
          "neighborhood names entries no registered tool or actor answers to: #{Enum.join(unresolved, ", ")}"
      ]
      |> Enum.filter(&is_binary/1)

    case problems do
      [] ->
        {:ok,
         %{
           actor_id: actor_id,
           need: hd(caps),
           role: role_line,
           capabilities: caps,
           tags: yaml_list(fm["tags"]),
           neighborhood: neighborhood,
           body: body,
           purpose: first_paragraph(body),
           ignored: fm |> Map.keys() |> Enum.filter(&(&1 in @posture)) |> Enum.sort(),
           sha: Crane.SoulUpstream.essence_sha(content)
         }}

      problems ->
        {:error, problems}
    end
  end

  @spec soul_id(String.t()) :: String.t() | nil
  def soul_id(content) when is_binary(content) do
    {fields, _body} = Crane.SoulUpstream.parse(content)
    fields |> Map.new() |> Map.get("id") |> yaml_scalar()
  end

  def soul_id(_), do: nil

  @spec creation_regime(keyword() | map()) :: :operator_discretion | :vote
  def creation_regime(standing) do
    standing = Map.new(standing)

    if Map.get(standing, :door) == :operator_push and Map.get(standing, :operator?) == true,
      do: :operator_discretion,
      else: :vote
  end

  @spec propose_soul(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def propose_soul(actor_id, content, pushed_by, opts \\ [])
      when is_binary(actor_id) and is_binary(content) and is_binary(pushed_by) do
    server = Keyword.get(opts, :server, PipelineServer)
    regime = creation_regime(Keyword.take(opts, [:door, :operator?]))

    with :ok <- if(Keyword.get(opts, :mode, mode()) == :off, do: {:error, :off}, else: :ok),
         {:ok, req} <- tag(from_soul(actor_id, content, opts), :soul),
         [] <- expect_problems(Keyword.get(opts, :acceptance_expect)),
         :ok <- guard_soul(content, actor_id, regime),
         :vote <-
           if(regime == :vote,
             do:
               route_request(
                 %{
                   "need" => req.need,
                   "actor_id" => actor_id,
                   "purpose" => req.purpose,
                   "tools" => req.neighborhood,
                   "soul_sha" => req.sha,
                   "soul_bytes" => byte_size(content)
                 },
                 pushed_by,
                 opts
               ),
             else: :vote
           ),
         nil <- open_decision_for(actor_id, req.need, regime, server),
         pre = pre_check(req.need, Keyword.merge(opts, source: :push)),
         :ok <- pre_check_gate(pre, regime),
         {threshold, scope, label, required} <- regime_for(regime, pushed_by) do
      form = %{
        "need" => req.need,
        "actor_id" => actor_id,
        "role" => req.role,
        "purpose" => req.purpose,
        "tools" => req.neighborhood,
        "acceptance_goal" =>
          opts |> Keyword.get(:acceptance_goal) |> stringify() |> String.trim(),
        "acceptance_expect" =>
          opts |> Keyword.get(:acceptance_expect) |> stringify() |> String.trim(),
        "filled_by" =>
          "derived from the soul #{pushed_by} pushed; the soul text itself is what is built"
      }

      subject = %{
        "stage" => if(regime == :vote, do: "vote", else: "decision"),
        "need" => req.need,
        "need_key" => GapName.key(req.need),
        "actor_id" => actor_id,
        "action" => "spawn_actor",
        "holder" => builder(),
        "form_json" => Jason.encode!(form),
        "soul_content" => content,
        "soul_sha" => req.sha,
        "capabilities" => req.capabilities,
        "ignored_fields" => req.ignored,
        "evidence" => precheck_payload(pre),
        "source" => "push",
        "door" => to_string(Keyword.get(opts, :door, :job)),
        "basis" => Keyword.get(opts, :basis),
        "operator_standing" => Keyword.get(opts, :operator?) == true,
        "admit" => Keyword.get(opts, :admit, true) != false,
        "group" => Keyword.get(opts, :group),
        "proposed_by" => pushed_by,
        "job_id" => Keyword.get(opts, :job_id),
        "channel" => Keyword.get(opts, :channel),
        "electorate" => label,
        "tier" => "strong",
        "summary" =>
          "create a new specialist actor '#{actor_id}' from a soul #{pushed_by} pushed (#{byte_size(content)} bytes, " <>
            "sha #{req.sha}; capabilities: #{Enum.join(req.capabilities, ", ")}). It opens: #{String.slice(req.purpose, 0, 300)}",
        "then" =>
          if(regime == :vote,
            do:
              "a PASSED vote mints one spawn_actor mandate for #{builder()} keyed to '#{actor_id}'; the actor is built " <>
                "from the pushed text, starts shadow, proposes its own admission, and is post-checked.",
            else:
              "decided by #{pushed_by} alone (#{@discretion}: an operator-authored soul over the operator's write " <>
                "surface); the same mandate, builder and post-checks as a passed vote follow."
          )
      }

      case PipelineServer.propose(server, @kind, subject, pushed_by,
             threshold: threshold,
             scope: scope
           ) do
        {:ok, %Pipeline{} = p} ->
          emit("actor_spawn_proposed", %{
            pipeline: p.id,
            need: req.need,
            actor_id: actor_id,
            proposed_by: pushed_by,
            source: "push",
            door: subject["door"],
            basis: subject["basis"],
            operator_standing: subject["operator_standing"],
            soul_sha: req.sha,
            ignored_fields: req.ignored,
            electorate: label,
            required: required,
            roster: scope.descriptor["roster"],
            status: p.status
          })

          status = decide_alone(regime, server, p, pushed_by, pre, subject)

          Logger.info(
            "[spawn-proposal] #{p.id}: #{pushed_by} pushed a soul for new actor '#{actor_id}' (#{label}, #{status})"
          )

          {:ok,
           %{
             pipeline: p.id,
             status: status,
             regime: label,
             electorate: label,
             required: required,
             voters: scope.descriptor["roster"] || [],
             actor_id: actor_id,
             need: req.need,
             ignored: req.ignored,
             pre_check: Map.take(pre, [:verdict, :rung, :detail]),
             already_open: false
           }}

        {:error, _} = err ->
          err
      end
    else
      %Pipeline{} = p ->
        {:ok,
         %{
           pipeline: p.id,
           status: p.status,
           regime: p.subject["electorate"],
           electorate: p.subject["electorate"],
           required: nil,
           voters: (p.scope && p.scope.descriptor["roster"]) || [],
           actor_id: p.subject["actor_id"],
           need: p.subject["need"],
           ignored: [],
           pre_check: nil,
           already_open: true
         }}

      [_ | _] = problems ->
        {:error, {:soul, problems}}

      {:routed, r} ->
        {:ok,
         Map.merge(r, %{
           pipeline: nil,
           status: :routed_to_triage,
           regime: "triage",
           electorate: nil,
           required: nil,
           voters: [],
           actor_id: actor_id,
           ignored: req_ignored(actor_id, content),
           pre_check: nil,
           already_open: false
         })}

      {:error, _} = err ->
        err
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp route_request(form, proposed_by, opts) do
    case Keyword.get(opts, :creation_route, creation_route()) do
      :vote ->
        :vote

      :triage ->
        {:ok, r} =
          __MODULE__.Triage.note_request(form["need"], form, proposed_by,
            job_id: Keyword.get(opts, :job_id),
            channel: Keyword.get(opts, :channel),
            conversation:
              Keyword.get(opts, :job_id) &&
                Crane.Context.Provenance.conversation_id(Keyword.get(opts, :job_id))
          )

        {:routed,
         Map.merge(r, %{
           pipeline: nil,
           status: :routed_to_triage,
           electorate: nil,
           required: nil,
           voters: [],
           actor_id: form["actor_id"],
           already_open: false
         })}
    end
  end

  defp req_ignored(actor_id, content) do
    case from_soul(actor_id, content) do
      {:ok, req} -> req.ignored
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.req_ignored", e)
      []
  end

  @spec propose_from_triage(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose_from_triage(verdict, opts \\ []) when is_map(verdict) do
    server = Keyword.get(opts, :server, PipelineServer)
    draft = verdict[:draft] || %{}
    need = to_string(verdict[:need])
    steps = draft |> Map.get("steps") |> List.wrap() |> Enum.filter(&is_map/1)

    form = %{
      "need" => need,
      "actor_id" => to_string(draft["actor_id"]),
      "role" => role_from_draft(draft),
      "purpose" => to_string(draft["purpose"]),
      "example_tasks" =>
        verdict
        |> Map.get(:evidence, [])
        |> Enum.map_join(" | ", &"#{&1[:job] || &1["job"]}: #{&1[:read] || &1["read"]}"),
      "how_to_work" =>
        steps
        |> Enum.with_index(1)
        |> Enum.map_join(" ", fn {st, i} -> "#{i}. #{st["do"]} (#{st["tool"]})." end),
      "tools" =>
        steps
        |> Enum.map(&(&1["tool"] |> to_string() |> String.trim() |> String.replace("_", "-")))
        |> Enum.uniq(),
      "acceptance_goal" => to_string(draft["acceptance_goal"]),
      "acceptance_expect" => to_string(draft["acceptance_expect"] || ""),
      "boundaries" =>
        "Only the work the purpose names; nothing outward, nothing another actor owns.",
      "filled_by" =>
        "#{__MODULE__.Triage.actor()} (job #{verdict[:job_id]}), from the gap record; every step's tool checked by the runtime" <>
          if(blank?(draft["role"]),
            do: "; role line DERIVED from draft_purpose (the triage draft stated none)",
            else: ""
          )
    }

    arbiter = triage_arbiter()

    with :ok <- if(mode() == :off, do: {:error, :off}, else: :ok),
         :ok <-
           if(verdict[:remedy] == "role_gap" and verdict[:grounded] == true,
             do: :ok,
             else: {:error, :not_a_grounded_role_gap}
           ),
         {:ok, form} <- tag(validate_form(form, opts), :form),
         nil <- open_decision_for(form["actor_id"], need, :vote, server) do
      id = form["actor_id"]

      subject = %{
        "stage" => "triage_mandate",
        "need" => need,
        "need_key" => GapName.key(need),
        "actor_id" => id,
        "action" => "spawn_actor",
        "holder" => builder(),
        "form_json" => Jason.encode!(form),
        "evidence" => %{
          "verdict" => "role_gap",
          "rung" => "triage",
          "detail" => to_string(verdict[:reason])
        },
        "triage_job" => verdict[:job_id],
        "triage_verdict_json" =>
          Jason.encode!(
            Map.take(verdict, [
              :key,
              :need,
              :job_id,
              :remedy,
              :confidence,
              :reason,
              :evidence,
              :draft
            ])
          ),
        "source" => "triage",
        "proposed_by" => @triage_proposer,
        "electorate" => "arbiter",
        "admission" => "vote_after_trial",
        "tier" => "keyed_mandate",
        "summary" =>
          "create a SHADOW specialist '#{id}' for '#{need}' — gap-triage classed it a role gap (job #{verdict[:job_id]}, " <>
            "confidence #{verdict[:confidence]}): #{String.slice(to_string(verdict[:reason]), 0, 300)}",
        "then" =>
          "an assent mints one spawn_actor mandate for #{builder()} keyed to '#{id}'; the actor is born shadow, agency 0 " <>
            "(no vote, no route, no privilege), proposes NO admission, runs its acceptance trial, and the electorate " <>
            "votes on its ADMISSION with the soul, this verdict and the trial record readable."
      }

      scope = %{
        descriptor: %{
          "electorate" => "arbiter",
          "arbiter" => arbiter,
          "regime" => "triage_mandate"
        },
        member?: fn a -> a == arbiter end
      }

      case PipelineServer.propose(server, @kind, subject, @triage_proposer,
             threshold: {:quorum, %{rule: :simple_majority, required: 1}},
             scope: scope
           ) do
        {:ok, %Pipeline{} = p} ->
          emit("actor_spawn_proposed", %{
            pipeline: p.id,
            need: need,
            actor_id: id,
            proposed_by: @triage_proposer,
            source: "triage",
            electorate: "arbiter",
            arbiter: arbiter,
            required: 1,
            triage_job: verdict[:job_id],
            admission: "vote_after_trial",
            status: p.status
          })

          notify_arbiter(p, arbiter)

          {:ok,
           %{
             pipeline: p.id,
             actor_id: id,
             arbiter: arbiter,
             status: p.status,
             already_open: false
           }}

        {:error, _} = err ->
          err
      end
    else
      %Pipeline{} = p ->
        {:ok,
         %{
           pipeline: p.id,
           actor_id: p.subject["actor_id"],
           arbiter: arbiter,
           status: p.status,
           already_open: true
         }}

      {:error, _} = err ->
        err
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp notify_arbiter(%Pipeline{id: id, subject: s}, arbiter) do
    Crane.Attention.blocked(%{
      question:
        "Actor creation #{id} (gap triage): create SHADOW specialist '#{s["actor_id"]}' for '#{s["need"]}'. " <>
          String.slice(to_string(s["summary"]), 0, 400) <>
          " The actor would be born shadow, agency 0, and admitted only by the electorate's vote after its trial. " <>
          "Read the draft (GET /governance/pipelines, subject.form_json / triage_verdict_json). " <>
          Crane.Attention.decide_hint(id, arbiter),
      context: %{pipeline_id: id, actor_id: s["actor_id"], need: s["need"]},
      to: arbiter
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec admission_deferred?(String.t(), GenServer.server()) :: boolean()
  def admission_deferred?(actor_id, server \\ PipelineServer) when is_binary(actor_id) do
    server
    |> PipelineServer.list()
    |> Enum.any?(fn p ->
      p.kind == @kind and p.status == :passed and p.subject["actor_id"] == actor_id and
        p.subject["admission"] == "vote_after_trial"
    end)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @spec open_admission_vote(String.t(), map(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def open_admission_vote(actor_id, s, trial, opts \\ []) do
    classify_fn = Keyword.get(opts, :classify_fn, &Crane.Governance.Admission.classify/1)

    excluded =
      Enum.uniq([
        @triage_proposer,
        __MODULE__.Triage.actor(),
        builder(),
        builder_actor(),
        actor_id,
        actor_id <> ":engine"
      ])

    case classify_fn.(actor_id) do
      %{class: :privileged, reasons: reasons} ->
        r =
          Crane.Governance.Admission.petition(actor_id, @triage_proposer,
            reason:
              "triage-created; trial passed (#{trial[:test_job]}); privileged: #{Enum.join(reasons, "; ")}"
          )

        emit("actor_admission_vote_opened", %{
          actor_id: actor_id,
          route: "privileged",
          result: inspect(r, limit: 10)
        })

        r

      _ ->
        with {threshold, scope, label, required} <-
               PrivilegeGrant.vote_regime(excluded, @triage_proposer, [actor_id]) do
          soul = Keyword.get(opts, :soul_fn, &EDS.get_soul/1).(actor_id)
          checks = trial |> Map.get(:checks, []) |> Enum.map_join("; ", &"#{&1.check}=#{&1.ok}")

          extra = %{
            "admission_vote" => "true",
            "actor" => actor_id,
            "need" => s["need"],
            "spawn_pipeline" => s["spawn_pipeline"],
            "triage_job" => s["triage_job"],
            "triage_verdict" => s["triage_verdict_json"] |> to_string() |> String.slice(0, 1200),
            "trial_job" => trial[:test_job] || trial[:job_id],
            "trial_passed" => trial[:passed] == true,
            "trial_checks" => checks,
            "soul_sha" => soul && soul[:sha],
            "electorate" => label,
            "tier" => "strong",
            "required" => required,
            "readable" =>
              "pipeline_read with this pipeline's id returns the whole record this vote is on: the actor's soul, the " <>
                "triage verdict and the trial job's ending and steps",
            "summary" =>
              "ADMIT '#{actor_id}' (shadow → routable, agency 1). Created by a gap-triage mandate for '#{s["need"]}'; " <>
                "its acceptance trial #{trial[:test_job]} PASSED (#{checks}). Admission makes it routable and a voter."
          }

          open = fn record ->
            subject = Map.merge(record, extra)

            case PipelineServer.propose(
                   Keyword.get(opts, :server, PipelineServer),
                   :graph_patch,
                   subject,
                   @triage_proposer,
                   threshold: threshold,
                   scope: scope
                 ) do
              {:ok, %Pipeline{} = p} ->
                if label == "arbiter",
                  do: notify_arbiter_admission(p, scope.descriptor["arbiter"])

                {:ok, %{ref: p.id, routed_to: label, status: p.status}}

              {:error, _} = err ->
                err
            end
          end

          case Keyword.get(opts, :graph_patch_fn, &Crane.Governance.GraphPatch.propose/2).(
                 %{
                   requesting_actor: @triage_proposer,
                   rationale:
                     "admit triage-created #{actor_id} on its trial record: trial #{trial[:test_job]} passed",
                   ops: [%{"op" => "admit_actor", "id" => actor_id}]
                 },
                 open: open
               ) do
            {:ok, %{ref: ref} = r} ->
              emit("actor_admission_vote_opened", %{
                actor_id: actor_id,
                pipeline: ref,
                need: s["need"],
                electorate: label,
                required: required,
                roster: scope.descriptor["roster"],
                trial_job: extra["trial_job"],
                triage_job: s["triage_job"]
              })

              {:ok,
               Map.merge(r, %{
                 pipeline: ref,
                 electorate: label,
                 required: required,
                 voters: scope.descriptor["roster"] || []
               })}

            {:error, _} = err ->
              emit("actor_admission_vote_failed", %{
                actor_id: actor_id,
                need: s["need"],
                error: inspect(err, limit: 10)
              })

              err
          end
        else
          {:error, _} = err ->
            emit("actor_admission_vote_failed", %{
              actor_id: actor_id,
              need: s["need"],
              error: inspect(err, limit: 10)
            })

            err
        end
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp notify_arbiter_admission(%Pipeline{id: id, subject: s}, arbiter) do
    Crane.Attention.blocked(%{
      question:
        "Admission vote #{id}: the electorate is below the strong tier's minimum roster, so you decide as " <>
          "#{arbiter}: #{s["summary"]} Read it whole with pipeline_read. " <>
          Crane.Attention.decide_hint(id, to_string(arbiter)),
      context: %{pipeline_id: id, actor_id: s["actor"]},
      to: arbiter
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp after_trial(id, %{"admission" => "vote_after_trial"} = s, tested, opts) do
    soul = Keyword.get(opts, :soul_fn, &EDS.get_soul/1).(id)

    cond do
      Keyword.get(opts, :ran_as) != "trial" or is_nil(soul) or soul[:status] != "shadow" ->
        :ok

      tested.passed != true ->
        emit("actor_admission_withheld", %{
          actor_id: id,
          need: s["need"],
          trial_job: tested[:test_job] || Keyword.get(opts, :job_id),
          why:
            "its acceptance trial did not pass; no admission vote opens and the actor stays shadow (revise or delete is stage 2)",
          checks: Enum.map(tested.checks, &%{check: &1.check, ok: &1.ok, detail: &1.detail})
        })

      not Keyword.get(opts, :admission_vote, admission_vote?()) ->
        emit("actor_admission_vote_pending", %{
          actor_id: id,
          need: s["need"],
          trial_job: tested[:test_job] || Keyword.get(opts, :job_id),
          why:
            "trial passed; the admission vote waits for stage 3 (:spawn_admission_vote) — the :strong vote link needs its dry run first"
        })

      true ->
        open_admission_vote(
          id,
          s,
          Map.put(tested, :test_job, tested[:test_job] || Keyword.get(opts, :job_id)),
          opts
        )
    end
  rescue
    _ -> :ok
  end

  defp after_trial(_id, _s, _tested, _opts), do: :ok

  @spec discretion?(Pipeline.t()) :: boolean()
  def discretion?(%Pipeline{kind: @kind, scope: %{descriptor: %{"regime" => @discretion}}}),
    do: true

  def discretion?(_), do: false

  defp regime_for(:operator_discretion, pushed_by) do
    if Crane.Mandate.authority?(pushed_by) do
      {{:quorum, %{rule: :simple_majority, required: 1}},
       %{
         descriptor: %{"electorate" => "arbiter", "arbiter" => pushed_by, "regime" => @discretion},
         member?: fn a -> a == pushed_by end
       }, @discretion, 1}
    else
      {:error, {:not_an_authority, pushed_by}}
    end
  end

  defp regime_for(:vote, pushed_by), do: PrivilegeGrant.vote_regime([pushed_by], pushed_by, [])

  defp pre_check_gate(%{rung: :error, detail: detail}, _regime),
    do: {:error, {:pre_check, :error, detail}}

  defp pre_check_gate(_pre, :operator_discretion), do: :ok
  defp pre_check_gate(%{verdict: :warranted}, :vote), do: :ok
  defp pre_check_gate(pre, :vote), do: {:error, {:pre_check, pre.rung, pre.detail}}
  defp guard_soul(_content, _actor_id, :operator_discretion), do: :ok

  defp guard_soul(content, actor_id, :vote) do
    case Crane.SkillGuard.scan_and_log(content, actor_id, "create") do
      :ok -> :ok
      {:error, {:flagged, findings}} -> {:error, {:guard, Enum.map(findings, & &1.label)}}
    end
  end

  defp open_decision_for(actor_id, need, regime, server) do
    open =
      server
      |> PipelineServer.list()
      |> Enum.filter(
        &(&1.kind == @kind and
            (&1.status == :open or (&1.status == :passed and is_nil(&1.enacted_at))))
      )

    Enum.find(open, &(&1.subject["actor_id"] == actor_id)) ||
      (regime == :vote && Enum.find(open, &GapName.related?(to_string(&1.subject["need"]), need))) ||
      nil
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp decide_alone(:vote, _server, p, _by, _pre, _subject), do: p.status

  defp decide_alone(:operator_discretion, server, p, by, pre, subject) do
    defense =
      "operator discretion: a soul #{by} authored, delivered over the operator's write surface " <>
        "(#{subject["basis"] || "bearer"}); no vote is held for it. Pre-check: " <>
        "#{pre.verdict} (#{pre.rung}) — #{String.slice(to_string(pre.detail), 0, 200)}"

    emit("actor_spawn_discretion", %{
      pipeline: p.id,
      actor_id: subject["actor_id"],
      need: subject["need"],
      decided_by: by,
      door: subject["door"],
      basis: subject["basis"],
      soul_sha: subject["soul_sha"],
      ignored_fields: subject["ignored_fields"],
      admit: subject["admit"],
      pre_check: %{verdict: pre.verdict, rung: pre.rung, detail: pre.detail},
      pre_check_overridden: pre.verdict != :warranted
    })

    case PipelineServer.position(server, p.id, by, :assent,
           defense: defense,
           evidence: %{
             "regime" => @discretion,
             "basis" => subject["basis"],
             "soul_sha" => subject["soul_sha"]
           }
         ) do
      {:ok, %Pipeline{status: status}} -> status
      {:ok, %Pipeline{status: status}, _} -> status
      other -> {:undecided, inspect(other)}
    end
  end

  defp yaml_list(nil), do: []

  defp yaml_list(block) when is_binary(block) do
    [first | rest] = String.split(block, "\n")
    inline = first |> String.split(":", parts: 2) |> List.last() |> String.trim()

    items =
      cond do
        String.starts_with?(inline, "[") ->
          inline |> String.trim_leading("[") |> String.trim_trailing("]") |> String.split(",")

        inline != "" ->
          [inline]

        true ->
          for l <- rest,
              t = String.trim(l),
              String.starts_with?(t, "- "),
              do: String.replace_prefix(t, "- ", "")
      end

    items
    |> Enum.map(&(&1 |> String.trim() |> String.trim("\"") |> String.trim("'")))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @spec role_line_problems(term()) :: [String.t()]
  def role_line_problems(role) when is_binary(role) do
    Enum.map(Crane.ActorRole.line_problems(role), &(&1 <> " — " <> field_doc("role")))
  end

  def role_line_problems(_), do: []

  defp blank_to_nil(v) when is_binary(v),
    do: if(String.trim(v) == "", do: nil, else: String.trim(v))

  defp blank_to_nil(_), do: nil

  defp blank?(v), do: blank_to_nil(v) == nil

  defp role_from_draft(draft) when is_map(draft) do
    case blank_to_nil(draft["role"]) do
      nil ->
        draft["purpose"]
        |> to_string()
        |> String.replace(~r/\s+/, " ")
        |> String.trim()
        |> String.split(~r/(?<=[.!?])\s/, parts: 2)
        |> List.first()
        |> to_string()
        |> String.trim_trailing(".")
        |> String.slice(0, @max_role_chars)

      role ->
        String.replace(role, ~r/[\r\n]+/, " ")
    end
  end

  defp role_from_draft(_), do: ""

  defp yaml_scalar(nil), do: nil

  defp yaml_scalar(block) when is_binary(block) do
    value =
      block
      |> String.split("\n")
      |> hd()
      |> String.split(":", parts: 2)
      |> List.last()
      |> String.trim()
      |> String.trim("\"")
      |> String.trim("'")

    if value in ["", "null", "~"], do: nil, else: value
  end

  defp first_paragraph(body) do
    body
    |> String.split(~r/\n\s*\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> List.first()
    |> to_string()
    |> String.replace(~r/\s+/, " ")
    |> String.slice(0, 600)
  end

  @spec on_pipeline_passed(Pipeline.t()) :: :ok
  def on_pipeline_passed(%Pipeline{kind: @kind, status: :passed, id: id}) do
    spawn(fn -> enact(id) end)
    :ok
  end

  def on_pipeline_passed(_), do: :ok

  @spec enact(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def enact(vote_id, opts \\ []) when is_binary(vote_id) do
    server = Keyword.get(opts, :server, PipelineServer)
    ensure_memo()

    with :ok <-
           if(mode() == :off and not Keyword.get(opts, :force, false),
             do: {:error, :off},
             else: :ok
           ),
         %Pipeline{kind: @kind, status: :passed, enacted_at: nil} = p <-
           PipelineServer.get(server, vote_id) do
      if :ets.insert_new(@memo, {{:enacting, vote_id}, true}) do
        try do
          do_enact(p, opts)
        after
          :ets.delete(@memo, {:enacting, vote_id})
        end
      else
        {:error, :in_flight}
      end
    else
      nil -> {:error, :not_found}
      %Pipeline{kind: @kind, enacted_at: at} when not is_nil(at) -> {:error, :already_enacted}
      %Pipeline{kind: @kind, status: st} -> {:error, {:not_passed, st}}
      %Pipeline{} -> {:error, :not_an_actor_spawn}
      {:error, _} = err -> err
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp do_enact(%Pipeline{id: vote_id} = p, opts) do
    case build_state(vote_id) do
      %{job: job} = st ->
        if Keyword.get(opts, :conclude, false) or build_over?(st, opts),
          do: conclude_build(p, st, opts),
          else: {:error, {:building, job}}

      _ ->
        if llm_build?(p, opts), do: launch_builder(p, opts), else: build_mechanically(p, opts)
    end
  end

  defp build_mechanically(%Pipeline{id: vote_id, subject: s} = p, opts) do
    server = Keyword.get(opts, :server, PipelineServer)
    registry = Keyword.get(opts, :registry, Registry)

    spawn_fn =
      Keyword.get_lazy(opts, :spawn_fn, fn ->
        Application.get_env(:crane, :spawn_proposal_spawn_fn) || default_spawn_fn(p)
      end)

    id = s["actor_id"]

    with {:ok, form} <- Jason.decode(s["form_json"] || "{}"),
         {:ok, params} <- build_params(form, s, vote_id, opts),
         {:ok, mandate} <-
           Registry.issue(registry, %{
             action: "spawn_actor",
             instance: %{"actor_id" => id},
             holder: builder(),
             source: %{type: :pipeline, ref: vote_id},
             cycle: %{type: :pipeline, ref: vote_id},
             ttl_seconds: 24 * 3600,
             issued_by: "actor_spawn:#{vote_id}",
             note:
               if(s["stage"] == "triage_mandate",
                 do:
                   "#{s["electorate"]} assented to the triage mandate #{vote_id}: build SHADOW '#{id}' for '#{s["need"]}'",
                 else: "the electorate passed #{vote_id}: build '#{id}' for '#{s["need"]}'"
               )
           }) do
      outcome =
        case Gate.require("spawn_actor", %{"actor_id" => id}, builder(),
               context: %{pipeline: vote_id}
             ) do
          {:ok, {:mandate, %{id: mid}}} when mid == mandate.id ->
            spawn_fn.(params)

          {:ok, {:mandate, _}} ->
            spawn_fn.(params)

          {:ok, other} ->
            {:error, :gate, "admitted by #{inspect(elem(other, 0))}, not the vote's mandate"}

          {:error, reason} ->
            {:error, :gate, inspect(reason)}
        end

      case outcome do
        {:ok, spawned} ->
          tutor =
            if s["source"] == "request",
              do: tutor_for(id, s),
              else: "none (a sweep proposal has no requesting actor)"

          post =
            postcheck(id, s["need"], form, Keyword.merge(opts, stage: :spawned, spawned: spawned))

          _ = PipelineServer.enact(server, vote_id)

          emit("actor_spawn_enacted", %{
            pipeline: vote_id,
            actor_id: id,
            need: s["need"],
            mandate: mandate.id,
            regime: s["electorate"],
            built_from:
              if(is_binary(s["soul_content"]),
                do: "pushed soul #{s["soul_sha"]}",
                else: "questionnaire"
              ),
            admission:
              spawned[:admission] &&
                Map.take(spawned[:admission], [:pipeline, :arbiter, :status, :error]),
            requested_by: s["proposed_by"],
            tutor: tutor,
            postcheck_passed: post.passed
          })

          admitted =
            if discretion?(p) and s["admit"] != false,
              do: assent_admission(id, spawned, s, opts),
              else: nil

          remember(
            vote_id,
            {:ok,
             %{
               actor_id: id,
               mandate: mandate.id,
               postcheck: post,
               spawned: spawned,
               admitted: admitted
             }}
          )

        {:error, class, msg} ->
          Registry.revoke(registry, mandate.id, builder(), "spawn failed: #{msg}")
          _ = PipelineServer.enact(server, vote_id)

          emit("actor_spawn_failed", %{
            pipeline: vote_id,
            actor_id: id,
            need: s["need"],
            class: to_string(class),
            error: msg
          })

          Logger.warning(
            "[spawn-proposal] #{vote_id}: spawn of '#{id}' failed (#{class}): #{msg}"
          )

          remember(vote_id, {:error, {:spawn_failed, class, msg}})
      end
    else
      {:error, {:soul, problems}} ->
        _ = PipelineServer.enact(server, vote_id)
        msg = Enum.join(problems, "; ")

        emit("actor_spawn_failed", %{
          pipeline: vote_id,
          actor_id: id,
          need: s["need"],
          class: "soul",
          error: msg
        })

        remember(vote_id, {:error, {:spawn_failed, :soul, msg}})

      other ->
        other
    end
  end

  defp build_params(form, %{"soul_content" => content} = s, vote_id, opts)
       when is_binary(content) do
    with {:ok, req} <- tag(from_soul(s["actor_id"], content, opts), :soul) do
      {:ok,
       %{
         "actor_id" => req.actor_id,
         "role" => req.role,
         "capabilities" => Enum.join(req.capabilities, ","),
         "neighborhood" => Enum.join(req.neighborhood, ","),
         "tags" => Enum.join(Enum.uniq(req.tags ++ ["spawned"]), ","),
         "description" => req.body,
         "rationale" =>
           "#{s["proposed_by"]} pushed this soul (sha #{req.sha}); decided by #{s["electorate"]} in " <>
             "#{vote_id || "the pipeline"}" <>
             if(form["need"], do: " for '#{form["need"]}'", else: ""),
         "created_by" => creator(s)
       }}
    end
  end

  defp build_params(form, s, vote_id, _opts), do: {:ok, spawn_params(form, s, vote_id)}

  defp default_spawn_fn(p) do
    if discretion?(p),
      do: &Crane.Tools.SpawnActor.execute_trusted(&1, guard: :warn),
      else: &Crane.Tools.SpawnActor.execute/1
  end

  defp assent_admission(id, spawned, s, opts) do
    by = s["proposed_by"]
    soul_fn = Keyword.get(opts, :soul_fn, &EDS.get_soul/1)

    case spawned[:admission] do
      %{pipeline: ref, arbiter: ^by} when is_binary(ref) ->
        case PipelineServer.position(PipelineServer, ref, by, :assent,
               defense:
                 "operator discretion: #{by} pushed '#{id}' to be created and admitted",
               evidence: %{"regime" => @discretion, "soul_sha" => s["soul_sha"]}
             ) do
          {:ok, %Pipeline{status: status}} ->
            live =
              wait_until(
                fn -> (soul = soul_fn.(id)) && soul[:status] in ["active", "idle"] end,
                3_000
              )

            %{pipeline: ref, by: by, status: status, live: live}

          other ->
            %{pipeline: ref, by: by, status: :not_cast, live: false, error: inspect(other)}
        end

      %{pipeline: ref, arbiter: arbiter} when is_binary(ref) ->
        %{pipeline: ref, status: :left_to_arbiter, arbiter: arbiter, live: false}

      other ->
        %{status: :not_proposed, live: false, error: inspect(other && other[:error])}
    end
  rescue
    e -> %{status: :not_cast, live: false, error: Exception.message(e)}
  catch
    :exit, r -> %{status: :not_cast, live: false, error: inspect(r)}
  end

  defp wait_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      cond do
        fun.() -> true
        System.monotonic_time(:millisecond) > deadline -> :timeout
        true -> Process.sleep(50) && nil
      end
    end)
    |> Enum.find(&(&1 != nil))
    |> Kernel.==(true)
  end

  defp remember(vote_id, outcome) do
    ensure_memo()
    :ets.insert(@memo, {{:outcome, vote_id}, outcome})
    outcome
  end

  @spec outcome(String.t(), non_neg_integer()) :: {:ok, map()} | {:error, term()} | :pending
  def outcome(vote_id, timeout_ms \\ 0) when is_binary(vote_id) do
    ensure_memo()
    read = fn -> match?([_], :ets.lookup(@memo, {:outcome, vote_id})) end
    if timeout_ms > 0, do: wait_until(read, timeout_ms)

    case :ets.lookup(@memo, {:outcome, vote_id}) do
      [{_, outcome}] -> outcome
      _ -> :pending
    end
  end

  @spec spawn_params(map(), map(), String.t() | nil) :: map()
  def spawn_params(form, subject, vote_id \\ nil) do
    need = form["need"]

    caps =
      [need | List.wrap(evidence(subject, :spellings))]
      |> Enum.map(&slug/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.take(6)

    %{
      "actor_id" => form["actor_id"],
      "role" => form["role"],
      "capabilities" => Enum.join(caps, ","),
      "neighborhood" => form |> Map.get("tools", []) |> list_of() |> Enum.join(","),
      "tags" => "spawned,need-" <> slug(need),
      "description" => render_soul(form, subject),
      "rationale" =>
        "the electorate passed #{vote_id || "the vote"} on '#{need}' (#{subject["source"]} request by " <>
          "#{subject["proposed_by"]}): " <>
          String.slice(to_string(evidence(subject, :detail)), 0, 300),
      "created_by" => creator(subject)
    }
  end

  @spec render_soul(map(), map()) :: String.t()
  def render_soul(form, subject \\ %{}) do
    examples =
      form["example_tasks"]
      |> to_string()
      |> String.split("|")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    tools = list_of(form["tools"])

    boundaries =
      case to_string(form["boundaries"]) |> String.trim() do
        "" ->
          "Do this work and only this work. When a request needs something outside it, say exactly what " <>
            "and end with status \"partial\" — do not improvise another actor's job, and do not send " <>
            "anything outward unless the request asks for it."

        b ->
          b
      end

    """
    #{String.trim(form["purpose"])}

    ## When you are asked for this

    You exist because '#{form["need"]}' was needed and no actor or tool supplied it#{evidence_clause(subject)}.
    Requests like these are yours:
    #{Enum.map_join(examples, "\n", &"- #{&1}")}

    ## How you work

    #{String.trim(form["how_to_work"])}

    ## Tools

    #{if tools == [], do: "No tools were named for you; use find_capability to find the ones the work needs.", else: "Your neighborhood — these are in your catalog: " <> Enum.join(tools, ", ") <> ". Permissions still apply: a locked tool still needs its mandate."}

    ## Boundaries

    #{boundaries}

    ## Acceptance

    You were built to pass this, and were tested on it once admitted: "#{form["acceptance_goal"]}".
    """
  end

  @spec postcheck(String.t(), String.t(), map(), keyword()) :: map()
  def postcheck(actor_id, need, form, opts \\ []) do
    stage = Keyword.get(opts, :stage, :spawned)
    soul_fn = Keyword.get(opts, :soul_fn, &EDS.get_soul/1)
    soul = soul_fn.(actor_id)
    caps = List.wrap(soul && soul[:capabilities])

    checks =
      case stage do
        :spawned ->
          discover_fn = Keyword.get(opts, :discover_fn, &discovered_ids/1)
          resolves_fn = Keyword.get(opts, :resolves_fn, &resolves?/1)
          spawned = Keyword.get(opts, :spawned, %{})
          neighborhood = List.wrap(soul && soul[:neighborhood])
          body = body_of(soul, spawned)

          [
            check(:registered, soul != nil, "in the expertise directory"),
            check(
              :on_disk,
              is_binary(spawned[:path]) and File.exists?(to_string(spawned[:path])),
              to_string(spawned[:path])
            ),
            check(
              :shadow,
              soul != nil and soul[:status] == "shadow",
              "starts shadow, agency #{soul && soul[:agency_level]}"
            ),
            check(
              :covers_need,
              Enum.any?(caps, &GapName.related?(&1, need)),
              "capabilities #{inspect(caps)} vs '#{need}'"
            ),
            check(
              :discoverable,
              actor_id in discover_fn.(need),
              "find_capability's discovery for '#{need}' names it"
            ),
            check(
              :equipped,
              Enum.all?(neighborhood, resolves_fn),
              "neighborhood #{inspect(neighborhood)}" <>
                case Enum.reject(neighborhood, resolves_fn) do
                  [] -> " all resolve"
                  bad -> "; unresolved: #{Enum.join(bad, ", ")}"
                end
            ),
            check(
              :not_a_shell,
              String.length(body) >= @min_body,
              "#{String.length(body)} chars of soul body"
            ),
            case spawned[:admission] do
              %{status: :deferred} = a ->
                check(
                  :admission_deferred,
                  true,
                  "no admission proposed at creation: #{a[:route]}"
                )

              _ ->
                check(
                  :admission_proposed,
                  is_binary(get_in(spawned, [:admission, :pipeline])),
                  inspect(
                    spawned[:admission] &&
                      Map.take(spawned[:admission], [:pipeline, :arbiter, :error])
                  )
                )
            end
          ]

        :trial ->
          enqueue_fn = Keyword.get(opts, :enqueue_fn, &enqueue_acceptance/1)
          shadow = soul != nil and soul[:status] == "shadow"
          index = Keyword.get(opts, :trial_index, 0)
          kase = Trial.case_at(form, index)
          quoted = if kase, do: Trial.quoted_ids(kase["goal"], body_of(soul, %{})), else: []

          launched =
            cond do
              not shadow ->
                {:error, :not_shadow}

              is_nil(kase) ->
                :no_test

              quoted != [] ->
                :not_held_out

              true ->
                case enqueue_fn.(acceptance_payload(actor_id, form, kase)) do
                  {:ok, job_id} -> {:ok, job_id}
                  other -> {:error, inspect(other)}
                end
            end

          [
            check(
              :shadow,
              shadow,
              "status #{soul && soul[:status]}, agency #{soul && soul[:agency_level]} — dispatched by id, not routed"
            ),
            case launched do
              :no_test ->
                check(
                  :tested,
                  false,
                  "no acceptance goal was supplied with the soul — shadow, NOT tested"
                )

              :not_held_out ->
                check(
                  :held_out,
                  false,
                  "the trial case points at #{Enum.join(quoted, ", ")}, which the soul itself quotes — a pass would be recall, " <>
                    "not the method; revise the form to a case the soul does not cite"
                )

              {:ok, job_id} ->
                check(:test_launched, true, job_id)

              other ->
                check(:test_launched, false, inspect(other))
            end
          ]

        :admitted ->
          route_fn = Keyword.get(opts, :route_fn, &EDS.route/1)
          enqueue_fn = Keyword.get(opts, :enqueue_fn, &enqueue_acceptance/1)

          active =
            soul != nil and soul[:status] in ["active", "idle"] and
              (soul[:agency_level] || 0) >= 1

          routed = Enum.any?(caps, fn c -> match?({_, ^actor_id}, route_fn.(c)) end)

          kase = Trial.case_at(form, 0)

          launched =
            cond do
              not (active and routed) ->
                {:error, :not_admitted}

              is_nil(kase) ->
                :no_test

              true ->
                case enqueue_fn.(acceptance_payload(actor_id, form, kase)) do
                  {:ok, job_id} -> {:ok, job_id}
                  other -> {:error, inspect(other)}
                end
            end

          [
            check(
              :active,
              active,
              "status #{soul && soul[:status]}, agency #{soul && soul[:agency_level]}"
            ),
            check(:routable, routed, "route/2 on its capabilities reaches it"),
            case launched do
              :no_test ->
                check(
                  :tested,
                  false,
                  "no acceptance goal was supplied with the soul — admitted, NOT tested"
                )

              {:ok, job_id} ->
                check(:test_launched, true, job_id)

              other ->
                check(:test_launched, false, inspect(other))
            end
          ]

        :tested ->
          job_fn = Keyword.get(opts, :job_fn, &acceptance_result/1)
          job_id = Keyword.fetch!(opts, :job_id)

          kase =
            Trial.case_at(form, Keyword.get(opts, :trial_index, 0)) ||
              %{
                "expect" => to_string(form["acceptance_expect"]),
                "must_not" => Trial.must_not(form["acceptance_must_not"])
              }

          alts = Trial.alternatives(kase["expect"])
          must_not = kase["must_not"]

          case job_fn.(job_id) do
            {:done, status, answer} ->
              completed = Crane.Jobs.DoneStatus.claims_completion?(status)
              text = answer_text(answer)
              carries = Trial.expected?(text, kase["expect"])

              [
                check(:completed, completed, "job #{job_id} ended #{inspect(status)}"),
                check(
                  :answer,
                  String.trim(to_string(text)) != "",
                  String.slice(to_string(text), 0, 200)
                ),
                check(
                  :expected,
                  carries,
                  case alts do
                    [] -> "no acceptance_expect was supplied — the answer completed, NOT verified"
                    [one] -> "must contain '#{one}'"
                    many -> "must contain one of " <> Enum.map_join(many, " | ", &"'#{&1}'")
                  end
                )
              ] ++
                case must_not do
                  [] ->
                    []

                  phrases ->
                    hits = Trial.contradictions(text, phrases)

                    [
                      check(
                        :not_contradicted,
                        hits == [],
                        if(hits == [],
                          do: "carries none of #{length(phrases)} ruled-out phrase(s)",
                          else:
                            "carries what the record rules out: " <>
                              Enum.map_join(hits, ", ", &"'#{&1}'")
                        )
                      )
                    ]
                end

            :running ->
              [check(:finished, false, "job #{job_id} still running")]

            {:infrastructure_halt, halt} ->
              [
                check(
                  :infrastructure,
                  false,
                  "job #{job_id} halted on infrastructure (#{halt}) before the actor answered — NOT a test of the actor"
                )
              ]

            other ->
              [check(:finished, false, "job #{job_id}: #{inspect(other)}")]
          end
      end

    passed = Enum.all?(checks, & &1.ok)

    job_id =
      Enum.find_value(checks, fn
        %{check: :test_launched, ok: true, detail: d} -> d
        _ -> nil
      end)

    result = %{
      stage: stage,
      actor_id: actor_id,
      need: need,
      passed: passed,
      checks: checks,
      test_job: job_id
    }

    if Keyword.get(opts, :record, true) do
      emit("spawn_postcheck", %{
        actor_id: actor_id,
        need: need,
        stage: stage,
        passed: passed,
        test_job: job_id,
        ran_as: Keyword.get(opts, :ran_as),
        form_sha: Trial.form_sha(form),
        trial_index: Keyword.get(opts, :trial_index),
        checks: Enum.map(checks, &%{check: &1.check, ok: &1.ok, detail: &1.detail})
      })
    end

    result
  rescue
    e ->
      %{
        stage: Keyword.get(opts, :stage, :spawned),
        actor_id: actor_id,
        need: need,
        passed: false,
        checks: [%{check: :error, ok: false, detail: Exception.message(e)}]
      }
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    if mode() == :off do
      %{mode: :off, disabled: ":spawn_proposal_mode :off"}
    else
      server = Keyword.get(opts, :server, PipelineServer)
      mine = server |> PipelineServer.list() |> Enum.filter(&(&1.kind == @kind))
      now = DateTime.utc_now()
      ttl = Application.get_env(:crane, :mandate_petition_stale_seconds, 7 * 24 * 3600)

      enacted =
        mine
        |> Enum.filter(&(&1.status == :passed and is_nil(&1.enacted_at)))
        |> Enum.count(&match?({:ok, _}, enact(&1.id, opts)))

      withdrawn =
        mine
        |> Enum.filter(&(&1.status == :open and stale?(&1.proposed_at, now, ttl)))
        |> Enum.count(fn p ->
          match?(
            {:ok, _},
            PipelineServer.withdraw(
              server,
              p.id,
              "system:spawn-proposal-ttl",
              "no resolution within #{ttl}s"
            )
          )
        end)

      advanced =
        mine |> Enum.filter(&(not is_nil(&1.enacted_at))) |> Enum.count(&advance(&1, opts))

      %{enacted: enacted, withdrawn: withdrawn, postchecks_advanced: advanced}
      |> Map.merge(sweep(opts))
      |> Map.merge(__MODULE__.Triage.tick(opts))
      |> Map.merge(Crane.Governance.DenialRecurrence.tick(Keyword.get(opts, :denial_opts, [])))
      |> then(
        &Map.put(
          &1,
          :examined,
          length(mine) + if(is_integer(&1[:assessed]), do: &1[:assessed], else: 0)
        )
      )
    end
  rescue
    e ->
      Logger.warning("[spawn-proposal] tick failed: #{Exception.message(e)}")
      %{error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[spawn-proposal] tick exited: #{inspect(reason)}")
      %{error: "exit: #{inspect(reason)}"}
  end

  @spec revise_acceptance(String.t(), map(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def revise_acceptance(actor_id, fields, by, reason, opts \\ [])
      when is_binary(actor_id) and is_map(fields) and is_binary(by) and is_binary(reason) do
    fields =
      fields
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.take(@revisable)
      |> Map.new(fn
        {"acceptance_must_not", v} ->
          {"acceptance_must_not", Trial.must_not(v)}

        {"acceptance_cases", v} ->
          {"acceptance_cases", if(is_list(v), do: Enum.map(v, &stringify_keys/1), else: v)}

        {k, v} ->
          {k, v |> stringify() |> String.trim()}
      end)

    spawns =
      Keyword.get_lazy(opts, :spawns, fn ->
        Enum.filter(PipelineServer.list(), &(&1.kind == @kind))
      end)

    spawn = Enum.find(spawns, &(&1.status == :passed and &1.subject["actor_id"] == actor_id))

    problems =
      [
        not Crane.Mandate.authority?(by) && "#{by} is not a configured authority",
        is_nil(spawn) && "no passed :actor_spawn pipeline for '#{actor_id}'",
        fields == %{} && "nothing to revise: give acceptance_expect and/or acceptance_goal",
        fields["acceptance_goal"] == "" && "acceptance_goal cannot be empty",
        fields["acceptance_expect"] == "" &&
          "acceptance_expect cannot be empty: an empty expectation verifies nothing",
        String.trim(reason) == "" && "a reason is required"
      ]
      |> Enum.filter(&is_binary/1)
      |> Kernel.++(
        if is_binary(fields["acceptance_expect"]),
          do: Enum.flat_map(Trial.alternatives(fields["acceptance_expect"]), &expect_problems/1),
          else: []
      )
      |> Kernel.++(
        Trial.phrase_problems("acceptance_must_not", List.wrap(fields["acceptance_must_not"]))
      )
      |> Kernel.++(
        if Map.has_key?(fields, "acceptance_cases"),
          do: Trial.case_problems(fields["acceptance_cases"]),
          else: []
      )

    case problems do
      [] ->
        {:ok, stored} = Jason.decode(spawn.subject["form_json"] || "{}")

        prior =
          apply_revisions(
            stored,
            Keyword.get_lazy(opts, :revisions, fn -> acceptance_revisions(actor_id) end)
          )

        payload = %{
          "actor_id" => actor_id,
          "spawn_pipeline" => spawn.id,
          "fields" => fields,
          "replaces" => Map.take(prior, Map.keys(fields)),
          "by" => by,
          "reason" => reason,
          "at" => DateTime.to_iso8601(DateTime.utc_now())
        }

        Keyword.get(opts, :emit_fn, &EventLog.append/3).(
          @forms_stream,
          "spawn_acceptance_revised",
          payload
        )

        ensure_memo()
        :ets.delete(@memo, {:post, actor_id})
        {:ok, %{actor_id: actor_id, form: Map.merge(prior, fields), revision: payload}}

      problems ->
        {:error, problems}
    end
  end

  @spec apply_revisions(map(), [map()]) :: map()
  def apply_revisions(form, revisions) do
    revisions
    |> Enum.sort_by(&to_string(&1["at"]))
    |> Enum.reduce(form, fn r, acc ->
      fields = Map.take(r["fields"] || %{}, @revisable)

      acc =
        if Map.has_key?(fields, "acceptance_cases") or
             not Enum.any?(~w(acceptance_goal acceptance_expect), &Map.has_key?(fields, &1)),
           do: acc,
           else: Map.delete(acc, "acceptance_cases")

      Map.merge(acc, fields)
    end)
  end

  defp acceptance_revisions(actor_id) do
    @forms_stream
    |> EventLog.recent(500)
    |> Enum.flat_map(fn
      %{type: "spawn_acceptance_revised", payload: %{"actor_id" => ^actor_id} = p} -> [p]
      _ -> []
    end)
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.acceptance_revisions", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_proposal.acceptance_revisions", {:exit, reason})
      []
  end

  @doc false
  def advance(%Pipeline{subject: s, enacted_at: enacted_at} = p, opts) do
    ensure_memo()
    opts = Keyword.put(opts, :spawn_subject, Map.put(s, "spawn_pipeline", p.id))
    id = s["actor_id"]
    {:ok, form} = Jason.decode(s["form_json"] || "{}")
    revisions = Keyword.get_lazy(opts, :revisions, fn -> acceptance_revisions(id) end)
    form = apply_revisions(form, revisions)
    ttl = Application.get_env(:crane, :mandate_petition_stale_seconds, 7 * 24 * 3600)

    recent? =
      [enacted_at | Enum.map(revisions, & &1["at"])]
      |> Enum.map(&to_dt/1)
      |> Enum.any?(fn
        %DateTime{} = at -> DateTime.diff(DateTime.utc_now(), at) <= ttl
        _ -> false
      end)

    case :ets.lookup(@memo, {:post, id}) do
      [{_, {:tested, _, _}}] ->
        false

      [{_, {launched_by, job_id, since}}] when launched_by in [:admitted, :trial] ->
        index = if launched_by == :trial, do: length(graded_trials(id, form, opts)), else: 0

        opts =
          opts |> Keyword.put(:ran_as, to_string(launched_by)) |> Keyword.put(:trial_index, index)

        post =
          postcheck(
            id,
            s["need"],
            form,
            Keyword.merge(opts, stage: :tested, job_id: job_id, record: false)
          )

        expired = DateTime.diff(DateTime.utc_now(), since) > @acceptance_timeout_s

        if match?([%{check: :infrastructure}], post.checks) and
             relaunches(id) < @acceptance_infra_relaunches do
          relaunch_acceptance(id, s["need"], form, job_id, post, opts)
        else
          conclude_acceptance(id, s["need"], form, job_id, post, expired, opts)
        end

      _ when recent? ->
        soul = Keyword.get(opts, :soul_fn, &EDS.get_soul/1).(id)

        cond do
          soul && soul[:status] in ["active", "idle"] ->
            post = postcheck(id, s["need"], form, Keyword.put(opts, :stage, :admitted))
            job_id = post.test_job

            :ets.insert(
              @memo,
              {{:post, id},
               {if(job_id, do: :admitted, else: :tested), job_id, DateTime.utc_now()}}
            )

            true

          soul && soul[:status] == "shadow" and trial_before_admission?() and
              Trial.cases(form) != [] ->
            graded = graded_trials(id, form, opts)

            if Trial.bar(graded).verdict == :pending,
              do: launch_trial(id, s["need"], form, length(graded), opts),
              else: false

          true ->
            false
        end

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp relaunch_acceptance(id, need, form, halted_job, post, opts) do
    [%{detail: detail}] = post.checks
    attempt = relaunches(id) + 1
    soul = Keyword.get(opts, :soul_fn, &EDS.get_soul/1).(id)
    stage = if soul && soul[:status] == "shadow", do: :trial, else: :admitted
    relaunched = postcheck(id, need, form, Keyword.put(opts, :stage, stage))

    case relaunched.test_job do
      new_job when is_binary(new_job) ->
        :ets.insert(@memo, {{:relaunch, id}, attempt})
        :ets.insert(@memo, {{:post, id}, {stage, new_job, DateTime.utc_now()}})

        emit("acceptance_relaunched", %{
          actor_id: id,
          need: need,
          halted_job: halted_job,
          test_job: new_job,
          attempt: attempt,
          halt: detail
        })

        true

      _ ->
        conclude_acceptance(id, need, form, halted_job, post, true, opts)
    end
  end

  defp conclude_acceptance(id, need, form, job_id, post, expired, opts) do
    if post.passed or expired or not match?([%{check: :finished}], post.checks) do
      tested = postcheck(id, need, form, Keyword.merge(opts, stage: :tested, job_id: job_id))

      if Keyword.get(opts, :ran_as) == "trial" do
        conclude_trial(id, need, form, job_id, tested, opts)
      else
        :ets.insert(@memo, {{:post, id}, {:tested, job_id, DateTime.utc_now()}})

        after_trial(
          id,
          Keyword.get(opts, :spawn_subject, %{}),
          tested,
          Keyword.put(opts, :job_id, job_id)
        )
      end

      true
    else
      false
    end
  end

  defp conclude_trial(id, need, form, job_id, tested, opts) do
    before = graded_trials(id, form, opts)
    sha = Trial.form_sha(form)

    row = %{
      actor_id: id,
      need: need,
      form_sha: sha,
      trial_index: Keyword.get(opts, :trial_index, length(before)),
      test_job: job_id,
      passed: tested.passed == true,
      checks: Enum.map(tested.checks, &%{check: &1.check, ok: &1.ok, detail: &1.detail})
    }

    emit(@trials_stream, "spawn_trial_graded", row)
    bar = Trial.bar(before ++ [row])

    case bar.verdict do
      :pending ->
        :ets.delete(@memo, {:post, id})

        unless launch_trial(id, need, form, length(before) + 1, opts),
          do: :ets.insert(@memo, {{:post, id}, {:tested, job_id, DateTime.utc_now()}})

      verdict ->
        jobs = Enum.map(before, &(&1["test_job"] || &1[:test_job])) ++ [job_id]

        emit("spawn_admission_bar", %{
          actor_id: id,
          need: need,
          form_sha: sha,
          verdict: verdict,
          passes: bar.passes,
          fails: bar.fails,
          k: bar.k,
          n: bar.n,
          trials: jobs
        })

        :ets.insert(@memo, {{:post, id}, {:tested, job_id, DateTime.utc_now()}})

        detail =
          "#{bar.passes} of #{bar.counted} fresh trials passed on form #{sha} (bar: #{bar.k} of #{bar.n}): #{Enum.join(jobs, ", ")}"

        decided = %{
          tested
          | passed: verdict == :passed,
            checks: [check(:admission_bar, verdict == :passed, detail) | tested.checks]
        }

        after_trial(
          id,
          Keyword.get(opts, :spawn_subject, %{}),
          decided,
          Keyword.put(opts, :job_id, job_id)
        )
    end
  end

  defp launch_trial(id, need, form, index, opts) do
    soul = Keyword.get(opts, :soul_fn, &EDS.get_soul/1).(id)
    kase = Trial.case_at(form, index)
    quoted = if kase, do: Trial.quoted_ids(kase["goal"], body_of(soul, %{})), else: []

    if quoted != [] and not memo_once({:not_held_out, id, Trial.form_sha(form)}) do
      false
    else
      post =
        postcheck(
          id,
          need,
          form,
          opts |> Keyword.put(:stage, :trial) |> Keyword.put(:trial_index, index)
        )

      case post.test_job do
        job_id when is_binary(job_id) ->
          :ets.insert(@memo, {{:post, id}, {:trial, job_id, DateTime.utc_now()}})
          true

        _ ->
          false
      end
    end
  end

  defp graded_trials(id, form, opts) do
    sha = Trial.form_sha(form)

    opts
    |> Keyword.get(:trials_fn, &durable_trials/1)
    |> then(& &1.(id))
    |> Enum.map(&stringify_keys/1)
    |> Enum.filter(&(&1["form_sha"] == sha))
    |> Enum.sort_by(&to_string(&1["at"]))
    |> Enum.uniq_by(& &1["test_job"])
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.graded_trials", e)
      []
  end

  defp durable_trials(id) do
    @trials_stream
    |> EventLog.recent(1000)
    |> Enum.flat_map(fn
      %{type: "spawn_trial_graded", payload: %{"actor_id" => ^id} = p} -> [p]
      _ -> []
    end)
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.durable_trials", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_proposal.durable_trials", {:exit, reason})
      []
  end

  defp relaunches(id) do
    case :ets.lookup(@memo, {:relaunch, id}) do
      [{_, n}] -> n
      _ -> 0
    end
  end

  @spec open_vote_for(String.t(), GenServer.server()) :: Pipeline.t() | nil
  def open_vote_for(need, server \\ PipelineServer) do
    server
    |> PipelineServer.list()
    |> Enum.find(fn p ->
      p.kind == @kind and (p.status == :open or (p.status == :passed and is_nil(p.enacted_at))) and
        GapName.related?(to_string(p.subject["need"]), need)
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp open_or_declined(need) do
    cutoff = DateTime.add(DateTime.utc_now(), -cooldown_days() * 86_400, :second)

    PipelineServer.list()
    |> Enum.filter(&(&1.kind == @kind and GapName.related?(to_string(&1.subject["need"]), need)))
    |> Enum.find_value(fn p ->
      cond do
        p.status == :open ->
          "vote #{p.id} on it is open"

        p.status == :passed and is_nil(p.enacted_at) ->
          "vote #{p.id} passed and awaits building"

        p.status in [:rejected, :failed, :withdrawn] and after?(p.proposed_at, cutoff) ->
          "vote #{p.id} was #{p.status} on #{String.slice(to_string(p.proposed_at), 0, 10)}; not re-proposed for #{cooldown_days()} days"

        true ->
          nil
      end
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp related_holders(need) do
    EDS.directory_entries()
    |> Enum.filter(fn {_id, soul} ->
      Enum.any?(List.wrap(soul[:capabilities]), &(is_binary(&1) and GapName.related?(&1, need)))
    end)
    |> Enum.reject(fn {_id, soul} -> is_atom(soul[:module]) and not is_nil(soul[:module]) end)
    |> Enum.map(fn {id, soul} ->
      %{
        id: id,
        status: to_string(soul[:status] || "unknown"),
        agency_level: soul[:agency_level] || 0
      }
    end)
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.related_holders", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_proposal.related_holders", {:exit, reason})
      []
  end

  defp default_tools do
    EDS.list_tools() |> Enum.map(&String.downcase/1)
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.default_tools", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_proposal.default_tools", {:exit, reason})
      []
  end

  defp default_mentioned(spelling) do
    Crane.Tools.FindCapability.mentioned_by(spelling, EDS.list_tools())
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.default_mentioned", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_proposal.default_mentioned", {:exit, reason})
      []
  end

  defp default_covered(need) do
    case Crane.Discovery.resolve(need) do
      {:confident, %{kind: kind} = cand, _how, _meta} -> {kind, cand[:name] || cand[:id]}
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp discovered_ids(need) do
    case Crane.Discovery.resolve(need) do
      {:confident, cand, _how, _meta} -> [cand[:id] || cand[:name]]
      {:candidates, cands, _meta} -> Enum.map(cands, &(&1[:id] || &1[:name]))
      _ -> []
    end
    |> Enum.map(&to_string/1)
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.discovered_ids", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("spawn_proposal.discovered_ids", {:exit, reason})
      []
  end

  defp actor_exists?(id), do: EDS.get_soul(id) != nil

  defp resolves?(id) when is_binary(id) do
    EDS.tool_registered?(String.replace(id, "-", "_")) or EDS.get_soul(id) != nil or
      EDS.get_soul(String.replace(id, "_", "-")) != nil
  rescue
    _ -> false
  end

  defp resolves?(_), do: false
  defp creator(_subject), do: builder()

  defp tutor_for(id, %{"proposed_by" => by}) when is_binary(by) do
    case EDS.assign_tutor(id, by, by) do
      :ok -> by
      {:error, reason} -> "none (#{inspect(reason)})"
    end
  rescue
    e -> "none (#{Exception.message(e)})"
  catch
    :exit, r -> "none (#{inspect(r)})"
  end

  defp tutor_for(_, _), do: "none"

  defp evidence_clause(subject) do
    case {evidence(subject, :jobs), evidence(subject, :window_h)} do
      {j, w} when is_integer(j) and is_integer(w) ->
        " (#{j} distinct jobs in #{w} h looked for it)"

      _ ->
        ""
    end
  end

  defp evidence(subject, field) when field in [:detail, :rung, :verdict] do
    ev = Map.get(subject, "evidence") || %{}
    ev[field] || ev[to_string(field)]
  end

  defp evidence(subject, field) do
    ev = Map.get(subject, "evidence") || %{}
    rec = ev[:record] || ev["record"] || %{}
    rec[field] || rec[to_string(field)]
  end

  @spec answer_text(term()) :: String.t()
  def answer_text(text) when is_binary(text), do: text

  def answer_text(content) when is_map(content) or is_list(content),
    do: content |> strings() |> Enum.join("\n")

  def answer_text(nil), do: ""
  def answer_text(other), do: inspect(other)

  defp strings(s) when is_binary(s), do: [s]
  defp strings(%_{} = struct), do: struct |> Map.from_struct() |> strings()

  defp strings(m) when is_map(m),
    do:
      m
      |> Enum.sort_by(fn {k, _} -> to_string(k) end)
      |> Enum.flat_map(fn {_k, v} -> strings(v) end)

  defp strings(l) when is_list(l), do: Enum.flat_map(l, &strings/1)
  defp strings(_), do: []

  @spec carries_expected?(String.t(), String.t()) :: boolean()
  def carries_expected?(_text, ""), do: false
  def carries_expected?(text, expect), do: String.contains?(String.downcase(text), expect)

  defp acceptance_payload(actor_id, form, kase) do
    channel = Application.get_env(:crane, :spawn_acceptance_channel, "curiosity_loop")

    %{
      "goal" => kase["goal"],
      "max_steps" => kase["max_steps"] || @acceptance_max_steps,
      "channel" => channel,
      "actor_id" => actor_id,
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: channel},
      "spawn_acceptance" => %{
        "actor_id" => actor_id,
        "need" => form["need"],
        "form_sha" => Trial.form_sha(form)
      }
    }
    |> then(fn p ->
      if kase["routing_profile"],
        do: Map.put(p, "routing_profile", kase["routing_profile"]),
        else: p
    end)
  end

  defp enqueue_acceptance(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  defp acceptance_result(job_id) do
    case acceptance_outcome(job_id) do
      :running ->
        case infrastructure_halt(job_id) do
          nil -> :running
          halt -> {:infrastructure_halt, halt}
        end

      done ->
        done
    end
  end

  defp infrastructure_halt(job_id) do
    case Crane.Jobs.Ending.halt_of(job_id) do
      nil -> nil
      %{halt: halt} -> to_string(halt)
    end
  end

  defp acceptance_outcome(job_id) do
    turns = ContextBuffer.get(job_id)

    case Enum.find(
           Enum.reverse(turns),
           &(&1.role == "observation" and Map.get(&1.meta, :tool_name) == "done")
         ) do
      nil -> :running
      t -> {:done, Map.get(t.meta, :done_status), answer_text(t.content)}
    end
  rescue
    _ -> :running
  catch
    :exit, _ -> :running
  end

  defp goal_of(job_id), do: SpawnPolicy.durable_goal(job_id)

  defp body_of(soul, spawned) do
    path = spawned[:path] || (soul && soul[:path])

    cond do
      is_binary(path) and File.exists?(path) ->
        path |> File.read!() |> String.split("---", parts: 3) |> List.last() |> to_string()

      soul && is_binary(soul[:body]) ->
        soul[:body]

      true ->
        ""
    end
  rescue
    e ->
      Crane.FailSoft.record("spawn_proposal.body_of", e)
      ""
  end

  defp precheck_payload(pre) do
    %{
      need: pre.need,
      verdict: pre.verdict,
      rung: pre.rung,
      source: pre.source,
      detail: pre.detail,
      record: pre.record
    }
  end

  defp changed?(c, pre) do
    sig = {pre.verdict, pre.rung, c.jobs, recurrence_of(c)}

    case :ets.lookup(@memo, {:pre, c.key}) do
      [{_, ^sig}] ->
        false

      _ ->
        :ets.insert(@memo, {{:pre, c.key}, sig})
        true
    end
  end

  defp memo_once(key), do: :ets.insert_new(@memo, {key, true})

  @doc false
  def ensure_memo do
    case :ets.whereis(@memo) do
      :undefined ->
        try do
          :ets.new(@memo, [:named_table, :public, :set])
        rescue
          ArgumentError -> :ok
        end

        :ok

      _ ->
        :ok
    end
  end

  def reset_memo do
    ensure_memo()
    :ets.delete_all_objects(@memo)
    :ok
  end

  defp to_dt(%DateTime{} = dt), do: dt

  defp to_dt(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp to_dt(_), do: nil

  defp stale?(at, now, ttl) do
    case to_dt(at) do
      %DateTime{} = dt -> DateTime.diff(now, dt, :second) > ttl
      _ -> false
    end
  end

  defp after?(at, cutoff) do
    case to_dt(at) do
      %DateTime{} = dt -> DateTime.compare(dt, cutoff) == :gt
      _ -> false
    end
  end

  defp check(name, ok, detail), do: %{check: name, ok: ok == true, detail: detail}
  defp recurrence_of(%{} = rec), do: rec[:occasions] || rec[:jobs] || 0
  defp recurrence_of(_), do: 0

  defp suggested_id(need) do
    base = slug(need) |> String.slice(0, 50) |> String.trim("-")
    if base == "", do: "specialist", else: base <> "-specialist"
  end

  defp slug(s),
    do:
      s
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")

  defp list_of(nil), do: []

  defp list_of(l) when is_list(l),
    do: l |> Enum.map(&(&1 |> to_string() |> String.trim())) |> Enum.reject(&(&1 == ""))

  defp list_of(s) when is_binary(s), do: s |> String.split(",") |> list_of()
  defp list_of(_), do: []

  defp stringify_keys(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify_keys(other), do: other

  defp stringify(nil), do: ""
  defp stringify(l) when is_list(l), do: Enum.map_join(l, ", ", &to_string/1)
  defp stringify(v) when is_binary(v), do: v
  defp stringify(v), do: to_string(v)

  defp field_doc(name),
    do: Enum.find_value(@questionnaire, "", &(&1.name == name && &1.description))

  defp tag({:ok, _} = ok, _), do: ok
  defp tag({:error, e}, t), do: {:error, {t, e}}
  defp emit(type, payload), do: emit(@stream, type, payload)

  defp emit(stream, type, payload) do
    emitter = Application.get_env(:crane, :spawn_proposal_emitter, &EventLog.append/3)

    emitter.(
      stream,
      type,
      Crane.JsonSafe.sanitize(Map.put(payload, :at, DateTime.to_iso8601(DateTime.utc_now())))
    )
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
