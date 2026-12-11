# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""`crane setup`: the setup wizard. Writes crane.yaml and secrets/.

Interactive by default; fully scriptable with --non-interactive. Re-runnable: an
existing crane.yaml is loaded, its values are the defaults, and keys this version
does not know are kept. Keys are read with hidden input, written to
secrets/<provider-id>.key (mode 0600) and never echoed or placed in crane.yaml.
crane.yaml is written via a temp file and a rename, so Ctrl-C never leaves it
half-written.

Non-interactive example:

  ./crane setup --non-interactive \\
      --provider id=local,preset=ollama \\
      --provider id=mistral,preset=mistral,key_file=/path/to/mistral.key \\
      --model local/gpt-oss:20b=0/0 --model mistral/mistral-small-latest=0.15/0.6 \\
      --role workhorse=local/gpt-oss:20b --budget-monthly-usd 20 --autonomy guided --yes
"""
from __future__ import annotations

import argparse
import copy
import getpass
import os
import re
import sys
from typing import Any, Callable, Dict, List, Optional, Tuple

try:
    from crane_cli import hints as H
    from crane_cli import providers as P
    from crane_cli import yaml_out as Y
except ImportError:  # running from inside the package directory
    import hints as H  # type: ignore
    import providers as P  # type: ignore
    import yaml_out as Y  # type: ignore

try:
    from crane_cli import config as C
except ImportError:  # the schema module is optional for the wizard itself
    C = None  # type: ignore

try:
    from crane_cli import export as E
except ImportError:
    E = None  # type: ignore


# Used only when config.py is unavailable; config.DEFAULTS is the source of truth.
_FALLBACK_DEFAULTS: Dict[str, Any] = {
    "version": 1,
    "providers": [],
    "roles": {"workhorse": None, "stronger": None, "escalation": None, "small": None,
              "vision": None, "audit": []},
    "budget": {"mode": "enforce", "monthly_usd": 20, "hourly_burn_usd": 2, "calls_per_2h": 1500},
    "autonomy": {"preset": "guided", "overrides": {}},
    "egress": {"extra_domains": [], "gateway_calls_per_day": 5000},
    "sandbox": {"code_act": True, "require_fence": True},
    "channels": {"http_port": 4001, "engineer": {"enabled": False}, "mcp": {"enabled": False},
                 "telegram": {"enabled": False, "token_file": None, "operator_ids": []}},
    "memory": {"lessons": True},
    "identity": {"name": "crane", "concierge_name": "Concierge"},
}

SINGLE_ROLES = ("workhorse", "stronger", "escalation", "small", "vision")

INTRO = """\
crane setup
===========
This writes crane.yaml (the one file you edit) and the secrets/ directory. It asks:

  1. REQUIRED     where your models are served (a local server, a hosted provider,
                  or several) and which model plays which role;
  2. YOUR CHOICES budget, autonomy, code sandbox, memory, network extras. Each has a
                  safe default: press Enter to accept it;
  3. a summary, before anything is written.

Nothing leaves this machine during setup except requests to the model endpoints you
name: listing their models and, if you agree, a few tiny test calls. A key you paste
is stored in secrets/<provider>.key (readable by you only); it is never shown and
never written to crane.yaml. Ctrl-C at any point leaves crane.yaml as it was."""

PRICE_WHY = """\
crane refuses to call a model it cannot price: every call is checked against your
budget before it is made, and an unknown price would make the budget meaningless.
For a model running on your own machine, 0 is right."""

AUTONOMY_TEXT = {
    "observe": "crane records what it would change about itself and changes nothing; no "
               "background jobs beyond votes on your own requests.",
    "guided": "crane answers its own open needs: it may publish a helper script after a peer "
              "vote, write itself role notes, close stale needs, and investigate its own failures "
              "in two short windows a day; changes to actor documents (souls), forms, experiments "
              "and code stay record-only. Expect a small steady background spend, bounded by your "
              "budget.",
    "full": "everything in guided, and it also enacts soul edits (through the in-system arbiter), "
            "forms and actor-run experiments; code changes still stay record-only in this version. "
            "More background spend and more change you did not ask for.",
}

BUDGET_TEXT = {
    "enforce": "a cap refuses further calls once reached (a job can stop part-way; nothing "
               "overspends).",
    "alert": "caps only warn; calls continue (a runaway loop costs real money).",
    "observe": "spend is only recorded; no warning, no stop.",
}

NEXT_STEPS = """\
Next:
  ./crane up        build the images and start postgres, crane and the gateway
  ./crane doctor    check providers, the network perimeter, the store and the sandbox
  ./crane ask "Say hello and list what you can do."
