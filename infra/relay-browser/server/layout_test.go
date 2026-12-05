package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
)

// docs/relay-apps-layout.md: the bot's layout of the person's Apps tab, the devices' reports, relay.json's
// open_mode / card_height / expanded.

func layoutApps(t *testing.T) (*Plugin, *fakeAPI) {
	t.Helper()
	p, api := appsPlugin()
	createApp(t, p, "Notes", "notes")
	pushFiles(t, p, "notes", map[string]string{"index.html": "<p>", "w.html": widgetHTML,
		"relay.json": `{"open_mode": "fullscreen", "widgets": [{"id": "today", "entry": "w.html", "sizes": ["s", "m"]}, {"id": "count", "entry": "w.html", "sizes": ["s"]}]}`})
	createApp(t, p, "Board", "board")
	pushFiles(t, p, "board", map[string]string{"w.html": widgetHTML, "relay.json": `{"page": false, "widgets": [{"id": "x", "entry": "w.html", "sizes": ["m"]}]}`})
	return p, api
}

func putLayout(p *Plugin, body string) (int, map[string]any) {
	w := do(p, botID, http.MethodPut, "/v1/layout", body)
	var out map[string]any
	_ = json.Unmarshal(w.Body.Bytes(), &out)
	return w.Code, out
}

func layoutBody(extra string) string {
	return `{"user_id": "` + personID + `", "channel_id": "` + channelID + `"` + extra + `}`
}

func TestLayoutRevisionsAndTheEvent(t *testing.T) {
	p, api := layoutApps(t)
	sent := len(api.payloads)
	code, out := putLayout(p, layoutBody(`, "tiles": [{"tile": "widget", "app": "notes", "widget": "today", "size": "m"}, {"tile": "widget", "app": "board", "widget": "x"}, {"tile": "app", "app": "notes"}, {"tile": "browser"}], "hidden": [{"tile": "widget", "app": "notes", "widget": "count", "size": "s"}]`))
	if code != http.StatusOK {
		t.Fatalf("put: %d %v", code, out)
	}
	layout := out["layout"].(map[string]any)
	if layout["rev"] != 1.0 || len(layout["tiles"].([]any)) != 4 || len(layout["hidden"].([]any)) != 1 || out["warnings"] != nil {
		t.Fatalf("layout %v", out)
	}
	// The default size is filled in; a hidden tile has none; the apps it rules are the bot's.
	if tile := layout["tiles"].([]any)[1].(map[string]any); tile["size"] != "m" {
		t.Fatalf("default size: %v", tile)
	}
	if tile := layout["hidden"].([]any)[0].(map[string]any); tile["size"] != nil {
		t.Fatalf("hidden size: %v", tile)
	}
	if fmt.Sprint(layout["apps"]) != "[board notes]" {
		t.Fatalf("apps %v", layout["apps"])
	}
	if len(api.payloads) != sent+1 || api.payloads[sent]["kind"] != "layout" || api.payloads[sent]["app"] != "" || api.payloads[sent]["rev"] != 1 || api.payloads[sent]["bot"] != botID {
		t.Fatalf("event %v", api.payloads[sent:])
	}
	// The person's list carries every bot's; the bot's list does not.
	if w := do(p, personID, http.MethodGet, "/v1/apps", ""); !strings.Contains(w.Body.String(), `"layouts":[{"rev":1,"bot":"`+botID) {
		t.Fatalf("person's list: %s", w.Body.String())
	}
	if w := do(p, botID, http.MethodGet, "/v1/apps?user_id="+personID, ""); strings.Contains(w.Body.String(), `"layouts"`) {
		t.Fatalf("bot's list: %s", w.Body.String())
	}
	// The next one is rev 2; the person reads it too.
	code, out = putLayout(p, layoutBody(`, "tiles": [{"tile": "app", "app": "notes"}, {"tile": "widget", "app": "notes", "widget": "today"}], "hidden": [{"tile": "widget", "app": "notes", "widget": "count"}, {"tile": "widget", "app": "board", "widget": "x"}]`))
	if code != http.StatusOK || out["layout"].(map[string]any)["rev"] != 2.0 {
		t.Fatalf("rev 2: %d %v", code, out)
	}
	if w := do(p, personID, http.MethodGet, "/v1/layout", ""); !strings.Contains(w.Body.String(), `"rev":2`) {
		t.Fatalf("person's get: %s", w.Body.String())
	}
}

