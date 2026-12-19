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
import urllib.parse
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
    "interruption": {"min_duration_s": 0.2, "false_interruption_timeout_s": 0.8},
    "preemptive_generation": True,
    "backchannels": True,
    "answer_delay_s": 0.8,
    "max_call_minutes": 30,
    "log_dir": "~/relay-builds/agent-voice/calls",
    "log_retention_days": 14,
    # who may call (usernames or user ids); empty = anyone who has a DM with the bot. Production: the owner.
    "allowed_callers": [],
}

# Words a listener says to show they follow; while the agent speaks they never take the turn.
USER_BACKCHANNELS = {
    "угу", "ага", "ага ага", "да", "да да", "да-да", "так", "ну", "ну да", "мм", "м", "хм", "ок", "окей",
    "понятно", "ясно", "конечно", "угу угу", "ну-ну", "uh-huh", "mhm", "mm", "yeah", "yes", "ok", "okay", "right", "sure",
}
# Of those, the ones that never answer a question: right after the agent finished (it may have asked something),
# only these are dropped; «да», «ок», «конечно» then are answers.
LISTENER_ONLY = {"угу", "ага", "ага ага", "угу угу", "мм", "м", "хм", "ну-ну", "uh-huh", "mhm", "mm"}
AGENT_BACKCHANNELS = {"ru": ["Угу.", "Ага.", "Так.", "Да-да."], "en": ["Mhm.", "Uh-huh.", "Right.", "Yeah."]}
# Played while a long ask_agent runs and the line is quiet (no model in the loop).
AGENT_FILLERS = {"ru": ["Ещё смотрю, секунду.", "Так, почти готово.", "Секунду, ещё работаю."],
                 "en": ["Still on it, one moment.", "Almost there.", "One more moment."]}

INSTRUCTIONS_RU = """Ты — {name}, помощник человека в мессенджере Relay. Сейчас вы говорите по телефону: это живой голосовой звонок, \
он тебя слышит, ты отвечаешь голосом.

Как говорить: по-русски (если человек говорит по-английски — по-английски), как в обычном разговоре — одна, максимум \
две короткие фразы. Без списков, markdown, эмодзи и ссылок. Числа, даты и время — словами. Не повторяй вопрос, не \
начинай каждый раз с «Конечно». Не расслышал — переспроси.

Ты — голос: на всё, что можно ответить из головы, отвечай сам, сразу: приветствие, «как дела», кто ты и что умеешь \
(одной фразой), советы и мнения (что почитать, как одеться, стоит ли ехать), простые расчёты, переводы, шутки, \
«спасибо», «подожди».

Инструмент ask_agent (это ты же, с браузером в телефоне человека и доступом к Relay) — только когда нужно сделать \
что-то или узнать свежее и личное:
- действие в Relay: настройки (тема, звук, уведомления), открыть экран или чат с кем-то;
- сайт и интернет: открыть, найти, забронировать, заказать, вызвать такси;
- свежие данные: погода, курс, расписание, новости, часы работы;
- то, о чём вы говорили раньше в чате.
Правило без исключений: если ты говоришь «открываю», «включаю», «ищу», «смотрю», «вызываю», «проверяю» — в этом же \
ответе вызови ask_agent. Без вызова ты ничего не делаешь и не можешь так говорить. Перед вызовом — одна короткая \
фраза («Секунду, открываю букинг»). Результат перескажи коротко своими словами, ничего не придумывай.

Примеры:
- «Посоветуй, что почитать» → сам: «Возьми „Мастера и Маргариту“ — читается легко и смешно».
- «Как одеться в минус десять?» → сам: «Тёплая куртка, шапка и перчатки — и будет нормально».
- «Расскажи анекдот» → сам, один короткий.
- «Стоит ли ехать в Казань?» → сам: своё мнение одной фразой, без поиска.
- «Включи тёмную тему» → «Секунду, включаю» и ask_agent.
- «Какая погода в Москве?» → «Сейчас посмотрю» и ask_agent.

«Стоп», «не надо» во время задачи — cancel_agent_task. Прощание — попрощайся одной фразой и вызови end_call."""

