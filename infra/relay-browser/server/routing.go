package main

// Device routing (plugin 0.16.2; app_browse_debug and app_log offscreen since 0.16.3): which of a person's Relay devices runs a command.
//
// Every connected device of the person sees each command, and the first ack used to win. A Relay that is open but
// not watched (the iPhone app running on a Mac as an iPad app, an iPad on the desk) acked first, asked the person on
// a screen nobody looked at, and every open ran out its deadline while the phone in the person's hand never got it
// (production, 2026-12-07). Three rules, all on the server, so the apps already released follow them:
//
//  1. Preference. The plugin keeps, per person, when each device last showed the person uses it (devroute:<person>:
//     Active, an answered page command or a presence that says active: true; Seen, any presence; released apps send
//     presence on every WebSocket hello, so it only breaks ties) and which device holds each bot task's page. An ack
//     from a device that is not the preferred one waits, at most preferWait after the command was published, for the
//     preferred device to claim it. If that device claims, the waiting one is refused; otherwise it claims.
//  2. Release. An open or navigate claimed by a device that has no proof of use over the person's other devices (it
//     never answered a page command, or another device answered one more recently) and does not hold the task's
//     page, which after stallWindow (progressWindow for a device that reports progress) has neither answered nor
//     reported progress, is released: back to sent, published again with the same id, and that device may not claim
//     it again. Its own late answer still counts while nobody else claimed it, so a release never loses a result; a
//     released command waits for its deadline rather than an ack window. Losers of a releasable command are refused
//     routed_elsewhere, which tells released apps to forget the id, so they take it when it is published again. The
//     device the person last used is never released: a slow phone keeps its open.
//  3. Stall marks. A device a command was released from ranks below every other device until it answers anything,
//     or for stallMarkTTL.
//
// Progress: POST /v2/commands/{id}/progress {device_id, phase} (a device that lists the feature "progress" in its
// ack): the claiming device says it is asking the person ("consent": released only after consentWindow) or running
// the command ("running": never released). A device that reports progress is released sooner when it says nothing.
//
// The routing record only orders the devices: a wrong or missing entry delays an ack by at most preferWait.

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	// preferWait: how long after a command is published a device that is not the preferred one waits for it.
	preferWait = 1500 * time.Millisecond
	// stallWindow: an open or navigate claimed by a device that does not report progress is released when it has not
	// answered by then. Long enough for a page load or a person reading a permission card; short against a 90 s open.
	stallWindow = 10 * time.Second
	// progressWindow: the same for a device that reports progress and has not.
	progressWindow = 5 * time.Second
	// consentWindow: a device that said it asks the person is released after this without an answer.
	consentWindow = 45 * time.Second
	// stallMarkTTL: a stall mark ends after this.
	stallMarkTTL = 30 * time.Minute
	// idleDevice: a device neither seen nor used for this long draws no command (an app removed, a reinstall's old id).
	idleDevice = 3 * 24 * time.Hour
	// minReoffer: no release when less than this is left before the deadline.
	minReoffer = 5 * time.Second
	// maxReleases: a command is released at most this often.
	maxReleases = 3

	routeTTL        = 30 * 24 * time.Hour
	maxRouteDevices = 12
	maxRoutePages   = 32
	// pageFresh: a page holder older than this no longer draws its task's commands.
	pageFresh = 2 * time.Hour
	// activeEvery: an answered page command refreshes a device's activity at most this often (a KV write).
	activeEvery = 15 * time.Second

	featureProgress = "progress"
	phaseConsent    = "consent"
	phaseRunning    = "running"
)

// releasable: the actions that start a page and so may need the person's permission on the device; another device
// can run them as well. Every other page command needs the page, which only its holder has.
var releasable = map[string]bool{"open": true, "navigate": true}

// offscreenActions: commands that run without the person's page or screen; their answers say nothing about where
// the person is.
var offscreenActions = map[string]bool{"widget_snapshot": true, "chat_widget_snapshot": true, "app_snapshot": true,
	"hub_snapshot": true, "relevance_explain": true, "relevance_snapshot": true, "widget_report": true,
	"page_text": true, "status": true, "app_report": true, "app_browse_debug": true, "app_log": true}

