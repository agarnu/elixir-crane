# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Privilege do
  @moduledoc """
  Defines the privilege grant struct used by the mandate system. A grant states which
  principal may perform which action, on which instance pattern and channels, and whether each
  use is audited. It also records the grant's kind (standing or actuator), optional bounds,
  excludes, repeat and expected-rate terms, purpose, source, and lifecycle state, including
  use count and revocation fields. The module holds the built-in seed grants and provides
  matching, serialization, and digest helpers over them.
  - held_by?/2 and wildcard?/1 test whether a principal holds a grant
  - fits?/3 matches an action and its instance parameters against a grant
  - applies_on?/2 checks whether a grant covers a given channel
  - active?/1 reports whether a grant is active rather than revoked
  - seeds/0 and default_seeds/0 return the built-in grants
  """

  alias Crane.Permissions.ChannelPolicy
  alias Crane.Tool.Lock

  @type source_type :: :seed | :authority | :pipeline
  @type status :: :active | :revoked
  @type kind :: :standing | :actuator

  @type t :: %__MODULE__{
          id: String.t(),
          action: String.t(),
          instance: map(),
          holder: String.t(),
          channels: nil | [String.t()],
          audit: boolean(),
          kind: kind(),
          bounds: nil | map(),
          excludes: [String.t()],
          repeat: nil | %{key: String.t(), window_s: pos_integer()},
          expected_rate: nil | [%{window_s: pos_integer(), max: pos_integer()}],
          purpose: nil | %{kind: String.t(), ref: String.t() | nil},
          source: %{type: source_type(), ref: String.t() | nil},
          granted_at: String.t() | nil,
          note: String.t() | nil,
          status: status(),
          uses: non_neg_integer(),
          revoked_at: String.t() | nil,
          revoked_by: String.t() | nil,
          revoked_reason: String.t() | nil
        }

  defstruct id: nil,
            action: nil,
            instance: %{},
            holder: nil,
            channels: nil,
            audit: true,
            kind: :standing,
            bounds: nil,
            excludes: [],
            repeat: nil,
            expected_rate: nil,
            purpose: nil,
            source: %{type: :authority, ref: nil},
            granted_at: nil,
            note: nil,
            status: :active,
            uses: 0,
            revoked_at: nil,
            revoked_by: nil,
            revoked_reason: nil

  @source_types [:seed, :authority, :pipeline]
  @any_holder "*"
  @own_products_channels [
    "engineer",
    "operator",
    "telegram_operator",
    "curiosity_loop",
    "wake",
    "activation"
  ]

  @seeds [
    %{
      id: "prv-vision-intake",
      holder: "vision-intake",
      action: "vision:verify",
      instance: %{},
      channels: nil,
      audit: false,
      kind: :actuator,
      bounds: %{},
      excludes: ["vendor_model"],
      note:
        "recurring pipeline-actuator role: verifying/analyzing images via the approved vision " <>
          "chain. An actor working as a pipeline actuator holds the privilege to enact its role " <>
          "recurringly. Unaudited per use but counted; the approved-models list still gates WHICH models."
    },
    %{
      id: "prv-orchestrator-petition-withdraw",
      holder: "orchestrator:engine",
      action: "petition:withdraw",
      instance: %{},
      channels: [],
      audit: true,
      note:
        "withdraw another principal's stale mandate petition. " <>
          "Audited on every use: withdrawing someone else's petition is a forceful act."
    },
    %{
      id: "prv-operator-petition-withdraw",
      holder: "operator",
      action: "petition:withdraw",
      instance: %{},
      channels: [],
      audit: false,
      note:
        "the operator withdraws petitions directly; the operator's own acts are not audited against the operator"
    },
    %{
      id: "prv-engineer-petition-withdraw",
      holder: "engineer",
      action: "petition:withdraw",
      instance: %{},
      channels: [],
      audit: true,
      note: "engineer (internal/console acts only) withdraws stale petitions, under audit"
    },
    %{
      id: "prv-engineer-authority-issue-tier-escalation",
      holder: "engineer",
      action: "mandate:authority_issue",
      instance: %{"action" => "model_tier:escalate", "tier" => "escalation"},
      channels: [],
      audit: true,
      note:
        "carve-out: engineer may issue time-boxed model_tier:escalate keys directly, through " <>
          "Crane.Vendor.TierGrant's 'user mandate' route (escalation is the operator's call unless " <>
          "the internal allocation system determines it). Every other operator-class action is " <>
          "refused on that door. Revoke to require a petition for escalations too."
    },
    %{
      id: "prv-orchestrator-cascade-intervene",
      holder: "orchestrator:engine",
      action: "cascade:intervene",
      instance: %{},
      channels: [],
      audit: true,
      note:
        "pause-and-review intervention on a detected spawn cascade: the orchestrator is the " <>
          "warrantor of stable operation. Holds are scoped to implicated correlation roots, " <>
          "interactive channels exempt, TTL-bounded, releasable; audited on every use."
    },
    %{
      id: "prv-orchestrator-privilege-derogate",
      holder: "orchestrator:engine",
      action: "privilege:derogate",
      instance: %{},
      channels: [],
      audit: true,
      note:
        "revoke a runtime-granted standing privilege on a detected trigger (abuse, or its " <>
          "purpose complete) — intervene first, investigate later, audit after. " <>
          "Audited on every use; seeds and protected holders are out of reach."
    },
    %{
      id: "prv-orchestrator-pipeline-override",
      holder: "orchestrator:engine",
      action: "pipeline:override",
      instance: %{},
      channels: [],
      audit: true,
      note:
        "force or reverse a governance pipeline outcome. The rung-4/5 " <>
          "safeguard lever: audited on every use, and every use is a docket item for the " <>
          "auditor layer to ratify or correct after the fact."
    },
    %{
      id: "prv-operator-pipeline-override",
      holder: "operator",
      action: "pipeline:override",
      instance: %{},
      channels: [],
      audit: false,
      note:
        "the operator forces or reverses a pipeline outcome directly; the operator's own acts are not audited against the operator"
    },
    %{
      id: "prv-engineer-pipeline-override",
      holder: "engineer",
      action: "pipeline:override",
      instance: %{},
      channels: [],
      audit: true,
      note:
        "engineer (console/RPC acts only) forces or reverses a pipeline outcome, for example to " <>
          "clear stale petitions in bulk; audited on every use"
    },
    %{
      id: "prv-orchestrator-global-soul-amend",
      holder: "orchestrator:engine",
      action: "global_soul:amend",
      instance: %{},
      channels: [],
      audit: true,
      note:
        "amend the GLOBAL soul (priv/global/soul.md, the text every actor shares) without a vote. " <>
          "Audited on every use and emergency-class on the " <>
          "docket: one principal changing every actor's shared canon is reviewed immediately."
    },
    %{
      id: "prv-operator-global-soul-amend",
      holder: "operator",
      action: "global_soul:amend",
      instance: %{},
      channels: [],
      audit: false,
      note:
        "the operator amends the global soul directly; the operator's own acts are not audited against the operator"
    },
    %{
      id: "prv-orchestrator-admit-actor",
      holder: "orchestrator:engine",
      action: "admit_actor",
      instance: %{},
      channels: [],
      audit: true,
      note:
        "admit a shadow actor to service without a vote or mandate. Audited on every use: each " <>
          "admission is a docket item for the auditor layer to ratify or correct after the fact."
    },
    %{
      id: "prv-operator-admit-actor",
      holder: "operator",
      action: "admit_actor",
      instance: %{},
      channels: [],
      audit: false,
      note:
        "the operator admits a shadow actor directly (console/RPC); the operator's own acts are not audited against the operator"
    },
    %{
      id: "prv-engineer-admit-actor",
      holder: "engineer",
      action: "admit_actor",
      instance: %{},
      channels: [],
      audit: true,
      note:
        "engineer (console/RPC acts only) admits a shadow actor directly, because the engineer " <>
          "builds the system. Audited on every use."
    },
    %{
      id: "prv-orchestrator-waive-agency-quorum",
      holder: "orchestrator:engine",
      action: "agency_quorum:waive",
      instance: %{},
      channels: [],
      audit: true,
      repeat: %{key: "actor", window_s: 86_400},
      note:
        "propose an agency level ABOVE the peer tally, waiving the endorsement quorum, under " <>
          "checkable criteria: a " <>
          "second waiver on the same actor within 24 h needs a stated justification and is " <>
          "reviewed by the auditors at once. Audited on every use; the arbiter still reviews the raise."
    },
    %{
      id: "prv-operator-waive-agency-quorum",
      holder: "operator",
      action: "agency_quorum:waive",
      instance: %{},
      channels: [],
      audit: false,
      note:
        "the operator proposes an agency level above the tally directly (console/RPC); the operator's own acts are not audited against the operator"
    }
  ]
  defp own_products_seeds do
    [
      {"prv-crane-own-artifacts-look", ["/data/artifact-features"],
       "crane's own derived products (the files its tools write to its workspace)"},
      {"prv-crane-library-look", ["/data/library", "/data/state/handoff"],
       "the reference library crane reads from, and material handed to it to work from"}
    ]
    |> Enum.map(fn {id, roots, what} ->
      %{
        id: id,
        holder: @any_holder,
        action: "evaluate",
        instance: %{"image" => {:path_under, roots}},
        channels: @own_products_channels,
        audit: false,
        note:
          "crane may look at its own products without a petition — " <>
            what <> ". Vetoed per case by revoke/veto, not capped."
      }
    end)
  end

  defp soul_review_seeds do
    propose = %{
      id: "prv-any-soul-propose-review",
      holder: @any_holder,
      action: "patch_skill",
      instance: %{"action" => "propose_review"},
      channels: @own_products_channels,
      audit: false,
      note:
        "propose_review puts ONE existing section's new text (content, without the header line), why, and " <>
          "evidence (job or notebook ids) for your own soul before the soul arbiter; actor_id defaults to you; " <>
          "an assent merges it. For notes of your own that need no review, use role_doc."
    }

    list_sections = %{
      propose
      | id: "prv-any-soul-list-sections",
        instance: %{"action" => "list_sections"},
        note:
          "list_sections names a soul's section headers (the addresses propose_review takes); " <>
            "actor_id defaults to you."
    }

    merges =
      [
        Application.get_env(:crane, :soul_arbiter, "critic"),
        Application.get_env(:crane, :soul_arbiter_deputy, "doubt")
      ]
      |> Enum.filter(&(is_binary(&1) and &1 != "" and &1 not in ["engineer", "operator"]))
      |> Enum.uniq()
      |> Enum.map(fn holder ->
        %{
          id: "prv-soul-merge-" <> holder,
          holder: holder,
          action: "soul:merge",
          instance: %{},
          channels: [],
          audit: true,
          note:
            "the soul review arbiter seat merges a review it passed. " <>
              "Audited per use; revoking this takes the seat's merge power away."
        }
      end)

    [propose, list_sections | merges]
  end

  @frame_grant_channels ["activation"]

  defp frame_grant_seeds do
    drafts = Crane.Scripts.drafts_dir("code-runner")

    [
      {"code-runner", "code_act", %{"code" => :any},
       "code_act is open to you on this activation channel (the sandboxed form: no subprocess, network or unsandboxed capability) to build what a gap:tool trace needs."},
      {"code-runner", "run_script", %{"name" => :any},
       "run_script is open to you on this activation channel for published python scripts, to test what you build for a trace."},
      {"code-runner", "file_read", %{},
       "file_read is open to you on this activation channel to read what you need to build for a trace."},
      {"code-runner", "file_write", %{"path" => {:path_under, [drafts]}},
       "file_write is open to you on this activation channel inside your own script-drafts directory (#{drafts}) only."},
      {"code-author", "code_build", %{},
       "code_build is open to you on this activation channel to compile and test a code change drafted for a tracked need."},
      {"code-author", "propose_code_change", %{},
       "propose_code_change is open to you on this activation channel to file the code change you drafted for a tracked need."},
      {"board-closer", "decide_task", %{},
       "decide_task is open to you on this activation channel to decide or route a board item as the closer."},
      {"board-closer", "governance_board", %{},
       "governance_board is open to you on this activation channel to read the governance state a decision needs."},
      {"investigator", "introspect", %{},
       "introspect is open to you on this activation channel to read crane's runtime state for a trace."},
      {"investigator", "audit_reports", %{},
       "audit_reports is open to you on this activation channel to read published audit reports for a trace."}
    ]
    |> Enum.map(fn {holder, tool, instance, note} ->
      %{
        id: "prv-frame-#{holder}-#{String.replace(tool, "_", "-")}",
        holder: holder,
        action: tool,
        instance: instance,
        channels: @frame_grant_channels,
        audit: true,
        note: note
      }
    end)
  end

  def frame_grant?(%__MODULE__{id: "prv-frame-" <> _}), do: true
  def frame_grant?(_), do: false

  def frame_grant_ids, do: Enum.map(frame_grant_seeds(), & &1.id)

  defp evolve_seeds do
    [
      %{
        id: "prv-any-evolve-propose",
        holder: @any_holder,
        action: "evolve",
        instance: %{},
        channels: @own_products_channels -- ["wake"],
        audit: false,
        note:
          "evolve hands your proposed change (a script, one section of your own soul, your own role notes, a " <>
            "prefetch form for your own routine) to its door; peers or the arbiter decide, and the runtime enacts it if they pass it."
      }
    ]
  end

  @spec new(map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_map(attrs) do
    now = Map.get(attrs, :now) || DateTime.utc_now()

    with {:ok, action} <- require_binary(attrs, :action),
         {:ok, holder} <- require_binary(attrs, :holder),
         {:ok, instance} <- normalize_instance(Map.get(attrs, :instance, %{})),
         {:ok, channels} <- normalize_channels(Map.get(attrs, :channels)),
         {:ok, audit} <- normalize_audit(Map.get(attrs, :audit, true)),
         {:ok, kind} <- normalize_kind(Map.get(attrs, :kind, :standing)),
         {:ok, bounds} <- normalize_bounds(kind, Map.get(attrs, :bounds)),
         {:ok, excludes} <- normalize_excludes(Map.get(attrs, :excludes, [])),
         {:ok, repeat} <- normalize_repeat(Map.get(attrs, :repeat)),
         {:ok, expected_rate} <- normalize_expected_rate(Map.get(attrs, :expected_rate)),
         {:ok, purpose} <- normalize_purpose(Map.get(attrs, :purpose)),
         {:ok, source} <- normalize_source(Map.get(attrs, :source)) do
      p = %__MODULE__{
        action: action,
        instance: instance,
        holder: holder,
        channels: channels,
        audit: audit,
        kind: kind,
        bounds: bounds,
        excludes: excludes,
        repeat: repeat,
        expected_rate: expected_rate,
        purpose: purpose,
        source: source,
        granted_at: DateTime.to_iso8601(now),
        note: Map.get(attrs, :note),
        status: :active
      }

      {:ok, %{p | id: "prv-" <> binary_part(digest(p), 0, 16)}}
    end
  end

  @spec seeds() :: [t()]
  def seeds do
    Application.get_env(
      :crane,
      :privilege_seeds,
      @seeds ++
        own_products_seeds() ++ soul_review_seeds() ++ frame_grant_seeds() ++ evolve_seeds()
    )
    |> Enum.map(&seed_struct!/1)
  end

  defp seed_struct!(%{id: "prv-" <> _ = id} = attrs) do
    {:ok, instance} = normalize_instance(Map.get(attrs, :instance, %{}))
    {:ok, channels} = normalize_channels(Map.get(attrs, :channels))
    {:ok, kind} = normalize_kind(Map.get(attrs, :kind, :standing))
    {:ok, bounds} = normalize_bounds(kind, Map.get(attrs, :bounds))
    {:ok, excludes} = normalize_excludes(Map.get(attrs, :excludes, []))
    {:ok, repeat} = normalize_repeat(Map.get(attrs, :repeat))
    {:ok, expected_rate} = normalize_expected_rate(Map.get(attrs, :expected_rate))

    seeded = %__MODULE__{
      id: id,
      action: Map.fetch!(attrs, :action),
      instance: instance,
      holder: Map.fetch!(attrs, :holder),
      channels: channels,
      audit: Map.get(attrs, :audit, true) == true,
      kind: kind,
      bounds: bounds,
      excludes: excludes,
      repeat: repeat,
      expected_rate: expected_rate,
      source: %{type: :seed, ref: nil},
      granted_at: nil,
      note: Map.get(attrs, :note),
      status: :active
    }

    case Map.get(attrs, :revoked) do
      %{at: at, by: by, reason: reason} ->
        %{seeded | status: :revoked, revoked_at: at, revoked_by: by, revoked_reason: reason}

      nil ->
        seeded
    end
  end

  defp seed_struct!(attrs) do
    raise ArgumentError,
          "malformed privilege seed #{inspect(attrs)} — needs an explicit id starting with \"prv-\""
  end

  @spec any_holder() :: String.t()
  def any_holder, do: @any_holder

  @spec held_by?(t(), String.t() | nil) :: boolean()
  def held_by?(%__MODULE__{holder: holder}, principal) when is_binary(principal),
    do: holder == principal or holder == @any_holder

  def held_by?(%__MODULE__{}, _), do: false

  @spec wildcard?(t()) :: boolean()
  def wildcard?(%__MODULE__{holder: h}), do: h == @any_holder

  @spec fits?(t(), String.t(), map()) :: boolean()
  def fits?(%__MODULE__{action: a, instance: pattern}, action, instance_params)
      when is_binary(action) and is_map(instance_params) do
    a == action and Lock.pattern_matches?(pattern, instance_params)
  end

  @spec applies_on?(t(), String.t() | nil) :: boolean()
  def applies_on?(%__MODULE__{} = p, channel) do
    cond do
      ChannelPolicy.internal?(channel) ->
        true

      not is_binary(channel) ->
        false

      true ->
        case ChannelPolicy.profile(channel) do
          nil ->
            true

          profile ->
            cond do
              ChannelPolicy.zero_trust?(profile) -> false
              is_nil(p.channels) -> profile.mandates == true
              true -> channel in p.channels
            end
        end
    end
  end

  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{status: :active}), do: true
  def active?(%__MODULE__{}), do: false

  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{} = p) do
    canonical =
      p
      |> to_payload()
      |> Map.drop(["id", "status", "uses", "revoked_at", "revoked_by", "revoked_reason"])

    :crypto.hash(:sha256, :erlang.term_to_binary(canonical, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  @spec to_payload(t()) :: map()
  def to_payload(%__MODULE__{} = p) do
    %{
      "id" => p.id,
      "action" => p.action,
      "instance" => Crane.Mandate.encode_pattern(p.instance),
      "holder" => p.holder,
      "channels" => p.channels,
      "audit" => p.audit,
      "kind" => to_string(p.kind),
      "bounds" => encode_bounds(p.bounds),
      "excludes" => p.excludes,
      "source" => %{"type" => to_string(p.source.type), "ref" => p.source.ref},
      "granted_at" => p.granted_at,
      "note" => p.note,
      "status" => to_string(p.status),
      "uses" => p.uses,
      "revoked_at" => p.revoked_at,
      "revoked_by" => p.revoked_by,
      "revoked_reason" => p.revoked_reason
    }
    |> then(fn m -> if p.repeat, do: Map.put(m, "repeat", encode_repeat(p.repeat)), else: m end)
    |> then(fn m ->
      if p.expected_rate,
        do: Map.put(m, "expected_rate", encode_expected_rate(p.expected_rate)),
        else: m
    end)
    |> then(fn m ->
      if p.purpose, do: Map.put(m, "purpose", encode_purpose(p.purpose)), else: m
    end)
  end

  @spec from_payload(map()) :: {:ok, t()} | {:error, term()}
  def from_payload(payload) when is_map(payload) do
    p = Map.new(payload, fn {k, v} -> {to_string(k), v} end)

    with {:ok, instance} <- Crane.Mandate.decode_pattern(p["instance"] || %{}),
         {:ok, channels} <- normalize_channels(p["channels"]),
         {:ok, kind} <- normalize_kind(p["kind"] || :standing),
         {:ok, bounds} <- decode_bounds(kind, p["bounds"]),
         {:ok, excludes} <- normalize_excludes(p["excludes"] || []),
         {:ok, repeat} <- normalize_repeat(p["repeat"]),
         {:ok, expected_rate} <- normalize_expected_rate(p["expected_rate"]),
         {:ok, purpose} <- normalize_purpose(p["purpose"]),
         {:ok, source} <- normalize_source(p["source"]) do
      {:ok,
       %__MODULE__{
         id: p["id"],
         action: p["action"],
         instance: instance,
         holder: p["holder"],
         channels: channels,
         audit: p["audit"] == true,
         kind: kind,
         bounds: bounds,
         excludes: excludes,
         repeat: repeat,
         expected_rate: expected_rate,
         purpose: purpose,
         source: source,
         granted_at: p["granted_at"],
         note: p["note"],
         status: if(p["status"] == "revoked", do: :revoked, else: :active),
         uses: p["uses"] || 0,
         revoked_at: p["revoked_at"],
         revoked_by: p["revoked_by"],
         revoked_reason: p["revoked_reason"]
       }}
    end
  end

  defp require_binary(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, to_string(key)) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, {:missing, key}}
    end
  end

  defp normalize_instance(instance) when is_map(instance) do
    if Enum.all?(instance, fn {k, _} -> is_binary(k) or is_atom(k) end) do
      {:ok, Map.new(instance, fn {k, v} -> {to_string(k), v} end)}
    else
      {:error, :bad_instance}
    end
  end

  defp normalize_instance(_), do: {:error, :bad_instance}

  defp normalize_channels(nil), do: {:ok, nil}

  defp normalize_channels(list) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and &1 != "")) do
      {:ok, Enum.uniq(list)}
    else
      {:error, :bad_channels}
    end
  end

  defp normalize_channels(_), do: {:error, :bad_channels}

  defp normalize_repeat(nil), do: {:ok, nil}

  defp normalize_repeat(%{} = r) do
    key = Map.get(r, :key) || Map.get(r, "key")
    window = Map.get(r, :window_s) || Map.get(r, "window_s")

    if is_binary(key) and key != "" and is_integer(window) and window > 0,
      do: {:ok, %{key: key, window_s: window}},
      else: {:error, {:bad_repeat, r}}
  end

  defp normalize_repeat(other), do: {:error, {:bad_repeat, other}}

  defp encode_repeat(%{key: key, window_s: window}), do: %{"key" => key, "window_s" => window}
  defp normalize_expected_rate(nil), do: {:ok, nil}

  defp normalize_expected_rate(list) when is_list(list) and list != [] do
    terms =
      Enum.map(list, fn
        %{} = t ->
          w = Map.get(t, :window_s) || Map.get(t, "window_s")
          m = Map.get(t, :max) || Map.get(t, "max")

          if is_integer(w) and w > 0 and is_integer(m) and m > 0,
            do: %{window_s: w, max: m},
            else: :bad

        _ ->
          :bad
      end)

    cond do
      :bad in terms ->
        {:error, {:bad_expected_rate, list}}

      length(Enum.uniq_by(terms, & &1.window_s)) != length(terms) ->
        {:error, {:bad_expected_rate, list}}

      true ->
        {:ok, Enum.sort_by(terms, & &1.window_s)}
    end
  end

  defp normalize_expected_rate(other), do: {:error, {:bad_expected_rate, other}}

  defp encode_expected_rate(terms),
    do: Enum.map(terms, &%{"window_s" => &1.window_s, "max" => &1.max})

  @purpose_kinds ~w(board_item initiative role)

  def purpose_kinds, do: @purpose_kinds

  defp normalize_purpose(nil), do: {:ok, nil}

  defp normalize_purpose(%{} = raw) do
    kind = raw |> Map.get(:kind, Map.get(raw, "kind")) |> to_string()
    ref = Map.get(raw, :ref) || Map.get(raw, "ref")

    cond do
      kind not in @purpose_kinds ->
        {:error, {:bad_purpose, raw}}

      kind == "role" ->
        {:ok, %{kind: "role", ref: if(is_binary(ref) and ref != "", do: ref, else: nil)}}

      is_binary(ref) and ref != "" ->
        {:ok, %{kind: kind, ref: ref}}

      true ->
        {:error, {:bad_purpose, raw}}
    end
  end

  defp normalize_purpose(other), do: {:error, {:bad_purpose, other}}

  defp encode_purpose(%{kind: kind, ref: ref}), do: %{"kind" => kind, "ref" => ref}

  @default_expected_rates %{
    "vendor_profile:route" => [%{window_s: 3_600, max: 8}, %{window_s: 86_400, max: 12}]
  }

  @spec expected_rate(t()) :: {[%{window_s: pos_integer(), max: pos_integer()}], String.t()} | nil
  def expected_rate(%__MODULE__{expected_rate: [_ | _] = terms}), do: {terms, "grant"}

  def expected_rate(%__MODULE__{action: action}) do
    case Map.get(
           Application.get_env(:crane, :privilege_expected_rates, @default_expected_rates) || %{},
           action
         ) do
      nil ->
        nil

      raw ->
        case normalize_expected_rate(raw) do
          {:ok, [_ | _] = terms} -> {terms, "action_default"}
          _ -> nil
        end
    end
  end

  @spec repeat_value(t(), map()) :: term()
  def repeat_value(%__MODULE__{repeat: %{key: key}}, instance) when is_map(instance),
    do: Map.get(instance, key)

  def repeat_value(%__MODULE__{}, _instance), do: nil

  defp normalize_audit(b) when is_boolean(b), do: {:ok, b}
  defp normalize_audit(_), do: {:error, :bad_audit}

  @kinds [:standing, :actuator]

  defp normalize_kind(k) when k in @kinds, do: {:ok, k}

  defp normalize_kind(k) when is_binary(k) do
    case Enum.find(@kinds, &(to_string(&1) == k)) do
      nil -> {:error, {:bad_kind, k}}
      kind -> {:ok, kind}
    end
  end

  defp normalize_kind(k), do: {:error, {:bad_kind, k}}
  defp normalize_bounds(:standing, nil), do: {:ok, nil}
  defp normalize_bounds(:standing, _), do: {:error, :standing_takes_no_bounds}
  defp normalize_bounds(:actuator, nil), do: {:error, :actuator_needs_bounds}

  defp normalize_bounds(:actuator, bounds) when is_map(bounds) do
    if Enum.all?(bounds, fn {k, _} -> is_binary(k) or is_atom(k) end) do
      {:ok, Map.new(bounds, fn {k, v} -> {to_string(k), v} end)}
    else
      {:error, :bad_bounds}
    end
  end

  defp normalize_bounds(:actuator, _), do: {:error, :bad_bounds}

  defp normalize_excludes(list) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and &1 != "")) do
      {:ok, Enum.uniq(list)}
    else
      {:error, :bad_excludes}
    end
  end

  defp normalize_excludes(_), do: {:error, :bad_excludes}
  @doc false
  def encode_bounds(nil), do: nil

  def encode_bounds(bounds) when is_map(bounds) do
    Map.new(bounds, fn {k, v} -> {k, encode_bound(v)} end)
  end

  defp encode_bound(:passthrough), do: ["passthrough"]
  defp encode_bound({:between, min, max}), do: ["between", min, max]
  defp encode_bound({:one_of, allowed}), do: ["one_of", allowed]
  defp encode_bound({:max_length, n}), do: ["max_length", n]
  defp encode_bound({:forbidden, why}), do: ["forbidden", why]
  defp encode_bound(other), do: ["unknown", inspect(other)]

  defp decode_bounds(:standing, _), do: {:ok, nil}

  defp decode_bounds(:actuator, bounds) when is_map(bounds) do
    decoded = Map.new(bounds, fn {k, v} -> {to_string(k), decode_bound(v)} end)

    if Enum.any?(decoded, fn {_, v} -> v == :error end) do
      {:error, :bad_bounds}
    else
      {:ok, decoded}
    end
  end

  defp decode_bounds(:actuator, _), do: {:error, :actuator_needs_bounds}

  defp decode_bound(["passthrough"]), do: :passthrough

  defp decode_bound(["between", min, max]) when is_number(min) and is_number(max),
    do: {:between, min, max}

  defp decode_bound(["one_of", allowed]) when is_list(allowed), do: {:one_of, allowed}
  defp decode_bound(["max_length", n]) when is_integer(n), do: {:max_length, n}
  defp decode_bound(["forbidden", why]) when is_binary(why), do: {:forbidden, why}
  defp decode_bound(_), do: :error

  defp normalize_source(nil), do: {:error, {:missing, :source}}

  defp normalize_source(%{} = source) do
    s = Map.new(source, fn {k, v} -> {to_string(k), v} end)
    type = source_type(s["type"])
    ref = s["ref"]

    cond do
      is_nil(type) -> {:error, {:bad_source_type, s["type"]}}
      not (is_nil(ref) or is_binary(ref)) -> {:error, :bad_source_ref}
      type in [:authority, :pipeline] and not is_binary(ref) -> {:error, {:missing_ref, type}}
      true -> {:ok, %{type: type, ref: ref}}
    end
  end

  defp normalize_source({type, ref}), do: normalize_source(%{type: type, ref: ref})
  defp normalize_source(_), do: {:error, :bad_source}

  defp source_type(t) when is_atom(t), do: if(t in @source_types, do: t, else: nil)
  defp source_type(t) when is_binary(t), do: Enum.find(@source_types, &(to_string(&1) == t))
  defp source_type(_), do: nil

  def default_seeds, do: @seeds
end
