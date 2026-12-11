# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Change do
  @moduledoc """
  Represents a single change record in the evolution pipeline, a proposed modification that
  moves through a fixed set of statuses until it reaches a terminal one such as verified,
  rejected, failed, or reverted. It owns the record's shape, its status history with
  timestamps and notes, and the terminal-status check. It also clips oversized product fields,
  computes a SHA-256 fingerprint of the product, converts records to and from JSON-safe
  payloads, and limits patches to a known set of keys.
  - new/2 builds a change in the proposed status, generating an id when none is given.
  - transition/5 sets a new status, appends it to history, and stamps closed_at on terminal
    statuses.
  - apply_patch/2 merges a map of updates, ignoring keys outside the known set.
  - fingerprint/1 hashes a canonical form of the product map.
  """

  @clip 4_000
  @statuses ~w(observed proposed deciding passed enacted verified read_back rejected lapsed failed reverted)
  @terminal ~w(observed verified read_back rejected lapsed failed reverted)

  def statuses, do: @statuses

  def terminal_statuses, do: @terminal

  def terminal?(%{status: s}), do: terminal?(s)
  def terminal?(s) when is_binary(s), do: s in @terminal
  def terminal?(_), do: false

  def clip_limit, do: @clip

  def new_id, do: "chg-" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))

  @spec new(map(), String.t()) :: map()
  def new(attrs, now) when is_map(attrs) and is_binary(now) do
    product = Map.get(attrs, :product, %{})

    %{
      id: Map.get(attrs, :id) || new_id(),
      door: Map.fetch!(attrs, :door),
      origin: to_s(Map.get(attrs, :origin)),
      by: Map.fetch!(attrs, :by),
      job_id: Map.get(attrs, :job_id),
      channel: to_s(Map.get(attrs, :channel)),
      trace: Map.get(attrs, :trace),
      workshop: Map.get(attrs, :workshop),
      session: Map.get(attrs, :session),
      product: clip_product(product),
      fingerprint: fingerprint(product),
      artefact: nil,
      decision: nil,
      signers: List.wrap(Map.get(attrs, :signers)) |> Enum.map(&to_string/1),
      electorate: Map.get(attrs, :electorate),
      adversarial_seat: Map.get(attrs, :adversarial_seat),
      expected_sha: Map.get(attrs, :expected_sha),
      trace_basis: Map.get(attrs, :trace_basis),
      status: "proposed",
      history: [%{status: "proposed", at: now, note: nil}],
      effect: nil,
      readback: nil,
      note: nil,
      opened_at: now,
      closed_at: nil
    }
  end

  @spec transition(map(), String.t(), String.t() | nil, String.t(), map()) :: map()
  def transition(change, status, note, now, patch \\ %{}) when status in @statuses do
    change
    |> Map.merge(patch)
    |> Map.put(:status, status)
    |> Map.update(:history, [], &(&1 ++ [%{status: status, at: now, note: note}]))
    |> then(fn c ->
      if status in @terminal and is_nil(c.closed_at), do: %{c | closed_at: now}, else: c
    end)
  end

  def annotate(change, note, now),
    do: Map.update(change, :history, [], &(&1 ++ [%{status: change.status, at: now, note: note}]))

  def noted?(%{history: h}, note) when is_list(h),
    do: Enum.any?(h, &(&1[:note] == note or &1["note"] == note))

  def noted?(_, _), do: false

  def reached_at(%{history: h}, status) when is_list(h) do
    Enum.find_value(h, fn e -> if (e[:status] || e["status"]) == status, do: e[:at] || e["at"] end)
  end

  def reached_at(_, _), do: nil

  def clip_product(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), clip(v)} end)
  def clip_product(_), do: %{}

  defp clip(v) when is_binary(v) do
    if String.length(v) > @clip,
      do: String.slice(v, 0, @clip) <> "…[cut at #{@clip} characters]",
      else: v
  end

  defp clip(%{} = m), do: clip_product(m)
  defp clip(l) when is_list(l), do: Enum.map(l, &clip/1)
  defp clip(v), do: v

  def fingerprint(product) when is_map(product) do
    product
    |> canonical()
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  rescue
    _ -> nil
  end

  def fingerprint(_), do: nil

  defp canonical(%{} = m),
    do: m |> Enum.map(fn {k, v} -> [to_string(k), canonical(v)] end) |> Enum.sort()

  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v) when is_atom(v) and not is_nil(v) and not is_boolean(v), do: to_string(v)
  defp canonical(v), do: v

  def to_payload(change) when is_map(change) do
    change
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Crane.JsonSafe.sanitize()
  end

  def from_payload(p) when is_map(p) do
    get = fn k -> Map.get(p, k) || Map.get(p, to_string(k)) end

    %{
      id: get.(:id),
      door: get.(:door),
      origin: get.(:origin),
      by: get.(:by),
      job_id: get.(:job_id),
      channel: get.(:channel),
      trace: get.(:trace),
      workshop: get.(:workshop),
      session: get.(:session),
      product: get.(:product) || %{},
      fingerprint: get.(:fingerprint),
      artefact: atom_map(get.(:artefact)),
      decision: decision(get.(:decision)),
      signers: get.(:signers) || [],
      electorate: get.(:electorate),
      adversarial_seat: get.(:adversarial_seat),
      expected_sha: get.(:expected_sha),
      trace_basis: get.(:trace_basis),
      status: get.(:status),
      history: Enum.map(get.(:history) || [], &atom_map/1),
      effect: get.(:effect),
      readback: atom_map(get.(:readback)),
      note: get.(:note),
      opened_at: get.(:opened_at),
      closed_at: get.(:closed_at)
    }
  end

  def apply_patch(change, patch) when is_map(patch) do
    Enum.reduce(patch, change, fn {k, v}, acc ->
      key = if is_atom(k), do: k, else: known_key(k)

      case key do
        nil -> acc
        :decision -> Map.put(acc, :decision, decision(v))
        k when k in [:artefact, :readback] -> Map.put(acc, k, atom_map(v))
        k -> Map.put(acc, k, v)
      end
    end)
  end

  def apply_patch(change, _), do: change

  @known ~w(artefact decision effect readback note closed_at electorate signers)a
  defp known_key(k) when is_binary(k), do: Enum.find(@known, &(Atom.to_string(&1) == k))
  defp known_key(_), do: nil

  defp decision(nil), do: nil

  defp decision(%{} = d) do
    kind = Map.get(d, :kind) || Map.get(d, "kind")
    id = Map.get(d, :id) || Map.get(d, "id")

    kind =
      if is_binary(kind),
        do: Enum.find([:pipeline, :proposal, :record], &(Atom.to_string(&1) == kind)),
        else: kind

    %{kind: kind, id: id}
  end

  defp decision(_), do: nil

  defp atom_map(nil), do: nil

  defp atom_map(%{} = m) do
    Map.new(m, fn
      {k, v} when is_binary(k) -> {atom_key(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp atom_map(other), do: other

  @atom_keys ~w(ref sha256 spec due_at result status at note)
  defp atom_key(k) when k in @atom_keys, do: String.to_existing_atom(k)
  defp atom_key(k), do: k

  defp to_s(nil), do: nil
  defp to_s(v) when is_atom(v), do: Atom.to_string(v)
  defp to_s(v) when is_binary(v), do: v
  defp to_s(v), do: to_string(v)
end
