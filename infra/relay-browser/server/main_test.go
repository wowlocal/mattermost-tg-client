package main

import (
	"bytes"
	"encoding/gob"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
	"github.com/mattermost/mattermost/server/public/plugin"
)

var (
	botID     = strings.Repeat("b", 26)
	personID  = strings.Repeat("p", 26)
	otherID   = strings.Repeat("o", 26)
	channelID = strings.Repeat("c", 26)
)

type fakeAPI struct {
	plugin.API
	mu                  sync.Mutex
	members             map[string]bool
	status              string
	events              []string
	payloads            []map[string]any
	posts               []*model.Post
	onEvent             func(event string, data map[string]any)
	beforeCommandInsert func(key string)
	config              configuration
	kv                  map[string]kvEntry
	// Posts by id (CreatePost gives each an id and update_at), every UpdatePost as it was asked, channel types
	// (default D), LogInfo lines.
	postByID     map[string]*model.Post
	updates      []*model.Post
	lastUpdateAt int64
	channelTypes map[string]model.ChannelType
	// refuseRoot: CreatePost refuses a post in this thread (a deleted root).
	refuseRoot string
	infos      []string
	// failUpdate: UpdatePost fails (a server error) while set.
	failUpdate bool
	// channelNames: a channel's name (a DM's is "<id>__<id>"); firstNames: users' first names.
	channelNames map[string]string
	firstNames   map[string]string
}

// PluginHTTP: no other plugin is installed (the calls plugin's push route answers 404).
func (a *fakeAPI) PluginHTTP(*http.Request) *http.Response {
	return &http.Response{StatusCode: http.StatusNotFound, Body: io.NopCloser(strings.NewReader(`{}`)), Header: http.Header{}}
}

type kvEntry struct {
	value    []byte
	expireAt time.Time
}

// The plugin KV store as Mattermost keeps it: compare-and-set on the exact bytes, expiry by time.
func (a *fakeAPI) KVGet(key string) ([]byte, *model.AppError) {
	a.mu.Lock()
	defer a.mu.Unlock()
	e, ok := a.kv[key]
	if !ok || (!e.expireAt.IsZero() && time.Now().After(e.expireAt)) {
		return nil, nil
	}
	return append([]byte(nil), e.value...), nil
}
func (a *fakeAPI) KVSetWithOptions(key string, value []byte, o model.PluginKVSetOptions) (bool, *model.AppError) {
	if a.beforeCommandInsert != nil && o.Atomic && o.OldValue == nil {
		a.beforeCommandInsert(key)
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.kv == nil {
		a.kv = map[string]kvEntry{}
	}
	e, ok := a.kv[key]
	if ok && !e.expireAt.IsZero() && time.Now().After(e.expireAt) {
		ok = false
	}
	if o.Atomic {
		if o.OldValue == nil && ok || o.OldValue != nil && (!ok || string(e.value) != string(o.OldValue)) {
			return false, nil
		}
	}
	if value == nil {
		delete(a.kv, key)
		return true, nil
	}
	n := kvEntry{value: append([]byte(nil), value...)}
	if o.ExpireInSeconds > 0 {
		n.expireAt = time.Now().Add(time.Duration(o.ExpireInSeconds) * time.Second)
	}
	a.kv[key] = n
	return true, nil
}
func (a *fakeAPI) KVDelete(key string) *model.AppError {
	a.mu.Lock()
	defer a.mu.Unlock()
	delete(a.kv, key)
	return nil
}
func (a *fakeAPI) LogWarn(string, ...any) {}

func (a *fakeAPI) LoadPluginConfiguration(dest any) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	*dest.(*configuration) = a.config
	return nil
}
func (a *fakeAPI) CreatePost(post *model.Post) (*model.Post, *model.AppError) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.refuseRoot != "" && post.RootId == a.refuseRoot {
		return nil, model.NewAppError("CreatePost", "api.post.create_post.root_id.app_error", nil, "", 400)
	}
	if post.Id == "" {
		post.Id = model.NewId()
	}
	post.CreateAt = a.nextUpdateAt()
	post.UpdateAt = post.CreateAt
	a.posts = append(a.posts, post)
	if a.postByID == nil {
		a.postByID = map[string]*model.Post{}
	}
	a.postByID[post.Id] = post.Clone()
	return post, nil
}

// nextUpdateAt: the server's clock in ms, strictly increasing (Mattermost's update_at moves on every change).
func (a *fakeAPI) nextUpdateAt() int64 {
	at := max(time.Now().UnixMilli(), a.lastUpdateAt+1)
	a.lastUpdateAt = at
	return at
}

