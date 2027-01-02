"""The transcription endpoint: cleanup is opt-in per request, verbatim by default."""

import io
import wave

import pytest

pytest.importorskip("opencc")
pytest.importorskip("fastapi")
from fastapi.testclient import TestClient

import engine.server as srv
from engine.asr_budget import GenerationStats

RAW = "呃，我我把这份资资料寄出"
VERBATIM = "呃，我我把這份資資料寄出"
CLEANED = "我把這份資料寄出"


@pytest.fixture
def client(monkeypatch):
    async def fake_get():
        return object()

    def fake_transcribe(_asr, _path, _lang, max_new_tokens):
        return RAW, GenerationStats(requested_max_new_tokens=max_new_tokens)

    monkeypatch.setattr(srv.asr_model, "get", fake_get)
    monkeypatch.setattr(srv, "transcribe_with_budget", fake_transcribe)
    monkeypatch.setattr(srv, "qwen_manager", None)
    monkeypatch.setattr(srv, "emit_request_jsonl", lambda _payload: None)
    monkeypatch.setattr(srv, "DISFLUENCY_DEFAULT", "off")
    with TestClient(srv.app) as c:
        yield c


def post(client, **fields):
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(b"\0\0" * 1600)
    res = client.post(
        "/v1/audio/transcriptions", files={"file": ("a.wav", buf.getvalue())}, data=fields
    )
    assert res.status_code == 200, res.text
    return res.json()


def test_default_is_verbatim(client):
    body = post(client)
    assert body["text"] == VERBATIM
    assert body["disfluency"] == "off"


def test_request_opts_in_and_raw_text_is_kept(client):
    body = post(client, disfluency="rules")
    assert body["text"] == CLEANED
    assert body["raw_text"] == RAW


def test_request_can_opt_out_of_env_default(client, monkeypatch):
    monkeypatch.setattr(srv, "DISFLUENCY_DEFAULT", "rules")
    assert post(client)["text"] == CLEANED
    assert post(client, disfluency="off")["text"] == VERBATIM


def test_locale_none_stays_untouched(client):
    assert post(client, output_locale="none", disfluency="rules")["text"] == RAW
