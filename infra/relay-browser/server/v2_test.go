package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	deviceA = "device-aaaaaaaa"
	deviceB = "device-bbbbbbbb"
)

func newV2(api *fakeAPI) *Plugin {
	p := newPlugin(api)
	p.ackWait = 300 * time.Millisecond
	p.maxWait = 400 * time.Millisecond
	p.poll = 50 * time.Millisecond
	return p
}

func onlineAPI() *fakeAPI {
	return &fakeAPI{members: map[string]bool{botID: true, personID: true, otherID: true}, status: model.StatusOnline}
}

func v2command(id, user, action string, timeoutMS int) string {
	b, _ := json.Marshal(map[string]any{"id": id, "user_id": user, "channel_id": channelID, "action": action,
		"args": map[string]any{"url": "https://example.com"}, "timeout_ms": timeoutMS})
	return string(b)
}

func ack(p *Plugin, id, device string) *responseView {
	return decode(do(p, personID, "POST", "/v2/commands/"+id+"/ack", `{"device_id":"`+device+`","contract_version":2}`))
}

func result(p *Plugin, id, device, body string) int {
	return do(p, personID, "POST", "/v2/commands/"+id+"/result?device_id="+device, body).Code
}

type responseView struct {
	code int
	body map[string]any
	raw  string
}

func decode(w interface {
	Result() *http.Response
}) *responseView {
	res := w.Result()
	v := &responseView{code: res.StatusCode, body: map[string]any{}}
	var sb strings.Builder
	buf := make([]byte, 4096)
	for {
		n, err := res.Body.Read(buf)
		sb.Write(buf[:n])
		if err != nil {
			break
		}
	}
	v.raw = sb.String()
	_ = json.Unmarshal([]byte(v.raw), &v.body)
	return v
}

func get(p *Plugin, actor, id, wait string) *responseView {
	return decode(do(p, actor, "GET", "/v2/commands/"+id+"?wait="+wait, ""))
}

func (v *responseView) str(key string) string {
	s, _ := v.body[key].(string)
	return s
}

func (a *fakeAPI) eventNames() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.events...)
}

func (a *fakeAPI) postMessages() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	var out []string
	for _, p := range a.posts {
		out = append(out, p.Message)
	}
	return out
}

