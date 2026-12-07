package main

// Forwarding as Telegram does it (docs/relay-forward-copy.md). Mattermost's own Forward (the web app's, which Relay
// used alone until plugin 0.16.1) posts the forwarded post's permalink, so a person who can't read the source channel
// (a DM, a group message or a private channel they're not in) gets a link they can't open. Relay instead posts a copy
// as the person forwarding: its text, its files and a relay_forward prop naming the original author, which Relay draws
// as "Forwarded from <author>" (other clients show the text and files as an ordinary post).
//
// The device creates that post itself with POST /api/v4/posts (so Mattermost's own pending_post_id dedupe, WebSocket
// echo, metadata, unread state and notifications are the usual ones). What it can't do alone is attach the files
// without uploading them again (a 47 MB APK) or for a post it can read but its reader can't: this route copies them.
//
//	user POST /v2/forward {post_id, target_channel_id, file_ids?}
//	     200 {source_post_id, files: [FileInfo of each copy, in file_ids order], file_id_map: {source: copy},
//	          relay_forward: {...}, message, props: {relay_voice | relay_round_video | relay_videos remapped}}
//	     400 bad_request | bad_files · 403 cannot_post | cannot_upload | archived | files_disabled
//	     404 source_not_found (unknown, deleted, not a user post or not readable: one answer) | no_channel
//	     404 file_gone (a file row of the post is gone) · 404 forward_disabled · 429 rate_limited {retry_after}
//	     500 copy_failed
//
// file_ids: the files of the post to copy (a Telegram album part is one of them); absent means all; empty copies none
// (a text forward still gets its relay_forward). The copies are FileInfo rows over the same stored objects
// (CopyFileInfos: no bytes move), unattached and created by the caller, as POST /posts requires. The caller must be able
// to read the source (Mattermost's GET /posts/{id} rule) and to post (with files: upload) in the target. A post that is
// only Mattermost's forward of another (its permalink) stands for that post, so a forward of it carries the content.

import (
	"encoding/json"
	"fmt"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	featureForwardCopy = "forward_copy"
	forwardPropsKey    = "relay_forward"
	// forwardsPerMinute: forward copies one person may make in a rolling minute. No bytes move, so there is no size cap
	// beyond the server's own when the files were uploaded; this only bounds rows (a 100-message forward takes two
	// minutes, and a device retries a 429 after retry_after).
	forwardsPerMinute = 120
	maxForwardName    = 128
	// maxForwardFiles: Mattermost's files per post.
	maxForwardFiles = 10
)

// forwardMediaProps: Relay's media markers, which describe the files (relay_voice and relay_round_video as they are,
// relay_videos keyed by file id: remapped to the copies). Nothing else of the source's props is copied (bot attachments,
// widgets, browsing context and the like belong to the original).
var forwardMediaProps = []string{"relay_voice", "relay_round_video"}

const forwardVideosProp = "relay_videos"

// plainPermalink: a message that is only a permalink (Mattermost's forward without a comment).
var plainPermalink = regexp.MustCompile(`^https?://\S+/pl/([a-z0-9]{26})/?$`)

type forwardInput struct {
	PostID          string    `json:"post_id"`
	TargetChannelID string    `json:"target_channel_id"`
	FileIDs         *[]string `json:"file_ids"`
}

// forwardState: the per-person rate window.
type forwardState struct {
	mu     sync.Mutex
	recent map[string][]time.Time
}

// take records one forward for user at now, or says how long until one fits in the window.
func (s *forwardState) take(user string, now time.Time) (bool, time.Duration) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.recent == nil {
		s.recent = map[string][]time.Time{}
	}
	cut := now.Add(-time.Minute)
	kept := s.recent[user][:0]
	for _, t := range s.recent[user] {
		if t.After(cut) {
			kept = append(kept, t)
		}
	}
	if len(kept) >= forwardsPerMinute {
		s.recent[user] = kept
		return false, kept[0].Sub(cut) + time.Second
	}
	s.recent[user] = append(kept, now)
	// People who went quiet leave the map (every entry of theirs is older than the window).
	for u, times := range s.recent {
		if len(times) == 0 || !times[len(times)-1].After(cut) {
			delete(s.recent, u)
		}
	}
	return true, 0
}

func (c configuration) forwardCopyEnabled() bool {
	return c.ForwardCopyEnabled == nil || *c.ForwardCopyEnabled
}

// withForwardFeature: /v2/config's features plus forward_copy while the route is on.
func (p *Plugin) withForwardFeature(features []string) []string {
	if !p.config().forwardCopyEnabled() {
		return features
	}
	return append(append([]string(nil), features...), featureForwardCopy)
}

