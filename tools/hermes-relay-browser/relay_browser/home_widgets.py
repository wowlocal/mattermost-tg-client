"""relay_home_widget_* — widgets for the person's phone Home Screen (docs/relay-home-widgets.md; server plugin 0.18.0,
feature ``home_widgets``).

A Home Screen widget is a card the bot makes for the person (a parcel's status, notes for the next meeting, a
pickleball scoreboard, the weather, a short checklist); the person puts it on their iPhone or Android Home Screen (or
the iPhone Lock Screen) from the widget gallery, and Relay's widget extension draws it natively from ``template`` +
``fields`` in small, medium and large. They live in their own space on the server, apart from the Hub's cards: no
html, no relevance, no mute, no default end.

Tools (toolset ``relay_apps``):

- ``relay_home_widget_post(slug, title, template, fields, visual?, link?, stale_after?, expires_in?,
  announce?, after_removal?)``: ``POST /v1/home/widgets`` (create, or replace the same slug). For a new card (or
  one the person asked back) the server posts, as you, a short message in the chat with Relay's «На экран «Домой»»
  button (``announce``: true also on a replace, false never).
- ``relay_home_widget_update(slug, fields?, title?, template?, visual?, link?, stale_after?, expires_in?)``:
  ``PATCH /v1/home/widgets/{slug}``; the server merges ``fields`` at the top level (a null drops a key), so the
  person's scoreboard taps between your read and your write are kept.
- ``relay_home_widget_remove(slug)``: ``DELETE /v1/home/widgets/{slug}``.
- ``relay_home_widget_list()``: ``GET /v1/home?user_id=&channel_id=``: your cards with their one-line value.

Templates: ``stat``, ``progress`` and ``list`` are the Hub's (lists up to 8 rows here); ``note`` {title?, text ≤ 600
characters, when? (a time with its offset), caption?, tone?}; ``scoreboard`` {title?, sides: [{name ≤ 20, score
0-9999} × 2], caption?, serving? 0|1, step? 1-100, tone?}. Fields are at most 2048 bytes as JSON. The one-line value
(``home_line``) follows infra/relay-browser/hub/home-vectors.json, shared with the iOS and Android widgets.

A home ``list`` may also be worked by the phone (home_lists.py; server plugin 0.26.0): rows with id, detail, lat/lon
and link; ``bind`` (sort by the phone's own distance, filter by the person's marks, limit, show distance and walking
minutes); an ``action`` (toggle or counter) on each row whose taps come back as ``row_state``: up to 30 rows and 6144
bytes then.
"""

from __future__ import annotations

import datetime
import json
import re
import urllib.parse
from decimal import Decimal

from . import PLUGIN_ROOT, _credentials, _request, _schema, _target
from . import home_lists
from . import hub
from . import links

TOOLSET = "relay_apps"

TEMPLATES = ("stat", "progress", "list", "note", "scoreboard")
MAX_NOTE = 600
MAX_NAME = 20
MAX_SCORE = 9999
MAX_STEP = 100
MAX_PER_BOT = 8
FEATURE = "home_widgets"
OLD_PLUGIN = ("the server's org.relaychat.browser plugin is older than 0.18.0 (no Home Screen widgets): update the "
              "server plugin; until then tell the person, or offer a Hub card (relay_hub_post) inside Relay")

HOW_TO_ADD = ("Tell the person how to add it, in one sentence: tap «На экран «Домой»» (“Add to Home Screen”) under "
              "the message about the widget for the steps; on the Home Screen long-press an empty spot → Edit → Add "
              "Widget → Relay → add it, then long-press the new widget → Edit Widget → Widget and pick this card. "
              "Only the person can add it: never say it was added or that it is on their screen.")
# HOME-010 (rc-2): Relay does not run an app's widget for a home card yet, so a card is never bound live: a bot that
# asks is told so (the server refuses it too) instead of promising a card the phone keeps current.
LIVE_UNSUPPORTED = ("live is not supported for Home Screen widgets yet (Relay does not run an app's widget for a home "
                    "card in this version): put the value in fields and keep it current with relay_home_widget_update "
                    "(a cron job for a value that changes on its own)")

HOW_TO_ADD_NO_POST = ("Tell the person how to add it, in one sentence: on the Home Screen long-press an empty spot → "
                      "Edit → Add Widget → Relay → add it, then long-press the new widget → Edit Widget → Widget and "
                      "pick this card (in Relay, Settings → Home Screen Widgets shows the same steps). Only the person "
                      "can add it: never say it was added or that it is on their screen.")

