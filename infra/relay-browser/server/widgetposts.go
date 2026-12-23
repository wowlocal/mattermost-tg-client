package main

// Telegram-format widgets in chat (docs/relay-telegram-widgets.md §3.1, §3.4–§3.6): a bot posts a widget (an
// ordinary post whose props.relay_widget holds Telegram's widget HTML and its two states), changes its state live,
// and the widget's TelegramWidget.request reaches the bot as an app call of kind widget_query (agentcalls.go: the
// same records, claims and deadlines).
//
//	bot    POST /v2/widgets {channel_id, message, root_id?, html, width?, height?, public_data?, chat_data?,
//	                         allow_queries?, queries?: {mode: ask|chat, instructions?, accept?}}
//	         201 {post_id, update_at, zlib_bytes, warnings}     400 bad_widget · 403 not_bot | not_member
//	bot    POST /v2/widgets/{post_id}/data {public_data?, chat_data?, if_update_at?}   absent = unchanged, "" = cleared
//	         200 {update_at} · 409 stale {update_at} | not_modified · 403 not_author · 404 not_widget · 400 data_too_large
//	device POST /v2/widget-queries?wait=15 {id, post_id, data}  (the person's session)
//	device GET  /v2/widget-queries/{id}?wait=15
//	         200 {id, state: done, result: {result}} | {state: expired, error: timeout|agent_unavailable}
//	         202 {state, remaining_ms} · 403 not_allowed {reason} · 429 rate_limited {retry_after_ms} · 503 agent_unavailable
//	device POST /v2/app-calls {id, app_id, kind: widget_query, widget, data}   an app's Telegram-rendered widget
//
// A query reaches a model only through a handler the bot declared when it posted the widget (wqh:<post_id>, written
// by POST /v2/widgets: a widget posted any other way, or an admin's patch adding relay_widget, never reaches one) or
// in its app's relay.json, and only with data its accept admits.

import (
	"bytes"
	"compress/zlib"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mattermost/mattermost/server/public/model"
	"github.com/mattermost/mattermost/server/public/plugin"
)

const (
	widgetPropKey = "relay_widget"
	// maxWidgetHTML: the raw HTML in the post (props are JSON; Telegram's 4 KB is its compressed bound).
	maxWidgetHTML = 32 << 10
	// telegramZlibLimit: Telegram's server refuses a widget whose HTML compresses (zlib level 9) beyond this.
	telegramZlibLimit = 4096
	maxWidgetAnchor   = 10000
	maxWidgetState    = 1024
	maxWidgetBody     = 256 << 10
	maxQueryData      = 64
	maxInstructions   = 4 << 10
	maxAcceptValues   = 64
	maxAcceptValue    = 64
	maxAcceptRegex    = 256
	maxQueryAnswer    = 1024

	// Telegram's limit per person and bot, and ours per person and widget by handler mode.
	queryBotLimit   = 5
	queryBotWindow  = 5 * time.Second
	queryPostWindow = time.Minute
	// dataLockTTL: the per-post lock around a state write (read, compare, update).
	dataLockTTL = 5 * time.Second
)

// queryPostLimits: queries per person and widget per minute, by the handler's mode.
var queryPostLimits = map[string]int{"ask": 20, "chat": 6}

func widgetHandlerKey(post string) string { return "wqh:" + post }
func widgetLockKey(post string) string    { return "wqlock:" + post }

// viewerID: the person's TelegramWidget.viewer.id, an integer 1…2⁵³−1 (Mattermost ids are strings): the first 8
// bytes of SHA-256(user id), big-endian, mod 2⁵³−1, plus 1. The same in Swift (RelayWidgetProps.viewerId).
func viewerID(userID string) int64 {
	sum := sha256.Sum256([]byte(userID))
	return int64(binary.BigEndian.Uint64(sum[:8])%(1<<53-1) + 1)
}

// zlibSize: the HTML's size compressed with zlib level 9, the measure of Telegram's 4 KB bound. Go's deflate is
// not byte-identical to zlib's, so this is close to, not exactly, what Telegram measures.
func zlibSize(b []byte) int {
	var buf bytes.Buffer
	zw, _ := zlib.NewWriterLevel(&buf, zlib.BestCompression)
	_, _ = zw.Write(b)
	_ = zw.Close()
	return buf.Len()
}

// cleanText: "" when s is valid UTF-8 without NUL, else what is wrong.
func cleanText(s string) string {
	if !utf8.ValidString(s) {
		return "is not valid UTF-8"
	}
	if strings.IndexByte(s, 0) >= 0 {
		return "contains a NUL character"
	}
	return ""
}

// stateProblem: a public_data / chat_data value: at most 1024 bytes of UTF-8, no NUL.
func stateProblem(name, v string) string {
	if len(v) > maxWidgetState {
		return fmt.Sprintf("%s is %d bytes; at most %d bytes", name, len(v), maxWidgetState)
	}
	if p := cleanText(v); p != "" {
		return name + " " + p
	}
	return ""
}

