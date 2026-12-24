"""The GenUI templates (docs/relay-inline-widgets.md, "GenUI integration"): one ready-made chat card for every
presentation of genui-principles' taxonomy that the explanation templates did not cover, so the agent answers a
turn type with a consistent card instead of writing HTML:

- ``receipt``: after a change (act-done, ACT-1): what was done, with the values the tool returned, its status, a time
  or an id, and Undo / Change buttons;
- ``confirm``: before money, sending to other people or something irreversible (act-high, ACT-2/ACT-3): the exact
  parameters and consequences, one button named by the action, Cancel; the tap comes back as act:confirm or
  act:cancel and the buttons die (dead-actions);
- ``error``: a failure or a partial success (FAIL-1): what failed, what did NOT happen, the reason, the next step;
  status ``unknown`` refuses a retry button (blind-retry);
- ``status``: where a tracked thing is (process-status): its state, the stages, when to expect it;
- ``list``: the person's records (data-lookup): uniform rows, a total, an empty state;
- ``compare``: options side by side (discover, FORM-1): a table when it fits the phone, one block per option when not;
- ``quick_replies``: 2-4 short answers as chips (clarify), the tap answers for the person;
- ``proactive``: a message the agent brings by itself (a reminder firing, a change it watched for): one thought, what
  it is based on, one action;
- ``screen_offer``: the one-tap offer to put something the person keeps checking on their screen (a Hub tile or a
  Home Screen widget), with a preview, «Добавить на экран» and «Не надо» (remembered: screen_offers.py).

All of them draw with widget_design (tokens, status marks, components), take the common fields (title, note, lang)
and go through the same gate as the other templates (schema, height, state size, caption).
"""

from __future__ import annotations

import re
import threading

from . import widget_design as D
from . import widget_template_html as H
from . import widget_templates as W
from .widget_templates import (ACTIONS, ANY, ARR, BOOL, ENUM, ID, INT, NUM, OBJ, REQ, S, TITLE, TONE, VALUE, Template,
                               _add, _check_ids, _lines)

H.WORDS["en"].update({
    "st_done": "Done", "st_scheduled": "Scheduled", "st_processing": "Processing", "st_cancelled": "Cancelled",
    "st_failed": "Did not work", "st_partial": "Partly done", "st_unknown": "Status unknown, checking",
    "not_done": "What did not happen", "reason": "Why", "next": "What next", "confirmed": "Confirmed",
    "cancel": "Cancel", "cancelled_by_you": "Cancelled", "irreversible": "This cannot be undone",
    "empty": "Nothing here yet", "more": "more", "more_rows": "{n} more not on this card", "eta_label": "Expected", "updated_at": "Updated",
    "add_screen": "Add to screen", "not_now": "No thanks", "adding": "Added to your screen",
    "no_more_offers": "I won't offer this again", "where_hub": "On your screen · Hub",
    "where_home": "On your Home Screen", "recommended": "Recommended", "offer_q": "Keep «{t}» on your screen?",
    "value": "Value", "sent_to": "Sent", "not_sent": "Not sent", "show_more": "{n} more", "to_start": "Back to the start",
})
H.WORDS["ru"].update({
    "st_done": "Готово", "st_scheduled": "Запланировано", "st_processing": "В обработке", "st_cancelled": "Отменено",
    "st_failed": "Не получилось", "st_partial": "Сделано частично", "st_unknown": "Статус неизвестен, проверяю",
    "not_done": "Что не произошло", "reason": "Почему", "next": "Что дальше", "confirmed": "Подтверждено",
    "cancel": "Отмена", "cancelled_by_you": "Отменено", "irreversible": "Отменить будет нельзя",
    "empty": "Пока ничего нет", "more": "ещё", "more_rows": "Ещё {n} не вошли в карточку", "eta_label": "Ожидается", "updated_at": "Обновлено",
    "add_screen": "Добавить на экран", "not_now": "Не надо", "adding": "Добавлено на экран",
    "no_more_offers": "Больше не предложу", "where_hub": "На экран · Хаб", "where_home": "На главный экран",
    "recommended": "Рекомендую", "offer_q": "Показывать «{t}» на экране?", "value": "Значение",
    "sent_to": "Отправлено", "not_sent": "Не отправлено", "show_more": "Ещё {n}", "to_start": "В начало",
})

KV_ROWS = lambda hi: ARR(OBJ({"label": S(32), "value": VALUE, "tone": TONE}, ["label", "value"]), 0, hi,  # noqa: E731
                         description="label/value rows, values exactly as the tool returned them")
SECONDARY_ACTIONS = dict(ACTIONS, description="up to 2 buttons (e.g. Undo, Change): a tap comes to you as act:<id>; "
                                              "the buttons then show what was tapped")


def _fmt(v):
    return H.fmt_num(v)


def _value_html(data) -> str:
    if data.get("value") is None:
        return ""
    unit = data.get("unit") or ""
    text = H.fmt_num(data["value"]) if isinstance(data["value"], (int, float)) else str(data["value"])
    unit_html = f"<small>{D.esc(unit)}</small>" if unit else ""
    out = f"<div class=hero>{D.esc(text)}{unit_html}</div>"
    if data.get("value_label"):
        out += f"<div class=hl>{D.esc(data['value_label'])}</div>"
    return out


def _value_height(data) -> int:
    if data.get("value") is None:
        return 0
    return 36 * _lines(f"{data['value']} {data.get('unit') or ''}", 17) + (18 if data.get("value_label") else 0)


def _kv_height(rows) -> int:
    return (6 if rows else 0) + sum(16 + 19 * max(_lines(r["label"], 15), _lines(H.fmt_num(r["value"]), 19))
                                   for r in rows or [])


def _base_height(data, title_chars=30) -> int:
    h = 22
    if data.get("title"):
        h += 21 * _lines(data["title"], title_chars) + 6
    if data.get("subtitle"):
        h += 18 * _lines(data["subtitle"], 42) + 6
    if data.get("note"):
        h += 8 + 18 * _lines(data["note"], 40)
    if data.get("actions"):
        h += 58
    return h


def _subtitle(data) -> str:
    return f"<div class=sub>{D.esc(data['subtitle'])}</div>" if data.get("subtitle") else ""


def _title(data) -> str:
    """The card's title, unless the caption carries it (an action card's default caption is its title: shown once,
    under the card, as the chat list's preview)."""
    if data.get("_hide_title") or not data.get("title"):
        return ""
    return f"<h1>{D.esc(data['title'])}</h1>"


def _kv_text(rows) -> list[str]:
    return [f"{r['label']}: {H.fmt_num(r['value'])}" for r in rows or []]


# MARK: receipt (ACT-1)

RECEIPT_STATUS = ("done", "scheduled", "processing", "cancelled")


def render_receipt(data, words):
    status = data.get("status") or "done"
    body = D.status_line(status, data.get("status_text") or words["st_" + status])
    body += _title(data) + _subtitle(data) + _value_html(data) + D.kv(data.get("rows"), _fmt)
    body += D.meta(data.get("time")) + H.footer(data)  # ref stays in the text fallback: an id means nothing on the card
    return H.with_actions(body, D.COMPONENT_CSS, None, data, words, plain_first=True)


def text_receipt(data, words):
    status = data.get("status") or "done"
    lines = [f"{data.get('status_text') or words['st_' + status]}: {data['title']}"]
    if data.get("value") is not None:
        lines.append(f"{data.get('value_label') or ''} {H.fmt_num(data['value'], data.get('unit') or '')}".strip())
    lines += _kv_text(data.get("rows"))
    lines += [x for x in (data.get("time"), data.get("ref"), data.get("note")) if x]
    return "\n".join(lines)


def height_receipt(data):
    return _base_height(data) + 26 + _value_height(data) + _kv_height(data.get("rows")) + \
        (26 if data.get("time") or data.get("ref") else 0)


_add(Template(
    "receipt", "a receipt after you changed something: status, what was done, the values your tool returned, a time "
               "or id, Undo / Change buttons",
    "right after a tool changed state (created a reminder, saved, sent, switched a setting, added a tile): the turn "
    "type act-done. Put the real values from the tool result in rows",
    "before the action (confirm); a failure (error); a change the person sees by itself (a light turned off: say it); "
    "nothing done (it already existed, you only looked: answer in text)",
    {"title": REQ(S(80, description="what was done, in the past tense: 'Напоминание создано'")),
     "status": ENUM(RECEIPT_STATUS, description="done (default) | scheduled | processing (not finished yet: never "
                                                "say done) | cancelled"),
     "status_text": S(30, description="instead of the default word for the status"),
     "subtitle": S(120), "value": VALUE, "unit": S(12), "value_label": S(60),
     "rows": KV_ROWS(8), "time": S(40, description="when it happened or will happen"),
     "ref": S(40, description="an id or reference from the tool result"), "actions": SECONDARY_ACTIONS},
    {"title": "Напоминание создано", "value": "23:30", "value_label": "сегодня, 19 декабря",
     "rows": [{"label": "Текст", "value": "Выпить таблетку"}, {"label": "Повтор", "value": "Один раз"},
              {"label": "Куда", "value": "В этот чат"}],
     "actions": [{"id": "edit", "label": "Изменить"}, {"id": "undo", "label": "Отменить",
                                                                        "after": "Напоминание отменено"}]},
    render_receipt, text_receipt, hint="title, status?, value?, rows [{label, value}], time?, ref?, actions?"))


# MARK: confirm (ACT-2, ACT-3)

def confirm_actions(data, words):
    """Cancel first, the action second (Telegram's and iOS's alerts); the action is the filled button (red when
    destructive)."""
    return [{"id": "cancel", "label": data.get("cancel_label") or words["cancel"], "after": words["cancelled_by_you"],
             "kind": "no"},
            {"id": "confirm", "label": data["confirm_label"], "after": data.get("done_label") or words["confirmed"],
             "kind": "dst" if data.get("destructive") else "main"}]


