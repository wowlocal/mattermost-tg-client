package main

// Feedback records are private bookmarks for the Relay team. No post, transcript, log
// file, browser task, push notification, or call to the bot is created here.
import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"unicode/utf8"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	featureDialogFeedback = "dialog_feedback"
	dialogFeedbackPrefix  = "dialogfeedback:v1:"
	maxFeedbackComment    = 1000
)

// The request ID is a retry key only. Never persist arbitrary request fields.
type dialogFeedback struct {
	Kind       string `json:"kind"`
	ChannelID  string `json:"channel_id"`
	RootID     string `json:"root_id,omitempty"`
	Comment    string `json:"comment,omitempty"`
	Voice      string `json:"voice_m4a,omitempty"`
	VoiceMS    int64  `json:"voice_duration_ms,omitempty"`
	ReportedAt int64  `json:"reported_at"` // server time, milliseconds
}

func readDialogFeedback(w http.ResponseWriter, r *http.Request) (string, dialogFeedback, bool) {
	var report dialogFeedback
	b, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 720<<10))
	if err != nil || !utf8.Valid(b) {
		return "", report, false
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	first, err := dec.Token()
	if err != nil || first != json.Delim('{') {
		return "", report, false
	}
	fields := map[string]string{}
	for dec.More() {
		name, err := dec.Token()
		if err != nil {
			return "", report, false
		}
		key, ok := name.(string)
		if !ok || (key != "id" && key != "channel_id" && key != "root_id" && key != "comment" && key != "voice_m4a" && key != "kind") {
			return "", report, false
		}
		if _, duplicate := fields[key]; duplicate {
			return "", report, false
		}
		token, err := dec.Token()
		value, ok := token.(string)
		if err != nil || !ok {
			return "", report, false
		}
		fields[key] = value
	}
	if end, err := dec.Token(); err != nil || end != json.Delim('}') {
		return "", report, false
	}
	if _, err := dec.Token(); err != io.EOF {
		return "", report, false
	}
	report.Kind = fields["kind"]
	report.ChannelID = fields["channel_id"]
	report.RootID = fields["root_id"]
	report.Comment = strings.TrimSpace(fields["comment"])
	if audio, present := fields["voice_m4a"]; present {
		report.Voice = audio
		report.VoiceMS = feedbackVoiceDuration(audio)
		if report.VoiceMS == 0 || report.Comment != "" {
			return "", report, false
		}
	} else if len(b) > 16<<10 {
		return "", report, false
	}
	_, hasRoot := fields["root_id"]
	ok := (report.Kind == "problem" || report.Kind == "positive") && validID(fields["id"]) && model.IsValidId(report.ChannelID) && (!hasRoot || model.IsValidId(report.RootID)) &&
		cleanText(report.Comment) == "" && utf8.RuneCountInString(report.Comment) <= maxFeedbackComment
	return fields["id"], report, ok
}

// Identify the partner from the actual DM. A caller cannot nominate another
// user's channel, a human conversation or a post in a different thread.
func (p *Plugin) reportableDialog(actor string, report dialogFeedback) bool {
	if !p.isChannelMember(report.ChannelID, actor) {
		return false
	}
	ch, err := p.API.GetChannel(report.ChannelID)
	if err != nil || ch == nil || ch.DeleteAt != 0 || ch.Type != model.ChannelTypeDirect {
		return false
	}
	a, b, ok := strings.Cut(ch.Name, "__")
	if !ok || a == b || (a != actor && b != actor) {
		return false
	}
	peer := b
	if b == actor {
		peer = a
	}
	if !model.IsValidId(peer) || !p.isChannelMember(ch.Id, peer) {
		return false
	}
	user, err := p.API.GetUser(actor)
	if err != nil || user == nil || user.IsBot || user.DeleteAt != 0 {
		return false
	}
	agent, err := p.API.GetUser(peer)
	if err != nil || agent == nil || !agent.IsBot || agent.DeleteAt != 0 {
		return false
	}
	if report.RootID == "" {
		return true
	}
	post, err := p.API.GetPost(report.RootID)
	return err == nil && post != nil && post.DeleteAt == 0 && post.ChannelId == ch.Id && post.RootId == "" &&
		(post.UserId == actor || post.UserId == peer) && !strings.HasPrefix(post.Type, "system_")
}

// POST /v2/dialog-feedback. No HTTP read endpoint: triage uses the private
// operator query. Only an acknowledged write (or the same retry) is success.
func (p *Plugin) handleDialogFeedback(w http.ResponseWriter, r *http.Request, actor string) {
	id, report, ok := readDialogFeedback(w, r)
	if !ok {
		fail(w, http.StatusBadRequest, "bad_feedback", "a request ID, kind (problem or positive), a direct channel, an optional root and either up to 1000 characters or a short M4A voice comment are accepted")
		return
	}
	if !p.reportableDialog(actor, report) {
		fail(w, http.StatusForbidden, "not_allowed", "only your own direct conversation with an agent can be reported")
		return
	}
	key := dialogFeedbackPrefix + report.ChannelID + ":" + id
	existing, err := p.kvGet(key)
	if err == nil && existing == nil {
		if limited, _ := p.rateLimited(report.ChannelID, featureDialogFeedback); limited {
			fail(w, http.StatusTooManyRequests, "rate_limited", "try again in a minute")
			return
		}
		report.ReportedAt = p.clock().UnixMilli()
		value, _ := json.Marshal(report)
		var written bool
		written, err = p.kvSet(key, nil, value, 0)
		if err == nil && written {
			writeJSON(w, http.StatusCreated, map[string]any{"ok": true})
			return
		}
		if err == nil {
			existing, err = p.kvGet(key)
		}
	}
	var previous dialogFeedback
	if err != nil || len(existing) == 0 || json.Unmarshal(existing, &previous) != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "report storage unavailable")
		return
	}
	if previous.Kind != report.Kind || previous.ChannelID != report.ChannelID || previous.RootID != report.RootID || previous.Comment != report.Comment || previous.Voice != report.Voice {
		fail(w, http.StatusConflict, "id_in_use", "different report already exists")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
