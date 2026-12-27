#!/usr/bin/env python3
"""Scripted caller for the agent voice worker: rings the voice bot like Relay does, speaks Russian test utterances
into the call and measures, from the caller's side of the network:

- reply latency: end of the caller's utterance → first audible frame of the agent's reply (as received, i.e.
  after LiveKit, the jitter buffer and decoding — what a phone would play);
- barge-in: the caller starts talking over a long answer → the agent's audio goes silent (stop time);
- backchannel: a short «угу» over the agent's speech → whether the agent keeps talking (resumes) or yields.

Utterances are synthesised with the open Qwen3-TTS stand-in on Mojo (cached as WAV in --cache). The caller is an
mmdev user (password from ~/.relay-secrets/voice/mmdev-users.json, never printed). Output: JSON lines + a summary.

    worker-venv/bin/python voice_peer.py --user voice-peer --bot agent-browser --scenario latency
    ... --scenario bargein | backchannel | all  [--rounds 3] [--out results.jsonl]
"""

from __future__ import annotations

import argparse
import asyncio
import json
import math
import os
import statistics
import sys
import time
import urllib.request
import wave
from pathlib import Path

import aiohttp
import numpy as np
from livekit import rtc

SERVER = os.environ.get("RELAY_DEV_SERVER", "http://127.0.0.1:8065")
PLUGIN = "/plugins/org.relaychat.calls"
TTS_URL = os.environ.get("RELAY_VOICE_PEER_TTS", "http://10.77.254.2:8960/v1/audio/speech")
SR = 48000
FRAME = 480  # 10 ms
LEVEL_DB = -42.0  # audible agent speech threshold

UTTERANCES = {
    "hello": "Привет! Ты меня хорошо слышишь?",
    "weather": "Скажи, пожалуйста, как лучше одеться, если на улице минус десять?",
    "plans": "Я думаю съездить в Казань на выходные. Как тебе идея?",
    "long": "Расскажи мне, пожалуйста, подробно и не торопясь, чем интересен Санкт-Петербург, что там посмотреть за три дня.",
    "stop": "Подожди, подожди, стоп.",
    "uhhuh": "Угу.",
    "thanks": "Спасибо, понятно.",
    "bye": "Всё, спасибо, пока!",
    "task": "Открой, пожалуйста, в браузере сайт википедии про Казань и скажи, сколько там жителей.",
    "en_hello": "Hi! Can you hear me? What is two plus two?",
    "en_advice": "What should I wear when it is ten degrees below zero?",
}

T0 = time.monotonic()
OUT: Path | None = None


def emit(event, **fields):
    rec = {"t": round(time.monotonic() - T0, 3), "event": event, **fields}
    line = json.dumps(rec, ensure_ascii=False, default=str)
    print(line, flush=True)
    if OUT:
        with OUT.open("a") as f:
            f.write(line + "\n")


def password(user: str) -> str:
    data = json.loads(Path(os.path.expanduser("~/.relay-secrets/voice/mmdev-users.json")).read_text())
    return data[user]["password"]


def synth(key: str, text: str, cache: Path) -> np.ndarray:
    """int16 mono 48 kHz samples of the utterance (Qwen3-TTS stand-in, 24 kHz, cached)."""
    cache.mkdir(parents=True, exist_ok=True)
    path = cache / f"{key}.wav"
    if not path.exists():
        req = urllib.request.Request(TTS_URL, data=json.dumps({"model": "qwen3-tts", "input": text, "response_format": "pcm",
                                                               "stream": True, "language": "en" if key.startswith("en_") else "ru"}).encode(),
                                     headers={"Content-Type": "application/json"})
        pcm = urllib.request.urlopen(req, timeout=60).read()
        with wave.open(str(path), "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(24000)
            w.writeframes(pcm)
    with wave.open(str(path)) as w:
        sr = w.getframerate()
        a = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32)
    # trim leading/trailing silence so "end of utterance" is the end of speech
    env = np.abs(a) > 300
    if env.any():
        idx = np.nonzero(env)[0]
        a = a[max(0, idx[0] - int(0.02 * sr)): idx[-1] + int(0.03 * sr)]
    n = int(len(a) * SR / sr)
    out = np.interp(np.arange(n) * sr / SR, np.arange(len(a)), a)
    return out.astype(np.int16)