func TestLayoutValidation(t *testing.T) {
	p, _ := layoutApps(t)
	all := `{"tile": "app", "app": "notes"}, {"tile": "widget", "app": "notes", "widget": "today"}, {"tile": "widget", "app": "notes", "widget": "count"}, {"tile": "widget", "app": "board", "widget": "x"}`
	cases := map[string]string{
		`, "tiles": [{"tile": "app", "app": "nope"}]`:                                     "not one of your apps",
		`, "tiles": [{"tile": "app", "app": "board"}]`:                                    "widget-only app",
		`, "tiles": [{"tile": "widget", "app": "notes", "widget": "zz"}]`:                 "is not a widget of notes",
		`, "tiles": [{"tile": "widget", "app": "notes", "widget": "count", "size": "l"}]`: "not one of the widget's sizes",
		`, "tiles": [{"tile": "browser"}, {"tile": "browser"}]`:                           "listed twice",
		`, "tiles": [{"tile": "folder"}]`:                                                 "must be browser, app or widget",
		`, "tiles": [` + all + `], "hidden": [{"tile": "browser"}]`:                       "cannot be hidden",
		`, "tiles": [` + all + `], "hidden": [{"tile": "app", "app": "notes"}]`:           "listed twice",
		// Leaving a tile out is an error, never a silent hide.
		`, "tiles": [{"tile": "widget", "app": "notes", "widget": "today"}]`: "missing app:notes, widget:notes/count, widget:board/x",
	}
	for body, want := range cases {
		code, out := putLayout(p, layoutBody(body))
		if code != http.StatusBadRequest || out["error"] != "bad_layout" || !strings.Contains(fmt.Sprint(out["detail"]), want) {
			t.Errorf("%s: %d %v (want %q)", body, code, out, want)
		}
	}
	if code, out := putLayout(p, layoutBody(``)); code != http.StatusBadRequest || out["error"] != "bad_request" {
		t.Errorf("no tiles: %d %v", code, out)
	}
	many := make([]string, maxLayoutTiles+1)
	for i := range many {
		many[i] = `{"tile": "browser"}`
	}
	if code, out := putLayout(p, layoutBody(`, "tiles": [`+strings.Join(many, ",")+`]`)); code != http.StatusBadRequest || !strings.Contains(fmt.Sprint(out["detail"]), "at most") {
		t.Errorf("too many: %d %v", code, out)
	}
	// A person may not set one.
	if w := do(p, personID, http.MethodPut, "/v1/layout", layoutBody(`, "tiles": []`)); w.Code != http.StatusForbidden {
		t.Errorf("person: %d %s", w.Code, w.Body.String())
	}
	// Everything hidden is a layout; notes' icon will stay (nothing shown opens it): a warning.
	code, out := putLayout(p, layoutBody(`, "tiles": [], "hidden": [`+all+`]`))
	if code != http.StatusOK || !strings.Contains(fmt.Sprint(out["warnings"]), "app:notes stays on the tab") {
		t.Errorf("all hidden: %d %v", code, out)
	}
}

