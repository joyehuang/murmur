"""Decision-API driven polish-level router (light / medium / restructure).

Length alone does not decide whether an utterance needs a Typeless-style global rewrite: a long but
linear sentence should stay faithful, while a short one with a self-reversal ("…算了也不用，就…") needs
the earlier half deleted. gemini-decision-2 judges the *shape* of the speech (self-correction, restarts,
topic jumps, implicit list structure, filler density) plus the focused-app context.

Latency design (speculative routing): the DeepSeek polish starts immediately with the heuristic mode
while the Decision API runs in parallel. When they agree (the common case) the router costs 0ms; when
they disagree the speculative result is discarded and the decided mode is polished, so the extra cost is
only paid when the decision changes the output. Decision failures / timeouts fall back to the heuristic.
Only text + app name/tier go to the Decision API — never lexicon, screen context or owner data.
"""

from __future__ import annotations

import inspect
import os
import re
import threading
import time
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeout
from typing import Any, Callable

import requests

from requests.adapters import HTTPAdapter

from gatekeeper import DECISION_API_URL, DECISION_MODEL, classify_app_context, load_decision_api_key

ROUTER_ENABLED = os.environ.get("POLISH_DECISION_ROUTER", "1").strip().lower() not in ("0", "false", "no")
ROUTER_TIMEOUT_SEC = float(os.environ.get("POLISH_DECISION_TIMEOUT_SEC", "0.9"))
ROUTER_MIN_UNITS = int(os.environ.get("POLISH_DECISION_MIN_UNITS", "16"))

DISCURSIVE_MIN_UNITS = 100

# Spoken signposts of someone talking through several points: "另外一个点", "回到前面说的", and questions the
# speaker answers right away ("我做了什么？首先…").
_DISCOURSE_MARKER_RE = re.compile(
    r"(?:另外|还有|再有|再|另)(?:的)?(?:一个|一)(?:小)?(?:点|个点|方面|件事)"
    r"|回到(?:我)?(?:前面|刚才|刚刚|上面|一开始)"
    r"|(?:前面|刚才|刚刚)(?:来)?(?:说|讲|提)(?:的|到|过)"
    r"|(?:是什么|为什么|怎么做|做了什么|什么意思)[^，,。.？?\n]{0,12}[？?]\s*(?:首先|第一|其实|就是|因为|主要)"
)


def count_discourse_markers(text: str) -> int:
    return len(_DISCOURSE_MARKER_RE.findall(text or ""))


_CN_DIGITS = "零一二三四五六七八九"
# "Opus五点六". Not clock times: "Zoom 三点五十分", "Slack 五点一刻".
_SPOKEN_VERSION_RE = re.compile(rf"(?<=[A-Za-z])(\s*)([{_CN_DIGITS}])点([{_CN_DIGITS}])(?![{_CN_DIGITS}十百刻分])")


def spoken_versions_to_digits(text: str) -> str:
    """A rewrite may swap a spelled-out version for another one from the word list; digits survive."""
    return _SPOKEN_VERSION_RE.sub(
        lambda m: f"{m[1] or ' '}{_CN_DIGITS.index(m[2])}.{_CN_DIGITS.index(m[3])}", text
    )


def strip_outline(text: str) -> str:
    """Keep only the draft. Returns "" when the reply stopped inside the outline, so the caller pastes the raw words."""
    if "<final>" in text:
        text = text.split("<final>", 1)[1]
    elif "<plan>" in text:
        text = text.split("</plan>", 1)[1] if "</plan>" in text else ""
    return text.replace("</final>", "").strip()


POLISH_LEVEL_QUESTIONS: dict[str, Any] = {
    "polish_level": {
        "type": "choice",
        "instructions": (
            "Choose how aggressively a voice-dictation polisher should rewrite this raw speech transcript "
            "(Chinese/English mixed). Judge the SHAPE of the speech, not its length: self-corrections, "
            "abandoned half-sentences, restarts, topic jumps, repeated filler, and implicit lists need a "
            "global rewrite; clean linear speech must stay faithful. Consider the focused app: messages to "
            "people should keep the speaker's voice; prompts/instructions to AI tools and notes benefit from "
            "a clean, well-organized rewrite when the speech is messy."
        ),
        "criteria": {
            "light": (
                "Already clean and linear: only homophone/typo fixes and punctuation are needed. Short "
                "replies, single clear statements or questions, chat messages with no rambling."
            ),
            "medium": (
                "Clear linear intent with minor filler words, stutters, or choppy phrasing; trim fillers "
                "and smooth transitions without major structural reorganization."
            ),
            "restructure": (
                "Messy thinking-aloud or disorganized speech: the speaker overturns or abandons something "
                "said earlier (算了/不用/不对/重说/不是/哦对), restarts sentences, states things in inverted or "
                "scattered order, chains clauses loosely with repeated 然后/就是, jumps between topics, repeats "
                "words (这个这个), lists multiple requests/points loosely, or talks through several points with "
                "spoken signposts (另外一个点/还有一个点/回到前面说的/…是什么？首先…). Needs a Typeless-style paragraph-"
                "level logical rewrite: keep only the final intent, delete overturned/abandoned parts, "
                "regroup related points into clean causal/parallel order, and split into natural paragraphs "
                "or numbered points."
            ),
        },
    },
    "has_self_correction": {
        "type": "noul",
        "instructions": (
            "Does the speaker overturn, retract, or replace something they said earlier in this transcript "
            "(e.g. '…算了也不用，就…', '不对，应该是…', '还是…吧'), or abandon a sentence midway?"
        ),
        "criteria": {
            "true_description": "Yes: an earlier idea/instruction is retracted, replaced, or left unfinished.",
            "false_description": "No: every part of the transcript is still meant; no retraction or abandoned clause.",
        },
    },
}

