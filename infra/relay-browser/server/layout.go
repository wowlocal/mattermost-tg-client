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
//
// A screen per device (plugin 0.12.1, docs/relay-apps-layout.md "2b"): a revision has a target (all, phone, tablet or
// device:<id>); a device applies, per bot, the most specific one for it. A tablet seen for the first time gets a
// generated revision (the phone's order, bigger widgets, widgets first); POST /v1/layout/generate makes one again.
//
//	POST /v1/layout/generate {user_id, channel_id, target}   bot: a generated revision for tablets or one device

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
// the tiles it hides, the apps it is about. Each bot has a revision per target and one counter across them; a device
// applies, per bot, the most specific revision for it once (its rev above the one applied there).
type layoutRevision struct {
	Rev    int          `json:"rev"`
	Bot    string       `json:"bot"`
	SetAt  int64        `json:"set_at"`
	Target string       `json:"target"`
	Tiles  []layoutTile `json:"tiles"`
	Hidden []layoutTile `json:"hidden"`
	// Apps: the bot's apps when it was set (the tiles and hidden cover all of theirs).
	Apps []string `json:"apps"`
	// OpenModes: per app, expand or fullscreen on the devices this revision applies to (over the app record's).
	OpenModes map[string]string `json:"open_modes,omitempty"`
	// WidgetsFirst: the dashboard order on those devices (nil: unchanged).
	WidgetsFirst *bool `json:"widgets_first,omitempty"`
	// Generated: the plugin made it (a new tablet, or the bot's generate).
	Generated bool `json:"generated,omitempty"`
	// TilesKept: open modes (and widgets_first) only; devices keep their arrangement. When it replaced a revision
	// with tiles, those come along and BaseRev is theirs: a device that has not applied BaseRev applies the tiles.
	TilesKept bool `json:"tiles_kept,omitempty"`
	BaseRev   int  `json:"base_rev,omitempty"`
}

const (
	targetAll    = "all"
	targetPhone  = "phone"
	targetTablet = "tablet"
	targetDevice = "device:"
)

// revisionKey: where a bot's revision for a target is kept (all: the bot's own key, as before 0.12.1).
func revisionKey(bot, target string) string {
	if target == "" || target == targetAll {
		return bot
	}
	return bot + "|" + target
}

// layoutScreen: a device's screen in points (dp), portrait.
type layoutScreen struct {
	W float64 `json:"w"`
	H float64 `json:"h"`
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
	// Form: phone or tablet; SizeClass: the Apps tab's width now (compact or regular); Screen: portrait points.
	Form      string        `json:"form,omitempty"`
	SizeClass string        `json:"size_class,omitempty"`
	Screen    *layoutScreen `json:"screen,omitempty"`
	Model     string        `json:"model,omitempty"`
}

type layoutRecord struct {
	// Layouts: per bot and target (revisionKey).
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
		if out[i].Bot != out[j].Bot {
			return out[i].Bot < out[j].Bot
		}
		return out[i].Rev < out[j].Rev
	})
	for _, l := range out {
		if l.Target == "" {
			l.Target = targetAll
		}
	}
	return out
}

// layoutsFor: what a person's device gets: every revision for a build that knows targets, else everyone's only.
func (r *layoutRecord) layoutsFor(targets bool) []*layoutRevision {
	all := r.sortedLayouts()
	if targets {
		return all
	}
	out := []*layoutRevision{}
	for _, l := range all {
		if l.Target == targetAll && !l.TilesKept {
			out = append(out, l)
		}
	}
	return out
}

// botRevisions: one bot's revisions, by rev.
func (r *layoutRecord) botRevisions(bot string) []*layoutRevision {
	var out []*layoutRevision
	for _, l := range r.sortedLayouts() {
		if l.Bot == bot {
			out = append(out, l)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Rev < out[j].Rev })
	return out
}

// nextRev: one counter per bot across its targets.
func (r *layoutRecord) nextRev(bot string) int {
	rev := 0
	for _, l := range r.Layouts {
		if l.Bot == bot && l.Rev > rev {
			rev = l.Rev
		}
	}
	return rev + 1
}

