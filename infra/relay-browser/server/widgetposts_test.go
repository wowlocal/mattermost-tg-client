package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

// Telegram-format widgets in chat (widgetposts.go): posting, live state, requests to the bot, the app widgets'
// requests, the manifest keys, and the kill switch.

var nonMemberID = strings.Repeat("n", 26)

const tgWidgetHTML = `<!doctype html><div id=q></div><script>TelegramWidget.ready()</script>`

// testClock moves the plugin's clock ahead of the real one (deadlines, claim windows, rate windows).
type testClock struct{ off atomic.Int64 }

func (c *testClock) install(p *Plugin) {
	p.now = func() time.Time { return time.Now().Add(time.Duration(c.off.Load())) }
}
func (c *testClock) advance(d time.Duration) { c.off.Add(int64(d)) }

func widgetBody(extra map[string]any) string {
	body := map[string]any{"channel_id": channelID, "message": "Lunch poll", "html": tgWidgetHTML,
		"public_data": `{"votes":0}`, "allow_queries": true,
		"queries": map[string]any{"mode": "ask", "instructions": "Count the votes.", "accept": "^vote:[0-5]$"}}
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

func postWidget(p *Plugin, actor string, extra map[string]any) *responseView {
	return decode(do(p, actor, http.MethodPost, "/v2/widgets", widgetBody(extra)))
}

func mustPostWidget(t *testing.T, p *Plugin, extra map[string]any) string {
	t.Helper()
	v := postWidget(p, botID, extra)
	if v.code != http.StatusCreated || v.str("post_id") == "" {
		t.Fatalf("post widget: %d %s", v.code, v.raw)
	}
	return v.str("post_id")
}

func widgetData(p *Plugin, actor, post string, body map[string]any) *responseView {
	b, _ := json.Marshal(body)
	return decode(do(p, actor, http.MethodPost, "/v2/widgets/"+post+"/data", string(b)))
}

func query(p *Plugin, actor, id, post, data, wait string) *responseView {
	b, _ := json.Marshal(map[string]any{"id": id, "post_id": post, "data": data})
	return decode(do(p, actor, http.MethodPost, "/v2/widget-queries?wait="+wait, string(b)))
}

func storedPost(t *testing.T, api *fakeAPI, id string) *model.Post {
	t.Helper()
	post, appErr := api.GetPost(id)
	if appErr != nil {
		t.Fatalf("post %s: %v", id, appErr)
	}
	return post
}

func storedProp(t *testing.T, api *fakeAPI, id string) map[string]any {
	t.Helper()
	prop := widgetProp(storedPost(t, api, id))
	if prop == nil {
		t.Fatalf("post %s has no relay_widget", id)
	}
	return prop
}

func widgetPlugin(t *testing.T) (*Plugin, *fakeAPI) {
	t.Helper()
	api := onlineAPI()
	p := newV2(api)
	p.callClaim = 2 * time.Second
	return p, api
}

func (a *fakeAPI) infoLines() string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return strings.Join(a.infos, "\n")
}

// incompressible: n bytes of hex from a SHA-256 chain (zlib cannot shrink it below about half).
func incompressible(n int) string {
	var sb strings.Builder
	sum := sha256.Sum256([]byte("seed"))
	for sb.Len() < n {
		sb.WriteString(hex.EncodeToString(sum[:]))
		sum = sha256.Sum256(sum[:])
	}
	return sb.String()[:n]
}

// MARK: posting

func TestWidgetPost(t *testing.T) {
	p, api := widgetPlugin(t)
	v := postWidget(p, botID, map[string]any{"width": 320, "chat_data": "", "root_id": nil})
	if v.code != http.StatusCreated {
		t.Fatalf("post: %d %s", v.code, v.raw)
	}
	id := v.str("post_id")
	if warnings, _ := v.body["warnings"].([]any); warnings == nil || len(warnings) != 0 {
		t.Fatalf("warnings %s", v.raw)
	}
	if z, _ := v.body["zlib_bytes"].(float64); z <= 0 || z >= float64(len(tgWidgetHTML)+20) {
		t.Fatalf("zlib_bytes %s", v.raw)
	}
	post := storedPost(t, api, id)
	if post.UserId != botID || post.ChannelId != channelID || post.Message != "Lunch poll" || int64(v.body["update_at"].(float64)) != post.UpdateAt {
		t.Fatalf("post %+v / %s", post, v.raw)
	}
	prop := storedProp(t, api, id)
	if prop["v"] != float64(1) || prop["html"] != tgWidgetHTML || prop["width"] != float64(320) || prop["height"] != float64(0) ||
		prop["public_data"] != `{"votes":0}` || prop["allow_queries"] != true {
		t.Fatalf("prop %v", prop)
	}
	if _, ok := prop["chat_data"]; ok {
		t.Fatalf("an empty chat_data must be absent: %v", prop)
	}
	h := p.readWidgetHandler(id)
	if h == nil || h.Mode != "ask" || h.Instructions != "Count the votes." || string(h.Accept) != `"^vote:[0-5]$"` || h.Bot != botID || h.Channel != channelID {
		t.Fatalf("handler %+v", h)
	}
	raw, _ := api.KVGet("wqh:" + id)
	if !strings.Contains(string(raw), `"bot":"`+botID+`"`) {
		t.Fatalf("wqh record %s", raw)
	}
	// A widget without queries stores no handler.
	plain := mustPostWidget(t, p, map[string]any{"allow_queries": false, "queries": nil})
	if p.readWidgetHandler(plain) != nil {
		t.Fatal("a widget without queries got a handler")
	}
}