HOME_GUIDANCE = (
    "Home Screen widgets are cards for the person's phone Home Screen (iPhone and Android; on the iPhone also the "
    "Lock Screen), drawn natively by Relay in small, medium and large from a template and its fields, kept current by "
    "your updates (relay_home_widget_update, e.g. from a cron job; the phone does not refresh them itself yet, so "
    "there is no live binding). Use them when the person asks for a widget on the Home Screen (\"виджет на домашний "
    "экран\", \"на экран «Домой»\", \"виджет на рабочий стол телефона\", \"home screen widget\") or for something "
    "they want to see without opening Relay. For glanceable status inside Relay use the Hub (relay_hub_post); for "
    "something interactive or rich, an Apps widget (relay_app_push). Templates: stat {title?, value, unit?, caption?, "
    "delta?, trend?, spark? (<= 12 numbers), tone?}; progress {title?, steps? (<= 6), current?, percent?, eta?, "
    "caption?, tone?}; list {title?, rows: <= 8 of {label, value?, state?}}; note {title?, text (<= 600 characters; "
    "lines, \"• \" bullets), when? (a time with its offset, e.g. 2026-12-15T14:30:00+03:00: shown as \"in 25 min\"), "
    "caption?, tone?}; scoreboard {title?, sides: [{name, score}, {name, score}], caption?, serving? 0|1, step?} (the "
    "person scores with ± on the medium and large widget; never reset the scores unless they ask). tone: neutral, ok, "
    "warn, bad, info. A small widget shows one fact (title and the value line), medium and large show more (rows, "
    "steps, text): write for each size. A list can also be worked by the phone: rows with id, detail (a second line), "
    "lat/lon and link; bind {sort: distance, filter: {done: false}, limit, show: [distance, walk]} sorts by the "
    "phone's own distance (the location never reaches you) and hides marked rows; action {type: toggle, key, label: "
    "«Уже есть»} or {type: counter, key, label: «+1»} puts a button on each row, and the person's taps come back as "
    "row_state (up to 30 rows then): the nearest of a set of points, a checklist, a tally. For places, look addresses "
    "up with relay_geocode; a row's link {url, open: app, fallback} can be a walking route in a maps app. Never put a secret on a widget (codes, passwords, balances the person did not "
    "ask to show): it is visible on the Home Screen. One card per topic (its slug): update it rather than posting "
    "again; at most 8 of yours. Only the person can add a widget to their Home Screen: after posting, tell them how "
    "(the result's how_to_add) and never claim it was added. Remove a card (relay_home_widget_remove) when its topic "
    "is over and the person agrees.")


# MARK: the one-line value (infra/relay-browser/hub/home-vectors.json)


def _text(value) -> str:
    """A field as the card writes it: numbers in full (1240, 2.5, 0.00001; never an exponent), strings as they are."""
    if value is None or isinstance(value, bool):
        return ""
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if value != value or value in (float("inf"), float("-inf")):
            return ""
        if value.is_integer() and abs(value) < 1e18:
            return str(int(value))
        text = format(Decimal(repr(value)), "f")
        return text.rstrip("0").rstrip(".") if "." in text else text
    if isinstance(value, str):
        return value
    return ""


def _present(value) -> str:
    """The text when it is not blank, else ""."""
    text = _text(value)
    return text if text.strip() else ""


TIGHT_UNITS = ("%", "‰", "°", "°C", "°F")


def home_line(template: str, fields) -> str:
    """The card's one-line value (the same rules as the iOS and Android widgets)."""
    if not isinstance(fields, dict):
        return ""
    f = fields
    if template == "stat":
        value = _present(f.get("value"))
        if not value:
            return ""
        unit = _present(f.get("unit"))
        if unit:
            return value + unit if unit in TIGHT_UNITS else value + " " + unit
        caption = _present(f.get("caption"))
        return value + " " + caption if caption else value
    if template == "progress":
        steps = f.get("steps") if isinstance(f.get("steps"), list) else []
        current = f.get("current")
        label = ""
        if isinstance(current, (int, float)) and not isinstance(current, bool) and float(current).is_integer() \
                and 0 <= int(current) < len(steps):
            label = _present(steps[int(current)]).strip()
        percent = None
        if isinstance(f.get("percent"), (int, float)) and not isinstance(f.get("percent"), bool):
            percent = min(100.0, max(0.0, float(f["percent"])))
        elif label:
            percent = 100.0 if len(steps) <= 1 else int(current) * 100.0 / (len(steps) - 1)
        parts = [label] if label else []
        if percent is not None:
            parts.append(f"{int(percent + 0.5)}%")
        if parts:
            return " · ".join(parts)
        return _present(f.get("eta")).strip()
    if template == "list":
        rows = [r for r in (f.get("rows") or []) if isinstance(r, dict) and _present(r.get("label"))] \
            if isinstance(f.get("rows"), list) else []
        if not rows:
            return ""
        first = _text(rows[0]["label"])
        value = _present(rows[0].get("value"))
        line = first + " · " + value if value else first
        return line + (f" +{len(rows) - 1}" if len(rows) > 1 else "")
    if template == "note":
        for line in _text(f.get("text")).splitlines():
            if line.strip():
                return line.strip()
        return ""
    if template == "scoreboard":
        sides = f.get("sides") if isinstance(f.get("sides"), list) else []
        if len(sides) != 2 or not all(isinstance(s, dict) for s in sides):
            return ""
        a, b = sides
        return f"{_text(a.get('name')).strip()} {_text(a.get('score'))} : {_text(b.get('score'))} {_text(b.get('name')).strip()}".strip()
    return ""


