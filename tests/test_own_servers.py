"""A planner and speech-to-text on the user's own servers: each has its own address and key, the thinking and request
settings reach the wire as documented, and talking opens the connections early. Offline: httpx.MockTransport only."""

import asyncio
import json

import httpx
import pytest

from freefall.audio.stt import make_stt
from freefall.commands import NORM1000, PIXELS, model_space
from freefall.config import Config, ConfigError, load_config
from freefall.decide import get_decider
from freefall.providers import _http, get_provider
from freefall.providers.base import Message
from freefall.providers.deepseek import DeepSeekProvider
from freefall.safety.egress import stt_is_local
from freefall.server.session import Session

PLAN = "https://plan.example.invalid/v1"
VOICE = "https://voice.example.invalid/v1"


@pytest.fixture
def cfg(monkeypatch):
    monkeypatch.setenv("OPENAI_COMPATIBLE_API_KEY", "plan-key-123456")
    monkeypatch.setenv("REMOTE_STT_API_KEY", "voice-key-123456")
    c = Config(provider="openai-compatible:m", stt="remote-stt:asr")
    c.base_urls |= {"openai-compatible": PLAN, "remote-stt": VOICE}
    return c


def body(cfg, **kw):
    for k, v in kw.items():
        setattr(cfg, k, v)
    return get_provider("openai-compatible:m", cfg).payload([Message("user", "hi")], [], 600)


def serve(monkeypatch, handler):
    """Every pooled client answers from `handler`; returns the requests seen."""
    seen = []

    def answer(request):
        seen.append(request)
        return handler(request)

    monkeypatch.setattr(_http, "client", lambda url="": httpx.AsyncClient(transport=httpx.MockTransport(answer)))
    monkeypatch.setattr("freefall.audio.stt.client", _http.client)
    return seen


# ---- each service keeps its own address and key


def test_the_recording_goes_to_the_speech_server_with_its_own_key(cfg, monkeypatch):
    seen = serve(monkeypatch, lambda r: httpx.Response(200, json={"text": " open mail "}))
    cfg.stt_words, cfg.stt_language = "Freefall,  Qdrant", "en"
    assert asyncio.run(make_stt(cfg.stt, cfg).transcribe(b"\0\0" * 2400, 24000)) == "open mail"
    (r,) = seen
    assert str(r.url) == VOICE + "/audio/transcriptions"
    assert r.headers["authorization"] == "Bearer voice-key-123456"
    sent = r.content.decode("latin-1")
    assert "Freefall, Qdrant" in sent and 'name="language"' in sent
    assert "plan-key" not in sent


def test_a_speech_server_without_a_key_gets_none_not_the_planners(cfg, monkeypatch):
    monkeypatch.delenv("REMOTE_STT_API_KEY")
    seen = serve(monkeypatch, lambda r: httpx.Response(200, json={"text": "x"}))
    stt = make_stt(cfg.stt, cfg)
    assert not stt.key_missing
    asyncio.run(stt.transcribe(b"\0\0" * 240, 24000))
    assert "authorization" not in seen[0].headers


def test_speech_needs_its_own_address(cfg):
    cfg.base_urls.pop("remote-stt")
    with pytest.raises(ValueError, match="FREEFALL_REMOTE_STT_BASE_URL"):
        make_stt(cfg.stt, cfg)


def test_speech_counts_as_local_only_on_loopback(cfg):
    assert not stt_is_local("remote-stt:asr", cfg)
    cfg.base_urls["remote-stt"] = "http://127.0.0.1:9000/v1"
    assert stt_is_local("remote-stt:asr", cfg)


# ---- thinking, effort and extra fields on the wire


@pytest.mark.parametrize(
    "thinking, effort, sent_effort, switch, more_room",
    [
        ("", "", None, None, False),
        ("off", "", "none", False, False),
        ("off", "low", "low", False, False),  # GLM reads "none" as its highest effort
        ("on", "", None, True, True),
        ("on", "high", "high", True, True),
        ("on", "none", None, True, True),  # a contradiction: thinking on wins
        ("", "low", "low", None, True),
    ],
)
def test_thinking_and_effort(cfg, thinking, effort, sent_effort, switch, more_room):
    p = body(cfg, thinking=thinking, reasoning_effort=effort)
    assert p.get("reasoning_effort") == sent_effort
    assert (p.get("chat_template_kwargs") or {}).get("thinking") is switch
    assert (p["max_tokens"] > 600) is more_room


def test_extra_fields_win_and_merge(cfg):
    p = body(
        cfg, thinking="off", temperature=0.0, extra_body='{"top_p": 0.9, "chat_template_kwargs": {"thinking": true}}'
    )
    assert p["temperature"] == 0.0 and p["top_p"] == 0.9
    assert p["chat_template_kwargs"] == {"thinking": True, "enable_thinking": False}
    assert p["model"] == "m" and p["stream"] is True


@pytest.mark.parametrize("bad", ["[1]", "{", '{"messages": []}', '{"stream": false}', '{"a": "' + "x" * 5000 + '"}'])
def test_bad_extra_fields_are_refused_at_start(monkeypatch, tmp_path, bad):
    monkeypatch.setenv("FREEFALL_EXTRA_BODY", bad)
    path = tmp_path / "c.toml"
    path.write_text("")
    with pytest.raises(ConfigError, match="extra_body"):
        load_config(path)


@pytest.mark.parametrize("name, value", [("THINKING", "maybe"), ("TEMPERATURE", "3"), ("TEMPERATURE", "warm")])
def test_bad_settings_are_refused_at_start(monkeypatch, tmp_path, name, value):
    monkeypatch.setenv(f"FREEFALL_{name}", value)
    path = tmp_path / "c.toml"
    path.write_text("")
    with pytest.raises(ConfigError, match=f"(?i){name}"):
        load_config(path)


