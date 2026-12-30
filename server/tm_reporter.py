"""Token Monitor task-accounting reporter and historical backfill for Murmur.

Uploads ONLY aggregated usage metadata (date, model, provider, call_type, token counts,
cost, call counts, and honest unreported/possible-billing flags) to Token Monitor Hub
(/api/accounting/ingest with mode="supplement"). Never reads or transmits transcript text.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import sqlite3
import threading
from pathlib import Path
from typing import Any

import requests

MODEL_USAGE_SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS model_usage_events (
    id TEXT PRIMARY KEY,
    ts TEXT NOT NULL,
    date TEXT NOT NULL,
    device TEXT NOT NULL,
    provider TEXT NOT NULL,
    model TEXT NOT NULL,
    call_type TEXT NOT NULL,
    utterance_id TEXT,
    polish_mode TEXT,
    status TEXT NOT NULL DEFAULT 'ok',
    token_status TEXT NOT NULL DEFAULT 'exact',
    billing_possible INTEGER NOT NULL DEFAULT 1,
    prompt_tokens INTEGER NOT NULL DEFAULT 0,
    completion_tokens INTEGER NOT NULL DEFAULT 0,
    total_tokens INTEGER NOT NULL DEFAULT 0,
    prompt_cache_hit_tokens INTEGER NOT NULL DEFAULT 0,
    cost_usd REAL NOT NULL DEFAULT 0.0,
    latency_ms REAL DEFAULT 0.0,
    note TEXT
);
CREATE INDEX IF NOT EXISTS idx_model_usage_date ON model_usage_events(date);
CREATE INDEX IF NOT EXISTS idx_model_usage_ts ON model_usage_events(ts);
CREATE INDEX IF NOT EXISTS idx_model_usage_type ON model_usage_events(call_type);
CREATE INDEX IF NOT EXISTS idx_model_usage_model ON model_usage_events(model);
"""

CALL_TYPE_LABELS: dict[str, str] = {
    "polish": "润色",
    "polish_preview": "润色预览",
    "polish_router": "档位路由",
    "polish_hedge_extra": "Hedge 双发/并发取消",
    "polish_timeout": "润色超时（可能计费）",
    "polish_early_discarded": "实时投机润色（已丢弃）",
    "polish_outline_redo": "长文重写补跑",
    "polish_historical_no_token": "早期润色（未落盘token）",
    "murmur_gatekeeper": "碎碎念守门员",
    "semantic_gate": "语义门控",
    "autolearn_review": "词库自学习复核",
    "chat_completions": "本地代理对话",
}

DEFAULT_SOURCE_LABELS: dict[str, str] = {
    "murmur-mbp": "Murmur 本地润色与路由（MBP · 直连 API）",
    "murmur-asr-cloud": "Murmur 云端润色（VPS · 直连 API）",
    "murmur-local": "Murmur 本地润色与路由（直连 API）",
}


def ensure_model_usage_schema(conn: sqlite3.Connection) -> None:
    conn.executescript(MODEL_USAGE_SCHEMA_SQL)


def load_secret(
    secret_env: str = "TOKEN_MONITOR_SECRET",
    secret_file_env: str = "TOKEN_MONITOR_SECRET_FILE",
    default_file: Path | None = None,
) -> str:
    direct = os.environ.get(secret_env, "").strip()
    if direct:
        return direct
    raw_file = os.environ.get(secret_file_env, "").strip()
    path = Path(raw_file).expanduser() if raw_file else (default_file or Path.home() / ".config/token-monitor/secret")
    try:
        if path.is_file():
            return path.read_text(encoding="utf-8").strip()
    except OSError:
        pass
    return ""


def _valid_iso_date(value: Any) -> str:
    s = str(value or "").strip()[:10]
    if len(s) == 10 and s[4] == "-" and s[7] == "-" and s.replace("-", "").isdigit():
        return s
    return ""


def _table_exists(conn: sqlite3.Connection, name: str) -> bool:
    row = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (name,)
    ).fetchone()
    return row is not None


