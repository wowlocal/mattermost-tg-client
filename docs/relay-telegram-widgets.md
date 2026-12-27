# Relay × Telegram widgets

Status: design (2026-12-02), revised after Fable's review (§10). Owner's request: "Bring widget system to relay. Add
option to work with telegram render mechanism. We will try it in apps too."

Three things, one renderer:

1. **Widgets in chat.** A bot posts a widget into a Mattermost conversation; Relay draws it in the message bubble with
   **Telegram's native widget runtime** (no web view): its HTML, its state (`public_data`, `chat_data`) that the bot
   edits live, and its requests to the bot (`TelegramWidget.request`), which go through the `org.relaychat.browser`
   plugin to the bot's Hermes. The widget format is Telegram's (widget-sandbox profile 1, SDK v1), so one HTML file
   works in Relay and in real Telegram (Bot API 10.4 `sendWidget`).
2. **A renderer option for the Apps tab.** An app's widget may carry a Telegram-format entry (`tg_entry`) beside its
   web entry; `"renderer": "telegram"` (per widget), a switch the owner reaches in the app, and a DEBUG override pick
   which one the tile runs, and the scroll benchmark measures both.
3. **Hermes tools and guidance** for posting widgets, updating their state, handling their requests, and declaring
   Telegram-rendered app widgets.

The upstream authority is Telegram-iOS `upstream/master` (`4334a025cf`, 2026-11-30): `third-party/twidget`,
`third-party/widget-sandbox` (v0.6.5 + the bot-profile branch), the runtime `WidgetRuntime` and its iOS half, and the
component `MessageWidget`; their record is upstream `docs/message-widgets-native-runtime.md` and
`submodules/TelegramUI/Components/MessageWidget/CLAUDE.md` (vendored below). The public SDK is
github.com/TelegramMessenger/widget-sandbox (`docs/sdk-v1.md`, `docs/tgw-format.md`).

## 1. Bringing the code in

### 1.1 Decision: vendor verbatim at upstream's paths

Copied file for file from `upstream/master` at `4334a025cfdfcbf10ed5d98d5f07914797e7c19f` with
`git archive 4334a025cf <paths> | tar -x` (no merge, no cherry-pick), at the **same paths** as upstream:

| Path | What | Size |
| --- | --- | --- |
| `third-party/twidget` | the litehtml fork (edits 1–29, 200–205) and its ObjC++ layer (`LiteHTML`), icons | 6.4 MB |
| `third-party/gumbo` | gumbo fork (changes 1–13) | 1.8 MB |
| `third-party/quickjs-ng` | QuickJS fork (TelegramMessenger/quickjs `b526a817` + changes) | 2.9 MB |
| `third-party/widget-sandbox` | the SDK's shared policies (`SdkPolicy`, `GesturePolicy`, `CpuBudget`), Intl glue, `profile.json`, the corpus and conformance set | 9.2 MB |
| `third-party/wpt` | WPT IDL and tests (tests only) | 4.5 MB |
| `build-system/WidgetIDL` | the WebIDL → C++ binding generator (Swift `swift_binary`, run by a genrule) | 0.2 MB |
| `submodules/TelegramUI/Components/MessageWidget/{MessageWidget, MessageWidgetRendering, WidgetCoreKit, WidgetCoreValues, WidgetRuntime, WidgetRuntimeIOS, WidgetExtensionProtocol, WidgetRuntimeExtension, Fixtures}` and its `CLAUDE.md` | the runtime (C++ DOM, events, CSS, canvas, animations over QuickJS), the iOS renderer (CoreText/CoreGraphics), the Swift component (instance, registry, view, pool, touch) | 15 MB |

