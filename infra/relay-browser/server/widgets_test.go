package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"

	"github.com/mattermost/mattermost/server/public/model"
)

func (a *fakeAPI) GetDirectChannel(u1, u2 string) (*model.Channel, *model.AppError) {
	return &model.Channel{Id: channelID, Type: model.ChannelTypeDirect}, nil
}

const widgetHTML = `<!doctype html><div id=n></div><script>relay.widget.ready()</script>`

func pushFiles(t *testing.T, p *Plugin, id string, files map[string]string) (int, map[string]any) {
	t.Helper()
	w := do(p, botID, http.MethodPost, "/v1/apps/"+id+"/versions", pushBody(files, ""))
	return w.Code, decodeApp(t, w.Body.String())
}

func TestWidgetManifestAccepted(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Water", "water")
	manifest := `{"widgets": [
		{"id": "today", "name": "Water today", "entry": "widget.html", "sizes": ["m", "s"], "default": "s", "open": "/#today"},
		{"id": "log", "entry": "/log.html", "sizes": ["s"], "interactive": true, "future_key": 1}
	], "something_else": true}`
	code, out := pushFiles(t, p, "water", map[string]string{"index.html": "<p>app", "widget.html": widgetHTML, "log.html": widgetHTML, "relay.json": manifest})
	if code != http.StatusOK {
		t.Fatalf("push: %d %v", code, out)
	}
	if _, ok := out["warnings"]; ok {
		t.Fatalf("no warnings expected: %v", out["warnings"])
	}
	version := out["version"].(map[string]any)
	widgets := version["widgets"].([]any)
	if len(widgets) != 2 {
		t.Fatalf("widgets %v", widgets)
	}
	first := widgets[0].(map[string]any)
	if first["id"] != "today" || first["name"] != "Water today" || first["default"] != "s" || first["open"] != "/#today" || fmt.Sprint(first["sizes"]) != "[s m]" || first["interactive"] != nil {
		t.Fatalf("first %v", first)
	}
	second := widgets[1].(map[string]any)
	if second["id"] != "log" || second["name"] != "log" || second["entry"] != "log.html" || second["default"] != "s" || second["open"] != "/" || second["interactive"] != true {
		t.Fatalf("second %v", second)
	}
	// The app's versions (what the tools list) carry them too.
	w := do(p, botID, http.MethodGet, "/v1/apps/water", "")
	if !strings.Contains(w.Body.String(), `"widgets":[{"id":"today"`) {
		t.Fatalf("app view: %s", w.Body.String())
	}
	// No relay.json, or one without widgets: no widgets, no error.
	code, out = pushFiles(t, p, "water", map[string]string{"index.html": "<p>app"})
	if code != http.StatusOK || out["version"].(map[string]any)["widgets"] != nil {
		t.Fatalf("plain push: %d %v", code, out)
	}
	code, out = pushFiles(t, p, "water", map[string]string{"index.html": "<p>app", "relay.json": `{"name": "x"}`})
	if code != http.StatusOK || out["version"].(map[string]any)["widgets"] != nil {
		t.Fatalf("manifest without widgets: %d %v", code, out)
	}
}

