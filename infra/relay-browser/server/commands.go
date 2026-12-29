package main

// Contract v2's command records (docs/relay-agent-browser.md, "Wire contract (version 2)").
//
// One small KV record per command (cmd:<id>), changed only by compare-and-set, so the plugin keeps no state of its
// own: a waiter, an ack and a result each read the record, decide and write it back atomically, and a new plugin
// instance (a restart, an upgrade) carries on from the KV. The client's result is a separate write-once key
// (res:<id>). Expiry is not a timer: whoever reads a record after its ack window or deadline settles it.
//
//	sent ──ack──▶ claimed ──result──▶ done
//	  │              │
//	  ├─ ack window / deadline ─▶ expired (no_ack | timeout)
//	  └─ cancel ─▶ cancelled      └─ cancel: cancel_requested (stays claimed; the device stops and answers)

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	stateSent      = "sent"
	stateClaimed   = "claimed"
	stateDone      = "done"
	stateExpired   = "expired"
	stateCancelled = "cancelled"

	reasonNoAck    = "no_ack"
	reasonTimeout  = "timeout"
	reasonAnswered = "answered"
	// reasonUnsupported: every device that saw the command lacked the feature it needs (featureFor), and none that
	// has it claimed it within the ack window (docs/relay-widget-snapshot.md).
	reasonUnsupported = "unsupported"
	reasonCancelled   = "cancelled"

	// v1Device stands for every v1 client: they ack without saying who they are.
	v1Device = "v1"

	// resultTTL: how long a result stays readable after the command ends.
	resultTTL = 10 * time.Minute
	// recordGrace: how long a record outlives its deadline (a late GET still learns what happened).
	recordGrace = 10 * time.Minute
)

type commandRecord struct {
	ReturnReview bool `json:"supports_return_review,omitempty"`
	CloseAll     bool `json:"close_all,omitempty"`
	// WebSocket delivery retries for an unclaimed page command. The device must
	// still claim the same ID before acting. Neither deadline is extended.
	Rebroadcasts int    `json:"rebroadcasts,omitempty"`
	ID           string `json:"id"`
	State        string `json:"state"`
	Bot          string `json:"bot"`
	User         string `json:"user"`
	Channel      string `json:"channel"`
	Action       string `json:"action"`
	// Created, AckBy, Deadline, Ended: Unix ms (the server's clock only; the device gets remaining_ms).
	Created  int64 `json:"created"`
	AckBy    int64 `json:"ack_by"`
	Deadline int64 `json:"deadline"`
	Ended    int64 `json:"ended,omitempty"`
	// Device: the client that claimed it; ClientContract: the contract version it said (1: a v1 client).
	Device          string `json:"device,omitempty"`
	ClientContract  int    `json:"client_contract,omitempty"`
	CancelRequested bool   `json:"cancel_requested,omitempty"`
	Reason          string `json:"reason,omitempty"`
	// EvalLines: eval only, for the note when the result does not say.
	EvalLines int `json:"eval_lines,omitempty"`
	// Task, TaskTitle: the bot's task (docs/relay-agent-tasks.md); empty for the bot's default task. RootID: the
	// thread the bot's conversation is in, where the plugin posts its notes.
	Task      string `json:"task,omitempty"`
	TaskTitle string `json:"task_title,omitempty"`
	RootID    string `json:"root_id,omitempty"`
	// Confirm, Lang (plugin 0.16.7): a hand_over that asks the person to allow one step (args.confirm, Hermes
	// client_browser_confirm) and the conversation's language (args.lang): its end notice says allowed or declined.
	Confirm bool   `json:"confirm,omitempty"`
	Lang    string `json:"lang,omitempty"`
	// ClientFeatures: what the claiming device said it supports in its ack (nil before a claim or from a device
	// that said nothing).
	ClientFeatures []string `json:"client_features,omitempty"`
	// RefusedDevices: devices refused this command's claim because their ack lacked the feature it needs.
	RefusedDevices []string `json:"refused_devices,omitempty"`
	// Needs: a feature the command's args need beyond its action's (widget_snapshot with face: widget_snapshot_face).
	Needs string `json:"needs,omitempty"`
	// Device routing (routing.go). Claimed: when Device claimed it (Unix ms); Progress, ProgressAt: what the claiming
	// device last said it does (consent, running); Released: devices it was taken back from (they may not claim it
	// again, and their answer still counts); Offered: when it was last published again.
	Claimed    int64    `json:"claimed,omitempty"`
	Progress   string   `json:"progress,omitempty"`
	ProgressAt int64    `json:"progress_at,omitempty"`
	Released   []string `json:"released,omitempty"`
	Offered    int64    `json:"offered,omitempty"`
	// Reoffer: the command's event for a release (a cloud record keeps it in Event instead).
	Reoffer json.RawMessage `json:"reoffer,omitempty"`
	// ReleasedFeatures: what each released device said it supports, for when it takes the command back.
	ReleasedFeatures map[string][]string `json:"released_features,omitempty"`
	// Origin (agent control, plugin 0.19.0): the device the person sent the triggering message from
	// (args.origin_device); it runs the command first.
	Origin string `json:"origin,omitempty"`
	// cloudCommand: site, target, held time (cloud_commands.go).
	cloudCommand
}

