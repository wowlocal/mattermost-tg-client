"""Agent progress (docs/relay-agent-progress.md): the tool-progress post Hermes edits during a turn carries a
structured, human-readable copy of the turn's steps in its Mattermost props (``relay_progress``), which Relay draws as
one collapsible line (the current step; after the answer «✓ 14 шагов · 2 мин») that expands into the whole history.

What happens:

- Hermes (``display.tool_progress: all``) keeps one editable progress post per turn segment
  (``GatewayTurnProgressMixin.send_progress_messages``): every tool start becomes a line such as
  ``🌐 client_browser_open...``; the post is sent (``_send_progress_text``), edited (``_edit_progress_message``) and
  closed when a content bubble lands (``_reset_progress_bubble``).
- While this plugin is loaded, ``TurnRunner.progress_callback`` also feeds a :class:`Turn` (the steps in plain words:
  :func:`phrase`), and the progress post's create and patch requests (``MattermostAdapter._api``) carry
  ``props.relay_progress`` too. The post's ``message`` stays Hermes' own while the turn runs (older Relay builds and
  the plugin's thread context recognise it), and becomes the summary line once the segment or the turn ends.
- A side task keeps the post current (a props-only patch shortly after each new step, and every 45 s while nothing
  changes, which also says the bot is alive), so the "⏳ Working — N min" heartbeat is not posted (``fold``).
- When the turn's progress sender stops (the turn ended), the last post is patched once more with the full history
  (technical details, reasoning): state ``done`` / ``failed`` / ``stopped``, ``finished``, the summary; retried. With
  ``RELAY_BROWSER_PROGRESS_AFTER=remove`` the turn's progress posts are deleted instead.

No Hermes file is edited. Like ``topic_sessions.py``, the wrappers are installed on the classes at plugin load and
serve every profile of a multiplexed gateway through a registry kept in ``sys.modules[_STATE]``: each copy of the
plugin adds an entry for its profile and removes it on unload. The wrappers' code and the registry's layout are
frozen (a change needs a new ``_STATE`` name); everything else lives in the entry (this module's :class:`Entry`), so
two profiles with different plugin versions each use their own. A wrapper never raises into the gateway: an entry that
fails leaves the call as Hermes made it.

Settings (the profile's .env or the process environment, read at load):
``RELAY_BROWSER_PROGRESS`` on|off (default on), ``RELAY_BROWSER_PROGRESS_REASONING`` on|off (default on: the model's
reasoning goes into the props; Relay shows it only if the person turns "Show reasoning" on; a model that streams its
reasoning natively, such as openai-codex, needs ``plugins.stream_reasoning_deltas: true`` in config.yaml),
``RELAY_BROWSER_PROGRESS_AFTER`` collapse|remove (default collapse), ``RELAY_BROWSER_PROGRESS_HEARTBEAT`` fold|keep
(default fold), ``RELAY_BROWSER_PROGRESS_LANG`` auto|ru|en (default auto: the language the person writes in). Only
people ``RELAY_BROWSER_RELAY_CLIENTS`` counts as Relay users get it (relay_client.py).
"""

from __future__ import annotations

import asyncio
import contextvars
import functools
import json
import logging
import re
import sys
import threading
import time
import types
import uuid
from typing import Any, Callable
from urllib.parse import urlparse

logger = logging.getLogger(__name__)

PROPS_KEY = "relay_progress"
VERSION = 1

SWITCH = "RELAY_BROWSER_PROGRESS"
REASONING = "RELAY_BROWSER_PROGRESS_REASONING"
SUMMARY = "RELAY_BROWSER_PROGRESS_SUMMARY"
SUMMARY_CADENCE = "RELAY_BROWSER_PROGRESS_SUMMARY_CADENCE"
SUMMARY_CLASSIFIER = "RELAY_BROWSER_PROGRESS_SUMMARY_CLASSIFIER"  # rules (default) | none (the model alone: a test)
# The person's options ride on the posts they send in a bot's DM from Relay (docs/relay-agent-progress.md, 0.25.4).
PREFS_KEY = "relay_progress_prefs"
SUMMARY_TASK = "relay_browser_progress_summary"
SUMMARY_LEVELS = ("off", "rules", "llm")
REASONING_LEVELS = ("hidden", "short", "full")
MAX_SUMMARIES = 30
# A narration (say, relay_task_update) this fresh suppresses a summary; a summary this much older than its cadence no
# longer heads the line.
NARRATION_FRESH_S = 5.0
# The model tier's budget per turn: at most this many calls, and none after this many timeouts in a row.
MAX_LLM_CALLS = 20
MAX_LLM_TIMEOUTS_IN_A_ROW = 2
AFTER = "RELAY_BROWSER_PROGRESS_AFTER"
HEARTBEAT = "RELAY_BROWSER_PROGRESS_HEARTBEAT"
LANG = "RELAY_BROWSER_PROGRESS_LANG"

# Bounds on what one post carries (Mattermost keeps a copy of a post per edit: these keep edits small; technical
# details and reasoning go only into a post's last patch).
MAX_STEPS = 80
MAX_REASONING = 24
REASONING_CHARS = 600
TEXT_CHARS = 90
DETAIL_CHARS = 140
# A narration (relay_task_update) stays the headline until this many non-quiet tool steps follow it.
NARRATION_HOLD = 2
# Labels remembered per session (index -> element text from the latest page observation), and sessions kept.
_LABEL_SESSIONS = 200
_LANG_SESSIONS = 500
# The side task: a new step is written this long after the last write at the earliest, and an unchanged post is
# touched this often (the bot is alive).
REFRESH_AFTER_S = 2.5
KEEPALIVE_S = 45.0
TICK_S = 1.0
# The last patch of a post: tries and the waits between them.
FINAL_TRIES = (0.0, 1.0, 3.0, 8.0)
SIDE_TIMEOUT_S = 5.0


# --------------------------------------------------------------------------------------------------------------------
# Language
# --------------------------------------------------------------------------------------------------------------------

_CYR = re.compile(r"[А-Яа-яЁёІіЇїЄєҐґ]")
_LAT = re.compile(r"[A-Za-z]")
# Synthetic turns (a hand-over coming back, a wake, a widget tap) are written by the plugin, in English: they say
# nothing about the person's language.
_SYNTHETIC = re.compile(r"^\s*\[(relay_browser|relay_widget|relay_task|relay_app|relay_hub|relay_agent)\]")


# Hermes's own wrappers around a message that arrived mid-turn (a redirect): English, not the person's.
_WRAPPERS = re.compile(r"^\s*\[OUT-OF-BAND USER MESSAGE[^\]]*\]\s*|Gateway message origin \(JSON data[^{]*\{[^}]*\}"
                       r"[^.]*?insufficient\.\s*", re.S)


def _typed(text: str) -> str:
    """The part of a message the person typed: no Hermes wrappers, context notes, URLs or code."""
    body = _WRAPPERS.sub(" ", text)
    body = re.sub(r"<relay_[a-z_]+[^>]*>.*?</relay_[a-z_]+>", " ", body, flags=re.S)
    return re.sub(r"https?://\S+|`[^`]*`", " ", body)


def detect_lang(text: str | None) -> str | None:
    """"ru" or "en" from the letters of a person's message, None when it has too few to tell (or is synthetic)."""
    if not text or _SYNTHETIC.match(text):
        return None
    body = _typed(text)
    # Brand and site names are Latin in any language, so a few Cyrillic letters decide.
    cyr, lat = len(_CYR.findall(body)), len(_LAT.findall(body))
    if cyr >= 3:
        return "ru"
    return "en" if lat >= 3 else None


# A Latin message this short ("Continue", "ok", "Yes, buy it") does not switch a conversation already in Russian to
# English (vitalik review 2026-12-21: «Continue» after a rate-limit error turned the progress line English mid-task).
_SWITCH_MIN_LATIN = 20


def keeps_lang(text: str | None, known: str | None, detected: str | None) -> str | None:
    """The turn's language: the detected one, except that a short Latin message keeps a known Russian one."""
    if detected == "en" and known == "ru" and text:
        if len(_LAT.findall(_typed(text))) < _SWITCH_MIN_LATIN:
            return known
    return detected


# --------------------------------------------------------------------------------------------------------------------
# Phrases: a tool call in plain words
# --------------------------------------------------------------------------------------------------------------------

def _clip(text: Any, limit: int) -> str:
    text = re.sub(r"\s+", " ", str(text or "")).strip()
    return text if len(text) <= limit else text[: max(1, limit - 1)].rstrip() + "…"


def site_of(url: Any) -> str:
    """"dns-shop.ru" from "https://www.dns-shop.ru/catalog/…"; "" when there is no host."""
    raw = str(url or "").strip()
    if not raw:
        return ""
    if "://" not in raw:
        raw = "https://" + raw
    try:
        host = (urlparse(raw).hostname or "").lower()
    except ValueError:
        return ""
    for prefix in ("www.", "m.", "mobile."):
        if host.startswith(prefix) and host.count(".") > 1:
            host = host[len(prefix):]
    return host


def _base(path: Any) -> str:
    name = str(path or "").rstrip("/").rsplit("/", 1)[-1]
    return _clip(name, 40)


def _q(text: Any, limit: int = 40) -> str:
    """Quoted for the person: «…» in both languages reads fine; English uses “…”."""
    return _clip(text, limit)


_QUOTES = re.compile(r"[«»“”„\"]")
_SECRET_WORDS = re.compile(r"парол|password|passcode|pin\b|код|code|cvv|cvc|card number|номер карты|otp|token|secret",
                           re.I)

