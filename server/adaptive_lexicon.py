"""Murmur self-evolving personal lexicon (owner-only).

Three loops, none of which may block the dictation hot path:

1. Learning (async): user post-paste edits (Murmur AX revision), LLM polish diffs mined from
   history, high-frequency identifiers in the owner's own polished text, and screen-context terms that
   the polish model actually adopted. Every observation becomes a vote on a (wrong -> right) fix or a
   term; confidence grows with votes, shrinks with rejections (the user editing a fix back).
2. Context capture: per-request window title / visible text / caret text -> high-signal identifiers and
   CJK n-grams that are homophones of a span of the raw transcript. Screen text is never persisted.
3. Recall: phonetic (fuzzy pinyin + English consonant skeleton) inverted index over every entry, so even
   5k entries yield a Top-K (<=12) hint line appended to the *user* message. The system prompt stays a
   fixed prefix (KV cache) no matter how large the lexicon grows.

4. Write-back: `learn()` takes explicit (wrong -> right) fixes from outside dictation (an agent's
   `murmur_learn`, source "pi_context": strong, active at once, priority-boosted in recall, but never a user
   vote so it alone never becomes a blind auto-apply rule) and hot-swaps the index synchronously.

Guest isolation: callers only use this module for the owner channel (include_owner_lexicon=True); the
store lives in the owner's data dir. Only its active entries (`export_learned`) travel to a peer server, inside
the owner-token-only `owner_lexicon_sync.json` (`learned` key, 0600), where `SyncedLearnedRecall` serves them
as owner-channel user-message hints only.
"""

from __future__ import annotations

import datetime as dt
import difflib
import json
import math
import re
import sqlite3
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from functools import lru_cache
from pathlib import Path
from typing import Any, Callable, Iterable

try:
    from pypinyin import lazy_pinyin

    _HAS_PINYIN = True
except Exception:  # pragma: no cover - degrade to exact-only CJK matching
    _HAS_PINYIN = False

    def lazy_pinyin(text: str, **_kw: Any) -> list[str]:  # type: ignore[misc]
        return list(text)


CJK_RE = re.compile(r"[㐀-鿿]")
CJK_RUN_RE = re.compile(r"[㐀-鿿]+")
ASCII_TOKEN_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.\-_+']*")
UNIT_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.\-_+']*|[㐀-鿿]|\s+|.", re.S)
NUMERIC_RE = re.compile(r"^[\d.,%\s零〇一二两三四五六七八九十百千万亿点]+$")

TOP_K_DEFAULT = 12
ACTIVE_CONFIDENCE = 0.5

# Vote weights per observation source. Confidence = 1 - exp(-sum(weighted votes)) - rejections penalty.
SOURCE_WEIGHTS = {
    "user_edit": 1.0,  # the owner manually fixed pasted text (strongest signal)
    "manual": 3.0,  # explicit add via API
    "screen_adopted": 0.45,  # screen-context hint that the polish model adopted
    "polish_diff": 0.35,  # LLM polish corrected raw ASR (mined from history)
    "history_term": 0.18,  # identifier recurring in owner's own polished text (per utterance)
    # An agent corrected a sound-alike ASR error from conversation context (POST /v1/lexicon/learn).
    # Strong (active at once) but never counted as a user vote, so it alone never becomes a blind auto-apply.
    "pi_context": 2.0,
}
# Owner-confirmed evidence: these entries get a recall priority boost and may use cross-script fuzzy matching.
PRIORITY_SOURCES = ("user_edit", "manual", "pi_context")
# Set by the owner. Such an entry is neither recalled nor learned again; only an explicit "manual" add revives it.
BLOCKED_STATUSES = ("disabled", "deleted")
LEARN_MAX_LEN = 48
LEARN_CATEGORIES = ("model", "product", "project", "person", "tech", "place", "other")


# --------------------------------------------------------------------------------------------
# Phonetic keys
# --------------------------------------------------------------------------------------------

def _fuzzy_syllable(s: str) -> str:
    s = s.lower()
    if s[:2] in ("zh", "ch", "sh"):
        s = s[0] + s[2:]
    if s[:1] == "l":
        s = "n" + s[1:]
    elif s[:1] == "f":
        s = "h" + s[1:]
    if len(s) >= 3 and s.endswith("ng") and s[-3] in "aei":
        s = s[:-1]
    return s


def _initial(s: str) -> str:
    m = re.match(r"[^aeiouv]*", s)
    return m.group(0) if m else ""


def syllables_close(a: str, b: str) -> bool:
    """Fuzzy-equal, or same initial with a similar final (mai/man, jing/jin)."""
    fa, fb = _fuzzy_syllable(a), _fuzzy_syllable(b)
    if fa == fb:
        return True
    ia, ib = _initial(fa), _initial(fb)
    if ia != ib or not ia:
        return False
    return difflib.SequenceMatcher(None, fa[len(ia):], fb[len(ib):]).ratio() >= 0.5


def cjk_syllables(text: str) -> list[str]:
    """One toneless pinyin syllable per CJK char (non-CJK chars dropped)."""
    out: list[str] = []
    for run in CJK_RUN_RE.findall(text or ""):
        syl = lazy_pinyin(run)
        if len(syl) != len(run):  # defensive: keep 1:1 alignment
            syl = [lazy_pinyin(ch)[0] for ch in run]
        out.extend(x.lower() for x in syl)
    return out


_PHON_MAP = (("ph", "f"), ("ck", "k"), ("sch", "sk"), ("tion", "sn"), ("sh", "s"), ("ch", "k"))
_PHON_CHAR = {"c": "k", "q": "k", "g": "k", "x": "ks", "z": "s", "b": "p", "d": "t", "v": "f"}


def compact_ascii(text: str) -> str:
    return re.sub(r"[^a-z0-9]", "", (text or "").lower())


def phon_key(text: str) -> str:
    """Crude English consonant skeleton: vowels/w/h/y dropped, voiced->voiceless, repeats collapsed."""
    s = compact_ascii(text)
    for a, b in _PHON_MAP:
        s = s.replace(a, b)
    out: list[str] = []
    for ch in s:
        if ch in "aeiouywh":
            continue
        ch = _PHON_CHAR.get(ch, ch)
        for c in ch:
            if not out or out[-1] != c:
                out.append(c)
    return "".join(out)


_VOWELS = set("aeiou")


def heads_match(a: str, b: str) -> bool:
    """Same first letter, or both vowel-initial (Amber/Ember, Ollama/Allama): English ASR swaps lead vowels."""
    if not a or not b:
        return False
    return a[0] == b[0] or (a[0] in _VOWELS and b[0] in _VOWELS)


# Spelled-out letters that rhyme (B/D/P/T/E/V... all "-ee"): "Card D" is routinely heard as "Card B".
_LETTER_CLASS = {}
for _cls, _letters in (("ee", "bcdegptvz"), ("ay", "ajk"), ("eh", "flmnsx"), ("ai", "iy"), ("oo", "quw"), ("o", "o"), ("ar", "r"), ("aitch", "h")):
    for _ch in _letters:
        _LETTER_CLASS[_ch] = _cls


@lru_cache(maxsize=4096)
def letter_key(text: str) -> str:
    """Token skeleton where single spelled letters collapse to their rhyme class; '' if no single letter."""
    toks = ASCII_TOKEN_RE.findall(text or "")
    if not any(len(t) == 1 and t.isalpha() for t in toks):
        return ""
    return " ".join(f"<{_LETTER_CLASS.get(t.lower(), t.lower())}>" if len(t) == 1 and t.isalpha() else t.lower() for t in toks)


@lru_cache(maxsize=2048)
def _syllable_phon(syl: str) -> str:
    return phon_key(syl)


def _collapse(s: str) -> str:
    out: list[str] = []
    for c in s:
        if not out or out[-1] != c:
            out.append(c)
    return "".join(out)


def is_cjk_text(s: str) -> bool:
    return bool(s) and not re.search(r"[A-Za-z0-9]", s) and bool(CJK_RE.search(s))


def is_ascii_text(s: str) -> bool:
    return bool(s) and not CJK_RE.search(s) and bool(re.search(r"[A-Za-z]", s))


# Everyday words that only look like a learned alias ("tabs" ~ "Tabless" -> Typeless): exact aliases only.
_PLAIN_WORDS = {"tab", "tabs"}
_COMMON_ALLCAPS = {"OK", "AI", "PM", "AM", "TV", "ID", "UI", "IT", "US", "UK", "THE", "AND", "LOL", "OMG"}