// widgetQueries: how a bot handles a widget's requests (POST /v2/widgets queries, relay.json widgets[].queries,
// and, with Bot and Channel, the stored handler wqh:<post>). Accept is a list of exact values or one anchored
// regex string; absent admits any 1–64 bytes.
type widgetQueries struct {
	Mode         string          `json:"mode"`
	Instructions string          `json:"instructions,omitempty"`
	Accept       json.RawMessage `json:"accept,omitempty"`
	Bot          string          `json:"bot,omitempty"`
	Channel      string          `json:"channel,omitempty"`
}

// parseWidgetQueries checks a queries object; the problem starts with the field after "queries" (".mode must…").
func parseWidgetQueries(raw json.RawMessage) (*widgetQueries, string) {
	var in struct {
		Mode         *string         `json:"mode"`
		Instructions *string         `json:"instructions"`
		Accept       json.RawMessage `json:"accept"`
	}
	if err := json.Unmarshal(raw, &in); err != nil {
		return nil, " must be an object {mode, instructions?, accept?}"
	}
	q := &widgetQueries{}
	if in.Mode == nil || (*in.Mode != "ask" && *in.Mode != "chat") {
		return nil, `.mode must be "ask" or "chat"`
	}
	q.Mode = *in.Mode
	if in.Instructions != nil {
		q.Instructions = *in.Instructions
	}
	if len(q.Instructions) > maxInstructions {
		return nil, fmt.Sprintf(".instructions is %d bytes; at most %d", len(q.Instructions), maxInstructions)
	}
	if p := cleanText(q.Instructions); p != "" {
		return nil, ".instructions " + p
	}
	if q.Mode == "ask" && strings.TrimSpace(q.Instructions) == "" {
		return nil, `.instructions is required for mode "ask" (what the model does with a request)`
	}
	if len(in.Accept) == 0 || string(in.Accept) == "null" {
		return q, ""
	}
	var list []string
	var pattern string
	switch {
	case json.Unmarshal(in.Accept, &list) == nil:
		if len(list) < 1 || len(list) > maxAcceptValues {
			return nil, fmt.Sprintf(".accept lists 1 to %d exact values (got %d)", maxAcceptValues, len(list))
		}
		for i, v := range list {
			if len(v) < 1 || len(v) > maxAcceptValue || cleanText(v) != "" {
				return nil, fmt.Sprintf(".accept[%d] must be 1 to %d bytes of UTF-8 without NUL", i, maxAcceptValue)
			}
		}
		q.Accept, _ = json.Marshal(list)
	case json.Unmarshal(in.Accept, &pattern) == nil:
		if utf8.RuneCountInString(pattern) > maxAcceptRegex {
			return nil, fmt.Sprintf(".accept is a regex of at most %d characters", maxAcceptRegex)
		}
		if !anchored(pattern) {
			return nil, ".accept must be an anchored regex (^…$), e.g. \"^vote:[0-5]$\""
		}
		if _, err := regexp.Compile(pattern); err != nil {
			return nil, ".accept does not compile: " + err.Error()
		}
		q.Accept, _ = json.Marshal(pattern)
	default:
		return nil, ".accept must be a list of exact values or one anchored regex string"
	}
	return q, ""
}

// anchored: the pattern starts with ^ and ends with an unescaped $.
func anchored(pattern string) bool {
	if len(pattern) < 2 || pattern[0] != '^' || pattern[len(pattern)-1] != '$' {
		return false
	}
	slashes := 0
	for i := len(pattern) - 2; i >= 0 && pattern[i] == '\\'; i-- {
		slashes++
	}
	return slashes%2 == 0
}

// accepts: data is one of the exact values, or the regex matches all of it (an alternation never matches part).
func (q *widgetQueries) accepts(data string) bool {
	if len(q.Accept) == 0 || string(q.Accept) == "null" {
		return true
	}
	var list []string
	if json.Unmarshal(q.Accept, &list) == nil {
		for _, v := range list {
			if v == data {
				return true
			}
		}
		return false
	}
	var pattern string
	if json.Unmarshal(q.Accept, &pattern) == nil {
		re, err := regexp.Compile(`\A(?:` + pattern + `)\z`)
		return err == nil && re.MatchString(data)
	}
	return false
}

// public: the handler as the worker sees it (no bot or channel).
func (q *widgetQueries) public() map[string]any {
	out := map[string]any{"mode": q.Mode, "instructions": q.Instructions, "accept": nil}
	if len(q.Accept) > 0 {
		out["accept"] = q.Accept
	}
	return out
}

func (p *Plugin) readWidgetHandler(post string) *widgetQueries {
	raw, err := p.kvGet(widgetHandlerKey(post))
	if err != nil || raw == nil {
		return nil
	}
	var q widgetQueries
	if json.Unmarshal(raw, &q) != nil || q.Mode == "" {
		return nil
	}
	return &q
}