# Words for the language: (ru, en). Templates take named fields; a template whose field is empty falls back to the
# template without it (the second element of the pair).
_W: dict[str, tuple[str, str]] = {
    "open": ("Открываю {site}", "Opening {site}"),
    "open_": ("Открываю страницу", "Opening a page"),
    "look": ("Смотрю на страницу", "Looking at the page"),
    "look_title": ("Смотрю страницу «{title}»", "Looking at “{title}”"),
    "tap": ("Нажимаю «{label}»", "Tapping “{label}”"),
    "tap_": ("Нажимаю на странице", "Tapping on the page"),
    "hover": ("Навожу на «{label}»", "Hovering over “{label}”"),
    "hover_": ("Навожу курсор на элемент", "Hovering over an element"),
    "type": ("Ввожу «{text}»", "Typing “{text}”"),
    "type_in": ("Заполняю «{label}»", "Filling in “{label}”"),
    "type_": ("Ввожу текст", "Typing"),
    "select": ("Выбираю «{value}»", "Choosing “{value}”"),
    "select_": ("Выбираю вариант", "Choosing an option"),
    "scroll": ("Листаю страницу", "Scrolling the page"),
    "press": ("Нажимаю {key}", "Pressing {key}"),  # the key's name (Enter, Escape)
    "back": ("Возвращаюсь назад", "Going back"),
    "read": ("Читаю страницу", "Reading the page"),
    "read_title": ("Читаю «{title}»", "Reading “{title}”"),
    "shot": ("Смотрю на экран", "Looking at the screen"),
    "hand_over": ("Передаю страницу вам: {reason}", "Handing the page to you: {reason}"),
    "hand_over_": ("Передаю страницу вам", "Handing the page to you"),
    "close": ("Закрываю страницу", "Closing the page"),
    "confirm": ("Спрашиваю разрешения: {title}", "Asking you to allow: {title}"),
    "confirm_": ("Спрашиваю разрешения", "Asking you to allow a step"),
    "eval": ("Проверяю: {purpose}", "Checking: {purpose}"),
    "eval_": ("Проверяю данные страницы", "Checking the page's data"),
    "console": ("Смотрю журнал приложения", "Reading the app's log"),
    "app_push": ("Обновляю приложение «{app}»", "Updating the app “{app}”"),
    "app_push_": ("Обновляю приложение", "Updating the app"),
    "app_pull": ("Открываю код приложения «{app}»", "Opening the app “{app}”'s code"),
    "app_list": ("Смотрю ваши приложения", "Looking at your apps"),
    "app_rollback": ("Возвращаю прошлую версию «{app}»", "Rolling back “{app}”"),
    "app_update": ("Настраиваю приложение «{app}»", "Setting up the app “{app}”"),
    "app_data": ("Обновляю данные приложения «{app}»", "Updating the app “{app}”'s data"),
    "app_open": ("Открываю приложение «{app}»", "Opening the app “{app}”"),
    "apps_layout": ("Расставляю вкладку «Приложения»", "Arranging your Apps tab"),
    "hub": ("Обновляю карточку в Хабе", "Updating a Hub card"),
    "hub_list": ("Смотрю карточки в Хабе", "Looking at your Hub cards"),
    "home": ("Делаю виджет для экрана «Домой»", "Making a Home Screen widget"),
    "home_update": ("Обновляю виджет на экране «Домой»", "Updating a Home Screen widget"),
    "home_remove": ("Убираю виджет с экрана «Домой»", "Removing a Home Screen widget"),
    "home_list": ("Смотрю виджеты для экрана «Домой»", "Looking at your Home Screen widgets"),
    "geocode": ("Ищу адреса на карте", "Looking up the addresses on the map"),
    "location": ("Узнаю, где ты сейчас", "Checking where you are"),
    "relevance": ("Настраиваю, когда показывать виджет", "Setting when a widget shows"),
    "widget": ("Готовлю виджет", "Making a widget"),
    "widget_state": ("Смотрю состояние виджета", "Reading a widget's state"),
    "message_send": ("Готовлю сообщение", "Preparing a message"),
    "template_table": ("Собираю таблицу", "Making a table"),
    "template_chart": ("Рисую график", "Drawing a chart"),
    "template_steps": ("Пишу пошаговую инструкцию", "Writing the steps"),
    "template_": ("Готовлю наглядный ответ", "Making a visual answer"),
    "snapshot": ("Проверяю, как это выглядит", "Checking how it looks"),
    "debug": ("Разбираюсь, почему не обновляются данные", "Finding out why the data doesn't refresh"),
    "app_log": ("Смотрю журнал приложения", "Reading the app's log"),
    "topic_title": ("Называю тему", "Naming the topic"),
    "settings_list": ("Смотрю настройки Relay", "Looking at Relay's settings"),
    "settings_set": ("Меняю настройку {setting}", "Changing the setting {setting}"),
    "settings_set_": ("Меняю настройку Relay", "Changing a Relay setting"),
    "screen": ("Смотрю, какой экран открыт", "Checking which screen is open"),
    "agent_model": ("Смотрю свою модель", "Checking my model"),
    "agent_model_set": ("Переключаю модель", "Switching my model"),
    "navigate": ("Открываю {where} в Relay", "Opening {where} in Relay"),
    "search": ("Ищу в интернете: «{query}»", "Searching the web: “{query}”"),
    "search_": ("Ищу в интернете", "Searching the web"),
    "fetch": ("Читаю {site}", "Reading {site}"),
    "fetch_": ("Читаю страницу в интернете", "Reading a web page"),
    "terminal": ("Выполняю команду на компьютере", "Running a command on the computer"),
    "terminal_fetch": ("Загружаю данные с {site}", "Downloading from {site}"),
    "terminal_git": ("Работаю с репозиторием", "Working with the repository"),
    "terminal_files": ("Смотрю файлы", "Looking at files"),
    "terminal_script": ("Запускаю скрипт", "Running a script"),
    "terminal_install": ("Устанавливаю программу", "Installing a tool"),
    "read_file": ("Читаю файл «{name}»", "Reading “{name}”"),
    "write_file": ("Записываю «{name}»", "Writing “{name}”"),
    "patch": ("Правлю «{name}»", "Editing “{name}”"),
    "search_files": ("Ищу в файлах", "Searching files"),
    "code": ("Считаю и обрабатываю данные", "Crunching the data"),
    "vision": ("Рассматриваю изображение", "Looking at an image"),
    "image": ("Рисую картинку", "Drawing a picture"),
    "video": ("Делаю видео", "Making a video"),
    "speech": ("Озвучиваю текст", "Turning text into speech"),
    "recall": ("Вспоминаю прошлые разговоры", "Recalling past conversations"),
    "skill": ("Читаю инструкцию «{name}»", "Reading the “{name}” guide"),
    "skill_": ("Читаю инструкцию", "Reading a guide"),
    "skills": ("Смотрю, что умею", "Checking what I know how to do"),
    "skill_manage": ("Записываю урок на будущее", "Saving a lesson for next time"),
    "delegate": ("Поручаю подзадачу: {goal}", "Delegating: {goal}"),
    "delegate_": ("Поручаю подзадачу помощнику", "Delegating a subtask"),
    "cron": ("Ставлю задачу по расписанию", "Scheduling a job"),
    "clarify": ("Задаю вам вопрос", "Asking you a question"),
    "memory": ("Запоминаю", "Making a note"),
    "todo": ("Планирую шаги", "Planning the steps"),
    "send": ("Отправляю сообщение", "Sending a message"),
    "github": ("GitHub: {what}", "GitHub: {what}"),
    "github_": ("Работаю с GitHub", "Working on GitHub"),
    "mcp": ("Работаю с {server}", "Using {server}"),
    "generic": ("Выполняю шаг", "Working on a step"),
    "start": ("Начинаю работу", "Getting started"),
    "computer": ("Работаю на компьютере", "Working on the computer"),
    "computer_app": ("Работаю в «{app}» на компьютере", "Working in “{app}” on the computer"),
    "computer_look": ("Смотрю на экран компьютера", "Looking at the computer's screen"),
    "process": ("Слежу за запущенной командой", "Watching a running command"),
    "preview": ("Готовлю предпросмотр", "Preparing a preview"),
    "project": ("Работаю с проектом", "Working on the project"),
    "react": ("Ставлю реакцию", "Reacting to a message"),
    "session_title": ("Называю разговор", "Naming the conversation"),
    "ui": ("Настраиваю интерфейс", "Adjusting the interface"),
    "x_search": ("Ищу в X: «{query}»", "Searching X: “{query}”"),
    "x_search_": ("Ищу в X", "Searching X"),
    "video_look": ("Смотрю видео", "Watching a video"),
    "connections": ("Настраиваю подключения", "Setting up connections"),
    "secrets": ("Беру сохранённые ключи доступа", "Getting saved credentials"),
    "format": ("Оформляю ответ", "Formatting the answer"),
    "service": ("Работаю с {service}", "Using {service}"),
    "task_done": ("Отмечаю задачу выполненной", "Marking the task done"),
    "task_failed": ("Сообщаю, что не получилось", "Reporting what went wrong"),
    "tools": ("Подбираю нужный инструмент", "Finding the right tool"),
    "browse": ("Работаю в браузере", "Working in the browser"),
    "browse_site": ("Работаю в браузере на {site}", "Working in the browser on {site}"),
    "note": ("{text}", "{text}"),
}

_ICONS = {
    "open": "🌐", "look": "👀", "tap": "👆", "hover": "👆", "type": "⌨️", "select": "☑️", "scroll": "📜",
    "press": "⌨️", "back": "↩️", "read": "📖", "shot": "📸", "hand_over": "🤝", "close": "✖️", "eval": "🧪",
    "console": "🧾", "app": "🧩", "hub": "📌", "home": "📲", "relevance": "🎯", "widget": "📊", "snapshot": "🖼️", "debug": "🛠️",
    "topic_title": "🏷️", "search": "🔎", "fetch": "📖", "terminal": "💻", "file": "📄", "write": "✏️", "code": "🧮",
    "vision": "🖼️", "image": "🎨", "video": "🎬", "speech": "🔊", "recall": "🗂️", "skill": "📘", "delegate": "🤝",
    "cron": "⏰", "clarify": "❓", "memory": "📝", "todo": "🗒️", "send": "✉️", "github": "🐙", "mcp": "🔌",
    "generic": "⚙️", "note": "💬", "settings": "⚙️", "screen": "📱", "navigate": "🧭",
}

# Steps that rarely tell the person anything new: listed in the history, never the headline while a better one exists.
_QUIET = {"look", "look_title", "scroll", "shot", "snapshot", "skill", "skill_", "skills", "memory", "todo", "tools",
          "start", "process", "react", "session_title", "ui", "format", "secrets", "computer_look",
          "topic_title", "widget_state", "console", "app_log", "hub_list", "home_list", "app_list",
          "settings_list", "screen"}


def _say(template: str, lang: str, **fields: Any) -> str:
    pair = _W.get(template) or _W["generic"]
    template = pair[0 if lang == "ru" else 1]
    try:
        return template.format(**{k: (v if v is not None else "") for k, v in fields.items()})
    except (KeyError, IndexError):
        return (_W["generic"])[0 if lang == "ru" else 1]


_TERMINAL_FETCH = re.compile(r"\b(curl|wget|http)\b[^\n]*?(https?://\S+)")
_TERMINAL_GIT = re.compile(r"^\s*(git|gh)\b")
_TERMINAL_FILES = re.compile(r"^\s*(ls|cat|head|tail|find|grep|rg|tree|wc|du|stat)\b")
_TERMINAL_SCRIPT = re.compile(r"^\s*(python3?|node|bash|sh|zsh|swift|go run|npm run|uv run)\b")
_TERMINAL_INSTALL = re.compile(r"^\s*(pip3?|brew|npm|apt(-get)?|uv) +(install|add)\b")

_GITHUB_VERBS = (
    ("search", ("Ищу на GitHub", "Searching GitHub")),
    ("list", ("Смотрю списки на GitHub", "Listing on GitHub")),
    ("get", ("Читаю на GitHub", "Reading on GitHub")),
    ("create", ("Создаю на GitHub", "Creating on GitHub")),
    ("update", ("Обновляю на GitHub", "Updating on GitHub")),
    ("merge", ("Сливаю на GitHub", "Merging on GitHub")),
)


# phrase() for a step that adds nothing a person can read: the turn folds it into the step before it.
MERGE: tuple[str, str, bool] = ("", "", True)

# Tools of other services, by the first word of their name: "Работаю с Feishu".
_SERVICES = {"feishu": "Feishu", "notion": "Notion", "slack": "Slack", "linear": "Linear", "jira": "Jira",
             "gmail": "Gmail", "gdrive": "Google Drive", "calendar": "Calendar", "figma": "Figma"}


