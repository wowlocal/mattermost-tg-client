# Device capabilities in Relay

The gateway selects the available toolsets separately for each inbound direct message. A sender running Relay with a connected Android accessibility service can advertise `phone` in the `relay_capabilities` array alongside `relay_device`. The selection uses the originating post, channel, sender and profile. A missing or expired signal, another device, or a gateway without per-turn filtering leaves these tools out. An advertisement only describes availability. User approval and all device safeguards still apply.

This reference is for maintainers. It stays outside the common agent skill.

## The phone's other apps (relay_phone)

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
