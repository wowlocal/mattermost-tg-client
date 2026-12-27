package main

// Cloud-first (docs/relay-cloud-first.md, plugin 0.22.0): new agent task pages open in the cloud; a page comes to the
// phone only for a hand-over (or the person's Take over) and returns when the person's part is over.
//
// This file: what the phone reports of its pages (the truth of "a task's page is on a phone"), the index of active
// hand-overs per task, and the helpers the hooks in cloud_commands.go and cloud_routes.go call.

import (
	"encoding/json"
	"strings"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	// phoneReportFresh: a device's page report stands this long (or until the device replaces it).
	phoneReportFresh = 2 * time.Hour
	// deviceFeaturesFresh: what a build said it knows (cloud_first) stands this long: a phone left in the background
	// for hours still gets cloud-first starts.
	deviceFeaturesFresh = 7 * 24 * time.Hour
	// visibleSiteFresh: how long a reported own page on screen keeps its site the phone's.
	visibleSiteFresh        = 10 * time.Minute
	featureCloudFirstDevice = "cloud_first"
	maxReportedPages        = 64
	// arrivingWindow: a page a device is restoring for the person counts as on the phone this long, until a report
	// names it (or a report well after the restore began does not).
	arrivingWindow      = 60 * time.Second
	arrivingReportGrace = 15 * time.Second
	// seedWait: how long the service waits for a present device's cookies before a start takeover.
	seedWaitMS = 2500
)

// MARK: the phone's report of its pages

type reportedPage struct {
	Bot  string `json:"bot"`
	Task string `json:"task"`
	Site string `json:"site"`
}

type phoneReport struct {
	At    int64          `json:"at"`
	Pages []reportedPage `json:"pages"`
	// VisibleSites: the site of the person's own browser page on screen (at most a few).
	VisibleSites []string `json:"visible_sites,omitempty"`
	CloudFirst   bool     `json:"cloud_first,omitempty"`
	CloudChoice  bool     `json:"cloud_choice,omitempty"`
	FeaturesAt   int64    `json:"features_at,omitempty"`
}

func phoneReportsKey(user string) string { return "cloudpages:" + user }

func (p *Plugin) readPhoneReports(user string) map[string]phoneReport {
	out := map[string]phoneReport{}
	if raw, _ := p.kvGet(phoneReportsKey(user)); raw != nil {
		_ = json.Unmarshal(raw, &out)
	}
	return out
}

// freshReports: the reports younger than phoneReportFresh.
func (p *Plugin) freshReports(user string) map[string]phoneReport {
	now := p.clock().UnixMilli()
	out := map[string]phoneReport{}
	for device, r := range p.readPhoneReports(user) {
		if now-r.At < phoneReportFresh.Milliseconds() {
			out[device] = r
		}
	}
	return out
}

// storePhoneReport replaces one device's report (pages nil: the device sent none, leave it; features alone still
// say cloud_first).
func (p *Plugin) storePhoneReport(user, device string, pages *[]reportedPage, visible *[]string, features []string) {
	if pages == nil && visible == nil && features == nil {
		return
	}
	now := p.clock().UnixMilli()
	for range 10 {
		raw, err := p.kvGet(phoneReportsKey(user))
		if err != nil {
			return
		}
		all := map[string]phoneReport{}
		if raw != nil {
			_ = json.Unmarshal(raw, &all)
		}
		r := all[device]
		r.At = now
		if pages != nil {
			r.Pages = cleanReportedPages(*pages)
		}
		if visible != nil {
			r.VisibleSites = nil
			for i, s := range *visible {
				if site := cleanSiteName(s); site != "" && i < 8 {
					r.VisibleSites = append(r.VisibleSites, site)
				}
			}
		}
		if features != nil {
			r.CloudChoice = hasFeature(features, featureCloudChoice)
			r.CloudFirst, r.FeaturesAt = hasFeature(features, featureCloudFirstDevice), now
		}
		all[device] = r
		for d, old := range all {
			if now-old.At >= deviceFeaturesFresh.Milliseconds() {
				delete(all, d)
			}
		}
		value, _ := json.Marshal(all)
		if ok, err := p.kvSet(phoneReportsKey(user), raw, value, deviceFeaturesFresh); err != nil || ok {
			if ok && pages != nil {
				for _, pg := range r.Pages {
					p.noteOpenedWait(user, device, pg.Bot, pg.Task)
				}
			}
			return
		}
	}
}

