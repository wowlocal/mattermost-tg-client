# The agent's model and provider (spec, 2026-12-21)

Owner: «прикрути провайдера cloud ru foundation models и сделай возможность менять модели и провайдера в настройках
приложения»; «не special case-ить, делать энейблеры, платформенные апи».

Tier T2 (new surface). Branches: `relay/agent-models` (iOS, server plugin, Hermes plugin; from `relay/rc-4-int`) and
`relay-agent-models` (Android; from `relay-rc-4-int`). Versions: server plugin `org.relaychat.browser` **0.27.0**,
Hermes `relay_browser` **0.37.1**, skill `relay` **0.20.1** (0.20.2 with rc-4.1).

See [My Agent](relay-agent-settings.md) for current deployment versions, model search, memory, skills and access rules.

## What it is

A platform capability, not a Cloud.ru switch:

1. **Any OpenAI-compatible provider is a Hermes provider by config** (`providers:` in the profile's `config.yaml`,
   key through `key_env` / `key_cmd`, model metadata through `model_overrides`). Cloud.ru Foundation Models is the
   first one added that way; no Hermes code knows about it.
2. **The agent's own settings channel** (server plugin `POST /v2/agent-settings`, call kind `agent_settings`): the
   person's Relay reads and changes settings that live in the bot's Hermes. The plugin passes `op`/`args` through and the
   worker's answer back, so a new agent setting needs no plugin change. The first setting is `agent.model`.
3. **Hermes's own switching**: «по умолчанию» is a global `/model` (`switch_model` + `persist_model_selection` into
   `config.yaml`, read by the gateway every turn: no restart); «для этого чата» is the chat session's `/model`
   override (`_perform_model_switch` + `_record_model_switch`, as Telegram's picker tap and Desktop's pick do).
4. **The agent's tool** `relay_agent_model` (status / list / set / reset), so «какая у тебя модель?» and
   «переключись на GigaChat» work in the chat through the same code.

## Wire

```
device POST /plugins/org.relaychat.browser/v2/agent-settings?wait=20
       {id, channel_id: <the person's DM with the bot>, bot_id, op: "get" | "set", args}
       200 {state: done, result: <the worker's answer>} | 202 (GET /v2/agent-settings/{id}?wait=20) |
       503 agent_unavailable (no worker polls) | 403 not_allowed (not a DM of the caller and the bot) | 429
bot    GET  /v2/app-calls/next  →  {kind: agent_settings, name: op, user_id, channel_id, request: {op, args, from}}
bot    POST /v2/app-calls/{id}/result
```

`get` args `{chat?: {root_id}, refresh?}` → `{ok, settings: [{id: "agent.model", type: "model", scopes, default,
chat, chat_available, value, running?, providers: [{id, name, current, total, models: [{id, title?, context?,
tools: true|false|null, reasoning?, vision?, price?: free|$|$$|$$$}]}]}]}`.

`set` args `{setting: "agent.model", scope: "default" | "chat", value: {provider, model} | null, chat?: {root_id},
undo_id?}` → `{ok, scope, value, previous, undo_id? (default), effective? (chat), applies: "next_message"}`;
errors `{ok: false, error: forbidden | no_chat | bad_value | bad_args | unknown_setting | model_resolution_failed}`.

- `value: null` with scope `chat` clears the chat's own model (`/model reset`).
- `undo_id` (from a default pick): puts the `model:` block of `config.yaml` back exactly as it was (endpoint, api_mode,
  key pointer), when nobody changed it since; otherwise `value` is picked normally.
- «Этот чат» = the person's Hermes session in that DM: its topic `root_id`, or the DM's top level (`""`). No session
  yet → `chat_available: false` and only «По умолчанию» is offered.

## Who may change it

