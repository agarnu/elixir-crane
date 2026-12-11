# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Opinions do
  @moduledoc """
  Holds shared opinions about subjects such as topics, pipelines, or open discussions, kept as
  an immutable value. Subjects are normalized into a prefixed key (topic:, pipeline:, or
  open:), and each share is checked for a non-empty actor and a non-blank body of at most 2000
  bytes. Storage is capped at 100 opinions per subject and 500 subjects. Each accepted share
  yields an opinion_shared event, and from_events/1 rebuilds the state by replaying those
  events while skipping any that are malformed.
  - share/5 validates and records an opinion, returning the new state and its event.
  - for_subject/3 lists opinions for a subject, with an optional limit.
  - by_actor/2 lists one actor's opinions, newest first.
  - discussion_summary/2 counts opinions and distinct actors for a subject.
  - subjects/1 lists the subject keys that have opinions.
  """

  @max_body_bytes 2_000
  @max_per_subject 100
  @max_subjects 500

  @type opinion :: %{
          opinion_id: String.t(),
          subject: String.t(),
          actor: term(),
          body: String.t(),
          at: String.t()
        }

  @type t :: %__MODULE__{
          opinions: %{String.t() => [opinion()]}
        }

  @type event :: {String.t(), map()}

  defstruct opinions: %{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec subject_key(term()) :: {:ok, String.t()} | {:error, term()}
  def subject_key({kind, id}) when kind in [:topic, :pipeline, :open] and is_binary(id) do
    case String.trim(id) do
      "" -> {:error, :bad_subject}
      trimmed -> {:ok, "#{kind}:#{trimmed}"}
    end
  end

  def subject_key(bin) when is_binary(bin) do
    case String.trim(bin) do
      "" -> {:error, :bad_subject}
      "topic:" <> rest -> qualified(:topic, rest)
      "pipeline:" <> rest -> qualified(:pipeline, rest)
      "open:" <> rest -> qualified(:open, rest)
      other -> {:ok, "open:" <> other}
    end
  end

  def subject_key(_), do: {:error, :bad_subject}

  defp qualified(kind, rest) do
    case String.trim(rest) do
      "" -> {:error, :bad_subject}
      trimmed -> {:ok, "#{kind}:#{trimmed}"}
    end
  end

  @spec share(t(), term(), term(), String.t(), keyword()) ::
          {:ok, t(), [event()]} | {:error, term()}
  def share(%__MODULE__{} = o, subject, actor, body, opts \\ []) do
    with {:ok, key} <- subject_key(subject),
         :ok <- validate_actor(actor),
         :ok <- validate_body(body),
         :ok <- check_subject_capacity(o, key) do
      rec = %{
        opinion_id: Keyword.get(opts, :id, "opin-#{System.unique_integer([:positive])}"),
        subject: key,
        actor: actor,
        body: body,
        at: Keyword.get(opts, :at, now())
      }

      {:ok, put_opinion(o, key, rec),
       [
         {"opinion_shared",
          %{
            "opinion_id" => rec.opinion_id,
            "subject" => key,
            "actor" => actor,
            "body" => body
          }}
       ]}
    end
  end

  defp validate_actor(actor) when is_binary(actor) and actor != "", do: :ok
  defp validate_actor(_), do: {:error, :bad_actor}

  defp validate_body(body) when is_binary(body) do
    cond do
      String.trim(body) == "" -> {:error, :bad_body}
      byte_size(body) > @max_body_bytes -> {:error, :body_too_long}
      true -> :ok
    end
  end

  defp validate_body(_), do: {:error, :bad_body}

  defp check_subject_capacity(o, key) do
    if not Map.has_key?(o.opinions, key) and map_size(o.opinions) >= @max_subjects,
      do: {:error, :too_many_subjects},
      else: :ok
  end

  defp put_opinion(o, key, rec) do
    kept = [rec | Map.get(o.opinions, key, [])] |> Enum.take(@max_per_subject)
    %{o | opinions: Map.put(o.opinions, key, kept)}
  end

  @spec for_subject(t(), term(), keyword()) :: [opinion()]
  def for_subject(%__MODULE__{} = o, subject, opts \\ []) do
    case subject_key(subject) do
      {:ok, key} ->
        list = Map.get(o.opinions, key, [])

        case Keyword.get(opts, :limit) do
          n when is_integer(n) and n >= 0 -> Enum.take(list, n)
          _ -> list
        end

      _ ->
        []
    end
  end

  @spec by_actor(t(), term()) :: [opinion()]
  def by_actor(%__MODULE__{} = o, actor) do
    o.opinions
    |> Map.values()
    |> List.flatten()
    |> Enum.filter(&(&1.actor == actor))
    |> Enum.sort_by(& &1.at, :desc)
  end

  @spec subjects(t()) :: [String.t()]
  def subjects(%__MODULE__{} = o), do: Map.keys(o.opinions)

  @spec discussion_summary(t(), term()) :: %{
          opinions: non_neg_integer(),
          voices: non_neg_integer()
        }
  def discussion_summary(%__MODULE__{} = o, subject) do
    list = for_subject(o, subject)
    %{opinions: length(list), voices: list |> Enum.map(& &1.actor) |> Enum.uniq() |> length()}
  end

  @spec from_events([{term(), map(), term()}]) :: t()
  def from_events(events) when is_list(events) do
    Enum.reduce(events, new(), fn event, o ->
      try do
        apply_event(o, event)
      rescue
        _ -> o
      end
    end)
  end

  defp apply_event(o, {"opinion_shared", payload, at}) when is_map(payload) do
    with {:ok, key} <- subject_key(payload["subject"]),
         actor when is_binary(actor) and actor != "" <- payload["actor"],
         body when is_binary(body) and body != "" <- payload["body"] do
      rec = %{
        opinion_id:
          payload["opinion_id"] || "opin-replayed-#{System.unique_integer([:positive])}",
        subject: key,
        actor: actor,
        body: body,
        at: to_iso(at)
      }

      put_opinion(o, key, rec)
    else
      _ -> o
    end
  end

  defp apply_event(o, _other), do: o

  defp to_iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp to_iso(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at)
  defp to_iso(at) when is_binary(at), do: at
  defp to_iso(_), do: now()

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
