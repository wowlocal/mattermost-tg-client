package main

// Live Activity pushes (docs/relay-live-activity.md, "Push updates" and "Review and decisions" 2, 3, 7, 10, 11, 15):
// the person's Relay registers its one app-wide agent activity (its ActivityKit push token) and says who drives it;
// the plugin follows what it sees of the person's agent tasks and pushes the activity's new content through APNs
// while Relay is suspended.
//
//	client POST   /v2/live-activities {device_id, activity_id, token, environment, bundle_id,
//	              frequent_pushes_enabled, driver?, content?}                       {ok, push}
//	client POST   /v2/live-activities/{device_id}/driver {driver: app|server, activity_id?, content?}
//	client DELETE /v2/live-activities/{device_id}?activity_id=…                     the activity ended
//	client GET    /v2/live-activities                                               this person's (DEBUG; tokens cut)
//
// - The driver (decision 2) is per device: the app says "server" inside its background task at didEnterBackground
//   (with the content it just showed, the baseline the plugin goes on from) and "app" when it is active again.
//   Steps and other moves are pushed at priority 5 only while the server drives, at most one per 15 s
//   (coalesced: the newest content goes when the window ends), apns-expiration 0. Needs-you, confirm and done are
//   pushed at priority 10 whoever drives (the device orders by aps.timestamp, decision 3), with ~1 h expiration;
//   needs-you and confirm carry the generic alert «Виталику нужны вы» only while the server drives (the app makes
//   its own otherwise, decision 8). Done ends the activity (`event: end`, dismissal in 15 min) a moment after the
//   chat's finished progress post, so the bot's answer can come with it.
// - What the plugin sees: the bot's commands (task, title, the cloud browser taking the site), its hand-overs and
//   confirmations (hand_over with args.confirm), their ends, and the chat's relay_progress posts and the bot's
//   answer in its DM with the person (MessageHasBeenPosted / Updated).
// - Every push carries the server's event time as aps.timestamp and in the content's `u`.
// - The APNs key stays in org.relaychat.calls: the pushes go through its /apns/send (plugin to plugin, livepush.go).
// - Privacy: the content's two tiers are Phase A's; the plugin never adds words the chat did not already carry.

import (
	"bytes"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
	"github.com/mattermost/mattermost/server/public/plugin"
)

const (
	liveIndexKey     = "la-users"
	maxLiveDevices   = 4
	liveRecordTTL    = 13 * time.Hour // an activity lives 8 h, then up to 4 h on the lock screen
	liveStepEvery    = 15 * time.Second
	liveDoneWait     = 3 * time.Second
	liveTransitionTT = time.Hour
	liveDismissAfter = 15 * time.Minute
	liveStaleAfter   = 10 * time.Minute
	livePushLog      = 12

	driverApp    = "app"
	driverServer = "server"
)

// What a change of the content asks for.
const (
	liveNone = iota
	// liveStep: the step's words or count (priority 5, while the server drives, coalesced).
	liveStep
	// liveMove: another state or front task (priority 5, while the server drives, at once).
	liveMove
	// liveWanted: needs you or confirm (priority 10, whoever drives).
	liveWanted
	// liveDone: done (priority 10, whoever drives; ends the activity), after liveDoneWait.
	liveDone
	// An idle cloud tab is gone. Retire only that tab's stale activity.
	liveRetire
)

// liveActivity: one device's registered activity.
type liveActivity struct {
	ActivityID  string           `json:"activity_id"`
	Token       string           `json:"token"`
	Environment string           `json:"environment"`
	BundleID    string           `json:"bundle_id"`
	Frequent    bool             `json:"frequent"`
	Driver      string           `json:"driver"`
	SessionID   string           `json:"session_id,omitempty"`
	Registered  int64            `json:"registered"`
	Content     *activityContent `json:"content,omitempty"`
	// Answer, AnswerAt (ms): the front bot's last plain post in the chat (the answer a done shows).
	Answer   string `json:"answer,omitempty"`
	AnswerAt int64  `json:"answer_at,omitempty"`
	// Progress (ms): the newest progress post write seen (the hook's calls may come out of order).
	Progress int64 `json:"progress,omitempty"`
	// DriverSeq: the app's order of its driver changes (a later request may arrive first; an older one is ignored).
	DriverSeq int64 `json:"driver_seq,omitempty"`
	// Pending: the push class waiting in a timer (done, a step), so a plugin restart sends it (liveRearm).
	Pending int `json:"pending,omitempty"`
	// Ended: the plugin pushed the end; nothing more goes to this activity.
	Ended         bool `json:"ended,omitempty"`
	RecoveredDone bool `json:"recovered_done,omitempty"`
	// LastPush (ms) and LastStamp (s, the last aps.timestamp: each push's is later than the one before).
	LastPush  int64    `json:"last_push,omitempty"`
	LastStamp int64    `json:"last_stamp,omitempty"`
	Pushes    []string `json:"pushes,omitempty"`
}

type liveDevices map[string]*liveActivity

// liveState: the in-memory side (the people with an activity, for the post hook; the coalescing timers).
type liveState struct {
	mu     sync.Mutex
	users  map[string]bool
	loaded bool
	timers map[string]*time.Timer
	// flushing: one flush at a time per device (each push's aps.timestamp is later than the one before).
	flushing map[string]*sync.Mutex
	// stopped: OnDeactivate ran; no new goroutine or timer starts.
	stopped bool
	wg      sync.WaitGroup
	// Test seams: zero means the defaults.
	stepEvery time.Duration
	doneWait  time.Duration
	pusher    livePusher
}

func liveKey(user string) string { return "la:" + user }

func (p *Plugin) liveStepEvery() time.Duration {
	if p.live.stepEvery > 0 {
		return p.live.stepEvery
	}
	return liveStepEvery
}

func (p *Plugin) liveDoneWait() time.Duration {
	if p.live.doneWait > 0 {
		return p.live.doneWait
	}
	return liveDoneWait
}