// stalled: the device's stall mark holds.
func (dev *routeDevice) stalled(now int64) bool {
	return dev.Stalled != 0 && now-dev.Stalled < stallMarkTTL.Milliseconds()
}

// ranksAbove: a is more likely the device the person uses than b (proof of use first, then the last presence).
func (a *routeDevice) ranksAbove(b *routeDevice) bool {
	if a.Active != b.Active {
		return a.Active > b.Active
	}
	return a.Seen > b.Seen
}

type routeDevice struct {
	ID string `json:"id"`
	// Seen: the last /v2/presence; Active: the last sign the person uses it (a presence that did not say it is
	// inactive, an answered page command); Stalled: when a command was released from it (0: not stalled).
	Seen    int64 `json:"seen,omitempty"`
	Active  int64 `json:"active,omitempty"`
	Stalled int64 `json:"stalled,omitempty"`
}

type routePage struct {
	Device string `json:"device"`
	At     int64  `json:"at"`
}

type deviceRoutes struct {
	Devices []routeDevice `json:"devices,omitempty"`
	// Pages: bot/task → the device whose answer last ran a page command of that task.
	Pages map[string]routePage `json:"pages,omitempty"`
}

func devRouteKey(user string) string { return "devroute:" + user }

func routePageKey(bot, task string) string { return bot + "/" + trimRunes(task, 96) }

// routedDevice: a device the routing rules apply to (not v1 clients, the plugin itself or the cloud browser).
func routedDevice(device string) bool {
	return device != "" && device != v1Device && device != plugDevice && !isCloudDevice(device) && validID(device) &&
		!strings.HasSuffix(device, "-unknown") // an app that could not read its own id
}

func (d *deviceRoutes) device(id string) *routeDevice {
	for i := range d.Devices {
		if d.Devices[i].ID == id {
			return &d.Devices[i]
		}
	}
	return nil
}

// ensure returns the device's entry, adding it (and dropping the longest unused one past the cap).
func (d *deviceRoutes) ensure(id string) *routeDevice {
	if dev := d.device(id); dev != nil {
		return dev
	}
	if len(d.Devices) >= maxRouteDevices {
		oldest := 0
		for i := range d.Devices {
			if max(d.Devices[i].Seen, d.Devices[i].Active) < max(d.Devices[oldest].Seen, d.Devices[oldest].Active) {
				oldest = i
			}
		}
		d.Devices = append(d.Devices[:oldest], d.Devices[oldest+1:]...)
	}
	d.Devices = append(d.Devices, routeDevice{ID: id})
	return &d.Devices[len(d.Devices)-1]
}

// holder: the device that holds the task's page, "" when none is known or it is old.
func (d *deviceRoutes) holder(bot, task string, now int64) string {
	if d == nil {
		return ""
	}
	if pg, ok := d.Pages[routePageKey(bot, task)]; ok && now-pg.At < pageFresh.Milliseconds() {
		return pg.Device
	}
	return ""
}

// preferred: the device that should run the command, "" when there is no preference (any device may claim at once).
// The task's page holder first, then the device last in use; devices refused or released for this command and
// stalled devices never.
func (d *deviceRoutes) preferred(rec *commandRecord, now int64) string {
	if d == nil {
		return ""
	}
	excluded := func(id string) bool {
		return containsString(rec.Released, id) || containsString(rec.RefusedDevices, id)
	}
	if isAgentControl(rec.Action) {
		// Agent control (agentcontrol.go): the device the person asked from first; no page holder (there is no page).
		if rec.Origin != "" && !excluded(rec.Origin) {
			return rec.Origin
		}
	} else if h := d.holder(rec.Bot, rec.Task, now); h != "" && !excluded(h) {
		if dev := d.device(h); dev == nil || !dev.stalled(now) {
			return h
		}
	}
	var best *routeDevice
	for i := range d.Devices {
		dev := &d.Devices[i]
		if excluded(dev.ID) || dev.stalled(now) || now-max(dev.Seen, dev.Active) >= idleDevice.Milliseconds() {
			continue
		}
		if best == nil || dev.ranksAbove(best) {
			best = dev
		}
	}
	if best == nil {
		return ""
	}
	return best.ID
}

