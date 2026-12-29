package main

// Routes (docs/relay-cloud-handoff.md, "Commands and the route"): route:<person>:<site> is the one source of truth for
// who holds a site, changed only by compare-and-set; its epoch moves on every change of state or holder (a change of
// its task list alone keeps the epoch, so the service's next compare-and-set still matches).
//
//	phone ──commit──▶ committed ──svc moving──▶ moving ──svc cloud──▶ cloud
//	  ▲                  │ unfence                 │ svc phone           │ svc phone (give-back, restart)
//	  └──────────────────┴─────────────────────────┴─────────────────────┘
//
// Every change is published to the person's devices (cloud_route) and re-targets the site's open commands
// (cloud_commands.go).

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	routePhone     = "phone"
	routeCommitted = "committed"
	routeMoving    = "moving"
	routeCloud     = "cloud"

	maxCommitSites = 32
)

type routeHandover struct {
	ID      string `json:"id"`
	Message string `json:"message,omitempty"`
	Index   *int   `json:"index,omitempty"`
	// DoneURL: the hand-over's done_url (cloud-first): the phone ends it when the page gets there.
	DoneURL string `json:"done_url,omitempty"`
}

// routeEval: what the task's bot may run without asking, as the phone decided it at the commit (the service's eval
// rule: trusted, or an origin in origins; anything else is needs_person).
type routeEval struct {
	Trusted bool     `json:"trusted"`
	Origins []string `json:"origins"`
}

type routeTask struct {
	Bot      string         `json:"bot"`
	BotName  string         `json:"bot_name,omitempty"`
	Task     string         `json:"task"`
	Title    string         `json:"title,omitempty"`
	Channel  string         `json:"channel,omitempty"`
	Root     string         `json:"root,omitempty"`
	URL      string         `json:"url,omitempty"`
	Handover *routeHandover `json:"handover"`
	// A choice keeps the existing page in the cloud. Older clients must not bring it back as a hand-over.
	Choice        *routeHandover `json:"choice,omitempty"`
	LastCommandAt int64          `json:"last_command_at,omitempty"`
	Eval          *routeEval     `json:"eval,omitempty"`
	Lang          string         `json:"lang,omitempty"`
}

type cloudRoute struct {
	LoginChange    *loginChange `json:"login_change,omitempty"`
	ReturnWait     string       `json:"return_wait,omitempty"`
	ReturnSnapshot string       `json:"return_snapshot,omitempty"`
	User           string       `json:"user_id"`
	Site           string       `json:"site"`
	State          string       `json:"state"`
	Device         string       `json:"device,omitempty"`
	// PhoneDevice: the device that committed the site (the default target of its give-back).
	PhoneDevice string `json:"phone_device,omitempty"`
	Epoch       int64  `json:"epoch"`
	Since       int64  `json:"since"`
	HideAt      int64  `json:"hide_at,omitempty"`
	Tier        string `json:"tier,omitempty"`
	// Away: committed by the plugin because every device of the person was gone (no commit from a phone).
	Away bool `json:"away,omitempty"`
	// Reason, Failed: why the last change happened, and the service's failure code when it ended a move.
	Reason  string      `json:"reason,omitempty"`
	Failed  string      `json:"failed,omitempty"`
	Tasks   []routeTask `json:"tasks"`
	Refused string      `json:"refused,omitempty"`
	// PendingTakeback: the service gave the site back (from moving or cloud) and no device has adopted it yet: a
	// device that launches takes it back (mailbox, hand-over card) and then POSTs /v2/cloud/adopted. Cleared by
	// adoption and by any later change of state.
	PendingTakeback bool `json:"pending_takeback,omitempty"`
	// BringBackBy: the device whose Bring back the service is answering; its give-back is not a pending take-back
	// (that device takes the site back itself). Cleared by any change of state.
	BringBackBy string `json:"bring_back_by,omitempty"`
	// CloudFirst (docs/relay-cloud-first.md): the route was committed while the person's cloud browser runs
	// cloud-first: the phone never pulls it back on its own (no un-fence of a start or a return, no idle bring-back), a
	// failed move publishes its held commands to the phone instead of answering them, and a give-back for any reason
	// but a hand-over or the person's Bring back returns the state without reopening pages on the phone.
	CloudFirst bool `json:"cloud_first,omitempty"`
	// A client that keeps the person in control until a verified cloud owner.
	RequireCloud bool `json:"require_cloud,omitempty"`
	// RefusedAt: when the site last refused the cloud (a failed move with "refused"): new tasks on it start on the
	// phone for 24 hours.
	RefusedAt int64 `json:"refused_at,omitempty"`
	// FullAt: when the service last answered cloud_full for the site: starts wait a minute.
	FullAt int64 `json:"full_at,omitempty"`
	// Seed: a start commit while a device of the person is there: the device sends the site's cookies to the
	// service (POST /v1/seed/{site}) before the takeover.
	Seed bool `json:"seed,omitempty"`
	// Origin: what committed the site last: hide (a phone's commit at the hide), return (a phone's immediate commit
	// after the person's part), start (cloud-first), away (the person's devices were gone). A failed move leaves pages
	// on the phone only after hide and return.
	Origin string `json:"origin,omitempty"`
	// Fresh: "<bot>/<task>" of tasks a start commit opened for the first time (no move note on their first result).
	Fresh []string `json:"fresh,omitempty"`
	// Arriving, ArrivingAt: "<bot>/<task>" of pages a device is restoring for the person (a hand-over or Bring back
	// gave the site back, or a device adopted it) before any page report names them (review 2, #1).
	Arriving   []string `json:"arriving,omitempty"`
	ArrivingAt int64    `json:"arriving_at,omitempty"`
}

const (
	// refusedMemory: a site that refused the cloud starts its new tasks on the phone this long.
	refusedMemory = 24 * time.Hour
	// refusedRetry: a request that requires the cloud tries such a site again after this long.
	refusedRetry = time.Minute
	// fullBackoff: after cloud_full, new tasks of the site start on the phone this long.
	fullBackoff = time.Minute
	// Route reasons of the plugin's cloud-first commits.
	reasonStart  = "start"
	reasonReturn = "return"
)

// refusedRecently: the site refused the cloud in the last 24 hours.
func (r *cloudRoute) refusedRecently(now int64) bool {
	return r.RefusedAt > 0 && now-r.RefusedAt < refusedMemory.Milliseconds()
}

// fullRecently: the service was full for this site in the last minute.
func (r *cloudRoute) fullRecently(now int64) bool {
	return r.FullAt > 0 && now-r.FullAt < fullBackoff.Milliseconds()
}

// handOverPending: a give-back for a hand-over no device took yet: the site is about to be a phone's.
func (r *cloudRoute) handOverPending() bool {
	return r.State == routePhone && r.PendingTakeback && anyHandOver(r.Tasks)
}

func routeKey(user, site string) string { return hashedKey("route:"+user+":", site) }
func routeIndexKey(user string) string  { return "cloudroutes:" + user }

func (r *cloudRoute) clone() *cloudRoute {
	c := *r
	c.Tasks = append([]routeTask{}, r.Tasks...)
	return &c
}

func (r *cloudRoute) taskIndex(bot, task string) int {
	for i, t := range r.Tasks {
		if t.Bot == bot && t.Task == task {
			return i
		}
	}
	return -1
}

func (r *cloudRoute) held() bool { return r.State != routePhone }

// readRoute: the route, or a phone route at epoch 0 when there is none.
func (p *Plugin) readRoute(user, site string) (*cloudRoute, []byte, error) {
	for range 6 {
		r, raw, err := p.rawRoute(user, site)
		if err != nil || r == nil || r.LoginChange == nil {
			return r, raw, err
		}
		if err = p.finishLoginChange(r, raw); err != nil {
			return nil, nil, err
		}
	}
	return nil, nil, errContention
}