func TestWidgetPostRefusals(t *testing.T) {
	p, _ := widgetPlugin(t)
	if v := postWidget(p, personID, nil); v.code != http.StatusForbidden || v.str("error") != "not_bot" {
		t.Fatalf("person: %d %s", v.code, v.raw)
	}
	// The bot not in the channel.
	api := &fakeAPI{members: map[string]bool{personID: true}, status: model.StatusOnline}
	if v := postWidget(newV2(api), botID, nil); v.code != http.StatusForbidden || v.str("error") != "not_member" {
		t.Fatalf("non-member: %d %s", v.code, v.raw)
	}
	big := strings.Repeat("x", maxWidgetHTML+1)
	cases := []struct {
		name   string
		extra  map[string]any
		detail string
	}{
		{"empty caption", map[string]any{"message": "  \n "}, "message (the caption"},
		{"no caption", map[string]any{"message": nil}, "message (the caption"},
		{"no html", map[string]any{"html": ""}, "html is required"},
		{"32 KB + 1", map[string]any{"html": big}, "html is 32769 bytes; at most 32768"},
		{"NUL", map[string]any{"html": "<p>a\x00b"}, "html contains a NUL"},
		{"1025-byte public_data", map[string]any{"public_data": strings.Repeat("a", 1025)}, "public_data is 1025 bytes"},
		{"1025-byte chat_data", map[string]any{"chat_data": strings.Repeat("a", 1025)}, "chat_data is 1025 bytes"},
		{"NUL state", map[string]any{"chat_data": "a\x00"}, "chat_data contains a NUL"},
		{"negative width", map[string]any{"width": -1}, "width must be a whole number"},
		{"fractional height", map[string]any{"height": 1.5}, "height must be a whole number"},
		{"huge height", map[string]any{"height": 10001}, "height must be a whole number"},
		{"queries missing", map[string]any{"queries": nil}, "queries ({mode"},
		{"bad mode", map[string]any{"queries": map[string]any{"mode": "tally"}}, `queries.mode must be "ask" or "chat"`},
		{"ask without instructions", map[string]any{"queries": map[string]any{"mode": "ask", "accept": "^a$"}}, "queries.instructions is required"},
		{"long instructions", map[string]any{"queries": map[string]any{"mode": "chat", "instructions": strings.Repeat("i", 4097)}}, "queries.instructions is 4097 bytes"},
		{"bad regex", map[string]any{"queries": map[string]any{"mode": "chat", "accept": "^(vote$"}}, "queries.accept does not compile"},
		{"unanchored regex", map[string]any{"queries": map[string]any{"mode": "chat", "accept": "vote:[0-5]"}}, "queries.accept must be an anchored regex"},
		{"escaped dollar", map[string]any{"queries": map[string]any{"mode": "chat", "accept": `^vote\$`}}, "queries.accept must be an anchored regex"},
		{"long regex", map[string]any{"queries": map[string]any{"mode": "chat", "accept": "^" + strings.Repeat("a", 256) + "$"}}, "at most 256 characters"},
		{"empty list", map[string]any{"queries": map[string]any{"mode": "chat", "accept": []string{}}}, "queries.accept lists 1 to 64"},
		{"65 values", map[string]any{"queries": map[string]any{"mode": "chat", "accept": make([]string, 65)}}, "queries.accept lists 1 to 64"},
		{"65-byte value", map[string]any{"queries": map[string]any{"mode": "chat", "accept": []string{strings.Repeat("v", 65)}}}, "queries.accept[0] must be 1 to 64 bytes"},
		{"accept a number", map[string]any{"queries": map[string]any{"mode": "chat", "accept": 5}}, "queries.accept must be a list"},
	}
	for _, c := range cases {
		v := postWidget(p, botID, c.extra)
		if v.code != http.StatusBadRequest || v.str("error") != "bad_widget" || !strings.Contains(v.str("detail"), c.detail) {
			t.Errorf("%s: %d %s (want %q)", c.name, v.code, v.raw, c.detail)
		}
	}
}

func TestWidgetPostZlibWarning(t *testing.T) {
	p, _ := widgetPlugin(t)
	html := "<!doctype html><p>" + incompressible(12000)
	v := postWidget(p, botID, map[string]any{"html": html})
	z, _ := v.body["zlib_bytes"].(float64)
	raw, _ := json.Marshal(v.body["warnings"])
	if v.code != http.StatusCreated || z <= telegramZlibLimit ||
		!strings.Contains(string(raw), fmt.Sprintf("Telegram would refuse this widget (%d bytes compressed, limit 4096)", int(z))) {
		t.Fatalf("big widget: %d %s", v.code, v.raw)
	}
	if z != float64(zlibSize([]byte(html))) {
		t.Fatalf("zlib_bytes %v", z)
	}
}

// MARK: live state

func TestWidgetData(t *testing.T) {
	p, api := widgetPlugin(t)
	id := mustPostWidget(t, p, map[string]any{"chat_data": `{"round":1}`})
	before := storedPost(t, api, id)

	if v := widgetData(p, personID, id, map[string]any{"public_data": "x"}); v.code != http.StatusForbidden || v.str("error") != "not_author" {
		t.Fatalf("person: %d %s", v.code, v.raw)
	}
	if v := widgetData(p, otherID, id, map[string]any{"public_data": "x"}); v.code != http.StatusForbidden || v.str("error") != "not_author" {
		t.Fatalf("other: %d %s", v.code, v.raw)
	}
	if v := widgetData(p, botID, model.NewId(), map[string]any{"public_data": "x"}); v.code != http.StatusNotFound || v.str("error") != "not_widget" {
		t.Fatalf("unknown post: %d %s", v.code, v.raw)
	}
	plain, _ := api.CreatePost(&model.Post{UserId: botID, ChannelId: channelID, Message: "hello"})
	if v := widgetData(p, botID, plain.Id, map[string]any{"public_data": "x"}); v.code != http.StatusNotFound || v.str("error") != "not_widget" {
		t.Fatalf("plain post: %d %s", v.code, v.raw)
	}
	if v := widgetData(p, botID, id, map[string]any{"public_data": strings.Repeat("a", 1025)}); v.code != http.StatusBadRequest || v.str("error") != "data_too_large" {
		t.Fatalf("1025 bytes: %d %s", v.code, v.raw)
	}

	// A change: only public_data moves, chat_data (absent in the request) stays.
	v := widgetData(p, botID, id, map[string]any{"public_data": `{"votes":1}`, "if_update_at": before.UpdateAt})
	if v.code != http.StatusOK {
		t.Fatalf("update: %d %s", v.code, v.raw)
	}
	after := storedPost(t, api, id)
	if int64(v.body["update_at"].(float64)) != after.UpdateAt || after.UpdateAt <= before.UpdateAt {
		t.Fatalf("update_at %s vs %d → %d", v.raw, before.UpdateAt, after.UpdateAt)
	}
	prop := storedProp(t, api, id)
	if prop["public_data"] != `{"votes":1}` || prop["chat_data"] != `{"round":1}` || prop["html"] != tgWidgetHTML {
		t.Fatalf("prop %v", prop)
	}
	// The message is never part of the update, so Mattermost keeps edit_at 0 (no "edited" mark).
	api.mu.Lock()
	sent := api.updates[len(api.updates)-1]
	api.mu.Unlock()
	if sent.Message != before.Message || after.Message != "Lunch poll" || after.EditAt != 0 {
		t.Fatalf("message or edit_at changed: sent %q, stored %q, edit_at %d", sent.Message, after.Message, after.EditAt)
	}

	// The same value again: not_modified; nothing at all: not_modified.
	if v := widgetData(p, botID, id, map[string]any{"public_data": `{"votes":1}`}); v.code != http.StatusConflict || v.str("error") != "not_modified" {
		t.Fatalf("same value: %d %s", v.code, v.raw)
	}
	if v := widgetData(p, botID, id, map[string]any{}); v.code != http.StatusConflict || v.str("error") != "not_modified" {
		t.Fatalf("empty: %d %s", v.code, v.raw)
	}
	// A precondition that is no longer true: stale, with the current update_at.
	v = widgetData(p, botID, id, map[string]any{"public_data": `{"votes":2}`, "if_update_at": before.UpdateAt})
	if v.code != http.StatusConflict || v.str("error") != "stale" || int64(v.body["update_at"].(float64)) != after.UpdateAt {
		t.Fatalf("stale: %d %s", v.code, v.raw)
	}
	// "" clears: the key is removed from the props.
	if v := widgetData(p, botID, id, map[string]any{"chat_data": ""}); v.code != http.StatusOK {
		t.Fatalf("clear: %d %s", v.code, v.raw)
	}
	if prop := storedProp(t, api, id); prop["chat_data"] != nil || prop["public_data"] != `{"votes":1}` {
		t.Fatalf("cleared prop %v", prop)
	}
	if v := widgetData(p, botID, id, map[string]any{"chat_data": ""}); v.code != http.StatusConflict || v.str("error") != "not_modified" {
		t.Fatalf("clear again: %d %s", v.code, v.raw)
	}
	if storedPost(t, api, id).EditAt != 0 {
		t.Fatal("edit_at moved")
	}
}

