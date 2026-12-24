package main

// Fast cloud takeover when the Relay app's Mattermost WebSocket closes while a command it claimed is still running.
//
// The dead-man rule of cloudMissedAck (cloud_commands.go) covers a command no device acked. A command the phone
// claimed and was running when the app died (swiped away, killed) answers nothing and holds its site on the phone
// until its deadline (up to 90 s: the bot's timeout), so the cloud takes over only after that. Here the plugin
// follows the person's Mattermost WebSockets: when the last one closes and stays closed for cloudGoneGrace, a
// command claimed by a phone is answered as app_backgrounded (executing) and its site is committed for the cloud,
// as the app's own commit would do when it goes to the background.

import (
	"sync"
	"time"
)

// cloudGoneGrace: how long after the last WebSocket closes the device counts as gone (a reconnect inside the grace
// cancels it: a network blip or a restart of the app does not move the page).
const cloudGoneGrace = 2 * time.Second

type cloudWSState struct {
	devices   map[[2]string]deviceConnection
	mu        sync.Mutex
	conns     map[string]map[string]bool // user -> live Mattermost connection IDs
	gone      map[string]time.Time
	lastSweep time.Time
}

// The cloud sync socket is authenticated with a per-device ticket. Another
// desktop session must not conceal the loss of the phone holding a command.
// Count overlapping sockets so rotation and quick reconnects do not fire.
type deviceConnection struct {
	live   int
	closed time.Time
}

const deviceDisconnectGrace = 5 * time.Second

func (p *Plugin) trackDeviceSocket(user, device string) func() {
	if !routedDevice(device) {
		return func() {}
	}
	ws := &p.cloudWS
	key := [2]string{user, device}
	ws.mu.Lock()
	if ws.devices == nil {
		ws.devices = make(map[[2]string]deviceConnection)
	}
	t := p.clock()
	for other, state := range ws.devices {
		if state.live == 0 && t.Sub(state.closed) > time.Hour {
			delete(ws.devices, other)
		}
	}
	ws.devices[key] = deviceConnection{live: ws.devices[key].live + 1}
	ws.mu.Unlock()
	return sync.OnceFunc(func() {
		ws.mu.Lock()
		defer ws.mu.Unlock()
		current := ws.devices[key]
		current.live--
		if current.live == 0 {
			current.closed = p.clock()
		}
		ws.devices[key] = current
	})
}

func (p *Plugin) deviceGone(r *commandRecord) bool {
	if r == nil || !r.Cloud || r.Site == "" || r.State != stateClaimed || !routedDevice(r.Device) ||
		r.Target != "" || r.CancelRequested || len(r.Event) == 0 || r.Claimed == 0 {
		return false
	}
	ws := &p.cloudWS
	ws.mu.Lock()
	state, ok := ws.devices[[2]string{r.User, r.Device}]
	ws.mu.Unlock()
	now := p.clock()
	return ok && state.live == 0 && !state.closed.IsZero() && state.closed.UnixMilli() >= max(r.Claimed, r.ProgressAt) &&
		now.Sub(state.closed) >= deviceDisconnectGrace && now.UnixMilli() < r.Deadline
}

// A reconnect invalidates the last disconnect, even if the device uses a different connection ID.
func (p *Plugin) OnWebSocketConnect(webConnID, userID string) {
	if webConnID == "" || userID == "" {
		return
	}
	ws := &p.cloudWS
	ws.mu.Lock()
	defer ws.mu.Unlock()
	if ws.conns == nil {
		ws.conns = make(map[string]map[string]bool)
		ws.gone = make(map[string]time.Time)
	}
	if ws.conns[userID] == nil {
		ws.conns[userID] = make(map[string]bool)
	}
	ws.conns[userID][webConnID] = true
	delete(ws.gone, userID)
}

// Count only closes of connections we saw open. A duplicate close, or a stale hook from before a
// plugin restart, is not evidence that the current holder went away.
func (p *Plugin) OnWebSocketDisconnect(webConnID, userID string) {
	ws := &p.cloudWS
	ws.mu.Lock()
	defer ws.mu.Unlock()
	live := ws.conns[userID]
	if !live[webConnID] {
		return
	}
	delete(live, webConnID)
	if len(live) != 0 {
		return
	}
	delete(ws.conns, userID)
	now := p.clock()
	ws.gone[userID] = now
	// Hooks run for everyone on the server. Keep only recent evidence, without a timer per user.
	if now.Sub(ws.lastSweep) >= time.Minute {
		for user, at := range ws.gone {
			if now.Sub(at) > time.Hour {
				delete(ws.gone, user)
			}
		}
		ws.lastSweep = now
	}
}

// A later HTTP claim or progress report proves that an earlier socket close is stale.
func (p *Plugin) lostPhoneClaim(r *commandRecord) bool {
	if r == nil || !r.Cloud || r.Site == "" || r.State != stateClaimed || r.Device == "" || r.Device == plugDevice ||
		isCloudDevice(r.Device) || r.Target != "" || r.Fallback || r.CancelRequested || len(r.Event) == 0 {
		return false
	}
	p.cloudWS.mu.Lock()
	at, closed := p.cloudWS.gone[r.User]
	p.cloudWS.mu.Unlock()
	now := p.clock()
	return closed && at.UnixMilli() >= max(r.Claimed, r.ProgressAt) && now.Sub(at) >= cloudGoneGrace && now.UnixMilli() < r.Deadline
}

// Move the site only while the same phone still owns an unanswered command. The command itself is
// never replayed: its side effects are unknown, so the bot must observe the page before continuing.
func (p *Plugin) cloudLostClaim(rec *commandRecord) bool {
	allGone := p.lostPhoneClaim(rec)
	if !allGone && !p.deviceGone(rec) {
		return false
	}
	// A disconnected device can still have completed the action. Never
	// release that command for another client to execute. The HTTP result
	// wins if it was already recorded. A local handback stays local.
	if !allGone || rec.LocalDevice != "" || p.localOwner(rec.User, rec.Bot, rec.Task) != "" {
		return p.unansweredLocal(rec, true)
	}
	cp := p.cloudPersonFor(rec.User)
	if !cp.active() || cp.keptOnPhone(rec.Site) || !p.cloudReachable(cp.tier) {
		return false
	}
	rec.cloudTier = cp.tier
	sameClaim := func(r *commandRecord) bool {
		return r.State == stateClaimed && r.Device == rec.Device && r.Claimed == rec.Claimed && !r.CancelRequested
	}
	if !p.tryAwayCommit(rec, func(rt *cloudRoute) bool {
		now := p.clock().UnixMilli()
		if rt.handOverPending() || rt.refusedRecently(now) || rt.fullRecently(now) ||
			p.activeTaskHandOver(rec.User, rec.Bot, rec.Task) != nil || !p.taskAdmitted(rec.User, rec.Bot, rec.Task) {
			return false
		}
		current, _, err := p.readCommand(rec.ID)
		if err != nil || current == nil || !sameClaim(current) {
			return false
		}
		raw, err := p.kvGet(resultKey(rec.ID))
		return err == nil && raw == nil && p.lostPhoneClaim(current)
	}) {
		return false
	}
	ok := p.cloudAnswer(rec.ID, sameClaim, func(r *commandRecord) map[string]any {
		return p.withContinues(r, cloudErrorResult(r, "app_backgrounded", "executing"))
	})
	if ok {
		p.API.LogInfo("relay browser: the phone's WebSocket closed while a command ran; the cloud takes its site over", "site", rec.Site)
	}
	return ok
}
