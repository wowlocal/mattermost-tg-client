#!/usr/bin/env python3
"""Relay agent voice worker: answers calls to a voice bot and talks (docs/relay-agent-voice.md).

The worker is the bot's "phone". It listens on the bot's Mattermost WebSocket for ``org.relaychat.calls``
``incoming`` events, posts ``received`` (the caller hears ringing) and ``accept {device_id: "agent"}``, joins the
LiveKit room as ``<botId>:agent`` with the token the plugin returns, and runs a LiveKit Agents (OSS) cascade:

    Silero VAD + Smart Turn v3 (in process) → STT → talker LLM (tool ``ask_agent`` → Hermes) → TTS

with barge-in (the agent pauses within ~0.2 s of the person speaking, resumes after a cough or a «угу»),
preemptive generation on the transcript before the turn is confirmed, short pre-synthesised backchannels in long
turns, and the agent's real abilities (browser, Relay settings, navigation) through the Hermes bridge. After the
call it posts the transcript in the DM (``props.relay_voice_transcript``), next to the plugin's call record.

Providers are config only (providers.py). Run:  worker-venv/bin/python relay_voice_worker.py [--config PATH]
Logs: stderr; one JSONL per call (text and timings, never audio) in ~/relay-builds/agent-voice/calls/.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import logging
import os
import re
import signal
import sys
import time
from pathlib import Path

import aiohttp
from livekit import rtc
from livekit.agents import Agent, AgentSession, RunContext, function_tool
from livekit.agents.voice import room_io
from livekit.plugins import silero

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import providers  # noqa: E402
from bridge_client import BridgeClient  # noqa: E402
from smart_turn import SmartTurn  # noqa: E402

logger = logging.getLogger("relay-voice")
PLUGIN = "/plugins/org.relaychat.calls"
HERE = Path(__file__).resolve().parent
DEVICE_ID = "agent"

DEFAULT_CONFIG = {
    "mattermost_url": "http://127.0.0.1:8065",
    # The bot's token: a file holding it, or an env file with MATTERMOST_TOKEN= (the Hermes profile's .env).
    "bot_token_file": "",
    "bot_token_env_file": "~/.hermes/profiles/relaybrowser/.env",
    "agent_name": "",
    "language": "ru",
    "stt": {"provider": "local"},
    "llm": {"provider": "local"},
    "tts": {"provider": "local"},
    "bridge": {"url": "http://127.0.0.1:8962"},
    "smart_turn_model": "~/relay-builds/agent-voice/models/smart-turn-v3/smart-turn-v3.2-cpu.onnx",
    "turn": {"vad_silence_s": 0.25, "min_endpointing_s": 0.2, "max_endpointing_s": 2.0, "threshold": 0.5},
    "interruption": {"min_duration_s": 0.2, "false_interruption_timeout_s": 1.0},
    "preemptive_generation": True,
    "backchannels": True,
    "answer_delay_s": 0.8,
    "max_call_minutes": 30,
    "log_dir": "~/relay-builds/agent-voice/calls",
}

# Words a listener says to show they follow; while the agent speaks they never take the turn.
USER_BACKCHANNELS = {
    "угу", "ага", "ага ага", "да", "да да", "да-да", "так", "ну", "ну да", "мм", "м", "хм", "ок", "окей",
    "понятно", "ясно", "конечно", "угу угу", "ну-ну", "uh-huh", "mhm", "mm", "yeah", "yes", "ok", "okay", "right", "sure",
}
AGENT_BACKCHANNELS = {"ru": ["Угу.", "Ага.", "Так.", "Да-да."], "en": ["Mhm.", "Uh-huh.", "Right.", "Yeah."]}

INSTRUCTIONS_RU = """Ты — {name}, помощник человека в мессенджере Relay. Сейчас вы говорите по телефону: это живой голосовой звонок, \
он тебя слышит, ты отвечаешь голосом.

Как говорить:
- По-русски (если человек перешёл на английский — по-английски). Коротко и живо: одна-две фразы, как в обычном разговоре.
- Без списков, markdown, эмодзи и ссылок. Числа, даты и время — словами, как произносят вслух. Адреса сайтов — как их \
говорят («букинг точка ком»).
- Не повторяй вопрос человека, не начинай с «Конечно!» каждый раз. Если не расслышал — переспроси.

