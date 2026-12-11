# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ConnectionsTool do
  @moduledoc """
  Lets an actor manage its standing connections: negotiated contracts with other actors, each
  naming one function and scope for routing work. The tool is locked to internal actors
  because its actions rewrite the acting actor's own connections frontmatter. The acting actor
  is resolved from the job context injected by the tool runner, and each request is checked
  against neighborhood bonds, the target's declared capabilities, delegation cycle rules and
  ossified status before anything is recorded. Failures are returned as schema, execution or
  unattributable errors with a plain explanation.
  - list: shows outgoing and incoming connections and pending proposals in both directions
  - propose: offers a new arc to a neighbor, with an optional note capped at 500 characters
  - accept / decline: answers a proposal addressed to the acting actor
  - withdraw: retracts a proposal the acting actor made
  """

  @behaviour Crane.Tool

  alias Crane.Connections
  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS

  @actions ~w(list propose accept decline withdraw)
  @bond_hint "3+ recent recorded interactions (a neighborhood bond)"

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:soul_mutation, :registry_read],
      note:
        "the whole tool is :locked: propose/accept/decline/withdraw rewrite the actor's own " <>
          "connections: frontmatter (:soul_mutation), and list is kept in the same manifest " <>
          "rather than split into a lower-tier lock — an internal-actor-only surface, no " <>
          "gated channel has a sanctioned use for either half"
    )
  end

  @impl true
  def describe do
    %{
      name: "connections",
      capabilities: ["standing-connections", "contract-formation", "peer-agreements"],
      description:
        "Your standing connections: durable, negotiated contracts with other actors, " <>
          "each an agreed way one problem gets done between you (an arc " <>
          "from --function/scope--> to). action 'list' (default) shows your outgoing " <>
          "and incoming connections and the proposals pending on either side. " <>
          "'propose' offers a new arc to a neighbor (requires: you have really " <>
          "worked together — 3+ recent interactions); 'accept' / 'decline' answer a " <>
          "proposal made TO you; 'withdraw' takes back one you made. Established " <>
          "connections are consulted FIRST when routing work (before neighborhood " <>
          "and directory), so accepting one is a real commitment. Functions: " <>
          Enum.join(Connections.function_types(), ", ") <>
          ". Scope must be one of the target's declared capabilities.",
      params: [
        %{
          name: "action",
          type: "string",
          required: false,
          description: "one of: #{Enum.join(@actions, ", ")} (default 'list')",
          default: "list"
        },
        %{
          name: "to",
          type: "string",
          required: false,
          description: "target actor id (for propose/withdraw)",
          default: nil
        },
        %{
          name: "from",
          type: "string",
          required: false,
          description: "proposing actor id (for accept/decline of a proposal made to you)",
          default: nil
        },
        %{
          name: "function",
          type: "string",
          required: false,
          description: "arc function: #{Enum.join(Connections.function_types(), ", ")}",
          default: nil
        },
        %{
          name: "scope",
          type: "string",
          required: false,
          description:
            "the problem this arc standardizes, in capability vocabulary " <>
              "(e.g. 'fact-check') — must be a capability the obliged actor declares",
          default: nil
        },
        %{
          name: "note",
          type: "string",
          required: false,
          description: "optional short rationale recorded with a proposal",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    action = Map.get(params, "action") || "list"

    with {:ok, actor} <- acting_actor(params) do
      case action do
        "list" ->
          list(actor)

        "propose" ->
          propose(actor, params)

        "accept" ->
          answer(actor, params, :accept)

        "decline" ->
          answer(actor, params, :decline)

        "withdraw" ->
          withdraw(actor, params)

        other ->
          {:error, :schema,
           "unknown action '#{other}' — use one of: #{Enum.join(@actions, ", ")}"}
      end
    end
  end

  def execute(_), do: {:error, :schema, "params must be a map"}

  defp list(actor) do
    pending = EDS.list_connection_proposals()

    {:ok,
     %{
       actor: actor,
       outgoing: render_decoded(EDS.connections(actor)),
       incoming: render_decoded(EDS.connections_to(actor)),
       proposals_awaiting_my_answer:
         render_proposals(pending, fn {{_f, to, _fn, _s}, _m} -> to == actor end),
       my_pending_proposals:
         render_proposals(pending, fn {{from, _t, _fn, _s}, _m} -> from == actor end),
       functions: Connections.function_types(),
       hint:
         "Established connections route work before neighborhood and directory. " <>
           "Answer proposals_awaiting_my_answer with action 'accept' or 'decline'."
     }}
  end

  defp render_decoded(decoded) when is_map(decoded) do
    decoded
    |> Enum.flat_map(fn {peer, arcs} ->
      Enum.map(arcs, fn {function, scope} ->
        %{peer: peer, function: function, scope: scope}
      end)
    end)
    |> Enum.sort_by(&{&1.peer, &1.function, &1.scope})
  end

  defp render_proposals(pending, filter) do
    pending
    |> Enum.filter(filter)
    |> Enum.map(fn {{from, to, function, scope}, meta} ->
      %{
        from: from,
        to: to,
        function: function,
        scope: scope,
        note: (is_map(meta) && Map.get(meta, "note")) || nil
      }
    end)
    |> Enum.sort_by(&{&1.from, &1.to, &1.function, &1.scope})
  end

  defp propose(actor, params) do
    with {:ok, to} <- required(params, "to"),
         {:ok, function} <- required(params, "function"),
         {:ok, scope} <- required(params, "scope"),
         :ok <- not_self(actor, to) do
      meta =
        case Map.get(params, "note") do
          note when is_binary(note) and note != "" -> %{"note" => String.slice(note, 0, 500)}
          _ -> %{}
        end

      case EDS.propose_connection(actor, to, function, scope, meta) do
        :ok ->
          {:ok,
           %{
             proposed: true,
             from: actor,
             to: to,
             function: function,
             scope: scope,
             status: "pending — waits for #{to} to accept; nothing is established yet"
           }}

        {:ok, :implied_consent_ossified} ->
          {:ok,
           %{
             proposed: true,
             established: true,
             from: actor,
             to: to,
             function: function,
             scope: scope,
             status:
               "established immediately — a consult arc into an ossified " <>
                 "(retired, preserved-readable) actor needs no handshake"
           }}

        {:error, reason} ->
          {:error, :execution, explain(reason, actor, to, function, scope)}
      end
    end
  end

  defp answer(actor, params, verb) do
    with {:ok, from} <- required(params, "from"),
         {:ok, function} <- required(params, "function"),
         {:ok, scope} <- required(params, "scope") do
      result =
        case verb do
          :accept -> EDS.accept_connection(from, actor, function, scope, actor)
          :decline -> EDS.decline_connection(from, actor, function, scope, actor)
        end

      case result do
        :ok when verb == :accept ->
          {:ok,
           %{
             accepted: true,
             from: from,
             to: actor,
             function: function,
             scope: scope,
             status:
               "established — this arc now routes '#{scope}' work ahead of " <>
                 "neighborhood and directory lookup"
           }}

        :ok ->
          {:ok, %{declined: true, from: from, to: actor, function: function, scope: scope}}

        {:error, reason} ->
          {:error, :execution, explain(reason, from, actor, function, scope)}
      end
    end
  end

  defp withdraw(actor, params) do
    with {:ok, to} <- required(params, "to"),
         {:ok, function} <- required(params, "function"),
         {:ok, scope} <- required(params, "scope") do
      case EDS.withdraw_connection(actor, to, function, scope, actor) do
        :ok ->
          {:ok, %{withdrawn: true, from: actor, to: to, function: function, scope: scope}}

        {:error, reason} ->
          {:error, :execution, explain(reason, actor, to, function, scope)}
      end
    end
  end

  defp explain(:not_neighbors, from, to, _f, _s) do
    "#{from} and #{to} are not neighbors. A connection is a PROMOTION of an " <>
      "existing working relationship: it needs #{@bond_hint} first. Work with " <>
      "them (delegate/evaluate) and the bond forms on its own; proposing again " <>
      "now will fail identically."
  end

  defp explain({:scope_not_capability, scope}, _from, to, _f, _s) do
    "scope '#{scope}' is not among #{to}'s declared capabilities. The scope names " <>
      "the problem the TARGET answers for — call find_capability with '#{to}' to " <>
      "read its capabilities and pick one of those."
  end

  defp explain(:bad_scope, _from, _to, _f, s) do
    "scope '#{s}' is malformed — use the capability vocabulary: lowercase words " <>
      "joined by '-' or '_', e.g. 'fact-check'."
  end

  defp explain(:bad_function, _from, _to, f, _s) do
    "function '#{f}' is not in the vocabulary: #{Enum.join(Connections.function_types(), ", ")}."
  end

  defp explain(:would_cycle, from, to, _f, scope) do
    "refused: a delegate arc #{from} -> #{to} scoped '#{scope}' would close a " <>
      "delegation cycle within that scope — decomposition that never terminates. " <>
      "This protects you both; do not re-propose it."
  end

  defp explain(:already_connected, from, to, f, s) do
    "the arc #{from} --#{f}/#{s}--> #{to} is already established. Nothing to do."
  end

  defp explain(:already_proposed, from, to, f, s) do
    "the proposal #{from} --#{f}/#{s}--> #{to} is already pending. Wait for the " <>
      "answer; proposing again changes nothing."
  end

  defp explain(:no_such_proposal, from, to, f, s) do
    "no pending proposal #{from} --#{f}/#{s}--> #{to}. Use action 'list' to see " <>
      "the proposals that actually exist."
  end

  defp explain(:obliging_ossified_target, _from, to, f, _s) do
    "#{to} is ossified (retired): an obliging '#{f}' arc into it would register a " <>
      "contract the system refuses to honour. Only 'consult' reaches a retiree."
  end

  defp explain(:ossified_source, from, _to, _f, _s) do
    "#{from} is ossified (retired) and acquires no new outgoing obligations."
  end

  defp explain({:unknown_actor, id}, _from, _to, _f, _s) do
    "actor '#{id}' is not in the directory" <>
      Crane.Naming.Actors.hint(to_string(id), prefix_length: 40)
  end

  defp explain(:not_the_target, _from, to, _f, _s) do
    "only #{to} (or its resolved tutor) may accept or decline this proposal — " <>
      "you are not its addressee."
  end

  defp explain(:not_the_proposer, from, _to, _f, _s) do
    "only #{from} (or its resolved tutor) may withdraw this proposal — " <>
      "you did not make it."
  end

  defp explain({:write_failed, reason}, _from, _to, _f, _s) do
    "the connection could not be saved (#{inspect(reason)}) — a system fault, not a " <>
      "problem with this request. Nothing was established; retry once the fault clears."
  end

  defp explain(other, _from, _to, _f, _s), do: "refused: #{inspect(other)}"

  defp required(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, :schema, "missing required param '#{key}' for this action"}
    end
  end

  defp not_self(actor, actor), do: {:error, :schema, "cannot propose a connection to yourself"}
  defp not_self(_actor, _to), do: :ok

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" -> {:ok, actor}
      _ -> {:error, :unattributable, "cannot resolve the acting actor from this job's context"}
    end
  end

  defp acting_actor(_),
    do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_actor_id(job_id) do
    ContextBuffer.get_job_meta(job_id)[:actor_id]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
