# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SoulRoleLineCorpusTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.ExpertiseDirectoryServer, as: EDS

  defp declared_role(content) do
    with [fm] <- Regex.run(~r/\A---\n(.*?)\n---/ms, content, capture: :all_but_first),
         [line] <- Regex.run(~r/^role:[ \t]*(.*)$/m, fm, capture: :all_but_first) do
      line
    else
      _ -> nil
    end
  end

  defp opens_with_quote?(line), do: String.starts_with?(line, ["\"", "'"])

  defp corpus do
    Application.app_dir(:crane, "priv/actors")
    |> Path.join("*/soul.md")
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case path |> File.read!() |> declared_role() do
        nil -> []
        line -> [{Path.basename(Path.dirname(path)), path, line}]
      end
    end)
  end

  test "the corpus declares role lines at all (a glob over nothing passes everything below)" do
    assert length(corpus()) >= 19
  end

  test "no role line opens with a quote character" do
    assert for({id, _, line} <- corpus(), opens_with_quote?(line), do: id) == []
  end

  test "every role line comes back through the real parser exactly as written, on one line" do
    bent =
      for {id, path, line} <- corpus(),
          {:ok, parsed} = EDS.read_soul_file(path),
          parsed[:role] != line or line == "" or String.contains?(line, "\n"),
          do: {id, line, parsed[:role]}

    assert bent == []
  end

  test "control: a leading quote IS bent by the parser and IS caught by the check" do
    path =
      Path.join(System.tmp_dir!(), "role-line-control-#{System.unique_integer([:positive])}.md")

    on_exit(fn -> File.rm(path) end)
    line = ~s("quoted" start, then more)
    File.write!(path, "---\nid: control\nrole: #{line}\n---\n\nBody.\n")

    assert declared_role(File.read!(path)) == line
    assert opens_with_quote?(line)
    assert {:ok, parsed} = EDS.read_soul_file(path)
    refute parsed[:role] == line
  end
end
