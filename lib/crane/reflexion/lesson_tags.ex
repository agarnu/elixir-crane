# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Reflexion.LessonTags do
  @moduledoc """
  Lesson tags are doubt markers placed on principles. The vocabulary is under_litigation,
  partially_disproven, and candidate_for_removal. Each tag carries a scope, a reason, and
  evidence pointers. Tags are kept in an append-only log of tag and clear rows, and the active
  set is found by replaying that log. Retracting a principle requires a stated basis
  (structural, consistent, audit, or ruling) that meets its evidence requirements, and that
  check can be turned off by configuration. Tag and clear operations are also written to the
  event log.
  - tag/3 places a tag on a live principle and returns unchanged when an identical tag is
    already active.
  - clear/3 and clear_all/3 remove active tags by appending clear rows.
  - active/1 and all_active/1 return the tags in force after replay.
  - retraction_bar/2 checks the stated basis and evidence before a principle may be retracted.
  - render/1 turns tags into inline text markers.
  """

  require Logger

  alias Crane.TrajectoryExtractor

  @tags ~w(under_litigation partially_disproven candidate_for_removal)
  @bases ~w(structural consistent audit ruling)
  @stream "reflexion:retraction"
  @max_reason 300
  @max_scope 80
  @max_evidence 6
  @max_ref 160

  @min_consistent_verdicts 3

  @type entry :: %{String.t() => term()}

  @spec vocabulary() :: [String.t()]
  def vocabulary, do: @tags

  @spec bases() :: [String.t()]
  def bases, do: @bases

  @spec min_consistent_verdicts() :: pos_integer()
  def min_consistent_verdicts, do: @min_consistent_verdicts

  @spec path() :: String.t()
  def path do
    Application.get_env(:crane, :reflexion_tags_path) ||
      Path.join(Path.dirname(TrajectoryExtractor.principles_path()), "principle-tags.jsonl")
  end

  @spec tag(String.t(), String.t(), keyword() | map()) ::
          {:ok, entry()}
          | {:ok, :unchanged}
          | {:error, :not_found}
          | {:error, {:invalid, String.t()}}
  def tag(principle_id, tag, attrs) when is_binary(principle_id) do
    with {:ok,
          %{
            "tag" => tag,
            "scope" => scope,
            "reason" => reason,
            "evidence" => evidence,
            "by" => by
          } = checked} <- validate(tag, attrs),
         :ok <- live?(principle_id) do
      same? =
        Enum.any?(active(principle_id), fn e ->
          e["tag"] == tag and e["scope"] == scope and e["reason"] == reason and
            e["evidence"] == evidence
        end)

      if same? do
        {:ok, :unchanged}
      else
        row =
          %{
            "principle_id" => principle_id,
            "op" => "tag",
            "tag" => tag,
            "scope" => scope,
            "reason" => reason,
            "evidence" => evidence,
            "by" => by,
            "at" => now()
          }
          |> then(&if(checked["auto"], do: Map.put(&1, "auto", true), else: &1))

        append([row])
        log("principle_tagged", Map.put(row, "marker", marker(row)))
        Logger.info("[lesson_tags] #{principle_id} tagged #{marker(row)} by #{by}")
        {:ok, row}
      end
    end
  end

  def tag(_, _, _), do: {:error, {:invalid, "principle_id must be a string"}}

  @spec validate(term(), keyword() | map()) :: {:ok, map()} | {:error, {:invalid, String.t()}}
  def validate(tag, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    with {:ok, tag} <- valid_tag(tag),
         {:ok, scope} <- valid_scope(attrs["scope"]),
         {:ok, reason} <- valid_line(attrs["reason"], "reason", @max_reason),
         {:ok, evidence} <- valid_evidence(attrs["evidence"]),
         {:ok, by} <- valid_line(attrs["by"], "by", @max_ref) do
      {:ok,
       %{
         "tag" => tag,
         "scope" => scope,
         "reason" => reason,
         "evidence" => evidence,
         "by" => by,
         "auto" => attrs["auto"] == true
       }}
    end
  end

  @spec clear(String.t(), String.t(), keyword() | map()) ::
          {:ok, 1} | {:error, :not_tagged} | {:error, {:invalid, String.t()}}
  def clear(principle_id, tag, attrs) when is_binary(principle_id) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    with {:ok, tag} <- valid_tag(tag),
         {:ok, scope} <- valid_scope(attrs["scope"]),
         {:ok, reason} <- valid_line(attrs["reason"], "reason", @max_reason),
         {:ok, by} <- valid_line(attrs["by"], "by", @max_ref) do
      if Enum.any?(active(principle_id), &(&1["tag"] == tag and &1["scope"] == scope)) do
        row = %{
          "principle_id" => principle_id,
          "op" => "clear",
          "tag" => tag,
          "scope" => scope,
          "reason" => reason,
          "by" => by,
          "at" => now()
        }

        append([row])
        log("principle_tag_cleared", row)
        {:ok, 1}
      else
        {:error, :not_tagged}
      end
    end
  end

  @spec clear_all(String.t(), String.t(), String.t()) :: non_neg_integer()
  def clear_all(principle_id, reason, by) when is_binary(principle_id) do
    rows =
      for e <- active(principle_id) do
        %{
          "principle_id" => principle_id,
          "op" => "clear",
          "tag" => e["tag"],
          "scope" => e["scope"],
          "reason" => reason,
          "by" => by,
          "at" => now()
        }
      end

    if rows != [] do
      append(rows)
      Enum.each(rows, &log("principle_tag_cleared", &1))
    end

    length(rows)
  end

  @spec carry(String.t(), String.t()) :: non_neg_integer()
  def carry(from_id, to_id) when is_binary(from_id) and is_binary(to_id) do
    held = MapSet.new(active(to_id), &{&1["tag"], &1["scope"]})

    rows =
      for e <- active(from_id), not MapSet.member?(held, {e["tag"], e["scope"]}) do
        e |> Map.put("principle_id", to_id) |> Map.put("carried_from", from_id)
      end

    if rows != [], do: append(rows)
    length(rows)
  end

  @spec history(String.t()) :: [entry()]
  def history(principle_id), do: Enum.filter(read(), &(&1["principle_id"] == principle_id))

  @spec active(String.t()) :: [entry()]
  def active(principle_id), do: Map.get(all_active(), principle_id, [])

  @spec all_active([entry()] | nil) :: %{String.t() => [entry()]}
  def all_active(rows \\ nil) do
    (rows || read())
    |> Enum.reduce(%{}, fn row, acc ->
      key = {row["principle_id"], row["tag"], row["scope"]}

      case row["op"] do
        "tag" -> Map.put(acc, key, row)
        "clear" -> Map.delete(acc, key)
        _ -> acc
      end
    end)
    |> Map.values()
    |> Enum.sort_by(& &1["at"])
    |> Enum.group_by(& &1["principle_id"])
  end

  @spec marker(entry()) :: String.t()
  def marker(%{"tag" => tag} = e) do
    scope = if is_binary(e["scope"]) and e["scope"] != "", do: " " <> e["scope"], else: ""
    reason = e["reason"] |> to_string() |> String.trim() |> String.trim_trailing(".")
    "[##{tag}#{scope}. #{reason}. See #{refs(e["evidence"] || [])}]"
  end

  @spec render([entry()]) :: String.t()
  def render(entries) when is_list(entries), do: Enum.map_join(entries, " ", &marker/1)
  def render(_), do: ""

  defp refs([one]), do: one
  defp refs(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  @spec bar_mode() :: :enforce | :off
  def bar_mode do
    case Application.get_env(:crane, :reflexion_retraction_bar, :enforce) do
      off when off in [:off, "off", false] -> :off
      _ -> :enforce
    end
  end

  @spec retraction_bar(map(), keyword()) :: {:ok, map()} | {:error, {:bar_not_met, String.t()}}
  def retraction_bar(row, opts) when is_map(row) do
    basis = opts |> Keyword.get(:basis) |> to_basis()

    cond do
      bar_mode() == :off ->
        {:ok, stamp(basis, evidence_list(Keyword.get(opts, :evidence)), %{})}

      basis == nil ->
        refuse(
          "no basis stated. A lesson is retracted as wrong only on one of #{Enum.join(@bases, " | ")}; " <>
            "a doubt is recorded with Crane.Reflexion.LessonTags.tag/3 and the lesson stays live"
        )

      basis not in @bases ->
        refuse("unknown basis #{inspect(basis)}; one of #{Enum.join(@bases, " | ")}")

      true ->
        case valid_evidence(Keyword.get(opts, :evidence)) do
          {:ok, evidence} ->
            basis_met(basis, row, evidence, opts)

          {:error, {:invalid, why}} ->
            refuse("basis #{basis} needs a pointer to its evidence: #{why}")
        end
    end
  end

  @spec consistent(map()) :: :ok | {:error, String.t()}
  def consistent(v) when is_map(v) do
    wrong = count(v, :wrong)
    holds = count(v, :holds)
    reviewed = count(v, :reviewed)

    cond do
      holds > 0 ->
        {:error,
         "the verdicts on record disagree (#{wrong} wrong, #{holds} still holds): tag it under_litigation; only an audit or a ruling retracts a disputed lesson"}

      wrong < @min_consistent_verdicts ->
        {:error,
         "#{wrong} grounded verdict(s) say wrong; consistent needs #{@min_consistent_verdicts} from different jobs with none against"}

      reviewed < 1 ->
        {:error, "none of the #{wrong} verdicts was graded real by a supervised review"}

      true ->
        :ok
    end
  end

  def consistent(_), do: {:error, "no verdict counts given"}

  defp basis_met(basis, _row, evidence, _opts) when basis in ["structural", "ruling"],
    do: {:ok, stamp(basis, evidence, %{})}

  defp basis_met("consistent", _row, evidence, opts) do
    v = Keyword.get(opts, :verdicts) || %{}

    case consistent(v) do
      :ok ->
        {:ok,
         stamp("consistent", evidence, %{
           "verdicts" => %{
             "wrong" => count(v, :wrong),
             "holds" => count(v, :holds),
             "reviewed" => count(v, :reviewed)
           }
         })}

      {:error, why} ->
        refuse(why)
    end
  end

  defp basis_met("audit", row, evidence, opts) do
    by = to_string(Keyword.get(opts, :by) || "")
    tags = Keyword.get_lazy(opts, :tags, fn -> active(row["principle_id"] || "") end)
    others = Enum.filter(tags, &(is_binary(&1["by"]) and &1["by"] != by))

    cond do
      tags == [] ->
        refuse(
          "an audit retracts a lesson that was tagged first: tag it (candidate_for_removal, with the evidence) and let the audit retract it"
        )

      others == [] ->
        refuse(
          "every tag on this lesson was placed by #{by}, who is also retracting it: the party that suspects tags, a second party retracts"
        )

      true ->
        {:ok,
         stamp("audit", evidence, %{"tagged_by" => others |> Enum.map(& &1["by"]) |> Enum.uniq()})}
    end
  end

  defp stamp(basis, evidence, extra),
    do: Map.merge(%{"basis" => basis, "evidence" => evidence}, extra)

  defp refuse(why), do: {:error, {:bar_not_met, why}}

  defp count(v, key) do
    case Map.get(v, key, Map.get(v, to_string(key), 0)) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp to_basis(nil), do: nil
  defp to_basis(b) when is_atom(b), do: Atom.to_string(b)
  defp to_basis(b) when is_binary(b), do: String.trim(b)
  defp to_basis(b), do: inspect(b)

  defp evidence_list(nil), do: []
  defp evidence_list(e) when is_binary(e), do: [e]
  defp evidence_list(e) when is_list(e), do: Enum.filter(e, &is_binary/1)
  defp evidence_list(_), do: []

  defp valid_tag(tag) when is_atom(tag) and not is_nil(tag), do: valid_tag(Atom.to_string(tag))

  defp valid_tag(tag) when is_binary(tag) do
    t = tag |> String.trim() |> String.trim_leading("#")

    if t in @tags,
      do: {:ok, t},
      else: {:error, {:invalid, "unknown tag #{inspect(tag)}; one of #{Enum.join(@tags, " | ")}"}}
  end

  defp valid_tag(tag),
    do: {:error, {:invalid, "unknown tag #{inspect(tag)}; one of #{Enum.join(@tags, " | ")}"}}

  defp valid_scope(nil), do: {:ok, nil}
  defp valid_scope(""), do: {:ok, nil}
  defp valid_scope(scope), do: valid_line(scope, "scope", @max_scope)

  defp valid_evidence(e) when is_binary(e), do: valid_evidence([e])

  defp valid_evidence(list) when is_list(list) do
    refs = Enum.map(list, fn r -> if is_binary(r), do: String.trim(r), else: r end)

    cond do
      refs == [] ->
        {:error,
         {:invalid,
          "evidence is empty: name where it can be read (a job id, an audit, a report, a conversation)"}}

      length(refs) > @max_evidence ->
        {:error,
         {:invalid,
          "#{length(refs)} evidence pointers; at most #{@max_evidence} (nothing is cut: name the ones that carry it)"}}

      true ->
        refs |> Enum.map(&valid_line(&1, "evidence pointer", @max_ref)) |> collect()
    end
  end

  defp valid_evidence(_),
    do:
      {:error,
       {:invalid,
        "evidence is missing: name where it can be read (a job id, an audit, a report, a conversation)"}}

  defp collect(results) do
    case Enum.find(results, &match?({:error, _}, &1)) do
      nil -> {:ok, Enum.map(results, fn {:ok, v} -> v end)}
      err -> err
    end
  end

  defp valid_line(text, what, max) when is_binary(text) do
    t = String.trim(text)

    cond do
      t == "" ->
        {:error, {:invalid, "#{what} is empty"}}

      String.length(t) > max ->
        {:error,
         {:invalid,
          "#{what} is #{String.length(t)} characters; at most #{max} (nothing is cut: shorten it and point at the evidence)"}}

      String.contains?(t, ["\n", "\r"]) ->
        {:error, {:invalid, "#{what} must be one line"}}

      String.contains?(t, ["[", "]"]) ->
        {:error, {:invalid, "#{what} must not contain [ or ]"}}

      true ->
        {:ok, t}
    end
  end

  defp valid_line(_, what, _), do: {:error, {:invalid, "#{what} is missing"}}

  defp live?(principle_id) do
    if Enum.any?(TrajectoryExtractor.list_all(), &(&1["principle_id"] == principle_id)),
      do: :ok,
      else: {:error, :not_found}
  end

  defp read do
    p = path()

    if File.exists?(p) do
      p
      |> File.stream!()
      |> Enum.flat_map(fn line ->
        case String.trim(line) do
          "" ->
            []

          text ->
            case Jason.decode(text) do
              {:ok, %{"principle_id" => id} = row} when is_binary(id) ->
                [row]

              _ ->
                Crane.FailSoft.record("lesson_tags.read", %RuntimeError{
                  message: "unreadable row in #{p}"
                })

                []
            end
        end
      end)
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("lesson_tags.read", e)
      []
  end

  defp append(rows) do
    p = path()
    File.mkdir_p!(Path.dirname(p))
    tmp = p <> ".tmp.#{System.unique_integer([:positive])}"
    existing = if File.exists?(p), do: File.read!(p), else: ""
    File.write!(tmp, existing <> Enum.map_join(rows, "", &(Jason.encode!(&1) <> "\n")))
    File.rename!(tmp, p)
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  @doc false
  def log(type, payload) do
    Crane.EventLog.append(@stream, type, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
