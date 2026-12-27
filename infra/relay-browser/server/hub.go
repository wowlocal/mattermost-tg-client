package main

// The Hub (docs/relay-nav-activity-hub.md §5, plugin 0.13.0): a pull-down panel of small, glanceable, read-only
// widgets that bots place for a person. Each widget is Telegram-format widget HTML (≤ 32 KB) with data (the
// runtime's publicData, JSON ≤ 1024 bytes), optionally from a template (stat | progress | list) whose fields Android
// draws natively. The person removes a widget (a tombstone for 7 days) or mutes a bot; order and size are per device.
//
//	GET    /v1/hub?user_id=&channel_id=             bot: {widgets (its own), muted, removed, removed_until, scenes, limits}
//	GET    /v1/hub                                  person: {widgets (all bots; muted ones flagged), muted_bots, rev}
//	GET    /v1/hub/widgets/{bot}/{slug}/html        person or that bot (?user_id=): text/html, ETag = html_rev
//	POST   /v1/hub/widgets {user_id, channel_id, slug, title, html, data?, template?, fields?, size?, sizes?, link?,
//	                        visual?, live?, stale_after?, expires_at?|expires_in?, relevance?, after_removal?}
//	                                                bot: create or replace → {ok, widget, created, visible, muted,
//	                                                warning?}
//	PATCH  /v1/hub/widgets/{slug} {user_id, channel_id, data?, fields?, html?, template?, title?, size?, sizes?, link?,
//	                        visual?, live?, stale_after?, expires_at?|expires_in?, relevance?, if_data_rev?}
//	                                                bot → {ok, widget, visible, muted, warning?}; 429 {retry_after}
//	                                                for data faster than one update per 2 s per widget
//	DELETE /v1/hub/widgets/{slug}?user_id=&channel_id=   bot
//	DELETE /v1/hub/widgets/{bot}/{slug}             person: remove (tombstone 7 d)
//	PUT    /v1/hub/widgets/{bot}/{slug}/live {fields, age_ms}
//	                                                person (a device's check of a live card, plugin 0.16.6)
//	                                                → {ok, checked_at, data_rev, changed} | {ok, stale, checked_at};
//	                                                429 {retry_after} faster than one per 20 s per widget
//	PUT    /v1/hub/mute {bot, muted}                person
//	plugin → WS custom_org.relaychat.browser_hub_changed {bot, slug, id, kind: post|update|remove|mute, rev,
//	                                                data_rev?, data?, fields?, html_rev?, meta?, by?, muted?}
//	                                                (a device's live write: kind update, data_rev, checked_at,
//	                                                fields?, data?, and no rev: the person's rev does not move)
//
// Live cards (docs/relay-hub-live.md, plugin 0.16.6, feature hub_live): a template widget's meta may name an Apps
// widget of the same bot and person as its source (live: {app, widget, every}); the person's devices run it and write
// the card's fields with PUT …/live, which stamps checked_at (the server's now − age_ms). Bot writes never move it.
//
// Storage: hub:<user> (the index, compare-and-set) holds each widget's meta without html or data, the muted bots and
// the tombstones; hubw:<user>:<bot>:<slug> holds {html, html_rev, data, fields, data_rev}, so a data tick never
// touches the index; hubrev:<user> is the person's monotonic rev (every change the person can see moves it);
// hubseq:<user> gives every html_rev and data_rev, so neither repeats for a person, a widget posted again after a
// remove included (devices cache html by id and html_rev).

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/mattermost/mattermost/server/public/model"
	"github.com/wowlocal/mattermost-tg-client/relay-browser/relevance"
)

const (
	hubMaxPerBot    = 6
	hubMaxPerPerson = 24
	hubMaxHTML      = 32 << 10
	hubMaxData      = 1024
	// hubMaxRelevance: a widget's compiled relevance spec (relevance/SPEC.md; was 2 KB of opaque hints in 0.13.0).
	hubMaxRelevance = 8 << 10
	hubMaxBody      = 64 << 10
	hubMaxTitle     = 60
	hubMaxURL       = 2048
	hubDataEvery    = 2 * time.Second
	hubTombstone    = 7 * 24 * time.Hour
	hubMaxStale     = 30 * 24 * 3600
	hubMaxExpiry    = 365 * 24 * 3600
	hubMaxSpark     = 12
	hubMaxSteps     = 6
	hubMaxRows      = 4
	// Live cards: how often a device checks the source (seconds: default and bounds), and its write rate per widget.
	hubLiveEvery      = 900
	hubLiveMinEvery   = 300
	hubLiveMaxEvery   = 24 * 3600
	hubLiveWriteEvery = 20 * time.Second
)

var (
	hubTemplates = map[string]bool{"stat": true, "progress": true, "list": true}
	hubTones     = map[string]bool{"neutral": true, "ok": true, "warn": true, "bad": true, "info": true}
	hubStates    = map[string]bool{"ok": true, "warn": true, "bad": true, "info": true}
	hubTrends    = map[string]bool{"up": true, "down": true, "flat": true}
	hubSizes     = map[string]bool{"s": true, "m": true}
)

// hubLink: what a tap on the tile opens; exactly one of chat (the bot's DM, the default), post, app (+path), url.
// Open (plugin 0.23.0, feature link_open) says how a url opens on the device: in_app (Relay's browser, also when
// absent), external (the system browser) or app (a deep link into another app); a url that is not http(s) (tel:,
// mailto:, an app's own scheme) always opens in its app (docs/relay-inline-widgets.md, "Links").
type hubLink struct {
	Chat bool   `json:"chat,omitempty"`
	Post string `json:"post,omitempty"`
	App  string `json:"app,omitempty"`
	Path string `json:"path,omitempty"`
	URL  string `json:"url,omitempty"`
	Open string `json:"open,omitempty"`
}

// hubLinkSchemesRefused: what a card's link may never open (code or local data in the client).
var hubLinkSchemesRefused = map[string]bool{"javascript": true, "data": true, "file": true, "about": true, "blob": true,
	"vbscript": true, "content": true, "intent": true, "ftp": true, "ws": true, "wss": true}

// hubMeta: a widget in the person's index (no html, no data). Visual: the card's leading picture (plugin 0.16.4,
// feature hub_visual): {icon: <emoji>} or {chart: spark | bars | ring} drawn by the device from the template's fields;
// none: the card has no leading slot.
type hubMeta struct {
	ID         string          `json:"id"`
	Bot        string          `json:"bot"`
	ChannelID  string          `json:"channel_id"`
	Slug       string          `json:"slug"`
	Title      string          `json:"title"`
	Size       string          `json:"size"`
	Sizes      []string        `json:"sizes"`
	Link       hubLink         `json:"link"`
	Template   string          `json:"template,omitempty"`
	Visual     json.RawMessage `json:"visual,omitempty"`
	StaleAfter int             `json:"stale_after,omitempty"`
	ExpiresAt  int64           `json:"expires_at,omitempty"`
	Relevance  json.RawMessage `json:"relevance,omitempty"`
	CreatedAt  int64           `json:"created_at"`
	UpdatedAt  int64           `json:"updated_at"`
	// Born: a number from the person's counter (hubseq) given when the slug is created, so a PATCH can tell a widget
	// removed and posted again within the same millisecond from the one it read. 0 on widgets from before it.
	Born int `json:"born,omitempty"`
	// Live: the Apps widget whose runs on the person's devices write this card's fields (plugin 0.16.6); template
	// widgets only.
	Live *hubLive `json:"live,omitempty"`
}

// hubLive: a live card's source, an Apps widget of the same bot for the same person, checked every Every seconds.
type hubLive struct {
	App    string `json:"app"`
	Widget string `json:"widget"`
	Every  int    `json:"every"`
}

// key: the source (app and widget) without the period; "" for none.
func (l *hubLive) key() string {
	if l == nil {
		return ""
	}
	return l.App + "/" + l.Widget
}

func (m *hubMeta) expired(now int64) bool { return m.ExpiresAt > 0 && m.ExpiresAt <= now }

// hubIndex: hub:<user>.
type hubIndex struct {
	// Widgets: bot → slug → meta.
	Widgets map[string]map[string]*hubMeta `json:"widgets,omitempty"`
	Muted   []string                       `json:"muted,omitempty"`
	// Removed: "<bot>/<slug>" → until (ms): the person removed it; the bot's re-post is refused until then.
	Removed map[string]int64 `json:"removed,omitempty"`
	// Scenes: bot → its compiled Hub scenes (relevance/SPEC.md §4, PUT /v1/hub/scenes).
	Scenes map[string]json.RawMessage `json:"scenes,omitempty"`
}

func (x *hubIndex) muted(bot string) bool {
	for _, b := range x.Muted {
		if b == bot {
			return true
		}
	}
	return false
}

func (x *hubIndex) count() int {
	n := 0
	for _, m := range x.Widgets {
		n += len(m)
	}
	return n
}

func (x *hubIndex) get(bot, slug string) *hubMeta {
	if x.Widgets[bot] == nil {
		return nil
	}
	return x.Widgets[bot][slug]
}

func (x *hubIndex) remove(bot, slug string) {
	if x.Widgets[bot] == nil {
		return
	}
	delete(x.Widgets[bot], slug)
	if len(x.Widgets[bot]) == 0 {
		delete(x.Widgets, bot)
	}
}

// purge drops expired widgets and tombstones; the widgets dropped (their bodies are deleted by the caller).
func (x *hubIndex) purge(now int64) []*hubMeta {
	var gone []*hubMeta
	for bot, m := range x.Widgets {
		for slug, w := range m {
			if w.expired(now) {
				gone = append(gone, w)
				delete(m, slug)
			}
		}
		if len(m) == 0 {
			delete(x.Widgets, bot)
		}
	}
	for k, until := range x.Removed {
		if until <= now {
			delete(x.Removed, k)
		}
	}
	return gone
}

// hubBody: hubw:<user>:<bot>:<slug>.
type hubBody struct {
	HTML    string          `json:"html"`
	HTMLRev int             `json:"html_rev"`
	Data    json.RawMessage `json:"data,omitempty"`
	Fields  json.RawMessage `json:"fields,omitempty"`
	DataRev int             `json:"data_rev"`
	// DataAt: the last data write (ms), for the 2 s coalescing.
	DataAt    int64 `json:"data_at,omitempty"`
	UpdatedAt int64 `json:"updated_at"`
	// Born: the meta's Born when the body was last posted, so a device write never lands in a widget removed and
	// posted again meanwhile (0 on bodies from before 0.16.6: not compared).
	Born int `json:"born,omitempty"`
	// Live: the source (hubLive.key) the body's checks belong to; a device write is refused when the meta's differs.
	Live string `json:"live,omitempty"`
	// CheckedAt: when a device last confirmed the fields from the live source (ms, the server's stamp). Only device
	// writes set it; a re-post or a new source clears it.
	CheckedAt int64 `json:"checked_at,omitempty"`
	// DeviceAt: the last accepted device write (ms, the server's clock), for the 20 s limit.
	DeviceAt int64 `json:"device_at,omitempty"`
}

