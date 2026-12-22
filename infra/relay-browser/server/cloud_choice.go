package main

import (
	"encoding/json"
	"strings"
	"unicode"
)

// A choose confirmation has only two possible answers. No text, coordinates,
// cookies or credentials are sent from the phone to the browser. The URL and
// the holder stay put until the bot reads the explicit decision.
const featureCloudChoice = "cloud_choice"

func (p *Plugin) hasChoiceDevice(user string) bool {
	now := p.clock().UnixMilli()
	for _, report := range p.readPhoneReports(user) {
		if report.CloudFirst && report.CloudChoice && now-report.FeaturesAt < deviceFeaturesFresh.Milliseconds() {
			return true
		}
	}
	return false
}

// Never truncate a choice into a different request for permission. Keep the
// normal hand-over for unsupported input, page actions and other confirmations.
func choiceText(args map[string]any) string {
	if args["done_url"] != nil && args["done_url"] != "" {
		return ""
	}
	c, _ := args["confirm"].(map[string]any)
	if c["kind"] != "choose" {
		return ""
	}
	clean := func(value any, limit int) (string, bool) {
		if value == nil {
			return "", true
		}
		text, ok := value.(string)
		if !ok || len([]rune(text)) > limit {
			return "", false
		}
		for _, r := range text {
			if unicode.Is(unicode.Cf, r) || (unicode.IsControl(r) && !unicode.IsSpace(r)) {
				return "", false
			}
		}
		return strings.Join(strings.Fields(text), " "), true
	}
	title, ok := clean(c["title"], 120)
	if !ok || title == "" {
		return ""
	}
	lines := []string{title}
	if c["rows"] != nil {
		rows, ok := c["rows"].([]any)
		if !ok || len(rows) > 6 {
			return ""
		}
		for _, item := range rows {
			row, ok := item.(map[string]any)
			if !ok {
				return ""
			}
			label, ok := clean(row["label"], 40)
			value, valid := clean(row["value"], 80)
			if !ok || !valid || value == "" {
				return ""
			}
			if label != "" {
				value = label + " — " + value
			}
			lines = append(lines, value)
		}
	}
	effect, ok := clean(c["effect"], 300)
	if !ok {
		return ""
	}
	if effect != "" {
		lines = append(lines, effect)
	}
	return strings.Join(lines, "\n")
}

// Service acknowledgement is required. With an older service the task still
// returns to a WebView, so the existing card is the only one presented.
func liveChoice(rec *commandRecord, result map[string]any) *routeHandover {
	if !rec.Confirm || !isCloudDevice(rec.Device) || rec.Action != "hand_over" ||
		result["ok"] != true || result["handover_id"] != rec.ID || result["cloud_choice"] != true ||
		result["handover_kind"] != kindHandOver || rec.RouteEpoch == 0 {
		return nil
	}
	event := eventFor(rec)
	if event["cloud_choice"] != true {
		return nil
	}
	text := choiceText(commandArgs(json.RawMessage(stringArg(rec.Event, "args"))))
	if text == "" {
		return nil
	}
	return &routeHandover{ID: rec.ID, Message: text}
}

func (p *Plugin) choiceCurrent(h *handOverRecord) bool {
	r, _, err := p.readRoute(h.User, h.ChoiceSite)
	if err != nil || r == nil || r.State != routeCloud || r.Epoch != h.ChoiceEpoch {
		return false
	}
	i := r.taskIndex(h.Bot, h.Task)
	return i >= 0 && r.Tasks[i].Choice != nil && r.Tasks[i].Choice.ID == h.ID
}

// A bot may withdraw its request, never approve it on the person's behalf.
func (p *Plugin) waitingForChoice(rec *commandRecord) bool {
	if rec.Action == "close" || rec.Action == "status" || (cloudPhoneOnly[rec.Action] && rec.Action != "take_back") ||
		strings.HasPrefix(rec.Action, "relay_app_") || isAgentControl(rec.Action) {
		return false
	}
	h := p.activeTaskHandOver(rec.User, rec.Bot, rec.Task)
	if h == nil || h.ChoiceSite == "" {
		return false
	}
	if rec.Action == "take_back" {
		ended := p.endSpecificHandOver(h, "declined", "agent")
		if ended != nil && ended.State != handOverActive {
			rec.cloudOK = map[string]any{"ok": true, "runs_on": routeCloud, "moved": false, "handover_ended": true,
				"outcome": "the request ended without a new approval; check its final answer before continuing"}
			return true
		}
	}
	rec.cloudOK = map[string]any{"ok": false, "error": "person_in_control", "runs_on": routeCloud,
		"handover_id": h.ID, "handover_kind": kindHandOver, "outcome": "the person is considering your choice; wait for their answer"}
	return true
}