// widgetProp: the post's relay_widget as a fresh map, or nil when it has none.
func widgetProp(post *model.Post) map[string]any {
	v := post.GetProp(widgetPropKey)
	if v == nil {
		return nil
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return nil
	}
	var m map[string]any
	if json.Unmarshal(raw, &m) != nil || m == nil {
		return nil
	}
	return m
}

// stateOf: a state of the widget prop (public_data or chat_data); nil when absent.
func stateOf(prop map[string]any, key string) any {
	if s, ok := prop[key].(string); ok {
		return s
	}
	return nil
}

// MARK: routes

func (p *Plugin) serveWidgetPosts(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v2/widgets" && r.Method == http.MethodPost:
		p.handleCreateWidget(w, r, actor)
	case strings.HasPrefix(path, "/v2/widgets/"):
		id, verb, _ := strings.Cut(strings.TrimPrefix(path, "/v2/widgets/"), "/")
		if verb == "data" && r.Method == http.MethodPost {
			p.handleWidgetData(w, r, actor, id)
			return
		}
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

func (p *Plugin) serveWidgetQueries(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v2/widget-queries" && r.Method == http.MethodPost:
		p.handleCreateWidgetQuery(w, r, actor)
	case strings.HasPrefix(path, "/v2/widget-queries/") && r.Method == http.MethodGet:
		p.handleGetWidgetQuery(w, r, actor, strings.TrimPrefix(path, "/v2/widget-queries/"))
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

// MARK: posting

// anchorValue: width or height, a whole number 0…10000 (0 = auto); absent is 0.
func anchorValue(name string, raw json.RawMessage) (int, string) {
	if len(raw) == 0 || string(raw) == "null" {
		return 0, ""
	}
	n, err := strconv.Atoi(string(raw))
	if err != nil || n < 0 || n > maxWidgetAnchor {
		return 0, fmt.Sprintf("%s must be a whole number of CSS px from 0 (auto) to %d", name, maxWidgetAnchor)
	}
	return n, ""
}

// POST /v2/widgets (a bot in the channel): posts a widget as the bot and keeps its request handler.
func (p *Plugin) handleCreateWidget(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		ChannelID    string          `json:"channel_id"`
		CaptionAbove bool            `json:"caption_above"`
		Message      string          `json:"message"`
		RootID       string          `json:"root_id"`
		HTML         string          `json:"html"`
		Width        json.RawMessage `json:"width"`
		Height       json.RawMessage `json:"height"`
		PublicData   *string         `json:"public_data"`
		ChatData     *string         `json:"chat_data"`
		AllowQueries bool            `json:"allow_queries"`
		Queries      json.RawMessage `json:"queries"`
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxWidgetBody))
	if err != nil {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("the request is at most %d KB", maxWidgetBody>>10))
		return
	}
	if err := json.Unmarshal(body, &in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body: "+err.Error())
		return
	}
	if !model.IsValidId(in.ChannelID) {
		fail(w, http.StatusBadRequest, "bad_request", "channel_id is required")
		return
	}
	caller, appErr := p.API.GetUser(actor)
	if appErr != nil || caller == nil || caller.DeleteAt != 0 || !caller.IsBot {
		fail(w, http.StatusForbidden, "not_bot", "only bot accounts post widgets")
		return
	}
	if !p.config().widgetBotAllowed(caller) {
		fail(w, http.StatusForbidden, "bot_not_allowed", "this bot is not in the server's widget bots (WidgetBots)")
		return
	}
	if !p.membersOf(in.ChannelID, actor) {
		fail(w, http.StatusForbidden, "not_member", "the bot is not a member of channel_id")
		return
	}
	bad := func(detail string) { fail(w, http.StatusBadRequest, "bad_widget", detail) }
	caption := strings.TrimSpace(in.Message)
	switch {
	case caption == "":
		bad("message (the caption: the text under the widget, the chat list's preview) is required")
		return
	case in.RootID != "" && !model.IsValidId(in.RootID):
		bad("root_id must be a post id")
		return
	case in.HTML == "":
		bad("html is required")
		return
	case len(in.HTML) > maxWidgetHTML:
		bad(fmt.Sprintf("html is %d bytes; at most %d", len(in.HTML), maxWidgetHTML))
		return
	case cleanText(in.HTML) != "":
		bad("html " + cleanText(in.HTML))
		return
	}
	width, problem := anchorValue("width", in.Width)
	if problem != "" {
		bad(problem)
		return
	}
	height, problem := anchorValue("height", in.Height)
	if problem != "" {
		bad(problem)
		return
	}
	prop := map[string]any{"v": 1, "html": in.HTML, "width": width, "height": height, "allow_queries": in.AllowQueries}
	if in.CaptionAbove {
		prop["caption_above"] = true
	}
	for _, st := range []struct {
		key string
		v   *string
	}{{"public_data", in.PublicData}, {"chat_data", in.ChatData}} {
		if st.v == nil || *st.v == "" {
			continue
		}
		if problem := stateProblem(st.key, *st.v); problem != "" {
			bad(problem)
			return
		}
		prop[st.key] = *st.v
	}
	var handler *widgetQueries
	if len(in.Queries) > 0 && string(in.Queries) != "null" {
		if handler, problem = parseWidgetQueries(in.Queries); problem != "" {
			bad("queries" + problem)
			return
		}
	} else if in.AllowQueries {
		bad("queries ({mode: \"ask\"|\"chat\", instructions?, accept?}) is required when allow_queries is true")
		return
	}
	zbytes := zlibSize([]byte(in.HTML))
	warnings := []string{}
	if zbytes > telegramZlibLimit {
		warnings = append(warnings, fmt.Sprintf("Telegram would refuse this widget (%d bytes compressed, limit %d)", zbytes, telegramZlibLimit))
	}
	if handler != nil && !in.AllowQueries {
		warnings = append(warnings, "queries is kept, but allow_queries is false: the widget's requests are refused")
	}
	post := &model.Post{UserId: actor, ChannelId: in.ChannelID, RootId: in.RootID, Message: in.Message}
	post.AddProp(widgetPropKey, prop)
	created, appErr := p.API.CreatePost(post)
	if appErr != nil || created == nil {
		status, detail := http.StatusInternalServerError, "the post could not be created"
		if appErr != nil {
			detail += ": " + appErr.Error()
			if appErr.StatusCode >= 400 && appErr.StatusCode < 500 {
				status = appErr.StatusCode
			}
		}
		fail(w, status, "post_failed", detail)
		return
	}
	if handler != nil {
		handler.Bot, handler.Channel = actor, created.ChannelId
		value, _ := json.Marshal(handler)
		if _, err := p.kvSet(widgetHandlerKey(created.Id), nil, value, 0); err != nil {
			// A widget whose handler is lost would refuse every request: take the post back.
			_ = p.API.DeletePost(created.Id)
			fail(w, http.StatusServiceUnavailable, "store_failed", "the widget's handler could not be stored")
			return
		}
	}
	writeJSON(w, http.StatusCreated, map[string]any{"ok": true, "post_id": created.Id, "channel_id": created.ChannelId,
		"update_at": created.UpdateAt, "zlib_bytes": zbytes, "warnings": warnings})
}

