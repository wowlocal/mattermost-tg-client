package main

import (
	"crypto/sha256"

	"encoding/hex"
	"encoding/json"
	"fmt"
	"github.com/mattermost/mattermost/server/public/model"
	"net/http"
	"strings"
	"testing"
	"time"
)

// relevance.go and the relevance parts of apps.go, hub.go, layout.go (relevance/SPEC.md §7): the app's event log
// and state, the person's choices, devices' reports filtered per bot, the lock on push, Hub relevance and scenes.

func relevanceApp(t *testing.T) (*Plugin, *fakeAPI, *hubClock) {
	t.Helper()
	p, api := appsPlugin()
	clock := &hubClock{t: time.UnixMilli(1796450400000)}
	p.now = clock.now
	createApp(t, p, "Coffee", "coffee")
	pushFiles(t, p, "coffee", map[string]string{"index.html": "<p>", "w.html": widgetHTML,
		"relay.json": `{"widgets": [{"id": "buy", "entry": "w.html", "sizes": ["s", "m"]}, {"id": "stock", "entry": "w.html", "sizes": ["s"]}]}`})
	return p, api, clock
}

func postEvents(p *Plugin, actor, app, body string) *responseView {
	return decode(do(p, actor, http.MethodPost, "/v1/apps/"+app+"/events", body))
}

func (a *fakeAPI) eventsNamed(name string) []map[string]any {
	a.mu.Lock()
	defer a.mu.Unlock()
	var out []map[string]any
	for i, e := range a.events {
		if strings.HasPrefix(e, name+">") {
			out = append(out, a.payloads[i])
		}
	}
	return out
}

func TestAppEventsLog(t *testing.T) {
	p, api, clock := relevanceApp(t)
	now := clock.now().UnixMilli()
	body := fmt.Sprintf(`{"device": "iphone", "events": [
		{"id": "e1", "t": %d, "type": "brewed"},
		{"id": "e2", "t": %d, "type": "snooze", "widget": "buy", "props": {"until": %d}},
		{"id": "e3", "t": %d, "type": "from-the-future"},
		{"id": "bad id!", "t": %d, "type": "x"},
		{"id": "e4", "t": %d, "type": "big", "props": {"s": "%s"}},
		{"id": "e5", "t": %d, "type": "ancient"}]}`,
		now-1000, now-500, now+3600_000, now+24*3600_000, now, now, strings.Repeat("x", 300), now-100*24*3600_000)
	v := postEvents(p, personID, "coffee", body)
	if v.code != 200 || v.body["seq"] != 3.0 || fmt.Sprint(v.body["accepted"]) != "[e1 e2 e3]" {
		t.Fatalf("post: %d %s", v.code, v.raw)
	}
	rejected := v.body["rejected"].([]any)
	if len(rejected) != 3 || v.body["ok"] != false {
		t.Fatalf("rejected: %s", v.raw)
	}
	for i, want := range []string{"bad_id", "bad_props", "too_old"} {
		if rejected[i].(map[string]any)["error"] != want {
			t.Fatalf("rejected[%d]: %v", i, rejected[i])
		}
	}
	// Idempotent by id; the bot's events are the bot's.
	v = postEvents(p, botID, "coffee", fmt.Sprintf(`{"device": "anything", "events": [{"id": "e1", "t": %d, "type": "brewed"}, {"id": "b1", "type": "parcel_delivered"}]}`, now))
	if fmt.Sprint(v.body["duplicates"]) != "[e1]" || fmt.Sprint(v.body["accepted"]) != "[b1]" || v.body["seq"] != 4.0 {
		t.Fatalf("again: %s", v.raw)
	}
	changed := api.eventsNamed("app_changed")
	last := changed[len(changed)-1]
	if last["kind"] != "events" || last["seq"] != int64(4) || last["app"] != "coffee" {
		t.Fatalf("event: %v", last)
	}
	// The log: oldest first, after a seq; the future time clamped to the server's; the device recorded.
	g := decode(do(p, personID, http.MethodGet, "/v1/apps/coffee/events?after=1", ""))
	events := g.body["events"].([]any)
	if g.code != 200 || len(events) != 3 || g.body["reset"] != false || g.body["seq"] != 4.0 {
		t.Fatalf("get: %s", g.raw)
	}
	e2, e3, b1 := events[0].(map[string]any), events[1].(map[string]any), events[2].(map[string]any)
	if e2["widget"] != "buy" || e2["props"].(map[string]any)["until"] != float64(now+3600_000) || e2["device"] != "iphone" {
		t.Fatalf("e2: %v", e2)
	}
	if e3["t"] != float64(now) || b1["device"] != "bot" || b1["t"] != float64(now) {
		t.Fatalf("clamp / bot: %v %v", e3, b1)
	}
	// A device ahead of the log (a restarted log) is told to reset.
	if g := decode(do(p, personID, http.MethodGet, "/v1/apps/coffee/events?after=99", "")); g.body["reset"] != true || len(g.body["events"].([]any)) != 4 {
		t.Fatalf("reset: %s", g.raw)
	}
	// Only the person and the app's bot.
	if w := do(p, otherID, http.MethodGet, "/v1/apps/coffee/events", ""); w.Code != http.StatusNotFound {
		t.Fatalf("other user: %d", w.Code)
	}
	if w := do(p, personID, http.MethodPost, "/v1/apps/coffee/events", `{"device": "", "events": [{"id": "x1", "type": "a"}]}`); w.Code != http.StatusBadRequest {
		t.Fatalf("no device: %d", w.Code)
	}
	if w := do(p, personID, http.MethodPost, "/v1/apps/coffee/events", `{"device": "bot", "events": [{"id": "x1", "type": "a"}]}`); w.Code != http.StatusBadRequest {
		t.Fatalf("a device called bot: %d", w.Code)
	}
	// Engagement is counted, not posted; snooze and dismiss are the person's; a float time (Android's JSON) is fine.
	v = postEvents(p, personID, "coffee", fmt.Sprintf(`{"device": "pixel", "events": [{"id": "f1", "t": %d.0, "type": "brewed"}, {"id": "f2", "type": "shown"}]}`, now))
	if fmt.Sprint(v.body["accepted"]) != "[f1]" || !strings.Contains(v.raw, "engagement") {
		t.Fatalf("float t / shown: %s", v.raw)
	}
	if v = postEvents(p, botID, "coffee", `{"events": [{"id": "b9", "type": "snooze", "widget": "buy"}]}`); len(v.body["accepted"].([]any)) != 0 {
		t.Fatalf("a bot snoozed: %s", v.raw)
	}
}

