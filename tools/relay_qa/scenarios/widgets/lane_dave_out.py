"""Lane teardown (not a test): log dave out of the links-ios simulator; qa-otter stays, as the otter lanes expect."""
META = {
    "id": "widgets/lane-dave-out",
    "title": "Lane teardown: log dave out (links-ios)",
    "spec": "docs/relay-inline-widgets.md",
    "flows": [],
    "tags": ["lane-setup"],
    "bugs": [],
}


def run(q):
    _, username, _ = q.person_login()
    q.setup("logout", username=username)
    q.see(("Chats", "Чаты"), exact=True, timeout=30)
    q.tap(("Chats", "Чаты"), exact=True)  # the runner counts real input; a tap on the list's title changes nothing
    q.shot("dave-out")
