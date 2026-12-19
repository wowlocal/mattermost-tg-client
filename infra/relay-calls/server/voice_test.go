package main

import (
	"encoding/json"
	"net/http"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

// bot adds an active bot user.
func (h *harness) bot(name string) string {
	id := h.user(name)
	h.api.mu.Lock()
	h.api.users[id].IsBot = true
	h.api.mu.Unlock()
	return id
}

func (h *harness) setVoiceBots(t *testing.T, setting string) {
	t.Helper()
	h.api.mu.Lock()
	h.api.settings.VoiceBots = setting
	h.api.mu.Unlock()
	if err := h.p.OnConfigurationChange(); err != nil {
		t.Fatal(err)
	}
}

func TestVoiceBotIsRingedAndAnswersAsAgent(t *testing.T) {
	h := newHarness(t)
	alice := h.user("alice")
	agent := h.bot("vitalik")
	other := h.bot("helper")
	h.setVoiceBots(t, "@vitalik, nosuchuser "+alice)
	cfg := map[string]any{}
	if err := json.Unmarshal(invoke(h.p, alice, "GET", "/config", "").Body.Bytes(), &cfg); err != nil {
		t.Fatal(err)
	}
	if bots, _ := cfg["voice_bots"].([]any); len(bots) != 1 || bots[0] != agent {
		t.Fatalf("voice_bots %v: only the named bot, never a person or an unknown name", cfg["voice_bots"])
	}

	// Another bot stays uncallable.
	expectStatus(t, invoke(h.p, alice, "POST", ringPath(h.channel("D", alice, other)), `{"device_id":"a1"}`), http.StatusBadRequest)

	channel := h.channel("D", alice, agent)
	call := decodeJoin(t, invoke(h.p, alice, "POST", ringPath(channel), `{"device_id":"a1"}`)).Call
	if call.State != stateRinging || call.Invitees[agent] != inviteeRinging {
		t.Fatalf("the voice bot does not ring: %+v", call)
	}
	if incoming := h.api.eventsNamed("incoming"); len(incoming) != 1 || incoming[0].userID != agent {
		t.Fatalf("incoming went to %+v", incoming)
	}
	expectStatus(t, invoke(h.p, agent, "POST", callPath(call.ID, "received"), `{"device_id":"agent"}`), http.StatusNoContent)
	accept := decodeJoin(t, invoke(h.p, agent, "POST", callPath(call.ID, "accept"), `{"device_id":"agent"}`))
	if accept.Call.State != stateActive || tokenClaims(t, accept.Token)["sub"] != agent+":agent" {
		t.Fatalf("the agent did not answer as <bot>:agent: %+v", accept.Call)
	}
	h.connect(t, call.Room, alice+":a1")
	h.connect(t, call.Room, agent+":agent")
	if removed := h.lk.removedIdentities(); len(removed) != 0 {
		t.Fatalf("the agent was removed from the room: %v", removed)
	}

	// A second person calls the same agent at the same time: not busy.
	bob := h.user("bob")
	second := decodeJoin(t, invoke(h.p, bob, "POST", ringPath(h.channel("D", bob, agent)), `{"device_id":"b1"}`)).Call
	if second.State != stateRinging || second.Invitees[agent] != inviteeRinging {
		t.Fatalf("a voice bot in one call must still ring for another: %+v", second)
	}

	// The agent hangs up: the direct call ends for both and gets its record.
	expectStatus(t, invoke(h.p, agent, "POST", callPath(call.ID, "hangup"), `{"device_id":"agent"}`), http.StatusNoContent)
	if stored := h.stored(t, call.ID); stored.State != stateEnded || stored.EndReason != reasonHangup || stored.PostID == "" {
		t.Fatalf("hangup by the agent: %+v", stored)
	}
}

func TestVoiceBotsNeverRingInGroups(t *testing.T) {
	h := newHarness(t)
	alice, bob := h.user("alice"), h.user("bob")
	agent := h.bot("vitalik")
	h.setVoiceBots(t, agent)
	call := decodeJoin(t, invoke(h.p, alice, "POST", ringPath(h.channel("G", alice, bob, agent)), `{"device_id":"a1"}`)).Call
	if _, ok := call.Invitees[agent]; ok || call.Invitees[bob] != inviteeRinging {
		t.Fatalf("a group call rang the voice bot: %+v", call.Invitees)
	}
}

func TestVoiceBotsSettingDropsDeactivatedBots(t *testing.T) {
	h := newHarness(t)
	agent := h.bot("vitalik")
	h.api.mu.Lock()
	h.api.users[agent].DeleteAt = model.GetMillis()
	h.api.mu.Unlock()
	h.setVoiceBots(t, "vitalik")
	if len(h.p.voiceBotIDs()) != 0 {
		t.Fatal("a deactivated bot stays listed")
	}
}

func TestVoiceBotCreatedLaterBecomesCallable(t *testing.T) {
	h := newHarness(t)
	alice := h.user("alice")
	h.setVoiceBots(t, "vitalik")
	if len(h.p.voiceBotIDs()) != 0 {
		t.Fatal("an unknown name resolved")
	}
	agent := h.bot("vitalik")
	h.clock.Advance(2 * time.Minute)
	call := decodeJoin(t, invoke(h.p, alice, "POST", ringPath(h.channel("D", alice, agent)), `{"device_id":"a1"}`)).Call
	if call.Invitees[agent] != inviteeRinging {
		t.Fatalf("the bot created after the setting does not ring: %+v", call.Invitees)
	}
}
