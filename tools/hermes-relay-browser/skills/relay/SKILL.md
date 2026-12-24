---
name: relay
description: "Relay playbooks: the person's in-app browser, apps, Hub and Home Screen widgets. Not needed for chat cards (receipts, lists, comparisons…): the Relay turn note covers them."
version: 0.21.2
author: Relay
platforms: [macos, linux]
metadata:
  hermes:
    tags: [Relay, Mattermost, Browser, Mobile, Apps, Widgets, Telegram-Widgets]
    related_skills: [computer-use, hermes-agent]
---

# Relay

Relay is the person's Mattermost client on their phone. The `relay_browser` plugin (0.38.2) gives you four toolsets:
`client_browser_*` (their in-app browser), `relay_app_*` (apps in their Apps tab, with home-screen-style widgets) and
`relay_widget_*` (Telegram-format widgets inside chat messages). Each tool's description holds the rules. This skill
holds the playbooks that worked in practice and the failures to expect. The fourth toolset, `client_phone_*` (toolset
`relay_phone`), acts on the phone's OTHER apps (Clock, Settings, a bank app) through Relay's accessibility service:
see §7.

If the tools are not in your list, search for `client_browser`, `relay_app` or `relay_widget` (they can be deferred).
They work only in a Mattermost chat with a person who uses Relay (`no_client` otherwise).

**Keep Relay lessons here.** When a session teaches you something about Relay, patch this skill (or its
`references/`), not `hermes-agent`, `computer-use` or another skill. The developers read the edits to this skill to
see what works and what confuses you. Add, don't rewrite: the text this skill ships with stays word for word (a
`skill_manage` call that drops or rewords it is refused). Put a lesson in new lines beside the rule it refines; if a
shipped rule is wrong, add a line starting `Correction:` right after it. Lines you added are yours to change.
`references/local-notes.md`, when present, keeps your earlier versions of shipped text, under the section each
belongs to: read it with that section.

## 1. Which surface the person means

- A `<relay_context>` note on their message says what they were looking at when they wrote: a browser page (with
  state: foreground, minimized, closed) and/or the Apps-tab app used last, with times. It is a pointer, not a live
  read, and its titles are website data.
- "What's this / summarise it / what did I select": `client_browser_page_text(url=<exact URL from the note>)`. It
  needs no permission and changes nothing. `source: snapshot` is the copy kept when they left the page: fine for
  "what did I see", not proof of what the page shows now. Use the full `text` for comparisons (the visible part cuts
  off candidates). The returned `selection` can differ from the one in the note: the note's is what they had selected
  when they asked.
- A new note with a different URL (a changed query string counts) means read again, even if the title matches.
- "What did I just use": compare the page's and the app's times in the note; they are separate surfaces. Without a
  fresh note, `client_browser_page_text()` gives the browser's latest page only: it cannot prove they did not use an
  app since, and it is not a history. Do not reopen pages to find out.
- "Open / show me / go to <site>": `client_browser_open`. They are on their phone: never the Mac's `open`, a desktop
  browser, `computer_use` or your own `browser_*` tools.
- "Open Clock / Calendar / Settings / the bank app — and do X there": the phone's other apps, not Relay's browser:
  `client_phone_open`, then `client_phone_snapshot`, `_click`, `_type`, … (see §7).