// MARK: live state

// lockWidget takes the post's state lock (a KV key set only when absent), waiting up to 3 s; release gives it back.
func (p *Plugin) lockWidget(post string) (release func(), ok bool) {
	token := []byte(model.NewId())
	end := time.Now().Add(3 * time.Second)
	for {
		got, err := p.kvSet(widgetLockKey(post), nil, token, dataLockTTL)
		if err != nil {
			return nil, false
		}
		if got {
			return func() { _, _ = p.kvSet(widgetLockKey(post), token, nil, 0) }, true
		}
		if time.Now().After(end) {
			return nil, false
		}
		time.Sleep(15 * time.Millisecond)
	}
}

// POST /v2/widgets/{post_id}/data (the post's author): changes public_data / chat_data in the post's props. Only
// the props change (never the message), so Mattermost keeps edit_at and every client gets post_edited.
func (p *Plugin) handleWidgetData(w http.ResponseWriter, r *http.Request, actor, postID string) {
	var in struct {
		PublicData *string `json:"public_data"`
		ChatData   *string `json:"chat_data"`
		IfUpdateAt *int64  `json:"if_update_at"`
		// Queries replaces the handler the bot declared (a poll that gained an option accepts its vote): the
		// same rules as at posting; the widget must allow queries.
		Queries json.RawMessage `json:"queries"`
	}
	if !model.IsValidId(postID) {
		fail(w, http.StatusNotFound, "not_widget", "no such widget post")
		return
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body ({public_data?, chat_data?, if_update_at?, queries?})")
		return
	}
	for _, st := range []struct {
		key string
		v   *string
	}{{"public_data", in.PublicData}, {"chat_data", in.ChatData}} {
		if st.v == nil {
			continue
		}
		if len(*st.v) > maxWidgetState {
			fail(w, http.StatusBadRequest, "data_too_large", fmt.Sprintf("%s is %d bytes; at most %d", st.key, len(*st.v), maxWidgetState))
			return
		}
		if problem := cleanText(*st.v); problem != "" {
			fail(w, http.StatusBadRequest, "data_too_large", st.key+" "+problem)
			return
		}
	}
	var handler *widgetQueries
	if len(in.Queries) > 0 && string(in.Queries) != "null" {
		parsed, problem := parseWidgetQueries(in.Queries)
		if problem != "" {
			fail(w, http.StatusBadRequest, "bad_widget", "queries"+problem)
			return
		}
		handler = parsed
	}
	release, ok := p.lockWidget(postID)
	if !ok {
		fail(w, http.StatusServiceUnavailable, "busy", "another change of this widget is still running; try again")
		return
	}
	defer release()
	post, appErr := p.API.GetPost(postID)
	if appErr != nil || post == nil || post.DeleteAt != 0 {
		fail(w, http.StatusNotFound, "not_widget", "no such widget post")
		return
	}
	if post.UserId != actor {
		fail(w, http.StatusForbidden, "not_author", "only the bot that posted the widget changes its state")
		return
	}
	prop := widgetProp(post)
	if prop == nil {
		fail(w, http.StatusNotFound, "not_widget", "the post has no relay_widget")
		return
	}
	if in.IfUpdateAt != nil && *in.IfUpdateAt != post.UpdateAt {
		writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "stale", "update_at": post.UpdateAt,
			"detail": "the widget changed since if_update_at; read its state again"})
		return
	}
	handlerChanged := false
	var handlerBefore, handlerAfter []byte
	if handler != nil {
		if allow, _ := prop["allow_queries"].(bool); !allow {
			fail(w, http.StatusBadRequest, "bad_widget", "queries: this widget was posted without allow_queries")
			return
		}
		handler.Bot, handler.Channel = actor, post.ChannelId
		value, _ := json.Marshal(handler)
		previous, err := p.kvGet(widgetHandlerKey(postID))
		if err != nil {
			fail(w, http.StatusServiceUnavailable, "store_failed", "the widget's handler could not be read")
			return
		}
		if string(previous) != string(value) {
			// Compare-and-set over the record read (the widget's lock is held; nil: there was none).
			if stored, err := p.kvSet(widgetHandlerKey(postID), previous, value, 0); err != nil || !stored {
				fail(w, http.StatusServiceUnavailable, "store_failed", "the widget's handler could not be stored")
				return
			}
			handlerChanged, handlerBefore, handlerAfter = true, previous, value
		}
	}
	// A state write that fails after the handler changed puts the old handler back (nothing changed, as answered).
	rollbackHandler := func() {
		if handlerChanged {
			_, _ = p.kvSet(widgetHandlerKey(postID), handlerAfter, handlerBefore, 0)
		}
	}
	changed := false
	for _, st := range []struct {
		key string
		v   *string
	}{{"public_data", in.PublicData}, {"chat_data", in.ChatData}} {
		if st.v == nil {
			continue
		}
		old, had := prop[st.key].(string)
		switch {
		case *st.v == "" && had:
			delete(prop, st.key)
			changed = true
		case *st.v != "" && (!had || old != *st.v):
			prop[st.key] = *st.v
			changed = true
		}
	}
	if !changed {
		if handlerChanged {
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "post_id": postID, "update_at": post.UpdateAt, "handler_updated": true})
			return
		}
		writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "not_modified", "update_at": post.UpdateAt,
			"detail": "the state is already this"})
		return
	}
	next := post.Clone()
	next.AddProp(widgetPropKey, prop)
	updated, appErr := p.API.UpdatePost(next)
	if appErr != nil || updated == nil {
		detail := "the post could not be updated"
		if appErr != nil {
			detail += ": " + appErr.Error()
		}
		rollbackHandler()
		fail(w, http.StatusInternalServerError, "update_failed", detail)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "post_id": postID, "update_at": updated.UpdateAt, "handler_updated": handlerChanged})
}