// sent → claimed → done; the bot's POST answers 202 while it runs, then GET returns the result; the same id sent
// again is not published again.
func TestV2RoundTrip(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "11111111-aaaa-4bbb-8ccc-000000000001"
	v := decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "navigate", 5000)))
	if v.code != 202 || v.str("state") != stateSent || v.body["claimed"] != false {
		t.Fatalf("create: %d %s", v.code, v.raw)
	}
	if ev := api.eventNames(); len(ev) != 1 || ev[0] != "command>"+personID {
		t.Fatalf("events %v", ev)
	}
	api.mu.Lock()
	payload := api.payloads[0]
	api.mu.Unlock()
	if payload["id"] != id || payload["contract_version"] != contractVersion || payload["ack_by"] == nil {
		t.Fatalf("payload %v", payload)
	}
	a := ack(p, id, deviceA)
	if a.code != 200 || a.body["remaining_ms"].(float64) < 3000 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	if v := get(p, botID, id, "0"); v.code != 202 || v.str("state") != stateClaimed || v.body["claimed"] != true {
		t.Fatalf("claimed: %d %s", v.code, v.raw)
	}
	// The bot retries its call with the same id: the state, not a second command.
	v = decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "navigate", 5000)))
	if v.code != 202 || v.body["duplicate"] != true || len(api.eventNames()) != 1 {
		t.Fatalf("retry: %d %s events %v", v.code, v.raw, api.eventNames())
	}
	// A waiting GET is woken by the result at once, not at its next poll.
	done := make(chan *responseView)
	go func() { done <- get(p, botID, id, "10") }()
	time.Sleep(100 * time.Millisecond)
	if code := result(p, id, deviceA, `{"ok":true,"url":"https://example.com/"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	select {
	case v = <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("the waiting GET was not woken")
	}
	if v.code != 200 || v.str("state") != stateDone || !strings.Contains(v.raw, `"url":"https://example.com/"`) {
		t.Fatalf("done: %d %s", v.code, v.raw)
	}
	// A retry of the same result is fine; another result is not.
	if code := result(p, id, deviceA, `{"ok":true,"url":"https://example.com/"}`); code != 204 {
		t.Fatalf("same result again: %d", code)
	}
	if code := result(p, id, deviceA, `{"ok":false}`); code != 409 {
		t.Fatalf("other result: %d", code)
	}
	if ev := api.eventNames(); len(ev) != 2 || ev[1] != "resolved>"+personID {
		t.Fatalf("events %v", ev)
	}
	// Other bots cannot read it.
	if v := get(p, otherID, id, "0"); v.code != 404 {
		t.Fatalf("other bot read it: %d", v.code)
	}
}

// One device claims; a second device is refused (and drops it), cannot answer, and the first device's ack retry
// is idempotent.
func TestV2MultiDeviceClaim(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "22222222-aaaa-4bbb-8ccc-000000000002"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "snapshot", 5000)))
	if a := ack(p, id, deviceA); a.code != 200 {
		t.Fatalf("A: %d %s", a.code, a.raw)
	}
	if b := ack(p, id, deviceB); b.code != 409 || b.str("error") != "claimed_by_other_device" {
		t.Fatalf("B: %d %s", b.code, b.raw)
	}
	if a := ack(p, id, deviceA); a.code != 200 {
		t.Fatalf("A again: %d %s", a.code, a.raw)
	}
	if code := result(p, id, deviceB, `{"ok":true}`); code != 409 {
		t.Fatalf("B answered: %d", code)
	}
	if decode(do(p, otherID, "POST", "/v2/commands/"+id+"/ack", `{"device_id":"`+deviceA+`"}`)).code != 404 {
		t.Fatal("someone else acked")
	}
	if code := result(p, id, deviceA, `{"ok":true}`); code != 204 {
		t.Fatalf("A answered: %d", code)
	}
}

// No ack within the ack window: the waiting bot learns client_unavailable when the window ends; an ack after it
// is refused.
func TestV2LateAck(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "33333333-aaaa-4bbb-8ccc-000000000003"
	started := time.Now()
	v := decode(do(p, botID, "POST", "/v2/commands", v2command(id, personID, "snapshot", 5000)))
	if v.code != 200 || v.str("state") != stateExpired || v.str("error") != "client_unavailable" {
		t.Fatalf("create: %d %s", v.code, v.raw)
	}
	if took := time.Since(started); took < 300*time.Millisecond || took > 390*time.Millisecond {
		t.Fatalf("answered after %v, want the 300 ms ack window", took)
	}
	if a := ack(p, id, deviceA); a.code != 409 || a.str("error") != "expired" {
		t.Fatalf("late ack: %d %s", a.code, a.raw)
	}
	if code := result(p, id, deviceA, `{"ok":true}`); code != 409 {
		t.Fatalf("result after expiry: %d", code)
	}
}

// Expiry is judged when the ack arrives, even when nobody read the record in between.
func TestV2LateAckWithoutReaders(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "33333333-aaaa-4bbb-8ccc-000000000033"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "snapshot", 5000)))
	time.Sleep(350 * time.Millisecond)
	if a := ack(p, id, deviceA); a.code != 409 || a.str("error") != "expired" {
		t.Fatalf("late ack: %d %s", a.code, a.raw)
	}
	if ev := api.eventNames(); len(ev) != 2 || ev[1] != "resolved>"+personID {
		t.Fatalf("the expiry was not announced: %v", ev)
	}
}

// Claimed, then the deadline passes without a result: expired (timeout); a result after it is refused.
func TestV2DeadlineAfterClaim(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	p.maxWait = 3 * time.Second
	id := "44444444-aaaa-4bbb-8ccc-000000000004"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "wait", 2000)))
	if a := ack(p, id, deviceA); a.code != 200 {
		t.Fatalf("ack: %d", a.code)
	}
	started := time.Now()
	v := get(p, botID, id, "3")
	if v.code != 200 || v.str("state") != stateExpired || v.str("error") != "timeout" {
		t.Fatalf("after the deadline: %d %s", v.code, v.raw)
	}
	if took := time.Since(started); took > 2500*time.Millisecond {
		t.Fatalf("the waiter saw the deadline late (%v)", took)
	}
	if code := result(p, id, deviceA, `{"ok":true}`); code != 409 {
		t.Fatalf("late result: %d", code)
	}
}

// Cancel before any device claimed it: it never runs.
func TestV2CancelBeforeRun(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	p.ackWait = 2 * time.Second
	id := "55555555-aaaa-4bbb-8ccc-000000000005"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "navigate", 5000)))
	if v := decode(do(p, otherID, "POST", "/v2/commands/"+id+"/cancel", "")); v.code != 404 {
		t.Fatalf("someone else cancelled: %d", v.code)
	}
	v := decode(do(p, botID, "POST", "/v2/commands/"+id+"/cancel", ""))
	if v.code != 200 || v.str("outcome") != "cancelled_before_run" || v.str("state") != stateCancelled {
		t.Fatalf("cancel: %d %s", v.code, v.raw)
	}
	if a := ack(p, id, deviceA); a.code != 409 || a.str("error") != "cancelled" {
		t.Fatalf("ack after cancel: %d %s", a.code, a.raw)
	}
	if v := get(p, botID, id, "0"); v.str("state") != stateCancelled || v.str("error") != "cancelled" {
		t.Fatalf("after: %s", v.raw)
	}
	if ev := api.eventNames(); len(ev) != 2 || ev[1] != "resolved>"+personID {
		t.Fatalf("events %v", ev)
	}
	if v := decode(do(p, botID, "POST", "/v2/commands/"+id+"/cancel", "")); v.str("outcome") != "already_finished" {
		t.Fatalf("second cancel: %s", v.raw)
	}
}

// Cancel of a claimed command: the device is told, and the command ends with its result.
func TestV2CancelRunning(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "66666666-aaaa-4bbb-8ccc-000000000006"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "wait", 5000)))
	ack(p, id, deviceA)
	v := decode(do(p, botID, "POST", "/v2/commands/"+id+"/cancel", ""))
	if v.code != 200 || v.str("outcome") != "cancel_requested_running" || v.str("state") != stateClaimed {
		t.Fatalf("cancel: %d %s", v.code, v.raw)
	}
	if ev := api.eventNames(); len(ev) != 2 || ev[1] != "cancel>"+personID {
		t.Fatalf("events %v", ev)
	}
	if v := get(p, botID, id, "0"); v.body["cancel_requested"] != true {
		t.Fatalf("view: %s", v.raw)
	}
	if a := ack(p, id, deviceA); a.code != 200 || a.body["cancel_requested"] != true {
		t.Fatalf("an ack retry learns of the cancel: %d %s", a.code, a.raw)
	}
	if code := result(p, id, deviceA, `{"ok":false,"error":"cancelled","outcome":"the bot cancelled it"}`); code != 204 {
		t.Fatalf("result: %d", code)
	}
	if v := get(p, botID, id, "0"); v.str("state") != stateDone || !strings.Contains(v.raw, `"error":"cancelled"`) {
		t.Fatalf("after: %s", v.raw)
	}
}

// A new plugin instance (a restart) on the same KV carries on: the bot reads the state, the device answers.
func TestV2Restart(t *testing.T) {
	api := onlineAPI()
	first := newV2(api)
	id := "77777777-aaaa-4bbb-8ccc-000000000007"
	decode(do(first, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "snapshot", 5000)))
	ack(first, id, deviceA)

	second := newV2(api) // the plugin restarted: nothing in memory
	if v := get(second, botID, id, "0"); v.code != 202 || v.str("state") != stateClaimed {
		t.Fatalf("after restart: %d %s", v.code, v.raw)
	}
	if b := ack(second, id, deviceB); b.code != 409 {
		t.Fatalf("the claim was lost: %d", b.code)
	}
	if code := result(second, id, deviceA, `{"ok":true,"title":"Shop"}`); code != 204 {
		t.Fatalf("result after restart: %d", code)
	}
	if v := get(second, botID, id, "0"); v.str("state") != stateDone || !strings.Contains(v.raw, "Shop") {
		t.Fatalf("done after restart: %s", v.raw)
	}
	// The same id sent again to the new instance is not sent again.
	if v := decode(do(second, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "snapshot", 5000))); v.body["duplicate"] != true || v.str("state") != stateDone {
		t.Fatalf("resend after restart: %s", v.raw)
	}
	if n := strings.Count(strings.Join(api.eventNames(), ","), "command>"); n != 1 {
		t.Fatalf("published %d times", n)
	}
}

// The bot's request never waits longer than the longest wait.
func TestV2RequestsAreShort(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "88888888-aaaa-4bbb-8ccc-000000000008"
	started := time.Now()
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "wait", 60000)))
	ack(p, id, deviceA)
	v := get(p, botID, id, "999")
	if took := time.Since(started); took > time.Second || v.code != 202 {
		t.Fatalf("waited %v (%d %s)", took, v.code, v.raw)
	}
}

// A v1 client's claim: the bot is told it gets no no-late-run guarantee.
func TestV2WithV1Client(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "99999999-aaaa-4bbb-8ccc-000000000009"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "snapshot", 5000)))
	if w := do(p, personID, "POST", "/v1/commands/"+id+"/ack", ""); w.Code != 204 {
		t.Fatalf("v1 ack %d", w.Code)
	}
	v := get(p, botID, id, "0")
	if v.body["client_contract_version"] != float64(1) || !strings.Contains(v.str("warning"), "older") {
		t.Fatalf("view: %s", v.raw)
	}
	if w := do(p, personID, "POST", "/v1/commands/"+id+"/result", `{"ok":true}`); w.Code != 204 {
		t.Fatalf("v1 result %d", w.Code)
	}
	if v := get(p, botID, id, "0"); v.str("state") != stateDone {
		t.Fatalf("done: %s", v.raw)
	}
}

func TestV2BadRequests(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	if v := decode(do(p, botID, "POST", "/v2/commands", `{"user_id":"`+personID+`","channel_id":"`+channelID+`","action":"snapshot"}`)); v.code != 400 {
		t.Fatalf("no id: %d", v.code)
	}
	if v := decode(do(p, botID, "POST", "/v2/commands", v2command("short", personID, "snapshot", 5000))); v.code != 400 {
		t.Fatalf("bad id: %d", v.code)
	}
	if v := get(p, botID, "aaaaaaaa-unknown", "0"); v.code != 404 {
		t.Fatalf("unknown: %d", v.code)
	}
	id := "aaaaaaaa-aaaa-4bbb-8ccc-00000000000a"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "snapshot", 5000)))
	if v := decode(do(p, personID, "POST", "/v2/commands/"+id+"/ack", `{}`)); v.code != 400 {
		t.Fatalf("ack without device: %d", v.code)
	}
	if code := result(p, id, deviceA, `{"ok":true}`); code != 409 {
		t.Fatalf("a result without a claim: %d", code)
	}
}

// hand_over: the device answers at once with a hand-over; the bot's watcher sees it end when the person taps Done,
// and the plugin posts a note as the bot.
func TestV2HandOver(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	p.maxWait = 5 * time.Second
	id := "bbbbbbbb-aaaa-4bbb-8ccc-00000000000b"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "hand_over", 5000)))
	ack(p, id, deviceA)
	if code := result(p, id, deviceA, `{"ok":true,"outcome":"handed over","handover_id":"`+id+`","handover_kind":"hand_over"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	h := decode(do(p, botID, "GET", "/v2/handovers/"+id+"?wait=0", ""))
	if h.code != 202 || h.str("state") != handOverActive || h.str("kind") != kindHandOver {
		t.Fatalf("active: %d %s", h.code, h.raw)
	}
	if v := decode(do(p, otherID, "GET", "/v2/handovers/"+id, "")); v.code != 404 {
		t.Fatalf("another caller read it: %d", v.code)
	}
	ended := make(chan *responseView)
	go func() { ended <- decode(do(p, botID, "GET", "/v2/handovers/"+id+"?wait=5", "")) }()
	time.Sleep(100 * time.Millisecond)
	if v := decode(do(p, otherID, "POST", "/v2/handovers/"+id+"/end", `{"state":"done"}`)); v.code != 404 {
		t.Fatalf("someone else ended it: %d", v.code)
	}
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", `{"state":"done"}`)); v.code != 200 || v.str("state") != "done" {
		t.Fatalf("end: %d %s", v.code, v.raw)
	}
	select {
	case h = <-ended:
	case <-time.After(2 * time.Second):
		t.Fatal("the watcher was not woken")
	}
	if h.code != 200 || h.str("state") != "done" {
		t.Fatalf("ended: %d %s", h.code, h.raw)
	}
	if posts := api.postMessages(); len(posts) != 1 || posts[0] != "uppp gave the page back" {
		t.Fatalf("posts %q", posts)
	}
	// Ending it again changes nothing and posts nothing.
	decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", `{"state":"stopped"}`))
	if h := decode(do(p, botID, "GET", "/v2/handovers/"+id, "")); h.str("state") != "done" || len(api.postMessages()) != 1 {
		t.Fatalf("second end: %s %q", h.raw, api.postMessages())
	}
}

