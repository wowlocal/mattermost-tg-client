package main

// Bot apps (docs/relay-agent-browser.md, "Bot apps"): small web apps a bot writes for one person, kept here and
// cached on the person's Relay devices, which serve them from relayapp://<id>/ with the app's own storage.
//
// One app is one KV record (app:<id>), changed only by compare-and-set; each version is one immutable whole-app
// snapshot in a single KV value (appv:<id>:<ver>); the last appVersionsKept stay. A person's apps are listed in an
// index record (appidx:<user>), since the KV store cannot list by prefix. Data the bot pushes for the app (dashboard
// numbers) is one record per app (appdata:<id>). Ids are never reused: a deleted app keeps its record as a
// tombstone, so a new app never inherits an old one's storage on the device (its origin is the id).
//
//	GET    /v1/apps[?user_id=]                    the caller's apps (a person), or the apps a bot made for user_id
//	POST   /v1/apps {user_id, channel_id, slug?, name, icon?, color?}     a new app (bot)
//	GET    /v1/apps/{id}                          the app and its versions
//	PATCH  /v1/apps/{id} {name?, icon?, color?, show_icon?, open_mode?}   rename (the id stays); show_icon: hide/show
//	                                              the icon tile; open_mode: expand | fullscreen | null (layout.go)
//	DELETE /v1/apps/{id}                          delete (tombstone)
//	POST   /v1/apps/{id}/versions {files: {path: base64}, base_version?, message?}   a new head
//	GET    /v1/apps/{id}/versions/{ver}           one snapshot (files base64)
//	POST   /v1/apps/{id}/rollback {version}       a new head copying an older version
//	GET    /v1/apps/{id}/data                     {etag, updated_at, items: {key: {value, updated_at}}}
//	PUT    /v1/apps/{id}/data/{key}               the body (JSON) is the value
//	DELETE /v1/apps/{id}/data/{key}
//	plugin → WS custom_org.relaychat.browser_app_changed {app, kind: version|meta|data|deleted, head, data_etag}
//
// The WebSocket event is only a hint: devices reconcile with GET /v1/apps (on connect, on foreground, when the Apps
// tab shows), so a missed event costs nothing but time.

import (
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"path"
	"sort"
	"strconv"
	"strings"

	"github.com/mattermost/mattermost/server/public/model"
	"github.com/wowlocal/mattermost-tg-client/relay-browser/relevance"
)

const (
	appVersionsKept = 20
	// maxAppBytes: the files of one version together (decoded); maxAppBody: the push request (base64 and JSON).
	maxAppBytes  = 2 << 20
	maxAppBody   = 3<<20 + 512<<10
	maxAppFiles  = 400
	maxDataBytes = 1 << 20
	maxDataValue = 512 << 10
	maxAppSlug   = 30
)

type appVersionInfo struct {
	ID      string `json:"id"`
	Created int64  `json:"created_at"`
	Size    int    `json:"size"`
	Files   int    `json:"files"`
	Message string `json:"message,omitempty"`
	// From: the version a rollback copied.
	From string `json:"from,omitempty"`
	By   string `json:"by,omitempty"`
	// Key: the snapshot's KV key suffix (appv:<app>:<key>), written before the number is given.
	Key string `json:"key"`
	// Widgets: what the version's relay.json declares (widgets.go).
	Widgets []widgetInfo `json:"widgets,omitempty"`
	// Page: false for a widget-only app's version (relay.json "page": false); absent otherwise.
	Page *bool `json:"page,omitempty"`
	// ShowIcon: false when the version's relay.json hides the icon tile ("show_icon": false); absent otherwise.
	ShowIcon *bool `json:"show_icon,omitempty"`
	// OpenMode: the version's relay.json "open_mode" (expand | fullscreen; absent: expand), docs/relay-apps-layout.md.
	OpenMode string `json:"open_mode,omitempty"`
	// Background: the version's relay.json background tab capabilities (audio, keepalive; "background_audio": true
	// counts as audio), docs/relay-background-tabs.md §2; absent: none.
	Background []string `json:"background,omitempty"`
	// Relevance: the version's relevance.lock.json (relevance/SPEC.md): which targets have a compiled spec.
	Relevance *relevance.LockInfo `json:"relevance,omitempty"`
	// iconReset: storing this version cleared the record's show_icon false (no widget of it opens the app).
	iconReset bool
}

type appRecord struct {
	ID   string `json:"id"`
	Slug string `json:"slug"`
	// Scope: who sees the app (user:<id> today; a channel later, without a migration).
	Scope   string `json:"scope"`
	User    string `json:"user"`
	Bot     string `json:"bot"`
	Channel string `json:"channel"`
	Name    string `json:"name"`
	Icon    string `json:"icon,omitempty"`
	Color   string `json:"color,omitempty"`
	// Seq numbers the versions (v1, v2, …); Head is the version devices show.
	Seq         int              `json:"seq"`
	Head        string           `json:"head,omitempty"`
	Versions    []appVersionInfo `json:"versions"`
	Created     int64            `json:"created_at"`
	Updated     int64            `json:"updated_at"`
	DataEtag    string           `json:"data_etag,omitempty"`
	DataUpdated int64            `json:"data_updated_at,omitempty"`
	Deleted     bool             `json:"deleted,omitempty"`
	// ShowIcon: the bot's choice for the app's icon tile (false hides it, true shows it whatever the manifest says);
	// nil follows the head's relay.json "show_icon" (docs/relay-agent-browser.md, "Hidden app icons").
	ShowIcon *bool `json:"show_icon,omitempty"`
	// OpenMode: the bot's choice of what a tap on the app's tiles does ("expand": a card over the Apps tab,
	// "fullscreen"); "" follows the head's relay.json "open_mode" (docs/relay-apps-layout.md). A device drops the
	// person's own choice when this changes.
	OpenMode string `json:"open_mode,omitempty"`
}

