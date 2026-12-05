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
