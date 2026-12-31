"""Live dictation: speech recognition at pauses and mid-speech previews while the user is still talking.

The app streams 16 kHz mono PCM over a WebSocket. At every pause the audio since the last committed piece (the
"tail") is recognised, so the recorder panel can show it and only the rest is left to do when recording stops.
During continuous speech without a pause, a preview-only recognition also runs every `LIVE_INTERIM_SEC` seconds
(default 3 s on local ASR, off on cloud ASR); interim results only update the display and never commit, trigger
early clean-up, or affect tail reuse.
A tail is committed, and never recognised again, once it is long enough and speech resumed after a real pause.

The final request still uploads the whole WAV. `finalize` uses the pieces only if that WAV starts with exactly the
streamed audio; on any doubt it returns None and the caller recognises the whole file.

No I/O and no model in here: recognition and clean-up are passed in, so recordings can be replayed offline.
"""

from __future__ import annotations

import bisect
import math
import os
import re
import threading
import time
from concurrent.futures import Future
from dataclasses import dataclass, field
from typing import Any, Callable

import numpy as np

RATE = 16000
BYTES = 2
FRAME = 320  # 20 ms

STEP = 640  # look for pauses every 40 ms

PAUSE_SEC = float(os.environ.get("LIVE_PAUSE_SEC", "0.3"))
INTERIM_DEFAULT_SEC = 3.0
COMMIT_MIN_SEC = float(os.environ.get("LIVE_COMMIT_MIN_SEC", "12"))
COMMIT_PAUSE_SEC = float(os.environ.get("LIVE_COMMIT_PAUSE_SEC", "0.5"))
COMMIT_FORCE_SEC = float(os.environ.get("LIVE_COMMIT_FORCE_SEC", "24"))
SENTENCE_PAUSE_SEC = float(os.environ.get("LIVE_SENTENCE_PAUSE_SEC", "1.0"))
NEW_SPEECH_FRAMES = 5  # 100 ms
MAX_SESSION_SEC = 1800


def resolve_interim_sec(*, cloud: bool | None = None) -> float:
    """Seconds of continuous speech before a preview-only recognition; 0 disables it.

    `LIVE_INTERIM_SEC` overrides the default (`0`/`off`/`false`/`no` disables). Without it, local ASR
    defaults to 3 s and cloud ASR defaults to off to avoid extra billable requests.
    """
    raw = os.environ.get("LIVE_INTERIM_SEC")
    if raw is not None and raw.strip() != "":
        val = raw.strip().lower()
        if val in ("0", "false", "off", "no"):
            return 0.0
        try:
            parsed = float(val)
        except ValueError:
            parsed = float("nan")
        if math.isfinite(parsed):
            return max(0.0, parsed)
    if cloud is None:
        cloud = os.environ.get("ASR_BACKEND", "").strip().lower() == "cloud"
    return 0.0 if cloud else INTERIM_DEFAULT_SEC


class PauseDetector:
    """Energy-based speech/silence tracking with an adaptive noise floor. Positions are in samples.

    Deliberately sensitive: people trail off, and a quiet ending taken for silence would be lost.
    """

    MARGIN_DB = 6.0
    MIN_SPEECH_DB = -64.0
    ONSET_FRAMES = 2
    CLEAR_DB = 18.0  # speech this far above the noise makes a pause certain

    def __init__(self) -> None:
        self.position = 0
        self.last_speech_end = 0
        self.speech_started = False
        self._rest = np.zeros(0, dtype=np.int16)
        self._recent: list[float] = []
        self._floor = -70.0
        self._run = 0
        self._sounds: list[int] = []

    @property
    def silence(self) -> float:
        """Seconds since the last speech."""
        return (self.position - self.last_speech_end) / RATE

    @property
    def is_clear(self) -> bool:
        return bool(self._recent) and float(np.percentile(self._recent, 90)) - self._floor >= self.CLEAR_DB

    def spoke_since(self, position: int) -> bool:
        """Whether there was speech after `position`. A key press or click is shorter than any syllable."""
        return len(self._sounds) - bisect.bisect_right(self._sounds, position) >= NEW_SPEECH_FRAMES

    def feed(self, pcm: np.ndarray) -> None:
        data = np.concatenate([self._rest, pcm]) if self._rest.size else pcm
        count = data.size // FRAME
        self._rest = data[count * FRAME :].copy()
        if not count:
            return
        frames = data[: count * FRAME].reshape(count, FRAME).astype(np.float32) / 32768.0
        for db in 10.0 * np.log10(np.mean(frames * frames, axis=1) + 1e-10):
            self._frame(float(db))

    def _frame(self, db: float) -> None:
        self.position += FRAME
        self._recent.append(db)
        if len(self._recent) > 400:
            del self._recent[:100]
        if len(self._recent) % 10 == 0:
            self._floor = float(np.percentile(self._recent, 10))
        if db <= max(min(self._floor + self.MARGIN_DB, -30.0), self.MIN_SPEECH_DB):
            self._run = 0
            return
        self._sounds.append(self.position)
        self._run += 1
        if self._run >= self.ONSET_FRAMES:
            self.speech_started = True
            self.last_speech_end = self.position


