package main

// The person's consent, mirrored from the phone (docs/relay-cloud-wire.md, "Allowed bots"). On the phone every bot
// passes the agent-browser permission (allow once for the session, or Always Allow; Stop means ask next time) before
// it gets a page. The cloud adds no prompt of its own; the phone sends two lists, with every commit and whenever they
// change (PUT /v2/cloud/allowed-bots):
//
//	allowed_bots    the bots that may START new tasks (allowed this session or Always Allow, not stopped/ask-next)
//	continue_tasks  the live task keys "<bot>/<task>" (on the phone or in the cloud) that may carry on
//
// The plugin keeps the last of each per person (cloudallowed:<person>); an absent field leaves the stored one as it
// is. A command for a site the cloud holds or is about to hold (committed, moving, cloud, or an away commit) is
// admitted when its bot is in allowed_bots or its task is in continue_tasks; anything else is answered needs_person at
// once and never joins the route, and route tasks that are neither leave their routes.

import (
	"encoding/json"
	"net/http"
	"strings"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	maxAllowedBots    = 64
	maxContinueTasks  = 256
	continueKeyMaxLen = 26 + 1 + maxTaskID
)

type cloudAllowed struct {
	Bots  []string `json:"bots"`
	Tasks []string `json:"tasks,omitempty"`
	// Grants: the last eval grant the phone committed for each bot (newest wins). A task the plugin puts in the cloud
	// without a phone commit (an away or missed-ack commit, a task joining a held route) uses it while its bot is in
	// Bots; a bot that leaves Bots loses it.
	Grants map[string]routeEval `json:"grants,omitempty"`
	Device string               `json:"device,omitempty"`
	At     int64                `json:"at"`
}

// cloudConsent: the stored lists as sets.
type cloudConsent struct {
	bots, tasks map[string]bool
}

// admits: the bot may start tasks, or this task may carry on.
func (c cloudConsent) admits(bot, task string) bool { return c.bots[bot] || c.tasks[bot+"/"+task] }

func cloudAllowedKey(user string) string { return "cloudallowed:" + user }

func (p *Plugin) readAllowed(user string) cloudAllowed {
	var a cloudAllowed
	if raw, _ := p.kvGet(cloudAllowedKey(user)); raw != nil {
		_ = json.Unmarshal(raw, &a)
	}
	return a
}

// consent: what the person's phone last said (nothing until it says).
func (p *Plugin) consent(user string) cloudConsent {
	a := p.readAllowed(user)
	c := cloudConsent{bots: map[string]bool{}, tasks: map[string]bool{}}
	for _, b := range a.Bots {
		c.bots[b] = true
	}
	for _, t := range a.Tasks {
		c.tasks[t] = true
	}
	return c
}

// botAllowed: the bot may start new tasks (and its tasks get the bot's eval grant when they join a route).
func (p *Plugin) botAllowed(user, bot string) bool { return p.consent(user).bots[bot] }

// taskAdmitted: a command of this task may run in the cloud.
func (p *Plugin) taskAdmitted(user, bot, task string) bool { return p.consent(user).admits(bot, task) }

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

// cleanContinueTasks: "<bot id>/<task id>" keys, once each, at most maxContinueTasks.
func cleanContinueTasks(in []string) []string {
	out, seen := []string{}, map[string]bool{}
	for _, k := range in {
		bot, task, ok := strings.Cut(k, "/")
		if !ok || len(k) > continueKeyMaxLen || !model.IsValidId(bot) || !validTaskID(task) || seen[k] || len(out) >= maxContinueTasks {
			continue
		}
		seen[k] = true
		out = append(out, k)
	}
	return out
}

// setConsent replaces the lists that are given (nil: keep the stored one) and drops the route tasks no longer
// admitted. The stored lists afterwards.
func (p *Plugin) setConsent(user, device string, bots, tasks *[]string) (cloudAllowed, error) {
	a := p.readAllowed(user)
	if a.Bots == nil {
		a.Bots = []string{}
	}
	if bots != nil {
		a.Bots = cleanAllowedBots(*bots)
		keep := map[string]bool{}
		for _, b := range a.Bots {
			keep[b] = true
		}
		for b := range a.Grants {
			if !keep[b] {
				delete(a.Grants, b) // forgotten or reset: its grant goes with it
			}
		}
	}
	if tasks != nil {
		a.Tasks = cleanContinueTasks(*tasks)
	}
	if bots == nil && tasks == nil {
		return a, nil
	}
	a.Device, a.At = device, p.clock().UnixMilli()
	value, _ := json.Marshal(a)
	if _, appErr := p.API.KVSetWithOptions(cloudAllowedKey(user), value, model.PluginKVSetOptions{}); appErr != nil {
		return a, appErr
	}
	p.dropUnadmittedTasks(user, p.consent(user))
	return a, nil
}

