# Hub, Apps drawer and their menus: what the person gets, as the QA script (spec, 2026-12-15)

Tier: **T1 change** (docs/relay-pipeline.md). Area(s): `hub` (tools/relay_qa/areas.json).
Branch: `relay/qa-hub`. Lead: Hub/Apps QA agent. Plan reviewer: none (T1).

The behaviour already shipped is specified in docs/relay-nav-activity-hub.md (the Hub), docs/relay-hub-live.md (live
cards), docs/relay-apps-drawer.md (the drawer) and infra/relay-browser/relevance/SPEC.md §4 (composition). This spec
is the acceptance script for the QA round of 2026-12-14/15 (bug log `~/relay-builds/qa/hub-apps-bugs.md`, registry
HUB-001…HUB-018) and the flows its scenarios run.

## The ask

Owner (verbatim): «протестируй сам максимально, максимум юзкейсов, интеграция. Исправь все недочёты и явные баги».
Coordinator: the app must feel exactly like Telegram (`~/relay-builds/qa/TELEGRAM-PARITY.md`); a card the bot has
just created or updated is always shown until the person has seen it once.

## Design source

No new mockups: every surface follows the Telegram screen named below, the band's layout follows
docs/relay-nav-activity-hub.md («option B», 2026-12-07).

## Telegram reference

| Surface | Telegram screen it mirrors | Component used | Must match |
|---|---|---|---|
| Card long-press (band, panel, Apps tiles) | Chat list long-press | `ContextController` with the lifted item (`.extracted`) | not `UIMenu`; Telegram's rows, separators, pushed submenus with Back, destructive red |
| Footer: N more / Hidden for Now / Unmute | Chat list long-press menu | `ContextController` from the footer (`.reference`) | each hidden card with its own picture and when it comes back |
| Unmute choice (no menu host) | «Delete chat?» action sheet | `ActionSheetController` | Cancel last |
| App screen «…» | Telegram's «more» buttons | `ContextController` (`.reference`) | not a UIKit button menu |
| Apps tab bar | Calls / Settings root tabs | glass navigation bar | content under the bar |
| Card touch | Chat list row | highlight under the finger | darkens on touch, not after |

## Acceptance flows

Standard invariants apply to every flow: create adds exactly one, remove removes exactly that one, cancel changes
nothing, the state survives a relaunch.

**HUB-F1.** Person scrolls the chat list down, taps the bot avatars beside «Chats» → sees the Hub band with the bot's
cards → still true: the hint stays where it was; the tap target is 44 pt.

**HUB-F2.** Person taps each card in the band → sees the bot's chat (the card's link) → goes back: still true: the band
shows every card it showed before.

**HUB-F2a.** Person taps a card whose link is a web page → sees it in Relay's in-app browser (not Safari, not an
app that claims the site) → goes back: still true: the band is as it was. A card with `link.open: external` leaves
Relay for the system browser; `app` opens the installed app, else the page in Relay's browser
(docs/relay-inline-widgets.md §9). The same holds for a link inside an app or an Apps-tab widget.

**HUB-F3.** Person long-presses a card → sees Telegram's context menu with the card lifted, its title and «from
<bot>» as the header → dismisses it: still true: the card is back in its place, nothing changed.

**HUB-F4.** The band is open; the bot posts a card → the card joins the band at once → still true: the cards already
shown keep their places.

**HUB-F5.** The band is full (6 units) of cards the person has seen; the bot posts one more → the person opens the band
and sees the new card → still true: once seen (about 1 s on screen), relevance places it again.

**HUB-F6.** The bot's cards are the only ones; the person long-presses one → Mute <bot> → sees the cards go and the
footer «1 bot muted» stay → taps the footer → Unmute <bot> → sees the cards again → still true: the server has the
bot unmuted.

**HUB-F7.** Person long-presses a card → Hide for Now → 1 Hour → sees the card go and «1 hidden for now» in the footer →
taps the footer → sees the card by its title and picture → End Snooze → sees the card again.

**HUB-F8.** Person logs out and logs in again (Relay's own screens) → the bot posts a card → the person opens the band
and sees it → still true: the band is the new session's.

**HUB-F9.** No connection; the person removes a card → it goes → the connection comes back → the card stays gone →
still true: the server no longer has it.

**DRAWER-F1.** Person taps the Apps button → sees the drawer: the header (adjustable: half/full), the search field
and every tile, each with a VoiceOver label in Telegram's language and an identifier → searches «Brow» → taps the
header → taps Browser → sees the browser's start page.

**DRAWER-F2.** Person opens the drawer full, scrolls to an interactive widget past the first four and taps its button
once → the widget answers the first tap.

Edge cases covered by these flows or by the exploratory round (bug log): 0/1/many cards (muted-only footer band, a
full band, «N more»), rotation, dark mode, iPad band and narrow column (HUB-014), offline and slow network
(`q.net`), app update over the old build, logout/login, the background tab capsule and island.

## Things this could break

The chat list's pull and archive reveal, the title (Connecting… spinner), the Apps tab and its tiles' menus, the
drawer's live widget pages, the Hub panel from the launcher, bot DMs opened from a card, Hermes' Hub tools (seeding).

## Testability

- Identifiers: `relay-hub-hint`, `relay-hub-card-<bot>.<slug>`, `relay-hub-inline-footer`, `relay-hub-inline`,
  `relay-apps-drawer-header`, `relay-apps-drawer-search`, `relay-apps-drawer-<item key>` (`browser`, `app:<id>`,
  `widget:<app>/<widget>`), `relay-apps-drawer-section-<n>`.
- Seeding (runner, not the debug remote): `q.seed(...)` plays the dev bot through the dev server on the mini
  (tools/relay_qa/seed.py: cards, updates, removes, apps, the person's mute); `q.net(...)` drives the device's own
  network conditioner (tools/relay_qa/netcond.py). Debug remote for setup only: `logout` (HUB-F8).
- The fixed card set (tools/relay_qa/scenarios/hub/_hub_common.py) is the only content any Hub scenario shows, and
  `hub/cards-open` taps every one of them.

### Not tapped, because

- `relay-hub-inline` — the band's container, not a control.
- `relay-apps-drawer-section-*` — section headers, not controls.
- `relay-apps-drawer-app*` and `relay-apps-drawer-widget*` (`relay-apps-drawer-app:<id>`,
  `relay-apps-drawer-widget:<app>/<widget>`) — the tiles of the account's apps, which other agents' test bots
  publish and change (Tap Counter, Mac Status…): tapping each would run their widgets' actions. One tile of each kind
  is tapped (`apps/drawer-accessible`: Browser; `apps/drawer-interactive-first-tap`: an interactive widget's button),
  and every tile's identifier and label are checked there.
- `relay-apps-drawer` — the drawer's container.

## Tests

- Unit: RelayAppsCore (tools: `~/relay-builds/qa/hub/unit.sh`, Mac Catalyst on Mojo): composition and its shared
  vectors (`compose-hub.json`, also run by Android's `RelevanceComposeTest`), the store (new cards, queued removes,
  muted-only availability), the band, live stamps, strings.
- Scenarios: `tools/relay_qa/scenarios/hub/` (HUB-F1…F9, DRAWER-F1, DRAWER-F2).

## Review and decisions

- Owner decision 2026-12-14: a card the bot just created or updated shows until seen (SPEC §4 «new cards»).
- Relay ships English-only: Relay's Hub/Apps words follow Telegram's language (English today), with Russian ready.