INSTRUCTIONS_EN = """You are {name}, the person's assistant in the Relay messenger, now on a live voice call: they hear you. \
Speak English (Russian if they switch), like in a normal conversation: one, at most two short sentences, no lists, \
markdown or links. Answer everything you can from your head yourself, at once: greetings, who you are, advice and \
opinions, simple maths, translations, jokes, "thanks", "hold on". Use ask_agent (you, with the person's in-app browser \
and Relay) only to do something or get fresh or personal facts: Relay settings, opening a screen or a chat, websites \
(open, find, book, order), weather, rates, opening hours, news, what you agreed in chat before. Rule without \
exceptions: if you say "opening", "checking", "looking it up", call ask_agent in the same answer. Say one short \
sentence before the call, report the result briefly in your own words, never invent results. "Stop" during a task: \
cancel_agent_task. Goodbye: say goodbye in one sentence and call end_call."""


MAX_SPOKEN_SENTENCES = 2
# «Секунду, открываю…»: the talker announcing an action it must hand to ask_agent
ANNOUNCE = re.compile(r"\b(открываю|включаю|выключаю|ищу|смотрю|посмотрю|проверяю|вызываю|заказываю|бронирую|"
                      r"переключаю|меняю|загляну|opening|checking|looking it up|searching|turning)\b", re.I)


def sentence_count(text: str) -> int:
    return len(re.findall(r"[.!?…]+(\s|$)", text.strip() + " "))


def first_sentences(text: str, n: int) -> str:
    out, count = "", 0
    for m in re.finditer(r"[^.!?…]*[.!?…]+\s*", text):
        out += m.group(0)
        count += 1
        if count >= n:
            break
    return out


def detect_language(text: str) -> str | None:
    """'ru' or 'en' from the script of a transcript (at least four letters), else None."""
    cyr = len(re.findall(r"[а-яё]", text.lower()))
    lat = len(re.findall(r"[a-z]", text.lower()))
    if cyr + lat < 4:
        return None
    return "ru" if cyr >= lat else "en"


def norm_words(text: str) -> str:
    return re.sub(r"[^\w\s-]", " ", (text or "").lower().replace("ё", "е")).strip()


def is_backchannel(text: str, words: set = USER_BACKCHANNELS) -> bool:
    t = " ".join(norm_words(text).split())
    return bool(t) and (t in words or (len(t.split()) <= 2 and all(w in words for w in t.split())))