Что делаешь сам и что через ask_agent:
- Ты — голос и быстрый собеседник. Приветствие, уточнения, болтовня, общие советы и знания, мнения — отвечай сам, сразу, без инструментов.
- Через инструмент ask_agent — только то, где нужны действия или свежие и личные данные: открыть или найти что-то \
на сайте, заказать, проверить сегодняшнее (погода, курс, новости), поменять настройки Relay, открыть экран или чат в \
Relay, вспомнить, о чём вы договаривались раньше в чате. ask_agent — это ты же (тот же агент из чата, с браузером в телефоне человека и \
доступом к Relay); передай просьбу полностью, своими словами, с деталями из разговора.
- Перед вызовом ask_agent скажи одну короткую фразу о том, что делаешь («Секунду, открываю букинг»). Пока задача \
идёт, можно разговаривать. Когда придёт результат — перескажи коротко своими словами. Никогда не придумывай результат \
и не говори, что сделано, пока ask_agent этого не сообщил.
- Если человек просит остановить задачу — cancel_agent_task.
- Если человек прощается или просит закончить — попрощайся одной фразой и вызови end_call."""

INSTRUCTIONS_EN = """You are {name}, the person's assistant in the Relay messenger, now on a live voice call. Speak briefly and \
naturally, one or two sentences, no lists or markdown. Use ask_agent for anything that needs real actions or facts \
(browse, change Relay settings, open a screen, recall what you agreed): it is you, with the person's in-app browser \
and Relay. Say one short sentence before calling it, report its result in your own words, never invent results. \
cancel_agent_task stops the running task; when the person says goodbye, say goodbye and call end_call."""


def norm_words(text: str) -> str:
    return re.sub(r"[^\w\s-]", " ", (text or "").lower().replace("ё", "е")).strip()


def is_backchannel(text: str) -> bool:
    t = " ".join(norm_words(text).split())
    return bool(t) and (t in USER_BACKCHANNELS or (len(t.split()) <= 2 and all(w in USER_BACKCHANNELS for w in t.split())))


def install_backchannel_rule() -> None:
    """While the agent's speech is paused by overlapping speech, a turn that is only «угу»/«да» does not take
    the floor: it is dropped like a too-short turn, and LiveKit's false-interruption timer resumes the speech."""
    from livekit.agents.voice.agent_activity import AgentActivity

    if getattr(AgentActivity, "_relay_backchannel_rule", False):
        return
    original = AgentActivity.on_end_of_turn

    def on_end_of_turn(self, info):
        try:
            speech = self._current_speech
            if (speech is not None and not speech.interrupted and speech.allow_interruptions
                    and self._paused_speech is not None and is_backchannel(info.new_transcript)):
                logger.info("user backchannel while the agent speaks, keeping the floor: %r", info.new_transcript)
                self._cancel_preemptive_generation()
                # resume now rather than after the false-interruption timeout: «угу» is not a pause for thought
                self._start_false_interruption_timer(0.05)
                return False
        except Exception:  # noqa: BLE001 - never break the session over the rule
            logger.exception("backchannel rule failed")
        return original(self, info)

    AgentActivity.on_end_of_turn = on_end_of_turn
    AgentActivity._relay_backchannel_rule = True


def load_config(path: str | None) -> dict:
    cfg = json.loads(json.dumps(DEFAULT_CONFIG))
    p = Path(os.path.expanduser(path or "~/.config/relay-agent-voice/worker.json"))
    if p.exists():
        user = json.loads(p.read_text())
        for k, v in user.items():
            if isinstance(v, dict) and isinstance(cfg.get(k), dict):
                cfg[k].update(v)
            else:
                cfg[k] = v
    return cfg


def bot_token(cfg: dict) -> str:
    if cfg.get("bot_token_file"):
        return Path(os.path.expanduser(cfg["bot_token_file"])).read_text().strip()
    env = Path(os.path.expanduser(cfg["bot_token_env_file"]))
    for line in env.read_text().splitlines():
        if line.startswith("MATTERMOST_TOKEN="):
            return line.split("=", 1)[1].strip().strip('"').strip("'")
    raise SystemExit(f"no MATTERMOST_TOKEN in {env}")


