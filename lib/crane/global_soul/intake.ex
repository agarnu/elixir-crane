# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.GlobalSoul.Intake do
  @moduledoc """
  Turns a plain-language operator proposal into an amendment to the global soul, the shared
  text every actor reads before its own. submit/2 checks the channel and proposal size, picks
  an interpreter from the plane roster (a pinned one, or one chosen by hashing the intake id),
  and asks it for a JSON patch naming one existing section and that section's complete new
  content. The patch is checked for a known section, non-empty and size-capped content, and a
  difference from the raw text, then proposed through GlobalSoul and enacted unless disabled.
  Each stage, including refusals, is appended to the governance:global_soul event stream.
  trace/2 returns the origin data for the head version or a given version.
  - submit/2 returns the intake id, proposal, interpreter, section, and enacted record
  - interpreters/0 lists the plane roster
  - interpreter_for/2 chooses an interpreter for an intake id
  - trace/2 returns origin data for the head or a given version
  """

  require Logger

  alias Crane.{ActorContext, GlobalSoul}
  alias Crane.Auditor.Scope

  @stream "governance:global_soul"
  @max_raw_bytes 16_384
  @default_max_tokens 1400

  @type result :: %{
          intake_id: String.t(),
          proposal: map(),
          interpreted_by: String.t(),
          section: String.t(),
          enacted: map() | nil
        }

  @spec submit(String.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def submit(raw, opts \\ []) when is_binary(raw) do
    principal = Keyword.get(opts, :proposed_by, "operator")
    channel = Keyword.get(opts, :channel)
    intake_id = "gsi-" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))

    with :ok <- check_channel(channel),
         {:ok, raw} <- check_raw(raw),
         {:ok, interpreter} <- pick_interpreter(intake_id, opts) do
      emit("global_soul_intake_received", %{
        "intake_id" => intake_id,
        "proposed_by" => principal,
        "chars" => String.length(raw),
        "interpreter" => interpreter,
        "at" => now()
      })

      do_submit(intake_id, raw, principal, interpreter, opts)
    else
      {:error, reason} ->
        emit("global_soul_intake_refused", %{
          "intake_id" => intake_id,
          "proposed_by" => principal,
          "reason" => inspect(reason),
          "at" => now()
        })

        {:error, reason}
    end
  end

  @spec interpreters() :: [String.t()]
  def interpreters do
    Scope.members({:plane, GlobalSoul.plane_id()}) |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("global_soul_intake.interpreters", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("global_soul_intake.interpreters", {:exit, reason})
      []
  end

  @spec interpreter_for(String.t(), [String.t()]) :: String.t() | nil
  def interpreter_for(_intake_id, []), do: nil

  def interpreter_for(intake_id, roster) when is_list(roster),
    do: Enum.at(roster, rem(:erlang.phash2(intake_id), length(roster)))

  @spec trace(pos_integer() | :head, keyword()) :: map() | nil
  def trace(version \\ :head, opts \\ []) do
    head = GlobalSoul.head(opts)

    with %{} <- head,
         true <- version == :head or version == head[:version],
         id when is_binary(id) <- head[:proposal],
         %{} = proposal <- GlobalSoul.proposal(id, opts),
         %{} = origin <- proposal["origin"] do
      %{
        "version" => head[:version],
        "proposal" => id,
        "enacted_by" => head[:by],
        "route" => head[:route],
        "admission" => head[:admission],
        "origin" => origin
      }
    else
      _ -> nil
    end
  end

  defp do_submit(intake_id, raw, principal, interpreter, opts) do
    body = GlobalSoul.body(Keyword.take(opts, [:table]))
    sections = GlobalSoul.section_headers(body)

    with {:ok, text} <- ask(interpreter, intake_id, raw, body, sections, opts),
         {:ok, patch} <- parse_interpretation(text),
         {:ok, patch} <- check_interpreted(patch, raw, sections) do
      emit("global_soul_intake_interpreted", %{
        "intake_id" => intake_id,
        "interpreted_by" => interpreter,
        "section" => patch.section,
        "summary" => patch.summary,
        "rationale" => patch.rationale,
        "at" => now()
      })

      origin = %{
        "kind" => "natural_language",
        "intake_id" => intake_id,
        "raw" => raw,
        "proposed_by" => principal,
        "interpreted_by" => interpreter,
        "interpreter_selection" =>
          if(Keyword.get(opts, :interpreter), do: "pinned", else: "rotation"),
        "plane" => GlobalSoul.plane_id(),
        "rationale" => patch.rationale,
        "interpreted_at" => now()
      }

      attrs = %{
        "proposed_by" => principal,
        "summary" => Keyword.get(opts, :summary, patch.summary),
        "section" => patch.section,
        "content" => patch.content,
        "route" => "direct",
        "origin" => origin
      }

      case GlobalSoul.propose(attrs, opts) do
        {:ok, proposal} -> maybe_enact(intake_id, proposal, principal, interpreter, patch, opts)
        {:error, reason} -> {:error, {:propose_failed, reason}}
      end
    end
  end

  defp maybe_enact(intake_id, proposal, principal, interpreter, patch, opts) do
    base = %{
      intake_id: intake_id,
      proposal: proposal,
      interpreted_by: interpreter,
      section: patch.section,
      enacted: nil
    }

    if Keyword.get(opts, :enact, true) do
      case GlobalSoul.enact(proposal["id"], principal, opts) do
        {:ok, record} ->
          Logger.info(
            "[global_soul_intake] #{intake_id}: #{principal}'s proposal, formatted by #{interpreter}, " <>
              "enacted as v#{record.version} via #{record.route}"
          )

          {:ok, %{base | enacted: record}}

        {:error, reason} ->
          {:error, {:enact_failed, reason, proposal["id"]}}
      end
    else
      {:ok, base}
    end
  end

  defp ask(actor_id, intake_id, raw, body, sections, opts) do
    messages = [
      %{role: "system", content: system_prompt(actor_id, body, sections)},
      %{role: "user", content: user_prompt(raw, sections)}
    ]

    fun =
      Keyword.get(opts, :interpreter_fn) ||
        Application.get_env(:crane, :global_soul_interpreter_fn) ||
        (&default_ask/1)

    case fun.(%{actor_id: actor_id, intake_id: intake_id, messages: messages, prompt: raw}) do
      {:ok, text} when is_binary(text) and text != "" -> {:ok, text}
      {:ok, _} -> {:error, :interpreter_returned_nothing}
      {:error, reason} -> {:error, {:interpreter_unavailable, reason}}
      other -> {:error, {:interpreter_bad_return, other}}
    end
  end

  defp default_ask(%{actor_id: actor_id, intake_id: intake_id, messages: messages}) do
    opts = %{
      max_tokens:
        Application.get_env(:crane, :global_soul_interpreter_max_tokens, @default_max_tokens),
      temperature: 0.2,
      enable_thinking: false
    }

    opts =
      case Application.get_env(:crane, :global_soul_interpreter_model) do
        m when is_binary(m) -> Map.put(opts, :model, m)
        _ -> opts
      end

    case Crane.RoutedCompletion.chat(messages, opts,
           purpose: :global_soul_intake,
           job_id: "global-soul-intake-#{intake_id}-#{actor_id}"
         ) do
      {:ok, %{content: content}} -> {:ok, content}
      {:ok, %{"content" => content}} -> {:ok, content}
      {:ok, other} -> {:error, {:unexpected_completion, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp system_prompt(actor_id, body, sections) do
    persona =
      case safe(fn -> ActorContext.init_context(actor_id, GlobalSoul.plane_id()) end) do
        text when is_binary(text) -> text
        _ -> ""
      end

    """
    #{persona}

    You are acting as the self-improvement plane's SCRIBE for one global-soul
    amendment. The operator has proposed a change in ordinary conversational
    language. Your job is NOT to decide whether the change is a good idea —
    that decision has already been made and is not yours. Your job is to put
    it into the shape the record requires, faithfully.

    The global soul is the text every actor in this system reads before its
    own. Here is its CURRENT body, in full:

    ---8<--- CURRENT GLOBAL SOUL ---8<---
    #{body}
    ---8<--- END ---8<---

    Its sections are:
    #{Enum.map_join(sections, "\n", &("  " <> &1))}

    Rules you must follow:
      * Pick exactly ONE existing section — copied character for character
        from the list above, including the leading "## ".
      * Return that section's COMPLETE new content: everything that should
        appear under the header after the amendment, not a diff and not just
        the added part. Preserve the existing wording that the proposal does
        not touch.
      * Write in the register the rest of the document uses: terse,
        imperative, addressed to an actor. The operator's phrasing is the
        INTENT; it is not the wording that lands.
      * Change as little as possible. Do not tidy, reorder, or improve
        anything the proposal did not ask for.
      * Do not include the "## " header line in the content.

    Answer with a single JSON object and nothing else:

    {"section": "## Exact Section Header",
     "content": "the section's complete new content",
     "summary": "one line an auditor reads",
     "rationale": "one or two sentences on how you read the proposal"}
    """
  end

  defp user_prompt(raw, _sections) do
    """
    The operator's proposal, exactly as written:

    ---8<--- PROPOSAL ---8<---
    #{raw}
    ---8<--- END ---8<---

    Return the JSON object.
    """
  end

  @doc false
  def parse_interpretation(text) when is_binary(text) do
    case text |> strip_fences() |> extract_object() do
      nil ->
        {:error, :interpretation_unparseable}

      json ->
        case Jason.decode(json) do
          {:ok, %{"section" => s, "content" => c} = m} when is_binary(s) and is_binary(c) ->
            {:ok,
             %{
               section: String.trim(s),
               content: String.trim(c),
               summary: string_or(m["summary"], "global soul amendment"),
               rationale: string_or(m["rationale"], "")
             }}

          {:ok, _} ->
            {:error, :interpretation_missing_fields}

          {:error, _} ->
            {:error, :interpretation_unparseable}
        end
    end
  end

  @spec check_interpreted(map(), String.t(), [String.t()]) :: {:ok, map()} | {:error, term()}
  def check_interpreted(patch, raw, sections) do
    cond do
      patch.section not in sections ->
        {:error, {:unknown_section, patch.section, sections}}

      patch.content == "" ->
        {:error, :interpretation_empty}

      byte_size(patch.content) > @max_raw_bytes ->
        {:error, {:interpretation_too_large, byte_size(patch.content)}}

      normalize(patch.content) == normalize(raw) ->
        {:error, :interpretation_is_verbatim}

      true ->
        {:ok, patch}
    end
  end

  defp check_channel(nil), do: :ok
  defp check_channel(channel), do: {:error, {:channel_refused, channel}}

  defp check_raw(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" -> {:error, :empty_proposal}
      byte_size(trimmed) > @max_raw_bytes -> {:error, {:proposal_too_large, byte_size(trimmed)}}
      true -> {:ok, trimmed}
    end
  end

  defp pick_interpreter(intake_id, opts) do
    roster = interpreters()

    case Keyword.get(opts, :interpreter) do
      pinned when is_binary(pinned) ->
        if pinned in roster,
          do: {:ok, pinned},
          else: {:error, {:not_a_plane_member, pinned, roster}}

      _ ->
        case interpreter_for(intake_id, roster) do
          nil -> {:error, {:no_interpreter, GlobalSoul.plane_id()}}
          actor -> {:ok, actor}
        end
    end
  end

  defp strip_fences(text) do
    text
    |> String.replace(~r/^\s*```(?:json)?\s*/m, "")
    |> String.replace(~r/```\s*$/m, "")
  end

  defp extract_object(text) do
    case :binary.match(text, "{") do
      :nomatch ->
        nil

      {start, _} ->
        text
        |> binary_part(start, byte_size(text) - start)
        |> balanced()
    end
  end

  defp balanced(text) do
    text
    |> String.to_charlist()
    |> Enum.reduce_while({0, false, false, []}, fn ch, {depth, in_str, esc, acc} ->
      acc = [ch | acc]

      cond do
        esc -> {:cont, {depth, in_str, false, acc}}
        ch == ?\\ and in_str -> {:cont, {depth, in_str, true, acc}}
        ch == ?" -> {:cont, {depth, not in_str, false, acc}}
        in_str -> {:cont, {depth, in_str, false, acc}}
        ch == ?{ -> {:cont, {depth + 1, in_str, false, acc}}
        ch == ?} and depth == 1 -> {:halt, {0, false, false, acc}}
        ch == ?} -> {:cont, {depth - 1, in_str, false, acc}}
        true -> {:cont, {depth, in_str, false, acc}}
      end
    end)
    |> case do
      {0, _, _, acc} -> acc |> Enum.reverse() |> List.to_string()
      _ -> nil
    end
  end

  defp normalize(text),
    do: text |> String.replace(~r/\s+/, " ") |> String.trim() |> String.downcase()

  defp string_or(v, default) when is_binary(v),
    do: if(String.trim(v) == "", do: default, else: String.trim(v))

  defp string_or(_, default), do: default

  defp emit(type, payload) do
    safe(fn -> Crane.EventLog.append(@stream, type, payload) end)
    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp safe(fun) do
    fun.()
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
