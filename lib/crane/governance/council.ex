# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Council do
  @moduledoc """
  Pure in-memory state for council-style topics, where actors take stances on questions. The
  module enforces the rules around them: it declares and merges topics, records, retracts, and
  prunes per-actor positions under configured caps, and computes tallies with time-decayed
  weights, including a median for ordinal topics. Each mutation returns the new state plus the
  events describing it, and from_events/1 rebuilds state by replaying those events.
  - declare_topic/3 creates a topic with a fixed stance list and a scope kind of plane, group,
    or global.
  - cast/5 records or replaces an actor's position on a topic within a scope.
  - retract/4 removes an actor's position; merge_topics/4 folds a source topic into a target.
  - tally/4 returns weighted counts, the mode, and participant totals as of a given time.
  - Configuration keys: council_active_position_cap, council_actor_topic_cap,
    council_position_chain_limit, council_conviction_half_life_days.
  """

  @default_half_life_days 30
  @max_topics 100
  @max_note_bytes 500
  @default_active_position_cap 25
  @default_chain_limit 20
  @default_actor_topic_cap 10

  @type topic :: %{
          id: String.t(),
          question: String.t(),
          question_rev: String.t(),
          stances: [String.t()],
          scope_kind: :plane | :group | :global,
          ordinal: boolean(),
          declared_by: term(),
          declared_at: String.t(),
          merged_into: String.t() | nil,
          meta: map()
        }

  @type position :: %{
          position_id: String.t(),
          topic: String.t(),
          actor: term(),
          scope: String.t(),
          stance: String.t(),
          weight: number(),
          note: String.t() | nil,
          supersedes: String.t() | nil,
          question_rev: String.t() | nil,
          at: String.t()
        }

  @type t :: %__MODULE__{
          topics: %{String.t() => topic()},
          positions: %{String.t() => [position()]}
        }

  @type event :: {String.t(), map()}

  defstruct topics: %{}, positions: %{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec declare_topic(t(), String.t(), keyword() | map()) ::
          {:ok, t(), [event()]} | {:error, term()}
  def declare_topic(%__MODULE__{} = c, id, attrs) do
    attrs = Map.new(attrs)
    question = attrs[:question]
    stances = attrs[:stances]
    scope_kind = Map.get(attrs, :scope_kind, :global)
    declared_by = attrs[:declared_by]

    cond do
      not (is_binary(id) and id != "") ->
        {:error, :bad_topic_id}

      Map.get(attrs, :create_only, false) == true and Map.has_key?(c.topics, id) ->
        {:error, {:topic_exists, id}}

      not Map.has_key?(c.topics, id) and map_size(c.topics) >= @max_topics ->
        {:error, :too_many_topics}

      Map.get(attrs, :enforce_actor_cap, false) == true and
        not Map.has_key?(c.topics, id) and
          active_declared_count(c, declared_by) >= actor_topic_cap() ->
        {:error, {:actor_topic_cap, actor_topic_cap()}}

      not (is_binary(question) and question != "") ->
        {:error, :question_required}

      not valid_stances?(stances) ->
        {:error, :bad_stances}

      scope_kind not in [:plane, :group, :global] ->
        {:error, :bad_scope_kind}

      is_nil(declared_by) ->
        {:error, :declared_by_required}

      true ->
        topic = %{
          id: id,
          question: question,
          question_rev: question_rev(question),
          stances: stances,
          scope_kind: scope_kind,
          ordinal: Map.get(attrs, :ordinal, false) == true,
          declared_by: declared_by,
          declared_at: Map.get(attrs, :at, now()),
          merged_into: nil,
          meta: Map.get(attrs, :meta, %{})
        }

        c = %{c | topics: Map.put(c.topics, id, topic)}

        {:ok, c,
         [
           {"topic_declared",
            %{
              "id" => id,
              "question" => question,
              "stances" => stances,
              "scope_kind" => to_string(scope_kind),
              "ordinal" => topic.ordinal,
              "declared_by" => declared_by,
              "meta" => topic.meta
            }}
         ]}
    end
  end

  defp valid_stances?(stances) do
    is_list(stances) and stances != [] and
      Enum.all?(stances, &(is_binary(&1) and &1 != "")) and
      length(Enum.uniq(stances)) == length(stances)
  end

  defp active_declared_count(%__MODULE__{} = c, declared_by) do
    Enum.count(c.topics, fn {_id, t} ->
      t.declared_by == declared_by and is_nil(t.merged_into)
    end)
  end

  @spec cast(t(), String.t(), term(), String.t(), keyword()) ::
          {:ok, t(), [event()]} | {:error, term()}
  def cast(%__MODULE__{} = c, topic_id, actor, stance, opts \\ []) do
    note = Keyword.get(opts, :note)

    with {:ok, topic} <- fetch_topic(c, topic_id),
         :ok <- not_merged(topic),
         :ok <- validate_actor(actor),
         :ok <- validate_stance(topic, stance),
         {:ok, scope} <- normalize_cast_scope(topic, Keyword.get(opts, :scope)),
         :ok <- validate_note(note) do
      prev = position_of(c, topic_id, actor, scope)

      {c, prune_events} =
        if is_nil(prev) do
          enforce_position_cap(c, actor, topic_id)
        else
          {c, []}
        end

      rec = %{
        position_id: Keyword.get(opts, :id, "cpos-#{System.unique_integer([:positive])}"),
        topic: topic_id,
        actor: actor,
        scope: scope,
        stance: stance,
        weight: 1,
        note: note,
        supersedes: prev && prev.position_id,
        question_rev: topic.question_rev,
        at: Keyword.get(opts, :at, now())
      }

      c = put_position(c, topic_id, rec)

      {:ok, c,
       prune_events ++
         [
           {"position_cast",
            %{
              "position_id" => rec.position_id,
              "topic" => topic_id,
              "actor" => actor,
              "scope" => scope,
              "stance" => stance,
              "note" => note,
              "supersedes" => rec.supersedes,
              "question_rev" => rec.question_rev
            }}
         ]}
    end
  end

  defp put_position(c, topic_id, rec) do
    limit = chain_limit()

    positions =
      Map.update(c.positions, topic_id, [rec], fn list ->
        {chain, others} =
          Enum.split_with([rec | list], &(&1.actor == rec.actor and &1.scope == rec.scope))

        Enum.take(chain, limit) ++ others
      end)

    %{c | positions: positions}
  end

  defp enforce_position_cap(c, actor, cast_topic_id) do
    cap = active_position_cap()
    active = active_positions(c, actor)

    if length(active) < cap do
      {c, []}
    else
      oldest = Enum.min_by(active, & &1.at)

      positions =
        Map.update(c.positions, oldest.topic, [], fn list ->
          Enum.reject(list, &(&1.actor == actor and &1.scope == oldest.scope))
        end)

      {%{c | positions: positions},
       [
         {"position_pruned",
          %{
            "position_id" => oldest.position_id,
            "topic" => oldest.topic,
            "actor" => actor,
            "scope" => oldest.scope,
            "stance" => oldest.stance,
            "reason" => "active_position_cap",
            "cap" => cap,
            "triggered_by_topic" => cast_topic_id
          }}
       ]}
    end
  end

  @spec active_positions(t(), term()) :: [position()]
  def active_positions(%__MODULE__{} = c, actor) do
    c.positions
    |> Map.values()
    |> Enum.flat_map(fn list ->
      list
      |> Enum.uniq_by(&{&1.actor, &1.scope})
      |> Enum.filter(&(&1.actor == actor))
    end)
  end

  @spec actor_loads(t()) :: %{term() => non_neg_integer()}
  def actor_loads(%__MODULE__{} = c) do
    c.positions
    |> Map.values()
    |> Enum.flat_map(&Enum.uniq_by(&1, fn p -> {p.actor, p.scope} end))
    |> Enum.frequencies_by(& &1.actor)
  end

  @spec topic_activity(t()) :: %{String.t() => String.t() | nil}
  def topic_activity(%__MODULE__{} = c) do
    c.topics
    |> Enum.reject(fn {_id, t} -> t.merged_into end)
    |> Map.new(fn {id, _t} ->
      last =
        case Map.get(c.positions, id, []) do
          [] -> nil
          list -> list |> Enum.map(& &1.at) |> Enum.max()
        end

      {id, last}
    end)
  end

  defp fetch_topic(c, topic_id) do
    case Map.fetch(c.topics, topic_id) do
      {:ok, topic} -> {:ok, topic}
      :error -> {:error, :unknown_topic}
    end
  end

  defp not_merged(%{merged_into: nil}), do: :ok
  defp not_merged(%{merged_into: target}), do: {:error, {:merged_into, target}}

  defp validate_actor(actor) when is_binary(actor) and actor != "", do: :ok
  defp validate_actor(_), do: {:error, :bad_actor}

  defp validate_stance(%{stances: stances}, stance) do
    if stance in stances, do: :ok, else: {:error, {:invalid_stance, allowed: stances}}
  end

  @spec question_rev(String.t()) :: String.t()
  def question_rev(question) when is_binary(question) do
    :crypto.hash(:sha256, question) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  end

  @spec active_position_cap() :: pos_integer()
  def active_position_cap do
    Application.get_env(:crane, :council_active_position_cap, @default_active_position_cap)
  end

  @spec actor_topic_cap() :: pos_integer()
  def actor_topic_cap do
    Application.get_env(:crane, :council_actor_topic_cap, @default_actor_topic_cap)
  end

  defp chain_limit do
    Application.get_env(:crane, :council_position_chain_limit, @default_chain_limit)
  end

  defp normalize_cast_scope(%{scope_kind: :global}, _given), do: {:ok, "global"}

  defp normalize_cast_scope(%{scope_kind: :plane}, "plane:" <> rest = scope)
       when rest != "",
       do: {:ok, scope}

  defp normalize_cast_scope(%{scope_kind: :plane}, nil), do: {:error, :scope_required}
  defp normalize_cast_scope(%{scope_kind: :plane}, _), do: {:error, :bad_scope}

  defp normalize_cast_scope(%{scope_kind: :group}, "group:" <> rest = scope)
       when rest != "",
       do: {:ok, scope}

  defp normalize_cast_scope(%{scope_kind: :group}, nil), do: {:error, :scope_required}
  defp normalize_cast_scope(%{scope_kind: :group}, _), do: {:error, :bad_scope}

  defp validate_note(nil), do: :ok

  defp validate_note(note) when is_binary(note) do
    if byte_size(note) <= @max_note_bytes, do: :ok, else: {:error, :note_too_long}
  end

  defp validate_note(_), do: {:error, :bad_note}

  @spec retract(t(), String.t(), term(), keyword()) :: {:ok, t(), [event()]} | {:error, term()}
  def retract(%__MODULE__{} = c, topic_id, actor, opts \\ []) do
    with {:ok, topic} <- fetch_topic(c, topic_id),
         :ok <- not_merged(topic),
         :ok <- validate_actor(actor),
         {:ok, scope} <- normalize_cast_scope(topic, Keyword.get(opts, :scope)) do
      case position_of(c, topic_id, actor, scope) do
        nil ->
          {:error, :no_position}

        pos ->
          positions =
            Map.update(c.positions, topic_id, [], fn list ->
              Enum.reject(list, &(&1.actor == actor and &1.scope == scope))
            end)

          {:ok, %{c | positions: positions},
           [
             {"position_retracted",
              %{
                "position_id" => pos.position_id,
                "topic" => topic_id,
                "actor" => actor,
                "scope" => scope,
                "stance" => pos.stance
              }}
           ]}
      end
    end
  end

  @spec merge_topics(t(), String.t(), String.t(), keyword() | map()) ::
          {:ok, t(), [event()]} | {:error, term()}
  def merge_topics(%__MODULE__{} = c, source_id, target_id, opts \\ []) do
    opts = Map.new(opts)

    with :ok <- distinct_ids(source_id, target_id),
         {:ok, source} <- fetch_topic(c, source_id),
         {:ok, target} <- fetch_topic(c, target_id),
         :ok <- mergeable(source, target),
         {:ok, merged_by} <- require_merged_by(opts[:merged_by]),
         {:ok, stance_map} <- resolve_stance_map(source, target, opts[:stance_map]) do
      {c, moved} = do_merge(c, source_id, target_id, stance_map)

      {:ok, c,
       [
         {"topic_merged",
          %{
            "source" => source_id,
            "target" => target_id,
            "stance_map" => stance_map,
            "moved" => moved,
            "merged_by" => merged_by
          }}
       ]}
    end
  end

  defp distinct_ids(a, b) when a == b, do: {:error, :same_topic}
  defp distinct_ids(_, _), do: :ok

  defp mergeable(%{merged_into: s}, _target) when not is_nil(s),
    do: {:error, :source_already_merged}

  defp mergeable(_source, %{merged_into: t}) when not is_nil(t), do: {:error, :target_is_merged}

  defp mergeable(%{scope_kind: sk}, %{scope_kind: tk}) when sk != tk,
    do: {:error, :scope_kind_mismatch}

  defp mergeable(_, _), do: :ok

  defp require_merged_by(by) when is_binary(by) and by != "", do: {:ok, by}
  defp require_merged_by(_), do: {:error, :merged_by_required}

  defp resolve_stance_map(%{stances: same}, %{stances: same}, nil),
    do: {:ok, Map.new(same, &{&1, &1})}

  defp resolve_stance_map(_source, _target, nil), do: {:error, :stance_map_required}

  defp resolve_stance_map(source, target, stance_map) when is_map(stance_map) do
    cond do
      not Enum.all?(Map.keys(stance_map), &(&1 in source.stances)) ->
        {:error, :stance_map_unknown_source_stance}

      not Enum.all?(Map.values(stance_map), &(&1 in target.stances)) ->
        {:error, :stance_map_unknown_target_stance}

      true ->
        {:ok, stance_map}
    end
  end

  defp resolve_stance_map(_, _, _), do: {:error, :bad_stance_map}

  defp do_merge(c, source_id, target_id, stance_map) do
    target = Map.get(c.topics, target_id)

    current =
      c.positions
      |> Map.get(source_id, [])
      |> Enum.uniq_by(&{&1.actor, &1.scope})

    movable =
      Enum.filter(current, fn p ->
        Map.has_key?(stance_map, p.stance) and
          is_nil(position_of(c, target_id, p.actor, p.scope))
      end)

    c =
      Enum.reduce(movable, c, fn p, acc ->
        moved = %{
          p
          | topic: target_id,
            stance: Map.fetch!(stance_map, p.stance),
            supersedes: nil,
            question_rev: target && target.question_rev
        }

        put_position(acc, target_id, moved)
      end)

    topics = Map.update!(c.topics, source_id, &%{&1 | merged_into: target_id})
    {%{c | topics: topics, positions: Map.delete(c.positions, source_id)}, length(movable)}
  end

  @spec question_similarity(String.t(), String.t()) :: float()
  def question_similarity(q1, q2) do
    a = question_tokens(q1)
    b = question_tokens(q2)

    if MapSet.size(a) == 0 or MapSet.size(b) == 0 do
      0.0
    else
      MapSet.intersection(a, b) |> MapSet.size() |> Kernel./(MapSet.size(MapSet.union(a, b)))
    end
  end

  @spec similar_topics(t(), String.t(), keyword()) :: [{String.t(), float()}]
  def similar_topics(%__MODULE__{} = c, question, opts \\ []) do
    threshold = Keyword.get(opts, :threshold, 0.5)

    c.topics
    |> Enum.reject(fn {_id, t} -> t.merged_into end)
    |> Enum.map(fn {id, t} -> {id, question_similarity(question, t.question)} end)
    |> Enum.filter(fn {_id, score} -> score >= threshold end)
    |> Enum.sort_by(fn {_id, score} -> -score end)
  end

  @stopwords ~w(the a an and or of to in on for is are should this that with what where how)

  defp question_tokens(q) when is_binary(q) do
    q
    |> String.downcase()
    |> String.split(~r<[^a-z0-9]+>, trim: true)
    |> Enum.reject(&(byte_size(&1) < 3 or &1 in @stopwords))
    |> MapSet.new()
  end

  defp question_tokens(_), do: MapSet.new()

  @spec position_of(t(), String.t(), term(), String.t()) :: position() | nil
  def position_of(%__MODULE__{} = c, topic_id, actor, scope) do
    c.positions
    |> Map.get(topic_id, [])
    |> Enum.find(&(&1.actor == actor and &1.scope == scope))
  end

  @spec topics(t()) :: [topic()]
  def topics(%__MODULE__{} = c), do: Map.values(c.topics)

  @spec scopes(t(), String.t()) :: [String.t()]
  def scopes(%__MODULE__{} = c, topic_id) do
    c.positions |> Map.get(topic_id, []) |> Enum.map(& &1.scope) |> Enum.uniq()
  end

  @spec tally(t(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def tally(%__MODULE__{} = c, topic_id, scope, opts \\ []) do
    with {:ok, topic} <- fetch_topic(c, topic_id),
         :ok <- not_merged(topic) do
      now = tally_now(Keyword.get(opts, :now))
      half_life = Keyword.get(opts, :half_life_days, configured_half_life())

      current =
        c.positions
        |> Map.get(topic_id, [])
        |> Enum.filter(&(&1.scope == scope))
        |> Enum.uniq_by(& &1.actor)

      {live, stale} =
        Enum.split_with(current, fn p ->
          p.stance in topic.stances and rev_current?(topic, p)
        end)

      decayed =
        Enum.reduce(live, %{}, fn rec, acc ->
          w = rec.weight * decay_factor(rec.at, now, half_life)
          Map.update(acc, rec.stance, w, &(&1 + w))
        end)

      raw = Enum.frequencies_by(live, & &1.stance)

      {:ok,
       %{
         topic: topic_id,
         scope: scope,
         counts: round_counts(decayed),
         raw_counts: raw,
         mode: mode(decayed),
         median: if(topic.ordinal, do: ordinal_median(topic, live), else: nil),
         participants: length(live),
         stale: length(stale),
         live_members: normalize_live(Keyword.get(opts, :live_members)),
         half_life_days: half_life,
         as_of: DateTime.to_iso8601(now)
       }}
    end
  end

  defp rev_current?(_topic, %{question_rev: nil}), do: true
  defp rev_current?(topic, %{question_rev: rev}), do: rev == topic.question_rev

  defp tally_now(nil), do: DateTime.utc_now()
  defp tally_now(%DateTime{} = dt), do: dt

  defp tally_now(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> DateTime.utc_now()
    end
  end

  defp configured_half_life,
    do: Application.get_env(:crane, :council_conviction_half_life_days, @default_half_life_days)

  defp decay_factor(_at, _now, :infinity), do: 1.0

  defp decay_factor(at, now, half_life_days)
       when is_number(half_life_days) and half_life_days > 0 do
    case DateTime.from_iso8601(at || "") do
      {:ok, cast_at, _} ->
        age_days = max(DateTime.diff(now, cast_at, :second), 0) / 86_400
        :math.pow(0.5, age_days / half_life_days)

      _ ->
        1.0
    end
  end

  defp decay_factor(_at, _now, _bad_half_life), do: 1.0

  defp round_counts(decayed),
    do: Map.new(decayed, fn {stance, w} -> {stance, Float.round(w / 1, 4)} end)

  defp mode(decayed) when map_size(decayed) == 0, do: nil

  defp mode(decayed) do
    {stance, _} = Enum.max_by(decayed, fn {_s, w} -> w end)
    stance
  end

  defp ordinal_median(_topic, []), do: nil

  defp ordinal_median(topic, live) do
    index = topic.stances |> Enum.with_index() |> Map.new()

    sorted = live |> Enum.map(&Map.fetch!(index, &1.stance)) |> Enum.sort()
    Enum.at(topic.stances, Enum.at(sorted, div(length(sorted) - 1, 2)))
  end

  defp normalize_live(list) when is_list(list), do: length(list)
  defp normalize_live(n) when is_integer(n) and n >= 0, do: n
  defp normalize_live(_), do: :unresolvable

  @spec from_events([{term(), map(), term()}]) :: t()
  def from_events(events) when is_list(events) do
    Enum.reduce(events, new(), fn event, c ->
      try do
        apply_event(c, event)
      rescue
        _ -> c
      end
    end)
  end

  defp apply_event(c, {"topic_declared", payload, at}) when is_map(payload) do
    id = payload["id"]

    if is_binary(id) and id != "" and is_binary(payload["question"]) and
         valid_stances?(payload["stances"]) do
      topic = %{
        id: id,
        question: payload["question"],
        question_rev: question_rev(payload["question"]),
        stances: payload["stances"],
        scope_kind: replay_scope_kind(payload["scope_kind"]),
        ordinal: payload["ordinal"] == true,
        declared_by: payload["declared_by"],
        declared_at: to_iso(at),
        merged_into: nil,
        meta: if(is_map(payload["meta"]), do: payload["meta"], else: %{})
      }

      %{c | topics: Map.put(c.topics, id, topic)}
    else
      c
    end
  end

  defp apply_event(c, {"position_cast", payload, at}) when is_map(payload) do
    topic_id = payload["topic"]

    with true <- is_binary(topic_id),
         {:ok, topic} <- Map.fetch(c.topics, topic_id),
         actor when is_binary(actor) and actor != "" <- payload["actor"],
         stance when is_binary(stance) <- payload["stance"],
         scope when is_binary(scope) and scope != "" <- payload["scope"] do
      rec = %{
        position_id:
          payload["position_id"] || "cpos-replayed-#{System.unique_integer([:positive])}",
        topic: topic_id,
        actor: actor,
        scope: scope,
        stance: stance,
        weight: 1,
        note: payload["note"],
        supersedes: payload["supersedes"],
        question_rev: payload["question_rev"] || topic.question_rev,
        at: to_iso(at)
      }

      put_position(c, topic_id, rec)
    else
      _ -> c
    end
  end

  defp apply_event(c, {type, payload, _at})
       when type in ["position_pruned", "position_retracted"] and is_map(payload) do
    with topic_id when is_binary(topic_id) <- payload["topic"],
         actor when is_binary(actor) and actor != "" <- payload["actor"],
         scope when is_binary(scope) and scope != "" <- payload["scope"] do
      %{
        c
        | positions:
            Map.update(c.positions, topic_id, [], fn list ->
              Enum.reject(list, &(&1.actor == actor and &1.scope == scope))
            end)
      }
    else
      _ -> c
    end
  end

  defp apply_event(c, {"topic_merged", payload, _at}) when is_map(payload) do
    source = payload["source"]
    target = payload["target"]
    stance_map = payload["stance_map"]

    if is_binary(source) and is_binary(target) and is_map(stance_map) and
         Map.has_key?(c.topics, source) and Map.has_key?(c.topics, target) do
      {c, _moved} = do_merge(c, source, target, stance_map)
      c
    else
      c
    end
  end

  defp apply_event(c, _other), do: c

  defp to_iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp to_iso(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at)
  defp to_iso(at) when is_binary(at), do: at
  defp to_iso(_), do: now()

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp replay_scope_kind("plane"), do: :plane
  defp replay_scope_kind("group"), do: :group
  defp replay_scope_kind(_), do: :global
end
