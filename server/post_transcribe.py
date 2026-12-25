"""Optional user script that sees every dictation before it is pasted.

The script gets one JSON object on stdin and may print new text, or `{"text": ..., "route": ...}`. Whatever goes
wrong (exit code, timeout, bad output), the original text is used.
"""
from __future__ import annotations

import json
import os
import signal
import subprocess
import time
from pathlib import Path
from typing import Any

HOOK_PATH = Path.home() / ".config" / "murmur" / "hooks" / "post-transcribe"
TIMEOUT_SEC = 15.0
# paste: as usual. murmur: save as a murmur, do not paste. none: the script took care of it, do not paste.
ROUTES = ("paste", "murmur", "none")


def is_enabled(path: Path | None = None) -> bool:
    path = path or HOOK_PATH
    return path.is_file() and os.access(path, os.X_OK)


def parse_output(stdout: str, original: str) -> tuple[str, str]:
    """(text, route). Output without usable text keeps the original."""
    text, route = stdout, "paste"
    try:
        parsed = json.loads(stdout)
    except ValueError:
        parsed = None
    if isinstance(parsed, dict) and ("text" in parsed or "route" in parsed):
        text = parsed.get("text")
        text = text if isinstance(text, str) else ""
        if parsed.get("route") in ROUTES:
            route = parsed["route"]
    text = text.rstrip("\r\n")
    return (text if text.strip() else original), route


def _kill_group(proc: subprocess.Popen[bytes]) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    for pipe in (proc.stdin, proc.stdout, proc.stderr):
        if pipe is not None:
            try:
                pipe.close()
            except OSError:
                pass
    try:
        proc.wait(timeout=1)
    except subprocess.TimeoutExpired:
        pass


def run(
    payload: dict[str, Any], path: Path | None = None, timeout_s: float | None = None
) -> tuple[str, dict[str, Any] | None]:
    """(text to use, report). The report is None when there is no script."""
    path = path or HOOK_PATH
    original = str(payload["text"])
    if not is_enabled(path):
        return original, None
    timeout_s = TIMEOUT_SEC if timeout_s is None else timeout_s
    started = time.perf_counter()
    text, route, error = original, "paste", None
    try:
        # Its own process group, so that a timeout also stops what the script started.
        proc = subprocess.Popen(
            [str(path)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=str(Path.home()),
            start_new_session=True,
        )
        try:
            stdout, stderr = proc.communicate(json.dumps(payload, ensure_ascii=False).encode(), timeout=timeout_s)
        except BaseException:
            _kill_group(proc)
            raise
        if proc.returncode != 0:
            error = f"exit {proc.returncode}: {stderr.decode('utf-8', 'replace').strip()[-200:]}"
        else:
            text, route = parse_output(stdout.decode("utf-8"), original)
    except subprocess.TimeoutExpired:
        error = f"timed out after {timeout_s:g} s"
    except (OSError, ValueError) as exc:
        error = str(exc)[:200]
    report: dict[str, Any] = {
        "route": route,
        "changed": text != original,
        "ms": round((time.perf_counter() - started) * 1000, 1),
        "error": error,
    }
    if error:
        print(f"[post-transcribe] kept the original text: {error}", flush=True)
    return text, report
