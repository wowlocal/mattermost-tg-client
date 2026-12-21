#!/usr/bin/env python3
"""Posts every inline widget template's example and QA variants (widget_genui.QA_VARIANTS) as the dev bot into a seed
person's DM, one card per message in the order of tools/relay-genui-eval/shots.py, so a phone or an emulator signed
in as that person shows the real native rendering (iOS twidget, Android TL_messageMediaWidget). Prints a JSON list of
{template, variant, post_id} for the screenshot pass.

    python3 tools/relay-genui-eval/post_gallery.py --person dave [--only receipt,confirm] [--thread]

The bot token is read from the dev profile's .env inside this process (never printed); the person's id and the DM come
from the server. No Hermes session is involved: the posts are the plugin's own relay_widget_post calls.
"""
import argparse, json, os, sys, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(REPO, "tools", "hermes-relay-browser"))
sys.path.insert(0, HERE)
import run as R  # noqa: E402  (env and HTTP helpers)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--person", default="dave")
    ap.add_argument("--only", default="")
    ap.add_argument("--thread", action="store_true", help="post the cards as replies in one thread")
    a = ap.parse_args()
    bot_token = R.env_value(os.path.join(R.PROFILE, ".env"), "MATTERMOST_TOKEN")
    _, bot, _ = R.http("GET", "/api/v4/users/me", bot_token)
    _, person, _ = R.http("GET", f"/api/v4/users/username/{a.person}", bot_token)
    _, ch, _ = R.http("POST", "/api/v4/channels/direct", bot_token, [bot["id"], person["id"]])
    import tempfile
    # A scratch Hermes home: the plugin writes its state (screen offers) under HERMES_HOME, which defaults to the live
    # ~/.hermes outside a profile.
    os.environ.update({"RELAY_BROWSER_MM_URL": R.SERVER, "RELAY_BROWSER_MM_TOKEN": bot_token,
                       "RELAY_BROWSER_USER_ID": person["id"], "RELAY_BROWSER_CHANNEL_ID": ch["id"],
                       "HERMES_HOME": tempfile.mkdtemp(prefix="relay-gallery-")})
    from relay_browser import screen_offers, widget_templates as W
    screen_offers.check = lambda subject: None  # a gallery shows every offer variant
    from relay_browser import widgets
    posted_offer = {}

    def post_now(post_args, key, wait_s=0):  # a turn posts the offer after its reply on a thread; here, at once
        posted_offer["id"] = json.loads(widgets.relay_widget_post(dict(post_args))).get("post_id")
    screen_offers.post_after_reply = post_now
    import shots
    only = set(x for x in a.only.split(",") if x)
    root = None
    if a.thread:
        _, p, _ = R.http("POST", "/api/v4/posts", bot_token, {"channel_id": ch["id"],
                                                             "message": f"Галерея карточек · {time.strftime('%H:%M')}"})
        root = p["id"]
    out = []
    for name, variant, data, caption in shots.variants(only):
        args = {"name": name, "data": data, "snapshot": False}
        if caption:
            args["caption"] = caption
        if root:
            args["root_id"] = root
        else:
            args["thread"] = False
        res = W.relay_widget_template(args)
        res = json.loads(res if isinstance(res, str) else res.get("text_summary") or "{}")
        if name == "screen_offer" and posted_offer.get("id"):
            res["post_id"] = posted_offer.pop("id")
        out.append({"template": name, "variant": variant, "post_id": res.get("post_id"), "ok": res.get("ok"),
                    "error": res.get("error"), "errors": res.get("errors")})
        print(f"{name}/{variant}: {res.get('post_id') or res.get('error')}", file=sys.stderr, flush=True)
        time.sleep(0.4)
    print(json.dumps({"channel": ch["id"], "root": root, "person": a.person, "posts": out}, ensure_ascii=False))


if __name__ == "__main__":
    main()