# MARK: the new templates' fields

_WHEN = re.compile(r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2})(:\d{2}(?:\.\d+)?)?\s*(Z|z|[+-]\d{2}:?\d{2})$")


def parse_when(value) -> tuple[object, str | None]:
    """A note's time: an ISO 8601 time with its offset (normalised to 2026-12-15T14:30:00+03:00), or ms since 1970 (a
    number in seconds is taken as seconds); or the problem."""
    shape = ("when is a time with its offset, e.g. 2026-12-15T14:30:00+03:00 (the person's zone), or ms since 1970; "
             "a time without an offset is ambiguous")
    if isinstance(value, bool):
        return None, shape
    if isinstance(value, (int, float)):
        ms = int(value if value > 1e11 else value * 1000)
        return (ms, None) if ms > 0 else (None, shape)
    text = str(value or "").strip()
    match = _WHEN.match(text)
    if not match:
        return None, shape
    date, hm, seconds, offset = match.groups()
    seconds = seconds or ":00"
    offset = "+00:00" if offset in ("Z", "z") else (offset if ":" in offset else offset[:3] + ":" + offset[3:])
    whole = seconds.split(".")[0]
    try:
        datetime.datetime.strptime(f"{date}T{hm}{whole}", "%Y-%m-%dT%H:%M:%S")
        if not (0 <= int(offset[1:3]) <= 23 and 0 <= int(offset[4:6]) <= 59):
            raise ValueError
    except ValueError:
        return None, shape
    return f"{date}T{hm}{seconds}{offset}", None


def _int(value) -> int | None:
    n = hub._number(value)
    if n is None or (isinstance(n, float) and not n.is_integer()):
        return None
    return int(n)


def _sides(value) -> tuple[list | None, str | None]:
    """Two sides {name, score} from [{name, score}] | [["Мы", 0], ...] | ["Мы", "Они"] | {"Мы": 0, "Они": 0}."""
    value = hub._json_arg(value)
    if isinstance(value, dict):
        value = [{"name": k, "score": v} for k, v in value.items()]
    if not isinstance(value, list) or len(value) != 2:
        return None, "sides is exactly two sides: [{\"name\": \"Мы\", \"score\": 0}, {\"name\": \"Они\", \"score\": 0}]"
    out = []
    for index, side in enumerate(value):
        if isinstance(side, str):
            side = {"name": side}
        elif isinstance(side, (list, tuple)) and side:
            side = {"name": side[0], "score": side[1] if len(side) > 1 else 0}
        if not isinstance(side, dict):
            return None, f"sides[{index}] is {{name, score}}"
        name = " ".join(str(side.get("name") if side.get("name") is not None else "").split())
        if len(name) > MAX_NAME:
            return None, f"sides[{index}].name is at most {MAX_NAME} characters (\"{name[:MAX_NAME]}…\")"
        entry = {"name": name}
        if "score" in side and side["score"] is not None:
            score = _int(side["score"])
            if score is None or not 0 <= score <= MAX_SCORE:
                return None, f"sides[{index}].score is a whole number from 0 to {MAX_SCORE}"
            entry["score"] = score
        out.append(entry)
    return out, None


def normalize_home_fields(template: str, fields) -> tuple[dict | None, str | None]:
    """note and scoreboard fields, cleaned and checked (the other templates: hub.normalize_fields(home=True)); a side
    without a score gets 0 (relay_home_widget_update fills it from the card first)."""
    fields = hub._json_arg(fields)
    if not isinstance(fields, dict):
        return None, "fields is an object (the template's values)"
    f = {k: v for k, v in fields.items() if v is not None}
    for key in ("title", "caption"):
        if key in f and not isinstance(f[key], str):
            f[key] = str(f[key])
    if "tone" in f:
        tone = str(f["tone"]).strip().lower()
        if tone not in hub.TONES:
            return None, "tone is " + ", ".join(hub.TONES)
        f["tone"] = tone
    if template == "note":
        if "text" in f:
            text = f["text"]
            if isinstance(text, list):
                text = "\n".join("• " + str(x) if not str(x).startswith("•") else str(x) for x in text)
            text = str(text)
            if len(text) > MAX_NOTE:
                return None, f"text is {len(text)} characters; at most {MAX_NOTE} (keep what matters for the meeting)"
            f["text"] = text
        if "when" in f:
            when, problem = parse_when(f["when"])
            if problem:
                return None, problem
            f["when"] = when
        if not str(f.get("text") or "").strip() and "when" not in f:
            return None, "a note needs fields.text (lines, \"• \" bullets) and/or fields.when"
    elif template == "scoreboard":
        if "sides" not in f:
            return None, "a scoreboard needs fields.sides: [{\"name\": \"Мы\", \"score\": 0}, {\"name\": \"Они\", \"score\": 0}]"
        sides, problem = _sides(f["sides"])
        if problem:
            return None, problem
        for side in sides:
            side.setdefault("score", 0)
        f["sides"] = sides
        if "serving" in f:
            serving = _int(f["serving"])
            if serving not in (0, 1):
                return None, "serving is the side serving: 0 (the first) or 1"
            f["serving"] = serving
        if "step" in f:
            step = _int(f["step"])
            if step is None or not 1 <= step <= MAX_STEP:
                return None, f"step is what ± adds: 1 to {MAX_STEP} (default 1)"
            f["step"] = step
    else:
        return None, "template is " + ", ".join(TEMPLATES)
    size = hub.utf8_len(hub.compact(f))
    if size > hub.HOME_MAX_FIELDS_BYTES:
        return None, f"fields are {size} bytes as JSON; at most {hub.HOME_MAX_FIELDS_BYTES} (shorten the text)"
    return f, None