def phrase(tool: str, args: dict | None, lang: str = "en", labels: dict | None = None,
           title: str = "") -> tuple[str, str, bool]:
    """(icon, text, quiet) for one tool call: plain words, no tool names, selectors, code or paths.

    ``labels`` maps the latest page's element indexes to their text (from the last observation), so a click on [12]
    reads «Нажимаю «В корзину»». ``title`` is that page's title. ``quiet`` steps are housekeeping (a snapshot, a
    skill read): kept in the history, never the headline while a better step exists."""
    args = args if isinstance(args, dict) else {}
    labels = labels or {}
    tool = str(tool or "")
    lang = "ru" if lang == "ru" else "en"

    def label_of(key: str = "index") -> str:
        try:
            idx = int(args.get(key))
        except (TypeError, ValueError):
            return ""
        return _clip(_QUOTES.sub("", str(labels.get(idx, ""))), 48)

    def out(template: str, icon: str, **fields: Any) -> tuple[str, str, bool]:
        return _ICONS.get(icon, "⚙️"), _clip(_say(template, lang, **fields), TEXT_CHARS), template in _QUIET

    name = tool[len("client_"):] if tool.startswith("client_browser_") else tool
    say = args.get("say") if tool.startswith("client_browser_") else None
    if isinstance(say, str) and _clip(say, TEXT_CHARS):
        # The agent's own sentence for this step (the tools' optional ``say``): the best words there are.
        return "💬", _clip(say, TEXT_CHARS), False
    # The person's in-app browser (client_browser_*) and Hermes' own browser tools read alike.
    if name in ("browser_open", "browser_navigate"):
        site = site_of(args.get("url"))
        return out("open" if site else "open_", "open", site=site)
    if name in ("browser_snapshot", "browser_get_images"):
        return out("look_title" if title else "look", "look", title=_q(title))
    if name in ("browser_click", "browser_tap_at"):
        label = label_of()
        return out("tap" if label else "tap_", "tap", label=label)
    if name == "browser_hover":
        label = label_of()
        return out("hover" if label else "hover_", "hover", label=label)
    if name == "browser_type":
        label, text = label_of(), str(args.get("text") or "")
        # The typed text only into a field known by its label that is no secret (an unlabelled field may be one).
        if text and label and not _SECRET_WORDS.search(label) and len(text) <= 60:
            return out("type", "type", text=_q(_QUOTES.sub("", text)))
        return out("type_in" if label else "type_", "type", label=label)
    if name == "browser_select":
        value = _q(args.get("value") or "")
        return out("select" if value else "select_", "select", value=value)
    if name in ("browser_scroll",):
        return out("scroll", "scroll")
    if name == "browser_press":
        key = _clip(args.get("key") or "Enter", 20)
        return out("press", "press", key=key)
    if name == "browser_back":
        return out("back", "back")
    if name in ("browser_extract", "browser_page_text", "browser_get_text"):
        return out("read_title" if title else "read", "read", title=_q(title))
    if name in ("browser_screenshot", "browser_vision"):
        return out("shot", "shot")
    if name == "browser_hand_over":
        reason = _clip(args.get("message") or args.get("reason") or "", 70)
        return out("hand_over" if reason else "hand_over_", "hand_over", reason=reason)
    if name == "browser_close":
        return out("close", "close")
    if name == "browser_confirm":
        title = _clip(args.get("title") or "", 70)
        return out("confirm" if title else "confirm_", "hand_over", title=title)
    if name == "browser_eval":
        purpose = _clip(args.get("purpose") or "", 70)
        return out("eval" if purpose else "eval_", "eval", purpose=purpose)
    if name == "browser_console":
        return out("console", "console")
    if name.startswith("browser_"):
        # Hermes' own browser (browser_exec and the rest): where, not how.
        site = site_of(args.get("url") or "")
        return out("browse_site" if site else "browse", "open", site=site)
    if tool == "tool_call":
        # Hermes' bridge to deferred tools: the step is the tool it calls.
        calls = args.get("calls")
        first = calls[0] if isinstance(calls, list) and calls and isinstance(calls[0], dict) else None
        if first is not None and first.get("name") and first.get("name") != "tool_call":
            inner = first.get("arguments")
            return phrase(str(first["name"]), inner if isinstance(inner, dict) else {}, lang, labels, title)
        return out("tools", "generic")
    if tool in ("tool_search", "tool_describe", "tools_list"):
        return out("tools", "generic")

    app = _q(args.get("app") or args.get("app_id") or args.get("name") or "")
    if tool == "relay_app_push":
        return out("app_push" if app else "app_push_", "app", app=app)
    if tool == "relay_app_pull":
        return out("app_pull" if app else "app_push_", "app", app=app)
    if tool == "relay_app_list":
        return out("app_list", "app")
    if tool == "relay_app_rollback":
        return out("app_rollback" if app else "app_push_", "app", app=app)
    if tool == "relay_app_update":
        return out("app_update" if app else "app_push_", "app", app=app)
    if tool == "relay_app_data_put":
        return out("app_data" if app else "app_push_", "app", app=app)
    if tool == "relay_app_open":
        return out("app_open" if app else "app_push_", "app", app=app)
    if tool == "relay_apps_layout":
        return out("apps_layout", "app")
    if tool in ("relay_hub_post", "relay_hub_update", "relay_hub_remove"):
        return out("hub", "hub")
    if tool == "relay_hub_list":
        return out("hub_list", "hub")
    if tool == "relay_home_widget_post":
        return out("home", "home")
    if tool == "relay_home_widget_update":
        return out("home_update", "home")
    if tool == "relay_home_widget_remove":
        return out("home_remove", "home")
    if tool == "relay_home_widget_list":
        return out("home_list", "home")
    if tool == "relay_geocode":
        return out("geocode", "home")
    if tool == "client_location":
        return out("location", "home")
    if tool == "relay_relevance":
        return out("relevance", "relevance")
    if tool in ("relay_widget_post", "relay_widget_update"):
        return out("widget", "widget")
    if tool == "relay_widget_state":
        return out("widget_state", "widget")
    if tool == "relay_message_send":
        return out("message_send", "widget")
    if tool in ("relay_widget_template", "relay_widget_templates"):
        kind = str(args.get("name") or args.get("template") or "")
        key = {"table": "template_table", "chart": "template_chart", "steps": "template_steps"}.get(kind, "template_")
        return out(key, "widget")
    if tool in ("relay_widget_snapshot", "relay_app_snapshot"):
        return out("snapshot", "snapshot")
    if tool == "relay_app_browse_debug":
        return out("debug", "debug")
    if tool == "relay_app_log":
        return out("app_log", "console")
    if tool == "relay_topic_title":
        return out("topic_title", "topic_title")
    # Agent control (agent_control.py).
    if tool in ("relay_settings_list", "relay_settings_get"):
        return out("settings_list", "settings")
    if tool == "relay_settings_set":
        setting = _q(str(args.get("id") or "").split(".")[-1].replace("_", " "), 40)
        return out("settings_set" if setting else "settings_set_", "settings", setting=setting)
    if tool == "relay_screen_current":
        return out("screen", "screen")
    if tool == "relay_agent_model":
        # The agent's own model (agent_models.py).
        return out("agent_model_set" if args.get("action") in ("set", "reset") else "agent_model", "settings")
    if tool == "relay_navigate":
        to = str(args.get("to") or "")
        where = {"ru": {"chat": "чат", "thread": "тред", "message": "сообщение", "profile": "профиль",
                        "settings": "настройки", "hub": "хаб", "apps": "приложения", "app": "приложение",
                        "browser": "страницу", "search": "поиск", "folder": "папку", "chats": "чаты",
                        "agent": "наш чат", "back": "прежний экран"},
                 "en": {}}.get(lang, {}).get(to, to.replace("_", " ") or "a screen")
        return out("navigate", "navigate", where=where)
    if tool == "relay_task_update":
        text = _clip(args.get("progress") or args.get("error") or "", TEXT_CHARS)
        if text:
            return "💬", text, False
        state = args.get("state")
        if state in ("done", "failed"):
            return out("task_done" if state == "done" else "task_failed", "app")
        return MERGE

    if tool == "web_search":
        query = _q(args.get("query") or "", 50)
        return out("search" if query else "search_", "search", query=query)
    if tool in ("web_extract", "web_fetch", "web_crawl"):
        urls = args.get("urls") or args.get("url") or ""
        first = urls[0] if isinstance(urls, list) and urls else urls
        site = site_of(first)
        return out("fetch" if site else "fetch_", "fetch", site=site)
    if tool == "terminal":
        command = str(args.get("command") or "")
        fetch = _TERMINAL_FETCH.search(command)
        if fetch and site_of(fetch.group(2)):
            return out("terminal_fetch", "terminal", site=site_of(fetch.group(2)))
        for pattern, key in ((_TERMINAL_INSTALL, "terminal_install"), (_TERMINAL_GIT, "terminal_git"),
                             (_TERMINAL_FILES, "terminal_files"), (_TERMINAL_SCRIPT, "terminal_script")):
            if pattern.search(command):
                return out(key, "terminal")
        return out("terminal", "terminal")
    if tool == "read_file":
        return out("read_file", "file", name=_base(args.get("path")) or "…")
    if tool == "write_file":
        return out("write_file", "write", name=_base(args.get("path")) or "…")
    if tool == "patch":
        return out("patch", "write", name=_base(args.get("path")) or "…")
    if tool == "search_files":
        return out("search_files", "file")
    if tool == "execute_code":
        return out("code", "code")
    if tool == "vision_analyze":
        return out("vision", "vision")
    if tool == "image_generate":
        return out("image", "image")
    if tool == "video_generate":
        return out("video", "video")
    if tool == "text_to_speech":
        return out("speech", "speech")
    if tool == "session_search":
        return out("recall", "recall")
    if tool == "skill_view":
        skill = _q(args.get("name") or "")
        return out("skill" if skill else "skill_", "skill", name=skill)
    if tool == "skills_list":
        return out("skills", "skill")
    if tool == "skill_manage":
        return out("skill_manage", "skill")
    if tool == "delegate_task":
        goal = _clip(args.get("goal") or "", 60)
        return out("delegate" if goal else "delegate_", "delegate", goal=goal)
    if tool in ("cronjob", "cronjob_manage", "cron"):
        return out("cron", "cron")
    if tool == "clarify":
        return out("clarify", "clarify")
    if tool == "memory":
        return out("memory", "memory")
    if tool in ("todo", "todo_list", "todo_write"):
        return out("todo", "todo")
    if tool in ("send_message", "send"):
        return out("send", "send")
    if tool.startswith("mcp_github_") or tool.startswith("github_"):
        rest = tool.split("github_", 1)[1]
        for verb, pair in _GITHUB_VERBS:
            if rest.startswith(verb):
                return _ICONS["github"], pair[0 if lang == "ru" else 1], False
        return out("github_", "github")
    if tool.startswith("mcp_"):
        parts = tool[4:].split("_", 1)
        if len(parts) == 2 and parts[1]:
            return out("mcp", "mcp", server=parts[0].capitalize())
    if tool == "computer_use":
        action = str(args.get("action") or "")
        app = _q(args.get("app") or "")
        if action in ("screenshot", "observe", "get_screen", "list_apps", "list_windows"):
            return out("computer_look", "computer")
        return out("computer_app" if app else "computer", "computer", app=app)
    if tool in ("process_manage", "read_terminal", "close_terminal", "read_window_below", "focus_pane"):
        return out("process", "terminal")
    if tool in ("desktop_preview", "drive_preview", "annotate_preview"):
        return out("preview", "snapshot")
    if tool == "desktop_project":
        return out("project", "file")
    if tool == "react_to_message":
        return out("react", "send")
    if tool == "session_title":
        return out("session_title", "topic_title")
    if tool in ("set_theme", "show_tip", "gui_tour", "setup_beat"):
        return out("ui", "generic")
    if tool == "x_search":
        query = _q(args.get("query") or "", 50)
        return out("x_search" if query else "x_search_", "search", query=query)
    if tool == "video_analyze":
        return out("video_look", "video")
    if tool in ("manage_connections", "manage_catalog", "allowlist"):
        return out("connections", "mcp")
    if tool == "secrets":
        return out("secrets", "mcp")
    if tool == "plugin_structured_output":
        return out("format", "write")
    service = _SERVICES.get(tool.split("_", 1)[0])
    if service:
        return out("service", "mcp", service=service)
    # Anything else (a tool this map does not know yet) is folded into the step before it: no line says nothing.
    return MERGE


# --------------------------------------------------------------------------------------------------------------------
# Page labels: index -> element text from the latest observation of the person's browser
# --------------------------------------------------------------------------------------------------------------------

_ELEMENT = re.compile(r"^\[(\d+)\]<([a-z]+)([^>]*)>(.*?)</[a-z]+>\s*$", re.M)
_ATTR = re.compile(r'(placeholder|hint)="([^"]*)"')
_TITLE = re.compile(r"^TITLE: (.*)$", re.M)


def page_labels(result: Any) -> tuple[dict[int, str], str] | None:
    """({index: label}, title) from a client_browser_* result (its ``page`` observation), None when it has none."""
    if isinstance(result, dict):
        text = result.get("text_summary") or result.get("content")
        if not isinstance(text, str):
            return None
        result = text
    if not isinstance(result, str) or '"page"' not in result:
        return None
    start = result.find("{")
    try:
        data = json.loads(result[start:]) if start >= 0 else None
    except ValueError:
        try:  # a multimodal summary: the JSON then a trailing note
            data = json.JSONDecoder().raw_decode(result[start:])[0]
        except ValueError:
            return None
    page = data.get("page") if isinstance(data, dict) else None
    if isinstance(page, dict):
        labels = {}
        for element in page.get("elements") or ():
            if not isinstance(element, dict) or type(element.get("index")) is not int:
                continue
            label = element.get("label") or element.get("placeholder")
            if isinstance(label, str) and label.strip():
                labels[element["index"]] = label.strip()
        title = page.get("title")
        return labels, title.strip() if isinstance(title, str) else ""
    if not isinstance(page, str):
        return None
    labels: dict[int, str] = {}
    for match in _ELEMENT.finditer(page):
        text = match.group(4).strip()
        if not text:
            attrs = dict(_ATTR.findall(match.group(3)))
            text = attrs.get("placeholder") or attrs.get("hint") or ""
        if text:
            labels[int(match.group(1))] = text.replace("\\n", " ")
    title = _TITLE.search(page)
    title_text = title.group(1).strip() if title else ""
    return labels, ("" if title_text == "(none)" else title_text)