func (p *Plugin) rawRoute(user, site string) (*cloudRoute, []byte, error) {
	raw, err := p.kvGet(routeKey(user, site))
	r := &cloudRoute{User: user, Site: site, State: routePhone, Tasks: []routeTask{}}
	if err != nil || raw == nil {
		return r, nil, err
	}
	if err := json.Unmarshal(raw, r); err != nil {
		return nil, nil, err
	}
	if r.Tasks == nil {
		r.Tasks = []routeTask{}
	}
	return r, raw, nil
}

// updateRoute applies change by compare-and-set (again on a race). It returns the route before and after, and
// whether this call changed it.
func (p *Plugin) updateRoute(user, site string, change func(r *cloudRoute) bool) (*cloudRoute, *cloudRoute, bool, error) {
	for range 30 {
		cur, raw, err := p.readRoute(user, site)
		if err != nil || cur == nil {
			if err == nil {
				err = fmt.Errorf("unreadable route")
			}
			return nil, nil, false, err
		}
		next := cur.clone()
		if !change(next) {
			return cur, cur, false, nil
		}
		next.Refused = ""
		next.LoginChange = pendingLoginChange(cur, next)
		value, _ := json.Marshal(next)
		ok, err := p.kvSet(routeKey(user, site), raw, value, cloudRouteTTL)
		if err != nil {
			return nil, nil, false, err
		}
		if ok {
			if raw == nil {
				_ = p.updateIDList(routeIndexKey(user), cloudRouteTTL, func(ids []string) []string {
					for _, s := range ids {
						if s == site {
							return ids
						}
					}
					return append(ids, site)
				})
				_ = p.updateIDList(cloudPersonsKey, cloudRouteTTL, func(ids []string) []string {
					for _, u := range ids {
						if u == user {
							return ids
						}
					}
					return append(ids, user)
				})
			}
			if next.LoginChange != nil {
				if err = p.finishLoginChange(next, value); err != nil {
					return nil, nil, false, err
				}
			}
			return cur, next, true, nil
		}
	}
	return nil, nil, false, errContention
}

// setState moves a route to a state with a new epoch (a pending take-back is over: the caller sets it again for a
// give-back).
func (r *cloudRoute) setState(state, device string, now int64) {
	for i := range r.Tasks {
		r.Tasks[i].Choice = nil
	}
	if state == routeCommitted {
		r.ReturnWait = ""
		r.ReturnSnapshot = ""
	}
	if state == routeCommitted || state == routeCloud {
		r.RequireCloud = false
	}
	r.State, r.Device, r.Epoch, r.Since = state, device, r.Epoch+1, now
	r.PendingTakeback, r.BringBackBy, r.Seed = false, "", false
	r.Arriving, r.ArrivingAt = nil, 0
}

// noteArriving: the route's tasks are being restored on a phone now (kept past the emptying of Tasks).
func (r *cloudRoute) noteArriving(now int64) {
	if len(r.Tasks) == 0 {
		return
	}
	r.Arriving, r.ArrivingAt = nil, now
	for _, t := range r.Tasks {
		r.Arriving = append(r.Arriving, t.Bot+"/"+t.Task)
	}
}

// stateOnlyReason: a cloud-first give-back for this reason returns the site's state without reopening its pages on
// the phone (the next command starts the task in the cloud again): anything but a hand-over or the person's Bring back.
func stateOnlyReason(reason string) bool { return reason != "handover" && reason != "person" }

// publishRoute: the route as JSON-shaped maps. The payload crosses the plugin RPC by gob, which cannot encode a struct
// it has not registered: a *cloudRoute there broke the plugin's RPC connection (every later API call failed, and the
// configuration read as empty: "cloud_off"), found on mmdev 2026-12-06.
func (p *Plugin) publishRoute(r *cloudRoute) {
	p.API.PublishWebSocketEvent("cloud_route", map[string]any{"route": jsonShape(r)}, &model.WebsocketBroadcast{UserId: r.User})
}

// jsonShape: v as encoding/json reads it back (maps, slices, strings, float64, bools, nil): values gob carries.
func jsonShape(v any) any {
	raw, err := json.Marshal(v)
	if err != nil {
		return nil
	}
	var out any
	if json.Unmarshal(raw, &out) != nil {
		return nil
	}
	return out
}

// personRoutes: the person's routes, all states.
func (p *Plugin) personRoutes(user string) []*cloudRoute {
	var out []*cloudRoute
	for _, site := range p.readIDList(routeIndexKey(user)) {
		if r, raw, err := p.readRoute(user, site); err == nil && r != nil && raw != nil {
			out = append(out, r)
		}
	}
	return out
}

// afterRouteChange: the event, the move notes, and the re-targeting of the site's open commands. failed: the
// service's failure code of a move it ended (answered to the held commands instead of publishing them).
func (p *Plugin) afterRouteChange(old, cur *cloudRoute, failed string) {
	p.publishRoute(cur)
	if old.State == cur.State && old.Epoch == cur.Epoch {
		return
	}
	// A refused return is not a completed hand-over. Let the original
	// watcher tell the person in chat while the device retains control.
	if cur.State == routePhone && cur.Failed != "" && cur.ReturnWait != "" && cur.RequireCloud {
		p.wake(handOverKey(cur.ReturnWait))
	}
	for _, task := range old.Tasks {
		if task.Choice != nil {
			if h := p.activeTaskHandOver(old.User, task.Bot, task.Task); h != nil && h.ID == task.Choice.ID {
				p.endSpecificHandOver(h, "app_lost", "")
			}
		}
	}
	moved := ""
	switch {
	case cur.State == routeCloud && old.State != routeCloud:
		if old.RequireCloud && old.Origin == reasonReturn && old.PhoneDevice != "" {
			if h, _, _ := p.readHandOver(old.ReturnWait); h != nil && h.User == cur.User &&
				h.ReturnDevice == old.PhoneDevice && cur.taskIndex(h.Bot, h.Task) >= 0 {
				p.releaseLocalOwner(cur.User, h.Bot, h.Task, old.PhoneDevice, cur.Since)
			}
		}
		moved = routeCloud
	case cur.State == routePhone && old.State == routeCloud:
		moved = routePhone
	}
	if cur.State == routePhone {
		// The route's tasks are on the phone now (given back, un-fenced, or a takeover that failed). Cloud-first: not
		// after a give-back of the state alone, nor after a failed start (no phone page: the phone's first result
		// marks it).
		onPhone := true
		if old.CloudFirst && old.State != routePhone {
			failedMove := cur.Failed != "" && (old.State == routeCommitted || old.State == routeMoving)
			switch {
			case failedMove:
				onPhone = old.Origin == "hide" || old.Origin == reasonReturn
			case old.State == routeCommitted:
				onPhone = old.Origin != reasonStart && old.Origin != "away" // un-fenced
			default:
				onPhone = !stateOnlyReason(cur.Reason)
			}
		}
		for _, t := range old.Tasks {
			p.markTaskOnPhone(cur.User, t.Bot, t.Task, onPhone)
		}
	}
	seen := map[string]bool{}
	f := failedAt{epoch: cur.Epoch, code: failed}
	if failed != "" && old.CloudFirst && !old.RequireCloud && (old.State == routeCommitted || old.State == routeMoving) {
		// Cloud-first, a move that failed: the person is there; their phone runs what the cloud could not (the event
		// says why). A give-back from the cloud with a failure (a restart) keeps the code for the command it cut, and
		// its held ones start the task in the cloud again (reconcileStep).
		f = failedAt{epoch: cur.Epoch, fallback: failed}
	}
	for _, t := range append(append([]routeTask{}, old.Tasks...), cur.Tasks...) {
		key := t.Bot + ":" + t.Task
		if seen[key] {
			continue
		}
		seen[key] = true
		if moved != "" && !(moved == routeCloud && contains(cur.Fresh, key2(t.Bot, t.Task))) {
			p.markTaskMoved(cur.User, t.Bot, t.Task, moved)
		}
		p.reconcileTask(cur.User, t.Bot, t.Task, f)
	}
	// Every other open command of the site (a task not on the route, e.g. published to the phone before the commit):
	// held or re-targeted too, so no phone claims a site the cloud holds. An allowed bot's task joins the route.
	for _, id := range p.readIDList(siteOpenKey(cur.User, cur.Site)) {
		rec, _, _ := p.readCommand(id)
		if rec == nil || seen[rec.Bot+":"+rec.Task] {
			continue
		}
		if !rec.terminal() && cur.held() && p.taskAdmitted(rec.User, rec.Bot, rec.Task) && !p.taskOnPhone(rec.User, rec.Bot, rec.Task) {
			p.joinRoute(rec)
		}
		p.cloudReconcile(id, f)
	}
	if cur.State == routePhone && cur.CloudFirst && (cur.Reason == "idle_end" || cur.Reason == "task_end") {
		p.liveCloudReleased(cur.User)
	}
	if moved == routeCloud && !(cur.CloudFirst && (cur.Origin == reasonStart || cur.Origin == reasonReturn)) {
		// cloud-first starts and returns are where pages run by default (the person just tapped Готово, or sees the
		// cloud glyph): no DM each time; the note stays for a page that moved while the person was away
		p.takeoverNotes(cur)
	}
}

