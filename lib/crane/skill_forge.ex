# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SkillForge do
  @moduledoc """
  Manages versioned skill documents for actors. Each actor has a stable soul.md and named
  branch versions stored under its versions directory. Forks, reference-based authoring, and
  section-level patches are written to those files, and patches to non-stable branches require
  the recorded maintainer. Branch names that are reserved, such as stable, upstream, or
  version numbers, are rejected. Successful writes reload the expertise directory, and fork
  and authoring actions are appended to the event log under the governance category.
  - fork/4: copies a source version to a new branch and records the forker as maintainer.
  - author_from_reference/6: forks a branch and writes new content with an attribution
    comment.
  - patch/5: replaces, adds, or removes a section on a non-stable branch.
  - stamp_pipeline/4: stamps a pipeline id onto a section of a branch version.
  - execute_merge/3 and execute_demote/2: merge and demote operations on branches.
  """

  require Logger
  alias Crane.{EventLog, ExpertiseDirectoryServer}
  @reserved_branch ~r/^(stable|upstream|v\d+\.\d+(-demoted)?)$/

  @spec fork(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def fork(actor_id, branch_name, forker_id, opts \\ []) do
    base_branch = Keyword.get(opts, :from, "stable")
    base = actors_path()
    versions_dir = Path.join([base, actor_id, "versions"])

    source_path =
      if base_branch == "stable" do
        Path.join([base, actor_id, "soul.md"])
      else
        Path.join([versions_dir, "#{base_branch}.md"])
      end

    cond do
      Regex.match?(@reserved_branch, branch_name) ->
        {:error, {:reserved_branch_name, branch_name}}

      not File.exists?(source_path) ->
        {:error, {:source_not_found, base_branch}}

      true ->
        source_content = File.read!(source_path)
        source_version = fm_value(source_content, "version") || "1.0"

        fork_content =
          update_frontmatter(
            source_content,
            [
              {"version", ~s("#{source_version}-#{branch_name}")},
              {"stable", "false"},
              {"fork_of", ~s("#{actor_id}@#{source_version}")},
              {"maintained_by", ~s("#{forker_id}")}
            ],
            ["supersedes", "promoted_at"]
          )

        File.mkdir_p(versions_dir)
        fork_path = Path.join(versions_dir, "#{branch_name}.md")

        case File.write(fork_path, fork_content) do
          :ok ->
            Logger.info(
              "[skill_forge] #{forker_id} forked #{actor_id}@#{base_branch} → #{branch_name}"
            )

            EventLog.append("governance", "version_forked", %{
              actor_id: actor_id,
              branch: branch_name,
              from_branch: base_branch,
              from_version: source_version,
              forked_by: forker_id
            })

            ExpertiseDirectoryServer.reload_directory()
            {:ok, fork_path}

          {:error, reason} ->
            {:error, {:write_failed, reason}}
        end
    end
  end

  @spec author_from_reference(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          keyword()
        ) ::
          {:ok, String.t()} | {:error, term()}
  def author_from_reference(actor_id, branch_name, author_id, reference, content, opts \\ []) do
    from = Keyword.get(opts, :from, "stable")

    with {:ok, fork_path} <- fork(actor_id, branch_name, author_id, from: from) do
      timestamp = DateTime.utc_now() |> DateTime.to_iso8601()

      attribution =
        "<!-- authored-from: #{escape_comment(reference)}, by: #{author_id}, at: #{timestamp} -->"

      {frontmatter, _draft_body} = File.read!(fork_path) |> split_frontmatter_body()
      new_content = frontmatter <> "\n" <> attribution <> "\n" <> content

      case File.write(fork_path, new_content) do
        :ok ->
          Logger.info(
            "[skill_forge] #{author_id} authored #{actor_id}:#{branch_name} from reference"
          )

          EventLog.append("governance", "version_authored", %{
            actor_id: actor_id,
            branch: branch_name,
            authored_by: author_id,
            from_branch: from,
            reference: reference
          })

          ExpertiseDirectoryServer.reload_directory()
          {:ok, fork_path}

        {:error, reason} ->
          {:error, {:write_failed, reason}}
      end
    end
  end

  defp escape_comment(text) do
    text |> to_string() |> String.replace("-->", "--\u200b>")
  end

  @spec patch(String.t(), String.t(), String.t(), atom(), map()) ::
          {:ok, String.t()} | {:error, term()}
  def patch(actor_id, branch, submitter_id, action, params) do
    base = actors_path()

    path =
      if branch == "stable" do
        Path.join([base, actor_id, "soul.md"])
      else
        Path.join([base, actor_id, "versions", "#{branch}.md"])
      end

    cond do
      branch == "stable" ->
        {:error, :stable_requires_merge}

      Regex.match?(@reserved_branch, branch) ->
        {:error, {:reserved_branch_name, branch}}

      true ->
        case check_ownership(path, submitter_id) do
          :ok -> apply_patch(path, action, params, submitter_id)
          {:error, _} = err -> err
        end
    end
  end

  defp check_ownership(path, submitter_id) do
    case File.read(path) do
      {:ok, content} ->
        {frontmatter, _body} = split_frontmatter_body(content)

        case fm_value(frontmatter, "maintained_by") do
          owner when is_binary(owner) and owner == submitter_id -> :ok
          owner when is_binary(owner) -> {:error, :not_owner}
          nil -> {:error, :no_maintainer}
        end

      {:error, _} ->
        {:error, :file_not_found}
    end
  end

  defp apply_patch(path, action, params, submitter_id) do
    case File.read(path) do
      {:ok, content} ->
        {frontmatter, body} = split_frontmatter_body(content)
        timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
        attribution = "<!-- by: #{submitter_id}, at: #{timestamp} -->"

        result =
          case action do
            :replace ->
              address = Map.get(params, :section, "")
              new_content = Map.get(params, :content, "")

              replace_section(body, address, fn header ->
                "#{header}\n#{attribution}\n#{new_content}"
              end)

            :add ->
              address = Map.get(params, :section, "## New Section")
              new_content = Map.get(params, :content, "")
              add_section(body, address, attribution, new_content)

            :remove ->
              address = Map.get(params, :section, "")
              remove_section(body, address)
          end

        with {:ok, new_body} <- result do
          case File.write(path, frontmatter <> "\n" <> new_body) do
            :ok ->
              Logger.info("[skill_forge] #{submitter_id} patched #{path} (#{action})")
              ExpertiseDirectoryServer.reload_directory()
              {:ok, path}

            {:error, reason} ->
              {:error, {:write_failed, reason}}
          end
        end

      {:error, reason} ->
        {:error, {:read_failed, reason}}
    end
  end

  @spec stamp_pipeline(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def stamp_pipeline(actor_id, branch, section, pipeline_id) do
    path = Path.join([actors_path(), actor_id, "versions", "#{branch}.md"])

    case File.read(path) do
      {:ok, content} ->
        {frontmatter, body} = split_frontmatter_body(content)

        case stamp_section(body, section, pipeline_id) do
          {:ok, new_body} ->
            case File.write(path, frontmatter <> "\n" <> new_body) do
              :ok ->
                Logger.info(
                  "[skill_forge] stamped #{actor_id}:#{branch} #{section} with pipeline #{pipeline_id}"
                )

                ExpertiseDirectoryServer.reload_directory()
                {:ok, path}

              {:error, reason} ->
                {:error, {:write_failed, reason}}
            end

          {:error, _} = err ->
            err
        end

      {:error, reason} ->
        {:error, {:read_failed, reason}}
    end
  end

  defp stamp_section(body, address, pipeline_id) do
    sections = scoped_sections(body)

    case match_indices(sections, address) do
      [idx] ->
        new_body =
          sections
          |> Enum.with_index()
          |> Enum.map(fn
            {s, ^idx} -> "#{s.header}\n#{stamp_attribution(s.content, pipeline_id)}"
            {s, _} -> "#{s.header}\n#{s.content}"
          end)
          |> Enum.join("\n\n")

        {:ok, new_body}

      [] ->
        {:error, {:section_not_found, address}}

      many ->
        {:error, {:ambiguous_section, address, Enum.map(many, &Enum.at(sections, &1).scope)}}
    end
  end

  defp stamp_attribution(content, pipeline_id) do
    lines = String.split(content, "\n")
    suffix = ", pipeline: #{pipeline_id}"

    {new_lines, _} =
      Enum.map_reduce(lines, false, fn line, stamped? ->
        cond do
          stamped? ->
            {line, stamped?}

          String.contains?(line, "pipeline: #{pipeline_id}") and attribution_comment?(line) ->
            {line, true}

          attribution_comment?(line) ->
            {String.replace(line, ~r/\s*-->\s*\z/, suffix <> " -->"), true}

          true ->
            {line, stamped?}
        end
      end)

    Enum.join(new_lines, "\n")
  end

  defp attribution_comment?(line),
    do: String.match?(String.trim(line), ~r/^<!--.*\bat:\s*\S.*-->\s*$/)

  @spec execute_merge(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def execute_merge(actor_id, branch, opts \\ []) do
    base = actors_path()
    stable_path = Path.join([base, actor_id, "soul.md"])
    branch_path = Path.join([base, actor_id, "versions", "#{branch}.md"])
    versions_dir = Path.join([base, actor_id, "versions"])

    with {:ok, stable_content} <- File.read(stable_path),
         {:ok, branch_content} <- File.read(branch_path),
         :ok <- guard(branch_content, actor_id, branch, Keyword.get(opts, :guard, :block)),
         :ok <- check_field_permissions(stable_content, branch_content, actor_id, branch) do
      current_version = fm_value(stable_content, "version") || "1.0"
      File.mkdir_p(versions_dir)
      archive_path = Path.join(versions_dir, "v#{current_version}.md")
      File.write(archive_path, stable_content)
      new_version = bump_version(current_version)
      promoted_at = DateTime.utc_now() |> DateTime.to_iso8601()

      merged_content =
        update_frontmatter(
          branch_content,
          [
            {"stable", "true"},
            {"version", ~s("#{new_version}")},
            {"fork_of", "null"},
            {"supersedes", ~s("#{actor_id}@#{current_version}")},
            {"promoted_at", ~s("#{promoted_at}")}
          ],
          ["maintained_by", "contributors"]
        )

      File.write(stable_path, merged_content)
      File.rm(branch_path)

      if branch != Crane.SoulUpstream.branch() do
        record_local_merges(
          actor_id,
          branch,
          stable_content,
          merged_content,
          fm_value(elem(split_frontmatter_body(branch_content), 0), "maintained_by")
        )
      end

      Logger.info(
        "[skill_forge] merged #{actor_id}:#{branch} → stable (v#{current_version} → v#{new_version})"
      )

      EventLog.append("governance", "version_promoted", %{
        actor_id: actor_id,
        from_branch: branch,
        archived_as: "v#{current_version}",
        new_version: new_version,
        supersedes: "#{actor_id}@#{current_version}",
        promoted_at: promoted_at
      })

      ExpertiseDirectoryServer.reload_directory()

      {:ok,
       %{
         actor_id: actor_id,
         from_branch: branch,
         archived_as: "v#{current_version}",
         new_version: new_version
       }}
    else
      {:error, reason} -> {:error, {:merge_failed, reason}}
    end
  end

  @spec local_merges(String.t()) :: [map()]
  def local_merges(actor_id) do
    case File.read(local_merges_path(actor_id)) do
      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, list} when is_list(list) -> Enum.filter(list, &is_map/1)
          _ -> []
        end

      _ ->
        []
    end
  end

  @doc false
  def local_merges_path(actor_id), do: Path.join([actors_path(), actor_id, "local_merges.json"])

  @spec merge_records(String.t(), String.t(), map()) :: [map()]
  def merge_records(old_content, new_content, meta) do
    {_, old_body} = split_frontmatter_body(old_content)
    {_, new_body} = split_frontmatter_body(new_content)
    old = Map.new(section_entries(old_body))
    new = section_entries(new_body)
    new_map = Map.new(new)

    changed =
      for {address, text} <- new,
          plain_section_text(text) !=
            old |> Map.get(address) |> then(&(&1 && plain_section_text(&1))) do
        Map.merge(meta, %{
          "section" => address,
          "sha" => section_sha(text),
          "absent" => false,
          "pipeline" => pipeline_of(text)
        })
      end

    removed =
      for {address, text} <- section_entries(old_body), not Map.has_key?(new_map, address) do
        Map.merge(meta, %{
          "section" => address,
          "sha" => nil,
          "absent" => true,
          "pipeline" => pipeline_of(text)
        })
      end

    changed ++ removed
  end

  defp pipeline_of(text) do
    text
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      if attribution_comment?(line) do
        case Regex.run(~r/\bpipeline:\s*([^\s,>]+)/, line, capture: :all_but_first) do
          [id] -> id
          _ -> nil
        end
      end
    end)
  end

  defp record_local_merges(actor_id, branch, old_content, new_content, by) do
    meta = %{
      "merged_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "from_branch" => branch,
      "by" => by
    }

    case merge_records(old_content, new_content, meta) do
      [] ->
        :ok

      records ->
        path = local_merges_path(actor_id)
        tmp = path <> ".tmp-" <> Integer.to_string(System.unique_integer([:positive]))

        with :ok <- File.write(tmp, Jason.encode!(local_merges(actor_id) ++ records)),
             :ok <- File.rename(tmp, path) do
          :ok
        else
          {:error, reason} ->
            File.rm(tmp)

            Logger.warning(
              "[skill_forge] local_merges.json for #{actor_id} not written: #{inspect(reason)}"
            )

            :ok
        end
    end
  rescue
    e ->
      Logger.warning(
        "[skill_forge] local_merges.json for #{actor_id} failed: #{Exception.message(e)}"
      )

      :ok
  end

  defp guard(content, actor_id, branch, :block),
    do: Crane.SkillGuard.scan_and_log(content, actor_id, branch)

  defp guard(content, actor_id, branch, :warn) do
    case Crane.SkillGuard.scan(content) do
      :ok ->
        :ok

      {:error, {:flagged, findings}} ->
        EventLog.append("governance", "merge_guard_warned", %{
          actor_id: actor_id,
          branch: branch,
          reason: "skill_guard",
          findings:
            Enum.map(findings, &%{category: &1.category, label: &1.label, match: &1.match})
        })

        Logger.warning(
          "[skill_forge] guard findings on upstream #{actor_id}:#{branch} recorded, merge proceeds: " <>
            Enum.map_join(findings, ", ", & &1.label)
        )

        :ok
    end
  end

  @spec execute_demote(String.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def execute_demote(actor_id, submitter \\ nil) do
    base = actors_path()
    stable_path = Path.join([base, actor_id, "soul.md"])
    versions_dir = Path.join([base, actor_id, "versions"])

    with {:ok, stable_content} <- File.read(stable_path) do
      current_version = fm_value(stable_content, "version") || "1.0"
      promoted_at = fm_value(stable_content, "promoted_at")

      case fm_value(stable_content, "supersedes") do
        nil ->
          {:error, :no_prior_version}

        prior ->
          prior_version = prior |> String.split("@") |> List.last()
          prior_path = Path.join(versions_dir, "v#{prior_version}.md")

          case File.read(prior_path) do
            {:error, _} ->
              {:error, {:archive_not_found, "v#{prior_version}"}}

            {:ok, prior_content} ->
              case check_demote_permissions(stable_content, prior_content, actor_id, submitter) do
                {:error, reason} ->
                  {:error, {:demote_failed, reason}}

                :ok ->
                  File.mkdir_p(versions_dir)

                  File.write(
                    Path.join(versions_dir, "v#{current_version}-demoted.md"),
                    stable_content
                  )

                  File.write(stable_path, prior_content)

                  split? = within_split_window?(promoted_at)

                  Logger.info(
                    "[skill_forge] demoted #{actor_id} stable v#{current_version} → restored v#{prior_version}#{if split?, do: " (SPLIT PROPOSED)", else: ""}"
                  )

                  EventLog.append("governance", "version_demoted", %{
                    actor_id: actor_id,
                    demoted_version: current_version,
                    restored_version: prior_version,
                    promoted_at: promoted_at,
                    split_proposed: split?
                  })

                  if split? do
                    Logger.warning(
                      "[skill_forge] #{actor_id} v#{current_version} promoted then demoted within the split window — proposing split into two actors"
                    )

                    EventLog.append("governance", "split_proposed", %{
                      actor_id: actor_id,
                      contested_version: current_version,
                      restored_version: prior_version,
                      reason:
                        "promoted then demoted within #{split_window_hours()}h — disagreement likely signals two distinct use cases",
                      proposed_action:
                        "split #{actor_id} into two actors; requires human/actor review"
                    })
                  end

                  ExpertiseDirectoryServer.reload_directory()

                  {:ok,
                   %{
                     actor_id: actor_id,
                     demoted_version: current_version,
                     restored_version: prior_version,
                     demoted_archived_as: "v#{current_version}-demoted",
                     split_proposed: split?
                   }}
              end
          end
      end
    else
      {:error, reason} -> {:error, {:demote_failed, reason}}
    end
  end

  defp check_field_permissions(stable_content, branch_content, actor_id, branch) do
    proposer_id = fm_value(branch_content, "maintained_by")

    run_permission_check(
      stable_content,
      branch_content,
      proposer_id,
      actor_id,
      branch,
      "merge_blocked"
    )
  end

  defp check_demote_permissions(stable_content, prior_content, actor_id, submitter) do
    run_permission_check(
      stable_content,
      prior_content,
      submitter,
      actor_id,
      "demote",
      "demote_blocked"
    )
  end

  defp run_permission_check(
         stable_content,
         new_content,
         proposer_id,
         actor_id,
         branch,
         event_type
       ) do
    case Crane.Governance.PermissionTable.check_merge(
           stable_content,
           new_content,
           proposer_id,
           actor_id
         ) do
      {:ok, _max_tier} ->
        :ok

      {:error, {reason, fields}} = error
      when reason in [:self_dealing, :immutable_field_changed] ->
        EventLog.append("governance", event_type, %{
          actor_id: actor_id,
          branch: branch,
          reason: Atom.to_string(reason),
          fields: fields,
          proposer_id: proposer_id
        })

        error
    end
  end

  defp within_split_window?(nil), do: false

  defp within_split_window?(promoted_at_iso) do
    case DateTime.from_iso8601(promoted_at_iso) do
      {:ok, promoted_at, _offset} ->
        DateTime.diff(DateTime.utc_now(), promoted_at, :second) <= split_window_hours() * 3600

      _ ->
        false
    end
  end

  defp split_window_hours do
    Application.get_env(:crane, :version_split_window_hours, 48)
  end

  @doc false
  def fm_value(content, key) do
    case Regex.run(~r/^#{key}:\s*"?([^"\n]*)"?\s*$/m, content) do
      [_, ""] -> nil
      [_, "null"] -> nil
      [_, v] -> v
      _ -> nil
    end
  end

  @doc false
  def update_frontmatter(content, updates, removals) do
    case Regex.run(~r/\A---\n(.*?)\n---\n?(.*)\z/ms, content, capture: :all_but_first) do
      [fm, body] ->
        drop = removals ++ Enum.map(updates, fn {k, _} -> k end)

        kept =
          fm
          |> String.split("\n")
          |> Enum.reject(fn line ->
            Enum.any?(drop, fn k -> String.starts_with?(line, "#{k}:") end)
          end)

        added = Enum.map(updates, fn {k, v} -> "#{k}: #{v}" end)
        "---\n" <> Enum.join(kept ++ added, "\n") <> "\n---\n" <> body

      nil ->
        content
    end
  end

  def split_frontmatter_body(content) do
    case Regex.run(~r/\A(---\n.*?\n---)\n(.*)\z/ms, content, capture: :all_but_first) do
      [fm, body] -> {fm, body}
      _ -> {"", content}
    end
  end

  def list_sections(body) do
    Regex.scan(~r/^## .+$/m, body)
    |> Enum.map(fn [header] -> header end)
  end

  @spec list_scoped_sections(String.t()) :: [String.t()]
  def list_scoped_sections(body) do
    sections = body |> scoped_sections() |> Enum.filter(&String.starts_with?(&1.header, "## "))
    multi? = body |> String.split("\n") |> heading_indices() |> length() > 1

    Enum.map(sections, fn
      %{scope: scope, header: h} when multi? and is_binary(scope) -> scope <> " > " <> h
      %{header: h} -> h
    end)
  end

  @spec resolve_section(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def resolve_section(body, address) do
    sections = scoped_sections(body)

    case match_indices(sections, address) do
      [idx] ->
        {:ok, Map.take(Enum.at(sections, idx), [:header, :scope])}

      [] ->
        {:error, {:section_not_found, address}}

      many ->
        {:error, {:ambiguous_section, address, Enum.map(many, &Enum.at(sections, &1).scope)}}
    end
  end

  @spec section_text(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def section_text(body, address) do
    sections = scoped_sections(body)

    case match_indices(sections, address) do
      [idx] ->
        s = Enum.at(sections, idx)

        own =
          if s.tail,
            do: binary_part(s.content, 0, byte_size(s.content) - byte_size(s.tail)),
            else: s.content

        {:ok, String.trim(own)}

      [] ->
        {:error, {:section_not_found, address}}

      many ->
        {:error, {:ambiguous_section, address, Enum.map(many, &Enum.at(sections, &1).scope)}}
    end
  end

  @spec plain_section_text(String.t()) :: String.t()
  def plain_section_text(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.reject(&attribution_comment?/1)
    |> Enum.join("\n")
    |> String.trim()
  end

  @spec section_sha(String.t()) :: String.t()
  def section_sha(text) when is_binary(text) do
    :crypto.hash(:sha256, plain_section_text(text)) |> Base.encode16(case: :lower)
  end

  @spec section_entries(String.t()) :: [{String.t(), String.t()}]
  def section_entries(body) do
    sections = body |> scoped_sections() |> Enum.filter(&String.starts_with?(&1.header, "## "))
    counts = Enum.frequencies_by(sections, & &1.header)

    sections
    |> Enum.map(fn s ->
      address =
        if counts[s.header] == 1 or not is_binary(s.scope),
          do: s.header,
          else: s.scope <> " > " <> s.header

      {address, section_text(body, address)}
    end)
    |> Enum.flat_map(fn
      {address, {:ok, text}} -> [{address, text}]
      _ -> []
    end)
  end

  defp replace_section(body, address, render) do
    sections = scoped_sections(body)

    case match_indices(sections, address) do
      [idx] ->
        {:ok, render_sections(sections, idx, fn s -> with_tail(render.(s.header), s.tail) end)}

      [] ->
        case parse_address(address) do
          {:scoped, _, _} -> {:error, {:section_not_found, address}}
          {:unscoped, _} -> {:ok, render_sections(sections, nil, nil)}
        end

      many ->
        {:error, {:ambiguous_section, address, Enum.map(many, &Enum.at(sections, &1).scope)}}
    end
  end

  defp remove_section(body, address) do
    sections = scoped_sections(body)

    case match_indices(sections, address) do
      [idx] ->
        {:ok, render_sections(sections, idx, fn s -> s.tail end)}

      [] ->
        case parse_address(address) do
          {:scoped, _, _} -> {:error, {:section_not_found, address}}
          {:unscoped, _} -> {:ok, render_sections(sections, nil, nil)}
        end

      many ->
        {:error, {:ambiguous_section, address, Enum.map(many, &Enum.at(sections, &1).scope)}}
    end
  end

  defp add_section(body, address, attribution, content) do
    case parse_address(address) do
      {:unscoped, header} ->
        {:ok, body <> "\n\n#{header}\n#{attribution}\n#{content}\n"}

      {:scoped, heading, sub_header} ->
        lines = String.split(body, "\n")
        headings = heading_indices(lines)

        case Enum.filter(headings, fn i -> heading_text(Enum.at(lines, i)) == heading end) do
          [] ->
            {:error, {:scope_not_found, heading}}

          [_, _ | _] ->
            {:error, {:ambiguous_scope, heading}}

          [at] ->
            exists? =
              Enum.any?(scoped_sections(body), &(&1.scope == heading and &1.header == sub_header))

            cond do
              exists? ->
                {:error, {:section_exists, address}}

              true ->
                new_section = String.trim_trailing("#{sub_header}\n#{attribution}\n#{content}")

                case Enum.find(headings, &(&1 > at)) do
                  nil ->
                    {:ok, String.trim_trailing(body) <> "\n\n#{new_section}\n"}

                  next ->
                    cut = divider_start(lines, next)
                    {pre, rest} = Enum.split(lines, cut)

                    {:ok,
                     String.trim_trailing(Enum.join(pre, "\n")) <>
                       "\n\n" <> new_section <> "\n\n" <> Enum.join(rest, "\n")}
                end
            end
        end
    end
  end

  defp parse_address(address) when is_binary(address) do
    case Regex.run(~r/\A(# .*?) > (## .*)\z/s, String.trim(address), capture: :all_but_first) do
      [heading, sub_header] -> {:scoped, String.trim(heading), String.trim(sub_header)}
      nil -> {:unscoped, address}
    end
  end

  defp parse_address(address), do: {:unscoped, address}

  defp match_indices(sections, address) do
    pred =
      case parse_address(address) do
        {:scoped, heading, sub_header} ->
          fn s -> s.header == sub_header and s.scope == heading end

        {:unscoped, h} ->
          fn s -> s.header == h end
      end

    sections
    |> Enum.with_index()
    |> Enum.filter(fn {s, _} -> pred.(s) end)
    |> Enum.map(&elem(&1, 1))
  end

  defp render_sections(sections, idx, fun) do
    sections
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {s, ^idx} -> List.wrap(fun.(s))
      {s, _} -> ["#{s.header}\n#{s.content}"]
    end)
    |> Enum.join("\n\n")
  end

  defp with_tail(text, nil), do: text
  defp with_tail(text, tail), do: text <> "\n\n" <> tail

  defp scoped_sections(body) do
    {acc, _scope, _fence} =
      body
      |> split_into_sections()
      |> Enum.reduce({[], nil, false}, fn {header, content}, {acc, scope, fence} ->
        content_lines = String.split(content, "\n")
        {_, fence_after_header} = walk_lines([header], scope, fence)
        heading_at = first_heading_index(content_lines, fence_after_header)
        {scope_after, fence_after} = walk_lines([header | content_lines], scope, fence)

        tail =
          if heading_at,
            do:
              content_lines
              |> Enum.drop(divider_start(content_lines, heading_at))
              |> Enum.join("\n")

        {[%{header: header, content: content, scope: scope, tail: tail} | acc], scope_after,
         fence_after}
      end)

    Enum.reverse(acc)
  end

  defp walk_lines(lines, scope, fence) do
    Enum.reduce(lines, {scope, fence}, fn line, {scope, fence} ->
      cond do
        fence_line?(line) -> {scope, not fence}
        not fence and heading_line?(line) -> {heading_text(line), fence}
        true -> {scope, fence}
      end
    end)
  end

  defp first_heading_index(lines, fence) do
    lines
    |> Enum.with_index()
    |> Enum.reduce_while(fence, fn {line, i}, fence ->
      cond do
        fence_line?(line) -> {:cont, not fence}
        not fence and heading_line?(line) -> {:halt, {:found, i}}
        true -> {:cont, fence}
      end
    end)
    |> case do
      {:found, i} -> i
      _ -> nil
    end
  end

  defp heading_indices(lines) do
    {idx, _} =
      lines
      |> Enum.with_index()
      |> Enum.reduce({[], false}, fn {line, i}, {acc, fence} ->
        cond do
          fence_line?(line) -> {acc, not fence}
          not fence and heading_line?(line) -> {[i | acc], fence}
          true -> {acc, fence}
        end
      end)

    Enum.reverse(idx)
  end

  defp divider_start(lines, heading_at) do
    lines
    |> Enum.take(heading_at)
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.reduce_while(heading_at, fn {line, i}, start ->
      case String.trim(line) do
        "" -> {:cont, start}
        "---" -> {:cont, i}
        _ -> {:halt, start}
      end
    end)
  end

  defp heading_line?(line), do: String.starts_with?(line, "# ")
  defp heading_text(line), do: String.trim_trailing(line)
  defp fence_line?(line), do: String.starts_with?(String.trim_leading(line), ["```", "~~~"])

  defp split_into_sections(body) do
    parts = Regex.split(~r/(?=^## )/m, body, trim: true)

    Enum.map(parts, fn part ->
      case String.split(part, "\n", parts: 2) do
        [header, rest] -> {String.trim(header), String.trim(rest)}
        [header] -> {String.trim(header), ""}
      end
    end)
  end

  defp bump_version(version) do
    clean = version |> String.replace(~r/-.*$/, "")

    case String.split(clean, ".") do
      [major, minor] ->
        case Integer.parse(minor) do
          {n, _} -> "#{major}.#{n + 1}"
          _ -> "#{major}.1"
        end

      _ ->
        "1.0"
    end
  end

  @spec read_notes(String.t()) :: String.t()
  def read_notes(actor_id) do
    case File.read(notes_path(actor_id)) do
      {:ok, content} -> content
      {:error, _reason} -> ""
    end
  end

  @spec append_note(String.t(), String.t()) :: :ok | {:error, term()}
  def append_note(actor_id, note) when is_binary(note) do
    path = notes_path(actor_id)
    File.mkdir_p!(Path.dirname(path))
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
    File.write(path, "[#{timestamp}] #{note}\n", [:append])
  end

  defp notes_path(actor_id) do
    Path.join([actors_path(), actor_id, "notes.md"])
  end

  defp actors_path do
    writable = Application.get_env(:crane, :writable_actors_path, "/data/actors")

    if File.dir?(writable) do
      writable
    else
      Application.get_env(:crane, :actors_path, "/tmp/crane-actors")
    end
  end
end
