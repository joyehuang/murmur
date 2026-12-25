"""The real app over HTTP, with the hook script, the MCP process and the Claude Code hook as real processes.

Only the speech model is replaced: it needs a GPU and must never be loaded a second time.
"""
import io
import json
import os
import socket
import sqlite3
import subprocess
import sys
import threading
import time
import types
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest
import requests

SERVER_DIR = Path(__file__).resolve().parent.parent
ASK_HOOK = SERVER_DIR.parent / "integrations/claude-code/murmur-ask"
SPOKEN = "把 登录页 的报错查一下"


@pytest.fixture(scope="module")
def srv(tmp_path_factory):
    home = tmp_path_factory.mktemp("home")
    env = {
        "HOME": str(home),
        "PERSONAL_INPUT_DIR": str(home / "data"),
        "ASR_PREWARM_ON_START": "0",
        "POLISH_API_KEY": "",
        "POLISH_KEY_FILE": str(home / "no-key"),
        "GEMINI_API_KEY": "",
        "PEER_SYNC_URL": "",
        "MURMUR_DICT_DB": str(home / "no-dict"),
    }
    with pytest.MonkeyPatch.context() as mp:
        for key, value in env.items():
            mp.setenv(key, value)
        core = types.ModuleType("mlx.core")
        speech = types.ModuleType("mlx_speech.generation.cohere_asr_v2")
        speech.CohereAsrV2Runtime = None
        for name, module in {
            "mlx": types.ModuleType("mlx"),
            "mlx.core": core,
            "mlx_speech": types.ModuleType("mlx_speech"),
            "mlx_speech.generation": types.ModuleType("mlx_speech.generation"),
            "mlx_speech.generation.cohere_asr_v2": speech,
        }.items():
            mp.setitem(sys.modules, name, module)
        sys.modules["mlx"].core = core
        import server

        def transcribe(path, language=None, timestamps=True):
            return {"text": SPOKEN, "audio_ms": 1000, "asr_ms": 1.0, "lang_used": "zh", "words": []}

        mp.setattr(server.asr_mgr, "transcribe_wav", transcribe)
        mp.setattr(server.asr_mgr, "status", lambda: {"loaded": False})
        import uvicorn

        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        uv = uvicorn.Server(uvicorn.Config(server.app, host="127.0.0.1", port=port, log_level="warning"))
        thread = threading.Thread(target=uv.run, daemon=True)
        thread.start()
        while not uv.started:
            assert thread.is_alive()
            time.sleep(0.02)
        yield types.SimpleNamespace(url=f"http://127.0.0.1:{port}", home=home, app=server)
        uv.should_exit = True
        thread.join(10)


@pytest.fixture
def hook(srv):
    path = srv.home / ".config/murmur/hooks/post-transcribe"
    path.parent.mkdir(parents=True, exist_ok=True)

    def write(script: str):
        path.write_text(script)
        path.chmod(0o755)

    srv.app.post_transcribe.HOOK_PATH = path
    yield write
    path.unlink(missing_ok=True)


