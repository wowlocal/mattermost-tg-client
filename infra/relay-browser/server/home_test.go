package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

// Home Screen widgets (docs/relay-home-widgets.md, review decisions 2, 5, 10, 12, 16; plugin 0.18.0): their own
// space beside the Hub, the bot routes, the announce post, the fields merge, the person's remove, live checks and the
// scoreboard action, and the shared vectors.

func homeRequest(fields map[string]any) string {
	body := map[string]any{"user_id": personID, "channel_id": channelID}
	for k, v := range fields {
		body[k] = v
	}
	b, _ := json.Marshal(body)
	return string(b)
}

var parcelFields = map[string]any{"title": "Посылка DHL", "steps": []string{"Отправлена", "Сортировка", "В пути", "Доставлена"},
	"current": 2}

func homePost(p *Plugin, fields map[string]any) *responseView {
	base := map[string]any{"slug": "parcel", "title": "Посылка DHL", "template": "progress", "fields": parcelFields,
		"visual": map[string]any{"icon": "📦"}}
	for k, v := range fields {
		if v == nil {
			delete(base, k)
		} else {
			base[k] = v
		}
	}
	return decode(do(p, botID, http.MethodPost, "/v1/home/widgets", homeRequest(base)))
}

func homePatch(p *Plugin, slug string, fields map[string]any) *responseView {
	return decode(do(p, botID, http.MethodPatch, "/v1/home/widgets/"+slug, homeRequest(fields)))
}

func scoreboardPost(p *Plugin) *responseView {
	return homePost(p, map[string]any{"slug": "pickleball", "title": "Пиклбол", "template": "scoreboard", "visual": nil,
		"fields": map[string]any{"sides": []any{map[string]any{"name": "Мы", "score": 0}, map[string]any{"name": "Они", "score": 0}}}})
}

func homeAction(p *Plugin, actor, slug string, ops ...map[string]any) *responseView {
	b, _ := json.Marshal(map[string]any{"ops": ops})
	return decode(do(p, actor, http.MethodPost, "/v1/home/widgets/"+botID+"/"+slug+"/action", string(b)))
}

func op(id string, side, delta int) map[string]any {
	return map[string]any{"op_id": id, "side": side, "delta": delta}
}

func personHome(t *testing.T, p *Plugin) map[string]any {
	t.Helper()
	v := decode(do(p, personID, http.MethodGet, "/v1/home", ""))
	if v.code != 200 {
		t.Fatalf("person's home: %d %s", v.code, v.raw)
	}
	return v.body
}

func homeCard(t *testing.T, p *Plugin, slug string) map[string]any {
	t.Helper()
	for _, raw := range personHome(t, p)["widgets"].([]any) {
		if w := raw.(map[string]any); w["slug"] == slug {
			return w
		}
	}
	t.Fatalf("no home card %s", slug)
	return nil
}

func scores(t *testing.T, fields any) string {
	t.Helper()
	f, _ := fields.(map[string]any)
	sides, _ := f["sides"].([]any)
	if len(sides) != 2 {
		t.Fatalf("fields %v", fields)
	}
	return fmt.Sprintf("%v:%v", sides[0].(map[string]any)["score"], sides[1].(map[string]any)["score"])
}

// The shared vectors (infra/relay-browser/hub/home-vectors.json): accepted is the server's verdict.
func TestHomeVectors(t *testing.T) {
	raw, err := os.ReadFile("../hub/home-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var cases []struct {
		Name     string          `json:"name"`
		Template string          `json:"template"`
		Fields   json.RawMessage `json:"fields"`
		Accepted bool            `json:"accepted"`
		Line     *string         `json:"line"`
	}
	if err := json.Unmarshal(raw, &cases); err != nil {
		t.Fatal(err)
	}
	if len(cases) < 80 {
		t.Fatalf("%d cases", len(cases))
	}
	for _, c := range cases {
		_, problem := homeFields(c.Template, c.Fields)
		if (problem == "") != c.Accepted {
			t.Errorf("%s: accepted %v, problem %q", c.Name, c.Accepted, problem)
		}
		if c.Accepted != (c.Line != nil) {
			t.Errorf("%s: a line goes with an accepted case only", c.Name)
		}
	}
	// Through the route too: the chart template's refusal says why.
	p, _, _ := hubPlugin(t)
	for _, c := range cases {
		if c.Template == "chart" {
			v := homePost(p, map[string]any{"slug": "c", "template": c.Template, "fields": c.Fields, "visual": nil})
			if v.code != 400 || v.str("error") != "bad_widget" || !strings.Contains(v.str("detail"), "not available for Home Screen widgets yet") {
				t.Errorf("chart: %d %s", v.code, v.raw)
			}
		}
	}
}

