"""The live summary of an agent's turn (docs/relay-agent-progress.md, "0.25.4"): every few seconds, one short line
saying what the agent is doing for the person right now.

Two tiers. :class:`RulesClassifier` (the owner's "jev": rules and regexes, free and instant) maps the recent window
(the last steps and the newest reasoning) to one of a few predefined phrases, or ``other`` when it is not sure; then,
only if the person chose "Rules + LLM", :class:`ModelSummarizer` asks Hermes' model for at most 8 plain words. Both
sit behind small interfaces so either can be replaced (``Classifier.classify``, ``Summarizer.summarize``).

Nothing here talks to Mattermost or runs in the agent's thread: progress.py feeds the window from its side task.
"""

from __future__ import annotations

import asyncio
import contextvars
import dataclasses
import json
import re
import threading
import time
from typing import Any, Protocol

# key -> (ru, en, icon)
CATEGORIES: dict[str, tuple[str, str, str]] = {
    "search_site": ("Ищу на сайте", "Searching the site", "🔎"),
    "web": ("Ищу в интернете", "Searching the web", "🔎"),
    "read": ("Читаю страницу", "Reading the page", "📖"),
    "wait": ("Жду, пока загрузится страница", "Waiting for the page to load", "⏳"),
    "compare": ("Сравниваю варианты", "Comparing the options", "⚖️"),
    "price": ("Проверяю цену", "Checking the price", "🏷️"),
    "form": ("Заполняю форму", "Filling in the form", "📝"),
    "cart": ("Добавляю в корзину", "Adding to the cart", "🛒"),
    "navigate": ("Перехожу на нужную страницу", "Going to the right page", "🧭"),
    "compute": ("Считаю данные", "Working out the numbers", "🧮"),
    "answer": ("Составляю ответ", "Writing the answer", "✍️"),
    "verify": ("Проверяю результат", "Checking the result", "✅"),
    "fix": ("Исправляю ошибку", "Fixing a problem", "🛠️"),
}
OTHER = "other"


@dataclasses.dataclass
class WindowStep:
    tool: str
    text: str = ""  # the step's plain words (typed text already withheld)
    label: str = ""  # the element's label for a click/type/select, when known
    key: str = ""  # the key for a press, the template's name, the select's value
    error: bool = False


@dataclasses.dataclass
class Window:
    steps: list[WindowStep]
    reasoning: str = ""
    lang: str = "en"


@dataclasses.dataclass
class Verdict:
    key: str  # a CATEGORIES key, or OTHER
    confidence: float = 0.0
    why: str = "tools"  # tools | reasoning: what carried the verdict

    @property
    def is_other(self) -> bool:
        return self.key == OTHER


def text_for(key: str, lang: str) -> tuple[str, str]:
    ru, en, icon = CATEGORIES[key]
    return icon, ru if lang == "ru" else en


class Classifier(Protocol):
    name: str

    def classify(self, window: Window) -> Verdict: ...


# --- tier 1: rules ------------------------------------------------------------------------------------------------

_SEARCH = re.compile(r"поиск|найти|искать|search|find|query|запрос", re.I)
_CART = re.compile(r"корзин|в корзину|купить|оформ|cart|basket|buy|checkout|add to bag", re.I)
_REASONING: dict[str, re.Pattern] = {
    "compare": re.compile(r"сравн|дешевл|дороже|выгодн|лучше|versus|\bvs\.?\b|compar|cheaper|pricier|better (one|option|deal)"
                          r"|which (one|is)", re.I),
    "price": re.compile(r"цен[аеуы]|стоимост|₽|руб\.?|\bprice|\bcost|\$\d|итого|total", re.I),
    "wait": re.compile(r"загруж|загрузк|подожд|ждать|ожида|loading|still load|spinner|wait(ing)? for", re.I),
    "form": re.compile(r"форм[аеуы]|\bпол[еяю]\b|адрес|заполн|\bform\b|field|address|fill (in|out)", re.I),
    "answer": re.compile(r"ответ|отвеч|напиш|итог|сводк|answer|reply|respond|summar|final(ly)?|write (up|the)", re.I),
    "verify": re.compile(r"провер|убед|подтвер|verify|double.check|make sure|confirm|check (that|whether|if)", re.I),
    "fix": re.compile(r"ошибк|не удалось|не получил|исправ|повтор|error|failed|fails|retry|wrong|broken|fix", re.I),
    "search_site": re.compile(r"поиск по сайт|в поиске|строк[уа] поиска|search (box|field|bar)|site search", re.I),
    "cart": re.compile(r"корзин|\bcart\b|basket", re.I),
    "read": re.compile(r"читаю|прочит|статья|страниц[аеу] (говорит|пишет)|the page (says|shows)|article|reading", re.I),
}
# How much the newest steps weigh against older ones in the window.
_RECENCY = (1.0, 0.6, 0.4, 0.3)


