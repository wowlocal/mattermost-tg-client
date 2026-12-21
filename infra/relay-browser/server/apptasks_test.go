package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

// App tasks (apptasks.go, docs/relay-widget-tasks.md): a widget starts a job for its bot; the topic, the bot's
// updates, the result in the app's data, cancel, and the purchase policy.

func taskPlugin(t *testing.T) (*Plugin, *fakeAPI, string) {
	t.Helper()
	p, api, app := agentPlugin(t)
	poll(p, "worker-tasks-1", 0, "0") // the bot's worker polls: the bot is online
	return p, api, app
}

func taskSpec(id, app string, extra map[string]any) string {
	body := map[string]any{
		"id": id, "app_id": app, "title": "🛒 Buying coffee beans", "url": "http://127.0.0.1:8899/",
		"instructions": "1. Open the Ethiopia Guji beans.\n2. Add the quantity from details to the cart.\n3. Check out.",
		"success":      "An order confirmation page with an order number; report order_id, total and delivery_date.",
		"data":         map[string]any{"product": "Ethiopia Guji", "quantity": 2},
		"into":         "last_order", "status_key": "buy_status", "name": "buy-beans",
	}
	for k, v := range extra {
		if v == nil {
			delete(body, k)
		} else {
			body[k] = v
		}
	}
	b, _ := json.Marshal(body)
	return string(b)
}

func startTask(p *Plugin, id, app string, extra map[string]any) *responseView {
	return decode(do(p, personID, http.MethodPost, "/v2/app-tasks", taskSpec(id, app, extra)))
}

func updateTask(p *Plugin, actor, id string, body map[string]any) *responseView {
	b, _ := json.Marshal(body)
	return decode(do(p, actor, http.MethodPost, "/v2/app-tasks/"+id+"/update", string(b)))
}

func appDataValue(t *testing.T, p *Plugin, app, key string) map[string]any {
	t.Helper()
	d, _, err := p.readData(app)
	if err != nil || d == nil {
		t.Fatalf("data: %v", err)
	}
	item, ok := d.Items[key]
	if !ok {
		return nil
	}
	var m map[string]any
	_ = json.Unmarshal(item.Value, &m)
	return m
}

func TestAppTaskRefusedWithoutWorker(t *testing.T) {
	p, api, app := agentPlugin(t)
	v := startTask(p, "task-offline-1", app, nil)
	if v.code != http.StatusServiceUnavailable || v.str("error") != "agent_unavailable" {
		t.Fatalf("offline start: %d %s", v.code, v.raw)
	}
	if len(api.posts) != 0 {
		t.Fatalf("an offline start posted %d posts", len(api.posts))
	}
}

