"""Unit tests for the agent voice worker and the relay_voice bridge (no network, no models but Smart Turn's ONNX).

    ~/relay-builds/agent-voice/worker-venv/bin/python -m unittest discover -s tools/relay-agent-voice/tests -v
"""

import asyncio
import json
import os
import stat
import sys
import tempfile
import threading
import types
import unittest
import urllib.request
import wave
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "worker"))
sys.path.insert(0, str(HERE.parent / "hermes"))

import numpy as np  # noqa: E402

import providers  # noqa: E402
import relay_voice_worker as worker  # noqa: E402

SMART_TURN = Path(os.path.expanduser("~/relay-builds/agent-voice/models/smart-turn-v3/smart-turn-v3.2-cpu.onnx"))
SAMPLES = Path(os.path.expanduser("~/relay-builds/agent-voice/samples/input"))


class BackchannelTests(unittest.TestCase):
    def test_listener_words_are_backchannels(self):
        for text in ["Угу.", "ага", "Да-да.", "ну да", "Mhm.", "ок", "Ага, ага"]:
            self.assertTrue(worker.is_backchannel(text), text)

    def test_requests_are_not(self):
        for text in ["Подожди, стоп.", "Да, открой букинг", "нет", "Стоп", "", "Угу, а что с погодой?"]:
            self.assertFalse(worker.is_backchannel(text), text)


class ProviderTests(unittest.TestCase):
    def test_resolve_merges_defaults(self):
        c = providers.resolve("llm", {"provider": "cerebras", "temperature": 0.3})
        self.assertEqual(c["model"], "qwen-3.8-27b")
        self.assertEqual(c["temperature"], 0.3)
        self.assertEqual(providers.resolve("stt", {"provider": "mistral"})["model"], "voxtral-mini-transcribe-realtime-2602")
        self.assertEqual(providers.resolve("tts", {})["provider"], "local")

    def test_keys_must_be_private(self):
        with tempfile.TemporaryDirectory() as d:
            old = providers.SECRETS
            providers.SECRETS = Path(d)
            try:
                with self.assertRaises(providers.MissingKey):
                    providers.provider_key("cerebras")
                key = Path(d) / "cerebras.key"
                key.write_text("k-123\n")
                os.chmod(key, 0o644)
                with self.assertRaises(providers.MissingKey):
                    providers.provider_key("cerebras")
                os.chmod(key, stat.S_IRUSR | stat.S_IWUSR)
                self.assertEqual(providers.provider_key("cerebras"), "k-123")
            finally:
                providers.SECRETS = old

    def test_unknown_provider_is_refused(self):
        with self.assertRaises(ValueError):
            providers.make_llm({"provider": "openai"})


@unittest.skipUnless(SMART_TURN.exists(), "Smart Turn model not downloaded")
class SmartTurnTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        from smart_turn import SmartTurn
        cls.d = SmartTurn(SMART_TURN)

    def wav16k(self, name):
        with wave.open(str(SAMPLES / f"{name}.wav")) as w:
            sr = w.getframerate()
            a = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0
            if w.getnchannels() > 1:
                a = a.reshape(-1, w.getnchannels()).mean(1)
        if sr != 16000:
            a = np.interp(np.arange(int(len(a) * 16000 / sr)) * sr / 16000, np.arange(len(a)), a).astype(np.float32)
        return a

    def test_complete_turns_score_high(self):
        for name in ["turn_complete_q", "turn_complete_u3", "u2"]:
            self.assertGreater(self.d.probability(self.wav16k(name)), 0.5, name)

    def test_stream_predicts_on_pushed_audio(self):
        from livekit import rtc
        from livekit.agents.voice.turn import _StreamingTurnDetector, _StreamingTurnDetectorStream
        self.assertIsInstance(self.d, _StreamingTurnDetector)
        s = self.d.stream()
        self.assertIsInstance(s, _StreamingTurnDetectorStream)
        audio = (self.wav16k("u3") * 32767).astype(np.int16)

        async def run():
            s.on_start_of_user_speech(0.0, new_turn=True)
            for i in range(0, len(audio) - 160, 160):
                s.push_audio(rtc.AudioFrame(audio[i:i + 160].tobytes(), 16000, 1, 160))
            return await s.predict()

        ev = asyncio.run(run())
        self.assertGreater(ev.end_of_turn_probability, 0.5)
        self.assertLess(ev.inference_duration, 0.5)

    def test_backchannel_only_in_long_unfinished_turns(self):
        from smart_turn import SmartTurn
        calls = []
        d = SmartTurn(SMART_TURN, on_backchannel=calls.append, backchannel_after_s=4.0, backchannel_gap_s=7.0)
        s = d.stream()
        import time
        s.on_start_of_user_speech(time.time() - 1.0, new_turn=True)
        s._maybe_backchannel(0.2)
        self.assertEqual(calls, [], "a short turn gets no backchannel")
        s._turn_started_at = time.time() - 5.0
        s._maybe_backchannel(0.9)
        self.assertEqual(calls, [], "a finished turn gets an answer, not a backchannel")
        s._maybe_backchannel(0.2)
        self.assertEqual(len(calls), 1)
        s._maybe_backchannel(0.2)
        self.assertEqual(len(calls), 1, "at most one per gap")
        s.on_start_of_agent_speech(time.time())
        s._last_backchannel = 0
        s._maybe_backchannel(0.2)
        self.assertEqual(len(calls), 1, "never while the agent speaks")