func (a *fakeAPI) GetPost(id string) (*model.Post, *model.AppError) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if post, ok := a.postByID[id]; ok {
		return post.Clone(), nil
	}
	return nil, model.NewAppError("GetPost", "not_found", nil, "", 404)
}

// UpdatePost as Mattermost 11.7 does it for a plugin: the props are replaced; edit_at moves only when the message
// changes.
func (a *fakeAPI) UpdatePost(post *model.Post) (*model.Post, *model.AppError) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.updates = append(a.updates, post.Clone())
	if a.failUpdate {
		return nil, model.NewAppError("UpdatePost", "store_error", nil, "", 500)
	}
	old, ok := a.postByID[post.Id]
	if !ok {
		return nil, model.NewAppError("UpdatePost", "not_found", nil, "", 404)
	}
	next := old.Clone()
	if next.Message != post.Message {
		next.Message = post.Message
		next.EditAt = time.Now().UnixMilli()
	}
	next.SetProps(post.GetProps())
	next.UpdateAt = a.nextUpdateAt()
	a.postByID[post.Id] = next
	return next.Clone(), nil
}

func (a *fakeAPI) LogInfo(msg string, kv ...any) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.infos = append(a.infos, strings.TrimSpace(fmt.Sprintln(append([]any{msg}, kv...)...)))
}
func (a *fakeAPI) GetUserByUsername(name string) (*model.User, *model.AppError) {
	for _, id := range []string{botID, personID, otherID} {
		if "u"+id[:3] == name {
			return a.GetUser(id)
		}
	}
	return nil, model.NewAppError("GetUserByUsername", "not_found", nil, "", 404)
}
func (a *fakeAPI) GetUser(id string) (*model.User, *model.AppError) {
	a.mu.Lock()
	first := a.firstNames[id]
	a.mu.Unlock()
	return &model.User{Id: id, Username: "u" + id[:3], IsBot: id == botID, FirstName: first}, nil
}
func (a *fakeAPI) GetChannel(id string) (*model.Channel, *model.AppError) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if t, ok := a.channelTypes[id]; ok {
		return &model.Channel{Id: id, Type: t, Name: a.channelNames[id]}, nil
	}
	return &model.Channel{Id: id, Type: model.ChannelTypeDirect, Name: a.channelNames[id]}, nil
}
func (a *fakeAPI) GetChannelMember(_, uid string) (*model.ChannelMember, *model.AppError) {
	if !a.members[uid] {
		return nil, model.NewAppError("x", "x", nil, "", 404)
	}
	return &model.ChannelMember{UserId: uid}, nil
}
func (a *fakeAPI) GetUserStatus(string) (*model.Status, *model.AppError) {
	return &model.Status{Status: a.status}, nil
}
func (a *fakeAPI) PublishWebSocketEvent(event string, data map[string]any, b *model.WebsocketBroadcast) {
	// The real API sends the payload to the server with gob (plugin RPC): a value gob cannot encode (a struct not
	// registered) breaks the plugin's RPC connection, after which every API call fails. Fail the test instead.
	var buf bytes.Buffer
	if err := gob.NewEncoder(&buf).Encode(&struct{ Data map[string]any }{data}); err != nil {
		panic(fmt.Sprintf("PublishWebSocketEvent(%s): the payload does not cross the plugin RPC: %v", event, err))
	}
	a.mu.Lock()
	a.events = append(a.events, event+">"+b.UserId)
	a.payloads = append(a.payloads, data)
	cb := a.onEvent
	a.mu.Unlock()
	if cb != nil {
		go cb(event, data)
	}
}

func newPlugin(api *fakeAPI) *Plugin {
	p := &Plugin{}
	p.SetAPI(api)
	_ = p.OnActivate()
	p.ackWait = 300 * time.Millisecond
	return p
}

func do(p *Plugin, actor, method, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	if actor != "" {
		r.Header.Set("Mattermost-User-Id", actor)
	}
	w := httptest.NewRecorder()
	p.ServeHTTP(nil, w, r)
	return w
}

func command(action string) string {
	b, _ := json.Marshal(map[string]any{"user_id": personID, "channel_id": channelID, "action": action,
		"args": map[string]any{"url": "https://example.com"}, "timeout_ms": 3000})
	return string(b)
}