// MARK: queries

func TestViewerID(t *testing.T) {
	for in, want := range map[string]int64{
		"nuipssyk1bdmibtbi9wo8ifwie": 6233396936116464,
		"mejmkd65opf3bqdte6zgka6hyo": 3629471042912807,
		"":                           4719389940917042,
	} {
		if got := viewerID(in); got != want {
			t.Errorf("viewerID(%q) = %d, want %d", in, got, want)
		}
	}
}

func TestWidgetAccept(t *testing.T) {
	re := &widgetQueries{Accept: json.RawMessage(`"^a|b$"`)}
	if !re.accepts("a") || !re.accepts("b") || re.accepts("xb") || re.accepts("ax") {
		t.Fatal("an anchored alternation must match whole values only")
	}
	list := &widgetQueries{Accept: json.RawMessage(`["yes","no"]`)}
	if !list.accepts("yes") || list.accepts("maybe") || list.accepts("ye") {
		t.Fatal("list")
	}
	if !(&widgetQueries{}).accepts("anything") {
		t.Fatal("no accept admits any data")
	}
	if chatTypeOf(model.ChannelTypeDirect) != "private" || chatTypeOf(model.ChannelTypeGroup) != "group" ||
		chatTypeOf(model.ChannelTypeOpen) != "supergroup" || chatTypeOf(model.ChannelTypePrivate) != "supergroup" {
		t.Fatal("chat types")
	}
}

func TestWidgetQueryRefusals(t *testing.T) {
	p, api := widgetPlugin(t)
	api.members[nonMemberID] = false
	poll(p, "worker-aaaaaaaa", 0, "0")
	good := mustPostWidget(t, p, nil)
	// A person's post carrying relay_widget (and even a handler record): refused, only bots' widgets ask.
	personPost := &model.Post{UserId: personID, ChannelId: channelID, Message: "mine"}
	personPost.AddProp(widgetPropKey, map[string]any{"v": 1, "html": tgWidgetHTML, "allow_queries": true})
	personPost, _ = api.CreatePost(personPost)
	_, _ = p.kvSet(widgetHandlerKey(personPost.Id), nil, []byte(`{"mode":"chat","bot":"`+personID+`"}`), 0)
	// A bot's post with relay_widget made without /v2/widgets (an admin's patch): no handler.
	patched := &model.Post{UserId: botID, ChannelId: channelID, Message: "patched"}
	patched.AddProp(widgetPropKey, map[string]any{"v": 1, "html": tgWidgetHTML, "allow_queries": true})
	patched, _ = api.CreatePost(patched)
	closed := mustPostWidget(t, p, map[string]any{"allow_queries": false})

	cases := []struct {
		name, actor, post, data, reason string
	}{
		{"person author", personID, personPost.Id, "vote:1", "author_not_bot"},
		{"no handler", personID, patched.Id, "vote:1", "no_handler"},
		{"non-member", nonMemberID, good, "vote:1", "not_member"},
		{"65-byte data", personID, good, strings.Repeat("v", 65), "bad_data"},
		{"empty data", personID, good, "", "bad_data"},
		{"accept mismatch", personID, good, "vote:9", "not_accepted"},
		{"allow_queries false", personID, closed, "vote:1", "queries_off"},
		{"unknown post", personID, model.NewId(), "vote:1", "no_post"},
	}
	for i, c := range cases {
		v := query(p, c.actor, fmt.Sprintf("refused-%02d-aaaa", i), c.post, c.data, "0")
		if v.code != http.StatusForbidden || v.str("error") != "not_allowed" || v.str("reason") != c.reason {
			t.Errorf("%s: %d %s (want %s)", c.name, v.code, v.raw, c.reason)
		}
	}
	if calls := callsOf(poll(p, "worker-aaaaaaaa", 16, "0")); len(calls) != 0 {
		t.Fatalf("a refused query reached the bot: %v", calls)
	}
	logs := api.infoLines()
	for _, want := range []string{"refused:author_not_bot", "refused:no_handler", "refused:not_member", "refused:bad_data", "refused:not_accepted", "refused:queries_off"} {
		if !strings.Contains(logs, want) {
			t.Errorf("no log line with %s in\n%s", want, logs)
		}
	}
}

func TestWidgetQueryNoWorker(t *testing.T) {
	p, _ := widgetPlugin(t)
	post := mustPostWidget(t, p, nil)
	started := time.Now()
	v := query(p, personID, "noworker-1-aaaa", post, "vote:1", "15")
	if v.code != http.StatusServiceUnavailable || v.str("error") != "agent_unavailable" {
		t.Fatalf("no worker: %d %s", v.code, v.raw)
	}
	if time.Since(started) > 200*time.Millisecond {
		t.Fatalf("took %v; must be at once", time.Since(started))
	}
	if rec, _, _ := p.readCall("noworker-1-aaaa"); rec != nil {
		t.Fatalf("stored: %+v", rec)
	}
}

