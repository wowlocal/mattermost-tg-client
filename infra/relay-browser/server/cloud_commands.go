package main

// Commands of routed sites (docs/relay-cloud-handoff.md, "Commands and the route").
//
// A command created while the person's cloud browser is on (record field cloud) belongs to a site: the registrable
// domain of its open/navigate url, else the site the plugin keeps for its task (cloudtask:<person>:<bot>:<task>:
// the site of the task's last route or open/navigate url; the plugin does not see URLs of later pages). Its record
// gains one state and a target:
//
//	held      not published, no ack window running (route committed or moving, or a forward that failed)
//	sent      published to the person's devices (target "") or forwarded to the service (target cloud:<tier>, at
//	          route_epoch); only that holder may claim it
//
// Each open command is in its task's index (opencmds:<person>:<bot>:<task>), and every route change re-targets the
// site's open commands (cloudReconcile): a decision of (record, current route) alone, made by compare-and-set on the
// record and checked against the route again afterwards, so a reconcile racing a newer route change never leaves a
// command with the wrong holder. Held time never eats the deadline: the ack window and the deadline restart when a
// held command is published or forwarded.

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	stateHeld = "held"
	// plugDevice: the claim the plugin takes when it answers a command itself (stopped, app_backgrounded, …).
	plugDevice = "relay-plugin"
)

// cloudCommand: the cloud fields of a command record (embedded in commandRecord).
type cloudCommand struct {
	CloudOnly bool `json:"cloud_only,omitempty"`
	// ReturnControl authorizes only the holder to transfer its existing page.
	ReturnControl bool            `json:"return_control,omitempty"`
	LocalDevice   string          `json:"local_device,omitempty"`
	Cloud         bool            `json:"cloud,omitempty"`
	Site          string          `json:"site,omitempty"`
	Target        string          `json:"target,omitempty"`
	RouteEpoch    int64           `json:"route_epoch,omitempty"`
	TimeoutMS     int64           `json:"timeout_ms,omitempty"`
	HeldAt        int64           `json:"held_at,omitempty"`
	Event         json.RawMessage `json:"event,omitempty"`
	MoveNote      string          `json:"move_note,omitempty"`
	Forwards      int             `json:"forwards,omitempty"`
	// Fallback: published to the phone because a cloud-first move failed (docs/relay-cloud-first.md, review #1): a
	// missed ack never commits it away again, and a later reconcile publishes it as it is.
	Fallback bool `json:"fallback,omitempty"`
	// Only the first open of a new task can yield an unexecuted claim after the permission prompt.
	ConsentStart  bool   `json:"consent_start,omitempty"`
	ConsentDevice string `json:"consent_device,omitempty"`

	// Not stored: what createCommand's cloud hooks pass between them.
	awayCommit bool
	// cloudRefuse: an error code the plugin answers at once (needs_person: a bot the person has not allowed, for a
	// site the cloud holds or would take; or a hand-over the person has not opened yet).
	cloudRefuse string
	// cloudRefuseExtra: fields the plugin's answer adds (handover_id, handover_pending).
	cloudRefuseExtra map[string]any
	cloudTier        string
	opens            bool
	openURL          string
	// startCommit: cloud-first (docs/relay-cloud-first.md): the command starts its task in the cloud.
	startCommit bool
	// cloudOK: the plugin answers the command itself with this result (take_back of a page the cloud already holds).
	cloudOK map[string]any
}

func isCloudDevice(device string) bool { return strings.HasPrefix(device, cloudDevicePrefix) }

// MARK: the task

type cloudTask struct {
	LoginLocal bool `json:"login_local,omitempty"`
	// An open offer may time out before any device has seen the URL.
	// Only that exact unclaimed offer can enable another consent start.
	ConsentOffer string `json:"consent_offer,omitempty"`
	LocalDevice  string `json:"local_device,omitempty"`
	LocalAt      int64  `json:"local_at,omitempty"`
	LocalWait    string `json:"local_wait,omitempty"`
	Site         string `json:"site,omitempty"`
	// LocalSite: the site of a page opened on a phone while the person's cloud browser was off. Only the task's
	// take_back reads it. Site and URL would let a later command start the site in the cloud.
	LocalSite string `json:"local_site,omitempty"`
	Channel   string `json:"channel,omitempty"`
	Root      string `json:"root,omitempty"`
	Title     string `json:"title,omitempty"`
	BotName   string `json:"bot_name,omitempty"`
	URL       string `json:"url,omitempty"`
	// MovedTo: "cloud" or "phone" after its page moved; commands sent there carry the move note until a result.
	MovedTo string `json:"moved_to,omitempty"`
	// OnPhone: the task's page is on a phone (its last page command ran there, or its route came back to the phone and
	// a later commit did not take it). Its commands go to the phone even while the cloud holds its site for other
	// tasks; the cloud never opens a page for it.
	OnPhone bool `json:"on_phone,omitempty"`
	// PersonNote: what the person did before the page returned to the cloud ("The person had the page for 42s and
	// tapped Done."), put before the move note of the first cloud result (docs/relay-cloud-first.md).
	PersonNote string `json:"person_note,omitempty"`
	// Lang: the conversation's language ("ru" or "en", from its commands' args.lang): the takeover note's.
	Lang string `json:"lang,omitempty"`
}

func cloudTaskKey(user, bot, task string) string {
	return hashedKey("cloudtask:"+user+":"+bot+":", task)
}
func openKey(user, bot, task string) string { return hashedKey("opencmds:"+user+":"+bot+":", task) }

// siteOpenKey: the open commands of a site, whatever their task (a route change re-targets them all).
func siteOpenKey(user, site string) string { return hashedKey("sitecmds:"+user+":", site) }

func (p *Plugin) readCloudTask(user, bot, task string) *cloudTask {
	raw, _ := p.kvGet(cloudTaskKey(user, bot, task))
	if raw == nil {
		return nil
	}
	var t cloudTask
	if json.Unmarshal(raw, &t) != nil {
		return nil
	}
	return &t
}

// updateCloudTask changes the task's record by compare-and-set (creating it); change returns false to leave it.
func (p *Plugin) updateCloudTask(user, bot, task string, change func(t *cloudTask) bool) bool {
	key := cloudTaskKey(user, bot, task)
	for range 10 {
		raw, err := p.kvGet(key)
		if err != nil {
			return false
		}
		var t cloudTask
		if raw != nil {
			_ = json.Unmarshal(raw, &t)
		}
		if !change(&t) {
			return true
		}
		value, _ := json.Marshal(t)
		if ok, err := p.kvSet(key, raw, value, cloudTaskTTL); err != nil || ok {
			return ok && err == nil
		}
	}
	return false
}

func (p *Plugin) setTaskSite(user, bot, task, site string, _ func(t *cloudTask)) {
	p.updateCloudTask(user, bot, task, func(t *cloudTask) bool {
		if t.Site == site {
			return false
		}
		t.Site = site
		return true
	})
}

func (p *Plugin) markTaskOnPhone(user, bot, task string, on bool) {
	p.updateCloudTask(user, bot, task, func(t *cloudTask) bool {
		if t.OnPhone == on {
			return false
		}
		t.OnPhone = on
		return true
	})
}

func (p *Plugin) taskOnPhone(user, bot, task string) bool {
	if p.localOwner(user, bot, task) != "" {
		return true
	}
	if p.cloudPersonFor(user).cloudFirst() && p.cloudFirstDevice(user) {
		// cloud-first: the devices' reports are the truth (docs/relay-cloud-first.md, review #2)
		return p.pageOnPhone(user, bot, task)
	}
	t := p.readCloudTask(user, bot, task)
	return t != nil && t.OnPhone
}

// phoneTaskOf: a task not on its site's held route whose page is on a phone: its commands go to the phone.
func (p *Plugin) phoneTaskOf(rt *cloudRoute, bot, task string) bool {
	return rt != nil && rt.held() && rt.taskIndex(bot, task) < 0 && p.taskOnPhone(rt.User, bot, task)
}

func (p *Plugin) markTaskMoved(user, bot, task, to string) {
	p.updateCloudTask(user, bot, task, func(t *cloudTask) bool {
		if t.MovedTo == to {
			return false
		}
		t.MovedTo = to
		return true
	})
}

func moveNoteText(to, url string) string {
	where := "to the cloud"
	if to == routePhone {
		where = "back to the phone"
	}
	if url == "" {
		url = "its last address"
	}
	return fmt.Sprintf("The page moved %s and was reopened at %s; read it again before acting. The layout may differ.", where, url)
}

// pendingNote: the move note for a command about to be sent to side, when its task's page moved there (after what
// the person did before it returned, for a page the person had).
func (p *Plugin) pendingNote(rec *commandRecord, side string) string {
	if t := p.readCloudTask(rec.User, rec.Bot, rec.Task); t != nil && t.MovedTo == side {
		note := moveNoteText(side, t.URL)
		if side == routeCloud && t.PersonNote != "" {
			note = t.PersonNote + " " + note
		}
		return note
	}
	return ""
}

// MARK: the index of open commands

func (p *Plugin) indexCommand(rec *commandRecord) {
	add := func(ids []string) []string {
		for _, id := range ids {
			if id == rec.ID {
				return ids
			}
		}
		return append(ids, rec.ID)
	}
	_ = p.updateIDList(openKey(rec.User, rec.Bot, rec.Task), cloudIndexTTL, add)
	if rec.Site != "" {
		_ = p.updateIDList(siteOpenKey(rec.User, rec.Site), cloudIndexTTL, add)
	}
}

func (p *Plugin) unindexCommand(rec *commandRecord) {
	drop := func(ids []string) []string {
		kept := ids[:0]
		for _, id := range ids {
			if id != rec.ID {
				kept = append(kept, id)
			}
		}
		return kept
	}
	_ = p.updateIDList(openKey(rec.User, rec.Bot, rec.Task), cloudIndexTTL, drop)
	if rec.Site != "" {
		_ = p.updateIDList(siteOpenKey(rec.User, rec.Site), cloudIndexTTL, drop)
	}
}

// MARK: which site a command belongs to

// cloudPhoneOnly: actions that never route (the person's own browser, bot apps, widgets, the Hub, relevance).
var cloudPhoneOnly = map[string]bool{"app_open": true, "app_report": true, "widget_report": true, "widget_snapshot": true, "chat_widget_snapshot": true,
	"app_snapshot": true, "hub_snapshot": true, "relevance_explain": true, "relevance_snapshot": true, "status": true,
	// a hidden tab on the person's phone, with their session: never the cloud browser's
	"app_browse_debug": true, "app_log": true,
	// cloud-first: the page the person has is on a phone; the phone returns it (docs/relay-cloud-first.md)
	"take_back": true}