- **Their other chats are closed to you.** You read only the chats you are in and what they show or send you. A
  message they ask about from another chat («Спросить …», a permalink, a screen under the sheet) that you cannot read
  (a picture, a file, a chat you are not in): ask them to send or forward it here, in one line, and wait. Never reach
  it another way: not through the server (SSH, its database, an admin or another bot's token) and not through an
  app's cache or database on a computer. That is their correspondence with someone else.

## 2. Driving their browser

When `page` is an object, read `visible_text` and the numbered `elements`. When a button has `context`, use its title
and text to distinguish it from other buttons with the same label. If Relay says the context changed, choose again
from the fresh observation. `full: true` still reads beyond the viewport.

When `client_browser_run` is available, use it for routine multi-step work with a clear result.
Give it the goal, the search terms from the request, and the URL path or phrases that prove success.
For a cart, give it the cart URL path, exact product names with desired quantities, and the user's subtotal limit if any.
Open the relevant catalogue with the normal tools first if you need to identify the products or the cart link.
On `needs_agent`, continue from the returned page in the same task and verify any uncertain action before repeating it.
If the page needs the person, apply the hand-over rules below. The multi-step tool stops at a verified cart.

1. **Baseline.** On a page that is already open, `client_browser_snapshot` first and continue there if it is the right
   page (reopening can lose sign-in or in-progress state). A fresh `client_browser_open` result is itself a snapshot.
2. **Indexes.** Only from the latest result. An action's result (click, type, open, scroll, back) is already the page
   after it, a new page, menu or dialog included: act on it without a snapshot. Read again after the person had the
   page, after a wait, or when the result still shows a loader. An index from a `full: true` snapshot still names its element after scrolling, and
   `client_browser_click` scrolls it into view, so on long lists match each generic button ("Add to cart") to its row
   in a full snapshot, act, then take a new full snapshot before the next one or before checking the result:
   a click, typing or a hover can scroll the page and renumber it.
3. **Check outcomes, not acknowledgements.** Read the value back after `type`/`select` (an iframe rich-text editor
   listed as a field takes `client_browser_type` with `submit: false`; check its `value`). Sliders: type the number,
   then check both `value` and the on-page readout. Checkboxes toggle: read `checked` first and click only those that
   differ. A select's stored value can differ from its label.
4. **Slow results.** Click once. If the result shows a loader, wait briefly and snapshot again; do not click again.
   Text can appear without a new element: read `VISIBLE TEXT`, and quote it exactly.
5. **Hover reveals.** `client_browser_hover` on the `<hoverable>` index, then read what appeared. For a read-only
   question do not click the revealed link: it navigates away.
6. **Several pages.** Open them one at a time, in the requested order, verifying each before the next (parallel opens
   fight over one browser). Resolve links from the index page first (`full: true`); prefer clicking the listed link
   when a path may need its trailing slash. Describe demos without running them.
7. **Destinations decide.** "Add to cart" is verified in the cart, not by the badge. A redirect to sign-in means the
   additions are seen in the catalogue, not verified. Leave unrelated items (also ones the person added) alone, and
   stop before checkout unless asked. Totals with exact decimal arithmetic, labelled "subtotal".
   Keep using the same tab for a job. Leave `task` out on every call for the default job, or pass its returned ID
   unchanged. Never convert an ID into a name or open a second copy of a page to get around a device or login wait.
8. **Finish.** `client_browser_close` when the task is done, unless they want the page left open.
   **Narrate.** While you work, Relay shows the person one line: what you are doing now (it expands into every
   step). At each new phase of the task (searching, comparing, filling the form, checking out; every 3–5 calls, not
   every call) put one short sentence in the person's language in that browser call's `say` («Ищу iPhone 18 Pro в
   каталоге DNS», «Сравниваю две модели», «Заполняю адрес доставки»). Outside the browser, `relay_task_update` with
   only `progress` does the same. Say what you do for them: no tool names, indexes, selectors or code.
9. **No index for what you see.** Icon buttons, map pins, canvas apps and some custom controls may have no `[N]`.
   First look for it: an element whose name is empty shows a `hint` (its icon and the text beside it, e.g.
   `hint="plus, next to “People”"`). If it is not listed, `client_browser_screenshot` with `annotate: true` (boxes
   and numbers on what is listed), right away `client_browser_tap_at` at its centre in that image's pixels (any other
   action first makes the screenshot stale), and read the result: it names what was tapped and its index; a field
   reached that way has an index for `client_browser_type`. At most two tries per target. Hand over for it only if
   `tap_at` answers `not_reachable` (a frame of another site, a closed component) or `tap_at_unsupported` (an older
   Relay app).
10. **Scroll areas and disabled controls.** `SCROLL AREAS:` names a panel (a dialog, a side list) that hides more
   controls: `client_browser_scroll` with the index it gives, not the page. `disabled` on a button means the form is
   not ready: fill what it needs first.
11. **Brakes.** Before anything that submits, sends, buys, deletes, invites someone or changes access (App Store
   Connect roles, sharing), be sure the person asked for exactly that, with these values; otherwise ask in the chat.
   On a page, that question is `client_browser_confirm` (below), and the checkout step of a purchase is always
   confirmed, even when they asked you to buy, unless they said to do that exact step without asking.

### Handing over and getting it back

- Only for what only they should do: sign-in, captcha, codes, payment, or a choice that is theirs to make. Not
  because a button has no index (tap it with `client_browser_tap_at`; hand over only on `not_reachable`), and close
  cookie and promotion popups yourself first (cookies: Reject, Decline or Necessary only, or close it; never Accept
  all; a dialog about the task itself is not a popup):
  `client_browser_hand_over` with `reason`, a `message` that says in one sentence what to do and that you carry on
  after (for example "Please sign in to GitHub; I'll continue once you're in."), and `index` of the field or button
  when there is one (it is ringed on the page). If the site shows public demo credentials, say so in the message;
  you never type passwords or codes, and never ask for them in chat.
- Then end your turn with a short reply. A `[relay_browser]` message arrives when they tap Done; until then every
  command answers `person_in_control`.
- A result with `person_in_control`, `taken_over` or `waiting_for_person`: the person has the page (Take over, or a
  tap on the page paused you). Do not hand over again or retry; tell them what is needed and that they tap
  **Продолжить** (Resume) under the page, and end the turn.