func TestAppEventsRingAndTaskEvents(t *testing.T) {
	p, _, clock := relevanceApp(t)
	for batch := 0; batch < 11; batch++ {
		var list []string
		for i := 0; i < 50; i++ {
			list = append(list, fmt.Sprintf(`{"id": "r%d-%d", "type": "tick"}`, batch, i))
		}
		if v := postEvents(p, personID, "coffee", `{"device": "d", "events": [`+strings.Join(list, ",")+`]}`); v.code != 200 {
			t.Fatalf("batch %d: %s", batch, v.raw)
		}
	}
	// The plugin's own (apptasks.go: task lifecycle) go through appendAppEvent into the same log.
	props, _ := json.Marshal(map[string]any{"task_id": "t1", "title": "Buy beans", "grams": 1000})
	if err := p.appendAppEvent("coffee", appEvent{ID: "t1:3", T: clock.now().UnixMilli(), Type: "buy-beans.done", Props: props, Device: appEventDevice}); err != nil {
		t.Fatal(err)
	}
	_ = p.appendAppEvent("coffee", appEvent{ID: "t1:3", T: clock.now().UnixMilli(), Type: "buy-beans.done", Device: appEventDevice})
	events, _, _ := p.readAppEvents("coffee")
	if len(events) != maxAppEvents || events[0].ID != "r1-1" || events[len(events)-1].Type != "buy-beans.done" || events[len(events)-1].Seq != 551 {
		t.Fatalf("ring: %d first %s last %+v", len(events), events[0].ID, events[len(events)-1])
	}
	// 90 days on, the old ones go with the next write.
	clock.advance(91 * 24 * time.Hour)
	postEvents(p, personID, "coffee", `{"device": "d", "events": [{"id": "late", "type": "tick"}]}`)
	if events, _, _ = p.readAppEvents("coffee"); len(events) != 1 || events[0].Seq != 552 {
		t.Fatalf("after 90 days: %+v", events)
	}
	// A log that does not parse is never overwritten: writes refuse, the bytes stay for a look.
	_, _ = p.API.KVSetWithOptions(appEventsKey("other-app"), []byte(`{not json`), model.PluginKVSetOptions{})
	if err := p.appendAppEvent("other-app", appEvent{ID: "x", T: clock.now().UnixMilli(), Type: "t"}); err == nil {
		t.Fatal("appended to a log that does not parse")
	}
	if raw, _ := p.kvGet(appEventsKey("other-app")); string(raw) != `{not json` {
		t.Fatalf("the unparsable log was overwritten: %s", raw)
	}
	// Deleting the app deletes its log and state.
	do(p, botID, http.MethodDelete, "/v1/apps/coffee", "")
	if raw, _ := p.kvGet(appEventsKey("coffee")); raw != nil {
		t.Fatal("the log outlived the app")
	}
}