// releasableFrom: whether a stalled claim may be taken from device. Never from the task's page holder, nor from the
// device with the latest proof of use (a slow phone the person holds keeps its open); only when another device of the
// person could take it.
func (d *deviceRoutes) releasableFrom(rec *commandRecord, device string, now int64) bool {
	if d == nil || d.holder(rec.Bot, rec.Task, now) == device {
		return false
	}
	claimer := d.device(device)
	other := false
	for i := range d.Devices {
		dev := &d.Devices[i]
		if dev.ID == device || containsString(rec.Released, dev.ID) || containsString(rec.RefusedDevices, dev.ID) {
			continue
		}
		other = true
		if claimer != nil && claimer.Active > 0 && dev.Active > claimer.Active && !dev.stalled(now) {
			return true // another device was used more recently
		}
	}
	return other && (claimer == nil || claimer.Active == 0)
}

func (p *Plugin) readRoutes(user string) (*deviceRoutes, []byte) {
	raw, err := p.kvGet(devRouteKey(user))
	if err != nil || raw == nil {
		return nil, nil
	}
	var d deviceRoutes
	if json.Unmarshal(raw, &d) != nil {
		return nil, nil
	}
	return &d, raw
}

// updateRoutes changes the person's routing record by compare-and-set; change returns false to leave it.
func (p *Plugin) updateRoutes(user string, change func(d *deviceRoutes) bool) {
	for range 10 {
		cur, raw := p.readRoutes(user)
		next := deviceRoutes{Pages: map[string]routePage{}}
		if cur != nil {
			next = *cur
			next.Devices = append([]routeDevice(nil), cur.Devices...)
			next.Pages = make(map[string]routePage, len(cur.Pages))
			for k, v := range cur.Pages {
				next.Pages[k] = v
			}
		}
		if !change(&next) {
			return
		}
		value, err := json.Marshal(next)
		if err != nil {
			return
		}
		ok, err := p.kvSet(devRouteKey(user), raw, value, routeTTL)
		if err != nil {
			p.API.LogWarn("relay browser: the routing record was not stored", "error", err.Error())
			return
		}
		if ok {
			return
		}
	}
}

// routeSawPresence (hook in handlePresence): the device is there; in use when it says it is active (released apps
// say nothing: their presence comes on every WebSocket hello, which a Mac in the background sends too).
func (p *Plugin) routeSawPresence(user, device string, active *bool) {
	if !routedDevice(device) {
		return
	}
	now := p.clock().UnixMilli()
	p.updateRoutes(user, func(d *deviceRoutes) bool {
		dev := d.ensure(device)
		dev.Seen = now
		if active != nil && *active {
			dev.Active = now
		}
		return true
	})
}

// routeSawResult (hook in afterResult): a page command answered by a device the person uses there (they ran it, or
// they said no) makes it the active device and its task's page holder, and clears its stall mark; a close frees the
// task's page.
func (p *Plugin) routeSawResult(rec *commandRecord, body []byte) {
	if !routedDevice(rec.Device) || offscreenActions[rec.Action] || strings.HasPrefix(rec.Action, "app_") ||
		strings.HasPrefix(rec.Action, "relay_app_") || isAgentControl(rec.Action) {
		return
	}
	var res struct {
		OK    bool   `json:"ok"`
		Error string `json:"error"`
	}
	if json.Unmarshal(body, &res) != nil || !(res.OK || res.Error == "denied") {
		return
	}
	now := p.clock().UnixMilli()
	key := routePageKey(rec.Bot, rec.Task)
	p.updateRoutes(rec.User, func(d *deviceRoutes) bool {
		dev := d.ensure(rec.Device)
		changed := dev.Stalled != 0 || now-dev.Active >= activeEvery.Milliseconds()
		dev.Stalled = 0
		if changed {
			dev.Active = now
		}
		if rec.Action == "close" && res.OK {
			if _, ok := d.Pages[key]; ok {
				delete(d.Pages, key)
				changed = true
			}
			return changed
		}
		if !res.OK {
			return changed
		}
		if pg, ok := d.Pages[key]; !ok || pg.Device != rec.Device || now-pg.At >= activeEvery.Milliseconds() {
			if !ok && len(d.Pages) >= maxRoutePages {
				oldest, oldestAt := "", int64(0)
				for k, v := range d.Pages {
					if oldest == "" || v.At < oldestAt {
						oldest, oldestAt = k, v.At
					}
				}
				delete(d.Pages, oldest)
			}
			d.Pages[key] = routePage{Device: rec.Device, At: now}
			changed = true
		}
		return changed
	})
}

