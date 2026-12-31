from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import stat
from pathlib import Path

import pytest
from fastapi import FastAPI, Request
from fastapi.testclient import TestClient

import full_backup


def _make_wal_sqlite(path: Path, table_sql: str, inserts: list[tuple[str, tuple]]) -> sqlite3.Connection:
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(path))
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA wal_autocheckpoint=0")  # Keep recent writes in -wal to prove online backup captures them.
    conn.execute(table_sql)
    for sql, params in inserts:
        conn.execute(sql, params)
    conn.commit()
    return conn


def _seed_murmur_env(tmp_path: Path, sentinel_text: str = "PRIVATE_SENTINEL_TRANSCRIPT_9981"):
    data_dir = tmp_path / "personal-input"
    base_dir = tmp_path / "server"
    app_dir = tmp_path / "app-support" / "dev.joyehuang.murmur"
    target_dir = tmp_path / "backup-target"
    for d in (data_dir / "sessions", base_dir, app_dir / "Recordings"):
        d.mkdir(parents=True, exist_ok=True)

    # Keep live WAL connections open while backing up!
    conns: list[sqlite3.Connection] = []
    conns.append(
        _make_wal_sqlite(
            data_dir / "personal-input.sqlite",
            "CREATE TABLE personal_utterances (id TEXT PRIMARY KEY, ts TEXT, raw_verbatim TEXT, polished_text TEXT, user_edited_text TEXT)",
            [
                (
                    "INSERT INTO personal_utterances VALUES (?, ?, ?, ?, ?)",
                    ("utt_1", "2026-12-30T10:00:00+11:00", sentinel_text, sentinel_text + " polished", sentinel_text + " edited"),
                )
            ],
        )
    )
    conns.append(
        _make_wal_sqlite(
            data_dir / "adaptive_lexicon.sqlite",
            "CREATE TABLE entries (id INTEGER PRIMARY KEY, kind TEXT, wrong TEXT, right TEXT)",
            [("INSERT INTO entries VALUES (?, ?, ?, ?)", (1, "fix", "木木", "Murmur"))],
        )
    )
    conns.append(
        _make_wal_sqlite(
            app_dir / "default.store",
            "CREATE TABLE ZTRANSCRIPTION (Z_PK INTEGER PRIMARY KEY, ZTEXT TEXT, ZRAWTEXT TEXT)",
            [("INSERT INTO ZTRANSCRIPTION VALUES (?, ?, ?)", (1, sentinel_text, sentinel_text))],
        )
    )
    conns.append(
        _make_wal_sqlite(
            app_dir / "dictionary.store",
            "CREATE TABLE ZVOCABULARYWORD (Z_PK INTEGER PRIMARY KEY, ZWORD TEXT)",
            [("INSERT INTO ZVOCABULARYWORD VALUES (?, ?)", (1, "Murmur"))],
        )
    )

    # JSONL + lexicon + settings (including secrets that MUST NOT be backed up)
    (data_dir / "murmurs.jsonl").write_text(json.dumps({"id": "m_1", "text": sentinel_text}) + "\n", encoding="utf-8")
    (data_dir / "sessions" / "2026-12-30.jsonl").write_text(
        json.dumps({"id": "utt_1", "raw_verbatim": sentinel_text}) + "\n" + ("x" * 200) + "\n",
        encoding="utf-8",
    )
    (base_dir / "lexicon.json").write_text(json.dumps({"terms": ["Murmur", "Joye"]}), encoding="utf-8")
    (base_dir / "owner_profile.json").write_text(json.dumps({"name": "Joye"}), encoding="utf-8")
    (data_dir / "settings.json").write_text(
        json.dumps(
            {
                "punctuation_style": "casual",
                "murmurs_export": {
                    "markdown": {"enabled": True, "directory": "/tmp/md"},
                    "webhook": {
                        "enabled": True,
                        "url": "https://example.com/hook",
                        "bearer_token": "SUPER_SECRET_BEARER_TOKEN_12345",
                        "headers": {
                            "Authorization": "Bearer TOP_SECRET_HDR",
                            "X-API-Key": "sk-secret-header-key",
                            "X-Custom-Safe": "murmur",
                        },
                    },
                },
                "deep_secret_api_key": "sk-live-987654321",
            },
            indent=2,
        ),
        encoding="utf-8",
    )
    (app_dir / "app-settings-backup.json").write_text(
        json.dumps(
            {
                "version": "1.0.0",
                "generalSettings": {"pasteMethod": "default"},
                "customCloudModels": [{"name": "custom", "apiKey": "sk-should-be-stripped"}],
            }
        ),
        encoding="utf-8",
    )

    # Raw audio files (including space & Unicode filename)
    audio_files = {
        "rec_001.wav": b"RIFF0001WAVEfmt audio-one",
        "rec 002 录音.wav": b"RIFF0002WAVEfmt audio-two-unicode",
        "rec_003.m4a": b"ftypM4A audio-three",
    }
    for name, payload in audio_files.items():
        (app_dir / "Recordings" / name).write_bytes(payload)

    mgr = full_backup.FullBackupManager(
        data_dir=data_dir,
        base_dir=base_dir,
        settings_path=data_dir / "settings.json",
        db_path=data_dir / "personal-input.sqlite",
        adaptive_lexicon_path=data_dir / "adaptive_lexicon.sqlite",
        device_name="mbp-test",
        env={},
        batch_max_files=2,
    )
    return mgr, conns, data_dir, base_dir, app_dir, target_dir, audio_files


