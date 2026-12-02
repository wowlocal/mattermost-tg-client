package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"testing"
)

func appsPlugin() (*Plugin, *fakeAPI) {
	api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, status: "online"}
	return newPlugin(api), api
}

func decodeApp(t *testing.T, body string) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal([]byte(body), &m); err != nil {
		t.Fatalf("not JSON: %s", body)
	}
	return m
}

func createApp(t *testing.T, p *Plugin, name, slug string) map[string]any {
	t.Helper()
	body, _ := json.Marshal(map[string]any{"user_id": personID, "channel_id": channelID, "name": name, "slug": slug, "icon": "💧", "color": "#2a9df4"})
	w := do(p, botID, http.MethodPost, "/v1/apps", string(body))
	if w.Code != http.StatusCreated {
		t.Fatalf("create: %d %s", w.Code, w.Body.String())
	}
	return decodeApp(t, w.Body.String())
}

func pushBody(files map[string]string, base string) string {
	enc := map[string]string{}
	for k, v := range files {
		enc[k] = base64.StdEncoding.EncodeToString([]byte(v))
	}
	b, _ := json.Marshal(map[string]any{"files": enc, "base_version": base, "message": "m"})
	return string(b)
}

func push(t *testing.T, p *Plugin, id, html, base string) map[string]any {
	t.Helper()
	w := do(p, botID, http.MethodPost, "/v1/apps/"+id+"/versions", pushBody(map[string]string{"index.html": html, "app.js": "x()"}, base))
	if w.Code != http.StatusOK {
		t.Fatalf("push: %d %s", w.Code, w.Body.String())
	}
	return decodeApp(t, w.Body.String())
}

func TestAppCreatePushAndRead(t *testing.T) {
	p, api := appsPlugin()
	app := createApp(t, p, "Water tracker!", "")
	if app["id"] != "water-tracker" || app["head"] != "" || app["bot_user_id"] != botID || app["channel_id"] != channelID {
		t.Fatalf("app %v", app)
	}
	res := push(t, p, "water-tracker", "<h1>v1</h1>", "")
	if v := res["version"].(map[string]any); v["id"] != "v1" || v["files"].(float64) != 2 {
		t.Fatalf("version %v", v)
	}
	res = push(t, p, "water-tracker", "<h1>v2</h1>", "v1")
	if res["app"].(map[string]any)["head"] != "v2" {
		t.Fatalf("head %v", res["app"])
	}
	// The person sees it; the bot lists it for the person; someone else gets 404.
	w := do(p, personID, http.MethodGet, "/v1/apps", "")
	list := decodeApp(t, w.Body.String())["apps"].([]any)
	if len(list) != 1 || list[0].(map[string]any)["head"] != "v2" || list[0].(map[string]any)["bot_username"] == nil {
		t.Fatalf("list %s", w.Body.String())
	}
	if w := do(p, botID, http.MethodGet, "/v1/apps?user_id="+personID, ""); !strings.Contains(w.Body.String(), "water-tracker") {
		t.Fatalf("bot list %s", w.Body.String())
	}
	if w := do(p, otherID, http.MethodGet, "/v1/apps/water-tracker", ""); w.Code != http.StatusNotFound {
		t.Fatalf("other read %d", w.Code)
	}
	w = do(p, personID, http.MethodGet, "/v1/apps/water-tracker/versions/head", "")
	snap := decodeApp(t, w.Body.String())
	html, _ := base64.StdEncoding.DecodeString(snap["files"].(map[string]any)["index.html"].(string))
	if snap["id"] != "v2" || string(html) != "<h1>v2</h1>" {
		t.Fatalf("snapshot %s", w.Body.String())
	}
	// Every change is published to the person only.
	api.mu.Lock()
	defer api.mu.Unlock()
	if len(api.events) != 3 || api.events[2] != "app_changed>"+personID || api.payloads[2]["kind"] != "version" || api.payloads[2]["head"] != "v2" {
		t.Fatalf("events %v %v", api.events, api.payloads)
	}
}