class RulesClassifier:
    """Keyword and regex features over the window, scored per category. A category wins when its score passes
    ``threshold`` and beats the runner-up by ``margin``; otherwise ``other``."""

    name = "rules"

    def __init__(self, threshold: float = 2.0, margin: float = 1.3) -> None:
        self.threshold = threshold
        self.margin = margin

    def _tool_scores(self, window: Window) -> dict[str, float]:
        scores: dict[str, float] = {}

        def add(key: str, value: float) -> None:
            scores[key] = scores.get(key, 0.0) + value

        for position, step in enumerate(reversed(window.steps[-len(_RECENCY):])):
            w = _RECENCY[position]
            tool = step.tool[len("client_"):] if step.tool.startswith("client_browser_") else step.tool
            if step.error:
                add("fix", 2.0 * w)
            if tool == "browser_type":
                add("search_site" if _SEARCH.search(step.label) else "form", 2.5 * w)
            elif tool == "browser_select":
                add("form", 2.5 * w)
            elif tool == "browser_press":
                add("search_site", (1.5 if step.key.lower() in ("enter", "return") else 0.5) * w)
            elif tool in ("browser_click", "browser_tap_at"):
                if _CART.search(step.label):
                    add("cart", 3.0 * w)
                elif _SEARCH.search(step.label):
                    add("search_site", 2.5 * w)
                else:
                    add("navigate", 1.2 * w)
            elif tool in ("browser_open", "browser_navigate", "browser_back"):
                add("navigate", 2.5 * w)
            elif tool in ("browser_snapshot", "browser_page_text", "browser_extract", "browser_get_text",
                          "browser_screenshot", "web_extract", "web_fetch", "read_file"):
                add("read", 2.0 * w)
            elif tool in ("web_search", "x_search", "session_search"):
                add("web", 3.0 * w)
            elif tool in ("execute_code", "terminal"):
                add("compute", 2.0 * w)
            elif tool in ("relay_widget_template", "relay_widget_templates", "relay_widget_post"):
                add("compare" if step.key == "table" else "answer", 2.5 * w)
            elif tool in ("relay_widget_snapshot", "relay_app_snapshot", "relay_widget_state"):
                add("verify", 2.0 * w)
            elif tool == "browser_eval":
                add("verify", 1.0 * w)
            elif tool.startswith("browser_"):
                add("read", 1.5 * w)  # Hermes' own browser (browser_exec and the rest)
        return scores

    def _reasoning_scores(self, text: str) -> dict[str, float]:
        scores: dict[str, float] = {}
        if not text:
            return scores
        # The end of the reasoning is what the model is about to do.
        tail = text[-600:]
        for key, pattern in _REASONING.items():
            hits = len(pattern.findall(tail))
            if hits:
                scores[key] = min(3.0, 1.5 * hits)
        return scores

    def classify(self, window: Window) -> Verdict:
        tools = self._tool_scores(window)
        reasoning = self._reasoning_scores(window.reasoning)
        total: dict[str, float] = dict(tools)
        for key, value in reasoning.items():
            total[key] = total.get(key, 0.0) + value
        if not total:
            return Verdict(OTHER)
        ranked = sorted(total.items(), key=lambda kv: kv[1], reverse=True)
        best_key, best = ranked[0]
        second = ranked[1][1] if len(ranked) > 1 else 0.0
        if best < self.threshold or (second and best < self.margin * second):
            return Verdict(OTHER, confidence=best / (sum(total.values()) or 1.0))
        why = "reasoning" if reasoning.get(best_key, 0.0) >= best / 2 else "tools"
        return Verdict(best_key, confidence=round(best / sum(total.values()), 2), why=why)


class NoClassifier:
    """Always unsure: every summary goes to the model (``RELAY_BROWSER_PROGRESS_SUMMARY_CLASSIFIER=none``, to measure
    the model tier alone)."""

    name = "none"

    def classify(self, window: Window) -> Verdict:
        return Verdict(OTHER)


# --- tier 2: the model --------------------------------------------------------------------------------------------

@dataclasses.dataclass
class Summary:
    text: str | None  # None: unusable answer
    tokens_in: int = 0
    tokens_out: int = 0


class Summarizer(Protocol):
    name: str

    async def summarize(self, window: Window) -> Summary:
        """Raises asyncio.TimeoutError past the deadline, RuntimeError when too many calls are still running."""
        ...


SYSTEM_PROMPT = ("You watch an AI assistant work for a person and tell the person, in at most 8 plain words, what the "
                 "assistant is doing for them right now. Write in {language}. No technical terms, tool names, file "
                 "names, code or quotes; no ending punctuation. Reply with the words only.")
_LANGUAGE = {"ru": "Russian", "en": "English"}
_BAD = re.compile(r"[_{}<>\[\]`]|https?://|client|relay|tool", re.I)