func TestAppTaskStartOpensTopic(t *testing.T) {
	p, api, app := taskPlugin(t)
	v := startTask(p, "task-start-1", app, nil)
	if v.code != http.StatusOK || v.str("state") != taskQueued || v.str("confirm") != confirmBeforePayment {
		t.Fatalf("start: %d %s", v.code, v.raw)
	}
	if len(api.posts) != 2 {
		t.Fatalf("want the card and the start post, got %d posts", len(api.posts))
	}
	root, start := api.posts[0], api.posts[1]
	if root.UserId != botID || root.RootId != "" || root.ChannelId != channelID || !strings.Contains(root.Message, "Buying coffee beans") ||
		!strings.Contains(root.Message, "I stop before paying") {
		t.Fatalf("card: %+v", root)
	}
	if tag, _ := root.GetProp("relay_task").(map[string]any); tag["id"] != "task-start-1" {
		t.Fatalf("card props: %+v", root.GetProps())
	}
	if start.UserId != personID || start.RootId != root.Id || !strings.Contains(start.Message, "**Steps**") ||
		!strings.Contains(start.Message, "Ethiopia Guji") || !strings.Contains(start.Message, "Stop before the final pay") {
		t.Fatalf("start post: %+v", start)
	}
	if v.str("root_id") != root.Id {
		t.Fatalf("view root %s, card %s", v.str("root_id"), root.Id)
	}
	// The topic is titled; the bot finds the task by its thread and gets the brief.
	if titles, _ := p.loadTopics(channelID); titles[root.Id].Title != "🛒 Buying coffee beans" {
		t.Fatalf("title: %+v", titles)
	}
	byRoot := decode(do(p, botID, http.MethodGet, "/v2/app-tasks?root_id="+root.Id, ""))
	if byRoot.code != 200 || byRoot.str("id") != "task-start-1" || !strings.Contains(byRoot.str("instructions"), "Check out") ||
		byRoot.str("start_post_id") != start.Id {
		t.Fatalf("by root: %d %s", byRoot.code, byRoot.raw)
	}
	if other := do(p, otherID, http.MethodGet, "/v2/app-tasks?root_id="+root.Id, ""); other.Code != http.StatusNotFound {
		t.Fatalf("another user read the task: %d", other.Code)
	}
	// The person's view carries no brief; the same id again is the same task; once by name answers the running one.
	if mine := decode(do(p, personID, http.MethodGet, "/v2/app-tasks/task-start-1", "")); mine.body["instructions"] != nil {
		t.Fatalf("person's view has the brief: %s", mine.raw)
	}
	again := startTask(p, "task-start-1", app, nil)
	if again.code != 200 || again.body["duplicate"] != true || len(api.posts) != 2 {
		t.Fatalf("duplicate: %d %s (%d posts)", again.code, again.raw, len(api.posts))
	}
	second := startTask(p, "task-start-2", app, nil)
	if second.code != 200 || second.body["existing"] != true || second.str("id") != "task-start-1" {
		t.Fatalf("once: %d %s", second.code, second.raw)
	}
	list := decode(do(p, personID, http.MethodGet, "/v2/app-tasks?app_id="+app, ""))
	if tasks, _ := list.body["tasks"].([]any); len(tasks) != 1 {
		t.Fatalf("list: %s", list.raw)
	}
	// status_key: written at the start.
	if s := appDataValue(t, p, app, "buy_status"); s["state"] != taskQueued {
		t.Fatalf("status_key: %+v", s)
	}
}

func TestAppTaskBadSpec(t *testing.T) {
	p, _, app := taskPlugin(t)
	for name, extra := range map[string]map[string]any{
		"no title":   {"title": ""},
		"bad url":    {"url": "javascript:alert(1)"},
		"no steps":   {"instructions": ""},
		"no success": {"success": ""},
		"bad into":   {"into": "a b"},
		"confirm":    {"confirm": "sometimes"},
	} {
		if v := startTask(p, "task-bad-"+strings.ReplaceAll(name, " ", "-"), app, extra); v.code != http.StatusBadRequest {
			t.Fatalf("%s: %d %s", name, v.code, v.raw)
		}
	}
	if w := do(p, otherID, http.MethodPost, "/v2/app-tasks", taskSpec("task-bad-other", app, nil)); w.Code != http.StatusNotFound {
		t.Fatalf("another user's start: %d", w.Code)
	}
}