func TestAppState(t *testing.T) {
	p, api, clock := relevanceApp(t)
	now := clock.now().UnixMilli()
	put := func(actor, key, body string) *responseView {
		return decode(do(p, actor, http.MethodPut, "/v1/apps/coffee/state/"+key, body))
	}
	v := put(personID, "workout", fmt.Sprintf(`{"value": {"active": true}, "t": %d, "device": "iphone"}`, now))
	if v.code != 200 || v.body["applied"] != true {
		t.Fatalf("put: %s", v.raw)
	}
	etag := v.body["etag"]
	// An older write from another device loses; a tie goes to the larger device id.
	if v = put(personID, "workout", fmt.Sprintf(`{"value": {"active": false}, "t": %d, "device": "ipad"}`, now-1)); v.body["applied"] != false {
		t.Fatalf("older write applied: %s", v.raw)
	}
	if v = put(personID, "workout", fmt.Sprintf(`{"value": 1, "t": %d, "device": "aaa"}`, now)); v.body["applied"] != false {
		t.Fatalf("tie: %s", v.raw)
	}
	if v = put(personID, "workout", fmt.Sprintf(`{"value": 2, "t": %d, "device": "zzz"}`, now)); v.body["applied"] != true || v.body["etag"] == etag {
		t.Fatalf("tie to the larger id: %s", v.raw)
	}
	// A delete is a tombstone: an older write cannot bring the key back.
	if w := do(p, personID, http.MethodDelete, fmt.Sprintf("/v1/apps/coffee/state/workout?t=%d&device=iphone", now+5), ""); w.Code != 200 {
		t.Fatalf("delete: %d %s", w.Code, w.Body.String())
	}
	if v = put(personID, "workout", fmt.Sprintf(`{"value": 3, "t": %d, "device": "zzz"}`, now+1)); v.body["applied"] != false {
		t.Fatalf("resurrected: %s", v.raw)
	}
	g := decode(do(p, botID, http.MethodGet, "/v1/apps/coffee/state", ""))
	item := g.body["items"].(map[string]any)["workout"].(map[string]any)
	if item["value"] != nil || item["device"] != "iphone" {
		t.Fatalf("state: %s", g.raw)
	}
	// The bot writes as "bot"; limits.
	if v = put(botID, "list_count", `{"value": 6}`); v.body["item"].(map[string]any)["device"] != "bot" {
		t.Fatalf("bot: %s", v.raw)
	}
	if v = put(personID, "big", fmt.Sprintf(`{"value": "%s", "device": "d"}`, strings.Repeat("x", 5000))); v.code != http.StatusRequestEntityTooLarge {
		t.Fatalf("4 KB: %s", v.raw)
	}
	for i := 0; i < 9; i++ {
		v = put(personID, fmt.Sprintf("k%d", i), fmt.Sprintf(`{"value": "%s", "device": "d"}`, strings.Repeat("x", 4000)))
	}
	if v.code != http.StatusRequestEntityTooLarge {
		t.Fatalf("32 KB: %s", v.raw)
	}
	if v = put(personID, "bad%20key", `{"value": 1, "device": "d"}`); v.code != http.StatusBadRequest {
		t.Fatalf("key: %s", v.raw)
	}
	// A week on, the tombstone goes with the next write.
	clock.advance(8 * 24 * time.Hour)
	put(personID, "fresh", `{"value": 1, "device": "d"}`)
	if st, _, _ := p.readAppState("coffee"); st.Items["workout"].Device != "" {
		t.Fatalf("the tombstone stayed: %+v", st.Items["workout"])
	}
	ev := api.eventsNamed("app_changed")
	if last := ev[len(ev)-1]; last["kind"] != "state" || last["state_etag"] == nil {
		t.Fatalf("event: %v", last)
	}
}

func report(device, name string, verdicts map[string]any, pins []string, counters map[string]any) string {
	b, _ := json.Marshal(map[string]any{"device": map[string]any{"id": device, "name": name, "form": "phone", "platform": "ios", "tz": "Europe/Moscow"},
		"engine": map[string]any{"ir": 1, "version": "1.0"}, "verdicts": verdicts, "pins": pins, "counters": counters,
		"flapping": []string{}, "shown_now": map[string]any{}})
	return string(b)
}