def dictate(srv, **fields):
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(b"\0\0" * 16000)
    resp = requests.post(
        f"{srv.url}/v1/audio/transcriptions",
        files={"file": ("a.wav", buf.getvalue(), "audio/wav")},
        data={"sync_murmur": "false", "focused_app_name": "Terminal", **fields},
        timeout=30,
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


# --- post-transcribe hook --------------------------------------------------------------------------


def test_without_a_hook_nothing_changes(srv, hook):
    body = dictate(srv)
    assert body["text"] == SPOKEN and "hook" not in body


def test_hook_gets_the_context_and_its_text_is_returned_and_stored(srv, hook):
    seen = srv.home / "seen.json"
    hook(f"#!/bin/sh\ncat > {seen}\necho 改写后\n")
    body = dictate(srv, selection="Traceback", clipboard="https://example.com/issue")
    assert body["text"] == "改写后" and body["hook"]["changed"]
    payload = json.loads(seen.read_text())
    assert payload["text"] == payload["raw_text"] == SPOKEN
    assert (payload["mode"], payload["app"]) == ("dictation", "Terminal")
    assert (payload["selection"], payload["clipboard"]) == ("Traceback", "https://example.com/issue")

    srv.app._PERSIST_EXECUTOR.submit(lambda: None).result(5)  # history is written in the background
    line = json.loads(Path(body["jsonl_file"]).read_text().splitlines()[-1])
    assert (line["polished_text"], line["text_before_hook"]) == ("改写后", SPOKEN)


def test_broken_or_slow_hook_loses_nothing(srv, hook, monkeypatch):
    hook("#!/bin/sh\necho oops\nexit 1\n")
    body = dictate(srv)
    assert body["text"] == SPOKEN and "exit 1" in body["hook"]["error"]
    monkeypatch.setattr(srv.app.post_transcribe, "TIMEOUT_SEC", 0.5)
    hook("#!/bin/sh\necho oops\nsleep 30\n")
    body = dictate(srv)
    assert body["text"] == SPOKEN and "timed out" in body["hook"]["error"]


def test_hook_can_send_a_dictation_to_murmurs(srv, hook):
    hook("""#!/bin/sh\necho '{"text": "记一下登录页", "route": "murmur"}'\n""")
    body = dictate(srv, selection="ERR_42")
    assert body["hook"]["route"] == "murmur"
    saved = requests.get(f"{srv.url}/v1/murmurs/{body['murmur_id']}").json()
    assert (saved["polished_text"], saved["selection"], saved["capture_mode"]) == ("记一下登录页", "ERR_42", "murmur")


# --- selection and clipboard -----------------------------------------------------------------------


def test_murmur_context_is_stored_and_reaches_the_webhook(srv):
    received = []

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            received.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
            self.send_response(204)
            self.end_headers()

        def log_message(self, *args):
            pass

    hookd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=hookd.serve_forever, daemon=True).start()
    config = {"webhook": {"enabled": True, "url": f"http://127.0.0.1:{hookd.server_address[1]}/"}}
    requests.put(f"{srv.url}/v1/murmurs/export/config", json=config).raise_for_status()
    try:
        with_context = {"text": "晚点查这个原因", "selection": "KeyError: 'x'", "clipboard": "log.txt"}
        created = requests.post(f"{srv.url}/v1/murmurs", json=with_context).json()
        requests.post(f"{srv.url}/v1/murmurs", json={"text": "没有上下文的一条"}).raise_for_status()
        deadline = time.monotonic() + 5
        while len(received) < 2 and time.monotonic() < deadline:
            time.sleep(0.05)
    finally:
        requests.put(f"{srv.url}/v1/murmurs/export/config", json={"webhook": {"enabled": False}}).raise_for_status()
        hookd.shutdown()
    by_text = {m["text"]: m for m in received}
    assert by_text["晚点查这个原因"]["selection"] == "KeyError: 'x'"
    assert by_text["晚点查这个原因"]["clipboard"] == "log.txt"
    assert not {"selection", "clipboard"} & by_text["没有上下文的一条"].keys()
    stored = requests.get(f"{srv.url}/v1/murmurs/{created['id']}").json()
    assert stored["selection"] == "KeyError: 'x'"


def test_murmur_from_an_audio_upload_keeps_its_context(srv):
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1), w.setsampwidth(2), w.setframerate(16000)
        w.writeframes(b"\0\0" * 16000)
    resp = requests.post(
        f"{srv.url}/v1/murmurs", files={"file": ("a.wav", buf.getvalue())}, data={"clipboard": "copied"}, timeout=30
    )
    assert resp.status_code == 200, resp.text
    assert resp.json()["clipboard"] == "copied"


def test_early_cleanup_is_not_reused_after_a_new_copy(srv):
    app = srv.app
    context = dict.fromkeys(
        ("polish_mode", "context_before", "selected_text", "context_after", "window_title", "screen_context",
         "app_name", "bundle_id")
    )
    key = lambda clipboard: app._polish_key(  # noqa: E731
        SPOKEN, punctuation_style="casual", reference=app._polish_reference("LoginPage.tsx", clipboard), **context
    )
    assert key("ERR_42") == key("ERR_42") != key("ERR_43")


def test_text_being_replaced_is_not_also_a_reference(srv):
    reference = srv.app._polish_reference
    assert reference("旧句子", "ERR_42", selected_text="旧句子") == "ERR_42"
    assert reference("ERR_42", "ERR_42") == "ERR_42"
    assert reference(None, "  ") is None


