"""Background mode, the app worked in behind the user's windows: the client's frames show that app alone
(meta "app"). The planner is told so, a point planned on one view never runs on another, and shortcuts that
minimise, hide or switch the user's windows are refused (2026-12-20 Herdr run: the planner, shown only the
user's front window, minimised it with cmd+m)."""

import asyncio
from io import BytesIO

from PIL import Image

from freefall.brain.loop import window_shortcut
from freefall.brain.prompt import build_context
from freefall.commands import parse_line
from freefall.server.dispatch import stale
from freefall.types import Frame

from brain_host import as_brain_host
from test_brain import make
from test_server import client, frame, send


def press(keys):
    return parse_line(f"press {keys}", width=100, height=100)


def _frame(app=None, t=0.0, color="white"):
    im = Image.new("RGB", (320, 240), color)
    buf = BytesIO()
    im.save(buf, "JPEG", quality=80)
    f = Frame(buf.getvalue(), im.width, im.height, t)
    f.meta["display"] = 1
    if app:
        f.meta["app"] = app
    return f


def test_window_shortcuts_are_recognised_on_macos_only():
    for keys in ("cmd+m", "cmd+option+m", "cmd+h", "cmd+option+h", "cmd+grave", "cmd+shift+grave"):
        assert window_shortcut(press(keys), "macos"), keys
    for keys in ("cmd+c", "cmd+l", "cmd+shift+m", "m", "h"):
        assert not window_shortcut(press(keys), "macos"), keys
    assert not window_shortcut(press("cmd+m"), "windows")
    assert not window_shortcut(parse_line('type "cmd+m"', width=100, height=100), "macos")


def test_background_refuses_minimising_and_says_why(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    scripts = ['press cmd+m\nclick 10 10\ndone "ok"\n', 'done "ok"\n']
    brain, provider, backend, _ = make(
        scripts,
        background=True,
        platform="macos",
        app_client=True,
        app_response_timeout_s=0.05,
        early_done_threshold=None,
    )
    brain.cfg.dry_run = False
    asyncio.run(brain.run("check my agent in Herdr"))
    assert backend.posted == []  # neither the minimise nor the rest of its turn ran
    ctx2 = provider.calls[1]["messages"][1].content
    assert "never minimised, hidden or switched" in ctx2
    assert "(skipped: an earlier line was refused)" in ctx2


def test_cmd_m_still_runs_outside_background_mode():
    brain, provider, backend, _ = make(['press cmd+m\ndone "ok"\n'])
    asyncio.run(brain.run("t"))
    assert any(e.kind == "key_down" and e.key == "m" for e in backend.posted)


def test_a_point_planned_on_one_view_never_runs_on_another():
    alone, whole = _frame("Herdr"), _frame(None, t=3.0)
    # Same size and display, but the pixels stand for another app: a click or scroll there is stale.
    assert stale(parse_line("click 160 80"), alone, whole, 3.0)
    assert stale(parse_line("scroll 160 80 0 400"), alone, whole, 3.0)
    assert stale(parse_line("click 160 80"), _frame(None), _frame("Herdr", t=3.0), 3.0)
    # The same view, the same pixels: not stale.
    assert not stale(parse_line("click 160 80"), alone, _frame("Herdr", t=3.0), 3.0)
    assert not stale(parse_line("scroll 160 80 0 400"), alone, _frame("Herdr", t=3.0, color="gray"), 3.0)


def test_the_planner_is_told_the_screenshot_shows_the_app_alone():
    common = dict(
        task="t",
        turn=1,
        max_turns=5,
        held="none",
        confirmed=[],
        feedback=[],
        elements=["#1 button \"Agents\" @ 10 10"],
        elements_app="Herdr",
        frontmost="Ghostty",
    )
    alone = build_context(frame=_frame("Herdr"), **common)
    assert 'it shows only "Herdr", the app you work in' in alone
    assert "may not show it" not in alone  # it does show it
    whole = build_context(frame=_frame(None), **common)
    assert "shows only" not in whole
    assert '"Herdr" is open behind the frontmost app' in whole


def test_frame_meta_carries_the_app_shown():
    async def run():
        async with client() as (ws, s):
            await ws.send(frame(18, "red"))
            await send(ws, "media.frame.meta", seq=18, display=7, app="Herdr")
            await ws.send(frame(19, "blue"))
            await send(ws, "media.frame.meta", seq=19, display=7, app="x" * 500)  # not a name: ignored
            await asyncio.sleep(0.05)
            by_seq = {f.seq: f for f in s.ring.latest(8)}
            assert by_seq[18].meta.get("app") == "Herdr"
            assert "app" not in by_seq[19].meta

    asyncio.run(run())
