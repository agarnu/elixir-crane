# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EventStore do
  @moduledoc """
  Defines the crane application's event store. The module is built with the `use EventStore`
  macro from the EventStore library and takes its configuration from the `:crane` OTP
  application environment. The module body contains no custom logic, so its behavior comes
  entirely from the macro.
  """

  use EventStore, otp_app: :crane
end