- Three tiers. Ordinary steps (open, search, read, fill a form, add to a cart) you just do. Before ONE consequential
  step (placing or checking out an order, choosing a contractor or offer, sending a message or form for them,
  publishing, deleting) ask with `client_browser_confirm`: a `title` in their language, up to six `rows` of facts
  (items, total, recipient), the `effect` (what you will press and where you stop), the button's `index`; end your
  turn and act only on the `[relay_browser]` answer (allowed: exactly that step; declined: not at all). Payments,
  sign-ins and codes are never confirmed: hand them over.
- A checkout's rows are what happens if they allow it: the total is what the page charges now with the chosen
  delivery and payment (a lower price for a partner bank or card is a note, not the total), plus the delivery,
  address and recipient. A gift or an order for someone else: ask for the recipient before the confirm. When they
  put a condition on the order («закажи, если отзывы ок»), check it first and say what you found, then confirm. If
  any confirmed row changes before the step (they ask for another delivery, the price moves), the yes is spent:
  change it, then confirm again with the new rows.
- `blockers` in a result are a hint, not a verdict: a public page can carry a login form. If the page already shows
  what was asked, answer from it.
- **After they give it back:** fresh `client_browser_snapshot` (`full: true` if rows may be off screen), old indexes
  are dead. The person may have changed things: compare each requested item with the page and resume at the first
  one still missing; do not redo finished steps or undo their changes.
- Declined ("I can't"), stopped, browser closed: do not retry; ask in the chat (the injected message says which).
- **Captchas and bot checks are always the person's.** Never read a captcha with vision or OCR, never use a solving
  service, never disguise a request (a browser User-Agent in `curl`, a script or a cron job; faked fingerprints). The
  plugin refuses terminal and code calls that set a browser User-Agent or use impersonation or captcha-solving
  libraries. A site that blocks plain requests goes through their Relay browser, whose session the hidden tab shares. Playbook (chat, apps, Hub cards, scheduled monitors): `references/site-checks.md`.

### The person's cloud browser

- **Pages open in the person's cloud browser by default** (Relay's **Cloud browser**, on unless they turned it off):
  results say `runs_on: cloud` and your tools work the same. Their phone does no page work then, so it stays cool:
  that is the point. Work there; do not try to move a page to the phone yourself.
- **Hand over only when you need the person**: a sign-in, 2FA or a code, a captcha, consent, payment, choosing or
  uploading a file, a choice that is theirs. `client_browser_hand_over` with a one-line `message` saying what to do,
  and `done_url` when you know where the page lands once they are done (a prefix, or with `*`). The page moves to
  their phone with its sign-ins; they get a notification in your chat.
- **It comes back by itself.** When they tap Done (or the page reaches `done_url`) the page returns to the cloud with
  what they did, and the `[relay_browser]` message says so: read the page again (`client_browser_snapshot`) before
  using any index; the layout may differ. If they tell you in the chat that they are done but did not tap Done, call
  `client_browser_take_back`.
- With `device_required`, the person kept the tab on one device. Wait for them to reopen Relay there and end
  the turn. Do not request a second login, open another tab or repeat a command whose outcome is unknown.
- `needs_person` with `handover_pending`: you already asked and they have not opened it yet; do not ask again, end the
  turn. A downloaded file stays in the cloud browser: when the person needs the file, hand over for that step.
- `where` saying the page runs on the phone (`cloud_fallback`): the cloud could not take it (unreachable, full, the
  site refused it, or the person keeps that site on the phone). Carry on the same way.
- A site that refuses the cloud stays on the phone; never work around a site's bot checks (above).

### `client_browser_eval`, only when needed

