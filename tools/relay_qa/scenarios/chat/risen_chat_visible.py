"""A chat that rises to the top is on screen, not hidden behind the header (CHAT-030).

The list rests with the search field scrolled away. ListView took that for a scrolled list and put the risen chat above
the visible area, one more with every message. An Archive row or a pinned chat on top hid it, so the phone needs a folder
tab (no Archive row there); the iPad lane showed it on «All» too. Seed: the person's own posts, deleted afterwards.
"""
import time

META = {
    "id": "chat/risen-chat-visible",
    "title": "A chat that rises to the top of the chat list is visible",
    "spec": "docs/relay-qa-checklist.md",
    "flows": [],
    "tags": ["chat", "regression", "ipad"],  # the header covers a different part of the list in split view
    "bugs": ["CHAT-030"],
}

TEAM = "Engineering"   # the folder tab of the team both channels are in
CHANNELS = (("Town Square", "town-square"), ("Off-Topic", "off-topic"))


def rows(q):
    """The list's chat rows, top down, those hidden behind the header too: [(y, title)]."""
    found = {}
    for e in q.screen():
        if e.label and -5 <= e.x < 100 and e.w > 200 and 60 < e.h < 100:
            found[round(e.y)] = e.label.replace("\n", "|").split("|")[0]
    return sorted(found.items())


def rise(q, posted, rest, closed):
    """The lower of the two channels gets a message; it must come up to where the first row rests."""
    first = rows(q)[0][1]
    title, name = next(c for c in CHANNELS if c[0] != first)
    if closed:
        q.d.op("terminate")
        time.sleep(1.0)
    posted.append(q.seed("person_post", message="CHAT-030", channel_name=name)["id"])
    if closed:
        q.launch(settle=8.0)
        open_folder(q)
    time.sleep(4.0)
    top = rows(q)[0]
    q.check(top[1] == title and abs(top[0] - rest) <= 2,
            "«%s» rose to the first row's place (%d pt): %s at %d pt" % (title, rest, top[1], top[0]))


def open_folder(q):
    q.tap_text(TEAM, above=q.screen_h * 0.3)
    time.sleep(1.5)


def run(q):
    posted = []
    q.launch(settle=6.0)
    q.screen()
    try:
        open_folder(q)
        q.step("The list as it rests after a launch")
        rest = rows(q)[0][0]
        for _ in range(3):
            rise(q, posted, rest, closed=False)
        q.shot("risen-live")
        q.step("Relay is closed when the message comes")
        rise(q, posted, rest, closed=True)
        rise(q, posted, rest, closed=True)
        q.shot("risen-after-launch")
    finally:
        for post in posted:
            q.seed("person_delete", post_id=post)
