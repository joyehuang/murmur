"""Append-only full backup and restore for Murmur (raw audio, SQLite history, lexicon, sanitized settings).

Invariants:
- Disabled by default (`enabled: false`).
- One-way and append-only: local deletions or cleanup never delete remote audio files or past snapshots.
- Databases are always copied via SQLite's online backup API (`Connection.backup`) + `PRAGMA integrity_check`,
  never by copying live `.sqlite` / `-wal` / `-shm` files directly.
- Secrets (API keys, bearer tokens, passwords, auth headers) are stripped before writing settings backups.
- Backup directories are `0700` and backup files are `0600`.
- Logs, status payloads, manifests, and receipts never contain transcription body text.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import re
import shlex
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from typing import Any

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

SCHEMA_VERSION = 1
VALID_TARGET_TYPES = ("ssh", "local")
AUDIO_EXTENSIONS = frozenset({".wav", ".m4a", ".mp3", ".caf", ".flac", ".ogg", ".opus", ".aac", ".aiff", ".aif", ".webm"})
_SAFE_DEVICE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
_UNSAFE_HOST_RE = re.compile(r"[\s;&|`$<>'\"\x00-\x1f\x7f]")

_SECRET_KEY_TOKENS = (
    "token",
    "secret",
    "password",
    "passwd",
    "api_key",
    "apikey",
    "private_key",
    "privatekey",
    "credential",
    "authorization",
    "cookie",
    "access_key",
    "auth_key",
    "client_secret",
    "signing_key",
)
_SAFE_METADATA_KEYS = frozenset({
    "has_bearer_token",
    "has_api_key",
    "cloud_key_configured",
    "polish_key_configured",
    "token_monitor_enabled",
})
_SECRET_HEADER_NAMES = frozenset({
    "authorization",
    "proxy-authorization",
    "cookie",
    "set-cookie",
    "x-api-key",
    "x-auth-token",
    "api-key",
    "x-access-token",
})
_SECRET_VALUE_PREFIXES = ("sk-", "ghp_", "gho_", "ghu_", "ghs_", "bearer ", "basic ", "aiza", "xoxb-", "xoxp-")


def _utc_now() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc)


def _now_iso() -> str:
    return dt.datetime.now().astimezone().isoformat(timespec="seconds")


def _clean_str(val: Any) -> str:
    return str(val or "").strip()


def _parse_bool(val: Any, default: bool = False) -> bool:
    if val is None:
        return default
    if isinstance(val, bool):
        return val
    s = str(val).strip().lower()
    if s in ("1", "true", "yes", "on"):
        return True
    if s in ("0", "false", "no", "off"):
        return False
    return default


def _parse_int(val: Any, default: int, *, min_val: int, max_val: int) -> int:
    try:
        n = int(val)
    except (TypeError, ValueError):
        return default
    return max(min_val, min(max_val, n))


def normalize_device_id(raw: str | None, fallback: str = "mac") -> str:
    cand = re.sub(r"[^A-Za-z0-9._-]+", "-", _clean_str(raw)).strip(".-_")
    if not cand:
        cand = re.sub(r"[^A-Za-z0-9._-]+", "-", _clean_str(fallback)).strip(".-_")
    if not cand:
        cand = "murmur-device"
    cand = cand[:64]
    if not _SAFE_DEVICE_ID_RE.match(cand):
        cand = "d-" + re.sub(r"[^A-Za-z0-9._-]+", "-", cand)[:60]
    return cand


def validate_ssh_host(host: str) -> str:
    cleaned = _clean_str(host)
    if not cleaned:
        raise ValueError("SSH host is required")
    if cleaned.startswith("-"):
        raise ValueError("SSH host must not start with '-'")
    if _UNSAFE_HOST_RE.search(cleaned):
        raise ValueError("SSH host contains unsupported characters")
    return cleaned


def validate_remote_dir(path: str) -> str:
    cleaned = _clean_str(path)
    if not cleaned:
        raise ValueError("Remote backup directory is required")
    if any(ch in cleaned for ch in ("\n", "\r", "\x00")):
        raise ValueError("Remote backup directory contains invalid control characters")
    return cleaned


def _is_secret_key(key: str) -> bool:
    low = key.strip().lower()
    if not low:
        return False
    if low in _SAFE_METADATA_KEYS or low.startswith("has_") or low.endswith("_configured"):
        return False
    normalized = low.replace("-", "_")
    return any(tok in normalized for tok in _SECRET_KEY_TOKENS)


def _looks_like_secret_value(val: str) -> bool:
    low = val.strip().lower()
    if not low:
        return False
    return any(low.startswith(prefix) for prefix in _SECRET_VALUE_PREFIXES)


def sanitize_settings_dict(obj: Any) -> Any:
    """Recursively strips API keys, bearer tokens, passwords, and sensitive HTTP headers."""
    if isinstance(obj, dict):
        cleaned: dict[str, Any] = {}
        for raw_k, raw_v in obj.items():
            key = str(raw_k)
            if _is_secret_key(key):
                continue
            if key.strip().lower() == "headers" and isinstance(raw_v, dict):
                safe_headers: dict[str, Any] = {}
                for hk, hv in raw_v.items():
                    hks = str(hk).strip()
                    hvs = str(hv)
                    if hks.lower() in _SECRET_HEADER_NAMES or _is_secret_key(hks) or _looks_like_secret_value(hvs):
                        continue
                    safe_headers[hks] = hvs
                cleaned[key] = safe_headers
                continue
            if isinstance(raw_v, str) and _looks_like_secret_value(raw_v):
                continue
            cleaned[key] = sanitize_settings_dict(raw_v)
        return cleaned
    if isinstance(obj, list):
        return [
            sanitize_settings_dict(item)
            for item in obj
            if not (isinstance(item, str) and _looks_like_secret_value(item))
        ]
    return obj


def sha256_file(path: Path) -> tuple[str, int]:
    h = hashlib.sha256()
    total = 0
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
            total += len(chunk)
    return h.hexdigest(), total


def ensure_private_dir(path: Path) -> None:
    path.mkdir(parents=True, exist_ok=True)
    os.chmod(path, 0o700)


def write_private_json(path: Path, data: Any) -> None:
    ensure_private_dir(path.parent)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}.{threading.get_ident()}")
    payload = json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(payload)
            f.flush()
            os.fsync(f.fileno())
    except Exception:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def copy_file_private_atomic(src: Path, dst: Path) -> tuple[str, int]:
    ensure_private_dir(dst.parent)
    tmp = dst.with_name(f".{dst.name}.tmp.{os.getpid()}.{threading.get_ident()}")
    h = hashlib.sha256()
    total = 0
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "wb") as out_f, open(src, "rb") as in_f:
            while True:
                chunk = in_f.read(1024 * 1024)
                if not chunk:
                    break
                out_f.write(chunk)
                h.update(chunk)
                total += len(chunk)
            out_f.flush()
            os.fsync(out_f.fileno())
    except Exception:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise
    os.chmod(tmp, 0o600)
    os.replace(tmp, dst)
    return h.hexdigest(), total


def sqlite_consistent_snapshot(src: Path, dst: Path) -> dict[str, Any]:
    """Creates a consistent standalone SQLite snapshot using the online backup API and verifies integrity."""
    ensure_private_dir(dst.parent)
    tmp = dst.with_name(f".{dst.name}.tmp.{os.getpid()}.{threading.get_ident()}")
    if tmp.exists():
        tmp.unlink()
    src_conn: sqlite3.Connection | None = None
    dst_conn: sqlite3.Connection | None = None
    try:
        try:
            src_conn = sqlite3.connect(str(src), timeout=30.0)
        except sqlite3.OperationalError:
            src_conn = sqlite3.connect(f"file:{src}?mode=ro", uri=True, timeout=30.0)
        dst_conn = sqlite3.connect(str(tmp), timeout=30.0)
        src_conn.backup(dst_conn, pages=256, sleep=0.02)
        dst_conn.commit()
        # Switch snapshot to rollback journal mode so read-only verification never creates -wal/-shm sidecars.
        dst_conn.execute("PRAGMA journal_mode=DELETE")
        dst_conn.commit()
        check = dst_conn.execute("PRAGMA integrity_check").fetchone()
        if not check or str(check[0]).lower() != "ok":
            raise RuntimeError(f"SQLite integrity check failed for {src.name}: {check!r}")
        rows = _sqlite_table_row_counts(dst_conn)
    except Exception:
        if dst_conn is not None:
            dst_conn.close()
            dst_conn = None
        if src_conn is not None:
            src_conn.close()
            src_conn = None
        try:
            tmp.unlink()
        except OSError:
            pass
        raise
    finally:
        if dst_conn is not None:
            dst_conn.close()
        if src_conn is not None:
            src_conn.close()

    os.chmod(tmp, 0o600)
    os.replace(tmp, dst)
    digest, size = sha256_file(dst)
    return {"sha256": digest, "size": size, "integrity": "ok", "tables": rows}


def _sqlite_table_row_counts(conn: sqlite3.Connection) -> dict[str, int]:
    counts: dict[str, int] = {}
    tracked = (
        "personal_utterances",
        "murmurs",
        "deepseek_usage_events",
        "model_usage_events",
        "agent_asks",
        "entries",
        "events",
        "ZTRANSCRIPTION",
        "ZVOCABULARYWORD",
        "ZWORDREPLACEMENT",
        "ZSESSIONMETRIC",
        "ZRECORDINGOUTCOME",
    )
    existing = {
        str(r[0])
        for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
    }
    for tbl in tracked:
        if tbl in existing:
            try:
                counts[tbl] = int(conn.execute(f'SELECT COUNT(*) FROM "{tbl}"').fetchone()[0])
            except Exception:
                pass
    return counts


def _sqlite_integrity_check_file(path: Path) -> bool:
    conn = sqlite3.connect(f"file:{path}?mode=ro&immutable=1", uri=True, timeout=10.0)
    try:
        row = conn.execute("PRAGMA integrity_check").fetchone()
        return bool(row and str(row[0]).lower() == "ok")
    finally:
        conn.close()


def detect_default_app_data_dir(env: dict[str, str] | None = None) -> Path | None:
    environ = os.environ if env is None else env
    explicit = _clean_str(environ.get("MURMUR_APP_DATA_DIR"))
    if explicit:
        return Path(explicit).expanduser()
    dict_db = _clean_str(environ.get("MURMUR_DICT_DB"))
    if dict_db:
        p = Path(dict_db).expanduser()
        if p.parent.exists():
            return p.parent
    app_support = Path.home() / "Library" / "Application Support"
    for folder in ("dev.joyehuang.murmur", "Murmur"):
        cand = app_support / folder
        if cand.exists():
            return cand
    return None


def resolve_ssh_key(explicit_key: str = "", *, env: dict[str, str] | None = None) -> Path | None:
    environ = os.environ if env is None else env
    for raw in (
        explicit_key.strip(),
        _clean_str(environ.get("MURMUR_BACKUP_SSH_KEY")),
        _clean_str(environ.get("HANDOFF_SSH_KEY")),
        _clean_str(environ.get("JOJO_SSH_KEY")),
    ):
        if raw:
            p = Path(raw).expanduser()
            if p.is_file():
                return p
    default_key = Path.home() / ".ssh" / "id_ed25519"
    if default_key.is_file():
        return default_key
    return None


def read_macos_cleanup_settings(bundle_id: str = "dev.joyehuang.murmur") -> dict[str, Any]:
    if sys.platform != "darwin":
        return {"supported": False, "source": "non_macos"}
    keys = (
        ("is_audio_cleanup_enabled", "IsAudioCleanupEnabled", "bool"),
        ("audio_retention_days", "AudioRetentionPeriod", "int"),
        ("is_transcription_cleanup_enabled", "IsTranscriptionCleanupEnabled", "bool"),
        ("transcription_retention_minutes", "TranscriptionRetentionMinutes", "int"),
    )
    out: dict[str, Any] = {"supported": True, "bundle_id": bundle_id, "source": "defaults"}
    for field, defaults_key, kind in keys:
        try:
            proc = subprocess.run(
                ["defaults", "read", bundle_id, defaults_key],
                capture_output=True,
                text=True,
                timeout=3,
                check=False,
            )
            if proc.returncode != 0:
                out[field] = False if kind == "bool" else None
            else:
                val = proc.stdout.strip()
                if kind == "bool":
                    out[field] = _parse_bool(val, default=False)
                else:
                    try:
                        out[field] = int(val)
                    except ValueError:
                        out[field] = None
        except Exception:
            out[field] = None
    return out


# Inline Python helper executed over SSH with JSON request on stdin (no shell interpolation of user paths).
_REMOTE_HELPER_CODE = r"""
import hashlib, json, os, shutil, sqlite3, sys, uuid
from pathlib import Path

