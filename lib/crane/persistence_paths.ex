# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PersistencePaths do
  @moduledoc """
  Registry and health check for the on-disk stores the application writes. It lists each
  configurable store with its default path, backing kind (file only, event replay, or working
  data), and a description of what it holds. For each store, the audit reports whether the
  path is configured, lies on a real mount, and is writable by this process. File-only stores
  that are unmounted are flagged at risk, and unwritable stores are flagged as blocked.
  Writability is checked with a probe that removes its own temporary file, and mount coverage
  is read from the kernel mount table, ignoring tmpfs and ramfs mounts.
  - stores/0 returns the registry
  - audit/1 returns one entry per store
  - summary/1 returns counts plus the at-risk and unwritable lists
  - log_audit/1 logs the findings and returns the at-risk entries
  - mounted?/2 tests whether a path is covered by a mount
  """

  require Logger

  @type backing :: :file_only | :event_replay | :working_data

  @type entry :: %{
          key: atom(),
          path: String.t() | nil,
          configured?: boolean(),
          mounted?: boolean(),
          backing: backing(),
          at_risk?: boolean(),
          writable?: boolean(),
          write_error: term() | nil,
          blocked?: boolean(),
          what: String.t()
        }
  @stores [
    %{
      key: :planes_path,
      default: "/data/planes.json",
      backing: :file_only,
      what: "plane records + dissolution governance state"
    },
    %{
      key: :initiatives_path,
      default: "/data/initiatives.json",
      backing: :file_only,
      what: "governance initiatives"
    },
    %{
      key: :self_fingerprint_path,
      default: "/data/reflexion/self_fingerprint.json",
      backing: :file_only,
      what: "the previous boot's code fingerprint (self-knowledge drift: what changed about me)"
    },
    %{
      key: :blackboard_path,
      default: "/data/blackboard.json",
      backing: :file_only,
      what: "address board / blackboard"
    },
    %{
      key: :global_soul_path,
      default: "/data/governance/global-soul",
      backing: :file_only,
      what:
        "the governed global soul (Crane.GlobalSoul): ledger + every enacted version. The " <>
          "governance:global_soul stream records amendments WITHOUT their text, so nothing can " <>
          "replay it, so this directory must be on a mounted volume"
    },
    %{
      key: :eventlog_fallback_path,
      default: "/data/eventlog_fallback.ndjson",
      backing: :file_only,
      what: "events buffered during a Postgres outage (bounded, drains on recovery)"
    },
    %{
      key: :pipeline_path,
      default: "/data/governance/pipelines.json",
      backing: :event_replay,
      what: "open governance pipelines (durable stream is the recovery floor)"
    },
    %{
      key: :context_history_path,
      default: "/data/context-history",
      backing: :file_only,
      what: "Layer 2 warm context history"
    },
    %{
      key: :conversation_history_path,
      default: "/data/context-history/conversations",
      backing: :file_only,
      what:
        "per-sender chat transcripts — the file IS the memory, nothing replays it"
    },
    %{
      key: :actor_notebook_path,
      default: "/data/actors",
      backing: :file_only,
      what:
        "per-actor notebooks (Crane.ActorNotebook, <id>/notebook.jsonl) — the file IS the actor's memory"
    },
    %{
      key: :priors_path,
      default: "/data/reflexion/priors.jsonl",
      backing: :file_only,
      write: :append,
      what:
        "the priors store's runtime half (Crane.Priors, POST /priors): corrections and learned " <>
          "knowledge offered to every job by relevance; the baked seed is in the release, these " <>
          "ops (adds, retractions) exist nowhere else"
    },
    %{
      key: :reflexion_tags_path,
      default: "/data/reflexion/principle-tags.jsonl",
      backing: :file_only,
      write: :append,
      what:
        "the tags on reflexion lessons (Crane.Reflexion.LessonTags): under litigation, partially " <>
          "disproven, candidate for removal, each with its reason and where the evidence is; shown " <>
          "to every job the lesson is offered to, and written nowhere else"
    },
    %{
      key: :priors_evidence_path,
      default: "/data/reflexion/priors-evidence.jsonl",
      backing: :file_only,
      write: :append,
      what:
        "the evidence untested priors gather (Crane.Priors.Evidence): one row per job a " <>
          "crane-written prior was shown to, and the operator's restatements — what decides when it " <>
          "comes back for validation"
    },
    %{
      key: :actor_bulletin_path,
      default: "/data/actors",
      backing: :file_only,
      what:
        "per-actor bulletin boards (Crane.ActorBulletin, <owner>/bulletin.jsonl) — messages other " <>
          "actors left; the bulletin:<owner> event stream mirrors them but the file is what is read"
    },
    %{
      key: :auditor_path,
      default: "/data/auditor",
      backing: :event_replay,
      what:
        "auditor layer (Crane.Auditor): private deliberation transcripts + published reports. " <>
          "The public half is also on the auditor:public / auditor:reports event streams, which is " <>
          "the recovery floor; the private transcripts have no other copy"
    },
    %{
      key: :audit_path,
      default: "/data/audit",
      backing: :file_only,
      write: :append,
      what: "append-only audit NDJSON"
    },
    %{
      key: :connector_error_log_dir,
      default: "/data/connector-errors",
      backing: :file_only,
      what:
        "raw connector errors (Crane.Connectors.ErrorLog). They are mirrored to connector:errors, but " <>
          "this NDJSON exists for when the event store IS the connector that failed, and in " <>
          "that case it is the only copy"
    },
    %{
      key: :context_capsule_dir,
      default: "/data/capsules",
      backing: :file_only,
      what: "context capsules written by the context_capsule tool. The file IS the capsule"
    },
    %{
      key: :channel_inbox_path,
      default: "/data/channel-inbox",
      backing: :working_data,
      what: "downloaded channel attachments"
    }
  ]

  @spec stores() :: [map()]
  def stores, do: @stores

  @spec audit(keyword()) :: [entry()]
  def audit(opts \\ []) do
    mountpoints = Keyword.get_lazy(opts, :mountpoints, &mountpoints/0)

    probe = Keyword.get(opts, :probe_fn, &probe_write/2)

    Enum.map(@stores, fn store ->
      path = Application.get_env(:crane, store.key, store.default)
      configured? = is_binary(path)
      mounted? = configured? and covered_by_mount?(path, mountpoints)
      write = Map.get(store, :write, :rename)

      writable =
        if configured? do
          case safe_probe(probe, path, write) do
            :ok -> :ok
            {:error, reason} -> {:error, reason}
          end
        else
          nil
        end

      %{
        key: store.key,
        path: path,
        configured?: configured?,
        mounted?: mounted?,
        backing: store.backing,
        at_risk?: configured? and not mounted? and store.backing == :file_only,
        writable?: writable == :ok,
        write_error:
          case writable do
            {:error, r} -> r
            _ -> nil
          end,
        blocked?: configured? and match?({:error, _}, writable),
        what: store.what
      }
    end)
  end

  @spec blocked(keyword()) :: [entry()]
  def blocked(opts \\ []), do: Enum.filter(audit(opts), & &1.blocked?)

  @spec at_risk(keyword()) :: [entry()]
  def at_risk(opts \\ []), do: Enum.filter(audit(opts), & &1.at_risk?)

  @spec summary(keyword()) :: map()
  def summary(opts \\ []) do
    entries = audit(opts)
    risky = Enum.filter(entries, & &1.at_risk?)

    blocked = Enum.filter(entries, & &1.blocked?)

    not_persistent =
      Enum.filter(entries, &(&1.configured? and not &1.mounted? and &1.backing != :working_data))

    %{
      ok: not_persistent == [] and blocked == [],
      not_persistent: Enum.map(not_persistent, & &1.key),
      stores: length(entries),
      mounted: Enum.count(entries, & &1.mounted?),
      unconfigured: Enum.count(entries, &(not &1.configured?)),
      at_risk: Enum.map(risky, fn e -> %{key: e.key, path: e.path, what: e.what} end),
      unwritable:
        Enum.map(blocked, fn e ->
          %{key: e.key, path: e.path, error: inspect(e.write_error), what: e.what}
        end)
    }
  end

  @spec log_audit(keyword()) :: [entry()]
  def log_audit(opts \\ []) do
    entries = audit(opts)
    risky = Enum.filter(entries, & &1.at_risk?)
    blocked = Enum.filter(entries, & &1.blocked?)

    case risky do
      [] ->
        Logger.info("[persistence] all configured file-backed stores are on real mounts")

      _ ->
        Enum.each(risky, fn e ->
          Logger.warning(
            "[persistence] #{e.key} -> #{e.path} is NOT on a mount: writes go to the " <>
              "container's writable layer and are LOST on container recreation (#{e.what})"
          )
        end)
    end

    Enum.each(blocked, fn e ->
      Logger.warning(
        "[persistence] #{e.key} -> #{e.path} is NOT WRITABLE by this process " <>
          "(#{inspect(e.write_error)}): every write will fail and be rescued by its owner — " <>
          "state is lost as silently as on an unmounted path. Usually the host directory's " <>
          "owner or mode (#{e.what})"
      )
    end)

    risky
  end

  @spec probe_write(String.t(), :rename | :append) :: :ok | {:error, term()}
  def probe_write(path, write \\ :rename) when is_binary(path) do
    case {write, File.regular?(path)} do
      {:append, true} ->
        case File.open(path, [:append]) do
          {:ok, io} ->
            File.close(io)
            :ok

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        dir = if File.dir?(path), do: path, else: Path.dirname(path)
        dir_probe(nearest_existing_ancestor(dir))
    end
  end

  defp nearest_existing_ancestor(dir) do
    cond do
      File.dir?(dir) -> dir
      dir in ["/", ".", ""] -> dir
      true -> nearest_existing_ancestor(Path.dirname(dir))
    end
  end

  defp dir_probe(dir) do
    probe =
      Path.join(
        dir,
        ".crane-write-probe-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
      )

    case File.write(probe, "") do
      :ok ->
        File.rm(probe)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp safe_probe(probe, path, write) do
    probe.(path, write)
  rescue
    e -> {:error, {:probe_crashed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:probe_crashed, {kind, reason}}}
  end

  @spec mountpoints() :: [String.t()]
  def mountpoints do
    case File.read("/proc/self/mountinfo") do
      {:ok, contents} -> parse_mountinfo(contents)
      {:error, _} -> []
    end
  end

  @volatile_fstypes ~w(tmpfs ramfs)

  @doc false
  def parse_mountinfo(contents) do
    contents
    |> String.split("\n", trim: true)
    |> Enum.flat_map(&parse_mountinfo_line/1)
  end

  defp parse_mountinfo_line(line) do
    fstype =
      case String.split(line, " - ", parts: 2) do
        [_, rest] -> rest |> String.split(" ") |> List.first()
        _ -> nil
      end

    case String.split(line, " ") do
      [_id, _parent, _dev, _root, mountpoint | _] when fstype not in @volatile_fstypes ->
        [unescape(mountpoint)]

      _ ->
        []
    end
  end

  defp unescape(path) do
    path
    |> String.replace("\\040", " ")
    |> String.replace("\\011", "\t")
    |> String.replace("\\012", "\n")
    |> String.replace("\\134", "\\")
  end

  @spec mounted?(String.t(), keyword()) :: boolean()
  def mounted?(path, opts \\ []) when is_binary(path) do
    covered_by_mount?(path, Keyword.get_lazy(opts, :mountpoints, &mountpoints/0))
  end

  defp covered_by_mount?(path, mountpoints) do
    normalized = Path.expand(path)

    Enum.any?(mountpoints, fn mp ->
      mp != "/" and (normalized == mp or String.starts_with?(normalized, mp <> "/"))
    end)
  end
end