// MARK: queries

// widgetQueryTarget: what a widget query asks, checked by its route (a widget post, or an app's widget).
type widgetQueryTarget struct {
	bot, channel     string
	post, app, which string
	handler          *widgetQueries
	// limitKey: the per-person-and-widget budget's key; widget: the state the worker gets.
	limitKey string
	widget   map[string]any
}

func (p *Plugin) logWidgetQuery(post, app, widget, user, bot string, dataLen int, outcome string) {
	args := []any{"user", user, "bot", bot, "outcome", outcome}
	if post != "" {
		args = append(args, "post", post)
	}
	if app != "" {
		args = append(args, "app", app, "widget", widget)
	}
	if dataLen >= 0 {
		args = append(args, "data_len", dataLen)
	}
	p.API.LogInfo("relay browser: widget query", args...)
}

func notAllowed(w http.ResponseWriter, reason, detail string) {
	writeJSON(w, http.StatusForbidden, map[string]any{"ok": false, "error": "not_allowed", "reason": reason, "detail": detail})
}

// slidingLimited counts one request against limit per window under key (a list of times, by compare-and-set);
// true and how long until one leaves the window when the budget is spent.
func (p *Plugin) slidingLimited(key string, limit int, window time.Duration) (bool, int64) {
	win := window.Milliseconds()
	for range 20 {
		now := p.clock().UnixMilli()
		raw, err := p.kvGet(key)
		if err != nil {
			return false, 0
		}
		var stamps []int64
		if raw != nil {
			_ = json.Unmarshal(raw, &stamps)
		}
		kept := []int64{}
		oldest := int64(0)
		for _, t := range stamps {
			if now-t < win {
				kept = append(kept, t)
				if oldest == 0 || t < oldest {
					oldest = t
				}
			}
		}
		if len(kept) >= limit {
			return true, max(1, oldest+win-now)
		}
		value, _ := json.Marshal(append(kept, now))
		ok, err := p.kvSet(key, raw, value, window+time.Minute)
		if err != nil || ok {
			return false, 0
		}
	}
	return false, 0
}

