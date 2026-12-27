# Relay agent voice: calling the agent

Status: MVP on dev (mmdev), 2026-12-19. Branches `relay/agent-voice` (iOS + plugin + worker + Hermes plugin) and
`relay-agent-voice` (Android). Research: `~/relay-builds/agent-voice/tech-research.md` (§0.10, Stack M2) and
`ux-research.md`.

A person calls a voice-capable bot from its chat exactly as they call a person: Telegram's call UI, CallKit /
`VoIPService`, our LiveKit. The bot rings for a moment and answers by itself, and talks back in Russian (or English).
After the call the DM has Telegram's call record and a collapsed transcript.

## Pieces

```
Relay (iOS/Android)  ──ring──►  org.relaychat.calls 0.5.0  ──incoming (bot WebSocket)──►  voice worker (Mac mini)
   Telegram call UI   ◄─LiveKit room relay_<call>─►  LiveKit  ◄──── <botId>:agent ─────────  LiveKit Agents 1.9.6
                                                                                              │ ask_agent
                                                                       relay_voice (Hermes plugin, live-loaded)
                                                                       → a turn in the person's DM session
```

| Piece | Where | What |
| --- | --- | --- |
| Calls plugin | `infra/relay-calls` 0.5.0 | Setting **VoiceBots** (bot ids or usernames). Those bots ring in DMs (never in groups), are never "busy", and `/config` lists them as `voice_bots`. Everything else unchanged: the call record is the plugin's usual `custom_relay_call`. |
| iOS | `MattermostSync`, `PeerInfoData`, `TelegramCallsUI` (see the iOS commit) | A bot in `voice_bots` gets the same call entry points as a person, voice only. `props.relay_voice_transcript` posts render as a title line and a collapsed quote. |
| Android | `relay-agent-voice` (`RelayCallsClient`, `RelayReadPath`, `RelayCallManager`, `AgentVoiceTranscript`) | Same contract. `docs/relay/CALLS.md` "Voice bots". |
| Worker | `tools/relay-agent-voice/worker` | Python, LiveKit Agents OSS. Answers as the bot, runs the cascade, posts the transcript. |
| Hermes bridge | `tools/relay-agent-voice/hermes/relay_voice` | Where `ask_agent` lands; no Hermes core change, no gateway restart. |
| Stand-ins | `tools/relay-agent-voice/standin/voice_standin.py` (Mojo) | The open models on Apple Silicon, same API shapes as the managed providers. |
| Scripted caller | `tools/relay-agent-voice/peer/voice_peer.py` | Rings the bot, speaks Russian, measures latency, barge-in and backchannels. |

## The call, step by step

1. The person taps Call on the bot (profile / chat header, as for a person). The client rings the DM
   (`POST /channels/<dm>/ring`); the plugin invites the voice bot and sends `incoming` to the bot's WebSocket.
2. The worker, logged in as the bot (its token), posts `/calls/<id>/received` (the caller hears ringback within
   ~20 ms; Telegram ends an outgoing call that is not `received` within 20 s), waits `answer_delay_s` (0.8 s, a real
   ring), then `/accept {device_id:"agent"}` and joins the room as `<botId>:agent` with the token the plugin returns.
   The clients match the peer on the identity's user part, so the call becomes active like any answered call.
3. The worker says «Алло! Слушаю.» and the conversation runs (below).
4. Either side hangs up. The caller's End, or leaving the room, ends the session; the agent ends it with the
   `end_call` tool after saying goodbye. The plugin posts the call record; the worker then posts the transcript as the
   bot: `message` = markdown fallback, `props.relay_voice_transcript = {v:1, call_id, record_post_id, duration_ms,
   agent_name, lines:[{role: user|agent, text}]}`. Hermes ignores both: the record has a post `type`, the transcript is
   the bot's own post.

## The conversation (open models only)

