# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EventStore.Serializer do
  @moduledoc """
  Serializer for event store terms, implementing the EventStore.Serializer behaviour so the
  store can call it through that contract. Both directions are pass-through: the term is
  written and read back without any transformation.
  - serialize/1 returns its argument unchanged.
  - deserialize/2 returns its first argument unchanged and ignores the config argument.
  """

  @behaviour EventStore.Serializer

  def serialize(term), do: term

  def deserialize(term, _config), do: term
end