def normalize_fields(template: str, fields) -> tuple[dict | None, str | None]:
    """A home card's fields for any of its templates."""
    if template not in TEMPLATES:
        if template in ("chart", "snapshot"):
            return None, f"the {template} template is not available for Home Screen widgets yet: use " + ", ".join(TEMPLATES)
        return None, "template is " + ", ".join(TEMPLATES)
    if template == "list":
        # Rows the phone binds: ids, details, coordinates, links, bind, a row action and its row_state (home_lists.py).
        return home_lists.normalize(fields)
    return hub.normalize_fields(template, fields, home=True)


def infer_template(fields) -> str | None:
    if isinstance(fields, dict):
        if "sides" in fields:
            return "scoreboard"
        if "text" in fields or "when" in fields:
            return "note"
    return hub.infer_template(fields)


# MARK: arguments


def _meta(args: dict, payload: dict, template: str | None) -> str | None:
    """title, link, stale_after, expires_in / expires_at, visual into the payload; the problem."""
    if args.get("title") not in (None, ""):
        title = " ".join(str(args["title"]).split())
        if len(title) > hub.MAX_TITLE:
            return f"title is at most {hub.MAX_TITLE} characters"
        payload["title"] = title
    link, problem = hub.parse_link(args.get("link"))
    if problem:
        return problem
    if link:
        payload["link"] = link
    for name in ("stale_after", "expires_in"):
        seconds, problem = hub.parse_duration(args.get(name), name)
        if problem:
            return problem
        if seconds is not None:
            payload[name] = seconds
    if args.get("expires_at") not in (None, ""):
        at = hub._number(args["expires_at"])
        if at is None:
            return "expires_at is ms since 1970 (prefer expires_in)"
        payload["expires_at"] = int(at if at > 1e11 else at * 1000)
    if "visual" in args:
        visual, problem = hub.parse_visual(args["visual"])
        if problem:
            return problem
        if visual is hub.CLEAR:
            payload["visual"] = None
        elif visual is not None:
            problem = hub._check_visual(visual, template)
            if problem:
                return problem.replace("(this widget is", "(this card is")
            payload["visual"] = visual
    return None


def build_post(args: dict) -> tuple[dict | None, str | None]:
    """The POST /v1/home/widgets body (without user_id / channel_id), or the problem."""
    args = dict(args or {})
    slug, problem = hub._slug(args)
    if problem:
        return None, problem.replace("e.g. build, delivery, weather", "e.g. parcel, meeting, pickleball, weather")
    title = " ".join(str(args.get("title") or "").split())
    if not title:
        return None, "title is required: what the widget is about (the person picks it by this name in the widget gallery)"
    fields = hub._json_arg(args.get("fields"))
    template = str(args.get("template") or "").strip().lower() or infer_template(fields)
    if not template:
        return None, "template is required: " + ", ".join(TEMPLATES)
    if args.get("html"):
        return None, "a Home Screen widget has no html: it is drawn natively from template and fields"
    if fields is None:
        return None, f"the {template} template needs fields"
    fields, problem = normalize_fields(template, fields)
    if problem:
        return None, problem
    payload: dict = {"slug": slug, "title": title, "template": template, "fields": fields}
    problem = _meta(args, payload, template)
    if problem:
        return None, problem
    if payload.get("visual") is None:
        payload.pop("visual", None)
    if args.get("live") not in (None, "", "none"):
        return None, LIVE_UNSUPPORTED
    if args.get("after_removal"):
        payload["after_removal"] = True
    announce = args.get("announce")
    if announce is not None and str(announce).strip() != "":
        # Absent: the server posts the message for a new card or one the person asked back, not for a replace.
        payload["announce"] = str(announce).strip().lower() not in ("false", "0", "no", "off")
    if args.get("lang") in ("ru", "en"):
        payload["lang"] = args["lang"]
    return payload, None


