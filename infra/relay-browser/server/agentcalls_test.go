package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"
)

// An app's calls to its bot (agentcalls.go): offline at once, single claim, results, into, tells, cancel, rate
// limits, goodbye, and the presence wake.

func agentPlugin(t *testing.T) (*Plugin, *fakeAPI, string) {
	t.Helper()
	api := onlineAPI()
	p := newV2(api)
	p.callClaim = 300 * time.Millisecond
	app := createApp(t, p, "Repo board", "")
	return p, api, app["id"].(string)
}

func appCall(p *Plugin, id, app, kind string, extra map[string]any) *responseView {
	body := map[string]any{"id": id, "app_id": app, "kind": kind}
	for k, v := range extra {
		body[k] = v
	}
	b, _ := json.Marshal(body)
	return decode(do(p, personID, http.MethodPost, "/v2/app-calls?wait=0.3", string(b)))
}

func poll(p *Plugin, worker string, max int, wait string) *responseView {
	return decode(do(p, botID, http.MethodGet, fmt.Sprintf("/v2/app-calls/next?worker=%s&max=%d&wait=%s", worker, max, wait), ""))
}

func callsOf(v *responseView) []map[string]any {
	out := []map[string]any{}
	list, _ := v.body["calls"].([]any)
	for _, c := range list {
		out = append(out, c.(map[string]any))
	}
	return out
}

func postCallResult(p *Plugin, id, worker string, result map[string]any) int {
	b, _ := json.Marshal(result)
	return do(p, botID, http.MethodPost, "/v2/app-calls/"+id+"/result?worker="+worker, string(b)).Code
}

func TestAppCallRefusedAtOnceWithoutWorker(t *testing.T) {
	p, _, app := agentPlugin(t)
	started := time.Now()
	v := appCall(p, "call-offline-1", app, "call", map[string]any{"name": "mcp__github__list_issues", "args": map[string]any{"repo": "x"}})
	if v.code != http.StatusServiceUnavailable || v.str("error") != "agent_unavailable" {
		t.Fatalf("offline call: %d %s", v.code, v.raw)
	}
	if time.Since(started) > 100*time.Millisecond {
		t.Fatalf("offline refusal took %v; it must be at once", time.Since(started))
	}
	status := decode(do(p, personID, http.MethodGet, "/v2/app-calls/status?app_id="+app, ""))
	if status.str("agent") != "offline" {
		t.Fatalf("status %s", status.raw)
	}
	// Nothing was stored: the id is free.
	if rec, _, _ := p.readCall("call-offline-1"); rec != nil {
		t.Fatalf("an offline call was stored: %+v", rec)
	}
}

func TestAppCallSingleClaimAndResult(t *testing.T) {
	p, _, app := agentPlugin(t)
	// Two workers (an old and a new plugin instance overlapping a reload) poll at once.
	poll(p, "worker-aaaaaaaa", 0, "0")
	type got struct {
		worker string
		calls  []map[string]any
	}
	results := make(chan got, 2)
	var wg sync.WaitGroup
	for _, w := range []string{"worker-aaaaaaaa", "worker-bbbbbbbb"} {
		wg.Add(1)
		go func(w string) {
			defer wg.Done()
			results <- got{w, callsOf(poll(p, w, 4, "0.4"))}
		}(w)
	}
	time.Sleep(50 * time.Millisecond)
	done := make(chan *responseView, 1)
	go func() {
		done <- appCall(p, "call-claim-1", app, "call", map[string]any{"name": "web_search", "args": map[string]any{"query": "relay"}})
	}()
	wg.Wait()
	close(results)
	claimedBy := ""
	for r := range results {
		if len(r.calls) == 1 {
			if claimedBy != "" {
				t.Fatalf("claimed twice: %s and %s", claimedBy, r.worker)
			}
			claimedBy = r.worker
			c := r.calls[0]
			req, _ := c["request"].(map[string]any)
			if c["id"] != "call-claim-1" || c["kind"] != "call" || c["name"] != "web_search" || req["name"] != "web_search" || c["app"] != app || c["user_id"] != personID || c["channel_id"] != channelID || c["app_name"] != "Repo board" {
				t.Fatalf("claimed call %v", c)
			}
		} else if len(r.calls) != 0 {
			t.Fatalf("worker %s got %d calls", r.worker, len(r.calls))
		}
	}
	if claimedBy == "" {
		t.Fatal("no worker claimed the call")
	}
	other := "worker-aaaaaaaa"
	if claimedBy == other {
		other = "worker-bbbbbbbb"
	}
	if code := postCallResult(p, "call-claim-1", other, map[string]any{"ok": true, "value": 1}); code != http.StatusConflict {
		t.Fatalf("a result from the other worker: %d", code)
	}
	if code := postCallResult(p, "call-claim-1", claimedBy, map[string]any{"ok": true, "value": map[string]any{"n": 3}}); code != http.StatusNoContent {
		t.Fatalf("result: %d", code)
	}
	first := <-done
	if first.code == http.StatusAccepted {
		first = decode(do(p, personID, http.MethodGet, "/v2/app-calls/call-claim-1?wait=0.3", ""))
	}
	result, _ := first.body["result"].(map[string]any)
	if first.code != http.StatusOK || first.str("state") != "done" || result["ok"] != true {
		t.Fatalf("device answer %d %s", first.code, first.raw)
	}
	// The same id again (a retry): the stored answer, never a second run.
	again := appCall(p, "call-claim-1", app, "call", map[string]any{"name": "web_search"})
	if again.code != http.StatusOK || again.body["duplicate"] != true {
		t.Fatalf("retry %d %s", again.code, again.raw)
	}
	if calls := callsOf(poll(p, claimedBy, 4, "0")); len(calls) != 0 {
		t.Fatalf("the call was handed out again: %v", calls)
	}
}