func TestAppTaskConfirmPolicy(t *testing.T) {
	p, _, app := taskPlugin(t)
	none := map[string]any{"confirm": "none", "name": nil}
	v := startTask(p, "task-policy-1", app, none)
	if v.code != http.StatusConflict || v.str("error") != "confirm_needed" {
		t.Fatalf("no choice yet: %d %s", v.code, v.raw)
	}
	// Only the person decides.
	if w := do(p, botID, http.MethodPut, "/v2/app-tasks/policy", `{"app_id":"`+app+`","auto_confirm":true}`); w.Code != http.StatusNotFound {
		t.Fatalf("the bot set the policy: %d", w.Code)
	}
	if w := do(p, personID, http.MethodPut, "/v2/app-tasks/policy", `{"app_id":"`+app+`","auto_confirm":false}`); w.Code != 200 {
		t.Fatalf("put: %d %s", w.Code, w.Body.String())
	}
	v = startTask(p, "task-policy-1", app, none)
	if v.code != 200 || v.str("confirm") != confirmBeforePayment || v.str("confirm_requested") != confirmNone {
		t.Fatalf("declined: %d %s", v.code, v.raw)
	}
	updateTask(p, botID, "task-policy-1", map[string]any{"state": "failed", "error": "test"})
	do(p, personID, http.MethodPut, "/v2/app-tasks/policy", `{"app_id":"`+app+`","auto_confirm":true}`)
	v = startTask(p, "task-policy-2", app, none)
	if v.code != 200 || v.str("confirm") != confirmNone {
		t.Fatalf("allowed: %d %s", v.code, v.raw)
	}
	pol := decode(do(p, botID, http.MethodGet, "/v2/app-tasks/policy?app_id="+app, ""))
	if pol.body["auto_confirm"] != true {
		t.Fatalf("the bot reads the policy: %s", pol.raw)
	}
}

