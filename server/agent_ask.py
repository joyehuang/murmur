"""Questions from coding agents, answered by voice.

An agent's hook posts a question and waits. The app shows it, records the answer and posts the text back.
"""
from __future__ import annotations

import asyncio
import json
import re
import sqlite3
import threading
import time
import uuid
from contextlib import closing
from pathlib import Path
from typing import Any

from fastapi import APIRouter, HTTPException, Request
from starlette.concurrency import run_in_threadpool

# Nobody waits for the answer to a notification; the others have a hook waiting.
KINDS = ("question", "stop", "notification", "permission")
MAX_WAIT_SEC = 25.0
DEFAULT_TTL_SEC = 300.0
MAX_TTL_SEC = 3600.0
KEEP_SEC = 7 * 86400
POLL_SEC = 0.2
FIELD_LIMITS = {"agent": 40, "title": 200, "message": 8000, "session_id": 200, "cwd": 1000, "tool_name": 200}

_ALLOW = frozenset(
    "允许 可以 可以的 同意 批准 好 好的 好啊 行 行的 是 是的 没问题 通过 继续 "
    "yes yeah yep ok okay sure allow approve approved goahead doit".split()
)


def permission_decision(text: str) -> str:
    """Only a bare yes allows. "Yes, but ..." is denied and its words go back to the agent, which can adapt."""
    bare = re.sub(r"[\W_]+", "", text).lower()
    return "allow" if bare in _ALLOW else "deny"