func TestWidgetManifestRejected(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Water", "water")
	files := func(manifest string) map[string]string {
		return map[string]string{"index.html": "<p>app", "widget.html": widgetHTML, "notes.txt": "x", "relay.json": manifest}
	}
	five := `{"widgets": [` + strings.Repeat(`{"id": "a", "entry": "widget.html", "sizes": ["s"]},`, 4) + `{"id": "e", "entry": "widget.html", "sizes": ["s"]}]}`
	cases := []struct{ manifest, detail string }{
		{`not json`, "relay.json is not a JSON object"},
		{`{"widgets": {"id": "x"}}`, "widgets must be a list"},
		{`{"widgets": [{"entry": "widget.html", "sizes": ["s"]}]}`, "widgets[0].id must be 1 to 30"},
		{`{"widgets": [{"id": "Today", "entry": "widget.html", "sizes": ["s"]}]}`, "widgets[0].id must be 1 to 30"},
		{`{"widgets": [{"id": "a", "entry": "widget.html", "sizes": ["s"]}, {"id": "a", "entry": "widget.html", "sizes": ["s"]}]}`, "widgets[1].id a is used twice"},
		{`{"widgets": [{"id": "a", "sizes": ["s"]}]}`, "widgets[0].entry is required"},
		{`{"widgets": [{"id": "a", "entry": "missing.html", "sizes": ["s"]}]}`, "widgets[0].entry missing.html is not in the files"},
		{`{"widgets": [{"id": "a", "entry": "notes.txt", "sizes": ["s"]}]}`, "must be an .html file"},
		{`{"widgets": [{"id": "a", "entry": "../widget.html", "sizes": ["s"]}]}`, "not a plain relative path"},
		{`{"widgets": [{"id": "a", "entry": "widget.html"}]}`, "widgets[0].sizes needs at least one"},
		{`{"widgets": [{"id": "a", "entry": "widget.html", "sizes": ["xl"]}]}`, "sizes must be among s, m, l"},
		{`{"widgets": [{"id": "a", "entry": "widget.html", "sizes": ["s", "s"]}]}`, "lists s twice"},
		{`{"widgets": [{"id": "a", "entry": "widget.html", "sizes": ["s"], "default": "l"}]}`, "default must be one of its sizes"},
		{`{"widgets": [{"id": "a", "entry": "widget.html", "sizes": ["s"], "open": "https://x"}]}`, "open must be a path"},
		{`{"widgets": [{"id": "a", "entry": "widget.html", "sizes": ["s"], "interactive": "yes"}]}`, "interactive must be true or false"},
		{five, "at most 4 widgets"},
	}
	for _, c := range cases {
		code, out := pushFiles(t, p, "water", files(c.manifest))
		if code != http.StatusBadRequest || out["error"] != "bad_manifest" || !strings.Contains(fmt.Sprint(out["detail"]), c.detail) {
			t.Errorf("%s: %d %v (want %q)", c.manifest, code, out, c.detail)
		}
	}
	// A rejected push stores nothing.
	w := do(p, botID, http.MethodGet, "/v1/apps/water", "")
	if decodeApp(t, w.Body.String())["head"] != "" {
		t.Fatalf("a bad manifest stored a version: %s", w.Body.String())
	}
}

func TestWidgetWarnings(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Water", "water")
	manifest := `{"widgets": [
		{"id": "glass", "entry": "w/glass.html", "sizes": ["s"]},
		{"id": "cdn", "entry": "cdn.html", "sizes": ["s"]},
		{"id": "big", "entry": "big.html", "sizes": ["m"]},
		{"id": "fine", "entry": "fine.html", "sizes": ["l"]}
	]}`
	code, out := pushFiles(t, p, "water", map[string]string{
		"index.html":   "<p>app",
		"w/glass.html": `<link rel=stylesheet href="glass.css"><div>x</div>`,
		"w/glass.css":  `.card { -webkit-backdrop-filter: blur(20px); }`,
		"cdn.html":     `<script src="https://cdn.jsdelivr.net/npm/chart.js"></script>`,
		"big.html":     "<p>" + strings.Repeat("x", 210<<10),
		"fine.html":    `<link href="/style.css" rel=stylesheet><script src="app.js"></script>`,
		"style.css":    `body { background: transparent }`,
		"relay.json":   manifest,
	})
	if code != http.StatusOK {
		t.Fatalf("push: %d %v", code, out)
	}
	raw, _ := json.Marshal(out["warnings"])
	warnings := string(raw)
	for _, want := range []string{"widget glass: its CSS uses backdrop-filter", "widget cdn: cdn.html loads a script or style from the internet", "widget big: its entry big.html is 210 KB"} {
		if !strings.Contains(warnings, want) {
			t.Errorf("missing %q in %s", want, warnings)
		}
	}
	if strings.Contains(warnings, "widget fine") || len(out["warnings"].([]any)) != 3 {
		t.Errorf("warnings: %s", warnings)
	}
}