func chatTypeOf(t model.ChannelType) string {
	switch t {
	case model.ChannelTypeDirect:
		return "private"
	case model.ChannelTypeGroup:
		return "group"
	default:
		return "supergroup"
	}
}

// startWidgetQuery checks the request's data against the handler, the worker's presence and the budgets, then
// stores it as a widget_query call and answers as GET /v2/widget-queries/{id} does.
func (p *Plugin) startWidgetQuery(w http.ResponseWriter, r *http.Request, actor, id, data string, t *widgetQueryTarget) {
	refuse := func(outcome string, write func()) {
		p.logWidgetQuery(t.post, t.app, t.which, actor, t.bot, len(data), outcome)
		write()
	}
	if len(data) < 1 || len(data) > maxQueryData || cleanText(data) != "" {
		refuse("refused:bad_data", func() {
			notAllowed(w, "bad_data", fmt.Sprintf("data is 1 to %d bytes of UTF-8 without NUL (got %d bytes)", maxQueryData, len(data)))
		})
		return
	}
	if !t.handler.accepts(data) {
		refuse("refused:not_accepted", func() {
			notAllowed(w, "not_accepted", "the widget's handler does not accept this data (its accept)")
		})
		return
	}
	channel, appErr := p.API.GetChannel(t.channel)
	if appErr != nil || channel == nil {
		refuse("refused:no_channel", func() { notAllowed(w, "no_channel", "the widget's channel is unavailable") })
		return
	}
	if online, ago := p.agentLastSeen(t.bot); !online {
		refuse("agent_unavailable", func() {
			writeJSON(w, http.StatusServiceUnavailable, map[string]any{"ok": false, "error": "agent_unavailable",
				"detail": "the bot's Hermes is not reachable (its Mac may be off or asleep, or its worker is off)", "last_poll_ms_ago": ago})
		})
		return
	}
	limited, retry := p.slidingLimited("wqrate:pb:"+actor+":"+t.bot, queryBotLimit, queryBotWindow)
	if !limited {
		limited, retry = p.slidingLimited(t.limitKey, queryPostLimits[t.handler.Mode], queryPostWindow)
	}
	if limited {
		refuse("rate_limited", func() {
			writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited",
				"detail": "too many requests to this bot or widget", "retry_after_ms": retry})
		})
		return
	}
	person, _ := p.API.GetUser(actor)
	username := ""
	if person != nil {
		username = person.Username
	}
	payload := map[string]any{
		"kind": kindWidgetQuery, "channel_id": t.channel, "channel_type": string(channel.Type), "chat_type": chatTypeOf(channel.Type),
		"from": map[string]any{"id": actor, "tg_id": viewerID(actor), "username": username},
		"data": data, "widget": t.widget, "handler": t.handler.public(),
	}
	if t.post != "" {
		payload["post_id"] = t.post
	} else {
		payload["app_id"], payload["widget_id"] = t.app, t.which
	}
	now := p.clock()
	timeout := callTimeouts[kindWidgetQuery][0]
	rec := &appCallRecord{
		ID: id, State: callPending, Kind: kindWidgetQuery, App: t.app, Bot: t.bot, User: actor, Channel: t.channel,
		Name: t.handler.Mode, Post: t.post, Widget: t.which, Created: now.UnixMilli(), Deadline: now.Add(timeout).UnixMilli(),
	}
	rec.ClaimBy = now.Add(min(p.claimWindow(), timeout)).UnixMilli()
	stored, err := p.enqueueCall(rec, payload)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the request could not be stored")
		return
	}
	if stored {
		p.logWidgetQuery(t.post, t.app, t.which, actor, t.bot, len(data), "queued")
	}
	got, result := p.awaitCall(r.Context(), id, p.waitParam(r, p.longestWait()))
	if !sameCallScope(rec, got) {
		fail(w, http.StatusNotFound, "not_found", "request unknown or expired")
		return
	}
	p.callView(w, got, result, !stored)
}

