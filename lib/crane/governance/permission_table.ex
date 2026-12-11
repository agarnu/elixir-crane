# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.PermissionTable do
  @moduledoc """
  Governs which frontmatter fields of an actor document can be changed, and by whom. Each
  field maps to a permission tier (t0 immutable through t4 freely mutable) and a self-proposal
  rule (blocked, allowed, or directional). It provides lookups for those rules, a t2 fallback
  for unknown fields, a tier for status changes, and severity classification for proposed
  changes. check_merge/4 diffs a branch's frontmatter against the stable version, rejects
  immutable-field or self-dealing edits, and otherwise returns the highest tier touched.

  - field_rules/0 returns the full rule table.
  - rule_for/1 and tier_for/1 look up a single field and log a warning for unknown ones.
  - classify_severity/1 maps field names or a changes map to :low or :high.
  - check_merge/4 returns {:ok, tier} or an error tuple naming the offending fields.
  """

  require Logger

  @type tier :: :t0 | :t1 | :t2 | :t3 | :t4
  @type self_proposal :: :blocked | :allowed | :directional
  @type rule :: %{tier: tier(), self_proposal: self_proposal(), note: String.t() | nil}
  @field_rules %{
    "id" => %{tier: :t0, self_proposal: :blocked, note: "immutable identity anchor"},
    "module" => %{tier: :t0, self_proposal: :blocked, note: "dispatch resolution"},
    "version" => %{tier: :t1, self_proposal: :blocked, note: "system-managed by SkillForge"},
    "stable" => %{tier: :t1, self_proposal: :blocked, note: "system-managed by SkillForge"},
    "fork_of" => %{tier: :t1, self_proposal: :blocked, note: "system-managed by SkillForge"},
    "supersedes" => %{tier: :t1, self_proposal: :blocked, note: "system-managed by SkillForge"},
    "promoted_at" => %{tier: :t1, self_proposal: :blocked, note: "system-managed by SkillForge"},
    "maintained_by" => %{tier: :t1, self_proposal: :blocked, note: "system-managed by SkillForge"},
    "updated_at" => %{tier: :t1, self_proposal: :blocked, note: "system-managed by SkillForge"},
    "handler" => %{tier: :t1, self_proposal: :blocked, note: "reserved, documentation-only today"},
    "upstream_sha" => %{
      tier: :t1,
      self_proposal: :blocked,
      note: "system-managed by SoulUpstream"
    },
    "upstream_source" => %{
      tier: :t1,
      self_proposal: :blocked,
      note: "system-managed by SoulUpstream"
    },
    "upstream_at" => %{tier: :t1, self_proposal: :blocked, note: "system-managed by SoulUpstream"},
    "type" => %{tier: :t2, self_proposal: :allowed, note: "routing category"},
    "capabilities" => %{tier: :t2, self_proposal: :allowed, note: "affects who_knows routing"},
    "role" => %{tier: :t2, self_proposal: :allowed, note: "affects the drafter's routing"},
    "interested_in" => %{
      tier: :t2,
      self_proposal: :allowed,
      note: "affects trace activation routing (Crane.Trace)"
    },
    "agency_level" => %{
      tier: :t2,
      self_proposal: :blocked,
      note: "execution privilege, peer-granted only"
    },
    "status" => %{tier: :t2, self_proposal: :directional, note: "directional — see status_tier/2"},
    "connections" => %{
      tier: :t2,
      self_proposal: :blocked,
      note: "bilateral handshake only — EDS.propose_connection/5 + accept_connection/5"
    },
    "tutor" => %{
      tier: :t2,
      self_proposal: :blocked,
      note: "who consents for a non-agentic actor — EDS.assign_tutor/3"
    },
    "tags" => %{tier: :t3, self_proposal: :allowed, note: "broader discovery tags"},
    "neighborhood" => %{
      tier: :t3,
      self_proposal: :allowed,
      note: "auto-managed by EDS; frontmatter is init convenience"
    },
    "confidence_scores" => %{
      tier: :t3,
      self_proposal: :blocked,
      note: "self-reported prior, free-riding vector"
    },
    "votes" => %{tier: :t4, self_proposal: :allowed, note: "designed to be freely self-mutable"},
    "agency_votes" => %{tier: :t4, self_proposal: :allowed, note: "own opinion of OTHER actors"},
    "branch_preferences" => %{tier: :t4, self_proposal: :allowed, note: "consumer-side only"},
    "model_profile" => %{tier: :t4, self_proposal: :allowed, note: "own worker-profile config"},
    "platform" => %{tier: :t4, self_proposal: :allowed, note: "channel-actor metadata, doc only"},
    "media_supported" => %{
      tier: :t4,
      self_proposal: :allowed,
      note: "channel-actor metadata, doc only"
    }
  }

  @default_rule %{
    tier: :t2,
    self_proposal: :allowed,
    note: "unknown field — defaulted"
  }
  @tier_rank %{t4: 0, t3: 1, t2: 2, t1: 3, t0: 4}

  @spec field_rules() :: %{String.t() => rule()}
  def field_rules, do: @field_rules

  @spec rule_for(String.t() | atom()) :: rule()
  def rule_for(field) do
    key = to_string(field)

    case Map.fetch(@field_rules, key) do
      {:ok, rule} ->
        rule

      :error ->
        Logger.warning(
          "[permission_table] unknown frontmatter field #{inspect(key)} — " <>
            "defaulting to tier #{inspect(@default_rule.tier)}, add it to @field_rules"
        )

        @default_rule
    end
  end

  @spec tier_for(String.t() | atom()) :: tier()
  def tier_for(field), do: rule_for(field).tier

  @spec status_tier(String.t() | nil, String.t() | nil) :: tier()
  def status_tier(_old_status, new_status) when new_status in ["idle", "offline"], do: :t4
  def status_tier(_old_status, _new_status), do: :t2

  @spec self_dealing?(String.t() | atom(), String.t(), String.t()) :: boolean()
  def self_dealing?(field, proposer_id, actor_id) do
    proposer_id == actor_id and rule_for(field).self_proposal == :blocked
  end

  @spec classify_severity(map() | [String.t() | atom()]) :: :low | :high
  def classify_severity(proposed_changes) when is_map(proposed_changes) do
    proposed_changes |> Map.keys() |> classify_severity()
  end

  def classify_severity(fields) when is_list(fields) do
    fields
    |> Enum.map(&tier_for/1)
    |> max_tier()
    |> severity_for_tier()
  end

  @spec check_merge(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, tier()}
          | {:error, {:immutable_field_changed, [String.t()]}}
          | {:error, {:self_dealing, [String.t()]}}
  def check_merge(stable_content, branch_content, proposer_id, actor_id) do
    changes =
      diff_frontmatter(stable_content, branch_content)
      |> Enum.reject(fn {field, _old, _new} -> tier_for(field) == :t1 end)

    immutable_fields =
      for {field, _old, _new} <- changes, tier_for(field) == :t0, do: field

    if immutable_fields != [] do
      {:error, {:immutable_field_changed, immutable_fields}}
    else
      self_dealing_fields =
        for {field, old_value, new_value} <- changes,
            blocked_for_self?(field, old_value, new_value, proposer_id, actor_id),
            do: field

      if self_dealing_fields != [] do
        {:error, {:self_dealing, self_dealing_fields}}
      else
        max_tier = changes |> Enum.map(fn {field, _, _} -> tier_for(field) end) |> max_tier()
        {:ok, max_tier}
      end
    end
  end

  defp blocked_for_self?(_field, _old, _new, proposer_id, actor_id) when proposer_id != actor_id,
    do: false

  defp blocked_for_self?(field, old_value, new_value, _proposer_id, _actor_id) do
    case rule_for(field).self_proposal do
      :blocked -> true
      :allowed -> false
      :directional -> status_tier(old_value, new_value) != :t4
    end
  end

  defp max_tier([]), do: :t4
  defp max_tier(tiers), do: Enum.max_by(tiers, &Map.fetch!(@tier_rank, &1))

  defp severity_for_tier(tier) when tier in [:t3, :t4], do: :low
  defp severity_for_tier(_tier), do: :high

  @spec diff_frontmatter(String.t(), String.t()) :: [
          {String.t(), String.t() | nil, String.t() | nil}
        ]
  defp diff_frontmatter(stable_content, branch_content) do
    stable_fields = parse_frontmatter_fields(stable_content)
    branch_fields = parse_frontmatter_fields(branch_content)

    all_keys =
      MapSet.union(MapSet.new(Map.keys(stable_fields)), MapSet.new(Map.keys(branch_fields)))

    all_keys
    |> Enum.map(fn key -> {key, Map.get(stable_fields, key), Map.get(branch_fields, key)} end)
    |> Enum.filter(fn {_key, old_block, new_block} -> old_block != new_block end)
    |> Enum.map(fn {key, old_block, new_block} ->
      {key, scalar_value(old_block), scalar_value(new_block)}
    end)
  end

  defp parse_frontmatter_fields(content) do
    case Regex.run(~r/\A---\n(.*?)\n---\n?/ms, content, capture: :all_but_first) do
      [fm] ->
        fm
        |> String.split("\n")
        |> Enum.reduce([], fn line, acc ->
          cond do
            Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*:/, line) ->
              [{top_level_key(line), [line]} | acc]

            acc == [] ->
              acc

            true ->
              [{key, lines} | rest] = acc
              [{key, [line | lines]} | rest]
          end
        end)
        |> Enum.map(fn {key, lines} ->
          {key, lines |> Enum.reverse() |> Enum.join("\n") |> String.trim_trailing()}
        end)
        |> Map.new()

      nil ->
        %{}
    end
  end

  defp top_level_key(line) do
    [key | _] = String.split(line, ":", parts: 2)
    key
  end

  defp scalar_value(nil), do: nil

  defp scalar_value(block) do
    [first_line | _] = String.split(block, "\n", parts: 2)

    case Regex.run(~r/^[A-Za-z_][A-Za-z0-9_]*:\s*"?([^"\n]*)"?\s*$/, first_line) do
      [_, ""] -> nil
      [_, value] -> value
      _ -> nil
    end
  end
end
