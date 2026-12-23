package main

// The agent's own settings (docs/relay-agent-models.md): the person reads and changes their agent bot's settings
// from Relay's Settings (the first one is the agent's model and provider), and the bot's Hermes applies them with
// Hermes's own mechanism. The other direction of agent control: there the bot changes the device's settings, here
// the device changes the bot's.
//
// A request is a call of kind agent_settings on the app-calls records (agentcalls.go): stored, claimed by the bot's
// worker (GET /v2/app-calls/next), answered once (POST /v2/app-calls/{id}/result). No app: the call names the
// person's direct message with the bot, and only the person in that DM may send one (the bot's Hermes checks its
// own allowlist too). What a setting is and how it applies is the bot's business: the plugin passes `op` and `args`
// through and the worker's answer back, so a new setting needs no plugin change.
//
//	device POST /v2/agent-settings?wait=20 {id, channel_id, bot_id, op: "get" | "set", args?}
//	device GET  /v2/agent-settings/{id}?wait=20      200 ended | 202 still running
//
// The worker's answer is the call's result as it posted it: get {ok, settings: [...]}, set {ok, setting, value,
// previous, scope, ...} or {ok: false, error, detail}.

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	kindAgentSettings = "agent_settings"
	// featureAgentSettings: GET /v2/config says the plugin takes POST /v2/agent-settings.
	featureAgentSettings = "agent_settings"

	maxAgentSettingsBody = 16 << 10
	maxAgentSettingsOp   = 32
	// agentSettingsLimit: requests per person and bot per minute (a settings page reads once and sets on a tap).
	agentSettingsLimit  = 60
	agentSettingsWindow = time.Minute
)

func init() {
	// get reads the providers' model lists (a cache, and live /models when it is cold); set resolves the model as
	// /model does (a models.dev fetch on a cold cache) and may write config.yaml. The worker refuses a set it could not
	// finish within the call's remaining time, so a timeout here never hides a change.
	callTimeouts[kindAgentSettings] = [2]time.Duration{45 * time.Second, 60 * time.Second}
	pluginFeatures = append(pluginFeatures, featureAgentSettings)
}

