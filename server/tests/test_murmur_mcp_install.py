import json
import os
import subprocess
import sys
import tomllib
from pathlib import Path

import pytest

import murmur_mcp

SCRIPT = Path(murmur_mcp.__file__)
ENTRY = {"command": "/opt/py thon", "args": ["/x/murmur_mcp.py"]}


def cli(home: Path, *args: str) -> subprocess.CompletedProcess:
    env = {"HOME": str(home), "PATH": os.environ["PATH"]}
    return subprocess.run([sys.executable, str(SCRIPT), "install", *args], env=env, capture_output=True, text=True)


@pytest.fixture
def home(tmp_path):
    (tmp_path / ".claude").mkdir()
    (tmp_path / ".claude.json").write_text(
        json.dumps({"numStartups": 7, "名字": "值", "mcpServers": {"other": {"command": "x", "env": {"K": "secret"}}}})
    )
    (tmp_path / ".claude.json").chmod(0o600)
    (tmp_path / ".codex").mkdir()
    (tmp_path / ".codex/config.toml").write_text('model = "m" # mine\n\n[mcp_servers.other]\ncommand = "x"\n\n[projects."/a b"]\ntrust = 1')
    (tmp_path / ".pi/agent").mkdir(parents=True)
    return tmp_path


def snapshot(home: Path) -> dict[str, bytes]:
    return {str(p): p.read_bytes() for p in home.rglob("*") if p.is_file()}


def test_dry_run_writes_nothing(home):
    before = snapshot(home)
    result = cli(home, "--dry-run")
    assert result.returncode == 0 and "would add" in result.stdout
    assert "secret" not in result.stdout
    assert snapshot(home) == before


def test_install_keeps_everything_else_and_can_run_again(home):
    old_claude, old_codex = (home / ".claude.json").read_bytes(), (home / ".codex/config.toml").read_text()
    result = cli(home)
    assert result.returncode == 0, result.stderr
    assert "cursor: not installed" in result.stdout and not (home / ".cursor").exists()

    claude = json.loads((home / ".claude.json").read_text())
    assert claude["mcpServers"].pop("murmur")["args"] == [str(SCRIPT)]
    assert claude == json.loads(old_claude)
    assert (home / ".claude.json").stat().st_mode & 0o777 == 0o600
    assert (home / ".claude.json.before-murmur").read_bytes() == old_claude

    codex = (home / ".codex/config.toml").read_text()
    assert codex.startswith(old_codex)
    assert tomllib.loads(codex)["mcp_servers"]["murmur"]["args"] == [str(SCRIPT)]
    assert "murmur" in json.loads((home / ".pi/agent/mcp.json").read_text())["mcpServers"]

    after = snapshot(home)
    assert cli(home).stdout.count("already set up") == 3
    assert snapshot(home) == after


def test_broken_config_is_left_alone_and_the_others_still_work(home):
    (home / ".claude.json").write_text('{"mcpServers": {')
    result = cli(home)
    assert result.returncode == 1 and "claude: left" in result.stderr
    assert (home / ".claude.json").read_text() == '{"mcpServers": {'
    assert "murmur" in (home / ".codex/config.toml").read_text()


def test_symlinked_config_stays_a_symlink(home, tmp_path):
    real = tmp_path / "dotfiles.json"
    real.write_text("{}")
    link = home / ".pi/agent/mcp.json"
    link.symlink_to(real)
    assert cli(home, "--client", "pi").returncode == 0
    assert link.is_symlink() and "murmur" in json.loads(real.read_text())["mcpServers"]


def test_json_update_keeps_the_users_own_keys_on_our_entry():
    text = json.dumps({"mcpServers": {"murmur": {"command": "old", "args": [], "enabled": False}}})
    assert json.loads(murmur_mcp.merge_json(text, ENTRY))["mcpServers"]["murmur"] == {**ENTRY, "enabled": False}


def test_toml_update_replaces_only_what_we_wrote():
    first = murmur_mcp.merge_toml('a = 1\n\n[z]\nb = 2\n', ENTRY)
    moved = {"command": "/new", "args": ["/y\\1/murmur_mcp.py"]}
    text = murmur_mcp.merge_toml(first + "\n[after]\nc = 3\n", moved)
    assert tomllib.loads(text) == {"a": 1, "z": {"b": 2}, "mcp_servers": {"murmur": moved}, "after": {"c": 3}}


@pytest.mark.parametrize(
    "text",
    [
        '[mcp_servers.murmur]\nargs = ["a"]\ncommand = "mine"\n',
        '[mcp_servers."murmur"]\ncommand = "mine"\n',
        'mcp_servers.murmur.command = "mine"\n',
        'mcp_servers = { murmur = { command = "mine" } }\n',
        '[mcp_servers]\nx.command = "y"\nmurmur.command = "mine"\n',
        '[mcp_servers.murmur.env]\nA = "b"\n',
    ],
)
def test_toml_entry_of_the_users_own_is_not_touched(text):
    with pytest.raises(murmur_mcp.InstallError):
        murmur_mcp.merge_toml(text, ENTRY)


def test_toml_parent_table_without_murmur_can_be_extended():
    text = murmur_mcp.merge_toml('[mcp_servers]\nx.command = "y"\n', ENTRY)
    assert set(tomllib.loads(text)["mcp_servers"]) == {"x", "murmur"}
