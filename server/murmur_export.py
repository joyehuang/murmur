from __future__ import annotations

import datetime as dt
import json
import os
import subprocess
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Callable
from urllib.parse import urlparse

import requests
from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

VALID_MARKDOWN_FILE_MODES = ("daily", "single")
VALID_HANDOFF_TRANSPORTS = ("ssh", "local_cli")


def _clean_str(val: Any) -> str:
    return str(val or "").strip()


def _parse_bool_flag(val: Any, default: bool = False) -> bool:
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


def _mask_secret(secret: str) -> str:
    s = secret.strip()
    if not s:
        return ""
    if len(s) <= 4:
        return "•" * len(s)
    return "••••" + s[-4:]


def _validate_http_url(url: str) -> str:
    cleaned = url.strip()
    if not cleaned:
        return ""
    parsed = urlparse(cleaned)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise ValueError("Webhook URL must start with http:// or https:// and include a host")
    return cleaned


def _sanitize_headers(raw_headers: Any) -> dict[str, str]:
    if raw_headers is None:
        return {}
    if not isinstance(raw_headers, dict):
        raise ValueError("webhook.headers must be a JSON object of key/value strings")
    cleaned: dict[str, str] = {}
    for k, v in raw_headers.items():
        key = str(k or "").strip()
        val = str(v or "").strip()
        if not key:
            continue
        if any(ch in key for ch in ("\r", "\n", ":")) or any(ch in val for ch in ("\r", "\n")):
            raise ValueError(f"Invalid header name or value: {key!r}")
        cleaned[key] = val
    return cleaned


def resolve_ssh_key(explicit_key: str = "", *, env: dict[str, str] | None = None) -> Path | None:
    environ = os.environ if env is None else env
    candidates: list[Path] = []
    for raw in (
        explicit_key.strip(),
        _clean_str(environ.get("HANDOFF_SSH_KEY")),
        _clean_str(environ.get("JOJO_SSH_KEY")),
    ):
        if raw:
            candidates.append(Path(raw).expanduser())
    ssh_dir = Path.home() / ".ssh"
    candidates.extend(
        [
            ssh_dir / "id_ed25519",
        ]
    )
    for cand in candidates:
        if cand.is_file():
            return cand
    return None


def _parse_local_datetime(ts_str: str | None) -> dt.datetime:
    if ts_str:
        try:
            parsed = dt.datetime.fromisoformat(ts_str.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=dt.datetime.now().astimezone().tzinfo)
            return parsed.astimezone()
        except Exception:
            pass
    return dt.datetime.now().astimezone()


def format_murmur_markdown_entry(murmur: dict[str, Any], *, file_mode: str = "daily") -> tuple[str, str, str]:
    """Returns (filename, file_header, entry_markdown) for a murmur."""
    local_dt = _parse_local_datetime(murmur.get("ts"))
    date_str = _clean_str(murmur.get("date")) or local_dt.strftime("%Y-%m-%d")
    time_hhmm = local_dt.strftime("%H:%M")
    tag = _clean_str(murmur.get("tag")) or "日常"
    text = _clean_str(murmur.get("polished_text")) or _clean_str(murmur.get("raw_verbatim"))
    murmur_id = _clean_str(murmur.get("id"))
    device = _clean_str(murmur.get("device")) or "mac"

    if file_mode == "single":
        filename = "murmurs.md"
        header = "# Murmurs\n\n"
        heading = f"## {date_str} {time_hhmm} · #{tag}"
    else:
        filename = f"{date_str}.md"
        header = f"# {date_str}\n\n"
        heading = f"## {time_hhmm} · #{tag}"

    meta_parts = [f"murmur_id: {murmur_id}"] if murmur_id else []
    if device:
        meta_parts.append(f"device: {device}")
    meta_comment = f"<!-- {' | '.join(meta_parts)} -->" if meta_parts else ""

    lines = [heading, "", text]
    for label, key in (("选中", "selection"), ("剪贴板", "clipboard")):
        context = _clean_str(murmur.get(key))
        if context:
            lines.extend(["", f"> **{label}**", *(f"> {line}".rstrip() for line in context.splitlines())])
    if meta_comment:
        lines.extend(["", meta_comment])
    entry = "\n".join(lines) + "\n\n"
    return filename, header, entry


def build_webhook_payload(
    murmur: dict[str, Any],
    *,
    event: str = "murmur.created",
    default_device: str = "mac",
    override_text: str | None = None,
    override_tag: str | None = None,
    test: bool = False,
) -> dict[str, Any]:
    text = _clean_str(override_text) or _clean_str(murmur.get("polished_text")) or _clean_str(murmur.get("raw_verbatim"))
    tag = _clean_str(override_tag) or _clean_str(murmur.get("tag")) or "日常"
    created_at = _clean_str(murmur.get("ts")) or dt.datetime.now().astimezone().isoformat(timespec="seconds")
    payload: dict[str, Any] = {
        "id": _clean_str(murmur.get("id")),
        "text": text,
        "created_at": created_at,
        "device": _clean_str(murmur.get("device")) or default_device,
        "tag": tag,
        "tags": murmur.get("tags") if isinstance(murmur.get("tags"), list) else [tag],
        "source": _clean_str(murmur.get("source")) or "text",
        "active_app": _clean_str(murmur.get("active_app")),
        "event": event,
        **{k: murmur[k] for k in ("selection", "clipboard") if murmur.get(k)},
    }
    if test:
        payload["test"] = True
    return payload


def build_webhook_headers(bearer_token: str = "", custom_headers: dict[str, str] | None = None) -> dict[str, str]:
    headers: dict[str, str] = {
        "Content-Type": "application/json; charset=utf-8",
        "User-Agent": "Murmur-Server/1.0",
    }
    if custom_headers:
        for k, v in custom_headers.items():
            headers[k] = v
    has_auth = any(k.lower() == "authorization" for k in headers)
    token = bearer_token.strip()
    if token and not has_auth:
        headers["Authorization"] = f"Bearer {token}"
    return headers