def test_default_disabled_and_secret_sanitizer():
    sanitized = full_backup.sanitize_settings_dict(
        {
            "punctuation_style": "casual",
            "api_key": "sk-123",
            "nested": {
                "bearer_token": "tok-abc",
                "has_bearer_token": True,
                "safe_key": "value",
                "looks_like_key": "sk-hidden-in-generic-field",
                "headers": {
                    "Authorization": "Bearer abc",
                    "X-API-Key": "secret",
                    "Cookie": "sid=123",
                    "X-Source": "murmur",
                },
            },
        }
    )
    assert sanitized["punctuation_style"] == "casual"
    assert "api_key" not in sanitized
    assert "bearer_token" not in sanitized["nested"]
    assert sanitized["nested"]["has_bearer_token"] is True
    assert sanitized["nested"]["safe_key"] == "value"
    assert "looks_like_key" not in sanitized["nested"]
    assert sanitized["nested"]["headers"] == {"X-Source": "murmur"}


def test_full_backfill_incremental_append_only_permissions_and_restore(tmp_path: Path):
    sentinel = "PRIVATE_SENTINEL_TRANSCRIPT_9981"
    mgr, conns, data_dir, base_dir, app_dir, target_dir, audio_files = _seed_murmur_env(tmp_path, sentinel)
    try:
        # 1) Disabled by default
        assert mgr.raw_config()["enabled"] is False
        skipped_res = mgr.run_backup()
        assert skipped_res["skipped"] is True

        # 2) Configure local target & enable
        mgr.update_config(
            {
                "enabled": True,
                "target_type": "local",
                "local_dir": str(target_dir),
                "device_id": "mbp-test",
                "app_data_dir": str(app_dir),
            }
        )
        probe = mgr.test_connection()
        assert probe["ok"] is True
        assert probe["disk_free_bytes"] > 0

        # 3) First full backfill (while WAL connections are still open!)
        res1 = mgr.run_backup()
        assert res1["ok"] is True
        assert res1["audio"]["uploaded"] == 3
        assert res1["audio"]["total_tracked"] == 3
        assert res1["snapshot"]["uploaded"] is True
        snap1_id = res1["snapshot"]["snapshot_id"]

        # Verify zero secrets in backed-up settings & zero transcript text in manifests/state
        device_backup_dir = target_dir / "mbp-test"
        snap1_dir = device_backup_dir / "snapshots" / snap1_id
        backed_settings = (snap1_dir / "config" / "settings.sanitized.json").read_text(encoding="utf-8")
        backed_app_settings = (snap1_dir / "config" / "app-settings.sanitized.json").read_text(encoding="utf-8")
        assert "SUPER_SECRET_BEARER_TOKEN_12345" not in backed_settings
        assert "TOP_SECRET_HDR" not in backed_settings
        assert "sk-secret-header-key" not in backed_settings
        assert "sk-live-987654321" not in backed_settings
        assert "sk-should-be-stripped" not in backed_app_settings
        assert '"X-Custom-Safe": "murmur"' in backed_settings

        for meta_file in (
            snap1_dir / "manifest.json",
            device_backup_dir / "audio-manifest.json",
            device_backup_dir / "latest.json",
            data_dir / "backup-state.json",
        ):
            assert sentinel not in meta_file.read_text(encoding="utf-8")

        # Verify strict 0700 dirs and 0600 files across entire backup root, and zero -wal/-shm sidecars
        assert stat.S_IMODE(target_dir.stat().st_mode) == 0o700
        assert stat.S_IMODE(device_backup_dir.stat().st_mode) == 0o700
        for p in device_backup_dir.rglob("*"):
            assert not p.name.endswith(("-wal", "-shm")), f"unexpected SQLite sidecar in backup: {p}"
            mode = stat.S_IMODE(p.stat().st_mode)
            if p.is_dir():
                assert mode == 0o700, f"dir {p} has mode {oct(mode)}"
            elif p.is_file():
                assert mode == 0o600, f"file {p} has mode {oct(mode)}"

        # 4) Second run with no changes is a no-op incremental
        res2 = mgr.run_backup()
        assert res2["ok"] is True
        assert res2["audio"]["uploaded"] == 0
        assert res2["audio"]["skipped"] == 3
        assert res2["snapshot"]["uploaded"] is False
        assert res2["snapshot"]["unchanged"] is True

        # 5) Simulate local deletion & truncation + 1 new recording -> backup MUST remain append-only!
        (app_dir / "Recordings" / "rec_001.wav").unlink()
        conns[0].execute("DELETE FROM personal_utterances WHERE id = 'utt_1'")
        conns[0].commit()
        (data_dir / "sessions" / "2026-12-30.jsonl").write_text("{}\n", encoding="utf-8")
        (app_dir / "Recordings" / "rec_004.wav").write_bytes(b"RIFF0004WAVEfmt audio-four")

        res3 = mgr.run_backup()
        assert res3["ok"] is True
        assert res3["audio"]["uploaded"] == 1
        assert res3["audio"]["total_tracked"] == 4
        assert res3["snapshot"]["uploaded"] is True
        snap2_id = res3["snapshot"]["snapshot_id"]
        assert snap2_id != snap1_id

        # Deleted audio STILL exists on backup target; old snapshot STILL has utt_1; old session preserved!
        assert (device_backup_dir / "audio" / "app" / "rec_001.wav").read_bytes() == audio_files["rec_001.wav"]
        assert (device_backup_dir / "audio" / "app" / "rec_004.wav").is_file()
        old_db = sqlite3.connect(str(snap1_dir / "db" / "personal-input.sqlite"))
        try:
            assert old_db.execute("SELECT COUNT(*) FROM personal_utterances WHERE id='utt_1'").fetchone()[0] == 1
        finally:
            old_db.close()
        preserved_sessions = list((device_backup_dir / "jsonl" / "sessions").glob("2026-12-30.preserved-*.jsonl"))
        assert len(preserved_sessions) == 1

        # Full remote verification passes
        ver = mgr.verify_remote()
        assert ver["ok"] is True
        assert ver["audio"]["verified_count"] == 4
        assert ver["snapshot"]["ok"] is True
        assert ver["permission_issues"] == []

        # 6) Actual sample restore verification from snap1 (before local deletion!)
        restore_dir = tmp_path / "restored-sample"
        restored = full_backup.restore_backup(
            source_device_dir=device_backup_dir,
            target_dir=restore_dir,
            snapshot_id=snap1_id,
            include_audio=True,
        )
        assert restored["ok"] is True
        assert restored["audio_files_restored"] == 4
        assert restored["snapshot_files_restored"] == restored["snapshot_files_expected"]
        assert restored["databases"]["db/personal-input.sqlite"]["integrity"] == "ok"
        assert restored["databases"]["db/personal-input.sqlite"]["tables"]["personal_utterances"] == 1
        assert restored["databases"]["db/app-default.store"]["tables"]["ZTRANSCRIPTION"] == 1
        assert restored["databases"]["db/app-dictionary.store"]["tables"]["ZVOCABULARYWORD"] == 1
        assert (restore_dir / "app-data" / "Recordings" / "rec_001.wav").read_bytes() == audio_files["rec_001.wav"]
        assert (restore_dir / "app-data" / "Recordings" / "rec 002 录音.wav").read_bytes() == audio_files["rec 002 录音.wav"]
        assert (restore_dir / "server-config" / "lexicon.json").is_file()
        assert "SUPER_SECRET_BEARER_TOKEN_12345" not in (restore_dir / "server-data" / "settings.sanitized.json").read_text(encoding="utf-8")
    finally:
        for c in conns:
            c.close()