func TestWidgetRollbackKeepsTheVersionsWidgets(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Water", "water")
	pushFiles(t, p, "water", map[string]string{"index.html": "<p>1"})
	pushFiles(t, p, "water", map[string]string{"index.html": "<p>2", "widget.html": widgetHTML, "relay.json": `{"widgets": [{"id": "today", "entry": "widget.html", "sizes": ["s"]}]}`})
	w := do(p, botID, http.MethodPost, "/v1/apps/water/rollback", `{"version": "v1"}`)
	out := decodeApp(t, w.Body.String())
	if w.Code != http.StatusOK || out["version"].(map[string]any)["widgets"] != nil {
		t.Fatalf("rollback to v1: %d %v", w.Code, out)
	}
	w = do(p, botID, http.MethodPost, "/v1/apps/water/rollback", `{"version": "v2"}`)
	out = decodeApp(t, w.Body.String())
	widgets, _ := out["version"].(map[string]any)["widgets"].([]any)
	if w.Code != http.StatusOK || len(widgets) != 1 {
		t.Fatalf("rollback to v2: %d %v", w.Code, out)
	}
}

// Widget-only apps (docs/relay-agent-browser.md, "Widget-only apps"): "page": false needs no index.html, every
// widget opens nothing; "opens": false on one widget of an app with a page.
func TestWidgetOnlyApp(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Pulse", "pulse")
	manifest := `{"page": false, "widgets": [
		{"id": "status", "entry": "status.html", "sizes": ["s", "m"]},
		{"id": "streak", "entry": "streak.html", "sizes": ["s"], "interactive": true, "opens": true}
	]}`
	code, out := pushFiles(t, p, "pulse", map[string]string{"status.html": widgetHTML, "streak.html": widgetHTML, "relay.json": manifest})
	if code != http.StatusOK {
		t.Fatalf("widget-only push without index.html: %d %v", code, out)
	}
	if _, ok := out["warnings"]; ok {
		t.Fatalf("no warnings expected: %v", out["warnings"])
	}
	version := out["version"].(map[string]any)
	if version["page"] != false {
		t.Fatalf("version page: %v", version)
	}
	for _, raw := range version["widgets"].([]any) {
		if w := raw.(map[string]any); w["opens"] != false {
			t.Fatalf("a widget-only app's widget opens nothing: %v", w)
		}
	}
	// The app view lists it (what relay_app_list shows).
	if w := do(p, botID, http.MethodGet, "/v1/apps/pulse", ""); !strings.Contains(w.Body.String(), `"page":false`) {
		t.Fatalf("app view: %s", w.Body.String())
	}
	// An index.html is allowed (older Relay builds, which ignore "page", show it) and changes nothing.
	code, out = pushFiles(t, p, "pulse", map[string]string{"index.html": "<p>old Relay", "status.html": widgetHTML, "relay.json": `{"page": false, "widgets": [{"id": "status", "entry": "status.html", "sizes": ["s"], "open": "/#x"}]}`})
	if code != http.StatusOK || out["version"].(map[string]any)["page"] != false {
		t.Fatalf("widget-only push with index.html: %d %v", code, out)
	}
	if warnings := fmt.Sprint(out["warnings"]); !strings.Contains(warnings, "widget status: open /#x is ignored") {
		t.Fatalf("open on a widget that opens nothing warns: %v", warnings)
	}
	// Back to an app with a page: the page flag goes, the widgets open again.
	code, out = pushFiles(t, p, "pulse", map[string]string{"index.html": "<p>app", "status.html": widgetHTML, "relay.json": `{"widgets": [{"id": "status", "entry": "status.html", "sizes": ["s"]}]}`})
	if v := out["version"].(map[string]any); code != http.StatusOK || v["page"] != nil || v["widgets"].([]any)[0].(map[string]any)["opens"] != nil {
		t.Fatalf("app with a page: %d %v", code, out)
	}
	// A rollback to the widget-only version keeps its page flag.
	w := do(p, botID, http.MethodPost, "/v1/apps/pulse/rollback", `{"version": "v1"}`)
	if out := decodeApp(t, w.Body.String()); w.Code != http.StatusOK || out["version"].(map[string]any)["page"] != false {
		t.Fatalf("rollback to the widget-only v1: %d %v", w.Code, out)
	}
}

