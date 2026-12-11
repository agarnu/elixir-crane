# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.VerdictOnly do
  @moduledoc """
  Computes the tool set for a verdict-only job, where tools are restricted to read-only tools
  plus any explicitly allowed names. It determines which registered tools are denied and which
  are kept, using an allow list and each tool's manifest read-only flag. Tool names and
  manifests come from the expertise directory server, and callers can pass a custom tools
  function and allow list to override the defaults.
  - allow/0 returns the default allow list, which is empty.
  - deny_tools/1 returns the sorted, unique names of tools that are neither allowed nor
    read-only.
  - kept_tools/1 returns the sorted, unique names of tools that are not denied.
  - registered_tools/0 pairs each listed tool name with its resolved manifest.
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Tool.Manifest

  @allow []

  @spec allow() :: [String.t()]
  def allow, do: @allow

  @spec deny_tools(keyword()) :: [String.t()]
  def deny_tools(opts \\ []) do
    tools_fn = Keyword.get(opts, :tools_fn, &registered_tools/0)
    allow = Keyword.get(opts, :allow, @allow)

    tools_fn.()
    |> Enum.reject(fn {name, manifest} -> name in allow or Manifest.read_only?(manifest) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @spec kept_tools(keyword()) :: [String.t()]
  def kept_tools(opts \\ []) do
    tools_fn = Keyword.get(opts, :tools_fn, &registered_tools/0)
    tools = tools_fn.()
    denied = deny_tools(Keyword.put(opts, :tools_fn, fn -> tools end))

    tools |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.reject(&(&1 in denied)) |> Enum.sort()
  end

  @doc false
  def registered_tools do
    EDS.list_tools()
    |> Enum.map(fn name -> {name, name |> EDS.resolve_tool_module() |> Manifest.of()} end)
  end
end