func (p *Plugin) liveGo(f func()) {
	p.live.mu.Lock()
	if p.live.stopped {
		p.live.mu.Unlock()
		return
	}
	p.live.wg.Add(1)
	p.live.mu.Unlock()
	go func() {
		defer p.live.wg.Done()
		f()
	}()
}

// MARK: The store

func (p *Plugin) readLive(user string) (liveDevices, []byte) {
	raw, err := p.kvGet(liveKey(user))
	if err != nil || raw == nil {
		return liveDevices{}, nil
	}
	devices := liveDevices{}
	if json.Unmarshal(raw, &devices) != nil {
		return liveDevices{}, raw
	}
	return devices, raw
}

// updateLive changes the person's registrations by compare-and-set; change says whether it changed anything.
func (p *Plugin) updateLive(user string, change func(devices liveDevices) bool) (liveDevices, error) {
	for range 20 {
		devices, raw := p.readLive(user)
		if !change(devices) {
			return devices, nil
		}
		var value []byte
		if len(devices) > 0 {
			value, _ = json.Marshal(devices)
		}
		var ok bool
		var err error
		if value == nil {
			if raw == nil {
				return devices, nil
			}
			ok, err = p.kvSet(liveKey(user), raw, nil, 0)
		} else {
			ok, err = p.kvSet(liveKey(user), raw, value, liveRecordTTL)
		}
		if err != nil {
			return nil, err
		}
		if ok {
			p.liveIndex(user, len(devices) > 0)
			return devices, nil
		}
	}
	return nil, errContention
}

// liveIndex keeps the people with a registration (the post hook's first check, kept in memory too).
func (p *Plugin) liveIndex(user string, present bool) {
	p.liveUsers() // loaded first
	p.live.mu.Lock()
	had := p.live.users[user]
	if had == present {
		p.live.mu.Unlock()
		return
	}
	if present {
		p.live.users[user] = true
	} else {
		delete(p.live.users, user)
	}
	p.live.mu.Unlock()
	for range 20 {
		raw, _ := p.kvGet(liveIndexKey)
		var users []string
		_ = json.Unmarshal(raw, &users)
		next := users[:0:0]
		for _, u := range users {
			if u != user {
				next = append(next, u)
			}
		}
		if present {
			next = append(next, user)
		}
		var value []byte
		if len(next) > 0 {
			value, _ = json.Marshal(next)
		}
		if ok, err := p.kvSet(liveIndexKey, raw, value, 0); err != nil || ok {
			return
		}
	}
}

// liveUsers: the people with a registration (read from the KV once per plugin start).
func (p *Plugin) liveUsers() map[string]bool {
	p.live.mu.Lock()
	defer p.live.mu.Unlock()
	if !p.live.loaded {
		p.live.loaded = true
		p.live.users = map[string]bool{}
		raw, _ := p.kvGet(liveIndexKey)
		var users []string
		_ = json.Unmarshal(raw, &users)
		for _, u := range users {
			p.live.users[u] = true
		}
	}
	return p.live.users
}

// liveAny: anyone has a registration (the post hook's first, cheapest check).
func (p *Plugin) liveAny() bool {
	p.liveUsers()
	p.live.mu.Lock()
	defer p.live.mu.Unlock()
	return len(p.live.users) > 0
}

func (p *Plugin) hasLive(user string) bool {
	users := p.liveUsers()
	p.live.mu.Lock()
	defer p.live.mu.Unlock()
	return users[user]
}

// MARK: The routes

type liveInput struct {
	DeviceID    string `json:"device_id"`
	ActivityID  string `json:"activity_id"`
	Token       string `json:"token"`
	Environment string `json:"environment"`
	BundleID    string `json:"bundle_id"`
	Frequent    *bool  `json:"frequent_pushes_enabled"`
	Driver      string `json:"driver"`
	// Seq: the app's increasing number for its driver changes (milliseconds), 0 from an app that sends none.
	Seq     int64            `json:"seq"`
	Content *activityContent `json:"content"`
}

func (p *Plugin) serveLiveActivities(c *plugin.Context, w http.ResponseWriter, r *http.Request, actor, path string) {
	rest := strings.TrimPrefix(strings.TrimPrefix(path, "/v2/live-activities"), "/")
	device, verb, _ := strings.Cut(rest, "/")
	switch {
	case rest == "" && r.Method == http.MethodPost:
		p.handleLiveRegister(c, w, r, actor)
	case rest == "" && r.Method == http.MethodGet:
		p.handleLiveList(w, actor)
	case device != "" && verb == "" && r.Method == http.MethodDelete:
		p.handleLiveDelete(w, r, actor, device)
	case device != "" && verb == "driver" && r.Method == http.MethodPost:
		p.handleLiveDriver(w, r, actor, device)
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

func validLiveToken(token string) bool {
	if len(token) < 64 || len(token) > 400 || len(token)%2 != 0 {
		return false
	}
	for _, r := range token {
		if !(r >= '0' && r <= '9' || r >= 'a' && r <= 'f') {
			return false
		}
	}
	return true
}

func validBundle(id string) bool {
	if id == "" || len(id) > 155 {
		return false
	}
	for _, r := range id {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '.' || r == '-') {
			return false
		}
	}
	return true
}

func decodeLiveInput(w http.ResponseWriter, r *http.Request) (*liveInput, bool) {
	var in liveInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return nil, false
	}
	if in.Driver != "" && in.Driver != driverApp && in.Driver != driverServer {
		fail(w, http.StatusBadRequest, "bad_request", "driver is app or server")
		return nil, false
	}
	if in.Content != nil {
		normalized := in.Content.normalized()
		in.Content = &normalized
	}
	return &in, true
}

func (d *liveActivity) resetTurn() {
	d.Answer, d.AnswerAt, d.Progress, d.RecoveredDone = "", 0, 0, false
}