func TestWidgetOpensFalse(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Notes", "notes")
	code, out := pushFiles(t, p, "notes", map[string]string{"index.html": "<p>app", "a.html": widgetHTML, "b.html": widgetHTML,
		"relay.json": `{"widgets": [{"id": "a", "entry": "a.html", "sizes": ["s"], "opens": false}, {"id": "b", "entry": "b.html", "sizes": ["s"], "opens": true}]}`})
	if code != http.StatusOK {
		t.Fatalf("push: %d %v", code, out)
	}
	version := out["version"].(map[string]any)
	widgets := version["widgets"].([]any)
	if version["page"] != nil || widgets[0].(map[string]any)["opens"] != false || widgets[1].(map[string]any)["opens"] != nil {
		t.Fatalf("opens: %v", version)
	}
}

func TestWidgetOnlyRejected(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Pulse", "pulse")
	cases := []struct {
		files  map[string]string
		code   string
		detail string
	}{
		{map[string]string{"relay.json": `{"page": false}`, "w.html": widgetHTML}, "bad_manifest", "page: false (a widget-only app) needs at least one widget"},
		{map[string]string{"relay.json": `{"page": false, "widgets": []}`, "w.html": widgetHTML}, "bad_manifest", "needs at least one widget"},
		{map[string]string{"relay.json": `{"page": "no", "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`, "w.html": widgetHTML}, "bad_manifest", "page must be true or false"},
		{map[string]string{"index.html": "<p>", "relay.json": `{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"], "opens": "no"}]}`, "w.html": widgetHTML}, "bad_manifest", "widgets[0].opens must be true or false"},
		{map[string]string{"relay.json": `{"page": false, "widgets": [{"id": "a", "entry": "gone.html", "sizes": ["s"]}]}`, "w.html": widgetHTML}, "bad_manifest", "widgets[0].entry gone.html is not in the files"},
		// Widgets but a page (the default) and no index.html: the hint names "page": false.
		{map[string]string{"relay.json": `{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`, "w.html": widgetHTML}, "no_index", `"page": false`},
		{map[string]string{"relay.json": `{"page": true, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`, "w.html": widgetHTML}, "no_index", "index.html"},
	}
	for i, c := range cases {
		code, out := pushFiles(t, p, "pulse", c.files)
		if code != http.StatusBadRequest || out["error"] != c.code || !strings.Contains(fmt.Sprint(out["detail"]), c.detail) {
			t.Fatalf("case %d: %d %v", i, code, out)
		}
	}
	// Nothing was stored.
	if w := do(p, botID, http.MethodGet, "/v1/apps/pulse", ""); strings.Contains(w.Body.String(), `"head":"v`) {
		t.Fatalf("a refused push stored a version: %s", w.Body.String())
	}
}