func (p *Plugin) serveAgentSettings(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v2/agent-settings" && r.Method == http.MethodPost:
		p.handleCreateAgentSettings(w, r, actor)
	case strings.HasPrefix(path, "/v2/agent-settings/") && r.Method == http.MethodGet:
		p.handleGetAgentSettings(w, r, actor, strings.TrimPrefix(path, "/v2/agent-settings/"))
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

type agentSettingsInput struct {
	ID        string          `json:"id"`
	ChannelID string          `json:"channel_id"`
	BotID     string          `json:"bot_id"`
	Op        string          `json:"op"`
	Args      json.RawMessage `json:"args"`
}

func validSettingsPayload(rec *appCallRecord, data []byte) bool {
	var payload struct {
		Kind    string `json:"kind"`
		Op      string `json:"op"`
		Channel string `json:"channel_id"`
		From    struct {
			ID string `json:"id"`
		} `json:"from"`
	}
	return json.Unmarshal(data, &payload) == nil && payload.Kind == kindAgentSettings &&
		payload.Op == rec.Name && payload.Channel == rec.Channel && payload.From.ID == rec.User
}

func validSettingsOp(op string) bool {
	if op == "" || len(op) > maxAgentSettingsOp {
		return false
	}
	for _, c := range op {
		if !(c >= 'a' && c <= 'z' || c == '_') {
			return false
		}
	}
	return true
}

// POST /v2/agent-settings?wait= (the person's device): a request to the bot of the person's DM; the same id again
// answers the request's state and never runs it twice.
func (p *Plugin) handleCreateAgentSettings(w http.ResponseWriter, r *http.Request, actor string) {
	var in agentSettingsInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxAgentSettingsBody)).Decode(&in); err != nil || !validID(in.ID) ||
		!model.IsValidId(in.ChannelID) || !model.IsValidId(in.BotID) || !validSettingsOp(in.Op) {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON body with id (a UUID minted for this request), channel_id (your DM with the bot), bot_id and op (get, set) is required")
		return
	}
	args := map[string]any{}
	if len(in.Args) > 0 && string(in.Args) != "null" {
		if err := json.Unmarshal(in.Args, &args); err != nil {
			fail(w, http.StatusBadRequest, "bad_request", "args must be a JSON object")
			return
		}
	}
	expected := &appCallRecord{ID: in.ID, User: actor, Bot: in.BotID, Channel: in.ChannelID, Kind: kindAgentSettings, Name: in.Op}
	if existing, err := p.settleCall(in.ID); err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the request store could not be read")
		return
	} else if existing != nil {
		if !sameCallScope(expected, existing) {
			fail(w, http.StatusConflict, "id_in_use", "another request has this id")
			return
		}
		rec, result := p.awaitCall(r.Context(), in.ID, p.waitParam(r, p.longestWait()))
		if !sameCallScope(expected, rec) {
			fail(w, http.StatusNotFound, "not_found", "request unknown or expired")
			return
		}
		p.callView(w, rec, result, true)
		return
	}
	bot, appErr := p.API.GetUser(in.BotID)
	if appErr != nil || bot == nil || bot.DeleteAt != 0 || !bot.IsBot || in.BotID == actor {
		notAllowed(w, "not_bot", "bot_id is not a bot")
		return
	}
	// Only the person in the bot's DM: the person who talks to the agent (its owner on Relay) changes it.
	channel, appErr := p.API.GetChannel(in.ChannelID)
	if appErr != nil || channel == nil || channel.DeleteAt != 0 || channel.Type != model.ChannelTypeDirect ||
		(channel.Name != "" && channel.Name != actor+"__"+in.BotID && channel.Name != in.BotID+"__"+actor) || !p.membersOf(in.ChannelID, actor, in.BotID) {
		notAllowed(w, "forbidden", "agent settings are changed only from your direct message with the bot")
		return
	}
	if online, ago := p.agentLastSeen(in.BotID); !online {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"ok": false, "error": "agent_unavailable",
			"detail": "the bot's Hermes is not reachable (its Mac may be off or asleep, or its worker is off)", "last_poll_ms_ago": ago})
		return
	}
	if limited, retry := p.slidingLimited("asrate:"+actor+":"+in.BotID, agentSettingsLimit, agentSettingsWindow); limited {
		writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited",
			"detail": fmt.Sprintf("at most %d requests a minute to one bot's settings", agentSettingsLimit), "retry_after_ms": retry})
		return
	}
	username := ""
	if person, _ := p.API.GetUser(actor); person != nil {
		username = person.Username
	}
	payload := map[string]any{
		"kind": kindAgentSettings, "op": in.Op, "args": args, "channel_id": in.ChannelID,
		"from": map[string]any{"id": actor, "username": username},
	}
	now := p.clock()
	timeout := callTimeouts[kindAgentSettings][0]
	rec := &appCallRecord{
		ID: in.ID, State: callPending, Kind: kindAgentSettings, Bot: in.BotID, User: actor, Channel: in.ChannelID,
		Name: in.Op, Created: now.UnixMilli(), Deadline: now.Add(timeout).UnixMilli(),
	}
	rec.ClaimBy = now.Add(min(p.claimWindow(), timeout)).UnixMilli()
	stored, err := p.enqueueCall(rec, payload)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the request could not be stored")
		return
	}
	got, result := p.awaitCall(r.Context(), in.ID, p.waitParam(r, p.longestWait()))
	if got == nil {
		fail(w, http.StatusNotFound, "not_found", "request unknown or expired")
		return
	}
	if !sameCallScope(expected, got) {
		fail(w, http.StatusConflict, "id_in_use", "another request has this id")
		return
	}
	p.callView(w, got, result, !stored)
}

// GET /v2/agent-settings/{id}?wait= (the person who asked, or the bot): the request's state.
func (p *Plugin) handleGetAgentSettings(w http.ResponseWriter, r *http.Request, actor, id string) {
	rec, _, err := p.readCall(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the request store could not be read")
		return
	}
	if rec == nil || rec.Kind != kindAgentSettings || (rec.User != actor && rec.Bot != actor) {
		fail(w, http.StatusNotFound, "not_found", "request unknown or expired")
		return
	}
	got, result := p.awaitCall(r.Context(), id, p.waitParam(r, 0))
	if !sameCallScope(rec, got) {
		fail(w, http.StatusNotFound, "not_found", "request unknown or expired")
		return
	}
	p.callView(w, got, result, false)
}