class AskStore:
    def __init__(self, db_path: Path) -> None:
        self._db_path = Path(db_path)
        self._lock = threading.Lock()
        # Goes up with every change, so waiting requests only read the database when there is something new.
        # Starts at the current time: a client that knows a revision from before a restart sees a different one.
        self.revision = int(time.time() * 1000)
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS agent_asks (
                    id TEXT PRIMARY KEY, status TEXT NOT NULL, session_id TEXT NOT NULL,
                    created_at REAL NOT NULL, expires_at REAL NOT NULL, closed_at REAL, data_json TEXT NOT NULL
                )
                """
            )

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self._db_path, timeout=10.0)
        conn.row_factory = sqlite3.Row
        return conn

    @staticmethod
    def _item(row: sqlite3.Row) -> dict[str, Any]:
        status = row["status"]
        if status == "pending" and row["expires_at"] <= time.time():
            status = "expired"
        return {
            "id": row["id"],
            "status": status,
            "created_at": row["created_at"],
            "expires_at": row["expires_at"],
            "closed_at": row["closed_at"],
            "session_id": row["session_id"],
            "reply": None,
            "decision": None,
            **json.loads(row["data_json"]),
        }

    def create(self, fields: dict[str, Any], ttl_sec: float) -> dict[str, Any]:
        now = time.time()
        ask_id = f"ask_{uuid.uuid4().hex}"
        session_id = fields.pop("session_id", "")
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute("DELETE FROM agent_asks WHERE created_at < ?", (now - KEEP_SEC,))
            if session_id and fields["kind"] in ("question", "stop"):
                # A session has one open question at a time. Parallel tool calls can need several permissions.
                conn.execute(
                    "UPDATE agent_asks SET status = 'dismissed', closed_at = ? WHERE status = 'pending' "
                    "AND session_id = ? AND json_extract(data_json, '$.kind') IN ('question', 'stop')",
                    (now, session_id),
                )
            conn.execute(
                "INSERT INTO agent_asks (id, status, session_id, created_at, expires_at, data_json) "
                "VALUES (?, 'pending', ?, ?, ?, ?)",
                (ask_id, session_id, now, now + ttl_sec, json.dumps(fields, ensure_ascii=False)),
            )
        self.revision += 1  # after the commit, or a waiting request reads the old state
        return self.get(ask_id)  # type: ignore[return-value]

    def get(self, ask_id: str) -> dict[str, Any] | None:
        with closing(self._connect()) as conn:
            row = conn.execute("SELECT * FROM agent_asks WHERE id = ?", (ask_id,)).fetchone()
        return self._item(row) if row else None

    def pending(self, session_id: str | None = None) -> list[dict[str, Any]]:
        """Open questions, oldest first."""
        sql = "SELECT * FROM agent_asks WHERE status = 'pending' AND expires_at > ?"
        params: list[Any] = [time.time()]
        if session_id:
            sql += " AND session_id = ?"
            params.append(session_id)
        with closing(self._connect()) as conn:
            return [self._item(r) for r in conn.execute(sql + " ORDER BY created_at", params)]

    def close(self, ask_id: str, status: str, answer: dict[str, Any]) -> tuple[dict[str, Any] | None, bool]:
        """(ask, whether this call closed it). Only the first answer counts."""
        now = time.time()
        with self._lock, closing(self._connect()) as conn, conn:
            changed = conn.execute(
                "UPDATE agent_asks SET status = ?, closed_at = ?, data_json = json_patch(data_json, ?) "
                "WHERE id = ? AND status = 'pending' AND expires_at > ?",
                (status, now, json.dumps(answer, ensure_ascii=False), ask_id, now),
            ).rowcount
        if changed:
            self.revision += 1
        return self.get(ask_id), bool(changed)


def _local_client_only(request: Request) -> None:
    """Browsers always send Origin with a POST: no web page may answer a permission question."""
    if request.headers.get("origin") or getattr(request.state, "auth_role", None) == "guest":
        raise HTTPException(status_code=403, detail="Not available to web pages or guests")


async def _body(request: Request) -> dict[str, Any]:
    raw = await request.body()
    try:
        body = json.loads(raw) if raw.strip() else {}
    except ValueError:
        raise HTTPException(status_code=400, detail="Invalid JSON body")
    if not isinstance(body, dict):
        raise HTTPException(status_code=400, detail="JSON object expected")
    return body


def _seconds(value: Any, default: float, maximum: float) -> float:
    try:
        seconds = float(default if value is None else value)
    except (TypeError, ValueError):
        raise HTTPException(status_code=400, detail="Seconds must be a number")
    if not 0 <= seconds < float("inf"):
        raise HTTPException(status_code=400, detail="Seconds must be 0 or more")
    return min(seconds, maximum)


def build_router(store: AskStore) -> APIRouter:
    router = APIRouter()

    async def wait_until_closed(ask_id: str, wait_sec: float) -> dict[str, Any]:
        deadline = time.monotonic() + wait_sec
        while True:
            revision = store.revision
            ask = await run_in_threadpool(store.get, ask_id)
            if ask is None:
                raise HTTPException(status_code=404, detail="No such question")
            if ask["status"] != "pending":
                return ask
            while store.revision == revision and time.time() < ask["expires_at"]:
                left = deadline - time.monotonic()
                if left <= 0:
                    return ask
                await asyncio.sleep(min(POLL_SEC, left))

    @router.post("/v1/agent/ask")
    async def create_ask(request: Request) -> dict[str, Any]:
        _local_client_only(request)
        body = await _body(request)
        fields = {k: str(body.get(k) or "").strip()[:limit] for k, limit in FIELD_LIMITS.items()}
        if not fields["message"]:
            raise HTTPException(status_code=400, detail="message is required")
        fields["agent"] = fields["agent"] or "agent"
        fields["kind"] = str(body.get("kind") or "question")
        if fields["kind"] not in KINDS:
            raise HTTPException(status_code=400, detail=f"kind must be one of {', '.join(KINDS)}")
        ttl = max(1.0, _seconds(body.get("timeout_sec"), DEFAULT_TTL_SEC, MAX_TTL_SEC))
        wait = _seconds(body.get("wait_sec"), 0, MAX_WAIT_SEC)
        ask = await run_in_threadpool(store.create, fields, ttl)
        return await wait_until_closed(ask["id"], wait) if wait else ask

    @router.get("/v1/agent/ask")
    async def list_pending(
        request: Request, session_id: str | None = None, after: int | None = None, wait_sec: float = 0
    ) -> dict[str, Any]:
        """Open questions. With `after` (the last `revision`) and `wait_sec`, returns as soon as something changes."""
        _local_client_only(request)
        deadline = time.monotonic() + _seconds(wait_sec, 0, MAX_WAIT_SEC)
        while after == store.revision and time.monotonic() < deadline:
            await asyncio.sleep(POLL_SEC)
        revision = store.revision
        return {"items": await run_in_threadpool(store.pending, session_id), "revision": revision}

    @router.get("/v1/agent/ask/{ask_id}")
    async def get_ask(ask_id: str, request: Request, wait_sec: float = 0) -> dict[str, Any]:
        _local_client_only(request)
        return await wait_until_closed(ask_id, _seconds(wait_sec, 0, MAX_WAIT_SEC))

    async def close(ask_id: str, status: str, answer: dict[str, Any]) -> dict[str, Any]:
        ask, closed = await run_in_threadpool(store.close, ask_id, status, answer)
        if ask is None:
            raise HTTPException(status_code=404, detail="No such question")
        if not closed:
            raise HTTPException(status_code=409, detail=f"Already {ask['status']}")
        return ask

    @router.post("/v1/agent/ask/{ask_id}/reply")
    async def reply(ask_id: str, request: Request) -> dict[str, Any]:
        _local_client_only(request)
        body = await _body(request)
        text = str(body.get("text") or "").strip()[:20000]
        decision = body.get("decision")
        if decision not in (None, "allow", "deny"):
            raise HTTPException(status_code=400, detail="decision must be allow or deny")
        if not text and decision is None:
            raise HTTPException(status_code=400, detail="text or decision is required")
        ask = await run_in_threadpool(store.get, ask_id)
        if ask is None:
            raise HTTPException(status_code=404, detail="No such question")
        if ask["kind"] == "permission":
            decision = decision or permission_decision(text)
        elif text:
            decision = None
        else:
            raise HTTPException(status_code=400, detail="text is required")
        return await close(ask_id, "answered", {"reply": text, "decision": decision})

    @router.post("/v1/agent/ask/{ask_id}/dismiss")
    async def dismiss(ask_id: str, request: Request) -> dict[str, Any]:
        _local_client_only(request)
        return await close(ask_id, "dismissed", {})

    return router
