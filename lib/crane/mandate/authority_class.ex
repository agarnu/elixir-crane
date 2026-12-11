# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.AuthorityClass do
  @moduledoc """
  Classifies who is acting and through which channel, for the mandate system. It defines the
  authority classes (external, in-system governance, in-system) and the seams an action can
  arrive through (console, operator directive, in-system), and stamps a principal with both
  via attest/3. The reserved external names are the operator and engineer roles, and an
  external name arriving through a seam other than console or operator directive is marked as
  unattested. caller_seam/0 infers the seam by comparing the group leader's node with the
  current node, with a compile-time test seam able to force the console seam. It also checks
  whether a stored payload is an external record and produces display labels for it.
  - attest/3 returns the authority_class and authority_seam map, adding on_behalf_of for
    operator directives.
  - external_name?/1 and external_authorities/0 identify the reserved external names.
  - caller_seam/0 reports the console seam when the group leader is on a different node,
    otherwise in-system.
  - external_record?/1 reports whether a payload is stamped external through an external seam.
  - label/1 turns a stamped payload into a readable authority label.
  """

  @external ["operator", "engineer"]
  @external_seams [:console, :operator_directive]
  @test_seam Application.compile_env(:crane, :authority_test_seam, false)

  @type class :: :external | :in_system_governance | :in_system
  @type seam :: :console | :operator_directive | :in_system
  @type t :: %{
          required(:authority_class) => class(),
          required(:authority_seam) => seam(),
          optional(:external_name_unattested) => true,
          optional(:on_behalf_of) => String.t()
        }

  @spec external_authorities() :: [String.t()]
  def external_authorities, do: @external

  @spec external_seams() :: [seam()]
  def external_seams, do: @external_seams

  @spec external_name?(term()) :: boolean()
  def external_name?(p) when is_binary(p), do: p in @external
  def external_name?(_), do: false

  @spec in_system_governance() :: [String.t()]
  def in_system_governance, do: Crane.Mandate.authorities() -- @external

  @spec caller_seam() :: :console | :in_system
  def caller_seam do
    if @test_seam and Process.get(:crane_authority_test_seam) == :console,
      do: :console,
      else: group_leader_seam()
  end

  defp group_leader_seam do
    case Process.group_leader() do
      gl when is_pid(gl) -> seam_for(node(gl), node())
      _ -> :in_system
    end
  end

  @doc false
  @spec seam_for(node(), node()) :: :console | :in_system
  def seam_for(gl_node, self_node) when gl_node == self_node, do: :in_system
  def seam_for(_gl_node, _self_node), do: :console

  @spec attest(term(), seam(), keyword()) :: t()
  def attest(principal, seam, opts \\ [])

  def attest(principal, :operator_directive, opts) when is_binary(principal) do
    %{
      authority_class: :external,
      authority_seam: :operator_directive,
      on_behalf_of: Keyword.get(opts, :on_behalf_of, "operator")
    }
  end

  def attest(principal, :console, _opts) when is_binary(principal) do
    cond do
      external_name?(principal) ->
        %{authority_class: :external, authority_seam: :console}

      principal in Crane.Mandate.authorities() ->
        %{authority_class: :in_system_governance, authority_seam: :console}

      true ->
        %{authority_class: :in_system, authority_seam: :console}
    end
  end

  def attest(principal, _seam, _opts) do
    cond do
      external_name?(principal) ->
        %{authority_class: :in_system, authority_seam: :in_system, external_name_unattested: true}

      is_binary(principal) and principal in Crane.Mandate.authorities() ->
        %{authority_class: :in_system_governance, authority_seam: :in_system}

      true ->
        %{authority_class: :in_system, authority_seam: :in_system}
    end
  end

  @spec external_record?(map()) :: boolean()
  def external_record?(payload) when is_map(payload) do
    class = get(payload, :authority_class)
    seam = get(payload, :authority_seam)
    to_string(class) == "external" and to_string(seam) in Enum.map(@external_seams, &to_string/1)
  end

  def external_record?(_), do: false

  @spec label(map()) :: String.t()
  def label(payload) when is_map(payload) do
    case {to_string(get(payload, :authority_class) || ""),
          get(payload, :external_name_unattested)} do
      {"external", _} ->
        "external (#{get(payload, :authority_seam)})"

      {"in_system_governance", _} ->
        "in-system governance"

      {"in_system", true} ->
        "in-system actor under an external name (not Engineer/Operator themselves)"

      {"in_system", _} ->
        "in-system"

      _ ->
        "unstamped"
    end
  end

  def label(_), do: "unstamped"

  defp get(map, key), do: Map.get(map, key) || Map.get(map, to_string(key))
end