def build_update(args: dict, current: dict | None) -> tuple[dict | None, str | None]:
    """The PATCH body (without user_id / channel_id): only the fields that change (the server merges them; a null drops
    a key), checked here against the card's current fields; or the problem."""
    args = dict(args or {})
    current = current or {}
    payload: dict = {}
    current_template = current.get("template") or None
    template = str(args.get("template") or "").strip().lower() or None
    if args.get("html"):
        return None, "a Home Screen widget has no html: it is drawn natively from template and fields"
    fields = hub._json_arg(args.get("fields"))
    if fields is not None and not isinstance(fields, dict):
        return None, "fields is an object (only the keys you change; null drops one)"
    if template and template != current_template:
        if fields is None:
            return None, f"changing to the {template} template needs its fields"
        normalized, problem = normalize_fields(template, fields)
        if problem:
            return None, problem
        payload["template"] = template
        payload["fields"] = normalized
    elif fields is not None:
        use = current_template or infer_template(fields)
        if not use:
            return None, "the card has no template: relay_home_widget_list shows yours"
        if use == "scoreboard" and isinstance(fields.get("sides"), (list, dict)):
            # Sides given without scores keep the card's scores (renaming never resets a score).
            sides, problem = _sides(fields["sides"])
            if problem:
                return None, problem
            known = (current.get("fields") or {}).get("sides") or []
            for index, side in enumerate(sides):
                if "score" not in side:
                    side["score"] = (known[index].get("score", 0) if index < len(known) and isinstance(known[index], dict) else 0)
            fields = dict(fields, sides=sides)
        merged = dict(current.get("fields") or {})
        for key, value in fields.items():
            if value is None:
                merged.pop(key, None)
            else:
                merged[key] = value
        normalized, problem = normalize_fields(use, merged)
        if problem:
            return None, problem
        payload["fields"] = {key: (None if value is None else normalized.get(key)) for key, value in fields.items()}
    problem = _meta(args, payload, template or current_template)
    if problem:
        return None, problem
    if "live" in args:
        # Unbinding (a card bound before rc-2) is still allowed; binding is not (HOME-010).
        if args["live"] in (None, "", "none"):
            payload["live"] = None
        else:
            return None, LIVE_UNSUPPORTED
    if not payload:
        return None, "nothing to change: give fields (only the keys that change), or title, template, link, visual, expires_in, stale_after"
    return payload, None


# MARK: the plugin


def _ctx():
    user, channel, error = _target()
    if error:
        return None, {"ok": False, "error": "no_client", "detail": error}
    base, token = _credentials()
    if not base or not token:
        return None, {"ok": False, "error": "not_configured", "detail": "MATTERMOST_URL / MATTERMOST_TOKEN are not set"}
    return (base, token, user, channel), None


def _refusal(base: str, token: str) -> dict | None:
    """not_supported when the server plugin has no home_widgets (an older plugin)."""
    ok, why = hub._server_has(base, token, FEATURE)
    if ok:
        return None
    if why:
        return {"ok": False, "error": "server_unreachable", "detail": why + " (Home Screen widgets need server plugin 0.18.0)"}
    return {"ok": False, "error": "not_supported", "detail": OLD_PLUGIN}


def _error(status: int, body: dict, slug: str | None = None) -> dict:
    body = body if isinstance(body, dict) else {}
    code = body.get("error") or (f"http_{status}" if status else "request_failed")
    out = {"ok": False, "status": status, "error": code, "detail": body.get("detail", "")}
    if status == 404 and body.get("detail") in (None, "", "unknown route"):
        return {"ok": False, "error": "not_supported", "detail": OLD_PLUGIN}
    if code == "removed_by_person":
        out["removed_until"] = body.get("removed_until")
        out["detail"] = ("The person removed this widget from their Home Screen widgets. Do not post it again or mention "
                         "it unless they ask for it; if they did ask, call relay_home_widget_post again with "
                         "after_removal: true.")
    elif code == "home_full":
        out["your_slugs"] = body.get("slugs") or []
        out["detail"] = (body.get("detail") or "no room for another card") + (
            ". Update one of your cards (relay_home_widget_update) or, with the person's agreement, remove one whose "
            "topic is over (relay_home_widget_remove).")
    elif code == "rate_limited":
        out["retry_after"] = body.get("retry_after")
        out["detail"] = "At most one fields write per 2 s per card: send only the newest value, after retry_after seconds."
    elif code == "stale":
        out["data_rev"] = body.get("data_rev")
    elif code == "home_widget_not_found":
        out["detail"] = (f"you have no Home Screen widget {slug or ''} for this person: relay_home_widget_post it first "
                         "(relay_home_widget_list shows yours)")
    elif code == "bot_not_allowed":
        out["detail"] = "this server does not let you make widgets (its WidgetBots setting); tell the person"
    elif code == "unknown_app":
        out["detail"] = ((body.get("detail") or "live.app is not one of your apps") +
                         ". The card's source is an app you made for this person (relay_app_list shows them).")
    elif code == "unknown_widget":
        out["widgets"] = body.get("widgets") or []
        out["detail"] = ((body.get("detail") or "the app has no such widget") +
                         ". Use one of its widget ids, or add the widget to relay.json and relay_app_push first.")
    elif code == "replaced":
        out["detail"] = "the card was removed and posted again meanwhile: relay_home_widget_list, then try again"
    return out