// A device leaving the foreground can repeat a snapshot of a finished
// cloud task. Retain the completion only for the same generation. Always
// apply the latest lock screen preferences, including when details go off.
func (p *Plugin) liveAdoptContent(user string, d *liveActivity, content *activityContent) {
	if d.Ended || content == nil {
		return
	}
	old := d.Content
	if old != nil && old.State == actDone && old.Stopped > 0 && old.Task != "" &&
		content.State == actCloud && old.Task == content.Task && old.Account == content.Account &&
		old.Site == content.Site && content.Started > 0 && content.Started <= old.Stopped &&
		old.More == 0 && content.More == 0 && content.BackgroundTabs == 0 && !content.Playing &&
		p.liveCloudQuiet(user, old, false) {
		old.LockDetails = content.LockDetails
		old.Updated = max(old.Updated, content.Updated)
		old.Playing, old.BackgroundTabs = content.Playing, content.BackgroundTabs
		if !old.LockDetails {
			old.Message, old.Step, old.Summary, old.Title = "", "", "", ""
			d.Answer, d.AnswerAt = "", 0
		}
		d.RecoveredDone = true
		if d.Driver == driverServer {
			d.Pending = liveDone
		}
		return
	}
	if old != nil && (old.Account != content.Account || old.Task != content.Task || old.Started != content.Started || old.Site != content.Site) {
		d.resetTurn()
		d.Pending = liveNone
	}
	d.Content = content
	d.RecoveredDone = false
}

// A state-only mailbox may contain cookies even when there are no pages
// to reopen. Never touch that mailbox. Guard the device state on a KV
// failure, a new command, another owner, or a request for the person.
func (p *Plugin) liveCloudQuiet(user string, c *activityContent, idleOnly bool) bool {
	if c == nil || c.More != 0 || c.BackgroundTabs != 0 || c.Playing {
		return false
	}
	bot, task, ok := strings.Cut(c.Task, "/")
	if !ok || bot == "" || task == "" {
		return false
	}
	t := p.readCloudTask(user, bot, task)
	if t == nil || t.OnPhone || t.LocalDevice != "" || t.Site == "" || (c.Site != "" && c.Site != t.Site) {
		return false
	}
	r, _, err := p.rawRoute(user, t.Site)
	if err != nil || r == nil || !r.CloudFirst {
		return false
	}
	if idleOnly {
		if r.State != routePhone || len(r.Tasks) > 0 || (r.Reason != "idle_end" && r.Reason != "task_end") {
			return false
		}
	} else {
		if r.State == routeCloud {
			idx := r.taskIndex(bot, task)
			if idx < 0 || r.Since/1000 > c.Stopped || r.Tasks[idx].LastCommandAt/1000 > c.Stopped ||
				r.Tasks[idx].Handover != nil || r.Tasks[idx].Choice != nil {
				return false
			}
		} else if r.State != routePhone || len(r.Tasks) > 0 || r.Failed != "" {
			return false
		}
	}
	wait, err := p.kvGet(handOverTaskKey(user, bot, task))
	if err != nil || len(wait) != 0 {
		return false
	}
	raw, err := p.kvGet(openKey(user, bot, task))
	var ids []string
	return err == nil && (raw == nil || (json.Unmarshal(raw, &ids) == nil && len(ids) == 0))
}

func (p *Plugin) liveIdleCloud(user string, d *liveActivity) bool {
	return d != nil && !d.Ended && d.Driver == driverServer && d.Content != nil &&
		d.Content.State == actCloud && p.liveCloudQuiet(user, d.Content, true)
}

func (p *Plugin) liveCheckDisplay(user, device string, d *liveActivity) {
	if d == nil || d.Ended || d.Driver != driverServer || d.Content == nil {
		return
	}
	if d.Pending == liveDone && d.Content.State == actDone {
		p.liveSchedule(user, device, liveDone)
	} else if d.Content.State == actCloud {
		p.liveGo(func() { p.liveFlush(user, device, liveRetire) })
	}
}

func (p *Plugin) liveCloudReleased(user string) {
	if !p.hasLive(user) {
		return
	}
	devices, _ := p.readLive(user)
	for device, d := range devices {
		if d.Content != nil && d.Content.State == actCloud {
			p.liveCheckDisplay(user, device, d)
		}
	}
}

// POST /v2/live-activities: a device's activity and its push token (again when the token or the setting changes).
func (p *Plugin) handleLiveRegister(c *plugin.Context, w http.ResponseWriter, r *http.Request, actor string) {
	in, ok := decodeLiveInput(w, r)
	if !ok {
		return
	}
	token := strings.ToLower(in.Token)
	if !validID(in.DeviceID) || !validID(in.ActivityID) || !validLiveToken(token) ||
		(in.Environment != "sandbox" && in.Environment != "production") || !validBundle(in.BundleID) {
		fail(w, http.StatusBadRequest, "bad_request", "device_id, activity_id, token (hex), environment (sandbox or production) and bundle_id are required")
		return
	}
	session := ""
	if c != nil {
		session = c.SessionId
	}
	now := p.clock().UnixMilli()
	stale := false
	devices, err := p.updateLive(actor, func(devices liveDevices) bool {
		old := devices[in.DeviceID]
		stale = old != nil && in.Seq > 0 && in.Seq < old.DriverSeq
		if stale {
			return false
		}
		d := &liveActivity{ActivityID: in.ActivityID, Token: token, Environment: in.Environment, BundleID: in.BundleID,
			Driver: driverApp, SessionID: session, Registered: now}
		if old != nil && old.ActivityID == in.ActivityID {
			// The same activity: a new token or setting keeps what the plugin knows of it.
			kept := *old
			kept.Token, kept.Environment, kept.BundleID, kept.SessionID, kept.Registered = token, in.Environment, in.BundleID, session, now
			d = &kept
		}
		if in.Frequent != nil {
			d.Frequent = *in.Frequent
		}
		if in.Driver != "" && (in.Seq == 0 || in.Seq >= d.DriverSeq) {
			d.Driver = in.Driver
			d.DriverSeq = max(d.DriverSeq, in.Seq)
		}
		p.liveAdoptContent(actor, d, in.Content)
		// One registration per token: a device id that changed (a reinstall) leaves no twin.
		for id, other := range devices {
			if id != in.DeviceID && other.Token == token {
				delete(devices, id)
			}
		}
		devices[in.DeviceID] = d
		for len(devices) > maxLiveDevices {
			oldest := ""
			for id, x := range devices {
				if oldest == "" || x.Registered < devices[oldest].Registered {
					oldest = id
				}
			}
			delete(devices, oldest)
		}
		return true
	})
	if err != nil || devices == nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the registration could not be stored")
		return
	}
	if !stale {
		p.liveCancel(actor, in.DeviceID)
		p.liveCheckDisplay(actor, in.DeviceID, devices[in.DeviceID])
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "push": p.livePushConfigured(), "driver": devices[in.DeviceID].Driver})
}