_VALID = ("light", "medium", "restructure")
_session_local = threading.local()
_EXECUTOR = ThreadPoolExecutor(max_workers=8, thread_name_prefix="polish-router")


def _session() -> requests.Session:
    s = getattr(_session_local, "s", None)
    if s is None:
        s = requests.Session()
        adapter = HTTPAdapter(pool_connections=8, pool_maxsize=8, pool_block=False)
        s.mount("https://", adapter)
        s.mount("http://", adapter)
        s.headers.update({"Connection": "keep-alive"})
        _session_local.s = s
    return s


def decide_polish_level(
    text: str,
    *,
    heuristic_mode: str,
    signals: dict[str, Any] | None = None,
    app_name: str | None = None,
    bundle_id: str | None = None,
    timeout_s: float = ROUTER_TIMEOUT_SEC,
) -> dict[str, Any]:
    """Return {mode, ms, probs, self_correction, engine} or {error, ms}."""
    key = load_decision_api_key()
    if not key:
        return {"error": "no_decision_key", "ms": 0.0, "request_sent": False}
    tier, _hint = classify_app_context(app_name, bundle_id)
    sig = signals or {}
    input_text = "\n".join(
        [
            f"focused_app: {app_name or 'unknown'}" + (f" ({bundle_id})" if bundle_id else ""),
            f"app_context_tier: {tier}",
            f"heuristic: mode={heuristic_mode} units={sig.get('units')} reasons={','.join(sig.get('reasons') or [])}",
            f"transcript: {text[:1500]}",
        ]
    )
    payload = {
        "model": DECISION_MODEL,
        "input": [{"type": "text", "text": input_text}],
        "questions": POLISH_LEVEL_QUESTIONS,
    }
    t0 = time.perf_counter()
    usage: dict[str, Any] = {}
    try:
        resp = _session().post(
            DECISION_API_URL,
            json=payload,
            headers={"Content-Type": "application/json", "x-goog-api-key": key},
            timeout=(0.6, timeout_s),
        )
        ms = round((time.perf_counter() - t0) * 1000, 1)
        if resp.status_code != 200:
            return {"error": f"HTTP {resp.status_code}", "ms": ms, "engine": DECISION_MODEL, "request_sent": True}
        body = resp.json()
        answers = body.get("answers") or {}
        if isinstance(body.get("usage"), dict):
            usage = body["usage"]
    except Exception as exc:
        return {"error": str(exc)[:100], "ms": round((time.perf_counter() - t0) * 1000, 1), "engine": DECISION_MODEL, "request_sent": True}
    lvl = answers.get("polish_level") or {}
    choice = str(lvl.get("choice") or "")
    probs = {k: round(float(v), 3) for k, v in (lvl.get("probabilities") or {}).items()}
    p_corr = float((answers.get("has_self_correction") or {}).get("noul", 0.0))
    if choice not in _VALID:
        return {"error": f"bad_choice:{choice}", "ms": ms, "engine": DECISION_MODEL, "usage": usage, "request_sent": True}
    mode = choice
    units = int(sig.get("units") or 0)
    # Calibration:
    # 1) Confident retraction always gets the global rewrite (fixes "还留着被推翻的前半句").
    # 2) Multi-sentence disorganized speech where restructure probability is substantial and
    #    the heuristic already flagged restructure should not fall back to conservative medium.
    if p_corr >= 0.7 and mode != "restructure" and units >= 20:
        mode = "restructure"
    elif (
        mode == "medium"
        and heuristic_mode == "restructure"
        and units >= 45
        and probs.get("restructure", 0.0) >= 0.30
    ):
        mode = "restructure"
    return {
        "mode": mode,
        "raw_choice": choice,
        "probs": probs,
        "self_correction": round(p_corr, 3),
        "ms": ms,
        "engine": DECISION_MODEL,
        "app_tier": tier,
        "usage": usage,
        "request_sent": True,
    }


