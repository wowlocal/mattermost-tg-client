# My Agent in Relay

Settings opens the selected agent's overview, models, memory and skills. Settings search also links to each page.
From a conversation, the agent sheet uses the bot of that conversation. The selected bot and channel stay fixed
while a page is open. Refresh reads from the same bot. A failed request never selects a different bot.

## What the pages show

- **My Agent** shows the current default model and the count of enabled skills. The existing controls for progress
  and step details remain available. No notes are fetched until the person opens **Memory**.
- **Models** searches provider names, display names and IDs, matching every word. The catalog includes detailed
  metadata for up to 250 models per provider. Remaining IDs are searchable within a shared 1,000,000-byte budget.
  The provider total indicates whether more models exist. Changing the default and overriding one chat still
  use the [model settings protocol](relay-agent-models.md).
- **Memory** shows read-only entries from the profile's enabled built-in user and agent memory stores, last entry
  first. The page distinguishes an empty store from a disabled one. Entries go through the Hermes egress redactor.
  Conversation history, external memory providers and other profiles are outside this view.
- **Skills** searches the resolved Hermes catalog, including disabled skills. Tap a switch to change that skill
  for Mattermost in this profile. An essential skill, a global restriction or a shared disabled alias can lock
  the switch. Refresh after an error to see what the worker saved. Existing runs can retain loaded context.

## Deployment and scope

Deploy server plugin `org.relaychat.browser` 0.29.0 and Hermes plugin `relay_browser` 0.38.0 before the clients.
Use the existing authenticated `POST /v2/agent-settings` and `GET /v2/agent-settings/{id}` endpoints. The server
binds each operation to the request ID, user, bot and direct channel. It rechecks access on reads. Only the claiming
bot can return settings. Memory responses use `Cache-Control: no-store` and a short store lifetime through the call
deadline and a one-minute polling grace period.

The worker additionally requires exactly one allowed immutable user ID for these four operations. An open bot,
additional pairing grant or shared profile cannot expose private notes or modify skills. The existing model
operations keep their own authorization rules.

| Operation | Arguments | Successful result in addition to `ok` |
| --- | --- | --- |
| `profile` | none | `model`, `enabled`, `total` |
| `memory` | none | `groups` with `id`, `enabled`, `entries` and optional `updated_at` |
| `skills` | none | `skills` with `id`, `description`, `category`, `enabled` and optional `locked` |
| `set_skill` | `id` and Boolean `enabled` | resulting `id` and `enabled` |

The worker accepts no filenames or arbitrary configuration patches. It validates each change against the skill
catalog while holding the profile config lock and writes `skills.platform_disabled.mattermost` atomically.
A store over 192 KiB or a catalog over 1,000 skills fails explicitly. Do not copy responses into test logs.

## Regression checks

Use two isolated accounts with distinct synthetic notes. Open Memory from both entry points. Verify that only
the intended account's notes appear. Toggle a skill, refresh, then restore it. Check the other profile and other
platforms. Search for a model beyond the first 30 results and clear an empty search. Test a shared profile,
a stale request ID, a rejected save and a temporarily offline worker.