func TestRelevanceReportsAndTheBotsView(t *testing.T) {
	p, api, clock := relevanceApp(t)
	now := clock.now()
	today := now.Format("2006-01-02")
	old := now.AddDate(0, 0, -20).Format("2006-01-02")
	ancient := now.AddDate(0, 0, -40).Format("2006-01-02")
	hubMine, hubTheirs := "hub:"+botID+".weather", "hub:"+otherID+".news"
	verdicts := map[string]any{
		"widget:coffee/buy": map[string]any{"show": false, "by": "rule", "rule": "stocked", "priority": 50, "reason": "About 19 days of beans left", "until": now.UnixMilli() + 86400000},
		"widget:foreign/x":  map[string]any{"show": true, "by": "rule", "rule": "r", "priority": 50},
		hubMine:             map[string]any{"show": true, "by": "rule", "rule": "rain", "priority": 84, "size": "m"},
		hubTheirs:           map[string]any{"show": true, "by": "none", "priority": 50},
	}
	counters := map[string]any{"widget:coffee/buy": map[string]any{"days": map[string]any{today: map[string]any{"seen": 3, "used": 1}, old: map[string]any{"seen": 9, "used": 0}, ancient: map[string]any{"seen": 50, "used": 50}}}}
	if w := do(p, personID, http.MethodPut, "/v1/relevance/device", report("iphone", "iPhone 18 Pro", verdicts, []string{}, counters)); w.Code != 200 {
		t.Fatalf("report: %d %s", w.Code, w.Body.String())
	}
	ipad := map[string]any{"widget:coffee/stock": map[string]any{"show": true, "by": "pin", "rule": "fine", "priority": 50}}
	ipadCounters := map[string]any{"widget:coffee/buy": map[string]any{"days": map[string]any{today: map[string]any{"seen": 2, "used": 2}}}}
	clock.advance(time.Second)
	do(p, personID, http.MethodPut, "/v1/relevance/device", report("ipad", "iPad", ipad, []string{"widget:coffee/stock", "widget:coffee/buy"}, ipadCounters))
	if len(api.eventsNamed("relevance_changed")) != 2 {
		t.Fatalf("counters events: %v", api.eventsNamed("relevance_changed"))
	}
	// Bad reports: a bad device or body is refused; a bad target is left out and named, the rest kept.
	for _, body := range []string{`{"device": {"id": ""}}`, `{"device": {"id": "bot"}}`, `nope`} {
		if w := do(p, personID, http.MethodPut, "/v1/relevance/device", body); w.Code != http.StatusBadRequest {
			t.Fatalf("bad report %s: %d", body, w.Code)
		}
	}
	clamped := decode(do(p, personID, http.MethodPut, "/v1/relevance/device", `{"device": {"id": "pixel", "form": "phone"}, "engine": {"ir": 1.0},
		"verdicts": {"nonsense": {"show": true}, "widget:coffee/buy": {"show": true, "priority": 72.0, "until": 1e300},
			"widget:coffee/stock": {"show": "yes"}}, "pins": ["widget:coffee/buy", "bogus"], "shown_now": {"app:coffee": -5},
		"counters": {"widget:coffee/buy": {"days": {"`+today+`": {"seen": 1e9, "used": 2.0}}, "last_seen": 9e30}}}`))
	if clamped.code != 200 || clamped.body["ok"] != false || len(clamped.body["rejected"].([]any)) != 3 {
		t.Fatalf("clamped report: %s", clamped.raw)
	}
	got, _, _ := p.readRelReports(personID)
	pixel := got.Devices["pixel"]
	if v := pixel.Verdicts["widget:coffee/buy"]; v.Priority != 72 || v.Until != maxReportMs || len(pixel.Verdicts) != 1 || fmt.Sprint(pixel.Pins) != "[widget:coffee/buy]" || pixel.ShownNow["app:coffee"] != 0 || pixel.Engine.IR != 1 {
		t.Fatalf("pixel: %+v", pixel)
	}
	if c := p.readCounters(personID, "pixel")["widget:coffee/buy"]; c.Days[today].Seen != 1e6 || c.Days[today].Used != 2 || c.LastSeen != maxReportMs {
		t.Fatalf("pixel counters: %+v", c)
	}
	do(p, personID, http.MethodPut, "/v1/relevance/device", `{"device": {"id": "pixel"}, "pins": [], "counters": {}}`)
	if w := do(p, botID, http.MethodPut, "/v1/relevance/device", report("x", "", nil, nil, nil)); w.Code != http.StatusForbidden {
		t.Fatalf("a bot reported: %d", w.Code)
	}
	// The bot sees its own targets only, the Hub's as hub:<slug>, per device, with 14 days of engagement.
	v := decode(do(p, botID, http.MethodGet, "/v1/relevance?user_id="+personID, ""))
	if v.code != 200 {
		t.Fatalf("bot view: %s", v.raw)
	}
	byTarget := map[string]map[string]any{}
	for _, x := range v.body["targets"].([]any) {
		m := x.(map[string]any)
		byTarget[m["target"].(string)] = m
	}
	if len(byTarget) != 3 || byTarget["widget:coffee/buy"] == nil || byTarget["widget:coffee/stock"] == nil || byTarget["hub:weather"] == nil {
		t.Fatalf("targets: %s", v.raw)
	}
	buy := byTarget["widget:coffee/buy"]
	devices := buy["devices"].([]any)
	if len(devices) != 2 {
		t.Fatalf("buy devices: %v", devices)
	}
	var phone, tablet map[string]any
	for _, d := range devices {
		m := d.(map[string]any)
		if m["device"] == "iphone" {
			phone = m
		} else {
			tablet = m
		}
	}
	if phone["show"] != false || phone["rule"] != "stocked" || phone["reason"] != "About 19 days of beans left" || phone["pinned"] != false {
		t.Fatalf("phone: %v", phone)
	}
	if tablet["pinned"] != true || tablet["show"] != nil {
		t.Fatalf("tablet (pinned, no verdict): %v", tablet)
	}
	if eng := buy["engagement_14d"].(map[string]any); eng["seen"] != 5.0 || eng["used"] != 3.0 {
		t.Fatalf("engagement: %v", eng)
	}
	if fmt.Sprint(byTarget["hub:weather"]["devices"].([]any)[0].(map[string]any)["size"]) != "m" {
		t.Fatalf("hub: %v", byTarget["hub:weather"])
	}
	// The person's view: the apps' sequences and the devices' counters (40-day-old days dropped).
	pv := decode(do(p, personID, http.MethodGet, "/v1/relevance", ""))
	if pv.code != 200 || pv.body["apps"].(map[string]any)["coffee"] == nil || len(pv.body["devices"].([]any)) != 3 {
		t.Fatalf("person view: %s", pv.raw)
	}
	if strings.Contains(pv.raw, ancient) || !strings.Contains(pv.raw, old) {
		t.Fatalf("counters not pruned to 30 days: %s", pv.raw)
	}
	if w := do(p, otherID, http.MethodGet, "/v1/relevance?user_id="+personID, ""); w.Code != http.StatusForbidden {
		t.Fatalf("a person read another's: %d", w.Code)
	}
	if dev := v.body["devices"].([]any)[0].(map[string]any); dev["device"] != "ipad" || dev["name"] != "iPad" || dev["tz"] != "Europe/Moscow" {
		t.Fatalf("devices: %v", dev)
	}
	// A bot with nothing on the person's devices learns nothing about them.
	do(p, botID, http.MethodDelete, "/v1/apps/coffee", "")
	if v := decode(do(p, botID, http.MethodGet, "/v1/relevance?user_id="+personID, "")); v.code != 200 || len(v.body["devices"].([]any)) != 0 {
		t.Fatalf("a bot without apps: %s", v.raw)
	}
	// Eight devices at most: the oldest report goes.
	for i := 0; i < 8; i++ {
		clock.advance(time.Second)
		do(p, personID, http.MethodPut, "/v1/relevance/device", report(fmt.Sprintf("d%d", i), "", nil, nil, nil))
	}
	rr, _, _ := p.readRelReports(personID)
	if len(rr.Devices) != 8 || rr.Devices["iphone"] != nil || rr.Devices["ipad"] != nil {
		t.Fatalf("devices: %d", len(rr.Devices))
	}
}