func TestOpenModeOnTheRecord(t *testing.T) {
	p, api := layoutApps(t)
	sent := len(api.payloads)
	w := do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"open_mode": "expand"}`)
	if out := decodeApp(t, w.Body.String()); w.Code != http.StatusOK || out["open_mode"] != "expand" {
		t.Fatalf("set: %d %v", w.Code, out)
	}
	if len(api.payloads) <= sent || api.payloads[len(api.payloads)-1]["kind"] != "meta" {
		t.Fatalf("meta event: %v", api.payloads[sent:])
	}
	if w := do(p, personID, http.MethodGet, "/v1/apps", ""); !strings.Contains(w.Body.String(), `"open_mode":"expand"`) {
		t.Fatalf("list: %s", w.Body.String())
	}
	// A rename keeps it; null clears it; a bad value is refused.
	do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"name": "Notes 2"}`)
	w = do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"open_mode": null}`)
	if out := decodeApp(t, w.Body.String()); w.Code != http.StatusOK || out["open_mode"] != nil {
		t.Fatalf("clear: %d %v", w.Code, out)
	}
	if w := do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"open_mode": "modal"}`); w.Code != http.StatusBadRequest {
		t.Fatalf("bad: %d", w.Code)
	}
	// The bot's GET shows it with the tiles.
	do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"open_mode": "fullscreen"}`)
	if w := do(p, botID, http.MethodGet, "/v1/layout?user_id="+personID, ""); !strings.Contains(w.Body.String(), `"open_mode":"fullscreen"`) {
		t.Fatalf("bot's get: %s", w.Body.String())
	}
}

func TestDeviceReportsAndTheBotsView(t *testing.T) {
	p, _ := layoutApps(t)
	// Another bot's app for the same person, written as a record (only one bot exists in the fake API).
	raw := `{"id":"theirs","slug":"theirs","scope":"user:` + personID + `","user":"` + personID + `","bot":"` + otherID + `","channel":"` + channelID + `","name":"Theirs","seq":0,"versions":[],"created_at":1,"updated_at":1}`
	if ok, err := p.kvSet(appKey("theirs"), nil, []byte(raw), 0); !ok || err != nil {
		t.Fatal(ok, err)
	}
	if err := p.updateIndex(personID, "theirs", true); err != nil {
		t.Fatal(err)
	}
	putLayout(p, layoutBody(`, "tiles": [{"tile": "app", "app": "notes"}], "hidden": [{"tile": "widget", "app": "notes", "widget": "today"}, {"tile": "widget", "app": "notes", "widget": "count"}, {"tile": "widget", "app": "board", "widget": "x"}]`))
	report := `{"device": "ios-1", "platform": "ios", "applied_revs": {"` + botID + `": 1}, "changed_by": {"` + botID + `": true, "someotherbot": false}, "changed": true, "tiles": [{"tile": "browser"}, {"tile": "app", "app": "theirs"}, {"tile": "app", "app": "notes"}, {"tile": "widget", "app": "notes", "widget": "today", "size": "s"}], "open_modes": {"notes": "fullscreen", "theirs": "expand"}}`
	if w := do(p, personID, http.MethodPut, "/v1/layout/device", report); w.Code != http.StatusOK {
		t.Fatalf("report: %d %s", w.Code, w.Body.String())
	}
	if w := do(p, personID, http.MethodPut, "/v1/layout/device", `{"device": ""}`); w.Code != http.StatusBadRequest {
		t.Fatalf("no device: %d", w.Code)
	}
	w := do(p, botID, http.MethodGet, "/v1/layout?user_id="+personID, "")
	var out struct {
		Layout  map[string]any   `json:"layout"`
		Devices []map[string]any `json:"devices"`
		Tiles   []map[string]any `json:"tiles"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil || w.Code != http.StatusOK {
		t.Fatalf("get: %d %s", w.Code, w.Body.String())
	}
	if out.Layout["rev"] != 1.0 || out.Layout["bot"] != botID {
		t.Fatalf("layout %v", out.Layout)
	}
	if len(out.Devices) != 1 {
		t.Fatalf("devices %v", out.Devices)
	}
	d := out.Devices[0]
	// The other bot's tile is only a count; its open mode is not shown.
	if d["other_bots_tiles"] != 1.0 || d["applied_rev"] != 1.0 || len(d["tiles"].([]any)) != 3 || d["changed_by_person"] != true || d["open_modes"].(map[string]any)["theirs"] != nil {
		t.Fatalf("device %v", d)
	}
	// What the bot can place: the Browser, notes' icon and widgets (with sizes), board's widget (no icon: widget-only).
	var names []string
	for _, tile := range out.Tiles {
		names = append(names, fmt.Sprint(tile["tile"], ":", tile["app"], "/", tile["widget"]))
	}
	if strings.Join(names, " ") != "browser:<nil>/<nil> app:notes/<nil> widget:notes/today widget:notes/count widget:board/x" {
		t.Fatalf("tiles %v", names)
	}
	// Reports replace the device's last; at most 8 devices, newest first.
	for i := range 10 {
		do(p, personID, http.MethodPut, "/v1/layout/device", fmt.Sprintf(`{"device": "d%d", "tiles": []}`, i))
	}
	rec, _, _ := p.readLayout(personID)
	if len(rec.Devices) != maxLayoutDevices {
		t.Fatalf("devices kept: %d", len(rec.Devices))
	}
	// The other bot (not a bot in the fake) cannot read it.
	if w := do(p, otherID, http.MethodGet, "/v1/layout?user_id="+personID, ""); w.Code != http.StatusForbidden {
		t.Fatalf("other: %d", w.Code)
	}
}

