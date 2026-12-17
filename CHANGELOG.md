# Changelog

## Unreleased

- A research section, `research/`: dated research notes, separate from the reference
  documentation in `docs/`. First note: "Honest signals and free riders"
  (`research/honest-signals-and-free-riders.md`).

## 0.1.0 — 2026-12-11

First public version: a functional prototype.

- The core: event-sourced jobs, the reasoning loop with its report checks, the tool contract and
  about 75 tools, the fail-closed mandate gate, the governance pipeline, capability lookup,
  notebooks and recall.
- Self-evolution through governed doors (scripts, role notes, closing needs on by default;
  actor documents, forms and experiments available; code changes record-only), workshops, the
  daily planning session, the audit committee.
- Install: `./crane setup | up | doctor | ask | chat`, a compose topology in which the
  application has no route out except a gateway that holds the provider keys, provider
  onboarding for OpenAI-compatible and Anthropic wires with role suggestions.
- See `docs/COMPONENTS.md` for what is on, shipped-but-off and not included, and
  `docs/LIMITATIONS.md` for what this version does not do.