def looks_like_identifier(tok: str) -> bool:
    """High-signal token: CamelCase, has digit+letter, dotted/hyphenated name, or ALLCAPS acronym."""
    t = tok.strip(".-_+'")
    if len(t) < 2 or not re.search(r"[A-Za-z]", t):
        return False
    if re.search(r"[a-z][A-Z]", t):  # YouTube, TypeScript, iPhone
        return True
    if re.search(r"\d", t) and re.search(r"[A-Za-z]", t) and len(t) >= 3:  # gpt4, phase5
        return True
    if re.search(r"[A-Za-z][.\-_][A-Za-z]", t):  # example.dev, mlx-audio
        return True
    if t.isupper() and len(t) >= 2 and t not in _COMMON_ALLCAPS and len(t) <= 8:
        return True
    return False


# --------------------------------------------------------------------------------------------
# Entries / index
# --------------------------------------------------------------------------------------------

@dataclass
class Entry:
    eid: str  # "db:<id>" or "seed:<n>"
    kind: str  # term | fix
    wrong: str
    right: str
    confidence: float
    hits: int
    source: str
    pinned: bool = False
    auto_apply: bool = False
    prio: float = 0.0  # owner-confirmed evidence (user_edit/manual/pi_context counts), drives the recall boost
    # derived match surfaces: list of (surface_text, script, syllables|None, compact, phon)
    surfaces: list[tuple[str, str, tuple[str, ...] | None, tuple[str, ...] | None, str, str]] = field(
        default_factory=list
    )


def _surface_for(text: str) -> tuple[str, str, tuple[str, ...] | None, tuple[str, ...] | None, str, str] | None:
    text = (text or "").strip()
    if not text:
        return None
    if is_cjk_text(text):
        syl = cjk_syllables(text)
        if len(syl) < 2:
            return None
        return (text, "cjk", tuple(syl), tuple(_fuzzy_syllable(s) for s in syl), "", "")
    comp = compact_ascii(text)
    if len(comp) < 3 and not looks_like_identifier(text):
        return None
    if not comp:
        return None
    return (text, "ascii", None, None, comp, phon_key(text))


def _cjk_keys(fz: tuple[str, ...]) -> set[str]:
    keys = {f"{fz[i]}|{fz[i + 1]}" for i in range(len(fz) - 1)}
    keys |= {f"{fz[i]}|*|{fz[i + 2]}" for i in range(len(fz) - 2)}
    return keys


def _ascii_keys(comp: str, ph: str) -> set[str]:
    keys = {f"c:{comp[i:i + 3]}" for i in range(max(1, len(comp) - 2))} if comp else set()
    if len(ph) >= 2:
        keys |= {f"p:{ph[i:i + 2]}" for i in range(len(ph) - 1)}
    return keys


class PhoneticIndex:
    def __init__(self, entries: list[Entry], blocked_terms: frozenset[str] = frozenset()):
        self.entries = entries
        self.known_terms = {e.right.lower() for e in entries if e.kind == "term"}
        # Words that are always replaced, so no hint may lead to them (unless the fix only changes the case).
        self.replaced = {
            e.wrong.lower() for e in entries if e.auto_apply and e.wrong and e.wrong.lower() != e.right.lower()
        }
        # Terms the owner switched off: seeing one on screen must not bring it back.
        self.blocked_terms = blocked_terms
        self.postings: dict[str, list[tuple[int, int]]] = {}
        # Cross-script (CJK transcript span -> English target) candidates, keyed by consonant skeleton.
        # Only owner-confirmed learned targets: seeds keep their old (exact/phonetic) behaviour.
        self.xs_by_phon: dict[str, list[int]] = {}
        for ei, e in enumerate(entries):
            surfaces = []
            for txt in {e.right, e.wrong} - {""}:
                sf = _surface_for(txt)
                if sf:
                    surfaces.append(sf)
            e.surfaces = surfaces
            for si, sf in enumerate(surfaces):
                keys = _cjk_keys(sf[3]) if sf[1] == "cjk" else _ascii_keys(sf[4], sf[5])
                for k in keys:
                    self.postings.setdefault(k, []).append((ei, si))
            if e.prio > 0 and not e.pinned and is_ascii_text(e.right):
                comp, ph = compact_ascii(e.right), phon_key(e.right)
                if 4 <= len(comp) <= 14 and len(ph) >= 2:
                    self.xs_by_phon.setdefault(ph, []).append(ei)


@dataclass
class _RawView:
    text: str
    # n -> {fuzzy syllable tuple: [(chars, toneless syllables)]}
    cjk_exact: dict[int, dict[tuple[str, ...], list[tuple[str, tuple[str, ...]]]]]
    # n -> {fuzzy tuple with one position wildcarded: [(chars, syl, fz)]}  (n >= 3 only)
    cjk_wild: dict[int, dict[tuple[str, ...], list[tuple[str, tuple[str, ...], tuple[str, ...]]]]]
    cjk_keys: set[str]
    ascii_windows: list[tuple[str, str, str]]  # (surface, compact, phon)
    ascii_key_windows: dict[str, list[int]]
    ascii_keys: set[str]
    # consonant skeleton of romanized CJK windows (2-4 chars) -> [(chars, toneless pinyin joined)]
    xs_windows: dict[str, list[tuple[str, str]]] = field(default_factory=dict)


MAX_VIEW_CJK_CHARS = 900  # long dictations: only the first ~900 CJK chars feed the matcher (bounded cost)
MAX_XS_CJK_CHARS = 300  # cross-script windows: first ~300 CJK chars only (per-syllable cached skeletons)


def _raw_view(text: str, max_n: int = 6, xs_phons: "set[str] | dict[str, Any] | None" = None) -> _RawView:
    cjk_exact: dict[int, dict[tuple[str, ...], list[tuple[str, tuple[str, ...]]]]] = {}
    cjk_wild: dict[int, dict[tuple[str, ...], list[tuple[str, tuple[str, ...], tuple[str, ...]]]]] = {}
    cjk_keys: set[str] = set()
    xs_windows: dict[str, list[tuple[str, str]]] = {}
    xs_budget = MAX_XS_CJK_CHARS if (xs_phons and _HAS_PINYIN) else 0
    budget = MAX_VIEW_CJK_CHARS
    for run in CJK_RUN_RE.findall(text or ""):
        if budget <= 0:
            break
        run = run[:budget]
        budget -= len(run)
        syl = tuple(cjk_syllables(run))
        fz = tuple(_fuzzy_syllable(s) for s in syl)
        cjk_keys |= _cjk_keys(fz)
        if xs_budget > 0:
            sp = [_syllable_phon(x) for x in syl[:xs_budget]]
            for n in (2, 3, 4):
                for i in range(len(sp) - n + 1):
                    ph = _collapse("".join(sp[i : i + n]))
                    if ph in xs_phons:
                        xs_windows.setdefault(ph, []).append((run[i : i + n], "".join(syl[i : i + n])))
            xs_budget -= len(run)
        for n in range(2, min(max_n, len(run)) + 1):
            ex = cjk_exact.setdefault(n, {})
            wd = cjk_wild.setdefault(n, {}) if n >= 3 else None
            for i in range(len(run) - n + 1):
                chars, wsyl, wfz = run[i : i + n], syl[i : i + n], fz[i : i + n]
                ex.setdefault(wfz, []).append((chars, wsyl))
                if wd is not None:
                    for j in range(1, n):  # first syllable must match
                        wd.setdefault(wfz[:j] + ("*",) + wfz[j + 1 :], []).append((chars, wsyl, wfz))
    # Trailing sentence punctuation is not part of a word ("Card B." must still hit the alias "Card B").
    toks = [t.rstrip(".-_+'") or t for t in ASCII_TOKEN_RE.findall(text or "")[:400]]
    ascii_windows: list[tuple[str, str, str]] = []
    ascii_key_windows: dict[str, list[int]] = {}
    for i in range(len(toks)):
        for w in (1, 2, 3):
            if i + w > len(toks):
                break
            surf = " ".join(toks[i : i + w])
            comp = compact_ascii(surf)
            if not comp:
                continue
            ph = phon_key(surf)
            wi = len(ascii_windows)
            ascii_windows.append((surf, comp, ph))
            for k in _ascii_keys(comp, ph):
                ascii_key_windows.setdefault(k, []).append(wi)
    return _RawView(
        text or "", cjk_exact, cjk_wild, cjk_keys, ascii_windows, ascii_key_windows,
        set(ascii_key_windows), xs_windows,
    )


def _ratio(a: str, b: str) -> float:
    if not a or not b:
        return 0.0
    return difflib.SequenceMatcher(None, a, b, autojunk=False).ratio()


