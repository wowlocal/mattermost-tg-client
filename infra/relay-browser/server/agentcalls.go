package main

// Apps talking to their bot (docs/relay-agent-browser.md, "relay.agent"): contract v2 in the other direction.
//
// A bot app on the person's phone calls its bot: one of the bot's tools (relay.agent.call), one model completion
// (ask), the bot's tool list (tools), or a fire-and-forget event that wakes the bot in the chat (tell). The device
// posts the call with the person's session; the plugin stores it as a small KV record (acall:<id>, changed only by
// compare-and-set, its request in acreq:<id> and its result in the write-once acres:<id>) and lists it in the bot's
// pending index (acidx:<bot>: the KV store cannot list by prefix). A worker thread in the bot's Hermes long-polls
// GET /v2/app-calls/next with the bot token, claims calls (exactly one poller gets each: compare-and-set), runs
// them and posts the result; the device's request learns it. No request waits longer than about 20 s.
//
//	pending ──claim──▶ claimed ──result──▶ done
//	   ├── no claim in 10 s (not tell) ──▶ expired (no_worker → agent_unavailable)
//	   ├── deadline ──▶ expired (timeout)              claimed ── deadline, no result ──▶ expired (timeout)
//	   └── cancel (the page went away) ──▶ cancelled
//
// Every poll stamps the bot's poller record (acpoll:<bot>), so a call while no worker polls (the Mac is off,
// Hermes is down, the worker is disabled) is refused at once with agent_unavailable instead of waiting. A tell is
// kept for 24 h instead: the bot gets it when its worker polls again.
//
//	device POST /v2/app-calls?wait=20 {id, app_id, kind, name?, args?, text?, data?, schema?, into?, timeout_ms?}
//	device GET  /v2/app-calls/{id}?wait=20          200 ended | 202 still running
//	device POST /v2/app-calls/{id}/cancel           a pending call never runs
//	device GET  /v2/app-calls/status?app_id=        {agent: online|offline, last_poll_ms_ago, bot…}
//	bot    GET  /v2/app-calls/next?wait=20&max=4&worker=<id>   {calls: [...]}, each claimed by this worker
//	bot    POST /v2/app-calls/{id}/result?worker=<id>          the result, write-once
//	bot    DELETE /v2/app-calls/poller?worker=<id>             the worker stops (an unload): offline at once
//
// `into` (call, ask): an ok result's value is also written to the app's data under that key (app_changed, the
// page's relay:data), even when the page that asked is gone.
//
// Presence wake: a bot whose browser command found no Relay client registers a wake (POST /v2/wakes); the
// person's next pull (foreground, WebSocket hello, launch: POST /v2/presence) settles it, and the bot's watcher
// (GET /v2/wakes/{id}?wait=20) tells its chat session that Relay is open again.
//
// widget_query (widgetposts.go): a Telegram-format widget's TelegramWidget.request, from a widget post in chat
// (POST /v2/widget-queries) or an app's Telegram-rendered widget (POST /v2/app-calls kind widget_query), is a call
// of this kind on the same records, claims and deadlines; its answer is {result: string|null}.

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	callPending   = "pending"
	callClaimed   = "claimed"
	callDone      = "done"
	callExpired   = "expired"
	callCancelled = "cancelled"

	callReasonNoWorker = "no_worker"

	kindTools = "tools"
	kindCall  = "call"
	kindAsk   = "ask"
	kindTell  = "tell"
	// kindWidgetQuery: a Telegram-format widget's request (widgetposts.go).
	kindWidgetQuery = "widget_query"

	// pollerFresh: a worker counts as polling this long after its last poll began or ended.
	pollerFresh = 30 * time.Second
	// callClaimWindow: a call (not a tell) no worker claimed within this ends agent_unavailable.
	callClaimWindow = 10 * time.Second
	tellTTL         = 24 * time.Hour
	callGrace       = 10 * time.Minute
	maxCallBody     = 600 << 10
	maxCallResult   = 2 << 20
	maxCallText     = 16 << 10
	maxCallSchema   = 32 << 10
	maxIndexIDs     = 1000
	wakeTTL         = 24 * time.Hour
)

// callTimeouts: the default and the longest time a kind may take, from the device's request to the result.
var callTimeouts = map[string][2]time.Duration{
	kindTools: {20 * time.Second, 60 * time.Second},
	kindCall:  {60 * time.Second, 600 * time.Second},
	kindAsk:   {60 * time.Second, 180 * time.Second},
	kindTell:  {tellTTL, tellTTL},
	// Telegram's TIMEOUT for TelegramWidget.request.
	kindWidgetQuery: {15 * time.Second, 15 * time.Second},
}

// appCallLimits: calls per minute per app (call and tools share one budget).
var appCallLimits = map[string]int{kindCall: 60, kindAsk: 20, kindTell: 120, featureDialogFeedback: 10}

type appCallRecord struct {
	ID      string `json:"id"`
	State   string `json:"state"`
	Kind    string `json:"kind"`
	App     string `json:"app"`
	Bot     string `json:"bot"`
	User    string `json:"user"`
	Channel string `json:"channel"`
	// Name: the tool (call, tools) or the event (tell).
	Name string `json:"name,omitempty"`
	Into string `json:"into,omitempty"`
	// Created, ClaimBy, Deadline, Claimed, Ended: Unix ms on the server's clock.
	Created  int64  `json:"created"`
	ClaimBy  int64  `json:"claim_by"`
	Deadline int64  `json:"deadline"`
	Claimed  int64  `json:"claimed,omitempty"`
	Ended    int64  `json:"ended,omitempty"`
	Worker   string `json:"worker,omitempty"`
	Reason   string `json:"reason,omitempty"`
	// IntoError: why the result could not be written to the app's data (the result itself is kept).
	IntoWritten bool   `json:"into_written,omitempty"`
	IntoError   string `json:"into_error,omitempty"`
	// Post (a widget post's query) or Widget (an app widget's query, with App): what a widget_query came from.
	Post   string `json:"post,omitempty"`
	Widget string `json:"widget,omitempty"`
}

