package main

import (
	"encoding/json"
	"net/http"
	"testing"
	"time"
)

func TestSettingsResultBoundToOwnerBotAndOperation(t *testing.T) {
	p, _ := settingsPlugin()
	id := "profile-private-1"
	now := p.clock().UnixMilli()
	rec := &appCallRecord{ID: id, User: personID, Bot: botID, Channel: channelID, Kind: kindAgentSettings, Name: "memory", State: callPending, Created: now, ClaimBy: now + 10000, Deadline: now + 45000}
	payload := map[string]any{"kind": rec.Kind, "op": rec.Name, "channel_id": rec.Channel, "from": map[string]string{"id": personID}}
	if stored, err := p.enqueueCall(rec, payload); !stored || err != nil {
		t.Fatal("enqueue")
	}
	if err := p.updateIDList(callIndexKey(otherID), time.Minute, func(ids []string) []string { return append(ids, id) }); err != nil {
		t.Fatal(err)
	}
	if got := p.claimCalls(otherID, "stale-worker", 1); len(got) != 0 {
		t.Fatal("wrong bot received work")
	}
	if got := p.claimCalls(botID, "worker-settings1", 1); len(got) != 1 {
		t.Fatal("correct poller could not claim")
	}
	if code := postCallResult(p, id, "worker-settings1", map[string]any{"ok": true, "groups": []string{"private notes"}}); code != 200 && code != 204 {
		t.Fatal(code)
	}
	for _, pair := range [][3]string{{channelID, botID, "skills"}, {channelID, otherID, "memory"}, {otherID, botID, "memory"}} {
		body, _ := json.Marshal(map[string]string{"id": id, "channel_id": pair[0], "bot_id": pair[1], "op": pair[2]})
		if w := do(p, personID, "POST", "/v2/agent-settings", string(body)); w.Code != 409 && w.Code != 403 {
			t.Fatalf("invalid settings retry status %d", w.Code)
		}
	}
	if r := agentSettings(p, otherID, id, "memory", nil); r.code != http.StatusConflict && r.code != http.StatusForbidden {
		t.Fatal("other person replay")
	}
	if w := do(p, personID, "GET", "/v2/app-calls/"+id, ""); w.Code != 404 {
		t.Fatal("private answer escaped via app calls")
	}
	if w := do(p, personID, "GET", "/v2/widget-queries/"+id, ""); w.Code != 404 {
		t.Fatal("private answer escaped via widget query")
	}
	if w := do(p, personID, "GET", "/v2/agent-settings/"+id, ""); w.Code != 200 {
		t.Fatal(w.Code)
	}
	if r := agentSettings(p, personID, id, "memory", nil); r.code != 200 || r.body["duplicate"] != true {
		t.Fatal("same owner cannot retry")
	}
}
func TestSettingsCannotPublishAgainstReservedPayload(t *testing.T) {
	p, _ := settingsPlugin()
	id := "profile-reserved-1"
	if ok, err := p.kvSet(callRequestKey(id), nil, []byte("{}"), time.Minute); !ok || err != nil {
		t.Fatal(err)
	}
	r := &appCallRecord{ID: id, Kind: kindAgentSettings, Name: "memory", Bot: botID, User: personID, Channel: channelID, Deadline: p.clock().Add(time.Minute).UnixMilli()}
	if ok, err := p.enqueueCall(r, map[string]any{"op": "memory"}); ok || err != nil {
		t.Fatal("metadata must not be published")
	}
	if existing, _, _ := p.readCall(id); existing != nil {
		t.Fatal("metadata attached to stale payload")
	}
	for _, k := range []string{"op", "channel_id", "kind", "from"} {
		body := map[string]any{"op": "memory", "channel_id": channelID, "kind": kindAgentSettings, "from": map[string]string{"id": personID}}
		delete(body, k)
		b, _ := json.Marshal(body)
		if validSettingsPayload(r, b) {
			t.Fatalf("missing %s accepted", k)
		}
	}
}