// "I can't" (plugin 0.8.2): a hand-over ended declined wakes the bot's watcher with that state and posts its own
// note; the command event says the plugin knows it.
func TestV2HandOverDeclined(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	p.maxWait = 5 * time.Second
	id := "bbbbbbbb-aaaa-4bbb-8ccc-0000000000de"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "hand_over", 5000)))
	features, _ := api.payloads[len(api.payloads)-1]["features"].([]string)
	if !hasFeature(features, "handover_declined") {
		t.Fatalf("command event features %v", api.payloads[len(api.payloads)-1]["features"])
	}
	ack(p, id, deviceA)
	result(p, id, deviceA, `{"ok":true,"outcome":"handed over","handover_id":"`+id+`","handover_kind":"hand_over"}`)
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", `{"state":"declined"}`)); v.code != 200 || v.str("state") != "declined" {
		t.Fatalf("end: %d %s", v.code, v.raw)
	}
	if h := decode(do(p, botID, "GET", "/v2/handovers/"+id, "")); h.code != 200 || h.str("state") != "declined" {
		t.Fatalf("read: %d %s", h.code, h.raw)
	}
	if posts := api.postMessages(); len(posts) != 1 || posts[0] != "uppp couldn't do it and gave the page back" {
		t.Fatalf("posts %q", posts)
	}
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", `{"state":"maybe"}`)); v.code != 400 {
		t.Fatalf("unknown state accepted: %d", v.code)
	}
}

