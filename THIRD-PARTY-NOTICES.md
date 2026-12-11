# Third-party notices

Material in this repository that was adapted from other projects, with the notices their licences
require. Dependencies fetched at build time and model weights are not part of this repository and
keep their own licences; they are listed at the end for convenience.

## Adapted material

### Hermes Agent (MIT)

Source: https://github.com/NousResearch/hermes-agent. Used in: `lib/crane/tools/context_capsule.ex`,
`lib/crane/tools/skill_import_scanner.ex`, `priv/actors/context-capsule/soul.md`,
`priv/actors/skill-import-scanner/soul.md`.

```
MIT License

Copyright (c) 2025 Nous Research

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### mattpocock/skills (MIT)

Source: https://github.com/mattpocock/skills. Used in: `priv/actors/context-capsule/soul.md`,
`priv/actors/grilling/soul.md`.

```
MIT License

Copyright (c) 2026 Matt Pocock

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### addyosmani/agent-skills (MIT)

Source: https://github.com/addyosmani/agent-skills. Used in: `priv/actors/doubt/soul.md`.

```
MIT License

Copyright (c) 2025 Addy Osmani

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### trailofbits/skills (CC BY-SA 4.0)

Source: https://github.com/trailofbits/skills. Used in: `priv/actors/critic/soul.md`,
`priv/actors/grilling/soul.md`, `priv/actors/researcher/soul.md`,
`priv/actors/security-reviewer/soul.md` (each says so in its own text). These four documents are
adaptations and are licensed under Creative Commons Attribution-ShareAlike 4.0 International,
whose text is `LICENSES/CC-BY-SA-4.0.txt`.

## Dependencies fetched at build time (not in this repository)

Resolved by `mix deps.get` from `mix.lock`; each keeps its own licence. As declared by the
packages themselves:

- **Apache-2.0**: Elixir and Erlang/OTP, plug, jason, ecto, ecto_sql, postgrex, db_connection,
  decimal, bumblebee, nx, exla (and the pre-built XLA binaries it downloads), axon, tokenizers,
  hackney, mint, castore, telemetry, the nimble_* packages, gen_stage and their Apache-licensed
  transitive dependencies.
- **MIT**: bandit, thousand_island, tesla, eventstore, ex_mcp, jose, websock, idna, mimerl,
  ex_json_schema, unzip, progress_bar, ssl_verify_fun and their MIT-licensed transitive
  dependencies.
- **ISC / BSD**: cowboy, cowlib, ranch (ISC); certifi (BSD-3-Clause); metrics (BSD).
- **Beerware (not OSI-approved)**: `ex_gram`, used only by the optional chat-bot adapter. It is
  permissive in effect (keep its notice); an install that does not want it can remove the adapter
  and the dependency.

Apache-2.0 and MIT/BSD/ISC code may be combined into a work distributed under AGPL-3.0; those
components keep their own licences and notices.

## Model weights fetched at image build time (not in this repository)

- `nomic-ai/nomic-embed-text-v1.5` (sentence embeddings for capability search and recall),
  downloaded from the Hugging Face Hub when the image is built with embeddings enabled. Published
  by its authors under Apache-2.0; check the model card for the current terms.

## Container images referenced by the install files (not in this repository)

- `docker.io/library/elixir`, `docker.io/library/debian` (build and runtime bases),
  `docker.io/pgvector/pgvector` (PostgreSQL with the pgvector extension, PostgreSQL Licence).
