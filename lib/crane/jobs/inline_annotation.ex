# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.InlineAnnotation do
  @moduledoc """
  Parses optional annotation markers that a reasoning step may write inside its thought, and
  turns them into notebook entries for the actor. Each marker pairs a pointing emoji and a
  save emoji with a type emoji and a colon. The type decides the notebook kind and tags.
  Behaviour is controlled by the :inline_annotation_mode application setting, which is off,
  shadow, or enact. In shadow mode hits are only recorded. In enact mode each hit must pass a
  type allowlist, actor attribution, a channel check for the notebook tool, and the permission
  gate before it is written, with deduplication by content key. Every hit's outcome is
  appended to the job's event log, and an optional process is notified.
  - mode/0 reads the configured mode and falls back to off.
  - scan/1 extracts marker hits from thought text, clipped to 400 characters.
  - observe/4 applies the mode to the hits from one step and returns each hit with its
    outcome.
  - prompt_line/0 returns the instruction text describing the markers, or nil when the mode is
    off.
  """

  require Logger

  alias Crane.{ActorNotebook, EventLog}

  @event "inline_annotation"
  @re ~r/👆\x{FE0F}?💾\x{FE0F}?([⚓🧭📌🔬🧰])\x{FE0F}?\s*:\s*((?:(?!👆\x{FE0F}?💾)[^\n])+)/u

  @types %{
    "⚓" => %{type: "anchor", kind: "lesson", tags: ["anchor"]},
    "🧭" => %{type: "navigator", kind: "solution", tags: ["navigator"]},
    "📌" => %{type: "pin", kind: "lesson", tags: ["pin"]},
    "🔬" => %{type: "observation", kind: "lesson", tags: ["observation"]},
    "🧰" => %{type: "skill", kind: "solution", tags: ["skill-candidate"]}
  }

  @modes [:off, :shadow, :enact]
  @default_enact_types ~w(anchor navigator skill)
  @content_clip 400

  @spec mode() :: :off | :shadow | :enact
  def mode do
    case Application.get_env(:crane, :inline_annotation_mode, :off) do
      m when m in @modes -> m
      "shadow" -> :shadow
      "enact" -> :enact
      _ -> :off
    end
  end

  @spec enact_types() :: [String.t()]
  def enact_types,
    do: Application.get_env(:crane, :inline_annotation_enact_types, @default_enact_types)

  @spec types() :: map()
  def types, do: @types

  @spec scan(String.t() | nil) :: [map()]
  def scan(text) when is_binary(text) do
    if String.contains?(text, "👆") do
      @re
      |> Regex.scan(text)
      |> Enum.flat_map(fn [_, emoji, content] ->
        content = content |> String.trim() |> String.slice(0, @content_clip)

        case {Map.get(@types, emoji), content} do
          {nil, _} -> []
          {_, ""} -> []
          {spec, _} -> [Map.merge(spec, %{emoji: emoji, content: content})]
        end
      end)
    else
      []
    end
  end

  def scan(_), do: []

  @spec prompt_line() :: String.t() | nil
  def prompt_line do
    case mode() do
      :off ->
        nil

      _ ->
        "NOTE-TO-SELF MARKER (optional): inside your \"thought\" you may write " <>
          "👆💾⚓: <a lesson>, 👆💾🧭: <when X, Y fixes it>, 👆💾📌: <a fact to keep>, " <>
          "👆💾🔬: <an observation> or 👆💾🧰: <a pattern worth a skill> on its own line; " <>
          "it is recorded to your notebook without a tool call and never changes your action."
    end
  end

  @spec observe(String.t(), map(), non_neg_integer() | nil, String.t() | nil) :: [{map(), term()}]
  def observe(job_id, ctx, step, thought) do
    case mode() do
      :off ->
        []

      mode ->
        thought
        |> scan()
        |> Enum.map(fn hit ->
          outcome = act(mode, job_id, ctx, hit)
          record(job_id, mode, step, ctx, hit, outcome)
          notify(job_id, hit, outcome)
          {hit, outcome}
        end)
    end
  end

  defp act(:shadow, _job_id, _ctx, _hit), do: :shadow

  defp act(:enact, job_id, ctx, hit) do
    actor = Map.get(ctx, :actor_id)
    channel = Map.get(ctx, :channel)

    cond do
      hit.type not in enact_types() ->
        {:held, :type_not_enacted}

      not (is_binary(actor) and actor != "") ->
        {:denied, :unattributable}

      Crane.Permissions.channel_denied?(channel, "notebook") ->
        {:denied, :tool_omitted_on_channel}

      true ->
        case gate(job_id, channel, actor, hit.kind) do
          :allow -> write(actor, job_id, hit)
          {:allow, _admissions} -> write(actor, job_id, hit)
          {:deny, reason, _msg} -> {:denied, reason}
          other -> {:denied, {:gate, other}}
        end
    end
  end

  defp gate(job_id, channel, actor, kind) do
    Crane.Mandate.Gate.decide(
      "notebook",
      %{"action" => kind},
      %{job_id: job_id, channel: channel, principal: actor}
    )
  rescue
    e -> {:deny, :gate_error, Exception.message(e)}
  catch
    :exit, reason -> {:deny, :gate_error, inspect(reason)}
  end

  defp write(actor, job_id, hit) do
    meta = %{
      job_id: job_id,
      by: actor,
      tags: ["inline" | hit.tags],
      key: "inline:" <> content_key(hit.content)
    }

    case ActorNotebook.add(actor, hit.kind, hit.content, meta) do
      {:ok, entry} ->
        {:written, entry}

      {:duplicate, entry} ->
        {:duplicate, entry}

      {:error, :schema, msg} ->
        {:denied, {:schema, msg}}

      {:error, reason} ->
        {:denied, {:storage, reason}}
    end
  end

  defp content_key(content) do
    content
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp record(job_id, mode, step, ctx, hit, outcome) do
    {written, extra} =
      case outcome do
        :shadow -> {false, %{}}
        {:held, reason} -> {false, %{reason: reason}}
        {:written, entry} -> {true, %{entry_id: entry["id"]}}
        {:duplicate, entry} -> {false, %{reason: :duplicate, entry_id: entry["id"]}}
        {:denied, reason} -> {false, %{reason: reason_label(reason)}}
      end

    EventLog.append(
      "job:#{job_id}",
      @event,
      Map.merge(
        %{
          mode: mode,
          step: step,
          actor: Map.get(ctx, :actor_id),
          channel: Map.get(ctx, :channel),
          type: hit.type,
          kind: hit.kind,
          content: hit.content,
          written: written
        },
        extra
      )
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp reason_label(reason) when is_atom(reason), do: reason
  defp reason_label({tag, detail}) when is_atom(tag), do: "#{tag}: #{inspect(detail)}"
  defp reason_label(other), do: inspect(other)

  defp notify(job_id, hit, outcome) do
    case Application.get_env(:crane, :inline_annotation_notify) do
      pid when is_pid(pid) -> send(pid, {:inline_annotation, job_id, hit, outcome})
      _ -> :ok
    end
  end
end
