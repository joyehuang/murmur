"""Replays synthetic speech, where every character is a tone, through real worker threads."""

import sys
import threading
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
    assert 0 < len(said(seen[0])) < len(first) and first.startswith(said(seen[0]))
    assert first in [said(text) for text in seen] and seen[-1] == result.text


def test_continuous_speech_refreshes_preview_without_committing_or_early_polish(pool):
    speech = CHARS * 2  # 8 s of uninterrupted speech
    audio = silence(0.5) + speak(speech)
    seen, quiet, resumed = [], [], []
    session, result, _ = run(
        pool,
        audio,
        on_text=seen.append,
        on_quiet=quiet.append,
        on_resume=lambda: resumed.append(True),
    )
    heard = [said(text) for text in seen]
    assert len(heard) >= 2
    assert all(speech.startswith(part) and part for part in heard)
    assert heard[0] != heard[-1] and len(heard[0]) < len(heard[-1])
    assert not quiet and not resumed
    assert not session.is_quiet and session.quiet_text is None
    assert result is None  # interim results never commit or create a reusable tail


def test_interim_preview_does_not_change_reuse_or_final_result(pool):
    # Case 1: pause, then resume and speak continuously past 3 s without a final pause.
    first, second = "天地人和", CHARS + "山水"  # 1 s + 4.5 s
    audio_unpaused_end = silence(0.5) + speak(first) + silence(0.5) + speak(second)

    def replay(audio: bytes, interim_sec: float):
        seen, quiet, urgent = [], [], []

        def job(pcm: bytes, final: bool):
            urgent.append(final)
            return recognise(pcm), 1.0

        session = L.LiveSession(
            lambda pcm, final: pool.submit(job, pcm, final),
            on_text=seen.append,
            on_quiet=quiet.append,
            interim_sec=interim_sec,
        )
        for i in range(0, len(audio), 3200):
            session.feed(audio[i : i + 3200])
            pool.submit(lambda: None).result()
        return seen, quiet, session.finalize(audio), urgent

    seen_on, quiet_on, res_on, urgent_on = replay(audio_unpaused_end, 3.0)
    seen_off, quiet_off, res_off, urgent_off = replay(audio_unpaused_end, 0.0)
    assert len(seen_on) > len(seen_off)
    assert quiet_on == quiet_off == [first + "。"]
    assert res_on.text == res_off.text and said(res_on.text) == first + second
    assert res_on.pieces == res_off.pieces and res_on.tail_reused is False and res_off.tail_reused is False
    assert urgent_on[-1] is True and urgent_off[-1] is True

    # Case 2: continuous talk (> 3 s) followed by a real pause still reuses the pause tail identically.
    audio_paused_end = silence(0.5) + speak(CHARS) + silence(0.6)
    seen_on2, quiet_on2, res_on2, urgent_on2 = replay(audio_paused_end, 3.0)
    seen_off2, quiet_off2, res_off2, urgent_off2 = replay(audio_paused_end, 0.0)
    assert len(seen_on2) > len(seen_off2) == 1
    assert quiet_on2 == quiet_off2 == [res_off2.text]
    assert res_on2.text == res_off2.text and res_on2.pieces == res_off2.pieces == 1
    assert res_on2.tail_reused is True and res_off2.tail_reused is True
    assert not any(urgent_on2) and not any(urgent_off2)


def test_only_one_recognition_job_runs_at_a_time():
    lock = threading.Lock()
    active = 0
    max_active = 0
    calls = 0

    def slow_job(pcm: bytes, final: bool):
        nonlocal active, max_active, calls
        with lock:
            active += 1
            calls += 1
            max_active = max(max_active, active)
        try:
            time.sleep(0.04)
            return recognise(pcm), 40.0
        finally:
            with lock:
                active -= 1

    # Multi-worker pool exposes any overlap between interim, pause, and finalize jobs.
    with ThreadPoolExecutor(4) as multi_pool:
        first, second = CHARS * 4, CHARS  # 16 s committed piece + 4 s continuous tail
        part1 = silence(0.5) + speak(first) + silence(0.8)
        part2 = speak(second)
        audio = part1 + part2
        seen = []
        session = L.LiveSession(
            lambda pcm, final: multi_pool.submit(slow_job, pcm, final),
            on_text=seen.append,
            interim_sec=3.0,
        )
        for i in range(0, len(part1), 3200):
            session.feed(part1[i : i + 3200])
            time.sleep(0.002)
        # Let piece 1's pause job finish before resuming, then stream part2 fast so finalize overlaps an interim job.
        deadline = time.monotonic() + 2.0
        while not session.quiet_text and time.monotonic() < deadline:
            time.sleep(0.01)
        assert session.quiet_text is not None
        for i in range(0, len(part2), 3200):
            session.feed(part2[i : i + 3200])
            time.sleep(0.001)
        result = session.finalize(audio)

    assert max_active == 1 and calls >= 3
    assert result is not None and said(result.text) == first + second and result.pieces == 2
    assert len(seen) >= 2


