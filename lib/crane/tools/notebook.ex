# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Notebook do
  @moduledoc """
  Provides the notebook tool, which lets an actor record lessons and todos in its own notebook
  across jobs, and list, read, resolve, or retract entries by id. Reads may target any actor's
  notebook, while writes are limited to the calling actor's own notebook, with identity taken
  from the job context and failing closed when it cannot be resolved. Writes can supersede an
  earlier entry, and duplicate or over-long writes are rejected with guidance. Storage is
  delegated to the actor notebook module.
  - execute/1: dispatches the lesson, todo, resolve, retract, list, and read actions
  - manifest/0: declares read reach and the gated write reach for write actions
  - describe/0: gives the tool name, capabilities, and parameter schema
  """

  @behaviour Crane.Tool
  @write_actions ~w(lesson todo resolve retract)

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:actor_notebook_read, :registry_read],
      key: ["action"],
      locks: [
        [
          when: %{"action" => {:in, @write_actions}},
          reach: [:actor_notebook],
          key: ["action"],
          admit: :standing,
          note:
            "records into the CALLING actor's own notebook.jsonl (identity from job context, " <>
              "fail-closed, mirrored to the notebook:<id> EventLog stream). Admitted by channel " <>
              "ceiling where :append is within it, otherwise by attested standing"
        ]
      ],
      note:
        "reads any actor's notebook (ungated); writes only the calling actor's own, " <>
          "gated by ceiling or attested standing"
    )
  end

  alias Crane.ActorNotebook
  alias Crane.ContextBuffer
  @actions @write_actions ++ ["list", "read"]
  @read_max 8

  @impl true
  def describe do
    %{
      name: "notebook",
      capabilities: [
        "actor-notebook",
        "personal-memory",
        "record-lesson"
      ],
      description:
        "Your notebook across jobs: record a lesson or todo; list; read, resolve, or retract if wrong, " <>
          "by id; supersedes=<id> replaces an entry. Another actor's: list or read with actor.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "lesson|todo|resolve|retract|list|read",
          default: nil
        },
        %{name: "text", type: "string", required: false, description: "entry text", default: nil},
        %{
          name: "id",
          type: "string",
          required: false,
          description: "for read/resolve/retract",
          default: nil
        },
        %{
          name: "actor",
          type: "string",
          required: false,
          description: "whose notebook",
          default: nil
        },
        %{
          name: "supersedes",
          type: "string",
          required: false,
          description: "id this entry replaces",
          default: nil
        }
      ]
    }
  end

  @recorded_next "Recorded — do not record this same point again. If what you were told holds other distinct points " <>
                   "worth keeping, record each as its own entry; then carry on with the task, or call done with your reply."
  @duplicate_next "Nothing was written: your notebook already holds this entry, so recording it again changes " <>
                    "nothing. Carry on with the task, or call done with your reply."

  @impl true
  def execute(%{"action" => action} = params) when action in @actions do
    with {:ok, actor} <- acting_actor(params) do
      run(action, actor, params)
    end
  end

  def execute(%{"action" => other}) when is_binary(other) do
    {:error, :schema, "action must be one of #{Enum.join(@actions, ", ")}; got #{inspect(other)}"}
  end

  def execute(_), do: {:error, :schema, "requires 'action' (#{Enum.join(@actions, " | ")})"}

  defp run("list", actor, params) do
    case target_actor(actor, params) do
      {:ok, target} ->
        open = ActorNotebook.open(target)

        result = %{
          actor: target,
          open:
            Enum.map(open, fn e ->
              %{id: e["id"], kind: e["kind"], text: e["text"], at: e["at"], job_id: e["job_id"]}
            end),
          stats: ActorNotebook.stats(target)
        }

        {:ok, if(target == actor, do: result, else: Map.put(result, :read_as, actor))}

      {:error, :unknown_actor, requested} ->
        {:error, :not_found,
         "no actor #{inspect(requested)} is registered, so it has no notebook" <>
           Crane.Naming.Actors.hint(to_string(requested),
             prefix_length: 60,
             extra: "Omit 'actor' to list your own (#{actor})."
           )}
    end
  end

  defp run("read", actor, params) do
    ids = read_ids(Map.get(params, "id"))

    cond do
      ids == [] ->
        {:error, :schema,
         "action 'read' requires 'id': an nb-… id from your notebook block, or several, comma-separated"}

      length(ids) > @read_max ->
        {:error, :schema,
         "action 'read' takes at most #{@read_max} ids in one call and #{length(ids)} were given; nothing was read. " <>
           "Call it again with fewer."}

      true ->
        case target_actor(actor, params) do
          {:ok, target} ->
            found = ActorNotebook.fetch(target, ids)
            found_ids = Enum.map(found, & &1["id"])
            missing = ids -- found_ids

            ActorNotebook.note_read(
              Map.get(params, "__job_id__"),
              actor,
              target,
              found_ids,
              missing
            )

            if found == [] do
              {:error, :not_found,
               "no notebook entry #{Enum.map_join(ids, ", ", &inspect/1)} for #{target}; use action 'list' to see its open entries"}
            else
              result = %{actor: target, entries: Enum.map(found, &read_view/1)}
              result = if missing == [], do: result, else: Map.put(result, :not_found, missing)
              {:ok, if(target == actor, do: result, else: Map.put(result, :read_as, actor))}
            end

          {:error, :unknown_actor, requested} ->
            {:error, :not_found,
             "no actor #{inspect(requested)} is registered, so it has no notebook" <>
               Crane.Naming.Actors.hint(to_string(requested),
                 prefix_length: 60,
                 extra: "Omit 'actor' to read your own (#{actor})."
               )}
        end
    end
  end

  defp run("resolve", actor, %{"id" => id} = params) when is_binary(id) and id != "" do
    job_id = Map.get(params, "__job_id__")

    case ActorNotebook.resolve(actor, id, Map.get(params, "text"), %{job_id: job_id, by: actor}) do
      {:ok, entry} ->
        {:ok,
         flag_ignored_actor(
           %{
             resolved: true,
             id: entry["id"],
             kind: entry["kind"],
             text: entry["text"],
             resolution: entry["resolution"]
           },
           params
         )}

      {:error, :not_found} ->
        {:error, :not_found,
         "no notebook entry #{inspect(id)} for #{actor} — use action 'list' to see open ids"}

      {:error, :already_resolved} ->
        {:error, :execution, "entry #{id} is already resolved"}

      {:error, :not_resolvable} ->
        {:error, :execution,
         "entry #{id} is a lesson; lessons have no status to resolve. If it is wrong, use action " <>
           "'retract' with this id (and 'text' saying why)"}

      {:error, reason} ->
        {:error, :execution, "could not resolve #{id}: #{inspect(reason)}"}
    end
  end

  defp run("retract", actor, %{"id" => id} = params) when is_binary(id) and id != "" do
    job_id = Map.get(params, "__job_id__")

    case ActorNotebook.retract(actor, id, Map.get(params, "text"), %{job_id: job_id, by: actor}) do
      {:ok, entry} ->
        {:ok,
         flag_ignored_actor(
           %{
             retracted: true,
             id: entry["id"],
             kind: entry["kind"],
             text: entry["text"],
             retraction: entry["retraction"],
             next:
               "Retracted: it no longer appears in your notebook or in any later job's. If you know " <>
                 "what IS true, record that as a new lesson; otherwise carry on."
           },
           params
         )}

      {:error, :not_found} ->
        {:error, :not_found,
         "no notebook entry #{inspect(id)} for #{actor} — use action 'list' to see ids"}

      {:error, :already_retracted} ->
        {:error, :execution, "entry #{id} is already retracted"}

      {:error, reason} ->
        {:error, :execution, "could not retract #{id}: #{inspect(reason)}"}
    end
  end

  defp run("retract", _actor, _params),
    do:
      {:error, :schema,
       "action 'retract' requires 'id' (the nb-… entry id); optional 'text' saying why it was wrong"}

  defp run("resolve", _actor, _params),
    do:
      {:error, :schema,
       "action 'resolve' requires 'id' (the nb-… entry id); optional 'text' as the resolution note"}

  defp run(kind, actor, %{"text" => text, "supersedes" => old_id} = params)
       when is_binary(text) and is_binary(old_id) and old_id != "" do
    job_id = Map.get(params, "__job_id__")

    case ActorNotebook.update(actor, kind, text, String.trim(old_id), %{
           job_id: job_id,
           by: actor,
           over_long: :reject
         }) do
      {:ok, entry, old} ->
        {:ok,
         flag_ignored_actor(
           %{
             recorded: true,
             id: entry["id"],
             kind: kind,
             text: entry["text"],
             supersedes: old["id"],
             superseded_text: old["text"],
             next:
               "Updated once: #{old["id"]} no longer appears; #{entry["id"]} stands in its place. " <>
                 "Do not record it again; carry on with the task, or call done with your reply."
           },
           params
         )}

      {:duplicate, entry} ->
        {:ok,
         flag_ignored_actor(
           %{
             recorded: false,
             duplicate_of: entry["id"],
             kind: kind,
             already_recorded: entry["text"],
             next: @duplicate_next
           },
           params
         )}

      {:error, :not_found} ->
        {:error, :not_found,
         "no notebook entry #{inspect(old_id)} for #{actor} to supersede — nothing was written; " <>
           "use action 'list' to see ids, or omit 'supersedes' to record a new entry"}

      {:error, status}
      when status in [:already_retracted, :already_superseded, :already_expired] ->
        {:error, :execution,
         "entry #{old_id} is #{status |> to_string() |> String.replace("already_", "")} already — nothing was written"}

      {:error, :schema, msg} ->
        {:error, :schema, msg}

      {:error, reason} ->
        {:error, :execution, "notebook update failed: #{inspect(reason)}"}
    end
  end

  defp run(kind, actor, %{"text" => text} = params) when is_binary(text) do
    job_id = Map.get(params, "__job_id__")

    case ActorNotebook.add(actor, kind, text, %{job_id: job_id, by: actor, over_long: :reject}) do
      {:ok, entry} ->
        {:ok,
         flag_ignored_actor(
           %{
             recorded: true,
             id: entry["id"],
             kind: kind,
             text: entry["text"],
             next: @recorded_next
           },
           params
         )}

      {:duplicate, entry} ->
        {:ok,
         flag_ignored_actor(
           %{
             recorded: false,
             duplicate_of: entry["id"],
             kind: kind,
             already_recorded: entry["text"],
             next: @duplicate_next
           },
           params
         )}

      {:error, :schema, msg} ->
        {:error, :schema, msg}

      {:error, reason} ->
        {:error, :execution, "notebook write failed: #{inspect(reason)}"}
    end
  end

  defp run(kind, _actor, _params),
    do: {:error, :schema, "action '#{kind}' requires 'text' (the entry, one or two sentences)"}

  defp read_ids(id) when is_binary(id) do
    id |> String.split(~r/[\s,;]+/u, trim: true) |> Enum.uniq()
  end

  defp read_ids(ids) when is_list(ids),
    do: ids |> Enum.filter(&is_binary/1) |> Enum.flat_map(&read_ids/1) |> Enum.uniq()

  defp read_ids(_), do: []

  defp read_view(e) do
    base = %{
      id: e["id"],
      kind: e["kind"],
      status: e["status"],
      text: e["text"],
      at: e["at"],
      job_id: e["job_id"]
    }

    case e["status"] do
      "resolved" -> Map.put(base, :resolution, e["resolution"])
      "retracted" -> Map.put(base, :retraction, e["retraction"])
      "superseded" -> Map.put(base, :superseded_by, e["superseded_by"])
      "expired" -> Map.put(base, :expiry, e["expiry"])
      _ -> base
    end
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — a notebook belongs to one actor, " <>
           "so writing one requires attributable identity"}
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

  defp target_actor(actor, params) do
    case params |> Map.get("actor") |> normalize() do
      nil ->
        {:ok, actor}

      ^actor ->
        {:ok, actor}

      other ->
        if registered?(other) or ActorNotebook.namespace?(other),
          do: {:ok, other},
          else: {:error, :unknown_actor, other}
    end
  end

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize(_), do: nil

  defp registered?(actor_id) do
    is_map(Crane.ExpertiseDirectoryServer.get_soul(actor_id))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp flag_ignored_actor(result, %{"actor" => _}),
    do:
      Map.put(
        result,
        :identity_note,
        "self-reported 'actor' param ignored for writes; you write only your own notebook. " <>
          "Use action 'list' with 'actor' to READ another actor's."
      )

  defp flag_ignored_actor(result, _params), do: result
end
