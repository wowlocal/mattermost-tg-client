package main

// Hand-overs and the chat's browser session (docs/relay-agent-browser.md, "Hand-over (non-blocking)").
//
// A hand-over is the person holding the page for the bot: the bot's hand_over command (kind hand_over), or a Take
// over during which the device refused one of the bot's commands with person_in_control (kind take_over). Its
// record (ho:<id>) is created from the device's result, before the bot can read that result, and lives a day:
//
//	active ──▶ done | declined | stopped | browser_closed | app_lost
//
// The device ends it (Done, Give back, I can't, Stop, a closed browser, or its next launch); the plugin then posts a note as
// the bot ("Carol gave the page back") and wakes the bot's watcher (GET /v2/handovers/{id}?wait=), which tells the
// agent to carry on. A Take over during which no command was refused has no record, so its Give back says nothing.

import (
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	handOverTTL = 24 * time.Hour
	// bindingTTL: a chat's browser session stays with its person this long after the bot's last command.
	bindingTTL = 30 * time.Minute

	handOverActive = "active"
	kindHandOver   = "hand_over"
	kindTakeOver   = "take_over"
)

var handOverEnds = map[string]string{
	"done": "%s gave the page back",
	// "I can't" on the request card (docs/relay-agent-offscreen.md, plugin 0.8.2): the person could not do what the
	// bot asked. Devices show it only when the command event's features say this plugin knows it.
	"declined":       "%s couldn't do it and gave the page back",
	"stopped":        "%s stopped the agent",
	"browser_closed": "%s closed the browser",
	"app_lost":       "%s's Relay app closed before they gave the page back",
}

// The end notice of a confirmation (client_browser_confirm: a hand_over with args.confirm, plugin 0.16.7), in the
// conversation's language: «Разрешить один раз» ends it done, «Отклонить» declined. Other ends read as above.
var confirmEnds = map[string]map[string]string{
	"ru": {"done": "%s разрешает это один раз", "declined": "%s отклоняет"},
	"en": {"done": "%s allowed it once", "declined": "%s declined"},
}

// handOverEndsRu: the same notes in a Russian conversation (QA 2026-12-14: "Bob gave the page back" in a Russian chat).
// Present tense, as confirmEnds, so the person's name needs no gendered verb.
var handOverEndsRu = map[string]string{
	"done":           "%s возвращает страницу",
	"declined":       "%s: не получилось, страница возвращена",
	"stopped":        "%s останавливает агента",
	"browser_closed": "%s закрывает браузер",
	"app_lost":       "%s: Relay закрылся до того, как страница вернулась",
}

// endNotice: the note posted when a hand-over ends, in the conversation's language (h.Lang, from the command).
func endNotice(h *handOverRecord) string {
	lang := h.Lang
	if lang == "" {
		lang = "en"
	}
	if h.Confirm {
		if text, ok := confirmEnds[lang][h.State]; ok {
			return text
		}
	}
	if lang == "ru" {
		if text, ok := handOverEndsRu[h.State]; ok {
			return text
		}
	}
	return handOverEnds[h.State]
}

type handOverRecord struct {
	ReturnReview bool   `json:"supports_return_review,omitempty"`
	OpenedDevice string `json:"opened_device,omitempty"`
	LocalDevice  string `json:"local_device,omitempty"`
	// Nonempty while a phone is returning a page. An absent page report, disconnection
	// or a failed worker must not be interpreted as the user giving control back.
	ReturnDevice string `json:"return_device,omitempty"`
	ReturnSite   string `json:"return_site,omitempty"`
	ID           string `json:"id"`
	State        string `json:"state"`
	Kind         string `json:"kind"`
	Bot          string `json:"bot"`
	User         string `json:"user"`
	Channel      string `json:"channel"`
	Started      int64  `json:"started"`
	Ended        int64  `json:"ended,omitempty"`
	// TaskTitle, RootID: the title of the task whose page the person has, and the thread its note goes to (plugin
	// 0.9.0); empty for the default task, or a hand-over ended before its record existed.
	TaskTitle string `json:"task_title,omitempty"`
	RootID    string `json:"root_id,omitempty"`
	// Task: the bot's task (plugin 0.17.0, the Live Activity's task key).
	Task string `json:"task,omitempty"`
	// Confirm, Lang: the hand-over asks to allow one step, and the conversation's language (from the command).
	Confirm     bool   `json:"confirm,omitempty"`
	Lang        string `json:"lang,omitempty"`
	ChoiceSite  string `json:"choice_site,omitempty"`
	ChoiceEpoch int64  `json:"choice_epoch,omitempty"`
	// Auto (cloud-first, plugin 0.22.0): the device ended it without the person's tap: "done_url" (the page reached
	// the address the bot gave) or "agent" (the bot's take_back).
	Auto string `json:"auto,omitempty"`
	// RunsOn: where the task's page runs once the hand-over ended (cloud while its site's route holds it there).
	RunsOn string `json:"runs_on,omitempty"`
}