def _bot_home(base: str, token: str, user: str, channel: str) -> tuple[int, dict]:
    query = urllib.parse.urlencode({"user_id": user, "channel_id": channel})
    return _request("GET", f"{base}{PLUGIN_ROOT}/v1/home?{query}", token, None, 30)


def _card(widget: dict) -> dict:
    """A card as the tools report it."""
    template = widget.get("template")
    fields = widget.get("fields") if isinstance(widget.get("fields"), dict) else {}
    out = {k: widget[k] for k in ("slug", "title", "template", "visual", "link", "live", "stale_after", "expires_at",
                                  "data_rev") if widget.get(k) not in (None, "", [])}
    if out.get("link"):
        out["link"] = links.strip_for_report(out["link"])
    out["line"] = home_line(template, fields)
    out["fields"] = fields
    marks = home_lists.marks(fields) if template == "list" else None
    if marks:
        out["marks"] = marks
    if widget.get("updated_at"):
        out["updated"] = hub._ago(widget["updated_at"])
    if widget.get("live"):
        out["checked"] = f"checked {hub._ago(widget['checked_at'])}" if widget.get("checked_at") else "not checked by a phone yet"
    return out


def relay_home_widget_post(args: dict, **_kw):
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    payload, problem = build_post(args)
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    refusal = _refusal(base, token)
    if refusal:
        return json.dumps(refusal)
    payload.update({"user_id": user, "channel_id": channel})
    try:
        # The announcement with «На экран «Домой»» goes into this conversation's thread, where the reply points at it
        # (server plugin 0.23.1; an older one ignores the key and posts in the chat).
        from .widgets import _thread_root
        root, _problem = _thread_root(base, token, {})
        if root:
            payload["root_id"] = root
    except Exception:
        pass
    status, body = hub._with_rate_retry(lambda: _request("POST", f"{base}{PLUGIN_ROOT}/v1/home/widgets", token, payload, 30))
    if status != 200:
        return json.dumps(_error(status, body, payload["slug"]))
    widget = body.get("widget") or {}
    out = {"ok": True, "id": widget.get("id"), "slug": widget.get("slug"), "created": body.get("created")}
    out.update({k: v for k, v in _card(widget).items() if k in ("template", "line", "expires_at", "live")})
    if body.get("created") is False:
        out["replaced"] = True
    if body.get("not_modified"):
        out["note"] = "nothing changed (the same card): no new message was posted"
    if body.get("post_id"):
        out["post_id"] = body["post_id"]
        out["how_to_add"] = HOW_TO_ADD
    else:
        out["how_to_add"] = HOW_TO_ADD_NO_POST
    if body.get("announce_error"):
        out["announce_error"] = body["announce_error"]
    if body.get("warning"):
        out["warning"] = body["warning"]
    out["keep_current"] = (f"Update it with relay_home_widget_update(slug=\"{payload['slug']}\", fields={{...only the "
                           "keys that change}}) (a cron job for a value that changes on its own). Remove it when its topic "
                           "is over and the person agrees.")
    if payload["template"] == "list" and (home_lists.is_active(payload["fields"]) or any(
            "lat" in r for r in payload["fields"].get("rows") or [])):
        out["device_note"] = home_lists.DEVICE_NOTE
    if payload["template"] == "scoreboard":
        out["scores"] = ("The person scores with ± on the medium and large widget; the server keeps their taps. Change "
                         "the caption or names with relay_home_widget_update; never send scores unless they ask for a reset.")
    if payload.get("live"):
        out["live_hint"] = hub._live_hint(payload["live"]).replace("relay_hub_list", "relay_home_widget_list")
    return json.dumps(out, ensure_ascii=False)


