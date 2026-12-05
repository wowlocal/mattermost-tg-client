package main

// The Apps tab's layout set by a bot (docs/relay-apps-layout.md, plugin 0.12.0). A bot arranges the person's Apps tab:
// the order of its own apps' tiles (and the Browser), their sizes, and which of its widgets and icons show. Each bot
// has its own layout revision; each of the person's devices applies a revision once, as if the person had arranged
// the tab that way, and the person's own changes after it stay until that bot sets another one (last writer wins).
// Devices report what their tab shows now, so the bot can read it back (and see whether the person changed it).
//
//	GET /v1/layout?user_id=                       bot: {layout (its own), devices: [...], tiles: [...]}
//	PUT /v1/layout {user_id, channel_id, tiles, hidden}   bot: a new revision of its layout
//	GET /v1/layout                                person: {layouts: [every bot's]}
//	PUT /v1/layout/device {device, platform, applied_revs, changed, tiles, open_modes}   person's device: its tab now
//	GET /v1/apps (person)                         also carries "layouts", so a pull sees a new revision
//	plugin → WS custom_org.relaychat.browser_app_changed {app: "", kind: "layout", bot, rev}
//
// Open modes (expand in place or full screen) are on each app's record: PATCH /v1/apps/{id} {"open_mode"}.

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strings"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	maxLayoutTiles   = 160
	maxLayoutDevices = 8
	maxLayoutBody    = 64 << 10
	openModeExpand   = "expand"
	openModeFull     = "fullscreen"
)

// layoutTile is one tile of the tab: the Browser, an app's icon, or one of its widgets at a size.
type layoutTile struct {
	Tile   string `json:"tile"`
	App    string `json:"app,omitempty"`
	Widget string `json:"widget,omitempty"`
	Size   string `json:"size,omitempty"`
}

func (t layoutTile) key() string {
	switch t.Tile {
	case "app":
		return "app:" + t.App
	case "widget":
		return "widget:" + t.App + "/" + t.Widget
	}
	return t.Tile
}

// layoutRevision is one bot's layout of the person's tab, as devices get it: its tiles in order (sizes filled in),
// the tiles it hides, the apps it is about. Each bot has its own (a revision counter of its own); a device applies
// every bot's newer revision once, oldest set_at first.
type layoutRevision struct {
	Rev    int          `json:"rev"`
	Bot    string       `json:"bot"`
	SetAt  int64        `json:"set_at"`
	Tiles  []layoutTile `json:"tiles"`
	Hidden []layoutTile `json:"hidden"`
	// Apps: the bot's apps when it was set (the tiles and hidden cover all of theirs).
	Apps []string `json:"apps"`
}

// layoutDevice is what one of the person's devices last said its tab shows.
type layoutDevice struct {
	Device     string         `json:"device"`
	Platform   string         `json:"platform,omitempty"`
	ReportedAt int64          `json:"reported_at"`
	AppliedRev map[string]int `json:"applied_revs,omitempty"`
	Changed    bool           `json:"changed"`
	// ChangedBy: per bot, the person changed the tab after that bot's layout was applied here.
	ChangedBy map[string]bool   `json:"changed_by,omitempty"`
	Tiles     []layoutTile      `json:"tiles"`
	OpenModes map[string]string `json:"open_modes,omitempty"`
}

type layoutRecord struct {
	// Layouts: per bot.
	Layouts map[string]*layoutRevision `json:"layouts,omitempty"`
	Devices []layoutDevice             `json:"devices,omitempty"`
}

// sortedLayouts: the bots' layouts in the order devices apply them (oldest set_at first).
func (r *layoutRecord) sortedLayouts() []*layoutRevision {
	out := make([]*layoutRevision, 0, len(r.Layouts))
	for _, l := range r.Layouts {
		out = append(out, l)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].SetAt != out[j].SetAt {
			return out[i].SetAt < out[j].SetAt
		}
		return out[i].Bot < out[j].Bot
	})
	return out
}

func layoutKey(user string) string { return "applayout:" + user }

func (p *Plugin) readLayout(user string) (*layoutRecord, []byte, error) {
	raw, err := p.kvGet(layoutKey(user))
	if err != nil {
		return nil, nil, err
	}
	rec := &layoutRecord{}
	if raw != nil {
		if err := json.Unmarshal(raw, rec); err != nil {
			return nil, nil, err
		}
	}
	return rec, raw, nil
}

// updateLayout changes the person's layout record by compare-and-set, again on a race.
func (p *Plugin) updateLayout(user string, change func(r *layoutRecord) error) (*layoutRecord, error) {
	for range 20 {
		rec, raw, err := p.readLayout(user)
		if err != nil {
			return nil, err
		}
		if err := change(rec); err != nil {
			return nil, err
		}
		value, err := json.Marshal(rec)
		if err != nil {
			return nil, err
		}
		ok, err := p.kvSet(layoutKey(user), raw, value, 0)
		if err != nil {
			return nil, err
		}
		if ok {
			return rec, nil
		}
	}
	return nil, errContention
}