// Hidden app icons (docs/relay-agent-browser.md, "Hidden app icons"): relay.json "show_icon": false keeps the page and
// needs a widget; PATCH {"show_icon": …} sets it on the record without a version.
func TestShowIconInTheManifest(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Notes", "notes")
	code, out := pushFiles(t, p, "notes", map[string]string{"index.html": "<p>app", "w.html": widgetHTML,
		"relay.json": `{"show_icon": false, "widgets": [{"id": "today", "entry": "w.html", "sizes": ["s"], "open": "/#today"}]}`})
	if code != http.StatusOK {
		t.Fatalf("push: %d %v", code, out)
	}
	version := out["version"].(map[string]any)
	if version["show_icon"] != false || version["page"] != nil || version["widgets"].([]any)[0].(map[string]any)["opens"] != nil {
		t.Fatalf("version: %v", version)
	}
	if _, ok := out["warnings"]; ok {
		t.Fatalf("no warnings expected: %v", out["warnings"])
	}
	cases := []struct {
		files  map[string]string
		code   string
		detail string
	}{
		{map[string]string{"index.html": "<p>", "relay.json": `{"show_icon": false}`}, "bad_manifest", "show_icon: false needs at least one widget"},
		{map[string]string{"index.html": "<p>", "relay.json": `{"show_icon": false, "widgets": []}`}, "bad_manifest", "show_icon: false needs at least one widget"},
		{map[string]string{"index.html": "<p>", "w.html": widgetHTML, "relay.json": `{"show_icon": "no", "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`}, "bad_manifest", "show_icon must be true or false"},
		// It keeps the page: an index.html is still needed.
		{map[string]string{"w.html": widgetHTML, "relay.json": `{"show_icon": false, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`}, "no_index", "index.html"},
	}
	for i, c := range cases {
		code, out := pushFiles(t, p, "notes", c.files)
		if code != http.StatusBadRequest || out["error"] != c.code || !strings.Contains(fmt.Sprint(out["detail"]), c.detail) {
			t.Fatalf("case %d: %d %v", i, code, out)
		}
	}
}

func TestShowIconOnTheRecord(t *testing.T) {
	p, api := appsPlugin()
	createApp(t, p, "Notes", "notes")
	// No version yet, then one without widgets: hiding the icon would leave no way in.
	w := do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": false}`)
	if out := decodeApp(t, w.Body.String()); w.Code != http.StatusBadRequest || out["error"] != "no_widgets" {
		t.Fatalf("no version: %d %v", w.Code, out)
	}
	pushFiles(t, p, "notes", map[string]string{"index.html": "<p>1"})
	if w := do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": false}`); w.Code != http.StatusBadRequest {
		t.Fatalf("no widgets: %d %s", w.Code, w.Body.String())
	}
	pushFiles(t, p, "notes", map[string]string{"index.html": "<p>2", "w.html": widgetHTML, "relay.json": `{"widgets": [{"id": "today", "entry": "w.html", "sizes": ["s"]}]}`})
	sent := len(api.payloads)
	w = do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": false}`)
	out := decodeApp(t, w.Body.String())
	if w.Code != http.StatusOK || out["show_icon"] != false || out["head"] != "v2" {
		t.Fatalf("hide: %d %v", w.Code, out)
	}
	// The devices hear of it as a meta change (no new version).
	if len(api.payloads) <= sent || api.payloads[len(api.payloads)-1]["kind"] != "meta" {
		t.Fatalf("meta event: %v", api.payloads[sent:])
	}
	// The person's list carries it.
	if w := do(p, personID, http.MethodGet, "/v1/apps", ""); !strings.Contains(w.Body.String(), `"show_icon":false`) {
		t.Fatalf("list: %s", w.Body.String())
	}
	// A rename leaves it; null clears it; a bad value is refused.
	w = do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"name": "Notes 2"}`)
	if out := decodeApp(t, w.Body.String()); out["show_icon"] != false {
		t.Fatalf("rename kept it: %v", out)
	}
	w = do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": null}`)
	if out := decodeApp(t, w.Body.String()); w.Code != http.StatusOK || out["show_icon"] != nil {
		t.Fatalf("clear: %d %v", w.Code, out)
	}
	w = do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": "hide"}`)
	if out := decodeApp(t, w.Body.String()); w.Code != http.StatusBadRequest || out["error"] != "bad_request" {
		t.Fatalf("bad value: %d %v", w.Code, out)
	}
	// true is allowed with or without widgets (it shows the icon).
	if w := do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": true}`); w.Code != http.StatusOK || decodeApp(t, w.Body.String())["show_icon"] != true {
		t.Fatalf("show: %d %s", w.Code, w.Body.String())
	}
}

