package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

// Live Hub cards (docs/relay-hub-live.md §1, §10; plugin 0.16.6, feature hub_live): a template card names an Apps
// widget of the same bot and person as its source; the person's devices write its fields with PUT …/live, stamped by
// the server, without moving the person's rev.

const liveManifest = `{"page": false, "widgets": [
	{"id": "status", "entry": "status.html", "sizes": ["s", "m"]},
	{"id": "streak", "entry": "streak.html", "sizes": ["s"]}
]}`

// livePlugin: a Hub plugin with the bot's widget-only app "pulse" (widgets status and streak) for the person.
func livePlugin(t *testing.T) (*Plugin, *fakeAPI, *hubClock) {
	t.Helper()
	p, api, clock := hubPlugin(t)
	createApp(t, p, "Pulse", "pulse")
	if code, out := pushFiles(t, p, "pulse", map[string]string{"status.html": widgetHTML, "streak.html": widgetHTML,
		"relay.json": liveManifest}); code != http.StatusOK {
		t.Fatalf("push: %d %v", code, out)
	}
	return p, api, clock
}

func liveSource(extra map[string]any) map[string]any {
	l := map[string]any{"app": "pulse", "widget": "status"}
	for k, v := range extra {
		l[k] = v
	}
	return l
}

func liveWrite(p *Plugin, actor, bot, slug string, body map[string]any) *responseView {
	b, _ := json.Marshal(body)
	return decode(do(p, actor, http.MethodPut, "/v1/hub/widgets/"+bot+"/"+slug+"/live", string(b)))
}

func personWidget(t *testing.T, p *Plugin, slug string) map[string]any {
	t.Helper()
	for _, raw := range personHub(t, p)["widgets"].([]any) {
		if w := raw.(map[string]any); w["slug"] == slug {
			return w
		}
	}
	t.Fatalf("no widget %s in the person's Hub", slug)
	return nil
}

func putRecord(t *testing.T, p *Plugin, rec appRecord) {
	t.Helper()
	raw, _ := json.Marshal(rec)
	if ok, err := p.kvSet(appKey(rec.ID), nil, raw, 0); err != nil || !ok {
		t.Fatalf("app record %s: %v", rec.ID, err)
	}
}