class Caller:
    def __init__(self, args):
        self.args = args
        self.session: aiohttp.ClientSession | None = None
        self.token = None
        self.me = None
        self.call_id = None
        self.room = rtc.Room()
        self.source = rtc.AudioSource(SR, 1, queue_size_ms=40)
        self.queue: list[np.ndarray] = []
        self.speaking_until: float | None = None
        self.spoke_end: float | None = None
        self.spoke_start: float | None = None
        # agent audio envelope: (monotonic time of frame arrival, dBFS)
        self.levels: list[tuple[float, float]] = []
        self.agent_joined = asyncio.Event()

    async def req(self, method, path, body=None):
        headers = {"Content-Type": "application/json", "X-Requested-With": "XMLHttpRequest"}
        if self.token:
            headers["Authorization"] = "Bearer " + self.token
        async with self.session.request(method, SERVER + path, json=body, headers=headers) as r:
            raw = await r.read()
            data = json.loads(raw) if raw else None
            if r.status >= 300:
                raise RuntimeError(f"{method} {path}: {r.status} {data}")
            return data, r.headers

    async def login(self):
        self.session = aiohttp.ClientSession()
        me, headers = await self.req("POST", "/api/v4/users/login", {"login_id": self.args.user, "password": password(self.args.user)})
        self.token, self.me = headers["Token"], me
        users, _ = await self.req("POST", "/api/v4/users/usernames", [self.args.bot])
        self.bot_id = users[0]["id"]
        channel, _ = await self.req("POST", "/api/v4/channels/direct", [me["id"], self.bot_id])
        self.channel_id = channel["id"]
        emit("login", user=self.args.user, bot=self.args.bot)

    async def cleanup(self):
        """Hang up calls left in this DM by an earlier run (a killed run leaves its call until LiveKit notices)."""
        active, _ = await self.req("GET", f"{PLUGIN}/calls/active")
        for call in active.get("calls", []):
            if call.get("channel_id") == self.channel_id:
                await self.req("POST", f"{PLUGIN}/calls/{call['id']}/hangup", {"device_id": "peer"})
                emit("cleanup", call_id=call["id"])
                await asyncio.sleep(2)

    async def ring(self):
        await self.cleanup()
        t = time.monotonic()
        body, _ = await self.req("POST", f"{PLUGIN}/channels/{self.channel_id}/ring", {"device_id": "peer"})
        self.call_id = body["call"]["id"]
        emit("ring", call_id=self.call_id, state=body["call"]["state"])

        @self.room.on("participant_connected")
        def _p(p):
            if p.identity.startswith(self.bot_id + ":"):
                emit("agent_joined", identity=p.identity, after_ring_s=round(time.monotonic() - t, 3))
                self.agent_joined.set()

        @self.room.on("track_subscribed")
        def _t(track, pub, p):
            if track.kind == rtc.TrackKind.KIND_AUDIO and p.identity.startswith(self.bot_id + ":"):
                emit("agent_track")
                asyncio.ensure_future(self.listen(track))

        await self.room.connect(body["url"], body["token"])

        async def publish():
            # Relay publishes its microphone only after the answer; --mic-delay mimics a client that is late or has none
            await asyncio.sleep(self.args.mic_delay)
            track = rtc.LocalAudioTrack.create_audio_track("microphone", self.source)
            await self.room.local_participant.publish_track(track, rtc.TrackPublishOptions(source=rtc.TrackSource.SOURCE_MICROPHONE))
            emit("mic_published")
            asyncio.ensure_future(self.pump())

        if self.args.mic_delay < 0:
            emit("mic_never")
        elif self.args.mic_delay == 0:
            await publish()
        else:
            asyncio.ensure_future(publish())
        await asyncio.wait_for(self.agent_joined.wait(), 30)

    async def pump(self):
        """Feed the microphone continuously in real time: queued speech, else silence (as a phone does)."""
        silence = np.zeros(FRAME, dtype=np.int16)
        buf = np.zeros(0, dtype=np.int16)
        while True:
            if len(buf) < FRAME and self.queue:
                buf = np.concatenate([buf, self.queue.pop(0)])
                if self.spoke_start is None:
                    self.spoke_start = time.monotonic()
            if 0 < len(buf) < FRAME and not self.queue:
                buf = np.concatenate([buf, np.zeros(FRAME - len(buf), dtype=np.int16)])
            if len(buf) >= FRAME:
                chunk, buf = buf[:FRAME], buf[FRAME:]
                if len(buf) == 0 and not self.queue:
                    # the last speech frame enters the encoder after the 40 ms queue
                    self.spoke_end = time.monotonic() + 0.04 + 0.01
            else:
                chunk = silence
            await self.source.capture_frame(rtc.AudioFrame(chunk.tobytes(), SR, 1, FRAME))

    async def listen(self, track):
        async for ev in rtc.AudioStream(track, sample_rate=SR, num_channels=1):
            a = np.frombuffer(ev.frame.data, dtype=np.int16).astype(np.float32)
            rms = math.sqrt(float(np.mean(a * a))) if len(a) else 0.0
            self.levels.append((time.monotonic(), 20 * math.log10(max(rms, 1e-9) / 32768.0)))

    async def say(self, samples: np.ndarray):
        self.spoke_start = None
        self.spoke_end = None
        self.queue.append(samples)
        while self.spoke_end is None:
            await asyncio.sleep(0.005)
        while time.monotonic() < self.spoke_end:
            await asyncio.sleep(0.005)
        return self.spoke_start, self.spoke_end

    def audible_after(self, t: float, min_run=3):
        """First time after t where the agent is audible for min_run consecutive 10 ms frames."""
        run = 0
        for ts, db in self.levels:
            if ts <= t:
                continue
            run = run + 1 if db > LEVEL_DB else 0
            if run >= min_run:
                return ts - (min_run - 1) * 0.01
        return None

    def silent_after(self, t: float, hold=0.25):
        """First time after t where the agent stays below the threshold for `hold` seconds."""
        start = None
        for ts, db in self.levels:
            if ts <= t:
                continue
            if db <= LEVEL_DB:
                start = start or ts
                if ts - start >= hold:
                    return start
            else:
                start = None
        return None

    def agent_talking(self, window: float, share: float) -> bool:
        now = time.monotonic()
        recent = [db for ts, db in self.levels if now - ts <= window]
        return len(recent) >= window * 80 and sum(db > LEVEL_DB for db in recent) >= share * len(recent)

    def agent_audible_now(self, window=0.05) -> bool:
        now = time.monotonic()
        return any(db > LEVEL_DB for ts, db in self.levels if now - ts <= window)

    async def wait_quiet(self, hold=1.2, timeout=40):
        """Wait until the agent has been silent for `hold` s (its turn is over)."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            recent = [db for ts, db in self.levels if time.monotonic() - ts <= hold]
            if recent and all(db <= LEVEL_DB for db in recent) and len(recent) > hold * 80:
                return True
            await asyncio.sleep(0.05)
        return False

    async def wait_audible(self, after: float, timeout=20):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            t = self.audible_after(after)
            if t:
                return t
            await asyncio.sleep(0.02)
        return None

    async def hangup(self):
        try:
            await self.req("POST", f"{PLUGIN}/calls/{self.call_id}/hangup", {"device_id": "peer"})
        except Exception:
            pass
        await self.room.disconnect()
        await self.session.close()


async def scenario_latency(c: Caller, clips, rounds):
    res = []
    keys = ["hello", "weather", "plans", "thanks"][:rounds] if rounds <= 4 else ["hello", "weather", "plans", "thanks"] * (rounds // 4)
    for k in keys:
        await c.wait_quiet()
        _, end = await c.say(clips[k])
        first = await c.wait_audible(end)
        lat = round(first - end, 3) if first else None
        emit("reply_latency", utterance=k, latency_s=lat)
        res.append(lat)
    return res


async def scenario_bargein(c: Caller, clips, rounds):
    stops = []
    for i in range(rounds):
        await c.wait_quiet()
        _, end = await c.say(clips["long"])
        first = await c.wait_audible(end)
        if not first:
            emit("bargein", round=i, error="no reply")
            continue
        await asyncio.sleep(max(0.0, first + 1.5 - time.monotonic()))  # well into the answer
        # barge in only in the middle of speech: the agent audible in >= 80 % of the last 0.4 s
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline and not c.agent_talking(0.4, 0.8):
            await asyncio.sleep(0.01)
        if not c.agent_talking(0.4, 0.8):
            emit("bargein", round=i, error="agent not talking")
            continue
        start_task = asyncio.ensure_future(c.say(clips["stop"]))
        while c.spoke_start is None:
            await asyncio.sleep(0.002)
        barge_at = c.spoke_start + 0.04  # first speech frame leaves the 40 ms queue
        await start_task
        quiet = c.silent_after(barge_at, hold=1.0)  # a stop, not a pause between phrases
        stop = round(quiet - barge_at, 3) if quiet else None
        emit("bargein", round=i, stop_s=stop)
        stops.append(stop)
        # the agent answers the «стоп»; let it finish
        await c.wait_audible(c.spoke_end, timeout=8)
    return stops


async def scenario_backchannel(c: Caller, clips, rounds):
    kept = []
    for i in range(rounds):
        await c.wait_quiet()
        _, end = await c.say(clips["long"])
        first = await c.wait_audible(end)
        if not first:
            continue
        await asyncio.sleep(max(0.0, first + 2.0 - time.monotonic()))
        _, uh_end = await c.say(clips["uhhuh"])
        # resumed = the agent is audible again within 2.5 s and keeps talking for > 1 s
        await asyncio.sleep(3.0)
        resumed_at = c.audible_after(uh_end + 0.3)
        talking = resumed_at is not None and c.silent_after(resumed_at, hold=0.6) is None or (
            resumed_at is not None and (c.silent_after(resumed_at, hold=0.6) or 0) - resumed_at > 1.0)
        emit("backchannel", round=i, resumed=bool(resumed_at), kept_talking=bool(talking),
             gap_s=round(resumed_at - uh_end, 3) if resumed_at else None)
        kept.append(bool(resumed_at))
        await c.wait_quiet(timeout=60)
    return kept


def worker_view(call_id: str) -> dict:
    """The worker's own timings for this call (its JSONL log): reply gap from VAD end of speech, and barge-in from
    the VAD's start of the caller's speech to the agent's audio pausing."""
    logs = sorted(Path(os.path.expanduser("~/relay-builds/agent-voice/calls")).glob(f"*-{call_id}.jsonl"))
    if not logs:
        return {}
    rows = [json.loads(l) for l in logs[-1].read_text().splitlines()]
    gaps = [r["vad_eos_to_speaking_s"] for r in rows if r["event"] == "reply_gap"]
    barge, agent_speaking, user_start = [], False, None
    for r in rows:
        if r["event"] == "agent_state":
            if agent_speaking and r["new"] != "speaking" and user_start is not None:
                barge.append(round(r["wall"] - user_start, 3))
                user_start = None
            agent_speaking = r["new"] == "speaking"
        elif r["event"] == "user_state" and r["new"] == "speaking":
            user_start = r["wall"] if agent_speaking else None
    eou = [r["end_of_utterance_delay"] for r in rows if r["event"] == "metrics" and r.get("type") == "eou_metrics" and r.get("end_of_utterance_delay")]
    ttft = [r["ttft"] for r in rows if r["event"] == "metrics" and r.get("type") == "llm_metrics" and r.get("ttft")]
    ttfb = [r["ttfb"] for r in rows if r["event"] == "metrics" and r.get("type") == "tts_metrics" and r.get("ttfb")]
    med = lambda xs: round(statistics.median(xs), 3) if xs else None
    return {"log": str(logs[-1]), "reply_gap_from_vad_eos_s": {"median": med(gaps), "all": gaps},
            "bargein_vad_start_to_pause_s": {"median": med(barge), "all": barge},
            "eou_delay_median_s": med(eou), "llm_ttft_median_s": med(ttft), "tts_ttfb_median_s": med(ttfb)}