func TestWidgetQueryRoundTrip(t *testing.T) {
	p, api := widgetPlugin(t)
	api.channelTypes = map[string]model.ChannelType{channelID: model.ChannelTypeGroup}
	poll(p, "worker-aaaaaaaa", 0, "0")
	post := mustPostWidget(t, p, map[string]any{"chat_data": `{"me":"x"}`})
	v := query(p, personID, "round-1-aaaaaaa", post, "vote:3", "0")
	if v.code != http.StatusAccepted || v.str("state") != "pending" || v.body["remaining_ms"] == nil {
		t.Fatalf("query: %d %s", v.code, v.raw)
	}
	calls := callsOf(poll(p, "worker-aaaaaaaa", 4, "0"))
	if len(calls) != 1 || calls[0]["kind"] != "widget_query" || calls[0]["post_id"] != post || calls[0]["channel_id"] != channelID {
		t.Fatalf("claimed %v", calls)
	}
	req, _ := calls[0]["request"].(map[string]any)
	from, _ := req["from"].(map[string]any)
	widget, _ := req["widget"].(map[string]any)
	handler, _ := req["handler"].(map[string]any)
	updateAt := float64(storedPost(t, api, post).UpdateAt)
	if req["kind"] != "widget_query" || req["post_id"] != post || req["channel_id"] != channelID || req["channel_type"] != "G" ||
		req["chat_type"] != "group" || req["data"] != "vote:3" {
		t.Fatalf("request %v", req)
	}
	if len(from) != 3 || from["id"] != personID || from["tg_id"] != float64(viewerID(personID)) || from["username"] != "uppp" {
		t.Fatalf("from %v (no names)", from)
	}
	if widget["public_data"] != `{"votes":0}` || widget["chat_data"] != `{"me":"x"}` || widget["update_at"] != updateAt || widget["caption"] != "Lunch poll" {
		t.Fatalf("widget %v", widget)
	}
	if handler["mode"] != "ask" || handler["instructions"] != "Count the votes." || handler["accept"] != "^vote:[0-5]$" || handler["bot"] != nil {
		t.Fatalf("handler %v", handler)
	}
	if code := postCallResult(p, "round-1-aaaaaaa", "worker-aaaaaaaa", map[string]any{"result": "Voted for 3"}); code != http.StatusNoContent {
		t.Fatalf("result %d", code)
	}
	got := decode(do(p, personID, http.MethodGet, "/v2/widget-queries/round-1-aaaaaaa?wait=1", ""))
	result, _ := got.body["result"].(map[string]any)
	if got.code != http.StatusOK || got.str("state") != "done" || result["result"] != "Voted for 3" {
		t.Fatalf("answer %d %s", got.code, got.raw)
	}
	// {result: null} is an answer too (chat mode's acknowledged tell).
	query(p, personID, "round-2-aaaaaaa", post, "vote:4", "0")
	poll(p, "worker-aaaaaaaa", 4, "0")
	postCallResult(p, "round-2-aaaaaaa", "worker-aaaaaaaa", map[string]any{"result": nil})
	got = decode(do(p, personID, http.MethodGet, "/v2/widget-queries/round-2-aaaaaaa", ""))
	result, has := got.body["result"].(map[string]any)
	if _, inner := result["result"]; got.code != http.StatusOK || !has || !inner || result["result"] != nil {
		t.Fatalf("null answer %d %s", got.code, got.raw)
	}
	// Someone else cannot read it; a widget query is not readable as another kind of call.
	if w := do(p, otherID, http.MethodGet, "/v2/widget-queries/round-1-aaaaaaa", ""); w.Code != http.StatusNotFound {
		t.Fatalf("other reads: %d", w.Code)
	}
	if !strings.Contains(api.infoLines(), "outcome answered") || !strings.Contains(api.infoLines(), "outcome queued") {
		t.Fatalf("logs %s", api.infoLines())
	}
}

func TestWidgetQueryIdempotent(t *testing.T) {
	p, _ := widgetPlugin(t)
	poll(p, "worker-aaaaaaaa", 0, "0")
	post := mustPostWidget(t, p, nil)
	first := query(p, personID, "same-id-aaaaaaa", post, "vote:1", "0")
	again := query(p, personID, "same-id-aaaaaaa", post, "vote:1", "0")
	if first.code != http.StatusAccepted || again.code != http.StatusAccepted || again.body["duplicate"] != true {
		t.Fatalf("first %d %s / again %d %s", first.code, first.raw, again.code, again.raw)
	}
	if ids := p.readIDList(callIndexKey(botID)); len(ids) != 1 {
		t.Fatalf("indexed %v", ids)
	}
	if calls := callsOf(poll(p, "worker-aaaaaaaa", 4, "0")); len(calls) != 1 {
		t.Fatalf("claimed %v", calls)
	}
	if v := query(p, otherID, "same-id-aaaaaaa", post, "vote:1", "0"); v.code != http.StatusConflict || v.str("error") != "id_in_use" {
		t.Fatalf("another person's id: %d %s", v.code, v.raw)
	}
}

func TestWidgetQueryRateLimits(t *testing.T) {
	p, _ := widgetPlugin(t)
	var clock testClock
	clock.install(p)
	poll(p, "worker-aaaaaaaa", 0, "0")
	ask := mustPostWidget(t, p, nil)
	// Telegram's 5 per 5 s per person and bot: the 6th within 5 s is refused.
	for i := range 6 {
		v := query(p, personID, fmt.Sprintf("rate-%d-aaaaaaaa", i), ask, "vote:1", "0")
		if i < 5 && v.code != http.StatusAccepted {
			t.Fatalf("query %d: %d %s", i, v.code, v.raw)
		}
		if i == 5 {
			retry, _ := v.body["retry_after_ms"].(float64)
			if v.code != http.StatusTooManyRequests || v.str("error") != "rate_limited" || retry <= 0 || retry > 5000 {
				t.Fatalf("6th: %d %s", v.code, v.raw)
			}
		}
	}
	// 5 s later the window has moved on.
	clock.advance(5100 * time.Millisecond)
	poll(p, "worker-aaaaaaaa", 0, "0")
	if v := query(p, personID, "rate-later-aaaaa", ask, "vote:1", "0"); v.code != http.StatusAccepted {
		t.Fatalf("after the window: %d %s", v.code, v.raw)
	}
	// A chat widget: 6 per minute per person and post, however slowly they come.
	chat := mustPostWidget(t, p, map[string]any{"queries": map[string]any{"mode": "chat", "accept": []string{"move"}}})
	for i := range 7 {
		clock.advance(6 * time.Second)
		poll(p, "worker-aaaaaaaa", 0, "0")
		v := query(p, personID, fmt.Sprintf("chat-%d-aaaaaaaa", i), chat, "move", "0")
		if i < 6 && v.code != http.StatusAccepted {
			t.Fatalf("chat query %d: %d %s", i, v.code, v.raw)
		}
		if i == 6 && (v.code != http.StatusTooManyRequests || v.str("error") != "rate_limited") {
			t.Fatalf("7th chat query in a minute: %d %s", v.code, v.raw)
		}
	}
}

func TestWidgetQueryClaimedNeverAnsweredTimesOut(t *testing.T) {
	p, _ := widgetPlugin(t)
	var clock testClock
	clock.install(p)
	poll(p, "worker-aaaaaaaa", 0, "0")
	post := mustPostWidget(t, p, nil)
	query(p, personID, "timeout-1-aaaaa", post, "vote:1", "0")
	if calls := callsOf(poll(p, "worker-aaaaaaaa", 4, "0")); len(calls) != 1 {
		t.Fatalf("claimed %v", calls)
	}
	v := decode(do(p, personID, http.MethodGet, "/v2/widget-queries/timeout-1-aaaaa?wait=0", ""))
	if v.code != http.StatusAccepted || v.str("state") != "claimed" {
		t.Fatalf("before the deadline: %d %s", v.code, v.raw)
	}
	clock.advance(15*time.Second + 100*time.Millisecond)
	v = decode(do(p, personID, http.MethodGet, "/v2/widget-queries/timeout-1-aaaaa?wait=0", ""))
	if v.code != http.StatusOK || v.str("state") != "expired" || v.str("error") != "timeout" {
		t.Fatalf("after the deadline: %d %s", v.code, v.raw)
	}
	// A late answer is refused, and the next request is not stuck behind it.
	if code := postCallResult(p, "timeout-1-aaaaa", "worker-aaaaaaaa", map[string]any{"result": "late"}); code != http.StatusConflict {
		t.Fatalf("late result %d", code)
	}
	poll(p, "worker-aaaaaaaa", 0, "0")
	if v := query(p, personID, "timeout-2-aaaaa", post, "vote:2", "0"); v.code != http.StatusAccepted || v.str("state") != "pending" {
		t.Fatalf("next query: %d %s", v.code, v.raw)
	}
}