def relay_home_widget_update(args: dict, **_kw):
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    slug, problem = hub._slug(args or {})
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    refusal = _refusal(base, token)
    if refusal:
        return json.dumps(refusal)
    status, body = _bot_home(base, token, user, channel)
    if status != 200:
        return json.dumps(_error(status, body, slug))
    current = next((w for w in body.get("widgets") or [] if w.get("slug") == slug), None)
    if current is None:
        if slug in (body.get("removed") or []):
            return json.dumps(_error(409, {"error": "removed_by_person"}, slug))
        return json.dumps(_error(404, {"error": "home_widget_not_found", "detail": "x"}, slug))
    payload, problem = build_update(args, current)
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    url = f"{base}{PLUGIN_ROOT}/v1/home/widgets/{slug}"

    def guarded(payload: dict, current: dict) -> dict:
        # Whole sides (their scores filled in from the card as read) or a new template's fields replace values the
        # person may have changed since the read: only if the card's fields are still those (if_data_rev).
        fields = payload.get("fields") or {}
        if "template" in payload or "sides" in fields:
            payload["if_data_rev"] = current.get("data_rev")
        payload.update({"user_id": user, "channel_id": channel})
        return payload

    payload = guarded(payload, current)
    status, body = hub._with_rate_retry(lambda: _request("PATCH", url, token, payload, 30))
    if status == 409 and isinstance(body, dict) and body.get("error") == "stale":
        # A tap (or another write) came between the read and the write: read the card again and retry once.
        status, fresh = _bot_home(base, token, user, channel)
        current = next((w for w in (fresh.get("widgets") or []) if w.get("slug") == slug), None) if status == 200 else None
        if current is None:
            return json.dumps({"ok": False, "error": "stale", "detail": "the card changed or went meanwhile: relay_home_widget_list, then try again"})
        payload, problem = build_update(args, current)
        if problem:
            return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
        payload = guarded(payload, current)
        status, body = hub._with_rate_retry(lambda: _request("PATCH", url, token, payload, 30))
    if status != 200:
        return json.dumps(_error(status, body, slug))
    widget = body.get("widget") or {}
    out = {"ok": True, "slug": slug}
    out.update({k: v for k, v in _card(widget).items() if k in ("template", "line", "fields", "data_rev", "live")})
    if body.get("not_modified"):
        out["note"] = "nothing changed (the same values)"
    if "live" in payload and payload["live"] is None:
        out["live"] = "unbound: the card keeps its last fields and changes only with your updates"
    elif payload.get("live"):
        out["live_hint"] = hub._live_hint(payload["live"]).replace("relay_hub_list", "relay_home_widget_list")
    elif "fields" in payload and current.get("live"):
        out["live_note"] = ("This card is live: the next phone check replaces these fields with the widget's "
                            "relay.widget.card(...) values.")
    return json.dumps(out, ensure_ascii=False)


def relay_home_widget_remove(args: dict, **_kw):
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    slug, problem = hub._slug(args or {})
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    refusal = _refusal(base, token)
    if refusal:
        return json.dumps(refusal)
    query = urllib.parse.urlencode({"user_id": user, "channel_id": channel})
    status, body = _request("DELETE", f"{base}{PLUGIN_ROOT}/v1/home/widgets/{slug}?{query}", token, None, 30)
    if status != 200:
        return json.dumps(_error(status, body, slug))
    out = {"ok": True, "slug": slug, "removed": bool(body.get("removed"))}
    if out["removed"]:
        out["note"] = ("Removed: a widget the person placed with it now says it was deleted; they remove it from the "
                       "Home Screen themselves.")
    else:
        out["note"] = "it was not there (already removed, expired, or never posted)"
    return json.dumps(out, ensure_ascii=False)


def relay_home_widget_list(args: dict | None = None, **_kw):
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    refusal = _refusal(base, token)
    if refusal:
        return json.dumps(refusal)
    status, body = _bot_home(base, token, user, channel)
    if status != 200:
        return json.dumps(_error(status, body))
    cards = [_card(w) for w in body.get("widgets") or []]
    out = {"ok": True, "cards": cards, "removed_by_person": list(body.get("removed") or []), "limits": body.get("limits")}
    if out["removed_by_person"]:
        out["note"] = "removed_by_person: the person removed these; do not bring them back unless they ask."
    return json.dumps(out, ensure_ascii=False)


# MARK: schemas

_FIELDS = {"type": ["object", "string"], "description": (
    "The template's values. stat: {title?, value, unit?, caption?, delta?, trend?: up|down|flat, spark?: [<= 12 "
    "numbers], tone?}. progress: {title?, steps?: [<= 6 labels], current?: index, percent?: 0-100, eta?, caption?, "
    "tone?}. list: {title?, rows: [<= 8 {label, value?, state?: "
    "ok|warn|bad|info, id?, detail?, lat?, lon?, link?: url | {url, open?: in_app|external|app, fallback?: https}}], "
    "bind?: {sort?: distance|none, filter?: {<key>: value}, limit?: 1-8, show?: [distance, walk]}, action?: {type: "
    "toggle, key, label, on_label?} | {type: counter, key, label, step?, min?, max?}, row_state?: {<row id>: {<key>: "
    "value}}} (with bind or action: <= 30 rows and 6144 bytes; ids required, made from labels when missing). note: {title?, text (<= 600 "
    "characters; lines, \"• \" bullets), when? (a time with its offset, 2026-12-15T14:30:00+03:00), caption?, tone?}. "
    "scoreboard: {title?, sides: [{name (<= 20), score}, {name, score}], caption? (\"Сет 2\"), serving?: 0|1, step?: "
    "1-100}. tone: neutral|ok|warn|bad|info. At most 2048 bytes as JSON; title defaults to the card's title.")}
