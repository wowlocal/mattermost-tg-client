package main

// The relevance engine's server half (infra/relay-browser/relevance/SPEC.md §7, design §7.2, plugin 0.13.1). The
// server never evaluates a spec: it keeps the inputs every device must agree on (each app's event log and synced
// state, the person's synced choices), relays what devices report (verdicts, pins, counters) to the bots, and
// refuses a compiled spec a device could not run (apps.go: relevance.lock.json; hub.go: a Hub widget's relevance and
// a bot's scenes).
//
//	POST /v1/apps/{id}/events {device?, events: [{id, t, type, widget?, props?}]}   the person's device or the app's bot
//	                                              → {ok, seq, accepted, duplicates, rejected}
//	GET  /v1/apps/{id}/events?after=<seq>         → {app, app_id, seq, events (after seq, oldest first), reset}
//	GET  /v2/app-tasks/events?app_id=&after=<seq> the same reader by app id (apptasks.go, widget tasks)
//	GET  /v1/apps/{id}/state                      → {etag, items: {key: {value, t, device}}}
//	PUT  /v1/apps/{id}/state/{key} {value, t?, device?}   last write wins by (t, device) → {ok, applied, etag, item}
//	DELETE /v1/apps/{id}/state/{key}?t=&device=   a tombstone (value null), by the same rule
//	GET  /v1/relevance                            the person: {apps: {id: {events_seq, state_etag}}, person, devices}
//	GET  /v1/relevance?user_id=                   a bot: its targets with each device's verdict, the person's choices
//	PUT  /v1/relevance/device {device, engine, verdicts, pins, shown_now, flapping, counters}   a device's report
//	PUT  /v1/relevance/person {targets: {target: {snoozed_until?, show_less?, t}}}   the person's synced choices
//	plugin → WS app_changed {app, kind: events, seq} | {app, kind: state, state_etag}
//	plugin → WS relevance_changed {kind: person, rev} | {kind: counters, device}
//
// Storage: appevents:<app> (the log: a JSON array; apptasks.go appends the task lifecycle events through
// appendAppEvent, the one log since the new-era merge), appstate:<app>, relp:<user>, relrep:<user> (eight
// devices), relc:<user>:<device> (30 days of counters).

import (
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mattermost/mattermost/server/public/model"
)

// MARK: the app's event log

const (
	maxAppEvents   = 500
	appEventsKeep  = 90 * 24 * time.Hour
	maxEventsRead  = 500
	appEventDevice = "server"
	// maxEventsPost: events in one POST; maxEventProps: one event's props as JSON (design §4.4).
	maxEventsPost  = 50
	maxEventProps  = 256
	maxEventType   = 64
	eventClockSkew = 5 * time.Minute
	appBotDevice   = "bot"
)

// appEvent is one entry of an app's log (design §3.6). Seq is the order the server received it in (devices pull
// "after seq"); Widget scopes the engagement events (snooze, dismiss) to one widget.
type appEvent struct {
	ID     string          `json:"id"`
	T      int64           `json:"t"`
	Type   string          `json:"type"`
	Widget string          `json:"widget,omitempty"`
	Props  json.RawMessage `json:"props,omitempty"`
	Device string          `json:"device"`
	Seq    int64           `json:"seq,omitempty"`
}

func appEventsKey(app string) string { return "appevents:" + app }
func appStateKey(app string) string  { return "appstate:" + app }

