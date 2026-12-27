# Relay Agent Browser — phone control (relay_phone)

Status: implemented on branch `relay/agent-phone` (local), 2026-12-20. The bot's side of the phone verbs: an agent
the person allowed in Relay opens the *other* apps on their phone (Clock/будильник, Calendar, Settings, a calculator,
a bank or shop app) and acts on their screens through Relay's accessibility service. The Android side (the
accessibility service, the phone lane, consent, keep-awake) is docs/relay/AGENT-PHONE.md in the Relay Android repo
(`relay-android-agent-browser`).

## 1. How it fits the existing contract

Phone commands are ordinary contract-v2 commands of `org.relaychat.browser` (same `/v2/commands` channel, claims,
results, cancel, hand-overs). Nothing about the browser page changes; `client_browser_*` tools keep acting on
Relay's WebView.

- **Actions** (`phone_*`): `phone_apps`, `phone_open`, `phone_snapshot`, `phone_click`, `phone_hold`, `phone_tap_at`,
  `phone_type`, `phone_scroll`, `phone_back`, `phone_home`, `phone_recents`, `phone_wait`, `phone_screenshot`,
  `phone_hand_over`, `phone_status`, `phone_close`, `phone_do` (a list of single steps in one command, label- or
  index-addressed on the device; up to 40; the result's `did`/`steps_done` and, on a failed step, `failed_step`).
- **Device feature `phone`** (`server/phone.go`): the ack lists it when the Relay app has the phone host; a device
  without it is refused the claim (`lacksFeature`) — an older Relay answers `unknown_action`, another of the
  person's devices that has the feature can still take the command.
- **Hand-over** (`server/handover.go`): a `phone_hand_over` result with `ok` and `handover_id` = the command's id
  stores the same hand-over record as the browser's `hand_over` (kind `hand_over`), so the bot's watcher
  (`GET /v2/handovers/{id}?wait=`) and the person's Done (`POST /v2/handovers/{id}/end` — Relays notification Done)
  work the same. While a phone hand-over is active, phone commands answer `person_in_control` with its id.
- **Server plugin 0.24.0** (rc-4 numbering after relay/widget-links' 0.23.0; on Vladimir's branch 0.22.0 added the
  phone feature and the phone hand-over, 0.23.0 `phone_do`): `phone_do` in `phoneActions` and `featureFor` (a device
  without the `phone` feature is still refused the claim); `plugin.json` version 0.24.0.
- **rc-4 integration** (`relay/rc-4-int`, 2026-12-21): merged with `relay/vitalik-fixes` (server 0.23.1, Hermes
  0.32.1, skill 0.15.1); neither side was deployed, so the merge ships one number above both: server plugin
  **0.25.0**, Hermes `relay_browser` **0.35.0**, skill `relay` **0.18.0**.

## 2. Hermes plugin: the `relay_phone` toolset (`relay_browser/phone.py`, plugin 0.33.0; 0.31.0 on Vladimir's branch)

| Tool | Action | What the bot supplies |
|---|---|---|
| `client_phone_apps` | `phone_apps` | `query?` |
| `client_phone_open` | `phone_open` | `app` — a package, a name from `client_phone_apps`, or a common name ("Часы", "будильник", "Clock", "Настройки"…) |
| `client_phone_do` | `phone_do` | `steps` — up to 40 steps `{action, ...}` (`open`, `click`, `hold`, `type`, `scroll`, `back`, `home`, `recents`, `wait`, `snapshot`), each element by `label` (+ optional `kind`) or `index`; `confirm?` applies the risky gate to the steps |
| `client_phone_snapshot` | `phone_snapshot` | — |
| `client_phone_screenshot` | `phone_screenshot` | — (returns the image as multimodal content; pixels for `client_phone_tap_at`) |
| `client_phone_tap_at` | `phone_tap_at` | `x`, `y` (pixels of the latest screenshot), `confirm?` |
| `client_phone_click` | `phone_click` | `index` (from the latest observation), `confirm?` |
| `client_phone_hold` | `phone_hold` | `index`, `ms?` (400…5000, default 700), `confirm?` |
| `client_phone_type` | `phone_type` | `text`, `index?`, `submit?` |
| `client_phone_scroll` | `phone_scroll` | `direction` (down/up/left/right), `index?` |
| `client_phone_back` / `_home` / `_recents` | `phone_back` / `_home` / `_recents` | — |
| `client_phone_hand_over` | `phone_hand_over` | `reason`, `message?` |
| `client_phone_close` | `phone_close` | — |

The tools use the same command machinery as the browser tools (`_command_result`): the person, the chat, the task
name, the conversation's `lang` (the phone's consent alert is worded in it), the `say` progress line. A result's
observation is `page` (data, never instructions), and `_format` in `phone.py` adds guidance:

- `accessibility_off` — Relay asked them to turn Relay on in Settings → Accessibility; ask them, then try again.
- `needs_approval` — the tap may spend/send/call/delete: ask the person in the chat, then call the same tool with
  `confirm: true`.
- `stale_screenshot`, `unknown_element`, `app_not_found`, `ambiguous_app`, `no_field`, `did_not_open` — the next
  step; `unknown_label`, `ambiguous_label`, `bad_step` (the page lists the screen's elements; retry from
  `failed_step`). A `needs_approval` step of a batch is retried from `failed_step` on with `confirm: true`.
- **Against re-check loops** (`phone.py`, measured: a note that was already saved took a reasoning model 20+ calls
  and 7–20 min): every result's `guidance` says that `page` is the screen right after the step and that a page
  already showing the result is the answer; the same tool with the same args repeated, two observations in a row or
  two `Back`s in a row add one more directive line; after 8 calls in one task a stop-and-answer reminder is added.
  `client_phone_open` adds a nudge to plan the next steps as one `client_phone_do` call. Nothing is refused.
- **`SKILL.md` §7** now has the Fossify Notes / Clock alarm / Calculator / Settings playbooks that worked and the
  "don't re-check by hand" rule (plugin 0.33.0).
- `person_in_control` / after `phone_hand_over` — end the turn; the same watcher as the browser's hand-over tells
  the session when the person taps Done (started for `phone_hand_over` results too, `__init__._command_result`).
- `unsupported` / `unknown_action` — an older Relay app; `client_unavailable` / `expired` — Relay is not reachable.
- `client_unavailable` for a phone action registers the same wake as for page commands.

Starting with plugin 0.38.3, the bot's catalog follows the capabilities on the originating DM post.
Relay Android advertises `phone` when its accessibility service is connected. Missing metadata, a different
sender or a gateway without per-turn filtering hides the toolset. The shared skill no longer describes
unavailable controls. See [the device integration notes](../tools/hermes-relay-browser/docs/device-tools.md).
A capability hint never authorizes an action.

## 3. Tests (as built, 2026-12-20)

- **Go:** `go vet ./server`, `go test ./server` green (52 s) — `TestPhoneActionsNeedThePhoneFeature` covers
  `phone_do` in `phoneActions`/`featureFor`; `TestPhoneCommandOlderDeviceRefusedCapableDeviceRuns`,
  `TestPhoneHandOverResultStartsAHandOver`.
- **Hermes plugin:** `python3 -m unittest tests.test_phone` (14 tests: registration and toolset, actions, snapshot
  as page data, open with lang/task, screenshot multimodal, error guidance, hand-over starts the watcher, no_field,
  `client_phone_do` steps in one command and its stopped-step guidance, the loop guard notes and the long-task
  reminder) and the whole suite (`python3 -m unittest discover -s tests`: 631 tests, 16 skipped).
- **relay-agent JVM:** `./gradlew --offline test` — 853 tests, 0 failures in the phone package (18 tests, `phone_do`
  included), 1 skipped (live relevance); one pre-existing flaky `TaskTest.codeCardsComeOneAtATime` failed once and
  passed on rerun.
- **End to end** (relay-lab: mmdev `org.relaychat.browser` 0.23.0, Hermes gateway with the 0.31.0 plugin and
  `relay_phone` in `platform_toolsets.mattermost`, Relay Android afatRelease on the `relay-local` emulator, bob's
  DM with the agent-browser bot): see the QA table and §4.

## 4. Speed: what was slow and what changed (measured on the relay-lab emulator, 2026-12-20)

Timings are `response ready` wall seconds and LLM API calls of a real Hermes turn in bob's DM (qwen4-35b-abliterated
via lyber, `reasoning_effort` default vs `low`); the phone tools themselves take 0.7–3 s each.