# --- /v1/agent/ask ---------------------------------------------------------------------------------


def ask(srv, **fields):
    resp = requests.post(f"{srv.url}/v1/agent/ask", json={"message": "接下来做什么？", **fields})
    assert resp.status_code == 200, resp.text
    return resp.json()


def later(delay, fn):
    timer = threading.Timer(delay, fn)
    timer.start()
    return timer


def test_long_poll_returns_as_soon_as_the_user_answers(srv):
    q = ask(srv, agent="Pi")
    assert q["status"] == "pending"
    url = f"{srv.url}/v1/agent/ask/{q['id']}"
    later(0.5, lambda: requests.post(f"{url}/reply", json={"text": "先跑测试"}))
    started = time.monotonic()
    answered = requests.get(url, params={"wait_sec": 20}).json()
    assert time.monotonic() - started < 5
    assert (answered["status"], answered["reply"], answered["decision"]) == ("answered", "先跑测试", None)
    assert requests.post(f"{url}/reply", json={"text": "第二次"}).status_code == 409
    assert requests.get(url).json()["reply"] == "先跑测试"


def test_app_hears_about_new_and_closed_questions(srv):
    board = f"{srv.url}/v1/agent/ask"
    revision = requests.get(board).json()["revision"]
    later(0.4, lambda: ask(srv, agent="watch-me"))
    news = requests.get(board, params={"after": revision, "wait_sec": 20}).json()
    mine = [q for q in news["items"] if q["agent"] == "watch-me"]
    assert mine and news["revision"] != revision
    later(0.4, lambda: requests.post(f"{board}/{mine[0]['id']}/dismiss"))
    news = requests.get(board, params={"after": news["revision"], "wait_sec": 20}).json()
    assert mine[0]["id"] not in [q["id"] for q in news["items"]]


def test_question_expires_while_waiting(srv):
    q = ask(srv, timeout_sec=1, wait_sec=20)
    assert q["status"] == "expired"
    assert requests.post(f"{srv.url}/v1/agent/ask/{q['id']}/reply", json={"text": "晚了"}).status_code == 409


def test_new_question_replaces_the_old_one_but_not_permissions(srv):
    first = ask(srv, session_id="s1", kind="stop")
    permission = ask(srv, session_id="s1", kind="permission", message="ls")
    other = ask(srv, session_id="s2", kind="stop")
    second = ask(srv, session_id="s1", kind="stop")
    status = {x["id"]: requests.get(f"{srv.url}/v1/agent/ask/{x['id']}").json()["status"] for x in (first, permission, other, second)}
    assert list(status.values()) == ["dismissed", "pending", "pending", "pending"]
    listed = requests.get(f"{srv.url}/v1/agent/ask", params={"session_id": "s1"}).json()["items"]
    assert [x["id"] for x in listed] == [permission["id"], second["id"]]


@pytest.mark.parametrize(
    ("reply", "decision"),
    [
        ({"text": "可以。"}, "allow"),
        ({"text": "Go ahead"}, "allow"),
        ({"text": "不可以"}, "deny"),
        ({"text": "可以，但是先备份"}, "deny"),
        ({"text": "嗯那个"}, "deny"),
        ({"decision": "allow"}, "allow"),
        ({"text": "可以", "decision": "deny"}, "deny"),
    ],
)
def test_only_a_clear_yes_grants_a_permission(srv, reply, decision):
    q = ask(srv, kind="permission", message="rm -rf build")
    resp = requests.post(f"{srv.url}/v1/agent/ask/{q['id']}/reply", json=reply)
    assert resp.json()["decision"] == decision


def test_web_pages_cannot_answer(srv):
    q = ask(srv, kind="permission", message="rm -rf build")
    origin = {"Origin": "https://evil.example"}
    url = f"{srv.url}/v1/agent/ask"
    assert requests.post(url, json={"message": "x"}, headers=origin).status_code == 403
    assert requests.get(url, headers=origin).status_code == 403
    assert requests.post(f"{url}/{q['id']}/reply", json={"decision": "allow"}, headers=origin).status_code == 403
    assert requests.get(f"{url}/{q['id']}").json()["status"] == "pending"