func TestAppCallIntoWritesAppData(t *testing.T) {
	p, api, app := agentPlugin(t)
	poll(p, "worker-aaaaaaaa", 0, "0")
	go func() {
		time.Sleep(30 * time.Millisecond)
		calls := callsOf(poll(p, "worker-aaaaaaaa", 1, "0.3"))
		if len(calls) == 1 {
			postCallResult(p, calls[0]["id"].(string), "worker-aaaaaaaa", map[string]any{"ok": true, "value": map[string]any{"summary": "two PRs"}})
		}
	}()
	v := appCall(p, "call-into-1", app, "ask", map[string]any{"text": "summarise", "data": []int{1, 2}, "into": "summary",
		"schema": map[string]any{"type": "object"}})
	if v.code == http.StatusAccepted {
		v = decode(do(p, personID, http.MethodGet, "/v2/app-calls/call-into-1?wait=0.4", ""))
	}
	into, _ := v.body["into"].(map[string]any)
	if v.code != http.StatusOK || into["written"] != true || into["key"] != "summary" {
		t.Fatalf("ask with into: %d %s", v.code, v.raw)
	}
	data := decode(do(p, personID, http.MethodGet, "/v1/apps/"+app+"/data", ""))
	items, _ := data.body["items"].(map[string]any)
	item, _ := items["summary"].(map[string]any)
	value, _ := item["value"].(map[string]any)
	if value["summary"] != "two PRs" {
		t.Fatalf("data %s", data.raw)
	}
	sawData := false
	api.mu.Lock()
	for i, e := range api.events {
		if strings.HasPrefix(e, "app_changed>") && api.payloads[i]["kind"] == "data" {
			sawData = true
		}
	}
	api.mu.Unlock()
	if !sawData {
		t.Fatal("no app_changed data event for into")
	}
}

func TestAppCallUnclaimedEndsAgentUnavailable(t *testing.T) {
	p, _, app := agentPlugin(t)
	poll(p, "worker-aaaaaaaa", 0, "0") // online, but nobody claims
	v := appCall(p, "call-unclaimed-1", app, "tools", nil)
	if v.code == http.StatusAccepted {
		v = decode(do(p, personID, http.MethodGet, "/v2/app-calls/call-unclaimed-1?wait=0.4", ""))
	}
	if v.code != http.StatusOK || v.str("error") != "agent_unavailable" || v.str("reason") != "no_worker" {
		t.Fatalf("unclaimed: %d %s", v.code, v.raw)
	}
}