type appSnapshot struct {
	ID      string            `json:"id"`
	App     string            `json:"app"`
	Created int64             `json:"created_at"`
	Message string            `json:"message,omitempty"`
	From    string            `json:"from,omitempty"`
	Files   map[string][]byte `json:"files"`
}

type appDataItem struct {
	Value   json.RawMessage `json:"value"`
	Updated int64           `json:"updated_at"`
}

type appData struct {
	Etag    string                 `json:"etag"`
	Updated int64                  `json:"updated_at"`
	Items   map[string]appDataItem `json:"items"`
}

func appKey(id string) string             { return "app:" + id }
func appVersionKey(id, ver string) string { return "appv:" + id + ":" + ver }
func appIndexKey(user string) string      { return "appidx:" + user }
func appDataKey(id string) string         { return "appdata:" + id }

// validAppID: the app's host on the device (relayapp://<id>): lowercase letters, digits and inner hyphens.
func validAppID(id string) bool {
	if len(id) < 1 || len(id) > 40 || id[0] == '-' || id[len(id)-1] == '-' {
		return false
	}
	for _, c := range id {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
			return false
		}
	}
	return true
}

// appSlug makes an id stem from a name or a slug the bot asked for: "Water tracker!" → "water-tracker".
func appSlug(s string) string {
	var b strings.Builder
	dash := false
	for _, c := range strings.ToLower(s) {
		if c >= 'a' && c <= 'z' || c >= '0' && c <= '9' {
			b.WriteRune(c)
			dash = false
		} else if b.Len() > 0 && !dash {
			b.WriteByte('-')
			dash = true
		}
		if b.Len() >= maxAppSlug {
			break
		}
	}
	slug := strings.Trim(b.String(), "-")
	if slug == "" {
		slug = "app"
	}
	return slug
}

func validDataKey(k string) bool {
	if k == "" || len(k) > 64 {
		return false
	}
	for _, c := range k {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_' || c == '.') {
			return false
		}
	}
	return true
}

// cleanAppPath: a file's path inside the app ("index.html", "js/app.js"), or "" when it is not a plain relative path.
func cleanAppPath(raw string) string {
	p := strings.TrimPrefix(strings.ReplaceAll(raw, "\\", "/"), "./")
	if p == "" || strings.HasPrefix(p, "/") || len(p) > 200 {
		return ""
	}
	cleaned := path.Clean(p)
	if cleaned != p || cleaned == "." || strings.HasPrefix(cleaned, "../") || cleaned == ".." || strings.HasPrefix(cleaned, "__") {
		return ""
	}
	for _, c := range cleaned {
		if c < 0x20 || c == '?' || c == '#' || c == '%' {
			return ""
		}
	}
	return cleaned
}

func shortID() string {
	b := make([]byte, 6)
	_, _ = rand.Read(b)
	const letters = "abcdefghijklmnopqrstuvwxyz0123456789"
	for i := range b {
		b[i] = letters[int(b[i])%len(letters)]
	}
	return string(b)
}

// MARK: records

func (p *Plugin) readApp(id string) (*appRecord, []byte, error) {
	raw, err := p.kvGet(appKey(id))
	if err != nil || raw == nil {
		return nil, nil, err
	}
	var r appRecord
	if err := json.Unmarshal(raw, &r); err != nil {
		return nil, nil, err
	}
	return &r, raw, nil
}

// updateApp changes the record by compare-and-set, again on a race; change returns an error to refuse.
func (p *Plugin) updateApp(id string, change func(r *appRecord) error) (*appRecord, error) {
	for range 20 {
		r, raw, err := p.readApp(id)
		if err != nil {
			return nil, err
		}
		if r == nil || r.Deleted {
			return nil, errAppNotFound
		}
		next := *r
		next.Versions = append([]appVersionInfo(nil), r.Versions...)
		if err := change(&next); err != nil {
			return nil, err
		}
		value, err := json.Marshal(next)
		if err != nil {
			return nil, err
		}
		ok, err := p.kvSet(appKey(id), raw, value, 0)
		if err != nil {
			return nil, err
		}
		if ok {
			return &next, nil
		}
	}
	return nil, errContention
}

type appError struct {
	status int
	code   string
	detail string
}

func (e *appError) Error() string { return e.code + ": " + e.detail }

var errAppNotFound = &appError{http.StatusNotFound, "app_not_found", "no such app (or it was deleted)"}

