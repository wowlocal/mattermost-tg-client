# Consent alert: the bot's «use your browser?» question is Telegram's own alert (spec, 2026-12-15)

Tier: **T1** (an existing feature, the agent's permission question, in a new component). Area: `browser`
(tools/relay_qa/areas.json). Branch: `relay/consent-alert` (iOS, from `relay/agent-browser` 6ebd138a44 = rc-1 app),
`relay-consent-alert` (Android, from `relay-agent-browser` e2793b6e3). Lead: Opus. Plan reviewer: none (T1).
Bug: **BROW-050** (major, parity), pending the owner on rc-1; decided here.

## The ask

Owner, 2026-12-15, on BROW-050 (the permission card «Agent Browser хочет пользоваться вашим браузером» is a custom card
with UIKit buttons): **"make telegram alert"**.

The question a bot asks before it may use the person's browser (on the device, or the cloud browser that continues it)
is today a card that drops from the top (`AgentPromptCard` kind `consent`, offscreen) or a bottom sheet
(`RelayAgentConsentSheet`, offscreen off), with iOS system buttons, no Telegram dim or spring, and on iPad it sits over
the browser's address bar. It becomes Telegram's centred alert, the one Telegram itself uses when a bot or mini app
asks for a permission (WebApp «Allow Sending Messages?», «Share Phone Number?»). Behaviour and wire results stay.

## Design source

No mockup: follows Telegram's alert (`textAlertController` → `AlertScreen`). Reference captures:
`~/relay-builds/qa/evidence/45a8f9d8ca6a5b99be02c26f1c60a0cab841f179/ux-shots/ipad-telegram-textalert-stop.png` (the
same component as Relay's «Остановить …?» alert) and Telegram's own write-access alert.

## Telegram reference

| Surface | Telegram screen it mirrors | Component used | Must match |
|---|---|---|---|
| The permission question (iOS) | WebApp «Allow Sending Messages?» (`WebAppController.requestWriteAccess`) | `AlertScreen`, the component `textAlertController(context:)` returns, with its `AlertTitleComponent` + `AlertTextComponent` | centred, Telegram's dim and spring, theme colours, the default action bold in the accent colour, buttons stacked when three; a tap outside (or Esc) is «Отмена» as in Telegram's write-access alert |
| The permission question (Android) | Telegram-Android's bot permission dialogs | `org.telegram.ui.ActionBar.AlertDialog.Builder` | title, message, positive «Разрешить», neutral «Разрешить всегда», negative «Отмена»; back / outside tap = «Отмена» |
| The strip while it is up | Telegram's call bar | unchanged (`relay-agent-status-bar`) | «Нужны вы» while a question waits |

Why the `AlertScreen` initializer with a content signal and not the `textAlertController(...)` wrapper itself: the
wrapper takes a fixed text, and the question's text must follow its waiters (a second command of the same bot that
names another site joins the same question, and the person must see every site before allowing). The wrapper builds
exactly this `AlertScreen` with these two components; nothing else differs.

## The alert

**Title.** RU «Разрешить доступ к браузеру?» · EN "Allow Browser Access?" (Telegram's title form: «Разрешить отправку
сообщений?» / "Allow Sending Messages?").

**Text** — who asks (the bot's name, bold), what for (the sites, else what it will do), where (this iPhone / iPad),
the password promise, how to watch, and the cloud when it applies:

- one or more sites: RU «**Agent Browser** хочет открыть dns-shop.ru в браузере Relay на этом iPhone: читать
  страницы, нажимать и вводить текст.» · EN "**Agent Browser** wants to open dns-shop.ru in Relay's browser on this
  iPhone: read pages, tap and type." Several: «a, b и c» / "a, b and c".
- no site (a command other than open/navigate): RU «**Agent Browser** хочет пользоваться браузером Relay на этом
  iPhone: открывать и читать страницы, нажимать и вводить текст.» · EN "**Agent Browser** wants to use Relay's browser
  on this iPhone: open and read pages, tap and type."
- then always: RU «То, что вы вводите в поля паролей, он не видит. Коснитесь полоски вверху экрана, чтобы смотреть
  или взять управление.» · EN "It doesn't see what you type in password fields. Tap the bar at the top of the screen
  to watch or take over." (BROW-056: the whole text shows, the alert grows; BROW-060: the bar, not the island.)
- the cloud browser is on for the person (`cloud.isOn`) and none of the sites is kept on the phone: RU «Если вы выйдете
  из Relay, он сможет продолжить в облачном браузере.» · EN "If you leave Relay, it can go on in the cloud browser."
- iPad: «на этом iPad» / "on this iPad". Android: «на этом телефоне» / "on this phone" (tablet: «на этом планшете» /
  "on this tablet").

**Buttons** (stacked, Telegram's vertical alert):

| Button | RU / EN | Type | Answer (wire result unchanged) |
|---|---|---|---|
| 1 | «Разрешить» / "Allow" | default (bold) | `allow`: the bot may use the browser while one of its pages lives |
| 2 | «Разрешить всегда» / "Always Allow" | generic | `always`: as Allow, and saved on the device for the account until Stop and forget / «Спрашивать в следующий раз» |
| 3 | «Отмена» / "Cancel" | generic | `deny`: the command answers `denied` («the person did not allow … to use their browser») |

The old card's touch-and-hold menu on «Разрешить» (with «Всегда разрешать <бот>») and its hint are gone: the choice is
a button now.

Language: the conversation's that asked (the first waiter's task, `consentStrings`), as before.

## Acceptance flows

Standard invariants apply (create adds exactly one; close removes exactly that one; cancel/back changes nothing; the
state survives a relaunch unless said). The bot's side is played by the dev bot through the plugin (`q.seed
("agent_command", …)`, SEED: it is the bot's turn in the story, never the person's); what the person does is real
input (taps on the alert's text, home, relaunch).

**CONSENT-F1.** (BROW-050) A bot the person has not allowed sends `open http://127.0.0.1:8895/long.html` → sees
Telegram's centred alert over a dim: «Разрешить доступ к браузеру?», the text naming the bot, «127.0.0.1», «на этом
iPhone», the password sentence and the bar, and three stacked buttons «Разрешить» (bold), «Разрешить всегда»,
«Отмена» → still true: no card at the top (`relay-agent-card-consent` absent, no `relay-agent-card-allow` /
`-deny`); the whole text is on screen (no «…»); the bot's command is still pending (no result yet).

**CONSENT-F2.** On the alert, person taps «Разрешить» → the alert leaves; the bot's page opens offscreen and the strip
reads «Агент работает · …» → still true: the bot's command answers ok; exactly one task; the bot is allowed this
session but not saved (`alwaysAllowedBots` unchanged); its next command while the page lives is not asked again.

**CONSENT-F3.** Person taps «Разрешить всегда» → as F2, and the bot is saved → still true: after the bot closes its
page and opens again (and after a relaunch) no alert comes.

**CONSENT-F4.** Person taps «Отмена» → the alert leaves → still true: the command answers `denied`; no page, no task
(the strip shows nothing new), the bot is not allowed. **F4b.** A tap on the dim outside the alert is «Отмена» (as in
Telegram's own permission alert): same result.

**CONSENT-F5.** While the alert is up: (a) the same bot sends another `open` of another site → the same alert stays,
its text now names both sites; one answer answers both commands. (b) Another bot asks → its alert waits; when the
first is answered, the second comes up → still true: one alert on screen at a time; every question gets exactly one
answer; the strip stays «Нужны вы» until the last one is answered.

**CONSENT-F6.** The alert is up; person goes Home, comes back within the command's deadline (taps Relay's icon) → the
same alert is still there → still true: answering it works (F2/F4 results); nothing was answered while away.

**CONSENT-F7.** Nobody answers until the command's deadline (the bot's `timeout_ms`) → the alert leaves by itself →
still true: the bot gets `denied` (or `timeout` when the bot stopped waiting first); no page; no alert comes back.
The bot cancelling its command while the alert is up also takes it away.

**CONSENT-F8.** RU and EN: the alert's title, text and buttons are in the conversation's language, never mixed.

**CONSENT-F9.** The strip: while an alert is up or queued, the strip says «Нужны вы» (needsYou); when the last is
answered it goes (or shows the task working after Allow).

**CONSENT-F10.** iPad (split or full): the alert is centred over the window, never over the address bar or the
sidebar; the text is whole.

Edge cases covered by the flows above or by the unit tests: Stop all / account switch while up (the alert leaves, the
bot gets `denied`); offscreen off (the same alert, not a sheet); a waiter's cancel leaves the others; light/dark (the
theme follows); AX-XL (Telegram's alert keeps its fixed font sizes, as Telegram's own alerts do: UX review 510b16c8d8);
one question per bot.

