package main

import (
	"bytes"
	"encoding/json"
)

// Locally resumed web tasks must not be reconstructed from a pre-login
// checkpoint. The device lock belongs to a task, not to the whole account or
// all future tabs of this site. It survives the phone disappearing.
func (p *Plugin) localOwner(user, bot, task string) string {
	if t := p.readCloudTask(user, bot, task); t != nil {
		return t.LocalDevice
	}
	return ""
}

// Save the owner before waking the waiting bot. A subsequent protected
// transfer releases the lock only after a worker becomes the actual owner.
func (p *Plugin) keepLocalAfterWait(h *handOverRecord, device string, explicit bool) bool {
	if !routedDevice(device) || h.ChoiceSite != "" || (!explicit && !p.cloudPersonFor(h.User).cloudFirst()) {
		return !explicit
	}
	task := p.readCloudTask(h.User, h.Bot, h.Task)
	if task == nil || task.Site == "" || (task.Channel != "" && task.Channel != h.Channel) {
		return !explicit
	}
	if active := p.activeTaskHandOver(h.User, h.Bot, h.Task); active != nil && active.ID != h.ID {
		return !explicit // an older request must never override a newer owner's decision
	}
	r, _, err := p.readRoute(h.User, task.Site)
	if err != nil || r == nil {
		return false
	}
	if r.held() && r.taskIndex(h.Bot, h.Task) >= 0 {
		return !explicit && r.State == routeCloud && (h.ReturnDevice == "" || r.ReturnWait == h.ID)
	}
	if task.LocalDevice != "" && task.LocalDevice != device {
		return false
	}
	p.updateCloudTask(h.User, h.Bot, h.Task, func(live *cloudTask) bool {
		if live.Site != task.Site || live.LocalAt > h.Ended || (live.LocalDevice != "" && live.LocalDevice != device) {
			return false
		}
		live.LocalDevice, live.LocalAt, live.LocalWait, live.LoginLocal = device, h.Ended, h.ID, false
		return true
	})
	if p.localOwner(h.User, h.Bot, h.Task) != device {
		return false
	}
	h.LocalDevice = device
	return true
}

func (p *Plugin) releaseLocalOwner(user, bot, task, device string, before int64) {
	p.updateCloudTask(user, bot, task, func(t *cloudTask) bool {
		if t.LocalDevice == "" || t.LocalAt > before || (device != "" && t.LocalDevice != device) {
			return false
		}
		t.LocalDevice, t.LocalAt, t.LocalWait, t.LoginLocal = "", 0, "", false
		return true
	})
}

// A held command for a page the person chose to keep on this device may
// neither start in a stale cloud tab nor be claimed by a second device.
func (p *Plugin) localResume(rec *commandRecord, t *cloudTask, site string) bool {
	if t == nil || t.LocalDevice == "" || (site == "" && rec.Action != "take_back") {
		return false
	}
	if rt, _, _ := p.readRoute(rec.User, t.Site); rt != nil && rt.held() &&
		rt.Origin == reasonReturn && rt.PhoneDevice == t.LocalDevice && rt.taskIndex(rec.Bot, rec.Task) >= 0 {
		// Once the owner has committed, the normal protected route holds
		// new commands until either verification or an explicit refusal.
		return false
	}
	if site == "" {
		site = t.Site
	}
	rec.Site, rec.LocalDevice = site, t.LocalDevice
	rec.Origin = t.LocalDevice
	if t.MovedTo == routePhone {
		rec.MoveNote = moveNoteText(routePhone, t.URL)
	}
	return true
}

func (p *Plugin) unansweredLocal(rec *commandRecord, executing bool) bool {
	return p.cloudAnswer(rec.ID, func(r *commandRecord) bool {
		if r.CancelRequested || r.Target != "" || r.Deadline <= p.clock().UnixMilli() {
			return false
		}
		if executing {
			return r.State == stateClaimed && r.Device == rec.Device && r.Claimed == rec.Claimed &&
				r.ProgressAt == rec.ProgressAt && (p.lostPhoneClaim(r) || p.deviceGone(r))
		}
		return r.State == stateSent && r.LocalDevice != "" && r.AckBy <= p.clock().UnixMilli()
	}, func(r *commandRecord) map[string]any {
		phase, code := "queued", "needs_person"
		message := "Only the device holding this page can continue. Ask the person to open Relay there. Nothing ran."
		if executing {
			phase, code = "executing", "app_backgrounded"
			message = "The device holding the page disconnected. The result is unknown. Do not repeat the action. Wait for that device and read the page before continuing."
		}
		return map[string]any{"ok": false, "error": code, "phase": phase, "runs_on": routePhone, "device_required": true, "outcome": message}
	})
}