func TestPersonChoices(t *testing.T) {
	p, api, clock := relevanceApp(t)
	now := clock.now().UnixMilli()
	put := func(body string) *responseView {
		return decode(do(p, personID, http.MethodPut, "/v1/relevance/person", body))
	}
	v := put(fmt.Sprintf(`{"device": "iphone", "targets": {"widget:coffee/buy": {"snoozed_until": %d, "t": %d}, "app:coffee": {"show_less": 1, "t": %d}}}`, now+3600_000, now, now))
	if v.code != 200 {
		t.Fatalf("put: %s", v.raw)
	}
	// An older write (another device, offline) loses; a newer one merges into the target.
	put(fmt.Sprintf(`{"device": "ipad", "targets": {"widget:coffee/buy": {"snoozed_until": null, "t": %d}}}`, now-10))
	v = put(fmt.Sprintf(`{"device": "ipad", "targets": {"widget:coffee/buy": {"show_less": 2, "t": %d}}}`, now+1))
	buy := v.body["person"].(map[string]any)["targets"].(map[string]any)["widget:coffee/buy"].(map[string]any)
	if buy["snoozed_until"] != float64(now+3600_000) || buy["show_less"] != 2.0 || buy["device"] != "ipad" {
		t.Fatalf("merge: %s", v.raw)
	}
	// The bot sees them; a snooze that ended is gone.
	bv := decode(do(p, botID, http.MethodGet, "/v1/relevance?user_id="+personID, ""))
	if !strings.Contains(bv.raw, `"show_less":2`) || !strings.Contains(bv.raw, fmt.Sprintf(`"snoozed_until":%d`, now+3600_000)) {
		t.Fatalf("bot view: %s", bv.raw)
	}
	clock.advance(2 * time.Hour)
	pv := decode(do(p, personID, http.MethodGet, "/v1/relevance", ""))
	if strings.Contains(pv.raw, "snoozed_until") {
		t.Fatalf("an ended snooze stays: %s", pv.raw)
	}
	// Clearing both clears the target; bad input.
	v = put(fmt.Sprintf(`{"device": "iphone", "targets": {"app:coffee": {"show_less": 0, "t": %d}}}`, clock.now().UnixMilli()))
	if _, has := v.body["person"].(map[string]any)["targets"].(map[string]any)["app:coffee"]; has {
		t.Fatalf("cleared: %s", v.raw)
	}
	for _, body := range []string{`{"device": "d", "targets": {"nonsense": {"t": 1}}}`, `{"device": "d", "targets": {"app:coffee": {"show_less": 4}}}`, `{}`,
		`{"targets": {"app:coffee": {"show_less": 1}}}`, `{"device": "server", "targets": {"app:coffee": {"show_less": 1}}}`} {
		if v := put(body); v.code != http.StatusBadRequest {
			t.Fatalf("%s: %d", body, v.code)
		}
	}
	// null clears a field; a cleared target keeps its time, so a delayed older write cannot bring it back.
	t0 := clock.now().UnixMilli()
	put(fmt.Sprintf(`{"device": "iphone", "targets": {"widget:coffee/stock": {"snoozed_until": %d, "t": %d}}}`, t0+3600_000, t0-100))
	v = put(fmt.Sprintf(`{"device": "ipad", "targets": {"widget:coffee/stock": {"snoozed_until": null, "t": %d}}}`, t0))
	if strings.Contains(v.raw, "widget:coffee/stock") {
		t.Fatalf("null did not clear: %s", v.raw)
	}
	v = put(fmt.Sprintf(`{"device": "iphone", "targets": {"widget:coffee/stock": {"snoozed_until": %d, "t": %d}}}`, t0+3600_000, t0-100))
	if strings.Contains(v.raw, "widget:coffee/stock") {
		t.Fatalf("a delayed older write brought it back: %s", v.raw)
	}
	if v = put(`{"device": "d", "targets": {"app:coffee": {"snoozed_until": "soon"}}}`); v.code != http.StatusBadRequest {
		t.Fatalf("bad snoozed_until: %s", v.raw)
	}
	if w := do(p, botID, http.MethodPut, "/v1/relevance/person", `{"targets": {"app:coffee": {"show_less": 1}}}`); w.Code != http.StatusForbidden {
		t.Fatalf("a bot wrote the person's choices: %d", w.Code)
	}
	ev := api.eventsNamed("relevance_changed")
	if len(ev) < 3 || ev[len(ev)-1]["kind"] != "person" {
		t.Fatalf("events: %v", ev)
	}
}

