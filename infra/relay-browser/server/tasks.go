package main

// Parallel tasks (docs/relay-agent-tasks.md, plugin 0.9.0): a command may name the task it belongs to, so a device
// that supports tasks runs a page and a queue per task. Everything here is additive to contract v2: a command
// without a task is the bot's default task, an old device ignores the field, and the bot learns what the device
// supports from the device's ack (client_features).

import (
	"encoding/json"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	// featureTasks: the device runs a page per task (its ack's features).
	featureTasks = "tasks"
	// maxTaskID, maxTaskTitle: a task id is 1–64 of [A-Za-z0-9._:-]; a title at most 40 characters on one line.
	maxTaskID    = 64
	maxTaskTitle = 40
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

// cleanTaskTitle: the title as the person may see it beside the bot's name and in hand-over notes: control and
// format characters (bidi overrides included) removed, whitespace collapsed to single spaces, at most 40 characters.
// A title is cleaned, never refused, so a long one cannot fail the bot's every command.
func cleanTaskTitle(title string) string {
	if !utf8.ValidString(title) {
		title = strings.ToValidUTF8(title, "")
	}
	var b strings.Builder
	for _, r := range title {
		switch {
		case unicode.IsSpace(r) || r == '\u2028' || r == '\u2029':
			b.WriteRune(' ')
		case unicode.IsControl(r) || unicode.Is(unicode.Cf, r):
		default:
			b.WriteRune(r)
		}
	}
	clean := strings.Join(strings.Fields(b.String()), " ")
	if utf8.RuneCountInString(clean) > maxTaskTitle {
		clean = strings.TrimSpace(string([]rune(clean)[:maxTaskTitle]))
	}
	return clean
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

// taskView adds what the bot learns about tasks to a command's view: the claiming device's features, and whether that
// device ignored the task (an older app, or its offscreen mode is off: every task runs in one page).
func taskView(body map[string]any, rec *commandRecord) {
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
			body["warning"] = "the person's Relay app runs every task in one page (an older app, or its offscreen mode is off): do not run two browser tasks at once for this person"
		}
	}
}

// closeKeepsBinding: a close result from a device that runs pages per task says how many pages this bot still has from
// the channel (channel_pages); the chat's binding stays while any do. An older device's close ends it, as before.
func closeKeepsBinding(body []byte) bool {
	var res struct {
		ChannelPages *int `json:"channel_pages"`
	}
	return json.Unmarshal(body, &res) == nil && res.ChannelPages != nil && *res.ChannelPages > 0
}

// noteProp marks the plugin's own notes.
const noteProp = "relay_browser_note"

// taskNote: the hand-over note's suffix naming the task, when it has a title.
func taskNote(title string) string {
	if title == "" {
		return ""
	}
	return " (" + title + ")"
}

// createNote posts one of the plugin's notes as the bot: in the conversation's thread when the command named one
// (root_id), and flat in the channel when Mattermost refuses the thread (the root was deleted, or is in another
// channel), so a note is never lost to a bad root.
// The note carries noteProp, so the Live Activity's post hook never takes it for the bot's answer.
func (p *Plugin) createNote(bot, channel, root, message string) (*model.Post, *model.AppError) {
	props := model.StringInterface{noteProp: true}
	post, err := p.API.CreatePost(&model.Post{UserId: bot, ChannelId: channel, RootId: root, Message: message, Props: props})
	if err != nil && root != "" {
		p.API.LogWarn("relay browser: note refused in its thread; posting it flat", "root_id", root, "error", err.Error())
		return p.API.CreatePost(&model.Post{UserId: bot, ChannelId: channel, Message: message, Props: model.StringInterface{noteProp: true}})
	}
	return post, err
}