def _build_device_filter(
    include_devices: tuple[str, ...] | list[str] | None,
    exclude_devices: tuple[str, ...] | list[str] | None,
) -> tuple[str, list[str]]:
    clauses: list[str] = []
    params: list[str] = []
    inc = [str(d).strip() for d in (include_devices or ()) if str(d).strip()]
    exc = [str(d).strip() for d in (exclude_devices or ()) if str(d).strip()]
    if inc:
        ph = ", ".join("?" for _ in inc)
        clauses.append(f"COALESCE(device, '') IN ({ph})")
        params.extend(inc)
    if exc:
        ph = ", ".join("?" for _ in exc)
        clauses.append(f"COALESCE(device, '') NOT IN ({ph})")
        params.extend(exc)
    if not clauses:
        return "", []
    return "WHERE " + " AND ".join(clauses), params


def build_accounting_payload(
    db_path: Path,
    *,
    device_id: str,
    source: str = "murmur-mbp",
    source_label: str | None = None,
    stream_id: str | None = None,
    time_zone: str = "Asia/Shanghai",
    include_devices: tuple[str, ...] | list[str] | None = None,
    exclude_devices: tuple[str, ...] | list[str] | None = None,
) -> dict[str, Any]:
    """Build a Token Monitor supplemental accounting payload from SQLite metadata only."""
    resolved_source_label = source_label or DEFAULT_SOURCE_LABELS.get(source, source)
    resolved_stream_id = (stream_id or source).strip() or "murmur"

    buckets: dict[tuple[str, str, str, str], dict[str, Any]] = {}
    notes_by_key: dict[tuple[str, str, str, str], set[str]] = {}

    def _get_bucket(date_str: str, call_type: str, provider: str, model: str) -> dict[str, Any]:
        key = (date_str, call_type, provider, model)
        b = buckets.get(key)
        if b is None:
            ct_label = CALL_TYPE_LABELS.get(call_type, call_type)
            b = {
                "date": date_str,
                "source": source,
                "sourceLabel": resolved_source_label,
                "taskId": f"{source}:{call_type}",
                "taskLabel": f"{resolved_source_label} · {ct_label}",
                "client": "murmur",
                "provider": provider,
                "model": model,
                "billing": "api_key",
                "inputTokens": 0,
                "outputTokens": 0,
                "cacheReadTokens": 0,
                "cacheWriteTokens": 0,
                "reasoningTokens": 0,
                "totalTokens": 0,
                "costUsd": 0.0,
                "sessions": 0,
                "turns": 0,
                "unreportedTurns": 0,
                "possibleBillingTurns": 0,
            }
            buckets[key] = b
            notes_by_key[key] = set()
        return b

    where_sql, where_params = _build_device_filter(include_devices, exclude_devices)

    if db_path.exists():
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5.0)
        try:
            if _table_exists(conn, "deepseek_usage_events"):
                rows = conn.execute(
                    f"""
                    SELECT date, model, call_type,
                           COALESCE(SUM(prompt_tokens), 0),
                           COALESCE(SUM(completion_tokens), 0),
                           COALESCE(SUM(prompt_cache_hit_tokens), 0),
                           COALESCE(SUM(total_tokens), 0),
                           COALESCE(SUM(cost_usd), 0.0),
                           COUNT(*)
                    FROM deepseek_usage_events
                    {where_sql}
                    GROUP BY date, model, call_type
                    """,
                    where_params,
                ).fetchall()
                for r in rows:
                    date_str = _valid_iso_date(r[0])
                    if not date_str:
                        continue
                    model = str(r[1] or "deepseek-flash").strip() or "deepseek-flash"
                    call_type = str(r[2] or "polish").strip() or "polish"
                    prompt_tok = max(0, int(r[3] or 0))
                    out_tok = max(0, int(r[4] or 0))
                    cache_hit = max(0, int(r[5] or 0))
                    in_tok = max(0, prompt_tok - cache_hit)
                    tot_tok = max(0, int(r[6] or 0)) or (prompt_tok + out_tok)
                    cost_usd = max(0.0, float(r[7] or 0.0))
                    cnt = max(0, int(r[8] or 0))
                    if tot_tok <= 0 and cnt <= 0:
                        continue
                    b = _get_bucket(date_str, call_type, "deepseek-official", model)
                    b["inputTokens"] += in_tok
                    b["outputTokens"] += out_tok
                    b["cacheReadTokens"] += cache_hit
                    b["totalTokens"] += tot_tok
                    b["costUsd"] += cost_usd
                    b["sessions"] += cnt
                    b["turns"] += cnt

            if _table_exists(conn, "model_usage_events"):
                rows = conn.execute(
                    f"""
                    SELECT date, provider, model, call_type, token_status,
                           COALESCE(SUM(prompt_tokens), 0),
                           COALESCE(SUM(completion_tokens), 0),
                           COALESCE(SUM(prompt_cache_hit_tokens), 0),
                           COALESCE(SUM(total_tokens), 0),
                           COALESCE(SUM(cost_usd), 0.0),
                           COALESCE(SUM(CASE WHEN token_status != 'exact' THEN 1 ELSE 0 END), 0),
                           COALESCE(SUM(CASE WHEN token_status != 'exact' AND billing_possible = 1 THEN 1 ELSE 0 END), 0),
                           COUNT(*)
                    FROM model_usage_events
                    {where_sql}
                    GROUP BY date, provider, model, call_type, token_status
                    """,
                    where_params,
                ).fetchall()
                for r in rows:
                    date_str = _valid_iso_date(r[0])
                    if not date_str:
                        continue
                    provider = str(r[1] or "direct-api").strip() or "direct-api"
                    model = str(r[2] or "unknown").strip() or "unknown"
                    call_type = str(r[3] or "model_call").strip() or "model_call"
                    token_status = str(r[4] or "exact").strip()
                    prompt_tok = max(0, int(r[5] or 0))
                    out_tok = max(0, int(r[6] or 0))
                    cache_hit = max(0, int(r[7] or 0))
                    in_tok = max(0, prompt_tok - cache_hit)
                    tot_tok = max(0, int(r[8] or 0)) or (prompt_tok + out_tok)
                    cost_usd = max(0.0, float(r[9] or 0.0))
                    unreported = max(0, int(r[10] or 0))
                    possible_billing = max(0, int(r[11] or 0))
                    cnt = max(0, int(r[12] or 0))
                    if tot_tok <= 0 and cnt <= 0:
                        continue
                    b = _get_bucket(date_str, call_type, provider, model)
                    b["inputTokens"] += in_tok
                    b["outputTokens"] += out_tok
                    b["cacheReadTokens"] += cache_hit
                    b["totalTokens"] += tot_tok
                    b["costUsd"] += cost_usd
                    b["sessions"] += cnt
                    b["turns"] += cnt
                    b["unreportedTurns"] += unreported
                    b["possibleBillingTurns"] += possible_billing
                    key = (date_str, call_type, provider, model)
                    if token_status == "unreported_possible_billing":
                        notes_by_key[key].add("超时或并发取消未返回token，上游可能计费，如实标0不估造")
                    elif token_status == "unreported_historical":
                        notes_by_key[key].add("历史调用未落盘token，按次数回填并如实标0不估造")
                    elif token_status != "exact":
                        notes_by_key[key].add("未返回token明细，如实标0不估造")
        finally:
            conn.close()

    out_rows: list[dict[str, Any]] = []
    for key, b in buckets.items():
        b["costUsd"] = round(float(b["costUsd"]), 6)
        notes = sorted(notes_by_key.get(key) or ())
        if notes:
            b["note"] = "；".join(notes)[:160]
        if b["unreportedTurns"] <= 0:
            b.pop("unreportedTurns", None)
        if b["possibleBillingTurns"] <= 0:
            b.pop("possibleBillingTurns", None)
        out_rows.append(b)

    out_rows.sort(
        key=lambda r: (
            r["date"],
            r["costUsd"],
            r["totalTokens"],
            r["turns"],
        ),
        reverse=True,
    )

    return {
        "version": 1,
        "mode": "supplement",
        "deviceId": device_id,
        "streamId": resolved_stream_id,
        "generatedAt": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
        "timeZone": time_zone,
        "rowCount": len(out_rows),
        "rows": out_rows,
    }