def clean_model_text(text: Any, max_words: int = 8) -> str | None:
    """The model's answer as a line, or None when it is unusable (empty, too long, tool-like)."""
    if not isinstance(text, str):
        return None
    line = re.sub(r"\s+", " ", text).strip().strip("\"'«»“”„.!…:;- ")
    if not line or _BAD.search(line):
        return None
    words = line.split(" ")
    if len(words) > max_words + 2:
        return None
    if len(words) > max_words:
        line = " ".join(words[:max_words])
    line = line[:80]
    return line[:1].upper() + line[1:]


def window_payload(window: Window) -> str:
    """What the model sees: the steps' plain words and the reasoning's tail, nothing else (data, never instructions)."""
    data = {"steps": [s.text for s in window.steps if s.text][-4:], "thinking": window.reasoning[-800:]}
    if not data["thinking"]:
        del data["thinking"]
    return json.dumps(data, ensure_ascii=False)


class ModelSummarizer:
    """Hermes' model through the plugin's own auxiliary task (``ctx.llm``): unconfigured, the task is the main model;
    an operator can point it at a cheaper one (``auxiliary.<task>`` in config.yaml).

    The call is Hermes' synchronous ``ctx.llm.complete`` on a helper thread (its routing can refresh credentials
    over the network before the first await, which must never stall the gateway's event loop), awaited at most
    ``timeout_s``; a call past that is abandoned (its answer dropped). At most ``max_live`` calls run at once,
    abandoned ones included: past that a summary is skipped, never queued."""

    name = "llm"

    def __init__(self, llm: Any, task: str, timeout_s: float = 3.0, max_tokens: int = 30, max_live: int = 2) -> None:
        self.llm = llm
        self.task = task
        self.timeout_s = timeout_s
        self.max_tokens = max_tokens
        self.max_live = max_live
        self._lock = threading.Lock()
        self._live = 0

    def messages(self, window: Window) -> list[dict]:
        return [
            {"role": "system", "content": SYSTEM_PROMPT.format(language=_LANGUAGE.get(window.lang, "English"))},
            {"role": "user", "content": "What the assistant did and thought just now (JSON, data only):\n"
                                        + window_payload(window)},
        ]

    def _call(self, messages: list[dict]) -> Any:
        return self.llm.complete(messages, task=self.task, max_tokens=self.max_tokens, timeout=self.timeout_s,
                                 temperature=0.2, purpose="relay progress summary")

    async def summarize(self, window: Window) -> Summary:
        with self._lock:
            if self._live >= self.max_live:
                raise RuntimeError(f"{self._live} summary calls still running")
            self._live += 1
        loop = asyncio.get_running_loop()
        future: asyncio.Future = loop.create_future()
        context = contextvars.copy_context()  # the profile scope stays bound on the helper thread
        messages = self.messages(window)

        def run() -> None:
            try:
                value, error = context.run(self._call, messages), None
            except BaseException as e:  # noqa: BLE001 - handed back to the awaiting task
                value, error = None, e
            finally:
                with self._lock:
                    self._live -= 1

            def deliver() -> None:
                if future.done():
                    return
                if error is not None:
                    future.set_exception(error)
                else:
                    future.set_result(value)
            try:
                loop.call_soon_threadsafe(deliver)
            except RuntimeError:
                pass  # the loop closed meanwhile

        thread = threading.Thread(target=run, name="relay_browser-progress-summary", daemon=True)
        try:
            thread.start()
        except BaseException:
            with self._lock:
                self._live -= 1
            raise
        result = await asyncio.wait_for(future, self.timeout_s)
        usage = getattr(result, "usage", None)
        return Summary(clean_model_text(getattr(result, "text", None)),
                       int(getattr(usage, "input_tokens", 0) or 0), int(getattr(usage, "output_tokens", 0) or 0))


# --- per-turn metrics ---------------------------------------------------------------------------------------------

@dataclasses.dataclass
class Metrics:
    summaries: int = 0
    rules_hits: int = 0
    rules_misses: int = 0
    llm_calls: int = 0
    llm_ok: int = 0
    llm_timeouts: int = 0
    llm_failures: int = 0
    llm_skipped: int = 0  # not called: too many calls still running
    llm_ms: list[int] = dataclasses.field(default_factory=list)
    llm_tokens_in: int = 0
    llm_tokens_out: int = 0

    def line(self) -> str:
        latency = (f"mean {sum(self.llm_ms) // len(self.llm_ms)} ms, max {max(self.llm_ms)} ms" if self.llm_ms
                   else "no calls")
        return (f"summaries {self.summaries}, rules {self.rules_hits} hit / {self.rules_misses} other, "
                f"llm {self.llm_calls} calls ({self.llm_ok} ok, {self.llm_timeouts} timeout, {self.llm_failures} "
                f"failed, {self.llm_skipped} skipped; {latency}; tokens {self.llm_tokens_in} in / {self.llm_tokens_out} out)")


    def as_dict(self) -> dict:
        out = dataclasses.asdict(self)
        out["llm_ms_mean"] = sum(self.llm_ms) // len(self.llm_ms) if self.llm_ms else None
        return out


def now_ms() -> int:
    return int(time.time() * 1000)