func TestAppPushChecks(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Habits", "habits")
	push(t, p, "habits", "a", "")
	cases := []struct {
		files map[string]string
		base  string
		code  string
	}{
		{map[string]string{"index.html": "x"}, "v9", "head_moved"},
		{map[string]string{"app.js": "x"}, "", "no_index"},
		{map[string]string{"index.html": "x", "../etc": "x"}, "", "bad_path"},
		{map[string]string{"index.html": "x", "/abs.js": "x"}, "", "bad_path"},
		{map[string]string{"index.html": "x", "__data/x": "x"}, "", "bad_path"},
		{map[string]string{"index.html": strings.Repeat("x", maxAppBytes+1)}, "", "too_large"},
	}
	for _, c := range cases {
		w := do(p, botID, http.MethodPost, "/v1/apps/habits/versions", pushBody(c.files, c.base))
		if !strings.Contains(w.Body.String(), c.code) {
			t.Errorf("%s: %d %s", c.code, w.Code, w.Body.String()[:min(200, w.Body.Len())])
		}
	}
	// Only the bot makes apps; the person cannot be a bot or absent from the channel.
	body, _ := json.Marshal(map[string]any{"user_id": personID, "channel_id": channelID, "name": "x"})
	if w := do(p, personID, http.MethodPost, "/v1/apps", string(body)); w.Code != http.StatusForbidden {
		t.Errorf("person create %d", w.Code)
	}
	body, _ = json.Marshal(map[string]any{"user_id": otherID, "channel_id": channelID, "name": "x"})
	if w := do(p, botID, http.MethodPost, "/v1/apps", string(body)); w.Code != http.StatusForbidden {
		t.Errorf("not a member %d", w.Code)
	}
}

func TestAppIdsAreNeverReused(t *testing.T) {
	p, _ := appsPlugin()
	if id := createApp(t, p, "Water", "")["id"]; id != "water" {
		t.Fatal(id)
	}
	if id := createApp(t, p, "Water", "")["id"]; id != "water-2" {
		t.Fatal(id)
	}
	if w := do(p, personID, http.MethodDelete, "/v1/apps/water", ""); w.Code != http.StatusOK {
		t.Fatalf("delete %d %s", w.Code, w.Body.String())
	}
	if w := do(p, personID, http.MethodGet, "/v1/apps/water", ""); w.Code != http.StatusNotFound {
		t.Fatalf("deleted app still readable: %d", w.Code)
	}
	// The deleted app's id stays taken: a new "water" gets a new origin on the device (fresh storage).
	if id := createApp(t, p, "Water", "")["id"]; id != "water-3" {
		t.Fatal(id)
	}
	w := do(p, personID, http.MethodGet, "/v1/apps", "")
	if s := w.Body.String(); strings.Contains(s, `"id":"water"`) || !strings.Contains(s, "water-2") || !strings.Contains(s, "water-3") {
		t.Fatalf("list after delete %s", s)
	}
}

func TestAppRenameKeepsIdAndRollbackCopies(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Water", "")
	push(t, p, "water", "one", "")
	push(t, p, "water", "two", "")
	w := do(p, personID, http.MethodPatch, "/v1/apps/water", `{"name":"Hydration","icon":"🥤"}`)
	if app := decodeApp(t, w.Body.String()); app["id"] != "water" || app["name"] != "Hydration" || app["icon"] != "🥤" || app["head"] != "v2" {
		t.Fatalf("rename %s", w.Body.String())
	}
	w = do(p, botID, http.MethodPost, "/v1/apps/water/rollback", `{"version":"v1"}`)
	res := decodeApp(t, w.Body.String())
	v := res["version"].(map[string]any)
	if v["id"] != "v3" || v["from"] != "v1" || res["app"].(map[string]any)["head"] != "v3" {
		t.Fatalf("rollback %s", w.Body.String())
	}
	w = do(p, personID, http.MethodGet, "/v1/apps/water/versions/v3", "")
	html, _ := base64.StdEncoding.DecodeString(decodeApp(t, w.Body.String())["files"].(map[string]any)["index.html"].(string))
	if string(html) != "one" {
		t.Fatalf("rolled back to %q", html)
	}
	if w := do(p, botID, http.MethodPost, "/v1/apps/water/rollback", `{"version":"v42"}`); w.Code != http.StatusNotFound {
		t.Fatalf("unknown version %d", w.Code)
	}
}

func TestAppKeepsTwentyVersions(t *testing.T) {
	p, api := appsPlugin()
	createApp(t, p, "Many", "")
	for i := 1; i <= 23; i++ {
		push(t, p, "many", fmt.Sprintf("v%d", i), "")
	}
	w := do(p, personID, http.MethodGet, "/v1/apps/many", "")
	versions := decodeApp(t, w.Body.String())["versions"].([]any)
	if len(versions) != appVersionsKept || versions[0].(map[string]any)["id"] != "v4" || versions[19].(map[string]any)["id"] != "v23" {
		t.Fatalf("versions %v", versions)
	}
	snapshots := 0
	api.mu.Lock()
	for k := range api.kv {
		if strings.HasPrefix(k, "appv:many:") {
			snapshots++
		}
	}
	api.mu.Unlock()
	if snapshots != appVersionsKept {
		t.Fatalf("%d snapshots kept", snapshots)
	}
	if w := do(p, personID, http.MethodGet, "/v1/apps/many/versions/v3", ""); w.Code != http.StatusNotFound {
		t.Fatalf("dropped version %d", w.Code)
	}
}

