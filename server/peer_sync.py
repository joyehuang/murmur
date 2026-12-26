"""Where a capture came from (`source_device`: "mac" | "iphone") and the sync between two servers.

iPhone Shortcuts post to an always-on peer that is reachable from the internet, for example through
a tunnel. The server next to the Mac app pulls those iPhone captures from the peer's
`GET /v1/sync/export` (bearer-authenticated) and inserts them into its own database under the
same ids, so pulling twice never duplicates and local Mac records are never touched.
Murmur on the Mac then reads them from its local server like any other record.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import sqlite3
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable

from fastapi import APIRouter, HTTPException, Request

SOURCE_MAC = "mac"
SOURCE_IPHONE = "iphone"
SOURCE_DEVICES = (SOURCE_MAC, SOURCE_IPHONE)
OWNER_LEXICON_SYNC_FILENAME = "owner_lexicon_sync.json"

_IPHONE_TOKENS = ("iphone", "ipad", "ios", "phone", "mobile")
_MAC_TOKENS = ("mac", "laptop", "desktop", "computer")
_IOS_UA_TOKENS = ("shortcuts", "backgroundshortcutrunner", "iphone", "ipad")


def normalize_source_device(value: Any) -> str | None:
    """Map a free-form device hint to "iphone" / "mac"; None when it says nothing about the device."""
    if not isinstance(value, str):
        return None
    v = value.strip().lower()
    if not v:
        return None
    if any(tok in v for tok in _IPHONE_TOKENS):
        return SOURCE_IPHONE
    if any(tok in v for tok in _MAC_TOKENS):
        return SOURCE_MAC
    return None


def source_device_from_ua(ua: str | None) -> str | None:
    u = (ua or "").lower()
    return SOURCE_IPHONE if any(tok in u for tok in _IOS_UA_TOKENS) else None


async def resolve_source_device(request: Request, *fallbacks: Any) -> str:
    """`source_device`/`source` form fields, `X-Source-Device`/`X-Device` headers and query params
    win; then the iOS Shortcuts user agent; then `fallbacks` (e.g. the `device` field, which
    defaults to the host name). Defaults to "mac"."""
    candidates: list[Any] = []
    content_type = (request.headers.get("content-type") or "").lower()
    if "multipart/form-data" in content_type or "application/x-www-form-urlencoded" in content_type:
        try:
            form = await request.form()  # Starlette caches the parsed form on the request.
            candidates += [form.get("source_device"), form.get("source")]
        except Exception:
            pass
    qp = request.query_params
    candidates += [
        request.headers.get("x-source-device"),
        request.headers.get("x-device"),
        qp.get("source_device"),
        qp.get("source"),
        source_device_from_ua(request.headers.get("user-agent")),
        *fallbacks,
    ]
    for cand in candidates:
        resolved = normalize_source_device(cand)
        if resolved:
            return resolved
    return SOURCE_MAC


def ensure_utterance_schema(db_path: Path) -> None:
    """Adds `personal_utterances.source_device` and backfills it from the legacy `device` column."""
    conn = sqlite3.connect(db_path, timeout=5.0)
    try:
        cols = {row[1] for row in conn.execute("PRAGMA table_info(personal_utterances)").fetchall()}
        if "source_device" not in cols:
            conn.execute(
                "ALTER TABLE personal_utterances ADD COLUMN source_device TEXT NOT NULL DEFAULT 'mac'"
            )
            conn.execute(
                "UPDATE personal_utterances SET source_device = 'iphone' "
                "WHERE LOWER(device) LIKE '%iphone%' OR LOWER(device) LIKE '%ipad%' "
                "OR capture_mode = 'iphone_shortcut' OR active_app = 'iOS Shortcuts'"
            )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_pu_source_device_ts ON personal_utterances(source_device, ts)"
        )
        conn.commit()
    finally:
        conn.close()


_UTTERANCE_COLS = (
    "id, ts, device, source_device, capture_mode, active_app, audio_ms, asr_ms, polish_ms, lang_used, "
    "raw_verbatim, polished_text, user_edited_text, polish_model, polish_mode, polish_error, jsonl_file"
)


def _since_param(value: str | None) -> str:
    return (value or "").strip()


def list_utterances(
    db_path: Path,
    *,
    source_device: str | None = None,
    since: str | None = None,
    limit: int = 200,
) -> list[dict[str, Any]]:
    limit = min(max(int(limit), 1), 1000)
    clauses: list[str] = []
    params: list[Any] = []
    sd = normalize_source_device(source_device) if source_device else None
    if sd:
        clauses.append("source_device = ?")
        params.append(sd)
    since_s = _since_param(since)
    if since_s:
        clauses.append("ts >= ?")
        params.append(since_s)
    where = ("WHERE " + " AND ".join(clauses)) if clauses else ""
    conn = sqlite3.connect(db_path, timeout=5.0)
    conn.row_factory = sqlite3.Row
    try:
        # Newest `limit` rows, returned oldest-first so a cursor can advance through them.
        rows = conn.execute(
            f"SELECT {_UTTERANCE_COLS} FROM personal_utterances {where} ORDER BY ts DESC LIMIT ?",
            [*params, limit],
        ).fetchall()
    finally:
        conn.close()
    return [dict(r) for r in reversed(rows)]


def sanitize_learned(raw: Any, *, limit: int = 1000) -> list[dict[str, Any]]:
    """Owner-only learned entries (adaptive store incl. context fixes): kind/wrong/right/confidence/prio."""
    out: list[dict[str, Any]] = []
    seen: set[tuple[str, str, str]] = set()
    if not isinstance(raw, list):
        return out
    for it in raw:
        if not isinstance(it, dict):
            continue
        kind = it.get("kind")
        right = str(it.get("right") or "").strip()
        wrong = str(it.get("wrong") or "").strip() if kind == "fix" else ""
        if kind not in ("fix", "term") or not right or len(right) > 120 or len(wrong) > 120:
            continue
        if kind == "fix" and (not wrong or wrong == right):
            continue
        key = (kind, wrong.lower(), right.lower())
        if key in seen:
            continue
        seen.add(key)
        try:
            conf = round(max(0.0, min(1.0, float(it.get("confidence") or 0))), 2)
            prio = max(0, min(10_000, int(it.get("prio") or 0)))
        except (TypeError, ValueError):
            continue
        out.append({"kind": kind, "wrong": wrong, "right": right, "confidence": conf, "prio": prio})
        if len(out) >= limit:
            break
    return out


def compute_lexicon_digest(
    terms: list[str],
    phonetic_fixes: dict[str, str],
    contextual_fixes: dict[str, str],
    learned: list[dict[str, Any]] | None = None,
) -> str:
    canonical = {
        "terms": [str(t).strip() for t in terms if isinstance(t, str) and t.strip()],
        "phonetic_fixes": {
            str(k).strip(): str(v).strip()
            for k, v in phonetic_fixes.items()
            if isinstance(k, str) and isinstance(v, str) and k.strip() and v.strip()
        },
        "contextual_fixes": {
            str(k).strip(): str(v).strip()
            for k, v in contextual_fixes.items()
            if isinstance(k, str) and isinstance(v, str) and k.strip() and v.strip()
        },
    }
    if learned:  # absent/empty keeps the digest unchanged (no spurious re-push)
        canonical["learned"] = sanitize_learned(learned)
    raw = json.dumps(canonical, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def sanitize_owner_lexicon_payload(
    payload: dict[str, Any],
    *,
    default_origin: str = "peer",
) -> dict[str, Any]:
    raw_terms = payload.get("terms") or []
    raw_fixes = payload.get("phonetic_fixes") or {}
    raw_ctx = payload.get("contextual_fixes") or {}

    terms: list[str] = []
    seen_terms: set[str] = set()
    if isinstance(raw_terms, list):
        for item in raw_terms:
            if not isinstance(item, str):
                continue
            t = item.strip()
            if not t or len(t) > 120:
                continue
            tl = t.lower()
            if tl not in seen_terms:
                seen_terms.add(tl)
                terms.append(t)
            if len(terms) >= 2000:
                break

    phonetic_fixes: dict[str, str] = {}
    seen_fixes: set[str] = set()
    if isinstance(raw_fixes, dict):
        for k, v in raw_fixes.items():
            if not isinstance(k, str) or not isinstance(v, str):
                continue
            ks, vs = k.strip(), v.strip()
            if not ks or not vs or len(ks) > 120 or len(vs) > 200:
                continue
            kl = ks.lower()
            if kl not in seen_fixes:
                seen_fixes.add(kl)
                phonetic_fixes[ks] = vs
            if len(phonetic_fixes) >= 2000:
                break

    contextual_fixes: dict[str, str] = {}
    seen_ctx: set[str] = set()
    if isinstance(raw_ctx, dict):
        for k, v in raw_ctx.items():
            if not isinstance(k, str) or not isinstance(v, str):
                continue
            ks, vs = k.strip(), v.strip()
            if not ks or not vs or len(ks) > 160 or len(vs) > 400:
                continue
            kl = ks.lower()
            if kl not in seen_ctx:
                seen_ctx.add(kl)
                contextual_fixes[ks] = vs
            if len(contextual_fixes) >= 500:
                break

    learned = sanitize_learned(payload.get("learned"))
    digest = compute_lexicon_digest(terms, phonetic_fixes, contextual_fixes, learned)
    origin = str(payload.get("origin") or default_origin).strip()[:64] or default_origin
    updated_at = (
        str(payload.get("updated_at") or "").strip()[:64]
        or dt.datetime.now().astimezone().isoformat(timespec="seconds")
    )
    return {
        "version": 1,
        "owner_only": True,
        "origin": origin,
        "updated_at": updated_at,
        "received_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "digest": digest,
        "terms": terms,
        "phonetic_fixes": phonetic_fixes,
        "contextual_fixes": contextual_fixes,
        "learned": learned,
    }


def save_owner_lexicon_sync(sync_path: Path, payload: dict[str, Any]) -> dict[str, Any]:
    clean = sanitize_owner_lexicon_payload(payload)
    sync_path = Path(sync_path)
    sync_path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(
        prefix=".owner_lexicon_sync_",
        suffix=".tmp",
        dir=str(sync_path.parent),
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(clean, f, ensure_ascii=False, indent=2)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, sync_path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    return clean


def load_owner_lexicon_sync(sync_path: Path) -> dict[str, Any]:
    sync_path = Path(sync_path)
    if not sync_path.is_file():
        return {"terms": [], "phonetic_fixes": {}, "contextual_fixes": {}}
    try:
        loaded = json.loads(sync_path.read_text(encoding="utf-8"))
        if not isinstance(loaded, dict):
            return {"terms": [], "phonetic_fixes": {}, "contextual_fixes": {}}
        return {
            "terms": list(loaded.get("terms") or []),
            "phonetic_fixes": dict(loaded.get("phonetic_fixes") or {}),
            "contextual_fixes": dict(loaded.get("contextual_fixes") or {}),
            "learned": sanitize_learned(loaded.get("learned")),
            "origin": loaded.get("origin"),
            "updated_at": loaded.get("updated_at"),
            "received_at": loaded.get("received_at"),
            "digest": loaded.get("digest"),
        }
    except Exception:
        return {"terms": [], "phonetic_fixes": {}, "contextual_fixes": {}}


class PeerPuller:
    """Pulls iPhone captures from the peer into this machine's database,
    and pushes this machine's owner-only personal lexicon to the peer when changed."""

    def __init__(
        self,
        *,
        db_path: Path,
        murmur_store: Any,
        data_dir: Path,
        device_name: str,
        owner_lexicon_provider: Callable[[], dict[str, Any]] | None = None,
    ) -> None:
        self.db_path = Path(db_path)
        self.murmur_store = murmur_store
        self.device_name = device_name
        self.owner_lexicon_provider = owner_lexicon_provider
        self.peer_urls = [url.rstrip("/") for url in os.environ.get("PEER_SYNC_URL", "").split()]
        self.token_path = Path(
            os.environ.get(
                "PEER_SYNC_TOKEN_FILE",
                str(Path.home() / ".config/murmur/peer-token"),
            )
        ).expanduser()
        self.interval_s = max(10.0, float(os.environ.get("PEER_SYNC_INTERVAL_SEC", "30")))
        self.state_path = Path(data_dir) / "peer-sync-state.json"
        self._lock = threading.Lock()
        self._state: dict[str, Any] = self._load_state()
        self._migrate_state()
        self._thread: threading.Thread | None = None

    @property
    def enabled(self) -> bool:
        return bool(self.peer_urls) and self.token_path.is_file()

    def _load_state(self) -> dict[str, Any]:
        try:
            data = json.loads(self.state_path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}

    def _save_state(self) -> None:
        tmp = self.state_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self._state, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.state_path)

    def status(self) -> dict[str, Any]:
        return {
            "enabled": self.enabled,
            "peer_urls": self.peer_urls,
            "interval_s": self.interval_s,
            **{k: v for k, v in self._state.items()},
        }

    def start(self) -> None:
        if not self.enabled or self._thread is not None:
            return
        self._thread = threading.Thread(target=self._loop, name="peer-sync", daemon=True)
        self._thread.start()

    def _loop(self) -> None:
        time.sleep(3)
        while True:
            try:
                self.pull_once()
            except Exception as exc:  # pull_once records its own errors; this is a last resort
                print(f"[peer-sync] loop warn: {str(exc)[:200]}", flush=True)
            time.sleep(self.interval_s)

    def _bucket(self, key: str) -> dict[str, Any]:
        """Per-origin or per-URL bookkeeping. A public name can be moved to another server, and that
        server's clock says nothing about what was already read from the first one."""
        value = self._state.get(key)
        if not isinstance(value, dict):
            value = self._state[key] = {}
        return value

    def _migrate_state(self) -> None:
        origin = self._state.get("origin")
        cursor = self._state.pop("utterance_cursor", None)
        digest = self._state.pop("last_lexicon_digest", None)
        if origin and cursor:
            self._bucket("utterance_cursors").setdefault(origin, cursor)
        if origin and digest:
            self._bucket("lexicon_digests").setdefault(origin, digest)

    def _since(self, origin: str | None) -> str | None:
        """A day before the newest capture read from `origin`: inserts are idempotent by id, and the
        overlap absorbs UTC-offset changes in the ISO timestamps, which are compared as strings."""
        cursor = self._bucket("utterance_cursors").get(origin) if origin else None
        try:
            return (dt.datetime.fromisoformat(cursor) - dt.timedelta(days=1)).isoformat(timespec="seconds")
        except (TypeError, ValueError):
            return None

    def _request(self, url: str, body: dict[str, Any] | None = None) -> dict[str, Any]:
        headers = {
            "Authorization": f"Bearer {self.token_path.read_text(encoding='utf-8').strip()}",
            "User-Agent": f"murmur-peer-sync/1 ({self.device_name})",
            "Accept": "application/json",
        }
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        with urllib.request.urlopen(urllib.request.Request(url, data=data, headers=headers), timeout=15) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def _fetch_export(self, peer_url: str, since: str | None, limit: int = 500) -> dict[str, Any]:
        query = {"source_device": SOURCE_IPHONE, "limit": str(limit)}
        if since:
            query["since"] = since
        return self._request(f"{peer_url}/v1/sync/export?{urllib.parse.urlencode(query)}")

    def _push_owner_lexicon_unlocked(self, peer_url: str, origin: str, *, force: bool = False) -> dict[str, Any]:
        if self.owner_lexicon_provider is None:
            return {"ok": False, "skipped": True, "reason": "no_owner_lexicon_provider"}
        started = dt.datetime.now().astimezone().isoformat(timespec="seconds")
        self._state["last_lexicon_attempt_at"] = started
        try:
            lex = self.owner_lexicon_provider() or {}
            content = {
                "terms": list(lex.get("terms") or []),
                "phonetic_fixes": dict(lex.get("phonetic_fixes") or {}),
                "contextual_fixes": dict(lex.get("contextual_fixes") or {}),
                "learned": sanitize_learned(lex.get("learned")),
            }
            digest = compute_lexicon_digest(**content)
            if not force and digest == self._bucket("lexicon_digests").get(origin):
                return {"ok": True, "pushed": False, "reason": "unchanged", "digest": digest}
            peer = self._request(
                f"{peer_url}/v1/sync/owner-lexicon",
                {"origin": self.device_name, "updated_at": started, "digest": digest, **content},
            )
        except Exception as exc:
            msg = str(getattr(exc, "reason", None) or exc)[:200]
            self._state["last_lexicon_error"] = msg
            return {"ok": False, "error": msg}

        counts = {key: len(value) for key, value in content.items()}
        self._bucket("lexicon_digests")[origin] = digest
        self._state.update(
            {"last_lexicon_sync_at": started, "last_lexicon_counts": counts, "last_lexicon_error": None}
        )
        print(f"[peer-sync] pushed owner lexicon to {origin}: {counts}", flush=True)
        return {"ok": True, "pushed": True, "digest": digest, "counts": counts, "peer": peer}

    def push_owner_lexicon_if_changed(self, *, force: bool = False) -> dict[str, Any]:
        if not self.enabled:
            return {"ok": False, "skipped": True, "reason": "peer_sync_disabled"}
        peers: dict[str, Any] = {}
        with self._lock:
            for peer_url in self.peer_urls:
                try:
                    origin = str(self._fetch_export(peer_url, None, limit=1).get("origin") or "peer")
                except (urllib.error.URLError, TimeoutError, ValueError, OSError) as exc:
                    peers[peer_url] = {"ok": False, "error": str(getattr(exc, "reason", None) or exc)[:200]}
                    continue
                peers[peer_url] = self._push_owner_lexicon_unlocked(peer_url, origin, force=force)
            self._save_state()
        return {"ok": all(p["ok"] for p in peers.values()), "peers": peers}

    def pull_once(self) -> dict[str, Any]:
        """Pulls from every peer. One that is offline does not hold up the others."""
        if not self.enabled:
            return {"ok": False, "error": "peer sync disabled (no PEER_SYNC_URL / token file)"}
        with self._lock:
            peers = {peer_url: self._pull_peer(peer_url) for peer_url in self.peer_urls}
            errors = [f"{url}: {res['error']}" for url, res in peers.items() if not res["ok"]]
            self._state["last_error"] = "; ".join(errors) or None
            self._save_state()
        return {"ok": not errors, "peers": peers}

    def _pull_peer(self, peer_url: str) -> dict[str, Any]:
        started = dt.datetime.now().astimezone().isoformat(timespec="seconds")
        self._state["last_attempt_at"] = started
        peer_state = self._bucket("peers").setdefault(peer_url, {})
        try:
            expected = peer_state.get("origin")
            payload = self._fetch_export(peer_url, self._since(expected))
            origin = str(payload.get("origin") or "peer")
            if origin != expected:  # The name now leads to another server: read from that one's cursor.
                peer_state["origin"] = origin
                payload = self._fetch_export(peer_url, self._since(origin))
                if str(payload.get("origin") or "peer") != origin:
                    raise ValueError("peer changed during the pull")
        except (urllib.error.URLError, TimeoutError, ValueError, OSError) as exc:
            msg = str(getattr(exc, "reason", None) or exc)[:200]
            peer_state["last_error"] = msg
            return {"ok": False, "error": msg}

        utts = payload.get("utterances") or []
        inserted_utt = self._import_utterances(utts, origin)
        murmur_counts: dict[str, int] = {}
        for item in payload.get("murmurs") or []:
            try:
                outcome = self.murmur_store.import_murmur(item, origin=origin)
            except Exception as exc:
                outcome = "error"
                print(f"[peer-sync] murmur import warn {item.get('id')}: {str(exc)[:160]}", flush=True)
            murmur_counts[outcome] = murmur_counts.get(outcome, 0) + 1

        cursors = self._bucket("utterance_cursors")
        cursors[origin] = max([str(cursors.get(origin) or ""), *(str(u.get("ts") or "") for u in utts)])
        peer_state.update({"last_success_at": started, "last_error": None, "last_murmurs": murmur_counts})
        self._state["last_success_at"] = started
        for key, count in (
            ("total_utterances_inserted", inserted_utt),
            ("total_murmurs_inserted", murmur_counts.get("inserted", 0)),
        ):
            self._state[key] = int(self._state.get(key) or 0) + count
        if inserted_utt or murmur_counts.get("inserted") or murmur_counts.get("deleted"):
            print(f"[peer-sync] from {origin}: +{inserted_utt} utterances, murmurs {murmur_counts}", flush=True)
        return {
            "ok": True,
            "origin": origin,
            "utterances_inserted": inserted_utt,
            "murmurs": murmur_counts,
            "owner_lexicon": self._push_owner_lexicon_unlocked(peer_url, origin),
        }

    def _import_utterances(self, items: list[dict[str, Any]], origin: str) -> int:
        if not items:
            return 0
        conn = sqlite3.connect(self.db_path, timeout=5.0)
        inserted = 0
        try:
            for u in items:
                uid = u.get("id")
                if not uid or not u.get("ts"):
                    continue
                raw = u.get("raw_verbatim") or u.get("polished_text") or ""
                polished = u.get("polished_text") or raw
                if not polished:
                    continue
                cur = conn.execute(
                    """
                    INSERT OR IGNORE INTO personal_utterances
                    (id, ts, device, source_device, capture_mode, active_app, audio_ms, asr_ms, polish_ms,
                     lang_used, raw_verbatim, polished_text, user_edited_text, jsonl_file, word_timestamps_json,
                     polish_model, polish_mode, polish_error)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        uid,
                        u["ts"],
                        u.get("device") or SOURCE_IPHONE,
                        normalize_source_device(u.get("source_device")) or SOURCE_IPHONE,
                        u.get("capture_mode") or "iphone_shortcut",
                        u.get("active_app") or "iOS Shortcuts",
                        u.get("audio_ms"),
                        u.get("asr_ms"),
                        u.get("polish_ms"),
                        u.get("lang_used"),
                        raw,
                        polished,
                        u.get("user_edited_text"),
                        f"peer:{origin}",
                        "[]",
                        u.get("polish_model"),
                        u.get("polish_mode") or "off",
                        u.get("polish_error"),
                    ),
                )
                inserted += cur.rowcount or 0
            conn.commit()
        finally:
            conn.close()
        return inserted


def build_router(
    *,
    db_path: Path,
    murmur_store: Any,
    device_name: str,
    puller: PeerPuller | None,
    data_dir: Path | None = None,
) -> APIRouter:
    router = APIRouter()
    owner_lexicon_path = Path(data_dir or Path(db_path).parent) / OWNER_LEXICON_SYNC_FILENAME

    def _require_owner(request: Request) -> None:
        if getattr(request.state, "auth_role", None) == "guest":
            raise HTTPException(status_code=403, detail="Forbidden: owner token required")

    @router.get("/v1/sync/export")
    def sync_export(source_device: str = SOURCE_IPHONE, since: str | None = None, limit: int = 500) -> dict[str, Any]:
        """What a peer pulls: this machine's own captures from one source device (never re-exports imports)."""
        sd = normalize_source_device(source_device) or SOURCE_IPHONE
        utterances = [
            u for u in list_utterances(db_path, source_device=sd, since=since, limit=limit)
            if not str(u.get("jsonl_file") or "").startswith("peer:")
        ]
        murmurs = [
            m for m in murmur_store.export_murmurs(source_device=sd, limit=limit)
            if not (m.get("meta") or {}).get("synced_from")
        ]
        return {
            "origin": device_name,
            "source_device": sd,
            "generated_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
            "utterances": utterances,
            "murmurs": murmurs,
        }

    @router.get("/v1/sync/utterances")
    def sync_utterances(source_device: str | None = None, since: str | None = None, limit: int = 200) -> dict[str, Any]:
        """Local utterances for Murmur's History import (oldest-first within the newest `limit`)."""
        items = list_utterances(db_path, source_device=source_device, since=since, limit=limit)
        for item in items:
            item["synced_from"] = (
                item["jsonl_file"][5:] if str(item.get("jsonl_file") or "").startswith("peer:") else None
            )
            item.pop("jsonl_file", None)
        return {"items": items, "count": len(items)}

    @router.get("/v1/sync/status")
    def sync_status() -> dict[str, Any]:
        return {"device": device_name, "peer": puller.status() if puller else {"enabled": False}}

    @router.post("/v1/sync/pull")
    def sync_pull() -> dict[str, Any]:
        if puller is None:
            return {"ok": False, "error": "peer sync not configured on this machine"}
        return puller.pull_once()

    @router.post("/v1/sync/push-lexicon")
    def sync_push_lexicon(request: Request) -> dict[str, Any]:
        _require_owner(request)
        if puller is None:
            return {"ok": False, "error": "peer sync not configured on this machine"}
        return puller.push_owner_lexicon_if_changed(force=True)

    @router.post("/v1/sync/owner-lexicon")
    async def sync_receive_owner_lexicon(request: Request) -> dict[str, Any]:
        """Receives the owner's synced personal lexicon from the other server (owner token ONLY; never accessible to guests)."""
        _require_owner(request)
        try:
            body = await request.json()
        except Exception:
            raise HTTPException(status_code=400, detail="Invalid JSON body")
        if not isinstance(body, dict):
            raise HTTPException(status_code=400, detail="JSON object expected")
        saved = save_owner_lexicon_sync(owner_lexicon_path, body)
        counts = {
            "terms": len(saved["terms"]),
            "phonetic_fixes": len(saved["phonetic_fixes"]),
            "contextual_fixes": len(saved["contextual_fixes"]),
            "learned": len(saved.get("learned") or []),
        }
        print(
            f"[peer-sync] received owner lexicon from {saved['origin']}: "
            f"{counts['terms']} terms, {counts['phonetic_fixes']} phonetic_fixes, "
            f"{counts['contextual_fixes']} contextual_fixes",
            flush=True,
        )
        return {
            "ok": True,
            "owner_only": True,
            "path": str(owner_lexicon_path),
            "origin": saved["origin"],
            "updated_at": saved["updated_at"],
            "received_at": saved["received_at"],
            "digest": saved["digest"],
            "counts": counts,
        }

    @router.get("/v1/sync/owner-lexicon")
    def sync_get_owner_lexicon_status(request: Request) -> dict[str, Any]:
        _require_owner(request)
        if not owner_lexicon_path.is_file():
            return {"ok": True, "exists": False, "path": str(owner_lexicon_path)}
        data = load_owner_lexicon_sync(owner_lexicon_path)
        return {
            "ok": True,
            "exists": True,
            "owner_only": True,
            "path": str(owner_lexicon_path),
            "origin": data.get("origin"),
            "updated_at": data.get("updated_at"),
            "received_at": data.get("received_at"),
            "digest": data.get("digest"),
            "counts": {
                "terms": len(data.get("terms") or []),
                "phonetic_fixes": len(data.get("phonetic_fixes") or {}),
                "contextual_fixes": len(data.get("contextual_fixes") or {}),
                "learned": len(data.get("learned") or []),
            },
        }

    return router
