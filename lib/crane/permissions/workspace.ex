# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions.Workspace do
  @moduledoc """
  Defines the filesystem write boundary used by the permission gate. It determines which
  absolute directory roots are writable, canonicalizes paths by expanding them and resolving
  symbolic links, and checks whether a path falls under one of those roots. It also provides a
  helper that creates a new file only inside the workspace and refuses to overwrite an
  existing one.
  - roots/0 returns the normalized writable roots from the :write_workspace application
    setting, falling back to the defaults when the setting is invalid.
  - default_roots/0 returns the built-in roots.
  - within?/2 reports whether a path resolves under any root.
  - canonical/1 expands a path and resolves symbolic links component by component.
  - write_new/2 creates parent directories and writes a new file exclusively, only inside the
    workspace.
  """

  @default_roots ["/data/artifact-features", "/tmp"]

  @spec roots() :: [String.t()]
  def roots do
    case Application.get_env(:crane, :write_workspace, @default_roots) do
      roots when is_list(roots) ->
        roots
        |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "/")))
        |> Enum.map(&normalize_root/1)
        |> Enum.reject(&(&1 == "/"))
        |> Enum.uniq()

      _ ->
        Enum.map(@default_roots, &normalize_root/1)
    end
  end

  @spec default_roots() :: [String.t()]
  def default_roots, do: @default_roots

  @spec within?(String.t(), [String.t()] | nil) :: boolean()
  def within?(path, roots \\ nil)

  def within?(path, roots) when is_binary(path) do
    roots = roots || roots()
    canonical = canonical(path)
    Enum.any?(roots, &under?(canonical, normalize_root(&1)))
  end

  def within?(_, _), do: false

  @spec canonical(String.t()) :: String.t()
  def canonical(path) when is_binary(path) do
    expanded = Path.expand(path, "/")
    resolve_links(expanded, 0)
  end

  @spec write_new(String.t(), binary()) :: {:ok, String.t()} | {:error, term()}
  def write_new(path, bytes) when is_binary(path) do
    with true <- within?(path) || {:error, :outside_write_workspace},
         :ok <- File.mkdir_p(Path.dirname(path)),
         true <- within?(path) || {:error, :outside_write_workspace},
         :ok <- File.write(path, bytes, [:exclusive]) do
      {:ok, path}
    end
  end

  defp resolve_links(path, hops) when hops > 40, do: path

  defp resolve_links(path, hops) do
    parts = Path.split(path)

    {resolved, _} =
      Enum.reduce(parts, {"/", false}, fn
        "/", acc ->
          acc

        part, {acc, true} ->
          {Path.join(acc, part), true}

        part, {acc, false} ->
          candidate = Path.join(acc, part)

          case File.read_link(candidate) do
            {:ok, target} ->
              absolute = Path.expand(target, acc)
              {resolve_links(absolute, hops + 1), false}

            {:error, :enoent} ->
              {candidate, true}

            {:error, _} ->
              {candidate, false}
          end
      end)

    resolved
  end

  defp under?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp normalize_root(root) when is_binary(root) do
    case root |> Path.expand("/") |> String.trim_trailing("/") do
      "" -> "/"
      r -> r
    end
  end
end