func TestAppTellWaitsForTheWorkerAndIsNotDuplicated(t *testing.T) {
	p, _, app := agentPlugin(t)
	// No worker: a tell is kept (24 h).
	v := appCall(p, "tell-1-aaaaaaaa", app, "tell", map[string]any{"event": "glass_logged", "data": map[string]any{"n": 1}, "sent_at": 1})
	if v.code != http.StatusAccepted || v.str("state") != "pending" {
		t.Fatalf("tell: %d %s", v.code, v.raw)
	}
	// The outbox replays it after a relaunch: the same id is not stored twice.
	again := appCall(p, "tell-1-aaaaaaaa", app, "tell", map[string]any{"event": "glass_logged"})
	if again.code != http.StatusAccepted || again.body["duplicate"] != true {
		t.Fatalf("replayed tell: %d %s", again.code, again.raw)
	}
	time.Sleep(400 * time.Millisecond) // past the claim window: a tell does not expire with it
	calls := callsOf(poll(p, "worker-aaaaaaaa", 4, "0"))
	if len(calls) != 1 || calls[0]["kind"] != "tell" || calls[0]["name"] != "glass_logged" {
		t.Fatalf("tells claimed: %v", calls)
	}
	req, _ := calls[0]["request"].(map[string]any)
	if data, _ := req["data"].(map[string]any); data["n"] != float64(1) || req["sent_at"] != float64(1) {
		t.Fatalf("tell request %v", req)
	}
	if code := postCallResult(p, "tell-1-aaaaaaaa", "worker-aaaaaaaa", map[string]any{"ok": true, "injected": true}); code != http.StatusNoContent {
		t.Fatalf("tell result %d", code)
	}
}

func TestAppCallCancelBeforeClaim(t *testing.T) {
	p, _, app := agentPlugin(t)
	p.callClaim = 2 * time.Second
	poll(p, "worker-aaaaaaaa", 0, "0")
	v := appCall(p, "call-cancel-1", app, "call", map[string]any{"name": "web_search"})
	if v.code != http.StatusAccepted {
		t.Fatalf("call %d %s", v.code, v.raw)
	}
	c := decode(do(p, personID, http.MethodPost, "/v2/app-calls/call-cancel-1/cancel", ""))
	if c.str("outcome") != "cancelled_before_run" {
		t.Fatalf("cancel %s", c.raw)
	}
	if calls := callsOf(poll(p, "worker-aaaaaaaa", 4, "0")); len(calls) != 0 {
		t.Fatalf("a cancelled call was handed out: %v", calls)
	}
	// Only the person cancels; another person's cancel finds nothing.
	if w := do(p, otherID, http.MethodPost, "/v2/app-calls/call-cancel-1/cancel", ""); w.Code != http.StatusNotFound {
		t.Fatalf("other's cancel %d", w.Code)
	}
}

func TestAppCallOnlyThePersonsApp(t *testing.T) {
	p, _, app := agentPlugin(t)
	poll(p, "worker-aaaaaaaa", 0, "0")
	b, _ := json.Marshal(map[string]any{"id": "call-other-1", "app_id": app, "kind": "tools"})
	if w := do(p, otherID, http.MethodPost, "/v2/app-calls", string(b)); w.Code != http.StatusNotFound {
		t.Fatalf("another person's call on the app: %d %s", w.Code, w.Body.String())
	}
	if v := appCall(p, "call-bad-1", app, "call", map[string]any{"name": "rm -rf"}); v.code != http.StatusBadRequest {
		t.Fatalf("bad name: %d", v.code)
	}
	if v := appCall(p, "call-bad-2", app, "ask", map[string]any{"text": "x", "into": "../x"}); v.code != http.StatusBadRequest {
		t.Fatalf("bad into: %d", v.code)
	}
}

func TestAppCallRateLimit(t *testing.T) {
	p, _, app := agentPlugin(t)
	old := appCallLimits[kindAsk]
	appCallLimits[kindAsk] = 3
	defer func() { appCallLimits[kindAsk] = old }()
	poll(p, "worker-aaaaaaaa", 0, "0")
	limited := 0
	for i := range 5 {
		b, _ := json.Marshal(map[string]any{"id": fmt.Sprintf("ask-rate-%d-aaaa", i), "app_id": app, "kind": "ask", "text": "x"})
		w := do(p, personID, http.MethodPost, "/v2/app-calls?wait=0", string(b))
		if w.Code == http.StatusTooManyRequests {
			limited++
		}
	}
	if limited != 2 {
		t.Fatalf("limited %d of 5 with a budget of 3", limited)
	}
}