func TestCommandRoundTrip(t *testing.T) {
	api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, status: model.StatusOnline}
	p := newPlugin(api)
	api.onEvent = func(event string, data map[string]any) {
		if event != "command" {
			return
		}
		id := data["id"].(string)
		if data["args"].(string) != `{"url":"https://example.com"}` || data["bot_user_id"] != botID {
			t.Errorf("unexpected payload %v", data)
		}
		if w := do(p, otherID, "POST", "/v1/commands/"+id+"/ack", ""); w.Code != 404 {
			t.Errorf("someone else acked: %d", w.Code)
		}
		if w := do(p, personID, "POST", "/v1/commands/"+id+"/ack", ""); w.Code != 204 {
			t.Errorf("ack %d", w.Code)
		}
		time.Sleep(400 * time.Millisecond) // past the ack window: the ack must have extended it
		if w := do(p, personID, "POST", "/v1/commands/"+id+"/result", `{"ok":true,"url":"https://example.com/"}`); w.Code != 204 {
			t.Errorf("result %d %s", w.Code, w.Body)
		}
		if w := do(p, personID, "POST", "/v1/commands/"+id+"/result", `{"ok":true}`); w.Code != 404 && w.Code != 409 {
			t.Errorf("second result accepted: %d", w.Code)
		}
	}
	w := do(p, botID, "POST", "/v1/commands", command("navigate"))
	if w.Code != 200 || !strings.Contains(w.Body.String(), `"url":"https://example.com/"`) {
		t.Fatalf("bot got %d %s", w.Code, w.Body)
	}
	time.Sleep(50 * time.Millisecond)
	api.mu.Lock()
	defer api.mu.Unlock()
	if len(api.events) < 2 || api.events[0] != "command>"+personID || api.events[1] != "resolved>"+personID {
		t.Fatalf("events %v", api.events)
	}
}

func TestNoClientAnswers(t *testing.T) {
	api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, status: model.StatusOnline}
	p := newPlugin(api)
	start := time.Now()
	w := do(p, botID, "POST", "/v1/commands", command("snapshot"))
	if w.Code != http.StatusGatewayTimeout || !strings.Contains(w.Body.String(), "client_unavailable") {
		t.Fatalf("got %d %s", w.Code, w.Body)
	}
	if time.Since(start) > 2*time.Second {
		t.Fatalf("waited the whole timeout instead of the ack window")
	}
	api.mu.Lock()
	defer api.mu.Unlock()
	if len(api.events) != 2 || api.events[1] != "resolved>"+personID {
		t.Fatalf("events %v, want the command and its end", api.events)
	}
}

func TestRefusals(t *testing.T) {
	for _, tc := range []struct {
		name    string
		actor   string
		members map[string]bool
		status  string
		body    string
		code    int
	}{
		{"anonymous", "", nil, model.StatusOnline, command("navigate"), 401},
		{"human caller", otherID, map[string]bool{otherID: true, personID: true}, model.StatusOnline, command("navigate"), 403},
		{"person not in channel", botID, map[string]bool{botID: true}, model.StatusOnline, command("navigate"), 403},
		{"bot not in channel", botID, map[string]bool{personID: true}, model.StatusOnline, command("navigate"), 403},
		{"offline", botID, map[string]bool{botID: true, personID: true}, model.StatusOffline, command("navigate"), 409},
		{"bad action", botID, map[string]bool{botID: true, personID: true}, model.StatusOnline, command("Nav!"), 400},
		{"args not object", botID, map[string]bool{botID: true, personID: true}, model.StatusOnline,
			`{"user_id":"` + personID + `","channel_id":"` + channelID + `","action":"x","args":[1]}`, 400},
	} {
		t.Run(tc.name, func(t *testing.T) {
			api := &fakeAPI{members: tc.members, status: tc.status}
			p := newPlugin(api)
			if w := do(p, tc.actor, "POST", "/v1/commands", tc.body); w.Code != tc.code {
				t.Fatalf("got %d %s", w.Code, w.Body)
			}
			if len(api.events) != 0 {
				t.Fatalf("published %v", api.events)
			}
		})
	}
}

func TestParseSites(t *testing.T) {
	got := parseSites(" localhost, LOCALHOST:3000\n*.Example.com\r\n\nhttps://app.test/path, app.test,bad host, *., x:, x:ab, [::1]:8080 ")
	want := []string{"localhost", "localhost:3000", "*.example.com", "app.test", "[::1]:8080"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("got %q want %q", got, want)
	}
	if parseSites("  ,\n ") != nil {
		t.Fatalf("blank list must be empty")
	}
	// * is every site; a * inside a pattern other than a leading *. stays invalid.
	if got := parseSites(" * , localhost,*,a*b.test"); strings.Join(got, "|") != "*|localhost" {
		t.Fatalf("got %q want [* localhost]", got)
	}
}

