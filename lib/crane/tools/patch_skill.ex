# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.PatchSkill do
  @moduledoc """
  Implements the patch_skill tool, which edits the markdown body of an actor's soul.md (its ##
  guidance sections) on versioned branches. It forks branches, patches or lists sections,
  proposes merging to stable or demoting stable, drafts bodies from a reference, and submits
  section reviews for a single arbiter. It cannot change code, tool behaviour, routing, or
  soul frontmatter such as capabilities, model profile, or module. When actor_id is omitted,
  list_sections and propose_review default to the calling job's actor, and execute_as
  attributes a call to a named submitter.
  - fork: create a branch from from_branch (default stable)
  - patch: replace, add, or remove one section's text
  - propose_merge and propose_demote: request promotion to stable or demotion of stable
  - list_sections: list editable section headers, with scoped addresses when headers repeat
  - propose_review: submit one section draft with why and evidence ids
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [
        :skill_mutation,
        :soul_mutation,
        :registry_read,
        :eventlog_append,
        :filesystem_read,
        :governance_read,
        :job_record_read,
        :actor_notebook_read
      ],
      key: ["action", "actor_id"]
    )
  end

  alias Crane.{SkillForge, ExpertiseDirectoryServer}
  require Logger
  @impl true
  def describe do
    %{
      name: "patch_skill",
      capabilities: ["skill-versioning", "soul-patching", "skill-mutation"],
      description:
        "Edit the markdown BODY of an actor's soul.md (its ## sections of guidance prose) on a versioned branch: " <>
          "fork, patch a section you own, propose merging to stable or demoting stable. It cannot change code — " <>
          "no tool's behaviour, params, routing, ports or models — nor soul frontmatter (capabilities, model_profile, " <>
          "module); a tool's soul.md is documentation only. list_sections shows the editable sections. " <>
          "propose_review: an agentic actor puts one section's draft of its own soul (content, why, evidence = " <>
          "job/notebook ids) before the single arbiter; an assent merges it.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description:
            "fork | patch | propose_merge | propose_demote | list_sections | author_from_reference | propose_review",
          default: nil
        },
        %{
          name: "actor_id",
          type: "string",
          required: true,
          description:
            "the actor whose soul.md body to edit (e.g. 'data-extractor'); defaults to you for propose_review",
          default: nil
        },
        %{
          name: "branch",
          type: "string",
          required: false,
          description: "branch name (for fork: the new name; for patch/merge: the target branch)",
          default: nil
        },
        %{
          name: "section",
          type: "string",
          required: false,
          description: "section header to patch (e.g. '## Extract timestamps')",
          default: nil
        },
        %{
          name: "content",
          type: "string",
          required: false,
          description:
            "patch / propose_review: the section's new text, WITHOUT its header line; " <>
              "author_from_reference: the whole drafted body",
          default: nil
        },
        %{
          name: "why",
          type: "string",
          required: false,
          description: "propose_review: what the change fixes, one or two sentences",
          default: nil
        },
        %{
          name: "evidence",
          type: "string",
          required: false,
          description:
            "propose_review: job / notebook entry ids, comma separated (a list is accepted)",
          default: nil
        },
        %{
          name: "patch_type",
          type: "string",
          required: false,
          description: "replace | add | remove (for patch action, default: replace)",
          default: "replace"
        },
        %{
          name: "from_branch",
          type: "string",
          required: false,
          description: "source branch to fork from (default: stable)",
          default: "stable"
        },
        %{
          name: "reference",
          type: "string",
          required: false,
          description:
            "for author_from_reference: free-text description of the observation/pattern motivating the draft",
          default: nil
        }
      ]
    }
  end

  @attributed ~w(fork patch propose_merge propose_demote author_from_reference propose_review)
  @defaults_to_caller ~w(propose_review list_sections)

  @impl true
  def execute(%{"action" => action} = params)
      when action in @defaults_to_caller and is_map(params) do
    case Map.get(params, "actor_id") do
      id when is_binary(id) and id != "" ->
        dispatch(action, params)

      _ ->
        case Crane.JobIdentity.resolve(params) do
          {:ok, %Crane.JobIdentity{actor: me}} ->
            dispatch(action, Map.put(params, "actor_id", me))

          _ ->
            {:error, :schema,
             "actor_id is required for #{action} (it defaults to you only inside a job)"}
        end
    end
  end

  def execute(%{"action" => action} = params) when action in @attributed do
    case Map.get(params, "actor_id") do
      id when is_binary(id) and id != "" ->
        dispatch(action, params)

      _ ->
        {:error, :schema,
         "actor_id is required for #{action} (the actor whose soul.md body it acts on)"}
    end
  end

  def execute(%{"action" => action}) do
    {:error, :schema,
     "unknown action '#{action}'. Use: fork, patch, propose_merge, propose_demote, list_sections, author_from_reference, propose_review"}
  end

  def execute(_) do
    {:error, :schema, "missing required params: action, actor_id"}
  end

  defp dispatch("list_sections", params), do: list_sections(params)

  defp dispatch(_action, params) do
    with {:ok, %Crane.JobIdentity{actor: me}} <- Crane.JobIdentity.resolve(params) do
      act(me, params)
    end
  end

  defp list_sections(%{"actor_id" => actor_id} = params) do
    branch = Map.get(params, "branch", "stable")

    case ExpertiseDirectoryServer.read_branch(actor_id, branch) do
      {:ok, body} ->
        sections = SkillForge.list_sections(body)

        result = %{
          actor_id: actor_id,
          branch: branch,
          sections: sections,
          count: length(sections)
        }

        if length(Enum.uniq(sections)) < length(sections),
          do: {:ok, Map.put(result, :addresses, SkillForge.list_scoped_sections(body))},
          else: {:ok, result}

      {:error, _} ->
        {:error, :execution, "could not read #{actor_id}:#{branch}"}
    end
  end

  @spec execute_as(String.t(), map()) :: {:ok, map()} | {:error, atom(), String.t()}
  def execute_as(submitter, %{"action" => action, "actor_id" => _} = params)
      when is_binary(submitter) and submitter != "" and action in @attributed,
      do: act(submitter, params)

  def execute_as(submitter, %{"action" => "propose_review"} = params)
      when is_binary(submitter) and submitter != "",
      do: act(submitter, Map.put(params, "actor_id", submitter))

  def execute_as(_submitter, params), do: execute(Map.delete(params, "__job_id__"))

  defp act(submitter, %{"action" => "fork", "actor_id" => actor_id} = params) do
    branch = Map.get(params, "branch", "nightly")
    from = Map.get(params, "from_branch", "stable")

    case SkillForge.fork(actor_id, branch, submitter, from: from) do
      {:ok, path} ->
        {:ok,
         %{
           action: "fork",
           actor_id: actor_id,
           branch: branch,
           path: path,
           forked_by: submitter,
           from: from
         }}

      {:error, reason} ->
        {:error, :execution, "fork failed: #{inspect(reason)}"}
    end
  end

  defp act(submitter, %{"action" => "patch", "actor_id" => actor_id} = params) do
    branch = Map.get(params, "branch")
    section = Map.get(params, "section", "")
    content = Map.get(params, "content", "")

    patch_type =
      case Map.get(params, "patch_type", "replace") do
        "replace" -> :replace
        "add" -> :add
        "remove" -> :remove
        _ -> :replace
      end

    if is_nil(branch) or branch == "" do
      {:error, :schema, "branch is required for patch (use fork first, then patch your branch)"}
    else
      case SkillForge.patch(actor_id, branch, submitter, patch_type, %{
             section: section,
             content: content
           }) do
        {:ok, path} ->
          {:ok,
           %{
             action: "patch",
             actor_id: actor_id,
             branch: branch,
             patch_type: patch_type,
             section: section,
             patched_by: submitter
           }}

        {:error, :stable_requires_merge} ->
          {:error, :execution, "cannot patch stable directly — fork first, then propose_merge"}

        {:error, :not_owner} ->
          {:error, :execution,
           "you (#{submitter}) are not the maintainer of this branch — fork your own or submit to the owner"}

        {:error, :no_maintainer} ->
          {:error, :execution,
           "branch '#{branch}' has no maintainer, so nobody may patch it directly — fork your own branch and patch that"}

        {:error, {:reserved_branch_name, b}} ->
          {:error, :execution,
           "'#{b}' is a reserved branch (stable, upstream, or a vN.M archive) — fork your own branch and patch that"}

        {:error, {:ambiguous_section, address, scopes}} ->
          {:error, :execution, ambiguous_message(address, scopes)}

        {:error, {:section_not_found, address}} ->
          {:error, :execution,
           "nothing written: no section '#{address}' in #{actor_id}:#{branch} — list_sections shows the addresses"}

        {:error, {:scope_not_found, heading}} ->
          {:error, :execution,
           "nothing written: no heading line exactly '#{heading}' in #{actor_id}:#{branch} — list_sections shows the addresses"}

        {:error, {:ambiguous_scope, heading}} ->
          {:error, :execution,
           "nothing written: the heading line '#{heading}' occurs more than once in #{actor_id}:#{branch}, so a section cannot be added under it by address"}

        {:error, {:section_exists, address}} ->
          {:error, :execution,
           "nothing written: '#{address}' already exists — use patch_type replace to change it"}

        {:error, reason} ->
          {:error, :execution, "patch failed: #{inspect(reason)}"}
      end
    end
  end

  defp act(submitter, %{"action" => "propose_merge", "actor_id" => actor_id} = params) do
    branch = Map.get(params, "branch", "nightly")
    initiative = "merge:#{actor_id}:#{branch}→stable"
    version_info = ExpertiseDirectoryServer.list_versions(actor_id)

    cond do
      branch not in version_info.branches ->
        {:error, :schema,
         "branch '#{branch}' does not exist for #{actor_id}. Available: #{inspect(version_info.branches)}"}

      ExpertiseDirectoryServer.initiative_enacted?(initiative) ->
        {:error, :execution,
         "initiative '#{initiative}' was already enacted — fork again under a new branch name to propose further changes"}

      true ->
        Logger.info("[patch_skill] #{submitter} proposed merge: #{initiative}")

        Crane.EventLog.append("governance", "merge_proposed", %{
          initiative: initiative,
          actor_id: actor_id,
          branch: branch,
          proposed_by: submitter
        })

        tally = ExpertiseDirectoryServer.vote_tally()
        initiative_votes = Map.get(tally, initiative, %{})
        yes_count = Map.get(initiative_votes, :yes, 0)
        quorum_needed = Map.get(initiative_votes, :quorum, 1)

        if yes_count >= quorum_needed do
          ExpertiseDirectoryServer.mark_initiative_enacted(initiative)

          case SkillForge.execute_merge(actor_id, branch) do
            {:ok, result} ->
              {:ok, Map.merge(result, %{action: "merge_executed", initiative: initiative})}

            {:error, reason} ->
              {:error, :execution, "merge execution failed: #{inspect(reason)}"}
          end
        else
          {:ok,
           %{
             action: "merge_proposed",
             initiative: initiative,
             votes_for: yes_count,
             quorum_needed: quorum_needed,
             status: "pending — needs more votes"
           }}
        end
    end
  end

  defp act(submitter, %{"action" => "propose_demote", "actor_id" => actor_id} = params) do
    stable_version = ExpertiseDirectoryServer.list_versions(actor_id).stable_version
    initiative = "demote:#{actor_id}:v#{stable_version}"

    if ExpertiseDirectoryServer.initiative_enacted?(initiative) do
      {:error, :execution, "initiative '#{initiative}' was already enacted"}
    else
      Logger.info("[patch_skill] #{submitter} proposed demote: #{initiative}")

      Crane.EventLog.append("governance", "demote_proposed", %{
        initiative: initiative,
        actor_id: actor_id,
        proposed_by: submitter
      })

      tally = ExpertiseDirectoryServer.vote_tally()
      initiative_votes = Map.get(tally, initiative, %{})
      yes_count = Map.get(initiative_votes, :yes, 0)
      quorum_needed = Map.get(initiative_votes, :quorum, 1)

      if yes_count >= quorum_needed do
        ExpertiseDirectoryServer.mark_initiative_enacted(initiative)

        case SkillForge.execute_demote(actor_id, submitter) do
          {:ok, result} ->
            {:ok, Map.merge(result, %{action: "demote_executed", initiative: initiative})}

          {:error, :no_prior_version} ->
            {:error, :execution,
             "#{actor_id} has no prior stable version to restore (no supersedes trail)"}

          {:error, reason} ->
            {:error, :execution, "demote execution failed: #{inspect(reason)}"}
        end
      else
        {:ok,
         %{
           action: "demote_proposed",
           initiative: initiative,
           votes_for: yes_count,
           quorum_needed: quorum_needed,
           status: "pending — needs more votes"
         }}
      end
    end
  end

  defp act(submitter, %{"action" => "author_from_reference", "actor_id" => actor_id} = params) do
    branch = Map.get(params, "branch", "nightly")
    from = Map.get(params, "from_branch", "stable")
    reference = Map.get(params, "reference")
    content = Map.get(params, "content")

    cond do
      is_nil(reference) or reference == "" ->
        {:error, :schema,
         "reference is required for author_from_reference (what observation/pattern motivated this draft?)"}

      is_nil(content) or content == "" ->
        {:error, :schema,
         "content is required for author_from_reference (the drafted soul.md body)"}

      true ->
        case SkillForge.author_from_reference(actor_id, branch, submitter, reference, content,
               from: from
             ) do
          {:ok, path} ->
            {:ok,
             %{
               action: "author_from_reference",
               actor_id: actor_id,
               branch: branch,
               path: path,
               authored_by: submitter,
               from: from,
               reference: reference
             }}

          {:error, {:source_not_found, from_branch}} ->
            {:error, :execution,
             "author_from_reference requires an existing '#{from_branch}' to fork from — crane has no brand-new-actor primitive yet, create #{actor_id}/soul.md first"}

          {:error, reason} ->
            {:error, :execution, "author_from_reference failed: #{inspect(reason)}"}
        end
    end
  end

  defp act(me, %{"action" => "propose_review", "actor_id" => target} = params) do
    given = params |> Map.get("section") |> to_string() |> String.trim()
    content = params |> Map.get("content") |> then(&if(is_binary(&1), do: &1, else: ""))
    why = params |> Map.get("why") |> then(&if(is_binary(&1), do: String.trim(&1), else: ""))
    max = Application.get_env(:crane, :soul_review_max_section_chars, 6_000)

    with {:ok, evidence} <- review_evidence_param(Map.get(params, "evidence")),
         {:ok, direction} <- review_direction(Map.get(params, "patch_type", "replace")),
         :ok <- agentic_proposer(me),
         :ok <- review_target(me, target),
         :ok <- review_fields(given, content, why, direction, max),
         {:ok, stable_full} <- read_stable(target),
         {:ok, section, before} <- stable_section(stable_full, target, given),
         {:ok, content, header_note} <-
           content_without_header(content, section, given, direction),
         :ok <- review_fields(section, content, why, direction, max),
         :ok <- review_changes(before, content, direction),
         {:ok, ids, resolved_text} <- review_evidence(evidence, me),
         :ok <- one_open_review(me) do
      open_review(me, target, %{
        section: section,
        given: given,
        header_note: header_note,
        content: if(direction == "retire", do: "", else: content),
        direction: direction,
        why: why,
        evidence: Enum.join(ids, ", "),
        evidence_resolved: resolved_text,
        before: SkillForge.plain_section_text(before),
        stable_full: stable_full
      })
    end
  end

  defp review_evidence_param(nil), do: {:ok, ""}
  defp review_evidence_param(s) when is_binary(s), do: {:ok, s}

  defp review_evidence_param(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: {:ok, Enum.join(list, ", ")},
      else: review_evidence_param(:other)
  end

  defp review_evidence_param(_other),
    do:
      {:error, :schema,
       "nothing proposed: evidence takes job / notebook entry ids as a string (comma separated) or a list of " <>
         "strings, e.g. \"job-12-ab12cd, nb-0a1b2c3d\"."}

  defp content_without_header(content, _section, _given, "retire"), do: {:ok, content, nil}

  defp content_without_header(content, section, given, _replace) do
    lines = String.split(content, "\n")
    first = Enum.find_index(lines, &(String.trim(&1) != ""))

    {lines, note} =
      if first && own_header_line?(Enum.at(lines, first), section, given) do
        {lines |> List.delete_at(first) |> Enum.drop_while(&(String.trim(&1) == "")),
         "The first line of content was the section's own header (#{String.trim(Enum.at(lines, first))}); " <>
           "it was dropped — content is the text under the header."}
      else
        {lines, nil}
      end

    case stray_header(lines) do
      nil ->
        {:ok, Enum.join(lines, "\n"), note}

      line ->
        {:error, :schema,
         "nothing proposed: content holds a header line (#{inspect(String.slice(line, 0, 80))}). A review changes " <>
           "ONE existing section's text: give the text under #{section} only, with no `## ` or `# ` lines."}
    end
  end

  defp own_header_line?(line, section, given) do
    line = String.trim(line)

    String.starts_with?(line, "## ") and
      (line == section or line == given or prefix_of?(header_key(line), header_key(section)))
  end

  defp stray_header(lines) do
    {found, _fence} =
      Enum.reduce_while(lines, {nil, false}, fn line, {nil, fence} ->
        cond do
          String.starts_with?(line, "## ") ->
            {:halt, {line, fence}}

          String.starts_with?(String.trim_leading(line), ["```", "~~~"]) ->
            {:cont, {nil, not fence}}

          not fence and String.starts_with?(line, "# ") ->
            {:halt, {line, fence}}

          true ->
            {:cont, {nil, fence}}
        end
      end)

    found
  end

  defp header_key(text) do
    text
    |> String.split(" > ")
    |> List.last()
    |> String.trim()
    |> String.replace_prefix("## ", "")
    |> String.trim()
    |> String.downcase()
  end

  defp prefix_of?("", _), do: false
  defp prefix_of?(given, header), do: String.starts_with?(header, given)

  defp review_direction("replace"), do: {:ok, "replace"}
  defp review_direction(nil), do: {:ok, "replace"}
  defp review_direction("remove"), do: {:ok, "retire"}

  defp review_direction(other),
    do:
      {:error, :schema,
       "nothing proposed: propose_review takes patch_type replace (default) or remove, not '#{other}'. " <>
         "A NEW section is not offered through a review (the arbiter decides over an existing section); for " <>
         "notes of your own that need no review, role_doc write is the door (no name = your standing role notes)."}

  defp soul_of(id) do
    ExpertiseDirectoryServer.get_soul(id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp agency_of(nil), do: 0

  defp agency_of(soul) do
    case Map.get(soul, :agency_level) || Map.get(soul, "agency_level") do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  defp agentic_proposer(me) do
    agency = agency_of(soul_of(me))

    if agency >= 1 do
      :ok
    else
      {:error, :execution,
       "nothing proposed: you (#{me}) have agency_level #{agency}; only an agentic actor (agency >= 1) may " <>
         "propose a soul change. Your notebook stays open to you: record what you learned " <>
         "with notebook action=lesson."}
    end
  end

  defp review_target(me, me), do: :ok

  defp review_target(_me, target) do
    soul = soul_of(target)
    mode = Application.get_env(:crane, :soul_review_targets, :own_and_voiceless)

    cond do
      is_nil(soul) ->
        {:error, :execution, "nothing proposed: no actor '#{target}' in the directory."}

      agency_of(soul) >= 1 ->
        {:error, :execution,
         "nothing proposed: #{target} is an agentic actor — it speaks for its own soul. Tell it what you " <>
           "found (its notebook is readable, its board is open); it can propose the change itself."}

      mode == :own_only ->
        {:error, :execution,
         "nothing proposed: this deployment accepts a review only of the proposer's OWN soul " <>
           "(soul_review_targets: :own_only); #{target} is not you."}

      true ->
        :ok
    end
  end

  defp review_fields(section, content, why, direction, max) do
    cond do
      section == "" ->
        {:error, :schema,
         "nothing proposed: section is required (an existing ## header, e.g. '## Method' or its first words; " <>
           "list_sections shows them)."}

      why == "" ->
        {:error, :schema,
         "nothing proposed: why is required (one or two sentences: what this change fixes)."}

      String.length(content) > max ->
        {:error, :schema,
         "nothing proposed: the draft is #{String.length(content)} chars; a review section is at most #{max} " <>
           "(the arbiter must read it whole). Propose a shorter section — nothing was cut."}

      direction == "replace" and String.trim(content) == "" ->
        {:error, :schema,
         "nothing proposed: content is empty. Give the full proposed text of the section, or use " <>
           "patch_type remove to retire it."}

      true ->
        :ok
    end
  end

  defp read_stable(target) do
    path = Path.join([ExpertiseDirectoryServer.actors_root(), target, "soul.md"])

    case File.read(path) do
      {:ok, c} ->
        {:ok, c}

      _ ->
        {:error, :execution,
         "nothing proposed: #{target} has no stable soul.md to review a change to."}
    end
  end

  @addresses_in_refusal 40

  defp stable_section(stable_full, target, given) do
    {_fm, body} = SkillForge.split_frontmatter_body(stable_full)

    case SkillForge.section_text(body, given) do
      {:ok, text} ->
        {:ok, given, text}

      {:error, {:ambiguous_section, address, scopes}} ->
        {:error, :execution, ambiguous_message(address, scopes)}

      {:error, _} ->
        candidates =
          if String.contains?(given, " > "),
            do: [],
            else:
              body
              |> SkillForge.list_sections()
              |> Enum.uniq()
              |> Enum.filter(&prefix_of?(header_key(given), header_key(&1)))

        case candidates do
          [header] ->
            case SkillForge.section_text(body, header) do
              {:ok, text} ->
                {:ok, header, text}

              {:error, {:ambiguous_section, address, scopes}} ->
                {:error, :execution, ambiguous_message(address, scopes)}

              {:error, _} ->
                {:error, :execution, no_section_message(body, target, given, [])}
            end

          many ->
            {:error, :execution, no_section_message(body, target, given, many)}
        end
    end
  end

  defp no_section_message(body, target, given, many) do
    addresses = SkillForge.list_scoped_sections(body)
    shown = Enum.take(addresses, @addresses_in_refusal)
    more = length(addresses) - length(shown)

    lead =
      case many do
        [] ->
          "no section '#{given}' in #{target}'s stable soul"

        _ ->
          "'#{given}' starts #{length(many)} section headers in #{target}'s stable soul, so it does not pick one"
      end

    "nothing proposed: #{lead} — a review changes or retires an EXISTING section. Its sections: " <>
      Enum.map_join(shown, " | ", & &1) <>
      if(more > 0, do: " (+#{more} more)", else: "") <>
      ". Give one of these as section. A NEW section is not offered through a review; for notes of your own " <>
      "that need no review, role_doc write is the door (no name = your standing role notes)."
  end

  defp review_changes(_before, _content, "retire"), do: :ok

  defp review_changes(before, content, _replace) do
    if String.trim(SkillForge.plain_section_text(before)) == String.trim(content) do
      {:error, :execution,
       "nothing proposed: the draft is the section's current text — there is no change to decide."}
    else
      :ok
    end
  end

  defp review_evidence(evidence, me) do
    case Crane.Governance.SoulPatch.Facts.evidence_ids(evidence) do
      [] ->
        {:error, :schema,
         "nothing proposed: evidence is required — the job ids and/or your notebook entry ids that show why " <>
           "(comma or space separated)."}

      ids ->
        case Crane.Governance.SoulPatch.Facts.resolve_evidence(ids, me) do
          {0, text} ->
            {:error, :execution,
             "nothing proposed: none of the evidence resolves (#{text}). Cite a job id that exists or one of " <>
               "your own notebook entry ids."}

          {_n, text} ->
            {:ok, ids, text}
        end
    end
  end

  defp one_open_review(me) do
    open =
      Crane.Governance.PipelineServer.list()
      |> Enum.find(
        &(&1.kind == :soul_patch and &1.status == :open and &1.subject["requesting_actor"] == me)
      )

    case open do
      nil ->
        :ok

      p ->
        {:error, :execution,
         "nothing proposed: you already have an open soul review, #{p.id} (#{p.subject["target_actor"]} " <>
           "#{p.subject["section"]}). One at a time: wait for its decision (you are told in your notebook)."}
    end
  rescue
    _ ->
      {:error, :execution, "nothing proposed: the governance pipeline server could not be read."}
  catch
    :exit, _ ->
      {:error, :execution, "nothing proposed: the governance pipeline server could not be read."}
  end

  defp open_review(me, target, r) do
    alias Crane.Governance.SoulPatch
    alias Crane.Governance.SoulPatch.Facts

    branch = "review-" <> (:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower))
    kind = if r.direction == "retire", do: :remove, else: :replace

    with {:ok, path} <- SkillForge.fork(target, branch, me),
         {:ok, _} <-
           SkillForge.patch(target, branch, me, kind, %{section: r.section, content: r.content}) do
      result =
        try do
          branch_full = File.read!(path)
          {_, body_after} = SkillForge.split_frontmatter_body(branch_full)
          {_, body_before} = SkillForge.split_frontmatter_body(r.stable_full)

          facts = %{
            proposer: me,
            target: target,
            section: r.section,
            direction: r.direction,
            branch: branch,
            before: r.before,
            after: r.content,
            body_before: String.length(body_before),
            body_after: String.length(body_after),
            guard: Crane.SkillGuard.scan(branch_full),
            served: Facts.served(target, r.section, r.content, branch_full),
            evidence_resolved: r.evidence_resolved
          }

          extra = Facts.subject(facts)

          case SoulPatch.propose(%{
                 requesting_actor: me,
                 target_actor: target,
                 branch: branch,
                 section: r.section,
                 direction: r.direction,
                 why: r.why,
                 evidence: r.evidence,
                 lane: "review",
                 subject_extra: extra
               }) do
            {:ok, res} ->
              Crane.EventLog.append(
                "governance",
                "soul_review_proposed",
                Facts.event_payload(
                  Map.merge(extra, %{
                    "pipeline" => res.pipeline_id,
                    "arbiter" => res.routed_to,
                    "seat" => res.seat,
                    "requesting_actor" => me,
                    "target_actor" => target,
                    "branch" => branch,
                    "section" => r.section,
                    "why" => r.why,
                    "evidence" => r.evidence
                  }),
                  facts
                )
              )

              {:ok, res}

            err ->
              err
          end
        rescue
          e -> {:error, {:raised, Exception.message(e)}}
        end

      case result do
        {:ok, res} ->
          resolved =
            if r.section != r.given,
              do: " section '#{r.given}' was resolved to #{r.section}.",
              else: ""

          {:ok,
           %{
             action: "propose_review",
             pipeline_id: res.pipeline_id,
             decided_by: res.routed_to,
             seat: res.seat,
             branch: branch,
             actor_id: target,
             section: r.section,
             note:
               "#{res.routed_to} decides, alone — never you, the proposer." <>
                 resolved <> if(r.header_note, do: " " <> r.header_note, else: ""),
             next:
               "#{res.routed_to} is woken to read the draft and decide. On assent it is merged into " <>
                 "#{target}'s soul automatically; on dissent the branch is dropped. Either way you are told in " <>
                 "your notebook. If a later upstream text differs from the merged section, it is held, not " <>
                 "adopted over your change."
           }}

        {:error, reason} ->
          SoulPatch.delete_branch(target, branch)

          {:error, :execution,
           "nothing proposed: the review could not be opened (#{inspect(reason, limit: 10)}); the branch was removed."}
      end
    else
      {:error, reason} ->
        SoulPatch.delete_branch(target, branch)

        {:error, :execution,
         "nothing proposed: the draft branch could not be made (#{inspect(reason, limit: 10)})."}
    end
  end

  defp ambiguous_message(address, scopes) do
    header =
      case Regex.run(~r/ > (## .*)\z/s, address, capture: :all_but_first) do
        [sub_header] -> sub_header
        nil -> address
      end

    named = scopes |> Enum.filter(&is_binary/1) |> Enum.uniq()

    where =
      Enum.map_join(scopes, ", ", fn s ->
        if is_binary(s), do: "'#{s}'", else: "(above the first # heading)"
      end)

    hint =
      case named do
        [] ->
          "None sits under a # heading, so it cannot be addressed uniquely."

        _ when length(named) < length(scopes) ->
          "Some copies share a heading, so not every one can be addressed; " <>
            "the scoped form '<# heading line> > #{header}' picks one where it is unique, e.g. section: '#{hd(named)} > #{header}'."

        _ ->
          "Address one with its # heading line, ' > ', then the header, e.g. section: '#{hd(named)} > #{header}'."
      end

    "nothing written: section '#{address}' appears #{length(scopes)} times, under #{where}. " <>
      hint
  end
end
