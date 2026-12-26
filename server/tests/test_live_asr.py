"""Replays synthetic speech, where every character is a tone, through real worker threads."""

import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import live_asr as L

CHARS = "天地人和山水风云日月星辰花草树木"
UNIT = L.RATE // 4


def speak(text: str, level: float = 0.3) -> bytes:
    t = np.arange(UNIT) / L.RATE
    waves = [np.sin(2 * np.pi * 200 * (CHARS.index(c) + 1) * t) * level for c in text]
    return (np.concatenate(waves) * 32767).astype(np.int16).tobytes()


def silence(sec: float) -> bytes:
    noise = np.random.default_rng(0).normal(0, 12, int(sec * L.RATE))
    return noise.astype(np.int16).tobytes()


def recognise(pcm: bytes) -> str:
    x = np.frombuffer(pcm, dtype=np.int16).astype(np.float32)
    out, step, votes, previous = "", UNIT // 5, 0, None
    for i in range(0, x.size - step + 1, step):
        part = x[i : i + step]
        k = None
        if np.sqrt(np.mean(part * part)) > 100:
            k = round(np.argmax(np.abs(np.fft.rfft(part))) * L.RATE / step / 200) - 1
        votes = votes + 1 if k == previous else 1
        previous = k
        if k is not None and votes == 3 and 0 <= k < len(CHARS):
            out += CHARS[k]
    return out + "。" if out else ""


@pytest.fixture
def pool():
    with ThreadPoolExecutor(1) as executor:
        yield executor


def run(pool, audio: bytes, streamed: int | None = None, model_sec: float = 0.0, **callbacks):
    urgent = []

    def job(pcm: bytes, final: bool):
        urgent.append(final)
        time.sleep(model_sec)
        return recognise(pcm), 1.0

    session = L.LiveSession(lambda pcm, final: pool.submit(job, pcm, final), **callbacks)
    for i in range(0, streamed if streamed is not None else len(audio), 3200):
        session.feed(audio[i : i + 3200])
        pool.submit(lambda: None).result()  # recognition keeps up with speech
    return session, session.finalize(audio), urgent


def said(text: str) -> str:
    return "".join(c for c in text if c in CHARS)


def test_long_dictation_is_split_and_nothing_is_lost(pool):
    first, second, third = CHARS * 4, CHARS[::-1] * 4, "天地人和"
    audio = silence(0.5) + speak(first) + silence(0.8) + speak(second) + silence(1.2) + speak(third) + silence(0.6)
    seen = []
    _, result, urgent = run(pool, audio, on_text=seen.append)
    assert said(result.text) == first + second + third
    assert result.pieces == 3 and result.tail_reused and not any(urgent)
    assert result.text.count("，") == 1 and result.text.count("。") == 2  # 0.8 s is a comma, 1.2 s a full stop
    assert said(seen[0]) == first and seen[-1] == result.text


def test_quiet_ending_is_not_taken_for_silence(pool):
    audio = silence(0.5) + speak("天地人和") + silence(0.5) + speak("山水", level=0.004)
    _, result, _ = run(pool, audio)
    assert not result.tail_reused


def test_key_press_at_the_end_is_not_new_speech(pool):
    audio = silence(0.5) + speak("天地人和") + silence(0.5) + speak("山")[: L.RATE * L.BYTES // 25] + silence(0.1)
    events = []
    _, result, _ = run(pool, audio, on_resume=lambda: events.append("resume"))
    assert said(result.text) == "天地人和" and result.tail_reused and not events


def test_pauses_in_loud_noise_are_not_trusted(pool):
    noise = np.random.default_rng(1).normal(0, 2500, L.RATE // 2).astype(np.int16).tobytes()
    _, result, _ = run(pool, noise + speak("天地人和", level=0.3) + noise)
    assert result is None or not result.tail_reused


def test_speech_after_the_last_pause_is_recognised_again(pool):
    audio = silence(0.5) + speak("天地人和") + silence(0.5) + speak("山水")
    _, result, urgent = run(pool, audio, model_sec=0.01)
    assert said(result.text) == "天地人和山水"
    assert not result.tail_reused and urgent[-1] is True


def test_audio_that_never_arrived_live_is_still_used(pool):
    audio = silence(0.5) + speak("天地人和") + silence(0.5) + speak("山水") + silence(0.3)
    cut = len(silence(0.5) + speak("天地人和") + silence(0.5))
    _, result, _ = run(pool, audio, streamed=cut // 3200 * 3200)
    assert said(result.text) == "天地人和山水"


def test_any_mismatch_falls_back_to_the_whole_file(pool):
    audio = silence(0.5) + speak("天地人和") + silence(0.5)
    session, _, _ = run(pool, audio)
    assert session.finalize(audio) is None  # a session is used once
    other = L.LiveSession(lambda pcm, final: pool.submit(lambda: (recognise(pcm), 1.0)))
    other.feed(audio)
    assert other.finalize(silence(3)) is None


def test_quiet_is_reported_once_per_pause_and_resume_cancels(pool):
    events = []
    audio = silence(0.5) + speak("天地") + silence(0.6) + speak("人和") + silence(0.6)
    run(pool, audio, on_quiet=lambda text: events.append(said(text)), on_resume=lambda: events.append("resume"))
    assert events == ["天地", "resume", "天地人和"]


def test_failed_recognition_waits_for_the_next_pause():
    calls = []

    def fail(pcm, final):
        calls.append(final)
        future = L.Future()
        future.set_exception(RuntimeError("offline"))
        return future

    session = L.LiveSession(fail)
    audio = silence(0.5) + speak("天地") + silence(2) + speak("人和") + silence(2)
    for i in range(0, len(audio), 3200):
        session.feed(audio[i : i + 3200])
    assert calls == [False, False]
    assert session.finalize(audio) is None


@pytest.mark.parametrize(
    "text, reasons",
    [
        ("帮我看一下这个页面", []),
        ("预算是两千块", ["number"]),
        ("改到 3 点", ["number", "correction"]),
        ("这个先别发", ["negation"]),
        ("I don't think so", ["negation"]),
    ],
)
def test_risky_reasons(text, reasons):
    assert L.risky_reasons(text) == reasons


def test_429_pauses_speculation():
    limiter = L.SpeculationLimiter(slots=1)
    assert limiter.acquire() and not limiter.acquire()
    limiter.release("HTTP 500")
    assert limiter.acquire()
    limiter.release("HTTP 429")
    assert not limiter.acquire()
