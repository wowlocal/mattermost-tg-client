package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/mattermost/mattermost/server/public/plugin"
)

// fromPlugin is a request as PluginHTTP delivers it: Mattermost-Plugin-ID set, no session, no user, no address.
func fromPlugin(p *Plugin, caller, method, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	if caller != "" {
		r.Header.Set("Mattermost-Plugin-ID", caller)
	}
	w := httptest.NewRecorder()
	p.ServeHTTP(&plugin.Context{RequestId: "r1"}, w, r)
	return w
}

func livePushBody(token string, priority int) string {
	b, _ := json.Marshal(map[string]any{
		"environment": "sandbox", "token": token, "topic": "com.example.relay.push-type.liveactivity",
		"push_type": "liveactivity", "priority": priority, "expiration": 0, "collapse_id": "",
		"payload": map[string]any{"aps": map[string]any{"timestamp": 1800000000, "event": "update", "content-state": map[string]any{"s": "working"}}},
	})
	return string(b)
}

func TestPluginPushReachesAPNs(t *testing.T) {
	h := newHarness(t)
	apns, server := newFakeAPNs(t)
	key := h.enableVoIP(t, server)
	token := strings.Repeat("cd", 32)

	w := fromPlugin(h.p, "org.relaychat.browser", "GET", "/apns/status", "")
	expectStatus(t, w, http.StatusOK)
	if !strings.Contains(w.Body.String(), `"configured":true`) || !strings.Contains(w.Body.String(), `"liveactivity"`) {
		t.Fatalf("status %s", w.Body)
	}
	w = fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", livePushBody(strings.ToUpper(token), 5))
	expectStatus(t, w, http.StatusOK)
	if !strings.Contains(w.Body.String(), `"status":200`) {
		t.Fatalf("send %s", w.Body)
	}
	requests := apns.list()
	if len(requests) != 1 {
		t.Fatalf("expected one push, got %d", len(requests))
	}
	r := requests[0]
	if r.proto != 2 || r.path != "/3/device/"+token {
		t.Fatalf("HTTP/%d %s", r.proto, r.path)
	}
	for name, want := range map[string]string{
		"apns-push-type": "liveactivity", "apns-topic": "com.example.relay.push-type.liveactivity",
		"apns-priority": "5", "apns-expiration": "0", "apns-collapse-id": "",
	} {
		if got := r.header.Get(name); got != want {
			t.Fatalf("%s is %q, want %q", name, got, want)
		}
	}
	verifyProviderToken(t, r.header.Get("authorization"), &key.PublicKey)
	var payload map[string]any
	if json.Unmarshal(r.body, &payload) != nil || payload["aps"].(map[string]any)["event"] != "update" {
		t.Fatalf("payload %s", r.body)
	}

	// APNs' refusal comes back as it is (the browser plugin drops dead registrations).
	apns.mu.Lock()
	apns.status[token], apns.reason[token] = http.StatusGone, "Unregistered"
	apns.mu.Unlock()
	w = fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", livePushBody(token, 10))
	if !strings.Contains(w.Body.String(), `"status":410`) || !strings.Contains(w.Body.String(), `"Unregistered"`) {
		t.Fatalf("refusal %s", w.Body)
	}
	if got := apns.list()[1].header.Get("apns-priority"); got != "10" {
		t.Fatalf("priority %s", got)
	}
}