# --------------------------------------------------------------------------------------------------------------------
# A turn's steps
# --------------------------------------------------------------------------------------------------------------------

def _plural_ru(n: int, one: str, few: str, many: str) -> str:
    if n % 10 == 1 and n % 100 != 11:
        return one
    if 2 <= n % 10 <= 4 and not 12 <= n % 100 <= 14:
        return few
    return many


def duration_text(seconds: float, lang: str) -> str:
    seconds = max(0, int(round(seconds)))
    if seconds < 60:
        return f"{seconds} с" if lang == "ru" else f"{seconds} s"
    minutes = int(round(seconds / 60.0))
    return f"{minutes} мин" if lang == "ru" else f"{minutes} min"


def summary_text(steps: int, seconds: float, lang: str, state: str = "done") -> str:
    """«✓ 14 шагов · 2 мин» / "✓ 14 steps · 2 min"; a failed or stopped turn says so."""
    if lang == "ru":
        count = f"{steps} {_plural_ru(steps, 'шаг', 'шага', 'шагов')}"
        mark = {"failed": "⚠️ Ошибка", "stopped": "■ Остановлено"}.get(state, "✓")
    else:
        count = f"{steps} step" + ("" if steps == 1 else "s")
        mark = {"failed": "⚠️ Failed", "stopped": "■ Stopped"}.get(state, "✓")
    return f"{mark} {count} · {duration_text(seconds, lang)}"


def _shorten_reasoning(text: str) -> str:
    """Short reasoning: the first sentence of a piece, at most 120 characters, redacted."""
    clean = re.sub(r"\s+", " ", _redact(str(text or ""))).strip()
    first = re.split(r"(?<=[.!?…])\s", clean, maxsplit=1)[0]
    return _clip(first, 120)


def _redact(text: str) -> str:
    try:
        from agent.redact import redact_sensitive_text  # type: ignore
        return redact_sensitive_text(text)
    except Exception:
        return text


_SECRET_ASSIGN = re.compile(r"(?i)\b(api[_-]?key|access[_-]?token|token|secret|password|passwd|pwd|cookie|session(?:id)?"
                            r"|authorization|bearer|пароль|токен)\b(\s*[:=]\s*|\s+)(\S+)")
_OPAQUE = re.compile(r"\b(?=[A-Za-z0-9_\-]*\d)[A-Za-z0-9_\-]{24,}\b")
_CARD = re.compile(r"\b(?:\d[ -]?){13,19}\b")
_EMAIL = re.compile(r"\b[\w.+-]+@[\w-]+\.[\w.-]+\b")


def _scrub(text: str) -> str:
    """For what goes to the summary model, after Hermes' redaction: credential assignments, long opaque tokens, card
    numbers and e-mail addresses become «…» (cheap, over-eager on purpose)."""
    text = _SECRET_ASSIGN.sub(lambda m: f"{m.group(1)}{m.group(2)}…", text)
    text = _OPAQUE.sub("…", text)
    text = _CARD.sub("…", text)
    return _EMAIL.sub("…", text)


def _detail(tool: str, preview: str | None, args: dict | None) -> str:
    """The technical line of a step (shown only expanded): the tool and Hermes' preview, never typed text."""
    if tool.endswith("browser_type"):
        index = (args or {}).get("index")
        return f"{tool}: [{index}]" if index is not None else tool
    return _clip(_redact(f"{tool}: {preview}" if preview else tool), DETAIL_CHARS)