def _match_cjk(sf, view: _RawView) -> tuple[float, str, bool]:
    """Best (similarity, raw_span, exact_syllables) for a CJK surface against the raw text. O(n) lookups."""
    text, _script, syl, fz, _c, _p = sf
    n = len(fz)
    hits = view.cjk_exact.get(n, {}).get(fz)
    if hits:
        for chars, wsyl in hits:
            if chars == text:
                return (1.0, chars, True)
        for chars, wsyl in hits:
            if wsyl == syl:
                return (1.0, chars, True)
        return (1.0, hits[0][0], False)
    if n < 3:
        return (0.0, "", False)
    wild = view.cjk_wild.get(n, {})
    for j in range(1, n):
        lst = wild.get(fz[:j] + ("*",) + fz[j + 1 :])
        if lst:
            chars, wsyl, _wfz = lst[0]
            return ((n - 1) / n, chars, False)
    return (0.0, "", False)


def _load_english_words() -> frozenset[str]:
    for path in ("/usr/share/dict/words", "/usr/dict/words"):
        try:
            with open(path, encoding="utf-8", errors="ignore") as f:
                return frozenset(w.strip().lower() for w in f if 2 <= len(w.strip()) <= 12 and w.strip().islower())
        except OSError:
            continue
    return frozenset()


ENGLISH_WORDS = _load_english_words()


def _is_plain_english(span: str) -> bool:
    toks = span.split()
    return bool(toks) and all(t.lower() in ENGLISH_WORDS for t in toks)