// rememberGrants keeps the eval grants of a phone commit, per bot (the newest wins).
func (p *Plugin) rememberGrants(user string, grants map[string]routeEval) {
	if len(grants) == 0 {
		return
	}
	a := p.readAllowed(user)
	if a.Grants == nil {
		a.Grants = map[string]routeEval{}
	}
	for bot, g := range grants {
		a.Grants[bot] = routeEval{Trusted: g.Trusted, Origins: append([]string{}, g.Origins...)}
	}
	value, _ := json.Marshal(a)
	_, _ = p.API.KVSetWithOptions(cloudAllowedKey(user), value, model.PluginKVSetOptions{})
}

// botGrant: the bot's stored eval grant, only while the bot may start tasks (nil otherwise). Its trusted flag (Always
// Allow) stands only on a site EvalAllowedSites allows: the server's allowlist stays the boundary.
func (p *Plugin) botGrant(user, bot, site, pageURL string) *routeEval {
	a := p.readAllowed(user)
	g, ok := a.Grants[bot]
	if !ok {
		return nil
	}
	for _, b := range a.Bots {
		if b == bot {
			trusted := g.Trusted && evalSiteAllowed(parseSites(p.config().EvalAllowedSites), site, pageURL)
			return &routeEval{Trusted: trusted, Origins: append([]string{}, g.Origins...)}
		}
	}
	return nil
}

// forgetContinueTask: a task that ended (Stop) no longer carries on by its key.
func (p *Plugin) forgetContinueTask(user, bot, task string) {
	a := p.readAllowed(user)
	key := bot + "/" + task
	kept := []string{}
	for _, k := range a.Tasks {
		if k != key {
			kept = append(kept, k)
		}
	}
	if len(kept) == len(a.Tasks) {
		return
	}
	_, _ = p.setConsent(user, a.Device, nil, &kept)
}

// dropUnadmittedTasks: route tasks neither of an allowed bot nor in continue_tasks leave the routes the cloud holds
// or is about to hold; their held and cloud-bound commands are answered needs_person and the service closes their
// pages.
func (p *Plugin) dropUnadmittedTasks(user string, c cloudConsent) {
	for _, r := range p.personRoutes(user) {
		if !r.held() {
			continue
		}
		for _, t := range r.Tasks {
			if !c.admits(t.Bot, t.Task) {
				p.endTaskOnRoute(user, t.Bot, t.Task, r.Site, "needs_person")
			}
		}
	}
}

// GET|PUT /v2/cloud/allowed-bots {device_id, bots?, tasks?}: the phone's consent lists (an absent field is kept).
func (p *Plugin) handleCloudAllowedBots(w http.ResponseWriter, r *http.Request, actor string) {
	view := func(a cloudAllowed) map[string]any {
		bots, tasks := a.Bots, a.Tasks
		if bots == nil {
			bots = []string{}
		}
		if tasks == nil {
			tasks = []string{}
		}
		return map[string]any{"bots": bots, "tasks": tasks}
	}
	if r.Method == http.MethodGet {
		writeJSON(w, http.StatusOK, view(p.readAllowed(actor)))
		return
	}
	var in struct {
		DeviceID string    `json:"device_id"`
		Bots     *[]string `json:"bots"`
		Tasks    *[]string `json:"tasks"`
		// The device's report of its pages (cloud-first, cloud_first.go).
		Pages        *[]reportedPage `json:"pages"`
		VisibleSites *[]string       `json:"visible_sites"`
		Features     []string        `json:"features"`
		// Grants: the eval grant of each bot the person allowed (Always Allow for code, its site grants): a task that
		// starts in the cloud without a phone commit runs code as on the phone (cloud-first).
		Grants map[string]routeEval `json:"grants"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&in); err != nil || !validID(in.DeviceID) {
		fail(w, http.StatusBadRequest, "bad_request", "device_id is required")
		return
	}
	cp := p.cloudPersonFor(actor)
	if !cp.available || !cp.allowed {
		fail(w, http.StatusForbidden, "cloud_not_allowed", "the cloud browser is not available for this account on this server")
		return
	}
	a, err := p.setConsent(actor, in.DeviceID, in.Bots, in.Tasks)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the lists could not be stored")
		return
	}
	// The phone allows these bots again (a consent answer, Always Allow): their ask-next marks (a Stop in the cloud)
	// are settled.
	if in.Bots != nil {
		p.clearAskNext(actor, cleanAllowedBots(*in.Bots))
	}
	p.storePhoneReport(actor, in.DeviceID, in.Pages, in.VisibleSites, in.Features)
	if len(in.Grants) > 0 {
		grants := map[string]routeEval{}
		for bot, g := range in.Grants {
			if !model.IsValidId(bot) || len(grants) >= maxAllowedBots {
				continue
			}
			ev := routeEval{Trusted: g.Trusted, Origins: []string{}}
			for _, o := range g.Origins {
				if o = strings.TrimSpace(o); o != "" && len(o) <= 300 && len(ev.Origins) < 64 {
					ev.Origins = append(ev.Origins, o)
				}
			}
			grants[bot] = ev
		}
		p.rememberGrants(actor, grants)
	}
	writeJSON(w, http.StatusOK, view(a))
}