func lockFor(source string, widgetSpec string) string {
	sum := sha256.Sum256([]byte(source))
	return `{"v": 1, "ir": 1, "compiler": "relex-py/1.0.0", "source_sha256": "` + hex.EncodeToString(sum[:]) + `",
		"widgets": {"buy": {"hash": "0123456789abcdef", "spec": ` + widgetSpec + `}}}`
}

const goodSpec = `{"v": 1, "track": {}, "lets": {"left": ["/", ["runout_in", "beans"], 86400000]},
	"rules": [{"id": "low", "when": ["<=", ["var", "left"], 4], "do": "show", "priority": ["scale", ["var", "left"], 4, 0, 60, 90],
	"reason": ["Beans for ", {"ir": ["ago", ["runout_in", "beans"]]}]}], "otherwise": {"id": "otherwise", "do": "hide", "reason": ["Plenty"]}, "group": null}`

func TestPushChecksTheLock(t *testing.T) {
	p, _, _ := relevanceApp(t)
	source := `{"widgets": {"buy": {"rules": []}}}`
	base := map[string]string{"index.html": "<p>", "w.html": widgetHTML,
		"relay.json": `{"widgets": [{"id": "buy", "entry": "w.html", "sizes": ["s", "m"]}]}`}
	with := func(extra map[string]string) map[string]string {
		files := map[string]string{}
		for k, v := range base {
			files[k] = v
		}
		for k, v := range extra {
			files[k] = v
		}
		return files
	}
	code, out := pushFiles(t, p, "coffee", with(map[string]string{"relevance.json": source, "relevance.lock.json": lockFor(source, goodSpec)}))
	if code != 200 {
		t.Fatalf("push: %d %v", code, out)
	}
	rel := out["version"].(map[string]any)["relevance"].(map[string]any)
	if fmt.Sprint(rel["widgets"]) != "[buy]" || rel["compiler"] != "relex-py/1.0.0" {
		t.Fatalf("version's relevance: %v", rel)
	}
	for name, files := range map[string]map[string]string{
		"no lock":        with(map[string]string{"relevance.json": source}),
		"stale lock":     with(map[string]string{"relevance.json": source + " ", "relevance.lock.json": lockFor(source, goodSpec)}),
		"unknown widget": with(map[string]string{"relevance.json": source, "relevance.lock.json": strings.Replace(lockFor(source, goodSpec), `"buy"`, `"nope"`, 1)}),
		"bad IR":         with(map[string]string{"relevance.json": source, "relevance.lock.json": lockFor(source, strings.Replace(goodSpec, `"scale"`, `"pow"`, 1))}),
		"newer IR":       with(map[string]string{"relevance.json": source, "relevance.lock.json": strings.Replace(lockFor(source, goodSpec), `"ir": 1`, `"ir": 2`, 1)}),
		"not JSON":       with(map[string]string{"relevance.json": source, "relevance.lock.json": "{"}),
	} {
		code, out := pushFiles(t, p, "coffee", files)
		if code != http.StatusBadRequest || out["error"] != "bad_relevance" {
			t.Fatalf("%s: %d %v", name, code, out)
		}
	}
	// A rollback to the version with the lock keeps its relevance info.
	w := do(p, botID, http.MethodPost, "/v1/apps/coffee/rollback", `{"version": "v2"}`)
	if !strings.Contains(w.Body.String(), `"relevance":{"source_sha256"`) {
		t.Fatalf("rollback: %s", w.Body.String())
	}
}

