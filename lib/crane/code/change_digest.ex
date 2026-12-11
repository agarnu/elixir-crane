# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.ChangeDigest do
  @moduledoc """
  Builds a change digest for proposed file edits so a reviewer can see what changed beyond
  line counts. Every file gets added and removed line counts and limited unified hunks. Elixir
  sources (.ex and .exs) are also parsed on both sides to compare function heads, default
  arguments, body fingerprints, module attributes, config entries, and test definitions.
  Unparseable files fall back to line comparison, and failures are reported per file.
  - of/2 builds the digest from file entries, reading prior content through a lookup function
  - test_changes/2 compares test definitions between two source strings
  - lines/2 renders capped summary lines, flagging removed tests and dropped assertions
  - diff_text/2 renders unified hunks within a byte budget
  - without_hunks/1 strips hunk text from a digest
  """

  @parse_exts ~w(.ex .exs)
  @doc_attrs ~w(doc moduledoc typedoc spec impl type typep opaque callback macrocallback deprecated since dialyzer compile)a
  @def_kinds ~w(def defp defmacro defmacrop defguard defguardp defdelegate)a

  @line_limit 40
  @max_line_chars 300
  @max_diff_bytes 4_000
  @context_lines 2

  @type base_fun :: (String.t() -> {:ok, String.t(), term()} | :error)

  @spec of([map()], base_fun()) :: map()
  def of(files, base_fun \\ &Crane.Code.Source.text/1) when is_list(files) do
    %{"version" => 1, "files" => Enum.map(files, &file_digest(&1, base_fun))}
  end

  defp file_digest(%{"path" => path} = f, base_fun) do
    before = base_text(path, base_fun)
    after_text = if f["delete"] == true, do: nil, else: f["content"]

    kind =
      cond do
        after_text == nil -> "deleted"
        before == nil -> "created"
        true -> "changed"
      end

    {added, removed, hunks} = line_diff(before || "", after_text || "")

    base = %{
      "path" => path,
      "kind" => kind,
      "added" => added,
      "removed" => removed,
      "hunks" => hunks
    }

    if Path.extname(path) in @parse_exts do
      Map.merge(base, structural(path, before, after_text))
    else
      Map.put(base, "parsed", false)
    end
  rescue
    e ->
      %{
        "path" => f["path"],
        "kind" => "unknown",
        "error" => Exception.message(e) |> String.slice(0, 200)
      }
  end

  defp file_digest(other, _),
    do: %{
      "path" => nil,
      "kind" => "unknown",
      "error" => "bad file entry: " <> (inspect(other) |> String.slice(0, 80))
    }

  defp base_text(path, base_fun) do
    case base_fun.(path) do
      {:ok, text, _where} when is_binary(text) -> text
      _ -> nil
    end
  end

  defp structural(path, before, after_text) do
    with {:ok, b} <- parse(before, path),
         {:ok, a} <- parse(after_text, path) do
      {heads, defaults, bodies} = compare_functions(b.functions, a.functions)

      %{
        "parsed" => true,
        "heads" => heads,
        "defaults" => defaults,
        "bodies" => bodies,
        "attributes" => compare_kv(b.attributes, a.attributes, "attribute"),
        "config" => compare_kv(b.config, a.config, "key"),
        "tests" => compare_tests(b.tests, a.tests, b.test_bodies, a.test_bodies)
      }
    else
      {:error, which, reason} -> %{"parsed" => false, "parse_error" => "#{which}: #{reason}"}
    end
  end

  defp parse(nil, _path),
    do: {:ok, %{functions: %{}, attributes: %{}, config: %{}, tests: [], test_bodies: []}}

  defp parse(text, path) do
    case Code.string_to_quoted(text, file: path, emit_warnings: false) do
      {:ok, ast} ->
        acc =
          collect(ast, nil, %{
            functions: %{},
            attributes: %{},
            config: %{},
            tests: [],
            test_bodies: [],
            order: 0
          })

        {:ok,
         %{
           acc
           | functions: Map.new(acc.functions, fn {k, v} -> {k, Enum.reverse(v)} end),
             tests: Enum.reverse(acc.tests),
             test_bodies: Enum.reverse(acc.test_bodies)
         }}

      {:error, {meta, msg, token}} ->
        {:error, if(text == nil, do: "before", else: "parse"),
         "line #{inspect(meta[:line] || meta)}: #{inspect(msg)}#{inspect(token)}"
         |> String.slice(0, 200)}
    end
  rescue
    e -> {:error, "parse", Exception.message(e) |> String.slice(0, 200)}
  end

  defp collect({:__block__, _, exprs}, mod, acc),
    do: Enum.reduce(exprs, acc, &collect(&1, mod, &2))

  defp collect({:defmodule, _, [name_ast, [do: body]]}, mod, acc) do
    name = module_name(name_ast, mod)
    collect(body, name, acc)
  end

  defp collect({kind, _, [head | rest]}, mod, acc) when kind in @def_kinds do
    {call, guard} =
      case head do
        {:when, _, [c, g]} -> {c, g}
        c -> {c, nil}
      end

    case call do
      {name, _, args} when is_atom(name) ->
        args = if is_list(args), do: args, else: []
        key = "#{mod || "(top)"}.#{name}/#{length(args)}"

        clause = %{
          kind: kind,
          head: Macro.to_string(head),
          guard: guard && Macro.to_string(guard),
          defaults: defaults_of(args),
          body: rest |> strip_meta() |> :erlang.phash2()
        }

        %{acc | functions: Map.update(acc.functions, key, [clause], &[clause | &1])}

      _ ->
        acc
    end
  end

  defp collect({:@, _, [{name, _, [value]}]}, mod, acc)
       when is_atom(name) and name not in @doc_attrs do
    key = "#{mod || "(top)"} @#{name}"
    v = Macro.to_string(value)
    %{acc | attributes: Map.update(acc.attributes, key, v, &(&1 <> " ; " <> v))}
  end

  defp collect({:config, _, args}, mod, acc) when is_list(args) and length(args) in [2, 3] do
    {scope, kw} = Enum.split(args, -1)

    prefix = "config " <> Enum.map_join(scope, ", ", &Macro.to_string/1)

    case kw do
      [[_ | _] = list] ->
        if Keyword.keyword?(list) do
          Enum.reduce(list, acc, fn {k, v}, a ->
            %{a | config: Map.put(a.config, "#{prefix}, #{k}", Macro.to_string(v))}
          end)
        else
          %{acc | config: Map.put(acc.config, prefix, Macro.to_string(list))}
        end

      [v] ->
        %{acc | config: Map.put(acc.config, prefix, Macro.to_string(v))}
    end
  end

  defp collect({:test, _, [name | rest]}, _mod, acc) when is_binary(name) do
    body = %{asserts: count_asserts(rest), body: rest |> strip_meta() |> :erlang.phash2()}
    %{acc | tests: [name | acc.tests], test_bodies: [{name, body} | acc.test_bodies]}
  end

  defp collect({:describe, _, [_name, [do: body]]}, mod, acc), do: collect(body, mod, acc)

  defp collect({_, _, args}, mod, acc) when is_list(args), do: collect_children(args, mod, acc)
  defp collect(_other, _mod, acc), do: acc

  defp collect_children(args, mod, acc) do
    Enum.reduce(args, acc, fn
      [{:do, body} | more], a ->
        Enum.reduce(more, collect(body, mod, a), fn {_, b}, inner -> collect(b, mod, inner) end)

      _, a ->
        a
    end)
  end

  defp module_name({:__aliases__, _, parts}, parent) do
    name = Enum.map_join(parts, ".", &to_string/1)
    if parent, do: parent <> "." <> name, else: name
  end

  defp module_name(other, _parent), do: Macro.to_string(other)

  defp defaults_of(args) do
    for {:\\, _, [param, default]} <- args, do: {Macro.to_string(param), Macro.to_string(default)}
  end

  defp strip_meta(ast), do: Macro.prewalk(ast, fn n -> Macro.update_meta(n, fn _ -> [] end) end)

  defp compare_functions(before, after_fns) do
    keys = (Map.keys(before) ++ Map.keys(after_fns)) |> Enum.uniq() |> Enum.sort()

    Enum.reduce(keys, {[], [], []}, fn key, {heads, defaults, bodies} ->
      b = Map.get(before, key, [])
      a = Map.get(after_fns, key, [])
      before_heads = Enum.map(b, & &1.head)
      after_heads = Enum.map(a, & &1.head)
      kind = to_string((List.first(a) || List.first(b)).kind)

      heads =
        cond do
          b == [] ->
            [
              %{
                "fun" => key,
                "kind" => kind,
                "change" => "added",
                "before" => nil,
                "after" => Enum.join(after_heads, " | ")
              }
              | heads
            ]

          a == [] ->
            [
              %{
                "fun" => key,
                "kind" => kind,
                "change" => "removed",
                "before" => Enum.join(before_heads, " | "),
                "after" => nil
              }
              | heads
            ]

          before_heads != after_heads ->
            [
              %{
                "fun" => key,
                "kind" => kind,
                "change" => "head",
                "before" => Enum.join(before_heads -- after_heads, " | "),
                "after" => Enum.join(after_heads -- before_heads, " | ")
              }
              | heads
            ]

          true ->
            heads
        end

      defaults = defaults_diff(key, b, a) ++ defaults

      bodies =
        if b != [] and a != [] and Enum.map(b, & &1.body) != Enum.map(a, & &1.body),
          do: [key | bodies],
          else: bodies

      {heads, defaults, bodies}
    end)
    |> then(fn {h, d, b} -> {Enum.reverse(h), Enum.reverse(d), Enum.reverse(b)} end)
  end

  defp defaults_diff(_key, [], _), do: []
  defp defaults_diff(_key, _, []), do: []

  defp defaults_diff(key, b, a) do
    bd = b |> Enum.flat_map(& &1.defaults) |> Map.new()
    ad = a |> Enum.flat_map(& &1.defaults) |> Map.new()

    (Map.keys(bd) ++ Map.keys(ad))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn param ->
      case {Map.get(bd, param), Map.get(ad, param)} do
        {same, same} -> []
        {x, y} -> [%{"fun" => key, "param" => param, "before" => x, "after" => y}]
      end
    end)
  end

  defp compare_kv(before, after_map, label) do
    (Map.keys(before) ++ Map.keys(after_map))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn k ->
      case {Map.get(before, k), Map.get(after_map, k)} do
        {same, same} -> []
        {x, y} -> [%{label => k, "before" => x, "after" => y}]
      end
    end)
  end

  defp compare_tests(before, after_list, before_bodies, after_bodies) do
    %{
      "added" => after_list -- before,
      "removed" => before -- after_list,
      "rewritten" => rewritten_tests(before_bodies, after_bodies)
    }
  end

  defp rewritten_tests(before_bodies, after_bodies) do
    b = Enum.group_by(before_bodies, &elem(&1, 0), &elem(&1, 1))
    a = Enum.group_by(after_bodies, &elem(&1, 0), &elem(&1, 1))

    before_bodies
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.flat_map(fn name ->
      case {Map.get(b, name), Map.get(a, name)} do
        {_, nil} ->
          []

        {bs, as} ->
          if Enum.map(bs, & &1.body) == Enum.map(as, & &1.body) do
            []
          else
            [
              %{
                "test" => name,
                "asserts_before" => bs |> Enum.map(& &1.asserts) |> Enum.sum(),
                "asserts_after" => as |> Enum.map(& &1.asserts) |> Enum.sum()
              }
            ]
          end
      end
    end)
  end

  defp count_asserts(ast) do
    {_, n} =
      Macro.prewalk(ast, 0, fn
        {name, _, args} = node, n when is_atom(name) and is_list(args) ->
          s = Atom.to_string(name)

          {node,
           if(String.starts_with?(s, "assert") or String.starts_with?(s, "refute"),
             do: n + 1,
             else: n
           )}

        node, n ->
          {node, n}
      end)

    n
  end

  @spec test_changes(String.t() | nil, String.t() | nil) :: {:ok, map()} | :error
  def test_changes(before, after_text) do
    with {:ok, b} <- parse(before, "before"),
         {:ok, a} <- parse(after_text, "after") do
      {:ok, compare_tests(b.tests, a.tests, b.test_bodies, a.test_bodies)}
    else
      _ -> :error
    end
  end

  defp line_diff(before, after_text) do
    b = split_lines(before)
    a = split_lines(after_text)

    ops = List.myers_difference(b, a)

    {added, removed} =
      Enum.reduce(ops, {0, 0}, fn
        {:eq, _}, acc -> acc
        {:ins, l}, {ad, rm} -> {ad + length(l), rm}
        {:del, l}, {ad, rm} -> {ad, rm + length(l)}
      end)

    {added, removed, unified(ops, @context_lines)}
  end

  defp unified(ops, n) do
    {spans, _i, _j} =
      Enum.reduce(ops, {[], 0, 0}, fn
        {:eq, l}, {acc, i, j} -> {[{:eq, l, i, j} | acc], i + length(l), j + length(l)}
        {:del, l}, {acc, i, j} -> {[{:del, l, i, j} | acc], i + length(l), j}
        {:ins, l}, {acc, i, j} -> {[{:ins, l, i, j} | acc], i, j + length(l)}
      end)

    spans |> Enum.reverse() |> hunk_groups(n) |> Enum.flat_map(&hunk/1)
  end

  defp hunk_groups(spans, n) do
    last = length(spans) - 1

    {done, cur} =
      spans
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn
        {{:eq, l, i, j}, 0}, {done, []} ->
          k = max(length(l) - n, 0)
          {done, [{:eq, Enum.drop(l, k), i + k, j + k}]}

        {{:eq, l, i, j}, ^last}, {done, cur} ->
          {done, [{:eq, Enum.take(l, n), i, j} | cur]}

        {{:eq, l, i, j}, _}, {done, cur} when length(l) > 2 * n ->
          k = length(l) - n

          {[Enum.reverse([{:eq, Enum.take(l, n), i, j} | cur]) | done],
           [{:eq, Enum.drop(l, k), i + k, j + k}]}

        {span, _}, {done, cur} ->
          {done, [span | cur]}
      end)

    [Enum.reverse(cur) | done]
    |> Enum.reverse()
    |> Enum.filter(fn group -> Enum.any?(group, &(elem(&1, 0) != :eq)) end)
  end

  defp hunk([{_, _, i, j} | _] = spans) do
    count = fn tags ->
      spans |> Enum.filter(&(elem(&1, 0) in tags)) |> Enum.map(&length(elem(&1, 1))) |> Enum.sum()
    end

    [
      "@@ -#{hunk_range(i, count.([:eq, :del]))} +#{hunk_range(j, count.([:eq, :ins]))} @@"
      | Enum.flat_map(spans, fn
          {:eq, l, _, _} -> Enum.map(l, &("  " <> &1))
          {:del, l, _, _} -> Enum.map(l, &("- " <> &1))
          {:ins, l, _, _} -> Enum.map(l, &("+ " <> &1))
        end)
    ]
  end

  defp hunk_range(start, 1), do: "#{start + 1}"
  defp hunk_range(start, 0), do: "#{start},0"
  defp hunk_range(start, len), do: "#{start + 1},#{len}"

  defp split_lines(""), do: []

  defp split_lines(text) do
    case String.split(text, "\n") do
      [] -> []
      lines -> if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines
    end
  end

  @spec lines(map(), pos_integer()) :: [String.t()]
  def lines(digest, max \\ @line_limit)

  def lines(%{"files" => files}, max) do
    values = Enum.flat_map(files, &value_lines/1)
    losses = Enum.flat_map(files, &test_loss_lines/1)
    heads = Enum.flat_map(files, &head_lines/1)
    rest = Enum.flat_map(files, &summary_lines/1)
    all = Enum.map(values ++ losses ++ heads ++ rest, &clip(&1, @max_line_chars))

    if length(all) > max do
      Enum.take(all, max - 1) ++
        [
          "… #{length(all) - max + 1} more digest line(s) not shown here; the proposal record has the whole digest"
        ]
    else
      all
    end
  end

  def lines(_, _), do: []

  defp value_lines(%{"path" => p} = f) do
    Enum.map(f["defaults"] || [], fn d ->
      "#{p}: NEW DEFAULT in #{d["fun"]}, argument #{d["param"]}: #{show(d["before"])} → #{show(d["after"])}"
    end) ++
      Enum.map(f["attributes"] || [], fn d ->
        "#{p}: NEW VALUE for attribute #{d["attribute"]}: #{show(d["before"])} → #{show(d["after"])}"
      end) ++
      Enum.map(f["config"] || [], fn d ->
        "#{p}: NEW CONFIG VALUE #{d["key"]}: #{show(d["before"])} → #{show(d["after"])}"
      end)
  end

  defp test_loss_lines(%{"path" => p} = f) do
    removed =
      case get_in(f, ["tests", "removed"]) do
        [_ | _] = t -> ["#{p}: TESTS REMOVED: " <> Enum.map_join(t, "; ", &inspect/1)]
        _ -> []
      end

    fewer =
      case Enum.filter(
             get_in(f, ["tests", "rewritten"]) || [],
             &(&1["asserts_after"] < &1["asserts_before"])
           ) do
        [_ | _] = t ->
          [
            "#{p}: ASSERTIONS REMOVED from tests that were already there: " <>
              Enum.map_join(
                t,
                "; ",
                &"#{inspect(&1["test"])} (#{&1["asserts_before"]} → #{&1["asserts_after"]})"
              )
          ]

        _ ->
          []
      end

    removed ++ fewer
  end

  defp head_lines(%{"path" => p} = f) do
    Enum.map(f["heads"] || [], fn
      %{"change" => "added"} = h -> "#{p}: #{h["kind"]} ADDED #{h["fun"]}: #{h["after"]}"
      %{"change" => "removed"} = h -> "#{p}: #{h["kind"]} REMOVED #{h["fun"]}: #{h["before"]}"
      %{"before" => "", "after" => a} = h -> "#{p}: EXTRA HEAD for #{h["fun"]}: `#{a}`"
      %{"before" => b, "after" => ""} = h -> "#{p}: HEAD DROPPED from #{h["fun"]}: `#{b}`"
      h -> "#{p}: HEAD DIFFERS #{h["fun"]}: before `#{h["before"]}` after `#{h["after"]}`"
    end)
  end

  defp summary_lines(%{"path" => p} = f) do
    counts = "#{p}: #{f["kind"]}, +#{f["added"] || 0} −#{f["removed"] || 0} lines"

    bodies =
      case f["bodies"] do
        [_ | _] = b -> "; function bodies changed: #{Enum.join(b, ", ")}"
        [] -> "; no function body changed"
        _ -> ""
      end

    parsed =
      cond do
        f["error"] ->
          "; NOT DIGESTED: #{f["error"]}"

        f["parsed"] == false and f["parse_error"] ->
          "; not parsed (#{f["parse_error"]}): only lines compared"

        f["parsed"] == false ->
          "; not Elixir: only lines compared"

        true ->
          ""
      end

    tests =
      case get_in(f, ["tests", "added"]) do
        [_ | _] = t -> ["#{p}: tests added: " <> Enum.map_join(t, "; ", &inspect/1)]
        _ -> []
      end ++
        case Enum.filter(
               get_in(f, ["tests", "rewritten"]) || [],
               &(&1["asserts_after"] >= &1["asserts_before"])
             ) do
          [_ | _] = t ->
            [
              "#{p}: tests that were already there and now have another body: " <>
                Enum.map_join(
                  t,
                  "; ",
                  &"#{inspect(&1["test"])} (assertions #{&1["asserts_before"]} → #{&1["asserts_after"]})"
                )
            ]

          _ ->
            []
        end

    [counts <> bodies <> parsed | tests]
  end

  defp show(nil), do: "(none)"
  defp show(v), do: v

  @spec diff_text(map(), pos_integer()) :: String.t()
  def diff_text(digest, max_bytes \\ @max_diff_bytes)

  def diff_text(%{"files" => files}, max_bytes) do
    render = fn pick ->
      Enum.flat_map(files, fn f ->
        [
          "--- #{f["path"]}"
          | (f["hunks"] || []) |> pick.() |> Enum.map(&clip(&1, @max_line_chars))
        ]
      end)
    end

    whole = render.(& &1)
    size = whole |> Enum.map(&(byte_size(&1) + 1)) |> Enum.sum()
    all = if size > max_bytes, do: render.(&changed_only/1), else: whole

    {kept, _bytes} =
      Enum.reduce_while(all, {[], 0}, fn l, {acc, n} ->
        s = byte_size(l) + 1
        if n + s > max_bytes, do: {:halt, {acc, n}}, else: {:cont, {[l | acc], n + s}}
      end)

    kept = Enum.reverse(kept)
    left = length(all) - length(kept)
    text = Enum.join(kept, "\n")

    if left > 0,
      do:
        text <>
          "\n… #{left} more changed line(s) not shown here; the proposal record has them all",
      else: text
  end

  def diff_text(_, _), do: ""

  @spec with_context?(term()) :: boolean()
  def with_context?(text) when is_binary(text),
    do: String.starts_with?(text, "@@ ") or String.contains?(text, "\n@@ ")

  def with_context?(_), do: false

  defp changed_only(hunks),
    do: Enum.filter(hunks, &(String.starts_with?(&1, "+ ") or String.starts_with?(&1, "- ")))

  def without_hunks(%{"files" => files} = d),
    do: %{d | "files" => Enum.map(files, &Map.delete(&1, "hunks"))}

  def without_hunks(d), do: d

  defp clip(s, n) when byte_size(s) > n, do: String.slice(s, 0, n) <> "…[cut at #{n} chars]"
  defp clip(s, _n), do: s
end