| Stage | Model / part | Runs | Notes |
| --- | --- | --- | --- |
| Voice activity | Silero VAD 6.x (MIT) | worker CPU | `min_silence_duration` 0.25 s |
| End of turn | Smart Turn v3.2 (BSD-2, `pipecat-ai/smart-turn-v3`) | worker CPU, ~12 ms | `smart_turn.py`: a LiveKit *streaming* turn detector (prosody of the last 8 s); below 0.5 the session waits up to 2 s |
| Speech → text | prod **Mistral Voxtral Realtime 2602**; dev Qwen3-ASR 0.6B on Mojo | provider | `providers.py` |
| Talker | prod **Cerebras Qwen3.8-27B**; dev Qwen3.5-4B (MLX) | provider | tool `ask_agent` (the brain), `cancel_agent_task`, `end_call` |
| Text → speech | prod **DeepInfra Qwen3-TTS**; dev Qwen3-TTS 12Hz 0.6B Base (voice clone) | provider | OpenAI-compatible `/audio/speech`, PCM 24 kHz, streamed |
| Brain | Hermes (the bot's own profile and model) | gateway on the mini | through the bridge |

- **Barge-in.** Interruption mode `vad`, `min_duration` 0.2 s: when the person talks over the agent, LiveKit pauses
  the agent's audio output, and a real turn cancels the rest of the reply (its chat context keeps only what was played).
- **Coughs, doors, «угу».** A paused reply resumes when nothing intelligible follows (`false_interruption_timeout`
  0.8 s). A listener's backchannel («угу», «ага», «да», «ок», «mhm»…) over the agent's speech never takes the floor
  (`install_backchannel_rule`): its transcript does not interrupt, the turn is dropped and paused speech resumes at
  once; real words while paused («подожди») keep the agent quiet until the turn commits. Right after the agent has
  finished, only pure listener tokens (угу, ага, мм) are dropped; «да» then answers its question.
- **Agent backchannels and fillers.** «Угу.», «Ага.», «Так.», «Да-да.» and the fillers «Ещё смотрю, секунду.»,
  «Так, почти готово.» are synthesised once per call (after the greeting) in the agent's voice. At a pause in a long
  turn (> 4 s) that Smart Turn calls unfinished, the agent plays a backchannel (at most every 7 s); in a long
  `ask_agent` task it plays a filler every ~12 s of quiet. No model is in that loop.
- **Preemptive generation** (LiveKit): the talker starts on the final transcript before the turn is confirmed and is
  cancelled if the person keeps talking.
- **Talker policy (VOIC-004).** The talker answers small talk, advice, simple maths, translations and jokes itself;
  at most two sentences are spoken (the rest of a longer reply is cut in `llm_node`); an announced action
  («открываю», «включаю», «смотрю»…) without the `ask_agent` call is delegated anyway (`delegate_announced`), so it
  never claims to do something it doesn't. Eval: `tools/relay-agent-voice/eval/talker_eval.py` (22 Russian utterances,
  expected route + 220-character cap): with the Qwen3.5-4B stand-in, 2 runs: route accuracy **100 %** with the policy
  (the raw model 88.6 %), spoken answers within the cap 100 % (raw model 91.7 %); before the tuning 68 %.
- **Language (VOIC-006).** The call follows the caller: before each reply the worker reads the caller's newest full
  sentence (≥ 8 letters; a lone «Хай» says nothing), and the talker, the clips (re-synthesised), the brain's guidance
  and the transcript switch to Russian or English. The greeting is in the configured language.