func TestOpenModeAndCardHeightInTheManifest(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Notes", "notes")
	bad := map[string]string{
		`{"open_mode": "modal"}`:  "open_mode must be",
		`{"open_mode": true}`:     "open_mode must be",
		`{"card_height": 100}`:    "card_height must be",
		`{"card_height": "tall"}`: "card_height must be",
	}
	for manifest, want := range bad {
		code, out := pushFiles(t, p, "notes", map[string]string{"index.html": "<p>", "w.html": widgetHTML, "relay.json": manifest})
		if code != http.StatusBadRequest || !strings.Contains(fmt.Sprint(out["detail"]), want) {
			t.Errorf("%s: %d %v", manifest, code, out)
		}
	}
	code, out := pushFiles(t, p, "notes", map[string]string{"index.html": "<p>", "w.html": widgetHTML,
		"relay.json": `{"open_mode": "fullscreen", "card_height": 520, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`})
	if code != http.StatusOK {
		t.Fatalf("good: %d %v", code, out)
	}
	if w := do(p, botID, http.MethodGet, "/v1/apps/notes", ""); !strings.Contains(w.Body.String(), `"open_mode":"fullscreen"`) {
		t.Fatalf("version info: %s", w.Body.String())
	}
}

// docs/relay-apps-layout.md "2b. A screen per device": targets, the most specific revision, generated tablet screens.

func deviceReport(p *Plugin, body string) map[string]any {
	w := do(p, personID, http.MethodPut, "/v1/layout/device", body)
	var out map[string]any
	_ = json.Unmarshal(w.Body.Bytes(), &out)
	return out
}