Accessibility: Telegram's `AlertScreen` exposes neither its text nor its buttons to VoiceOver (its own «Остановить …?»
alert in this build has the same gap). That is parity with Telegram, but a step back from the rc-1 card's labelled
buttons; a fix belongs in the shared alert component (for the owner).

## Things this could break

- The code question (eval) cards and sheet: they keep `AgentPromptCard` / `RelayAgentEvalSheet`; the queue of cards
  in `AgentPresenceOverlay` now holds only them.
- The strip / island «Нужны вы» and the chip's pending-question state (`hasPutAwayCards` no longer counts consent).
- The cloud hand-off fence (`questionUp`: a question of the task is up blocks the hand-off; unchanged).
- The debug remote's `agent-browser do=allow|allow-always|deny` (answers the alert, which leaves).
- Scenarios `browser/agent-consent-fits`, `browser/agent-consent-mentions-strip` (BROW-056/060): they looked for the
  card's identifiers; now they read the alert.
- Relay Lab (`LabAgentHost`) presents the question its own way (UIKit alert, the Lab only).

## Testability

- Telegram's `AlertScreen` has no accessibility identifiers; the runner finds and taps the alert by its text (OCR) and
  checks that the card's identifiers are absent. The debug state's `consentPrompt` holds the alert's title, text and
  buttons (`[Разрешить] [Разрешить всегда] [Отмена]`), `consentAlertShown` says whether it is on screen.