// canReadChannel: Mattermost's rule for reading a channel's posts (GetPostIfAuthorized): read_channel_content on the
// channel, or, for a public channel without compliance mode, read_public_channel on its team.
func (p *Plugin) canReadChannel(user string, ch *model.Channel) bool {
	if p.API.HasPermissionToChannel(user, ch.Id, model.PermissionReadChannelContent) {
		return true
	}
	if ch.Type != model.ChannelTypeOpen || ch.TeamId == "" {
		return false
	}
	if cfg := p.API.GetConfig(); cfg != nil && cfg.ComplianceSettings.Enable != nil && *cfg.ComplianceSettings.Enable {
		return false
	}
	return p.API.HasPermissionToTeam(user, ch.TeamId, model.PermissionReadPublicChannel)
}

// readablePost: a live user post (type "") the caller can read, or nil (one answer for unknown, deleted and unreadable).
func (p *Plugin) readablePost(user, id string) *model.Post {
	post, appErr := p.API.GetPost(id)
	if appErr != nil || post == nil || post.DeleteAt != 0 || post.Type != "" {
		return nil
	}
	ch, appErr := p.API.GetChannel(post.ChannelId)
	if appErr != nil || ch == nil || !p.canReadChannel(user, ch) {
		return nil
	}
	return post
}

func (p *Plugin) serveForward(w http.ResponseWriter, r *http.Request, actor string) {
	if r.Method != http.MethodPost {
		fail(w, http.StatusNotFound, "not_found", "unknown route")
		return
	}
	if !p.config().forwardCopyEnabled() {
		fail(w, http.StatusNotFound, "forward_disabled", "forwarding with copies is off on this server")
		return
	}
	var in forwardInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON body is required")
		return
	}
	if !model.IsValidId(in.PostID) || !model.IsValidId(in.TargetChannelID) {
		fail(w, http.StatusBadRequest, "bad_request", "post_id and target_channel_id are required")
		return
	}
	if in.FileIDs != nil && len(*in.FileIDs) > maxForwardFiles {
		fail(w, http.StatusBadRequest, "bad_request", fmt.Sprintf("file_ids: at most %d", maxForwardFiles))
		return
	}

	// The target: a live channel the caller may post in.
	target, appErr := p.API.GetChannel(in.TargetChannelID)
	if appErr != nil || target == nil {
		fail(w, http.StatusNotFound, "no_channel", "target channel not found")
		return
	}
	if target.DeleteAt != 0 {
		fail(w, http.StatusForbidden, "archived", "the target channel is archived")
		return
	}
	if !p.API.HasPermissionToChannel(actor, target.Id, model.PermissionCreatePost) {
		fail(w, http.StatusForbidden, "cannot_post", "you can't post in the target channel")
		return
	}

	// The source, readable by the caller; Mattermost's forward of another post stands for that post.
	src := p.readablePost(actor, in.PostID)
	if src == nil {
		fail(w, http.StatusNotFound, "source_not_found", "post not found or not readable")
		return
	}
	if m := plainPermalink.FindStringSubmatch(strings.TrimSpace(src.Message)); m != nil && len(src.FileIds) == 0 {
		if inner := p.readablePost(actor, m[1]); inner != nil {
			src = inner
		}
	}

	// The files: the post's (all, or the ones asked for).
	files := []string(src.FileIds)
	if in.FileIDs != nil {
		own := map[string]bool{}
		for _, id := range src.FileIds {
			own[id] = true
		}
		seen := map[string]bool{}
		files = nil
		for _, id := range *in.FileIDs {
			if !own[id] || seen[id] {
				fail(w, http.StatusBadRequest, "bad_files", "file_ids: distinct files of the post")
				return
			}
			seen[id] = true
			files = append(files, id)
		}
	}
	if len(files) > 0 {
		if cfg := p.API.GetConfig(); cfg != nil && cfg.FileSettings.EnableFileAttachments != nil && !*cfg.FileSettings.EnableFileAttachments {
			fail(w, http.StatusForbidden, "files_disabled", "file attachments are off on this server")
			return
		}
		if !p.API.HasPermissionToChannel(actor, target.Id, model.PermissionUploadFile) {
			fail(w, http.StatusForbidden, "cannot_upload", "you can't post files in the target channel")
			return
		}
	}
	if ok, wait := p.forward.take(actor, p.clock()); !ok {
		secs := int(wait.Seconds() + 0.999)
		w.Header().Set("Retry-After", fmt.Sprint(secs))
		writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited",
			"detail": fmt.Sprintf("at most %d forwards a minute", forwardsPerMinute), "retry_after": secs})
		return
	}

	copies := []string{}
	infos := []*model.FileInfo{}
	if len(files) > 0 {
		ids, appErr := p.API.CopyFileInfos(actor, files)
		if appErr != nil && appErr.StatusCode == http.StatusNotFound {
			// A file row of the post is gone: asking again won't help.
			fail(w, http.StatusNotFound, "file_gone", "a file of the post no longer exists")
			return
		}
		if appErr != nil || len(ids) != len(files) {
			detail := "the files could not be copied"
			if appErr != nil {
				detail += ": " + appErr.Error()
			}
			fail(w, http.StatusInternalServerError, "copy_failed", detail)
			return
		}
		copies = ids
		for _, id := range ids {
			info, appErr := p.API.GetFileInfo(id)
			if appErr != nil || info == nil {
				fail(w, http.StatusInternalServerError, "copy_failed", "a copied file could not be read back")
				return
			}
			infos = append(infos, info)
		}
	}
	idMap := map[string]string{}
	for i, id := range files {
		idMap[id] = copies[i]
	}
	p.API.LogInfo("forward: copied", "user", actor, "post", src.Id, "channel", target.Id, "files", len(copies))
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "source_post_id": src.Id, "files": infos, "file_id_map": idMap,
		"relay_forward": p.forwardMarkerFor(src), "message": src.Message, "props": forwardMediaPropsFor(src, idMap)})
}

