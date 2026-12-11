# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataRepo do
  @moduledoc """
  This module is the Ecto repository for the Crane application. It uses the Postgres adapter
  and is configured under the :crane OTP app. Its init/2 callback builds the connection
  configuration at startup by requesting credentials from Crane.DataStore.Bootstrap. When
  credentials are returned, the :url entry is removed from the config and the credentials are
  merged in. When no credentials are available, init/2 returns :ignore, which tells the caller
  to skip starting the repo.
  - init/2: builds runtime connection config from Crane.DataStore.Bootstrap.credentials/0,
    dropping :url when credentials are present.
  """
  use Ecto.Repo, otp_app: :crane, adapter: Ecto.Adapters.Postgres

  @impl true
  def init(_type, config) do
    case Crane.DataStore.Bootstrap.credentials() do
      {:ok, creds} ->
        {:ok, config |> Keyword.delete(:url) |> Keyword.merge(creds)}

      :error ->
        :ignore
    end
  end
end
