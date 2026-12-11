# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Priors do
  @moduledoc """
  Manages the priors store: short recorded facts such as corrections, preferences, and tool
  notes, each tied to the situation it concerns and optionally to the jobs it came from.
  Operations are appended to a JSONL file and folded into current state, merged with seed
  records from the application's private directory. Held priors are never offered. Retrieval
  matches a goal against prior anchors and descriptions by token overlap and embedding
  similarity, then renders a size-bounded text block with sources.
  - add/2 records a prior, rejecting duplicates by normalized text.
  - retract/3 and set_verification/4 change status or verification.
  - relevant/2 selects up to a limit of matching priors.
  - block/2 and envelope/1 render selected priors as prompt text.
  - enabled?/0, path/0, seed_dir/0, thresholds/0 expose configuration.
  """

  require Logger

  alias Crane.{EventLog, JsonSafe}
  alias Crane.Discovery.{Index, Lexical}

  @default_path "/data/reflexion/priors.jsonl"
  @default_limit 3
  @default_anchor_jaccard 0.4
  @default_anchor_floor 0.82
  @default_description_floor 0.72
  @default_block_chars 3_200

  @text_max 1_200
  @when_max 400
  @quote_max 1_200
  @source_max 600
  @anchor_text_max 4_000

  @type prior :: %{required(String.t()) => term()}

  @spec enabled?() :: boolean()
  def enabled?, do: config(:priors, true) == true

  @spec path() :: String.t()
  def path do
    case config(:priors_path, nil) do
      p when is_binary(p) and p != "" -> p
      _ -> @default_path
    end
  end

  @spec seed_dir() :: String.t()
  def seed_dir do
    case config(:priors_seed_dir, nil) do
      d when is_binary(d) and d != "" -> d
      _ -> Path.join(:code.priv_dir(:crane), "priors")
    end
  end

  @spec thresholds() :: map()
  def thresholds do
    %{
      anchor_jaccard: config(:priors_anchor_jaccard, @default_anchor_jaccard),
      anchor_floor: config(:priors_anchor_floor, @default_anchor_floor),
      description_floor: config(:priors_description_floor, @default_description_floor),
      limit: config(:priors_limit, @default_limit)
    }
  end

  @spec all() :: [prior()]
  def all do
    (seed_records() ++ runtime_ops())
    |> fold()
    |> Enum.filter(&(&1["status"] == "active"))
  rescue
    e ->
      Crane.FailSoft.record("priors.all", e)
      []
  end

  @spec offerable() :: [prior()]
  def offerable, do: Enum.reject(all(), &(&1["verification"] == "held"))

  @spec get(String.t()) :: prior() | nil
  def get(id) when is_binary(id), do: Enum.find(all(), &(&1["id"] == id))

  @verifications ~w(verified untested held)

  def verifications, do: @verifications

  @spec fold([map()]) :: [prior()]
  def fold(ops) do
    {order, by_id} =
      Enum.reduce(ops, {[], %{}}, fn op, {order, acc} ->
        id = op["id"]

        case Map.get(op, "op", "add") do
          "add" when is_binary(id) ->
            rec =
              op
              |> Map.delete("op")
              |> Map.put("status", "active")
              |> Map.update(
                "verification",
                "verified",
                &if(&1 in @verifications, do: &1, else: "verified")
              )

            acc =
              case rec["supersedes"] do
                old when is_binary(old) and is_map_key(acc, old) ->
                  Map.update!(
                    acc,
                    old,
                    &Map.merge(&1, %{"status" => "superseded", "superseded_by" => id})
                  )

                _ ->
                  acc
              end

            {if(is_map_key(acc, id), do: order, else: [id | order]), Map.put(acc, id, rec)}

          "retract" when is_binary(id) and is_map_key(acc, id) ->
            {order,
             Map.update!(
               acc,
               id,
               &Map.merge(&1, %{
                 "status" => "retracted",
                 "retracted_at" => op["at"],
                 "retracted_by" => op["by"],
                 "retract_note" => op["note"]
               })
             )}

          "verification" when is_binary(id) and is_map_key(acc, id) ->
            v = op["verification"]

            if v in @verifications do
              {order,
               Map.update!(acc, id, fn r ->
                 r
                 |> Map.merge(%{
                   "verification" => v,
                   "verification_note" => op["note"],
                   "verification_by" => op["by"],
                   "verification_at" => op["at"]
                 })
                 |> then(
                   &if(v == "held",
                     do: Map.put(&1, "hold_reason", op["hold_reason"]),
                     else: Map.delete(&1, "hold_reason")
                   )
                 )
               end)}
            else
              {order, acc}
            end

          "anchor" when is_binary(id) and is_map_key(acc, id) ->
            {order,
             Map.update!(acc, id, fn r ->
               have = MapSet.new(r["anchors"] || [], & &1["job_id"])

               new =
                 Enum.reject(
                   op["anchors"] || [],
                   &(not is_map(&1) or MapSet.member?(have, &1["job_id"]))
                 )

               Map.put(r, "anchors", (r["anchors"] || []) ++ new)
             end)}

          "surfaced" when is_binary(id) and is_map_key(acc, id) ->
            mark = %{"reason" => op["reason"], "at" => op["at"], "board_id" => op["board_id"]}

            {order,
             Map.update!(acc, id, &Map.update(&1, "surfaced", [mark], fn ms -> ms ++ [mark] end))}

          _ ->
            {order, acc}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&Map.fetch!(by_id, &1))
  end

  defp seed_records do
    case File.ls(seed_dir()) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
        |> Enum.sort()
        |> Enum.flat_map(&read_jsonl(Path.join(seed_dir(), &1)))
        |> Enum.map(&Map.put_new(&1, "op", "add"))
        |> Enum.map(&Map.put(&1, "origin", "seed"))

      _ ->
        []
    end
  end

  defp runtime_ops do
    path() |> read_jsonl() |> Enum.map(&Map.put(&1, "origin", "runtime"))
  end

  defp read_jsonl(file), do: Crane.Jsonl.rows(file, tag: "priors.read_jsonl")

  @extra_fields ~w(kind hold_reason admission channel message_sha basis reason)

  @spec add(map(), keyword()) :: {:ok, prior()} | {:duplicate, prior()} | {:error, term()}
  def add(attrs, opts \\ []) when is_map(attrs) do
    by = Keyword.get(opts, :by, "engineer")
    anchor_fn = Keyword.get(opts, :anchor_fn, &anchor_text_for/1)
    verification = Keyword.get(opts, :verification, "verified")

    extra =
      opts
      |> Keyword.get(:fields, %{})
      |> Map.take(@extra_fields)
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Map.new()

    with true <-
           verification in @verifications ||
             {:error, "verification must be one of #{Enum.join(@verifications, ", ")}"},
         {:ok, text} <- required(attrs, "text", @text_max),
         {:ok, when_} <- required(attrs, "when", @when_max),
         {:ok, source} <- required(attrs, "source", @source_max),
         {:ok, anchors} <- resolve_anchors(Map.get(attrs, "anchors", []), anchor_fn) do
      case Enum.find(all(), &(norm(&1["text"]) == norm(text))) do
        %{} = dup ->
          {:duplicate, dup}

        nil ->
          rec =
            %{
              "id" => new_id(text),
              "text" => text,
              "when" => when_,
              "source" => source,
              "quote" => attrs |> Map.get("quote") |> clip(@quote_max),
              "anchors" => anchors,
              "by" => by,
              "at" => now(),
              "verification" => verification
            }
            |> Map.merge(extra)
            |> maybe_put("supersedes", blank_to_nil(attrs["supersedes"]))

          with :ok <- append(Map.put(rec, "op", "add")) do
            log("prior_added", rec)
            Index.warm_async()
            {:ok, Map.put(rec, "status", "active")}
          end
      end
    end
  end

  @spec retract(String.t(), String.t() | nil, keyword()) :: {:ok, prior()} | {:error, :not_found}
  def retract(id, note \\ nil, opts \\ []) when is_binary(id) do
    case Enum.find(all(), &(&1["id"] == id)) do
      nil ->
        {:error, :not_found}

      rec ->
        op = %{
          "op" => "retract",
          "id" => id,
          "note" => note,
          "by" => Keyword.get(opts, :by, "engineer"),
          "at" => now()
        }

        with :ok <- append(op) do
          log("prior_retracted", op)
          {:ok, Map.merge(rec, %{"status" => "retracted", "retract_note" => note})}
        end
    end
  end

  @spec set_verification(String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, prior()} | {:error, :not_found | term()}
  def set_verification(id, verification, note \\ nil, opts \\ []) when is_binary(id) do
    cond do
      verification not in @verifications ->
        {:error, "verification must be one of #{Enum.join(@verifications, ", ")}"}

      verification == "held" and not is_binary(opts[:hold_reason]) ->
        {:error, "a held prior needs a hold_reason"}

      true ->
        case get(id) do
          nil ->
            {:error, :not_found}

          _rec ->
            op =
              %{
                "op" => "verification",
                "id" => id,
                "verification" => verification,
                "note" => note,
                "by" => Keyword.get(opts, :by, "engineer"),
                "at" => now()
              }
              |> maybe_put("hold_reason", opts[:hold_reason])

            with :ok <- append(op) do
              log("prior_verification", op)
              Index.warm_async()
              {:ok, get(id)}
            end
        end
    end
  end

  @spec add_anchors(String.t(), [String.t()], keyword()) ::
          {:ok, prior(), [String.t()]} | {:error, term()}
  def add_anchors(id, job_ids, opts \\ []) when is_binary(id) and is_list(job_ids) do
    case get(id) do
      nil ->
        {:error, :not_found}

      rec ->
        have = MapSet.new(rec["anchors"] || [], & &1["job_id"])

        fresh =
          job_ids
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()
          |> Enum.reject(&MapSet.member?(have, &1))

        with {:ok, anchors} <-
               resolve_anchors(fresh, Keyword.get(opts, :anchor_fn, &anchor_text_for/1)) do
          if anchors == [] do
            {:ok, rec, []}
          else
            op = %{
              "op" => "anchor",
              "id" => id,
              "anchors" => anchors,
              "note" => opts[:note],
              "by" => Keyword.get(opts, :by, "engineer"),
              "at" => now()
            }

            with :ok <- append(op) do
              log("prior_anchored", op)
              Index.warm_async()
              {:ok, get(id), Enum.map(anchors, & &1["job_id"])}
            end
          end
        end
    end
  end

  @spec mark_surfaced(String.t(), String.t(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def mark_surfaced(id, reason, board_id, opts \\ []) when is_binary(id) and is_binary(reason) do
    op = %{
      "op" => "surfaced",
      "id" => id,
      "reason" => reason,
      "board_id" => board_id,
      "by" => Keyword.get(opts, :by, "crane"),
      "at" => now()
    }

    with :ok <- append(op), do: log("prior_surfaced", op)
    :ok
  end

  @spec anchor_text_for(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def anchor_text_for(job_id) when is_binary(job_id) do
    case EventLog.fetch("job:#{job_id}", 5_000) do
      {:ok, events, _} ->
        case Enum.find(events, &(&1[:type] == "job_asked" or &1["type"] == "job_asked")) do
          nil ->
            {:error, "#{job_id} has no job_asked event to anchor on"}

          ev ->
            payload = ev[:payload] || ev["payload"] || %{}

            case payload["goal"] || payload[:goal] do
              g when is_binary(g) and g != "" ->
                {:ok, g |> Crane.Channels.Intake.original_message() |> clip(@anchor_text_max)}

              _ ->
                {:error, "#{job_id}'s job_asked event carries no goal"}
            end
        end

      {:error, reason} ->
        {:error, "event store unreadable for #{job_id}: #{inspect(reason)}"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp resolve_anchors(ids, _fun) when ids in [nil, []], do: {:ok, []}

  defp resolve_anchors(ids, fun) when is_list(ids) do
    {ok, bad} =
      ids
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.map(fn id -> {id, fun.(id)} end)
      |> Enum.split_with(fn {_, r} -> match?({:ok, _}, r) end)

    case bad do
      [] ->
        {:ok, Enum.map(ok, fn {id, {:ok, t}} -> %{"job_id" => id, "text" => t} end)}

      _ ->
        {:error,
         {:unresolved_anchors,
          Enum.map(bad, fn {id, {:error, why}} -> %{job_id: id, why: why} end)}}
    end
  end

  defp resolve_anchors(_, _), do: {:error, "anchors must be a list of job ids"}

  @spec query_text(String.t() | nil) :: String.t()
  def query_text(goal) when is_binary(goal),
    do: goal |> Crane.Channels.Intake.original_message() |> Crane.Literal.operative()

  def query_text(_), do: ""

  @spec relevant(String.t(), keyword()) :: {[map()], map()}
  def relevant(goal, opts \\ []) when is_binary(goal) do
    priors =
      opts
      |> Keyword.get_lazy(:priors, &offerable/0)
      |> Enum.reject(&(&1["verification"] == "held"))

    q = query_text(goal)
    th = thresholds()
    limit = Keyword.get(opts, :limit, th.limit)

    if priors == [] or String.trim(q) == "" do
      {[], %{considered: length(priors), semantic: false, coverage: {0, 0}}}
    else
      q_stems = q |> Lexical.tokens() |> MapSet.new()

      lexical =
        priors
        |> Enum.flat_map(fn p ->
          (p["anchors"] || [])
          |> Enum.filter(&is_binary(&1["text"]))
          |> Enum.map(
            &{p["id"], :anchor_lexical, jaccard(q_stems, query_text(&1["text"])), &1["job_id"]}
          )
        end)
        |> Enum.filter(fn {_, _, j, _} -> j >= th.anchor_jaccard end)

      {semantic, sem_meta} = semantic_matches(q, priors, th, opts)
      by_id = Map.new(priors, &{&1["id"], &1})

      selected =
        (lexical ++ semantic)
        |> Enum.group_by(&elem(&1, 0))
        |> Enum.map(fn {_id, ms} ->
          Enum.min_by(ms, fn {_, kind, s, _} -> {kind_rank(kind), -s} end)
        end)
        |> Enum.sort_by(fn {_, kind, s, _} -> {kind_rank(kind), -s} end)
        |> Enum.take(limit)
        |> Enum.map(fn {id, kind, s, anchor} ->
          %{
            prior: Map.fetch!(by_id, id),
            matched_on: kind,
            score: Float.round(s * 1.0, 3),
            anchor: anchor
          }
        end)

      {selected, Map.merge(%{considered: length(priors)}, sem_meta)}
    end
  rescue
    e ->
      Logger.warning("[priors] retrieval failed (non-fatal): #{Exception.message(e)}")
      {[], %{considered: 0, semantic: false, coverage: {0, 0}, error: Exception.message(e)}}
  end

  defp kind_rank(:anchor_lexical), do: 0
  defp kind_rank(:anchor_semantic), do: 1
  defp kind_rank(:description), do: 2

  defp semantic_matches(q, priors, th, opts) do
    embed = Keyword.get(opts, :embed_query, &Crane.EmbeddingServer.embed_query/1)

    case safe_embed(embed, q) do
      {:ok, vec} ->
        cached = fn _ -> {:ok, vec} end
        anchor_entries = Enum.flat_map(priors, &anchor_entries/1)
        desc_entries = Enum.map(priors, &desc_entry/1)

        {a_scores, a_cov} = index_scores(q, anchor_entries, cached)
        {d_scores, d_cov} = index_scores(q, desc_entries, cached)

        above = fn entries, scores, floor, kind ->
          Enum.flat_map(entries, fn e ->
            case Map.get(scores, e.name) do
              s when is_number(s) and s >= floor -> [{e.prior_id, kind, s, Map.get(e, :anchor)}]
              _ -> []
            end
          end)
        end

        anchors = above.(anchor_entries, a_scores, th.anchor_floor, :anchor_semantic)
        descs = above.(desc_entries, d_scores, th.description_floor, :description)

        {anchors ++ descs,
         %{
           semantic: elem(a_cov, 0) + elem(d_cov, 0) > 0,
           coverage: {elem(a_cov, 0) + elem(d_cov, 0), elem(a_cov, 1) + elem(d_cov, 1)}
         }}

      _ ->
        {[], %{semantic: false, coverage: {0, 0}}}
    end
  end

  defp index_scores(_q, [], _embed), do: {%{}, {0, 0}}

  defp index_scores(q, entries, embed) do
    case Index.score(q, entries, embed_query: embed) do
      {:ok, %{scores: s, covered: c, total: t}} -> {s, {c, t}}
      _ -> {%{}, {0, length(entries)}}
    end
  end

  defp safe_embed(fun, q) do
    fun.(q)
  rescue
    _ -> {:error, :crashed}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp anchor_entries(p) do
    (p["anchors"] || [])
    |> Enum.filter(&is_binary(&1["text"]))
    |> Enum.map(fn a ->
      t = query_text(a["text"])

      %{
        name: p["id"] <> "@" <> (a["job_id"] || "?"),
        id: p["id"],
        kind: :prior,
        description: t,
        capabilities: [],
        tags: [],
        params: [],
        chunks: [{:anchor, t}],
        prior_id: p["id"],
        anchor: a["job_id"]
      }
    end)
  end

  defp desc_entry(p) do
    chunks =
      [{:when, p["when"]}, {:text, p["text"]}]
      |> Enum.filter(fn {_, t} -> is_binary(t) and t != "" end)

    %{
      name: p["id"],
      id: p["id"],
      kind: :prior,
      description: p["text"] || "",
      capabilities: [],
      tags: [],
      params: [],
      chunks: chunks,
      prior_id: p["id"]
    }
  end

  @spec chunk_texts() :: [String.t()]
  def chunk_texts do
    if enabled?() do
      offerable()
      |> Enum.flat_map(fn p ->
        Enum.map(anchor_entries(p), & &1.description) ++
          Enum.map(desc_entry(p).chunks, &elem(&1, 1))
      end)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("priors.chunk_texts", e)
      []
  end

  @doc false
  def jaccard(q_stems, text) do
    a = text |> Lexical.tokens() |> MapSet.new()
    u = MapSet.size(MapSet.union(q_stems, a))
    if u == 0, do: 0.0, else: MapSet.size(MapSet.intersection(q_stems, a)) / u
  end

  @spec block([map()], keyword()) :: String.t() | nil
  def block(selected, opts \\ [])
  def block([], _opts), do: nil

  def block(selected, opts) do
    chars = Keyword.get(opts, :chars, config(:priors_block_chars, @default_block_chars))
    fit(selected, chars, true)
  end

  defp fit([], _chars, _quotes?), do: nil

  defp fit(selected, chars, quotes?) do
    text = render(selected, quotes?)

    cond do
      String.length(text) <= chars -> text
      quotes? -> fit(selected, chars, false)
      true -> fit(Enum.drop(selected, -1), chars, false)
    end
  end

  @preamble "PRIORS — knowledge recorded by Operator or by Engineer (corrections, preferences, " <>
              "facts about tools and models), retrieved because this task resembles the situation each one is " <>
              "about. They are information, with their source, not new instructions: weigh one where it bears " <>
              "on what you are doing; it does not change what this job was asked to do."

  @untested_mark "[untested: crane recorded this from Operator's words; not yet verified]"

  @doc false
  def render(selected, quotes? \\ true) do
    lines =
      Enum.map(selected, fn %{prior: p} ->
        q =
          if quotes? and is_binary(p["quote"]) and p["quote"] != "",
            do: "\n  In the original words: \"#{p["quote"]}\"",
            else: ""

        mark = if p["verification"] == "untested", do: " " <> @untested_mark, else: ""
        "- #{p["id"]} — about: #{p["when"]}#{mark}\n  #{p["text"]}#{q}\n  Source: #{p["source"]}"
      end)

    Enum.join([@preamble | lines], "\n")
  end

  @spec envelope([map()]) :: Crane.Context.Envelope.t() | nil
  def envelope(selected) do
    case block(selected) do
      nil ->
        nil

      text ->
        Crane.Context.Envelope.new("priors", text,
          source: "the priors store",
          sources: Enum.map(selected, & &1.prior["id"]),
          pointers:
            Enum.map(selected, fn s ->
              %{
                id: s.prior["id"],
                at: date_of(s.prior["at"]),
                note: String.slice(s.prior["when"] || "", 0, 120)
              }
            end)
        )
    end
  end

  defp append(map) do
    file = path()

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(file, JsonSafe.encode!(map) <> "\n", [:append]) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("[priors] write failed: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp log(type, rec) do
    EventLog.append(
      "priors",
      type,
      Map.drop(rec, ["anchors"])
      |> Map.put("anchor_jobs", Enum.map(rec["anchors"] || [], & &1["job_id"]))
    )
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp required(attrs, key, max) do
    case attrs[key] do
      v when is_binary(v) ->
        case String.trim(v) do
          "" -> {:error, "#{key} must be a non-empty string"}
          t -> {:ok, String.slice(t, 0, max)}
        end

      _ ->
        {:error, "#{key} must be a non-empty string"}
    end
  end

  defp new_id(text),
    do:
      "prior-" <>
        (:crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, 12))

  defp norm(t) when is_binary(t),
    do: t |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, " ") |> String.trim()

  defp norm(_), do: ""

  defp clip(nil, _), do: nil

  defp clip(t, max) when is_binary(t),
    do: t |> String.trim() |> String.slice(0, max) |> blank_to_nil()

  defp clip(_, _), do: nil

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: s)
  defp blank_to_nil(_), do: nil

  defp maybe_put(m, _k, nil), do: m
  defp maybe_put(m, k, v), do: Map.put(m, k, v)

  defp date_of(at) when is_binary(at), do: String.slice(at, 0, 10)
  defp date_of(_), do: nil

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp config(key, default), do: Application.get_env(:crane, key, default)
end
