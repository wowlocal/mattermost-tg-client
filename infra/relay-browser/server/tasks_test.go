package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

// Parallel tasks (docs/relay-agent-tasks.md, plugin 0.9.0).

const rootID = "rrrrrrrrrrrrrrrrrrrrrrrrrr"

func taskBody(id, action, task, title, root string) string {
	m := map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": action,
		"args": map[string]any{"url": "https://example.com", "reason": "sign-in"}, "timeout_ms": 5000}
	if task != "" {
		m["task"] = task
	}
	if title != "" {
		m["task_title"] = title
	}
	if root != "" {
		m["root_id"] = root
	}
	b, _ := json.Marshal(m)
	return string(b)
}

func ackWith(p *Plugin, id, device, features string) *responseView {
	return decode(do(p, personID, "POST", "/v2/commands/"+id+"/ack",
		`{"device_id":"`+device+`","contract_version":2,"features":`+features+`}`))
}

// The task and its title go into the command event; a device that supports tasks is named in the view
// (client_features), from its claim on; the event's features are unchanged.
func TestTaskForwarded(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "tttttttt-aaaa-4bbb-8ccc-000000000001"
	v := decode(do(p, botID, "POST", "/v2/commands?wait=0", taskBody(id, "open", "s.3f2a9c00aa.flights", "flights", "")))
	if v.code != 202 {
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
	if features, _ := payload["features"].([]string); len(features) != len(pluginFeatures) || features[0] != "handover_declined" {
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
	if v.code != 200 || v.body["warning"] != nil || !strings.Contains(v.raw, `"task":"s.3f2a9c00aa.flights"`) {
		t.Fatalf("done view: %s", v.raw)
	}
}

// A device without the tasks feature (an older app, or offscreen off) runs every task in its one page: the view says
// task_ignored with a warning, and the command still runs as before.
func TestTaskIgnoredByOldDevice(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "tttttttt-aaaa-4bbb-8ccc-000000000002"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", taskBody(id, "open", "s.abc", "", "")))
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
}

// A command without a task (an old bot) is the default task: no task in the event, no task_ignored whatever the
// device.
func TestNoTaskIsTodaysBehaviour(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	id := "tttttttt-aaaa-4bbb-8ccc-000000000003"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "navigate", 5000)))
	api.mu.Lock()
	payload := api.payloads[0]
	api.mu.Unlock()
	if payload["root_id"] != "" {
		t.Fatal("main chat event must have an explicit empty root_id")
	}
	if _, ok := payload["task"]; ok {
		t.Fatalf("event has a task: %v", payload)
	}
	ack(p, id, deviceA)
	result(p, id, deviceA, `{"ok":true}`)
	v := get(p, botID, id, "0")
	if v.body["task_ignored"] != nil || v.body["warning"] != nil {
		t.Fatalf("view: %s", v.raw)
	}
}

// Invalid task ids and thread roots are refused before anything is stored or sent; titles are cleaned, never refused.
func TestTaskValidation(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	bad := []struct{ task, root string }{
		{strings.Repeat("a", 65), ""},
		{"has space", ""},
		{"slash/no", ""},
		{"s.ok", "not-a-post-id"},
	}
	for i, c := range bad {
		id := "tttttttt-aaaa-4bbb-8ccc-00000000010" + string(rune('0'+i))
		if v := decode(do(p, botID, "POST", "/v2/commands?wait=0", taskBody(id, "open", c.task, "", c.root))); v.code != 400 {
			t.Fatalf("%q %q: %d %s", c.task, c.root, v.code, v.raw)
		}
	}
	if len(api.eventNames()) != 0 {
		t.Fatalf("events %v", api.eventNames())
	}
	titles := []struct{ in, want string }{
		{strings.Repeat("я", 45), strings.Repeat("я", 40)},
		{"  two\nlines\t here ", "two lines here"},
		{"bidi‮evil​", "bidievil"},
		{"GitHub licence", "GitHub licence"},
	}
	for i, c := range titles {
		id := "tttttttt-aaaa-4bbb-8ccc-00000000020" + string(rune('0'+i))
		if v := decode(do(p, botID, "POST", "/v2/commands?wait=0", taskBody(id, "open", strings.Repeat("a", 64), c.in, rootID))); v.code != 202 {
			t.Fatalf("%q: %d %s", c.in, v.code, v.raw)
		}
		api.mu.Lock()
		got := api.payloads[len(api.payloads)-1]["task_title"]
		root := api.payloads[len(api.payloads)-1]["root_id"]
		api.mu.Unlock()
		if root != rootID {
			t.Fatal("command event lost its topic")
		}
		if got != c.want {
			t.Fatalf("title %q: got %q, want %q", c.in, got, c.want)
		}
	}
}

