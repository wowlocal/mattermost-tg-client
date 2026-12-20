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
  `phone_hand_over`, `phone_status`, `phone_close`.
- **Device feature `phone`** (`server/phone.go`): the ack lists it when the Relay app has the phone host; a device
  without it is refused the claim (`lacksFeature`) — an older Relay answers `unknown_action`, another of the
  person's devices that has the feature can still take the command.
- **Hand-over** (`server/handover.go`): a `phone_hand_over` result with `ok` and `handover_id` = the command's id
  stores the same hand-over record as the browser's `hand_over` (kind `hand_over`), so the bot's watcher
  (`GET /v2/handovers/{id}?wait=`) and the person's Done (`POST /v2/handovers/{id}/end` — Relays notification Done)
  work the same. While a phone hand-over is active, phone commands answer `person_in_control` with its id.
- **Server plugin 0.22.0** (was 0.21.0): `phone_*` in `featureFor`; phone hand-over in `startHandOverFromResult`;
  `plugin.json` version 0.22.0.

## 2. Hermes plugin: the `relay_phone` toolset (`relay_browser/phone.py`, plugin 0.30.0)

| Tool | Action | What the bot supplies |
|---|---|---|
| `client_phone_apps` | `phone_apps` | `query?` |
| `client_phone_open` | `phone_open` | `app` — a package, a name from `client_phone_apps`, or a common name ("Часы", "будильник", "Clock", "Настройки"…) |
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
  step.
- `person_in_control` / after `phone_hand_over` — end the turn; the same watcher as the browser's hand-over tells
  the session when the person taps Done (started for `phone_hand_over` results too, `__init__._command_result`).
- `unsupported` / `unknown_action` — an older Relay app; `client_unavailable` / `expired` — Relay is not reachable.
- `client_unavailable` for a phone action registers the same wake as for page commands.

`plugin.yaml` 0.30.0 lists the tools; `skills/relay/SKILL.md` has §7 "The phone's other apps (relay_phone)" and a
pointer in §1; `skill_baseline.json` is regenerated (`python3 -m relay_browser.skill_guard baseline`).

## 3. Tests (as built, 2026-12-20)

- **Go:** `go test ./server -run TestPhone` — `TestPhoneActionsNeedThePhoneFeature`,
  `TestPhoneCommandOlderDeviceRefusedCapableDeviceRuns`, `TestPhoneHandOverResultStartsAHandOver`; full `go test
  ./server` green.
- **Hermes plugin:** `python3 -m unittest tests.test_phone` (9 tests: registration and toolset, actions, snapshot
  as page data, open with lang/task, screenshot multimodal, error guidance, hand-over starts the watcher, no_field)
  and the whole suite (`python3 -m unittest discover -s tests`: 627 tests, 16 skipped).
- **End to end** (relay-lab: mmdev `org.relaychat.browser` 0.22.0, Hermes gateway with the 0.30.0 plugin and
  `relay_phone` in `platform_toolsets.mattermost`, Relay Android afatRelease on the `relay-local` emulator, bob's
  DM with the agent-browser bot): see the QA table.

## 4. QA on the emulator (relay-lab, Android 11 image `relay-local`, Relay afatRelease x86_64)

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

## 5. Limits and notes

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