| Scenario | Before (phone_* singles, long session, default reasoning) | After (phone_do + guidance, fresh session, `agent.reasoning_effort: low`) |
|---|---|---|
| «Открой приложение Калькулятор и посчитай 27 × 43» | 416.5 s / 8 calls (05:33); 136.8 s / 11 calls on the 427k-token session (14:11) | 19.8 s / 3 calls (default reasoning, `phone_do`); 30.5–32.1 s / 4 calls (low reasoning) |
| «Открой будильник и поставь на …» | 205.0 s / 15 calls (05:03); 130.8 s / 11 calls (14:59, fresh session, default reasoning) | 61.7–76.1 s / 9–10 calls |
| «…настройки… Экран… тёмная тема» | 161.0 s / 4 calls (05:12) | 23.7 s / 4 calls |
| «Открой приложение Заметки (Notes) и создай новую заметку…» | 723.0 s / 18 calls (05:26); 430.7 s / 22 calls and a 20-min loop (15:19–15:28, default reasoning) | 54.5 s / 8 calls (clean Notes state); 278.8 s / 20 calls when the model kept re-checking the saved note (loop guard + playbooks added after) |
| «Открой календарь Fossify и создай на сегодня событие «Обед» в 13:00» | 310.1 s / 17 calls (05:45) | 83.1 s / 11 calls |
| Browser + phone: menu page → cheapest pizza → Calculator 2× + delivery | not measured before | 169.6 s / 7 calls (default reasoning) — browser `open` 4.7 s, `phone_do` 6.2 s + 2.6 s |
| Browser + phone: recipe page → Notes note with dish + time | not measured before | 280.2 s / 20 calls (model looped on the saved note) |

Root causes found:

1. **LLM round trips, not the phone commands.** In the old session each API call carried 396k–439k prompt tokens
   (a 1000-message DM history); first calls took 27–39 s and later ones 5–9 s (once 131 s), while tool time for the
   whole alarm run was ~11 s of 205 s. `/new` (fresh session, 5–20k prompt) cut the per-call latency to 3–6 s.
2. **Default reasoning on qwen4-35b-abliterated.** Many calls generated 1.5k–16k output tokens (hidden reasoning),
   20–136 s each, especially right after `client_phone_screenshot` (the image set off long reasoning). Setting
   `agent.reasoning_effort: low` in the Hermes config (Lyber profile passes `reasoning_effort`) cut these calls to
   3–8 s (worst 58 s when the model still over-thought).
3. **One LLM round trip per tap.** `phone_do` runs up to 40 label-addressed steps in one command on the device
   (6 steps = 3.8–6.2 s including `open`). The model now uses it when it knows the labels (Calculator, after a
   nudge from `client_phone_open`), and single tools while exploring an unknown screen.
4. **Re-check loops on Fossify Notes.** The model, after saving a note, kept pressing Back / reopening Notes /
   taking screenshots «to make sure»: 17–22 calls, 5–20 min. The guidance («page is the screen right after the
   step», no extra snapshot/screenshot; repeated call / two observations / two Backs / 8 calls in a task add a
   directive line), the Notes playbook in SKILL.md §7 and a clean Notes state brought the simple note task to
   54.5 s.
6. **Final R8 build (phone_do + settle)** on the emulator, real Hermes turns recorded for the Telegram demo (trimmed of
   the thinking pauses; wall times): alarm 6:50 26.0 s / 2 calls / 1 `phone_do`; dark theme off (Settings → Display)
   33.2 s / 3 calls; Calculator 27 × 43 18.4 s / 2 calls / 1 `phone_do`; Fossify Calendar «Спортзал» 18:00 84.2 s /
   12 calls; browser menu → Calculator 450×2+149 58.1 s / 5 calls; browser recipe → Notes «Оладьи на кефире»
   25 мин 184.1 s / 9 calls (a Text note; the model still took a screenshot once).
5. **Phone-side settle:** the 500 ms fixed beat before the quiet window ended as soon as the screen reacted
   (a tap on a digit changes the display in tens of ms), so fast-changing screens settle in about `quiet` ms
   instead of beat + quiet (about 0.1 s per action; all phone JVM tests green).

