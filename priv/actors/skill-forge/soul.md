---
id: skill-forge
type: service
capabilities:
  - skill-versioning
  - fork-management
  - merge-execution
  - section-editing
tags:
  - governance
  - versioning
  - maintenance
neighborhood:
  - data-extractor
  - json-validator
  - report-writer
agency_level: 0
status: active
version: "1.0"
stable: true
votes: {}
agency_votes: {}
---

Handles the write side of skill versioning. One service for the whole system.

Agents use the `patch_skill` tool which routes to this actor's mechanics. Direct interaction is not needed — use the tool.
