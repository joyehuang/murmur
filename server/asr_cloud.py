"""Speech recognition with Cohere Transcribe 2 in the cloud, through OpenRouter or Cohere itself.

No server state in here: `server.py` decides when to use it and what to fall back to.
"""

from __future__ import annotations

import base64
import io
import os
import threading
import time
import wave
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
import requests
import soundfile

RATE = 16000
MAX_PART_SEC = 600  # Cohere takes 25 MB a file, and OpenRouter gives up on the provider after 60 s
SPLIT_SEARCH_SEC = 30
QUIET_WINDOW = RATE // 5


@dataclass(frozen=True)
class Provider:
    name: str
    url: str
    model: str
    key_env: str
    key_file: str

    def load_key(self) -> str:
        key = os.environ.get(self.key_env, "").strip()
        if key:
            return key
        path = Path(os.environ.get(f"{self.key_env}_FILE", self.key_file)).expanduser()
        try:
            return path.read_text(encoding="utf-8").strip()
        except OSError:
            return ""


PROVIDERS = {
    p.name: p
    for p in (
        Provider(
            "openrouter",
            os.environ.get("OPENROUTER_ASR_URL", "https://openrouter.ai/api/v1/audio/transcriptions"),
            "cohere/transcribe-2",
            "OPENROUTER_API_KEY",
            "~/.config/openrouter/key",
        ),
        Provider(
            "cohere",
            os.environ.get("COHERE_ASR_URL", "https://api.cohere.com/v2/audio/transcriptions"),
            "cohere-transcribe-2.0",
            "COHERE_API_KEY",
            "~/.config/cohere/key",
        ),
    )
}


class CloudAsrError(RuntimeError):
    def __init__(self, message: str, *, retryable: bool = False) -> None:
        super().__init__(message)
        self.retryable = retryable


def choose_provider(name: str | None) -> Provider:
    """The named provider, else the first one with a key."""
    if name:
        return PROVIDERS[name]
    return next((p for p in PROVIDERS.values() if p.load_key()), PROVIDERS["openrouter"])


def split_points(samples: np.ndarray, max_part: int = MAX_PART_SEC * RATE) -> list[tuple[int, int]]:
    """Parts of at most `max_part` samples, cut at the quietest moment shortly before the limit."""
    parts = []
    start = 0
    while samples.size - start > max_part:
        limit = start + max_part
        search = max(start + QUIET_WINDOW, limit - SPLIT_SEARCH_SEC * RATE)
        count = (limit - search) // QUIET_WINDOW
        windows = samples[search : search + count * QUIET_WINDOW].reshape(count, QUIET_WINDOW).astype(np.float32)
        cut = search + int(np.argmin(np.mean(windows * windows, axis=1))) * QUIET_WINDOW + QUIET_WINDOW // 2
        parts.append((start, cut))
        start = cut
    parts.append((start, samples.size))
    return parts


_local = threading.local()


def _session() -> requests.Session:
    if not hasattr(_local, "session"):
        _local.session = requests.Session()
    return _local.session


def _post(provider: Provider, key: str, flac: bytes, language: str, words: bool, timeout: float) -> dict[str, Any]:
    fields: dict[str, Any] = {"model": provider.model, "language": language}
    if words:
        fields["response_format"] = "verbose_json"
    if provider.name == "openrouter":
        if words:
            fields["timestamp_granularities"] = ["word"]
        request: dict[str, Any] = {
            "json": {
                **fields,
                "input_audio": {"data": base64.b64encode(flac).decode("ascii"), "format": "flac"},
                "provider": {"options": {"cohere": {"transcript_mode": "clean"}}},
            }
        }
    else:
        if words:
            fields["timestamp_granularities[]"] = "word"
        request = {
            "data": {**fields, "transcript_mode": "clean"},
            "files": {"file": ("audio.flac", flac, "audio/flac")},
        }
    try:
        resp = _session().post(
            provider.url, headers={"Authorization": f"Bearer {key}"}, timeout=(5, timeout), **request
        )
    except requests.RequestException as exc:
        raise CloudAsrError(f"{provider.name}: {type(exc).__name__}", retryable=True) from exc
    try:
        body = resp.json()
    except ValueError:
        body = {}
    if resp.status_code != 200 or not isinstance(body, dict) or not isinstance(body.get("text"), str):
        detail = body.get("error") or body.get("message") if isinstance(body, dict) else None
        if isinstance(detail, dict):
            detail = detail.get("message")
        raise CloudAsrError(
            f"{provider.name}: HTTP {resp.status_code} {str(detail or 'unexpected answer')[:160]}",
            retryable=resp.status_code == 429 or resp.status_code >= 500 or resp.status_code == 200,
        )
    return body


def transcribe(
    samples: np.ndarray, language: str | None, provider: Provider, *, words: bool = False, patient: bool = False
) -> dict[str, Any]:
    """Recognise 16 kHz mono int16 audio. Raises CloudAsrError.

    A failed request is sent once more. Unless `patient`, only when it failed quickly: the app waits 30 s for an
    answer, and the model on this Mac still needs its share.
    """
    key = provider.load_key()
    if not key:
        raise CloudAsrError(f"{provider.name}: no API key ({provider.key_env} or {provider.key_file})")
    texts: list[str] = []
    out_words: list[dict[str, Any]] = []
    cost = 0.0
    for start, end in split_points(samples):
        buf = io.BytesIO()
        soundfile.write(buf, samples[start:end], RATE, format="FLAC", subtype="PCM_16")
        timeout = 8 + (end - start) / RATE * 0.1
        t0 = time.monotonic()
        try:
            body = _post(provider, key, buf.getvalue(), language or "auto", words, timeout)
        except CloudAsrError as exc:
            if not exc.retryable or not (patient or time.monotonic() - t0 < 3):
                raise
            time.sleep(0.5)
            body = _post(provider, key, buf.getvalue(), language or "auto", words, timeout)
        if body["text"].strip():
            texts.append(body["text"].strip())
        offset = start / RATE
        out_words += [
            {"t0": round(w["start"] + offset, 3), "t1": round(w["end"] + offset, 3), "w": w["word"]}
            for w in body.get("words") or []
        ]
        cost += float((body.get("usage") or {}).get("cost") or 0.0)
    return {"text": " ".join(texts), "words": out_words, "cost_usd": round(cost, 6)}


def read_wav(path: str) -> np.ndarray:
    with wave.open(path, "rb") as wav:
        return np.frombuffer(wav.readframes(wav.getnframes()), dtype=np.int16)
