# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions.Reach do
  @moduledoc """
  Declares the reach classes that tools and capabilities carry, and the tier each class sits
  at: open, append, trusted, or locked, in ascending order of required authority. It owns the
  classification table, with a description for each class, and the queries built on it:
  looking up a class's tier, taking the highest tier across a set of classes, checking a tier
  against a ceiling, and reporting whether a set of classes may be auto-granted. Unknown
  classes resolve to locked in tier_of and fail validation.
  - classes/0 and classes_in_tier/1 list the table
  - tier_of/1 and tier/1 resolve one class or the maximum tier over a list
  - within?/2 compares a tier against a ceiling using rank/1
  - auto_grant?/1 is false when any class sets auto_grant to false
  - validate/1 rejects class names missing from the table
  """

  @tiers [:open, :append, :trusted, :locked]

  @classes %{
    pure: %{tier: :open, doc: "pure computation over its own params"},
    eventlog_append: %{tier: :open, doc: "appends to an EventLog stream (audit/progress records)"},
    llm_local: %{
      tier: :open,
      doc: "spends local LLM inference through LlmAdapter / the local backends"
    },
    llm_routed: %{
      tier: :open,
      doc:
        "spends one bounded, tool-free LLM completion on whichever backend Crane.Routing has chosen " <>
          "for this deployment (local backend or the metered vendor chain): the job's own route, model " <>
          "draw and budget gates; never a pinned model or profile"
    },
    delegation: %{
      tier: :open,
      doc: "enqueues a sub-job (inherits the caller's channel and its gates)"
    },
    runtime_build: %{
      tier: :open,
      doc:
        "starts one bounded runtime build job (a template build by the graph author, on the author's own " <>
          "channel and grant) and holds the call for it; not a sub-job of the caller, no fan-out"
    },
    registry_read: %{tier: :open, doc: "reads the actor/tool directory"},
    test_fixture: %{
      tier: :open,
      auto_grant: false,
      doc: "fault-injection test tool; no caller-facing value"
    },
    actor_notebook_read: %{
      tier: :open,
      doc:
        "READS any actor's notebook (Crane.ActorNotebook entries/open/stats/block) without mutating " <>
          "it. Open because the global soul already says an actor may read any soul.md and may not edit " <>
          "another's, and a notebook is the same shape of thing. Separate from :actor_notebook so the " <>
          "WRITE half keeps its :append tier while the read half carries no gate at all"
    },
    actor_bulletin_read: %{
      tier: :open,
      doc:
        "READS any actor's bulletin board (Crane.ActorBulletin entries/open/between/stats/block) " <>
          "without mutating it. Open for the same reason :actor_notebook_read is (the global soul's " <>
          "\"you may read any soul.md\"), and a fortiori: a bulletin board is BY DEFINITION a surface " <>
          "an actor exposes to others, so a narrower read rule than the notebook's would be incoherent"
    },
    improvement_read: %{
      tier: :open,
      doc:
        "READS the self-improvement plane's own task queue (Crane.Improvement.CuriosityLoop topics: " <>
          "what is open, in flight, resolved) without changing it. Open for the same reason " <>
          ":actor_notebook_read and :governance_read are: seeing what work is queued is not doing it, " <>
          "and without it crane cannot answer \"what self-improvement topics are open\" and tends to " <>
          "confabulate a remedy instead"
    },
    board_read: %{
      tier: :open,
      doc:
        "READS coordination-blackboard items (Crane.AddressBoard get/all/all_pending/for_addressee) " <>
          "without changing them. A lookup into one bounded store: no caller-supplied id or name can " <>
          "reach anything but the board's own live, unexpired items"
    },
    board_write: %{
      tier: :append,
      doc: "creates :drafting initiatives / AddressBoard items — visible, declinable, append-only"
    },
    soul_adoption: %{
      tier: :append,
      doc:
        "brings an ALREADY-STAGED upstream version of a soul.md live (Crane.SoulUpstream.adopt/4). " <>
          "Not :soul_mutation: the text was authored upstream (priv/ or an engineer push), never by the " <>
          "adopting model; every runtime-owned frontmatter field (bonds, tutor, agency, status, " <>
          "tallies, store ownership) is kept from the live stable; `id`/`module` are immutable through " <>
          "the merge; SkillGuard scans the bytes; the old stable is archived and demotable; and the " <>
          "adopter is the actor itself, its tutor, the orchestrator for an agency-0 actor, or an " <>
          "operator channel. Souls go live at the actors' discretion with the traceback kept, so " <>
          ":append is the lowest tier that admits the channels actors run on"
    },
    actor_bulletin: %{
      tier: :append,
      doc:
        "leaves an attributed message on ANOTHER actor's bulletin board (Crane.ActorBulletin: " <>
          "<actors>/<owner>/bulletin.jsonl), or acknowledges one on the caller's own. The only " <>
          "cross-actor write in the harness-memory family — :actor_notebook is self-scoped by " <>
          "construction, this one is not — so it is :append for the same reasons board_write is " <>
          "(bounded, attributed, visible on the bulletin:<owner> EventLog stream, acknowledgeable by " <>
          "its recipient, per-pair capped) AND its author is re-checked against Crane.Mandate.Standing " <>
          "unconditionally by ActorBulletin.post/4, not only where a channel ceiling would have asked"
    },
    actor_notebook: %{
      tier: :append,
      doc:
        "appends to the CALLING actor's own notebook (Crane.ActorNotebook: " <>
          "<actors>/<id>/notebook.jsonl): identity from job context fail-closed, mirrored to the " <>
          "notebook:<id> EventLog stream, resolvable. WRITES ONLY: the read half is " <>
          ":actor_notebook_read above"
    },
    actor_role_doc: %{
      tier: :append,
      doc:
        "writes or removes the CALLING actor's own role documents (Crane.ActorRole.write/remove: " <>
          "<actors>/<id>/roles/<name>.md, the layer appended after the soul): identity from job context " <>
          "fail-closed, the caller agentic, frontmatter written by code, size-capped and " <>
          "SkillGuard-scanned, every write recorded with its prior body on the governance stream. For a " <>
          "NON-agentic actor its tutor or the soul-arbiter seat may write in its place. Cannot change a " <>
          "soul.md, a shared-library role (priv/roles), or what any other agentic actor is served"
    },
    job_record_read: %{
      tier: :append,
      doc:
        "READS a job's own event stream and a conversation's graded turns (Crane.Tools.JobRecord) " <>
          "without writing anything. A read, but NOT :open: a job stream quotes the conversation it " <>
          "served, so at :open a message on plain telegram / mcp / http / tasks could read the " <>
          "operator's conversations. :append is the lowest tier that admits curiosity_loop (the " <>
          "self-improvement investigator this exists for) and excludes every external channel. Also " <>
          "carried by Crane.Tools.EventStats: counts over the same store, never its content"
    },
    vendor_catalog_read: %{
      tier: :append,
      doc:
        "READS the last stored vendor model catalogue (Crane.Tools.VendorCatalog); never refreshes " <>
          "it, so never contacts the vendor. :append rather than :open because no external channel has " <>
          "a use for it and every entry costs catalog budget there; actor jobs and curiosity_loop are " <>
          "the callers it exists for"
    },
    improvement_topic: %{
      tier: :append,
      doc:
        "adds or updates a topic in the self-improvement plane's own task queue " <>
          "(Crane.Improvement.CuriosityLoop, the improvement:curiosity EventLog stream); :append for " <>
          "the same reasons board_write is: it EXECUTES nothing. A topic is a request for investigation " <>
          "that the plane's dispatch loop picks up on its own schedule and may never pick up at all; it " <>
          "is bounded, attributed and visible on the stream. The read half is :improvement_read above"
    },
    filesystem_read: %{
      tier: :trusted,
      doc: "reads local files (each tool carries its own denied-path carve-outs, if any)"
    },
    filesystem_write_scoped: %{
      tier: :trusted,
      doc:
        "writes ONLY under the declared write workspace (Crane.Permissions.Workspace: " <>
          "/data/artifact-features and /tmp by default): mounts that hold crane-produced data and that " <>
          "nothing loads as identity, governance, audit, config or code. Judged on the canonical, " <>
          "symlink-resolved path. A write anywhere else is :filesystem_write"
    },
    filesystem_write_bounded: %{
      tier: :trusted,
      doc:
        "edits a file under a registered write scope (Crane.Permissions.WriteScopes), and only in the " <>
          "way the scope permits, with the new fields bounded in shape and length. The tool refuses " <>
          "anything else under that root, whatever mandate the caller holds"
    },
    code_exec_sandboxed: %{
      tier: :trusted,
      doc:
        "executes model-authored Python inside the structural sandbox: scrubbed environment, isolated " <>
          "interpreter, and a Landlock domain the interpreter puts ITSELF in before the first generated " <>
          "statement runs; writes only under the write workspace, no /proc, /sys or /run, no TCP " <>
          "connect or bind, no signals to processes outside the domain. Unsandboxed execution, " <>
          "subprocess and network are :locked lock instances of the same tool"
    },
    process_inspect: %{tier: :trusted, doc: "inspects process state without executing anything"},
    media_out: %{
      tier: :trusted,
      doc:
        "pushes a local file out through a channel adapter (bounded by SenderAllowlist / StandingMedia)"
    },
    operator_surface: %{
      tier: :trusted,
      doc: "first-run / operator-initiated surface with no meaning for an autonomous caller"
    },
    governance_petition: %{
      tier: :trusted,
      doc: "opens a mandate petition pipeline (a vote request, not a vote)"
    },
    governance_operator_signoff: %{
      tier: :trusted,
      doc:
        "records the OPERATOR's own assent/dissent on a petition crane already seated the operator to " <>
          "decide alone. Carved out of :governance for the mirror of :governance_petition's reason: " <>
          "answering a question crane put to you, on your own verified channel, about a decision only " <>
          "you can make, is not general governance power. The seam behind it " <>
          "(Crane.Mandate.OperatorSignoff) refuses every channel that is not operator-trusted and reads " <>
          "the principal from the petition's own descriptor, so this tier is the outer bound, not the " <>
          "check"
    },
    governance_read: %{
      tier: :trusted,
      doc:
        "READS governance state (open pipelines, topics, tallies, addressed work) without acting on it"
    },
    board_decide: %{
      tier: :trusted,
      doc:
        "records a DECISION on a crane-generated board item: a terminal status plus a resolution " <>
          "naming the evidence and the decider (Crane.AddressBoard.record_decision/3). Carved out of " <>
          ":governance for the reason :governance_operator_signoff is: closing an item a generator " <>
          "posted, with the evidence on it, is not casting, claiming or proposing. :trusted, so no " <>
          "external or unattended channel reaches it; the declaring tool (decide_task) further admits " <>
          "only the actors in :board_decide_actors (default board-closer) and only items a crane " <>
          "generator posted, so this tier is the outer bound, not the check"
    },
    runtime_state_read: %{
      tier: :trusted,
      doc:
        "READS crane's own live runtime state through Crane.Introspection (breaker/budget/guard " <>
          "postures, lease and registry contents) without arming, disarming or spending anything. " <>
          ":trusted rather than :open because the answer names which safety envelopes are unarmed and " <>
          "how much budget is left, which is operator information: an external caller learning that " <>
          "KillGuard is disarmed and VendorBudget has 400 calls left has learned something it has no " <>
          "use for except reconnaissance. The operator channel's :trusted ceiling admits it with no " <>
          "grant, and the verified operator chat (telegram_operator, :trusted) is admitted the same " <>
          "way, so the operator's own questions about runtime state get a measured answer"
    },
    script_exec_sandboxed: %{
      tier: :trusted,
      doc:
        "runs a PUBLISHED script (Crane.Scripts: hash-pinned, workgroup-voted into a governed root " <>
          "the write workspace excludes) through priv/sandbox_exec.py: the same Landlock scope as " <>
          ":code_exec_sandboxed, python runtime. Switch: script_run"
    },
    script_exec_foreign_runtime: %{
      tier: :trusted,
      doc:
        "the same run under a runtime other than python (sh, perl): identical launcher and scope; a " <>
          "separate class so the operator can switch it independently (script_runtimes_other, default " <>
          "off)"
    },
    script_publish: %{
      tier: :trusted,
      doc:
        "promotes a draft from the write workspace into the governed script store; the tool itself " <>
          "requires a :workgroup mandate for the action 'script_publish' keyed on name+sha256, so the " <>
          "tier only decides who may ASK"
    },
    code_change_proposal: %{
      tier: :trusted,
      doc:
        "files a proposal to change crane's own source (any path, security and governance modules " <>
          "included) into /data/governance/code-proposals. A proposal is inert: ratification needs the " <>
          "'code_change:ratify' vote (:strong) AND the operator's own assent through a non-tool door, " <>
          "and application is a rebuild outside the container"
    },
    source_read: %{
      tier: :append,
      doc:
        "READS crane's own non-secret source (lib/ as embedded in the release, config/, priv/, test/, " <>
          "mix.exs, mix.lock) and nothing else: no /data. " <>
          ":append, not :open, because a source line names internal mechanisms an external channel has " <>
          "no use for"
    },
    code_build: %{
      tier: :trusted,
      doc:
        "compiles and tests a proposed change in a throwaway workspace (Crane.Code.Builder): a child " <>
          "BEAM under the Landlock launcher, workspace the only write root, no TCP, scrubbed env, one " <>
          "build at a time behind a memory floor. Produces a record, never an artefact the node loads. " <>
          "Switch: code_build (default off)"
    },
    code_review: %{
      tier: :trusted,
      doc:
        "records an independent verdict (pass | dissent) on a filed code proposal; a dissent holds " <>
          "it. Never by the proposal's own author. Switch: code_build"
    },
    data_store_read: %{
      tier: :append,
      doc:
        "runs a structured, parameterised SELECT over a data-store actor's own tables (schema " <>
          "ds_<id>) as the crane_data role, which can read nothing else; READ ONLY transaction, 5 s " <>
          "statement timeout, capped result. :append because a store's own owners/grants decide who " <>
          "reads it (Crane.DataStore.Access); the ceiling decides only who may ask"
    },
    data_store_write: %{
      tier: :append,
      doc:
        "inserts, updates or deletes rows in a data-store actor's tables, serialized by the store's " <>
          "own process, bounded by row/byte quotas, audited on datastore:<id> (counts, never content); " <>
          ":append, gated per store by its owners/grants (Crane.DataStore.Access)"
    },
    data_store_access_request: %{
      tier: :append,
      doc:
        "opens a :store_access petition to ONE data store's owners plus the code-computed " <>
          "orchestrator seat (Crane.DataStore.Access): a request, not a grant; it grants nothing unless " <>
          "a majority of that store's owners assent and the seat does not hold"
    },
    data_store_ddl: %{
      tier: :trusted,
      doc:
        "creates or drops a data-store actor (a Postgres schema owned by crane_data + a type: store " <>
          "soul + a process) or creates, alters, drops its tables from a closed type vocabulary. The " <>
          "role owns only ds_* schemas, so no DDL here can touch eventstore or public; store creation " <>
          "is a directory write of an agency-0 record, not an actor spawn"
    },
    process_exec: %{
      tier: :locked,
      doc: "executes an OS process (System.cmd / :os.cmd / Port.open)"
    },
    shell: %{tier: :locked, doc: "runs a shell command string"},
    code_exec: %{tier: :locked, doc: "executes model-authored code (CodeAct)"},
    filesystem_write: %{tier: :locked, doc: "writes / renames / deletes local files"},
    network_egress: %{
      tier: :locked,
      doc: "opens an outbound network connection from crane's namespace"
    },
    vendor_egress: %{
      tier: :locked,
      doc:
        "calls a PRE-APPROVED, already-configured vendor model under a vendor credential (real spend, " <>
          "bounded by VendorBudget / CostLedger). Routine use is governed by the economic system, not a " <>
          "vote"
    },
    vendor_onboarding: %{
      tier: :locked,
      doc:
        "uses a vendor model or profile OUTSIDE the pre-approved set: a model not greenlit in " <>
          "Crane.Vendor.ModelRegistry, a profile not configured, a new default. Onboarding is a real " <>
          "decision"
    },
    credential: %{
      tier: :locked,
      doc:
        "takes DIRECT custody of a secret value. Deliberately unused: no tool declares it, because " <>
          "Crane.SecretsBroker exists so none has to; a tool that ever does is :locked and :strong " <>
          "automatically"
    },
    soul_mutation: %{tier: :locked, doc: "writes soul.md / directory state"},
    actor_spawn: %{tier: :locked, doc: "creates a new actor"},
    skill_mutation: %{tier: :locked, doc: "forks / patches / merges skills"},
    governance: %{
      tier: :locked,
      doc: "casts, proposes, claims or otherwise acts on governance state"
    },
    plan_mutation: %{tier: :locked, doc: "mutates a live orchestrator plan graph"},
    routing_mode: %{
      tier: :locked,
      doc:
        "swaps Crane.Routing's local_only / hybrid / remote_only switch: WHERE deliberation runs, not " <>
          "what it costs per call. Deliberately unused: the mode is an operator config switch " <>
          "(CRANE_ROUTING_MODE) and no tool mutates it. Declared so that a tool which ever swaps the " <>
          "routing lands at this placement, which a simple majority vote decides"
    },
    job_preempt: %{
      tier: :locked,
      doc:
        "terminates work another principal is running (Crane.JobQueue.kill_job/3): forcibly taking " <>
          "back something another principal currently holds, rather than acquiring something new. " <>
          "Distinct from `:delegation`, which CREATES a sub-job — the opposite direction. Without it " <>
          "`kill_job/3` would fall through `JobQueue`'s `:* => nil` to inert, so a tool calling it " <>
          "would derive `:pure`. No tool declares it today; `Crane.KillGuard` watches the path " <>
          "independently either way"
    },
    spend_amplifier: %{
      tier: :locked,
      doc: "multiplies delegate/LLM spend beyond the bounded default"
    },
    breaker_control: %{
      tier: :locked,
      doc:
        "disarms or rewrites a control that BOUNDS another capability — the spend ledger's " <>
          "enforcement mode, the price book every budget check reads, the vendor health gate. " <>
          "Deliberately NOT `:spend_amplifier`: " <>
          "that class means \"multiplies spend beyond the bounded default\", i.e. acting WITHIN a " <>
          "bound, where this class REMOVES the bound. Whoever holds it can make every subsequent " <>
          "check pass, which is a different and larger act than any one expensive call. Like " <>
          "`:credential` and `:routing_mode`, it is carried with no declaring " <>
          "tool so a future one lands at a tier already decided rather than wherever its author " <>
          "put it"
    }
  }

  @spec classes() :: %{atom() => map()}
  def classes, do: @classes

  @spec classes_in_tier(atom()) :: [atom()]
  def classes_in_tier(tier) do
    @classes
    |> Enum.filter(fn {_c, %{tier: t}} -> t == tier end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  @spec tiers() :: [atom()]
  def tiers, do: @tiers

  @spec known?(atom()) :: boolean()
  def known?(class), do: Map.has_key?(@classes, class)

  @spec tier_of(atom()) :: atom()
  def tier_of(class) do
    case Map.fetch(@classes, class) do
      {:ok, %{tier: tier}} -> tier
      :error -> :locked
    end
  end

  @spec tier([atom()]) :: atom()
  def tier([]), do: :open

  def tier(classes) when is_list(classes),
    do: Enum.max_by(classes, &rank(tier_of(&1))) |> tier_of()

  @spec auto_grant?([atom()]) :: boolean()
  def auto_grant?(classes) when is_list(classes) do
    Enum.all?(classes, fn c ->
      case Map.fetch(@classes, c) do
        {:ok, spec} -> Map.get(spec, :auto_grant, true)
        :error -> false
      end
    end)
  end

  @spec rank(atom()) :: integer()
  def rank(:none), do: -1
  def rank(:open), do: 0
  def rank(:append), do: 1
  def rank(:trusted), do: 2
  def rank(:locked), do: 3
  def rank(_unclassified), do: 4

  @spec within?(atom(), atom()) :: boolean()
  def within?(tier, ceiling), do: rank(tier) <= rank(ceiling)

  @spec validate([atom()]) :: :ok | {:error, {:unknown_reach, [atom()]}}
  def validate(classes) when is_list(classes) do
    case Enum.reject(classes, &known?/1) do
      [] -> :ok
      unknown -> {:error, {:unknown_reach, unknown}}
    end
  end
end
