"""Cloud recognition: the server as a real process, talking HTTP to a stand-in for the provider."""
import base64
import io
import json
import os
import socket
import subprocess
import sys
import threading
import time
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import numpy as np
import pytest
import requests
import soundfile

import asr_cloud

SERVER_DIR = Path(__file__).resolve().parent.parent


def test_long_audio_is_cut_in_the_quiet_and_nothing_is_lost():
    rate = asr_cloud.RATE
    samples = np.full(rate * 25, 3000, dtype=np.int16)
    samples[rate * 8 : rate * 8 + rate // 2] = 0
    parts = asr_cloud.split_points(samples, max_part=rate * 10)
    assert rate * 8 <= parts[0][1] <= rate * 8.5
    assert parts[0][0] == 0 and parts[-1][1] == samples.size
    assert all(a[1] == b[0] for a, b in zip(parts, parts[1:]))
    assert all(0 < end - start <= rate * 10 for start, end in parts)
    assert asr_cloud.split_points(samples[: rate * 10], max_part=rate * 10) == [(0, rate * 10)]


@pytest.fixture(scope="module")
def provider():
    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            self.server.seen.append((self.headers["Authorization"], body))
            status = self.server.answers.pop(0) if self.server.answers else 200
            payload = {"text": " 你好 ", "usage": {"cost": 0.1}} if status == 200 else {"error": {"message": "nope"}}
            data = json.dumps(payload).encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args):
            pass

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    httpd.seen, httpd.answers = [], []
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    yield httpd
    httpd.shutdown()


@pytest.fixture(scope="module")
def url(provider, tmp_path_factory):
    home = tmp_path_factory.mktemp("home")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(home),  # no downloaded speech model and no keys in here
        "PERSONAL_INPUT_DIR": str(home / "data"),
        "ASR_PREWARM_ON_START": "0",
        "PEER_SYNC_URL": "",
        "OPENROUTER_API_KEY": "test-key",
        "OPENROUTER_ASR_URL": f"http://127.0.0.1:{provider.server_port}/",
    }
    proc = subprocess.Popen(
        [sys.executable, "-m", "uvicorn", "server:app", "--port", str(port), "--log-level", "warning"],
        cwd=SERVER_DIR,
        env=env,
    )
    base = f"http://127.0.0.1:{port}"
    for _ in range(300):
        assert proc.poll() is None
        try:
            requests.get(f"{base}/health", timeout=1)
            break
        except requests.ConnectionError:
            time.sleep(0.1)
    yield base
    proc.terminate()
    proc.wait(10)


def dictate(url, query=""):
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(16000)
        wav.writeframes(np.full(16000, 20000, dtype=np.int16).tobytes())
    return requests.post(
        f"{url}/v1/audio/transcriptions{query}",
        files={"file": ("a.wav", buf.getvalue(), "audio/wav")},
        data={"store": "false", "sync_murmur": "false"},
        timeout=30,
    )


def test_switching_retrying_and_failing(url, provider):
    settings = f"{url}/v1/settings/asr"
    assert requests.get(settings, timeout=5).json()["backend"] == "local"
    assert dictate(url, "?asr_backend=cloud").json()["raw_verbatim"] == "你好"

    assert requests.post(settings, json={"backend": "cloud"}, headers={"Origin": "https://x.example"}, timeout=5).status_code == 403
    assert requests.post(settings, json={"cloud_provider": "cohere", "backend": "cloud"}, timeout=5).status_code == 400
    assert requests.get(settings, timeout=5).json()["backend"] == "local"
    assert requests.post(settings, json={"backend": "cloud"}, timeout=5).json()["cloud_provider"] == "openrouter"

    provider.seen.clear()
    provider.answers[:] = [503]
    body = dictate(url).json()
    assert body["raw_verbatim"] == "你好" and body["duration"] == 1.0 and len(provider.seen) == 2
    auth, sent = provider.seen[-1]
    assert auth == "Bearer test-key" and sent["language"] == "auto"
    audio, rate = soundfile.read(io.BytesIO(base64.b64decode(sent["input_audio"]["data"])), dtype="int16")
    assert (audio.size, rate, int(audio[0])) == (16000, 16000, 20000)

    provider.seen.clear()
    provider.answers[:] = [402]  # out of credit: no second try, and an error the app keeps the recording for
    failed = dictate(url)
    assert failed.status_code == 503 and "HTTP 402 nope" in failed.text and len(provider.seen) == 1
    assert dictate(url).json()["raw_verbatim"] == "你好"


def test_live_cloud_disables_interim_preview_by_default(url, provider):
    from websockets.sync.client import connect

    assert requests.post(f"{url}/v1/settings/asr", json={"backend": "cloud"}, timeout=5).status_code == 200
    ws_url = url.replace("http://", "ws://", 1) + "/v1/live"
    t = np.arange(16000) / 16000.0
    speech_1s = (np.sin(2 * np.pi * 440 * t) * 0.3 * 32767).astype(np.int16).tobytes()
    quiet_half_s = np.zeros(8000, dtype=np.int16).tobytes()

    # 5 s of continuous speech without a pause: cloud backend must not fire billable interim calls.
    provider.seen.clear()
    with connect(ws_url) as ws:
        ws.send(json.dumps({"type": "start", "session": "cloud-no-interim", "language": "zh"}))
        continuous = quiet_half_s + speech_1s * 5
        for i in range(0, len(continuous), 3200):
            ws.send(continuous[i : i + 3200])
        time.sleep(0.3)
    assert len(provider.seen) == 0

    # A real pause still triggers live recognition once and sends preview text.
    with connect(ws_url) as ws:
        ws.send(json.dumps({"type": "start", "session": "cloud-pause-ok", "language": "zh"}))
        paused = quiet_half_s + speech_1s + quiet_half_s
        for i in range(0, len(paused), 3200):
            ws.send(paused[i : i + 3200])
        reply = json.loads(ws.recv(timeout=5))
    assert reply == {"type": "text", "text": "你好"}
    assert len(provider.seen) == 1