def test_a_server_that_refuses_the_switch_still_plans(cfg, monkeypatch):
    ok = 'data: {"choices":[{"delta":{"content":"click 1 2\\n"}}]}\n\ndata: [DONE]\n\n'

    def handler(r):
        if "chat_template_kwargs" in json.loads(r.content):
            return httpx.Response(400, json={"error": {"message": "unknown field chat_template_kwargs"}})
        return httpx.Response(200, text=ok, headers={"content-type": "text/event-stream"})

    cfg.thinking = "on"
    seen = serve(monkeypatch, handler)

    async def run():
        return [t async for t in get_provider("openai-compatible:m", cfg).stream([Message("user", "hi")])]

    assert "".join(asyncio.run(run())) == "click 1 2\n" and len(seen) == 2


def test_the_safety_check_never_thinks(cfg):
    cfg.thinking, cfg.reasoning_effort = "on", "high"
    p = get_decider("structured:openai-compatible:m", cfg).provider.payload([Message("user", "q")], [], 800)
    assert p["chat_template_kwargs"]["thinking"] is False and p["reasoning_effort"] == "none"
    assert cfg.thinking == "on"  # the planner's own setting is untouched


# ---- DeepSeek on the user's own server


def test_deepseek_switches_thinking_off_the_way_each_host_reads_it():
    own = DeepSeekProvider("deepseek-v4.1-flash", "k", PLAN).payload([], [], 10)
    official = DeepSeekProvider("deepseek-flash", "k", "https://api.deepseek.com").payload([], [], 10)
    assert own["chat_template_kwargs"] == {"thinking": False}
    assert "chat_template_kwargs" not in official and official["thinking"] == {"type": "disabled"}


@pytest.mark.parametrize(
    "model, space",
    [
        ("deepseek-v4.1-flash", NORM1000),
        ("org/DeepSeek-V4.1-Flash", NORM1000),
        ("deepseek-flash", NORM1000),
        ("deepseek-v4-pro", PIXELS),
        ("glm53-flash", PIXELS),
    ],
)
def test_flash_models_point_on_the_grid(model, space):
    assert model_space(model) == space


def test_deepseek_points_in_pixels_when_it_thinks(cfg):
    spec = "openai-compatible:deepseek-v4.1-flash"
    assert get_provider(spec, cfg).coordinate_space == NORM1000
    cfg.thinking = "on"
    assert get_provider(spec, cfg).coordinate_space == PIXELS
    cfg.thinking, cfg.reasoning_effort = "", "low"
    assert get_provider(spec, cfg).coordinate_space == PIXELS
    cfg.thinking = "off"
    assert get_provider(spec, cfg).coordinate_space == NORM1000
    assert model_space("qwen3-vl:8b", thinking=True) == NORM1000  # only measured for DeepSeek


# ---- connections


def test_talking_opens_both_connections_once(cfg, monkeypatch):
    seen = serve(monkeypatch, lambda r: httpx.Response(200, json={"data": []}))

    async def run():
        s = Session(cfg)
        for _ in range(3):
            s.warm_servers()
        await s.warming_servers
        s.warm_servers()  # again at once: still open
        assert s.warming_servers.done()
        await s.close()

    asyncio.run(run())
    assert sorted(str(r.url) for r in seen) == [PLAN + "/models", VOICE + "/models"]
    assert {r.headers["authorization"] for r in seen} == {"Bearer plan-key-123456", "Bearer voice-key-123456"}


def test_a_dead_server_does_not_break_talking(cfg, monkeypatch):
    def down(r):
        raise httpx.ConnectError("refused")

    serve(monkeypatch, down)

    async def run():
        s = Session(cfg)
        s.warm_servers()
        await s.warming_servers
        await s.close()

    asyncio.run(run())


# ---- overlapping stops


def test_two_overlapping_stops_stay_stopping_until_both_end(cfg):
    async def run():
        s = Session(cfg)
        gate = asyncio.Event()

        async def slow():
            try:
                await asyncio.sleep(60)
            except asyncio.CancelledError:
                await gate.wait()
                raise

        s.job = asyncio.create_task(slow())
        await asyncio.sleep(0)
        first = asyncio.create_task(s.stop(False))
        await asyncio.sleep(0)
        s.job = None  # the second stop has nothing to wait for and ends first
        await s.stop(False)
        assert s.stopping  # the first still holds the session
        gate.set()
        await first
        assert not s.stopping
        await s.close()

    asyncio.run(run())


# ---- as `freefall serve` starts it


def test_a_speech_server_without_a_key_stays_on_when_the_brain_starts(cfg, monkeypatch):
    from freefall.cli import serve_notes

    monkeypatch.delenv("REMOTE_STT_API_KEY")
    cfg.decider = "structured:openai-compatible:m"
    assert serve_notes(cfg) == []
    assert (cfg.stt, cfg.decider) == ("remote-stt:asr", "structured:openai-compatible:m")


# ---- the check of a written `done`


def test_only_actions_that_ran_count_as_done():
    import test_brain

    b, *_ = test_brain.make("done\n")
    b.confirmed = [
        "click 1 1 (ok)",
        "click 9 9 (ok, simulated, would ask user)",
        "click 2 2 (denied: it deletes)",
        "press return (error: stale_target)",
        "click 3 3 (skipped: interrupted)",
        "click 4 4 (refused: background mode)",
        "click 5 5 (sent, no acknowledgement: it may have run)",
    ]
    assert b._ran().endswith("oldest first: click 1 1 (ok); click 9 9 (ok, simulated, would ask user)")
    b.confirmed = ["click 2 2 (denied: it deletes)"]
    assert b._ran() == ""
