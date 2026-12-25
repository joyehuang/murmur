"""Restores the owner's spoken domains: "Alex Chen 点 dev" -> alexchen.dev.

The ASR model has no usable hotword channel (filling its <|startofcontext|> slot makes it drop whole clauses) and
spells a name differently on every take, so listing aliases never converges. This matches the *structure*
<name><surname><dot><tld> and compares Chinese spellings of the name by pinyin. All parts must be present, which
keeps everyday words untouched.

The name, surname and domains come from the `domains` section of `owner_profile.json`; without it nothing is
rewritten. Pure functions, well under 1 ms. Callers must only use this for the owner channel, never for guests.
"""

from __future__ import annotations

import re
from typing import Any

from owner_profile import PROFILE

try:
    from pypinyin import lazy_pinyin
except Exception:  # pragma: no cover - Latin spellings still work
    lazy_pinyin = None  # type: ignore[assignment]

_CJK = r"\u3400-\u9fff"
# A bare "." only counts when glued on both sides: "I'm Alex Chen. App ..." is a sentence end.
_DOT = r"(?:\s*[,，、]?\s*(?:点|點|(?<![A-Za-z])dot(?![A-Za-z]))\s*[,，、]?\s*|\.)"
_TLD = (
    r"(?:(?P<dev>(?:dev|def|deff|deaf|dave|death|depth|dap|div|deb)(?![A-Za-z0-9])|德夫|得夫|戴夫|代(?![码理表替价办])|戴|袋)"
    r"|(?P<app>(?:app|apps|a\s?p\s?p)(?![A-Za-z0-9])|艾普|爱普|阿普)"
    r"|(?P<me>(?:me|mi|mee|be|bee)(?![A-Za-z0-9])|秘密|密(?!码)|秘(?![书钥])|[蜜米迷谜咪觅币脉]|名(?![字单称言])))"
)
_ANY_SUB_RE = re.compile(r"(?<![A-Za-z0-9.\-])([A-Za-z0-9][A-Za-z0-9\-]{0,40})\.$")
_NAME_CUES = r"我叫|我是|叫做|名字|昵称|作者|博客|账号|主页|网站|域名"
_NEVER = r"(?!)"


def _alt(items: Any) -> str:
    """Regex alternation of literal strings, longest first. Matches nothing when empty."""
    words = sorted({str(x) for x in items or [] if str(x)}, key=len, reverse=True)
    return "|".join(map(re.escape, words)) or _NEVER


