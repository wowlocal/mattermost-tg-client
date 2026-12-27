"""Smart Turn v3.2 (pipecat-ai/smart-turn-v3, BSD-2, open weights) as a LiveKit Agents streaming turn detector.

The model judges from the prosody of the user's current turn (the last 8 s at 16 kHz, Whisper-tiny encoder)
whether the person has finished. LiveKit asks for a prediction as soon as a short silence starts
(``predict``) and waits for it at VAD end of speech; below ``threshold`` the session waits up to the maximum
endpointing delay instead of answering. Runs on the CPU in-process (~12 ms on the Mac mini).

It also drives the agent's own backchannels: at a pause inside a long turn that the model calls unfinished, it
calls ``on_backchannel`` (the worker plays a short pre-synthesised «угу»/«ага» there).
"""

from __future__ import annotations

import asyncio
import logging
import time
from pathlib import Path
from typing import Callable

import numpy as np
from livekit import rtc
from livekit.agents.voice.turn import TurnDetectionEvent

logger = logging.getLogger("relay-voice.smart-turn")

SAMPLE_RATE = 16000
WINDOW_S = 8


class SmartTurn:
    def __init__(self, model_path: str | Path, *, threshold: float = 0.5,
                 on_backchannel: Callable[[float], None] | None = None,
                 backchannel_after_s: float = 4.0, backchannel_gap_s: float = 7.0) -> None:
        import onnxruntime as ort
        from transformers import WhisperFeatureExtractor

        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 1
        opts.inter_op_num_threads = 1
        self._session = ort.InferenceSession(str(model_path), sess_options=opts, providers=["CPUExecutionProvider"])
        self._input = self._session.get_inputs()[0].name
        self._features = WhisperFeatureExtractor(chunk_length=WINDOW_S)
        self.threshold = threshold
        self.on_backchannel = on_backchannel
        self.backchannel_after_s = backchannel_after_s
        self.backchannel_gap_s = backchannel_gap_s
        self.last_probability: float | None = None
        # warm the session so the first real turn does not pay for graph init
        self.probability(np.zeros(SAMPLE_RATE, dtype=np.float32))

    @property
    def model(self) -> str:
        return "smart-turn-v3.2"

    @property
    def provider(self) -> str:
        return "pipecat-ai (local)"

    def probability(self, audio16k: np.ndarray) -> float:
        audio = audio16k[-WINDOW_S * SAMPLE_RATE:]
        if len(audio) < WINDOW_S * SAMPLE_RATE:
            audio = np.pad(audio, (WINDOW_S * SAMPLE_RATE - len(audio), 0))
        feats = self._features(audio, sampling_rate=SAMPLE_RATE, return_tensors="np", padding="max_length",
                               max_length=WINDOW_S * SAMPLE_RATE, truncation=True, do_normalize=True)
        out = self._session.run(None, {self._input: feats.input_features.astype(np.float32)})[0]
        return float(np.asarray(out).reshape(-1)[0])

    def stream(self, *, conn_options=None) -> "SmartTurnStream":
        return SmartTurnStream(self)


