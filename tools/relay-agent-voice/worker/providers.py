"""Provider switch for every model in the voice path (docs/relay-agent-voice.md, "Providers").

Open weights only. Production (Stack M2, managed): Mistral Voxtral Realtime (STT), Cerebras Qwen3.8-27B (talker),
DeepInfra Qwen3-TTS (TTS). Development: the same or equivalent open models on Mojo (``standin/voice_standin.py``):
Qwen3-ASR 0.6B, Qwen3.5-4B, Qwen3-TTS 0.6B. Silero VAD and Smart Turn v3 always run in this process.

Switching is config only (``~/.config/relay-agent-voice/worker.json``); keys live in
``~/.relay-secrets/voice/<provider>.key`` (mode 600) and are never logged.
"""

from __future__ import annotations

import asyncio
import io
import logging
import os
import stat
import wave
from pathlib import Path

import aiohttp
import numpy as np
from livekit.agents import APIConnectionError, APIConnectOptions, stt, utils
from livekit.agents.types import NOT_GIVEN, NotGivenOr

logger = logging.getLogger("relay-voice.providers")

SECRETS = Path(os.path.expanduser("~/.relay-secrets/voice"))

# The managed providers' defaults (tech-research.md 0.10.2). Override per key in worker.json.
DEFAULTS = {
    "stt": {
        "local": {"base_url": "http://10.77.254.2:8960/v1", "model": "qwen3-asr-0.6b"},
        "local-stream": {"base_url": "http://10.77.254.2:8960/v1", "model": "voxtral-mini-4b-realtime-2602", "delay_ms": 240},
        "mistral": {"model": "voxtral-mini-transcribe-realtime-2602"},
    },
    "llm": {
        "local": {"base_url": "http://10.77.254.2:8960/v1", "model": "mlx-community/Qwen3.5-4B-MLX-8bit"},
        "cerebras": {"model": "qwen-3.8-27b"},
        "deepinfra": {"base_url": "https://api.deepinfra.com/v1/openai", "model": "Qwen/Qwen4-35B-A3B"},
    },
    "tts": {
        "local": {"base_url": "http://10.77.254.2:8960/v1", "model": "qwen3-tts", "voice": "clone"},
        "deepinfra": {"base_url": "https://api.deepinfra.com/v1/openai", "model": "Qwen/Qwen3-TTS", "voice": "default"},
    },
}


class MissingKey(RuntimeError):
    pass


def provider_key(name: str) -> str:
    """The API key of a managed provider, from ~/.relay-secrets/voice/<name>.key (must be mode 600)."""
    path = SECRETS / f"{name}.key"
    if not path.exists():
        raise MissingKey(f"no key for {name}: create {path} (mode 600) once the account exists")
    mode = stat.S_IMODE(path.stat().st_mode)
    if mode & 0o077:
        raise MissingKey(f"{path} must be mode 600 (is {oct(mode)})")
    return path.read_text().strip()


def resolve(kind: str, cfg: dict) -> dict:
    provider = cfg.get("provider", "local")
    merged = dict(DEFAULTS[kind].get(provider, {}))
    merged.update({k: v for k, v in cfg.items() if k != "provider"})
    merged["provider"] = provider
    return merged


class LocalSTT(stt.STT):
    """One utterance → text over the stand-in's ``/v1/audio/transcriptions`` (raw 16-bit PCM body).

    Not streaming: LiveKit segments speech with the VAD (``StreamAdapter``), as it does for every batch STT.
    """

    def __init__(self, *, base_url: str, language: str = "ru", model: str = "qwen3-asr-0.6b") -> None:
        super().__init__(capabilities=stt.STTCapabilities(streaming=False, interim_results=False))
        self._url = base_url.rstrip("/") + "/audio/transcriptions"
        self._language = language
        self._model_name = model
        self._session: aiohttp.ClientSession | None = None

    @property
    def model(self) -> str:
        return self._model_name

    @property
    def provider(self) -> str:
        return "relay-standin"

    async def _recognize_impl(self, buffer: utils.AudioBuffer, *, language: NotGivenOr[str] = NOT_GIVEN,
                              conn_options: APIConnectOptions) -> stt.SpeechEvent:
        frame = utils.combine_frames(buffer)
        wav = io.BytesIO()
        with wave.open(wav, "wb") as w:
            w.setnchannels(frame.num_channels)
            w.setsampwidth(2)
            w.setframerate(frame.sample_rate)
            w.writeframes(bytes(frame.data))
        lang = language if isinstance(language, str) and language else self._language
        if self._session is None:
            self._session = aiohttp.ClientSession()
        try:
            async with self._session.post(self._url, data=wav.getvalue(),
                                          headers={"Content-Type": "audio/wav", "X-Language": lang},
                                          timeout=aiohttp.ClientTimeout(total=conn_options.timeout)) as r:
                if r.status != 200:
                    raise APIConnectionError(f"stand-in STT answered {r.status}")
                data = await r.json()
        except aiohttp.ClientError as e:
            raise APIConnectionError(f"stand-in STT unreachable: {e}") from e
        text = (data.get("text") or "").strip()
        return stt.SpeechEvent(type=stt.SpeechEventType.FINAL_TRANSCRIPT,
                               alternatives=[stt.SpeechData(language=lang, text=text)])

    async def aclose(self) -> None:
        if self._session is not None:
            await self._session.close()