class SpokenDomains:
    """Compiled rules for one owner. See `owner_profile.example.json` for the config keys."""

    def __init__(self, config: dict[str, Any] | None) -> None:
        cfg = config or {}
        self.base = str(cfg.get("base") or "").strip().lower()
        self.tlds = tuple(t for t in ("dev", "me", "app") if t in (cfg.get("tlds") or []))
        self.enabled = bool(self.base and self.tlds)
        self.display_name = str(cfg.get("display_name") or "").strip()
        self.homophones = tuple(cfg.get("everyday_homophones") or [])
        if not self.enabled:
            return
        cjk_surnames = "".join(cfg.get("surname_chars") or "")
        self._tail_re = re.compile(
            rf"(?:{_alt(cfg.get('surnames'))}"
            rf"|(?:(?<=[a-z])|(?<=[a-z]\s))(?P<weak>{_alt(cfg.get('surname_mishearings'))})"
            rf"|{f'[{re.escape(cjk_surnames)}]' if cjk_surnames else _NEVER}){_DOT}{_TLD}",
            re.I,
        )
        digits = "|".join(r"\s?".join(map(re.escape, str(d))) for d in cfg.get("digit_mishearings") or []) or _NEVER
        self._digit_re = re.compile(rf"(?<!\d)(?<!\d\.)(?:{digits})\s?[0oO]?{_DOT}{_TLD}", re.I)
        self._latin_name_re = re.compile(
            rf"(?<![A-Za-z0-9])(?:{_alt(cfg.get('first_names'))})[\s.,，、]*$", re.I
        )
        self._cjk_name_re = re.compile(rf"([{_CJK}])\s*([{_CJK}])[个了]?[\s,，、]*$")
        pinyin = cfg.get("first_name_pinyin") or [[], []]
        self._first, self._second = set(pinyin[0]), set(pinyin[1])
        # Spoken "点" is also the verb "click", so only these are absorbed as subdomains after it.
        self._sub_words = {**{s: s for s in cfg.get("subdomains") or []}, **(cfg.get("subdomain_mishearings") or {})}
        self._known_sub_re = re.compile(rf"(?<![A-Za-z0-9\-])({_alt(self._sub_words)}){_DOT}$", re.I)
        cues = _alt([self.display_name, *(cfg.get("name_cues") or [])])
        self._name_cue_re = re.compile(rf"{_NAME_CUES}|{cues}", re.I)
        self.host_re = re.compile(
            rf"(?<![A-Za-z0-9.\-])(?:[a-z0-9][a-z0-9\-]*\.)*{re.escape(self.base)}\.(?:{'|'.join(self.tlds)})(?![A-Za-z0-9])",
            re.I,
        )

    def _name_start(self, back: str) -> int | None:
        """Index where a sound-alike of the first name ending at the end of `back` starts, or None."""
        m = self._latin_name_re.search(back)
        if m:
            return m.start()
        m = self._cjk_name_re.search(back)
        if m and lazy_pinyin is not None:
            a, b = lazy_pinyin(m.group(1) + m.group(2))
            if a in self._first and b in self._second:
                return m.start()
        return None

    def _subdomain(self, back: str) -> tuple[int, str] | None:
        m = self._known_sub_re.search(back)
        if m:
            return m.start(), self._sub_words[m.group(1).lower()] + "."
        m = _ANY_SUB_RE.search(back)
        return (m.start(), m.group(1).lower() + ".") if m else None

    def normalize(self, text: str) -> str:
        """Rewrite every spoken or misheard form of the owner's domains into its canonical spelling."""
        if not text or not self.enabled:
            return text
        hits = [(m, False) for m in self._tail_re.finditer(text)] + [(m, True) for m in self._digit_re.finditer(text)]
        if not hits:
            return text
        out: list[str] = []
        pos = 0
        for m, digits in sorted(hits, key=lambda h: h[0].start()):
            if m.start() < pos:
                continue
            if not digits and m.group("weak") and m.group("me") == "名":
                continue  # "Alex Chan 点名要他" is about a person
            start = m.start() if digits else self._name_start(text[pos:m.start()])
            if start is None:
                continue
            if not digits:
                start += pos
            sub = self._subdomain(text[pos:start])
            host = f"{self.base}.{next(t for t in self.tlds if m.group(t))}"
            if sub:
                start, host = pos + sub[0], sub[1] + host
            out += [text[pos:start], host]
            pos = m.end()
        out.append(text[pos:])
        joined = "".join(out)
        # CJK/Latin spacing, as in the casual style: "我的 alexchen.me 是".
        return self.host_re.sub(
            lambda h: (" " if re.match(rf"[{_CJK}]", joined[h.start() - 1 : h.start()] or "") else "")
            + h.group(0).lower()
            + (" " if re.match(rf"[{_CJK}]", joined[h.end() : h.end() + 1]) else ""),
            joined,
        )

    def reconcile(self, polished: str, transcript: str) -> str:
        """Post-polish guard: normalize again, and undo a swapped suffix ("点 App" polished into .dev).
        Only when it is unambiguous: one domain was spoken and the output has one other domain instead."""
        if not self.enabled:
            return polished
        out = self.normalize(polished)
        said = {h.lower() for h in self.host_re.findall(transcript or "")}
        got = {h.lower() for h in self.host_re.findall(out or "")}
        if len(said) == 1 and len(got) == 1 and said != got:
            right = next(iter(said))
            out = self.host_re.sub(right, out)
        if self.display_name and not self._name_cue_re.search(transcript or ""):
            # An everyday word that sounds like the owner's name must not be polished into the name.
            for word in self.homophones:
                if word in (transcript or "") and word not in out:
                    out = re.sub(rf" ?(?<![A-Za-z]){re.escape(self.display_name)}(?![A-Za-z]) ?", word, out)
        return out


_OWNER = SpokenDomains(PROFILE.get("domains"))
normalize_owner_domains = _OWNER.normalize
reconcile_polished = _OWNER.reconcile


def strip_echoed_context(polished: str, context_before: str | None, transcript: str) -> str:
    """Drop leading paragraphs/lines the polisher copied from <context_before> instead of the speech."""
    def squash(s: str | None) -> str:
        return re.sub(r"[\s,，.。!！?？:：;；]+", "", s or "").lower()

    ctx, said = squash(context_before), squash(transcript)
    if not ctx or not polished:
        return polished
    lines = polished.split("\n")
    i = 0
    while i < len(lines) - 1:
        s = squash(lines[i])
        if s and (len(s) < 10 or s not in ctx or s in said):
            break
        i += 1
    rest = "\n".join(lines[i:]).strip()
    return rest if i and rest and any(squash(x) for x in lines[:i]) else polished