// POST /v2/live-activities/{device_id}/driver: who updates the activity now; with "server", the content the app
// last showed (the plugin goes on from it).
func (p *Plugin) handleLiveDriver(w http.ResponseWriter, r *http.Request, actor, device string) {
	in, ok := decodeLiveInput(w, r)
	if !ok {
		return
	}
	if in.Driver == "" {
		fail(w, http.StatusBadRequest, "bad_request", "driver is app or server")
		return
	}
	found, stale := false, false
	current := in.Driver
	devices, err := p.updateLive(actor, func(devices liveDevices) bool {
		d := devices[device]
		if d == nil || (in.ActivityID != "" && in.ActivityID != d.ActivityID) {
			return false
		}
		found = true
		if in.Seq > 0 && in.Seq < d.DriverSeq {
			// An older change that arrived late (background, foreground, background in quick succession).
			stale, current = true, d.Driver
			return false
		}
		stale, current = false, in.Driver
		d.DriverSeq = max(d.DriverSeq, in.Seq)
		d.Driver = in.Driver
		p.liveAdoptContent(actor, d, in.Content)
		if in.Content != nil {
			d.LastStamp = max(d.LastStamp, in.Content.Updated)
		}
		return true
	})
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the driver could not be stored")
		return
	}
	if !found {
		fail(w, http.StatusNotFound, "not_found", "no such activity on this device")
		return
	}
	if !stale && in.Driver == driverServer {
		p.liveCheckDisplay(actor, device, devices[device])
	}
	if !stale && in.Driver == driverApp {
		p.liveCancel(actor, device) // the app updates it now: a coalesced step is dropped
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "driver": current, "stale": stale})
}

// DELETE /v2/live-activities/{device_id}?activity_id=: the activity ended on the device.
func (p *Plugin) handleLiveDelete(w http.ResponseWriter, r *http.Request, actor, device string) {
	activity := r.URL.Query().Get("activity_id")
	_, err := p.updateLive(actor, func(devices liveDevices) bool {
		d := devices[device]
		if d == nil || (activity != "" && activity != d.ActivityID) {
			return false
		}
		delete(devices, device)
		return true
	})
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the registration could not be removed")
		return
	}
	p.liveCancel(actor, device)
	w.WriteHeader(http.StatusNoContent)
}

// GET /v2/live-activities: the person's registrations as the plugin sees them (the DEBUG remote; tokens cut).
func (p *Plugin) handleLiveList(w http.ResponseWriter, actor string) {
	devices, _ := p.readLive(actor)
	out := map[string]any{}
	for id, d := range devices {
		view := *d
		if len(view.Token) > 8 {
			view.Token = view.Token[:8] + "…"
		}
		view.SessionID = ""
		out[id] = view
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "push": p.livePushConfigured(), "activities": out})
}

// MARK: Events

// liveEvent: what the plugin saw, for one person.
type liveEvent struct {
	at      time.Time
	bot     string
	botName string
	// task: the bot's task id ("" for its default task); the content's task is bot/task.
	task    string
	title   string
	action  string
	cloud   bool
	site    string
	message string
	confirm bool
	lang    string
}

func (e liveEvent) key() string { return e.bot + "/" + e.task }

// liveApply runs change on every live registration of the person (each its own content) and pushes what changed.
func (p *Plugin) liveApply(user string, change func(d *liveActivity, c *activityContent) int) {
	if !p.hasLive(user) {
		return
	}
	classes := map[string]int{}
	_, err := p.updateLive(user, func(devices liveDevices) bool {
		clear(classes)
		changed := false
		for id, d := range devices {
			if d.Ended {
				continue
			}
			var c activityContent
			if d.Content != nil {
				c = *d.Content
			}
			before := c
			answer, answerAt, progress := d.Answer, d.AnswerAt, d.Progress
			class := change(d, &c)
			if before.Task != "" && (before.Task != c.Task || before.Account != c.Account ||
				(before.State == actDone && c.State != actDone)) {
				d.resetTurn()
			}
			c = c.normalized()
			if d.Answer != answer || d.AnswerAt != answerAt || d.Progress != progress {
				changed = true
			}
			if class == liveNone || c.sameView(before) {
				continue
			}
			d.Content = &c
			classes[id] = class
			if class == liveWanted || class == liveDone || d.Driver == driverServer {
				d.Pending = max(d.Pending, class)
			}
			changed = true
		}
		return changed
	})
	if err != nil {
		p.API.LogWarn("relay browser: live activity not updated", "error", err.Error())
		return
	}
	for device, class := range classes {
		p.liveSchedule(user, device, class)
	}
}

// liveFront makes the event's task the content's front task: a new content for another task, unless the person
// is wanted on the content's task (needs you, confirm: the oldest request stays in front, RelayActivityModel.front).
// False when the content keeps its task.
func liveFront(c *activityContent, e liveEvent) bool {
	key := e.key()
	if c.Task == key {
		if e.title != "" {
			c.Title = e.title
		}
		return true
	}
	if c.Task != "" && c.wantsPerson() {
		return false
	}
	lang := c.Lang
	if e.lang != "" {
		lang = e.lang
	}
	*c = activityContent{State: actWorking, Account: c.Account, Task: key, Bot: e.botName, Started: e.at.Unix(),
		More: c.More, BackgroundTabs: c.BackgroundTabs, Playing: c.Playing, Lang: lang, LockDetails: c.LockDetails,
		Title: e.title}
	return true
}

