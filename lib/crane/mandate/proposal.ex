# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Proposal do
  @moduledoc """
  Builds the operator-facing text for a pending sign-off petition, the request sent when a
  decision needs a human. It renders a pipeline's subject into a summary with its exact
  parameters, the requesting job and checks behind it, and the yes/no options, and it produces
  the transcript note that tells the agent a sign-off is open. It also matches an operator's
  reply to a pending petition by id or by significant words in its name, and detects replies
  tagged as questions about a petition.

  - render/1 and line/1: summary map and one-line label for a petition
  - message/1 and messages/1: the full request text for the operator
  - resolve/2: finds which pending petition a reply refers to
  - question_marker/1 and question_turn?/1: tag and detect question turns
  - transcript_line/1: the note given to the agent about an open sign-off
  """

  alias Crane.Governance.Pipeline
  @salient_keys ~w(image artifact file path command url model prompt
                   criteria capability target domain action)
  @stopwords MapSet.new(~w(a an and approve approved approves are as at be but by do does for from
                  go i in is it its me mandate my no not of ok okay on one or petition please
                  request run sign signoff that the their them then there they this
                  to use used uses want wants was we with yes you your))

  @spec render(Pipeline.t()) :: map()
  def render(%Pipeline{subject: subject} = p) do
    action = subject["action"] || "an action"
    holder = subject["holder"] || "an actor"
    detail = salient_detail(subject)

    %{
      id: p.id,
      name: name(holder, action, detail),
      holder: holder,
      action: action,
      detail: detail,
      title: change_title(subject),
      why: blank_to_nil(subject["rationale"]),
      because: blank_to_nil(operator_signoff_reason(p)),
      strength: subject["strength"],
      opened_at: p.proposed_at,
      status: p.status
    }
  end

  @spec line(Pipeline.t()) :: String.t()
  def line(%Pipeline{} = p) do
    r = render(p)
    "#{r.name} (#{r.id})"
  end

  @spec messages(Pipeline.t()) :: [String.t()]
  def messages(%Pipeline{} = p), do: [explanation(p), decision_prompt(p)]

  @spec message(Pipeline.t()) :: String.t()
  def message(%Pipeline{} = p), do: Enum.join(messages(p), "\n\n")
  @why_max 280

  @spec explanation(Pipeline.t()) :: String.t()
  def explanation(%Pipeline{} = p), do: explanation_text(p, @why_max)

  defp explanation_text(%Pipeline{subject: subject} = p, why_max) do
    r = render(p)

    [
      what_block(r, subject),
      r.why && "Its reason, in its own words (not checked): #{clip_why(r.why, why_max)}",
      why_you(r, subject),
      who_block(r, subject),
      answers_line(r, subject)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp what_block(_r, %{"change" => %{} = change}) do
    [
      "Sign-off request: a change to crane's own code.",
      "What: #{change["title"]}",
      "Files: #{files_line(change["files"])}",
      "Sensitivity: #{sensitivity(change)}",
      digest_block(change["digest"])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  @digest_shown 8

  defp digest_block([_ | _] = lines) do
    shown = Enum.take(lines, @digest_shown)
    more = length(lines) - length(shown)

    "What it changes (computed from the code, not its author's words):\n" <>
      Enum.map_join(shown, "\n", &("• " <> &1)) <>
      if(more > 0, do: "\n… and #{more} more in the proposal's digest", else: "")
  end

  defp digest_block(_), do: nil

  defp what_block(r, subject) do
    [
      "Sign-off request: #{r.holder} wants to use #{humanise(r.action)}.",
      "",
      parameters_block(subject),
      reach_line(subject)
    ]
    |> Enum.join("\n")
  end

  @files_shown 5

  defp files_line(files) when is_list(files) and files != [] do
    shown =
      files
      |> Enum.take(@files_shown)
      |> Enum.map_join(", ", fn f ->
        cond do
          f["delete"] -> "#{f["path"]} (deleted)"
          is_integer(f["edits"]) -> "#{f["path"]} (#{plural(f["edits"], "edit")})"
          true -> "#{f["path"]} (whole file)"
        end
      end)

    case length(files) - @files_shown do
      more when more > 0 -> "#{shown}, and #{more} more"
      _ -> shown
    end
  end

  defp files_line(_), do: "not recorded"

  defp sensitivity(%{"class" => class} = change) do
    concerns = change["concerns"] || []

    base =
      cond do
        class == "c" or change["touches_governance"] == true ->
          "⚠ HIGH: touches governance, security or self-modification code (class c)."

        class == "b" ->
          "medium: runtime infrastructure, needs a restart (class b)."

        class == "a" ->
          "ordinary code (class a), no security or governance path."

        true ->
          "⚠ not assessed: the check did not run on this change."
      end

    flagged =
      case concerns do
        [] -> if class in ["a", "b", "c"], do: " Source scan clean (mechanical check).", else: ""
        list -> " ⚠ The source scan flagged: #{Enum.join(list, ", ")}."
      end

    base <> flagged
  end

  defp reach_line(%{"reach" => [_ | _] = reach}),
    do:
      "\nCan reach: #{reach |> Enum.map(&String.replace(to_string(&1), "_", " ")) |> Enum.join(", ")}."

  defp reach_line(_), do: "\nCan reach: not recorded."

  defp clip_why(why, nil), do: why

  defp clip_why(why, max) do
    if String.length(why) > max do
      String.slice(why, 0, max - 1) <> "… (reply to ask for the rest)"
    else
      why
    end
  end

  defp why_you(_r, %{"change" => %{}}), do: nil
  defp why_you(%{because: nil}, _subject), do: nil
  defp why_you(%{because: because}, _subject), do: "Why it needs you: #{plain_because(because)}"

  defp who_block(r, subject) do
    prov = subject["provenance"] || %{}

    [
      "Who:",
      "• Doing it: #{doer(r, prov)}",
      "• Asked for by: #{asker(subject, prov)}",
      "• Checked so far: #{checked(subject)}"
    ]
    |> Enum.join("\n")
  end

  defp doer(r, prov) do
    case {prov["job"], prov["model"], prov["channel"]} do
      {nil, _, _} ->
        "#{r.holder} (no job on record)"

      {job, model, channel} ->
        where = if channel, do: " on the #{channel} channel", else: ""

        by =
          if model,
            do: ", #{if String.contains?(model, ","), do: "models", else: "model"} #{model}",
            else: ""

        "#{job}#{where}#{by}"
    end
  end

  defp asker(%{"origin" => "operator_directive", "origin_detail" => detail}, _prov),
    do: "you, a directive you filed (#{detail})"

  defp asker(%{"origin" => _kind, "origin_detail" => detail}, _prov) when is_binary(detail),
    do: detail

  defp asker(_subject, %{"conversation" => "probe-" <> _ = conv} = prov),
    do: "a test probe, not a live task (conversation #{conv})#{quoted(prov)}"

  defp asker(_subject, %{"topic" => topic} = prov),
    do: "self-improvement topic #{topic}#{quoted(prov)}"

  defp asker(_subject, %{"parent_job" => parent} = prov), do: "job #{parent}#{quoted(prov)}"

  defp asker(_subject, %{"conversation" => conv} = prov),
    do: "conversation #{conv}, no decision of yours on record#{quoted(prov)}"

  defp asker(_subject, %{"asked" => _} = prov), do: "no decision of yours on record#{quoted(prov)}"
  defp asker(_subject, _prov), do: "not recorded"

  defp quoted(%{"asked" => asked}) when is_binary(asked), do: ": “#{asked}”"
  defp quoted(_), do: ""

  defp checked(%{"change" => %{} = change} = subject),
    do:
      "#{evidence_words(change["evidence"])}; #{reviews_words(change["reviews"])}; #{voters_words(subject)}"

  defp checked(subject), do: voters_words(subject)

  defp evidence_words(%{"matches" => false, "build_id" => id}),
    do: "⚠ build #{id} does NOT match these files"

  defp evidence_words(%{"status" => "passed", "build_id" => id} = e) do
    files = length(e["test_files"] || [])

    tests =
      cond do
        is_integer(e["tests"]) and files > 0 ->
          "#{plural(e["tests"], "test")} in #{plural(files, "selected file")} (not the full suite)"

        is_integer(e["tests"]) ->
          plural(e["tests"], "test")

        true ->
          "test count not recorded"
      end

    "build #{id} passed: compiled, #{tests}, #{e["failures"] || 0} failed"
  end

  defp evidence_words(%{"build_id" => id, "status" => status}), do: "⚠ build #{id} #{status}"
  defp evidence_words(_), do: "⚠ no build on record"

  defp reviews_words(reviews) when is_list(reviews) and reviews != [] do
    Enum.map_join(reviews, ", ", fn
      %{"verdict" => "dissent", "reviewer" => who, "notes" => notes} ->
        "⚠ #{who} dissents: #{notes}"

      %{"verdict" => verdict, "reviewer" => who} ->
        "#{who} reviewed it: #{verdict}"
    end)
  end

  defp reviews_words(_), do: "no independent review"

  defp voters_words(%{"electorate" => "arbiter"}), do: "no vote, you alone decide"
  defp voters_words(%{"strength_rule" => rule}) when is_binary(rule), do: rule
  defp voters_words(_), do: "not recorded"

  defp answers_line(_r, %{"change" => %{}}) do
    "Yes: passes this vote only; it still has to be ratified, then rebuilt, before anything changes. " <>
      "No: not applied. No answer: it stays open, nothing runs, with an occasional reminder."
  end

  defp answers_line(r, _subject) do
    "Yes: #{r.holder} may use #{humanise(r.action)} with exactly the values above. No: nothing runs. " <>
      "No answer: it stays open, nothing runs, with an occasional reminder."
  end

  defp change_title(%{"change" => %{"title" => title}}), do: blank_to_nil(title)
  defp change_title(_), do: nil

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  @question_prefix "[question about sign-off request "
  @question_re ~r/\[question about sign-off request (pipe-[a-z_]+-[0-9a-f]+), not a decision\] /
  @original_message "[Original message]\n"

  @spec question_marker(String.t()) :: String.t()
  def question_marker(id), do: "#{@question_prefix}#{id}, not a decision] "

  @spec question_petition(term()) :: String.t() | nil
  def question_petition(goal) when is_binary(goal) do
    message = goal |> String.split(@original_message) |> List.last()

    case Regex.run(@question_re, message) do
      [_, id] -> id
      _ -> nil
    end
  end

  def question_petition(_), do: nil

  @spec question_turn?(term()) :: boolean()
  def question_turn?(goal), do: not is_nil(question_petition(goal))

  @spec record_text(Pipeline.t()) :: String.t()
  def record_text(%Pipeline{id: id} = p) do
    "#{explanation_text(p, nil)}\n\nPetition #{id}, opened #{p.proposed_at}, status #{p.status}."
  end

  @spec decision_prompt(Pipeline.t()) :: String.t()
  def decision_prompt(%Pipeline{} = p) do
    r = render(p)

    [
      "Decision needed: #{headline(r)}",
      "Reply to THIS message with 👍 or \"yes\" to approve, 👎 or \"no\" to reject.",
      "Reply with anything else (a question, a change you want) and it stays open.",
      "(Or write \"approve #{short_handle(r)}\" / \"reject #{short_handle(r)}\" anywhere in this chat.)",
      "Petition id (for the record): #{r.id}"
    ]
    |> Enum.join("\n")
  end

  @spec headline(Pipeline.t() | map(), String.t()) :: String.t()
  def headline(p_or_render, pointer \\ " (exact values in the message above)")

  def headline(%Pipeline{} = p, pointer), do: p |> render() |> headline(pointer)

  def headline(%{title: title}, _pointer) when is_binary(title),
    do: "change crane's code: #{title}"

  def headline(%{detail: detail, holder: holder, action: action} = r, pointer) do
    if handle_safe?(detail), do: r.name, else: name(holder, action, nil) <> pointer
  end

  @spec transcript_line(Pipeline.t()) :: String.t()
  def transcript_line(%Pipeline{} = p) do
    r = render(p)

    "Sign-off needed: #{headline(r)}. The operator was told to reply to the request with yes/no (or 👍/👎), " <>
      "or to write \"approve #{short_handle(r)}\" / \"reject #{short_handle(r)}\"; the channel " <>
      "enacts a clear answer like that itself, before you see it. Any other reply to it reaches you " <>
      "marked as a question and leaves it open. If a clear answer reaches you unresolved, " <>
      "request_mandate action='approve' or 'reject' with the operator's own words in `pipeline`."
  end

  @parameters_cap 1_500

  defp parameters_block(subject) do
    instance = decode_instance(subject)

    lines =
      instance
      |> Enum.sort_by(fn {k, _} -> {salience(k), k} end)
      |> Enum.flat_map(fn {k, v} ->
        case parameter_value(v) do
          nil -> []
          text -> ["  #{k}: #{text}"]
        end
      end)

    case lines do
      [] ->
        "What it would do: use #{humanise(subject["action"] || "an action")} (no parameters recorded)."

      lines ->
        body = Enum.join(lines, "\n")

        body =
          if String.length(body) > @parameters_cap do
            String.slice(body, 0, @parameters_cap) <>
              "\n  … (#{String.length(body) - @parameters_cap} more characters — the board item " <>
              "for this petition has them all)"
          else
            body
          end

        "What it would do, exactly:\n" <> body
    end
  end

  defp salience(key) do
    Enum.find_index(@salient_keys, &(&1 == key)) || length(@salient_keys)
  end

  defp parameter_value(v) when is_binary(v), do: blank_to_nil(v)
  defp parameter_value(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp parameter_value(nil), do: nil
  defp parameter_value(v), do: Jason.encode!(v)

  defp plain_because(because) do
    case String.split(because, ":", parts: 2) do
      [category, rule] ->
        rule = String.trim(rule)
        cause = if String.starts_with?(rule, "the '"), do: "", else: " (#{rule})"
        "it is a #{String.trim(category)} decision, which crane reserves for you#{cause}."

      _ ->
        because
    end
  end

  @spec resolve(String.t() | nil, [Pipeline.t()]) ::
          {:ok, Pipeline.t(), :id | :name | :only_pending}
          | {:error, :no_match | :none_pending | {:ambiguous, [map()]}}
  def resolve(_text, []), do: {:error, :none_pending}

  def resolve(text, candidates) when is_list(candidates) do
    text = to_string(text || "")

    case by_id(text, candidates) do
      %Pipeline{} = p ->
        {:ok, p, :id}

      nil ->
        if quotes_an_id?(text) do
          {:error, :no_match}
        else
          case by_name(text, candidates) do
            {:ok, p} -> {:ok, p, :name}
            {:ambiguous, ps} -> {:error, {:ambiguous, Enum.map(ps, &render/1)}}
            :no_match -> {:error, :no_match}
            :no_signal -> only_pending(candidates)
          end
        end
    end
  end

  defp quotes_an_id?(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^a-z0-9-]+/, trim: true)
    |> Enum.any?(fn t ->
      String.starts_with?(t, "pipe-") or Regex.match?(~r/\A[0-9a-f]{8}\z/, t)
    end)
  end

  defp by_id(text, candidates) do
    tokens =
      text
      |> String.downcase()
      |> String.split(~r/[^a-z0-9-]+/, trim: true)

    Enum.find(candidates, fn %Pipeline{id: id} ->
      id = String.downcase(id)
      Enum.any?(tokens, fn t -> t == id or String.ends_with?(id, "-" <> t) end)
    end)
  end

  defp by_name(text, candidates) do
    words = significant_words(text)

    if MapSet.size(words) == 0 do
      :no_signal
    else
      scored =
        candidates
        |> Enum.map(fn p -> {p, MapSet.size(MapSet.intersection(words, candidate_words(p)))} end)
        |> Enum.reject(fn {_p, score} -> score == 0 end)
        |> Enum.sort_by(fn {_p, score} -> -score end)

      case scored do
        [] ->
          :no_match

        [{p, _}] ->
          {:ok, p}

        [{p, best}, {_, second} | _] when best > second ->
          {:ok, p}

        tied ->
          {:ambiguous,
           tied |> Enum.filter(fn {_, s} -> s == elem(hd(tied), 1) end) |> Enum.map(&elem(&1, 0))}
      end
    end
  end

  defp only_pending([one]), do: {:ok, one, :only_pending}
  defp only_pending(many), do: {:error, {:ambiguous, Enum.map(many, &render/1)}}

  defp candidate_words(%Pipeline{subject: subject} = p) do
    r = render(p)

    [r.name, subject["action"], subject["holder"], r.detail, r.title]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> significant_words()
  end

  defp significant_words(text) do
    text
    |> to_string()
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
    |> Enum.reject(&(String.length(&1) < 3 or MapSet.member?(@stopwords, &1)))
    |> MapSet.new()
  end

  defp name(holder, action, nil), do: "#{holder} needs to use #{humanise(action)}"
  defp name(holder, action, detail), do: "#{holder} needs to use #{humanise(action)} on #{detail}"

  defp humanise(action) do
    "“" <> (action |> to_string() |> String.replace(["_", ":"], " ")) <> "”"
  end

  defp salient_detail(subject) do
    instance = decode_instance(subject)

    Enum.find_value(@salient_keys, fn key ->
      case Map.get(instance, key) do
        v when is_binary(v) -> blank_to_nil(v) && shorten(v)
        _ -> nil
      end
    end) || first_string_value(instance)
  end

  defp first_string_value(instance) do
    instance
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Enum.find_value(fn
      {_k, v} when is_binary(v) -> blank_to_nil(v) && shorten(v)
      _ -> nil
    end)
  end

  defp shorten(value) do
    value = String.trim(value)
    value = if path_like?(value), do: Path.basename(value), else: value

    if String.length(value) > 60, do: String.slice(value, 0, 57) <> "…", else: value
  end

  defp path_like?(value),
    do: String.contains?(value, "/") and not String.contains?(value, " ")

  defp decode_instance(subject) do
    raw = subject["mandate_instance"] || subject["instance"] || "{}"

    case Jason.decode(raw) do
      {:ok, m} when is_map(m) -> m
      _ -> %{}
    end
  rescue
    e ->
      Crane.FailSoft.record("proposal.decode_instance", e)
      %{}
  end

  defp operator_signoff_reason(%Pipeline{scope: %{descriptor: d}}) when is_map(d),
    do: d["operator_signoff"]

  defp operator_signoff_reason(_), do: nil
  @handle_max 40

  defp handle_safe?(nil), do: true

  defp handle_safe?(detail) when is_binary(detail) do
    String.length(detail) <= @handle_max and not String.contains?(detail, "…") and
      not Regex.match?(~r/['"`|&;$<>]/, detail)
  end

  defp short_handle(%{detail: detail} = r) when is_binary(detail) do
    if handle_safe?(detail),
      do: "the #{detail} one",
      else: short_handle(Map.delete(r, :detail))
  end

  defp short_handle(%{action: action}), do: "the #{String.replace(action, ["_", ":"], " ")} one"

  defp blank_to_nil(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil
end