func (r *commandRecord) terminal() bool {
	return r.State == stateDone || r.State == stateExpired || r.State == stateCancelled
}

func cmdKey(id string) string    { return "cmd:" + id }
func resultKey(id string) string { return "res:" + id }

var errContention = errors.New("the record kept changing")

func (p *Plugin) kvGet(key string) ([]byte, error) {
	b, appErr := p.API.KVGet(key)
	if appErr != nil {
		return nil, appErr
	}
	return b, nil
}

// kvSet writes value at key when the key still holds old (nil: absent); false when another writer came first.
func (p *Plugin) kvSet(key string, old, value []byte, ttl time.Duration) (bool, error) {
	opts := model.PluginKVSetOptions{Atomic: true, OldValue: old}
	if ttl > 0 {
		opts.ExpireInSeconds = max(1, int64(ttl/time.Second))
	}
	ok, appErr := p.API.KVSetWithOptions(key, value, opts)
	if appErr != nil {
		return false, appErr
	}
	return ok, nil
}

func (p *Plugin) recordTTL(r *commandRecord) time.Duration {
	return max(time.Minute, time.Until(time.UnixMilli(r.Deadline))+recordGrace)
}

func (p *Plugin) readCommand(id string) (*commandRecord, []byte, error) {
	raw, err := p.kvGet(cmdKey(id))
	if err != nil || raw == nil {
		return nil, nil, err
	}
	var r commandRecord
	if err := json.Unmarshal(raw, &r); err != nil {
		return nil, nil, err
	}
	return &r, raw, nil
}

// updateCommand applies change to the record by compare-and-set, again on a race. It returns the record as it is
// afterwards and whether this call changed it; change returns false to leave it as is. Nil when there is none.
func (p *Plugin) updateCommand(id string, change func(r *commandRecord) bool) (*commandRecord, bool, error) {
	for range 20 {
		r, raw, err := p.readCommand(id)
		if err != nil || r == nil {
			return nil, false, err
		}
		next := *r
		if !change(&next) {
			return r, false, nil
		}
		value, err := json.Marshal(next)
		if err != nil {
			return nil, false, err
		}
		ok, err := p.kvSet(cmdKey(id), raw, value, p.recordTTL(&next))
		if err != nil {
			return nil, false, err
		}
		if ok {
			return &next, true, nil
		}
	}
	return nil, false, errContention
}

// createCommand stores a checked command as sent and publishes it to the person's clients. When the id exists
// (a bot's retry raced its first try), the stored record wins and nothing is published.
func (p *Plugin) createCommand(cmd *newCommand, actor string) (*commandRecord, error) {
	now := p.clock()
	rec := &commandRecord{
		ID: cmd.in.ID, State: stateSent, Bot: actor, User: cmd.in.UserID, Channel: cmd.in.ChannelID,
		Action: cmd.in.Action, Created: now.UnixMilli(), AckBy: now.Add(min(p.ackWindow(), cmd.timeout)).UnixMilli(),
		Deadline: now.Add(cmd.timeout).UnixMilli(), EvalLines: cmd.evalLines,
		Task: cmd.in.Task, TaskTitle: cmd.in.TaskTitle, RootID: cmd.in.RootID, Needs: cmd.needs,
	}
	rec.Confirm, rec.Lang = confirmArgs(cmd.in.Action, cmd.in.Args)
	rec.ReturnReview = cmd.in.ReturnReview && rec.Action == "hand_over" && !rec.Confirm
	rec.Origin = cmd.origin
	if rec.Action == "close" {
		rec.CloseAll, _ = commandArgs(cmd.in.Args)["all"].(bool)
	}
	event := commandEvent(cmd, rec)
	rec.CloudOnly = cmd.in.CloudOnly
	p.cloudPrepare(cmd, rec, event) // the cloud browser: its site, and held when the site is not on the phone
	if rec.CloudOnly {
		p.requireCloudDestination(rec, event)
	}
	if !rec.CloudOnly && len(rec.Event) == 0 && releasable[rec.Action] {
		rec.Reoffer, _ = json.Marshal(event) // kept to publish it again when a device stalls on it (routing.go)
	}
	value, err := json.Marshal(rec)
	if err != nil {
		return nil, err
	}
	ok, err := p.kvSet(cmdKey(rec.ID), nil, value, p.recordTTL(rec))
	if err != nil {
		return nil, err
	}
	if !ok {
		existing, _, err := p.readCommand(rec.ID)
		return existing, err
	}
	p.bind(actor, cmd.in.ChannelID, cmd.in.UserID)
	p.noteLocalOpen(rec, cmd)
	if p.cloudDispatch(cmd, rec) || (rec.CloudOnly && !rec.isReturnControl()) {
		if !rec.CloudOnly || (rec.cloudRefuse == "" && rec.cloudOK == nil) {
			p.liveCommand(cmd, rec)
		}
		return rec, nil
	}
	p.API.PublishWebSocketEvent("command", event, &model.WebsocketBroadcast{UserId: rec.User})
	p.liveCommand(cmd, rec) // the person's Live Activity (liveactivity.go)
	return rec, nil
}