def test_resumable_backfill_after_mid_batch_disconnect(tmp_path: Path):
    mgr, conns, data_dir, _base_dir, app_dir, target_dir, _audio_files = _seed_murmur_env(tmp_path)
    try:
        # Add 2 more audio files -> total 5 files; with batch_max_files=2 -> 3 batches (2, 2, 1)
        (app_dir / "Recordings" / "rec_004.wav").write_bytes(b"audio-4")
        (app_dir / "Recordings" / "rec_005.wav").write_bytes(b"audio-5")
        mgr.update_config(
            {
                "enabled": True,
                "target_type": "local",
                "local_dir": str(target_dir),
                "device_id": "mbp-resume",
                "app_data_dir": str(app_dir),
            }
        )

        # Simulate network drop on the 2nd batch only (real transfer for batch 1, real failure on batch 2)
        real_transfer = mgr._transfer_and_verify_audio_batch
        calls = {"n": 0}

        def flaky_transfer(cfg, batch, device_dir_str):
            calls["n"] += 1
            if calls["n"] == 2:
                raise RuntimeError("SSH connection lost mid-backfill")
            return real_transfer(cfg, batch, device_dir_str)

        mgr._transfer_and_verify_audio_batch = flaky_transfer  # type: ignore[method-assign]
        res_fail = mgr.run_backup()
        assert res_fail["ok"] is False
        assert "SSH connection lost" in res_fail["error"]
        # Batch 1 (2 files) is already committed locally & remotely!
        st_mid = mgr.status()
        assert st_mid["backed_up_audio_count"] == 2
        assert st_mid["initial_backfill_completed"] is False

        # Reconnect -> resume finishes ONLY the remaining 3 files!
        mgr._transfer_and_verify_audio_batch = real_transfer  # type: ignore[method-assign]
        res_ok = mgr.run_backup()
        assert res_ok["ok"] is True
        assert res_ok["audio"]["skipped"] == 2
        assert res_ok["audio"]["uploaded"] == 3
        assert res_ok["audio"]["total_tracked"] == 5
        assert mgr.status()["initial_backfill_completed"] is True
        assert mgr.verify_remote()["ok"] is True
    finally:
        for c in conns:
            c.close()