func handOverKey(id string) string { return "ho:" + id }

func (p *Plugin) readHandOver(id string) (*handOverRecord, []byte, error) {
	raw, err := p.kvGet(handOverKey(id))
	if err != nil || raw == nil {
		return nil, nil, err
	}
	var h handOverRecord
	if err := json.Unmarshal(raw, &h); err != nil {
		return nil, nil, err
	}
	return &h, raw, nil
}

// startHandOverFromResult creates the hand-over a result names: an accepted hand_over (its id is the command's), a
// command refused with person_in_control while the person had the page (handover_id names that time), or a command
// the person took the page over during (taken_over, kind take_over): the bot ends its turn on that result and may
// send nothing that could be refused, so Give back must still find a record to end and tell it.
func (p *Plugin) startHandOverFromResult(rec *commandRecord, result map[string]any) {
	id, _ := result["handover_id"].(string)
	if !validID(id) {
		return
	}
	ok, _ := result["ok"].(bool)
	code, _ := result["error"].(string)
	kind, _ := result["handover_kind"].(string)
	switch {
	case rec.Action == "hand_over" && ok && id == rec.ID:
		kind = kindHandOver
	case rec.Action == "phone_hand_over" && ok && id == rec.ID:
		// Phone control (docs/relay-agent-phone.md, plugin 0.24.0): the person acts in another app, the Done on the
		// notification ends it like Done on a page.
		kind = kindHandOver
	case code == "person_in_control":
		if kind != kindHandOver {
			kind = kindTakeOver
		}
	case result["taken_over"] == true && kind == kindTakeOver:
	case code == "needs_person" && kind == "passkey" && isCloudDevice(rec.Device):
		// a cloud page asked for a passkey: the service gives the site back, the person confirms on the phone
		kind = kindHandOver
	default:
		return
	}
	h := handOverRecord{ID: id, State: handOverActive, Kind: kind, Bot: rec.Bot, User: rec.User, Channel: rec.Channel,
		Started: p.clock().UnixMilli(), TaskTitle: rec.TaskTitle, RootID: rec.RootID, Task: rec.Task,
		Confirm: rec.Confirm && kind == kindHandOver && rec.Action == "hand_over", Lang: rec.Lang,
		ReturnReview: rec.ReturnReview && id == rec.ID && ok}
	if liveChoice(rec, result) != nil {
		h.ChoiceSite, h.ChoiceEpoch = rec.Site, rec.RouteEpoch
	}
	value, _ := json.Marshal(h)
	if _, err := p.kvSet(handOverKey(id), nil, value, handOverTTL); err != nil {
		p.API.LogWarn("relay browser: hand-over not stored", "id", id, "error", err.Error())
	}
	p.noteTaskHandOver(&h) // cloud-first: the task's commands wait for its end (cloud_first.go)
	p.appTaskHandOver(&h, result)
}

// Return problems are nonterminal. Expose a small, fixed vocabulary only to
// the bot polling this exact wait. Never pass the page, receipt, site text
// or raw worker error through to an agent as an instruction.
func (p *Plugin) returnIssue(h *handOverRecord, after int64) (string, int64) {
	if h.State != handOverActive || h.ReturnSite == "" || h.ReturnDevice == "" || h.ChoiceSite != "" {
		return "", 0
	}
	rt, _, err := p.readRoute(h.User, h.ReturnSite)
	if err != nil || rt == nil || !rt.RequireCloud || rt.Origin != reasonReturn || rt.State != routePhone ||
		rt.ReturnWait != h.ID || rt.PhoneDevice != h.ReturnDevice || rt.Device != h.ReturnDevice ||
		rt.ReturnSnapshot == "" || rt.Failed == "" || rt.Epoch <= after {
		return "", 0
	}
	switch rt.Failed {
	case "login_required", "refused":
		return rt.Failed, rt.Epoch
	default:
		return "unavailable", rt.Epoch
	}
}

