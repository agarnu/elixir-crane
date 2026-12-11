# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Doors.Soul do
  @moduledoc """
  This module is the door for changes to an actor's soul, the ## sections of its soul.md
  document. It validates a proposed section change with its why and evidence fields, then
  opens a review through the patch-skill tool. Review status comes from the pipeline server,
  and verification compares the section on disk with the proposed text by hash.
  - validate/2 requires a section, a why, evidence, and content for replace patches.
  - open/2 submits a propose_review action and records the pipeline id as the decision.
  - status/1 maps the pipeline review to deciding, passed, held, rejected, or lapsed.
  - enact/1 succeeds only once the pipeline reports an enacted_at time.
  - verify/2 reads the actor's soul.md and checks the section hash, or confirms a removed
    section is gone.
  """
  @behaviour Crane.Evolution.Door

  alias Crane.{ExpertiseDirectoryServer, SkillForge}
  alias Crane.Governance.PipelineServer

  @fields ~s({"door": "soul", "section": "## Method", "content": "<the section's new text, without its header line>", ) <>
            ~s("why": "the old method skipped the size check that failed in the cited jobs", ) <>
            ~s("evidence": ["job-12-ab12cd"]})

  @impl true
  def kind, do: "soul"

  def example, do: @fields

  @impl true
  def validate(product, ctx) do
    section = trim(product["section"])
    why = trim(product["why"])
    content = product["content"]
    patch_type = product["patch_type"] || "replace"

    cond do
      section == "" ->
        {:error, :schema,
         "section is required: an existing ## header of the soul. A full soul product: " <>
           @fields}

      why == "" ->
        {:error, :schema,
         "why is required: one or two sentences on what the change fixes. A full soul product: " <>
           @fields}

      patch_type == "replace" and not (is_binary(content) and String.trim(content) != "") ->
        {:error, :schema,
         "content is required: the section's full new text. A full soul product: " <> @fields}

      evidence(product["evidence"]) == "" ->
        {:error, :schema,
         "evidence is required: job or notebook ids that show why. A full soul product: " <>
           @fields}

      true ->
        {:ok,
         %{
           "section" => section,
           "content" => if(is_binary(content), do: content, else: ""),
           "why" => why,
           "evidence" => evidence(product["evidence"]),
           "target" => trim(product["target"]) |> blank_to(ctx.by),
           "patch_type" => patch_type
         }}
    end
  end

  @doc false
  def dry_run(p, _ctx),
    do: "would open a soul review of #{p["target"]}'s #{p["section"]} before the soul arbiter"

  @impl true
  def open(p, ctx) do
    params = %{
      "action" => "propose_review",
      "actor_id" => p["target"],
      "section" => p["section"],
      "content" => p["content"],
      "why" => p["why"],
      "evidence" => p["evidence"],
      "patch_type" => p["patch_type"]
    }

    case Crane.Tools.PatchSkill.execute_as(ctx.by, params) do
      {:ok, %{pipeline_id: pid} = res} ->
        note =
          if res[:seat] == "legacy",
            do:
              "Review #{pid} is decided outside crane (the legacy soul arbiter seat); the change waits until it resolves. " <>
                "evolve action=status shows it.",
            else: "Review #{pid}: #{res[:note]} #{res[:next]}"

        {:ok,
         %{
           decision: %{kind: :pipeline, id: pid},
           artefact: %{
             ref: "soul:#{p["target"]}#" <> res[:section],
             sha256: sha(String.trim(p["content"]))
           },
           note: String.trim(note)
         }}

      {:error, _atom, text} when is_binary(text) ->
        {:error, :refused, text}

      other ->
        {:error, :refused, "the soul review could not be opened: #{inspect(other, limit: 6)}"}
    end
  end

  @impl true
  def status(%{decision: %{id: pid}}) when is_binary(pid) do
    case PipelineServer.get(server(), pid) do
      %{status: :open} ->
        :deciding

      %{status: s, enacted_at: at} when s in [:passed, :overridden] and not is_nil(at) ->
        :passed

      %{status: s} when s in [:passed, :overridden] ->
        {:held, "the review passed; the merge has not landed yet"}

      %{status: :rejected} ->
        :rejected

      %{status: s} when s in [:withdrawn, :lapsed] ->
        :lapsed

      nil ->
        {:held, "review #{pid} is not on this node's pipeline server"}

      %{status: other} ->
        {:held, "review #{pid} is #{other}"}
    end
  catch
    :exit, _ -> {:held, "the pipeline server could not be read"}
  end

  @impl true
  def enact(%{decision: %{id: pid}}) do
    case PipelineServer.get(server(), pid) do
      %{enacted_at: at} when not is_nil(at) ->
        {:ok, %{"merged_by_lane" => true, "pipeline" => pid}}

      _ ->
        {:error, :merge_not_landed}
    end
  end

  @impl true
  def verify(%{product: p, artefact: %{sha256: sha}, decision: %{id: pid}}, _effect) do
    path = Path.join([ExpertiseDirectoryServer.actors_root(), p["target"], "soul.md"])
    section = section_of(pid) || p["section"]

    with {:ok, full} <- File.read(path),
         {_fm, body} = SkillForge.split_frontmatter_body(full) do
      case {p["patch_type"], SkillForge.section_text(body, section)} do
        {"remove", {:error, _}} ->
          :ok

        {"remove", {:ok, _}} ->
          {:error, :section_still_present}

        {_, {:ok, text}} ->
          if sha(String.trim(SkillForge.plain_section_text(text))) == sha,
            do: :ok,
            else: {:error, :section_differs}

        {_, other} ->
          {:error, {:section_not_found, other}}
      end
    else
      {:error, r} -> {:error, {:soul_unreadable, r}}
    end
  end

  @impl true
  def readback(_change), do: nil

  defp section_of(pid) do
    case PipelineServer.get(server(), pid) do
      %{subject: %{"section" => s}} -> s
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp evidence(l) when is_list(l), do: l |> Enum.filter(&is_binary/1) |> Enum.join(", ")
  defp evidence(s) when is_binary(s), do: String.trim(s)
  defp evidence(_), do: ""

  defp trim(s) when is_binary(s), do: String.trim(s)
  defp trim(_), do: ""

  defp blank_to("", d), do: d
  defp blank_to(v, _), do: v

  defp sha(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  defp server, do: Application.get_env(:crane, :evolution_pipeline_server, PipelineServer)
end