func writeAppError(w http.ResponseWriter, err error) {
	if e, ok := err.(*appError); ok {
		fail(w, e.status, e.code, e.detail)
		return
	}
	if err == errContention {
		fail(w, http.StatusConflict, "busy", "the app kept changing; try again")
		return
	}
	fail(w, http.StatusServiceUnavailable, "store_failed", "the app store could not be read or written")
}

// updateIndex adds or removes an app in a person's index.
func (p *Plugin) updateIndex(user, id string, add bool) error {
	for range 20 {
		raw, err := p.kvGet(appIndexKey(user))
		if err != nil {
			return err
		}
		var ids []string
		if raw != nil {
			_ = json.Unmarshal(raw, &ids)
		}
		next := make([]string, 0, len(ids)+1)
		for _, x := range ids {
			if x != id {
				next = append(next, x)
			}
		}
		if add {
			next = append(next, id)
		}
		value, _ := json.Marshal(next)
		ok, err := p.kvSet(appIndexKey(user), raw, value, 0)
		if err != nil {
			return err
		}
		if ok {
			return nil
		}
	}
	return errContention
}

func (p *Plugin) appIDs(user string) []string {
	raw, _ := p.kvGet(appIndexKey(user))
	var ids []string
	if raw != nil {
		_ = json.Unmarshal(raw, &ids)
	}
	return ids
}

// canRead: the person the app is for, or the bot that made it.
func (r *appRecord) canRead(actor string) bool {
	return actor == r.User || actor == r.Bot
}

func (p *Plugin) appChanged(r *appRecord, kind string) {
	p.API.PublishWebSocketEvent("app_changed", map[string]any{
		"app": r.ID, "kind": kind, "head": r.Head, "data_etag": r.DataEtag, "name": r.Name,
	}, &model.WebsocketBroadcast{UserId: r.User})
}

// appView is an app as the API answers it.
func (p *Plugin) appView(r *appRecord, users map[string]*model.User) map[string]any {
	bot := users[r.Bot]
	if bot == nil {
		if u, err := p.API.GetUser(r.Bot); err == nil && u != nil {
			bot = u
			users[r.Bot] = u
		}
	}
	view := map[string]any{
		"id": r.ID, "slug": r.Slug, "scope": r.Scope, "user_id": r.User, "bot_user_id": r.Bot,
		"channel_id": r.Channel, "name": r.Name, "icon": r.Icon, "color": r.Color, "head": r.Head,
		"versions": r.Versions, "created_at": r.Created, "updated_at": r.Updated,
		"data_etag": r.DataEtag, "data_updated_at": r.DataUpdated,
	}
	if r.ShowIcon != nil {
		view["show_icon"] = *r.ShowIcon
	}
	if r.OpenMode != "" {
		view["open_mode"] = r.OpenMode
	}
	if bot != nil {
		view["bot_username"] = bot.Username
		view["bot_display_name"] = displayName(bot)
	}
	return view
}

// MARK: routes