// liveCommand: a bot's command for the person (createCommand's hook, after the record is stored and dispatched).
func (p *Plugin) liveCommand(cmd *newCommand, rec *commandRecord) {
	if !p.hasLive(rec.User) {
		return
	}
	e := liveEvent{at: time.UnixMilli(rec.Created), bot: rec.Bot, botName: displayName(cmd.caller), task: rec.Task,
		title: rec.TaskTitle, action: rec.Action, lang: rec.Lang}
	if rec.Action == "hand_over" {
		var args struct {
			Reason  string `json:"reason"`
			Message string `json:"message"`
			Confirm *struct {
				Title string `json:"title"`
			} `json:"confirm"`
		}
		_ = json.Unmarshal(cmd.in.Args, &args)
		e.confirm = rec.Confirm
		e.message = args.Message
		if e.message == "" {
			e.message = args.Reason
		}
		if rec.Confirm && args.Confirm != nil {
			e.message = args.Confirm.Title
		}
	}
	if cur := p.liveReadCommand(rec.ID); cur != nil && cur.Cloud && cur.Site != "" && (cur.Target != "" || cur.State == stateHeld) {
		e.cloud, e.site = true, cur.Site
	}
	p.liveGo(func() {
		p.liveApply(rec.User, func(d *liveActivity, c *activityContent) int {
			return liveOnCommand(d, c, e)
		})
	})
}

func (p *Plugin) liveReadCommand(id string) *commandRecord {
	if id == "" {
		return nil
	}
	cur, _, _ := p.readCommand(id)
	return cur
}

// liveRefusedHandOver: a hand-over refused because no Relay of the person is online (iOS suspended it, and its
// WebSocket is gone): the Live Activity still says the bot needs the person, which is what brings them back (the
// bot's presence wake then sends it again).
func (p *Plugin) liveRefusedHandOver(cmd *newCommand) {
	if cmd.in.Action != "hand_over" || cmd.caller == nil || !p.hasLive(cmd.in.UserID) {
		return
	}
	rec := &commandRecord{Bot: cmd.caller.Id, User: cmd.in.UserID, Channel: cmd.in.ChannelID, Action: cmd.in.Action,
		Created: p.clock().UnixMilli(), Task: cmd.in.Task, TaskTitle: cmd.in.TaskTitle}
	rec.Confirm, rec.Lang = confirmArgs(cmd.in.Action, cmd.in.Args)
	p.liveCommand(cmd, rec)
}

func liveOnCommand(d *liveActivity, c *activityContent, e liveEvent) int {
	if e.action == "widget_report" || e.action == "app_report" {
		return liveNone
	}
	if e.action == "hand_over" {
		if !liveFront(c, e) {
			return liveNone
		}
		state, icon := actNeeds, "✋"
		if e.confirm {
			state, icon = actConfirm, "?"
		}
		message := strings.TrimSpace(e.message)
		if c.State == state {
			// The same request again (a bot retrying a refused hand-over): no new alert. Another request's words go
			// out quietly.
			if message == "" || c.Message == truncateBytes(message, actLimitMessage) {
				return liveNone
			}
			c.Message, c.Updated = message, e.at.Unix()
			return liveMove
		}
		c.State, c.Icon = state, icon
		c.Stopped = e.at.Unix()
		c.Message = message
		c.Updated = e.at.Unix()
		return liveWanted
	}
	if e.action == "close" || e.action == "status" || isAgentControl(e.action) {
		return liveNone // nothing the page does
	}
	if !liveFront(c, e) {
		return liveNone
	}
	c.Updated = e.at.Unix()
	if c.wantsPerson() {
		return liveNone // the request stands until the person answers it
	}
	switch {
	case e.cloud:
		c.State, c.Icon, c.Stopped = actCloud, "☁️", 0
		c.Site = e.site
	case d.Driver == driverServer:
		// The phone is suspended: the command waits for the person to come back.
		if c.State != actPaused {
			c.State, c.Stopped = actPaused, e.at.Unix()
		}
	default:
		c.State, c.Stopped = actWorking, 0
	}
	return liveMove
}

// liveHandOverEnded: the person ended a hand-over (on the device; the app drives then, so this is mostly bookkeeping).
func (p *Plugin) liveHandOverEnded(h *handOverRecord) {
	if h.Kind != kindHandOver || (h.State != "done" && h.State != "declined") || !p.hasLive(h.User) {
		return
	}
	key := h.Bot + "/" + h.Task
	at := time.UnixMilli(h.Ended)
	p.liveGo(func() {
		p.liveApply(h.User, func(d *liveActivity, c *activityContent) int {
			if c.Task != key || !c.wantsPerson() {
				return liveNone
			}
			c.State, c.Icon, c.Stopped, c.Message, c.Updated = actWorking, "", 0, "", at.Unix()
			return liveMove
		})
	})
}

// MARK: The chat (relay_progress posts and the bot's answer in its DM with the person)

type progressPost struct {
	V        int    `json:"v"`
	State    string `json:"state"`
	Lang     string `json:"lang"`
	Started  int64  `json:"started"`
	Finished int64  `json:"finished"`
	Updated  int64  `json:"updated"`
	Summary  string `json:"summary"`
	Current  *struct {
		Icon string `json:"icon"`
		Text string `json:"text"`
	} `json:"current"`
	Steps []struct {
		Kind  string `json:"kind"`
		Quiet bool   `json:"quiet"`
		N     int    `json:"n"`
	} `json:"steps"`
}

