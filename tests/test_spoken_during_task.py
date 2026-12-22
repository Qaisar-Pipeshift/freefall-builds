"""Speech while a task runs goes to that task (2026-12-20: push to talk said "Speech recognized. Task did not
start."), and a scroll is never refused because the page moved under it (it reported ok-but-stale while loading)."""

import asyncio
from io import BytesIO

from PIL import Image, ImageDraw

from freefall.brain.loop import Brain
from freefall.commands import parse_line
from freefall.config import Config
from freefall.server.dispatch import stale
from freefall.server.session import Session
from freefall.types import Frame

VOICED = b"\x00\x10\x00\xf0" * 8000


class _Brain:
    """Only what listen() touches of a running SessionBrain."""

    def __init__(self):
        self.cfg = type("C", (), {"guide": False})()
        self.steered = []

    def steer(self, text):
        self.steered.append(text)


def test_spoken_while_busy_goes_to_the_running_task():
    async def run(live):
        s = Session(Config(provider="fake:scripted", decider="local"))
        events, started = [], []

        async def emit(kind, **data):
            events.append(kind)

        async def start(*a, **k):
            started.append(a)

        s.emit, s.start = emit, start
        s.turn_busy = lambda: True
        s.planning = _Brain()
        await s.listen(VOICED, transcript="use Chrome instead", live_talk=live)
        steered = s.planning.steered
        s.planning = None
        await s.close()
        return steered, started, events

    for live in (False, True):
        steered, started, events = asyncio.run(run(live))
        assert steered == ["use Chrome instead"] and started == [] and events == []


class _Fake:
    def __init__(self):
        self.logs = []
        self._steers_unread = []
        self._steer_adds = 0
        self.queued_for_user = []
        self.note_task_id = None
        self.feedback = []

    def _log(self, kind, **_):
        self.logs.append(kind)

    def interrupt(self, reason="user input", **_):
        self.logs.append(("interrupt", reason))


def test_steer_is_read_next_turn_and_a_separate_request_is_queued():
    b = _Fake()
    Brain.steer(b, "  also   open my calendar ")
    assert b._steers_unread == ["also open my calendar"]  # read by the next prompt
    assert ("interrupt", "spoken") in b.logs  # at once: a long wait does not hold the user's words
    assert Brain.unread_steers(b) == ["also open my calendar"] and b._steers_unread == []

    class _Tasks:
        def add(self, text):
            return type("T", (), {"id": 7, "status": "queued"})()

    b.tasks = _Tasks()
    b._steer_adds = 1  # the turn that read the user's words
    Brain._task_cmd(b, parse_line('task add "open my calendar"'))
    assert b.queued_for_user == [7] and b._steer_adds == 0
    Brain._task_cmd(b, parse_line('task add "a plan step of its own"'))  # not from the user: not queued
    assert b.queued_for_user == [7]


def _frame(shift, size=(320, 240), t=0.0):
    im = Image.new("RGB", size, "white")
    ImageDraw.Draw(im).rectangle((100, 60 + shift, 220, 180 + shift), fill=(20, 60, 160))
    buf = BytesIO()
    im.save(buf, "JPEG", quality=80)
    return Frame(buf.getvalue(), im.width, im.height, t)


def test_a_scroll_is_not_stale_when_the_page_moved_under_it():
    planned, moved = _frame(0), _frame(50, t=3.0)
    assert stale(parse_line("click 160 80"), planned, moved, 3.0)  # a click on a moved target is refused
    assert not stale(parse_line("scroll 160 80 0 400"), planned, moved, 3.0)  # a scroll is not
    resized = _frame(0, size=(640, 480), t=3.0)
    assert stale(parse_line("scroll 160 120 0 400"), planned, resized, 3.0)  # another display still is


def test_a_correction_becomes_the_task_the_rest_of_the_run_and_the_done_check_see():
    """"No, open Mail instead" said during "open Slack": later prompts (and the done check) read the corrected task,
    so finishing what the user asked last is not judged by the words it replaced."""
    import asyncio

    from test_brain import make

    brain, provider, backend, _ = make(['wait 10\n', 'done "Mail is open"\n'], max_turns=3)
    brain.steer("no, open Mail instead")
    asyncio.run(brain.run("open Slack"))
    assert "Then the user said: no, open Mail instead" in brain.task
    later = provider.calls[1]["messages"][1].content
    assert "open Slack\nThen the user said: no, open Mail instead" in later
