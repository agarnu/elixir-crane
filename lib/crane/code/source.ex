# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.Source do
  @moduledoc """
  Provides read access to the crane source tree for files under lib/, config/, priv/, and
  test/, plus mix.exs and mix.lock. Paths are checked against these roots and against
  CodeProposal's allowed path rules before any file is listed or read. Files are read from the
  toolchain source directory when present on disk, and lib/ files fall back to the source
  embedded in the release.
  - in_scope?/1 reports whether a relative path falls under an allowed root and passes the
    CodeProposal path rule.
  - list/1 returns the sorted, source-relative paths of files under an in-scope directory, or
    :error.
  - text/1 returns {:ok, text, origin} for an in-scope file, where origin is "toolchain
    baseline" or "embedded release source", or :error.
  - src_root/0 gives the base directory that relative paths are resolved against.
  """

  alias Crane.Governance.CodeProposal

  @roots ~w(lib/ config/ priv/ test/)
  @files ~w(mix.exs mix.lock)
  @top ~w(lib config priv test)

  @spec in_scope?(String.t()) :: boolean()
  def in_scope?(rel) when is_binary(rel) do
    (rel in @files or rel in @top or Enum.any?(@roots, &String.starts_with?(rel, &1))) and
      (rel in @top or CodeProposal.allowed_path?(rel))
  end

  def in_scope?(_), do: false

  def src_root, do: Path.join(Crane.Code.Builder.toolchain_root(), "src")

  def list(rel) do
    dir = Path.join(src_root(), rel)

    if in_scope?(rel) and File.dir?(dir) do
      {:ok,
       Path.wildcard(Path.join(dir, "**/*"))
       |> Enum.reject(&File.dir?/1)
       |> Enum.map(&Path.relative_to(&1, src_root()))
       |> Enum.sort()}
    else
      :error
    end
  end

  def text(rel) do
    on_disk = Path.join(src_root(), rel)

    cond do
      not in_scope?(rel) ->
        :error

      File.regular?(on_disk) ->
        case File.read(on_disk) do
          {:ok, t} -> {:ok, t, "toolchain baseline"}
          _ -> :error
        end

      String.starts_with?(rel, "lib/") ->
        case Crane.SourceIndex.file(rel) do
          {:ok, %{text: t}} -> {:ok, t, "embedded release source"}
          _ -> :error
        end

      true ->
        :error
    end
  end
end