def test_archive_incoming_audio_opt_in(tmp_path: Path):
    mgr, conns, data_dir, _base_dir, app_dir, target_dir, _audio_files = _seed_murmur_env(tmp_path)
    try:
        sample_upload = tmp_path / "incoming.m4a"
        sample_upload.write_bytes(b"ftypM4A incoming-iphone-voice")

        # Off by default -> nothing archived
        assert mgr.archive_incoming_audio(sample_upload, utt_id="utt_iphone_1", suffix=".m4a") is None
        assert not (data_dir / "recordings").exists()

        # Enable archive_incoming_audio + local backup
        mgr.update_config(
            {
                "enabled": True,
                "target_type": "local",
                "local_dir": str(target_dir),
                "device_id": "vps-cloud",
                "archive_incoming_audio": True,
                "app_data_dir": str(app_dir),
            }
        )
        archived = mgr.archive_incoming_audio(sample_upload, utt_id="utt_iphone_1", suffix=".m4a")
        assert archived is not None and archived.is_file()
        assert stat.S_IMODE(archived.stat().st_mode) == 0o600

        res = mgr.run_backup()
        assert res["ok"] is True
        # 3 app recordings + 1 server archived recording
        assert res["audio"]["total_tracked"] == 4
        assert mgr.verify_remote()["ok"] is True
    finally:
        for c in conns:
            c.close()