// commandEvent: the command's WebSocket event for the person's devices.
func commandEvent(cmd *newCommand, rec *commandRecord) map[string]any {
	event := map[string]any{
		"id":               rec.ID,
		"action":           rec.Action,
		"args":             string(cmd.in.Args),
		"bot_user_id":      cmd.caller.Id,
		"bot_username":     cmd.caller.Username,
		"bot_display_name": displayName(cmd.caller),
		"channel_id":       rec.Channel,
		"root_id":          rec.RootID, // Explicitly empty for the main chat. Absent on older servers.
		"deadline":         rec.Deadline,
		"ack_by":           rec.AckBy,
		"contract_version": contractVersion,
		"features":         pluginFeatures,
	}
	if cmd.evalSites != nil {
		event["eval_allowed_sites"] = cmd.evalSites
	}
	if rec.Task != "" {
		event["task"] = rec.Task
	}
	if rec.TaskTitle != "" {
		event["task_title"] = rec.TaskTitle
	}
	return event
}

// pluginFeatures are what this plugin supports beyond contract v2's base, sent in every command event so a device
// shows a choice only where the plugin can carry it: handover_declined, the hand-over end state for "I can't"
// (plugin 0.8.2, docs/relay-agent-offscreen.md).
// hub: the Hub's routes (/v1/hub, plugin 0.13.0); hub_snapshot: its offscreen picture command.
// app_tasks: the app-task routes (/v2/app-tasks, plugin 0.14.0).
// app_browse_debug, app_log: a bot debugging its app's data refresh on the person's phone (plugin 0.16.3,
// docs/relay-agent-browser.md, "Debugging an app's data refresh"); snapshot_browse: app_snapshot / widget_snapshot
// with browse: true (a device without it answers relay.browse with `snapshot` in the picture).
// hub_visual: a Hub card's visual (plugin 0.16.4); hub_live: live Hub cards, a card's source widget and the devices'
// PUT /v1/hub/widgets/{bot}/{slug}/live (plugin 0.16.6, docs/relay-hub-live.md).
var pluginFeatures = []string{"handover_declined", "widget_snapshot", "chat_widget_snapshot", "app_snapshot", "hub", "hub_snapshot", "relevance", "relevance_explain", "relevance_snapshot", "widget_snapshot_face", "app_tasks", "app_browse_debug", "app_log", "snapshot_browse", "hub_visual", "hub_live", "home_widgets",
	// cloud-first (plugin 0.22.0, docs/relay-cloud-first.md): pages open in the cloud; hand_over takes done_url; take_back
	"cloud_first", "handover_done_url",
	// link open modes (plugin 0.23.0, docs/relay-inline-widgets.md "Links"): a Hub / Home card link keeps open and takes
	// an app's scheme
	"link_open",
	// Home Screen lists the phone binds (plugin 0.26.0, docs/relay-location-widgets.md): rows with ids, details,
	// coordinates and links; bind (sort by distance, filter by row state, show distance/walk); a row action (toggle,
	// counter) whose ops write fields.row_state
	"home_list_rows", featureDialogFeedback, "dialog_feedback_voice", "cloud_only"}

// featureFor names the device feature an action needs (docs/relay-widget-snapshot.md): a device whose ack does not
// say it is refused the claim, so an older Relay never runs (or misreads) the command and another of the person's
// devices that has it can still take it. Actions not listed need nothing beyond contract v2.
var featureFor = map[string]string{
	"phone_apps":           featurePhone,
	"phone_open":           featurePhone,
	"phone_snapshot":       featurePhone,
	"phone_click":          featurePhone,
	"phone_hold":           featurePhone,
	"phone_tap_at":         featurePhone,
	"phone_type":           featurePhone,
	"phone_scroll":         featurePhone,
	"phone_back":           featurePhone,
	"phone_home":           featurePhone,
	"phone_recents":        featurePhone,
	"phone_wait":           featurePhone,
	"phone_screenshot":     featurePhone,
	"phone_hand_over":      featurePhone,
	"phone_status":         featurePhone,
	"phone_close":          featurePhone,
	"phone_do":             featurePhone,
	"widget_snapshot":      "widget_snapshot",
	"chat_widget_snapshot": "chat_widget_snapshot",
	"widget_report":        "chat_widget_snapshot",
	"app_snapshot":         "app_snapshot",
	"hub_snapshot":         "hub_snapshot",
	"relevance_explain":    "relevance_explain",
	"relevance_snapshot":   "relevance_snapshot",
	"app_browse_debug":     "app_browse_debug",
	"app_log":              "app_log",
	// the device returns the page the person has to the cloud (docs/relay-cloud-first.md)
	"take_back": "cloud_take_back",
	// the phone's location, once, after the system permission (docs/relay-location-widgets.md)
	"location": "location",
}

