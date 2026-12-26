"""Two real servers over HTTP. The public name can move from one to the other and back."""

import sqlite3
import threading
import time

import pytest
import uvicorn
from fastapi import FastAPI

import peer_sync
from murmurs_store import MurmurStore


class Machine:
    def __init__(self, root, name):
        self.name = name
        self.dir = root / name
        self.dir.mkdir()
        self.db = self.dir / "input.sqlite"
        with sqlite3.connect(self.db) as conn:
            conn.execute(
                "CREATE TABLE personal_utterances (id TEXT PRIMARY KEY, ts, device, capture_mode, active_app, "
                "audio_ms, asr_ms, polish_ms, lang_used, raw_verbatim, polished_text, user_edited_text, jsonl_file, "
                "word_timestamps_json, polish_model, polish_mode, polish_error)"
            )
        peer_sync.ensure_utterance_schema(self.db)
        self.store = MurmurStore(self.dir, self.db)
        self.app = FastAPI()
        self.app.include_router(
            peer_sync.build_router(db_path=self.db, murmur_store=self.store, device_name=name, puller=None)
        )

    def record(self, uid, ts):
        with sqlite3.connect(self.db) as conn:
            conn.execute(
                "INSERT INTO personal_utterances (id, ts, device, source_device, raw_verbatim, polished_text) "
                "VALUES (?, ?, 'iphone', 'iphone', ?, ?)",
                (uid, ts, uid, uid),
            )
        self.store.create_murmur(
            raw_verbatim=uid, polished_text=uid, device="iphone", source_device="iphone", ts=ts, utterance_id=uid
        )

    def ids(self):
        with sqlite3.connect(self.db) as conn:
            utterances = [r[0] for r in conn.execute("SELECT id FROM personal_utterances ORDER BY id")]
            murmurs = [r[0] for r in conn.execute("SELECT utterance_id FROM murmurs ORDER BY utterance_id")]
        return utterances, murmurs


class PublicName:
    """A fixed URL whose target can change; no target answers 530 like a tunnel without its machine."""

    def __init__(self):
        self.target = None
        self.server = uvicorn.Server(uvicorn.Config(self._app, port=0, log_level="error", lifespan="off", interface="asgi3"))
        threading.Thread(target=self.server.run, daemon=True).start()
        while not self.server.started:
            time.sleep(0.01)
        self.url = f"http://127.0.0.1:{self.server.servers[0].sockets[0].getsockname()[1]}"

    async def _app(self, scope, receive, send):
        if self.target:
            return await self.target.app(scope, receive, send)
        await send({"type": "http.response.start", "status": 530, "headers": []})
        await send({"type": "http.response.body", "body": b""})


@pytest.fixture
def world(tmp_path, monkeypatch):
    names = [PublicName(), PublicName()]
    token = tmp_path / "token"
    token.write_text("t")
    monkeypatch.setenv("PEER_SYNC_TOKEN_FILE", str(token))
    mac = Machine(tmp_path, "mac")

    def puller(*urls):
        monkeypatch.setenv("PEER_SYNC_URL", " ".join(urls))
        return peer_sync.PeerPuller(
            db_path=mac.db,
            murmur_store=mac.store,
            data_dir=mac.dir,
            device_name="mac",
            owner_lexicon_provider=lambda: {"terms": ["Murmur"]},
        )

    yield names, mac, Machine(tmp_path, "home"), Machine(tmp_path, "cloud"), puller
    for name in names:
        name.server.should_exit = True


def test_captures_left_behind_when_the_name_moved_arrive_when_it_moves_back(world):
    (name, _), mac, home, cloud, puller = world
    sync = puller(name.url)
    name.target = home
    home.record("a", "2026-01-01T10:00:00+00:00")
    sync.pull_once()
    home.record("b", "2026-01-01T10:10:00+00:00")  # home goes offline before the Mac reads this one

    name.target = cloud
    cloud.record("c", "2026-01-10T10:00:00+00:00")
    sync.pull_once()

    name.target = home
    puller(name.url).pull_once()  # also across a restart
    puller(name.url).pull_once()
    assert mac.ids() == (["a", "b", "c"], ["a", "b", "c"])
    assert (cloud.dir / "owner_lexicon_sync.json").is_file()  # each server gets the lexicon


def test_an_offline_peer_does_not_hold_up_the_other(world):
    (home_name, cloud_name), mac, home, cloud, puller = world
    cloud_name.target = cloud
    cloud.record("c", "2026-01-10T10:00:00+00:00")
    sync = puller(home_name.url, cloud_name.url)
    assert sync.pull_once()["ok"] is False  # home is reported as offline
    assert mac.ids() == (["c"], ["c"])

    home.record("a", "2026-01-01T10:00:00+00:00")
    home_name.target = home
    assert sync.pull_once()["ok"] is True
    home_name.target = cloud  # both names lead to the same server
    sync.pull_once()
    assert mac.ids() == (["a", "c"], ["a", "c"])


def test_state_file_with_a_single_cursor_is_carried_over(world):
    (name, _), mac, home, _, puller = world
    (mac.dir / "peer-sync-state.json").write_text(
        '{"origin": "home", "utterance_cursor": "2026-01-05T10:00:00+00:00", "last_lexicon_digest": "d"}'
    )
    status = puller(name.url).status()
    assert status["utterance_cursors"] == {"home": "2026-01-05T10:00:00+00:00"}
    assert "utterance_cursor" not in status
