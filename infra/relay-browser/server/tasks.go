package main

// Parallel tasks (docs/relay-agent-tasks.md, plugin 0.9.0): a command may name the task it belongs to, so a device
// that supports tasks runs a page and a queue per task. Everything here is additive to contract v2: a command
// without a task is the bot's default task, an old device ignores the field, and the bot learns what the device
// supports from the device's ack (client_features).

import (
	"encoding/json"
	"net/http"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	// featureTasks: the device runs a page per task (its ack), and this plugin forwards tasks (the command event).
	featureTasks = "tasks"
	// maxTaskID, maxTaskTitle: a task id is 1–64 of [A-Za-z0-9._:-]; a title at most 40 characters on one line.
	maxTaskID    = 64
	maxTaskTitle = 40
	// deviceFeaturesTTL: how long the features of a person's last acking device are kept (GET /v2/clients/{id}).
	deviceFeaturesTTL = 30 * 24 * time.Hour
	// maxClientFeatures: at most this many feature names from a device, each at most 32 of [a-z0-9_].
	maxClientFeatures = 16
)

// validTaskID: empty (the default task) or 1–64 letters, digits, '.', '_', ':' or '-'.
func validTaskID(id string) bool {
	if len(id) > maxTaskID {
		return false
	}
	for _, c := range id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '.' || c == '_' || c == ':' || c == '-') {
			return false
		}
	}
	return true
}

// validTaskTitle: at most 40 characters, valid UTF-8, one line, no control or format characters (it is shown to the
// person beside the bot's name, and posted in hand-over notes).
func validTaskTitle(title string) bool {
	if !utf8.ValidString(title) || utf8.RuneCountInString(title) > maxTaskTitle {
		return false
	}
	for _, r := range title {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) || r == ' ' || r == ' ' {
			return false
		}
	}
	return strings.TrimSpace(title) == title || title == ""
}

// cleanFeatures keeps a device's feature names that look like names (lower-case letters, digits, '_'), at most 16.
func cleanFeatures(in []string) []string {
	out := []string{}
	for _, f := range in {
		if len(out) == maxClientFeatures {
			break
		}
		if f == "" || len(f) > 32 {
			continue
		}
		ok := true
		for _, c := range f {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_') {
				ok = false
				break
			}
		}
		if ok {
			out = append(out, f)
		}
	}
	return out
}

func hasFeature(features []string, name string) bool {
	for _, f := range features {
		if f == name {
			return true
		}
	}
	return false
}

// deviceFeatures: the features of the device of a person that acked last (dev:<user>).
type deviceFeatures struct {
	Features []string `json:"features"`
	Seen     int64    `json:"seen_ms"`
}

func deviceKey(user string) string { return "dev:" + user }

func (p *Plugin) rememberDeviceFeatures(user string, features []string) {
	value, _ := json.Marshal(deviceFeatures{Features: features, Seen: p.clock().UnixMilli()})
	if _, appErr := p.API.KVSetWithOptions(deviceKey(user), value, model.PluginKVSetOptions{ExpireInSeconds: int64(deviceFeaturesTTL / time.Second)}); appErr != nil {
		p.API.LogWarn("relay browser: device features not stored", "error", appErr.Error())
	}
}

// GET /v2/clients/{user_id} (a bot): what the person's Relay app supports, from the device that acked last:
// {"features": [...], "seen_ms"}; {"features": []} before any ack of a device that says.
func (p *Plugin) handleGetClient(w http.ResponseWriter, actor, user string) {
	caller, err := p.API.GetUser(actor)
	if err != nil || caller == nil || caller.DeleteAt != 0 || (!caller.IsBot && !p.config().AllowHumanCallers) {
		fail(w, http.StatusForbidden, "forbidden", "only bot accounts can ask")
		return
	}
	if !model.IsValidId(user) {
		fail(w, http.StatusBadRequest, "bad_request", "a user id is required")
		return
	}
	raw, kvErr := p.kvGet(deviceKey(user))
	if kvErr != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the store could not be read")
		return
	}
	var d deviceFeatures
	if raw == nil || json.Unmarshal(raw, &d) != nil || d.Features == nil {
		d = deviceFeatures{Features: []string{}}
	}
	writeJSON(w, http.StatusOK, d)
}

// taskView adds what the bot learns about tasks to a command's view: the task, the claiming device's features, and
// whether that device ignored the task (an older app runs every task in one page).
func taskView(body map[string]any, rec *commandRecord) {
	if rec.Task != "" {
		body["task"] = rec.Task
	}
	if rec.Device == "" {
		return
	}
	features := rec.ClientFeatures
	if features == nil {
		features = []string{}
	}
	body["client_features"] = features
	if rec.Task != "" && !hasFeature(features, featureTasks) {
		body["task_ignored"] = true
		if _, set := body["warning"]; !set {
			body["warning"] = "the person's Relay app runs every task in one page (an older app): do not run two browser tasks at once for this person"
		}
	}
}

// taskNote: the hand-over note's suffix naming the task, when it has a title.
func taskNote(title string) string {
	if title == "" {
		return ""
	}
	return " (" + title + ")"
}