func cleanReportedPages(in []reportedPage) []reportedPage {
	out := []reportedPage{}
	for _, pg := range in {
		site := cleanSiteName(pg.Site)
		if !model.IsValidId(pg.Bot) || !validTaskID(pg.Task) || len(out) >= maxReportedPages {
			continue
		}
		out = append(out, reportedPage{Bot: pg.Bot, Task: pg.Task, Site: site})
	}
	return out
}

// cloudFirstDevice: a device of the person runs a build that knows cloud-first (it reported so lately). Start commits
// wait for one: an older build would un-fence them (docs/relay-cloud-first.md, review #10).
func (p *Plugin) cloudFirstDevice(user string) bool {
	now := p.clock().UnixMilli()
	for _, r := range p.readPhoneReports(user) {
		if r.CloudFirst && now-r.FeaturesAt < deviceFeaturesFresh.Milliseconds() {
			return true
		}
	}
	return false
}

// pageOnPhone: a device reports the task's page, or is restoring it for the person (its route gave it back for a
// hand-over or Bring back, or a device adopted it, and no report since says otherwise: review 2, #1).
func (p *Plugin) pageOnPhone(user, bot, task string) bool {
	reports := p.freshReports(user)
	for _, r := range reports {
		for _, pg := range r.Pages {
			if pg.Bot == bot && pg.Task == task {
				return true
			}
		}
	}
	t := p.readCloudTask(user, bot, task)
	if t == nil || t.Site == "" {
		return false
	}
	rt, _, _ := p.readRoute(user, t.Site)
	return p.pageArriving(rt, reports, bot, task)
}

// pageArriving: the task's page is being restored on a phone (see cloudRoute.Arriving).
func (p *Plugin) pageArriving(rt *cloudRoute, reports map[string]phoneReport, bot, task string) bool {
	now := p.clock().UnixMilli()
	if rt == nil || rt.State != routePhone || rt.ArrivingAt == 0 || now-rt.ArrivingAt >= arrivingWindow.Milliseconds() ||
		!contains(rt.Arriving, bot+"/"+task) {
		return false
	}
	for _, r := range reports {
		// a report sent well after the restore began that does not name the page: it did not come (closed, failed)
		if r.At-rt.ArrivingAt > arrivingReportGrace.Milliseconds() {
			return false
		}
	}
	return true
}

// siteOnPhone: another task's page, or the person's own page on screen, is on a phone on this site (one holder).
func (p *Plugin) siteOnPhone(user, site, bot, task string) bool {
	for _, r := range p.freshReports(user) {
		for _, pg := range r.Pages {
			if pg.Site == site && (pg.Bot != bot || pg.Task != task) {
				return true
			}
		}
		for _, s := range r.VisibleSites {
			// The person's own page on screen counts only while the report is recent: a later report replaces it,
			// and one left behind (the person closed the browser, nothing changed since) must not keep the site the
			// phone's for hours.
			if s == site && p.clock().UnixMilli()-r.At < visibleSiteFresh.Milliseconds() {
				return true
			}
		}
	}
	return false
}

// MARK: active hand-overs per task

func handOverTaskKey(user, bot, task string) string {
	return hashedKey("hotask:"+user+":"+bot+":", task)
}

// noteTaskHandOver keeps the task's active hand-over (kind hand_over: the bot asked for the person).
func (p *Plugin) noteTaskHandOver(h *handOverRecord) {
	if h == nil || (h.Kind != kindHandOver && h.ReturnDevice == "") {
		return
	}
	key := handOverTaskKey(h.User, h.Bot, h.Task)
	if h.State == handOverActive {
		_, _ = p.API.KVSetWithOptions(key, []byte(h.ID), model.PluginKVSetOptions{ExpireInSeconds: int64(handOverTTL / time.Second)})
		return
	}
	if h.ReturnDevice != "" {
		_ = p.indexReturnWait(h)
	}
	// only this hand-over's entry: a newer hand-over of the task written meanwhile stays (review 2, #22)
	_, _ = p.API.KVSetWithOptions(key, nil, model.PluginKVSetOptions{Atomic: true, OldValue: []byte(h.ID)})
}