def test_bad_requests(srv):
    url = f"{srv.url}/v1/agent/ask"
    for body in ({}, {"message": "x", "kind": "?"}, {"message": "x", "timeout_sec": "soon"}, [1]):
        assert requests.post(url, json=body).status_code == 400, body
    assert requests.get(f"{url}/nope").status_code == 404
    assert requests.post(f"{url}/nope/reply", json={"text": "x"}).status_code == 404
    assert requests.post(f"{url}/{ask(srv)['id']}/reply", json={"text": " "}).status_code == 400


def test_open_questions_survive_a_restart(srv):
    q = ask(srv, agent="survivor")
    again = srv.app.agent_ask.AskStore(srv.app.DB_PATH)
    assert q["id"] in [x["id"] for x in again.pending()]


# --- Claude Code hook script -----------------------------------------------------------------------


def run_ask_hook(srv, event, reply=None, wait="10"):
    env = {**os.environ, "MURMUR_SERVER_URL": srv.url, "MURMUR_ASK_WAIT_SEC": wait}
    proc = subprocess.Popen(
        [sys.executable, str(ASK_HOOK)], env=env, text=True,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    proc.stdin.write(json.dumps(event))
    proc.stdin.close()
    proc.stdin = None
    if reply is not None:
        deadline = time.monotonic() + 8
        items = []
        while not items and time.monotonic() < deadline:
            params = {"session_id": event["session_id"]}
            items = requests.get(f"{srv.url}/v1/agent/ask", params=params).json()["items"]
        requests.post(f"{srv.url}/v1/agent/ask/{items[0]['id']}/reply", json=reply).raise_for_status()
    out, err = proc.communicate(timeout=20)
    return proc.returncode, out, err


def test_claude_stop_hook_hands_the_answer_to_claude(srv):
    event = {"hook_event_name": "Stop", "session_id": "c1", "cwd": "/w/app", "last_assistant_message": "测试过了，要提交吗？"}
    code, out, err = run_ask_hook(srv, event, {"text": "提交吧"})
    assert (code, err) == (0, "") and json.loads(out)["decision"] == "block" and "提交吧" in json.loads(out)["reason"]
    assert run_ask_hook(srv, {**event, "session_id": "c2"}, wait="1") == (0, "", "")


def test_claude_permission_hook(srv):
    event = {"hook_event_name": "PermissionRequest", "session_id": "c3", "tool_name": "Bash", "tool_input": {"command": "make"}}
    code, out, _ = run_ask_hook(srv, event, {"text": "可以"})
    assert code == 0 and json.loads(out)["hookSpecificOutput"]["decision"] == {"behavior": "allow"}
    code, out, _ = run_ask_hook(srv, event, {"text": "先别动，换成 make test"})
    decision = json.loads(out)["hookSpecificOutput"]["decision"]
    assert decision["behavior"] == "deny" and "换成 make test" in decision["message"]
    assert run_ask_hook(srv, event, wait="1") == (0, "", "")  # no answer: Claude Code asks on screen


def test_claude_notification_hook_does_not_wait(srv):
    q = ask(srv, session_id="c4", kind="stop")
    event = {"hook_event_name": "Notification", "session_id": "c4", "message": "Claude needs your input"}
    assert run_ask_hook(srv, event) == (0, "", "")
    items = requests.get(f"{srv.url}/v1/agent/ask", params={"session_id": "c4"}).json()["items"]
    assert [(x["id"] == q["id"], x["kind"]) for x in items] == [(True, "stop"), (False, "notification")]


def test_interrupted_claude_hook_takes_its_question_back(srv):
    env = {**os.environ, "MURMUR_SERVER_URL": srv.url}
    proc = subprocess.Popen([sys.executable, str(ASK_HOOK)], env=env, text=True, stdin=subprocess.PIPE)
    proc.stdin.write(json.dumps({"hook_event_name": "Stop", "session_id": "c5"}))
    proc.stdin.close()
    params = {"session_id": "c5"}
    deadline = time.monotonic() + 8
    while not requests.get(f"{srv.url}/v1/agent/ask", params=params).json()["items"]:
        assert time.monotonic() < deadline
    time.sleep(0.2)
    proc.terminate()  # Claude Code does this on Esc
    assert proc.wait(8) == 0
    assert requests.get(f"{srv.url}/v1/agent/ask", params=params).json()["items"] == []


def test_claude_hook_without_a_server_is_silent():
    env = {**os.environ, "MURMUR_SERVER_URL": "http://127.0.0.1:9"}
    event = json.dumps({"hook_event_name": "Stop", "session_id": "x"})
    result = subprocess.run([sys.executable, str(ASK_HOOK)], input=event, env=env, capture_output=True, text=True, timeout=10)
    assert (result.returncode, result.stdout, result.stderr) == (0, "", "")


# --- MCP -------------------------------------------------------------------------------------------


class McpClient:
    def __init__(self, url):
        self.proc = subprocess.Popen(
            [sys.executable, str(SERVER_DIR / "murmur_mcp.py")],
            env={**os.environ, "MURMUR_SERVER_URL": url}, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        )

    def send(self, raw: str):
        self.proc.stdin.write(raw.encode() + b"\n")
        self.proc.stdin.flush()
        return json.loads(self.proc.stdout.readline())

    def rpc(self, method, **params):
        return self.send(json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}))

    def tool(self, name, **arguments):
        result = self.rpc("tools/call", name=name, arguments=arguments)["result"]
        text = result["content"][0]["text"]
        return text if result["isError"] else json.loads(text)

    def close(self):
        self.proc.stdin.close()
        assert self.proc.wait(5) == 0