// A command refused while the person has the page names the time they have it; Give back ends it (a record, a
// note); a Take over without refusals has no record, and its end without bot and channel says nothing.
func TestV2TakeOverRefusal(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "cccccccc-aaaa-4bbb-8ccc-00000000000c"
	takeOver := "takeover-0000000000000001"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "snapshot", 5000)))
	ack(p, id, deviceA)
	result(p, id, deviceA, `{"ok":false,"error":"person_in_control","handover_id":"`+takeOver+`","handover_kind":"take_over"}`)
	if h := decode(do(p, botID, "GET", "/v2/handovers/"+takeOver, "")); h.str("state") != handOverActive || h.str("kind") != kindTakeOver {
		t.Fatalf("take-over: %s", h.raw)
	}
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+takeOver+"/end", `{"state":"done"}`)); v.code != 200 {
		t.Fatalf("end: %d %s", v.code, v.raw)
	}
	if v := decode(do(p, personID, "POST", "/v2/handovers/takeover-unknown-0002/end", `{"state":"done"}`)); v.code != 404 {
		t.Fatalf("unknown take-over ended: %d", v.code)
	}
	if posts := api.postMessages(); len(posts) != 1 {
		t.Fatalf("posts %q", posts)
	}
	// An end that arrives before the result that starts the hand-over is recorded, as ended.
	early := "dddddddd-aaaa-4bbb-8ccc-00000000000d"
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+early+"/end", `{"state":"stopped","kind":"hand_over","bot_user_id":"`+botID+`","channel_id":"`+channelID+`"}`)); v.code != 200 || v.str("state") != "stopped" {
		t.Fatalf("early end: %d %s", v.code, v.raw)
	}
	if h := decode(do(p, botID, "GET", "/v2/handovers/"+early, "")); h.code != 200 || h.str("state") != "stopped" {
		t.Fatalf("early end read: %s", h.raw)
	}
}

