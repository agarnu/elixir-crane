# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.VoteContext do
  @moduledoc """
  Helper functions that inspect the subject of a governance pipeline vote. They extract
  references to jobs, tasks, and pipelines from the subject's fields, excluding the pipeline's
  own id, and report whether the subject is malformed, whether it requires reads before
  voting, and whether a supplied reads map covers the pipeline or its references. The module
  keeps no state and delegates coverage checks to the job read-coverage module.
  - refs/1 returns the deduplicated, lowercased references found in a pipeline or map subject.
  - job_refs/1 keeps only the job references.
  - malformed?/1 is true when a subject has no references, actor, substantive author text, or
    other content.
  - reads_required?/1 is true when references exist or the subject carries a readable field.
  - informed?/2 checks read coverage for the pipeline id or any of its references.
  """

  alias Crane.Governance.Pipeline

  @record_keys ~w(context trial_job triage_job spawn_pipeline)
  @author_text_keys ~w(summary motivation rationale body description readable)
  @author_text_min 40
  @bookkeeping ~w(scope question proposed_by roster_size group why kind id electorate roster)

  @ref ~r/(?:job-\d+-[0-9a-f]{4,}|task-\d+|pipe-[a-z_]+-[0-9a-f]{6,})/i

  @spec refs(Pipeline.t() | map()) :: [String.t()]
  def refs(%Pipeline{id: id, subject: subject}), do: refs_of(subject, id)
  def refs(%{"subject" => subject} = p), do: refs_of(subject, p["id"])
  def refs(_), do: []

  @spec job_refs(Pipeline.t() | map()) :: [String.t()]
  def job_refs(p), do: p |> refs() |> Enum.filter(&String.starts_with?(&1, "job-"))

  @spec malformed?(Pipeline.t() | map()) :: boolean()
  def malformed?(%Pipeline{subject: subject} = p), do: malformed_subject?(subject, refs(p))
  def malformed?(%{"subject" => subject} = p), do: malformed_subject?(subject, refs(p))
  def malformed?(_), do: true

  @spec reads_required?(Pipeline.t() | map()) :: boolean()
  def reads_required?(%Pipeline{subject: subject} = p), do: refs(p) != [] or readable?(subject)
  def reads_required?(%{"subject" => subject} = p), do: refs(p) != [] or readable?(subject)
  def reads_required?(_), do: false

  @spec informed?(Pipeline.t() | map(), map()) :: boolean()
  def informed?(%Pipeline{id: id} = p, reads) when is_map(reads),
    do: informed_by?(id, refs(p), reads)

  def informed?(%{"id" => id} = p, reads) when is_map(reads), do: informed_by?(id, refs(p), reads)
  def informed?(_, _), do: false

  defp informed_by?(id, refs, reads) do
    (is_binary(id) and Crane.Jobs.ReadCoverage.read?(reads, id)) or
      Enum.any?(refs, &Crane.Jobs.ReadCoverage.read?(reads, &1))
  end

  defp refs_of(subject, own) when is_map(subject) do
    own = own && String.downcase(own)

    explicit =
      Enum.flat_map(@record_keys, fn k ->
        case Map.get(subject, k) do
          v when is_binary(v) -> [v]
          vs when is_list(vs) -> Enum.filter(vs, &is_binary/1)
          _ -> []
        end
      end)

    named =
      subject
      |> Enum.reject(fn {k, _} -> to_string(k) in @record_keys end)
      |> Enum.flat_map(fn {_, v} -> strings(v) end)

    (explicit ++ named)
    |> Enum.flat_map(fn s -> @ref |> Regex.scan(s) |> Enum.map(&String.downcase(hd(&1))) end)
    |> Enum.reject(&(&1 == own))
    |> Enum.uniq()
  end

  defp refs_of(subject, _own) when is_binary(subject),
    do: @ref |> Regex.scan(subject) |> Enum.map(&String.downcase(hd(&1))) |> Enum.uniq()

  defp refs_of(_, _), do: []

  defp malformed_subject?(subject, refs) when is_map(subject) do
    actor? = is_binary(subject["actor"] || subject["actor_id"])

    text? = Enum.any?(@author_text_keys, &author_text?(Map.get(subject, &1)))

    content? =
      Enum.any?(subject, fn {k, v} ->
        to_string(k) not in @bookkeeping and to_string(k) not in @author_text_keys and present?(v)
      end)

    refs == [] and not actor? and not text? and not content?
  end

  defp malformed_subject?(subject, _refs) when is_binary(subject), do: String.trim(subject) == ""
  defp malformed_subject?(_, _), do: true

  defp author_text?(v) when is_binary(v), do: String.length(String.trim(v)) >= @author_text_min
  defp author_text?(_), do: false

  defp readable?(%{"readable" => r}) when is_binary(r), do: true
  defp readable?(_), do: false

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?([]), do: false
  defp present?(m) when is_map(m), do: map_size(m) > 0
  defp present?(_), do: true

  defp strings(v) when is_binary(v), do: [v]
  defp strings(vs) when is_list(vs), do: Enum.flat_map(vs, &strings/1)
  defp strings(%{} = m), do: m |> Map.values() |> Enum.flat_map(&strings/1)
  defp strings(_), do: []
end