// S1: every widget "opens": false leaves no way into the app without its icon.
func TestShowIconNeedsAWidgetThatOpens(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Notes", "notes")
	noOpen := `{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"], "opens": false}, {"id": "b", "entry": "w.html", "sizes": ["s"], "opens": false}]}`
	code, out := pushFiles(t, p, "notes", map[string]string{"index.html": "<p>", "w.html": widgetHTML,
		"relay.json": `{"show_icon": false, ` + noOpen[1:]})
	if code != http.StatusBadRequest || out["error"] != "bad_manifest" || !strings.Contains(fmt.Sprint(out["detail"]), "at least one widget that opens the app") {
		t.Fatalf("manifest: %d %v", code, out)
	}
	// With one that opens: fine.
	if code, out := pushFiles(t, p, "notes", map[string]string{"index.html": "<p>", "w.html": widgetHTML,
		"relay.json": `{"show_icon": false, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"], "opens": false}, {"id": "b", "entry": "w.html", "sizes": ["s"]}]}`}); code != http.StatusOK {
		t.Fatalf("one opens: %d %v", code, out)
	}
	// The record: a head whose widgets all say opens: false is refused.
	pushFiles(t, p, "notes", map[string]string{"index.html": "<p>", "w.html": widgetHTML, "relay.json": noOpen})
	w := do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": false}`)
	if out := decodeApp(t, w.Body.String()); w.Code != http.StatusBadRequest || out["error"] != "no_widgets" || !strings.Contains(fmt.Sprint(out["detail"]), "opens") {
		t.Fatalf("record: %d %v", w.Code, out)
	}
	// page: false and show_icon: false together: the app has no page and no icon already; accepted.
	if code, out := pushFiles(t, p, "notes", map[string]string{"w.html": widgetHTML,
		"relay.json": `{"page": false, "show_icon": false, "widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`}); code != http.StatusOK {
		t.Fatalf("widget-only with show_icon false: %d %v", code, out)
	}
}

// S2: a push that leaves no widget opening the app clears the record's show_icon false and says so.
func TestAPushWithoutOpeningWidgetsClearsTheRecordsHiddenIcon(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Notes", "notes")
	pushFiles(t, p, "notes", map[string]string{"index.html": "<p>1", "w.html": widgetHTML, "relay.json": `{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`})
	if w := do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": false}`); w.Code != http.StatusOK {
		t.Fatalf("hide: %d %s", w.Code, w.Body.String())
	}
	// A version that still has an opening widget keeps it.
	code, out := pushFiles(t, p, "notes", map[string]string{"index.html": "<p>2", "w.html": widgetHTML, "relay.json": `{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`})
	if code != http.StatusOK || out["app"].(map[string]any)["show_icon"] != false || out["warnings"] != nil {
		t.Fatalf("kept: %d %v", code, out)
	}
	// A version without widgets: cleared, with a warning.
	code, out = pushFiles(t, p, "notes", map[string]string{"index.html": "<p>3"})
	if code != http.StatusOK || out["app"].(map[string]any)["show_icon"] != nil || !strings.Contains(fmt.Sprint(out["warnings"]), "show_icon: false on the app was cleared") {
		t.Fatalf("cleared: %d %v", code, out)
	}
	// The same for a rollback to a version whose widgets do not open the app.
	if w := do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": false}`); w.Code != http.StatusBadRequest {
		t.Fatalf("no widget now: %d %s", w.Code, w.Body.String())
	}
	pushFiles(t, p, "notes", map[string]string{"index.html": "<p>4", "w.html": widgetHTML, "relay.json": `{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`})
	do(p, botID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": false}`)
	w := do(p, botID, http.MethodPost, "/v1/apps/notes/rollback", `{"version": "v3"}`)
	if out := decodeApp(t, w.Body.String()); w.Code != http.StatusOK || out["app"].(map[string]any)["show_icon"] != nil || !strings.Contains(fmt.Sprint(out["warnings"]), "cleared") {
		t.Fatalf("rollback: %d %v", w.Code, out)
	}
}