// A hand-over keeps its task's title and thread; the bot's watcher reads them; the note names the title and goes to
// the thread.
func TestTaskHandOver(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	p.maxWait = 5 * time.Second
	id := "tttttttt-aaaa-4bbb-8ccc-00000000000b"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", taskBody(id, "hand_over", "s.ho", "flights", rootID)))
	ackWith(p, id, deviceA, `["tasks"]`)
	if code := result(p, id, deviceA, `{"ok":true,"handover_id":"`+id+`","handover_kind":"hand_over","task":"s.ho"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	h := decode(do(p, botID, "GET", "/v2/handovers/"+id+"?wait=0", ""))
	if h.code != 202 || h.str("task_title") != "flights" || h.str("root_id") != rootID {
		t.Fatalf("hand-over: %d %s", h.code, h.raw)
	}
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", `{"state":"done"}`)); v.code != 200 {
		t.Fatalf("end: %d %s", v.code, v.raw)
	}
	api.mu.Lock()
	defer api.mu.Unlock()
	if len(api.posts) != 1 || api.posts[0].Message != "uppp gave the page back (flights)" || api.posts[0].RootId != rootID {
		t.Fatalf("posts %+v", api.posts)
	}
}

// One task's close keeps the chat's binding while the device says this bot still has pages from the channel; the last
// close (or an older device's close) ends it.
func TestCloseKeepsBindingWhilePagesRemain(t *testing.T) {
	api := onlineAPI()
	api.members[otherID] = true
	p := newV2(api)
	closeWith := func(n int, body string) {
		id := "tttttttt-aaaa-4bbb-8ccc-0000000003" + string(rune('0'+n)) + "0"
		decode(do(p, botID, "POST", "/v2/commands?wait=0", taskBody(id, "close", "s.t", "", "")))
		ackWith(p, id, deviceA, `["tasks"]`)
		if code := result(p, id, deviceA, body); code != 204 {
			t.Fatalf("close result %d", code)
		}
	}
	closeWith(1, `{"ok":true,"channel_pages":1}`)
	if p.boundPerson(botID, channelID) != personID {
		t.Fatal("the binding ended while a page remained")
	}
	closeWith(2, `{"ok":true,"channel_pages":0}`)
	if p.boundPerson(botID, channelID) != "" {
		t.Fatal("the binding stayed after the last page closed")
	}
	closeWith(3, `{"ok":true}`)
	if p.boundPerson(botID, channelID) != "" {
		t.Fatal("an older device's close kept the binding")
	}
}

// channel_pages is read only from a close result that has it.
func TestCloseKeepsBindingParse(t *testing.T) {
	if !closeKeepsBinding([]byte(`{"ok":true,"channel_pages":2}`)) || closeKeepsBinding([]byte(`{"ok":true}`)) || closeKeepsBinding([]byte(`{"channel_pages":0}`)) {
		t.Fatal("closeKeepsBinding")
	}
}

// A note whose thread Mattermost refuses (a deleted root) is posted flat rather than lost.
func TestNoteFallsBackToFlatWhenTheThreadIsRefused(t *testing.T) {
	api := onlineAPI()
	api.refuseRoot = rootID
	p := newV2(api)
	id := "tttttttt-aaaa-4bbb-8ccc-0000000000fb"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", taskBody(id, "hand_over", "s.ho", "flights", rootID)))
	ackWith(p, id, deviceA, `["tasks"]`)
	result(p, id, deviceA, `{"ok":true,"handover_id":"`+id+`","handover_kind":"hand_over"}`)
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", `{"state":"done"}`)); v.code != 200 {
		t.Fatalf("end: %d %s", v.code, v.raw)
	}
	api.mu.Lock()
	defer api.mu.Unlock()
	if len(api.posts) != 1 || api.posts[0].RootId != "" || api.posts[0].Message != "uppp gave the page back (flights)" {
		t.Fatalf("posts %+v", api.posts)
	}
}
