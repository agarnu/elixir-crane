# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""The operator's client: ask, chat, status (and wait-health, used by `./crane up`).

Talks to the gateway's inbound door at http://127.0.0.1:<channels.http_port> (override
with CRANE_URL) with the token in secrets/operator.token. Stdlib only.
"""

from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request
from typing import Any, Dict, List, Optional, Tuple

TERMINAL_TYPES = ("done", "auto_done", "error")
POLL_SECONDS = 2.0
TOKEN_FILE = os.path.join("secrets", "operator.token")


class ClientError(Exception):
    """A transport, authentication or protocol failure, already phrased for the user."""


# ── connection details ────────────────────────────────────────────────────────


def base_url(workdir: str = ".") -> str:
    env = os.environ.get("CRANE_URL")
    if env:
        return env.rstrip("/")
    port = 4001
    try:
        from . import config as C
        cfg = C.load(os.path.join(workdir, "crane.yaml"))
        p = cfg.get("channels", {}).get("http_port")
        if isinstance(p, int) and not isinstance(p, bool):
            port = p
    except Exception:
        pass  # no crane.yaml or no PyYAML: the default port is the best guess
    return f"http://127.0.0.1:{port}"


def read_token(workdir: str = ".") -> str:
    path = os.path.join(workdir, TOKEN_FILE)
    try:
        with open(path, "r", encoding="utf-8") as fh:
            token = fh.read().strip()
    except OSError as e:
        raise ClientError(f"cannot read {TOKEN_FILE} ({e.strerror}); run ./crane setup") from e
    if not token:
        raise ClientError(f"{TOKEN_FILE} is empty; run ./crane setup")
    return token


def http_json(method: str, url: str, token: Optional[str] = None, body: Any = None,
              timeout: float = 30.0) -> Tuple[int, Any]:
    """One request; returns (status, parsed JSON or raw text). Never raises on HTTP status."""
    data = None
    headers = {"Accept": "application/json"}
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            status, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
    except (urllib.error.URLError, OSError) as e:
        reason = getattr(e, "reason", e)
        raise ClientError(f"cannot reach crane at {url.split('/', 3)[:3][-1]} ({reason}); "
                          "is the stack up? try ./crane status or ./crane doctor") from e
    text = raw.decode("utf-8", "replace")
    try:
        return status, json.loads(text)
    except ValueError:
        return status, text


# ── jobs ──────────────────────────────────────────────────────────────────────


def submit(url: str, token: str, goal: str, max_steps: Optional[int] = None) -> Dict[str, Any]:
    """Submit a job with the operator's standing (POST /operator/tasks).

    A node without that route (HTTP 404) gets the external-agent route /tasks instead.
    """
    body: Dict[str, Any] = {"goal": goal, "submitter": "operator", "role": "user"}
    if max_steps:
        body["max_steps"] = max_steps
    status, doc = http_json("POST", f"{url}/operator/tasks", token, body)
    if status == 404:
        status, doc = http_json("POST", f"{url}/tasks", token, body)
    if status == 401:
        raise ClientError("the gateway refused the operator token (401); "
                          "was secrets/operator.token changed after ./crane up?")
    if status != 201 or not isinstance(doc, dict) or not doc.get("job_id"):
        raise ClientError(f"submitting the task failed: HTTP {status}: {_short(doc)}")
    return doc


def events(url: str, token: str, job_id: str) -> List[Dict[str, Any]]:
    status, doc = http_json("GET", f"{url}/jobs/{job_id}/events?limit=200", token)
    if status != 200 or not isinstance(doc, dict):
        return []
    rows = doc.get("events")
    return [r for r in rows if isinstance(r, dict)] if isinstance(rows, list) else []


def event_type(ev: Dict[str, Any]) -> Optional[str]:
    t = ev.get("type", ev.get("event_type"))
    return t if isinstance(t, str) else None


def _job_level(ev: Dict[str, Any]) -> bool:
    """A job's stream carries two kinds of `done` row: one written by the reasoning loop
    when its last step ends (payload has `step`), and the job's own, written when the job
    process finishes (payload has `steps` and the answer). Only the second ends the wait."""
    if event_type(ev) != "done":
        return True
    body = ev.get("payload", ev.get("data"))
    return isinstance(body, dict) and ("steps" in body or "answer" in body)


def find_terminal(rows: List[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    """The terminal event (done/auto_done/error), if any. Order of rows does not matter."""
    terminal = [r for r in rows if event_type(r) in TERMINAL_TYPES and _job_level(r)]
    if not terminal:
        return None
    # Prefer a success over an error when both are present (a step error that the
    # job then recovered from), and the newest by id when ids are numeric.
    def rank(r: Dict[str, Any]) -> Tuple[int, int]:
        rid = r.get("id")
        return (0 if event_type(r) == "error" else 1, rid if isinstance(rid, int) else 0)
    return max(terminal, key=rank)


def extract_result(ev: Dict[str, Any]) -> Optional[str]:
    """Pull human-readable result text out of one terminal event row.

    Expects a row like {"id": 12, "type": "done", "payload": {...}, "at": "..."}; the
    body may also be under "data". Inside it, the first non-empty string among
    result / answer / text / error / reason is returned. A non-string result is
    rendered as JSON. Returns None when nothing usable is there (the caller then
    falls back to the board item, and finally prints the raw event).
    """
    body = ev.get("payload", ev.get("data"))
    if not isinstance(body, dict):
        return body if isinstance(body, str) and body.strip() else None
    for key in ("answer", "result", "text", "error", "reason"):
        v = body.get(key)
        if isinstance(v, str) and v.strip():
            return v
        if isinstance(v, (dict, list)) and v:
            return json.dumps(v, indent=2, ensure_ascii=False)
    return None


def board_result(url: str, token: str, board_id: Optional[str]) -> Optional[str]:
    """Fallback: the blackboard item created by /tasks may carry the outcome."""
    if not board_id:
        return None
    status, doc = http_json("GET", f"{url}/board/{board_id}", token)
    if status != 200 or not isinstance(doc, dict):
        return None
    for key in ("result", "answer", "resolution", "outcome", "summary"):
        v = doc.get(key)
        if isinstance(v, str) and v.strip():
            return v
    return None


def wait(url: str, token: str, job_id: str, timeout: float,
         progress: Optional[Any] = None) -> Optional[Dict[str, Any]]:
    deadline = time.monotonic() + timeout
    seen = 0
    while True:
        rows = events(url, token, job_id)
        if progress and len(rows) != seen:
            progress(len(rows))
            seen = len(rows)
        ev = find_terminal(rows)
        if ev is not None:
            return ev
        if time.monotonic() >= deadline:
            return None
        time.sleep(POLL_SECONDS)


def send_turn(url: str, token: str, text: str, timeout: float,
              max_steps: Optional[int] = None, progress: Optional[Any] = None) -> Dict[str, Any]:
    """The one transport for ask and chat: submit `text`, wait, return the outcome.

    Returns {"job_id", "status": done|error|timeout, "text", "event"}. A conversation
    endpoint can replace this function without touching its callers.
    """
    sub = submit(url, token, text, max_steps)
    job_id = str(sub["job_id"])
    ev = wait(url, token, job_id, timeout, progress)
    if ev is None:
        return {"job_id": job_id, "status": "timeout", "text": None, "event": None}
    text_out = extract_result(ev)
    if text_out is None and event_type(ev) != "error":
        text_out = board_result(url, token, sub.get("blackboard_id"))
    return {"job_id": job_id, "status": "error" if event_type(ev) == "error" else "done",
            "text": text_out, "event": ev}


def message_turn(url: str, token: str, text: str, conversation_id: str,
                 timeout: float) -> Optional[Dict[str, Any]]:
    """One turn on the operator's conversation (POST /channel/operator/message).

    Returns {"status": "done", "text"} or None when the node has no such route (HTTP 404).
    """
    body = {"text": text, "conversation_id": conversation_id}
    status, doc = http_json("POST", f"{url}/channel/operator/message", token, body, timeout=timeout)
    if status == 404:
        return None
    if status == 401:
        raise ClientError("the operator token was refused (401); is CRANE_OPERATOR_ALLOWED_TOKENS "
                          "(or its _SHA256 form) set on the node?")
    if status != 200 or not isinstance(doc, dict):
        raise ClientError(f"the message failed: HTTP {status}: {_short(doc)}")
    replies = doc.get("replies")
    if isinstance(replies, list):
        text_out = "\n\n".join(r if isinstance(r, str) else json.dumps(r) for r in replies)
    else:
        text_out = replies if isinstance(replies, str) else json.dumps(replies)
    return {"status": "done", "text": text_out}


def pending(url: str, token: str) -> Dict[str, Any]:
    status, doc = http_json("GET", f"{url}/operator/pending", token)
    if status == 401:
        raise ClientError("the operator token was refused (401); is CRANE_OPERATOR_ALLOWED_TOKENS "
                          "(or its _SHA256 form) set on the node?")
    if status != 200 or not isinstance(doc, dict):
        raise ClientError(f"reading what waits on you failed: HTTP {status}: {_short(doc)}")
    return doc


def decide(url: str, token: str, ref: str, stance: str, reason: str) -> Tuple[int, Any]:
    body = {"ref": ref, "stance": stance, "reason": reason}
    return http_json("POST", f"{url}/operator/decisions", token, body)


def ack(url: str, token: str, ids: List[str]) -> int:
    done = 0
    for mid in ids:
        status, _ = http_json("POST", f"{url}/channel/operator/outbox/ack", token, {"id": mid})
        done += 1 if status == 200 else 0
    return done


def _age(seconds: Any) -> str:
    if not isinstance(seconds, int):
        return "?"
    for unit, size in (("d", 86400), ("h", 3600), ("m", 60)):
        if seconds >= size:
            return f"{seconds // size}{unit}"
    return f"{seconds}s"


def render_pending(doc: Dict[str, Any]) -> str:
    lines: List[str] = []
    signoffs = doc.get("signoffs") or []
    pipelines = doc.get("pipelines") or []
    board = doc.get("board") or []
    outbox = doc.get("outbox") or []
    if signoffs or pipelines:
        lines.append("Decisions waiting on you (./crane decide <ref> assent|dissent --reason ...):")
        for s in signoffs:
            lines.append(f"  {s.get('ref')}  [{_age(s.get('age_seconds'))}]  {s.get('asked')}")
            for key in ("why", "because", "recommendation"):
                if s.get(key):
                    lines.append(f"      {key}: {s[key]}")
        for p in pipelines:
            lines.append(f"  {p.get('ref')}  [{_age(p.get('age_seconds'))}]  {p.get('kind')}: "
                         f"{p.get('asked')}  (by {p.get('by')})")
    if board:
        lines.append("Board items addressed to you:")
        for b in board:
            lines.append(f"  {b.get('id')}  [{b.get('status')}]  {b.get('title')}")
    if outbox:
        lines.append("Messages:")
        for m in outbox:
            lines.append(f"  {m.get('id')}  {m.get('generated_at')}")
            for t in str(m.get("text") or "").splitlines():
                lines.append(f"      {t}")
    counts = doc.get("counts") or {}
    if counts.get("truncated"):
        lines.append("(some lists were cut at 200 entries; see --json for the counts)")
    return "\n".join(lines) if lines else "Nothing is waiting on you."


def _short(doc: Any, n: int = 300) -> str:
    s = doc if isinstance(doc, str) else json.dumps(doc)
    return s if len(s) <= n else s[:n] + "..."


def _print_outcome(out: Dict[str, Any], as_json: bool, timeout: float) -> int:
    if as_json:
        print(json.dumps(out, indent=2, ensure_ascii=False))
    elif out["status"] == "timeout":
        print(f"job {out['job_id']}: no result after {int(timeout)} s (it may still be running; "
              f"see ./crane logs crane)", file=sys.stderr)
    elif out["text"] is not None:
        print(out["text"])
    else:
        print(json.dumps(out["event"], indent=2, ensure_ascii=False))
    return {"done": 0, "error": 1, "timeout": 2}[out["status"]]


# ── commands ──────────────────────────────────────────────────────────────────


def cmd_ask(argv: List[str]) -> int:
    import argparse

    ap = argparse.ArgumentParser(prog="crane ask", description="Submit a goal, wait, print the result.")
    ap.add_argument("goal", nargs="+")
    ap.add_argument("--timeout", type=float, default=900.0, help="seconds to wait (default 900)")
    ap.add_argument("--max-steps", type=int, default=None)
    ap.add_argument("--json", action="store_true", help="print the outcome as JSON")
    a = ap.parse_args(argv)
    try:
        url, token = base_url(), read_token()
        progress = None if a.json else (lambda n: print(f"  ... {n} events", file=sys.stderr))
        out = send_turn(url, token, " ".join(a.goal), a.timeout, a.max_steps, progress)
        if not a.json:
            print(f"job {out['job_id']}", file=sys.stderr)
    except ClientError as e:
        print(f"ask: {e}", file=sys.stderr)
        return 3
    return _print_outcome(out, a.json, a.timeout)


def cmd_chat(argv: List[str]) -> int:
    import argparse

    ap = argparse.ArgumentParser(prog="crane chat", description="One message per line; empty line or Ctrl-D quits.")
    ap.add_argument("--timeout", type=float, default=900.0)
    ap.add_argument("--max-steps", type=int, default=None)
    ap.add_argument("--conversation", default="console", help="conversation id (default console)")
    a = ap.parse_args(argv)
    conversational = True
    try:
        url, token = base_url(), read_token()
    except ClientError as e:
        print(f"chat: {e}", file=sys.stderr)
        return 3
    interactive = sys.stdin.isatty()
    if interactive:
        print("crane chat: each line is one message. Empty line, 'exit' or Ctrl-D quits.")
    while True:
        try:
            line = input("> " if interactive else "")
        except (EOFError, KeyboardInterrupt):
            print()
            return 0
        line = line.strip()
        if not line or line in ("exit", "quit"):
            return 0
        try:
            out = message_turn(url, token, line, a.conversation, a.timeout) if conversational else None
            if out is None:
                conversational = False
                out = send_turn(url, token, line, a.timeout, a.max_steps)
        except ClientError as e:
            print(f"! {e}")
            continue
        if out["status"] == "timeout":
            print(f"! job {out['job_id']}: no result after {int(a.timeout)} s")
        else:
            prefix = "! " if out["status"] == "error" else ""
            print(prefix + (out["text"] if out["text"] is not None
                            else json.dumps(out["event"], ensure_ascii=False)))


def cmd_inbox(argv: List[str]) -> int:
    import argparse

    ap = argparse.ArgumentParser(prog="crane inbox", description="What is waiting on you.")
    ap.add_argument("--json", action="store_true", help="print the raw list as JSON")
    ap.add_argument("--ack", action="store_true", help="mark the messages shown as read")
    a = ap.parse_args(argv)
    try:
        url, token = base_url(), read_token()
        doc = pending(url, token)
        if a.json:
            print(json.dumps(doc, indent=2, ensure_ascii=False))
        else:
            print(render_pending(doc))
        if a.ack:
            ids = [m["id"] for m in doc.get("outbox") or [] if isinstance(m, dict) and m.get("id")]
            n = ack(url, token, ids)
            print(f"{n} message(s) marked read", file=sys.stderr)
    except ClientError as e:
        print(f"inbox: {e}", file=sys.stderr)
        return 3
    return 0


def cmd_decide(argv: List[str]) -> int:
    import argparse

    ap = argparse.ArgumentParser(prog="crane decide", description="Record your decision on a sign-off.")
    ap.add_argument("ref", help="the petition or pipeline id shown by ./crane inbox")
    ap.add_argument("stance", choices=["assent", "dissent"])
    ap.add_argument("--reason", default="", help="why (recorded with the decision)")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    try:
        url, token = base_url(), read_token()
        status, doc = decide(url, token, a.ref, a.stance, a.reason)
    except ClientError as e:
        print(f"decide: {e}", file=sys.stderr)
        return 3
    if status == 401:
        print("decide: the operator token was refused (401)", file=sys.stderr)
        return 3
    if a.json:
        print(json.dumps(doc, indent=2, ensure_ascii=False))
    elif status == 200 and isinstance(doc, dict):
        print(f"{doc.get('stance')} recorded as {doc.get('as')} on {doc.get('pipeline')}: "
              f"now {doc.get('status')}")
        if doc.get("note"):
            print(doc["note"])
    else:
        err = doc.get("error") if isinstance(doc, dict) else doc
        print(f"decide: refused (HTTP {status}): {err}", file=sys.stderr)
    return 0 if status == 200 else 1


def _get_optional(url: str, token: str, path: str) -> Tuple[Optional[int], Any]:
    try:
        return http_json("GET", url + path, token, timeout=15)
    except ClientError:
        return None, None


def cmd_status(argv: List[str]) -> int:
    import argparse

    argparse.ArgumentParser(prog="crane status", description="Short summary of the running node.").parse_args(argv)
    try:
        url, token = base_url(), read_token()
    except ClientError as e:
        print(f"status: {e}", file=sys.stderr)
        return 3
    code, health = _get_optional(url, token, "/health")
    if code is None:
        print(f"crane: not reachable at {url} (is the stack up? ./crane up)")
        return 1
    if code == 401:
        print("crane: the gateway refused the operator token (401)")
        return 1
    lines = [f"crane at {url}"]
    if code == 200 and isinstance(health, dict):
        degraded = health.get("degraded") or []
        lines.append(f"  health:     {health.get('status', 'ok')}"
                     + (f", degraded: {', '.join(map(str, degraded))}" if degraded else ""))
        for key, label in (("active_jobs", "active jobs"), ("tools_registered", "tools")):
            if key in health:
                lines.append(f"  {label + ':':<11} {health[key]}")
    else:
        lines.append(f"  health:     HTTP {code}")
    code, cost = _get_optional(url, token, "/budget/cost")
    if code == 200 and isinstance(cost, dict):
        lines.append("  budget:     " + _summarize(cost))
    else:
        lines.append(f"  budget:     not available ({'HTTP ' + str(code) if code else 'no answer'})")
    code, evo = _get_optional(url, token, "/improvement/evolution/status")
    if code == 200 and isinstance(evo, dict):
        lines.append("  evolution:  " + _summarize(evo))
    else:
        lines.append(f"  evolution:  not available ({'HTTP ' + str(code) if code else 'no answer'})")
    print("\n".join(lines))
    return 0


def _summarize(doc: Dict[str, Any], limit: int = 6) -> str:
    """Up to `limit` scalar fields of a JSON object, as key=value."""
    parts = []
    for k in sorted(doc):
        v = doc[k]
        if isinstance(v, (str, int, float, bool)) or v is None:
            parts.append(f"{k}={v}")
        if len(parts) >= limit:
            break
    return ", ".join(parts) if parts else _short(doc, 120)


def cmd_wait_health(argv: List[str]) -> int:
    import argparse

    ap = argparse.ArgumentParser(prog="crane wait-health")
    ap.add_argument("--timeout", type=float, default=300.0)
    a = ap.parse_args(argv)
    url = base_url()
    deadline = time.monotonic() + a.timeout
    while time.monotonic() < deadline:
        try:
            code, doc = http_json("GET", url + "/health", None, timeout=5)
            if code == 200 and isinstance(doc, dict) and doc.get("ok") is True:
                print(f"crane is up at {url}")
                return 0
        except ClientError:
            pass
        time.sleep(POLL_SECONDS)
    print(f"crane did not report healthy at {url} within {int(a.timeout)} s; "
          "see ./crane logs crane and ./crane doctor", file=sys.stderr)
    return 1