class Turn:
    """The steps of one turn, fed from the agent's thread (progress events) and read from the event loop (posts)."""

    def __init__(self, lang: str = "en", reasoning: bool = True, after: str = "collapse",
                 now: Callable[[], float] = time.time, *, reasoning_mode: str | None = None,
                 summary_mode: str = "off", cadence: float = 10.0) -> None:
        self.id = uuid.uuid4().hex[:16]
        self.lang = lang
        # What the props carry of the model's reasoning (hidden | short | full); it is still read for the summary.
        self.reasoning_mode = reasoning_mode if reasoning_mode in REASONING_LEVELS else ("full" if reasoning else "hidden")
        self.summary_mode = summary_mode if summary_mode in SUMMARY_LEVELS else "off"
        self.cadence = max(3.0, float(cadence or 10.0))
        self.reasoning_on = self.reasoning_mode != "hidden" or self.summary_mode != "off"
        self.summaries: list[dict] = []
        self.activity = 0  # bumped by every new step or piece of reasoning: a summary needs something new
        self.summarized_activity = 0
        self.summarized_at = 0.0  # monotonic-free: turn time (s) of the last summary attempt
        self.summarized_reasoning = 0  # reasoning entries (by index) already in a summary window
        self.last_note_t = -1e9
        self.summary_live = False  # the newest summary still says what is going on (heads the line)
        self.metrics: Any = None
        self.options: dict = {}
        self.llm_busy = False
        self.llm_off = False  # the model tier gave up for this turn (budget, timeouts)
        self.llm_timeouts_in_a_row = 0
        self._typed: list[str] = []  # what the agent typed this turn: never in a summary window
        self.after = after if after in ("collapse", "remove") else "collapse"
        self._now = now
        self.started = now()
        self.finished: float | None = None
        self.state = "running"
        self.steps: list[dict] = []
        self.dropped = 0  # steps cut from the front to stay under MAX_STEPS
        self.reasoning: list[dict] = []
        self.lock = threading.RLock()
        self.version = 0  # bumped by every change: the side task writes when it moved
        self.labels: dict[int, str] = {}
        self.title = ""
        # Posts of this turn, in order: {"id", "start" (first step), "end" (None while open), "shown" (steps when
        # last written), "written" (version last written), "written_at", "closed_at", "final" (last patch landed)}.
        self.posts: list[dict] = []
        self.resolve_adapter: Callable[[], Any] = lambda: None
        self.session_key: str = ""
        self.can_post = True  # Hermes will post this turn's progress (a widget may wait for it)
        self.session_id: str = ""
        self.alock: Any = None  # asyncio.Lock, made on the event loop: Hermes' edits and ours never overlap

    # -- feeding ------------------------------------------------------------------------------------------------------

    def _t(self) -> float:
        return round(self._now() - self.started, 1)

    def _append(self, step: dict) -> None:
        last = self.steps[-1] if self.steps else None
        if (last is not None and last.get("_tool") == step.get("_tool") and last.get("text") == step.get("text")
                and last.get("kind") == step.get("kind")):
            # The same step again (a retry, a second scroll): one line, counted.
            last["n"] = int(last.get("n", 1)) + 1
            last.pop("dur", None)
            self.version += 1
            return
        self.steps.append(step)
        self.version += 1
        if len(self.steps) > MAX_STEPS:
            cut = len(self.steps) - MAX_STEPS
            del self.steps[:cut]
            self.dropped += cut
            for post in self.posts:
                for key in ("start", "end", "shown"):
                    if post.get(key) is not None:
                        post[key] = max(0, post[key] - cut)
            for entry in self.reasoning:
                entry["at"] = max(0, entry["at"] - cut)

    def tool_started(self, tool: str, preview: str | None, args: dict | None) -> None:
        with self.lock:
            icon, text, quiet = phrase(tool, args, self.lang, self.labels, self.title)
            if not text:
                # A step with nothing to say (a tool the map does not know): folded into the step before it, which
                # counts it; the first step of a turn reads «Начинаю работу».
                previous = next((s for s in reversed(self.steps) if s.get("kind") == "tool"), None)
                if previous is not None:
                    previous["m"] = int(previous.get("m", 0)) + 1
                    self.version += 1
                    return
                icon, text = _ICONS["generic"], _say("start", self.lang)
                quiet = True
            note = icon == "💬"  # the agent's own words (relay_task_update, a browser call's ``say``)
            step = {"icon": icon, "text": text, "detail": _detail(tool, preview, args),
                    "kind": "note" if note else "tool", "t": self._t(), "_tool": tool}
            # For the summary window: the element's label, a pressed key or a template's name, never typed text.
            label = ""
            try:
                label = str(self.labels.get(int((args or {}).get("index")), "")) if (args or {}).get("index") is not None else ""
            except (TypeError, ValueError):
                label = ""
            step["_label"] = _clip(label, 60)
            step["_key"] = _clip(str((args or {}).get("key") or (args or {}).get("name") or ""), 30)
            step["_typed"] = tool.endswith("browser_type")
            if step["_typed"]:
                typed = str((args or {}).get("text") or "").strip()
                if len(typed) >= 3 and typed not in self._typed:
                    self._typed = (self._typed + [typed])[-20:]
            self.activity += 1
            if note:
                self.last_note_t = step["t"]
            if note and tool != "relay_task_update":
                step["kind"] = "tool"  # a browser step in the agent's words still counts as a step
                step["said"] = True
            if quiet:
                step["quiet"] = True
            self._append(step)

    def tool_completed(self, tool: str, duration: Any = None, is_error: Any = False, result: Any = None) -> None:
        with self.lock:
            for step in reversed(self.steps):
                if step.get("_tool") == tool and "dur" not in step:
                    try:
                        step["dur"] = round(float(duration), 1)
                    except (TypeError, ValueError):
                        step["dur"] = round(self._t() - step.get("t", 0), 1)
                    if is_error:
                        step["err"] = True
                    self.version += 1
                    break
            if tool.startswith("client_browser_") and result is not None:
                parsed = page_labels(result)
                if parsed is not None:
                    self.labels, self.title = parsed[0], parsed[1] or self.title

    def note(self, text: str) -> None:
        text = _clip(text, TEXT_CHARS)
        if text:
            with self.lock:
                self._append({"icon": "💬", "text": text, "kind": "note", "t": self._t(), "_tool": "note"})
                self.last_note_t = self._t()

    def reasoning_available(self, text: str | None, append: bool = False) -> None:
        """A piece of the model's reasoning: a whole summary (``reasoning.available``), or a streamed delta
        (``append``: joined to the entry of the same step)."""
        if not self.reasoning_on or not text or (not append and not str(text).strip()):
            return
        with self.lock:
            at = len(self.steps)
            self.activity += 1
            if append and self.reasoning and self.reasoning[-1]["at"] == at:
                entry = self.reasoning[-1]
                entry["text"] = (entry["text"] + str(text))[: REASONING_CHARS * 2]
            else:
                self.reasoning.append({"t": self._t(), "text": str(text), "at": at})
                if len(self.reasoning) > MAX_REASONING:
                    cut = len(self.reasoning) - MAX_REASONING
                    del self.reasoning[:cut]
                    self.summarized_reasoning = max(0, self.summarized_reasoning - cut)

    # -- the live summary (progress_summary.py) -----------------------------------------------------------------------

    def summary_due(self) -> bool:
        """A summary now? Live summary on, the turn running, ``cadence`` seconds since the last one, something new
        since, and no fresher narration of the agent's own."""
        with self.lock:
            if self.summary_mode == "off" or self.finished is not None or not self.steps:
                return False
            now = self._t()
            if now - self.summarized_at < self.cadence or self.activity == self.summarized_activity:
                return False
            return now - self.last_note_t >= NARRATION_FRESH_S

    def summary_window(self) -> Any:
        """The recent steps (plain words, typed text withheld) and the reasoning since the last summary, redacted."""
        from .progress_summary import Window, WindowStep
        with self.lock:
            steps = []
            for s in self.steps[-4:]:
                text = s.get("text", "")
                if s.get("_typed"):
                    text = _say("type_", self.lang)
                steps.append(WindowStep(tool=s.get("_tool", ""), text=_scrub(text), label=s.get("_label", ""),
                                        key=s.get("_key", ""), error=bool(s.get("err"))))
            fresh = self.reasoning[self.summarized_reasoning:]
            reasoning = " ".join(r["text"] for r in fresh)
            for typed in self._typed:
                reasoning = reasoning.replace(typed, "…")
            reasoning = _scrub(_redact(reasoning))[-800:]
            # Only new work counts: housekeeping alone (a skill read, a tool search) is no reason to say something.
            self.summarized_at = self._t()
            self.summarized_activity = self.activity
            self.summarized_reasoning = len(self.reasoning)
            return Window(steps=steps, reasoning=reasoning, lang=self.lang)

    def add_summary(self, text: str, icon: str, src: str, why: str) -> None:
        with self.lock:
            if self.finished is not None or not text:
                return
            self.summary_live = True
            if self.summaries and self.summaries[-1]["text"] == text:
                self.summaries[-1]["t"] = self._t()  # still true: keep it heading the line
            else:
                self.summaries.append({"t": self._t(), "text": text, "icon": icon, "src": src, "why": why})
                if len(self.summaries) > MAX_SUMMARIES:
                    del self.summaries[: len(self.summaries) - MAX_SUMMARIES]
            self.version += 1

    def summary_unsure(self) -> None:
        """A summary attempt found nothing to say (rules unsure, no model): the line falls back to the step."""
        with self.lock:
            if self.summary_live:
                self.summary_live = False
                self.version += 1

    def _summary_head(self, head: dict | None) -> dict | None:
        """The newest summary heads the line until another replaces it or an attempt comes back unsure; the agent's
        own words (a narration the headline still holds) always win."""
        if not self.summaries or not self.summary_live or self.summary_mode == "off" or self.finished is not None:
            return head
        if head is not None and (head.get("kind") == "note" or head.get("said")):
            return head
        latest = self.summaries[-1]
        if self.last_note_t > latest["t"]:
            return head
        return latest

    def finish(self, state: str = "done") -> None:
        with self.lock:
            if self.finished is None:
                self.finished = self._now()
                self.state = state if state in ("done", "failed", "stopped") else "done"
                self.version += 1

    # -- reading ------------------------------------------------------------------------------------------------------

    @staticmethod
    def _headline(steps: list[dict]) -> dict | None:
        """The current step: the newest narration while at most NARRATION_HOLD non-quiet tool steps followed it,
        else the newest non-quiet step, else the newest step."""
        louder = 0
        for step in reversed(steps):
            if step.get("kind") == "note":
                if louder <= NARRATION_HOLD:
                    return step
                break
            if not step.get("quiet"):
                louder += 1
        for step in reversed(steps):
            if not step.get("quiet"):
                return step
        return steps[-1] if steps else None

    def _segment(self, post: dict | None) -> tuple[list[dict], int]:
        if post is None:
            return list(self.steps), 0
        end = post.get("end")
        start = min(post["start"], len(self.steps))
        return list(self.steps[start: end if end is not None else len(self.steps)]), start

    def _ends_turn(self, post: dict | None) -> bool:
        """Whether this post's state is the turn's: no post (the whole turn), one being created, the open one, or
        the last one once the turn ended."""
        if post is None or post.get("draft"):
            return True
        if self.finished is not None and self.posts and post is self.posts[-1]:
            return True
        return post.get("end") is None

    def segment_state(self, post: dict | None) -> str:
        return self.state if self._ends_turn(post) else "done"

    def props(self, post: dict | None = None, full: bool = False) -> dict:
        """The ``relay_progress`` value for one post (its own segment). ``full``: with each step's technical detail
        and the reasoning (a post's last patch); otherwise the light form edits carry."""
        with self.lock:
            steps, start = self._segment(post)
            state = self.segment_state(post)
            if state == "running":
                finished = None
            elif self._ends_turn(post):
                finished = self.finished
            else:
                finished = post.get("closed_at") if post is not None else None
            seg_started = self.started + (steps[0]["t"] if (post is not None and start and steps) else 0)
            head = self._headline(steps)
            if self._ends_turn(post) and state == "running":
                head = self._summary_head(head)
            if post is not None and post.get("draft"):
                seg = len(self.posts) + 1
            elif post in self.posts:
                seg = self.posts.index(post) + 1
            else:
                seg = 1
            out: dict[str, Any] = {
                "v": VERSION, "id": self.id, "seg": seg, "state": state, "lang": self.lang, "after": self.after,
                "started": int(seg_started * 1000), "updated": int(self._now() * 1000),
            }
            shown = []
            for step in steps:
                item = {k: v for k, v in step.items() if not k.startswith("_") and (full or k != "detail")}
                shown.append(item)
            out["steps"] = shown
            if head is not None:
                out["current"] = {"icon": head.get("icon", "⚙️"), "text": head.get("text", "")}
            if seg == 1 and self.dropped:
                out["dropped"] = self.dropped
            if finished is not None:
                out["finished"] = int(finished * 1000)
                count = sum(int(s.get("n", 1)) + int(s.get("m", 0)) for s in steps if s.get("kind") == "tool")
                out["summary"] = summary_text(count, max(0.0, finished - seg_started), self.lang, state)
            lo, hi = start, start + len(steps)
            if full and self.reasoning_mode != "hidden" and self.reasoning:
                mine = [{"t": r["t"], "text": _shorten_reasoning(r["text"]) if self.reasoning_mode == "short"
                         else _clip(r["text"], REASONING_CHARS)} for r in self.reasoning
                        if post is None or lo <= r["at"] <= hi]
                mine = [r for r in mine if r["text"]]
                if mine:
                    out["reasoning"] = mine
                    out["reasoning_mode"] = self.reasoning_mode
            if self.summaries:
                t_lo = steps[0]["t"] if steps and post is not None and start else 0.0
                lane = [{k: v for k, v in s.items()} for s in self.summaries if s["t"] >= t_lo]
                if lane:
                    out["summaries"] = lane
            return out

    def post_for(self, message_id: str) -> dict | None:
        for post in self.posts:
            if post["id"] == message_id:
                return post
        return None

    def open_post(self) -> dict | None:
        with self.lock:
            return self.posts[-1] if self.posts and self.posts[-1].get("end") is None else None

    def close_open(self) -> dict | None:
        """The open post's segment ends here (Hermes started a new bubble). Returns it, or None."""
        with self.lock:
            post = self.open_post()
            if post is not None:
                post["end"] = min(post.get("shown", len(self.steps)), len(self.steps))
                post["closed_at"] = self._now()
                self.version += 1
            return post

    def draft(self) -> dict:
        """A post about to be created: it starts after what the previous one showed, and holds at least the newest
        step (an overflow roll right after an edit that showed everything)."""
        with self.lock:
            last = self.posts[-1] if self.posts else None
            if last is None:
                start = 0
            elif last.get("end") is not None:
                start = last["end"]
            else:
                start = last.get("shown", len(self.steps))
            if self.steps and start >= len(self.steps):
                start = len(self.steps) - 1
            return {"id": "", "start": max(0, start), "end": None, "draft": True}

    def add_post(self, draft: dict, message_id: str) -> None:
        with self.lock:
            post = {"id": message_id, "start": draft["start"], "end": None, "shown": len(self.steps),
                    "written": self.signature(), "written_at": self._now()}
            self.posts.append(post)

    def signature(self) -> tuple:
        """What a running line shows: the steps, their repeats and errors, and the headline (durations aside, so a
        finished tool alone is no reason to write)."""
        with self.lock:
            head = self._summary_head(self._headline(self.steps))
            return (len(self.steps), self.dropped, tuple((s.get("text"), s.get("n", 1), bool(s.get("err"))) for s in self.steps[-3:]),
                    head.get("text") if head else None)

    def mark_written(self, post: dict, shown: bool = True) -> None:
        with self.lock:
            if shown:
                post["shown"] = len(self.steps)
            post["written"] = self.signature()
            post["written_at"] = self._now()


# --------------------------------------------------------------------------------------------------------------------
# The shared registry and the frozen wrappers
# --------------------------------------------------------------------------------------------------------------------

# Frozen layout: lock, entries (profile -> entry), originals ({(class, name): (function, defined_on_class)}), wrappers
# ({(class, name): wrapper}), api (ContextVar: the active override of the adapter's next request).
_STATE = "_relay_browser_progress_state_v1"


def session_lang(session_key: str) -> str | None:
    """The language of a session's conversation ("ru" or "en") as the progress line detected it, None when unknown:
    the device words its browser chrome in it (docs/relay-browser-v2.md, D1)."""
    if not session_key:
        return None
    try:
        state = _state()
        for entry in tuple(state.entries.values()):
            forced = entry.lang if entry.lang in ("ru", "en") else None
            with entry._lock:
                lang = entry._langs.get(session_key)
            if lang or forced:
                return lang or forced
    except Exception:
        return None
    return None


def wait_for_progress_post(session_key: str, timeout: float = 2.5, poll: float = 0.1) -> bool:
    """Before a tool posts into the chat (a widget), wait briefly for the turn's progress post: Hermes creates it at
    its next flush (up to 1.5 s after the first step), so a widget posted at once landed above it and the block
    «✓ N шагов» sat between the answer and its closing text (QA 2026-12-14). True when there is nothing to wait for or
    the post is up; False after `timeout` (the tool posts anyway)."""
    if not session_key:
        return True
    deadline = time.monotonic() + max(0.0, timeout)
    while True:
        waiting = False
        try:
            state = _state()
            for entry in tuple(state.entries.values()):
                running = getattr(entry, "_running", None)
                if not running:
                    continue
                with entry._lock:
                    turn = running.get(session_key)
                if turn is not None and turn.can_post and turn.finished is None and turn.steps and not turn.posts:
                    waiting = True
        except Exception:
            return True
        if not waiting:
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(poll)


def _state() -> types.ModuleType:
    state = sys.modules.get(_STATE)
    if state is None:
        fresh = types.ModuleType(_STATE, "relay_browser agent progress: the wrappers' registry, shared by profiles")
        fresh.lock = threading.Lock()
        fresh.entries = {}
        fresh.originals = {}
        fresh.wrappers = {}
        fresh.api = contextvars.ContextVar("relay_progress_api", default=None)
        state = sys.modules.setdefault(_STATE, fresh)
    return state


def _pick(state: types.ModuleType, runner: Any) -> Any:
    for entry in tuple(state.entries.values()):
        try:
            if entry.claims(runner):
                return entry
        except Exception:
            logging.getLogger(__name__).debug("relay_progress: claim failed", exc_info=True)
    return None


def _make_wrapper(state: types.ModuleType, name: str, original: Callable) -> Callable:
    """One wrapper. Frozen: whichever copy installs it serves every copy's entries. Each one calls the entry with the
    original and the call's own arguments; with no entry (or a failing one, for the hooks that only observe) the call
    is Hermes' own."""
    log = logging.getLogger(__name__)
    if name == "_api":
        async def _api(self, *args, **kwargs):
            override = state.api.get()
            if override is None:
                return await original(self, *args, **kwargs)
            return await override(original, self, *args, **kwargs)
        wrapper = _api
    elif name in ("progress_callback", "_reset_progress_bubble"):
        def observe(self, *args, **kwargs):
            try:
                entry = _pick(state, self)
                if entry is not None:
                    entry.observe(name, self, args, kwargs)
            except Exception:
                log.debug("relay_progress: %s failed", name, exc_info=True)
            return original(self, *args, **kwargs)
        wrapper = observe
    elif name == "_should_emit_long_running_notification":
        def gate(self, *args, **kwargs):
            try:
                for entry in tuple(state.entries.values()):
                    if entry.hold_heartbeat(self, args, kwargs):
                        return False
            except Exception:
                log.debug("relay_progress: heartbeat gate failed", exc_info=True)
            return original(self, *args, **kwargs)
        wrapper = gate
    else:
        async def around(self, *args, **kwargs):
            entry = _pick(state, self)
            if entry is None:
                return await original(self, *args, **kwargs)
            return await entry.around(name, original, self, args, kwargs)
        wrapper = around
    functools.update_wrapper(wrapper, original)
    return wrapper