// A command offered to a specific local session is never replayed after that
// session moved. An execution already claimed by the phone is independently
// interrupted or finished, never returned to the queue.
func (p *Plugin) cancelLocalOffer(rec *commandRecord) {
	if rec.State != stateSent || rec.LocalDevice == "" {
		return
	}
	rt, _, err := p.readRoute(rec.User, rec.Site)
	if err != nil || rt == nil || !rt.held() || rt.taskIndex(rec.Bot, rec.Task) < 0 {
		return
	}
	p.cloudAnswer(rec.ID, func(r *commandRecord) bool {
		return r.State == stateSent && r.LocalDevice == rec.LocalDevice && !r.CancelRequested
	}, func(r *commandRecord) map[string]any {
		return map[string]any{"ok": false, "error": "taken_over", "phase": "queued", "outcome": "The page moved. Nothing ran. Read the current page before acting."}
	})
}

// An end is saved by CAS after a provisional local choice. If Stop or Close
// wins, remove only that wait's choice. Do not clear another, later handback.
func (p *Plugin) reconcileLocalChoice(h *handOverRecord) {
	if h.LocalDevice == "" {
		return
	}
	winner, _, err := p.readHandOver(h.ID)
	if err != nil || (winner != nil && (winner.State == handOverActive || winner.LocalDevice == h.LocalDevice)) {
		return
	}
	p.updateCloudTask(h.User, h.Bot, h.Task, func(t *cloudTask) bool {
		if t.LocalWait != h.ID || t.LocalDevice != h.LocalDevice || t.LocalAt != h.Ended {
			return false
		}
		t.LocalWait, t.LocalDevice, t.LocalAt = "", "", 0
		return true
	})
}

// A phone reported or adopted the page, possibly before any storage frame
// was sent. Never infer "the person did not open it" from a later outage.
func (p *Plugin) noteOpenedWait(user, device, bot, task string) {
	if !routedDevice(device) {
		return
	}
	h := p.activeTaskHandOver(user, bot, task)
	if h == nil || h.OpenedDevice != "" || h.ChoiceSite != "" {
		return
	}
	for range 6 {
		live, raw, err := p.readHandOver(h.ID)
		if err != nil || live == nil || live.State != handOverActive || live.OpenedDevice != "" || live.ChoiceSite != "" ||
			live.User != user || live.Bot != bot || live.Task != task || (live.ReturnDevice != "" && live.ReturnDevice != device) {
			return
		}
		live.OpenedDevice = device
		value, _ := json.Marshal(live)
		if ok, err := p.kvSet(handOverKey(live.ID), raw, value, handOverTTL); err != nil || ok {
			return
		}
	}
}

// The site transition and the affected task keys are one KV write. Every
// reader finishes this short journal before using the new route, including
// another server or a restarted plugin. No browser data is stored here.
type loginChange struct {
	Device string      `json:"device"`
	Tabs   [][2]string `json:"tabs"`
}

func pendingLoginChange(old, next *cloudRoute) *loginChange {
	if old.Origin != reasonReturn || old.ReturnSnapshot == "" || !routedDevice(old.PhoneDevice) ||
		(old.State != routeMoving && old.State != routeCommitted) {
		return nil
	}
	accepted := next.State == routeCloud
	rejected := next.State == routePhone && next.Failed == "login_required" && !old.RequireCloud
	if !accepted && !rejected {
		return nil
	}
	change := &loginChange{Device: old.PhoneDevice}
	for _, tab := range old.Tasks {
		if !accepted || next.taskIndex(tab.Bot, tab.Task) >= 0 {
			change.Tabs = append(change.Tabs, [2]string{tab.Bot, tab.Task})
		}
	}
	return change
}

// An older helper must not overwrite a later close or a person's choice.
// Validate the journal against the same route bytes inside each task CAS.
func (p *Plugin) finishLoginChange(r *cloudRoute, raw []byte) error {
	change := r.LoginChange
	currentKey := routeKey(r.User, r.Site)
	for _, tab := range change.Tabs {
		var readErr error
		ok := p.updateCloudTask(r.User, tab[0], tab[1], func(t *cloudTask) bool {
			if t.Site != r.Site || t.LocalAt > r.Since || t.LocalWait != "" || (t.LocalDevice != "" && t.LocalDevice != change.Device) {
				return false
			}
			value, err := p.kvGet(currentKey)
			readErr = err
			if err != nil || !bytes.Equal(value, raw) {
				return false
			}
			if r.State == routeCloud {
				if !t.LoginLocal {
					return false
				}
				t.LocalDevice, t.LocalAt, t.LoginLocal = "", 0, false
			} else {
				if t.LocalDevice != "" && (!t.LoginLocal || t.LocalAt == r.Since) {
					return false
				}
				t.LocalDevice, t.LocalAt, t.LoginLocal = change.Device, r.Since, true
			}
			return true
		})
		if readErr != nil {
			return readErr
		}
		if !ok {
			return errContention
		}
	}
	// A competing reader can finish first. In that case the CAS misses
	// and the caller will observe the newer stored route on its next read.
	r.LoginChange = nil
	value, _ := json.Marshal(r)
	_, err := p.kvSet(currentKey, raw, value, cloudRouteTTL)
	return err
}
