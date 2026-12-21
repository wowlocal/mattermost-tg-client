package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"
)

// docs/relay-nav-activity-hub.md §5.2, §5.3, §5.5: the Hub's widgets, the person's remove and mute, limits, the data
// coalescing, the events, the html route and the hub_snapshot command.

type hubClock struct{ t time.Time }

func (c *hubClock) now() time.Time          { return c.t }
func (c *hubClock) advance(d time.Duration) { c.t = c.t.Add(d) }

func hubPlugin(t *testing.T) (*Plugin, *fakeAPI, *hubClock) {
	t.Helper()
	api := onlineAPI()
	p := newV2(api)
	clock := &hubClock{t: time.Now()}
	p.now = clock.now
	return p, api, clock
}

const hubHTML = `<div id=o></div><script>const TW=window.TelegramWidget;function r(){}r();TW&&TW.ready()</script>`

func hubRequest(fields map[string]any) string {
	body := map[string]any{"user_id": personID, "channel_id": channelID}
	for k, v := range fields {
		body[k] = v
	}
	b, _ := json.Marshal(body)
	return string(b)
}

func hubPost(p *Plugin, actor string, fields map[string]any) *responseView {
	base := map[string]any{"slug": "build", "title": "Build", "html": hubHTML, "template": "stat",
		"fields": map[string]any{"title": "Build", "value": 42}}
	for k, v := range fields {
		if v == nil {
			delete(base, k)
		} else {
			base[k] = v
		}
	}
	return decode(do(p, actor, http.MethodPost, "/v1/hub/widgets", hubRequest(base)))
}

func hubPatch(p *Plugin, slug string, fields map[string]any) *responseView {
	return decode(do(p, botID, http.MethodPatch, "/v1/hub/widgets/"+slug, hubRequest(fields)))
}

func (a *fakeAPI) hubEvents() []map[string]any {
	a.mu.Lock()
	defer a.mu.Unlock()
	var out []map[string]any
	for i, e := range a.events {
		if strings.HasPrefix(e, "hub_changed>") {
			out = append(out, a.payloads[i])
		}
	}
	return out
}

func personHub(t *testing.T, p *Plugin) map[string]any {
	t.Helper()
	v := decode(do(p, personID, http.MethodGet, "/v1/hub", ""))
	if v.code != 200 {
		t.Fatalf("person's hub: %d %s", v.code, v.raw)
	}
	return v.body
}

func TestHubPostListHTMLAndTheEvent(t *testing.T) {
	p, api, _ := hubPlugin(t)
	v := hubPost(p, botID, map[string]any{"link": map[string]any{"url": "https://ci.example.com/run/7"}, "stale_after": 600,
		"relevance": json.RawMessage(`{"topic": "ci",  "weight": 0.5}`)})
	if v.code != 200 || v.body["created"] != true || v.body["visible"] != true || v.body["muted"] != false {
		t.Fatalf("post: %d %s", v.code, v.raw)
	}
	widget := v.body["widget"].(map[string]any)
	if widget["id"] != botID+".build" || widget["html_rev"] != 1.0 || widget["data_rev"] != 1.0 || widget["size"] != "s" {
		t.Fatalf("widget %v", widget)
	}
	// A template widget's data mirrors its fields; the relevance comes back as sent (compacted).
	if fmt.Sprint(widget["data"]) != fmt.Sprint(widget["fields"]) || !strings.Contains(v.raw, `"relevance":{"topic":"ci","weight":0.5}`) {
		t.Fatalf("data/fields/relevance: %s", v.raw)
	}
	events := api.hubEvents()
	if len(events) != 1 || events[0]["kind"] != "post" || events[0]["rev"] != int64(1) || events[0]["slug"] != "build" ||
		events[0]["bot"] != botID || events[0]["html_rev"] != 1 || events[0]["data_rev"] != 1 || events[0]["created"] != true {
		t.Fatalf("events %v", events)
	}
	if api.eventNames()[0] != "hub_changed>"+personID {
		t.Fatalf("event to %v", api.eventNames())
	}
	hub := personHub(t, p)
	list := hub["widgets"].([]any)
	if len(list) != 1 || hub["rev"] != 1.0 || len(hub["muted_bots"].([]any)) != 0 {
		t.Fatalf("hub %v", hub)
	}
	w := list[0].(map[string]any)
	if w["html"] != nil || w["bot_username"] != "u"+botID[:3] || w["template"] != "stat" || w["stale_after"] != 600.0 ||
		w["link"].(map[string]any)["url"] != "https://ci.example.com/run/7" || w["fields"].(map[string]any)["value"] != 42.0 {
		t.Fatalf("listed %v", w)
	}
	// The html: the person, or that bot with user_id; ETag = html_rev.
	r := do(p, personID, http.MethodGet, "/v1/hub/widgets/"+botID+"/build/html", "")
	if r.Code != 200 || r.Body.String() != hubHTML || r.Header().Get("ETag") != `"1"` || !strings.HasPrefix(r.Header().Get("Content-Type"), "text/html") {
		t.Fatalf("html: %d %v %s", r.Code, r.Header(), r.Body.String())
	}
	cond := httpGetWith(p, personID, "/v1/hub/widgets/"+botID+"/build/html", map[string]string{"If-None-Match": `"1"`})
	if cond.Code != http.StatusNotModified {
		t.Fatalf("conditional: %d", cond.Code)
	}
	if r := do(p, botID, http.MethodGet, "/v1/hub/widgets/"+botID+"/build/html?user_id="+personID, ""); r.Code != 200 {
		t.Fatalf("bot html: %d", r.Code)
	}
	if r := do(p, otherID, http.MethodGet, "/v1/hub/widgets/"+botID+"/build/html", ""); r.Code != 404 {
		t.Fatalf("someone else read it: %d", r.Code)
	}
}

func httpGetWith(p *Plugin, actor, path string, headers map[string]string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(http.MethodGet, path, nil)
	r.Header.Set("Mattermost-User-Id", actor)
	for k, v := range headers {
		r.Header.Set(k, v)
	}
	w := httptest.NewRecorder()
	p.ServeHTTP(nil, w, r)
	return w
}

