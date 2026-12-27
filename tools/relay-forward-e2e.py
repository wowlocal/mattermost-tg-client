#!/usr/bin/env python3
"""End-to-end check of the forward route (docs/relay-forward-copy.md) on mmdev, API level, no devices.

dave posts a file in his DM with carol; carol forwards it to her DM with bob as Relay does: the plugin copies the files
(POST /plugins/org.relaychat.browser/v2/forward) and carol creates the post with the copies and props.relay_forward
(POST /api/v4/posts). bob (not in the carol↔dave DM) can't open the original but can open and download the forward,
byte for byte. Also: the copy shares the stored object (no re-upload: the FileInfo rows point at the same path), a
retry with the same pending_post_id is one post, bob can't copy a post of a DM he isn't in, a forward of the forward
keeps dave as its author, and an old permalink forward (the production case) forwarded again carries the file.

Usage: tools/relay-forward-e2e.py [--size-mb 47] [--env path]   (reads infra/dev-server/.env; MM_URL overrides the server)
"""

import argparse
import hashlib
import json
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "infra", "dev-server"))
import mmlib  # noqa: E402

PLUGIN = "/plugins/org.relaychat.browser/"
failures = []


def check(ok, what):
    print(("PASS " if ok else "FAIL ") + what)
    if not ok:
        failures.append(what)


def plugin(api, method, path, body=None):
    try:
        return 200, api.request(method, api.base + PLUGIN + path, body=body)
    except mmlib.ApiError as e:
        return e.status, None