func key2(bot, task string) string { return bot + "/" + task }

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

// clearRouteHandOver: the person ended hand-over id (on any device): the route tasks that carry it drop it, so a later
// take-back does not show its card again. A device that takes a site back with a task's `handover` set shows the card
// and ends the hand-over itself (POST /v2/handovers/{id}/end), as for a hand-over made on the phone.
func (p *Plugin) clearRouteHandOver(user, id string) {
	if !p.cloudPersonFor(user).available {
		return
	}
	for _, r := range p.personRoutes(user) {
		carries := false
		for _, t := range r.Tasks {
			if (t.Handover != nil && t.Handover.ID == id) || (t.Choice != nil && t.Choice.ID == id) {
				carries = true
			}
		}
		if !carries {
			continue
		}
		_, cur, changed, err := p.updateRoute(user, r.Site, func(rt *cloudRoute) bool {
			found := false
			for i := range rt.Tasks {
				if rt.Tasks[i].Choice != nil && rt.Tasks[i].Choice.ID == id {
					rt.Tasks[i].Choice, found = nil, true
				}
				if rt.Tasks[i].Handover != nil && rt.Tasks[i].Handover.ID == id {
					rt.Tasks[i].Handover, found = nil, true
				}
			}
			return found
		})
		if err == nil && changed {
			p.publishRoute(cur)
		}
	}
}

// takeoverNoteEvery: a bot's takeover note for one site at most this often. The phone goes to the background many
// times during one task, and each time the page moved to the cloud (vitalik review 2026-12-21: twelve notes in two
// orders, each a new top-level message).
const takeoverNoteEvery = 30 * time.Minute

// takeoverNotes: "<bot> continues in the cloud on <site>" for each bot with a task on the route, once per takeover
// (only the request that moved the route to cloud gets here) and at most once per takeoverNoteEvery for the bot and
// the site, in the conversation's language. It goes into the task's thread when the plugin knows it (a reply there
// notifies the person in a DM channel), else into the bot's DM with the person; a note that could not be posted
// frees the half hour for the next takeover.
func (p *Plugin) takeoverNotes(r *cloudRoute) {
	done := map[string]bool{}
	for _, t := range r.Tasks {
		if done[t.Bot] {
			continue
		}
		done[t.Bot] = true
		if ok, err := p.kvSet(hashedKey("cloudnote:"+r.User+":"+t.Bot+":", r.Site), nil, []byte("1"), takeoverNoteEvery); err != nil || !ok {
			continue // told within the last half hour (or the store is down: a missed note beats a stream of them)
		}
		name := t.BotName
		if name == "" {
			name = p.personName(t.Bot)
		}
		text := takeoverNoteText(name, r.Site, t.Lang)
		posted := false
		if t.Channel != "" && t.Root != "" {
			if _, appErr := p.createNote(t.Bot, t.Channel, t.Root, text); appErr != nil {
				p.API.LogWarn("relay browser: cloud note not posted", "error", appErr.Error())
			} else {
				posted = true
			}
		} else {
			posted = p.cloudDM(t.Bot, r.User, text)
		}
		if !posted {
			_ = p.API.KVDelete(hashedKey("cloudnote:"+r.User+":"+t.Bot+":", r.Site)) // the next takeover tries again
		}
	}
}

func takeoverNoteText(name, site, lang string) string {
	if lang == "ru" {
		return fmt.Sprintf("%s продолжает в облаке на %s. Остановить: «Стоп» в Relay или /stop.", name, site)
	}
	return fmt.Sprintf("%s continues in the cloud on %s. To stop it, tap Stop in Relay or send /stop.", name, site)
}

// cloudDM posts a note as the bot in its direct channel with the person (Mattermost's push reaches a suspended phone).
func (p *Plugin) cloudDM(bot, user, message string) bool {
	ch, appErr := p.API.GetDirectChannel(bot, user)
	if appErr != nil || ch == nil {
		p.API.LogWarn("relay browser: no direct channel for a cloud note", "bot", bot)
		return false
	}
	if _, appErr := p.API.CreatePost(&model.Post{UserId: bot, ChannelId: ch.Id, Message: message}); appErr != nil {
		p.API.LogWarn("relay browser: cloud note not posted", "error", appErr.Error())
		return false
	}
	return true
}

// routeTaskFor builds a route's task entry from what the plugin keeps of the task.
func (p *Plugin) routeTaskFor(user, bot, task, title, url string) routeTask {
	rt := routeTask{Bot: bot, Task: task, Title: title, URL: url}
	if t := p.readCloudTask(user, bot, task); t != nil {
		rt.Channel, rt.Root, rt.BotName, rt.Lang = t.Channel, t.Root, t.BotName, t.Lang
		if rt.Title == "" {
			rt.Title = t.Title
		}
		if rt.URL == "" {
			rt.URL = t.URL
		}
	}
	if rt.BotName == "" {
		rt.BotName = p.personName(bot)
	}
	return rt
}

func (p *Plugin) committedBody(r *cloudRoute, need bool) map[string]any {
	// eval: "<bot>/<task>" → the phone's grant for the task (the service's eval rule; a task without one asks).
	eval := map[string]any{}
	for _, t := range r.Tasks {
		if t.Eval != nil {
			eval[t.Bot+"/"+t.Task] = t.Eval
		}
	}
	body := map[string]any{"user_id": r.User, "site": r.Site, "epoch": r.Epoch, "device": r.PhoneDevice, "hide_at": r.HideAt,
		"tier": r.Tier, "tasks": r.Tasks, "need": need, "away": r.Away, "eval": eval, "cloud_first": r.CloudFirst,
		"require_cloud": r.RequireCloud || r.ReturnSnapshot != "", "fresh": append([]string{}, r.Fresh...)}
	// /need can reach the worker before /committed. Both carry the same
	// start options, including the wait for a phone which reported in.
	if r.Seed && r.Origin == reasonStart {
		body["seed_wait_ms"] = seedWaitMS
	}
	if r.ReturnSnapshot != "" {
		body["return_snapshot"] = r.ReturnSnapshot
		// Only the specific task returned by this device may ask its
		// agent to inspect an ambiguous page. Never a concurrent tab,
		// a background commit, or a request for transaction approval.
		if r.Origin == reasonReturn && r.CloudFirst && r.RequireCloud && r.ReturnWait != "" {
			h, _, err := p.readHandOver(r.ReturnWait)
			if err == nil && h != nil && h.State == handOverActive && h.ID == r.ReturnWait &&
				h.User == r.User && h.ReturnDevice == r.PhoneDevice && h.ReturnSite == r.Site &&
				h.Kind == kindHandOver && h.ReturnReview && !h.Confirm && h.ChoiceSite == "" && r.taskIndex(h.Bot, h.Task) >= 0 {
				body["review_task"] = key2(h.Bot, h.Task)
			}
		}
	}
	return body
}