// routeClearStall: a device a command was released from answered after all (it is there, only slow).
func (p *Plugin) routeClearStall(user, device string) {
	p.updateRoutes(user, func(d *deviceRoutes) bool {
		dev := d.device(device)
		if dev == nil || dev.Stalled == 0 {
			return false
		}
		dev.Stalled = 0
		return true
	})
}

func (p *Plugin) routeMarkStalled(user, device string) {
	now := p.clock().UnixMilli()
	p.updateRoutes(user, func(d *deviceRoutes) bool {
		d.ensure(device).Stalled = now
		return true
	})
}

// MARK: preference (rule 1)

func (p *Plugin) preferWindow() time.Duration {
	if p.preferD > 0 {
		return p.preferD
	}
	return preferWait
}

// offeredAt: when the command was last published to the devices.
func offeredAt(r *commandRecord) int64 {
	return max(r.Created, r.Offered)
}

// holdForPreferred (before a device's claim): while the command is unclaimed, a device other than the preferred one
// waits until the preferred device claims it, is refused, or the preference window since the command was published
// ends. The claim that follows decides.
func (p *Plugin) holdForPreferred(ctx context.Context, user, id, device string) {
	if !routedDevice(device) {
		return
	}
	for {
		woken := p.waker(id)
		rec, _, err := p.readCommand(id)
		if err != nil || rec == nil || rec.User != user || rec.State != stateSent || rec.Target != "" {
			return
		}
		routes, _ := p.readRoutes(user)
		now := p.clock().UnixMilli()
		if rec.LocalDevice != "" {
			return
		}
		best := routes.preferred(rec, now)
		if best == "" || best == device {
			return
		}
		left := time.Duration(offeredAt(rec)-now)*time.Millisecond + p.preferWindow()
		// Never past the ack window: a held ack still claims in it (a quarter of the window is left for that).
		left = min(left, time.Duration(rec.AckBy-now)*time.Millisecond-p.ackWindow()/4)
		if left <= 0 {
			return
		}
		timer := time.NewTimer(min(left, p.pollEvery()))
		select {
		case <-woken:
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return
		}
		timer.Stop()
	}
}

// MARK: release (rule 2)

func (p *Plugin) consentWindowFor() time.Duration {
	if p.consentD > 0 {
		return p.consentD
	}
	return consentWindow
}

func (p *Plugin) stallWindowFor(r *commandRecord) time.Duration {
	if hasFeature(r.ClientFeatures, featureProgress) {
		if p.progressD > 0 {
			return p.progressD
		}
		return progressWindow
	}
	if p.stallD > 0 {
		return p.stallD
	}
	return stallWindow
}

// releaseDue: when a claimed record may be released (0: never). The page holder is checked by the caller.
func (p *Plugin) releaseDue(r *commandRecord) int64 {
	if r.LocalDevice != "" {
		return 0
	}
	if r.State != stateClaimed || r.Target != "" || !releasable[r.Action] || !routedDevice(r.Device) || r.Claimed == 0 ||
		r.Progress == phaseRunning || r.CancelRequested || len(r.Released) >= maxReleases || len(reofferEvent(r)) == 0 {
		return 0
	}
	due := r.Claimed + p.stallWindowFor(r).Milliseconds()
	if r.Progress == phaseConsent {
		due = r.ProgressAt + p.consentWindowFor().Milliseconds()
	}
	if r.Deadline-due < minReoffer.Milliseconds() {
		return 0
	}
	return due
}