func (p *Plugin) serveLayout(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v1/layout" && r.Method == http.MethodGet:
		if q := r.URL.Query().Get("user_id"); q != "" && q != actor {
			p.handleBotGetLayout(w, actor, q)
			return
		}
		rec, _, err := p.readLayout(actor)
		if err != nil {
			writeAppError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"layouts": rec.sortedLayouts()})
	case path == "/v1/layout" && r.Method == http.MethodPut:
		p.handleSetLayout(w, r, actor)
	case path == "/v1/layout/device" && r.Method == http.MethodPut:
		p.handleDeviceLayout(w, r, actor)
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

// botApps: the live apps the bot made for the person.
func (p *Plugin) botApps(bot, user string) []*appRecord {
	var out []*appRecord
	for _, id := range p.appIDs(user) {
		rec, _, err := p.readApp(id)
		if err != nil || rec == nil || rec.Deleted || rec.Bot != bot {
			continue
		}
		out = append(out, rec)
	}
	return out
}

// headInfo: the app's head version's info (nil before its first push).
func headInfo(r *appRecord) *appVersionInfo {
	for i := range r.Versions {
		if r.Versions[i].ID == r.Head {
			return &r.Versions[i]
		}
	}
	return nil
}

// hasPage: the app's head is not widget-only (an app without a version yet has a page).
func hasPage(r *appRecord) bool {
	info := headInfo(r)
	return info == nil || info.Page == nil || *info.Page
}

// placeable: every tile of the bot's apps it can place, keyed as layoutTile.key() (the Browser is everyone's and
// optional).
func placeable(apps []*appRecord) ([]string, map[string]map[string]any) {
	keys := []string{}
	info := map[string]map[string]any{}
	for _, a := range apps {
		if hasPage(a) {
			k := "app:" + a.ID
			keys = append(keys, k)
			info[k] = map[string]any{"tile": "app", "app": a.ID, "name": a.Name, "open_mode": a.OpenMode}
		}
		head := headInfo(a)
		if head == nil {
			continue
		}
		for _, wi := range head.Widgets {
			k := "widget:" + a.ID + "/" + wi.ID
			keys = append(keys, k)
			info[k] = map[string]any{"tile": "widget", "app": a.ID, "widget": wi.ID, "name": wi.Name, "sizes": wi.Sizes,
				"default": wi.Default, "opens": hasPage(a) && (wi.Opens == nil || *wi.Opens)}
		}
	}
	return keys, info
}

// placeableTiles: what the bot's GET lists: the Browser, then each of its tiles with the sizes it may take.
func placeableTiles(apps []*appRecord) []map[string]any {
	keys, info := placeable(apps)
	out := []map[string]any{{"tile": "browser"}}
	for _, k := range keys {
		out = append(out, info[k])
	}
	return out
}

// checkLayoutTiles validates a bot's tiles against its apps' heads (at: "tiles" or "hidden"); the tiles (sizes
// filled in; none in hidden) or the first problem.
func checkLayoutTiles(at string, tiles []layoutTile, apps map[string]*appRecord, seen map[string]bool) ([]layoutTile, string) {
	out := make([]layoutTile, 0, len(tiles))
	for i, t := range tiles {
		at := fmt.Sprintf("%s[%d]", at, i)
		t.Tile = strings.TrimSpace(t.Tile)
		switch t.Tile {
		case "browser":
			if strings.HasPrefix(at, "hidden") {
				return nil, at + ": the Browser cannot be hidden (leave it out, or place it in tiles)"
			}
			t.App, t.Widget, t.Size = "", "", ""
		case "app":
			a := apps[t.App]
			if a == nil {
				return nil, at + ".app " + t.App + " is not one of your apps for this person (relay_app_list)"
			}
			if !hasPage(a) {
				return nil, at + ": " + t.App + " is a widget-only app (\"page\": false), it has no icon tile; place its widgets"
			}
			t.Widget, t.Size = "", ""
		case "widget":
			a := apps[t.App]
			if a == nil {
				return nil, at + ".app " + t.App + " is not one of your apps for this person (relay_app_list)"
			}
			var spec *widgetInfo
			if info := headInfo(a); info != nil {
				for j := range info.Widgets {
					if info.Widgets[j].ID == t.Widget {
						spec = &info.Widgets[j]
					}
				}
			}
			if spec == nil {
				return nil, at + ".widget " + t.Widget + " is not a widget of " + t.App + "'s newest version (its relay.json)"
			}
			t.Size = strings.ToLower(strings.TrimSpace(t.Size))
			if at[0] == 'h' {
				t.Size = ""
			} else {
				if t.Size == "" {
					t.Size = spec.Default
				}
				ok := false
				for _, s := range spec.Sizes {
					ok = ok || s == t.Size
				}
				if !ok {
					return nil, fmt.Sprintf("%s.size %s is not one of the widget's sizes %v", at, t.Size, spec.Sizes)
				}
			}
		default:
			return nil, at + ".tile must be browser, app or widget"
		}
		if seen[t.key()] {
			return nil, at + " " + t.key() + " is listed twice (each tile goes in tiles or hidden, once)"
		}
		seen[t.key()] = true
		out = append(out, t)
	}
	return out, ""
}

