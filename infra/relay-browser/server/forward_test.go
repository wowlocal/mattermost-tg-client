package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

// forwardAPI: the fake server with channels, permissions and file infos as Mattermost keeps them. CreatePost attaches
// files as the store does (AttachToPost): only unattached infos created by the poster.
type forwardAPI struct {
	*fakeAPI
	channels    map[string]*model.Channel
	readers     map[string]map[string]bool // channel → users with read_channel_content
	posters     map[string]map[string]bool // channel → users with create_post
	uploaders   map[string]map[string]bool // channel → users with upload_file
	teamMembers map[string]map[string]bool // team → users with read_public_channel
	files       map[string]*model.FileInfo
	attachments bool
	compliance  bool
	copies      int
}

func newForwardAPI() *forwardAPI {
	return &forwardAPI{fakeAPI: &fakeAPI{}, channels: map[string]*model.Channel{}, readers: map[string]map[string]bool{},
		posters: map[string]map[string]bool{}, uploaders: map[string]map[string]bool{}, teamMembers: map[string]map[string]bool{},
		files: map[string]*model.FileInfo{}, attachments: true}
}

func (a *forwardAPI) addChannel(t model.ChannelType, team string, members ...string) string {
	id := model.NewId()
	a.channels[id] = &model.Channel{Id: id, Type: t, TeamId: team}
	a.readers[id], a.posters[id], a.uploaders[id] = map[string]bool{}, map[string]bool{}, map[string]bool{}
	for _, m := range members {
		a.readers[id][m], a.posters[id][m], a.uploaders[id][m] = true, true, true
	}
	return id
}

func (a *forwardAPI) GetChannel(id string) (*model.Channel, *model.AppError) {
	if ch, ok := a.channels[id]; ok {
		c := *ch
		return &c, nil
	}
	return nil, model.NewAppError("GetChannel", "not_found", nil, "", 404)
}

func (a *forwardAPI) HasPermissionToChannel(user, channel string, perm *model.Permission) bool {
	switch perm.Id {
	case model.PermissionReadChannelContent.Id:
		return a.readers[channel][user]
	case model.PermissionCreatePost.Id:
		return a.posters[channel][user]
	case model.PermissionUploadFile.Id:
		return a.uploaders[channel][user]
	}
	return false
}

func (a *forwardAPI) HasPermissionToTeam(user, team string, perm *model.Permission) bool {
	return perm.Id == model.PermissionReadPublicChannel.Id && a.teamMembers[team][user]
}

func (a *forwardAPI) GetConfig() *model.Config {
	c := &model.Config{}
	c.SetDefaults()
	c.FileSettings.EnableFileAttachments = model.NewPointer(a.attachments)
	c.ComplianceSettings.Enable = model.NewPointer(a.compliance)
	return c
}

func (a *forwardAPI) addFile(creator, post, name string) string {
	id := model.NewId()
	a.files[id] = &model.FileInfo{Id: id, CreatorId: creator, PostId: post, Name: name, Size: 47 << 20, Path: "data/" + id + "/" + name}
	return id
}

// CopyFileInfos as the app does it: new rows over the same stored object, the caller as creator, not attached.
func (a *forwardAPI) CopyFileInfos(user string, ids []string) ([]string, *model.AppError) {
	var out []string
	for _, id := range ids {
		info, ok := a.files[id]
		if !ok {
			return nil, model.NewAppError("CopyFileInfos", "not_found", nil, "", 404)
		}
		c := *info
		c.Id, c.CreatorId, c.PostId, c.ChannelId = model.NewId(), user, "", ""
		a.files[c.Id] = &c
		out = append(out, c.Id)
		a.copies++
	}
	return out, nil
}

func (a *forwardAPI) GetFileInfo(id string) (*model.FileInfo, *model.AppError) {
	if info, ok := a.files[id]; ok {
		c := *info
		return &c, nil
	}
	return nil, model.NewAppError("GetFileInfo", "not_found", nil, "", 404)
}

func (a *forwardAPI) CreatePost(post *model.Post) (*model.Post, *model.AppError) {
	for _, id := range post.FileIds {
		info, ok := a.files[id]
		if !ok || info.PostId != "" || info.CreatorId != post.UserId {
			return nil, model.NewAppError("CreatePost", "attach_failed", nil, "", 400)
		}
	}
	created, appErr := a.fakeAPI.CreatePost(post)
	if appErr == nil {
		for _, id := range post.FileIds {
			a.files[id].PostId = created.Id
			a.files[id].ChannelId = created.ChannelId
		}
	}
	return created, appErr
}

