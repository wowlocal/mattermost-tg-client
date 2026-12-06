package main

// The bots the person allowed (docs/relay-cloud-wire.md, "Allowed bots"). On the phone every bot passes the
// agent-browser permission (allow once for the session, or Always Allow; Stop means ask next time) before it gets a
// page. The cloud mirrors that permission and adds no prompt of its own: the phone sends the bots it lets drive
// pages without asking now (allowed this session or Always Allow, and not stopped) with every commit
// (`allowed_bots`) and whenever the permission changes (PUT /v2/cloud/allowed-bots). The plugin keeps the last list
// per person (cloudallowed:<person>, replaced by each), and a command for a site the cloud holds or is about to hold
// (committed, moving, cloud, or an away commit) is admitted only from a bot on it. Any other bot is answered at once
// with needs_person and never joins the route; tasks of a bot that left the list leave their routes.

import (
	"encoding/json"
	"net/http"

	"github.com/mattermost/mattermost/server/public/model"
)

const maxAllowedBots = 64

type cloudAllowed struct {
	Bots   []string `json:"bots"`
	Device string   `json:"device,omitempty"`
	At     int64    `json:"at"`
}

func cloudAllowedKey(user string) string { return "cloudallowed:" + user }

// allowedBots: the bots the person's phone last said may drive pages without asking (none until it says).
func (p *Plugin) allowedBots(user string) map[string]bool {
	out := map[string]bool{}
	if raw, _ := p.kvGet(cloudAllowedKey(user)); raw != nil {
		var a cloudAllowed
		if json.Unmarshal(raw, &a) == nil {
			for _, b := range a.Bots {
				out[b] = true
			}
		}
	}
	return out
}

func (p *Plugin) botAllowed(user, bot string) bool { return p.allowedBots(user)[bot] }

// cleanAllowedBots: valid user ids, once each, at most maxAllowedBots.
func cleanAllowedBots(in []string) []string {
	out, seen := []string{}, map[string]bool{}
	for _, b := range in {
		if !model.IsValidId(b) || seen[b] || len(out) >= maxAllowedBots {
			continue
		}
		seen[b] = true
		out = append(out, b)
	}
	return out
}

// setAllowedBots replaces the person's list and drops the cloud tasks of every bot not on it. The cleaned list.
func (p *Plugin) setAllowedBots(user, device string, bots []string) ([]string, error) {
	bots = cleanAllowedBots(bots)
	value, _ := json.Marshal(cloudAllowed{Bots: bots, Device: device, At: p.clock().UnixMilli()})
	if _, appErr := p.API.KVSetWithOptions(cloudAllowedKey(user), value, model.PluginKVSetOptions{}); appErr != nil {
		return nil, appErr
	}
	allowed := map[string]bool{}
	for _, b := range bots {
		allowed[b] = true
	}
	p.dropDisallowedTasks(user, allowed)
	return bots, nil
}

// disallowBot takes one bot off the person's list (Stop: ask next time).
func (p *Plugin) disallowBot(user, bot string) {
	raw, _ := p.kvGet(cloudAllowedKey(user))
	if raw == nil {
		return
	}
	var a cloudAllowed
	if json.Unmarshal(raw, &a) != nil {
		return
	}
	kept := []string{}
	for _, b := range a.Bots {
		if b != bot {
			kept = append(kept, b)
		}
	}
	if len(kept) == len(a.Bots) {
		return
	}
	_, _ = p.setAllowedBots(user, a.Device, kept)
}

// dropDisallowedTasks: tasks of bots not allowed leave the routes the cloud holds or is about to hold; their held and
// cloud-bound commands are answered needs_person and the service closes their pages.
func (p *Plugin) dropDisallowedTasks(user string, allowed map[string]bool) {
	for _, r := range p.personRoutes(user) {
		if !r.held() {
			continue
		}
		for _, t := range r.Tasks {
			if !allowed[t.Bot] {
				p.endTaskOnRoute(user, t.Bot, t.Task, r.Site, "needs_person")
			}
		}
	}
}

// GET|PUT /v2/cloud/allowed-bots {device_id, bots}: the phone's list of bots that may drive pages without asking.
func (p *Plugin) handleCloudAllowedBots(w http.ResponseWriter, r *http.Request, actor string) {
	if r.Method == http.MethodGet {
		bots := []string{}
		if raw, _ := p.kvGet(cloudAllowedKey(actor)); raw != nil {
			var a cloudAllowed
			if json.Unmarshal(raw, &a) == nil && a.Bots != nil {
				bots = a.Bots
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{"bots": bots})
		return
	}
	var in struct {
		DeviceID string   `json:"device_id"`
		Bots     []string `json:"bots"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in); err != nil || !validID(in.DeviceID) {
		fail(w, http.StatusBadRequest, "bad_request", "device_id and bots are required")
		return
	}
	cp := p.cloudPersonFor(actor)
	if !cp.available || !cp.allowed {
		fail(w, http.StatusForbidden, "cloud_not_allowed", "the cloud browser is not available for this account on this server")
		return
	}
	bots, err := p.setAllowedBots(actor, in.DeviceID, in.Bots)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the list could not be stored")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"bots": bots})
}