// activeTaskHandOver: the task's hand-over the person has not ended (nil when none).
func (p *Plugin) activeTaskHandOver(user, bot, task string) *handOverRecord {
	raw, _ := p.kvGet(handOverTaskKey(user, bot, task))
	if len(raw) == 0 {
		return nil
	}
	h, _, _ := p.readHandOver(string(raw))
	if h == nil || h.State != handOverActive || h.User != user || h.Bot != bot || h.Task != task {
		return nil
	}
	return h
}

// endTaskHandOver ends the task's active hand-over in the plugin's name (Stop, close, the agent's take_back of a
// hand-over no device took): the watcher is woken, no note is posted for the person (they did not end it).
func (p *Plugin) endTaskHandOver(user, bot, task, state, auto string) *handOverRecord {
	h := p.activeTaskHandOver(user, bot, task)
	return p.endSpecificHandOver(h, state, auto)
}

func (p *Plugin) endSpecificHandOver(h *handOverRecord, state, auto string) *handOverRecord {
	if h == nil {
		return nil
	}
	for range 10 {
		cur, raw, err := p.readHandOver(h.ID)
		if err != nil || cur == nil || cur.State != handOverActive {
			return cur
		}
		if auto == "agent" && (cur.OpenedDevice != "" || cur.ReturnDevice != "" || p.pageOnPhone(cur.User, cur.Bot, cur.Task)) {
			return nil
		}
		cur.State, cur.Ended, cur.Auto = state, p.clock().UnixMilli(), auto
		value, _ := json.Marshal(cur)
		ok, err := p.kvSet(handOverKey(cur.ID), raw, value, handOverTTL)
		if err != nil {
			return nil
		}
		if ok {
			p.noteTaskHandOver(cur)
			p.wake(handOverKey(cur.ID))
			p.liveHandOverEnded(cur)
			p.appTaskHandOver(cur, nil)
			p.clearRouteHandOver(cur.User, cur.ID)
			return cur
		}
	}
	return nil
}

// handOverAnswer: what the plugin answers for a command of a task whose hand-over is active ("" when the command may
// go on; protectedReturn separately guards a return). The page on a device: person_in_control, as the device would;
// not yet on one: needs_person with handover_pending.
func (p *Plugin) handOverAnswer(rec *commandRecord) (string, map[string]any) {
	switch rec.Action {
	case "close", "status", "take_back", "hand_over":
		return "", nil
	}
	if cloudPhoneOnly[rec.Action] || strings.HasPrefix(rec.Action, "relay_app_") || isAgentControl(rec.Action) {
		return "", nil
	}
	h := p.activeTaskHandOver(rec.User, rec.Bot, rec.Task)
	if h == nil {
		return "", nil
	}
	if t := p.readCloudTask(rec.User, rec.Bot, rec.Task); t != nil && t.Site != "" {
		// The phone is returning the page (its immediate commit names the task) and ends the hand-over once the commit
		// lands: the command is held on the route like any other (review 2, #11).
		if rt, _, _ := p.readRoute(rec.User, t.Site); rt != nil && rt.held() && rt.Origin == reasonReturn && rt.Since >= h.Started &&
			rt.taskIndex(rec.Bot, rec.Task) >= 0 {
			return "", nil
		}
	}
	extra := map[string]any{"handover_id": h.ID, "handover_kind": kindHandOver}
	// The page is on no device yet: the cloud gave it back for the hand-over and the person has not opened it.
	pending := !p.pageOnPhone(rec.User, rec.Bot, rec.Task)
	if pending {
		extra["handover_pending"] = true
		return "needs_person", extra
	}
	return "person_in_control", extra
}

// restartInCloud: a task whose page is on no phone starts in the cloud again at its last address (a held command of
// a cloud-first route that came back to the phone without its pages, or the agent's take_back of a hand-over no device
// took). True when the site was committed for it.
func (p *Plugin) restartInCloud(user, bot, task string) bool {
	t := p.readCloudTask(user, bot, task)
	cp := p.cloudPersonFor(user)
	if t == nil || t.Site == "" || !cp.cloudFirst() || cp.keptOnPhone(t.Site) || !p.cloudReachable(cp.tier) {
		return false
	}
	rec := &commandRecord{User: user, Bot: bot, Task: task, TaskTitle: t.Title}
	rec.Site, rec.cloudTier = t.Site, cp.tier
	rt, _, _ := p.readRoute(user, t.Site)
	if rt != nil && rt.held() && rt.CloudFirst && rt.taskIndex(bot, task) >= 0 {
		return true // ending the hand-over already started it
	}
	if p.cloudStartRefusal(cp, rt, rec, p.clock()) != "" {
		return false // refused, full, another page of the site on a phone, the bot not allowed (review 2, #14)
	}
	return p.startCommit(rec)
}

