#!/usr/bin/env python3
"""MCP server (stdio) for the local Murmur server, and `install`, which adds it to your coding agents.

Needs only Python 3.9 and its standard library, so an agent can start it without the server's environment.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable

BASE_URL = os.environ.get("MURMUR_SERVER_URL", "http://127.0.0.1:8765").rstrip("/")
PROTOCOL_VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
# A system proxy must not see requests to this Mac.
_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))

MURMUR_FIELDS = (
    "id", "ts", "polished_text", "raw_verbatim", "tag", "tags", "source_device", "active_app", "selection", "clipboard",
)
DICTATION_FIELDS = ("id", "ts", "active_app", "source_device", "polished_text", "raw_verbatim", "user_edited_text")


class ToolError(Exception):
    """Shown to the agent as the tool's result."""


def _request(path: str, params: dict[str, Any] | None = None, body: dict[str, Any] | None = None) -> dict[str, Any]:
    query = urllib.parse.urlencode({k: v for k, v in (params or {}).items() if v not in (None, "")})
    req = urllib.request.Request(
        f"{BASE_URL}{path}{'?' + query if query else ''}",
        data=None if body is None else json.dumps(body).encode(),
        headers={"Content-Type": "application/json"},
    )
    try:
        with _OPENER.open(req, timeout=15) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as exc:
        try:
            detail = json.loads(exc.read())
            detail = detail.get("error") or detail.get("detail") or detail
        except (ValueError, AttributeError):
            detail = exc.reason
        raise ToolError(f"Murmur server refused the request (HTTP {exc.code}): {detail}")
    except (OSError, ValueError) as exc:
        raise ToolError(f"The Murmur server at {BASE_URL} is not reachable ({exc}). Ask the user to start it.")


def _pick(item: dict[str, Any], fields: tuple[str, ...]) -> dict[str, Any]:
    out = {k: item[k] for k in fields if item.get(k) not in (None, "", [])}
    if out.get("raw_verbatim") == out.get("polished_text"):
        out.pop("raw_verbatim", None)
    return out


def _text_arg(args: dict[str, Any], name: str, required: bool = False) -> str:
    value = args.get(name)
    if value is not None and not isinstance(value, str):
        raise ToolError(f"{name} must be a string")
    value = (value or "").strip()
    if required and not value:
        raise ToolError(f"{name} is required")
    return value


def _limit_arg(args: dict[str, Any], default: int, maximum: int) -> int:
    value = args.get("limit", default)
    if isinstance(value, bool) or not isinstance(value, int):
        raise ToolError("limit must be a whole number")
    return max(1, min(maximum, value))


def search_murmurs(args: dict[str, Any]) -> Any:
    found = _request("/v1/murmurs", {
        "q": _text_arg(args, "query"),
        "tag": _text_arg(args, "tag"),
        "date_from": _text_arg(args, "date_from"),
        "date_to": _text_arg(args, "date_to"),
        "limit": _limit_arg(args, 20, 100),
    })
    return {"total": found["total"], "items": [_pick(m, MURMUR_FIELDS) for m in found["items"]]}


def list_recent_dictations(args: dict[str, Any]) -> Any:
    limit = _limit_arg(args, 20, 100)
    query = _text_arg(args, "query")
    if query:
        found = _request("/v1/sessions/search", {"q": query, "limit": limit})
    else:
        found = _request("/v1/sessions/recent", {"limit": limit})
    return {"items": [_pick(d, DICTATION_FIELDS) for d in found["items"]]}


def get_murmur(args: dict[str, Any]) -> Any:
    murmur_id = _text_arg(args, "id", required=True)
    return _request(f"/v1/murmurs/{urllib.parse.quote(murmur_id, safe='')}")


def learn_lexicon(args: dict[str, Any]) -> Any:
    result = _request("/v1/lexicon/learn", body={
        "wrong": _text_arg(args, "wrong", required=True),
        "right": _text_arg(args, "right", required=True),
        "category": _text_arg(args, "category"),
        "context_note": _text_arg(args, "context_note"),
    })
    if not result.get("ok"):
        raise ToolError("Not learned: the user turned this entry off.")
    return {k: result[k] for k in ("ok", "wrong", "right", "entry") if k in result}


def _schema(required: tuple[str, ...] = (), **properties: dict[str, Any]) -> dict[str, Any]:
    return {"type": "object", "properties": properties, "required": list(required), "additionalProperties": False}


def _str(description: str) -> dict[str, Any]:
    return {"type": "string", "description": description}


_LIMIT = {"type": "integer", "minimum": 1, "maximum": 100, "default": 20}