func hubKey(user string) string                { return "hub:" + user }
func hubRevKey(user string) string             { return "hubrev:" + user }
func hubBodyKey(user, bot, slug string) string { return "hubw:" + user + ":" + bot + ":" + slug }
func hubWidgetID(bot, slug string) string      { return bot + "." + slug }

func (p *Plugin) readHub(user string) (*hubIndex, []byte, error) {
	raw, err := p.kvGet(hubKey(user))
	if err != nil {
		return nil, nil, err
	}
	x := &hubIndex{}
	if raw != nil {
		if err := json.Unmarshal(raw, x); err != nil {
			return nil, nil, err
		}
	}
	return x, raw, nil
}

// updateHub changes the person's index by compare-and-set (20 tries). change returns an error to leave it as is;
// errHubUnchanged leaves it as is without an error.
func (p *Plugin) updateHub(user string, change func(x *hubIndex) error) (*hubIndex, error) {
	for range 20 {
		x, raw, err := p.readHub(user)
		if err != nil {
			return nil, err
		}
		if err := change(x); err != nil {
			if err == errHubUnchanged {
				return x, nil
			}
			return nil, err
		}
		value, err := json.Marshal(x)
		if err != nil {
			return nil, err
		}
		ok, err := p.kvSet(hubKey(user), raw, value, 0)
		if err != nil {
			return nil, err
		}
		if ok {
			return x, nil
		}
	}
	return nil, errContention
}

var errHubUnchanged = &appError{http.StatusOK, "unchanged", ""}

// errHubGone: a widget's body is missing (removed meanwhile).
var errHubGone = &appError{http.StatusNotFound, "hub_widget_not_found", "the widget was removed meanwhile"}

// errHubReplaced: a widget was removed and posted again under the same slug since it was read.
var errHubReplaced = &appError{http.StatusConflict, "replaced", "the widget was removed and posted again meanwhile: read it again (relay_hub_list)"}

func (p *Plugin) readHubBody(user, bot, slug string) (*hubBody, []byte, error) {
	raw, err := p.kvGet(hubBodyKey(user, bot, slug))
	if err != nil || raw == nil {
		return nil, nil, err
	}
	b := &hubBody{}
	if err := json.Unmarshal(raw, b); err != nil {
		return nil, nil, err
	}
	return b, raw, nil
}

// updateHubBody changes a widget's body by compare-and-set (20 tries); change gets an empty body when there is none.
func (p *Plugin) updateHubBody(user, bot, slug string, change func(b *hubBody) error) (*hubBody, error) {
	for range 20 {
		b, raw, err := p.readHubBody(user, bot, slug)
		if err != nil {
			return nil, err
		}
		if b == nil {
			b = &hubBody{}
		}
		if err := change(b); err != nil {
			return nil, err
		}
		value, err := json.Marshal(b)
		if err != nil {
			return nil, err
		}
		ok, err := p.kvSet(hubBodyKey(user, bot, slug), raw, value, 0)
		if err != nil {
			return nil, err
		}
		if ok {
			return b, nil
		}
	}
	return nil, errContention
}

func hubSeqKey(user string) string { return "hubseq:" + user }

// nextHubSeq draws the next number for a widget's html_rev or data_rev from the person's counter (hubseq:<user>), so
// a rev is never given twice for a person: a widget removed and posted again under the same slug never repeats an
// html_rev a device cached for the old one (devices key the html by id and html_rev). The counter starts above the
// person's Hub rev, which moved with every rev a 0.13.0 plugin gave (those counted up from 1 per widget).
func (p *Plugin) nextHubSeq(user string) (int, error) {
	for range 20 {
		raw, err := p.kvGet(hubSeqKey(user))
		if err != nil {
			return 0, err
		}
		n, _ := strconv.ParseInt(string(raw), 10, 64)
		if raw == nil {
			n = p.hubRev(user)
		}
		next := []byte(strconv.FormatInt(n+1, 10))
		ok, err := p.kvSet(hubSeqKey(user), raw, next, 0)
		if err != nil {
			return 0, err
		}
		if ok {
			return int(n + 1), nil
		}
	}
	return 0, errContention
}

// hubSeqDraw: one number per write attempt, drawn on first use (an attempt that changes both revs gives both the
// same number; a retried attempt draws again, leaving a gap).
func (p *Plugin) hubSeqDraw(user string) func() (int, error) {
	n := 0
	return func() (int, error) {
		if n > 0 {
			return n, nil
		}
		var err error
		n, err = p.nextHubSeq(user)
		return n, err
	}
}

// bumpHubRev moves the person's monotonic Hub rev; the new value.
func (p *Plugin) bumpHubRev(user string) int64 {
	for range 20 {
		raw, err := p.kvGet(hubRevKey(user))
		if err != nil {
			break
		}
		n, _ := strconv.ParseInt(string(raw), 10, 64)
		next := []byte(strconv.FormatInt(n+1, 10))
		if ok, err := p.kvSet(hubRevKey(user), raw, next, 0); err == nil && ok {
			return n + 1
		}
	}
	return p.hubRev(user)
}

func (p *Plugin) hubRev(user string) int64 {
	raw, _ := p.kvGet(hubRevKey(user))
	n, _ := strconv.ParseInt(string(raw), 10, 64)
	return n
}

// hubTestHook: tests run a concurrent write at a named point ("patch_meta", "body_delete", "live_body",
// "live_written"); nil in the plugin.
var hubTestHook func(point string)

func hubHook(point string) {
	if hubTestHook != nil {
		hubTestHook(point)
	}
}

func (p *Plugin) deleteHubBodies(user string, gone []*hubMeta) {
	for _, w := range gone {
		p.deleteHubBody(user, w.Bot, w.Slug)
	}
}

// deleteHubBody deletes a removed widget's body, unless the slug was posted again meanwhile: the body read first is
// deleted by compare-and-set only while the index still lacks the slug (a re-post writes the index before its body,
// so either the index shows it here or its body write changes the bytes and the delete does not happen).
func (p *Plugin) deleteHubBody(user, bot, slug string) {
	raw, err := p.kvGet(hubBodyKey(user, bot, slug))
	if err != nil || raw == nil {
		return
	}
	hubHook("body_delete")
	x, _, err := p.readHub(user)
	if err != nil || x.get(bot, slug) != nil {
		return
	}
	_, _ = p.kvSet(hubBodyKey(user, bot, slug), raw, nil, 0)
}

// purgeHub drops expired widgets and tombstones lazily (on a read); nothing is sent: devices hide them by clock.
func (p *Plugin) purgeHub(user string, x *hubIndex) *hubIndex {
	now := p.clock().UnixMilli()
	need := false
	for _, m := range x.Widgets {
		for _, w := range m {
			need = need || w.expired(now)
		}
	}
	for _, until := range x.Removed {
		need = need || until <= now
	}
	if !need {
		return x
	}
	var gone []*hubMeta
	next, err := p.updateHub(user, func(y *hubIndex) error {
		gone = y.purge(now)
		return nil
	})
	if err != nil {
		return x
	}
	p.deleteHubBodies(user, gone)
	return next
}

func (p *Plugin) hubChanged(user string, payload map[string]any) {
	p.API.PublishWebSocketEvent("hub_changed", payload, &model.WebsocketBroadcast{UserId: user})
}

// MARK: routes