func (p *Plugin) serveApps(w http.ResponseWriter, r *http.Request, actor, path string) {
	rest := strings.TrimPrefix(strings.TrimPrefix(path, "/v1/apps"), "/")
	if rest == "" {
		switch r.Method {
		case http.MethodGet:
			p.handleListApps(w, r, actor)
		case http.MethodPost:
			p.handleCreateApp(w, r, actor)
		default:
			fail(w, http.StatusNotFound, "not_found", "unknown route")
		}
		return
	}
	parts := strings.Split(rest, "/")
	id := parts[0]
	if !validAppID(id) {
		fail(w, http.StatusBadRequest, "bad_request", "invalid app id")
		return
	}
	rec, _, err := p.readApp(id)
	if err != nil {
		writeAppError(w, err)
		return
	}
	if rec == nil || rec.Deleted || !rec.canRead(actor) {
		writeAppError(w, errAppNotFound)
		return
	}
	switch {
	case len(parts) == 1 && r.Method == http.MethodGet:
		writeJSON(w, http.StatusOK, p.appView(rec, map[string]*model.User{}))
	case len(parts) == 1 && r.Method == http.MethodPatch:
		p.handleUpdateApp(w, r, rec)
	case len(parts) == 1 && r.Method == http.MethodDelete:
		p.handleDeleteApp(w, rec)
	case len(parts) == 2 && parts[1] == "versions" && r.Method == http.MethodPost:
		p.handlePushVersion(w, r, actor, rec)
	case len(parts) == 3 && parts[1] == "versions" && r.Method == http.MethodGet:
		p.handleGetVersion(w, rec, parts[2])
	case len(parts) == 2 && parts[1] == "rollback" && r.Method == http.MethodPost:
		p.handleRollback(w, r, actor, rec)
	case len(parts) == 2 && parts[1] == "data" && r.Method == http.MethodGet:
		p.handleGetData(w, rec)
	case len(parts) == 3 && parts[1] == "data" && (r.Method == http.MethodPut || r.Method == http.MethodPost || r.Method == http.MethodDelete):
		p.handlePutData(w, r, rec, parts[2], r.Method == http.MethodDelete)
	// The relevance engine's inputs (relevance.go): the app's event log and its synced state.
	case len(parts) == 2 && parts[1] == "events" && r.Method == http.MethodPost:
		p.handlePostAppEvents(w, r, actor, rec)
	case len(parts) == 2 && parts[1] == "events" && r.Method == http.MethodGet:
		p.handleGetAppEvents(w, r, rec)
	case len(parts) == 2 && parts[1] == "state" && r.Method == http.MethodGet:
		p.handleGetAppState(w, rec)
	case len(parts) == 3 && parts[1] == "state" && (r.Method == http.MethodPut || r.Method == http.MethodDelete):
		p.handlePutAppState(w, r, actor, rec, parts[2], r.Method == http.MethodDelete)
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

// GET /v1/apps: a person's apps; a bot's call names the person (?user_id=) and gets the apps it made for them.
func (p *Plugin) handleListApps(w http.ResponseWriter, r *http.Request, actor string) {
	user := actor
	asBot := false
	if q := r.URL.Query().Get("user_id"); q != "" && q != actor {
		if !model.IsValidId(q) {
			fail(w, http.StatusBadRequest, "bad_request", "invalid user_id")
			return
		}
		user, asBot = q, true
	}
	users := map[string]*model.User{}
	apps := []map[string]any{}
	for _, id := range p.appIDs(user) {
		rec, _, err := p.readApp(id)
		if err != nil || rec == nil || rec.Deleted || (asBot && rec.Bot != actor) {
			continue
		}
		apps = append(apps, p.appView(rec, users))
	}
	out := map[string]any{"apps": apps, "server_time": p.clock().UnixMilli()}
	if !asBot {
		// The bot's layout of the person's tab (layout.go): a pull sees a new revision without a request of its own.
		// Per-device revisions (0.12.1) only to a build that applies the most specific one (layout_targets=1):
		// an older one applies every newer revision, so it gets everyone's only.
		if rec, _, err := p.readLayout(user); err == nil && len(rec.Layouts) > 0 {
			out["layouts"] = rec.layoutsFor(r.URL.Query().Get("layout_targets") == "1")
		}
	}
	writeJSON(w, http.StatusOK, out)
}

// POST /v1/apps: a bot makes an app for a person it shares channel_id with. The id is the slug (or the name made
// into one), with -2, -3, … when an app (even a deleted one) had it.
func (p *Plugin) handleCreateApp(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		UserID    string `json:"user_id"`
		ChannelID string `json:"channel_id"`
		Slug      string `json:"slug"`
		Name      string `json:"name"`
		Icon      string `json:"icon"`
		Color     string `json:"color"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	if !model.IsValidId(in.UserID) || !model.IsValidId(in.ChannelID) {
		fail(w, http.StatusBadRequest, "bad_request", "user_id and channel_id are required")
		return
	}
	if apiErr := p.checkBotAndPerson(actor, in.UserID, in.ChannelID); apiErr != nil {
		apiErr.write(w)
		return
	}
	name := strings.TrimSpace(in.Name)
	if name == "" {
		name = strings.TrimSpace(in.Slug)
	}
	if name == "" || len(name) > 60 {
		fail(w, http.StatusBadRequest, "bad_request", "name is required (at most 60 characters)")
		return
	}
	stem := appSlug(in.Slug)
	if strings.TrimSpace(in.Slug) == "" {
		stem = appSlug(name)
	}
	now := p.clock().UnixMilli()
	rec := appRecord{
		Slug: stem, Scope: "user:" + in.UserID, User: in.UserID, Bot: actor, Channel: in.ChannelID,
		Name: name, Icon: trimRunes(in.Icon, 8), Color: trimRunes(in.Color, 16), Versions: []appVersionInfo{},
		Created: now, Updated: now,
	}
	for attempt := 1; attempt <= 60; attempt++ {
		id := stem
		if attempt > 1 && attempt <= 50 {
			id = fmt.Sprintf("%s-%d", stem, attempt)
		} else if attempt > 50 {
			id = stem + "-" + shortID()
		}
		rec.ID = id
		value, _ := json.Marshal(rec)
		ok, err := p.kvSet(appKey(id), nil, value, 0)
		if err != nil {
			writeAppError(w, err)
			return
		}
		if !ok {
			continue
		}
		if err := p.updateIndex(in.UserID, id, true); err != nil {
			writeAppError(w, err)
			return
		}
		p.appChanged(&rec, "meta")
		writeJSON(w, http.StatusCreated, p.appView(&rec, map[string]*model.User{}))
		return
	}
	fail(w, http.StatusConflict, "id_unavailable", "no free id for this slug")
}

func trimRunes(s string, n int) string {
	s = strings.TrimSpace(s)
	r := []rune(s)
	if len(r) > n {
		return string(r[:n])
	}
	return s
}

// checkBotAndPerson: the caller is a bot (or AllowHumanCallers), the target an active person, both in the channel.
func (p *Plugin) checkBotAndPerson(actor, user, channel string) *apiError {
	caller, err := p.API.GetUser(actor)
	if err != nil || caller == nil || caller.DeleteAt != 0 {
		return &apiError{http.StatusForbidden, "forbidden", "caller unavailable"}
	}
	if !caller.IsBot && !p.config().AllowHumanCallers {
		return &apiError{http.StatusForbidden, "forbidden", "only bot accounts can make apps"}
	}
	target, err := p.API.GetUser(user)
	if err != nil || target == nil || target.DeleteAt != 0 || target.IsBot || target.Id == actor {
		return &apiError{http.StatusForbidden, "forbidden", "the app must be for an active person"}
	}
	ch, err := p.API.GetChannel(channel)
	if err != nil || ch == nil || ch.DeleteAt != 0 {
		return &apiError{http.StatusNotFound, "not_found", "channel unavailable"}
	}
	for _, uid := range []string{actor, user} {
		if m, err := p.API.GetChannelMember(channel, uid); err != nil || m == nil {
			return &apiError{http.StatusForbidden, "forbidden", "caller and person must both be members of channel_id"}
		}
	}
	return nil
}

// PATCH /v1/apps/{id}: rename or a new icon; the id (the app's storage on the device) stays. show_icon (true, false,
// or null to follow the manifest again) hides or shows the app's icon tile without a new version.
func (p *Plugin) handleUpdateApp(w http.ResponseWriter, r *http.Request, rec *appRecord) {
	var in struct {
		Name     *string         `json:"name"`
		Icon     *string         `json:"icon"`
		Color    *string         `json:"color"`
		ShowIcon json.RawMessage `json:"show_icon"`
		OpenMode json.RawMessage `json:"open_mode"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	// show_icon: absent leaves it, null clears it, a boolean sets it.
	setShowIcon, clearShowIcon := (*bool)(nil), false
	if len(in.ShowIcon) > 0 {
		if string(in.ShowIcon) == "null" {
			clearShowIcon = true
		} else {
			var flag bool
			if err := json.Unmarshal(in.ShowIcon, &flag); err != nil {
				fail(w, http.StatusBadRequest, "bad_request", "show_icon must be true, false or null (null: follow relay.json again)")
				return
			}
			setShowIcon = &flag
		}
	}
	// open_mode (docs/relay-apps-layout.md): absent leaves it, null clears it (relay.json's again), else expand or
	// fullscreen.
	setOpenMode, clearOpenMode := "", false
	if len(in.OpenMode) > 0 {
		if string(in.OpenMode) == "null" {
			clearOpenMode = true
		} else if err := json.Unmarshal(in.OpenMode, &setOpenMode); err != nil || (setOpenMode != openModeExpand && setOpenMode != openModeFull) {
			fail(w, http.StatusBadRequest, "bad_request", "open_mode must be \"expand\", \"fullscreen\" or null (null: follow relay.json again)")
			return
		}
	}
	if in.Name != nil && (strings.TrimSpace(*in.Name) == "" || len(*in.Name) > 60) {
		fail(w, http.StatusBadRequest, "bad_request", "name must be 1 to 60 characters")
		return
	}
	now := p.clock().UnixMilli()
	next, err := p.updateApp(rec.ID, func(a *appRecord) error {
		if in.Name != nil {
			a.Name = strings.TrimSpace(*in.Name)
		}
		if in.Icon != nil {
			a.Icon = trimRunes(*in.Icon, 8)
		}
		if in.Color != nil {
			a.Color = trimRunes(*in.Color, 16)
		}
		if clearShowIcon {
			a.ShowIcon = nil
		} else if setShowIcon != nil {
			if !*setShowIcon {
				// The widgets are how the person opens an app without an icon: the head (as this write sees it, so a
				// concurrent push cannot slip past) must have one that opens the app.
				head := a.version("head")
				if head == nil || !opensTheApp(head.Widgets, head.Page == nil) {
					return &appError{http.StatusBadRequest, "no_widgets", "show_icon: false needs a widget that opens the app (the newest version has none: no widget, or every one says \"opens\": false); add one to relay.json first"}
				}
			}
			a.ShowIcon = setShowIcon
		}
		if clearOpenMode {
			a.OpenMode = ""
		} else if setOpenMode != "" {
			a.OpenMode = setOpenMode
		}
		a.Updated = now
		return nil
	})
	if err != nil {
		writeAppError(w, err)
		return
	}
	p.appChanged(next, "meta")
	writeJSON(w, http.StatusOK, p.appView(next, map[string]*model.User{}))
}

// DELETE /v1/apps/{id}: the record stays as a tombstone (the id is never given out again); versions and data go.
func (p *Plugin) handleDeleteApp(w http.ResponseWriter, rec *appRecord) {
	var versions []appVersionInfo
	for range 20 {
		cur, raw, err := p.readApp(rec.ID)
		if err != nil || cur == nil {
			writeAppError(w, err)
			return
		}
		versions = cur.Versions
		tomb := appRecord{ID: cur.ID, Slug: cur.Slug, Scope: cur.Scope, User: cur.User, Bot: cur.Bot, Channel: cur.Channel,
			Name: cur.Name, Seq: cur.Seq, Versions: []appVersionInfo{}, Created: cur.Created, Updated: p.clock().UnixMilli(), Deleted: true}
		value, _ := json.Marshal(tomb)
		ok, err := p.kvSet(appKey(rec.ID), raw, value, 0)
		if err != nil {
			writeAppError(w, err)
			return
		}
		if ok {
			break
		}
	}
	for _, v := range versions {
		_ = p.API.KVDelete(appVersionKey(rec.ID, v.Key))
	}
	_ = p.API.KVDelete(appDataKey(rec.ID))
	_ = p.API.KVDelete(appEventsKey(rec.ID))
	_ = p.API.KVDelete(appStateKey(rec.ID))
	_ = p.updateIndex(rec.User, rec.ID, false)
	p.API.PublishWebSocketEvent("app_changed", map[string]any{"app": rec.ID, "kind": "deleted"}, &model.WebsocketBroadcast{UserId: rec.User})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": rec.ID, "deleted": true})
}

// storeVersion writes files as the app's next version and moves the head to it (when the head is still base, if
// base is set). The snapshot goes under a fresh key first; the record then gives it the next number by
// compare-and-set, so concurrent pushes never collide and a failed push leaves nothing behind.
func (p *Plugin) storeVersion(id, actor, base, message, from string, files map[string][]byte) (*appRecord, *appVersionInfo, error) {
	size := 0
	for _, b := range files {
		size += len(b)
	}
	now := p.clock().UnixMilli()
	// A push is checked before (bad_manifest, bad_relevance); a rollback copies a version that was.
	widgets, _ := parseManifest(files)
	lockInfo, _ := checkRelevanceFiles(files, widgets)
	var page, showIcon *bool
	if !manifestHasPage(files) {
		no := false
		page = &no
	}
	if !manifestShowsIcon(files) {
		no := false
		showIcon = &no
	}
	key := strconv.FormatInt(now, 36) + shortID()
	snap, err := json.Marshal(appSnapshot{App: id, Created: now, Message: trimRunes(message, 200), From: from, Files: files})
	if err != nil {
		return nil, nil, err
	}
	if ok, err := p.kvSet(appVersionKey(id, key), nil, snap, 0); err != nil || !ok {
		if err == nil {
			err = errContention
		}
		return nil, nil, err
	}
	var info appVersionInfo
	var dropped []appVersionInfo
	next, err := p.updateApp(id, func(a *appRecord) error {
		if base != "" && base != a.Head {
			return &appError{http.StatusConflict, "head_moved", fmt.Sprintf("the app's head is %s, not %s (base_version); pull it first", a.Head, base)}
		}
		info = appVersionInfo{ID: "v" + strconv.Itoa(a.Seq+1), Created: now, Size: size, Files: len(files), Message: trimRunes(message, 200), From: from, By: actor, Key: key, Widgets: widgets, Page: page, ShowIcon: showIcon, OpenMode: manifestOpenMode(files), Background: manifestBackground(files), Relevance: lockInfo}
		// The bot hid the icon on the record, and this version has no widget that opens the app: without the icon the
		// app would be out of reach, so the record follows relay.json again (the push says so).
		if a.ShowIcon != nil && !*a.ShowIcon && !opensTheApp(widgets, page == nil) {
			a.ShowIcon = nil
			info.iconReset = true
		}
		a.Seq++
		a.Head = info.ID
		a.Versions = append(a.Versions, info)
		dropped = nil
		if extra := len(a.Versions) - appVersionsKept; extra > 0 {
			dropped = append([]appVersionInfo(nil), a.Versions[:extra]...)
			a.Versions = a.Versions[extra:]
		}
		a.Updated = now
		return nil
	})
	if err != nil {
		_ = p.API.KVDelete(appVersionKey(id, key))
		return nil, nil, err
	}
	for _, d := range dropped {
		_ = p.API.KVDelete(appVersionKey(id, d.Key))
	}
	return next, &info, nil
}

// POST /v1/apps/{id}/versions: a whole-app snapshot becomes the head.
func (p *Plugin) handlePushVersion(w http.ResponseWriter, r *http.Request, actor string, rec *appRecord) {
	var in struct {
		Files       map[string][]byte `json:"files"`
		BaseVersion string            `json:"base_version"`
		Message     string            `json:"message"`
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxAppBody))
	if err != nil {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("the app is too large: at most %d KB of files", maxAppBytes>>10))
		return
	}
	if err := json.Unmarshal(body, &in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body (files: {path: base64})")
		return
	}
	if len(in.Files) == 0 || len(in.Files) > maxAppFiles {
		fail(w, http.StatusBadRequest, "bad_request", fmt.Sprintf("files must hold 1 to %d files", maxAppFiles))
		return
	}
	files := make(map[string][]byte, len(in.Files))
	size := 0
	for raw, data := range in.Files {
		clean := cleanAppPath(raw)
		if clean == "" {
			fail(w, http.StatusBadRequest, "bad_path", fmt.Sprintf("%q is not a plain relative path (no .., no leading /, not __…)", raw))
			return
		}
		files[clean] = data
		size += len(data)
	}
	if size > maxAppBytes {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("the files are %d KB; at most %d KB", size>>10, maxAppBytes>>10))
		return
	}
	widgets, problem := parseManifest(files)
	if problem != "" {
		fail(w, http.StatusBadRequest, "bad_manifest", problem)
		return
	}
	if _, err := checkRelevanceFiles(files, widgets); err != nil {
		fail(w, http.StatusBadRequest, "bad_relevance", err.Error())
		return
	}
	// A widget-only app (relay.json "page": false) has no page, so no index.html is needed.
	if _, ok := files["index.html"]; !ok && manifestHasPage(files) {
		fail(w, http.StatusBadRequest, "no_index", "the app needs an index.html at its top level (or, for an app that is only widgets, \"page\": false in relay.json)")
		return
	}
	next, info, err := p.storeVersion(rec.ID, actor, in.BaseVersion, in.Message, "", files)
	if err != nil {
		writeAppError(w, err)
		return
	}
	p.appChanged(next, "version")
	out := map[string]any{"app": p.appView(next, map[string]*model.User{}), "version": info}
	warnings := widgetWarnings(files, widgets)
	if info.iconReset {
		warnings = append(warnings, iconResetWarning)
	}
	if len(warnings) > 0 {
		out["warnings"] = warnings
	}
	writeJSON(w, http.StatusOK, out)
}

