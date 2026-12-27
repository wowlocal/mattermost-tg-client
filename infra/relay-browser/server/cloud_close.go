package main

import (
	"encoding/json"
	"slices"
)

// A bulk close has no site or task index. Remember waits across the gap
// between the last device report and the first visible route. Failed
// transfers can have no listed pages at all. The wait remains authoritative.
func closeWaitsKey(user, bot string) string { return "returnwaits:" + user + ":" + bot }

func (p *Plugin) indexReturnWait(h *handOverRecord) error {
	return p.updateIDList(closeWaitsKey(h.User, h.Bot), 2*handOverTTL, func(ids []string) []string {
		ids = slices.DeleteFunc(ids, func(id string) bool { return id == h.ID })
		if h.State == handOverActive {
			ids = append(ids, h.ID)
		}
		return ids
	})
}

func (r *commandRecord) closesAll() bool {
	if r.CloseAll {
		return true
	}
	// Offers created before the explicit flag retained their command event.
	args := commandArgs(json.RawMessage(stringArg(r.Event, "args")))
	all, _ := args["all"].(bool)
	return all
}

// A worker can take ownership before the originating device observes that
// transition. Closing the page now removes the route the device is checking.
// Recheck at claim and result time: a previous offer may be on another phone.
func (p *Plugin) closeConflict(r *commandRecord) (string, *handOverRecord) {
	if r.Action != "close" {
		return "", nil
	}
	rawWait, err := p.kvGet(handOverTaskKey(r.User, r.Bot, r.Task))
	if err != nil {
		return "cloud_unavailable", nil
	}
	if len(rawWait) != 0 {
		h, _, err := p.readHandOver(string(rawWait))
		if err != nil {
			return "cloud_unavailable", nil
		}
		if h != nil && h.User == r.User && h.Bot == r.Bot && h.Task == r.Task && h.State == handOverActive && h.ReturnDevice != "" {
			return "person_in_control", h
		}
	}
	if r.closesAll() {
		raw, err := p.kvGet(closeWaitsKey(r.User, r.Bot))
		var ids []string
		if err != nil || (raw != nil && json.Unmarshal(raw, &ids) != nil) {
			return "cloud_unavailable", nil
		}
		// Include active and rejected routes created before the wait index
		// existed. A phone route may already have an empty task list.
		for _, rt := range p.personRoutes(r.User) {
			if rt.Origin == reasonReturn && rt.ReturnWait != "" && !slices.Contains(ids, rt.ReturnWait) {
				ids = append(ids, rt.ReturnWait)
			}
		}
		for _, id := range ids {
			h, _, err := p.readHandOver(id)
			if err != nil {
				return "cloud_unavailable", nil
			}
			if h != nil && h.User == r.User && h.Bot == r.Bot && h.State == handOverActive && h.ReturnDevice != "" {
				return "person_in_control", nil
			}
		}
		return "", nil
	}
	// A successful "no browser is open" from an old device can arrive
	// even after the returning device ended its wait. Never let it retire
	// a page in the cloud or release a different device's local pin.
	if r.State == stateClaimed && routedDevice(r.Device) {
		t := p.readCloudTask(r.User, r.Bot, r.Task)
		if t != nil && t.LocalDevice != "" && t.LocalDevice != r.Device {
			return "routed_elsewhere", nil
		}
		if t != nil && t.Site != "" {
			rt, _, err := p.readRoute(r.User, t.Site)
			if err != nil {
				return "cloud_unavailable", nil
			}
			if rt != nil && rt.held() && rt.Origin == reasonReturn && rt.taskIndex(r.Bot, r.Task) >= 0 {
				return "routed_elsewhere", nil
			}
		}
	}
	return "", nil
}

func (p *Plugin) refuseEarlyClose(r *commandRecord) bool {
	if r.Action != "close" || r.terminal() {
		return false
	}
	code, h := p.closeConflict(r)
	if code == "" {
		return false
	}
	p.cloudAnswer(r.ID, func(cur *commandRecord) bool {
		return cur.State == r.State && cur.Device == r.Device && cur.Target == r.Target && cur.RouteEpoch == r.RouteEpoch
	},
		func(cur *commandRecord) map[string]any {
			res := cloudErrorResult(cur, code, "queued")
			res["outcome"] = "The page may have changed hands. Wait for any hand-over to end and check the same task before closing it."
			if h != nil {
				res["handover_id"], res["handover_kind"] = h.ID, h.Kind
			}
			return res
		})
	return true
}

// A phone may have acknowledged a close (including a bulk close for a
// different tab) but not run it yet. Publish this reservation before
// replying to the claim. The claim checks for a return after indexing,
// and a return checks for claims again after protecting its wait.
func deviceClosesKey(user, bot string) string { return "devicecloses:" + user + ":" + bot }

func (p *Plugin) indexDeviceClose(r *commandRecord, active bool) error {
	if r.Action != "close" || !routedDevice(r.Device) {
		return nil
	}
	return p.updateIDList(deviceClosesKey(r.User, r.Bot), handOverTTL, func(ids []string) []string {
		ids = slices.DeleteFunc(ids, func(id string) bool { return id == r.ID })
		if active {
			ids = append(ids, r.ID)
		}
		return ids
	})
}

func (p *Plugin) deviceClosing(user, bot, device, task string) bool {
	raw, err := p.kvGet(deviceClosesKey(user, bot))
	var ids []string
	if err != nil || (raw != nil && json.Unmarshal(raw, &ids) != nil) {
		return true
	}
	for _, id := range ids {
		r, _, err := p.readCommand(id)
		if err != nil {
			return true
		}
		if r != nil && r.User == user && r.Bot == bot && r.Action == "close" && !r.terminal() &&
			r.Deadline > p.clock().UnixMilli() && (r.Device == device || containsString(r.Released, device)) &&
			(r.Task == task || r.closesAll()) {
			return true
		}
	}
	return false
}