func TestHubReplaceKeepsIdAndRevs(t *testing.T) {
	p, api, clock := hubPlugin(t)
	first := hubPost(p, botID, nil).body["widget"].(map[string]any)
	clock.advance(3 * time.Second)
	// The same html and fields: nothing moves but updated_at.
	v := hubPost(p, botID, map[string]any{"title": "Build #2"})
	w := v.body["widget"].(map[string]any)
	if v.body["created"] != false || w["created_at"] != first["created_at"] || w["html_rev"] != 1.0 || w["data_rev"] != 1.0 || w["title"] != "Build #2" {
		t.Fatalf("replace: %s", v.raw)
	}
	// New html and fields: both revs move.
	v = hubPost(p, botID, map[string]any{"html": hubHTML + " ", "fields": map[string]any{"title": "Build", "value": 43}})
	w = v.body["widget"].(map[string]any)
	if w["html_rev"] != 2.0 || w["data_rev"] != 2.0 {
		t.Fatalf("revs: %s", v.raw)
	}
	if n := len(api.hubEvents()); n != 3 {
		t.Fatalf("events %d", n)
	}
	if r := do(p, personID, http.MethodGet, "/v1/hub/widgets/"+botID+"/build/html", ""); r.Header().Get("ETag") != `"2"` {
		t.Fatalf("etag %v", r.Header())
	}
}

func TestHubDataTicksCoalesceAndCarryTheData(t *testing.T) {
	p, api, clock := hubPlugin(t)
	hubPost(p, botID, nil)
	index := string(api.kv[hubKey(personID)].value)
	// Within 2 s of the last data write: 429 with retry_after.
	v := hubPatch(p, "build", map[string]any{"fields": map[string]any{"title": "Build", "value": 50}})
	if v.code != http.StatusTooManyRequests || v.str("error") != "rate_limited" || v.body["retry_after"].(float64) <= 0 || v.body["retry_after"].(float64) > 2 {
		t.Fatalf("too soon: %d %s", v.code, v.raw)
	}
	clock.advance(2 * time.Second)
	v = hubPatch(p, "build", map[string]any{"fields": map[string]any{"title": "Build", "value": 50, "trend": "up", "spark": []int{1, 2, 3}}})
	if v.code != 200 || v.body["widget"].(map[string]any)["data_rev"] != 2.0 || v.body["visible"] != true {
		t.Fatalf("tick: %d %s", v.code, v.raw)
	}
	// A data tick leaves the index alone.
	if string(api.kv[hubKey(personID)].value) != index {
		t.Fatalf("the index changed on a data tick")
	}
	events := api.hubEvents()
	last := events[len(events)-1]
	data, _ := last["data"].(map[string]any)
	fields, _ := last["fields"].(map[string]any)
	if last["kind"] != "update" || last["rev"] != int64(2) || last["data_rev"] != 2 || data["value"] != 50.0 || fields["trend"] != "up" || last["meta"] != nil {
		t.Fatalf("update event %v", last)
	}
	// if_data_rev: a stale precondition is refused with the current rev.
	clock.advance(3 * time.Second)
	v = hubPatch(p, "build", map[string]any{"fields": map[string]any{"value": 51}, "if_data_rev": 1})
	if v.code != 409 || v.str("error") != "stale" || v.body["data_rev"] != 2.0 {
		t.Fatalf("stale: %d %s", v.code, v.raw)
	}
	// The same value again: not modified, no event.
	before := len(api.hubEvents())
	v = hubPatch(p, "build", map[string]any{"fields": map[string]any{"title": "Build", "value": 50, "trend": "up", "spark": []int{1, 2, 3}}})
	if v.code != 200 || v.body["not_modified"] != true || len(api.hubEvents()) != before {
		t.Fatalf("same value: %d %s", v.code, v.raw)
	}
	// A meta change goes to the index; the event says meta, without data. Not rate limited.
	v = hubPatch(p, "build", map[string]any{"title": "CI", "size": "m", "sizes": []string{"s", "m"}})
	if v.code != 200 || v.body["widget"].(map[string]any)["size"] != "m" {
		t.Fatalf("meta: %d %s", v.code, v.raw)
	}
	last = api.hubEvents()[len(api.hubEvents())-1]
	if last["meta"] != true || last["data"] != nil {
		t.Fatalf("meta event %v", last)
	}
	// New html through PATCH moves html_rev.
	v = hubPatch(p, "build", map[string]any{"html": "<b>x</b>"})
	if v.body["widget"].(map[string]any)["html_rev"] != 3.0 { // the person's counter: 1 (post), 2 (data), 3
		t.Fatalf("html: %s", v.raw)
	}
	// Unknown widget.
	if v := hubPatch(p, "nope", map[string]any{"title": "x"}); v.code != 404 || v.str("error") != "hub_widget_not_found" {
		t.Fatalf("unknown: %d %s", v.code, v.raw)
	}
}

func TestHubRawHTMLWidgetData(t *testing.T) {
	p, _, clock := hubPlugin(t)
	v := hubPost(p, botID, map[string]any{"slug": "weather", "template": nil, "fields": nil, "data": map[string]any{"t": 21}})
	if v.code != 200 || v.body["widget"].(map[string]any)["fields"] != nil || v.body["widget"].(map[string]any)["template"] != nil {
		t.Fatalf("raw post: %d %s", v.code, v.raw)
	}
	clock.advance(2 * time.Second)
	if v := hubPatch(p, "weather", map[string]any{"fields": map[string]any{"value": 1}}); v.code != 400 {
		t.Fatalf("fields on raw: %d %s", v.code, v.raw)
	}
	if v := hubPatch(p, "weather", map[string]any{"data": "22°"}); v.code != 200 || v.body["widget"].(map[string]any)["data"] != "22°" {
		t.Fatalf("data: %d %s", v.code, v.raw)
	}
}