TOOLS: dict[str, tuple[Callable[[dict[str, Any]], Any], str, dict[str, Any]]] = {
    "search_murmurs": (
        search_murmurs,
        "Search the user's murmurs: short thoughts, ideas and to-dos they spoke and saved. Newest first. "
        "Leave out query to list the latest ones.",
        _schema(
            query=_str("Words that must all appear"),
            tag=_str("想法 (idea), 待办 (to-do), 疑问 (question), 情绪 (mood) or 日常 (note)"),
            date_from=_str("First day, YYYY-MM-DD"),
            date_to=_str("Last day, YYYY-MM-DD"),
            limit=_LIMIT,
        ),
    ),
    "list_recent_dictations": (
        list_recent_dictations,
        "List what the user recently dictated into any app, newest first. polished_text is what was pasted; "
        "raw_verbatim is the recognised speech, if it differs.",
        _schema(query=_str("Only dictations that contain this text"), limit=_LIMIT),
    ),
    "get_murmur": (
        get_murmur, "Get one murmur with all its details.", _schema(("id",), id=_str("Murmur id, such as m_20261225_143200_a1b2"))
    ),
    "learn_lexicon": (
        learn_lexicon,
        "Teach Murmur a word it misheard, so that later dictations get it right. Use it when the context shows "
        "what the user meant. Both forms must sound alike; this is not for rewording.",
        _schema(
            ("wrong", "right"),
            wrong=_str("What was transcribed"),
            right=_str("The correct spelling"),
            category=_str("Optional kind of word, such as project or person"),
            context_note=_str("Optional: how you know"),
        ),
    ),
}


def _tool_list() -> list[dict[str, Any]]:
    return [
        {
            "name": name,
            "description": description,
            "inputSchema": schema,
            "annotations": {"readOnlyHint": name != "learn_lexicon", "destructiveHint": False, "openWorldHint": False},
        }
        for name, (_, description, schema) in TOOLS.items()
    ]


def _error(msg_id: Any, code: int, message: str) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": message}}


def handle(msg: Any) -> dict[str, Any] | None:
    """The reply to one JSON-RPC message, or None for notifications and responses."""
    if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0":
        return _error(None, -32600, "Invalid request")
    if "id" not in msg or "method" not in msg:
        return None
    msg_id, method = msg["id"], msg["method"]
    params = msg.get("params") or {}
    if not isinstance(params, dict):
        return _error(msg_id, -32602, "params must be an object")
    if method == "initialize":
        wanted = params.get("protocolVersion")
        result: dict[str, Any] = {
            "protocolVersion": wanted if wanted in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0],
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "murmur", "version": "1.0.0"},
        }
    elif method == "ping":
        result = {}
    elif method == "tools/list":
        result = {"tools": _tool_list()}
    elif method == "tools/call":
        tool = TOOLS.get(str(params.get("name")))
        args = params.get("arguments") or {}
        if tool is None or not isinstance(args, dict):
            return _error(msg_id, -32602, f"Unknown tool or invalid arguments: {params.get('name')}")
        try:
            text, failed = json.dumps(tool[0](args), ensure_ascii=False, indent=1), False
        except ToolError as exc:
            text, failed = str(exc), True
        except Exception as exc:  # one bad answer must not end the session
            text, failed = f"Unexpected answer from the Murmur server: {exc!r}", True
        result = {"content": [{"type": "text", "text": text}], "isError": failed}
    else:
        return _error(msg_id, -32601, f"Method not found: {method}")
    return {"jsonrpc": "2.0", "id": msg_id, "result": result}


def serve() -> None:
    for line in sys.stdin.buffer:
        if not line.strip():
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            reply: Any = _error(None, -32700, "Parse error")
        else:
            if isinstance(msg, list) and msg:  # batches exist only in protocol 2025-03-26
                reply = [r for r in map(handle, msg) if r is not None]
            else:
                reply = handle(msg)
        if reply:
            sys.stdout.buffer.write(json.dumps(reply).encode() + b"\n")
            sys.stdout.buffer.flush()


# --- install ---------------------------------------------------------------------------------------


class InstallError(Exception):
    pass


def server_command() -> dict[str, Any]:
    script = Path(__file__).resolve()
    venv_python = script.parent / ".venv" / "bin" / "python"
    return {"command": str(venv_python if venv_python.exists() else sys.executable), "args": [str(script)]}


