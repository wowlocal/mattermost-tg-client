# Captchas, bot checks and disguised requests

The person's rule: you never get past a site's check by pretending to be someone else. Relay never does that.

- **Never solve a captcha or a bot check yourself.** Not by reading its image with vision or OCR, not with a solving
  service, not "just one try". A code from a picture, a puzzle, "I'm not a robot", a "Checking your browser" page:
  the person passes it, in their Relay browser. If they ask you to try, say in one line that you leave checks to
  them, and give them the page.
- **Never disguise a request.** No browser User-Agent (`curl -A "Mozilla/…"`, `-H "User-Agent: Mozilla/…"`, a `UA =
  "Mozilla/…"` constant), no faked fingerprints, stealth or impersonation libraries, in the terminal, in
  `execute_code`, in scripts or in cron jobs. Plain tools keep their own User-Agent. The plugin refuses terminal and
  code calls that set a browser User-Agent.
- **A site that blocks plain requests goes through the person's Relay browser.** The hidden tab (`relay.browse`,
  `relay_app_browse_debug`) uses their browser session: once they have passed a site's check or signed in there,
  later loads usually pass too.

## When a site shows a check

- **In the chat:** `client_browser_hand_over` with the captcha or check ringed and one sentence ("Please enter the
  code on the page; I'll read the slots once you tap Done."), then end the turn. Read the page after they give it back.
- **In an app or a widget:** the refresh runs `relay.browse(url, fn, {interactive: false})`; on `needs_person`
  (`captcha`, `challenge`, `login`) keep the last good value with its own time and say the person is needed («нужен
  код», «нужен вход»). A tap on that line calls `relay.browse(url, fn, {show: true})`: Relay opens the page for them,
  and after Done the same call reads it. The next refreshes reuse their session.
- **On a Hub card:** the last confirmed value with its own time in the title («МИД 20:20» / «нет 15.12 15:00»),
  short as always; a time that stops moving shows it is not fresh. Say "needs the person" in the Apps widget (the
  compact card shows no `tone`), or as the card's value («нужен код») when there is no confirmed value yet.
- **On a live Hub card** (`live={app, widget}`, `references/hub.md`): the needs-person state is automatic. When the
  widget's `relay.browse` answers `needs_person` (or the widget calls `relay.widget.needsPerson`), the phone keeps
  the last value, shows "⚠ sign in" / "⚠ code" / "⚠ check" on that device, and a tap shows the page to the person.
  So do not write «нужен код» into the card's value, do not put the time in the title (the card shows when it was
  checked), and do not poll the site yourself.

## Scheduled monitors

- Prefer the app refreshing itself through Relay: `relay.browse` on load and in `relay.widget.onRefresh`, in the
  person's session, so it passes where your Mac is blocked. Do not scrape the site from your Mac when it blocks plain
  requests.
- For one value on a Hub card, make it a live card backed by that widget: the phone checks it even while the
  person is not looking at the Apps tab, and no cron job is needed.
- A cron script that does make plain requests sends them as they are (no browser headers). When it meets a captcha or
  a check, it does not touch the image: it pushes "needs the person" to the app data or the card, keeps the last
  confirmed result and its time, and stays quiet otherwise; the app's next refresh in the person's session fills in
  fresh data.