func TestHubValidation(t *testing.T) {
	p, _, _ := hubPlugin(t)
	big := strings.Repeat("x", 1100)
	cases := map[string]map[string]any{
		"bad slug":            {"slug": "Build!"},
		"no title":            {"title": nil},
		"no html":             {"html": nil},
		"big html":            {"html": strings.Repeat("a", hubMaxHTML+1)},
		"bad template":        {"template": "chart"},
		"template, no fields": {"fields": nil},
		"fields, no template": {"template": nil},
		"no value":            {"fields": map[string]any{"title": "x"}},
		"big fields":          {"fields": map[string]any{"value": big}},
		"big data":            {"template": nil, "fields": nil, "data": big},
		"spark":               {"fields": map[string]any{"value": 1, "spark": []int{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13}}},
		"spark type":          {"fields": map[string]any{"value": 1, "spark": []any{1, "x"}}},
		"tone":                {"fields": map[string]any{"value": 1, "tone": "pink"}},
		"trend":               {"fields": map[string]any{"value": 1, "trend": "sideways"}},
		"steps":               {"template": "progress", "fields": map[string]any{"steps": []string{"a", "b", "c", "d", "e", "f", "g"}}},
		"current":             {"template": "progress", "fields": map[string]any{"steps": []string{"a", "b"}, "current": 2}},
		"percent":             {"template": "progress", "fields": map[string]any{"percent": 120}},
		"rows":                {"template": "list", "fields": map[string]any{"rows": []any{map[string]any{"label": "a"}, map[string]any{"label": "b"}, map[string]any{"label": "c"}, map[string]any{"label": "d"}, map[string]any{"label": "e"}}}},
		"no rows":             {"template": "list", "fields": map[string]any{"title": "x"}},
		"row state":           {"template": "list", "fields": map[string]any{"rows": []any{map[string]any{"label": "a", "state": "great"}}}},
		"row label":           {"template": "list", "fields": map[string]any{"rows": []any{map[string]any{"value": "a"}}}},
		"size":                {"size": "l"},
		"size not in sizes":   {"size": "m", "sizes": []string{"s"}},
		"link two kinds":      {"link": map[string]any{"chat": true, "url": "https://x.y"}},
		"link url":            {"link": map[string]any{"url": "javascript:alert(1)"}},
		"link post":           {"link": map[string]any{"post": "nope"}},
		"link open value":     {"link": map[string]any{"url": "https://x.y", "open": "popup"}},
		"link open no url":    {"link": map[string]any{"chat": true, "open": "external"}},
		"link only open":      {"link": map[string]any{"open": "external"}},
		"link scheme browser": {"link": map[string]any{"url": "spotify:track:42", "open": "external"}},
		"link file":           {"link": map[string]any{"url": "file:///etc/hosts", "open": "app"}},
		"link no scheme":      {"link": map[string]any{"url": "x.y/z"}},
		"relevance array":     {"relevance": []int{1}},
		"relevance big":       {"relevance": map[string]any{"x": strings.Repeat("y", 8300)}},
		"expired":             {"expires_at": time.Now().Add(-time.Hour).UnixMilli()},
		"both expiries":       {"expires_in": 60, "expires_at": time.Now().Add(time.Hour).UnixMilli()},
		"stale_after":         {"stale_after": -1},
	}
	for name, fields := range cases {
		if v := hubPost(p, botID, fields); v.code != 400 || v.str("error") != "bad_widget" {
			t.Errorf("%s: %d %s", name, v.code, v.raw)
		}
	}
	// The good forms of the other templates.
	ok := map[string]map[string]any{
		"progress": {"slug": "p", "template": "progress", "fields": map[string]any{"title": "Deploy", "steps": []string{"build", "test", "ship"}, "current": 1, "percent": 40, "eta": "5 min", "tone": "info"}},
		"list":     {"slug": "l", "template": "list", "size": "m", "fields": map[string]any{"title": "Services", "rows": []any{map[string]any{"label": "api", "value": "ok", "state": "ok"}, map[string]any{"label": "db", "value": 3}}}},
		"links":    {"slug": "k", "link": map[string]any{"app": "notes", "path": "/#x"}},
		"post":     {"slug": "q", "link": map[string]any{"post": strings.Repeat("z", 26)}},
	}
	for name, fields := range ok {
		if v := hubPost(p, botID, fields); v.code != 200 {
			t.Errorf("%s: %d %s", name, v.code, v.raw)
		}
	}
	// Only bots in the channel, only for an active person.
	if v := hubPost(p, otherID, nil); v.code != 403 {
		t.Errorf("a person posted: %d %s", v.code, v.raw)
	}
	if r := do(p, "", http.MethodGet, "/v1/hub", ""); r.Code != 401 {
		t.Errorf("no session: %d", r.Code)
	}
}