func TestShowIconWhoMaySetIt(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Notes", "notes")
	pushFiles(t, p, "notes", map[string]string{"index.html": "<p>", "w.html": widgetHTML, "relay.json": `{"widgets": [{"id": "a", "entry": "w.html", "sizes": ["s"]}]}`})
	// The person the app is for may (the same PATCH as a rename).
	w := do(p, personID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": false}`)
	if out := decodeApp(t, w.Body.String()); w.Code != http.StatusOK || out["show_icon"] != false {
		t.Fatalf("person: %d %v", w.Code, out)
	}
	// Anyone else gets 404, and nothing changes.
	if w := do(p, otherID, http.MethodPatch, "/v1/apps/notes", `{"show_icon": true}`); w.Code != http.StatusNotFound {
		t.Fatalf("other: %d %s", w.Code, w.Body.String())
	}
	if w := do(p, botID, http.MethodGet, "/v1/apps/notes", ""); !strings.Contains(w.Body.String(), `"show_icon":false`) {
		t.Fatalf("unchanged: %s", w.Body.String())
	}
}

func TestAnOldRecordHasNoShowIcon(t *testing.T) {
	// A record as plugin 0.9.2 stored it: no show_icon.
	raw := `{"id":"notes","slug":"notes","scope":"user:` + personID + `","user":"` + personID + `","bot":"` + botID + `","channel":"` + channelID + `","name":"Notes","seq":1,"head":"v1","versions":[{"id":"v1","created_at":1,"size":1,"files":1,"key":"k","widgets":[{"id":"a","name":"a","entry":"w.html","sizes":["s"],"default":"s","open":"/"}]}],"created_at":1,"updated_at":1}`
	var rec appRecord
	if err := json.Unmarshal([]byte(raw), &rec); err != nil {
		t.Fatal(err)
	}
	if rec.ShowIcon != nil || rec.Versions[0].ShowIcon != nil {
		t.Fatalf("decoded %v", rec)
	}
	p, _ := appsPlugin()
	if _, ok := p.appView(&rec, map[string]*model.User{})["show_icon"]; ok {
		t.Fatal("an old record's view has show_icon")
	}
	again, _ := json.Marshal(rec)
	if strings.Contains(string(again), "show_icon") || strings.Contains(string(again), "iconReset") {
		t.Fatalf("re-encoded: %s", again)
	}
}

func TestBenchReports(t *testing.T) {
	p, _ := appsPlugin()
	other := strings.Repeat("o", 26)
	for i := 0; i < benchKept+3; i++ {
		w := do(p, personID, http.MethodPost, "/v2/debug/bench", fmt.Sprintf(`{"kind": "apps_scroll", "n": %d}`, i))
		if w.Code != http.StatusCreated || !strings.Contains(w.Body.String(), `"id"`) {
			t.Fatalf("post %d: %d %s", i, w.Code, w.Body.String())
		}
	}
	w := do(p, personID, http.MethodGet, "/v2/debug/bench?last=2", "")
	var out struct {
		Reports []benchEntry `json:"reports"`
	}
	_ = json.Unmarshal(w.Body.Bytes(), &out)
	if w.Code != http.StatusOK || len(out.Reports) != 2 || !strings.Contains(string(out.Reports[0].Report), `"n":22`) {
		t.Fatalf("get: %d %s", w.Code, w.Body.String())
	}
	w = do(p, personID, http.MethodGet, "/v2/debug/bench", "")
	_ = json.Unmarshal(w.Body.Bytes(), &out)
	if len(out.Reports) != benchKept {
		t.Fatalf("kept %d", len(out.Reports))
	}
	// The bot reads the person's; another person may not.
	if w := do(p, botID, http.MethodGet, "/v2/debug/bench?user_id="+personID+"&last=1", ""); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"n":22`) {
		t.Fatalf("bot read: %d %s", w.Code, w.Body.String())
	}
	if w := do(p, other, http.MethodGet, "/v2/debug/bench?user_id="+personID, ""); w.Code != http.StatusForbidden {
		t.Fatalf("another person: %d %s", w.Code, w.Body.String())
	}
	if w := do(p, personID, http.MethodPost, "/v2/debug/bench", `[1, 2]`); w.Code != http.StatusBadRequest {
		t.Fatalf("not an object: %d", w.Code)
	}
	// Another person's own list is theirs.
	if w := do(p, other, http.MethodGet, "/v2/debug/bench", ""); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"reports":[]`) {
		t.Fatalf("empty: %d %s", w.Code, w.Body.String())
	}
}

