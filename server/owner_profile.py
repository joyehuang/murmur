"""Who the owner of this server is, for name and domain correction. Everything here is optional.

Read from `owner_profile.json` (git-ignored, see `owner_profile.example.json`) or the file named in
`MURMUR_OWNER_PROFILE`. Without one, every owner-specific rule is off.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

PROFILE_PATH = Path(
    os.environ.get("MURMUR_OWNER_PROFILE", str(Path(__file__).resolve().parent / "owner_profile.json"))
).expanduser()


def load_profile(path: Path = PROFILE_PATH) -> dict[str, Any]:
    if not path.is_file():
        return {}
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError(f"{path}: expected a JSON object")
    return data


PROFILE = load_profile()
# One sentence about the speaker for the polish prompt: names, domains, products and what not to touch.
SPEAKER_HINT = str(PROFILE.get("speaker_hint") or "").strip()
# Lexicon entries containing any of these never reach the guest channel.
PRIVATE_SUBSTRINGS = tuple(str(s).strip().lower() for s in PROFILE.get("private_substrings") or [] if str(s).strip())
