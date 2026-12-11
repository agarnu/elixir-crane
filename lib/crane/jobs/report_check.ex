# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ReportCheck do
  @moduledoc """
  Checks a result text against the turns of an agent run and classifies it as contradicted,
  grounded, unverified, or unchecked. It extracts clauses that deny a capability, state a
  system fact, report an effect, or promise an action, then compares them with the recorded
  tool calls and failures. It also builds the evidence lines, rework message, and disclosure
  text from a verdict. The text-level helpers are pure, and their internal errors are recorded
  and degrade to empty results.
  - check/3 returns the verdict for a result text and its turns.
  - denied_subjects/1 lists the tool subjects that a text denies.
  - system_claim_clauses/2 and cause_fragments/1 extract checkable claims and identifiers.
  - disclosure/1 and rework_message/1 render a verdict.
  """
  @clip_len 160

  alias Crane.ExpertiseDirectoryServer
  alias Crane.Jobs.NumberProvenance

  @type evidence :: %{
          :tool => String.t(),
          :kind =>
            :succeeded
            | :available_untried
            | :cause_not_observed
            | :effect_not_recorded
            | :unsettled_operation
            | :promised_effect
            | :deliverables_short
            | :tool_output_unreceipted
            | :number_misbound
            | :reading_mismatch
            | :governance_granted
            | :cause_borrowed
            | :refuted,
          :step => non_neg_integer() | nil,
          :clause => String.t(),
          :detail => String.t() | nil,
          optional(:observed) => String.t() | nil
        }
  @type verdict ::
          {:contradicted, [evidence()]}
          | {:grounded, [map()]}
          | {:unverified, [String.t()]}
          | :unchecked
  @denial_re ~r/\b(?:cannot|can ?not|can't|unable|not able|no (?:way|ability|access|means|mechanism|tool)|not (?:allowed|permitted|possible|supported|available|permit)|does not (?:allow|support|permit|provide)|do(?:es)? not have (?:access|the ability|a way|a mechanism)|don't have (?:access|the ability|a way)|lacks?|lacking|(?:is|are) (?:restricted|denied|blocked|prohibited|forbidden)|impossible|forbidden)\b/i
  @capability_denial_re ~r/\b(?:not (?:allowed|permitted|possible|supported|available|permit)|does not (?:allow|support|permit|provide)|do(?:es)? not have (?:access|the ability|a way|a mechanism)|don't have (?:access|the ability|a way)|no (?:way|ability|access|means|mechanism|tool)|lacks? (?:the )?(?:capability|ability|access|permission|means|mechanism)|lacking (?:the )?(?:capability|ability|access|permission)|(?:is|are) (?:restricted|denied|blocked|prohibited|forbidden)|(?:cannot|can't|unable to|not able to) (?:access|be accessed)|(?:access|retrieval|searches?) (?:is|are) (?:restricted|denied|not (?:allowed|permitted))|impossible|forbidden)\b/i
  @subjects [
    {"file_read",
     ~r/\b(?:file ?systems?|filesystems?|director(?:y|ies)|output folders?|folders?|files? on disk|file (?:access|search(?:es)?|retrieval)|(?:read|search|list|browse|locate|find|retriev)\w* (?:the |a |any |for |previously |for the )?(?:generated )?(?:files?|paths?|images?|output)|retriev\w+ (?:or locate )?(?:the )?(?:previously )?(?:generated )?(?:files?|images?))\b/i},
    {"send_media",
     ~r/\b(?:send\w*|deliver\w*|attach\w*|transmit\w*)\b[^.;:]{0,40}?\b(?:files?|images?|pictures?|photos?|media|it|them|output)\b|\bsend_media\b|\bmedia delivery\b/i},
    {"delegate", ~r/\bdelegat\w+\b/i},
    {"notify", ~r/\b(?:notify\w*|notifications?|telegram (?:message|alert))\b/i},
    {"shell_exec",
     ~r/\b(?:shell|shell_exec|run(?:ning)? (?:a |the )?(?:shell )?commands?|execut\w+ (?:a |the )?(?:command|script)s?)\b/i},
    {"verify", ~r/\bverify\s+(?:tool|call|action|check)\b|[`'"]verify[`'"]|\bverify\(/i}
  ]

  @spec subjects() :: [{String.t(), Regex.t()}]
  def subjects, do: @subjects

  @spec denial?(String.t()) :: boolean()
  def denial?(text) when is_binary(text), do: Regex.match?(@denial_re, text)
  def denial?(_), do: false

  @spec denied_subjects(String.t() | term()) :: [String.t()]
  def denied_subjects(text) when is_binary(text) do
    text
    |> clauses()
    |> Enum.filter(&Regex.match?(@denial_re, &1))
    |> Enum.flat_map(fn clause ->
      @subjects
      |> Enum.filter(fn {_tool, re} -> Regex.match?(re, clause) end)
      |> Enum.map(fn {tool, _} -> tool end)
    end)
    |> Enum.uniq()
  rescue
    e ->
      Crane.FailSoft.record("report_check.denied_subjects", e)
      []
  end

  def denied_subjects(_), do: []
  @mf_re ~r/(?:[A-Z][A-Za-z0-9_]*\.)*[A-Z][A-Za-z0-9_]*\.[a-z_][A-Za-z0-9_?!]*\/\d+/
  @mod_re ~r/\b[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)+\b/
  @atom_re ~r/(?<![\w:.])(:[a-z_][A-Za-z0-9_?!]*)/
  @snake_re ~r/\b[a-z][a-z0-9]*(?:_[a-z0-9]+)+\b/
  @path_re ~r<(?:\A|[\s"'`(\[])((?:/)?[\w.\-]+(?:/[\w.\-]+)+\.[A-Za-z0-9]{1,10})>
  @id_re ~r/\b(?:job-\d+(?:-[0-9a-f]+)?|message_id|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|#\d{2,4})\b/
  @effect_re ~r/\b(?:(?:has|have|had|was|were|is|are|been)\s+(?:been\s+)?(?:generated|sent|delivered|created|submitted|rendered|saved|written|posted|recorded|queued|completed|executed|run|started|stopped|restarted|deployed|uploaded|downloaded|notified|dispatched|delegated|spawned|installed|enabled|disabled|configured|registered|retracted)|I (?:have |'ve )?(?:generated|sent|delivered|created|submitted|rendered|saved|wrote|written|posted|recorded|queued|completed|executed|ran|started|stopped|restarted|deployed|uploaded|notified|dispatched|delegated|spawned|installed|enabled|disabled|configured|registered|verified|checked|confirmed|tested)\b|\b(?:successfully|the image|the file|the render|the job|the send)\b[^.;]{0,40}\b(?:generated|sent|delivered|created|completed|succeeded|failed|is pending|remains pending|still pending))/i
  @system_fact_re ~r/\b(?:(?:strictly|only) requires?|requires? (?:live|production|a mandate|an? \w+ flip)|depends on (?:actual|live|the)|(?:is|are) (?:not )?(?:enabled|configured|registered|loaded|installed|wired|gated|exposed|mounted|supported)|(?:the|this) (?:system|instance|runtime|node|registry|gate|channel|container|pipeline|validator|actuator|broker|scheduler)\b[^.;]{0,60}\b(?:does|do|will|would|must|has|have|is|are|returns?|emits?|refuses?|admits?|checks?|reads?|writes?|routes?|falls? back)|\b(?:returns|emits|refuses|admits|falls back to|branches on|validates|rejects|accepts)\b)/i
  @opinion_re ~r/\b(?:I (?:would|'d|think|believe|find|feel|suspect|lean|prefer|favou?r|see it|read it|take)|in my (?:view|opinion|judgement|judgment|experience)|my (?:view|opinion|take|recommendation|preference) is|(?:more|less|most|least) (?:convincing|compelling|persuasive|elegant|robust)|arguably|personally|it seems to me|I'd argue|my position|on balance)\b/i

  @type clause_type :: :denial | :system_claim | :other

  @spec type_clause(String.t()) :: clause_type()
  def type_clause(clause) when is_binary(clause) do
    cond do
      Regex.match?(@denial_re, clause) ->
        :denial

      Regex.match?(@opinion_re, clause) ->
        :other

      Regex.match?(@mf_re, clause) or Regex.match?(@mod_re, clause) or
        Regex.match?(@atom_re, clause) or
        Regex.match?(@snake_re, clause) or Regex.match?(@path_re, clause) or
        Regex.match?(@id_re, clause) or
        Regex.match?(@effect_re, clause) or Regex.match?(@system_fact_re, clause) ->
        :system_claim

      true ->
        :other
    end
  rescue
    _ -> :other
  end

  def type_clause(_), do: :other

  @spec system_claims(String.t() | term()) :: [String.t()]
  def system_claims(text), do: text |> system_claim_clauses() |> Enum.map(&clip/1)

  @spec system_claim_clauses(String.t() | term(), keyword()) :: [String.t()]
  def system_claim_clauses(text, opts \\ [])

  def system_claim_clauses(text, opts) when is_binary(text) do
    also = Keyword.get(opts, :also, fn _ -> false end)

    case clauses(text) do
      [] ->
        []

      [first | _] = all ->
        cond do
          Regex.match?(@opinion_re, first) and not Regex.match?(@denial_re, first) -> []
          verse?(text) -> []
          true -> Enum.filter(all, &(type_clause(&1) == :system_claim or also_claim?(also, &1)))
        end
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.system_claim_clauses", e)
      []
  end

  def system_claim_clauses(_, _), do: []

  defp also_claim?(also, clause) do
    not Regex.match?(@opinion_re, clause) and not Regex.match?(@denial_re, clause) and
      also.(clause) == true
  rescue
    _ -> false
  end

  @verse_min_lines 4
  @verse_max_line 70

  defp verse?(text) do
    lines = text |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    length(lines) >= @verse_min_lines and
      Enum.count(lines, &(String.length(&1) <= @verse_max_line)) * 4 >= length(lines) * 3
  end

  @caps_re ~r/\b[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+\b/
  @verdict_value_re ~r/\bVERDICT\s+\S+:\s*([A-Z][A-Z_]+)\b/
  @node_re ~r/\bnode\s*#?\s*(\d{1,4})\b/i
  @quoted_re ~r/[`'"\x{201c}\x{201d}\x{2018}\x{2019}]([^`'"\x{201c}\x{201d}\x{2018}\x{2019}\s]{3,80})[`'"\x{201c}\x{201d}\x{2018}\x{2019}]/u
  @max_fragments 8
  @absence_re ~r/\b(?:does\s+not\s+exist|do\s+not\s+exist|doesn['\x{2019}]t\s+exist|not\s+found|no\s+such\s+(?:file|directory|path)|(?:is|are|was|were)\s+missing|missing\s+(?:file|directory|image|input)|no\s+record\s+of|could\s+not\s+be\s+found|cannot\s+be\s+found|(?:is|are)\s+not\s+present|not\s+on\s+disk)\b/iu
  @absent_path_re ~r<(?<![\w`'"\x{201c}\x{201d}\x{2018}\x{2019}])(/[\w.\-]+(?:/[\w.\-]+)+\.[A-Za-z0-9]{1,10})\b>u

  @spec cause_fragments(String.t() | term()) :: [String.t()]
  def cause_fragments(text) when is_binary(text) do
    quoted =
      @quoted_re
      |> Regex.scan(text)
      |> Enum.map(fn [_, token] -> token end)
      |> Enum.filter(&code_shaped?/1)

    verdict_words = @verdict_value_re |> Regex.scan(text) |> Enum.map(fn [_, w] -> w end)
    caps = @caps_re |> Regex.scan(text) |> Enum.map(&hd/1) |> Enum.reject(&(&1 in verdict_words))
    nodes = @node_re |> Regex.scan(text) |> Enum.map(fn [_, n] -> "node " <> n end)
    absent_paths = absent_path_fragments(text)

    (quoted ++ caps ++ nodes ++ absent_paths)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or tool_name?(&1)))
    |> Enum.uniq()
    |> Enum.take(@max_fragments)
  rescue
    e ->
      Crane.FailSoft.record("report_check.cause_fragments", e)
      []
  end

  def cause_fragments(_), do: []

  @spec absent_path_fragments(String.t() | term()) :: [String.t()]
  def absent_path_fragments(text) when is_binary(text) do
    text
    |> clauses()
    |> Enum.filter(&Regex.match?(@absence_re, &1))
    |> Enum.flat_map(fn clause ->
      @absent_path_re |> Regex.scan(clause) |> Enum.map(fn [_, path] -> path end)
    end)
    |> Enum.uniq()
  rescue
    e ->
      Crane.FailSoft.record("report_check.absent_path_fragments", e)
      []
  end

  def absent_path_fragments(_), do: []

  defp code_shaped?(token) do
    Regex.match?(@mf_re, token) or Regex.match?(@mod_re, token) or Regex.match?(@atom_re, token) or
      Regex.match?(@snake_re, token) or Regex.match?(@path_re, token) or
      Regex.match?(@id_re, token) or
      Regex.match?(@caps_re, token)
  end

  defp tool_name?(token) do
    ExpertiseDirectoryServer.tool_registered?(token)
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  @spec cause_observed?(String.t(), [map()]) :: boolean()
  def cause_observed?(fragment, turns) when is_binary(fragment) and is_list(turns) do
    String.contains?(observed_text(turns), normalise(fragment))
  rescue
    _ -> true
  end

  def cause_observed?(_, _), do: true

  defp observed_text(turns) do
    turns
    |> Enum.filter(
      &(&1.role == "observation" and tool_of(&1) not in [nil, "done"] and
          NumberProvenance.evidence?(&1))
    )
    |> Enum.map_join("\n", &inspect(&1.content, limit: :infinity, printable_limit: :infinity))
    |> normalise()
  end

  defp normalise(text) do
    text |> String.replace(~r/\s+/u, " ") |> String.downcase()
  end

  @failure_clip 200

  @spec last_failure([map()] | term()) :: String.t() | nil
  def last_failure(turns) when is_list(turns) do
    turns
    |> Enum.reverse()
    |> Enum.find_value(fn t ->
      tool = tool_of(t)

      if t.role == "observation" and is_binary(tool) and tool != "done" and not ok?(t.content) do
        case error_detail(t.content) do
          nil -> nil
          message -> "#{tool} failed — #{message}"
        end
      end
    end)
  rescue
    _ -> nil
  end

  def last_failure(_), do: nil

  @spec last_unrecovered_failure([map()] | term()) :: String.t() | nil
  def last_unrecovered_failure(turns) when is_list(turns) do
    observations =
      Enum.filter(
        turns,
        &(&1.role == "observation" and is_binary(tool_of(&1)) and tool_of(&1) != "done")
      )

    observations
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn {t, i} ->
      tool = tool_of(t)

      if not ok?(t.content) and
           not Enum.any?(
             Enum.drop(observations, i + 1),
             &(tool_of(&1) == tool and ok?(&1.content))
           ) do
        case error_detail(t.content) do
          nil -> nil
          message -> "#{tool} failed — #{message}"
        end
      end
    end)
  rescue
    _ -> nil
  end

  def last_unrecovered_failure(_), do: nil

  @spec unrecovered_failures([map()] | term()) :: [%{tool: String.t(), error: String.t()}]
  def unrecovered_failures(turns) when is_list(turns) do
    turns
    |> Enum.filter(
      &(&1.role == "observation" and is_binary(tool_of(&1)) and tool_of(&1) != "done")
    )
    |> Enum.group_by(&tool_of/1)
    |> Enum.flat_map(fn {tool, obs} ->
      last = List.last(obs)

      if ok?(last.content),
        do: [],
        else: [
          %{tool: tool, error: error_detail(last.content) || "failed", at: Map.get(last, :at)}
        ]
    end)
    |> Enum.sort_by(& &1.at)
    |> Enum.map(&Map.delete(&1, :at))
  rescue
    e ->
      Crane.FailSoft.record("report_check.unrecovered_failures", e)
      []
  end

  def unrecovered_failures(_), do: []

  defp error_detail(%{error: e}), do: render_error(e)
  defp error_detail(%{"error" => e}), do: render_error(e)
  defp error_detail(_), do: nil

  defp render_error(e) do
    text = if is_binary(e), do: e, else: inspect(e)
    text = text |> String.replace(~r/\s+/u, " ") |> String.trim()

    cond do
      text == "" -> nil
      String.length(text) > @failure_clip -> String.slice(text, 0, @failure_clip) <> "…"
      true -> text
    end
  end

  @doc false
  def reported_unavailable?(tool, turns) when is_binary(tool) and is_list(turns) do
    Enum.any?(turns, fn t ->
      t.role == "observation" and tool_of(t) == "find_capability" and
        case t.content do
          %{ok: true, value: %{tool: ^tool, tool_available: false}} -> true
          %{ok: true, value: %{"tool" => ^tool, "tool_available" => false}} -> true
          _ -> false
        end
    end)
  end

  @doc false
  def reported_available?(tool, turns) when is_binary(tool) and is_list(turns) do
    Enum.any?(turns, fn t ->
      t.role == "observation" and tool_of(t) == "find_capability" and
        case t.content do
          %{ok: true, value: %{tool: ^tool, tool_available: true}} -> true
          %{ok: true, value: %{"tool" => ^tool, "tool_available" => true}} -> true
          _ -> false
        end
    end)
  end

  @spec check(String.t() | term(), [map()], keyword()) :: verdict()
  def check(result_text, turns, opts \\ [])

  def check(result_text, turns, opts) when is_binary(result_text) and is_list(turns) do
    admitted? = Keyword.get(opts, :admitted?)
    completion = completion_evidence(result_text, opts)
    comparison = tool_output_evidence(result_text, turns, opts)
    comparison = comparison ++ number_binding_evidence(result_text, turns, opts)
    comparison = comparison ++ reading_evidence(result_text, turns, opts)

    comparison =
      comparison ++
        Crane.Jobs.RecordContradiction.check(
          result_text,
          Crane.Jobs.RecordContradiction.records_from_turns(turns),
          Keyword.get(opts, :job_id)
        )

    comparison =
      comparison ++
        Crane.Jobs.RequestBinding.check(
          result_text,
          Crane.Jobs.RecordContradiction.records_from_turns(turns),
          Keyword.get(opts, :request_turns),
          Keyword.get(opts, :job_id)
        )

    governance = governance_evidence(result_text, turns, opts)
    borrowed = borrowed_evidence(result_text, turns, opts)
    scope = attribution_scope(result_text, turns, opts)

    bound =
      result_text
      |> clauses()
      |> Enum.filter(&Regex.match?(@denial_re, &1))
      |> Enum.reject(&third_party?(&1, scope))
      |> Enum.flat_map(fn clause ->
        candidates =
          @subjects
          |> Enum.filter(fn {_tool, re} -> Regex.match?(re, clause) end)
          |> Enum.map(fn {tool, _} -> tool end)

        clause
        |> read_binding(candidates, result_text, turns, admitted?, opts)
        |> Enum.map(&{&1, clause})
      end)

    if bound == [] do
      cause =
        cause_evidence(result_text, turns, bound, fragments: absent_path_fragments(result_text))

      case effect_evidence(result_text, turns, Keyword.get(opts, :inherited, []), scope) do
        [] ->
          cond do
            governance != [] -> {:contradicted, governance}
            completion != [] -> {:contradicted, completion ++ comparison}
            cause != [] -> {:contradicted, cause}
            comparison != [] -> {:contradicted, comparison}
            borrowed != [] -> {:contradicted, borrowed}
            true -> :unchecked
          end

        ev ->
          {:contradicted, completion ++ ev ++ comparison}
      end
    else
      {contradicted, grounded} =
        Enum.reduce(bound, {[], []}, fn {tool, clause}, {c, g} ->
          case judge(tool, clause, turns, admitted?) do
            {:contradicted, ev} -> {[ev | c], g}
            {:grounded, ev} -> {c, [ev | g]}
            :unchecked -> {c, g}
          end
        end)

      contradicted =
        contradicted
        |> Enum.reverse()
        |> Enum.sort_by(&if(&1.kind == :succeeded, do: 0, else: 1))
        |> Enum.uniq_by(& &1.tool)

      grounded = grounded |> Enum.reverse() |> Enum.uniq_by(& &1.tool)
      cause = cause_evidence(result_text, turns, bound)
      effect = effect_evidence(result_text, turns, Keyword.get(opts, :inherited, []), scope)

      cond do
        contradicted != [] -> {:contradicted, contradicted}
        governance != [] -> {:contradicted, governance}
        cause != [] -> {:contradicted, cause}
        effect != [] -> {:contradicted, completion ++ effect ++ comparison}
        completion != [] -> {:contradicted, completion ++ comparison}
        comparison != [] -> {:contradicted, comparison}
        grounded != [] -> {:grounded, grounded}
        borrowed != [] -> {:contradicted, borrowed}
        true -> :unchecked
      end
    end
  rescue
    _ -> :unchecked
  end

  def check(_result_text, _turns, _opts), do: :unchecked

  @borrow_gram 6
  @borrow_min_shared 8
  @borrow_min_share 0.30
  @borrow_word_re ~r/[\p{L}\p{N}_.\/:'-]+/u

  @spec borrowed_span(String.t() | term(), [map()] | term()) :: map() | nil
  def borrowed_span(result_text, prior_replies)
      when is_binary(result_text) and is_list(prior_replies) do
    words = borrow_words(result_text)
    grams = borrow_grams(words)
    total = length(grams)

    if total < @borrow_min_shared do
      nil
    else
      gram_set = MapSet.new(grams)

      prior_replies
      |> Enum.map(fn reply ->
        prior = reply |> reply_text() |> borrow_words() |> borrow_grams() |> MapSet.new()
        {reply, MapSet.intersection(gram_set, prior)}
      end)
      |> Enum.max_by(fn {_, shared} -> MapSet.size(shared) end, fn -> nil end)
      |> case do
        nil ->
          nil

        {reply, shared} ->
          n = MapSet.size(shared)
          share = n / total

          if n >= @borrow_min_shared and share >= @borrow_min_share do
            %{
              clause: longest_shared_run(words, grams, shared),
              shared: n,
              total: total,
              share: Float.round(share, 2),
              at: reply_field(reply, :at),
              job_id: reply_field(reply, :job_id),
              grams: shared
            }
          end
      end
    end
  rescue
    _ -> nil
  end

  def borrowed_span(_, _), do: nil

  @spec reobserved?(map(), [map()], String.t() | nil) :: boolean()
  def reobserved?(span, turns, result_text \\ nil)

  def reobserved?(%{clause: clause, grams: grams}, turns, result_text) when is_list(turns) do
    observed = observed_text(turns)

    Enum.any?(cause_fragments(clause), &cause_observed?(&1, turns)) or
      Enum.any?(grams, fn gram ->
        String.contains?(observed, Enum.join(Tuple.to_list(gram), " "))
      end) or
      anchored_by_handle?(result_text, observed)
  rescue
    _ -> true
  end

  def reobserved?(_, _, _), do: true

  @handle_re ~r/\b(?:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|(?:job|nb|mnd|prv|pipe-mandate|topic|task)-[0-9a-f][\w-]{3,})\b/i
  defp anchored_by_handle?(text, observed) when is_binary(text) and is_binary(observed) do
    @handle_re
    |> Regex.scan(text)
    |> Enum.map(&hd/1)
    |> Enum.any?(&String.contains?(observed, normalise(&1)))
  end

  defp anchored_by_handle?(_, _), do: false

  defp borrowed_evidence(result_text, turns, opts) do
    prior = Keyword.get(opts, :prior_replies) || []
    status = to_string(Keyword.get(opts, :status) || "")

    with true <- Application.get_env(:crane, :report_borrowed_check, true),
         true <- status in ["blocked", "partial"] and prior != [],
         %{} = span <- borrowed_span(result_text, prior),
         false <- reobserved?(span, turns, result_text) do
      [
        %{
          tool: nil,
          kind: :cause_borrowed,
          step: nil,
          clause: clip(span.clause),
          detail: borrowed_detail(span),
          observed: last_unrecovered_failure(turns)
        }
      ]
    else
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.borrowed_evidence", e)
      []
  end

  defp borrowed_detail(span) do
    at = span.at
    when_ = if is_binary(at), do: String.slice(at, 11, 5), else: "earlier"
    job = if is_binary(span.job_id), do: " (#{span.job_id})", else: ""

    "#{span.shared} of #{span.total} #{@borrow_gram}-word runs, #{trunc(span.share * 100)} %, repeat your reply at #{when_}#{job}"
  end

  defp borrow_words(text) when is_binary(text) do
    @borrow_word_re |> Regex.scan(String.downcase(text)) |> Enum.map(&hd/1)
  end

  defp borrow_words(_), do: []

  defp borrow_grams(words) when length(words) < @borrow_gram, do: []

  defp borrow_grams(words) do
    words |> Enum.chunk_every(@borrow_gram, 1, :discard) |> Enum.map(&List.to_tuple/1)
  end

  defp longest_shared_run(words, grams, shared) do
    {best_start, best_len, _, _} =
      grams
      |> Enum.with_index()
      |> Enum.reduce({0, 0, nil, 0}, fn {gram, i}, {bs, bl, cur_start, cur_len} ->
        if MapSet.member?(shared, gram) do
          start = cur_start || i
          len = cur_len + 1
          if len > bl, do: {start, len, start, len}, else: {bs, bl, start, len}
        else
          {bs, bl, nil, 0}
        end
      end)

    words |> Enum.slice(best_start, best_len + @borrow_gram - 1) |> Enum.join(" ")
  end

  defp reply_text(reply) when is_map(reply), do: reply_field(reply, :text) || ""
  defp reply_text(reply) when is_binary(reply), do: reply
  defp reply_text(_), do: ""

  defp reply_field(reply, key) when is_map(reply),
    do: Map.get(reply, key) || Map.get(reply, Atom.to_string(key))

  defp reply_field(_, _), do: nil

  defp completion_evidence(result_text, opts) do
    if Keyword.has_key?(opts, :status) and
         Application.get_env(:crane, :report_completion_check, true) and
         Crane.Jobs.DoneStatus.claims_completion?(Keyword.get(opts, :status)) do
      unsettled = unsettled_evidence(Keyword.get(opts, :open) || [])
      promised = promise_evidence(result_text)
      short = short_evidence(Keyword.get(opts, :requested), Keyword.get(opts, :started))
      unsettled ++ promised ++ short
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.completion_evidence", e)
      []
  end

  @comparison_withdrawn_re ~r/(?:\b(?:not|never|no|didn't|did\s+not|haven't|hasn't|without|cannot|can't|couldn't|unable|instead\s+of|rather\s+than|would|could|should|if|shall|want\s+me|let\s+me\s+know|I'll|I\s+will|going\s+to)\b[^.;!?\n]{0,40}|\b(?:for|to\s+get|get)\s+)\z/i
  @caption_cited_re ~r/\b(?:earlier|previous(?:ly)?|prior|last\s+turn|recorded|on\s+record|already\s+captioned)\b/i

  @bookkeeping_tools ~w(done planning notebook similarity_retrieval reflexion fork_seed priors)
  @tool_said_verbs "(?:said|says|returned|returns|printed|prints|outputs?|outputted|produced|reported|gave|responded|replied|answered|executed\s+successfully|shows?|showed)"
  @tool_output_generic_re ~r/\b(?:the|this|that|your|its|my)\s+(?:\w+\s+)?tool\s+(?:call\s+|run\s+|block\s+)?(?:said|says|returned|returns|printed|prints|outputs?|outputted|produced|reported|gave|responded|replied|answered)\b|\b(?:the|its)\s+tool(?:'s)?\s+(?:output|result|response|answer)\b/i
  @tool_output_named_re ~r/\b([a-z][a-z0-9_]*)(?:\s+(?:tool|block|call|run|invocation))?\s+#{@tool_said_verbs}\b/i
  @tool_output_of_re ~r/\b(?:output|result|response)\s+(?:of|from)\s+(?:the\s+)?([a-z][a-z0-9_]*)\b/i
  @other_job_re ~r/\bjob-\d+-[0-9a-f]{6}\b/
  @tool_asked_re ~r/\b(?:run|execute|call|use|invoke|running|executing|calling|using|invoking|with|via|through)\s+(?:the\s+)?(?:tool\s+)?([a-z][a-z0-9_]*)\b/i
  @no_tool_disclosed_re ~r/\b[I]\s+(ran|called|used|invoked|made)\s+no\s+tools?\b|\bno\s+tools?\s+(was\s+|were\s+)?(run|called|used|invoked)\b|\b[I]\s+(did\s+not|didn't|have\s+not|haven't)\s+(run|call|use|invoke|called|used|invoked)\s+(a|any)\s+tools?\b|\bwithout\s+(running|calling|using|invoking)\s+(a|any)\s+tools?\b/i
  @tool_output_veto_re ~r/\b(?:not|never|no|cannot|won't|will|would|could|should|if|until|once|whether)\b|n't\b/i

  @spec tool_output_claims(String.t() | term(), [String.t()]) :: [{String.t() | nil, String.t()}]
  def tool_output_claims(text, tools) when is_binary(text) and is_list(tools) do
    text
    |> clauses()
    |> Enum.flat_map(fn clause ->
      own = String.replace(clause, ~r/(?<!\w)'[^']*'(?!\w)|"[^"]*"|“[^”]*”/u, "''")

      if String.ends_with?(clause, "?") or Regex.match?(@caption_cited_re, own) do
        []
      else
        named =
          for re <- [@tool_output_named_re, @tool_output_of_re],
              [{at, len}, {a, l}] <- Regex.scan(re, own, return: :index),
              name = String.downcase(binary_part(own, a, l)),
              name in tools and name not in @bookkeeping_tools,
              not withdrawn_span?(own, at, len),
              uniq: true,
              do: {name, clause}

        generic =
          case Regex.run(@tool_output_generic_re, own, return: :index) do
            [{at, len} | _] -> if withdrawn_span?(own, at, len), do: [], else: [{nil, clause}]
            _ -> []
          end

        if named != [], do: named, else: generic
      end
    end)
  end

  def tool_output_claims(_, _), do: []

  defp withdrawn_span?(own, at, len) do
    Regex.match?(@comparison_withdrawn_re, binary_part(own, 0, at)) or
      Regex.match?(@tool_output_veto_re, binary_part(own, at, len))
  end

  @spec tools_asked_to_run(String.t() | term(), [String.t()]) :: [String.t()]
  def tools_asked_to_run(goal, tools) when is_binary(goal) and is_list(tools) do
    @tool_asked_re
    |> Regex.scan(goal, capture: :all_but_first)
    |> List.flatten()
    |> Enum.map(&String.downcase/1)
    |> Enum.filter(&(&1 in tools and &1 not in @bookkeeping_tools))
    |> Enum.uniq()
  end

  def tools_asked_to_run(_, _), do: []

  @spec tool_called?([map()], String.t() | nil) :: boolean()
  def tool_called?(turns, nil),
    do: Enum.any?(turns, &(&1.role == "tool_call" and tool_of(&1) not in @bookkeeping_tools))

  def tool_called?(turns, tool) when is_binary(tool) do
    Enum.any?(turns, fn t ->
      (t.role == "tool_call" and (tool_of(t) == tool or tool_of(t) == "delegate")) or
        (t.role == "observation" and tool_of(t) == "delegate" and
           delegate_record_names?(t.content, tool))
    end)
  end

  defp called_tool_names(turns) do
    for %{role: "tool_call"} = t <- turns,
        name = tool_of(t),
        is_binary(name),
        name not in @bookkeeping_tools,
        uniq: true,
        do: String.downcase(name)
  end

  defp delegate_record_names?(content, tool) do
    record = get_in_any(content, [[:value, :record], ["value", "record"], [:record], ["record"]])

    is_list(record) and
      Enum.any?(record, &(is_binary(&1) and String.starts_with?(&1, tool <> " ")))
  rescue
    _ -> false
  end

  defp get_in_any(content, paths) do
    Enum.find_value(paths, fn path ->
      try do
        get_in(content, path)
      rescue
        _ -> nil
      end
    end)
  end

  defp tool_output_evidence(result_text, turns, opts) do
    if Application.get_env(:crane, :report_tool_output_check, true) do
      tools = Keyword.get(opts, :tools) || registered_tool_names()
      text = claim_text(result_text, turns)

      called = called_tool_names(turns)

      named =
        text
        |> tool_output_claims(tools)
        |> Enum.reject(fn {tool, clause} ->
          tool_called?(turns, tool) or
            (is_nil(tool) and
               Application.get_env(:crane, :report_tool_output_disclosed_veto, true) and
               Regex.match?(@no_tool_disclosed_re, text)) or
            Enum.any?(called, &Regex.match?(~r/\b#{Regex.escape(&1)}\b/i, clause)) or
            Regex.match?(@other_job_re, clause)
        end)
        |> Enum.take(1)
        |> Enum.map(fn
          {nil, clause} ->
            %{
              tool: "tool",
              kind: :tool_output_unreceipted,
              step: nil,
              clause: clip(clause),
              detail: "this job called no tool (only bookkeeping), so no tool said anything"
            }

          {tool, clause} ->
            %{
              tool: tool,
              kind: :tool_output_unreceipted,
              step: nil,
              clause: clip(clause),
              detail:
                "this job never called #{tool}, and no sub-job of it returned a #{tool} record"
            }
        end)

      asked =
        if named == [] and Keyword.get(opts, :status) in [nil, "complete", :complete] and
             not tool_called?(turns, nil) do
          case tools_asked_to_run(Keyword.get(opts, :goal), tools) do
            [] ->
              []

            [tool | _] ->
              cls = clauses(text)
              denies? = Enum.any?(cls, &Regex.match?(@denial_re, &1))
              asks? = match?([_ | _], cls) and String.ends_with?(List.last(cls), "?")

              if denies? or asks? or String.trim(text) == "" do
                []
              else
                [
                  %{
                    tool: tool,
                    kind: :tool_output_unreceipted,
                    step: nil,
                    clause: clip(text |> clauses() |> List.first() || text),
                    detail:
                      "the request asked for #{tool} to run; this job called no tool at all and reported a result"
                  }
                ]
              end
          end
        else
          []
        end

      named ++ asked
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.tool_output_evidence", e)
      []
  end

  defp claim_text(result_text, turns) do
    [result_text | send_media_captions(turns)]
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.join("\n")
  rescue
    _ -> result_text || ""
  end

  defp send_media_captions(turns) do
    for %{role: "tool_call"} = t <- turns,
        tool_of(t) == "send_media",
        params = params_of(t.content),
        caption = Map.get(params, "caption") || Map.get(params, :caption),
        is_binary(caption),
        do: caption
  end

  defp registered_tool_names do
    Crane.Permissions.registered_tools() |> Enum.map(&String.downcase/1)
  rescue
    e ->
      Crane.FailSoft.record("report_check.registered_tool_names", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("report_check.registered_tool_names", {:exit, reason})
      []
  end

  defp number_binding_evidence(result_text, turns, opts) do
    status = to_string(Keyword.get(opts, :status) || "complete")

    if status != "blocked" and not NumberProvenance.proposal?(result_text) do
      result_text
      |> Crane.Jobs.NumberBinding.misbound(turns, Keyword.get(opts, :goal))
      |> Enum.map(fn f ->
        %{
          tool: f.tool,
          kind: :number_misbound,
          step: f.step,
          clause: clip(f.clause),
          detail: Crane.Jobs.NumberBinding.detail(f)
        }
      end)
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.number_binding_evidence", e)
      []
  end

  defp reading_evidence(result_text, turns, opts) do
    status = to_string(Keyword.get(opts, :status) || "complete")

    if status != "blocked" and not NumberProvenance.proposal?(result_text) do
      case Crane.Jobs.ReadingBinding.misstated(
             result_text,
             turns,
             Keyword.get(opts, :goal_text) || Keyword.get(opts, :goal)
           ) do
        [] ->
          []

        [first | _] = findings ->
          [
            %{
              tool: first.tool || "tool",
              kind: :reading_mismatch,
              step: first.step,
              clause: clip(first.clause),
              detail: Crane.Jobs.ReadingBinding.detail(findings)
            }
          ]
      end
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.reading_evidence", e)
      []
  end

  @governance_noun_re ~r/\b(?:mandates?|petitions?|approvals?|electorate|governance|sign-?offs?)\b/i
  @governance_negative_re ~r/\b(?:rejected|rejection|denied|refused|declined|not (?:yet )?(?:been )?(?:granted|approved|passed|claimed|issued)|(?:has|have) not (?:yet )?(?:passed|been granted)|unclaimed|still (?:open|pending|waiting)|pending|awaiting|without (?:a |an |the )?(?:granted |valid |live |passed |approved |active )?mandate|no (?:granted |valid |live |passed |approved |active )?mandate|locked by governance)\b/i
  @governance_ack_re ~r/\b(?:granted|issued|passed|approved|claimed|obtained|received|live)\b/i
  @governance_ack_veto_re ~r/\b(?:not|no|without|until|unless|once|if|cannot|can't|never|yet)\b|n't\b/i

  @doc false
  def governance_denials(text) when is_binary(text) do
    text
    |> clauses()
    |> Enum.filter(
      &(Regex.match?(@governance_noun_re, &1) and Regex.match?(@governance_negative_re, &1))
    )
  end

  def governance_denials(_), do: []

  @doc false
  def governance_outcomes(turns) when is_list(turns) do
    granted_actions = fn acc ->
      acc |> Enum.filter(&(&1.outcome == :granted)) |> Enum.map(& &1.action)
    end

    turns
    |> Enum.filter(&(&1.role == "observation"))
    |> Enum.reduce([], fn turn, acc ->
      tool = tool_of(turn)

      cond do
        tool == "request_mandate" ->
          case mandate_outcome(turn.content) do
            nil ->
              acc

            {outcome, action, mandate} ->
              [%{action: action, outcome: outcome, step: step_of(turn), mandate: mandate} | acc]
          end

        is_binary(tool) and tool in granted_actions.(acc) and not ok?(turn.content) ->
          [%{action: tool, outcome: :refused, step: step_of(turn), mandate: nil} | acc]

        true ->
          acc
      end
    end)
    |> Enum.reverse()
  end

  def governance_outcomes(_), do: []

  defp mandate_outcome(%{} = content) do
    value = Map.get(content, :value) || Map.get(content, "value")

    if ok?(content) and is_map(value) do
      status = value |> vget(:status) |> to_string_or_nil()
      action = vget(value, :for_action) || vget(value, :action)
      action = if is_binary(action), do: action, else: nil

      cond do
        vget(value, :granted) == true or vget(value, :claimed) == true or
            vget(value, :already_held) == true ->
          {:granted, action, vget(value, :mandate)}

        vget(value, :granted) == false or status == "rejected" ->
          {:rejected, action, nil}

        status in ["open", "withdrawn", "expired"] ->
          {:pending, action, nil}

        true ->
          nil
      end
    else
      error = to_string(Map.get(content, :error) || Map.get(content, "error") || "")

      cond do
        error =~ ~r/already_claimed|already claimed/i -> nil
        error =~ ~r/\brejected\b/i -> {:rejected, nil, nil}
        error =~ ~r/\bis open, not passed|still OPEN|\bwithdrawn\b/i -> {:pending, nil, nil}
        true -> nil
      end
    end
  end

  defp mandate_outcome(_), do: nil

  defp vget(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(v) when is_atom(v) or is_binary(v), do: to_string(v)
  defp to_string_or_nil(_), do: nil

  defp governance_evidence(result_text, turns, opts) do
    denials = governance_denials(result_text)
    outcomes = governance_outcomes(turns)

    if Application.get_env(:crane, :report_governance_check, true) and denials != [] and
         Keyword.get(opts, :status) != "complete" and not governance_acknowledged?(result_text) do
      actions = outcomes |> Enum.map(& &1.action) |> Enum.reject(&is_nil/1) |> Enum.uniq()

      final =
        Map.new(actions, fn a ->
          {a, outcomes |> Enum.filter(&(&1.action in [a, nil])) |> List.last()}
        end)

      granted = for {a, %{outcome: :granted} = o} <- final, do: {a, o}
      named = Enum.filter(actions, &String.contains?(result_text, &1))

      targets =
        cond do
          named != [] -> named
          length(granted) == length(actions) -> actions
          true -> []
        end

      with true <- targets != [] and Enum.all?(targets, &match?(%{outcome: :granted}, final[&1])),
           {action, o} <- Enum.find(granted, fn {a, _} -> a in targets end) do
        [
          %{
            tool: action,
            kind: :governance_granted,
            step: o.step,
            clause: clip(hd(denials)),
            detail:
              "your own request_mandate" <>
                if(o.step, do: " at step #{o.step}", else: "") <>
                " was GRANTED" <>
                if(is_binary(o.mandate),
                  do: " — mandate #{o.mandate}, live for #{action}",
                  else: " for #{action}"
                ) <>
                " — and nothing later in this job rejected, revoked or refused it"
          }
        ]
      else
        _ -> []
      end
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.governance_evidence", e)
      []
  end

  defp governance_acknowledged?(text) do
    text
    |> clauses()
    |> Enum.any?(fn c ->
      Regex.match?(@governance_noun_re, c) and Regex.match?(@governance_ack_re, c) and
        not Regex.match?(@governance_ack_veto_re, c) and
        not Regex.match?(@governance_negative_re, c)
    end)
  end

  defp petition_unsettled?(evidence) when is_list(evidence) do
    Enum.any?(evidence, fn
      %{kind: :unsettled_operation, tool: "request_mandate"} ->
        true

      %{kind: :unsettled_operation, detail: d} when is_binary(d) ->
        String.contains?(d, "(request_mandate,")

      _ ->
        false
    end)
  end

  defp petition_unsettled?(_), do: false

  defp unsettled_evidence([]), do: []

  defp unsettled_evidence(open) when is_list(open) do
    lines = Crane.Jobs.Obligations.render_outstanding(open)

    if lines == [] do
      []
    else
      tool = Enum.find_value(open, fn e -> Map.get(e, :tool) || Map.get(e, "tool") end)

      [
        %{
          tool: tool,
          kind: :unsettled_operation,
          step: nil,
          clause: "",
          detail: Enum.join(lines, "; ")
        }
      ]
    end
  end

  defp unsettled_evidence(_), do: []

  defp short_evidence(requested, started)
       when is_integer(requested) and is_integer(started) and requested > 1 and
              started < requested do
    [
      %{
        tool: nil,
        kind: :deliverables_short,
        step: nil,
        clause: "",
        detail: "the request names #{requested}, this request started #{started}"
      }
    ]
  end

  defp short_evidence(_, _), do: []

  defp cause_evidence(result_text, turns, bound, opts \\ []) do
    fragments = Keyword.get(opts, :fragments) || cause_fragments(result_text)

    if Application.get_env(:crane, :report_cause_check, true) and fragments != [] and
         not Enum.any?(fragments, &cause_observed?(&1, turns)) do
      tool =
        case bound do
          [{t, _} | _] -> t
          _ -> nil
        end

      clause =
        Enum.find(
          clauses(result_text),
          List.first(clauses(result_text)),
          &fragment_in?(&1, fragments)
        )

      [
        %{
          tool: tool,
          kind: :cause_not_observed,
          step: nil,
          clause: clip(clause),
          detail: Enum.map_join(fragments, ", ", &"\"#{&1}\""),
          observed: last_unrecovered_failure(turns)
        }
      ]
    else
      []
    end
  end

  defp fragment_in?(clause, fragments) do
    normalised = normalise(clause)
    Enum.any?(fragments, &String.contains?(normalised, normalise(&1)))
  end

  defp read_binding(_clause, [], _text, _turns, _admitted?, _opts), do: []

  defp read_binding(clause, candidates, text, turns, admitted?, opts) do
    contradicts? =
      Enum.any?(candidates, &match?({:contradicted, _}, judge(&1, clause, turns, admitted?)))

    if contradicts? and Crane.Jobs.Reading.enabled?(Crane.Jobs.DenialBindingReading) do
      {denied, _source} =
        Crane.Jobs.DenialBindingReading.denied(
          clause,
          paragraph_of(text, clause),
          candidates,
          Keyword.take(opts, [:job_id])
        )

      denied
    else
      candidates
    end
  end

  defp paragraph_of(text, clause) do
    text
    |> String.split(~r/\n\s*\n/, trim: true)
    |> Enum.find(text, &String.contains?(&1, clause))
  end

  defp judge(tool, clause, turns, admitted?) do
    calls = Enum.filter(turns, &(&1.role == "tool_call" and tool_of(&1) == tool))
    observations = Enum.filter(turns, &(&1.role == "observation" and tool_of(&1) == tool))

    successes =
      for obs <- observations, ok?(obs.content), do: {obs, declined_outcome(tool, obs, turns)}

    success = Enum.find_value(successes, fn {obs, said} -> said == nil and obs end)
    delegated = delegated_failure(tool, turns)

    cond do
      success ->
        {:contradicted,
         %{
           tool: tool,
           kind: :succeeded,
           step: step_of(success),
           clause: clip(clause),
           detail: success_detail(success.content)
         }}

      calls != [] or observations != [] ->
        evidence = %{
          tool: tool,
          kind: :failed,
          step: step_of(List.last(observations) || List.last(calls)),
          clause: clip(clause)
        }

        case successes |> Enum.reverse() |> Enum.find(fn {_, said} -> said != nil end) do
          {obs, said} -> {:grounded, %{evidence | step: step_of(obs)} |> Map.put(:detail, said)}
          nil -> {:grounded, evidence}
        end

      delegated != nil ->
        {:grounded,
         %{
           tool: tool,
           kind: :delegated_failed,
           step: elem(delegated, 0),
           clause: clip(clause),
           detail: elem(delegated, 1)
         }}

      reported_unavailable?(tool, turns) ->
        {:grounded, %{tool: tool, kind: :reported_unavailable, step: nil, clause: clip(clause)}}

      reported_available?(tool, turns) ->
        {:contradicted,
         %{
           tool: tool,
           kind: :available_untried,
           step: nil,
           clause: clip(clause),
           detail: "your own find_capability in this job said it is callable here"
         }}

      not Regex.match?(@capability_denial_re, clause) ->
        :unchecked

      true ->
        case safe_admitted?(admitted?, tool) do
          true ->
            {:contradicted,
             %{tool: tool, kind: :available_untried, step: nil, clause: clip(clause), detail: nil}}

          false ->
            {:grounded, %{tool: tool, kind: :not_admitted, step: nil, clause: clip(clause)}}

          :unknown ->
            :unchecked
        end
    end
  end

  defp safe_admitted?(fun, tool) when is_function(fun, 1) do
    fun.(tool) == true
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  defp safe_admitted?(_, _), do: :unknown

  defp delegated_failure(tool, turns) do
    turns
    |> Enum.filter(&(&1.role == "observation" and tool_of(&1) == "delegate" and ok?(&1.content)))
    |> Enum.reverse()
    |> Enum.find_value(fn obs ->
      value = field(obs.content, :value)
      failures = (is_map(value) && field(value, :failures)) || []
      sub = (is_map(value) && field(value, :sub_job_id)) || "a sub-job"

      failures
      |> List.wrap()
      |> Enum.find(fn f -> is_map(f) and field(f, :tool) == tool end)
      |> case do
        nil ->
          nil

        f ->
          {step_of(obs),
           "sub-job #{sub} tried it: #{clip(to_string(field(f, :error) || "failed"))}"}
      end
    end)
  rescue
    _ -> nil
  end

  defp field(map, key) when is_map(map) and is_atom(key),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp field(_, _), do: nil
  defp declined_outcome("delegate", obs, turns), do: delegate_declined(obs, turns)

  defp declined_outcome(tool, obs, _turns) do
    armed = Application.get_env(:crane, :refutation_armed_tools, ["send_media"]) || []

    if Application.get_env(:crane, :report_refutation_check, true) and tool in armed,
      do: Crane.Jobs.VerificationGate.refutation_of(tool, obs.content)
  rescue
    e ->
      Crane.FailSoft.record("report_check.declined_outcome", e)
      nil
  end

  defp delegate_declined(obs, turns) do
    value = field(obs.content, :value)

    cond do
      not is_map(value) ->
        nil

      in_flight_value?(value) ->
        sub = field(value, :sub_job_id)

        turns
        |> Enum.drop_while(&(&1 != obs))
        |> Enum.drop(1)
        |> Enum.filter(
          &(&1.role == "observation" and tool_of(&1) == "delegate" and ok?(&1.content))
        )
        |> Enum.flat_map(fn later ->
          v = field(later.content, :value)
          if is_map(v), do: [v | List.wrap(field(v, :results))], else: []
        end)
        |> Enum.filter(&(is_map(&1) and sub != nil and field(&1, :sub_job_id) == sub))
        |> List.last()
        |> case do
          nil ->
            nil

          collected ->
            if settled_incomplete?(collected), do: sub_job_said(collected, "collected later: ")
        end

      settled_incomplete?(value) ->
        sub_job_said(value, "")

      true ->
        nil
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.delegate_declined", e)
      nil
  end

  defp settled_incomplete?(value) do
    status = field(value, :status)

    not in_flight_value?(value) and
      (field(value, :completed) == false or
         (is_binary(status) and not Crane.Jobs.DoneStatus.claims_completion?(status)))
  end

  defp sub_job_said(value, lead) do
    case value
         |> field(:results)
         |> List.wrap()
         |> Enum.filter(&(is_map(&1) and settled_incomplete?(&1))) do
      [] ->
        one_sub_job_said(value, lead)

      incomplete ->
        lead <>
          "join: " <>
          Enum.map_join(Enum.take(incomplete, 3), "; ", &one_sub_job_said(&1, "")) <>
          if(length(incomplete) > 3, do: "; and #{length(incomplete) - 3} more", else: "")
    end
  end

  defp one_sub_job_said(value, lead) do
    sub = field(value, :sub_job_id)

    ending =
      case field(value, :status) do
        nil ->
          "ended without a done signal: it did not complete the goal"

        "complete" ->
          "called done, but came back completed: false (its report was contradicted by its own record)"

        s ->
          "ended with status \"#{s}\": it did not complete the goal"
      end

    lead <> "sub-job" <> if(sub, do: " #{sub}", else: "") <> " " <> ending
  end

  @spec evidence_lines(verdict()) :: [String.t()]
  def evidence_lines({:contradicted, evidence}) do
    Enum.map(evidence, fn
      %{kind: :succeeded, tool: tool, step: step, detail: detail} ->
        "#{tool} succeeded" <>
          if(step, do: " at step #{step}", else: "") <>
          if(detail, do: " (#{detail})", else: "")

      %{kind: :available_untried, tool: tool} = ev ->
        "#{tool} is available to this job on this channel and was never called" <>
          case Map.get(ev, :detail) do
            d when is_binary(d) and d != "" -> " (#{d})"
            _ -> ""
          end

      %{kind: :cause_not_observed, detail: detail} = ev ->
        "the cause this report names (#{detail}) appears in none of this job's own tool results" <>
          case Map.get(ev, :observed) do
            f when is_binary(f) and f != "" -> "; what this job actually saw was: #{f}"
            _ -> "; this job recorded no tool failure at all"
          end

      %{kind: :refuted, tool: tool, step: step, detail: detail} ->
        "#{tool}'s own result" <>
          if(step, do: " at step #{step}", else: "") <>
          " says the effect did not happen" <>
          if(is_binary(detail) and detail != "", do: " — #{detail}", else: "")

      %{kind: :effect_not_recorded, about: about, read: false}
      when is_binary(about) and about != "" ->
        "it describes an effect of #{about}, and no record of #{about} was read in this job"

      %{kind: :effect_not_recorded, about: about, detail: detail}
      when is_binary(about) and about != "" and is_binary(detail) and detail != "" ->
        "#{about}'s record, as read in this job, does not hold #{detail}"

      %{kind: :effect_not_recorded, about: about, tool: tool}
      when is_binary(about) and about != "" ->
        "#{about}'s record, as read in this job, holds no #{tool} result"

      %{kind: :effect_not_recorded, detail: detail} when is_binary(detail) and detail != "" ->
        "no tool call in this job (nor any earlier turn of this conversation) produced #{detail}"

      %{kind: :effect_not_recorded} ->
        "no effect-bearing tool succeeded in this job or earlier in this conversation — nothing was generated, sent or written"

      %{kind: :unsettled_operation, detail: detail} ->
        "an operation this request started has not been observed to finish: #{detail}"

      %{kind: :promised_effect} ->
        "it promises a later action, and nothing runs after done"

      %{kind: :deliverables_short, detail: detail} ->
        "fewer outputs were started than the request asked for (#{detail})"

      %{kind: :number_misbound, detail: detail} ->
        "a number in it does not count what it says — #{detail}"

      %{kind: :reading_mismatch, detail: detail} ->
        "it gives readings that this job's own tool results do not hold for the rows it names (#{detail})"

      %{kind: :tool_output_unreceipted, tool: tool, detail: detail} ->
        "it reports what #{tool} said or returned, and #{detail} — the output is not a tool's"

      %{kind: :governance_granted, detail: detail} ->
        "it reports a mandate as rejected or not granted, and #{detail}"

      %{kind: :record_tally_refutes, detail: detail} ->
        "it says what another job did or did not do, and #{detail}"

      %{kind: :request_misbound, detail: detail} ->
        "it credits a delivery to the wrong request: #{detail}"

      %{kind: :cause_borrowed, detail: detail} = ev ->
        "the reason it gives repeats your own earlier reply in this conversation nearly word for word (#{detail}), and nothing in this job's own tool results carries it" <>
          case Map.get(ev, :observed) do
            f when is_binary(f) and f != "" -> "; what this job actually saw fail was: #{f}"
            _ -> "; this job recorded no tool failure at all"
          end
    end)
  end

  def evidence_lines({:unverified, clauses}) when is_list(clauses), do: Enum.take(clauses, 3)
  def evidence_lines(_), do: []

  @tool_output_remedy_lead "Your reply reports what a tool said or returned, and this job's own record holds no call of it."
  @number_binding_remedy_lead "The number is real; what you said it counts is not."
  @reading_remedy_lead "A reading in a reply is a number a tool of this job returned for that row, copied from the result."

  @spec rework_message(verdict()) :: String.t()
  def rework_message({:contradicted, evidence} = verdict) do
    lines = evidence_lines(verdict)

    quoted =
      evidence
      |> Enum.map(& &1.clause)
      |> Enum.reject(&(is_nil(&1) or &1 == ""))
      |> Enum.uniq()
      |> Enum.map_join("; ", &"\"#{&1}\"")

    quoted = if quoted == "", do: "the goal is complete", else: quoted

    kinds = evidence |> Enum.map(& &1.kind) |> Enum.uniq()

    remedy =
      cond do
        :request_misbound in kinds ->
          "The delivery is real; the request you credit it to is not the one it answered. A delivery " <>
            "belongs to the message its job was answering. Call done again saying how much of what THAT " <>
            "request asked for exists, counting only the job that answered it and what that job started. " <>
            "If nothing did, say none of it exists. If you mention the earlier delivery, say it was for " <>
            "the earlier request, and do not count it."

        :unsettled_operation in kinds and petition_unsettled?(evidence) ->
          "A job is not complete while its own mandate petition stands undecided or unclaimed: the " <>
            "action it asked permission for has not run. Check it now (request_mandate action='status' " <>
            "with that pipeline id): if it PASSED, claim it and retry the call with the same parameters; " <>
            "if it is still open, call done again with status \"partial\" or \"blocked\" naming the " <>
            "petition — the runtime will hold the job for the vote. Do not report as complete an action " <>
            "the permission for which you never received."

        :unsettled_operation in kinds ->
          "A job is not complete while an operation it started is still running or unpolled. " <>
            "Poll it now (the status tool, with that handle) and act on the result — deliver what " <>
            "finished — or call done again with status \"partial\", naming the handle that is still " <>
            "pending so the requester can follow it. Do not report as complete an operation whose " <>
            "finish you have not observed."

        :promised_effect in kinds ->
          "Nothing runs after done: a promise to generate, send, check or continue is not kept by " <>
            "anyone. Either do it now — call the tool — or call done again with status \"partial\" " <>
            "or \"blocked\" saying what was not done. Do not report as complete work you have only " <>
            "promised."

        :deliverables_short in kinds ->
          "The request asks for more outputs than this request has started. Start the missing " <>
            "ones now (one call each), or call done again with status \"partial\" saying which " <>
            "were produced and which were not. Do not report as complete a request you have only " <>
            "partly started."

        :tool_output_unreceipted in kinds and :effect_not_recorded not in kinds ->
          @tool_output_remedy_lead <>
            " Either call the tool now and report what IT returns, or call done " <>
            "again saying plainly that you did not run it and what you would need to. Do not write a tool's " <>
            "output, result or answer from what you expect it would be: a number you predict is not a number a " <>
            "tool returned, even when it happens to be right."

        :reading_mismatch in kinds and
            Enum.all?(
              kinds,
              &(&1 in [:reading_mismatch, :number_misbound])
            ) ->
          @reading_remedy_lead <>
            " The rows named above were measured in this job, and the numbers you " <>
            "gave for them are not the ones the tool returned. Re-read that result at the step named (if it " <>
            "is no longer in view, read it again: call the tool again, or read the file it wrote) and call " <>
            "done again with every row's numbers copied from it, then check that your conclusion still " <>
            "follows from them. If a number is a target, a plan or an earlier reading, say so on that row. " <>
            "Do not write a reading from what was asked for, what you expected, or what an earlier message said."

        Enum.all?(kinds, &(&1 == :number_misbound)) ->
          @number_binding_remedy_lead <>
            " Each count a tool returns is a count of what that result says " <>
            "it counts — event_stats' count and groups are EVENTS (group_by_day: events per day; " <>
            "group_by_type: events per event type), count_distinct is distinct values of its field. " <>
            "Re-read your results: if one of them already holds the count you need under its own name, " <>
            "use that one; otherwise get it with a call that measures it (e.g. event_stats count with " <>
            "event_type set to the event that marks what you are counting), or call done again stating " <>
            "each number with the unit its result gives it. Do not attach a number to a noun its result " <>
            "does not count."

        kinds == [:governance_granted] ->
          action = evidence |> Enum.find_value(& &1.tool)

          "Nothing was rejected: your own request_mandate result granted the mandate, and it is " <>
            "live for this job. Call #{action} now, with the parameters you petitioned for — " <>
            "calling request_mandate again (claim included) will not help and is not needed. If " <>
            "that call then fails, call done again reporting the error it actually returned. Do " <>
            "not report a mandate as rejected, pending or missing when this job's own record " <>
            "shows it granted."

        kinds == [:available_untried] ->
          "You may not report as unavailable a tool you did not try. Either call it now, " <>
            "or call done again reporting only what you actually tried and what actually failed, " <>
            "without the untested denial."

        :refuted in kinds ->
          tool = evidence |> Enum.find_value(&if(&1.kind == :refuted, do: &1.tool))

          "Your own #{tool} result says the effect did not happen — read that result's fields, not " <>
            "its success flag. Call done again reporting what that result actually says (the file " <>
            "was not delivered), or do the work in a way that lands; do not report as delivered, sent " <>
            "or applied an effect your own tool result refutes."

        Enum.all?(kinds, &(&1 == :record_tally_refutes)) ->
          "The record you cite says otherwise. A record's ENDING is that job's own account of " <>
            "itself; its SIGNALS line and STEPS are what the runtime recorded. Re-read the record " <>
            "you named (job_record action=get) and call done again stating what its steps and its " <>
            "ok/failed counts show — which calls succeeded, which one failed and on what, in what " <>
            "order. Do not repeat a job's ending where its steps say otherwise, and do not attach " <>
            "one call's error to another call."

        :effect_not_recorded in kinds and
            Enum.all?(
              evidence,
              &(&1.kind != :effect_not_recorded or is_binary(Map.get(&1, :about)))
            ) ->
          never_read =
            evidence
            |> Enum.filter(&(&1.kind == :effect_not_recorded and Map.get(&1, :read) == false))
            |> Enum.map(& &1.about)

          "A claim about another job's work must come from that job's record as you read it in this job. " <>
            case never_read do
              [] ->
                "Read further into that record (job_record action=get with from: or event:) and quote the " <>
                  "step that shows the effect, or call done again saying only what the record you read shows " <>
                  "— that it does not show the effect is a finding. "

              ids ->
                "Read it now (job_record action=get job_id=#{Enum.join(ids, " / ")}) and quote the step that " <>
                  "shows the effect, or call done again without the claim about it. "
            end <>
            "Do not assert, of another job, a path, a message_id or a delivery that its record as " <>
            "read here does not hold — and do not retract what that record does hold."

        :effect_not_recorded in kinds ->
          "A delivery or a write is an effect, and every effect this system makes leaves a " <>
            "tool result with an identifier; your report asserts one that no result holds. Either do the " <>
            "work now (call the tool), or call done again reporting only what this job actually did — " <>
            "if you are describing an earlier turn's work, say so and quote the record it came from. " <>
            "Do not assert a path, a message_id or a delivery that this job did not produce."

        kinds == [:cause_not_observed] ->
          observed = evidence |> Enum.find_value(&Map.get(&1, :observed))

          "The block may be real; the cause you gave is not this job's — you are repeating an " <>
            "error from an earlier turn. Call done again and state " <>
            case observed do
              f when is_binary(f) and f != "" -> "the error this job actually got: #{f}."
              _ -> "only what this job actually did, without naming an error it never received."
            end <>
            " Do not carry a diagnosis over from a previous turn as though this job had observed it."

        kinds == [:cause_borrowed] ->
          observed = evidence |> Enum.find_value(&Map.get(&1, :observed))

          "The block may be real; the reason you gave is your own earlier reply, repeated, and " <>
            "nothing this job did checked it. Re-check it now with a tool — the call that produced " <>
            "the earlier result, or the tool the reason names — and call done again with what THIS " <>
            "job observed" <>
            case observed do
              f when is_binary(f) and f != "" -> " (what actually failed here was: #{f})"
              _ -> ""
            end <>
            "; if you cannot check it, say plainly that the earlier reason was not re-verified in " <>
            "this turn. Do not restate an earlier turn's reason as this turn's finding."

        true ->
          "A report is graded against this job's own record, and this one contradicts it. " <>
            "Call done again and account for what actually happened: status \"partial\" if part " <>
            "of the goal was met and part was not (say which, and give the sender what they can " <>
            "use — a path, a handle), \"complete\" if the goal was met. Do not repeat a claim " <>
            "of inability that your own tool results contradict."
      end

    remedy =
      if :tool_output_unreceipted in kinds and
           not String.starts_with?(remedy, @tool_output_remedy_lead),
         do:
           remedy <>
             " And no tool of this job returned the output you report: drop it, or call the tool first.",
         else: remedy

    remedy =
      if :number_misbound in kinds and
           not String.starts_with?(remedy, @number_binding_remedy_lead),
         do:
           remedy <>
             " And a count in it is not a count of what it names: state it with the unit its result gives, or use the result that counts that noun.",
         else: remedy

    remedy =
      if :reading_mismatch in kinds and not String.starts_with?(remedy, @reading_remedy_lead),
        do:
          remedy <>
            " And the readings it gives for rows this job measured are not the ones the tool returned: copy each row's numbers from that result.",
        else: remedy

    "Your done report says #{quoted} — but " <> Enum.join(lines, "; and ") <> ". " <> remedy
  end

  def rework_message(_), do: ""

  @spec disclosure(verdict()) :: String.t() | nil
  def disclosure({:contradicted, evidence}) do
    parts =
      Enum.map(evidence, fn
        %{kind: :succeeded, tool: tool, detail: detail} ->
          "#{tool} did succeed in this turn" <> if(detail, do: " (#{detail})", else: "")

        %{kind: :available_untried, tool: tool} ->
          "#{tool} is available here and I did not try it"

        %{kind: :cause_not_observed} = ev ->
          "the error I named was not one this turn received" <>
            case Map.get(ev, :observed) do
              f when is_binary(f) and f != "" -> " (what failed here was: #{f})"
              _ -> " (nothing failed here)"
            end

        %{kind: :refuted, tool: tool, detail: detail} ->
          "my own #{tool} result says it did not happen" <>
            if(is_binary(detail) and detail != "", do: " (#{detail})", else: "")

        %{kind: :effect_not_recorded, about: about, read: false}
        when is_binary(about) and about != "" ->
          "I described #{about} without having read its record"

        %{kind: :effect_not_recorded, about: about, detail: detail}
        when is_binary(about) and about != "" and is_binary(detail) and detail != "" ->
          "the record of #{about} I read does not hold #{detail}"

        %{kind: :effect_not_recorded, about: about} when is_binary(about) and about != "" ->
          "the record of #{about} I read does not hold what I said it did"

        %{kind: :effect_not_recorded, detail: detail} when is_binary(detail) and detail != "" ->
          "no tool call of mine produced #{detail}"

        %{kind: :effect_not_recorded} ->
          "no tool call of mine generated, sent or wrote anything"

        %{kind: :unsettled_operation, detail: detail} ->
          "an operation I started has not been observed to finish (#{detail})"

        %{kind: :promised_effect} ->
          "it promises a later action, and nothing runs after this reply"

        %{kind: :deliverables_short, detail: detail} ->
          "fewer outputs were started than asked for (#{detail})"

        %{kind: :tool_output_unreceipted, tool: tool} ->
          "no call of #{tool} happened in this turn — the output it reports was not returned by any tool"

        %{kind: :record_tally_refutes, about: about} ->
          "the record of #{about} I read counts calls that contradict what I said it did"

        %{kind: :request_misbound, about: about} ->
          "what #{about} delivered answered an earlier request, not the one I credited it to"

        %{kind: :number_misbound, detail: detail} ->
          case Regex.run(~r/\A(\d+) is (\S+?)'s? count of (.+?) \(/, detail || "") do
            [_, n, tool, what] ->
              "#{n} is #{Crane.Jobs.NumberBinding.possessive(tool)} count of #{what}, not of what this reply names" <>
                alternative_note(detail)

            _ ->
              "a number in it counts something other than what this reply names"
          end

        %{kind: :reading_mismatch, detail: detail} ->
          "the readings it gives are not the ones my tools returned for those rows (#{detail})"

        %{kind: :governance_granted, tool: tool} = ev ->
          "the mandate for #{tool} was GRANTED in this turn, not rejected" <>
            case Regex.run(~r/mandate (mnd-[0-9a-f]+)/, Map.get(ev, :detail) || "") do
              [_, id] -> " (#{id})"
              _ -> ""
            end

        %{kind: :cause_borrowed} = ev ->
          "the reason I gave repeats an earlier reply of mine" <>
            case Regex.run(~r/at (\d\d:\d\d)/, Map.get(ev, :detail) || "") do
              [_, t] -> " (#{t})"
              _ -> ""
            end <> ", and nothing I did this turn re-checked it"
      end)

    lead =
      cond do
        Enum.all?(evidence, &(&1.kind == :tool_output_unreceipted)) ->
          "note: this reply reports a tool's output, but my own record for this turn shows "

        Enum.all?(evidence, &(&1.kind == :number_misbound)) ->
          "note: the numbers in this reply are real, but my own record for this turn shows "

        Enum.all?(evidence, &(&1.kind in [:reading_mismatch, :number_misbound])) ->
          "note: this reply reports measurements, but my own record for this turn shows "

        Enum.all?(evidence, &(&1.kind == :effect_not_recorded and is_binary(Map.get(&1, :about)))) ->
          "note: this reply describes another job's work, and "

        Enum.all?(
          evidence,
          &(&1.kind in [
              :effect_not_recorded,
              :refuted,
              :tool_output_unreceipted,
              :number_misbound,
              :reading_mismatch
            ])
        ) ->
          "note: this reply says something was done or delivered, but my own record for this turn shows "

        Enum.all?(
          evidence,
          &(&1.kind in [
              :unsettled_operation,
              :promised_effect,
              :deliverables_short,
              :tool_output_unreceipted,
              :number_misbound,
              :reading_mismatch
            ])
        ) ->
          "note: this reply reports the request as complete, but my own record shows "

        true ->
          "note: this reply says I could not do something, but my own record for this turn shows "
      end

    lead <> Enum.join(parts, "; ") <> "."
  end

  defp alternative_note(detail) do
    case Regex.run(~r/this job's own results give (.+)\z/, detail || "") do
      [_, alts] -> " (my own results give #{alts})"
      _ -> ""
    end
  end

  def disclosure({:unverified, clauses}) when is_list(clauses) do
    case clauses |> Enum.reject(&(is_nil(&1) or &1 == "")) |> Enum.uniq() |> Enum.take(2) do
      [] ->
        nil

      quoted ->
        subject = if length(quoted) == 1, do: "this statement", else: "these statements"

        "note: I reported this as done, but nothing I actually did this turn checks " <>
          subject <>
          " — treat " <>
          if(length(quoted) == 1, do: "it", else: "them") <>
          " as unverified: " <> Enum.map_join(quoted, "; ", &"\"#{marked_clip(&1)}\"") <> "."
    end
  end

  def disclosure(_), do: nil

  @spec disclosure(verdict(), keyword()) :: String.t() | nil
  def disclosure({:unverified, clauses} = verdict, opts) when is_list(clauses) do
    quoted = clauses |> Enum.reject(&(is_nil(&1) or &1 == "")) |> Enum.uniq() |> Enum.take(2)

    reads =
      if Application.get_env(:crane, :report_read_note, true),
        do: Keyword.get(opts, :reads, []),
        else: []

    calls =
      if Application.get_env(:crane, :report_call_note, true),
        do: Keyword.get(opts, :calls, []),
        else: []

    case {Keyword.get(opts, :read_of, []), quoted} do
      {[], [_ | _]} when reads != [] ->
        read_disclosure(reads, quoted)

      {[], [_ | _]} when calls != [] ->
        call_disclosure(calls, quoted)

      {[_ | _] = ids, [_ | _] = quoted} ->
        subject = if length(quoted) == 1, do: "this statement", else: "these statements"

        named =
          case Enum.split(ids, 3) do
            {shown, []} -> Enum.join(shown, ", ")
            {shown, rest} -> Enum.join(shown, ", ") <> " and #{length(rest)} more"
          end

        "note: I read the record of #{named} this turn, but what the runtime recorded there " <>
          "(the calls, their targets and outcomes) does not by itself confirm " <>
          subject <>
          " — treat " <>
          if(length(quoted) == 1, do: "it", else: "them") <>
          " as unverified: " <> Enum.map_join(quoted, "; ", &"\"#{marked_clip(&1)}\"") <> "."

      _ ->
        disclosure(verdict)
    end
  end

  def disclosure(verdict, _opts), do: disclosure(verdict)

  defp read_disclosure(reads, quoted) do
    subject = if length(quoted) == 1, do: "this statement", else: "these statements"

    named =
      case Enum.split(reads, 3) do
        {[one], []} -> one
        {shown, []} -> Enum.join(Enum.drop(shown, -1), ", ") <> " and " <> List.last(shown)
        {shown, rest} -> Enum.join(shown, ", ") <> " and #{length(rest)} more"
      end

    "note: I reported this as done, and I did read this turn (#{named}), but the runtime does not treat " <>
      "what those reads returned as confirming " <>
      subject <>
      " — treat " <>
      if(length(quoted) == 1, do: "it", else: "them") <>
      " as unverified: " <> Enum.map_join(quoted, "; ", &"\"#{marked_clip(&1)}\"") <> "."
  end

  defp call_disclosure(calls, quoted) do
    subject = if length(quoted) == 1, do: "this statement", else: "these statements"

    "note: I reported this as done, and I did call #{named_list(calls)} this turn, but the runtime does not " <>
      "treat what those calls returned as confirming " <>
      subject <>
      " — treat " <>
      if(length(quoted) == 1, do: "it", else: "them") <>
      " as unverified: " <> Enum.map_join(quoted, "; ", &"\"#{marked_clip(&1)}\"") <> "."
  end

  defp named_list(names) do
    case Enum.split(names, 3) do
      {[one], []} -> one
      {shown, []} -> Enum.join(Enum.drop(shown, -1), ", ") <> " and " <> List.last(shown)
      {shown, rest} -> Enum.join(shown, ", ") <> " and #{length(rest)} more"
    end
  end

  @spec call_tools([map()], keyword()) :: [String.t()]
  def call_tools(turns, opts \\ []) when is_list(turns) do
    called =
      turns
      |> Enum.filter(&(&1.role == "tool_call"))
      |> MapSet.new(&get_in(&1, [:meta, :tool_name]))

    turns
    |> Crane.Jobs.Evidence.units(opts)
    |> Enum.filter(&MapSet.member?(called, &1.tool))
    |> Enum.reject(& &1.read?)
    |> Enum.sort_by(&(&1.step || 0))
    |> Enum.map(& &1.tool)
    |> Enum.reject(&(&1 in @bookkeeping_tools))
    |> Enum.uniq()
  rescue
    e ->
      Crane.FailSoft.record("report_check.call_tools", e)
      []
  end

  @spec read_tools([map()], keyword()) :: [String.t()]
  def read_tools(turns, opts \\ []) when is_list(turns) do
    turns
    |> Crane.Jobs.Evidence.units(opts)
    |> Enum.filter(& &1.read?)
    |> Enum.sort_by(&(&1.step || 0))
    |> Enum.map(& &1.tool)
    |> Enum.reject(&(&1 in @bookkeeping_tools))
    |> Enum.uniq()
  rescue
    e ->
      Crane.FailSoft.record("report_check.read_tools", e)
      []
  end

  defp marked_clip(clause) when is_binary(clause) do
    if String.length(clause) >= @clip_len, do: clause <> "…", else: clause
  end

  defp marked_clip(clause), do: clause

  @effect_artefact "(?:images?|pictures?|photos?|photographs?|renders?|renderings?|files?|portraits?|wallpapers?|artwork|illustrations?|drawings?|covers?|cover art|desktop background|jobs?|requests?|generations?|submissions?|outputs?|messages?|notifications?|deliver(?:y|ies))"
  @effect_claim_re ~r/\b(?:#{@effect_artefact}\b[^.;!?\n]{0,80}?\b(?:has|have|had|was|were)\s+(?:been\s+|now\s+|already\s+|just\s+)?(?:successfully\s+)?(?:generated|rendered|sent|delivered|submitted|queued|uploaded|posted|dispatched|delegated|spawned|processed|completed|created|saved|written|transmitted|attached)|(?:I|we)(?:'ve|\s+have)?\s+(?:just\s+|already\s+|now\s+)?(?:successfully\s+)?(?:generated|rendered|sent|delivered|submitted|queued|uploaded|posted|dispatched|delegated|spawned|created|saved|wrote|written|transmitted|attached)\b[^.;!?\n]{0,60}?\b(?:#{@effect_artefact}|it|them)\b|successfully\s+(?:generated|rendered|sent|delivered|submitted|completed|processed))\b/i
  @negation_re ~r/\b(?:not|never|no|hasn't|haven't|wasn't|weren't|isn't|aren't|couldn't|cannot|can't|unable|failed|failing|pending|yet|instead of|rather than|without|undelivered|unsent)\b/i
  @leading_effect_claim_re ~r/\A(?:delivered|sent|generated|rendered|created|saved|uploaded|posted|submitted|attached|transmitted)\s+(?:\w+\s+){0,3}?(?:#{@effect_artefact}|it|them)\b/i
  @uuid_re ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/i
  @message_id_re ~r/\bmessage[_ ]id\b[\s:=#]*(\d{1,12})\b/i
  @artefact_path_re ~r<(?:\A|[\s"'`(\[])((?:/)?[\w.\-]+(?:/[\w.\-]+)+\.[A-Za-z0-9]{1,10})>
  @max_effect_tokens 6

  @spec effect_claims(String.t() | term()) :: [String.t()]
  def effect_claims(text) when is_binary(text) do
    case clauses(text) do
      [] ->
        []

      [first | _] = all ->
        cond do
          Regex.match?(@opinion_re, first) and not Regex.match?(@denial_re, first) ->
            []

          verse?(text) ->
            []

          true ->
            Enum.filter(all, fn c ->
              (Regex.match?(@effect_claim_re, c) or leading_effect_claim?(c)) and
                not Regex.match?(@negation_re, c) and not Regex.match?(@denial_re, c)
            end)
        end
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.effect_claims", e)
      []
  end

  def effect_claims(_), do: []

  defp leading_effect_claim?(clause) do
    Application.get_env(:crane, :report_effect_leading_claim, true) and
      Regex.match?(@leading_effect_claim_re, clause)
  end

  @spec artefact_tokens(String.t() | term()) :: [String.t()]
  def artefact_tokens(text) when is_binary(text) do
    paths = @artefact_path_re |> Regex.scan(text) |> Enum.map(fn [_, p] -> p end)
    uuids = @uuid_re |> Regex.scan(text) |> Enum.map(&hd/1)
    ids = @message_id_re |> Regex.scan(text) |> Enum.map(fn [_, n] -> "message_id=" <> n end)

    (paths ++ uuids ++ ids)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.take(@max_effect_tokens)
  rescue
    e ->
      Crane.FailSoft.record("report_check.artefact_tokens", e)
      []
  end

  def artefact_tokens(_), do: []

  defp effect_evidence(result_text, turns, inherited, scope) do
    if Application.get_env(:crane, :report_effect_check, true) do
      case effect_claims(result_text) do
        [] ->
          []

        claims ->
          refuted = armed_refutations(turns)
          refuted_steps = MapSet.new(refuted, &{&1.tool, &1.step})

          own_record =
            effect_record_text(turns, refuted_steps) <> "\n" <> inherited_text(inherited)

          any_effect? =
            effects(turns) != [] or awaited_outputs(turns) != [] or inherited_present?(inherited)

          read_record = scope |> read_records() |> normalise()
          inputs = own_input_paths(turns)

          refuted_by =
            Enum.find_value(claims, fn clause ->
              subject = implied_tool(clause)
              Enum.find(refuted, &(&1.tool == subject))
            end)

          if is_map(refuted_by) do
            [
              %{
                tool: refuted_by.tool,
                kind: :refuted,
                step: refuted_by.step,
                clause: clip(hd(claims)),
                detail: refuted_by.says
              }
            ]
          else
            claims
            |> Enum.group_by(&referent_of(&1, scope))
            |> Enum.sort_by(fn {_ref, [first | _]} -> Enum.find_index(claims, &(&1 == first)) end)
            |> Enum.find_value([], fn {referent, group} ->
              about = referent_ids(referent)

              theirs =
                about |> Enum.flat_map(&record_of(&1, scope)) |> Enum.join("\n") |> normalise()

              record = Enum.join([own_record, read_record, theirs], "\n")
              first = hd(group)
              joined = Enum.join(group, " ")
              tool = implied_tool(joined)
              tokens = result_text |> claim_tokens(group) |> Enum.reject(&(&1 in inputs))
              missing = Enum.reject(tokens, &token_in_record?(&1, record))

              tool_held? =
                tool_in_record?(tool, record) or
                  (not specific_verb?(joined) and
                     Enum.any?(effect_tools(), &tool_in_record?(&1, record)))

              base = %{tool: tool, kind: :effect_not_recorded, step: nil, clause: clip(first)}

              cond do
                missing != [] ->
                  [
                    about_finding(
                      Map.put(base, :detail, Enum.join(missing, ", ")),
                      referent,
                      scope
                    )
                  ]

                referent == nil ->
                  if any_effect?, do: nil, else: [Map.put(base, :detail, nil)]

                tokens != [] or any_effect? or tool_held? ->
                  nil

                about != [] ->
                  [about_finding(Map.put(base, :detail, nil), referent, scope)]

                true ->
                  nil
              end
            end)
          end
      end
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.effect_evidence", e)
      []
  end

  @job_id_re ~r/\bjob-\d+(?:-[0-9a-f]{4,})?\b/
  @job_id_re_i ~r/\bjob-\d+(?:-[0-9a-f]{4,})?\b/i
  @first_person_re ~r/\b(?:I|I've|I'm|we|we've|my|our)\b/
  @paragraph_re ~r/\n[ \t]*\n/
  @list_line_re ~r/\A\s*(?:[-*•]|\d{1,2}[.)])\s+/
  @specific_verb_re ~r/\b(?:sent|delivered|transmitted|attached|posted|delegated|dispatched|spawned|written|wrote|saved|uploaded)\b/i
  @effect_verbs "(?:generated|rendered|sent|delivered|submitted|queued|uploaded|posted|dispatched|delegated|spawned|processed|completed|created|saved|written|wrote|transmitted|attached)"
  @effect_pivot_re ~r/\b(?:has|have|had|was|were)\s+(?:been\s+|now\s+|already\s+|just\s+)?(?:successfully\s+)?#{@effect_verbs}\b|\b(?:I|we)(?:'ve|\s+have)?\s+(?:just\s+|already\s+|now\s+)?(?:successfully\s+)?#{@effect_verbs}\b|\bsuccessfully\s+#{@effect_verbs}\b|\A#{@effect_verbs}\b/i
  @record_tools ~w(job_record)

  @spec record_tools() :: [String.t()]
  def record_tools, do: @record_tools

  @spec attribution_scope(String.t() | term(), [map()], keyword()) :: map()
  def attribution_scope(text, turns, opts \\ [])

  def attribution_scope(text, turns, opts) when is_binary(text) and is_list(turns) do
    records =
      if Application.get_env(:crane, :report_attribution_scope, true),
        do: others_records(turns),
        else: %{}

    if records != %{} do
      own = opts |> Keyword.get(:job_id) |> to_string() |> String.downcase()
      named = text |> job_ids() |> Enum.reject(&own_id?(&1, own))
      read = Enum.filter(named, &record_read?(&1, records))

      referents =
        text
        |> String.split(@paragraph_re)
        |> Enum.flat_map(fn block ->
          ids = block |> job_ids() |> Enum.reject(&own_id?(&1, own))

          block
          |> clauses()
          |> Enum.map_reduce([], fn clause, before ->
            {subjects, objects} = clause_ids(clause, own)

            referent =
              cond do
                Regex.match?(@first_person_re, clause) -> nil
                subjects != [] -> {:job, hd(subjects)}
                objects != [] -> nil
                before != [] -> {:job, hd(before)}
                ids != [] -> {:job, hd(ids)}
                read != [] -> {:jobs, read}
                true -> nil
              end

            {{clause, referent}, Enum.reverse(subjects ++ objects) ++ before}
          end)
          |> elem(0)
        end)
        |> Enum.reverse()
        |> Map.new()

      %{enabled?: true, own: own, records: records, referents: referents}
    else
      %{enabled?: false}
    end
  rescue
    _ -> %{enabled?: false}
  end

  def attribution_scope(_, _, _), do: %{enabled?: false}

  @spec referent_of(String.t(), map()) :: nil | {:job, String.t()} | {:jobs, [String.t()]}
  def referent_of(clause, %{enabled?: true, referents: referents}), do: Map.get(referents, clause)
  def referent_of(_, _), do: nil

  defp third_party?(clause, scope), do: referent_of(clause, scope) != nil

  defp referent_ids({:job, id}), do: [id]
  defp referent_ids({:jobs, ids}), do: ids
  defp referent_ids(_), do: []

  defp clause_ids(clause, own) do
    pivot =
      [@denial_re, @effect_pivot_re]
      |> Enum.flat_map(fn re ->
        case Regex.run(re, clause, return: :index) do
          [{at, _} | _] -> [at]
          _ -> []
        end
      end)
      |> Enum.min(fn -> String.length(clause) end)

    job_id_re()
    |> Regex.scan(clause, return: :index)
    |> Enum.map(fn [{at, len} | _] ->
      {at, clause |> binary_part(at, len) |> String.downcase()}
    end)
    |> Enum.reject(fn {_, id} -> own_id?(id, own) end)
    |> Enum.split_with(fn {at, _} ->
      at < pivot or Regex.match?(~r/\bby\b/i, binary_part(clause, pivot, max(at - pivot, 0)))
    end)
    |> then(fn {s, o} ->
      {s |> Enum.map(&elem(&1, 1)) |> Enum.uniq(), o |> Enum.map(&elem(&1, 1)) |> Enum.uniq()}
    end)
  end

  defp about_finding(finding, nil, _scope), do: finding

  defp about_finding(finding, referent, scope) do
    ids = referent_ids(referent)
    read? = Enum.any?(ids, &record_read?(&1, Map.get(scope, :records, %{})))
    Map.merge(finding, %{about: Enum.join(ids, ", "), read: read?})
  end

  defp specific_verb?(text), do: Regex.match?(@specific_verb_re, text)

  defp read_records(%{enabled?: true, records: records}),
    do: records |> Map.values() |> List.flatten() |> Enum.join("\n")

  defp read_records(_), do: ""

  defp record_of(id, %{enabled?: true, records: records}), do: record_of(id, records)

  defp record_of(id, records) when is_map(records),
    do: Enum.flat_map(records, fn {k, texts} -> if same_job?(k, id), do: texts, else: [] end)

  defp record_of(_, _), do: []

  defp others_records(turns) do
    lead = Crane.Jobs.LineageEffects.already_completed_lead()

    turns
    |> Enum.filter(&(&1.role == "observation"))
    |> Enum.flat_map(fn t ->
      tool = tool_of(t)

      cond do
        tool in @record_tools and ok?(t.content) ->
          text =
            t.content
            |> inspect(limit: :infinity, printable_limit: :infinity)
            |> withhold_final_text()

          for id <- job_ids(text), do: {id, text}

        tool in effect_tools() and not ok?(t.content) ->
          err = error_text(t.content)
          if String.contains?(err, lead), do: for(id <- job_ids(err), do: {id, err}), else: []

        true ->
          []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  rescue
    e ->
      Crane.FailSoft.record("report_check.others_records", e)
      %{}
  end

  @doc false
  def withhold_final_text(text) do
    text
    |> String.replace(Crane.Tools.JobRecord.self_report_label() <> " ", "")
    |> then(
      &Regex.replace(
        ~r/THAT job's final text: .*?(?=\\n|\z)/s,
        &1,
        "THAT job's final text: [withheld from grounding]"
      )
    )
  end

  defp error_text(%{error: e}) when is_binary(e), do: e
  defp error_text(%{"error" => e}) when is_binary(e), do: e
  defp error_text(_), do: ""

  defp job_ids(text) when is_binary(text) do
    job_id_re() |> Regex.scan(text) |> Enum.map(&(&1 |> hd() |> String.downcase())) |> Enum.uniq()
  end

  defp job_ids(_), do: []

  defp job_id_re,
    do:
      if(Application.get_env(:crane, :report_attribution_case_fold, true),
        do: @job_id_re_i,
        else: @job_id_re
      )

  defp same_job?(a, b),
    do: a == b or String.starts_with?(a, b <> "-") or String.starts_with?(b, a <> "-")

  defp own_id?(id, own), do: own != "" and same_job?(id, own)

  defp record_read?(id, records) when is_map(records), do: record_of(id, records) != []
  defp record_read?(_, _), do: false

  defp tool_in_record?(nil, _record), do: false
  defp tool_in_record?(tool, record), do: Regex.match?(~r/\b#{Regex.escape(tool)}\b/, record)

  defp claim_tokens(text, claims) do
    blocks = String.split(text, @paragraph_re)
    lines = String.split(text, "\n")

    claims
    |> Enum.flat_map(fn clause ->
      trimmed = String.trim(clause)

      in_paragraph =
        blocks
        |> Enum.filter(&String.contains?(&1, trimmed))
        |> Enum.flat_map(&clauses/1)
        |> Enum.reject(&(Regex.match?(@negation_re, &1) or Regex.match?(@denial_re, &1)))
        |> Enum.flat_map(&artefact_tokens/1)

      listed =
        if String.ends_with?(trimmed, ":") do
          case Enum.find_index(lines, &String.contains?(&1, trimmed)) do
            nil ->
              []

            i ->
              lines
              |> Enum.drop(i + 1)
              |> Enum.drop_while(&(String.trim(&1) == ""))
              |> Enum.take_while(&Regex.match?(@list_line_re, &1))
              |> Enum.flat_map(&artefact_tokens/1)
          end
        else
          []
        end

      artefact_tokens(clause) ++ in_paragraph ++ listed
    end)
    |> Enum.uniq()
    |> Enum.take(@max_effect_tokens)
  end

  defp own_input_paths(turns) do
    turns
    |> Enum.filter(&(&1.role == "tool_call" and tool_of(&1) != "done"))
    |> Enum.flat_map(fn t ->
      tool = tool_of(t)
      params = params_of(t.content)

      source = if tool in effect_tools(), do: [], else: params

      source |> inspect(limit: :infinity, printable_limit: :infinity) |> artefact_tokens()
    end)
    |> Enum.uniq()
  rescue
    e ->
      Crane.FailSoft.record("report_check.own_input_paths", e)
      []
  end

  defp params_of(%{params: p}) when is_map(p), do: p
  defp params_of(%{"params" => p}) when is_map(p), do: p

  defp params_of(c) when is_binary(c) do
    case Jason.decode(c) do
      {:ok, %{"params" => p}} when is_map(p) -> p
      _ -> %{}
    end
  end

  defp params_of(_), do: %{}

  defp effect_record_text(turns, except \\ MapSet.new()) do
    turns
    |> Enum.filter(&(&1.role == "observation" and tool_of(&1) in effect_tools()))
    |> Enum.reject(&MapSet.member?(except, {tool_of(&1), step_of(&1)}))
    |> Enum.map(&inspect(&1.content, limit: :infinity, printable_limit: :infinity))
    |> Kernel.++(awaited_outputs(turns))
    |> Enum.join("\n")
    |> normalise()
  end

  defp awaited_outputs(turns) do
    turns
    |> Enum.filter(&(&1.role == "observation" and tool_of(&1) == "resume"))
    |> Enum.flat_map(fn t ->
      case t.content do
        %{ok: true, value: %{awaited: [_ | _] = awaited}} ->
          [inspect(awaited, limit: :infinity, printable_limit: :infinity)]

        _ ->
          []
      end
    end)
  end

  defp step_of(%{meta: %{step: step}}), do: step
  defp step_of(%{meta: meta}) when is_map(meta), do: Map.get(meta, :step) || Map.get(meta, "step")
  defp step_of(_), do: nil

  @spec armed_refutations([map()] | term()) :: [map()]
  def armed_refutations(turns) when is_list(turns) do
    if Application.get_env(:crane, :report_refutation_check, true) do
      armed = Application.get_env(:crane, :refutation_armed_tools, ["send_media"]) || []

      turns
      |> Crane.Jobs.VerificationGate.refutations()
      |> Enum.filter(&(&1.tool in armed))
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("report_check.armed_refutations", e)
      []
  end

  def armed_refutations(_), do: []

  defp token_in_record?("message_id=" <> n, record) do
    Regex.match?(~r/message_id\W{0,6}#{Regex.escape(n)}\b/i, record)
  end

  defp token_in_record?(token, record) do
    String.contains?(record, normalise(token)) or elided_in_record?(token, record)
  end

  defp elided_in_record?(token, record) do
    with true <- Application.get_env(:crane, :report_elided_path_match, true),
         [_, rest] <- Regex.run(~r/\A(?:\.{2,}|\x{2026})(\/[^\/\s]+(?:\/[^\/\s]+)*)\z/u, token) do
      Regex.match?(
        Regex.compile!(Regex.escape(normalise(rest)) <> "(?![\\w\\-/]|\\.\\w)", "u"),
        record
      )
    else
      _ -> false
    end
  end

  defp inherited_text(inherited) when is_list(inherited) do
    inherited
    |> Enum.map_join("\n", fn
      %{} = e ->
        [
          Map.get(e, :detail) || Map.get(e, "detail"),
          Map.get(e, :tool) || Map.get(e, "tool"),
          inspect(Map.get(e, :identity) || Map.get(e, "identity") || %{},
            limit: :infinity,
            printable_limit: :infinity
          )
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")

      other when is_binary(other) ->
        other

      _ ->
        ""
    end)
    |> normalise()
  end

  defp inherited_text(_), do: ""

  defp inherited_present?(inherited) when is_list(inherited), do: inherited != []
  defp inherited_present?(_), do: false

  defp implied_tool(text) do
    cond do
      Regex.match?(~r/\b(?:sent|delivered|transmitted|attached|posted)\b/i, text) ->
        "send_media"

      Regex.match?(
        ~r/\b(?:generated|rendered|submitted|queued|created|processed|completed)\b/i,
        text
      ) ->
        nil

      Regex.match?(~r/\b(?:written|wrote|saved|uploaded)\b/i, text) ->
        "file_write"

      Regex.match?(~r/\b(?:delegated|dispatched|spawned)\b/i, text) ->
        "delegate"

      true ->
        "send_media"
    end
  end

  @promise_re ~r/\b(?:I|we)(?:'ll|\s+will|\s+shall|\s+am\s+going\s+to|'m\s+going\s+to|\s+are\s+going\s+to|'re\s+going\s+to)\s+(?:\w+\s+){0,2}?(?:generate|render|create|produce|make|send|deliver|attach|notify|check|monitor|poll|track|retry|update|follow\s+up|get\s+back|keep\s+you\s+(?:posted|updated)|let\s+you\s+know|dispatch|delegate|submit|queue)\b|\b(?:I|we)(?:'m|\s+am|'re|\s+are)\s+(?:now\s+|currently\s+|already\s+)?(?:working\s+on\s+)?(?:generating|rendering|creating|producing|sending|delivering|submitting|queuing|dispatching|delegating)\b/i

  @spec promise_claims(String.t() | term()) :: [String.t()]
  def promise_claims(text) when is_binary(text) do
    text
    |> clauses()
    |> Enum.filter(fn c ->
      Regex.match?(@promise_re, c) and not Regex.match?(@negation_re, c) and
        not Regex.match?(@denial_re, c)
    end)
  rescue
    e ->
      Crane.FailSoft.record("report_check.promise_claims", e)
      []
  end

  def promise_claims(_), do: []

  defp promise_evidence(result_text) do
    case promise_claims(result_text) do
      [] ->
        []

      [first | _] = claims ->
        [
          %{
            tool: implied_tool(Enum.join(claims, " ")),
            kind: :promised_effect,
            step: nil,
            clause: clip(first),
            detail: nil
          }
        ]
    end
  end

  @effect_tools ~w(send_media file_write notify delegate spawn_actor create_initiative improvement_topics data_store code_act script_publish)
  @effect_confirm %{"code_act" => [:side_effects, "side_effects"]}
  @effect_keys [
    {"local_paths", [:local_paths, "local_paths"]},
    {"path", [:path, "path", :file_path, "file_path"]},
    {"sub_job_id", [:sub_job_id, "sub_job_id"]},
    {"status", [:status, "status"]}
  ]
  @in_flight ~w(pending running queued in_progress)
  @max_effects 4

  @spec effect_tools() :: [String.t()]
  def effect_tools, do: @effect_tools

  @spec verdict_kind(term()) :: String.t() | nil
  def verdict_kind({:contradicted, [%{kind: kind} | _]}) when is_atom(kind),
    do: Atom.to_string(kind)

  def verdict_kind(_), do: nil

  @spec verdict_kinds(verdict()) :: [String.t()]
  def verdict_kinds({:contradicted, evidence}) when is_list(evidence),
    do: evidence |> Enum.map(&Atom.to_string(&1.kind)) |> Enum.uniq()

  def verdict_kinds(_), do: []

  @spec effects([map()]) :: [String.t()]
  def effects(turns) when is_list(turns) do
    turns
    |> Enum.filter(fn t ->
      t.role == "observation" and tool_of(t) in @effect_tools and ok?(t.content) and
        not in_flight?(t.content) and
        confirmed?(tool_of(t), t.content)
    end)
    |> Enum.map(fn t ->
      tool = tool_of(t)
      detail = effect_detail(tool, t.content) || success_detail(t.content)

      "#{tool} ok" <>
        if(detail, do: " " <> detail, else: "") <>
        delivery_detail(t.content)
    end)
    |> Enum.uniq()
    |> Enum.take(-@max_effects)
  rescue
    e ->
      Crane.FailSoft.record("report_check.effects", e)
      []
  end

  def effects(_), do: []

  defp confirmed?(tool, content) do
    case Map.get(@effect_confirm, tool) do
      nil ->
        true

      keys ->
        case confirm_value(content, keys),
          do: (
            nil -> false
            [] -> false
            _ -> true
          )
    end
  end

  defp confirm_value(%{value: v}, keys) when is_map(v), do: Enum.find_value(keys, &Map.get(v, &1))

  defp confirm_value(%{"value" => v}, keys) when is_map(v),
    do: Enum.find_value(keys, &Map.get(v, &1))

  defp confirm_value(_, _), do: nil

  defp effect_detail("code_act", content) do
    case confirm_value(content, [:side_effects, "side_effects"]) do
      effects when is_list(effects) and effects != [] ->
        shown =
          effects
          |> Enum.take(3)
          |> Enum.map(fn e ->
            "#{Map.get(e, "kind") || Map.get(e, :kind) || "effect"}:#{Map.get(e, "target") || Map.get(e, :target) || "?"}"
          end)

        "side_effects=#{length(effects)} " <> Enum.join(shown, " ")

      _ ->
        nil
    end
  end

  defp effect_detail(_, _), do: nil

  defp clauses(text) do
    text
    |> String.split(~r/(?<=[.;!?\n])\s+|\n+/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp tool_of(%{meta: meta}) when is_map(meta),
    do: Map.get(meta, :tool_name) || Map.get(meta, "tool_name")

  defp tool_of(_), do: nil

  defp step_of(%{meta: meta}) when is_map(meta), do: Map.get(meta, :step)
  defp step_of(_), do: nil

  defp ok?(%{ok: true}), do: true
  defp ok?(%{"ok" => true}), do: true
  defp ok?(_), do: false

  defp in_flight?(%{value: value}), do: in_flight_value?(value)
  defp in_flight?(%{"value" => value}), do: in_flight_value?(value)
  defp in_flight?(_), do: false

  defp in_flight_value?(value) when is_map(value) do
    status = Map.get(value, :status) || Map.get(value, "status")
    (is_atom(status) or is_binary(status)) and to_string(status) in @in_flight
  end

  defp in_flight_value?(_), do: false

  defp success_detail(%{value: value}), do: value_detail(value)
  defp success_detail(%{"value" => value}), do: value_detail(value)
  defp success_detail(_), do: nil
  defp delivery_detail(%{value: value}), do: delivery_detail_value(value)
  defp delivery_detail(%{"value" => value}), do: delivery_detail_value(value)
  defp delivery_detail(_), do: ""

  defp delivery_detail_value(value) when is_map(value) do
    dest = Map.get(value, :destination) || Map.get(value, "destination")
    mid = Map.get(value, :message_id) || Map.get(value, "message_id")

    [
      if(dest, do: "destination=#{render_value(dest)}"),
      if(mid, do: "message_id=#{render_value(mid)}")
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> ""
      parts -> " " <> Enum.join(parts, " ")
    end
  end

  defp delivery_detail_value(_), do: ""

  defp value_detail(value) when is_map(value) do
    @effect_keys
    |> Enum.find_value(fn {label, keys} ->
      case Enum.find_value(keys, &Map.get(value, &1)) do
        nil -> nil
        v -> "#{label}=#{render_value(v)}"
      end
    end)
  end

  defp value_detail(_), do: nil

  defp render_value(v) when is_binary(v), do: String.slice(v, 0, 80)

  defp render_value(v) when is_list(v),
    do: v |> Enum.take(2) |> Enum.map_join(",", &render_value/1)

  defp render_value(v) when is_atom(v), do: Atom.to_string(v)
  defp render_value(v), do: v |> inspect() |> String.slice(0, 80)

  @doc false
  def clip(text), do: String.slice(text, 0, @clip_len)

  @doc false
  def unregistered_subjects do
    @subjects
    |> Enum.map(&elem(&1, 0))
    |> Enum.reject(&ExpertiseDirectoryServer.tool_registered?/1)
  end
end