def dm(api, other_id):
    return api.post("/channels/direct", [api.user["id"], other_id])["id"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--size-mb", type=int, default=47)
    ap.add_argument("--env", help="mmdev's .env (default: infra/dev-server/.env)")
    args = ap.parse_args()
    env = mmlib.load_env(args.env)
    base = mmlib.base_url(env)
    pw = env["SEED_USER_PASSWORD"]
    carol, bob, dave = (mmlib.Api.login(base, u, pw) for u in ("carol", "bob", "dave"))

    status, cfg = plugin(carol, "GET", "v2/config")
    check(status == 200 and "forward_copy" in (cfg or {}).get("features", []), "/v2/config advertises forward_copy")

    # dave's post with a file in the carol↔dave DM.
    cd = dm(dave, carol.user["id"])
    data = os.urandom(args.size_mb << 20)
    digest = hashlib.sha256(data).hexdigest()
    t0 = time.time()
    up = dave.upload("/files", {"channel_id": cd}, [("files", "Relay-test-%d.zip" % int(t0), data, "application/zip")])
    src_file = up["file_infos"][0]["id"]
    src = dave.post("/posts", {"channel_id": cd, "message": "**Relay test build** (%d MB)" % args.size_mb, "file_ids": [src_file]})
    print("dave posted %s with a %d MB file in %.1f s" % (src["id"], args.size_mb, time.time() - t0))

    cb = dm(carol, bob.user["id"])
    check(bob.get_or_none("/posts/" + src["id"]) is None, "bob can't read the original (not in the carol↔dave DM)")
    try:
        bob.get("/files/" + src_file, raw=True)
        check(False, "bob can't download the original file")
    except mmlib.ApiError as e:
        check(e.status in (403, 404), "bob can't download the original file (%d)" % e.status)

    # carol forwards it to bob as Relay does: the server copies the files, carol posts the copy.
    t0 = time.time()
    status, res = plugin(carol, "POST", "v2/forward", {"post_id": src["id"], "target_channel_id": cb})
    took = time.time() - t0
    check(status == 200, "the server copies dave's DM file for carol's forward to bob (%d, %.2f s)" % (status, took))
    if status != 200:
        return finish()
    check(took < 5, "the copy moved no bytes (%.2f s for %d MB)" % (took, args.size_mb))
    new_file = (res.get("file_id_map") or {}).get(src_file)
    check(bool(new_file) and new_file != src_file and [f["id"] for f in res.get("files", [])] == [new_file], "a new file id for the copy")
    rf = res.get("relay_forward") or {}
    check(rf.get("from_user_id") == dave.user["id"] and rf.get("original_post_id") == src["id"] and rf.get("from_channel_id") == cd
          and rf.get("original_create_at") == src["create_at"] and rf.get("from_username") == "dave", "relay_forward names dave's post: %s" % rf)
    check(res.get("message") == src["message"], "the answer carries the original's text")
    pending = "fwd-e2e-%d" % int(time.time() * 1000)
    props = dict(res.get("props") or {})
    props["relay_forward"] = rf
    fwd = carol.post("/posts", {"channel_id": cb, "message": res["message"], "file_ids": [new_file], "pending_post_id": pending, "props": props})
    check(fwd["file_ids"] == [new_file] and fwd.get("pending_post_id") == pending, "carol's POST /posts attaches the copy")
    check(((fwd.get("metadata") or {}).get("files") or [{}])[0].get("id") == new_file, "the created post has metadata.files")
    # The same pending id again is Mattermost's own dedupe (a device retry).
    again = carol.post("/posts", {"channel_id": cb, "message": res["message"], "file_ids": [new_file], "pending_post_id": pending, "props": props})
    check(again["id"] == fwd["id"], "a retry with the same pending_post_id answers the same post")

    # bob opens and downloads it.
    seen = bob.get("/posts/" + fwd["id"])
    check(seen["props"].get("relay_forward", {}).get("from_user_id") == dave.user["id"], "bob reads the forward with its relay_forward")
    t0 = time.time()
    body = bob.get("/files/" + new_file, raw=True)
    check(hashlib.sha256(body).hexdigest() == digest, "bob downloads the file, byte for byte (%.1f s)" % (time.time() - t0))

    # The copy shares the stored object: same path, two rows.
    def fileinfo(ids):
        q = "select id, path, postid, creatorid from fileinfo where id in (%s)" % ",".join("'%s'" % i for i in ids)
        out = subprocess.run(["docker", "exec", "mmdev-postgres-1", "psql", "-U", env["POSTGRES_USER"], "-d", env["POSTGRES_DB"], "-At", "-c", q],
                             capture_output=True, text=True).stdout.strip().splitlines()
        return {r.split("|")[0]: r.split("|") for r in out}
    rows = fileinfo([src_file, new_file])
    check(len(rows) == 2 and rows[src_file][1] == rows[new_file][1] and rows[new_file][2] == fwd["id"]
          and rows[new_file][3] == carol.user["id"], "the copy's FileInfo points at the original's stored object (no re-upload)")

    # bob can't copy the original (he can't read it); he can forward carol's forward, which keeps dave.
    status, _ = plugin(bob, "POST", "v2/forward", {"post_id": src["id"], "target_channel_id": cb})
    check(status == 404, "bob can't copy a post of a DM he isn't in (%d)" % status)
    bd = dm(bob, dave.user["id"])
    status, res2 = plugin(bob, "POST", "v2/forward", {"post_id": fwd["id"], "target_channel_id": bd})
    rf2 = (res2 or {}).get("relay_forward") or {}
    check(status == 200 and rf2.get("from_user_id") == dave.user["id"] and rf2.get("original_post_id") == src["id"], "a forward of the forward keeps dave as its author")
    status, _ = plugin(carol, "POST", "v2/forward", {"post_id": src["id"], "target_channel_id": bd})
    check(status == 403, "carol can't copy into the bob↔dave DM (%d)" % status)

    # The production case: an old permalink forward bob can't open; carol forwards it again and bob gets the file.
    site = mmlib.base_url(env)
    team = carol.get("/users/me/teams")[0]["name"]
    link = carol.post("/posts", {"channel_id": cb, "message": "%s/%s/pl/%s" % (site, team, src["id"])})
    check(bob.get_or_none("/files/" + src_file) is None, "bob can't open the permalink forward's file")
    status, res3 = plugin(carol, "POST", "v2/forward", {"post_id": link["id"], "target_channel_id": cb, "file_ids": [src_file]})
    check(status == 200 and res3.get("source_post_id") == src["id"] and src_file in (res3.get("file_id_map") or {}), "forwarding the permalink forward copies the linked post")
    if status == 200:
        fixed = carol.post("/posts", {"channel_id": cb, "message": res3["message"], "file_ids": list(res3["file_id_map"].values()), "props": {"relay_forward": res3["relay_forward"]}})
        body = bob.get("/files/" + fixed["file_ids"][0], raw=True)
        check(hashlib.sha256(body).hexdigest() == digest, "bob downloads the re-forwarded file")
    return finish()


def finish():
    print("\n%s: %d failure(s)" % ("FAIL" if failures else "PASS", len(failures)))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