func (p *Plugin) serveHub(w http.ResponseWriter, r *http.Request, actor, path string) {
	rest := strings.TrimPrefix(path, "/v1/hub")
	switch {
	case rest == "" && r.Method == http.MethodGet:
		if q := r.URL.Query().Get("user_id"); q != "" && q != actor {
			p.handleBotGetHub(w, r, actor, q)
			return
		}
		p.handlePersonGetHub(w, actor)
	case rest == "/mute" && r.Method == http.MethodPut:
		p.handleHubMute(w, r, actor)
	case rest == "/scenes" && r.Method == http.MethodPut:
		p.handleHubScenes(w, r, actor)
	case rest == "/widgets" && r.Method == http.MethodPost:
		p.handleHubPost(w, r, actor)
	case strings.HasPrefix(rest, "/widgets/"):
		parts := strings.Split(strings.TrimPrefix(rest, "/widgets/"), "/")
		switch {
		case len(parts) == 1 && r.Method == http.MethodPatch:
			p.handleHubPatch(w, r, actor, parts[0])
		case len(parts) == 1 && r.Method == http.MethodDelete:
			p.handleHubBotDelete(w, r, actor, parts[0])
		case len(parts) == 2 && r.Method == http.MethodDelete:
			p.handleHubPersonRemove(w, actor, parts[0], parts[1])
		case len(parts) == 3 && parts[2] == "html" && r.Method == http.MethodGet:
			p.handleHubHTML(w, r, actor, parts[0], parts[1])
		case len(parts) == 3 && parts[2] == "live" && r.Method == http.MethodPut:
			p.handleHubLiveWrite(w, r, actor, parts[0], parts[1])
		default:
			fail(w, http.StatusNotFound, "not_found", "unknown route")
		}
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

// hubView: a widget as the lists carry it (never the html).
func hubView(m *hubMeta, b *hubBody, bot *model.User) map[string]any {
	out := map[string]any{"id": m.ID, "bot": m.Bot, "channel_id": m.ChannelID, "slug": m.Slug, "title": m.Title,
		"size": m.Size, "sizes": m.Sizes, "link": m.Link, "data": json.RawMessage("null"), "data_rev": 0, "html_rev": 0,
		"created_at": m.CreatedAt, "updated_at": m.UpdatedAt}
	if bot != nil {
		out["bot_username"] = bot.Username
		out["bot_display_name"] = displayName(bot)
	}
	if m.Template != "" {
		out["template"] = m.Template
	}
	if len(m.Visual) > 0 {
		out["visual"] = m.Visual
	}
	if m.StaleAfter > 0 {
		out["stale_after"] = m.StaleAfter
	}
	if m.ExpiresAt > 0 {
		out["expires_at"] = m.ExpiresAt
	}
	if len(m.Relevance) > 0 {
		out["relevance"] = m.Relevance
	}
	if m.Live != nil {
		out["live"] = m.Live
	}
	if b != nil {
		if b.CheckedAt > 0 {
			out["checked_at"] = b.CheckedAt
		}
		if len(b.Data) > 0 {
			out["data"] = b.Data
		}
		if len(b.Fields) > 0 && m.Template != "" {
			out["fields"] = b.Fields
		}
		out["data_rev"] = b.DataRev
		out["html_rev"] = b.HTMLRev
		if b.UpdatedAt > m.UpdatedAt {
			out["updated_at"] = b.UpdatedAt
		}
	}
	return out
}

// sortedHubWidgets: newest created first (the client orders by its own layout; this is only stable).
func sortedHubWidgets(list []*hubMeta) {
	sort.Slice(list, func(i, j int) bool {
		if list[i].CreatedAt != list[j].CreatedAt {
			return list[i].CreatedAt > list[j].CreatedAt
		}
		return list[i].ID < list[j].ID
	})
}

// GET /v1/hub (the person): every bot's widgets (muted bots' flagged), the muted bots, the rev.
func (p *Plugin) handlePersonGetHub(w http.ResponseWriter, actor string) {
	x, _, err := p.readHub(actor)
	if err != nil {
		writeAppError(w, err)
		return
	}
	x = p.purgeHub(actor, x)
	now := p.clock().UnixMilli()
	cfg := p.config()
	users := map[string]*model.User{}
	var list []*hubMeta
	var dropped []string
	for bot, m := range x.Widgets {
		u, appErr := p.API.GetUser(bot)
		if appErr == nil && (u == nil || u.DeleteAt != 0 || !cfg.widgetBotAllowed(u)) {
			// A deleted bot, or one the server no longer lets place widgets: its widgets go.
			dropped = append(dropped, bot)
			continue
		}
		if appErr != nil {
			continue // not readable now: left alone, not shown
		}
		users[bot] = u
		for _, wd := range m {
			if !wd.expired(now) {
				list = append(list, wd)
			}
		}
	}
	if len(dropped) > 0 {
		var gone []*hubMeta
		if _, err := p.updateHub(actor, func(y *hubIndex) error {
			gone = nil
			for _, bot := range dropped {
				for _, m := range y.Widgets[bot] {
					gone = append(gone, m)
				}
				delete(y.Widgets, bot)
			}
			if len(gone) == 0 {
				return errHubUnchanged
			}
			return nil
		}); err == nil {
			p.deleteHubBodies(actor, gone)
		}
	}
	sortedHubWidgets(list)
	widgets := []map[string]any{}
	for _, m := range list {
		b, _, _ := p.readHubBody(actor, m.Bot, m.Slug)
		v := hubView(m, b, users[m.Bot])
		if x.muted(m.Bot) {
			v["muted"] = true
		}
		widgets = append(widgets, v)
	}
	muted := append([]string{}, x.Muted...)
	out := map[string]any{"widgets": widgets, "muted_bots": muted, "rev": p.hubRev(actor)}
	if len(x.Scenes) > 0 {
		out["scenes"] = x.Scenes
	}
	writeJSON(w, http.StatusOK, out)
}

// GET /v1/hub?user_id=&channel_id= (a bot, allowed to place widgets, sharing the channel with the person): its own
// widgets for the person, whether it is muted, the slugs the person removed, its scenes. A bot with nothing of its own
// there learns nothing about the person's Hub.
func (p *Plugin) handleBotGetHub(w http.ResponseWriter, r *http.Request, actor, user string) {
	if !p.checkHubBot(w, actor, user, r.URL.Query().Get("channel_id")) {
		return
	}
	caller, _ := p.API.GetUser(actor)
	x, _, err := p.readHub(user)
	if err != nil {
		writeAppError(w, err)
		return
	}
	x = p.purgeHub(user, x)
	var list []*hubMeta
	for _, m := range x.Widgets[actor] {
		list = append(list, m)
	}
	sortedHubWidgets(list)
	widgets := []map[string]any{}
	for _, m := range list {
		b, _, _ := p.readHubBody(user, m.Bot, m.Slug)
		widgets = append(widgets, hubView(m, b, caller))
	}
	removed := []string{}
	until := map[string]int64{}
	for k, u := range x.Removed {
		if bot, slug, _ := strings.Cut(k, "/"); bot == actor {
			removed = append(removed, slug)
			until[slug] = u
		}
	}
	sort.Strings(removed)
	scenes := json.RawMessage("null")
	if s := x.Scenes[actor]; len(s) > 0 {
		scenes = s
	}
	mine := len(list) > 0 || len(removed) > 0 || len(x.Scenes[actor]) > 0
	writeJSON(w, http.StatusOK, map[string]any{"widgets": widgets, "muted": mine && x.muted(actor), "removed": removed,
		"removed_until": until, "scenes": scenes,
		"limits": map[string]any{"per_bot": hubMaxPerBot, "per_person": hubMaxPerPerson, "used_by_you": len(list)}})
}

// GET /v1/hub/widgets/{bot}/{slug}/html: the person (their Hub) or that bot (?user_id=).
func (p *Plugin) handleHubHTML(w http.ResponseWriter, r *http.Request, actor, bot, slug string) {
	user := actor
	if actor == bot {
		user = r.URL.Query().Get("user_id")
		if !model.IsValidId(user) {
			fail(w, http.StatusBadRequest, "bad_request", "user_id is required for the bot")
			return
		}
	}
	if !model.IsValidId(bot) || !widgetIDPattern.MatchString(slug) {
		fail(w, http.StatusNotFound, "hub_widget_not_found", "no such Hub widget")
		return
	}
	x, _, err := p.readHub(user)
	if err != nil {
		writeAppError(w, err)
		return
	}
	m := x.get(bot, slug)
	if m == nil || m.expired(p.clock().UnixMilli()) {
		fail(w, http.StatusNotFound, "hub_widget_not_found", "no such Hub widget")
		return
	}
	b, _, err := p.readHubBody(user, bot, slug)
	if err != nil {
		writeAppError(w, err)
		return
	}
	if b == nil {
		fail(w, http.StatusNotFound, "hub_widget_not_found", "the widget has no html yet")
		return
	}
	etag := fmt.Sprintf("\"%d\"", b.HTMLRev)
	w.Header().Set("ETag", etag)
	w.Header().Set("X-Relay-Html-Rev", strconv.Itoa(b.HTMLRev))
	if match := r.Header.Get("If-None-Match"); match != "" && (match == etag || match == strconv.Itoa(b.HTMLRev)) {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = io.WriteString(w, b.HTML)
}

// MARK: validation

// hubInput: POST and PATCH bodies. Raw fields distinguish absent from null.
type hubInput struct {
	UserID       string          `json:"user_id"`
	ChannelID    string          `json:"channel_id"`
	Slug         string          `json:"slug"`
	Title        *string         `json:"title"`
	HTML         *string         `json:"html"`
	Data         json.RawMessage `json:"data"`
	Template     *string         `json:"template"`
	Fields       json.RawMessage `json:"fields"`
	Visual       json.RawMessage `json:"visual"`
	Live         json.RawMessage `json:"live"`
	Size         *string         `json:"size"`
	Sizes        []string        `json:"sizes"`
	Link         json.RawMessage `json:"link"`
	StaleAfter   *int            `json:"stale_after"`
	ExpiresAt    *int64          `json:"expires_at"`
	ExpiresIn    *int64          `json:"expires_in"`
	Relevance    json.RawMessage `json:"relevance"`
	AfterRemoval bool            `json:"after_removal"`
	IfDataRev    *int            `json:"if_data_rev"`
}

func present(raw json.RawMessage) bool { return len(raw) > 0 }

// compactJSON: the value compacted (the bot's own bytes, key order kept), nil for null, or an error text.
func compactJSON(name string, raw json.RawMessage, limit int, object bool) (json.RawMessage, string) {
	var probe any
	var buf bytes.Buffer
	if json.Unmarshal(raw, &probe) != nil || json.Compact(&buf, raw) != nil {
		return nil, name + " is not valid JSON"
	}
	if probe == nil {
		return nil, ""
	}
	if _, ok := probe.(map[string]any); object && !ok {
		return nil, name + " must be a JSON object"
	}
	if buf.Len() > limit {
		return nil, fmt.Sprintf("%s is %d bytes as JSON; at most %d", name, buf.Len(), limit)
	}
	return json.RawMessage(buf.Bytes()), ""
}

// checkHubFields: a template's fields (docs §5.2), or the problem.
func checkHubFields(template string, raw json.RawMessage) string {
	return checkTemplateFields(template, raw, hubMaxRows)
}

// checkTemplateFields: checkHubFields with the list template's row limit as a parameter (Home Screen cards take 8 rows,
// home.go).
func checkTemplateFields(template string, raw json.RawMessage, maxRows int) string {
	var f map[string]any
	if json.Unmarshal(raw, &f) != nil || f == nil {
		return "fields must be a JSON object"
	}
	str := func(key string, need bool) string {
		v, ok := f[key]
		if !ok || v == nil {
			if need {
				return "fields." + key + " is required for the " + template + " template"
			}
			return ""
		}
		if _, ok := v.(string); !ok {
			return "fields." + key + " must be a string"
		}
		return ""
	}
	strOrNum := func(key string, need bool) string {
		v, ok := f[key]
		if !ok || v == nil {
			if need {
				return "fields." + key + " is required for the " + template + " template"
			}
			return ""
		}
		switch v.(type) {
		case string, float64:
			return ""
		}
		return "fields." + key + " must be a string or a number"
	}
	enum := func(key string, allowed map[string]bool) string {
		v, ok := f[key]
		if !ok || v == nil {
			return ""
		}
		s, _ := v.(string)
		if !allowed[s] {
			keys := make([]string, 0, len(allowed))
			for k := range allowed {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			return "fields." + key + " is one of " + strings.Join(keys, ", ")
		}
		return ""
	}
	problems := []string{str("title", false), enum("tone", hubTones)}
	switch template {
	case "stat":
		problems = append(problems, strOrNum("value", true), str("unit", false), str("caption", false),
			strOrNum("delta", false), enum("trend", hubTrends))
		if v, ok := f["spark"]; ok && v != nil {
			list, isList := v.([]any)
			if !isList {
				problems = append(problems, "fields.spark is a list of numbers")
			} else if len(list) > hubMaxSpark {
				problems = append(problems, fmt.Sprintf("fields.spark has %d numbers; at most %d", len(list), hubMaxSpark))
			} else {
				for _, n := range list {
					if _, ok := n.(float64); !ok {
						problems = append(problems, "fields.spark is a list of numbers")
						break
					}
				}
			}
		}
	case "progress":
		problems = append(problems, str("eta", false), str("caption", false))
		steps := 0
		if v, ok := f["steps"]; ok && v != nil {
			list, isList := v.([]any)
			if !isList {
				problems = append(problems, "fields.steps is a list of labels")
			} else if len(list) > hubMaxSteps {
				problems = append(problems, fmt.Sprintf("fields.steps has %d labels; at most %d", len(list), hubMaxSteps))
			} else {
				steps = len(list)
				for _, s := range list {
					if _, ok := s.(string); !ok {
						problems = append(problems, "fields.steps is a list of labels (strings)")
						break
					}
				}
			}
		}
		if v, ok := f["current"]; ok && v != nil {
			n, isNum := v.(float64)
			if !isNum || n != float64(int(n)) || n < 0 || (steps > 0 && int(n) >= steps) {
				problems = append(problems, "fields.current is the index of the current step (0 to steps-1)")
			}
		}
		if v, ok := f["percent"]; ok && v != nil {
			if n, isNum := v.(float64); !isNum || n < 0 || n > 100 {
				problems = append(problems, "fields.percent is a number from 0 to 100")
			}
		}
	case "list":
		v, ok := f["rows"]
		list, isList := v.([]any)
		switch {
		case !ok || !isList:
			problems = append(problems, "fields.rows is required for the list template: a list of {label, value?, state?}")
		case len(list) > maxRows:
			problems = append(problems, fmt.Sprintf("fields.rows has %d rows; at most %d", len(list), maxRows))
		default:
			for i, row := range list {
				r, isObj := row.(map[string]any)
				if !isObj {
					problems = append(problems, fmt.Sprintf("fields.rows[%d] is an object {label, value?, state?}", i))
					break
				}
				if s, _ := r["label"].(string); s == "" {
					problems = append(problems, fmt.Sprintf("fields.rows[%d].label is required", i))
					break
				}
				switch r["value"].(type) {
				case nil, string, float64:
				default:
					problems = append(problems, fmt.Sprintf("fields.rows[%d].value must be a string or a number", i))
				}
				if s, ok := r["state"]; ok && s != nil {
					if st, _ := s.(string); !hubStates[st] {
						problems = append(problems, fmt.Sprintf("fields.rows[%d].state is one of bad, info, ok, warn", i))
					}
				}
			}
		}
	}
	for _, p := range problems {
		if p != "" {
			return p
		}
	}
	return ""
}

// stripLinkOpenMarker: the URL without a trailing `relay-open=<mode>` fragment component (docs/relay-inline-widgets.md,
// "Links").
func stripLinkOpenMarker(raw string) string {
	hash := strings.IndexByte(raw, '#')
	if hash < 0 {
		return raw
	}
	parts := strings.Split(raw[hash+1:], "&")
	if !strings.HasPrefix(parts[len(parts)-1], "relay-open=") {
		return raw
	}
	rest := strings.Join(parts[:len(parts)-1], "&")
	if rest == "" {
		return raw[:hash]
	}
	return raw[:hash+1] + rest
}

// parseHubLink: the link, or the problem; absent or null is {chat: true}.
func parseHubLink(raw json.RawMessage) (hubLink, string) {
	if !present(raw) || string(raw) == "null" {
		return hubLink{Chat: true}, ""
	}
	var l hubLink
	if err := json.Unmarshal(raw, &l); err != nil {
		return l, "link is an object: {chat: true} | {post: <id>} | {app: <id>, path?} | {url}"
	}
	kinds := 0
	for _, set := range []bool{l.Chat, l.Post != "", l.App != "", l.URL != ""} {
		if set {
			kinds++
		}
	}
	switch {
	case l.Open != "" && l.URL == "":
		return l, "link.open goes with link.url"
	case kinds == 0:
		return hubLink{Chat: true}, ""
	case kinds > 1:
		return l, "link has exactly one of chat, post, app, url"
	case l.Post != "" && !model.IsValidId(l.Post):
		return l, "link.post must be a post id"
	case l.App != "" && (len(l.App) > 40 || strings.ContainsAny(l.App, "/ ")):
		return l, "link.app must be one of your apps' ids"
	case l.Path != "" && (l.App == "" || len(l.Path) > 512):
		return l, "link.path goes with link.app (at most 512 characters)"
	case l.Open != "" && l.Open != "in_app" && l.Open != "external" && l.Open != "app":
		return l, "link.open is in_app (default), external or app"
	case l.URL != "":
		if l.Open != "" {
			// open wins over a marker the URL carries (the bot plugin adds one for servers before 0.23): the device
			// reads open and marks the URL itself.
			l.URL = stripLinkOpenMarker(l.URL)
		}
		u, err := url.Parse(l.URL)
		if err != nil || len(l.URL) > hubMaxURL {
			return l, "link.url must be an address of at most 2048 characters"
		}
		scheme := strings.ToLower(u.Scheme)
		switch {
		case scheme == "https" || scheme == "http":
			if u.Host == "" {
				return l, "link.url must be an http(s) address with a host"
			}
		case scheme == "" || hubLinkSchemesRefused[scheme]:
			return l, "link.url must be an http(s) address, or tel:, mailto: or an app's scheme with open app"
		case l.Open == "in_app" || l.Open == "external":
			return l, "link.url: a " + scheme + ": link opens in its app, not a browser (open app, or leave it out)"
		default:
			l.Open = "app"
		}
		if l.Open == "in_app" {
			l.Open = ""
		}
	}
	return l, ""
}

// hubExpiry: the expires_at the input asks for (0: none; nil: unchanged), or the problem.
func (p *Plugin) hubExpiry(in *hubInput) (*int64, string) {
	if in.ExpiresAt != nil && in.ExpiresIn != nil {
		return nil, "give expires_at or expires_in, not both"
	}
	now := p.clock().UnixMilli()
	switch {
	case in.ExpiresIn != nil:
		if *in.ExpiresIn < 0 || *in.ExpiresIn > hubMaxExpiry {
			return nil, "expires_in is seconds from now, at most a year (0: no end)"
		}
		v := int64(0)
		if *in.ExpiresIn > 0 {
			v = now + *in.ExpiresIn*1000
		}
		return &v, ""
	case in.ExpiresAt != nil:
		v := *in.ExpiresAt
		if v != 0 && v <= now {
			return nil, "expires_at (ms since 1970) is already past"
		}
		if v > now+hubMaxExpiry*1000 {
			return nil, "expires_at is at most a year from now"
		}
		return &v, ""
	}
	return nil, ""
}

// hubMetaChange applies the input's meta fields (title, size, sizes, link, stale_after, expiry, relevance, template)
// to m; the problem, if any.
func (p *Plugin) hubMetaChange(in *hubInput, m *hubMeta) string {
	if in.Title != nil {
		t := strings.TrimSpace(*in.Title)
		if t == "" || len([]rune(t)) > hubMaxTitle || cleanText(t) != "" {
			return fmt.Sprintf("title is 1 to %d characters", hubMaxTitle)
		}
		m.Title = t
	}
	if in.Template != nil {
		t := strings.TrimSpace(*in.Template)
		if t != "" && !hubTemplates[t] {
			return "template is stat, progress or list (or \"\" for raw html)"
		}
		m.Template = t
	}
	if in.Size != nil {
		s := strings.ToLower(strings.TrimSpace(*in.Size))
		if !hubSizes[s] {
			return "size is s (half width × 96 pt) or m (full width × 96 pt)"
		}
		m.Size = s
	}
	if in.Sizes != nil {
		seen := map[string]bool{}
		sizes := []string{}
		for _, s := range in.Sizes {
			s = strings.ToLower(strings.TrimSpace(s))
			if !hubSizes[s] {
				return "sizes are s and/or m"
			}
			if !seen[s] {
				seen[s] = true
				sizes = append(sizes, s)
			}
		}
		if len(sizes) == 0 {
			return "sizes lists the sizes the person may choose (s, m)"
		}
		m.Sizes = sizes
	}
	if m.Size == "" {
		m.Size = "s"
		if len(m.Sizes) > 0 {
			m.Size = m.Sizes[0]
		}
	}
	if len(m.Sizes) == 0 || in.Size != nil && in.Sizes == nil && !containsString(m.Sizes, m.Size) {
		m.Sizes = []string{m.Size}
	}
	if !containsString(m.Sizes, m.Size) {
		return "size must be one of sizes"
	}
	if present(in.Link) {
		l, problem := parseHubLink(in.Link)
		if problem != "" {
			return problem
		}
		m.Link = l
	} else if !m.Link.Chat && m.Link.Post == "" && m.Link.App == "" && m.Link.URL == "" {
		m.Link = hubLink{Chat: true}
	}
	if in.StaleAfter != nil {
		if *in.StaleAfter < 0 || *in.StaleAfter > hubMaxStale {
			return "stale_after is seconds (0: never stale; at most 30 days)"
		}
		m.StaleAfter = *in.StaleAfter
	}
	exp, problem := p.hubExpiry(in)
	if problem != "" {
		return problem
	}
	if exp != nil {
		m.ExpiresAt = *exp
	}
	if present(in.Visual) {
		v, problem := parseHubVisual(in.Visual, m.Template)
		if problem != "" {
			return problem
		}
		m.Visual = v
	} else if len(m.Visual) > 0 {
		// A template change the chart cannot be drawn from drops it (no slot rather than an empty one).
		var v struct {
			Chart string `json:"chart"`
		}
		if json.Unmarshal(m.Visual, &v) == nil && v.Chart != "" && !containsString(hubVisualCharts[v.Chart], m.Template) {
			m.Visual = nil
		}
	}
	if present(in.Relevance) {
		if string(in.Relevance) == "null" {
			m.Relevance = nil
		} else {
			rel, problem := compactJSON("relevance", in.Relevance, hubMaxRelevance, true)
			if problem != "" {
				return problem
			}
			// A compiled spec (relay_hub_post's relevance, compiled by Hermes) must be one a device can run; other
			// objects are 0.13.0's opaque hints, kept as they were (devices show such a widget: fail open).
			if looksLikeSpec(rel) {
				if err := relevance.ValidateSpec(rel); err != nil {
					return "relevance: " + err.Error()
				}
			}
			m.Relevance = rel
		}
	}
	if present(in.Live) {
		l, problem := parseHubLive(in.Live)
		if problem != "" {
			return problem
		}
		m.Live = l
	}
	if m.Live != nil && m.Template == "" {
		// The source writes the card's fields, so only a template widget is live; a change to raw html drops it.
		if present(in.Live) && string(in.Live) != "null" {
			return "live needs a template widget (stat, progress or list): the source widget writes the card's fields"
		}
		m.Live = nil
	}
	return ""
}

// parseHubLive: a live card's source ({app, widget, every?}; every defaults to 900 s), nil for null; or the problem.
// Whether the app and its widget exist is checkHubLiveSource's.
func parseHubLive(raw json.RawMessage) (*hubLive, string) {
	if string(raw) == "null" {
		return nil, ""
	}
	var v struct {
		App    *string  `json:"app"`
		Widget *string  `json:"widget"`
		Every  *float64 `json:"every"`
	}
	if json.Unmarshal(raw, &v) != nil || v.App == nil || v.Widget == nil {
		return nil, "live is {app: <your app's id>, widget: <its widget id in relay.json>, every?: seconds} (null: none)"
	}
	l := &hubLive{App: strings.TrimSpace(*v.App), Widget: strings.TrimSpace(*v.Widget), Every: hubLiveEvery}
	if l.App == "" || len(l.App) > 64 || strings.ContainsAny(l.App, "/: \t\n") {
		return nil, "live.app is the id of one of your apps for this person (relay_app_list)"
	}
	if !widgetIDPattern.MatchString(l.Widget) {
		return nil, "live.widget is a widget id from the app's relay.json (1 to 30 of a-z, 0-9 and -)"
	}
	if v.Every != nil {
		n := *v.Every
		if n != float64(int(n)) || n < hubLiveMinEvery || n > hubLiveMaxEvery {
			return nil, fmt.Sprintf("live.every is seconds from %d (5 min) to %d (24 h); default %d (15 min)",
				hubLiveMinEvery, hubLiveMaxEvery, hubLiveEvery)
		}
		l.Every = int(n)
	}
	return l, ""
}

// checkHubLiveSource: the live source names an app of the bot for the person (not deleted) and, when the app has a
// head, a widget the head's relay.json declares. A refusal (400 unknown_app, or unknown_widget with the ids), or a
// warning when the app has no version yet (accepted: the card shows the bot's fields until a version brings it).
func (p *Plugin) checkHubLiveSource(user, bot string, l *hubLive) (warning string, refusal map[string]any) {
	rec, _, err := p.readApp(l.App)
	if err != nil || rec == nil || rec.Deleted || rec.Bot != bot || rec.User != user {
		return "", map[string]any{"ok": false, "error": "unknown_app",
			"detail": "live.app " + l.App + " is not one of your apps for this person (relay_app_list)"}
	}
	info := rec.version("head")
	if rec.Head == "" || info == nil {
		return fmt.Sprintf("the app %s has no version yet: the card shows your fields until a version declares the widget %s and a phone runs it",
			l.App, l.Widget), nil
	}
	widgets := info.Widgets
	if widgets == nil {
		// A version recorded without its widgets: read its relay.json.
		if snap, err := p.readSnapshot(rec, info); err == nil && snap != nil {
			widgets, _ = parseManifest(snap.Files)
		}
	}
	ids := []string{}
	for _, w := range widgets {
		if w.ID == l.Widget {
			return "", nil
		}
		ids = append(ids, w.ID)
	}
	detail := fmt.Sprintf("the app %s (%s) has no widget %s in its relay.json", l.App, rec.Head, l.Widget)
	if len(ids) > 0 {
		detail += "; its widgets: " + strings.Join(ids, ", ")
	} else {
		detail += "; it declares no widgets (add one to relay.json and push)"
	}
	return "", map[string]any{"ok": false, "error": "unknown_widget", "detail": detail, "widgets": ids}
}

// hubVisualCharts: a chart a device draws from the template's fields, and the templates that carry its numbers.
var hubVisualCharts = map[string][]string{"spark": {"stat"}, "bars": {"stat", "list"}, "ring": {"progress", "stat"}}

// parseHubVisual: the card's visual, normalized ({"icon":…} or {"chart":…}), nil for null; or the problem.
func parseHubVisual(raw json.RawMessage, template string) (json.RawMessage, string) {
	const shape = "visual is {icon: <one emoji>} or {chart: spark | bars | ring} (null: none)"
	if string(raw) == "null" {
		return nil, ""
	}
	var v map[string]any
	if json.Unmarshal(raw, &v) != nil || v == nil || len(v) != 1 {
		return nil, shape
	}
	if icon, ok := v["icon"]; ok {
		s, _ := icon.(string)
		s = strings.TrimSpace(s)
		runes := []rune(s)
		if len(runes) == 0 || len(runes) > 8 || len(s) > 32 {
			return nil, "visual.icon is one emoji or symbol (at most 8 code points)"
		}
		keycap := strings.ContainsRune(s, 0x20E3) // 1️⃣: a digit, then U+FE0F U+20E3
		for _, r := range runes {
			letterlike := r >= 0x2100 && r <= 0x214F // ℹ️ and its block are symbols, though Unicode calls some letters
			if r < 0x80 && (r < 0x20 || !keycap && r >= '0' && r <= '9' || r >= 'A' && r <= 'Z' || r >= 'a' && r <= 'z') || unicode.IsLetter(r) && !letterlike {
				return nil, "visual.icon is one emoji or symbol, not text (write words in the title or value)"
			}
		}
		out, _ := json.Marshal(map[string]string{"icon": s})
		return out, ""
	}
	if chart, ok := v["chart"]; ok {
		s, _ := chart.(string)
		templates, known := hubVisualCharts[s]
		if !known {
			return nil, "visual.chart is spark, bars or ring"
		}
		if !containsString(templates, template) {
			return nil, fmt.Sprintf("visual.chart %s is drawn from the %s template's fields", s, strings.Join(templates, " or "))
		}
		out, _ := json.Marshal(map[string]string{"chart": s})
		return out, ""
	}
	return nil, shape
}

// containsString is layout.go's.

// hubDataChange: the new data and fields the input asks for (nil: unchanged; "null" clears data), or the problem.
// A template widget's data mirrors its fields when only fields come.
func hubDataChange(in *hubInput, template string) (data, fields json.RawMessage, problem string) {
	if present(in.Fields) && string(in.Fields) != "null" {
		if template == "" {
			return nil, nil, "fields go with a template (stat, progress or list); a raw-html widget takes data"
		}
		f, problem := compactJSON("fields", in.Fields, hubMaxData, true)
		if problem != "" {
			return nil, nil, problem
		}
		if problem := checkHubFields(template, f); problem != "" {
			return nil, nil, problem
		}
		fields = f
	}
	if present(in.Data) && template != "" {
		return nil, nil, "a template widget's data is its fields: send fields (data is for raw-html widgets)"
	}
	if present(in.Data) {
		if string(in.Data) == "null" {
			data = json.RawMessage("null")
		} else {
			d, problem := compactJSON("data", in.Data, hubMaxData, false)
			if problem != "" {
				return nil, nil, problem
			}
			data = d
		}
	} else if fields != nil {
		data = fields
	}
	return data, fields, ""
}

func decodeHubInput(w http.ResponseWriter, r *http.Request) (*hubInput, bool) {
	body, err := io.ReadAll(io.LimitReader(r.Body, hubMaxBody+1))
	if err != nil || len(body) > hubMaxBody {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("the request is at most %d KB", hubMaxBody>>10))
		return nil, false
	}
	in := &hubInput{}
	if err := json.Unmarshal(body, in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body: "+err.Error())
		return nil, false
	}
	return in, true
}

// checkHubBot: the caller is a bot allowed to place widgets for the person in the channel.
func (p *Plugin) checkHubBot(w http.ResponseWriter, actor, user, channel string) bool {
	if !model.IsValidId(user) || !model.IsValidId(channel) {
		fail(w, http.StatusBadRequest, "bad_request", "user_id and channel_id are required")
		return false
	}
	if apiErr := p.checkBotAndPerson(actor, user, channel); apiErr != nil {
		apiErr.write(w)
		return false
	}
	if caller, appErr := p.API.GetUser(actor); appErr != nil || !p.config().widgetBotAllowed(caller) {
		fail(w, http.StatusForbidden, "bot_not_allowed", "this bot is not in the server's widget bots (WidgetBots)")
		return false
	}
	return true
}

func hubHTMLProblem(html string) string {
	switch {
	case strings.TrimSpace(html) == "":
		return "html is required (Telegram-format widget HTML; a template's html comes from the Hermes tool)"
	case len(html) > hubMaxHTML:
		return fmt.Sprintf("html is %d bytes; at most %d", len(html), hubMaxHTML)
	case cleanText(html) != "":
		return "html " + cleanText(html)
	}
	return ""
}

func hubWriteAnswer(m *hubMeta, b *hubBody, muted bool, now int64) map[string]any {
	return map[string]any{"ok": true, "widget": hubView(m, b, nil), "visible": !muted && !m.expired(now), "muted": muted}
}

// POST /v1/hub/widgets: a bot creates or replaces one of its widgets for the person.
func (p *Plugin) handleHubPost(w http.ResponseWriter, r *http.Request, actor string) {
	in, ok := decodeHubInput(w, r)
	if !ok {
		return
	}
	if !p.checkHubBot(w, actor, in.UserID, in.ChannelID) {
		return
	}
	bad := func(detail string) { fail(w, http.StatusBadRequest, "bad_widget", detail) }
	in.Slug = strings.TrimSpace(in.Slug)
	if !widgetIDPattern.MatchString(in.Slug) {
		bad("slug is 1 to 30 lowercase letters, digits or '-': one per topic, reused to replace it")
		return
	}
	if in.Title == nil {
		bad("title is required (what the widget is about: VoiceOver and Android's raw-html tile read it)")
		return
	}
	if in.HTML == nil {
		bad(hubHTMLProblem(""))
		return
	}
	if problem := hubHTMLProblem(*in.HTML); problem != "" {
		bad(problem)
		return
	}
	now := p.clock().UnixMilli()
	// The meta as asked (a replace keeps created_at and the id; unset fields go back to their defaults).
	next := &hubMeta{ID: hubWidgetID(actor, in.Slug), Bot: actor, ChannelID: in.ChannelID, Slug: in.Slug}
	if problem := p.hubMetaChange(in, next); problem != "" {
		bad(problem)
		return
	}
	if in.Template != nil && *in.Template != "" && !present(in.Fields) {
		bad("a template widget needs fields (its values; the html reads them as publicData)")
		return
	}
	data, fields, problem := hubDataChange(in, next.Template)
	if problem != "" {
		bad(problem)
		return
	}
	warning := ""
	if next.Live != nil {
		var refusal map[string]any
		if warning, refusal = p.checkHubLiveSource(in.UserID, actor, next.Live); refusal != nil {
			writeJSON(w, http.StatusBadRequest, refusal)
			return
		}
	}
	// A replace that changes the data counts as a data update (at most one per 2 s per widget).
	if old, _, _ := p.readHubBody(in.UserID, actor, in.Slug); old != nil && old.DataRev > 0 {
		nextData := data
		if string(nextData) == "null" {
			nextData = nil
		}
		nextFields := fields
		if next.Template == "" {
			nextFields = nil
		}
		if x, _, _ := p.readHub(in.UserID); x != nil && x.get(actor, in.Slug) != nil &&
			(string(nextData) != string(old.Data) || string(nextFields) != string(old.Fields)) {
			if wait := old.DataAt + hubDataEvery.Milliseconds() - now; wait > 0 {
				writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited",
					"retry_after": float64(wait) / 1000, "retry_after_ms": wait,
					"detail": "at most one data update per 2 s per widget (a re-post counts): send the newest value after retry_after"})
				return
			}
		}
	}
	created, muted, born := false, false, 0
	var gone []*hubMeta
	var refusal *appError
	_, err := p.updateHub(in.UserID, func(x *hubIndex) error {
		gone = x.purge(now)
		created, muted, refusal = false, x.muted(actor), nil
		key := actor + "/" + in.Slug
		if until, removed := x.Removed[key]; removed {
			if !in.AfterRemoval {
				refusal = &appError{http.StatusConflict, "removed_by_person", fmt.Sprintf(
					"the person removed this widget from their Hub; it may not come back before %s unless they ask for it again (then post with after_removal: true)",
					time.UnixMilli(until).UTC().Format(time.RFC3339))}
				return refusal
			}
			delete(x.Removed, key)
		}
		old := x.get(actor, in.Slug)
		if old == nil {
			if n := len(x.Widgets[actor]); n >= hubMaxPerBot {
				refusal = &appError{http.StatusConflict, "hub_full", fmt.Sprintf("you already have %d widgets in this person's Hub (at most %d per bot): update or remove one of yours", n, hubMaxPerBot)}
				return refusal
			}
			if x.count() >= hubMaxPerPerson {
				refusal = &appError{http.StatusConflict, "hub_full", fmt.Sprintf("this person's Hub is full (%d widgets from all bots): update or remove one of yours", hubMaxPerPerson)}
				return refusal
			}
			var err error
			if born, err = p.nextHubSeq(in.UserID); err != nil {
				return err
			}
			created = true
			next.CreatedAt, next.Born = now, born
		} else {
			next.CreatedAt, next.Born = old.CreatedAt, old.Born
		}
		next.UpdatedAt = now
		if x.Widgets == nil {
			x.Widgets = map[string]map[string]*hubMeta{}
		}
		if x.Widgets[actor] == nil {
			x.Widgets[actor] = map[string]*hubMeta{}
		}
		x.Widgets[actor][in.Slug] = next
		return nil
	})
	if err != nil {
		if refusal != nil && err == refusal {
			out := map[string]any{"ok": false, "error": refusal.code, "detail": refusal.detail}
			if refusal.code == "hub_full" {
				out["slugs"] = p.botHubSlugs(in.UserID, actor)
				out["limits"] = map[string]int{"per_bot": hubMaxPerBot, "per_person": hubMaxPerPerson}
			}
			if refusal.code == "removed_by_person" {
				x, _, _ := p.readHub(in.UserID)
				if x != nil {
					out["removed_until"] = x.Removed[actor+"/"+in.Slug]
				}
			}
			writeJSON(w, refusal.status, out)
			return
		}
		writeAppError(w, err)
		return
	}
	p.deleteHubBodies(in.UserID, gone)
	body, err := p.updateHubBody(in.UserID, actor, in.Slug, func(b *hubBody) error {
		seq := p.hubSeqDraw(in.UserID)
		if created && b.HTMLRev == 0 {
			// A new widget's first revs are its creation number.
			seq = func() (int, error) { return born, nil }
		}
		if b.HTML != *in.HTML || b.HTMLRev == 0 {
			n, err := seq()
			if err != nil {
				return err
			}
			b.HTML = *in.HTML
			b.HTMLRev = n
		}
		nextData := data
		if nextData == nil || string(nextData) == "null" {
			nextData = nil
		}
		if string(b.Data) != string(nextData) || b.DataRev == 0 {
			n, err := seq()
			if err != nil {
				return err
			}
			b.Data = nextData
			b.DataRev = n
			b.DataAt = now
		}
		if next.Template == "" {
			b.Fields = nil
		} else {
			b.Fields = fields
		}
		// A re-post starts the card's checks over (its source as given, never checked yet).
		b.Born, b.Live, b.CheckedAt = next.Born, next.Live.key(), 0
		b.UpdatedAt = now
		return nil
	})
	if err != nil {
		if created {
			_, _ = p.updateHub(in.UserID, func(x *hubIndex) error { x.remove(actor, in.Slug); return nil })
		}
		writeAppError(w, err)
		return
	}
	if !muted {
		rev := p.bumpHubRev(in.UserID)
		p.hubChanged(in.UserID, map[string]any{"bot": actor, "slug": in.Slug, "id": next.ID, "kind": "post", "rev": rev,
			"data_rev": body.DataRev, "html_rev": body.HTMLRev, "created": created})
	}
	out := hubWriteAnswer(next, body, muted, now)
	out["created"] = created
	if warning != "" {
		out["warning"] = warning
	}
	writeJSON(w, http.StatusOK, out)
}

func (p *Plugin) botHubSlugs(user, bot string) []string {
	x, _, _ := p.readHub(user)
	slugs := []string{}
	if x != nil {
		for s := range x.Widgets[bot] {
			slugs = append(slugs, s)
		}
	}
	sort.Strings(slugs)
	return slugs
}

// PATCH /v1/hub/widgets/{slug}: a bot changes one of its widgets: data/fields (a data tick: the body only; at most
// one per 2 s per widget), and/or its html, template or meta.
func (p *Plugin) handleHubPatch(w http.ResponseWriter, r *http.Request, actor, slug string) {
	in, ok := decodeHubInput(w, r)
	if !ok {
		return
	}
	if !p.checkHubBot(w, actor, in.UserID, in.ChannelID) {
		return
	}
	bad := func(detail string) { fail(w, http.StatusBadRequest, "bad_widget", detail) }
	if !widgetIDPattern.MatchString(slug) {
		bad("slug is 1 to 30 lowercase letters, digits or '-'")
		return
	}
	if in.HTML != nil {
		if problem := hubHTMLProblem(*in.HTML); problem != "" {
			bad(problem)
			return
		}
	}
	x, _, err := p.readHub(in.UserID)
	if err != nil {
		writeAppError(w, err)
		return
	}
	now := p.clock().UnixMilli()
	current := x.get(actor, slug)
	if current == nil || current.expired(now) {
		if until, removed := x.Removed[actor+"/"+slug]; removed && until > now {
			writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "removed_by_person", "removed_until": until,
				"detail": "the person removed this widget from their Hub; do not bring it back unless they ask (then relay_hub_post with after_removal: true)"})
			return
		}
		fail(w, http.StatusNotFound, "hub_widget_not_found", "you have no Hub widget "+slug+" for this person (post it first)")
		return
	}
	// The meta as it would be after the change.
	next := *current
	next.Sizes = append([]string(nil), current.Sizes...)
	if problem := p.hubMetaChange(in, &next); problem != "" {
		bad(problem)
		return
	}
	if next.Template != "" && next.Template != current.Template && !present(in.Fields) {
		bad("changing the template needs its fields")
		return
	}
	data, fields, problem := hubDataChange(in, next.Template)
	if problem != "" {
		bad(problem)
		return
	}
	warning := ""
	if next.Live != nil && present(in.Live) {
		var refusal map[string]any
		if warning, refusal = p.checkHubLiveSource(in.UserID, actor, next.Live); refusal != nil {
			writeJSON(w, http.StatusBadRequest, refusal)
			return
		}
	}
	// A new source (or none) starts the card's checks over.
	newSource := next.Live.key() != current.Live.key()
	metaChanged := metaDiffers(current, &next)
	dataAsked := data != nil || fields != nil
	if !metaChanged && !dataAsked && in.HTML == nil {
		bad("nothing to change: give data or fields, html, or a meta field (title, size, sizes, link, visual, live, stale_after, expires_in, relevance)")
		return
	}
	// The body first: the data rate limit and if_data_rev are decided there.
	var refusal map[string]any
	refusalStatus := 0
	changedData, changedHTML := false, false
	body, err := p.updateHubBody(in.UserID, actor, slug, func(b *hubBody) error {
		refusal, refusalStatus, changedData, changedHTML = nil, 0, false, false
		if b.HTMLRev == 0 {
			return errHubGone // no body: the widget was removed meanwhile (never write an orphan body)
		}
		seq := p.hubSeqDraw(in.UserID)
		if in.IfDataRev != nil && *in.IfDataRev != b.DataRev {
			refusal, refusalStatus = map[string]any{"ok": false, "error": "stale", "data_rev": b.DataRev,
				"detail": "the widget's data changed since the data_rev you read"}, http.StatusConflict
			return errHubUnchanged
		}
		nextData := b.Data
		if data != nil {
			nextData = data
			if string(nextData) == "null" {
				nextData = nil
			}
		}
		nextFields := b.Fields
		if fields != nil {
			nextFields = fields
		}
		if next.Template == "" {
			nextFields = nil
		}
		dataDiffers := string(nextData) != string(b.Data) || string(nextFields) != string(b.Fields)
		if dataDiffers {
			if wait := b.DataAt + hubDataEvery.Milliseconds() - now; wait > 0 && b.DataRev > 0 {
				refusal, refusalStatus = map[string]any{"ok": false, "error": "rate_limited", "retry_after": float64(wait) / 1000,
					"retry_after_ms": wait, "detail": "at most one data update per 2 s per widget: send the newest value after retry_after"}, http.StatusTooManyRequests
				return errHubUnchanged
			}
			n, err := seq()
			if err != nil {
				return err
			}
			b.Data, b.Fields = nextData, nextFields
			b.DataRev = n
			b.DataAt = now
			changedData = true
		}
		if in.HTML != nil && *in.HTML != b.HTML {
			n, err := seq()
			if err != nil {
				return err
			}
			b.HTML = *in.HTML
			b.HTMLRev = n
			changedHTML = true
		}
		if newSource {
			if b.Born != 0 && current.Born != 0 && b.Born != current.Born {
				return errHubReplaced // never give the source read from the old widget to one posted again meanwhile
			}
			b.Live, b.CheckedAt = next.Live.key(), 0
		}
		if !changedData && !changedHTML && !metaChanged {
			return errHubUnchanged
		}
		b.UpdatedAt = now
		return nil
	})
	if refusal != nil {
		writeJSON(w, refusalStatus, refusal)
		return
	}
	if err != nil && err != errHubUnchanged {
		writeAppError(w, err)
		return
	}
	if body == nil {
		body, _, _ = p.readHubBody(in.UserID, actor, slug)
	}
	muted := x.muted(actor)
	if metaChanged {
		// The meta is computed again from the stored one inside the compare-and-set, so a concurrent change of
		// another field is kept, and a widget removed or posted again meanwhile is not overwritten.
		hubHook("patch_meta")
		var gone, replaced bool
		var problem string
		idx, err := p.updateHub(in.UserID, func(y *hubIndex) error {
			gone, replaced, problem, metaChanged = false, false, "", false
			old := y.get(actor, slug)
			if old == nil || old.expired(now) {
				gone = true
				return errHubUnchanged
			}
			if old.CreatedAt != current.CreatedAt || old.Born != current.Born {
				replaced = true
				return errHubUnchanged
			}
			n := *old
			n.Sizes = append([]string(nil), old.Sizes...)
			if problem = p.hubMetaChange(in, &n); problem != "" {
				return errHubUnchanged
			}
			if n.Template != "" && n.Template != old.Template && !present(in.Fields) {
				problem = "changing the template needs its fields"
				return errHubUnchanged
			}
			if !metaDiffers(old, &n) {
				next = n
				return errHubUnchanged
			}
			metaChanged = true
			n.UpdatedAt = now
			next = n
			y.Widgets[actor][slug] = &n
			return nil
		})
		switch {
		case err != nil:
			writeAppError(w, err)
			return
		case gone:
			// Removed meanwhile: a body this PATCH wrote must not outlive it.
			p.deleteHubBody(in.UserID, actor, slug)
			fail(w, http.StatusNotFound, "hub_widget_not_found", "the widget was removed meanwhile")
			return
		case replaced:
			fail(w, http.StatusConflict, "replaced", "the widget was removed and posted again meanwhile: read it again (relay_hub_list)")
			return
		case problem != "":
			bad(problem)
			return
		}
		muted = idx.muted(actor)
	}
	if !changedData && !changedHTML && !metaChanged {
		out := hubWriteAnswer(&next, body, muted, now)
		out["not_modified"] = true
		if warning != "" {
			out["warning"] = warning
		}
		writeJSON(w, http.StatusOK, out)
		return
	}
	if !muted {
		rev := p.bumpHubRev(in.UserID)
		event := map[string]any{"bot": actor, "slug": slug, "id": next.ID, "kind": "update", "rev": rev,
			"data_rev": body.DataRev, "html_rev": body.HTMLRev}
		if changedData {
			event["data"] = decodedJSON(body.Data)
			if next.Template != "" {
				event["fields"] = decodedJSON(body.Fields)
			}
		}
		if metaChanged {
			event["meta"] = true
		}
		p.hubChanged(in.UserID, event)
	}
	out := hubWriteAnswer(&next, body, muted, now)
	if warning != "" {
		out["warning"] = warning
	}
	writeJSON(w, http.StatusOK, out)
}

