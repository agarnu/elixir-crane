# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.GlobalSoul do
  @moduledoc """
  Holds the global soul document, a governance-controlled text that is read through this
  process. The GenServer keeps the current head and its proposals in an ETS table and handles
  amendments through a propose, enact, and withdraw lifecycle. Enactment is checked by a
  permission gate and recorded as events. Reads return the body only when the baked path
  matches the stored head, and sections can be listed and replaced by header.
  - propose/2 opens a proposal with a summary and route, and emits a proposed event.
  - enact/3 admits a proposal through the permission gate and applies the amendment.
  - withdraw/3 lets the original proposer retract an open proposal.
  - body/1 and head/1 read the current document and its metadata.
  - repair/1 checks the stored state and reports whether it was intact or repaired.
  """

  use GenServer
  require Logger

  alias Crane.Auditor.Scope
  alias Crane.Mandate.{Gate, Petition}
  alias Crane.Permissions.ChannelPolicy

  @table :crane_global_soul
  @stream "governance:global_soul"
  @action "global_soul:amend"
  @plane "self-improvement"
  @writable_root "/data/governance/global-soul"
  @legacy_root "/data/global"
  @max_body_bytes 65_536
  @routes ~w(direct plane global)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def action, do: @action

  def plane_id, do: @plane

  def stream, do: @stream

  @spec body(keyword()) :: String.t()
  def body(opts \\ []) do
    case lookup(:head, opts) do
      %{} = head ->
        if baked_path() == head.baked_path do
          verified_body(head)
        else
          legacy_read(baked_path())
        end

      nil ->
        legacy_read(baked_path())
    end
  end

  @spec head(keyword()) :: map() | nil
  def head(opts \\ []) do
    case lookup(:head, opts) do
      %{} = h -> Map.drop(h, [:body, :baked_path, :content, :root, :name])
      nil -> nil
    end
  end

  @spec sections(keyword()) :: [String.t()]
  def sections(opts \\ []), do: body(opts) |> section_headers()

  @spec proposals(keyword()) :: [map()]
  def proposals(opts \\ []) do
    case lookup(:proposals, opts) do
      %{} = m -> m |> Map.values() |> Enum.sort_by(& &1["at"], :desc)
      nil -> []
    end
  end

  @spec proposal(String.t(), keyword()) :: map() | nil
  def proposal(id, opts \\ []) when is_binary(id) do
    case lookup(:proposals, opts) do
      %{} = m -> Map.get(m, id)
      nil -> nil
    end
  end

  @spec propose(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose(attrs, opts \\ []) when is_map(attrs) do
    GenServer.call(server(opts), {:propose, stringify(attrs), opts}, :timer.seconds(30))
  end

  @spec enact(String.t(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def enact(proposal_id, principal, opts \\ []) when is_binary(proposal_id) do
    GenServer.call(server(opts), {:enact, proposal_id, principal, opts}, :timer.seconds(30))
  end

  @spec withdraw(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def withdraw(proposal_id, principal, opts \\ [])
      when is_binary(proposal_id) and is_binary(principal) do
    GenServer.call(server(opts), {:withdraw, proposal_id, principal, opts})
  end

  @spec repair() :: {:ok, :intact | :repaired} | {:error, term()}
  def repair(opts \\ []), do: GenServer.call(server(opts), :repair)

  @spec default_roots() :: [String.t()]
  def default_roots, do: [@writable_root, @legacy_root]

  @spec root() :: String.t() | nil
  def root do
    case Application.get_env(:crane, :global_soul_path) do
      path when is_binary(path) and path != "" -> path
      _ -> if File.dir?("/data"), do: @writable_root, else: nil
    end
  end

  @spec baked_path() :: String.t()
  def baked_path do
    base = Application.get_env(:crane, :actors_path, "/tmp/crane-actors")
    Path.join([Path.dirname(base), "global", "soul.md"])
  end

  def plane_min_roster, do: Application.get_env(:crane, :global_soul_plane_min_roster, 3)

  def global_min_roster,
    do:
      Application.get_env(:crane, :global_soul_global_min_roster, Petition.min_roster_for_vote())

  @spec global_member_ids(map()) :: {:ok, [String.t()]} | {:error, term()}
  def global_member_ids(_descriptor), do: {:ok, members(:global)}

  @spec sha(binary()) :: String.t()
  def sha(content) when is_binary(content),
    do: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

  @spec split(String.t()) :: {map(), String.t()}
  def split(content) when is_binary(content) do
    case Regex.run(~r/\A---\n(.*?)\n---\n(.*)\z/ms, content, capture: :all_but_first) do
      [fm, body] -> {parse_frontmatter(fm), String.trim(body)}
      _ -> {%{}, String.trim(content)}
    end
  end

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    ^table = :ets.new(table, [:named_table, :public, :set, read_concurrency: true])

    root = Keyword.get(opts, :root, root())
    baked = baked_path()

    state = %{
      table: table,
      name: Keyword.get(opts, :name, __MODULE__),
      root: root,
      baked_path: baked,
      ledger: %{"head" => nil, "history" => [], "proposals" => %{}},
      emitter: Keyword.get(opts, :emitter, &Crane.EventLog.append/3)
    }

    state = if root, do: boot_with_root(state), else: boot_baked_only(state)
    {:ok, state}
  end

  @impl true
  def handle_call({:propose, attrs, opts}, _from, state) do
    with {:ok, state} <- ensure_root(state),
         {:ok, proposed_by} <- required(attrs, "proposed_by"),
         {:ok, summary} <- required(attrs, "summary"),
         {:ok, route} <- route_of(attrs),
         {:ok, new_body} <- new_body(attrs, state),
         :ok <- changed?(new_body, state) do
      id =
        "gsp-" <>
          String.slice(
            sha("#{proposed_by}|#{new_body}|#{iso_now()}|#{System.unique_integer()}"),
            0,
            12
          )

      proposal = %{
        "id" => id,
        "body" => new_body,
        "sha" => sha(new_body),
        "summary" => summary,
        "proposed_by" => proposed_by,
        "at" => iso_now(),
        "route" => route,
        "base_version" => current_version(state),
        "status" => "open",
        "pipeline" => nil,
        "electorate" => nil,
        "origin" => origin_of(attrs)
      }

      case open_petition(proposal, opts) do
        {:ok, proposal} ->
          state = put_proposal(state, proposal)
          emit(state, "global_soul_proposed", Map.drop(proposal, ["body"]))
          {:reply, {:ok, proposal}, state}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:enact, proposal_id, principal, opts}, _from, state) do
    channel = Keyword.get(opts, :channel)

    with {:ok, state} <- ensure_root(state),
         {:ok, proposal} <- open_proposal(state, proposal_id),
         :ok <- channel_honours_mandates(channel),
         :ok <- maybe_claim(proposal, principal, opts),
         {:ok, admission} <- admit(proposal, principal, channel, opts) do
      {state, record} = apply_amendment(state, proposal, principal, admission)
      Gate.complete(@action, %{"proposal" => proposal["id"]}, principal)
      {:reply, {:ok, record}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:withdraw, proposal_id, principal, opts}, _from, state) do
    with {:ok, proposal} <- open_proposal(state, proposal_id),
         :ok <-
           if(proposal["proposed_by"] == principal, do: :ok, else: {:error, :not_the_proposer}) do
      if is_binary(proposal["pipeline"]) do
        _ =
          safe(fn ->
            Petition.withdraw(proposal["pipeline"], principal,
              server: Keyword.get(opts, :server, Crane.Governance.PipelineServer),
              self_only: true
            )
          end)
      end

      proposal = Map.merge(proposal, %{"status" => "withdrawn", "closed_at" => iso_now()})
      state = put_proposal(state, proposal)
      emit(state, "global_soul_proposal_withdrawn", Map.drop(proposal, ["body"]))
      {:reply, {:ok, proposal}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:repair, _from, %{root: nil} = state),
    do: {:reply, {:error, :no_writable_root}, state}

  def handle_call(:repair, _from, state) do
    {:reply, verify_or_repair(state), state}
  end

  defp boot_baked_only(state) do
    {fm, body} = read_baked(state.baked_path)

    content =
      case File.read(state.baked_path) do
        {:ok, c} -> c
        _ -> ""
      end

    head = head_record(version_of(fm), content, body, "baked", "image", nil)
    put_head(state, head)
  end

  defp boot_with_root(state) do
    File.mkdir_p!(versions_dir(state))
    ledger = load_ledger(state)
    state = %{state | ledger: ledger}
    {fm, baked_body} = read_baked(state.baked_path)

    baked_content =
      case File.read(state.baked_path) do
        {:ok, c} -> c
        _ -> nil
      end

    baked_version = version_of(fm)

    cond do
      is_nil(ledger["head"]) ->
        head =
          head_record(baked_version, baked_content || "", baked_body, "baked_seed", "image", nil)

        state = write_version!(state, head)
        state = commit_head(state, head, %{})

        Logger.info(
          "[global_soul] seeded v#{head.version} from #{state.baked_path} into #{state.root}"
        )

        state

      is_binary(baked_content) and baked_version > ledger["head"]["version"] ->
        head =
          head_record(baked_version, baked_content, baked_body, "operator_rebuild", "image", nil)

        state = write_version!(state, head)
        state = commit_head(state, head, %{"superseded" => ledger["head"]["version"]})

        emit(
          state,
          "global_soul_amended",
          public_head(head) |> Map.put("superseded", ledger["head"]["version"])
        )

        Logger.info(
          "[global_soul] adopted baked v#{head.version} over governed v#{ledger["head"]["version"]} (operator_rebuild)"
        )

        state

      true ->
        head = head_from_ledger(state, ledger["head"])
        state = put_head(state, head)
        _ = verify_or_repair(state)
        state
    end
  end

  defp head_record(version, content, body, route, by, proposal) do
    %{
      version: version,
      sha: sha(content),
      content: content,
      body: body,
      at: iso_now(),
      route: route,
      by: by,
      proposal: proposal,
      admission: nil
    }
  end

  defp head_from_ledger(state, h) do
    content =
      case File.read(version_path(state, h["version"])) do
        {:ok, c} when is_binary(c) -> if sha(c) == h["sha"], do: c, else: h["content"]
        _ -> h["content"]
      end

    {_fm, body} = split(content || "")

    %{
      version: h["version"],
      sha: h["sha"],
      content: content || "",
      body: body,
      at: h["at"],
      route: h["route"],
      by: h["by"],
      proposal: h["proposal"],
      admission: h["admission"]
    }
  end

  defp origin_of(attrs) do
    case Map.get(attrs, "origin") do
      %{} = o -> Map.new(o, fn {k, v} -> {to_string(k), v} end)
      _ -> nil
    end
  end

  defp route_of(attrs) do
    case Map.get(attrs, "route", "direct") do
      r when r in @routes -> {:ok, r}
      other -> {:error, {:unknown_route, other}}
    end
  end

  defp new_body(attrs, state) do
    current = current_body(state)

    cond do
      is_binary(attrs["body"]) ->
        check_body(String.trim(attrs["body"]))

      is_binary(attrs["section"]) and is_binary(attrs["content"]) ->
        section = String.trim(attrs["section"])

        if section in section_headers(current) do
          check_body(replace_section(current, section, String.trim(attrs["content"])))
        else
          {:error, {:section_not_found, section}}
        end

      true ->
        {:error, {:missing_field, "body or section+content"}}
    end
  end

  defp check_body(""), do: {:error, :empty_body}
  defp check_body(b) when byte_size(b) > @max_body_bytes, do: {:error, {:too_large, byte_size(b)}}
  defp check_body(b), do: {:ok, b}

  defp changed?(new_body, state) do
    if new_body == current_body(state), do: {:error, :no_change}, else: :ok
  end

  defp open_petition(%{"route" => "direct"} = proposal, _opts), do: {:ok, proposal}

  defp open_petition(%{"route" => route} = proposal, opts) do
    holder = proposal["proposed_by"]

    {electorate, source, min, resolver} =
      case route do
        "plane" -> {members({:plane, @plane}), "plane:" <> @plane, plane_min_roster(), nil}
        "global" -> {members(:global), "global", global_min_roster(), "global_members"}
      end

    petition_opts =
      [
        electorate: List.delete(electorate, holder),
        roster_source: source,
        resolver: resolver,
        min_roster: min,
        route: route,
        plane_id: if(route == "plane", do: @plane, else: nil),
        cycle: %{type: :action, ref: proposal["id"]},
        ttl_seconds: Application.get_env(:crane, :global_soul_mandate_ttl_seconds, 24 * 3600),
        rationale: "global soul amendment #{proposal["id"]}: #{proposal["summary"]}"
      ] ++ Keyword.take(opts, [:server, :depth])

    case Petition.open(holder, @action, %{"proposal" => proposal["id"]}, petition_opts) do
      {:ok, %{pipeline: pipeline} = result} when is_binary(pipeline) ->
        {:ok,
         Map.merge(proposal, %{
           "pipeline" => pipeline,
           "electorate" => result.electorate,
           "required" => result.required,
           "voters" => result.voters,
           "arbiter" => result.arbiter,
           "roster_source" => source
         })}

      {:ok, other} ->
        {:error, {:unexpected_petition_result, other}}

      {:error, _} = err ->
        err
    end
  end

  defp members(scope) do
    Scope.members(scope)
  rescue
    e ->
      Crane.FailSoft.record("global_soul.members", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("global_soul.members", {:exit, reason})
      []
  end

  defp open_proposal(state, id) do
    case Map.get(state.ledger["proposals"], id) do
      %{"status" => "open"} = p -> {:ok, p}
      %{"status" => status} -> {:error, {:not_open, status}}
      nil -> {:error, :not_found}
    end
  end

  defp channel_honours_mandates(channel) do
    cond do
      channel in ChannelPolicy.internal_channels() -> :ok
      match?(%{mandates: true}, Map.get(ChannelPolicy.profiles(), channel)) -> :ok
      true -> {:error, {:channel_refused, channel}}
    end
  end

  defp maybe_claim(%{"pipeline" => pipeline, "proposed_by" => holder}, principal, opts)
       when is_binary(pipeline) and holder == principal do
    server = Keyword.get(opts, :server, Crane.Governance.PipelineServer)

    case Crane.Governance.PipelineServer.get(server, pipeline) do
      %{status: :passed, enacted_at: nil} ->
        case Petition.claim(pipeline, principal, Keyword.take(opts, [:server])) do
          {:ok, _mandate} -> :ok
          {:error, reason} -> {:error, {:claim_failed, reason}}
        end

      _ ->
        :ok
    end
  end

  defp maybe_claim(_proposal, _principal, _opts), do: :ok

  defp admit(proposal, principal, channel, _opts) do
    instance = %{"proposal" => proposal["id"]}
    internal? = channel in ChannelPolicy.internal_channels()

    case Gate.require(@action, instance, principal, record: false, channel: channel) do
      {:ok, {:authority, _}} when not internal? ->
        {:error, {:authority_not_on_channel, channel}}

      {:ok, _probe} ->
        Gate.require(@action, instance, principal,
          record: true,
          channel: channel,
          context: %{proposal: proposal["id"], summary: proposal["summary"]}
        )

      {:error, _} = err ->
        err
    end
  end

  defp apply_amendment(state, proposal, principal, admission) do
    version = current_version(state) + 1
    route = route_name(admission)
    admission_ref = admission_ref(admission)

    fm =
      [
        {"version", version},
        {"updated_at", ~s("#{iso_now()}")},
        {"protected", "true"},
        {"amended_by", ~s("#{principal}")},
        {"amendment_route", ~s("#{route}")},
        {"amendment_admission", ~s("#{admission_ref}")},
        {"proposal", ~s("#{proposal["id"]}")}
      ]
      |> Enum.map(fn {k, v} -> "#{k}: #{v}" end)
      |> Enum.join("\n")

    content = "---\n#{fm}\n---\n\n#{proposal["body"]}\n"

    head = %{
      version: version,
      sha: sha(content),
      content: content,
      body: proposal["body"],
      at: iso_now(),
      route: route,
      by: principal,
      proposal: proposal["id"],
      admission: admission_ref
    }

    state = write_version!(state, head)
    state = commit_head(state, head, %{})

    closed =
      Map.merge(proposal, %{
        "status" => "enacted",
        "enacted_at" => head.at,
        "enacted_by" => principal,
        "version" => version,
        "admission" => admission_ref
      })

    state = put_proposal(state, closed)

    record =
      public_head(head)
      |> Map.put("summary", proposal["summary"])
      |> Map.put("origin", proposal["origin"])

    emit(state, "global_soul_amended", record)

    Logger.info(
      "[global_soul] v#{version} enacted by #{principal} via #{route} (#{admission_ref}), proposal #{proposal["id"]}"
    )

    {state, %{version: version, sha: head.sha, admission: admission_ref, route: route}}
  end

  defp route_name({:mandate, _}), do: "mandate"
  defp route_name({:privilege, _}), do: "privilege"
  defp route_name({:authority, _}), do: "authority"
  defp route_name(_), do: "unknown"

  defp admission_ref({:mandate, %{id: id}}), do: "mandate:#{id}"
  defp admission_ref({:privilege, %{id: id}}), do: "privilege:#{id}"
  defp admission_ref({:authority, p}), do: "authority:#{p}"
  defp admission_ref(other), do: inspect(other)
  defp verified_body(%{root: nil} = head), do: head.body

  defp verified_body(head) do
    case File.read(Path.join(head.root, "soul.md")) do
      {:ok, content} ->
        if sha(content) == head.sha do
          head.body
        else
          _ = safe(fn -> GenServer.call(head.name, :repair, :timer.seconds(10)) end)
          head.body
        end

      {:error, _} ->
        _ = safe(fn -> GenServer.call(head.name, :repair, :timer.seconds(10)) end)
        head.body
    end
  end

  defp verify_or_repair(%{root: root} = state) when is_binary(root) do
    head = lookup_in(state.table, :head)
    live = live_path(state)

    case File.read(live) do
      {:ok, content} when is_binary(content) ->
        if sha(content) == head.sha do
          {:ok, :intact}
        else
          evidence = Path.join(versions_dir(state), "tampered-#{ts_slug()}.md")
          File.write!(evidence, content)
          atomic_write!(live, head.content)

          payload = %{
            "version" => head.version,
            "expected_sha" => head.sha,
            "found_sha" => sha(content),
            "evidence" => evidence,
            "at" => iso_now()
          }

          emit(state, "global_soul_tampered", payload)

          Logger.error(
            "[global_soul] live text did not match head v#{head.version} — restored; evidence at #{evidence}"
          )

          raise_board_item(payload)
          {:ok, :repaired}
        end

      {:error, :enoent} ->
        atomic_write!(live, head.content)

        emit(state, "global_soul_tampered", %{
          "version" => head.version,
          "expected_sha" => head.sha,
          "found_sha" => nil,
          "at" => iso_now()
        })

        Logger.error("[global_soul] live text was missing — restored v#{head.version}")
        {:ok, :repaired}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp raise_board_item(payload) do
    if Application.get_env(:crane, :global_soul_board_items, true) do
      safe(fn ->
        Crane.AddressBoard.create(%{
          "title" => "Global soul changed behind the gate (restored v#{payload["version"]})",
          "role" => "user",
          "channel" => "cron",
          "status" => "pending",
          "priority" => "high",
          "source_id" => "global-soul-tamper:#{payload["found_sha"] || "missing"}",
          "context" =>
            "The live global soul's sha #{payload["found_sha"] || "(file missing)"} did not match the ledger head " <>
              "#{payload["expected_sha"]}. It was restored from the ledger; the found text is kept at #{payload["evidence"] || "(none)"}. " <>
              "Only global_soul:amend may change this file.",
          "next_step" =>
            "Find the writer (shell_exec / file_write / a host edit) — see the governance:global_soul stream.",
          "tags" => ["crane", "governance", "global-soul", "security"]
        })
      end)
    end
  end

  defp ensure_root(%{root: nil}), do: {:error, :no_writable_root}
  defp ensure_root(state), do: {:ok, state}

  defp live_path(state), do: Path.join(state.root, "soul.md")
  defp versions_dir(state), do: Path.join(state.root, "versions")
  defp version_path(state, v), do: Path.join(versions_dir(state), "v#{v}.md")
  defp ledger_path(state), do: Path.join(state.root, "ledger.json")

  defp write_version!(state, head) do
    File.mkdir_p!(versions_dir(state))
    atomic_write!(version_path(state, head.version), head.content)
    atomic_write!(live_path(state), head.content)
    state
  end

  defp commit_head(state, head, extra) do
    record = Map.merge(ledger_head(head), extra)

    ledger =
      state.ledger
      |> Map.put("head", record)
      |> Map.update("history", [record], fn h -> [Map.drop(record, ["content"]) | h] end)

    state = %{state | ledger: ledger}
    persist_ledger!(state)
    put_head(state, head)
  end

  defp ledger_head(head) do
    %{
      "version" => head.version,
      "sha" => head.sha,
      "content" => head.content,
      "at" => head.at,
      "route" => head.route,
      "by" => head.by,
      "proposal" => head.proposal,
      "admission" => head.admission
    }
  end

  defp public_head(head), do: head |> ledger_head() |> Map.drop(["content"])

  defp put_head(state, head) do
    record =
      head
      |> Map.put(:baked_path, state.baked_path)
      |> Map.put(:root, state.root)
      |> Map.put(:name, state.name)

    :ets.insert(state.table, {:head, record})
    state
  end

  defp put_proposal(state, proposal) do
    proposals = Map.put(state.ledger["proposals"], proposal["id"], proposal)
    state = %{state | ledger: Map.put(state.ledger, "proposals", proposals)}
    :ets.insert(state.table, {:proposals, proposals})
    if state.root, do: persist_ledger!(state)
    state
  end

  defp load_ledger(state) do
    with {:ok, raw} <- File.read(ledger_path(state)),
         {:ok, %{} = parsed} <- Jason.decode(raw) do
      proposals = parsed["proposals"] || %{}
      :ets.insert(state.table, {:proposals, proposals})
      %{"head" => parsed["head"], "history" => parsed["history"] || [], "proposals" => proposals}
    else
      {:error, :enoent} ->
        %{"head" => nil, "history" => [], "proposals" => %{}}

      other ->
        Logger.error(
          "[global_soul] ledger unreadable (#{inspect(other)}) — treating as first boot"
        )

        %{"head" => nil, "history" => [], "proposals" => %{}}
    end
  end

  defp persist_ledger!(state) do
    atomic_write!(ledger_path(state), Jason.encode!(state.ledger, pretty: true) <> "\n")
  end

  defp atomic_write!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".tmp.#{System.unique_integer([:positive])}"

    try do
      File.write!(tmp, content)
      File.rename!(tmp, path)
    after
      File.rm(tmp)
    end
  end

  defp read_baked(path) do
    case File.read(path) do
      {:ok, content} -> split(content)
      {:error, _} -> {%{}, ""}
    end
  end

  defp legacy_read(path) do
    case File.read(path) do
      {:ok, content} ->
        case Regex.run(~r/\A---\n.*?\n---\n(.*)\z/ms, content, capture: :all_but_first) do
          [body] -> String.trim(body)
          _ -> ""
        end

      {:error, _} ->
        ""
    end
  end

  defp current_body(state) do
    case lookup_in(state.table, :head) do
      %{body: b} -> b
      _ -> ""
    end
  end

  defp current_version(state) do
    case lookup_in(state.table, :head) do
      %{version: v} -> v
      _ -> 0
    end
  end

  defp version_of(fm) do
    case Map.get(fm, "version") do
      v when is_integer(v) ->
        v

      v when is_binary(v) ->
        case Integer.parse(v) do
          {n, _} -> n
          _ -> 0
        end

      _ ->
        0
    end
  end

  defp parse_frontmatter(fm) do
    fm
    |> String.split("\n")
    |> Enum.reduce(%{}, fn line, acc ->
      case Regex.run(~r/\A([A-Za-z_][\w-]*):\s*(.*)\z/, line) do
        [_, k, v] -> Map.put(acc, k, unquote_value(String.trim(v)))
        _ -> acc
      end
    end)
  end

  defp unquote_value(v) do
    cond do
      Regex.match?(~r/\A-?\d+\z/, v) -> String.to_integer(v)
      Regex.match?(~r/\A".*"\z/, v) -> String.slice(v, 1..-2//1)
      true -> v
    end
  end

  @doc false
  def section_headers(body) when is_binary(body) do
    Regex.scan(~r/^(##\s+.+?)\s*$/m, body, capture: :all_but_first) |> List.flatten()
  end

  @doc false
  def replace_section(body, header, content) when is_binary(body) do
    lines = String.split(body, "\n")

    case Enum.find_index(lines, &(String.trim(&1) == header)) do
      nil ->
        body

      start ->
        rest = Enum.drop(lines, start + 1)
        stop = Enum.find_index(rest, &Regex.match?(~r/^##\s+/, &1)) || length(rest)
        before = Enum.take(lines, start)
        after_lines = Enum.drop(rest, stop)

        (before ++ [header, "", content, ""] ++ after_lines)
        |> Enum.join("\n")
        |> String.replace(~r/\n{3,}/, "\n\n")
        |> String.trim()
    end
  end

  defp lookup(key, opts), do: lookup_in(Keyword.get(opts, :table, @table), key)

  defp lookup_in(table, key) do
    case :ets.lookup(table, key) do
      [{^key, v}] -> v
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp emit(%{emitter: emit}, type, payload) when is_function(emit, 3) do
    safe(fn -> emit.(@stream, type, payload) end)
    :ok
  end

  defp emit(_state, _type, _payload), do: :ok

  defp server(opts), do: Keyword.get(opts, :name, __MODULE__)

  defp required(attrs, key) do
    case Map.get(attrs, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, {:missing_field, key}}
    end
  end

  defp stringify(attrs), do: Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

  defp iso_now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp ts_slug,
    do: DateTime.utc_now() |> DateTime.to_iso8601(:basic) |> String.replace(~r/[^0-9TZ]/, "")

  defp safe(fun) do
    fun.()
  rescue
    e -> {:error, e}
  catch
    :exit, r -> {:error, {:exit, r}}
  end
end