func TestHomePostAnnounceListAndTheEvent(t *testing.T) {
	p, api, _ := hubPlugin(t)
	cfg := decode(do(p, botID, http.MethodGet, "/v2/config", ""))
	if f := fmt.Sprint(cfg.body["features"]); !strings.Contains(f, "home_widgets") {
		t.Fatalf("features %v", f)
	}
	v := homePost(p, nil)
	if v.code != 200 || v.body["created"] != true || v.str("post_id") == "" || v.body["not_modified"] != nil {
		t.Fatalf("post: %d %s", v.code, v.raw)
	}
	w := v.body["widget"].(map[string]any)
	if w["id"] != botID+".parcel" || w["template"] != "progress" || fmt.Sprint(w["visual"]) != "map[icon:📦]" ||
		fmt.Sprint(w["link"]) != "map[chat:true]" || w["html"] != nil || w["size"] != nil || w["expires_at"] != nil || w["data_rev"] != 1.0 {
		t.Fatalf("widget %v", w)
	}
	// The announce post: as the bot, in the channel, in Russian (Cyrillic title), with relay_home and the note mark.
	if len(api.posts) != 1 {
		t.Fatalf("posts %v", api.postMessages())
	}
	post := api.posts[0]
	home, _ := post.GetProp(homeAnnounceProp).(map[string]any)
	if post.UserId != botID || post.ChannelId != channelID || post.Id != v.str("post_id") ||
		post.Message != "📦 Посылка DHL — виджет для экрана «Домой»" || post.GetProp(noteProp) != true ||
		home["slug"] != "parcel" || home["bot"] != botID || home["title"] != "Посылка DHL" {
		t.Fatalf("announce post %q %v", post.Message, post.GetProps())
	}
	// The event: home_changed only, with what a client merges without a pull.
	if names := api.eventNames(); len(names) != 1 || names[0] != "home_changed>"+personID {
		t.Fatalf("events %v", names)
	}
	e := api.eventsNamed("home_changed")[0]
	ew, _ := e["widget"].(map[string]any)
	if e["kind"] != "post" || e["rev"] != int64(1) || e["slug"] != "parcel" || e["bot"] != botID || e["id"] != botID+".parcel" ||
		e["data_rev"] != 1 || e["created"] != true || e["fields"].(map[string]any)["current"] != 2.0 || ew["template"] != "progress" {
		t.Fatalf("event %v", e)
	}
	// The person's list; the Hub never sees it.
	home2 := personHome(t, p)
	list := home2["widgets"].([]any)
	if len(list) != 1 || home2["rev"] != 1.0 {
		t.Fatalf("home %v", home2)
	}
	c := list[0].(map[string]any)
	for _, key := range []string{"id", "bot", "bot_username", "bot_display_name", "channel_id", "slug", "title", "template",
		"fields", "visual", "link", "data_rev", "created_at", "updated_at"} {
		if _, ok := c[key]; !ok {
			t.Errorf("view lacks %s: %v", key, c)
		}
	}
	if c["bot_username"] != "u"+botID[:3] {
		t.Fatalf("view %v", c)
	}
	if hub := personHub(t, p); len(hub["widgets"].([]any)) != 0 || hub["rev"] != 0.0 {
		t.Fatalf("the Hub shows it: %v", hub)
	}
	if r := do(p, personID, http.MethodGet, "/v1/hub/widgets/"+botID+"/parcel/html", ""); r.Code != 404 {
		t.Fatalf("hub html: %d", r.Code)
	}
	// The bot's own list.
	bot := decode(do(p, botID, http.MethodGet, "/v1/home?user_id="+personID+"&channel_id="+channelID, ""))
	if bot.code != 200 || len(bot.body["widgets"].([]any)) != 1 || fmt.Sprint(bot.body["limits"]) != "map[per_bot:8 per_person:24 used_by_you:1]" {
		t.Fatalf("bot list: %d %s", bot.code, bot.raw)
	}
	// Someone who is not a bot cannot read it as a bot.
	if r := do(p, otherID, http.MethodGet, "/v1/home?user_id="+personID+"&channel_id="+channelID, ""); r.Code != 403 {
		t.Fatalf("not a bot: %d", r.Code)
	}
	// English title: English text; lang wins; announce false posts nothing.
	homePost(p, map[string]any{"slug": "weather", "title": "Weather", "template": "stat", "fields": map[string]any{"value": 3, "unit": "°C"}, "visual": nil})
	homePost(p, map[string]any{"slug": "todo", "title": "Todo", "template": "list", "lang": "ru", "fields": map[string]any{"rows": []any{}}, "visual": nil})
	homePost(p, map[string]any{"slug": "quiet", "title": "Quiet", "template": "stat", "fields": map[string]any{"value": 1}, "visual": nil, "announce": false})
	msgs := api.postMessages()
	if len(msgs) != 3 || msgs[1] != "Weather — a widget for your Home Screen" || msgs[2] != "Todo — виджет для экрана «Домой»" {
		t.Fatalf("posts %q", msgs)
	}
}