// decodedJSON: a stored JSON value as plain Go values (the WebSocket event crosses the plugin RPC, which carries
// maps, lists and scalars).
func decodedJSON(raw json.RawMessage) any {
	if len(raw) == 0 {
		return nil
	}
	var v any
	_ = json.Unmarshal(raw, &v)
	return v
}

func metaDiffers(a, b *hubMeta) bool {
	ja, _ := json.Marshal(a)
	jb, _ := json.Marshal(b)
	return string(ja) != string(jb)
}

// DELETE /v1/hub/widgets/{slug}?user_id=&channel_id=: the bot removes its widget (its end; no tombstone).
func (p *Plugin) handleHubBotDelete(w http.ResponseWriter, r *http.Request, actor, slug string) {
	q := r.URL.Query()
	user, channel := q.Get("user_id"), q.Get("channel_id")
	if !p.checkHubBot(w, actor, user, channel) {
		return
	}
	if !widgetIDPattern.MatchString(slug) {
		fail(w, http.StatusBadRequest, "bad_widget", "slug is 1 to 30 lowercase letters, digits or '-'")
		return
	}
	removed, muted := false, false
	if _, err := p.updateHub(user, func(x *hubIndex) error {
		muted = x.muted(actor)
		if removed = x.get(actor, slug) != nil; !removed {
			return errHubUnchanged
		}
		x.remove(actor, slug)
		return nil
	}); err != nil {
		writeAppError(w, err)
		return
	}
	if removed {
		p.deleteHubBody(user, actor, slug)
		if !muted {
			rev := p.bumpHubRev(user)
			p.hubChanged(user, map[string]any{"bot": actor, "slug": slug, "id": hubWidgetID(actor, slug), "kind": "remove",
				"rev": rev, "by": "bot"})
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "removed": removed})
}