func (r *appCallRecord) terminal() bool {
	return r.State == callDone || r.State == callExpired || r.State == callCancelled
}

func callKey(id string) string        { return "acall:" + id }
func callRequestKey(id string) string { return "acreq:" + id }
func callResultKey(id string) string  { return "acres:" + id }
func callIndexKey(bot string) string  { return "acidx:" + bot }
func pollKey(bot string) string       { return "acpoll:" + bot }
func pollWakeKey(bot string) string   { return "acpollwake:" + bot }
func wakeKey(id string) string        { return "wake:" + id }
func wakeIndexKey(user string) string { return "wakeidx:" + user }

func validToolName(s string, limit int) bool {
	if s == "" || len(s) > limit {
		return false
	}
	for _, c := range s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-' || c == '.' || c == ':') {
			return false
		}
	}
	return true
}

// MARK: records

func (p *Plugin) readCall(id string) (*appCallRecord, []byte, error) {
	raw, err := p.kvGet(callKey(id))
	if err != nil || raw == nil {
		return nil, nil, err
	}
	var r appCallRecord
	if err := json.Unmarshal(raw, &r); err != nil {
		return nil, nil, err
	}
	return &r, raw, nil
}

func (p *Plugin) callTTL(r *appCallRecord) time.Duration {
	// The device reads its private notes within the request deadline. Retain
	// them only for the short re-poll interval after a disconnected request.
	if r.Kind == kindAgentSettings && r.Name == "memory" {
		return max(time.Minute, time.Until(time.UnixMilli(r.Deadline))+time.Minute)
	}
	return max(time.Minute, time.Until(time.UnixMilli(r.Deadline))+callGrace)
}

// updateCall changes the record by compare-and-set, again on a race; change returns false to leave it. It returns
// the record as it is afterwards and whether this call changed it.
func (p *Plugin) updateCall(id string, change func(r *appCallRecord) bool) (*appCallRecord, bool, error) {
	for range 20 {
		r, raw, err := p.readCall(id)
		if err != nil || r == nil {
			return nil, false, err
		}
		next := *r
		if !change(&next) {
			return r, false, nil
		}
		value, err := json.Marshal(next)
		if err != nil {
			return nil, false, err
		}
		ok, err := p.kvSet(callKey(id), raw, value, p.callTTL(&next))
		if err != nil {
			return nil, false, err
		}
		if ok {
			return &next, true, nil
		}
	}
	return nil, false, errContention
}

// updateIDList changes a list of ids kept under key (an index) by compare-and-set.
func (p *Plugin) updateIDList(key string, ttl time.Duration, change func(ids []string) []string) error {
	for range 20 {
		raw, err := p.kvGet(key)
		if err != nil {
			return err
		}
		var ids []string
		if raw != nil {
			_ = json.Unmarshal(raw, &ids)
		}
		next := change(append([]string(nil), ids...))
		if len(next) > maxIndexIDs {
			next = next[len(next)-maxIndexIDs:]
		}
		value, _ := json.Marshal(next)
		if raw != nil && string(raw) == string(value) {
			return nil
		}
		ok, err := p.kvSet(key, raw, value, ttl)
		if err != nil {
			return err
		}
		if ok {
			return nil
		}
	}
	return errContention
}

func (p *Plugin) readIDList(key string) []string {
	raw, _ := p.kvGet(key)
	var ids []string
	if raw != nil {
		_ = json.Unmarshal(raw, &ids)
	}
	return ids
}

// settleCall ends a call whose time is up or whose result was written, and wakes its waiters.
func (p *Plugin) settleCall(id string) (*appCallRecord, error) {
	now := p.clock().UnixMilli()
	rec, changed, err := p.updateCall(id, func(r *appCallRecord) bool {
		switch r.State {
		case callClaimed:
			// With `into`, the call is done once the write's outcome is on the record: the result is stored first and
			// the data written after it, so a waiter woken in between saw "written": false for data written a moment
			// later (rc-1: TestAppCallIntoWritesAppData failed about one run in four). The result handler settles again
			// after writeInto; a write that never finishes ends with the deadline.
			if raw, _ := p.kvGet(callResultKey(id)); raw != nil && (r.Into == "" || r.IntoWritten || r.IntoError != "") {
				r.State, r.Reason = callDone, reasonAnswered
			} else if now >= r.Deadline {
				r.State, r.Reason = callExpired, reasonTimeout
			} else {
				return false
			}
		case callPending:
			if now >= r.Deadline {
				r.State, r.Reason = callExpired, reasonTimeout
			} else if now >= r.ClaimBy {
				r.State, r.Reason = callExpired, callReasonNoWorker
			} else {
				return false
			}
		default:
			return false
		}
		r.Ended = now
		return true
	})
	if changed {
		p.wake(callKey(id))
	}
	return rec, err
}