// Two votes at once on one poll: both queries are claimed with the same snapshot; both workers write N + 1 with
// if_update_at; the precondition lets exactly one through, the other learns stale, re-reads and writes N + 2.
func TestWidgetQueryConcurrentAskVotes(t *testing.T) {
	p, api := widgetPlugin(t)
	poll(p, "worker-aaaaaaaa", 0, "0")
	post := mustPostWidget(t, p, nil)
	query(p, personID, "vote-a-aaaaaaaa", post, "vote:1", "0")
	query(p, otherID, "vote-b-aaaaaaaa", post, "vote:2", "0")
	calls := callsOf(poll(p, "worker-aaaaaaaa", 4, "0"))
	if len(calls) != 2 {
		t.Fatalf("claimed %v", calls)
	}
	type vote struct{ Votes int }
	snapshot := func(c map[string]any) (int, int64) {
		widget := c["request"].(map[string]any)["widget"].(map[string]any)
		var v vote
		_ = json.Unmarshal([]byte(widget["public_data"].(string)), &v)
		return v.Votes, int64(widget["update_at"].(float64))
	}
	n0, at0 := snapshot(calls[0])
	n1, at1 := snapshot(calls[1])
	if n0 != 0 || n1 != 0 || at0 != at1 {
		t.Fatalf("snapshots %d@%d %d@%d", n0, at0, n1, at1)
	}
	start := make(chan struct{})
	codes := make([]*responseView, 2)
	var wg sync.WaitGroup
	for i := range 2 {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			<-start
			codes[i] = widgetData(p, botID, post, map[string]any{"public_data": `{"Votes":1}`, "if_update_at": at0})
		}(i)
	}
	close(start)
	wg.Wait()
	ok, stale := 0, -1
	for i, v := range codes {
		switch {
		case v.code == http.StatusOK:
			ok++
		case v.code == http.StatusConflict && v.str("error") == "stale":
			stale = i
		default:
			t.Fatalf("write %d: %d %s", i, v.code, v.raw)
		}
	}
	if ok != 1 || stale < 0 {
		t.Fatalf("both writes landed (ok %d): %s / %s", ok, codes[0].raw, codes[1].raw)
	}
	// The loser re-reads the post (its update_at came with the 409) and writes on top.
	current := storedPost(t, api, post)
	if int64(codes[stale].body["update_at"].(float64)) != current.UpdateAt {
		t.Fatalf("stale update_at %s vs %d", codes[stale].raw, current.UpdateAt)
	}
	var now vote
	_ = json.Unmarshal([]byte(widgetProp(current)["public_data"].(string)), &now)
	retry := widgetData(p, botID, post, map[string]any{"public_data": fmt.Sprintf(`{"Votes":%d}`, now.Votes+1), "if_update_at": current.UpdateAt})
	if retry.code != http.StatusOK {
		t.Fatalf("retry %d %s", retry.code, retry.raw)
	}
	if got := storedProp(t, api, post)["public_data"]; got != `{"Votes":2}` {
		t.Fatalf("final state %v; two votes must end at 2", got)
	}
	for _, c := range calls {
		if code := postCallResult(p, c["id"].(string), "worker-aaaaaaaa", map[string]any{"result": "counted"}); code != http.StatusNoContent {
			t.Fatalf("result %d", code)
		}
	}
}

func TestWidgetQueryInvalidAnswer(t *testing.T) {
	p, _ := widgetPlugin(t)
	poll(p, "worker-aaaaaaaa", 0, "0")
	post := mustPostWidget(t, p, nil)
	for i, answer := range []map[string]any{
		{"result": strings.Repeat("r", 1025)},
		{"result": 42},
		{"result": "a\x00b"},
		{"value": "no result key"},
	} {
		id := fmt.Sprintf("invalid-%d-aaaaa", i)
		if v := query(p, personID, id, post, "vote:1", "0"); v.code != http.StatusAccepted {
			t.Fatalf("query %d: %d %s", i, v.code, v.raw)
		}
		poll(p, "worker-aaaaaaaa", 4, "0")
		b, _ := json.Marshal(answer)
		w := decode(do(p, botID, http.MethodPost, "/v2/app-calls/"+id+"/result?worker=worker-aaaaaaaa", string(b)))
		if w.code != http.StatusOK || w.str("error") != "invalid_answer" {
			t.Fatalf("worker told %d: %d %s", i, w.code, w.raw)
		}
		v := decode(do(p, personID, http.MethodGet, "/v2/widget-queries/"+id, ""))
		if v.code != http.StatusOK || v.str("state") != "done" || v.str("error") != "invalid_answer" || v.body["result"] != nil {
			t.Fatalf("device sees %d: %d %s", i, v.code, v.raw)
		}
	}
	// Exactly 1024 bytes is fine.
	query(p, personID, "valid-1024-aaaa", post, "vote:1", "0")
	poll(p, "worker-aaaaaaaa", 4, "0")
	if code := postCallResult(p, "valid-1024-aaaa", "worker-aaaaaaaa", map[string]any{"result": strings.Repeat("r", 1024)}); code != http.StatusNoContent {
		t.Fatalf("1024 bytes %d", code)
	}
}

// MARK: apps