Not taken: `MessageWidgetStorage` (TelegramCore/Postbox-coupled; replaced by a file store, §2), `MessageWidgetStress`
(the upstream harness), upstream's `Tests/WidgetHarness`, the chat node `ChatMessageWidgetBubbleContentNode` and the
TelegramCore half (TL, `TelegramMediaWidget`, polling, queries): Relay writes its own against Mattermost (§3), with
upstream's as the reference. `git diff 4334a025cf -- <paths>` shows every Relay edit to the vendored files (none so
far). `WidgetRuntimeExtension` is vendored (MessageWidget's tests use it) but never built into the app.

Why not cherry-picks: the 77 commits that touch these paths since the fork point also touch TelegramCore, TelegramUI,
`Make.py`, `Telegram/BUILD` and the chat list; picking them drags in the TL layer 233, the new chat layout (resize
anchors, horizontal drag claims) and Postbox changes, and conflicts with Relay's Mattermost edits. A verbatim copy at
the same paths keeps a later upstream merge trivial for these files (identical content) and makes the vendored state
checkable. A full merge (2,619 commits) is out of scope.

### 1.2 The closure, and what it needs from newer upstream

The core is Telegram-free at the Bazel and source level (§8): `MessageWidget` (Swift, UIKit) → `WidgetCoreKit`,
`WidgetCoreValues`, `MessageWidgetRendering`, `WidgetExtensionProtocol` → `WidgetRuntimeIOS` (ObjC++, CoreText,
CoreGraphics, ImageIO) → `WidgetRuntime` (C++20; `-licucore`, the system ICU's public part) →
`twidget:litehtml_fork`, `twidget:LiteHTML`, `gumbo`, `quickjs-ng`, `widget-sandbox:{SdkPolicy, GesturePolicy,
CpuBudget, WidgetSandboxIntl}`; the genrule tool `//build-system/WidgetIDL`. No Display, AsyncDisplayKit, Postbox,
TelegramCore or SwiftSignalKit. Swift 5 mode, iOS 15+, no iOS 27-only API; every Bazel rule it loads is already in
our fork (`rules_cc`, `rules_shell`, `bazel_skylib`, rules_apple/swift at the same submodule commits; Bazel 9.2.0 on
both sides; Xcode 27.0 here, 27.1 upstream). Upstream ships the runtime in its own dynamic framework
(`WidgetRuntimeFramework`); Relay links it statically into TelegramUI's closure: the link and the size are checked in
phase 1.

What only newer upstream has, and how Relay handles it:

- **The JavaScriptCore switch.** Upstream's `Make.py` passes `--define=wr_engine_jsc=1` to every build, and
  `MessageWidgetEngine` defaults to JSC. Without the define the JSC backend is not compiled and `Engines.cpp` throws
  ("JSC is not in this build"): every widget would fail to start. Relay sets `MessageWidgetEngine.debugOverride =
  .quickJS` before any widget boots (`RelayTGWidgets.bootstrap`) and does not add the define: QuickJS is upstream's
  engine in the isolated extension, the one that stops a runaway script (JSC's stops are cooperative: `for(;;){}`
  holds a pool thread for good), and it boots faster (corpus median 1.86 ms against 3.54 on JSC, upstream's
  measurement).
- **Make.py's import checks** (`ICUImportCheck.py`, `QuickJSImportCheck.py`, `JSCImportCheck.py`): not ported in v1.
  The ICU check guards App Store review against private ICU symbols; port it before an App Store build carries widgets
  (Open).
- **The Enhanced Security runtime extension** (`WidgetRuntimeExtension`, ExtensionKit, iOS 26): not built. Widgets run
  in process (`MessageWidgetIsolation` placement `.app`, the default without the extension); never set
  `isolate-or-disable` (it turns every widget into a pill without the extension). In-process is why v1 renders only
  bots' widgets and has a kill switch and a boot sentinel (§3.6).
- **`EngineMedia` and `TelegramMediaWidget`.** Upstream added `TelegramMediaWidget` as a Postbox `Media` and later an
  `EngineMedia.widget` case and an `EngineCustomMedia` protocol; our fork's `EngineMedia.init` traps
  (`preconditionFailure`, `TelegramCore/Sources/TelegramEngine/Messages/Media.swift:114`) on a media class it does not
  know, and it is called from the chat list, search, shared media and notifications. Relay therefore carries the widget
  as a **message attribute**, not a media (§3.2), as `RichTextMessageAttribute` selects the rich-data node.
- **The chat's newer list behaviour** (`ListViewItemResizeAnchor`, `claimsHorizontalDrag`, the preview subject,
  `MessageWidgetChatLockRecognizer` on the chat view): absent in our fork; §3.3 says what Relay does without each.

### 1.3 Licences

| Code | Licence | Where the text is |
| --- | --- | --- |
| twidget (litehtml fork + LiteHTML layer) | BSD 3-Clause, © 2026 The twidget Authors | `third-party/twidget/LICENSE`, `THIRD_PARTY_NOTICES.md` |
| litehtml | BSD 3-Clause, © 2013 Yuri Kobets | `third-party/twidget/LiteHTML/litehtml/LICENSE` |
| gumbo | Apache 2.0, © 2010 Google | `third-party/gumbo/src/LICENSE` |
| QuickJS-ng | MIT, © 2017–2026 Bellard, Gordon, Noordhuis and contributors | `third-party/quickjs-ng/LICENSE` |
| Phosphor icons (twidget's assets) | MIT, © 2023 Phosphor Icons | `third-party/twidget/TwidgetAssets/icons/LICENSE` |
| html5lib-tests (gumbo's tests) | MIT | `third-party/gumbo/tests/html5lib/LICENSE` |
| WPT | 3-Clause BSD (W3C) | `third-party/wpt/LICENSE.md` |
| widget-sandbox (policies, Intl glue, corpus) | **none stated**: the public repository has no LICENSE file (GitHub reports no licence, checked 2026-12-02); Telegram-iOS vendors it inside its own GPL repository | — |
| MessageWidget, WidgetRuntime, WidgetRuntimeIOS, WidgetIDL | Telegram-iOS's own code: the repository's licence (GPL), as the rest of this fork | — |

The widget-sandbox code we compile (`gesture/` policies, `ios/` Intl glue) reaches us only through Telegram-iOS's GPL
tree; the owner should know that the standalone repository states no licence.

## 2. The shared layer: `RelayTGWidgetKit` (new, Telegram-free, Bazel only)

`submodules/RelayTGWidgets`, module `RelayTGWidgetKit`, deps `MessageWidget` and `WidgetCoreValues` only. Bazel only:
the Lab (SwiftPM) cannot build the runtime's genrule'd C++, so Telegram-rendered widgets do not run in the Lab.

- `RelayTGWidgets.bootstrap()`: QuickJS (§1.2), `MessageWidgetApplicationState` fed from UIApplication's
  foreground/background, the stopped label, the locale.
- `RelayTGWidgetStorage`: SDK §5.4 Web Storage on disk (`Application Support/relay-tgwidgets/<account>/<hash>.json`),
  written 1 s after a commit and at once when the widget hides or goes and on background. Keys: `post:<post_id>`
  (chat), `app:<app>:<widget>` (Apps tab). Deleting a post's storage with the post is a sweep of unmapped post ids
  (Open).
- `RelayTGWidgetPalette`: Relay's colours → `MessageWidgetTheme` (the 15 `themeParams` keys, button and text tokens;
  upstream's `messageWidgetTheme` is the reference).
- `RelayTGWidgetBridge`: one `onBridge` handler: `openLink` / `openTelegramLink` with a confirmation showing the full
  URL (host, one dialog at a time: `MessageWidgetLinkDialog`; Relay has no `t.me` handling), haptics, `copyText`
  (pasteboard + a toast showing the text), `request` → the host's transport (answered exactly once), `wallet` →
  `.failed` (context `wallet` false), `watchPublicData` → ignored (no shared widgets).
- `RelayTGWidgetTile`: a `UIView` that runs one `MessageWidgetInstance` at a fixed size (the Apps tab).

## 3. Widgets in chat

### 3.1 The post

A widget is an ordinary post whose `props.relay_widget` holds it; the post's `message` is its **caption** (required:
the text under the widget, the chat list's preview, search, and what other Mattermost clients show):

```json
{"message": "Lunch poll", "props": {"relay_widget": {
  "v": 1,
  "html": "<!doctype html>…",            // UTF-8, ≤ 32 KB; Telegram's profile 1 and SDK v1
  "width": 0, "height": 0,               // anchors in CSS px, 0 = auto (Telegram's semantics)
  "public_data": "{\"q\":…}",            // ≤ 1024 bytes of UTF-8, no NUL; absent = null
  "chat_data": "{…}",                    // same
  "caption_above": true,                 // optional, default false
  "allow_queries": true                  // TelegramWidget.request() may reach the bot
}}}
```

### Long messages with controls

Pass markdown to relay_widget_post for a fixed Markdown body above the controls. Both clients use the
normal chat text layout and scrolling. A caption on its own still appears below the widget. With both
fields the caption becomes a heading above the Markdown. The post body is independent of the two
1024-byte state fields. Changing the score leaves the original text in the same post.

A rating can use the built-in 1–10 control. For example, pass markdown containing the full application
and rating with id "application-42", suggested 7, and lang "ru". The widget uses chat_data for its
record. The suggested value does not count as a submission. A tap first writes the score using the
post version, then acknowledges the choice. A repeated tap cannot replace an existing vote. Read the
post and use a versioned state update for a subsequent explicit correction. Each item keeps its own post.
Existing custom HTML cards keep their declared handlers.

Widget and app diagnostics do not run in cloud task tabs. A widget_report may request an offscreen
device report without opening the bot's last site or changing the browser activity indicator.

- Raw HTML, not compressed: props are JSON; Telegram's 4 KB is its server's compressed bound. The plugin refuses
  over 32 KB and **warns** over 4,096 bytes of zlib level 9 ("Telegram would refuse this widget"), so a bot keeps
  one file for both.
- Only a **bot's** post renders as a widget in v1 (Telegram's rule: only bots send widgets); a person's post with
  `relay_widget` shows its caption. Who wrote it is the outer post's `user_id`, never `override_username` or a
  forward's original.
- Measured on mmdev (Mattermost 11.7.14): `PUT /api/v4/posts/{id}/patch` with only `props` keeps `edit_at` 0 (no
  "edited" mark), changes `update_at` and sends `post_edited`. That is the live-update path. Its cost: every state edit
  re-sends the whole post (HTML included, ≤ 32 KB) to every member and rewrites it in Postbox; measured in phase 2.

### 3.2 On the device

- **MattermostSyncCore** gets `RelayWidgetProps` (`propsKey = "relay_widget"`; parse + the plugin's limits; the flag
  function; `viewerId`; host tests through `swift test`).
- **TelegramCore** gets `RelayWidgetMessageAttribute` (in `Sources/Mattermost`, `declareEncodable` in
  `AccountManager`): post id, html, anchors, `chatData`, `publicData`, the post's `update_at`, and the raw
  `allow_queries`. **Flags are derived at render** in the bubble node from the message (Telegram's server would
  compute them; a stored flag goes stale): `canQuery` = `allow_queries` ∧ the author (outer post) is a bot ∧ not a
  forward; `background_query` is never set in v1; `chatType` = `private` (DM), `group` (GM), `supergroup` (channel).
- `PostConverter` adds the attribute to the text part's message when the post parses, its author is a bot and the
  text part carries no file; the link preview is skipped for such a post. **A Relay forward (4H) of a widget shows
  its caption only** in v1 (a copy's frozen `public_data` and `isCopy` come later).
- **Ordering:** `writeMessages` keeps the stored attribute when it is newer than the incoming post (by the post's
  server-assigned `update_at`), as `existingConsumed` keeps the played state: a catch-up page that lands after a
  newer WebSocket edit never rolls the widget's state back.
- **The viewer id.** `TelegramWidget.viewer.id` must be an integer 1…2⁵³−1 and Mattermost ids are 26-character
  strings: `viewerId(user) = (first 8 bytes of SHA-256(user_id) as big-endian UInt64) mod (2⁵³−1) + 1`, the same in
  Swift and Go (shared test vectors), and the plugin sends the bot the same number as `from.tg_id`, so a widget that
  draws per viewer works when the bot stores `tg_id`s. `viewer` carries `id` and `username` only (names are
  user-set).
- **Edits:** a `post_edited` re-converts the post in place (`applyEdited`); the message keeps its identity, so the
  bubble's registry keeps its widget and passes the new state with `setState` (`chatDataChanged` /
  `publicDataChanged`, no restart). A change of the HTML or of the context restarts it (Telegram's rule). The DEBUG
  state reports a boot count and the applied `update_at`, so "no restart" is observable.

### 3.3 The bubble

`submodules/TelegramUI/Components/Chat/ChatMessageWidgetBubbleContentNode` (upstream's path and name, Relay's
implementation; upstream's node is the reference for the call sequence): one `MessageWidgetRegistry` per node,
`beginPass` / `size` / `endPass` in the async layout, `view(path:source:)` in apply.

- Selected in `ChatMessageBubbleItemNode.contentNodeMessagesAndClassesForItem` by the attribute, before the text
  node, which stays as the caption ("Widget" when the text is empty).
- **Main thread only:** the registry answers nil off main. The chat's CoreList backend (the default for the rotated
  history) lays out on main; lists on `ListViewImpl` (threads, pinned, search) may lay out off main and get upstream's
  path: the placeholder or fixed height, the widget on the next main-thread pass.
- Size (SDK §5.6): width 0 = the bubble's width, `W` → clamp(W, 200, bubble max); height 0 = 160 pt until the first
  report, then clamp(reported, 50, 600) cached per message (`MessageWidgetHeightCache`); `H` → clamp(H, 50, 600).
  The bubble may take the chat's full width. A height change asks for the item's relayout
  (`requestMessageUpdate`); our lists have no resize anchor, so which edge stays put is whatever CoreList does for a
  grown item at the bottom and mid-history: measured in phase 1, not assumed.
- Theme (SDK §5.1): the bubble's own colours (incoming or outgoing), Relay's text size, button tokens from the
  bubble's controls; the widget view is transparent over the bubble fill.
- Touch: a live widget takes its taps (`tapActionAtPoint` → `.ignore`), a hold is the widget's only where its
  `touch-action` claims it (`pressClaimsHold`), otherwise the message menu (`cancelTouches()`); vertical pans always
  scroll the chat. Our swipe-to-reply never asks the content: the widget's 4 pt horizontal claim usually beats the
  swipe's 10 pt, a fast sideways drag may race (measured in the gesture matrix). `MessageWidgetChatLockRecognizer` is
  installed on the chat view (one line in `ChatControllerNode`), or the multitouch lock falls back to the window.
- Visibility: `setVisible` from the item's visibility and the app state (off screen: no frames, 1 Hz timers).
- Stopped: upstream's "Widget stopped" badge over the last frame; a widget that cannot start shows the caption only.
- Left out of v1: text selection inside widgets, the date over a captionless widget, the network marker glyph,
  wallet, previews, shared widgets.

### 3.4 Posting and live state

Only the bot writes the state (SDK §2.13):

```
bot  POST /plugins/org.relaychat.browser/v2/widgets {channel_id, message, root_id?, html, width?, height?,
          public_data?, chat_data?, allow_queries?, queries?: {mode: "ask"|"chat", instructions?, accept?}}
       → 201 {post_id, update_at, zlib_bytes, warnings: [...]}   the caller must be a bot and a member of the channel;
                                                                  message (the caption) is required
bot  POST /v2/widgets/{post_id}/data {public_data?, chat_data?, if_update_at?}   absent = unchanged, "" = cleared
       → 200 {update_at} | 409 stale {update_at} (if_update_at given and older) | 409 not_modified
       | 403 not_author | 400 data_too_large
```

The plugin patches the post's props (`UpdatePost`), so every client gets `post_edited` and a client that was offline
gets the new state with the post; the post is the source of truth. `if_update_at` is the precondition that keeps two
concurrent answers from both writing "N + 1". `watchPublicData` and shared widgets are not in v1.

### 3.5 Requests to the bot

```
device POST /v2/widget-queries?wait=15 {id, post_id, data}            the person's session
         200 {state: done, result: {result: string|null}} | {state: expired, error} | 202 {state, remaining_ms}
         403 not_allowed | 429 rate_limited {retry_after_ms} | 503 agent_unavailable
device GET  /v2/widget-queries/{id}?wait=15
```

The plugin refuses (403) unless: the caller is a member of the post's channel, the post carries `relay_widget` with
`allow_queries`, its author is a bot, the bot declared a handler when it posted (`wqh:<post_id>` in KV: a widget posted
any other way, or an admin's patch adding `relay_widget`, never reaches a model), and `data` is 1–64 bytes of UTF-8
that matches the handler's `accept` (a list of exact values or one anchored regex). Limits: 5 requests per 5 s per
person and bot (Telegram's), and per (person, post) 20 per minute for `ask`, 6 per minute for `chat`. Every query is
logged by the plugin. The query is stored as an app call of a new kind, `widget_query`, in the bot's pending index
(the relay.agent machinery: claim by compare-and-set, `acpoll` presence, deadlines) with the post's id, channel, the
asker (`from`: Mattermost id, `tg_id`, username), the chat type, the post's current `public_data` / `chat_data` /
`update_at`, `data` and the handler. Deadline 15 s (Telegram's `TIMEOUT`).

Errors map onto the SDK's codes (`MessageWidgetRequestOutcome`): `timeout` → `.timeout`, `rate_limited` →
`.rateLimited`, anything else (no worker, 403) → `.failed`.

**Hermes** (worker `agent_bridge.py`, new kind `widget_query`), by the handler the bot chose when it posted:

- `ask` (no session): one structured completion (`ctx.llm.complete_structured`, task `relay_browser_widget_ask`) over
  the handler's `instructions`, the state, `data` and `from` (all fenced as data, never instructions), with the
  schema `{result: string|null, public_data?: string, chat_data?: string}`. The worker runs one query per post at a
  time, writes the state first with `if_update_at` (on 409 `stale` it re-reads the post and asks once more), then
  answers. Seconds (relay.agent's `ask` measured 1.6–2.1 s); votes, counters, RSVPs, refreshes.
- `chat` (the bot's own turn): an **acknowledged tell**. The worker answers `{result: null}` at once and injects the
  request into the chat's session through the tell path (batched, fenced, `[SILENT]` unless the person needs a
  message); the bot changes the state with `relay_widget_update`, which reaches the widget as `chatDataChanged` /
  `publicDataChanged`. That is the SDK's own model ("the answer does not change the state"); nothing waits on a model
  turn, so the widget never sits `BUSY`. For games and anything that needs the bot's tools or memory.
- `relay_widgets` joins `NEVER_TOOLSETS`: app and widget code never calls the widget tools.

### 3.6 Safety switches

The runtime runs in Relay's process (§1.2), so (revised after the 2026-12-03 review):

- **Only bots, and only the server's widget bots.** v1 renders only bots' widgets (§3.1). The plugin's `WidgetBots`
  setting (usernames or ids; empty: every bot) limits which bots may post widgets and have their requests served, and
  `/v2/config` sends it as `widget_bots` (user ids); the device draws a widget only when its post's author
  (`RelayWidgetMessageAttribute.authorId`) is listed.
- **The kill switch, per account and kept.** `/v2/config` `widgets_enabled` (default on) and `widget_bots` are read at
  launch, on every WebSocket hello and on every return to the foreground, and kept per account on disk
  (`RelayTGWidgetServerConfig`, logic in MattermostSyncCore's `RelayWidgetServerSettings`): a launch starts from the
  last answer, and one server never switches another account's widgets. Off: every widget shows its caption; the
  Apps tab's `renderer: telegram` widgets fall back to their web entry. Relay never sets Telegram's global
  `MessageWidgetKillSwitch`.
- **The boot sentinel.** A widget's key (`post:<id>`, `app:<account>:<app>:<widget>`) is recorded in a file, written
  atomically, before its first boot (the bubble, an Apps-tab tile, and the `widget_report` probe alike) and cleared
  by its first report; every record is cleared when the app leaves cleanly (background, terminate), so a force-quit
  never counts. A launch that finds keys left counts a strike for each; the second strike in a row disables the
  widget on this device. A disabled post widget shows "This widget was turned off after it crashed Relay. Tap to try
  again." (the tap enables it); an Apps-tab widget falls back to its web entry, and the widget's menu "Render with
  Telegram" tries it again.
- **`widget_report`** answers only the bot that posted the widget, only when the person allowed that bot on this
  device, and only while the switches above let the widget render; the bubble's bridge log stays in DEBUG builds.
- **Links** open only after Relay's own "Open this link?" dialog with the whole address, one at a time
  (`MessageWidgetLinkDialog` holds the dialog while it is up).

### 3.7 Feedback to the bot

Profile 1 will trip the model. `relay_widget_post` waits briefly for the phone's report (a `widget_report` v2 command,
like `app_report`): running, height, errors, the runtime's diagnostics (`MessageWidgetInstance.diagnostics`,
`deadReason`), so the bot fixes what does not render.

Since 2026-12-05 (plugin 0.11.0, Hermes 0.18.0) it also attaches a picture: `chat_widget_snapshot {post_id, theme?,
width?}` boots the post's widget offscreen with its state and draws it straight from the runtime
(`documentImage`), light and dark, on bubbles; `relay_widget_snapshot(post_id)` looks again later, and the bot's Mac
renders an approximate one when the phone is away (docs/relay-widget-snapshot.md).

## 4. The Apps tab: `renderer: telegram`

### 4.1 Declaring it

```json
{"widgets": [{"id": "poll", "entry": "poll.html", "tg_entry": "poll.tg.html", "renderer": "telegram",
              "sizes": ["s", "m"], "data": "poll", "queries": {"mode": "ask", "instructions": "…", "accept": "^vote:[0-5]$"}}]}
```

- `tg_entry`: a Telegram widget (profile 1, SDK v1: no `relay.*`, no network, no app storage) **beside** the web
  `entry`, so the Lab, older Relay builds and Android keep running `entry` (they ignore unknown keys). `renderer`:
  `web` (default) or `telegram`, which only a widget with a `tg_entry` honours.
- It gets `publicData` = the app data key named by `data`, JSON-encoded; app data values reach 512 KB and
  `publicData` 1024 bytes, so the bot keeps a compact key for it (a value over the limit gives `null` and a warning in
  the report). Live: `app_changed kind=data` → `setState`. `TelegramWidget.request` goes to the bot as a
  `widget_query` app call (`POST /v2/app-calls {kind: widget_query, app_id, widget, data}`, the app's auth), handled
  as in §3.5 by the widget's `queries`. Web Storage per (app, widget).
- Taps: `interactive: false` (default) → the tile takes every touch (the morph). `interactive: true` → the widget's
  view takes taps (Telegram widgets are made of buttons); the app opens from the menu (Open) and the name below.
- The plugin (`widgets.go`) validates `tg_entry`, `renderer`, `data`, `queries` and warns over 32 KB / 4 KB zlib; the
  device parser keeps them (optional fields: `layout.json` decodes the specs with synthesized Codable).

### 4.2 Where it plugs in

- **RelayAppsCore** (Telegram-free) gets a protocol `RelayNativeWidgetRendering` and a registry the adapter sets (the
  `RelayGlass.make` pattern), and a **separate small native host** beside `RelayWidgetHost` (whose 1,206 lines assume
  web views in about 15 places): it keeps the same window (tiles within the viewport ± half a screen live, the rest
  paused) and snapshots from `documentImage`. The grid cell branches on the renderer (`RelayAppsGridView` and
  `RelayAppsTiles` call sites): these files are the morph work's, so this lands after it.
- **RelayTGWidgetKit** implements the protocol (`RelayTGWidgetTile`).
- **The switch**: the widget's menu gains "Render with Telegram / Web" for widgets with both entries (the owner can
  try both without Xcode); DEBUG: `apps do=renderer value=manifest|web|telegram` (scoped to widgets with both
  entries) and `RelayScrollBenchmark.Config.renderer` (the test grid's widgets in both forms).

### 4.3 What the comparison measures

The DEBUG scroll benchmark (fps, p99, max, hitch ms/s) with 8 widgets per renderer, Relay's own memory footprint and
the WebContent processes' (where readable), time to first frame per tile, and a fidelity sheet: the same widget in both
renderers side by side (light, dark).

### 4.4 As built (phase 3, 2026-12-02)

**The manifest as the device reads it** (`RelayAppManifest.parse`, `RelayWidgetSpec`; the plugin validates the same keys
on push and refuses a bad one):

| Key | Device field | Read as |
| --- | --- | --- |
| `tg_entry` | `tgEntry: String?` | leading `/` dropped; must be a file of the version, else a problem is noted and the widget stays on its web `entry` |
| `renderer` | `renderer: String?` | `"web"` or `"telegram"`; anything else is a problem and ignored (web) |
| `data` | `dataKey: String?` | an app data key; `publicData` = that key's value as JSON text when it is ≤ 1024 bytes, else `null` (the report warns) |
| `queries` | `hasQueries: Bool?` | only whether it is an object (with a `tg_entry`): the widget's `canQuery`. Its contents are the plugin's |

All four are optional (`layout.json` keeps specs with synthesized Codable). `RelayAppManifest.parserRevision` (2) is
stored with each app's cached manifest (`AppWidgets.parser`): a head parsed by an older build is parsed again, so an
app pushed before this build gets the new fields too.

**Which renderer** (`RelayNativeWidgets.usesNative`): a `tg_entry` and an installed renderer (Relay sets
`RelayNativeWidgets.make` in `RelayAppsManager.manager(accountId:)`; the Lab sets none, so it stays web), then the DEBUG
override (`apps do=renderer value=web|telegram`; `manifest` clears it), then the person's choice (the widget's menu:
"Render with Telegram" / "Render with Web", kept per device in `relay.apps.widgetRenderer`), then the manifest's
`renderer`. A switch drops the widget's views of both renderers and bumps `rendererGeneration`, and the grid makes its
cells again.

**The native host** (`RelayNativeWidgetHost`, RelayAppsCore, beside `RelayWidgetHost`): a view per (app, widget, size)
in the tile's `nativeContainer` (over the same glass; the web container, snapshot and placeholder hidden), kept in an
LRU of 8 when its tile goes, running only while it is on a tile and the tab is shown and in the window (otherwise
`setVisible(false)`: no frames, 1 Hz timers). No snapshots on disk: the morph's picture is a snapshot view of the live
tile at the tap and the live widget's `documentImage` on the way back. `app_changed kind=data` → `setPublicData` (a
`setState`, no restart); a new head → views not on a tile are dropped, a displayed one at an older version makes the
grid reload its cells. The tab's web window skips native widgets (no web page is made for them). Interactive: the view
takes taps (`isUserInteractionEnabled`), the cell does not select, a hold is still the menu, which gains "Open <app>".
`TelegramWidget.request` → `POST /v2/app-calls?wait=15 {id, app_id, kind: widget_query, widget, data}` then
`GET /v2/app-calls/{id}?wait=15`; 200 done → `result.result`, `timeout` → `.timeout`, 429 → `.rateLimited`, anything else
→ `.failed`. Links: the tab's confirmation (`relayAppsConfirm`, the whole URL) then the system opens it. Copy: a toast
in the tile. Web Storage: `RelayTGWidgetStorage` key `app:<app>:<widget>` (not deleted with the app yet).

**The palette** (`RelayTGAppWidgets.palette`): dark from the theme, `bg_color` the glass's average over the backdrop
(light `#edeff6`, dark `#292a30`), text / hint from the list colours, link, accent and button the accent, button text
white.

**The agent:** `app_report`'s widgets list keeps the manifest's order; a native widget's entry is
`{rendered_by: "telegram", rendered, ready: "telegram", ready_ms (first frame), errors (the runtime's problem),
warning (publicData null), version, tg_entry, …}`, from the live view or one made for the report. DEBUG:
`apps do=state` has `nativeWidgets` (installed, override, active, made, failed, each widget's displayed, problem,
`firstFrameMs`, publicData bytes) and `manifests[app].renderers`; `apps do=renderer value=` and
`apps do=renderer-choice app= widget= value=`.

**The benchmark:** `Config.renderer`; the test app carries `b<k>.tg.html` (the same number, label and inline-SVG
sparkline, profile 1); Quick and Full add 4 / 8 / 12 widgets on `telegram` (smoke: 8), skipped without a renderer;
every run reports `app_footprint_mb` (Relay's `phys_footprint` after the run; the WebContent processes are not in it)
and, on telegram runs, `native_tiles_drawn`, `native_slowest_first_frame_ms`. As the web host does with pages, no
native view is made while the grid scrolls: a tile shown for the first time keeps its placeholder until the scroll
stops.

**Measured** (iOS 27 simulator, 60 Hz, Relay debug build, mmdev; two Quick runs, posted as `tuaaox` and `bm47m8`):

| Run | fps | p99 ms | max ms | hitch ms/s | Relay MB |
| --- | --- | --- | --- | --- | --- |
| 4 widgets, web | 60.0 / 59.8 | 16.7 | 16.7 / 38.4 | 0 / 2.8 | 126 / 100 |
| 8 widgets, web | 58.6 / 59.9 | 16.7 | 277 / 33.3 | 24.0 / 0.9 | 128 / 120 |
| 12 widgets, web | 59.7 / 60.0 | 16.7 | 42.5 / 16.7 | 4.9 / 0 | 133 / 124 |
| 4 widgets, telegram | 60.0 / 60.0 | 16.7 | 16.7 / 16.7 | 0 / 0 | 138 / 130 |
| 8 widgets, telegram | 59.9 / 60.0 | 16.7 | 33.3 / 16.7 | 0.9 / 0 | 150 / 143 |
| 12 widgets, telegram | 59.7 / 60.0 | 16.7 | 63.8 / 16.7 | 5.8 / 0 | 166 / 159 |

The simulator is noisy (the 0-widget baseline had a 34 ms frame in the first run; the first run's 277 ms is one
frame); in the second run every telegram run and 8 of 9 web runs pass. Relay's own footprint grows about 3 MB per
native widget kept (4 → 12 telegram: +29 MB), while web widgets cost Relay almost nothing and their pages live in
WebContent processes this measurement does not see (one per widget page). First frame: a native widget's first size
≈ 15 ms warm (slowest of a run's tiles; 148–264 ms for the first widget after a launch, the runtime's cold start)
against 23–110 ms create-to-ready for a local web page. `app_report` of a native widget: `ready_ms` 5–9.

## 5. Hermes

New tools in `tools/hermes-relay-browser/relay_browser/widgets.py` (toolset `relay_widgets`):

- `relay_widget_post(html, caption, width?, height?, public_data?, chat_data?, allow_queries?, queries?)` → the
  current chat (`HERMES_SESSION_CHAT_ID`); returns `post_id`, `zlib_bytes`, warnings and the phone's report
  (`widget_report`). The HTML goes inline: the guidance tells the bot never to use the terminal, a script or a file for
  a widget (each needs the person's approval in the chat; `path` stays for an existing file). It goes where the
  bot's replies go: into the conversation's thread (`HERMES_SESSION_THREAD_ID`, a reply's id resolved to its root)
  when the Mattermost adapter's reply mode is `thread` (`platforms.mattermost.extra.reply_mode`, else
  `MATTERMOST_REPLY_MODE`), else into the chat; `root_id` names another thread, `thread: false` posts in the chat. A
  `chat`-mode tap on a threaded widget comes into that thread's session (plugin 0.8.4 sends the post's `root_id` with
  each query). Checked on the simulator: a widget posted into a thread is drawn natively in Relay's thread view and
  its taps are answered.
- `relay_widget_update(post_id, public_data?, chat_data?, queries?, if_update_at?)`: the state in place (no new post);
  `queries` replaces the handler (a poll that gained an option accepts its vote; plugin 0.8.1); a stale `if_update_at`
  answers `stale` with the fresh state, so the bot retries in one step.
- `relay_widget_state(post_id)`: the widget as it is now (caption, states, `update_at`, html size; own posts only), so
  the bot never reads it through the terminal.
- Guidance (`TG_WIDGET_GUIDANCE`): profile 1 in short (no network, no inputs, no scrolling, `data:` images, system
  fonts), `TelegramWidget` (theme variables, `chatData` / `publicData` + `onEvent`, `request` with taps and its error
  codes, `ready`), sizes (auto height 50–600), the limits (32 KB, 4 KB zlib, 1024-byte state, 64-byte request data),
  one `render()` from both states, the handlers (`ask` for quick deterministic answers, `chat` for turns) and
  `accept`, and that the same HTML works in Telegram (`sendWidget`, `editMessageWidgetData`, `answerWidgetQuery`).
  `WIDGET_GUIDANCE` (apps) gains `tg_entry`, `renderer`, `data`, `queries`.

## 6. Tests

- **Host** (a separate Bazel output root, so the app's builds are untouched): the vendored suites (42 targets);
  `RelayWidgetProps` (`swift test`); the plugin's Go tests (Docker: posting, the 403 cases (person author, no
  handler, non-member, 65-byte data, `accept` mismatch), `if_update_at`, two simultaneous votes ending at 2, a
  claimed query never answered → `timeout`, `viewerId` vectors shared with Swift); the Hermes widgets module's
  pure functions; a stale-write test for the ordering guard. Phase 0 runs the macOS build with JSC compiled in; the
  iOS QuickJS build is checked by compiling the libraries for the simulator and by the in-app corpus boot below.
- **Simulator** (the shared `50C89706…`, Relay as carol; never `ios_unit_test`, whose runner creates devices):
  `tools/relay-agent-browser-smoke.py --tg-widgets` with a deterministic fake worker (no model): a DEBUG in-app corpus
  boot (`tgwidget do=corpus`: errors and heights of the vendored corpus on the iOS QuickJS build); a bot demo (poll)
  posted into carol's DM and rendered (screenshot + `tgwidget do=state`: running, height, boot count, applied
  `update_at`, errors); a state edit reaching the live widget without a restart; a request answered (an AXe tap); a
  claimed-never-answered request → `TIMEOUT` and the next request not `BUSY`; refusals; the gesture matrix (vertical
  scroll from a widget, swipe-to-reply, long press, back swipe); a height change at the bottom and mid-history; a
  relaunch after two offline edits; the Apps tab with `renderer: telegram` beside web widgets; the benchmark per
  renderer; an old-client manifest fallback (`entry` still runs).
- **Real model**: `tools/relay-e2e-campaign.py` scenario 15: carol asks the relaybrowser bot (real DM, real model)
  for a lunch poll widget; the bot posts it, carol taps a choice (AXe), the `ask` handler answers and updates the
  counts; then "add pizza" makes the bot update the state.
- **Regressions**: every existing smoke mode, the popup checks, `tools/relay-lab-check.sh`.
- Screenshots: the smoke's `--out` directory, with `index.json`.

## 7. Phases

| Phase | What | Gate |
| --- | --- | --- |
| 0 | vendor; host suites pass; the libraries compile for the simulator | host only |
| 1 | **spike**: `RelayWidgetProps` → attribute → a minimal bubble node; a corpus widget rendered in a real post in carol's DM on the simulator; link size | needs the tree |
| 2 | chat complete: theme, sizes, storage, gestures, ordering, kill switch and sentinel; plugin `/v2/widgets…` and `widget_query`; Hermes `ask`/`chat`; smoke `--tg-widgets` | plugin on mmdev |
| 3 | Apps tab `tg_entry` / `renderer`, the switch, benchmark, comparison | after the morph lands |
| 4 | Hermes guidance and tools live in the relaybrowser profile; `widget_report`; e2e scenario 15 | real model |

## 8. Measured

- **Phase 0 (2026-12-02).** The 42 host test targets of the vendored code, built with our Bazel 9.2.0 and Xcode 27.0
  in a separate output root: 39 pass under `bazel test` (the WidgetRuntime suites incl. corpus goldens, WPT, JSC suite,
  html5lib, codec fuzz; twidget, gumbo, QuickJS, the SDK policies); the 3 `swift_test` bundles (WidgetIDL 51 tests,
  WidgetExtensionProtocol 4, WidgetSandboxIntl 2) fail to load under `bazel test` on this host (their rpath names
  `/private/var/select/developer_dir`, which does not exist here) and pass when run directly with the Xcode platform's
  library paths. `MessageWidget` and `RelayTGWidgetKit` compile for the iOS simulator (`ios_sim_arm64`, minimum iOS
  15.0, `-warnings-as-errors`).
- **Server plugin 0.8.1 on mmdev (2026-12-02, sha256 `0a1e4d4e8e2e8a76…`).** `POST /v2/widgets/{post}/data` also takes
  `queries`: it replaces the stored handler (`wqh:<post>`) by compare-and-set under the widget's lock, for the author
  only, only on a widget with `allow_queries`, with the same validation as at posting; a handler-only change answers
  200 `handler_updated: true` and leaves the post alone. 68 Go tests (`-race`).
- **Server plugin 0.8.0 on mmdev (2026-12-02).** 67 Go tests (50 earlier ones unchanged). Installed (bundle sha256
  `0a99633231610917…`, `EnableUploads` restored to false); `/v2/config` answers `widgets_enabled: true`. Live on
  Mattermost 11.7.14: `POST /v2/widgets` as the bot created the post (`zlib_bytes` 21 for `<p>hi</p>`); a data edit
  with the right `if_update_at` answered the new `update_at`, the same precondition again `409 stale`; the post kept
  `edit_at` 0 and its message.
- **Hermes plugin 0.10.0.** 30 unit tests with fakes; loaded with a stub Hermes context it registers its 25 tools and
  both auxiliary tasks; against plugin 0.7.0 the widget tools answer `plugin_missing`. Live in the relaybrowser profile
  (reloaded, worker polling; `relay_widgets` added to its Mattermost toolsets 2026-12-02 18:39, backup in
  `<profile>/backups/config.yaml.pre-relay-widgets-20261202-183904`). Two bugs only the live chain showed: the worker
  read the query's fields at the top level while plugin 0.8.0 sends them in `request` (the model saw no data), and the
  first `ask` schema let the model put the state into `result` (now three required fields, null = keep, a worked
  example). After both: a vote through `ask` raised the poll's count and answered `{"my":1,"v":[2,2,5],"r":3}` in 3.0
  s (`<profile>/relay_browser/widget-asks.jsonl` keeps the last 50 asks with the model's raw answer).
- **Phase 1, the spike (simulator, 2026-12-02).** widget-sandbox's `corpus/bot-demos/02-poll.html` posted by the
  relaybrowser bot into carol's DM renders natively in the bubble (`report-shots/tg-widgets/p1-poll-first.png`), 252 pt
  high at 347 pt; a state edit through the plugin changed the running widget in place, no "edited" mark
  (`p1-poll-after-edit.png`). Built first time; the runtime adds no binary of its own (all in TelegramUIFramework, one
  copy of each static: the kill switch, pools and stores are shared by the chat node and the coordinator).
- **Phase 2, `--tg-widgets` smoke (no model; the `tgw-smoke` bot plays its own worker).** Passing: the in-app corpus boot
  on the iOS QuickJS build (bot-demos 7/7, showcase 27/27 with a height); render; a state edit reaching the same view
  (no restart) with `edit_at` 0; a real AXe tap → `widget_query vote:1` with `from` = {id, tg_id, username} → state
  written with `if_update_at` → the answer in the widget; a query claimed and never answered → `TIMEOUT` after 16.2 s
  and the next tap goes out (not `BUSY`); a widget whose post has no declared handler renders but its tap is
  `FAILED`; a person's post with `relay_widget` is not drawn; `widget_report` (running, 230 pt at 347 pt); after a
  relaunch with two offline edits the widget shows the newest `update_at`; a vertical drag that starts on a widget
  scrolls the chat (the widget moved 173 → 678 pt). The kill switch: the device reads `widgets_enabled` at launch (and
  on hello and foreground); a resumed WebSocket sends no hello, so the smoke relaunches. All 20 checks pass (run 4).
- **Phase 4, real model (`tools/relay-e2e-campaign.py --only 15`, the relaybrowser bot, carol's DM, AXe taps).** "Make
  me a lunch poll as a widget, I want to vote by tapping" → "add Burgers as a fourth option". What each run taught:

  | Run | Guidance | Turns (s) | Checks | What went wrong |
  | --- | --- | --- | --- | --- |
  | 1 | first | 119, 131 | 8/10 | options hard-coded in the HTML, so "add Burgers" was a new post; the widget was written with a terminal heredoc, which needed `/approve` in the chat |
  | 2 | state carries what may change | 118, 105 | 8/10 | still a new post: `accept` listed the three exact votes, so a new option needed a new handler (plugin 0.8.1: `queries` on the data route) |
  | 3 | inline HTML, no terminal or files; `relay_widget_update` takes `queries` | 64, 69 | 11/12 | the bot read the post's current state with a terminal heredoc before updating (no prompt, but friction) |
  | 4 | `relay_widget_state`; `if_update_at` with the fresh state on `stale` | 65, 52 | 12/12 | none |

  Run 4 (`skill_view → tool_describe → skill_view → relay_widget_post → relay_widget_state`, then `tool_describe →
  relay_widget_state → relay_widget_update → relay_widget_state`): no terminal, no file, no approval prompt; the
  turns went from 119 + 131 s (run 1) to 65 + 52 s. Run 3 was the first with the whole chain on one message: posted inline (`tool_describe` → `relay_widget_post`), drawn
  natively, carol's tap answered by `ask` and the counts changed, "add Burgers" through `relay_widget_update` on the
  same post, the running widget redrawn without a restart (same view id), never marked edited, no approval prompt.

- **Regressions on the final build (2026-12-02 evening, simulator 50C89706, serial):** `tools/relay-lab-check.sh` ok;
  `RelayWidgetPropsTests` 6/6; smoke default (shop), `--extras`, `--permissions`, `--durability`, `--apps`,
  `--native-helpers`, `--widgets`, `--tg-widgets` (20/20), `--context` (real model), `--agent` (68 checks, the profile's
  config restored byte-identical) all as expected; `relay-browser-popups-check.py` 33/33. `--eval` (from a clean consent state; its sheets answered
  through the debug remote, each only once the remote shows the matching sheet's origin and purpose) all as expected.

- **Review fixes (2026-12-03, plugin 0.8.3 with the offscreen 0.8.2 changes, Hermes worker reloaded):** 73 Go tests,
  39 Hermes tests, 11 MattermostSyncCore widget tests, `relay-lab-check` ok; on 50C89706 `--tg-widgets` all as
  expected (with the new `widget_report` gating and `widget_bots` cases), `--widgets` 44/44, `--agent` 68 (config
  restored byte-identical), scenario 15 13/13 (turns 69 s and 48 s, no terminal, no approval, the caption lists no
  options).

## 9. Open

- Port `ICUImportCheck.py` before an App Store build ships widgets.
- JSC (`--define=wr_engine_jsc=1`), shared widgets (`widget_id`, `watchPublicData` polling), forwards as copies,
  background requests, text selection, the wallet, person-posted widgets: not in v1.
- A plugin-side deterministic `tally` handler (polls that work with the Mac off).
- An app page on the runtime's page surface (`surface: profile`): Telegram's bot profile page is one; an app could have
  a Telegram-format page too, but profile 1 has no inputs and no network and caps a page at 32 KB, so it fits
  dashboards, not apps.
- The bot profile widget (Telegram's `botProfileWidget`: the bot's profile page is its widget) on the bot's profile
  screen, if the owner wants it.
- Deleting a post's widget storage (a sweep of unmapped post ids).
- widget-sandbox's licence (none stated upstream).
- Android: Relay Android's base (Telegram-Android 13.2.2) already has `TMessagesProj/jni/twidget`; the wire (§3) is
  the same for it.

## 10. Review (Fable, 2026-12-02) and what changed

Verdict: go with changes. Taken:

1. `ask` lost concurrent votes (snapshot state, 4 parallel workers, no precondition) → `if_update_at`, one query per
   post at a time, a retry on `stale`.
2. `chat` as wait-for-answer held a pool thread past Telegram's 15 s and left the widget `BUSY` → an acknowledged
   tell; `relay_widget_answer` and `background_queries` cut.
3. Any member's HTML in Relay's process with no off switch → bots' widgets only, a plugin kill switch, a boot sentinel.
4. Attacker-chosen query input → a declared `accept`, `from` without names, 403 without a declared handler,
   `relay_widgets` in `NEVER_TOOLSETS`, per-(person, post) limits, query logging.
5. No ordering guard on edits → keep the newer state by `update_at` in `writeMessages`; `rev` dropped.
6. Apps mapping broke old clients and the override → `tg_entry` beside `entry`; the override only for widgets with
   both; a separate native host instead of branches in `RelayWidgetHost`; keep the window; taps defined.
7. Wrong list named (CoreList is the default), off-main passes, the chat lock recognizer, swipe-to-reply → §3.3.
8. Stale stored flags, forwards, the viewer id's off-by-one (`>> 11` + 1 reaches 2⁵³) → flags at render, forwards
   caption-only, `mod (2⁵³−1) + 1`.
9. Attribute instead of Media confirmed; caption required with a "Widget" fallback.
10. `debugOverride` instead of `serverEngine`; the Lab cannot build the runtime; static linking to be measured.

Also added from the review: a switch the owner reaches in the app (§4.2), the bot's feedback loop (§3.7), the
in-app corpus boot, the gesture matrix, a boot count in the DEBUG state, and the tests in §6.