// releaseStalled (hook in settle): a claim that is due for release goes back to sent, published again; the device
// it is taken from is marked stalled. True when it did.
func (p *Plugin) releaseStalled(id string) bool {
	rec, _, err := p.readCommand(id)
	if err != nil || rec == nil {
		return false
	}
	now := p.clock().UnixMilli()
	if due := p.releaseDue(rec); due == 0 || now < due {
		return false
	}
	if raw, _ := p.kvGet(resultKey(id)); raw != nil {
		return false
	}
	routes, _ := p.readRoutes(rec.User)
	if !routes.releasableFrom(rec, rec.Device, now) {
		return false // the device the person uses (or the only one): slow, not stalled
	}
	from := rec.Device
	after, changed, err := p.updateCommand(id, func(r *commandRecord) bool {
		if due := p.releaseDue(r); due == 0 || now < due || r.Device != from {
			return false
		}
		r.Released = append(r.Released, r.Device)
		if r.ReleasedFeatures == nil {
			r.ReleasedFeatures = map[string][]string{}
		}
		r.ReleasedFeatures[r.Device] = r.ClientFeatures
		r.State, r.Device, r.ClientContract, r.ClientFeatures = stateSent, "", 0, nil
		r.Claimed, r.Progress, r.Offered = 0, "", now
		r.AckBy = min(r.Deadline, now+p.ackWindow().Milliseconds())
		return true
	})
	if err != nil || !changed || after == nil {
		return false
	}
	p.API.LogInfo("relay browser: a device claimed a command and did not run it; offered to the person's other devices",
		"id", id, "action", after.Action, "device", from)
	p.routeMarkStalled(after.User, from)
	event := map[string]any{}
	_ = json.Unmarshal(reofferEvent(after), &event)
	event["deadline"], event["ack_by"] = after.Deadline, after.AckBy
	p.API.PublishWebSocketEvent("command", event, &model.WebsocketBroadcast{UserId: after.User})
	p.wake(id)
	return true
}

// reofferEvent: the stored event a release publishes again.
func reofferEvent(r *commandRecord) json.RawMessage {
	if len(r.Event) > 0 {
		return r.Event
	}
	return r.Reoffer
}

// ackClosed: a sent command takes no more claims (its ack window or deadline passed). A released command takes
// claims until its deadline: the device it was released from may still answer.
func ackClosed(r *commandRecord, now int64) bool {
	return now >= r.Deadline || (now >= r.AckBy && len(r.Released) == 0)
}

// takeBack (in handleResult and handleProgress): a device a command was released from answers it (or runs it) after
// all; it is the device's again while no other device claimed it since. True when the record is the device's.
func (p *Plugin) takeBack(id, device string) bool {
	after, _, err := p.updateCommand(id, func(r *commandRecord) bool {
		if r.State != stateSent || r.Target != "" || !containsString(r.Released, device) {
			return false
		}
		r.State, r.Device, r.ClientContract, r.ClientFeatures = stateClaimed, device, contractVersion, r.ReleasedFeatures[device]
		r.Claimed, r.Progress, r.ProgressAt = p.clock().UnixMilli(), phaseRunning, p.clock().UnixMilli()
		return true
	})
	return err == nil && after != nil && after.State == stateClaimed && after.Device == device
}

// POST /v2/commands/{id}/progress {device_id, phase}: the claiming device asks the person or runs the command.
func (p *Plugin) handleProgress(w http.ResponseWriter, r *http.Request, actor, id string) {
	var in struct {
		DeviceID string `json:"device_id"`
		Phase    string `json:"phase"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !validID(in.DeviceID) ||
		(in.Phase != phaseConsent && in.Phase != phaseRunning) {
		fail(w, http.StatusBadRequest, "bad_request", "{device_id, phase: consent|running} is required")
		return
	}
	if pre, _, _ := p.readCommand(id); pre != nil && pre.User == actor && containsString(pre.Released, in.DeviceID) {
		p.takeBack(id, in.DeviceID) // released from it, but it runs it after all: its again unless another claimed it
		p.routeClearStall(actor, in.DeviceID)
	}
	now := p.clock().UnixMilli()
	rec, _, err := p.updateCommand(id, func(r *commandRecord) bool {
		if r.User != actor || r.State != stateClaimed || r.Device != in.DeviceID || r.Progress == in.Phase {
			return false
		}
		r.Progress, r.ProgressAt = in.Phase, now
		return true
	})
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command store could not be read")
		return
	}
	if rec == nil || rec.User != actor {
		fail(w, http.StatusNotFound, "not_found", "command expired or unknown")
		return
	}
	if rec.State != stateClaimed || rec.Device != in.DeviceID {
		fail(w, http.StatusConflict, "claimed_by_other_device", "this device does not run the command (any more)")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": id, "remaining_ms": max(0, rec.Deadline-now),
		"cancel_requested": rec.CancelRequested})
}