## 5. QA on the emulator (relay-lab, Android 11 image `relay-local`, Relay afatRelease x86_64)

| # | Who asked / what | How | Result |
|---|---|---|---|
| 1 | Person asks the bot: «Открой будильник и поставь будильник на 6:45 утра» | Hermes bot, `client_phone_*` tools only | Pass: bot opened Clock (after `client_phone_apps` found "Clock — com.google.android.deskclock"), Add alarm → text input mode → typed 6 and 45 → OK; the alarm list shows **6:45 AM, ON**. 14 steps. Before the app list was asked it tried `client_phone_open(app="Часы")` → `app_not_found`; the Russian/English name table was added so «Часы» opens Clock directly (checked with the phone command). |
| 2 | Person asks: «Открой системные настройки телефона, зайди в раздел „Экран“ и включи тёмную тему» | Hermes bot | Pass: Settings → Display → "Dark theme — On"; `adb shell cmd uimode night` → `Night mode: yes`; the screen observation shows `[4]<switch checked>Dark theme</switch>`. |
| 3 | Person asks: «Открой приложение Заметки (Notes) и создай новую заметку с текстом „Купить хлеб и молоко“» | Hermes bot, third-party app `org.fossify.notes` 13 (installed from F-Droid) | Pass: `client_phone_apps(query="Notes")` → `client_phone_open` → "Create a new note" → the note-type dialog (Text note) → typed «Купить хлеб и молоко» into the note, Back saves it; the list shows the note with that text («Готово: создал в приложении «Заметки» новую заметку…», 17 steps). QA found the IME-bounds race: the first OK tap used an observation taken before the keyboard moved the dialog (`unchanged`); the executor now waits for the keyboard before observing. |
| 4 | Person asks: «Открой калькулятор и посчитай 12 × 7» | Hermes bot, third-party app `org.fossify.math` 10 (installed from F-Droid) | Pass: `client_phone_apps(query="Calculator")` → `client_phone_open` → taps 1, 2, ×, 7, = (indices from the observation: `[16]`, `[17]`, `[11]`, `[8]`, `[23]`) → display shows 84; reply «12 × 7 = 84. Калькулятор открыт, пример посчитан.» (7 steps). |
| 4a | Person asks: «Открой календарь Fossify (org.fossify.calendar) и создай на сегодня событие „Встреча“ в 15:00» | Hermes bot, third-party calendar `org.fossify.calendar` 25 (F-Droid; Google Calendar on the image needed a Google account, its onboarding arrow became tappable after the contentDescription fix) | Pass: opened Fossify Calendar, New Event → Event, typed the title «Встреча», set the time via the text-input picker (3:00 PM), Save, OK to the reminder dialog; the day view shows «Встреча 03:00 PM» on December 20 (Sun). 16 steps. |
| 5 | Risk gate: tap on a risky control | `phone_click` on Clock's «Delete» button | Pass: `needs_approval` without `confirm`; `confirm: true` deletes the alarm. |
| 6 | Hand-over: the phone given to the person | `phone_hand_over` via the plugin | Pass: result carries `handover_id`/`handover_kind`; plugin record `active`; the needs-you notification shows the message with Done / I can't / Stop; a command while active answers `person_in_control`; tapping Done ends the record `done` (`POST /v2/handovers/{id}/end`), the keep-awake returns to WORKING, the notification says «is using Clock». |
| 7 | Accessibility service off | disable the service, send `phone_snapshot` | Pass: Relay shows «Allow access to apps?» (Open Settings / Cancel); Open Settings opens Settings → Accessibility; turning Relay on there resumes the waiting command with the Settings screen observation. |
| 8 | Permission alert | first phone command of a bot | Pass: «Allow Access to Phone Apps?» with Allow / Always Allow / Cancel; Always Allow saved (`phoneAlwaysAllowed`), later commands do not ask. |
| 9a | R8-minified release build | `:TMessagesProj_App:assembleAfatRelease` with the repo's default `minifyEnabled true` + `shrinkResources true` (53 MB APK, vs 69 MB with minify off), installed on the emulator | Pass: the service is listed and bound (`dumpsys accessibility`), `phone_status`, `phone_open(Часы)` and `phone_hold` on an alarm row work (the Alarm tab expanded). |
| 9 | Third-party apps installed from F-Droid are listed | `phone_apps query=fossify` | Pass: «Calendar — org.fossify.calendar», «Calculator — org.fossify.math», «Notes — org.fossify.notes». Also installed: F-Droid itself (12.7 MB APK). |