// cloudCommandSite: the site a command runs on ("" for the phone only) and whether it opens a page (open/navigate
// with a url), which sets its task's site.
func cloudCommandSite(action string, args map[string]any, taskSite string) (string, bool) {
	if cloudPhoneOnly[action] || strings.HasPrefix(action, "relay_app_") || isAgentControl(action) {
		// Agent control is the person's app itself: never the cloud browser's.
		return "", false
	}
	if _, app := args["app"]; app {
		return "", false
	}
	u, _ := args["url"].(string)
	switch action {
	case "open", "navigate":
		if strings.TrimSpace(u) != "" {
			return siteOfURL(u), true
		}
	case "page_text":
		// The person's browser and the browsing context stay on the phone; a URL of the bot's own page of this
		// task follows the task.
		if u != "" && taskSite != "" && siteOfURL(u) == taskSite {
			return taskSite, false
		}
		return "", false
	case "close":
		if all, _ := args["all"].(bool); all {
			return "", false
		}
	}
	return taskSite, false
}

func commandArgs(raw json.RawMessage) map[string]any {
	args := map[string]any{}
	_ = json.Unmarshal(raw, &args)
	return args
}

// MARK: createCommand's hooks

// cloudSkipsOfflineCheck (hook in checkCommand): a person who is offline may still get a command whose site the
// cloud holds (or is about to take), and status / close {all} of a bot with pages in the cloud.
func (p *Plugin) cloudSkipsOfflineCheck(in commandInput, actor string) bool {
	cp := p.cloudPersonFor(in.UserID)
	if !cp.active() {
		return false
	}
	args := commandArgs(in.Args)
	if all, _ := args["all"].(bool); in.Action == "status" || (in.Action == "close" && all) {
		return len(p.botCloudTasks(in.UserID, actor)) > 0
	}
	taskSite := ""
	if t := p.readCloudTask(in.UserID, actor, in.Task); t != nil {
		taskSite = t.Site
	}
	if in.Action == "take_back" && taskSite != "" && cp.cloudFirst() {
		// the plugin answers take_back itself when no phone is there (cloudPrepare)
		return true
	}
	site, opens := cloudCommandSite(in.Action, args, taskSite)
	if site == "" || cp.keptOnPhone(site) {
		return false
	}
	if rt, _, _ := p.readRoute(in.UserID, site); rt != nil && rt.held() {
		return true
	}
	// "A new task while the phone is away" and the no-commit case: the cloud may take the site over.
	return opens || taskSite != ""
}

func (p *Plugin) unopenedConsent(t *cloudTask, rec *commandRecord) bool {
	if t == nil || t.ConsentOffer == "" || t.Site != rec.Site || t.OnPhone || t.LocalDevice != "" {
		return false
	}
	prior, _, err := p.readCommand(t.ConsentOffer)
	return err == nil && prior != nil && prior.ConsentStart && prior.Action == "open" &&
		prior.User == rec.User && prior.Bot == rec.Bot && prior.Task == rec.Task &&
		prior.Channel == rec.Channel && prior.RootID == rec.RootID && prior.Site == rec.Site &&
		prior.State == stateExpired && prior.Reason == reasonNoAck && prior.Device == "" &&
		prior.Claimed == 0 && prior.ConsentDevice == "" && len(prior.Released) == 0 &&
		!prior.CancelRequested && !prior.Fallback
}

// cloudPrepare (hook in createCommand, before the record is stored): a command of a person with the cloud browser
// on gets its site, keeps its event (to publish or forward it later), and is held when its site is not on the phone.
// Cloud-first (docs/relay-cloud-first.md): a command that opens a task's page, or names a task whose site is known and
// whose page is on no phone, starts the task in the cloud (a start commit); when it cannot, its event says why
// (cloud_fallback) or that the phone returns the page after the person allows the bot (cloud_first).
func (p *Plugin) cloudPrepare(cmd *newCommand, rec *commandRecord, event map[string]any) {
	// Rendering telemetry isn't a browser task. In particular its empty task key must
	// never wake the last website used by this bot's default task.
	if rec.Action == "widget_report" || rec.Action == "app_report" {
		return
	}
	// Resolve any unfinished login transfer on the source tab before
	// using the task, even for take_back (no target URL), cross-site
	// navigation and a person who has since switched cloud browsing off.
	t := p.readCloudTask(rec.User, rec.Bot, rec.Task)
	if t != nil && t.Site != "" {
		if _, _, err := p.readRoute(rec.User, t.Site); err != nil {
			rec.Cloud, rec.cloudRefuse = true, "cloud_unavailable"
			return
		}
		t = p.readCloudTask(rec.User, rec.Bot, rec.Task)
	}
	cp := p.cloudPersonFor(rec.User)
	if !cp.active() {
		if p.protectedReturn(rec, "") {
			rec.Cloud = true
			return
		}
		// A per-task choice also applies when the account opted out or
		// the administrator disabled the tier after the hand-over.
		if t != nil && t.LocalDevice != "" {
			args := commandArgs(cmd.in.Args)
			site, opens := cloudCommandSite(rec.Action, args, t.Site)
			if p.localResume(rec, t, site) {
				rec.Cloud, rec.TimeoutMS, rec.opens = true, cmd.timeout.Milliseconds(), opens
				if opens {
					rec.openURL, _ = args["url"].(string)
				}
				rec.Event, _ = json.Marshal(event)
			}
		}
		return
	}
	rec.Cloud, rec.TimeoutMS, rec.cloudTier = true, cmd.timeout.Milliseconds(), cp.tier
	// The event is kept as it is when this returns (cloud_first, cloud_fallback added on the way).
	defer func() { rec.Event, _ = json.Marshal(event) }()
	args := commandArgs(cmd.in.Args)
	taskSite := ""
	if t != nil {
		taskSite = t.Site
	}
	site, opens := cloudCommandSite(rec.Action, args, taskSite)
	if p.protectedReturn(rec, site) {
		return
	}
	rec.opens = opens
	if opens {
		rec.openURL, _ = args["url"].(string)
	}
	if p.waitingForChoice(rec) {
		return
	}
	if p.localResume(rec, t, site) {
		if t.LoginLocal {
			event["cloud_fallback"] = "login_required"
		}
		if code, extra := p.handOverAnswer(rec); code != "" {
			rec.cloudRefuse, rec.cloudRefuseExtra = code, extra
		}
		return
	}
	if rec.Action == "take_back" && taskSite != "" {
		// The page is the cloud's already, or on its way there (a return the phone committed): nothing to move.
		h := p.activeTaskHandOver(rec.User, rec.Bot, rec.Task)
		if rt, _, _ := p.readRoute(rec.User, taskSite); rt != nil && rt.held() && rt.taskIndex(rec.Bot, rec.Task) >= 0 &&
			(h == nil || (rt.Origin == reasonReturn && rt.Since >= h.Started)) {
			if rt.RequireCloud && rt.State != routeCloud {
				rec.cloudOK = map[string]any{"ok": false, "error": "person_in_control", "outcome": "The person is returning this page. Wait for confirmation before reading it."}
				return
			}
			if rt.State != routeCloud && (rt.ReturnSnapshot != "" || rec.CloudOnly) {
				rec.cloudOK = map[string]any{"ok": false, "error": "return_pending", "phase": "queued",
					"outcome": "The cloud has not confirmed this page yet. Check the same task before acting."}
				return
			}
			rec.cloudOK = map[string]any{"ok": true, "runs_on": routeCloud, "moved": rt.State != routeCloud,
				"outcome": "the page already runs in the person's cloud browser (or is on its way there): read it before acting"}
			return
		}
		if hold := p.activeTaskHandOver(rec.User, rec.Bot, rec.Task); hold != nil && hold.OpenedDevice != "" {
			// An acknowledged handover remains the person's even if their
			// latest page report expired. Only that device can send it back.
			rec.Site, rec.LocalDevice, rec.Origin = taskSite, hold.OpenedDevice, hold.OpenedDevice
			if !p.pageOnPhone(rec.User, rec.Bot, rec.Task) {
				rec.cloudRefuse = "person_in_control"
				rec.cloudRefuseExtra = map[string]any{"handover_id": hold.ID, "handover_kind": hold.Kind,
					"outcome": "The person has opened this request. Wait for them to return the authenticated page."}
			}
			return
		}

	}
	phoneThere := func() bool { online, _ := p.cloudPresence(rec.User); return online }
	if rec.Action == "take_back" && cp.cloudFirst() && p.activeTaskHandOver(rec.User, rec.Bot, rec.Task) != nil &&
		(!p.pageOnPhone(rec.User, rec.Bot, rec.Task) || !phoneThere()) {
		// The person never opened the request (or the phone with the page is not there to return it): it ends, and the
		// task starts in the cloud again from its last state; a phone that has a copy closes it when it wakes.
		if ended := p.endTaskHandOver(rec.User, rec.Bot, rec.Task, "done", "agent"); ended == nil || ended.Auto != "agent" || ended.State != "done" {
			rec.cloudRefuse = "person_in_control"
			return
		}
		moved := p.restartInCloud(rec.User, rec.Bot, rec.Task)
		rec.cloudOK = map[string]any{"ok": true, "runs_on": routeCloud, "moved": moved, "handover_ended": true,
			"outcome": "the person had not opened your request; it is ended and the page runs in the cloud again: read it before acting"}
		if moved && rec.CloudOnly {
			rec.cloudOK = map[string]any{"ok": false, "error": "return_pending", "handover_ended": true,
				"phase": "queued", "outcome": "The return started. Wait for the worker to confirm ownership."}
		}
		if !moved {
			rec.cloudOK = map[string]any{"ok": false, "error": "not_moved", "runs_on": routePhone, "handover_ended": true,
				"outcome": "the request is ended (no card is left for the person); your next command reopens the page"}
		}
		return
	}
	if cp.cloudFirst() && p.cloudFirstDevice(rec.User) {
		if code, extra := p.handOverAnswer(rec); code != "" {
			// The task's hand-over is active (docs/relay-cloud-first.md, review #4): the bot waits for its end; nothing
			// is published or held, and no missed ack moves the page back to the cloud under the person.
			rec.cloudRefuse, rec.cloudRefuseExtra = code, extra
			return
		}
	}
	if site == "" {
		return
	}
	now := p.clock()
	if cp.keptOnPhone(site) {
		if cp.cloudFirst() && (opens || taskSite != "") {
			event["cloud_fallback"] = "kept_on_phone"
		}
		return
	}
	rec.Site = site
	rt, _, err := p.readRoute(rec.User, site)
	if err != nil || rt == nil {
		rec.cloudRefuse = "cloud_unavailable"
		return
	}
	// Reading the route may have recovered a pending owner update
	// written after the task lookup at the top of this function.
	if rt.State == routePhone && rt.Failed == "login_required" {
		if latest := p.readCloudTask(rec.User, rec.Bot, rec.Task); latest != nil && latest.LoginLocal && p.localResume(rec, latest, site) {
			event["cloud_fallback"] = "login_required"
			return
		}
	}
	rt = p.sweepRoute(rt) // a takeover that never finished does not hold the command
	// Cloud-first: a task is on a phone while a device reports its page (review #2), and only a device that knows
	// cloud-first gets start commits (review #10).
	cloudFirst := cp.cloudFirst() && p.cloudFirstDevice(rec.User)
	onPhone := p.pageOnPhone(rec.User, rec.Bot, rec.Task)
	switch {
	case p.phoneTaskOf(rt, rec.Bot, rec.Task):
		// its page is on the phone (taken back, not committed again): published as on a phone route
	case rt != nil && rt.held():
		if !p.taskAdmitted(rec.User, rec.Bot, rec.Task) {
			rec.cloudRefuse = "needs_person"
			return
		}
		if rec.Confirm && rt.State == routeCloud && rt.CloudFirst && cloudFirst && rt.taskIndex(rec.Bot, rec.Task) >= 0 &&
			choiceText(args) != "" && p.hasChoiceDevice(rec.User) {
			event["cloud_choice"] = true
		}
		p.holdFields(rec, now)
	case cloudFirst && rec.Action == "close" && !onPhone && rt != nil && !rt.PendingTakeback && (rec.CloudOnly || !phoneThere()) &&
		(t == nil || (!t.OnPhone && t.LocalDevice == "" && t.LocalSite == "")) && p.activeTaskHandOver(rec.User, rec.Bot, rec.Task) == nil:
		// The page is neither in the cloud nor on a phone. Starting a cloud page only to close it can fail its
		// sign-in check and leave the site with a refusal.
		rec.cloudRefuse = "no_browser"
		rec.cloudRefuseExtra = map[string]any{"phase": "queued", "outcome": "There is no browser page of this task. No page was closed."}
	case cloudFirst && rec.Action == "close" && !onPhone && p.activeTaskHandOver(rec.User, rec.Bot, rec.Task) == nil:
		// A phone may still have the page (its last result says so, or it is there to ask): only it can close it.
	case cloudFirst && (opens || taskSite != "") && !onPhone:
		why := p.cloudStartRefusal(cp, rt, rec, now)
		if why == "" {
			rec.startCommit = true
			p.holdFields(rec, now)
			return
		}
		if why == "not_allowed" {
			if online, _ := p.cloudPresence(rec.User); !online {
				// Nobody is there to allow the bot: as a new task while away.
				rec.cloudRefuse = "needs_person"
				return
			}
			// Older devices open locally then move. New ones can yield an unopened URL after consent.
			event["cloud_first"] = true
			if opens && rec.Action == "open" && (taskSite == "" || p.unopenedConsent(t, rec)) {
				rec.ConsentStart = true
				event["features"] = append(append([]string(nil), pluginFeatures...), featureConsentStart)
			}
		} else {
			event["cloud_fallback"] = why
			if why == "refused" {
				event["cloud_refusal_cached"] = true
			}
		}
		if t != nil && t.MovedTo == routePhone {
			rec.MoveNote = moveNoteText(routePhone, t.URL)
		}
	case opens || taskSite != "":
		// The person's devices are all gone: the cloud takes the site over by need (only for a bot they allowed).
		if st, err := p.API.GetUserStatus(rec.User); err == nil && st != nil && st.Status == model.StatusOffline {
			if online, _ := p.cloudPresence(rec.User); !online && p.cloudReachable(cp.tier) {
				if !p.botAllowed(rec.User, rec.Bot) { // a new task while away: the bot must be one that may start tasks
					rec.cloudRefuse = "needs_person"
					return
				}
				rec.awayCommit = true
				p.holdFields(rec, now)
				return
			}
		}
		fallthrough
	default:
		if t != nil && t.MovedTo == routePhone {
			rec.MoveNote = moveNoteText(routePhone, t.URL)
		}
	}
}

