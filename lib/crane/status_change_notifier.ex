# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.StatusChangeNotifier do
  @moduledoc """
  Records status-change notices for actors as pending items on the address board. Each notice
  gets a source id derived from a SHA-256 hash of the actor, change type, and fact, so a
  notice already pending for the same combination is reported as a duplicate instead of being
  created again. Items are addressed to the actor, tagged with the change type, and carry the
  fact and reason as context. Board failures are logged and returned as errors.
  - notify/5: create one notice for one actor, returning the item id, :duplicate, or an error.
  - notify_all/5: deliver to each distinct non-blank actor and return delivered, duplicate,
    and failed counts.
  - source_id/3: compute the deduplication key used to look up pending items.
  """

  require Logger

  alias Crane.AddressBoard

  @spec notify(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t() | :duplicate} | {:error, term()}
  def notify(actor_id, change_type, fact, reason, opts \\ [])

  def notify(actor_id, change_type, fact, reason, opts)
      when is_binary(actor_id) and is_binary(change_type) and is_binary(fact) and
             is_binary(reason) do
    if Enum.any?([actor_id, change_type, fact], &(String.trim(&1) == "")) do
      {:error, :empty_fields}
    else
      source_id = source_id(actor_id, change_type, fact)

      case find_pending_duplicate(source_id) do
        %{"id" => _existing} ->
          {:ok, :duplicate}

        nil ->
          create_item(actor_id, change_type, fact, reason, source_id, opts)
      end
    end
  end

  def notify(_, _, _, _, _), do: {:error, :bad_args}

  @spec notify_all([String.t()], String.t(), String.t(), String.t(), keyword()) ::
          {:ok,
           %{
             delivered: non_neg_integer(),
             duplicate: non_neg_integer(),
             failed: non_neg_integer()
           }}
  def notify_all(actor_ids, change_type, fact, reason, opts \\ []) when is_list(actor_ids) do
    counts =
      actor_ids
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> Enum.uniq()
      |> Enum.reduce(%{delivered: 0, duplicate: 0, failed: 0}, fn actor, acc ->
        case notify(actor, change_type, fact, reason, opts) do
          {:ok, :duplicate} -> Map.update!(acc, :duplicate, &(&1 + 1))
          {:ok, _id} -> Map.update!(acc, :delivered, &(&1 + 1))
          {:error, _} -> Map.update!(acc, :failed, &(&1 + 1))
        end
      end)

    if counts.failed > 0 do
      Logger.warning(
        "[status_change] #{counts.failed} of #{length(actor_ids)} '#{change_type}' " <>
          "notifications failed to deliver (#{counts.delivered} delivered)"
      )
    end

    {:ok, counts}
  end

  @spec source_id(String.t(), String.t(), String.t()) :: String.t()
  def source_id(actor_id, change_type, fact) do
    hash =
      :crypto.hash(:sha256, actor_id <> "\n" <> change_type <> "\n" <> fact)
      |> Base.encode16(case: :lower)
      |> String.slice(0, 16)

    "status-change:#{hash}"
  end

  defp create_item(actor_id, change_type, fact, reason, source_id, opts) do
    attrs = %{
      "title" => "[status] #{fact}",
      "role" => if(actor_id in ["user", "operator", "engineer"], do: "user", else: "actor"),
      "channel" => "crane",
      "status" => "pending",
      "priority" => "normal",
      "addressee" => actor_id,
      "kind" => "fyi",
      "from" => Keyword.get(opts, :source, "system:status_change"),
      "source_id" => source_id,
      "context" => "#{fact} Reason: #{reason}",
      "next_step" => Keyword.get(opts, :next_step),
      "tags" => ["crane", "status-change", change_type]
    }

    case AddressBoard.create(attrs) do
      {:ok, item} ->
        {:ok, item["id"]}

      {:error, why} ->
        Logger.warning(
          "[status_change] board create failed for '#{actor_id}' " <>
            "(#{change_type}): #{inspect(why)}"
        )

        {:error, why}
    end
  rescue
    e ->
      Logger.warning("[status_change] board unavailable: #{Exception.message(e)}")
      {:error, :board_unavailable}
  catch
    :exit, _ ->
      Logger.warning("[status_change] board unavailable (exit)")
      {:error, :board_unavailable}
  end

  defp find_pending_duplicate(source_id) do
    AddressBoard.all_pending()
    |> Enum.find(&(Map.get(&1, "source_id") == source_id))
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