// POST /v2/widget-queries?wait= (the person's device): a widget post's TelegramWidget.request; the same id again
// answers the request's state and never runs it twice.
func (p *Plugin) handleCreateWidgetQuery(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		ID     string `json:"id"`
		PostID string `json:"post_id"`
		Data   string `json:"data"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8<<10)).Decode(&in); err != nil || !validID(in.ID) || !model.IsValidId(in.PostID) {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON body with id (a UUID minted for this request), post_id and data is required")
		return
	}
	if p.answerExistingQuery(w, r, actor, in.ID) {
		return
	}
	bot := ""
	log := func(outcome string) { p.logWidgetQuery(in.PostID, "", "", actor, bot, len(in.Data), outcome) }
	if !p.config().widgetsEnabled() {
		log("refused:widgets_disabled")
		notAllowed(w, "widgets_disabled", "widgets are turned off on this server")
		return
	}
	post, appErr := p.API.GetPost(in.PostID)
	if appErr != nil || post == nil || post.DeleteAt != 0 {
		log("refused:no_post")
		notAllowed(w, "no_post", "no such post")
		return
	}
	bot = post.UserId
	if !p.membersOf(post.ChannelId, actor) {
		log("refused:not_member")
		notAllowed(w, "not_member", "you are not a member of the widget's channel")
		return
	}
	prop := widgetProp(post)
	if prop == nil {
		log("refused:not_widget")
		notAllowed(w, "not_widget", "the post is not a widget")
		return
	}
	if allow, _ := prop["allow_queries"].(bool); !allow {
		log("refused:queries_off")
		notAllowed(w, "queries_off", "the widget does not take requests (allow_queries is off)")
		return
	}
	author, appErr := p.API.GetUser(post.UserId)
	if appErr != nil || author == nil || author.DeleteAt != 0 || !author.IsBot {
		log("refused:author_not_bot")
		notAllowed(w, "author_not_bot", "only a bot's widget sends requests")
		return
	}
	if !p.config().widgetBotAllowed(author) {
		log("refused:bot_not_allowed")
		notAllowed(w, "bot_not_allowed", "the widget's bot is not in the server's widget bots")
		return
	}
	handler := p.readWidgetHandler(post.Id)
	if handler == nil || handler.Bot != post.UserId {
		log("refused:no_handler")
		notAllowed(w, "no_handler", "the bot declared no handler for this widget's requests")
		return
	}
	p.startWidgetQuery(w, r, actor, in.ID, in.Data, &widgetQueryTarget{
		bot: post.UserId, channel: post.ChannelId, post: post.Id, handler: handler,
		limitKey: "wqrate:pp:" + actor + ":" + post.Id,
		// root_id: the thread the widget is in (the bot continues a tap there); "" in the chat itself.
		widget: map[string]any{"public_data": stateOf(prop, "public_data"), "chat_data": stateOf(prop, "chat_data"), "caption_above": prop["caption_above"] == true,
			"update_at": post.UpdateAt, "caption": post.Message, "root_id": post.RootId},
	})
}

// answerExistingQuery: when a call with this id exists, answers its state (the person's own widget query) or
// 409 id_in_use, and returns true.
func (p *Plugin) answerExistingQuery(w http.ResponseWriter, r *http.Request, actor, id string) bool {
	existing, err := p.settleCall(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the request store could not be read")
		return true
	}
	if existing == nil {
		return false
	}
	if existing.User != actor || existing.Kind != kindWidgetQuery {
		fail(w, http.StatusConflict, "id_in_use", "another request has this id")
		return true
	}
	rec, result := p.awaitCall(r.Context(), id, p.waitParam(r, p.longestWait()))
	if !sameCallScope(existing, rec) {
		fail(w, http.StatusNotFound, "not_found", "request unknown or expired")
		return true
	}
	p.callView(w, rec, result, true)
	return true
}

// GET /v2/widget-queries/{id}?wait= (the person who asked, or the bot): the request's state.
func (p *Plugin) handleGetWidgetQuery(w http.ResponseWriter, r *http.Request, actor, id string) {
	rec, _, err := p.readCall(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the request store could not be read")
		return
	}
	if rec == nil || rec.Kind != kindWidgetQuery || (rec.User != actor && rec.Bot != actor) {
		fail(w, http.StatusNotFound, "not_found", "request unknown or expired")
		return
	}
	got, result := p.awaitCall(r.Context(), id, p.waitParam(r, 0))
	if !sameCallScope(rec, got) {
		fail(w, http.StatusNotFound, "not_found", "request unknown or expired")
		return
	}
	p.callView(w, got, result, false)
}

// createAppWidgetQuery: POST /v2/app-calls {kind: widget_query, app_id, widget, data} from the app's person: a
// Telegram-rendered app widget's request, handled by the widget's queries in the head version's relay.json.
func (p *Plugin) createAppWidgetQuery(w http.ResponseWriter, r *http.Request, actor string, app *appRecord, in appCallInput) {
	log := func(outcome string) { p.logWidgetQuery("", app.ID, in.Widget, actor, app.Bot, -1, outcome) }
	if !p.config().widgetsEnabled() {
		log("refused:widgets_disabled")
		notAllowed(w, "widgets_disabled", "widgets are turned off on this server")
		return
	}
	var data string
	if json.Unmarshal(in.Data, &data) != nil {
		log("refused:bad_data")
		notAllowed(w, "bad_data", "data is the request's string (1 to 64 bytes)")
		return
	}
	var widget *widgetInfo
	if head := app.version("head"); head != nil {
		for i := range head.Widgets {
			if head.Widgets[i].ID == in.Widget {
				widget = &head.Widgets[i]
			}
		}
	}
	if widget == nil || widget.TgEntry == "" {
		log("refused:not_widget")
		notAllowed(w, "not_widget", "the app's head version has no Telegram-format widget (tg_entry) with this id")
		return
	}
	if bot, appErr := p.API.GetUser(app.Bot); appErr != nil || !p.config().widgetBotAllowed(bot) {
		log("refused:bot_not_allowed")
		notAllowed(w, "bot_not_allowed", "the app's bot is not in the server's widget bots")
		return
	}
	if widget.Queries == nil {
		log("refused:no_handler")
		notAllowed(w, "no_handler", "the widget declares no queries handler in relay.json")
		return
	}
	state := map[string]any{"public_data": nil}
	if widget.Data != "" {
		state["data_key"] = widget.Data
		state["updated_at"] = int64(0)
		if d, _, err := p.readData(app.ID); err == nil {
			if item, ok := d.Items[widget.Data]; ok {
				// The worker writes the key back with ?if_updated=<this> (compare-and-set; two queued taps both count).
				state["updated_at"] = item.Updated
				if len(item.Value) <= maxWidgetState {
					state["public_data"] = string(item.Value)
				} else {
					state["public_data_too_large"] = len(item.Value)
				}
			}
		}
	}
	p.startWidgetQuery(w, r, actor, in.ID, data, &widgetQueryTarget{
		bot: app.Bot, channel: app.Channel, app: app.ID, which: widget.ID, handler: widget.Queries,
		limitKey: "wqrate:pw:" + actor + ":" + app.ID + "/" + widget.ID, widget: state,
	})
}

// widgetQueryAnswer: the result a worker posted for a widget query, as stored: {result: string|null} when it is
// one (≤ 1024 bytes of UTF-8, no NUL), the worker's own failure as agent_error, anything else invalid_answer (and
// why).
func widgetQueryAnswer(obj map[string]any) ([]byte, string) {
	value, has := obj["result"]
	if !has {
		if code, _ := obj["error"].(string); code != "" {
			detail, _ := obj["detail"].(string)
			out, _ := json.Marshal(map[string]any{"ok": false, "error": "agent_error", "detail": trimRunes(code+": "+detail, 300)})
			return out, ""
		}
	}
	problem := ""
	switch v := value.(type) {
	case nil:
		if !has {
			problem = "a widget query's answer is {result: string|null}"
		}
	case string:
		if len(v) > maxQueryAnswer {
			problem = fmt.Sprintf("result is %d bytes; at most %d", len(v), maxQueryAnswer)
		} else if p := cleanText(v); p != "" {
			problem = "result " + p
		}
	default:
		problem = "result must be a string or null"
	}
	if problem != "" {
		out, _ := json.Marshal(map[string]any{"ok": false, "error": "invalid_answer", "detail": problem})
		return out, problem
	}
	out, _ := json.Marshal(map[string]any{"result": value})
	return out, ""
}

// widgetQueryView: the device's answer about a widget query: 200 when it ended, 202 while it runs.
func (p *Plugin) widgetQueryView(w http.ResponseWriter, rec *appCallRecord, result json.RawMessage, duplicate bool) {
	body := map[string]any{"id": rec.ID, "state": rec.State, "kind": rec.Kind}
	if duplicate {
		body["duplicate"] = true
	}
	status := http.StatusOK
	switch rec.State {
	case callDone:
		var answer map[string]any
		_ = json.Unmarshal(result, &answer)
		if code, _ := answer["error"].(string); code != "" {
			body["ok"], body["error"], body["detail"] = false, code, answer["detail"]
		} else {
			body["ok"], body["result"] = true, map[string]any{"result": answer["result"]}
		}
	case callExpired:
		body["ok"], body["reason"] = false, rec.Reason
		if rec.Reason == callReasonNoWorker {
			body["error"], body["detail"] = "agent_unavailable", "the bot's Hermes did not pick the request up"
		} else {
			body["error"], body["detail"] = "timeout", "the bot did not answer in time"
		}
	case callCancelled:
		body["ok"], body["error"] = false, "cancelled"
	default:
		status = http.StatusAccepted
		body["claimed"] = rec.State == callClaimed
		body["remaining_ms"] = max(0, rec.Deadline-p.clock().UnixMilli())
	}
	writeJSON(w, status, body)
}

// MessageHasBeenDeleted: a deleted widget post's handler record (wqh:<post>) goes with it.
func (p *Plugin) MessageHasBeenDeleted(_ *plugin.Context, post *model.Post) {
	if post == nil || widgetProp(post) == nil {
		return
	}
	_ = p.API.KVDelete(widgetHandlerKey(post.Id))
}
