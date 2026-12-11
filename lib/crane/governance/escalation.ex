# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Escalation do
  @moduledoc """
  Turns a governance Decision that needs a human settlement into an item on the address board.
  post/2 creates the item unless a non-terminal pending item already carries the same
  source_id, in which case it returns that item's id, so repeated proposals of the same
  decision do not create duplicates. Errors and raised exceptions are returned as {:error,
  reason} rather than propagated.
  - owner/0: the principal the escalation is addressed to.
  - item_attrs/1: builds the item attributes, including title, high priority, context, next
    step, and tags.
  - source_id/1: derives a stable identifier from the proposer, decision type, and encoded
    subject.
  Subject text comes from the reason, summary, or why field when present, otherwise from a
  sorted list of plain field values.
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.Governance.Decision

  def owner, do: Crane.Principals.responsible()

  @spec post(Decision.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def post(%Decision{} = decision, opts \\ []) do
    pending_fn = Keyword.get(opts, :pending_fn, &AddressBoard.all_pending/0)
    create_fn = Keyword.get(opts, :create_fn, &AddressBoard.create/1)
    attrs = item_attrs(decision)

    case existing(pending_fn.(), attrs["source_id"]) do
      %{"id" => id} ->
        {:ok, id}

      nil ->
        case create_fn.(attrs) do
          {:ok, %{"id" => id}} -> {:ok, id}
          {:error, reason} -> {:error, reason}
          other -> {:error, {:unexpected, other}}
        end
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    kind, reason -> {:error, {kind, inspect(reason, limit: 8)}}
  end

  @spec item_attrs(Decision.t()) :: map()
  def item_attrs(%Decision{} = d) do
    summary = summarize(d.subject)

    %{
      "title" => "[escalation] #{d.proposed_by}: #{type_label(d.type)} — #{summary}",
      "role" => "user",
      "addressee" => owner(),
      "kind" => "escalation",
      "from" => d.proposed_by,
      "channel" => "crane",
      "status" => "pending",
      "priority" => "high",
      "source_id" => source_id(d),
      "decision_id" => d.id,
      "decision_type" => to_string(d.type),
      "context" =>
        "#{d.proposed_by} proposed a :#{d.type} governance decision (#{d.id}) at " <>
          "#{d.proposed_at && DateTime.to_iso8601(d.proposed_at)}. No vote inside crane settles it, " <>
          "so it is yours. Subject: " <> encode(d.subject),
      "next_step" =>
        "Decide it and close this item with decide_task (the resolution is the decision's outcome; " <>
          "#{d.id} on governance:ledger records the proposal).",
      "tags" => ["crane", "governance", "escalation", proposer_tag(d.proposed_by)]
    }
  end

  @spec source_id(Decision.t()) :: String.t()
  def source_id(%Decision{type: type, proposed_by: by, subject: subject}) do
    hash =
      :crypto.hash(:sha256, "#{by}\n#{type}\n#{encode(subject)}")
      |> Base.encode16(case: :lower)
      |> String.slice(0, 16)

    "governance-decision:" <> hash
  end

  defp existing(pending, source_id) do
    Enum.find(pending, fn item ->
      item["source_id"] == source_id and
        not AddressBoard.terminal_status?(item["status"] || "pending")
    end)
  end

  defp summarize(subject) when is_binary(subject), do: subject

  defp summarize(subject) when is_map(subject) do
    get = fn k -> Map.get(subject, k) || Map.get(subject, to_string(k)) end

    case Enum.find_value([:reason, :summary, :why], get) do
      text when is_binary(text) ->
        text

      _ ->
        subject
        |> Enum.flat_map(fn {k, v} -> plain(v) |> List.wrap() |> Enum.map(&"#{k}: #{&1}") end)
        |> Enum.sort()
        |> case do
          [] -> subject |> Map.keys() |> Enum.map_join(", ", &to_string/1)
          fields -> Enum.join(fields, "; ")
        end
    end
  end

  defp summarize(subject), do: inspect(subject)

  defp plain(v) when is_binary(v) or is_number(v) or (is_atom(v) and not is_nil(v)),
    do: to_string(v)

  defp plain(v) when is_list(v) do
    if v != [] and
         Enum.all?(
           v,
           &((is_binary(&1) and not String.contains?(&1, " ")) or is_atom(&1) or is_number(&1))
         ),
       do: Enum.map_join(v, ", ", &to_string/1),
       else: nil
  end

  defp plain(_), do: nil

  defp type_label(type), do: type |> to_string() |> String.replace("_", " ")

  defp proposer_tag(by) when is_binary(by), do: by |> String.split(":") |> hd()
  defp proposer_tag(_), do: "unknown"

  defp encode(subject) do
    case Jason.encode(subject) do
      {:ok, json} -> json
      _ -> inspect(subject, limit: :infinity, printable_limit: :infinity)
    end
  end
end