// MARK: device → plugin

// MARK: routes stuck in moving

// cloudPersonsKey: every person who has routes (the periodic sweep's list).
const cloudPersonsKey = "cloudpersons"

// A cloud-first start is requested immediately. It can stall before the service even reads
// the commit (including an outage after a cached healthy answer). A background hide without a
// waiting command is different: those commits deliberately wait up to a minute.
func (p *Plugin) sweepRoute(r *cloudRoute) *cloudRoute {
	now := p.clock().UnixMilli()
	if r == nil || now-r.Since < p.cloudMovingLimit().Milliseconds() {
		return r
	}
	failure := "cloud_restarted"
	if r.State == routeCommitted && r.CloudFirst && (r.Origin == reasonStart || r.Origin == reasonReturn) {
		failure = "cloud_unavailable"
	} else if r.State != routeMoving {
		return r
	}
	return p.releaseIncompleteRoute(r, failure)
}

// Only the exact attempt can be released. A service that claimed the site in the meantime owns
// a later epoch. It must keep its page, even if the response to the original POST was lost.
func (p *Plugin) releaseIncompleteRoute(r *cloudRoute, failure string) *cloudRoute {
	now := p.clock().UnixMilli()
	epoch := r.Epoch
	old, cur, changed, err := p.updateRoute(r.User, r.Site, func(rt *cloudRoute) bool {
		if rt.State != r.State || rt.Epoch != epoch || rt.Since != r.Since {
			return false
		}
		rt.setState(routePhone, rt.PhoneDevice, now)
		rt.Away, rt.HideAt, rt.Reason, rt.Failed = false, 0, failure, failure
		// A takeover that never finished: the phone's pages never left it, nothing to take back.
		rt.Tasks = []routeTask{}
		return true
	})
	if err != nil || cur == nil {
		return r
	}
	if changed {
		p.API.LogWarn("relay browser: a cloud takeover did not finish; the site went back to the phone", "site", r.Site)
		p.afterRouteChange(old, cur, failure)
	}
	return cur
}

// sweepPerson: every stuck route of the person.
func (p *Plugin) sweepPerson(user string) {
	for _, r := range p.personRoutes(user) {
		p.sweepRoute(r)
	}
}

func (p *Plugin) startCloudSweep() {
	if p.cloud.stop != nil {
		return
	}
	stop := make(chan struct{})
	p.cloud.stop = stop
	go func() {
		tick := time.NewTicker(5 * time.Second)
		defer tick.Stop()
		for {
			select {
			case <-stop:
				return
			case <-tick.C:
				if !p.config().cloudAvailable() {
					continue
				}
				for _, user := range p.readIDList(cloudPersonsKey) {
					p.sweepPerson(user)
				}
			}
		}
	}()
}

func (p *Plugin) stopCloudSweep() {
	if p.cloud.stop != nil {
		close(p.cloud.stop)
		p.cloud.stop = nil
	}
}

// GET /v2/cloud/routes?device_id=: the person's routes not on the phone.
func (p *Plugin) handleCloudRoutes(w http.ResponseWriter, actor string) {
	p.sweepPerson(actor)
	routes := []*cloudRoute{}
	for _, r := range p.personRoutes(actor) {
		if r.held() || r.PendingTakeback {
			routes = append(routes, r)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"routes": routes, "ask_next": p.askNextBots(actor)})
}

type commitInput struct {
	ReturnWait     string `json:"return_wait,omitempty"`
	ReturnSnapshot string `json:"return_snapshot,omitempty"`
	DeviceID       string `json:"device_id"`
	HideAt         int64  `json:"hide_at"`
	Sites          []struct {
		Site  string `json:"site"`
		Tasks []struct {
			Bot   string     `json:"bot"`
			Task  string     `json:"task"`
			Title string     `json:"title"`
			URL   string     `json:"url"`
			Eval  *routeEval `json:"eval"`
			// Note: what the person did before an immediate commit (cloud-first), put before the move note.
			Note string `json:"note"`
		} `json:"tasks"`
	} `json:"sites"`
	// Immediate (cloud-first, docs/relay-cloud-first.md): the phone returns the sites to the cloud while Relay is
	// open (the person's part is over): no 10 s wait, the service takes them over at once.
	Immediate    bool `json:"immediate"`
	RequireCloud bool `json:"require_cloud"`
	Interrupted  []struct {
		ID    string `json:"id"`
		Phase string `json:"phase"`
	} `json:"interrupted"`
	Released []string `json:"released"`
	// AllowedBots, ContinueTasks: the phone's consent (cloud_allowed.go): the bots that may start tasks, and the live
	// task keys "<bot>/<task>" that may carry on. Each replaces the stored list; an absent field keeps it.
	AllowedBots   *[]string `json:"allowed_bots"`
	ContinueTasks *[]string `json:"continue_tasks"`
	// Pages, VisibleSites, Features: the device's report of its pages (cloud_first.go).
	Pages        *[]reportedPage `json:"pages"`
	VisibleSites *[]string       `json:"visible_sites"`
	Features     []string        `json:"features"`
}

