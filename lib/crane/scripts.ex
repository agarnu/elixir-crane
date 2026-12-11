# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Scripts do
  @moduledoc """
  Manages the registry of published scripts that actors can run. Each script is stored in a
  per-owner directory and tracked in that owner's manifest, which records its name, runtime,
  SHA-256 digest, and admission details. Publishing checks the name and owner, reads a draft
  from inside the workspace under a size limit, resolves the runtime from the file extension
  or an explicit value, and requires admission through the permission gate before writing the
  file exclusively. Each publish is appended to the event log, and a stored file can be
  checked against its recorded hash.
  - list/0 and list/1 return manifest entries
  - fetch/2 and resolve/2 look up a script by owner and name, reporting ambiguity across
    owners
  - publish/4 admits, writes, and records a new script
  - intact?/1 compares the stored file with its recorded digest
  """

  require Logger
  alias Crane.Mandate.Gate
  alias Crane.Permissions.{ChannelPolicy, Workspace}

  @action "script_publish"
  @name_format ~r/^[a-z][a-z0-9_-]{1,62}$/
  @max_bytes 256 * 1024

  @type entry :: %{
          name: String.t(),
          owner: String.t(),
          runtime: String.t(),
          sha256: String.t(),
          path: String.t(),
          description: String.t() | nil,
          published_at: String.t(),
          admitted_by: String.t()
        }

  @spec root() :: String.t()
  def root, do: Application.get_env(:crane, :scripts_root, "/data/governance/scripts")

  @spec drafts_dir(String.t()) :: String.t()
  def drafts_dir(owner) do
    [first | _] = Workspace.roots()
    Path.join([first, "script-drafts", owner])
  end

  @spec action() :: String.t()
  def action, do: @action

  @spec valid_name?(term()) :: boolean()
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name_format, name)

  @spec list() :: [entry()]
  def list do
    case File.ls(root()) do
      {:ok, owners} -> owners |> Enum.sort() |> Enum.flat_map(&list(&1))
      _ -> []
    end
  end

  @spec list(String.t()) :: [entry()]
  def list(owner) when is_binary(owner) do
    if valid_owner?(owner),
      do: owner |> manifest() |> Map.values() |> Enum.sort_by(& &1.name),
      else: []
  end

  @spec fetch(String.t(), String.t()) :: {:ok, entry()} | {:error, :not_found}
  def fetch(owner, name) when is_binary(owner) and is_binary(name) do
    if valid_owner?(owner) and valid_name?(name) do
      case Map.fetch(manifest(owner), name) do
        {:ok, e} -> {:ok, e}
        :error -> {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  @doc false
  def valid_owner?(owner),
    do: is_binary(owner) and Regex.match?(~r/^[a-z0-9][a-z0-9_-]{0,62}$/, owner)

  @spec resolve(String.t(), String.t() | nil) ::
          {:ok, entry()} | {:error, :not_found} | {:error, :ambiguous, [String.t()]}
  def resolve(name, caller) when is_binary(name) do
    case (is_binary(caller) && fetch(caller, name)) || :none do
      {:ok, e} ->
        {:ok, e}

      _ ->
        case Enum.filter(list(), &(&1.name == name)) do
          [e] -> {:ok, e}
          [] -> {:error, :not_found}
          many -> {:error, :ambiguous, Enum.map(many, & &1.owner)}
        end
    end
  end

  @spec intact?(entry()) :: boolean()
  def intact?(%{path: path, sha256: sha}) do
    case File.read(path) do
      {:ok, bytes} -> sha256(bytes) == sha
      _ -> false
    end
  end

  @spec publish(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, entry()} | {:error, term()}
  def publish(owner, name, draft_path, opts \\ []) do
    channel = Keyword.get(opts, :channel)

    with :ok <- check_name(name),
         :ok <- check_owner(owner),
         {:ok, bytes} <- read_draft(draft_path),
         {:ok, runtime} <- resolve_runtime(draft_path, Keyword.get(opts, :runtime)),
         sha = sha256(bytes),
         :ok <- check_unpublished(owner, name),
         {:ok, admission} <- admit(owner, name, sha, channel),
         {:ok, path} <- write_published(owner, name, runtime, bytes) do
      entry = %{
        name: name,
        owner: owner,
        runtime: runtime,
        sha256: sha,
        path: path,
        description: Keyword.get(opts, :description),
        published_at: DateTime.utc_now() |> DateTime.to_iso8601(),
        admitted_by: admission_label(admission)
      }

      entry =
        Enum.reduce([:capabilities, :examples], entry, fn k, acc ->
          case Keyword.get(opts, k) do
            [_ | _] = l -> Map.put(acc, k, Enum.map(l, &to_string/1))
            _ -> acc
          end
        end)

      :ok = put_manifest(owner, name, entry)

      Crane.EventLog.append("governance", "script_published", %{
        owner: owner,
        name: name,
        runtime: runtime,
        sha256: sha,
        bytes: byte_size(bytes),
        admitted_by: entry.admitted_by,
        channel: channel
      })

      Logger.info(
        "[scripts] #{owner}/#{name} published (#{runtime}, #{sha}) via #{entry.admitted_by}"
      )

      {:ok, entry}
    end
  end

  defp check_name(name), do: if(valid_name?(name), do: :ok, else: {:error, {:bad_name, name}})

  defp check_owner(owner),
    do: if(valid_owner?(owner), do: :ok, else: {:error, {:bad_owner, owner}})

  defp read_draft(path) when is_binary(path) do
    cond do
      not String.starts_with?(path, "/") ->
        {:error, {:draft_not_absolute, path}}

      not Workspace.within?(path) ->
        {:error, {:draft_outside_workspace, path}}

      true ->
        case File.stat(path) do
          {:ok, %{type: :regular, size: size}} when size > @max_bytes ->
            {:error, {:draft_too_large, size, @max_bytes}}

          {:ok, %{type: :regular}} ->
            File.read(path)
            |> case do
              {:ok, bytes} -> {:ok, bytes}
              {:error, r} -> {:error, {:draft_unreadable, r}}
            end

          {:ok, %{type: t}} ->
            {:error, {:draft_not_regular, t}}

          {:error, r} ->
            {:error, {:draft_unreadable, r}}
        end
    end
  end

  defp read_draft(other), do: {:error, {:draft_not_absolute, other}}

  defp resolve_runtime(path, nil) do
    case Crane.ScriptRunner.runtime_for_extension(Path.extname(path)) do
      nil -> {:error, {:unknown_runtime_for_extension, Path.extname(path)}}
      rt -> {:ok, rt}
    end
  end

  defp resolve_runtime(_path, runtime) when is_binary(runtime) do
    if Map.has_key?(Crane.ScriptRunner.runtimes(), runtime),
      do: {:ok, runtime},
      else: {:error, {:unknown_runtime, runtime}}
  end

  defp check_unpublished(owner, name) do
    case fetch(owner, name) do
      {:ok, _} -> {:error, {:already_published, owner, name}}
      _ -> :ok
    end
  end

  defp admit(owner, name, sha, channel) do
    instance = %{"name" => name, "sha256" => sha}
    internal? = channel in ChannelPolicy.internal_channels()

    case Gate.require(@action, instance, owner, record: false, channel: channel) do
      {:ok, {:authority, _}} when not internal? ->
        {:error, {:authority_not_on_channel, channel}}

      {:ok, _} ->
        Gate.require(@action, instance, owner,
          channel: channel,
          context: %{script: "#{owner}/#{name}"}
        )

      {:error, reason} ->
        {:error, {:not_admitted, reason, instance}}
    end
  end

  defp write_published(owner, name, runtime, bytes) do
    ext = Crane.ScriptRunner.runtimes()[runtime].extensions |> List.first()
    dir = Path.join(root(), owner)
    path = Path.join(dir, "#{name}.#{ext}")

    with :ok <- File.mkdir_p(dir),
         {:ok, io} <- File.open(path, [:write, :exclusive, :binary]) do
      IO.binwrite(io, bytes)
      File.close(io)
      {:ok, path}
    else
      {:error, r} ->
        if File.exists?(path),
          do: {:error, {:already_published, owner, name}},
          else: {:error, {:write_failed, r}}
    end
  end

  defp manifest_path(owner), do: Path.join([root(), owner, "manifest.json"])

  defp manifest(owner) do
    case File.read(manifest_path(owner)) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{} = m} -> Map.new(m, fn {k, v} -> {k, atomize(v)} end)
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  defp put_manifest(owner, name, entry) do
    m = manifest(owner) |> Map.put(name, entry)
    File.mkdir_p!(Path.join(root(), owner))
    File.write!(manifest_path(owner), Jason.encode!(m, pretty: true))
    :ok
  end

  defp atomize(%{} = v) do
    Map.new(v, fn
      {k, val} when is_binary(k) -> {String.to_atom(k), val}
      {k, val} -> {k, val}
    end)
  end

  defp admission_label({:mandate, m}), do: "mandate:" <> to_string(Map.get(m, :id, "?"))
  defp admission_label({:privilege, p}), do: "privilege:" <> to_string(Map.get(p, :id, "?"))
  defp admission_label({:authority, _}), do: "authority"
  defp admission_label(other), do: inspect(other)

  @doc false
  def sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