func (r *layoutRecord) device(id string) *layoutDevice {
	for i := range r.Devices {
		if r.Devices[i].Device == id {
			return &r.Devices[i]
		}
	}
	return nil
}

// effective: the bot's revision a device applies (its own, its form's, everyone's).
func (r *layoutRecord) effective(bot string, d *layoutDevice) *layoutRevision {
	if d != nil {
		if l := r.Layouts[revisionKey(bot, targetDevice+d.Device)]; l != nil {
			return l
		}
		if d.Form != "" {
			if l := r.Layouts[revisionKey(bot, d.Form)]; l != nil {
				return l
			}
		}
	}
	return r.Layouts[revisionKey(bot, targetAll)]
}

// store keeps a bot's new revision and drops its narrower ones that it covers (the newest wins): all covers every
// other target; phone or tablet covers the devices that reported that form.
func (r *layoutRecord) store(l *layoutRevision) {
	if r.Layouts == nil {
		r.Layouts = map[string]*layoutRevision{}
	}
	if l.TilesKept {
		r.storeKept(l)
		return
	}
	for key, old := range r.Layouts {
		if old.Bot != l.Bot || key == revisionKey(l.Bot, l.Target) {
			continue
		}
		switch l.Target {
		case targetAll:
			delete(r.Layouts, key)
		case targetPhone, targetTablet:
			if strings.HasPrefix(old.Target, targetDevice) {
				if d := r.device(strings.TrimPrefix(old.Target, targetDevice)); d == nil || d.Form == l.Target {
					delete(r.Layouts, key)
				}
			}
		}
	}
	r.Layouts[revisionKey(l.Bot, l.Target)] = l
}

// storeKept keeps an open-modes-only revision (open_modes, widgets_first): every arrangement stays. The revision at
// its target and each narrower one it covers (the devices of that form, or every other target for all) take its open
// modes over theirs and its widgets_first, as a new revision each (a device applies the most specific one): with the
// tiles of the one it replaces, and base_rev, so a device that has not applied those tiles yet still does, and one
// that has applies only the modes.
func (r *layoutRecord) storeKept(l *layoutRevision) {
	merged := func(old *layoutRevision, rev int) *layoutRevision {
		next := *l
		next.Rev = rev
		next.Target = old.Target
		next.Tiles, next.Hidden, next.Apps, next.Generated = old.Tiles, old.Hidden, old.Apps, old.Generated
		// Never null in JSON (devices decode lists).
		if next.Tiles == nil {
			next.Tiles = []layoutTile{}
		}
		if next.Hidden == nil {
			next.Hidden = []layoutTile{}
		}
		if next.Apps == nil {
			next.Apps = l.Apps
		}
		next.BaseRev = old.Rev
		if old.TilesKept {
			next.BaseRev = old.BaseRev
		}
		if next.WidgetsFirst == nil {
			next.WidgetsFirst = old.WidgetsFirst
		}
		modes := map[string]string{}
		for app, mode := range old.OpenModes {
			modes[app] = mode
		}
		for app, mode := range l.OpenModes {
			if mode == "" {
				delete(modes, app)
			} else {
				modes[app] = mode
			}
		}
		next.OpenModes = nil
		if len(modes) > 0 {
			next.OpenModes = modes
		}
		return &next
	}
	key := revisionKey(l.Bot, l.Target)
	var covered []string
	for k, old := range r.Layouts {
		if old.Bot != l.Bot || k == key {
			continue
		}
		switch l.Target {
		case targetAll:
			covered = append(covered, k)
		case targetPhone, targetTablet:
			if strings.HasPrefix(old.Target, targetDevice) {
				if d := r.device(strings.TrimPrefix(old.Target, targetDevice)); d != nil && d.Form == l.Target {
					covered = append(covered, k)
				}
			}
		}
	}
	sort.Strings(covered)
	if old := r.Layouts[key]; old != nil {
		r.Layouts[key] = merged(old, l.Rev)
	} else {
		r.Layouts[key] = merged(&layoutRevision{Target: l.Target}, l.Rev)
		r.Layouts[key].BaseRev = 0
	}
	for _, k := range covered {
		r.Layouts[k] = merged(r.Layouts[k], r.nextRev(l.Bot))
	}
}