// POST /v2/cloud/commit: the phone hides. Each site phone → committed (this device); interrupted commands are
// answered app_backgrounded with their phase; released ones go back to sent and then held.
func (p *Plugin) handleCloudCommit(w http.ResponseWriter, r *http.Request, actor string) {
	var in commitInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256<<10)).Decode(&in); err != nil || !validID(in.DeviceID) {
		fail(w, http.StatusBadRequest, "bad_request", "device_id (8 to 64 letters, digits, - or _) and a JSON body are required")
		return
	}
	if in.ReturnSnapshot != "" && (!in.Immediate || !validID(in.ReturnSnapshot) || len(in.Sites) != 1 ||
		(!in.RequireCloud && in.ReturnWait != "")) {
		fail(w, http.StatusBadRequest, "bad_request", "a snapshot belongs to a single immediate return")
		return
	}
	cp := p.cloudPersonFor(actor)
	if !cp.active() {
		fail(w, http.StatusForbidden, "cloud_off", "the cloud browser is not on for this person")
		return
	}
	if _, err := p.setConsent(actor, in.DeviceID, in.AllowedBots, in.ContinueTasks); err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the allowed bots could not be stored")
		return
	}
	if in.AllowedBots != nil {
		// The phone allows these bots again (a consent answer, Always Allow): their ask-next marks (a Stop in the
		// cloud) are settled and they must not trigger the consent card again until stopped anew.
		p.clearAskNext(actor, cleanAllowedBots(*in.AllowedBots))
	}
	sealed := in.ReturnSnapshot != ""
	if !in.RequireCloud && !sealed {
		p.storePhoneReport(actor, in.DeviceID, in.Pages, in.VisibleSites, in.Features)
	}
	consent := p.consent(actor)
	grants := map[string]routeEval{}
	// A protected request's report intentionally omits its moving pages. Do
	// not publish that omission before the wait is protected and accepted.
	reachable := !in.RequireCloud && !sealed && p.cloudReachable(cp.tier)
	now := p.clock().UnixMilli()
	hideAt := in.HideAt
	if hideAt <= 0 || hideAt > now+time.Minute.Milliseconds() || hideAt < now-10*time.Minute.Milliseconds() {
		hideAt = now
	}
	origin := "hide"
	if in.Immediate {
		hideAt, origin = now-10_000, reasonReturn
	}
	notes := map[string]string{}
	// The sites first, then the interrupted commands (answered app_backgrounded, with cloud_continues when their site
	// is now committed) and the released ones (re-targeting after the commit settles them either way).
	routes := []*cloudRoute{}
	for i, s := range in.Sites {
		if i >= maxCommitSites {
			break
		}
		site := cleanSiteName(s.Site)
		if site == "" {
			continue
		}
		var tasks []routeTask
		for _, t := range s.Tasks {
			if !model.IsValidId(t.Bot) || !validTaskID(t.Task) || !consent.admits(t.Bot, t.Task) {
				continue // a task the person's consent does not cover never moves to the cloud
			}
			rt := p.routeTaskFor(actor, t.Bot, t.Task, cleanTaskTitle(t.Title), trimRunes(t.URL, 2048))
			if note := strings.TrimSpace(t.Note); note != "" {
				notes[key2(t.Bot, t.Task)] = trimRunes(note, 500)
			}
			if t.Eval != nil {
				// trusted (Always Allow) only on a site EvalAllowedSites allows: the allowlist stays the boundary
				ev := &routeEval{Trusted: t.Eval.Trusted && evalSiteAllowed(parseSites(p.config().EvalAllowedSites), site, rt.URL), Origins: []string{}}
				for _, o := range t.Eval.Origins {
					if o = strings.TrimSpace(o); o != "" && len(o) <= 300 && len(ev.Origins) < 64 {
						ev.Origins = append(ev.Origins, o)
					}
				}
				rt.Eval = ev
				grants[t.Bot] = *ev
			}
			tasks = append(tasks, rt)
		}
		canTransfer := func() bool {
			for _, task := range tasks {
				if (in.RequireCloud || sealed) && p.deviceClosing(actor, task.Bot, in.DeviceID, task.Task) {
					return false
				}
				// A background/automatic move can never stand in for the
				// person's answer to an active wait on this or another tab.
				if sealed {
					if open := p.activeTaskHandOver(actor, task.Bot, task.Task); open != nil &&
						(!in.RequireCloud || in.ReturnWait != open.ID) {
						return false
					}
				}
				if owner := p.readCloudTask(actor, task.Bot, task.Task); owner != nil && owner.LocalDevice != "" {
					if owner.LocalDevice != in.DeviceID {
						return false
					}
					if owner.LoginLocal && sealed {
						continue
					}
					if !in.RequireCloud || notes[key2(task.Bot, task.Task)] == "" {
						return false
					}
				}
			}
			return true
		}
		if !canTransfer() || cp.keptOnPhone(site) {
			cur, _, _ := p.readRoute(actor, site)
			if cur != nil {
				cur.Refused = "kept_on_phone"
				routes = append(routes, cur)
			}
			continue
		}
		if in.RequireCloud || sealed {
			// A site is transferred as a unit. Never accept a filtered subset of the
			// pages and let a successful sibling cause the source to be discarded.
			protected := -1
			seen := map[string]bool{}
			valid := in.Immediate && cp.cloudFirst() && len(in.Sites) == 1 && len(tasks) > 0 && len(tasks) == len(s.Tasks)
			for i, t := range tasks {
				key := key2(t.Bot, t.Task)
				if seen[key] {
					valid = false
				}
				seen[key] = true
				if notes[key] != "" {
					if protected >= 0 {
						valid = false
					}
					protected = i
				}
			}
			if !valid || (in.RequireCloud && (protected < 0 || !p.protectReturn(actor, in.DeviceID, site, in.ReturnWait, tasks[protected]))) ||
				(!in.RequireCloud && protected >= 0) {
				if cur, _, _ := p.readRoute(actor, site); cur != nil {
					cur.Refused = "not_allowed"
					routes = append(routes, cur)
				}
				continue
			}
		}
		if in.RequireCloud || sealed {
			reachable = p.cloudReachable(cp.tier)
		}
		if !reachable {
			if cur, _, _ := p.readRoute(actor, site); cur != nil {
				cur.Refused = "cloud_unavailable"
				routes = append(routes, cur)
			}
			continue
		}
		if len(tasks) == 0 {
			// Nothing of this site may move: no task, or only tasks of bots the person has not allowed.
			if cur, _, _ := p.readRoute(actor, site); cur != nil {
				cur.Refused = "not_allowed"
				if len(s.Tasks) == 0 {
					cur.Refused = "no_task"
				}
				routes = append(routes, cur)
			}
			continue
		}
		refused := ""
		old, cur, changed, err := p.updateRoute(actor, site, func(rt *cloudRoute) bool {
			switch {
			case !canTransfer():
				refused = "not_on_phone"
				return false
			case rt.State == routeCommitted && rt.PhoneDevice == in.DeviceID:
				refused = "" // only an exact retry can acknowledge a protected return
				if rt.RequireCloud || in.RequireCloud || rt.ReturnSnapshot != "" || sealed {
					if rt.RequireCloud != in.RequireCloud || rt.ReturnWait != in.ReturnWait || rt.ReturnSnapshot != in.ReturnSnapshot || len(rt.Tasks) != len(tasks) {
						refused = "not_on_phone"
					}
					for _, t := range tasks {
						if index := rt.taskIndex(t.Bot, t.Task); index < 0 || (sealed && rt.Tasks[index].URL != t.URL) {
							refused = "not_on_phone"
						}
					}
				}
				return false
			case rt.State != routePhone:
				refused = "not_on_phone"
				return false
			}
			rt.setState(routeCommitted, in.DeviceID, now)
			rt.PhoneDevice, rt.HideAt, rt.Tier, rt.Away, rt.Reason, rt.Failed = in.DeviceID, hideAt, cp.tier, false, "commit", ""
			rt.CloudFirst, rt.Origin, rt.Fresh = cp.cloudFirst(), origin, nil
			if in.Immediate {
				rt.Reason = reasonReturn
				rt.RequireCloud = in.RequireCloud
				rt.ReturnSnapshot = in.ReturnSnapshot
				if in.RequireCloud {
					rt.ReturnWait = in.ReturnWait
				}
			}
			// The committed tasks are the route's tasks: older ones (closed or gone since an earlier move) leave it.
			next := make([]routeTask, 0, len(tasks))
			for _, t := range tasks {
				if i := rt.taskIndex(t.Bot, t.Task); i >= 0 {
					t.LastCommandAt, t.Handover = rt.Tasks[i].LastCommandAt, rt.Tasks[i].Handover
				}
				// This is the request being answered. Re-publishing its card on the
				// new cloud route would immediately pull the page back to iOS.
				if rt.RequireCloud && t.Handover != nil && t.Handover.ID == rt.ReturnWait {
					t.Handover = nil
				}
				next = append(next, t)
			}
			rt.Tasks = next
			return true
		})
		if err != nil || cur == nil {
			continue
		}
		if changed {
			for _, t := range tasks {
				p.setTaskSite(actor, t.Bot, t.Task, site, nil)
				p.markTaskOnPhone(actor, t.Bot, t.Task, false) // committed: its page moves with the site
				if note := notes[key2(t.Bot, t.Task)]; note != "" {
					p.updateCloudTask(actor, t.Bot, t.Task, func(ct *cloudTask) bool {
						ct.PersonNote = note
						return true
					})
				}
			}
			body := p.committedBody(cur, in.Immediate)
			start := *cur
			if cur.RequireCloud || cur.ReturnSnapshot != "" {
				p.storePhoneReport(actor, in.DeviceID, in.Pages, in.VisibleSites, in.Features)
			}
			if cur.RequireCloud {
				h, _, _ := p.readHandOver(cur.ReturnWait)
				if h == nil || h.State != handOverActive || h.ReturnDevice != in.DeviceID {
					released := p.releaseIncompleteRoute(&start, "stopped")
					view := released.clone()
					view.Refused = "stopped"
					routes = append(routes, view)
					continue
				}
			}
			p.afterRouteChange(old, cur, "")
			if in.Immediate {
				p.cloudSendOr(start.Tier, "/v1/committed", body, func() {
					p.releaseIncompleteRoute(&start, "cloud_unavailable")
				})
			} else {
				p.cloudSend(start.Tier, "/v1/committed", body)
			}
		}
		view := cur.clone()
		view.Refused = refused
		routes = append(routes, view)
	}
	p.rememberGrants(actor, grants) // for tasks the plugin later puts in the cloud without a phone commit
	for _, it := range in.Interrupted {
		phase := it.Phase
		if phase != "executing" && phase != "delivering" {
			phase = "executing"
		}
		p.cloudAnswer(it.ID, func(rec *commandRecord) bool {
			return rec.User == actor && rec.State == stateClaimed && rec.Device == in.DeviceID
		}, func(rec *commandRecord) map[string]any {
			return p.withContinues(rec, cloudErrorResult(rec, "app_backgrounded", phase))
		})
	}
	for _, id := range in.Released {
		p.releaseCommand(actor, in.DeviceID, id)
	}
	writeJSON(w, http.StatusOK, map[string]any{"routes": routes})
}

