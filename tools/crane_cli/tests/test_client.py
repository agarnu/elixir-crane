# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Operator client against a fake crane (no network beyond 127.0.0.1)."""

import io
import json
import os
import shutil
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock

from crane_cli import client as K

TOKEN = "client-test-token"


class FakeCrane:
    """/tasks creates job-1; its events turn terminal on the third poll."""

    def __init__(self, terminal=None, board=None, operator_routes=True, conversation=False):
        self.polls = 0
        self.posts = []
        self.paths = []
        self.operator_routes = operator_routes
        self.conversation = conversation
        self.acked = []
        self.terminal = terminal or {"id": 9, "type": "done", "payload": {"status": "completed", "steps": 2,
                                                                          "result": "forty-two"}}
        self.board = board
        outer = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def reply(self, status, doc):
                data = json.dumps(doc).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def authed(self):
                return self.headers.get("Authorization") == f"Bearer {TOKEN}"

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if not self.authed():
                    return self.reply(401, {"error": "unauthorized"})
                if self.path.startswith("/operator/") or self.path.startswith("/channel/operator/"):
                    if not outer.operator_routes:
                        return self.reply(404, {"error": "not found"})
                if self.path == "/channel/operator/message":
                    if not outer.conversation:
                        return self.reply(404, {"error": "not found"})
                    outer.paths.append(self.path)
                    return self.reply(200, {"replies": ["hello back"], "channel": "operator",
                                            "conversation_id": body.get("conversation_id")})
                if self.path == "/operator/decisions":
                    outer.paths.append(self.path)
                    outer.posts.append(body)
                    if body.get("ref") == "pipe-mandate-ok":
                        return self.reply(200, {"ok": True, "decided": True, "stance": body["stance"],
                                                "as": "operator", "pipeline": "pipe-mandate-ok",
                                                "status": "passed", "note": "Approved and recorded."})
                    return self.reply(404, {"ok": False, "error": "no open sign-off matches that ref"})
                if self.path == "/channel/operator/outbox/ack":
                    outer.acked.append(body.get("id"))
                    return self.reply(200, {"ok": True})
                outer.paths.append(self.path)
                outer.posts.append(body)
                self.reply(201, {"ok": True, "job_id": "job-1", "blackboard_id": "bb-1"})

            def do_GET(self):
                if not self.authed():
                    return self.reply(401, {"error": "unauthorized"})
                if self.path.startswith("/jobs/job-1/events"):
                    outer.polls += 1
                    rows = [{"id": 1, "type": "step", "payload": {}}]
                    if outer.polls >= 3:
                        rows = [outer.terminal] + rows  # newest first
                    return self.reply(200, {"job_id": "job-1", "events": rows, "status": "x"})
                if self.path == "/board/bb-1" and outer.board:
                    return self.reply(200, outer.board)
                if self.path == "/operator/pending" and outer.operator_routes:
                    return self.reply(200, {
                        "signoffs": [{"ref": "pipe-mandate-ok", "kind": "mandate", "age_seconds": 7200,
                                      "asked": "helper may use file_read", "by": "helper",
                                      "because": "a protected action"}],
                        "pipelines": [], "board": [{"id": "bb-9", "status": "pending",
                                                    "title": "look at this"}],
                        "outbox": [{"id": "ob-1", "generated_at": "t", "text": "BLOCKED: decide"}],
                        "counts": {"signoffs": 1, "pipelines": 0, "board": 1, "outbox": 1,
                                   "truncated": False}})
                if self.path == "/health":
                    return self.reply(200, {"status": "ok", "degraded": ["slow_disk"], "active_jobs": 2})
                if self.path == "/budget/cost":
                    return self.reply(200, {"mode": "enforce", "spent_today": "0.12", "nested": {}})
                self.reply(404, {"error": "not found"})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.server.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class ClientTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        os.makedirs(os.path.join(self.tmp, "secrets"))
        with open(os.path.join(self.tmp, "secrets", "operator.token"), "w") as fh:
            fh.write(TOKEN + "\n")
        self.cwd = os.getcwd()
        os.chdir(self.tmp)
        self.patches = [mock.patch.object(K, "POLL_SECONDS", 0.01)]
        for p in self.patches:
            p.start()
        self.fake = None

    def tearDown(self):
        for p in self.patches:
            p.stop()
        if self.fake:
            self.fake.close()
        os.chdir(self.cwd)
        shutil.rmtree(self.tmp)

    def run_cmd(self, fn, argv, stdin=None):
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.dict(os.environ, {"CRANE_URL": self.fake.url}), \
                redirect_stdout(out), redirect_stderr(err):
            if stdin is not None:
                with mock.patch("sys.stdin", io.StringIO(stdin)):
                    code = fn(argv)
            else:
                code = fn(argv)
        return code, out.getvalue(), err.getvalue()

    def test_ask_prints_result(self):
        self.fake = FakeCrane()
        code, out, err = self.run_cmd(K.cmd_ask, ["what", "is", "it?", "--max-steps", "7"])
        self.assertEqual(code, 0)
        self.assertEqual(out.strip(), "forty-two")
        self.assertEqual(self.fake.posts, [{"goal": "what is it?", "submitter": "operator",
                                            "role": "user", "max_steps": 7}])
        self.assertNotIn(TOKEN, out + err)

    def test_ask_json(self):
        self.fake = FakeCrane()
        code, out, _ = self.run_cmd(K.cmd_ask, ["x", "--json"])
        self.assertEqual(code, 0)
        doc = json.loads(out)
        self.assertEqual(doc["status"], "done")
        self.assertEqual(doc["job_id"], "job-1")

    def test_ask_error_event(self):
        self.fake = FakeCrane(terminal={"id": 5, "type": "error", "payload": {"reason": "boom"}})
        code, out, _ = self.run_cmd(K.cmd_ask, ["x"])
        self.assertEqual(code, 1)
        self.assertIn("boom", out)

    def test_ask_board_fallback_then_raw(self):
        self.fake = FakeCrane(terminal={"id": 5, "type": "done", "payload": {"steps": 2}},
                              board={"id": "bb-1", "result": "from the board"})
        code, out, _ = self.run_cmd(K.cmd_ask, ["x"])
        self.assertEqual(out.strip(), "from the board")
        self.fake.close()
        self.fake = FakeCrane(terminal={"id": 5, "type": "done", "payload": {"steps": 2}})
        code, out, _ = self.run_cmd(K.cmd_ask, ["x"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["payload"], {"steps": 2})

    def test_ask_timeout(self):
        self.fake = FakeCrane()
        code, _, err = self.run_cmd(K.cmd_ask, ["x", "--timeout", "0"])
        self.assertEqual(code, 2)
        self.assertIn("no result", err)

    def test_ask_bad_token(self):
        self.fake = FakeCrane()
        with open(os.path.join(self.tmp, "secrets", "operator.token"), "w") as fh:
            fh.write("wrong\n")
        code, _, err = self.run_cmd(K.cmd_ask, ["x"])
        self.assertEqual(code, 3)
        self.assertIn("401", err)

    def test_ask_unreachable(self):
        self.fake = FakeCrane()
        self.fake.close()
        code, _, err = self.run_cmd(K.cmd_ask, ["x"])
        self.assertEqual(code, 3)
        self.assertIn("cannot reach", err)
        self.fake = None

    def test_chat_uses_same_transport(self):
        self.fake = FakeCrane()
        code, out, _ = self.run_cmd(K.cmd_chat, [], stdin="first\n\n")
        self.assertEqual(code, 0)
        self.assertIn("forty-two", out)
        self.assertEqual(len(self.fake.posts), 1)

    def test_status_tolerates_missing_endpoints(self):
        self.fake = FakeCrane()
        code, out, _ = self.run_cmd(K.cmd_status, [])
        self.assertEqual(code, 0)
        self.assertIn("degraded: slow_disk", out)
        self.assertIn("spent_today=0.12", out)
        self.assertIn("evolution:  not available (HTTP 404)", out)

    def test_ask_uses_the_operator_route(self):
        self.fake = FakeCrane()
        code, _, _ = self.run_cmd(K.cmd_ask, ["x"])
        self.assertEqual(code, 0)
        self.assertEqual(self.fake.paths, ["/operator/tasks"])

    def test_ask_falls_back_to_tasks_on_an_older_node(self):
        self.fake = FakeCrane(operator_routes=False)
        code, out, _ = self.run_cmd(K.cmd_ask, ["x"])
        self.assertEqual(code, 0)
        self.assertEqual(out.strip(), "forty-two")
        self.assertEqual(self.fake.paths, ["/tasks"])

    def test_chat_on_the_conversation_route(self):
        self.fake = FakeCrane(conversation=True)
        code, out, _ = self.run_cmd(K.cmd_chat, ["--conversation", "c1"], stdin="hi\n\n")
        self.assertEqual(code, 0)
        self.assertIn("hello back", out)
        self.assertEqual(self.fake.paths, ["/channel/operator/message"])
        self.assertEqual(self.fake.posts, [])

    def test_inbox_renders_and_acks(self):
        self.fake = FakeCrane()
        code, out, err = self.run_cmd(K.cmd_inbox, ["--ack"])
        self.assertEqual(code, 0)
        self.assertIn("pipe-mandate-ok  [2h]  helper may use file_read", out)
        self.assertIn("because: a protected action", out)
        self.assertIn("bb-9", out)
        self.assertIn("BLOCKED: decide", out)
        self.assertEqual(self.fake.acked, ["ob-1"])
        self.assertIn("1 message(s) marked read", err)

    def test_inbox_json_and_empty(self):
        self.fake = FakeCrane()
        code, out, _ = self.run_cmd(K.cmd_inbox, ["--json"])
        self.assertEqual(json.loads(out)["counts"]["signoffs"], 1)
        self.assertEqual(self.fake.acked, [])
        self.assertEqual(K.render_pending({}), "Nothing is waiting on you.")

    def test_decide_records_and_refuses(self):
        self.fake = FakeCrane()
        code, out, _ = self.run_cmd(K.cmd_decide, ["pipe-mandate-ok", "assent", "--reason", "fine"])
        self.assertEqual(code, 0)
        self.assertIn("assent recorded as operator on pipe-mandate-ok: now passed", out)
        self.assertEqual(self.fake.posts[-1], {"ref": "pipe-mandate-ok", "stance": "assent",
                                               "reason": "fine"})
        code, _, err = self.run_cmd(K.cmd_decide, ["pipe-mandate-gone", "dissent"])
        self.assertEqual(code, 1)
        self.assertIn("HTTP 404", err)

    def test_decide_bad_token(self):
        self.fake = FakeCrane()
        with open(os.path.join(self.tmp, "secrets", "operator.token"), "w") as fh:
            fh.write("wrong\n")
        code, _, err = self.run_cmd(K.cmd_decide, ["pipe-mandate-ok", "assent"])
        self.assertEqual(code, 3)
        self.assertIn("401", err)

    def test_extract_result_shapes(self):
        self.assertEqual(K.extract_result({"type": "done", "data": {"answer": "a"}}), "a")
        self.assertEqual(K.extract_result({"type": "auto_done", "payload": {"result": {"k": 1}}}),
                         json.dumps({"k": 1}, indent=2))
        self.assertIsNone(K.extract_result({"type": "done", "payload": {"status": "x"}}))
        self.assertEqual(K.extract_result({"type": "done", "payload": "plain"}), "plain")

    def test_find_terminal_prefers_success(self):
        rows = [{"id": 3, "type": "error", "payload": {}}, {"id": 4, "type": "done", "payload": {"steps": 1}},
                {"id": 5, "type": "step"}]
        self.assertEqual(K.find_terminal(rows)["id"], 4)
        self.assertIsNone(K.find_terminal([{"id": 1, "type": "step"}]))

    def test_the_loops_own_done_row_does_not_end_the_wait(self):
        # the reasoning loop writes a `done` row when its last step ends; the job's own row follows
        step_level = {"id": 7, "type": "done", "payload": {"step": 2, "result_chars": 3, "status": "complete"}}
        self.assertIsNone(K.find_terminal([step_level]))
        job_level = {"id": 8, "type": "done", "payload": {"steps": 2, "answer": "391", "result": "%{...}"}}
        self.assertEqual(K.find_terminal([step_level, job_level])["id"], 8)
        self.assertEqual(K.extract_result(job_level), "391")

    def test_base_url(self):
        with mock.patch.dict(os.environ, {"CRANE_URL": "http://h:1/"}):
            self.assertEqual(K.base_url(), "http://h:1")
        env = {k: v for k, v in os.environ.items() if k != "CRANE_URL"}
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertEqual(K.base_url(self.tmp), "http://127.0.0.1:4001")
            with open(os.path.join(self.tmp, "crane.yaml"), "w") as fh:
                fh.write("channels:\n  http_port: 4100\n")
            try:
                import yaml  # noqa: F401
                self.assertEqual(K.base_url(self.tmp), "http://127.0.0.1:4100")
            except ImportError:  # pragma: no cover
                pass


if __name__ == "__main__":
    unittest.main()