QUOTE_CSS = (".quote{margin:8px 0 0;padding:8px 10px;border-left:3px solid var(--acc);background:var(--fill);"
             "border-radius:0 8px 8px 0;font-size:14px;line-height:1.35;white-space:pre-wrap;overflow-wrap:anywhere}"
             ".cx .quote{display:none}")
QUOTE_CHARS = 31  # Cyrillic characters a quote line holds in a 300 px bubble (shots-v6: 34 left 1 px over at 300 px)


def _quote_lines(text) -> int:
    return sum(max(1, -(-len(line) // QUOTE_CHARS)) for line in str(text or "").split("\n"))


def render_confirm(data, words):
    body = _title(data) + _subtitle(data) + _value_html(data) + D.kv(data.get("rows"), _fmt)
    if data.get("message"):  # GENU-201: the exact words, whole, never cut (a long one: its start, the post has it all)
        body += f"<div class=quote>{D.esc(data['message'])}</div>"
        if data.get("message_more"):
            body += f"<div class=meta>{D.esc(data['message_more'])}</div>"
    if data.get("effect"):
        body += f"<div class=para>{D.esc(data['effect'])}</div>"
    if data.get("irreversible"):
        body += D.status_line("warn", words["irreversible"]).replace("class=\"st", "style=\"margin:10px 0 0\" class=\"st", 1)
    body += D.meta(data.get("expires")) + H.footer(data)
    return H.with_actions(body, D.COMPONENT_CSS + QUOTE_CSS, None, dict(data, actions=confirm_actions(data, words)),
                          words)


def text_confirm(data, words):
    lines = [data["title"]]
    if data.get("value") is not None:
        lines.append(H.fmt_num(data["value"], data.get("unit") or ""))
    lines += _kv_text(data.get("rows"))
    if data.get("message"):
        lines.append("«" + data["message"] + "»")
        if data.get("message_more"):
            lines.append(data["message_more"])
    lines += [x for x in (data.get("effect"), words["irreversible"] if data.get("irreversible") else None) if x]
    lines.append(f"[{data['confirm_label']}] [{data.get('cancel_label') or words['cancel']}]")
    return "\n".join(lines)


def height_confirm(data):
    return _base_height(dict(data, actions=[1])) + _value_height(data) + _kv_height(data.get("rows")) + \
        (24 + 19 * _quote_lines(data["message"]) + (24 if data.get("message_more") else 0) if data.get("message") else 0) + \
        (10 + 19 * _lines(data.get("effect"), 38) if data.get("effect") else 0) + (26 if data.get("irreversible") else 0)


_SENDING = threading.local()  # relay_message_send draws its own confirm card (relay_send.py)
SEND_RE = re.compile(r"(отправ|напис|переслать|send|write|forward|message)", re.I)
MESSAGE_RE = re.compile(r"(сообщени|личк|личные|в лс|message|\bdm\b|@[a-z0-9._-]{2,})", re.I)


def _check_confirm(data):
    errors = []
    said = " ".join(str(x) for x in [data.get("title"), data.get("confirm_label"), data.get("effect")] +
                    [f"{r.get('label')} {r.get('value')}" for r in data.get("rows") or [] if isinstance(r, dict)])
    if not getattr(_SENDING, "on", False) and SEND_RE.search(said) and MESSAGE_RE.search(said):
        errors.append("a message to another person goes through relay_message_send(to, text): it draws this card "
                      "itself and sends only on the person's yes. A hand-made confirm card cannot send")
    if not data.get("rows") and data.get("value") is None and not data.get("effect") and not data.get("message"):
        errors.append("data: give the exact parameters (rows, value) or the effect: a confirmation shows what will "
                      "happen")
    if str(data.get("confirm_label", "")).strip().lower() in ("ok", "да", "yes", "подтвердить", "confirm"):
        errors.append("data.confirm_label: name the action ('Отправить', 'Удалить 3 файла', 'Перевести 5 000 ₽'), "
                      "not a bare yes")
    return errors


_add(Template(
    "confirm", "a confirmation before a consequential action: the exact parameters and consequences, a button named by "
               "the action and Cancel; act only on the tap",
    "before money, sending something to other people (an invitation, a post; a message: relay_message_send draws "
    "its own card), deleting or anything that "
    "cannot be undone: the turn type act-high. Post it, end your turn, act only on act:confirm; on act:cancel do "
    "nothing and say so",
    "small reversible things the person asked for (just do them and post a receipt); payments and sign-ins in a page "
    "(hand them over)",
    {"title": REQ(S(80, description="the question with its verb: 'Отправить Бобу сообщение?'")), "subtitle": S(120),
     "value": VALUE, "unit": S(12), "value_label": S(60), "rows": KV_ROWS(6),
     "message": S(1200, description="the exact text that will go (a message, a post): shown whole as a quote, "
                                   "never cut; too long for the card → ask to shorten or split it"),
     "message_more": S(60, description="under a message's start when the whole text is in the post: «Текст целиком — ниже»"),
     "effect": S(160, description="what will happen and who will see it"),
     "irreversible": dict(BOOL, description="true: says it cannot be undone"),
     "destructive": dict(BOOL, description="true: the button is red (delete, remove)"),
     "confirm_label": REQ(S(28, description="the button: the action and its object, 'Отправить', 'Удалить 3 файла'")),
     "cancel_label": S(20), "done_label": S(40, description="shown after the confirm tap (default 'Подтверждено')"),
     "expires": S(40, description="if it stops being valid: 'Действует до 20:30'")},
    {"title": "Удалить 3 файла из «Загрузок»?", "rows": [{"label": "Файлы", "value": "отчёт.pdf, фото.jpg, скан.png"},
                                                         {"label": "Размер", "value": "48 МБ"}],
     "effect": "Файлы удалятся с Mac без корзины.", "irreversible": True, "destructive": True,
     "confirm_label": "Удалить 3 файла"},
    render_confirm, text_confirm, check=_check_confirm, actions=False,
    hint="title, rows [{label, value}], effect?, irreversible?, confirm_label, cancel_label?"))


# MARK: error (FAIL-1)

ITEM_STATUS = ENUM(["done", "failed", "skipped"])
ITEM_MARK = {"done": ("ok", "✓"), "failed": ("bad", "✕"), "skipped": ("hint", "–")}


def _items_html(items) -> str:
    out = []
    for it in items or []:
        cls, mark = ITEM_MARK.get(it.get("status") or "failed", ITEM_MARK["failed"])
        out.append(f"<li class={(it.get('status') or 'failed')[0]}><i class={cls}>{mark}</i>"
                   f"<span>{D.esc(it['label'])}</span></li>")
    return "<ul class=mi>" + "".join(out) + "</ul>" if out else ""


def render_error(data, words):
    status = data.get("status") or "failed"
    body = D.status_line(status, data.get("status_text") or words["st_" + status])
    body += _title(data) + _subtitle(data) + _items_html(data.get("items"))
    for key in ("not_done", "reason", "next"):
        if data.get(key):
            body += f"<div class=para><span>{D.esc(words[key])}</span>{D.esc(data[key])}</div>"
    body += D.kv(data.get("rows"), _fmt) + H.footer(data)
    return H.with_actions(body, D.COMPONENT_CSS, None, data, words)


def text_error(data, words):
    status = data.get("status") or "failed"
    lines = [f"{data.get('status_text') or words['st_' + status]}: {data['title']}"]
    lines += [f"{'✓' if it.get('status') == 'done' else '✕' if it.get('status', 'failed') == 'failed' else '–'} "
              f"{it['label']}" for it in data.get("items") or []]
    lines += [f"{words[k]}: {data[k]}" for k in ("not_done", "reason", "next") if data.get(k)]
    lines += _kv_text(data.get("rows"))
    return "\n".join(lines)


def height_error(data):
    h = _base_height(data) + 26 + sum(16 + 19 * _lines(i["label"], 34) for i in data.get("items") or [])
    h += sum(12 + 16 + 19 * _lines(data.get(k), 38) for k in ("not_done", "reason", "next") if data.get(k))
    return h + _kv_height(data.get("rows"))


RETRY_WORDS = ("retry", "again", "repeat", "повтор", "ещё раз", "еще раз", "снова")


def _check_error(data):
    errors = []
    if not (data.get("reason") or data.get("next") or data.get("not_done")):
        errors.append("data: say at least what did not happen (not_done), why (reason) or what to do next (next)")
    if (data.get("status") or "failed") == "unknown":
        for a in data.get("actions") or []:
            if any(w in (a["id"] + " " + a["label"]).lower() for w in RETRY_WORDS):
                errors.append("data.actions: no retry while the outcome is unknown (the first attempt may have "
                              "worked); check the status first")
    if data.get("items") and (data.get("status") or "failed") == "failed" and \
            any(i.get("status") == "done" for i in data["items"]):
        errors.append("data.status: some items are done: use status partial")
    return errors


_add(Template(
    "error", "a failure or a partial success: what failed, what did NOT happen, why, the next step; items done / "
             "failed for a partial result",
    "a tool failed or did only part of the work (the turn type failure): say it plainly, never as success; status "
    "unknown when a tool gave no result (no retry button then)",
    "an answer to a question (text); a worry or loss (text first, a human answer)",
    {"title": REQ(S(80, description="what did not work: 'Не удалось включить тёмную тему'")),
     "status": ENUM(["failed", "partial", "unknown"], description="failed (default) | partial | unknown"),
     "status_text": S(30), "subtitle": S(120),
     "items": ARR(OBJ({"label": S(60), "status": ITEM_STATUS}, ["label"]), 0, 6,
                  description="for a partial result: each part done / failed / skipped"),
     "not_done": S(160, description="what did NOT happen: 'Тема не изменилась', 'Деньги не списаны'"),
     "reason": S(200, description="the cause in plain words"), "next": S(200, description="the next step"),
     "rows": KV_ROWS(4), "actions": ACTIONS},
    {"title": "Не удалось включить тёмную тему", "not_done": "Тема в Relay осталась прежней.",
     "reason": "Твой телефон сейчас не на связи с Relay, а тема меняется прямо в приложении.",
     "next": "Открой Relay на телефоне, и я переключу тему. Или: Настройки → Оформление.",
     "actions": [{"id": "retry", "label": "Попробовать снова"}]},
    render_error, text_error, check=_check_error,
    hint="title, status? failed|partial|unknown, not_done?, reason?, next?, items? [{label, status}]"))


# MARK: status (process-status)

STAGE_CODE = {"done": "d", "current": "c", "todo": "t", "failed": "f"}


def render_status(data, words):
    tone = data.get("tone") or "neutral"
    kind = {"ok": "ok", "warn": "warn", "bad": "bad", "neutral": "active"}.get(tone, "active")
    body = (f"<div class=kick>{D.esc(data['subtitle'])}</div>" if data.get("subtitle") else "") + _title(data)
    body += D.status_line(kind, data["state"]).replace("class=\"st", "style=\"font-size:17px;margin:2px 0 4px\" class=\"st")
    if data.get("eta"):
        body += D.kv([{"label": data.get("eta_label") or words["eta_label"], "value": data["eta"]}])
    if data.get("stages"):
        items = []
        for s in data["stages"]:
            code = STAGE_CODE.get(s.get("status") or "todo", "t")
            t = f"<small>{D.esc(s['time'])}</small>" if s.get("time") else ""
            items.append(f"<li class={code}><i></i><span>{D.esc(s['label'])}</span>{t}</li>")
        body += f"<ul class=\"tl {tone if tone in ('warn', 'bad') else ''}\">" + "".join(items) + "</ul>"
    body += D.kv(data.get("rows"), _fmt)
    updated = f"{words['updated_at']} {data['updated']}" if data.get("updated") else None
    body += D.meta(updated, data.get("ref")) + H.footer(data)
    return H.with_actions(body, D.COMPONENT_CSS, None, data, words, plain_first=True)


def text_status(data, words):
    lines = [f"{data['title']}: {data['state']}"]
    if data.get("eta"):
        lines.append(f"{data.get('eta_label') or words['eta_label']}: {data['eta']}")
    lines += [f"{'✓' if s.get('status') == 'done' else '→' if s.get('status') == 'current' else '·'} {s['label']}"
              + (f" ({s['time']})" if s.get("time") else "") for s in data.get("stages") or []]
    lines += _kv_text(data.get("rows"))
    if data.get("updated"):
        lines.append(f"{words['updated_at']} {data['updated']}")
    return "\n".join(lines)


def height_status(data):
    h = _base_height(data) + 30 + (35 if data.get("eta") else 0) + (18 if data.get("subtitle") else 0)
    h += sum(10 + 19 * _lines(s["label"], 30) for s in data.get("stages") or []) + (8 if data.get("stages") else 0)
    return h + _kv_height(data.get("rows")) + (24 if data.get("updated") or data.get("ref") else 0)


def _check_status(data):
    stages = data.get("stages") or []
    if sum(1 for s in stages if s.get("status") == "current") > 1:
        return ["data.stages: at most one current stage"]
    return []


_add(Template(
    "status", "where a tracked thing is now: its state, the stages, when to expect it, when it was updated",
    "'where is my order', 'is my reminder running', a delivery, a scheduled job, a request in review: the turn type "
    "process-status",
    "a task you are running in this conversation (progress, updated in place); a finished action (receipt)",
    {"title": REQ(S(60, description="the thing: 'Заказ 0123456-0001'")),
     "subtitle": S(60, description="its source, shown above: 'Ozon'"),
     "state": REQ(S(40, description="the state now, big: 'В пути'")),
     "tone": ENUM(["ok", "warn", "bad", "neutral"], description="ok = arrived/working, warn = delayed, bad = stopped"),
     "eta": S(40), "eta_label": S(30, description="default 'Ожидается'"),
     "stages": ARR(OBJ({"label": S(40), "status": ENUM(["done", "current", "todo", "failed"]), "time": S(20)},
                       ["label"]), 0, 6),
     "rows": KV_ROWS(4), "updated": S(30, description="when the status was read: 'сегодня 20:14'"), "ref": S(40),
     "actions": ACTIONS},
    {"title": "Заказ 0123456-0001", "subtitle": "Ozon", "state": "В пути", "eta": "23 декабря",
     "stages": [{"label": "Оформлен", "status": "done", "time": "17 дек"},
                {"label": "Передан в доставку", "status": "done", "time": "19 дек"},
                {"label": "В пути", "status": "current"}, {"label": "В пункте выдачи", "status": "todo"}],
     "updated": "сегодня 20:14"},
    render_status, text_status, check=_check_status,
    hint="title, state, tone?, eta?, stages [{label, status, time?}], updated?"))


# MARK: rows with links and actions (list, compare, cards): shared by the templates whose rows are records

from . import links as L  # noqa: E402

ROW_LINK = OBJ({"url": S(256, description="https:// only: a route (2GIS, Google/Yandex Maps), the record's page"),
                "open": ENUM(list(L.OPEN_MODES), description=L.OPEN_DESCRIPTION)}, ["url"],
               description="the row opens this link when tapped (a › at its end)")
ROW_ACTION = OBJ({"id": ID, "label": S(16, description="a verb: 'Отметить', 'Маршрут'")}, ["id", "label"],
                 description="a small button on the row: the tap comes to you as row:<id>")


def row_link_attr(link) -> str:
    """The row's data-u (the URL with its open marker), '' without a link."""
    if not isinstance(link, dict) or not link.get("url"):
        return ""
    url, _problem = L.widget_link(link["url"], link.get("open"))
    return f" data-u=\"{D.esc(url)}\"" if url else ""


def row_go(link) -> str:
    """The row's trailing mark: › opens in Relay, ↗ leaves it (external, app)."""
    if not isinstance(link, dict) or not link.get("url"):
        return ""
    return f"<span class=lgo>{'↗' if link.get('open') in ('external', 'app') else '›'}</span>"


def row_action_button(action) -> str:
    if not isinstance(action, dict) or not action.get("id"):
        return ""
    return f"<button type=button class=lra data-r=\"{D.esc(action['id'])}\">{D.esc(action['label'])}</button>"


def check_row_links(rows, path, link_key="link") -> list[str]:
    errors = []
    ids = []
    for i, r in enumerate(rows or []):
        if not isinstance(r, dict):
            continue
        if r.get(link_key):
            errors += W._check_link(r[link_key], f"{path}[{i}].{link_key}")
        if r.get("action"):
            ids.append(r["action"].get("id"))
            if not W._ID_RE.match(str(r["action"].get("id") or "")):
                errors.append(f"{path}[{i}].action.id: 1-12 letters, digits, - or _")
    if len(set(ids)) != len(ids):
        errors.append(f"{path}: each row's action.id must be unique (the tap says which row: row:<id>)")
    return errors


def row_action_ids(rows) -> list[str]:
    return [r["action"]["id"] for r in rows or [] if isinstance(r, dict) and isinstance(r.get("action"), dict)
            and r["action"].get("id")]


ROW_CSS = (
    ".lk{cursor:pointer}.lgo{flex:none;color:var(--sec);font-size:18px;margin-left:2px}"
    ".lra{font:inherit;font-size:13px;font-weight:600;border:0;border-radius:8px;background:var(--fill);color:var(--acc);"
    "padding:5px 9px;min-height:30px;margin-top:4px;cursor:pointer}.lra:disabled{color:var(--sec)}"
    ".lg{font-size:13px;font-weight:600;color:var(--sec);text-transform:none;margin:10px 0 0;padding-bottom:2px}"
    ".lg:first-child{margin-top:2px}"
    ".lmore{width:100%;margin-top:8px;background:var(--fill);color:var(--fg);min-height:40px}"
    ".li .lt em{display:block;font-style:normal;color:var(--sec);" + D._font("sub") + "}"
)

# The pager and the taps on rows: «Ещё N» shows the next page inside the card (the height stays that of the tallest
# page), a row with a link opens it, a row's button asks the bot (row:<id>), the same way a card's buttons do.
ROWS_JS = r"""(function(){var TW=window.TelegramWidget,P=__PAGES__,LEFT=__LEFT__,WM=__WMORE__,WT=__WTOP__,k=0;
function show(i){for(var j=0;j<P;j++){var e=document.getElementById('pg'+j);if(e)e.style.display=j==i?'':'none'}k=i;
var b=document.getElementById('lmore');if(b)b.textContent=LEFT[i]>0?WM.replace('{n}',LEFT[i]):WT}
document.addEventListener('click',function(ev){var t=ev.target;if(!t||!t.closest)return;
var m=t.closest('#lmore');if(m){show((k+1)%P);TW&&TW.HapticFeedback&&TW.HapticFeedback.selectionChanged&&TW.HapticFeedback.selectionChanged();return}
var r=t.closest('[data-r]');if(r){if(r.disabled||!TW||!TW.request)return;r.disabled=true;var lab=r.textContent;r.textContent='…';
TW.request('row:'+r.getAttribute('data-r')).then(function(){r.textContent='✓ '+lab},function(){r.disabled=false;r.textContent=lab});return}
var u=t.closest('[data-u]');if(u&&TW&&TW.openLink)TW.openLink(u.getAttribute('data-u'))});
show(0)})();"""


def rows_script(pages: int, left: list, words) -> str:
    return H.fill(ROWS_JS, {"PAGES": str(pages), "LEFT": H.js_json(left), "WMORE": H.js_json(words["show_more"]),
                            "WTOP": H.js_json(words["to_start"])})


def join_scripts(rows_js: str | None, script: str | None) -> str | None:
    if not rows_js:
        return script
    return rows_js + "\n" + (script or H.READY_SCRIPT)


# MARK: list (data-lookup)

LIST_PAGE_ROWS = 60

LIST_ITEM = OBJ({"title": S(60), "subtitle": S(80, description="the secondary line: an address, a date"),
                 "detail": S(80, description="a second small line: opening hours, where exactly"),
                 "value": VALUE, "value_sub": S(30),
                 "status": OBJ({"text": S(24), "tone": TONE}, ["text"]),
                 "icon": S(2, description="1-2 letters for the round mark (default: the title's initials)"),
                 "group": S(40, description="a section header: rows with the same group go together (a city, a day)"),
                 "link": ROW_LINK, "action": ROW_ACTION},
                ["title"])


def list_count(data) -> int:
    """How many records the list stands for: its rows and the ones left out (the number the text may give)."""
    return len(data.get("items") or []) + int(data.get("more") or 0)


def _row_height(it) -> int:
    """The taller of the row's two columns: the text (title, subtitle, detail) and the right one (value, status,
    the row's button)."""
    left = 20 * _lines(it["title"], 24) + (17 * _lines(it.get("subtitle"), 30) if it.get("subtitle") else 0) \
        + (17 * _lines(it.get("detail"), 30) if it.get("detail") else 0)
    right = (20 if it.get("value") is not None else 0) + (18 if it.get("status") else 0) + (36 if it.get("action") else 0)
    return 17 + max(34, left, right)


def _list_frame_height(data) -> int:
    return _base_height(data) + (26 if data.get("more") else 0) + (36 if data.get("total") else 0)


def list_pages(data) -> list[list[int]]:
    """The rows' indexes, page by page: as many rows as fit the bubble with the pager under them (a group's header
    counts, and a page that starts inside a group repeats its header)."""
    items = data.get("items") or []
    if not items:
        return [[]]
    frame = _list_frame_height(data)
    budget = W.MAX_HEIGHT_PX - frame - 48  # the «Ещё N» button
    if frame + sum(_row_height(i) for i in items) + sum(24 for g in _groups(items)) <= W.MAX_HEIGHT_PX:
        return [list(range(len(items)))]
    pages, cur, h, last_group = [], [], 0, None
    for n, it in enumerate(items):
        g = it.get("group")
        need = _row_height(it) + (24 if g and (g != last_group or not cur) else 0)
        if cur and h + need > budget:
            pages.append(cur)
            cur, h = [], 0
            need = _row_height(it) + (24 if g else 0)
        cur.append(n)
        h += need
        last_group = g
    if cur:
        pages.append(cur)
    return pages


def _groups(items):
    out, last = [], None
    for it in items:
        g = it.get("group")
        if g and g != last:
            out.append(g)
        last = g
    return out


def _list_row(it, avatars) -> str:
    av = f"<div class=av>{D.esc(it.get('icon') or D.initials(it['title']))}</div>" if avatars else ""
    sub = f"<small>{D.esc(it['subtitle'])}</small>" if it.get("subtitle") else ""
    det = f"<em>{D.esc(it['detail'])}</em>" if it.get("detail") else ""
    right = ""
    if it.get("value") is not None:
        right = D.esc(H.fmt_num(it["value"])) + (f"<small class=hint>{D.esc(it['value_sub'])}</small>"
                                                 if it.get("value_sub") else "")
    if it.get("status"):
        right += ("<br>" if right else "") + D.tone_word(it["status"].get("tone"), it["status"]["text"])
    act = row_action_button(it.get("action"))
    if act:
        right += ("<br>" if right else "") + act
    rv = f"<div class=lv>{right}</div>" if right else ""
    link = it.get("link")
    cls = "li lk" if row_link_attr(link) else "li"
    return f"<div class=\"{cls}\"{row_link_attr(link)}>{av}<div class=lt><b>{D.esc(it['title'])}</b>{sub}{det}</div>{rv}{row_go(link)}</div>"


def render_list(data, words):
    count = list_count(data)
    title = _title(data)
    if title and count > 1:  # the count comes from the rows, so the card and a number in the text agree
        title = title.replace("</h1>", f"<span class=cnt>{count}</span></h1>")
    body = title + _subtitle(data)
    items = data.get("items") or []
    avatars = data.get("avatars")
    if avatars is None:
        avatars = len(items) > 1 and not any(i.get("value") is not None for i in items) and \
            not any(i.get("group") for i in items)
    pages = list_pages(data)
    tallest = _pages_height(items, pages) if len(pages) > 1 else 0
    if items:
        html_pages = []
        for p, idx in enumerate(pages):
            rows, last_group = [], None
            for n in idx:
                it = items[n]
                g = it.get("group")
                if g and g != last_group:
                    rows.append(f"<div class=lg>{D.esc(g)}</div>")
                last_group = g
                rows.append(_list_row(it, avatars))
            hide = "" if p == 0 else "display:none;"
            # every page as tall as the tallest, so «Ещё N» does not move and the bubble does not jump
            style = hide + (f"min-height:{tallest}px" if tallest else "")
            html_pages.append(f"<div id=pg{p}" + (f" style=\"{style}\"" if style else "") + ">" + "".join(rows) + "</div>")
        body += "".join(html_pages)
        if len(pages) > 1:
            body += f"<button type=button class=lmore id=lmore>{D.esc(words['show_more'].format(n=len(items) - len(pages[0])))}</button>"
    else:
        body += f"<div class=empty>{D.esc(data.get('empty') or words['empty'])}</div>"
    if data.get("more"):
        body += f"<div class=meta>{D.esc(words['more_rows'].format(n=int(data['more'])))}</div>"
    if data.get("total"):
        body += (f"<div class=tot><span>{D.esc(data['total']['label'])}</span>"
                 f"<span>{D.esc(H.fmt_num(data['total']['value']))}</span></div>")
    body += H.footer(data)
    body, css, script = H.with_actions(body, D.COMPONENT_CSS + ROW_CSS, None, data, words, plain_first=True)
    needs_js = len(pages) > 1 or any(row_link_attr(i.get("link")) or i.get("action") for i in items)
    if needs_js:
        left = [len(items) - sum(len(p) for p in pages[:k + 1]) for k in range(len(pages))]
        script = join_scripts(rows_script(len(pages), left, words), script)
    return body, css, script


def text_list(data, words):
    lines = [data["title"]]
    last_group = None
    for it in data.get("items") or []:
        if it.get("group") and it["group"] != last_group:
            lines.append(it["group"] + ":")
        last_group = it.get("group")
        extra = [x for x in (H.fmt_num(it["value"]) if it.get("value") is not None else None,
                             (it.get("status") or {}).get("text")) if x]
        lines.append(f"- {it['title']}" + (f" ({it['subtitle']})" if it.get("subtitle") else "")
                     + (f", {it['detail']}" if it.get("detail") else "")
                     + (": " + ", ".join(extra) if extra else "")
                     + (f" — {it['link']['url']}" if isinstance(it.get("link"), dict) and it["link"].get("url") else ""))
    if not data.get("items"):
        lines.append(data.get("empty") or words["empty"])
    if data.get("more"):
        lines.append(f"+ {words['more']} {data['more']}")
    if data.get("total"):
        lines.append(f"{data['total']['label']}: {H.fmt_num(data['total']['value'])}")
    return "\n".join(lines)


def _pages_height(items, pages) -> int:
    heights = []
    for idx in pages:
        h, last = 0, None
        for n in idx:
            g = items[n].get("group")
            if g and g != last:
                h += 24
            last = g
            h += _row_height(items[n])
        heights.append(h)
    return max(heights) if heights else 0


def height_list(data):
    items = data.get("items") or []
    pages = list_pages(data)
    if not items:
        return _list_frame_height(data) + 50
    return _list_frame_height(data) + _pages_height(items, pages) + (48 if len(pages) > 1 else 0)


def _check_list(data):
    return check_row_links(data.get("items"), "data.items")


_add(Template(
    "list", "a list of records: uniform rows (a round mark, title, an address or detail line, a value or status), "
            "each row optionally a link (a route, a page) and a button, grouped under headers; long lists page inside "
            "the card («Ещё N»)",
    "'what apps do I have', 'my reminders', search results, places with addresses and hours, links to open: several "
    "records of one kind (the turn type data-lookup, and discover when the options are places or links). Give ALL "
    f"the records (up to {LIST_PAGE_ROWS}; with long route links about 40 fit the 32 KB card): the card pages them "
    "itself, never ask the person to say «more»; a "
    "link per row (link.url, link.open) instead of markdown links; group for sections (a city, a day); one list per "
    "answer, never split into several posts",
    "one record (details); options to choose between by attributes (compare); a single fact (text); 1-3 links (text)",
    {"title": REQ(TITLE), "subtitle": S(120), "items": ARR(LIST_ITEM, 0, LIST_PAGE_ROWS),
     "more": INT(0, description="how many more records exist beyond these (not given here)"),
     "total": OBJ({"label": S(30), "value": VALUE}, ["label", "value"], description="{label: 'Итого', value}"),
     "empty": S(80, description="what to say when there are none"),
     "avatars": dict(BOOL, description="round marks with initials (default: when no row has a value or group)"),
     "actions": ACTIONS},
    {"title": "Твои приложения в Relay", "items": [
        {"title": "Трекер воды", "subtitle": "Виджет на экране «Домой»", "status": {"text": "Обновлено", "tone": "ok"}},
        {"title": "Курс валют", "subtitle": "Хаб · обновляется каждый час"},
        {"title": "Список покупок", "subtitle": "12 пунктов"}], "more": 2},
    render_list, text_list, check=_check_list,
    hint="title, items [{title, subtitle?, detail?, value?, status?, group?, link? {url, open?}, action? {id, label}}] "
         "(all of them: it pages), more?, total?"))


# MARK: compare (discover, FORM-1)

COMPARE_OPTION = OBJ({"id": ID, "name": S(30), "badge": S(24, description="a short tag: 'Дешевле всего'"),
                      "value": dict(VALUE, description="the headline value (price) as your results give it"),
                      "cells": ARR(VALUE, 1, 6, description="one value per key, in order, only as your tool results "
                                                            "give it; '–' when you did not find it (never an estimate)"),
                      "note": S(80), "link": ROW_LINK, "action": ROW_ACTION}, ["name", "cells"])


def _compare_fits_table(data) -> bool:
    """Options as table columns only when they fit a phone without breaking words (FORM-1, sideways-table): two
    options, or three with short cells and names; otherwise one block per option."""
    opts = data["options"]
    cells = [len(H.fmt_num(c)) for o in opts for c in o["cells"]] + \
        [len(H.fmt_num(o["value"])) for o in opts if o.get("value") is not None]
    longest_word = max(len(w) for o in opts for w in o["name"].split()) if opts else 0
    if len(opts) == 2:
        return max(cells) <= 16 and longest_word <= 13 and max(len(k) for k in data["keys"]) <= 14
    if len(opts) == 3:
        return max(cells) <= 9 and longest_word <= 9 and max(len(k) for k in data["keys"]) <= 10
    return False


def _recommended(data):
    rec = data.get("recommended")
    for i, o in enumerate(data["options"]):
        if rec is not None and rec in (o.get("id"), o["name"]):
            return i
    return None


CMP_CSS = (
    ".ct{width:100%;border-collapse:collapse;font-size:14px}"
    ".ct th{font-weight:600;text-align:left;padding:0 6px 6px;vertical-align:top;font-size:14px}"
    ".ct th small{display:block;font-weight:600;font-size:12px}"
    ".ct td{padding:7px 6px;border-top:1px solid var(--sep);vertical-align:top;overflow-wrap:break-word;"
    "font-variant-numeric:tabular-nums}.ct td:first-child{color:var(--sec);padding-left:0}"
    ".ct th:first-child{padding-left:0}.ct th.r,.ct td.r{font-weight:600}"
    ".co{padding:10px 0 8px;border-top:1px solid var(--sep)}.co:first-of-type{border-top:0;padding-top:2px}"
    ".co .cn{display:flex;align-items:baseline;justify-content:space-between;gap:10px}"
    ".co .cn>div{min-width:0}.co .cn b{font-size:15px;font-weight:600;margin-right:6px}"
    ".co .cb{font-size:12px;font-weight:600;color:var(--sec);white-space:nowrap}.co .cb.r{color:var(--acc)}"
    ".co .cv{font-size:15px;font-weight:700;font-variant-numeric:tabular-nums;white-space:nowrap}"
    ".cg{display:grid;gap:6px 10px;margin-top:6px}.cg small{display:block;color:var(--sec);font-size:12px}"
    ".cg b{display:block;font-weight:500;font-size:14px;font-variant-numeric:tabular-nums;overflow-wrap:break-word}"
)


def render_compare(data, words):
    body = _title(data) + _subtitle(data)
    rec = _recommended(data)
    opts = data["options"]
    if _compare_fits_table(data):
        head = "<tr><th></th>" + "".join(
            f"<th{' class=r' if i == rec else ''}{row_link_attr(o.get('link'))}>{D.esc(o['name'])}"
            + (f" <span class=lgo>{'↗' if (o.get('link') or {}).get('open') in ('external', 'app') else '›'}</span>"
               if row_link_attr(o.get('link')) else "")
            + (f"<small style=\"color:var(--acc)\">\u2713 {D.esc(words['recommended'])}</small>" if i == rec else "")
            + (f"<small style=\"color:var(--sec)\">{D.esc(o['badge'])}</small>" if o.get("badge") else "")
            + "</th>" for i, o in enumerate(opts)) + "</tr>"
        rows = []
        if any(o.get("value") is not None for o in opts):
            rows.append("<tr><td></td>" + "".join(
                f"<td class=r style=\"font-size:16px\">{D.esc(H.fmt_num(o.get('value')) if o.get('value') is not None else '–')}</td>"
                for o in opts) + "</tr>")
        for k, key in enumerate(data["keys"]):
            rows.append(f"<tr><td>{D.esc(key)}</td>" + "".join(
                f"<td>{D.esc(H.fmt_num(o['cells'][k]))}</td>" for i, o in enumerate(opts))
                + "</tr>")
        if any(o.get("action") for o in opts):
            rows.append("<tr><td></td>" + "".join(f"<td>{row_action_button(o.get('action'))}</td>" for o in opts) + "</tr>")
        body += f"<table class=ct>{head}{''.join(rows)}</table>"
    else:
        blocks = []
        cols = 2 if len(data["keys"]) in (2, 4) else 3
        for i, o in enumerate(opts):
            badge = ((f"<span class=\"cb r\">\u2713 {D.esc(words['recommended'])}</span> " if i == rec else "")
                     + (f"<span class=cb>{D.esc(o['badge'])}</span>" if o.get("badge") else ""))
            val = f"<span class=cv>{D.esc(H.fmt_num(o['value']))}</span>" if o.get("value") is not None else ""
            cells = "".join(f"<div><small>{D.esc(key)}</small><b>{D.esc(H.fmt_num(o['cells'][k]))}</b></div>"
                            for k, key in enumerate(data["keys"]))
            note = f"<div class=meta>{D.esc(o['note'])}</div>" if o.get("note") else ""
            act = row_action_button(o.get("action"))
            blocks.append(("<div class=\"co lk\"" + row_link_attr(o.get('link')) + ">" if row_link_attr(o.get('link'))
                           else "<div class=co>")
                          + f"<div class=cn><div><b>{D.esc(o['name'])}</b>{badge}</div>{val}{row_go(o.get('link'))}</div>"
                          f"<div class=cg style=\"grid-template-columns:repeat({cols},minmax(0,1fr))\">{cells}</div>"
                          f"{note}{act}</div>")
        body += "<div>" + "".join(blocks) + "</div>"
    body += H.footer(data)
    body, css, script = H.with_actions(body, D.COMPONENT_CSS + CMP_CSS + ROW_CSS, None, data, words)
    if any(row_link_attr(o.get("link")) or o.get("action") for o in opts):
        script = join_scripts(rows_script(1, [0], words), script)
    return body, css, script


def text_compare(data, words):
    rec = _recommended(data)
    lines = [data["title"]]
    for i, o in enumerate(data["options"]):
        head = o["name"] + (f" — {H.fmt_num(o['value'])}" if o.get("value") is not None else "") + \
            (f" (✓ {words['recommended']})" if i == rec else (f" ({o['badge']})" if o.get("badge") else ""))
        lines.append(head)
        lines += [f"  {key}: {H.fmt_num(o['cells'][k])}" for k, key in enumerate(data["keys"])]
        if isinstance(o.get("link"), dict) and o["link"].get("url"):
            lines.append(f"  {o['link']['url']}")
    return "\n".join(lines)


def height_compare(data):
    h = _base_height(data)
    if _compare_fits_table(data):
        h += 30 + (30 if any(o.get("value") is not None for o in data["options"]) else 0)
        h += 44 if any(o.get("action") for o in data["options"]) else 0
        per = max(8, 34 // (len(data["options"]) + 1))
        h += sum(16 + 19 * max([_lines(k, per)] + [_lines(H.fmt_num(o["cells"][i]), per) for o in data["options"]])
                 for i, k in enumerate(data["keys"]))
        return h
    cols = 2 if len(data["keys"]) in (2, 4) else 3
    width = 34 if cols == 3 else 52  # characters per grid cell row at a 320 px bubble, per column: 96 px / 148 px
    for o in data["options"]:
        h += 18 + 22 * _lines(o["name"], 22) + (18 if o.get("note") else 0) + (38 if o.get("action") else 0)
        for r in range(0, len(data["keys"]), cols):
            h += 6 + 16 + 19 * max(_lines(H.fmt_num(c), width // cols) for c in o["cells"][r:r + cols])
    return h


def _check_compare(data):
    errors = _check_ids(data["options"], "data.options")
    n = len(data["keys"])
    for i, o in enumerate(data["options"]):
        if len(o["cells"]) != n:
            errors.append(f"data.options[{i}].cells: {len(o['cells'])} values for {n} keys (one per key, '–' for none)")
    if data.get("recommended") is not None and _recommended(data) is None:
        errors.append("data.recommended: not an option's id or name")
    return errors + check_row_links(data["options"], "data.options")


_add(Template(
    "compare", "options compared on the same attributes: a table when it fits the phone, else one block per option; "
               "your recommendation marked",
    "choosing between 2-4 products, plans, services or approaches (the turn type discover): the same keys for every "
    "option, the headline value (price) in value, recommended = the one you suggest",
    "the person's own records (list); one thing (details); a conclusion from numbers (say it in text)",
    {"title": REQ(TITLE), "subtitle": S(120),
     "keys": REQ(ARR(S(24), 1, 6, description="the attributes, in order: ['RAM', 'Диск', 'Трафик']")),
     "options": REQ(ARR(COMPARE_OPTION, 2, 4)),
     "recommended": S(30, description="the id or name of the option you recommend"), "actions": ACTIONS},
    {"title": "VPS для бота", "keys": ["RAM", "Диск", "Трафик"], "recommended": "hz",
     "options": [{"id": "hz", "name": "Hetzner CX22", "value": "€4,59/мес", "cells": ["4 ГБ", "40 ГБ", "20 ТБ"]},
                 {"id": "do", "name": "DigitalOcean", "value": "$6/мес", "cells": ["1 ГБ", "25 ГБ", "1 ТБ"]},
                 {"id": "tw", "name": "Timeweb", "value": "от 350 ₽", "cells": ["1 ГБ", "15 ГБ", "без лимита"]}]},
    render_compare, text_compare, check=_check_compare,
    hint="title, keys [..], options [{id?, name, value?, cells [one per key], badge?, link? {url, open?}, "
         "action? {id, label}}], recommended?"))


# MARK: quick replies (clarify): drawn as chips, kept as a choice's state (the same taps, the same answer_tap)

def quick_choice(data) -> dict:
    """quick_replies data as the choice template's data (style chips)."""
    question = "" if data.get("_hide_title") else data.get("question") or ""  # the caption carries it
    out = {"question": question, "options": [{k: o[k] for k in ("id", "label") if o.get(k)}
                                                               for o in data["options"]], "style": "chips"}
    for key in ("chosen", "closed", "lang"):
        if data.get(key) is not None:
            out[key] = data[key]
    out["other"] = data.get("other", True)
    return out


QR_JS = r"""var TW=window.TelegramWidget,W=__WORDS__,busy=0,err=0;
function e(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]})}
function st(){try{return JSON.parse(TW&&TW.publicData)||__DATA__}catch(x){return __DATA__}}
function ls(v){try{if(v===undefined)return localStorage.getItem('sent');localStorage.setItem('sent',v)}catch(x){}return null}
function render(){var d=st(),c=d.c,mine=ls(),o=d.o||[],h=d.q?'<div class=q>'+e(d.q)+'</div>':'',shut=!!d.z||c!=null||!!mine;
h+='<div class=chips>';for(var i=0;i<o.length;i++){var on=(c!=null?o[i][0]==c:mine==o[i][0]);
if(shut){h+='<span class="chip'+(on?' on':' gone')+'">'+(on?'✓ ':'')+e(o[i][1])+'</span>';continue}
h+='<button data-i="'+e(o[i][0])+'">'+e(o[i][1])+'</button>'}h+='</div>';
if(d.z)h+='<div class=cs>'+e(d.z)+'</div>';else if(busy)h+='<div class=cs>'+e(W.sending)+'</div>';
else if(err)h+='<div class="cs'+(err>1?'':' bad')+'">'+e(err>1?W.not_here:W.failed_send)+'</div>';
else if(!shut&&d.x!==0)h+='<div class=cs>'+e(d.x||W.other)+'</div>';
document.getElementById('o').innerHTML=h}
document.addEventListener('click',function(ev){var b=ev.target&&ev.target.closest&&ev.target.closest('button[data-i]');if(!b||busy||!TW||!TW.request)return;var d=st(),id=b.getAttribute('data-i');if(d.z||d.c!=null||ls())return;
busy=1;err=0;render();TW.HapticFeedback&&TW.HapticFeedback.impactOccurred('light');
TW.request('choice:'+id).then(function(){busy=0;ls(id);render()},function(x){busy=0;err=x&&x.code=='NOT_ALLOWED'?2:1;render()})});
if(TW){TW.onEvent('publicDataChanged',render)}render();TW&&TW.ready()"""


def render_quick(state, words, data):
    keys = ("other", "sending", "failed_send", "not_here")
    css = D.COMPONENT_CSS + ".q{font-size:15px;font-weight:600;margin:0 0 6px}.cs{font-size:13px;color:var(--sec);" \
                            "margin-top:8px}.cs.bad{color:var(--bad)}"
    return "<div id=o></div>", css, H.live_script(QR_JS, state, {k: words[k] for k in keys})


def text_quick(data, words):
    return ((data.get("question") or "") + "\n" + " · ".join(o["label"] for o in data["options"])).strip()


def height_quick(data):
    h = 22 + (24 * _lines(data.get("question"), 32) + 6 if data.get("question") else 0)
    chars = sum(len(o["label"]) + 5 for o in data["options"])
    return h + 52 * max(1, -(-chars // 34)) + 26


_add(Template(
    "quick_replies", "2-4 short answers as chips under one line: a tap answers for the person (they can still write)",
    "a clarifying question with a few likely short answers ('Когда напомнить?' → 'Через час', 'Вечером', 'Завтра "
    "утром'); a next step that is not obvious. The tap comes to you as choice:<id>",
    "options that need a detail line or a recommendation (choice); open questions (ask in text); offers after every "
    "answer (offer-tail)",
    {"question": REQ(S(100, description="the question the chips answer; it becomes the caption under the chips (the "
                                        "chips are never repeated as text)")),
     "options": REQ(ARR(OBJ({"id": ID, "label": S(24)}, ["label"]), 2, 4)),
     "chosen": S(12), "closed": S(60), "other": dict(BOOL, description="show 'Or answer in the chat' (default true)")},
    {"question": "Когда напомнить полить цветы?", "options": [
        {"id": "1h", "label": "Через час"}, {"id": "eve", "label": "Сегодня в 19:00"},
        {"id": "tmr", "label": "Завтра в 9:00"}]},
    render_quick, text_quick, live=True, actions=False, hint="question?, options [{id, label}] 2-4"))


# MARK: proactive (the agent comes by itself)

def render_proactive(data, words):
    body = f"<div class=kick>{D.esc(data['kicker'])}</div>" + _title(data) + _value_html(data)
    if data.get("delta"):
        body += H.delta_html(data)
    if data.get("text"):
        body += f"<div class=para>{D.esc(data['text'])}</div>"
    body += D.meta(data.get("basis")) + H.footer(data)
    return H.with_actions(body, D.COMPONENT_CSS + ".kd{font-size:13px;font-weight:600}", None, data, words,
                          plain_first=True)


def text_proactive(data, words):
    lines = [f"{data['kicker']}: {data['title']}"]
    if data.get("value") is not None:
        lines.append(H.fmt_num(data["value"], data.get("unit") or "") + (f" ({data['delta']})" if data.get("delta") else ""))
    lines += [x for x in (data.get("text"), data.get("basis")) if x]
    return "\n".join(lines)


def height_proactive(data):
    return _base_height(data) + 20 + _value_height(data) + (20 if data.get("delta") else 0) + \
        (10 + 19 * _lines(data.get("text"), 38) if data.get("text") else 0) + (24 if data.get("basis") else 0)


def _check_proactive(data):
    if len(data.get("actions") or []) > 2:
        return ["data.actions: one main action at most (and a dismiss)"]
    return []


_add(Template(
    "proactive", "a message you bring by yourself: what it is about, one thought (a value and its change), what it "
                 "is based on, one action",
    "a reminder or a scheduled check firing, something you watched for changed, a suggestion at the right moment "
    "(the turn type proactive). One thought; say what it is based on",
    "an answer to their question (the matching template); several unrelated news (one at a time)",
    {"kicker": REQ(S(40, description="what it is about, above the title: 'Курс доллара', 'Напоминание'")),
     "title": REQ(S(80)), "value": VALUE, "unit": S(12), "value_label": S(60), "delta": S(24),
     "delta_tone": ENUM(["ok", "bad", "hint"]), "text": S(200),
     "basis": S(100, description="what it is based on: 'По данным ЦБ на 19 декабря'"), "actions": ACTIONS},
    {"kicker": "Курс доллара", "title": "Доллар опустился ниже 90 ₽", "value": "89,40 ₽", "delta": "−1,2% за день",
     "delta_tone": "hint", "basis": "Курс ЦБ на 20 декабря · сообщу, если ниже 90",
     "actions": [{"id": "stop", "label": "Больше не следить"}]},
    render_proactive, text_proactive, check=_check_proactive,
    hint="kicker, title, value?, delta?, text?, basis, actions? (one)"))


# MARK: screen_offer (offer to put it on the person's screen)

def offer_actions(data, words):
    return [{"id": "add", "label": data.get("add_label") or words["add_screen"], "after": words["adding"]},
            {"id": "no", "label": data.get("no_label") or words["not_now"],
             "after": f"{words['no_more_offers']}: «{data['preview']['title']}»"[:60], "kind": "no"}]


LIVE_SOURCE_RE = re.compile(r"([a-z0-9-]+\.[a-z]{2,}\b|\bapi\b|https?://|relay_|трек|tracking|отслежив|приложени|"
                            r"\bapp\b|виджет|widget|биржа|exchange|цб|cbr|kraken|binance|github|"
                            r"геопозиц|местоположен|\blocation\b|\bgps\b)", re.I)
DEAD_SOURCE_RE = re.compile(r"(по тво|с тво|твои[мх]? (слов|данн)|ты (сказал|написал|сообщил)|со слов|вручную|"
                            r"не подключ|не обновля|без (авто)?обновлен|нет (авто)?обновлен|manual|you (said|told)|"
                            r"from you|not (auto)?updat|no (auto)?update)", re.I)


def check_offer(data) -> list[str]:
    """GENU-107/209: a tile is offered only if it can stay current: a live source it is re-read from (a site, an API,
    a tracking number, an app), or a countdown (it counts itself). A date or a status the person typed cannot update,
    and a source that says so is no source."""
    from . import screen_offers
    source = str(data.get("source") or "").strip()
    if screen_offers.offer_key(data).startswith("countdown:") or (
            LIVE_SOURCE_RE.search(source) and not DEAD_SOURCE_RE.search(source)):
        return []
    return ["data.source: an offer is only for something that stays current on the screen: name where it is re-read "
            "from ('cbr.ru, раз в час', 'трек Почты России через API'): a site, an API or an app. A date or status the "
            "person told you cannot "
            "update: do not offer it, answer in text (and never credit their words to a service)"]


def offer_question(data, words) -> str:
    return data.get("title") or words["offer_q"].format(t=data["preview"]["title"])


def render_offer(data, words):
    where = words["where_home"] if data.get("where") == "home" else words["where_hub"]
    p = data["preview"]
    body = f"<div class=kick>{D.esc(where)}</div>" + _title(dict(data, title=offer_question(data, words)))
    body += (f"<div class=tile><div class=tk>{D.esc(p['title'])}</div><div class=tv>{D.esc(H.fmt_num(p['value']))}</div>"
             + (f"<div class=ts>{D.esc(p['sub'])}</div>" if p.get("sub") else "") + "</div>")
    if data.get("why"):
        body += f"<div class=meta>{D.esc(data['why'])}</div>"
    return H.with_actions(body, D.COMPONENT_CSS, None, dict(data, actions=offer_actions(data, words)), words)


def text_offer(data, words):
    p = data["preview"]
    return "\n".join(x for x in (offer_question(data, words), f"{p['title']}: {H.fmt_num(p['value'])}", data.get("why"),
                                 f"[{data.get('add_label') or words['add_screen']}] [{data.get('no_label') or words['not_now']}]")
                     if x)


def height_offer(data):
    return 22 + 20 + 21 * _lines(data.get("title") or data["preview"]["title"] + "x" * 30, 30) + 6 + 84 + (22 if data["preview"].get("sub") else 0) + \
        (8 + 17 * _lines(data.get("why"), 42) if data.get("why") else 0) + 58


_add(Template(
    "screen_offer", "a one-tap offer to put something the person keeps checking on their screen (a Hub tile or a Home "
                    "Screen widget): a preview of the tile, «Добавить на экран», «Не надо»",
    "after you answered about something they will keep checking and that can stay current on the screen (a rate or "
    "price you can re-read, a countdown, a job you poll, a delivery with a tracking source, the nearest of a set of "
    "places they will keep visiting: source 'геопозиция телефона', where: home, then a list with bind): at most once "
    "per topic. "
    "Write your answer as your reply: the card follows it. On act:add (or a yes in words: data {answer: 'add'}) post "
    "it with relay_hub_post (or relay_home_widget_post) and confirm with a receipt; on act:no (or a no in words: data "
    "{answer: 'no'}) nothing more about it",
    "one-off answers; anything they did not show they follow; a second offer in the same topic; a subject they "
    "declined (the tool refuses those)",
    {"subject": S(40, description="optional: what it shows, if the preview does not say it (the plugin derives the "
                                  "memory key itself: a currency pair, a tracking number, a date)"),
     "title": S(60, description="optional: the question (default «Показывать «<preview.title>» на экране?»)"),
     "source": S(120, description="where the value comes from and how it stays current: 'cbr.ru, раз в час'"),
     "preview": REQ(OBJ({"title": S(30), "value": VALUE, "sub": S(40)}, ["title", "value"],
                        description="what the tile will show now")),
     "where": ENUM(["hub", "home"], description="hub (default): a Relay Hub tile; home: a Home Screen widget, seen "
                                                "without unlocking: never balances, debts or other private values "
                                                "there (MOD-3)"),
     "why": S(100, description="how it stays current and when it goes: 'Обновляю каждый час, уберу 15 января'"),
     "add_label": S(24), "no_label": S(20)},
    {"preview": {"title": "Доллар · ЦБ", "value": "90,46 ₽", "sub": "на 19 декабря"},
     "source": "cbr.ru, раз в день", "why": "Плитка в Хабе, обновляю раз в день. Уберу, когда скажешь."},
    render_offer, text_offer, actions=False, check=lambda d: check_offer(d),
    hint="preview {title, value, sub?}, source (where it updates from; a countdown needs none), where? hub|home, why?"))


# The object card (details) under its taxonomy name: same template.
HEIGHTS = {"receipt": height_receipt, "confirm": height_confirm, "error": height_error, "status": height_status,
           "list": height_list, "compare": height_compare, "quick_replies": height_quick,
           "proactive": height_proactive, "screen_offer": height_offer}
for _name, _fn in HEIGHTS.items():
    W.TEMPLATES[_name].estimate = _fn

# Captions: an action card's caption defaults to a line made from its data (it shows in the chat list and in clients
# without widgets); the person still gets your one-line reply.
DEFAULT_CAPTION = {  # the card's headline, which the card then leaves out (widget_templates.build)
    "receipt": lambda d, w: d["title"],
    "confirm": lambda d, w: d["title"],
    "error": lambda d, w: d["title"],
    "status": lambda d, w: d["title"],
    "proactive": lambda d, w: d["title"],
    "screen_offer": lambda d, w: offer_question(d, w),
    "quick_replies": lambda d, w: d["question"],
}
for _name, _fn in DEFAULT_CAPTION.items():
    W.TEMPLATES[_name].default_caption = _fn

W.EXAMPLE_CAPTIONS.update({
    "list": "У тебя 5 приложений; трекер воды обновился сегодня.",
    "compare": "Hetzner даёт больше всего памяти за свои деньги; DigitalOcean проще, но в 4 раза меньше RAM.",
})

# Intents: the turn type or the presentation the model has in mind, mapped to a template, so it can pick by what the
# turn is ("a receipt for a done action") as well as by the shape's name.
INTENTS = {
    "accordion": "accordion", "expandable": "accordion", "disclosure": "accordion",
    "act-done": "receipt", "act-low": "receipt", "done": "receipt", "receipt": "receipt",
    "act-high": "confirm", "confirm": "confirm", "act-protective": "confirm",
    "failure": "error", "partial": "error", "error": "error",
    "process-status": "status", "status": "status", "tracking": "status",
    "task": "progress", "progress": "progress",
    "data-lookup": "list", "list": "list", "records": "list",
    "object-card": "details", "object": "details", "card": "details", "details": "details", "metric": "details",
    "discover": "compare", "compare": "compare", "options": "compare",
    "chart": "chart", "trend": "chart", "numbers": "chart",
    "clarify": "choice", "choice": "choice", "decision": "choice", "poll": "choice",
    "quick-replies": "quick_replies", "quick_replies": "quick_replies", "suggestions": "quick_replies",
    "proactive": "proactive", "screen-offer": "screen_offer", "screen_offer": "screen_offer", "offer": "screen_offer",
    "guide": "steps", "steps": "steps", "how-to": "steps", "change": "diff", "diff": "diff",
    "before-after": "before_after", "layout": "before_after", "pipeline": "flow", "flow": "flow",
    "protocol": "sequence", "sequence": "sequence", "where": "annotated", "code": "code",
}

# MARK: field-name variants (GENU-006): the shapes models send on a first call, mapped before validation, so the card
# posts instead of coming back with a schema error. Each mapping is listed in the result's "accepted".

_ID_OK = __import__("re").compile(r"^[A-Za-z0-9_-]{1,12}$")


def _slug_id(text, taken) -> str:
    import re as _re
    base = _re.sub(r"[^a-z0-9]+", "-", str(text or "").lower()).strip("-")[:12] or "o"
    out, n = base, 2
    while out in taken:
        out, n = f"{base[:10]}{n}", n + 1
    taken.add(out)
    return out


def _options(items, accepted, path, label_keys=("label", "text", "title", "name", "value")):
    """Options as strings or with another label key become {id, label}; ids that are missing or too long are made."""
    if not isinstance(items, list):
        return items
    out, taken = [], set()
    for i, o in enumerate(items):
        if isinstance(o, (str, int, float)):
            o = {"label": str(o)}
            accepted.append(f"{path}[{i}]: a string became {{label}}")
        elif isinstance(o, dict) and "label" not in o:
            for k in label_keys[1:]:
                if k in o:
                    o = dict(o, label=o.pop(k))
                    accepted.append(f"{path}[{i}].{k} → label")
                    break
        if isinstance(o, dict):
            oid = o.get("id")
            if oid is not None and not _ID_OK.match(str(oid)):
                o = dict(o, id=_slug_id(oid, taken))
                accepted.append(f"{path}[{i}].id shortened to {o['id']}")
            elif oid is None and isinstance(items[i], (str, int, float)):  # made from a string: give it an id
                o = dict(o, id=_slug_id(o.get("label"), taken))
            elif oid is not None:
                taken.add(str(oid))
        out.append(o)
    return out


ALIASES = {
    "accordion": {"steps": "sections", "items": "sections"},  # template -> {variant: canonical}
    "screen_offer": {"description": "why", "body": "why", "text": "why", "reason": "why", "target": "where",
                     "destination": "where", "place": "where", "question": "title", "key": "subject"},
    "receipt": {"details": "rows", "fields": "rows", "summary": "subtitle", "id": "ref", "when": "time"},
    "error": {"message": "reason", "why": "reason", "next_step": "next", "what_next": "next", "nothing_changed": "not_done"},
    "status": {"status": "state", "eta_text": "eta", "steps": "stages", "updated_at": "updated"},
    "list": {"rows": "items", "records": "items", "header": "title"},
    "compare": {"attributes": "keys", "columns": "keys", "items": "options", "recommend": "recommended"},
    "confirm": {"question": "title", "button": "confirm_label", "action": "confirm_label", "details": "rows"},
    "proactive": {"label": "kicker", "topic": "kicker", "based_on": "basis", "source": "basis"},
    "quick_replies": {"title": "question", "choices": "options", "replies": "options"},
    "choice": {"title": "question", "choices": "options"},
}
WHERE = {"hub": "hub", "хаб": "hub", "home": "home", "home_screen": "home", "home screen": "home", "домой": "home",
         "главный экран": "home", "homescreen": "home"}


def normalize(name: str, data: dict) -> tuple[dict, list[str]]:
    accepted: list[str] = []
    for variant, canon in ALIASES.get(name, {}).items():
        if variant in data and canon not in data and not (name == "status" and variant == "status"
                                                           and isinstance(data[variant], dict)):
            data[canon] = data.pop(variant)
            accepted.append(f"{variant} → {canon}")
    if name == "accordion" and isinstance(data.get("sections"), list):
        for row in data["sections"]:
            if not isinstance(row, dict):
                continue
            for variant, key in (("heading", "title"), ("label", "title"), ("text", "detail"), ("body", "detail")):
                if variant in row and key not in row:
                    row[key] = row.pop(variant)
                    accepted.append(f"sections[].{variant} → {key}")
    if name == "screen_offer":
        if "preview" not in data and ("value" in data or "label" in data):
            data["preview"] = {"title": str(data.pop("label", "") or data.get("title") or "")[:30],
                               "value": data.pop("value", "")}
            accepted.append("value/label → preview")
        if isinstance(data.get("where"), str):
            data["where"] = WHERE.get(data["where"].strip().lower(), data["where"])
        if isinstance(data.get("source"), dict):  # v7: {"kind": "countdown", "date": "2027-01-15"}
            data["source"] = ", ".join(f"{v}" for v in data["source"].values() if v not in (None, ""))[:120]
            accepted.append("source {…} → text")
    if name in ("receipt", "error", "status", "confirm") and isinstance(data.get("rows"), dict):
        data["rows"] = [{"label": str(k), "value": v} for k, v in data["rows"].items()]
        accepted.append("rows {label: value} → [{label, value}]")
    if name in ("choice", "quick_replies"):
        data["options"] = _options(data.get("options"), accepted, "options")
    if name == "list" and isinstance(data.get("items"), list):
        data["items"] = [({"title": str(x)} if isinstance(x, (str, int, float)) else
                          (dict(x, title=x.pop("name")) if isinstance(x, dict) and "title" not in x and "name" in x
                           else x)) for x in data["items"]]
        # A Home Screen list's row ({label, …}, home_lists.py) written as a chat list's row: the same record.
        for x in data["items"]:
            if isinstance(x, dict) and "title" not in x and isinstance(x.get("label"), (str, int, float)):
                x["title"] = str(x.pop("label"))
                accepted.append("label → title")
    if name in ("list", "compare"):
        rows = data.get("items" if name == "list" else "options")
        for x in rows if isinstance(rows, list) else []:
            if not isinstance(x, dict):
                continue
            if "link" not in x and isinstance(x.get("url"), str):
                x["link"] = {"url": x.pop("url")}
                if x.get("open") is not None:
                    x["link"]["open"] = x.pop("open")
                accepted.append("url → link {url}")
            elif isinstance(x.get("link"), str):
                x["link"] = {"url": x["link"]}
                accepted.append("link '…' → link {url}")
            link = x.get("link")
            if isinstance(link, dict) and "fallback" in link:
                # The row link of a Home Screen list ({url, open?, fallback?}, home_lists.py) is the same link: a
                # chat card opens https only, so an app's own scheme gives way to its https fallback.
                fallback = str(link.pop("fallback") or "").strip()
                if fallback.lower().startswith("https://") and not str(link.get("url") or "").lower().startswith("https://"):
                    link["url"] = fallback
                    accepted.append("link.url (an app scheme) → link.fallback (a chat card opens https only)")
                else:
                    accepted.append("link.fallback dropped (a chat card's link is https already)")
    if name == "compare" and isinstance(data.get("options"), list):
        taken = set()
        for i, o in enumerate(data["options"]):
            if not isinstance(o, dict):
                continue
            if "name" not in o and ("label" in o or "title" in o):
                o["name"] = o.pop("label", None) or o.pop("title")
                accepted.append(f"options[{i}].label → name")
            if "cells" not in o and "values" in o:
                o["cells"] = o.pop("values")
                accepted.append(f"options[{i}].values → cells")
            if o.get("id") is not None and not _ID_OK.match(str(o["id"])):
                old = o["id"]
                o["id"] = _slug_id(old, taken)
                if data.get("recommended") == old:
                    data["recommended"] = o["id"]
                accepted.append(f"options[{i}].id shortened to {o['id']}")
    return data, accepted


# QA variants (tools/relay-genui-eval/shots.py): minimal data, empty states, long Russian text, long numbers.
LONG_RU = "Очень длинное название, которое не помещается в одну строку на узком телефоне и должно переноситься"
QA_VARIANTS = {
    "receipt": [
        ("minimal", {"title": "Записал в память"}, None),
        ("long", {"title": LONG_RU[:80], "value": "12 345 678,90", "unit": "₽", "status": "processing",
                  "rows": [{"label": "Получатель с длинным именем", "value": "Константинопольская Александра Вячеславовна"},
                           {"label": "Счёт", "value": "40817810099910004312"}], "time": "19 декабря 2026, 23:59:59",
                  "ref": "OP-2026-12-19-000123456"}, None),
        ("cancelled", {"title": "Напоминание отменено", "status": "cancelled",
                       "rows": [{"label": "Было", "value": "Сегодня в 23:30"}]}, None),
    ],
    "confirm": [
        ("minimal", {"title": "Удалить приложение «Трекер воды»?", "effect": "Виджет и данные пропадут с телефона.",
                     "irreversible": True, "destructive": True, "confirm_label": "Удалить"}, None),
        ("money", {"title": "Перевести маме?", "value": "5 000 ₽", "rows": [
            {"label": "Кому", "value": "Мама, •• 4312"}, {"label": "Откуда", "value": "Дебетовая •• 0042"},
            {"label": "Комиссия", "value": "0 ₽"}], "irreversible": True, "confirm_label": "Перевести 5 000 ₽",
            "expires": "Действует до 20:45"}, None),
    ],
    "error": [
        ("partial", {"title": "Добавил 2 из 3 товаров в корзину", "status": "partial", "items": [
            {"label": "Молоко 3,2%", "status": "done"}, {"label": "Хлеб бородинский", "status": "done"},
            {"label": "Сыр «Российский» 200 г", "status": "failed"}],
            "reason": "Сыра нет в наличии в твоём магазине.", "next": "Могу подобрать похожий сыр.",
            "actions": [{"id": "swap", "label": "Подобрать замену"}]}, None),
        ("unknown", {"title": "Не знаю, ушло ли сообщение", "status": "unknown",
                     "not_done": "Повторно отправлять не стал, чтобы не продублировать.",
                     "next": "Проверю статус через минуту и напишу."}, None),
    ],
    "status": [
        ("minimal", {"title": "Напоминание «Пить воду»", "state": "Работает", "tone": "ok",
                     "rows": [{"label": "Следующее", "value": "завтра в 12:00"}, {"label": "Повтор", "value": "каждый день"}]},
         None),
        ("delayed", {"title": "Посылка RR123456789RU", "subtitle": "Почта России", "state": "Задерживается",
                     "tone": "warn", "eta": "ещё 2–3 дня", "stages": [
                         {"label": "Принята", "status": "done", "time": "10 дек"},
                         {"label": "Покинула сортировочный центр в Москве", "status": "done", "time": "14 дек"},
                         {"label": "Прибыла в место вручения", "status": "todo"}], "updated": "сегодня 09:12"}, None),
    ],
    "list": [
        ("empty", {"title": "Напоминания", "items": [], "empty": "Напоминаний нет. Скажите, о чём напомнить."},
         "Напоминаний пока нет."),
        ("values", {"title": "Траты за неделю", "items": [
            {"title": "Такси", "subtitle": "6 поездок", "value": "4 320 ₽"},
            {"title": "Кафе и рестораны", "subtitle": "4 чека", "value": "3 180 ₽"},
            {"title": "Супермаркеты", "subtitle": "Перекрёсток, ВкусВилл", "value": "12 840,50 ₽"}],
            "total": {"label": "Итого", "value": "20 340,50 ₽"}}, "За неделю 20 340,50 ₽, больше всего — на супермаркеты."),
        ("eight", {"title": "Мои плитки в Хабе", "items": [
            {"title": t, "status": {"text": s, **({"tone": tn} if tn else {})}} for t, s, tn in (
                ("Курс доллара", "Обновлено", "ok"), ("Погода в Москве", "Обновлено", "ok"),
                ("Посылка с Ozon", "Задерживается", "warn"), ("Сборка Relay", "Ошибка", "bad"),
                ("Шаги за день", "Обновлено", "ok"), ("До отпуска", "Обновлено", "ok"),
                ("Биткоин", "Нет данных", None), ("Сервер бота", "Работает", "ok"))]},
         "8 плиток: посылка задерживается, сборка Relay упала."),
    ],
    "compare": [
        ("stacked", {"title": "iPhone 17 Pro или Pixel 10 Pro", "keys": ["Цена в США", "Камера", "Батарея", "Вес"],
                     "recommended": "Pixel 10 Pro", "options": [
                         {"name": "iPhone 17 Pro", "cells": ["$1 099", "48 Мп × 3", "до 31 ч видео", "204 г"]},
                         {"name": "Pixel 10 Pro", "badge": "Дешевле", "cells": ["$999", "50 + 48 + 48 Мп", "до 30 ч", "207 г"]}]},
         "Pixel на $100 дешевле при той же батарее; iPhone чуть легче."),
        ("four", {"title": "Тарифы облака на 2 ТБ", "keys": ["Цена", "Семья"], "options": [
            {"name": "iCloud+", "cells": ["899 ₽/мес", "до 5 человек"]},
            {"name": "Google One", "cells": ["$9,99/мес", "до 5 человек"]},
            {"name": "Яндекс 360", "cells": ["499 ₽/мес", "до 3 человек"]},
            {"name": "Dropbox Plus", "cells": ["$11,99/мес", "нет"]}]}, "Дешевле всего Яндекс 360, но семья только до 3 человек."),
    ],
    "quick_replies": [
        ("two", {"question": "Удалить напоминание?", "options": [{"id": "y", "label": "Да, удалить"},
                                                                 {"id": "n", "label": "Оставить"}]}, None),
        ("chosen", {"question": "Какую валюту показывать?", "options": [
            {"id": "usd", "label": "Доллар"}, {"id": "eur", "label": "Евро"}, {"id": "cny", "label": "Юань"},
            {"id": "all", "label": "Все три"}], "chosen": "eur"}, None),
    ],
    "proactive": [
        ("reminder", {"kicker": "Напоминание", "title": "Выпить таблетку", "text": "Напоминание на 23:30.",
                      "actions": [{"id": "done", "label": "Готово", "after": "Отмечено"}, {"id": "snooze", "label": "Через 15 минут", "after": "Напомню в 23:45"}]}, None),
    ],
    "screen_offer": [
        ("home", {"title": "Поставить отсчёт до отпуска на главный экран?", "where": "home", "preview": {"title": "До отпуска", "value": "27 дней", "sub": "15 января"},
                  "why": "Виджет сам обновляется каждый день."}, None),
        ("delivery", {"title": "Следить за заказом на экране?", "source": "трекинг Ozon, раз в час",
                      "preview": {"title": "Ozon · 0123456-0001", "value": "В пути", "sub": "Ожидается 23 декабря"},
                      "why": "Обновляю, когда меняется статус; уберу после получения."}, None),
    ],
    "details": [
        ("rate", {"title": "Курс доллара", "value": "90,46", "unit": "₽", "value_label": "ЦБ РФ на 19 декабря",
                  "trend": [92.1, 91.8, 91.2, 90.9, 91.0, 90.6, 90.46], "delta": "−0,15 ₽ за день", "delta_tone": "hint"},
         "Доллар по ЦБ — 90,46 ₽, за день −0,15 ₽."),
    ],
}
W.QA_VARIANTS = QA_VARIANTS

# Imported before widget_templates finished (widget_genui imported first): its tool texts were made without these
# templates; make them again.
if hasattr(W, "_tool_texts"):
    W._tool_texts()