def test_router_owner_auth_origin_guard_and_privacy(tmp_path: Path):
    sentinel = "PRIVATE_SENTINEL_TRANSCRIPT_9981"
    mgr, conns, _data_dir, _base_dir, app_dir, target_dir, _audio_files = _seed_murmur_env(tmp_path, sentinel)
    try:
        app = FastAPI()

        @app.middleware("http")
        async def role_mw(request: Request, call_next):
            request.state.auth_role = request.headers.get("x-test-role", "owner")
            return await call_next(request)

        app.include_router(full_backup.build_router(mgr))
        client = TestClient(app)

        # Guest rejected
        assert client.get("/v1/backup/config", headers={"x-test-role": "guest"}).status_code == 403
        # Cross-origin web page rejected
        assert client.get("/v1/backup/config", headers={"Origin": "https://evil.example"}).status_code == 403
        assert client.put("/v1/backup/config", headers={"Origin": "https://evil.example"}, json={"enabled": True}).status_code == 403

        # Reject unsafe SSH host option injection
        bad = client.put("/v1/backup/config", json={"enabled": True, "target_type": "ssh", "ssh_host": "-oProxyCommand=id"})
        assert bad.status_code == 400

        # Owner workflow end-to-end
        r_cfg = client.put(
            "/v1/backup/config",
            json={
                "enabled": True,
                "target_type": "local",
                "local_dir": str(target_dir),
                "device_id": "mbp-api",
                "app_data_dir": str(app_dir),
            },
        )
        assert r_cfg.status_code == 200
        assert r_cfg.json()["enabled"] is True

        r_inv = client.get("/v1/backup/inventory")
        assert r_inv.status_code == 200
        assert r_inv.json()["audio"]["count"] == 3
        assert sentinel not in r_inv.text

        r_run = client.post("/v1/backup/run", json={"wait": True})
        assert r_run.status_code == 200
        assert r_run.json()["ok"] is True
        assert sentinel not in r_run.text

        r_ver = client.post("/v1/backup/verify")
        assert r_ver.status_code == 200
        assert r_ver.json()["ok"] is True
        assert sentinel not in r_ver.text

        r_st = client.get("/v1/backup/status")
        assert r_st.status_code == 200
        assert r_st.json()["backed_up_audio_count"] == 3
        assert sentinel not in r_st.text
    finally:
        for c in conns:
            c.close()


def test_remote_helper_protocol_and_rsync_files_from_real_execution(tmp_path: Path):
    """Exercises the exact remote Python helper script + real rsync --files-from used in SSH mode."""
    import subprocess
    import sys

    mgr, conns, _data_dir, _base_dir, app_dir, target_dir, _audio_files = _seed_murmur_env(tmp_path)
    try:
        def run_helper_local(payload: dict) -> dict:
            proc = subprocess.run(
                [sys.executable, "-c", full_backup._REMOTE_HELPER_CODE],
                input=json.dumps(payload, ensure_ascii=False),
                capture_output=True,
                text=True,
                check=True,
            )
            return json.loads(proc.stdout.strip().splitlines()[-1])

        def rsync_local(cfg, src_root: Path, relpaths: list[str], dst_dir: str, *, timeout_s: float = 60.0):
            flist = tmp_path / f"flist_{abs(hash(tuple(relpaths)))}.txt"
            flist.write_text("\n".join(relpaths) + "\n", encoding="utf-8")
            Path(dst_dir).mkdir(parents=True, exist_ok=True)
            subprocess.run(
                [
                    "rsync",
                    "-rt",
                    "--partial",
                    "--partial-dir=.partial",
                    "--files-from",
                    str(flist),
                    str(src_root) + "/",
                    str(dst_dir) + "/",
                ],
                check=True,
                capture_output=True,
                text=True,
                timeout=timeout_s,
            )

        mgr.update_config(
            {
                "enabled": True,
                "target_type": "ssh",
                "ssh_host": "vps-test.example",
                "remote_dir": str(target_dir),
                "device_id": "mbp-ssh-proto",
                "app_data_dir": str(app_dir),
            }
        )
        # Swap ONLY the transport boundary (local subprocess instead of SSH socket) while executing
        # the exact production _REMOTE_HELPER_CODE and exact rsync --files-from flags.
        mgr._run_remote_helper = lambda cfg, payload, timeout_s=120.0: run_helper_local(payload)  # type: ignore[method-assign]
        mgr._rsync_files_ssh = rsync_local  # type: ignore[method-assign]

        probe = mgr.test_connection()
        assert probe["ok"] is True
        assert probe["disk_free_bytes"] > 0

        run_res = mgr.run_backup()
        assert run_res["ok"] is True
        assert run_res["audio"]["uploaded"] == 3
        assert run_res["snapshot"]["uploaded"] is True

        ver = mgr.verify_remote()
        assert ver["ok"] is True
        assert ver["audio"]["verified_count"] == 3
        assert ver["snapshot"]["ok"] is True
        assert ver["permission_issues"] == []
    finally:
        for c in conns:
            c.close()