// POST /v2/cloud/adopted {device_id, site, epoch}: a device took back a site the service gave back (pending_takeback);
// the first of the person's devices wins, an older epoch is refused.
func (p *Plugin) handleCloudAdopted(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		DeviceID string `json:"device_id"`
		Site     string `json:"site"`
		Epoch    int64  `json:"epoch"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !validID(in.DeviceID) || cleanSiteName(in.Site) == "" {
		fail(w, http.StatusBadRequest, "bad_request", "device_id, site and epoch are required")
		return
	}
	site := cleanSiteName(in.Site)
	conflict := ""
	old, cur, changed, err := p.updateRoute(actor, site, func(rt *cloudRoute) bool {
		switch {
		case rt.Epoch != in.Epoch:
			conflict = "epoch_moved"
			return false
		case rt.State != routePhone || !rt.PendingTakeback:
			conflict = "not_pending"
			return false
		}
		rt.PendingTakeback = false
		rt.Device, rt.PhoneDevice = in.DeviceID, in.DeviceID
		if rt.CloudFirst {
			rt.noteArriving(p.clock().UnixMilli())
		}
		rt.Tasks = []routeTask{} // the device has them now
		return true
	})
	if err != nil || cur == nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the route could not be changed")
		return
	}
	if !changed {
		writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": conflict, "route": cur})
		return
	}
	for _, task := range old.Tasks {
		p.noteOpenedWait(actor, in.DeviceID, task.Bot, task.Task)
	}
	p.publishRoute(cur)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "route": cur})
}

// POST /v2/cloud/unfence {device_id, sites}: sites still committed by this device go back to the phone.
func (p *Plugin) handleCloudUnfence(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		DeviceID string   `json:"device_id"`
		Sites    []string `json:"sites"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&in); err != nil || !validID(in.DeviceID) {
		fail(w, http.StatusBadRequest, "bad_request", "device_id and sites are required")
		return
	}
	routes := []*cloudRoute{}
	for i, s := range in.Sites {
		if i >= maxCommitSites {
			break
		}
		site := cleanSiteName(s)
		if rt, _, _ := p.readRoute(actor, site); rt != nil && rt.State == routeCommitted && rt.CloudFirst &&
			(rt.Origin == reasonStart || rt.Origin == reasonReturn || rt.Origin == "away") {
			// Cloud-first: a start or a return is the cloud's from the commit (review #5); only Bring back pulls it.
			routes = append(routes, rt)
			continue
		}
		if cur := p.unfence(actor, in.DeviceID, site, "unfence", false); cur != nil {
			routes = append(routes, cur)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"routes": routes})
}

// unfence: a committed site this device (or nobody's, for a site the plugin committed while the person was away;
// or any device's, for a Bring back: anyDevice) committed goes back to the phone: its held commands are published,
// the service drops the pending takeover.
func (p *Plugin) unfence(user, device, site, reason string, anyDevice bool) *cloudRoute {
	if site == "" {
		return nil
	}
	now := p.clock().UnixMilli()
	old, cur, changed, err := p.updateRoute(user, site, func(rt *cloudRoute) bool {
		if rt.State != routeCommitted || !(anyDevice || rt.Away || rt.PhoneDevice == "" || rt.PhoneDevice == device) {
			return false
		}
		rt.setState(routePhone, device, now)
		rt.PhoneDevice, rt.Away, rt.Reason, rt.Failed, rt.HideAt = device, false, reason, "", 0
		rt.Tasks = []routeTask{} // nothing moved: the phone keeps its tasks; a later commit names them again
		return true
	})
	if err != nil || cur == nil {
		return nil
	}
	if changed {
		p.cloudSend(old.Tier, "/v1/unfenced", map[string]any{"user_id": user, "site": site, "epoch": cur.Epoch})
		p.afterRouteChange(old, cur, "")
	}
	return cur
}

var bringBackReasons = map[string]bool{"person": true, "handover": true, "task_end": true, "idle": true}

// POST /v2/cloud/bringback {device_id, site, reason}: a committed site is un-fenced at once; a site the cloud holds
// is given back by the service (the end comes as a cloud_route event).
func (p *Plugin) handleCloudBringBack(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		DeviceID string `json:"device_id"`
		Site     string `json:"site"`
		Reason   string `json:"reason"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !validID(in.DeviceID) || strings.TrimSpace(in.Site) == "" {
		fail(w, http.StatusBadRequest, "bad_request", "device_id and site are required")
		return
	}
	if !bringBackReasons[in.Reason] {
		in.Reason = "person"
	}
	site := cleanSiteName(in.Site)
	cur, _, err := p.readRoute(actor, site)
	if err != nil || cur == nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the route could not be read")
		return
	}
	cur = p.sweepRoute(cur)
	switch cur.State {
	case routePhone:
		writeJSON(w, http.StatusOK, map[string]any{"route": cur})
		return
	case routeCommitted:
		// Any of the person's devices may bring back a committed site (nothing moved yet: it is un-fenced).
		if done := p.unfence(actor, in.DeviceID, site, in.Reason, true); done != nil {
			cur = done
		}
		if cur.State == routePhone {
			writeJSON(w, http.StatusOK, map[string]any{"route": cur})
			return
		}
	}
	if cur.State == routeMoving || cur.State == routeCloud {
		// The give-back that answers this Bring back is not a pending take-back: this device takes the site back.
		epoch := cur.Epoch
		if _, marked, changed, err := p.updateRoute(actor, site, func(rt *cloudRoute) bool {
			if rt.Epoch != epoch || rt.BringBackBy == in.DeviceID {
				return false
			}
			rt.BringBackBy = in.DeviceID
			return true
		}); err == nil && changed {
			cur = marked
		}
		p.cloudSend(cur.Tier, "/v1/giveback", map[string]any{"user_id": actor, "site": site, "epoch": cur.Epoch,
			"device": in.DeviceID, "reason": in.Reason})
	}
	writeJSON(w, http.StatusAccepted, map[string]any{"route": cur})
}

// cloudBringAllBack: the person turned the cloud browser off; every committed site is un-fenced and every site the
// cloud holds is given back.
func (p *Plugin) cloudBringAllBack(user, reason string) {
	for _, r := range p.personRoutes(user) {
		switch r.State {
		case routeCommitted:
			p.unfence(user, r.PhoneDevice, r.Site, reason, true)
		case routeMoving, routeCloud:
			p.cloudSend(r.Tier, "/v1/giveback", map[string]any{"user_id": user, "site": r.Site, "epoch": r.Epoch,
				"device": r.PhoneDevice, "reason": reason})
		}
	}
}

// POST /v2/cloud/stop {bot, task}: stops the task wherever it runs.
func (p *Plugin) handleCloudStop(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		Bot  string `json:"bot"`
		Task string `json:"task"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !model.IsValidId(in.Bot) || !validTaskID(in.Task) {
		fail(w, http.StatusBadRequest, "bad_request", "bot (a user id) and task are required")
		return
	}
	p.endTaskHandOver(actor, in.Bot, in.Task, "stopped", "")
	stopped := p.endCloudTask(actor, in.Bot, in.Task, "stopped")
	p.markAskNext(actor, in.Bot)
	p.forgetContinueTask(actor, in.Bot, in.Task) // the task ended: its key no longer carries it on
	var route *cloudRoute
	if t := p.readCloudTask(actor, in.Bot, in.Task); t != nil && t.Site != "" {
		route, _, _ = p.readRoute(actor, t.Site)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "stopped": stopped, "route": route})
}