func TestHomeReplaceKeepsCreatedAtAndSkipsUnchanged(t *testing.T) {
	p, api, clock := hubPlugin(t)
	first := homePost(p, nil).body["widget"].(map[string]any)
	clock.advance(3 * time.Second)
	// The same card again: nothing moves, no post, no event.
	v := homePost(p, nil)
	if v.code != 200 || v.body["not_modified"] != true || v.body["created"] != false || v.body["post_id"] != nil ||
		len(api.posts) != 1 || len(api.eventsNamed("home_changed")) != 1 {
		t.Fatalf("unchanged: %d %s", v.code, v.raw)
	}
	if w := v.body["widget"].(map[string]any); w["updated_at"] != first["updated_at"] {
		t.Fatalf("updated_at moved: %v", w)
	}
	// A new title: replaced in place, created_at kept, an event but no second message with the button.
	v = homePost(p, map[string]any{"title": "DHL 1234"})
	w := v.body["widget"].(map[string]any)
	if v.body["created"] != false || w["created_at"] != first["created_at"] || w["updated_at"] == first["updated_at"] ||
		w["title"] != "DHL 1234" || w["data_rev"] != first["data_rev"] || v.body["post_id"] != nil || len(api.posts) != 1 ||
		len(api.eventsNamed("home_changed")) != 2 {
		t.Fatalf("replace: %s", v.raw)
	}
	// announce: true posts it again on a replace; announce: false never posts, not even for a new card.
	v = homePost(p, map[string]any{"title": "DHL 12345", "announce": true})
	if v.str("post_id") == "" || len(api.posts) != 2 {
		t.Fatalf("announce true: %s", v.raw)
	}
	if v := homePost(p, map[string]any{"slug": "quiet2", "announce": false}); v.body["created"] != true || v.body["post_id"] != nil || len(api.posts) != 2 {
		t.Fatalf("announce false: %s", v.raw)
	}
	// New fields: data_rev moves; a POST replaces fields (no merge).
	clock.advance(3 * time.Second)
	v = homePost(p, map[string]any{"title": "DHL 1234", "fields": map[string]any{"percent": 50}})
	if w := v.body["widget"].(map[string]any); w["data_rev"] == first["data_rev"] || fmt.Sprint(w["fields"]) != "map[percent:50]" {
		t.Fatalf("fields: %s", v.raw)
	}
	// Within 2 s of the last fields write: 429.
	v = homePost(p, map[string]any{"title": "DHL 1234", "fields": map[string]any{"percent": 60}})
	if v.code != 429 || v.str("error") != "rate_limited" {
		t.Fatalf("rate: %d %s", v.code, v.raw)
	}
}

func TestHomeRefusesBadInput(t *testing.T) {
	p, _, _ := hubPlugin(t)
	for name, c := range map[string]struct {
		in   map[string]any
		code string
		has  string
	}{
		"bad slug":      {map[string]any{"slug": "Parcel!"}, "bad_widget", "slug"},
		"no title":      {map[string]any{"title": nil}, "bad_widget", "title is required"},
		"html":          {map[string]any{"html": "<div></div>"}, "bad_widget", "no html"},
		"no template":   {map[string]any{"template": nil}, "bad_widget", "template is required"},
		"snapshot":      {map[string]any{"template": "snapshot"}, "bad_widget", "not available"},
		"unknown":       {map[string]any{"template": "gauge"}, "bad_widget", "template is stat, progress, list, note or scoreboard"},
		"no fields":     {map[string]any{"fields": nil}, "bad_widget", "fields is required"},
		"null fields":   {map[string]any{"fields": json.RawMessage("null")}, "bad_widget", "fields is required"},
		"bad fields":    {map[string]any{"fields": map[string]any{"current": 9, "steps": []string{"a"}}}, "bad_widget", "fields.current"},
		"chart on note": {map[string]any{"template": "note", "fields": map[string]any{"text": "x"}, "visual": map[string]any{"chart": "spark"}}, "bad_widget", "visual.chart"},
		"bad link":      {map[string]any{"link": map[string]any{"url": "ftp://x"}}, "bad_widget", "link.url"},
		"bad expiry":    {map[string]any{"expires_in": -1}, "bad_widget", "expires_in"},
		"live (v1)":     {map[string]any{"live": map[string]any{"app": "nope", "widget": "w"}}, "bad_widget", "live is not supported"},
	} {
		v := homePost(p, c.in)
		if v.code/100 != 4 || v.str("error") != c.code || !strings.Contains(v.raw, c.has) {
			t.Errorf("%s: %d %s", name, v.code, v.raw)
		}
	}
	// A bot not sharing the channel, a person not in it, the WidgetBots allowlist.
	p2, api2, _ := hubPlugin(t)
	api2.members[personID] = false
	if v := homePost(p2, nil); v.code != 403 {
		t.Fatalf("not a member: %d %s", v.code, v.raw)
	}
	p3, api3, _ := hubPlugin(t)
	api3.config.WidgetBots = "@someoneelse"
	if v := homePost(p3, nil); v.code != 403 || v.str("error") != "bot_not_allowed" {
		t.Fatalf("allowlist: %d %s", v.code, v.raw)
	}
	// Nothing was stored.
	if home := personHome(t, p); len(home["widgets"].([]any)) != 0 {
		t.Fatalf("stored: %v", home)
	}
	// No default expiry; expires_in sets one.
	v := homePost(p, map[string]any{"slug": "soon", "expires_in": 60})
	if w := v.body["widget"].(map[string]any); w["expires_at"] == nil {
		t.Fatalf("expires_in: %s", v.raw)
	}
}

