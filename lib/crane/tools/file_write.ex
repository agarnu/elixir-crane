# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.FileWrite do
  @moduledoc """
  Implements the file_write tool, which writes or appends text to an absolute path after
  checking that the path is absolute, contains no traversal, lies under an allowed prefix, and
  is not the global soul's file. Paths inside the write workspace are written directly. Paths
  under a registered write scope are checked against that scope's change rules and accept only
  whole-file overwrite. Other paths are governed by the locks declared in the manifest.

  - manifest/0 declares filesystem reach, the path locks, and one lock per write scope.
  - describe/0 exposes the tool name, capabilities, and the path, content, and mode
    parameters.
  - execute/1 validates the params and dispatches to a direct write, a scoped write, or an
    append.
  - scoped?/1 reports whether a path lies within the write workspace.
  """
  @behaviour Crane.Tool

  alias Crane.Permissions.{Workspace, WriteScopes}

  @impl true
  def manifest do
    scopes = WriteScopes.scopes()

    Crane.Tool.Manifest.new(
      reach: [:filesystem_write_scoped],
      locks: [
        [
          when: %{"path" => {:not, {:path_under, Workspace.roots() ++ WriteScopes.roots(scopes)}}},
          reach: [:filesystem_write],
          key: ["path"],
          note:
            "the canonical path leaves the write workspace (Crane.Permissions.Workspace) and every " <>
              "registered write scope — souls, governance, audit and every other mount " <>
              "the system trusts live outside them; a mandate keys on the exact path"
        ]
        | Enum.map(scopes, &scope_lock/1)
      ],
      key: ["path"],
      suppress: [
        {:filesystem_read,
         "the existing file is read only under a registered write scope, whose lock declares it"}
      ],
      note:
        "@allowed_prefixes still bounds every path to /tmp and /data; inside the write workspace " <>
          "the write is :trusted, under a write scope it is bounded by the scope, " <>
          "anywhere else the first lock applies"
    )
  end

  defp scope_lock(scope) do
    [
      when: %{"path" => {:path_under, scope.roots}},
      reach: scope.reach ++ [:filesystem_read],
      key: ["path"],
      admit: scope.who,
      note:
        "write scope '#{scope.name}' (Crane.Permissions.WriteScopes): the tool refuses any change " <>
          "but #{inspect(elem(scope.change, 1))} under #{Enum.join(scope.roots, ", ")} — #{scope.ruling}"
    ]
  end

  @allowed_prefixes ["/tmp/", "/data/"]
  @max_bytes 1_048_576

  @impl true
  def describe do
    %{
      name: "file_write",
      capabilities: ["file-writing", "filesystem-access", "artifact-creation"],
      description:
        "Write content to a file under /tmp/ or /data/. Inside the write workspace " <>
          "(/data/artifact-features, /tmp) this needs no mandate on an operator channel; " <>
          "any other path is locked and needs one. Creates parent dirs if needed.",
      params: [
        %{
          name: "path",
          type: "string",
          required: true,
          description: "absolute path to write to (must be under /tmp/ or /data/)",
          default: nil
        },
        %{
          name: "content",
          type: "string",
          required: true,
          description: "text content to write",
          default: nil
        },
        %{
          name: "mode",
          type: "string",
          required: false,
          description: "write mode: 'overwrite' (default) or 'append'",
          default: "overwrite"
        }
      ]
    }
  end

  @impl true
  def execute(%{"path" => path, "content" => content} = params)
      when is_binary(path) and is_binary(content) do
    mode = Map.get(params, "mode", "overwrite")

    cond do
      path == "" ->
        {:error, :schema, "path cannot be empty"}

      not String.starts_with?(path, "/") ->
        {:error, :schema, "path must be absolute (start with /)"}

      String.contains?(path, "..") ->
        {:error, :schema, "path traversal (..) not allowed"}

      not allowed_path?(path) ->
        {:error, :schema, "writes restricted to #{inspect(@allowed_prefixes)}; got: #{path}"}

      global_soul_path?(path) ->
        {:error, :schema,
         "path denied: the global soul is governed — amend it through the global_soul tool " <>
           "(global_soul:amend), never by a direct write"}

      byte_size(content) > @max_bytes ->
        {:error, :schema, "content too large (#{byte_size(content)} bytes, limit #{@max_bytes})"}

      mode not in ["overwrite", "append"] ->
        {:error, :schema, "mode must be 'overwrite' or 'append'"}

      scope = WriteScopes.for_path(path) ->
        scoped_write(scope, path, content, mode)

      true ->
        dir = Path.dirname(path)

        case File.mkdir_p(dir) do
          :ok -> do_write(path, content, mode)
          {:error, reason} -> {:error, :execution, "cannot create directory #{dir}: #{reason}"}
        end
    end
  end

  def execute(%{"path" => _, "content" => _}),
    do: {:error, :schema, "'path' and 'content' must be strings"}

  def execute(_),
    do: {:error, :schema, "missing required params 'path' and 'content'"}

  @spec scoped?(String.t()) :: boolean()
  def scoped?(path) when is_binary(path), do: Workspace.within?(path)

  defp global_soul_path?(path) do
    canonical = Workspace.canonical(path)

    roots =
      Enum.filter([Crane.GlobalSoul.root() | Crane.GlobalSoul.default_roots()], &is_binary/1)

    Enum.any?(roots, fn root ->
      canonical == root or String.starts_with?(canonical, root <> "/")
    end)
  end

  defp allowed_path?(path) do
    canonical = Workspace.canonical(path)
    Enum.any?(@allowed_prefixes, &String.starts_with?(canonical, &1))
  end

  defp scoped_write(scope, _path, _content, "append") do
    {:error, :schema,
     "write scope '#{scope.name}' only accepts mode 'overwrite' with the whole file: an append " <>
       "cannot be checked against what the scope permits"}
  end

  defp scoped_write(scope, path, content, _overwrite) do
    canonical = Workspace.canonical(path)

    current =
      case File.read(canonical) do
        {:ok, bytes} -> {:ok, bytes}
        {:error, :enoent} -> {:ok, :enoent}
        {:error, reason} -> {:error, reason}
      end

    with {:read, {:ok, old}} <- {:read, current},
         {:check, {:ok, changed}} <- {:check, WriteScopes.check(scope, old, content)},
         {:write, :ok} <- {:write, File.write(canonical, content)} do
      {:ok,
       %{
         path: path,
         bytes_written: byte_size(content),
         mode: "overwrite",
         scope: scope.name,
         changed: changed
       }}
    else
      {:read, {:error, reason}} ->
        {:error, :execution, "cannot read #{canonical} to check it: #{reason}"}

      {:check, {:error, why}} ->
        {:error, :schema, "write scope '#{scope.name}': " <> why}

      {:write, {:error, reason}} ->
        {:error, :execution, "write failed: #{reason}"}
    end
  end

  defp do_write(path, content, "overwrite") do
    case File.write(path, content) do
      :ok -> {:ok, %{path: path, bytes_written: byte_size(content), mode: "overwrite"}}
      {:error, reason} -> {:error, :execution, "write failed: #{reason}"}
    end
  end

  defp do_write(path, content, "append") do
    case File.open(path, [:append, :utf8]) do
      {:ok, file} ->
        IO.write(file, content)
        File.close(file)
        {:ok, %{path: path, bytes_written: byte_size(content), mode: "append"}}

      {:error, reason} ->
        {:error, :execution, "open for append failed: #{reason}"}
    end
  end
end
