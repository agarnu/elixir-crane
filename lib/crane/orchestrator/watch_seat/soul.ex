# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.WatchSeat.Soul do
  @moduledoc """
  Loads the soul document for the orchestrator-watch actor. It resolves the document path,
  preferring a live copy under the expertise directory server's actors root and falling back
  to the copy bundled in the application's priv directory. It reads the file, strips optional
  markdown front matter, and returns the trimmed body with the path and a 12-character SHA-256
  prefix of the raw content. Documents whose body is 200 bytes or fewer are rejected.
  - id/0 returns the actor identifier 'orchestrator-watch'
  - path/0 uses the live file if it exists, otherwise the baked path
  - read/1 returns {:ok, map} with body, path and sha, or an error tuple
  - body/1 removes front matter and trims surrounding whitespace
  """

  @id "orchestrator-watch"

  def id, do: @id

  @spec path() :: String.t()
  def path do
    live =
      try do
        Path.join([Crane.ExpertiseDirectoryServer.actors_root(), @id, "soul.md"])
      rescue
        _ -> nil
      end

    if live && File.exists?(live), do: live, else: baked_path()
  end

  @doc false
  def baked_path, do: Path.join(:code.priv_dir(:crane), "actors/#{@id}/soul.md")

  @spec read(String.t() | nil) :: {:ok, map()} | {:error, term()}
  def read(path \\ nil) do
    path = path || path()

    with {:ok, content} <- File.read(path),
         body when byte_size(body) > 200 <- body(content) do
      {:ok,
       %{
         body: body,
         path: path,
         sha: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower) |> binary_part(0, 12)
       }}
    else
      {:error, reason} -> {:error, {:unreadable, path, reason}}
      _ -> {:error, {:no_body, path}}
    end
  end

  @spec body(String.t()) :: String.t()
  def body(content) do
    case Regex.run(~r/\A---\s*\n.*?\n---\s*\n(.*)\z/s, content, capture: :all_but_first) do
      [rest] -> String.trim(rest)
      _ -> String.trim(content)
    end
  end
end