req = json.loads(sys.stdin.read())
op = req["op"]

def ensure_dir(p: Path):
    p.mkdir(parents=True, exist_ok=True)
    os.chmod(p, 0o700)

def sha256_path(p: Path):
    h = hashlib.sha256()
    n = 0
    with open(p, "rb") as f:
        while True:
            c = f.read(1024 * 1024)
            if not c:
                break
            h.update(c)
            n += len(c)
    return h.hexdigest(), n

def enforce_tree_perms(root: Path):
    if root.exists():
        os.chmod(root, 0o700)
    for cur, dirs, files in os.walk(root):
        os.chmod(cur, 0o700)
        for d in dirs:
            os.chmod(os.path.join(cur, d), 0o700)
        for fn in files:
            os.chmod(os.path.join(cur, fn), 0o600)

def write_json_atomic(path: Path, data):
    ensure_dir(path.parent)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True) + "\n")
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)

def sqlite_ok(path: Path) -> bool:
    conn = sqlite3.connect(f"file:{path}?mode=ro&immutable=1", uri=True, timeout=10.0)
    try:
        row = conn.execute("PRAGMA integrity_check").fetchone()
        return bool(row and str(row[0]).lower() == "ok")
    finally:
        conn.close()

os.umask(0o077)

if op == "probe":
    remote_root = Path(os.path.expanduser(req["remote_dir"])).resolve()
    device_dir = remote_root / req["device_id"]
    for sub in ("", "audio", "audio/app", "audio/server", "snapshots", "jsonl", "jsonl/sessions"):
        ensure_dir(device_dir / sub if sub else device_dir)
    ensure_dir(remote_root)
    probe = device_dir / f".write-probe-{os.getpid()}-{uuid.uuid4().hex[:8]}"
    fd = os.open(str(probe), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.close(fd)
    probe.unlink()
    usage = shutil.disk_usage(remote_root)
    audio_manifest_path = device_dir / "audio-manifest.json"
    audio_count = 0
    if audio_manifest_path.is_file():
        try:
            am = json.loads(audio_manifest_path.read_text(encoding="utf-8"))
            audio_count = len(am.get("files") or {})
        except Exception:
            pass
    snaps = sorted(
        d.name for d in (device_dir / "snapshots").iterdir()
        if d.is_dir() and not d.name.startswith(".")
    )
    print(json.dumps({
        "ok": True,
        "resolved_remote_dir": str(remote_root),
        "device_dir": str(device_dir),
        "disk_total_bytes": usage.total,
        "disk_used_bytes": usage.used,
        "disk_free_bytes": usage.free,
        "existing_audio_count": audio_count,
        "snapshot_count": len(snaps),
        "latest_snapshot_id": snaps[-1] if snaps else None,
    }))

elif op == "prepare_jsonl_append":
    device_dir = Path(req["device_dir"])
    ts_tag = req["ts_tag"]
    preserved = []
    for item in req["files"]:
        p = device_dir / item["relpath"]
        if p.is_file():
            r_size = p.stat().st_size
            if r_size > int(item["size"]):
                arch = p.with_name(f"{p.stem}.preserved-{ts_tag}{p.suffix}")
                if not arch.exists():
                    shutil.copy2(p, arch)
                    os.chmod(arch, 0o600)
                    preserved.append(str(arch.relative_to(device_dir)))
    print(json.dumps({"ok": True, "preserved": preserved}))

elif op == "verify_batch":
    base_dir = Path(req["base_dir"])
    sqlite_set = set(req.get("sqlite_relpaths") or [])
    verified = 0
    missing = []
    mismatches = []
    sqlite_failed = []
    for item in req["files"]:
        rel = item["relpath"]
        p = base_dir / rel
        if not p.is_file():
            missing.append(rel)
            continue
        cur = p.parent
        while True:
            if cur.exists():
                os.chmod(cur, 0o700)
            if cur == base_dir or cur == cur.parent:
                break
            cur = cur.parent
        os.chmod(p, 0o600)
        digest, size = sha256_path(p)
        if digest != item["sha256"] or size != int(item["size"]):
            mismatches.append({"relpath": rel, "expected_size": item["size"], "actual_size": size})
            continue
        if rel in sqlite_set and not sqlite_ok(p):
            sqlite_failed.append(rel)
            continue
        verified += 1
    ok = (not missing) and (not mismatches) and (not sqlite_failed) and (verified == len(req["files"]))
    print(json.dumps({
        "ok": ok,
        "verified_count": verified,
        "expected_count": len(req["files"]),
        "missing": missing[:20],
        "mismatches": mismatches[:20],
        "sqlite_failed": sqlite_failed[:20],
    }))

elif op == "commit_audio_manifest":
    device_dir = Path(req["device_dir"])
    manifest_path = device_dir / "audio-manifest.json"
    existing = {}
    if manifest_path.is_file():
        try:
            loaded = json.loads(manifest_path.read_text(encoding="utf-8"))
            if isinstance(loaded.get("files"), dict):
                existing = loaded["files"]
        except Exception:
            existing = {}
    for rel, meta in req["entries"].items():
        if rel not in existing:
            existing[rel] = meta
    total_bytes = sum(int(v.get("size") or 0) for v in existing.values())
    doc = {
        "schema_version": req.get("schema_version", 1),
        "device_id": req["device_id"],
        "updated_at": req["updated_at"],
        "count": len(existing),
        "total_bytes": total_bytes,
        "files": existing,
    }
    write_json_atomic(manifest_path, doc)
    print(json.dumps({"ok": True, "count": len(existing), "total_bytes": total_bytes}))

elif op == "commit_snapshot":
    device_dir = Path(req["device_dir"])
    snap_id = req["snapshot_id"]
    staging = device_dir / "snapshots" / f".staging-{snap_id}"
    final_dir = device_dir / "snapshots" / snap_id
    manifest_path = staging / "manifest.json"
    if not manifest_path.is_file():
        print(json.dumps({"ok": False, "error": "manifest.json missing in staging"}))
        sys.exit(0)
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    files_map = manifest.get("files") or {}
    sqlite_set = set(manifest.get("sqlite_files") or [])
    enforce_tree_perms(staging)
    missing, mismatches, sqlite_failed = [], [], []
    verified = 0
    for rel, meta in files_map.items():
        p = staging / rel
        if not p.is_file():
            missing.append(rel)
            continue
        digest, size = sha256_path(p)
        if digest != meta["sha256"] or size != int(meta["size"]):
            mismatches.append(rel)
            continue
        if rel in sqlite_set and not sqlite_ok(p):
            sqlite_failed.append(rel)
            continue
        verified += 1
    if missing or mismatches or sqlite_failed or verified != len(files_map):
        print(json.dumps({
            "ok": False,
            "error": "snapshot verification failed",
            "verified_count": verified,
            "expected_count": len(files_map),
            "missing": missing[:20],
            "mismatches": mismatches[:20],
            "sqlite_failed": sqlite_failed[:20],
        }))
        sys.exit(0)
    if final_dir.exists():
        shutil.rmtree(staging)
    else:
        os.replace(staging, final_dir)
    enforce_tree_perms(final_dir)
    latest_doc = {
        "schema_version": manifest.get("schema_version", 1),
        "device_id": req["device_id"],
        "snapshot_id": snap_id,
        "snapshot_digest": manifest.get("snapshot_digest"),
        "created_at": manifest.get("created_at"),
        "file_count": len(files_map),
        "total_bytes": manifest.get("total_bytes"),
    }
    write_json_atomic(device_dir / "latest.json", latest_doc)
    write_json_atomic(device_dir / "state.json", req.get("state") or latest_doc)
    print(json.dumps({"ok": True, "snapshot_id": snap_id, "verified_count": verified}))

elif op == "verify_all":
    remote_root = Path(os.path.expanduser(req["remote_dir"])).resolve()
    device_dir = remote_root / req["device_id"]
    if not device_dir.is_dir():
        print(json.dumps({"ok": False, "error": f"backup directory missing: {device_dir}"}))
        sys.exit(0)
    perm_issues = []
    if (remote_root.stat().st_mode & 0o077) != 0:
        perm_issues.append(f"root:{oct(remote_root.stat().st_mode & 0o777)}")
    if (device_dir.stat().st_mode & 0o077) != 0:
        perm_issues.append(f"device:{oct(device_dir.stat().st_mode & 0o777)}")

    # Verify latest snapshot
    latest_path = device_dir / "latest.json"
    snap_res = {"present": False, "ok": True, "verified_count": 0, "expected_count": 0}
    if latest_path.is_file():
        latest = json.loads(latest_path.read_text(encoding="utf-8"))
        snap_id = latest.get("snapshot_id")
        snap_dir = device_dir / "snapshots" / snap_id if snap_id else None
        if snap_dir and (snap_dir / "manifest.json").is_file():
            manifest = json.loads((snap_dir / "manifest.json").read_text(encoding="utf-8"))
            files_map = manifest.get("files") or {}
            sqlite_set = set(manifest.get("sqlite_files") or [])
            missing, mismatches, sqlite_failed = [], [], []
            verified = 0
            for rel, meta in files_map.items():
                p = snap_dir / rel
                if not p.is_file():
                    missing.append(rel)
                    continue
                if (p.stat().st_mode & 0o077) != 0:
                    perm_issues.append(f"{rel}:{oct(p.stat().st_mode & 0o777)}")
                digest, size = sha256_path(p)
                if digest != meta["sha256"] or size != int(meta["size"]):
                    mismatches.append(rel)
                    continue
                if rel in sqlite_set and not sqlite_ok(p):
                    sqlite_failed.append(rel)
                    continue
                verified += 1
            snap_res = {
                "present": True,
                "snapshot_id": snap_id,
                "ok": (not missing and not mismatches and not sqlite_failed and verified == len(files_map)),
                "verified_count": verified,
                "expected_count": len(files_map),
                "missing": missing[:20],
                "mismatches": mismatches[:20],
                "sqlite_failed": sqlite_failed[:20],
            }
        else:
            snap_res = {"present": False, "ok": False, "error": "latest snapshot dir missing"}

    # Verify audio manifest
    am_path = device_dir / "audio-manifest.json"
    audio_res = {"present": False, "ok": True, "verified_count": 0, "expected_count": 0, "total_bytes": 0}
    if am_path.is_file():
        am = json.loads(am_path.read_text(encoding="utf-8"))
        files_map = am.get("files") or {}
        missing, mismatches = [], []
        verified = 0
        total_bytes = 0
        for rel, meta in files_map.items():
            p = device_dir / rel
            if not p.is_file():
                missing.append(rel)
                continue
            if (p.stat().st_mode & 0o077) != 0:
                perm_issues.append(f"{rel}:{oct(p.stat().st_mode & 0o777)}")
            digest, size = sha256_path(p)
            if digest != meta["sha256"] or size != int(meta["size"]):
                mismatches.append(rel)
                continue
            verified += 1
            total_bytes += size
        audio_res = {
            "present": True,
            "ok": (not missing and not mismatches and verified == len(files_map)),
            "verified_count": verified,
            "expected_count": len(files_map),
            "total_bytes": total_bytes,
            "missing": missing[:20],
            "mismatches": mismatches[:20],
        }

    overall_ok = snap_res["ok"] and audio_res["ok"] and not perm_issues
    print(json.dumps({
        "ok": overall_ok,
        "device_dir": str(device_dir),
        "snapshot": snap_res,
        "audio": audio_res,
        "permission_issues": perm_issues[:20],
    }))
else:
    print(json.dumps({"ok": False, "error": f"unknown op: {op}"}))
"""


class FullBackupManager:
    """Manages full, incremental, resumable, append-only backups to SSH or local directory."""

    def __init__(
        self,
        *,
        data_dir: Path,
        base_dir: Path,
        settings_path: Path,
        db_path: Path,
        adaptive_lexicon_path: Path | None = None,
        device_name: str = "mac",
        settings_lock: threading.Lock | None = None,
        env: dict[str, str] | None = None,
        batch_max_files: int = 25,
        batch_max_bytes: int = 32 * 1024 * 1024,
    ) -> None:
        self.data_dir = Path(data_dir)
        self.base_dir = Path(base_dir)
        self.settings_path = Path(settings_path)
        self.db_path = Path(db_path)
        self.adaptive_lexicon_path = Path(adaptive_lexicon_path) if adaptive_lexicon_path else (self.data_dir / "adaptive_lexicon.sqlite")
        self.device_name = device_name
        self._settings_lock = settings_lock or threading.Lock()
        self._env = os.environ if env is None else env
        self.state_path = self.data_dir / "backup-state.json"
        self.recordings_dir = self.data_dir / "recordings"
        self.batch_max_files = max(1, int(batch_max_files))
        self.batch_max_bytes = max(1024, int(batch_max_bytes))

        self._run_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._stop_evt = threading.Event()
        self._wake_evt = threading.Event()
        self._debounce_lock = threading.Lock()
        self._pending_change_at: float | None = None
        self._running = False
        self._rerun_requested = False
        self._started = False
        self._thread: threading.Thread | None = None
        self._last_periodic_attempt: float = 0.0
        self._debounce_sec = 20.0

    # --- Settings ---

    def _read_settings_locked(self) -> dict[str, Any]:
        if not self.settings_path.exists():
            return {}
        try:
            data = json.loads(self.settings_path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}

    def _write_settings_locked(self, data: dict[str, Any]) -> None:
        self.settings_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.settings_path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp, self.settings_path)

    def raw_config(self) -> dict[str, Any]:
        with self._settings_lock:
            data = self._read_settings_locked()
        stored = data.get("full_backup")
        stored = stored if isinstance(stored, dict) else {}

        env = self._env
        enabled = (
            _parse_bool(stored.get("enabled"), default=False)
            if "enabled" in stored
            else _parse_bool(env.get("MURMUR_BACKUP_ENABLED"), default=False)
        )
        target_type = _clean_str(stored.get("target_type") if "target_type" in stored else env.get("MURMUR_BACKUP_TARGET_TYPE")).lower() or "ssh"
        if target_type not in VALID_TARGET_TYPES:
            target_type = "ssh"

        ssh_host = _clean_str(stored.get("ssh_host") if "ssh_host" in stored else env.get("MURMUR_BACKUP_SSH_HOST"))
        ssh_key = _clean_str(stored.get("ssh_key") if "ssh_key" in stored else env.get("MURMUR_BACKUP_SSH_KEY"))
        ssh_port_raw = stored.get("ssh_port") if "ssh_port" in stored else env.get("MURMUR_BACKUP_SSH_PORT")
        ssh_port: int | None = None
        if ssh_port_raw is not None and str(ssh_port_raw).strip() != "":
            ssh_port = _parse_int(ssh_port_raw, 22, min_val=1, max_val=65535)

        remote_dir = _clean_str(
            stored.get("remote_dir") if "remote_dir" in stored else env.get("MURMUR_BACKUP_REMOTE_DIR")
        ) or "~/murmur-backups"
        local_dir = _clean_str(
            stored.get("local_dir") if "local_dir" in stored else env.get("MURMUR_BACKUP_LOCAL_DIR")
        )

        default_dev = normalize_device_id(self.device_name or socket.gethostname())
        device_id = normalize_device_id(
            stored.get("device_id") if "device_id" in stored else env.get("MURMUR_BACKUP_DEVICE_ID"),
            fallback=default_dev,
        )
        interval_minutes = _parse_int(
            stored.get("interval_minutes") if "interval_minutes" in stored else env.get("MURMUR_BACKUP_INTERVAL_MINUTES"),
            15,
            min_val=5,
            max_val=1440,
        )
        include_audio = _parse_bool(stored.get("include_audio"), default=True)
        include_history = _parse_bool(stored.get("include_history"), default=True)
        include_lexicon_and_settings = _parse_bool(stored.get("include_lexicon_and_settings"), default=True)
        archive_incoming_audio = (
            _parse_bool(stored.get("archive_incoming_audio"), default=False)
            if "archive_incoming_audio" in stored
            else _parse_bool(env.get("MURMUR_BACKUP_ARCHIVE_INCOMING_AUDIO"), default=False)
        )
        app_data_dir = _clean_str(stored.get("app_data_dir") if "app_data_dir" in stored else env.get("MURMUR_APP_DATA_DIR"))

        return {
            "enabled": enabled,
            "target_type": target_type,
            "ssh_host": ssh_host,
            "ssh_key": ssh_key,
            "ssh_port": ssh_port,
            "remote_dir": remote_dir,
            "local_dir": local_dir,
            "device_id": device_id,
            "interval_minutes": interval_minutes,
            "include_audio": include_audio,
            "include_history": include_history,
            "include_lexicon_and_settings": include_lexicon_and_settings,
            "archive_incoming_audio": archive_incoming_audio,
            "app_data_dir": app_data_dir,
            "updated_at": stored.get("updated_at"),
        }

    def public_config(self) -> dict[str, Any]:
        cfg = self.raw_config()
        resolved_app_dir = self._resolve_app_data_dir(cfg)
        resolved_key = resolve_ssh_key(cfg["ssh_key"], env=self._env)
        return {
            "ok": True,
            **cfg,
            "resolved_app_data_dir": str(resolved_app_dir) if resolved_app_dir else "",
            "resolved_ssh_key": str(resolved_key) if resolved_key else "",
        }

    def update_config(self, patch: dict[str, Any]) -> dict[str, Any]:
        if not isinstance(patch, dict):
            raise ValueError("JSON object expected")
        cur = self.raw_config()
        was_enabled = cur["enabled"]

        if "enabled" in patch:
            cur["enabled"] = _parse_bool(patch.get("enabled"), default=False)
        if "target_type" in patch:
            tt = _clean_str(patch.get("target_type")).lower()
            if tt not in VALID_TARGET_TYPES:
                raise ValueError(f"target_type must be one of {VALID_TARGET_TYPES}")
            cur["target_type"] = tt
        if "ssh_host" in patch:
            raw_host = _clean_str(patch.get("ssh_host"))
            cur["ssh_host"] = validate_ssh_host(raw_host) if raw_host else ""
        if "ssh_key" in patch:
            cur["ssh_key"] = _clean_str(patch.get("ssh_key"))
        if "ssh_port" in patch:
            val = patch.get("ssh_port")
            cur["ssh_port"] = None if (val is None or str(val).strip() == "") else _parse_int(val, 22, min_val=1, max_val=65535)
        if "remote_dir" in patch:
            raw_rd = _clean_str(patch.get("remote_dir"))
            cur["remote_dir"] = validate_remote_dir(raw_rd) if raw_rd else "~/murmur-backups"
        if "local_dir" in patch:
            cur["local_dir"] = _clean_str(patch.get("local_dir"))
        if "device_id" in patch:
            raw_dev = _clean_str(patch.get("device_id"))
            cur["device_id"] = normalize_device_id(raw_dev, fallback=self.device_name or socket.gethostname())
        if "interval_minutes" in patch:
            cur["interval_minutes"] = _parse_int(patch.get("interval_minutes"), 15, min_val=5, max_val=1440)
        if "include_audio" in patch:
            cur["include_audio"] = _parse_bool(patch.get("include_audio"), default=True)
        if "include_history" in patch:
            cur["include_history"] = _parse_bool(patch.get("include_history"), default=True)
        if "include_lexicon_and_settings" in patch:
            cur["include_lexicon_and_settings"] = _parse_bool(patch.get("include_lexicon_and_settings"), default=True)
        if "archive_incoming_audio" in patch:
            cur["archive_incoming_audio"] = _parse_bool(patch.get("archive_incoming_audio"), default=False)
        if "app_data_dir" in patch:
            cur["app_data_dir"] = _clean_str(patch.get("app_data_dir"))

        if cur["enabled"]:
            self._validate_target_config(cur)

        cur["updated_at"] = _now_iso()
        with self._settings_lock:
            data = self._read_settings_locked()
            data["full_backup"] = cur
            self._write_settings_locked(data)

        if cur["enabled"] and self._started:
            self._wake_evt.set()
        return self.public_config()

    def _validate_target_config(self, cfg: dict[str, Any]) -> None:
        if cfg["target_type"] == "ssh":
            validate_ssh_host(cfg["ssh_host"])
            validate_remote_dir(cfg["remote_dir"])
        else:
            if not _clean_str(cfg["local_dir"]):
                raise ValueError("Local backup directory is required when target_type is 'local'")

    def _resolve_app_data_dir(self, cfg: dict[str, Any] | None = None) -> Path | None:
        c = cfg or self.raw_config()
        explicit = _clean_str(c.get("app_data_dir"))
        if explicit:
            return Path(explicit).expanduser()
        return detect_default_app_data_dir(self._env)

    # --- Local State ---

    def _load_state(self) -> dict[str, Any]:
        with self._state_lock:
            if not self.state_path.is_file():
                return {
                    "schema_version": SCHEMA_VERSION,
                    "initial_backfill_completed": False,
                    "backed_up_audio": {},
                    "backed_up_sessions": {},
                    "last_snapshot_id": None,
                    "last_snapshot_digest": None,
                    "last_verified_at": None,
                    "last_run": None,
                    "last_error": None,
                }
            try:
                loaded = json.loads(self.state_path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    loaded.setdefault("backed_up_audio", {})
                    loaded.setdefault("backed_up_sessions", {})
                    loaded.setdefault("initial_backfill_completed", False)
                    return loaded
            except Exception:
                pass
            return {
                "schema_version": SCHEMA_VERSION,
                "initial_backfill_completed": False,
                "backed_up_audio": {},
                "backed_up_sessions": {},
                "last_snapshot_id": None,
                "last_snapshot_digest": None,
                "last_verified_at": None,
                "last_run": None,
                "last_error": None,
            }

    def _save_state(self, state: dict[str, Any]) -> None:
        with self._state_lock:
            write_private_json(self.state_path, state)

    # --- Incoming Audio Archiving (opt-in, off by default) ---

    def archive_incoming_audio(self, src_path: str | Path, *, utt_id: str, suffix: str = ".wav") -> Path | None:
        cfg = self.raw_config()
        if not cfg["archive_incoming_audio"]:
            return None
        src = Path(src_path)
        if not src.is_file():
            return None
        clean_suffix = suffix.lower() if suffix and suffix.startswith(".") and len(suffix) <= 10 else ".wav"
        if not re.match(r"^\.[a-z0-9]+$", clean_suffix):
            clean_suffix = ".wav"
        day = dt.datetime.now().strftime("%Y-%m-%d")
        safe_id = re.sub(r"[^A-Za-z0-9._-]+", "_", utt_id)[:80] or f"rec_{int(time.time())}"
        dst = self.recordings_dir / day / f"{safe_id}{clean_suffix}"
        ensure_private_dir(self.recordings_dir)
        copy_file_private_atomic(src, dst)
        self.notify_change()
        return dst

    # --- Inventory ---

    def _enumerate_audio_files(self, cfg: dict[str, Any]) -> list[dict[str, Any]]:
        items: list[dict[str, Any]] = []
        app_dir = self._resolve_app_data_dir(cfg)
        roots: list[tuple[str, Path]] = []
        if app_dir is not None:
            rec = app_dir / "Recordings"
            if rec.is_dir():
                roots.append(("app", rec))
        if self.recordings_dir.is_dir():
            roots.append(("server", self.recordings_dir))
        failed_dir = self.data_dir / "failed-audio"
        if failed_dir.is_dir():
            roots.append(("failed", failed_dir))

        for scope, root in roots:
            for cur, _dirs, files in os.walk(root):
                cur_path = Path(cur)
                for fn in files:
                    if fn.startswith("."):
                        continue
                    p = cur_path / fn
                    if not p.is_file():
                        continue
                    if p.suffix.lower() not in AUDIO_EXTENSIONS:
                        continue
                    try:
                        st = p.stat()
                    except OSError:
                        continue
                    rel_sub = p.relative_to(root).as_posix()
                    relpath = f"audio/{scope}/{rel_sub}"
                    items.append({
                        "scope": scope,
                        "src": p,
                        "relpath": relpath,
                        "size": int(st.st_size),
                        "mtime_ns": int(st.st_mtime_ns),
                        "mtime": float(st.st_mtime),
                    })
        items.sort(key=lambda x: (x["mtime"], x["relpath"]))
        return items

    def collect_inventory(self) -> dict[str, Any]:
        cfg = self.raw_config()
        audio_items = self._enumerate_audio_files(cfg)
        by_scope: dict[str, dict[str, Any]] = {}
        earliest_ts: float | None = None
        latest_ts: float | None = None
        total_audio_bytes = 0
        for it in audio_items:
            total_audio_bytes += it["size"]
            mt = it["mtime"]
            earliest_ts = mt if earliest_ts is None else min(earliest_ts, mt)
            latest_ts = mt if latest_ts is None else max(latest_ts, mt)
            sc = by_scope.setdefault(it["scope"], {"count": 0, "bytes": 0})
            sc["count"] += 1
            sc["bytes"] += it["size"]

        dbs = []
        for name, p in self._candidate_databases(cfg):
            entry: dict[str, Any] = {"name": name, "path": str(p), "exists": p.is_file(), "size_bytes": 0, "tables": {}}
            if p.is_file():
                try:
                    entry["size_bytes"] = int(p.stat().st_size)
                    conn = sqlite3.connect(f"file:{p}?mode=ro", uri=True, timeout=2.0)
                    try:
                        entry["tables"] = _sqlite_table_row_counts(conn)
                    finally:
                        conn.close()
                except Exception:
                    pass
            dbs.append(entry)

        app_dir = self._resolve_app_data_dir(cfg)
        bundle_id = app_dir.name if (app_dir and "." in app_dir.name) else "dev.joyehuang.murmur"
        cleanup = read_macos_cleanup_settings(bundle_id)

        return {
            "ok": True,
            "device_id": cfg["device_id"],
            "app_data_dir": str(app_dir) if app_dir else "",
            "data_dir": str(self.data_dir),
            "audio": {
                "count": len(audio_items),
                "total_bytes": total_audio_bytes,
                "earliest_at": dt.datetime.fromtimestamp(earliest_ts).astimezone().isoformat(timespec="seconds") if earliest_ts else None,
                "latest_at": dt.datetime.fromtimestamp(latest_ts).astimezone().isoformat(timespec="seconds") if latest_ts else None,
                "by_scope": by_scope,
            },
            "databases": dbs,
            "cleanup_settings": cleanup,
        }

    def _candidate_databases(self, cfg: dict[str, Any]) -> list[tuple[str, Path]]:
        dbs: list[tuple[str, Path]] = []
        if cfg["include_history"]:
            dbs.append(("personal-input.sqlite", self.db_path))
        if cfg["include_lexicon_and_settings"]:
            dbs.append(("adaptive_lexicon.sqlite", self.adaptive_lexicon_path))
        app_dir = self._resolve_app_data_dir(cfg)
        if app_dir is not None and app_dir.is_dir():
            if cfg["include_history"]:
                dbs.append(("app-default.store", app_dir / "default.store"))
                dbs.append(("app-stats.store", app_dir / "stats.store"))
            if cfg["include_lexicon_and_settings"]:
                dbs.append(("app-dictionary.store", app_dir / "dictionary.store"))
        return dbs

    # --- SSH Transport ---

    def _ssh_base_args(self, cfg: dict[str, Any]) -> list[str]:
        args = [
            "ssh",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "StrictHostKeyChecking=accept-new",
        ]
        key = resolve_ssh_key(cfg.get("ssh_key", ""), env=self._env)
        if key is not None:
            args.extend(["-i", str(key)])
        if cfg.get("ssh_port"):
            args.extend(["-p", str(cfg["ssh_port"])])
        cm_dir = Path.home() / ".ssh" / "cm"
        try:
            cm_dir.mkdir(parents=True, exist_ok=True)
            os.chmod(cm_dir, 0o700)
            args.extend([
                "-o", "ControlMaster=auto",
                "-o", "ControlPersist=60",
                "-o", f"ControlPath={cm_dir / 'murmur-bk-%C'}",
            ])
        except OSError:
            pass
        return args

    def _run_remote_helper(self, cfg: dict[str, Any], payload: dict[str, Any], *, timeout_s: float = 120.0) -> dict[str, Any]:
        host = validate_ssh_host(cfg["ssh_host"])
        cmd = [*self._ssh_base_args(cfg), host, "python3 -c " + shlex.quote(_REMOTE_HELPER_CODE)]
        proc = subprocess.run(
            cmd,
            input=json.dumps(payload, ensure_ascii=False),
            capture_output=True,
            text=True,
            timeout=timeout_s,
            check=False,
        )
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            raise RuntimeError(f"SSH remote helper failed (rc={proc.returncode}): {err[:240]}")
        out_line = (proc.stdout or "").strip().splitlines()
        if not out_line:
            raise RuntimeError("SSH remote helper returned empty output")
        try:
            return json.loads(out_line[-1])
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"Invalid JSON from remote helper: {exc}") from exc

    def _rsync_files_ssh(
        self,
        cfg: dict[str, Any],
        src_root: Path,
        relpaths: list[str],
        remote_dst_dir: str,
        *,
        timeout_s: float = 300.0,
    ) -> None:
        if not relpaths:
            return
        host = validate_ssh_host(cfg["ssh_host"])
        ssh_cmd = " ".join(shlex.quote(a) for a in self._ssh_base_args(cfg))
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as flist:
            list_path = Path(flist.name)
            for rel in relpaths:
                flist.write(rel + "\n")
        try:
            # Never pass --delete; use --partial --partial-dir=.partial for resumability.
            cmd = [
                "rsync",
                "-rt",
                "--partial",
                "--partial-dir=.partial",
                "--files-from",
                str(list_path),
                "-e",
                ssh_cmd,
                str(src_root) + "/",
                f"{host}:{remote_dst_dir}/",
            ]
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout_s, check=False)
            if proc.returncode != 0:
                err = (proc.stderr or proc.stdout or "").strip()
                raise RuntimeError(f"rsync failed (rc={proc.returncode}): {err[:240]}")
        finally:
            try:
                list_path.unlink()
            except OSError:
                pass

    # --- Local Target Operations (mirror of remote helper) ---

    def _local_probe(self, cfg: dict[str, Any]) -> dict[str, Any]:
        root = Path(cfg["local_dir"]).expanduser().resolve()
        device_dir = root / cfg["device_id"]
        for sub in ("", "audio", "audio/app", "audio/server", "snapshots", "jsonl", "jsonl/sessions"):
            ensure_private_dir(device_dir / sub if sub else device_dir)
        ensure_private_dir(root)
        probe = device_dir / f".write-probe-{os.getpid()}-{uuid.uuid4().hex[:8]}"
        fd = os.open(str(probe), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.close(fd)
        probe.unlink()
        usage = shutil.disk_usage(root)
        am_path = device_dir / "audio-manifest.json"
        audio_count = 0
        if am_path.is_file():
            try:
                audio_count = len((json.loads(am_path.read_text(encoding="utf-8")).get("files") or {}))
            except Exception:
                pass
        snaps = sorted(
            d.name for d in (device_dir / "snapshots").iterdir()
            if d.is_dir() and not d.name.startswith(".")
        )
        return {
            "ok": True,
            "resolved_remote_dir": str(root),
            "device_dir": str(device_dir),
            "disk_total_bytes": usage.total,
            "disk_used_bytes": usage.used,
            "disk_free_bytes": usage.free,
            "existing_audio_count": audio_count,
            "snapshot_count": len(snaps),
            "latest_snapshot_id": snaps[-1] if snaps else None,
        }

    def _local_verify_batch(
        self,
        base_dir: Path,
        files: list[dict[str, Any]],
        sqlite_relpaths: list[str] | None = None,
    ) -> dict[str, Any]:
        sqlite_set = set(sqlite_relpaths or [])
        verified = 0
        missing: list[str] = []
        mismatches: list[dict[str, Any]] = []
        sqlite_failed: list[str] = []
        for item in files:
            rel = item["relpath"]
            p = base_dir / rel
            if not p.is_file():
                missing.append(rel)
                continue
            os.chmod(p, 0o600)
            digest, size = sha256_file(p)
            if digest != item["sha256"] or size != int(item["size"]):
                mismatches.append({"relpath": rel, "expected_size": item["size"], "actual_size": size})
                continue
            if rel in sqlite_set and not _sqlite_integrity_check_file(p):
                sqlite_failed.append(rel)
                continue
            verified += 1
        ok = (not missing) and (not mismatches) and (not sqlite_failed) and (verified == len(files))
        return {
            "ok": ok,
            "verified_count": verified,
            "expected_count": len(files),
            "missing": missing[:20],
            "mismatches": mismatches[:20],
            "sqlite_failed": sqlite_failed[:20],
        }

    # --- Test & Verify ---

    def test_connection(self, override: dict[str, Any] | None = None) -> dict[str, Any]:
        cfg = self.raw_config()
        if override:
            for k in ("target_type", "ssh_host", "ssh_key", "ssh_port", "remote_dir", "local_dir", "device_id"):
                if k in override and override[k] is not None:
                    cfg[k] = override[k]
            cfg["device_id"] = normalize_device_id(cfg.get("device_id"), fallback=self.device_name or socket.gethostname())
        t0 = time.perf_counter()
        try:
            self._validate_target_config(cfg)
            if cfg["target_type"] == "ssh":
                probe = self._run_remote_helper(
                    cfg,
                    {"op": "probe", "remote_dir": cfg["remote_dir"], "device_id": cfg["device_id"]},
                    timeout_s=20.0,
                )
            else:
                probe = self._local_probe(cfg)
            latency_ms = round((time.perf_counter() - t0) * 1000.0, 1)
            return {"ok": bool(probe.get("ok")), "target_type": cfg["target_type"], "latency_ms": latency_ms, **probe}
        except Exception as exc:
            latency_ms = round((time.perf_counter() - t0) * 1000.0, 1)
            return {"ok": False, "target_type": cfg["target_type"], "latency_ms": latency_ms, "error": str(exc)[:240]}

    def verify_remote(self) -> dict[str, Any]:
        cfg = self.raw_config()
        self._validate_target_config(cfg)
        if cfg["target_type"] == "ssh":
            res = self._run_remote_helper(
                cfg,
                {"op": "verify_all", "remote_dir": cfg["remote_dir"], "device_id": cfg["device_id"]},
                timeout_s=300.0,
            )
        else:
            root = Path(cfg["local_dir"]).expanduser().resolve()
            res = self._verify_local_dir(root, cfg["device_id"])
        if res.get("ok"):
            state = self._load_state()
            state["last_verified_at"] = _now_iso()
            self._save_state(state)
        return res

    @staticmethod
    def _verify_local_dir(root: Path, device_id: str) -> dict[str, Any]:
        device_dir = root / device_id
        if not device_dir.is_dir():
            return {"ok": False, "error": f"backup directory missing: {device_dir}"}
        perm_issues: list[str] = []
        if (root.stat().st_mode & 0o077) != 0:
            perm_issues.append(f"root:{oct(root.stat().st_mode & 0o777)}")
        if (device_dir.stat().st_mode & 0o077) != 0:
            perm_issues.append(f"device:{oct(device_dir.stat().st_mode & 0o777)}")

        snap_res: dict[str, Any] = {"present": False, "ok": True, "verified_count": 0, "expected_count": 0}
        latest_path = device_dir / "latest.json"
        if latest_path.is_file():
            latest = json.loads(latest_path.read_text(encoding="utf-8"))
            snap_id = latest.get("snapshot_id")
            snap_dir = device_dir / "snapshots" / snap_id if snap_id else None
            if snap_dir and (snap_dir / "manifest.json").is_file():
                manifest = json.loads((snap_dir / "manifest.json").read_text(encoding="utf-8"))
                files_map = manifest.get("files") or {}
                sqlite_set = set(manifest.get("sqlite_files") or [])
                missing, mismatches, sqlite_failed = [], [], []
                verified = 0
                for rel, meta in files_map.items():
                    p = snap_dir / rel
                    if not p.is_file():
                        missing.append(rel)
                        continue
                    if (p.stat().st_mode & 0o077) != 0:
                        perm_issues.append(f"{rel}:{oct(p.stat().st_mode & 0o777)}")
                    digest, size = sha256_file(p)
                    if digest != meta["sha256"] or size != int(meta["size"]):
                        mismatches.append(rel)
                        continue
                    if rel in sqlite_set and not _sqlite_integrity_check_file(p):
                        sqlite_failed.append(rel)
                        continue
                    verified += 1
                snap_res = {
                    "present": True,
                    "snapshot_id": snap_id,
                    "ok": (not missing and not mismatches and not sqlite_failed and verified == len(files_map)),
                    "verified_count": verified,
                    "expected_count": len(files_map),
                    "missing": missing[:20],
                    "mismatches": mismatches[:20],
                    "sqlite_failed": sqlite_failed[:20],
                }
            else:
                snap_res = {"present": False, "ok": False, "error": "latest snapshot dir missing"}

        audio_res: dict[str, Any] = {"present": False, "ok": True, "verified_count": 0, "expected_count": 0, "total_bytes": 0}
        am_path = device_dir / "audio-manifest.json"
        if am_path.is_file():
            am = json.loads(am_path.read_text(encoding="utf-8"))
            files_map = am.get("files") or {}
            missing, mismatches = [], []
            verified = 0
            total_bytes = 0
            for rel, meta in files_map.items():
                p = device_dir / rel
                if not p.is_file():
                    missing.append(rel)
                    continue
                if (p.stat().st_mode & 0o077) != 0:
                    perm_issues.append(f"{rel}:{oct(p.stat().st_mode & 0o777)}")
                digest, size = sha256_file(p)
                if digest != meta["sha256"] or size != int(meta["size"]):
                    mismatches.append(rel)
                    continue
                verified += 1
                total_bytes += size
            audio_res = {
                "present": True,
                "ok": (not missing and not mismatches and verified == len(files_map)),
                "verified_count": verified,
                "expected_count": len(files_map),
                "total_bytes": total_bytes,
                "missing": missing[:20],
                "mismatches": mismatches[:20],
            }

        return {
            "ok": bool(snap_res["ok"] and audio_res["ok"] and not perm_issues),
            "device_dir": str(device_dir),
            "snapshot": snap_res,
            "audio": audio_res,
            "permission_issues": perm_issues[:20],
        }

    # --- Core Backup Run ---

    def run_backup(
        self,
        *,
        force_snapshot: bool = False,
        allow_when_disabled: bool = False,
        wait_if_running: bool = True,
    ) -> dict[str, Any]:
        cfg = self.raw_config()
        if not cfg["enabled"] and not allow_when_disabled:
            return {"ok": False, "skipped": True, "reason": "backup_disabled"}
        self._validate_target_config(cfg)

        if wait_if_running:
            self._run_lock.acquire()
        elif not self._run_lock.acquire(blocking=False):
            self._rerun_requested = True
            return {"ok": True, "already_running": True}

        t0 = time.perf_counter()
        self._running = True
        state = self._load_state()
        try:
            probe = (
                self._run_remote_helper(
                    cfg,
                    {"op": "probe", "remote_dir": cfg["remote_dir"], "device_id": cfg["device_id"]},
                    timeout_s=20.0,
                )
                if cfg["target_type"] == "ssh"
                else self._local_probe(cfg)
            )
            if not probe.get("ok"):
                raise RuntimeError(probe.get("error") or "Backup target probe failed")
            device_dir_str = str(probe["device_dir"])

            # Phase 1: Append-only resumable audio backup (batched + per-batch hash verification)
            audio_stats = self._sync_audio(cfg, state, device_dir_str)

            # Phase 2: Append-only daily session JSONL backup (never overwrites larger remote file)
            sessions_stats = self._sync_sessions_jsonl(cfg, state, device_dir_str)

            # Phase 3: Consistent snapshot of SQLite DBs + top-level JSONL + lexicon + sanitized settings
            snap_stats = self._sync_snapshot(
                cfg,
                state,
                device_dir_str,
                force_snapshot=force_snapshot or (not probe.get("latest_snapshot_id")),
            )

            now_iso = _now_iso()
            elapsed_ms = round((time.perf_counter() - t0) * 1000.0, 1)
            state["initial_backfill_completed"] = True
            state["last_verified_at"] = now_iso
            state["last_error"] = None
            summary = {
                "ok": True,
                "finished_at": now_iso,
                "elapsed_ms": elapsed_ms,
                "target_type": cfg["target_type"],
                "device_id": cfg["device_id"],
                "audio": audio_stats,
                "sessions_jsonl": sessions_stats,
                "snapshot": snap_stats,
                "disk_free_bytes": probe.get("disk_free_bytes"),
            }
            state["last_run"] = summary
            self._save_state(state)
            print(
                f"[full-backup] ok device={cfg['device_id']} audio_uploaded={audio_stats['uploaded']} "
                f"audio_total={audio_stats['total_tracked']} snap={snap_stats.get('snapshot_id')} "
                f"snap_uploaded={snap_stats['uploaded']} ms={elapsed_ms}",
                file=sys.stderr,
                flush=True,
            )
            return summary
        except Exception as exc:
            err_msg = str(exc)[:240]
            now_iso = _now_iso()
            state["last_error"] = err_msg
            state["last_run"] = {
                "ok": False,
                "finished_at": now_iso,
                "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 1),
                "target_type": cfg["target_type"],
                "device_id": cfg["device_id"],
                "error": err_msg,
            }
            self._save_state(state)
            print(f"[full-backup] failed device={cfg['device_id']}: {err_msg}", file=sys.stderr, flush=True)
            return state["last_run"]
        finally:
            self._running = False
            self._last_periodic_attempt = time.monotonic()
            rerun = self._rerun_requested
            self._rerun_requested = False
            self._run_lock.release()
            if rerun and not self._stop_evt.is_set():
                self.trigger_async()

    def _sync_audio(self, cfg: dict[str, Any], state: dict[str, Any], device_dir_str: str) -> dict[str, Any]:
        tracked: dict[str, Any] = state.setdefault("backed_up_audio", {})
        if not cfg["include_audio"]:
            return {"uploaded": 0, "skipped": 0, "total_tracked": len(tracked), "uploaded_bytes": 0}

        local_items = self._enumerate_audio_files(cfg)
        pending: list[dict[str, Any]] = []
        skipped = 0

        for it in local_items:
            rel = it["relpath"]
            prev = tracked.get(rel)
            if prev and int(prev.get("size", -1)) == it["size"] and int(prev.get("mtime_ns", -1)) == it["mtime_ns"]:
                skipped += 1
                continue
            digest, size = sha256_file(it["src"])
            if prev and prev.get("sha256") == digest and int(prev.get("size", -1)) == size:
                prev["mtime_ns"] = it["mtime_ns"]
                skipped += 1
                continue
            target_rel = rel
            if prev and prev.get("sha256") != digest:
                # Never overwrite a previously backed-up audio file with different content.
                p_rel = Path(rel)
                target_rel = f"{p_rel.parent.as_posix()}/{p_rel.stem}.v{digest[:8]}{p_rel.suffix}"
                if target_rel in tracked and tracked[target_rel].get("sha256") == digest:
                    skipped += 1
                    continue
            pending.append({
                "src": it["src"],
                "local_relpath": rel,
                "relpath": target_rel,
                "size": size,
                "sha256": digest,
                "mtime_ns": it["mtime_ns"],
            })

        if not pending:
            return {
                "uploaded": 0,
                "skipped": skipped,
                "total_tracked": len(tracked),
                "total_bytes": sum(int(v.get("size") or 0) for v in tracked.values()),
                "uploaded_bytes": 0,
            }

        uploaded = 0
        uploaded_bytes = 0
        idx = 0
        while idx < len(pending):
            batch: list[dict[str, Any]] = []
            batch_bytes = 0
            while idx < len(pending) and len(batch) < self.batch_max_files:
                cand = pending[idx]
                if batch and (batch_bytes + cand["size"]) > self.batch_max_bytes:
                    break
                batch.append(cand)
                batch_bytes += cand["size"]
                idx += 1

            self._transfer_and_verify_audio_batch(cfg, batch, device_dir_str)
            now_iso = _now_iso()
            manifest_entries: dict[str, Any] = {}
            for b in batch:
                meta = {
                    "size": b["size"],
                    "sha256": b["sha256"],
                    "mtime_ns": b["mtime_ns"],
                    "backed_up_at": now_iso,
                }
                tracked[b["relpath"]] = meta
                manifest_entries[b["relpath"]] = {
                    "size": b["size"],
                    "sha256": b["sha256"],
                    "backed_up_at": now_iso,
                }
            # Commit remote audio manifest and local state after each batch so disconnects are resumable.
            self._commit_audio_manifest(cfg, device_dir_str, manifest_entries, now_iso)
            self._save_state(state)
            uploaded += len(batch)
            uploaded_bytes += batch_bytes

        return {
            "uploaded": uploaded,
            "skipped": skipped,
            "total_tracked": len(tracked),
            "total_bytes": sum(int(v.get("size") or 0) for v in tracked.values()),
            "uploaded_bytes": uploaded_bytes,
        }

    def _transfer_and_verify_audio_batch(
        self, cfg: dict[str, Any], batch: list[dict[str, Any]], device_dir_str: str
    ) -> None:
        if cfg["target_type"] == "local":
            device_dir = Path(device_dir_str)
            for b in batch:
                dst = device_dir / b["relpath"]
                copy_file_private_atomic(b["src"], dst)
            ver = self._local_verify_batch(
                device_dir,
                [{"relpath": b["relpath"], "size": b["size"], "sha256": b["sha256"]} for b in batch],
            )
            if not ver.get("ok"):
                raise RuntimeError(f"Audio batch verification failed: {ver}")
            return

        # SSH mode: stage symlinks/hardlinks or direct temp mirror under relative paths for clean rsync --files-from.
        with tempfile.TemporaryDirectory(prefix="murmur-bk-audio-") as tmp_str:
            tmp_root = Path(tmp_str)
            os.chmod(tmp_root, 0o700)
            relpaths: list[str] = []
            for b in batch:
                rel = b["relpath"]
                link_path = tmp_root / rel
                link_path.parent.mkdir(parents=True, exist_ok=True)
                try:
                    os.link(b["src"], link_path)
                except OSError:
                    shutil.copy2(b["src"], link_path)
                relpaths.append(rel)
            self._rsync_files_ssh(cfg, tmp_root, relpaths, device_dir_str)

        ver = self._run_remote_helper(
            cfg,
            {
                "op": "verify_batch",
                "base_dir": device_dir_str,
                "files": [{"relpath": b["relpath"], "size": b["size"], "sha256": b["sha256"]} for b in batch],
            },
            timeout_s=180.0,
        )
        if not ver.get("ok"):
            raise RuntimeError(f"Remote audio batch verification failed: {ver}")

    def _commit_audio_manifest(
        self, cfg: dict[str, Any], device_dir_str: str, entries: dict[str, Any], updated_at: str
    ) -> None:
        if cfg["target_type"] == "ssh":
            res = self._run_remote_helper(
                cfg,
                {
                    "op": "commit_audio_manifest",
                    "device_dir": device_dir_str,
                    "device_id": cfg["device_id"],
                    "schema_version": SCHEMA_VERSION,
                    "updated_at": updated_at,
                    "entries": entries,
                },
                timeout_s=60.0,
            )
            if not res.get("ok"):
                raise RuntimeError(f"Failed to commit remote audio manifest: {res}")
            return

        device_dir = Path(device_dir_str)
        manifest_path = device_dir / "audio-manifest.json"
        existing: dict[str, Any] = {}
        if manifest_path.is_file():
            try:
                loaded = json.loads(manifest_path.read_text(encoding="utf-8"))
                if isinstance(loaded.get("files"), dict):
                    existing = loaded["files"]
            except Exception:
                existing = {}
        for rel, meta in entries.items():
            if rel not in existing:
                existing[rel] = meta
        doc = {
            "schema_version": SCHEMA_VERSION,
            "device_id": cfg["device_id"],
            "updated_at": updated_at,
            "count": len(existing),
            "total_bytes": sum(int(v.get("size") or 0) for v in existing.values()),
            "files": existing,
        }
        write_private_json(manifest_path, doc)

    def _sync_sessions_jsonl(self, cfg: dict[str, Any], state: dict[str, Any], device_dir_str: str) -> dict[str, Any]:
        tracked: dict[str, Any] = state.setdefault("backed_up_sessions", {})
        sessions_dir = self.data_dir / "sessions"
        if not cfg["include_history"] or not sessions_dir.is_dir():
            return {"uploaded": 0, "skipped": 0}

        pending: list[dict[str, Any]] = []
        skipped = 0
        for p in sorted(sessions_dir.glob("*.jsonl")):
            if not p.is_file():
                continue
            st = p.stat()
            rel = f"jsonl/sessions/{p.name}"
            prev = tracked.get(rel)
            if prev and int(prev.get("size", -1)) == int(st.st_size) and int(prev.get("mtime_ns", -1)) == int(st.st_mtime_ns):
                skipped += 1
                continue
            digest, size = sha256_file(p)
            if prev and prev.get("sha256") == digest and int(prev.get("size", -1)) == size:
                prev["mtime_ns"] = int(st.st_mtime_ns)
                skipped += 1
                continue
            pending.append({"src": p, "relpath": rel, "size": size, "sha256": digest, "mtime_ns": int(st.st_mtime_ns)})

        if not pending:
            return {"uploaded": 0, "skipped": skipped}

        ts_tag = _utc_now().strftime("%Y%m%dT%H%M%SZ")
        if cfg["target_type"] == "local":
            device_dir = Path(device_dir_str)
            for it in pending:
                dst = device_dir / it["relpath"]
                if dst.is_file() and dst.stat().st_size > it["size"]:
                    arch = dst.with_name(f"{dst.stem}.preserved-{ts_tag}{dst.suffix}")
                    if not arch.exists():
                        copy_file_private_atomic(dst, arch)
                copy_file_private_atomic(it["src"], dst)
            ver = self._local_verify_batch(
                device_dir,
                [{"relpath": it["relpath"], "size": it["size"], "sha256": it["sha256"]} for it in pending],
            )
            if not ver.get("ok"):
                raise RuntimeError(f"Sessions JSONL verification failed: {ver}")
        else:
            self._run_remote_helper(
                cfg,
                {
                    "op": "prepare_jsonl_append",
                    "device_dir": device_dir_str,
                    "ts_tag": ts_tag,
                    "files": [{"relpath": it["relpath"], "size": it["size"]} for it in pending],
                },
                timeout_s=60.0,
            )
            with tempfile.TemporaryDirectory(prefix="murmur-bk-sess-") as tmp_str:
                tmp_root = Path(tmp_str)
                os.chmod(tmp_root, 0o700)
                relpaths = []
                for it in pending:
                    dst = tmp_root / it["relpath"]
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(it["src"], dst)
                    relpaths.append(it["relpath"])
                self._rsync_files_ssh(cfg, tmp_root, relpaths, device_dir_str)
            ver = self._run_remote_helper(
                cfg,
                {
                    "op": "verify_batch",
                    "base_dir": device_dir_str,
                    "files": [{"relpath": it["relpath"], "size": it["size"], "sha256": it["sha256"]} for it in pending],
                },
                timeout_s=120.0,
            )
            if not ver.get("ok"):
                raise RuntimeError(f"Remote sessions JSONL verification failed: {ver}")

        for it in pending:
            tracked[it["relpath"]] = {"size": it["size"], "sha256": it["sha256"], "mtime_ns": it["mtime_ns"]}
        self._save_state(state)
        return {"uploaded": len(pending), "skipped": skipped}

    def _sync_snapshot(
        self,
        cfg: dict[str, Any],
        state: dict[str, Any],
        device_dir_str: str,
        *,
        force_snapshot: bool = False,
    ) -> dict[str, Any]:
        with tempfile.TemporaryDirectory(prefix="murmur-bk-snap-") as tmp_str:
            stage = Path(tmp_str)
            os.chmod(stage, 0o700)
            files_meta: dict[str, dict[str, Any]] = {}
            sqlite_files: list[str] = []
            db_tables: dict[str, dict[str, int]] = {}

            # 1) Consistent SQLite snapshots
            for name, src in self._candidate_databases(cfg):
                if not src.is_file():
                    continue
                rel = f"db/{name}"
                snap_info = sqlite_consistent_snapshot(src, stage / rel)
                files_meta[rel] = {"size": snap_info["size"], "sha256": snap_info["sha256"]}
                sqlite_files.append(rel)
                db_tables[name] = snap_info["tables"]

            # 2) Top-level JSONL history/audit logs
            if cfg["include_history"]:
                for fn in ("murmurs.jsonl", "gatekeeper_decisions.jsonl", "deepseek-usage.jsonl", "model-usage.jsonl"):
                    src = self.data_dir / fn
                    if src.is_file():
                        rel = f"jsonl/{fn}"
                        digest, size = copy_file_private_atomic(src, stage / rel)
                        files_meta[rel] = {"size": size, "sha256": digest}

            # 3) Lexicon & sanitized settings (NEVER API keys / tokens / secrets)
            if cfg["include_lexicon_and_settings"]:
                for fn, src in (
                    ("lexicon.json", self.base_dir / "lexicon.json"),
                    ("owner_profile.json", self.base_dir / "owner_profile.json"),
                    ("owner_lexicon_sync.json", self.data_dir / "owner_lexicon_sync.json"),
                ):
                    if src.is_file():
                        rel = f"config/{fn}"
                        digest, size = copy_file_private_atomic(src, stage / rel)
                        files_meta[rel] = {"size": size, "sha256": digest}

                if self.settings_path.is_file():
                    try:
                        raw_settings = json.loads(self.settings_path.read_text(encoding="utf-8"))
                    except Exception:
                        raw_settings = {}
                    sanitized = sanitize_settings_dict(raw_settings)
                    rel = "config/settings.sanitized.json"
                    write_private_json(stage / rel, sanitized)
                    digest, size = sha256_file(stage / rel)
                    files_meta[rel] = {"size": size, "sha256": digest}

                app_dir = self._resolve_app_data_dir(cfg)
                if app_dir is not None:
                    app_settings = app_dir / "app-settings-backup.json"
                    if app_settings.is_file():
                        try:
                            raw_app_settings = json.loads(app_settings.read_text(encoding="utf-8"))
                            sanitized_app = sanitize_settings_dict(raw_app_settings)
                            rel = "config/app-settings.sanitized.json"
                            write_private_json(stage / rel, sanitized_app)
                            digest, size = sha256_file(stage / rel)
                            files_meta[rel] = {"size": size, "sha256": digest}
                        except Exception:
                            pass

            digest_input = json.dumps(
                [(k, files_meta[k]["size"], files_meta[k]["sha256"]) for k in sorted(files_meta)],
                separators=(",", ":"),
            )
            snapshot_digest = hashlib.sha256(digest_input.encode("utf-8")).hexdigest()

            if not force_snapshot and state.get("last_snapshot_digest") == snapshot_digest and state.get("last_snapshot_id"):
                return {
                    "uploaded": False,
                    "unchanged": True,
                    "snapshot_id": state["last_snapshot_id"],
                    "snapshot_digest": snapshot_digest,
                    "file_count": len(files_meta),
                }

            snap_id = _utc_now().strftime("%Y%m%dT%H%M%SZ")
            if state.get("last_snapshot_id") == snap_id:
                snap_id = _utc_now().strftime("%Y%m%dT%H%M%S_%fZ")
            created_at = _now_iso()
            total_bytes = sum(int(v["size"]) for v in files_meta.values())
            tracked_audio = state.get("backed_up_audio") or {}
            manifest = {
                "schema_version": SCHEMA_VERSION,
                "device_id": cfg["device_id"],
                "snapshot_id": snap_id,
                "snapshot_digest": snapshot_digest,
                "created_at": created_at,
                "file_count": len(files_meta),
                "total_bytes": total_bytes,
                "sqlite_files": sqlite_files,
                "db_tables": db_tables,
                "audio_total_count": len(tracked_audio),
                "audio_total_bytes": sum(int(v.get("size") or 0) for v in tracked_audio.values()),
                "files": files_meta,
            }
            write_private_json(stage / "manifest.json", manifest)

            if cfg["target_type"] == "local":
                device_dir = Path(device_dir_str)
                staging_dst = device_dir / "snapshots" / f".staging-{snap_id}"
                final_dst = device_dir / "snapshots" / snap_id
                ensure_private_dir(staging_dst)
                for rel in [*sorted(files_meta.keys()), "manifest.json"]:
                    copy_file_private_atomic(stage / rel, staging_dst / rel)
                ver = self._local_verify_batch(
                    staging_dst,
                    [{"relpath": k, "size": v["size"], "sha256": v["sha256"]} for k, v in files_meta.items()],
                    sqlite_relpaths=sqlite_files,
                )
                if not ver.get("ok"):
                    shutil.rmtree(staging_dst, ignore_errors=True)
                    raise RuntimeError(f"Snapshot verification failed: {ver}")
                os.replace(staging_dst, final_dst)
                latest_doc = {
                    "schema_version": SCHEMA_VERSION,
                    "device_id": cfg["device_id"],
                    "snapshot_id": snap_id,
                    "snapshot_digest": snapshot_digest,
                    "created_at": created_at,
                    "file_count": len(files_meta),
                    "total_bytes": total_bytes,
                }
                write_private_json(device_dir / "latest.json", latest_doc)
                write_private_json(device_dir / "state.json", latest_doc)
            else:
                staging_remote = f"{device_dir_str}/snapshots/.staging-{snap_id}"
                self._run_remote_helper(
                    cfg,
                    {"op": "probe", "remote_dir": cfg["remote_dir"], "device_id": cfg["device_id"]},
                    timeout_s=20.0,
                )
                all_rels = [*sorted(files_meta.keys()), "manifest.json"]
                self._rsync_files_ssh(cfg, stage, all_rels, staging_remote)
                commit = self._run_remote_helper(
                    cfg,
                    {
                        "op": "commit_snapshot",
                        "device_dir": device_dir_str,
                        "device_id": cfg["device_id"],
                        "snapshot_id": snap_id,
                        "state": {
                            "device_id": cfg["device_id"],
                            "snapshot_id": snap_id,
                            "snapshot_digest": snapshot_digest,
                            "created_at": created_at,
                            "file_count": len(files_meta),
                            "total_bytes": total_bytes,
                            "audio_total_count": len(tracked_audio),
                        },
                    },
                    timeout_s=120.0,
                )
                if not commit.get("ok"):
                    raise RuntimeError(f"Remote snapshot commit failed: {commit}")

            state["last_snapshot_id"] = snap_id
            state["last_snapshot_digest"] = snapshot_digest
            self._save_state(state)
            return {
                "uploaded": True,
                "unchanged": False,
                "snapshot_id": snap_id,
                "snapshot_digest": snapshot_digest,
                "file_count": len(files_meta),
                "total_bytes": total_bytes,
                "db_tables": db_tables,
            }

    # --- Background Scheduler ---

    def start(self) -> None:
        if self._started:
            return
        self._started = True
        self._stop_evt.clear()
        self._thread = threading.Thread(target=self._scheduler_loop, name="murmur-full-backup", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop_evt.set()
        self._wake_evt.set()
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=3.0)
        self._started = False

    def notify_change(self) -> None:
        """Debounced trigger after new recording, murmur, or lexicon update."""
        if not self.raw_config()["enabled"]:
            return
        with self._debounce_lock:
            self._pending_change_at = time.monotonic() + self._debounce_sec
        self._wake_evt.set()

    def trigger_async(self, *, force_snapshot: bool = False) -> None:
        def _bg() -> None:
            try:
                self.run_backup(force_snapshot=force_snapshot)
            except Exception as exc:
                print(f"[full-backup] async error: {str(exc)[:200]}", file=sys.stderr, flush=True)

        threading.Thread(target=_bg, name="murmur-backup-now", daemon=True).start()

    def _scheduler_loop(self) -> None:
        # Initial startup grace period so ASR prewarm is unaffected.
        if self._stop_evt.wait(timeout=5.0):
            return
        while not self._stop_evt.is_set():
            cfg = self.raw_config()
            if not cfg["enabled"]:
                self._wake_evt.wait(timeout=30.0)
                self._wake_evt.clear()
                continue

            now = time.monotonic()
            interval_sec = float(cfg["interval_minutes"]) * 60.0
            state = self._load_state()
            needs_initial = not state.get("initial_backfill_completed")

            due_change = False
            with self._debounce_lock:
                if self._pending_change_at is not None and now >= self._pending_change_at:
                    self._pending_change_at = None
                    due_change = True

            due_periodic = (now - self._last_periodic_attempt) >= interval_sec
            if needs_initial or due_change or due_periodic:
                if not self._running:
                    self.run_backup(wait_if_running=False)

            # Compute next wake interval
            wait_s = 30.0
            with self._debounce_lock:
                if self._pending_change_at is not None:
                    wait_s = max(1.0, min(wait_s, self._pending_change_at - time.monotonic()))
            self._wake_evt.wait(timeout=wait_s)
            self._wake_evt.clear()

    # --- Status & Health ---

    def status(self) -> dict[str, Any]:
        cfg = self.raw_config()
        state = self._load_state()
        tracked_audio = state.get("backed_up_audio") or {}
        return {
            "ok": True,
            "enabled": cfg["enabled"],
            "running": self._running,
            "target_type": cfg["target_type"],
            "ssh_host": cfg["ssh_host"],
            "remote_dir": cfg["remote_dir"],
            "local_dir": cfg["local_dir"],
            "device_id": cfg["device_id"],
            "interval_minutes": cfg["interval_minutes"],
            "archive_incoming_audio": cfg["archive_incoming_audio"],
            "initial_backfill_completed": bool(state.get("initial_backfill_completed")),
            "backed_up_audio_count": len(tracked_audio),
            "backed_up_audio_bytes": sum(int(v.get("size") or 0) for v in tracked_audio.values()),
            "last_snapshot_id": state.get("last_snapshot_id"),
            "last_verified_at": state.get("last_verified_at"),
            "last_error": state.get("last_error"),
            "last_run": state.get("last_run"),
        }

    def health_summary(self) -> dict[str, Any]:
        st = self.status()
        return {
            "enabled": st["enabled"],
            "running": st["running"],
            "target_type": st["target_type"],
            "device_id": st["device_id"],
            "backed_up_audio_count": st["backed_up_audio_count"],
            "last_snapshot_id": st["last_snapshot_id"],
            "last_verified_at": st["last_verified_at"],
            "last_error": st["last_error"],
        }


# --- Restore Engine ---

def restore_backup(
    *,
    source_device_dir: Path,
    target_dir: Path,
    snapshot_id: str = "latest",
    include_audio: bool = True,
) -> dict[str, Any]:
    """Restores a verified snapshot + audio files from a backup device directory into a clean target directory.

    Verifies every restored file's SHA-256 and count against the backup manifests, and runs SQLite
    `PRAGMA integrity_check` on every restored database. Never prints transcription text.
    """
    src_dev = Path(source_device_dir).expanduser().resolve()
    dst_root = Path(target_dir).expanduser().resolve()
    if not src_dev.is_dir():
        raise FileNotFoundError(f"Backup device directory not found: {src_dev}")

    if snapshot_id == "latest":
        latest_path = src_dev / "latest.json"
        if not latest_path.is_file():
            raise FileNotFoundError(f"latest.json not found in {src_dev}")
        snapshot_id = str(json.loads(latest_path.read_text(encoding="utf-8"))["snapshot_id"])

    snap_dir = src_dev / "snapshots" / snapshot_id
    manifest_path = snap_dir / "manifest.json"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"Snapshot manifest not found: {manifest_path}")

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    ensure_private_dir(dst_root)
    server_data = dst_root / "server-data"
    server_config = dst_root / "server-config"
    app_data = dst_root / "app-data"
    for d in (server_data, server_config, app_data):
        ensure_private_dir(d)

    files_map: dict[str, Any] = manifest.get("files") or {}
    sqlite_set = set(manifest.get("sqlite_files") or [])
    restored_snapshot_files = 0
    restored_db_checks: dict[str, dict[str, Any]] = {}

    for rel, meta in sorted(files_map.items()):
        src_file = snap_dir / rel
        if not src_file.is_file():
            raise RuntimeError(f"Missing snapshot file during restore: {rel}")
        dst_file = _map_restore_destination(rel, server_data, server_config, app_data)
        digest, size = copy_file_private_atomic(src_file, dst_file)
        if digest != meta["sha256"] or size != int(meta["size"]):
            raise RuntimeError(f"Hash/size mismatch restoring {rel}")
        if rel in sqlite_set:
            if not _sqlite_integrity_check_file(dst_file):
                raise RuntimeError(f"Restored SQLite failed integrity_check: {rel}")
            conn = sqlite3.connect(f"file:{dst_file}?mode=ro", uri=True, timeout=10.0)
            try:
                restored_db_checks[rel] = {"integrity": "ok", "tables": _sqlite_table_row_counts(conn)}
            finally:
                conn.close()
        restored_snapshot_files += 1

    # Restore append-only sessions JSONL if present
    sessions_restored = 0
    src_sessions = src_dev / "jsonl" / "sessions"
    if src_sessions.is_dir():
        for sf in sorted(src_sessions.glob("*.jsonl")):
            if sf.is_file():
                copy_file_private_atomic(sf, server_data / "sessions" / sf.name)
                sessions_restored += 1

    # Restore audio files and verify against audio-manifest.json
    audio_restored = 0
    audio_bytes = 0
    am_path = src_dev / "audio-manifest.json"
    if include_audio and am_path.is_file():
        am = json.loads(am_path.read_text(encoding="utf-8"))
        audio_map = am.get("files") or {}
        for rel, meta in sorted(audio_map.items()):
            src_audio = src_dev / rel
            if not src_audio.is_file():
                raise RuntimeError(f"Missing audio file during restore: {rel}")
            parts = Path(rel).parts
            # rel is audio/<scope>/<subpath...>
            if len(parts) >= 3 and parts[0] == "audio":
                scope = parts[1]
                sub = Path(*parts[2:])
                if scope == "app":
                    dst_audio = app_data / "Recordings" / sub
                elif scope == "failed":
                    dst_audio = server_data / "failed-audio" / sub
                else:
                    dst_audio = server_data / "recordings" / sub
            else:
                dst_audio = dst_root / rel
            digest, size = copy_file_private_atomic(src_audio, dst_audio)
            if digest != meta["sha256"] or size != int(meta["size"]):
                raise RuntimeError(f"Audio hash/size mismatch restoring {rel}")
            audio_restored += 1
            audio_bytes += size

    return {
        "ok": True,
        "source_device_dir": str(src_dev),
        "target_dir": str(dst_root),
        "snapshot_id": snapshot_id,
        "snapshot_files_restored": restored_snapshot_files,
        "snapshot_files_expected": len(files_map),
        "sessions_jsonl_restored": sessions_restored,
        "audio_files_restored": audio_restored,
        "audio_bytes_restored": audio_bytes,
        "databases": restored_db_checks,
    }


def restore_from_ssh(
    *,
    ssh_host: str,
    remote_dir: str,
    device_id: str,
    target_dir: Path,
    snapshot_id: str = "latest",
    include_audio: bool = True,
    ssh_key: str = "",
    ssh_port: int | None = None,
) -> dict[str, Any]:
    """Pulls the requested snapshot (and optionally audio) from an SSH backup target, then restores & verifies."""
    host = validate_ssh_host(ssh_host)
    rdir = validate_remote_dir(remote_dir)
    dev_id = normalize_device_id(device_id)
    mgr = FullBackupManager(
        data_dir=Path(tempfile.gettempdir()),
        base_dir=Path(__file__).resolve().parent,
        settings_path=Path(tempfile.gettempdir()) / ".unused-settings.json",
        db_path=Path(tempfile.gettempdir()) / ".unused.sqlite",
        device_name=dev_id,
    )
    cfg = {
        "target_type": "ssh",
        "ssh_host": host,
        "ssh_key": ssh_key,
        "ssh_port": ssh_port,
        "remote_dir": rdir,
        "device_id": dev_id,
    }
    probe = mgr._run_remote_helper(cfg, {"op": "probe", "remote_dir": rdir, "device_id": dev_id}, timeout_s=20.0)
    if not probe.get("ok"):
        raise RuntimeError(probe.get("error") or "Remote backup probe failed")
    remote_device_dir = str(probe["device_dir"])

    ssh_cmd = " ".join(shlex.quote(a) for a in mgr._ssh_base_args(cfg))
    with tempfile.TemporaryDirectory(prefix="murmur-restore-pull-") as tmp_str:
        pull_dir = Path(tmp_str) / dev_id
        ensure_private_dir(pull_dir)

        def _pull(sub: str, optional: bool = False) -> None:
            cmd = [
                "rsync",
                "-rt",
                "--partial",
                "-e",
                ssh_cmd,
                f"{host}:{remote_device_dir}/{sub}",
                str(pull_dir / sub),
            ]
            (pull_dir / sub).parent.mkdir(parents=True, exist_ok=True)
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=600, check=False)
            if proc.returncode != 0 and not optional:
                err = (proc.stderr or proc.stdout or "").strip()
                raise RuntimeError(f"rsync pull failed for {sub}: {err[:240]}")

        _pull("latest.json")
        resolved_snap = snapshot_id
        if resolved_snap == "latest":
            resolved_snap = str(json.loads((pull_dir / "latest.json").read_text(encoding="utf-8"))["snapshot_id"])
        ensure_private_dir(pull_dir / "snapshots" / resolved_snap)
        cmd_snap = [
            "rsync",
            "-rt",
            "--partial",
            "-e",
            ssh_cmd,
            f"{host}:{remote_device_dir}/snapshots/{resolved_snap}/",
            str(pull_dir / "snapshots" / resolved_snap) + "/",
        ]
        proc = subprocess.run(cmd_snap, capture_output=True, text=True, timeout=600, check=False)
        if proc.returncode != 0:
            raise RuntimeError(f"rsync pull snapshot failed: {(proc.stderr or proc.stdout)[:240]}")

        ensure_private_dir(pull_dir / "jsonl" / "sessions")
        subprocess.run(
            [
                "rsync",
                "-rt",
                "--partial",
                "-e",
                ssh_cmd,
                f"{host}:{remote_device_dir}/jsonl/sessions/",
                str(pull_dir / "jsonl" / "sessions") + "/",
            ],
            capture_output=True,
            text=True,
            timeout=300,
            check=False,
        )

        if include_audio:
            _pull("audio-manifest.json", optional=True)
            if (pull_dir / "audio-manifest.json").is_file():
                ensure_private_dir(pull_dir / "audio")
                proc_a = subprocess.run(
                    [
                        "rsync",
                        "-rt",
                        "--partial",
                        "-e",
                        ssh_cmd,
                        f"{host}:{remote_device_dir}/audio/",
                        str(pull_dir / "audio") + "/",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=1800,
                    check=False,
                )
                if proc_a.returncode != 0:
                    raise RuntimeError(f"rsync pull audio failed: {(proc_a.stderr or proc_a.stdout)[:240]}")

        return restore_backup(
            source_device_dir=pull_dir,
            target_dir=target_dir,
            snapshot_id=resolved_snap,
            include_audio=include_audio,
        )


def _map_restore_destination(rel: str, server_data: Path, server_config: Path, app_data: Path) -> Path:
    mapping = {
        "db/personal-input.sqlite": server_data / "personal-input.sqlite",
        "db/adaptive_lexicon.sqlite": server_data / "adaptive_lexicon.sqlite",
        "db/app-default.store": app_data / "default.store",
        "db/app-dictionary.store": app_data / "dictionary.store",
        "db/app-stats.store": app_data / "stats.store",
        "config/lexicon.json": server_config / "lexicon.json",
        "config/owner_profile.json": server_config / "owner_profile.json",
        "config/owner_lexicon_sync.json": server_data / "owner_lexicon_sync.json",
        "config/settings.sanitized.json": server_data / "settings.sanitized.json",
        "config/app-settings.sanitized.json": app_data / "app-settings.sanitized.json",
    }
    if rel in mapping:
        return mapping[rel]
    if rel.startswith("jsonl/"):
        return server_data / Path(rel).name
    return server_data / rel


# --- FastAPI Router ---

def _require_owner_and_local_origin(request: Request) -> None:
    if getattr(request.state, "auth_role", None) == "guest":
        raise HTTPException(status_code=403, detail="Owner access required")
    if request.headers.get("origin"):
        raise HTTPException(status_code=403, detail="Web pages may not access backup controls")


def build_router(manager: FullBackupManager) -> APIRouter:
    router = APIRouter()

    @router.get("/v1/backup/config")
    def get_backup_config_api(request: Request) -> dict[str, Any]:
        _require_owner_and_local_origin(request)
        return manager.public_config()

    @router.put("/v1/backup/config")
    @router.post("/v1/backup/config")
    async def update_backup_config_api(request: Request) -> JSONResponse:
        _require_owner_and_local_origin(request)
        try:
            body = await request.json()
        except Exception:
            raise HTTPException(status_code=400, detail="Invalid JSON body")
        if not isinstance(body, dict):
            raise HTTPException(status_code=400, detail="JSON object expected")
        try:
            updated = await run_in_threadpool(lambda: manager.update_config(body))
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))
        return JSONResponse(updated)

    @router.get("/v1/backup/status")
    def get_backup_status_api(request: Request) -> dict[str, Any]:
        _require_owner_and_local_origin(request)
        return manager.status()

    @router.get("/v1/backup/inventory")
    async def get_backup_inventory_api(request: Request) -> JSONResponse:
        _require_owner_and_local_origin(request)
        inv = await run_in_threadpool(manager.collect_inventory)
        return JSONResponse(inv)

    @router.post("/v1/backup/test")
    async def test_backup_api(request: Request) -> JSONResponse:
        _require_owner_and_local_origin(request)
        body: dict[str, Any] = {}
        try:
            raw = await request.body()
            if raw and raw.strip():
                parsed = json.loads(raw.decode("utf-8"))
                if isinstance(parsed, dict):
                    body = parsed
        except Exception:
            raise HTTPException(status_code=400, detail="Invalid JSON body")
        res = await run_in_threadpool(lambda: manager.test_connection(override=body or None))
        return JSONResponse(res)

    @router.post("/v1/backup/run")
    async def run_backup_api(request: Request) -> JSONResponse:
        _require_owner_and_local_origin(request)
        body: dict[str, Any] = {}
        try:
            raw = await request.body()
            if raw and raw.strip():
                parsed = json.loads(raw.decode("utf-8"))
                if isinstance(parsed, dict):
                    body = parsed
        except Exception:
            raise HTTPException(status_code=400, detail="Invalid JSON body")
        wait = _parse_bool(body.get("wait"), default=False)
        force_snapshot = _parse_bool(body.get("force_snapshot"), default=False)
        allow_disabled = _parse_bool(body.get("allow_when_disabled"), default=True)
        try:
            manager._validate_target_config(manager.raw_config())
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))
        if wait:
            res = await run_in_threadpool(
                lambda: manager.run_backup(force_snapshot=force_snapshot, allow_when_disabled=allow_disabled)
            )
            return JSONResponse(res)
        manager.trigger_async(force_snapshot=force_snapshot)
        return JSONResponse({"ok": True, "started": True, "status": manager.status()})

    @router.post("/v1/backup/verify")
    async def verify_backup_api(request: Request) -> JSONResponse:
        _require_owner_and_local_origin(request)
        try:
            res = await run_in_threadpool(manager.verify_remote)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))
        except Exception as exc:
            return JSONResponse({"ok": False, "error": str(exc)[:240]}, status_code=500)
        return JSONResponse(res)

    return router


# --- CLI Entrypoint ---

def _build_manager_from_env() -> FullBackupManager:
    base_dir = Path(__file__).resolve().parent
    data_dir = Path(os.environ.get("PERSONAL_INPUT_DIR", str(Path.home() / "personal-input"))).expanduser()
    db_path = data_dir / "personal-input.sqlite"
    settings_path = Path(os.environ.get("SETTINGS_PATH", str(data_dir / "settings.json"))).expanduser()
    adaptive_path = Path(os.environ.get("ADAPTIVE_LEXICON_PATH", str(data_dir / "adaptive_lexicon.sqlite"))).expanduser()
    device_name = os.environ.get("DEVICE_NAME", socket.gethostname())
    return FullBackupManager(
        data_dir=data_dir,
        base_dir=base_dir,
        settings_path=settings_path,
        db_path=db_path,
        adaptive_lexicon_path=adaptive_path,
        device_name=device_name,
    )


def main(argv: list[str] | None = None) -> int:
    import argparse

    parser = argparse.ArgumentParser(prog="murmur-backup", description="Murmur append-only full backup & restore CLI")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("inventory", help="Read-only inventory of local recordings, DBs, and cleanup settings")
    sub.add_parser("status", help="Show backup config and last backup status")
    sub.add_parser("test", help="Test backup target connectivity, permissions, and free space")

    p_run = sub.add_parser("run", help="Run a backup immediately")
    p_run.add_argument("--force-snapshot", action="store_true", help="Create a new snapshot even if DB hashes match")
    p_run.add_argument("--even-if-disabled", action="store_true", help="Run even when enabled=false in settings")

    sub.add_parser("verify", help="Verify remote backup counts, SHA-256 hashes, SQLite integrity, and permissions")

    p_cfg = sub.add_parser("configure", help="Update backup configuration in settings.json")
    p_cfg.add_argument("--enable", action="store_true")
    p_cfg.add_argument("--disable", action="store_true")
    p_cfg.add_argument("--target-type", choices=VALID_TARGET_TYPES)
    p_cfg.add_argument("--ssh-host")
    p_cfg.add_argument("--ssh-key")
    p_cfg.add_argument("--ssh-port", type=int)
    p_cfg.add_argument("--remote-dir")
    p_cfg.add_argument("--local-dir")
    p_cfg.add_argument("--device-id")
    p_cfg.add_argument("--interval-minutes", type=int)
    p_cfg.add_argument("--archive-incoming-audio", choices=("true", "false"))
    p_cfg.add_argument("--app-data-dir")

    p_res = sub.add_parser("restore", help="Restore a verified snapshot + audio to a clean target directory")
    p_res.add_argument("--from", dest="source_dir", help="Local backup device directory (e.g. ~/murmur-backups/mbp)")
    p_res.add_argument("--ssh-host", help="SSH host to pull backup from (alternative to --from)")
    p_res.add_argument("--ssh-key", default="", help="Optional SSH key path for --ssh-host")
    p_res.add_argument("--ssh-port", type=int, help="Optional SSH port for --ssh-host")
    p_res.add_argument("--remote-dir", default="~/murmur-backups", help="Remote backup root for --ssh-host")
    p_res.add_argument("--device-id", help="Device ID for --ssh-host")
    p_res.add_argument("--to", dest="target_dir", required=True, help="Clean destination directory to restore into")
    p_res.add_argument("--snapshot", default="latest", help="Snapshot ID or 'latest'")
    p_res.add_argument("--no-audio", action="store_true", help="Restore DBs/lexicon/settings only")

    args = parser.parse_args(argv)
    mgr = _build_manager_from_env()

    if args.cmd == "inventory":
        print(json.dumps(mgr.collect_inventory(), ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "status":
        print(json.dumps({"config": mgr.public_config(), "status": mgr.status()}, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "test":
        res = mgr.test_connection()
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "run":
        res = mgr.run_backup(force_snapshot=args.force_snapshot, allow_when_disabled=args.even_if_disabled)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "verify":
        res = mgr.verify_remote()
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "configure":
        patch: dict[str, Any] = {}
        if args.enable:
            patch["enabled"] = True
        if args.disable:
            patch["enabled"] = False
        for attr in ("target_type", "ssh_host", "ssh_key", "ssh_port", "remote_dir", "local_dir", "device_id", "interval_minutes", "app_data_dir"):
            val = getattr(args, attr)
            if val is not None:
                patch[attr] = val
        if args.archive_incoming_audio is not None:
            patch["archive_incoming_audio"] = args.archive_incoming_audio == "true"
        res = mgr.update_config(patch)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "restore":
        if args.ssh_host:
            if not args.device_id:
                parser.error("--device-id is required with --ssh-host")
            res = restore_from_ssh(
                ssh_host=args.ssh_host,
                remote_dir=args.remote_dir,
                device_id=args.device_id,
                target_dir=Path(args.target_dir),
                snapshot_id=args.snapshot,
                include_audio=not args.no_audio,
                ssh_key=args.ssh_key,
                ssh_port=args.ssh_port,
            )
        elif args.source_dir:
            res = restore_backup(
                source_device_dir=Path(args.source_dir),
                target_dir=Path(args.target_dir),
                snapshot_id=args.snapshot,
                include_audio=not args.no_audio,
            )
        else:
            parser.error("Either --from or --ssh-host is required")
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