// GET /v2/handovers/{id}?wait= (the bot): the hand-over's state, waiting up to ?wait= (at most 20 s) for it to end.
func (p *Plugin) handleGetHandOver(w http.ResponseWriter, r *http.Request, actor, id string) {
	end := time.Now().Add(p.waitParam(r, 0))
	after, parseErr := strconv.ParseInt(r.URL.Query().Get("after_return_epoch"), 10, 64)
	for {
		woken := p.waker(handOverKey(id))
		h, _, err := p.readHandOver(id)
		if err != nil {
			fail(w, http.StatusServiceUnavailable, "store_failed", "the hand-over store could not be read")
			return
		}
		if h == nil || h.Bot != actor {
			fail(w, http.StatusNotFound, "not_found", "hand-over unknown or expired")
			return
		}
		if parseErr == nil && after >= 0 {
			if issue, epoch := p.returnIssue(h, after); issue != "" {
				writeJSON(w, http.StatusAccepted, struct {
					*handOverRecord
					Issue string `json:"return_issue"`
					Epoch int64  `json:"return_epoch"`
				}{h, issue, epoch})
				return
			}
		}
		left := time.Until(end)
		if h.State != handOverActive || left <= 0 {
			status := http.StatusOK
			if h.State == handOverActive {
				status = http.StatusAccepted
			} else {
				h.RunsOn = p.taskRunsOn(h.User, h.Bot, h.Task)
			}
			writeJSON(w, status, h)
			return
		}
		timer := time.NewTimer(min(left, p.pollEvery()))
		select {
		case <-woken:
		case <-timer.C:
		case <-r.Context().Done():
			timer.Stop()
			return
		}
		timer.Stop()
	}
}