def decode_nested(value):
    if isinstance(value, str) and value[:1] in ("{", "["):
        try:
            return json.loads(value)
        except ValueError:
            return value
    return value


class Mattermost:
    def __init__(self, url: str, token: str) -> None:
        self.url = url.rstrip("/")
        self.token = token
        self.session: aiohttp.ClientSession | None = None
        self.me: dict = {}
        self.listeners: list[asyncio.Queue] = []

    async def start(self) -> None:
        self.session = aiohttp.ClientSession()
        self.me = await self.request("GET", "/api/v4/users/me")

    async def request(self, method: str, path: str, body=None, ok=(200, 201, 204)):
        headers = {"Authorization": f"Bearer {self.token}", "X-Requested-With": "XMLHttpRequest"}
        async with self.session.request(method, self.url + path, json=body, headers=headers,
                                        timeout=aiohttp.ClientTimeout(total=15)) as r:
            raw = await r.read()
            data = json.loads(raw) if raw else None
            if r.status not in ok:
                raise RuntimeError(f"{method} {path}: HTTP {r.status} {str(data)[:200]}")
            return data

    async def websocket(self, on_event) -> None:
        ws_url = self.url.replace("http", "ws", 1) + "/api/v4/websocket"
        backoff = 1
        while True:
            try:
                async with self.session.ws_connect(ws_url, headers={"Authorization": f"Bearer {self.token}"},
                                                   heartbeat=20) as ws:
                    await ws.send_json({"seq": 1, "action": "authentication_challenge", "data": {"token": self.token}})
                    logger.info("websocket connected as @%s", self.me.get("username"))
                    backoff = 1
                    async for msg in ws:
                        if msg.type != aiohttp.WSMsgType.TEXT:
                            continue
                        payload = json.loads(msg.data)
                        name = payload.get("event") or ""
                        if name.startswith("custom_org.relaychat.calls_"):
                            data = {k: decode_nested(v) for k, v in (payload.get("data") or {}).items()}
                            await on_event(name[len("custom_org.relaychat.calls_"):], data)
            except asyncio.CancelledError:
                raise
            except Exception as e:  # noqa: BLE001
                logger.warning("websocket error: %s; reconnecting", e)
            await asyncio.sleep(backoff)
            backoff = min(backoff * 2, 30)


class CallLog:
    def __init__(self, directory: str, call_id: str) -> None:
        d = Path(os.path.expanduser(directory))
        d.mkdir(parents=True, exist_ok=True)
        self.path = d / f"{time.strftime('%Y%m%d-%H%M%S')}-{call_id}.jsonl"
        self.t0 = time.time()

    def __call__(self, event: str, **fields) -> None:
        rec = {"t": round(time.time() - self.t0, 3), "wall": round(time.time(), 3), "event": event, **fields}
        with self.path.open("a") as f:
            f.write(json.dumps(rec, ensure_ascii=False, default=str) + "\n")


class VoiceAgent(Agent):
    def __init__(self, call: "VoiceCall", instructions: str) -> None:
        super().__init__(instructions=instructions)
        self.call = call

    async def llm_node(self, chat_ctx, tools, model_settings):
        """Some open-model chat templates (Qwen3.5) refuse a system message after the first turn, which LiveKit adds
        for tool updates and deferred replies: those become a user-side note in place."""
        ctx = chat_ctx.copy()
        seen_other = False
        for item in ctx.items:
            role = getattr(item, "role", None)
            if getattr(item, "type", "message") != "message" or role is None:
                seen_other = True
                continue
            if role in ("system", "developer") and seen_other:
                item.role = "user"
                item.content = ["(служебная заметка, не слова человека) " + " ".join(
                    c if isinstance(c, str) else "" for c in item.content)]
            elif role not in ("system", "developer"):
                seen_other = True
        async for chunk in Agent.default.llm_node(self, ctx, tools, model_settings):
            yield chunk

    @function_tool
    async def ask_agent(self, context: RunContext, request: str) -> str:
        """Hand a task to your full agent self (browser in the person's phone, Relay settings and navigation,
        memory of your chats, web knowledge). Use it for anything that needs real actions or facts.

        Args:
            request: the complete request in your own words, with every detail from the conversation
        """
        return await self.call.run_agent_task(context, request)

    @function_tool
    async def cancel_agent_task(self, context: RunContext) -> str:
        """Stop the task that ask_agent is running, when the person asks to stop or changes their mind."""
        return await self.call.cancel_agent_task()

    @function_tool
    async def end_call(self, context: RunContext) -> str:
        """End the call, after you said goodbye, when the person says goodbye or asks to finish."""
        self.call.schedule_hangup(context)
        return "the call ends after your goodbye"


