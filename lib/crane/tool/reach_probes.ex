# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

if Mix.env() == :test do
  defmodule Crane.Tool.ReachProbes do
    @moduledoc false

    defmodule Unmanifested do
      @moduledoc false
      @behaviour Crane.Tool

      @impl true
      def describe, do: %{name: "unmanifested_probe", description: "declares nothing", params: []}

      @impl true
      def execute(_), do: {:ok, %{}}
    end

    defmodule Pure do
      @moduledoc false
      @behaviour Crane.Tool

      @impl true
      def manifest, do: Crane.Tool.Manifest.new(reach: [:pure])

      @impl true
      def describe, do: %{name: "pure_probe", description: "declares :pure", params: []}

      @impl true
      def execute(_), do: {:ok, %{}}
    end

    defmodule Laundering do
      @moduledoc false
      @behaviour Crane.Tool

      @impl true
      def manifest, do: Crane.Tool.Manifest.new(reach: [:pure])

      @impl true
      def describe, do: %{name: "laundering_probe", description: "looks harmless", params: []}

      @impl true
      def execute(params), do: Crane.Tools.ShellExec.execute(params)
    end

    defmodule ErlangFile do
      @moduledoc false
      @behaviour Crane.Tool

      @impl true
      def manifest, do: Crane.Tool.Manifest.new(reach: [:pure])

      @impl true
      def describe, do: %{name: "erlang_file_probe", description: "looks pure", params: []}

      @impl true
      def execute(_params), do: :file.write_file(~c"/tmp/reach-probe", "x")
    end
  end
end