// lacksFeature: the action needs a feature the device's ack did not list (a v1 client lists none).
func lacksFeature(action string, features []string) bool {
	need, ok := featureFor[action]
	return ok && !hasFeature(features, need)
}

// settle ends a record whose time is up (no ack in the ack window, no result by the deadline) or whose result was
// written but not yet recorded, and tells the person's other clients. It returns the record as it is now.
func (p *Plugin) settle(id string) (*commandRecord, error) {
	return p.settleWith(id, true)
}

// settleWith: settle, releasing a stalled claim only when release is true (not for a cancel, which must see the
// record as it is, nor for the claiming device's own answer).
func (p *Plugin) settleWith(id string, release bool) (*commandRecord, error) {
	if release {
		// Only a waiter may infer that the phone is gone. A result can still arrive over HTTP after
		// the event socket closed, and a cancellation must not start a new cloud route.
		if pre, _, _ := p.readCommand(id); pre != nil && (p.cloudLostClaim(pre) || p.cloudMissedAck(pre)) {
			rec, _, err := p.readCommand(id)
			return rec, err
		}
		// A device that claimed an open and neither ran it nor said anything gives it back (routing.go).
		p.releaseStalled(id)
	}
	now := p.clock().UnixMilli()
	rec, changed, err := p.updateCommand(id, func(r *commandRecord) bool {
		switch r.State {
		case stateClaimed:
			if raw, _ := p.kvGet(resultKey(id)); raw != nil {
				r.State, r.Reason = stateDone, reasonAnswered
			} else if now >= r.Deadline {
				r.State, r.Reason = stateExpired, reasonTimeout
			} else {
				return false
			}
		case stateSent:
			if now >= r.Deadline {
				r.State, r.Reason = stateExpired, reasonTimeout
			} else if ackClosed(r, now) {
				r.State, r.Reason = stateExpired, reasonNoAck
				if len(r.RefusedDevices) > 0 {
					r.Reason = reasonUnsupported
				}
			} else {
				return false
			}
		case stateHeld:
			if now < r.Deadline {
				return false
			}
			r.State, r.Reason = stateExpired, reasonTimeout
		default:
			return false
		}
		r.Ended = now
		return true
	})
	if changed {
		p.ended(rec)
	}
	return rec, err
}

// ended tells the person's clients that a command is over (they drop it) and wakes this node's waiters.
func (p *Plugin) ended(rec *commandRecord) {
	_ = p.indexDeviceClose(rec, false)
	p.API.PublishWebSocketEvent("resolved", map[string]any{"id": rec.ID, "reason": rec.Reason},
		&model.WebsocketBroadcast{UserId: rec.User})
	p.wake(rec.ID)
	p.cloudEnded(rec)
}

// A client can reconnect after the first push yet before the original eight-second
// acknowledgement deadline. Republish the same envelope at most twice. Do not retry
// the operation, touch a claim or reset the preferred device window.
func (p *Plugin) redeliverUnclaimed(rec *commandRecord) {
	now := p.clock().UnixMilli()
	due := func(r *commandRecord) bool {
		if r == nil || r.State != stateSent || r.Target != "" || r.Site == "" || len(r.Event) == 0 || len(r.Released) > 0 ||
			r.CancelRequested || r.Rebroadcasts >= 2 || r.AckBy <= now || r.Deadline <= now || r.Device != "" {
			return false
		}
		return now-r.Created >= int64(2000+3000*r.Rebroadcasts)
	}
	if !due(rec) {
		return
	}
	if route, _, err := p.readRoute(rec.User, rec.Site); err != nil || route == nil || route.held() {
		return
	}
	if p.activeTaskHandOver(rec.User, rec.Bot, rec.Task) != nil {
		return
	}
	after, changed, err := p.updateCommand(rec.ID, func(r *commandRecord) bool {
		if !due(r) || r.Rebroadcasts != rec.Rebroadcasts || r.AckBy != rec.AckBy {
			return false
		}
		r.Rebroadcasts++
		return true
	})
	if err == nil && changed {
		p.publishCommand(after)
	}
}