func TestTargetsAndTheMostSpecificRevision(t *testing.T) {
	p, api := layoutApps(t)
	hidden := `"hidden": [{"tile": "widget", "app": "notes", "widget": "count"}]`
	deviceReport(p, `{"device": "phone-1", "platform": "ios", "form": "phone", "size_class": "compact", "screen": {"w": 402, "h": 874}, "model": "iPhone", "tiles": []}`)
	if code, out := putLayout(p, layoutBody(`, "tiles": [{"tile": "app", "app": "notes"}, {"tile": "widget", "app": "notes", "widget": "today", "size": "s"}, {"tile": "widget", "app": "board", "widget": "x"}], `+hidden)); code != http.StatusOK || out["layout"].(map[string]any)["target"] != "all" {
		t.Fatalf("all: %d %v", code, out)
	}
	// A tablet reporting for the first time gets a generated screen (this bot has no tablet revision).
	sent := len(api.payloads)
	if out := deviceReport(p, `{"device": "ipad-1", "platform": "ios", "form": "tablet", "size_class": "regular", "screen": {"w": 1032, "h": 1376}, "model": "iPad Pro", "tiles": []}`); out["generated"] != 1.0 {
		t.Fatalf("generated: %v", out)
	}
	if len(api.payloads) != sent+1 || api.payloads[sent]["kind"] != "layout" {
		t.Fatalf("event %v", api.payloads[sent:])
	}
	rec, _, _ := p.readLayout(personID)
	gen := rec.Layouts[revisionKey(botID, "device:ipad-1")]
	if gen == nil || !gen.Generated || gen.WidgetsFirst == nil || !*gen.WidgetsFirst || gen.Rev != 2 {
		t.Fatalf("generated %+v", gen)
	}
	// The phone's revision's order (no phone report tiles), its hidden tile stays hidden, bigger widgets.
	var got []string
	for _, tile := range gen.Tiles {
		got = append(got, tile.key()+":"+tile.Size)
	}
	if strings.Join(got, " ") != "app:notes: widget:notes/today:m widget:board/x:m" || len(gen.Hidden) != 1 {
		t.Fatalf("generated tiles %v hidden %v", got, gen.Hidden)
	}
	// A second report from the same tablet generates nothing.
	if out := deviceReport(p, `{"device": "ipad-1", "form": "tablet", "tiles": []}`); out["generated"] != 0.0 {
		t.Fatalf("again: %v", out)
	}
	// The bot's view: devices with their form, screen and effective revision.
	w := do(p, botID, http.MethodGet, "/v1/layout?user_id="+personID, "")
	var view struct {
		Layouts []map[string]any `json:"layouts"`
		Devices []map[string]any `json:"devices"`
	}
	_ = json.Unmarshal(w.Body.Bytes(), &view)
	if len(view.Layouts) != 2 || len(view.Devices) != 2 {
		t.Fatalf("view %s", w.Body.String())
	}
	for _, d := range view.Devices {
		want := map[string]float64{"ipad-1": 2, "phone-1": 1}[d["device"].(string)]
		if d["effective_rev"] != want || d["form"] == "unknown" || d["screen"] == nil {
			t.Fatalf("device %v", d)
		}
	}
	// A phone revision with per-device open modes; open-modes-only for the tablet keeps its arrangement.
	if code, out := putLayout(p, layoutBody(`, "target": "phone", "tiles": [{"tile": "widget", "app": "board", "widget": "x"}, {"tile": "app", "app": "notes"}, {"tile": "widget", "app": "notes", "widget": "today"}], `+hidden+`, "open_modes": {"notes": "expand"}`)); code != http.StatusOK || out["layout"].(map[string]any)["rev"] != 3.0 {
		t.Fatalf("phone: %d %v", code, out)
	}
	if code, out := putLayout(p, layoutBody(`, "target": "tablet", "open_modes": {"notes": "fullscreen"}, "widgets_first": false`)); code != http.StatusOK {
		t.Fatalf("tablet modes: %d %v", code, out)
	} else if l := out["layout"].(map[string]any); l["tiles_kept"] != true || l["rev"] != 4.0 || len(l["tiles"].([]any)) != 0 {
		t.Fatalf("kept %v", l)
	}
	rec, _, _ = p.readLayout(personID)
	// Open modes only for tablets: the tablet's own (generated) revision keeps its tiles and takes the modes, as a
	// new revision (rev 5) with base_rev 2; the phone's and everyone's stay.
	own := rec.Layouts[revisionKey(botID, "device:ipad-1")]
	if own == nil || own.Rev != 5 || own.BaseRev != 2 || !own.TilesKept || len(own.Tiles) != 3 || own.OpenModes["notes"] != "fullscreen" || own.WidgetsFirst == nil || *own.WidgetsFirst {
		t.Fatalf("own after tablet modes: %+v", own)
	}
	if rec.Layouts[revisionKey(botID, "phone")] == nil || rec.Layouts[botID] == nil {
		t.Fatalf("after tablet: %v", rec.Layouts)
	}
	if l := rec.effective(botID, rec.device("ipad-1")); l == nil || l.Rev != 5 {
		t.Fatalf("ipad effective %v", l)
	}
	if l := rec.effective(botID, rec.device("phone-1")); l == nil || l.Rev != 3 {
		t.Fatalf("phone effective %v", l)
	}
	// Bad targets and modes.
	if code, _ := putLayout(p, layoutBody(`, "target": "watch", "open_modes": {"notes": "expand"}`)); code != http.StatusBadRequest {
		t.Fatalf("bad target: %d", code)
	}
	if code, _ := putLayout(p, layoutBody(`, "target": "tablet", "open_modes": {"notes": "sideways"}`)); code != http.StatusBadRequest {
		t.Fatalf("bad mode: %d", code)
	}
	if code, _ := putLayout(p, layoutBody(`, "target": "tablet"`)); code != http.StatusBadRequest {
		t.Fatalf("nothing: %d", code)
	}
	// A bare device id is a device target.
	if code, out := putLayout(p, layoutBody(`, "target": "ipad-1", "open_modes": {"notes": "expand"}`)); code != http.StatusOK || out["layout"].(map[string]any)["target"] != "device:ipad-1" {
		t.Fatalf("bare id: %d %v", code, out)
	}
	// Everyone's covers every narrower one.
	putLayout(p, layoutBody(`, "tiles": [{"tile": "app", "app": "notes"}, {"tile": "widget", "app": "notes", "widget": "today"}, {"tile": "widget", "app": "board", "widget": "x"}], `+hidden))
	rec, _, _ = p.readLayout(personID)
	if len(rec.Layouts) != 1 || rec.Layouts[botID].Rev != 7 {
		t.Fatalf("after all: %v", rec.Layouts)
	}
}