// parseProgress: a post's relay_progress (an object, or that object as a JSON string), nil without one.
func parseProgress(post *model.Post) *progressPost {
	raw := post.GetProp("relay_progress")
	if raw == nil {
		return nil
	}
	var data []byte
	if s, ok := raw.(string); ok {
		data = []byte(s)
	} else {
		data, _ = json.Marshal(raw)
	}
	var pp progressPost
	if json.Unmarshal(data, &pp) != nil || (pp.V != 0 && pp.V != 1) {
		return nil
	}
	if pp.State == "" {
		pp.State = "running"
	}
	if pp.Updated == 0 {
		pp.Updated = post.UpdateAt
	}
	if pp.Current != nil {
		pp.Current.Text = strings.TrimSpace(strings.NewReplacer("\n", " ", "\r", " ").Replace(pp.Current.Text))
		pp.Current.Icon = strings.TrimSpace(pp.Current.Icon)
		if pp.Current.Icon == "" {
			pp.Current.Icon = "⚙️"
		}
	}
	return &pp
}

// steps counts like the app: running, the steps that are neither quiet nor notes; finished, every step but notes.
func (pp *progressPost) steps(finished bool) int {
	n := 0
	for _, s := range pp.Steps {
		if s.Kind == "note" || (!finished && s.Quiet) {
			continue
		}
		n += max(1, s.N)
	}
	return n
}

func (p *Plugin) MessageHasBeenPosted(_ *plugin.Context, post *model.Post) {
	p.livePost(post)
}

func (p *Plugin) MessageHasBeenUpdated(_ *plugin.Context, newPost, _ *model.Post) {
	p.livePost(newPost)
}

// livePost: a bot's post in its DM with a person who has an activity: its progress, or its answer.
func (p *Plugin) livePost(post *model.Post) {
	if post == nil || post.DeleteAt != 0 || post.Type != "" || !p.liveAny() {
		return
	}
	if post.GetProp(noteProp) != nil {
		return // the plugin's own note
	}
	channel, appErr := p.API.GetChannel(post.ChannelId)
	if appErr != nil || channel == nil || channel.Type != model.ChannelTypeDirect {
		return
	}
	person := channel.GetOtherUserIdForDM(post.UserId)
	if person == "" || person == post.UserId || !p.hasLive(person) {
		return
	}
	bot, appErr := p.API.GetUser(post.UserId)
	if appErr != nil || bot == nil || !bot.IsBot {
		return
	}
	at := p.clock()
	// Only a bot that drives this person's browser speaks for the activity: its task is the front one (checked per
	// device), or its browser session in this chat is with this person (bound by a recent command).
	bound := p.boundPerson(bot.Id, post.ChannelId) == person
	// An agent DM can contain several turns in independent topics.
	channelID, rootID := post.ChannelId, post.RootId
	matches := func(c *activityContent) bool {
		id, task, ok := strings.Cut(c.Task, "/")
		if !ok || id != bot.Id || task == "" {
			return rootID == ""
		}
		item := p.readCloudTask(person, id, task)
		if item == nil || item.Channel == "" {
			return rootID == ""
		}
		return item.Channel == channelID && item.Root == rootID
	}
	if pp := parseProgress(post); pp != nil {
		botName := displayName(bot)
		p.liveGo(func() {
			p.liveApply(person, func(d *liveActivity, c *activityContent) int {
				if (c.Task == "" && !bound) || !matches(c) {
					return liveNone
				}
				return liveOnProgress(d, c, bot.Id, botName, pp, at)
			})
		})
		return
	}
	answer := firstLine(post.Message)
	if answer == "" {
		return
	}
	p.liveGo(func() {
		p.liveApply(person, func(d *liveActivity, c *activityContent) int {
			if (c.Task == "" && !bound) || (c.Task != "" && botOf(c.Task) != bot.Id) || !matches(c) {
				return liveNone
			}
			if d.RecoveredDone && !c.LockDetails {
				return liveNone
			}
			d.Answer, d.AnswerAt = truncateBytes(answer, actLimitMessage), at.UnixMilli()
			if c.State == actDone && c.Message == "" {
				c.Message = d.Answer
				return liveDone // the done waiting for it takes it along
			}
			return liveNone
		})
	})
}

func liveOnProgress(d *liveActivity, c *activityContent, bot, botName string, pp *progressPost, at time.Time) int {
	if c.Task == "" {
		*c = activityContent{State: actWorking, Account: c.Account, Task: bot + "/", Bot: botName, Started: pp.Started / 1000,
			Lang: c.Lang, LockDetails: c.LockDetails, BackgroundTabs: c.BackgroundTabs, Playing: c.Playing}
	}
	if botOf(c.Task) != bot || c.State == actDone {
		return liveNone
	}
	// An earlier turn's post (an edit of it, seen now) is left out. The post's `started` is its segment's first step,
	// which may be long before the task's first command (other tools first, a second task in the same post), so a
	// post written since the task started counts whatever its start.
	if c.Started > 0 && pp.Updated > 0 && pp.Updated/1000 < c.Started-60 {
		return liveNone
	}
	if c.Started > 0 && pp.Updated == 0 && pp.Started > 0 && pp.Started/1000 < c.Started-60 {
		return liveNone
	}
	if pp.Updated > 0 && pp.Updated < d.Progress {
		return liveNone // an older write of the post, seen late
	}
	d.Progress = max(d.Progress, pp.Updated)
	if pp.Lang == "ru" || pp.Lang == "en" {
		c.Lang = pp.Lang
	}
	c.Updated = at.Unix()
	if pp.State != "running" {
		c.State = actDone
		c.Icon = "✓"
		if pp.State == "failed" {
			c.Icon = "⚠️"
		}
		finished := at.Unix()
		if pp.Finished > 0 {
			finished = pp.Finished / 1000
		}
		c.Stopped = max(c.Started, finished)
		c.Steps = pp.steps(true)
		c.Summary = strings.TrimSpace(pp.Summary)
		if c.Summary == "" {
			c.Summary = summaryText(c.Steps, float64(max(0, pp.Finished-pp.Started))/1000.0, pp.Lang, pp.State)
		}
		c.Step = ""
		c.Message = ""
		if d.Answer != "" && d.AnswerAt >= pp.Started {
			c.Message = d.Answer
		}
		return liveDone
	}
	before := c.Step
	if pp.Current != nil && pp.Current.Text != "" {
		c.Step, c.Icon = pp.Current.Icon+" "+pp.Current.Text, pp.Current.Icon
	}
	c.Steps = max(c.Steps, pp.steps(false))
	if c.State == actPaused && c.Step != before && d.Driver == driverServer {
		// The bot works on (the chat says so) while the page waits: working, its timer running again.
		c.State, c.Stopped = actWorking, 0
		return liveMove
	}
	return liveStep
}