async def main():
    global OUT
    ap = argparse.ArgumentParser()
    ap.add_argument("--user", default="voice-peer")
    ap.add_argument("--bot", default="agent-browser")
    ap.add_argument("--scenario", default="all", choices=["latency", "bargein", "backchannel", "task", "greeting", "english", "all"])
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--cache", default=os.path.expanduser("~/relay-builds/agent-voice/peer-clips"))
    ap.add_argument("--out")
    ap.add_argument("--mic-delay", type=float, default=0.0, help="publish the microphone S seconds late (<0: never)")
    args = ap.parse_args()
    OUT = Path(args.out) if args.out else None
    clips = {k: synth(k, v, Path(args.cache)) for k, v in UTTERANCES.items()}
    c = Caller(args)
    await c.login()
    await c.ring()
    greet = await c.wait_audible(time.monotonic() - 0.01, timeout=15)
    emit("greeting", audible=bool(greet))
    if args.scenario == "greeting":
        await c.hangup()
        return
    summary = {}
    try:
        if args.scenario in ("latency", "all"):
            lat = [x for x in await scenario_latency(c, clips, max(args.rounds, 4)) if x is not None]
            summary["reply_latency_s"] = {"n": len(lat), "median": round(statistics.median(lat), 3) if lat else None,
                                          "min": min(lat) if lat else None, "max": max(lat) if lat else None, "all": lat}
        if args.scenario in ("bargein", "all"):
            st = [x for x in await scenario_bargein(c, clips, args.rounds) if x is not None]
            summary["bargein_stop_s"] = {"n": len(st), "median": round(statistics.median(st), 3) if st else None,
                                         "min": min(st) if st else None, "max": max(st) if st else None, "all": st}
        if args.scenario in ("backchannel", "all"):
            kept = await scenario_backchannel(c, clips, max(1, args.rounds - 1))
            summary["backchannel_resumed"] = f"{sum(kept)}/{len(kept)}"
        if args.scenario == "english":
            for k in ("en_hello", "en_advice"):
                await c.wait_quiet()
                _, end = await c.say(clips[k])
                first = await c.wait_audible(end)
                emit("reply_latency", utterance=k, latency_s=round(first - end, 3) if first else None)
        if args.scenario == "task":
            await c.wait_quiet()
            _, end = await c.say(clips["task"])
            first = await c.wait_audible(end)
            summary["task_first_words_s"] = round(first - end, 3) if first else None
            await asyncio.sleep(60)
        await c.wait_quiet(timeout=30)
        _, end = await c.say(clips["bye"])
        await c.wait_audible(end, timeout=10)
        await asyncio.sleep(4)
    finally:
        await c.hangup()
        await asyncio.sleep(3)
        summary["worker"] = worker_view(c.call_id)
        emit("summary", **summary)


if __name__ == "__main__":
    asyncio.run(main())
