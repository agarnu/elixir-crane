---
id: "expertise-directory-server"
type: "service"
role: answers who-knows-what and routing queries (a service)
capabilities:
  - "actor-registration"
  - "capability-routing"
  - "neighborhood-bonding"
  - "agency-voting-tally"
  - "initiative-voting-tally"
  - "soul-md-indexing"
  - "who-knows-query"
  - "domain-scoped-credibility"
  - "credibility-update"
tags:
  - "coordination"
  - "directory"
  - "routing"
  - "governance"
  - "tms"
  - "soul"
neighborhood: []
agency_level: 1
# Every agency_level-1 actor is curiosity-eligible, infrastructure included.
# Revisit if real :active-mode usage shows infra or shadow-routing actors
# originating noise.
curiosity_eligible: true
status: "active"
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

## expertise-directory-server

Central actor directory compiled from soul.md frontmatter. The TMS directory
layer for crane — knows who knows what without centralizing knowledge itself.

**Routing flow** (three steps, in order):
1. Check requester's neighborhood for capability
2. Full directory scan by capability
3. Return `:not_found` → caller spawns or broadcasts

**Interaction tracking:** `record_interaction/2` increments a counter per actor pair.
At @neighborhood_threshold (3), both actors are bonded as neighbors (ETS + disk write).
Bonds are permanent once formed.

**Agency voting:** `tally_agency/1` aggregates `agency_votes` from all souls.
Thresholds: levels 1-2 require ≥1 endorser; levels 3-4 require ≥2 or ≥3.

**Initiative voting:** `vote_tally/0` aggregates `votes` from all active actors.
Quorum: simple majority of active actors (agency_level > 0).

**Domain-scoped credibility:** `confidence_scores: %{domain => float}` per actor.
Prevents cross-domain trust laundering. Updated by outcome→credibility feedback arc
(ContextBuffer gap entries → :credibility_degrade; tool success → :credibility_reinforce).

**Variance-aware endorsement gate:** at 3-interaction threshold, checks performance
consistency before bond promotion. High-variance performance → deferred endorsement.

ETS tables (public read, EDS writes only):
- `:crane_actor_directory` — `{actor_id, soul_map}`
- `:crane_interactions` — `{{a, b}, count}`
- `:crane_agency_votes` — `{{voter_id, target_id}, level}`