// DELETE /v1/hub/widgets/{bot}/{slug}: the person removes a widget on every device; the bot may not post it again
// for 7 days unless it says the person asked (after_removal).
func (p *Plugin) handleHubPersonRemove(w http.ResponseWriter, actor, bot, slug string) {
	if !model.IsValidId(bot) || !widgetIDPattern.MatchString(slug) {
		fail(w, http.StatusNotFound, "hub_widget_not_found", "no such Hub widget")
		return
	}
	now := p.clock()
	until := now.Add(hubTombstone).UnixMilli()
	found := false
	if _, err := p.updateHub(actor, func(x *hubIndex) error {
		found = x.get(bot, slug) != nil
		if !found {
			return errHubUnchanged
		}
		x.remove(bot, slug)
		if x.Removed == nil {
			x.Removed = map[string]int64{}
		}
		x.Removed[bot+"/"+slug] = until
		return nil
	}); err != nil {
		writeAppError(w, err)
		return
	}
	if !found {
		fail(w, http.StatusNotFound, "hub_widget_not_found", "no such Hub widget")
		return
	}
	p.deleteHubBody(actor, bot, slug)
	rev := p.bumpHubRev(actor)
	p.hubChanged(actor, map[string]any{"bot": bot, "slug": slug, "id": hubWidgetID(bot, slug), "kind": "remove", "rev": rev,
		"by": "person"})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "removed_until": until, "rev": rev})
}