// await waits up to limit for the command to end (re-reading the KV every poll interval, sooner on a local wake),
// and returns the record with the result when it is done. Nil when there is no such command.
func (p *Plugin) await(ctx context.Context, id string, limit time.Duration) (*commandRecord, json.RawMessage) {
	end := time.Now().Add(limit)
	for {
		woken := p.waker(id)
		rec, err := p.settle(id)
		if err != nil {
			p.API.LogWarn("relay browser: reading a command failed", "id", id, "error", err.Error())
		}
		if rec == nil && err == nil {
			return nil, nil
		}
		if rec != nil && rec.State == stateDone {
			raw, _ := p.kvGet(resultKey(id))
			if raw == nil {
				// The result outlived its TTL; the record says how it ended.
				raw = json.RawMessage(`{"ok":false,"error":"result_expired","outcome":"the result is no longer kept"}`)
			}
			return rec, raw
		}
		if rec != nil && rec.terminal() {
			return rec, nil
		}
		p.redeliverUnclaimed(rec)
		left := time.Until(end)
		if left <= 0 {
			return rec, nil
		}
		next := min(left, p.pollEvery())
		if rec != nil {
			// Wake up when the record falls due, not up to a poll interval later.
			due := rec.Deadline
			if rec.State == stateSent && len(rec.Released) == 0 {
				due = rec.AckBy
			} else if release := p.releaseDue(rec); release > 0 {
				due = min(due, release)
			}
			if d := time.Until(time.UnixMilli(due)); d >= 0 && d < next {
				next = d + 5*time.Millisecond
			}
		}
		timer := time.NewTimer(next)
		select {
		case <-woken:
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return rec, nil
		}
		timer.Stop()
	}
}

// waitParam reads ?wait= (seconds), at most the longest wait; def when absent.
func (p *Plugin) waitParam(r *http.Request, def time.Duration) time.Duration {
	limit := p.longestWait()
	raw := r.URL.Query().Get("wait")
	if raw == "" {
		return min(def, limit)
	}
	s, err := strconv.ParseFloat(raw, 64)
	if err != nil || s < 0 {
		return min(def, limit)
	}
	return min(time.Duration(s*float64(time.Second)), limit)
}

// view is the bot's answer about a command: 200 when it ended, 202 while it runs.
func (p *Plugin) view(w http.ResponseWriter, rec *commandRecord, result json.RawMessage, duplicate bool) {
	body := map[string]any{"id": rec.ID, "state": rec.State, "action": rec.Action}
	if duplicate {
		body["duplicate"] = true
	}
	if rec.ClientContract > 0 {
		body["client_contract_version"] = rec.ClientContract
		if rec.ClientContract < 2 {
			body["warning"] = "the person's Relay app is older (contract 1): it may still run a command after a cancel or after the bot stopped waiting"
		}
	}
	if rec.CancelRequested {
		body["cancel_requested"] = true
	}
	taskView(body, rec)
	result = p.cloudView(body, rec, result)
	status := http.StatusOK
	switch rec.State {
	case stateDone:
		body["result"] = result
	case stateExpired:
		body["reason"] = rec.Reason
		if rec.Reason == reasonUnsupported {
			body["error"] = "unsupported"
			body["detail"] = "the person's Relay app is too old for " + rec.Action + " (no device that answered can run it)"
			body["refused_devices"] = len(rec.RefusedDevices)
		} else if rec.Reason == reasonNoAck {
			body["error"] = "client_unavailable"
			body["detail"] = "Relay did not acknowledge this command in time. The app may already be open. No device claimed or ran the command."
		} else {
			body["error"] = "timeout"
			body["detail"] = "the Relay client did not finish in time (the person may not have answered the permission prompt)"
		}
	case stateCancelled:
		body["error"] = "cancelled"
		body["detail"] = "the command was cancelled before a device ran it"
	default:
		status = http.StatusAccepted
		body["claimed"] = rec.State == stateClaimed
		body["remaining_ms"] = max(0, rec.Deadline-p.clock().UnixMilli())
	}
	writeJSON(w, status, body)
}

// POST /v2/commands: send a command (or, for an id already sent, learn its state; it is never sent twice), then
// wait up to ?wait= (default and at most 20 s) for it to end.
func (p *Plugin) handleCreateV2(w http.ResponseWriter, r *http.Request, actor string) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxArgsBytes))
	if err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	var head struct {
		ID string `json:"id"`
	}
	if json.Unmarshal(body, &head) != nil || !validID(head.ID) {
		fail(w, http.StatusBadRequest, "bad_request", "id is required: a UUID minted for this call (8 to 64 letters, digits, - or _)")
		return
	}
	existing, err := p.settle(head.ID)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command store could not be read")
		return
	}
	duplicate := existing != nil
	if existing != nil {
		if existing.Bot != actor {
			fail(w, http.StatusConflict, "id_in_use", "another caller sent a command with this id")
			return
		}
	} else {
		r.Body = io.NopCloser(bytes.NewReader(body))
		cmd, apiErr := p.checkCommand(w, r, actor)
		if apiErr != nil {
			apiErr.write(w)
			return
		}
		cmd.in.ID = head.ID
		// App tasks (apptasks.go): a command in an ended task's topic is refused; one in a live task marks it.
		if refusal := p.appTaskCommandRefusal(cmd.in.RootID, actor, cmd.in.Action); refusal != nil {
			writeJSON(w, http.StatusConflict, refusal)
			return
		}
		rec, err := p.createCommand(cmd, actor)
		if err != nil || rec == nil {
			fail(w, http.StatusServiceUnavailable, "store_failed", "the command could not be stored")
			return
		}
		if rec.Bot != actor {
			fail(w, http.StatusConflict, "id_in_use", "another caller sent a command with this id")
			return
		}
		p.appTaskSawCommand(rec, cmd.in.Args)
	}
	rec, result := p.await(r.Context(), head.ID, p.waitParam(r, p.longestWait()))
	if rec == nil {
		fail(w, http.StatusNotFound, "not_found", "command unknown or expired")
		return
	}
	p.view(w, rec, result, duplicate)
}