func TestHubLiveBindAndValidation(t *testing.T) {
	p, api, clock := livePlugin(t)
	cfg := decode(do(p, botID, http.MethodGet, "/v2/config", ""))
	if f := fmt.Sprint(cfg.body["features"]); !strings.Contains(f, "hub_live") {
		t.Fatalf("features %v", f)
	}
	v := hubPost(p, botID, map[string]any{"live": liveSource(nil)})
	if v.code != 200 || v.body["warning"] != nil {
		t.Fatalf("post: %d %s", v.code, v.raw)
	}
	if got := fmt.Sprint(v.body["widget"].(map[string]any)["live"]); got != "map[app:pulse every:900 widget:status]" {
		t.Fatalf("answer's live %s", got)
	}
	w := personWidget(t, p, "build")
	if fmt.Sprint(w["live"]) != "map[app:pulse every:900 widget:status]" || w["checked_at"] != nil {
		t.Fatalf("listed %v", w)
	}
	bot := decode(do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID+"&channel_id="+channelID, ""))
	if !strings.Contains(bot.raw, `"live":{"app":"pulse","widget":"status","every":900}`) {
		t.Fatalf("the bot's list: %s", bot.raw)
	}

	// Refusals.
	putRecord(t, p, appRecord{ID: "foreign", User: personID, Bot: otherID, Name: "F"})
	putRecord(t, p, appRecord{ID: "theirs", User: otherID, Bot: botID, Name: "T"})
	putRecord(t, p, appRecord{ID: "gone", User: personID, Bot: botID, Name: "G", Deleted: true})
	for name, c := range map[string]struct {
		in    map[string]any
		code  string
		inRaw string
	}{
		"raw html":       {map[string]any{"template": nil, "fields": nil, "live": liveSource(nil)}, "bad_widget", "template widget"},
		"no app":         {map[string]any{"live": map[string]any{"widget": "status"}}, "bad_widget", "live is"},
		"not an object":  {map[string]any{"live": "pulse/status"}, "bad_widget", "live is"},
		"bad widget id":  {map[string]any{"live": liveSource(map[string]any{"widget": "Status!"})}, "bad_widget", "live.widget"},
		"bad app id":     {map[string]any{"live": liveSource(map[string]any{"app": "a/b"})}, "bad_widget", "live.app"},
		"unknown app":    {map[string]any{"live": liveSource(map[string]any{"app": "nope"})}, "unknown_app", "nope"},
		"another bot's":  {map[string]any{"live": liveSource(map[string]any{"app": "foreign"})}, "unknown_app", "foreign"},
		"another person": {map[string]any{"live": liveSource(map[string]any{"app": "theirs"})}, "unknown_app", "theirs"},
		"deleted app":    {map[string]any{"live": liveSource(map[string]any{"app": "gone"})}, "unknown_app", "gone"},
		"unknown widget": {map[string]any{"live": liveSource(map[string]any{"widget": "today"})}, "unknown_widget", "status, streak"},
		"every too low":  {map[string]any{"live": liveSource(map[string]any{"every": 299})}, "bad_widget", "live.every"},
		"every too high": {map[string]any{"live": liveSource(map[string]any{"every": 86401})}, "bad_widget", "live.every"},
		"every fraction": {map[string]any{"live": liveSource(map[string]any{"every": 600.5})}, "bad_widget", "live.every"},
		"every as text":  {map[string]any{"live": liveSource(map[string]any{"every": "15m"})}, "bad_widget", "live is"},
	} {
		v := hubPost(p, botID, mergeInput(map[string]any{"slug": "probe"}, c.in))
		if v.code != 400 || v.str("error") != c.code || !strings.Contains(v.raw, c.inRaw) {
			t.Errorf("%s: %d %s", name, v.code, v.raw)
		}
	}
	if v := hubPost(p, botID, map[string]any{"slug": "probe", "live": liveSource(map[string]any{"widget": "today"})}); fmt.Sprint(v.body["widgets"]) != "[status streak]" {
		t.Errorf("unknown_widget lists the ids: %s", v.raw)
	}
	// The bounds of every are allowed.
	for _, every := range []int{300, 86400} {
		v := hubPost(p, botID, map[string]any{"slug": "edge", "live": liveSource(map[string]any{"every": every, "widget": "streak"})})
		if v.code != 200 || v.body["widget"].(map[string]any)["live"].(map[string]any)["every"] != float64(every) {
			t.Errorf("every %d: %d %s", every, v.code, v.raw)
		}
	}
	// An app with no version yet: accepted with a warning.
	createApp(t, p, "Later", "later")
	v = hubPost(p, botID, map[string]any{"slug": "later", "live": map[string]any{"app": "later", "widget": "x"}})
	if v.code != 200 || !strings.Contains(v.str("warning"), "no version yet") {
		t.Fatalf("no head: %d %s", v.code, v.raw)
	}

	// PATCH: a new source (a meta event), unbind with null, raw html drops it, live on raw html refused.
	before := len(api.hubEvents())
	v = hubPatch(p, "build", map[string]any{"live": liveSource(map[string]any{"widget": "streak", "every": 3600})})
	if v.code != 200 || fmt.Sprint(personWidget(t, p, "build")["live"]) != "map[app:pulse every:3600 widget:streak]" {
		t.Fatalf("patch live: %d %s", v.code, v.raw)
	}
	if ev := api.hubEvents(); len(ev) != before+1 || ev[len(ev)-1]["meta"] != true {
		t.Fatalf("a binding change is a meta event: %v", ev[before:])
	}
	if v := hubPatch(p, "build", map[string]any{"live": liveSource(map[string]any{"app": "foreign"})}); v.code != 400 || v.str("error") != "unknown_app" {
		t.Fatalf("patch to another bot's app: %d %s", v.code, v.raw)
	}
	if v := hubPatch(p, "build", map[string]any{"live": nil}); v.code != 200 || personWidget(t, p, "build")["live"] != nil {
		t.Fatalf("unbind: %d %s", v.code, v.raw)
	}
	hubPatch(p, "build", map[string]any{"live": liveSource(nil)})
	clock.advance(3 * time.Second) // the fields go: a data change (the bot's 2 s limit)
	if v := hubPatch(p, "build", map[string]any{"template": "", "html": "<b>raw</b>"}); v.code != 200 || personWidget(t, p, "build")["live"] != nil {
		t.Fatalf("raw html keeps live: %d %s", v.code, v.raw)
	}
	if v := hubPatch(p, "build", map[string]any{"live": liveSource(nil)}); v.code != 400 || v.str("error") != "bad_widget" {
		t.Fatalf("live on raw html: %d %s", v.code, v.raw)
	}
	// A re-post without live has none.
	hubPost(p, botID, map[string]any{"slug": "edge"})
	if personWidget(t, p, "edge")["live"] != nil {
		t.Fatal("a re-post without live kept it")
	}
}