// A command the person took the page over during answers ok with taken_over and names the take-over: the bot ends
// its turn on it, so that result alone starts the record Give back ends (2026-12-01: before, Give back told nobody).
// An ok result naming a take-over without taken_over, or a hand_over kind, starts nothing.
func TestV2TakenOverDuringCommand(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "cccccccc-aaaa-4bbb-8ccc-0000000000c1"
	takeOver := "pc-takeover-0000000000000003-wkknx683"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "click", 5000)))
	ack(p, id, deviceA)
	result(p, id, deviceA, `{"ok":true,"outcome":"clicked","taken_over":true,"handover_id":"`+takeOver+`","handover_kind":"take_over"}`)
	if h := decode(do(p, botID, "GET", "/v2/handovers/"+takeOver, "")); (h.code != 200 && h.code != 202) || h.str("state") != handOverActive || h.str("kind") != kindTakeOver {
		t.Fatalf("take-over from a taken_over result: %d %s", h.code, h.raw)
	}
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+takeOver+"/end", `{"state":"done"}`)); v.code != 200 {
		t.Fatalf("end: %d %s", v.code, v.raw)
	}
	if h := decode(do(p, botID, "GET", "/v2/handovers/"+takeOver, "")); h.str("state") != "done" || len(api.postMessages()) != 1 {
		t.Fatalf("after Give back: %s %q", h.raw, api.postMessages())
	}
	for i, body := range []string{
		`{"ok":true,"outcome":"clicked","handover_id":"pc-takeover-0000000000000004-wkknx683","handover_kind":"take_over"}`,
		`{"ok":true,"outcome":"clicked","taken_over":true,"handover_id":"pc-takeover-0000000000000005-wkknx683","handover_kind":"hand_over"}`,
	} {
		other := fmt.Sprintf("cccccccc-aaaa-4bbb-8ccc-0000000000d%d", i)
		decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(other, personID, "click", 5000)))
		ack(p, other, deviceA)
		result(p, other, deviceA, body)
		named := []string{"pc-takeover-0000000000000004-wkknx683", "pc-takeover-0000000000000005-wkknx683"}[i]
		if h := decode(do(p, botID, "GET", "/v2/handovers/"+named, "")); h.code != 404 {
			t.Fatalf("case %d started a record: %d %s", i, h.code, h.raw)
		}
	}
}