- Setup: `q.seed("agent_command", url=…, task=…)` sends the dev bot's command to the device's person (the plugin's
  `/v2/commands`, the bot's token on the mini) and returns at once; `q.seed("agent_result", id=…)` waits for its
  result; `q.seed("agent_cancel", id=…)` cancels it. `agent-browser do=forget` (Stop all and forget) resets the bot.
- The lane: `qa-consent` (iPhone 17 Pro, iOS 27) and `qa-consent-ipad` (iPad Pro 11", iOS 27) on Mojo, person
  `qa-consent` on mmdev. Both are the same person: a bot command goes to the device that claims it first, so Relay is
  closed on the one not under test.
- Telegram's alert is 300 pt wide: the Russian title wraps («Разрешить доступ к / браузеру?»), so scenarios match its
  first words; its title is left-aligned and its buttons centred.

### Not tapped, because

- The alert has no identified controls (Telegram's component). Its buttons are tapped by their text in the scenarios.

## Design

- `RelayAgentSession` (no Telegram imports): `AgentConsentAlert` (title, text, the three answers, `onAnswer`; the host
  sets `onTextChanged` and `onClose`). `AgentSessionPresenting.presentConsentAlert(_:) -> Bool` (false: nothing can be
  presented now → the question is answered no, as without a presentation before).
- `AgentBrowserSessionOffscreen`: `ConsentPrompt` keeps its waiters; one alert at a time, the oldest prompt first
  (`showNextConsent`); a new waiter updates the alert's text; answering, the last waiter leaving, Stop and the debug
  remote close it and the next one comes up. The card path, the sheet path and `RelayAgentConsentSheet` are deleted.
- `RelayAgentBrowserCoordinator`: builds `AlertScreen` with `AlertTitleComponent` + `AlertTextComponent(.plain(...))`
  from a `ValuePromise<String>` (live text), vertical actions, `dismissOnOutsideTap: true`, `dismissed(byOutsideTap)`
  → `deny`; presents on the main window's root like the «Остановить …?» alert.
- The island/strip model: `pendingQuestion` = a consent question waits, or an eval card was put away.
- Android: `ConsentCard` (and its sheet) replaced by `AlertDialog.Builder` (`org.telegram.ui.ActionBar`), with the same
  title, text, buttons and answers; the deadline / cancel / Stop dismiss it; a second bot's question waits for the
  dialog to close.

## Tests

- Unit: RelayAgentSession `TaskTests` (coalescing: one alert, its text follows its waiters; waiter cancel;
  askNextTime), `OffscreenStateTests` (an alert, not a card; Allow / Always Allow; two bots one after the other; Stop
  all; the deadline takes it away), `IslandTests` (the strip says «Нужны вы» while it waits), RelayBrowserKit
  `ConsentAlertTextTests` (RU/EN text, sites, device, cloud line, markdown markers in a name). Android: `relay-agent` unit tests.
- Scenarios (`tools/relay_qa/scenarios/browser/`): `agent-consent-telegram-alert` (BROW-050, F1, F4, F8, F10;
  regression; red on 45a8f9d8ca and on rc-1 a96234d8b1), `agent-consent-allow` (F2, F9), `agent-consent-always` (F3),
  `agent-consent-queue` (F5 a; F5 b, a second bot, is in the unit tests: mmdev has one dev bot),
  `agent-consent-background` (F6), `agent-consent-timeout` (F7); the BROW-056/060 scenarios (`agent-consent-fits`,
  `agent-consent-mentions-strip`) read the alert, with the dev bot's command instead of a real-model turn.

## Review and decisions

- Outside tap = «Отмена», as Telegram's own write-access alert (`dismissed(byOutsideTap)` → cancelled). A deny is the
  safe default and the bot can ask again.
- «Разрешить всегда» is a third button instead of the old touch-and-hold menu (Telegram's alerts have no menus).
- No local notification for the question while Relay is in the background (unchanged): the bot's own message in the
  chat says what it waits for; the alert is there when the person comes back within the deadline.