func TestPollerGoodbyeIsOfflineAtOnce(t *testing.T) {
	p, _, app := agentPlugin(t)
	// A poll in flight while the worker says goodbye: its end must not stamp the worker again.
	inflight := make(chan *responseView, 1)
	go func() { inflight <- poll(p, "worker-aaaaaaaa", 1, "0.3") }()
	time.Sleep(50 * time.Millisecond)
	if online, _ := p.agentLastSeen(botID); !online {
		t.Fatal("a waiting poll must count as online")
	}
	do(p, botID, http.MethodDelete, "/v2/app-calls/poller?worker=worker-aaaaaaaa", "")
	if online, _ := p.agentLastSeen(botID); online {
		t.Fatal("online after goodbye")
	}
	<-inflight
	if online, _ := p.agentLastSeen(botID); online {
		t.Fatal("the end of the in-flight poll stamped the gone worker again")
	}
	if v := appCall(p, "call-gone-1", app, "tools", nil); v.str("error") != "agent_unavailable" {
		t.Fatalf("call after goodbye: %d %s", v.code, v.raw)
	}
	if v := poll(p, "worker-aaaaaaaa", 1, "0"); v.code != http.StatusGone {
		t.Fatalf("a gone worker polls again: %d", v.code)
	}
	// A new worker (the plugin enabled again) is online at once.
	poll(p, "worker-cccccccc", 0, "0")
	if online, _ := p.agentLastSeen(botID); !online {
		t.Fatal("a new worker is not online")
	}
}

func TestPollerFreshness(t *testing.T) {
	p, _, _ := agentPlugin(t)
	now := time.Now()
	p.now = func() time.Time { return now }
	poll(p, "worker-aaaaaaaa", 0, "0")
	now = now.Add(pollerFresh - time.Second)
	if online, _ := p.agentLastSeen(botID); !online {
		t.Fatal("offline within the freshness window")
	}
	now = now.Add(2 * time.Second)
	if online, ago := p.agentLastSeen(botID); online || ago < int64(pollerFresh/time.Millisecond) {
		t.Fatalf("online %v %d ms after the last poll", online, ago)
	}
}

func TestPresenceWake(t *testing.T) {
	p, _, _ := agentPlugin(t)
	b, _ := json.Marshal(map[string]any{"user_id": personID, "channel_id": channelID})
	created := decode(do(p, botID, http.MethodPost, "/v2/wakes", string(b)))
	id := created.str("id")
	if created.code != http.StatusCreated || id == "" {
		t.Fatalf("wake %d %s", created.code, created.raw)
	}
	if again := decode(do(p, botID, http.MethodPost, "/v2/wakes", string(b))); again.str("id") != id || again.body["duplicate"] != true {
		t.Fatalf("second wake %s", again.raw)
	}
	waiting := decode(do(p, botID, http.MethodGet, "/v2/wakes/"+id+"?wait=0.1", ""))
	if waiting.code != http.StatusAccepted || waiting.str("state") != "waiting" {
		t.Fatalf("waiting %d %s", waiting.code, waiting.raw)
	}
	// Another person's Relay settles nothing.
	decode(do(p, otherID, http.MethodPost, "/v2/presence", `{"device_id":"ios-other"}`))
	if still := decode(do(p, botID, http.MethodGet, "/v2/wakes/"+id, "")); still.str("state") != "waiting" {
		t.Fatalf("settled by another person: %s", still.raw)
	}
	woken := make(chan *responseView, 1)
	go func() { woken <- decode(do(p, botID, http.MethodGet, "/v2/wakes/"+id+"?wait=0.4", "")) }()
	time.Sleep(50 * time.Millisecond)
	started := time.Now()
	pres := decode(do(p, personID, http.MethodPost, "/v2/presence", `{"device_id":"ios-test-device"}`))
	if settled, _ := pres.body["settled"].([]any); len(settled) != 1 || settled[0] != id {
		t.Fatalf("presence %s", pres.raw)
	}
	got := <-woken
	if got.code != http.StatusOK || got.str("state") != "present" || got.str("device") != "ios-test-device" {
		t.Fatalf("woken %d %s", got.code, got.raw)
	}
	if time.Since(started) > 200*time.Millisecond {
		t.Fatalf("the watcher learned it after %v", time.Since(started))
	}
	// Once settled, a new wake can be registered.
	if next := decode(do(p, botID, http.MethodPost, "/v2/wakes", string(b))); next.str("id") == id {
		t.Fatal("a settled wake was answered again")
	}
	// Someone else's wake is not readable.
	if w := do(p, otherID, http.MethodGet, "/v2/wakes/"+id, ""); w.Code != http.StatusNotFound {
		t.Fatalf("other reads the wake: %d", w.Code)
	}
}