// 8 per bot and 24 per person, counted in the home space only (the Hub's 6 per bot are apart).
func TestHomeLimitsApartFromTheHub(t *testing.T) {
	p, _, _ := hubPlugin(t)
	for i := range 6 {
		if v := hubPost(p, botID, map[string]any{"slug": fmt.Sprintf("hub%d", i)}); v.code != 200 {
			t.Fatalf("hub %d: %d %s", i, v.code, v.raw)
		}
	}
	for i := range 8 {
		if v := homePost(p, map[string]any{"slug": fmt.Sprintf("h%d", i)}); v.code != 200 {
			t.Fatalf("home %d: %d %s", i, v.code, v.raw)
		}
	}
	v := homePost(p, map[string]any{"slug": "h8"})
	if v.code != 409 || v.str("error") != "home_full" || len(v.body["slugs"].([]any)) != 8 || fmt.Sprint(v.body["limits"]) != "map[per_bot:8 per_person:24]" {
		t.Fatalf("per bot: %d %s", v.code, v.raw)
	}
	// A replace of one of them is not a new card.
	if v := homePost(p, map[string]any{"slug": "h3", "title": "Again"}); v.code != 200 {
		t.Fatalf("replace when full: %d %s", v.code, v.raw)
	}
	if hub := personHub(t, p); len(hub["widgets"].([]any)) != 6 {
		t.Fatalf("hub %v", hub)
	}

	// Per person: 20 cards of another bot, then this bot's fifth is refused.
	p2, _, _ := hubPlugin(t)
	x := &homeIndex{Widgets: map[string]map[string]*homeMeta{otherID: {}}}
	for i := range 20 {
		slug := fmt.Sprintf("o%d", i)
		x.Widgets[otherID][slug] = &homeMeta{ID: otherID + "." + slug, Bot: otherID, Slug: slug, Title: "O", Template: "stat"}
	}
	raw, _ := json.Marshal(x)
	if ok, err := p2.kvSet(homeKey(personID), nil, raw, 0); !ok || err != nil {
		t.Fatal(err)
	}
	for i := range 4 {
		if v := homePost(p2, map[string]any{"slug": fmt.Sprintf("m%d", i)}); v.code != 200 {
			t.Fatalf("mine %d: %d %s", i, v.code, v.raw)
		}
	}
	if v := homePost(p2, map[string]any{"slug": "m4"}); v.code != 409 || v.str("error") != "home_full" || !strings.Contains(v.str("detail"), "all bots") {
		t.Fatalf("per person: %d %s", v.code, v.raw)
	}
}

func TestHomePatchMergesFields(t *testing.T) {
	p, api, clock := hubPlugin(t)
	created := scoreboardPost(p).body["widget"].(map[string]any)
	if v := homeAction(p, personID, "pickleball", op("a1", 0, 1), op("a2", 0, 1), op("a3", 0, 1)); v.code != 200 {
		t.Fatalf("action: %d %s", v.code, v.raw)
	}
	clock.advance(3 * time.Second)
	// The caption is added; the scores the person made stay.
	v := homePatch(p, "pickleball", map[string]any{"fields": map[string]any{"caption": "Сет 2"}})
	w := v.body["widget"].(map[string]any)
	if v.code != 200 || scores(t, w["fields"]) != "3:0" || w["fields"].(map[string]any)["caption"] != "Сет 2" || w["created_at"] != created["created_at"] {
		t.Fatalf("merge: %d %s", v.code, v.raw)
	}
	last := api.eventsNamed("home_changed")[len(api.eventsNamed("home_changed"))-1]
	if last["kind"] != "update" || scores(t, last["fields"]) != "3:0" || last["meta"] != nil {
		t.Fatalf("event %v", last)
	}
	// Within 2 s: 429; a null drops the key.
	if v := homePatch(p, "pickleball", map[string]any{"fields": map[string]any{"caption": nil}}); v.code != 429 {
		t.Fatalf("rate: %d %s", v.code, v.raw)
	}
	clock.advance(3 * time.Second)
	v = homePatch(p, "pickleball", map[string]any{"fields": map[string]any{"caption": nil, "serving": 1}})
	f := v.body["widget"].(map[string]any)["fields"].(map[string]any)
	if v.code != 200 || f["caption"] != nil || f["serving"] != 1.0 || scores(t, f) != "3:0" {
		t.Fatalf("null drops: %d %s", v.code, v.raw)
	}
	// The merged fields are checked; the same fields again change nothing.
	clock.advance(3 * time.Second)
	if v := homePatch(p, "pickleball", map[string]any{"fields": map[string]any{"sides": []any{map[string]any{"name": "Мы", "score": 1}}}}); v.code != 400 || !strings.Contains(v.raw, "exactly two sides") {
		t.Fatalf("merged check: %d %s", v.code, v.raw)
	}
	before := len(api.eventsNamed("home_changed"))
	if v := homePatch(p, "pickleball", map[string]any{"fields": map[string]any{"serving": 1}}); v.code != 200 || v.body["not_modified"] != true || len(api.eventsNamed("home_changed")) != before {
		t.Fatalf("unchanged: %d %s", v.code, v.raw)
	}
	// Meta only: the title (meta: true in the event), no fields change.
	v = homePatch(p, "pickleball", map[string]any{"title": "Пиклбол, финал"})
	last = api.eventsNamed("home_changed")[len(api.eventsNamed("home_changed"))-1]
	if v.code != 200 || v.body["widget"].(map[string]any)["title"] != "Пиклбол, финал" || last["meta"] != true || last["fields"] != nil {
		t.Fatalf("meta: %d %s %v", v.code, v.raw, last)
	}
	// user_id and channel_id from the query; nothing to change; html; null fields; unknown slug.
	r := decode(do(p, botID, http.MethodPatch, "/v1/home/widgets/pickleball?user_id="+personID+"&channel_id="+channelID, `{"title": "Финал"}`))
	if r.code != 200 {
		t.Fatalf("query ids: %d %s", r.code, r.raw)
	}
	for name, in := range map[string]map[string]any{
		"nothing": {}, "html": {"html": "<b>"}, "null fields": {"fields": nil},
		"template without fields": {"template": "stat"},
	} {
		if v := homePatch(p, "pickleball", in); v.code != 400 {
			t.Errorf("%s: %d %s", name, v.code, v.raw)
		}
	}
	if v := homePatch(p, "nope", map[string]any{"title": "x"}); v.code != 404 || v.str("error") != "home_widget_not_found" {
		t.Fatalf("unknown: %d %s", v.code, v.raw)
	}
	// A template change takes the fields given as they are.
	clock.advance(3 * time.Second)
	v = homePatch(p, "pickleball", map[string]any{"template": "stat", "fields": map[string]any{"value": 11}})
	if v.code != 200 || fmt.Sprint(v.body["widget"].(map[string]any)["fields"]) != "map[value:11]" {
		t.Fatalf("template change: %d %s", v.code, v.raw)
	}
	// if_data_rev.
	clock.advance(3 * time.Second)
	if v := homePatch(p, "pickleball", map[string]any{"fields": map[string]any{"value": 12}, "if_data_rev": 1}); v.code != 409 || v.str("error") != "stale" {
		t.Fatalf("stale: %d %s", v.code, v.raw)
	}
	// No Hub event ever.
	if n := len(api.hubEvents()); n != 0 {
		t.Fatalf("hub events %d", n)
	}
}