def client_configs() -> dict[str, tuple[Path, Path]]:
    """Client: (path that exists if it is installed, config file)."""
    home = Path.home()
    claude_dir = os.environ.get("CLAUDE_CONFIG_DIR")
    codex = Path(os.environ.get("CODEX_HOME") or home / ".codex")
    pi = Path(os.environ.get("PI_CODING_AGENT_DIR") or home / ".pi" / "agent").expanduser()
    return {
        "claude": (
            Path(claude_dir or home / ".claude"),
            Path(claude_dir) / ".claude.json" if claude_dir else home / ".claude.json",
        ),
        "codex": (codex, codex / "config.toml"),
        "cursor": (home / ".cursor", home / ".cursor" / "mcp.json"),
        "pi": (pi, pi / "mcp.json"),
    }


def merge_json(text: str, entry: dict[str, Any]) -> str:
    try:
        config = json.loads(text) if text.strip() else {}
    except ValueError as exc:
        raise InstallError(f"not valid JSON ({exc})")
    servers = config.setdefault("mcpServers", {}) if isinstance(config, dict) else None
    if not isinstance(servers, dict):
        raise InstallError("mcpServers is not an object")
    current = servers.get("murmur")
    merged = {**(current if isinstance(current, dict) else {}), **entry}
    if merged == current:
        return text
    servers["murmur"] = merged
    return json.dumps(config, ensure_ascii=False, indent=2) + "\n"


def merge_toml(text: str, entry: dict[str, Any]) -> str:
    """Appends our table, or replaces the lines this command wrote earlier. Everything else stays as it is."""
    block = "[mcp_servers.murmur]\ncommand = {}\nargs = {}\n".format(
        json.dumps(entry["command"], ensure_ascii=False), json.dumps(entry["args"], ensure_ascii=False)
    )
    if block in text:
        return text
    ours = re.compile(r'^\[mcp_servers\.murmur\]\ncommand = ".*"\nargs = \[.*\]\n', re.M)
    if ours.search(text):
        return ours.sub(lambda _: block, text, count=1)
    if re.search(r"""^\s*(\[\s*mcp_servers\s*\.\s*["']?murmur\b|mcp_servers\s*[.=])""", text, re.M) or re.search(
        r"""^\s*\[\s*mcp_servers\s*\]\s*(#.*)?$(?:\n(?!\s*\[).*)*?\n\s*["']?murmur\b""", text, re.M
    ):
        raise InstallError(f"it already has its own mcp_servers entry; add this by hand:\n{block}")
    gap = "" if not text else "\n" if text.endswith("\n") else "\n\n"
    return text + gap + block


def write_config(path: Path, before: bytes | None, text: str) -> None:
    """Replaces the file in one step, keeps its mode and saves a copy of the old one."""
    path = path.resolve()  # keep a symlink into a dotfiles folder
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(text.encode())
        if before is not None:
            shutil.copymode(path, tmp)
            shutil.copy2(path, path.with_name(path.name + ".before-murmur"))
        if (path.read_bytes() if path.exists() else None) != before:
            raise InstallError("it changed while it was being updated; run the command again")
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def install(clients: list[str], dry_run: bool) -> int:
    configs = client_configs()
    entry = server_command()
    failed = False
    for name in clients or list(configs):
        marker, path = configs[name]
        if not clients and not (marker.exists() or path.exists()):
            print(f"{name}: not installed, skipped")
            continue
        try:
            before = path.read_bytes() if path.exists() else None
            text = (before or b"").decode("utf-8")
            if name == "codex":
                after = merge_toml(text, entry)
            else:
                after = merge_json(text, {"type": "stdio", **entry} if name == "claude" else entry)
            if after == text:
                print(f"{name}: already set up in {path}")
            elif dry_run:
                print(f"{name}: would add murmur to {path}")
            else:
                write_config(path, before, after)
                print(f"{name}: added murmur to {path}")
        except (InstallError, OSError, UnicodeDecodeError) as exc:
            failed = True
            print(f"{name}: left {path} unchanged: {exc}", file=sys.stderr)
    if dry_run:
        print(f"Command: {entry['command']} {' '.join(entry['args'])}")
    return 1 if failed else 0


def main() -> int:
    parser = argparse.ArgumentParser(prog="murmur-mcp", description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="action")
    sub.add_parser("serve", help="run the MCP server on stdin and stdout (default)")
    add = sub.add_parser("install", help="add the server to Claude Code, Codex, Cursor and Pi")
    add.add_argument(
        "--client", action="append", choices=list(client_configs()), default=[], help="only this one; can be repeated"
    )
    add.add_argument("--dry-run", action="store_true", help="show what would change")
    args = parser.parse_args()
    if args.action == "install":
        return install(args.client, args.dry_run)
    try:
        serve()
    except (KeyboardInterrupt, BrokenPipeError):
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