// cloudStartRefusal: why a cloud-first start may not happen ("" when it may): the site refused the cloud lately,
// another task's page is on a phone on the site (one holder), the person has not allowed the bot, or the tier does not
// answer.
func (p *Plugin) cloudStartRefusal(cp cloudPerson, rt *cloudRoute, rec *commandRecord, now time.Time) string {
	if p.localOwner(rec.User, rec.Bot, rec.Task) != "" {
		return "site_on_phone"
	}
	ms := now.UnixMilli()
	switch {
	case rt != nil && rt.refusedRecently(ms) && (!rec.CloudOnly || ms-rt.RefusedAt < refusedRetry.Milliseconds()):
		// The day-long memory only picks where ordinary tasks start. A request that requires the cloud has no
		// phone to fall back to, so it makes a new attempt, at most one a minute.
		return "refused"
	case rt != nil && rt.fullRecently(ms):
		return "cloud_full"
	case (rt != nil && rt.handOverPending()) || p.siteOnPhone(rec.User, rec.Site, rec.Bot, rec.Task):
		return "site_on_phone"
	case !p.taskAdmitted(rec.User, rec.Bot, rec.Task):
		return "not_allowed"
	case !p.cloudReachable(cp.tier):
		return "cloud_unavailable"
	}
	return ""
}

// A take_back transfers the existing page. It never navigates, reads or
// acts on the device. Only the exact page owner may claim this signal.
func (p *Plugin) cloudReturnOwner(r *commandRecord) string {
	if !r.Cloud || r.Action != "take_back" || r.State != stateSent || r.Target != "" || r.Task == "" {
		return ""
	}
	t := p.readCloudTask(r.User, r.Bot, r.Task)
	cp := p.cloudPersonFor(r.User)
	if t == nil {
		return ""
	}
	site := t.Site
	if t.LocalSite != "" {
		site = t.LocalSite
	}
	if site == "" || t.Channel != r.Channel || t.Root != r.RootID ||
		!cp.cloudFirst() || cp.keptOnPhone(site) || !p.taskAdmitted(r.User, r.Bot, r.Task) {
		return ""
	}
	// A deliberate "continue on this device" needs a new person-initiated
	// return. Never lift it because an agent requested control.
	if t.LocalDevice != "" && !t.LoginLocal {
		return ""
	}
	owner := r.LocalDevice
	for device, report := range p.freshReports(r.User) {
		for _, pg := range report.Pages {
			if pg.Bot != r.Bot || pg.Task != r.Task {
				continue
			}
			if (owner != "" && owner != device) || pg.Site == "" || cp.keptOnPhone(pg.Site) {
				return ""
			}
			owner = device
		}
	}
	if !routedDevice(owner) {
		return ""
	}
	r.Site = site
	return owner
}

func (r *commandRecord) isReturnControl() bool {
	return r.CloudOnly && r.Cloud && r.ReturnControl && r.Action == "take_back" &&
		r.Target == "" && r.Task != "" && r.Site != "" && routedDevice(r.LocalDevice)
}

// A strict open may have been rejected before creating any task.
// Report an empty task without sending close to an arbitrary phone.
func (p *Plugin) noCloudPage(r *commandRecord) bool {
	if r.Action != "close" || r.CloseAll || r.Task == "" || r.Site != "" || r.LocalDevice != "" {
		return false
	}
	raw, err := p.kvGet(cloudTaskKey(r.User, r.Bot, r.Task))
	if err != nil {
		return false
	}
	if len(raw) != 0 {
		var t cloudTask
		if json.Unmarshal(raw, &t) != nil || t.Site != "" || t.LocalSite != "" || t.LocalDevice != "" || t.OnPhone {
			return false
		}
	}
	if p.pageOnPhone(r.User, r.Bot, r.Task) || p.activeTaskHandOver(r.User, r.Bot, r.Task) != nil {
		return false
	}
	routes, _ := p.readRoutes(r.User)
	return routes.holder(r.Bot, r.Task, p.clock().UnixMilli()) == ""
}

// A cloud-only action can wait for the worker or be answered by the
// plugin. Never publish an open, a consent URL or a fallback to a phone.
func (p *Plugin) requireCloudDestination(r *commandRecord, event map[string]any) {
	if r.Cloud && (r.State == stateHeld || r.cloudOK != nil) {
		return
	}
	why, _ := event["cloud_fallback"].(string)
	switch {
	case r.cloudRefuse == "needs_person" && r.cloudRefuseExtra["handover_id"] == nil:
		why = "permission_required"
	case r.cloudRefuse == "cloud_unavailable":
		why = "cloud_unavailable"
	case r.cloudRefuse != "":
		return // preserve a pending handover or the person's control
	case p.noCloudPage(r):
		r.Cloud, r.cloudRefuse = true, "no_browser"
		r.cloudRefuseExtra = map[string]any{"phase": "queued", "outcome": "There is no browser task here. No page was closed."}
		return
	case r.Action == "take_back":
		if owner := p.cloudReturnOwner(r); owner != "" {
			r.LocalDevice, r.Origin, r.ReturnControl = owner, owner, true
			event["args"] = "{}"
			delete(event, "task_title")
			r.Event, _ = json.Marshal(event)
			return
		}
		why = "return_owner_required"
	case why == "refused" && event["cloud_refusal_cached"] == true:
		why = "recent_refusal"
	case event["cloud_first"] == true:
		why = "permission_required"
	case !r.Cloud:
		why = "cloud_unavailable"
	case why == "" && r.Site != "" && p.pageOnPhone(r.User, r.Bot, r.Task):
		why = "page_on_phone"
	case why == "":
		why = "device_required"
	}
	r.Cloud, r.ConsentStart, r.Event = true, false, nil
	r.cloudRefuse, r.cloudRefuseExtra = "cloud_only_unavailable", map[string]any{"cloud_reason": why, "phase": "queued"}
}

