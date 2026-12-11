# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Tests for providers.py and hints.py: listing parsers (fixtures mirror documented
shapes; each names the page it mirrors), the live calls against a local fake server,
error classes, key redaction, and the role-suggestion rule with its red controls."""
import contextlib
import io
import json
import os
import shutil
import socket
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from crane_cli import hints as H
from crane_cli import providers as P

SENTINEL = "sk-SENTINEL-9f8e7d6c5b4a39281706"


# ----------------------------------------------------------------------------------------
# A fake model server (OpenAI-compatible, Anthropic and Ollama native paths)
# ----------------------------------------------------------------------------------------

class FakeServer:
    """Serves canned listings and a scripted chat endpoint on 127.0.0.1."""

    def __init__(self, models=None, require_key=None, json_reply="good", anthropic=False,
                 ollama=False, status_override=None, echo_auth_on_401=False, vision_answer="Red."):
        self.models = models if models is not None else [{"id": "m-small"}, {"id": "m-big"}]
        self.require_key = require_key
        self.json_reply = json_reply
        self.anthropic = anthropic
        self.ollama = ollama
        self.status_override = status_override
        self.echo_auth_on_401 = echo_auth_on_401
        self.vision_answer = vision_answer
        self.requests = []
        srv = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def _send(self, status, obj):
                raw = json.dumps(obj).encode() if not isinstance(obj, bytes) else obj
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def _handle(self, method):
                n = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(n) or b"{}") if n else {}
                srv.requests.append({"method": method, "path": self.path, "headers": {k.lower(): v for k, v in self.headers.items()},
                                     "body": body})
                if srv.status_override:
                    return self._send(srv.status_override, {"error": {"message": "nope"}})
                if srv.require_key:
                    got = self.headers.get("Authorization", "")
                    got = got[7:] if got.startswith("Bearer ") else self.headers.get("x-api-key", "")
                    if got != srv.require_key:
                        msg = f"Incorrect API key provided: {got}" if srv.echo_auth_on_401 else "bad key"
                        return self._send(401, {"error": {"message": msg}})
                path = self.path.split("?")[0]
                if path in ("/v1/models",):
                    if srv.anthropic:
                        after = None
                        if "after_id=" in self.path:
                            after = self.path.split("after_id=")[1].split("&")[0]
                        page = srv.models[:1] if after is None else srv.models[1:]
                        return self._send(200, {"data": page, "has_more": after is None and len(srv.models) > 1,
                                                "last_id": page[-1]["id"] if page else None})
                    return self._send(200, {"object": "list", "data": srv.models})
                if path == "/api/tags" and srv.ollama:
                    return self._send(200, {"models": [
                        {"name": "llama3.2:3b", "model": "llama3.2:3b",
                         "details": {"family": "llama", "parameter_size": "3.2B", "quantization_level": "Q4_K_M"}},
                        {"name": "nomic-embed-text:latest", "model": "nomic-embed-text:latest",
                         "details": {"family": "nomic-bert", "parameter_size": "137M"}}]})
                if path == "/api/show" and srv.ollama:
                    if "embed" in body.get("model", ""):
                        return self._send(200, {"capabilities": ["embedding"], "details": {"parameter_size": "137M"},
                                                "model_info": {"general.architecture": "nomic-bert",
                                                               "nomic-bert.context_length": 2048}})
                    return self._send(200, {"capabilities": ["completion", "tools"],
                                            "details": {"parameter_size": "3.2B", "family": "llama"},
                                            "model_info": {"general.architecture": "llama",
                                                           "llama.context_length": 131072},
                                            "parameters": "num_ctx 32768\nstop \"<|eot_id|>\""})
                if path in ("/v1/chat/completions", "/v1/messages"):
                    return self._chat(body, path.endswith("messages"))
                return self._send(404, {"error": {"message": "no route"}})

            def _chat(self, body, anth):
                sysmsg = body.get("system", "") if anth else " ".join(
                    m["content"] for m in body.get("messages", []) if m["role"] == "system")
                user = body["messages"][-1]["content"]
                if isinstance(user, list):
                    text = srv.vision_answer
                elif "JSON object" in sysmsg:
                    mode = srv.json_reply
                    if mode == "json_mode_only" and "response_format" in body:
                        mode = "good"
                    text = {"good": '{"thought": "add them", "tool": "add", "params": {"a": 2, "b": 3}}',
                            "fenced": 'Sure:\n```json\n{"thought": "x", "tool": "add", "params": {"a": 2}}\n```',
                            "bad": "I would call add with 2 and 3.",
                            "json_mode_only": "Let me think about it."}[mode]
                else:
                    text = "ready"
                if anth:
                    return self._send(200, {"content": [{"type": "text", "text": text}],
                                            "usage": {"input_tokens": 10, "output_tokens": 3}})
                return self._send(200, {"choices": [{"message": {"role": "assistant", "content": text}}],
                                        "usage": {"prompt_tokens": 10, "completion_tokens": 3}})

            def do_GET(self):
                self._handle("GET")

            def do_POST(self):
                self._handle("POST")

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}/v1"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *a):
        self.httpd.shutdown()
        self.httpd.server_close()


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def M(mid, provider="p", **kw):
    m = P.ModelInfo(id=mid, provider=provider, kind=kw.pop("kind", "chat"), **kw)
    m.embedding = m.kind == "embedding"
    return m


# ----------------------------------------------------------------------------------------
# Parsers (pure functions over documented shapes)
# ----------------------------------------------------------------------------------------

class ParserTests(unittest.TestCase):
    def test_openrouter(self):
        # Mirrors https://openrouter.ai/docs/api_reference/models (pricing per token as strings)
        doc = {"data": [
            {"id": "anthropic/claude-haiku-5.5", "name": "Claude Haiku", "context_length": 200000,
             "pricing": {"prompt": "0.0000001", "completion": "0.0000005", "image": "0"},
             "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"],
                              "modality": "text+image->text"},
             "supported_parameters": ["tools", "response_format", "max_tokens"],
             "top_provider": {"context_length": 200000, "max_completion_tokens": 64000}},
            {"id": "openrouter/auto", "context_length": 2000000,
             "pricing": {"prompt": "-1", "completion": "-1"},
             "architecture": {"input_modalities": ["text"], "output_modalities": ["text"]}},
            {"id": "acme/pixel-gen", "pricing": {"prompt": "0", "completion": "0"},
             "architecture": {"input_modalities": ["text"], "output_modalities": ["image"]}},
        ]}
        ms, cur = P.parse_models(doc)
        self.assertIsNone(cur)
        a, auto, img = ms
        self.assertEqual((a.input_per_mtok, a.output_per_mtok, a.currency), (0.1, 0.5, "USD"))
        self.assertEqual(a.context, 200000)
        self.assertTrue(a.vision and a.tools and a.json_mode)
        self.assertEqual(a.kind, "chat")
        self.assertEqual(a.family_hint, "anthropic")
        self.assertFalse(auto.priced, "a dynamic (negative) price must not become a price")
        self.assertTrue(any("dynamic" in n for n in auto.notes))
        self.assertEqual(img.kind, "image")

    def test_together_bare_list(self):
        # Mirrors https://docs.together.ai/reference/models-1 (bare list; price per million)
        doc = [{"id": "openai/gpt-oss-20b", "type": "chat", "organization": "OpenAI", "context_length": 131072,
                "pricing": {"input": 0.05, "output": 0.2}},
               {"id": "BAAI/bge-large-en-v1.5", "type": "embedding", "pricing": {"input": 0.02, "output": 0}}]
        ms, _ = P.parse_models(doc)
        self.assertEqual((ms[0].input_per_mtok, ms[0].output_per_mtok), (0.05, 0.2))
        self.assertEqual(ms[0].context, 131072)
        self.assertEqual(ms[0].family_hint, "openai")
        self.assertEqual(ms[1].kind, "embedding")
        self.assertTrue(ms[1].embedding)

    def test_deepinfra_with_meta(self):
        # Mirrors https://docs.deepinfra.com/api-reference/models/openai-models (?filter=with_meta)
        doc = {"data": [{"id": "meta-llama/Llama-3.3-70B-Instruct-Turbo", "object": "model",
                         "metadata": {"description": "...", "context_length": 131072, "max_tokens": 16384,
                                      "pricing": {"input_tokens": 0.1, "output_tokens": 0.32},
                                      "tags": ["text-generation"]}}]}
        m = P.parse_models(doc)[0][0]
        self.assertEqual((m.input_per_mtok, m.output_per_mtok, m.context), (0.1, 0.32, 131072))
        self.assertEqual(m.family_hint, "meta")
        self.assertEqual(m.params_b, 70.0)
        self.assertIn("params_b", m.guesses)

    def test_mistral(self):
        # Mirrors https://docs.mistral.ai/api/endpoint/models
        doc = {"object": "list", "data": [
            {"id": "mistral-small-latest", "max_context_length": 131072,
             "capabilities": {"completion_chat": True, "completion_fim": False, "function_calling": True,
                              "fine_tuning": False, "vision": True, "classification": False}},
            {"id": "mistral-embed", "max_context_length": 8192,
             "capabilities": {"completion_chat": False, "function_calling": False, "vision": False}}]}
        chat, emb = P.parse_models(doc)[0]
        self.assertEqual(chat.kind, "chat")
        self.assertTrue(chat.vision and chat.tools)
        self.assertEqual(chat.context, 131072)
        self.assertFalse(chat.priced)
        self.assertEqual(emb.kind, "embedding")

    def test_anthropic(self):
        # Mirrors https://platform.claude.com/docs/en/api/models/list
        doc = {"data": [{"id": "claude-haiku-5-5", "display_name": "Claude Haiku 5.5", "line": "haiku",
                         "lifecycle": "active", "max_input_tokens": 200000, "max_tokens": 64000,
                         "capabilities": {"image_input": {"supported": True}, "structured_outputs": {"supported": True}}},
                        {"id": "claude-mythos-5-2", "line": "mythos", "max_input_tokens": 1000000,
                         "capabilities": {"image_input": {"supported": True}}}],
               "has_more": True, "first_id": "claude-haiku-5-5", "last_id": "claude-mythos-5-2"}
        ms, cur = P.parse_models(doc, "anthropic")
        self.assertEqual(cur, "claude-mythos-5-2")
        self.assertEqual(ms[0].tier_hint, "workhorse")
        self.assertTrue(ms[0].vision)
        self.assertEqual(ms[0].context, 200000)
        self.assertFalse(ms[1].suggest, "a limited-access line is never suggested")

    def test_xai(self):
        # Mirrors https://docs.x.ai/docs/api-reference (/v1/language-models: cents per 100M tokens)
        f = P.fields_xai({"id": "grok-4.3", "prompt_text_token_price": 12500,
                          "completion_text_token_price": 25000, "input_modalities": ["text", "image"]})
        self.assertEqual((f["input_per_mtok"], f["output_per_mtok"]), (1.25, 2.5))
        self.assertTrue(f["vision"])

    def test_vllm_groq_llamacpp(self):
        # vLLM ModelCard: https://docs.vllm.ai/en/v0.15.0/api/vllm/entrypoints/openai/engine/protocol/
        v = P.parse_models({"data": [{"id": "Qwen/Qwen3-32B", "object": "model", "owned_by": "vllm",
                                      "root": "Qwen/Qwen3-32B", "max_model_len": 32768}]})[0][0]
        self.assertEqual(v.context, 32768)
        self.assertEqual(v.family_hint, "alibaba")
        # Groq: https://console.groq.com/docs/models (context_window)
        g = P.parse_models({"data": [{"id": "openai/gpt-oss-120b", "owned_by": "OpenAI", "context_window": 131072}]})[0][0]
        self.assertEqual(g.context, 131072)
        # llama.cpp /v1/models meta: https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md
        ll = P.parse_models({"data": [{"id": "model.gguf", "owned_by": "llamacpp",
                                       "meta": {"n_ctx_train": 40960, "n_params": 8190735360}}]})[0][0]
        self.assertEqual(ll.context, 40960)
        self.assertAlmostEqual(ll.params_b, 8.19, places=2)

    def test_ollama_native(self):
        # https://docs.ollama.com/api/tags and https://docs.ollama.com/api-reference/show-model-details
        tags = P.parse_ollama_tags({"models": [{"name": "qwen3.5:9b", "details": {"parameter_size": "9.7B",
                                                                                  "quantization_level": "Q4_K_M"}}]})
        self.assertEqual(tags["qwen3.5:9b"]["params_b"], 9.7)
        show = P.parse_ollama_show({"capabilities": ["completion", "vision", "tools"],
                                    "model_info": {"general.architecture": "qwen35", "qwen35.context_length": 262144},
                                    "parameters": "temperature 1\nnum_ctx 8192", "details": {"parameter_size": "9.7B"}})
        self.assertEqual(show["context"], 8192, "the configured num_ctx wins over the trained maximum")
        self.assertTrue(show["vision"] and show["tools"])
        self.assertEqual(show["kind"], "chat")
        emb = P.parse_ollama_show({"capabilities": ["embedding"]})
        self.assertEqual(emb["kind"], "embedding")
        self.assertEqual(P.parse_ollama_size("500M"), 0.5)

    def test_llamacpp_props_and_lmstudio(self):
        p = P.parse_llamacpp_props({"default_generation_settings": {"n_ctx": 32768}, "total_slots": 1,
                                    "modalities": {"vision": True}})
        self.assertEqual((p["context"], p["vision"]), (32768, True))
        # https://lmstudio.ai/docs/api/rest-api
        lm = P.parse_lmstudio_models({"data": [{"id": "a", "type": "vlm", "max_context_length": 32768},
                                               {"id": "e", "type": "embeddings"}]})
        self.assertTrue(lm["a"]["vision"])
        self.assertEqual(lm["e"]["kind"], "embedding")

    def test_name_guesses(self):
        for mid in ("text-embedding-3-small", "nomic-embed-text:latest", "bge-m3", "rerank-v3", "whisper-large-v3",
                    "llama-guard-4-12b", "mistral-ocr-latest", "dall-e-3"):
            self.assertIsNotNone(P.name_kind(mid), mid)
        for mid in ("gpt-5.4-mini", "claude-opus-5-5", "llama3.2:3b", "deepseek-v4-pro", "gemma4:27b"):
            self.assertIsNone(P.name_kind(mid), mid)
        self.assertEqual(P.name_params_b("qwen3.6:35b-a3b"), 35.0)
        self.assertIsNone(P.name_params_b("gemma4:e4b"))

    def test_check_action_json(self):
        self.assertEqual(P.check_action_json('{"thought":"t","tool":"add","params":{}}')[:2], (True, True))
        ok, strict, _ = P.check_action_json('<think>hmm</think>```json\n{"thought":"t","tool":"x","params":{}}\n```')
        self.assertTrue(ok)
        self.assertFalse(strict)
        self.assertFalse(P.check_action_json('{"tool":"x"}')[0])
        self.assertFalse(P.check_action_json("no json here")[0])
        self.assertFalse(P.check_action_json('{"thought":"t","tool":"x","params":"a"}')[0])


# ----------------------------------------------------------------------------------------
# Hints
# ----------------------------------------------------------------------------------------

class HintTests(unittest.TestCase):
    def test_shipped_table_is_well_formed(self):
        h = H.load()
        self.assertEqual(h.problems, [])
        self.assertTrue(h.as_of)
        self.assertGreater(len(h.families), 10)
        with open(H.DATA_FILE) as fh:
            raw = json.load(fh)
        for e in raw["families"]:
            self.assertIn(e["confidence"], H.CONFIDENCE)
            self.assertTrue(e.get("source", "").startswith("https://"), e["match"])
            if e["confidence"] == "official":
                self.assertTrue(any(d in e["source"] for d in ("platform.claude.com", "openai.com/index")),
                                "only prices the research fetched from the vendor are official: " + e["match"])

    def test_price_from_hint_is_labelled_never_silent(self):
        h = H.load()
        m = P.ModelInfo(id="claude-haiku-5-5", provider="anthropic", kind="chat")
        P.apply_hints([m], h, "api.anthropic.com")
        self.assertEqual((m.input_per_mtok, m.output_per_mtok), (0.1, 0.5))
        self.assertIn("shipped hints", m.price_source)
        self.assertIn(h.as_of, m.price_source)
        self.assertIn("official", m.price_source)

    def test_host_pinned_price_stays_on_its_host(self):
        h = H.load()
        a = P.ModelInfo(id="deepseek-ai/DeepSeek-V4-Flash", provider="di", kind="chat")
        P.apply_hints([a], h, "api.deepinfra.com")
        self.assertEqual(a.input_per_mtok, 0.09)
        b = P.ModelInfo(id="deepseek-v4-flash", provider="ds", kind="chat")
        P.apply_hints([b], h, "api.deepseek.com")
        self.assertEqual(b.input_per_mtok, 0.30)
        c = P.ModelInfo(id="deepseek/deepseek-v4-flash", provider="or", kind="chat")
        P.apply_hints([c], h, "openrouter.ai")
        self.assertFalse(c.priced, "a host-specific price must not leak to another host")

    def test_local_override_and_empty(self):
        d = tempfile.mkdtemp()
        try:
            with open(os.path.join(d, H.LOCAL_FILE_NAME), "w") as fh:
                json.dump({"families": [{"match": "claude-haiku-5[-.]5", "tier": "small",
                                         "input_per_mtok": 9, "output_per_mtok": 9, "confidence": "community"}]}, fh)
            h = H.load(local_dir=d)
            e = h.lookup("claude-haiku-5-5")
            self.assertEqual((e.origin, e.input_per_mtok, e.tier), ("local", 9.0, "small"))
            self.assertEqual(sum(1 for x in h.families if x.match == "claude-haiku-5[-.]5"), 1)
        finally:
            shutil.rmtree(d)
        empty = H.Hints.empty()
        self.assertIsNone(empty.lookup("anything"))
        m = P.ModelInfo(id="claude-haiku-5-5", kind="chat")
        P.apply_hints([m], empty)
        self.assertFalse(m.priced)

    def test_staleness(self):
        import datetime
        h = H.Hints(as_of="2026-12")
        self.assertIsNone(h.staleness(datetime.date(2027, 1, 15)))
        self.assertIn("days old", h.staleness(datetime.date(2027, 9, 1)))


# ----------------------------------------------------------------------------------------
# Role suggestion
# ----------------------------------------------------------------------------------------

class SuggestTests(unittest.TestCase):
    def test_red_unpriced_model_needs_a_price(self):
        ms = [M("mystery-model"), M("cheap", input_per_mtok=0.1, output_per_mtok=0.4, currency="USD", context=65536)]
        s = P.suggest_roles(ms)
        self.assertIn("p/mystery-model", s.needs_price)
        self.assertNotIn("p/mystery-model", json.dumps(s.roles()))
        self.assertIsNone(ms[0].input_per_mtok, "never silently 0")

    def test_red_embedding_never_in_a_text_role(self):
        ms = [M("text-embedding-3-small", kind="embedding", input_per_mtok=0.0, output_per_mtok=0.0, currency="USD"),
              M("nomic-embed-text:latest", kind=None, input_per_mtok=0, output_per_mtok=0, currency="USD"),
              M("chat-a", input_per_mtok=0.2, output_per_mtok=0.8, currency="USD", context=131072),
              M("chat-b", input_per_mtok=2, output_per_mtok=10, currency="USD", context=131072)]
        P._finish(ms[1])
        s = P.suggest_roles(ms)
        refs = json.dumps(s.roles())
        self.assertNotIn("embed", refs)
        self.assertTrue(any("embed" in r for r, _ in s.excluded))

    def test_red_single_model_says_so(self):
        s = P.suggest_roles([M("only", input_per_mtok=0, output_per_mtok=0, currency="USD", context=32768, local=True)])
        r = s.roles()
        for role in ("workhorse", "stronger", "escalation", "small"):
            self.assertEqual(r[role], "p/only")
        self.assertEqual(r["audit"], ["p/only"] * 3)
        text = " ".join(s.notes)
        self.assertIn("only one usable text model", text)
        self.assertIn("escalation headroom", text)
        self.assertIn("three seats of one model", text)

    def test_rule_with_reasons_and_runner_ups(self):
        ms = [M("claude-haiku-5-5", provider="anth", input_per_mtok=0.1, output_per_mtok=0.5, currency="USD",
                context=200000, vision=True, tier_hint="workhorse", family_hint="anthropic"),
              M("claude-opus-5-5", provider="anth", input_per_mtok=4, output_per_mtok=20, currency="USD",
                context=1000000, vision=True, tier_hint="escalation", family_hint="anthropic"),
              M("claude-sonnet-5-5", provider="anth", input_per_mtok=2, output_per_mtok=10, currency="USD",
                context=1000000, tier_hint="stronger", family_hint="anthropic"),
              M("gpt-5.4-mini", provider="oai", input_per_mtok=0.75, output_per_mtok=4.5, currency="USD", context=400000),
              M("mistral-large-latest", provider="mis", input_per_mtok=0.5, output_per_mtok=1.5, currency="USD",
                context=256000),
              M("tiny-ctx", provider="loc", input_per_mtok=0, output_per_mtok=0, currency="USD", context=8192, local=True)]
        s = P.suggest_roles(ms)
        r = s.roles()
        self.assertEqual(r["workhorse"], "anth/claude-haiku-5-5")
        self.assertIn("$0.1/$0.5 per Mtok", s.picks["workhorse"].reason)
        self.assertEqual(r["escalation"], "anth/claude-opus-5-5")
        self.assertEqual(r["stronger"], "mis/mistral-large-latest")  # cheapest at >= 3x the workhorse
        self.assertEqual(r["small"], "loc/tiny-ctx")  # 8k clears the lower floor only
        self.assertNotIn("loc/tiny-ctx", (r["workhorse"], r["stronger"], r["escalation"]))
        self.assertEqual(r["vision"], "anth/claude-haiku-5-5")
        fams = [P._family(next(m for m in ms if m.ref == x)) for x in r["audit"]]
        self.assertEqual(len(set(fams)), 3, r["audit"])
        for k in ("workhorse", "stronger", "escalation"):
            self.assertTrue(s.picks[k].reason)
            self.assertIsNotNone(s.picks[k].runner_up, k)

    def test_degraded_diversity(self):
        ms = [M("a-1", family_hint="acme", input_per_mtok=1, output_per_mtok=1, currency="USD", context=65536),
              M("a-2", family_hint="acme", input_per_mtok=5, output_per_mtok=5, currency="USD", context=65536)]
        s = P.suggest_roles(ms)
        self.assertEqual(len(s.audit), 3)
        self.assertTrue(any("degraded diversity" in n for n in s.notes))

    def test_name_guess_is_labelled(self):
        ms = [M("acme-lite", input_per_mtok=0, output_per_mtok=0, currency="USD", local=True),
              M("acme-ultra", input_per_mtok=0, output_per_mtok=0, currency="USD", local=True)]
        s = P.suggest_roles(ms)
        self.assertEqual(s.roles()["escalation"], "p/acme-ultra")
        self.assertIn("guessed from the name", s.picks["escalation"].reason)
        self.assertIn("guessed from the name", s.picks["stronger"].reason)
        self.assertTrue(any("context unknown" in n for n in s.notes))

    def test_local_larger_model_is_stronger(self):
        ms = [M("small:8b", input_per_mtok=0, output_per_mtok=0, currency="USD", params_b=8.0, context=32768),
              M("big:32b", input_per_mtok=0, output_per_mtok=0, currency="USD", params_b=32.0, context=32768)]
        s = P.suggest_roles(ms)
        self.assertEqual(s.roles()["workhorse"], "p/small:8b")
        self.assertEqual(s.roles()["stronger"], "p/big:32b")
        self.assertIn("32B vs 8B", s.picks["stronger"].reason)

    def test_probe_failure_excludes_and_pass_is_preferred(self):
        a = M("cheap-fails", input_per_mtok=0.1, output_per_mtok=0.1, currency="USD", context=65536, probe="failed")
        b = M("mid-passes", input_per_mtok=0.2, output_per_mtok=0.2, currency="USD", context=65536, probe="passed")
        c = M("cheap-unprobed", input_per_mtok=0.15, output_per_mtok=0.15, currency="USD", context=65536)
        s = P.suggest_roles([a, b, c])
        self.assertEqual(s.roles()["workhorse"], "p/mid-passes")
        self.assertIn("passed the JSON probe", s.picks["workhorse"].reason)
        self.assertNotIn("p/cheap-fails", json.dumps(s.roles()))

    def test_no_vision_model(self):
        s = P.suggest_roles([M("a", input_per_mtok=1, output_per_mtok=1, currency="USD", context=65536, vision=False)])
        self.assertIsNone(s.roles()["vision"])
        self.assertIn("refused", s.picks["vision"].reason)


# ----------------------------------------------------------------------------------------
# Network calls against the fake server
# ----------------------------------------------------------------------------------------

class LiveFakeTests(unittest.TestCase):
    def test_list_models_openai_with_key(self):
        with FakeServer(require_key=SENTINEL) as srv:
            ms = P.list_models(srv.url, "openai", SENTINEL)
            self.assertEqual([m.id for m in ms], ["m-small", "m-big"])
            self.assertEqual(srv.requests[0]["headers"].get("authorization"), "Bearer " + SENTINEL)
            self.assertTrue(all(m.local for m in ms))

    def test_ollama_enrichment(self):
        with FakeServer(models=[{"id": "llama3.2:3b", "owned_by": "library"},
                                {"id": "nomic-embed-text:latest", "owned_by": "library"}], ollama=True) as srv:
            ms = {m.id: m for m in P.list_models(srv.url, "openai", None)}
            ll = ms["llama3.2:3b"]
            self.assertEqual((ll.context, ll.params_b, ll.tools, ll.kind), (32768, 3.2, True, "chat"))
            self.assertIn("ollama /api/show", ll.source)
            self.assertEqual(ms["nomic-embed-text:latest"].kind, "embedding")

    def test_anthropic_pagination_and_headers(self):
        models = [{"id": "claude-haiku-5-5", "line": "haiku", "max_input_tokens": 200000},
                  {"id": "claude-opus-5-5", "line": "opus", "max_input_tokens": 1000000}]
        with FakeServer(models=models, anthropic=True, require_key=SENTINEL) as srv:
            ms = P.list_models(srv.url, "anthropic", SENTINEL)
            self.assertEqual([m.id for m in ms], ["claude-haiku-5-5", "claude-opus-5-5"])
            h = srv.requests[0]["headers"]
            self.assertEqual(h.get("x-api-key"), SENTINEL)
            self.assertEqual(h.get("anthropic-version"), P.ANTHROPIC_VERSION)
            r = P.probe_chat(srv.url, "anthropic", SENTINEL, "claude-haiku-5-5")
            self.assertTrue(r.ok, r)
            self.assertIsNone(r.json_mode)

    def test_probe_chat_good_fenced_bad(self):
        with FakeServer(json_reply="good") as srv:
            r = P.probe_chat(srv.url, "openai", None, "m-small")
            self.assertTrue(r.ok and r.chat_ok and r.usage_ok and r.json_ok and r.json_strict)
            self.assertTrue(r.json_mode)
            self.assertIsNotNone(r.latency_ms)
            self.assertEqual(srv.requests[-1]["body"]["response_format"], {"type": "json_object"})
        with FakeServer(json_reply="fenced") as srv:
            r = P.probe_chat(srv.url, "openai", None, "m-small", try_json_mode=False)
            self.assertTrue(r.ok)
            self.assertFalse(r.json_strict)
            self.assertIsNone(r.json_mode)
        with FakeServer(json_reply="bad") as srv:
            r = P.probe_chat(srv.url, "openai", None, "m-small")
            self.assertFalse(r.ok)
            self.assertFalse(r.json_ok)
        with FakeServer(json_reply="json_mode_only") as srv:
            r = P.probe_chat(srv.url, "openai", None, "m-small")
            self.assertTrue(r.ok and r.json_mode)

    def test_probe_vision(self):
        with FakeServer() as srv:
            self.assertTrue(P.probe_vision(srv.url, "openai", None, "m").vision_ok)
            sent = srv.requests[-1]["body"]["messages"][0]["content"]
            self.assertTrue(sent[1]["image_url"]["url"].startswith("data:image/png;base64,"))
        with FakeServer(vision_answer="It is a square.") as srv:
            self.assertFalse(P.probe_vision(srv.url, "openai", None, "m").vision_ok)
        self.assertTrue(P.PROBE_PNG.startswith(b"\x89PNG"))

    def test_error_classes(self):
        cases = [(404, "not_found"), (429, "rate_limited"), (500, "bad_response"), (403, "auth")]
        for status, kind in cases:
            with FakeServer(status_override=status) as srv:
                with self.assertRaises(P.ProviderError) as cm:
                    P.list_models(srv.url, "openai", None)
                self.assertEqual(cm.exception.kind, kind)
        with self.assertRaises(P.ProviderError) as cm:
            P.list_models(f"http://127.0.0.1:{free_port()}/v1", "openai", None, timeout=3)
        self.assertEqual(cm.exception.kind, "unreachable")
        r = P.probe_chat(f"http://127.0.0.1:{free_port()}/v1", "openai", None, "m", timeout=3)
        self.assertFalse(r.ok)
        self.assertEqual(r.error_kind, "unreachable")

    def test_red_key_never_in_errors_even_when_server_echoes_it(self):
        with FakeServer(require_key="the-right-key", echo_auth_on_401=True) as srv:
            with self.assertRaises(P.ProviderError) as cm:
                P.list_models(srv.url, "openai", SENTINEL)
            self.assertEqual(cm.exception.kind, "auth")
            self.assertNotIn(SENTINEL, str(cm.exception))
            self.assertNotIn(SENTINEL[3:15], str(cm.exception))
            self.assertNotIn(SENTINEL, repr(cm.exception.args))
            r = P.probe_chat(srv.url, "openai", SENTINEL, "m")
            self.assertEqual(r.error_kind, "auth")
            self.assertNotIn(SENTINEL, json.dumps(r.__dict__))

    def test_redact(self):
        self.assertEqual(P.redact("x " + SENTINEL + " y", SENTINEL), "x [key] y")
        self.assertIn("withheld", P.redact("key ..." + SENTINEL[4:16] + "...", SENTINEL))


class CliTests(unittest.TestCase):
    def run_cli(self, argv):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = P.main(argv)
        return rc, buf.getvalue()

    def test_list_presets(self):
        rc, out = self.run_cli(["provider", "list-presets"])
        self.assertEqual(rc, 0)
        for name in ("ollama", "llamacpp", "vllm", "lmstudio", "localai", "jan", "openrouter", "openai", "mistral",
                     "groq", "together", "fireworks", "deepinfra", "gemini", "xai", "deepseek", "cerebras",
                     "scaleway", "ovhcloud", "nebius", "ionos", "anthropic"):
            self.assertIn(name, out)
        for p in P.PRESETS:
            if p["local"]:
                self.assertIn("host.containers.internal", p["base_url"])
                self.assertIn("0.0.0.0", p["notes"])
            else:
                self.assertTrue(p["base_url"].startswith("https://"))
                self.assertEqual(p["egress_host"], P.host_of(p["base_url"]))
            self.assertFalse(p["base_url"].endswith(("/chat/completions", "/messages", "/")))

    def test_probe_and_suggest_cli_never_print_the_key(self):
        d = tempfile.mkdtemp()
        try:
            kf = os.path.join(d, "k")
            with open(kf, "w") as fh:
                fh.write(SENTINEL + "\n")
            with FakeServer(require_key=SENTINEL) as srv:
                rc, out = self.run_cli(["probe", "--base-url", srv.url, "--key-file", kf, "--json", "--chat", "m-small"])
                self.assertEqual(rc, 0, out)
                doc = json.loads(out)
                self.assertEqual(len(doc["models"]), 2)
                self.assertTrue(doc["probes"][0]["ok"])
                self.assertNotIn(SENTINEL, out)
                rc, out = self.run_cli(["suggest", "--base-url", srv.url, "--key-file", kf])
                self.assertIn("needs a price", out)
                self.assertNotIn(SENTINEL, out)
                rc, out = self.run_cli(["suggest", "--base-url", srv.url, "--key-file", kf, "--assume-free",
                                        "--price", "m-big=1/2"])
                self.assertIn("workhorse", out)
                self.assertNotIn(SENTINEL, out)
            with FakeServer(require_key="other", echo_auth_on_401=True) as srv:
                rc, out = self.run_cli(["probe", "--base-url", srv.url, "--key-file", kf])
                self.assertEqual(rc, 2)
                self.assertIn("auth", out)
                self.assertNotIn(SENTINEL, out)
        finally:
            shutil.rmtree(d)


if __name__ == "__main__":
    unittest.main()