class LocalStreamingSTT(stt.STT):
    """Streaming transcription over the stand-in's ``/v1/stt/stream`` (Voxtral Mini 4B Realtime 2602 in MLX, the
    open model Mistral serves): audio goes in 100 ms chunks while the person talks, partial text comes back as
    interim transcripts, and the session's flush (end of turn) closes the segment into its final transcript."""

    def __init__(self, *, base_url: str, language: str = "ru", delay_ms: int | None = None) -> None:
        super().__init__(capabilities=stt.STTCapabilities(streaming=True, interim_results=True, manual_flush=True))
        self._base = base_url.rstrip("/") + "/stt/stream"
        self._language = language
        self._delay_ms = delay_ms
        self._session: aiohttp.ClientSession | None = None

    @property
    def model(self) -> str:
        return "voxtral-mini-4b-realtime-2602 (mlx)"

    @property
    def provider(self) -> str:
        return "relay-standin"

    def http(self) -> aiohttp.ClientSession:
        if self._session is None or self._session.closed:
            self._session = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=10))
        return self._session

    async def _recognize_impl(self, buffer, *, language=NOT_GIVEN, conn_options) -> stt.SpeechEvent:
        raise NotImplementedError("streaming only")

    def stream(self, *, language: NotGivenOr[str] = NOT_GIVEN, conn_options: APIConnectOptions = None):
        from livekit.agents.types import DEFAULT_API_CONNECT_OPTIONS
        return LocalSpeechStream(self, conn_options=conn_options or DEFAULT_API_CONNECT_OPTIONS)

    async def aclose(self) -> None:
        if self._session is not None:
            await self._session.close()


class LocalSpeechStream(stt.RecognizeStream):
    CHUNK = 1600  # 100 ms at 16 kHz
    IDLE_RESET_S = 20.0  # a segment that heard nothing for this long starts over (bounds the model's cache)
    OPEN_RMS = 180.0  # ~ -45 dBFS: below it a chunk is silence

    def __init__(self, owner: LocalStreamingSTT, *, conn_options: APIConnectOptions) -> None:
        super().__init__(stt=owner, conn_options=conn_options, sample_rate=16000)
        self._owner = owner
        self._sid: str | None = None
        self._text = ""
        self._opened_at = 0.0

    async def _post(self, path: str, data: bytes | None = None, js: dict | None = None) -> dict:
        s = self._owner.http()
        kw = {"json": js} if js is not None else {"data": data or b"", "headers": {"Content-Type": "audio/pcm"}}
        async with s.post(self._owner._base + path, **kw) as r:
            if r.status != 200:
                raise APIConnectionError(f"stand-in stream answered {r.status}")
            return await r.json()

    def _emit(self, kind, text: str) -> None:
        self._event_ch.send_nowait(stt.SpeechEvent(type=kind, alternatives=[
            stt.SpeechData(language=self._owner._language, text=text)]))

    async def _close_segment(self, final: bool) -> None:
        if self._sid is None:
            return
        sid, self._sid = self._sid, None
        if final and self._text.strip():
            # The session's drain (~0.3 s) holds the last words (the model lags the audio by delay_ms); wait for it,
            # but never longer than 0.8 s: then the running text is the final and the drain finishes in the background.
            running, self._text = self._text.strip(), ""
            task = asyncio.ensure_future(self._post(f"/{sid}/close"))
            done, _ = await asyncio.wait([task], timeout=0.8)
            text = running
            if task in done and not task.exception():
                text = (task.result().get("text") or "").strip() or running
            self._emit(stt.SpeechEventType.FINAL_TRANSCRIPT, text)
            return
        try:
            out = await self._post(f"/{sid}/close")
            text = (out.get("text") or "").strip()
        except (aiohttp.ClientError, APIConnectionError, OSError):
            text = self._text.strip()
        self._text = ""
        if final and text:
            self._emit(stt.SpeechEventType.FINAL_TRANSCRIPT, text)

    async def _run(self) -> None:
        import time as _t
        buf = bytearray()
        preroll: list[bytes] = []
        try:
            async for item in self._input_ch:
                if isinstance(item, self._FlushSentinel):
                    if buf and self._sid is not None:
                        await self._feed(bytes(buf))
                    buf.clear()
                    await self._close_segment(final=True)
                    continue
                buf.extend(bytes(item.data))
                while len(buf) >= self.CHUNK * 2:
                    chunk, buf = bytes(buf[: self.CHUNK * 2]), buf[self.CHUNK * 2:]
                    if self._sid is None:
                        # Open a segment only when there is sound (with 0.5 s of lead-in), so silence (the agent
                        # talking, a pause) costs the model nothing: on one GPU with the talker and TTS it matters.
                        preroll.append(chunk)
                        del preroll[:-5]
                        a = np.frombuffer(chunk, dtype=np.int16).astype(np.float32)
                        if float(np.sqrt(np.mean(a * a))) < self.OPEN_RMS:
                            continue
                        self._sid = (await self._post("/open", js={"delay_ms": self._owner._delay_ms}))["id"]
                        self._opened_at = _t.time()
                        lead, preroll[:] = b"".join(preroll[:-1]), []
                        if lead:
                            await self._feed(lead)
                    await self._feed(chunk)
                    if not self._text and _t.time() - self._opened_at > self.IDLE_RESET_S:
                        await self._close_segment(final=False)
        finally:
            await self._close_segment(final=False)

    async def _feed(self, chunk: bytes) -> None:
        try:
            out = await self._post(f"/{self._sid}/feed", data=chunk)
        except (aiohttp.ClientError, OSError) as e:
            raise APIConnectionError(f"stand-in stream unreachable: {e}") from e
        if out.get("delta"):
            self._text = out.get("text") or (self._text + out["delta"])
            self._emit(stt.SpeechEventType.INTERIM_TRANSCRIPT, self._text.strip())


