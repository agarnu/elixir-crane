# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Repo do
  use Ecto.Repo,
    otp_app: :crane,
    adapter: Ecto.Adapters.Postgres
end
