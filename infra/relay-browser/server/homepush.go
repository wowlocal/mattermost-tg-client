package main

// Home Screen widget pushes (docs/relay-home-widgets.md D5, «Review and decisions» 6 and 7; plugin 0.18.0, feature
// home_widget_push while the calls plugin can send them): each of the person's devices registers its WidgetKit push
// token and the cards its placed widgets show; when one of those cards changes (a bot write, a live check or a score
// from another device) the device gets one push, `apns-push-type: widgets` with {"aps": {"content-changed": true}},
// after a 60 s coalescing window, capped at a burst of 3 and then 1 per 10 min per device. The push carries no data:
// the widget extension's timeline fetches GET /v1/home itself.
//
//	client POST   /v1/home/push {device_id, token, environment, bundle_id, keys: ["<bot>.<slug>", ...]}   {ok, push}
//	client DELETE /v1/home/push/{device_id}                                                             sign-out
//	client GET    /v1/home/push                                                    this person's (DEBUG; tokens cut)
//
// Storage: homepush:<user> {devices: {device_id: …}} (one registration per device; a token moved to another device id
// leaves the old one). The coalescing timers are in memory: a restart drops a pending push (the widget's timeline
// catches up within its 30-60 min policy). Sent through org.relaychat.calls' /apns/send as the Live Activity's pushes
// are (livepush.go); a dead token (410, BadDeviceToken, Unregistered, DeviceTokenNotForTopic) drops the registration.

import (
	"encoding/json"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	homePushWindow     = 60 * time.Second
	homePushBurst      = 3
	homePushEvery      = 10 * time.Minute
	homePushTTL        = time.Hour
	homePushPriority   = 10 // decision 7; WidgetKit budgets widget pushes whatever their priority
	homePushCollapseID = "relay-home"
	homePushMaxDevices = 8
	homePushMaxKeys    = 64
	homePushLog        = 12
)

// homeDevice: one device's widget push registration.
type homeDevice struct {
	Token       string   `json:"token"`
	Environment string   `json:"environment"`
	BundleID    string   `json:"bundle_id"`
	Keys        []string `json:"keys"`
	Registered  int64    `json:"registered"`
	// Bucket, BucketAt: the cap's token bucket (burst 3, one more every 10 min) as of BucketAt (ms).
	Bucket   float64  `json:"bucket"`
	BucketAt int64    `json:"bucket_at"`
	LastPush int64    `json:"last_push,omitempty"`
	Pushes   []string `json:"pushes,omitempty"`
}

type homePushRecord struct {
	Devices map[string]*homeDevice `json:"devices,omitempty"`
}

// homePushState: the coalescing timers (one per person and device).
type homePushState struct {
	mu      sync.Mutex
	timers  map[string]*time.Timer
	stopped bool
	wg      sync.WaitGroup
	// Test seams: zero means the defaults.
	window time.Duration
}

func homePushKey(user string) string { return "homepush:" + user }

func (p *Plugin) homePushWindow() time.Duration {
	if p.homePush.window > 0 {
		return p.homePush.window
	}
	return homePushWindow
}

// pushTypeChecker: a sender that knows which push types it may send (callsPusher).
type pushTypeChecker interface{ supports(pushType string) bool }

// homePushConfigured: widget pushes can go out (the calls plugin is configured and allows widgets).
func (p *Plugin) homePushConfigured() bool {
	pusher := p.livePusher()
	if c, ok := pusher.(pushTypeChecker); ok {
		return c.supports("widgets")
	}
	return pusher.configured()
}

// withHomePushFeature: /v2/config's features plus home_widget_push while widget pushes can go out.
func (p *Plugin) withHomePushFeature(features []string) []string {
	if p.homePushConfigured() {
		return append(append([]string(nil), features...), "home_widget_push")
	}
	return features
}

func (p *Plugin) readHomePush(user string) (*homePushRecord, []byte, error) {
	raw, err := p.kvGet(homePushKey(user))
	if err != nil {
		return nil, nil, err
	}
	rec := &homePushRecord{}
	if raw != nil {
		if err := json.Unmarshal(raw, rec); err != nil {
			return nil, nil, err
		}
	}
	if rec.Devices == nil {
		rec.Devices = map[string]*homeDevice{}
	}
	return rec, raw, nil
}

// updateHomePush changes the person's registrations by compare-and-set; change returns false to write nothing.
func (p *Plugin) updateHomePush(user string, change func(rec *homePushRecord) bool) (*homePushRecord, error) {
	for range 20 {
		rec, raw, err := p.readHomePush(user)
		if err != nil {
			return nil, err
		}
		if !change(rec) {
			return rec, nil
		}
		var value []byte
		if len(rec.Devices) > 0 {
			if value, err = json.Marshal(rec); err != nil {
				return nil, err
			}
		}
		ok, err := p.kvSet(homePushKey(user), raw, value, 0)
		if err != nil {
			return nil, err
		}
		if ok {
			return rec, nil
		}
	}
	return nil, errContention
}