// MARK: Pushing

func liveTimerKey(user, device string) string { return user + "\x00" + device }

func (p *Plugin) liveCancel(user, device string) {
	p.live.mu.Lock()
	defer p.live.mu.Unlock()
	if t := p.live.timers[liveTimerKey(user, device)]; t != nil {
		if t.Stop() {
			p.live.wg.Done()
		}
		delete(p.live.timers, liveTimerKey(user, device))
	}
}

// liveSchedule decides when a change goes out: wanted at once, done after the answer's moment, steps and moves only
// while the server drives (moves at once, steps at most one per window).
func (p *Plugin) liveSchedule(user, device string, class int) {
	devices, _ := p.readLive(user)
	d := devices[device]
	if d == nil {
		return
	}
	key := liveTimerKey(user, device)
	p.live.mu.Lock()
	if p.live.stopped {
		p.live.mu.Unlock()
		return
	}
	if p.live.timers == nil {
		p.live.timers = map[string]*time.Timer{}
	}
	pending := p.live.timers[key]
	var wait time.Duration
	switch class {
	case liveWanted:
		wait = 0
	case liveDone:
		wait = p.liveDoneWait()
	case liveMove, liveStep:
		if d.Driver != driverServer {
			p.live.mu.Unlock()
			return
		}
		if class == liveStep {
			if pending != nil {
				p.live.mu.Unlock()
				return // the pending push sends the newest content
			}
			wait = time.Until(time.UnixMilli(d.LastPush).Add(p.liveStepEvery()))
		}
	}
	if pending != nil {
		if pending.Stop() {
			p.live.wg.Done()
		}
		delete(p.live.timers, key)
	}
	if wait <= 0 {
		p.live.mu.Unlock()
		p.liveGo(func() { p.liveFlush(user, device, class) })
		return
	}
	p.live.wg.Add(1)
	var timer *time.Timer
	timer = time.AfterFunc(wait, func() {
		defer p.live.wg.Done()
		p.live.mu.Lock()
		if p.live.timers[key] != timer {
			p.live.mu.Unlock()
			return
		}
		delete(p.live.timers, key)
		p.live.mu.Unlock()
		p.liveFlush(user, device, class)
	})
	p.live.timers[key] = timer
	p.live.mu.Unlock()
}

// livePayloadLimit: what the calls plugin takes (APNs' 4 KB for a Live Activity).
const livePayloadLimit = 4096

// marshalPlain: JSON without HTML escaping (json.Marshal writes <, > and & as 6 bytes each).
func marshalPlain(v any) []byte {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(v)
	return bytes.TrimRight(b.Bytes(), "\n")
}

// livePayload: the APNs payload for content (aps.timestamp: the event's time, later than the last push's), its
// texts shortened until it fits the 4 KB (escapes can make a text within its byte budget several times longer).
func livePayload(c activityContent, stamp int64, end bool, alert bool, now time.Time, immediate bool) []byte {
	payload := livePayloadOnce(c, stamp, end, alert, now, immediate)
	for budget := 2; len(payload) > livePayloadLimit && budget <= 64; budget *= 2 {
		c.Message = truncateBytes(c.Message, actLimitMessage/budget)
		c.Step = truncateBytes(c.Step, actLimitStep/budget)
		c.Title = truncateBytes(c.Title, actLimitTitle/budget)
		c.Site = truncateBytes(c.Site, actLimitSite/budget)
		c.Summary = truncateBytes(c.Summary, actLimitSummary/budget)
		c.Bot = truncateBytes(c.Bot, actLimitBot/budget)
		payload = livePayloadOnce(c, stamp, end, alert, now, immediate)
	}
	return payload
}

func livePayloadOnce(c activityContent, stamp int64, end bool, alert bool, now time.Time, immediate bool) []byte {
	aps := map[string]any{"timestamp": stamp, "event": "update", "content-state": c}
	if end {
		aps["event"] = "end"
		aps["dismissal-date"] = now.Add(liveDismissAfter).Unix()
		if immediate {
			aps["dismissal-date"] = now.Unix() - 1
		}
	} else if c.State == actWorking {
		aps["stale-date"] = now.Add(liveStaleAfter).Unix()
	}
	if alert {
		aps["alert"] = map[string]any{"title": activityNeedsYou(c.Bot, c.Lang), "body": activityOpenRelay(c.Lang), "sound": "default"}
	}
	return marshalPlain(map[string]any{"aps": aps})
}