func TestEvalAllSites(t *testing.T) {
	api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, status: model.StatusOnline,
		config: configuration{EvalAllowedSites: "*"}}
	p := newPlugin(api)
	p.ackWait = 50 * time.Millisecond
	w := do(p, botID, "POST", "/v1/commands", evalCommand("return document.title"))
	api.mu.Lock()
	defer api.mu.Unlock()
	if len(api.payloads) == 0 || !strings.HasPrefix(api.events[0], "command>") {
		t.Fatalf("published %v, want the command (answer %d %s)", api.events, w.Code, w.Body)
	}
	if sites, _ := api.payloads[0]["eval_allowed_sites"].([]string); strings.Join(sites, ",") != "*" {
		t.Fatalf("eval_allowed_sites %v, want [*]", api.payloads[0]["eval_allowed_sites"])
	}
}

func evalCommand(code string) string {
	b, _ := json.Marshal(map[string]any{"user_id": personID, "channel_id": channelID, "action": "eval",
		"args": map[string]any{"code": code, "purpose": "Read the title", "world": "isolated"}, "timeout_ms": 3000})
	return string(b)
}

func TestEvalDisabled(t *testing.T) {
	api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, status: model.StatusOnline,
		config: configuration{EvalAllowedSites: " , \n"}}
	p := newPlugin(api)
	w := do(p, botID, "POST", "/v1/commands", evalCommand("return document.title"))
	if w.Code != http.StatusForbidden || !strings.Contains(w.Body.String(), `"error":"eval_disabled"`) || !strings.Contains(w.Body.String(), `"ok":false`) {
		t.Fatalf("got %d %s", w.Code, w.Body)
	}
	if len(api.events) != 0 || len(api.posts) != 0 {
		t.Fatalf("contacted the client or posted: %v %v", api.events, api.posts)
	}
}

func TestEvalArgsChecked(t *testing.T) {
	api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, status: model.StatusOnline,
		config: configuration{EvalAllowedSites: "localhost"}}
	p := newPlugin(api)
	if w := do(p, botID, "POST", "/v1/commands", evalCommand(strings.Repeat("x", maxEvalCode+1))); w.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("large code: %d %s", w.Code, w.Body)
	}
	b, _ := json.Marshal(map[string]any{"user_id": personID, "channel_id": channelID, "action": "eval", "args": map[string]any{"code": "1"}})
	if w := do(p, botID, "POST", "/v1/commands", string(b)); w.Code != http.StatusBadRequest {
		t.Fatalf("no purpose: %d %s", w.Code, w.Body)
	}
	if len(api.events) != 0 {
		t.Fatalf("published %v", api.events)
	}
}

