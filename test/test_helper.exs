# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

exclude = if System.get_env("CRANE_DB_TESTS") == "1", do: [:degraded], else: [:db]
ExUnit.start(exclude: exclude)