func TestHomeIfRevAnswers304(t *testing.T) {
	p, _, clock := hubPlugin(t)
	if r := do(p, personID, http.MethodGet, "/v1/home?if_rev=0", ""); r.Code != 304 {
		t.Fatalf("empty: %d", r.Code)
	}
	homePost(p, nil)
	rev := personHome(t, p)["rev"].(float64)
	r := do(p, personID, http.MethodGet, fmt.Sprintf("/v1/home?if_rev=%d", int(rev)), "")
	if r.Code != 304 || r.Body.Len() != 0 || r.Header().Get("X-Relay-Home-Rev") != fmt.Sprint(int(rev)) {
		t.Fatalf("same rev: %d %s", r.Code, r.Body.String())
	}
	clock.advance(3 * time.Second)
	homePatch(p, "parcel", map[string]any{"fields": map[string]any{"current": 3}})
	v := decode(do(p, personID, http.MethodGet, fmt.Sprintf("/v1/home?if_rev=%d", int(rev)), ""))
	if v.code != 200 || v.body["rev"] != rev+1 || len(v.body["widgets"].([]any)) != 1 {
		t.Fatalf("newer: %d %s", v.code, v.raw)
	}
	// A garbled if_rev is a full answer.
	if r := do(p, personID, http.MethodGet, "/v1/home?if_rev=x", ""); r.Code != 200 {
		t.Fatalf("garbled: %d", r.Code)
	}
}

func TestHomePersonRemoveLeavesATombstone(t *testing.T) {
	p, api, clock := hubPlugin(t)
	homePost(p, nil)
	v := decode(do(p, personID, http.MethodDelete, "/v1/home/widgets/"+botID+"/parcel", ""))
	if v.code != 200 || v.body["removed_until"] == nil || v.body["rev"] != 2.0 {
		t.Fatalf("remove: %d %s", v.code, v.raw)
	}
	e := api.eventsNamed("home_changed")[1]
	if e["kind"] != "remove" || e["by"] != "person" || e["id"] != botID+".parcel" || e["rev"] != int64(2) {
		t.Fatalf("event %v", e)
	}
	if _, ok := api.kv[homeBodyKey(personID, botID, "parcel")]; ok {
		t.Fatalf("the body stayed")
	}
	if r := do(p, personID, http.MethodDelete, "/v1/home/widgets/"+botID+"/parcel", ""); r.Code != 404 {
		t.Fatalf("again: %d", r.Code)
	}
	bot := decode(do(p, botID, http.MethodGet, "/v1/home?user_id="+personID+"&channel_id="+channelID, ""))
	if fmt.Sprint(bot.body["removed"]) != "[parcel]" || bot.body["removed_until"].(map[string]any)["parcel"] == nil {
		t.Fatalf("bot list: %s", bot.raw)
	}
	if v := homePost(p, nil); v.code != 409 || v.str("error") != "removed_by_person" || v.body["removed_until"] == nil {
		t.Fatalf("re-post: %d %s", v.code, v.raw)
	}
	if v := homePatch(p, "parcel", map[string]any{"title": "x"}); v.code != 409 || v.str("error") != "removed_by_person" {
		t.Fatalf("patch: %d %s", v.code, v.raw)
	}
	// The Hub's tombstones are apart: the same slug in the Hub is fine.
	if v := hubPost(p, botID, map[string]any{"slug": "parcel"}); v.code != 200 {
		t.Fatalf("hub: %d %s", v.code, v.raw)
	}
	// The person asked again.
	if v := homePost(p, map[string]any{"after_removal": true}); v.code != 200 || v.body["created"] != true {
		t.Fatalf("after_removal: %d %s", v.code, v.raw)
	}
	// A tombstone ends after 7 days.
	do(p, personID, http.MethodDelete, "/v1/home/widgets/"+botID+"/parcel", "")
	clock.advance(hubTombstone + time.Minute)
	if v := homePost(p, nil); v.code != 200 {
		t.Fatalf("after 7 days: %d %s", v.code, v.raw)
	}
}