func TestHubRelevanceAndScenes(t *testing.T) {
	p, api, _ := hubPlugin(t)
	// A compiled spec is checked; 0.13.0's opaque hints are kept as they were.
	if v := hubPost(p, botID, map[string]any{"slug": "weather", "relevance": json.RawMessage(goodSpec)}); v.code != 200 {
		t.Fatalf("spec: %s", v.raw)
	}
	if v := hubPost(p, botID, map[string]any{"slug": "news", "relevance": map[string]any{"topic": "news"}}); v.code != 200 {
		t.Fatalf("hints: %s", v.raw)
	}
	bad := strings.Replace(goodSpec, `"scale"`, `"pow"`, 1)
	if v := hubPost(p, botID, map[string]any{"slug": "weather", "relevance": json.RawMessage(bad)}); v.code != http.StatusBadRequest || !strings.Contains(v.raw, "unknown function pow()") {
		t.Fatalf("bad spec: %s", v.raw)
	}
	if v := hubPatch(p, "weather", map[string]any{"relevance": map[string]any{"v": 2, "rules": []any{}}}); v.code != http.StatusBadRequest {
		t.Fatalf("IR 2: %s", v.raw)
	}
	big := map[string]any{"v": 1, "rules": []any{}, "otherwise": map[string]any{"reason": []any{strings.Repeat("x", 6000)}}}
	if v := hubPatch(p, "weather", map[string]any{"relevance": big}); v.code != 200 {
		t.Fatalf("a 6 KB spec (the limit is 8 KB now): %s", v.raw)
	}
	// Scenes.
	scenes := `{"v": 1, "lets": {}, "scenes": [{"id": "morning", "name": "Morning", "when": ["==", ["var", "daypart"], "morning"], "priority": 72,
		"slots": [{"widget": "weather", "size": "m"}]}], "otherwise": {"slots": "all"}}`
	put := func(actor, s string) *responseView {
		return decode(do(p, actor, http.MethodPut, "/v1/hub/scenes", `{"user_id": "`+personID+`", "channel_id": "`+channelID+`", "scenes": `+s+`}`))
	}
	if v := put(botID, scenes); v.code != 200 || v.body["scenes"] == nil {
		t.Fatalf("scenes: %s", v.raw)
	}
	ev := api.hubEvents()
	if last := ev[len(ev)-1]; last["kind"] != "scenes" || last["bot"] != botID {
		t.Fatalf("event: %v", last)
	}
	n := len(api.hubEvents())
	if v := put(botID, scenes); v.code != 200 || len(api.hubEvents()) != n {
		t.Fatalf("the same scenes again: %s", v.raw)
	}
	if !strings.Contains(decode(do(p, personID, http.MethodGet, "/v1/hub", "")).raw, `"scenes":{"`+botID+`":{"v":1`) {
		t.Fatal("the person's hub has no scenes")
	}
	if !strings.Contains(decode(do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID+"&channel_id="+channelID, "")).raw, `"scenes":{"v":1`) {
		t.Fatal("the bot's hub has no scenes")
	}
	if v := put(botID, `{"v": 1, "scenes": [{"id": "a", "when": ["nope"], "slots": []}]}`); v.code != http.StatusBadRequest || v.body["error"] != "bad_relevance" {
		t.Fatalf("bad scenes: %s", v.raw)
	}
	if v := put(personID, scenes); v.code != http.StatusForbidden {
		t.Fatalf("a person set scenes: %s", v.raw)
	}
	if v := put(botID, "null"); v.code != 200 || strings.Contains(decode(do(p, personID, http.MethodGet, "/v1/hub", "")).raw, `"scenes"`) {
		t.Fatalf("null: %s", v.raw)
	}
}

func TestLayoutWarnsAboutPins(t *testing.T) {
	p, _ := layoutApps(t)
	do(p, personID, http.MethodPut, "/v1/relevance/device", report("iphone", "iPhone", nil, []string{"widget:notes/count"}, nil))
	code, out := putLayout(p, layoutBody(`, "tiles": [{"tile": "widget", "app": "notes", "widget": "today"}, {"tile": "widget", "app": "board", "widget": "x"}, {"tile": "app", "app": "notes"}], "hidden": [{"tile": "widget", "app": "notes", "widget": "count"}]`))
	if code != 200 || !strings.Contains(fmt.Sprint(out["warnings"]), "widget:notes/count stays shown on iPhone") {
		t.Fatalf("%d %v", code, out)
	}
}

func relCommand(id, action string, args map[string]any) string {
	b, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": action,
		"args": args, "timeout_ms": 5000})
	return string(b)
}

// sentArgs: the args the device got with the last command event.
func (a *fakeAPI) sentArgs(t *testing.T) map[string]any {
	t.Helper()
	ev := a.eventsNamed("command")
	if len(ev) == 0 {
		t.Fatal("no command event")
	}
	var args map[string]any
	if err := json.Unmarshal([]byte(ev[len(ev)-1]["args"].(string)), &args); err != nil {
		t.Fatal(err)
	}
	return args
}