func (r *appRecord) version(ver string) *appVersionInfo {
	if ver == "head" {
		ver = r.Head
	}
	for i := range r.Versions {
		if r.Versions[i].ID == ver {
			return &r.Versions[i]
		}
	}
	return nil
}

func (p *Plugin) readSnapshot(rec *appRecord, info *appVersionInfo) (*appSnapshot, error) {
	raw, err := p.kvGet(appVersionKey(rec.ID, info.Key))
	if err != nil || raw == nil {
		return nil, err
	}
	var s appSnapshot
	if err := json.Unmarshal(raw, &s); err != nil {
		return nil, err
	}
	s.ID = info.ID
	return &s, nil
}

// GET /v1/apps/{id}/versions/{ver|head}: the snapshot (files base64).
func (p *Plugin) handleGetVersion(w http.ResponseWriter, rec *appRecord, ver string) {
	info := rec.version(ver)
	if info == nil {
		fail(w, http.StatusNotFound, "version_not_found", "no such version (only the last 20 are kept)")
		return
	}
	snap, err := p.readSnapshot(rec, info)
	if err != nil {
		writeAppError(w, err)
		return
	}
	if snap == nil {
		fail(w, http.StatusNotFound, "version_not_found", "the version's files are gone")
		return
	}
	writeJSON(w, http.StatusOK, snap)
}