// awaitCall waits up to limit for the call to end; the record and, when done, its result.
func (p *Plugin) awaitCall(ctx context.Context, id string, limit time.Duration) (*appCallRecord, json.RawMessage) {
	end := time.Now().Add(limit)
	for {
		woken := p.waker(callKey(id))
		rec, err := p.settleCall(id)
		if err != nil {
			p.API.LogWarn("relay browser: reading an app call failed", "id", id, "error", err.Error())
		}
		if rec == nil && err == nil {
			return nil, nil
		}
		if rec != nil && rec.State == callDone {
			raw, _ := p.kvGet(callResultKey(id))
			if raw == nil {
				raw = json.RawMessage(`{"ok":false,"error":"result_expired","detail":"the result is no longer kept"}`)
			}
			return rec, raw
		}
		if rec != nil && rec.terminal() {
			return rec, nil
		}
		left := time.Until(end)
		if left <= 0 {
			return rec, nil
		}
		next := min(left, p.pollEvery())
		if rec != nil {
			due := rec.Deadline
			if rec.State == callPending {
				due = min(rec.ClaimBy, rec.Deadline)
			}
			if d := time.Until(time.UnixMilli(due)); d >= 0 && d < next {
				next = d + 5*time.Millisecond
			}
		}
		timer := time.NewTimer(next)
		select {
		case <-woken:
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return rec, nil
		}
		timer.Stop()
	}
}

// callView: the device's answer about a call: 200 when it ended, 202 while it runs.
func (p *Plugin) callView(w http.ResponseWriter, rec *appCallRecord, result json.RawMessage, duplicate bool) {
	if rec.Kind == kindWidgetQuery {
		p.widgetQueryView(w, rec, result, duplicate)
		return
	}
	body := map[string]any{"id": rec.ID, "state": rec.State, "kind": rec.Kind}
	if duplicate {
		body["duplicate"] = true
	}
	if rec.Into != "" && rec.State == callDone {
		into := map[string]any{"key": rec.Into, "written": rec.IntoWritten}
		if rec.IntoError != "" {
			into["error"] = rec.IntoError
		}
		body["into"] = into
	}
	status := http.StatusOK
	switch rec.State {
	case callDone:
		body["result"] = result
	case callExpired:
		body["reason"] = rec.Reason
		if rec.Reason == callReasonNoWorker {
			body["error"] = "agent_unavailable"
			body["detail"] = "the bot's Hermes did not pick the call up (its Mac may be off or asleep)"
		} else {
			body["error"] = "timeout"
			body["detail"] = "the bot did not answer in time"
		}
	case callCancelled:
		body["error"] = "cancelled"
		body["detail"] = "the call was cancelled before the bot ran it"
	default:
		status = http.StatusAccepted
		body["claimed"] = rec.State == callClaimed
		body["remaining_ms"] = max(0, rec.Deadline-p.clock().UnixMilli())
	}
	writeJSON(w, status, body)
}

// MARK: pollers

type pollWorker struct {
	// At: when the worker's last poll began or ended; Until: when the poll waiting now ends.
	At    int64 `json:"at"`
	Until int64 `json:"until"`
}

type pollRecord struct {
	Workers map[string]pollWorker `json:"workers"`
	// Gone: workers that said goodbye (when): the end of a poll still in flight neither stamps nor claims for them.
	Gone map[string]int64 `json:"gone,omitempty"`
}

func (p *Plugin) readPoll(bot string) (*pollRecord, []byte) {
	raw, _ := p.kvGet(pollKey(bot))
	rec := &pollRecord{Workers: map[string]pollWorker{}}
	if raw != nil {
		_ = json.Unmarshal(raw, rec)
		if rec.Workers == nil {
			rec.Workers = map[string]pollWorker{}
		}
	}
	if rec.Gone == nil {
		rec.Gone = map[string]int64{}
	}
	return rec, raw
}

// workerGone: the worker said goodbye (its plugin unloaded or its worker was turned off).
func (p *Plugin) workerGone(bot, worker string) bool {
	rec, _ := p.readPoll(bot)
	_, gone := rec.Gone[worker]
	return gone
}

// markPoll stamps a worker's poll (until: when its wait ends; 0 removes the worker: it said goodbye).
func (p *Plugin) markPoll(bot, worker string, until int64, remove bool) {
	for range 20 {
		rec, raw := p.readPoll(bot)
		now := p.clock().UnixMilli()
		for id, w := range rec.Workers {
			if now-max(w.At, w.Until) > int64(5*time.Minute/time.Millisecond) {
				delete(rec.Workers, id)
			}
		}
		for id, at := range rec.Gone {
			if now-at > int64(time.Hour/time.Millisecond) {
				delete(rec.Gone, id)
			}
		}
		if remove {
			delete(rec.Workers, worker)
			rec.Gone[worker] = now
		} else if _, gone := rec.Gone[worker]; gone {
			return
		} else {
			rec.Workers[worker] = pollWorker{At: now, Until: until}
		}
		value, _ := json.Marshal(rec)
		ok, err := p.kvSet(pollKey(bot), raw, value, time.Hour)
		if err != nil {
			p.API.LogWarn("relay browser: poller record not stored", "error", err.Error())
			return
		}
		if ok {
			return
		}
	}
}

// agentLastSeen: how long ago a worker of bot last polled (0 while one waits now), or -1 for never or gone.
func (p *Plugin) agentLastSeen(bot string) (online bool, agoMS int64) {
	rec, _ := p.readPoll(bot)
	now := p.clock().UnixMilli()
	agoMS = -1
	for _, w := range rec.Workers {
		ago := max(0, now-max(w.At, w.Until))
		if agoMS < 0 || ago < agoMS {
			agoMS = ago
		}
		if now < w.At+int64(pollerFresh/time.Millisecond) || now < w.Until+5000 {
			online = true
		}
	}
	return online, agoMS
}

// MARK: rate limits