Only from the person's own DM with the bot (server: a direct channel whose members are the caller and the bot), and only
a person this profile's Hermes lets in (`MATTERMOST_ALLOWED_USERS` / `GATEWAY_ALLOWED_USERS`, allow-all flags). The
tool changes the model only in the bot's DM. Keys and secrets are never read or written; `config.yaml` is copied to
`<profile>/backups/relay-agent-model/` (last 10, 0600) before every write.

## The page (Telegram reference)

| Surface | Telegram screen | Component |
|---|---|---|
| Settings › My Agent › Models or the direct Models shortcut | a Settings disclosure row with its value | `ItemListDisclosureItem` (iOS), `TextSettingsCell` value (Android) |
| «Модель агента» page | Language / Auto-Night lists: sections with checkmark rows | `ItemListController` + `ItemListCheckboxItem` with subtitle (iOS), `UniversalRecyclerView` checks (Android) |
| Scope «По умолчанию» / «Для этого чата» | the same list's first section | checkmark rows; shown only when opened from a chat |
| Change toast «Модель агента: GigaChat-4-708B-A41 · Cloud.ru · Отменить» | «Chat muted · Undo» | `UndoOverlayController` (iOS), `BulletinFactory.createUndoBulletin` (Android) |
| The agent sheet's ⋯ «Модель агента» | the chat header menu | context menu item |
| The bot's profile, «Модель агента» row with the model (rc-4.1, iOS) | a bot profile's rows | `PeerInfoScreenDisclosureItem`; only for a bot whose Hermes answers `get` |
| Settings search: модель, model, провайдер, GigaChat, Cloud.ru (rc-4.1) | Settings search | a search item to the same page |
| `relay_navigate` to the settings page `agent_model` (setting `relay.agent.model`, rc-4.1) | — | the settings catalog |

Rows: the model's name, a subtitle «1M контекст · инструменты · бесплатно» (context, tools yes/no, reasoning,
vision, price tier when known), a checkmark on the current one; providers as sections in the agent's order (the
current one first). A tap moves the checkmark at once, the agent applies it (the nav bar shows activity), the toast
offers Undo; a refusal moves the checkmark back and the toast says why.

## Acceptance flows

**AM-F1.** Settings › Агент › «Модель агента» → providers of the agent with their models, the default model checked
→ tap another → toast «Модель агента: … · Отменить» → still true: `config.yaml` `model:` names it, the next message
is answered by that model (session log), the page shows it checked after reopening.
**AM-F2.** Undo on that toast → the old model checked → `config.yaml` `model:` byte-equal to before.
**AM-F3.** From the agent sheet ⋯ «Модель агента» → «Для этого чата» → pick → only this topic's next message runs on
it; another topic still on the default; «Как по умолчанию» clears it.
**AM-F4.** «какая у тебя модель?» → the agent answers its real provider and model (`relay_agent_model status`);
«переключись на <model>» → it switches this chat (tool `set`), says so, and the next reply runs on it.
**AM-F5.** The agent's Hermes off → the page says the agent is unreachable; nothing changes.
**AM-F6.** Tap the bot's chat title → its profile has «Модель агента» with the current model → the same page; Settings
search «провайдер» or «GigaChat» → the same page; the agent's `relay_navigate` to `relay.agent.model` → the same page.
Scenario `agent-models/shortcuts`.

## Cloud.ru Foundation Models

Facts (checked 2026-12-21 against the docs and the live API):

- Base URL `https://foundation-models.api.cloud.ru/v1`, `Authorization: Bearer <API key>` (service-account key for
  Foundation Models), OpenAI-compatible `/chat/completions` (also `/messages`, `/embeddings`), SSE with
  `stream_options.include_usage`, `GET /v1/models` with `context_length`, `function_calling`, `metadata.*_tokens_cost`
  (RUB per 1M). 20 requests/s per key, 20 concurrent per organization.