func TestWidgetManifestTelegramKeys(t *testing.T) {
	p, _ := appsPlugin()
	createApp(t, p, "Poll", "poll")
	manifest := `{"widgets": [{"id": "poll", "entry": "poll.html", "tg_entry": "poll.tg.html", "renderer": "telegram",
		"sizes": ["s", "m"], "data": "poll", "queries": {"mode": "ask", "instructions": "Count.", "accept": "^vote:[0-5]$"}},
		{"id": "web", "entry": "poll.html", "sizes": ["s"], "renderer": "web"}]}`
	code, out := pushFiles(t, p, "poll", map[string]string{"index.html": "<p>app", "poll.html": widgetHTML, "poll.tg.html": tgWidgetHTML, "relay.json": manifest})
	if code != http.StatusOK || out["warnings"] != nil {
		t.Fatalf("push: %d %v", code, out)
	}
	widgets := out["version"].(map[string]any)["widgets"].([]any)
	first := widgets[0].(map[string]any)
	queries, _ := first["queries"].(map[string]any)
	if first["tg_entry"] != "poll.tg.html" || first["renderer"] != "telegram" || first["data"] != "poll" ||
		queries["mode"] != "ask" || queries["instructions"] != "Count." || queries["accept"] != "^vote:[0-5]$" {
		t.Fatalf("first %v", first)
	}
	second := widgets[1].(map[string]any)
	if second["renderer"] != "web" || second["tg_entry"] != nil || second["queries"] != nil || second["data"] != nil {
		t.Fatalf("second %v", second)
	}

	files := func(widget string) map[string]string {
		return map[string]string{"index.html": "<p>app", "poll.html": widgetHTML, "poll.tg.html": tgWidgetHTML, "notes.txt": "x",
			"relay.json": `{"widgets": [{"id": "poll", "entry": "poll.html", "sizes": ["s"], ` + widget + `}]}`}
	}
	cases := []struct{ widget, detail string }{
		{`"renderer": "telegram"`, `widgets[0].renderer "telegram" needs a tg_entry`},
		{`"renderer": "native"`, `widgets[0].renderer must be "web" or "telegram"`},
		{`"tg_entry": "missing.html"`, "widgets[0].tg_entry missing.html is not in the files"},
		{`"tg_entry": "notes.txt"`, "widgets[0].tg_entry notes.txt must be an .html file"},
		{`"tg_entry": "../x.html"`, "widgets[0].tg_entry ../x.html is not a plain relative path"},
		{`"tg_entry": " "`, "widgets[0].tg_entry must name"},
		{`"data": "a b"`, "widgets[0].data must be a data key"},
		{`"queries": {"mode": "vote"}`, `widgets[0].queries.mode must be "ask" or "chat"`},
		{`"queries": {"mode": "ask"}`, "widgets[0].queries.instructions is required"},
		{`"queries": {"mode": "chat", "accept": "vote"}`, "widgets[0].queries.accept must be an anchored regex"},
		{`"queries": "chat"`, "widgets[0].queries must be an object"},
	}
	for _, c := range cases {
		code, out := pushFiles(t, p, "poll", files(c.widget))
		if code != http.StatusBadRequest || out["error"] != "bad_manifest" || !strings.Contains(fmt.Sprint(out["detail"]), c.detail) {
			t.Errorf("%s: %d %v (want %q)", c.widget, code, out, c.detail)
		}
	}

	// Warnings: a tg_entry over 32 KB, and over 4096 bytes of zlib.
	code, out = pushFiles(t, p, "poll", map[string]string{"index.html": "<p>app", "poll.html": widgetHTML,
		"big.tg.html": "<p>" + strings.Repeat("x", 33<<10), "dense.tg.html": "<p>" + incompressible(10000),
		"relay.json": `{"widgets": [{"id": "big", "entry": "poll.html", "tg_entry": "big.tg.html", "sizes": ["s"]},
			{"id": "dense", "entry": "poll.html", "tg_entry": "dense.tg.html", "sizes": ["s"]}]}`})
	raw, _ := json.Marshal(out["warnings"])
	if code != http.StatusOK || !strings.Contains(string(raw), "widget big: its tg_entry big.tg.html is 33795 bytes; a Telegram widget is at most 32768 bytes") ||
		!strings.Contains(string(raw), "widget dense: Telegram would refuse its tg_entry dense.tg.html (") || strings.Contains(string(raw), "widget big: Telegram would refuse") {
		t.Fatalf("warnings: %d %s", code, raw)
	}
}

func TestAppWidgetQuery(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	p.callClaim = 2 * time.Second
	createApp(t, p, "Poll", "poll")
	manifest := `{"widgets": [{"id": "poll", "entry": "poll.html", "tg_entry": "poll.tg.html", "renderer": "telegram", "sizes": ["s"],
		"data": "poll", "queries": {"mode": "ask", "instructions": "Count.", "accept": "^vote:[0-5]$"}},
		{"id": "quiet", "entry": "poll.html", "tg_entry": "poll.tg.html", "sizes": ["s"]},
		{"id": "webonly", "entry": "poll.html", "sizes": ["s"], "queries": {"mode": "chat"}}]}`
	if code, out := pushFiles(t, p, "poll", map[string]string{"index.html": "<p>app", "poll.html": widgetHTML, "poll.tg.html": tgWidgetHTML, "relay.json": manifest}); code != http.StatusOK {
		t.Fatalf("push %d %v", code, out)
	}
	if w := do(p, botID, http.MethodPut, "/v1/apps/poll/data/poll", `{"votes":[1,0]}`); w.Code != http.StatusOK {
		t.Fatalf("data %d", w.Code)
	}
	call := func(id, widget string, data any) *responseView {
		b, _ := json.Marshal(map[string]any{"id": id, "app_id": "poll", "kind": "widget_query", "widget": widget, "data": data})
		return decode(do(p, personID, http.MethodPost, "/v2/app-calls?wait=0", string(b)))
	}
	if v := call("appq-off-aaaaaaa", "poll", "vote:1"); v.code != http.StatusServiceUnavailable || v.str("error") != "agent_unavailable" {
		t.Fatalf("no worker: %d %s", v.code, v.raw)
	}
	poll(p, "worker-aaaaaaaa", 0, "0")
	for _, c := range []struct {
		widget string
		data   any
		reason string
	}{
		{"quiet", "vote:1", "no_handler"},
		{"webonly", "vote:1", "not_widget"},
		{"nope", "vote:1", "not_widget"},
		{"poll", "vote:9", "not_accepted"},
		{"poll", strings.Repeat("v", 65), "bad_data"},
		{"poll", 5, "bad_data"},
	} {
		if v := call("appq-refused-"+c.widget, c.widget, c.data); v.code != http.StatusForbidden || v.str("reason") != c.reason {
			t.Errorf("%s %v: %d %s (want %s)", c.widget, c.data, v.code, v.raw, c.reason)
		}
	}
	if v := call("appq-ok-aaaaaaaa", "poll", "vote:1"); v.code != http.StatusAccepted || v.str("kind") != "widget_query" {
		t.Fatalf("query %d %s", v.code, v.raw)
	}
	calls := callsOf(poll(p, "worker-aaaaaaaa", 4, "0"))
	if len(calls) != 1 || calls[0]["app"] != "poll" || calls[0]["widget_id"] != "poll" || calls[0]["app_name"] != "Poll" || calls[0]["post_id"] != nil {
		t.Fatalf("claimed %v", calls)
	}
	req := calls[0]["request"].(map[string]any)
	widget, _ := req["widget"].(map[string]any)
	from, _ := req["from"].(map[string]any)
	if req["kind"] != "widget_query" || req["app_id"] != "poll" || req["widget_id"] != "poll" || req["post_id"] != nil || req["data"] != "vote:1" ||
		req["chat_type"] != "private" || req["channel_type"] != "D" || widget["public_data"] != `{"votes":[1,0]}` || from["tg_id"] != float64(viewerID(personID)) {
		t.Fatalf("request %v", req)
	}
	if code := postCallResult(p, "appq-ok-aaaaaaaa", "worker-aaaaaaaa", map[string]any{"result": "1 vote"}); code != http.StatusNoContent {
		t.Fatalf("result %d", code)
	}
	v := decode(do(p, personID, http.MethodGet, "/v2/app-calls/appq-ok-aaaaaaaa", ""))
	result, _ := v.body["result"].(map[string]any)
	if v.code != http.StatusOK || v.str("state") != "done" || result["result"] != "1 vote" {
		t.Fatalf("answer %d %s", v.code, v.raw)
	}
	// Another person's call on the app: not found, as every app call.
	b, _ := json.Marshal(map[string]any{"id": "appq-other-aaaaa", "app_id": "poll", "kind": "widget_query", "widget": "poll", "data": "vote:1"})
	if w := do(p, otherID, http.MethodPost, "/v2/app-calls", string(b)); w.Code != http.StatusNotFound {
		t.Fatalf("other: %d", w.Code)
	}
}