var (
	eventIDPattern     = regexp.MustCompile(`^[A-Za-z0-9_.:-]{1,80}$`)
	eventTypePattern   = regexp.MustCompile(`^[A-Za-z0-9_.:-]{1,64}$`)
	deviceIDPattern    = regexp.MustCompile(`^[A-Za-z0-9_.:-]{1,64}$`)
	eventWidgetPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{1,40}$`)
	targetPattern      = regexp.MustCompile(`^(widget:[a-z0-9-]{1,40}/[A-Za-z0-9_-]{1,40}|app:[a-z0-9-]{1,40}|hub:[a-z0-9]{26}\.[a-z0-9-]{1,30})$`)
)

func (p *Plugin) readAppEvents(app string) ([]appEvent, []byte, error) {
	raw, err := p.kvGet(appEventsKey(app))
	if err != nil {
		return nil, nil, err
	}
	var events []appEvent
	if raw != nil {
		// A log that does not parse is never overwritten: every write refuses until it is looked at.
		if err := json.Unmarshal(raw, &events); err != nil {
			return nil, nil, fmt.Errorf("appevents:%s does not parse: %w", app, err)
		}
	}
	return events, raw, nil
}

func lastSeq(events []appEvent) int64 {
	var seq int64
	for _, e := range events {
		if e.Seq > seq {
			seq = e.Seq
		}
	}
	return seq
}

// appendAppEvents adds events to the app's log by compare-and-set: an event whose id is there already is a
// duplicate, each new one gets the next seq; the log keeps the newest maxAppEvents within appEventsKeep.
func (p *Plugin) appendAppEvents(app string, incoming []appEvent) (seq int64, accepted, duplicates []string, err error) {
	for range 20 {
		events, raw, err := p.readAppEvents(app)
		if err != nil {
			return 0, nil, nil, err
		}
		have := make(map[string]bool, len(events))
		for _, e := range events {
			have[e.ID] = true
		}
		seq = lastSeq(events)
		cutoff := p.clock().Add(-appEventsKeep).UnixMilli()
		kept := make([]appEvent, 0, len(events)+len(incoming))
		for _, e := range events {
			if e.T >= cutoff {
				kept = append(kept, e)
			}
		}
		accepted, duplicates = nil, nil
		for _, e := range incoming {
			if have[e.ID] {
				duplicates = append(duplicates, e.ID)
				continue
			}
			have[e.ID] = true
			seq++
			e.Seq = seq
			kept = append(kept, e)
			accepted = append(accepted, e.ID)
		}
		if len(accepted) == 0 {
			return seq, accepted, duplicates, nil
		}
		if len(kept) > maxAppEvents {
			kept = kept[len(kept)-maxAppEvents:]
		}
		value, _ := json.Marshal(kept)
		ok, err := p.kvSet(appEventsKey(app), raw, value, 0)
		if err != nil {
			return 0, nil, nil, err
		}
		if ok {
			return seq, accepted, duplicates, nil
		}
	}
	return 0, nil, nil, errContention
}

// appendAppEvent: one event (the plugin's own: the task lifecycle events of apptasks.go).
func (p *Plugin) appendAppEvent(app string, e appEvent) error {
	_, _, _, err := p.appendAppEvents(app, []appEvent{e})
	return err
}

// appEventsChanged tells the person's devices that the app's log has new events (they pull after their seq).
func (p *Plugin) appEventsChanged(rec *appRecord, seq int64) {
	p.API.PublishWebSocketEvent("app_changed", map[string]any{
		"app": rec.ID, "kind": "events", "seq": seq, "head": rec.Head, "data_etag": rec.DataEtag, "name": rec.Name,
	}, &model.WebsocketBroadcast{UserId: rec.User})
}

// POST /v1/apps/{id}/events: the person's device (its own id in device) or the app's bot (device "bot").
func (p *Plugin) handlePostAppEvents(w http.ResponseWriter, r *http.Request, actor string, rec *appRecord) {
	var in struct {
		Device string            `json:"device"`
		Events []json.RawMessage `json:"events"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body: {device, events: [{id, t, type, widget?, props?}]}")
		return
	}
	if len(in.Events) == 0 || len(in.Events) > maxEventsPost {
		fail(w, http.StatusBadRequest, "bad_request", fmt.Sprintf("events holds 1 to %d events", maxEventsPost))
		return
	}
	device, isBot := in.Device, actor == rec.Bot && actor != rec.User
	if isBot {
		device = appBotDevice
	} else if !validPersonDevice(device) {
		fail(w, http.StatusBadRequest, "bad_request", "device is this device's id (1 to 64 letters, digits, _ . : -; not \"bot\" or \"server\")")
		return
	}
	now := p.clock()
	nowMs := now.UnixMilli()
	oldest := now.Add(-appEventsKeep).UnixMilli()
	var events []appEvent
	rejected := []map[string]string{}
	for _, raw := range in.Events {
		var e struct {
			ID     string          `json:"id"`
			T      json.Number     `json:"t"`
			Type   string          `json:"type"`
			Widget string          `json:"widget"`
			Props  json.RawMessage `json:"props"`
		}
		if json.Unmarshal(raw, &e) != nil || !eventIDPattern.MatchString(e.ID) {
			rejected = append(rejected, map[string]string{"id": e.ID, "error": "bad_id", "detail": "id is 1 to 80 letters, digits, _ . : -"})
			continue
		}
		if !eventTypePattern.MatchString(e.Type) {
			rejected = append(rejected, map[string]string{"id": e.ID, "error": "bad_type", "detail": fmt.Sprintf("type is 1 to %d letters, digits, _ . : -", maxEventType)})
			continue
		}
		// Impressions and uses travel as counters (PUT /v1/relevance/device), never as events; snoozes and dismissals
		// are the person's.
		if engagementEvents[e.Type] || (isBot && (e.Type == "snooze" || e.Type == "dismiss")) {
			rejected = append(rejected, map[string]string{"id": e.ID, "error": "bad_type", "detail": e.Type + " is not an event you can post (engagement is counted by the devices; snooze and dismiss are the person's)"})
			continue
		}
		if e.Widget != "" && !eventWidgetPattern.MatchString(e.Widget) {
			rejected = append(rejected, map[string]string{"id": e.ID, "error": "bad_widget", "detail": "widget is a widget id of the app"})
			continue
		}
		props := json.RawMessage(nil)
		if len(e.Props) > 0 && string(e.Props) != "null" {
			compact, problem := compactJSON("props", e.Props, maxEventProps, true)
			if problem != "" {
				rejected = append(rejected, map[string]string{"id": e.ID, "error": "bad_props", "detail": problem})
				continue
			}
			props = compact
		}
		t := nowMs
		if e.T != "" {
			f, err := e.T.Float64()
			if err != nil {
				rejected = append(rejected, map[string]string{"id": e.ID, "error": "bad_time", "detail": "t is ms since 1970"})
				continue
			}
			t = int64(math.Round(f))
		}
		// A device clock ahead of the server's by more than a few minutes would post an event "from the future" that
		// hides a tile for a month: the server's time instead.
		if t > nowMs+eventClockSkew.Milliseconds() {
			t = nowMs
		}
		if t < oldest {
			rejected = append(rejected, map[string]string{"id": e.ID, "error": "too_old", "detail": "events older than 90 days are not kept"})
			continue
		}
		events = append(events, appEvent{ID: e.ID, T: t, Type: e.Type, Widget: e.Widget, Props: props, Device: device})
	}
	accepted, duplicates := []string{}, []string{}
	seq := int64(0)
	if len(events) > 0 {
		s, acc, dup, err := p.appendAppEvents(rec.ID, events)
		if err != nil {
			writeAppError(w, err)
			return
		}
		seq, accepted, duplicates = s, append(accepted, acc...), append(duplicates, dup...)
		if len(acc) > 0 {
			p.appEventsChanged(rec, seq)
		}
	} else {
		evs, _, _ := p.readAppEvents(rec.ID)
		seq = lastSeq(evs)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": len(rejected) == 0, "seq": seq, "accepted": accepted,
		"duplicates": duplicates, "rejected": rejected})
}

// GET /v1/apps/{id}/events?after=<seq>: the events after seq, oldest first. reset: the device's seq is not in the
// log any more (older than the ring, or the log restarted): it replaces its copy with these.
func (p *Plugin) handleGetAppEvents(w http.ResponseWriter, r *http.Request, rec *appRecord) {
	after, _ := strconv.ParseInt(r.URL.Query().Get("after"), 10, 64)
	events, _, err := p.readAppEvents(rec.ID)
	if err != nil {
		writeAppError(w, err)
		return
	}
	seq := lastSeq(events)
	reset := after > seq
	if len(events) > 0 && after > 0 && events[0].Seq > after+1 {
		reset = true
	}
	out := []appEvent{}
	for _, e := range events {
		if reset || e.Seq > after || (e.Seq == 0 && after == 0) {
			out = append(out, e)
		}
	}
	if len(out) > maxEventsRead {
		out = out[len(out)-maxEventsRead:]
	}
	// app_id: the key widget-tasks' first reader of this log (/v2/app-tasks/events) answered with.
	writeJSON(w, http.StatusOK, map[string]any{"app": rec.ID, "app_id": rec.ID, "seq": seq, "events": out, "reset": reset,
		"server_time": p.clock().UnixMilli()})
}