// rateLimited counts one call of kind against the app's per-minute budget; true (and when the next minute starts)
// when the budget is spent.
func (p *Plugin) rateLimited(app, kind string) (bool, int64) {
	group := kind
	if kind == kindTools {
		group = kindCall
	}
	limit := appCallLimits[group]
	if limit <= 0 {
		return false, 0
	}
	now := p.clock()
	minute := now.Unix() / 60
	key := fmt.Sprintf("acrate:%s:%s:%d", app, group, minute)
	retry := (minute+1)*60000 - now.UnixMilli()
	for range 20 {
		raw, err := p.kvGet(key)
		if err != nil {
			return false, 0
		}
		n := 0
		if raw != nil {
			n, _ = strconv.Atoi(string(raw))
		}
		if n >= limit {
			return true, retry
		}
		ok, err := p.kvSet(key, raw, []byte(strconv.Itoa(n+1)), 2*time.Minute)
		if err != nil || ok {
			return false, 0
		}
	}
	return false, 0
}

// MARK: routes

func (p *Plugin) serveAppCalls(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v2/app-calls" && r.Method == http.MethodPost:
		p.handleCreateAppCall(w, r, actor)
	case path == "/v2/app-calls/next" && r.Method == http.MethodGet:
		p.handleNextAppCalls(w, r, actor)
	case path == "/v2/app-calls/status" && r.Method == http.MethodGet:
		p.handleAppCallStatus(w, r, actor)
	case path == "/v2/app-calls/poller" && r.Method == http.MethodDelete:
		worker := r.URL.Query().Get("worker")
		if !validID(worker) {
			fail(w, http.StatusBadRequest, "bad_request", "worker (8 to 64 letters, digits, - or _) is required")
			return
		}
		p.markPoll(actor, worker, 0, true)
		online, ago := p.agentLastSeen(actor)
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "online": online, "last_poll_ms_ago": ago})
	case strings.HasPrefix(path, "/v2/app-calls/"):
		id, verb, _ := strings.Cut(strings.TrimPrefix(path, "/v2/app-calls/"), "/")
		switch {
		case verb == "" && r.Method == http.MethodGet:
			p.handleGetAppCall(w, r, actor, id)
		case verb == "result" && r.Method == http.MethodPost:
			p.handleAppCallResult(w, r, actor, id)
		case verb == "cancel" && r.Method == http.MethodPost:
			p.handleCancelAppCall(w, actor, id)
		default:
			fail(w, http.StatusNotFound, "not_found", "unknown route")
		}
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

type appCallInput struct {
	ID        string          `json:"id"`
	AppID     string          `json:"app_id"`
	Kind      string          `json:"kind"`
	Name      string          `json:"name"`
	Args      json.RawMessage `json:"args"`
	Text      string          `json:"text"`
	Data      json.RawMessage `json:"data"`
	Schema    json.RawMessage `json:"schema"`
	Event     string          `json:"event"`
	Into      string          `json:"into"`
	TimeoutMS int             `json:"timeout_ms"`
	// SentAt: when the person's app made the call (device ms; a tell replayed from the outbox is older).
	SentAt int64 `json:"sent_at"`
	// Widget: the app widget whose request this is (kind widget_query; data is then the request's string).
	Widget string `json:"widget"`
}