func (p *Plugin) refuseDeviceFallback(rec *commandRecord, why string) bool {
	return p.cloudAnswer(rec.ID, func(r *commandRecord) bool {
		return r.CloudOnly && (r.State == stateSent || r.State == stateHeld) && r.State == rec.State &&
			r.Target == rec.Target && r.RouteEpoch == rec.RouteEpoch
	}, func(r *commandRecord) map[string]any {
		res := cloudErrorResult(r, "cloud_only_unavailable", "queued")
		if why != "" {
			res["cloud_reason"] = why
		}
		return res
	})
}

// cloudDispatch (hook in createCommand, after the record is stored): the task's bookkeeping, the index, the away
// commit, status and close {all} across both sides, and the first reconcile. True when the command must not be
// published to the devices now.
func (p *Plugin) cloudDispatch(cmd *newCommand, rec *commandRecord) bool {
	if p.refuseEarlyClose(rec) {
		return true
	}
	if !rec.Cloud {
		return false
	}
	if rec.cloudOK != nil {
		ok := rec.cloudOK
		p.cloudAnswer(rec.ID, func(r *commandRecord) bool { return r.State == stateSent && r.Target == "" },
			func(r *commandRecord) map[string]any { return ok })
		return true
	}
	if rec.cloudRefuse != "" {
		// Answered at once, never held and never on the route.
		code, extra := rec.cloudRefuse, rec.cloudRefuseExtra
		if code == "no_browser" && rec.Action == "close" && rec.Site != "" {
			p.setTaskSite(rec.User, rec.Bot, rec.Task, "", nil) // closed: a later command does not reopen the site
		}
		p.cloudAnswer(rec.ID, func(r *commandRecord) bool { return r.State == stateSent && r.Target == "" },
			func(r *commandRecord) map[string]any {
				res := cloudErrorResult(r, code, "")
				for k, v := range extra {
					res[k] = v
				}
				if extra["handover_pending"] == true {
					res["outcome"] = "the person has not opened your request yet; the page comes to their phone when they do. A message comes in this chat when they are done: end your turn and wait for it"
				}
				return res
			})
		return true
	}
	prev := p.noteTask(rec, cmd)
	if rec.ConsentStart {
		// The command ID is durable now. Only the winner of the task CAS
		// may publish an offer, even when two retries observed the same expiry.
		current := p.readCloudTask(rec.User, rec.Bot, rec.Task)
		if current == nil || current.ConsentOffer != rec.ID {
			p.cloudAnswer(rec.ID, func(r *commandRecord) bool { return r.State == stateSent && r.Target == "" }, func(r *commandRecord) map[string]any {
				return map[string]any{"ok": false, "error": "open_pending", "phase": "queued", "outcome": "This task has another open in progress. Nothing ran. Wait for its result."}
			})
			return true
		}
	}
	if rec.opens && prev != "" && prev != rec.Site {
		p.leaveRoute(rec.User, rec.Bot, rec.Task, prev, true)
	}
	if rec.Site != "" {
		p.indexCommand(rec)
	}
	args := commandArgs(cmd.in.Args)
	if all, _ := args["all"].(bool); rec.Action == "close" && all {
		if p.closeAllInCloud(rec) {
			return true
		}
	}
	if rec.Action == "status" && p.statusFromCloud(rec) {
		return true
	}
	if rec.Site == "" {
		return false
	}
	if rec.awayCommit {
		p.awayCommit(rec)
	}
	if rec.startCommit {
		if !p.startCommit(rec) {
			p.API.LogInfo("relay browser: a cloud-first start found the site taken meanwhile", "site", rec.Site)
		}
	}
	p.joinRoute(rec)
	p.cloudReconcile(rec.ID, failedAt{})
	cur, _, _ := p.readCommand(rec.ID)
	return cur == nil || cur.State != stateSent || cur.Target != ""
}

// noteTask keeps what the plugin knows of the command's task; the task's previous site.
func (p *Plugin) noteTask(rec *commandRecord, cmd *newCommand) string {
	prev := ""
	botName := displayName(cmd.caller)
	p.updateCloudTask(rec.User, rec.Bot, rec.Task, func(t *cloudTask) bool {
		prev = t.Site
		// Re-evaluate the exact old offer on every CAS retry. An earlier
		// command may have won between cloudPrepare and insertion.
		if rec.ConsentStart && t.Site != "" && t.ConsentOffer != rec.ID && !p.unopenedConsent(t, rec) {
			return false
		}
		changed := false
		set := func(field *string, value string) {
			if value != "" && *field != value {
				*field, changed = value, true
			}
		}
		set(&t.Channel, rec.Channel)
		set(&t.Root, rec.RootID)
		set(&t.Title, rec.TaskTitle)
		set(&t.BotName, botName)
		set(&t.Lang, rec.Lang)
		if rec.opens {
			offer := ""
			if rec.ConsentStart {
				offer = rec.ID
			}
			if offer != t.ConsentOffer {
				t.ConsentOffer, changed = offer, true
			}
		}
		if rec.opens && t.LocalSite != "" {
			t.LocalSite, changed = "", true
		}
		if rec.opens && (t.Site != rec.Site || t.URL != rec.openURL) {
			t.Site, t.URL, changed = rec.Site, trimRunes(rec.openURL, 2048), true
		}
		return changed
	})
	return prev
}

// noteLocalOpen keeps the site of a page opened while the person's cloud browser is off. When they turn it on, the
// task's own take_back must still recognize the page.
func (p *Plugin) noteLocalOpen(rec *commandRecord, cmd *newCommand) {
	if rec.Cloud || rec.CloudOnly || rec.Task == "" {
		return
	}
	cp := p.cloudPersonFor(rec.User)
	if !cp.available || !cp.allowed || cp.active() {
		return
	}
	args := commandArgs(cmd.in.Args)
	site, opens := cloudCommandSite(rec.Action, args, "")
	if !opens || site == "" {
		return
	}
	p.updateCloudTask(rec.User, rec.Bot, rec.Task, func(t *cloudTask) bool {
		if t.LocalSite == site && t.Site == "" && t.Channel == rec.Channel && t.Root == rec.RootID {
			return false
		}
		// The task left its earlier site: a later command must not start that one in the cloud either.
		t.LocalSite, t.Site, t.URL, t.Channel, t.Root = site, "", "", rec.Channel, rec.RootID
		return true
	})
}

func (p *Plugin) forgetLocalOpen(user, bot, task string) {
	if t := p.readCloudTask(user, bot, task); t == nil || t.LocalSite == "" {
		return
	}
	p.updateCloudTask(user, bot, task, func(t *cloudTask) bool {
		if t.LocalSite == "" {
			return false
		}
		t.LocalSite = ""
		return true
	})
}

// joinRoute puts the command's task on its site's route while the site is not on the phone.
func (p *Plugin) joinRoute(rec *commandRecord) {
	if rec.LocalDevice != "" {
		return
	}
	entry := p.routeTaskFor(rec.User, rec.Bot, rec.Task, rec.TaskTitle, "")
	now := p.clock().UnixMilli()
	allowedBot := p.botAllowed(rec.User, rec.Bot) // only a bot that may start tasks lends its grant to a new one
	onPhone := p.taskOnPhone(rec.User, rec.Bot, rec.Task)
	pageURL := rec.openURL
	if pageURL == "" {
		if t := p.readCloudTask(rec.User, rec.Bot, rec.Task); t != nil {
			pageURL = t.URL
		}
	}
	storedGrant := p.botGrant(rec.User, rec.Bot, rec.Site, pageURL)
	_, cur, changed, err := p.updateRoute(rec.User, rec.Site, func(rt *cloudRoute) bool {
		if !rt.held() {
			return false
		}
		i := rt.taskIndex(rec.Bot, rec.Task)
		if i < 0 && onPhone {
			return false // its page is on the phone: it never joins a route the cloud holds
		}
		if i < 0 {
			entry.LastCommandAt = now
			// The eval grant is the bot's in substance (Always Allow, its site grants): a task joining after the
			// commit takes it from another task of the same bot, so later committed and need bodies carry it.
			for _, t := range rt.Tasks {
				if allowedBot && t.Bot == rec.Bot && t.Eval != nil {
					ev := *t.Eval
					ev.Trusted = ev.Trusted && evalSiteAllowed(parseSites(p.config().EvalAllowedSites), rec.Site, pageURL)
					ev.Origins = append([]string{}, t.Eval.Origins...)
					entry.Eval = &ev
					break
				}
			}
			if entry.Eval == nil && allowedBot && storedGrant != nil {
				entry.Eval = storedGrant // the bot's last grant from a phone commit
			}
			rt.Tasks = append(rt.Tasks, entry)
			return true
		}
		rt.Tasks[i].LastCommandAt = now
		if rec.opens && rec.openURL != "" {
			rt.Tasks[i].URL = trimRunes(rec.openURL, 2048)
		}
		return true
	})
	if err == nil && changed {
		p.publishRoute(cur)
	}
}

// awayCommit: the plugin commits a site itself when every device of the person is gone (a new task while the phone
// is away, or a phone killed or offline without a commit); the service takes it over by need.
func (p *Plugin) awayCommit(rec *commandRecord) {
	p.tryAwayCommit(rec, nil)
}

// The fast disconnect path rechecks ownership at each route CAS, including on contention.
func (p *Plugin) tryAwayCommit(rec *commandRecord, eligible func(*cloudRoute) bool) bool {
	now := p.clock().UnixMilli()
	_, lastSeen := p.cloudPresence(rec.User)
	hideAt := now - 10_000
	if lastSeen > 0 && lastSeen < hideAt {
		hideAt = lastSeen
	}
	entry := p.routeTaskFor(rec.User, rec.Bot, rec.Task, rec.TaskTitle, rec.openURL)
	entry.LastCommandAt = now
	// the bot's last grant from a phone commit, while it may start tasks (trusted only on an EvalAllowedSites site)
	entry.Eval = p.botGrant(rec.User, rec.Bot, rec.Site, entry.URL)
	old, cur, changed, err := p.updateRoute(rec.User, rec.Site, func(rt *cloudRoute) bool {
		if rt.State != routePhone || rec.LocalDevice != "" || p.localOwner(rec.User, rec.Bot, rec.Task) != "" || (eligible != nil && !eligible(rt)) {
			return false
		}
		prev := rt.Device
		rt.setState(routeCommitted, "", now)
		rt.Away, rt.HideAt, rt.Tier, rt.Reason, rt.Failed = true, hideAt, rec.cloudTier, "away", ""
		rt.CloudFirst, rt.Origin, rt.Fresh = p.cloudPersonFor(rec.User).cloudFirst(), "away", nil
		if rec.State == stateClaimed && routedDevice(rec.Device) {
			// A lost claim identifies the actual phone, including on the site's very first move.
			rt.PhoneDevice = rec.Device
		} else if rt.PhoneDevice == "" {
			rt.PhoneDevice = prev
		}
		// Only the new command's task: tasks a phone route kept from an earlier move (closed, or of a bot no longer
		// allowed, with their old grants) never ride an away commit.
		rt.Tasks = []routeTask{entry}
		return true
	})
	if err != nil || !changed {
		return false
	}
	p.markTaskOnPhone(rec.User, rec.Bot, rec.Task, false)
	p.cloudSend(cur.Tier, "/v1/committed", p.committedBody(cur, true))
	p.afterRouteChange(old, cur, "")
	return true
}

