"""HOME-F17 — the bot conversation, real model: on the dev bot (relaybrowser, Hermes) the person asks «сделай виджет на
домашний экран со статусом посылки DHL 1234» → the bot posts a home card (not a Hub card) and answers with how to add
it and the «На экран «Домой»» button, never claiming it was added; «сделай табло для пиклбола» → a scoreboard;
«заметки к следующей встрече» → a note with `when`. Lane: the person must be one the dev bot answers (carol,
lent to the home-widgets QA for this flow)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import open_bot_chat  # noqa: E402

META = {
    "id": "home-widgets/bot-conversation",
    "title": "Real model: parcel → progress home card with the button; pickleball → scoreboard; meeting → note",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F17"],
    "tags": ["home-widgets", "real-model"],
    "run_on": {"device": ["hw-carol", "rc3-full-carol"]},
}

CLAIMS = ("добавил на экран", "добавлен на экран", "уже на экране", "виджет добавлен", "я добавил виджет",
          "added it to your home", "is now on your home")


def ask(q, text, before, timeout=300):
    q.step("Ask the bot: «%s»" % text)
    q.tap(type="TextArea", timeout=8)
    q.paste(text)
    q.key("return")
    deadline = time.time() + timeout
    while time.time() < deadline:
        posts = q.seed("dm_posts", n=6)["posts"]
        new = [p for p in posts if is_bot(p) and p["create_at"] > before]
        cards = q.seed("home_list")["cards"]
        if new and any(c.get("slug") not in before_slugs[0] for c in cards):
            time.sleep(10)                    # the bot's last words after its tool call
            return [p for p in q.seed("dm_posts", n=8)["posts"] if is_bot(p) and p["create_at"] > before], \
                q.seed("home_list")["cards"]
        time.sleep(8)
    q.fail("the bot did not answer «%s» with a new home card within %d s" % (text, timeout))


before_slugs = [set()]


def is_bot(p):
    """seed.py has two `op_dm_posts`; the later (agent control's) wins and says `mine` instead of `user` (rc-3 full
    run: KeyError 'user')."""
    return p.get("user") == "bot" if "user" in p else not p.get("mine")


def check_answer(q, new, cards, template):
    fresh = [c for c in cards if c.get("slug") not in before_slugs[0]]
    q.check(any(c.get("template") == template for c in fresh),
            "the bot made a %s home card: %s" % (template, [(c.get("slug"), c.get("template")) for c in fresh]))
    text = " ".join(p["message"] for p in new).lower()
    q.check(not any(c in text for c in CLAIMS), "the bot does not claim the widget was added: %r" % text[:300])
    before_slugs[0] |= {c.get("slug") for c in cards}
    return fresh


def run(q):
    q.seed("home_reset")
    hub_before = set(q.seed("hub_list")["slugs"])
    before_slugs[0] = set()
    q.launch()
    q.flow_begin("HOME-F17", "a parcel status widget")
    open_bot_chat(q)
    t0 = int(time.time() * 1000)
    new, cards = ask(q, "сделай виджет на домашний экран со статусом посылки DHL 1234", t0)
    fresh = check_answer(q, new, cards, "progress")
    q.check(set(q.seed("hub_list")["slugs"]) == hub_before, "no Hub card was made (a home card instead)")
    q.see(q.L("Add to Home Screen", "На экран «Домой»"), type="Button", timeout=20)
    q.shot("parcel-answer")
    text = " ".join(p["message"] for p in new)
    q.check(any(w in text.lower() for w in ("удерживайте", "изменить виджет", "добавить виджет", "«домой»",
                                            "на экран")), "the answer tells how to add it: %r" % text[:300])

    q.step("A pickleball scoreboard")
    t1 = int(time.time() * 1000)
    new, cards = ask(q, "сделай табло для пиклбола", t1)
    check_answer(q, new, cards, "scoreboard")
    q.shot("scoreboard-answer")

    q.step("Notes for the next meeting")
    t2 = int(time.time() * 1000)
    new, cards = ask(q, "сделай виджет: заметки к следующей встрече (завтра в 10:00 — бюджет и найм)", t2)
    fresh = check_answer(q, new, cards, "note")
    note = next(c for c in fresh if c.get("template") == "note")
    q.check(bool((note.get("fields") or {}).get("when")), "the note has a `when`: %s" % note.get("fields"))
    q.shot("note-answer")