func TestHomeBotDeleteAndDroppedCards(t *testing.T) {
	p, api, clock := hubPlugin(t)
	homePost(p, nil)
	path := "/v1/home/widgets/parcel?user_id=" + personID + "&channel_id=" + channelID
	v := decode(do(p, botID, http.MethodDelete, path, ""))
	if v.code != 200 || v.body["removed"] != true {
		t.Fatalf("delete: %d %s", v.code, v.raw)
	}
	if e := api.eventsNamed("home_changed")[1]; e["kind"] != "remove" || e["by"] != "bot" {
		t.Fatalf("event %v", e)
	}
	if v := decode(do(p, botID, http.MethodDelete, path, "")); v.body["removed"] != false {
		t.Fatalf("again: %s", v.raw)
	}
	if v := decode(do(p, botID, http.MethodDelete, "/v1/home/widgets/parcel?user_id="+personID, "")); v.code != 400 {
		t.Fatalf("no channel: %d", v.code)
	}
	// No tombstone after the bot's own delete.
	if v := homePost(p, nil); v.code != 200 {
		t.Fatalf("re-post: %d %s", v.code, v.raw)
	}
	// Expired cards go from the list.
	homePost(p, map[string]any{"slug": "soon", "expires_in": 60})
	clock.advance(2 * time.Minute)
	if list := personHome(t, p)["widgets"].([]any); len(list) != 1 {
		t.Fatalf("expired listed: %v", list)
	}
	// A bot the server no longer allows: its cards go, and the rev moves (if_rev pollers see it).
	rev := personHome(t, p)["rev"].(float64)
	api.config.WidgetBots = "@someoneelse"
	home := personHome(t, p)
	if len(home["widgets"].([]any)) != 0 || home["rev"] != rev+1 {
		t.Fatalf("dropped: %v", home)
	}
	if _, ok := api.kv[homeBodyKey(personID, botID, "parcel")]; ok {
		t.Fatalf("the body stayed")
	}
}

// The Hub's mute does not silence home cards; Hub writes never emit home_changed and home writes never hub_changed.
func TestHomeIsApartFromTheHubMute(t *testing.T) {
	p, api, _ := hubPlugin(t)
	if r := do(p, personID, http.MethodPut, "/v1/hub/mute", `{"bot":"`+botID+`","muted":true}`); r.Code != 200 {
		t.Fatalf("mute: %d", r.Code)
	}
	before := len(api.hubEvents())
	v := homePost(p, nil)
	if v.code != 200 || v.body["muted"] != nil || v.str("post_id") == "" || len(api.eventsNamed("home_changed")) != 1 || len(api.hubEvents()) != before {
		t.Fatalf("muted bot: %d %s", v.code, v.raw)
	}
	if list := personHome(t, p)["widgets"].([]any); len(list) != 1 || list[0].(map[string]any)["muted"] != nil {
		t.Fatalf("list %v", list)
	}
	do(p, personID, http.MethodPut, "/v1/hub/mute", `{"bot":"`+botID+`","muted":false}`)
	hubPost(p, botID, nil)
	if len(api.eventsNamed("home_changed")) != 1 {
		t.Fatalf("a Hub write emitted home_changed")
	}
}

func TestHomeLiveWrite(t *testing.T) {
	homeLiveSupported = true
	t.Cleanup(func() { homeLiveSupported = false })
	p, api, clock := livePlugin(t)
	v := homePost(p, map[string]any{"slug": "pulse", "title": "Pulse", "template": "stat", "visual": nil,
		"fields": map[string]any{"title": "Pulse", "value": 1}, "live": liveSource(nil)})
	if v.code != 200 || fmt.Sprint(v.body["widget"].(map[string]any)["live"]) != "map[app:pulse every:900 widget:status]" {
		t.Fatalf("post: %d %s", v.code, v.raw)
	}
	write := func(body map[string]any) *responseView {
		b, _ := json.Marshal(body)
		return decode(do(p, personID, http.MethodPut, "/v1/home/widgets/"+botID+"/pulse/live", string(b)))
	}
	rev := personHome(t, p)["rev"].(float64)
	w := write(map[string]any{"fields": map[string]any{"value": 5, "unit": "%"}, "age_ms": 1000})
	if w.code != 200 || w.body["changed"] != true || w.body["checked_at"] != float64(clock.t.UnixMilli()-1000) {
		t.Fatalf("write: %d %s", w.code, w.raw)
	}
	card := homeCard(t, p, "pulse")
	if card["checked_at"] == nil || fmt.Sprint(card["fields"]) != "map[title:Pulse unit:% value:5]" {
		t.Fatalf("card %v", card)
	}
	e := api.eventsNamed("home_changed")[1]
	if e["kind"] != "update" || e["by"] != "device" || e["checked_at"] == nil || e["fields"] == nil || e["rev"] != int64(rev)+1 {
		t.Fatalf("event %v", e)
	}
	// 20 s per card; an older stamp changes nothing.
	if w := write(map[string]any{"fields": map[string]any{"value": 6}}); w.code != 429 {
		t.Fatalf("rate: %d %s", w.code, w.raw)
	}
	clock.advance(30 * time.Second)
	if w := write(map[string]any{"fields": map[string]any{"value": 6}, "age_ms": 60_000}); w.code != 200 || w.body["stale"] != true {
		t.Fatalf("stale: %d %s", w.code, w.raw)
	}
	// Checked against the template with the home limits.
	if w := write(map[string]any{"fields": map[string]any{"value": true}}); w.code != 400 || w.str("error") != "bad_fields" {
		t.Fatalf("bad fields: %d %s", w.code, w.raw)
	}
	// A card without live; the bot itself; unknown card.
	homePost(p, nil)
	if r := decode(do(p, personID, http.MethodPut, "/v1/home/widgets/"+botID+"/parcel/live", `{"fields":{"percent":1}}`)); r.code != 409 || r.str("error") != "not_live" {
		t.Fatalf("not live: %d %s", r.code, r.raw)
	}
	if r := do(p, botID, http.MethodPut, "/v1/home/widgets/"+botID+"/pulse/live", `{"fields":{"value":1}}`); r.Code != 404 {
		t.Fatalf("the bot: %d", r.Code)
	}
	if n := len(api.hubEvents()); n != 0 {
		t.Fatalf("hub events %d", n)
	}
}