class FakeCtx:
    def __init__(self, inject_ok=True):
        self.injected = []
        self.inject_ok = inject_ok
        self._manager = types.SimpleNamespace(has_gateway_message_injector=True, home_path=None)
        self.hooks = {}

    def register_hook(self, name, fn, **_):
        self.hooks[name] = fn

    def on_unload(self, fn):
        self.unload = fn

    def inject_message(self, content, origin=None):
        self.injected.append((content, origin))
        return self.inject_ok


class BridgeTests(unittest.TestCase):
    def setUp(self):
        import relay_voice
        self.mod = relay_voice
        self.tmp = tempfile.TemporaryDirectory()
        self.key = Path(self.tmp.name) / "bridge.key"
        self.key.write_text("secret-key")
        os.chmod(self.key, 0o600)
        self.port = 18962 + os.getpid() % 500
        self.ctx = FakeCtx()
        self.bridge = relay_voice.VoiceBridge(self.ctx, None)
        self.bridge.settings = lambda: {"port": self.port, "key_file": str(self.key), "timeout_s": 20}
        self.bridge.lookup_username = lambda user: "voice-ios"
        self.dm_ok = True
        self.bridge.dm_of = lambda user, channel: self.dm_ok  # never reaches a server
        self.bridge.start()
        import socket
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", self.port), timeout=0.2).close()
                break
            except OSError:
                threading.Event().wait(0.05)

    def tearDown(self):
        self.bridge.unload()
        self.tmp.cleanup()

    def post(self, path, body, key="secret-key"):
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", data=json.dumps(body).encode(),
                                     headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
        return urllib.request.urlopen(req, timeout=20)

    def test_wrong_key_is_refused(self):
        with self.assertRaises(urllib.error.HTTPError) as e:
            self.post("/v1/ask", {}, key="nope")
        self.assertEqual(e.exception.code, 401)

    def test_ask_runs_a_turn_in_the_dm_and_streams_hooks(self):
        user, channel = "a" * 26, "b" * 26
        out = []

        def ask():
            r = self.post("/v1/ask", {"user_id": user, "channel_id": channel, "text": "Открой booking.com",
                                      "voice_context": "Человек: привет", "language": "ru"})
            for line in r:
                out.append(json.loads(line))

        t = threading.Thread(target=ask)
        t.start()
        for _ in range(100):
            if self.ctx.injected:
                break
            threading.Event().wait(0.02)
        content, origin = self.ctx.injected[0]
        self.assertEqual(origin, {"platform": "mattermost", "chat_id": channel, "chat_type": "dm", "user_id": user,
                                  "user_name": "voice-ios"})
        rid = self.mod.TAG.search(content).group(1)
        note = self.bridge.pre_llm_call(session_id="s1", user_message=content)
        self.assertIn("голосом", note["context"])
        self.assertIn("Человек: привет", note["context"])
        self.bridge.pre_tool_call(tool_name="client_browser_open", args={"url": "https://www.booking.com/"}, session_id="s1")
        self.bridge.on_stream_delta(delta="Открыла", kind="text", session_id="s1")
        self.bridge.on_stream_delta(delta="secret thoughts", kind="reasoning", session_id="s1")
        self.bridge.post_llm_call(session_id="s1", assistant_response="Открыла букинг.")
        self.bridge.on_stream_delta(delta="late", kind="text", session_id="s1")
        t.join(10)
        kinds = [e["type"] for e in out]
        self.assertEqual(kinds, ["accepted", "started", "progress", "delta", "final"], out)
        self.assertEqual(out[0]["request_id"], rid)
        self.assertEqual(out[2]["text"], "открываю booking.com")
        self.assertEqual(out[-1]["text"], "Открыла букинг.")

    def test_refused_injection_is_unauthorized(self):
        self.ctx.inject_ok = False
        with self.assertRaises(urllib.error.HTTPError) as e:
            self.post("/v1/ask", {"user_id": "a" * 26, "channel_id": "b" * 26, "text": "x"})
        self.assertEqual(e.exception.code, 403)
        self.assertEqual(json.loads(e.exception.read())["code"], "unauthorized")

    def test_not_the_persons_dm_is_refused(self):
        self.dm_ok = False
        with self.assertRaises(urllib.error.HTTPError) as e:
            self.post("/v1/ask", {"user_id": "a" * 26, "channel_id": "b" * 26, "text": "x"})
        self.assertEqual(e.exception.code, 403)
        self.assertEqual(self.ctx.injected, [])

    def test_a_readable_key_file_refuses_everything(self):
        os.chmod(self.key, 0o644)
        with self.assertRaises(urllib.error.HTTPError) as e:
            self.post("/v1/ask", {}, key="secret-key")
        self.assertEqual(e.exception.code, 401)

    def test_cancelled_requests_are_blocked(self):
        out = []

        def ask():
            r = self.post("/v1/ask", {"user_id": "a" * 26, "channel_id": "b" * 26, "text": "Забронируй отель"})
            for line in r:
                out.append(json.loads(line))

        t = threading.Thread(target=ask)
        t.start()
        for _ in range(100):
            if out:
                break
            threading.Event().wait(0.02)
        rid = out[0]["request_id"]
        content = self.ctx.injected[0][0]
        self.post("/v1/cancel", {"request_id": rid}).read()
        t.join(10)
        self.assertEqual(out[-1]["code"], "cancelled")
        # the turn starts after the cancel: blocked before any model call
        self.assertEqual(self.bridge.pre_llm_call(session_id="s7", user_message=content)["action"], "block")
        # and its tools are blocked too
        self.assertEqual(self.bridge.pre_tool_call(tool_name="client_browser_click", args={}, session_id="s7")["action"], "block")
        self.bridge.on_session_end(session_id="s7", completed=True)
        self.assertIsNone(self.bridge.pre_tool_call(tool_name="client_browser_click", args={}, session_id="s7"))

    def test_bad_url_never_breaks_a_tool(self):
        self.bridge.by_session["s5"] = self.mod.Request("r", "c", "ru")
        self.assertIsNone(self.bridge.pre_tool_call(tool_name="client_browser_open", args={"url": "http://[::1/x"}, session_id="s5"))

    def test_other_sessions_are_ignored(self):
        self.assertIsNone(self.bridge.pre_llm_call(session_id="s9", user_message="обычное сообщение"))
        self.assertIsNone(self.bridge.pre_tool_call(tool_name="client_browser_open", args={}, session_id="s9"))


class TalkerPolicyTests(unittest.TestCase):
    """VOIC-004 / VOIC-006: the spoken cap, the announced-action guard and the caller's language."""

    def test_two_sentences_at_most(self):
        self.assertEqual(worker.first_sentences("Привет! Как дела? Хорошо.", 2), "Привет! Как дела? ")
        self.assertEqual(worker.sentence_count("Привет! Как дела? Хорошо."), 3)
        self.assertEqual(worker.sentence_count("Два плюс два — четыре."), 1)

    def test_announced_action_is_detected(self):
        for said in ("Секунду, открываю чат с Аней.", "Сейчас посмотрю.", "Включаю тёмную тему.", "Checking now."):
            self.assertTrue(worker.ANNOUNCE.search(said), said)
        for said in ("Тёплая куртка и шапка.", "Пятьдесят один.", "Привет! Слушаю."):
            self.assertFalse(worker.ANNOUNCE.search(said), said)

    def test_language_of_a_sentence(self):
        self.assertEqual(worker.detect_language("Can you hear me? What is 2 plus 2?"), "en")
        self.assertEqual(worker.detect_language("Как одеться в минус десять?"), "ru")
        self.assertIsNone(worker.detect_language("ок"))


if __name__ == "__main__":
    unittest.main()
