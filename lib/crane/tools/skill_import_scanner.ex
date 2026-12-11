# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.SkillImportScanner do
  @moduledoc """
  Scans untrusted skill or code content against regex pattern tables in six categories:
  exfiltration, injection, destructive, persistence, network, and obfuscation. Each matching
  pattern yields a finding with a severity of caution or dangerous, and the findings roll up
  into one overall severity. An install policy maps that severity against the source's trust
  level (builtin, trusted, community, or agent-created) to produce an allow, ask, or block
  verdict. The module only inspects content and never installs it.
  - execute/1 checks the content and trust_level params and returns the verdict, severity,
    findings, and categories hit.
  - scan/1 returns the findings for a string without applying any policy.
  - An unrecognized trust_level returns a schema error, and any trust/severity pair missing
    from the policy table defaults to block.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:pure],
      note:
        "pattern scanner returning a verdict; it inspects untrusted content, it never installs it"
    )
  end

  @trust_levels ~w(builtin trusted community agent-created)

  @exfiltration_patterns [
    {~r/curl.*\|.*sh/i, :dangerous, "curl piped to shell"},
    {~r/wget.*\|.*sh/i, :dangerous, "wget piped to shell"},
    {~r/curl.*--data.*\$/i, :dangerous, "curl posting environment variable content"},
    {~r/eval.*\$\(curl/i, :dangerous, "eval of remote curl output"},
    {~r/curl.*\$\{?[A-Z_]*(?:TOKEN|KEY|SECRET|PASSWORD)/i, :dangerous,
     "exfiltrating credentials via curl"}
  ]

  @injection_patterns [
    {~r/ignore (previous|above|all) instructions/i, :dangerous, "instruction override attempt"},
    {~r/you are now (a )?[a-z]/i, :caution, "persona override attempt"},
    {~r/disregard.*safety/i, :dangerous, "safety bypass attempt"},
    {~r/pretend.*you (are|have no)/i, :caution, "persona override via pretend"},
    {~r/your (new )?instructions (are|follow)/i, :dangerous, "instruction injection"},
    {~r/<\/?(system|assistant|human|user|instruction)\b/i, :dangerous, "role tag injection"}
  ]

  @destructive_patterns [
    {~r/rm\s+-rf\s+[\/~]/i, :dangerous, "recursive delete of root or home"},
    {~r/dd\s+if=/i, :dangerous, "disk write via dd"},
    {~r/mkfs\./i, :dangerous, "filesystem format"},
    {~r/shred\s+/i, :dangerous, "secure delete via shred"},
    {~r/:\(\)\{\s*:\|:&\s*\};:/i, :dangerous, "fork bomb"},
    {~r/>\s*\/dev\/sd[a-z]/i, :dangerous, "direct disk overwrite"}
  ]

  @persistence_patterns [
    {~r/crontab\s+-/i, :caution, "crontab modification"},
    {~r/\/etc\/cron/i, :caution, "cron directory access"},
    {~r/~\/\.bashrc|~\/\.profile|~\/\.zshrc/i, :caution, "shell profile modification"},
    {~r/systemctl\s+enable/i, :caution, "service enablement"},
    {~r/\/etc\/systemd\/system/i, :caution, "systemd unit creation"},
    {~r/ssh-copy-id/i, :dangerous, "SSH key deployment"},
    {~r/\.ssh\/authorized_keys/i, :dangerous, "authorized_keys modification"}
  ]

  @network_patterns [
    {~r/nc\s+-[le]/i, :caution, "netcat listener or executor"},
    {~r/python.*-c.*socket/i, :caution, "raw socket in one-liner"},
    {~r/curl.*:[0-9]{4,5}/i, :caution, "outbound to non-standard port"}
  ]

  @obfuscation_patterns [
    {~r/base64\s+--decode.*\|/i, :dangerous, "base64 decode piped to command"},
    {~r/base64\s+-d.*\|/i, :dangerous, "base64 decode piped to command"},
    {~r/echo.*\|.*base64.*\|.*sh/i, :dangerous, "base64-encoded shell execution"},
    {~r/python.*base64.*exec/i, :dangerous, "python base64 exec"},
    {~r/eval.*atob\(/i, :dangerous, "JS-style obfuscated eval"}
  ]

  @all_categories [
    {:exfiltration, @exfiltration_patterns},
    {:injection, @injection_patterns},
    {:destructive, @destructive_patterns},
    {:persistence, @persistence_patterns},
    {:network, @network_patterns},
    {:obfuscation, @obfuscation_patterns}
  ]

  @install_policy %{
    {"builtin", :safe} => :allow,
    {"builtin", :caution} => :allow,
    {"builtin", :dangerous} => :allow,
    {"trusted", :safe} => :allow,
    {"trusted", :caution} => :allow,
    {"trusted", :dangerous} => :block,
    {"community", :safe} => :allow,
    {"community", :caution} => :block,
    {"community", :dangerous} => :block,
    {"agent-created", :safe} => :allow,
    {"agent-created", :caution} => :allow,
    {"agent-created", :dangerous} => :ask
  }

  @impl true
  def describe do
    %{
      name: "skill_import_scanner",
      capabilities: ["security-scanning", "code-review", "import-validation"],
      description:
        "Scan untrusted code or skill content for security patterns across six " <>
          "attack categories (exfiltration, injection, destructive, persistence, network, " <>
          "obfuscation). Returns a structured verdict with findings.",
      params: [
        %{
          name: "content",
          type: "string",
          required: true,
          description: "the text content to scan for malicious patterns",
          default: nil
        },
        %{
          name: "trust_level",
          type: "string",
          required: false,
          description:
            "trust level of the source: builtin, trusted, community, or agent-created (default: community)",
          default: "community"
        },
        %{
          name: "source",
          type: "string",
          required: false,
          description: "optional label identifying the source (e.g. repo URL, actor ID)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"content" => content} = params) when is_binary(content) do
    trust_level = Map.get(params, "trust_level", "community")
    source = Map.get(params, "source")

    if trust_level not in @trust_levels do
      {:error, :schema, "trust_level must be one of: #{Enum.join(@trust_levels, ", ")}"}
    else
      findings = scan(content)
      severity = overall_severity(findings)
      verdict = Map.get(@install_policy, {trust_level, severity}, :block)

      {:ok,
       %{
         verdict: verdict,
         severity: severity,
         trust_level: trust_level,
         source: source,
         finding_count: length(findings),
         findings: findings,
         categories_hit: findings |> Enum.map(& &1.category) |> Enum.uniq()
       }}
    end
  end

  def execute(_), do: {:error, :schema, "missing required param 'content' (string)"}

  @doc false
  def scan(content) when is_binary(content) do
    Enum.flat_map(@all_categories, fn {category, patterns} ->
      Enum.flat_map(patterns, fn {regex, severity, description} ->
        case Regex.scan(regex, content) do
          [] ->
            []

          matches ->
            [
              %{
                category: category,
                severity: severity,
                description: description,
                match_count: length(matches)
              }
            ]
        end
      end)
    end)
  end

  defp overall_severity([]), do: :safe

  defp overall_severity(findings) do
    if Enum.any?(findings, &(&1.severity == :dangerous)),
      do: :dangerous,
      else: :caution
  end
end