def _install_attr(state: types.ModuleType, cls: type, name: str) -> None:
    """Wrap ``cls.name`` (under state.lock) unless our wrapper is already there."""
    current = getattr(cls, name)
    if state.wrappers.get((cls, name)) is not None:
        # Ours is still in the chain (directly, or under something that wrapped it since): wrapping again would run
        # every hook twice.
        return
    state.originals[(cls, name)] = (current, name in cls.__dict__)
    wrapper = _make_wrapper(state, name, current)
    state.wrappers[(cls, name)] = wrapper
    setattr(cls, name, wrapper)


def wrap_adapter_class(cls: type) -> bool:
    """Wrap ``cls._api`` once (a Mattermost adapter class first seen sending progress)."""
    state = _state()
    with state.lock:
        if not callable(getattr(cls, "_api", None)):
            return False
        _install_attr(state, cls, "_api")
        return True


TURN_METHODS = ("progress_callback", "_send_progress_text", "_edit_progress_message", "send_progress_messages",
                "_reset_progress_bubble")


def _targets() -> list[tuple[type, str]]:
    targets: list[tuple[type, str]] = []
    try:
        from gateway.run_turn_runner import TurnRunner  # type: ignore
        for name in TURN_METHODS:
            targets.append((TurnRunner, name))
    except Exception as e:
        logger.info("relay_browser: agent progress unavailable outside a Hermes gateway (%s)", e)
        return []
    try:
        from gateway.run import GatewayRunner  # type: ignore
        targets.append((GatewayRunner, "_should_emit_long_running_notification"))
    except Exception:
        pass
    return targets


def install(profile: str, entry: Any, targets: list[tuple[type, str]] | None = None) -> Callable[[], None] | None:
    """Serve ``profile``'s Mattermost turns with ``entry``; returns the uninstaller, None when Hermes has nothing to
    wrap."""
    targets = _targets() if targets is None else targets
    if not targets:
        return None
    state = _state()
    with state.lock:
        missing = [name for cls, name in targets if not callable(getattr(cls, name, None))]
        if missing:
            logger.warning("relay_browser: agent progress unavailable: Hermes has no %s", ", ".join(missing))
            return None
        for cls, name in targets:
            _install_attr(state, cls, name)
        state.entries[profile] = entry
    logger.info("relay_browser: agent progress on for profile %s", profile)

    def uninstall() -> None:
        with state.lock:
            if state.entries.get(profile) is entry:
                del state.entries[profile]
            if state.entries:
                return
            for key, (original, owned) in list(state.originals.items()):
                cls, name = key
                # Only our own wrapper comes off: something that wrapped it since keeps working (with no entry ours is
                # a pass-through).
                if cls.__dict__.get(name) is state.wrappers.get(key):
                    if owned:
                        setattr(cls, name, original)
                    else:
                        delattr(cls, name)
                    state.originals.pop(key, None)
                    state.wrappers.pop(key, None)

    return uninstall


# --------------------------------------------------------------------------------------------------------------------
# This copy's entry
# --------------------------------------------------------------------------------------------------------------------

def _on(value: str, default: bool) -> bool:
    value = (value or "").strip().lower()
    if not value:
        return default
    return value not in ("off", "0", "false", "no", "disabled")


def _is_mattermost(adapter: Any) -> bool:
    platform = getattr(adapter, "platform", None)
    return str(getattr(platform, "value", platform) or "").lower() == "mattermost"


def parse_prefs(value: Any) -> dict | None:
    """The person's options from ``props.relay_progress_prefs`` (an object, or that object as JSON), normalized; None
    when there are none."""
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except ValueError:
            return None
    if not isinstance(value, dict):
        return None
    out: dict[str, Any] = {}
    summary = str(value.get("summary") or "").lower()
    out["summary"] = summary if summary in SUMMARY_LEVELS else "off"
    try:
        cadence = float(value.get("cadence") or 10)
    except (TypeError, ValueError):
        cadence = 10.0
    out["cadence"] = 5.0 if cadence <= 7.5 else 10.0
    reasoning = str(value.get("reasoning") or "").lower()
    out["reasoning"] = reasoning if reasoning in REASONING_LEVELS else "hidden"
    try:
        out["at"] = int(value.get("at") or 0)  # when the person changed them (ms): the newest change wins
    except (TypeError, ValueError):
        out["at"] = 0
    return out


class PrefsStore:
    """The newest options each person sent (by Mattermost user id), kept in memory and in the profile's
    ``relay_browser/progress_prefs.json`` so a restart keeps them."""

    MAX = 500

    def __init__(self, path: Any = None) -> None:
        self.path = path
        self._lock = threading.Lock()
        self._prefs: dict[str, dict] = {}
        try:
            if path is not None and path.exists():
                data = json.loads(path.read_text())
                if isinstance(data, dict):
                    self._prefs = {str(k): v for k, v in data.items() if isinstance(v, dict)}
        except Exception:
            logger.debug("relay_progress: reading %s failed", path, exc_info=True)

    def get(self, user_id: str) -> dict | None:
        with self._lock:
            found = self._prefs.get(str(user_id or ""))
            return dict(found) if found else None

    def set(self, user_id: str, prefs: dict) -> bool:
        if not user_id:
            return False
        with self._lock:
            known = self._prefs.get(user_id)
            if known == prefs:
                return False
            if known is not None and int(known.get("at") or 0) > int(prefs.get("at") or 0):
                return False  # an older choice (another device that was not changed since)
            self._prefs.pop(user_id, None)
            self._prefs[user_id] = dict(prefs)
            while len(self._prefs) > self.MAX:
                self._prefs.pop(next(iter(self._prefs)))
            snapshot = dict(self._prefs)
        try:
            if self.path is not None:
                self.path.parent.mkdir(parents=True, exist_ok=True)
                tmp = self.path.with_suffix(".tmp")
                tmp.write_text(json.dumps(snapshot))
                tmp.replace(self.path)
        except Exception:
            logger.debug("relay_progress: writing %s failed", self.path, exc_info=True)
        return True


_LEVEL_ORDER = {"off": 0, "hidden": 0, "rules": 1, "short": 1, "llm": 2, "full": 2}


def effective(person: str, cap: str, levels: tuple[str, ...]) -> str:
    """The lower of the person's choice and the bot's cap."""
    p, c = _LEVEL_ORDER.get(person, 0), _LEVEL_ORDER.get(cap, 0)
    return levels[min(p, c)]


_TURN_ATTR = "_relay_progress_turn"
_CLAIMS = "_relay_progress_claims"


def _arg(args: tuple, kwargs: dict, index: int, name: str, default: Any = None) -> Any:
    if len(args) > index:
        return args[index]
    return kwargs.get(name, default)