@dataclass
class Piece:
    start: int
    end: int
    text: str
    asr_ms: float = 0.0
    pause: float = 0.0  # seconds of silence after it, known once speech resumes


@dataclass
class LiveResult:
    text: str
    pieces: int
    tail_reused: bool  # nothing was left to recognise after the recording stopped
    background_ms: float  # recognition done while the user was still talking
    audio_ms: int


_CJK_END_RE = re.compile(r"[\u3400-\u9fff][。.]$")


def join_pieces(pieces: list[Piece]) -> str:
    """Join recognised pieces. Every piece ends like a sentence, so a stop at a short pause becomes a comma."""
    out = ""
    for index, piece in enumerate(pieces):
        text = piece.text.strip()
        if not text:
            continue
        if index < len(pieces) - 1 and piece.pause < SENTENCE_PAUSE_SEC and _CJK_END_RE.search(text):
            text = text[:-1] + "，"
        if out and (out[-1].isascii() or text[0].isascii()) and not out[-1].isspace():
            out += " "
        out += text
    return out


@dataclass
class _Job:
    start: int
    end: int
    interim: bool = False
    future: Future = field(default_factory=Future)


class LiveSession:
    """One recording. `feed` and the callbacks run on different threads; `_lock` guards all state.

    submit_asr(pcm, final) returns a Future of (text, asr_ms); live jobs must be cancellable until they start.
    on_text(preview) gets the text recognised so far. on_quiet(text) is called when the text covers everything said
    and the user is still silent; on_resume() when speech continues after a pause.
    """

    def __init__(
        self,
        submit_asr: Callable[[bytes, bool], Future],
        *,
        on_text: Callable[[str], None] = lambda text: None,
        on_quiet: Callable[[str], None] = lambda text: None,
        on_resume: Callable[[], None] = lambda: None,
        interim_sec: float | None = None,
    ) -> None:
        self._submit = submit_asr
        self._on_text = on_text
        self._on_quiet = on_quiet
        self._on_resume = on_resume
        self._interim_sec = resolve_interim_sec() if interim_sec is None else max(0.0, float(interim_sec))
        self._lock = threading.RLock()
        self._pcm = bytearray()
        self._detector = PauseDetector()
        self._pieces: list[Piece] = []
        self._tail: Piece | None = None
        self._job: _Job | None = None
        self._pause_end: int | None = None  # where the current or last pause was reported
        self._pause_start = 0
        self._pauses: dict[int, float] = {}
        self._in_pause = False
        self._quiet_at: int | None = None
        self._failed_end: int | None = None
        self._interim_anchor = 0
        self._closed = False
        self.background_ms = 0.0

    # -- while recording -------------------------------------------------------------------------

    def feed(self, data: bytes) -> None:
        resumed = False
        with self._lock:
            if self._closed or len(self._pcm) > MAX_SESSION_SEC * RATE * BYTES:
                return
            self._pcm += data
            samples = np.frombuffer(data[: len(data) // BYTES * BYTES], dtype=np.int16)
            for offset in range(0, samples.size, STEP):
                resumed |= self._advance(samples[offset : offset + STEP])
            self._start_job()
            quiet = self._take_quiet()
        if resumed:
            self._on_resume()
        if quiet:
            self._on_quiet(quiet)

    @property
    def is_quiet(self) -> bool:
        with self._lock:
            return self._in_pause and not self._closed

    @property
    def quiet_text(self) -> str | None:
        """Full text recognized up to the current pause if currently quiet and caught up, else None."""
        with self._lock:
            if (
                self._closed
                or not self._in_pause
                or self._pause_end is None
                or self._tail is None
                or self._tail.end != self._pause_end
            ):
                return None
            return self._text() or None

    def _take_quiet(self) -> str | None:
        """The full text, once per pause, as soon as it is recognised."""
        end = self._pause_end
        if (
            self._closed or not self._in_pause or end == self._quiet_at
            or self._tail is None or self._tail.end != end
        ):
            return None
        self._quiet_at = end
        return self._text()

    def _advance(self, samples: np.ndarray) -> bool:
        detector = self._detector
        was_started = detector.speech_started
        detector.feed(samples)
        if not was_started and detector.speech_started:
            self._interim_anchor = detector.position
        resumed = False
        if self._in_pause and self._pause_end is not None and detector.spoke_since(self._pause_end):
            self._in_pause = False
            resumed = True
            self._pauses[self._pause_end] = (detector.last_speech_end - self._pause_start) / RATE
            self._commit()
            self._interim_anchor = detector.position
        if not self._in_pause and detector.speech_started and detector.silence >= PAUSE_SEC:
            self._in_pause = True
            self._pause_start = detector.last_speech_end
            self._pause_end = detector.position
        return resumed

    def _start_job(self) -> None:
        """Recognise the tail at a pause, or mid-speech after `_interim_sec` of continuous talk.

        One job runs at a time; a newer pause waits for the in-flight job to finish.
        """
        if self._closed or self._job is not None:
            return
        start = self._pieces[-1].end if self._pieces else 0
        if self._in_pause:
            if self._pause_end is None:
                return
            end = self._pause_end
            if end == self._failed_end or (self._tail is not None and self._tail.end == end):
                return
            self._launch_job(start, end, interim=False)
            return
        if self._interim_sec <= 0 or not self._detector.speech_started:
            return
        end = self._detector.position
        if end <= start or (end - self._interim_anchor) / RATE < self._interim_sec:
            return
        self._interim_anchor = end
        self._launch_job(start, end, interim=True)

    def _launch_job(self, start: int, end: int, *, interim: bool) -> None:
        job = _Job(start, end, interim=interim)
        self._job = job
        future = self._submit(bytes(self._pcm[start * BYTES : end * BYTES]), False)
        job.future = future
        future.add_done_callback(lambda done: self._job_done(job, done))

    def _job_done(self, job: _Job, done: Future) -> None:
        with self._lock:
            if self._job is not job:
                return  # `finalize` already took it
            self._job = None
            if done.cancelled() or done.exception() is not None:
                if not job.interim:
                    self._failed_end = job.end  # try again at the next pause, not with every packet
                elif not self._closed:
                    self._start_job()
                return
            text, ms = done.result()
            self.background_ms += ms
            piece = Piece(job.start, job.end, text, ms)
            if job.interim:
                if self._closed:
                    return
                preview: str | None = join_pieces(self._pieces + [piece]) if text.strip() else None
                self._start_job()
                quiet = None
            else:
                self._tail = piece
                self._commit()
                preview = self._text()
                if self._closed:
                    return
                self._start_job()
                quiet = self._take_quiet()
        if preview is not None:
            self._on_text(preview)
        if quiet:
            self._on_quiet(quiet)

    def _commit(self) -> None:
        tail = self._tail
        if tail is None or tail.end not in self._pauses:
            return
        pause = self._pauses[tail.end]
        length = (tail.end - tail.start) / RATE
        if (length >= COMMIT_MIN_SEC and pause >= COMMIT_PAUSE_SEC) or length >= COMMIT_FORCE_SEC:
            tail.pause = pause
            self._pieces.append(tail)
            self._tail = None

    def _text(self) -> str:
        return join_pieces(self._pieces + ([self._tail] if self._tail is not None else []))

    # -- after recording -------------------------------------------------------------------------

    def close(self) -> None:
        """Stop starting work. Used when the recording is cancelled, and first thing in `finalize`."""
        with self._lock:
            self._closed = True
            job = self._job
        if job is not None:
            job.future.cancel()

    def finalize(self, wav_pcm: bytes) -> LiveResult | None:
        """Text for the whole recording, or None when the caller must recognise the whole file."""
        cancel_job: _Job | None = None
        invalid = False
        with self._lock:
            streamed = len(self._pcm)
            if self._closed or streamed == 0 or bytes(self._pcm) != wav_pcm[:streamed]:
                self._closed = True
                cancel_job, self._job = self._job, None
                invalid = True
                job = None
            else:
                self._closed = True
                rest = np.frombuffer(wav_pcm[streamed : len(wav_pcm) // BYTES * BYTES], dtype=np.int16)
                for offset in range(0, rest.size, STEP):
                    self._advance(rest[offset : offset + STEP])
                job = self._job
                if job is not None and job.interim:
                    self._job = None
        if invalid:
            if cancel_job is not None:
                cancel_job.future.cancel()
            return None
        if job is not None and not job.future.cancel():
            # Already running. Wait so final recognition never overlaps with it; pause jobs can also be reused.
            try:
                res = job.future.result(timeout=30)
            except Exception:
                if not job.interim:
                    return None
            else:
                if job.interim:
                    with self._lock:
                        self.background_ms += res[1]
                else:
                    self._job_done(job, job.future)
        with self._lock:
            audio_ms = len(wav_pcm) // BYTES * 1000 // RATE
            tail = self._tail
            start = self._pieces[-1].end if self._pieces else 0
            if tail is None and start == 0:
                return None  # nothing recognised yet: the whole file is the tail
            covered = tail.end if tail is not None else start
            reused = self._detector.is_clear and not self._detector.spoke_since(covered)
            if not reused:
                audio = wav_pcm[start * BYTES :]
        if not reused:
            try:
                text, ms = self._submit(audio, True).result(timeout=120)
            except Exception:
                return None
            tail = Piece(start, len(wav_pcm) // BYTES, text, ms)
        with self._lock:
            text = join_pieces(self._pieces + ([tail] if tail is not None else []))
            pieces = len(self._pieces) + (1 if tail is not None else 0)
        return LiveResult(text, pieces, reused, round(self.background_ms, 1), audio_ms) if text else None


# -- speculative clean-up ------------------------------------------------------------------------

_NUMBER_RE = re.compile(
    r"\d|[零〇一二三四五六七八九十百千万亿两]{2,}|第[一二三四五六七八九十]|[一二三四五六七八九十两][点月号日块元%％倍周年]"
)
_NEGATION_RE = re.compile(r"[不没沒别別无無非未勿甭]|n't\b|\b(?:no|not|never|none|without)\b", re.I)
_CORRECTION_RE = re.compile(
    r"错|改|算了|重说|重来|我是说|我的意思|应该是|就是说|更正|准确来说|确切说|等一下"
    r"|\b(?:i mean|actually|scratch that|sorry|wait)\b",
    re.I,
)


def risky_reasons(text: str) -> list[str]:
    """Numbers, negations and self-corrections: a clean-up prepared early is never used for these."""
    checks = (("number", _NUMBER_RE), ("negation", _NEGATION_RE), ("correction", _CORRECTION_RE))
    return [name for name, pattern in checks if pattern.search(text)]


class SpeculationLimiter:
    """At most `slots` early requests at once, and none for a while after the provider answers 429."""

    def __init__(self, slots: int = 2, cooldown_sec: float = 600.0) -> None:
        self._slots = slots
        self._cooldown = cooldown_sec
        self._lock = threading.Lock()
        self._active = 0
        self._blocked_until = 0.0
        self._unused_cny = 0.0
        self.stats: dict[str, int] = {}

    def count(self, name: str) -> None:
        with self._lock:
            self.stats[name] = self.stats.get(name, 0) + 1

    def acquire(self) -> bool:
        with self._lock:
            if time.monotonic() < self._blocked_until or self._active >= self._slots:
                return False
            self._active += 1
            return True

    def release(self, error: str | None = None) -> None:
        with self._lock:
            self._active -= 1
            if error and "429" in error:
                self._blocked_until = time.monotonic() + self._cooldown

    def add_unused_cost(self, cny: float) -> None:
        with self._lock:
            self._unused_cny += cny

    @property
    def snapshot(self) -> dict[str, Any]:
        with self._lock:
            return {
                **self.stats,
                "active": self._active,
                "unused_cost_cny": round(self._unused_cny, 5),
                "cooldown_sec": max(0, round(self._blocked_until - time.monotonic())),
            }


class Speculation:
    """One clean-up started while the user may still be talking. run(self) returns (result, error).

    `key` covers everything that shaped the request. Nothing is recorded until `settle` says where token usage goes.
    """

    def __init__(
        self, key: Any, run: Callable[["Speculation"], tuple[Any, str | None]], limiter: SpeculationLimiter
    ) -> None:
        self.key = key
        self.started = time.perf_counter()
        self.cancelled = threading.Event()
        self.first_token = threading.Event()
        self.error: str | None = None
        self._done = threading.Event()
        self._result: Any = None
        self._limiter = limiter
        self._lock = threading.Lock()
        self._usages: list[Any] = []
        self._sink: Callable[[Any], None] | None = None
        threading.Thread(target=self._work, args=(run,), name="polish-early", daemon=True).start()

    def _work(self, run: Callable[["Speculation"], tuple[Any, str | None]]) -> None:
        try:
            self._result, self.error = run(self)
        except Exception as exc:
            self.error = str(exc)[:120] or type(exc).__name__
        finally:
            self._limiter.release(self.error)
            self._done.set()

    def add_usage(self, usage: Any) -> None:
        with self._lock:
            if self._sink is None:
                self._usages.append(usage)
            else:
                self._sink(usage)

    def settle(self, sink: Callable[[Any], None]) -> None:
        with self._lock:
            self._sink = sink
            for usage in self._usages:
                sink(usage)
            self._usages.clear()

    def result(self, first_token_sec: float, total_sec: float = 12.0) -> Any | None:
        """Wait for the result. None if it failed or stalled; both limits count from its start."""
        while not self._done.is_set():
            age = time.perf_counter() - self.started
            if age >= total_sec or (age >= first_token_sec and not self.first_token.is_set()):
                self.cancelled.set()
                return None
            self._done.wait(0.01)
        return self._result if self.error is None and not self.cancelled.is_set() else None
