import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from murmur_export import MurmurExportManager, build_router, format_murmur_markdown_entry
from murmurs_store import MurmurStore


@pytest.fixture
def env_setup(tmp_path):
    store = MurmurStore(tmp_path / "data", tmp_path / "data" / "murmurs.sqlite")
    settings_path = tmp_path / "data" / "settings.json"
    outbox_path = tmp_path / "data" / "handoff-outbox.jsonl"
    manager = MurmurExportManager(
        settings_path=settings_path,
        outbox_path=outbox_path,
        murmur_store=store,
        device_name="mac-test",
        env={},
    )
    store.set_on_created(manager.on_murmur_created)
    return store, manager, settings_path, outbox_path


@pytest.fixture
def loopback_webhook():
    received = []
    status_box = {"code": 200, "body": '{"ok": true}'}

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b""
            try:
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                body = raw.decode("utf-8", errors="replace")
            received.append(
                {
                    "path": self.path,
                    "headers": {k.lower(): v for k, v in self.headers.items()},
                    "body": body,
                }
            )
            self.send_response(status_box["code"])
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(status_box["body"].encode("utf-8"))

        def log_message(self, format, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{port}/hook", received, status_box
    finally:
        server.shutdown()
        server.server_close()


def test_zero_config_keeps_murmurs_local_and_searchable(env_setup):
    store, manager, _, _ = env_setup
    created = store.create_murmur(raw_verbatim="本地零配置碎碎念检索测试", ts="2026-12-25T10:15:00+11:00")
    listed = store.list_murmurs(q="零配置")
    assert listed["total"] == 1
    assert listed["items"][0]["id"] == created["id"]
    summary = manager.health_summary()
    assert summary["local_sqlite"] is True
    assert summary["markdown_enabled"] is False
    assert summary["webhook_enabled"] is False
    assert summary["handoff_configured"] is False


def test_markdown_daily_and_single_export_with_dedup(env_setup, tmp_path):
    store, manager, _, _ = env_setup
    inbox = tmp_path / "ObsidianVault" / "Inbox"
    manager.update_config({"markdown": {"enabled": True, "directory": str(inbox), "file_mode": "daily"}})

    m1 = store.create_murmur(
        raw_verbatim="突然想到周报可以自动归档到 Obsidian Inbox",
        ts="2026-12-25T14:32:00+11:00",
        device="macbook-pro",
        meta={"client_id": "cid-md-1"},
    )
    m2 = store.create_murmur(
        raw_verbatim="记得明天给设计师发新版截图",
        ts="2026-12-25T15:05:00+11:00",
        device="macbook-pro",
        meta={"client_id": "cid-md-2"},
    )
    # Retry with same client_id must deduplicate and NOT append twice
    retry = store.create_murmur(
        raw_verbatim="突然想到周报可以自动归档到 Obsidian Inbox",
        ts="2026-12-25T14:32:05+11:00",
        meta={"client_id": "cid-md-1"},
    )
    assert retry["id"] == m1["id"]

    daily_file = inbox / "2026-12-25.md"
    assert daily_file.is_file()
    content = daily_file.read_text(encoding="utf-8")
    assert content.startswith("# 2026-12-25\n")
    assert "## 14:32 · #想法" in content
    assert "## 15:05 · #待办" in content
    assert content.count(f"murmur_id: {m1['id']}") == 1
    assert content.count(f"murmur_id: {m2['id']}") == 1

    # Single-file mode writes murmurs.md with full date + time headings
    manager.update_config({"markdown": {"enabled": True, "directory": str(inbox), "file_mode": "single"}})
    m3 = store.create_murmur(raw_verbatim="单文件汇总模式测试", ts="2026-12-26T09:10:00+11:00")
    single_file = inbox / "murmurs.md"
    assert single_file.is_file()
    single_content = single_file.read_text(encoding="utf-8")
    assert "# Murmurs" in single_content
    assert "## 2026-12-26 09:10 ·" in single_content
    assert m3["id"] in single_content


def test_webhook_auto_post_and_connectivity_test_loopback(env_setup, loopback_webhook):
    store, manager, _, _ = env_setup
    url, received, status_box = loopback_webhook

    manager.update_config(
        {
            "webhook": {
                "enabled": True,
                "url": url,
                "bearer_token": "secret-token-9876",
                "headers": {"X-Custom-Source": "murmur-e2e"},
                "auto_send": True,
            }
        }
    )

    # Connectivity test endpoint
    test_res = manager.test_webhook()
    assert test_res["ok"] is True
    assert test_res["status_code"] == 200
    assert len(received) == 1
    assert received[0]["headers"]["authorization"] == "Bearer secret-token-9876"
    assert received[0]["headers"]["x-custom-source"] == "murmur-e2e"
    assert received[0]["body"]["event"] == "murmur.test"
    assert received[0]["body"]["test"] is True

    # Auto POST on murmur creation
    created = store.create_murmur(
        raw_verbatim="用本地回环端口验证 Webhook 自动推送",
        ts="2026-12-25T16:20:00+11:00",
        device="macbook-pro",
    )
    deadline = time.monotonic() + 3.0
    while len(received) < 2 and time.monotonic() < deadline:
        time.sleep(0.05)
    assert len(received) == 2
    payload = received[1]["body"]
    assert payload["id"] == created["id"]
    assert payload["text"] == "用本地回环端口验证 Webhook 自动推送"
    assert payload["created_at"] == created["ts"]
    assert payload["device"] == "macbook-pro"
    assert payload["event"] == "murmur.created"

    # Non-2xx returns structured error without crashing
    status_box["code"] = 502
    status_box["body"] = "upstream down"
    fail_res = manager.test_webhook()
    assert fail_res["ok"] is False
    assert fail_res["status_code"] == 502
    assert "502" in (fail_res["error"] or "")


def test_local_cli_handoff_real_subprocess(env_setup, tmp_path):
    store, manager, _, _ = env_setup
    captured_file = tmp_path / "cli-captured.json"
    helper = tmp_path / "ingest.py"
    helper.write_text(
        "import sys, json, pathlib\n"
        "data = json.load(sys.stdin)\n"
        f"pathlib.Path({str(captured_file)!r}).write_text(json.dumps(data, ensure_ascii=False), encoding='utf-8')\n"
        "print(json.dumps({'ok': True, 'event_id': 'evt_local_1'}))\n",
        encoding="utf-8",
    )
    py_cmd = f'"{sys.executable}" "{helper}"'
    manager.update_config({"handoff": {"transport": "local_cli", "local_command": py_cmd}})
    assert manager.handoff_client.configured is True
    assert manager.handoff_client.summary()["transport"] == "local_cli"

    murmur = store.create_murmur(raw_verbatim="交给本地 CLI Agent 处理的任务", ts="2026-12-25T17:00:00+11:00")
    res = manager.handoff_client.handoff_murmur(murmur, target="my-agent", client_name="Murmur")
    assert res["ok"] is True
    assert res["channel"] == "local_cli"
    assert res["delivery_state"] == "delivered"
    assert res["remote_receipt"]["event_id"] == "evt_local_1"

    captured = json.loads(captured_file.read_text(encoding="utf-8"))
    assert captured["id"] == murmur["id"]
    assert captured["text"] == "交给本地 CLI Agent 处理的任务"
    assert captured["target"] == "my-agent"

    # Non-zero exit code fails cleanly
    test_fail = manager.test_handoff(transport="local_cli", local_command="exit 7")
    assert test_fail["ok"] is False
    assert "cli_rc=7" in test_fail["error"]


def test_ssh_handoff_accepts_legacy_env_names(tmp_path):
    fake_key = tmp_path / "id_ed25519_test"
    fake_key.write_text("dummy-key", encoding="utf-8")
    store = MurmurStore(tmp_path / "data", tmp_path / "data" / "murmurs.sqlite")
    env = {
        "JOJO_SSH_HOST": "user@agent.example.internal",
        "JOJO_REMOTE_INGEST_CMD": "python3 ~/bin/murmur-ingest.py",
        "JOJO_SSH_KEY": str(fake_key),
        "JOJO_SSH_CONTROL_DIR": str(tmp_path / "cm"),
    }
    manager = MurmurExportManager(
        settings_path=tmp_path / "data" / "settings.json",
        outbox_path=tmp_path / "data" / "outbox.jsonl",
        murmur_store=store,
        env=env,
    )
    summary = manager.handoff_client.summary()
    assert manager.handoff_client.configured is True
    assert summary["transport"] == "ssh"
    assert summary["source"] == "env"
    assert summary["env_ssh_active"] is True
    assert summary["ssh_host"] == "user@agent.example.internal"
    assert summary["ssh_command"] == "python3 ~/bin/murmur-ingest.py"
    assert summary["ssh_key_resolved"] is True

    ssh_cmd = manager.handoff_client._base_ssh_cmd(summary["ssh_host"], fake_key)
    assert ssh_cmd[0] == "/usr/bin/ssh"
    assert str(fake_key) in ssh_cmd
    assert "user@agent.example.internal" == ssh_cmd[-1]


def test_export_config_router_roundtrip_and_preserves_other_settings(env_setup, loopback_webhook):
    store, manager, settings_path, _ = env_setup
    url, received, _ = loopback_webhook
    settings_path.parent.mkdir(parents=True, exist_ok=True)
    settings_path.write_text(json.dumps({"punctuation_style": "casual"}), encoding="utf-8")

    app = FastAPI()
    app.include_router(build_router(manager, murmur_store=store))
    client = TestClient(app)

    r0 = client.get("/v1/murmurs/export/config")
    assert r0.status_code == 200
    assert r0.json()["markdown"]["enabled"] is False
    assert r0.json()["webhook"]["has_bearer_token"] is False

    r1 = client.put(
        "/v1/murmurs/export/config",
        json={
            "webhook": {
                "enabled": True,
                "url": url,
                "bearer_token": "top-secret-token-4321",
                "headers": {"X-App": "Murmur"},
            }
        },
    )
    assert r1.status_code == 200
    body1 = r1.json()
    assert body1["webhook"]["has_bearer_token"] is True
    assert body1["webhook"]["bearer_token_preview"] == "••••4321"
    assert "top-secret-token-4321" not in json.dumps(body1)

    # Partial update without bearer_token preserves existing token & unrelated settings
    r2 = client.put("/v1/murmurs/export/config", json={"webhook": {"auto_send": False}})
    assert r2.status_code == 200
    assert r2.json()["webhook"]["has_bearer_token"] is True
    saved_settings = json.loads(settings_path.read_text(encoding="utf-8"))
    assert saved_settings["punctuation_style"] == "casual"

    # Webhook test route uses preserved token
    r3 = client.post("/v1/murmurs/export/webhook/test", json={})
    assert r3.status_code == 200
    assert r3.json()["ok"] is True
    assert received[-1]["headers"]["authorization"] == "Bearer top-secret-token-4321"

    # Invalid URL rejected with 400
    r4 = client.put("/v1/murmurs/export/config", json={"webhook": {"enabled": True, "url": "ftp://bad.local"}})
    assert r4.status_code == 400


def test_handoff_falls_back_to_webhook_when_ssh_and_cli_absent(env_setup, loopback_webhook):
    store, manager, _, _ = env_setup
    url, received, _ = loopback_webhook
    manager.update_config({"webhook": {"enabled": True, "url": url, "auto_send": False}})
    assert manager.handoff_client.configured is False
    assert manager.handoff_client.can_handoff is True

    murmur = store.create_murmur(raw_verbatim="手动点发给 Agent 走 Webhook 通道", ts="2026-12-25T17:10:00+11:00")
    res = manager.handoff_client.handoff_murmur(murmur, target="my-agent", client_name="Murmur")
    assert res["ok"] is True
    assert res["channel"] == "webhook"
    assert res["delivery_state"] == "delivered"
    assert len(received) == 1
    assert received[0]["body"]["event"] == "murmur.handoff"
    assert received[0]["body"]["id"] == murmur["id"]


def test_export_config_router_blocks_guest_role(env_setup):
    store, manager, _, _ = env_setup
    app = FastAPI()

    @app.middleware("http")
    async def force_guest(request, call_next):
        request.state.auth_role = "guest"
        return await call_next(request)

    app.include_router(build_router(manager, murmur_store=store))
    client = TestClient(app)
    assert client.get("/v1/murmurs/export/config").status_code == 403
    assert client.put("/v1/murmurs/export/config", json={"markdown": {"enabled": False}}).status_code == 403
    assert client.post("/v1/murmurs/export/webhook/test", json={}).status_code == 403


def test_markdown_quotes_what_was_selected_and_copied():
    murmur = {"id": "m_1", "ts": "2026-12-26T10:00:00+11:00", "polished_text": "查一下这个", "tag": "待办",
              "selection": "Traceback:\n\n  KeyError", "clipboard": "https://example.com"}
    entry = format_murmur_markdown_entry(murmur)[2]
    assert "查一下这个\n\n> **选中**\n> Traceback:\n>\n>   KeyError\n\n> **剪贴板**\n> https://example.com\n\n<!--" in entry