// mergeInput: base with in's keys (nil values kept as nil, so hubPost drops them).
func mergeInput(base, in map[string]any) map[string]any {
	out := map[string]any{}
	for k, v := range base {
		out[k] = v
	}
	for k, v := range in {
		out[k] = v
	}
	return out
}

func TestHubLiveDeviceWrite(t *testing.T) {
	p, api, clock := livePlugin(t)
	hubPost(p, botID, map[string]any{"fields": map[string]any{"title": "Pressure", "value": 1, "unit": "бар"},
		"live": liveSource(nil)})
	start := personWidget(t, p, "build")
	rev := personHub(t, p)["rev"]
	events := len(api.hubEvents())
	now := clock.t.UnixMilli()

	// A new value: title kept, data mirrors the fields, a new data_rev, the stamp now − age_ms; no rev, no dot.
	v := liveWrite(p, personID, botID, "build", map[string]any{"fields": map[string]any{"value": 1.4, "unit": "бар", "tone": "ok"}, "age_ms": 5000})
	if v.code != 200 || v.body["changed"] != true || v.body["checked_at"] != float64(now-5000) ||
		v.body["data_rev"].(float64) <= start["data_rev"].(float64) {
		t.Fatalf("write: %d %s", v.code, v.raw)
	}
	w := personWidget(t, p, "build")
	f := w["fields"].(map[string]any)
	if f["title"] != "Pressure" || f["value"] != 1.4 || f["tone"] != "ok" || fmt.Sprint(w["data"]) != fmt.Sprint(w["fields"]) ||
		w["checked_at"] != float64(now-5000) || w["data_rev"] != v.body["data_rev"] {
		t.Fatalf("stored %v", w)
	}
	if got := personHub(t, p)["rev"]; got != rev {
		t.Fatalf("the person's rev moved: %v → %v", rev, got)
	}
	ev := api.hubEvents()
	if len(ev) != events+1 {
		t.Fatalf("events %v", ev[events:])
	}
	e := ev[len(ev)-1]
	if _, has := e["rev"]; has || e["kind"] != "update" || e["checked_at"] != now-5000 || e["data_rev"] != int(v.body["data_rev"].(float64)) ||
		e["fields"] == nil || e["data"] == nil || e["id"] != botID+".build" || e["meta"] != nil {
		t.Fatalf("event %v", e)
	}
	// Raw bytes: the title goes first, the device's keys follow in its order (json.Marshal sorts the test's map).
	if b, _, _ := p.readHubBody(personID, botID, "build"); string(b.Fields) != `{"title":"Pressure","tone":"ok","unit":"бар","value":1.4}` {
		t.Fatalf("stored fields %s", b.Fields)
	}

	// At most one device write per 20 s per widget.
	clock.advance(5 * time.Second)
	v = liveWrite(p, personID, botID, "build", map[string]any{"fields": map[string]any{"value": 1.5}, "age_ms": 0})
	if v.code != 429 || v.str("error") != "rate_limited" || v.body["retry_after_ms"] != 15000.0 || v.body["retry_after"] != 15.0 {
		t.Fatalf("rate: %d %s", v.code, v.raw)
	}
	// The bot's own 2 s limit is separate: its fields write goes through, and never moves checked_at.
	botFields := map[string]any{"title": "Pressure", "value": 1.4, "unit": "бар", "tone": "ok", "caption": "from the bot"}
	if v := hubPatch(p, "build", map[string]any{"fields": botFields}); v.code != 200 {
		t.Fatalf("bot write: %d %s", v.code, v.raw)
	}
	if w := personWidget(t, p, "build"); w["checked_at"] != float64(now-5000) || w["fields"].(map[string]any)["caption"] != "from the bot" {
		t.Fatalf("after the bot's write %v", w)
	}

	// The same fields (key order aside): only checked_at and updated_at move.
	clock.advance(20 * time.Second)
	dataRev := personWidget(t, p, "build")["data_rev"]
	events = len(api.hubEvents())
	same := map[string]any{"caption": "from the bot", "tone": "ok", "unit": "бар", "value": 1.4, "title": "Pressure"}
	v = liveWrite(p, personID, botID, "build", map[string]any{"fields": same, "age_ms": 0})
	now = clock.t.UnixMilli()
	if v.code != 200 || v.body["changed"] != false || v.body["data_rev"] != dataRev || v.body["checked_at"] != float64(now) {
		t.Fatalf("unchanged: %d %s", v.code, v.raw)
	}
	if w := personWidget(t, p, "build"); w["checked_at"] != float64(now) || w["updated_at"] != float64(now) || w["data_rev"] != dataRev {
		t.Fatalf("unchanged stored %v", w)
	}
	ev = api.hubEvents()
	if len(ev) != events+1 || ev[len(ev)-1]["fields"] != nil || ev[len(ev)-1]["data"] != nil || ev[len(ev)-1]["checked_at"] != now {
		t.Fatalf("checked-only event %v", ev[events:])
	}
	if _, has := ev[len(ev)-1]["rev"]; has {
		t.Fatal("a check moved the rev")
	}

	// Not newer than the stored stamp: stale, nothing changes, no event (another device was there first).
	clock.advance(30 * time.Second)
	events = len(api.hubEvents())
	v = liveWrite(p, personID, botID, "build", map[string]any{"fields": map[string]any{"value": 9}, "age_ms": 30000})
	if v.code != 200 || v.body["stale"] != true || v.body["checked_at"] != float64(now) {
		t.Fatalf("stale: %d %s", v.code, v.raw)
	}
	if w := personWidget(t, p, "build"); w["fields"].(map[string]any)["value"] != 1.4 || len(api.hubEvents()) != events {
		t.Fatalf("a stale write changed something: %v", w)
	}
	// A stamp is never in the future (negative age) nor before 1970 (age beyond now: stale).
	v = liveWrite(p, personID, botID, "build", map[string]any{"fields": same, "age_ms": -60000})
	if v.code != 200 || v.body["checked_at"] != float64(clock.t.UnixMilli()) {
		t.Fatalf("negative age: %d %s", v.code, v.raw)
	}
	clock.advance(21 * time.Second)
	if v := liveWrite(p, personID, botID, "build", map[string]any{"fields": same, "age_ms": 1e15}); v.code != 200 || v.body["stale"] != true {
		t.Fatalf("age beyond now: %d %s", v.code, v.raw)
	}

	// Field checks (the template's rules and 1024 bytes, the stored title included).
	for name, body := range map[string]map[string]any{
		"no fields":          {"age_ms": 0},
		"null fields":        {"fields": nil},
		"not an object":      {"fields": []any{1}},
		"no value":           {"fields": map[string]any{"unit": "бар"}},
		"bad tone":           {"fields": map[string]any{"value": 1, "tone": "red"}},
		"too big":            {"fields": map[string]any{"value": 1, "caption": strings.Repeat("x", 1100)}},
		"too big with title": {"fields": map[string]any{"value": 1, "caption": strings.Repeat("x", 990)}},
	} {
		if v := liveWrite(p, personID, botID, "build", body); v.code != 400 || v.str("error") != "bad_fields" || v.str("detail") == "" {
			t.Errorf("%s: %d %s", name, v.code, v.raw)
		}
	}

	// A re-post clears checked_at (and keeps the source as given).
	clock.advance(3 * time.Second)
	hubPost(p, botID, map[string]any{"fields": map[string]any{"title": "Pressure", "value": 1}, "live": liveSource(nil)})
	if w := personWidget(t, p, "build"); w["checked_at"] != nil || w["live"] == nil {
		t.Fatalf("re-post %v", w)
	}

	// Who and what: the person's own live widget only.
	hubPost(p, botID, map[string]any{"slug": "static"})
	for name, c := range map[string]struct {
		actor, bot, slug string
		code             int
		err              string
	}{
		"not live":      {personID, botID, "static", 409, "not_live"},
		"unknown slug":  {personID, botID, "nope", 404, "hub_widget_not_found"},
		"other person":  {otherID, botID, "build", 404, "hub_widget_not_found"},
		"the bot":       {botID, botID, "build", 404, "hub_widget_not_found"},
		"bad bot id":    {personID, "x", "build", 404, "hub_widget_not_found"},
		"another bot's": {personID, otherID, "build", 404, "hub_widget_not_found"},
	} {
		v := liveWrite(p, c.actor, c.bot, c.slug, map[string]any{"fields": map[string]any{"value": 2}, "age_ms": 0})
		if v.code != c.code || v.str("error") != c.err {
			t.Errorf("%s: %d %s", name, v.code, v.raw)
		}
	}
	if r := do(p, personID, http.MethodPost, "/v1/hub/widgets/"+botID+"/build/live", `{"fields":{"value":2}}`); r.Code != 404 {
		t.Fatalf("POST is not the route: %d", r.Code)
	}

	// A muted bot's card: stored, no event.
	clock.advance(25 * time.Second)
	do(p, personID, http.MethodPut, "/v1/hub/mute", `{"bot":"`+botID+`","muted":true}`)
	events = len(api.hubEvents())
	if v := liveWrite(p, personID, botID, "build", map[string]any{"fields": map[string]any{"value": 3}, "age_ms": 0}); v.code != 200 || v.body["changed"] != true {
		t.Fatalf("muted write: %d %s", v.code, v.raw)
	}
	if len(api.hubEvents()) != events {
		t.Fatalf("a muted bot's card sent an event: %v", api.hubEvents()[events:])
	}
	if w := personWidget(t, p, "build"); w["fields"].(map[string]any)["value"] != 3.0 || w["checked_at"] != float64(clock.t.UnixMilli()) {
		t.Fatalf("muted stored %v", w)
	}
}