// parseTarget: all (also empty), phone, tablet, device:<id> or a bare id of a device that reported; the device's
// report, for a device target.
func (r *layoutRecord) parseTarget(in string) (string, *layoutDevice, string) {
	in = strings.TrimSpace(in)
	switch strings.ToLower(in) {
	case "", targetAll:
		return targetAll, nil, ""
	case targetPhone, targetTablet:
		return strings.ToLower(in), nil, ""
	}
	id := strings.TrimPrefix(in, targetDevice)
	if d := r.device(id); d != nil {
		return targetDevice + id, d, ""
	}
	return "", nil, "target " + in + " is not all, phone, tablet or one of the person's devices (relay_apps_layout get lists them)"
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
		writeJSON(w, http.StatusOK, map[string]any{"layouts": rec.layoutsFor(r.URL.Query().Get("layout_targets") == "1")})
	case path == "/v1/layout" && r.Method == http.MethodPut:
		p.handleSetLayout(w, r, actor)
	case path == "/v1/layout/generate" && r.Method == http.MethodPost:
		p.handleGenerateLayout(w, r, actor)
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
		UserID       string             `json:"user_id"`
		ChannelID    string             `json:"channel_id"`
		Target       string             `json:"target"`
		Tiles        *[]layoutTile      `json:"tiles"`
		Hidden       []layoutTile       `json:"hidden"`
		OpenModes    map[string]*string `json:"open_modes"`
		WidgetsFirst *bool              `json:"widgets_first"`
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
	current, _, err := p.readLayout(in.UserID)
	if err != nil {
		writeAppError(w, err)
		return
	}
	target, _, problem := current.parseTarget(in.Target)
	if problem != "" {
		fail(w, http.StatusBadRequest, "bad_layout", problem)
		return
	}
	// Open modes (and widgets_first) only: the devices keep their arrangement.
	kept := in.Tiles == nil && len(in.Hidden) == 0 && (len(in.OpenModes) > 0 || in.WidgetsFirst != nil)
	if in.Tiles == nil && !kept {
		fail(w, http.StatusBadRequest, "bad_request", "tiles is required: your tiles in order (and hidden: the rest of your tiles); or only open_modes / widgets_first, to keep the arrangement")
		return
	}
	if kept {
		empty := []layoutTile{}
		in.Tiles = &empty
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
	modes := map[string]string{}
	// null clears an app's mode from these devices' revisions (kept as "" until stored).
	for app, mode := range in.OpenModes {
		if apps[app] == nil {
			fail(w, http.StatusBadRequest, "bad_layout", "open_modes."+app+" is not one of your apps for this person (relay_app_list)")
			return
		}
		value := ""
		if mode != nil {
			value = *mode
		}
		if value != "" && value != openModeExpand && value != openModeFull {
			fail(w, http.StatusBadRequest, "bad_layout", "open_modes."+app+" must be expand, fullscreen or null")
			return
		}
		modes[app] = value
	}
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
		if !seen[k] && !kept {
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
	// A pin ("Always Show" on a device) is the person's standing instruction: it survives this revision.
	hiddenKeys := make([]string, 0, len(in.Hidden))
	for _, t := range in.Hidden {
		hiddenKeys = append(hiddenKeys, t.key())
	}
	pinned := p.pinnedOnDevices(in.UserID, hiddenKeys)
	for _, k := range hiddenKeys {
		if names := pinned[k]; len(names) > 0 {
			warnings = append(warnings, k+" stays shown on "+strings.Join(names, ", ")+": the person pinned it there (Always Show), and a pin beats your layout")
		}
	}
	hidden := in.Hidden
	if hidden == nil {
		hidden = []layoutTile{}
	}
	set := map[string]string{}
	for app, mode := range modes {
		if mode != "" {
			set[app] = mode
		}
	}
	if !kept {
		modes = set
	}
	if len(modes) == 0 {
		modes = nil
	}
	next, err := p.updateLayout(in.UserID, func(rec *layoutRecord) error {
		// The device a target names may have gone since the first read.
		if again, _, problem := rec.parseTarget(in.Target); problem != "" || again != target {
			return badLayout(problem)
		}
		rec.store(&layoutRevision{Rev: rec.nextRev(actor), Bot: actor, SetAt: p.clock().UnixMilli(), Target: target, Tiles: tiles,
			Hidden: hidden, Apps: ids, OpenModes: modes, WidgetsFirst: in.WidgetsFirst, TilesKept: kept})
		return nil
	})
	if err != nil {
		if bad, ok := err.(badLayout); ok {
			fail(w, http.StatusBadRequest, "bad_layout", string(bad))
			return
		}
		writeAppError(w, err)
		return
	}
	mine := next.Layouts[revisionKey(actor, target)]
	// A kept revision may have refreshed narrower ones with higher revs: the event names the highest.
	p.API.PublishWebSocketEvent("app_changed", map[string]any{"app": "", "kind": "layout", "bot": actor, "rev": next.nextRev(actor) - 1},
		&model.WebsocketBroadcast{UserId: in.UserID})
	out := map[string]any{"layout": mine, "layouts": next.botRevisions(actor), "devices": filterDevices(next, actor, apps)}
	if len(warnings) > 0 {
		out["warnings"] = warnings
	}
	writeJSON(w, http.StatusOK, out)
}

// filterDevices: the devices' reports as one bot may see them: its own apps' tiles and the Browser; other bots'
// tiles only as a count.
func filterDevices(rec *layoutRecord, bot string, apps map[string]*appRecord) []map[string]any {
	out := []map[string]any{}
	for i := range rec.Devices {
		d := rec.Devices[i]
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
		effective := 0
		if l := rec.effective(bot, &d); l != nil {
			effective = l.Rev
		}
		form := d.Form
		if form == "" {
			form = "unknown"
		}
		entry := map[string]any{"device": d.Device, "platform": d.Platform, "form": form, "size_class": d.SizeClass,
			"model": d.Model, "reported_at": d.ReportedAt, "applied_rev": d.AppliedRev[bot], "effective_rev": effective,
			"changed_by_person": changed, "tiles": tiles, "open_modes": modes, "other_bots_tiles": others}
		if d.Screen != nil {
			entry["screen"] = d.Screen
		}
		out = append(out, entry)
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
		writeJSON(w, http.StatusOK, map[string]any{"layout": nil, "layouts": []any{}, "devices": []any{}, "tiles": placeableTiles(list)})
		return
	}
	rec, _, readErr := p.readLayout(user)
	if readErr != nil {
		writeAppError(w, readErr)
		return
	}
	// layout: the newest (any target); layouts: every target's.
	var layout any
	mine := rec.botRevisions(actor)
	if len(mine) > 0 {
		layout = mine[len(mine)-1]
	} else {
		mine = []*layoutRevision{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"layout": layout, "layouts": mine, "devices": filterDevices(rec, actor, apps),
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
	switch in.Form {
	case targetPhone, targetTablet:
	default:
		in.Form = ""
	}
	if in.SizeClass != "compact" && in.SizeClass != "regular" {
		in.SizeClass = ""
	}
	in.Model = trimRunes(in.Model, 40)
	if in.Screen != nil && (in.Screen.W <= 0 || in.Screen.H <= 0 || in.Screen.W > 10000 || in.Screen.H > 10000) {
		in.Screen = nil
	}
	in.ReportedAt = p.clock().UnixMilli()
	// A tablet seen for the first time gets a generated screen from each bot with apps for the person (unless that
	// bot has one for tablets or this device already).
	var botsApps map[string][]*appRecord
	if in.Form == targetTablet {
		if known, _, err := p.readLayout(actor); err == nil && known.device(in.Device) == nil {
			botsApps = p.appsByBot(actor)
		}
	}
	var generated []*layoutRevision
	if _, err := p.updateLayout(actor, func(rec *layoutRecord) error {
		generated = nil
		if in.Form == targetTablet && rec.device(in.Device) == nil {
			for bot, apps := range botsApps {
				if hasArrangement(rec.Layouts[revisionKey(bot, targetTablet)]) || hasArrangement(rec.Layouts[revisionKey(bot, targetDevice+in.Device)]) {
					continue
				}
				l := generateLayout(rec, bot, apps, targetDevice+in.Device, screenWidth(&in), p.clock().UnixMilli())
				rec.store(l)
				generated = append(generated, l)
			}
		}
		// What a report leaves out (the screen, the model) stays from the last one.
		if old := rec.device(in.Device); old != nil {
			if in.Screen == nil {
				in.Screen = old.Screen
			}
			if in.Model == "" {
				in.Model = old.Model
			}
			if in.Form == "" {
				in.Form = old.Form
			}
		}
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
		// A device that is gone (dropped from the newest 8) takes its own revisions with it.
		for key, l := range rec.Layouts {
			if strings.HasPrefix(l.Target, targetDevice) && rec.device(strings.TrimPrefix(l.Target, targetDevice)) == nil {
				delete(rec.Layouts, key)
			}
		}
		return nil
	}); err != nil {
		writeAppError(w, err)
		return
	}
	for _, l := range generated {
		p.API.PublishWebSocketEvent("app_changed", map[string]any{"app": "", "kind": "layout", "bot": l.Bot, "rev": l.Rev},
			&model.WebsocketBroadcast{UserId: actor})
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "generated": len(generated)})
}

// appsByBot: the person's live apps, per bot that made them.
func (p *Plugin) appsByBot(user string) map[string][]*appRecord {
	out := map[string][]*appRecord{}
	for _, id := range p.appIDs(user) {
		rec, _, err := p.readApp(id)
		if err != nil || rec == nil || rec.Deleted || rec.Bot == "" {
			continue
		}
		out[rec.Bot] = append(out[rec.Bot], rec)
	}
	return out
}

// hasArrangement: a revision that places tiles (not an open-modes-only one with nothing under it).
func hasArrangement(l *layoutRevision) bool {
	return l != nil && (!l.TilesKept || l.BaseRev > 0)
}

func screenWidth(d *layoutDevice) float64 {
	if d == nil || d.Screen == nil {
		return 1024
	}
	return d.Screen.W
}

// generateLayout: a tablet's screen from the phone's (docs/relay-apps-layout.md "A generated screen for a new
// tablet"): the newest phone report's order of the bot's tiles (else its phone revision's, else the placeable order),
// what the phone's revision hides stays hidden, tiles the phone never saw go last; the first widget at its biggest
// size, widgets 2–4 one size up (only the first one size up under 900 pt); widgets first.
func generateLayout(rec *layoutRecord, bot string, apps []*appRecord, target string, width float64, now int64) *layoutRevision {
	keys, info := placeable(apps)
	ids := []string{}
	byID := map[string]*appRecord{}
	for _, a := range apps {
		ids = append(ids, a.ID)
		byID[a.ID] = a
	}
	sort.Strings(ids)
	ours := map[string]bool{"browser": true}
	for _, k := range keys {
		ours[k] = true
	}
	var phone *layoutDevice
	for i := range rec.Devices {
		if rec.Devices[i].Form == targetPhone {
			phone = &rec.Devices[i]
			break
		}
	}
	phoneRev := rec.Layouts[revisionKey(bot, targetPhone)]
	if !hasArrangement(phoneRev) {
		phoneRev = rec.Layouts[revisionKey(bot, targetAll)]
	}
	if !hasArrangement(phoneRev) {
		phoneRev = nil
	}
	hidden := []layoutTile{}
	isHidden := map[string]bool{}
	if phoneRev != nil {
		for _, t := range phoneRev.Hidden {
			if ours[t.key()] && t.Tile != "browser" {
				hidden = append(hidden, layoutTile{Tile: t.Tile, App: t.App, Widget: t.Widget})
				isHidden[t.key()] = true
			}
		}
	}
	var order []layoutTile
	switch {
	case phone != nil:
		order = phone.Tiles
	case phoneRev != nil:
		order = phoneRev.Tiles
	}
	tiles := []layoutTile{}
	placed := map[string]bool{}
	for _, t := range order {
		k := t.key()
		if !ours[k] || isHidden[k] || placed[k] {
			continue
		}
		placed[k] = true
		tiles = append(tiles, t)
	}
	for _, k := range keys {
		if placed[k] || isHidden[k] {
			continue
		}
		i := info[k]
		t := layoutTile{Tile: fmt.Sprint(i["tile"]), App: fmt.Sprint(i["app"])}
		if t.Tile == "widget" {
			t.Widget = fmt.Sprint(i["widget"])
			t.Size = fmt.Sprint(i["default"])
		}
		placed[k] = true
		tiles = append(tiles, t)
	}
	// Sizes for the width.
	n := 0
	for i := range tiles {
		t := &tiles[i]
		if t.Tile != "widget" {
			continue
		}
		sizes, _ := info[t.key()]["sizes"].([]string)
		if !containsString(sizes, t.Size) && len(sizes) > 0 {
			t.Size = fmt.Sprint(info[t.key()]["default"])
		}
		n++
		switch {
		case n == 1 && width >= 900 && len(sizes) > 0:
			t.Size = sizes[len(sizes)-1]
		case n == 1 || (n <= 4 && width >= 900):
			t.Size = nextSize(sizes, t.Size)
		}
	}
	yes := true
	return &layoutRevision{Bot: bot, Rev: rec.nextRev(bot), SetAt: now, Target: target, Tiles: tiles, Hidden: hidden, Apps: ids,
		WidgetsFirst: &yes, Generated: true}
}

func containsString(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

// nextSize: one size up (s, m, l) if the widget has it.
func nextSize(sizes []string, size string) string {
	order := []string{"s", "m", "l"}
	for i, s := range order {
		if s == size {
			for _, up := range order[i+1:] {
				if containsString(sizes, up) {
					return up
				}
			}
		}
	}
	return size
}

// POST /v1/layout/generate {user_id, channel_id, target}: the bot asks for a generated screen for tablets, or one
// device (the person's "redo the iPad screen").
func (p *Plugin) handleGenerateLayout(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		UserID    string `json:"user_id"`
		ChannelID string `json:"channel_id"`
		Target    string `json:"target"`
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, maxLayoutBody+1))
	if err != nil || len(body) > maxLayoutBody || json.Unmarshal(body, &in) != nil {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON object {user_id, channel_id, target}")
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
	list := p.botApps(actor, in.UserID)
	if len(list) == 0 {
		fail(w, http.StatusBadRequest, "bad_layout", "you have no apps for this person")
		return
	}
	apps := map[string]*appRecord{}
	for _, a := range list {
		apps[a.ID] = a
	}
	var mine *layoutRevision
	next, err := p.updateLayout(in.UserID, func(rec *layoutRecord) error {
		target, device, problem := rec.parseTarget(in.Target)
		if problem != "" {
			return badLayout(problem)
		}
		if target == targetAll || target == targetPhone {
			return badLayout("generate is for tablet or one device (target: tablet or a device id); set the phone's with action set")
		}
		width := 0.0
		if device != nil {
			width = screenWidth(device)
		} else {
			for i := range rec.Devices {
				if rec.Devices[i].Form == targetTablet && screenWidth(&rec.Devices[i]) > width {
					width = screenWidth(&rec.Devices[i])
				}
			}
			if width == 0 {
				width = 1024
			}
		}
		mine = generateLayout(rec, actor, list, target, width, p.clock().UnixMilli())
		rec.store(mine)
		return nil
	})
	if err != nil {
		if bad, ok := err.(badLayout); ok {
			fail(w, http.StatusBadRequest, "bad_layout", string(bad))
			return
		}
		writeAppError(w, err)
		return
	}
	p.API.PublishWebSocketEvent("app_changed", map[string]any{"app": "", "kind": "layout", "bot": actor, "rev": mine.Rev},
		&model.WebsocketBroadcast{UserId: in.UserID})
	writeJSON(w, http.StatusOK, map[string]any{"layout": mine, "layouts": next.botRevisions(actor), "devices": filterDevices(next, actor, apps)})
}

type badLayout string

func (b badLayout) Error() string { return string(b) }