def test_cli_end_to_end_configure_run_verify_restore(tmp_path: Path):
    import subprocess
    import sys

    mgr, conns, data_dir, _base_dir, app_dir, target_dir, audio_files = _seed_murmur_env(tmp_path)
    try:
        cli = Path(__file__).resolve().parent.parent / "full_backup.py"
        env = {
            **os.environ,
            "PERSONAL_INPUT_DIR": str(data_dir),
            "SETTINGS_PATH": str(data_dir / "settings.json"),
            "ADAPTIVE_LEXICON_PATH": str(data_dir / "adaptive_lexicon.sqlite"),
            "MURMUR_APP_DATA_DIR": str(app_dir),
            "DEVICE_NAME": "mbp-cli",
        }

        def run_cli(*args: str) -> dict:
            proc = subprocess.run([sys.executable, str(cli), *args], env=env, capture_output=True, text=True, check=True)
            return json.loads(proc.stdout)

        inv = run_cli("inventory")
        assert inv["ok"] is True and inv["audio"]["count"] == 3

        cfg = run_cli(
            "configure",
            "--enable",
            "--target-type", "local",
            "--local-dir", str(target_dir),
            "--device-id", "mbp-cli",
            "--app-data-dir", str(app_dir),
        )
        assert cfg["enabled"] is True

        assert run_cli("test")["ok"] is True
        assert run_cli("run")["ok"] is True
        assert run_cli("verify")["ok"] is True

        restore_out = tmp_path / "cli-restore"
        res = run_cli("restore", "--from", str(target_dir / "mbp-cli"), "--to", str(restore_out))
        assert res["ok"] is True
        assert res["audio_files_restored"] == 3
        assert (restore_out / "app-data" / "Recordings" / "rec_001.wav").read_bytes() == audio_files["rec_001.wav"]
    finally:
        for c in conns:
            c.close()


def _make_synthetic_wav_bytes(duration_s: float = 0.6, freq_hz: float = 440.0) -> bytes:
    import io
    import math
    import struct
    import wave

    sample_rate = 16000
    n_frames = int(sample_rate * duration_s)
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        samples = [int(8000 * math.sin(2.0 * math.pi * freq_hz * i / sample_rate)) for i in range(n_frames)]
        wf.writeframes(struct.pack(f"<{n_frames}h", *samples))
    return buf.getvalue()