class VoiceCall:
    def __init__(self, worker: "Worker", call: dict, caller: dict) -> None:
        self.w = worker
        self.cfg = worker.cfg
        self.call = call
        self.call_id = call["id"]
        self.channel_id = call["channel_id"]
        self.caller_id = call["started_by"]
        self.caller = caller or {}
        self.log = CallLog(self.cfg["log_dir"], self.call_id)
        self.lang = self.cfg["language"]
        self.room: rtc.Room | None = None
        self.session: AgentSession | None = None
        self.lines: list[dict] = []
        self.ended = asyncio.Event()
        self.answered_at: float | None = None
        self.task_request: str | None = None
        self.hangup_requested = False
        self.backchannel_clips: list[list[rtc.AudioFrame]] = []
        self.user_stopped_at: float | None = None
        self.turn_stats: list[dict] = []

    # --- lifecycle
    async def run(self) -> None:
        mm = self.w.mm
        self.log("incoming", caller=self.caller.get("username"), providers=providers.describe(self.cfg))
        try:
            await mm.request("POST", f"{PLUGIN}/calls/{self.call_id}/received", {"device_id": DEVICE_ID})
            self.log("received")
            await asyncio.sleep(self.cfg["answer_delay_s"])
            joined = await mm.request("POST", f"{PLUGIN}/calls/{self.call_id}/accept", {"device_id": DEVICE_ID})
            self.answered_at = time.time()
            self.log("accepted")
            await self.talk(joined["url"], joined["token"])
        except Exception as e:  # noqa: BLE001
            logger.exception("call %s failed", self.call_id)
            self.log("error", error=str(e)[:300])
            try:
                await mm.request("POST", f"{PLUGIN}/calls/{self.call_id}/hangup", {"device_id": DEVICE_ID})
            except Exception:  # noqa: BLE001
                pass
        finally:
            await self.cleanup()

    async def talk(self, url: str, token: str) -> None:
        cfg = self.cfg
        self.room = rtc.Room()

        @self.room.on("participant_disconnected")
        def _gone(p: rtc.RemoteParticipant):
            if p.identity.split(":", 1)[0] == self.caller_id:
                self.log("caller_left", identity=p.identity)
                self.ended.set()

        @self.room.on("disconnected")
        def _disc(*_):
            self.ended.set()

        t = time.time()
        await self.room.connect(url, token, rtc.RoomOptions(auto_subscribe=True))
        self.log("room_connected", room=self.room.name, connect_s=round(time.time() - t, 3))
        caller_identity = await self.wait_for_caller()
        vad = self.w.vad
        turn = cfg["turn"]
        detector = SmartTurn(os.path.expanduser(cfg["smart_turn_model"]), threshold=turn["threshold"],
                             on_backchannel=self.play_backchannel if cfg["backchannels"] else None)
        tts = providers.make_tts(cfg["tts"])
        self.session = AgentSession(
            vad=vad,
            stt=providers.make_stt(cfg["stt"], vad, self.lang),
            llm=providers.make_llm(cfg["llm"]),
            tts=tts,
            turn_handling={
                "turn_detection": detector,
                "endpointing": {"min_delay": turn["min_endpointing_s"], "max_delay": turn["max_endpointing_s"]},
                "interruption": {"mode": "vad", "min_duration": cfg["interruption"]["min_duration_s"],
                                 "resume_false_interruption": True,
                                 "false_interruption_timeout": cfg["interruption"]["false_interruption_timeout_s"]},
                # the talker and the first sentence's TTS start on the transcript before the turn is confirmed
                "preemptive_generation": {"enabled": bool(cfg["preemptive_generation"]),
                                          "preemptive_tts": bool(cfg.get("preemptive_tts", True))},
            },
            user_away_timeout=None,
        )
        self.wire_events(self.session)
        name = cfg["agent_name"] or self.w.mm.me.get("first_name") or self.w.mm.me.get("username")
        template = INSTRUCTIONS_RU if self.lang.startswith("ru") else INSTRUCTIONS_EN
        agent = VoiceAgent(self, template.format(name=name))
        await self.session.start(agent, room=self.room, room_options=room_io.RoomOptions(
            participant_identity=caller_identity, close_on_disconnect=True, delete_room_on_close=False,
            text_input=False))
        self.log("session_started")
        greeting = "Алло! Слушаю." if self.lang.startswith("ru") else "Hi! I'm listening."
        hello = self.session.say(greeting, allow_interruptions=True)
        # the backchannel clips are synthesised after the greeting has played, never competing with it
        asyncio.ensure_future(self.prepare_backchannels(tts, after=hello))
        max_s = cfg["max_call_minutes"] * 60
        try:
            await asyncio.wait_for(self.ended.wait(), timeout=max_s)
        except asyncio.TimeoutError:
            self.log("max_duration")
            self.session.say("Мне пора заканчивать звонок, напишите мне в чат, если что-то ещё нужно.")
            await asyncio.sleep(4)

    async def wait_for_caller(self) -> str:
        deadline = time.time() + 20
        while time.time() < deadline:
            for p in self.room.remote_participants.values():
                if p.identity.split(":", 1)[0] == self.caller_id:
                    return p.identity
            await asyncio.sleep(0.1)
        raise RuntimeError("the caller never joined the room")

    def wire_events(self, s: AgentSession) -> None:
        @s.on("conversation_item_added")
        def _item(ev):
            item = ev.item
            role = getattr(item, "role", None)
            text = getattr(item, "text_content", None) or ""
            if role in ("user", "assistant") and text.strip():
                line = {"role": "user" if role == "user" else "agent", "text": text.strip(),
                        "at_ms": int((time.time() - (self.answered_at or time.time())) * 1000)}
                if getattr(item, "interrupted", False):
                    line["interrupted"] = True
                self.lines.append(line)
                self.log("line", **line)

        @s.on("user_state_changed")
        def _user(ev):
            self.log("user_state", old=ev.old_state, new=ev.new_state)
            if ev.new_state == "listening" and ev.old_state == "speaking":
                self.user_stopped_at = time.time()

        @s.on("agent_state_changed")
        def _agent(ev):
            self.log("agent_state", old=ev.old_state, new=ev.new_state)
            if ev.new_state == "speaking" and self.user_stopped_at:
                gap = time.time() - self.user_stopped_at
                self.turn_stats.append({"vad_eos_to_speaking_s": round(gap, 3)})
                self.log("reply_gap", vad_eos_to_speaking_s=round(gap, 3))
                self.user_stopped_at = None

        @s.on("metrics_collected")
        def _metrics(ev):
            m = ev.metrics
            fields = {k: getattr(m, k) for k in ("type", "ttft", "ttfb", "duration", "end_of_utterance_delay",
                                                 "transcription_delay", "on_user_turn_completed_delay",
                                                 "audio_duration") if hasattr(m, k)}
            self.log("metrics", **{k: (round(v, 3) if isinstance(v, float) else v) for k, v in fields.items()})

        @s.on("agent_false_interruption")
        def _false(ev):
            self.log("false_interruption", resumed=getattr(ev, "resumed", None))

        @s.on("close")
        def _close(ev):
            self.log("session_closed", reason=str(getattr(ev, "reason", "")))
            self.ended.set()

        @s.on("error")
        def _err(ev):
            self.log("session_error", error=str(getattr(ev, "error", ev))[:300])

    # --- backchannels and fillers
    async def prepare_backchannels(self, tts, after=None) -> None:
        if after is not None:
            try:
                await after.wait_for_playout()
            except Exception:  # noqa: BLE001
                pass
        words = AGENT_BACKCHANNELS["ru" if self.lang.startswith("ru") else "en"]
        clips = []
        for w in words:
            try:
                frames = [ev.frame async for ev in tts.synthesize(w)]
                if frames:
                    clips.append(frames)
            except Exception as e:  # noqa: BLE001
                logger.warning("backchannel clip %r failed: %s", w, e)
        self.backchannel_clips = clips
        self.log("backchannels_ready", count=len(clips))

    def play_backchannel(self, probability: float) -> None:
        if not self.backchannel_clips or self.session is None or self.session.agent_state != "listening":
            return
        clip = self.backchannel_clips[len(self.turn_stats) % len(self.backchannel_clips)]

        async def frames():
            for f in clip:
                yield f

        self.log("agent_backchannel", p=round(probability, 3))
        self.session.say("…", audio=frames(), add_to_chat_ctx=False, allow_interruptions=True)

    # --- the bridge
    def context_text(self) -> str:
        who = {"user": "Человек", "agent": "Ты"}
        return "\n".join(f"{who[l['role']]}: {l['text']}" for l in self.lines[-30:])

    async def run_agent_task(self, ctx: RunContext, request: str) -> str:
        self.task_request = request
        self.log("ask_agent", request=request)
        t0 = time.time()
        # The talker already said its one line before the call ("Секунду, открываю…"): release it silently, so it
        # keeps listening and talking while the agent works; the result comes back as a deferred reply.
        await ctx.update(f"Задача передана агенту: «{request}». Результат придёт позже.", silent=True)
        final, progress, request_id = "", [], None
        spoken_progress = False
        async for ev in self.w.bridge.ask(call_id=self.call_id, user_id=self.caller_id, channel_id=self.channel_id,
                                          text=request, context=self.context_text(), language=self.lang):
            kind = ev.get("type")
            if kind == "accepted":
                request_id = ev.get("request_id")
                self.current_request_id = request_id
            elif kind == "progress":
                progress.append(ev.get("text", ""))
                self.log("agent_progress", text=ev.get("text"))
                # one spoken progress line in a long task (a phone call goes quiet otherwise)
                if (not spoken_progress and not ev.get("dev_fallback") and time.time() - t0 > 8
                        and self.session is not None and self.session.agent_state == "listening"):
                    spoken_progress = True
                    await ctx.update(f"Пока идёт работа: {ev.get('text')}. Можно одной фразой сказать человеку, что "
                                     "ещё занимаешься этим.")
            elif kind == "final":
                final = ev.get("text", "")
            elif kind == "error":
                self.log("agent_error", code=ev.get("code"), message=ev.get("message"))
                self.task_request = None
                return {
                    "unauthorized": "Не получилось: этому собеседнику агент в чате сейчас недоступен (не в списке "
                                    "разрешённых). Скажи об этом честно и предложи написать в чат.",
                    "busy": "Агент занят другой задачей в этом чате. Предложи подождать.",
                    "timeout": "Задача заняла слишком долго и остановлена. Скажи об этом и предложи продолжить в чате.",
                }.get(ev.get("code"), "Агент сейчас недоступен. Скажи об этом честно и предложи написать в чат.")
        self.task_request = None
        self.log("ask_agent_done", seconds=round(time.time() - t0, 1), chars=len(final), steps=len(progress))
        if not final:
            return "Агент закончил без ответа. Скажи, что результата нет, и предложи посмотреть в чате."
        return f"Результат от агента (перескажи коротко, своими словами, голосом): {final}"

    async def cancel_agent_task(self) -> str:
        rid = getattr(self, "current_request_id", None)
        if not self.task_request or not rid:
            return "Сейчас никакая задача не выполняется."
        await self.w.bridge.cancel(rid)
        self.log("ask_agent_cancelled")
        return "Задача остановлена."

    def schedule_hangup(self, ctx: RunContext) -> None:
        if self.hangup_requested:
            return
        self.hangup_requested = True

        async def later():
            try:
                await ctx.wait_for_playout()
            except Exception:  # noqa: BLE001
                pass
            await asyncio.sleep(1.2)
            self.log("agent_hangup")
            self.ended.set()

        asyncio.ensure_future(later())

    # --- end
    async def cleanup(self) -> None:
        mm = self.w.mm
        if self.session is not None:
            try:
                await self.session.aclose()
            except Exception:  # noqa: BLE001
                pass
        if self.room is not None:
            try:
                await self.room.disconnect()
            except Exception:  # noqa: BLE001
                pass
        try:
            await mm.request("POST", f"{PLUGIN}/calls/{self.call_id}/hangup", {"device_id": DEVICE_ID})
        except Exception:  # noqa: BLE001
            pass
        self.log("ended", turns=self.turn_stats)
        if self.lines and self.answered_at:
            await self.post_transcript()
        self.w.calls.pop(self.call_id, None)

    async def post_transcript(self) -> None:
        mm = self.w.mm
        record, duration = "", int((time.time() - self.answered_at) * 1000)
        for _ in range(20):
            try:
                view = await mm.request("GET", f"{PLUGIN}/calls/{self.call_id}")
                if view.get("state") == "ended":
                    record = view.get("post_id") or ""
                    duration = int(view.get("duration_ms") or duration)
                    if record:
                        break
            except Exception:  # noqa: BLE001
                pass
            await asyncio.sleep(0.5)
        name = self.cfg["agent_name"] or self.w.mm.me.get("first_name") or self.w.mm.me.get("username")
        seconds = max(1, round(duration / 1000))
        length = f"{seconds} с" if seconds < 60 else f"{round(seconds / 60)} мин"
        body = "\n".join(f"> **{'Вы' if l['role'] == 'user' else name}:** {l['text']}" for l in self.lines)
        message = f"**Расшифровка звонка** · {length}\n\n{body}"
        props = {"relay_voice_transcript": {"v": 1, "call_id": self.call_id, "record_post_id": record,
                                            "duration_ms": duration, "agent_name": name,
                                            "lines": [{"role": l["role"], "text": l["text"]} for l in self.lines]}}
        try:
            post = await mm.request("POST", "/api/v4/posts", {"channel_id": self.channel_id, "message": message[:16000],
                                                              "props": props})
            self.log("transcript_posted", post_id=post.get("id"), lines=len(self.lines))
        except Exception as e:  # noqa: BLE001
            self.log("transcript_failed", error=str(e)[:200])