_COMMON = {
    "slug": {"type": "string", "description": "The card's id, one per topic (a-z, 0-9, -; e.g. parcel, meeting, pickleball, weather). Posting the same slug replaces it."},
    "title": {"type": "string", "description": "What the widget is about, short (<= 60 characters; about 18 show whole on a small widget). The person picks it by this name in the widget gallery."},
    "link": {"type": ["object", "string"], "description": "What a tap on the widget opens: \"chat\" (your chat with them, default), an https URL (in Relay's own browser), \"post:<post id>\", \"app:<app id>[/path]\", or {url, open}: open in_app (default) | external (the system browser, only when the person asked) | app (a deep link into an installed app)"},
    "visual": {"type": ["object", "string", "null"], "description": "Optional picture beside the title: {\"icon\": \"📦\"} (one emoji), or {\"chart\": \"spark\" | \"ring\" | \"bars\"} drawn from a stat's spark, a progress percent or a list's numbers; null or \"none\" drops it."},
    "stale_after": {"type": ["integer", "string"], "description": "Seconds (or 30m, 2h) without an update after which the widget shows its time in the warning colour"},
    "expires_in": {"type": ["integer", "string"], "description": "Seconds (or 6h, 2d) until it ends by itself (default: none; a Home Screen widget stays until removed)"},
}

SCHEMAS = {
    "relay_home_widget_post": _schema(
        "relay_home_widget_post",
        "Make a widget for the person's phone Home Screen (iPhone/Android, also the iPhone Lock Screen): use this when "
        "they ask for a «виджет на домашний экран», «виджет на экран «Домой»», «виджет на рабочий стол телефона», "
        "a «home screen widget», or for notes for the next meeting, a parcel's status, a scoreboard they tap, the "
        "weather, a checklist they want to see without opening Relay. Or replace yours with the same slug (replaces "
        "the fields; to change values use relay_home_widget_update). The server posts a short message with Relay's "
        "«На экран «Домой»» button under it in this chat; the person adds the widget themselves: answer with the "
        "result's how_to_add and never say it was added. Not for glanceable status inside Relay (that is "
        "relay_hub_post) or an interactive view (an Apps widget, relay_app_push). " + HOME_GUIDANCE,
        dict(_COMMON, **{
            "template": {"type": "string", "enum": list(TEMPLATES), "description": "stat (a number), progress (steps or a percent), list (up to 8 rows), note (text and/or a time), scoreboard (two sides the person scores with ±)"},
            "fields": _FIELDS,
            "announce": {"type": "boolean", "description": "The message with the «На экран «Домой»» button in this chat: by default it is posted for a new card (or one the person asked back), not when you replace a card; true posts it again for a replaced card (only when the person asks for the button again), false never posts it"},
            "after_removal": {"type": "boolean", "description": "Only when the person removed this widget and has now asked for it again"}}),
        ["slug", "title", "template", "fields"]),
    "relay_home_widget_update": _schema(
        "relay_home_widget_update",
        "Update one of your Home Screen widgets in place: fields (only the keys that change; the server merges them "
        "and keeps the rest, e.g. the person's scores; null drops a key), and/or its title, link, visual, "
        "expiry or staleness. Use it to keep the card current (a cron job for a parcel or tomorrow's meeting) and for a "
        "scoreboard's caption or names (sides given without scores keep the scores). At most one fields write per 2 s "
        "per card. Only from verified status, never your own estimate.",
        dict(_COMMON, **{
            "fields": dict(_FIELDS, description="Only the keys that change (merged on the server); null drops a key. " + _FIELDS["description"]),
            "template": {"type": "string", "enum": list(TEMPLATES), "description": "Switch to another template (give all its fields)"}}),
        ["slug"]),
    "relay_home_widget_remove": _schema(
        "relay_home_widget_remove",
        "Remove one of your Home Screen widgets (its card), when its topic is over (the parcel arrived, the meeting "
        "passed, the game ended) and the person agrees. A widget they placed then says it was deleted.",
        {"slug": _COMMON["slug"]}, ["slug"]),
    "relay_home_widget_list": _schema(
        "relay_home_widget_list",
        "Your Home Screen widgets for the person: each card's slug, title, template, its one-line value (line), fields "
        "(a scoreboard's current scores), when it was updated or a phone last checked it, and the slugs the person "
        "removed (do not bring those back unless they ask). Check it before making a new one: update an existing card "
        "about the same topic instead.",
        {}),
}

TOOLS = (
    ("relay_home_widget_post", relay_home_widget_post, "📲"),
    ("relay_home_widget_update", relay_home_widget_update, "🔄"),
    ("relay_home_widget_remove", relay_home_widget_remove, "🧹"),
    ("relay_home_widget_list", relay_home_widget_list, "📋"),
)


def register(ctx) -> None:
    for name, handler, emoji in TOOLS:
        ctx.register_tool(name=name, toolset=TOOLSET, schema=SCHEMAS[name], handler=handler, emoji=emoji)
