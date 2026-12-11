# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ActorNotebook do
  @moduledoc """
  Keeps a per-actor notebook of lessons, problems, solutions and todos, stored as a JSONL file
  for each actor. It adds entries with duplicate detection and length limits, changes their
  status through resolve, retract, contest, supersede, expire and update, and reads or fetches
  them. It also builds a size-bounded text block of open entries for an actor's prompt,
  records which entries a job read, and compacts the file. Configuration keys control
  enablement, the storage base path, text and brief lengths, and how many lessons are shown
  whole.
  - add/4: record a new entry, returning a duplicate or schema error where applicable
  - resolve/2 to resolve/4: mark an entry resolved, with an optional note
  - block/3: render open entries into a bounded block for a goal
  - entries/1: list an actor's entries
  - compact/1: rewrite an actor's notebook file
  """

  require Logger

  alias Crane.{ContextBuffer, EventLog, JsonSafe}
  alias Crane.Discovery.{Index, Lexical}
  alias Crane.Retrieval.Fusion

  @kinds ~w(lesson problem solution todo)
  @statusful ~w(problem solution todo)
  @default_text_max 1_500
  @default_brief_chars 140
  @brief_slack 40
  @brief_min_sentence 40
  @note_clip 300
  @goal_clip 90
  @max_read_bytes 512_000
  @compact_after 1_500
  @default_block_chars 3_600
  @limits %{"problem" => 5, "todo" => 5, "solution" => 6, "lesson" => 14}
  @limits_whole %{"problem" => 5, "todo" => 5, "solution" => 3, "lesson" => 5}
  @default_whole_lessons 1
  @default_rotation_share 0.25
  @rotation_alpha 2
  @rotation_window 200
  @block_kinds ~w(problem todo solution lesson)
  @fit_order ~w(lesson solution todo problem)
  @fit_minimums %{"problem" => 1, "todo" => 0, "solution" => 0, "lesson" => 0}
  @max_open_auto 5

  @type entry :: %{String.t() => term()}

  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @spec enabled?() :: boolean()
  def enabled?, do: config(:actor_notebook, true) == true

  @spec base_path() :: String.t()
  def base_path do
    case config(:actor_notebook_path, nil) do
      path when is_binary(path) and path != "" -> path
      _ -> Crane.ExpertiseDirectoryServer.actors_root()
    end
  end

  @spec namespace?(term()) :: boolean()
  def namespace?(id) when is_binary(id) and id != "" do
    safe(id) == id and File.regular?(path_for(id))
  rescue
    _ -> false
  end

  def namespace?(_), do: false

  @spec path_for(String.t()) :: String.t()
  def path_for(actor_id), do: Path.join([base_path(), safe(actor_id), "notebook.jsonl"])

  @spec text_max() :: pos_integer()
  def text_max,
    do: positive(config(:actor_notebook_text_max, @default_text_max), @default_text_max)

  @spec brief_chars() :: pos_integer()
  def brief_chars,
    do: positive(config(:actor_notebook_brief_chars, @default_brief_chars), @default_brief_chars)

  @spec whole_lessons() :: non_neg_integer()
  def whole_lessons do
    case config(:actor_notebook_whole_lessons, @default_whole_lessons) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_whole_lessons
    end
  end

  @spec rotation_share() :: float()
  def rotation_share do
    case config(:actor_notebook_rotation_share, @default_rotation_share) do
      n when is_number(n) and n >= 0 and n <= 0.5 -> n * 1.0
      _ -> @default_rotation_share
    end
  end

  defp positive(n, _default) when is_integer(n) and n > 0, do: n
  defp positive(_n, default), do: default

  defp bound_text(text, meta) do
    max = text_max()
    n = String.length(text)

    cond do
      n <= max ->
        {:ok, text}

      Map.get(meta, :over_long) == :reject ->
        {:error, :schema,
         "text is #{n} characters and a notebook entry holds at most #{max}; nothing was written. " <>
           "Shorten it and keep what it was measured on, or record it as two entries."}

      true ->
        mark = " …[cut: #{n} characters were written, the first #{max} are kept]"
        {:ok, String.slice(text, 0, max) <> mark}
    end
  end

  @spec brief(String.t() | nil, pos_integer()) :: {String.t(), non_neg_integer()}
  def brief(text, max \\ brief_chars())

  def brief(text, max) when is_binary(text) and is_integer(max) and max > 0 do
    flat = text |> String.replace(~r/\s+/u, " ") |> String.trim()
    n = String.length(flat)

    if n <= max + @brief_slack do
      {flat, 0}
    else
      head = String.slice(flat, 0, max)

      case first_sentence(head) do
        nil ->
          kept = word_cut(head, max)
          {kept <> "…", n - String.length(kept)}

        sentence ->
          {sentence, n - String.length(sentence)}
      end
    end
  end

  def brief(_text, _max), do: {"", 0}

  defp first_sentence(head) do
    ~r/[.!?](?= )/u
    |> Regex.scan(head, return: :index)
    |> Enum.find_value(fn [{byte_at, byte_len}] ->
      sentence = binary_part(head, 0, byte_at + byte_len)
      if String.length(sentence) >= @brief_min_sentence, do: sentence
    end)
  end

  defp word_cut(head, max) do
    cut =
      case :binary.matches(head, " ") do
        [] -> nil
        spaces -> spaces |> List.last() |> elem(0)
      end

    kept = if cut, do: binary_part(head, 0, cut), else: head
    if String.length(kept) < div(max * 6, 10), do: head, else: String.trim_trailing(kept)
  end

  @spec add(String.t(), String.t(), String.t(), map()) ::
          {:ok, entry()}
          | {:duplicate, entry()}
          | {:error, :schema, String.t()}
          | {:error, term()}
  def add(actor_id, kind, text, meta \\ %{})

  def add(actor_id, kind, text, meta)
      when is_binary(actor_id) and actor_id != "" and kind in @kinds and is_binary(text) do
    auto? = Map.get(meta, :auto, false) == true
    key = meta |> Map.get(:key) |> blank_to_nil()

    case bound_text(String.trim(text), meta) do
      {:error, :schema, _msg} = refused ->
        refused

      {:ok, ""} ->
        {:error, :schema, "text must be a non-empty string"}

      {:ok, text} ->
        existing = entries(actor_id)

        dup =
          if key do
            Enum.find(
              existing,
              &(&1["kind"] == kind and &1["key"] == key and &1["status"] == "open")
            )
          else
            Enum.find(
              existing,
              &(&1["kind"] == kind and &1["status"] == "open" and same_text?(&1["text"], text))
            )
          end

        cond do
          dup ->
            {:duplicate, dup}

          auto? and kind == "problem" and
              Enum.count(
                existing,
                &(&1["kind"] == "problem" and &1["auto"] == true and &1["status"] == "open")
              ) >=
                @max_open_auto ->
            if Map.get(meta, :__post_evict) do
              {:error, :capped}
            else
              case evict_oldest_auto(actor_id, existing) do
                :evicted -> add(actor_id, kind, text, Map.put(meta, :__post_evict, true))
                :none -> {:error, :capped}
              end
            end

          true ->
            now = now()

            entry = %{
              "id" => new_id(actor_id, kind, text, now),
              "kind" => kind,
              "text" => text,
              "status" => "open",
              "at" => now,
              "job_id" => Map.get(meta, :job_id),
              "by" => Map.get(meta, :by) || actor_id,
              "tags" => meta |> Map.get(:tags, []) |> normalize_tags(),
              "key" => key,
              "auto" => auto?
            }

            entry =
              case meta |> Map.get(:supersedes) |> blank_to_nil() do
                nil -> entry
                old -> Map.put(entry, "supersedes", old)
              end

            with :ok <- append_line(actor_id, Map.put(entry, "op", "add")) do
              log("notebook_added", actor_id, entry)
              maybe_compact(actor_id)

              if kind == "lesson" and not auto? and entry["by"] == actor_id,
                do: Crane.MemoryContradiction.after_lesson(actor_id, entry)

              {:ok, entry}
            end
        end
    end
  end

  def add(_actor_id, kind, _text, _meta) when kind not in @kinds,
    do: {:error, :schema, "kind must be one of #{Enum.join(@kinds, ", ")}"}

  def add(_actor_id, _kind, _text, _meta),
    do: {:error, :schema, "actor_id and text must be strings"}

  defp evict_oldest_auto(actor_id, existing) do
    case Enum.find(
           existing,
           &(&1["kind"] == "problem" and &1["auto"] == true and &1["status"] == "open")
         ) do
      nil ->
        :none

      oldest ->
        case resolve(
               actor_id,
               oldest["id"],
               "evicted: #{@max_open_auto} open auto problems and a newer one arrived",
               %{by: "system"}
             ) do
          {:ok, resolved} ->
            log("notebook_evicted", actor_id, resolved)
            :evicted

          _ ->
            :none
        end
    end
  rescue
    _ -> :none
  end

  @spec resolve(String.t(), String.t(), String.t() | nil, map()) ::
          {:ok, entry()} | {:error, :not_found | :already_resolved | :not_resolvable}
  def resolve(actor_id, id, note \\ nil, meta \\ %{})
      when is_binary(actor_id) and is_binary(id) do
    case Enum.find(entries(actor_id), &(&1["id"] == id)) do
      nil ->
        {:error, :not_found}

      %{"kind" => kind} when kind not in @statusful ->
        {:error, :not_resolvable}

      %{"status" => "resolved"} ->
        {:error, :already_resolved}

      entry ->
        op = %{
          "op" => "resolve",
          "id" => id,
          "at" => now(),
          "job_id" => Map.get(meta, :job_id),
          "by" => Map.get(meta, :by) || actor_id,
          "note" => note |> blank_to_nil() |> clip(@note_clip)
        }

        with :ok <- append_line(actor_id, op) do
          resolved = apply_resolve(entry, op)
          log("notebook_resolved", actor_id, resolved)
          {:ok, resolved}
        end
    end
  end

  @spec retract(String.t(), String.t(), String.t() | nil, map()) ::
          {:ok, entry()} | {:error, :not_found | :already_retracted}
  def retract(actor_id, id, note \\ nil, meta \\ %{})
      when is_binary(actor_id) and is_binary(id) do
    case Enum.find(all_entries(actor_id), &(&1["id"] == id)) do
      nil ->
        {:error, :not_found}

      %{"status" => "retracted"} ->
        {:error, :already_retracted}

      entry ->
        op = %{
          "op" => "retract",
          "id" => id,
          "at" => now(),
          "job_id" => Map.get(meta, :job_id),
          "by" => Map.get(meta, :by) || actor_id,
          "note" => note |> blank_to_nil() |> clip(@note_clip)
        }

        with :ok <- append_line(actor_id, op) do
          retracted = apply_retract(entry, op)
          log("notebook_retracted", actor_id, retracted)
          {:ok, retracted}
        end
    end
  end

  @spec contest(String.t(), String.t(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def contest(actor_id, id, other_id, why \\ nil)
      when is_binary(actor_id) and is_binary(id) and is_binary(other_id) do
    at = now()
    why = why |> blank_to_nil() |> clip(@note_clip)

    Enum.reduce_while([{id, other_id}, {other_id, id}], :ok, fn {a, b}, :ok ->
      op = %{"op" => "contest", "id" => a, "with" => b, "why" => why, "at" => at}

      case append_line(actor_id, op) do
        :ok ->
          log("notebook_contested", actor_id, op)
          {:cont, :ok}

        err ->
          {:halt, err}
      end
    end)
  rescue
    e -> {:error, Exception.message(e)}
  end

  @spec supersede(String.t(), String.t(), String.t() | nil, String.t() | nil, map()) ::
          {:ok, entry()} | {:error, :not_found | :already_retracted | :already_superseded}
  def supersede(actor_id, id, superseded_by, note \\ nil, meta \\ %{})
      when is_binary(actor_id) and is_binary(id) do
    case Enum.find(all_entries(actor_id), &(&1["id"] == id)) do
      nil ->
        {:error, :not_found}

      %{"status" => "retracted"} ->
        {:error, :already_retracted}

      %{"status" => "superseded"} ->
        {:error, :already_superseded}

      %{"status" => "expired"} ->
        {:error, :already_expired}

      entry ->
        op = %{
          "op" => "supersede",
          "id" => id,
          "by_id" => superseded_by,
          "at" => now(),
          "job_id" => Map.get(meta, :job_id),
          "by" => Map.get(meta, :by) || actor_id,
          "note" => note |> blank_to_nil() |> clip(@note_clip)
        }

        with :ok <- append_line(actor_id, op) do
          superseded = apply_supersede(entry, op)
          log("notebook_superseded", actor_id, superseded)
          {:ok, superseded}
        end
    end
  end

  @spec expire(String.t(), String.t(), String.t() | nil, map()) ::
          {:ok, entry()}
          | {:error, :not_found | :already_retracted | :already_superseded | :already_expired}
  def expire(actor_id, id, note \\ nil, meta \\ %{}) when is_binary(actor_id) and is_binary(id) do
    case Enum.find(all_entries(actor_id), &(&1["id"] == id)) do
      nil ->
        {:error, :not_found}

      %{"status" => status} when status in ["retracted", "superseded", "expired"] ->
        {:error, :"already_#{status}"}

      entry ->
        op = %{
          "op" => "expire",
          "id" => id,
          "at" => now(),
          "job_id" => Map.get(meta, :job_id),
          "by" => Map.get(meta, :by) || actor_id,
          "note" => note |> blank_to_nil() |> clip(@note_clip)
        }

        with :ok <- append_line(actor_id, op) do
          expired = apply_expire(entry, op)
          log("notebook_expired", actor_id, expired)
          {:ok, expired}
        end
    end
  end

  @spec update(String.t(), String.t(), String.t(), String.t(), map()) ::
          {:ok, entry(), entry()}
          | {:duplicate, entry()}
          | {:error, term()}
          | {:error, :schema, String.t()}
  def update(actor_id, kind, text, old_id, meta \\ %{})
      when is_binary(actor_id) and is_binary(text) and is_binary(old_id) do
    case Enum.find(all_entries(actor_id), &(&1["id"] == old_id)) do
      nil ->
        {:error, :not_found}

      %{"status" => status} when status in ["retracted", "superseded", "expired"] ->
        {:error, :"already_#{status}"}

      _old ->
        case add(actor_id, kind, text, Map.put(meta, :supersedes, old_id)) do
          {:ok, new_entry} -> finish_update(actor_id, new_entry, old_id, meta)
          {:duplicate, %{"id" => ^old_id} = same} -> {:duplicate, same}
          {:duplicate, existing} -> finish_update(actor_id, existing, old_id, meta)
          other -> other
        end
    end
  end

  defp finish_update(actor_id, new_entry, old_id, meta) do
    case supersede(
           actor_id,
           old_id,
           new_entry["id"],
           "updated: replaced by #{new_entry["id"]}",
           meta
         ) do
      {:ok, old} -> {:ok, new_entry, old}
      {:error, reason} -> {:error, {:superseded_write_failed, reason, new_entry["id"]}}
    end
  end

  @spec dedupe_lessons(String.t(), String.t()) ::
          {:ok, %{groups: non_neg_integer(), superseded: non_neg_integer()}}
  def dedupe_lessons(actor_id, by \\ "memory_reconciler") when is_binary(actor_id) do
    groups =
      actor_id
      |> entries()
      |> Enum.filter(&(&1["kind"] in ["lesson", "solution"] and &1["status"] == "open"))
      |> Enum.group_by(fn e -> {e["kind"], text_tokens(e["text"] || "")} end)
      |> Map.values()
      |> Enum.filter(&(length(&1) > 1))

    superseded =
      Enum.reduce(groups, 0, fn copies, acc ->
        survivor = List.last(copies)

        copies
        |> Enum.drop(-1)
        |> Enum.reduce(acc, fn old, n ->
          case supersede(actor_id, old["id"], survivor["id"], "duplicate of #{survivor["id"]}", %{
                 by: by
               }) do
            {:ok, _} -> n + 1
            _ -> n
          end
        end)
      end)

    {:ok, %{groups: length(groups), superseded: superseded}}
  end

  @spec actors_with_notebooks() :: [String.t()]
  def actors_with_notebooks do
    base = base_path()

    case File.ls(base) do
      {:ok, dirs} ->
        dirs
        |> Enum.filter(&File.regular?(Path.join([base, &1, "notebook.jsonl"])))
        |> Enum.sort()

      _ ->
        []
    end
  rescue
    e ->
      Crane.FailSoft.record("actor_notebook.actors_with_notebooks", e)
      []
  end

  @spec entries(String.t()) :: [entry()]
  def entries(actor_id) when is_binary(actor_id) do
    actor_id |> all_entries() |> Enum.reject(&inactive?/1)
  end

  def entries(_), do: []

  defp all_entries(actor_id) do
    actor_id |> path_for() |> read_ops() |> fold()
  rescue
    e ->
      Crane.FailSoft.record("actor_notebook.all_entries", e)
      []
  end

  defp retracted?(entry), do: entry["status"] == "retracted"
  defp superseded?(entry), do: entry["status"] == "superseded"
  defp expired?(entry), do: entry["status"] == "expired"
  defp inactive?(entry), do: retracted?(entry) or superseded?(entry) or expired?(entry)

  @spec fetch(String.t(), [String.t()]) :: [entry()]
  def fetch(actor_id, ids) when is_binary(actor_id) and is_list(ids) do
    by_id = actor_id |> all_entries() |> Map.new(&{&1["id"], &1})
    for id <- ids, e = by_id[id], do: e
  end

  def fetch(_actor_id, _ids), do: []

  @spec note_read(String.t() | nil, String.t(), String.t(), [String.t()], [String.t()]) :: :ok
  def note_read(job_id, reader, actor_id, found, missing)
      when is_binary(job_id) and job_id != "" do
    EventLog.append("job:#{job_id}", "notebook_read", %{
      actor_id: actor_id,
      by: reader,
      ids: found,
      not_found: missing
    })

    :ok
  rescue
    e ->
      Crane.FailSoft.record("actor_notebook.note_read", e)
      :ok
  catch
    :exit, _ -> :ok
  end

  def note_read(_job_id, _reader, _actor_id, _held, _absent), do: :ok

  @spec open(String.t(), String.t() | nil) :: [entry()]
  def open(actor_id, kind \\ nil) do
    actor_id
    |> entries()
    |> Enum.filter(&(&1["status"] == "open" and (is_nil(kind) or &1["kind"] == kind)))
    |> Enum.reverse()
  end

  @spec stats(String.t()) :: map()
  def stats(actor_id) do
    all = entries(actor_id)

    %{
      entries: length(all),
      open:
        Map.new(@kinds, fn k ->
          {k, Enum.count(all, &(&1["kind"] == k and &1["status"] == "open"))}
        end),
      resolved: Enum.count(all, &(&1["status"] == "resolved"))
    }
  end

  @spec block(String.t() | nil, String.t(), keyword()) :: {String.t(), map()} | nil
  def block(actor_id, goal, opts \\ [])

  def block(actor_id, goal, opts) when is_binary(actor_id) and actor_id != "" do
    if enabled?() do
      all = entries(actor_id)

      case all do
        [] ->
          nil

        _ ->
          open_of = fn kind ->
            all |> Enum.filter(&(&1["kind"] == kind and &1["status"] == "open")) |> Enum.reverse()
          end

          lessons =
            all |> Enum.filter(&(&1["kind"] == "lesson")) |> Enum.reverse() |> distinct_texts()

          limits = if Keyword.get(opts, :tool_available, true), do: @limits, else: @limits_whole

          orders = %{
            "problem" => open_of.("problem"),
            "todo" => open_of.("todo"),
            "solution" => open_of.("solution"),
            "lesson" =>
              rank_lessons(
                lessons,
                Crane.Channels.Intake.original_message(goal || ""),
                limits["lesson"],
                opts
              )
          }

          if Enum.all?(orders, fn {_k, v} -> v == [] end) do
            nil
          else
            chars =
              Keyword.get(opts, :chars, config(:actor_notebook_block_chars, @default_block_chars))

            {fitted, rotated, rotation} =
              compose(orders, limits, chars, actor_id, goal, all, opts)

            opts = Keyword.put(opts, :rotated, rotated)
            text = render(actor_id, fitted, all, opts)

            stats = %{
              actor_id: actor_id,
              problems: length(fitted["problem"]),
              todos: length(fitted["todo"]),
              solutions: length(fitted["solution"]),
              lessons: length(fitted["lesson"]),
              entries: length(all),
              chars: String.length(text),
              shown: for(kind <- @block_kinds, e <- fitted[kind], do: e["id"]),
              whole:
                for(
                  kind <- @block_kinds,
                  {_line, true, id} <- entry_lines(fitted, kind, live_ids(all), opts),
                  do: id
                ),
              held: held(all),
              rotated:
                for(
                  kind <- @block_kinds,
                  e <- fitted[kind],
                  MapSet.member?(rotated, e["id"]),
                  do: e["id"]
                )
            }

            {text, if(rotation, do: Map.put(stats, :rotation, rotation), else: stats)}
          end
      end
    end
  rescue
    e ->
      Logger.warning("[notebook] block build failed for #{actor_id}: #{Exception.message(e)}")
      nil
  catch
    :exit, _ -> nil
  end

  def block(_actor_id, _goal, _opts), do: nil

  defp compose(orders, limits, chars, actor_id, goal, all, opts) do
    share = rotation_share_for(opts)
    caps = Map.new(orders, fn {k, v} -> {k, min(length(v), limits[k])} end)
    none = MapSet.new()
    plain = fn counts -> Map.new(orders, fn {k, v} -> {k, Enum.take(v, counts[k])} end) end

    fits? = fn sections, ids ->
      String.length(render(actor_id, sections, all, Keyword.put(opts, :rotated, ids))) <= chars
    end

    left_out? =
      Enum.any?(orders, fn {k, v} -> length(v) > caps[k] end) or not fits?.(plain.(caps), none)

    if share > 0 and left_out? do
      {gaps, blocks, source} = shown_history(actor_id, opts)
      seed = Keyword.get(opts, :seed) || {actor_id, goal}
      drawn = Map.new(orders, fn {k, v} -> {k, rotation_order(v, gaps, blocks, {seed, k})} end)

      build = fn counts ->
        Enum.reduce(orders, {%{}, none}, fn {k, order}, {sections, ids} ->
          r = rotation_places(k, counts[k], length(order), share)
          head = Enum.take(order, counts[k] - r)
          head_ids = MapSet.new(head, & &1["id"])
          turn = drawn[k] |> Enum.reject(&MapSet.member?(head_ids, &1["id"])) |> Enum.take(r)
          {Map.put(sections, k, head ++ turn), Enum.reduce(turn, ids, &MapSet.put(&2, &1["id"]))}
        end)
      end

      built_fits? = fn counts ->
        {sections, ids} = build.(counts)
        fits?.(sections, ids)
      end

      kept =
        Map.new(orders, fn {k, v} ->
          keep? = v != [] and :erlang.phash2({seed, k, :kept}, 1_000) < share * 1_000
          {k, if(keep?, do: 1, else: 0)}
        end)

      with_kept =
        fit_counts(
          caps,
          Map.merge(kept, @fit_minimums, fn _k, a, b -> max(a, b) end),
          built_fits?
        )

      counts =
        if built_fits?.(with_kept),
          do: with_kept,
          else: fit_counts(caps, @fit_minimums, built_fits?)

      {sections, ids} = build.(counts)

      {sections, ids,
       %{places: MapSet.size(ids), share: share, history: source, history_blocks: blocks}}
    else
      counts = fit_counts(caps, @fit_minimums, fn counts -> fits?.(plain.(counts), none) end)
      {plain.(counts), none, nil}
    end
  end

  defp rotation_share_for(opts) do
    case Keyword.get(opts, :rotation_share) do
      n when is_number(n) and n >= 0 and n <= 0.5 -> n * 1.0
      _ -> rotation_share()
    end
  end

  defp fit_counts(counts, minimums, fits?) do
    Enum.reduce_while(Stream.cycle(@fit_order), counts, fn kind, acc ->
      cond do
        fits?.(acc) -> {:halt, acc}
        Enum.all?(@fit_order, &(acc[&1] <= minimums[&1])) -> {:halt, acc}
        acc[kind] > minimums[kind] -> {:cont, Map.update!(acc, kind, &(&1 - 1))}
        true -> {:cont, acc}
      end
    end)
  end

  defp rotation_places(_kind, n, held, _share) when n <= 0 or held <= n, do: 0

  defp rotation_places(kind, n, _held, share) do
    r = max(1, round(n * share))
    if kind in ["problem", "lesson"], do: min(r, n - 1), else: min(r, n)
  end

  defp rotation_order(entries, gaps, blocks, seed) do
    state =
      :rand.seed_s(
        :exsss,
        {:erlang.phash2(seed), :erlang.phash2({seed, :b}), :erlang.phash2({seed, :c})}
      )

    {keyed, _state} =
      entries
      |> Enum.sort_by(& &1["id"])
      |> Enum.map_reduce(state, fn e, st ->
        {u, st} = :rand.uniform_s(st)
        weight = :math.pow(Map.get(gaps, e["id"], blocks) + 1, @rotation_alpha)
        {{:math.log(max(u, 1.0e-12)) / weight, e}, st}
      end)

    keyed |> Enum.sort_by(fn {key, e} -> {-key, e["id"]} end) |> Enum.map(&elem(&1, 1))
  end

  defp shown_history(actor_id, opts) do
    {source, result} =
      case Keyword.get(opts, :history) do
        nil -> {"store", shown_gaps(actor_id)}
        fun when is_function(fun, 1) -> {"given", fun.(actor_id)}
        other -> {"given", other}
      end

    case result do
      {:ok, %{gaps: %{} = gaps, blocks: blocks}} when is_integer(blocks) and blocks >= 0 ->
        {gaps, blocks, source}

      %{gaps: %{} = gaps, blocks: blocks} when is_integer(blocks) and blocks >= 0 ->
        {gaps, blocks, source}

      _ ->
        {%{}, 0, "unavailable"}
    end
  rescue
    _ -> {%{}, 0, "unavailable"}
  catch
    _, _ -> {%{}, 0, "unavailable"}
  end

  @spec shown_gaps(String.t()) ::
          {:ok, %{gaps: %{String.t() => non_neg_integer()}, blocks: non_neg_integer()}}
          | {:error, term()}
  def shown_gaps(actor_id) when is_binary(actor_id) do
    sql = """
    SELECT (e.data->'shown')::text
    FROM eventstore.events e
    WHERE e.event_type = 'notebook_injected'
      AND e.data->>'actor_id' = $1
      AND jsonb_typeof(e.data->'shown') = 'array'
    ORDER BY e.created_at DESC
    LIMIT $2
    """

    case Crane.Repo.query(sql, [actor_id, @rotation_window], timeout: 2_000) do
      {:ok, %{rows: rows}} ->
        {:ok, gaps_from_blocks(Enum.map(rows, fn [shown] -> decode_ids(shown) end))}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp decode_ids(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, ids} when is_list(ids) -> Enum.filter(ids, &is_binary/1)
      _ -> []
    end
  end

  defp decode_ids(ids) when is_list(ids), do: Enum.filter(ids, &is_binary/1)
  defp decode_ids(_), do: []

  @spec gaps_from_blocks([[String.t()]]) :: %{
          gaps: %{String.t() => non_neg_integer()},
          blocks: non_neg_integer()
        }
  def gaps_from_blocks(blocks) when is_list(blocks) do
    gaps =
      blocks
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {ids, i}, acc ->
        Enum.reduce(List.wrap(ids), acc, fn id, a -> Map.put_new(a, id, i) end)
      end)

    %{gaps: gaps, blocks: length(blocks)}
  end

  @doc false
  def render(actor_id, sections, all, opts) do
    tool? = Keyword.get(opts, :tool_available, true)

    tool_sentence =
      if tool? do
        "Record new entries with the `notebook` tool (action lesson or todo, with text) and " <>
          "settle one with action resolve and its id. To correct an entry listed here, record the " <>
          "correction with supersedes=<its id>: the old one then leaves this block. " <>
          "Open problems here are recorded by the system."
      else
        "The `notebook` tool is not available on this channel; entries here were recorded by " <>
          "the system or by your jobs on other channels."
      end

    live = live_ids(all)
    lines = Map.new(@block_kinds, &{&1, entry_lines(sections, &1, live, opts)})

    cut? =
      Enum.any?(@block_kinds, fn k ->
        Enum.any?(lines[k], fn {_line, whole?, _id} -> not whole? end)
      end)

    open_sentence =
      if tool? and cut? do
        "An entry ending in (+N) is shown by its opening only, with N more characters left out: " <>
          "read it whole with the `notebook` tool (action read, id <its id>; several ids " <>
          "comma-separated) before you rely on it. "
      else
        ""
      end

    preamble =
      "YOUR NOTEBOOK (#{actor_id}) — entries recorded across earlier jobs run as #{actor_id}, " <>
        "read mechanically at job start. They state what was recorded then, not the present. " <>
        open_sentence <>
        "Open problems and todos were left unresolved by earlier jobs: if this job touches one, " <>
        "act on it or resolve it. #{tool_sentence} Do not invent entries that are not listed."

    held = held(all)
    rotated = Keyword.get(opts, :rotated, MapSet.new())
    in_turn? = fn {_line, _whole?, id} -> MapSet.member?(rotated, id) end

    order = fn kind, base ->
      case {Enum.count(lines[kind], in_turn?), length(lines[kind])} do
        {0, _n} -> base
        {n, n} -> "in rotation"
        {k, _n} -> "#{base}, the last #{k} in rotation"
      end
    end

    {turn, ranked} = Enum.split_with(lines["lesson"], in_turn?)

    parts = [
      section(
        "OPEN PROBLEMS",
        order.("problem", "newest first"),
        lines["problem"],
        held["problem"]
      ),
      section(
        "OPEN TODOS (notes to yourself, not the shared board)",
        order.("todo", "newest first"),
        lines["todo"],
        held["todo"]
      ),
      section(
        "OPEN SOLUTIONS (patterns without a home yet)",
        order.("solution", "newest first"),
        lines["solution"],
        held["solution"]
      ),
      section("LESSONS", "most relevant to this goal", ranked, held["lesson"]),
      rotation_section(turn, held["lesson"] - length(ranked))
    ]

    Enum.join([preamble | Enum.reject(parts, &is_nil/1)], "\n")
  end

  defp live_ids(all), do: MapSet.new(all, & &1["id"])

  defp held(all) do
    open_n = fn kind -> Enum.count(all, &(&1["kind"] == kind and &1["status"] == "open")) end

    %{
      "problem" => open_n.("problem"),
      "todo" => open_n.("todo"),
      "solution" => open_n.("solution"),
      "lesson" => all |> Enum.filter(&(&1["kind"] == "lesson")) |> distinct_texts() |> length()
    }
  end

  defp section(_title, _order, [], _held), do: nil

  defp section(title, order, lines, held) do
    shown = length(lines)
    count = if held > shown, do: " (#{shown} of #{held}, #{order})", else: ""
    title <> count <> ":\n" <> Enum.map_join(lines, "\n", &elem(&1, 0))
  end

  defp rotation_section([], _rest), do: nil

  defp rotation_section(lines, rest) do
    "LESSONS IN ROTATION (#{length(lines)} of the other #{rest}, each listed in turn so none is skipped; " <>
      "not picked for this goal):\n" <>
      Enum.map_join(lines, "\n", &elem(&1, 0))
  end

  defp entry_lines(sections, kind, live, opts) do
    all_whole? = not Keyword.get(opts, :tool_available, true)
    whole_n = if kind == "lesson", do: Keyword.get(opts, :whole_lessons, whole_lessons()), else: 0
    rotated = Keyword.get(opts, :rotated, MapSet.new())

    sections
    |> Map.get(kind, [])
    |> Enum.with_index()
    |> Enum.map(fn {e, i} ->
      if all_whole? or (i < whole_n and not MapSet.member?(rotated, e["id"])) do
        {render_entry(e, live), true, e["id"]}
      else
        {line, left_out} = brief(e["text"] || "")
        when_ = String.slice(e["at"] || "", 0, 10)
        more = if left_out > 0, do: " (+#{left_out})", else: ""

        {"- #{e["id"]} [#{when_}]#{contested_mark(e, live)} #{line}#{more}", left_out == 0,
         e["id"]}
      end
    end)
  end

  defp render_entry(e, live) do
    when_ = String.slice(e["at"] || "", 0, 10)
    src = if e["job_id"], do: ", #{e["job_id"]}", else: ""
    "- #{e["id"]} [#{when_}#{src}]#{contested_mark(e, live)} #{e["text"]}"
  end

  defp contested_mark(e, live) do
    case for(
           %{"with" => other} <- e["contested_by"] || [],
           MapSet.member?(live, other),
           do: other
         ) do
      [] ->
        ""

      others ->
        " (CONTESTED: contradicts #{Enum.join(others, ", ")}; put to Operator, not settled)"
    end
  end

  defp rank_lessons(lessons, _goal, limit, _opts) when length(lessons) <= limit, do: lessons

  defp rank_lessons(lessons, goal, _places, opts) do
    entries = entries_for(lessons)
    by_name = Map.new(entries, &{&1.name, &1.entry})

    semantic =
      case Index.score(goal, entries, Keyword.take(opts, [:embed_query])) do
        {:ok, %{scores: scores}} when map_size(scores) > 0 ->
          scores |> Enum.sort_by(fn {_n, s} -> -s end) |> Enum.map(&elem(&1, 0))

        _ ->
          []
      end

    lexical = goal |> Lexical.rank(entries) |> Enum.map(& &1.entry.name)

    fused = [lexical, semantic] |> Fusion.rrf_ranked() |> Enum.map(&elem(&1, 0))
    recency = Enum.map(entries, & &1.name)

    Enum.map(fused ++ (recency -- fused), &Map.fetch!(by_name, &1))
  rescue
    _ -> lessons
  catch
    :exit, _ -> lessons
  end

  @doc false
  def entries_for(entries) do
    Enum.map(entries, fn e ->
      %{
        name: e["id"],
        id: e["id"],
        kind: :notebook,
        description: e["text"],
        capabilities: [],
        tags: e["tags"] || [],
        params: [],
        chunks: [{:notebook, e["text"]}],
        entry: e
      }
    end)
  end

  @spec chunk_texts() :: [String.t()]
  def chunk_texts do
    if enabled?() do
      base = base_path()

      case File.ls(base) do
        {:ok, dirs} ->
          dirs
          |> Enum.filter(&File.regular?(Path.join([base, &1, "notebook.jsonl"])))
          |> Enum.flat_map(fn dir ->
            Path.join([base, dir, "notebook.jsonl"])
            |> read_ops()
            |> fold()
            |> Enum.reject(&inactive?/1)
            |> Enum.filter(&(&1["kind"] in ["lesson", "solution"]))
            |> Enum.map(& &1["text"])
          end)
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()

        _ ->
          []
      end
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("actor_notebook.chunk_texts", e)
      []
  end

  @spec note_job_outcome(String.t(), map()) ::
          {:noted, entry()} | {:resolved, entry()} | :ignored | :duplicate | :capped
  def note_job_outcome(job_id, principle) when is_binary(job_id) and is_map(principle) do
    meta = job_meta(job_id)
    actor_id = meta[:actor_id]
    goal = meta |> Map.get(:goal) |> original_goal()
    outcome = Map.get(principle, :outcome) || Map.get(principle, "outcome")

    tools =
      (Map.get(principle, :tools) || Map.get(principle, "tools") || [])
      |> Enum.reject(&(&1 == "done"))

    cond do
      not enabled?() or not (is_binary(actor_id) and actor_id != "") or goal == "" ->
        :ignored

      (Map.get(meta, :dialogue) == true or conversation_scoped?(meta)) and
          not Application.get_env(:crane, :notebook_dialogue_auto_problems, false) ->
        :ignored

      outcome in ["unverified", "salvaged", "halted", "blocked", "partial", "contradicted"] and
          tools != [] ->
        key = goal_key(goal)

        case add(actor_id, "problem", outcome_text(outcome, job_id, goal, tools), %{
               job_id: job_id,
               by: "system",
               key: key,
               auto: true,
               tags: ["auto", outcome]
             }) do
          {:ok, entry} -> {:noted, entry}
          {:duplicate, _} -> :duplicate
          {:error, :capped} -> :capped
          _ -> :ignored
        end

      outcome == "success" ->
        key = goal_key(goal)

        case Enum.find(open(actor_id, "problem"), &(&1["auto"] == true and &1["key"] == key)) do
          nil ->
            :ignored

          problem ->
            case resolve(
                   actor_id,
                   problem["id"],
                   "job #{job_id} completed this goal with verification evidence",
                   %{
                     job_id: job_id,
                     by: "system"
                   }
                 ) do
              {:ok, entry} -> {:resolved, entry}
              _ -> :ignored
            end
        end

      true ->
        :ignored
    end
  rescue
    e ->
      Logger.warning("[notebook] note_job_outcome failed for #{job_id}: #{Exception.message(e)}")
      :ignored
  catch
    :exit, _ -> :ignored
  end

  def note_job_outcome(_job_id, _principle), do: :ignored

  defp outcome_text("unverified", job_id, goal, tools) do
    "Job #{job_id} called done with no fresh evidence of completion for: '#{clip(goal, @goal_clip)}' " <>
      "(tools used: #{Enum.join(tools, ", ")}). This is a claim, not a confirmed completion. " <>
      "Next attempt: obtain a tool result that shows the outcome before calling done."
  end

  defp outcome_text("salvaged", job_id, goal, tools) do
    "Job #{job_id} repeated #{Enum.join(tools, ", ")} until the repeat guard halted it, for: " <>
      "'#{clip(goal, @goal_clip)}'. The result was salvaged, not confirmed. Next attempt: when a call " <>
      "returns the same thing twice, change approach instead of calling it again."
  end

  defp outcome_text("blocked", job_id, goal, tools) do
    "Job #{job_id} reported it could not complete: '#{clip(goal, @goal_clip)}' (tools used: " <>
      "#{Enum.join(tools, ", ")}); its result says why. Next attempt: check whether the block " <>
      "still holds before repeating the conclusion — a denied tool may have a mandate route, " <>
      "and a missing one may be findable under another name."
  end

  defp outcome_text("contradicted", job_id, goal, tools) do
    "Job #{job_id} reported it could not complete: '#{clip(goal, @goal_clip)}' (tools used: " <>
      "#{Enum.join(tools, ", ")}) — but its own record contradicted the report: the denied " <>
      "capability succeeded in that job or was available and untried. The report was false. " <>
      "Next attempt: use the tool and report what it actually did; do not repeat the denial."
  end

  defp outcome_text("partial", job_id, goal, tools) do
    "Job #{job_id} finished only part of: '#{clip(goal, @goal_clip)}' (tools used: " <>
      "#{Enum.join(tools, ", ")}); its result says which part is not done. Next attempt: " <>
      "start from what is missing, not from the beginning."
  end

  defp outcome_text("halted", job_id, goal, tools) do
    "Job #{job_id} exhausted its step budget on: '#{clip(goal, @goal_clip)}' (tools used: " <>
      "#{Enum.join(tools, ", ")}). Next attempt: a shorter sequence, or delegate the part that ran long."
  end

  @doc false
  def original_goal(nil), do: ""

  def original_goal(goal) when is_binary(goal) do
    case String.split(goal, "[Original message]\n", parts: 2) do
      [_, original] -> String.trim(original)
      [only] -> String.trim(only)
    end
  end

  def original_goal(_), do: ""

  @doc false
  def goal_key(goal) do
    normalized = goal |> String.downcase() |> String.replace(~r/\s+/, " ") |> String.trim()

    "goal:" <>
      (:crypto.hash(:sha256, normalized) |> Base.encode16(case: :lower) |> binary_part(0, 12))
  end

  defp append_line(actor_id, map) do
    path = path_for(actor_id)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, JsonSafe.encode!(map) <> "\n", [:append]) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("[notebook] write failed for #{actor_id}: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp read_ops(path) do
    case File.stat(path) do
      {:ok, %{size: size}} ->
        offset = max(size - @max_read_bytes, 0)

        path
        |> read_from(offset)
        |> String.split("\n", trim: true)
        |> then(fn lines -> if offset > 0, do: Enum.drop(lines, 1), else: lines end)
        |> Crane.Jsonl.rows_of(
          tag: "actor_notebook.read_ops",
          file: path,
          accept: &match?(%{"op" => _}, &1)
        )

      _ ->
        []
    end
  end

  defp read_from(path, 0), do: File.read!(path)

  defp read_from(path, offset) do
    {:ok, fd} = :file.open(path, [:read, :binary])

    try do
      {:ok, data} = :file.pread(fd, offset, @max_read_bytes + 1)
      data
    after
      :file.close(fd)
    end
  end

  defp fold(ops) do
    {by_id, order} =
      Enum.reduce(ops, {%{}, []}, fn
        %{"op" => "add", "id" => id} = op, {acc, order} when is_binary(id) ->
          if Map.has_key?(acc, id) do
            {acc, order}
          else
            entry =
              op
              |> Map.drop(["op"])
              |> Map.put_new("status", "open")
              |> Map.put_new("tags", [])
              |> Map.put_new("auto", false)
              |> Map.put_new("key", nil)
              |> Map.put_new("job_id", nil)

            {Map.put(acc, id, entry), [id | order]}
          end

        %{"op" => "resolve", "id" => id} = op, {acc, order} when is_binary(id) ->
          case Map.fetch(acc, id) do
            {:ok, entry} -> {Map.put(acc, id, apply_resolve(entry, op)), order}
            :error -> {acc, order}
          end

        %{"op" => "retract", "id" => id} = op, {acc, order} when is_binary(id) ->
          case Map.fetch(acc, id) do
            {:ok, entry} -> {Map.put(acc, id, apply_retract(entry, op)), order}
            :error -> {acc, order}
          end

        %{"op" => "supersede", "id" => id} = op, {acc, order} when is_binary(id) ->
          case Map.fetch(acc, id) do
            {:ok, entry} -> {Map.put(acc, id, apply_supersede(entry, op)), order}
            :error -> {acc, order}
          end

        %{"op" => "contest", "id" => id} = op, {acc, order} when is_binary(id) ->
          case Map.fetch(acc, id) do
            {:ok, entry} -> {Map.put(acc, id, apply_contest(entry, op)), order}
            :error -> {acc, order}
          end

        %{"op" => "expire", "id" => id} = op, {acc, order} when is_binary(id) ->
          case Map.fetch(acc, id) do
            {:ok, entry} -> {Map.put(acc, id, apply_expire(entry, op)), order}
            :error -> {acc, order}
          end

        _, acc ->
          acc
      end)

    order |> Enum.reverse() |> Enum.map(&Map.fetch!(by_id, &1))
  end

  defp apply_retract(entry, op) do
    entry
    |> Map.put("status", "retracted")
    |> Map.put("retracted_at", op["at"])
    |> Map.put("retracted_job", op["job_id"])
    |> Map.put("retracted_by", op["by"])
    |> Map.put("retraction", op["note"])
  end

  defp apply_supersede(entry, op) do
    entry
    |> Map.put("status", "superseded")
    |> Map.put("superseded_by", op["by_id"])
    |> Map.put("superseded_at", op["at"])
    |> Map.put("superseded_job", op["job_id"])
    |> Map.put("superseded_by_actor", op["by"])
    |> Map.put("superseded_note", op["note"])
  end

  defp apply_expire(entry, op) do
    entry
    |> Map.put("status", "expired")
    |> Map.put("expired_at", op["at"])
    |> Map.put("expired_job", op["job_id"])
    |> Map.put("expired_by", op["by"])
    |> Map.put("expiry", op["note"])
  end

  defp apply_contest(entry, op) do
    others = (entry["contested_by"] || []) |> Enum.reject(&(&1["with"] == op["with"]))
    Map.put(entry, "contested_by", others ++ [Map.take(op, ["with", "why", "at"])])
  end

  defp apply_resolve(entry, op) do
    entry
    |> Map.put("status", "resolved")
    |> Map.put("resolved_at", op["at"])
    |> Map.put("resolved_job", op["job_id"])
    |> Map.put("resolved_by", op["by"])
    |> Map.put("resolution", op["note"])
  end

  defp maybe_compact(actor_id) do
    path = path_for(actor_id)

    if line_count(path) > @compact_after do
      compact(actor_id)
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc false
  def compact(actor_id) do
    path = path_for(actor_id)
    folded = path |> read_ops() |> fold()
    tmp = path <> ".tmp-#{System.unique_integer([:positive])}"
    body = Enum.map_join(folded, "", &(JsonSafe.encode!(Map.put(&1, "op", "add")) <> "\n"))

    with :ok <- File.write(tmp, body),
         :ok <- File.rename(tmp, path) do
      Logger.info("[notebook] compacted #{actor_id}: #{length(folded)} entries")
      :ok
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, reason}
    end
  end

  defp line_count(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > 0 ->
        path |> File.stream!() |> Enum.count()

      _ ->
        0
    end
  end

  defp log(type, actor_id, entry) do
    EventLog.append("notebook:#{actor_id}", type, Map.put(entry, "actor_id", actor_id))
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp conversation_scoped?(meta) do
    case Map.get(meta, :conversation_id) do
      id when is_binary(id) and id != "" -> true
      _ -> false
    end
  end

  defp job_meta(job_id) do
    ContextBuffer.get_job_meta(job_id)
  rescue
    e ->
      Crane.FailSoft.record("actor_notebook.job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("actor_notebook.job_meta", {:exit, reason})
      %{}
  end

  @spec same_text?(String.t() | nil, String.t() | nil) :: boolean()
  def same_text?(a, b) when is_binary(a) and is_binary(b) do
    ta = text_tokens(a)
    ta != [] and ta == text_tokens(b)
  end

  def same_text?(_a, _b), do: false

  defp text_tokens(text) do
    text |> String.downcase() |> String.split(~r/[^\p{L}\p{N}_]+/u, trim: true)
  end

  defp distinct_texts(entries), do: Enum.uniq_by(entries, &text_tokens(&1["text"] || ""))

  @doc false
  def text_key(text) when is_binary(text), do: text_tokens(text)
  def text_key(_), do: []

  defp new_id(actor_id, kind, text, now) do
    hash =
      :crypto.hash(:sha256, [
        actor_id,
        kind,
        text,
        now,
        to_string(System.unique_integer([:positive]))
      ])
      |> Base.encode16(case: :lower)
      |> binary_part(0, 8)

    "nb-" <> hash
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp safe(nil), do: "unknown"

  defp safe(value) do
    value
    |> to_string()
    |> String.replace(~r/[^A-Za-z0-9_-]/, "_")
    |> String.slice(0, 64)
  end

  defp normalize_tags(tags) when is_list(tags) do
    tags |> Enum.filter(&is_binary/1) |> Enum.map(&String.slice(&1, 0, 40)) |> Enum.take(8)
  end

  defp normalize_tags(_), do: []

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(s) when is_binary(s),
    do: if(String.trim(s) == "", do: nil, else: String.trim(s))

  defp blank_to_nil(other), do: to_string(other)

  defp clip(nil, _n), do: nil
  defp clip(s, n) when is_binary(s), do: String.slice(s, 0, n)

  defp config(key, default), do: Application.get_env(:crane, key, default)
end