- GigaChat 4: `GigaChat/GigaChat-4-708B-A41` (free while in Preview, 1M context; tools work although the catalog's
  `function_calling` is null) and `GigaChat/GigaChat-4-37B-A3` (paid 45.01/185.06 ₽ per 1M, 262K, tools, reasoning).
- The Hermes host reaches it through the owner's LiteLLM gateway `https://llm.my-max.ru/v1` (the Mac's own route to
  the API is blocked by its VPN): the Hermes provider is that gateway with an inference-only virtual key.

Profile config (the key in the profile's `.env` as `CLOUDRU_API_KEY`, or read from its file with `key_cmd`; models
are listed by the gateway's `/v1/models` for that key; prices in `cost` are USD per 1M at 84.0954 ₽/USD):

```yaml
providers:
  cloudru:
    name: Cloud.ru
    base_url: https://llm.my-max.ru/v1
    transport: chat_completions
    key_env: CLOUDRU_API_KEY            # or: key_cmd: /bin/cat /Users/michael/.relay-secrets/cloudru/relay-agents-gateway.key
    default_model: cloudru-key2/gigachat-4-708b-a41
model_overrides:
  custom:cloudru:                       # also found as `cloudru`
    cloudru-key2/gigachat-4-708b-a41: {display_name: GigaChat 4 708B, context_window: 1000000, supports_tools: true, cost: {input: 0, output: 0}}
    cloudru-key2/gigachat-4-37b-a3: {display_name: GigaChat 4 37B, context_window: 262144, supports_tools: true, supports_reasoning: true, cost: {input: 0.535, output: 2.2}}
    # … one line per alias the key lists (deployment.md of the gateway has the table)
```

## Review and decisions

Independent review (Opus, 2026-12-21) on the first commit; fixed in the second:

- A slow set could apply after the plugin had already answered «timeout»: the call's deadline is 45 s (60 max), the
  worker reads `remaining_ms`, refuses a set it cannot finish in time before writing anything, and the apps read the
  setting again after any failure (a 202 after their waits is «may still apply», not a refusal).
- The owner check is the gateway's own (`_is_user_authorized_for_source`: allowlists, pairing, allow-all); the env
  allowlists only without a live gateway.
- The default write holds Hermes's config lock across read → write → read back; Undo edits `model:` in place (anchors
  and comments kept); undo records are kept on disk beside the backups (0600, `model:` blocks only); a `model:` with an
  inline API key is never rewritten (`inline_key`).
- «Для этого чата» returns Hermes's switch warning; the session lookup is this profile's; the tool changes the model
  only in a DM (an empty chat type is refused); a topic the agent has not seen shows «Для этого чата» disabled with a
  hint instead of silently switching to «По умолчанию»; one change at a time in the apps.

Not changed: the per-chat pick does not run Hermes's selection guard (`_selection_guard_refusal` needs the session
authority the messaging picks have); its warning is passed back instead.

## Status (2026-12-21)

- Server plugin 0.27.0 on mmdev (0.26.0's installed tree backed up in `~/relay-builds/agent-models/mmdev-backup/`);
  Hermes `relay_browser` 0.37.0 + skill 0.20.0 on the dev profile `relaybrowser` only (reloaded, no gateway restart).
- Cloud.ru through the LiteLLM gateway: GigaChat 4 708B answered and called tools through Hermes on the dev profile
  (a CLI run with `todo`, four tool calls in a row) and served the dev bot's DM turns after picks from both apps
  (`session_model_usage`: `cloudru-key2/gigachat-4-708b-a41`, base URL `https://llm.my-max.ru/v1`).
- After a «По умолчанию» pick the agent named its old model from the chat history (Hermes notes only /model switches):
  `pre_llm_call` now tells a session once when its model changed; checked live (it then answered GigaChat).
- Undo of a default pick restores `config.yaml` byte for byte (checked from the API and from Android's toast).
- Non-owners (`agentctl`, `qa-rc3-fresh` on mmdev) get `forbidden` from the gateway's own authorization.