// startCommit (cloud-first, docs/relay-cloud-first.md): the plugin commits a site for a task that starts in the cloud.
// The 10 s rule is for hides, so hide_at is 10 s back; the service takes it over at once (need), after the seed of a
// device that is there (its cookies for the site) or seed_wait_ms. A route that is no longer the phone's (another task
// started it meanwhile) is joined instead (cloudDispatch's joinRoute).
func (p *Plugin) startCommit(rec *commandRecord) bool {
	now := p.clock().UnixMilli()
	online := p.seedWanted(rec.User)
	entry := p.routeTaskFor(rec.User, rec.Bot, rec.Task, rec.TaskTitle, rec.openURL)
	entry.LastCommandAt = now
	entry.Eval = p.botGrant(rec.User, rec.Bot, rec.Site, entry.URL) // trusted only on an EvalAllowedSites site
	key := rec.Bot + "/" + rec.Task
	old, cur, changed, err := p.updateRoute(rec.User, rec.Site, func(rt *cloudRoute) bool {
		if rt.State != routePhone || rt.handOverPending() || p.localOwner(rec.User, rec.Bot, rec.Task) != "" {
			return false // held, or about to be a phone's for a hand-over
		}
		if rec.ConsentDevice != "" && !p.consentStartStillHeld(rec, rt) {
			return false
		}
		prev := rt.Device
		rt.setState(routeCommitted, "", now)
		rt.Away, rt.HideAt, rt.Tier, rt.Reason, rt.Failed = false, now-10_000, rec.cloudTier, reasonStart, ""
		rt.CloudFirst, rt.Origin, rt.Seed = true, reasonStart, online
		rt.Fresh = nil
		if rec.opens {
			rt.Fresh = []string{key} // a page opened for the first time: no move note
		}
		if rt.PhoneDevice == "" {
			rt.PhoneDevice = prev
		}
		rt.Tasks = []routeTask{entry}
		return true
	})
	if err != nil || !changed {
		return false
	}
	p.markTaskOnPhone(rec.User, rec.Bot, rec.Task, false)
	body := p.committedBody(cur, true)
	start := *cur
	p.afterRouteChange(old, cur, "")
	p.cloudSendOr(start.Tier, "/v1/committed", body, func() {
		p.releaseIncompleteRoute(&start, "cloud_unavailable")
	})
	return true
}

// cloudMissedAck (hook in settle): a command published to the person's devices got no ack in its window. Mattermost
// keeps a killed app's WebSocket (and so the person's status) for tens of seconds, so the away rule's presence check
// cannot see a phone that was swiped away or crashed; the missed ack is the dead-man's confirmation instead. When the
// person's cloud browser is on, the task may run there (allowed_bots or continue_tasks) and its site is known, the
// command is held and the site committed for the cloud by need (an away commit), instead of expiring no_ack. True
// when it did.
func (p *Plugin) cloudMissedAck(rec *commandRecord) bool {
	now := p.clock()
	if !rec.Cloud || rec.Site == "" || rec.State != stateSent || rec.Target != "" || len(rec.RefusedDevices) > 0 || len(rec.Released) > 0 ||
		rec.CancelRequested || len(rec.Event) == 0 || now.UnixMilli() < rec.AckBy || now.UnixMilli() >= rec.Deadline || rec.Fallback {
		return false
	}
	if rec.LocalDevice != "" {
		return p.unansweredLocal(rec, false)
	}
	if p.localOwner(rec.User, rec.Bot, rec.Task) != "" {
		return false
	}
	if hold := p.activeTaskHandOver(rec.User, rec.Bot, rec.Task); hold != nil {
		if hold.ReturnDevice != "" || hold.OpenedDevice != "" || rec.Action != "take_back" || !p.cloudPersonFor(rec.User).cloudFirst() {
			return false // the person has the page (or is about to): it never moves back under them
		}
		// The agent takes the page back and the phone that has it does not answer (asleep, gone): the request ends and
		// the task starts in the cloud again from its last state; the phone closes its copy when it wakes (the site is
		// committed by a start).
		if ended := p.endTaskHandOver(rec.User, rec.Bot, rec.Task, "done", "agent"); ended == nil || ended.Auto != "agent" || ended.State != "done" {
			return false
		}
		moved := p.restartInCloud(rec.User, rec.Bot, rec.Task)
		return p.cloudAnswer(rec.ID, func(r *commandRecord) bool { return r.State == stateSent && r.Target == "" },
			func(r *commandRecord) map[string]any {
				if !moved {
					return map[string]any{"ok": false, "error": "not_moved", "runs_on": routePhone, "handover_ended": true,
						"outcome": "the person's phone did not answer; the request is ended and your next command reopens the page"}
				}
				return map[string]any{"ok": true, "runs_on": routeCloud, "moved": true, "handover_ended": true,
					"outcome": "the person's phone did not answer; the request is ended and the page runs in the cloud again from its last state: read it before acting"}
			})
	}
	cp := p.cloudPersonFor(rec.User)
	if !cp.active() || cp.keptOnPhone(rec.Site) || !p.taskAdmitted(rec.User, rec.Bot, rec.Task) || !p.cloudReachable(cp.tier) {
		return false
	}
	rt, _, _ := p.readRoute(rec.User, rec.Site)
	if rt == nil || rt.handOverPending() || rt.refusedRecently(now.UnixMilli()) || rt.fullRecently(now.UnixMilli()) {
		return false
	}
	if rec.Action == "close" && rt.State == routePhone && cp.cloudFirst() {
		return false // no cloud page starts only to be closed
	}
	if rt.State == routePhone && rt.Failed == "login_required" && now.UnixMilli()-rt.Since < refusedRetry.Milliseconds() {
		return false // the cloud showed a sign-in screen just now
	}
	after, changed, _ := p.updateCommand(rec.ID, func(r *commandRecord) bool {
		if r.State != stateSent || r.Target != "" || len(r.Released) > 0 || now.UnixMilli() < r.AckBy || now.UnixMilli() >= r.Deadline {
			return false
		}
		p.holdFields(r, now)
		return true
	})
	if !changed || after == nil {
		return false
	}
	p.API.LogInfo("relay browser: no device acked a command; the cloud takes its site over", "site", rec.Site)
	p.markTaskOnPhone(rec.User, rec.Bot, rec.Task, false) // the phone that had its page is gone
	if rt.State == routePhone {
		after.cloudTier = cp.tier
		p.awayCommit(after)
	} else {
		p.joinRoute(after) // the site is already the cloud's (another task's away commit): this task joins it
	}
	p.cloudReconcile(rec.ID, failedAt{})
	return true
}

// MARK: status and close {all} across both sides

type cloudTaskView struct {
	routeTask
	Site string
}

// botCloudTasks: the bot's tasks whose site is not on the phone.
func (p *Plugin) botCloudTasks(user, bot string) []cloudTaskView {
	var out []cloudTaskView
	for _, r := range p.personRoutes(user) {
		if !r.held() {
			continue
		}
		for _, t := range r.Tasks {
			if t.Bot == bot {
				out = append(out, cloudTaskView{routeTask: t, Site: r.Site})
			}
		}
	}
	return out
}

func (p *Plugin) personAway(user string) bool {
	online, _ := p.cloudPresence(user)
	return !online
}

// statusFromCloud: a status for a bot with pages in the cloud while the person's devices are gone is answered by the
// plugin from the routes (otherwise the phone answers and the view adds the cloud's pages).
func (p *Plugin) statusFromCloud(rec *commandRecord) bool {
	tasks := p.botCloudTasks(rec.User, rec.Bot)
	if len(tasks) == 0 || !p.personAway(rec.User) {
		return false
	}
	return p.cloudAnswer(rec.ID, func(r *commandRecord) bool { return r.State == stateSent && r.Target == "" },
		func(r *commandRecord) map[string]any {
			return map[string]any{"ok": true, "outcome": fmt.Sprintf("the person's phone is away; %d of your pages run in the cloud", len(tasks)),
				"tasks": cloudTaskEntries(tasks)}
		})
}

func cloudTaskEntries(tasks []cloudTaskView) []map[string]any {
	out := []map[string]any{}
	for _, t := range tasks {
		out = append(out, map[string]any{"task": t.Task, "title": t.Title, "url": t.URL, "site": t.Site,
			"state": "working", "runs_on": "cloud"})
	}
	return out
}

// closeAllInCloud: close {all: true} ends the bot's cloud tasks too; while the person's devices are gone the plugin
// answers it (true), else the phone closes its own pages and answers.
func (p *Plugin) closeAllInCloud(rec *commandRecord) bool {
	tasks := p.botCloudTasks(rec.User, rec.Bot)
	// Check the full scope before removing any sibling.
	if p.refuseEarlyClose(rec) {
		return true
	}
	for _, t := range tasks {
		p.endCloudTask(rec.User, rec.Bot, t.Task, "no_browser")
	}
	if len(tasks) == 0 || !p.personAway(rec.User) {
		return false
	}
	return p.cloudAnswer(rec.ID, func(r *commandRecord) bool { return r.State == stateSent && r.Target == "" },
		func(r *commandRecord) map[string]any {
			return map[string]any{"ok": true, "outcome": fmt.Sprintf("closed %d of your pages in the cloud", len(tasks)), "channel_pages": 0}
		})
}

// MARK: re-targeting

// failedAt: the service ended a move with a failure at this epoch: the commands it held answer the code.
type failedAt struct {
	epoch int64
	code  string
	// fallback: a cloud-first move failed with this code: its held commands go to the phone (their event says why)
	// instead of being answered.
	fallback string
}

func (p *Plugin) reconcileTask(user, bot, task string, f failedAt) {
	for _, id := range p.readIDList(openKey(user, bot, task)) {
		p.cloudReconcile(id, f)
	}
}

