# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Optional, dated model hints: enrich missing metadata and break ties.

The hints table (``data/model-hints.json``) is advisory. A provider's own model
listing always wins; a hint only fills a field the listing left empty. Hints age:
every entry carries a source and a confidence grade, and the table carries an
``as_of`` month. The wizard shows a price taken from hints as a pre-filled,
editable value labelled with that source and date, never silently.

A user file ``model-hints.local.json`` beside ``crane.yaml`` (same format) is
read first: an entry with the same ``match`` replaces the shipped one, a new
entry is tried before every shipped entry.

Everything here works with no hints at all: ``Hints.empty()``.
"""
from __future__ import annotations

import datetime
import json
import os
import re
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional

DATA_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "data", "model-hints.json")
LOCAL_FILE_NAME = "model-hints.local.json"

TIERS = ("small", "workhorse", "stronger", "escalation")
TIER_RANK = {t: i for i, t in enumerate(TIERS)}
CONFIDENCE = ("official", "aggregator", "community")

# After this many days the wizard says the table may be stale.
STALE_AFTER_DAYS = 120


@dataclass
class HintEntry:
    match: str
    vendor_family: Optional[str] = None
    tier: Optional[str] = None
    vision: Optional[bool] = None
    context: Optional[int] = None
    input_per_mtok: Optional[float] = None
    output_per_mtok: Optional[float] = None
    currency: str = "USD"
    source: Optional[str] = None
    confidence: str = "community"
    suggest: bool = True
    note: Optional[str] = None
    host: Optional[str] = None  # price applies only on this API host (suffix match)
    origin: str = "shipped"  # "shipped" or "local"
    _rx: Any = field(default=None, repr=False, compare=False)

    def matches(self, model_id: str) -> bool:
        if self._rx is None:
            self._rx = re.compile(self.match, re.I)
        return bool(self._rx.search(model_id))

    def price_applies(self, host: Optional[str]) -> bool:
        """A price is host-specific when ``host`` is set: the same open-weight
        model costs different amounts on different hosts."""
        if self.input_per_mtok is None or self.output_per_mtok is None:
            return False
        if not self.host:
            return True
        return bool(host) and (host == self.host or host.endswith("." + self.host))


@dataclass
class Hints:
    as_of: Optional[str] = None
    note: Optional[str] = None
    families: List[HintEntry] = field(default_factory=list)
    local_file: Optional[str] = None
    problems: List[str] = field(default_factory=list)

    @classmethod
    def empty(cls) -> "Hints":
        return cls()

    def lookup(self, model_id: str, host: Optional[str] = None) -> Optional[HintEntry]:
        """First entry whose regex matches the model id (local entries first).

        Entries pinned to another host are skipped, so a host-specific price never
        leaks onto a different host; an unpinned entry for the same id still matches.
        """
        for e in self.families:
            try:
                if not e.matches(model_id):
                    continue
            except re.error:
                continue
            if e.host and not e.price_applies(host):
                continue
            return e
        return None

    def label(self, entry: HintEntry) -> str:
        """Human label for a value taken from this entry: source, grade and date."""
        where = "your " + LOCAL_FILE_NAME if entry.origin == "local" else "shipped hints"
        parts = [where]
        if self.as_of and entry.origin != "local":
            parts.append("as of " + self.as_of)
        parts.append(entry.confidence)
        if entry.source:
            parts.append(entry.source)
        return ", ".join(parts)

    def staleness(self, today: Optional[datetime.date] = None) -> Optional[str]:
        """A warning sentence when the table is older than STALE_AFTER_DAYS, else None."""
        if not self.as_of:
            return None
        try:
            parts = [int(p) for p in self.as_of.split("-")]
            d = datetime.date(parts[0], parts[1], parts[2] if len(parts) > 2 else 1)
        except (ValueError, IndexError):
            return None
        today = today or datetime.date.today()
        age = (today - d).days
        if age > STALE_AFTER_DAYS:
            return (f"The hints table is from {self.as_of} ({age} days old). Prices and model "
                    f"names change often: check each pre-filled value against your provider.")
        return None


def _entry_from(d: Dict[str, Any], origin: str) -> HintEntry:
    def num(k):
        v = d.get(k)
        return float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) else None

    ctx = d.get("context")
    tier = d.get("tier")
    conf = d.get("confidence", "community")
    e = HintEntry(
        match=str(d["match"]),
        vendor_family=d.get("vendor_family"),
        tier=tier if tier in TIERS else None,
        vision=d.get("vision") if isinstance(d.get("vision"), bool) else None,
        context=int(ctx) if isinstance(ctx, int) and not isinstance(ctx, bool) and ctx > 0 else None,
        input_per_mtok=num("input_per_mtok"),
        output_per_mtok=num("output_per_mtok"),
        currency=str(d.get("currency") or "USD"),
        source=d.get("source"),
        confidence=conf if conf in CONFIDENCE else "community",
        suggest=bool(d.get("suggest", True)),
        note=d.get("note"),
        host=d.get("host"),
        origin=origin,
    )
    re.compile(e.match)  # raises re.error for a bad pattern; caller reports it
    return e


def _read(path: str) -> Dict[str, Any]:
    with open(path, encoding="utf-8") as fh:
        doc = json.load(fh)
    if not isinstance(doc, dict) or not isinstance(doc.get("families", []), list):
        raise ValueError("expected an object with a 'families' list")
    return doc


def load(shipped_path: Optional[str] = DATA_FILE, local_dir: Optional[str] = None) -> Hints:
    """Load the shipped table and, if present, ``<local_dir>/model-hints.local.json``.

    Never raises: a missing or broken file yields fewer hints and a line in
    ``Hints.problems`` that the wizard prints.
    """
    h = Hints()
    shipped: List[HintEntry] = []
    if shipped_path and os.path.exists(shipped_path):
        try:
            doc = _read(shipped_path)
            h.as_of = doc.get("as_of")
            h.note = doc.get("note")
            for d in doc.get("families", []):
                try:
                    shipped.append(_entry_from(d, "shipped"))
                except (KeyError, re.error, TypeError, ValueError) as exc:
                    h.problems.append(f"shipped hints: skipped an entry ({type(exc).__name__})")
        except (OSError, ValueError) as exc:
            h.problems.append(f"shipped hints could not be read: {exc}")
    local: List[HintEntry] = []
    if local_dir:
        lp = os.path.join(local_dir, LOCAL_FILE_NAME)
        if os.path.exists(lp):
            h.local_file = lp
            try:
                for d in _read(lp).get("families", []):
                    try:
                        local.append(_entry_from(d, "local"))
                    except (KeyError, re.error, TypeError, ValueError) as exc:
                        h.problems.append(f"{LOCAL_FILE_NAME}: skipped an entry ({type(exc).__name__})")
            except (OSError, ValueError) as exc:
                h.problems.append(f"{LOCAL_FILE_NAME} could not be read: {exc}")
    overridden = {e.match for e in local}
    h.families = local + [e for e in shipped if e.match not in overridden]
    return h
