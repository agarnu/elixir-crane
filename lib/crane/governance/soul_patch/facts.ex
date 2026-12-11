# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.SoulPatch.Facts do
  @moduledoc """
  Gathers the facts a reviewer sees when deciding on a proposed rewrite or retirement of a
  section in an actor's soul document, and shapes them into the review subject and the event
  payload. Drafts are clipped to a maximum length, the guard result is reported as plain text,
  and the size and served-prompt effect of the change are summarized. It also parses evidence
  identifiers from a proposal and checks each one against the proposer's notebook or the job
  store.
  - subject/1 builds the review subject map with clipped drafts, guard text, size, and
    evidence status.
  - event_payload/2 drops the draft bodies and records SHA-256 hashes and character counts
    instead.
  - evidence_ids/1 splits a free-text evidence string into unique identifiers.
  - resolve_evidence/2 returns how many identifiers resolved and a status line for each.
  - served/4 reports the length of the actor's stable prompt body after the change.
  """

  alias Crane.SkillForge

  @value_max 6_000
  @clip_to 5_900
  @readable_max 300
  @evidence_id ~r/\A(?:job-\d+-[0-9a-f]{4,}|nb-[0-9a-f]{6,})\z/i

  def value_max, do: @value_max

  @spec subject(map()) :: map()
  def subject(f) do
    target = f.target
    branch = f.branch
    marker = &clip(&1, target, branch)

    %{
      "lane" => "review",
      "actor_id" => target,
      "summary" => summary(f),
      "draft_before" => marker.(f.before),
      "draft_after" => marker.(f.after),
      "guard" => guard_text(f.guard),
      "size" =>
        "section #{String.length(f.before)} → #{String.length(f.after)} chars; " <>
          "whole body #{f.body_before} → #{f.body_after} chars",
      "served" => marker.(f.served),
      "evidence_resolved" => marker.(f.evidence_resolved),
      "readable" => readable(f),
      "direction" => f.direction
    }
  end

  @spec summary(map()) :: String.t()
  def summary(f) do
    verb = if f.direction == "retire", do: "retire", else: "rewrite"

    "#{f.proposer} proposes to #{verb} section #{f.section} of #{f.target}'s soul.md " <>
      "(#{String.length(f.before)} → #{String.length(f.after)} chars)"
  end

  defp readable(f) do
    text =
      "Decide over draft_before → draft_after (plus guard, size, served, evidence_resolved). " <>
        "Your assent MERGES draft_after into #{f.target}'s soul.md at once; a dissent rejects it " <>
        "and #{f.proposer} is told why."

    String.slice(text, 0, @readable_max)
  end

  @spec clip(String.t(), String.t(), String.t()) :: String.t()
  def clip(text, target, branch) when is_binary(text) do
    n = String.length(text)

    if n <= @value_max do
      text
    else
      String.slice(text, 0, @clip_to) <>
        "\n[first 5,900 of #{n} chars — read the rest with patch_skill list_sections / " <>
        "GET /actors/#{target}/branch/#{branch}]"
    end
  end

  @spec guard_text(:ok | {:error, {:flagged, list()}} | term()) :: String.t()
  def guard_text(:ok), do: "clean"

  def guard_text({:error, {:flagged, findings}}) do
    "FLAGGED (the merge will be blocked by SkillGuard as long as these stand): " <>
      Enum.map_join(findings, "; ", fn f -> "#{f.category}/#{f.label}" end)
  end

  def guard_text(other), do: "not computed: #{inspect(other, limit: 5)}"

  @spec event_payload(map(), map()) :: map()
  def event_payload(subject, raw) do
    subject
    |> Map.drop(["draft_before", "draft_after", "readable"])
    |> Map.merge(%{
      "draft_before_sha256" => sha(raw.before),
      "draft_before_chars" => String.length(raw.before),
      "draft_after_sha256" => sha(raw.after),
      "draft_after_chars" => String.length(raw.after)
    })
  end

  defp sha(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  @spec evidence_ids(String.t() | nil) :: [String.t()]
  def evidence_ids(s) when is_binary(s) do
    s
    |> String.split(~r/[\s,;]+/, trim: true)
    |> Enum.map(&String.trim(&1, "."))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def evidence_ids(_), do: []

  @spec resolve_evidence([String.t()], String.t()) :: {non_neg_integer(), String.t()}
  def resolve_evidence(ids, proposer) do
    results = Enum.map(ids, &{&1, resolve_one(&1, proposer)})
    found = Enum.count(results, fn {_, r} -> match?({:found, _}, r) end)

    text =
      Enum.map_join(results, "; ", fn
        {id, {:found, detail}} -> "#{id}: found (#{detail})"
        {id, {:missing, why}} -> "#{id}: #{why}"
      end)

    {found, text}
  end

  defp resolve_one(id, proposer) do
    cond do
      not Regex.match?(@evidence_id, id) ->
        {:missing, "not an evidence id (a job-N-hex or nb-hex id)"}

      String.starts_with?(String.downcase(id), "nb-") ->
        resolve_note(id, proposer)

      true ->
        resolve_job(id)
    end
  end

  defp resolve_note(id, proposer) do
    case Enum.find(Crane.ActorNotebook.entries(proposer), &(&1["id"] == id)) do
      nil -> {:missing, "not found in #{proposer}'s notebook"}
      e -> {:found, "#{proposer}'s notebook, #{e["kind"]}, #{e["status"]}"}
    end
  rescue
    _ -> {:missing, "notebook unreadable"}
  end

  defp resolve_job(id) do
    case safe_meta(id) do
      %{} = meta when map_size(meta) > 0 ->
        {:found, "actor #{meta[:actor_id] || "?"}, registered"}

      _ ->
        fetch = Application.get_env(:crane, :job_record_fetch_fn, &Crane.EventLog.fetch/2)

        case fetch.("job:" <> id, 200) do
          {:ok, [_ | _] = newest_first, _} ->
            actor =
              Enum.find_value(newest_first, fn e ->
                p = Map.get(e, :payload) || %{}
                Map.get(p, :actor_id) || Map.get(p, "actor_id")
              end)

            status = newest_first |> hd() |> Map.get(:type)
            {:found, "actor #{actor || "?"}, #{status || "?"}"}

          {:ok, [], _} ->
            {:missing, "not found"}

          _ ->
            {:missing, "not found (the job store could not be read)"}
        end
    end
  rescue
    _ -> {:missing, "not found (the job store could not be read)"}
  catch
    :exit, _ -> {:missing, "not found (the job store could not be read)"}
  end

  defp safe_meta(id) do
    Crane.ContextBuffer.get_job_meta(id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec served(String.t(), String.t(), String.t(), String.t()) :: String.t()
  def served(target, _section, _new_text, branch_full) do
    {_, body} = SkillForge.split_frontmatter_body(branch_full)

    "#{target}'s own prompt serves the whole stable body (Crane.ActorContext): " <>
      "#{String.length(body)} chars after this change."
  end
end