func TestHomeScoreboardAction(t *testing.T) {
	p, api, clock := hubPlugin(t)
	created := scoreboardPost(p).body["widget"].(map[string]any)
	clock.advance(time.Second)
	v := homeAction(p, personID, "pickleball", op("o1", 0, 1), op("o2", 0, 1), op("o3", 1, 1))
	if v.code != 200 || scores(t, v.body["fields"]) != "2:1" || fmt.Sprint(v.body["applied"]) != "[o1 o2 o3]" ||
		fmt.Sprint(v.body["duplicate"]) != "[]" || v.body["data_rev"] == created["data_rev"] || v.body["updated_at"] == created["updated_at"] {
		t.Fatalf("action: %d %s", v.code, v.raw)
	}
	e := api.eventsNamed("home_changed")[1]
	if e["kind"] != "update" || e["by"] != "person" || scores(t, e["fields"]) != "2:1" || e["rev"] != int64(2) {
		t.Fatalf("event %v", e)
	}
	// The same ops again (a retry): nothing moves; a repeat within one request is a duplicate.
	v = homeAction(p, personID, "pickleball", op("o1", 0, 1), op("o3", 1, 1))
	if v.code != 200 || scores(t, v.body["fields"]) != "2:1" || fmt.Sprint(v.body["applied"]) != "[]" || fmt.Sprint(v.body["duplicate"]) != "[o1 o3]" ||
		len(api.eventsNamed("home_changed")) != 2 {
		t.Fatalf("retry: %d %s", v.code, v.raw)
	}
	v = homeAction(p, personID, "pickleball", op("o4", 1, 1), op("o4", 1, 1))
	if scores(t, v.body["fields"]) != "2:2" || fmt.Sprint(v.body["duplicate"]) != "[o4]" {
		t.Fatalf("repeat in one request: %s", v.raw)
	}
	// Clamped to 0…9999.
	v = homeAction(p, personID, "pickleball", op("o5", 0, -5), op("o6", 1, 9999))
	if scores(t, v.body["fields"]) != "0:9999" {
		t.Fatalf("clamp: %s", v.raw)
	}
	if scores(t, homeCard(t, p, "pickleball")["fields"]) != "0:9999" {
		t.Fatalf("stored")
	}
	// The bot sees the scores.
	bot := decode(do(p, botID, http.MethodGet, "/v1/home?user_id="+personID+"&channel_id="+channelID, ""))
	if !strings.Contains(bot.raw, `"score":9999`) {
		t.Fatalf("bot list %s", bot.raw)
	}
	// Bad requests; the bot itself; not a scoreboard.
	for name, body := range map[string]string{
		"no ops": `{"ops":[]}`, "side 2": `{"ops":[{"op_id":"x","side":2,"delta":1}]}`, "no op id": `{"ops":[{"side":0,"delta":1}]}`,
		"fraction": `{"ops":[{"op_id":"x","side":0,"delta":1.5}]}`, "bad id": `{"ops":[{"op_id":"a b","side":0,"delta":1}]}`,
		"no delta": `{"ops":[{"op_id":"x","side":0}]}`, "not json": `{`,
	} {
		if r := do(p, personID, http.MethodPost, "/v1/home/widgets/"+botID+"/pickleball/action", body); r.Code != 400 {
			t.Errorf("%s: %d", name, r.Code)
		}
	}
	if r := homeAction(p, botID, "pickleball", op("b1", 0, 1)); r.code != 404 {
		t.Fatalf("the bot: %d", r.code)
	}
	homePost(p, nil)
	if r := decode(do(p, personID, http.MethodPost, "/v1/home/widgets/"+botID+"/parcel/action", `{"ops":[{"op_id":"x","side":0,"delta":1}]}`)); r.code != 409 || r.str("error") != "not_scoreboard" {
		t.Fatalf("not a scoreboard: %d %s", r.code, r.raw)
	}
	if r := homeAction(p, personID, "nope", op("n", 0, 1)); r.code != 404 {
		t.Fatalf("unknown: %d", r.code)
	}
}