// MARK: routes

func (p *Plugin) serveHomePush(w http.ResponseWriter, r *http.Request, actor, rest string) {
	switch {
	case rest == "" && r.Method == http.MethodPost:
		p.handleHomePushRegister(w, r, actor)
	case rest == "" && r.Method == http.MethodGet:
		p.handleHomePushList(w, actor)
	case strings.HasPrefix(rest, "/") && r.Method == http.MethodDelete:
		p.handleHomePushDelete(w, actor, strings.TrimPrefix(rest, "/"))
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

// validHomeKey: a card's id, "<bot>.<slug>".
func validHomeKey(key string) bool {
	bot, slug, ok := strings.Cut(key, ".")
	return ok && len(bot) == 26 && validID(bot) && widgetIDPattern.MatchString(slug)
}

// POST /v1/home/push: the device's widget push token and the cards its placed widgets show (again when either changes).
func (p *Plugin) handleHomePushRegister(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		DeviceID    string   `json:"device_id"`
		Token       string   `json:"token"`
		Environment string   `json:"environment"`
		BundleID    string   `json:"bundle_id"`
		Keys        []string `json:"keys"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	token := strings.ToLower(strings.TrimSpace(in.Token))
	if !validID(in.DeviceID) || !validLiveToken(token) || (in.Environment != "sandbox" && in.Environment != "production") ||
		!validBundle(in.BundleID) {
		fail(w, http.StatusBadRequest, "bad_request", "device_id, token (hex), environment (sandbox or production) and bundle_id are required")
		return
	}
	if len(in.Keys) > homePushMaxKeys {
		fail(w, http.StatusBadRequest, "bad_request", "keys: at most 64 cards")
		return
	}
	keys := []string{}
	seen := map[string]bool{}
	for _, k := range in.Keys {
		if !validHomeKey(k) {
			fail(w, http.StatusBadRequest, "bad_request", "keys are the placed cards' ids, <bot>.<slug>")
			return
		}
		if !seen[k] {
			seen[k] = true
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	now := p.clock().UnixMilli()
	var dropped []string
	if _, err := p.updateHomePush(actor, func(rec *homePushRecord) bool {
		dropped = nil
		old := rec.Devices[in.DeviceID]
		d := &homeDevice{Token: token, Environment: in.Environment, BundleID: in.BundleID, Keys: keys, Registered: now,
			Bucket: homePushBurst, BucketAt: now}
		if old != nil {
			if old.Token == token && old.Environment == in.Environment && old.BundleID == in.BundleID &&
				strings.Join(old.Keys, ",") == strings.Join(keys, ",") {
				return false
			}
			d.Bucket, d.BucketAt, d.LastPush, d.Pushes = old.Bucket, old.BucketAt, old.LastPush, old.Pushes
		}
		for id, other := range rec.Devices {
			if id != in.DeviceID && other.Token == token {
				delete(rec.Devices, id) // the same token under another id: the device was reinstalled
				dropped = append(dropped, id)
			}
		}
		rec.Devices[in.DeviceID] = d
		for len(rec.Devices) > homePushMaxDevices {
			oldest := ""
			for id, x := range rec.Devices {
				if id != in.DeviceID && (oldest == "" || x.Registered < rec.Devices[oldest].Registered) {
					oldest = id
				}
			}
			delete(rec.Devices, oldest)
			dropped = append(dropped, oldest)
		}
		return true
	}); err != nil {
		writeAppError(w, err)
		return
	}
	for _, id := range dropped {
		p.homePushCancel(actor, id)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "push": p.homePushConfigured(), "keys": keys})
}

// DELETE /v1/home/push/{device_id}: the device signed out (or its widgets are gone).
func (p *Plugin) handleHomePushDelete(w http.ResponseWriter, actor, device string) {
	if !validID(device) {
		fail(w, http.StatusBadRequest, "bad_request", "device_id")
		return
	}
	removed := false
	if _, err := p.updateHomePush(actor, func(rec *homePushRecord) bool {
		_, removed = rec.Devices[device]
		delete(rec.Devices, device)
		return removed
	}); err != nil {
		writeAppError(w, err)
		return
	}
	p.homePushCancel(actor, device)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "removed": removed})
}

// GET /v1/home/push: the person's registrations (DEBUG), tokens cut.
func (p *Plugin) handleHomePushList(w http.ResponseWriter, actor string) {
	rec, _, err := p.readHomePush(actor)
	if err != nil {
		writeAppError(w, err)
		return
	}
	devices := map[string]any{}
	for id, d := range rec.Devices {
		p.homePush.mu.Lock()
		pending := p.homePush.timers[liveTimerKey(actor, id)] != nil
		p.homePush.mu.Unlock()
		devices[id] = map[string]any{"token": d.Token[:8] + "…", "environment": d.Environment, "bundle_id": d.BundleID,
			"keys": d.Keys, "registered": d.Registered, "last_push": d.LastPush, "pushes": d.Pushes, "pending": pending}
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": devices, "push": p.homePushConfigured()})
}

// MARK: pushing

// homeKeyChanged: a home_changed event's card changed; the devices whose placed widgets show it get a push after the
// coalescing window (the device that made the change, device_id in the event, does not).
func (p *Plugin) homeKeyChanged(user string, payload map[string]any) {
	key, _ := payload["id"].(string)
	if key == "" {
		return
	}
	origin, _ := payload["device_id"].(string)
	rec, _, err := p.readHomePush(user)
	if err != nil || len(rec.Devices) == 0 {
		return
	}
	for id, d := range rec.Devices {
		if id == origin || !containsString(d.Keys, key) {
			continue
		}
		p.homePushSchedule(user, id, p.homePushWindow())
	}
}

func (p *Plugin) homePushCancel(user, device string) {
	p.homePush.mu.Lock()
	defer p.homePush.mu.Unlock()
	key := liveTimerKey(user, device)
	if t := p.homePush.timers[key]; t != nil {
		if t.Stop() {
			p.homePush.wg.Done()
		}
		delete(p.homePush.timers, key)
	}
}

// homePushSchedule: one pending push per device; a change while one is pending rides on it.
func (p *Plugin) homePushSchedule(user, device string, wait time.Duration) {
	key := liveTimerKey(user, device)
	p.homePush.mu.Lock()
	defer p.homePush.mu.Unlock()
	if p.homePush.stopped || p.homePush.timers[key] != nil {
		return
	}
	if p.homePush.timers == nil {
		p.homePush.timers = map[string]*time.Timer{}
	}
	p.homePush.wg.Add(1)
	var timer *time.Timer
	timer = time.AfterFunc(wait, func() {
		defer p.homePush.wg.Done()
		p.homePush.mu.Lock()
		if p.homePush.timers[key] != timer {
			p.homePush.mu.Unlock()
			return
		}
		delete(p.homePush.timers, key)
		p.homePush.mu.Unlock()
		p.homePushFlush(user, device)
	})
	p.homePush.timers[key] = timer
}

// homePushFlush sends the device's push now if the cap allows, else schedules it for when it does.
func (p *Plugin) homePushFlush(user, device string) {
	now := p.clock()
	var d homeDevice
	wait := time.Duration(0)
	sending := false
	if _, err := p.updateHomePush(user, func(rec *homePushRecord) bool {
		sending, wait = false, 0
		x := rec.Devices[device]
		if x == nil {
			return false
		}
		elapsed := float64(now.UnixMilli()-x.BucketAt) / float64(homePushEvery.Milliseconds())
		tokens := min(float64(homePushBurst), x.Bucket+max(0, elapsed))
		if tokens < 1 {
			wait = time.Duration((1 - tokens) * float64(homePushEvery))
			return false
		}
		x.Bucket, x.BucketAt = tokens-1, now.UnixMilli()
		d, sending = *x, true
		return true
	}); err != nil {
		return
	}
	if wait > 0 {
		p.homePushSchedule(user, device, wait)
		return
	}
	if !sending {
		return
	}
	pusher := p.livePusher()
	push := livePush{Environment: d.Environment, Token: d.Token, Topic: d.BundleID + ".push-type.widgets",
		PushType: "widgets", Priority: homePushPriority, Expiration: now.Add(homePushTTL).Unix(),
		CollapseID: homePushCollapseID, Payload: []byte(`{"aps":{"content-changed":true}}`)}
	status, reason, err := pusher.push(push)
	result := status
	if err != nil {
		result = 0
	}
	p.API.LogInfo("relay browser: home widget push", "user_id", user, "device_id", device, "status", result, "reason", reason)
	if status == http.StatusGone || reason == "BadDeviceToken" || reason == "Unregistered" || reason == "DeviceTokenNotForTopic" {
		_, _ = p.updateHomePush(user, func(rec *homePushRecord) bool {
			if x := rec.Devices[device]; x != nil && x.Token == d.Token {
				delete(rec.Devices, device)
				return true
			}
			return false
		})
		return
	}
	entry := now.Format("15:04:05") + " " + strconv.Itoa(result)
	if reason != "" {
		entry += " " + reason
	}
	_, _ = p.updateHomePush(user, func(rec *homePushRecord) bool {
		x := rec.Devices[device]
		if x == nil || x.Token != d.Token {
			return false
		}
		x.LastPush = now.UnixMilli()
		x.Pushes = append(x.Pushes, entry)
		if len(x.Pushes) > homePushLog {
			x.Pushes = x.Pushes[len(x.Pushes)-homePushLog:]
		}
		return true
	})
}

// homePushStop: pending pushes are dropped (the plugin stops); flushes in flight finish.
func (p *Plugin) homePushStop() {
	p.homePush.mu.Lock()
	p.homePush.stopped = true
	for key, t := range p.homePush.timers {
		if t.Stop() {
			p.homePush.wg.Done()
		}
		delete(p.homePush.timers, key)
	}
	p.homePush.mu.Unlock()
	p.homePush.wg.Wait()
}
