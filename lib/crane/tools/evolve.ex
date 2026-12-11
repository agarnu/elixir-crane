# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Evolve do
  @moduledoc """
  Exposes the evolve tool, through which a job proposes a durable change or closes a trace
  with no change. It takes the acting actor from the calling job's metadata, checks the
  request, and hands a typed product to the evolution ledger, which routes it to the named
  door. Each change is decided by that door's governance, not by this module. It also reports
  the status of one change and lists the caller's changes. Workshop jobs are refused here, and
  ledger failures are mapped to schema, execution, or permission classes.

  - propose: records a change through a door (script, soul, role, form, experiment, code, or
    close)
  - status: shows one of the caller's changes by id
  - list: shows up to 20 of the caller's changes
  - failure_class/1: maps ledger reasons to error classes
  - :evolve_ledger_fn application key: overrides the ledger call
  """
  @behaviour Crane.Tool

  alias Crane.ContextBuffer
  alias Crane.Evolution.{Door, Ledger}

  @actions ~w(propose status list)
  @about_self ~w(soul role experiment)
  @list_limit 20

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:governance_petition, :board_write, :eventlog_append, :registry_read],
      note:
        "hands a typed product to the evolution ledger; every decision is the door's existing governance " <>
          "(peer petition, soul arbiter, or none for the actor's own role notes); identity from the job"
    )
  end

  @impl true
  def describe do
    %{
      name: "evolve",
      capabilities: [
        "propose-change",
        "publish-script-for-review",
        "change-own-role-notes",
        "propose-soul-change"
      ],
      description:
        "Propose a durable change through its door (script | soul | role | form | experiment | code), or that a need " <>
          "be closed with no change (close): the runtime takes it to the peers or the arbiter who decide, enacts it if " <>
          "they pass it, and closes the trace it answers.",
      params: [
        %{
          name: "action",
          type: "string",
          required: false,
          description: "propose (default) | status | list",
          default: "propose"
        },
        %{
          name: "door",
          type: "string",
          required: false,
          description: "script | soul | role | form | experiment | code | close",
          default: nil
        },
        %{
          name: "product",
          type: "object",
          required: false,
          description: "the change; its fields depend on the door",
          default: nil
        },
        %{
          name: "trace",
          type: "string",
          required: false,
          description: "the trace this answers, if any",
          default: nil
        },
        %{
          name: "id",
          type: "string",
          required: false,
          description: "a change id, for status",
          default: nil
        }
      ],
      examples: [
        "publish my word-count script so others can run it",
        "rewrite my role notes to say I check file sizes first",
        "propose a change to the Method section of my soul"
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    action = Map.get(params, "action") || "propose"

    with {:ok, by, job_id, meta} <- acting(params),
         :ok <- known_action(action) do
      run(action, by, job_id, meta, params)
    end
  end

  defp run("propose", by, job_id, meta, params) do
    door = Map.get(params, "door")
    product = Map.get(params, "product")

    cond do
      workshop_job?(meta) ->
        {:error, :schema,
         "this job is part of a workshop: a member proposes inside it, not here. Call workshop action=contribute " <>
           "with your product; the workshop takes the chosen one to its door."}

      not is_binary(door) ->
        {:error, :schema,
         "door is required: " <> Enum.join(doors(), " | ") <> ". " <> example_line(nil)}

      not is_map(product) ->
        {:error, :schema, "product is required (an object). " <> example_line(door)}

      true ->
        ctx = %{
          by: by,
          job_id: job_id,
          channel: meta[:channel] && to_string(meta[:channel]),
          trace: Map.get(params, "trace"),
          origin: origin(door, product, by)
        }

        case ledger_fn().(Map.put(product, "door", door), ctx) do
          {:ok, c} ->
            {:ok,
             %{
               proposed: c.status not in ["observed"],
               change: c.id,
               door: c.door,
               status: c.status,
               note: c.note,
               next: next_line(c)
             }}

          {:error, :schema, hint} ->
            {:error, :schema, hint <> missing_field_suffix(door, hint)}

          {:error, reason, hint} when is_binary(hint) ->
            {:error, failure_class(reason), "nothing proposed (#{reason}): " <> hint}
        end
    end
  end

  defp run("status", by, _job_id, _meta, params) do
    case Map.get(params, "id") do
      id when is_binary(id) ->
        case Ledger.get(id) do
          %{by: ^by} = c ->
            {:ok, view(c)}

          %{} ->
            {:error, :not_found,
             "change #{id} is not yours; evolve action=list shows your changes."}

          nil ->
            {:error, :not_found, "no change #{id}; evolve action=list shows your changes."}
        end

      _ ->
        run("list", by, nil, %{}, params)
    end
  end

  defp run("list", by, _job_id, _meta, _params) do
    all = Ledger.list(%{by: by})
    shown = Enum.take(all, @list_limit)

    {:ok,
     %{
       changes: Enum.map(shown, &view/1),
       count: length(all),
       shown: length(shown),
       note:
         if(length(all) > @list_limit,
           do: "newest #{@list_limit} of #{length(all)} shown (cut here)",
           else: nil
         )
     }}
  end

  @shape_refusals ~w(need_missing need_too_short need_too_long bad_evidence bad_paths no_design invalid no_trace
                     no_proposer unknown_door trace_not_found)a
  @machinery_failures ~w(failed door_failed launch_failed unavailable ledger_unreadable raised)a

  @doc false
  def failure_class(reason) when reason in @shape_refusals, do: :schema
  def failure_class(reason) when reason in @machinery_failures, do: :execution
  def failure_class(_reason), do: :permission

  defp view(c) do
    %{
      id: c.id,
      door: c.door,
      status: c.status,
      opened_at: c.opened_at,
      waiting_on: waiting_on(c),
      decision: c.decision && c.decision[:id],
      artefact: c.artefact && c.artefact[:ref],
      last: c.history |> List.last() |> then(&(&1 && (&1[:note] || &1["note"])))
    }
  end

  defp waiting_on(%{status: "deciding", decision: %{id: id}}),
    do: "the decision #{id}: its peers or its arbiter decide; nothing for you to do"

  defp waiting_on(%{status: "passed"}),
    do: "the runtime: it enacts passed changes when evolution is enactable"

  defp waiting_on(%{status: "enacted"}), do: "the runtime's artefact check"

  defp waiting_on(%{status: "verified", readback: %{due_at: d}}),
    do: "nothing; a readback is due #{d}"

  defp waiting_on(_), do: "nothing"

  defp next_line(%{status: "observed"}),
    do: "Recorded only: this node observes changes and opens nothing."

  defp next_line(%{status: s}) when s in ["verified", "read_back"],
    do: "Done: enacted and checked."

  defp next_line(%{status: "failed"}),
    do: "It failed at the runtime; the operator is told. evolve action=status id=<id> shows why."

  defp next_line(%{id: id}),
    do:
      "Nothing more to call now. If you need to see where it stands later: evolve action=status id=#{id}."

  defp origin("form", product, by) do
    if is_binary(product["key"]) and String.contains?(product["key"], "/" <> by <> ":"),
      do: :inside_out,
      else: :bottom_up
  end

  defp origin(door, _product, _by) when door in @about_self, do: :inside_out
  defp origin(_door, _product, _by), do: :bottom_up

  defp doors, do: Door.modules() |> Map.keys() |> Enum.sort()

  defp missing_field_suffix(door, hint) do
    case example_of(door) do
      nil -> ""
      ex -> if String.contains?(hint, ex), do: "", else: " A full #{door} product: " <> ex
    end
  end

  defp example_line(door) do
    case example_of(door) do
      nil ->
        "For example, door=role with product " <>
          (example_of("role") || ~s({"body": "<your role notes>"}))

      ex ->
        "A full #{door} product: " <> ex
    end
  end

  defp example_of(door) when is_binary(door) do
    case Door.for_kind(door) do
      {:ok, mod} -> if function_exported?(mod, :example, 0), do: mod.example(), else: nil
      :error -> nil
    end
  end

  defp example_of(_), do: nil

  defp workshop_job?(meta) do
    is_map(meta[:workshop]) or is_binary(meta[:workshop]) or is_map(meta["workshop"]) or
      match?(%{"workshop" => _}, meta[:payload])
  end

  defp known_action(a) when a in @actions, do: :ok

  defp known_action(a),
    do: {:error, :schema, "unknown action #{inspect(a)}; use #{Enum.join(@actions, " | ")}."}

  defp ledger_fn, do: Application.get_env(:crane, :evolve_ledger_fn, &Ledger.propose/2)

  defp acting(%{"__job_id__" => job_id}) when is_binary(job_id) do
    meta = job_meta(job_id)

    case meta[:actor_id] do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor, job_id, meta}

      _ ->
        {:error, :schema,
         "evolve needs an attributable actor: this job's context names none, so nothing can be proposed for it."}
    end
  end

  defp acting(_),
    do:
      {:error, :schema,
       "evolve needs the calling job ('__job_id__' is injected by the runtime); nothing was proposed."}

  defp job_meta(job_id) do
    ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("evolve.job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("evolve.job_meta", {:exit, reason})
      %{}
  end
end