// MARK: the app's synced state

const (
	maxStateBytes  = 32 << 10
	maxStateValue  = 4 << 10
	stateTombstone = 7 * 24 * time.Hour
	// choiceTombstone: how long a cleared choice keeps its time, so a delayed older write cannot bring it back.
	choiceTombstone = 30 * 24 * time.Hour
)

// engagementEvents: impressions and uses, which devices count and report as counters, never post.
var engagementEvents = map[string]bool{"shown": true, "tap": true, "open": true, "action": true}

// validPersonDevice: a device id a person's device may use ("bot" and "server" are the plugin's own).
func validPersonDevice(id string) bool {
	return deviceIDPattern.MatchString(id) && id != appBotDevice && id != appEventDevice
}

type appStateItem struct {
	Value  json.RawMessage `json:"value"`
	T      int64           `json:"t"`
	Device string          `json:"device"`
}

type appState struct {
	Etag  string                  `json:"etag"`
	Items map[string]appStateItem `json:"items"`
}

func (p *Plugin) readAppState(app string) (*appState, []byte, error) {
	raw, err := p.kvGet(appStateKey(app))
	if err != nil {
		return nil, nil, err
	}
	s := &appState{Items: map[string]appStateItem{}}
	if raw != nil {
		if err := json.Unmarshal(raw, s); err != nil {
			return nil, nil, err
		}
		if s.Items == nil {
			s.Items = map[string]appStateItem{}
		}
	}
	return s, raw, nil
}

// newer: a write (t, device) beats the current item when it is later, ties broken by the device id.
func newer(t int64, device string, cur appStateItem) bool {
	if t != cur.T {
		return t > cur.T
	}
	return device > cur.Device
}

// GET /v1/apps/{id}/state
func (p *Plugin) handleGetAppState(w http.ResponseWriter, rec *appRecord) {
	s, _, err := p.readAppState(rec.ID)
	if err != nil {
		writeAppError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, s)
}

// PUT /v1/apps/{id}/state/{key} {value, t?, device?}; DELETE writes a null (a tombstone, so an older write cannot
// bring the key back). Last write wins per key by (t, device).
func (p *Plugin) handlePutAppState(w http.ResponseWriter, r *http.Request, actor string, rec *appRecord, key string, remove bool) {
	if !validDataKey(key) {
		fail(w, http.StatusBadRequest, "bad_key", "a state key is 1 to 64 letters, digits, - _ or .")
		return
	}
	var in struct {
		Value  json.RawMessage `json:"value"`
		T      json.Number     `json:"t"`
		Device string          `json:"device"`
	}
	if remove {
		in.Device = r.URL.Query().Get("device")
		in.T = json.Number(r.URL.Query().Get("t"))
		in.Value = json.RawMessage("null")
	} else {
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxStateValue+1024))
		if err != nil {
			fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("a state value is at most %d bytes", maxStateValue))
			return
		}
		if json.Unmarshal(body, &in) != nil || len(in.Value) == 0 {
			fail(w, http.StatusBadRequest, "bad_request", "the body is {value, t?, device?}")
			return
		}
		if len(in.Value) > maxStateValue {
			fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("a state value is at most %d bytes", maxStateValue))
			return
		}
	}
	device := in.Device
	if actor == rec.Bot && actor != rec.User {
		device = appBotDevice
	} else if !validPersonDevice(device) {
		fail(w, http.StatusBadRequest, "bad_request", "device is this device's id (not \"bot\" or \"server\")")
		return
	}
	nowMs := p.clock().UnixMilli()
	t := nowMs
	if f, err := in.T.Float64(); in.T != "" && err == nil && int64(f) <= nowMs+eventClockSkew.Milliseconds() {
		t = int64(math.Round(f))
	}
	var out *appState
	applied := false
	for attempt := 0; ; attempt++ {
		if attempt == 20 {
			writeAppError(w, errContention)
			return
		}
		cur, raw, err := p.readAppState(rec.ID)
		if err != nil {
			writeAppError(w, err)
			return
		}
		old, had := cur.Items[key]
		if had && !newer(t, device, old) {
			out, applied = cur, false
			break
		}
		cur.Items[key] = appStateItem{Value: in.Value, T: t, Device: device}
		// A deleted key is kept as a null for a week (so an older write cannot bring it back), then dropped.
		for k, item := range cur.Items {
			if k != key && string(item.Value) == "null" && item.T < nowMs-stateTombstone.Milliseconds() {
				delete(cur.Items, k)
			}
		}
		cur.Etag = "s" + strconv.FormatInt(nowMs, 36) + shortID()[:3]
		next, _ := json.Marshal(cur)
		if len(next) > maxStateBytes {
			fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("the app's state would be %d bytes; at most %d", len(next), maxStateBytes))
			return
		}
		ok, err := p.kvSet(appStateKey(rec.ID), raw, next, 0)
		if err != nil {
			writeAppError(w, err)
			return
		}
		if ok {
			out, applied = cur, true
			break
		}
	}
	if applied {
		p.API.PublishWebSocketEvent("app_changed", map[string]any{"app": rec.ID, "kind": "state", "state_etag": out.Etag,
			"key": key, "head": rec.Head, "data_etag": rec.DataEtag, "name": rec.Name}, &model.WebsocketBroadcast{UserId: rec.User})
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "applied": applied, "key": key, "etag": out.Etag, "item": out.Items[key]})
}

// MARK: the person's choices, devices' reports

const (
	maxReportDevices = 8
	maxReportBody    = 256 << 10
	maxReportTargets = 200
	maxReasonRunes   = 200
	counterDays      = 30
	engagementDays   = 14
)

func relPersonKey(user string) string           { return "relp:" + user }
func relReportKey(user string) string           { return "relrep:" + user }
func relCountersKey(user, device string) string { return "relc:" + user + ":" + device }

// relChoice: the person's synced choice about one target: a snooze ("Hide for Now", a widget's "Later") and the
// "Show Less Like This" level. T orders writes from several devices (last write wins per target).
type relChoice struct {
	SnoozedUntil int64  `json:"snoozed_until,omitempty"`
	ShowLess     int    `json:"show_less,omitempty"`
	T            int64  `json:"t"`
	Device       string `json:"device,omitempty"`
}

type relPerson struct {
	Rev     int64                `json:"rev"`
	Targets map[string]relChoice `json:"targets"`
}

