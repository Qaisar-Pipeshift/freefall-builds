"""Live talk with a duplex voice model: every finished sentence of the conversation reaches the planner, which only
acts. A sentence that is no job must not become typing or an answer card (2026-12-20: the planner typed chat
replies into the focused terminal), and silence or a busy brain is not an error the user sees each time they speak."""

import asyncio

import pytest

from freefall.brain.prompt import LIVE_TALK_HINT
from freefall.config import Config
from freefall.server.session import Session

VOICED = b"\x00\x10\x00\xf0" * 8000  # speech-like PCM16, not silence


def _session():
    s = Session(Config(provider="fake:scripted", decider="local"))
    events = []

    async def emit(kind, **data):
        events.append((kind, data))

    s.emit = emit
    return s, events


def test_hint_says_act_only_and_never_type():
    assert "only act" in LIVE_TALK_HINT
    assert 'done "nothing to do"' in LIVE_TALK_HINT
    assert "Never type a reply" in LIVE_TALK_HINT


@pytest.mark.parametrize("live", [True, False])
def test_listen_passes_the_flag_to_start(live):
    async def run():
        s, events = _session()
        seen = {}

        async def start(text, user=False, live_talk=False, **_):
            seen.update(text=text, user=user, live_talk=live_talk)

        s.start = start
        await s.listen(VOICED, transcript="open notes", live_talk=live)
        await s.close()
        return seen, events

    seen, events = asyncio.run(run())
    assert seen == {"text": "open notes", "user": True, "live_talk": live}
    assert events == []


def test_live_talk_silence_is_not_an_error():
    async def run():
        s, events = _session()
        await s.listen(VOICED, transcript="", live_talk=True)
        await s.listen(VOICED, transcript="", live_talk=False)
        await s.close()
        return events

    events = asyncio.run(run())
    assert [e for e in events if e[0] == "error"] == [("error", {"code": "audio", "message": "No speech heard"})]


def test_live_talk_while_busy_starts_nothing_and_says_nothing():
    async def run():
        s, events = _session()
        started = []

        async def start(*a, **k):
            started.append(a)

        s.start = start
        s.turn_busy = lambda: True
        await s.listen(VOICED, transcript="great, thanks", live_talk=True)
        await s.close()
        return started, events

    started, events = asyncio.run(run())
    assert started == [] and events == []


def test_start_adds_the_hint_only_for_live_talk(monkeypatch):
    async def run(live):
        s, _ = _session()
        hints = []
        real = s.brain

        def brain(*a, **k):
            b = real(*a, **k)
            hints.append(b.hints)
            return b

        s.brain = brain
        await s.start("write a short note to Maya about the build", mode="dry-run", user=True, live_talk=live)
        if s.job:
            s.job.cancel()
        await s.close()
        return hints[0]

    assert LIVE_TALK_HINT in asyncio.run(run(True))
    assert LIVE_TALK_HINT not in asyncio.run(run(False))


def test_one_brain_live_talk_gets_the_conversation_hint_and_no_instant_command():
    """With Freefall's own brain as the voice (converse), even "scroll down" goes to the planner, which says a few
    words and then acts: an instant command would act in silence (2026-12-20: "sometimes she speaks, sometimes
    does not")."""
    from freefall.brain.prompt import LIVE_CONVERSE_HINT

    async def run(live, text):
        s, _ = _session()
        hints, instant = [], []
        real = s.brain

        def brain(*a, **k):
            b = real(*a, **k)
            hints.append(b.hints)
            return b

        s.brain = brain
        s.start_instant = lambda *a, **k: instant.append(a)
        await s.start(text, mode="dry-run", user=True, live_talk=live)
        if s.job:
            s.job.cancel()
        await s.close()
        return (hints[0] if hints else None), instant

    hints, instant = asyncio.run(run("converse", "scroll down"))
    assert instant == [] and LIVE_CONVERSE_HINT in hints and LIVE_TALK_HINT not in hints
    hints, instant = asyncio.run(run(True, "scroll down"))
    assert instant and hints is None  # the voice-model path keeps instant commands


def test_live_talk_ignores_a_turn_that_was_only_a_sound():
    """Speech-to-text writes "嗯。" or "Hmm." for a breath or a click: in live talk that starts nothing (2026-12-21:
    a task every two seconds kept the brain busy and the user's real words waited)."""
    from freefall.audio.utterance import is_filler

    for sound in ("嗯。", "嗯嗯", "Hmm.", "um", "Uh, um.", "[BLANK_AUDIO]", ""):
        assert is_filler(sound), sound
    for words in ("open Slack", "嗯，打开 Slack", "hmm, what time is it", "oh no"):
        assert not is_filler(words), words

    async def run():
        s, events = _session()
        started = []

        async def start(*a, **k):
            started.append(a)

        s.start = start
        await s.listen(VOICED, transcript="嗯。", live_talk=True)
        await s.listen(VOICED, transcript="hmm", live_talk=True)
        await s.listen(VOICED, transcript="open notes", live_talk=True)
        await s.close()
        return started, events

    started, events = asyncio.run(run())
    assert started == [("open notes",)] and events == []


def test_one_brain_live_talk_speaks_an_answer_instead_of_showing_a_card():
    """The user is listening, not reading: in one-brain live talk an answer card becomes a spoken say line."""
    from test_brain import make

    brain, provider, backend, _ = make(['answer "Sorry, I didn\'t catch that"\ndone "asked again"\n'])
    brain.speak_answers = True
    asyncio.run(brain.run("hmm"))
    assert any(c.startswith('say "Sorry, I didn') for c in brain.confirmed), brain.confirmed
    assert not any(c.startswith("answer") for c in brain.confirmed)

    brain, provider, backend, _ = make(['answer "Paris is the capital"\ndone "answered"\n'])
    asyncio.run(brain.run("capital of France?"))  # outside live talk the card stays a card
    assert any(c.startswith("answer") for c in brain.confirmed), brain.confirmed
