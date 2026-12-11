# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.WrapperTest do
  @moduledoc false
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @script Path.expand("rel/overlays/bin/crane-rescue", File.cwd!())

  @fake """
  #!/bin/sh
  D="$(cd "$(dirname "$0")" && pwd)"
  echo "$1 console=${CRANE_RESCUE_CONSOLE:-unset}" >> "$D/calls.log"
  printf '%s' "$2" | sed -n 's/^Crane\\.Rescue\\.CLI\\.main_b64("\\(.*\\)")$/\\1/p' | base64 -d > "$D/args.$1.txt" 2>/dev/null
  case "$1" in
    rpc) [ -f "$D/rpc.out" ] && cat "$D/rpc.out" ;;
    eval) [ -f "$D/eval.out" ] && cat "$D/eval.out" ;;
  esac
  exit 0
  """

  setup %{tmp_dir: tmp} do
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    File.cp!(@script, Path.join(bin, "crane-rescue"))
    File.chmod!(Path.join(bin, "crane-rescue"), 0o755)
    File.write!(Path.join(bin, "crane"), @fake)
    File.chmod!(Path.join(bin, "crane"), 0o755)
    %{bin: bin}
  end

  defp out(status, body \\ "report line one"),
    do: "RESCUE_BEGIN\n#{body}\nRESCUE_STATUS=#{status}\n"

  defp run(bin, args, env \\ []) do
    env = [
      {"CRANE_RESCUE_CONSOLE", nil},
      {"CRANE_RESCUE_OFFLINE", nil},
      {"TMPDIR", Path.dirname(bin)} | env
    ]

    System.cmd("sh", [Path.join(bin, "crane-rescue") | args], env: env, stderr_to_stdout: true)
  end

  defp calls(bin) do
    case File.read(Path.join(bin, "calls.log")) do
      {:ok, t} -> String.split(t, "\n", trim: true)
      _ -> []
    end
  end

  test "(a) rpc path ok: exit 0, markers stripped, eval never run", %{bin: bin} do
    File.write!(Path.join(bin, "rpc.out"), out("ok"))
    File.write!(Path.join(bin, "eval.out"), out("critical", "EVAL RAN"))

    {stdout, code} = run(bin, ["check"])
    assert code == 0
    assert stdout =~ "report line one"
    refute stdout =~ "RESCUE_BEGIN"
    refute stdout =~ "RESCUE_STATUS="
    refute stdout =~ "EVAL RAN"
    assert calls(bin) == ["rpc console=unset"]
  end

  test "(b) rpc prints nothing: eval runs with CRANE_RESCUE_CONSOLE=failed; warn -> exit 1", %{
    bin: bin
  } do
    File.write!(Path.join(bin, "eval.out"), out("warn"))
    {stdout, code} = run(bin, ["check"])
    assert code == 1
    assert stdout =~ "report line one"
    assert calls(bin) == ["rpc console=unset", "eval console=failed"]
  end

  test "(c) CRANE_RESCUE_OFFLINE=1: rpc is never invoked and the console is not marked failed", %{
    bin: bin
  } do
    File.write!(Path.join(bin, "rpc.out"), out("critical"))
    File.write!(Path.join(bin, "eval.out"), out("ok"))
    {_stdout, code} = run(bin, ["check"], [{"CRANE_RESCUE_OFFLINE", "1"}])
    assert code == 0
    assert calls(bin) == ["eval console=unset"]
  end

  test "(d) critical -> exit 2", %{bin: bin} do
    File.write!(Path.join(bin, "rpc.out"), out("critical", "the dump body"))
    {stdout, code} = run(bin, ["dump"])
    assert code == 2
    assert stdout == "the dump body\n"
  end

  test "the exit code follows the LAST status line", %{bin: bin} do
    File.write!(
      Path.join(bin, "rpc.out"),
      "RESCUE_BEGIN\nbody\nRESCUE_STATUS=ok\nlog: later\nRESCUE_STATUS=critical\n"
    )

    assert {_, 2} = run(bin, ["dump"])
  end

  test "log chatter before and after the markers is not printed; only the body is", %{bin: bin} do
    File.write!(
      Path.join(bin, "rpc.out"),
      "12:00:01 [info] node chatter\nRESCUE_BEGIN\nline A\nline B\nRESCUE_STATUS=warn\n12:00:02 [info] more chatter\n"
    )

    {stdout, code} = run(bin, ["check"])
    assert code == 1
    assert stdout == "line A\nline B\n"
  end

  test "(e) neither path prints the begin marker: exit 3 with the raw output on stderr", %{
    bin: bin
  } do
    File.write!(
      Path.join(bin, "eval.out"),
      "** (UndefinedFunctionError) boom\nRESCUE_STATUS=ok\n"
    )

    {stdout, code} = run(bin, ["check"])
    assert code == 3
    assert stdout =~ "could not run"
    assert stdout =~ "UndefinedFunctionError"
    assert calls(bin) == ["rpc console=unset", "eval console=failed"]
  end

  test "an unknown status line (error) or none at all after the begin marker -> exit 3", %{
    bin: bin
  } do
    File.write!(Path.join(bin, "rpc.out"), out("error"))
    assert {_, 3} = run(bin, ["check"])
    File.write!(Path.join(bin, "rpc.out"), "RESCUE_BEGIN\nhalf a report\n")
    assert {_, 3} = run(bin, ["check"])
  end

  test "(f) arguments with spaces and shell metacharacters reach the CLI intact", %{bin: bin} do
    File.write!(Path.join(bin, "rpc.out"), out("ok"))

    args = [
      "ask",
      "--question",
      "why is it \"down\" now? $HOME `id` ; rm -rf x",
      "--out",
      "/tmp/a b.txt"
    ]

    {_, 0} = run(bin, args)
    decoded = File.read!(Path.join(bin, "args.rpc.txt"))
    assert String.split(decoded, "\n", trim: true) == args
    refute File.exists?(Path.join(bin, "x"))
  end

  test "no arguments means help", %{bin: bin} do
    File.write!(Path.join(bin, "rpc.out"), out("ok"))
    {_, 0} = run(bin, [])
    assert File.read!(Path.join(bin, "args.rpc.txt")) == "help\n"
  end
end
