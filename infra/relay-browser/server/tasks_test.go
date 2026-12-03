package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

// Parallel tasks (docs/relay-agent-tasks.md, plugin 0.9.0).

func taskCommand(id, task, title string) string {
	b, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": "open",
		"args": map[string]any{"url": "https://example.com"}, "timeout_ms": 5000, "task": task, "task_title": title})
	return string(b)
}

func ackWith(p *Plugin, id, device, features string) *responseView {
	return decode(do(p, personID, "POST", "/v2/commands/"+id+"/ack",
		`{"device_id":"`+device+`","contract_version":2,"features":`+features+`}`))
}

// The task and its title go into the record and the command event; the event's features say the plugin forwards
// tasks; a device that supports tasks is named in the view (client_features) and the task is echoed.
func TestTaskForwardedAndEchoed(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "tttttttt-aaaa-4bbb-8ccc-000000000001"
	v := decode(do(p, botID, "POST", "/v2/commands?wait=0", taskCommand(id, "s.3f2a9c00aa.flights", "flights")))
	if v.code != 202 || v.str("task") != "s.3f2a9c00aa.flights" {
		t.Fatalf("create: %d %s", v.code, v.raw)
	}
	if _, ok := v.body["client_features"]; ok {
		t.Fatalf("client_features before any claim: %s", v.raw)
	}
	api.mu.Lock()
	payload := api.payloads[0]
	api.mu.Unlock()
	if payload["task"] != "s.3f2a9c00aa.flights" || payload["task_title"] != "flights" {
		t.Fatalf("event: %v", payload)
	}
	features, _ := payload["features"].([]string)
	if !hasFeature(features, featureTasks) || !hasFeature(features, "handover_declined") {
		t.Fatalf("event features: %v", payload["features"])
	}
	if a := ackWith(p, id, deviceA, `["tasks","x-bad!"]`); a.code != 200 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	v = get(p, botID, id, "0")
	if cf, _ := v.body["client_features"].([]any); len(cf) != 1 || cf[0] != "tasks" || v.body["task_ignored"] != nil {
		t.Fatalf("claimed view: %s", v.raw)
	}
	if code := result(p, id, deviceA, `{"ok":true,"task":"s.3f2a9c00aa.flights"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	v = get(p, botID, id, "0")
	if v.code != 200 || v.str("task") != "s.3f2a9c00aa.flights" || v.body["warning"] != nil {
		t.Fatalf("done view: %s", v.raw)
	}
	// What the person's app supports, for a bot that has not sent a command yet.
	c := decode(do(p, botID, "GET", "/v2/clients/"+personID, ""))
	if cf, _ := c.body["features"].([]any); c.code != 200 || len(cf) != 1 || cf[0] != "tasks" || c.body["seen_ms"] == nil {
		t.Fatalf("clients: %d %s", c.code, c.raw)
	}
}

// A device without the tasks feature (an older app: no features in its ack) runs every task in its one page: the
// view says task_ignored with a warning, and the command still runs as before.
func TestTaskIgnoredByOldDevice(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "tttttttt-aaaa-4bbb-8ccc-000000000002"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", taskCommand(id, "s.abc", "")))
	if a := ack(p, id, deviceA); a.code != 200 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	result(p, id, deviceA, `{"ok":true}`)
	v := get(p, botID, id, "0")
	if v.code != 200 || v.body["task_ignored"] != true || !strings.Contains(v.str("warning"), "one page") {
		t.Fatalf("view: %s", v.raw)
	}
	if cf, ok := v.body["client_features"].([]any); !ok || len(cf) != 0 {
		t.Fatalf("client_features: %s", v.raw)
	}
	c := decode(do(p, botID, "GET", "/v2/clients/"+personID, ""))
	if cf, _ := c.body["features"].([]any); c.code != 200 || len(cf) != 0 {
		t.Fatalf("clients: %s", c.raw)
	}
}

// A command without a task (an old bot) is the default task: no task in the event or the view, and no task_ignored
// whatever the device.
func TestNoTaskIsTodaysBehaviour(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "tttttttt-aaaa-4bbb-8ccc-000000000003"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "navigate", 5000)))
	api.mu.Lock()
	payload := api.payloads[0]
	api.mu.Unlock()
	if _, ok := payload["task"]; ok {
		t.Fatalf("event has a task: %v", payload)
	}
	ack(p, id, deviceA)
	result(p, id, deviceA, `{"ok":true}`)
	v := get(p, botID, id, "0")
	if v.body["task"] != nil || v.body["task_ignored"] != nil || v.body["warning"] != nil {
		t.Fatalf("view: %s", v.raw)
	}
}

// Invalid tasks and titles are refused before anything is stored or sent.
func TestTaskValidation(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	bad := []struct{ task, title string }{
		{strings.Repeat("a", 65), ""},
		{"has space", ""},
		{"slash/no", ""},
		{"s.ok", strings.Repeat("x", 41)},
		{"s.ok", "two\nlines"},
		{"s.ok", " padded"},
		{"s.ok", "bidi‮evil"},
	}
	for i, c := range bad {
		id := "tttttttt-aaaa-4bbb-8ccc-00000000010" + string(rune('0'+i))
		if v := decode(do(p, botID, "POST", "/v2/commands?wait=0", taskCommand(id, c.task, c.title))); v.code != 400 {
			t.Fatalf("%q %q: %d %s", c.task, c.title, v.code, v.raw)
		}
	}
	if len(api.eventNames()) != 0 {
		t.Fatalf("events %v", api.eventNames())
	}
	good := []struct{ task, title string }{
		{strings.Repeat("a", 64), strings.Repeat("я", 40)},
		{"s.3f2a:x_y-z", "GitHub licence"},
		{"", ""},
	}
	for i, c := range good {
		id := "tttttttt-aaaa-4bbb-8ccc-00000000020" + string(rune('0'+i))
		if v := decode(do(p, botID, "POST", "/v2/commands?wait=0", taskCommand(id, c.task, c.title))); v.code != 202 {
			t.Fatalf("%q %q: %d %s", c.task, c.title, v.code, v.raw)
		}
	}
}

// A body with the new fields decodes into 0.8.4's input shape without error (Go's decoder ignores unknown fields),
// so a new bot against an old plugin runs in the bot's default page.
func TestNewBodyDecodesIntoOldShape(t *testing.T) {
	var old struct {
		ID        string          `json:"id"`
		UserID    string          `json:"user_id"`
		ChannelID string          `json:"channel_id"`
		Action    string          `json:"action"`
		Args      json.RawMessage `json:"args"`
		TimeoutMS int             `json:"timeout_ms"`
	}
	if err := json.NewDecoder(strings.NewReader(taskCommand("tttttttt-1", "s.a", "b"))).Decode(&old); err != nil || old.Action != "open" {
		t.Fatalf("decode: %v %+v", err, old)
	}
}

// A hand-over keeps its task, the bot's watcher reads it, and the note names the task's title.
func TestTaskHandOver(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	p.maxWait = 5 * time.Second
	id := "tttttttt-aaaa-4bbb-8ccc-00000000000b"
	body, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": "hand_over",
		"args": map[string]any{"reason": "sign-in"}, "timeout_ms": 5000, "task": "s.ho", "task_title": "flights"})
	decode(do(p, botID, "POST", "/v2/commands?wait=0", string(body)))
	ackWith(p, id, deviceA, `["tasks"]`)
	if code := result(p, id, deviceA, `{"ok":true,"handover_id":"`+id+`","handover_kind":"hand_over","task":"s.ho"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	h := decode(do(p, botID, "GET", "/v2/handovers/"+id+"?wait=0", ""))
	if h.code != 202 || h.str("task") != "s.ho" || h.str("task_title") != "flights" {
		t.Fatalf("hand-over: %d %s", h.code, h.raw)
	}
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", `{"state":"done","task":"s.ho"}`)); v.code != 200 {
		t.Fatalf("end: %d %s", v.code, v.raw)
	}
	if posts := api.postMessages(); len(posts) != 1 || posts[0] != "uppp gave the page back (flights)" {
		t.Fatalf("posts %q", posts)
	}
}

// Only bots ask what a person's app supports; a bad id is refused.
func TestClientsRoute(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	if v := decode(do(p, personID, "GET", "/v2/clients/"+otherID, "")); v.code != 403 {
		t.Fatalf("a person asked: %d %s", v.code, v.raw)
	}
	if v := decode(do(p, botID, "GET", "/v2/clients/nope", "")); v.code != 400 {
		t.Fatalf("bad id: %d %s", v.code, v.raw)
	}
	if v := decode(do(p, botID, "GET", "/v2/clients/"+otherID, "")); v.code != 200 || v.raw == "" || !strings.Contains(v.raw, `"features":[]`) {
		t.Fatalf("unknown person: %d %s", v.code, v.raw)
	}
}