// POST /v2/handovers/{id}/end {state, kind, bot_user_id, channel_id} (the person's device): ends the hand-over and
// posts the note. A hand-over the plugin has not seen yet (its result is still on the way) is recorded as ended.
func (p *Plugin) handleEndHandOver(w http.ResponseWriter, r *http.Request, actor, id string) {
	var in struct {
		Task      string `json:"task"`
		LocalOnly bool   `json:"local_only"`
		State     string `json:"state"`
		Kind      string `json:"kind"`
		DeviceID  string `json:"device_id"`
		BotUserID string `json:"bot_user_id"`
		ChannelID string `json:"channel_id"`
		Auto      string `json:"auto"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !validID(id) {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	if in.LocalOnly && (!routedDevice(in.DeviceID) || !validTaskID(in.Task) || in.Auto != "" ||
		(in.State != "done" && in.State != "declined")) {
		fail(w, http.StatusBadRequest, "bad_request", "invalid local hand-over")
		return
	}
	if _, known := handOverEnds[in.State]; !known {
		fail(w, http.StatusBadRequest, "bad_request", "state is one of done, declined, stopped, browser_closed, app_lost")
		return
	}
	now := p.clock().UnixMilli()
	for range 20 {
		h, raw, err := p.readHandOver(id)
		if err != nil {
			fail(w, http.StatusServiceUnavailable, "store_failed", "the hand-over store could not be read")
			return
		}
		if h == nil {
			if !model.IsValidId(in.BotUserID) || !model.IsValidId(in.ChannelID) {
				fail(w, http.StatusNotFound, "not_found", "hand-over unknown; bot_user_id and channel_id are needed to record it")
				return
			}
			if !p.membersOf(in.ChannelID, in.BotUserID, actor) {
				fail(w, http.StatusForbidden, "forbidden", "the person and the bot must both be members of channel_id")
				return
			}
			kind := in.Kind
			if kind != kindHandOver {
				kind = kindTakeOver
			}
			if in.LocalOnly {
				t := p.readCloudTask(actor, in.BotUserID, in.Task)
				if in.Kind != kindTakeOver || !strings.HasPrefix(id, "pc-") || t == nil || t.Channel != in.ChannelID || t.Site == "" {
					fail(w, http.StatusConflict, "unknown_task", "this wait is not associated with a local page")
					return
				}
			}
			h = &handOverRecord{ID: id, Kind: kind, Bot: in.BotUserID, User: actor, Channel: in.ChannelID, Started: now, Task: in.Task}
		} else if h.User != actor {
			fail(w, http.StatusNotFound, "not_found", "hand-over unknown or expired")
			return
		} else if in.LocalOnly && (h.Bot != in.BotUserID || h.Channel != in.ChannelID || h.Task != in.Task || h.Kind != in.Kind || h.ChoiceSite != "") {
			fail(w, http.StatusConflict, "wrong_task", "a different hand-over is in progress")
			return
		} else if h.State != handOverActive {
			if in.LocalOnly && (h.State != in.State || h.LocalDevice != in.DeviceID || p.localOwner(actor, h.Bot, h.Task) != in.DeviceID) {
				fail(w, http.StatusConflict, "wrong_device", "this wait is no longer active on this device")
				return
			}
			writeJSON(w, http.StatusOK, h)
			return
		}
		if (h.ReturnDevice != "" && h.ReturnDevice != in.DeviceID) || (h.OpenedDevice != "" && h.OpenedDevice != in.DeviceID) {
			fail(w, http.StatusConflict, "wrong_device", "only the device holding this page may settle this wait")
			return
		}
		if h.ChoiceSite != "" && (in.Auto != "" || (in.State == "done" && !p.choiceCurrent(h))) {
			fail(w, http.StatusConflict, "choice_expired", "the cloud page no longer holds this choice")
			return
		}
		h.State, h.Ended = in.State, now
		if (in.LocalOnly || raw != nil) && (h.State == "done" || h.State == "declined") && !p.keepLocalAfterWait(h, in.DeviceID, in.LocalOnly) {
			fail(w, http.StatusConflict, "wrong_device", "only the page owner can resume this task")
			return
		}
		if in.Auto == "done_url" || in.Auto == "agent" {
			h.Auto = in.Auto
		}
		value, _ := json.Marshal(h)
		ok, err := p.kvSet(handOverKey(id), raw, value, handOverTTL)
		if err != nil {
			p.reconcileLocalChoice(h)
			fail(w, http.StatusServiceUnavailable, "store_failed", "the hand-over could not be stored")
			return
		}
		if !ok {
			p.reconcileLocalChoice(h)
			continue
		}
		if h.ReturnDevice != "" && (h.State == "stopped" || h.State == "browser_closed") {
			if rt, _, _ := p.readRoute(h.User, h.ReturnSite); rt != nil && rt.ReturnWait == h.ID && rt.taskIndex(h.Bot, h.Task) >= 0 {
				p.endCloudTask(h.User, h.Bot, h.Task, "stopped")
			}
		}
		note := p.personName(actor)
		if _, err := p.createNote(h.Bot, h.Channel, h.RootID, sprintf(endNotice(h), note)+taskNote(h.TaskTitle)); err != nil {
			p.API.LogWarn("relay browser: hand-over note not posted", "error", err.Error())
		}
		p.wake(handOverKey(id))
		p.noteTaskHandOver(h)
		p.liveHandOverEnded(h)
		p.appTaskHandOver(h, nil)
		p.clearRouteHandOver(actor, id)
		if (h.State == "app_lost" || h.State == "browser_closed") && h.Task != "" && p.cloudPersonFor(actor).cloudFirst() {
			// The page is gone from the phone: the task's next command starts it in the cloud again.
			p.markTaskOnPhone(actor, h.Bot, h.Task, false)
		}
		writeJSON(w, http.StatusOK, h)
		return
	}
	fail(w, http.StatusServiceUnavailable, "store_failed", "the hand-over kept changing")
}

// taskRunsOn: "cloud" when the task is on a route the cloud holds (or is taking), "phone" when the person's cloud
// browser is on and it is not, "" without the cloud browser.
func (p *Plugin) taskRunsOn(user, bot, task string) string {
	cp := p.cloudPersonFor(user)
	if !cp.active() {
		return ""
	}
	if t := p.readCloudTask(user, bot, task); t != nil && t.Site != "" {
		if rt, _, _ := p.readRoute(user, t.Site); rt != nil && rt.held() && rt.taskIndex(bot, task) >= 0 {
			return routeCloud
		}
	}
	return routePhone
}

func (p *Plugin) membersOf(channelID string, users ...string) bool {
	for _, uid := range users {
		if m, err := p.API.GetChannelMember(channelID, uid); err != nil || m == nil {
			return false
		}
	}
	return true
}

// The chat's browser session: a bot drives one person's browser per channel at a time.

type binding struct {
	User  string `json:"user"`
	Since int64  `json:"since"`
}

func bindKey(bot, channel string) string { return "bind:" + bot + ":" + channel }

// boundPerson is the person whose browser the bot drives from this channel, or "" when none.
func (p *Plugin) boundPerson(bot, channel string) string {
	raw, err := p.kvGet(bindKey(bot, channel))
	if err != nil || raw == nil {
		return ""
	}
	var b binding
	if json.Unmarshal(raw, &b) != nil {
		return ""
	}
	return b.User
}

// bind (re)starts the session's binding for bindingTTL.
func (p *Plugin) bind(bot, channel, user string) {
	value, _ := json.Marshal(binding{User: user, Since: p.clock().UnixMilli()})
	if _, appErr := p.API.KVSetWithOptions(bindKey(bot, channel), value, model.PluginKVSetOptions{ExpireInSeconds: int64(bindingTTL / time.Second)}); appErr != nil {
		p.API.LogWarn("relay browser: binding not stored", "error", appErr.Error())
	}
}

// unbind ends the session (its browser closed), when it is still that person's.
func (p *Plugin) unbind(bot, channel, user string) {
	if p.boundPerson(bot, channel) == user {
		_ = p.API.KVDelete(bindKey(bot, channel))
	}
}