func TestGenerateOnRequest(t *testing.T) {
	p, _ := layoutApps(t)
	gen := func(body string) (int, map[string]any) {
		w := do(p, botID, http.MethodPost, "/v1/layout/generate", body)
		var out map[string]any
		_ = json.Unmarshal(w.Body.Bytes(), &out)
		return w.Code, out
	}
	// The phone's report gives the order (its sizes, then bigger); a small tablet only bumps the first widget.
	deviceReport(p, `{"device": "phone-1", "form": "phone", "tiles": [{"tile": "widget", "app": "board", "widget": "x", "size": "m"}, {"tile": "widget", "app": "notes", "widget": "count", "size": "s"}, {"tile": "browser"}, {"tile": "app", "app": "notes"}]}`)
	deviceReport(p, `{"device": "mini", "form": "tablet", "screen": {"w": 744, "h": 1133}, "tiles": []}`)
	rec, _, _ := p.readLayout(personID)
	l := rec.Layouts[revisionKey(botID, "device:mini")]
	var got []string
	for _, tile := range l.Tiles {
		got = append(got, tile.key()+":"+tile.Size)
	}
	// board/x has only m; count only s; today (never on the phone) goes last at its default.
	if strings.Join(got, " ") != "widget:board/x:m widget:notes/count:s browser: app:notes: widget:notes/today:s" {
		t.Fatalf("mini %v", got)
	}
	if code, out := gen(layoutBody(`, "target": "tablet"`)); code != http.StatusOK || out["layout"].(map[string]any)["generated"] != true || out["layout"].(map[string]any)["target"] != "tablet" {
		t.Fatalf("generate: %d %v", code, out)
	}
	rec, _, _ = p.readLayout(personID)
	if rec.Layouts[revisionKey(botID, "device:mini")] != nil {
		t.Fatalf("the tablet target covers the device's: %v", rec.Layouts)
	}
	if code, _ := gen(layoutBody(`, "target": "phone"`)); code != http.StatusBadRequest {
		t.Fatalf("phone: %d", code)
	}
	if code, _ := gen(layoutBody(`, "target": "nope"`)); code != http.StatusBadRequest {
		t.Fatalf("unknown device: %d", code)
	}
	if code, out := gen(layoutBody(`, "target": "mini"`)); code != http.StatusOK || out["layout"].(map[string]any)["target"] != "device:mini" {
		t.Fatalf("device: %d %v", code, out)
	}
}

