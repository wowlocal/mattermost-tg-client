package main

import (
	"encoding/json"
	"net/http"
)

// Only in a fresh open event that needed the person's permission. A device that
// does not know this feature keeps the old open-then-return flow.
const featureConsentStart = "cloud_consent_start"

// POST /v2/commands/{id}/cloud-start?device_id=... yields the original,
// unexecuted open after the native permission prompt. This endpoint neither
// grants access nor accepts a URL. Both come from the normal consent mirror
// and the plugin's stored command. A lost response must never cause a local
// navigation. The same device can retry the request without a second start.
func (p *Plugin) handleConsentStart(w http.ResponseWriter, actor, id, device string) {
	rec, _, err := p.readCommand(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command store could not be read")
		return
	}
	if rec == nil || rec.User != actor || !routedDevice(device) {
		fail(w, http.StatusNotFound, "not_found", "unknown command or device")
		return
	}
	if rec.ConsentDevice == device {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	canYield := func(r *commandRecord) bool {
		return r.User == actor && r.Cloud && r.ConsentStart && r.ConsentDevice == "" &&
			r.State == stateClaimed && r.Device == device && r.ClientContract >= 2 &&
			r.Claimed == rec.Claimed && r.Action == "open" && r.Site != "" &&
			r.Target == "" && !r.Fallback && !r.CancelRequested && r.Progress != phaseRunning &&
			len(r.Released) == 0 && p.clock().UnixMilli() < r.Deadline
	}
	if !canYield(rec) {
		fail(w, http.StatusConflict, "not_pending", "this device does not hold a fresh, unopened command")
		return
	}
	args := commandArgs(json.RawMessage(stringArg(rec.Event, "args")))
	site, opens := cloudCommandSite(rec.Action, args, "")
	rt, _, err := p.readRoute(actor, rec.Site)
	if err != nil || rt == nil || !opens || site != rec.Site || rt.held() ||
		p.activeTaskHandOver(actor, rec.Bot, rec.Task) != nil || p.pageOnPhone(actor, rec.Bot, rec.Task) {
		fail(w, http.StatusConflict, "site_busy", "the site or task changed during consent")
		return
	}
	cp := p.cloudPersonFor(actor)
	if !cp.active() || !cp.cloudFirst() || cp.keptOnPhone(site) || !p.cloudFirstDevice(actor) {
		fail(w, http.StatusPreconditionFailed, "phone_only", "the command still belongs to this phone")
		return
	}
	// A mobile permission update and this request use different HTTP connections.
	// Retry only while the mirror is catching up. Never infer permission from this POST.
	if !p.botAllowed(actor, rec.Bot) {
		fail(w, http.StatusTooEarly, "consent_pending", "the phone's permission has not arrived")
		return
	}
	if why := p.cloudStartRefusal(cp, rt, rec, p.clock()); why != "" {
		fail(w, http.StatusPreconditionFailed, "phone_only", "cannot start in the cloud on this site")
		return
	}
	after, changed, err := p.updateCommand(id, func(r *commandRecord) bool {
		if !canYield(r) {
			return false
		}
		if raw, err := p.kvGet(resultKey(id)); err != nil || raw != nil {
			return false
		}
		p.holdFields(r, p.clock())
		r.ConsentDevice = device
		r.Claimed, r.ProgressAt, r.Progress = 0, 0, ""
		r.ClientContract, r.ClientFeatures = 0, nil
		return true
	})
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "could not transfer the claim")
		return
	}
	if !changed {
		if after != nil && after.ConsentDevice == device {
			w.WriteHeader(http.StatusNoContent)
		} else {
			fail(w, http.StatusConflict, "not_pending", "the claim changed during consent")
		}
		return
	}
	// Fresh makes takeover install the seed on about:blank. Only the original
	// held command navigates, including for one-time links and redirects.
	after.cloudTier, after.opens = cp.tier, true
	after.openURL, _ = args["url"].(string)
	if !p.startCommit(after) {
		p.failConsentStart(after)
	} else {
		p.cloudReconcile(id, failedAt{})
	}
	w.WriteHeader(http.StatusNoContent)
}

// Recheck on each route CAS. A cancellation, hand-over or revocation while
// health was checked must not commit an already obsolete task.
func (p *Plugin) consentStartStillHeld(rec *commandRecord, rt *cloudRoute) bool {
	r, _, err := p.readCommand(rec.ID)
	if err != nil || r == nil || r.State != stateHeld || r.ConsentDevice != rec.ConsentDevice ||
		r.CancelRequested || r.Deadline <= p.clock().UnixMilli() {
		return false
	}
	cp := p.cloudPersonFor(rec.User)
	return cp.active() && cp.cloudFirst() && cp.tier == rec.cloudTier && !cp.keptOnPhone(rec.Site) &&
		p.botAllowed(rec.User, rec.Bot) && !p.pageOnPhone(rec.User, rec.Bot, rec.Task) &&
		p.activeTaskHandOver(rec.User, rec.Bot, rec.Task) == nil &&
		p.cloudStartRefusal(cp, rt, rec, p.clock()) == ""
}

func (p *Plugin) failConsentStart(rec *commandRecord) bool {
	return p.cloudAnswer(rec.ID, func(r *commandRecord) bool {
		return r.ConsentDevice == rec.ConsentDevice && r.State == rec.State && r.Target == rec.Target &&
			r.RouteEpoch == rec.RouteEpoch && (r.State == stateHeld || (r.State == stateSent && r.Target != ""))
	}, func(r *commandRecord) map[string]any {
		return cloudErrorResult(r, "cloud_unavailable", "queued")
	})
}
