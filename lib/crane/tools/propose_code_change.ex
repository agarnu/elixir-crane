# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ProposeCodeChange do
  @moduledoc """
  Tool entry point for agents to file, withdraw, and inspect proposals to change crane's own
  source code. It validates the requesting job's actor identity, passes the proposal to the
  governance layer, and formats the result for the caller. The module applies no code and has
  no ratification parameter. Ratification happens through the governance vote and the
  operator. Gate and rung results are reported as recorded, not enforced here.
  - propose: files a change with title, rationale, files, build_id, and need, then opens a
    ratification petition.
  - withdraw: withdraws a proposal by id on behalf of the requesting actor.
  - status: returns a proposal summary with gates and rung lines.
  - list: returns all proposals.
  """
  @behaviour Crane.Tool

  alias Crane.{ContextBuffer}
  alias Crane.Governance.CodeProposal

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:code_change_proposal, :governance_petition, :eventlog_append],
      key: ["action"],
      note:
        "files/petitions/withdraws/reads proposals; cannot ratify (no `by` param exists) and nothing here applies code"
    )
  end

  @impl true
  def describe do
    %{
      name: "propose_code_change",
      capabilities: ["code-change-proposal", "self-modification-proposal"],
      description:
        "Propose a change to crane's own source (lib/, priv/, config/, test/, tools/, deploy/, docs/, the " <>
          "Containerfile; security and governance modules included). 'propose' files it and opens the " <>
          "ratification vote (strong majority; the operator ratifies). Nothing is applied here: a ratified " <>
          "proposal is built into the next image. Change an existing file with edits (old → new, exact and " <>
          "unique), not the whole file. Name the tracked item it answers in need. Actions: propose, withdraw, status, list.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "propose | withdraw | status | list",
          default: nil
        },
        %{
          name: "title",
          type: "string",
          required: false,
          description: "propose: one line",
          default: nil
        },
        %{
          name: "rationale",
          type: "string",
          required: false,
          description: "propose: why, what it changes, what it must not break (≥20 chars)",
          default: nil
        },
        %{
          name: "files",
          type: "array",
          required: false,
          description:
            "propose: [{path, edits: [{old: '<exact, unique existing text>', new: '<replacement>'}]} (existing file) | {path, content: '<FULL new file text>'} (new file or rewrite) | {path, delete: true}], ≤20 files, ≤512KB",
          default: []
        },
        %{
          name: "id",
          type: "string",
          required: false,
          description: "withdraw/status: the proposal id (cp-…)",
          default: nil
        },
        %{
          name: "build_id",
          type: "string",
          required: false,
          description:
            "propose: the code_build record (cb-…) of these exact files — the evidence",
          default: nil
        },
        %{
          name: "need",
          type: "string",
          required: false,
          description:
            "propose: the tracked item this change answers (job id, board item, topic id, trace id or evolution change id)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "propose"} = params) do
    case identity(params) do
      {nil, _} ->
        {:error, :schema,
         "propose_code_change denied: this job carries no attributable actor identity"}

      {proposer, channel} ->
        attrs =
          Map.take(params, [
            "title",
            "rationale",
            "files",
            "build_id",
            "need",
            "declares",
            "replay"
          ])

        case CodeProposal.propose(proposer, attrs,
               channel: channel,
               job_id: Map.get(params, "__job_id__")
             ) do
          {:ok, p} ->
            {:ok,
             CodeProposal.summary(p)
             |> Map.put(
               "next",
               "the ratification vote is open (petition #{inspect(p["petition"])}); governance_board shows it. " <>
                 "A passed vote still needs the operator's ratification, and a ratified proposal is applied by rebuild — " <>
                 "nothing changes in this running system."
             )
             |> Map.put("gates_line", gates_line(p["gates"]))
             |> Map.put("rung_line", rung_line(p))}

          {:error, reason} ->
            {:error, :schema, "propose_code_change refused: #{inspect(reason)}"}
        end
    end
  end

  def execute(%{"action" => "withdraw", "id" => id} = params) when is_binary(id) do
    case identity(params) do
      {nil, _} ->
        {:error, :schema, "no attributable actor identity"}

      {by, _} ->
        case CodeProposal.withdraw(id, by) do
          {:ok, p} -> {:ok, CodeProposal.summary(p)}
          {:error, reason} -> {:error, :schema, "withdraw refused: #{inspect(reason)}"}
        end
    end
  end

  def execute(%{"action" => "status", "id" => id}) when is_binary(id) do
    case CodeProposal.fetch(id) do
      {:ok, p} ->
        {:ok,
         p
         |> CodeProposal.summary()
         |> Map.put("gates_line", gates_line(p["gates"]))
         |> Map.put("rung_line", rung_line(p))}

      {:error, :not_found} ->
        {:error, :schema, "no proposal #{inspect(id)}"}
    end
  end

  def execute(%{"action" => "list"}), do: {:ok, %{proposals: CodeProposal.list()}}

  def execute(%{"action" => other}),
    do:
      {:error, :schema,
       "unknown action #{inspect(other)}; use propose | withdraw | status | list"}

  def execute(_), do: {:error, :schema, "'action' is required"}
  @doc false
  def gates_line(%{"gates" => gates}) when is_map(gates) do
    "gates (recorded, refuse nothing): " <>
      Enum.map_join(Crane.Code.Gates.names(), "; ", fn name ->
        case gates[name] do
          %{"state" => "unmet", "evidence" => e} -> "#{name} unmet — #{e}"
          %{"state" => st} -> "#{name} #{st}"
          _ -> "#{name} not computed"
        end
      end)
  end

  def gates_line(%{"error" => e}), do: "gates: not computed (#{e})"
  def gates_line(_), do: "gates: not computed"
  @doc false
  def rung_line(%{"rung" => rung, "rung_why" => why} = p) when is_binary(rung) do
    unmet = p["rung_unmet"] || []

    "rung #{rung} (recorded; who ratifies it: #{authority_phrase(p["rung_authority"])}): #{Enum.join(why || [], " ")}" <>
      if(p["rung_gates_met"] == true,
        do: " Its required gates are all met.",
        else: " Required gates not met: #{Enum.join(unmet, ", ")}."
      )
  end

  def rung_line(_), do: "rung: not placed"

  defp authority_phrase(a) when a in ["self_ratified", "self_applied"],
    do:
      "the ladder, when every required gate is met, the vote passed and the judge assented; else the operator"

  defp authority_phrase(_), do: "the operator (the rung is mentored)"

  defp identity(params) do
    case Map.get(params, "__job_id__") do
      job_id when is_binary(job_id) ->
        case ContextBuffer.get_job_meta(job_id) do
          %{actor_id: a} = meta when is_binary(a) -> {a, Map.get(meta, :channel)}
          %{} = meta -> {nil, Map.get(meta, :channel)}
          _ -> {nil, nil}
        end

      _ ->
        {nil, nil}
    end
  catch
    :exit, _ -> {nil, nil}
  end
end