def _match_ascii(sf, view: _RawView) -> tuple[float, str]:
    _text, _script, _s, _f, comp, ph = sf
    best = (0.0, "")
    short = len(comp) <= 4
    overlap: dict[int, int] = {}
    for k in _ascii_keys(comp, ph):
        for wi in view.ascii_key_windows.get(k, ()):
            overlap[wi] = overlap.get(wi, 0) + 1
    for wi, _ov in sorted(overlap.items(), key=lambda kv: -kv[1])[:5]:
        surf, wcomp, wph = view.ascii_windows[wi]
        if abs(len(wcomp) - len(comp)) > max(3, len(comp) // 2):
            continue
        r = _ratio(wcomp, comp)
        same_head = heads_match(wcomp, comp)
        # Consonant-skeleton boost only with the same first letter (icon/Quin share "kn" but not a head).
        if same_head and ph and wph == ph and len(ph) >= 2 and r >= 0.5:
            r = max(r, 0.9)
        elif same_head and ph and len(ph) >= 3:
            r = max(r, _ratio(wph, ph) * 0.9 if r >= 0.45 else r)
        lk = letter_key(_text)
        if lk and lk == letter_key(surf) and wcomp != comp:
            r = max(r, 0.9)  # "Card B" vs "Card D": same words, rhyming spelled letter
        need = 0.86 if short else 0.74
        if _is_plain_english(surf):
            need = max(need, 0.86)  # a real English word in the transcript needs strong evidence
        if r >= need and r > best[0]:
            best = (r, surf)
    return best


# --------------------------------------------------------------------------------------------
# Screen / window context extraction (mechanism 2)
# --------------------------------------------------------------------------------------------

def extract_context_terms(*texts: str | None, limit: int = 150) -> list[str]:
    """High-signal identifiers from window title / visible text / caret text, most frequent first."""
    counts: dict[str, int] = {}
    order: list[str] = []
    for txt in texts:
        if not txt:
            continue
        for tok in ASCII_TOKEN_RE.findall(txt[:6000]):
            tok = tok.strip(".-_+'")
            if not tok:
                continue
            ok = looks_like_identifier(tok) or (tok[:1].isupper() and len(tok) >= 4 and tok[1:].islower())
            if not ok:
                continue
            if tok not in counts:
                order.append(tok)
            counts[tok] = counts.get(tok, 0) + 1
    # Plain Capitalized words need >=2 sightings (sentence-initial noise); identifiers need one.
    kept = [t for t in order if looks_like_identifier(t) or counts[t] >= 2]
    kept.sort(key=lambda t: -counts[t])
    return kept[:limit]


def context_homophone_hints(
    raw_text: str,
    ctx_texts: Iterable[str | None],
    max_hints: int = 4,
    *,
    view: "_RawView | None" = None,
    deadline: float | None = None,
) -> list[tuple[str, str]]:
    """CJK n-grams (3-6 chars, or 2 chars seen >=2x) on screen that sound like a raw transcript span."""
    ctx = [t for t in ctx_texts if t]
    if not _HAS_PINYIN or not ctx or not CJK_RE.search(raw_text or ""):
        return []
    if deadline is not None and time.perf_counter() > deadline:
        return []
    view = view or _raw_view(raw_text, max_n=6)
    raw_set = set(raw_text)
    # gram -> (count, fuzzy syllables); pinyin computed once per screen run, then sliced
    grams: dict[str, list[Any]] = {}
    budget = 3000
    for txt in ctx:
        if budget <= 0 or (deadline is not None and time.perf_counter() > deadline):
            break
        for run in CJK_RUN_RE.findall(txt[:6000]):
            if budget <= 0 or (deadline is not None and time.perf_counter() > deadline):
                break
            run = run[:budget]
            budget -= len(run)
            fz = tuple(_fuzzy_syllable(x) for x in cjk_syllables(run))
            for n in range(2, min(6, len(run)) + 1):
                if n not in view.cjk_exact:
                    continue
                for i in range(len(run) - n + 1):
                    g = run[i : i + n]
                    slot = grams.get(g)
                    if slot is None:
                        grams[g] = [1, fz[i : i + n]]
                    else:
                        slot[0] += 1
    hints: list[tuple[str, str]] = []
    seen_spans: set[str] = set()
    # Longest grams first so 3+ char matches win over sub-bigrams.
    for g in sorted(grams, key=lambda x: (-len(x), -grams[x][0])):
        if deadline is not None and time.perf_counter() > deadline:
            break
        cnt, fz = grams[g]
        n = len(g)
        if n == 2 and cnt < 2:
            continue
        if g in raw_text or all(ch in raw_set for ch in g):
            continue
        lst = view.cjk_exact.get(n, {}).get(fz)
        if not lst:
            continue
        span = lst[0][0]
        if span == g or any(span in s or s in span for s in seen_spans):
            continue
        seen_spans.add(span)
        hints.append((span, g))
        if len(hints) >= max_hints:
            break
    return hints


# --------------------------------------------------------------------------------------------
# Edit-diff pair extraction (mechanism 1)
# --------------------------------------------------------------------------------------------

def _units(text: str) -> list[str]:
    return UNIT_RE.findall(text or "")


def _is_punct_or_space(s: str) -> bool:
    return not re.search(r"[A-Za-z0-9㐀-鿿]", s)


def extract_edit_pairs(original: str, edited: str, *, max_ops: int = 4) -> list[tuple[str, str]]:
    """Minimal (wrong, right) spans between pasted text and the user's final text.
    Returns [] for whole-sentence rewrites (those are content edits, not dictionary signal)."""
    a, b = _units(original), _units(edited)
    if not a or not b:
        return []
    sm = difflib.SequenceMatcher(None, a, b, autojunk=False)
    ops = [op for op in sm.get_opcodes() if op[0] != "equal"]
    ops = [
        op for op in ops
        if not (_is_punct_or_space("".join(a[op[1]:op[2]])) and _is_punct_or_space("".join(b[op[3]:op[4]])))
    ]
    if not ops or len(ops) > max_ops:
        return []
    changed = sum(max(i2 - i1, j2 - j1) for _t, i1, i2, j1, j2 in ops)
    if changed > max(6, int(0.5 * max(len(a), len(b)))):
        return []
    pairs: list[tuple[str, str]] = []
    for tag, i1, i2, j1, j2 in ops:
        if tag != "replace":
            continue
        # Expand single-char CJK edits with shared neighbours so the pair has enough phonetic context.
        for _ in range(2):
            w = "".join(a[i1:i2]).strip()
            r = "".join(b[j1:j2]).strip()
            if not (is_cjk_text(w) and is_cjk_text(r)) or (len(w) >= 2 and len(r) >= 2):
                break
            if i1 > 0 and j1 > 0 and a[i1 - 1] == b[j1 - 1] and CJK_RE.match(a[i1 - 1]):
                i1 -= 1
                j1 -= 1
            elif i2 < len(a) and j2 < len(b) and a[i2] == b[j2] and CJK_RE.match(a[i2]):
                i2 += 1
                j2 += 1
            else:
                break
        w = "".join(a[i1:i2]).strip()
        r = "".join(b[j1:j2]).strip()
        if not w or not r or w == r:
            continue
        if (i2 - i1) > 8 or (j2 - j1) > 8 or len(w) > 24 or len(r) > 24:
            continue
        pairs.append((w, r))
    return pairs


_EDGE_PUNCT_RE = re.compile(r"^[\s\W_]+|[\s\W_]+$")
_INNER_BAD_RE = re.compile(r"[^\w\s.\-+']")
# Function characters whose homophone swaps are grammar (他/它, 的/得), not vocabulary.
_FUNCTION_CHARS = set("他她它的得地在再做作那哪么吗嘛呢吧啊呀了啦")


def clean_pair_side(s: str) -> str:
    return _EDGE_PUNCT_RE.sub("", s or "")


def _english_syllables(s: str) -> int:
    return max(1, len(re.findall(r"[aeiouy]+", compact_ascii(s))))


# Coarse articulatory classes: ASR swaps sounds inside a class (b~p, l, s, t~k).
_COARSE = str.maketrans({"f": "p", "v": "p", "b": "p", "k": "t", "d": "t", "g": "t", "z": "s"})
# Initials that blur into each other in fast or accented speech (冗 rong ~ 陈 chen).
_RETRO_INITIALS = {"zh", "ch", "sh", "r", "z", "c", "s", "j", "q", "x"}


def _romanize(text: str) -> str:
    return CJK_RUN_RE.sub(lambda m: "".join(cjk_syllables(m.group(0))), text or "")


def _syllables_loose(a: str, b: str) -> bool:
    if syllables_close(a, b):
        return True
    return (
        _initial(a) in _RETRO_INITIALS
        and _initial(b) in _RETRO_INITIALS
        and a.endswith(("n", "ng")) == b.endswith(("n", "ng"))
    )


def explicit_sound_alike(wrong: str, right: str) -> bool:
    """Wider sound-alike test for explicit corrections only (murmur_learn / manual): someone already decided
    from context that `right` was said, so this only has to keep out rewrites and synonyms."""
    if is_cjk_text(wrong) and is_cjk_text(right):
        sw, sr = cjk_syllables(wrong), cjk_syllables(right)
        if len(sw) != len(sr) or len(sw) < 2 or not all(_syllables_loose(x, y) for x, y in zip(sw, sr)):
            return False
        if all(x in _FUNCTION_CHARS and y in _FUNCTION_CHARS for x, y in zip(wrong, right) if x != y):
            return False
        return sum(_fuzzy_syllable(x) == _fuzzy_syllable(y) for x, y in zip(sw, sr)) * 2 >= len(sw)
    cw, cr = compact_ascii(_romanize(wrong)), compact_ascii(_romanize(right))
    if len(cw) < 3 or len(cr) < 3 or not heads_match(cw, cr):
        return False
    if _ratio(cw, cr) >= 0.6:
        return True
    kw, kr = _collapse(phon_key(cw).translate(_COARSE)), _collapse(phon_key(cr).translate(_COARSE))
    return min(len(kw), len(kr)) >= 3 and abs(_english_syllables(cw) - _english_syllables(cr)) <= 1 and _ratio(kw, kr) >= 0.75


def classify_pair(wrong: str, right: str) -> tuple[str | None, float]:
    """(kind, weight multiplier) — kind in fix|term, or None when it is not dictionary signal."""
    w, r = clean_pair_side(wrong), clean_pair_side(right)
    if not w or not r or w == r:
        return None, 0.0
    if _INNER_BAD_RE.search(w) or _INNER_BAD_RE.search(r):
        return None, 0.0  # quotes/brackets/CJK punctuation inside: a rewrite, not a word fix
    if is_cjk_text(w) and is_cjk_text(r) and len(w) == len(r):
        diff = [(x, y) for x, y in zip(w, r) if x != y]
        if diff and all(x in _FUNCTION_CHARS and y in _FUNCTION_CHARS for x, y in diff):
            return None, 0.0
    if is_ascii_text(w) and is_ascii_text(r) and w.lower() == r.lower() and not looks_like_identifier(r):
        return None, 0.0  # plain casing
    if NUMERIC_RE.match(w) or NUMERIC_RE.match(r):
        return None, 0.0  # number formatting is handled by the prompt, not the lexicon
    if _is_punct_or_space(w) or _is_punct_or_space(r):
        return None, 0.0
    if is_cjk_text(w) and is_cjk_text(r):
        sw, sr = cjk_syllables(w), cjk_syllables(r)
        fw = [_fuzzy_syllable(s) for s in sw]
        fr = [_fuzzy_syllable(s) for s in sr]
        sim = difflib.SequenceMatcher(None, fw, fr, autojunk=False).ratio()
        if sim >= 0.7:
            return "fix", 1.0
        if len(sw) == len(sr) and sw and _initial(_fuzzy_syllable(sw[0])) == _initial(_fuzzy_syllable(sr[0])):
            close = sum(1 for x, y in zip(sw, sr) if syllables_close(x, y))
            if close == len(sw):
                return "fix", 0.8
        return None, 0.0
    if is_ascii_text(w) and is_ascii_text(r):
        cw, cr = compact_ascii(w), compact_ascii(r)
        if cw == cr:
            # spacing/case/hyphen-only fix ("type less" -> "Typeless"): both a fix and a term
            return "fix", 1.0
        sim = max(_ratio(cw, cr), _ratio(phon_key(w), phon_key(r)) * 0.9)
        return ("fix", 1.0) if sim >= 0.6 else (None, 0.0)
    # Cross-script transliteration (千问 -> Qwen): only towards name-like targets.
    if is_cjk_text(w) and is_ascii_text(r) and 2 <= len(w) <= 6 and (looks_like_identifier(r) or r[:1].isupper()):
        if _english_syllables(r) - 1 <= len(w) <= _english_syllables(r) + 2:
            return "fix", 0.6
        return None, 0.0
    if is_ascii_text(w) and is_cjk_text(r) and len(r) <= 4 and len(compact_ascii(w)) <= 12:
        if _english_syllables(w) - 1 <= len(r) <= _english_syllables(w) + 2:
            return "fix", 0.5
        return None, 0.0
    return None, 0.0


def _entry_bonus(e: Entry) -> float:
    """Confidence + adoption hits + owner-confirmed priority (user edits / manual / agent context fixes)."""
    return 0.15 * e.confidence + 0.1 * min(1.0, math.log1p(e.hits) / 3) + 0.12 * min(1.0, e.prio / 2.0)


def recall_with_index(
    idx: "PhoneticIndex | None",
    raw_text: str,
    *,
    context_texts: Iterable[str | None] = (),
    static_terms: set[str] | None = None,
    top_k: int = TOP_K_DEFAULT,
    budget_ms: float = 12.0,
) -> dict[str, Any]:
    """Top-K phonetic recall over an index (the local adaptive store, or the learned set synced from a peer)."""
    t0 = time.perf_counter()
    view = _raw_view(raw_text, max_n=6, xs_phons=idx.xs_by_phon if idx is not None else None)
    ctx_list = [c for c in context_texts if c]
    ctx_terms = extract_context_terms(*ctx_list) if ctx_list else []
    ctx_lower = {t.lower() for t in ctx_terms}
    static_lower = {s.lower() for s in (static_terms or set())}

    # Candidate generation via shared phonetic keys, capped by overlap count.
    overlap: dict[tuple[int, int], int] = {}
    if idx is not None:
        for k in view.cjk_keys | view.ascii_keys:
            for pair in idx.postings.get(k, ()):
                overlap[pair] = overlap.get(pair, 0) + 1
    cands = sorted(overlap.items(), key=lambda kv: -kv[1])[:240]
    deadline = t0 + budget_ms / 1000.0

    scored: dict[str, dict[str, Any]] = {}

    def _offer(right: str, span: str, score: float, origin: str, eid: str, kind: str) -> None:
        key = right.lower()
        if idx is not None and (key in idx.replaced or (origin == "screen" and key in idx.blocked_terms)):
            return
        prev = scored.get(key)
        if prev is None or score > prev["score"]:
            scored[key] = {"right": right, "span": span, "score": round(score, 3), "origin": origin, "eid": eid, "kind": kind}

    for ci, ((ei, si), _ov) in enumerate(cands):
        if time.perf_counter() > deadline:
            break  # hard latency budget: keep what is scored so far (highest-overlap first)
        e = idx.entries[ei]
        sf = e.surfaces[si]
        if sf[1] == "cjk":
            sim, span, exact = _match_cjk(sf, view)
            if sim <= 0:
                continue
            score = sim + (0.2 if exact else 0.0)
        else:
            sim, span = _match_ascii(sf, view)
            if sim <= 0:
                continue
            score = sim
        is_wrong_surface = sf[0] == e.wrong and e.kind == "fix"
        if is_wrong_surface and e.auto_apply and span.lower() != sf[0].lower() and _is_plain_english(span):
            continue  # the exact word was already replaced; a real word that only resembles it (reply ~ REPL) is meant
        if is_wrong_surface and span.lower() == sf[0].lower():
            score += 0.6  # exact learned alias present in the transcript
        if span.lower() in _PLAIN_WORDS and span.lower() != sf[0].lower():
            continue
        if span == e.right or (not is_wrong_surface and span.lower() in idx.known_terms):
            continue  # already correct / itself a known term in the transcript, nothing to hint
        score += _entry_bonus(e)
        if e.right.lower() in ctx_lower:
            score += 0.3
        if e.right.lower() in static_lower and not is_wrong_surface:
            score -= 0.15  # already visible in the static system prompt
        _offer(e.right, span, score, "pinned" if e.pinned else "learned", e.eid, e.kind)

    # Cross-script: a CJK span whose romanized pinyin shares the consonant skeleton (and head) of an
    # owner-confirmed English target (签文/千问 -> Qwen, 安博 -> Ember). Bounded: windows were pre-filtered by
    # skeletons that exist in the index, so this is a handful of dict hits.
    if idx is not None and view.xs_windows and time.perf_counter() <= deadline:
        for ph, wins in view.xs_windows.items():
            for ei in idx.xs_by_phon.get(ph, ()):
                e = idx.entries[ei]
                comp = compact_ascii(e.right)
                syl_n = _english_syllables(e.right)
                for chars, roman in wins[:4]:
                    if not heads_match(roman, comp) or len(chars) > syl_n + 1:
                        continue
                    if chars[0] in _FUNCTION_CHARS or chars[-1] in _FUNCTION_CHARS:
                        continue
                    r = _ratio(roman, comp)
                    if r < 0.6:
                        continue
                    _offer(e.right, chars, 0.62 + 0.3 * r + _entry_bonus(e), "learned", e.eid, e.kind)
                    break

    # Per-request screen/window terms (never persisted unless adopted), bounded by deadline.
    for term in ctx_terms[:150]:
        if time.perf_counter() > deadline:
            break
        sf = _surface_for(term)
        if not sf or sf[1] != "ascii":
            continue
        sim, span = _match_ascii(sf, view)
        if sim > 0 and span != term:
            _offer(term, span, sim + 0.25, "screen", "", "term")
    if time.perf_counter() <= deadline:
        for span, gram in context_homophone_hints(raw_text, ctx_list, view=view, deadline=deadline):
            _offer(gram, span, 1.05, "screen", "", "fix")

    ranked: list[dict[str, Any]] = []
    for h in sorted(scored.values(), key=lambda h: -h["score"]):
        if h["score"] < 0.8:
            continue
        span, right = h["span"], h["right"]
        # Case-only hint for a plain word ("agent"->"Agent") is noise; keep CamelCase/acronyms.
        if span and compact_ascii(span) == compact_ascii(right) and span.lower() == right.lower() \
                and not looks_like_identifier(right):
            continue
        # Same target already listed, or the span is already covered by two better candidates.
        if any(r["right"].lower() == right.lower() or (compact_ascii(right) and compact_ascii(r["right"]) == compact_ascii(right)) for r in ranked):
            continue
        covering = [r for r in ranked if span and r["span"] and (span in r["span"] or r["span"] in span)]
        if len(covering) >= 2 or (covering and (h["score"] < 0.85 * covering[0]["score"] or span != covering[0]["span"])):
            continue
        ranked.append(h)
        if len(ranked) >= top_k:
            break
    ms = round((time.perf_counter() - t0) * 1000, 2)
    return {
        "hints": ranked,
        "ctx_terms": len(ctx_terms),
        "candidates": len(cands),
        "index_size": len(idx.entries) if idx else 0,
        "recall_ms": ms,
    }


# --------------------------------------------------------------------------------------------
# Store
# --------------------------------------------------------------------------------------------

_SCHEMA = """
CREATE TABLE IF NOT EXISTS entries (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  kind TEXT NOT NULL,                -- fix | term
  wrong TEXT NOT NULL DEFAULT '',
  right TEXT NOT NULL,
  votes REAL NOT NULL DEFAULT 0,     -- weighted evidence
  user_votes INTEGER NOT NULL DEFAULT 0,
  rejections INTEGER NOT NULL DEFAULT 0,
  hits INTEGER NOT NULL DEFAULT 0,   -- times recalled AND adopted by the polish output
  confidence REAL NOT NULL DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'candidate',  -- candidate | active | disabled | deleted (both block relearning)
  auto_apply INTEGER NOT NULL DEFAULT 0,
  sources TEXT NOT NULL DEFAULT '{}',
  first_seen TEXT NOT NULL,
  last_seen TEXT NOT NULL,
  owner_set INTEGER NOT NULL DEFAULT 0,  -- the owner chose status and auto_apply: votes must not change them
  UNIQUE(kind, wrong, right)
);
CREATE INDEX IF NOT EXISTS idx_entries_status ON entries(status);
CREATE TABLE IF NOT EXISTS events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts TEXT NOT NULL,
  source TEXT NOT NULL,
  wrong TEXT, right TEXT, decision TEXT, app TEXT, utterance_id TEXT
);
CREATE TABLE IF NOT EXISTS seen_utterances (
  utterance_id TEXT NOT NULL,
  source TEXT NOT NULL,
  PRIMARY KEY (utterance_id, source)
);
CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);
"""


def _now() -> str:
    return dt.datetime.now().astimezone().isoformat(timespec="seconds")


def _confidence(votes: float, rejections: int) -> float:
    return max(0.0, min(1.0, 1.0 - math.exp(-votes) - 0.35 * rejections))


class _ClosingConnection(sqlite3.Connection):
    """`with conn:` commits or rolls back, then closes. The stock context manager leaves the file open until
    a cyclic GC pass, which can exhaust launchd's 256-descriptor limit under request bursts."""

    def __exit__(self, *exc: Any) -> bool:
        try:
            return bool(super().__exit__(*exc))
        finally:
            self.close()


class AdaptiveLexicon:
    def __init__(
        self,
        db_path: Path,
        *,
        seed_provider: Callable[[], dict[str, Any]] | None = None,
        seed_version: Callable[[], Any] | None = None,
    ):
        self.db_path = Path(db_path)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self.seed_provider = seed_provider
        self.seed_version = seed_version or (lambda: None)
        self._lock = threading.Lock()
        self._index: PhoneticIndex | None = None
        self._index_key: tuple[Any, int] | None = None
        self._auto_rules: list[tuple[re.Pattern[str], str, str, int]] = []
        self._db_version = 0
        self._rebuilding = False
        self.executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="adaptive-lex")
        with self._conn() as conn:
            conn.execute("PRAGMA journal_mode=WAL")
            conn.executescript(_SCHEMA)
            cols = {r[1] for r in conn.execute("PRAGMA table_info(entries)")}
            if "category" not in cols:
                conn.execute("ALTER TABLE entries ADD COLUMN category TEXT")
            if "note" not in cols:
                conn.execute("ALTER TABLE entries ADD COLUMN note TEXT")
            if "owner_set" not in cols:
                conn.execute("ALTER TABLE entries ADD COLUMN owner_set INTEGER NOT NULL DEFAULT 0")

    # -- db helpers ----------------------------------------------------------------------------
    def _conn(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=10.0, factory=_ClosingConnection)
        conn.execute("PRAGMA busy_timeout=10000")
        conn.row_factory = sqlite3.Row
        return conn

    def _bump(self) -> None:
        """New evidence: refresh the index eagerly on the learner thread (never on the request path)."""
        with self._lock:
            self._db_version += 1
            schedule = self._index is not None and not self._rebuilding
            if schedule:
                self._rebuilding = True
        if schedule:
            self.executor.submit(self._rebuild_safe)

    def _rebuild_safe(self) -> None:
        try:
            self.rebuild_index()
        except Exception as exc:  # pragma: no cover
            with self._lock:
                self._rebuilding = False
            print(f"[adaptive-lex] rebuild warn: {exc}", flush=True)

    # -- learning ------------------------------------------------------------------------------
    def add_vote(
        self,
        kind: str,
        wrong: str,
        right: str,
        source: str,
        *,
        weight: float = 1.0,
        app: str | None = None,
        utterance_id: str | None = None,
        conn: sqlite3.Connection | None = None,
    ) -> dict[str, Any] | None:
        wrong, right = (wrong or "").strip(), (right or "").strip()
        if not right or (kind == "fix" and (not wrong or wrong == right)):
            return None
        if kind == "term":
            wrong = ""
        w = SOURCE_WEIGHTS.get(source, 0.3) * weight
        own = conn is None
        conn = conn or self._conn()
        try:
            now = _now()
            # A user edit that reverses an existing fix is a rejection of that fix.
            if kind == "fix" and source == "user_edit":
                rev = conn.execute(
                    "SELECT id, votes, rejections FROM entries WHERE kind='fix' AND wrong=? AND right=?",
                    (right, wrong),
                ).fetchone()
                if rev is not None:
                    rej = rev["rejections"] + 1
                    conf = _confidence(rev["votes"], rej)
                    conn.execute(
                        "UPDATE entries SET rejections=?, confidence=?, auto_apply=0, owner_set=0, "
                        "status=CASE WHEN status='deleted' THEN status WHEN ?>=2 OR ?<? THEN 'disabled' ELSE status END, "
                        "last_seen=? WHERE id=?",
                        (rej, conf, rej, conf, ACTIVE_CONFIDENCE, now, rev["id"]),
                    )
            row = conn.execute(
                "SELECT * FROM entries WHERE kind=? AND wrong=? AND right=?", (kind, wrong, right)
            ).fetchone()
            if row is None:
                conn.execute(
                    "INSERT INTO entries(kind, wrong, right, first_seen, last_seen, sources) VALUES (?,?,?,?,?, '{}')",
                    (kind, wrong, right, now, now),
                )
                row = conn.execute(
                    "SELECT * FROM entries WHERE kind=? AND wrong=? AND right=?", (kind, wrong, right)
                ).fetchone()
            if row["status"] in BLOCKED_STATUSES and source != "manual":
                conn.execute(
                    "INSERT INTO events(ts, source, wrong, right, decision, app, utterance_id) VALUES (?,?,?,?,?,?,?)",
                    (now, source, wrong, right, "ignored_disabled", app, utterance_id),
                )
                conn.commit()
                return dict(row)
            votes = row["votes"] + w
            user_votes = row["user_votes"] + (1 if source in ("user_edit", "manual") else 0)
            conf = _confidence(votes, row["rejections"])
            status = "active" if conf >= ACTIVE_CONFIDENCE else "candidate"
            if source == "manual":
                status = "active"
            auto = int(
                kind == "fix"
                and row["rejections"] == 0
                and user_votes >= 3
                and (not is_cjk_text(wrong) or len(wrong) >= 3 or user_votes >= 5)
            )
            if row["owner_set"]:
                status, auto = row["status"], row["auto_apply"]
            try:
                srcs = json.loads(row["sources"] or "{}")
            except Exception:
                srcs = {}
            srcs[source] = srcs.get(source, 0) + 1
            conn.execute(
                "UPDATE entries SET votes=?, user_votes=?, confidence=?, status=?, auto_apply=?, sources=?, last_seen=? "
                "WHERE id=?",
                (votes, user_votes, conf, status, auto, json.dumps(srcs, ensure_ascii=False), now, row["id"]),
            )
            conn.execute(
                "INSERT INTO events(ts, source, wrong, right, decision, app, utterance_id) VALUES (?,?,?,?,?,?,?)",
                (now, source, wrong, right, f"{kind}:{status}:{conf:.2f}", app, utterance_id),
            )
            if own:
                conn.commit()
            return {"id": row["id"], "kind": kind, "wrong": wrong, "right": right, "confidence": round(conf, 3), "status": status}
        finally:
            if own:
                conn.close()
                self._bump()

    def observe_edit(
        self,
        original: str,
        edited: str,
        *,
        source: str = "user_edit",
        app: str | None = None,
        utterance_id: str | None = None,
    ) -> dict[str, Any]:
        pairs = extract_edit_pairs(original, edited)
        learned: list[dict[str, Any]] = []
        rejected: list[tuple[str, str]] = []
        conn = self._conn()
        try:
            for w, r in pairs:
                kind, mult = classify_pair(w, r)
                w, r = clean_pair_side(w), clean_pair_side(r)
                if kind is None:
                    rejected.append((w, r))
                    conn.execute(
                        "INSERT INTO events(ts, source, wrong, right, decision, app, utterance_id) VALUES (?,?,?,?,?,?,?)",
                        (_now(), source, w, r, "specific", app, utterance_id),
                    )
                    continue
                res = self.add_vote("fix", w, r, source, weight=mult, app=app, utterance_id=utterance_id, conn=conn)
                if res:
                    learned.append(res)
                # The corrected spelling itself is a term worth recalling for future fuzzy matches.
                if is_ascii_text(r) or (is_cjk_text(r) and len(r) >= 2):
                    self.add_vote("term", "", r, source, weight=0.5 * mult, app=app, utterance_id=utterance_id, conn=conn)
            if not pairs and original.strip() != edited.strip():
                conn.execute(
                    "INSERT INTO events(ts, source, wrong, right, decision, app, utterance_id) VALUES (?,?,?,?,?,?,?)",
                    (_now(), source, original[:80], edited[:80], "rewrite_ignored", app, utterance_id),
                )
            conn.commit()
        finally:
            conn.close()
        self._bump()
        return {"pairs": pairs, "learned": learned, "rejected": rejected}

    def record_adoption(
        self,
        raw_text: str,
        polished_text: str,
        hints: list[dict[str, Any]],
        *,
        utterance_id: str | None = None,
        app: str | None = None,
    ) -> int:
        """Closed loop: a recalled hint the polish model actually used gets a hit; adopted screen hints
        become learned entries (only these ever leave the per-request scope)."""
        if not hints or not polished_text:
            return 0
        n = 0
        conn = self._conn()
        try:
            for h in hints:
                term = h.get("right") or ""
                if not term or term not in polished_text or term in raw_text:
                    continue
                n += 1
                if h.get("origin") == "screen":
                    span = h.get("span") or ""
                    if span and span != term:
                        self.add_vote("fix", span, term, "screen_adopted", app=app, utterance_id=utterance_id, conn=conn)
                    self.add_vote("term", "", term, "screen_adopted", app=app, utterance_id=utterance_id, conn=conn)
                elif str(h.get("eid", "")).startswith("db:"):
                    conn.execute("UPDATE entries SET hits=hits+1, last_seen=? WHERE id=?", (_now(), int(h["eid"][3:])))
            conn.commit()
        finally:
            conn.close()
        if n:
            self._bump()
        return n

    def mine_history(self, utterance_db: Path, *, limit: int = 2000) -> dict[str, int]:
        """Incrementally mine the owner's own dictation history (Mac captures only):
        raw->polished LLM corrections (weak votes) and recurring identifiers (terms)."""
        stats = {"utterances": 0, "fix_votes": 0, "term_votes": 0}
        if not Path(utterance_db).exists():
            return stats
        src = sqlite3.connect(f"file:{utterance_db}?mode=ro", uri=True, timeout=5.0)
        conn = self._conn()
        try:
            rows = src.execute(
                "SELECT id, raw_verbatim, polished_text, user_edited_text, active_app FROM personal_utterances "
                "WHERE (source_device IS NULL OR source_device='mac') AND polish_error IS NULL "
                "AND polished_text IS NOT NULL AND polished_text != '' ORDER BY ts DESC LIMIT ?",
                (limit,),
            ).fetchall()
            for uid, raw, pol, edited, app in rows:
                if conn.execute(
                    "SELECT 1 FROM seen_utterances WHERE utterance_id=? AND source='history'", (uid,)
                ).fetchone():
                    continue
                conn.execute("INSERT OR IGNORE INTO seen_utterances VALUES (?, 'history')", (uid,))
                stats["utterances"] += 1
                for w, r in extract_edit_pairs(raw or "", pol or "", max_ops=6):
                    kind, mult = classify_pair(w, r)
                    w, r = clean_pair_side(w), clean_pair_side(r)
                    if kind and not (is_ascii_text(w) and compact_ascii(w) == compact_ascii(r) and w.lower() == r.lower()):
                        self.add_vote(kind, w, r, "polish_diff", weight=mult, app=app, utterance_id=uid, conn=conn)
                        stats["fix_votes"] += 1
                if edited and edited.strip() and edited.strip() != (pol or "").strip():
                    for w, r in extract_edit_pairs(pol or "", edited):
                        kind, mult = classify_pair(w, r)
                        w, r = clean_pair_side(w), clean_pair_side(r)
                        if kind:
                            self.add_vote(kind, w, r, "user_edit", weight=mult, app=app, utterance_id=uid, conn=conn)
                            stats["fix_votes"] += 1
                for tok in {t.strip(".-_+'") for t in ASCII_TOKEN_RE.findall(pol or "")}:
                    if looks_like_identifier(tok):
                        self.add_vote("term", "", tok, "history_term", app=app, utterance_id=uid, conn=conn)
                        stats["term_votes"] += 1
            conn.execute(
                "INSERT OR REPLACE INTO meta(k, v) VALUES ('last_mined_at', ?)", (_now(),)
            )
            conn.commit()
        finally:
            src.close()
            conn.close()
        self._bump()
        return stats

    def learn(
        self,
        wrong: str,
        right: str,
        *,
        category: str | None = None,
        note: str | None = None,
        source: str = "pi_context",
        force: bool = False,
    ) -> dict[str, Any]:
        """Explicit (wrong -> right) correction from outside the dictation path (an agent's context fix).
        Validates it is a sound-alike ASR pair, writes it, and hot-swaps the recall index synchronously so
        the very next dictation already recalls it. Raises ValueError with a readable reason otherwise."""
        wrong = " ".join(str(wrong or "").split())
        right = " ".join(str(right or "").split())
        if not wrong or not right:
            raise ValueError("wrong and right are both required")
        if len(wrong) > LEARN_MAX_LEN or len(right) > LEARN_MAX_LEN:
            raise ValueError(f"wrong/right must be <= {LEARN_MAX_LEN} chars (a term, not a sentence)")
        if wrong == right:
            raise ValueError("wrong and right are identical")
        if source not in SOURCE_WEIGHTS:
            source = "pi_context"
        kind, mult = classify_pair(wrong, right)
        w, r = clean_pair_side(wrong), clean_pair_side(right)
        if kind is None and w.lower() != r.lower() and not (NUMERIC_RE.match(w) or NUMERIC_RE.match(r)) \
                and not (_INNER_BAD_RE.search(w) or _INNER_BAD_RE.search(r)) and explicit_sound_alike(w, r):
            kind, mult = "fix", 0.7
        if kind is None:
            if not force:
                raise ValueError(
                    "not a sound-alike ASR pair (casing/number/function-word/rewrite); pass force=true if certain"
                )
            kind, mult, w, r = "fix", 0.8, wrong, right
        if not (_surface_for(w) or _surface_for(r)):
            raise ValueError("too short to be recalled phonetically (need >=2 CJK chars or >=3 letters)")
        cat = (category or "").strip().lower()[:24] or None
        if cat and cat not in LEARN_CATEGORIES:
            cat = "other"
        note_s = " ".join(str(note or "").split())[:200]
        conn = self._conn()
        try:
            fix = self.add_vote("fix", w, r, source, weight=mult, app=f"agent:{cat or '-'}", conn=conn)
            term = None
            if is_ascii_text(r) or (is_cjk_text(r) and len(r) >= 2):
                term = self.add_vote("term", "", r, source, weight=0.5, app=f"agent:{cat or '-'}", conn=conn)
            conn.execute(
                "UPDATE entries SET category=COALESCE(?, category), note=CASE WHEN ?<>'' THEN ? ELSE note END "
                "WHERE kind='fix' AND wrong=? AND right=?",
                (cat, note_s, note_s, w, r),
            )
            conn.commit()
        finally:
            conn.close()
        with self._lock:
            self._db_version += 1
        idx = self.rebuild_index()  # synchronous hot swap (a few ms, off the dictation path)
        check = recall_with_index(idx, w, top_k=TOP_K_DEFAULT, budget_ms=50.0)
        recalled = [h for h in check["hints"] if h["right"].lower() == r.lower()]
        disabled = bool(fix and fix.get("status") in BLOCKED_STATUSES)
        return {
            "wrong": w,
            "right": r,
            "kind": kind,
            "weight": round(SOURCE_WEIGHTS[source] * mult, 3),
            "entry": fix,
            "term": term,
            "disabled_by_owner": disabled,
            "index_size": len(idx.entries),
            "recall_check": {
                "recalled": bool(recalled),
                "score": recalled[0]["score"] if recalled else None,
                "rank": (check["hints"].index(recalled[0]) + 1) if recalled else None,
                "hint_line": AdaptiveLexicon.format_hint_line(check["hints"]),
                "recall_ms": check["recall_ms"],
            },
        }

    def export_learned(self, limit: int = 800) -> list[dict[str, Any]]:
        """Owner-only active learned entries for peer sync. Stable fields only (no hit
        counters) so the sync digest changes only when the dictionary actually changes."""
        out: list[dict[str, Any]] = []
        with self._conn() as conn:
            rows = conn.execute(
                "SELECT kind, wrong, right, confidence, sources FROM entries WHERE status='active' "
                "ORDER BY confidence DESC, id ASC LIMIT ?",
                (limit,),
            ).fetchall()
        for r in rows:
            try:
                srcs = json.loads(r["sources"] or "{}")
            except Exception:
                srcs = {}
            out.append({
                "kind": r["kind"],
                "wrong": r["wrong"],
                "right": r["right"],
                "confidence": round(float(r["confidence"]), 1),
                "prio": int(sum(int(srcs.get(k) or 0) for k in PRIORITY_SOURCES)),
            })
        return out

    def vocabulary(self, limit: int = 500) -> list[dict[str, Any]]:
        """Learned spellings worth showing in the app's dictionary: active terms, plus targets of
        owner-confirmed fixes. Plain words (run -> Runner, 大姐 -> 大几) stay recall-only fixes."""
        with self._conn() as conn:
            rows = conn.execute(
                "SELECT id, kind, right, sources, category FROM entries WHERE status='active' ORDER BY id LIMIT 5000"
            ).fetchall()
        out: dict[str, dict[str, Any]] = {}
        for r in rows:
            word = r["right"].strip()
            confirmed = any(f'"{s}"' in (r["sources"] or "") for s in PRIORITY_SOURCES)
            named = looks_like_identifier(word) or bool(r["category"]) or '"pi_context"' in (r["sources"] or "")
            if (r["kind"] == "term" or confirmed) and named and "," not in word:
                out.setdefault(word.lower(), {"id": f"lex:{r['id']}", "word": word})
        return list(out.values())[-limit:]

    def set_status(self, entry_id: int, status: str) -> bool:
        if status not in ("active", "candidate", "disabled", "deleted"):
            return False
        return self.update_entry(entry_id, status=status) is not None

    def update_entry(
        self, entry_id: int, *, status: str | None = None, auto_apply: bool | None = None
    ) -> dict[str, Any] | None:
        """The owner's explicit choice, which later votes keep. Turning auto-apply on also activates the entry.
        "deleted" keeps the row, so the same evidence cannot bring the entry back. None if there is no such entry;
        ValueError if the choice makes no sense for it. The new rules apply to the next dictation."""
        if status is not None and status not in ("active", "candidate", "disabled", "deleted"):
            raise ValueError("status must be active, candidate, disabled or deleted")
        with self._conn() as conn:
            row = conn.execute("SELECT * FROM entries WHERE id=?", (entry_id,)).fetchone()
            if row is None:
                return None
            if auto_apply and row["kind"] != "fix":
                raise ValueError("only a wrong -> right fix can be applied automatically")
            if auto_apply and status not in (None, "active"):
                raise ValueError("only an active fix can be applied automatically")
            new_status = "active" if auto_apply else (status or row["status"])
            auto = bool(row["auto_apply"]) if auto_apply is None else auto_apply
            auto = auto and new_status == "active"
            conn.execute(
                "UPDATE entries SET status=?, auto_apply=?, owner_set=? WHERE id=?",
                (new_status, int(auto), int(new_status == "active"), entry_id),
            )
            conn.execute(
                "INSERT INTO events(ts, source, wrong, right, decision) VALUES (?,?,?,?,?)",
                (_now(), "owner", row["wrong"], row["right"], f"{new_status}:auto={int(auto)}"),
            )
            updated = conn.execute(
                "SELECT id, kind, wrong, right, votes, user_votes, rejections, hits, confidence, status, auto_apply, "
                "owner_set, sources, category, note, first_seen, last_seen FROM entries WHERE id=?",
                (entry_id,),
            ).fetchone()
        with self._lock:
            self._db_version += 1
        self.rebuild_index()
        return dict(updated) if updated is not None else None

    # -- index ---------------------------------------------------------------------------------
    def _build_entries(self) -> tuple[list[Entry], list[tuple[re.Pattern[str], str, str, int]]]:
        entries: list[Entry] = []
        seen: set[tuple[str, str, str]] = set()
        auto_rules: list[tuple[re.Pattern[str], str, str, int]] = []
        with self._conn() as conn:
            for r in conn.execute("SELECT * FROM entries WHERE status='active'"):
                key = (r["kind"], r["wrong"].lower(), r["right"].lower())
                seen.add(key)
                srcs = r["sources"] or "{}"
                try:
                    src_counts = json.loads(srcs)
                except Exception:
                    src_counts = {}
                prio = float(sum(int(src_counts.get(k) or 0) for k in PRIORITY_SOURCES))
                entries.append(
                    Entry(
                        eid=f"db:{r['id']}",
                        kind=r["kind"],
                        wrong=r["wrong"],
                        right=r["right"],
                        confidence=float(r["confidence"]),
                        hits=int(r["hits"]),
                        source=srcs,
                        auto_apply=bool(r["auto_apply"]),
                        prio=prio,
                    )
                )
                if r["auto_apply"] and r["kind"] == "fix":
                    wrong = r["wrong"]
                    esc = re.escape(wrong)
                    if all(ord(c) < 128 for c in wrong):
                        pat = (
                            re.compile(rf"(?<![A-Za-z0-9_.-]){esc}(?![A-Za-z0-9_-]|\.[A-Za-z0-9])", re.I)
                            if "." not in wrong and "-" not in wrong
                            else re.compile(rf"(?<![A-Za-z0-9_]){esc}(?![A-Za-z0-9_])", re.I)
                        )
                    else:
                        pat = re.compile(esc)
                    auto_rules.append((pat, r["right"], wrong, int(r["id"])))
        auto_rules.sort(key=lambda x: -len(x[2]))
        seed = self.seed_provider() if self.seed_provider else {}
        n = 0
        for t in seed.get("terms", []) or []:
            if isinstance(t, str) and t.strip() and ("term", "", t.strip().lower()) not in seen:
                seen.add(("term", "", t.strip().lower()))
                entries.append(Entry(f"seed:{n}", "term", "", t.strip(), 0.9, 0, "seed", pinned=True))
                n += 1
        for k, v in (seed.get("phonetic_fixes", {}) or {}).items():
            if isinstance(k, str) and isinstance(v, str) and k.strip() and v.strip():
                key = ("fix", k.strip().lower(), v.strip().lower())
                if key not in seen:
                    seen.add(key)
                    entries.append(Entry(f"seed:{n}", "fix", k.strip(), v.strip(), 0.9, 0, "seed", pinned=True))
                    n += 1
        return entries, auto_rules

    def _current_key(self) -> tuple[Any, int]:
        with self._lock:
            return (self.seed_version(), self._db_version)

    def rebuild_index(self) -> PhoneticIndex:
        key = self._current_key()
        entries, auto_rules = self._build_entries()
        with self._conn() as conn:
            blocked = conn.execute("SELECT right FROM entries WHERE kind='term' AND status IN (?, ?)", BLOCKED_STATUSES)
            blocked_terms = frozenset(r["right"].lower() for r in blocked)
        idx = PhoneticIndex(entries, blocked_terms)
        with self._lock:
            self._index = idx
            self._index_key = key
            self._auto_rules = auto_rules
            self._rebuilding = False
        return idx

    def _get_index(self) -> PhoneticIndex | None:
        """Never rebuild on the hot path once an index exists: stale index + background refresh."""
        key = self._current_key()
        with self._lock:
            idx, cur_key, busy = self._index, self._index_key, self._rebuilding
            if idx is not None and cur_key != key and not busy:
                self._rebuilding = True
                self.executor.submit(self._rebuild_safe)
        if idx is None:
            return self.rebuild_index()
        return idx

    def warm(self) -> None:
        self.executor.submit(self._rebuild_safe)

    # -- recall --------------------------------------------------------------------------------
    def _record_auto_fix_hits(self, entry_ids: list[int]) -> None:
        if not entry_ids:
            return
        ts = _now()
        try:
            with self._conn() as conn:
                conn.executemany(
                    "UPDATE entries SET hits=hits+1, last_seen=? WHERE id=?",
                    [(ts, eid) for eid in entry_ids],
                )
        except Exception as exc:  # pragma: no cover
            print(f"[adaptive-lex] auto_fix hit warn: {exc}", flush=True)

    def apply_auto_fixes(self, text: str, *, record_hits: bool = True) -> tuple[str, list[str]]:
        self._get_index()
        with self._lock:
            rules = list(self._auto_rules)
        applied: list[str] = []
        hit_ids: list[int] = []
        out = text
        for pat, right, wrong, entry_id in rules:
            if pat.search(out):
                out = pat.sub(lambda _m, r=right: r, out)
                applied.append(f"{wrong}->{right}")
                hit_ids.append(entry_id)
        if record_hits and hit_ids:
            try:
                self.executor.submit(self._record_auto_fix_hits, hit_ids)
            except RuntimeError:
                pass
        return out, applied

    def recall(
        self,
        raw_text: str,
        *,
        context_texts: Iterable[str | None] = (),
        static_terms: set[str] | None = None,
        top_k: int = TOP_K_DEFAULT,
        budget_ms: float = 12.0,
    ) -> dict[str, Any]:
        return recall_with_index(
            self._get_index(), raw_text, context_texts=context_texts, static_terms=static_terms,
            top_k=top_k, budget_ms=budget_ms,
        )

    @staticmethod
    def format_hint_line(hints: list[dict[str, Any]]) -> str:
        if not hints:
            return ""
        parts = []
        for h in hints:
            span, right = h.get("span") or "", h["right"]
            parts.append(f"{span}→{right}" if span and span != right else right)
        return "音近专词候选（仅当发音/拼写相近且语境吻合才采用，否则忽略）：" + "；".join(parts)

    # -- introspection -------------------------------------------------------------------------
    def stats(self) -> dict[str, Any]:
        with self._conn() as conn:
            by = {
                f"{k}:{s}": c
                for k, s, c in conn.execute("SELECT kind, status, COUNT(*) FROM entries GROUP BY kind, status")
            }
            auto = conn.execute("SELECT COUNT(*) FROM entries WHERE auto_apply=1 AND status='active'").fetchone()[0]
            ev = conn.execute("SELECT COUNT(*) FROM events").fetchone()[0]
            last = conn.execute("SELECT v FROM meta WHERE k='last_mined_at'").fetchone()
        with self._lock:
            idx = self._index
        return {
            "by_kind_status": by,
            "active_total": sum(v for k, v in by.items() if k.endswith(":active")),
            "auto_apply": auto,
            "events": ev,
            "index_size": len(idx.entries) if idx else 0,
            "last_mined_at": last[0] if last else None,
            "pinyin": _HAS_PINYIN,
        }

    def list_entries(self, status: str | None = None, limit: int = 200) -> list[dict[str, Any]]:
        """Best first. Deleted entries are listed only when asked for by status."""
        q = (
            "SELECT id, kind, wrong, right, votes, user_votes, rejections, hits, confidence, status, auto_apply, "
            "owner_set, sources, category, note, first_seen, last_seen FROM entries"
        )
        args: tuple[Any, ...] = ()
        if status:
            q += " WHERE status=?"
            args = (status,)
        else:
            q += " WHERE status<>'deleted'"
        q += " ORDER BY confidence DESC, last_seen DESC LIMIT ?"
        args = args + (limit,)
        with self._conn() as conn:
            return [dict(r) for r in conn.execute(q, args)]

    def recent_events(self, limit: int = 50) -> list[dict[str, Any]]:
        with self._conn() as conn:
            return [dict(r) for r in conn.execute("SELECT * FROM events ORDER BY id DESC LIMIT ?", (limit,))]