func TestAppConcurrentPushesGetDistinctVersions(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Race", "")
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			do(p, botID, http.MethodPost, "/v1/apps/race/versions", pushBody(map[string]string{"index.html": fmt.Sprint(i)}, ""))
		}(i)
	}
	wg.Wait()
	w := do(p, personID, http.MethodGet, "/v1/apps/race", "")
	app := decodeApp(t, w.Body.String())
	seen := map[string]bool{}
	for _, v := range app["versions"].([]any) {
		seen[v.(map[string]any)["id"].(string)] = true
	}
	if len(seen) != 8 || app["head"] != "v8" {
		t.Fatalf("versions %v head %v", seen, app["head"])
	}
}

func TestAppData(t *testing.T) {
	p, api := appsPlugin()
	createApp(t, p, "Disk", "")
	w := do(p, botID, http.MethodPut, "/v1/apps/disk/data/stats", `{"free_gb": 120.5}`)
	res := decodeApp(t, w.Body.String())
	if w.Code != http.StatusOK || res["etag"] == "" || res["keys"].([]any)[0] != "stats" {
		t.Fatalf("put %d %s", w.Code, w.Body.String())
	}
	if w := do(p, botID, http.MethodPut, "/v1/apps/disk/data/stats", `not json`); w.Code != http.StatusBadRequest {
		t.Fatalf("bad JSON %d", w.Code)
	}
	if w := do(p, botID, http.MethodPut, "/v1/apps/disk/data/../x", `1`); w.Code == http.StatusOK {
		t.Fatalf("bad key accepted")
	}
	w = do(p, personID, http.MethodGet, "/v1/apps/disk/data", "")
	data := decodeApp(t, w.Body.String())
	item := data["items"].(map[string]any)["stats"].(map[string]any)
	if item["value"].(map[string]any)["free_gb"] != 120.5 || item["updated_at"].(float64) == 0 || data["etag"] != res["etag"] {
		t.Fatalf("data %s", w.Body.String())
	}
	w = do(p, personID, http.MethodGet, "/v1/apps/disk", "")
	if decodeApp(t, w.Body.String())["data_etag"] != res["etag"] {
		t.Fatalf("app's data_etag %s", w.Body.String())
	}
	api.mu.Lock()
	last := api.payloads[len(api.payloads)-1]
	api.mu.Unlock()
	if last["kind"] != "data" || last["data_etag"] != res["etag"] {
		t.Fatalf("data event %v", last)
	}
	if w := do(p, botID, http.MethodDelete, "/v1/apps/disk/data/stats", ""); w.Code != http.StatusOK {
		t.Fatalf("delete key %d", w.Code)
	}
	if w := do(p, personID, http.MethodGet, "/v1/apps/disk/data", ""); strings.Contains(w.Body.String(), "free_gb") {
		t.Fatalf("key kept %s", w.Body.String())
	}
}

func TestEvalOnOwnAppWithoutAllowedSites(t *testing.T) {
	p, api := appsPlugin()
	createApp(t, p, "Water", "")
	api.config = configuration{} // EvalAllowedSites empty: eval is off for websites
	body := func(app string) string {
		b, _ := json.Marshal(map[string]any{"id": "c-" + shortID() + "-x", "user_id": personID, "channel_id": channelID, "action": "eval",
			"args": map[string]any{"code": "return 1", "purpose": "p", "app": app}, "timeout_ms": 3000})
		return string(b)
	}
	if w := do(p, botID, http.MethodPost, "/v2/commands?wait=0", body("")); w.Code != http.StatusForbidden {
		t.Fatalf("website eval with no sites: %d", w.Code)
	}
	if w := do(p, botID, http.MethodPost, "/v2/commands?wait=0", body("water")); w.Code != http.StatusAccepted {
		t.Fatalf("app eval: %d %s", w.Code, w.Body.String())
	}
	if w := do(p, botID, http.MethodPost, "/v2/commands?wait=0", body("nope")); w.Code != http.StatusForbidden {
		t.Fatalf("eval naming an unknown app: %d", w.Code)
	}
}

func TestCleanAppPath(t *testing.T) {
	for in, want := range map[string]string{
		"index.html": "index.html", "./js/a.js": "js/a.js", "a/../b": "", "../a": "", "/a": "", "a//b": "",
		"__data/x": "", "a?b": "", "": "", "css/site.css": "css/site.css",
	} {
		if got := cleanAppPath(in); got != want {
			t.Errorf("cleanAppPath(%q) = %q, want %q", in, got, want)
		}
	}
	if appSlug("  Water Tracker!!  ") != "water-tracker" || appSlug("🚰") != "app" || !validAppID("water-2") || validAppID("Water") || validAppID("-a") {
		t.Errorf("slug/id rules")
	}
}