// GET /v2/commands/{id}?wait=: the command's state, waiting up to ?wait= (default 0, at most 20 s) for it to end.
func (p *Plugin) handleGetV2(w http.ResponseWriter, r *http.Request, actor, id string) {
	rec, _, err := p.readCommand(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command store could not be read")
		return
	}
	if rec == nil || rec.Bot != actor {
		fail(w, http.StatusNotFound, "not_found", "command unknown or expired")
		return
	}
	rec, result := p.await(r.Context(), id, p.waitParam(r, 0))
	if rec == nil {
		fail(w, http.StatusNotFound, "not_found", "command unknown or expired")
		return
	}
	p.view(w, rec, result, false)
}

// POST /v2/commands/{id}/cancel (the bot that sent it): a command no device claimed yet is cancelled and never runs
// (cancelled_before_run); a claimed one is asked to stop (cancel_requested_running) and ends with its device's
// result; an ended one is left as it is (already_finished).
func (p *Plugin) handleCancel(w http.ResponseWriter, actor, id string) {
	rec, _, err := p.readCommand(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command store could not be read")
		return
	}
	if rec == nil || rec.Bot != actor {
		fail(w, http.StatusNotFound, "not_found", "command unknown or expired")
		return
	}
	outcome, rec := p.cancelCommand(id, actor)
	if rec == nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command could not be cancelled")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": id, "outcome": outcome, "state": rec.State})
}

func (p *Plugin) cancelCommand(id, actor string) (string, *commandRecord) {
	if _, err := p.settleWith(id, false); err != nil {
		return "", nil
	}
	outcome := "already_finished"
	now := p.clock().UnixMilli()
	rec, changed, err := p.updateCommand(id, func(r *commandRecord) bool {
		switch {
		case r.Bot != actor || r.terminal():
			outcome = "already_finished"
			return false
		case r.State == stateSent || r.State == stateHeld:
			r.State, r.Reason, r.Ended = stateCancelled, reasonCancelled, now
			outcome = "cancelled_before_run"
			return true
		case r.CancelRequested:
			outcome = "cancel_requested_running"
			return false
		default:
			r.CancelRequested = true
			outcome = "cancel_requested_running"
			return true
		}
	})
	if err != nil || rec == nil {
		return "", nil
	}
	if changed && rec.State == stateCancelled {
		p.ended(rec)
	} else if changed && rec.CancelRequested {
		p.API.PublishWebSocketEvent("cancel", map[string]any{"id": id}, &model.WebsocketBroadcast{UserId: rec.User})
		p.wake(id)
		p.cloudCancelRequested(rec)
	}
	return outcome, rec
}

// claim is an ack: the first device to ack a sent command within its ack window runs it. The same device may ack
// again (its retry); any other device, a late ack, or an ack of a cancelled command is refused and the device
// drops the command.
type claimAnswer struct {
	status      int
	code        string
	detail      string
	remainingMS int64
	cancel      bool
}