class HandoffClient:
    """Delivers murmurs to an agent via passwordless SSH, local CLI command, or webhook fallback."""

    def __init__(
        self,
        *,
        outbox_path: Path,
        murmur_store: Any = None,
        config_provider: Callable[[], dict[str, Any]] | None = None,
        webhook_sender: Callable[[dict[str, Any], str, str | None, str | None], dict[str, Any]] | None = None,
        ssh_host: str | None = None,
        ssh_key: str | None = None,
        remote_cmd: str | None = None,
        local_cmd: str | None = None,
        transport: str | None = None,
        control_dir: Path | None = None,
        env: dict[str, str] | None = None,
    ) -> None:
        self._env = os.environ if env is None else env
        self._explicit_ssh_host = ssh_host
        self._explicit_ssh_key = ssh_key
        self._explicit_remote_cmd = remote_cmd
        self._explicit_local_cmd = local_cmd
        self._explicit_transport = transport
        self.control_dir = control_dir or Path(
            _clean_str(self._env.get("HANDOFF_SSH_CONTROL_DIR"))
            or _clean_str(self._env.get("JOJO_SSH_CONTROL_DIR"))
            or str(Path.home() / ".ssh" / "cm")
        )
        self.outbox_path = Path(outbox_path)
        self._murmur_store = murmur_store
        self._config_provider = config_provider
        self._webhook_sender = webhook_sender
        self._outbox_lock = threading.Lock()
        self._prewarmed_host = ""
        self._maybe_prewarm()

    def _effective_settings(self) -> dict[str, Any]:
        cfg = self._config_provider() if self._config_provider else {}
        hcfg = cfg.get("handoff") if isinstance(cfg, dict) and isinstance(cfg.get("handoff"), dict) else {}
        wcfg = cfg.get("webhook") if isinstance(cfg, dict) and isinstance(cfg.get("webhook"), dict) else {}

        env_ssh_host = _clean_str(self._env.get("HANDOFF_SSH_HOST")) or _clean_str(self._env.get("JOJO_SSH_HOST"))
        env_ssh_cmd = _clean_str(self._env.get("HANDOFF_COMMAND")) or _clean_str(self._env.get("JOJO_REMOTE_INGEST_CMD"))
        env_local_cmd = _clean_str(self._env.get("HANDOFF_LOCAL_COMMAND"))

        stored_ssh_host = _clean_str(hcfg.get("ssh_host"))
        stored_ssh_key = _clean_str(hcfg.get("ssh_key"))
        stored_ssh_cmd = _clean_str(hcfg.get("ssh_command"))
        stored_local_cmd = _clean_str(hcfg.get("local_command"))
        stored_transport = _clean_str(hcfg.get("transport"))

        ssh_host = (
            _clean_str(self._explicit_ssh_host)
            if self._explicit_ssh_host is not None
            else (stored_ssh_host or env_ssh_host)
        )
        ssh_cmd = (
            _clean_str(self._explicit_remote_cmd)
            if self._explicit_remote_cmd is not None
            else (stored_ssh_cmd or env_ssh_cmd)
        )
        local_cmd = (
            _clean_str(self._explicit_local_cmd)
            if self._explicit_local_cmd is not None
            else (stored_local_cmd or env_local_cmd)
        )
        ssh_key_path = resolve_ssh_key(
            self._explicit_ssh_key if self._explicit_ssh_key is not None else stored_ssh_key,
            env=self._env,
        )

        ssh_ready = bool(ssh_host and ssh_cmd and ssh_key_path)
        local_ready = bool(local_cmd)
        webhook_ready = bool(wcfg.get("enabled") and _clean_str(wcfg.get("url")))

        preferred_transport = (
            _clean_str(self._explicit_transport)
            if self._explicit_transport is not None
            else (stored_transport or ("local_cli" if local_ready and not ssh_ready else "ssh"))
        )
        if preferred_transport not in VALID_HANDOFF_TRANSPORTS:
            preferred_transport = "ssh"

        active_transport = "none"
        if preferred_transport == "local_cli" and local_ready:
            active_transport = "local_cli"
        elif preferred_transport == "ssh" and ssh_ready:
            active_transport = "ssh"
        elif ssh_ready:
            active_transport = "ssh"
        elif local_ready:
            active_transport = "local_cli"

        source = "none"
        if active_transport == "ssh":
            source = "settings" if (stored_ssh_host or stored_ssh_cmd or stored_ssh_key) else "env"
        elif active_transport == "local_cli":
            source = "settings" if stored_local_cmd else "env"

        return {
            "ssh_host": ssh_host,
            "ssh_command": ssh_cmd,
            "ssh_key_path": ssh_key_path,
            "local_command": local_cmd,
            "preferred_transport": preferred_transport,
            "active_transport": active_transport,
            "ssh_ready": ssh_ready,
            "local_ready": local_ready,
            "webhook_ready": webhook_ready,
            "env_ssh_active": bool(env_ssh_host and env_ssh_cmd and ssh_key_path and not stored_ssh_host and not stored_ssh_cmd),
            "source": source,
        }

    def _maybe_prewarm(self) -> None:
        eff = self._effective_settings()
        if eff["active_transport"] == "ssh" and eff["ssh_host"] and eff["ssh_host"] != self._prewarmed_host:
            self._prewarmed_host = eff["ssh_host"]
            threading.Thread(
                target=self._prewarm_control_master,
                args=(eff["ssh_host"], eff["ssh_key_path"]),
                daemon=True,
            ).start()

    @property
    def configured(self) -> bool:
        return self._effective_settings()["active_transport"] != "none"

    @property
    def can_handoff(self) -> bool:
        eff = self._effective_settings()
        return eff["active_transport"] != "none" or eff["webhook_ready"]

    def summary(self) -> dict[str, Any]:
        eff = self._effective_settings()
        return {
            "configured": eff["active_transport"] != "none",
            "can_handoff": eff["active_transport"] != "none" or eff["webhook_ready"],
            "transport": eff["active_transport"],
            "source": eff["source"],
            "env_ssh_active": eff["env_ssh_active"],
            "ssh_host": eff["ssh_host"],
            "ssh_command": eff["ssh_command"],
            "ssh_key_resolved": eff["ssh_key_path"] is not None,
            "local_command": eff["local_command"],
        }

    def _base_ssh_cmd(self, ssh_host: str, key: Path | None, connect_timeout: int = 5) -> list[str]:
        if key is None:
            raise RuntimeError("No SSH private key found for the handoff")
        self.control_dir.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.control_dir, 0o700)
        except OSError:
            pass
        ctrl_path = str(self.control_dir / "%r@%h:%p")
        return [
            "/usr/bin/ssh",
            "-i",
            str(key),
            "-o",
            "IdentitiesOnly=yes",
            "-o",
            "BatchMode=yes",
            "-o",
            "StrictHostKeyChecking=accept-new",
            "-o",
            f"ConnectTimeout={connect_timeout}",
            "-o",
            "ServerAliveInterval=10",
            "-o",
            "ServerAliveCountMax=2",
            "-o",
            "ControlMaster=auto",
            "-o",
            f"ControlPath={ctrl_path}",
            "-o",
            "ControlPersist=30m",
            ssh_host,
        ]

    def _reset_control_socket(self, ssh_host: str) -> None:
        try:
            if self.control_dir.exists() and ssh_host:
                host_part = ssh_host.split("@")[-1]
                for sock in self.control_dir.glob(f"*{host_part}*"):
                    try:
                        sock.unlink()
                    except OSError:
                        pass
        except Exception:
            pass

    def _prewarm_control_master(self, ssh_host: str, key: Path | None) -> None:
        try:
            cmd = self._base_ssh_cmd(ssh_host, key, connect_timeout=5) + ["true"]
            subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        except Exception as exc:
            print(f"[handoff] prewarm skipped: {str(exc)[:120]}", flush=True)

    def _append_outbox(self, entry: dict[str, Any]) -> None:
        with self._outbox_lock:
            self.outbox_path.parent.mkdir(parents=True, exist_ok=True)
            with open(self.outbox_path, "a", encoding="utf-8") as f:
                f.write(json.dumps(entry, ensure_ascii=False) + "\n")

    def deliver_remote(
        self,
        payload: dict[str, Any],
        timeout_s: float = 12.0,
        *,
        ssh_host: str | None = None,
        ssh_key: Path | None = None,
        remote_cmd: str | None = None,
    ) -> dict[str, Any]:
        eff = self._effective_settings()
        host = ssh_host if ssh_host is not None else eff["ssh_host"]
        key = ssh_key if ssh_key is not None else eff["ssh_key_path"]
        rcmd = remote_cmd if remote_cmd is not None else eff["ssh_command"]
        if not host or not rcmd:
            raise RuntimeError("SSH handoff requires ssh_host and ssh_command")
        cmd = self._base_ssh_cmd(host, key, connect_timeout=5) + [rcmd]
        proc = subprocess.run(
            cmd,
            input=json.dumps(payload, ensure_ascii=False),
            capture_output=True,
            text=True,
            timeout=timeout_s,
        )
        stdout = (proc.stdout or "").strip()
        stderr = (proc.stderr or "").strip()
        if proc.returncode != 0:
            raise RuntimeError(f"ssh_rc={proc.returncode}: {(stderr or stdout)[:180]}")
        try:
            receipt = json.loads(stdout.splitlines()[-1]) if stdout else {}
        except Exception as exc:
            raise RuntimeError(f"invalid_remote_json: {exc}")
        if not isinstance(receipt, dict) or not receipt.get("ok"):
            raise RuntimeError(f"remote_rejected: {receipt}")
        return receipt

    def deliver_local_cli(
        self,
        payload: dict[str, Any],
        timeout_s: float = 12.0,
        *,
        local_cmd: str | None = None,
    ) -> dict[str, Any]:
        eff = self._effective_settings()
        cmd_str = _clean_str(local_cmd) if local_cmd is not None else eff["local_command"]
        if not cmd_str:
            raise RuntimeError("Local CLI handoff requires local_command")
        proc = subprocess.run(
            ["/bin/sh", "-c", cmd_str],
            input=json.dumps(payload, ensure_ascii=False),
            capture_output=True,
            text=True,
            timeout=timeout_s,
        )
        stdout = (proc.stdout or "").strip()
        stderr = (proc.stderr or "").strip()
        if proc.returncode != 0:
            raise RuntimeError(f"cli_rc={proc.returncode}: {(stderr or stdout)[:180]}")
        if stdout:
            try:
                parsed = json.loads(stdout.splitlines()[-1])
                if isinstance(parsed, dict):
                    if parsed.get("ok") is False:
                        raise RuntimeError(f"cli_rejected: {parsed}")
                    return {"ok": True, **parsed}
            except json.JSONDecodeError:
                pass
        return {"ok": True, "stdout": stdout[:400]}

    def handoff_murmur(
        self,
        murmur: dict[str, Any],
        *,
        target: str = "agent",
        client_name: str = "Murmur",
        client_id: str | None = None,
        override_text: str | None = None,
        override_tag: str | None = None,
        dry_run: bool = False,
        notify_telegram: bool = True,
        wait_budget_s: float = 2.8,
        device_name: str = "mac",
    ) -> dict[str, Any]:
        eff = self._effective_settings()
        active_transport = eff["active_transport"]

        # Fallback to webhook if neither SSH nor local CLI is configured
        if active_transport == "none" and eff["webhook_ready"] and self._webhook_sender is not None:
            synced_at = dt.datetime.now().astimezone().isoformat(timespec="seconds")
            murmur_id = str(murmur["id"])
            res = self._webhook_sender(murmur, "murmur.handoff", override_text, override_tag)
            if not res.get("ok"):
                raise RuntimeError(res.get("error") or f"webhook_status={res.get('status_code')}")
            updated = murmur
            if not dry_run and self._murmur_store is not None:
                updated = self._murmur_store.update_murmur_meta(
                    murmur_id,
                    {
                        "pa_status": "synced",
                        "pa_target": target,
                        "pa_synced_at": synced_at,
                        "pa_handoff": {
                            "channel": "webhook",
                            "delivery_state": "delivered",
                            "target": target,
                            "client": client_name,
                            "synced_at": synced_at,
                            "status_code": res.get("status_code"),
                            "latency_ms": res.get("latency_ms"),
                        },
                    },
                ) or murmur
            return {
                "ok": True,
                "id": murmur_id,
                "target": target,
                "pa_status": "synced" if not dry_run else (murmur.get("pa_status") or "pending"),
                "delivery_state": "delivered",
                "channel": "webhook",
                "synced_at": synced_at,
                "latency_ms": res.get("latency_ms"),
                "dry_run": dry_run,
                "item": updated,
            }

        if active_transport == "none":
            raise RuntimeError("Handoff is not configured (SSH, Local CLI, or Webhook)")

        murmur_id = str(murmur["id"])
        meta = murmur.get("meta") if isinstance(murmur.get("meta"), dict) else {}
        resolved_client_id = client_id or meta.get("client_id")
        text = (override_text or murmur.get("polished_text") or murmur.get("raw_verbatim") or "").strip()
        tag = (override_tag or murmur.get("tag") or "日常").strip()
        synced_at = dt.datetime.now().astimezone().isoformat(timespec="seconds")
        channel_name = active_transport

        payload: dict[str, Any] = {
            "schema": "murmur_handoff_v1",
            "id": murmur_id,
            "client_id": resolved_client_id,
            "target": target,
            "text": text,
            "raw_verbatim": murmur.get("raw_verbatim") or text,
            "tag": tag,
            "tags": murmur.get("tags") or [tag],
            "ts": murmur.get("ts") or synced_at,
            "created_at": murmur.get("ts") or synced_at,
            "device": murmur.get("device") or device_name,
            "source_device": murmur.get("source_device") or murmur.get("device") or device_name,
            "source": murmur.get("source") or "voice",
            "active_app": murmur.get("active_app") or "Murmur",
            "client": client_name,
            "synced_at": synced_at,
            "notify_telegram": bool(notify_telegram),
            "dry_run": bool(dry_run),
            **{k: murmur[k] for k in ("selection", "clipboard") if murmur.get(k)},
        }

        if not dry_run:
            self._append_outbox(
                {
                    "event": "handoff_request",
                    "ts": synced_at,
                    "murmur_id": murmur_id,
                    "channel": channel_name,
                    "target": target,
                    "payload": payload,
                }
            )

        done_evt = threading.Event()
        result_box: dict[str, Any] = {}

        def _worker() -> None:
            last_err = ""
            attempts = 1 if (dry_run or channel_name == "local_cli") else 3
            for attempt in range(1, attempts + 1):
                try:
                    t0 = time.perf_counter()
                    if channel_name == "local_cli":
                        receipt = self.deliver_local_cli(payload, timeout_s=12.0, local_cmd=eff["local_command"])
                    else:
                        receipt = self.deliver_remote(
                            payload,
                            timeout_s=12.0,
                            ssh_host=eff["ssh_host"],
                            ssh_key=eff["ssh_key_path"],
                            remote_cmd=eff["ssh_command"],
                        )
                    latency_ms = round((time.perf_counter() - t0) * 1000.0, 1)
                    delivered_at = dt.datetime.now().astimezone().isoformat(timespec="seconds")
                    result_box["receipt"] = receipt
                    result_box["latency_ms"] = latency_ms
                    result_box["delivered_at"] = delivered_at
                    if not dry_run:
                        handoff_info = {
                            "channel": channel_name,
                            "delivery_state": "delivered",
                            "target": target,
                            "client": client_name,
                            "synced_at": synced_at,
                            "delivered_at": delivered_at,
                            "latency_ms": latency_ms,
                            "remote_event_id": receipt.get("event_id"),
                            "notified_telegram": receipt.get("telegram_notified"),
                            "duplicate": bool(receipt.get("duplicate", False)),
                        }
                        if self._murmur_store is not None:
                            self._murmur_store.update_murmur_meta(
                                murmur_id,
                                {
                                    "pa_status": "synced",
                                    "pa_target": target,
                                    "pa_synced_at": synced_at,
                                    "pa_handoff": handoff_info,
                                },
                            )
                        self._append_outbox(
                            {
                                "event": "handoff_delivered",
                                "ts": delivered_at,
                                "murmur_id": murmur_id,
                                "channel": channel_name,
                                "target": target,
                                "receipt": receipt,
                            }
                        )
                    done_evt.set()
                    return
                except Exception as exc:
                    last_err = str(exc)[:200]
                    if attempt == 1:
                        result_box["first_error"] = last_err
                    if channel_name == "ssh" and ("ssh_rc=255" in last_err or "timed out" in last_err.lower()):
                        self._reset_control_socket(eff["ssh_host"])
                    if attempt < attempts:
                        time.sleep(1.0 * attempt)

            result_box["error"] = last_err or "delivery_failed"
            done_evt.set()
            if not dry_run:
                failed_at = dt.datetime.now().astimezone().isoformat(timespec="seconds")
                self._append_outbox(
                    {
                        "event": "handoff_failed",
                        "ts": failed_at,
                        "murmur_id": murmur_id,
                        "channel": channel_name,
                        "target": target,
                        "error": result_box["error"],
                    }
                )
                if self._murmur_store is not None:
                    self._murmur_store.update_murmur_meta(
                        murmur_id,
                        {
                            "pa_handoff": {
                                "channel": channel_name,
                                "delivery_state": "failed",
                                "target": target,
                                "client": client_name,
                                "synced_at": synced_at,
                                "error": result_box["error"],
                            }
                        },
                    )

        th = threading.Thread(target=_worker, daemon=True)
        th.start()
        finished = done_evt.wait(timeout=max(0.5, min(wait_budget_s, 10.0)))

        if finished and "receipt" in result_box:
            updated = (
                self._murmur_store.get_murmur(murmur_id)
                if (not dry_run and self._murmur_store is not None)
                else murmur
            )
            return {
                "ok": True,
                "id": murmur_id,
                "target": target,
                "pa_status": "synced" if not dry_run else (murmur.get("pa_status") or "pending"),
                "delivery_state": "delivered",
                "channel": channel_name,
                "synced_at": synced_at,
                "latency_ms": result_box.get("latency_ms"),
                "dry_run": dry_run,
                "remote_receipt": result_box["receipt"],
                "item": updated,
            }

        if finished and "error" in result_box:
            raise RuntimeError(result_box["error"])

        if not dry_run and self._murmur_store is not None:
            updated = self._murmur_store.update_murmur_meta(
                murmur_id,
                {
                    "pa_status": "synced",
                    "pa_target": target,
                    "pa_synced_at": synced_at,
                    "pa_handoff": {
                        "channel": channel_name,
                        "delivery_state": "queued_in_flight",
                        "target": target,
                        "client": client_name,
                        "synced_at": synced_at,
                    },
                },
            )
        else:
            updated = murmur
        return {
            "ok": True,
            "id": murmur_id,
            "target": target,
            "pa_status": "synced" if not dry_run else (murmur.get("pa_status") or "pending"),
            "delivery_state": "queued_in_flight",
            "channel": channel_name,
            "synced_at": synced_at,
            "dry_run": dry_run,
            "item": updated,
        }