@pytest.fixture
def mcp(srv):
    client = McpClient(srv.url)
    yield client
    client.close()


def test_mcp_protocol(mcp):
    assert mcp.rpc("initialize", protocolVersion="2025-06-18")["result"]["protocolVersion"] == "2025-06-18"
    assert mcp.rpc("initialize", protocolVersion="1999-01-01")["result"]["protocolVersion"] == "2025-11-25"
    mcp.proc.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')  # must not be answered
    assert mcp.rpc("ping")["result"] == {}
    names = [t["name"] for t in mcp.rpc("tools/list")["result"]["tools"]]
    assert names == ["search_murmurs", "list_recent_dictations", "get_murmur", "learn_lexicon"]
    assert mcp.send("{nope")["error"]["code"] == -32700
    assert mcp.rpc("resources/list")["error"]["code"] == -32601


def test_mcp_reads_murmurs_and_dictations(srv, mcp):
    text = "MCP 能找到的紫色长颈鹿想法"
    created = requests.post(f"{srv.url}/v1/murmurs", json={"text": text, "selection": "ctx"}).json()
    found = mcp.tool("search_murmurs", query="紫色长颈鹿")
    assert found["total"] == 1 and found["items"][0]["id"] == created["id"]
    assert mcp.tool("get_murmur", id=created["id"])["selection"] == "ctx"
    assert "404" in mcp.tool("get_murmur", id="../sessions/recent")
    assert "limit" in mcp.tool("search_murmurs", limit="many")

    spoken = dictate(srv)["id"]
    srv.app._PERSIST_EXECUTOR.submit(lambda: None).result(5)  # history is written in the background
    items = mcp.tool("list_recent_dictations", limit=5)["items"]
    assert spoken in [d["id"] for d in items]
    assert spoken in [d["id"] for d in mcp.tool("list_recent_dictations", query="登录页", limit=100)["items"]]


def test_mcp_teaches_the_lexicon(srv, mcp):
    learned = mcp.tool("learn_lexicon", wrong="库伯内特斯", right="Kubernetes")
    assert learned["ok"]
    entries = requests.get(f"{srv.url}/v1/lexicon/adaptive").json()["entries"]
    assert "Kubernetes" in json.dumps(entries)
    refused = mcp.tool("learn_lexicon", wrong="苹果", right="Kubernetes")
    assert isinstance(refused, str) and "422" in refused


def test_mcp_without_a_server_explains_itself():
    client = McpClient("http://127.0.0.1:9")
    assert "not reachable" in client.tool("search_murmurs", query="x")
    client.close()


def test_health_reports_the_new_parts(srv, hook):
    health = requests.get(f"{srv.url}/health").json()
    assert health["post_transcribe_hook"] is False and isinstance(health["agent_asks_pending"], int)
    with sqlite3.connect(srv.app.DB_PATH) as conn:
        assert conn.execute("SELECT COUNT(*) FROM agent_asks").fetchone()[0] > 0
