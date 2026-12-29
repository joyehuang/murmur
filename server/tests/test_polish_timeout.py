"""Real-socket integration tests for DeepSeek polish timeouts and length-scaled budgets."""

from __future__ import annotations

import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

import server


class _UpstreamBehavior:
    def __init__(self, mode: str, release_event: threading.Event):
        self.mode = mode
        self.release_event = release_event
        self.requests = 0
        self.lock = threading.Lock()


def _start_stub_deepseek(mode: str):
    release_event = threading.Event()
    state = _UpstreamBehavior(mode=mode, release_event=release_event)

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args):
            return

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or "0")
            if length > 0:
                self.rfile.read(length)
            with state.lock:
                state.requests += 1

            if state.mode == "hang_before_headers":
                release_event.wait(timeout=15.0)
                return

            if state.mode == "hang_after_headers":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                self.wfile.flush()
                release_event.wait(timeout=15.0)
                return

            if state.mode == "keepalive_only":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                deadline = time.perf_counter() + 12.0
                while not release_event.is_set() and time.perf_counter() < deadline:
                    try:
                        self.wfile.write(b": keep-alive\n\n")
                        self.wfile.flush()
                    except OSError:
                        return
                    release_event.wait(timeout=0.25)
                return

            if state.mode == "slow_long_stream":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Transfer-Encoding", "chunked")
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()

                def _write_chunk(data: bytes) -> bool:
                    try:
                        self.wfile.write(f"{len(data):x}\r\n".encode("ascii") + data + b"\r\n")
                        self.wfile.flush()
                        return True
                    except OSError:
                        return False

                # Emit first token well within the first-token budget, then finish streaming after >3s total.
                time.sleep(0.8)
                chunks = [
                    "第一段润色内容，",
                    "第二段润色内容，",
                    "第三段润色完成。",
                ]
                for idx, piece in enumerate(chunks):
                    if idx > 0:
                        time.sleep(1.3)
                    frame = json.dumps(
                        {"model": "deepseek-flash", "choices": [{"delta": {"content": piece}}]},
                        ensure_ascii=False,
                    )
                    if not _write_chunk(f"data: {frame}\n\n".encode("utf-8")):
                        return
                if not _write_chunk(b"data: [DONE]\n\n"):
                    return
                try:
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                except OSError:
                    return
                return

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    httpd.daemon_threads = True
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    url = f"http://127.0.0.1:{httpd.server_address[1]}/v1/chat/completions"
    return httpd, url, state, release_event


def test_polish_timeout_budget_scales_by_length():
    ttfb_s, total_s, hedge_s = server._polish_timeout_budget(60, "light", base_first_token_s=3.0, base_hedge_s=1.6)
    assert ttfb_s == 3.0
    assert total_s == 4.5
    assert hedge_s == 1.6

    ttfb_m, total_m, hedge_m = server._polish_timeout_budget(400, "restructure", base_first_token_s=3.0, base_hedge_s=1.6)
    assert ttfb_m == 3.5
    assert total_m == 6.5
    assert hedge_m <= round(ttfb_m * 0.55, 2)

    ttfb_l, total_l, hedge_l = server._polish_timeout_budget(1200, "restructure", base_first_token_s=3.0, base_hedge_s=1.6)
    assert ttfb_l == 4.5
    assert total_l == 12.0
    assert hedge_l <= round(ttfb_l * 0.55, 2)

    _, _, hedge_off = server._polish_timeout_budget(100, "light", base_first_token_s=3.0, base_hedge_s=0.0)
    assert hedge_off == 0.0


@pytest.mark.parametrize("mode", ["hang_before_headers", "hang_after_headers", "keepalive_only"])
def test_hung_upstream_falls_back_to_raw_around_3s(monkeypatch, mode):
    httpd, url, state, release_event = _start_stub_deepseek(mode)
    monkeypatch.setattr(server, "POLISH_API_URL", url)
    monkeypatch.setattr(server, "load_polish_key", lambda: "test-key")
    monkeypatch.setattr(server, "POLISH_FIRST_TOKEN_TIMEOUT_SEC", 3.0)
    monkeypatch.setattr(server, "POLISH_HEDGE_SEC", 1.6)

    raw_text = "测试一下上游挂死三秒后直接回退原文"
    t0 = time.perf_counter()
    try:
        out, polish_ms, err, _mode_used, _signals = server.polish_with_deepseek_adaptive(
            raw_text,
            polish_mode="light",
            use_recent_context=False,
            auto_record_usage=False,
            include_owner_lexicon=False,
            learn_adoption=False,
        )
        elapsed = time.perf_counter() - t0
    finally:
        release_event.set()
        httpd.shutdown()
        httpd.server_close()

    assert out == raw_text
    assert err is not None
    assert "timeout" in err.lower()
    assert 2.7 <= elapsed <= 3.7, f"mode={mode} elapsed={elapsed:.2f}s polish_ms={polish_ms} err={err}"
    assert state.requests == 2  # primary + hedge both ran within the shared ~3s budget


def test_healthy_long_stream_completes_past_3s_without_false_kill(monkeypatch):
    httpd, url, state, release_event = _start_stub_deepseek("slow_long_stream")
    monkeypatch.setattr(server, "POLISH_API_URL", url)
    monkeypatch.setattr(server, "load_polish_key", lambda: "test-key")
    monkeypatch.setattr(server, "POLISH_FIRST_TOKEN_TIMEOUT_SEC", 3.0)
    monkeypatch.setattr(server, "POLISH_HEDGE_SEC", 1.6)

    long_raw = "这是一段较长的正常口述测试内容。" * 25  # 400 chars -> ttfb=3.5s, total=6.5s
    t0 = time.perf_counter()
    try:
        out, polish_ms, err, _mode_used, _signals = server.polish_with_deepseek_adaptive(
            long_raw,
            polish_mode="medium",
            punctuation_style="standard",
            use_recent_context=False,
            auto_record_usage=False,
            include_owner_lexicon=False,
            learn_adoption=False,
        )
        elapsed = time.perf_counter() - t0
    finally:
        release_event.set()
        httpd.shutdown()
        httpd.server_close()

    assert err is None
    assert "第一段润色内容" in out and "第二段润色内容" in out and "第三段润色完成" in out
    assert elapsed >= 3.2
    assert state.requests == 1  # first token arrived at 0.8s, so no hedge was fired