// relVerdict: a device's verdict for one target, as it reports it.
type relVerdict struct {
	Show     bool   `json:"show"`
	By       string `json:"by,omitempty"`
	Rule     string `json:"rule,omitempty"`
	Priority int    `json:"priority"`
	Size     string `json:"size,omitempty"`
	Reason   string `json:"reason,omitempty"`
	Until    int64  `json:"until,omitempty"`
	Error    string `json:"error,omitempty"`
}

type relDeviceInfo struct {
	ID       string `json:"id"`
	Name     string `json:"name,omitempty"`
	Form     string `json:"form,omitempty"`
	Platform string `json:"platform,omitempty"`
	TZ       string `json:"tz,omitempty"`
}

type relEngine struct {
	IR      int    `json:"ir"`
	Version string `json:"version,omitempty"`
}

type relReport struct {
	Device     relDeviceInfo         `json:"device"`
	Engine     relEngine             `json:"engine"`
	Verdicts   map[string]relVerdict `json:"verdicts"`
	Pins       []string              `json:"pins"`
	ShownNow   map[string]int64      `json:"shown_now,omitempty"`
	Flapping   []string              `json:"flapping,omitempty"`
	ReportedAt int64                 `json:"reported_at"`
}

type relReports struct {
	Devices map[string]*relReport `json:"devices"`
}

// relCounter: one target's engagement on one device: per local day, impressions and uses; the last of each.
type relCounter struct {
	Days     map[string]relDay `json:"days"`
	LastSeen int64             `json:"last_seen,omitempty"`
	LastUsed int64             `json:"last_used,omitempty"`
}

type relDay struct {
	Seen int `json:"seen"`
	Used int `json:"used"`
}

