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
	mu        sync.Mutex
	conns     map[string]map[string]bool // user -> live Mattermost connection IDs
	gone      map[string]time.Time
	lastSweep time.Time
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
	if !p.lostPhoneClaim(rec) {
		return false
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