// An eval command carries the allowlist; the result is passed through and a note posted as the bot.
func TestEvalRoundTripAndNote(t *testing.T) {
	notes := false
	for _, tc := range []struct {
		name   string
		config configuration
		result string
		note   string
	}{
		{"once", configuration{EvalAllowedSites: "localhost:3000, *.example.com"},
			`{"ok":true,"value":"Shop","origin":"http://localhost:3000","lines":14,"approval":"once"}`,
			"Ran 14 lines of JavaScript on localhost:3000 — allowed once"},
		{"site", configuration{EvalAllowedSites: "localhost:3000"},
			`{"ok":true,"origin":"https://a.example.com","lines":1,"approval":"site"}`,
			"Ran 1 line of JavaScript on a.example.com — allowed on this site"},
		{"trusted", configuration{EvalAllowedSites: "*"},
			`{"ok":true,"origin":"https://shop.example.org","lines":3,"approval":"trusted"}`,
			""}, // always allowed: no note (vitalik review 2026-12-21)
		{"denied, lines from the code", configuration{EvalAllowedSites: "localhost:3000"},
			`{"ok":false,"error":"denied","origin":"http://localhost:3000","approval":"denied"}`,
			"Asked to run 2 lines of JavaScript on localhost:3000 — not allowed"},
		{"refused", configuration{EvalAllowedSites: "localhost:3000"},
			`{"ok":false,"error":"site_not_allowed","origin":"http://127.0.0.1:8893","lines":2,"approval":"refused"}`,
			"Asked to run 2 lines of JavaScript on 127.0.0.1:8893 — refused, the site is not allowed for scripts"},
		{"no approval, no note", configuration{EvalAllowedSites: "localhost:3000"},
			`{"ok":false,"error":"denied","outcome":"the person did not allow the bot to use their browser"}`, ""},
		{"notes off", configuration{EvalAllowedSites: "localhost:3000", PostEvalNotes: &notes},
			`{"ok":true,"origin":"http://localhost:3000","lines":1,"approval":"once"}`, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, status: model.StatusOnline, config: tc.config}
			p := newPlugin(api)
			api.onEvent = func(event string, data map[string]any) {
				if event != "command" {
					return
				}
				sites, _ := data["eval_allowed_sites"].([]string)
				if want := parseSites(tc.config.EvalAllowedSites); strings.Join(sites, ",") != strings.Join(want, ",") {
					t.Errorf("eval_allowed_sites %v", data["eval_allowed_sites"])
				}
				id := data["id"].(string)
				do(p, personID, "POST", "/v1/commands/"+id+"/ack", "")
				if w := do(p, personID, "POST", "/v1/commands/"+id+"/result", tc.result); w.Code != 204 {
					t.Errorf("result %d %s", w.Code, w.Body)
				}
			}
			w := do(p, botID, "POST", "/v1/commands", evalCommand("const t = document.title;\nreturn t;\n"))
			if w.Code != 200 || w.Body.String() != tc.result {
				t.Fatalf("bot got %d %s", w.Code, w.Body)
			}
			// The bot's call returns once the result is stored; the note is posted right after, in the device's
			// result request (afterResult): wait for it a moment (the check raced it ~1 in 6, rc-1 unit runs).
			if tc.note != "" {
				for i := 0; i < 50; i++ {
					api.mu.Lock()
					n := len(api.posts)
					api.mu.Unlock()
					if n > 0 {
						break
					}
					time.Sleep(10 * time.Millisecond)
				}
			}
			api.mu.Lock()
			defer api.mu.Unlock()
			if tc.note == "" {
				if len(api.posts) != 0 {
					t.Fatalf("posted %q", api.posts[0].Message)
				}
				return
			}
			if len(api.posts) != 1 || api.posts[0].Message != tc.note || api.posts[0].UserId != botID || api.posts[0].ChannelId != channelID {
				t.Fatalf("posts %+v", api.posts)
			}
		})
	}
}

// Other actions never carry the allowlist.
func TestAllowlistOnlyOnEval(t *testing.T) {
	api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, status: model.StatusOnline,
		config: configuration{EvalAllowedSites: "localhost"}}
	p := newPlugin(api)
	api.onEvent = func(event string, data map[string]any) {
		if event != "command" {
			return
		}
		if _, ok := data["eval_allowed_sites"]; ok {
			t.Errorf("navigate carried eval_allowed_sites")
		}
		id := data["id"].(string)
		do(p, personID, "POST", "/v1/commands/"+id+"/result", `{"ok":true}`)
	}
	if w := do(p, botID, "POST", "/v1/commands", command("navigate")); w.Code != 200 {
		t.Fatalf("got %d %s", w.Code, w.Body)
	}
	if len(api.posts) != 0 {
		t.Fatalf("posted a note for navigate")
	}
}

// The eval note in a Russian conversation, and none for a bot the person always allows.
func TestEvalNoteLanguage(t *testing.T) {
	for _, tc := range []struct {
		result, lang, want string
	}{
		{`{"origin":"https://www.ozon.ru","lines":1,"approval":"once"}`, "ru", "JavaScript на www.ozon.ru (1 строка) — разрешено один раз"},
		{`{"origin":"https://a.ru","lines":3,"approval":"site"}`, "ru", "JavaScript на a.ru (3 строки) — разрешено на этом сайте"},
		{`{"origin":"https://a.ru","lines":12,"approval":"denied"}`, "ru", "JavaScript на a.ru (12 строк) — не разрешено"},
		{`{"origin":"https://a.ru","lines":21,"approval":"refused"}`, "ru", "JavaScript на a.ru (21 строка) — отказ: на этом сайте скрипты запрещены"},
		{`{"origin":"https://www.ozon.ru","lines":1,"approval":"trusted"}`, "ru", ""},
		{`{"origin":"https://www.ozon.ru","lines":1,"approval":"trusted"}`, "", ""},
		{`{"origin":"https://a.example","lines":2,"approval":"once"}`, "", "Ran 2 lines of JavaScript on a.example — allowed once"},
	} {
		if got := evalNote(1, json.RawMessage(tc.result), tc.lang); got != tc.want {
			t.Errorf("%s %s: %q, want %q", tc.result, tc.lang, got, tc.want)
		}
	}
}
