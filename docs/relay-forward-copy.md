# Forwarding with copies (plugin 0.16.1)

## Why

Mattermost's Forward (the web app's, and Relay's until now) posts the forwarded post's permalink. Only members of the
source channel can open it, so a forward out of a DM, a group message or a private channel is a dead link for everyone
else. Mattermost 11.10 has no setting for this.

Production case (2026-12-07): Relay Android forwarded the bot's DM post with a 49 MB APK zip to vladimir as a bare
permalink (`RelayWrite.forwardMessages` had no `canForward` check; iOS's picker refuses such forwards). vladimir, who
isn't in that DM, got "no permission".

## Design

A forward of a private channel's, DM's or GM's post into another chat goes as a **copy posted by the person
forwarding it**:

- the original's text;
- its files, copied **on the server**;
- `props.relay_forward`, naming the original.

Relay draws the copy as Telegram's "Forwarded from <author>". Other clients show the text and files as an ordinary post.
Public channels' posts, and forwards within the source's own channel, still go as Mattermost's permalink forward.

### Server: `POST /plugins/org.relaychat.browser/v2/forward`

```
{post_id, target_channel_id, file_ids?}
→ 200 {source_post_id, files: [FileInfo…], file_id_map: {source: copy}, relay_forward: {…}, message, props}
```

The route copies files. It doesn't create the post: the device does that with `POST /api/v4/posts`, so Mattermost's own
behaviour applies:

- `pending_post_id` dedupe;
- the WebSocket echo;
- `metadata`;
- unread state;
- push.

**Files.** `CopyFileInfos` makes new FileInfo rows over the same stored objects. No bytes move, so a 47 MB file copies
in about 0.1 s. The copies are unattached and created by the caller, as `POST /posts` requires.

- `file_ids` picks files of the post. A Telegram album part is one of them.
- Without `file_ids`, every file is copied.
- An empty list copies none: a text forward still gets its marker.

**Checks.** Nothing is copied unless all of these pass:

- **Target:** the channel exists, isn't archived, and the caller has `create_post` in it. When files are copied, the
  caller also needs `upload_file` and the server must have `EnableFileAttachments` on.
- **Source:** the post is a live user post (type `""`) that the caller can read. The rule is Mattermost's own for
  `GET /posts/{id}`: `read_channel_content`, or for an open channel without compliance mode, `read_public_channel` on
  its team.
- **Unreadable sources:** an unknown, deleted and unreadable post all get the same answer, `404 source_not_found`.

**Forwards of forwards.**

- A source that is only a permalink to another post the caller can read stands for that post. This makes the
  production case recoverable.
- A source with its own `relay_forward` keeps it, so the first author stays, as in Telegram.

**Failures.**

- `404 file_gone`: a file row of the post no longer exists. It is final, so clients don't retry it.
- No answer, a 5xx or a 429: clients retry, at most 6 times, then fail the message. A lasting error never holds the
  send queue.

**Limits.**

- 120 copies per person per rolling minute. An answer over the limit is `429 rate_limited`, with `retry_after`.
- At most 10 files per request (Mattermost's limit per post).

**Switch.** The `ForwardCopyEnabled` setting is on by default. With it on, `forward_copy` appears in `/v2/config`
`features`. Turned off, the route answers `404 forward_disabled` and isn't advertised.

### The marker

```json
"relay_forward": {"v": 1, "from_user_id": "…", "from_display_name": "…", "from_username": "…",
                  "from_channel_id": "…", "original_post_id": "…", "original_create_at": 1796643029023}
```

`from_override: true` marks a webhook's or bot's `override_username` as the name. Clients then show that name rather
than the account that posted.

The route also returns Relay's media markers of the source:

- `relay_voice` and `relay_round_video`, as they are;
- `relay_videos`, remapped to the copies' file ids.

The device adds them to the post.

The device also puts a word joiner after the `@` of `@channel`, `@all` and `@here` in the forwarded text. This keeps a
forward from paging a whole channel; Mattermost's `mentionHighlightDisabled` prop does not stop notifications.

### Clients

The route is chosen with `ForwardRoute.choose` on iOS (MattermostSyncCore) and `ForwardCopy.choose` on Android
(relay-mattermost):

| Source → target | `forward_copy` offered | Not offered |
|---|---|---|
| Public channel, or the same channel | Permalink | Permalink |
| Private, DM or GM → another chat | Server copy | iOS: the picker refuses (as before); other paths upload a copy. Android: a copy made on the device (download and upload), never a dead link |

**iOS** (`Write/ForwardCopies.swift`, `Forwards.swift`, `PostSender.swift`):

- **Feature check.** `forward_copy` is read from `/v2/config` at bootstrap and again after 10 minutes. With it, the
  picker stops refusing private forwards.
- **Upload step.** A server-copy message calls the route instead of uploading. Its copies are kept like uploads, with
  the pending row (4F).
- **Send.** The send adds `relay_forward` and the media markers to the draft. A text forward, or a restarted send, asks
  the route for the marker alone.
- **Old servers.** An unknown route (an older plugin) turns the feature off, and the message is uploaded as a copy
  instead.
- **Rendering.** `PostConverter` gives a `relay_forward` post Telegram's forward header (the author, or the marker's
  name; the original's date). `referencedUserIds` loads the author.

**Android** (`RelayForwardCopies`, `RelayWrite.forwardMessages`, `RelayForwards.setCopiedHeader`) does the same per
forwarded post.

## Known limits

**Shared bytes.** A copy shares the stored object with the original: `Path`, `PreviewPath` and `ThumbnailPath` are the
same. Mattermost's permanent file deletion removes by path without counting references. Permanently deleting the
original or any copy therefore removes the bytes for all of them; this happens through the admin API, data retention,
content-flagging removal or burn-on-read. A normal (soft) delete is safe.

**Spoofable marker.** Any client can set `relay_forward` on its own post. A `MessageWillBePosted` check could verify it
against the original; it was left out on purpose (no security friction in this phase).

**iOS text.** iOS posts the forwarded message's text from the device: Telegram's entities turned back into markdown,
which can lose some Mattermost markdown. Android posts the server's text as written.

## Tests

| Layer | Where | Covers |
|---|---|---|
| Go | `infra/relay-browser/server/forward_test.go` | The authorization matrix, copy semantics (same path, new creator, unattached, attachable), subsets, the marker, forwards of forwards, permalink unwrap, compliance, the switch, the rate limit |
| Swift | `MattermostSyncCore/Tests/ForwardCopyTests.swift` (`swift test`) | Route choice, request and answer, unsupported answers, marker parsing, quieting mentions |
| Java | `relay-mattermost/.../forward/ForwardCopyTest.java` | The same as Swift |
| End to end | `tools/relay-forward-e2e.py` | mmdev: carol forwards dave's DM post with a 47 MB file to bob; bob downloads it byte for byte; the copy shares the stored path; dedupe; refusals; a forward of the forward; the permalink-forward recovery |

## Deploy

Install the 0.16.1 bundle. `ForwardCopyEnabled` defaults to on, and nothing else changes. Clients without this build
keep forwarding as before.