// cloudReconcile puts one open command where its site's route says: held while committed or moving, forwarded to the
// cloud's tier at the route's epoch while the cloud holds it, published to the devices while the phone does. The
// side effect (publish, forward, need) runs only when the route did not change meanwhile; otherwise it decides again.
func (p *Plugin) cloudReconcile(id string, f failedAt) {
	for range 6 {
		rec, _, err := p.readCommand(id)
		if err != nil || rec == nil {
			return
		}
		if rec.terminal() {
			p.unindexCommand(rec)
			return
		}
		if rec.LocalDevice != "" {
			p.cancelLocalOffer(rec)
			return
		}
		if !rec.Cloud || rec.Site == "" {
			return
		}
		rt, _, err := p.readRoute(rec.User, rec.Site)
		if err != nil || rt == nil {
			return
		}
		view, ff := rt, f
		if p.phoneTaskOf(rt, rec.Bot, rec.Task) {
			// a task whose page is on the phone: decided as on a phone route (published there), whoever holds the
			// site for its other tasks
			view = rt.clone()
			view.State, ff = routePhone, failedAt{}
		}
		effect, acted := p.reconcileStep(rec, view, ff)
		if !acted {
			return
		}
		again, _, err := p.readRoute(rec.User, rec.Site)
		if err != nil || again == nil {
			return
		}
		if again.Epoch == rt.Epoch && again.State == rt.State {
			if effect != nil {
				effect()
			}
			return
		}
	}
}

func (p *Plugin) holdFields(r *commandRecord, now time.Time) {
	r.State, r.Target, r.RouteEpoch, r.Device = stateHeld, "", 0, ""
	r.HeldAt = now.UnixMilli()
	r.Deadline = now.Add(p.cloudHoldLimit()).UnixMilli()
}

// restartWindows: a held (or re-targeted) command gets its whole ack window and timeout again.
func (p *Plugin) restartWindows(r *commandRecord, now time.Time) {
	timeout := time.Duration(r.TimeoutMS) * time.Millisecond
	if timeout <= 0 {
		timeout = defaultTimeout
	}
	r.Deadline = now.Add(timeout).UnixMilli()
	r.AckBy = now.Add(min(p.ackWindow(), timeout)).UnixMilli()
	r.HeldAt = 0
}

// reconcileStep decides for one record against one route. acted: the record changed (or an effect is due).
func (p *Plugin) reconcileStep(rec *commandRecord, rt *cloudRoute, f failedAt) (func(), bool) {
	now := p.clock()
	interrupted := func(code string) (func(), bool) {
		device := rec.Device
		return nil, p.cloudAnswer(rec.ID, func(r *commandRecord) bool { return r.State == stateClaimed && r.Device == device },
			func(r *commandRecord) map[string]any {
				return p.withContinues(r, cloudErrorResult(r, code, "executing"))
			})
	}
	if rt.held() && (rec.State == stateHeld || rec.State == stateSent) && p.refuseEarlyClose(rec) {
		return nil, true
	}
	if rt.held() && (rec.State == stateHeld || rec.State == stateSent) && !p.taskAdmitted(rec.User, rec.Bot, rec.Task) {
		// The cloud runs only bots the person allowed on the phone.
		state, target := rec.State, rec.Target
		return nil, p.cloudAnswer(rec.ID, func(r *commandRecord) bool { return r.State == state && r.Target == target },
			func(r *commandRecord) map[string]any { return cloudErrorResult(r, "needs_person", "queued") })
	}
	switch rt.State {
	case routePhone:
		failed := f.code != "" && f.epoch == rt.Epoch
		switch {
		case rt.RequireCloud && rt.Failed != "" && (rec.State == stateHeld || (rec.State == stateSent && rec.Target != "")):
			// A rejected return never grants the agent permission to use a phone.
			// Check the stored route too, since another reconciler can see it before the event.
			state, target := rec.State, rec.Target
			return nil, p.cloudAnswer(rec.ID, func(r *commandRecord) bool {
				return r.State == state && r.Target == target && r.RouteEpoch == rec.RouteEpoch
			}, func(r *commandRecord) map[string]any {
				res := cloudErrorResult(r, "person_in_control", "queued")
				res["outcome"] = "The cloud did not accept the page. Nothing ran. Wait for the person to retry or choose this device."
				if h := p.activeTaskHandOver(r.User, r.Bot, r.Task); h != nil {
					res["handover_id"], res["handover_kind"] = h.ID, h.Kind
				}
				return res
			})
		case rt.Failed == "login_required" && rt.ReturnSnapshot != "" && (rec.State == stateHeld || (rec.State == stateSent && rec.Target != "")):
			// No action queued for the cloud may be sent to a different
			// phone after the worker reaches a login screen.
			state, target := rec.State, rec.Target
			return nil, p.cloudAnswer(rec.ID, func(r *commandRecord) bool {
				return r.State == state && r.Target == target && r.RouteEpoch == rec.RouteEpoch
			}, func(r *commandRecord) map[string]any {
				return map[string]any{"ok": false, "error": "needs_person", "cloud_fallback": "login_required",
					"phase": "queued", "runs_on": routePhone, "device_required": true,
					"outcome": "The cloud did not verify the session. Nothing ran. Read the original tab on the same device before continuing."}
			})
		case rec.ConsentDevice != "" && (rec.State == stateHeld || (rec.State == stateSent && rec.Target != "")):
			// The phone has already handled this id. Never republish it or navigate a one-time URL twice.
			return nil, p.failConsentStart(rec)
		case (rec.State == stateHeld || (rec.State == stateSent && rec.Target != "")) && (!failed || f.code == "cloud_restarted") && p.restartsInCloud(rec, rt, f):
			// A cloud-first route came back to the phone without the task's page (idle_end, a restart, a give-back
			// of the state only): the task starts in the cloud again instead of reaching a phone with no page.
			id := rec.ID
			return func() {
				if p.restartInCloud(rec.User, rec.Bot, rec.Task) {
					return
				}
				if _, changed, _ := p.updateCommand(id, func(r *commandRecord) bool {
					if r.Fallback {
						return false
					}
					r.Fallback = true
					return true
				}); changed {
					p.cloudReconcile(id, failedAt{})
				}
			}, true
		case rec.CloudOnly && (rec.State == stateHeld || rec.State == stateSent):
			why := "device_required"
			if failed {
				why = f.code
			} else if f.epoch == rt.Epoch && f.fallback != "" {
				why = f.fallback
			}
			return nil, p.refuseDeviceFallback(rec, why)
		case rec.State == stateHeld || (rec.State == stateSent && rec.Target != ""):
			if failed {
				state, target := rec.State, rec.Target
				return nil, p.cloudAnswer(rec.ID, func(r *commandRecord) bool { return r.State == state && r.Target == target },
					func(r *commandRecord) map[string]any { return cloudErrorResult(r, f.code, "queued") })
			}
			note := p.pendingNote(rec, routePhone)
			oldTarget := rec.Target
			fallback := ""
			if f.fallback != "" && f.epoch == rt.Epoch {
				fallback = f.fallback
			}
			after, changed, _ := p.updateCommand(rec.ID, func(r *commandRecord) bool {
				if !(r.State == stateHeld || (r.State == stateSent && r.Target != "")) {
					return false
				}
				r.State, r.Target, r.RouteEpoch = stateSent, "", 0
				p.restartWindows(r, now)
				if note != "" {
					r.MoveNote = note
				}
				if fallback != "" {
					r.Event = withEventField(r.Event, "cloud_fallback", fallback)
					r.Fallback = true
				}
				return true
			})
			if !changed || after == nil {
				return nil, false
			}
			return func() {
				p.publishCommand(after)
				if oldTarget != "" {
					p.serviceCancel(after.User, after.ID, oldTarget)
				}
			}, true
		case rec.State == stateClaimed && isCloudDevice(rec.Device):
			code := "interrupted"
			if failed {
				code = f.code
			}
			return interrupted(code)
		}
	case routeCommitted, routeMoving:
		switch {
		case rec.State == stateSent:
			oldTarget := rec.Target
			_, changed, _ := p.updateCommand(rec.ID, func(r *commandRecord) bool {
				if r.State != stateSent {
					return false
				}
				p.holdFields(r, now)
				return true
			})
			if !changed {
				return nil, false
			}
			return func() {
				if rt.State == routeCommitted {
					p.cloudSend(rt.Tier, "/v1/need", p.committedBody(rt, true))
				}
				if oldTarget != "" {
					p.serviceCancel(rec.User, rec.ID, oldTarget)
				}
			}, true
		case rec.State == stateHeld && rt.State == routeCommitted:
			// The need carries the whole committed body: a service that restarted since the commit takes it from here.
			return func() { p.cloudSend(rt.Tier, "/v1/need", p.committedBody(rt, true)) }, true
		case rec.State == stateClaimed && isCloudDevice(rec.Device):
			return interrupted("interrupted")
		}
	case routeCloud:
		device := cloudDevicePrefix + p.config().cloudCommandTier(rt.Tier)
		if (rec.State == stateHeld || rec.State == stateSent) && rt.taskIndex(rec.Bot, rec.Task) < 0 {
			// Never forwarded for a task that is not on the route: an admitted task (the gate above) joins it first.
			p.joinRoute(rec)
			if again, _, _ := p.readRoute(rec.User, rec.Site); again == nil || again.taskIndex(rec.Bot, rec.Task) < 0 {
				return nil, false
			}
		}
		switch {
		case rec.State == stateHeld || (rec.State == stateSent && (rec.Target != device || rec.RouteEpoch != rt.Epoch)):
			note := p.pendingNote(rec, routeCloud)
			after, changed, _ := p.updateCommand(rec.ID, func(r *commandRecord) bool {
				if !(r.State == stateHeld || (r.State == stateSent && (r.Target != device || r.RouteEpoch != rt.Epoch))) {
					return false
				}
				r.State, r.Target, r.RouteEpoch = stateSent, device, rt.Epoch
				p.restartWindows(r, now)
				r.Forwards++
				if note != "" {
					r.MoveNote = note
				}
				return true
			})
			if !changed || after == nil {
				return nil, false
			}
			return func() { p.forwardCommand(after) }, true
		case rec.State == stateClaimed && isCloudDevice(rec.Device) && (rec.Device != device || rec.RouteEpoch != rt.Epoch):
			return interrupted("interrupted")
		}
	}
	return nil, false
}