// PUT /v1/layout: a bot sets a new revision of its layout of the person's tab: tiles (its tiles in order) and hidden
// (the rest of its tiles); together they must name every tile of its apps, so leaving one out by mistake never hides
// it. Open modes are on each app's record (PATCH /v1/apps/{id} {"open_mode"}).
func (p *Plugin) handleSetLayout(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		UserID    string        `json:"user_id"`
		ChannelID string        `json:"channel_id"`
		Tiles     *[]layoutTile `json:"tiles"`
		Hidden    []layoutTile  `json:"hidden"`
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, maxLayoutBody+1))
	if err != nil || len(body) > maxLayoutBody || json.Unmarshal(body, &in) != nil {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON object {user_id, channel_id, tiles, hidden} of at most 64 KB")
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
	if in.Tiles == nil {
		fail(w, http.StatusBadRequest, "bad_request", "tiles is required: your tiles in order (and hidden: the rest of your tiles)")
		return
	}
	if len(*in.Tiles)+len(in.Hidden) > maxLayoutTiles {
		fail(w, http.StatusBadRequest, "bad_layout", fmt.Sprintf("at most %d tiles in tiles and hidden together", maxLayoutTiles))
		return
	}
	list := p.botApps(actor, in.UserID)
	apps := map[string]*appRecord{}
	ids := []string{}
	for _, a := range list {
		apps[a.ID] = a
		ids = append(ids, a.ID)
	}
	sort.Strings(ids)
	seen := map[string]bool{}
	tiles, problem := checkLayoutTiles("tiles", *in.Tiles, apps, seen)
	if problem == "" {
		in.Hidden, problem = checkLayoutTiles("hidden", in.Hidden, apps, seen)
	}
	if problem != "" {
		fail(w, http.StatusBadRequest, "bad_layout", problem)
		return
	}
	keys, _ := placeable(list)
	var missing []string
	for _, k := range keys {
		if !seen[k] {
			missing = append(missing, k)
		}
	}
	if len(missing) > 0 {
		fail(w, http.StatusBadRequest, "bad_layout", "put every tile of yours in tiles (shown, in order) or hidden: missing "+strings.Join(missing, ", "))
		return
	}
	// An app with a page whose icon is hidden and none of whose shown widgets opens it keeps its icon on the device.
	var warnings []string
	for _, a := range list {
		if !hasPage(a) || !seen["app:"+a.ID] {
			continue
		}
		shown, opens := false, false
		for _, t := range tiles {
			if t.App == a.ID && t.Tile == "app" {
				shown = true
			}
			if t.App == a.ID && t.Tile == "widget" {
				for _, wi := range headInfo(a).Widgets {
					if wi.ID == t.Widget && (wi.Opens == nil || *wi.Opens) {
						opens = true
					}
				}
			}
		}
		if !shown && !opens {
			warnings = append(warnings, "app:"+a.ID+" stays on the tab: its icon is hidden but no widget of it in tiles opens it (the person needs a way in)")
		}
	}
	hidden := in.Hidden
	if hidden == nil {
		hidden = []layoutTile{}
	}
	next, err := p.updateLayout(in.UserID, func(rec *layoutRecord) error {
		rev := 1
		if old := rec.Layouts[actor]; old != nil {
			rev = old.Rev + 1
		}
		if rec.Layouts == nil {
			rec.Layouts = map[string]*layoutRevision{}
		}
		rec.Layouts[actor] = &layoutRevision{Rev: rev, Bot: actor, SetAt: p.clock().UnixMilli(), Tiles: tiles, Hidden: hidden, Apps: ids}
		return nil
	})
	if err != nil {
		writeAppError(w, err)
		return
	}
	mine := next.Layouts[actor]
	p.API.PublishWebSocketEvent("app_changed", map[string]any{"app": "", "kind": "layout", "bot": actor, "rev": mine.Rev},
		&model.WebsocketBroadcast{UserId: in.UserID})
	out := map[string]any{"layout": mine, "devices": filterDevices(next.Devices, actor, apps)}
	if len(warnings) > 0 {
		out["warnings"] = warnings
	}
	writeJSON(w, http.StatusOK, out)
}