def needs_decision(text_units: int, signals: dict[str, Any], heuristic_mode: str, requested_mode: str | None,
                   has_inline: bool) -> str | None:
    """None -> ask the Decision API; otherwise the reason for the 0ms fast path."""
    if not ROUTER_ENABLED:
        return "router_disabled"
    if has_inline:
        return "inline"
    if requested_mode and requested_mode.lower() not in ("auto", ""):
        return "explicit_mode"
    reasons = signals.get("reasons") or []
    if text_units < ROUTER_MIN_UNITS and not reasons:
        return "short_clean"
    if signals.get("discursive") and heuristic_mode == "restructure":
        return "discursive_long"
    return None


DUAL_SPECULATION = os.environ.get("POLISH_DUAL_SPECULATION", "1").strip().lower() not in ("0", "false", "no")


def _klass(mode: str) -> str:
    return "rewrite" if mode == "restructure" else "faithful"


def _invoke_polish(
    polish_fn: Callable[..., tuple[Any, ...]],
    mode: str,
    cancel_event: threading.Event,
) -> tuple[Any, ...]:
    try:
        sig = inspect.signature(polish_fn)
        params = list(sig.parameters.values())
        accepts_kw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params) or "cancel_event" in sig.parameters
        accepts_two_pos = (
            any(p.kind == inspect.Parameter.VAR_POSITIONAL for p in params)
            or sum(
                1 for p in params
                if p.kind in (inspect.Parameter.POSITIONAL_ONLY, inspect.Parameter.POSITIONAL_OR_KEYWORD)
            ) >= 2
        )
    except (TypeError, ValueError):
        accepts_kw, accepts_two_pos = False, False
    if accepts_kw:
        return polish_fn(mode, cancel_event=cancel_event)
    if accepts_two_pos:
        return polish_fn(mode, cancel_event)
    return polish_fn(mode)


def route_and_polish(
    polish_fn: Callable[..., tuple[Any, ...]],
    *,
    text_for_decision: str,
    heuristic_mode: str,
    signals: dict[str, Any],
    app_name: str | None,
    bundle_id: str | None,
    executor: ThreadPoolExecutor | None = None,
    speculative: bool = False,
) -> tuple[tuple[Any, ...], dict[str, Any]]:
    """Speculatively polish while the Decision API decides; polish_fn(mode[, cancel_event]) -> polish tuple.

    light and medium are both faithful levels: a disagreement between them keeps the speculative result.
    In the ambiguous band (heuristic medium/restructure) both the faithful and the rewrite version are
    polished in parallel unless `speculative=True` (early/live speculation runs heuristic_mode only),
    so the decision only *selects* (0ms added) and cancels losing branches immediately."""
    pool = executor or _EXECUTOR
    t0 = time.perf_counter()
    spec_modes = [heuristic_mode]
    if DUAL_SPECULATION and not speculative:
        if heuristic_mode == "medium":
            spec_modes.append("restructure")
        elif heuristic_mode == "restructure":
            spec_modes.append("medium")
    cancel_events: dict[str, threading.Event] = {m: threading.Event() for m in spec_modes}
    futures = {m: pool.submit(_invoke_polish, polish_fn, m, cancel_events[m]) for m in spec_modes}
    dec_future = pool.submit(
        decide_polish_level,
        text_for_decision,
        heuristic_mode=heuristic_mode,
        signals=signals,
        app_name=app_name,
        bundle_id=bundle_id,
    )
    try:
        decision = dec_future.result(timeout=ROUTER_TIMEOUT_SEC + 0.3)
    except FutureTimeout:
        decision = {"error": "timeout", "ms": round((time.perf_counter() - t0) * 1000, 1), "engine": DECISION_MODEL, "request_sent": True}
    router: dict[str, Any] = {"heuristic": heuristic_mode, "speculated": spec_modes, **decision}
    target = decision.get("mode") or heuristic_mode
    chosen = target if target in futures else next(
        (m for m in spec_modes if _klass(m) == _klass(target)), None
    )
    if chosen is not None:
        for m, ev in cancel_events.items():
            if m != chosen:
                ev.set()
                futures[m].cancel()
        router["final"] = chosen
        router["speculative_hit"] = True
        return futures[chosen].result(), router
    for m, ev in cancel_events.items():
        ev.set()
        futures[m].cancel()
    router["final"] = target
    router["speculative_hit"] = False
    result = _invoke_polish(polish_fn, target, threading.Event())
    router["reroute_ms"] = round((time.perf_counter() - t0) * 1000, 1)
    return result, router