// withEventField: a stored event with one more field.
func withEventField(raw json.RawMessage, key string, value any) json.RawMessage {
	event := map[string]any{}
	_ = json.Unmarshal(raw, &event)
	event[key] = value
	out, err := json.Marshal(event)
	if err != nil {
		return raw
	}
	return out
}

// restartsInCloud: a held command of a cloud-first route that is the phone's again while its task's page is on no
// phone starts the task in the cloud again (not a fallback, not a site about to be a phone's for a hand-over).
func (p *Plugin) restartsInCloud(rec *commandRecord, rt *cloudRoute, f failedAt) bool {
	if !rt.CloudFirst || rec.Fallback || f.fallback != "" || rt.handOverPending() {
		return false
	}
	if !p.cloudPersonFor(rec.User).cloudFirst() || !p.cloudFirstDevice(rec.User) || p.pageOnPhone(rec.User, rec.Bot, rec.Task) {
		return false
	}
	return p.readCloudTask(rec.User, rec.Bot, rec.Task) != nil
}

// eventFor: the command's WebSocket event with its current windows.
func eventFor(rec *commandRecord) map[string]any {
	event := map[string]any{}
	_ = json.Unmarshal(rec.Event, &event)
	event["deadline"], event["ack_by"] = rec.Deadline, rec.AckBy
	return event
}

func (p *Plugin) publishCommand(rec *commandRecord) {
	// Redelivery must preserve the same argument-free transfer request
	// and owner. No website action may use this exception.
	if rec.CloudOnly && !rec.isReturnControl() {
		p.refuseDeviceFallback(rec, "device_required")
		return
	}
	p.API.PublishWebSocketEvent("command", eventFor(rec), &model.WebsocketBroadcast{UserId: rec.User})
	p.wake(rec.ID)
}

// forwardCommand sends a command to the service of its target tier; a failed forward puts it back to held (never
// no_ack) and tries again later.
func (p *Plugin) forwardCommand(rec *commandRecord) {
	tier := strings.TrimPrefix(rec.Target, cloudDevicePrefix)
	body := map[string]any{"user_id": rec.User, "site": rec.Site, "epoch": rec.RouteEpoch, "command": eventFor(rec)}
	p.wake(rec.ID)
	p.cloudGo(func() {
		if callOK(p.cloudCall(tier, http.MethodPost, "/v1/commands", body)) {
			return
		}
		after, changed, _ := p.updateCommand(rec.ID, func(r *commandRecord) bool {
			if r.State != stateSent || r.Target != rec.Target || r.RouteEpoch != rec.RouteEpoch {
				return false
			}
			p.holdFields(r, p.clock())
			return true
		})
		if !changed || after == nil || after.Forwards >= cloudMaxForwards {
			return
		}
		time.Sleep(min(30*time.Second, p.cloudRetryBase()<<max(0, after.Forwards-1)))
		p.cloudReconcile(rec.ID, failedAt{})
	})
}

func (p *Plugin) serviceCancel(user, id, target string) {
	p.cloudSend(strings.TrimPrefix(target, cloudDevicePrefix), "/v1/commands/"+id+"/cancel", map[string]any{"user_id": user})
}

// releaseCommand: a command the phone claimed but had only queued at its commit goes back to sent, and then where
// its route says (held while committed).
func (p *Plugin) releaseCommand(user, device, id string) {
	rec, _, _ := p.readCommand(id)
	if rec == nil || rec.User != user || rec.State != stateClaimed || rec.Device != device {
		return
	}
	if !rec.Cloud || rec.Site == "" || len(rec.Event) == 0 || rec.CancelRequested {
		code := "app_backgrounded"
		if rec.CancelRequested {
			code = "cancelled"
		}
		p.cloudAnswer(id, func(r *commandRecord) bool { return r.State == stateClaimed && r.Device == device },
			func(r *commandRecord) map[string]any { return cloudErrorResult(r, code, "queued") })
		return
	}
	if rec.LocalDevice != "" {
		p.cloudAnswer(id, func(r *commandRecord) bool {
			return r.State == stateClaimed && r.Device == device && r.LocalDevice == device && r.Claimed == rec.Claimed
		}, func(r *commandRecord) map[string]any {
			return map[string]any{"ok": false, "error": "taken_over", "phase": "queued", "outcome": "The task left the device. Nothing ran. Read the current page before acting."}
		})
		return
	}
	now := p.clock()
	if _, changed, _ := p.updateCommand(id, func(r *commandRecord) bool {
		if r.State != stateClaimed || r.Device != device {
			return false
		}
		r.State, r.Device, r.ClientContract, r.ClientFeatures, r.Target, r.RouteEpoch = stateSent, "", 0, nil, "", 0
		p.restartWindows(r, now)
		return true
	}); !changed {
		return
	}
	p.cloudReconcile(id, failedAt{})
	if cur, _, _ := p.readCommand(id); cur != nil && cur.State == stateSent && cur.Target == "" {
		p.publishCommand(cur) // its site stayed on the phone (refused): the devices get it again
	}
}

// MARK: answers the plugin gives

var cloudOutcomes = map[string]string{
	"cloud_only_unavailable": "This command required Relay cloud. No device fallback was dispatched. Do not retry on a phone or another service.",
	"app_backgrounded":       "Relay went to the background while this command ran on the phone; whether it took effect is not known: read the page again before acting",
	"interrupted":            "the page moved while this command ran; whether it took effect is not known: read the page again before acting",
	"cloud_restarted":        "the cloud browser restarted and the page went back to the person's phone; whether this command took effect is not known",
	"cloud_full":             "the cloud browser is full: the page stays on the person's phone until they open Relay",
	"refused":                "the site would not continue in the cloud: the page stays on the person's phone until they open Relay",
	"login_required":         "the cloud showed a sign-in screen for this page: the page stays on the person's phone until they open Relay",
	"stopped":                "the person stopped this task",
	"no_browser":             "the page of this task was closed",
	"cancelled":              "the bot cancelled it",
	"needs_person":           "The person hasn't allowed this bot to use their browser while their phone is away; nothing was run. Ask them in the chat to open Relay and then send the command again: it runs on their phone, which asks them there if it needs to (opening Relay alone shows no request: do not tell them to look for one).",
	"unavailable":            "the cloud browser could not take the page over just now (it may next time): the page stays on the person's phone until they open Relay",
}

// withContinues: an app_backgrounded or interrupted answer says cloud_continues when the person's cloud browser is on
// and the command's site is committed or held by the cloud: the page goes on there, so the bot reads it again and
// continues instead of ending its turn.
func (p *Plugin) withContinues(rec *commandRecord, res map[string]any) map[string]any {
	if rec.Site == "" || !p.cloudPersonFor(rec.User).active() {
		return res
	}
	if rt, _, _ := p.readRoute(rec.User, rec.Site); rt != nil && rt.held() {
		res["cloud_continues"] = true
	}
	return res
}

func cloudErrorResult(rec *commandRecord, code, phase string) map[string]any {
	outcome := cloudOutcomes[code]
	if outcome == "" {
		outcome = "the cloud browser could not run this command (" + code + "): the page stays on the person's phone"
	}
	res := map[string]any{"ok": false, "error": code, "outcome": outcome}
	if phase != "" {
		res["phase"] = phase
	}
	if rec.Task != "" {
		res["task"] = rec.Task
	}
	if code == "no_browser" {
		res["task_closed"] = "closed"
	}
	return res
}

// cloudAnswer answers a command in the plugin's name when cond holds: a command no one claimed is claimed by the
// plugin first (so no device or tier can take it), then the result is written once and the record settled. True when
// this call's answer is the command's.
func (p *Plugin) cloudAnswer(id string, cond func(r *commandRecord) bool, build func(r *commandRecord) map[string]any) bool {
	rec, _, err := p.readCommand(id)
	if err != nil || rec == nil || !cond(rec) {
		return false
	}
	if rec.State != stateClaimed {
		after, changed, _ := p.updateCommand(id, func(r *commandRecord) bool {
			if !cond(r) || r.State == stateClaimed {
				return false
			}
			r.State, r.Device, r.ClientContract, r.ClientFeatures = stateClaimed, plugDevice, contractVersion, []string{featureTasks}
			return true
		})
		if !changed || after == nil {
			return false
		}
		rec = after
	}
	body, _ := json.Marshal(build(rec))
	wrote, err := p.kvSet(resultKey(id), nil, body, resultTTL+time.Until(time.UnixMilli(rec.Deadline)))
	if err != nil || !wrote {
		return false
	}
	_, _ = p.settle(id)
	return true
}

// MARK: the other hooks

// cloudClaimRefusal (hook in claim): a command forwarded to a tier is claimed only by that tier, one published to the
// devices only by a device.
func cloudClaimRefusal(r *commandRecord, device string) string {
	if r.CloudOnly && !isCloudDevice(device) && !r.isReturnControl() {
		return "routed_elsewhere"
	}
	if r.LocalDevice != "" && r.LocalDevice != device {
		return "routed_elsewhere"
	}
	if isCloudDevice(device) != (r.Target != "") || (r.Target != "" && r.Target != device) {
		return "routed_elsewhere"
	}
	return ""
}

// cloudEnded (hook in ended): the command leaves its task's index; one forwarded to the cloud that ended there
// without the cloud's answer is cancelled at the service.
func (p *Plugin) cloudEnded(rec *commandRecord) {
	if !rec.Cloud {
		return
	}
	if rec.Site != "" {
		p.unindexCommand(rec)
	}
	if rec.Target != "" && !(isCloudDevice(rec.Device) && rec.Reason == reasonAnswered) {
		p.serviceCancel(rec.User, rec.ID, rec.Target)
	}
}

// cloudCancelRequested (hook in cancelCommand): the bot cancelled a command the cloud claimed.
func (p *Plugin) cloudCancelRequested(rec *commandRecord) {
	if rec.Cloud && isCloudDevice(rec.Device) {
		p.serviceCancel(rec.User, rec.ID, rec.Device)
	}
}