// POST /v2/app-calls?wait= (the person's device): a call of the app's bot; the same id again answers the call's
// state (a retry, the outbox replaying a tell) and never runs it twice.
func (p *Plugin) handleCreateAppCall(w http.ResponseWriter, r *http.Request, actor string) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxCallBody))
	if err != nil {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("a call is at most %d KB (args, text, data and schema together)", maxCallBody>>10))
		return
	}
	var in appCallInput
	if json.Unmarshal(body, &in) != nil || !validID(in.ID) {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON body with id (a UUID minted for this call) is required")
		return
	}
	if existing, err := p.settleCall(in.ID); err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the call store could not be read")
		return
	} else if existing != nil {
		if existing.User != actor || existing.Kind == kindAgentSettings || existing.Kind != in.Kind || existing.App != strings.ToLower(in.AppID) {
			fail(w, http.StatusConflict, "id_in_use", "another caller sent a call with this id")
			return
		}
		rec, result := p.awaitCall(r.Context(), in.ID, p.waitParam(r, p.longestWait()))
		if rec == nil {
			fail(w, http.StatusNotFound, "not_found", "call unknown or expired")
			return
		}
		if !sameCallScope(existing, rec) {
			fail(w, http.StatusConflict, "id_in_use", "different call with this id")
			return
		}
		p.callView(w, rec, result, true)
		return
	}
	app, _, err := p.readApp(strings.ToLower(in.AppID))
	if err != nil {
		writeAppError(w, err)
		return
	}
	if app == nil || app.Deleted || app.User != actor {
		writeAppError(w, errAppNotFound)
		return
	}
	if in.Kind == kindWidgetQuery {
		p.createAppWidgetQuery(w, r, actor, app, in)
		return
	}
	payload := map[string]any{}
	switch in.Kind {
	case kindTools:
		if in.Name != "" {
			if !validToolName(in.Name, 128) {
				fail(w, http.StatusBadRequest, "bad_args", "name is a tool name (letters, digits, _ - . :)")
				return
			}
			payload["name"] = in.Name
		}
	case kindCall:
		if !validToolName(in.Name, 128) {
			fail(w, http.StatusBadRequest, "bad_args", "call needs the tool's name (letters, digits, _ - . :)")
			return
		}
		args := in.Args
		if len(args) == 0 || string(args) == "null" {
			args = json.RawMessage("{}")
		}
		var probe map[string]any
		if json.Unmarshal(args, &probe) != nil {
			fail(w, http.StatusBadRequest, "bad_args", "args must be a JSON object")
			return
		}
		payload["name"], payload["args"] = in.Name, args
	case kindAsk:
		if strings.TrimSpace(in.Text) == "" || len(in.Text) > maxCallText {
			fail(w, http.StatusBadRequest, "bad_args", fmt.Sprintf("ask needs text (at most %d KB)", maxCallText>>10))
			return
		}
		payload["text"] = in.Text
		if len(in.Data) > 0 && string(in.Data) != "null" {
			payload["data"] = in.Data
		}
		if len(in.Schema) > 0 && string(in.Schema) != "null" {
			var schema map[string]any
			if len(in.Schema) > maxCallSchema || json.Unmarshal(in.Schema, &schema) != nil {
				fail(w, http.StatusBadRequest, "bad_args", fmt.Sprintf("schema must be a JSON schema object (at most %d KB)", maxCallSchema>>10))
				return
			}
			payload["schema"] = in.Schema
		}
	case kindTell:
		if !validToolName(in.Event, 64) {
			fail(w, http.StatusBadRequest, "bad_args", "tell needs an event name (letters, digits, _ - . :, at most 64)")
			return
		}
		in.Name = in.Event
		payload["event"] = in.Event
		if len(in.Data) > 0 && string(in.Data) != "null" {
			if len(in.Data) > maxDataValue {
				fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("a tell's data is at most %d KB", maxDataValue>>10))
				return
			}
			payload["data"] = in.Data
		}
		in.Into = ""
	default:
		fail(w, http.StatusBadRequest, "bad_args", "kind is one of tools, call, ask, tell")
		return
	}
	if in.Into != "" && !validDataKey(in.Into) {
		fail(w, http.StatusBadRequest, "bad_key", "into is a data key: 1 to 64 letters, digits, - _ or .")
		return
	}
	if in.SentAt > 0 {
		payload["sent_at"] = in.SentAt
	}
	// A tell waits for the bot (24 h); anything else needs a worker polling now.
	if in.Kind != kindTell {
		if online, ago := p.agentLastSeen(app.Bot); !online {
			writeJSON(w, http.StatusServiceUnavailable, map[string]any{"ok": false, "error": "agent_unavailable",
				"detail": "the bot's Hermes is not reachable (its Mac may be off or asleep, or its worker is off)", "last_poll_ms_ago": ago})
			return
		}
	}
	if limited, retry := p.rateLimited(app.ID, in.Kind); limited {
		writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited",
			"detail": fmt.Sprintf("this app made too many %s calls this minute", in.Kind), "retry_after_ms": retry})
		return
	}
	limits := callTimeouts[in.Kind]
	timeout := limits[0]
	if in.TimeoutMS > 0 && in.Kind != kindTell {
		timeout = min(max(time.Duration(in.TimeoutMS)*time.Millisecond, 2*time.Second), limits[1])
	}
	now := p.clock()
	rec := &appCallRecord{
		ID: in.ID, State: callPending, Kind: in.Kind, App: app.ID, Bot: app.Bot, User: actor, Channel: app.Channel,
		Name: in.Name, Into: in.Into, Created: now.UnixMilli(), Deadline: now.Add(timeout).UnixMilli(),
	}
	rec.ClaimBy = rec.Deadline
	if in.Kind != kindTell {
		rec.ClaimBy = now.Add(min(p.claimWindow(), timeout)).UnixMilli()
	}
	stored, err := p.enqueueCall(rec, payload)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the call could not be stored")
		return
	}
	duplicate := !stored
	got, result := p.awaitCall(r.Context(), in.ID, p.waitParam(r, p.longestWait()))
	if got == nil {
		fail(w, http.StatusNotFound, "not_found", "call unknown or expired")
		return
	}
	if !sameCallScope(rec, got) {
		fail(w, http.StatusConflict, "id_in_use", "different call with this id")
		return
	}
	p.callView(w, got, result, duplicate)
}

// claimWindow: how long a call (not a tell) may wait for a worker to claim it.
func (p *Plugin) claimWindow() time.Duration {
	if p.callClaim > 0 {
		return p.callClaim
	}
	return callClaimWindow
}

// Compare immutable routing fields again after waiting: a shared request ID
// alone is never permission to read an answer from another call.
func sameCallScope(expected, got *appCallRecord) bool {
	return expected != nil && got != nil && expected.ID == got.ID && expected.User == got.User &&
		expected.Bot == got.Bot && expected.Channel == got.Channel && expected.Kind == got.Kind &&
		expected.App == got.App && expected.Name == got.Name && expected.Post == got.Post && expected.Widget == got.Widget
}

// enqueueCall stores a new call (its request first, then the record) and lists it in its bot's pending index;
// false when another request stored a call with this id first.
func (p *Plugin) enqueueCall(rec *appCallRecord, payload map[string]any) (bool, error) {
	request, _ := json.Marshal(payload)
	if reserved, err := p.kvSet(callRequestKey(rec.ID), nil, request, p.callTTL(rec)); err != nil || !reserved {
		// Only the request-body winner may publish its routing metadata.
		return false, err
	}
	value, _ := json.Marshal(rec)
	ok, err := p.kvSet(callKey(rec.ID), nil, value, p.callTTL(rec))
	if err != nil {
		return false, err
	}
	if ok {
		if err := p.updateIDList(callIndexKey(rec.Bot), tellTTL+time.Hour, func(ids []string) []string { return append(ids, rec.ID) }); err != nil {
			p.API.LogWarn("relay browser: app call not indexed", "error", err.Error())
		}
		p.wake(pollWakeKey(rec.Bot))
	}
	return ok, nil
}