// sourcePost: a post by author in channel, with files, stored as the server has it.
func (a *forwardAPI) sourcePost(author, channel, message string, files ...string) *model.Post {
	post := &model.Post{Id: model.NewId(), UserId: author, ChannelId: channel, Message: message}
	for _, name := range files {
		post.FileIds = append(post.FileIds, a.addFile(author, post.Id, name))
	}
	created, _ := a.fakeAPI.CreatePost(post)
	return created
}

func forwardBody(t *testing.T, v map[string]any) string {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func forwardCall(p *Plugin, actor string, body map[string]any) *responseView {
	b, _ := json.Marshal(body)
	return decode(do(p, actor, "POST", "/v2/forward", string(b)))
}

func (v *responseView) fileIDs() []string {
	var out []string
	files, _ := v.body["files"].([]any)
	for _, f := range files {
		m, _ := f.(map[string]any)
		id, _ := m["id"].(string)
		out = append(out, id)
	}
	return out
}

func (v *responseView) marker() map[string]any {
	m, _ := v.body["relay_forward"].(map[string]any)
	return m
}

var (
	carolID = strings.Repeat("a", 26)
	bobID   = strings.Repeat("d", 26)
	vitID   = strings.Repeat("v", 26)
)

func newForwardPlugin() (*forwardAPI, *Plugin) {
	api := newForwardAPI()
	p := newPlugin(api.fakeAPI)
	p.SetAPI(api)
	return api, p
}

// The owner's case: a bot's DM post with a file, forwarded by its DM partner to someone outside that DM. The copies
// share the stored object, belong to the caller unattached, and a post the caller then creates with them attaches them.
func TestForwardCopiesTheFilesOfADirectPost(t *testing.T) {
	api, p := newForwardPlugin()
	source := api.addChannel(model.ChannelTypeDirect, "", carolID, vitID)
	target := api.addChannel(model.ChannelTypeDirect, "", carolID, bobID)
	src := api.sourcePost(vitID, source, "**Relay 1.2.1** APK", "Relay.zip", "notes.txt")
	src.AddProp("relay_videos", map[string]any{src.FileIds[0]: map[string]any{"v": 1, "duration": 2}, src.FileIds[1]: map[string]any{"v": 1}})
	src.AddProp("relay_voice", map[string]any{"v": 1, "duration": 3})
	src.AddProp("attachments", []any{"bot stuff"})
	api.postByID[src.Id] = src.Clone()

	v := forwardCall(p, carolID, map[string]any{"post_id": src.Id, "target_channel_id": target})
	if v.code != 200 {
		t.Fatalf("forward: %d %s", v.code, v.raw)
	}
	ids := v.fileIDs()
	if len(ids) != 2 || ids[0] == src.FileIds[0] || ids[1] == src.FileIds[1] {
		t.Fatalf("copies: %v (source %v)", ids, src.FileIds)
	}
	for i, id := range ids {
		c, o := api.files[id], api.files[src.FileIds[i]]
		if c.Path != o.Path || c.CreatorId != carolID || c.PostId != "" || o.PostId != src.Id {
			t.Fatalf("copy %d: %+v of %+v", i, c, o)
		}
	}
	idMap, _ := v.body["file_id_map"].(map[string]any)
	if idMap[src.FileIds[0]] != ids[0] || idMap[src.FileIds[1]] != ids[1] || v.str("source_post_id") != src.Id || v.str("message") != src.Message {
		t.Fatalf("answer: %s", v.raw)
	}
	m := v.marker()
	if m["from_user_id"] != vitID || m["original_post_id"] != src.Id || m["from_channel_id"] != source || m["from_username"] != "uvvv" ||
		m["from_display_name"] != "uvvv" || m["original_create_at"] != float64(src.CreateAt) {
		t.Fatalf("relay_forward: %v", m)
	}
	props, _ := v.body["props"].(map[string]any)
	videos, _ := props["relay_videos"].(map[string]any)
	if props["attachments"] != nil || props["relay_voice"] == nil || len(videos) != 2 || videos[ids[0]] == nil || videos[ids[1]] == nil {
		t.Fatalf("props: %v", props)
	}

	// The device's POST /posts with the copies attaches them (creator = poster, unattached).
	post, appErr := api.CreatePost(&model.Post{UserId: carolID, ChannelId: target, Message: src.Message, FileIds: ids})
	if appErr != nil || api.files[ids[0]].PostId != post.Id || api.files[ids[0]].ChannelId != target {
		t.Fatalf("attach: %v %+v", appErr, api.files[ids[0]])
	}

	// One file of the post (a Telegram album part); none (a text forward still gets its marker).
	one := forwardCall(p, carolID, map[string]any{"post_id": src.Id, "target_channel_id": target, "file_ids": []string{src.FileIds[1]}})
	if one.code != 200 || len(one.fileIDs()) != 1 || api.files[one.fileIDs()[0]].Name != "notes.txt" {
		t.Fatalf("one file: %d %s", one.code, one.raw)
	}
	copies := api.copies
	none := forwardCall(p, carolID, map[string]any{"post_id": src.Id, "target_channel_id": target, "file_ids": []string{}})
	if none.code != 200 || len(none.fileIDs()) != 0 || api.copies != copies || none.marker()["original_post_id"] != src.Id {
		t.Fatalf("no files: %d %s", none.code, none.raw)
	}

	// /v2/config advertises the route.
	cfg := decode(do(p, carolID, "GET", "/v2/config", ""))
	if fs, _ := cfg.body["features"].([]any); len(fs) == 0 || fs[len(fs)-1] != "forward_copy" {
		t.Fatalf("features: %v", cfg.body["features"])
	}
}

func TestForwardAuthorization(t *testing.T) {
	api, p := newForwardPlugin()
	const team = "tttttttttttttttttttttttttt"
	theirDM := api.addChannel(model.ChannelTypeDirect, "", bobID, vitID)
	ownDM := api.addChannel(model.ChannelTypeDirect, "", carolID, vitID)
	target := api.addChannel(model.ChannelTypeDirect, "", carolID, bobID)
	readOnly := api.addChannel(model.ChannelTypeOpen, team, carolID)
	delete(api.posters[readOnly], carolID)
	noUploads := api.addChannel(model.ChannelTypeOpen, team, carolID)
	delete(api.uploaders[noUploads], carolID)
	archived := api.addChannel(model.ChannelTypeOpen, team, carolID)
	api.channels[archived].DeleteAt = 1
	publicNotJoined := api.addChannel(model.ChannelTypeOpen, team, bobID)
	privateNotJoined := api.addChannel(model.ChannelTypePrivate, team, bobID)
	api.teamMembers[team] = map[string]bool{carolID: true}

	notMine := api.sourcePost(vitID, theirDM, "secret", "a.zip")
	mine := api.sourcePost(vitID, ownDM, "hello", "b.zip")
	text := api.sourcePost(vitID, ownDM, "just text")
	public := api.sourcePost(bobID, publicNotJoined, "public news")
	private := api.sourcePost(bobID, privateNotJoined, "private news")
	system := api.sourcePost(vitID, ownDM, "joined")
	system.Type = model.PostTypeJoinChannel
	api.postByID[system.Id] = system.Clone()
	call := api.sourcePost(vitID, ownDM, "")
	call.Type = "custom_relay_call"
	api.postByID[call.Id] = call.Clone()
	deleted := api.sourcePost(vitID, ownDM, "gone")
	deleted.DeleteAt = 1
	api.postByID[deleted.Id] = deleted.Clone()

	cases := []struct {
		name   string
		body   map[string]any
		code   int
		errKey string
	}{
		{"a post of a DM the caller isn't in", map[string]any{"post_id": notMine.Id, "target_channel_id": target}, 404, "source_not_found"},
		{"an unknown post", map[string]any{"post_id": model.NewId(), "target_channel_id": target}, 404, "source_not_found"},
		{"a private channel the caller isn't in", map[string]any{"post_id": private.Id, "target_channel_id": target}, 404, "source_not_found"},
		{"a system post", map[string]any{"post_id": system.Id, "target_channel_id": target}, 404, "source_not_found"},
		{"a custom post type", map[string]any{"post_id": call.Id, "target_channel_id": target}, 404, "source_not_found"},
		{"a deleted post", map[string]any{"post_id": deleted.Id, "target_channel_id": target}, 404, "source_not_found"},
		{"a target the caller can't post in", map[string]any{"post_id": text.Id, "target_channel_id": readOnly}, 403, "cannot_post"},
		{"a DM the caller isn't in", map[string]any{"post_id": mine.Id, "target_channel_id": theirDM}, 403, "cannot_post"},
		{"files where the caller can't upload", map[string]any{"post_id": mine.Id, "target_channel_id": noUploads}, 403, "cannot_upload"},
		{"an archived target", map[string]any{"post_id": text.Id, "target_channel_id": archived}, 403, "archived"},
		{"an unknown target", map[string]any{"post_id": text.Id, "target_channel_id": model.NewId()}, 404, "no_channel"},
		{"a file of another post", map[string]any{"post_id": mine.Id, "target_channel_id": target, "file_ids": notMine.FileIds}, 400, "bad_files"},
		{"the same file twice", map[string]any{"post_id": mine.Id, "target_channel_id": target, "file_ids": []string{mine.FileIds[0], mine.FileIds[0]}}, 400, "bad_files"},
		{"no post id", map[string]any{"target_channel_id": target}, 400, "bad_request"},
	}
	for _, c := range cases {
		copies := api.copies
		v := forwardCall(p, carolID, c.body)
		if v.code != c.code || v.str("error") != c.errKey {
			t.Errorf("%s: %d %s, want %d %s", c.name, v.code, v.raw, c.code, c.errKey)
		}
		if api.copies != copies {
			t.Errorf("%s: copied files", c.name)
		}
	}

	// Allowed: a text post where the caller can't upload; a public channel's post read through the team without
	// being a member (not with compliance mode on).
	if v := forwardCall(p, carolID, map[string]any{"post_id": text.Id, "target_channel_id": noUploads}); v.code != 200 {
		t.Errorf("text where uploads are off: %d %s", v.code, v.raw)
	}
	if v := forwardCall(p, carolID, map[string]any{"post_id": public.Id, "target_channel_id": target}); v.code != 200 || v.marker()["from_user_id"] != bobID {
		t.Errorf("public post: %d %s", v.code, v.raw)
	}
	api.compliance = true
	if v := forwardCall(p, carolID, map[string]any{"post_id": public.Id, "target_channel_id": target}); v.code != 404 {
		t.Errorf("public post under compliance: %d %s", v.code, v.raw)
	}
	api.compliance = false

	// File attachments off on the server: files are refused, text still goes.
	api.attachments = false
	if v := forwardCall(p, carolID, map[string]any{"post_id": mine.Id, "target_channel_id": target}); v.code != 403 || v.str("error") != "files_disabled" {
		t.Errorf("attachments off: %d %s", v.code, v.raw)
	}
	if v := forwardCall(p, carolID, map[string]any{"post_id": mine.Id, "target_channel_id": target, "file_ids": []string{}}); v.code != 200 {
		t.Errorf("attachments off, text only: %d %s", v.code, v.raw)
	}
	api.attachments = true

	// The route off: refused and not advertised.
	api.config.ForwardCopyEnabled = model.NewPointer(false)
	if v := forwardCall(p, carolID, map[string]any{"post_id": text.Id, "target_channel_id": target}); v.code != 404 || v.str("error") != "forward_disabled" {
		t.Errorf("disabled: %d %s", v.code, v.raw)
	}
	cfg := decode(do(p, carolID, "GET", "/v2/config", ""))
	for _, f := range cfg.body["features"].([]any) {
		if f == "forward_copy" {
			t.Error("forward_copy advertised while off")
		}
	}
}

// A forward of a forward names the first author, as Telegram does; Mattermost's forward (a permalink) of a readable post
// stands for that post.
func TestForwardOfAForward(t *testing.T) {
	api, p := newForwardPlugin()
	first := api.addChannel(model.ChannelTypeDirect, "", carolID, vitID)
	second := api.addChannel(model.ChannelTypeDirect, "", carolID, bobID)
	third := api.addChannel(model.ChannelTypeGroup, "", bobID, otherID, personID)
	src := api.sourcePost(vitID, first, "original", "f.bin")
	v := forwardCall(p, carolID, map[string]any{"post_id": src.Id, "target_channel_id": second})
	if v.code != 200 {
		t.Fatalf("first forward: %d %s", v.code, v.raw)
	}
	fwd, _ := api.CreatePost(&model.Post{UserId: carolID, ChannelId: second, Message: v.str("message"), FileIds: v.fileIDs(),
		Props: model.StringInterface{"relay_forward": v.marker()}})
	again := forwardCall(p, bobID, map[string]any{"post_id": fwd.Id, "target_channel_id": third})
	m := again.marker()
	if again.code != 200 || m["from_user_id"] != vitID || m["original_post_id"] != src.Id || m["original_create_at"] != float64(src.CreateAt) {
		t.Fatalf("relay_forward of a forward: %d %s", again.code, again.raw)
	}
	if ids := again.fileIDs(); len(ids) != 1 || api.files[ids[0]].CreatorId != bobID || api.files[ids[0]].Path != api.files[src.FileIds[0]].Path {
		t.Fatalf("files of a forward of a forward: %v", ids)
	}

	// A permalink forward by carol into the bob DM (a link bob can't open): carol forwarding it again carries the post.
	link := api.sourcePost(carolID, second, "http://localhost:8065/team/pl/"+src.Id)
	unwrapped := forwardCall(p, carolID, map[string]any{"post_id": link.Id, "target_channel_id": second})
	if unwrapped.code != 200 || unwrapped.str("source_post_id") != src.Id || unwrapped.str("message") != "original" || len(unwrapped.fileIDs()) != 1 {
		t.Fatalf("permalink forward: %d %s", unwrapped.code, unwrapped.raw)
	}
	// bob can't read the linked post: his forward of the link is the link.
	asBob := forwardCall(p, bobID, map[string]any{"post_id": link.Id, "target_channel_id": second})
	if asBob.code != 200 || asBob.str("source_post_id") != link.Id || len(asBob.fileIDs()) != 0 {
		t.Fatalf("permalink forward, linked post unreadable: %d %s", asBob.code, asBob.raw)
	}
}

func TestForwardFileGoneAndOverrideName(t *testing.T) {
	api, p := newForwardPlugin()
	source := api.addChannel(model.ChannelTypeDirect, "", carolID, vitID)
	target := api.addChannel(model.ChannelTypeDirect, "", carolID, bobID)
	src := api.sourcePost(vitID, source, "from a webhook", "f.bin")
	src.AddProp(model.PostPropsOverrideUsername, "Build Bot")
	api.postByID[src.Id] = src.Clone()
	v := forwardCall(p, carolID, map[string]any{"post_id": src.Id, "target_channel_id": target})
	if m := v.marker(); v.code != 200 || m["from_display_name"] != "Build Bot" || m["from_override"] != true {
		t.Fatalf("override name: %d %s", v.code, v.raw)
	}
	plain := api.sourcePost(vitID, source, "plain")
	if m := forwardCall(p, carolID, map[string]any{"post_id": plain.Id, "target_channel_id": target}).marker(); m["from_override"] != nil {
		t.Fatalf("from_override without an override: %v", m)
	}
	// A file row of the post is gone: a final answer, not a server error a device would retry.
	delete(api.files, src.FileIds[0])
	if v := forwardCall(p, carolID, map[string]any{"post_id": src.Id, "target_channel_id": target}); v.code != 404 || v.str("error") != "file_gone" {
		t.Fatalf("file gone: %d %s", v.code, v.raw)
	}
}

func TestForwardRateLimit(t *testing.T) {
	api, p := newForwardPlugin()
	source := api.addChannel(model.ChannelTypeDirect, "", carolID, vitID)
	target := api.addChannel(model.ChannelTypeDirect, "", carolID, bobID)
	post := api.sourcePost(vitID, source, "m")
	for i := 0; i < forwardsPerMinute; i++ {
		if v := forwardCall(p, carolID, map[string]any{"post_id": post.Id, "target_channel_id": target}); v.code != 200 {
			t.Fatalf("forward %d: %d %s", i, v.code, v.raw)
		}
	}
	v := forwardCall(p, carolID, map[string]any{"post_id": post.Id, "target_channel_id": target})
	if v.code != 429 || v.str("error") != "rate_limited" || v.body["retry_after"] == nil {
		t.Fatalf("over the limit: %d %s", v.code, v.raw)
	}
	// Someone else is not limited by carol's forwards.
	own := api.sourcePost(vitID, api.addChannel(model.ChannelTypeDirect, "", bobID, vitID), "m")
	if v := forwardCall(p, bobID, map[string]any{"post_id": own.Id, "target_channel_id": api.addChannel(model.ChannelTypeDirect, "", bobID, carolID)}); v.code != 200 {
		t.Fatalf("bob: %d %s", v.code, v.raw)
	}
}

func TestForwardStateWindow(t *testing.T) {
	var s forwardState
	now := mustTime(t, "2026-12-07T10:00:00Z")
	for i := 0; i < forwardsPerMinute; i++ {
		if ok, _ := s.take("u", now.Add(time.Duration(i)*time.Millisecond)); !ok {
			t.Fatal("a minute's worth")
		}
	}
	if ok, wait := s.take("u", now.Add(30*time.Second)); ok || wait <= 0 || wait > 31*time.Second {
		t.Fatalf("one more after 30 s: %v %v", ok, wait)
	}
	if ok, _ := s.take("u", now.Add(61*time.Second)); !ok {
		t.Fatal("after the window")
	}
}

func mustTime(t *testing.T, s string) time.Time {
	t.Helper()
	at, err := time.Parse(time.RFC3339, s)
	if err != nil {
		t.Fatal(err)
	}
	return at
}