func TestRelevanceCommands(t *testing.T) {
	p, api := newV2(onlineAPI()), (*fakeAPI)(nil)
	api = p.API.(*fakeAPI)
	// No app and no Hub widget: a snapshot has nothing of the bot's to show.
	if v := decode(do(p, botID, "POST", "/v2/commands?wait=0", relCommand("rrrrrrrr-aaaa-4bbb-8ccc-000000000001", "relevance_snapshot", map[string]any{"surface": "apps"}))); v.code != 404 || v.str("error") != "no_targets" {
		t.Fatalf("no targets: %d %s", v.code, v.raw)
	}
	createApp(t, p, "Coffee", "coffee")
	pushFiles(t, p, "coffee", map[string]string{"index.html": "<p>", "w.html": widgetHTML,
		"relay.json": `{"widgets": [{"id": "buy", "entry": "w.html", "sizes": ["s"]}]}`})
	n := 2
	send := func(action string, args map[string]any) *responseView {
		n++
		return decode(do(p, botID, "POST", "/v2/commands?wait=0", relCommand(fmt.Sprintf("rrrrrrrr-aaaa-4bbb-8ccc-%012d", n), action, args)))
	}
	// explain: the bot's own target, the bot added; another's refused.
	if v := send("relevance_explain", map[string]any{"target": "widget:coffee/buy", "at": 1796450400000, "surface": "hub"}); v.code >= 300 {
		t.Fatalf("explain: %d %s", v.code, v.raw)
	}
	if args := api.sentArgs(t); args["target"] != "widget:coffee/buy" || args["bot"] != botID || args["at"] != 1796450400000.0 || args["surface"] != "hub" {
		t.Fatalf("explain args: %v", args)
	}
	for _, target := range []string{"widget:tea/buy", "app:tea", "hub:build", "nonsense"} {
		v := send("relevance_explain", map[string]any{"target": target})
		if v.code != 404 && v.code != 400 {
			t.Fatalf("%s: %d %s", target, v.code, v.raw)
		}
	}
	if v := send("relevance_explain", map[string]any{"target": "app:coffee", "surface": "desk"}); v.code != 400 {
		t.Fatalf("surface: %d", v.code)
	}
	// A Hub widget: the person-side key.
	hubPost(p, botID, nil)
	if v := send("relevance_explain", map[string]any{"target": "hub:build"}); v.code >= 300 {
		t.Fatalf("hub explain: %s", v.raw)
	}
	if args := api.sentArgs(t); args["target"] != "hub:"+botID+".build" {
		t.Fatalf("hub target: %v", args)
	}
	// snapshot: with only the bot's own apps and Hub widgets.
	with := map[string]any{"events": []any{map[string]any{"app": "coffee", "type": "buy-beans.done", "props": map[string]any{"grams": 1000}}},
		"data":  []any{map[string]any{"app": "coffee", "key": "order", "value": map[string]any{"id": "A1"}}, map[string]any{"hub": "build", "value": map[string]any{"v": 1}}},
		"state": []any{map[string]any{"app": "coffee", "key": "n", "value": 6}}}
	if v := send("relevance_snapshot", map[string]any{"surface": "hub", "theme": "dark", "with": with}); v.code >= 300 {
		t.Fatalf("snapshot: %s", v.raw)
	}
	if args := api.sentArgs(t); args["surface"] != "hub" || args["theme"] != "dark" || args["bot"] != botID || args["with"] == nil {
		t.Fatalf("snapshot args: %v", args)
	}
	for name, bad := range map[string]map[string]any{
		"surface":       {"surface": "desk"},
		"foreign app":   {"surface": "apps", "with": map[string]any{"events": []any{map[string]any{"app": "tea", "type": "x"}}}},
		"foreign hub":   {"surface": "hub", "with": map[string]any{"data": []any{map[string]any{"hub": "news", "value": 1}}}},
		"unknown list":  {"surface": "apps", "with": map[string]any{"pins": []any{}}},
		"no app":        {"surface": "apps", "with": map[string]any{"state": []any{map[string]any{"key": "n", "value": 1}}}},
		"bad event":     {"surface": "apps", "with": map[string]any{"events": []any{map[string]any{"app": "coffee", "type": "bad type!"}}}},
		"bad state key": {"surface": "apps", "with": map[string]any{"state": []any{map[string]any{"app": "coffee", "key": "a b"}}}},
	} {
		if v := send("relevance_snapshot", bad); v.code != 400 && v.code != 404 {
			t.Fatalf("%s: %d %s", name, v.code, v.raw)
		}
	}
	// The device features: an older Relay is refused the claim.
	id := fmt.Sprintf("rrrrrrrr-aaaa-4bbb-8ccc-%012d", n+1)
	decode(do(p, botID, "POST", "/v2/commands?wait=0", relCommand(id, "relevance_snapshot", map[string]any{"surface": "apps"})))
	if a := ackWith(p, id, deviceA, `["widget_snapshot","hub_snapshot"]`); a.code != 409 {
		t.Fatalf("old device: %d %s", a.code, a.raw)
	}
	if a := ackWith(p, id, deviceB, `["relevance_snapshot"]`); a.code != 200 {
		t.Fatalf("capable device: %d %s", a.code, a.raw)
	}
	// widget_snapshot with a face needs widget_snapshot_face.
	id = fmt.Sprintf("rrrrrrrr-aaaa-4bbb-8ccc-%012d", n+2)
	decode(do(p, botID, "POST", "/v2/commands?wait=0", relCommand(id, "widget_snapshot", map[string]any{"app": "coffee", "widget": "buy", "face": "ordering"})))
	if a := ackWith(p, id, deviceA, `["widget_snapshot"]`); a.code != 409 {
		t.Fatalf("face on an older device: %d %s", a.code, a.raw)
	}
	if a := ackWith(p, id, deviceB, `["widget_snapshot","widget_snapshot_face"]`); a.code != 200 {
		t.Fatalf("face device: %d %s", a.code, a.raw)
	}
	if v := decode(do(p, botID, "GET", "/v2/config", "")); !strings.Contains(v.raw, "relevance_snapshot") || !strings.Contains(v.raw, "widget_snapshot_face") {
		t.Fatalf("config: %s", v.raw)
	}
}