// GET /v2/app-calls/{id}?wait= (the person, or the bot): the call's state, waiting up to ?wait= for it to end.
func (p *Plugin) handleGetAppCall(w http.ResponseWriter, r *http.Request, actor, id string) {
	rec, _, err := p.readCall(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the call store could not be read")
		return
	}
	if rec == nil || rec.Kind == kindAgentSettings || (rec.User != actor && rec.Bot != actor) {
		fail(w, http.StatusNotFound, "not_found", "call unknown or expired")
		return
	}
	got, result := p.awaitCall(r.Context(), id, p.waitParam(r, 0))
	if !sameCallScope(rec, got) {
		fail(w, http.StatusNotFound, "not_found", "call unknown or expired")
		return
	}
	p.callView(w, got, result, false)
}

// POST /v2/app-calls/{id}/cancel (the person): a call no worker claimed yet never runs; a claimed one runs to its
// end (a tool call cannot be taken back), and its `into` still lands.
func (p *Plugin) handleCancelAppCall(w http.ResponseWriter, actor, id string) {
	if _, err := p.settleCall(id); err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the call store could not be read")
		return
	}
	outcome := "already_finished"
	now := p.clock().UnixMilli()
	rec, changed, err := p.updateCall(id, func(r *appCallRecord) bool {
		switch {
		case r.User != actor || r.terminal():
			return false
		case r.State == callPending:
			r.State, r.Reason, r.Ended = callCancelled, reasonCancelled, now
			outcome = "cancelled_before_run"
			return true
		default:
			outcome = "running"
			return false
		}
	})
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the call could not be cancelled")
		return
	}
	if rec == nil || rec.User != actor {
		fail(w, http.StatusNotFound, "not_found", "call unknown or expired")
		return
	}
	if changed {
		p.wake(callKey(id))
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": id, "outcome": outcome, "state": rec.State})
}

// GET /v2/app-calls/status?app_id= (the person or the bot): whether the app's bot polls now, without asking it.
func (p *Plugin) handleAppCallStatus(w http.ResponseWriter, r *http.Request, actor string) {
	app, _, err := p.readApp(strings.ToLower(r.URL.Query().Get("app_id")))
	if err != nil {
		writeAppError(w, err)
		return
	}
	if app == nil || app.Deleted || !app.canRead(actor) {
		writeAppError(w, errAppNotFound)
		return
	}
	online, ago := p.agentLastSeen(app.Bot)
	state := "offline"
	if online {
		state = "online"
	}
	body := map[string]any{"ok": true, "app": app.ID, "agent": state, "online": online, "last_poll_ms_ago": ago, "bot_user_id": app.Bot}
	if bot, err := p.API.GetUser(app.Bot); err == nil && bot != nil {
		body["bot_username"] = bot.Username
		body["bot_display_name"] = displayName(bot)
	}
	writeJSON(w, http.StatusOK, body)
}

// GET /v2/app-calls/next?wait=&max=&worker= (a bot's worker): claims up to max pending calls of this bot (each by
// compare-and-set: one poller gets it), waiting up to ?wait= for one. max=0 only stamps the poll (a busy worker's
// heartbeat).
func (p *Plugin) handleNextAppCalls(w http.ResponseWriter, r *http.Request, actor string) {
	worker := r.URL.Query().Get("worker")
	if !validID(worker) {
		fail(w, http.StatusBadRequest, "bad_request", "worker (8 to 64 letters, digits, - or _) is required")
		return
	}
	caller, err := p.API.GetUser(actor)
	if err != nil || caller == nil || caller.DeleteAt != 0 || (!caller.IsBot && !p.config().AllowHumanCallers) {
		fail(w, http.StatusForbidden, "forbidden", "only bot accounts poll for app calls")
		return
	}
	limit := 1
	if raw := r.URL.Query().Get("max"); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n >= 0 {
			limit = min(n, 16)
		}
	}
	wait := p.waitParam(r, 0)
	if limit == 0 {
		wait = 0
	}
	end := time.Now().Add(wait)
	p.markPoll(actor, worker, p.clock().Add(wait).UnixMilli(), false)
	defer p.markPoll(actor, worker, 0, false)
	for {
		woken := p.waker(pollWakeKey(actor))
		calls := []map[string]any{}
		if p.workerGone(actor, worker) {
			writeJSON(w, http.StatusGone, map[string]any{"ok": false, "error": "worker_gone", "detail": "this worker said goodbye; start a new one with a new id"})
			return
		}
		if limit > 0 {
			calls = p.claimCalls(actor, worker, limit)
		}
		left := time.Until(end)
		if len(calls) > 0 || left <= 0 {
			writeJSON(w, http.StatusOK, map[string]any{"calls": calls, "server_time": p.clock().UnixMilli()})
			return
		}
		timer := time.NewTimer(min(left, p.pollEvery()))
		select {
		case <-woken:
		case <-timer.C:
		case <-r.Context().Done():
			timer.Stop()
			return
		}
		timer.Stop()
	}
}