func TestKeptRevisionsCleanupAndOldBuilds(t *testing.T) {
	p, _ := layoutApps(t)
	hidden := `"hidden": [{"tile": "widget", "app": "notes", "widget": "count"}]`
	deviceReport(p, `{"device": "ipad-1", "form": "tablet", "screen": {"w": 1032, "h": 1376}, "tiles": []}`)
	putLayout(p, layoutBody(`, "target": "tablet", "tiles": [{"tile": "widget", "app": "board", "widget": "x"}, {"tile": "app", "app": "notes"}, {"tile": "widget", "app": "notes", "widget": "today"}], `+hidden))
	rec, _, _ := p.readLayout(personID)
	tabletRev := rec.Layouts[revisionKey(botID, "tablet")].Rev
	// Open modes only for the tablet: its tiles come along (base_rev), nothing narrower is dropped.
	putLayout(p, layoutBody(`, "target": "ipad-1", "open_modes": {"notes": "expand"}`))
	if code, _ := putLayout(p, layoutBody(`, "target": "tablet", "open_modes": {"notes": "fullscreen"}`)); code != http.StatusOK {
		t.Fatal(code)
	}
	rec, _, _ = p.readLayout(personID)
	kept := rec.Layouts[revisionKey(botID, "tablet")]
	if !kept.TilesKept || kept.BaseRev != tabletRev || len(kept.Tiles) != 3 || rec.Layouts[revisionKey(botID, "device:ipad-1")] == nil {
		t.Fatalf("kept %+v / %v", kept, rec.Layouts)
	}
	// widgets_first alone for everyone does not wipe the tablet's.
	putLayout(p, layoutBody(`, "widgets_first": true`))
	rec, _, _ = p.readLayout(personID)
	if rec.Layouts[revisionKey(botID, "tablet")] == nil {
		t.Fatalf("all-kept dropped the tablet's: %v", rec.Layouts)
	}
	// An older build (no layout_targets) gets everyone's full revisions only.
	w := do(p, personID, http.MethodGet, "/v1/apps", "")
	if strings.Contains(w.Body.String(), `"target":"tablet"`) || strings.Contains(w.Body.String(), `"tiles_kept":true`) {
		t.Fatalf("old build: %s", w.Body.String())
	}
	if w := do(p, personID, http.MethodGet, "/v1/apps?layout_targets=1", ""); !strings.Contains(w.Body.String(), `"target":"tablet"`) {
		t.Fatalf("new build: %s", w.Body.String())
	}
	// A device that drops out of the newest 8 takes its revisions with it.
	for i := range 9 {
		deviceReport(p, fmt.Sprintf(`{"device": "d%d", "form": "phone", "tiles": []}`, i))
	}
	rec, _, _ = p.readLayout(personID)
	if rec.Layouts[revisionKey(botID, "device:ipad-1")] != nil {
		t.Fatalf("evicted device's revision kept: %v", rec.Layouts)
	}
}

func TestNullClearsAPerTargetOpenMode(t *testing.T) {
	p, _ := layoutApps(t)
	deviceReport(p, `{"device": "ipad-1", "form": "tablet", "screen": {"w": 1032, "h": 1376}, "tiles": []}`)
	putLayout(p, layoutBody(`, "target": "tablet", "open_modes": {"notes": "fullscreen"}`))
	rec, _, _ := p.readLayout(personID)
	if l := rec.effective(botID, rec.device("ipad-1")); l == nil || l.OpenModes["notes"] != "fullscreen" {
		t.Fatalf("set: %+v", l)
	}
	// Everyone's kept revision with null: the tablet's (and the device's) mode goes.
	if code, out := putLayout(p, layoutBody(`, "open_modes": {"notes": null}`)); code != http.StatusOK {
		t.Fatalf("null: %d %v", code, out)
	}
	rec, _, _ = p.readLayout(personID)
	for key, l := range rec.Layouts {
		if l.OpenModes["notes"] != "" || l.Tiles == nil || l.Hidden == nil {
			t.Fatalf("%s still has %+v", key, l)
		}
	}
	// A bad value is still refused; a full revision never stores a null.
	if code, _ := putLayout(p, layoutBody(`, "target": "tablet", "open_modes": {"notes": "sideways"}`)); code != http.StatusBadRequest {
		t.Fatal(code)
	}
	putLayout(p, layoutBody(`, "target": "tablet", "tiles": [{"tile": "app", "app": "notes"}, {"tile": "widget", "app": "notes", "widget": "today"}, {"tile": "widget", "app": "notes", "widget": "count"}, {"tile": "widget", "app": "board", "widget": "x"}], "open_modes": {"notes": null}`))
	rec, _, _ = p.readLayout(personID)
	if l := rec.Layouts[revisionKey(botID, "tablet")]; l.OpenModes != nil {
		t.Fatalf("full with null: %+v", l.OpenModes)
	}
}
