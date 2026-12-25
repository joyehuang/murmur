"""Pure-logic routing and cancellation tests for polish_router."""

import threading

import polish_router


def test_dual_speculation_cancels_losing_branch_immediately(monkeypatch):
    monkeypatch.setattr(polish_router, "DUAL_SPECULATION", True)
    monkeypatch.setattr(
        polish_router,
        "decide_polish_level",
        lambda *args, **kwargs: {"mode": "medium", "ms": 2.0},
    )

    events: dict[str, threading.Event] = {}
    started = {m: threading.Event() for m in ("medium", "restructure")}
    loser_cancelled = threading.Event()

    def polish_fn(mode: str, cancel_event: threading.Event):
        events[mode] = cancel_event
        started[mode].set()
        if mode == "restructure":
            if cancel_event.wait(timeout=2.0):
                loser_cancelled.set()
                return ("cancelled", mode)
            return ("completed_too_late", mode)
        # Winner waits briefly so the loser's cancellation is observed before return.
        loser_cancelled.wait(timeout=2.0)
        return ("polished_medium", mode)

    out, router = polish_router.route_and_polish(
        polish_fn,
        text_for_decision="some text",
        heuristic_mode="medium",
        signals={"units": 30, "reasons": []},
        app_name=None,
        bundle_id=None,
    )
    assert out == ("polished_medium", "medium")
    assert router["speculated"] == ["medium", "restructure"]
    assert router["final"] == "medium"
    assert router["speculative_hit"] is True
    assert loser_cancelled.is_set()
    assert events["restructure"].is_set()
    assert not events["medium"].is_set()


def test_reroute_cancels_initial_speculative_branch(monkeypatch):
    monkeypatch.setattr(polish_router, "DUAL_SPECULATION", True)
    light_started = threading.Event()

    def decide(*args, **kwargs):
        light_started.wait(timeout=2.0)  # a branch that never started has nothing to cancel
        return {"mode": "restructure", "ms": 2.0}

    monkeypatch.setattr(polish_router, "decide_polish_level", decide)

    seen: list[tuple[str, threading.Event]] = []

    def polish_fn(mode: str, cancel_event: threading.Event):
        seen.append((mode, cancel_event))
        if mode == "light":
            light_started.set()
            cancel_event.wait(timeout=2.0)
        return (f"out:{mode}",)

    out, router = polish_router.route_and_polish(
        polish_fn,
        text_for_decision="some text",
        heuristic_mode="light",
        signals={"units": 30, "reasons": []},
        app_name=None,
        bundle_id=None,
    )
    assert out == ("out:restructure",)
    assert router["speculated"] == ["light"]
    assert router["final"] == "restructure"
    assert router["speculative_hit"] is False
    light_ev = next(ev for m, ev in seen if m == "light")
    assert light_ev.is_set()


def test_speculative_early_mode_disables_dual_branch(monkeypatch):
    monkeypatch.setattr(polish_router, "DUAL_SPECULATION", True)
    monkeypatch.setattr(
        polish_router,
        "decide_polish_level",
        lambda *args, **kwargs: {"mode": kwargs.get("heuristic_mode", "medium"), "ms": 1.0},
    )

    for heuristic in ("medium", "restructure"):
        called: list[str] = []

        def polish_fn(mode: str, cancel_event: threading.Event):
            called.append(mode)
            return (f"out:{mode}",)

        out, router = polish_router.route_and_polish(
            polish_fn,
            text_for_decision="some text",
            heuristic_mode=heuristic,
            signals={"units": 40, "reasons": []},
            app_name=None,
            bundle_id=None,
            speculative=True,
        )
        assert out == (f"out:{heuristic}",)
        assert called == [heuristic]
        assert router["speculated"] == [heuristic]
        assert router["speculative_hit"] is True


def test_legacy_single_arg_polish_fn_still_works(monkeypatch):
    monkeypatch.setattr(polish_router, "DUAL_SPECULATION", False)
    monkeypatch.setattr(
        polish_router,
        "decide_polish_level",
        lambda *args, **kwargs: {"mode": "medium", "ms": 1.0},
    )

    out, router = polish_router.route_and_polish(
        lambda mode: (f"legacy:{mode}",),
        text_for_decision="some text",
        heuristic_mode="medium",
        signals={"units": 20, "reasons": []},
        app_name=None,
        bundle_id=None,
    )
    assert out == ("legacy:medium",)
    assert router["final"] == "medium"


LONG_MULTI_POINT = (
    "先说一下为什么要做这个值班工具，现在大家的记录都写在各自的群里，换个人接班就找不到了。我们做的一个事情是什么呢？首先每次告警它会自动建一条记录，"
    "会先把相关日志贴上去。还有一个点就是回到刚才说的，群里那些东西也没法搜，我们这个都存在自己的库里。另外一个点就是半夜处理完不想打字，也可以直接发语音给它。"
)


def test_long_speech_with_signposts_skips_the_decision_call():
    assert polish_router.count_discourse_markers(LONG_MULTI_POINT) >= 3
    signals = {"units": 150, "reasons": ["discursive:4"], "discursive": True}
    assert polish_router.needs_decision(150, signals, "restructure", "auto", False) == "discursive_long"
    # An explicit level and an inline edit still win.
    assert polish_router.needs_decision(150, signals, "restructure", "light", False) == "explicit_mode"
    assert polish_router.needs_decision(150, signals, "restructure", "auto", True) == "inline"


def test_plain_speech_has_no_signposts():
    for text in (
        "这个接口为什么返回 500？帮我看一下日志。",
        "明天下午三点开会，地点在二楼，记得带上电脑，还有一件衣服落在我这了。",
        "你刚才发的文件我看完了，没有问题，可以直接合并。",
    ):
        assert polish_router.count_discourse_markers(text) < 2


def test_strip_outline_never_leaks_the_outline():
    strip = polish_router.strip_outline
    assert strip("<plan>\n总：起因\n</plan>\n<final>\n第一段\n\n第二段\n</final>") == "第一段\n\n第二段"
    assert strip("<plan>总：起因</plan>\n正文") == "正文"
    assert strip("<final>正文写到一半") == "正文写到一半"
    assert strip("直接输出的正文") == "直接输出的正文"
    # Cut off inside the outline: nothing usable, the caller falls back to the raw words.
    assert strip("<plan>总：起因\n首先") == ""


def test_spoken_versions_become_digits_but_times_do_not():
    conv = polish_router.spoken_versions_to_digits
    assert conv("换成 Sonnet五点五 试试") == "换成 Sonnet 5.5 试试"
    assert conv("用 Gemini 二点五 跑一遍") == "用 Gemini 2.5 跑一遍"
    for text in ("Zoom 三点五十分开会", "Slack 五点一刻提醒我", "等零点三秒", "明天三点五个人开会"):
        assert conv(text) == text