// claimCalls claims up to limit pending calls of bot for worker, oldest first, and drops ended or claimed calls
// from the bot's index.
func (p *Plugin) claimCalls(bot, worker string, limit int) []map[string]any {
	ids := p.readIDList(callIndexKey(bot))
	if len(ids) == 0 {
		return nil
	}
	drop := map[string]bool{}
	calls := []map[string]any{}
	now := p.clock().UnixMilli()
	for _, id := range ids {
		if len(calls) >= limit {
			break
		}
		rec, err := p.settleCall(id)
		if err != nil {
			continue
		}
		if rec == nil || rec.Bot != bot || rec.State != callPending {
			drop[id] = true
			continue
		}
		claimed, changed, err := p.updateCall(id, func(r *appCallRecord) bool {
			if r.Bot != bot || !sameCallScope(rec, r) || r.State != callPending || now >= r.ClaimBy || now >= r.Deadline {
				return false
			}
			r.State, r.Worker, r.Claimed = callClaimed, worker, now
			return true
		})
		if err != nil || !changed || claimed == nil {
			continue
		}
		drop[id] = true
		p.wake(callKey(id))
		request, _ := p.kvGet(callRequestKey(id))
		if claimed.Kind == kindAgentSettings && !validSettingsPayload(claimed, request) {
			// Fail closed on a stale or damaged pending entry, before a worker can act.
			continue
		}
		if request == nil {
			request = []byte("{}")
		}
		item := map[string]any{
			"id": id, "kind": claimed.Kind, "app": claimed.App, "user_id": claimed.User, "channel_id": claimed.Channel,
			"name": claimed.Name, "request": json.RawMessage(request), "created": claimed.Created,
			"deadline": claimed.Deadline, "remaining_ms": max(0, claimed.Deadline-now),
		}
		if claimed.Into != "" {
			item["into"] = claimed.Into
		}
		if claimed.Post != "" {
			item["post_id"] = claimed.Post
		}
		if claimed.Widget != "" {
			item["widget_id"] = claimed.Widget
		}
		if claimed.App != "" {
			if app, _, err := p.readApp(claimed.App); err == nil && app != nil {
				item["app_name"] = app.Name
			}
		}
		calls = append(calls, item)
	}
	if len(drop) > 0 {
		_ = p.updateIDList(callIndexKey(bot), tellTTL+time.Hour, func(ids []string) []string {
			kept := ids[:0]
			for _, id := range ids {
				if !drop[id] {
					kept = append(kept, id)
				}
			}
			return kept
		})
	}
	return calls
}