func (p *Plugin) claim(actor, id, device string, contract int, features []string) claimAnswer {
	rec, _, err := p.readCommand(id)
	if err != nil {
		return claimAnswer{status: http.StatusServiceUnavailable, code: "store_failed", detail: "the command store could not be read"}
	}
	if rec == nil || rec.User != actor {
		return claimAnswer{status: http.StatusNotFound, code: "not_found", detail: "command expired or unknown"}
	}
	now := p.clock().UnixMilli()
	var answer claimAnswer
	rec, changed, err := p.updateCommand(id, func(r *commandRecord) bool {
		switch r.State {
		case stateSent:
			if containsString(r.Released, device) {
				// Taken back from this device: another of the person's devices runs it (its own answer still counts).
				answer = claimAnswer{status: http.StatusConflict, code: "claimed_by_other_device", detail: "released to another device of this person"}
				return false
			}
			if ackClosed(r, now) {
				// Expiry is judged by the time of the ack.
				r.State, r.Reason, r.Ended = stateExpired, reasonNoAck, now
				if now >= r.Deadline {
					r.Reason = reasonTimeout
				} else if len(r.RefusedDevices) > 0 {
					r.Reason = reasonUnsupported
				}
				answer = claimAnswer{status: http.StatusConflict, code: "expired", detail: "the ack came after the bot stopped waiting for one"}
				return true
			}
			if code := cloudClaimRefusal(r, device); code != "" {
				answer = claimAnswer{status: http.StatusConflict, code: code, detail: "this command runs on another holder of its site"}
				return false
			}
			if lacksFeature(r.Action, features) || (r.Needs != "" && !hasFeature(features, r.Needs)) {
				// Left for another device of the person; noted so the record ends unsupported, not no_ack.
				answer = claimAnswer{status: http.StatusConflict, code: "unsupported", detail: "this device does not run " + r.Action}
				for _, d := range r.RefusedDevices {
					if d == device {
						return false
					}
				}
				if len(r.RefusedDevices) < 8 {
					r.RefusedDevices = append(r.RefusedDevices, device)
				}
				return true
			}
			r.State, r.Device, r.ClientContract, r.ClientFeatures = stateClaimed, device, contract, features
			r.Claimed, r.Progress, r.ProgressAt = now, "", 0
			answer = claimAnswer{status: http.StatusOK}
			return true
		case stateClaimed:
			if r.Device != device && releasable[r.Action] && routedDevice(device) && !containsString(r.Released, device) {
				// routed_elsewhere: the app forgets the id, so it takes the command if it is published again after a
				// release (routing.go); apps since the cloud hand-off (0.16.0) do.
				answer = claimAnswer{status: http.StatusConflict, code: "routed_elsewhere", detail: "another device of this person runs it; it comes again if that device does not"}
			} else if r.Device != device {
				answer = claimAnswer{status: http.StatusConflict, code: "claimed_by_other_device", detail: "another device of this person runs it"}
			} else if now >= r.Deadline {
				answer = claimAnswer{status: http.StatusConflict, code: "expired", detail: "the deadline has passed"}
			} else {
				answer = claimAnswer{status: http.StatusOK}
			}
			return false
		case stateHeld:
			answer = claimAnswer{status: http.StatusConflict, code: "routed_elsewhere", detail: "held while its site moves to or from the cloud browser"}
		case stateCancelled:
			answer = claimAnswer{status: http.StatusConflict, code: "cancelled", detail: "the bot cancelled it"}
		case stateDone:
			answer = claimAnswer{status: http.StatusConflict, code: "done", detail: "it already has a result"}
		default:
			answer = claimAnswer{status: http.StatusConflict, code: "expired", detail: "the bot stopped waiting"}
		}
		return false
	})
	if err != nil || rec == nil {
		return claimAnswer{status: http.StatusServiceUnavailable, code: "store_failed", detail: "the command could not be claimed"}
	}
	if changed {
		if rec.terminal() {
			p.ended(rec)
		} else {
			p.wake(id)
		}
	}
	if answer.status == http.StatusOK && rec.Action == "close" {
		if p.indexDeviceClose(rec, true) != nil {
			return claimAnswer{status: http.StatusServiceUnavailable, code: "store_failed", detail: "could not reserve the close"}
		}
		if p.refuseEarlyClose(rec) {
			return claimAnswer{status: http.StatusConflict, code: "done", detail: "the close is no longer current"}
		}
	}
	answer.remainingMS = max(0, rec.Deadline-now)
	answer.cancel = rec.CancelRequested
	return answer
}