// PUT /v1/hub/widgets/{bot}/{slug}/live {fields, age_ms}: one of the person's devices ran a live card's source and
// reports the card's fields (docs/relay-hub-live.md §1). The fields replace the card's (its title kept when they have
// none) and are checked against the template; the server stamps checked_at = now − age_ms, so device clocks do not
// matter, and a stamp not newer than the stored one changes nothing (another device was there first). The event
// carries no rev: a check never lights the Hub's "updated" dot.
func (p *Plugin) handleHubLiveWrite(w http.ResponseWriter, r *http.Request, actor, bot, slug string) {
	notFound := func() { fail(w, http.StatusNotFound, "hub_widget_not_found", "no such Hub widget") }
	if !model.IsValidId(bot) || !widgetIDPattern.MatchString(slug) || bot == actor {
		notFound()
		return
	}
	raw, err := io.ReadAll(io.LimitReader(r.Body, 8<<10+1))
	if err != nil || len(raw) > 8<<10 {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", "the request is at most 8 KB")
		return
	}
	var in struct {
		Fields json.RawMessage `json:"fields"`
		AgeMS  *float64        `json:"age_ms"`
	}
	if json.Unmarshal(raw, &in) != nil {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON object {fields: {…the card's template fields}, age_ms: how old the value is}")
		return
	}
	x, _, err := p.readHub(actor)
	if err != nil {
		writeAppError(w, err)
		return
	}
	now := p.clock().UnixMilli()
	m := x.get(bot, slug)
	if m == nil || m.expired(now) {
		notFound()
		return
	}
	if m.Live == nil || m.Template == "" {
		fail(w, http.StatusConflict, "not_live", "the card has no live source (the bot did not bind one, or unbound it)")
		return
	}
	badFields := func(detail string) { fail(w, http.StatusBadRequest, "bad_fields", detail) }
	if !present(in.Fields) || string(in.Fields) == "null" {
		badFields("fields is required: the card's " + m.Template + " template fields")
		return
	}
	fields, problem := compactJSON("fields", in.Fields, hubMaxData, true)
	if problem == "" {
		problem = checkHubFields(m.Template, fields)
	}
	if problem != "" {
		badFields(problem)
		return
	}
	// The server's stamp: now − age_ms, within [0, now].
	age := 0.0
	if in.AgeMS != nil && *in.AgeMS > 0 {
		age = min(*in.AgeMS, float64(now))
	}
	stamp := now - int64(age)
	var refusal map[string]any
	refusalStatus := 0
	stale, changed := false, false
	var storedChecked int64
	storedRev := 0
	var prior hubBody // the body as this write found it, to put back if the card changed under the write
	hubHook("live_body")
	body, err := p.updateHubBody(actor, bot, slug, func(b *hubBody) error {
		refusal, refusalStatus, stale, changed = nil, 0, false, false
		storedChecked, storedRev = b.CheckedAt, b.DataRev
		switch {
		case b.HTMLRev == 0:
			return errHubGone // no body: removed meanwhile (never write an orphan body)
		case b.Born != 0 && m.Born != 0 && b.Born != m.Born:
			return errHubReplaced
		case b.Live != m.Live.key():
			refusal, refusalStatus = map[string]any{"ok": false, "error": "not_live",
				"detail": "the card's source changed meanwhile: read the Hub again"}, http.StatusConflict
			return errHubUnchanged
		case stamp <= b.CheckedAt:
			stale = true
			return errHubUnchanged
		}
		if wait := b.DeviceAt + hubLiveWriteEvery.Milliseconds() - now; b.DeviceAt > 0 && wait > 0 {
			refusal, refusalStatus = map[string]any{"ok": false, "error": "rate_limited", "retry_after": float64(wait) / 1000,
				"retry_after_ms": wait, "detail": "at most one device write per 20 s per widget"}, http.StatusTooManyRequests
			return errHubUnchanged
		}
		prior = *b // a shallow copy: the write below replaces values, never changes them in place
		next := hubKeepTitle(fields, b.Fields)
		if len(next) > hubMaxData {
			refusal, refusalStatus = map[string]any{"ok": false, "error": "bad_fields", "detail": fmt.Sprintf(
				"fields is %d bytes as JSON with the card's title; at most %d", len(next), hubMaxData)}, http.StatusBadRequest
			return errHubUnchanged
		}
		if !jsonEqual(next, b.Fields) {
			// A new value: a data_rev from the person's counter, as a bot's fields write draws (no 2 s limit here).
			n, err := p.nextHubSeq(actor)
			if err != nil {
				return err
			}
			b.Fields, b.Data, b.DataRev = next, next, n
			changed = true
		}
		b.CheckedAt, b.DeviceAt = stamp, now
		b.UpdatedAt = max(b.UpdatedAt, stamp)
		return nil
	})
	switch {
	case refusal != nil:
		writeJSON(w, refusalStatus, refusal)
		return
	case stale:
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "stale": true, "checked_at": storedChecked, "data_rev": storedRev,
			"changed": false})
		return
	case err != nil:
		writeAppError(w, err)
		return
	}
	// Removed (or removed and posted again, or given another template or source) between the read and the write: a body
	// this write changed must not outlive the widget, fields checked against another template are taken back, and
	// nothing is announced.
	hubHook("live_written")
	y, _, err := p.readHub(actor)
	if err != nil {
		writeAppError(w, err)
		return
	}
	switch after := y.get(bot, slug); {
	case after == nil:
		p.deleteHubBody(actor, bot, slug)
		fail(w, http.StatusNotFound, "hub_widget_not_found", "the widget was removed meanwhile")
		return
	case after.Born != m.Born || after.CreatedAt != m.CreatedAt:
		writeAppError(w, errHubReplaced)
		return
	case after.Template != m.Template || after.Live.key() != m.Live.key():
		p.revertHubLiveWrite(actor, bot, slug, body, &prior)
		fail(w, http.StatusConflict, "not_live", "the card's template or source changed meanwhile: read the Hub again")
		return
	}
	if !y.muted(bot) {
		event := map[string]any{"bot": bot, "slug": slug, "id": m.ID, "kind": "update", "data_rev": body.DataRev,
			"checked_at": body.CheckedAt}
		if changed {
			event["data"] = decodedJSON(body.Data)
			event["fields"] = decodedJSON(body.Fields)
		}
		p.hubChanged(actor, event)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "checked_at": body.CheckedAt, "data_rev": body.DataRev, "changed": changed})
}