// POST /v2/app-calls/{id}/result?worker= (the bot's worker that claimed it): the result, stored once (the same
// body again is accepted). An ok result's value goes to the app's data under `into` first.
func (p *Plugin) handleAppCallResult(w http.ResponseWriter, r *http.Request, actor, id string) {
	rec, _, err := p.readCall(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the call store could not be read")
		return
	}
	if rec == nil || rec.Bot != actor {
		fail(w, http.StatusNotFound, "not_found", "call unknown or expired")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxCallResult))
	if err != nil {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("a result is at most %d MB", maxCallResult>>20))
		return
	}
	var obj map[string]any
	if json.Unmarshal(body, &obj) != nil {
		fail(w, http.StatusBadRequest, "bad_request", "the result must be a JSON object")
		return
	}
	if worker := r.URL.Query().Get("worker"); worker != "" && rec.Worker != "" && worker != rec.Worker {
		fail(w, http.StatusConflict, "claimed_by_other_worker", "another worker runs this call")
		return
	}
	// A widget query's answer is {result: string|null} (≤ 1024 bytes); anything else is kept as invalid_answer.
	invalid := ""
	if rec.Kind == kindWidgetQuery {
		body, invalid = widgetQueryAnswer(obj)
	}
	if rec, err = p.settleCall(id); err != nil || rec == nil {
		fail(w, http.StatusNotFound, "not_found", "call unknown or expired")
		return
	}
	switch rec.State {
	case callDone:
		if stored, _ := p.kvGet(callResultKey(id)); string(stored) == string(body) {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		fail(w, http.StatusConflict, "done", "another result was stored first")
		return
	case callExpired, callCancelled, callPending:
		fail(w, http.StatusConflict, rec.State, "the call is not claimed (it ended or was never claimed)")
		return
	}
	ttl := resultTTL + time.Until(time.UnixMilli(rec.Deadline))
	if rec.Kind == kindAgentSettings && rec.Name == "memory" {
		ttl = p.callTTL(rec)
	}
	wrote, err := p.kvSet(callResultKey(id), nil, body, ttl)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the result could not be stored")
		return
	}
	if wrote && rec.Into != "" {
		p.writeInto(rec, obj)
	}
	if wrote && rec.Kind == kindWidgetQuery {
		outcome := "answered"
		if invalid != "" {
			outcome = "invalid_answer"
		}
		p.logWidgetQuery(rec.Post, rec.App, rec.Widget, rec.User, rec.Bot, -1, outcome)
	}
	if rec, err = p.settleCall(id); err != nil || rec == nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the result could not be recorded")
		return
	}
	if !wrote {
		if stored, _ := p.kvGet(callResultKey(id)); string(stored) != string(body) {
			fail(w, http.StatusConflict, "done", "another result was stored first")
			return
		}
	}
	if invalid != "" {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": "invalid_answer", "detail": invalid, "stored": true})
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// writeInto puts an ok result's value into the app's data (key rec.Into) and notes the outcome on the record.
func (p *Plugin) writeInto(rec *appCallRecord, result map[string]any) {
	written, problem := false, ""
	if ok, _ := result["ok"].(bool); !ok {
		problem = "the call failed: nothing written"
	} else if value, err := json.Marshal(result["value"]); err != nil {
		problem = "the value is not JSON"
	} else if len(value) > maxDataValue {
		problem = fmt.Sprintf("the value is %d KB; a data value is at most %d KB", len(value)>>10, maxDataValue>>10)
	} else if _, err := p.storeAppData(rec.App, rec.Into, value, false); err != nil {
		problem = err.Error()
	} else {
		written = true
	}
	_, _, _ = p.updateCall(rec.ID, func(r *appCallRecord) bool {
		r.IntoWritten, r.IntoError = written, problem
		return true
	})
}

// MARK: presence wakes

type wakeRecord struct {
	ID      string `json:"id"`
	State   string `json:"state"`
	Bot     string `json:"bot"`
	User    string `json:"user"`
	Channel string `json:"channel"`
	Created int64  `json:"created"`
	Settled int64  `json:"settled,omitempty"`
	Device  string `json:"device,omitempty"`
}

const (
	wakeWaiting = "waiting"
	wakePresent = "present"
)

func (p *Plugin) readWake(id string) (*wakeRecord, []byte, error) {
	raw, err := p.kvGet(wakeKey(id))
	if err != nil || raw == nil {
		return nil, nil, err
	}
	var h wakeRecord
	if err := json.Unmarshal(raw, &h); err != nil {
		return nil, nil, err
	}
	return &h, raw, nil
}

func (p *Plugin) serveWakes(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v2/wakes" && r.Method == http.MethodPost:
		p.handleCreateWake(w, r, actor)
	case path == "/v2/presence" && r.Method == http.MethodPost:
		p.handlePresence(w, r, actor)
	case strings.HasPrefix(path, "/v2/wakes/") && r.Method == http.MethodGet:
		p.handleGetWake(w, r, actor, strings.TrimPrefix(path, "/v2/wakes/"))
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

// POST /v2/wakes {user_id, channel_id} (a bot): wake me when this person's Relay is open again. One waiting wake
// per bot, person and channel: the same request again answers that one.
func (p *Plugin) handleCreateWake(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		UserID    string `json:"user_id"`
		ChannelID string `json:"channel_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !model.IsValidId(in.UserID) || !model.IsValidId(in.ChannelID) {
		fail(w, http.StatusBadRequest, "bad_request", "user_id and channel_id are required")
		return
	}
	if apiErr := p.checkBotAndPerson(actor, in.UserID, in.ChannelID); apiErr != nil {
		apiErr.write(w)
		return
	}
	for _, id := range p.readIDList(wakeIndexKey(in.UserID)) {
		if h, _, _ := p.readWake(id); h != nil && h.State == wakeWaiting && h.Bot == actor && h.Channel == in.ChannelID {
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": h.ID, "state": h.State, "duplicate": true})
			return
		}
	}
	h := wakeRecord{ID: model.NewId(), State: wakeWaiting, Bot: actor, User: in.UserID, Channel: in.ChannelID, Created: p.clock().UnixMilli()}
	value, _ := json.Marshal(h)
	if _, err := p.kvSet(wakeKey(h.ID), nil, value, wakeTTL); err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the wake could not be stored")
		return
	}
	if err := p.updateIDList(wakeIndexKey(in.UserID), wakeTTL, func(ids []string) []string { return append(ids, h.ID) }); err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the wake could not be indexed")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"ok": true, "id": h.ID, "state": h.State})
}

// GET /v2/wakes/{id}?wait= (the bot): waiting (202) until the person's Relay pulls, then present (200).
func (p *Plugin) handleGetWake(w http.ResponseWriter, r *http.Request, actor, id string) {
	end := time.Now().Add(p.waitParam(r, 0))
	for {
		woken := p.waker(wakeKey(id))
		h, _, err := p.readWake(id)
		if err != nil {
			fail(w, http.StatusServiceUnavailable, "store_failed", "the wake store could not be read")
			return
		}
		if h == nil || h.Bot != actor {
			fail(w, http.StatusNotFound, "not_found", "wake unknown or expired")
			return
		}
		left := time.Until(end)
		if h.State != wakeWaiting || left <= 0 {
			status := http.StatusOK
			if h.State == wakeWaiting {
				status = http.StatusAccepted
			}
			writeJSON(w, status, h)
			return
		}
		timer := time.NewTimer(min(left, p.pollEvery()))
		select {
		case <-woken:
		case <-timer.C:
		case <-r.Context().Done():
			timer.Stop()
			return
		}
		timer.Stop()
	}
}

// POST /v2/presence {device_id} (the person's Relay, at launch, on foreground and on WebSocket hello): settles
// every waiting wake for them.
func (p *Plugin) handlePresence(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		DeviceID string `json:"device_id"`
		// Active: false when the app is open but not in front (an app on a Mac behind another window); absent from
		// older apps, which count as active.
		Active *bool `json:"active"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in)
	p.cloudSawPresence(actor, in.DeviceID)
	p.routeSawPresence(actor, in.DeviceID, in.Active) // the device the person uses claims first (routing.go)
	ids := p.readIDList(wakeIndexKey(actor))
	settled := []string{}
	now := p.clock().UnixMilli()
	for _, id := range ids {
		for range 20 {
			h, raw, err := p.readWake(id)
			if err != nil || h == nil || h.User != actor || h.State != wakeWaiting {
				break
			}
			h.State, h.Settled, h.Device = wakePresent, now, trimRunes(in.DeviceID, 64)
			value, _ := json.Marshal(h)
			ok, err := p.kvSet(wakeKey(id), raw, value, wakeTTL)
			if err != nil {
				break
			}
			if ok {
				settled = append(settled, id)
				p.wake(wakeKey(id))
				break
			}
		}
	}
	if len(ids) > 0 {
		_ = p.updateIDList(wakeIndexKey(actor), wakeTTL, func(cur []string) []string {
			gone := map[string]bool{}
			for _, id := range ids {
				gone[id] = true
			}
			kept := cur[:0]
			for _, id := range cur {
				if !gone[id] {
					kept = append(kept, id)
				}
			}
			return kept
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "settled": settled})
}