func TestHubLimits(t *testing.T) {
	p, _, _ := hubPlugin(t)
	for i := 0; i < hubMaxPerBot; i++ {
		if v := hubPost(p, botID, map[string]any{"slug": fmt.Sprintf("w%d", i)}); v.code != 200 {
			t.Fatalf("post %d: %d %s", i, v.code, v.raw)
		}
	}
	v := hubPost(p, botID, map[string]any{"slug": "seventh"})
	if v.code != 409 || v.str("error") != "hub_full" || fmt.Sprint(v.body["slugs"]) != "[w0 w1 w2 w3 w4 w5]" {
		t.Fatalf("seventh: %d %s", v.code, v.raw)
	}
	// Replacing one of its six is fine.
	if v := hubPost(p, botID, map[string]any{"slug": "w0", "title": "again"}); v.code != 200 {
		t.Fatalf("replace at the limit: %d %s", v.code, v.raw)
	}
	// 24 per person, all bots together: other bots' widgets seeded in the index.
	p2, _, _ := hubPlugin(t)
	_, err := p2.updateHub(personID, func(x *hubIndex) error {
		x.Widgets = map[string]map[string]*hubMeta{}
		for b := 0; b < 4; b++ {
			bot := strings.Repeat(string(rune('d'+b)), 26)
			x.Widgets[bot] = map[string]*hubMeta{}
			for i := 0; i < 6; i++ {
				slug := fmt.Sprintf("x%d", i)
				x.Widgets[bot][slug] = &hubMeta{ID: hubWidgetID(bot, slug), Bot: bot, Slug: slug, Title: "x", Size: "s", Sizes: []string{"s"}}
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if v := hubPost(p2, botID, nil); v.code != 409 || v.str("error") != "hub_full" || !strings.Contains(v.str("detail"), "24") {
		t.Fatalf("25th: %d %s", v.code, v.raw)
	}
}

func TestHubPersonRemoveAndTombstone(t *testing.T) {
	p, api, clock := hubPlugin(t)
	hubPost(p, botID, nil)
	// Someone else cannot remove it from the person's Hub (it is not in theirs).
	if r := do(p, otherID, http.MethodDelete, "/v1/hub/widgets/"+botID+"/build", ""); r.Code != 404 {
		t.Fatalf("other: %d", r.Code)
	}
	v := decode(do(p, personID, http.MethodDelete, "/v1/hub/widgets/"+botID+"/build", ""))
	if v.code != 200 || v.body["removed_until"] == nil {
		t.Fatalf("remove: %d %s", v.code, v.raw)
	}
	last := api.hubEvents()[len(api.hubEvents())-1]
	if last["kind"] != "remove" || last["by"] != "person" || last["slug"] != "build" {
		t.Fatalf("event %v", last)
	}
	if _, ok := api.kv[hubBodyKey(personID, botID, "build")]; ok {
		t.Fatalf("the body stayed")
	}
	// The bot's re-post and update are refused; its list shows the removed slug.
	if v := hubPost(p, botID, nil); v.code != 409 || v.str("error") != "removed_by_person" || v.body["removed_until"] == nil {
		t.Fatalf("re-post: %d %s", v.code, v.raw)
	}
	if v := hubPatch(p, "build", map[string]any{"title": "x"}); v.code != 409 || v.str("error") != "removed_by_person" {
		t.Fatalf("update: %d %s", v.code, v.raw)
	}
	mine := decode(do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID+"&channel_id="+channelID, ""))
	if removed := mine.body["removed"].([]any); len(removed) != 1 || removed[0] != "build" || mine.body["removed_until"].(map[string]any)["build"] == nil {
		t.Fatalf("bot's list: %s", mine.raw)
	}
	// The person asked again: after_removal.
	if v := hubPost(p, botID, map[string]any{"after_removal": true}); v.code != 200 || v.body["created"] != true {
		t.Fatalf("after_removal: %d %s", v.code, v.raw)
	}
	// Removed again; after 7 days the tombstone is gone.
	do(p, personID, http.MethodDelete, "/v1/hub/widgets/"+botID+"/build", "")
	clock.advance(hubTombstone + time.Minute)
	if v := hubPost(p, botID, nil); v.code != 200 {
		t.Fatalf("after 7 days: %d %s", v.code, v.raw)
	}
	if r := do(p, personID, http.MethodDelete, "/v1/hub/widgets/"+botID+"/nope", ""); r.Code != 404 {
		t.Fatalf("unknown: %d", r.Code)
	}
}

func TestHubMute(t *testing.T) {
	p, api, clock := hubPlugin(t)
	hubPost(p, botID, nil)
	v := decode(do(p, personID, http.MethodPut, "/v1/hub/mute", `{"bot":"`+botID+`","muted":true}`))
	if v.code != 200 || fmt.Sprint(v.body["muted_bots"]) != "["+botID+"]" {
		t.Fatalf("mute: %d %s", v.code, v.raw)
	}
	last := api.hubEvents()[len(api.hubEvents())-1]
	if last["kind"] != "mute" || last["muted"] != true || last["bot"] != botID {
		t.Fatalf("event %v", last)
	}
	rev := last["rev"]
	before := len(api.hubEvents())
	// Writes are stored and answer muted; no events, no rev.
	clock.advance(3 * time.Second)
	v = hubPatch(p, "build", map[string]any{"fields": map[string]any{"value": 7}})
	if v.code != 200 || v.body["muted"] != true || v.body["visible"] != false {
		t.Fatalf("muted patch: %d %s", v.code, v.raw)
	}
	if w := hubPost(p, botID, map[string]any{"slug": "other"}); w.body["muted"] != true || w.body["visible"] != false {
		t.Fatalf("muted post: %s", w.raw)
	}
	if len(api.hubEvents()) != before {
		t.Fatalf("events while muted: %v", api.hubEvents()[before:])
	}
	hub := personHub(t, p)
	if hub["rev"] != float64(rev.(int64)) {
		t.Fatalf("rev moved: %v vs %v", hub["rev"], rev)
	}
	for _, w := range hub["widgets"].([]any) {
		if w.(map[string]any)["muted"] != true {
			t.Fatalf("not flagged: %v", w)
		}
	}
	if mine := decode(do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID+"&channel_id="+channelID, "")); mine.body["muted"] != true {
		t.Fatalf("bot's view: %s", mine.raw)
	}
	// Unmute; the same mute twice changes nothing.
	decode(do(p, personID, http.MethodPut, "/v1/hub/mute", `{"bot":"`+botID+`","muted":false}`))
	n := len(api.hubEvents())
	decode(do(p, personID, http.MethodPut, "/v1/hub/mute", `{"bot":"`+botID+`","muted":false}`))
	if len(api.hubEvents()) != n || api.hubEvents()[n-1]["muted"] != false {
		t.Fatalf("unmute events %v", api.hubEvents())
	}
	if r := do(p, personID, http.MethodPut, "/v1/hub/mute", `{"bot":"x"}`); r.Code != 400 {
		t.Fatalf("bad mute: %d", r.Code)
	}
}

func TestHubExpiryAndBotDelete(t *testing.T) {
	p, api, clock := hubPlugin(t)
	hubPost(p, botID, map[string]any{"slug": "soon", "expires_in": 60})
	hubPost(p, botID, map[string]any{"slug": "stays"})
	if n := len(personHub(t, p)["widgets"].([]any)); n != 2 {
		t.Fatalf("before: %d", n)
	}
	clock.advance(61 * time.Second)
	hub := personHub(t, p)
	if list := hub["widgets"].([]any); len(list) != 1 || list[0].(map[string]any)["slug"] != "stays" {
		t.Fatalf("after: %v", hub)
	}
	// Purged lazily: the index and the body are gone.
	x, _, _ := p.readHub(personID)
	if x.get(botID, "soon") != nil {
		t.Fatalf("not purged")
	}
	if _, ok := api.kv[hubBodyKey(personID, botID, "soon")]; ok {
		t.Fatalf("body not purged")
	}
	// The bot removes its own: an event; a second time is a no-op.
	r := decode(do(p, botID, http.MethodDelete, "/v1/hub/widgets/stays?user_id="+personID+"&channel_id="+channelID, ""))
	if r.code != 200 || r.body["removed"] != true {
		t.Fatalf("delete: %d %s", r.code, r.raw)
	}
	last := api.hubEvents()[len(api.hubEvents())-1]
	if last["kind"] != "remove" || last["by"] != "bot" {
		t.Fatalf("event %v", last)
	}
	if r := decode(do(p, botID, http.MethodDelete, "/v1/hub/widgets/stays?user_id="+personID+"&channel_id="+channelID, "")); r.body["removed"] != false {
		t.Fatalf("again: %s", r.raw)
	}
	// No tombstone after the bot's own remove.
	if v := hubPost(p, botID, map[string]any{"slug": "stays"}); v.code != 200 {
		t.Fatalf("re-post: %d %s", v.code, v.raw)
	}
	// expires_in 0 clears an end.
	clock.advance(3 * time.Second)
	hubPatch(p, "stays", map[string]any{"expires_in": 3600})
	if v := hubPatch(p, "stays", map[string]any{"expires_in": 0}); v.body["widget"].(map[string]any)["expires_at"] != nil {
		t.Fatalf("cleared: %s", v.raw)
	}
}

func TestHubBotSeesOnlyItsOwn(t *testing.T) {
	p, api, _ := hubPlugin(t)
	api.config.AllowHumanCallers = true // otherID acts as a second bot
	hubPost(p, botID, nil)
	if v := hubPost(p, otherID, map[string]any{"slug": "theirs"}); v.code != 200 {
		t.Fatalf("second bot: %d %s", v.code, v.raw)
	}
	mine := decode(do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID+"&channel_id="+channelID, ""))
	list := mine.body["widgets"].([]any)
	if len(list) != 1 || list[0].(map[string]any)["slug"] != "build" || mine.body["muted"] != false {
		t.Fatalf("bot's view: %s", mine.raw)
	}
	limits := mine.body["limits"].(map[string]any)
	if limits["per_bot"] != 6.0 || limits["used_by_you"] != 1.0 || limits["used"] != nil || mine.body["rev"] != nil {
		t.Fatalf("limits %v", limits)
	}
	// A bot cannot read another bot's html, nor change its widget (a PATCH addresses its own slugs only).
	if r := do(p, botID, http.MethodGet, "/v1/hub/widgets/"+otherID+"/theirs/html?user_id="+personID, ""); r.Code != 404 {
		t.Fatalf("other bot's html: %d", r.Code)
	}
	if v := hubPatch(p, "theirs", map[string]any{"title": "mine now"}); v.code != 404 {
		t.Fatalf("other bot's widget: %d", v.code)
	}
	if n := len(personHub(t, p)["widgets"].([]any)); n != 2 {
		t.Fatalf("person sees %d", n)
	}
}

func TestHubWidgetBotsAllowlist(t *testing.T) {
	p, api, _ := hubPlugin(t)
	hubPost(p, botID, nil)
	api.config.WidgetBots = "@someoneelse"
	if v := hubPost(p, botID, map[string]any{"slug": "two"}); v.code != 403 || v.str("error") != "bot_not_allowed" {
		t.Fatalf("not allowed: %d %s", v.code, v.raw)
	}
	if n := len(personHub(t, p)["widgets"].([]any)); n != 0 {
		t.Fatalf("a disallowed bot's widget listed: %d", n)
	}
}

func TestHubFeaturesAndSnapshotCommand(t *testing.T) {
	p, _, _ := hubPlugin(t)
	cfg := decode(do(p, botID, http.MethodGet, "/v2/config", ""))
	if f := fmt.Sprint(cfg.body["features"]); !strings.Contains(f, "hub ") || !strings.Contains(f, "hub_snapshot") {
		t.Fatalf("features %v", f)
	}
	send := func(id string, args map[string]any) *responseView {
		b, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": "hub_snapshot",
			"args": args, "timeout_ms": 5000})
		return decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b)))
	}
	if v := send("hhhhhhhh-0000-4000-8000-000000000001", map[string]any{}); v.code != 404 || v.str("error") != "no_hub_widgets" {
		t.Fatalf("no widgets: %d %s", v.code, v.raw)
	}
	hubPost(p, botID, nil)
	if v := send("hhhhhhhh-0000-4000-8000-000000000002", map[string]any{"slug": "nope"}); v.code != 404 || v.str("error") != "hub_widget_not_found" {
		t.Fatalf("unknown slug: %d %s", v.code, v.raw)
	}
	if v := send("hhhhhhhh-0000-4000-8000-000000000003", map[string]any{"slug": "Bad!"}); v.code != 400 {
		t.Fatalf("bad slug: %d %s", v.code, v.raw)
	}
	id := "hhhhhhhh-0000-4000-8000-000000000004"
	if v := send(id, map[string]any{"slug": "build", "theme": "both"}); v.code != 202 {
		t.Fatalf("send: %d %s", v.code, v.raw)
	}
	// A device without the feature is refused the claim; one with it takes it.
	if a := ackWith(p, id, deviceA, `["widget_snapshot","app_snapshot"]`); a.code != 409 || a.str("error") != "unsupported" {
		t.Fatalf("old device: %d %s", a.code, a.raw)
	}
	if a := ackWith(p, id, deviceB, `["widget_snapshot","hub_snapshot"]`); a.code != 200 {
		t.Fatalf("new device: %d %s", a.code, a.raw)
	}
	if code := result(p, id, deviceB, `{"ok":true,"outcome":"snapshot"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	if v := send("hhhhhhhh-0000-4000-8000-000000000005", map[string]any{"slug": "all"}); v.code != 202 {
		t.Fatalf("all: %d %s", v.code, v.raw)
	}
}

// A rev is never given twice for a person: a widget removed (by the bot, by the person, by its expiry) and posted again
// under the same slug gets an html_rev and a data_rev above every earlier one, so a device's html cache (keyed by id
// and html_rev) never serves the old widget's html. Muted bots' writes draw from the same counter.
func TestHubRevsNeverRepeatAcrossRecreation(t *testing.T) {
	p, _, clock := hubPlugin(t)
	revs := func(v *responseView) (float64, float64) {
		t.Helper()
		w, ok := v.body["widget"].(map[string]any)
		if v.code != 200 || !ok {
			t.Fatalf("write: %d %s", v.code, v.raw)
		}
		return w["html_rev"].(float64), w["data_rev"].(float64)
	}
	h, d := revs(hubPost(p, botID, nil))
	clock.advance(3 * time.Second)
	// Climb: a new html and new data on the first widget.
	hubPatch(p, "build", map[string]any{"html": "<b>v2</b>"})
	h1, d1 := revs(hubPatch(p, "build", map[string]any{"fields": map[string]any{"title": "Build", "value": 7}}))
	if h1 <= h || d1 <= d {
		t.Fatalf("not rising: %v %v -> %v %v", h, d, h1, d1)
	}
	seen := map[float64]bool{}
	for _, r := range []float64{h, h1} {
		seen[r] = true
	}
	check := func(name string, v *responseView) {
		t.Helper()
		hh, dd := revs(v)
		if seen[hh] || hh <= h1 || dd <= d1 {
			t.Fatalf("%s: html_rev %v / data_rev %v repeat or fall below %v / %v", name, hh, dd, h1, d1)
		}
		seen[hh] = true
		h1, d1 = hh, dd
	}
	// The bot removes it and posts it again.
	do(p, botID, http.MethodDelete, "/v1/hub/widgets/build?user_id="+personID+"&channel_id="+channelID, "")
	check("after the bot's remove", hubPost(p, botID, nil))
	// The person removes it; the bot posts it again when asked.
	do(p, personID, http.MethodDelete, "/v1/hub/widgets/"+botID+"/build", "")
	check("after the person's remove", hubPost(p, botID, map[string]any{"after_removal": true}))
	// It expires and comes back.
	clock.advance(3 * time.Second)
	hubPatch(p, "build", map[string]any{"expires_in": 60})
	clock.advance(2 * time.Minute)
	personHub(t, p) // the lazy purge
	check("after expiry", hubPost(p, botID, nil))
	// Muted: the person's rev stays, the counter still moves.
	do(p, personID, http.MethodPut, "/v1/hub/mute", `{"bot":"`+botID+`","muted":true}`)
	do(p, botID, http.MethodDelete, "/v1/hub/widgets/build?user_id="+personID+"&channel_id="+channelID, "")
	check("muted, posted again", hubPost(p, botID, nil))
	// Another slug of the same person draws from the same counter too.
	check("another slug", hubPost(p, botID, map[string]any{"slug": "other"}))
}

// A person whose widgets a 0.13.0 plugin numbered from 1 gets revs above the Hub rev it had reached (every such rev
// moved the Hub rev too), so an old cached html_rev is not given again either.
func TestHubSeqStartsAboveTheHubRev(t *testing.T) {
	p, api, _ := hubPlugin(t)
	api.kv = map[string]kvEntry{hubRevKey(personID): {value: []byte("41")}}
	h, d := hubPost(p, botID, nil).body["widget"].(map[string]any)["html_rev"], hubPost(p, botID, map[string]any{"slug": "two"}).body["widget"].(map[string]any)["data_rev"]
	if h != 42.0 || d != 43.0 {
		t.Fatalf("seeded revs: %v %v", h, d)
	}
}

// M1: a PATCH computes the new meta from the stored one inside the compare-and-set: another write's change of a
// different field in between is kept, and a widget removed and posted again meanwhile is not overwritten.
func TestHubPatchMetaKeepsAConcurrentChange(t *testing.T) {
	p, _, _ := hubPlugin(t)
	hubPost(p, botID, nil)
	t.Cleanup(func() { hubTestHook = nil })
	fired := false
	hubTestHook = func(point string) {
		if point == "patch_meta" && !fired {
			fired = true
			if v := hubPatch(p, "build", map[string]any{"link": map[string]any{"url": "https://ci.example/7"}}); v.code != 200 {
				t.Errorf("the concurrent PATCH: %d %s", v.code, v.raw)
			}
		}
	}
	if v := hubPatch(p, "build", map[string]any{"title": "CI main"}); v.code != 200 {
		t.Fatalf("patch: %d %s", v.code, v.raw)
	}
	hubTestHook = nil
	w := personHub(t, p)["widgets"].([]any)[0].(map[string]any)
	if w["title"] != "CI main" || w["link"].(map[string]any)["url"] != "https://ci.example/7" {
		t.Fatalf("a change was lost: %v", w)
	}
	// Removed and posted again between the read and the write: 409 replaced, the new one is left alone.
	fired = false
	hubTestHook = func(point string) {
		if point == "patch_meta" && !fired {
			fired = true
			do(p, botID, http.MethodDelete, "/v1/hub/widgets/build?user_id="+personID+"&channel_id="+channelID, "")
			hubPost(p, botID, map[string]any{"title": "Fresh"})
		}
	}
	clockless := hubPatch(p, "build", map[string]any{"size": "m"})
	hubTestHook = nil
	if clockless.code != 409 || clockless.str("error") != "replaced" {
		t.Fatalf("replaced meanwhile: %d %s", clockless.code, clockless.raw)
	}
	w = personHub(t, p)["widgets"].([]any)[0].(map[string]any)
	if w["title"] != "Fresh" || w["size"] != "s" {
		t.Fatalf("the re-posted widget was overwritten: %v", w)
	}
	// Removed meanwhile: 404, and no orphan body.
	fired = false
	hubTestHook = func(point string) {
		if point == "patch_meta" && !fired {
			fired = true
			do(p, botID, http.MethodDelete, "/v1/hub/widgets/build?user_id="+personID+"&channel_id="+channelID, "")
		}
	}
	v := hubPatch(p, "build", map[string]any{"title": "late"})
	hubTestHook = nil
	if v.code != 404 {
		t.Fatalf("removed meanwhile: %d %s", v.code, v.raw)
	}
	if b, _, _ := p.readHubBody(personID, botID, "build"); b != nil {
		t.Fatalf("orphan body: %+v", b)
	}
}

// S3: deleting a removed widget's body never deletes the body of the same slug posted again meanwhile.
func TestHubBodyDeleteSparesARepost(t *testing.T) {
	p, _, _ := hubPlugin(t)
	hubPost(p, botID, nil)
	t.Cleanup(func() { hubTestHook = nil })
	for _, remove := range []func(){
		func() {
			do(p, botID, http.MethodDelete, "/v1/hub/widgets/build?user_id="+personID+"&channel_id="+channelID, "")
		},
		func() { do(p, personID, http.MethodDelete, "/v1/hub/widgets/"+botID+"/build", "") },
	} {
		fired := false
		hubTestHook = func(point string) {
			if point == "body_delete" && !fired {
				fired = true
				if v := hubPost(p, botID, map[string]any{"html": "<b>new</b>", "after_removal": true}); v.code != 200 {
					t.Errorf("re-post: %d %s", v.code, v.raw)
				}
			}
		}
		remove()
		hubTestHook = nil
		if !fired {
			t.Fatal("the hook did not run")
		}
		r := do(p, personID, http.MethodGet, "/v1/hub/widgets/"+botID+"/build/html", "")
		if r.Code != 200 || r.Body.String() != "<b>new</b>" {
			t.Fatalf("the re-posted body went: %d %s", r.Code, r.Body.String())
		}
	}
	// Without a re-post the body goes.
	do(p, botID, http.MethodDelete, "/v1/hub/widgets/build?user_id="+personID+"&channel_id="+channelID, "")
	if b, _, _ := p.readHubBody(personID, botID, "build"); b != nil {
		t.Fatalf("body kept: %+v", b)
	}
}

// S4: a template widget's data is its fields; data alone (or with fields) is refused there, kept for raw html.
func TestHubTemplateWidgetsTakeFieldsNotData(t *testing.T) {
	p, _, clock := hubPlugin(t)
	if v := hubPost(p, botID, map[string]any{"data": map[string]any{"value": 1}}); v.code != 400 || !strings.Contains(v.str("detail"), "fields") {
		t.Fatalf("post with data: %d %s", v.code, v.raw)
	}
	hubPost(p, botID, nil)
	clock.advance(3 * time.Second)
	if v := hubPatch(p, "build", map[string]any{"data": map[string]any{"value": 2}}); v.code != 400 {
		t.Fatalf("patch with data: %d %s", v.code, v.raw)
	}
	// Turning it into raw html takes data.
	if v := hubPatch(p, "build", map[string]any{"template": "", "html": "<b>x</b>", "data": "raw"}); v.code != 200 || v.body["widget"].(map[string]any)["data"] != "raw" {
		t.Fatalf("to raw html: %d %s", v.code, v.raw)
	}
}

// S5: the bot's read needs the allowlist and a channel shared with the person; a bot with nothing there learns nothing.
func TestHubBotReadNeedsTheChannel(t *testing.T) {
	p, api, _ := hubPlugin(t)
	if r := do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID, ""); r.Code != 400 {
		t.Fatalf("no channel: %d", r.Code)
	}
	empty := decode(do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID+"&channel_id="+channelID, ""))
	if empty.code != 200 || len(empty.body["widgets"].([]any)) != 0 || empty.body["muted"] != false {
		t.Fatalf("empty: %d %s", empty.code, empty.raw)
	}
	do(p, personID, http.MethodPut, "/v1/hub/mute", `{"bot":"`+botID+`","muted":true}`)
	if v := decode(do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID+"&channel_id="+channelID, "")); v.body["muted"] != false {
		t.Fatalf("a bot with nothing there learnt it is muted: %s", v.raw)
	}
	api.members[botID] = false
	if r := do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID+"&channel_id="+channelID, ""); r.Code != 403 {
		t.Fatalf("not a member: %d", r.Code)
	}
	api.members[botID] = true
	api.config.WidgetBots = "@someoneelse"
	if r := decode(do(p, botID, http.MethodGet, "/v1/hub?user_id="+personID+"&channel_id="+channelID, "")); r.code != 403 || r.str("error") != "bot_not_allowed" {
		t.Fatalf("not allowed: %d %s", r.code, r.raw)
	}
}

// S7: a re-post that changes the data counts against the 2 s limit; the same data does not.
func TestHubRepostCountsAsADataUpdate(t *testing.T) {
	p, _, clock := hubPlugin(t)
	hubPost(p, botID, nil)
	if v := hubPost(p, botID, map[string]any{"title": "same data"}); v.code != 200 {
		t.Fatalf("same data: %d %s", v.code, v.raw)
	}
	v := hubPost(p, botID, map[string]any{"fields": map[string]any{"value": 43}})
	if v.code != 429 || v.str("error") != "rate_limited" {
		t.Fatalf("new data too soon: %d %s", v.code, v.raw)
	}
	clock.advance(2 * time.Second)
	if v := hubPost(p, botID, map[string]any{"fields": map[string]any{"value": 43}}); v.code != 200 {
		t.Fatalf("after 2 s: %d %s", v.code, v.raw)
	}
}

func TestHubExpiryIsAtMostAYear(t *testing.T) {
	p, _, _ := hubPlugin(t)
	if v := hubPost(p, botID, map[string]any{"expires_in": 366 * 24 * 3600}); v.code != 400 {
		t.Fatalf("expires_in: %d %s", v.code, v.raw)
	}
	if v := hubPost(p, botID, map[string]any{"expires_at": time.Now().Add(400 * 24 * time.Hour).UnixMilli()}); v.code != 400 {
		t.Fatalf("expires_at: %d %s", v.code, v.raw)
	}
	if v := hubPost(p, botID, map[string]any{"expires_in": 364 * 24 * 3600}); v.code != 200 {
		t.Fatalf("within a year: %d %s", v.code, v.raw)
	}
}

// A bot the server no longer lets place widgets (or a deleted one) loses its widgets on the person's next read.
func TestHubPersonReadPurgesDisallowedBots(t *testing.T) {
	p, api, _ := hubPlugin(t)
	hubPost(p, botID, nil)
	api.config.WidgetBots = "@someoneelse"
	if n := len(personHub(t, p)["widgets"].([]any)); n != 0 {
		t.Fatalf("listed: %d", n)
	}
	x, _, _ := p.readHub(personID)
	if x.get(botID, "build") != nil {
		t.Fatalf("index kept it")
	}
	if b, _, _ := p.readHubBody(personID, botID, "build"); b != nil {
		t.Fatalf("body kept")
	}
}

// The card's visual (plugin 0.16.4, feature hub_visual): {icon} or {chart} matching the template's numbers, stored
// normalized in the meta, listed to the person, changed by a PATCH (a meta event), cleared by null and by a replace
// that leaves it out.
func TestHubVisual(t *testing.T) {
	p, api, clock := hubPlugin(t)
	cfg := decode(do(p, botID, http.MethodGet, "/v2/config", ""))
	if f := fmt.Sprint(cfg.body["features"]); !strings.Contains(f, "hub_visual") {
		t.Fatalf("features %v", f)
	}
	visualOf := func() any {
		ws := personHub(t, p)["widgets"].([]any)
		return ws[0].(map[string]any)["visual"]
	}
	if v := hubPost(p, botID, map[string]any{"visual": map[string]any{"icon": " 📦 "}}); v.code != 200 {
		t.Fatalf("icon: %d %s", v.code, v.raw)
	}
	if got := fmt.Sprint(visualOf()); got != "map[icon:📦]" {
		t.Fatalf("stored icon %s", got)
	}
	for name, c := range map[string]struct {
		template string
		fields   map[string]any
		visual   any
		problem  string
	}{
		"text icon":        {"stat", nil, map[string]any{"icon": "OK"}, "not text"},
		"long icon":        {"stat", nil, map[string]any{"icon": "📦📦📦📦📦📦📦📦📦"}, "at most 8"},
		"empty icon":       {"stat", nil, map[string]any{"icon": " "}, "one emoji"},
		"unknown chart":    {"stat", nil, map[string]any{"chart": "pie"}, "spark, bars or ring"},
		"two kinds":        {"stat", nil, map[string]any{"icon": "📦", "chart": "ring"}, "visual is"},
		"image":            {"stat", nil, map[string]any{"image": "https://x/a.png"}, "visual is"},
		"not an object":    {"stat", nil, "📦", "visual is"},
		"spark on a list":  {"list", map[string]any{"title": "L", "rows": []any{map[string]any{"label": "a"}}}, map[string]any{"chart": "spark"}, "stat template"},
		"ring on raw html": {"", nil, map[string]any{"chart": "ring"}, "progress or stat"},
	} {
		in := map[string]any{"visual": c.visual}
		if c.template == "" {
			in["template"], in["fields"] = nil, nil
		} else {
			in["template"] = c.template
			if c.fields != nil {
				in["fields"] = c.fields
			}
		}
		if v := hubPost(p, botID, in); v.code != 400 || !strings.Contains(v.raw, c.problem) {
			t.Errorf("%s: %d %s", name, v.code, v.raw)
		}
	}
	if v := hubPost(p, botID, map[string]any{"slug": "keycap", "visual": map[string]any{"icon": "1️⃣"}}); v.code != 200 {
		t.Fatalf("keycap: %d %s", v.code, v.raw)
	}
	do(p, botID, http.MethodDelete, "/v1/hub/widgets/keycap?user_id="+personID+"&channel_id="+channelID, "")
	before := len(api.hubEvents())
	if v := hubPatch(p, "build", map[string]any{"visual": map[string]any{"chart": "ring"}}); v.code != 200 {
		t.Fatalf("patch chart: %d %s", v.code, v.raw)
	}
	if got := fmt.Sprint(visualOf()); got != "map[chart:ring]" {
		t.Fatalf("patched visual %s", got)
	}
	events := api.hubEvents()
	if len(events) != before+1 || events[len(events)-1]["meta"] != true {
		t.Fatalf("the visual change is a meta event: %v", events[before:])
	}
	if v := hubPatch(p, "build", map[string]any{"visual": nil}); v.code != 200 || visualOf() != nil {
		t.Fatalf("null clears: %d %s %v", v.code, v.raw, visualOf())
	}
	// A template the chart cannot be drawn from drops the chart; an icon stays.
	hubPatch(p, "build", map[string]any{"visual": map[string]any{"chart": "spark"}})
	clock.advance(3 * time.Second)
	if v := hubPatch(p, "build", map[string]any{"template": "progress", "fields": map[string]any{"title": "B", "percent": 5}}); v.code != 200 || visualOf() != nil {
		t.Fatalf("template change keeps an undrawable chart: %d %s %v", v.code, v.raw, visualOf())
	}
	hubPatch(p, "build", map[string]any{"visual": map[string]any{"icon": "ℹ️"}})
	clock.advance(3 * time.Second)
	if v := hubPatch(p, "build", map[string]any{"template": "stat", "fields": map[string]any{"title": "B", "value": 1}}); v.code != 200 || fmt.Sprint(visualOf()) != "map[icon:ℹ️]" {
		t.Fatalf("an icon survives a template change: %d %s %v", v.code, v.raw, visualOf())
	}
	clock.advance(3 * time.Second)
	if v := hubPost(p, botID, nil); v.code != 200 || visualOf() != nil {
		t.Fatalf("a replace without visual has none: %d %v", v.code, visualOf())
	}
}

// A card's link keeps how it opens (plugin 0.23.0): in_app is the default (not stored), external and app are kept,
// and an app's own scheme or tel: opens in its app.
func TestHubLinkOpen(t *testing.T) {
	p, _, _ := hubPlugin(t)
	cases := []struct {
		slug string
		link map[string]any
		want map[string]any
	}{
		{"web", map[string]any{"url": "https://ci.example/7"}, map[string]any{"url": "https://ci.example/7"}},
		{"inapp", map[string]any{"url": "https://ci.example/7", "open": "in_app"}, map[string]any{"url": "https://ci.example/7"}},
		{"ext", map[string]any{"url": "https://ci.example/7#relay-open=external", "open": "external"}, map[string]any{"url": "https://ci.example/7", "open": "external"}},
		{"wins", map[string]any{"url": "https://ci.example/7#top&relay-open=external", "open": "in_app"}, map[string]any{"url": "https://ci.example/7#top"}},
		{"oldmark", map[string]any{"url": "https://ci.example/7#relay-open=app"}, map[string]any{"url": "https://ci.example/7#relay-open=app"}},
		{"applink", map[string]any{"url": "https://maps.example/p", "open": "app"}, map[string]any{"url": "https://maps.example/p", "open": "app"}},
		{"scheme", map[string]any{"url": "spotify:track:42"}, map[string]any{"url": "spotify:track:42", "open": "app"}},
		{"tel", map[string]any{"url": "tel:+15550100", "open": "app"}, map[string]any{"url": "tel:+15550100", "open": "app"}},
	}
	// At most 6 cards per bot: each case replaces the one slug and is read from the post's answer.
	for _, c := range cases {
		v := hubPost(p, botID, map[string]any{"slug": "link", "link": c.link})
		if v.code != 200 {
			t.Fatalf("%s: %d %s", c.slug, v.code, v.raw)
		}
		got, _ := v.body["widget"].(map[string]any)["link"].(map[string]any)
		if !reflect.DeepEqual(got, c.want) {
			t.Errorf("%s: link %v, want %v", c.slug, got, c.want)
		}
	}
}