// POST /v2/commands/{id}/ack {device_id, contract_version}: 200 {ok, remaining_ms} when this device runs it.
func (p *Plugin) handleAckV2(w http.ResponseWriter, r *http.Request, actor, id string) {
	var in struct {
		DeviceID        string   `json:"device_id"`
		ContractVersion int      `json:"contract_version"`
		Features        []string `json:"features"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !validID(in.DeviceID) {
		fail(w, http.StatusBadRequest, "bad_request", "device_id (8 to 64 letters, digits, - or _) is required")
		return
	}
	if in.ContractVersion < 2 {
		in.ContractVersion = 2
	}
	features := cleanFeatures(in.Features)
	p.holdForPreferred(r.Context(), actor, id, in.DeviceID) // the device the person uses claims first (routing.go)
	a := p.claim(actor, id, in.DeviceID, in.ContractVersion, features)
	if a.status != http.StatusOK {
		fail(w, a.status, a.code, a.detail)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": id, "remaining_ms": a.remainingMS, "cancel_requested": a.cancel})
}

// POST /v1/commands/{id}/ack: a v1 client claims for every v1 client of the person (they do not say who they
// are), so their first result still wins.
func (p *Plugin) handleAckV1(w http.ResponseWriter, actor, id string) {
	a := p.claim(actor, id, v1Device, 1, nil)
	if a.status != http.StatusOK {
		fail(w, http.StatusNotFound, "not_found", "command expired or unknown")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// POST /v2/commands/{id}/result?device_id= (and /v1/…/result): the claiming device's result, stored once. The same
// result again (the device retrying after a lost answer) is accepted; anything after the deadline is refused.
func (p *Plugin) handleResult(w http.ResponseWriter, r *http.Request, actor, id, device string, v1 bool) {
	rec, _, err := p.readCommand(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the command store could not be read")
		return
	}
	if rec == nil || rec.User != actor {
		fail(w, http.StatusNotFound, "not_found", "command expired, unknown or already answered")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxResultBytes))
	if err != nil {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", "result too large")
		return
	}
	var obj map[string]any
	if json.Unmarshal(body, &obj) != nil {
		fail(w, http.StatusBadRequest, "bad_request", "result must be a JSON object")
		return
	}
	if v1 && rec.State == stateSent {
		// A v1 client may answer without its ack having arrived first.
		p.claim(actor, id, v1Device, 1, nil)
	}
	if rec, err = p.settleWith(id, false); err != nil || rec == nil {
		fail(w, http.StatusNotFound, "not_found", "command expired or unknown")
		return
	}
	conflict := func(code, detail string) {
		if v1 {
			fail(w, http.StatusConflict, "already_answered", detail)
			return
		}
		fail(w, http.StatusConflict, code, detail)
	}
	if !v1 && rec.Device != device && containsString(rec.Released, device) {
		p.routeClearStall(actor, device) // it is there after all, only slow
	}
	if rec.Device != device && !v1 && p.takeBack(id, device) {
		// Released from this device, which answers after all: the first answer wins (routing.go).
		if rec, err = p.settleWith(id, false); err != nil || rec == nil {
			fail(w, http.StatusNotFound, "not_found", "command expired or unknown")
			return
		}
	}
	if rec.Device != device {
		conflict("claimed_by_other_device", "another device runs this command (or it was never claimed)")
		return
	}
	switch rec.State {
	case stateDone:
		if stored, _ := p.kvGet(resultKey(id)); string(stored) == string(body) {
			w.WriteHeader(http.StatusNoContent) // a retry of the answer already stored
			return
		}
		conflict("done", "another answer was stored first")
		return
	case stateExpired, stateCancelled:
		conflict(rec.State, "the bot stopped waiting for this command")
		return
	}
	if p.refuseEarlyClose(rec) {
		conflict("done", "the close is no longer current")
		return
	}
	// A hand-over the result starts (or a refusal that names one) exists before the bot can read the result.
	p.startHandOverFromResult(rec, obj)
	wrote, err := p.kvSet(resultKey(id), nil, body, resultTTL+time.Until(time.UnixMilli(rec.Deadline)))
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the result could not be stored")
		return
	}
	if wrote {
		p.afterResult(rec, body)
	}
	if rec, err = p.settleWith(id, false); err != nil || rec == nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the result could not be recorded")
		return
	}
	if !wrote {
		if stored, _ := p.kvGet(resultKey(id)); string(stored) != string(body) {
			conflict("done", "another answer was stored first")
			return
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

// afterResult: what a stored result causes once: the eval note, and a closed browser frees the chat's binding.
func (p *Plugin) afterResult(rec *commandRecord, body []byte) {
	// A return can start between the device result check and the result
	// CAS. A stale close must not unbind the chat or retire the new route.
	if code, _ := p.closeConflict(rec); code != "" {
		return
	}
	if rec.Action == "eval" && p.config().postEvalNotes() {
		if note := evalNote(rec.EvalLines, body, rec.Lang); note != "" {
			if _, err := p.createNote(rec.Bot, rec.Channel, rec.RootID, note); err != nil {
				p.API.LogWarn("relay browser: eval note not posted", "error", err.Error())
			}
		}
	}
	if rec.Action == "close" {
		var res struct {
			OK bool `json:"ok"`
		}
		if json.Unmarshal(body, &res) == nil && res.OK && !closeKeepsBinding(body) {
			p.unbind(rec.Bot, rec.Channel, rec.User)
		}
	}
	p.cloudAfterResult(rec, body)
	p.routeSawResult(rec, body)
}

// confirmArgs: whether a hand_over asks to allow one step (args.confirm with a title) and the conversation's
// language (args.lang, "ru" or "en"; anything else is ""). Without args.lang (a Hermes plugin before 0.26.0) a
// hand-over whose message to the person has Cyrillic letters is Russian (QA 2026-12-14).
func confirmArgs(action string, raw json.RawMessage) (bool, string) {
	var args struct {
		Confirm *struct {
			Title string `json:"title"`
		} `json:"confirm"`
		Lang    string          `json:"lang"`
		Message json.RawMessage `json:"message"`
	}
	if len(raw) == 0 || json.Unmarshal(raw, &args) != nil {
		return false, ""
	}
	lang := ""
	var message string
	_ = json.Unmarshal(args.Message, &message) // a message that is no string says nothing about the language
	if args.Lang == "ru" || args.Lang == "en" {
		lang = args.Lang
	} else if action == "hand_over" && hasCyrillic(message) {
		lang = "ru"
	}
	return action == "hand_over" && args.Confirm != nil && args.Confirm.Title != "", lang
}

func hasCyrillic(text string) bool {
	for _, r := range text {
		if r >= 0x0400 && r <= 0x04FF {
			return true
		}
	}
	return false
}