// MARK: kill switch

func TestConfigWidgetsEnabled(t *testing.T) {
	p, api := widgetPlugin(t)
	v := decode(do(p, personID, http.MethodGet, "/v2/config", ""))
	if v.code != http.StatusOK || v.body["widgets_enabled"] != true || v.body["contract_version"] != float64(contractVersion) {
		t.Fatalf("default: %s", v.raw)
	}
	post := mustPostWidget(t, p, nil)
	poll(p, "worker-aaaaaaaa", 0, "0")
	off := false
	api.config.WidgetsEnabled = &off
	if v := decode(do(p, personID, http.MethodGet, "/v2/config", "")); v.body["widgets_enabled"] != false {
		t.Fatalf("off: %s", v.raw)
	}
	if v := query(p, personID, "killed-1-aaaaaaa", post, "vote:1", "0"); v.code != http.StatusForbidden || v.str("reason") != "widgets_disabled" {
		t.Fatalf("query while off: %d %s", v.code, v.raw)
	}
	on := true
	api.config.WidgetsEnabled = &on
	if v := decode(do(p, personID, http.MethodGet, "/v2/config", "")); v.body["widgets_enabled"] != true {
		t.Fatalf("on: %s", v.raw)
	}
}

// A poll that gains an option: relay_widget_update replaces the handler (its accept) with the state, so the new
// option's vote reaches the bot on the same message.
func TestWidgetDataReplacesHandler(t *testing.T) {
	p, _ := widgetPlugin(t)
	poll(p, "worker-aaaaaaaa", 0, "0")
	post := mustPostWidget(t, p, map[string]any{"queries": map[string]any{"mode": "ask", "instructions": "Count.", "accept": []string{"vote:p", "vote:s"}}})
	if v := query(p, personID, "handler-before-aaaa", post, "vote:b", "0"); v.code != http.StatusForbidden || v.str("reason") != "not_accepted" {
		t.Fatalf("before: %d %s", v.code, v.raw)
	}
	// Only the handler: 200, the post untouched.
	v := widgetData(p, botID, post, map[string]any{"queries": map[string]any{"mode": "ask", "instructions": "Count.", "accept": []string{"vote:p", "vote:s", "vote:b"}}})
	if v.code != http.StatusOK || v.raw == "" || !strings.Contains(v.raw, `"handler_updated":true`) {
		t.Fatalf("handler update: %d %s", v.code, v.raw)
	}
	if v := query(p, personID, "handler-after-aaaaa", post, "vote:b", "0"); v.code == http.StatusForbidden {
		t.Fatalf("after: still refused: %s", v.raw)
	}
	// A bad handler is refused and nothing changes; a widget without allow_queries takes none.
	if v := widgetData(p, botID, post, map[string]any{"queries": map[string]any{"mode": "nope"}}); v.code != http.StatusBadRequest {
		t.Fatalf("bad handler: %d %s", v.code, v.raw)
	}
	closed := mustPostWidget(t, p, map[string]any{"allow_queries": false})
	if v := widgetData(p, botID, closed, map[string]any{"queries": map[string]any{"mode": "chat"}}); v.code != http.StatusBadRequest {
		t.Fatalf("closed widget took a handler: %d %s", v.code, v.raw)
	}
	// Another bot cannot replace it.
	if v := widgetData(p, otherID, post, map[string]any{"queries": map[string]any{"mode": "chat"}}); v.code != http.StatusForbidden {
		t.Fatalf("other bot: %d %s", v.code, v.raw)
	}
}

// MARK: review fixes (2026-12-03)

// WidgetBots: empty means every bot; a list (usernames or ids) limits posting, requests and what /v2/config tells
// devices to draw.
func TestWidgetBotsAllowlist(t *testing.T) {
	p, api := widgetPlugin(t)
	poll(p, "worker-aaaaaaaa", 0, "0")
	post := mustPostWidget(t, p, nil)
	if v := decode(do(p, personID, http.MethodGet, "/v2/config", "")); v.body["widget_bots"] != nil {
		t.Fatalf("empty list sent: %s", v.raw)
	}
	api.config.WidgetBots = "@someoneelse, " + otherID
	if v := decode(do(p, personID, http.MethodGet, "/v2/config", "")); fmt.Sprint(v.body["widget_bots"]) != "["+otherID+"]" {
		t.Fatalf("config: %s", v.raw)
	}
	if v := postWidget(p, botID, nil); v.code != http.StatusForbidden || v.str("error") != "bot_not_allowed" {
		t.Fatalf("post by an unlisted bot: %d %s", v.code, v.raw)
	}
	if v := query(p, personID, "unlisted-1-aaaaaa", post, "vote:1", "0"); v.code != http.StatusForbidden || v.str("reason") != "bot_not_allowed" {
		t.Fatalf("query on an unlisted bot's widget: %d %s", v.code, v.raw)
	}
	api.config.WidgetBots = "UBBB" // the bot's username, any case
	if v := decode(do(p, personID, http.MethodGet, "/v2/config", "")); fmt.Sprint(v.body["widget_bots"]) != "["+botID+"]" {
		t.Fatalf("username resolved: %s", v.raw)
	}
	if v := postWidget(p, botID, nil); v.code != http.StatusCreated {
		t.Fatalf("listed bot: %d %s", v.code, v.raw)
	}
	if v := query(p, personID, "listed-1-aaaaaaaa", post, "vote:1", "0"); v.code == http.StatusForbidden {
		t.Fatalf("listed bot's widget refused: %s", v.raw)
	}
}

// A handler replaced together with a state write that then fails is put back: the widget keeps the handler it had.
func TestWidgetDataHandlerRollback(t *testing.T) {
	p, api := widgetPlugin(t)
	post := mustPostWidget(t, p, map[string]any{"queries": map[string]any{"mode": "ask", "instructions": "Count.", "accept": []string{"vote:a"}}})
	before, _ := p.kvGet(widgetHandlerKey(post))
	api.failUpdate = true
	v := widgetData(p, botID, post, map[string]any{"public_data": `{"v":[1]}`, "queries": map[string]any{"mode": "chat"}})
	api.failUpdate = false
	if v.code != http.StatusInternalServerError {
		t.Fatalf("update: %d %s", v.code, v.raw)
	}
	if after, _ := p.kvGet(widgetHandlerKey(post)); string(after) != string(before) {
		t.Fatalf("handler not rolled back: %s (was %s)", after, before)
	}
}

