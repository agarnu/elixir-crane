# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Introspect do
  @moduledoc """
  Exposes crane's own live runtime state as a read-only tool named introspect. A caller can
  list the inspectable subjects, read one subject by name, or read all of them at once. Each
  read is dispatched through Crane.Introspection to the subject's declared zero-arity reader,
  and the tool arms nothing, spends nothing, and mutates nothing. A registered subject whose
  process is not answering is reported as unavailable rather than failing the call, and an
  unknown name returns a schema error that lists the valid names.
  - subject: a subject name, "*" (the default) to list subjects with summaries, or "all" to
    read every subject
  - describe/0: the tool's name, capabilities, and parameter schema
  - manifest/0: declares the runtime_state_read reach and the read-only note
  """
  @behaviour Crane.Tool

  alias Crane.Introspection

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:runtime_state_read],
      note:
        "read-only: dispatches to each subject's declared zero-arity read through Crane.Introspection. " <>
          "Arms nothing, spends nothing, mutates nothing; Crane.Introspection.Audit.reach_gaps/0 holds " <>
          "that property for every subject in the suite"
    )
  end

  @impl true
  def describe do
    %{
      name: "introspect",
      capabilities:
        ["runtime-state", "self-inspection", "breaker-status", "budget-remaining"] ++
          Introspection.names(),
      description:
        "Read crane's OWN live runtime state: is a breaker armed, how much budget or how many calls " <>
          "remain, what a guard holds, what a registry contains. Measured now — use instead of estimating.",
      params: [
        %{
          name: "subject",
          type: "string",
          required: false,
          default: "*",
          description:
            "a subject name (e.g. \"vendor_budget\"); \"*\" lists all subjects, \"all\" reads every one"
        }
      ]
    }
  end

  @impl true
  def execute(params) do
    case params |> Map.get("subject", params[:subject]) |> normalise() do
      "*" -> {:ok, catalogue()}
      "all" -> {:ok, %{subjects: Introspection.read_all()}}
      name -> read(name)
    end
  end

  defp normalise(nil), do: "*"
  defp normalise(""), do: "*"
  defp normalise(name) when is_binary(name), do: name |> String.trim() |> String.downcase()
  defp normalise(other), do: to_string(other)

  defp catalogue do
    %{
      subjects: Enum.map(Introspection.subjects(), &Map.take(&1, [:name, :summary])),
      hint:
        "call introspect again with subject:\"<name>\" for that subject's live state, or subject:\"all\" for every one"
    }
  end

  defp read(name) do
    case Introspection.read(name) do
      {:ok, result} ->
        {:ok, result}

      {:error, :unknown_subject} ->
        {:error, :schema,
         "no introspectable subject named #{inspect(name)}. Inspectable subjects: " <>
           Enum.join(Introspection.names(), ", ") <>
           ". Call with subject:\"*\" for what each one is."}

      {:error, {:unavailable, reason}} ->
        {:ok,
         %{
           name: name,
           unavailable: inspect(reason),
           note: "the subject is registered but its process is not answering"
         }}
    end
  end
end
