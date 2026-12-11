# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.CLITest do
  @moduledoc false
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Crane.Rescue.CLI

  defmodule FakeLog do
    def append(stream, type, payload) do
      if pid = Process.whereis(:rescue_cli_test),
        do: send(pid, {:recorded, stream, type, payload})

      :ok
    end
  end

  defmodule FakeRouted do
    def chat(_m, _o, _meta), do: {:ok, %{content: "fake advice text", route: :remote, model: "m"}}
  end

  defp put_app_env(key, value) do
    prev = Application.fetch_env(:crane, key)
    Application.put_env(:crane, key, value)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:crane, key, v)
        :error -> Application.delete_env(:crane, key)
      end
    end)
  end

  setup do
    Process.register(self(), :rescue_cli_test)
    put_app_env(Crane.Rescue, event_log: inspect(FakeLog), completion: inspect(FakeRouted))
    :ok
  end

  defp run_main(args) do
    parent = self()
    out = capture_io(fn -> send(parent, {:ret, CLI.main(args)}) end)
    assert_received {:ret, ret}
    {ret, out}
  end

  defp lines(out), do: String.split(out, "\n", trim: true)

  describe "parse/1" do
    test "defaults" do
      assert {:ok, %{out: nil, question: nil, payloads: :clipped, events: 60, window: 20_000}} =
               CLI.parse([])
    end

    test "values and bounds clamp" do
      assert {:ok, %{events: 500, window: 200_000}} =
               CLI.parse(["--events", "9999", "--window", "999999"])

      assert {:ok, %{events: 0, window: 100}} = CLI.parse(["--events", "-5", "--window", "1"])

      assert {:ok, %{events: 7, window: 300, payloads: :none, out: "/tmp/x", question: "why?"}} =
               CLI.parse([
                 "--events",
                 "7",
                 "--window",
                 "300",
                 "--payloads",
                 "none",
                 "--out",
                 "/tmp/x",
                 "--question",
                 "why?"
               ])
    end

    test "bad --payloads, unknown option, stray argument are errors" do
      assert {:error, msg} = CLI.parse(["--payloads", "everything"])
      assert msg =~ "--payloads"
      assert {:ok, %{payloads: :full}} = CLI.parse(["--payloads", "full"])
      assert {:error, _} = CLI.parse(["--nope"])
      assert {:error, msg} = CLI.parse(["stray"])
      assert msg =~ "stray"
      assert {:error, _} = CLI.parse(["--events", "many"])
    end
  end

  describe "framing" do
    test "help: :ok, begins with RESCUE_BEGIN, ends with RESCUE_STATUS=ok" do
      {ret, out} = run_main(["help"])
      assert ret == :ok
      assert hd(lines(out)) == "RESCUE_BEGIN"
      assert List.last(lines(out)) == "RESCUE_STATUS=ok"
      assert out =~ "crane-rescue check"
    end

    test "unknown command: :error and RESCUE_STATUS=error" do
      {ret, out} = run_main(["frobnicate"])
      assert ret == :error
      assert hd(lines(out)) == "RESCUE_BEGIN"
      assert List.last(lines(out)) == "RESCUE_STATUS=error"
      assert out =~ ~s(unknown command "frobnicate")
    end

    test "a bad option on a real command is :error, not a run" do
      {ret, out} = run_main(["dump", "--payloads", "lots"])
      assert ret == :error
      assert List.last(lines(out)) == "RESCUE_STATUS=error"
      refute out =~ "# Rescue dump"
      refute_received {:recorded, _, _, _}
    end

    test "main_b64/1 decodes newline-separated arguments, spaces kept" do
      encoded = Base.encode64("frobnicate this\n--x\n")
      parent = self()
      out = capture_io(fn -> send(parent, {:ret, CLI.main_b64(encoded)}) end)
      assert_received {:ret, :error}
      assert out =~ ~s(unknown command "frobnicate this")

      out2 = capture_io(fn -> send(parent, {:ret, CLI.main_b64(Base.encode64("help\n"))}) end)
      assert_received {:ret, :ok}
      assert List.last(lines(out2)) == "RESCUE_STATUS=ok"

      out3 = capture_io(fn -> send(parent, {:ret, CLI.main_b64("%%% not base64")}) end)
      assert_received {:ret, :ok}
      assert out3 =~ "crane-rescue check"
    end
  end

  describe "commands" do
    @tag timeout: 120_000
    test "check returns a status, prints Findings, records the run, and returns" do
      {ret, out} = run_main(["check"])
      assert ret in [:ok, :warn, :critical]
      assert hd(lines(out)) == "RESCUE_BEGIN"
      assert List.last(lines(out)) == "RESCUE_STATUS=#{ret}"
      assert out =~ "## Findings"
      assert out =~ "## Sections"
      refute out =~ "# Rescue dump"
      assert_received {:recorded, _stream, _type, %{command: "check", status: ^ret}}
    end

    @tag timeout: 120_000
    @tag :tmp_dir
    test "dump --out writes exactly the document it printed", %{tmp_dir: tmp} do
      path = Path.join(tmp, "dump.txt")
      {ret, out} = run_main(["dump", "--out", path, "--events", "5"])
      assert ret in [:ok, :warn, :critical]
      written = File.read!(path)
      assert String.starts_with?(written, "# Rescue dump")
      refute written =~ "{{redactions}}"
      assert out =~ written
      assert out =~ "rescue: written to #{path}"
      assert List.last(lines(out)) == "RESCUE_STATUS=#{ret}"
    end

    @tag timeout: 120_000
    test "ask appends the advisor's answer from the (fake) routed backend" do
      put_app_env(Crane.LocalBackends, [])
      {ret, out} = run_main(["ask", "--question", "what now?"])
      assert ret in [:ok, :warn, :critical]
      assert out =~ "## Advisor"
      assert out =~ "Backend: routed"
      assert out =~ "fake advice text"
      assert_received {:recorded, _, _, %{command: "ask", advisor: "routed" <> _}}
    end
  end
end