class Entry:
    """One profile's agent progress: claims its Mattermost turns and decorates their progress posts."""

    def __init__(self, profile: str, *, reasoning: bool = True, after: str = "collapse", heartbeat: str = "fold",
                 lang: str = "auto", profile_of: Callable[[Any], str] | None = None,
                 uses_relay: Callable[[str], bool] | None = None, summary_cap: str = "rules",
                 reasoning_cap: str | None = None, min_cadence: float = 5.0, prefs: PrefsStore | None = None,
                 classifier: Any = None, summarizer: Any = None) -> None:
        self.profile = profile
        self.reasoning = reasoning
        # The bot's caps (kill switches): a person's choice never goes above them.
        self.summary_cap = summary_cap if summary_cap in SUMMARY_LEVELS else "off"
        self.reasoning_cap = reasoning_cap if reasoning_cap in REASONING_LEVELS else ("full" if reasoning else "hidden")
        self.min_cadence = max(3.0, float(min_cadence))
        self.prefs = prefs or PrefsStore()
        if classifier is None:
            from .progress_summary import RulesClassifier
            classifier = RulesClassifier()
        self.classifier = classifier
        self.summarizer = summarizer  # tier 2 (ModelSummarizer), None when the plugin has no ctx.llm
        self.after = after
        self.heartbeat = heartbeat
        self.lang = lang
        self._profile_of = profile_of
        self._uses_relay = uses_relay
        self._lock = threading.Lock()
        self._turn_lock = threading.Lock()
        self._langs: dict[str, str] = {}
        self._labels: dict[str, tuple[dict, str]] = {}
        self._live: dict[str, Turn] = {}  # session_key -> the turn whose progress post is up
        self._by_session_id: dict[str, Turn] = {}  # session_id -> the running turn (streamed reasoning)
        self._running: dict[str, Turn] = {}  # session_key -> the running turn, with or without its post yet
        self._tasks: set = set()

    log_path: Any = None
    LOG_MAX_BYTES = 2_000_000

    def _log_turn(self, turn: Turn, state: str) -> None:
        """One line per turn in ``<profile>/relay_browser/progress.jsonl`` for the playtest: the options in effect,
        the classifier's and the model's counts and latency, and the summaries shown."""
        if self.log_path is None:
            return
        options = turn.options or {}
        entry = {
            "at": int(time.time()), "turn": turn.id, "profile": self.profile, "person": options.get("user", "")[:8],
            "state": state, "steps": len(turn.steps), "seconds": round((turn.finished or turn.started) - turn.started, 1),
            "summary": turn.summary_mode, "cadence": turn.cadence, "reasoning": turn.reasoning_mode,
            "caps": {"summary": self.summary_cap, "reasoning": self.reasoning_cap}, "person_set": bool(options.get("person")),
            "metrics": turn.metrics.as_dict() if turn.metrics is not None else None,
            "summaries": [{"t": s["t"], "text": s["text"], "src": s["src"]} for s in turn.summaries],
        }
        try:
            self.log_path.parent.mkdir(parents=True, exist_ok=True)
            if self.log_path.exists() and self.log_path.stat().st_size > self.LOG_MAX_BYTES:
                self.log_path.replace(self.log_path.with_suffix(".jsonl.1"))
            with open(self.log_path, "a") as f:
                f.write(json.dumps(entry, ensure_ascii=False) + "\n")
        except Exception:
            logger.debug("relay_progress: writing %s failed", self.log_path, exc_info=True)

    # -- the person's options -----------------------------------------------------------------------------------------

    def options_for(self, user_id: str) -> dict:
        """The options a turn runs with: the person's last choice (Relay sends it on their posts), capped by the bot."""
        person = self.prefs.get(user_id) or {}
        return {
            "summary": effective(person.get("summary", "off"), self.summary_cap, SUMMARY_LEVELS),
            "reasoning": effective(person.get("reasoning", "hidden"), self.reasoning_cap, REASONING_LEVELS),
            "cadence": max(self.min_cadence, float(person.get("cadence") or 10.0)),
            "person": person or None,
            "user": user_id,
        }

    def on_dispatch(self, event: Any = None, **_kw) -> None:
        """``pre_gateway_dispatch``: a post that carries the person's options updates them (from the next turn)."""
        try:
            post = getattr(event, "raw_message", None)
            if not isinstance(post, dict):
                return
            prefs = parse_prefs((post.get("props") or {}).get(PREFS_KEY))
            if prefs is not None and self.prefs.set(str(post.get("user_id") or ""), prefs):
                logger.info("relay_browser: progress options of %s: %s", str(post.get("user_id") or "")[:8], prefs)
        except Exception:
            logger.debug("relay_progress: reading a post's options failed", exc_info=True)
        return None

    # -- the live summary (the side task) -------------------------------------------------------------------------------

    async def _summarize(self, turn: Turn) -> None:
        """One summary if one is due: the rules first, the model when they say ``other`` and the person chose it."""
        from .progress_summary import text_for
        if not turn.summary_due():
            return
        window = turn.summary_window()
        verdict = self.classifier.classify(window)
        metrics = turn.metrics
        if not verdict.is_other:
            metrics.rules_hits += 1
            icon, text = text_for(verdict.key, turn.lang)
            turn.add_summary(text, "💭" if verdict.why == "reasoning" else icon, "rules", verdict.why)
            metrics.summaries += 1
            return
        metrics.rules_misses += 1
        if turn.summary_mode != "llm" or self.summarizer is None or turn.llm_off:
            turn.summary_unsure()
            return
        if turn.llm_busy:
            return
        if metrics.llm_calls >= MAX_LLM_CALLS:
            turn.llm_off = True
            turn.summary_unsure()
            return
        turn.llm_busy = True
        self._spawn(self._ask_model(turn, window))

    async def _ask_model(self, turn: Turn, window: Any) -> None:
        metrics = turn.metrics
        started = time.monotonic()
        called = True
        try:
            metrics.llm_calls += 1
            result = await self.summarizer.summarize(window)
            turn.llm_timeouts_in_a_row = 0
            metrics.llm_tokens_in += result.tokens_in
            metrics.llm_tokens_out += result.tokens_out
            if result.text:
                metrics.llm_ok += 1
                metrics.summaries += 1
                turn.add_summary(result.text, "💭" if window.reasoning else "✨", "llm",
                                 "reasoning" if window.reasoning else "tools")
            else:
                metrics.llm_failures += 1
        except asyncio.TimeoutError:
            # The line stays as it was; two in a row and the model is left alone for this turn.
            metrics.llm_timeouts += 1
            turn.llm_timeouts_in_a_row += 1
            if turn.llm_timeouts_in_a_row >= MAX_LLM_TIMEOUTS_IN_A_ROW:
                turn.llm_off = True
        except asyncio.CancelledError:
            raise
        except RuntimeError as e:
            # Too many calls still running (abandoned ones count): skipped, not a call.
            called = False
            metrics.llm_calls -= 1
            metrics.llm_skipped += 1
            logger.debug("relay_progress: summary skipped: %s", e)
        except Exception as e:
            metrics.llm_failures += 1
            logger.debug("relay_progress: summary model call failed: %s", e)
        finally:
            if called:
                metrics.llm_ms.append(int((time.monotonic() - started) * 1000))
            turn.llm_busy = False

    # -- which turns --------------------------------------------------------------------------------------------------

    def claims(self, runner: Any) -> bool:
        ctx = getattr(runner, "_ctx", None)
        if ctx is None:
            return False
        claims = getattr(ctx, _CLAIMS, None)
        if claims is None:
            claims = {}
            setattr(ctx, _CLAIMS, claims)
        known = claims.get(self.profile)
        if known is not None:
            return known
        mine = False
        try:
            adapter = runner._runner._delivery_adapter_for(ctx.source)
            if adapter is not None and _is_mattermost(adapter):
                owner = self._profile_of(adapter) if self._profile_of else self.profile
                mine = owner == self.profile
            if mine and self._uses_relay is not None:
                person = str(getattr(ctx.source, "user_id", "") or "")
                mine = self._uses_relay(person)
        except Exception:
            mine = False
        claims[self.profile] = mine
        return mine

    def turn(self, runner: Any) -> Turn:
        ctx = runner._ctx
        turn = getattr(ctx, _TURN_ATTR, None)
        if turn is not None:
            return turn
        with self._turn_lock:  # parallel tool calls report from several threads at once
            return self._make_turn(runner, ctx)

    def turn_lang(self, key: str, chat: str, message: Any) -> str:
        """The language of a turn: its message's, else the session's, else the chat's (a reply that opens a new
        topic in a Russian DM is a new session key, vitalik review 2026-12-21), else English. A short Latin message
        keeps a known Russian language (keeps_lang)."""
        detected = detect_lang(message)
        chat_key = "chat:" + chat if chat else ""
        with self._lock:
            known = self._langs.get(key) or (self._langs.get(chat_key) if chat_key else None)
            lang = keeps_lang(message, known, detected)
            if lang:
                self._langs[key] = lang
                if chat_key:
                    self._langs[chat_key] = lang
                while len(self._langs) > _LANG_SESSIONS:
                    self._langs.pop(next(iter(self._langs)))
                return lang
            return known or "en"

    def _make_turn(self, runner: Any, ctx: Any) -> Turn:
        turn = getattr(ctx, _TURN_ATTR, None)
        if turn is None:
            key = str(getattr(ctx, "session_key", "") or "")
            lang = self.lang if self.lang in ("ru", "en") else None
            if lang is None:
                chat = str(getattr(getattr(ctx, "source", None), "chat_id", "") or "")
                lang = self.turn_lang(key, chat, getattr(ctx, "message", None))
            options = self.options_for(str(getattr(getattr(ctx, "source", None), "user_id", "") or ""))
            turn = Turn(lang=lang, after=self.after, reasoning_mode=options["reasoning"],
                        summary_mode=options["summary"], cadence=options["cadence"])
            from .progress_summary import Metrics
            turn.metrics = Metrics()
            turn.options = options
            turn.session_key = key
            turn.session_id = str(getattr(ctx, "session_id", "") or "")
            # Hermes posts progress only with a queue (display.tool_progress on): otherwise a widget never waits.
            turn.can_post = getattr(ctx, "progress_queue", None) is not None
            source = getattr(ctx, "source", None)
            gateway = getattr(runner, "_runner", None)

            def resolve() -> Any:
                try:
                    return gateway._delivery_adapter_for(source)
                except Exception:
                    return None
            turn.resolve_adapter = resolve
            with self._lock:
                known = self._labels.get(key)
            if known:
                turn.labels, turn.title = dict(known[0]), known[1]
            setattr(ctx, _TURN_ATTR, turn)
            if key:
                with self._lock:
                    self._running[key] = turn
                    while len(self._running) > _LABEL_SESSIONS:
                        self._running.pop(next(iter(self._running)))
        return turn

    def _remember_labels(self, turn: Turn) -> None:
        with self._lock:
            self._labels[turn.session_key] = (dict(turn.labels), turn.title)
            while len(self._labels) > _LABEL_SESSIONS:
                self._labels.pop(next(iter(self._labels)))

    # -- events (the agent's thread) ----------------------------------------------------------------------------------

    def observe(self, name: str, runner: Any, args: tuple, kwargs: dict) -> None:
        if name == "_reset_progress_bubble":
            self._on_reset(runner)
            return
        event = _arg(args, kwargs, 0, "event_type")
        tool = _arg(args, kwargs, 1, "tool_name")
        preview = _arg(args, kwargs, 2, "preview")
        tool_args = _arg(args, kwargs, 3, "args")
        if event == "reasoning.available":
            self.turn(runner).reasoning_available(preview)
            return
        if not tool or tool == "_thinking" or event not in ("tool.started", "tool.completed"):
            return
        turn = self.turn(runner)
        if event == "tool.started":
            turn.tool_started(str(tool), preview, tool_args if isinstance(tool_args, dict) else None)
        else:
            turn.tool_completed(str(tool), kwargs.get("duration"), kwargs.get("is_error"), kwargs.get("result"))
            if str(tool).startswith("client_browser_"):
                self._remember_labels(turn)

    def reasoning_delta(self, session_id: str, delta: str) -> None:
        """``on_stream_delta`` with ``kind="reasoning"`` (only when config.yaml opts plugins in)."""
        with self._lock:
            turn = self._by_session_id.get(str(session_id or ""))
        if turn is not None and turn.finished is None:
            turn.reasoning_available(delta, append=True)

    # -- posts (the event loop) ---------------------------------------------------------------------------------------

    def _decorate(self, turn: Turn, post: dict, payload: Any, *, full: bool = False, summary: bool = False) -> Any:
        """The request payload with our props (and, for a closed segment or an ended turn, the summary as message);
        the payload unchanged if anything goes wrong."""
        try:
            if not isinstance(payload, dict):
                return payload
            out = dict(payload)
            props = dict(out.get("props") or {}) if isinstance(out.get("props"), dict) else {}
            value = turn.props(post, full=full)
            props[PROPS_KEY] = value
            out["props"] = props
            if summary and value.get("summary"):
                out["message"] = value["summary"]
            return out
        except Exception:
            logger.debug("relay_progress: decorating a request failed", exc_info=True)
            return payload

    def _alock(self, turn: Turn) -> Any:
        if turn.alock is None:
            turn.alock = asyncio.Lock()
        return turn.alock

    async def around(self, name: str, original: Callable, runner: Any, args: tuple, kwargs: dict):
        if name == "_send_progress_text":
            return await self._send(original, runner, args, kwargs)
        if name == "_edit_progress_message":
            return await self._edit(original, runner, args, kwargs)
        if name == "send_progress_messages":
            return await self._run(original, runner, args, kwargs)
        return await original(runner, *args, **kwargs)

    async def _send(self, original: Callable, runner: Any, args: tuple, kwargs: dict):
        state = _state()
        try:
            turn = self.turn(runner)
            st = _arg(args, kwargs, 0, "st")
            adapter = getattr(st, "adapter", None)
            if (adapter is None or getattr(st, "can_edit", True) is False
                    or not wrap_adapter_class(type(adapter))):
                # A post Hermes will not edit (grouping "separate", or editing failed for good) shows one line for
                # good: Hermes' own text is all it can be.
                return await original(runner, *args, **kwargs)
            draft = turn.draft()
            used = [False]
            created: list[str] = []
            entry = self

            async def override(api, adapter_self, method, path, *a, **kw):
                payload = _arg(a, kw, 0, "payload")
                if method == "POST" and str(path).strip("/") == "posts" and not used[0]:
                    used[0] = True  # only the first post of a split send carries them
                    payload = entry._decorate(turn, draft, payload)
                    data = await api(adapter_self, method, path, payload)
                    if isinstance(data, dict) and data.get("id"):
                        created.append(str(data["id"]))
                    return data
                return await api(adapter_self, method, path, *a, **kw)
        except Exception:
            logger.debug("relay_progress: send setup failed", exc_info=True)
            return await original(runner, *args, **kwargs)
        token = state.api.set(override)
        try:
            result = await original(runner, *args, **kwargs)
        finally:
            state.api.reset(token)
        try:
            message_id = str(getattr(result, "message_id", "") or "")
            if created and created[0] != message_id:
                # A split send: the props are on its first post, Hermes edits its last. Ours is closed at once (its
                # last patch gives it the summary); the turn goes on undecorated in the rest.
                closed = turn.close_open()
                turn.add_post(draft, created[0])
                if closed is not None:
                    self._spawn(self._final_patch(turn, closed))
                closed_now = turn.close_open()
                if closed_now is not None:
                    self._spawn(self._final_patch(turn, closed_now))
            elif getattr(result, "success", False) and message_id and used[0]:
                closed = turn.close_open()
                turn.add_post(draft, message_id)
                with self._lock:
                    self._live[turn.session_key] = turn
                if closed is not None:
                    self._spawn(self._final_patch(turn, closed))
        except Exception:
            logger.debug("relay_progress: send bookkeeping failed", exc_info=True)
        return result

    async def _edit(self, original: Callable, runner: Any, args: tuple, kwargs: dict):
        state = _state()
        try:
            turn = self.turn(runner)
            st = _arg(args, kwargs, 0, "st")
            message_id = str(_arg(args, kwargs, 1, "message_id") or "")
            post = turn.post_for(message_id)
            if post is None or not wrap_adapter_class(type(getattr(st, "adapter", None))):
                return await original(runner, *args, **kwargs)
            entry = self
            target = f"posts/{message_id}/patch"
            closed = post.get("end") is not None

            async def override(api, adapter_self, method, path, *a, **kw):
                payload = _arg(a, kw, 0, "payload")
                if method == "PUT" and str(path).strip("/") == target:
                    payload = entry._decorate(turn, post, payload, full=closed, summary=closed)
                    return await api(adapter_self, method, path, payload)
                return await api(adapter_self, method, path, *a, **kw)
        except Exception:
            logger.debug("relay_progress: edit setup failed", exc_info=True)
            return await original(runner, *args, **kwargs)
        # Hermes' edit never waits behind ours (the answer waits on its progress task): both carry the same props,
        # so whichever lands last is right.
        token = state.api.set(override)
        try:
            result = await original(runner, *args, **kwargs)
        finally:
            state.api.reset(token)
        try:
            if getattr(result, "success", False):
                turn.mark_written(post, shown=not closed)
        except Exception:
            pass
        return result

    def _on_reset(self, runner: Any) -> None:
        """Hermes closed the progress bubble (a content bubble landed): the segment is done."""
        turn = getattr(runner._ctx, _TURN_ATTR, None)
        if turn is None:
            return
        closed = turn.close_open()
        if closed is not None:
            self._spawn(self._final_patch(turn, closed))

    async def _run(self, original: Callable, runner: Any, args: tuple, kwargs: dict):
        side = None
        try:
            turn = self.turn(runner)
            if turn.session_id:
                with self._lock:
                    self._by_session_id[turn.session_id] = turn  # streamed reasoning finds it; _finish removes it
        except Exception:
            pass
        try:
            side = asyncio.get_running_loop().create_task(self._keep_current(runner))
            self._tasks.add(side)
            side.add_done_callback(self._tasks.discard)
        except Exception:
            side = None
        try:
            return await original(runner, *args, **kwargs)
        finally:
            if side is not None:
                side.cancel()
            try:
                self._finish(runner)
            except Exception:
                logger.debug("relay_progress: finishing the turn failed", exc_info=True)

    async def _keep_current(self, runner: Any) -> None:
        """Writes a new step shortly after it happens, and touches an unchanged post every KEEPALIVE_S (props only:
        Hermes' text stays)."""
        try:
            while True:
                await asyncio.sleep(TICK_S)
                turn = getattr(runner._ctx, _TURN_ATTR, None)
                if turn is None or turn.finished is not None:
                    continue
                post = turn.open_post()
                if post is None:
                    continue
                if turn.summary_mode != "off":
                    try:
                        await self._summarize(turn)
                    except Exception:
                        logger.debug("relay_progress: summary failed", exc_info=True)
                age = time.time() - post.get("written_at", 0)
                if not ((turn.signature() != post.get("written") and age >= REFRESH_AFTER_S) or age >= KEEPALIVE_S):
                    continue
                await self._props_patch(turn, post)
        except asyncio.CancelledError:
            return
        except Exception:
            logger.debug("relay_progress: keeping the post current failed", exc_info=True)

    async def _props_patch(self, turn: Turn, post: dict) -> None:
        adapter = turn.resolve_adapter()
        api = getattr(adapter, "_api", None)
        if api is None:
            return
        lock = self._alock(turn)
        if lock.locked():
            return  # a last patch is on its way; the next tick looks again
        async with lock:
            if post.get("end") is not None or turn.finished is not None:
                return
            signature = turn.signature()
            payload = self._decorate(turn, post, {"props": {"disable_mentions": True}})
            try:
                data = await asyncio.wait_for(api("PUT", f"posts/{post['id']}/patch", payload), SIDE_TIMEOUT_S)
            except Exception:
                data = None
            if data:
                with turn.lock:
                    post["written"] = signature
                    post["written_at"] = time.time()
                    post["shown"] = len(turn.steps)

    def _finish(self, runner: Any) -> None:
        ctx = runner._ctx
        turn = getattr(ctx, _TURN_ATTR, None)
        if turn is None:
            return
        with self._lock:
            if self._live.get(turn.session_key) is turn:
                del self._live[turn.session_key]
            if self._by_session_id.get(turn.session_id) is turn:
                del self._by_session_id[turn.session_id]
            if self._running.get(turn.session_key) is turn:
                del self._running[turn.session_key]
        state = "done"
        try:
            result = (getattr(ctx, "result_holder", None) or [None])[0]
            if isinstance(result, dict) and result.get("interrupted"):
                state = "stopped"
            elif isinstance(result, dict) and result.get("failed"):
                state = "failed"
            elif runner._agent_interrupted():
                state = "stopped"
        except Exception:
            pass
        turn.finish(state)
        try:
            options = getattr(turn, "options", {}) or {}
            logger.info("relay_browser: progress turn %s (%s, %d steps, %.0f s): summary %s every %.0f s, reasoning %s "
                        "(caps %s/%s; person %s); %s", turn.id, state, len(turn.steps),
                        (turn.finished or turn.started) - turn.started, turn.summary_mode, turn.cadence,
                        turn.reasoning_mode, self.summary_cap, self.reasoning_cap,
                        "set" if options.get("person") else "default",
                        turn.metrics.line() if turn.metrics is not None else "-")
            self._log_turn(turn, state)
        except Exception:
            pass
        if not turn.posts:
            return
        if turn.after == "remove" and state == "done":
            for post in list(turn.posts):
                self._spawn(self._delete(turn, post))
            return
        self._spawn(self._final_patch(turn, turn.posts[-1]))

    def _spawn(self, coro) -> None:
        try:
            task = asyncio.get_running_loop().create_task(coro)
            self._tasks.add(task)
            task.add_done_callback(self._tasks.discard)
        except RuntimeError:
            coro.close()

    async def _final_patch(self, turn: Turn, post: dict) -> None:
        """The last patch of a post (a closed segment, or the last post when the turn ended): the full history and
        the summary as its message. Retried; the adapter is looked up at each try (a reconnect replaces it)."""
        for wait in FINAL_TRIES:
            if wait:
                await asyncio.sleep(wait)
            adapter = turn.resolve_adapter()
            api = getattr(adapter, "_api", None)
            if api is None:
                continue
            async with self._alock(turn):
                payload = self._decorate(turn, post, {"props": {"disable_mentions": True}}, full=True, summary=True)
                try:
                    data = await asyncio.wait_for(api("PUT", f"posts/{post['id']}/patch", payload), 15)
                except Exception:
                    data = None
                    logger.debug("relay_progress: last patch of %s failed", post.get("id"), exc_info=True)
            if data:
                post["final"] = True
                return
        logger.info("relay_browser: progress post %s kept its last running state (patch failed)", post.get("id"))

    async def _delete(self, turn: Turn, post: dict) -> None:
        for wait in FINAL_TRIES[:3]:
            if wait:
                await asyncio.sleep(wait)
            api = getattr(turn.resolve_adapter(), "_api", None)
            if api is None:
                continue
            try:
                data = await asyncio.wait_for(api("DELETE", f"posts/{post['id']}"), 15)
            except Exception:
                data = None
            if data:
                return

    # -- the heartbeat ------------------------------------------------------------------------------------------------

    def hold_heartbeat(self, gateway: Any, args: tuple, kwargs: dict) -> bool:
        session_key = _arg(args, kwargs, 0, "session_key")
        if self.heartbeat != "fold" or not session_key:
            return False
        with self._lock:
            turn = self._live.get(str(session_key))
        return bool(turn is not None and turn.posts and turn.finished is None)