// POST /v1/apps/{id}/rollback {version}: a new version with an older one's files (history only grows).
func (p *Plugin) handleRollback(w http.ResponseWriter, r *http.Request, actor string, rec *appRecord) {
	var in struct {
		Version string `json:"version"`
		Message string `json:"message"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in); err != nil || in.Version == "" {
		fail(w, http.StatusBadRequest, "bad_request", "version is required")
		return
	}
	info := rec.version(in.Version)
	if info == nil {
		fail(w, http.StatusNotFound, "version_not_found", "no such version (only the last 20 are kept)")
		return
	}
	snap, err := p.readSnapshot(rec, info)
	if err != nil {
		writeAppError(w, err)
		return
	}
	if snap == nil {
		fail(w, http.StatusNotFound, "version_not_found", "no such version (only the last 20 are kept)")
		return
	}
	message := in.Message
	if message == "" {
		message = "rollback to " + info.ID
	}
	next, created, err := p.storeVersion(rec.ID, actor, "", message, info.ID, snap.Files)
	if err != nil {
		writeAppError(w, err)
		return
	}
	p.appChanged(next, "version")
	out := map[string]any{"app": p.appView(next, map[string]*model.User{}), "version": created}
	if created.iconReset {
		out["warnings"] = []string{iconResetWarning}
	}
	writeJSON(w, http.StatusOK, out)
}

// iconResetWarning: a new version left the app without a widget that opens it while its record hid the icon.
const iconResetWarning = "show_icon: false on the app was cleared: this version has no widget that opens the app, so its icon shows again (hide it again after adding one)"

func (p *Plugin) readData(id string) (*appData, []byte, error) {
	raw, err := p.kvGet(appDataKey(id))
	if err != nil {
		return nil, nil, err
	}
	d := &appData{Items: map[string]appDataItem{}}
	if raw != nil {
		if err := json.Unmarshal(raw, d); err != nil {
			return nil, nil, err
		}
		if d.Items == nil {
			d.Items = map[string]appDataItem{}
		}
	}
	return d, raw, nil
}

// GET /v1/apps/{id}/data
func (p *Plugin) handleGetData(w http.ResponseWriter, rec *appRecord) {
	d, _, err := p.readData(rec.ID)
	if err != nil {
		writeAppError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, d)
}

// PUT /v1/apps/{id}/data/{key}: the body is the value (any JSON); DELETE removes it. Devices with the app open get
// a relay:data event.
func (p *Plugin) handlePutData(w http.ResponseWriter, r *http.Request, rec *appRecord, key string, remove bool) {
	if !validDataKey(key) {
		fail(w, http.StatusBadRequest, "bad_key", "a data key is 1 to 64 letters, digits, - _ or .")
		return
	}
	var value []byte
	if !remove {
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxDataValue))
		if err != nil {
			fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("a value is at most %d KB", maxDataValue>>10))
			return
		}
		if !json.Valid(body) {
			fail(w, http.StatusBadRequest, "bad_request", "the body must be JSON (the value)")
			return
		}
		value = body
	}
	// ?if_updated=<the key's updated_at> (0: absent): a compare-and-set, 409 stale with the current item otherwise.
	var ifUpdated *int64
	if raw := r.URL.Query().Get("if_updated"); raw != "" {
		n, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || n < 0 {
			fail(w, http.StatusBadRequest, "bad_request", "if_updated is the key's updated_at (0: absent)")
			return
		}
		ifUpdated = &n
	}
	d, err := p.storeAppDataIf(rec.ID, key, value, remove, ifUpdated)
	if stale, ok := err.(*staleDataError); ok {
		body := map[string]any{"ok": false, "error": "stale", "key": key, "updated_at": stale.item.Updated,
			"detail": "the key changed since if_updated; read it again"}
		if stale.has {
			body["value"] = stale.item.Value
		}
		writeJSON(w, http.StatusConflict, body)
		return
	}
	if err != nil {
		writeAppError(w, err)
		return
	}
	keys := make([]string, 0, len(d.Items))
	for k := range d.Items {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "app": rec.ID, "key": key, "etag": d.Etag, "updated_at": d.Updated, "keys": keys})
}

// staleDataError: a conditional data write (if_updated) found the key changed since: its current item.
type staleDataError struct {
	item appDataItem
	has  bool
}

func (e *staleDataError) Error() string { return "stale" }

// storeAppData writes one key of an app's data (or removes it), moves the app's data etag and tells the person's
// devices (app_changed, kind data). Used by PUT /v1/apps/{id}/data/{key} and by an app call's `into`.
func (p *Plugin) storeAppData(appID, key string, value []byte, remove bool) (*appData, error) {
	return p.storeAppDataIf(appID, key, value, remove, nil)
}

// storeAppDataIf is storeAppData with a precondition: with ifUpdated, the key's updated_at must still be that value
// (0: the key is absent), else *staleDataError with the current item. A key's updated_at strictly increases, so two
// writes in one millisecond still differ.
func (p *Plugin) storeAppDataIf(appID, key string, value []byte, remove bool, ifUpdated *int64) (*appData, error) {
	var d *appData
	for attempt := 0; ; attempt++ {
		if attempt == 20 {
			return nil, errContention
		}
		cur, raw, err := p.readData(appID)
		if err != nil {
			return nil, err
		}
		old, had := cur.Items[key]
		if ifUpdated != nil && old.Updated != *ifUpdated {
			return nil, &staleDataError{item: old, has: had}
		}
		now := p.clock().UnixMilli()
		if had && now <= old.Updated {
			now = old.Updated + 1
		}
		if remove {
			delete(cur.Items, key)
		} else {
			cur.Items[key] = appDataItem{Value: value, Updated: now}
		}
		cur.Etag = "d" + strconv.FormatInt(now, 36) + shortID()[:3]
		cur.Updated = now
		next, err := json.Marshal(cur)
		if err != nil {
			return nil, err
		}
		if len(next) > maxDataBytes {
			return nil, &appError{http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("the app's data would be %d KB; at most %d KB in all", len(next)>>10, maxDataBytes>>10)}
		}
		ok, err := p.kvSet(appDataKey(appID), raw, next, 0)
		if err != nil {
			return nil, err
		}
		if ok {
			d = cur
			break
		}
	}
	app, err := p.updateApp(appID, func(a *appRecord) error {
		a.DataEtag, a.DataUpdated = d.Etag, d.Updated
		return nil
	})
	if err != nil {
		return nil, err
	}
	p.appChanged(app, "data")
	return d, nil
}

// appForEval: an eval aimed at one of the caller's apps (args.app) runs whatever EvalAllowedSites says: the device
// checks that the page shown is that app. Nil when args names no app of this bot and person.
func (p *Plugin) appForEval(actor, user string, args map[string]any) *appRecord {
	id, _ := args["app"].(string)
	if id == "" || !validAppID(id) {
		return nil
	}
	rec, _, err := p.readApp(id)
	if err != nil || rec == nil || rec.Deleted || rec.Bot != actor || rec.User != user {
		return nil
	}
	return rec
}

// checkRelevanceFiles: an app's relevance.json comes with the relevance.lock.json relay_app_push compiles from it
// (Hermes 0.20.1+), and the lock must be one a device can run: IR version, shape, known functions, limits, compiled
// from this very relevance.json, naming only widgets relay.json declares. Nil info: the app has no relevance.
func checkRelevanceFiles(files map[string][]byte, widgets []widgetInfo) (*relevance.LockInfo, error) {
	lock, hasLock := files["relevance.lock.json"]
	source, hasSource := files["relevance.json"]
	if !hasLock && !hasSource {
		return nil, nil
	}
	if !hasLock {
		return nil, fmt.Errorf("relevance.json has no relevance.lock.json beside it: relay_app_push (Hermes 0.20.1 or newer) compiles it; check the rules with relay_relevance(action: check)")
	}
	ids := make([]string, 0, len(widgets))
	for _, w := range widgets {
		ids = append(ids, w.ID)
	}
	if !hasSource {
		return nil, fmt.Errorf("relevance.lock.json has no relevance.json beside it: push the app folder with relay_app_push")
	}
	return relevance.ValidateLock(lock, source, ids)
}