// A bot drives one person's browser per channel: a command for another person is refused, naming the first,
// until the session is closed.
func TestV2SessionBinding(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	first := "eeeeeeee-aaaa-4bbb-8ccc-00000000000e"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(first, personID, "open", 5000)))
	v := decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command("eeeeeeee-aaaa-4bbb-8ccc-0000000000e2", otherID, "open", 5000)))
	if v.code != 409 || v.str("error") != "session_bound_to_other_person" || !strings.Contains(v.str("detail"), "uppp") {
		t.Fatalf("other person: %d %s", v.code, v.raw)
	}
	closeID := "eeeeeeee-aaaa-4bbb-8ccc-0000000000e3"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(closeID, personID, "close", 5000)))
	ack(p, closeID, deviceA)
	result(p, closeID, deviceA, `{"ok":true,"outcome":"closed the browser"}`)
	if v := decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command("eeeeeeee-aaaa-4bbb-8ccc-0000000000e4", otherID, "open", 5000))); v.code != 202 {
		t.Fatalf("after close: %d %s", v.code, v.raw)
	}
}

// v1's bot endpoint runs on the same records: a v2 client claims and answers it.
func TestV1BotWithV2Client(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	api.onEvent = func(event string, data map[string]any) {
		if event != "command" {
			return
		}
		id := data["id"].(string)
		ack(p, id, deviceA)
		result(p, id, deviceA, `{"ok":true,"title":"v2 client"}`)
	}
	w := do(p, botID, "POST", "/v1/commands", command("snapshot"))
	if w.Code != 200 || !strings.Contains(w.Body.String(), "v2 client") {
		t.Fatalf("got %d %s", w.Code, w.Body)
	}
}