def test_store_false_and_guest_never_persist_audio_text_or_backup(tmp_path: Path, monkeypatch):
    """Real FastAPI server test: explicit store=false (form/query/header) and guest requests leave zero trace."""
    import importlib
    import sys

    data_dir = tmp_path / "personal-input"
    backup_target = tmp_path / "backup-target"
    data_dir.mkdir(parents=True, exist_ok=True)
    monkeypatch.setenv("PERSONAL_INPUT_DIR", str(data_dir))
    monkeypatch.setenv("SETTINGS_PATH", str(data_dir / "settings.json"))
    monkeypatch.setenv("ADAPTIVE_LEXICON", "0")
    monkeypatch.setenv("ASR_PREWARM_ON_START", "0")
    monkeypatch.setenv("POLISH_API_KEY", "")

    # Load an isolated server module instance pointed at tmp_path
    sys.modules.pop("server", None)
    srv = importlib.import_module("server")
    try:
        # Enable full backup + incoming audio archiving on this isolated server
        srv.full_backup_manager.update_config(
            {
                "enabled": True,
                "target_type": "local",
                "local_dir": str(backup_target),
                "device_id": "test-ephemeral",
                "archive_incoming_audio": True,
                "app_data_dir": str(tmp_path / "nonexistent-app"),
            }
        )
        # Stub only the ASR inference step (no MLX/cloud network in CI) with a deterministic sentinel transcript
        sentinel = "PRIVATE_MEDICAL_EPHEMERAL_SENTINEL_7741"
        monkeypatch.setattr(
            srv.asr_mgr,
            "transcribe_wav",
            lambda wav_path, language=None, timestamps=True, backend=None: {
                "text": sentinel,
                "lang_used": "zh",
                "audio_ms": 600,
                "asr_ms": 12.0,
                "words": [],
                "model": "test-asr",
            },
        )

        # Wrap app with test middleware that sets auth_role from X-Test-Role header (owner by default)
        wrapper = FastAPI()

        @wrapper.middleware("http")
        async def inject_role(request: Request, call_next):
            request.state.auth_role = request.headers.get("x-test-role", "owner")
            return await call_next(request)

        wrapper.mount("/", srv.app)
        client = TestClient(wrapper)
        wav_bytes = _make_synthetic_wav_bytes()

        # 1) Owner + store=false via form field, query param, and X-Store header -> ZERO trace
        for label, url, data_fields, headers in (
            ("form", "/v1/audio/transcriptions", {"store": "false", "polish": "false"}, {}),
            ("query", "/v1/audio/transcriptions?store=false", {"polish": "false"}, {}),
            ("header", "/v1/audio/transcriptions", {"polish": "false"}, {"X-Store": "false"}),
            ("capture_form", "/v1/intent/capture", {"store": "false", "polish": "false"}, {}),
        ):
            resp = client.post(
                url,
                files={"file": (f"{label}.wav", wav_bytes, "audio/wav")},
                data=data_fields,
                headers=headers,
            )
            assert resp.status_code == 200, (label, resp.text)
            body = resp.json()
            assert body["stored"] is False, label
            assert sentinel in (body.get("text") or body.get("polished_text") or "")

        # 2) Guest request (even with store=true explicitly passed!) -> ZERO audio/text/backup trace
        g_resp = client.post(
            "/v1/audio/transcriptions",
            files={"file": ("guest.wav", wav_bytes, "audio/wav")},
            data={"store": "true", "polish": "false"},
            headers={"x-test-role": "guest"},
        )
        assert g_resp.status_code == 200
        assert g_resp.json()["stored"] is False

        # Verify ZERO audio archived, ZERO DB rows, ZERO session JSONL, ZERO murmurs, ZERO recent cache
        assert not (data_dir / "recordings").exists()
        assert list((data_dir / "sessions").glob("*.jsonl")) == []
        with sqlite3.connect(str(srv.DB_PATH)) as conn:
            assert conn.execute("SELECT COUNT(*) FROM personal_utterances").fetchone()[0] == 0
            assert conn.execute("SELECT COUNT(*) FROM murmurs").fetchone()[0] == 0
        assert not srv._RECENT_CACHE

        # Run full backup and verify ZERO audio or sentinel text ever reaches backup target
        bk_res = srv.full_backup_manager.run_backup(force_snapshot=True)
        assert bk_res["ok"] is True
        assert bk_res["audio"]["total_tracked"] == 0
        for f in (backup_target / "test-ephemeral").rglob("*"):
            if f.is_file():
                assert sentinel.encode("utf-8") not in f.read_bytes()

        # 3) Control check: normal owner request (default store=true) DOES store & archive audio
        ok_resp = client.post(
            "/v1/audio/transcriptions",
            files={"file": ("normal.wav", wav_bytes, "audio/wav")},
            data={"polish": "false"},
        )
        assert ok_resp.status_code == 200
        assert ok_resp.json()["stored"] is True
        archived_files = list((data_dir / "recordings").rglob("*.wav"))
        assert len(archived_files) == 1
        bk_res2 = srv.full_backup_manager.run_backup()
        assert bk_res2["ok"] is True
        assert bk_res2["audio"]["total_tracked"] == 1
    finally:
        srv.full_backup_manager.stop()
        sys.modules.pop("server", None)


