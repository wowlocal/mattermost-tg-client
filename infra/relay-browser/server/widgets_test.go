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
