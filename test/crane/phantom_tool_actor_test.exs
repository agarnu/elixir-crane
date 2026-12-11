# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PhantomToolActorTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Discovery
  alias Crane.Discovery.Corpus
  alias Crane.ExpertiseDirectoryServer, as: EDS

  defmodule RealTool do
    @behaviour Crane.Tool
    def describe do
      %{
        name: "phantom_probe_tool",
        capabilities: ["phantom-probing"],
        description: "Exists only to prove the phantom guard discriminates.",
        params: []
      }
    end

    def execute(_), do: {:ok, :probed}
  end

  @id "phantom-probe-tool"
  @tool "phantom_probe_tool"

  setup do
    on_exit(fn -> :ets.delete(:crane_actor_directory, @id) end)
    :ok
  end

  defp register(module) do
    :ok =
      EDS.register(@id, %{
        type: "tool",
        agency_level: 0,
        module: module,
        capabilities: ["phantom-probing"]
      })
  end

  test "executable_module?/1 is the module's existence, nothing else" do
    assert EDS.executable_module?(RealTool)
    refute EDS.executable_module?(Crane.Tools.ThisModuleDoesNotExist)
    refute EDS.executable_module?(nil)
    refute EDS.executable_module?("Crane.Tools.Echo")
  end

  test "positive control: the same soul with a real module is a tool everywhere" do
    register(RealTool)

    assert @tool in EDS.list_tools()
    assert EDS.resolve_tool_module(@tool) == RealTool
    assert EDS.tool_registered?(@tool)
    refute Enum.any?(EDS.phantom_tools(), &(&1.id == @id))
    assert Enum.any?(Corpus.entries(), &(&1.name == @tool and &1.kind == :tool))
    assert {:confident, %{name: @tool}, :capability, _} = Discovery.resolve("phantom-probing")
  end

  test "a phantom is not listed, not resolvable, not discoverable — and is named as a phantom" do
    register(Crane.Tools.ThisModuleDoesNotExist)

    refute @tool in EDS.list_tools()
    assert EDS.resolve_tool_module(@tool) == nil
    refute EDS.tool_registered?(@tool)

    assert [%{id: @id, tool: @tool, module: Crane.Tools.ThisModuleDoesNotExist}] =
             Enum.filter(EDS.phantom_tools(), &(&1.id == @id))

    refute Enum.any?(Corpus.entries(), &(&1.id == @id))
    assert {:nothing, _} = Discovery.resolve("phantom-probing")
    assert Enum.any?(EDS.list_actors(), &(&1.id == @id))
  end

  test "the permission layer sees a phantom as an unknown tool, not an unclassified one" do
    register(Crane.Tools.ThisModuleDoesNotExist)
    assert Crane.Permissions.manifest_for(@tool) == :unknown_tool
    refute @tool in Crane.Permissions.registered_tools()
  end
end
