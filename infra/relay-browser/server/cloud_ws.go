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
	mu    sync.Mutex
	conns map[string]int
	gone  map[string]time.Time
}

// OnWebSocketConnect (Mattermost hook): the person's app opened a WebSocket.
func (p *Plugin) OnWebSocketConnect(webConnID, userID string) {
	p.cloudWS.mu.Lock()
	defer p.cloudWS.mu.Unlock()
	if p.cloudWS.conns == nil {
		p.cloudWS.conns = map[string]int{}
		p.cloudWS.gone = map[string]time.Time{}
	}
	p.cloudWS.conns[userID]++
	delete(p.cloudWS.gone, userID)
}

// OnWebSocketDisconnect (Mattermost hook): the person's app closed its WebSocket.
func (p *Plugin) OnWebSocketDisconnect(webConnID, userID string) {
	p.cloudWS.mu.Lock()
	defer p.cloudWS.mu.Unlock()
	if p.cloudWS.conns[userID] > 0 {
		p.cloudWS.conns[userID]--
	}
	if p.cloudWS.conns[userID] <= 0 {
		delete(p.cloudWS.conns, userID)
		if p.cloudWS.gone == nil {
			p.cloudWS.gone = map[string]time.Time{}
		}
		p.cloudWS.gone[userID] = p.clock()
	}
}

// cloudDeviceGone: the person's last Mattermost WebSocket closed at least cloudGoneGrace ago.
func (p *Plugin) cloudDeviceGone(user string) bool {
	p.cloudWS.mu.Lock()
	defer p.cloudWS.mu.Unlock()
	if p.cloudWS.conns[user] > 0 {
		return false
	}
	t, ok := p.cloudWS.gone[user]
	return ok && p.clock().Sub(t) >= cloudGoneGrace
}

// cloudLostClaim (hook in settleWith): the phone that claimed this command is gone (its WebSocket closed and did
// not come back), the person's cloud browser may run the task's site, and the command is still running. The site is
// committed for the cloud (away commit) and the command is answered app_backgrounded with cloud_continues: the bot
// reads the page again and its next command goes to the cloud. True when this call answered the command.
func (p *Plugin) cloudLostClaim(rec *commandRecord) bool {
	if rec == nil || !rec.Cloud || rec.Site == "" || rec.State != stateClaimed || rec.Device == "" ||
		isCloudDevice(rec.Device) || rec.CancelRequested || len(rec.Event) == 0 {
		return false
	}
	if raw, _ := p.kvGet(resultKey(rec.ID)); raw != nil {
		return false
	}
	if !p.cloudDeviceGone(rec.User) {
		return false
	}
	cp := p.cloudPersonFor(rec.User)
	if !cp.active() || cp.keptOnPhone(rec.Site) || !p.taskAdmitted(rec.User, rec.Bot, rec.Task) || !p.cloudReachable(cp.tier) {
		return false
	}
	rt, _, _ := p.readRoute(rec.User, rec.Site)
	if rt == nil || rt.State != routePhone {
		return false
	}
	device := rec.Device
	after, _, _ := p.readCommand(rec.ID)
	if after == nil || after.State != stateClaimed || after.Device != device {
		return false
	}
	after.cloudTier = cp.tier
	p.markTaskOnPhone(after.User, after.Bot, after.Task, false)
	p.awayCommit(after)
	ok := p.cloudAnswer(after.ID, func(r *commandRecord) bool { return r.State == stateClaimed && r.Device == device },
		func(r *commandRecord) map[string]any {
			return p.withContinues(r, cloudErrorResult(r, "app_backgrounded", "executing"))
		})
	if ok {
		p.API.LogInfo("relay browser: the phone's WebSocket closed while a command ran; the cloud takes its site over", "site", rec.Site)
	}
	return ok
}
