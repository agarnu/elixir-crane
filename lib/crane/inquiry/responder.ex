# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Inquiry.Responder do
  @moduledoc """
  Defines the behaviour that modules answering a Crane inquiry must implement. It declares one
  callback, answer/1, which receives a Crane.Inquiry and must return one of four shapes. The
  module contains no logic of its own and only fixes the return contract that implementations
  follow.
  - answer/1 takes a Crane.Inquiry and returns {:ok, map}, {:ok, map, map}, {:decline, reason}
    with a string reason, or {:error, term}.
  """

  @callback answer(Crane.Inquiry.t()) ::
              {:ok, map()} | {:ok, map(), map()} | {:decline, String.t()} | {:error, term()}
end
