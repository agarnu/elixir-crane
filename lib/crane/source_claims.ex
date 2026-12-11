# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SourceClaims do
  @moduledoc """
  Checks the sources cited in an actor's finished output. It extracts claims from each line
  (preprint IDs, URLs, DOIs, file paths, and author-year references), compares them with the
  files the actor read during the job and, when web checks are enabled, with lookups limited
  to an allowlist of hosts and a fixed budget, then assigns each claim a verdict. The results
  are annotated into the text inside a labelled block and recorded as a source_check event on
  the job log. If the check fails, every claim is labelled unverified and the output is still
  returned.
  - annotate_done/3 runs the check for enabled actors and returns the annotated text and
    report
  - extract/1 lists the claims found in a text
  - record/3 appends a report to the job's event log
  - Configuration keys: :source_check, :source_check_actors, and :source_check_web
  """

  require Logger

  alias Crane.EventLog

  @block_open "--- SOURCE CHECK (crane runtime, mechanical — not the researcher's own words) ---"
  @block_close "--- END SOURCE CHECK ---"
  @tag_open " ⟦source check: "
  @tag_close "⟧"
  @whitelist ~w(arxiv.org huggingface.co github.com api.github.com docs.anthropic.com)
  @whitelist_suffixes ~w(.wikipedia.org)

  @max_web_checks 12
  @max_body 600_000

  @stop ~w(the and for with from that this into their there these those which what when where
           while about over under between using used use based toward towards study paper
           shows show showed found finds work works approach method methods results result
           model models also more most such than then they them have has had were was are
           been being its it's our your can could would should may might via per not
           source sources article preprint arxiv http https www com org html abs pdf doi
           available online accessed retrieved https proceedings conference journal vol
           pages page et al)

  @type kind :: :arxiv | :url | :doi | :file | :reference
  @type verdict :: :verified | :mismatch | :not_found | :unverified
  @type claim :: %{kind: kind(), id: String.t(), line: String.t(), line_no: non_neg_integer()}
  @type checked :: %{
          kind: kind(),
          id: String.t(),
          line_no: non_neg_integer(),
          verdict: verdict(),
          reason: String.t()
        }

  @spec annotate_done(String.t() | nil, String.t(), list()) ::
          {:ok, String.t(), map()} | :skip
  def annotate_done(actor_id, text, turns) when is_binary(text) do
    if enabled_for?(actor_id) do
      try do
        report = check(text, turns)
        {:ok, annotate(text, report), report}
      rescue
        e ->
          Logger.warning(
            "[source_claims] check crashed (labelled unverified): #{Exception.message(e)}"
          )

          failed_open(text)
      catch
        kind, reason ->
          Logger.warning(
            "[source_claims] check failed (labelled unverified): #{inspect({kind, reason})}"
          )

          failed_open(text)
      end
    else
      :skip
    end
  end

  def annotate_done(_actor_id, _text, _turns), do: :skip

  defp failed_open(text) do
    report = %{items: [], sources_read: [], from_knowledge: false, web: web?(), error: true}
    {:ok, annotate(text, report), report}
  end

  def enabled_for?(actor_id) when is_binary(actor_id) do
    Application.get_env(:crane, :source_check, true) and
      actor_id in Application.get_env(:crane, :source_check_actors, ["researcher"])
  end

  def enabled_for?(_), do: false

  def web?, do: Application.get_env(:crane, :source_check_web, false) == true

  def record(job_id, actor_id, report) do
    items = Map.get(report, :items, [])
    counts = Enum.frequencies_by(items, & &1.verdict)

    EventLog.append("job:#{job_id}", "source_check", %{
      actor_id: actor_id,
      claims: length(items),
      verified: Map.get(counts, :verified, 0),
      mismatch: Map.get(counts, :mismatch, 0),
      not_found: Map.get(counts, :not_found, 0),
      unverified: Map.get(counts, :unverified, 0),
      from_knowledge: Map.get(report, :from_knowledge, false),
      web: Map.get(report, :web, false),
      error: Map.get(report, :error, false),
      items:
        Enum.map(items, fn i ->
          %{
            kind: i.kind,
            id: String.slice(i.id, 0, 200),
            verdict: i.verdict,
            reason: String.slice(i.reason, 0, 300)
          }
        end)
    })
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @url_re ~r{https?://[^\s<>"'`\]\[)(]+(?:\([^\s()]*\)[^\s<>"'`\]\[)(]*)*}u
  @arxiv_re ~r/\barXiv:\s*((?:\d{4}\.\d{4,5}|[a-z\-]+(?:\.[A-Z]{2})?\/\d{7}))(?:v\d+)?/iu
  @arxiv_url_re ~r/arxiv\.org\/(?:abs|pdf|html)\/((?:\d{4}\.\d{4,5}|[a-z\-]+(?:\.[A-Z]{2})?\/\d{7}))(?:v\d+)?/iu
  @arxiv_doi_re ~r/10\.48550\/arXiv\.(\d{4}\.\d{4,5})/iu
  @doi_re ~r/\b(10\.\d{4,9}\/[^\s"'<>]+)/u
  @path_re ~r/(?<![\w\/.:~-])((?:\/[\w.\-]+)+\/[\w\-][\w.\-]*\.[A-Za-z0-9]{1,6}|(?:[\w\-]+\/)+[\w\-][\w.\-]*\.[A-Za-z0-9]{1,6})(?![\w\/])/u
  @ref_res [
    ~r/\b[A-Z][\p{L}'\-]+,\s+[A-Z]\.[^\n()]{0,160}?\((?:19|20)\d{2}[a-z]?\)/u,
    ~r/\b[A-Z][\p{L}'\-]+(?:\s+[A-Z][\p{L}'\-]+)?\s+et\s+al\.?,?\s*\(?(?:19|20)\d{2}[a-z]?\)?/u,
    ~r/\b[A-Z][\p{L}'\-]+(?:,?\s+(?:and|&)\s+[A-Z][\p{L}'\-]+)?,?\s+\((?:19|20)\d{2}[a-z]?\)/u,
    ~r/\([A-Z][\p{L}'\-]+(?:,?\s+(?:and|&)\s+[A-Z][\p{L}'\-]+)?,?\s+(?:19|20)\d{2}[a-z]?\)/u,
    ~r/["“][^"”\n]{15,200}["”][^\n]{0,80}\b(?:19|20)\d{2}\b/u
  ]
  @title_re ~r/["“*]([^"”*\n]{15,200}?)[.,]?["”*]/u

  @spec extract(String.t()) :: [claim()]
  def extract(text) when is_binary(text) do
    text
    |> strip()
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.flat_map(fn {line, n} -> line_claims(line, n) end)
    |> Enum.uniq_by(&{&1.kind, &1.id, &1.line_no})
  end

  defp line_claims(line, n) do
    urls = Regex.scan(@url_re, line) |> Enum.map(fn [u] -> trim_url(u) end)

    {arxiv_urls, other_urls} = Enum.split_with(urls, &Regex.match?(@arxiv_url_re, &1))
    {doi_urls, plain_urls} = Enum.split_with(other_urls, &doi_url?/1)

    arxiv_ids =
      (Regex.scan(@arxiv_re, line, capture: :all_but_first) ++
         Enum.flat_map(arxiv_urls, &Regex.scan(@arxiv_url_re, &1, capture: :all_but_first)) ++
         Regex.scan(@arxiv_doi_re, line, capture: :all_but_first))
      |> List.flatten()
      |> Enum.uniq()

    no_urls = Regex.replace(@url_re, line, " ")

    dois =
      (Regex.scan(@doi_re, no_urls, capture: :all_but_first) |> List.flatten()) ++
        Enum.flat_map(doi_urls, fn u ->
          Regex.scan(@doi_re, u, capture: :all_but_first) |> List.flatten()
        end)

    dois =
      dois
      |> Enum.map(&trim_punct/1)
      |> Enum.reject(&Regex.match?(~r/^10\.48550\/arXiv\./i, &1))
      |> Enum.uniq()

    no_ids = Regex.replace(@doi_re, no_urls, " ")

    paths =
      Regex.scan(@path_re, no_ids, capture: :all_but_first)
      |> List.flatten()
      |> Enum.map(&trim_punct/1)
      |> Enum.reject(&version_like?/1)
      |> Enum.uniq()

    identified =
      Enum.map(arxiv_ids, &%{kind: :arxiv, id: &1, line: line, line_no: n}) ++
        Enum.map(plain_urls, &%{kind: :url, id: &1, line: line, line_no: n}) ++
        Enum.map(dois, &%{kind: :doi, id: &1, line: line, line_no: n}) ++
        Enum.map(paths, &%{kind: :file, id: &1, line: line, line_no: n})

    if identified == [] do
      line |> references() |> Enum.map(&%{kind: :reference, id: &1, line: line, line_no: n})
    else
      identified
    end
  end

  defp references(line) do
    @ref_res
    |> Enum.flat_map(&Regex.scan(&1, line, return: :index))
    |> Enum.map(fn [{start, len} | _] -> {start, len} end)
    |> Enum.sort_by(fn {start, len} -> {start, -len} end)
    |> Enum.reduce({[], -1}, fn {start, len}, {kept, reach} ->
      if start > reach, do: {[{start, len} | kept], start + len - 1}, else: {kept, reach}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.map(fn {start, len} -> line |> binary_part(start, len) |> String.trim() end)
  end

  defp doi_url?(u), do: Regex.match?(~r{^https?://(dx\.)?doi\.org/}i, u)

  defp trim_url(u) do
    u =
      String.trim_trailing(u, ".")
      |> String.trim_trailing(",")
      |> String.trim_trailing(";")
      |> String.trim_trailing(":")

    if String.ends_with?(u, ")") and count(u, "(") < count(u, ")"),
      do: trim_url(String.slice(u, 0..-2//1)),
      else: u
  end

  defp count(s, c), do: length(String.split(s, c)) - 1

  defp trim_punct(s),
    do:
      String.trim_trailing(s, ".")
      |> String.trim_trailing(",")
      |> String.trim_trailing(";")
      |> String.trim_trailing(")")

  defp version_like?(p), do: Regex.match?(~r{^[\d./]+$}, p)

  @spec check(String.t(), list(), keyword()) :: map()
  def check(text, turns, opts \\ []) do
    web = Keyword.get(opts, :web, web?())

    http =
      Keyword.get(opts, :http_fn) || Application.get_env(:crane, :source_check_http_fn) ||
        (&http_get/1)

    today = Keyword.get(opts, :today, Date.utc_today())
    reads = files_read(turns)
    claims = extract(text)
    alias_of = backrefs(claims)

    indexed =
      claims |> Enum.with_index() |> Enum.reject(fn {_, i} -> Map.has_key?(alias_of, i) end)

    {webbed, rest} =
      if web do
        {w, r} = Enum.split_with(indexed, fn {c, _} -> c.kind in [:arxiv, :url, :reference] end)
        {Enum.take(w, @max_web_checks), Enum.drop(w, @max_web_checks) ++ r}
      else
        {[], indexed}
      end

    capped =
      if web,
        do:
          MapSet.new(
            Enum.drop(
              Enum.filter(indexed, fn {c, _} -> c.kind in [:arxiv, :url, :reference] end),
              @max_web_checks
            ),
            &elem(&1, 1)
          ),
        else: MapSet.new()

    web_checked =
      webbed
      |> Task.async_stream(fn {c, i} -> {i, check_one(c, reads, true, http, today)} end,
        max_concurrency: 4,
        timeout: 20_000,
        on_timeout: :kill_task
      )
      |> Enum.zip(webbed)
      |> Enum.map(fn
        {{:ok, pair}, _} ->
          pair

        {{:exit, _}, {c, i}} ->
          {i, verdict(c, :unverified, "could not check: the lookup timed out")}
      end)

    offline_checked =
      Enum.map(rest, fn {c, i} ->
        {i, check_one(c, reads, false, http, today, MapSet.member?(capped, i))}
      end)

    checked = Map.new(web_checked ++ offline_checked)

    items =
      claims
      |> Enum.with_index()
      |> Enum.map(fn {c, i} ->
        case Map.fetch(alias_of, i) do
          {:ok, j} ->
            canon = Map.fetch!(checked, j)

            verdict(
              c,
              canon.verdict,
              "same reference as line #{canon.line_no + 1} — " <> canon.reason
            )

          :error ->
            Map.fetch!(checked, i)
        end
      end)

    %{
      items: items,
      sources_read: Map.keys(reads),
      from_knowledge: items == [] and map_size(reads) == 0,
      web: web,
      error: false
    }
  end

  defp backrefs(claims) do
    claims
    |> Enum.with_index()
    |> Enum.filter(fn {c, _} -> c.kind == :reference and ref_key(c.id) != nil end)
    |> Enum.group_by(fn {c, _} -> ref_key(c.id) end)
    |> Enum.flat_map(fn {_key, group} ->
      {_, canon} = Enum.find(group, hd(group), fn {c, _} -> Regex.match?(@title_re, c.line) end)
      for {_, i} <- group, i != canon, do: {i, canon}
    end)
    |> Map.new()
  end

  defp ref_key(ref) do
    with [name] <- Regex.run(~r/[A-Z][\p{L}'\-]+/u, ref, capture: :first),
         [year] <- Regex.run(~r/(?:19|20)\d{2}/, ref, capture: :first) do
      {fold(name), year}
    else
      _ -> nil
    end
  end

  defp check_one(c, reads, web, http, today, over_cap \\ false)

  defp check_one(%{kind: :file} = c, reads, _web, _http, _today, _cap), do: check_file(c, reads)

  defp check_one(%{kind: :doi} = c, _reads, _web, _http, _today, _cap),
    do: verdict(c, :unverified, "not checked: doi.org is not on the research source whitelist")

  defp check_one(%{kind: :arxiv} = c, _reads, web, http, today, cap) do
    case arxiv_possible?(c.id, today) do
      {:error, why} ->
        verdict(
          c,
          :not_found,
          "not a possible arXiv identifier (#{why}) — treat the citation as fabricated"
        )

      :ok when web ->
        check_arxiv_web(c, http)

      :ok ->
        verdict(c, :unverified, no_web_reason(cap))
    end
  end

  defp check_one(%{kind: :url} = c, _reads, web, http, _today, cap) do
    cond do
      not whitelisted?(c.id) ->
        verdict(
          c,
          :unverified,
          "not checked: #{host(c.id) || "this host"} is outside the research source whitelist (arXiv, Hugging Face, Wikipedia, GitHub, docs.anthropic.com)"
        )

      web ->
        check_url_web(c, http)

      true ->
        verdict(c, :unverified, no_web_reason(cap))
    end
  end

  defp check_one(%{kind: :reference} = c, _reads, web, http, _today, cap) do
    if web,
      do: check_reference_web(c, http),
      else:
        verdict(
          c,
          :unverified,
          "no checkable identifier (no URL, arXiv id or file); " <> no_web_reason(cap)
        )
  end

  defp no_web_reason(true),
    do: "not checked: over the per-report limit of #{@max_web_checks} web checks"

  defp no_web_reason(_), do: "not checked: crane has no web access in this deployment"

  defp verdict(c, v, reason),
    do: %{kind: c.kind, id: c.id, line_no: c.line_no, verdict: v, reason: reason}

  @doc false
  def files_read(turns) when is_list(turns) do
    Enum.reduce(turns, %{}, fn
      %{role: "observation", meta: %{tool_name: "file_read"}, content: %{ok: true, value: v}}, acc
      when is_map(v) ->
        path = Map.get(v, :path) || Map.get(v, "path")
        content = Map.get(v, :content) || Map.get(v, "content")
        if is_binary(path) and is_binary(content), do: Map.put(acc, path, content), else: acc

      _, acc ->
        acc
    end)
  end

  def files_read(_), do: %{}

  defp check_file(c, reads) do
    case Enum.find(reads, fn {path, _} ->
           path == c.id or String.ends_with?(path, "/" <> String.trim_leading(c.id, "/"))
         end) do
      nil ->
        verdict(c, :unverified, "cited, but this job never read it")

      {path, content} ->
        case quotes(c.line) do
          [] ->
            verdict(c, :verified, "read in this job (#{path})")

          qs ->
            index = Crane.SourceCitation.index([{path, content}])

            case Enum.reject(qs, &match?({:ok, _, _}, Crane.SourceCitation.verify(index, &1))) do
              [] ->
                verdict(c, :verified, "read in this job; the quoted text appears in it verbatim")

              [bad | _] ->
                verdict(
                  c,
                  :mismatch,
                  "read in this job, but the quoted text is NOT in it: \"#{String.slice(bad, 0, 80)}\""
                )
            end
        end
    end
  end

  defp quotes(line) do
    (Regex.scan(~r/"([^"\n]{20,})"/u, line, capture: :all_but_first) ++
       Regex.scan(~r/“([^”\n]{20,})”/u, line, capture: :all_but_first) ++
       Regex.scan(~r/`([^`\n]{20,})`/u, line, capture: :all_but_first))
    |> List.flatten()
  end

  @doc false
  def arxiv_possible?(id, today \\ Date.utc_today()) do
    case Regex.run(~r/^(\d{2})(\d{2})\.(\d{4,5})$/, id) do
      [_, yy, mm, num] ->
        y = String.to_integer(yy)
        m = String.to_integer(mm)
        yymm = y * 100 + m
        now = rem(today.year, 100) * 100 + today.month

        cond do
          m < 1 or m > 12 ->
            {:error, "month #{mm}"}

          yymm < 704 ->
            {:error, "new-style ids start at 0704"}

          yymm > now ->
            {:error, "#{yy}#{mm} is in the future"}

          yymm < 1501 and String.length(num) != 4 ->
            {:error, "ids before 1501 have 4-digit numbers"}

          yymm >= 1501 and String.length(num) != 5 ->
            {:error, "ids from 1501 have 5-digit numbers"}

          true ->
            :ok
        end

      nil ->
        if Regex.match?(~r/^[a-z\-]+(\.[A-Z]{2})?\/\d{7}$/, id),
          do: :ok,
          else: {:error, "unrecognised shape"}
    end
  end

  defp check_arxiv_web(c, http) do
    case fetch("https://arxiv.org/abs/" <> c.id, http) do
      {:ok, 200, body} ->
        title = meta(body, "citation_title")
        authors = metas(body, "citation_author")
        abstract = meta(body, "citation_abstract") || ""

        if title in [nil, ""] do
          verdict(
            c,
            :unverified,
            "could not check: arxiv.org answered but the page carried no title"
          )
        else
          support(c, "arXiv:#{c.id}", title, Enum.join([title, abstract | authors], " "), authors)
        end

      {:ok, s, _} when s in [404, 410] ->
        verdict(
          c,
          :not_found,
          "arxiv.org has no paper #{c.id} (HTTP #{s}) — treat the citation as fabricated"
        )

      {:ok, s, _} ->
        verdict(c, :unverified, "could not check: arxiv.org answered HTTP #{s}")

      {:error, why} ->
        verdict(c, :unverified, "could not check: #{short(why)}")
    end
  end

  defp check_url_web(c, http) do
    case fetch(c.id, http) do
      {:ok, s, body} when s in 200..299 ->
        title = html_title(body) || ""

        text =
          Enum.join(
            [
              title,
              meta(body, "description") || "",
              meta_prop(body, "og:description") || "",
              visible_text(body)
            ],
            " "
          )

        support(c, c.id, title, text, [])

      {:ok, s, _} when s in [404, 410] ->
        verdict(
          c,
          :not_found,
          "the page does not exist (HTTP #{s}) — treat the citation as fabricated"
        )

      {:ok, s, _} ->
        verdict(c, :unverified, "could not check: HTTP #{s}")

      {:error, why} ->
        verdict(c, :unverified, "could not check: #{short(why)}")
    end
  end

  defp fetch(url, http) do
    case get(http, url) do
      {:ok, s, _body, location} when s in 300..399 and is_binary(location) ->
        next = URI.merge(url, location) |> URI.to_string()

        if whitelisted?(next) do
          case get(http, next) do
            {:ok, s2, b2, _} -> {:ok, s2, b2}
            other -> other
          end
        else
          {:ok, s, ""}
        end

      {:ok, s, body, _} ->
        {:ok, s, body}

      other ->
        other
    end
  end

  defp get(http, url) do
    case http.(url) do
      {:ok, s, b} when is_integer(s) -> {:ok, s, to_string(b), nil}
      {:ok, s, b, l} when is_integer(s) -> {:ok, s, to_string(b), l}
      {:error, r} -> {:error, r}
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp check_reference_web(c, http) do
    q =
      case Regex.run(@title_re, c.line) do
        [_, title] ->
          title

        nil ->
          c.line
          |> String.replace(~r/[^\p{L}\p{N}\s\-]/u, " ")
          |> String.split()
          |> Enum.take(24)
          |> Enum.join(" ")
      end

    case fetch(
           "https://huggingface.co/api/papers/search?limit=10&q=" <> URI.encode_www_form(q),
           http
         ) do
      {:ok, 200, body} ->
        with {:ok, results} when is_list(results) <- decode_index(body),
             %{} = hit <- Enum.find(results, &title_in_line?(paper_title(&1), c.line)) do
          id = get_in(hit, ["paper", "id"]) || Map.get(hit, "id")
          found = "arXiv:#{id} \"#{paper_title(hit)}\""

          case author_conflict(c.id, paper_authors(hit)) do
            [] ->
              verdict(
                c,
                :verified,
                "found in the arXiv index as #{found} (its full title appears in this line)"
              )

            missing ->
              verdict(
                c,
                :mismatch,
                "the title is real (#{found}), but the cited author(s) #{Enum.join(missing, ", ")} " <>
                  "are not among its authors — the citation is partly fabricated"
              )
          end
        else
          {:error, :undecodable} ->
            verdict(
              c,
              :unverified,
              "no checkable identifier; the paper index answer could not be read"
            )

          _ ->
            verdict(
              c,
              :unverified,
              "no checkable identifier, and no paper in the arXiv/Hugging Face index has a title matching this line — could not verify (this does not prove it does not exist)"
            )
        end

      {:ok, s, _} ->
        verdict(c, :unverified, "no checkable identifier; the paper index answered HTTP #{s}")

      {:error, why} ->
        verdict(c, :unverified, "no checkable identifier; could not search: #{short(why)}")
    end
  end

  defp decode_index(body) do
    case Jason.decode(body) do
      {:ok, l} when is_list(l) -> {:ok, l}
      _ -> {:error, :undecodable}
    end
  end

  defp paper_authors(%{"paper" => %{"authors" => as}}) when is_list(as),
    do: Enum.map(as, &Map.get(&1, "name", ""))

  defp paper_authors(%{"authors" => as}) when is_list(as),
    do: Enum.map(as, &Map.get(&1, "name", ""))

  defp paper_authors(_), do: []

  @doc false
  def author_conflict(citation, authors) do
    real = authors |> Enum.flat_map(&name_tokens/1) |> MapSet.new()

    if MapSet.size(real) == 0 do
      []
    else
      citation |> cited_surnames() |> Enum.reject(&MapSet.member?(real, fold(&1))) |> Enum.uniq()
    end
  end

  defp cited_surnames(citation) do
    apa =
      Regex.scan(~r/([A-Z][\p{L}'\-]+),\s+(?:[A-Z]\.\s*-?\s*)+/u, citation,
        capture: :all_but_first
      )
      |> List.flatten()

    if apa != [] do
      apa
    else
      Regex.scan(
        ~r/([A-Z][\p{L}'\-]+)\s+et\s+al|([A-Z][\p{L}'\-]+)(?:,?\s+(?:and|&)\s+([A-Z][\p{L}'\-]+))?(?:\s+\(|,\s+)(?:19|20)\d{2}[a-z]?\)/u,
        citation,
        capture: :all_but_first
      )
      |> List.flatten()
      |> Enum.reject(&(&1 == ""))
    end
  end

  defp name_tokens(name),
    do: name |> String.replace(",", " ") |> String.split() |> Enum.map(&fold/1)

  defp fold(s) do
    s
    |> :unicode.characters_to_nfd_binary()
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
  end

  defp paper_title(%{"title" => t}) when is_binary(t), do: t
  defp paper_title(%{"paper" => %{"title" => t}}) when is_binary(t), do: t
  defp paper_title(_), do: ""

  defp title_in_line?(title, line) do
    t = norm(title)
    length(String.split(t)) >= 3 and String.contains?(" " <> norm(line) <> " ", " " <> t <> " ")
  end

  defp norm(s),
    do: s |> String.downcase() |> String.replace(~r/[^\p{L}\p{N}]+/u, " ") |> String.trim()

  defp support(c, label, title, source_text, authors) do
    cited = c.line |> cited_surnames() |> Enum.map(&fold/1) |> MapSet.new()

    claim_words =
      c.line |> strip_identifiers() |> content_words() |> Enum.reject(&MapSet.member?(cited, &1))

    source_words = MapSet.new(content_words(source_text))

    hits = Enum.count(claim_words, &MapSet.member?(source_words, &1))
    n = length(claim_words)
    ratio = if n > 0, do: hits / n, else: 0.0
    shown = String.slice(String.trim(title), 0, 120)
    missing = author_conflict(c.line, authors)

    cond do
      missing != [] ->
        verdict(
          c,
          :mismatch,
          "#{label} exists (\"#{shown}\"), but the cited author(s) #{Enum.join(missing, ", ")} are not among its authors"
        )

      n < 3 ->
        verdict(c, :verified, "exists: \"#{shown}\" (the line names nothing further to compare)")

      ratio >= 0.4 ->
        verdict(
          c,
          :verified,
          "exists: \"#{shown}\" — #{hits} of #{n} key words on the citing line appear in it"
        )

      ratio >= 0.2 ->
        verdict(
          c,
          :unverified,
          "#{label} exists (\"#{shown}\"), but only #{hits} of #{n} key words on the citing line appear in it — " <>
            "could not confirm it supports this line"
        )

      true ->
        verdict(
          c,
          :mismatch,
          "#{label} exists but is \"#{shown}\" — only #{hits} of #{n} key words on the citing line appear in it; " <>
            "the citation does not support this line (wrong or fabricated attribution)"
        )
    end
  end

  defp strip_identifiers(line) do
    line
    |> then(&Regex.replace(@url_re, &1, " "))
    |> then(&Regex.replace(@arxiv_re, &1, " "))
    |> then(&Regex.replace(@doi_re, &1, " "))
  end

  defp content_words(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}\s\-]/u, " ")
    |> String.split(~r/[\s\-]+/u, trim: true)
    |> Enum.filter(&(String.length(&1) >= 4 and not Regex.match?(~r/^\d+$/, &1)))
    |> Enum.reject(&(&1 in @stop))
    |> Enum.map(&stem/1)
    |> Enum.uniq()
  end

  defp stem(w) do
    cond do
      String.ends_with?(w, "ies") and String.length(w) > 5 ->
        String.slice(w, 0..-4//1) <> "y"

      String.ends_with?(w, "s") and not String.ends_with?(w, "ss") and String.length(w) > 4 ->
        String.slice(w, 0..-2//1)

      true ->
        w
    end
  end

  defp meta(body, name) do
    case Regex.run(~r/<meta\s+name="#{Regex.escape(name)}"\s+content="([^"]*)"/iu, body) do
      [_, v] -> unescape(v)
      _ -> nil
    end
  end

  defp metas(body, name) do
    Regex.scan(~r/<meta\s+name="#{Regex.escape(name)}"\s+content="([^"]*)"/iu, body,
      capture: :all_but_first
    )
    |> List.flatten()
    |> Enum.map(&unescape/1)
  end

  defp meta_prop(body, prop) do
    case Regex.run(~r/<meta\s+property="#{Regex.escape(prop)}"\s+content="([^"]*)"/iu, body) do
      [_, v] -> unescape(v)
      _ -> nil
    end
  end

  defp html_title(body) do
    case Regex.run(~r/<title[^>]*>([^<]*)<\/title>/iu, body) do
      [_, t] -> unescape(String.trim(t))
      _ -> nil
    end
  end

  defp visible_text(body) do
    body
    |> String.slice(0, @max_body)
    |> then(&Regex.replace(~r/<(script|style)[^>]*>.*?<\/\1>/isu, &1, " "))
    |> then(&Regex.replace(~r/<[^>]+>/u, &1, " "))
    |> unescape()
  end

  defp unescape(s) do
    s
    |> String.replace("&amp;", "&")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
  end

  @doc false
  def whitelisted?(url) do
    case host(url) do
      nil ->
        false

      h ->
        h in @whitelist or Enum.any?(@whitelist, &String.ends_with?(h, "." <> &1)) or
          Enum.any?(@whitelist_suffixes, &String.ends_with?(h, &1))
    end
  end

  defp host(url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) -> String.downcase(h)
      _ -> nil
    end
  end

  @doc false
  def http_get(url) do
    if whitelisted?(url) do
      :inets.start()
      :ssl.start()

      ssl = [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]

      headers = [{~c"user-agent", ~c"crane-source-check/1 (citation verification; GET only)"}]

      case :httpc.request(
             :get,
             {String.to_charlist(url), headers},
             [timeout: 8_000, connect_timeout: 4_000, autoredirect: false, ssl: ssl],
             body_format: :binary
           ) do
        {:ok, {{_, status, _}, resp_headers, body}} ->
          location =
            Enum.find_value(resp_headers, fn {k, v} ->
              if to_string(k) == "location", do: to_string(v)
            end)

          {:ok, status, binary_part(body, 0, min(byte_size(body), @max_body)), location}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :not_whitelisted}
    end
  end

  defp short({:failed_connect, _}), do: "connection failed"
  defp short(:timeout), do: "timed out"
  defp short(:not_whitelisted), do: "host not whitelisted"
  defp short(other), do: other |> inspect() |> String.slice(0, 80)

  @spec annotate(String.t(), map()) :: String.t()
  def annotate(text, %{items: items} = report) do
    cond do
      Map.get(report, :error) ->
        text <>
          "\n\n" <>
          Enum.join(
            [
              @block_open,
              "The source check could not run on this report. Every source it cites is UNVERIFIED.",
              @block_close
            ],
            "\n"
          )

      items == [] and Map.get(report, :from_knowledge) ->
        text <>
          "\n\n" <>
          Enum.join(
            [
              @block_open,
              "No source was read or cited in this job. These findings come from the model's own knowledge and are UNVERIFIED.",
              @block_close
            ],
            "\n"
          )

      items == [] ->
        text

      true ->
        by_line = Enum.group_by(items, & &1.line_no)

        tagged =
          text
          |> String.split("\n")
          |> Enum.with_index()
          |> Enum.map(fn {line, n} ->
            case Map.get(by_line, n) do
              nil ->
                line

              its ->
                line <>
                  @tag_open <>
                  Enum.map_join(its, "; ", &"#{short_id(&1)} #{label(&1.verdict)}") <> @tag_close
            end
          end)
          |> Enum.join("\n")

        tagged <> "\n\n" <> block(items)
    end
  end

  defp block(items) do
    counts = Enum.frequencies_by(items, & &1.verdict)

    summary =
      [:verified, :not_found, :mismatch, :unverified]
      |> Enum.filter(&Map.has_key?(counts, &1))
      |> Enum.map_join(" · ", &"#{counts[&1]} #{label(&1)}")

    lines = Enum.map(items, &"- #{label(&1.verdict)} #{short_id(&1)} — #{&1.reason}")

    trailer =
      if Enum.any?(items, &(&1.verdict != :verified)),
        do: [
          "Only VERIFIED sources were checked. Do not present a claim that rests on a NOT FOUND, MISMATCH or UNVERIFIED source as sourced fact."
        ],
        else: []

    Enum.join([@block_open, summary] ++ lines ++ trailer ++ [@block_close], "\n")
  end

  defp label(:verified), do: "VERIFIED"
  defp label(:not_found), do: "NOT FOUND"
  defp label(:mismatch), do: "MISMATCH"
  defp label(:unverified), do: "UNVERIFIED"

  defp short_id(%{kind: :arxiv, id: id}), do: "arXiv:" <> id
  defp short_id(%{kind: :doi, id: id}), do: "doi:" <> id
  defp short_id(%{kind: :reference, id: id}), do: "\"" <> String.slice(id, 0, 60) <> "\""
  defp short_id(%{id: id}), do: String.slice(id, 0, 100)

  @spec strip(String.t()) :: String.t()
  def strip(text) when is_binary(text) do
    text
    |> then(
      &Regex.replace(
        ~r/\n\n#{Regex.escape(@block_open)}\n.*?\n#{Regex.escape(@block_close)}/su,
        &1,
        ""
      )
    )
    |> then(
      &Regex.replace(~r/#{Regex.escape(@tag_open)}[^#{@tag_close}\n]*#{@tag_close}/u, &1, "")
    )
  end

  def strip(other), do: other
end
