"""Drive shares the user's mouse: a click or key of theirs pauses the task, and it goes on. It used to end it."""

import asyncio

import pytest

from freefall.brain import loop
from freefall.providers.fake import FakeProvider
from brain_host import as_brain_host
from test_server import DELETE, client, frame, send, until


@pytest.fixture(autouse=True)
def short_rest(monkeypatch):
    monkeypatch.setattr(loop, "TAKEOVER_IDLE_S", 0.2)


async def ack(ws, command):
    await send(ws, "computer.command.results", results=[dict(cmd_id=command["cmd_id"], ok=True, at=0.6)])


def test_a_touch_pauses_the_task_and_it_goes_on():
    async def run():
        async with client() as (ws, s):
            await send(ws, "input.text.append", text="test")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await send(
                ws, "computer.input.nack", scope="user-input", cmd_ids=[first["cmd_id"]], released=[], resume=True
            )
            await until(ws, "computer.label.updated", label="Paused")
            assert s.job and not s.job.done() and s.current is not None
            await ws.send(frame(18, "gray"))
            await until(ws, "computer.label.updated", label="Thinking")
            again = (await until(ws, "computer.commands"))["cmds"][0]  # planned again, on a new look
            assert again["cmd_id"] != first["cmd_id"]
            await ack(ws, again)
            assert s.current is not None or s.job.done()

    asyncio.run(run())


def test_esc_twice_still_ends_it_and_says_so():
    async def run():
        async with client() as (ws, s):
            await send(ws, "input.text.append", text="test")
            await until(ws, "computer.commands")
            await send(ws, "computer.input.nack", scope="escape", cmd_ids=[], released=[])
            done = await until(ws, "task.updated", state="stopped")
            assert s.job.done() and "Stopped by you" in done["notes"]

    asyncio.run(run())


def test_a_touch_with_nothing_running_is_harmless():
    async def run():
        async with client() as (ws, s):
            await send(ws, "computer.input.nack", scope="user-input", cmd_ids=[], released=[], resume=True)
            await send(ws, "input.text.append", text="test")
            await ws.send(frame(19, "gray"))
            await until(ws, "computer.commands")

    asyncio.run(run())


def test_a_touch_while_it_asks_is_neither_yes_nor_no(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    planner = FakeProvider(script=f"{DELETE}\n")
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
    monkeypatch.setattr("freefall.server.session.scripted", lambda *_: False)

    async def run():
        async with client("background", platform="macos") as (ws, s):
            await send(ws, "input.text.append", text="test")
            await until(ws, "confirm.request")
            turns = s.planning.cfg.max_turns
            await send(ws, "computer.input.nack", scope="user-input", cmd_ids=[], released=[], resume=True)
            await until(ws, "computer.label.updated", label="Paused")
            assert not s.job.done() and s.planning.cfg.max_turns == turns + 1
            await ws.send(frame(18, "gray"))
            again = await until(ws, "confirm.request")  # it asks again instead of hanging for a minute
            assert "did not run: the user was using the computer" in planner.calls[-1]["messages"][1].content
            await send(ws, "confirm.reply", confirm_id=again["confirm_id"], approved=False)
            stopped = await until(ws, "task.updated", state="stopped")
            assert any("needed your OK" in n for n in stopped["notes"])

    asyncio.run(run())


def test_it_waits_until_the_user_really_rests():
    async def run():
        async with client() as (ws, s):
            await send(ws, "input.text.append", text="test")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            turns = s.planning.cfg.max_turns
            touch = dict(scope="user-input", cmd_ids=[first["cmd_id"]], released=[], resume=True)
            for _ in range(6):  # still typing: the app says so again and again
                await send(ws, "computer.input.nack", **touch)
                await asyncio.sleep(0.1)
                assert s.status == "Paused"
            assert s.planning.cfg.max_turns == turns + 1  # one pause, one turn
            await until(ws, "computer.label.updated", label="Thinking")

    asyncio.run(run())