// cloudAfterResult (hook in afterResult): the move note is delivered, a cloud result updates its route's task, a
// closed task leaves its route, and a hand-over in the cloud is announced in the DM.
func (p *Plugin) cloudAfterResult(rec *commandRecord, body []byte) {
	if !rec.Cloud && rec.Action != "close" {
		return
	}
	res := map[string]any{}
	_ = json.Unmarshal(body, &res)
	ok, _ := res["ok"].(bool)
	fromCloud := isCloudDevice(rec.Device)
	if rec.Action == "close" && ok && routedDevice(rec.Device) {
		if tasks, ok := res["closed_tasks"].([]any); ok && len(tasks) <= 128 {
			for _, value := range tasks {
				if task, ok := value.(string); ok && validTaskID(task) {
					p.releaseLocalOwner(rec.User, rec.Bot, task, rec.Device, rec.Created)
					p.forgetLocalOpen(rec.User, rec.Bot, task)
				}
			}
		}
	}
	if rec.Action == "close" && ok && rec.Task != "" && routedDevice(rec.Device) {
		p.forgetLocalOpen(rec.User, rec.Bot, rec.Task)
	}
	if !rec.Cloud {
		return
	}
	if rec.LocalDevice != "" && rec.Device == rec.LocalDevice && ((rec.Action == "close" && ok) || res["task_closed"] != nil || res["error"] == "no_browser") {
		p.releaseLocalOwner(rec.User, rec.Bot, rec.Task, rec.LocalDevice, rec.Created)
	}
	if rec.MoveNote != "" {
		side := routePhone
		if fromCloud {
			side = routeCloud
		}
		p.updateCloudTask(rec.User, rec.Bot, rec.Task, func(t *cloudTask) bool {
			if t.MovedTo != side {
				return false
			}
			t.MovedTo = ""
			if side == routeCloud {
				t.PersonNote = ""
			}
			return true
		})
	}
	if rec.Device != plugDevice && rec.Task != "" && !cloudPhoneOnly[rec.Action] && !strings.HasPrefix(rec.Action, "relay_app_") {
		// Where the task's page is: a phone's result (not a close) puts it there; a close or a cloud result does not.
		switch {
		case rec.Action == "close" && ok:
			p.markTaskOnPhone(rec.User, rec.Bot, rec.Task, false)
		case !fromCloud && ok:
			p.markTaskOnPhone(rec.User, rec.Bot, rec.Task, true)
		case !fromCloud && (res["error"] == "no_browser" || res["task_closed"] != nil):
			p.markTaskOnPhone(rec.User, rec.Bot, rec.Task, false) // the phone has no page of it any more
		case fromCloud:
			p.markTaskOnPhone(rec.User, rec.Bot, rec.Task, false)
		}
	}
	url, _ := res["url"].(string)
	if fromCloud && rec.Site != "" {
		if url != "" {
			p.updateCloudTask(rec.User, rec.Bot, rec.Task, func(t *cloudTask) bool {
				if t.URL == url {
					return false
				}
				t.URL = trimRunes(url, 2048)
				return true
			})
		}
		var handover *routeHandover
		choice := liveChoice(rec, res)
		passkey := res["error"] == "needs_person" && res["handover_kind"] == "passkey"
		if id, _ := res["handover_id"].(string); validID(id) && ((rec.Action == "hand_over" && ok) || res["error"] == "person_in_control" || passkey) {
			hargs := commandArgs(json.RawMessage(stringArg(rec.Event, "args")))
			reason, _ := hargs["reason"].(string)
			if msg, _ := hargs["message"].(string); msg != "" {
				reason = msg
			}
			if msg, _ := res["handover_message"].(string); msg != "" {
				reason = msg
			}
			doneURL, _ := hargs["done_url"].(string)
			if !validDoneURL(doneURL) {
				doneURL = ""
			}
			handover = &routeHandover{ID: id, Message: trimRunes(reason, 500), DoneURL: trimRunes(doneURL, 2048)}
			if idx, ok := hargs["index"].(float64); ok {
				i := int(idx)
				handover.Index = &i
			}
		}
		now := p.clock().UnixMilli()
		_, cur, changed, err := p.updateRoute(rec.User, rec.Site, func(rt *cloudRoute) bool {
			i := rt.taskIndex(rec.Bot, rec.Task)
			if i < 0 || (choice != nil && (rt.State != routeCloud || rec.RouteEpoch != rt.Epoch)) {
				return false
			}
			if url != "" {
				rt.Tasks[i].URL = trimRunes(url, 2048)
			}
			rt.Tasks[i].LastCommandAt = now
			if choice != nil {
				rt.Tasks[i].Choice = choice
			} else if handover != nil {
				rt.Tasks[i].Handover = handover
			}
			return true
		})
		if err == nil && changed {
			p.publishRoute(cur)
		} else if choice != nil {
			if h := p.activeTaskHandOver(rec.User, rec.Bot, rec.Task); h != nil && h.ID == choice.ID {
				p.endSpecificHandOver(h, "app_lost", "")
			}
			return
		}
		if handover != nil {
			p.cloudDM(rec.Bot, rec.User, handOverDMText(p.personName(rec.Bot), rec.Site, handover.Message, rec.Lang))
		}
	}
	if rec.Action == "close" && ok {
		p.endTaskHandOver(rec.User, rec.Bot, rec.Task, "browser_closed", "")
		if !rec.closesAll() {
			if t := p.readCloudTask(rec.User, rec.Bot, rec.Task); t != nil && t.Site != "" {
				p.leaveRoute(rec.User, rec.Bot, rec.Task, t.Site, false)
				p.setTaskSite(rec.User, rec.Bot, rec.Task, "", nil)
			}
		}
		if p.botChannelCloudPages(rec.User, rec.Bot, rec.Channel) > 0 {
			p.bind(rec.Bot, rec.Channel, rec.User) // pages of this chat still run in the cloud
		}
	}
}

// handOverDMText: the DM a hand-over in the cloud posts (its push reaches a suspended phone), in the conversation's
// language: «Виталик просит вас на dns-shop.ru: войдите в аккаунт. Откройте Relay, чтобы продолжить.»
func handOverDMText(name, site, message, lang string) string {
	message = strings.TrimRight(strings.TrimSpace(message), ".")
	if lang == "ru" || (lang == "" && hasCyrillic(message)) {
		note := fmt.Sprintf("%s просит вас на %s", name, site)
		if message != "" {
			note += ": " + message
		}
		return note + ". Откройте Relay, чтобы продолжить."
	}
	note := fmt.Sprintf("%s needs you on %s", name, site)
	if message != "" {
		note += ": " + message
	}
	return note + ". Open Relay to take the page."
}

// stringArg reads one string field of a stored event.
func stringArg(event json.RawMessage, key string) string {
	m := map[string]any{}
	_ = json.Unmarshal(event, &m)
	s, _ := m[key].(string)
	return s
}

func (p *Plugin) botChannelCloudPages(user, bot, channel string) int {
	n := 0
	for _, t := range p.botCloudTasks(user, bot) {
		if t.Channel == channel {
			n++
		}
	}
	return n
}

// cloudRunsOn: where the command ran (or is to run): phone or cloud, and the tier.
func cloudRunsOn(rec *commandRecord) (string, string) {
	device := rec.Device
	if device == "" || device == plugDevice {
		device = rec.Target
	}
	if isCloudDevice(device) {
		return routeCloud, strings.TrimPrefix(device, cloudDevicePrefix)
	}
	return routePhone, ""
}

// cloudView (hook in view): runs_on and cloud_tier on every view and result of a command of a person with the cloud
// browser on; the move note on the first result after a move; status and close's channel_pages across both sides.
func (p *Plugin) cloudView(body map[string]any, rec *commandRecord, result json.RawMessage) json.RawMessage {
	if !rec.Cloud {
		return result
	}
	if rec.CloudOnly {
		body["cloud_only"] = true
		// Do not invent a phone execution for a held or rejected command.
		if (rec.Device == "" && rec.Target == "") ||
			(rec.Device == plugDevice && rec.Target == "" && stringArg(result, "runs_on") == "") {
			return result
		}
	}
	runsOn, tier := cloudRunsOn(rec)
	if rec.Action == "take_back" && rec.State == stateDone && len(result) > 0 {
		// the phone answers once the page went back to the cloud
		var r struct {
			MovedTo string `json:"moved_to"`
		}
		if json.Unmarshal(result, &r) == nil && r.MovedTo == routeCloud {
			runsOn = routeCloud
		}
	}
	if rec.Device == plugDevice && rec.State == stateDone && len(result) > 0 {
		// The plugin may answer on behalf of a live page (take_back or a pending choice).
		var r struct {
			RunsOn string `json:"runs_on"`
		}
		if json.Unmarshal(result, &r) == nil && (r.RunsOn == routePhone || r.RunsOn == routeCloud) {
			runsOn = r.RunsOn
		}
	}
	body["runs_on"] = runsOn
	if tier != "" {
		body["cloud_tier"] = tier
	}
	if rec.State == stateHeld {
		body["held"] = true
	}
	if rec.State != stateDone || len(result) == 0 {
		return result
	}
	obj := map[string]json.RawMessage{}
	if json.Unmarshal(result, &obj) != nil {
		return result
	}
	put := func(key string, value any) {
		b, _ := json.Marshal(value)
		obj[key] = b
	}
	put("runs_on", runsOn)
	if tier != "" {
		put("cloud_tier", tier)
	}
	if runsOn == routePhone {
		// cloud-first: why this task runs on the phone (review 2, #21)
		if why := stringArg(rec.Event, "cloud_fallback"); why != "" {
			put("cloud_fallback", why)
			if why == "refused" {
				var event struct {
					Cached bool `json:"cloud_refusal_cached"`
				}
				if json.Unmarshal(rec.Event, &event) == nil && event.Cached {
					put("cloud_refusal_cached", true)
				}
			}
		}
	}
	if rec.MoveNote != "" {
		note := rec.MoveNote
		var existing string
		if json.Unmarshal(obj["note"], &existing) == nil && existing != "" {
			note += " " + existing
		}
		put("note", note)
	}
	if runsOn == routePhone && rec.Device != plugDevice {
		switch rec.Action {
		case "status":
			if extra := p.botCloudTasks(rec.User, rec.Bot); len(extra) > 0 {
				var tasks []map[string]any
				_ = json.Unmarshal(obj["tasks"], &tasks)
				have := map[string]bool{}
				for _, t := range tasks {
					if id, ok := t["task"].(string); ok {
						have[id] = true
					}
				}
				for _, t := range cloudTaskEntries(extra) {
					if !have[t["task"].(string)] {
						tasks = append(tasks, t)
					}
				}
				put("tasks", tasks)
			}
		case "close":
			var pages int
			if json.Unmarshal(obj["channel_pages"], &pages) == nil {
				put("channel_pages", pages+p.botChannelCloudPages(rec.User, rec.Bot, rec.Channel))
			}
		}
	}
	out, err := json.Marshal(obj)
	if err != nil {
		return result
	}
	return out
}
