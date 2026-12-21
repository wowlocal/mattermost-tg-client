package main

import (
	"encoding/json"
	"net/http"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

// The agent's own settings (agentsettings.go): only from the person's DM with a bot, offline at once, the worker
// gets op and args, its answer comes back as posted, one id never runs twice.

func agentSettings(p *Plugin, actor, id, op string, args map[string]any) *responseView {
	body := map[string]any{"id": id, "channel_id": channelID, "bot_id": botID, "op": op}
	if args != nil {
		body["args"] = args
	}
	b, _ := json.Marshal(body)
	return decode(do(p, actor, http.MethodPost, "/v2/agent-settings?wait=1", string(b)))
}

func settingsPlugin() (*Plugin, *fakeAPI) {
	api := onlineAPI()
	p := newV2(api)
	p.callClaim = 300 * time.Millisecond
	return p, api
}

func TestAgentSettingsFeatureAndOffline(t *testing.T) {
	p, _ := settingsPlugin()
	cfg := decode(do(p, personID, http.MethodGet, "/v2/config", ""))
	features, _ := cfg.body["features"].([]any)
	found := false
	for _, f := range features {
		found = found || f == featureAgentSettings
	}
	if !found {
		t.Fatalf("features lack agent_settings: %v", features)
	}
	started := time.Now()
	v := agentSettings(p, personID, "as-offline-1", "get", nil)
	if v.code != http.StatusServiceUnavailable || v.str("error") != "agent_unavailable" {
		t.Fatalf("offline: %d %s", v.code, v.raw)
	}
	if time.Since(started) > 100*time.Millisecond {
		t.Fatalf("an offline refusal must be at once (took %v)", time.Since(started))
	}
	if rec, _, _ := p.readCall("as-offline-1"); rec != nil {
		t.Fatalf("an offline request was stored: %+v", rec)
	}
}

func TestAgentSettingsOnlyFromTheDM(t *testing.T) {
	p, api := settingsPlugin()
	poll(p, "worker-settings1", 0, "0")
	// Not a DM: refused.
	api.channelTypes = map[string]model.ChannelType{channelID: model.ChannelTypeOpen}
	if v := agentSettings(p, personID, "as-open-1", "get", nil); v.code != http.StatusForbidden || v.str("reason") != "forbidden" {
		t.Fatalf("open channel: %d %s", v.code, v.raw)
	}
	// A DM the caller is not in (somebody else's DM with the bot).
	api.channelTypes = nil
	api.members = map[string]bool{botID: true, otherID: true}
	if v := agentSettings(p, personID, "as-other-1", "get", nil); v.code != http.StatusForbidden {
		t.Fatalf("someone else's DM: %d %s", v.code, v.raw)
	}
	// A DM whose name does not hold the bot.
	api.members = map[string]bool{botID: true, personID: true}
	api.channelNames = map[string]string{channelID: personID + "__" + otherID}
	if v := agentSettings(p, personID, "as-name-1", "get", nil); v.code != http.StatusForbidden {
		t.Fatalf("a DM of other people: %d %s", v.code, v.raw)
	}
	// The bot asking about itself, and a person who is not a bot as bot_id.
	b, _ := json.Marshal(map[string]any{"id": "as-notbot-1", "channel_id": channelID, "bot_id": otherID, "op": "get"})
	if v := decode(do(p, personID, http.MethodPost, "/v2/agent-settings?wait=0", string(b))); v.code != http.StatusForbidden || v.str("reason") != "not_bot" {
		t.Fatalf("not a bot: %d %s", v.code, v.raw)
	}
	for _, bad := range []string{`{"id":"as-bad-1","channel_id":"x","bot_id":"` + botID + `","op":"get"}`,
		`{"id":"as-bad-2","channel_id":"` + channelID + `","bot_id":"` + botID + `","op":"Get Now"}`,
		`{"id":"as-bad-3","channel_id":"` + channelID + `","bot_id":"` + botID + `","op":"set","args":[1]}`} {
		if v := decode(do(p, personID, http.MethodPost, "/v2/agent-settings?wait=0", bad)); v.code != http.StatusBadRequest {
			t.Fatalf("bad request %s: %d %s", bad, v.code, v.raw)
		}
	}
}

func TestAgentSettingsRoundTrip(t *testing.T) {
	p, api := settingsPlugin()
	api.channelNames = map[string]string{channelID: botID + "__" + personID}
	poll(p, "worker-settings1", 0, "0")
	done := make(chan *responseView, 1)
	go func() {
		done <- agentSettings(p, personID, "as-set-1", "set", map[string]any{
			"setting": "agent.model", "value": map[string]any{"provider": "custom:cloudru", "model": "GigaChat/GigaChat-4-708B-A41"}, "scope": "default"})
	}()
	var call map[string]any
	for range 40 {
		if calls := callsOf(poll(p, "worker-settings1", 4, "0.2")); len(calls) > 0 {
			call = calls[0]
			break
		}
	}
	if call == nil {
		t.Fatalf("the worker got no call")
	}
	if call["kind"] != kindAgentSettings || call["name"] != "set" || call["user_id"] != personID || call["channel_id"] != channelID {
		t.Fatalf("call: %+v", call)
	}
	request, _ := call["request"].(map[string]any)
	args, _ := request["args"].(map[string]any)
	value, _ := args["value"].(map[string]any)
	from, _ := request["from"].(map[string]any)
	if request["op"] != "set" || args["setting"] != "agent.model" || value["provider"] != "custom:cloudru" || from["id"] != personID {
		t.Fatalf("request: %+v", request)
	}
	answer := map[string]any{"ok": true, "setting": "agent.model", "scope": "default",
		"value":    map[string]any{"provider": "custom:cloudru", "model": "GigaChat/GigaChat-4-708B-A41"},
		"previous": map[string]any{"provider": "openai-codex", "model": "gpt-6.2-sol"}}
	if code := postCallResult(p, call["id"].(string), "worker-settings1", answer); code != http.StatusOK && code != http.StatusNoContent {
		t.Fatalf("result: %d", code)
	}
	v := <-done
	result, _ := v.body["result"].(map[string]any)
	previous, _ := result["previous"].(map[string]any)
	if v.code != http.StatusOK || v.str("state") != callDone || result["ok"] != true || previous["model"] != "gpt-6.2-sol" {
		t.Fatalf("answer: %d %s", v.code, v.raw)
	}
	// The same id again answers the stored result and runs nothing.
	again := agentSettings(p, personID, "as-set-1", "set", map[string]any{"setting": "agent.model"})
	if again.code != http.StatusOK || again.body["duplicate"] != true {
		t.Fatalf("again: %d %s", again.code, again.raw)
	}
	if calls := callsOf(poll(p, "worker-settings1", 4, "0")); len(calls) != 0 {
		t.Fatalf("a duplicate ran again: %+v", calls)
	}
	// Somebody else cannot read it, the person and the bot can.
	if code := do(p, otherID, http.MethodGet, "/v2/agent-settings/as-set-1", "").Code; code != http.StatusNotFound {
		t.Fatalf("another person read it: %d", code)
	}
	if got := decode(do(p, personID, http.MethodGet, "/v2/agent-settings/as-set-1", "")); got.code != http.StatusOK {
		t.Fatalf("the person's read: %d %s", got.code, got.raw)
	}
	// Another person cannot take the id.
	b, _ := json.Marshal(map[string]any{"id": "as-set-1", "channel_id": channelID, "bot_id": botID, "op": "get"})
	if code := do(p, otherID, http.MethodPost, "/v2/agent-settings?wait=0", string(b)).Code; code != http.StatusConflict {
		t.Fatalf("id reuse: %d", code)
	}
}

func TestAgentSettingsUnclaimedEndsAgentUnavailable(t *testing.T) {
	p, _ := settingsPlugin()
	// A worker polled a moment ago (online) but never claims: the claim window ends it.
	poll(p, "worker-settings1", 0, "0")
	v := agentSettings(p, personID, "as-unclaimed-1", "get", nil)
	if v.code != http.StatusOK || v.str("state") != callExpired || v.str("error") != "agent_unavailable" {
		t.Fatalf("unclaimed: %d %s", v.code, v.raw)
	}
}
