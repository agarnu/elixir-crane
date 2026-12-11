# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.SpawnActor do
  @moduledoc """
  Implements the spawn_actor tool, which creates a new specialist actor. It validates the
  request (a kebab-case actor_id, capabilities, a one-line role, a description, a rationale,
  and an optional neighborhood or a whole soul.md text), rejects caller-set fields such as
  status and agency_level, and scans the soul text with the skill guard before anything is
  written. The new actor is written to the expertise directory in shadow status with agency 0,
  so it is not live-routable until an admission graph patch is enacted. The module also
  assigns a default tutor, records the spawn in the event log, and refuses to overwrite an
  existing actor id.

  - manifest/0 declares the tool's reach, key, effect, and receipt fields.
  - describe/0 returns the tool's name, capabilities, and parameter list.
  - execute/1 runs a spawn from a plain parameter map.
  - execute_trusted/2 runs a spawn with a guard option that can be set to warn instead of
    block.
  - soul is read only as a whole soul.md document with a frontmatter block.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [
        :actor_spawn,
        :soul_mutation,
        :eventlog_append,
        :governance_petition,
        :registry_read,
        :governance_read
      ],
      key: ["actor_id"],
      effect: {:external, identity: ["actor_id"]},
      receipt: ["actor_id"],
      note:
        "hardwired shadow/agency-0 posture is unchanged (admission is a separate, " <>
          "arbitrated graph patch the spawn proposes); :locked keeps it out of every " <>
          "static catalog, and a spawn_actor mandate — Crane.Governance.SpawnProposal's " <>
          "vote — is the route in"
    )
  end

  alias Crane.ExpertiseDirectoryServer
  require Logger

  @id_format ~r/^[a-z0-9][a-z0-9-]{0,62}$/
  @denied_params ~w(module handler status agency_level type stable version curiosity_eligible tutor)

  @impl true
  def describe do
    %{
      name: "spawn_actor",
      capabilities: ["actor-spawning", "soul-creation"],
      description:
        "Spawn a brand-new specialist actor: writes a fresh soul.md and registers it in " <>
          "the expertise directory. The new actor starts in shadow status with agency 0 — " <>
          "discoverable but NOT live-routable until admitted: the spawn proposes its admission " <>
          "as a graph patch for the arbiter; on assent it becomes routable (status active, agency 1). " <>
          "A spawn never serves the job that needed it. Use only when no existing actor covers a " <>
          "genuinely-needed capability (check find_capability first).",
      params: [
        %{
          name: "actor_id",
          type: "string",
          required: true,
          description: "kebab-case id for the new actor (e.g. 'citation-checker')",
          default: nil
        },
        %{
          name: "capabilities",
          type: "string",
          required: true,
          description: "comma-separated capability keywords the actor should be routable for",
          default: nil
        },
        %{
          name: "role",
          type: "string",
          required: true,
          description:
            "ONE line (12-200 chars): what the actor does, as a 'who does what' list reads it — written as the soul's role: line",
          default: nil
        },
        %{
          name: "description",
          type: "string",
          required: true,
          description: "the soul.md body: purpose, when to activate, how to work",
          default: nil
        },
        %{
          name: "rationale",
          type: "string",
          required: true,
          description: "why the system needs this actor (recorded in provenance + audit log)",
          default: nil
        },
        %{
          name: "tags",
          type: "string",
          required: false,
          description: "comma-separated domain tags for directory search",
          default: nil
        },
        %{
          name: "neighborhood",
          type: "string",
          required: false,
          description:
            "comma-separated EXISTING tools/actors the new actor works with (listed in its catalog; permissions still apply)",
          default: nil
        },
        %{
          name: "created_by",
          type: "string",
          required: false,
          description: "ignored from a job: the creator is the calling job's actor",
          default: nil
        },
        %{
          name: "soul",
          type: "string",
          required: false,
          description:
            "INSTEAD of capabilities/description/tags/neighborhood: the whole soul.md text, opening with its --- frontmatter block (capabilities, tags, neighborhood), then the body",
          default: nil
        }
      ]
    }
  end

  @aliases %{
    "soul" => "description",
    "body" => "description",
    "content" => "description",
    "prompt" => "description",
    "guidance" => "description",
    "soul_md" => "soul",
    "reason" => "rationale",
    "why" => "rationale",
    "justification" => "rationale",
    "id" => "actor_id",
    "name" => "actor_id",
    "actor" => "actor_id",
    "capability" => "capabilities",
    "skills" => "capabilities",
    "tools" => "neighborhood"
  }

  @impl true
  def execute(params) when is_map(params), do: run(params, :block)
  def execute(_), do: {:error, :schema, schema_message(["params must be an object"])}

  @spec execute_trusted(map(), keyword()) :: {:ok, map()} | {:error, atom(), String.t()}
  def execute_trusted(params, opts) when is_map(params) and is_list(opts),
    do: run(params, if(Keyword.get(opts, :guard) == :warn, do: :warn, else: :block))

  defp run(%{"soul" => "---" <> _ = soul} = params, guard) do
    actor_id = params |> Map.get("actor_id") |> to_string() |> String.trim()
    given = Enum.filter(~w(capabilities description tags neighborhood), &Map.has_key?(params, &1))

    case Crane.Governance.SpawnProposal.from_soul(actor_id, soul) do
      {:ok, req} when given == [] ->
        params
        |> Map.delete("soul")
        |> Map.merge(%{
          "capabilities" => Enum.join(req.capabilities, ","),
          "role" => req.role,
          "tags" => Enum.join(req.tags, ","),
          "neighborhood" => Enum.join(req.neighborhood, ","),
          "description" => req.body
        })
        |> run(guard)

      result ->
        rationale = String.trim(to_string(Map.get(params, "rationale") || ""))

        problems =
          denied_problem(params) ++
            case result do
              {:error, ps} -> ps
              _ -> []
            end ++
            if(given == [],
              do: [],
              else: [
                "give EITHER soul OR #{inspect(given)} — the soul's own frontmatter carries them"
              ]
            ) ++
            if(rationale == "",
              do: ["rationale is required: why the system needs this actor"],
              else: []
            )

        {:error, :schema, schema_message(problems)}
    end
  end

  defp run(params, guard) do
    actor_id = params |> Map.get("actor_id") |> to_string() |> String.trim()
    capabilities = parse_csv(Map.get(params, "capabilities"))
    role = String.trim(to_string(Map.get(params, "role") || ""))
    description = String.trim(to_string(Map.get(params, "description") || ""))
    rationale = String.trim(to_string(Map.get(params, "rationale") || ""))

    neighborhood =
      params
      |> Map.get("neighborhood")
      |> parse_csv()
      |> Enum.map(&String.replace(&1, "_", "-"))
      |> Enum.uniq()

    problems =
      denied_problem(params) ++
        alias_problems(params) ++
        required_problems(actor_id, capabilities, description, rationale) ++
        role_problems(role) ++
        neighborhood_problems(neighborhood)

    cond do
      problems != [] ->
        {:error, :schema, schema_message(problems) <> held_note(already_held(capabilities))}

      true ->
        case guard(actor_id, description <> "\n" <> rationale, guard) do
          :ok ->
            do_spawn(
              actor_id,
              capabilities,
              description,
              rationale,
              params |> Map.put("neighborhood", neighborhood) |> Map.put("role", role)
            )

          {:error, labels} ->
            {:error, :execution,
             "the soul text was refused by the skill guard (#{Enum.join(labels, ", ")}): a soul is guidance for " <>
               "an actor's own work — remove the flagged instruction and call once more"}
        end
    end
  end

  defp guard(actor_id, text, :block) do
    case Crane.SkillGuard.scan_and_log(text, actor_id, "create") do
      :ok -> :ok
      {:error, {:flagged, findings}} -> {:error, Enum.map(findings, & &1.label)}
    end
  end

  defp guard(actor_id, text, :warn) do
    case Crane.SkillGuard.scan(text) do
      :ok ->
        :ok

      {:error, {:flagged, findings}} ->
        Crane.EventLog.append("governance", "merge_guard_warned", %{
          actor_id: actor_id,
          branch: "create",
          reason: "skill_guard",
          findings:
            Enum.map(findings, &%{category: &1.category, label: &1.label, match: &1.match})
        })

        :ok
    end
  end

  defp denied_problem(params) do
    case Enum.filter(@denied_params, &Map.has_key?(params, &1)) do
      [] ->
        []

      denied ->
        [
          "remove #{inspect(denied)}: not caller-controllable — a spawned actor is always type=specialist, " <>
            "status=shadow, agency_level=0, no module/handler, tutor from its creator (it goes live through " <>
            "its admission, which the spawn proposes)"
        ]
    end
  end

  defp alias_problems(params) do
    for {wrong, right} <- @aliases,
        Map.has_key?(params, wrong),
        not Map.has_key?(params, right) do
      if wrong == "soul",
        do:
          "'soul' is not a parameter — did you mean 'description'? (`soul` is read only as a WHOLE soul.md, " <>
            "opening with its `---` frontmatter block; a body alone is `description`)",
        else: "'#{wrong}' is not a parameter — did you mean '#{right}'?"
    end
  end

  defp role_problems(""),
    do: [
      "role is required: ONE line, 12-200 chars, what the actor does as a 'who does what' list reads it"
    ]

  defp role_problems(role), do: Crane.ActorRole.line_problems(role)

  defp required_problems(actor_id, capabilities, description, rationale) do
    [
      actor_id == "" && "actor_id is required: kebab-case, e.g. 'citation-checker'",
      actor_id != "" and
        (not Regex.match?(@id_format, actor_id) or String.ends_with?(actor_id, "-")) &&
        "actor_id '#{actor_id}' must be kebab-case ([a-z0-9-], start/end alphanumeric, max 63 chars)",
      capabilities == [] &&
        "capabilities is required: comma-separated capability keywords, at least one",
      description == "" &&
        "description is required: the soul.md body — purpose, when to activate, how to work",
      rationale == "" && "rationale is required: why the system needs this actor"
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp neighborhood_problems(neighborhood) do
    case Enum.reject(neighborhood, &known_entry?/1) do
      [] ->
        []

      bad ->
        [
          "neighborhood names nothing registered: #{Enum.join(bad, ", ")} — list existing tools or actors only"
        ]
    end
  end

  defp known_entry?(id) do
    ExpertiseDirectoryServer.tool_registered?(String.replace(id, "-", "_")) or
      ExpertiseDirectoryServer.get_soul(id) != nil
  rescue
    _ -> false
  end

  defp held_note([]), do: ""

  defp held_note(held) do
    " Note: " <>
      Enum.map_join(held, "; ", fn {cap, hs} ->
        "'#{cap}' is already declared by " <> Enum.map_join(hs, ", ", &"#{&1.id} (#{&1.status})")
      end) <>
      " — a declared-but-unroutable actor is usually admitted (admit_actor), not cloned."
  end

  defp schema_message(problems) do
    "spawn_actor was not called correctly (#{length(problems)} problem(s)): " <>
      Enum.join(problems, "; ") <>
      ". The parameters are: actor_id (string, kebab-case), capabilities (comma-separated string), " <>
      "description (string: the soul body), rationale (string), and optionally tags, neighborhood, created_by — " <>
      "or actor_id, rationale and soul (the whole soul.md text). " <>
      "Fix all of them and call once more."
  end

  defp already_held([]), do: []

  defp already_held(capabilities) do
    held =
      Enum.map(capabilities, fn cap ->
        {cap,
         try do
           ExpertiseDirectoryServer.who_knows(cap)
           |> Enum.reject(&(&1[:type] == "tool"))
           |> Enum.filter(&(&1[:status] in ["shadow", "spawning", "offline"]))
         rescue
           e ->
             Crane.FailSoft.record("spawn_actor.already_held", e)
             []
         end}
      end)

    if Enum.all?(held, fn {_, hs} -> hs != [] end), do: held, else: []
  end

  defp do_spawn(actor_id, capabilities, description, rationale, params) do
    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    job_id = Map.get(params, "__job_id__")

    created_by =
      case Crane.JobIdentity.resolve(params) do
        {:ok, %Crane.JobIdentity{actor: actor}} ->
          actor

        _ ->
          case Map.get(params, "created_by") || Map.get(params, "__actor_id__") do
            v when is_binary(v) and v != "" -> v
            _ -> "unknown"
          end
      end

    soul = %{
      id: actor_id,
      type: "specialist",
      role: Map.get(params, "role"),
      capabilities: capabilities,
      tags: parse_csv(Map.get(params, "tags")),
      neighborhood: Map.get(params, "neighborhood", []),
      agency_level: 0,
      status: "shadow",
      curiosity_eligible: true,
      votes: %{},
      agency_votes: %{},
      version: "1.0",
      stable: true,
      updated_at: now
    }

    body = """
    #{description}

    ## Provenance

    Spawned #{now} by #{created_by}#{if job_id, do: " (job #{job_id})", else: ""}.
    Rationale: #{rationale}

    Safety posture v1: `status: shadow` (indexed, but invisible to live
    route/dispatch until admitted) and `agency_level: 0`. Admission is a
    reviewed `:graph_patch` (`admit_actor`) the spawn proposes for the
    arbiter; on assent status becomes active and agency 1. Do not flip
    status to active by hand — propose the patch.
    """

    case ExpertiseDirectoryServer.create_actor(actor_id, soul, body) do
      {:ok, path} ->
        tutor_outcome = default_tutor(actor_id, created_by)

        admission =
          if Crane.Governance.SpawnProposal.admission_deferred?(actor_id),
            do: %{
              pipeline: nil,
              arbiter: nil,
              status: :deferred,
              route: "vote_after_trial",
              error: nil
            },
            else: propose_admission(actor_id, created_by, rationale, job_id)

        Crane.EventLog.append("governance", "actor_spawned", %{
          actor_id: actor_id,
          created_by: created_by,
          job_id: job_id,
          rationale: rationale,
          capabilities: capabilities,
          status: "shadow",
          agency_level: 0,
          tutor: tutor_outcome.tutor,
          tutor_error: tutor_outcome.error,
          admission_pipeline: admission.pipeline,
          admission_route: admission[:route],
          admission_arbiter: admission.arbiter,
          admission_error: admission.error
        })

        Logger.info("[spawn_actor] #{created_by} spawned #{actor_id} (shadow, agency 0)")

        {:ok,
         %{
           actor_id: actor_id,
           path: path,
           status: "shadow",
           agency_level: 0,
           created_by: created_by,
           tutor: tutor_outcome.tutor,
           tutor_error: tutor_outcome.error,
           admission: admission,
           note:
             "Actor spawned in shadow status: discoverable but not live-routable. " <>
               admission_note(admission) <> tutor_note(tutor_outcome)
         }}

      {:error, reason} when reason in [:already_registered, :already_on_disk] ->
        {:error, :execution,
         "actor id '#{actor_id}' already exists (#{reason}) — spawn never overwrites; " <>
           "use patch_skill to evolve an existing actor"}

      {:error, reason} ->
        {:error, :execution, "actor spawn failed: #{inspect(reason)}"}
    end
  end

  defp propose_admission(actor_id, created_by, rationale, job_id) do
    case Crane.Governance.GraphPatch.propose(%{
           requesting_actor: created_by,
           rationale:
             "admit spawned actor #{actor_id}" <>
               if(job_id, do: " (spawned in job #{job_id})", else: "") <>
               ": " <> rationale,
           ops: [%{"op" => "admit_actor", "id" => actor_id}]
         }) do
      {:ok, %{ref: ref, routed_to: arbiter, status: status}} ->
        %{pipeline: ref, arbiter: arbiter, status: status, error: nil}

      {:error, reason} ->
        %{pipeline: nil, arbiter: nil, status: :not_proposed, error: inspect(reason)}
    end
  rescue
    e -> %{pipeline: nil, arbiter: nil, status: :not_proposed, error: Exception.message(e)}
  catch
    :exit, reason -> %{pipeline: nil, arbiter: nil, status: :not_proposed, error: inspect(reason)}
  end

  defp admission_note(%{pipeline: ref, arbiter: arbiter}) when is_binary(ref),
    do:
      "Its admission (shadow → active, agency 1) is proposed as graph-patch pipeline #{ref}, " <>
        "awaiting #{arbiter}'s assent; it is enacted by the hourly sweep once passed. " <>
        "It cannot serve this job."

  defp admission_note(%{status: :deferred}),
    do:
      "Its admission is NOT proposed now: the electorate votes on it after its acceptance trial, " <>
        "on the trial record. "

  defp admission_note(%{status: :approved}),
    do: "Its admission was auto-approved at proposal (no-review gate) and awaits enactment. "

  defp admission_note(%{error: error}),
    do:
      "Its admission could NOT be proposed (#{error}); propose a graph patch " <>
        "{\"op\": \"admit_actor\", \"id\": ...} by hand or the actor stays shadow. "

  defp default_tutor(_actor_id, "unknown"), do: %{tutor: nil, error: "no_creator"}

  defp default_tutor(actor_id, created_by) do
    tutor = tutor_candidate(created_by)

    case ExpertiseDirectoryServer.assign_tutor(actor_id, tutor, tutor) do
      :ok ->
        Logger.info("[spawn_actor] #{tutor} is tutor of #{actor_id} (default)")
        %{tutor: tutor, error: nil}

      {:error, reason} ->
        Logger.info(
          "[spawn_actor] #{actor_id} spawned untutored: #{tutor} cannot tutor it " <>
            "(#{inspect(reason)})"
        )

        %{tutor: nil, error: inspect(reason)}
    end
  rescue
    e -> %{tutor: nil, error: Exception.message(e)}
  catch
    :exit, reason -> %{tutor: nil, error: inspect(reason)}
  end

  defp tutor_candidate(created_by) do
    if created_by == Crane.Governance.SpawnProposal.builder(),
      do: Crane.Governance.SpawnProposal.builder_actor(),
      else: created_by
  end

  defp tutor_note(%{tutor: nil, error: error}),
    do:
      " No tutor was assigned (#{error}), so this actor cannot answer a connection " <>
        "handshake: an agentic actor must claim it via assign_tutor/3."

  defp tutor_note(%{tutor: tutor}),
    do:
      " #{tutor} is its tutor by default and answers the connection handshake on its " <>
        "behalf; the field goes inert by itself if this actor is ever promoted to agency >= 1."

  defp parse_csv(nil), do: []

  defp parse_csv(value) when is_list(value),
    do: value |> Enum.map(&to_string/1) |> Enum.join(",") |> parse_csv()

  defp parse_csv(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_csv(_), do: []
end
