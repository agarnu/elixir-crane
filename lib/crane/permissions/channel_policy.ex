# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions.ChannelPolicy do
  @moduledoc """
  Defines the permission policy for each channel a job can arrive on, such as a chat bridge,
  the MCP or HTTP interfaces, the task queue, or an autonomous loop. Each channel is
  classified as internal, gated under a profile, or uncharacterized, and an uncharacterized
  channel gets a zero-trust profile that grants nothing. A profile sets trust and ceiling
  levels, whether mandates are allowed, tool grants and omits with reasons, catalog omits, a
  channel actor identity, and excluded reach classes. The module also holds the tool holds
  map, the board provenance and audit stream vocabularies, and the mapping of elevated
  channels to their base channel. Defaults can be overridden through the :crane
  :channel_policy application environment.
  - standing/1 classifies a channel as internal, gated, or uncharacterized
  - profile/1 returns its profile, or nil for internal channels
  - held?/1 reports whether a tool is on the holds map
  """

  @type profile :: %{
          optional(:channel_actor) => String.t() | nil,
          optional(:excludes_reach) => [atom()],
          optional(:catalog_omits) => %{String.t() => String.t()},
          trust: atom(),
          ceiling: atom(),
          mandates: boolean(),
          grants: %{String.t() => String.t()},
          omits: %{String.t() => String.t()}
        }

  @type standing :: :internal | {:gated, profile()} | :uncharacterized

  @cost_omit_report_gap "gap_detected records have no caller on this channel; listing the tool only costs catalog space"
  @cost_omit_scanner "inspects untrusted content for an operator; it has no use on this channel and listing it only costs catalog space"
  @trace_omit_s2 "claim_trace is live on :trace_enact_channels only; an unattended job's catalog does not list it"
  @trace_catalog_omit_s2 "the [traces] line names claim_trace and the trace id on the steps where a trace is near, so no standing catalog entry is listed (the tool stays callable and answers \"not enacted\" where the line is not shown)"
  @spend_omit_reflexion "a bounded loop multiplies delegate-and-evaluate spend on an unattended or external channel; max_attempts above the default is lock-gated everywhere"
  @wake_omit_job_record "a wake job's one act is its own vote; it investigates nothing"
  @wake_omit_vendor_catalog "a wake job's one act is its own vote; it chooses no model"
  @wake_omit_event_stats "a wake job's one act is its own vote; it counts nothing"
  @wake_omit_blackboard "a wake job's one act is its own vote; it reads no work items"
  @budget_omit_capability_request "permitted by tier, unlisted to keep the catalog small; reached by name from find_capability's on_file note and request_mandate's spawn redirect"
  @budget_omit_inquiry "permitted by tier, unlisted to keep the catalog small; it is in the neighborhood of the actors whose work is asking, and find_capability finds it"
  @budget_omit_decide_task "permitted by tier, unlisted: decide_task admits only :board_decide_actors (board-closer), whose neighborhood lists it; the tool refuses every other actor on this channel"
  @external_omit_inquiry "inquiries are asked and answered inside crane: an actor answers in its own woken job, never in a job an external caller started"
  @budget_omit_code_act "permitted by tier (:code_exec_sandboxed), unlisted to keep the catalog small and because this channel's actor is not on :codeact_allowed_actors (the code-runner specialist is); delegate to code-runner, whose neighborhood lists it"
  @catalog_omit_role_doc "permitted by tier, unlisted: root jobs on this channel run as an agency-0 channel actor, for whom role_doc's write refuses by rule; find_capability names it (role-document, standing-role)"
  @wake_omit_fanout "a wake job's one act is its own vote; sub-jobs would inherit this channel under other identities and multiply spend"
  @no_principal_omit_bulletin "both halves need an attributable actor identity and this channel carries no principal at all (POST /jobs presents no credential, so the router drops actor_id); every action would refuse, so listing it only costs catalog space"
  @external_agent_omit_bulletin "the read half would work here, but open reading of the bulletin is meant for actors inside crane; letting an :external_agent sibling read crane's internal actor-to-actor correspondence widens it, and `notebook` is omitted on this identity for the adjacent reason"

  @forgeable_identity_omit_notebook "standing's write route is not available on this identity: `http` carries no principal at all, and `tasks` has a verified principal but no single `channel_actor` for standing to match, and admitting its labeled submitters would widen who can write; reads are withheld with it rather than shipping a half-tool"
  @forgeable_identity_omit_role_doc "the write half is an actor's own free door to its role documents, decided by the job's actor identity, which is forgeable on this identity (the caller chooses actor_id), as for `notebook`; reads are withheld with it rather than shipping a half-tool"

  @operator_chat_profile %{
    trust: :operator_verified,
    ceiling: :trusted,
    mandates: false,
    channel_actor: "concierge",
    grants: %{},
    omits: %{
      "reflexion_loop" => @spend_omit_reflexion
    },
    catalog_omits: %{
      "code_act" => @budget_omit_code_act,
      "capability_request" => @budget_omit_capability_request,
      "inquiry" => @budget_omit_inquiry,
      "decide_task" => @budget_omit_decide_task,
      "claim_trace" => @trace_catalog_omit_s2,
      "role_doc" => @catalog_omit_role_doc
    }
  }

  @default_profiles %{
    "telegram" => %{
      trust: :external_llm,
      ceiling: :open,
      mandates: false,
      channel_actor: "concierge",
      grants: %{
        "send_media" =>
          "delivery is scoped by SenderAllowlist to the operator's own chat id only"
      },
      omits: %{
        "inquiry" => @external_omit_inquiry,
        "report_gap" => @cost_omit_report_gap,
        "skill_import_scanner" => @cost_omit_scanner,
        "reflexion_loop" => @spend_omit_reflexion
      }
    },
    "telegram_operator" => @operator_chat_profile,
    "operator" => %{@operator_chat_profile | mandates: true},
    "mcp" => %{
      trust: :external_direct,
      ceiling: :open,
      mandates: false,
      grants: %{},
      omits: %{
        "inquiry" => @external_omit_inquiry,
        "report_gap" => @cost_omit_report_gap,
        "skill_import_scanner" => @cost_omit_scanner,
        "reflexion_loop" => @spend_omit_reflexion
      }
    },
    "engineer" => %{
      trust: :operator,
      ceiling: :trusted,
      mandates: true,
      grants: %{},
      omits: %{},
      catalog_omits: %{
        "code_act" => @budget_omit_code_act,
        "capability_request" => @budget_omit_capability_request,
        "inquiry" => @budget_omit_inquiry,
        "decide_task" => @budget_omit_decide_task,
        "claim_trace" => @trace_catalog_omit_s2,
        "role_doc" => @catalog_omit_role_doc
      }
    },
    "curiosity_loop" => %{
      trust: :autonomous,
      ceiling: :append,
      mandates: true,
      grants: %{},
      omits: %{
        "skill_import_scanner" => @cost_omit_scanner,
        "reflexion_loop" => @spend_omit_reflexion,
        "claim_trace" => @trace_omit_s2
      }
    },
    "wake" => %{
      trust: :autonomous,
      ceiling: :append,
      mandates: true,
      grants: %{
        "cast_position" =>
          "a woken roster member casts its own position; the one governance write reachable from a channel, and only this one",
        "pipeline_read" =>
          "the vote is cast at admission, on a record (the soul, the triage verdict, the trial job); a voter reads the ONE pipeline it votes on, whole. Read-only; the trial job is the one the runtime wrote into the subject"
      },
      omits: %{
        "delegate" => @wake_omit_fanout,
        "evaluate" => @wake_omit_fanout,
        "create_initiative" => "a wake job casts a position; it does not open initiatives",
        "job_record" => @wake_omit_job_record,
        "data_store" => "a wake job casts a position; it reads and writes no data store",
        "capability_request" =>
          "a wake job casts a position; it files no capability requests",
        "event_stats" => @wake_omit_event_stats,
        "blackboard" => @wake_omit_blackboard,
        "source_read" =>
          "a wake job's one act is its own vote; it reads no source",
        "vendor_catalog" => @wake_omit_vendor_catalog,
        "skill_import_scanner" => @cost_omit_scanner,
        "reflexion_loop" => @spend_omit_reflexion,
        "claim_trace" => @trace_omit_s2,
        "workshop" =>
          "a wake job casts a position; it convenes and joins no workshop"
      }
    },
    "activation" => %{
      trust: :autonomous,
      ceiling: :append,
      mandates: false,
      grants: %{},
      omits: %{
        "skill_import_scanner" => @cost_omit_scanner,
        "reflexion_loop" => @spend_omit_reflexion
      }
    },
    "activation_ext" => %{
      trust: :autonomous,
      ceiling: :append,
      mandates: false,
      grants: %{},
      omits: %{
        "skill_import_scanner" => @cost_omit_scanner,
        "reflexion_loop" => @spend_omit_reflexion,
        "workshop" =>
          "a job answering an open-channel need convenes and joins no workshop"
      }
    },
    "tasks" => %{
      trust: :external_agent,
      ceiling: :open,
      mandates: false,
      grants: %{},
      omits: %{
        "inquiry" => @external_omit_inquiry,
        "report_gap" => @cost_omit_report_gap,
        "skill_import_scanner" => @cost_omit_scanner,
        "reflexion_loop" => @spend_omit_reflexion,
        "notebook" => @forgeable_identity_omit_notebook,
        "role_doc" => @forgeable_identity_omit_role_doc,
        "bulletin" => @external_agent_omit_bulletin
      }
    },
    "http" => %{
      trust: :network,
      ceiling: :open,
      mandates: false,
      grants: %{},
      omits: %{
        "inquiry" => @external_omit_inquiry,
        "report_gap" => @cost_omit_report_gap,
        "skill_import_scanner" => @cost_omit_scanner,
        "reflexion_loop" => @spend_omit_reflexion,
        "notebook" => @forgeable_identity_omit_notebook,
        "role_doc" => @forgeable_identity_omit_role_doc,
        "bulletin" => @no_principal_omit_bulletin
      }
    }
  }
  @default_internal [nil]
  @default_holds %{}
  @zero_trust %{
    trust: :uncharacterized,
    ceiling: :none,
    mandates: false,
    grants: %{},
    omits: %{},
    uncharacterized: true
  }
  @board_provenance ~w(cron crane governance tasks repl)
  @audit_streams ~w(auditor mandate engineer operator tasks telegram telegram_operator mcp)
  @elevations %{"telegram_operator" => "telegram"}

  @spec profiles() :: %{String.t() => profile()}
  def profiles do
    case Application.get_env(:crane, :channel_policy) do
      %{profiles: %{} = p} when map_size(p) > 0 -> p
      _ -> @default_profiles
    end
  end

  @spec internal_channels() :: [String.t() | nil]
  def internal_channels do
    case Application.get_env(:crane, :channel_policy) do
      %{internal: list} when is_list(list) -> list
      _ -> @default_internal
    end
  end

  @spec internal?(term()) :: boolean()
  def internal?(channel), do: channel in internal_channels()

  @spec standing(term()) :: standing()
  def standing(channel) do
    cond do
      internal?(channel) ->
        :internal

      is_binary(channel) and Map.has_key?(profiles(), channel) ->
        {:gated, Map.fetch!(profiles(), channel)}

      true ->
        :uncharacterized
    end
  end

  @spec uncharacterized?(term()) :: boolean()
  def uncharacterized?(channel), do: standing(channel) == :uncharacterized

  @spec profile(term()) :: profile() | nil
  def profile(channel) do
    case standing(channel) do
      :internal -> nil
      {:gated, p} -> p
      :uncharacterized -> @zero_trust
    end
  end

  def zero_trust_profile, do: @zero_trust

  @spec zero_trust?(profile() | nil) :: boolean()
  def zero_trust?(%{uncharacterized: true}), do: true
  def zero_trust?(_), do: false

  @spec channel_actor(profile() | String.t() | nil) :: String.t() | nil
  def channel_actor(%{} = profile) do
    case Map.get(profile, :channel_actor) do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  def channel_actor(channel),
    do: channel |> profile() |> then(&if(is_map(&1), do: channel_actor(&1), else: nil))

  @spec excludes_reach(profile() | String.t() | nil) :: [atom()]
  def excludes_reach(%{} = profile) do
    case Map.get(profile, :excludes_reach) do
      classes when is_list(classes) -> classes
      _ -> []
    end
  end

  def excludes_reach(channel),
    do: channel |> profile() |> then(&if(is_map(&1), do: excludes_reach(&1), else: []))

  @spec excluded_class(profile() | nil, [atom()]) :: atom() | nil
  def excluded_class(profile, reach) when is_map(profile) and is_list(reach) do
    case excludes_reach(profile) do
      [] -> nil
      excluded -> Enum.find(reach, &(&1 in excluded))
    end
  end

  def excluded_class(_profile, _reach), do: nil

  @spec catalog_omits(profile() | String.t() | nil) :: %{String.t() => String.t()}
  def catalog_omits(%{} = profile) do
    case Map.get(profile, :catalog_omits) do
      %{} = m -> m
      _ -> %{}
    end
  end

  def catalog_omits(channel),
    do: channel |> profile() |> then(&if(is_map(&1), do: catalog_omits(&1), else: %{}))

  @spec gated_channels() :: [String.t()]
  def gated_channels, do: profiles() |> Map.keys() |> Enum.sort()

  @spec holds() :: %{String.t() => String.t()}
  def holds do
    case Application.get_env(:crane, :channel_policy) do
      %{holds: %{} = h} -> h
      _ -> @default_holds
    end
  end

  @spec held?(String.t()) :: boolean()
  def held?(tool) when is_binary(tool), do: Map.has_key?(holds(), tool)

  @spec vocabulary() :: %{
          job_channels: [String.t()],
          board_provenance: [String.t()],
          audit_streams: [String.t()]
        }
  def vocabulary do
    %{
      job_channels: Enum.sort(Enum.reject(internal_channels(), &is_nil/1) ++ gated_channels()),
      board_provenance: Enum.sort(@board_provenance),
      audit_streams: Enum.sort(@audit_streams)
    }
  end

  @spec characterized_literal?(String.t()) :: boolean()
  def characterized_literal?(literal) when is_binary(literal) do
    vocabulary() |> Map.values() |> List.flatten() |> Enum.member?(literal)
  end

  @spec base_channel(term()) :: term()
  def base_channel(channel) when is_binary(channel), do: Map.get(@elevations, channel, channel)
  def base_channel(channel), do: channel

  @spec elevated?(term()) :: boolean()
  def elevated?(channel) when is_binary(channel), do: Map.has_key?(@elevations, channel)
  def elevated?(_), do: false

  @spec elevations() :: %{String.t() => String.t()}
  def elevations, do: @elevations

  def default_profiles, do: @default_profiles

  def default_holds, do: @default_holds

  def default_internal, do: @default_internal
end