// filterDevices: the devices' reports as one bot may see them: its own apps' tiles and the Browser; other bots'
// tiles only as a count.
func filterDevices(devices []layoutDevice, bot string, apps map[string]*appRecord) []map[string]any {
	out := []map[string]any{}
	for _, d := range devices {
		tiles := []layoutTile{}
		others := 0
		for _, t := range d.Tiles {
			if t.Tile == "browser" || apps[t.App] != nil {
				tiles = append(tiles, t)
			} else {
				others++
			}
		}
		modes := map[string]string{}
		for app, mode := range d.OpenModes {
			if apps[app] != nil {
				modes[app] = mode
			}
		}
		changed := d.Changed
		if d.ChangedBy != nil {
			changed = d.ChangedBy[bot]
		}
		out = append(out, map[string]any{"device": d.Device, "platform": d.Platform, "reported_at": d.ReportedAt,
			"applied_rev": d.AppliedRev[bot], "changed_by_person": changed, "tiles": tiles, "open_modes": modes,
			"other_bots_tiles": others})
	}
	return out
}

// GET /v1/layout?user_id=: the bot's view: its last revision, each device's tab now, the tiles it can place.
func (p *Plugin) handleBotGetLayout(w http.ResponseWriter, actor, user string) {
	if !model.IsValidId(user) {
		fail(w, http.StatusBadRequest, "bad_request", "invalid user_id")
		return
	}
	caller, err := p.API.GetUser(actor)
	if err != nil || caller == nil || (!caller.IsBot && !p.config().AllowHumanCallers) {
		fail(w, http.StatusForbidden, "forbidden", "only bot accounts read a person's layout")
		return
	}
	list := p.botApps(actor, user)
	apps := map[string]*appRecord{}
	for _, a := range list {
		apps[a.ID] = a
	}
	if len(list) == 0 {
		// No app of this bot's for the person: nothing of theirs to see (their devices stay private).
		writeJSON(w, http.StatusOK, map[string]any{"layout": nil, "devices": []any{}, "tiles": placeableTiles(list)})
		return
	}
	rec, _, readErr := p.readLayout(user)
	if readErr != nil {
		writeAppError(w, readErr)
		return
	}
	var layout any
	if mine := rec.Layouts[actor]; mine != nil {
		layout = mine
	}
	writeJSON(w, http.StatusOK, map[string]any{"layout": layout, "devices": filterDevices(rec.Devices, actor, apps),
		"tiles": placeableTiles(list)})
}

// PUT /v1/layout/device: a device of the person says what its tab shows now.
func (p *Plugin) handleDeviceLayout(w http.ResponseWriter, r *http.Request, actor string) {
	var in layoutDevice
	body, err := io.ReadAll(io.LimitReader(r.Body, maxLayoutBody+1))
	if err != nil || len(body) > maxLayoutBody || json.Unmarshal(body, &in) != nil {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON object {device, platform, applied_revs, changed, tiles, open_modes}")
		return
	}
	in.Device = strings.TrimSpace(in.Device)
	if in.Device == "" || len(in.Device) > 64 {
		fail(w, http.StatusBadRequest, "bad_request", "device is required (at most 64 characters)")
		return
	}
	if len(in.Tiles) > maxLayoutTiles*2 {
		in.Tiles = in.Tiles[:maxLayoutTiles*2]
	}
	in.Platform = trimRunes(in.Platform, 16)
	if len(in.OpenModes) > maxLayoutTiles || len(in.AppliedRev) > 64 || len(in.ChangedBy) > 64 {
		fail(w, http.StatusBadRequest, "bad_request", "too many open_modes, applied_revs or changed_by entries")
		return
	}
	for i := range in.Tiles {
		t := &in.Tiles[i]
		t.Tile, t.App, t.Widget, t.Size = trimRunes(t.Tile, 8), trimRunes(t.App, 40), trimRunes(t.Widget, 40), trimRunes(t.Size, 2)
	}
	in.ReportedAt = p.clock().UnixMilli()
	if _, err := p.updateLayout(actor, func(rec *layoutRecord) error {
		devices := []layoutDevice{in}
		for _, d := range rec.Devices {
			if d.Device != in.Device {
				devices = append(devices, d)
			}
		}
		// Newest first; the oldest go.
		sort.SliceStable(devices, func(i, j int) bool { return devices[i].ReportedAt > devices[j].ReportedAt })
		if len(devices) > maxLayoutDevices {
			devices = devices[:maxLayoutDevices]
		}
		rec.Devices = devices
		return nil
	}); err != nil {
		writeAppError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