// A new source (or none) clears checked_at; a change of every alone keeps it.
func TestHubLiveSourceChangeClearsTheCheck(t *testing.T) {
	p, _, clock := livePlugin(t)
	hubPost(p, botID, map[string]any{"live": liveSource(nil)})
	write := func() {
		t.Helper()
		clock.advance(21 * time.Second)
		if v := liveWrite(p, personID, botID, "build", map[string]any{"fields": map[string]any{"value": 7}, "age_ms": 0}); v.code != 200 {
			t.Fatalf("write: %d %s", v.code, v.raw)
		}
	}
	write()
	hubPatch(p, "build", map[string]any{"live": liveSource(map[string]any{"every": 600})})
	if personWidget(t, p, "build")["checked_at"] == nil {
		t.Fatal("every alone cleared checked_at")
	}
	hubPatch(p, "build", map[string]any{"live": liveSource(map[string]any{"widget": "streak"})})
	if personWidget(t, p, "build")["checked_at"] != nil {
		t.Fatal("a new source kept checked_at")
	}
	write()
	hubPatch(p, "build", map[string]any{"live": nil})
	if w := personWidget(t, p, "build"); w["checked_at"] != nil || w["live"] != nil {
		t.Fatalf("unbound %v", w)
	}
}

// Concurrency: a widget removed, removed and posted again, or given another source between the device write's read and
// its body write never gets the write (nor an orphan body).
func TestHubLiveWriteRaces(t *testing.T) {
	p, api, clock := livePlugin(t)
	t.Cleanup(func() { hubTestHook = nil })
	deleteURL := "/v1/hub/widgets/build?user_id=" + personID + "&channel_id=" + channelID
	value := map[string]any{"fields": map[string]any{"value": 5}, "age_ms": 0}
	race := func(during func()) *responseView {
		t.Helper()
		fired := false
		hubTestHook = func(point string) {
			if point == "live_body" && !fired {
				fired = true
				during()
			}
		}
		v := liveWrite(p, personID, botID, "build", value)
		hubTestHook = nil
		if !fired {
			t.Fatal("the hook did not run")
		}
		return v
	}

	// Removed meanwhile.
	hubPost(p, botID, map[string]any{"live": liveSource(nil)})
	if v := race(func() { do(p, botID, http.MethodDelete, deleteURL, "") }); v.code != 404 {
		t.Fatalf("removed: %d %s", v.code, v.raw)
	}
	if b, _, _ := p.readHubBody(personID, botID, "build"); b != nil {
		t.Fatalf("orphan body %+v", b)
	}

	// Removed and posted again: the new widget keeps its own fields and has no check.
	clock.advance(3 * time.Second)
	hubPost(p, botID, map[string]any{"live": liveSource(nil)})
	v := race(func() {
		do(p, botID, http.MethodDelete, deleteURL, "")
		hubPost(p, botID, map[string]any{"fields": map[string]any{"title": "Fresh", "value": 1}, "live": liveSource(nil)})
	})
	if v.code != 409 || v.str("error") != "replaced" {
		t.Fatalf("re-posted: %d %s", v.code, v.raw)
	}
	if w := personWidget(t, p, "build"); w["checked_at"] != nil || w["fields"].(map[string]any)["title"] != "Fresh" {
		t.Fatalf("the re-posted widget got the write: %v", w)
	}

	// Another source meanwhile.
	clock.advance(3 * time.Second)
	if v := race(func() { hubPatch(p, "build", map[string]any{"live": liveSource(map[string]any{"widget": "streak"})}) }); v.code != 409 || v.str("error") != "not_live" {
		t.Fatalf("new source: %d %s", v.code, v.raw)
	}
	if w := personWidget(t, p, "build"); w["checked_at"] != nil || w["fields"].(map[string]any)["value"] != 1.0 {
		t.Fatalf("the new source got the old one's value: %v", w)
	}

	// Removed while the write lands: the bot's body delete misses it (the bytes changed under it), and the device
	// write, finding the widget gone after its write, deletes the body itself.
	clock.advance(3 * time.Second)
	v = race(func() {
		hubTestHook = func(point string) {
			if point == "body_delete" {
				// The device's body write lands between the delete's read and its compare-and-set.
				if _, err := p.updateHubBody(personID, botID, "build", func(b *hubBody) error { b.DeviceAt = 1; return nil }); err != nil {
					t.Errorf("touch: %v", err)
				}
			}
		}
		do(p, botID, http.MethodDelete, deleteURL, "")
		hubTestHook = nil
	})
	if v.code != 404 {
		t.Fatalf("removed under the write: %d %s", v.code, v.raw)
	}
	if b, _, _ := p.readHubBody(personID, botID, "build"); b != nil {
		t.Fatalf("orphan body %+v", b)
	}

	// Another template meanwhile (the bot's PATCH wrote its body and its meta before the device's write landed): the
	// device's fields, checked against the old template, are taken back and nothing is announced.
	clock.advance(3 * time.Second)
	hubPost(p, botID, map[string]any{"live": liveSource(nil)})
	clock.advance(3 * time.Second)
	events := len(api.hubEvents())
	v = race(func() {
		if v := hubPatch(p, "build", map[string]any{"template": "progress", "fields": map[string]any{"title": "B", "percent": 40}}); v.code != 200 {
			t.Errorf("template change: %d %s", v.code, v.raw)
		}
	})
	if v.code != 409 || v.str("error") != "not_live" {
		t.Fatalf("template changed: %d %s", v.code, v.raw)
	}
	if w := personWidget(t, p, "build"); w["checked_at"] != nil || fmt.Sprint(w["fields"]) != "map[percent:40 title:B]" || w["template"] != "progress" {
		t.Fatalf("the device's stat fields stayed on a progress card: %v", w)
	}
	if ev := api.hubEvents(); len(ev) != events+1 || ev[len(ev)-1]["checked_at"] != nil {
		t.Fatalf("events (only the bot's PATCH): %v", ev[events:])
	}
}