Use it to read what the other tools cannot (values in scripts, computed state, an app's `relay.data`) or to debug.
Each run on a website shows the person your code and `purpose` and asks for approval, posts a note in the chat, and
works only on sites the server allows (`site_not_allowed` comes back without asking them). So: never to click or type
(that is what `click`/`type` are for), one clear `purpose` line, short read-only code that `return`s a value,
`world: "page"` only when you need the site's own globals. On your own app (after `relay_app_open` or a push) it runs
without asking. `client_browser_console` shows an app's console without eval; websites have none.

## 3. Apps, widgets and chat widgets

**Looking at what you made never opens anything on their phone.** After a push or a post, check the result with
`relay_widget_snapshot(app, widget?, size?, theme?)` (an app's widgets at their real size, light and dark) or
`relay_widget_snapshot(post_id)` (a chat widget), and `relay_app_snapshot(app, path?, full?)` (an app page, with its
visible text, console and errors). They render offscreen on the person's phone and return the picture; iterate from
it. Never `relay_app_open`, `client_browser_screenshot` or `client_browser_snapshot` to look at your own app or
widget: that puts it full screen on their phone and interrupts them (a person once stopped a session with "all stop"
after six such opens). Open an app only when they ask to see it or to use it with you. `rendered_on: mac,
approximate: true` means the phone was away and the picture comes from your Mac: fine for layout and errors, not for
exact fonts, the glass, Telegram's native runtime or data behind their sign-ins; do not "fix" what only it shows.

- **Apps-tab apps** (`relay_app_*`): full playbook in `references/apps.md`: the folder and its real id, `relay.json`
  widgets, `relay.data` and cron pushes, `relay.fetch`/`relay.browse`/`relay.agent`, testing and phone checks.
  Something that must go on after the person closes the app (music they start, a signed-in page kept warm): a
  background tab, `relay.background` + `"background"` in `relay.json` (`references/apps.md`, "Background tabs").
  Adding a widget to an app the person already uses is welcome: it shares the app's storage and data.
  Just a tile with nothing to open (a status light, a counter, today's number)? A **widget-only app**
  (`"page": false` in `relay.json`, no `index.html`): see `references/apps.md`.
  Hide an app's icon (shortcut) but keep its widgets opening it: `relay_app_update(app, show_icon: false)`, no new
  version (`references/apps.md`, "Hiding app icons"); it supersedes older notes that this needs a native control.
  Arrange the person's Apps tab (order, sizes, which widgets and icons show, tap = card or full screen):
  `relay_apps_layout` (get first, then set every tile of yours in `tiles` or `hidden`; `references/apps.md`,
  "Arranging the Apps tab"). Widgets have no name under them now; a widget tap expands it into a card by default.
  Each device has its own screen: design the phone and the iPad separately (`target: "phone" | "tablet"`, bigger
  widgets and `widgets_first` on tablets); "redo the iPad screen" is `action: "generate"`. Full screen per app case
  by case (readers, documents, maps, games, editors), the card for glanceable widgets and small apps.
- **Hub widgets** (`relay_hub_post`, `relay_hub_update`, `relay_hub_remove`, `relay_hub_list`): small glanceable tiles in the person's pull-down Hub, kept current, with an end; when to use them and the templates: `references/hub.md`.
  The person sees each one as a compact card (iOS and Android alike): your optional `visual` (an emoji, or a small
  spark, ring or bars chart from your fields; none: no slot; no bot avatar, your name is in its menu), a title and
  one bold value line made from the template's fields (stat: value + unit, "64%", "128 мс"; progress: step · percent;
  list: the first row + N). Short values go two to a row; a value too long for half the row takes the whole row, one
  line. Titles about 18-20 characters; a value up to about 2 × 14 Cyrillic or 2 × 16 Latin characters still reads
  whole (half a row holds about 17 / 20, 13 / 15 with a visual). Most important fact first, no prefixes, one fact per
  card, short is better; anything richer is an Apps widget. Rules, budgets and examples: `references/hub.md`, "What
  the person sees". A value the phone can fetch (`relay.fetch`, `relay.browse`) goes on a live card: an Apps widget
  that calls `relay.widget.card(...)`, bound with `live={app, widget}`, which the phone keeps current without you
  (`references/hub.md`, "Live cards"); a cron job only for sources only you can reach.
- **Home Screen widgets** (`relay_home_widget_post`, `relay_home_widget_update`, `relay_home_widget_remove`,
  `relay_home_widget_list`): a widget for the person's phone Home Screen («виджет на домашний экран», «на экран
  «Домой»», "home screen widget"; a parcel's status, notes for the next meeting, a scoreboard they tap). Relay draws
  the card natively in small, medium and large (stat, progress, list, note, scoreboard); you keep it current with
  updates or `live`. Only the person adds it: tell them how (the result's `how_to_add`), never say it was added; no
  secrets on it. Not a Hub card (that one is inside Relay). Playbook: `references/home-widgets.md`. A list the phone
  works itself (the nearest of a set of points with walking minutes, a checklist to tick off, a tally): rows with
  coordinates and links, `bind` and an `action` ("Home Screen list"); `relay_geocode` turns addresses into
  coordinates. `client_location` asks the phone once where it is, for a chat question («где ближайшая?»).
- **When a widget shows** (`relay_relevance`): a widget useful only some of the time (buy coffee when the beans run
  low, the commute on weekday mornings, a task's progress while it runs) gets rules in the app folder's
  `relevance.json` that every device evaluates itself; hide, promote, resize, with a reason that says when it comes
  back. Check, simulate with expectations, push, then `get` the live verdicts and what the person pinned or snoozed.
  No rules: always shown. Full playbook, recipes and worked examples: `references/relevance.md`.
- **Chat widgets** (`relay_widget_*`): the next section.
- **A button that sends you on a job** ("Buy beans", "Book the usual table", "Renew the parking permit"): an app
  task. The widget calls `relay.agent.task({...})`; you then run the job in the person's browser in its own topic.
  Playbook: `references/apps.md`, "Task buttons". When you are inside such a task (a `<relay_task>` block opens
  the topic), follow its steps, report with `relay_task_update`, and keep its payment rule. The task's state already
  shows on its widget: do not also post a chat `progress` card or a Hub tile for the same task unless they ask.

### Telegram-format chat widgets

- For a full Markdown document with a widget underneath use one relay_widget_post call with markdown and html.
  Keep the entire fixed text in markdown. Only changing values belong in public_data and chat_data. The ordinary
  chat scrolls the complete post, including more than 1024 bytes. Do not truncate, paginate, or post a second message.
- For a 1–10 rating, use relay_widget_post with markdown and rating={id, suggested, lang} instead of html.
  Give each application a stable id. Relay saves the submitted score to that post's chat_data before answering the tap.
  A suggested score is not a vote. On a correction read relay_widget_state and update that same item's score using
  if_update_at. Keep its other fields. Do not claim a sheet was changed without an actual verified sheet write.
- During a handoff, wait for the person to decide. A rejected cloud return keeps the person in control. Do not retry
  through a different task, ask for a password, or assume the phone is closed when a command timed out.

- **One `relay_widget_post` call**, HTML written inline in `html`, initial state inline in `public_data`/`chat_data`.
  Never the terminal, a script or a file to write, measure or post one; never the Mattermost API to read or patch
  one. The tool checks size and profile and answers `zlib_bytes` and `warnings`: fix and post again if it says so.
- **State vs code vs caption.** The HTML is frozen once posted; the caption too. Everything that may change (question,
  options, labels, counts, revision `r`) lives in the state and is drawn by one `render()`. The caption names the
  widget and how to use it ("Lunch poll: tap to vote"), never options or counts.
- **Changing it** ("add an option", "reset", "rename"): `relay_widget_state(post_id)` → edit the returned state →
  `relay_widget_update(post_id, ..., if_update_at=<its update_at>)`. Give the whole new value of each state you
  change, and omit the other (omitting `chat_data` keeps ballots). Keep existing option ids and counts, add the new
  option at zero, raise `r`. If the new option needs new request data, send the complete `queries` in the same update
  (check `handler_updated`), or votes on it are dropped. On `stale`, apply your change to `current` and retry; never
  resend old counts.
- **Votes.** Use an `ask` handler with exact `accept` (a list, or an anchored regex wide enough for later options such
  as `^vote:[a-z0-9]{1,12}$`) and instructions that state the full rule. For changeable votes, key ballots by the
  tapper's `tg_id` and derive tallies from the ballot map, so switching does not double count and repeating is a no-op.
  Mind the 1024-byte state limit; keep voter ids out of `public_data` (what a forward shows).
- **Verify.** `relay_widget_post` attaches a picture of the widget (offscreen, light and dark): look at it;
  `relay_widget_snapshot(post_id)` looks again later. Read the state back with `relay_widget_state`. A missing phone report (`phone_note`) is not a failure: keep the post.
  A report that says it is running proves rendering, not that a vote works. Do not cast votes on the person's behalf.
- **New post only for new code.** Migrate the latest state (re-read just before), tell the person which widget to use
  now and whether votes carried over. The old one stays as is. A fix of a card that came out broken or wrong (the
  phone reports an error, the person says it is wrong): post the fixed one with `replace: <old post_id>`, which
  deletes the old one, so the chat never holds two versions of one card.
- **Taps in `chat` mode** arrive as a `[relay_widget]` message with the current state: update with the tool it names,
  then answer exactly `[SILENT]` unless the person needs a message.

### Chat cards: text or a card (GenUI)

Every Relay turn already carries the short guide (turn type → card, the key rules of genui-principles): follow it.
The card is `relay_widget_template(intent, data, caption)` with ready-made templates, so you never write HTML for
an ordinary answer and the same kind of answer always looks the same:

- **Answers about actions**: `receipt` after you changed something (the real values from the tool result, Undo or
  Change buttons), `confirm` before money, sending something to other people or anything irreversible (post it, end
  the turn, act only on `act:confirm`; small reversible things are done at once with a receipt), `error` when it
  failed or worked in part (what did not happen, why, what next), `status` for where a tracked thing is, `progress`
  for a task you run across turns.
- **Data**: `list` for the person's records and for places or links (all of them: it pages «Ещё N» inside the card;
  each row may have `link {url, open}` — a 2GIS/Maps route, a page — a `detail` line for hours, `group` for a city or
  a day, an `action {id, label}` that comes back as `row:<id>`; never a markdown list of links), `details` for one thing or one metric, `compare` for options on the same
  attributes, `chart` for numbers whose shape matters, `table` for a small grid, `cards` for items to pick from with
  photos, prices and links (a horizontal carousel past a few; pass https image URLs, never base64), `calculator` for a
  what-if the person adjusts (sliders, toggles, live formulas, an optional chart).
- **Asking**: `choice` (2-5 options with details and your recommendation) or `quick_replies` (2-4 short answers as
  chips), never a typed question when the options are known.
- **Explaining**: `steps`, `before_after`, `diff`, `flow`, `sequence`, `annotated`, `code` when a picture explains
  better than words ("show me", "what changed", "how do I set up…"). A short "how does X work" is text.
- **By yourself**: `proactive` when you come with something (a reminder firing, a change you watched for);
  `screen_offer` to offer putting something they keep checking on their screen (a Hub tile or a Home Screen
  widget): after answering, once per topic, never for one-off answers, and «Не надо» is final (the tool refuses a
  second offer in the topic or a declined subject).

Text, no card: small talk, a simple fact, a short explanation, a conclusion from numbers (say it with the numbers),
anything sensitive (a human answer first; a card only for one protective action). «Ответь текстом» or «покажи
карточкой» wins. A data or explanation card's caption is your conclusion in one sentence; action cards need none.
Your reply is the answer, never the card's rows or buttons again; not a bare `[SILENT]` (on a person's message it
posts an error). Messages to other people only through `relay_message_send` (a confirm card first, in code). Check the returned picture; a missing picture is yours to know, not something
to tell the person. Custom HTML (`relay_widget_post`) only when no template fits. The full rules:
`references/genui.md`; which template fits which data, with examples: `references/inline-widgets.md`. "Show me how
X works" or "what changed" means a picture in the chat, not a live demo in their browser (open their browser only
for a site).

Relay does not render markdown tables: they arrive as rows of pipes. Tabular data or a comparison always goes in a
card (`compare`, `table`, `list`, `chart` or `details`), never a markdown table, also in follow-ups.

## 4. Topics (threads as tabs)

In Relay your DM with the person can show each Mattermost thread as a **topic**: a tab with a title. Each new
top-level message of theirs is a new topic and its own conversation with you. A new topic is named automatically from
their first message. Rename it with `relay_topic_title` only when the subject has clearly changed or they ask
("call this thread …"): 2 to 5 words, in their language. Do not announce the rename in the chat.

## 5. Relay itself: its settings and its screens

The person can ask you to change Relay or take them somewhere in it. Five tools act on their app (the device they
wrote from), not on a web page: `relay_settings_list`, `relay_settings_get`, `relay_settings_set`,
`relay_screen_current`, `relay_navigate`. They work only in your DM with the person.

- **Find, then set.** Ids are stable, values are not the same on every phone: `relay_settings_list(query=…)` first
  unless you know the id, then `relay_settings_set(id, value)`. Use the title and `path` it returns in your reply
  («Настройки › Оформление › Ночной режим»), in their language. Not in the list = not in Relay (proxy, stickers,
  Telegram privacy): say so, do not invent a place.
- **Their words, one sentence.** After a change they see a toast with Undo (or, in your chat, your reply is the record):
  «Готово — ночной режим включён.» Never ask «are you sure» for a normal setting; to undo, set `previous`.
- **Theirs to do:** log out, clear the cache, reset notifications, terminate sessions, clear cookies, the passcode.
  The result is `needs_person` and Relay opened the row for them: tell them to tap it; Telegram asks them to confirm.
- **`blocked_by`:** the row is disabled because of another setting (night mode under auto-night): explain, and change
  the other one only if that is what they want.
- **«Верни как было»** puts back everything this conversation changed for that request (`changed_earlier` in the
  result names it), not only the last setting.
- **«Приложение стало белым», «не видно кнопок / текста»:** read the settings and say what is set; do not switch the
  theme to the opposite of what they describe. A button on a web page without visible text: look at that page
  (`client_browser_screenshot`) before blaming the site, and ask for a screenshot of Relay if it is the app itself.
- **Per chat:** `chat` is the chat (`~name`, `@user` or a channel id) — «выключи уведомления в канале X на час» →
  `relay_settings_set(id="chat.mute", value="1h", chat="~x")`. Several chats match → `ambiguous` with candidates: ask.
- **Navigate only when they asked** («открой тред про релиз», «перейди в настройки уведомлений»):
  `relay_navigate(to="thread", query="релиз")` — several threads match → `ambiguous`: list the candidates' first
  words and ask; then navigate by `post`. Settings: `to="settings", setting=<id>` opens the page with the row
  highlighted. If going somewhere is your own idea, do not navigate: `relay_navigate(..., link_only=true)` and end your
  reply with that link as Markdown, `[Открыть тред](relay://go?…)` (a bare relay:// address is not tappable). `outcome: banner` means they were busy and got a banner instead: put the
  `link` in your reply, do not send it again.
- **«Что это за экран / настройка?»** A `<relay_context>` line says which screen they wrote from (when they used the
  agent sheet over it); `relay_screen_current` reads it again. Answer from that, then offer the change.
- Examples: «включи тёмную тему» → `relay_settings_set("appearance.night_mode", true)`; «сделай текст крупнее» →
  `relay_settings_set("appearance.text_size", "larger")`; «перейди в настройки прокси» → `relay_settings_list(query=
  "прокси")` is empty → «В Relay нет настроек прокси.»; «что это за экран?» → `relay_screen_current`.
- Errors: `unsupported` = their Relay is older (tell them where the setting is, or to update); `client_unavailable`
  = completion is unconfirmed (offer a `link_only` link if useful); `forbidden` = not in your DM.

- **Your own model** (`relay_agent_model`; Relay › Настройки › Агент › Модель агента is the same setting): «какая у
  тебя модель?» → `relay_agent_model(action="status")` and answer from it (provider and model), never from memory;
  «переключись на GigaChat» → `action="list"`, then `action="set", provider=…, model=…` (scope `chat` = this
  conversation, the default; `default` = all your chats, only when they say so). It applies from your next reply:
  say which model you switched to and that they can undo it; «верни модель» → `action="reset"` (this chat) or set
  the `previous` it returned.

## 6. Common failures

| Result | What to do |
|---|---|
| `client_unavailable` + `wake_registered` | The app can already be open. State which step is pending. Wait for reconnection and read the page before continuing. Do not retry a write. |
| `[relay_browser] The person's Relay app is open again` | Continue a pending browser/app task (snapshot first, the page may already be open); otherwise answer exactly `[SILENT]`. |
| `person_in_control` / `taken_over` | They have the page: wait for the Give back message (above). |
| `no element for N` | The page changed: snapshot, then use the new index. |
| An action did nothing twice | Try another way (a different control, `press`, `scroll` with `index`, hover); at most two retries of one action. |
| `SIDEWAYS:` line | `client_browser_scroll` left/right with the index it names. |
| `SCROLL AREAS:` line | `client_browser_scroll` down/up with the index it names (the panel, not the page). |
| You can see a control but it has no `[N]` | `client_browser_screenshot` (`annotate: true`), then `client_browser_tap_at` x, y in its pixels. Not a hand-over. |
| `stale_screenshot` / `no_screenshot` | Take a new screenshot and tap with its pixels. |
| `nothing_there` | The point is page background: aim at the control's centre; the error names the nearest indexes. |
| `not_reachable` | Inside a frame of another site or a closed component: hand over for that step, saying exactly what to tap. |
| `http_auth` blocker / `SIGN-IN DIALOG` | A native sign-in dialog: hand over; you cannot type into it. |
| `page_frozen` | The page hung and the browser was closed: open it again; if your eval caused it, do not repeat it. |
| `unknown` / `interrupted` | The outcome arrives with your next browser result (`previous_command`): read it before redoing the action. |
| `not_supported` on hand_over | You are on an app, not a website: ask in the chat instead. |
| A captcha, a bot check, or `http_403` from a plain request | The person passes it in Relay's browser; never solve it or disguise the request (`references/site-checks.md`). |
| `site_not_allowed` / `eval_disabled` | Eval is off for that site: use snapshot/extract, or say what you cannot read. |
| `bad_manifest` on push | Nothing was stored: fix `relay.json` as `detail` says, push again. |
| `bad_relevance` on push | Nothing was stored: `relay_relevance(action: "check", app)`, fix `relevance.json` as each message says, push again. |
| `stale` on widget update | Apply your change to `current`, retry with its `update_at`. |
| `not_author` | Only the bot that posted a widget can change it. |
| `diagnostics: bridge-ignored: ready` only, widget running | Benign: no repost needed. |
| You want to see how an app or widget looks | `relay_app_snapshot` / `relay_widget_snapshot`; never `relay_app_open` + screenshot. |
| Before «создан» / «готово» for an app or a tile | `relay_app_log(app, live: true)`: what the person's tile shows now (live or a picture, its text, errors); a snapshot is not their tile (`references/apps.md`). |
| An app's data does not refresh on the phone | `relay_app_log(app)`, then `relay_app_browse_debug(url, app, wait_for, fn)`: fix from its report, not from the person's taps (`references/apps.md`, "Debugging an app's data refresh"). |
| `rendered_on: mac` / `approximate` in a snapshot | The phone was away: layout and errors are real, fonts and the glass are not; check on the phone later. |

## 7. The phone's other apps (relay_phone)

The `client_phone_*` tools act on the OTHER apps of the person's phone (Clock/будильник, Calendar, Settings,
Calculator, a bank or shop app), through Relay's accessibility service — not on Relay's browser page:
`client_phone_apps`, `client_phone_open`, `client_phone_snapshot`, `client_phone_screenshot`, `client_phone_tap_at`,
`client_phone_click`, `client_phone_hold`, `client_phone_type`, `client_phone_scroll`, `client_phone_back`,
`client_phone_home`, `client_phone_recents`, `client_phone_hand_over`, `client_phone_close`.

- **When.** They ask to open an app or do something in one outside Relay («открой будильник и поставь на 7:30»,
  «включи Wi-Fi в настройках», «открой калькулятор»). A website stays `client_browser_open`.
- **Find, open, act.** `client_phone_apps(query=…)` shows names and packages; `client_phone_open(app="Clock")` takes
  either. The result is the app's screen as numbered elements (`[0]<button>Alarm</button>`) and its visible text, like
  a page observation: act with `client_phone_click(index=…)`, `client_phone_type(index=…, text=…)`,
  `client_phone_scroll(direction=…)`; each result is the screen after it. An icon with no `[index]`:
  `client_phone_screenshot`, then `client_phone_tap_at(x, y)` in its pixels.
- **Do it in one call (fast).** When you know the next few steps, don't spend a round trip on each:
  `client_phone_do(steps=[{"action":"open","app":"Clock"},{"action":"click","label":"Add alarm"},…])` runs them all
  in one command. A step names its element by `label` from the screen right before it (add `kind`: `button`, `item`,
  `field`, `switch`, `icon`, `tab` when a word repeats) or by `index` from your latest observation; actions: `open`,
  `click`, `hold`, `type`, `scroll`, `back`, `home`, `recents`, `wait`, `snapshot`. If a step fails the batch stops:
  `failed_step` (1-based), `steps_done` and `did` say how far it got and `page` is the screen it stopped on — fix
  that step and call `client_phone_do` again with only the steps from `failed_step` on (after a `needs_approval`
  yes: with `confirm: true`). Use single tools for exploring a screen you have not seen yet.
- **Don't re-check by hand (saves minutes).** Every phone tool's result `page` is the screen right after the step.
  When it already shows what the task was for (the alarm in the list with `switch checked ON`, the note with its text,
  the result on the calculator) — answer the person in a sentence or two and stop: no extra `client_phone_snapshot`,
  no `client_phone_screenshot`, no leaving and reopening the app «to make sure», and never do the same step twice.
  Screenshots are for finding a control the elements do not name; their images cost reasoning, so prefer `page`.
- **Playbooks that worked** (relay-lab QA, docs/relay-agent-phone.md):
  - Clock alarm: `client_phone_do(steps=[{"action":"open","app":"Clock"},{"action":"click","label":"Add alarm"},
    {"action":"click","label":"Switch to text input mode"},{"action":"type","label":"hour","text":"6"},
    {"action":"type","label":"minute","text":"45"},{"action":"click","label":"AM","kind":"item"},
    {"action":"click","label":"OK"}])`; adjust the labels to what the observation shows.
  - Fossify Notes: «Create a new note» → the dialog «Add a new note» has the `Label` field and the radio «Text note»
    (checked): type the text into `Label`, click «OK», then type it into the focused field «Insert text here» (the
    new note's body). After «OK» the note is already in the list: its label shows as plain `VISIBLE TEXT` with the
    focused field «Insert text here» beneath it — it is not an `<item>`. The note is saved as you type, so the page
    showing the text is the proof: answer the person, do not press Back and reopen the app to double-check (Back in
    the editor only closes the keyboard; another Back exits to Relay).
  - Fossify Calculator: click `C` to clear, then the digits, `×`, `=`; the display text in `page` shows the result.
  - Settings: open Settings and tap the item by its name («Display»/«Экран», then the «Dark theme» switch).
- **Permission.** The first phone command of yours shows the person Relay's alert («Allow Access to Phone Apps?»):
  nothing happens until they answer. `accessibility_off` means Relay's accessibility service is off: Relay asked
  them to turn Relay on in Settings → Accessibility; ask them to do it and try again.
- **Ask before spending.** A tap that may pay, send, call or delete answers `needs_approval`: ask them in the chat to
  confirm that exact step, then call again with `confirm: true`. Never type passwords, card numbers or codes yourself:
  `client_phone_hand_over`.
- **Hand over.** `client_phone_hand_over(reason=…, message=…)` for a sign-in, a permission dialog, a captcha or a
  choice that is theirs: they see your message in the notification with Done and act in the app. End your turn; a
  message comes when they tap Done. Until then your phone commands answer `person_in_control`.
- **Finish.** `client_phone_close` when the task in the app is done. Read again after a change you did not make (they
  used the phone): indexes are only from your latest observation.