func TestAppTaskUpdatesAndResult(t *testing.T) {
	p, api, app := taskPlugin(t)
	v := startTask(p, "task-run-1", app, nil)
	version := int(v.body["version"].(float64))
	// A long poll waits for the next version.
	got := make(chan *responseView, 1)
	go func() {
		got <- decode(do(p, personID, http.MethodGet, fmt.Sprintf("/v2/app-tasks/task-run-1?since=%d&wait=2", version), ""))
	}()
	time.Sleep(100 * time.Millisecond)
	if u := updateTask(p, botID, "task-run-1", map[string]any{"state": "running", "progress": "Opening the shop"}); u.code != 200 {
		t.Fatalf("running: %d %s", u.code, u.raw)
	}
	select {
	case w := <-got:
		if w.str("state") != taskRunning || w.str("progress") != "Opening the shop" {
			t.Fatalf("long poll: %s", w.raw)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("the long poll did not wake")
	}
	// Only the app's bot reports.
	if u := updateTask(p, personID, "task-run-1", map[string]any{"state": "done", "result": map[string]any{"x": 1}}); u.code != http.StatusNotFound {
		t.Fatalf("the person reported: %d", u.code)
	}
	updateTask(p, botID, "task-run-1", map[string]any{"state": "needs_you", "progress": "Check the order and tap Pay", "handover_id": "ho-1"})
	if s := appDataValue(t, p, app, "buy_status"); s["state"] != taskNeedsYou {
		t.Fatalf("status_key at needs_you: %+v", s)
	}
	if u := updateTask(p, botID, "task-run-1", map[string]any{"state": "done"}); u.code != http.StatusBadRequest || u.str("error") != "result_required" {
		t.Fatalf("done without result: %d %s", u.code, u.raw)
	}
	if u := updateTask(p, botID, "task-run-1", map[string]any{"state": "failed"}); u.str("error") != "error_required" {
		t.Fatalf("failed without error: %s", u.raw)
	}
	done := updateTask(p, botID, "task-run-1", map[string]any{"state": "done", "progress": "Ordered",
		"result": map[string]any{"order_id": "A-1042", "total": "€24.90", "delivery_date": "Tue 9 Dec"}})
	if done.code != 200 || done.str("state") != taskDone || done.body["into_written"] != true {
		t.Fatalf("done: %d %s", done.code, done.raw)
	}
	order := appDataValue(t, p, app, "last_order")
	if order["order_id"] != "A-1042" || order["task_id"] != "task-run-1" || order["done_at"] == nil {
		t.Fatalf("into: %+v", order)
	}
	if s := appDataValue(t, p, app, "buy_status"); s["state"] != taskDone {
		t.Fatalf("status_key at done: %+v", s)
	}
	card, _ := api.GetPost(v.str("root_id"))
	if !strings.Contains(card.Message, "✅ Done") || !strings.Contains(card.Message, "A-1042") {
		t.Fatalf("card: %s", card.Message)
	}
	if u := updateTask(p, botID, "task-run-1", map[string]any{"progress": "late"}); u.code != http.StatusConflict || u.str("error") != "task_ended" {
		t.Fatalf("after the end: %d %s", u.code, u.raw)
	}
	// A terminal task answers a long poll at once.
	started := time.Now()
	decode(do(p, personID, http.MethodGet, "/v2/app-tasks/task-run-1?since=999&wait=2", ""))
	if time.Since(started) > 300*time.Millisecond {
		t.Fatal("a long poll on an ended task waited")
	}
}

func TestAppTaskCancel(t *testing.T) {
	p, api, app := taskPlugin(t)
	v := startTask(p, "task-cancel-1", app, nil)
	updateTask(p, botID, "task-cancel-1", map[string]any{"state": "running"})
	if w := do(p, botID, http.MethodPost, "/v2/app-tasks/task-cancel-1/cancel", ""); w.Code != http.StatusNotFound {
		t.Fatalf("the bot cancelled: %d", w.Code)
	}
	c := decode(do(p, personID, http.MethodPost, "/v2/app-tasks/task-cancel-1/cancel", ""))
	if c.code != 200 || c.str("state") != taskCancelled {
		t.Fatalf("cancel: %d %s", c.code, c.raw)
	}
	note := api.posts[len(api.posts)-1]
	if note.UserId != botID || note.RootId != v.str("root_id") || !strings.Contains(note.Message, "cancelled the task") {
		t.Fatalf("note: %+v", note)
	}
	// The bot's worker gets a task_cancel call.
	calls := callsOf(poll(p, "worker-tasks-1", 5, "0"))
	if len(calls) != 1 || calls[0]["kind"] != kindTaskCancel {
		t.Fatalf("calls: %+v", calls)
	}
	request, _ := calls[0]["request"].(map[string]any)
	if request["task_id"] != "task-cancel-1" || request["root_id"] != v.str("root_id") {
		t.Fatalf("task_cancel request: %+v", request)
	}
	if u := updateTask(p, botID, "task-cancel-1", map[string]any{"state": "running"}); u.code != http.StatusConflict {
		t.Fatalf("update after cancel: %d", u.code)
	}
	// A second cancel changes nothing and tells nobody again.
	decode(do(p, personID, http.MethodPost, "/v2/app-tasks/task-cancel-1/cancel", ""))
	if calls := callsOf(poll(p, "worker-tasks-1", 5, "0")); len(calls) != 0 {
		t.Fatalf("a second cancel told the bot again: %+v", calls)
	}
}

func TestAppTaskFeatureAdvertised(t *testing.T) {
	p, _, _ := taskPlugin(t)
	cfg := decode(do(p, personID, http.MethodGet, "/v2/config", ""))
	if !strings.Contains(cfg.raw, `"app_tasks"`) {
		t.Fatalf("config: %s", cfg.raw)
	}
}

// The bot's commands in the topic drive the state: the first one runs the task (and names its page), a hand-over
// makes it needs_you with the request, Done runs it again, Stop fails it.
func TestAppTaskAutomaticStates(t *testing.T) {
	p, api, app := taskPlugin(t)
	v := startTask(p, "task-auto-1", app, nil)
	root := v.str("root_id")
	open := "tttttttt-aaaa-4bbb-8ccc-0000000a0001"
	body := map[string]any{"id": open, "user_id": personID, "channel_id": channelID, "action": "open",
		"args": map[string]any{"url": "http://127.0.0.1:8899/beans"}, "timeout_ms": 5000, "task": "s.coffee", "root_id": root}
	b, _ := json.Marshal(body)
	if w := decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b))); w.code != 202 {
		t.Fatalf("open: %d %s", w.code, w.raw)
	}
	got := decode(do(p, personID, http.MethodGet, "/v2/app-tasks/task-auto-1", ""))
	if got.str("state") != taskRunning || got.str("page_task") != "s.coffee" || got.str("progress") != "On 127.0.0.1:8899" {
		t.Fatalf("after open: %s", got.raw)
	}
	ho := "tttttttt-aaaa-4bbb-8ccc-0000000a0002"
	body = map[string]any{"id": ho, "user_id": personID, "channel_id": channelID, "action": "hand_over",
		"args":       map[string]any{"reason": "payment", "message": "Check the order and tap Pay; I'll take it from there."},
		"timeout_ms": 5000, "task": "s.coffee", "root_id": root}
	b, _ = json.Marshal(body)
	decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b)))
	ackWith(p, ho, deviceA, `["tasks"]`)
	if code := result(p, ho, deviceA, `{"ok":true,"handover_id":"`+ho+`","handover_kind":"hand_over","task":"s.coffee"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	got = decode(do(p, personID, http.MethodGet, "/v2/app-tasks/task-auto-1", ""))
	if got.str("state") != taskNeedsYou || got.str("handover") != ho || !strings.Contains(got.str("asked"), "tap Pay") {
		t.Fatalf("after hand_over: %s", got.raw)
	}
	if s := appDataValue(t, p, app, "buy_status"); s["state"] != taskNeedsYou {
		t.Fatalf("status_key: %+v", s)
	}
	decode(do(p, personID, "POST", "/v2/handovers/"+ho+"/end", `{"state":"done"}`))
	got = decode(do(p, personID, http.MethodGet, "/v2/app-tasks/task-auto-1", ""))
	if got.str("state") != taskRunning || got.str("progress") != "You gave the page back" || got.body["handover"] != nil {
		t.Fatalf("after Done: %s", got.raw)
	}
	// result_keys: done without them is refused; then done; the outcome is posted in the topic.
	if u := updateTask(p, botID, "task-auto-1", map[string]any{"state": "done", "result": map[string]any{"order_id": "A-1"}}); u.code != 200 {
		t.Fatalf("done: %d %s", u.code, u.raw)
	}
	note := api.posts[len(api.posts)-1]
	if note.RootId != root || !strings.Contains(note.Message, "✅ Done") || !strings.Contains(note.Message, "A-1") {
		t.Fatalf("outcome note: %+v", note)
	}
	// A command from the ended task's topic is refused (close is not).
	again := "tttttttt-aaaa-4bbb-8ccc-0000000a0003"
	body["id"], body["action"] = again, "open"
	b, _ = json.Marshal(body)
	if w := decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b))); w.code != http.StatusConflict || w.str("error") != "task_ended" {
		t.Fatalf("command after the end: %d %s", w.code, w.raw)
	}
	body["id"], body["action"] = "tttttttt-aaaa-4bbb-8ccc-0000000a0004", "close"
	b, _ = json.Marshal(body)
	if w := decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b))); w.code != 202 {
		t.Fatalf("close after the end: %d %s", w.code, w.raw)
	}
}

// Stop while the page was handed to the person (a payment step) cancels the task in their name: they took it from
// there, which is no failure (vitalik review 2026-12-21: «⚠️ Failed: You stopped the agent» on a top-up).
func TestAppTaskStopWhileHandedOverCancels(t *testing.T) {
	p, api, app := taskPlugin(t)
	v := startTask(p, "task-stop-1", app, nil)
	ho := "tttttttt-aaaa-4bbb-8ccc-0000000b0001"
	b, _ := json.Marshal(map[string]any{"id": ho, "user_id": personID, "channel_id": channelID, "action": "hand_over",
		"args": map[string]any{"reason": "payment"}, "timeout_ms": 5000, "task": "s.coffee", "root_id": v.str("root_id")})
	decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b)))
	ackWith(p, ho, deviceA, `["tasks"]`)
	result(p, ho, deviceA, `{"ok":true,"handover_id":"`+ho+`","handover_kind":"hand_over"}`)
	decode(do(p, personID, "POST", "/v2/handovers/"+ho+"/end", `{"state":"stopped"}`))
	got := decode(do(p, personID, http.MethodGet, "/v2/app-tasks/task-stop-1", ""))
	if got.str("state") != taskCancelled || got.str("error") != "" {
		t.Fatalf("after Stop: %s", got.raw)
	}
	for _, m := range api.postMessages() {
		if strings.Contains(m, "Failed") {
			t.Fatalf("a failure note: %q", m)
		}
	}
}

func TestAppTaskResultKeys(t *testing.T) {
	p, _, app := taskPlugin(t)
	startTask(p, "task-keys-1", app, map[string]any{"result_keys": []string{"order_id", "total"}})
	u := updateTask(p, botID, "task-keys-1", map[string]any{"state": "done", "result": map[string]any{"order_id": "A-2"}})
	if u.code != http.StatusBadRequest || u.str("error") != "missing_result_keys" {
		t.Fatalf("missing keys: %d %s", u.code, u.raw)
	}
	if u := updateTask(p, botID, "task-keys-1", map[string]any{"state": "done", "result": map[string]any{"order_id": "A-2", "total": "€9"}}); u.code != 200 {
		t.Fatalf("done: %d %s", u.code, u.raw)
	}
}

// The liveness rule: a task the bot never began fails after the grace, and frees its name for the next tap.
func TestAppTaskLiveness(t *testing.T) {
	p, _, app := taskPlugin(t)
	base := time.Now()
	clock := base
	p.now = func() time.Time { return clock }
	startTask(p, "task-live-1", app, nil)
	clock = base.Add(taskStartGrace + time.Second)
	poll(p, "worker-tasks-1", 0, "0")
	got := decode(do(p, personID, http.MethodGet, "/v2/app-tasks/task-live-1", ""))
	if got.str("state") != taskFailed || !strings.Contains(got.str("error"), "did not start") {
		t.Fatalf("not started: %s", got.raw)
	}
	next := startTask(p, "task-live-2", app, nil)
	if next.code != 200 || next.body["existing"] == true || next.str("id") != "task-live-2" {
		t.Fatalf("the name was not freed: %d %s", next.code, next.raw)
	}
	// Running with no word from the bot for taskStallAfter fails too.
	updateTask(p, botID, "task-live-2", map[string]any{"state": "running"})
	clock = clock.Add(taskStallAfter + time.Second)
	if got := decode(do(p, personID, http.MethodGet, "/v2/app-tasks/task-live-2", "")); got.str("state") != taskFailed {
		t.Fatalf("stalled: %s", got.raw)
	}
}

// The bot's word while queued runs the task; while the person has the page, its running / needs_you without a
// hand-over leave the request on the widget.
func TestAppTaskUpdateGuards(t *testing.T) {
	p, _, app := taskPlugin(t)
	v := startTask(p, "task-guard-1", app, nil)
	if u := updateTask(p, botID, "task-guard-1", map[string]any{"progress": "Reading the steps"}); u.str("state") != taskRunning {
		t.Fatalf("progress while queued: %s", u.raw)
	}
	ho := "tttttttt-aaaa-4bbb-8ccc-0000000c0001"
	b, _ := json.Marshal(map[string]any{"id": ho, "user_id": personID, "channel_id": channelID, "action": "hand_over",
		"args": map[string]any{"reason": "payment", "message": "Tap Pay"}, "timeout_ms": 5000, "task": "s.g", "root_id": v.str("root_id")})
	decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b)))
	ackWith(p, ho, deviceA, `["tasks"]`)
	result(p, ho, deviceA, `{"ok":true,"handover_id":"`+ho+`","handover_kind":"hand_over"}`)
	updateTask(p, botID, "task-guard-1", map[string]any{"state": "needs_you", "progress": "Waiting for your answer in the topic"})
	updateTask(p, botID, "task-guard-1", map[string]any{"state": "running"})
	got := decode(do(p, personID, http.MethodGet, "/v2/app-tasks/task-guard-1", ""))
	if got.str("state") != taskNeedsYou || got.str("asked") != "Tap Pay" || got.str("progress") != "Tap Pay" {
		t.Fatalf("during the hand-over: %s", got.raw)
	}
}

// Lifecycle events in the app's event log (the relevance engine's input): started, needs_you, started again after
// the person's confirmation, done with the result; cancelled.
func TestAppTaskEvents(t *testing.T) {
	p, api, app := taskPlugin(t)
	v := startTask(p, "task-ev-1", app, nil)
	root := v.str("root_id")
	ho := "tttttttt-aaaa-4bbb-8ccc-0000000d0001"
	b, _ := json.Marshal(map[string]any{"id": ho, "user_id": personID, "channel_id": channelID, "action": "hand_over",
		"args": map[string]any{"reason": "payment", "message": "Tap Pay"}, "timeout_ms": 5000, "task": "s.e", "root_id": root})
	decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b)))
	ackWith(p, ho, deviceA, `["tasks"]`)
	result(p, ho, deviceA, `{"ok":true,"handover_id":"`+ho+`","handover_kind":"hand_over"}`)
	decode(do(p, personID, "POST", "/v2/handovers/"+ho+"/end", `{"state":"done"}`))
	updateTask(p, botID, "task-ev-1", map[string]any{"state": "done", "result": map[string]any{"order_id": "A-7", "grams": 500}})
	startTask(p, "task-ev-2", app, map[string]any{"name": "other"})
	decode(do(p, personID, http.MethodPost, "/v2/app-tasks/task-ev-2/cancel", ""))
	ev := decode(do(p, personID, http.MethodGet, "/v2/app-tasks/events?app_id="+app, ""))
	if ev.body["app_id"] != app || ev.body["app"] != app {
		t.Fatalf("the events answer names the app as app and app_id: %s", ev.raw)
	}
	list, _ := ev.body["events"].([]any)
	types := []string{}
	for _, e := range list {
		types = append(types, e.(map[string]any)["type"].(string))
	}
	want := "buy-beans.started buy-beans.needs_you buy-beans.started buy-beans.done other.started other.cancelled"
	if strings.Join(types, " ") != want {
		t.Fatalf("events: %v\n%s", types, ev.raw)
	}
	done := list[3].(map[string]any)["props"].(map[string]any)
	if done["order_id"] != "A-7" || done["task_id"] != "task-ev-1" {
		t.Fatalf("done props: %+v", done)
	}
	if !strings.Contains(strings.Join(api.events, ","), "app_changed") {
		t.Fatalf("no app_changed for events: %v", api.events)
	}
	if w := do(p, otherID, http.MethodGet, "/v2/app-tasks/events?app_id="+app, ""); w.Code != http.StatusNotFound {
		t.Fatalf("another user read the events: %d", w.Code)
	}
}

// The relevance engine's needs: seq order (after=), stale_after (ms) on started, a progress heartbeat at most every
// taskProgressEvery while the bot works.
func TestAppTaskEventSeqAndProgress(t *testing.T) {
	p, _, app := taskPlugin(t)
	base := time.Now()
	clock := base
	p.now = func() time.Time { return clock }
	poll(p, "worker-tasks-1", 0, "0")
	startTask(p, "task-hb-1", app, nil)
	updateTask(p, botID, "task-hb-1", map[string]any{"state": "running", "progress": "On the shop"})
	updateTask(p, botID, "task-hb-1", map[string]any{"progress": "Cart"}) // within 5 min: no heartbeat
	clock = clock.Add(taskProgressEvery + time.Second)
	updateTask(p, botID, "task-hb-1", map[string]any{"progress": "Checkout"})
	updateTask(p, botID, "task-hb-1", map[string]any{"progress": "Payment page"}) // again within 5 min: none
	ev := decode(do(p, personID, http.MethodGet, "/v2/app-tasks/events?app_id="+app, ""))
	list, _ := ev.body["events"].([]any)
	types, seqs := []string{}, []float64{}
	for _, e := range list {
		m := e.(map[string]any)
		types = append(types, m["type"].(string))
		seqs = append(seqs, m["seq"].(float64))
	}
	if strings.Join(types, " ") != "buy-beans.started buy-beans.progress" {
		t.Fatalf("events: %v", types)
	}
	if seqs[0] != 1 || seqs[1] != 2 {
		t.Fatalf("seqs: %v", seqs)
	}
	started := list[0].(map[string]any)["props"].(map[string]any)
	if started["stale_after"] != float64(taskStallAfter/time.Millisecond) {
		t.Fatalf("started props: %+v", started)
	}
	if progress := list[1].(map[string]any)["props"].(map[string]any); progress["progress"] != "Checkout" {
		t.Fatalf("progress props: %+v", progress)
	}
	after := decode(do(p, personID, http.MethodGet, "/v2/app-tasks/events?app_id="+app+"&after=1", ""))
	if l, _ := after.body["events"].([]any); len(l) != 1 {
		t.Fatalf("after=1: %s", after.raw)
	}
}

// A Russian task (its title and steps) has a Russian card and start message (vitalik review 2026-12-21).
func TestAppTaskCardRussian(t *testing.T) {
	p, _, _ := taskPlugin(t)
	app := &appRecord{Name: "PSN Турция", Icon: "🎮"}
	task := &appTaskRecord{Title: "🎮 PSN Турция 1500 ₺", URL: "https://plati.market/x", User: personID,
		Instructions: "1) Открой страницу товара", Success: "Открыта страница оплаты", Confirm: confirmBeforePayment,
		ConfirmRequested: confirmBeforePayment, State: taskCancelled, CancelledBy: personID, Progress: "страница была у вас"}
	card := p.taskCard(task, app)
	for _, want := range []string{"Задача из PSN Турция 🎮", "Оплата: остановлюсь перед оплатой и передам вам страницу",
		"Статус: ⛔ Отменено: ", "(страница была у вас)"} {
		if !strings.Contains(card, want) {
			t.Fatalf("card %q lacks %q", card, want)
		}
	}
	if strings.Contains(card, "Task from") || strings.Contains(card, "Status:") {
		t.Fatalf("English in a Russian card: %q", card)
	}
	task.State, task.Error = taskFailed, taskStopped
	if card := p.taskCard(task, app); !strings.Contains(card, "⚠️ Не получилось: вы остановили агента") {
		t.Fatalf("failed card %q", card)
	}
	start := p.taskStartMessage(task, app)
	if !strings.Contains(start, "**Шаги**") || !strings.Contains(start, "**Оплата** Остановись перед") {
		t.Fatalf("start %q", start)
	}
	english := &appTaskRecord{Title: "Buy beans", Instructions: "Open the shop", State: taskRunning, User: personID}
	if card := p.taskCard(english, &appRecord{Name: "Coffee"}); !strings.Contains(card, "Task from Coffee") {
		t.Fatalf("english card %q", card)
	}
}

// The plugin's own progress and timeout texts on a Russian card (review of the vitalik fixes).
func TestAppTaskRussianProgressAndTimeouts(t *testing.T) {
	p, _, _ := taskPlugin(t)
	app := &appRecord{Name: "PSN"}
	task := &appTaskRecord{Title: "Пополнение", Instructions: "Открой страницу", User: personID, State: taskNeedsYou,
		Progress: "You have the page"}
	if card := p.taskCard(task, app); !strings.Contains(card, "Статус: 🙋 Нужны вы: страница у вас") {
		t.Fatalf("card %q", card)
	}
	task.State, task.Progress = taskRunning, "On plati.market"
	if card := p.taskCard(task, app); !strings.Contains(card, "🔄 В работе: На plati.market") {
		t.Fatalf("card %q", card)
	}
	task.Progress = "Выбрано 1500 TL" // the bot's own words stay
	if card := p.taskCard(task, app); !strings.Contains(card, ": Выбрано 1500 TL") {
		t.Fatalf("card %q", card)
	}
	task.State, task.Error = taskFailed, "The agent stopped reporting"
	if card := p.taskCard(task, app); !strings.Contains(card, "Не получилось: агент перестал отвечать") {
		t.Fatalf("card %q", card)
	}
}
