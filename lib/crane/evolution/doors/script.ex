# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Doors.Script do
  @moduledoc """
  Defines the script door of the evolution ledger, which proposes publishing a runnable script
  under an owner's name. It validates the proposed product (name, runtime, source or draft
  file, description, capability phrases, examples, and size limits) and refuses names already
  published with other bytes. It opens a script_publish petition whose rationale is computed
  from the script's bytes, and on a passed petition it publishes the script, claims a mandate,
  and checks the permission gate. It also verifies the published file against its hash and
  reads back run_script tool-call counts over a fixed window.
  - validate/2 checks a proposed script product before anything is opened.
  - open/2 writes a draft if needed and opens the petition.
  - status/1 maps the petition's pipeline state to deciding, passed, rejected, lapsed, or
    held.
  - enact/1 publishes the script after the petition has passed.
  - verify/2 confirms the published bytes match the proposed hash.
  """
  @behaviour Crane.Evolution.Door

  alias Crane.Governance.PipelineServer
  alias Crane.Mandate.{Gate, Petition}
  alias Crane.Scripts
  @max_bytes 256 * 1024
  @facts_lines 60
  @facts_chars 4_000
  @max_capabilities 8
  @phrase_chars 80

  @fields ~s({"door": "script", "name": "word_counts", "runtime": "python", "source": "<the code>", ) <>
            ~s("description": "counts the words in a text file given as the first argument", ) <>
            ~s("capabilities": ["count-words-in-a-file"], "examples": ["how many words are in this file"]})

  @impl true
  def kind, do: "script"

  def example, do: @fields

  @impl true
  def validate(product, ctx) do
    by = Map.fetch!(ctx, :by)
    name = product["name"]
    runtime = product["runtime"] || "python"

    with :ok <- check_name(name),
         :ok <- check_runtime(runtime),
         {:ok, bytes, draft} <- bytes_of(product, by),
         :ok <- check_description(product["description"]),
         {:ok, caps} <- phrases(product["capabilities"], "capabilities", 1),
         {:ok, examples} <- phrases(product["examples"] || [], "examples", 0),
         sha = Scripts.sha256(bytes),
         :ok <- check_declared_sha(product["sha256"], sha, draft),
         {:ok, already} <- check_published(name, by, sha) do
      {:ok,
       %{
         "name" => name,
         "runtime" => runtime,
         "source" => if(draft, do: nil, else: bytes),
         "draft" => draft,
         "sha256" => sha,
         "bytes" => byte_size(bytes),
         "lines" => line_count(bytes),
         "description" => String.trim(product["description"]),
         "capabilities" => caps,
         "examples" => examples,
         "already_published" => already
       }}
    end
  end

  @doc false
  def dry_run(p, _ctx),
    do:
      "would open a script_publish petition for #{p["name"]} (sha256 #{String.slice(p["sha256"], 0, 12)}) before two peers"

  @impl true
  def open(%{"already_published" => true} = p, ctx) do
    {:ok,
     %{
       decision: nil,
       artefact: %{ref: ref(ctx.by, p["name"]), sha256: p["sha256"]},
       note:
         "#{p["name"]} is already published by you with these exact bytes; nothing is opened, and the ledger records it."
     }}
  end

  def open(p, ctx) do
    by = ctx.by
    server = server()

    with {:ok, path} <- write_draft(by, p),
         {:ok, res} <- petition(by, p, ctx, server) do
      skipped = cast_signers(server, res, p, ctx)

      {:ok,
       %{
         decision: %{kind: :pipeline, id: res.pipeline},
         artefact: %{ref: ref(by, p["name"]), sha256: p["sha256"]},
         note:
           "Petition #{res.pipeline} asks #{decider_words(res)} to sign off publishing #{p["name"]} " <>
             "(sha256 #{String.slice(p["sha256"], 0, 12)}, draft #{path}). If they pass it, the runtime publishes it " <>
             "and makes it findable by its capabilities; you do nothing more. evolve action=status shows where it stands." <>
             skipped_words(skipped)
       }}
    end
  end

  @impl true
  def status(%{decision: %{id: pid}}) when is_binary(pid) do
    case PipelineServer.get(server(), pid) do
      %{status: :open} -> :deciding
      %{status: s} when s in [:passed, :overridden] -> :passed
      %{status: :rejected} -> :rejected
      %{status: s} when s in [:withdrawn, :lapsed] -> :lapsed
      nil -> {:held, "petition #{pid} is not on this node's pipeline server"}
      %{status: other} -> {:held, "petition #{pid} is #{other}"}
    end
  catch
    :exit, _ -> {:held, "the pipeline server could not be read"}
  end

  def status(%{decision: nil}), do: :passed

  @impl true
  def enact(%{by: owner, product: p, artefact: %{sha256: sha}} = c) do
    name = p["name"]
    instance = %{"name" => name, "sha256" => sha}

    case Scripts.fetch(owner, name) do
      {:ok, %{sha256: ^sha} = e} ->
        {:ok,
         %{
           "published" => ref(owner, name),
           "path" => e.path,
           "already" => true,
           "admitted_by" => e.admitted_by
         }}

      {:ok, %{sha256: other}} ->
        {:error, {:published_with_other_bytes, other}}

      {:error, :not_found} ->
        with {:ok, pid} <- pipeline_of(c),
             {:ok, mandate} <- claim(pid, owner),
             draft = p["draft"] || draft_path(owner, name, p["runtime"]),
             :ok <- check_draft_sha(draft, sha),
             :ok <- admitted_by_mandate(instance, owner, mandate),
             {:ok, entry} <-
               Scripts.publish(owner, name, draft,
                 channel: nil,
                 runtime: p["runtime"],
                 description: p["description"],
                 capabilities: p["capabilities"],
                 examples: p["examples"]
               ) do
          Gate.complete(Scripts.action(), instance, owner,
            reason: "published by the evolution ledger (#{c.id})"
          )

          {:ok,
           %{
             "published" => ref(owner, name),
             "path" => entry.path,
             "sha256" => entry.sha256,
             "admitted_by" => entry.admitted_by,
             "mandate" => mandate.id
           }}
        end
    end
  end

  @impl true
  def verify(%{by: owner, product: p, artefact: %{sha256: sha}}, _effect) do
    case Scripts.resolve(p["name"], owner) do
      {:ok, %{owner: ^owner, sha256: ^sha, path: path} = e} ->
        case File.read(path) do
          {:ok, bytes} ->
            if Scripts.sha256(bytes) == sha and Scripts.intact?(e),
              do: :ok,
              else: {:error, :published_bytes_differ}

          {:error, r} ->
            {:error, {:published_file_unreadable, r}}
        end

      {:ok, %{owner: o, sha256: s}} ->
        {:error, {:resolves_elsewhere, o, s}}

      other ->
        {:error, {:not_published, other}}
    end
  end

  @impl true
  def readback(%{product: p}) do
    %{
      "metric" => "event_count",
      "event_type" => "tool_call",
      "match" => %{"tool" => "run_script", "params" => %{"name" => p["name"]}},
      "window_days" => 14
    }
  end

  defp check_name(name) do
    if Scripts.valid_name?(name),
      do: :ok,
      else:
        {:error, :schema,
         "name must match [a-z][a-z0-9_-]{1,62} (got #{inspect(name)}). A full script product: " <>
           @fields}
  end

  defp check_runtime(rt) do
    if is_binary(rt) and Map.has_key?(Crane.ScriptRunner.runtimes(), rt),
      do: :ok,
      else:
        {:error, :schema,
         "runtime must be one of #{Enum.join(Map.keys(Crane.ScriptRunner.runtimes()), ", ")} (got #{inspect(rt)})."}
  end

  defp bytes_of(%{"source" => s, "draft" => d}, _by) when is_binary(s) and is_binary(d),
    do:
      {:error, :schema,
       "give either source (the code) or draft (a path under your script-drafts directory), not both."}

  defp bytes_of(%{"source" => s}, _by) when is_binary(s) do
    cond do
      String.trim(s) == "" ->
        {:error, :schema, "source is empty. A full script product: " <> @fields}

      byte_size(s) > @max_bytes ->
        {:error, :schema,
         "source is #{byte_size(s)} bytes; a script is at most #{@max_bytes}. Nothing was cut."}

      true ->
        {:ok, s, nil}
    end
  end

  defp bytes_of(%{"draft" => d}, by) when is_binary(d) do
    dir = Crane.Permissions.Workspace.canonical(Scripts.drafts_dir(by))
    path = Crane.Permissions.Workspace.canonical(d)

    cond do
      not String.starts_with?(path, dir <> "/") ->
        {:error, :schema,
         "draft must be a file under your own drafts directory #{Scripts.drafts_dir(by)}/ (got #{d})."}

      not (regular?(Path.expand(d, "/")) and regular?(path)) ->
        {:error, :schema,
         "draft #{d} is not a regular file in your drafts directory (a link or a directory is refused); write the file itself there."}

      true ->
        case File.read(path) do
          {:ok, bytes} when byte_size(bytes) > @max_bytes ->
            {:error, :schema, "the draft is #{byte_size(bytes)} bytes; at most #{@max_bytes}."}

          {:ok, bytes} ->
            {:ok, bytes, path}

          {:error, r} ->
            {:error, :schema, "the draft #{d} cannot be read (#{inspect(r)})."}
        end
    end
  end

  defp bytes_of(_, _by),
    do:
      {:error, :schema,
       "a script product needs source (the code) or draft (a path). A full script product: " <>
         @fields}

  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  defp check_declared_sha(nil, _sha, _draft), do: :ok
  defp check_declared_sha(sha, sha, _draft), do: :ok

  defp check_declared_sha(declared, sha, draft) when is_binary(draft),
    do:
      {:error, :draft_changed,
       "the draft #{draft} changed since its sha256 was taken: it was #{String.slice(to_string(declared), 0, 12)}, the file now hashes to " <>
         "#{String.slice(sha, 0, 12)}. Nothing was proposed; propose the draft again so its new bytes can be reviewed."}

  defp check_declared_sha(declared, sha, _draft),
    do:
      {:error, :schema,
       "sha256 #{String.slice(to_string(declared), 0, 12)} does not match the source (#{String.slice(sha, 0, 12)}); omit sha256 or send the source it was taken from."}

  defp check_description(d) when is_binary(d) do
    if String.trim(d) == "", do: description_missing(), else: :ok
  end

  defp check_description(_), do: description_missing()

  defp description_missing,
    do:
      {:error, :schema,
       "description is required: one line saying what the script does and what it expects."}

  defp phrases(list, field, min) when is_list(list) do
    clean =
      list
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    cond do
      length(clean) < min ->
        {:error, :schema,
         "#{field} needs at least #{min} short task phrase, e.g. [\"count-words-in-a-file\"]: it is how others find the script."}

      length(clean) > @max_capabilities ->
        {:error, :schema,
         "#{field}: at most #{@max_capabilities} phrases (got #{length(clean)}). Nothing was cut."}

      Enum.any?(clean, &(String.length(&1) > @phrase_chars)) ->
        {:error, :schema, "#{field}: each phrase at most #{@phrase_chars} characters."}

      true ->
        {:ok, clean}
    end
  end

  defp phrases(nil, field, min), do: phrases([], field, min)
  defp phrases(s, field, min) when is_binary(s), do: phrases([s], field, min)
  defp phrases(_, field, _), do: {:error, :schema, "#{field} must be a list of short phrases."}

  defp check_published(name, by, sha) do
    case Enum.filter(Scripts.list(), &(&1.name == name)) do
      [] ->
        {:ok, false}

      entries ->
        mine = Enum.find(entries, &(&1.owner == by))
        others = Enum.reject(entries, &(&1.owner == by or &1.sha256 == sha))

        cond do
          mine && mine.sha256 == sha ->
            {:ok, true}

          mine ->
            {:error, :schema,
             "you already published #{name} with other bytes (sha256 #{String.slice(mine.sha256, 0, 12)}); publications are never overwritten — choose a new name."}

          others != [] ->
            {:error, :schema,
             "#{name} is already published by #{Enum.map_join(others, ", ", & &1.owner)} with other bytes; choose another name " <>
               "(run_script action=list shows what exists)."}

          true ->
            {:ok, false}
        end
    end
  end

  defp line_count(bytes), do: bytes |> String.split("\n") |> length()

  defp write_draft(_by, %{"draft" => d}) when is_binary(d), do: {:ok, d}

  defp write_draft(by, %{"source" => source, "name" => name, "runtime" => rt}) do
    path = draft_path(by, name, rt)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, source) do
      {:ok, path}
    else
      {:error, r} ->
        {:error, :failed,
         "the draft could not be written to #{path} (#{inspect(r)}); nothing was opened."}
    end
  end

  @doc false
  def draft_path(owner, name, runtime) do
    ext =
      Crane.ScriptRunner.runtimes()
      |> Map.fetch!(runtime || "python")
      |> Map.fetch!(:extensions)
      |> List.first()

    Path.join(Scripts.drafts_dir(owner), "#{name}.#{ext}")
  end

  defp petition(by, p, ctx, server) do
    opts =
      [
        rationale: facts(p, ctx),
        cycle: %{type: :action, ref: "evolution:" <> to_string(Map.get(ctx, :change_id))},
        server: server
      ]
      |> then(fn o ->
        case provenance(Map.get(ctx, :job_id)) do
          %{} = prov -> Keyword.put(o, :provenance, prov)
          _ -> o
        end
      end)

    case Petition.open(
           by,
           Scripts.action(),
           %{"name" => p["name"], "sha256" => p["sha256"]},
           opts
         ) do
      {:ok, %{pipeline: pid} = res} when is_binary(pid) ->
        {:ok, res}

      {:ok, other} ->
        {:error, :refused,
         "the script_publish petition did not open a vote (#{inspect(other, limit: 6)}); nothing is waiting."}

      {:error, {:internal_process, _}} ->
        {:error, :refused,
         "no peer electorate could be seated for this script_publish petition, and the operator is not asked for an " <>
           "internal-process sign-off; nothing was opened. Ask peers who work with you to sign off, or propose it from a workshop."}

      {:error, reason} ->
        {:error, :refused,
         "the script_publish petition could not be opened: #{inspect(reason, limit: 6)}."}
    end
  end

  defp provenance(job_id) when is_binary(job_id) do
    Crane.Mandate.Provenance.of_job(job_id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp provenance(_), do: nil

  defp facts(p, ctx) do
    {head, cut?} = head_of(p)

    workshop =
      case Map.get(ctx, :workshop) do
        w when is_binary(w) ->
          "\nWorkshop #{w}: #{length(List.wrap(Map.get(ctx, :signers)))} member(s) reviewed these exact bytes as sound."

        _ ->
          ""
      end

    "Publish #{p["name"]} for #{ctx.by} (evolution change #{Map.get(ctx, :change_id)}). " <>
      "The author says it does: #{String.slice(p["description"], 0, 300)}\n" <>
      "Facts computed from the bytes: runtime #{p["runtime"]}; #{p["lines"]} lines; #{p["bytes"]} bytes; " <>
      "sha256 #{p["sha256"]}; declared capabilities: #{Enum.join(p["capabilities"], ", ")}." <>
      workshop <>
      "\nFirst #{@facts_lines} lines" <>
      if(cut?, do: " (CUT here: the script is longer; the draft holds the rest):", else: ":") <>
      "\n" <> head
  end

  defp head_of(p) do
    bytes = p["source"] || File.read!(p["draft"])
    lines = String.split(bytes, "\n")
    head = lines |> Enum.take(@facts_lines) |> Enum.join("\n")

    {head, chars_cut?} =
      if String.length(head) > @facts_chars,
        do: {String.slice(head, 0, @facts_chars), true},
        else: {head, false}

    {head, chars_cut? or length(lines) > @facts_lines}
  rescue
    _ -> {"(unreadable)", true}
  end

  defp cast_signers(server, res, p, ctx) do
    voters = List.wrap(Map.get(res, :voters))
    reviewed = Map.get(ctx, :expected_sha)

    if is_binary(Map.get(ctx, :workshop)) and is_binary(reviewed),
      do: do_cast_signers(server, res, p, ctx, voters, reviewed),
      else: []
  end

  defp do_cast_signers(server, res, _p, ctx, voters, reviewed) do
    ctx
    |> Map.get(:signers)
    |> List.wrap()
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ctx.by))
    |> Enum.reduce([], fn signer, skipped ->
      if signer in voters do
        review = "workshop review of product sha #{String.slice(reviewed, 0, 12)}"

        try do
          PipelineServer.position(server, res.pipeline, signer, :assent,
            defense: review,
            evidence: %{"review" => review}
          )
        catch
          :exit, _ -> :ok
        end

        skipped
      else
        skipped ++ [signer]
      end
    end)
  end

  defp skipped_words([]), do: ""

  defp skipped_words(s),
    do: " Not seated on the petition, so their review was not cast: #{Enum.join(s, ", ")}."

  defp decider_words(%{electorate: "arbiter", arbiter: a}) when is_binary(a),
    do: "the arbiter #{a}"

  defp decider_words(%{voters: [_ | _] = v, required: n}), do: "#{n} of #{Enum.join(v, ", ")}"
  defp decider_words(_), do: "two peers"

  defp pipeline_of(%{decision: %{id: pid}}) when is_binary(pid), do: {:ok, pid}
  defp pipeline_of(_), do: {:error, :no_petition}

  defp claim(pid, owner) do
    case Petition.claim(pid, owner, server: server()) do
      {:ok, m} ->
        {:ok, m}

      {:error, :already_claimed} ->
        case Petition.claimed_state(pid, owner, server: server()) do
          {:held, m} -> {:ok, m}
          other -> {:error, {:mandate_not_live, other}}
        end

      {:error, reason} ->
        {:error, {:claim_refused, reason}}
    end
  end

  defp check_draft_sha(path, sha) do
    case File.read(path) do
      {:ok, bytes} ->
        if Scripts.sha256(bytes) == sha,
          do: :ok,
          else: {:error, {:draft_changed_since_the_vote, Scripts.sha256(bytes)}}

      {:error, r} ->
        {:error, {:draft_unreadable, r}}
    end
  end

  defp admitted_by_mandate(instance, owner, mandate) do
    case Gate.require(Scripts.action(), instance, owner, record: false, channel: nil) do
      {:ok, {:mandate, %{id: id}}} when id == mandate.id -> :ok
      {:ok, {:mandate, %{source: %{ref: ref}}}} when ref == mandate.source.ref -> :ok
      {:ok, other} -> {:error, {:not_admitted_by_the_petition_mandate, elem(other, 0)}}
      {:error, reason} -> {:error, {:not_admitted, reason}}
    end
  end

  defp ref(owner, name), do: "script:#{owner}/#{name}"

  defp server, do: Application.get_env(:crane, :evolution_pipeline_server, PipelineServer)
end