func (p *Plugin) serveRelevance(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v1/relevance" && r.Method == http.MethodGet:
		if q := r.URL.Query().Get("user_id"); q != "" && q != actor {
			p.handleBotRelevance(w, actor, q)
			return
		}
		p.handlePersonRelevance(w, actor)
	case path == "/v1/relevance/device" && r.Method == http.MethodPut:
		p.handleDeviceReport(w, r, actor)
	case path == "/v1/relevance/person" && r.Method == http.MethodPut:
		p.handlePersonChoices(w, r, actor)
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

func (p *Plugin) readRelPerson(user string) (*relPerson, []byte, error) {
	raw, err := p.kvGet(relPersonKey(user))
	if err != nil {
		return nil, nil, err
	}
	rp := &relPerson{Targets: map[string]relChoice{}}
	if raw != nil {
		if err := json.Unmarshal(raw, rp); err != nil {
			return nil, nil, fmt.Errorf("relp:%s does not parse: %w", user, err)
		}
		if rp.Targets == nil {
			rp.Targets = map[string]relChoice{}
		}
	}
	return rp, raw, nil
}

func (p *Plugin) readRelReports(user string) (*relReports, []byte, error) {
	raw, err := p.kvGet(relReportKey(user))
	if err != nil {
		return nil, nil, err
	}
	rr := &relReports{Devices: map[string]*relReport{}}
	if raw != nil {
		if err := json.Unmarshal(raw, rr); err != nil {
			return nil, nil, fmt.Errorf("relrep:%s does not parse: %w", user, err)
		}
		if rr.Devices == nil {
			rr.Devices = map[string]*relReport{}
		}
	}
	return rr, raw, nil
}

func (p *Plugin) readCounters(user, device string) map[string]relCounter {
	raw, _ := p.kvGet(relCountersKey(user, device))
	c := map[string]relCounter{}
	if raw != nil {
		_ = json.Unmarshal(raw, &c)
	}
	return c
}

// isPerson: an active, non-bot account (a person reads and writes their own relevance records).
func (p *Plugin) isPerson(actor string) bool {
	u, err := p.API.GetUser(actor)
	return err == nil && u != nil && !u.IsBot && u.DeleteAt == 0
}

// GET /v1/relevance (the person): what a device needs to know it is current, the synced choices, and the other
// devices' counters (a device adds them to its own for seen_count() and the rest).
func (p *Plugin) handlePersonRelevance(w http.ResponseWriter, actor string) {
	if !p.isPerson(actor) {
		fail(w, http.StatusForbidden, "forbidden", "a person reads their own relevance; a bot names the person (?user_id=)")
		return
	}
	apps := map[string]any{}
	for _, id := range p.appIDs(actor) {
		rec, _, err := p.readApp(id)
		if err != nil || rec == nil || rec.Deleted {
			continue
		}
		events, _, _ := p.readAppEvents(id)
		st, _, _ := p.readAppState(id)
		entry := map[string]any{"events_seq": lastSeq(events)}
		if st != nil && st.Etag != "" {
			entry["state_etag"] = st.Etag
		}
		apps[id] = entry
	}
	person, _, err := p.readRelPerson(actor)
	if err != nil {
		writeAppError(w, err)
		return
	}
	person = pruneChoices(person, p.clock().UnixMilli())
	reports, _, _ := p.readRelReports(actor)
	devices := []map[string]any{}
	for _, id := range sortedDeviceIDs(reports) {
		rep := reports.Devices[id]
		devices = append(devices, map[string]any{"device": rep.Device, "reported_at": rep.ReportedAt,
			"pins": rep.Pins, "counters": p.readCounters(actor, id)})
	}
	writeJSON(w, http.StatusOK, map[string]any{"apps": apps, "person": person, "devices": devices,
		"server_time": p.clock().UnixMilli()})
}

func sortedDeviceIDs(rr *relReports) []string {
	ids := make([]string, 0, len(rr.Devices))
	for id := range rr.Devices {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool {
		a, b := rr.Devices[ids[i]], rr.Devices[ids[j]]
		if a.ReportedAt != b.ReportedAt {
			return a.ReportedAt > b.ReportedAt
		}
		return ids[i] < ids[j]
	})
	return ids
}

// pruneChoices: the choices in force (ended snoozes and cleared targets left out), as devices and bots read them.
func pruneChoices(rp *relPerson, now int64) *relPerson {
	out := &relPerson{Rev: rp.Rev, Targets: map[string]relChoice{}}
	for k, c := range rp.Targets {
		if c.SnoozedUntil <= now {
			c.SnoozedUntil = 0
		}
		if c.SnoozedUntil != 0 || c.ShowLess != 0 {
			out.Targets[k] = c
		}
	}
	return out
}

// compactChoices: the stored record: a cleared target keeps its time for choiceTombstone (last write wins needs it).
func compactChoices(rp *relPerson, now int64) {
	for k, c := range rp.Targets {
		if c.SnoozedUntil != 0 && c.SnoozedUntil <= now {
			c.SnoozedUntil = 0
			rp.Targets[k] = c
		}
		if c.SnoozedUntil == 0 && c.ShowLess == 0 && c.T < now-choiceTombstone.Milliseconds() {
			delete(rp.Targets, k)
		}
	}
}

// PUT /v1/relevance/person {device?, targets: {target: {snoozed_until?: ms|null, show_less?: 0..3, t}}}: the person's
// synced choices, merged per target (the later t wins; a choice with neither field clears the target).
func (p *Plugin) handlePersonChoices(w http.ResponseWriter, r *http.Request, actor string) {
	if !p.isPerson(actor) {
		fail(w, http.StatusForbidden, "forbidden", "only the person writes their choices")
		return
	}
	var in struct {
		Device string `json:"device"`
		// Fields are raw so that null (clear it) differs from absent (keep it).
		Targets map[string]struct {
			SnoozedUntil json.RawMessage `json:"snoozed_until"`
			ShowLess     json.RawMessage `json:"show_less"`
			T            json.Number     `json:"t"`
		} `json:"targets"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&in); err != nil || len(in.Targets) == 0 {
		fail(w, http.StatusBadRequest, "bad_request", "the body is {device, targets: {<target>: {snoozed_until?, show_less?, t}}}")
		return
	}
	if len(in.Targets) > maxReportTargets {
		fail(w, http.StatusBadRequest, "bad_request", fmt.Sprintf("at most %d targets", maxReportTargets))
		return
	}
	if !validPersonDevice(in.Device) {
		fail(w, http.StatusBadRequest, "bad_request", "device is this device's id (1 to 64 letters, digits, _ . : -; not \"bot\" or \"server\")")
		return
	}
	now := p.clock().UnixMilli()
	for target, c := range in.Targets {
		if !targetPattern.MatchString(target) {
			fail(w, http.StatusBadRequest, "bad_target", fmt.Sprintf("%q is not a target (widget:<app>/<widget>, app:<app>, hub:<bot>.<slug>)", target))
			return
		}
		if n, ok := rawInt(c.ShowLess); !ok || n < 0 || n > 3 {
			fail(w, http.StatusBadRequest, "bad_request", "show_less is 0 to 3, or null")
			return
		}
		if _, ok := rawInt(c.SnoozedUntil); !ok {
			fail(w, http.StatusBadRequest, "bad_request", "snoozed_until is ms since 1970, or null")
			return
		}
	}
	var out *relPerson
	for attempt := 0; ; attempt++ {
		if attempt == 20 {
			writeAppError(w, errContention)
			return
		}
		cur, raw, err := p.readRelPerson(actor)
		if err != nil {
			writeAppError(w, err)
			return
		}
		compactChoices(cur, now)
		for target, c := range in.Targets {
			t := now
			if f, err := c.T.Float64(); c.T != "" && err == nil && f > 0 && int64(f) <= now+eventClockSkew.Milliseconds() {
				t = int64(math.Round(f))
			}
			old, had := cur.Targets[target]
			if had && t < old.T {
				continue
			}
			next := old
			if len(c.SnoozedUntil) > 0 {
				until, _ := rawInt(c.SnoozedUntil) // null: 0, cleared
				next.SnoozedUntil = until
				if next.SnoozedUntil <= now {
					next.SnoozedUntil = 0
				}
			}
			if len(c.ShowLess) > 0 {
				level, _ := rawInt(c.ShowLess)
				next.ShowLess = int(level)
			}
			next.T, next.Device = t, in.Device
			cur.Targets[target] = next
		}
		cur.Rev++
		value, _ := json.Marshal(cur)
		ok, err := p.kvSet(relPersonKey(actor), raw, value, 0)
		if err != nil {
			writeAppError(w, err)
			return
		}
		if ok {
			out = cur
			break
		}
	}
	p.API.PublishWebSocketEvent("relevance_changed", map[string]any{"kind": "person", "rev": out.Rev},
		&model.WebsocketBroadcast{UserId: actor})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "person": pruneChoices(out, now)})
}

// PUT /v1/relevance/device: one device's report (debounced by the device, 5 s): its verdicts per target, its pins
// and "show now"s, the targets that flap, and its engagement counters. Eight devices are kept, the oldest report
// dropped.
func (p *Plugin) handleDeviceReport(w http.ResponseWriter, r *http.Request, actor string) {
	if !p.isPerson(actor) {
		fail(w, http.StatusForbidden, "forbidden", "only the person's devices report")
		return
	}
	var in struct {
		Device relDeviceInfo `json:"device"`
		Engine struct {
			IR      json.Number `json:"ir"`
			Version string      `json:"version"`
		} `json:"engine"`
		Verdicts map[string]json.RawMessage `json:"verdicts"`
		Pins     []string                   `json:"pins"`
		ShownNow map[string]json.RawMessage `json:"shown_now"`
		Flapping []string                   `json:"flapping"`
		Counters map[string]json.RawMessage `json:"counters"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxReportBody)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body: {device: {id, name, form, platform, tz}, engine: {ir, version}, verdicts, pins, shown_now?, flapping?, counters?}")
		return
	}
	if !validPersonDevice(in.Device.ID) {
		fail(w, http.StatusBadRequest, "bad_request", "device.id is this device's id (not \"bot\" or \"server\")")
		return
	}
	if len(in.Verdicts) > maxReportTargets || len(in.Counters) > maxReportTargets || len(in.Pins) > maxReportTargets ||
		len(in.ShownNow) > maxReportTargets || len(in.Flapping) > maxReportTargets {
		fail(w, http.StatusBadRequest, "bad_request", fmt.Sprintf("at most %d targets", maxReportTargets))
		return
	}
	// A bad target is left out and named in rejected; the rest of the report is kept.
	rejected := []map[string]string{}
	reject := func(target, problem string) {
		rejected = append(rejected, map[string]string{"target": target, "error": problem})
	}
	check := func(target string) bool { return targetPattern.MatchString(target) }
	verdicts := map[string]relVerdict{}
	for target, raw := range in.Verdicts {
		if !check(target) {
			reject(target, "not a target (widget:<app>/<widget>, app:<app>, hub:<bot>.<slug>)")
			continue
		}
		v, problem := decodeVerdict(raw)
		if problem != "" {
			reject(target, problem)
			continue
		}
		verdicts[target] = v
	}
	keep := func(list []string) []string {
		out := []string{}
		for _, target := range list {
			if check(target) {
				out = append(out, target)
			} else {
				reject(target, "not a target")
			}
		}
		return out
	}
	shownNow := map[string]int64{}
	for target, raw := range in.ShownNow {
		var n json.Number
		if !check(target) || json.Unmarshal(raw, &n) != nil {
			reject(target, "shown_now is {<target>: ms}")
			continue
		}
		shownNow[target] = clampMs(n)
	}
	ir, _ := in.Engine.IR.Float64()
	rep := relReport{Device: in.Device, Engine: relEngine{IR: int(clampCount(ir, 1000)), Version: trimRunes(in.Engine.Version, 40)},
		Verdicts: verdicts, Pins: keep(in.Pins), ShownNow: shownNow, Flapping: keep(in.Flapping)}
	counters := map[string]relCounter{}
	for target, raw := range in.Counters {
		c, problem := decodeCounter(raw)
		if !check(target) || problem != "" {
			reject(target, "counters: "+problem)
			continue
		}
		counters[target] = c
	}
	now := p.clock()
	rep.ReportedAt = now.UnixMilli()
	rep.Device.Name = trimRunes(rep.Device.Name, 60)
	if rep.Verdicts == nil {
		rep.Verdicts = map[string]relVerdict{}
	}
	if rep.Pins == nil {
		rep.Pins = []string{}
	}
	for attempt := 0; ; attempt++ {
		if attempt == 20 {
			writeAppError(w, errContention)
			return
		}
		cur, raw, err := p.readRelReports(actor)
		if err != nil {
			writeAppError(w, err)
			return
		}
		cur.Devices[rep.Device.ID] = &rep
		for len(cur.Devices) > maxReportDevices {
			ids := sortedDeviceIDs(cur)
			delete(cur.Devices, ids[len(ids)-1])
		}
		value, _ := json.Marshal(cur)
		ok, err := p.kvSet(relReportKey(actor), raw, value, 0)
		if err != nil {
			writeAppError(w, err)
			return
		}
		if ok {
			break
		}
	}
	if in.Counters != nil {
		oldest := now.AddDate(0, 0, -counterDays).Format("2006-01-02")
		kept := map[string]relCounter{}
		for target, c := range counters {
			days := map[string]relDay{}
			for day, n := range c.Days {
				if len(day) == 10 && day >= oldest {
					days[day] = n
				}
			}
			c.Days = days
			kept[target] = c
		}
		before, _ := p.kvGet(relCountersKey(actor, rep.Device.ID))
		value, _ := json.Marshal(kept)
		if string(value) != string(before) {
			// One writer per key (the device itself): a lost race only delays its counters to the next report.
			_, _ = p.kvSet(relCountersKey(actor, rep.Device.ID), before, value, (counterDays+1)*24*time.Hour)
			p.API.PublishWebSocketEvent("relevance_changed", map[string]any{"kind": "counters", "device": rep.Device.ID},
				&model.WebsocketBroadcast{UserId: actor})
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": len(rejected) == 0, "server_time": now.UnixMilli(), "rejected": rejected})
}

// maxReportMs: the largest instant a report may carry (2^53 ms, far past any real date; every platform's number holds it).
const maxReportMs = int64(1) << 53

// clampMs: a reported instant as whole ms in [0, maxReportMs].
func clampMs(n json.Number) int64 {
	f, err := n.Float64()
	if err != nil || math.IsNaN(f) || f <= 0 {
		return 0
	}
	if f >= float64(maxReportMs) {
		return maxReportMs
	}
	return int64(math.Round(f))
}

// clampCount: a reported count in [0, max].
func clampCount(f, max float64) int64 {
	if math.IsNaN(f) || f <= 0 {
		return 0
	}
	if f >= max {
		return int64(max)
	}
	return int64(math.Round(f))
}

// decodeVerdict: one reported verdict, numbers clamped (priority 0..100, until an instant), or the problem.
func decodeVerdict(raw json.RawMessage) (relVerdict, string) {
	var in struct {
		Show     *bool       `json:"show"`
		By       string      `json:"by"`
		Rule     string      `json:"rule"`
		Priority json.Number `json:"priority"`
		Size     string      `json:"size"`
		Reason   string      `json:"reason"`
		Until    json.Number `json:"until"`
		Error    string      `json:"error"`
	}
	if json.Unmarshal(raw, &in) != nil || in.Show == nil {
		return relVerdict{}, "a verdict is {show, by, rule, priority, size?, reason?, until?, error?}"
	}
	pr, _ := in.Priority.Float64()
	v := relVerdict{Show: *in.Show, By: trimRunes(in.By, 16), Rule: trimRunes(in.Rule, 64), Priority: int(clampCount(pr, 100)),
		Size: trimRunes(in.Size, 2), Reason: in.Reason, Error: trimRunes(in.Error, 200)}
	if in.Until != "" {
		v.Until = clampMs(in.Until)
	}
	if utf8.RuneCountInString(v.Reason) > maxReasonRunes {
		v.Reason = string([]rune(v.Reason)[:maxReasonRunes])
	}
	return v, ""
}

// decodeCounter: one target's counters, numbers clamped, or the problem.
func decodeCounter(raw json.RawMessage) (relCounter, string) {
	var in struct {
		Days map[string]struct {
			Seen json.Number `json:"seen"`
			Used json.Number `json:"used"`
		} `json:"days"`
		LastSeen json.Number `json:"last_seen"`
		LastUsed json.Number `json:"last_used"`
	}
	if json.Unmarshal(raw, &in) != nil {
		return relCounter{}, "{days: {date: {seen, used}}, last_seen?, last_used?}"
	}
	c := relCounter{Days: map[string]relDay{}, LastSeen: clampMs(in.LastSeen), LastUsed: clampMs(in.LastUsed)}
	for day, n := range in.Days {
		seen, _ := n.Seen.Float64()
		used, _ := n.Used.Float64()
		c.Days[day] = relDay{Seen: int(clampCount(seen, 1e6)), Used: int(clampCount(used, 1e6))}
	}
	return c, ""
}

// botTarget: the target as its bot names it (hub:<bot>.<slug> → hub:<slug>), or "" when it is not this bot's.
func botTarget(target, bot string, apps map[string]bool) string {
	switch {
	case strings.HasPrefix(target, "hub:"):
		if rest := strings.TrimPrefix(target, "hub:"); strings.HasPrefix(rest, bot+".") {
			return "hub:" + strings.TrimPrefix(rest, bot+".")
		}
	case strings.HasPrefix(target, "app:"):
		if apps[strings.TrimPrefix(target, "app:")] {
			return target
		}
	case strings.HasPrefix(target, "widget:"):
		app, _, _ := strings.Cut(strings.TrimPrefix(target, "widget:"), "/")
		if apps[app] {
			return target
		}
	}
	return ""
}

// GET /v1/relevance?user_id= (a bot): every target of this bot for the person with each device's live verdict, the
// person's choices and 14 days of engagement; only its own targets.
func (p *Plugin) handleBotRelevance(w http.ResponseWriter, actor, user string) {
	if !model.IsValidId(user) {
		fail(w, http.StatusBadRequest, "bad_request", "invalid user_id")
		return
	}
	caller, appErr := p.API.GetUser(actor)
	if appErr != nil || caller == nil || (!caller.IsBot && !p.config().AllowHumanCallers) {
		fail(w, http.StatusForbidden, "forbidden", "only bot accounts read a person's relevance")
		return
	}
	apps := map[string]bool{}
	for _, id := range p.appIDs(user) {
		if rec, _, err := p.readApp(id); err == nil && rec != nil && !rec.Deleted && rec.Bot == actor {
			apps[id] = true
		}
	}
	// Only a bot with something on the person's devices (an app, a Hub widget) learns anything about them.
	hubWidgets := 0
	if x, _, err := p.readHub(user); err == nil && x != nil {
		hubWidgets = len(x.Widgets[actor])
	}
	if len(apps) == 0 && hubWidgets == 0 {
		writeJSON(w, http.StatusOK, map[string]any{"targets": []any{}, "devices": []any{}, "server_time": p.clock().UnixMilli()})
		return
	}
	reports, _, err := p.readRelReports(user)
	if err != nil {
		writeAppError(w, err)
		return
	}
	person, _, _ := p.readRelPerson(user)
	now := p.clock()
	person = pruneChoices(person, now.UnixMilli())
	since := now.AddDate(0, 0, -(engagementDays - 1)).Format("2006-01-02")
	type agg struct {
		devices []map[string]any
		seen    int
		used    int
	}
	targets := map[string]*agg{}
	get := func(t string) *agg {
		if targets[t] == nil {
			targets[t] = &agg{devices: []map[string]any{}}
		}
		return targets[t]
	}
	devices := []map[string]any{}
	for _, id := range sortedDeviceIDs(reports) {
		rep := reports.Devices[id]
		devices = append(devices, map[string]any{"device": rep.Device.ID, "name": rep.Device.Name, "form": rep.Device.Form,
			"platform": rep.Device.Platform, "tz": rep.Device.TZ, "engine": rep.Engine, "reported_at": rep.ReportedAt})
		pins := map[string]bool{}
		for _, t := range rep.Pins {
			pins[t] = true
		}
		flapping := map[string]bool{}
		for _, t := range rep.Flapping {
			flapping[t] = true
		}
		seenHere := map[string]bool{}
		add := func(target string, v *relVerdict) {
			bt := botTarget(target, actor, apps)
			if bt == "" || seenHere[target] {
				return
			}
			seenHere[target] = true
			entry := map[string]any{"device": rep.Device.ID, "name": rep.Device.Name, "form": rep.Device.Form,
				"pinned": pins[target], "reported_at": rep.ReportedAt}
			if v != nil {
				entry["show"], entry["by"], entry["rule"], entry["priority"] = v.Show, v.By, v.Rule, v.Priority
				if v.Size != "" {
					entry["size"] = v.Size
				}
				if v.Reason != "" {
					entry["reason"] = v.Reason
				}
				if v.Until > 0 {
					entry["until"] = v.Until
				}
				if v.Error != "" {
					entry["error"] = v.Error
				}
			}
			if until := rep.ShownNow[target]; until > now.UnixMilli() {
				entry["shown_now_until"] = until
			}
			if flapping[target] {
				entry["flapping"] = true
			}
			get(bt).devices = append(get(bt).devices, entry)
		}
		for target, v := range rep.Verdicts {
			v := v
			add(target, &v)
		}
		for _, target := range rep.Pins {
			add(target, nil)
		}
		for target, c := range p.readCounters(user, id) {
			bt := botTarget(target, actor, apps)
			if bt == "" {
				continue
			}
			a := get(bt)
			for day, n := range c.Days {
				if day >= since {
					a.seen += n.Seen
					a.used += n.Used
				}
			}
		}
	}
	for target, c := range person.Targets {
		if bt := botTarget(target, actor, apps); bt != "" {
			get(bt)
			_ = c
		}
	}
	names := make([]string, 0, len(targets))
	for t := range targets {
		names = append(names, t)
	}
	sort.Strings(names)
	list := []map[string]any{}
	for _, bt := range names {
		a := targets[bt]
		full := bt
		if strings.HasPrefix(bt, "hub:") {
			full = "hub:" + actor + "." + strings.TrimPrefix(bt, "hub:")
		}
		choice := person.Targets[full]
		pc := map[string]any{"show_less": choice.ShowLess, "snoozed_until": nil}
		if choice.SnoozedUntil > 0 {
			pc["snoozed_until"] = choice.SnoozedUntil
		}
		list = append(list, map[string]any{"target": bt, "devices": a.devices, "person": pc,
			"engagement_14d": map[string]int{"seen": a.seen, "used": a.used}})
	}
	writeJSON(w, http.StatusOK, map[string]any{"targets": list, "devices": devices, "server_time": now.UnixMilli()})
}

// pinnedOnDevices: for each target of keys pinned on one of the person's devices, those devices' names.
func (p *Plugin) pinnedOnDevices(user string, keys []string) map[string][]string {
	reports, _, err := p.readRelReports(user)
	if err != nil {
		return nil
	}
	want := map[string]bool{}
	for _, k := range keys {
		want[k] = true
	}
	out := map[string][]string{}
	for _, id := range sortedDeviceIDs(reports) {
		rep := reports.Devices[id]
		for _, t := range rep.Pins {
			if want[t] {
				name := rep.Device.Name
				if name == "" {
					name = rep.Device.ID
				}
				out[t] = append(out[t], name)
			}
		}
	}
	return out
}

// rawInt: a JSON number (or null, absent: 0) as an integer; false for anything else.
func rawInt(raw json.RawMessage) (int64, bool) {
	if len(raw) == 0 || string(raw) == "null" {
		return 0, true
	}
	var f float64
	if json.Unmarshal(raw, &f) != nil {
		return 0, false
	}
	return int64(math.Round(f)), true
}

// MARK: the verification commands (SPEC §8)

const maxWithEvents = 50

// checkRelevanceCommand: a relevance_explain or relevance_snapshot command is about the bot's own targets for the
// person. It answers the args the device gets: the target as the person's devices name it, and the bot.
func (p *Plugin) checkRelevanceCommand(actor, user, action string, args map[string]any) (json.RawMessage, *apiError) {
	bad := func(detail string) *apiError { return &apiError{http.StatusBadRequest, "bad_args", detail} }
	out := map[string]any{"bot": actor}
	if at, has := args["at"]; has && at != nil {
		f, ok := at.(float64)
		if !ok || f < 0 || f > float64(maxReportMs) {
			return nil, bad("at is ms since 1970")
		}
		out["at"] = int64(f)
	}
	ownApp := func(id string) bool {
		rec, _, err := p.readApp(id)
		return err == nil && rec != nil && !rec.Deleted && rec.Bot == actor && rec.User == user
	}
	ownHub := func(slug string) bool {
		x, _, err := p.readHub(user)
		return err == nil && x != nil && x.get(actor, slug) != nil
	}
	surface, _ := args["surface"].(string)
	if action == "relevance_explain" {
		target, _ := args["target"].(string)
		if target == "" {
			return nil, bad("target is widget:<app>/<widget>, app:<app> or hub:<slug>")
		}
		if surface != "" && surface != "apps" && surface != "hub" {
			return nil, bad(`surface is "apps" or "hub"`)
		}
		notMine := &apiError{http.StatusNotFound, "unknown_target", target + " is not one of your targets for this person"}
		switch {
		case strings.HasPrefix(target, "hub:"):
			slug := strings.TrimPrefix(target, "hub:")
			if !widgetIDPattern.MatchString(slug) || !ownHub(slug) {
				return nil, notMine
			}
			target = "hub:" + actor + "." + slug
		case strings.HasPrefix(target, "app:"):
			if id := strings.TrimPrefix(target, "app:"); !validAppID(id) || !ownApp(id) {
				return nil, notMine
			}
		case strings.HasPrefix(target, "widget:"):
			app, widget, ok := strings.Cut(strings.TrimPrefix(target, "widget:"), "/")
			if !ok || !validAppID(app) || !eventWidgetPattern.MatchString(widget) || !ownApp(app) {
				return nil, notMine
			}
		default:
			return nil, bad("target is widget:<app>/<widget>, app:<app> or hub:<slug>")
		}
		out["target"] = target
		if surface != "" {
			out["surface"] = surface
		}
	} else {
		if surface != "apps" && surface != "hub" {
			return nil, bad(`surface is "apps" or "hub"`)
		}
		out["surface"] = surface
		if theme, _ := args["theme"].(string); theme == "light" || theme == "dark" {
			out["theme"] = theme
		}
		hasApps := false
		for _, id := range p.appIDs(user) {
			if ownApp(id) {
				hasApps = true
				break
			}
		}
		x, _, _ := p.readHub(user)
		if !hasApps && (x == nil || len(x.Widgets[actor]) == 0) {
			return nil, &apiError{http.StatusNotFound, "no_targets", "you have no app and no Hub widget for this person"}
		}
	}
	if w, has := args["with"]; has && w != nil {
		with, problem := p.checkWith(w, ownApp, ownHub)
		if problem != nil {
			return nil, problem
		}
		out["with"] = with
	}
	raw, _ := json.Marshal(out)
	return raw, nil
}

// checkWith: hypothetical inputs (SPEC §8) only for the bot's own apps and Hub widgets: {events, data, state}, lists
// of at most maxWithEvents items.
func (p *Plugin) checkWith(w any, ownApp, ownHub func(string) bool) (map[string]any, *apiError) {
	bad := func(detail string) *apiError { return &apiError{http.StatusBadRequest, "bad_args", detail} }
	with, ok := w.(map[string]any)
	if !ok {
		return nil, bad("with is {events?, data?, state?}: lists of {app, …}")
	}
	for key, v := range with {
		if key != "events" && key != "data" && key != "state" {
			return nil, bad("with has events, data and state only (got " + key + ")")
		}
		list, ok := v.([]any)
		if !ok || len(list) > maxWithEvents {
			return nil, bad(fmt.Sprintf("with.%s is a list of at most %d items", key, maxWithEvents))
		}
		for _, item := range list {
			m, ok := item.(map[string]any)
			if !ok {
				return nil, bad("with." + key + " items are objects")
			}
			if at, has := m["at"]; has && at != nil {
				if f, ok := at.(float64); !ok || f < 0 || f > float64(maxReportMs) {
					return nil, bad("with." + key + "[].at is ms since 1970")
				}
			}
			app, _ := m["app"].(string)
			hub, _ := m["hub"].(string)
			switch {
			case key == "data" && hub != "":
				if !widgetIDPattern.MatchString(hub) || !ownHub(hub) {
					return nil, &apiError{http.StatusNotFound, "unknown_target", "with.data: " + hub + " is not one of your Hub widgets"}
				}
			case app != "":
				if !validAppID(app) || !ownApp(app) {
					return nil, &apiError{http.StatusNotFound, "unknown_target", "with." + key + ": " + app + " is not one of your apps for this person"}
				}
			default:
				return nil, bad("with." + key + " items name their app (or, for data, a Hub widget: hub)")
			}
			if key == "events" {
				if t, _ := m["type"].(string); !eventTypePattern.MatchString(t) {
					return nil, bad("with.events[].type is an event type")
				}
			}
			if key == "state" || (key == "data" && hub == "") {
				if k, _ := m["key"].(string); !validDataKey(k) {
					return nil, bad("with." + key + "[].key is a data or state key")
				}
			}
		}
	}
	return with, nil
}
