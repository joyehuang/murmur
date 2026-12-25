import os
import time

import pytest

import post_transcribe


@pytest.fixture
def hook(tmp_path):
    def write(script: str, mode: int = 0o755):
        path = tmp_path / "post-transcribe"
        path.write_text(script)
        path.chmod(mode)
        return path

    return write


def run(path, text="原来的文字", **kwargs):
    return post_transcribe.run({"text": text, "raw_text": "raw", "app": "Terminal"}, path, **kwargs)


def test_missing_or_not_executable_hook_does_nothing(hook, tmp_path):
    assert run(tmp_path / "nothing") == ("原来的文字", None)
    assert run(hook("#!/bin/sh\necho changed\n", 0o644)) == ("原来的文字", None)


def test_hook_reads_json_and_rewrites_the_text(hook):
    path = hook(
        "#!/usr/bin/env python3\nimport json, sys\nd = json.load(sys.stdin)\nprint(d['text'] + '|' + d['app'])\n"
    )
    text, report = run(path)
    assert text == "原来的文字|Terminal"
    assert (report["changed"], report["route"], report["error"]) == (True, "paste", None)


def test_hook_that_ignores_stdin_still_works_with_a_long_text(hook):
    long_text = "字" * 200_000
    assert run(hook("#!/bin/sh\necho short\n"), long_text)[0] == "short"


@pytest.mark.parametrize(
    ("stdout", "expected"),
    [
        ("new\nlines\n", ("new\nlines", "paste")),
        ("", ("old", "paste")),
        (" \n", ("old", "paste")),
        ('{"text": "new", "route": "murmur"}', ("new", "murmur")),
        ('{"route": "none"}', ("old", "none")),
        ('{"text": "", "route": "nonsense"}', ("old", "paste")),
        ('{"text": 5}', ("old", "paste")),
        ('{"port": 8765}', ('{"port": 8765}', "paste")),  # dictated JSON is text
        ("42", ("42", "paste")),
    ],
)
def test_output(stdout, expected):
    assert post_transcribe.parse_output(stdout, "old") == expected


def test_failures_keep_the_original(hook):
    for script in (
        "#!/bin/sh\necho half\necho broken >&2\nexit 3\n",
        "#!/no/such/interpreter\n",
        "#!/bin/sh\nprintf '\\377\\376'\n",
    ):
        text, report = run(hook(script))
        assert text == "原来的文字"
        assert report["error"] and report["route"] == "paste" and not report["changed"]


def test_timeout_keeps_the_original_and_stops_child_processes(hook, tmp_path):
    pid_file = tmp_path / "child"
    path = hook(f"#!/bin/sh\necho partial\nsleep 60 &\necho $! > {pid_file}\nwait\n")
    started = time.monotonic()
    text, report = run(path, timeout_s=1)
    assert time.monotonic() - started < 5
    assert text == "原来的文字" and "timed out" in report["error"]
    child = int(pid_file.read_text())
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        try:
            os.kill(child, 0)
        except ProcessLookupError:
            return
        if os.path.exists(f"/proc/{child}/stat") and open(f"/proc/{child}/stat").read().split()[2] == "Z":
            return
        time.sleep(0.05)
    pytest.fail("the child process survived")