func TestPluginPushRefusesOthers(t *testing.T) {
	h := newHarness(t)
	apns, server := newFakeAPNs(t)
	h.enableVoIP(t, server)
	token := strings.Repeat("cd", 32)
	body := livePushBody(token, 5)
	// A Live Activity token is 128 bytes: accepted (the fake APNs answers 200); 257 bytes is not a token.
	long := strings.Repeat("ef", 128)
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", livePushBody(long, 5)), http.StatusOK)
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", livePushBody(strings.Repeat("ef", 257), 5)), http.StatusBadRequest)
	if n := len(apns.list()); n != 1 || apns.list()[0].path != "/3/device/"+long {
		t.Fatalf("long token: %d pushes", n)
	}
	apns.mu.Lock()
	apns.requests = nil
	apns.mu.Unlock()

	// A person's request (a session and a user), even with the header a plugin would carry.
	r := httptest.NewRequest("POST", "/apns/send", strings.NewReader(body))
	r.Header.Set("Mattermost-Plugin-ID", "org.relaychat.browser")
	r.Header.Set("Mattermost-User-Id", h.user("mallory"))
	w := httptest.NewRecorder()
	h.p.ServeHTTP(&plugin.Context{SessionId: "s1"}, w, r)
	expectStatus(t, w, http.StatusForbidden)
	// A request from outside without a session still has a client address.
	r = httptest.NewRequest("POST", "/apns/send", strings.NewReader(body))
	r.Header.Set("Mattermost-Plugin-ID", "org.relaychat.browser")
	w = httptest.NewRecorder()
	h.p.ServeHTTP(&plugin.Context{IPAddress: "203.0.113.7"}, w, r)
	expectStatus(t, w, http.StatusForbidden)
	// Another plugin, or none.
	expectStatus(t, fromPlugin(h.p, "com.example.other", "POST", "/apns/send", body), http.StatusForbidden)
	expectStatus(t, fromPlugin(h.p, "", "POST", "/apns/send", body), http.StatusForbidden)
	// The browser plugin may not send VoIP pushes, nor to a topic of another kind, nor oversized payloads.
	voip := strings.Replace(body, `"liveactivity"`, `"voip"`, 1)
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", voip), http.StatusForbidden)
	topic := strings.Replace(body, ".push-type.liveactivity", ".voip", 1)
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", topic), http.StatusBadRequest)
	priority := strings.Replace(body, `"priority":5`, `"priority":7`, 1)
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", priority), http.StatusBadRequest)
	big := strings.Replace(body, `"s":"working"`, `"s":"`+strings.Repeat("x", 5000)+`"`, 1)
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", big), http.StatusBadRequest)
	badToken := strings.Replace(body, token, "zz"+token[2:], 1)
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", badToken), http.StatusBadRequest)
	if n := len(apns.list()); n != 0 {
		t.Fatalf("%d pushes went out", n)
	}
}

func TestPluginPushWithoutKey(t *testing.T) {
	h := newHarness(t)
	w := fromPlugin(h.p, "org.relaychat.browser", "GET", "/apns/status", "")
	expectStatus(t, w, http.StatusOK)
	if !strings.Contains(w.Body.String(), `"configured":false`) {
		t.Fatalf("status %s", w.Body)
	}
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", livePushBody(strings.Repeat("cd", 32), 5)), http.StatusServiceUnavailable)
	// The routes answer without LiveKit too (they never take the call lock's ready check).
	h.p.config.LiveKitAPISecret = ""
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "GET", "/apns/status", ""), http.StatusOK)
}

// Home Screen widget pushes (relay-calls 0.4.0; docs/relay-home-widgets.md, review decision 6): the browser plugin may
// send apns-push-type widgets to `<app bundle id>.push-type.widgets`, with a collapse id and a short expiration.
func TestPluginWidgetPushReachesAPNs(t *testing.T) {
	h := newHarness(t)
	apns, server := newFakeAPNs(t)
	h.enableVoIP(t, server)
	token := strings.Repeat("ab", 32)
	body := func(topic, pushType string) string {
		b, _ := json.Marshal(map[string]any{
			"environment": "production", "token": token, "topic": topic, "push_type": pushType, "priority": 10,
			"expiration": 1800003600, "collapse_id": "relay-home", "payload": map[string]any{"aps": map[string]any{"content-changed": true}},
		})
		return string(b)
	}
	w := fromPlugin(h.p, "org.relaychat.browser", "GET", "/apns/status", "")
	if !strings.Contains(w.Body.String(), `"push_types":["liveactivity","widgets"]`) {
		t.Fatalf("status %s", w.Body)
	}
	w = fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", body("org.relaychat.Relay.push-type.widgets", "widgets"))
	expectStatus(t, w, http.StatusOK)
	requests := apns.list()
	if len(requests) != 1 {
		t.Fatalf("expected one push, got %d", len(requests))
	}
	r := requests[0]
	for name, want := range map[string]string{
		"apns-push-type": "widgets", "apns-topic": "org.relaychat.Relay.push-type.widgets", "apns-priority": "10",
		"apns-expiration": "1800003600", "apns-collapse-id": "relay-home",
	} {
		if got := r.header.Get(name); got != want {
			t.Fatalf("%s is %q, want %q", name, got, want)
		}
	}
	if string(r.body) != `{"aps":{"content-changed":true}}` {
		t.Fatalf("payload %s", r.body)
	}
	// The topic must match the type; other types stay refused.
	for _, c := range []struct{ topic, pushType string }{
		{"org.relaychat.Relay.push-type.liveactivity", "widgets"},
		{"org.relaychat.Relay.push-type.widgets", "liveactivity"},
		{"org.relaychat.Relay", "widgets"},
		{"bad bundle.push-type.widgets", "widgets"},
	} {
		expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", body(c.topic, c.pushType)), http.StatusBadRequest)
	}
	expectStatus(t, fromPlugin(h.p, "org.relaychat.browser", "POST", "/apns/send", body("org.relaychat.Relay.push-type.complication", "complication")), http.StatusForbidden)
	if n := len(apns.list()); n != 1 {
		t.Fatalf("%d pushes went out", n)
	}
}