// A confirmation (Hermes client_browser_confirm, plugin 0.16.7): a hand_over with args.confirm ends with "allowed it
// once" / "declined", in the conversation's language (args.lang); without lang it is English.
func TestV2ConfirmEndNotice(t *testing.T) {
	cases := []struct{ lang, state, want string }{
		{"ru", "done", "uppp разрешает это один раз"},
		{"ru", "declined", "uppp отклоняет"},
		{"", "done", "uppp allowed it once"},
		{"en", "declined", "uppp declined"},
		{"ru", "stopped", "uppp останавливает агента"},
	}
	for i, c := range cases {
		api := onlineAPI()
		p := newV2(api)
		id := fmt.Sprintf("bbbbbbbb-aaaa-4bbb-8ccc-0000000001%02d", i)
		args := map[string]any{"reason": "confirm", "confirm": map[string]any{"title": "Перейти к оформлению?"}}
		if c.lang != "" {
			args["lang"] = c.lang
		}
		b, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": "hand_over",
			"args": args, "timeout_ms": 5000})
		decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b)))
		ack(p, id, deviceA)
		result(p, id, deviceA, `{"ok":true,"outcome":"handed over","handover_id":"`+id+`","handover_kind":"hand_over"}`)
		if v := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", `{"state":"`+c.state+`"}`)); v.code != 200 {
			t.Fatalf("%d end: %d %s", i, v.code, v.raw)
		}
		if posts := api.postMessages(); len(posts) != 1 || posts[0] != c.want {
			t.Fatalf("%d posts %q, want %q", i, posts, c.want)
		}
	}
	// A plain hand-over keeps its text.
	if ok, lang := confirmArgs("hand_over", json.RawMessage(`{"reason":"x","lang":"ru"}`)); ok || lang != "ru" {
		t.Fatalf("plain hand-over: %v %q", ok, lang)
	}
	if ok, _ := confirmArgs("click", json.RawMessage(`{"confirm":{"title":"x"}}`)); ok {
		t.Fatal("only a hand_over confirms")
	}
}

// QA 2026-12-14: a plain hand-over's end note follows the conversation's language too; English without one.
func TestHandOverEndNoticeLanguage(t *testing.T) {
	cases := []struct{ lang, state, want string }{
		{"ru", "done", "%s возвращает страницу"},
		{"ru", "declined", "%s: не получилось, страница возвращена"},
		{"ru", "app_lost", "%s: Relay закрылся до того, как страница вернулась"},
		{"", "done", "%s gave the page back"},
		{"en", "stopped", "%s stopped the agent"},
	}
	for _, c := range cases {
		if got := endNotice(&handOverRecord{State: c.state, Lang: c.lang}); got != c.want {
			t.Fatalf("%s/%s: %q, want %q", c.lang, c.state, got, c.want)
		}
	}
	for state := range handOverEnds {
		if _, ok := handOverEndsRu[state]; !ok {
			t.Fatalf("no Russian note for %q", state)
		}
	}
}

// A Hermes plugin before 0.26.0 sends no args.lang: a Russian hand-over message makes the notes Russian.
func TestHandOverLanguageFromMessage(t *testing.T) {
	if _, lang := confirmArgs("hand_over", json.RawMessage(`{"reason":"code","message":"Введи код с картинки"}`)); lang != "ru" {
		t.Fatalf("russian message: %q", lang)
	}
	if _, lang := confirmArgs("hand_over", json.RawMessage(`{"reason":"code","message":"Enter the code","lang":"en"}`)); lang != "en" {
		t.Fatalf("explicit en: %q", lang)
	}
	if _, lang := confirmArgs("hand_over", json.RawMessage(`{"message":"Введи код","lang":"en"}`)); lang != "en" {
		t.Fatalf("lang wins: %q", lang)
	}
	if _, lang := confirmArgs("click", json.RawMessage(`{"message":"Нажми"}`)); lang != "" {
		t.Fatalf("not a hand-over: %q", lang)
	}
}
