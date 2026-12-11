# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Doors.Role do
  @moduledoc """
  Evolution door for the role kind. It lets an actor propose its own role document, either its
  standing document or a named note. Validation rejects writes aimed at another actor, empty
  or oversized bodies, invalid document names, and shared-library names. No decision is
  needed: opening the door records a content hash, enacting writes the document only if the
  stored body still matches that hash, and verifying reads it back and compares hashes.
  - validate/2 checks the target, body length, and document name, and normalises the product.
  - open/2 records the artefact reference and hash without a decision.
  - enact/1 writes the document, or reports it unchanged.
  - verify/2 confirms the stored document matches the proposed hash.
  """
  @behaviour Crane.Evolution.Door

  alias Crane.{ActorRole, ExpertiseDirectoryServer}

  @fields ~s({"door": "role", "body": "<the text of your role notes>", "name": "role", ) <>
            ~s("purpose": "what I do first when a long file arrives"})

  @impl true
  def kind, do: "role"

  def example, do: @fields

  @impl true
  def validate(product, ctx) do
    by = ctx.by
    name = blank_to(product["name"], ActorRole.standing_name())
    target = product["actor_id"] || product["target"]
    body = product["body"]
    max = min(ActorRole.max_chars(), Crane.Evolution.Change.clip_limit())

    cond do
      is_binary(target) and target != "" and target != by ->
        {:error, :schema,
         "the role door writes only YOUR own role documents (#{by}); another actor's role notes are written with " <>
           "role_doc by its tutor or the soul-arbiter seat, and an agentic actor writes its own."}

      not is_binary(body) or String.trim(body) == "" ->
        {:error, :schema,
         "body is required: the text of the role document. A full role product: " <> @fields}

      String.length(String.trim(body)) > max ->
        {:error, :schema,
         "body is #{String.length(String.trim(body))} characters; a role document is at most #{max}. Nothing was cut — shorten it."}

      not ActorRole.valid_name?(name) ->
        {:error, :schema,
         "name #{inspect(name)} is not a document name: a bare file stem (A-Z a-z 0-9 . _ -). Omit it for your standing 'role'."}

      ActorRole.shared_name?(name) ->
        {:error, :schema,
         "#{inspect(name)} is a shared-library role; choose another name, or omit name for your standing 'role'."}

      true ->
        purpose = if is_binary(product["purpose"]), do: String.trim(product["purpose"]), else: nil
        {:ok, %{"name" => name, "body" => String.trim(body), "purpose" => purpose}}
    end
  end

  @doc false
  def dry_run(p, ctx),
    do:
      "would write #{ctx.by}'s role document #{p["name"]} at once (no decision: it is the actor's own)"

  @impl true
  def open(p, ctx) do
    {:ok,
     %{
       decision: nil,
       artefact: %{ref: "role:#{ctx.by}/#{p["name"]}", sha256: sha(p["body"])},
       note:
         "Your role document #{p["name"]} is yours to write: no decision is needed, and the runtime writes it now. " <>
           served_line(p["name"]) <> " evolve action=status shows it."
     }}
  end

  defp served_line(name) do
    if name == ActorRole.standing_name(),
      do:
        "It is your standing document: it is shown to you at the start of every job from now on, and replaces the one before it.",
      else:
        "It is a NAMED note: you read it when you ask for it (role_doc action=read name=#{name}). Only your standing " <>
          "document (name \"#{ActorRole.standing_name()}\") is shown to you on every job; propose it under that name if it should be."
  end

  @impl true
  def status(_change), do: :passed

  @impl true
  def enact(%{by: by, product: p, artefact: %{sha256: sha}}) do
    root = ExpertiseDirectoryServer.actors_root()

    case ActorRole.resolve(root, by, p["name"]) do
      {:ok, %{source: :actor, body: body}} when is_binary(body) ->
        cond do
          sha(String.trim(body)) == sha -> {:ok, %{"written" => false, "unchanged" => true}}
          sha(p["body"]) != sha -> {:error, :body_in_record_differs_from_the_proposal}
          true -> write(root, by, p)
        end

      _ ->
        if sha(p["body"]) == sha,
          do: write(root, by, p),
          else: {:error, :body_in_record_differs_from_the_proposal}
    end
  end

  defp write(root, by, p) do
    case ActorRole.write(root, by, p["name"], %{
           body: p["body"],
           purpose: p["purpose"],
           by: by,
           door: :self
         }) do
      {:ok, w} ->
        {:ok, %{"written" => true, "path" => w.path, "sha" => w.sha, "replaced" => w.replaced?}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def verify(%{by: by, product: p, artefact: %{sha256: sha}}, _effect) do
    case ActorRole.resolve(ExpertiseDirectoryServer.actors_root(), by, p["name"]) do
      {:ok, %{source: :actor, body: body}} ->
        if sha(String.trim(body)) == sha, do: :ok, else: {:error, :role_document_differs}

      other ->
        {:error, {:role_document_not_found, other}}
    end
  end

  @impl true
  def readback(_change), do: nil

  defp sha(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  defp blank_to(v, default) when v in [nil, ""], do: default
  defp blank_to(v, _default), do: v
end