class SmartTurnStream:
    def __init__(self, detector: SmartTurn) -> None:
        self._d = detector
        self._chunks: list[np.ndarray] = []
        self._samples = 0
        self._resampler: rtc.AudioResampler | None = None
        self._rate: int | None = None
        self._fut: asyncio.Future | None = None
        self._turn_started_at: float | None = None
        self._last_speaking: float = 0.0
        self._agent_speaking = False
        self._last_backchannel = 0.0

    # --- protocol: properties
    @property
    def model(self) -> str:
        return self._d.model

    @property
    def provider(self) -> str:
        return self._d.provider

    @property
    def is_fallback(self) -> bool:
        return False

    @property
    def prediction_timeout(self) -> float:
        return 1.0

    async def unlikely_threshold(self, language) -> float | None:
        return self._d.threshold

    async def backchannel_threshold(self, language) -> float | None:
        return None

    async def supports_language(self, language) -> bool:
        return True  # 23 languages, Russian and English among them; the prosody model has no language input

    # --- audio
    def push_audio(self, frame: rtc.AudioFrame) -> None:
        if frame.sample_rate != SAMPLE_RATE:
            if self._resampler is None or self._rate != frame.sample_rate:
                self._resampler = rtc.AudioResampler(input_rate=frame.sample_rate, output_rate=SAMPLE_RATE,
                                                     num_channels=1)
                self._rate = frame.sample_rate
            frames = self._resampler.push(frame)
        else:
            frames = [frame]
        for f in frames:
            data = np.frombuffer(f.data, dtype=np.int16)
            if f.num_channels > 1:
                data = data.reshape(-1, f.num_channels).mean(axis=1)
            self._chunks.append(data.astype(np.float32) / 32768.0)
            self._samples += len(data)
        # keep a little more than the window
        limit = (WINDOW_S + 2) * SAMPLE_RATE
        while self._samples > limit and len(self._chunks) > 1:
            self._samples -= len(self._chunks.pop(0))

    def _audio(self) -> np.ndarray:
        if not self._chunks:
            return np.zeros(1, dtype=np.float32)
        return np.concatenate(self._chunks)

    # --- predictions
    def predict(self, chat_ctx=None) -> asyncio.Future:
        loop = asyncio.get_running_loop()
        audio = self._audio()
        requested = time.time()
        fut: asyncio.Future = loop.create_future()

        def run():
            t = time.perf_counter()
            p = self._d.probability(audio)
            return p, time.perf_counter() - t

        async def go():
            try:
                p, dt = await loop.run_in_executor(None, run)
            except Exception as e:  # noqa: BLE001
                if not fut.done():
                    fut.set_exception(e)
                return
            self._d.last_probability = p
            if fut.cancelled():
                return  # the person resumed talking: no prediction, and no backchannel over them
            if not fut.done():
                fut.set_result(TurnDetectionEvent(type="eot_prediction", end_of_turn_probability=p,
                                                  last_speaking_time=self._last_speaking or requested,
                                                  detection_delay=time.time() - requested, inference_duration=dt))
            self._maybe_backchannel(p)

        asyncio.ensure_future(go())
        self._fut = fut
        return fut

    def _maybe_backchannel(self, p: float) -> None:
        cb = self._d.on_backchannel
        if cb is None or p >= self._d.threshold or self._agent_speaking or self._turn_started_at is None:
            return
        now = time.time()
        if now - self._turn_started_at < self._d.backchannel_after_s or now - self._last_backchannel < self._d.backchannel_gap_s:
            return
        self._last_backchannel = now
        try:
            cb(p)
        except Exception:  # noqa: BLE001
            logger.exception("backchannel callback failed")

    def cancel_inference(self, *, timed_out: bool = False) -> None:
        if self._fut is not None and not self._fut.done():
            self._fut.cancel()
        self._fut = None

    def flush(self, reason: str | None = None) -> None:
        self._chunks.clear()
        self._samples = 0
        self._turn_started_at = None

    # --- lifecycle hooks
    def on_start_of_agent_speech(self, started_at: float) -> None:
        self._agent_speaking = True

    def on_end_of_agent_speech(self, ended_at: float) -> None:
        self._agent_speaking = False

    def on_end_of_user_speech(self, ended_at: float) -> None:
        self._last_speaking = ended_at

    def on_start_of_user_speech(self, started_at: float, *, new_turn: bool) -> None:
        if new_turn or self._turn_started_at is None:
            self._turn_started_at = started_at
            if new_turn:
                # the window holds this turn only (plus the lead-in already buffered)
                keep = int(0.5 * SAMPLE_RATE)
                audio = self._audio()[-keep:]
                self._chunks = [audio]
                self._samples = len(audio)

    def end_input(self) -> None:
        pass

    async def aclose(self) -> None:
        self.cancel_inference()