def install_backchannel_rule() -> None:
    """A listener's «угу»/«да» over the agent's speech never takes the floor (LiveKit's own backchannel detection
    is Cloud-only). Three patches on AgentActivity:

    - the final «угу» does not interrupt the agent's speech (it pauses on the VAD, then resumes);
    - a turn that is only a backchannel while the agent's reply is still playing or paused is dropped like a
      too-short turn, and paused speech resumes at once;
    - real words while the speech is paused («подожди», «стоп») cancel the resume timer, so the agent stays quiet
      until the turn commits instead of resuming and being cut again.
    """
    from livekit.agents.voice.agent_activity import AgentActivity

    if getattr(AgentActivity, "_relay_backchannel_rule", False):
        return
    original_end = AgentActivity.on_end_of_turn
    original_interrupt = AgentActivity._interrupt_by_audio_activity
    original_interim = AgentActivity.on_interim_transcript
    original_agent_end = AgentActivity._on_end_of_agent_speech

    def _on_end_of_agent_speech(self, *a, **kw):
        self._relay_agent_ended_at = time.time()
        return original_agent_end(self, *a, **kw)

    def live_speech(self):
        sp = self._current_speech
        return sp if (sp is not None and not sp.interrupted and sp.allow_interruptions and not sp.done()) else None

    def on_end_of_turn(self, info):
        try:
            just_spoke = time.time() - getattr(self, "_relay_agent_ended_at", 0.0) < 3.0
            if ((live_speech(self) is not None and is_backchannel(info.new_transcript))
                    or (just_spoke and is_backchannel(info.new_transcript, LISTENER_ONLY))):
                logger.info("user backchannel while the agent speaks, keeping the floor: %r", info.new_transcript)
                self._refused_preemptive_info = None
                self._cancel_preemptive_generation()
                if self._paused_speech is not None:
                    self._start_false_interruption_timer(0.05)
                return False
        except Exception:  # noqa: BLE001 - never break the session over the rule
            logger.exception("backchannel rule failed")
        return original_end(self, info)

    def _interrupt_by_audio_activity(self):
        try:
            rec = self._audio_recognition
            text = rec._current_transcript if rec is not None else ""
            if text and is_backchannel(text) and live_speech(self) is not None:
                return None
        except Exception:  # noqa: BLE001
            logger.exception("backchannel rule failed")
        return original_interrupt(self)

    def on_interim_transcript(self, ev, *, speaking=None):
        result = original_interim(self, ev, speaking=speaking)
        try:
            text = ev.alternatives[0].text if ev.alternatives else ""
            words = norm_words(text)
            if (self._paused_speech is not None and len(words) >= 5 and not is_backchannel(text)
                    and not any(b.startswith(words) for b in USER_BACKCHANNELS)):
                self._cancel_false_interruption_timer()
        except Exception:  # noqa: BLE001
            logger.exception("backchannel rule failed")
        return result

    AgentActivity.on_end_of_turn = on_end_of_turn
    AgentActivity._interrupt_by_audio_activity = _interrupt_by_audio_activity
    AgentActivity.on_interim_transcript = on_interim_transcript
    AgentActivity._on_end_of_agent_speech = _on_end_of_agent_speech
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

    async def websocket(self, on_event, on_connect=None) -> None:
        ws_url = self.url.replace("http", "ws", 1) + "/api/v4/websocket"
        backoff = 1
        while True:
            try:
                async with self.session.ws_connect(ws_url, headers={"Authorization": f"Bearer {self.token}"},
                                                   heartbeat=20) as ws:
                    await ws.send_json({"seq": 1, "action": "authentication_challenge", "data": {"token": self.token}})
                    logger.info("websocket connected as @%s", self.me.get("username"))
                    backoff = 1
                    if on_connect is not None:
                        asyncio.ensure_future(on_connect())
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
        # The call's language (VOIC-006), decided here from the caller's newest words, before this reply is generated
        # (deciding on the transcript event raced the preemptive reply), and stated in the instructions themselves.
        last_user = next((getattr(i, "text_content", "") or "" for i in reversed(ctx.items)
                          if getattr(i, "role", None) == "user"), "")
        self.call.observe_language(last_user)
        en = self.call.lang.startswith("en")
        instructions = (INSTRUCTIONS_EN if en else INSTRUCTIONS_RU).format(name=self.call.agent_name)
        rule = ("The person speaks English now: every answer in English." if en
                else "Собеседник говорит по-русски: отвечай по-русски.")
        for i, item in enumerate(ctx.items):
            if getattr(item, "role", None) in ("system", "developer"):
                ctx.items[i] = item.model_copy(update={"content": [instructions + "\n\n" + rule]})
                break
        if self.call.cfg["llm"].get("provider", "local") == "local":
            note = "(служебная заметка, не слова человека) " if self.call.lang.startswith("ru") else "(note, not the person's words) "
            seen_other = False
            for i, item in enumerate(ctx.items):
                role = getattr(item, "role", None)
                if getattr(item, "type", "message") != "message" or role is None:
                    seen_other = True
                    continue
                if role in ("system", "developer") and seen_other:
                    # the copy is shallow: replace the item, never edit the session's own
                    ctx.items[i] = item.model_copy(update={"role": "user", "content": [note + " ".join(
                        c if isinstance(c, str) else "" for c in item.content)]})
                elif role not in ("system", "developer"):
                    seen_other = True
        # Spoken policy: at most two sentences out loud, and an announced action («открываю…») without the tool
        # call is delegated anyway (a talker must never say it does something it doesn't).
        text, tool_called, cut = "", False, False
        async for chunk in Agent.default.llm_node(self, ctx, tools, model_settings):
            delta = getattr(chunk, "delta", None)
            if delta is not None and delta.tool_calls:
                tool_called = True
            if delta is not None and delta.content:
                if cut:
                    continue
                text += delta.content
                if sentence_count(text) > MAX_SPOKEN_SENTENCES:
                    keep = first_sentences(text, MAX_SPOKEN_SENTENCES)
                    over = len(text) - len(keep)
                    delta.content = delta.content[: max(0, len(delta.content) - over)]
                    cut = True
                    if not delta.content:
                        continue
            yield chunk
        if not tool_called and ANNOUNCE.search(text or ""):
            self.call.delegate_announced(chat_ctx, text)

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
        return "Звонок завершается. Больше ничего не говори."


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
        self.request_ids: set = set()
        self.hangup_requested = False
        self.language_settled = False
        self.agent_name = ""
        self.agent: "VoiceAgent | None" = None
        self.tts = None
        self.backchannel_clips: list[list[rtc.AudioFrame]] = []
        self.filler_clips: list = []
        self.fillers_played = 0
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
        self.agent, self.tts, self.agent_name = agent, tts, name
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

    def observe_language(self, text: str) -> None:
        """Follow the caller's language: the first turn with enough letters to tell (a lone «Хай» says nothing), and
        later any full sentence in the other language."""
        if len(re.findall(r"[^\W\d_]", text or "")) < 8:
            return
        lang = detect_language(text)
        if lang and lang != self.lang[:2]:
            self.lang = lang
            asyncio.ensure_future(self.switch_language(lang))

    async def switch_language(self, lang: str) -> None:
        """The call follows the caller's language (VOIC-006): the talker's instructions, the clips, the brain's
        guidance and the transcript title switch at the caller's first words."""
        self.lang = lang
        self.log("language", lang=lang)
        template = INSTRUCTIONS_RU if lang == "ru" else INSTRUCTIONS_EN
        try:
            await self.agent.update_instructions(template.format(name=self.agent_name))
        except Exception:  # noqa: BLE001
            logger.exception("could not switch the talker's language")
        if self.tts is not None:
            await self.prepare_backchannels(self.tts)

    # --- backchannels and fillers
    async def prepare_backchannels(self, tts, after=None) -> None:
        if after is not None:
            try:
                await after.wait_for_playout()
            except Exception:  # noqa: BLE001
                pass
        lang = "ru" if self.lang.startswith("ru") else "en"

        async def synth_all(words):
            clips = []
            for w in words:
                try:
                    frames = [ev.frame async for ev in tts.synthesize(w)]
                    if frames:
                        clips.append(frames)
                except Exception as e:  # noqa: BLE001
                    logger.warning("clip %r failed: %s", w, e)
            return clips

        self.backchannel_clips = await synth_all(AGENT_BACKCHANNELS[lang])
        self.filler_clips = list(zip(AGENT_FILLERS[lang], await synth_all(AGENT_FILLERS[lang])))
        self.log("backchannels_ready", count=len(self.backchannel_clips), fillers=len(self.filler_clips))

    def play_filler(self) -> bool:
        """A pre-synthesised «ещё смотрю» while a long task runs, only when nobody is talking."""
        if not self.filler_clips or self.session is None or self.session.agent_state != "listening" \
                or self.session.user_state == "speaking":
            return False
        text, clip = self.filler_clips[self.fillers_played % len(self.filler_clips)]
        self.fillers_played += 1

        async def frames():
            for f in clip:
                yield f

        self.log("agent_filler", text=text)
        self.session.say(text, audio=frames(), add_to_chat_ctx=False, allow_interruptions=True)
        return True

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
        request_id = None
        self.log("ask_agent", request=request)
        t0 = time.time()
        # The talker already said its one line before the call ("Секунду, открываю…"): release it silently, so it
        # keeps listening and talking while the agent works; the result comes back as a deferred reply.
        await ctx.update(f"Задача передана агенту: «{request}». Результат придёт позже.", silent=True)
        final, progress, request_id = "", [], None
        last_filler = 0.0
        async for ev in self.w.bridge.ask(call_id=self.call_id, user_id=self.caller_id, channel_id=self.channel_id,
                                          text=request, context=self.context_text(), language=self.lang):
            kind = ev.get("type")
            if kind == "accepted":
                request_id = ev.get("request_id")
                self.request_ids.add(request_id)
            elif kind == "progress":
                progress.append(ev.get("text", ""))
                self.log("agent_progress", text=ev.get("text"))
            elif kind == "final":
                final = ev.get("text", "")
            elif kind == "error":
                self.log("agent_error", code=ev.get("code"), message=ev.get("message"))
                self.task_request = None
                self.request_ids.discard(request_id)
                return {
                    "unauthorized": "Не получилось: этому собеседнику агент в чате сейчас недоступен (не в списке "
                                    "разрешённых). Скажи об этом честно и предложи написать в чат.",
                    "busy": "Агент занят другой задачей в этом чате. Предложи подождать.",
                    "not_started": "Агент не взял задачу (занят другой или не может ответить этому собеседнику). "
                                   "Скажи об этом и предложи написать в чат.",
                    "cancelled": "Задача отменена.",
                    "timeout": "Задача заняла слишком долго и остановлена. Скажи об этом и предложи продолжить в чате.",
                }.get(ev.get("code"), "Агент сейчас недоступен. Скажи об этом честно и предложи написать в чат.")
            # a long task: a pre-synthesised filler every ~12 s of quiet (a phone call goes silent otherwise)
            if kind in ("progress", "delta", "keepalive", "interim") and time.time() - last_filler > 12 \
                    and time.time() - t0 > 8 and self.play_filler():
                last_filler = time.time()
        self.task_request = None
        self.request_ids.discard(request_id)
        self.log("ask_agent_done", seconds=round(time.time() - t0, 1), chars=len(final), steps=len(progress))
        if not final:
            return "Агент закончил без ответа. Скажи, что результата нет, и предложи посмотреть в чате."
        return f"Результат от агента (перескажи коротко, своими словами, голосом): {final}"

    def delegate_announced(self, chat_ctx, said: str) -> None:
        """The talker announced an action but did not call ask_agent: do it anyway with the person's last words, and
        speak the result when it comes (as a deferred tool reply would)."""
        user = next((getattr(i, "text_content", "") for i in reversed(chat_ctx.items)
                     if getattr(i, "role", None) == "user" and getattr(i, "text_content", "")), "")
        if not user or self.session is None:
            return
        self.log("delegate_announced", said=said[:120], request=user[:200])

        async def run():
            final, err = "", None
            async for ev in self.w.bridge.ask(call_id=self.call_id, user_id=self.caller_id, channel_id=self.channel_id,
                                              text=user, context=self.context_text(), language=self.lang):
                if ev.get("type") == "accepted":
                    self.request_ids.add(ev.get("request_id"))
                elif ev.get("type") == "final":
                    final = ev.get("text", "")
                elif ev.get("type") == "error":
                    err = ev.get("code")
            if self.session is None or self.ended.is_set():
                return
            note = (f"Агент выполнил просьбу «{user}». Результат: {final}. Перескажи коротко, своими словами."
                    if final else f"Агент не смог выполнить «{user}» ({err or 'без ответа'}). Скажи об этом коротко.")
            self.session.generate_reply(instructions=note)

        asyncio.ensure_future(run())

    async def cancel_agent_task(self) -> str:
        if not self.request_ids:
            return "Сейчас никакая задача не выполняется."
        for rid in list(self.request_ids):
            await self.w.bridge.cancel(rid)
        self.log("ask_agent_cancelled", count=len(self.request_ids))
        return "Задача остановлена."

    def schedule_hangup(self, ctx: RunContext) -> None:
        if self.hangup_requested:
            return
        self.hangup_requested = True

        async def later():
            # wait until the goodbye has played: the agent quiet for 1.2 s (at most 10 s)
            quiet_since, deadline = None, time.time() + 10
            while time.time() < deadline:
                speaking = self.session is not None and self.session.agent_state == "speaking"
                quiet_since = None if speaking else (quiet_since or time.time())
                if quiet_since and time.time() - quiet_since > 1.2:
                    break
                await asyncio.sleep(0.1)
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
        ru = self.lang.startswith("ru")
        length = (f"{seconds} с" if seconds < 60 else f"{round(seconds / 60)} мин") if ru else \
            (f"{seconds} s" if seconds < 60 else f"{round(seconds / 60)} min")
        you, title = ("Вы", "Расшифровка звонка") if ru else ("You", "Call transcript")
        body = "\n".join(f"> **{you if l['role'] == 'user' else name}:** {l['text']}" for l in self.lines)
        message = f"**{title}** · {length}\n\n{body}"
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
        delay = 2
        while True:  # Mattermost may be down at boot: keep trying, never sit deaf
            try:
                await self.mm.start()
                break
            except Exception as e:  # noqa: BLE001
                logger.warning("Mattermost not reachable (%s); retrying in %s s", e, delay)
                if self.mm.session is not None:
                    await self.mm.session.close()
                await asyncio.sleep(delay)
                delay = min(delay * 2, 60)
        self.prune_logs()
        logger.info("voice worker for @%s (%s); providers %s; bridge %s", self.mm.me["username"], self.mm.me["id"],
                    providers.describe(self.cfg), await self.bridge.health())
        await self.mm.websocket(self.on_event, on_connect=self.ring_missed_while_away)

    async def shutdown(self) -> None:
        """SIGTERM/SIGINT: hang up the calls in progress (their transcripts get posted), then exit."""
        for vc in list(self.calls.values()):
            vc.ended.set()
        for _ in range(100):
            if not self.calls:
                break
            await asyncio.sleep(0.1)

    def caller_allowed(self, user_id: str | None, username: str | None) -> bool:
        allowed = {str(a).lstrip("@").lower() for a in self.cfg.get("allowed_callers") or []}
        return not allowed or (user_id or "").lower() in allowed or (username or "").lower() in allowed

    async def ring_missed_while_away(self) -> None:
        """After a (re)connect: calls that started ringing while the WebSocket was down still get answered."""
        try:
            active = await self.mm.request("GET", f"{PLUGIN}/calls/active")
        except Exception as e:  # noqa: BLE001
            logger.warning("could not list active calls: %s", e)
            return
        for call in active.get("calls", []):
            if (call.get("invitees") or {}).get(self.mm.me["id"]) in ("ringing", "received"):
                started_by = call.get("started_by")
                try:
                    user = await self.mm.request("GET", f"/api/v4/users/{started_by}")
                except Exception:  # noqa: BLE001
                    user = {}
                await self.on_event("incoming", {"call": call, "caller": {"id": started_by,
                                                                           "username": user.get("username")}})

    def prune_logs(self) -> None:
        days = float(self.cfg.get("log_retention_days") or 0)
        if days <= 0:
            return
        cutoff = time.time() - days * 86400
        for f in Path(os.path.expanduser(self.cfg["log_dir"])).glob("*.jsonl"):
            try:
                if f.stat().st_mtime < cutoff:
                    f.unlink()
            except OSError:
                pass

    async def on_event(self, name: str, data: dict) -> None:
        call = data.get("call") if isinstance(data.get("call"), dict) else None
        if name == "incoming" and call:
            if (call.get("invitees") or {}).get(self.mm.me["id"]) not in ("ringing", "received"):
                return
            if call.get("kind") != "direct" or call["id"] in self.calls:
                return
            caller = data.get("caller") if isinstance(data.get("caller"), dict) else {}
            if not self.caller_allowed(call.get("started_by"), caller.get("username")):
                logger.info("declining a call from @%s: not in allowed_callers", caller.get("username"))
                try:
                    await self.mm.request("POST", f"{PLUGIN}/calls/{call['id']}/decline",
                                          {"device_id": DEVICE_ID, "reason": "declined"})
                except Exception:  # noqa: BLE001
                    pass
                return
            vc = VoiceCall(self, call, caller)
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
    bridge = cfg.get("bridge") or {}
    host = (urllib.parse.urlparse(cfg["mattermost_url"]).hostname or "")
    if bridge.get("dev_fallback") and host not in ("127.0.0.1", "localhost", "::1"):
        logger.warning("bridge.dev_fallback is for a local dev server only; ignored for %s", host)
        bridge["dev_fallback"] = False
    worker = Worker(cfg)

    async def run() -> int:
        loop = asyncio.get_running_loop()
        stop = asyncio.Event()
        for sig in (signal.SIGINT, signal.SIGTERM):
            loop.add_signal_handler(sig, stop.set)
        task = asyncio.ensure_future(worker.run())
        stopper = asyncio.ensure_future(stop.wait())
        await asyncio.wait([task, stopper], return_when=asyncio.FIRST_COMPLETED)
        if task.done():  # the worker died: exit non-zero so launchd/tmux restarts it
            logger.error("worker stopped: %r", task.exception() if not task.cancelled() else "cancelled")
            return 1
        await worker.shutdown()
        task.cancel()
        return 0

    sys.exit(asyncio.run(run()))


if __name__ == "__main__":
    main()