// revertHubLiveWrite puts back the body a device write replaced, by compare-and-set, only while the body is still the
// one that write left (any later write, the bot's included, wins).
func (p *Plugin) revertHubLiveWrite(user, bot, slug string, written, prior *hubBody) {
	_, _ = p.updateHubBody(user, bot, slug, func(b *hubBody) error {
		if b.HTMLRev == 0 || b.DataRev != written.DataRev || b.CheckedAt != written.CheckedAt || b.DeviceAt != written.DeviceAt ||
			string(b.Fields) != string(written.Fields) {
			return errHubUnchanged
		}
		*b = *prior
		return nil
	})
}

// hubKeepTitle: a device's fields with the stored fields' title when they have none (the device's key order kept).
func hubKeepTitle(fields, stored json.RawMessage) json.RawMessage {
	var dev, old map[string]json.RawMessage
	if json.Unmarshal(fields, &dev) != nil || json.Unmarshal(stored, &old) != nil {
		return fields
	}
	if _, has := dev["title"]; has {
		return fields
	}
	title, ok := old["title"]
	if !ok || string(title) == "null" {
		return fields
	}
	var buf bytes.Buffer
	if json.Compact(&buf, title) != nil {
		return fields
	}
	out := `{"title":` + buf.String()
	if len(dev) > 0 {
		out += "," + string(fields[1:])
	} else {
		out += "}"
	}
	return json.RawMessage(out)
}