// Deleting a widget post deletes its handler record.
func TestWidgetHandlerDeletedWithPost(t *testing.T) {
	p, api := widgetPlugin(t)
	post := mustPostWidget(t, p, nil)
	if raw, _ := p.kvGet(widgetHandlerKey(post)); raw == nil {
		t.Fatal("no handler stored")
	}
	stored, _ := api.GetPost(post)
	p.MessageHasBeenDeleted(nil, stored)
	if raw, _ := p.kvGet(widgetHandlerKey(post)); raw != nil {
		t.Fatalf("handler kept: %s", raw)
	}
}

// Two queued taps on an app widget: both read updated_at at query time; the first write wins, the second's
// compare-and-set answers stale with the current value (the worker reads it again and retries), so no vote is lost.
func TestAppWidgetDataCompareAndSet(t *testing.T) {
	api := onlineAPI()
	p := newV2(api)
	p.callClaim = 2 * time.Second
	createApp(t, p, "Poll", "poll")
	manifest := `{"widgets": [{"id": "poll", "entry": "poll.html", "tg_entry": "poll.tg.html", "sizes": ["s"],
		"data": "poll", "queries": {"mode": "ask", "instructions": "Count.", "accept": "^vote:[0-5]$"}}]}`
	if code, out := pushFiles(t, p, "poll", map[string]string{"index.html": "<p>app", "poll.html": widgetHTML, "poll.tg.html": tgWidgetHTML, "relay.json": manifest}); code != http.StatusOK {
		t.Fatalf("push %d %v", code, out)
	}
	if w := do(p, botID, http.MethodPut, "/v1/apps/poll/data/poll?if_updated=0", `{"v":[0,0]}`); w.Code != http.StatusOK {
		t.Fatalf("first write on an absent key: %d %s", w.Code, w.Body.String())
	}
	poll(p, "worker-aaaaaaaa", 0, "0")
	tap := func(id string) {
		b, _ := json.Marshal(map[string]any{"id": id, "app_id": "poll", "kind": "widget_query", "widget": "poll", "data": "vote:1"})
		if v := decode(do(p, personID, http.MethodPost, "/v2/app-calls?wait=0", string(b))); v.code != http.StatusAccepted {
			t.Fatalf("tap %s: %d %s", id, v.code, v.raw)
		}
	}
	tap("appq-tap-1-aaaaa")
	tap("appq-tap-2-aaaaa")
	calls := callsOf(poll(p, "worker-aaaaaaaa", 4, "0"))
	if len(calls) != 2 {
		t.Fatalf("claimed %d", len(calls))
	}
	stamp := func(c map[string]any) int64 {
		w := c["request"].(map[string]any)["widget"].(map[string]any)
		n, _ := w["updated_at"].(float64)
		return int64(n)
	}
	first, second := stamp(calls[0]), stamp(calls[1])
	if first == 0 || first != second {
		t.Fatalf("updated_at %d %d", first, second)
	}
	put := func(at int64, body string) *responseView {
		return decode(do(p, botID, http.MethodPut, fmt.Sprintf("/v1/apps/poll/data/poll?if_updated=%d", at), body))
	}
	if v := put(first, `{"v":[0,1]}`); v.code != http.StatusOK {
		t.Fatalf("first tap's write: %d %s", v.code, v.raw)
	}
	v := put(second, `{"v":[0,1]}`)
	if v.code != http.StatusConflict || v.str("error") != "stale" || fmt.Sprint(v.body["value"]) != "map[v:[0 1]]" {
		t.Fatalf("second tap's blind write not refused: %d %s", v.code, v.raw)
	}
	now := int64(v.body["updated_at"].(float64))
	if v := put(now, `{"v":[0,2]}`); v.code != http.StatusOK {
		t.Fatalf("retry on the fresh value: %d %s", v.code, v.raw)
	}
	d, _, _ := p.readData("poll")
	if string(d.Items["poll"].Value) != `{"v":[0,2]}` {
		t.Fatalf("votes lost: %s", d.Items["poll"].Value)
	}
	if w := do(p, botID, http.MethodPut, "/v1/apps/poll/data/poll?if_updated=x", `1`); w.Code != http.StatusBadRequest {
		t.Fatalf("bad if_updated: %d", w.Code)
	}
}

// A widget posted as a reply in a thread: the query the worker claims carries that thread (root_id), so the bot
// continues a tap in the thread; a widget in the chat itself carries "".
func TestWidgetQueryCarriesTheThread(t *testing.T) {
	p, api := widgetPlugin(t)
	poll(p, "worker-aaaaaaaa", 0, "0")
	root, _ := api.CreatePost(&model.Post{UserId: personID, ChannelId: channelID, Message: "relay браузер"})
	threaded := mustPostWidget(t, p, map[string]any{"root_id": root.Id})
	if stored, _ := api.GetPost(threaded); stored.RootId != root.Id {
		t.Fatalf("not posted in the thread: %q", stored.RootId)
	}
	flat := mustPostWidget(t, p, nil)
	for _, c := range []struct{ post, id, want string }{{threaded, "thread-q-aaaaaaaa", root.Id}, {flat, "flat-q-aaaaaaaaaa", ""}} {
		if v := query(p, personID, c.id, c.post, "vote:1", "0"); v.code != http.StatusAccepted {
			t.Fatalf("query %d %s", v.code, v.raw)
		}
		calls := callsOf(poll(p, "worker-aaaaaaaa", 4, "0"))
		if len(calls) != 1 {
			t.Fatalf("claimed %d", len(calls))
		}
		widget := calls[0]["request"].(map[string]any)["widget"].(map[string]any)
		if got, has := widget["root_id"]; !has || got != c.want {
			t.Fatalf("root_id %v (want %q)", got, c.want)
		}
		postCallResult(p, c.id, "worker-aaaaaaaa", map[string]any{"result": nil})
	}
}

func TestWidgetFullTextAboveSurvivesScoreAndEdits(t *testing.T) {
	p, api := widgetPlugin(t)
	full := "Заявка\n\n" + strings.Repeat("Часть полного текста. ", 183) + "Последняя строка."
	id := mustPostWidget(t, p, map[string]any{"caption_above": true, "message": full})
	if p0 := storedPost(t, api, id); p0.Message != full || storedProp(t, api, id)["caption_above"] != true {
		t.Fatal("text or placement was lost")
	}
	if v := widgetData(p, botID, id, map[string]any{"public_data": "{\"score\":7}"}); v.code != 200 {
		t.Fatal(v.raw)
	}
	if storedPost(t, api, id).Message != full || storedProp(t, api, id)["caption_above"] != true {
		t.Fatal("a score edit changed the caption")
	}
	plain := mustPostWidget(t, p, nil)
	if _, set := storedProp(t, api, plain)["caption_above"]; set {
		t.Fatal("legacy widget position changed")
	}
}