Change anything later by editing crane.yaml or running ./crane setup again."""


class SetupError(Exception):
    """A problem the user must fix; the message is shown as-is."""


class Cancelled(Exception):
    pass


# --------------------------------------------------------------------------------------
# Terminal I/O (injectable for tests)
# --------------------------------------------------------------------------------------

class UI:
    def __init__(self, input_fn: Callable[[str], str] = input,
                 secret_fn: Callable[[str], str] = getpass.getpass,
                 out: Callable[[str], None] = print):
        self._input, self._secret, self._out = input_fn, secret_fn, out

    def say(self, text: str = "") -> None:
        self._out(text)

    def ask(self, prompt: str, default: Optional[str] = None) -> str:
        shown = f"{prompt} [{default}]: " if default not in (None, "") else f"{prompt}: "
        try:
            ans = self._input(shown)
        except EOFError:
            raise Cancelled() from None
        ans = (ans or "").strip()
        return ans if ans else (default or "")

    def secret(self, prompt: str) -> str:
        try:
            return (self._secret(prompt + ": ") or "").strip()
        except EOFError:
            raise Cancelled() from None

    def yes(self, prompt: str, default: bool) -> bool:
        while True:
            a = self.ask(prompt + (" [Y/n]" if default else " [y/N]"), "").lower()
            if not a:
                return default
            if a in ("y", "yes"):
                return True
            if a in ("n", "no"):
                return False
            self.say("  please answer y or n")

    def choose(self, prompt: str, options: List[str], default: str) -> str:
        while True:
            a = self.ask(f"{prompt} ({' / '.join(options)})", default).lower()
            if a in options:
                return a
            self.say(f"  choose one of: {', '.join(options)}")

    def number(self, prompt: str, default: Optional[float], minimum: float = 0.0,
               strictly_positive: bool = False) -> float:
        while True:
            a = self.ask(prompt, None if default is None else _fmt_num(default))
            try:
                v = float(a)
            except ValueError:
                self.say("  please type a number")
                continue
            if v < minimum or (strictly_positive and v <= 0):
                self.say("  must be " + ("greater than 0" if strictly_positive else f">= {minimum:g}"))
                continue
            return int(v) if v.is_integer() else v


def _fmt_num(v: float) -> str:
    return f"{v:g}"


def parse_selection(text: str, n: int) -> List[int]:
    """'1,3-5' -> [0, 2, 3, 4] (zero-based); raises ValueError on anything else."""
    out: List[int] = []
    for part in text.replace(" ", "").split(","):
        if not part:
            continue
        if "-" in part:
            a, b = part.split("-", 1)
            rng = range(int(a), int(b) + 1)
        else:
            rng = range(int(part), int(part) + 1)
        for i in rng:
            if not 1 <= i <= n:
                raise ValueError(f"{i} is not between 1 and {n}")
            if i - 1 not in out:
                out.append(i - 1)
    return out


# --------------------------------------------------------------------------------------
# crane.yaml load/save and secrets
# --------------------------------------------------------------------------------------

def defaults() -> Dict[str, Any]:
    return copy.deepcopy(C.DEFAULTS if C is not None else _FALLBACK_DEFAULTS)


def _merge(base: Any, over: Any) -> Any:
    if isinstance(base, dict) and isinstance(over, dict):
        out = copy.deepcopy(base)
        for k, v in over.items():
            out[k] = _merge(base[k], v) if k in base else copy.deepcopy(v)
        return out
    return copy.deepcopy(over)


def load_config(path: str) -> Optional[Dict[str, Any]]:
    """The existing crane.yaml merged over the defaults, or None if there is none."""
    if not os.path.exists(path):
        return None
    if C is not None:
        try:
            return C.load(path)
        except C.ConfigError as exc:
            raise SetupError(str(exc)) from None
    import yaml
    try:
        with open(path, encoding="utf-8") as fh:
            raw = yaml.safe_load(fh) or {}
    except (OSError, yaml.YAMLError) as exc:
        raise SetupError(f"{path}: cannot read: {exc}") from None
    if not isinstance(raw, dict):
        raise SetupError(f"{path}: the top level must be a mapping of keys")
    return _merge(defaults(), raw)


def save_config(path: str, cfg: Dict[str, Any]) -> None:
    Y.write_atomic(path, Y.dump(cfg))


def validate(cfg: Dict[str, Any], base_dir: str, check_files: bool) -> List[str]:
    if C is None:
        return []
    return C.validate(cfg, check_files=check_files, base_dir=base_dir)


def ensure_secrets(base_dir: str, cfg: Dict[str, Any]) -> List[str]:
    """Create the generated secrets if missing (export does this too; same function)."""
    names = ["operator.token", "pg_password", "release_cookie"]
    if (cfg.get("channels") or {}).get("engineer", {}).get("enabled"):
        names.append("engineer.token")
    created = []
    for n in names:
        existed = os.path.exists(os.path.join(base_dir, "secrets", n))
        if E is not None and hasattr(E, "ensure_secret"):
            E.ensure_secret(base_dir, n)
        else:
            import secrets as _s
            sdir = os.path.join(base_dir, "secrets")
            os.makedirs(sdir, mode=0o700, exist_ok=True)
            p = os.path.join(sdir, n)
            if not existed:
                fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(fd, "w") as fh:
                    fh.write(_s.token_urlsafe(32) + "\n")
        if not existed:
            created.append("secrets/" + n)
    return created


def _key_path(base_dir: str, p: Dict[str, Any]) -> Optional[str]:
    kf = p.get("key_file")
    if not kf:
        return None
    return kf if os.path.isabs(kf) else os.path.join(base_dir, kf)


def _read_existing_key(base_dir: str, p: Dict[str, Any]) -> Optional[str]:
    path = _key_path(base_dir, p)
    if path and os.path.exists(path):
        try:
            return P.read_key(path)
        except OSError:
            return None
    return None


def _unique_id(base: str, taken: List[str]) -> str:
    base = re.sub(r"[^a-z0-9_]", "_", base.lower()) or "p"
    if not base[0].isalpha():
        base = "p_" + base
    base = base[:31]
    if base not in taken and base not in P.RESERVED_IDS:
        return base
    for i in range(2, 100):
        c = f"{base[:28]}_{i}"
        if c not in taken:
            return c
    raise SetupError("could not find a free provider id")


def all_models(cfg: Dict[str, Any], hints: Optional[H.Hints]) -> List[P.ModelInfo]:
    """ModelInfo for every model in cfg, with hint tiers/families (prices are the user's)."""
    out: List[P.ModelInfo] = []
    for p in cfg.get("providers") or []:
        ms = P.models_from_yaml(p)
        P.apply_hints(ms, hints, P.host_of(str(p.get("base_url", ""))))
        out.extend(ms)
    return out


# --------------------------------------------------------------------------------------
# Interactive: providers
# --------------------------------------------------------------------------------------

class Session:
    """State of one setup run."""

    def __init__(self, path: str, ui: UI, hints: H.Hints):
        self.path = path
        self.base_dir = os.path.dirname(os.path.abspath(path))
        self.ui = ui
        self.hints = hints
        existing = load_config(path)
        self.rerun = existing is not None
        self.cfg = existing if existing is not None else defaults()
        self.pending_keys: Dict[str, str] = {}   # provider id -> key, written at the end
        self.probed: Dict[str, P.ModelInfo] = {}  # ref -> model with probe results

    # ---- providers ----
    def provider_step(self) -> None:
        ui = self.ui
        ui.say("")
        ui.say("PART 1 — REQUIRED: model providers")
        ui.say("-----------------------------------")
        while True:
            provs = self.cfg.setdefault("providers", [])
            if provs:
                ui.say("Providers so far:")
                for i, p in enumerate(provs, 1):
                    n = len(p.get("models") or [])
                    ui.say(f"  {i}. {p.get('id')}  {p.get('wire')}  {p.get('base_url')}  ({n} model(s))")
                a = ui.ask("[a]dd another, [r]emove one, or [c]ontinue", "c").lower()
            else:
                ui.say("No provider yet: add at least one.")
                a = "a"
            if a.startswith("c") and provs:
                return
            if a.startswith("r") and provs:
                n = ui.ask("Number of the provider to remove", "")
                try:
                    idx = parse_selection(n, len(provs))[0]
                except (ValueError, IndexError):
                    ui.say("  not a provider number")
                    continue
                gone = provs.pop(idx)
                self._clear_roles(gone.get("id"))
                ui.say(f"  removed {gone.get('id')} (its key file, if any, is left in secrets/)")
                continue
            if a.startswith("a"):
                self.add_provider()

    def _clear_roles(self, pid: str) -> None:
        roles = self.cfg.get("roles") or {}
        for r, v in list(roles.items()):
            if isinstance(v, str) and v.split("/", 1)[0] == pid:
                roles[r] = None
            elif isinstance(v, list):
                roles[r] = [x for x in v if not (isinstance(x, str) and x.split("/", 1)[0] == pid)]

    def add_provider(self) -> None:
        ui = self.ui
        ui.say("")
        ui.say("Where are your models served?")
        local = [p for p in P.PRESETS if p["local"]]
        hosted = [p for p in P.PRESETS if not p["local"]]
        order = local + hosted
        ui.say("  On this machine (no key needed):")
        for i, p in enumerate(local, 1):
            ui.say(f"    {i:>2}. {p['label']}")
        ui.say("  Hosted (an API key):")
        for i, p in enumerate(hosted, len(local) + 1):
            ui.say(f"    {i:>2}. {p['label']}" + ("  [Anthropic wire]" if p["wire"] == "anthropic" else ""))
        ui.say("     0. other (any OpenAI-compatible endpoint)")
        while True:
            a = ui.ask("Number", "1")
            try:
                n = int(a)
                if 0 <= n <= len(order):
                    break
            except ValueError:
                pass
            ui.say("  type a number from the list")
        pre = order[n - 1] if n else None
        taken = [p.get("id") for p in self.cfg.get("providers") or []]
        if pre:
            ui.say("")
            ui.say(f"{pre['label']}: {pre['notes']}")
            wire, base_url = pre["wire"], pre["base_url"]
        else:
            wire = ui.choose("Wire", list(P.WIRES), "openai")
            base_url = ""
        while True:
            pid = ui.ask("A short id for this provider (lowercase, used in model references)",
                         _unique_id(pre["name"] if pre else "custom", taken))
            if P.PROVIDER_ID_RX.match(pid) and pid not in P.RESERVED_IDS and pid not in taken:
                break
            ui.say("  lowercase letters, digits and '_', starting with a letter, not already used, "
                   "not 'gateway' or 'default'")
        while True:
            base_url = ui.ask("Base URL (without /chat/completions)", base_url or None).rstrip("/")
            if re.match(r"^https?://[^/\s]+", base_url) and not base_url.endswith(("/chat/completions", "/messages")):
                break
            ui.say("  an http(s) URL that stops before /chat/completions or /messages")
        key = None
        needs = pre["needs_key"] if pre else None
        if needs or needs is None or (pre and not pre["local"]):
            hint = f" (get one at {pre['key_url_hint']})" if pre and pre.get("key_url_hint") else ""
            ui.say(f"API key{hint}. Input is hidden. " +
                   ("Required." if needs else "Press Enter if this endpoint needs none."))
            key = ui.secret("Key") or None
        elif pre and pre["local"]:
            ui.say("A local server usually needs no key. If you started it with --api-key, say so.")
            if ui.yes("Does it need a key?", False):
                key = ui.secret("Key") or None
        models = self._list_with_retry(pid, wire, base_url, key, pre)
        if models is None:
            return
        base_url = self._last_url
        chosen = self._choose_models(models)
        if not chosen:
            ui.say("No model chosen: provider not added.")
            return
        self._maybe_probe(chosen, base_url, wire, key)
        if not self._prices(chosen, base_url):
            ui.say("Provider not added.")
            return
        entry = {"id": pid, "wire": wire, "base_url": base_url,
                 "key_file": f"secrets/{pid}.key" if key else None,
                 "models": [P.model_to_yaml(m) for m in chosen]}
        if key:
            self.pending_keys[pid] = key
        self.cfg.setdefault("providers", []).append(entry)
        for m in chosen:
            self.probed[m.ref] = m
        ui.say(f"Added {pid} with {len(chosen)} model(s).")

    def _candidates(self, base_url: str, pre: Optional[Dict[str, Any]]) -> List[str]:
        urls = [base_url]
        if pre and pre["local"] and "host.containers.internal" in base_url:
            urls.append(base_url.replace("host.containers.internal", "host.docker.internal"))
        return urls

    def _list_with_retry(self, pid, wire, base_url, key, pre) -> Optional[List[P.ModelInfo]]:
        ui = self.ui
        while True:
            last: Optional[P.ProviderError] = None
            for url in self._candidates(base_url, pre):
                ui.say(f"Listing models at {url} ...")
                try:
                    models = P.list_models(url, wire, key)
                except P.ProviderError as exc:
                    last = exc
                    ui.say(f"  {exc.kind}: {exc.args[0]}")
                    continue
                for m in models:
                    m.provider = pid
                P.apply_hints(models, self.hints, P.host_of(url))
                self._last_url = url
                if url != base_url:
                    ui.say(f"  reached it at {url}; using that.")
                return models
            ui.say("")
            if last is not None and last.kind == "auth":
                ui.say("The endpoint refused the key.")
            elif last is not None and last.kind == "unreachable" and pre and pre["local"]:
                ui.say("Is the server running and listening on 0.0.0.0 (see the note above)? If it is, "
                       "this setup container may simply not know your machine's name (Docker Engine on "
                       "Linux): type the model ids by hand; the gateway will reach it, and "
                       "'./crane provider test' checks it afterwards.")
            a = ui.ask("[r]etry, change the [u]RL, enter a new [k]ey, type model ids by [h]and, "
                       "or [s]kip this provider", "r").lower()
            if a.startswith("u"):
                base_url = ui.ask("Base URL", base_url).rstrip("/")
            elif a.startswith("k"):
                key = ui.secret("Key") or None
            elif a.startswith("h"):
                ids = ui.ask("Model ids, comma-separated", "")
                self._last_url = base_url
                return [P.ModelInfo(id=x.strip(), provider=pid, kind="chat", embedding=False, source="typed",
                                    local=P.is_local_url(base_url)) for x in ids.split(",") if x.strip()]
            elif a.startswith("s"):
                return None

    def _choose_models(self, models: List[P.ModelInfo]) -> List[P.ModelInfo]:
        ui = self.ui
        chat = [m for m in models if m.kind in (None, "chat")]
        other = len(models) - len(chat)
        shown = chat
        if len(chat) > 25:
            ui.say(f"{len(chat)} chat models listed" + (f" ({other} non-chat hidden)" if other else "") + ".")
            while True:
                f = ui.ask("Type part of a name to filter (e.g. 'mini', 'claude', 'llama'), or Enter for all", "")
                shown = [m for m in chat if f.lower() in m.id.lower()] if f else chat
                if shown:
                    break
                ui.say("  nothing matches")
        ui.say(P.format_table(shown[:200]))
        if other:
            ui.say(f"({other} embedding/audio/image/other models are not shown: crane's roles need chat models.)")
        default = "all" if len(shown) <= 12 else ""
        while True:
            a = ui.ask("Which models may crane call? Numbers like 1,3-5" + (", or 'all'" if default else ""),
                       default)
            if a == "all" and default:
                return list(shown)
            try:
                idx = parse_selection(a, min(len(shown), 200))
                if idx:
                    return [shown[i] for i in idx]
            except ValueError as exc:
                ui.say(f"  {exc}")
                continue
            ui.say("  choose at least one")

    def _maybe_probe(self, chosen: List[P.ModelInfo], base_url: str, wire: str, key: Optional[str]) -> None:
        ui = self.ui
        ui.say("")
        ui.say("A live probe checks what crane's loop needs: a plain answer with token counts, and one "
               "JSON object {\"thought\", \"tool\", \"params\"} on demand (crane parses that itself; it "
               "does not use native tool calling). It costs 2-3 tiny calls per model.")
        if not ui.yes(f"Probe the {len(chosen)} chosen model(s) now?", len(chosen) <= 6):
            return
        for m in chosen:
            r = P.probe_chat(base_url, wire, key, m.id, try_json_mode=m.json_mode)
            P.apply_probe(m, r)
            ui.say("  " + P._probe_text(r).replace("\n", "\n  "))
        unknown = [m for m in chosen if m.vision is None and m.probe != "failed"]
        if unknown and ui.yes(f"Check image input on {len(unknown)} model(s) whose listing does not say "
                              f"(one call each)?", False):
            for m in unknown:
                r = P.probe_vision(base_url, wire, key, m.id)
                m.vision = bool(r.vision_ok)
                m.source += ", vision probe"
                ui.say("  " + P._probe_text(r))

    def _prices(self, chosen: List[P.ModelInfo], base_url: str) -> bool:
        ui = self.ui
        local = P.is_local_url(base_url)
        need = [m for m in chosen if not m.priced or m.price_source]
        if not need:
            return True
        ui.say("")
        ui.say(PRICE_WHY)
        if self.hints.as_of and any(m.price_source for m in need):
            ui.say(f"Some prices below are pre-filled from the hints table (as of {self.hints.as_of}). "
                   "Hints age: check them against your provider's price page.")
        for m in list(chosen):
            if m.priced and not m.price_source:
                continue
            if m.priced:
                ui.say(f"{m.id}: {m.input_per_mtok:g} / {m.output_per_mtok:g} {m.currency} per million "
                       f"tokens (in / out), from {m.price_source}.")
                default = f"{m.input_per_mtok:g}/{m.output_per_mtok:g}/{m.currency}"
            else:
                ui.say(f"{m.id}: no price known.")
                default = "0/0/USD" if local else None
            while True:
                a = ui.ask("  price per million tokens as IN/OUT[/USD|EUR], or 'skip' to drop this model",
                           default)
                if a == "skip":
                    chosen.remove(m)
                    break
                try:
                    parts = a.split("/")
                    i, o = float(parts[0]), float(parts[1])
                    cur = parts[2].upper() if len(parts) > 2 else "USD"
                    if i < 0 or o < 0 or cur not in ("USD", "EUR"):
                        raise ValueError
                except (ValueError, IndexError):
                    ui.say("  e.g. 0.15/0.60 or 0/0 or 0.5/1.5/EUR")
                    continue
                if (i, o, cur) != (m.input_per_mtok, m.output_per_mtok, m.currency):
                    m.price_source = None
                m.input_per_mtok, m.output_per_mtok, m.currency = float(i), float(o), cur
                break
        return bool(chosen)

    # ---- roles ----
    def role_step(self) -> None:
        ui = self.ui
        ui.say("")
        ui.say("PART 1 — REQUIRED: roles")
        ui.say("------------------------")
        models = all_models(self.cfg, self.hints)
        for m in models:  # carry probe results from this session
            if m.ref in self.probed:
                pm = self.probed[m.ref]
                m.probe, m.params_b = pm.probe, pm.params_b or m.params_b
                m.tier_hint = m.tier_hint or pm.tier_hint
                if pm.local:
                    m.local = True
        s = P.suggest_roles(models)
        ui.say("Suggested (the rule: docs/PROVIDERS.md, 'How roles are suggested'):")
        ui.say(s.as_text())
        roles = self.cfg.setdefault("roles", {})
        current = {r: roles.get(r) for r in SINGLE_ROLES}
        current["audit"] = list(roles.get("audit") or [])
        if self.rerun and roles.get("workhorse"):
            ui.say("")
            ui.say("Current roles in crane.yaml:")
            for r in SINGLE_ROLES:
                ui.say(f"  {r:<10} {current[r]}")
            ui.say(f"  {'audit':<10} {current['audit']}")
            a = ui.choose("[k]eep the current roles, take the [s]uggestion, or [c]hange one by one",
                          ["k", "s", "c"], "k")
            if a == "s":
                roles.update(s.roles())
            elif a == "c":
                self._edit_roles(models, roles)
        else:
            if s.picks.get("workhorse") and ui.yes("Accept these roles?", True):
                roles.update(s.roles())
            else:
                roles.update({k: v for k, v in s.roles().items() if v})
                self._edit_roles(models, roles)
        if not roles.get("workhorse"):
            raise SetupError("no workhorse model: add a priced chat model and run setup again")

    def _edit_roles(self, models: List[P.ModelInfo], roles: Dict[str, Any]) -> None:
        ui = self.ui
        refs = [m.ref for m in models if m.kind in (None, "chat")]
        while True:
            ui.say("")
            for r in SINGLE_ROLES:
                ui.say(f"  {r:<10} {roles.get(r)}")
            ui.say(f"  {'audit':<10} {roles.get('audit')}")
            r = ui.ask("Role to change (workhorse, stronger, escalation, small, vision, audit), Enter when done", "")
            if not r:
                if roles.get("workhorse"):
                    return
                ui.say("  the workhorse is required")
                continue
            if r not in SINGLE_ROLES + ("audit",):
                ui.say("  not a role name")
                continue
            for i, ref in enumerate(refs, 1):
                ui.say(f"    {i:>3}. {ref}")
            ui.say("      0. none (use the fallback)" if r != "workhorse" else "")
            a = ui.ask("Numbers (up to 3, comma-separated)" if r == "audit" else "Number", "")
            try:
                if a.strip() == "0" and r != "workhorse":
                    roles[r] = [] if r == "audit" else None
                    continue
                idx = parse_selection(a, len(refs))
            except ValueError as exc:
                ui.say(f"  {exc}")
                continue
            if not idx:
                continue
            if r == "audit":
                roles[r] = [refs[i] for i in idx[:3]]
            else:
                pick = refs[idx[0]]
                if r == "vision":
                    m = next(x for x in models if x.ref == pick)
                    if m.vision is not True:
                        ui.say("  that model is not known to accept images; set vision: true on it only "
                               "if you are sure (crane.yaml), or run the vision probe")
                        continue
                roles[r] = pick

    # ---- part 2 ----
    def choices_step(self) -> None:
        ui, cfg = self.ui, self.cfg
        ui.say("")
        ui.say("PART 2 — YOUR CHOICES")
        ui.say("---------------------")
        ui.say("Each has a safe default; Enter keeps it.")
        b = cfg.setdefault("budget", {})
        ui.say("")
        ui.say("Budget mode:")
        for k, v in BUDGET_TEXT.items():
            ui.say(f"  {k:<8} {v}")
        b["mode"] = ui.choose("Budget mode", ["enforce", "alert", "observe"], b.get("mode") or "enforce")
        b["monthly_usd"] = ui.number("Monthly budget in USD (crane derives weekly and daily envelopes)",
                                     b.get("monthly_usd", 20), strictly_positive=True)
        a = cfg.setdefault("autonomy", {})
        ui.say("")
        ui.say("Autonomy: what crane does on its own, and may spend doing it.")
        for k, v in AUTONOMY_TEXT.items():
            ui.say(f"  {k:<8} {v}")
        a["preset"] = ui.choose("Autonomy", ["observe", "guided", "full"], a.get("preset") or "guided")
        a.setdefault("overrides", {})
        sb = cfg.setdefault("sandbox", {})
        ui.say("")
        ui.say("Code sandbox: builder actors may run model-written Python inside a kernel fence with no "
               "network. Off removes that capability; on runs code you did not read, fenced.")
        sb["code_act"] = ui.yes("Allow code execution in the sandbox?", bool(sb.get("code_act", True)))
        mem = cfg.setdefault("memory", {})
        ui.say("")
        ui.say("Lessons: after each job crane extracts a lesson and shows relevant ones later. "
               "Costs about one extra model call per job.")
        mem["lessons"] = ui.yes("Keep lessons?", bool(mem.get("lessons", True)))
        eg = cfg.setdefault("egress", {})
        ui.say("")
        ui.say("Extra egress: hosts crane's tools may reach beyond your providers. Each one is a "
               "place data could go. Default: none.")
        cur = ", ".join(eg.get("extra_domains") or []) or "none"
        while True:
            d = ui.ask("Extra domains (comma-separated, .suffix for a whole domain, 'none')", cur)
            doms = [] if d.strip().lower() == "none" else [x.strip().lower() for x in d.split(",") if x.strip()]
            bad = [x for x in doms if not re.match(r"^\.?(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$", x)]
            if not bad:
                eg["extra_domains"] = doms
                break
            ui.say("  not a host name: " + ", ".join(bad))
        ch = cfg.setdefault("channels", {})
        ui.say("")
        ui.say("Engineer access: a second bearer token (secrets/engineer.token) for an external "
               "engineering agent that may submit work. Another credential to guard.")
        ch.setdefault("engineer", {})["enabled"] = ui.yes("Enable the engineer token?",
                                                          bool(ch.get("engineer", {}).get("enabled")))
        ui.say("")
        ui.say("MCP server: expose crane's tools to MCP clients, behind the operator token. crane is an "
               "MCP server only: it cannot use tools from other MCP servers yet.")
        ch.setdefault("mcp", {})["enabled"] = ui.yes("Enable the MCP server?",
                                                     bool(ch.get("mcp", {}).get("enabled")))

    # ---- summary and write ----
    def finish(self, confirm: bool = True) -> int:
        ui, cfg = self.ui, self.cfg
        ui.say("")
        ui.say("Summary")
        ui.say("-------")
        ui.say(summary(cfg))
        problems = validate(cfg, self.base_dir, check_files=False)
        if problems:
            ui.say("crane.yaml would have these problems:")
            for p in problems:
                ui.say("  - " + p)
            if confirm and not ui.yes("Write it anyway (crane will refuse to start until fixed)?", False):
                raise Cancelled()
            if not confirm:
                return 2
        if confirm and not ui.yes(f"Write {os.path.basename(self.path)}?", True):
            raise Cancelled()
        written = self.write()
        ui.say("Wrote: " + ", ".join(written))
        ui.say("")
        ui.say(NEXT_STEPS)
        return 0

    def write(self) -> List[str]:
        written = []
        for pid, key in self.pending_keys.items():
            written.append(P.store_key(self.base_dir, pid, key))
        save_config(self.path, self.cfg)
        written.append(os.path.basename(self.path))
        written.extend(ensure_secrets(self.base_dir, self.cfg))
        return written


def summary(cfg: Dict[str, Any]) -> str:
    lines = []
    for p in cfg.get("providers") or []:
        lines.append(f"provider {p.get('id')}: {p.get('wire')} {p.get('base_url')}, key "
                     f"{p.get('key_file') or 'none'}, models: " +
                     ", ".join(str(m.get('id')) for m in p.get("models") or []))
    roles = cfg.get("roles") or {}
    for r in SINGLE_ROLES:
        lines.append(f"role {r}: {roles.get(r) or '(fallback)'}")
    lines.append(f"role audit: {roles.get('audit') or '(3 x stronger)'}")
    b = cfg.get("budget") or {}
    lines.append(f"budget: {b.get('mode')}, {b.get('monthly_usd')} USD a month")
    lines.append(f"autonomy: {(cfg.get('autonomy') or {}).get('preset')}"
                 + (f" with overrides {cfg['autonomy'].get('overrides')}" if (cfg.get('autonomy') or {}).get('overrides') else ""))
    lines.append(f"code sandbox: {'on' if (cfg.get('sandbox') or {}).get('code_act') else 'off'}; "
                 f"lessons: {'on' if (cfg.get('memory') or {}).get('lessons') else 'off'}")
    lines.append("extra egress: " + (", ".join((cfg.get("egress") or {}).get("extra_domains") or []) or "none"))
    ch = cfg.get("channels") or {}
    lines.append(f"engineer token: {'on' if ch.get('engineer', {}).get('enabled') else 'off'}; "
                 f"MCP server: {'on' if ch.get('mcp', {}).get('enabled') else 'off'}")
    return "\n".join(lines)


def run_interactive(path: str, ui: UI, hints: H.Hints) -> int:
    ui.say(INTRO)
    s = Session(path, ui, hints)
    if s.rerun:
        ui.say("")
        ui.say(f"Found {os.path.basename(path)}: its values are the defaults below; keys this setup "
               "does not know are kept.")
    _hint_notice(ui, hints)
    s.provider_step()
    s.role_step()
    s.choices_step()
    return s.finish(confirm=True)


def _hint_notice(ui: UI, hints: H.Hints) -> None:
    ui.say("")
    if hints.families:
        ui.say(f"Model hints: a table as of {hints.as_of or 'an unknown date'} fills in prices and tiers a "
               "provider does not publish. Hints age; every value taken from it is shown with its "
               "source, and you can change it." +
               (f" Your overrides: {os.path.basename(hints.local_file)}." if hints.local_file else ""))
        stale = hints.staleness()
        if stale:
            ui.say(stale)
    else:
        ui.say("No model hints loaded: prices and tiers come only from your providers and from you.")
    for p in hints.problems:
        ui.say("hints: " + p)


# --------------------------------------------------------------------------------------
# Non-interactive
# --------------------------------------------------------------------------------------

def _kv(spec: str) -> Dict[str, str]:
    out = {}
    for part in spec.split(","):
        if not part.strip():
            continue
        if "=" not in part:
            raise SetupError(f"--provider expects key=value pairs, got {part!r}")
        k, v = part.split("=", 1)
        out[k.strip()] = v.strip()
    return out


def _onoff(v: Optional[str]) -> Optional[bool]:
    if v is None:
        return None
    if v.lower() in ("on", "true", "yes", "1"):
        return True
    if v.lower() in ("off", "false", "no", "0"):
        return False
    raise SetupError(f"expected on or off, got {v!r}")


def run_noninteractive(args, ui: UI, hints: H.Hints) -> int:
    s = Session(args.config, ui, hints)
    cfg = s.cfg
    provs = cfg.setdefault("providers", [])
    keys: Dict[str, Optional[str]] = {}
    for spec in args.provider or []:
        kv = _kv(spec)
        pid = kv.get("id")
        if not pid or not P.PROVIDER_ID_RX.match(pid) or pid in P.RESERVED_IDS:
            raise SetupError(f"--provider needs a valid id (got {pid!r})")
        pre = P.preset(kv["preset"]) if kv.get("preset") else None
        if kv.get("preset") and not pre:
            raise SetupError(f"no preset {kv['preset']!r}; see 'crane provider list-presets'")
        entry = next((p for p in provs if p.get("id") == pid), None)
        if entry is None:
            entry = {"id": pid, "wire": None, "base_url": None, "key_file": None, "models": []}
            provs.append(entry)
        entry["wire"] = kv.get("wire") or (pre or {}).get("wire") or entry.get("wire") or "openai"
        entry["base_url"] = (kv.get("base_url") or (pre or {}).get("base_url") or entry.get("base_url") or "").rstrip("/")
        if not entry["base_url"]:
            raise SetupError(f"provider {pid}: give base_url= or preset=")
        kf = kv.get("key_file")
        if kf:
            src = kf if os.path.isabs(kf) else os.path.join(s.base_dir, kf)
            try:
                key = P.read_key(src)
            except OSError as exc:
                raise SetupError(f"provider {pid}: cannot read key file ({type(exc).__name__})") from None
            if not key:
                raise SetupError(f"provider {pid}: the key file is empty")
            keys[pid] = key
            if re.match(r"^secrets/[A-Za-z0-9][A-Za-z0-9._-]*$", kf) and os.path.exists(src):
                entry["key_file"] = kf
            else:
                s.pending_keys[pid] = key
                entry["key_file"] = f"secrets/{pid}.key"
        else:
            keys[pid] = _read_existing_key(s.base_dir, entry)
    # explicit models
    for spec in args.model or []:
        ref, _, price = spec.rpartition("=")
        pid, _, mid = ref.partition("/")
        entry = next((p for p in provs if p.get("id") == pid), None)
        if entry is None or not mid:
            raise SetupError(f"--model {spec!r}: expected PROVIDER/MODEL=IN/OUT[/CUR] for a known provider")
        parts = price.split("/")
        try:
            i, o = float(parts[0]), float(parts[1])
        except (ValueError, IndexError):
            raise SetupError(f"--model {spec!r}: price must be IN/OUT per million tokens") from None
        m = {"id": mid, "input_per_mtok": P._clean_num(i), "output_per_mtok": P._clean_num(o),
             "currency": parts[2].upper() if len(parts) > 2 else "USD"}
        ms = entry.setdefault("models", [])
        old = next((x for x in ms if x.get("id") == mid), None)
        if old is not None:
            old.update(m)
        else:
            ms.append(m)
    # optional discovery: fill context/vision of declared models from the live listing
    if args.discover:
        for entry in provs:
            pid = entry.get("id")
            if args.provider and pid not in keys:
                continue
            try:
                listed = {m.id: m for m in P.list_models(entry["base_url"], entry.get("wire", "openai"), keys.get(pid))}
            except P.ProviderError as exc:
                raise SetupError(f"provider {pid}: {exc.kind}: {exc.args[0]}") from None
            P.apply_hints(listed.values(), hints, P.host_of(entry["base_url"]))
            ui.say(f"{pid}: {len(listed)} model(s) listed")
            for m in entry.get("models") or []:
                li = listed.get(m.get("id"))
                if li is None:
                    ui.say(f"  warning: {m.get('id')} is not in {pid}'s listing")
                    continue
                if li.context and "context" not in m:
                    m["context"] = li.context
                if li.vision is not None and "vision" not in m:
                    m["vision"] = li.vision
                if li.json_mode is not None and "json_mode" not in m:
                    m["json_mode"] = li.json_mode
    roles = cfg.setdefault("roles", {})
    for spec in args.role or []:
        r, _, ref = spec.partition("=")
        if r == "audit":
            roles["audit"] = [x for x in ref.split(",") if x]
        elif r in SINGLE_ROLES:
            roles[r] = ref or None
        else:
            raise SetupError(f"--role {spec!r}: unknown role")
    if args.suggest_roles:
        sug = P.suggest_roles(all_models(cfg, hints))
        ui.say(sug.as_text())
        given = {spec.partition("=")[0] for spec in args.role or []}
        for r, v in sug.roles().items():
            if r not in given:
                roles[r] = v
    if args.budget_mode:
        cfg.setdefault("budget", {})["mode"] = args.budget_mode
    if args.budget_monthly_usd is not None:
        cfg.setdefault("budget", {})["monthly_usd"] = P._clean_num(args.budget_monthly_usd)
    if args.autonomy:
        cfg.setdefault("autonomy", {})["preset"] = args.autonomy
    for name, path in (("code_act", ("sandbox", "code_act")), ("lessons", ("memory", "lessons"))):
        v = _onoff(getattr(args, name))
        if v is not None:
            cfg.setdefault(path[0], {})[path[1]] = v
    for name in ("engineer", "mcp"):
        v = _onoff(getattr(args, name))
        if v is not None:
            cfg.setdefault("channels", {}).setdefault(name, {})["enabled"] = v
    if args.no_extra_domains:
        cfg.setdefault("egress", {})["extra_domains"] = []
    if args.extra_domain:
        cfg.setdefault("egress", {})["extra_domains"] = [d.lower() for d in args.extra_domain]
    ui.say(summary(cfg))
    problems = validate(cfg, s.base_dir, check_files=False)
    if problems:
        ui.say("Not written: crane.yaml would have these problems:")
        for p in problems:
            ui.say("  - " + p)
        return 2
    if not args.yes:
        ui.say("Dry run: nothing written. Add --yes to write.")
        return 0
    written = s.write()
    ui.say("Wrote: " + ", ".join(written))
    ui.say(NEXT_STEPS)
    return 0


# --------------------------------------------------------------------------------------
# Entry point
# --------------------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(prog="crane setup", description="Write crane.yaml and secrets/.",
                                 formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    ap.add_argument("--config", default="crane.yaml")
    ap.add_argument("--non-interactive", action="store_true")
    ap.add_argument("--provider", action="append", metavar="id=..,preset=..|wire=..,base_url=..,key_file=..")
    ap.add_argument("--model", action="append", metavar="PROVIDER/MODEL=IN/OUT[/CUR]")
    ap.add_argument("--discover", action="store_true", help="list each provider's models to fill context/vision")
    ap.add_argument("--role", action="append", metavar="ROLE=PROVIDER/MODEL (audit=a,b,c)")
    ap.add_argument("--suggest-roles", action="store_true", help="fill roles not given with the suggestion")
    ap.add_argument("--budget-mode", choices=["enforce", "alert", "observe"])
    ap.add_argument("--budget-monthly-usd", type=float)
    ap.add_argument("--autonomy", choices=["observe", "guided", "full"])
    ap.add_argument("--code-act", metavar="on|off")
    ap.add_argument("--lessons", metavar="on|off")
    ap.add_argument("--engineer", metavar="on|off")
    ap.add_argument("--mcp", metavar="on|off")
    ap.add_argument("--extra-domain", action="append")
    ap.add_argument("--no-extra-domains", action="store_true")
    ap.add_argument("--no-hints", action="store_true", help="do not use the model hints table")
    ap.add_argument("--yes", action="store_true", help="write without asking")
    return ap


def main(argv: Optional[List[str]] = None, ui: Optional[UI] = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] == "setup":
        argv = argv[1:]
    args = build_parser().parse_args(argv)
    ui = ui or UI()
    base_dir = os.path.dirname(os.path.abspath(args.config))
    hints = H.Hints.empty() if args.no_hints else H.load(local_dir=base_dir)
    try:
        if args.non_interactive:
            return run_noninteractive(args, ui, hints)
        return run_interactive(args.config, ui, hints)
    except (Cancelled, KeyboardInterrupt):
        ui.say("")
        ui.say(f"Setup cancelled: {os.path.basename(args.config)} is unchanged.")
        return 130
    except SetupError as exc:
        ui.say(f"setup: {exc}")
        return 2
    except P.ProviderError as exc:
        ui.say(f"setup: {exc.kind}: {exc.args[0]}")
        return 2


if __name__ == "__main__":
    sys.exit(main())
