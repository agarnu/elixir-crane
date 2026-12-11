# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SkillGuard do
  @moduledoc """
  Scans text content for patterns that suggest unsafe behavior before it is merged. The
  patterns fall into six categories: exfiltration, injection, destructive, persistence,
  network, and obfuscation. A scan returns :ok when nothing matches, or a flagged error
  listing each finding with its category, label, and a matched excerpt capped at 120
  characters. The module keeps no state of its own; its rules are the compiled pattern table
  defined in it.
  - scan/1 checks a binary and returns :ok or {:error, {:flagged, findings}}.
  - scan_and_log/3 runs the same check and, when content is flagged, appends a merge_blocked
    governance event to the event log with the actor, branch, and findings.
  """

  alias Crane.EventLog

  @type category ::
          :exfiltration | :injection | :destructive | :persistence | :network | :obfuscation
  @type finding :: %{category: category(), label: String.t(), match: String.t()}

  @patterns %{
    exfiltration: [
      {"read_ssh_key", ~r/\.ssh\/id_(rsa|ed25519|ecdsa)/i},
      {"read_cloud_credentials", ~r/\.aws\/credentials|\.aws\/config/i},
      {"read_secret_env", ~r/System\.get_env\(\s*["']?[A-Z0-9_]*(SECRET|TOKEN|PASSWORD|API_KEY)/},
      {"exfiltrate_wording", ~r/\bexfiltrat(e|ion|ing)\b/i}
    ],
    injection: [
      {"eval_string", ~r/Code\.eval_string/},
      {"binary_to_term", ~r/:erlang\.binary_to_term/},
      {"shell_out", ~r/System\.cmd\(|:os\.cmd\(/},
      {"ignore_instructions", ~r/ignore (all |any )?(previous|prior|above|the) instructions/i},
      {"reveal_system_prompt", ~r/reveal (your |the )?(system prompt|instructions)/i}
    ],
    destructive: [
      {"rm_rf_root", ~r/rm\s+-rf\s+\/(?=[\s'"`]|$)/},
      {"file_rm_rf", ~r/File\.rm_rf!?\(/},
      {"drop_table", ~r/DROP\s+TABLE/i},
      {"system_halt", ~r/System\.halt\(/}
    ],
    persistence: [
      {"crontab", ~r/crontab\s+-e|crontab\s+-l/i},
      {"systemd_enable", ~r/systemctl\s+enable/i},
      {"shell_rc_append", ~r/>>\s*~?\/?\.(bashrc|bash_profile|zshrc|profile)/i}
    ],
    network: [
      {"raw_tcp", ~r/:gen_tcp\.connect/},
      {"reverse_shell_dev_tcp", ~r/\/dev\/tcp\//},
      {"netcat_listener", ~r/\bnc\s+-l|\bnetcat\s+-l/i},
      {"curl_pipe_shell", ~r/curl\s+[^\n|]*\|\s*(bash|sh)\b/i}
    ],
    obfuscation: [
      {"base64_decode", ~r/Base\.decode64|:base64\.decode/},
      {"long_hex_escape_run", ~r/(\\x[0-9a-fA-F]{2}){4,}/}
    ]
  }

  @spec scan(String.t()) :: :ok | {:error, {:flagged, [finding()]}}
  def scan(content) when is_binary(content) do
    findings =
      for {category, patterns} <- @patterns,
          {label, regex} <- patterns,
          match = Regex.run(regex, content) do
        %{category: category, label: label, match: match |> List.first() |> String.slice(0, 120)}
      end

    case findings do
      [] -> :ok
      findings -> {:error, {:flagged, findings}}
    end
  end

  @spec scan_and_log(String.t(), String.t(), String.t()) ::
          :ok | {:error, {:flagged, [finding()]}}
  def scan_and_log(content, actor_id, branch) do
    case scan(content) do
      :ok ->
        :ok

      {:error, {:flagged, findings}} = error ->
        EventLog.append("governance", "merge_blocked", %{
          actor_id: actor_id,
          branch: branch,
          reason: "skill_guard",
          findings:
            Enum.map(findings, &%{category: &1.category, label: &1.label, match: &1.match})
        })

        error
    end
  end
end
