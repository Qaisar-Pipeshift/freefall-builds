"""risk_model_only_risky: the model checks only lines the offline word rules
find risky; everything that asked before still asks (user decision
2026-12-18: "safety check only for risky actions")."""

import asyncio

from freefall.commands import parse_line
from freefall.decide.fake import FakeDecider
from freefall.safety.gate import SafetyGate
from test_gate_floor import files_table, score


def gate(risk=0.1, on=True):
    d = FakeDecider({"risk": score(risk)})
    return SafetyGate(d, platform="macos", model_only_risky=on), d


def run(g, line, context="", **kw):
    return asyncio.run(g.assess(parse_line(line), None, context, **kw))


def test_plain_steps_of_an_ordinary_task_skip_the_model():
    for line in ("click 400 737", "scroll 400 400 0 -5", 'type "Delhi"', 'open "Herdr"'):
        g, d = gate()
        v = run(g, line, "Task: open Herdr and look at the agents")
        assert v.action == "allow" and d.calls == [], line
        if not line.startswith("scroll"):  # scrolling never went to the model
            assert v.backend == "word rules", line


def test_a_click_in_a_send_task_still_goes_to_the_model():
    g, d = gate(risk=0.9)
    v = run(g, "click 400 737", "Task: send Bob the report in Slack")
    assert len(d.calls) == 1 and v.action == "confirm"


def test_return_space_and_risky_names_still_go_to_the_model_and_ask():
    g, d = gate(risk=0.1)
    assert run(g, "press return", "Task: search for flights").backend != "word rules"
    assert run(g, "press space", "Task: search for flights").backend != "word rules"
    v = run(g, "click 70 74", "Task: tidy the reports", under='button "Delete selected"')
    assert v.action == "confirm" and v.backend != "word rules"
    v = asyncio.run(g.assess(parse_line("press #15", elements=files_table()), None, "Task: tidy the reports"))
    assert v.action == "confirm"
    assert len(d.calls) == 4


def test_off_by_default_every_mutating_line_waits_for_the_model():
    g, d = gate(on=False)
    v = run(g, "click 400 737", "Task: open Herdr")
    assert v.backend != "word rules" and len(d.calls) == 1
    assert SafetyGate(FakeDecider(), platform="macos").model_only_risky is False


def test_no_model_configured_keeps_the_old_path():
    g = SafetyGate(None, platform="macos", model_only_risky=True)
    v = asyncio.run(g.assess(parse_line("click 1 1"), None, "Task: open Herdr"))
    assert v.backend != "word rules"