// endCloudTask ends a task's cloud side: its held and cloud-bound commands are answered with code (stopped, or
// no_browser for close {all}), it leaves its route, the service closes its page, and a committed route with no
// task left goes back to the phone. The number of commands answered.
func (p *Plugin) endCloudTask(user, bot, task, code string) int {
	p.releaseLocalOwner(user, bot, task, "", p.clock().UnixMilli())
	answered := 0
	for _, id := range p.readIDList(openKey(user, bot, task)) {
		if p.cloudAnswer(id, func(rec *commandRecord) bool {
			return rec.User == user && (rec.State == stateHeld || (rec.State == stateSent && rec.Target != ""))
		}, func(rec *commandRecord) map[string]any { return cloudErrorResult(rec, code, "queued") }) {
			answered++
			continue
		}
		// One the cloud claimed (queued there or running) ends too, and the service is told to drop it.
		var tier string
		if p.cloudAnswer(id, func(rec *commandRecord) bool {
			tier = rec.Device
			return rec.User == user && rec.State == stateClaimed && isCloudDevice(rec.Device)
		}, func(rec *commandRecord) map[string]any { return cloudErrorResult(rec, code, "executing") }) {
			answered++
			p.serviceCancel(user, id, tier)
		}
	}
	t := p.readCloudTask(user, bot, task)
	if t == nil || t.Site == "" {
		return answered
	}
	p.leaveRoute(user, bot, task, t.Site, true)
	return answered
}

// endTaskOnRoute: as endCloudTask for a task on a given site's route.
func (p *Plugin) endTaskOnRoute(user, bot, task, site, code string) {
	for _, id := range p.readIDList(openKey(user, bot, task)) {
		p.cloudAnswer(id, func(rec *commandRecord) bool {
			return rec.User == user && rec.Site == site && (rec.State == stateHeld || (rec.State == stateSent && rec.Target != ""))
		}, func(rec *commandRecord) map[string]any { return cloudErrorResult(rec, code, "queued") })
	}
	p.leaveRoute(user, bot, task, site, true)
}

// leaveRoute takes a task off a site's route; stopService closes its page in the cloud. A committed route left
// without tasks goes back to the phone.
func (p *Plugin) leaveRoute(user, bot, task, site string, stopService bool) {
	old, cur, changed, err := p.updateRoute(user, site, func(rt *cloudRoute) bool {
		i := rt.taskIndex(bot, task)
		if i < 0 {
			return false
		}
		rt.Tasks = append(rt.Tasks[:i], rt.Tasks[i+1:]...)
		return true
	})
	if err != nil || !changed {
		return
	}
	p.publishRoute(cur)
	if stopService && old.State != routePhone {
		// committed too: the service drops the task from the pending takeover (and, moving, closes it after).
		p.cloudSend(old.Tier, "/v1/stop", map[string]any{"user_id": user, "bot": bot, "task": task, "site": site})
	}
	if cur.State == routeCommitted && len(cur.Tasks) == 0 {
		p.unfence(user, cur.PhoneDevice, site, "task_end", true)
	}
}

// The ask-next-time marks of Stop: the bots whose permission the person's devices ask again for.
func askNextKey(user string) string { return "cloudasknext:" + user }

// clearAskNext drops the ask-next-time mark of the bots the phone now allows again (Always Allow or a fresh consent):
// the mark only stands until the person answers for the bot once more. Best effort; a race retries the read-modify-write.
func (p *Plugin) clearAskNext(user string, bots []string) {
	if len(bots) == 0 {
		return
	}
	for range 10 {
		raw, _ := p.kvGet(askNextKey(user))
		if raw == nil {
			return
		}
		marks := map[string]int64{}
		_ = json.Unmarshal(raw, &marks)
		changed := false
		for _, bot := range bots {
			if _, ok := marks[bot]; ok {
				delete(marks, bot)
				changed = true
			}
		}
		if !changed {
			return
		}
		var value []byte
		if len(marks) == 0 {
			value = []byte("{}")
		} else {
			value, _ = json.Marshal(marks)
		}
		if ok, err := p.kvSet(askNextKey(user), raw, value, 24*time.Hour); err != nil || ok {
			return
		}
	}
}

func (p *Plugin) markAskNext(user, bot string) {
	for range 10 {
		raw, _ := p.kvGet(askNextKey(user))
		marks := map[string]int64{}
		if raw != nil {
			_ = json.Unmarshal(raw, &marks)
		}
		marks[bot] = p.clock().UnixMilli()
		value, _ := json.Marshal(marks)
		if ok, err := p.kvSet(askNextKey(user), raw, value, 24*time.Hour); err != nil || ok {
			return
		}
	}
}

func (p *Plugin) askNextBots(user string) []string {
	out := []string{}
	if raw, _ := p.kvGet(askNextKey(user)); raw != nil {
		marks := map[string]int64{}
		_ = json.Unmarshal(raw, &marks)
		for bot := range marks {
			out = append(out, bot)
		}
	}
	return out
}

// MARK: service → plugin

