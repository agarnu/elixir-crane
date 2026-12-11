# Contributing

crane is a first public prototype. Issues, questions and discussion are welcome.

**Pull requests are not accepted yet.** The project is offered under the AGPL-3.0 and may also be
offered under other licences by its copyright holder (see `NOTICE`). Before pull requests open,
contributors will be asked to sign a short contributor licence agreement (a licence grant, not a
copyright assignment) so that this stays possible. It will be announced here. By the hosting
platform's terms, anything you submit without a separate agreement is licensed under
AGPL-3.0-only.

If you report a problem, please include: the output of `./crane doctor`, the version
(`./crane version`), your provider wire (OpenAI-compatible or Anthropic) and whether the model is
local or hosted. Never paste a key, a token or the contents of `secrets/` or `runtime/`.

Security problems: see `SECURITY.md`.

## Working on the code

- `AGENTS.md` describes the layout, the invariants and the checks a change must pass. It is
  written for AI coding agents and is just as useful to people.
- The checks:
  - `python3 tools/literal_gate.py --self-test`
  - `python3 tools/literal_gate.py`
  - `python3 tools/add_license_headers.py --check`
  - `PYTHONPATH=tools python3 -m unittest discover -s tools/crane_cli/tests`
  - `python3 -m unittest discover -s tools/tests`
  - `podman build -f deploy/Containerfile.test -t crane-test . && podman run --rm crane-test`
    (the published Elixir tests, in the test image).
- Text in this repository is written for an outside reader: no personal names, no machine paths,
  no ticket numbers or dates of incidents. The reason for a rule goes in `docs/`, not in a
  comment.
