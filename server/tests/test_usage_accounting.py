"""Real-socket and real-SQLite integration tests for Murmur usage accounting & Token Monitor reporting."""

from __future__ import annotations

import json
import sqlite3
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

import polish_router
import server
import tm_reporter


def _start_stub_servers(ds_mode: str = "fast_ok", router_mode: str = "ok"):
    release = threading.Event()
    state: dict[str, Any] = {"ds_reqs": 0, "router_reqs": 0, "hub_payloads": [], "hub_auth": []}
    lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args):
            return

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or "0")
            body_raw = self.rfile.read(length) if length > 0 else b"{}"
            if self.path == "/api/accounting/ingest":
                with lock:
                    state["hub_auth"].append(self.headers.get("Authorization", ""))
                    state["hub_payloads"].append(json.loads(body_raw.decode("utf-8")))
                resp_bytes = json.dumps({"ok": True, "mode": "supplement", "rowCount": len(state["hub_payloads"][-1].get("rows", []))}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp_bytes)))
                self.end_headers()
                self.wfile.write(resp_bytes)
                return

            if self.path == "/v1beta/decisions":
                with lock:
                    state["router_reqs"] += 1
                if router_mode == "hang":
                    release.wait(timeout=10.0)
                    return
                resp_obj = {
                    "answers": {
                        "polish_level": {"choice": "light", "probabilities": {"light": 0.9, "medium": 0.08, "restructure": 0.02}},
                        "has_self_correction": {"noul": 0.01},
                    },
                    "usage": {
                        "total_tokens": 118,
                        "total_input_tokens": 118,
                        "total_output_tokens": 0,
                    },
                }
                resp_bytes = json.dumps(resp_obj).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp_bytes)))
                self.end_headers()
                self.wfile.write(resp_bytes)
                return

            if self.path == "/v1/chat/completions":
                with lock:
                    state["ds_reqs"] += 1
                    req_num = state["ds_reqs"]

                if ds_mode == "hang_all":
                    release.wait(timeout=10.0)
                    return

                if ds_mode == "primary_stall_hedge_wins" and req_num == 1:
                    release.wait(timeout=10.0)
                    return

                frames = [
                    {"model": "deepseek-flash", "choices": [{"delta": {"content": "润色完成。"}}]},
                    {
                        "model": "deepseek-flash",
                        "choices": [],
                        "usage": {
                            "prompt_tokens": 400,
                            "completion_tokens": 12,
                            "total_tokens": 412,
                            "prompt_cache_hit_tokens": 256,
                            "prompt_cache_miss_tokens": 144,
                        },
                    },
                ]
                chunks = [f"data: {json.dumps(fr, ensure_ascii=False)}\n\n".encode("utf-8") for fr in frames]
                chunks.append(b"data: [DONE]\n\n")
                payload_bytes = b"".join(chunks)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(payload_bytes)))
                self.end_headers()
                try:
                    self.wfile.write(payload_bytes)
                    self.wfile.flush()
                except OSError:
                    pass
                return

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    httpd.daemon_threads = True
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{httpd.server_address[1]}"
    return httpd, base, state, release


def _wait_for_rows(db_path: Path, table: str, expected_min: int, timeout_s: float = 3.0) -> list[tuple[Any, ...]]:
    deadline = time.perf_counter() + timeout_s
    while time.perf_counter() < deadline:
        conn = sqlite3.connect(db_path)
        try:
            rows = conn.execute(f"SELECT * FROM {table}").fetchall()
            if len(rows) >= expected_min:
                return rows
        finally:
            conn.close()
        time.sleep(0.05)
    conn = sqlite3.connect(db_path)
    try:
        return conn.execute(f"SELECT * FROM {table}").fetchall()
    finally:
        conn.close()


class UsageAccountingIntegrationTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="murmur-usage-test-")
        self.tmp_dir = Path(self._tmp.name)
        self.db_path = self.tmp_dir / "personal-input.sqlite"
        self.orig = {
            "DATA_DIR": server.DATA_DIR,
            "DB_PATH": server.DB_PATH,
            "USAGE_JSONL_PATH": server.USAGE_JSONL_PATH,
            "MODEL_USAGE_JSONL_PATH": server.MODEL_USAGE_JSONL_PATH,
            "POLISH_API_URL": server.POLISH_API_URL,
            "POLISH_FIRST_TOKEN_TIMEOUT_SEC": server.POLISH_FIRST_TOKEN_TIMEOUT_SEC,
            "POLISH_HEDGE_SEC": server.POLISH_HEDGE_SEC,
            "load_polish_key": server.load_polish_key,
            "tm_usage_reporter": server.tm_usage_reporter,
            "DECISION_API_URL": polish_router.DECISION_API_URL,
            "load_decision_api_key": polish_router.load_decision_api_key,
            "ROUTER_ENABLED": polish_router.ROUTER_ENABLED,
            "ROUTER_MIN_UNITS": polish_router.ROUTER_MIN_UNITS,
            "DUAL_SPECULATION": polish_router.DUAL_SPECULATION,
        }
        server.DATA_DIR = self.tmp_dir
        server.DB_PATH = self.db_path
        server.USAGE_JSONL_PATH = self.tmp_dir / "deepseek-usage.jsonl"
        server.MODEL_USAGE_JSONL_PATH = self.tmp_dir / "model-usage.jsonl"
        server.tm_usage_reporter = tm_reporter.TokenMonitorReporter(self.db_path, hub_url="")
        server.init_db()

    def tearDown(self):
        server.DATA_DIR = self.orig["DATA_DIR"]
        server.DB_PATH = self.orig["DB_PATH"]
        server.USAGE_JSONL_PATH = self.orig["USAGE_JSONL_PATH"]
        server.MODEL_USAGE_JSONL_PATH = self.orig["MODEL_USAGE_JSONL_PATH"]
        server.POLISH_API_URL = self.orig["POLISH_API_URL"]
        server.POLISH_FIRST_TOKEN_TIMEOUT_SEC = self.orig["POLISH_FIRST_TOKEN_TIMEOUT_SEC"]
        server.POLISH_HEDGE_SEC = self.orig["POLISH_HEDGE_SEC"]
        server.load_polish_key = self.orig["load_polish_key"]
        server.tm_usage_reporter = self.orig["tm_usage_reporter"]
        polish_router.DECISION_API_URL = self.orig["DECISION_API_URL"]
        polish_router.load_decision_api_key = self.orig["load_decision_api_key"]
        polish_router.ROUTER_ENABLED = self.orig["ROUTER_ENABLED"]
        polish_router.ROUTER_MIN_UNITS = self.orig["ROUTER_MIN_UNITS"]
        polish_router.DUAL_SPECULATION = self.orig["DUAL_SPECULATION"]
        self._tmp.cleanup()

    def test_hedge_dual_send_records_winner_and_cancelled_primary(self):
        httpd, base, state, release = _start_stub_servers(ds_mode="primary_stall_hedge_wins")
        server.POLISH_API_URL = f"{base}/v1/chat/completions"
        server.load_polish_key = lambda: "test-ds-key"
        server.POLISH_FIRST_TOKEN_TIMEOUT_SEC = 2.0
        server.POLISH_HEDGE_SEC = 0.35
        try:
            out, _ms, err, _mode, signals = server.polish_with_deepseek_adaptive(
                "测试 hedge 双发记账",
                polish_mode="light",
                use_recent_context=False,
                auto_record_usage=True,
                include_owner_lexicon=False,
                learn_adoption=False,
            )
            self.assertIsNone(err)
            self.assertTrue(signals.get("hedged"))
            self.assertIn("润色完成", out)
            self.assertEqual(state["ds_reqs"], 2)

            ds_rows = _wait_for_rows(self.db_path, "deepseek_usage_events", 1)
            mu_rows = _wait_for_rows(self.db_path, "model_usage_events", 1)
            self.assertEqual(len(ds_rows), 1)
            self.assertEqual(len(mu_rows), 1)
            # Check exact column values via query
            conn = sqlite3.connect(self.db_path)
            try:
                ds = conn.execute("SELECT call_type, total_tokens FROM deepseek_usage_events").fetchone()
                mu = conn.execute("SELECT call_type, token_status, billing_possible, total_tokens FROM model_usage_events").fetchone()
            finally:
                conn.close()
            self.assertEqual(ds, ("polish", 412))
            self.assertEqual(mu, ("polish_hedge_extra", "unreported_possible_billing", 1, 0))
        finally:
            release.set()
            httpd.shutdown()
            httpd.server_close()

    def test_timeout_records_both_attempts_as_zero_token_possible_billing(self):
        httpd, base, state, release = _start_stub_servers(ds_mode="hang_all")
        server.POLISH_API_URL = f"{base}/v1/chat/completions"
        server.load_polish_key = lambda: "test-ds-key"
        server.POLISH_FIRST_TOKEN_TIMEOUT_SEC = 0.9
        server.POLISH_HEDGE_SEC = 0.35
        try:
            raw = "超时不能估造token"
            out, _ms, err, _mode, _signals = server.polish_with_deepseek_adaptive(
                raw,
                polish_mode="light",
                use_recent_context=False,
                auto_record_usage=True,
                include_owner_lexicon=False,
                learn_adoption=False,
            )
            self.assertEqual(out, raw)
            self.assertIsNotNone(err)
            self.assertIn("timeout", err)
            self.assertEqual(state["ds_reqs"], 2)

            mu_rows = _wait_for_rows(self.db_path, "model_usage_events", 2)
            self.assertEqual(len(mu_rows), 2)
            conn = sqlite3.connect(self.db_path)
            try:
                ds_cnt = conn.execute("SELECT COUNT(*) FROM deepseek_usage_events").fetchone()[0]
                mu_list = conn.execute(
                    "SELECT call_type, token_status, billing_possible, total_tokens FROM model_usage_events ORDER BY call_type"
                ).fetchall()
            finally:
                conn.close()
            self.assertEqual(ds_cnt, 0)
            self.assertEqual(
                mu_list,
                [
                    ("polish_hedge_extra", "unreported_possible_billing", 1, 0),
                    ("polish_timeout", "unreported_possible_billing", 1, 0),
                ],
            )
        finally:
            release.set()
            httpd.shutdown()
            httpd.server_close()

    def test_polish_router_records_exact_gemini_decision_tokens(self):
        httpd, base, state, release = _start_stub_servers(ds_mode="fast_ok", router_mode="ok")
        server.POLISH_API_URL = f"{base}/v1/chat/completions"
        server.load_polish_key = lambda: "test-ds-key"
        polish_router.DECISION_API_URL = f"{base}/v1beta/decisions"
        polish_router.load_decision_api_key = lambda: "test-dec-key"
        polish_router.ROUTER_ENABLED = True
        polish_router.ROUTER_MIN_UNITS = 4
        polish_router.DUAL_SPECULATION = False
        try:
            _out, _ms, err, _mode, sig = server.polish_routed(
                "今天下午测试一下档位路由模型记账是否准确落地",
                polish_mode="auto",
                use_recent_context=False,
                auto_record_usage=True,
                include_owner_lexicon=False,
                learn_adoption=False,
            )
            self.assertIsNone(err)
            self.assertEqual(state["router_reqs"], 1)
            self.assertEqual(sig["router"]["usage"]["total_tokens"], 118)

            _wait_for_rows(self.db_path, "deepseek_usage_events", 1)
            _wait_for_rows(self.db_path, "model_usage_events", 1)
            conn = sqlite3.connect(self.db_path)
            try:
                mu = conn.execute(
                    "SELECT provider, model, call_type, token_status, prompt_tokens, total_tokens FROM model_usage_events"
                ).fetchone()
            finally:
                conn.close()
            self.assertEqual(mu, ("google-ai-studio", "gemini-decision-2", "polish_router", "exact", 118, 118))
        finally:
            release.set()
            httpd.shutdown()
            httpd.server_close()

    def test_backfill_idempotency_privacy_dedup_and_hub_sync(self):
        # Seed historical artifacts with sensitive text that MUST NEVER leak
        (self.tmp_dir / "deepseek-usage.jsonl").write_text(
            "\n".join([
                json.dumps({
                    "id": "ds_jsonl_only_1", "ts": "2026-12-18T21:14:14+11:00", "date": "2026-12-18",
                    "device": "macbook-pro", "call_type": "polish_preview", "model": "deepseek-flash",
                    "pricing_tier": "off_peak", "prompt_tokens": 1000, "completion_tokens": 50,
                    "total_tokens": 1050, "prompt_cache_hit_tokens": 700, "prompt_cache_miss_tokens": 300,
                    "cost_cny": 0.0005, "cost_usd": 0.000075, "latency_ms": 320.0
                }),
                json.dumps({
                    "id": "ds_vps_other", "ts": "2026-12-29T12:00:00+08:00", "date": "2026-12-29",
                    "device": "vps-cloud", "call_type": "polish", "model": "deepseek-flash",
                    "pricing_tier": "peak", "prompt_tokens": 9999, "completion_tokens": 999,
                    "total_tokens": 10998, "prompt_cache_hit_tokens": 0, "prompt_cache_miss_tokens": 9999,
                    "cost_cny": 0.05, "cost_usd": 0.007, "latency_ms": 500.0
                }),
            ]) + "\n",
            encoding="utf-8",
        )
        conn = sqlite3.connect(self.db_path)
        try:
            # Legacy pre-logging utterance + timeout utterance + iphone utterance (must be excluded)
            conn.execute(
                "INSERT INTO personal_utterances (id, ts, device, capture_mode, polish_ms, polish_model, polish_mode, polish_error, total_tokens, raw_verbatim, polished_text, jsonl_file) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                ("utt_legacy_1", "2026-12-17T21:15:00+11:00", "macbook-pro", "dictation", 500.0, "deepseek-flash", "legacy", None, 0, "SECRET_TRANSCRIPT_TEXT_NEVER_LEAK", "SECRET_TRANSCRIPT_TEXT_NEVER_LEAK", "sessions/2026-12-17.jsonl"),
            )
            conn.execute(
                "INSERT INTO personal_utterances (id, ts, device, capture_mode, polish_ms, polish_model, polish_mode, polish_error, total_tokens, raw_verbatim, polished_text, jsonl_file) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                ("utt_timeout_1", "2026-12-29T15:27:30+08:00", "macbook-pro", "dictation", 10300.0, "deepseek-flash", "light", "Read timed out.", 0, "SECRET_TRANSCRIPT_TEXT_NEVER_LEAK", "SECRET_TRANSCRIPT_TEXT_NEVER_LEAK", "sessions/2026-12-29.jsonl"),
            )
            conn.execute(
                "INSERT INTO personal_utterances (id, ts, device, capture_mode, polish_ms, polish_model, polish_mode, polish_error, total_tokens, raw_verbatim, polished_text, jsonl_file) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                ("utt_iphone_1", "2026-12-19T00:39:54+11:00", "iphone", "dictation", 663.0, "deepseek-flash", "restructure", None, 0, "SECRET_IPHONE_TEXT", "SECRET_IPHONE_TEXT", "sessions/2026-12-19.jsonl"),
            )
            conn.commit()
        finally:
            conn.close()

        sess_dir = self.tmp_dir / "sessions"
        sess_dir.mkdir(exist_ok=True)
        (sess_dir / "2026-12-29.jsonl").write_text(
            json.dumps({
                "id": "utt_timeout_1", "ts": "2026-12-29T15:27:30+08:00", "device": "macbook-pro",
                "raw_verbatim": "SECRET_SESSION_TEXT", "polished_text": "SECRET_SESSION_TEXT",
                "polish_model": "deepseek-flash", "polish_mode": "light", "polish_error": "Read timed out.",
                "polish_signals": {
                    "hedged": True,
                    "router": {"engine": "gemini-decision-2", "ms": 250.0, "final": "light", "speculated": ["light"]}
                }
            }) + "\n",
            encoding="utf-8",
        )
        (self.tmp_dir / "gatekeeper_decisions.jsonl").write_text(
            "\n".join([
                json.dumps({"ts": "2026-12-29T15:30:41+08:00", "text": "SECRET_GATEKEEPER_TEXT", "engine": "gemini-decision-2", "latency_ms": 343.0}),
                json.dumps({"ts": "2026-12-29T15:30:45+08:00", "text": "Okay", "engine": "rule_fast_drop", "latency_ms": 0.0}),
            ]) + "\n",
            encoding="utf-8",
        )

        bf1 = tm_reporter.backfill_historical_usage(self.tmp_dir, self.db_path)
        self.assertEqual(bf1["deepseek_jsonl_imported"], 1)
        self.assertEqual(bf1["legacy_polish_no_token"], 1)
        self.assertEqual(bf1["historical_timeouts"], 1)
        self.assertEqual(bf1["historical_router_calls"], 1)
        self.assertEqual(bf1["historical_hedge_or_dualspec_extra"], 1)
        self.assertEqual(bf1["historical_gatekeeper_calls"], 1)

        # Idempotent second run must insert zero duplicates
        bf2 = tm_reporter.backfill_historical_usage(self.tmp_dir, self.db_path)
        self.assertEqual(sum(bf2.values()), 0)

        httpd, base, state, release = _start_stub_servers()
        try:
            reporter = tm_reporter.TokenMonitorReporter(
                self.db_path,
                hub_url=base,
                secret="test-hub-secret",
                device_id="joyes-macbook-pro-local",
                source="murmur-mbp",
                include_devices=("macbook-pro", "mac"),
            )
            res = reporter.sync_now()
            self.assertTrue(res["ok"])
            self.assertEqual(state["hub_auth"], ["Bearer test-hub-secret"])
            payload = state["hub_payloads"][0]
            self.assertEqual(payload["mode"], "supplement")
            self.assertEqual(payload["deviceId"], "joyes-macbook-pro-local")
            self.assertEqual(payload["streamId"], "murmur-mbp")

            serialized = json.dumps(payload, ensure_ascii=False)
            self.assertNotIn("SECRET_TRANSCRIPT_TEXT_NEVER_LEAK", serialized)
            self.assertNotIn("SECRET_SESSION_TEXT", serialized)
            self.assertNotIn("SECRET_GATEKEEPER_TEXT", serialized)
            self.assertNotIn("SECRET_IPHONE_TEXT", serialized)

            # Verify vps-cloud & iphone were excluded and exact tokens were preserved
            tot_tok = sum(r["totalTokens"] for r in payload["rows"])
            self.assertEqual(tot_tok, 1050)
            by_task = {r["taskId"]: r for r in payload["rows"]}
            self.assertIn("murmur-mbp:polish_preview", by_task)
            self.assertIn("murmur-mbp:polish_historical_no_token", by_task)
            self.assertIn("murmur-mbp:polish_timeout", by_task)
            self.assertIn("murmur-mbp:polish_hedge_extra", by_task)
            self.assertIn("murmur-mbp:polish_router", by_task)
            self.assertIn("murmur-mbp:murmur_gatekeeper", by_task)
            self.assertEqual(by_task["murmur-mbp:polish_timeout"]["totalTokens"], 0)
            self.assertEqual(by_task["murmur-mbp:polish_timeout"]["possibleBillingTurns"], 1)
        finally:
            release.set()
            httpd.shutdown()
            httpd.server_close()


if __name__ == "__main__":
    unittest.main()