// POST /v2/cloud/svc/route {user_id, site, from_epoch, to, device, tier, reason, failed?}
func (p *Plugin) handleSvcRoute(w http.ResponseWriter, r *http.Request) {
	var in struct {
		UserID    string `json:"user_id"`
		Site      string `json:"site"`
		FromEpoch int64  `json:"from_epoch"`
		To        string `json:"to"`
		Device    string `json:"device"`
		Tier      string `json:"tier"`
		Reason    string `json:"reason"`
		Failed    string `json:"failed"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in); err != nil || !model.IsValidId(in.UserID) || strings.TrimSpace(in.Site) == "" {
		fail(w, http.StatusBadRequest, "bad_request", "user_id, site, from_epoch and to are required")
		return
	}
	if in.To != routeMoving && in.To != routeCloud && in.To != routePhone {
		fail(w, http.StatusBadRequest, "bad_request", "to is moving, cloud or phone")
		return
	}
	if in.To != routePhone && in.Tier != tierStandard && in.Tier != tierReliable {
		fail(w, http.StatusBadRequest, "bad_request", "tier is standard or reliable")
		return
	}
	site := strings.ToLower(strings.TrimSpace(in.Site))
	now := p.clock().UnixMilli()
	conflict := ""
	old, cur, changed, err := p.updateRoute(in.UserID, site, func(rt *cloudRoute) bool {
		if rt.Epoch != in.FromEpoch {
			conflict = "epoch_moved"
			return false
		}
		if in.To != routePhone && rt.Tier != "" && rt.Tier != in.Tier {
			// Only the tier the site was committed to takes it over (it runs the site's commands).
			conflict = "bad_transition"
			return false
		}
		switch in.To {
		case routeMoving:
			if rt.State != routeCommitted {
				conflict = "bad_transition"
				return false
			}
			rt.setState(routeMoving, cloudDevicePrefix+in.Tier, now)
			rt.Tier = in.Tier
		case routeCloud:
			if rt.State != routeMoving && rt.State != routeCommitted {
				conflict = "bad_transition"
				return false
			}
			rt.RefusedAt, rt.FullAt = 0, 0 // the site runs in the cloud: an earlier failure says nothing any more
			rt.setState(routeCloud, cloudDevicePrefix+in.Tier, now)
			rt.Tier = in.Tier
		case routePhone:
			if rt.State == routePhone {
				conflict = "bad_transition"
				return false
			}
			device := in.Device
			if !validID(device) {
				device = rt.PhoneDevice
			}
			from, askedBy := rt.State, rt.BringBackBy
			rt.setState(routePhone, device, now)
			rt.PhoneDevice, rt.Away, rt.HideAt = device, false, 0
			rt.Failed = trimRunes(in.Failed, 32)
			// A give-back by the service (from cloud, or from moving without a failure: the takeover had opened the
			// pages): a device takes the site back (possibly at its next launch) and adopts it, unless it answers that
			// device's own Bring back (it takes the site back itself). A takeover that failed (refused, cloud_full,
			// unavailable) left the phone's pages alive: nothing to take back.
			gaveBack := from == routeCloud || (from == routeMoving && rt.Failed == "")
			rt.PendingTakeback = gaveBack && !(askedBy != "" && askedBy == device)
			if rt.CloudFirst && gaveBack && !stateOnlyReason(in.Reason) && !rt.PendingTakeback {
				// the asking device restores it now (its Bring back); a pending give-back arrives at its adoption
				rt.noteArriving(now)
			}
			if !rt.PendingTakeback {
				rt.Tasks = []routeTask{} // no device needs them: a later commit names the tasks again
			} else if rt.CloudFirst && stateOnlyReason(in.Reason) && !anyHandOver(rt.Tasks) {
				// Cloud-first (docs/relay-cloud-first.md): idle, the task's end, a restart: the state comes back to the
				// person's store, no page reopens on the phone; the next command starts the task in the cloud again.
				rt.Tasks = []routeTask{}
			}
			switch rt.Failed {
			case "refused":
				rt.RefusedAt = now // new tasks on this site start on the phone for 24 hours
			case "cloud_full":
				rt.FullAt = now
			}
		}
		rt.Reason = trimRunes(in.Reason, 64)
		return true
	})
	if err != nil || cur == nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the route could not be changed")
		return
	}
	if !changed {
		writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": conflict, "route": cur})
		return
	}
	failed := ""
	if in.To == routePhone {
		failed = cur.Failed
	}
	p.afterRouteChange(old, cur, failed)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "route": cur})
}

func anyHandOver(tasks []routeTask) bool {
	for _, t := range tasks {
		if t.Handover != nil {
			return true
		}
	}
	return false
}

// cloudHolderCheck: the command may be acked or answered by device at epoch only while its site's route is cloud,
// held by that tier at that epoch, and the command was forwarded there at that epoch.
func (p *Plugin) cloudHolderCheck(rec *commandRecord, device string, epoch int64) (*cloudRoute, bool) {
	if !rec.Cloud || rec.Site == "" {
		return nil, false
	}
	rt, _, err := p.readRoute(rec.User, rec.Site)
	if err != nil || rt == nil {
		return nil, false
	}
	expected := cloudDevicePrefix + p.config().cloudCommandTier(rt.Tier)
	ok := rt.State == routeCloud && rt.Epoch == epoch && device == expected && rec.Target == device && rec.RouteEpoch == epoch
	return rt, ok
}

// POST /v2/cloud/svc/commands/{id}/ack {device, epoch}
func (p *Plugin) handleSvcAck(w http.ResponseWriter, r *http.Request, id string) {
	var in struct {
		Device string `json:"device"`
		Epoch  int64  `json:"epoch"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !strings.HasPrefix(in.Device, cloudDevicePrefix) {
		fail(w, http.StatusBadRequest, "bad_request", "device (cloud:<tier>) and epoch are required")
		return
	}
	rec, _, err := p.readCommand(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command store could not be read")
		return
	}
	if rec == nil {
		fail(w, http.StatusNotFound, "not_found", "command expired or unknown")
		return
	}
	if rt, ok := p.cloudHolderCheck(rec, in.Device, in.Epoch); !ok {
		writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "routed_elsewhere", "detail": "this command's site is not held by this tier at this epoch", "route": rt})
		return
	}
	a := p.claim(rec.User, id, in.Device, contractVersion, []string{featureTasks})
	if a.status != http.StatusOK {
		fail(w, a.status, a.code, a.detail)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": id, "remaining_ms": a.remainingMS, "cancel_requested": a.cancel})
}

// POST /v2/cloud/svc/commands/{id}/release {device, epoch}: a command the tier acked (or was sent) but will not run,
// because it is giving the site back: it is held again, and re-targeted when the route moves (or, should the route
// not move, after a while).
func (p *Plugin) handleSvcRelease(w http.ResponseWriter, r *http.Request, id string) {
	var in struct {
		Device string `json:"device"`
		Epoch  int64  `json:"epoch"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !strings.HasPrefix(in.Device, cloudDevicePrefix) {
		fail(w, http.StatusBadRequest, "bad_request", "device (cloud:<tier>) and epoch are required")
		return
	}
	now := p.clock()
	rec, changed, err := p.updateCommand(id, func(rec *commandRecord) bool {
		mine := (rec.State == stateClaimed && rec.Device == in.Device) || (rec.State == stateSent && rec.Target == in.Device)
		if !rec.Cloud || !mine || rec.RouteEpoch != in.Epoch || rec.CancelRequested {
			return false
		}
		rec.State, rec.Device, rec.ClientContract, rec.ClientFeatures = stateHeld, "", 0, nil
		p.holdFields(rec, now)
		return true
	})
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command could not be released")
		return
	}
	if rec == nil {
		fail(w, http.StatusNotFound, "not_found", "command expired or unknown")
		return
	}
	if !changed {
		writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "not_held_here", "state": rec.State})
		return
	}
	p.wake(id)
	rt, _, _ := p.readRoute(rec.User, rec.Site)
	if rt != nil && rt.State == routeCloud && rt.Epoch == in.Epoch {
		// The give-back's route change re-targets it; should none come, look again later.
		p.cloudGo(func() {
			time.Sleep(p.cloudReleaseWait())
			p.cloudReconcile(id, failedAt{})
		})
	} else {
		p.cloudReconcile(id, failedAt{})
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "state": stateHeld})
}

// POST /v2/cloud/svc/commands/{id}/result: the cloud's result, refused like the ack when the route moved on.
func (p *Plugin) handleSvcResult(w http.ResponseWriter, r *http.Request, id string) {
	rec, _, err := p.readCommand(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command store could not be read")
		return
	}
	if rec == nil {
		fail(w, http.StatusNotFound, "not_found", "command expired or unknown")
		return
	}
	if !strings.HasPrefix(rec.Device, cloudDevicePrefix) {
		fail(w, http.StatusConflict, "claimed_by_other_device", "the cloud did not claim this command")
		return
	}
	if rt, ok := p.cloudHolderCheck(rec, rec.Device, rec.RouteEpoch); !ok {
		writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "routed_elsewhere", "detail": "this command's site is no longer held by this tier at this epoch", "route": rt})
		return
	}
	p.handleResult(w, r, rec.User, id, rec.Device, false)
}
