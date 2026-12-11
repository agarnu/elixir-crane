# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Warrant do
  @moduledoc """
  Validates warrant terms that identify an auditor or operator and maps each accepted warrant
  to a principal string. A session warrant is a tuple carrying an id and token, which is
  checked through the auditor session module and yields an "auditor:" principal. The operator
  warrant yields an "operator:" principal. A test warrant is accepted only when the
  application environment flag for auditor test warrants is set to true, and yields an
  "auditor-test:" principal. Any other term is rejected with an error that says it is not an
  auditor.

  - validate/1 returns {:ok, principal} or {:error, :not_an_auditor}
  - operator?/1 reports whether a term is the operator warrant
  - operator/0 returns the operator identifier string
  """

  @type t :: {:session, String.t(), binary()} | {:operator, String.t()} | {:test, String.t()}

  @operator "operator"

  @spec validate(term()) :: {:ok, String.t()} | {:error, :not_an_auditor}
  def validate({:session, id, token}) when is_binary(id) and is_binary(token) do
    if Crane.Auditor.Session.validate(id, token),
      do: {:ok, "auditor:" <> id},
      else: {:error, :not_an_auditor}
  end

  def validate({:operator, @operator}), do: {:ok, "operator:" <> @operator}

  def validate({:test, principal}) when is_binary(principal) do
    if Application.get_env(:crane, :auditor_test_warrants, false) == true,
      do: {:ok, "auditor-test:" <> principal},
      else: {:error, :not_an_auditor}
  end

  def validate(_), do: {:error, :not_an_auditor}

  @spec operator?(term()) :: boolean()
  def operator?({:operator, @operator}), do: true
  def operator?(_), do: false

  def operator, do: @operator
end