func TestHomeScoreboardActionCapAndKeptIDs(t *testing.T) {
	p, _, clock := hubPlugin(t)
	scoreboardPost(p)
	batch := func(prefix string, n int) []map[string]any {
		var ops []map[string]any
		for i := range n {
			ops = append(ops, op(fmt.Sprintf("%s%d", prefix, i), 0, 1))
		}
		return ops
	}
	if v := homeAction(p, personID, "pickleball", batch("a", 50)...); v.code != 200 || scores(t, v.body["fields"]) != "50:0" {
		t.Fatalf("50: %d %s", v.code, v.raw)
	}
	if v := homeAction(p, personID, "pickleball", batch("b", 51)...); v.code != 400 {
		t.Fatalf("51 in one request: %d", v.code)
	}
	clock.advance(4 * time.Second)
	v := homeAction(p, personID, "pickleball", op("c0", 0, 1))
	if v.code != 429 || v.str("error") != "rate_limited" || v.body["retry_after"].(float64) <= 0 || v.body["retry_after"].(float64) > 6 {
		t.Fatalf("cap: %d %s", v.code, v.raw)
	}
	// Duplicates are not counted against the cap.
	if v := homeAction(p, personID, "pickleball", op("a0", 0, 1)); v.code != 200 || fmt.Sprint(v.body["duplicate"]) != "[a0]" {
		t.Fatalf("duplicate under the cap: %d %s", v.code, v.raw)
	}
	clock.advance(7 * time.Second)
	if v := homeAction(p, personID, "pickleball", batch("d", 20)...); v.code != 200 || scores(t, v.body["fields"]) != "70:0" {
		t.Fatalf("after the window: %d %s", v.code, v.raw)
	}
	// The card keeps the last 64 ids: a0…a5 have been forgotten (70 applied), a6 is still known.
	if v := homeAction(p, personID, "pickleball", op("a6", 0, 1)); fmt.Sprint(v.body["duplicate"]) != "[a6]" {
		t.Fatalf("kept: %s", v.raw)
	}
	if v := homeAction(p, personID, "pickleball", op("a5", 0, 1)); fmt.Sprint(v.body["applied"]) != "[a5]" || scores(t, v.body["fields"]) != "71:0" {
		t.Fatalf("forgotten: %s", v.raw)
	}
}

// A post's announce is skipped by the Live Activity's post hook (the plugin's note mark).
func TestHomeAnnounceIsANote(t *testing.T) {
	p, api, _ := hubPlugin(t)
	homePost(p, nil)
	if len(api.posts) != 1 || api.posts[0].GetProp(noteProp) == nil || api.posts[0].Type != "" {
		t.Fatalf("post %v", api.posts)
	}
}

// Expired cards are purged on a read or a post: the rev moves and each gets home_changed kind remove (by expiry), so a
// device polling with if_rev never keeps showing one.
func TestHomeExpiryMovesTheRev(t *testing.T) {
	p, api, clock := hubPlugin(t)
	homePost(p, map[string]any{"slug": "soon", "expires_in": 60})
	homePost(p, map[string]any{"slug": "later", "expires_in": 3600})
	rev := personHome(t, p)["rev"].(float64)
	if r := do(p, personID, http.MethodGet, fmt.Sprintf("/v1/home?if_rev=%d", int(rev)), ""); r.Code != 304 {
		t.Fatalf("before: %d", r.Code)
	}
	clock.advance(2 * time.Minute)
	v := decode(do(p, personID, http.MethodGet, fmt.Sprintf("/v1/home?if_rev=%d", int(rev)), ""))
	if v.code != 200 || v.body["rev"] != rev+1 || len(v.body["widgets"].([]any)) != 1 {
		t.Fatalf("after expiry: %d %s", v.code, v.raw)
	}
	events := api.eventsNamed("home_changed")
	last := events[len(events)-1]
	if last["kind"] != "remove" || last["by"] != "expiry" || last["slug"] != "soon" || last["rev"] != int64(rev)+1 {
		t.Fatalf("event %v", last)
	}
	if _, ok := api.kv[homeBodyKey(personID, botID, "soon")]; ok {
		t.Fatalf("the body stayed")
	}
	// Once only: the next read finds nothing to purge.
	if r := do(p, personID, http.MethodGet, fmt.Sprintf("/v1/home?if_rev=%d", int(rev)+1), ""); r.Code != 304 {
		t.Fatalf("again: %d", r.Code)
	}
	// A bot's post purges too: the expired card's remove comes before the post's event.
	clock.advance(2 * time.Hour)
	before := len(api.eventsNamed("home_changed"))
	homePost(p, map[string]any{"slug": "next"})
	events = api.eventsNamed("home_changed")[before:]
	if len(events) != 2 || events[0]["kind"] != "remove" || events[0]["slug"] != "later" || events[0]["by"] != "expiry" ||
		events[1]["kind"] != "post" || events[1]["rev"].(int64) != events[0]["rev"].(int64)+1 {
		t.Fatalf("post purge events %v", events)
	}
}

// The announcement goes into the bot's conversation thread when the bot names it (vitalik review 2026-12-21: «нажми
// под сообщением выше» pointed at a new top-level post outside the topic).
func TestHomeAnnounceInTheThread(t *testing.T) {
	p, api, _ := hubPlugin(t)
	root := strings.Repeat("r", 26)
	v := homePost(p, map[string]any{"root_id": root})
	if v.code != 200 || v.str("post_id") == "" {
		t.Fatalf("post: %d %s", v.code, v.raw)
	}
	if len(api.posts) != 1 || api.posts[0].RootId != root {
		t.Fatalf("announce %v", api.posts)
	}
	// Without one: the chat itself, as before.
	v = homePost(p, map[string]any{"slug": "other", "title": "Other"})
	if len(api.posts) != 2 || api.posts[1].RootId != "" {
		t.Fatalf("flat announce %v", api.posts)
	}
}