def make_stt(cfg: dict, vad, language: str):
    c = resolve("stt", cfg)
    if c["provider"] == "mistral":
        from livekit.plugins import mistralai
        return mistralai.STT(api_key=provider_key("mistral"), model=c["model"], language=language,
                             context_bias=c.get("context_bias", ["Relay", "TestFlight", "booking.com"]))
    if c["provider"] == "local-stream":
        return LocalStreamingSTT(base_url=c["base_url"], language=language, delay_ms=c.get("delay_ms"))
    if c["provider"] == "local":
        return stt.StreamAdapter(stt=LocalSTT(base_url=c["base_url"], language=language, model=c["model"]), vad=vad)
    raise ValueError(f"unknown STT provider {c['provider']}")


def make_llm(cfg: dict):
    c = resolve("llm", cfg)
    from livekit.plugins import openai
    temperature = c.get("temperature", 0.6)
    if c["provider"] == "cerebras":
        from livekit.plugins import cerebras
        return cerebras.LLM(model=c["model"], api_key=provider_key("cerebras"), temperature=temperature,
                            reasoning_effort=c.get("reasoning_effort", NOT_GIVEN), parallel_tool_calls=False)
    if c["provider"] == "deepinfra":
        return openai.LLM(model=c["model"], base_url=c["base_url"], api_key=provider_key("deepinfra"),
                          temperature=temperature, parallel_tool_calls=False)
    if c["provider"] == "local":
        return openai.LLM(model=c["model"], base_url=c["base_url"], api_key="local", temperature=temperature,
                          parallel_tool_calls=False)
    raise ValueError(f"unknown LLM provider {c['provider']}")


def make_tts(cfg: dict):
    """OpenAI-compatible speech endpoint for both the stand-in and DeepInfra (``/v1/openai/audio/speech``)."""
    c = resolve("tts", cfg)
    from livekit.plugins import openai
    key = "local" if c["provider"] == "local" else provider_key(c["provider"])
    if c["provider"] not in ("local", "deepinfra"):
        raise ValueError(f"unknown TTS provider {c['provider']}")
    return openai.TTS(model=c["model"], voice=c["voice"], base_url=c["base_url"], api_key=key,
                      response_format="pcm", sample_rate=24000)


def describe(cfg: dict) -> dict:
    return {kind: {k: v for k, v in resolve(kind, cfg.get(kind, {})).items() if k in ("provider", "model", "base_url")}
            for kind in ("stt", "llm", "tts")}