class MurmurExportManager:
    """Manages 3-tier Murmur export/delivery: local SQLite + Markdown dir, Webhook POST, and SSH/Local CLI handoff."""

    def __init__(
        self,
        *,
        settings_path: Path,
        outbox_path: Path,
        murmur_store: Any = None,
        device_name: str = "mac",
        settings_lock: threading.Lock | None = None,
        env: dict[str, str] | None = None,
    ) -> None:
        self.settings_path = Path(settings_path)
        self.outbox_path = Path(outbox_path)
        self.murmur_store = murmur_store
        self.device_name = device_name
        self._settings_lock = settings_lock or threading.Lock()
        self._markdown_lock = threading.Lock()
        self._outbox_lock = threading.Lock()
        self._env = os.environ if env is None else env
        self._executor = ThreadPoolExecutor(max_workers=2, thread_name_prefix="murmur-export")
        self.handoff_client = HandoffClient(
            outbox_path=self.outbox_path,
            murmur_store=self.murmur_store,
            config_provider=self.raw_config,
            webhook_sender=self._send_webhook_for_handoff,
            env=self._env,
        )

    def _read_settings_file_locked(self) -> dict[str, Any]:
        if not self.settings_path.exists():
            return {}
        try:
            data = json.loads(self.settings_path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}

    def _write_settings_file_locked(self, data: dict[str, Any]) -> None:
        self.settings_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = self.settings_path.with_suffix(".json.tmp")
        tmp_path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp_path, self.settings_path)

    def raw_config(self) -> dict[str, Any]:
        with self._settings_lock:
            data = self._read_settings_file_locked()
        stored = data.get("murmurs_export")
        stored = stored if isinstance(stored, dict) else {}

        md_in = stored.get("markdown") if isinstance(stored.get("markdown"), dict) else {}
        wh_in = stored.get("webhook") if isinstance(stored.get("webhook"), dict) else {}
        ho_in = stored.get("handoff") if isinstance(stored.get("handoff"), dict) else {}

        env_md_dir = _clean_str(self._env.get("MURMURS_MARKDOWN_DIR"))
        env_md_mode = _clean_str(self._env.get("MURMURS_MARKDOWN_FILE_MODE")) or "daily"
        if env_md_mode not in VALID_MARKDOWN_FILE_MODES:
            env_md_mode = "daily"

        md_dir = _clean_str(md_in.get("directory")) if "directory" in md_in else env_md_dir
        md_enabled = _parse_bool_flag(md_in.get("enabled"), default=bool(env_md_dir)) if "enabled" in md_in else bool(env_md_dir)
        md_file_mode = _clean_str(md_in.get("file_mode")) or env_md_mode
        if md_file_mode not in VALID_MARKDOWN_FILE_MODES:
            md_file_mode = "daily"

        env_wh_url = _clean_str(self._env.get("MURMURS_WEBHOOK_URL"))
        env_wh_token = _clean_str(self._env.get("MURMURS_WEBHOOK_TOKEN"))
        wh_url = _clean_str(wh_in.get("url")) if "url" in wh_in else env_wh_url
        wh_enabled = _parse_bool_flag(wh_in.get("enabled"), default=bool(env_wh_url)) if "enabled" in wh_in else bool(env_wh_url)
        wh_token = _clean_str(wh_in.get("bearer_token")) if "bearer_token" in wh_in else env_wh_token
        wh_headers = wh_in.get("headers") if isinstance(wh_in.get("headers"), dict) else {}
        wh_auto = _parse_bool_flag(wh_in.get("auto_send"), default=True)

        ho_transport = _clean_str(ho_in.get("transport")) or "ssh"
        if ho_transport not in VALID_HANDOFF_TRANSPORTS:
            ho_transport = "ssh"

        return {
            "markdown": {
                "enabled": md_enabled,
                "directory": md_dir,
                "file_mode": md_file_mode,
            },
            "webhook": {
                "enabled": wh_enabled,
                "url": wh_url,
                "bearer_token": wh_token,
                "headers": {str(k): str(v) for k, v in wh_headers.items() if str(k).strip()},
                "auto_send": wh_auto,
            },
            "handoff": {
                "transport": ho_transport,
                "ssh_host": _clean_str(ho_in.get("ssh_host")),
                "ssh_key": _clean_str(ho_in.get("ssh_key")),
                "ssh_command": _clean_str(ho_in.get("ssh_command")),
                "local_command": _clean_str(ho_in.get("local_command")),
                "agent_name": _clean_str(ho_in.get("agent_name")),
            },
            "updated_at": stored.get("updated_at"),
        }

    def public_config(self) -> dict[str, Any]:
        cfg = self.raw_config()
        wh = cfg["webhook"]
        token = wh.get("bearer_token", "")
        ho_summary = self.handoff_client.summary()
        return {
            "ok": True,
            "markdown": cfg["markdown"],
            "webhook": {
                "enabled": wh["enabled"],
                "url": wh["url"],
                "has_bearer_token": bool(token),
                "bearer_token_preview": _mask_secret(token),
                "headers": wh["headers"],
                "auto_send": wh["auto_send"],
            },
            "handoff": {
                **cfg["handoff"],
                "effective": ho_summary,
            },
            "sqlite_path": str(getattr(self.murmur_store, "db_path", "")) if self.murmur_store else "",
            "updated_at": cfg.get("updated_at"),
        }

    def health_summary(self) -> dict[str, Any]:
        cfg = self.raw_config()
        ho = self.handoff_client.summary()
        return {
            "local_sqlite": True,
            "markdown_enabled": bool(cfg["markdown"]["enabled"] and cfg["markdown"]["directory"]),
            "webhook_enabled": bool(cfg["webhook"]["enabled"] and cfg["webhook"]["url"]),
            "handoff_configured": ho["configured"],
            "handoff_transport": ho["transport"],
        }

    def update_config(self, patch: dict[str, Any]) -> dict[str, Any]:
        if not isinstance(patch, dict):
            raise ValueError("Config payload must be a JSON object")

        with self._settings_lock:
            all_settings = self._read_settings_file_locked()
            current_raw = self._raw_config_from_data(all_settings)

            md_cur = dict(current_raw["markdown"])
            if isinstance(patch.get("markdown"), dict):
                md_p = patch["markdown"]
                if "enabled" in md_p:
                    md_cur["enabled"] = _parse_bool_flag(md_p.get("enabled"), default=False)
                if "directory" in md_p:
                    md_cur["directory"] = _clean_str(md_p.get("directory"))
                if "file_mode" in md_p:
                    fm = _clean_str(md_p.get("file_mode")) or "daily"
                    if fm not in VALID_MARKDOWN_FILE_MODES:
                        raise ValueError(f"Invalid markdown.file_mode: {fm!r}")
                    md_cur["file_mode"] = fm
            if md_cur["enabled"] and not md_cur["directory"]:
                raise ValueError("markdown.directory is required when markdown export is enabled")

            wh_cur = dict(current_raw["webhook"])
            if isinstance(patch.get("webhook"), dict):
                wh_p = patch["webhook"]
                if "enabled" in wh_p:
                    wh_cur["enabled"] = _parse_bool_flag(wh_p.get("enabled"), default=False)
                if "url" in wh_p:
                    raw_url = _clean_str(wh_p.get("url"))
                    wh_cur["url"] = _validate_http_url(raw_url) if raw_url else ""
                if "bearer_token" in wh_p and wh_p.get("bearer_token") is not None:
                    wh_cur["bearer_token"] = _clean_str(wh_p.get("bearer_token"))
                if "headers" in wh_p:
                    wh_cur["headers"] = _sanitize_headers(wh_p.get("headers"))
                if "auto_send" in wh_p:
                    wh_cur["auto_send"] = _parse_bool_flag(wh_p.get("auto_send"), default=True)
            if wh_cur["enabled"]:
                if not wh_cur["url"]:
                    raise ValueError("webhook.url is required when webhook is enabled")
                wh_cur["url"] = _validate_http_url(wh_cur["url"])

            ho_cur = dict(current_raw["handoff"])
            if isinstance(patch.get("handoff"), dict):
                ho_p = patch["handoff"]
                if "transport" in ho_p:
                    tr = _clean_str(ho_p.get("transport")) or "ssh"
                    if tr not in VALID_HANDOFF_TRANSPORTS:
                        raise ValueError(f"Invalid handoff.transport: {tr!r}")
                    ho_cur["transport"] = tr
                for key in ("ssh_host", "ssh_key", "ssh_command", "local_command", "agent_name"):
                    if key in ho_p:
                        ho_cur[key] = _clean_str(ho_p.get(key))

            now_iso = dt.datetime.now().astimezone().isoformat(timespec="seconds")
            all_settings["murmurs_export"] = {
                "markdown": md_cur,
                "webhook": wh_cur,
                "handoff": ho_cur,
                "updated_at": now_iso,
            }
            self._write_settings_file_locked(all_settings)

        self.handoff_client._maybe_prewarm()
        return self.public_config()

    def _raw_config_from_data(self, data: dict[str, Any]) -> dict[str, Any]:
        stored = data.get("murmurs_export")
        stored = stored if isinstance(stored, dict) else {}

        md_in = stored.get("markdown") if isinstance(stored.get("markdown"), dict) else {}
        wh_in = stored.get("webhook") if isinstance(stored.get("webhook"), dict) else {}
        ho_in = stored.get("handoff") if isinstance(stored.get("handoff"), dict) else {}

        env_md_dir = _clean_str(self._env.get("MURMURS_MARKDOWN_DIR"))
        env_md_mode = _clean_str(self._env.get("MURMURS_MARKDOWN_FILE_MODE")) or "daily"
        if env_md_mode not in VALID_MARKDOWN_FILE_MODES:
            env_md_mode = "daily"

        md_dir = _clean_str(md_in.get("directory")) if "directory" in md_in else env_md_dir
        md_enabled = _parse_bool_flag(md_in.get("enabled"), default=bool(env_md_dir)) if "enabled" in md_in else bool(env_md_dir)
        md_file_mode = _clean_str(md_in.get("file_mode")) or env_md_mode
        if md_file_mode not in VALID_MARKDOWN_FILE_MODES:
            md_file_mode = "daily"

        env_wh_url = _clean_str(self._env.get("MURMURS_WEBHOOK_URL"))
        env_wh_token = _clean_str(self._env.get("MURMURS_WEBHOOK_TOKEN"))
        wh_url = _clean_str(wh_in.get("url")) if "url" in wh_in else env_wh_url
        wh_enabled = _parse_bool_flag(wh_in.get("enabled"), default=bool(env_wh_url)) if "enabled" in wh_in else bool(env_wh_url)
        wh_token = _clean_str(wh_in.get("bearer_token")) if "bearer_token" in wh_in else env_wh_token
        wh_headers = wh_in.get("headers") if isinstance(wh_in.get("headers"), dict) else {}
        wh_auto = _parse_bool_flag(wh_in.get("auto_send"), default=True)

        ho_transport = _clean_str(ho_in.get("transport")) or "ssh"
        if ho_transport not in VALID_HANDOFF_TRANSPORTS:
            ho_transport = "ssh"

        return {
            "markdown": {
                "enabled": md_enabled,
                "directory": md_dir,
                "file_mode": md_file_mode,
            },
            "webhook": {
                "enabled": wh_enabled,
                "url": wh_url,
                "bearer_token": wh_token,
                "headers": {str(k): str(v) for k, v in wh_headers.items() if str(k).strip()},
                "auto_send": wh_auto,
            },
            "handoff": {
                "transport": ho_transport,
                "ssh_host": _clean_str(ho_in.get("ssh_host")),
                "ssh_key": _clean_str(ho_in.get("ssh_key")),
                "ssh_command": _clean_str(ho_in.get("ssh_command")),
                "local_command": _clean_str(ho_in.get("local_command")),
                "agent_name": _clean_str(ho_in.get("agent_name")),
            },
            "updated_at": stored.get("updated_at"),
        }

    def _append_outbox(self, entry: dict[str, Any]) -> None:
        with self._outbox_lock:
            self.outbox_path.parent.mkdir(parents=True, exist_ok=True)
            with open(self.outbox_path, "a", encoding="utf-8") as f:
                f.write(json.dumps(entry, ensure_ascii=False) + "\n")

    def export_to_markdown(
        self,
        murmur: dict[str, Any],
        *,
        directory: str | None = None,
        file_mode: str | None = None,
    ) -> Path | None:
        cfg = self.raw_config()["markdown"]
        dir_str = _clean_str(directory) if directory is not None else cfg["directory"]
        if directory is None and not cfg["enabled"]:
            return None
        if not dir_str:
            return None
        mode = file_mode or cfg["file_mode"]
        out_dir = Path(dir_str).expanduser()
        filename, header, entry = format_murmur_markdown_entry(murmur, file_mode=mode)
        target_path = out_dir / filename
        murmur_id = _clean_str(murmur.get("id"))
        marker = f"murmur_id: {murmur_id}" if murmur_id else ""

        with self._markdown_lock:
            out_dir.mkdir(parents=True, exist_ok=True)
            if target_path.exists():
                existing = target_path.read_text(encoding="utf-8")
                if marker and marker in existing:
                    return target_path
                needs_newline = bool(existing) and not existing.endswith("\n")
                with open(target_path, "a", encoding="utf-8") as f:
                    if needs_newline:
                        f.write("\n")
                    if not existing.strip():
                        f.write(header)
                    f.write(entry)
            else:
                target_path.write_text(header + entry, encoding="utf-8")
        return target_path

    def send_webhook(
        self,
        murmur: dict[str, Any],
        *,
        event: str = "murmur.created",
        url: str | None = None,
        bearer_token: str | None = None,
        headers: dict[str, str] | None = None,
        override_text: str | None = None,
        override_tag: str | None = None,
        timeout_s: float = 8.0,
        test: bool = False,
    ) -> dict[str, Any]:
        cfg = self.raw_config()["webhook"]
        target_url = _validate_http_url(url if url is not None else cfg["url"])
        if not target_url:
            raise ValueError("Webhook URL is not configured")
        tok = cfg["bearer_token"] if bearer_token is None else _clean_str(bearer_token)
        hdrs = cfg["headers"] if headers is None else _sanitize_headers(headers)

        payload = build_webhook_payload(
            murmur,
            event=event,
            default_device=self.device_name,
            override_text=override_text,
            override_tag=override_tag,
            test=test,
        )
        req_headers = build_webhook_headers(tok, hdrs)
        t0 = time.perf_counter()
        try:
            resp = requests.post(target_url, json=payload, headers=req_headers, timeout=timeout_s)
            latency_ms = round((time.perf_counter() - t0) * 1000.0, 1)
            ok = 200 <= resp.status_code < 300
            preview = (resp.text or "").strip()[:240]
            return {
                "ok": ok,
                "status_code": resp.status_code,
                "latency_ms": latency_ms,
                "response_preview": preview,
                "error": None if ok else f"HTTP {resp.status_code}: {preview or resp.reason}",
            }
        except Exception as exc:
            latency_ms = round((time.perf_counter() - t0) * 1000.0, 1)
            return {
                "ok": False,
                "status_code": None,
                "latency_ms": latency_ms,
                "response_preview": "",
                "error": str(exc)[:240],
            }

    def _send_webhook_for_handoff(
        self,
        murmur: dict[str, Any],
        event: str,
        override_text: str | None,
        override_tag: str | None,
    ) -> dict[str, Any]:
        return self.send_webhook(
            murmur,
            event=event,
            override_text=override_text,
            override_tag=override_tag,
            timeout_s=8.0,
        )

    def on_murmur_created(self, murmur: dict[str, Any]) -> None:
        """Post-create hook called when a genuinely new murmur is stored in SQLite."""
        cfg = self.raw_config()

        if cfg["markdown"]["enabled"] and cfg["markdown"]["directory"]:
            try:
                written = self.export_to_markdown(murmur)
                if written is not None and self.murmur_store is not None:
                    self.murmur_store.update_murmur_meta(
                        murmur["id"],
                        {
                            "export_markdown": {
                                "path": str(written),
                                "exported_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
                            }
                        },
                    )
            except Exception as exc:
                print(f"[murmur-export] markdown write error id={murmur.get('id')}: {exc}", flush=True)

        if cfg["webhook"]["enabled"] and cfg["webhook"]["url"] and cfg["webhook"].get("auto_send", True):
            murmur_copy = dict(murmur)
            self._executor.submit(self._dispatch_webhook_async, murmur_copy)

    def _dispatch_webhook_async(self, murmur: dict[str, Any]) -> None:
        now_iso = dt.datetime.now().astimezone().isoformat(timespec="seconds")
        murmur_id = str(murmur.get("id") or "")
        try:
            res = self.send_webhook(murmur, event="murmur.created", timeout_s=8.0)
        except Exception as exc:
            res = {"ok": False, "status_code": None, "latency_ms": None, "error": str(exc)[:240]}
        self._append_outbox(
            {
                "event": "webhook_delivered" if res.get("ok") else "webhook_failed",
                "ts": now_iso,
                "murmur_id": murmur_id,
                "status_code": res.get("status_code"),
                "latency_ms": res.get("latency_ms"),
                "error": res.get("error"),
            }
        )
        if self.murmur_store is not None and murmur_id:
            try:
                self.murmur_store.update_murmur_meta(
                    murmur_id,
                    {
                        "export_webhook": {
                            "delivery_state": "delivered" if res.get("ok") else "failed",
                            "status_code": res.get("status_code"),
                            "latency_ms": res.get("latency_ms"),
                            "error": res.get("error"),
                            "sent_at": now_iso,
                        }
                    },
                )
            except Exception:
                pass

    def test_markdown(self, directory: str | None = None, file_mode: str | None = None) -> dict[str, Any]:
        cfg = self.raw_config()["markdown"]
        dir_str = _clean_str(directory) if directory is not None else cfg["directory"]
        if not dir_str:
            return {"ok": False, "error": "Markdown export directory is empty"}
        out_dir = Path(dir_str).expanduser()
        try:
            out_dir.mkdir(parents=True, exist_ok=True)
            probe = out_dir / f".murmur-write-test-{uuid.uuid4().hex[:6]}"
            probe.write_text("ok", encoding="utf-8")
            probe.unlink()
            return {
                "ok": True,
                "directory": str(out_dir),
                "file_mode": file_mode or cfg["file_mode"],
            }
        except Exception as exc:
            return {"ok": False, "directory": str(out_dir), "error": str(exc)[:240]}

    def test_webhook(
        self,
        *,
        url: str | None = None,
        bearer_token: str | None = None,
        headers: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        now_iso = dt.datetime.now().astimezone().isoformat(timespec="seconds")
        sample = {
            "id": f"m_test_{uuid.uuid4().hex[:8]}",
            "polished_text": "Murmur webhook connectivity test",
            "raw_verbatim": "Murmur webhook connectivity test",
            "ts": now_iso,
            "device": self.device_name,
            "tag": "日常",
            "tags": ["日常"],
            "source": "test",
            "active_app": "Murmur",
        }
        return self.send_webhook(
            sample,
            event="murmur.test",
            url=url,
            bearer_token=bearer_token,
            headers=headers,
            timeout_s=8.0,
            test=True,
        )

    def test_handoff(
        self,
        *,
        transport: str | None = None,
        ssh_host: str | None = None,
        ssh_key: str | None = None,
        ssh_command: str | None = None,
        local_command: str | None = None,
    ) -> dict[str, Any]:
        now_iso = dt.datetime.now().astimezone().isoformat(timespec="seconds")
        eff = self.handoff_client._effective_settings()
        tr = _clean_str(transport) or eff["preferred_transport"]
        if tr not in VALID_HANDOFF_TRANSPORTS:
            tr = "ssh"
        payload = {
            "schema": "murmur_handoff_v1",
            "id": f"m_test_{uuid.uuid4().hex[:8]}",
            "target": "agent",
            "text": "Murmur handoff connectivity test",
            "raw_verbatim": "Murmur handoff connectivity test",
            "tag": "日常",
            "tags": ["日常"],
            "ts": now_iso,
            "created_at": now_iso,
            "device": self.device_name,
            "source": "test",
            "active_app": "Murmur",
            "client": "Murmur",
            "synced_at": now_iso,
            "notify_telegram": False,
            "dry_run": True,
        }
        t0 = time.perf_counter()
        try:
            if tr == "local_cli":
                cmd = _clean_str(local_command) if local_command is not None else eff["local_command"]
                receipt = self.handoff_client.deliver_local_cli(payload, timeout_s=8.0, local_cmd=cmd)
            else:
                host = _clean_str(ssh_host) if ssh_host is not None else eff["ssh_host"]
                rcmd = _clean_str(ssh_command) if ssh_command is not None else eff["ssh_command"]
                key = resolve_ssh_key(ssh_key, env=self._env) if ssh_key else eff["ssh_key_path"]
                receipt = self.handoff_client.deliver_remote(
                    payload,
                    timeout_s=8.0,
                    ssh_host=host,
                    ssh_key=key,
                    remote_cmd=rcmd,
                )
            latency_ms = round((time.perf_counter() - t0) * 1000.0, 1)
            return {"ok": True, "transport": tr, "latency_ms": latency_ms, "receipt": receipt}
        except Exception as exc:
            latency_ms = round((time.perf_counter() - t0) * 1000.0, 1)
            return {"ok": False, "transport": tr, "latency_ms": latency_ms, "error": str(exc)[:240]}


def _require_owner(request: Request) -> None:
    if getattr(request.state, "auth_role", None) == "guest":
        raise HTTPException(status_code=403, detail="Owner access required")


def build_router(manager: MurmurExportManager, murmur_store: Any = None) -> APIRouter:
    router = APIRouter()

    @router.get("/v1/murmurs/export/config")
    def get_export_config_api(request: Request) -> dict[str, Any]:
        _require_owner(request)
        res = manager.public_config()
        if murmur_store is not None:
            res["murmurs_count"] = murmur_store.count_active()
        return res

    @router.put("/v1/murmurs/export/config")
    @router.post("/v1/murmurs/export/config")
    async def update_export_config_api(request: Request) -> JSONResponse:
        _require_owner(request)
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
        if murmur_store is not None:
            updated["murmurs_count"] = murmur_store.count_active()
        return JSONResponse(updated)

    @router.post("/v1/murmurs/export/test")
    async def test_export_api(request: Request) -> JSONResponse:
        _require_owner(request)
        body: dict[str, Any] = {}
        try:
            raw = await request.body()
            if raw and raw.strip():
                parsed = json.loads(raw.decode("utf-8"))
                if isinstance(parsed, dict):
                    body = parsed
        except Exception:
            raise HTTPException(status_code=400, detail="Invalid JSON body")

        channel = _clean_str(body.get("channel") or "webhook").lower()
        try:
            if channel == "markdown":
                res = await run_in_threadpool(
                    lambda: manager.test_markdown(
                        directory=body.get("directory") if "directory" in body else None,
                        file_mode=body.get("file_mode") if "file_mode" in body else None,
                    )
                )
            elif channel == "webhook":
                res = await run_in_threadpool(
                    lambda: manager.test_webhook(
                        url=body.get("url") if "url" in body else None,
                        bearer_token=body.get("bearer_token") if "bearer_token" in body else None,
                        headers=body.get("headers") if "headers" in body else None,
                    )
                )
            elif channel == "handoff":
                res = await run_in_threadpool(
                    lambda: manager.test_handoff(
                        transport=body.get("transport") if "transport" in body else None,
                        ssh_host=body.get("ssh_host") if "ssh_host" in body else None,
                        ssh_key=body.get("ssh_key") if "ssh_key" in body else None,
                        ssh_command=body.get("ssh_command") if "ssh_command" in body else None,
                        local_command=body.get("local_command") if "local_command" in body else None,
                    )
                )
            else:
                raise HTTPException(status_code=400, detail=f"Unsupported test channel: {channel!r}")
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))
        return JSONResponse(res)

    @router.post("/v1/murmurs/export/webhook/test")
    async def test_webhook_direct_api(request: Request) -> JSONResponse:
        _require_owner(request)
        body: dict[str, Any] = {}
        try:
            raw = await request.body()
            if raw and raw.strip():
                parsed = json.loads(raw.decode("utf-8"))
                if isinstance(parsed, dict):
                    body = parsed
        except Exception:
            raise HTTPException(status_code=400, detail="Invalid JSON body")
        try:
            res = await run_in_threadpool(
                lambda: manager.test_webhook(
                    url=body.get("url") if "url" in body else None,
                    bearer_token=body.get("bearer_token") if "bearer_token" in body else None,
                    headers=body.get("headers") if "headers" in body else None,
                )
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))
        return JSONResponse(res)

    return router