// Background tab capabilities (docs/relay-background-tabs.md §2): "background" and its alias "background_audio".
func TestBackgroundInTheManifest(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Music", "music")
	good := []struct {
		manifest string
		want     string // fmt.Sprint of the version's background; "<nil>": absent
	}{
		{`{"background": ["audio"]}`, "[audio]"},
		{`{"background": ["keepalive", "audio"]}`, "[audio keepalive]"},
		{`{"background": []}`, "<nil>"},
		{`{"background_audio": true}`, "[audio]"},
		{`{"background_audio": false}`, "<nil>"},
		{`{"background": ["keepalive"], "background_audio": true}`, "[audio keepalive]"},
		{`{"background": ["audio"], "background_audio": true}`, "[audio]"},
		{`{"name": "x"}`, "<nil>"},
	}
	for _, c := range good {
		code, out := pushFiles(t, p, "music", map[string]string{"index.html": "<p>", "relay.json": c.manifest})
		if code != http.StatusOK {
			t.Fatalf("%s: %d %v", c.manifest, code, out)
		}
		if got := fmt.Sprint(out["version"].(map[string]any)["background"]); got != c.want {
			t.Errorf("%s: background %s, want %s", c.manifest, got, c.want)
		}
	}
	bad := []struct{ manifest, detail string }{
		{`{"background": "audio"}`, "background lists audio and/or keepalive"},
		{`{"background": [1]}`, "background lists audio and/or keepalive"},
		{`{"background": null}`, "background lists audio and/or keepalive"},
		{`{"background": ["video"]}`, `"video" is not one of them`},
		{`{"background": ["audio", "audio"]}`, `"audio" is listed twice`},
		{`{"background_audio": "yes"}`, "background_audio must be true or false"},
		{`{"background_audio": null}`, "background_audio must be true or false"},
	}
	for _, c := range bad {
		code, out := pushFiles(t, p, "music", map[string]string{"index.html": "<p>", "relay.json": c.manifest})
		if code != http.StatusBadRequest || out["error"] != "bad_manifest" || !strings.Contains(fmt.Sprint(out["detail"]), c.detail) {
			t.Errorf("%s: %d %v (want %q)", c.manifest, code, out, c.detail)
		}
	}
	// The app (GET /v1/apps/{id}) and the app list carry it in the versions.
	if code, out := pushFiles(t, p, "music", map[string]string{"index.html": "<p>", "relay.json": `{"background": ["audio"]}`}); code != http.StatusOK {
		t.Fatalf("push: %d %v", code, out)
	}
	if w := do(p, botID, http.MethodGet, "/v1/apps/music", ""); !strings.Contains(w.Body.String(), `"background":["audio"]`) {
		t.Fatalf("app view: %s", w.Body.String())
	}
	if w := do(p, personID, http.MethodGet, "/v1/apps", ""); !strings.Contains(w.Body.String(), `"background":["audio"]`) {
		t.Fatalf("app list: %s", w.Body.String())
	}
}