// forwardMarkerFor: the source's own relay_forward (a forward of a forward names the first author, as Telegram does),
// else one naming the source.
func (p *Plugin) forwardMarkerFor(src *model.Post) map[string]any {
	if prev := validForwardMarker(src.GetProp(forwardPropsKey)); prev != nil {
		return prev
	}
	return p.forwardMarker(src)
}

// forwardMediaPropsFor: Relay's media markers of the source, relay_videos limited and remapped to the copies.
func forwardMediaPropsFor(src *model.Post, idMap map[string]string) map[string]any {
	props := map[string]any{}
	for _, key := range forwardMediaProps {
		if v := src.GetProp(key); v != nil {
			props[key] = v
		}
	}
	if videos, ok := src.GetProp(forwardVideosProp).(map[string]any); ok {
		remapped := map[string]any{}
		for old, v := range videos {
			if id, ok := idMap[old]; ok {
				remapped[id] = v
			}
		}
		if len(remapped) > 0 {
			props[forwardVideosProp] = remapped
		}
	}
	return props
}

// forwardMarker: the original's author (as the server shows them: a webhook's or bot's override name first), its
// channel, id and time.
func (p *Plugin) forwardMarker(src *model.Post) map[string]any {
	name, username := "", ""
	if u, appErr := p.API.GetUser(src.UserId); appErr == nil && u != nil {
		username = u.Username
		name = strings.TrimSpace(u.GetFullName())
		if name == "" {
			name = u.Username
		}
	}
	marker := map[string]any{
		"v":                  1,
		"from_user_id":       src.UserId,
		"from_username":      username,
		"from_channel_id":    src.ChannelId,
		"original_post_id":   src.Id,
		"original_create_at": src.CreateAt,
	}
	// A webhook's or bot's override name: the post shows it, not the account that posted it (from_override: clients
	// show the name rather than that account).
	if override, ok := src.GetProp(model.PostPropsOverrideUsername).(string); ok && strings.TrimSpace(override) != "" {
		name = strings.TrimSpace(override)
		marker["from_override"] = true
	}
	marker["from_display_name"] = truncateRunes(name, maxForwardName)
	return marker
}

// validForwardMarker: a source's own relay_forward, kept when it names a user and a post (types normalized).
func validForwardMarker(v any) map[string]any {
	m, ok := v.(map[string]any)
	if !ok {
		return nil
	}
	user, _ := m["from_user_id"].(string)
	post, _ := m["original_post_id"].(string)
	if !model.IsValidId(user) || !model.IsValidId(post) {
		return nil
	}
	out := map[string]any{"v": 1, "from_user_id": user, "original_post_id": post}
	for _, k := range []string{"from_display_name", "from_username", "from_channel_id"} {
		if s, ok := m[k].(string); ok {
			out[k] = truncateRunes(s, maxForwardName)
		}
	}
	if b, ok := m["from_override"].(bool); ok && b {
		out["from_override"] = true
	}
	switch at := m["original_create_at"].(type) {
	case float64:
		out["original_create_at"] = int64(at)
	case int64:
		out["original_create_at"] = at
	case json.Number:
		if n, err := at.Int64(); err == nil {
			out["original_create_at"] = n
		}
	}
	return out
}

func truncateRunes(s string, n int) string {
	if utf8.RuneCountInString(s) <= n {
		return s
	}
	return string([]rune(s)[:n])
}
