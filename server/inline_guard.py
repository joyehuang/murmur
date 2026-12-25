"""Inline-dictation guards. Pure functions.

Feishu reports text after the caret on every dictation, so ordinary speech was polished in inline_replace mode,
whose "output the smallest fragment" rule made the LLM return one word ("tabs") for a 15 s utterance.
"""

from __future__ import annotations

import re

# Editors keep these in otherwise empty fields; str.strip() does not remove them.
_INVISIBLE_RE = re.compile("[\u200b\u2060\ufeff\ufffc]")
_UNIT_RE = re.compile(r"[\u3400-\u9fff]|[A-Za-z0-9]+(?:[.\-_'][A-Za-z0-9]+)*")

MIN_SPOKEN_UNITS = 8
MIN_KEPT_RATIO = 0.5


def visible(text: str | None) -> str | None:
    """Drop invisible editor filler. None stays None."""
    return _INVISIBLE_RE.sub("", text) if text else text


def units(text: str | None) -> int:
    """CJK characters plus Latin/number words."""
    return len(_UNIT_RE.findall(text or ""))


def collapsed(spoken: str, polished: str) -> bool:
    """True when the polisher threw away most of what was said."""
    said = units(spoken)
    return said >= MIN_SPOKEN_UNITS and units(polished) < said * MIN_KEPT_RATIO