def test_interim_failure_does_not_spam_or_break_pause_and_finalize(pool):
    attempts = []

    def flaky(pcm: bytes, final: bool):
        attempts.append((len(pcm), final))
        if len(attempts) == 1 and not final:
            raise RuntimeError("transient interim failure")
        return recognise(pcm), 1.0

    audio = silence(0.5) + speak(CHARS) + silence(0.6)  # 4 s speech then pause
    seen = []
    session = L.LiveSession(lambda pcm, final: pool.submit(flaky, pcm, final), on_text=seen.append, interim_sec=3.0)
    for i in range(0, len(audio), 3200):
        session.feed(audio[i : i + 3200])
        pool.submit(lambda: None).result()
    result = session.finalize(audio)
    # 1 failed interim at ~3 s + 1 pause job at ~4.3 s; no per-packet retry storm.
    assert len(attempts) == 2 and not any(final for _, final in attempts)
    assert result is not None and said(result.text) == CHARS and result.tail_reused
    assert seen == [result.text]


def test_running_interim_failure_during_finalize_preserves_committed_pieces():
    first, second = CHARS * 4, CHARS  # 16 s committed piece + 4 s continuous tail
    part1 = silence(0.5) + speak(first) + silence(0.8)
    part2 = speak(second)
    audio = part1 + part2
    arm_fail = threading.Event()
    started_interim = threading.Event()
    release_interim = threading.Event()

    with ThreadPoolExecutor(2) as multi_pool:
        def job(pcm: bytes, final: bool):
            if arm_fail.is_set() and not final:
                started_interim.set()
                release_interim.wait(timeout=5)
                raise RuntimeError("interim blew up during finalize")
            return recognise(pcm), 1.0

        session = L.LiveSession(lambda pcm, final: multi_pool.submit(job, pcm, final), interim_sec=3.0)
        for i in range(0, len(part1), 3200):
            session.feed(part1[i : i + 3200])
        deadline = time.monotonic() + 2.0
        while not session.quiet_text and time.monotonic() < deadline:
            time.sleep(0.01)
        assert session.quiet_text is not None

        arm_fail.set()
        for i in range(0, len(part2), 3200):
            session.feed(part2[i : i + 3200])
        assert started_interim.wait(timeout=2)
        finalize_result: list[L.LiveResult | None] = []
        t = threading.Thread(target=lambda: finalize_result.append(session.finalize(audio)))
        t.start()
        time.sleep(0.02)
        release_interim.set()
        t.join(timeout=5)

    assert finalize_result and finalize_result[0] is not None
    assert said(finalize_result[0].text) == first + second
    assert finalize_result[0].pieces == 2 and not finalize_result[0].tail_reused


def test_leading_and_pause_silence_do_not_trigger_premature_interim(pool):
    calls = []

    def job(pcm: bytes, final: bool):
        calls.append((len(pcm), final))
        return recognise(pcm), 1.0

    # 4 s leading silence + 1 s speech: < 3 s of actual speech, so zero interim jobs.
    audio1 = silence(4.0) + speak("天地人和")
    s1 = L.LiveSession(lambda pcm, final: pool.submit(job, pcm, final), interim_sec=3.0)
    for i in range(0, len(audio1), 3200):
        s1.feed(audio1[i : i + 3200])
        pool.submit(lambda: None).result()
    assert calls == []

    # 1 s speech + 4 s pause + 1 s resumed speech: only the single pause job runs; resuming resets the 3 s clock.
    audio2 = silence(0.5) + speak("天地人和") + silence(4.0) + speak("山水风云")
    s2 = L.LiveSession(lambda pcm, final: pool.submit(job, pcm, final), interim_sec=3.0)
    for i in range(0, len(audio2), 3200):
        s2.feed(audio2[i : i + 3200])
        pool.submit(lambda: None).result()
    assert len(calls) == 1


def test_interim_env_and_cloud_defaults(pool, monkeypatch):
    monkeypatch.delenv("LIVE_INTERIM_SEC", raising=False)
    monkeypatch.delenv("ASR_BACKEND", raising=False)
    assert L.resolve_interim_sec() == 3.0
    assert L.resolve_interim_sec(cloud=False) == 3.0
    assert L.resolve_interim_sec(cloud=True) == 0.0

    monkeypatch.setenv("ASR_BACKEND", "cloud")
    assert L.resolve_interim_sec() == 0.0
    assert L.resolve_interim_sec(cloud=False) == 3.0

    for off in ("0", "off", "false", "no", "OFF"):
        monkeypatch.setenv("LIVE_INTERIM_SEC", off)
        assert L.resolve_interim_sec(cloud=False) == 0.0

    monkeypatch.setenv("LIVE_INTERIM_SEC", "2.5")
    assert L.resolve_interim_sec(cloud=False) == 2.5
    assert L.resolve_interim_sec(cloud=True) == 2.5

    monkeypatch.setenv("LIVE_INTERIM_SEC", "not-a-number")
    assert L.resolve_interim_sec(cloud=False) == 3.0
    assert L.resolve_interim_sec(cloud=True) == 0.0

    # End-to-end check on LiveSession defaults driven by env vars (5 s continuous speech, no pauses).
    continuous = silence(0.5) + speak(CHARS + "天地人和")

    monkeypatch.delenv("LIVE_INTERIM_SEC", raising=False)
    monkeypatch.setenv("ASR_BACKEND", "cloud")
    seen_cloud: list[str] = []
    run(pool, continuous, on_text=seen_cloud.append)
    assert seen_cloud == []

    monkeypatch.setenv("ASR_BACKEND", "local")
    monkeypatch.setenv("LIVE_INTERIM_SEC", "0")
    seen_off: list[str] = []
    run(pool, continuous, on_text=seen_off.append)
    assert seen_off == []

    monkeypatch.setenv("LIVE_INTERIM_SEC", "2.0")
    seen_2s: list[str] = []
    run(pool, continuous, on_text=seen_2s.append)
    assert len(seen_2s) >= 2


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