// jsonEqual: the same JSON value (key order aside); nothing equals only nothing.
func jsonEqual(a, b json.RawMessage) bool {
	if len(a) == 0 || len(b) == 0 {
		return len(a) == len(b)
	}
	var va, vb any
	if json.Unmarshal(a, &va) != nil || json.Unmarshal(b, &vb) != nil {
		return string(a) == string(b)
	}
	ja, _ := json.Marshal(va)
	jb, _ := json.Marshal(vb)
	return string(ja) == string(jb)
}

// PUT /v1/hub/mute {bot, muted}: the person mutes or unmutes a bot's Hub widgets on every device.
func (p *Plugin) handleHubMute(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		Bot   string `json:"bot"`
		Muted *bool  `json:"muted"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4<<10)).Decode(&in); err != nil || !model.IsValidId(in.Bot) || in.Muted == nil {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON object {bot: <user id>, muted: true|false}")
		return
	}
	changed := false
	x, err := p.updateHub(actor, func(x *hubIndex) error {
		changed = x.muted(in.Bot) != *in.Muted
		if !changed {
			return errHubUnchanged
		}
		if *in.Muted {
			x.Muted = append(x.Muted, in.Bot)
			sort.Strings(x.Muted)
		} else {
			kept := []string{}
			for _, b := range x.Muted {
				if b != in.Bot {
					kept = append(kept, b)
				}
			}
			x.Muted = kept
		}
		return nil
	})
	if err != nil {
		writeAppError(w, err)
		return
	}
	rev := p.hubRev(actor)
	if changed {
		rev = p.bumpHubRev(actor)
		p.hubChanged(actor, map[string]any{"bot": in.Bot, "kind": "mute", "rev": rev, "muted": *in.Muted})
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "muted_bots": append([]string{}, x.Muted...), "rev": rev})
}

// checkHubSnapshot: a hub_snapshot command (v2) is about the bot's own widgets for the person: slug (one of them) or
// none / "all" (every one). The device renders them; the plugin only checks there is something of the bot's.
func (p *Plugin) checkHubSnapshot(actor, user string, args map[string]any) *apiError {
	slug, _ := args["slug"].(string)
	slug = strings.TrimSpace(slug)
	if slug != "" && slug != "all" && !widgetIDPattern.MatchString(slug) {
		return &apiError{http.StatusBadRequest, "bad_args", "slug is one of your Hub widgets' slugs, or \"all\""}
	}
	x, _, err := p.readHub(user)
	if err != nil {
		return &apiError{http.StatusServiceUnavailable, "store_failed", "the Hub could not be read"}
	}
	now := p.clock().UnixMilli()
	mine := 0
	for _, m := range x.Widgets[actor] {
		if !m.expired(now) {
			mine++
		}
	}
	if slug != "" && slug != "all" {
		if m := x.get(actor, slug); m == nil || m.expired(now) {
			return &apiError{http.StatusNotFound, "hub_widget_not_found", "you have no Hub widget " + slug + " for this person"}
		}
	} else if mine == 0 {
		return &apiError{http.StatusNotFound, "no_hub_widgets", "you have no Hub widgets for this person"}
	}
	return nil
}

// looksLikeSpec: a relevance object that is a compiled spec ({v, rules, …}) rather than 0.13.0's opaque hints.
func looksLikeSpec(raw json.RawMessage) bool {
	var m map[string]json.RawMessage
	if json.Unmarshal(raw, &m) != nil {
		return false
	}
	_, hasV := m["v"]
	_, hasRules := m["rules"]
	return hasV || hasRules
}

// PUT /v1/hub/scenes {user_id, channel_id, scenes: compiled | null} (a bot): the bot's Hub scenes for the person
// (relevance/SPEC.md §4), checked as a device would need them; null removes them. Devices get hub_changed kind
// scenes and read them in GET /v1/hub's scenes (bot → scenes).
func (p *Plugin) handleHubScenes(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		UserID    string          `json:"user_id"`
		ChannelID string          `json:"channel_id"`
		Scenes    json.RawMessage `json:"scenes"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, hubMaxBody)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body: {user_id, channel_id, scenes}")
		return
	}
	if !model.IsValidId(in.UserID) || !model.IsValidId(in.ChannelID) {
		fail(w, http.StatusBadRequest, "bad_request", "user_id and channel_id are required")
		return
	}
	if !p.checkHubBot(w, actor, in.UserID, in.ChannelID) {
		return
	}
	var scenes json.RawMessage
	if len(in.Scenes) > 0 && string(in.Scenes) != "null" {
		compact, problem := compactJSON("scenes", in.Scenes, hubMaxRelevance, true)
		if problem != "" {
			fail(w, http.StatusBadRequest, "bad_relevance", problem)
			return
		}
		if err := relevance.ValidateScenes(compact); err != nil {
			fail(w, http.StatusBadRequest, "bad_relevance", err.Error())
			return
		}
		scenes = compact
	}
	var muted, changed bool
	_, err := p.updateHub(in.UserID, func(x *hubIndex) error {
		muted, changed = x.muted(actor), false
		if scenes == nil {
			if _, had := x.Scenes[actor]; !had {
				return errHubUnchanged
			}
			delete(x.Scenes, actor)
			changed = true
			return nil
		}
		if x.Scenes == nil {
			x.Scenes = map[string]json.RawMessage{}
		}
		if bytes.Equal(x.Scenes[actor], scenes) {
			return errHubUnchanged
		}
		x.Scenes[actor] = scenes
		changed = true
		return nil
	})
	if err != nil {
		writeAppError(w, err)
		return
	}
	rev := p.hubRev(in.UserID)
	if changed && !muted {
		rev = p.bumpHubRev(in.UserID)
		p.hubChanged(in.UserID, map[string]any{"bot": actor, "kind": "scenes", "rev": rev})
	}
	out := map[string]any{"ok": true, "scenes": json.RawMessage("null"), "rev": rev, "muted": muted}
	if scenes != nil {
		out["scenes"] = scenes
	}
	writeJSON(w, http.StatusOK, out)
}