// liveFlush sends the device's content now. One flush at a time per device; the push's aps.timestamp is reserved in
// the store before it leaves, so two pushes never share one.
func (p *Plugin) liveFlush(user, device string, class int) {
	lock := p.liveFlushLock(user, device)
	lock.Lock()
	defer lock.Unlock()
	pusher := p.livePusher()
	devices, _ := p.readLive(user)
	d := devices[device]
	if d == nil || d.Ended || d.Content == nil {
		return
	}
	retire := class == liveRetire
	if retire && !p.liveIdleCloud(user, d) {
		return
	}
	if (class == liveStep || class == liveMove) && d.Driver != driverServer {
		p.liveClearPending(user, device, d.Token)
		return
	}
	if d.SessionID != "" && !p.liveSessionValid(d.SessionID, user) {
		p.liveDrop(user, device, d, "session gone")
		return
	}
	now := p.clock()
	var c, sentFrom activityContent
	var seq, registered int64
	var snapshot liveActivity
	var stamp int64
	reserved := false
	_, reserveErr := p.updateLive(user, func(devices liveDevices) bool {
		reserved = false
		x := devices[device]
		if x == nil || x.Token != d.Token || x.ActivityID != d.ActivityID || x.Ended || x.Content == nil {
			return false
		}
		if retire && !p.liveIdleCloud(user, x) {
			return false
		}
		if class == liveDone && x.RecoveredDone && !p.liveCloudQuiet(user, x.Content, false) {
			return false
		}
		sentFrom, seq, registered = *x.Content, x.DriverSeq, x.Registered
		c = *x.Content
		if retire {
			c.State, c.Updated, c.Stopped = actDone, now.Unix(), max(now.Unix(), c.Started)
			c.Message, c.Step, c.Icon, c.Summary = "", "", "", ""
		}
		stamp = max(c.Updated, x.LastStamp+1)
		// Retain the site for matching future foreground snapshots. Redact
		// the outgoing copy even if a late answer updated the stored view.
		if (x.RecoveredDone || retire) && !c.LockDetails {
			c.Message, c.Step, c.Title, c.Site, c.Summary = "", "", "", "", ""
		}
		x.LastStamp, x.Pending = stamp, 0
		snapshot = *x
		d.Driver = x.Driver
		reserved = true
		return true
	})
	if reserveErr != nil || !reserved {
		return
	}
	// While the app drives, it ends the activity itself from its own tasks (the server's front task may be stale while
	// others are live): the server's done is an update then.
	end := (retire || class == liveDone) && c.State == actDone && c.More == 0 && d.Driver == driverServer
	alert := class == liveWanted && d.Driver == driverServer
	priority := 5
	expiration := int64(0)
	if retire || class == liveWanted || class == liveDone {
		priority, expiration = 10, now.Add(liveTransitionTT).Unix()
	}
	push := livePush{Environment: d.Environment, Token: d.Token, Topic: d.BundleID + ".push-type.liveactivity",
		Priority: priority, Expiration: expiration, Payload: livePayload(c, stamp, end, alert, now, retire)}
	status, reason, err := pusher.push(push)
	kind := c.State
	if end {
		kind = "end"
	}
	result := status
	if err != nil {
		result = 0
	}
	p.API.LogInfo("relay browser: live activity push", "user_id", user, "device_id", device, "content", kind,
		"priority", priority, "status", result, "reason", reason)
	if status == http.StatusGone || reason == "BadDeviceToken" || reason == "Unregistered" || reason == "DeviceTokenNotForTopic" {
		p.liveDrop(user, device, &snapshot, reason)
		return
	}
	entry := now.Format("15:04:05") + " p" + strconv.Itoa(priority) + " " + kind + " " + strconv.Itoa(result)
	if reason != "" {
		entry += " " + reason
	}
	_, _ = p.updateLive(user, func(devices liveDevices) bool {
		x := devices[device]
		if x == nil || x.Token != d.Token || x.ActivityID != d.ActivityID || x.LastStamp != stamp ||
			x.DriverSeq != seq || x.Driver != d.Driver || x.Registered != registered || x.Content == nil || *x.Content != sentFrom {
			return false
		}
		x.LastPush = now.UnixMilli()
		if end && err == nil && status == http.StatusOK {
			if retire {
				x.Content = &c
			}
			x.Ended = true
		}
		x.Pushes = append(x.Pushes, entry)
		if len(x.Pushes) > livePushLog {
			x.Pushes = x.Pushes[len(x.Pushes)-livePushLog:]
		}
		return true
	})
}

func (p *Plugin) liveFlushLock(user, device string) *sync.Mutex {
	p.live.mu.Lock()
	defer p.live.mu.Unlock()
	if p.live.flushing == nil {
		p.live.flushing = map[string]*sync.Mutex{}
	}
	key := liveTimerKey(user, device)
	lock := p.live.flushing[key]
	if lock == nil {
		lock = &sync.Mutex{}
		p.live.flushing[key] = lock
	}
	return lock
}

func (p *Plugin) liveClearPending(user, device, token string) {
	_, _ = p.updateLive(user, func(devices liveDevices) bool {
		x := devices[device]
		if x == nil || x.Token != token || x.Pending == 0 {
			return false
		}
		x.Pending = 0
		return true
	})
}

// liveRearm (OnActivate): a push that waited in a timer when the plugin stopped (a done within its 3 s, a step within
// its 15 s window) goes out now.
func (p *Plugin) liveRearm() {
	for user := range p.liveUserList() {
		devices, _ := p.readLive(user)
		for id, d := range devices {
			if d.Pending != liveNone && !d.Ended && d.Content != nil {
				p.liveSchedule(user, id, d.Pending)
			} else if d.Content != nil && d.Content.State == actCloud {
				p.liveCheckDisplay(user, id, d)
			}
		}
	}
}

// liveUserList: a copy of the people with a registration.
func (p *Plugin) liveUserList() map[string]bool {
	p.liveUsers()
	p.live.mu.Lock()
	defer p.live.mu.Unlock()
	out := make(map[string]bool, len(p.live.users))
	for u := range p.live.users {
		out[u] = true
	}
	return out
}

func (p *Plugin) liveDrop(user, device string, expected *liveActivity, why string) {
	removed := false
	_, err := p.updateLive(user, func(devices liveDevices) bool {
		removed = false
		x := devices[device]
		if x == nil || x.Token != expected.Token || x.ActivityID != expected.ActivityID ||
			x.DriverSeq != expected.DriverSeq || x.LastStamp != expected.LastStamp || x.Registered != expected.Registered {
			return false
		}
		delete(devices, device)
		removed = true
		return true
	})
	// The timer is keyed by device, not by token. A flush with no
	// registration is a no-op. Never cancel a replacement's timer here.
	if removed && err == nil {
		p.API.LogInfo("relay browser: live activity registration dropped", "user_id", user, "device_id", device, "why", why)
	}
}

// liveSessionValid: the registration's Mattermost session still exists (a server error keeps it).
func (p *Plugin) liveSessionValid(sessionID, user string) bool {
	session, appErr := p.API.GetSession(sessionID)
	if appErr != nil {
		return appErr.StatusCode >= http.StatusInternalServerError
	}
	return session != nil && session.UserId == user && !session.IsExpired()
}