// validDoneURL: a hand-over's done_url names a page: http(s), a host that is not a bare wildcard (review 2, #16).
func validDoneURL(s string) bool {
	s = strings.TrimSpace(s)
	rest := ""
	switch {
	case strings.HasPrefix(s, "https://"):
		rest = s[len("https://"):]
	case strings.HasPrefix(s, "http://"):
		rest = s[len("http://"):]
	default:
		return false
	}
	host := rest
	if i := strings.IndexAny(host, "/?#"); i >= 0 {
		host = host[:i]
	}
	host = strings.TrimSuffix(strings.Split(host, ":")[0], ".")
	if strings.Contains(host, "*") {
		host = strings.TrimLeft(host, "*.")
	}
	return strings.Contains(host, ".") || host == "localhost"
}

// MARK: the seed

// seedWanted: a start commit asks a device for its cookies when one reported lately and is present now.
func (p *Plugin) seedWanted(user string) bool {
	if len(p.freshReports(user)) == 0 {
		return false
	}
	online, _ := p.cloudPresence(user)
	return online
}

// protectReturn uses the original, persisted person wait. Take Over may have had
// no blocked command yet, so register its wait before the phone stops reporting the page.
func (p *Plugin) protectReturn(user, device, site, id string, t routeTask) bool {
	if !validID(id) {
		return false
	}
	for range 10 {
		h, raw, err := p.readHandOver(id)
		if err != nil {
			return false
		}
		if active := p.activeTaskHandOver(user, t.Bot, t.Task); active != nil && active.ID != id {
			return false
		}
		if h == nil {
			if !strings.HasPrefix(id, "pc-") || !model.IsValidId(t.Channel) || !p.membersOf(t.Channel, t.Bot, user) {
				return false
			}
			h = &handOverRecord{ID: id, State: handOverActive, Kind: kindTakeOver, User: user, Bot: t.Bot, Channel: t.Channel, Task: t.Task, TaskTitle: t.Title, RootID: t.Root, Started: p.clock().UnixMilli()}
		}
		if h.State != handOverActive || h.User != user || h.Bot != t.Bot || h.Task != t.Task || h.ChoiceSite != "" ||
			(h.ReturnDevice != "" && h.ReturnDevice != device) || (h.OpenedDevice != "" && h.OpenedDevice != device) {
			return false
		}
		h.ReturnDevice, h.ReturnSite = device, site
		value, _ := json.Marshal(h)
		ok, err := p.kvSet(handOverKey(id), raw, value, handOverTTL)
		if err != nil {
			return false
		}
		if !ok {
			continue
		}
		p.noteTaskHandOver(h)
		if p.indexReturnWait(h) != nil {
			return false
		}
		live := p.activeTaskHandOver(user, t.Bot, t.Task)
		return live != nil && live.ID == id && live.ReturnDevice == device
	}
	return false
}

// Only the owner's retry and an explicit end of this exact wait can release a
// failed return. This also covers a different task URL and a missing handset.
func (p *Plugin) protectedReturn(rec *commandRecord, site string) bool {
	if rec.Action == "status" || (cloudPhoneOnly[rec.Action] && rec.Action != "take_back") ||
		strings.HasPrefix(rec.Action, "relay_app_") || isAgentControl(rec.Action) {
		return false
	}
	h := p.activeTaskHandOver(rec.User, rec.Bot, rec.Task)
	if h == nil || h.ReturnDevice == "" {
		return false
	}
	rt, _, err := p.readRoute(rec.User, h.ReturnSite)
	if err == nil && rt != nil && rt.held() && rt.Origin == reasonReturn && rt.ReturnWait == h.ID && rt.taskIndex(rec.Bot, rec.Task) >= 0 &&
		site == h.ReturnSite && rec.Action != "take_back" && rec.Action != "hand_over" && rec.Action != "close" {
		return false
	}
	rec.Cloud = true
	rec.cloudRefuse = "person_in_control"
	rec.cloudRefuseExtra = map[string]any{"handover_id": h.ID, "handover_kind": h.Kind,
		"outcome": "The person has not finished returning this page. Nothing ran. Wait for them to retry or choose this device."}
	return true
}
