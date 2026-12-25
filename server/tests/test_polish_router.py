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
    monkeypatch.setattr(
        polish_router,
        "decide_polish_level",
        lambda *args, **kwargs: {"mode": "restructure", "ms": 2.0},
    )

    seen: list[tuple[str, threading.Event]] = []

    def polish_fn(mode: str, cancel_event: threading.Event):
        seen.append((mode, cancel_event))
        if mode == "light":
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