class Worker:
    def __init__(self, cfg: dict) -> None:
        self.cfg = cfg
        self.mm = Mattermost(cfg["mattermost_url"], bot_token(cfg))
        self.bridge = BridgeClient(**{k: v for k, v in cfg["bridge"].items()
                                      if k in ("url", "key_file", "timeout_s", "mode", "profile", "toolsets", "dev_fallback")})
        self.calls: dict[str, VoiceCall] = {}
        self.vad = None

    async def run(self) -> None:
        install_backchannel_rule()
        self.vad = silero.VAD.load(min_silence_duration=self.cfg["turn"]["vad_silence_s"], min_speech_duration=0.05,
                                   activation_threshold=0.5)
        await self.mm.start()
        logger.info("voice worker for @%s (%s); providers %s; bridge %s", self.mm.me["username"], self.mm.me["id"],
                    providers.describe(self.cfg), await self.bridge.health())
        await self.mm.websocket(self.on_event)

    async def on_event(self, name: str, data: dict) -> None:
        call = data.get("call") if isinstance(data.get("call"), dict) else None
        if name == "incoming" and call:
            if (call.get("invitees") or {}).get(self.mm.me["id"]) not in ("ringing", "received"):
                return
            if call.get("kind") != "direct" or call["id"] in self.calls:
                return
            vc = VoiceCall(self, call, data.get("caller") if isinstance(data.get("caller"), dict) else {})
            self.calls[call["id"]] = vc
            asyncio.ensure_future(vc.run())
        elif name in ("call_ended", "call_state") and call and call.get("id") in self.calls:
            if call.get("state") == "ended":
                self.calls[call["id"]].ended.set()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO, stream=sys.stderr,
                        format="%(asctime)s %(name)s %(levelname)s %(message)s")
    logging.getLogger("livekit").setLevel(logging.WARNING)
    cfg = load_config(args.config)
    worker = Worker(cfg)
    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, loop.stop)
    task = loop.create_task(worker.run())
    try:
        loop.run_forever()
    finally:
        task.cancel()


if __name__ == "__main__":
    main()