def _relay_filter() -> tuple[bool, Callable[[str], bool] | None]:
    """(on, uses_relay) from ``RELAY_BROWSER_RELAY_CLIENTS`` (relay_client.py), as topic_sessions reads it."""
    from . import relay_client
    mode = relay_client.mode()
    if mode == "off":
        return False, None
    if mode == "all":
        return True, None
    relay_client._load()

    def uses_relay(person: str) -> bool:
        return bool(person) and relay_client._known_person(person)
    return True, uses_relay


def register(ctx) -> None:
    from . import _override
    if not _on(_override(SWITCH), True):
        logger.info("relay_browser: agent progress off (%s)", SWITCH)
        return
    on, uses_relay = _relay_filter()
    if not on:
        logger.info("relay_browser: agent progress off (RELAY_BROWSER_RELAY_CLIENTS=off)")
        return
    try:
        profile = str(getattr(ctx, "profile_name", "") or "default")
    except Exception:
        profile = "default"
    after = (_override(AFTER) or "collapse").strip().lower()
    heartbeat = (_override(HEARTBEAT) or "fold").strip().lower()
    lang = (_override(LANG) or "auto").strip().lower()
    from .topic_sessions import adapter_profile
    # The bot's cap: rules unless the operator allows the model (each call is a main-model request).
    summary_cap = (_override(SUMMARY) or "rules").strip().lower()
    summary_cap = {"on": "llm", "true": "llm", "1": "llm"}.get(summary_cap, summary_cap)
    reasoning_raw = (_override(REASONING) or "full").strip().lower()
    reasoning_cap = {"on": "full", "true": "full", "1": "full", "off": "hidden", "false": "hidden", "0": "hidden",
                     "none": "hidden"}.get(reasoning_raw, reasoning_raw)
    try:
        min_cadence = float(_override(SUMMARY_CADENCE) or 5)
    except ValueError:
        min_cadence = 5.0
    home = None
    try:
        from . import _profile_home
        home = _profile_home()
    except Exception:
        home = None
    from pathlib import Path
    prefs = PrefsStore(Path(home) / "relay_browser" / "progress_prefs.json" if home is not None else None)
    log_path = Path(home) / "relay_browser" / "progress.jsonl" if home is not None else None
    summarizer = None
    if summary_cap == "llm" and getattr(ctx, "llm", None) is not None:
        try:
            ctx.register_auxiliary_task(
                SUMMARY_TASK, defaults={"reasoning_effort": "none", "max_concurrency": 2, "timeout": 3},
                display_name="Relay progress summaries",
                description="The live summary on an agent's progress line in Relay, when the person chose "
                            "'Rules + LLM': at most 8 plain words, every 5-10 s at most, 3 s timeout. Point it at a "
                            "fast, cheap model if you like (unset: the main model).")
            from .progress_summary import ModelSummarizer
            summarizer = ModelSummarizer(ctx.llm, SUMMARY_TASK)
        except Exception as e:
            logger.warning("relay_browser: progress summaries without a model (%s)", e)
    entry = Entry(profile, reasoning=reasoning_cap != "hidden",
                  after=after if after in ("collapse", "remove") else "collapse",
                  heartbeat=heartbeat if heartbeat in ("fold", "keep") else "fold",
                  lang=lang if lang in ("auto", "ru", "en") else "auto", profile_of=adapter_profile,
                  uses_relay=uses_relay, summary_cap=summary_cap if summary_cap in SUMMARY_LEVELS else "off",
                  reasoning_cap=reasoning_cap if reasoning_cap in REASONING_LEVELS else "full",
                  min_cadence=min_cadence, prefs=prefs, summarizer=summarizer)
    entry.log_path = log_path
    if (_override(SUMMARY_CLASSIFIER) or "rules").strip().lower() == "none":
        from .progress_summary import NoClassifier
        entry.classifier = NoClassifier()
    logger.info("relay_browser: progress summaries: cap %s, classifier %s, model %s, reasoning cap %s",
                entry.summary_cap, entry.classifier.name, "yes" if summarizer is not None else "no", entry.reasoning_cap)
    try:
        ctx.register_hook("pre_gateway_dispatch", entry.on_dispatch)
    except Exception as e:
        logger.warning("relay_browser: progress options from posts unavailable (%s)", e)
    installed: list[Callable[[], None]] = []
    try:
        ctx.on_unload(lambda: installed and installed.pop()())
    except Exception as e:
        logger.warning("relay_browser: agent progress not installed (no unload hook: %s)", e)
        return
    uninstall = install(profile, entry)
    if uninstall is not None:
        installed.append(uninstall)
    # A model that streams its reasoning (openai-codex) sends no ``reasoning.available``: its deltas reach plugins only
    # when config.yaml opts in (plugins.stream_reasoning_deltas). Registered only then: an on_stream_delta observer
    # otherwise costs every stream a queue hop for nothing.
    if entry.reasoning or entry.summary_cap != "off":  # the summary reads the reasoning too
        try:
            from agent.plugin_stream_hooks import stream_reasoning_deltas_enabled  # type: ignore
            if stream_reasoning_deltas_enabled():
                def on_stream_delta(delta: str = "", kind: str = "", session_id: str = "", **_kw):
                    if kind == "reasoning":
                        entry.reasoning_delta(session_id, delta)
                ctx.register_hook("on_stream_delta", on_stream_delta)
        except Exception:
            logger.debug("relay_browser: streamed reasoning not available", exc_info=True)