- **Talker vs brain.** The talker answers small talk, advice and knowledge itself. Actions and fresh or personal data
  (open a site, order, today's weather, Relay settings, a screen in Relay, what was agreed in chat) go to `ask_agent`:
  the talker says one line («Секунду, открываю букинг»), the tool releases it at once (`ctx.update(silent=True)`, a
  non-blocking LiveKit tool), the person can keep talking, and the result comes back as a deferred reply in the
  talker's words. One spoken progress line after 8 s («ещё открываю…»). «Стоп» → `cancel_agent_task`.

## The Hermes bridge (`relay_voice`)

`POST http://127.0.0.1:8962/v1/ask` (bearer `~/.relay-secrets/voice/bridge.key`, mode 600) with
`{call_id, user_id, channel_id, text, voice_context, language}` →
`ctx.inject_message(text + " (voice-call <id>)", session_key = the person's newest session in that DM)` (with topic
sessions on, as on Vitalik, every top-level DM post is its own session, so the newest is the conversation they are in;
without one, `origin = the DM`): a normal turn in **the person's conversation with the bot**, so memory and every
tool are the chat's. The bridge first checks that the channel is the DM between that person and the bot. The browser in the person's phone, Relay
settings (`relay_settings_*`) and navigation (`relay_navigate`) go through `org.relaychat.browser` over the Mattermost
WebSocket, which does not depend on the call. The plugin follows the turn through its hooks and streams NDJSON back:
`accepted`, `started`, `progress` (from `pre_tool_call`: «открываю booking.com», «меняю настройку»), `delta`
(`on_stream_delta`), `final` (`post_llm_call`), `error` (`unauthorized` | `busy` | `timeout` | `unavailable` |
`cancelled`). `pre_llm_call` adds the voice guidance (spoken, 1–3 short sentences, no markdown) and the call so far.
The turn's reply is also posted in the DM as usual, so what was done stays in the chat.

- **Loads live:** `hermes -p <profile> plugins enable relay_voice` with
  `plugins.entries.relay_voice.allow_gateway_injection: true`. Verified on the dev profile `relaybrowser`: "Gateway
  reloaded plugins — active in the running gateway now", bridge up, no restart.
- **Authorization is Hermes'.** An injected turn passes the same allow-list as a typed message, and Hermes injects
  only into a chat where the person has already written. A synchronous refusal answers `unauthorized`; a turn admitted
  but never started within 45 s (another turn holds the chat, or the allow-list refused it at dispatch) answers
  `not_started` and is then blocked if it starts later. The talker says so in either case.
- **Who may call:** `allowed_callers` in `worker.json` (production: the owner); others are declined before the
  worker spends anything. Call logs (text only) are pruned after `log_retention_days` (14). On mmdev the dev bot's allow-list is carol/bob/dave (lent to other agents); extending it needs a
  gateway restart, so the new voice users can't reach the dev brain through the chat path.
- **Dev fallback** (`bridge.dev_fallback: true`, development only): on `unauthorized` the worker runs the request as a
  local Hermes session of the dev profile (`hermes -p relaybrowser chat -Q -t web`) and follows it through the same
  hooks (`/v1/expect`). This exercises the real brain, model, streaming and hooks, but not the person's chat or Relay
  tools (`-t web` only, so it never touches another account's phone).
- **Cancel / give up** («стоп», a timeout, the caller hanging up): the request is marked abandoned. Its turn is
  blocked in `pre_llm_call` if it has not started, and its tools are blocked in `pre_tool_call` if it has, so nothing
  runs behind the person's back; words already generated may still post in the chat.
- **Starts with the gateway:** on a cold gateway start plugins load before the gateway publishes its injector, so the
  bridge waits for it (up to 10 min) and then listens; a CLI process never listens.
- **One port per profile:** `plugins.entries.relay_voice.port` (default 8962); two profiles in one gateway need two.
- The key file must be mode 600; otherwise the bridge refuses every request.

## Providers and keys

`~/.config/relay-agent-voice/worker.json` (all keys optional; defaults in `providers.py` / `relay_voice_worker.py`):

```json
{"mattermost_url": "https://chat.my-max.ru", "bot_token_file": "~/.relay-secrets/voice/vitalik-bot.token",
 "agent_name": "Виталик", "language": "ru",
 "stt": {"provider": "mistral"}, "llm": {"provider": "cerebras"}, "tts": {"provider": "deepinfra", "voice": "<voice id>"},
 "bridge": {"url": "http://127.0.0.1:8962", "mode": "inject"}}
```

- Keys: `~/.relay-secrets/voice/mistral.key`, `cerebras.key`, `deepinfra.key` (mode 600; the worker refuses looser
  files and never logs them). Switching is config only: `"provider": "local"` uses the Mojo stand-ins.
- Mistral: the LiveKit plugin ignores `language`/`context_bias` for Voxtral 2602 (only Voxtral 3 takes them), VOIC-008.
- Fallbacks already wired: talker `deepinfra` (Qwen4-35B-A3B). TTS `deepinfra` uses the OpenAI-compatible speech
  endpoint; the cloned-voice id and DeepInfra's exact streaming transport are unverified until the account exists.

## Run it (dev)

- Stand-ins on Mojo: `~/relay-builds/agent-voice/tools/standin start|stop|status|log` (port 8960 on the Thunderbolt
  address 10.77.254.2; ~10 GB resident; exits after 45 min idle).
- Worker on the mini: `tmux -L relay-agent-voice new -s worker '…/worker-venv/bin/python -u relay_voice_worker.py'`
  (venv: `~/relay-builds/agent-voice/worker-venv`, Python 3.13, `livekit-agents[silero,openai,mistralai,cerebras]`
  1.9.6, onnxruntime, transformers for the Whisper feature extractor). LaunchAgent template:
  `tools/relay-agent-voice/launchd/dev.relaychat.agent-voice.plist`.
- Dev LiveKit (`relay-calls-integration/dev-livekit`): `node_ip` is the mini's Thunderbolt address 10.77.254.1, with
  7881/7882 published there too, so Mojo's simulators and emulators reach the media ports over Thunderbolt rather than
  the tailnet; the iOS simulator build leaves VPN adapters (utun, Tailscale) out of ICE gathering.
- VOIC-009 (simulator calls stuck on "connecting" after 10 s) was not the network: the vendored LiveKit Swift SDK
  resumed its signal response queue before its request queue, so the answer to the subscriber offer queued during the
  JOIN could go out while requests were still suspended and was dropped (answers are not queueable); the primary
  transport then never connected. Fixed in `SignalClient.resumeQueues()` (requests first). It affects devices too.
  `RELAY_DEBUG_CALLS_LIVEKIT_LOG=1` (environment or launch argument, debug builds) shows LiveKit's own debug log.
- Plugin on mmdev: `infra/relay-calls` build in Docker (README of dev-livekit), then
  `config patch` `{"PluginSettings":{"Plugins":{"org.relaychat.calls":{"voicebots":"agent-browser"}}}}`.
- Scripted caller: `worker-venv/bin/python tools/relay-agent-voice/peer/voice_peer.py --scenario all`.
- Logs: one JSONL per call in `~/relay-builds/agent-voice/calls/` (text and timings, never audio).

## Measured (dev, 2026-12-19)

Scripted caller (`voice_peer.py --scenario all`, run 10: `~/relay-builds/agent-voice/results/run10.jsonl`), mmdev
LiveKit on the mini, worker on the mini, every model a stand-in on Mojo (Voxtral Realtime 4B, Qwen3.5-4B, Qwen3-TTS
0.6B). Russian utterances synthesised with the open TTS.

| What | Result |
| --- | --- |
| Caller stops talking → first audible reply, as the caller receives it | median **1.72 s** (1.52–2.22, n=4) |
| …of which, in the worker: VAD end of speech → agent speaking | ~1.0–1.6 s for a direct answer |
| End of turn (VAD 0.25 s + endpointing 0.2 s + Voxtral drain ~0.3 s) | ~0.7 s |
| Talker first token / TTS first audio | median 0.38 s / 0.14 s |
| **Barge-in**: caller starts speaking over the agent → agent's audio paused (worker) | median **0.17 s** (0.15–0.20, n=6); run 13: median 0.16 s (0.14–0.20, n=8) |
| Barge-in as the caller hears it (the agent's audio has ended) | within ≤0.02 s of the caller's speech reaching LiveKit in all 4 rounds (the pause lands in a phrase gap; this measure is an upper bound only to ±0.3 s) |
| «Угу.» over the agent's speech | 3/3 resumed, the turn not taken |
| Ring → agent in the room | ~2.8 s from the ring (0.8 s of it is the deliberate ring) |
| ask_agent → Hermes (dev fallback, real model, web tools) | progress words in ~6 s, results in ~10–30 s; «стоп» cancels |

Load matters on the shared Mojo: run 13 (after the review fixes) ran while Mojo's QA lanes pushed its load to ~28,
and the Voxtral drain grew from ~0.3 s to 1.0–2.1 s, so the caller-side reply latency rose to 2.5–3.3 s (barge-in was
unaffected: the VAD runs in the worker). With the batch Qwen3-ASR stand-in instead (run 2, idle Mojo) it was
1.28–1.61 s. Pick with `stt.provider`: `local-stream` (Voxtral, the production model, partials) or `local` (batch).

Production (managed Stack M2) replaces three Mojo models with Mistral/Cerebras/DeepInfra; the research estimate is
1.2–1.8 s (tech-research §0.10.3). The dev numbers include Mojo's shared GPU (all three models on one M4 Max).

## Production enable checklist (not executed; the owner approves first)

Prerequisites: the provider keys exist (`~/.relay-secrets/voice/{mistral,cerebras,deepinfra}.key`, mode 600); the
owner has approved prod; client builds of these branches are on the owner's phone (TestFlight / APK). Prod SSH:
`ssh -J pi -i ~/.ssh/relay_chat_my_max ubuntu@89.232.177.236` (direct SSH from the mini is flaky).

1. **Calls plugin 0.5.0 on prod, Vitalik as the only voice bot**
   - [ ] Build: `cd infra/relay-calls && docker run --rm -v "$PWD":/src -v relay-gomod:/go/pkg/mod -v relay-gocache:/root/.cache/go-build -w /src golang:1.25 sh -c 'go test -race ./server && bash ./build.sh'` → `build/org.relaychat.calls-0.5.0.tar.gz` (0.5.0 also carries 0.4.0's widget push type).
   - [ ] Back up on the server: `sudo -u mattermost mmctl --local config get PluginSettings.Plugins > ~/config-before-calls-0.5.0-$(date +%Y%m%d-%H%M%S).json`, `sudo cp -a /opt/relay-calls/plugin-config.json /opt/relay-calls/plugin-config.json.before-0.5.0`, and the current plugin dir (`/opt/mattermost/plugins/org.relaychat.calls` → `~/calls-plugin-backup-<date>/`).
   - [ ] Find the bot's username: `mmctl --local bot list` (Vitalik's bot; the token in `~/.hermes/.env` belongs to it: `GET /api/v4/users/me`).
   - [ ] Install: `mmctl --local config set PluginSettings.EnableUploads true`, `mmctl --local plugin add --force <tarball>`, `config set PluginSettings.EnableUploads false`, `plugin enable org.relaychat.calls`.
   - [ ] `echo '{"PluginSettings":{"Plugins":{"org.relaychat.calls":{"voicebots":"<vitalik bot username>"}}}}' | mmctl --local config patch /dev/stdin` (must not be in `/opt/relay-calls/plugin-config.json`, which only fills an empty secret).
   - [ ] Check: `GET /plugins/org.relaychat.calls/config` as the owner lists exactly one id in `voice_bots`.
2. **The worker as a LaunchAgent on the mini**
   - [ ] Pin a copy: `rsync -a tools/relay-agent-voice/worker/ ~/relay-builds/agent-voice/app/worker/` (from the released commit); venv `~/relay-builds/agent-voice/worker-venv` as in "Run it"; Smart Turn model in `~/relay-builds/agent-voice/models/smart-turn-v3/`.
   - [ ] `~/.config/relay-agent-voice/worker.json` from `worker.example.json`: `mattermost_url` `https://chat.my-max.ru`; `bot_token_env_file` `~/.hermes/.env` (the token is read in place from Vitalik's env file, never copied or logged); `agent_name` «Виталик»; providers `mistral` / `cerebras` / `deepinfra` (+ the cloned `voice`); `bridge` `{"url": "http://127.0.0.1:8963", "mode": "inject", "dev_fallback": false}`; **`allowed_callers`: `["misha"]`** (the owner only); `log_retention_days` 14.
   - [ ] `cp tools/relay-agent-voice/launchd/dev.relaychat.agent-voice.plist ~/Library/LaunchAgents/` and `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.relaychat.agent-voice.plist` (from an Aqua session: Terminal, not an SSH/System launchd session).
   - [ ] Check `~/relay-builds/agent-voice/worker.launchd.log`: "voice worker for @<vitalik bot>", providers mistral/cerebras/deepinfra, `bridge {'ok': True}`, "websocket connected". Run the worker on the mini only (its traffic to chat.my-max.ru goes direct, to the providers via Amsterdam); stop the dev worker first if it uses the same bot.
3. **`relay_voice` on Vitalik (live, no gateway restart)**
   - [ ] Back up: `cp -p ~/.hermes/config.yaml ~/relay-builds/vitalik-backups/config.yaml.before-relay-voice-$(date +%Y%m%d-%H%M%S)`.
   - [ ] Install a pinned copy: `cp -R tools/relay-agent-voice/hermes/relay_voice ~/.hermes/plugins/relay_voice` (a copy, not a symlink into a worktree).
   - [ ] `hermes config set plugins.entries.relay_voice.allow_gateway_injection true` and `hermes config set plugins.entries.relay_voice.port 8963` (8962 is the dev profile's bridge in the same gateway).
   - [ ] `hermes plugins enable relay_voice` → "Gateway reloaded plugins — active in the running gateway now". The gateway is not restarted.
   - [ ] `curl -H "Authorization: Bearer $(cat ~/.relay-secrets/voice/bridge.key)" http://127.0.0.1:8963/v1/health` → `"gateway": true`.
4. **First call (the owner)**
   - [ ] The owner calls Vitalik from the bot's profile: it rings, answers, greets; «Включи тёмную тему» → ask_agent → the setting changes on the phone; «пока» → the agent hangs up; the DM gets the call record and the transcript.
   - [ ] Worker call log in `~/relay-builds/agent-voice/calls/`: `ask_agent` then `final` (no `unauthorized` / `not_started`); gateway log: "Plugin message injection admitted: plugin=relay_voice".

**Rollback** (any step, in reverse; each is enough on its own to stop calls to the bot):
- [ ] Calls to the bot off at once: `echo '{"PluginSettings":{"Plugins":{"org.relaychat.calls":{"voicebots":""}}}}' | mmctl --local config patch /dev/stdin` (clients drop the Call button at their next reconnect).
- [ ] Worker: `launchctl bootout gui/$(id -u)/dev.relaychat.agent-voice`.
- [ ] Bridge: `hermes plugins disable relay_voice`, restore the backed-up `~/.hermes/config.yaml`, remove `~/.hermes/plugins/relay_voice`.
- [ ] Plugin version: reinstall the backed-up plugin dir's tarball (or the previous release tarball) with `plugin add --force`, restore the config backup with `config patch`; EnableUploads back to false.

## Production notes

- The worker runs at home (the mini): the Russian LiveKit can't reach the providers. It connects out to
  `wss://chat.my-max.ru/relay-livekit` like a phone and to the providers through the mini's Amsterdam exit. Route
  chat.my-max.ru directly (already a direct host in MiniVPN).
- Vitalik: enable `relay_voice` in the default profile (live, no restart) and set its `allow_gateway_injection`.
  The owner is allow-listed there, so the chat path works for him without the dev fallback.
- Prod plugin: `VoiceBots = vitalik's bot`. Clients: the iOS/Android builds of these branches.

## What needs the owner

- Accounts and keys (none were created): **Mistral La Plateforme** (Voxtral Realtime), **Cerebras Cloud** (talker),
  **DeepInfra** (Qwen3-TTS with a cloned voice; also the fallback talker). Save each key as
  `~/.relay-secrets/voice/{mistral,cerebras,deepinfra}.key` (mode 600) and set the providers in `worker.json`.
- A reference voice with rights for the agent (the dev clone uses a macOS "Milena" sample, fine only for tests).
- To test the chat path on dev: allow-list `voice-ios`, `voice-android`, `voice-peer` on the dev bot (`relaybrowser`
  .env) — a gateway restart, not done (VOIC-001). Or test on Vitalik with the owner's account.
- Production: enable `relay_voice` on Vitalik's profile (live, no restart), set the prod plugin's `VoiceBots`, run the
  worker on the mini with Vitalik's bot token (read from `~/.hermes/.env`). None of this was done.

## Known gaps

Tracked in the QA registry as VOIC-… (`qa.py bug list --area voice`):
VOIC-001 dev chat path blocked by the allow-list; VOIC-002 cancel (fixed); VOIC-003 dev end of turn ~0.7 s;
VOIC-004 talker over-delegated (fixed: policy + eval); VOIC-005 any bot's transcript props rendered (fixed: voice bots
only, iOS and Android); VOIC-006 call language from config (fixed: follows the caller); VOIC-007 no visible ring;
VOIC-008 Voxtral 2602 has no context bias; VOIC-009 simulator connects timed out (fixed: LiveKit queue order).

## Results