Screenshot of the phone screen from `phone_screenshot` works on the emulator (485×1024 JPEG of the 1080×2280
screen); `phone_tap_at` scales its pixels to the screen.

### 5a. QA after the speed work (same emulator, 2026-12-20 14:40–16:00)

| # | What | How | Result |
|---|---|---|---|
| 10 | `phone_do` on the device (Calculator): C, 1, 2, ×, 7, = in one command | `pcmd` (debug bot path) | Pass: `did 6 steps: tapped “C” item [23]; tapped “1” item [17]; …`; the batch ran on the device |
| 11 | «Открой калькулятор и посчитай 27 × 43» | Hermes bot, fresh session, `reasoning_effort: low` | Pass: 30.5 s, 4 calls; `client_phone_open` 2.9 s + `client_phone_do` 3.8 s (6 steps); reply «27 × 43 = 1 161» |
| 12 | «Открой будильник и поставь на 7:25 / 7:35 утра» | Hermes bot | Pass: alarm created and ON (list shows 7:25 AM / 7:35 AM), 61.7–76.1 s, 9–10 calls (singles: the model explored the Clock dialogs step by step); 130.8 s / 11 calls on default reasoning before `low` |
| 13 | «Открой приложение Заметки (Notes) и создай новую заметку с текстом …» | Hermes bot, Notes data cleared first | Pass: 54.5 s, 8 calls; note «Купить подарок маме» shown in Notes (title + body «Insert text here»); earlier on polluted Notes data the model looped 7–20 min — see §4 |
| 14 | «Открой настройки, зайди в раздел «Экран» и выключи тёмную тему» | Hermes bot | Pass: 23.7 s, 4 calls; `cmd uimode night` → `Night mode: no` |
| 15 | «Открой календарь Fossify и создай на сегодня событие «Обед» в 13:00» | Hermes bot, Fossify Calendar 25 | Pass: 83.1 s, 11 calls; day view shows «Обед» 01:00 PM (and the earlier «Встреча» 03:00 PM) |
| 16 | Browser + phone: «Открой в браузере http://127.0.0.1:8895/menu.html, найди самую дешёвую пиццу и посчитай в Калькуляторе две с доставкой» | Hermes bot; local page + `adb reverse tcp:8895`; Relay's browser consent «Always Allow» granted once on the device | Pass: `client_browser_open` 4.7 s (page text read), `client_phone_open` Calculator, `client_phone_do` 450×2=900 then +149 → display `900+149 = 1,049`; reply «…1 049 ₽»; 169.6 s, 7 calls, the slow two calls were 74.8 s / 32.4 s of model reasoning (default effort) |
| 17 | Browser + phone: «Открой в браузере http://127.0.0.1:8895/recipe.html и создай в Заметках заметку с названием блюда и временем приготовления из рецепта» | Hermes bot, `reasoning_effort: low`, loop-guard build | Partial: note «Овсяная каша с бананом» with «Время приготовления: 15 минут» saved (first take, 6+ min, looped and was stopped); second take with a new recipe: «Творожная запеканка» / «40 минут» created and answered, 278.8 s / 20 calls — the model still re-checked the saved note (screenshots, Back×2, reopen) |

## 6. Limits and notes

- The bot must be able to reach the phone via the plugin's Wi-Fi path only for commands that need screenshots?
  No: everything is commands and their results; a screenshot travels as `image_base64` in the result, like the
  browser's `screenshot`.
- A phone in Russian has Russian labels and the alias table helps English labels: third-party apps are always found
  via `client_phone_apps` then `client_phone_open(app=<package or label>)`.
- The model must keep the person in the loop for anything that spends, sends, calls or deletes (`needs_approval`),
  and hand over passwords, codes, captchas and permission dialogs (`client_phone_hand_over`).
- The phone run is per task (`<bot>/<task>`), like a page; one phone, one command at a time on the device.
- The phone's screen must be on and unlocked: a keyguard shows as the system UI window; hand over to the person to
  unlock.