class SyncedLearnedRecall:
    """Read-only Top-K recall over the owner's learned entries received through peer sync.
    `provider()` returns (version, items); the index is rebuilt only when the version changes. Callers
    must only use it for the owner channel."""

    def __init__(self, provider: Callable[[], tuple[Any, list[dict[str, Any]]]]):
        self.provider = provider
        self._lock = threading.Lock()
        self._version: Any = object()
        self._index: PhoneticIndex | None = None

    def _get_index(self) -> PhoneticIndex | None:
        version, items = self.provider()
        with self._lock:
            if version == self._version:
                return self._index
        entries: list[Entry] = []
        for i, it in enumerate(items or []):
            if not isinstance(it, dict):
                continue
            kind = it.get("kind") if it.get("kind") in ("fix", "term") else None
            right = str(it.get("right") or "").strip()
            wrong = str(it.get("wrong") or "").strip() if kind == "fix" else ""
            if not kind or not right or (kind == "fix" and not wrong):
                continue
            try:
                conf = max(0.0, min(1.0, float(it.get("confidence") or 0.6)))
                prio = max(0.0, float(it.get("prio") or 0))
            except (TypeError, ValueError):
                conf, prio = 0.6, 0.0
            entries.append(Entry(f"sync:{i}", kind, wrong, right, conf, 0, "sync", prio=prio))
        idx = PhoneticIndex(entries) if entries else None
        with self._lock:
            self._version, self._index = version, idx
        return idx

    def recall(self, raw_text: str, *, top_k: int = 8, budget_ms: float = 12.0) -> dict[str, Any]:
        idx = self._get_index()
        if idx is None or not raw_text:
            return {"hints": [], "ctx_terms": 0, "candidates": 0, "index_size": 0, "recall_ms": 0.0}
        return recall_with_index(idx, raw_text, top_k=top_k, budget_ms=budget_ms)