def backfill_historical_usage(
    data_dir: Path,
    db_path: Path,
    *,
    local_devices: tuple[str, ...] = ("macbook-pro", "mac"),
    default_device: str = "macbook-pro",
) -> dict[str, int]:
    """Idempotently backfill historical Murmur model usage into SQLite without reading text."""
    stats = {
        "deepseek_jsonl_imported": 0,
        "legacy_polish_no_token": 0,
        "historical_timeouts": 0,
        "historical_router_calls": 0,
        "historical_hedge_or_dualspec_extra": 0,
        "historical_gatekeeper_calls": 0,
    }
    conn = sqlite3.connect(db_path, timeout=15.0)
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA busy_timeout=15000;")
    try:
        ensure_model_usage_schema(conn)
        local_set = {d.strip() for d in local_devices if d.strip()}

        # 1. Backfill deepseek-usage.jsonl -> deepseek_usage_events
        usage_jsonl = data_dir / "deepseek-usage.jsonl"
        if usage_jsonl.is_file() and _table_exists(conn, "deepseek_usage_events"):
            with usage_jsonl.open("r", encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        ev = json.loads(line)
                    except Exception:
                        continue
                    ev_id = str(ev.get("id") or "").strip()
                    ev_dev = str(ev.get("device") or default_device).strip()
                    ev_date = _valid_iso_date(ev.get("date") or ev.get("ts"))
                    if not ev_id or not ev_date:
                        continue
                    if local_set and ev_dev not in local_set:
                        continue
                    cur = conn.execute(
                        """
                        INSERT OR IGNORE INTO deepseek_usage_events (
                            id, ts, date, device, call_type, utterance_id, model, polish_mode,
                            pricing_tier, prompt_tokens, completion_tokens, total_tokens,
                            prompt_cache_hit_tokens, prompt_cache_miss_tokens,
                            cost_cny, cost_usd, latency_ms
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            ev_id,
                            str(ev.get("ts") or f"{ev_date}T00:00:00+08:00"),
                            ev_date,
                            ev_dev,
                            str(ev.get("call_type") or "polish"),
                            ev.get("utterance_id"),
                            str(ev.get("model") or "deepseek-flash"),
                            ev.get("polish_mode"),
                            str(ev.get("pricing_tier") or "off_peak"),
                            int(ev.get("prompt_tokens") or 0),
                            int(ev.get("completion_tokens") or 0),
                            int(ev.get("total_tokens") or 0),
                            int(ev.get("prompt_cache_hit_tokens") or 0),
                            int(ev.get("prompt_cache_miss_tokens") or 0),
                            float(ev.get("cost_cny") or 0.0),
                            float(ev.get("cost_usd") or 0.0),
                            float(ev.get("latency_ms") or 0.0),
                        ),
                    )
                    if cur.rowcount > 0:
                        stats["deepseek_jsonl_imported"] += 1

        ds_utt_counts: dict[str, int] = {}
        if _table_exists(conn, "deepseek_usage_events"):
            for uid, cnt in conn.execute(
                "SELECT utterance_id, COUNT(*) FROM deepseek_usage_events WHERE utterance_id IS NOT NULL GROUP BY utterance_id"
            ):
                ds_utt_counts[str(uid)] = int(cnt or 0)

        # 2. Backfill personal_utterances that called DeepSeek without token records (pre-logging or timeout)
        if _table_exists(conn, "personal_utterances") and local_set:
            placeholders = ", ".join("?" for _ in local_set)
            rows = conn.execute(
                f"""
                SELECT id, ts, device, polish_model, polish_mode, polish_ms, polish_error, total_tokens
                FROM personal_utterances
                WHERE device IN ({placeholders})
                  AND COALESCE(polish_ms, 0) > 0
                  AND COALESCE(total_tokens, 0) = 0
                """,
                list(local_set),
            ).fetchall()
            for uid, ts, dev, model, p_mode, p_ms, p_err, _tot in rows:
                uid_s = str(uid or "").strip()
                date_str = _valid_iso_date(ts)
                if not uid_s or not date_str:
                    continue
                err_s = str(p_err or "").strip()
                if err_s.startswith("no_api_key"):
                    continue
                model_s = str(model or "deepseek-flash").strip() or "deepseek-flash"
                if err_s:
                    cur = conn.execute(
                        """
                        INSERT OR IGNORE INTO model_usage_events (
                            id, ts, date, device, provider, model, call_type, utterance_id,
                            polish_mode, status, token_status, billing_possible,
                            prompt_tokens, completion_tokens, total_tokens, prompt_cache_hit_tokens,
                            cost_usd, latency_ms, note
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 0, 0, 0.0, ?, ?)
                        """,
                        (
                            f"hist_ds_err_{uid_s}",
                            str(ts),
                            date_str,
                            str(dev or default_device),
                            "deepseek-official",
                            model_s,
                            "polish_timeout",
                            uid_s,
                            p_mode,
                            "timeout_or_error",
                            "unreported_possible_billing",
                            1,
                            float(p_ms or 0.0),
                            "historical_polish_error_possible_billing",
                        ),
                    )
                    if cur.rowcount > 0:
                        stats["historical_timeouts"] += 1
                elif ds_utt_counts.get(uid_s, 0) == 0:
                    cur = conn.execute(
                        """
                        INSERT OR IGNORE INTO model_usage_events (
                            id, ts, date, device, provider, model, call_type, utterance_id,
                            polish_mode, status, token_status, billing_possible,
                            prompt_tokens, completion_tokens, total_tokens, prompt_cache_hit_tokens,
                            cost_usd, latency_ms, note
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 0, 0, 0.0, ?, ?)
                        """,
                        (
                            f"hist_ds_legacy_{uid_s}",
                            str(ts),
                            date_str,
                            str(dev or default_device),
                            "deepseek-official",
                            model_s,
                            "polish_historical_no_token",
                            uid_s,
                            p_mode,
                            "ok",
                            "unreported_historical",
                            1,
                            float(p_ms or 0.0),
                            "pre_token_logging_era",
                        ),
                    )
                    if cur.rowcount > 0:
                        stats["legacy_polish_no_token"] += 1

        # 3. Backfill router / hedge / dual-spec metadata from sessions/*.jsonl
        sessions_dir = data_dir / "sessions"
        if sessions_dir.is_dir():
            for jf in sorted(sessions_dir.glob("*.jsonl")):
                with jf.open("r", encoding="utf-8") as f:
                    for line in f:
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            obj = json.loads(line)
                        except Exception:
                            continue
                        dev = str(obj.get("device") or default_device).strip()
                        if local_set and dev not in local_set:
                            continue
                        uid_s = str(obj.get("id") or "").strip()
                        ts = str(obj.get("ts") or "")
                        date_str = _valid_iso_date(ts)
                        if not uid_s or not date_str:
                            continue
                        ps = obj.get("polish_signals")
                        if not isinstance(ps, dict):
                            continue

                        rt = ps.get("router")
                        if isinstance(rt, dict):
                            engine = str(rt.get("engine") or "").strip()
                            rt_err = str(rt.get("error") or "").strip()
                            if engine == "gemini-decision-2" or (rt_err and rt_err != "no_decision_key"):
                                tok_st = "unreported_possible_billing" if rt_err else "unreported_historical"
                                status_s = "timeout" if "timeout" in rt_err.lower() else ("error" if rt_err else "ok")
                                cur = conn.execute(
                                    """
                                    INSERT OR IGNORE INTO model_usage_events (
                                        id, ts, date, device, provider, model, call_type, utterance_id,
                                        polish_mode, status, token_status, billing_possible,
                                        prompt_tokens, completion_tokens, total_tokens, prompt_cache_hit_tokens,
                                        cost_usd, latency_ms, note
                                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 0, 0, 0.0, ?, ?)
                                    """,
                                    (
                                        f"hist_router_{uid_s}",
                                        ts,
                                        date_str,
                                        dev,
                                        "google-ai-studio",
                                        engine or "gemini-decision-2",
                                        "polish_router",
                                        uid_s,
                                        str(rt.get("final") or ""),
                                        status_s,
                                        tok_st,
                                        1,
                                        float(rt.get("ms") or 0.0),
                                        "historical_router_no_token",
                                    ),
                                )
                                if cur.rowcount > 0:
                                    stats["historical_router_calls"] += 1

                            speculated = rt.get("speculated")
                            if isinstance(speculated, list) and len(speculated) > 1:
                                logged_cnt = ds_utt_counts.get(uid_s, 0)
                                err_already = 1 if obj.get("polish_error") else 0
                                missing_branches = max(0, len(speculated) - logged_cnt - err_already)
                                for idx in range(missing_branches):
                                    cur = conn.execute(
                                        """
                                        INSERT OR IGNORE INTO model_usage_events (
                                            id, ts, date, device, provider, model, call_type, utterance_id,
                                            polish_mode, status, token_status, billing_possible,
                                            prompt_tokens, completion_tokens, total_tokens, prompt_cache_hit_tokens,
                                            cost_usd, latency_ms, note
                                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 0, 0, 0.0, 0.0, ?)
                                        """,
                                        (
                                            f"hist_dualspec_{uid_s}_{idx}",
                                            ts,
                                            date_str,
                                            dev,
                                            "deepseek-official",
                                            str(obj.get("polish_model") or "deepseek-flash"),
                                            "polish_hedge_extra",
                                            uid_s,
                                            str(speculated[min(idx + 1, len(speculated) - 1)]),
                                            "cancelled_dual_spec",
                                            "unreported_possible_billing",
                                            1,
                                            "historical_dual_spec_cancelled_branch",
                                        ),
                                    )
                                    if cur.rowcount > 0:
                                        stats["historical_hedge_or_dualspec_extra"] += 1

                        if ps.get("hedged"):
                            cur = conn.execute(
                                """
                                INSERT OR IGNORE INTO model_usage_events (
                                    id, ts, date, device, provider, model, call_type, utterance_id,
                                    polish_mode, status, token_status, billing_possible,
                                    prompt_tokens, completion_tokens, total_tokens, prompt_cache_hit_tokens,
                                    cost_usd, latency_ms, note
                                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 0, 0, 0.0, 0.0, ?)
                                """,
                                (
                                    f"hist_hedge_{uid_s}",
                                    ts,
                                    date_str,
                                    dev,
                                    "deepseek-official",
                                    str(obj.get("polish_model") or "deepseek-flash"),
                                    "polish_hedge_extra",
                                    uid_s,
                                    str(obj.get("polish_mode") or ""),
                                    "hedged_extra_attempt",
                                    "unreported_possible_billing",
                                    1,
                                    "historical_hedge_dual_send_extra_branch",
                                ),
                            )
                            if cur.rowcount > 0:
                                stats["historical_hedge_or_dualspec_extra"] += 1

        # 4. Backfill gatekeeper_decisions.jsonl (gemini-decision-2 calls only)
        gk_path = data_dir / "gatekeeper_decisions.jsonl"
        if gk_path.is_file():
            with gk_path.open("r", encoding="utf-8") as f:
                for idx, line in enumerate(f):
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        obj = json.loads(line)
                    except Exception:
                        continue
                    engine = str(obj.get("engine") or "").strip()
                    if engine != "gemini-decision-2":
                        continue
                    ts = str(obj.get("ts") or "")
                    date_str = _valid_iso_date(ts)
                    if not date_str:
                        continue
                    lat = float(obj.get("latency_ms") or 0.0)
                    digest = hashlib.sha1(f"{ts}|{engine}|{lat}|{idx}".encode("utf-8")).hexdigest()[:12]
                    cur = conn.execute(
                        """
                        INSERT OR IGNORE INTO model_usage_events (
                            id, ts, date, device, provider, model, call_type, utterance_id,
                            polish_mode, status, token_status, billing_possible,
                            prompt_tokens, completion_tokens, total_tokens, prompt_cache_hit_tokens,
                            cost_usd, latency_ms, note
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, NULL, NULL, 'ok', 'unreported_historical', 1, 0, 0, 0, 0, 0.0, ?, ?)
                        """,
                        (
                            f"hist_gk_{digest}",
                            ts,
                            date_str,
                            default_device,
                            "google-ai-studio",
                            engine,
                            "murmur_gatekeeper",
                            lat,
                            "historical_gatekeeper_no_token",
                        ),
                    )
                    if cur.rowcount > 0:
                        stats["historical_gatekeeper_calls"] += 1

        conn.commit()
    finally:
        conn.close()
    return stats


class TokenMonitorReporter:
    """Non-blocking debounced uploader pushing Murmur usage metadata to Token Monitor Hub."""

    def __init__(
        self,
        db_path: Path,
        *,
        hub_url: str | None = None,
        secret: str | None = None,
        device_id: str | None = None,
        source: str | None = None,
        stream_id: str | None = None,
        include_devices: tuple[str, ...] | None = None,
        exclude_devices: tuple[str, ...] | None = None,
        debounce_sec: float = 2.0,
        periodic_sec: float = 600.0,
        timeout_sec: float = 8.0,
    ) -> None:
        self.db_path = Path(db_path)
        self.hub_url = (hub_url if hub_url is not None else os.environ.get("TOKEN_MONITOR_HUB_URL", "")).strip().rstrip("/")
        self._explicit_secret = secret
        self.device_id = (device_id or os.environ.get("TOKEN_MONITOR_DEVICE_ID", "")).strip() or "joyes-macbook-pro-local"
        self.source = (source or os.environ.get("TOKEN_MONITOR_SOURCE", "")).strip() or "murmur-mbp"
        self.stream_id = (stream_id or os.environ.get("TOKEN_MONITOR_STREAM_ID", "")).strip() or self.source
        self.include_devices = include_devices
        self.exclude_devices = exclude_devices
        self.debounce_sec = max(0.2, float(debounce_sec))
        self.periodic_sec = max(30.0, float(periodic_sec))
        self.timeout_sec = max(1.0, float(timeout_sec))

        self._lock = threading.Lock()
        self._timer: threading.Timer | None = None
        self._stop_event = threading.Event()
        self._started = False
        self._last_ok_at: str = ""
        self._last_error: str = ""

    def _resolve_secret(self) -> str:
        if self._explicit_secret is not None:
            return self._explicit_secret.strip()
        return load_secret()

    @property
    def enabled(self) -> bool:
        return bool(self.hub_url and self._resolve_secret())

    def sync_now(self) -> dict[str, Any]:
        if not self.hub_url:
            return {"ok": False, "skipped": "no_hub_url"}
        secret = self._resolve_secret()
        if not secret:
            return {"ok": False, "skipped": "no_secret"}
        payload = build_accounting_payload(
            self.db_path,
            device_id=self.device_id,
            source=self.source,
            stream_id=self.stream_id,
            include_devices=self.include_devices,
            exclude_devices=self.exclude_devices,
        )
        try:
            resp = requests.post(
                f"{self.hub_url}/api/accounting/ingest",
                json=payload,
                headers={
                    "Content-Type": "application/json",
                    "Authorization": f"Bearer {secret}",
                },
                timeout=self.timeout_sec,
            )
            if resp.status_code != 200:
                err = f"HTTP {resp.status_code}: {resp.text[:160]}"
                with self._lock:
                    self._last_error = err
                print(f"[token-monitor] sync warn: {err}", flush=True)
                return {"ok": False, "error": err, "rowCount": payload["rowCount"]}
            data = resp.json()
            with self._lock:
                self._last_ok_at = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
                self._last_error = ""
            return {"ok": True, **data}
        except Exception as exc:
            err = str(exc)[:160]
            with self._lock:
                self._last_error = err
            print(f"[token-monitor] sync warn: {err}", flush=True)
            return {"ok": False, "error": err, "rowCount": payload["rowCount"]}

    def notify(self) -> None:
        if not self.enabled or self._stop_event.is_set():
            return
        with self._lock:
            if self._timer is not None:
                self._timer.cancel()
            t = threading.Timer(self.debounce_sec, self._run_debounced)
            t.daemon = True
            self._timer = t
            t.start()

    def _run_debounced(self) -> None:
        with self._lock:
            self._timer = None
        if not self._stop_event.is_set():
            self.sync_now()

    def start(self) -> None:
        with self._lock:
            if self._started or not self.enabled:
                return
            self._started = True

        def _loop() -> None:
            self.sync_now()
            while not self._stop_event.wait(self.periodic_sec):
                self.sync_now()

        threading.Thread(target=_loop, name="tm-accounting-sync", daemon=True).start()

    def stop(self) -> None:
        self._stop_event.set()
        with self._lock:
            if self._timer is not None:
                self._timer.cancel()
                self._timer = None

    def status(self) -> dict[str, Any]:
        with self._lock:
            return {
                "enabled": self.enabled,
                "hub_url": self.hub_url if self.enabled else "",
                "device_id": self.device_id,
                "source": self.source,
                "last_ok_at": self._last_ok_at,
                "last_error": self._last_error,
            }


def _main() -> None:
    parser = argparse.ArgumentParser(description="Backfill and sync Murmur usage to Token Monitor.")
    parser.add_argument("--data-dir", default=os.environ.get("PERSONAL_INPUT_DIR", str(Path.home() / "personal-input")))
    parser.add_argument("--db-path", default="")
    parser.add_argument("--device-id", default=os.environ.get("TOKEN_MONITOR_DEVICE_ID", "joyes-macbook-pro-local"))
    parser.add_argument("--source", default=os.environ.get("TOKEN_MONITOR_SOURCE", "murmur-mbp"))
    parser.add_argument("--hub-url", default=os.environ.get("TOKEN_MONITOR_HUB_URL", "https://tm.joyehuang.dev"))
    parser.add_argument("--local-devices", default="macbook-pro,mac")
    parser.add_argument("--backfill", action="store_true", help="Run idempotent historical backfill into SQLite")
    parser.add_argument("--sync", action="store_true", help="Upload aggregated usage metadata to Token Monitor Hub")
    parser.add_argument("--dry-run", action="store_true", help="Print payload summary without uploading")
    args = parser.parse_args()

    data_dir = Path(args.data_dir).expanduser()
    db_path = Path(args.db_path).expanduser() if args.db_path else (data_dir / "personal-input.sqlite")
    local_devs = tuple(d.strip() for d in args.local_devices.split(",") if d.strip())

    if args.backfill:
        bf = backfill_historical_usage(
            data_dir, db_path, local_devices=local_devs, default_device=local_devs[0] if local_devs else "macbook-pro"
        )
        print("backfill:", json.dumps(bf, ensure_ascii=False))

    payload = build_accounting_payload(
        db_path,
        device_id=args.device_id,
        source=args.source,
        stream_id=args.source,
        include_devices=local_devs or None,
    )
    if args.dry_run:
        tot_tok = sum(r["totalTokens"] for r in payload["rows"])
        tot_usd = round(sum(r["costUsd"] for r in payload["rows"]), 6)
        tot_turns = sum(r["turns"] for r in payload["rows"])
        tot_unrep = sum(r.get("unreportedTurns", 0) for r in payload["rows"])
        print(json.dumps({
            "dry_run": True,
            "deviceId": payload["deviceId"],
            "streamId": payload["streamId"],
            "rowCount": payload["rowCount"],
            "totalTokens": tot_tok,
            "costUsd": tot_usd,
            "turns": tot_turns,
            "unreportedTurns": tot_unrep,
            "sampleRows": payload["rows"][:5],
        }, ensure_ascii=False, indent=2))
        return

    if args.sync:
        reporter = TokenMonitorReporter(
            db_path,
            hub_url=args.hub_url,
            device_id=args.device_id,
            source=args.source,
            stream_id=args.source,
            include_devices=local_devs or None,
        )
        res = reporter.sync_now()
        print("sync:", json.dumps(res, ensure_ascii=False))


if __name__ == "__main__":
    _main()
