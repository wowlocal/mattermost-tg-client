package main

// Home Screen widgets (docs/relay-home-widgets.md, «Review and decisions» 2, 5, 10, 12, 16; plugin 0.18.0, feature
// home_widgets): cards a bot makes for the person's iOS/Android Home Screen, drawn natively by the widget extension
// from template + fields. They are their own space beside the Hub (decision 5): their own index, bodies, rev, limits,
// templates and event; no html, no relevance, no mute, no default expiry. Never in GET /v1/hub, never hub_changed.
//
//	GET    /v1/home?user_id=&channel_id=            bot: {widgets (its own), removed, removed_until, limits}
//	GET    /v1/home[?if_rev=N]                      person: {widgets (all bots), rev}; 304 when if_rev is the rev
//	POST   /v1/home/widgets {user_id, channel_id, slug, title, template, fields, visual?, link?, live?, stale_after?,
//	                        expires_at?|expires_in?, after_removal?, announce? (new or revived cards; true: also a
//	                        replace; false: never), lang?}
//	                                                bot: create or replace → {ok, widget, created, not_modified?,
//	                                                post_id?, warning?}; the announce post carries props relay_home
//	PATCH  /v1/home/widgets/{slug} {user_id, channel_id, fields? (merged at the top level; a null drops a key),
//	                        title?, template? (with fields, which then replace), visual?, link?, live?, stale_after?,
//	                        expires_at?|expires_in?, if_data_rev?}
//	                                                bot → {ok, widget, not_modified?, warning?}; 429 {retry_after}
//	                                                for fields faster than one write per 2 s per card
//	DELETE /v1/home/widgets/{slug}?user_id=&channel_id=   bot
//	DELETE /v1/home/widgets/{bot}/{slug}            person: remove (tombstone 7 d; the bot learns removed_by_person)
//	PUT    /v1/home/widgets/{bot}/{slug}/live {fields, age_ms, device_id?}
//	                                                person: a device's check of a live card (the Hub's semantics)
//	POST   /v1/home/widgets/{bot}/{slug}/action {ops: [{op_id, side, delta}] | [{op_id, row, key, set|add}],
//	                        device_id?}         person: scoreboard scores, commutative and idempotent by op_id; a
//	                                                list's row action into fields.row_state (home_rows.go)
//	plugin → WS custom_org.relaychat.browser_home_changed {kind: post|update|remove, bot, slug, id, rev, data_rev?,
//	                                                fields?, checked_at?, widget? (the view), by? (bot, person,
//	                                                device, expiry), created?, meta?,
//	                                                device_id? (the device that wrote it)}
//	POST   /v1/home/push, DELETE /v1/home/push/{device_id}, GET /v1/home/push: widget pushes (homepush.go)
//
// Storage: home:<user> (the index, compare-and-set: each card's meta and the tombstones); homew:<user>:<bot>:<slug>
// (fields, data_rev, the live check, the last op ids); homerev:<user> (the person's rev: every change a device can
// see moves it, live checks and actions included, so the widget extension's if_rev poll never misses one);
// homeseq:<user> gives every data_rev and born.
//
// Why a copy of the Hub's handlers rather than the Hub's handlers parametrised by a space: the Hub's POST/PATCH are
// built around html, data, mute, relevance and sizes, which home cards have none of, while home cards add the fields
// merge, the announce post and the scoreboard action. A space parameter would put a branch in every Hub path; here
// hub.go is untouched apart from the list row limit becoming a parameter, and home cards reuse the Hub's pure parts:
// checkHubBot, the field checks of stat/progress/list, parseHubLink, parseHubVisual, parseHubLive,
// checkHubLiveSource, hubExpiry, compactJSON, hubKeepTitle, jsonEqual.

import (
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	homeMaxPerBot    = 8
	homeMaxPerPerson = 24
	homeMaxFields    = 2048
	homeMaxRows      = 8
	homeMaxNote      = 600
	homeMaxName      = 20
	homeMaxScore     = 9999
	homeMaxStep      = 100
	// The scoreboard action: op ids kept per card, the rate window and its cap, ops per request.
	homeOpsKept       = 64
	homeOpsWindow     = 10 * time.Second
	homeOpsPerWindow  = 50
	homeMaxOpsPerCall = 50
	// homeAnnounceProp: the announce post's props key ({slug, bot, title}); Relay draws «На экран «Домой»» under it.
	homeAnnounceProp = "relay_home"
)

var (
	homeTemplates = map[string]bool{"stat": true, "progress": true, "list": true, "note": true, "scoreboard": true}
	homeOpID      = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)
)

// homeMeta: a card in the person's index (its fields are in the body).
type homeMeta struct {
	ID         string          `json:"id"`
	Bot        string          `json:"bot"`
	ChannelID  string          `json:"channel_id"`
	Slug       string          `json:"slug"`
	Title      string          `json:"title"`
	Template   string          `json:"template"`
	Visual     json.RawMessage `json:"visual,omitempty"`
	Link       hubLink         `json:"link"`
	StaleAfter int             `json:"stale_after,omitempty"`
	ExpiresAt  int64           `json:"expires_at,omitempty"`
	CreatedAt  int64           `json:"created_at"`
	UpdatedAt  int64           `json:"updated_at"`
	// Born: a number from homeseq given when the slug is created (as the Hub's), so a write never lands in a card
	// removed and posted again meanwhile.
	Born int      `json:"born"`
	Live *hubLive `json:"live,omitempty"`
}

func (m *homeMeta) expired(now int64) bool { return m.ExpiresAt > 0 && m.ExpiresAt <= now }

// homeIndex: home:<user>.
type homeIndex struct {
	Widgets map[string]map[string]*homeMeta `json:"widgets,omitempty"`
	// Removed: "<bot>/<slug>" → until (ms): the person removed it; the bot's re-post is refused until then.
	Removed map[string]int64 `json:"removed,omitempty"`
}

func (x *homeIndex) get(bot, slug string) *homeMeta {
	if x.Widgets[bot] == nil {
		return nil
	}
	return x.Widgets[bot][slug]
}

func (x *homeIndex) count() int {
	n := 0
	for _, m := range x.Widgets {
		n += len(m)
	}
	return n
}

func (x *homeIndex) remove(bot, slug string) {
	if x.Widgets[bot] == nil {
		return
	}
	delete(x.Widgets[bot], slug)
	if len(x.Widgets[bot]) == 0 {
		delete(x.Widgets, bot)
	}
}

func (x *homeIndex) purge(now int64) []*homeMeta {
	var gone []*homeMeta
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

// homeBody: homew:<user>:<bot>:<slug>. DataRev 0 means no body (a card always has one from its post).
type homeBody struct {
	Fields  json.RawMessage `json:"fields,omitempty"`
	DataRev int             `json:"data_rev"`
	// DataAt: the bot's last fields write (ms), for the 2 s limit (device checks and the person's actions do not
	// move it).
	DataAt    int64 `json:"data_at,omitempty"`
	UpdatedAt int64 `json:"updated_at"`
	Born      int   `json:"born"`
	// Live, CheckedAt, DeviceAt: as hubBody's.
	Live      string `json:"live,omitempty"`
	CheckedAt int64  `json:"checked_at,omitempty"`
	DeviceAt  int64  `json:"device_at,omitempty"`
	// Ops: the last homeOpsKept op ids applied (oldest first); OpAt: when each op of the last homeOpsWindow was
	// applied (ms), for the cap.
	Ops  []string `json:"ops,omitempty"`
	OpAt []int64  `json:"op_at,omitempty"`
}

func homeKey(user string) string                { return "home:" + user }
func homeRevKey(user string) string             { return "homerev:" + user }
func homeSeqKey(user string) string             { return "homeseq:" + user }
func homeBodyKey(user, bot, slug string) string { return "homew:" + user + ":" + bot + ":" + slug }

var errHomeGone = &appError{http.StatusNotFound, "home_widget_not_found", "the card was removed meanwhile"}
var errHomeReplaced = &appError{http.StatusConflict, "replaced", "the card was removed and posted again meanwhile: read it again (relay_home_widget_list)"}

func (p *Plugin) readHome(user string) (*homeIndex, []byte, error) {
	raw, err := p.kvGet(homeKey(user))
	if err != nil {
		return nil, nil, err
	}
	x := &homeIndex{}
	if raw != nil {
		if err := json.Unmarshal(raw, x); err != nil {
			return nil, nil, err
		}
	}
	return x, raw, nil
}

// updateHome changes the person's home index by compare-and-set (20 tries); errHubUnchanged leaves it as is.
func (p *Plugin) updateHome(user string, change func(x *homeIndex) error) (*homeIndex, error) {
	for range 20 {
		x, raw, err := p.readHome(user)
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
		ok, err := p.kvSet(homeKey(user), raw, value, 0)
		if err != nil {
			return nil, err
		}
		if ok {
			return x, nil
		}
	}
	return nil, errContention
}

func (p *Plugin) readHomeBody(user, bot, slug string) (*homeBody, []byte, error) {
	raw, err := p.kvGet(homeBodyKey(user, bot, slug))
	if err != nil || raw == nil {
		return nil, nil, err
	}
	b := &homeBody{}
	if err := json.Unmarshal(raw, b); err != nil {
		return nil, nil, err
	}
	return b, raw, nil
}

// updateHomeBody changes a card's body by compare-and-set (20 tries); change gets an empty body when there is none and
// may return errHubUnchanged (returned as is) to write nothing.
func (p *Plugin) updateHomeBody(user, bot, slug string, change func(b *homeBody) error) (*homeBody, error) {
	for range 20 {
		b, raw, err := p.readHomeBody(user, bot, slug)
		if err != nil {
			return nil, err
		}
		if b == nil {
			b = &homeBody{}
		}
		if err := change(b); err != nil {
			return b, err
		}
		value, err := json.Marshal(b)
		if err != nil {
			return nil, err
		}
		ok, err := p.kvSet(homeBodyKey(user, bot, slug), raw, value, 0)
		if err != nil {
			return nil, err
		}
		if ok {
			return b, nil
		}
	}
	return nil, errContention
}

func (p *Plugin) nextHomeSeq(user string) (int, error) {
	for range 20 {
		raw, err := p.kvGet(homeSeqKey(user))
		if err != nil {
			return 0, err
		}
		n, _ := strconv.ParseInt(string(raw), 10, 64)
		next := []byte(strconv.FormatInt(n+1, 10))
		ok, err := p.kvSet(homeSeqKey(user), raw, next, 0)
		if err != nil {
			return 0, err
		}
		if ok {
			return int(n + 1), nil
		}
	}
	return 0, errContention
}

func (p *Plugin) bumpHomeRev(user string) int64 {
	for range 20 {
		raw, err := p.kvGet(homeRevKey(user))
		if err != nil {
			break
		}
		n, _ := strconv.ParseInt(string(raw), 10, 64)
		next := []byte(strconv.FormatInt(n+1, 10))
		if ok, err := p.kvSet(homeRevKey(user), raw, next, 0); err == nil && ok {
			return n + 1
		}
	}
	return p.homeRev(user)
}

func (p *Plugin) homeRev(user string) int64 {
	raw, _ := p.kvGet(homeRevKey(user))
	n, _ := strconv.ParseInt(string(raw), 10, 64)
	return n
}

// deleteHomeBody deletes a removed card's body unless the slug was posted again meanwhile (as deleteHubBody).
func (p *Plugin) deleteHomeBody(user, bot, slug string) {
	raw, err := p.kvGet(homeBodyKey(user, bot, slug))
	if err != nil || raw == nil {
		return
	}
	hubHook("home_body_delete")
	x, _, err := p.readHome(user)
	if err != nil || x.get(bot, slug) != nil {
		return
	}
	_, _ = p.kvSet(homeBodyKey(user, bot, slug), raw, nil, 0)
}

func (p *Plugin) deleteHomeBodies(user string, gone []*homeMeta) {
	for _, m := range gone {
		p.deleteHomeBody(user, m.Bot, m.Slug)
	}
}

// homeExpired: cards a purge dropped (expired) are removed for the person's devices too: the rev moves (the widget
// extension's if_rev poll would otherwise keep a 304 and the card) and each gets home_changed kind remove, by expiry.
func (p *Plugin) homeExpired(user string, gone []*homeMeta) {
	if len(gone) == 0 {
		return
	}
	p.deleteHomeBodies(user, gone)
	rev := p.bumpHomeRev(user)
	for _, m := range gone {
		p.homeChanged(user, map[string]any{"bot": m.Bot, "slug": m.Slug, "id": hubWidgetID(m.Bot, m.Slug), "kind": "remove",
			"rev": rev, "by": "expiry"})
	}
}

// purgeHome drops expired cards and tombstones lazily (on a read); expired cards are removed as homeExpired says.
func (p *Plugin) purgeHome(user string, x *homeIndex) *homeIndex {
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
	var gone []*homeMeta
	next, err := p.updateHome(user, func(y *homeIndex) error {
		gone = y.purge(now)
		return nil
	})
	if err != nil {
		return x
	}
	p.homeExpired(user, gone)
	return next
}

func (p *Plugin) homeChanged(user string, payload map[string]any) {
	p.API.PublishWebSocketEvent("home_changed", payload, &model.WebsocketBroadcast{UserId: user})
	p.homeKeyChanged(user, payload)
}

// homeView: a card as the lists, answers and events carry it.
func homeView(m *homeMeta, b *homeBody, bot *model.User) map[string]any {
	out := map[string]any{"id": m.ID, "bot": m.Bot, "channel_id": m.ChannelID, "slug": m.Slug, "title": m.Title,
		"template": m.Template, "link": m.Link, "fields": json.RawMessage("null"), "data_rev": 0,
		"created_at": m.CreatedAt, "updated_at": m.UpdatedAt}
	if bot != nil {
		out["bot_username"] = bot.Username
		out["bot_display_name"] = displayName(bot)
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
	if m.Live != nil {
		out["live"] = m.Live
	}
	if b != nil {
		if b.CheckedAt > 0 {
			out["checked_at"] = b.CheckedAt
		}
		if len(b.Fields) > 0 {
			out["fields"] = b.Fields
		}
		out["data_rev"] = b.DataRev
		if b.UpdatedAt > m.UpdatedAt {
			out["updated_at"] = b.UpdatedAt
		}
	}
	return out
}

// plainView: the view as plain maps, lists and scalars (a WebSocket payload crosses the plugin RPC by gob).
func plainView(v map[string]any) any {
	raw, _ := json.Marshal(v)
	return decodedJSON(raw)
}

func sortedHomeWidgets(list []*homeMeta) {
	sort.Slice(list, func(i, j int) bool {
		if list[i].CreatedAt != list[j].CreatedAt {
			return list[i].CreatedAt > list[j].CreatedAt
		}
		return list[i].ID < list[j].ID
	})
}

// MARK: routes

func (p *Plugin) serveHome(w http.ResponseWriter, r *http.Request, actor, path string) {
	rest := strings.TrimPrefix(path, "/v1/home")
	switch {
	case rest == "" && r.Method == http.MethodGet:
		if q := r.URL.Query().Get("user_id"); q != "" && q != actor {
			p.handleBotGetHome(w, r, actor, q)
			return
		}
		p.handlePersonGetHome(w, r, actor)
	case rest == "/widgets" && r.Method == http.MethodPost:
		p.handleHomePost(w, r, actor)
	case rest == "/push" || strings.HasPrefix(rest, "/push/"):
		p.serveHomePush(w, r, actor, strings.TrimPrefix(rest, "/push"))
	case strings.HasPrefix(rest, "/widgets/"):
		parts := strings.Split(strings.TrimPrefix(rest, "/widgets/"), "/")
		switch {
		case len(parts) == 1 && r.Method == http.MethodPatch:
			p.handleHomePatch(w, r, actor, parts[0])
		case len(parts) == 1 && r.Method == http.MethodDelete:
			p.handleHomeBotDelete(w, r, actor, parts[0])
		case len(parts) == 2 && r.Method == http.MethodDelete:
			p.handleHomePersonRemove(w, actor, parts[0], parts[1])
		case len(parts) == 3 && parts[2] == "live" && r.Method == http.MethodPut:
			p.handleHomeLiveWrite(w, r, actor, parts[0], parts[1])
		case len(parts) == 3 && parts[2] == "action" && r.Method == http.MethodPost:
			p.handleHomeAction(w, r, actor, parts[0], parts[1])
		default:
			fail(w, http.StatusNotFound, "not_found", "unknown route")
		}
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

// GET /v1/home[?if_rev=N] (the person): every bot's cards and the rev; 304 when if_rev equals the rev (the widget
// extension's poll). Cards of a deleted bot, or of one the server no longer lets place widgets, are dropped.
func (p *Plugin) handlePersonGetHome(w http.ResponseWriter, r *http.Request, actor string) {
	x, _, err := p.readHome(actor)
	if err != nil {
		writeAppError(w, err)
		return
	}
	x = p.purgeHome(actor, x)
	now := p.clock().UnixMilli()
	cfg := p.config()
	users := map[string]*model.User{}
	var list []*homeMeta
	var dropped []string
	for bot, m := range x.Widgets {
		u, appErr := p.API.GetUser(bot)
		if appErr == nil && (u == nil || u.DeleteAt != 0 || !cfg.widgetBotAllowed(u)) {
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
		var gone []*homeMeta
		if _, err := p.updateHome(actor, func(y *homeIndex) error {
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
		}); err == nil && len(gone) > 0 {
			p.deleteHomeBodies(actor, gone)
			p.bumpHomeRev(actor) // the list changed: a device's if_rev must not hide it
		}
	}
	rev := p.homeRev(actor)
	w.Header().Set("X-Relay-Home-Rev", strconv.FormatInt(rev, 10))
	if q := r.URL.Query().Get("if_rev"); q != "" {
		if n, err := strconv.ParseInt(q, 10, 64); err == nil && n == rev {
			w.WriteHeader(http.StatusNotModified)
			return
		}
	}
	sortedHomeWidgets(list)
	widgets := []map[string]any{}
	for _, m := range list {
		b, _, _ := p.readHomeBody(actor, m.Bot, m.Slug)
		widgets = append(widgets, homeView(m, b, users[m.Bot]))
	}
	writeJSON(w, http.StatusOK, map[string]any{"widgets": widgets, "rev": rev})
}

// GET /v1/home?user_id=&channel_id= (a bot): its own cards for the person, the slugs the person removed, the limits.
func (p *Plugin) handleBotGetHome(w http.ResponseWriter, r *http.Request, actor, user string) {
	if !p.checkHubBot(w, actor, user, r.URL.Query().Get("channel_id")) {
		return
	}
	caller, _ := p.API.GetUser(actor)
	x, _, err := p.readHome(user)
	if err != nil {
		writeAppError(w, err)
		return
	}
	x = p.purgeHome(user, x)
	var list []*homeMeta
	for _, m := range x.Widgets[actor] {
		list = append(list, m)
	}
	sortedHomeWidgets(list)
	widgets := []map[string]any{}
	for _, m := range list {
		b, _, _ := p.readHomeBody(user, m.Bot, m.Slug)
		widgets = append(widgets, homeView(m, b, caller))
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
	writeJSON(w, http.StatusOK, map[string]any{"widgets": widgets, "removed": removed, "removed_until": until,
		"limits": map[string]any{"per_bot": homeMaxPerBot, "per_person": homeMaxPerPerson, "used_by_you": len(list)}})
}

// MARK: validation

// homeInput: POST and PATCH bodies. Raw fields distinguish absent from null.
type homeInput struct {
	UserID       string          `json:"user_id"`
	ChannelID    string          `json:"channel_id"`
	Slug         string          `json:"slug"`
	Title        *string         `json:"title"`
	Template     *string         `json:"template"`
	Fields       json.RawMessage `json:"fields"`
	Visual       json.RawMessage `json:"visual"`
	Live         json.RawMessage `json:"live"`
	Link         json.RawMessage `json:"link"`
	StaleAfter   *int            `json:"stale_after"`
	ExpiresAt    *int64          `json:"expires_at"`
	ExpiresIn    *int64          `json:"expires_in"`
	AfterRemoval bool            `json:"after_removal"`
	IfDataRev    *int            `json:"if_data_rev"`
	Announce     *bool           `json:"announce"`
	Lang         string          `json:"lang"`
	HTML         json.RawMessage `json:"html"`
	// RootID: the thread the bot's conversation is in (Hermes plugin 0.32.1): the announcement goes there, next to
	// the bot's reply that points at it (vitalik review 2026-12-21: «нажми под сообщением выше» while the message was
	// a new top-level post outside the topic).
	RootID string `json:"root_id"`
}

func decodeHomeInput(w http.ResponseWriter, r *http.Request) (*homeInput, bool) {
	body, err := io.ReadAll(io.LimitReader(r.Body, hubMaxBody+1))
	if err != nil || len(body) > hubMaxBody {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("the request is at most %d KB", hubMaxBody>>10))
		return nil, false
	}
	in := &homeInput{}
	if err := json.Unmarshal(body, in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body: "+err.Error())
		return nil, false
	}
	return in, true
}

const homeTemplateList = "stat, progress, list, note or scoreboard"

// homeMetaChange applies the input's meta fields (title, template, link, stale_after, expiry, visual, live) to m.
func (p *Plugin) homeMetaChange(in *homeInput, m *homeMeta) string {
	if in.Title != nil {
		t := strings.TrimSpace(*in.Title)
		if t == "" || len([]rune(t)) > hubMaxTitle || cleanText(t) != "" {
			return fmt.Sprintf("title is 1 to %d characters", hubMaxTitle)
		}
		m.Title = t
	}
	if in.Template != nil {
		t := strings.TrimSpace(*in.Template)
		switch {
		case t == "chart" || t == "snapshot":
			return "the " + t + " template is not available for Home Screen widgets yet: use " + homeTemplateList
		case !homeTemplates[t]:
			return "template is " + homeTemplateList + " (a Home Screen widget is drawn natively from its fields; there is no html)"
		}
		m.Template = t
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
	exp, problem := p.hubExpiry(&hubInput{ExpiresAt: in.ExpiresAt, ExpiresIn: in.ExpiresIn})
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
		var v struct {
			Chart string `json:"chart"`
		}
		if json.Unmarshal(m.Visual, &v) == nil && v.Chart != "" && !containsString(hubVisualCharts[v.Chart], m.Template) {
			m.Visual = nil
		}
	}
	if present(in.Live) {
		if !homeLiveSupported && strings.TrimSpace(string(in.Live)) != "null" {
			return homeLiveUnsupported
		}
		l, problem := parseHubLive(in.Live)
		if problem != "" {
			return problem
		}
		m.Live = l
	}
	return ""
}

// homeLiveSupported: Relay runs no phone-side sources for home cards in v1 (rc-2 QA HOME-010: a stat card bound live
// kept the bot's placeholder for good), so a bot is told so instead of promising a live card. The binding's code
// stays for the release that runs them (tests turn it on).
var homeLiveSupported = false

const homeLiveUnsupported = "live is not supported for Home Screen widgets yet (Relay does not run an app's widget " +
	"for a home card in this version): put the value in fields and keep it current with relay_home_widget_update " +
	"(a cron job for a value that changes on its own)"

// homeFields: a template's fields compacted (the bot's key order kept) and checked, or the problem.
func homeFields(template string, raw json.RawMessage) (json.RawMessage, string) {
	f, problem := compactJSON("fields", raw, homeFieldsLimit(template), true)
	if problem != "" {
		return nil, problem
	}
	if f == nil {
		return nil, "fields must be a JSON object"
	}
	if template == "list" && len(f) > homeMaxFields && !homeListActive(f) {
		return nil, fmt.Sprintf("fields is %d bytes as JSON; at most %d (%d for a list with bind or action)", len(f), homeMaxFields, homeListMaxFields)
	}
	if problem := checkHomeFields(template, f); problem != "" {
		return nil, problem
	}
	return f, ""
}

// checkHomeFields: a home template's fields (docs/relay-home-widgets.md D2, infra/relay-browser/hub/home-vectors.json),
// or the problem. stat and progress are the Hub's; list is the Hub's with 8 rows.
func checkHomeFields(template string, raw json.RawMessage) string {
	switch template {
	case "stat", "progress":
		return checkHubFields(template, raw)
	case "list":
		// A Home Screen list may carry rows the phone binds (sort by distance, filter by the person's marks) and an
		// action on each row (home_rows.go); the Hub's list is unchanged.
		maxRows := homeMaxRows
		if homeListActive(raw) {
			maxRows = homeListMaxRows
		}
		if problem := checkTemplateFields(template, raw, maxRows); problem != "" {
			return problem
		}
		return checkHomeListExtras(raw)
	case "note", "scoreboard":
	default:
		return "template is " + homeTemplateList
	}
	var f map[string]any
	if json.Unmarshal(raw, &f) != nil || f == nil {
		return "fields must be a JSON object"
	}
	str := func(key string) string {
		if v, ok := f[key]; ok && v != nil {
			if _, isStr := v.(string); !isStr {
				return "fields." + key + " must be a string"
			}
		}
		return ""
	}
	integer := func(v any) (int, bool) {
		n, ok := v.(float64)
		if !ok || n != math.Trunc(n) || math.IsInf(n, 0) {
			return 0, false
		}
		return int(n), true
	}
	problems := []string{str("title"), str("caption")}
	if v, ok := f["tone"]; ok && v != nil {
		if s, _ := v.(string); !hubTones[s] {
			problems = append(problems, "fields.tone is one of bad, info, neutral, ok, warn")
		}
	}
	switch template {
	case "note":
		text, when := "", false
		if v, ok := f["text"]; ok && v != nil {
			s, isStr := v.(string)
			switch {
			case !isStr:
				problems = append(problems, "fields.text must be a string")
			case len([]rune(s)) > homeMaxNote:
				problems = append(problems, fmt.Sprintf("fields.text is %d characters; at most %d", len([]rune(s)), homeMaxNote))
			}
			text = strings.TrimSpace(s)
		}
		if v, ok := f["when"]; ok && v != nil {
			when = true
			const shape = "fields.when is a time with its offset (ISO 8601, e.g. 2026-12-15T14:30:00+03:00) or ms since 1970"
			switch t := v.(type) {
			case string:
				if _, err := time.Parse(time.RFC3339, strings.TrimSpace(t)); err != nil {
					problems = append(problems, shape)
				}
			case float64:
				if n, ok := integer(t); !ok || n <= 0 {
					problems = append(problems, shape)
				}
			default:
				problems = append(problems, shape)
			}
		}
		if text == "" && !when {
			problems = append(problems, "fields.text or fields.when is required for the note template")
		}
	case "scoreboard":
		const shape = "fields.sides is exactly two sides: [{name, score}, {name, score}]"
		sides, isList := f["sides"].([]any)
		if !isList || len(sides) != 2 {
			problems = append(problems, shape)
		} else {
			for i, s := range sides {
				side, isObj := s.(map[string]any)
				if !isObj {
					problems = append(problems, shape)
					break
				}
				name, isStr := side["name"].(string)
				if !isStr {
					problems = append(problems, fmt.Sprintf("fields.sides[%d].name is required: a string of at most %d characters", i, homeMaxName))
				} else if len([]rune(name)) > homeMaxName {
					problems = append(problems, fmt.Sprintf("fields.sides[%d].name is %d characters; at most %d", i, len([]rune(name)), homeMaxName))
				}
				if n, ok := integer(side["score"]); !ok || n < 0 || n > homeMaxScore {
					problems = append(problems, fmt.Sprintf("fields.sides[%d].score is a whole number from 0 to %d", i, homeMaxScore))
				}
			}
		}
		if v, ok := f["serving"]; ok && v != nil {
			if n, ok := integer(v); !ok || n < 0 || n > 1 {
				problems = append(problems, "fields.serving is the side serving: 0 or 1")
			}
		}
		if v, ok := f["step"]; ok && v != nil {
			if n, ok := integer(v); !ok || n < 1 || n > homeMaxStep {
				problems = append(problems, fmt.Sprintf("fields.step is what ± adds: a whole number from 1 to %d", homeMaxStep))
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

// mergeHomeFields: the stored fields with the patch's top-level keys (a null drops the key); key order sorted.
func mergeHomeFields(stored, patch json.RawMessage) (json.RawMessage, string) {
	base := map[string]json.RawMessage{}
	if len(stored) > 0 {
		if json.Unmarshal(stored, &base) != nil {
			base = map[string]json.RawMessage{}
		}
	}
	var add map[string]json.RawMessage
	if json.Unmarshal(patch, &add) != nil || add == nil {
		return nil, "fields must be a JSON object"
	}
	for k, v := range add {
		if string(v) == "null" {
			delete(base, k)
		} else {
			base[k] = v
		}
	}
	return json.RawMessage(marshalPlain(base)), ""
}

// dropNulls: the fields without their null keys (a replace, where null means absent).
func dropNulls(raw json.RawMessage) json.RawMessage {
	merged, problem := mergeHomeFields(nil, raw)
	if problem != "" {
		return raw
	}
	return merged
}

// MARK: bot writes

// homeAnnounceText: the announce post's text, in the bot's language (lang, else Russian when the title has Cyrillic).
func homeAnnounceText(title string, visual json.RawMessage, lang string) string {
	icon := ""
	var v struct {
		Icon string `json:"icon"`
	}
	if json.Unmarshal(visual, &v) == nil && v.Icon != "" {
		icon = v.Icon + " "
	}
	if lang != "ru" && lang != "en" {
		lang = "en"
		for _, r := range title {
			if unicode.Is(unicode.Cyrillic, r) {
				lang = "ru"
				break
			}
		}
	}
	if lang == "ru" {
		return icon + title + " — виджет для экрана «Домой»"
	}
	return icon + title + " — a widget for your Home Screen"
}

// homeAnnounce posts the card's announcement as the bot; its props carry relay_home (Relay's «На экран «Домой»»
// button) and the plugin's note mark (the Live Activity's post hook never takes it for the bot's answer).
func (p *Plugin) homeAnnounce(bot, channel, root string, m *homeMeta, lang string) (string, error) {
	props := func() model.StringInterface {
		return model.StringInterface{noteProp: true, homeAnnounceProp: map[string]any{"slug": m.Slug, "bot": bot, "title": m.Title}}
	}
	text := homeAnnounceText(m.Title, m.Visual, lang)
	post, appErr := p.API.CreatePost(&model.Post{UserId: bot, ChannelId: channel, RootId: root, Message: text, Props: props()})
	if appErr != nil && root != "" {
		// a thread that is gone or in another channel: the chat itself, as before
		post, appErr = p.API.CreatePost(&model.Post{UserId: bot, ChannelId: channel, Message: text, Props: props()})
	}
	if appErr != nil {
		return "", appErr
	}
	return post.Id, nil
}

func (p *Plugin) botHomeSlugs(user, bot string) []string {
	x, _, _ := p.readHome(user)
	slugs := []string{}
	if x != nil {
		for s := range x.Widgets[bot] {
			slugs = append(slugs, s)
		}
	}
	sort.Strings(slugs)
	return slugs
}

func homeMetaDiffers(a, b *homeMeta) bool {
	ja, _ := json.Marshal(a)
	jb, _ := json.Marshal(b)
	return string(ja) != string(jb)
}

// homeRateLimited: the 429 answer for a bot's fields write within 2 s of its last one.
func homeRateLimited(wait int64) map[string]any {
	return map[string]any{"ok": false, "error": "rate_limited", "retry_after": float64(wait) / 1000, "retry_after_ms": wait,
		"detail": "at most one fields write per 2 s per card: send the newest value after retry_after"}
}

// POST /v1/home/widgets: a bot creates or replaces one of its Home Screen cards for the person.
func (p *Plugin) handleHomePost(w http.ResponseWriter, r *http.Request, actor string) {
	in, ok := decodeHomeInput(w, r)
	if !ok {
		return
	}
	if !p.checkHubBot(w, actor, in.UserID, in.ChannelID) {
		return
	}
	bad := func(detail string) { fail(w, http.StatusBadRequest, "bad_widget", detail) }
	in.Slug = strings.TrimSpace(in.Slug)
	switch {
	case !widgetIDPattern.MatchString(in.Slug):
		bad("slug is 1 to 30 lowercase letters, digits or '-': one per topic, reused to replace it")
		return
	case in.Title == nil:
		bad("title is required (the widget's title in the person's widget picker)")
		return
	case present(in.HTML):
		bad("a Home Screen widget has no html: it is drawn natively from template and fields")
		return
	case in.Template == nil || strings.TrimSpace(*in.Template) == "":
		bad("template is required: " + homeTemplateList)
		return
	case !present(in.Fields) || string(in.Fields) == "null":
		bad("fields is required: the template's values")
		return
	}
	now := p.clock().UnixMilli()
	next := &homeMeta{ID: hubWidgetID(actor, in.Slug), Bot: actor, ChannelID: in.ChannelID, Slug: in.Slug}
	if problem := p.homeMetaChange(in, next); problem != "" {
		bad(problem)
		return
	}
	fields, problem := homeFields(next.Template, dropNulls(in.Fields))
	if problem != "" {
		bad(problem)
		return
	}
	given := fields
	warning := ""
	if next.Live != nil {
		var refusal map[string]any
		if warning, refusal = p.checkHubLiveSource(in.UserID, actor, next.Live); refusal != nil {
			writeJSON(w, http.StatusBadRequest, refusal)
			return
		}
	}
	// A replace that changes the fields counts as a fields write (at most one per 2 s per card).
	if old, _, _ := p.readHomeBody(in.UserID, actor, in.Slug); old != nil && old.DataRev > 0 && !jsonEqual(old.Fields, keepRowState(next.Template, in.Fields, old.Fields, given)) {
		if x, _, _ := p.readHome(in.UserID); x != nil && x.get(actor, in.Slug) != nil {
			if wait := old.DataAt + hubDataEvery.Milliseconds() - now; wait > 0 {
				writeJSON(w, http.StatusTooManyRequests, homeRateLimited(wait))
				return
			}
		}
	}
	created, revived, metaChanged, born := false, false, false, 0
	var gone []*homeMeta
	var refusal *appError
	_, err := p.updateHome(in.UserID, func(x *homeIndex) error {
		gone = x.purge(now)
		created, revived, metaChanged, refusal = false, false, false, nil
		key := actor + "/" + in.Slug
		if until, removed := x.Removed[key]; removed {
			if !in.AfterRemoval {
				refusal = &appError{http.StatusConflict, "removed_by_person", fmt.Sprintf(
					"the person removed this Home Screen widget; it may not come back before %s unless they ask for it again (then post with after_removal: true)",
					time.UnixMilli(until).UTC().Format(time.RFC3339))}
				return refusal
			}
			delete(x.Removed, key)
			metaChanged, revived = true, true
		}
		old := x.get(actor, in.Slug)
		if old == nil {
			if n := len(x.Widgets[actor]); n >= homeMaxPerBot {
				refusal = &appError{http.StatusConflict, "home_full", fmt.Sprintf("you already have %d Home Screen widgets for this person (at most %d per bot): update or remove one of yours", n, homeMaxPerBot)}
				return refusal
			}
			if x.count() >= homeMaxPerPerson {
				refusal = &appError{http.StatusConflict, "home_full", fmt.Sprintf("this person has %d Home Screen widgets from all bots (at most %d): update or remove one of yours", homeMaxPerPerson, homeMaxPerPerson)}
				return refusal
			}
			var err error
			if born, err = p.nextHomeSeq(in.UserID); err != nil {
				return err
			}
			created, metaChanged = true, true
			next.CreatedAt, next.Born, next.UpdatedAt = now, born, now
		} else {
			next.CreatedAt, next.Born, next.UpdatedAt = old.CreatedAt, old.Born, old.UpdatedAt
			if homeMetaDiffers(old, next) {
				metaChanged = true
				next.UpdatedAt = now
			}
		}
		if !metaChanged && len(gone) == 0 {
			return errHubUnchanged
		}
		if x.Widgets == nil {
			x.Widgets = map[string]map[string]*homeMeta{}
		}
		if x.Widgets[actor] == nil {
			x.Widgets[actor] = map[string]*homeMeta{}
		}
		x.Widgets[actor][in.Slug] = next
		return nil
	})
	if err != nil {
		if refusal != nil && err == refusal {
			out := map[string]any{"ok": false, "error": refusal.code, "detail": refusal.detail}
			if refusal.code == "home_full" {
				out["slugs"] = p.botHomeSlugs(in.UserID, actor)
				out["limits"] = map[string]int{"per_bot": homeMaxPerBot, "per_person": homeMaxPerPerson}
			}
			if refusal.code == "removed_by_person" {
				if x, _, _ := p.readHome(in.UserID); x != nil {
					out["removed_until"] = x.Removed[actor+"/"+in.Slug]
				}
			}
			writeJSON(w, refusal.status, out)
			return
		}
		writeAppError(w, err)
		return
	}
	p.homeExpired(in.UserID, gone)
	bodyChanged := false
	body, err := p.updateHomeBody(in.UserID, actor, in.Slug, func(b *homeBody) error {
		bodyChanged = false
		if created || b.Born != next.Born {
			// A new card (or a body left by one removed meanwhile): it starts over.
			*b = homeBody{}
		}
		// A replace of a list keeps the person's row marks (row_state) unless the bot names row_state itself.
		fields = keepRowState(next.Template, in.Fields, b.Fields, given)
		if b.DataRev == 0 || !jsonEqual(b.Fields, fields) {
			n := born
			if !created || b.DataRev != 0 {
				var err error
				if n, err = p.nextHomeSeq(in.UserID); err != nil {
					return err
				}
			}
			b.Fields, b.DataRev, b.DataAt = fields, n, now
			b.CheckedAt = 0 // the bot's value, not a device's check
			bodyChanged = true
		}
		if b.Live != next.Live.key() {
			b.Live, b.CheckedAt = next.Live.key(), 0
			bodyChanged = true
		}
		if !bodyChanged && !metaChanged {
			return errHubUnchanged
		}
		b.Born = next.Born
		b.UpdatedAt = now
		return nil
	})
	if err != nil && err != errHubUnchanged {
		if created {
			_, _ = p.updateHome(in.UserID, func(x *homeIndex) error { x.remove(actor, in.Slug); return nil })
		}
		writeAppError(w, err)
		return
	}
	view := homeView(next, body, nil)
	out := map[string]any{"ok": true, "widget": view, "created": created}
	if !metaChanged && !bodyChanged {
		out["not_modified"] = true
	} else {
		rev := p.bumpHomeRev(in.UserID)
		event := map[string]any{"bot": actor, "slug": in.Slug, "id": next.ID, "kind": "post", "rev": rev,
			"data_rev": body.DataRev, "created": created, "fields": decodedJSON(body.Fields), "widget": plainView(view)}
		p.homeChanged(in.UserID, event)
		out["rev"] = rev
		// The message with the «На экран «Домой»» button goes with a new card, or one the person asked back; a replace
		// posts it again only when the bot says announce: true.
		if in.Announce == nil && (created || revived) || in.Announce != nil && *in.Announce {
			if id, err := p.homeAnnounce(actor, in.ChannelID, in.RootID, next, in.Lang); err != nil {
				out["announce_error"] = err.Error()
			} else {
				out["post_id"] = id
			}
		}
	}
	if warning != "" {
		out["warning"] = warning
	}
	writeJSON(w, http.StatusOK, out)
}

// PATCH /v1/home/widgets/{slug}: a bot changes one of its cards. Fields merge at the top level (a null drops a key),
// so a bot that changes the caption keeps the scores; a template change takes the fields given as they are.
func (p *Plugin) handleHomePatch(w http.ResponseWriter, r *http.Request, actor, slug string) {
	in, ok := decodeHomeInput(w, r)
	if !ok {
		return
	}
	if in.UserID == "" {
		in.UserID = r.URL.Query().Get("user_id")
	}
	if in.ChannelID == "" {
		in.ChannelID = r.URL.Query().Get("channel_id")
	}
	if !p.checkHubBot(w, actor, in.UserID, in.ChannelID) {
		return
	}
	bad := func(detail string) { fail(w, http.StatusBadRequest, "bad_widget", detail) }
	switch {
	case !widgetIDPattern.MatchString(slug):
		bad("slug is 1 to 30 lowercase letters, digits or '-'")
		return
	case present(in.HTML):
		bad("a Home Screen widget has no html: it is drawn natively from template and fields")
		return
	case string(in.Fields) == "null":
		bad("fields: null would empty the card: send the keys to change (a key with null drops it)")
		return
	}
	var patch json.RawMessage
	if present(in.Fields) {
		var problem string
		if patch, problem = compactJSON("fields", in.Fields, hubMaxBody, true); problem != "" {
			bad(problem)
			return
		}
	}
	x, _, err := p.readHome(in.UserID)
	if err != nil {
		writeAppError(w, err)
		return
	}
	now := p.clock().UnixMilli()
	current := x.get(actor, slug)
	if current == nil || current.expired(now) {
		if until, removed := x.Removed[actor+"/"+slug]; removed && until > now {
			writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "removed_by_person", "removed_until": until,
				"detail": "the person removed this Home Screen widget; do not bring it back unless they ask (then relay_home_widget_post with after_removal: true)"})
			return
		}
		fail(w, http.StatusNotFound, "home_widget_not_found", "you have no Home Screen widget "+slug+" for this person (post it first)")
		return
	}
	next := *current
	if problem := p.homeMetaChange(in, &next); problem != "" {
		bad(problem)
		return
	}
	templateChanged := next.Template != current.Template
	if templateChanged && patch == nil {
		bad("changing the template needs its fields")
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
	newSource := next.Live.key() != current.Live.key()
	metaChanged := homeMetaDiffers(current, &next)
	if !metaChanged && patch == nil {
		bad("nothing to change: give fields, or a meta field (title, template, link, visual, live, stale_after, expires_in)")
		return
	}
	var refusal map[string]any
	refusalStatus := 0
	changedData := false
	body, err := p.updateHomeBody(in.UserID, actor, slug, func(b *homeBody) error {
		refusal, refusalStatus, changedData = nil, 0, false
		switch {
		case b.DataRev == 0:
			return errHomeGone // never write an orphan body
		case b.Born != current.Born:
			return errHomeReplaced
		case in.IfDataRev != nil && *in.IfDataRev != b.DataRev:
			refusal, refusalStatus = map[string]any{"ok": false, "error": "stale", "data_rev": b.DataRev,
				"detail": "the card's fields changed since the data_rev you read"}, http.StatusConflict
			return errHubUnchanged
		}
		if patch != nil {
			merged, problem := json.RawMessage(nil), ""
			if templateChanged {
				merged = dropNulls(patch)
			} else {
				merged, problem = mergeHomeFields(b.Fields, patch)
			}
			if problem == "" {
				merged, problem = homeFields(next.Template, merged)
			}
			if problem != "" {
				refusal, refusalStatus = map[string]any{"ok": false, "error": "bad_widget", "detail": problem}, http.StatusBadRequest
				return errHubUnchanged
			}
			if !jsonEqual(merged, b.Fields) {
				if wait := b.DataAt + hubDataEvery.Milliseconds() - now; wait > 0 {
					refusal, refusalStatus = homeRateLimited(wait), http.StatusTooManyRequests
					return errHubUnchanged
				}
				n, err := p.nextHomeSeq(in.UserID)
				if err != nil {
					return err
				}
				b.Fields, b.DataRev, b.DataAt = merged, n, now
				changedData = true
			}
		}
		if newSource {
			b.Live, b.CheckedAt = next.Live.key(), 0
		}
		if !changedData && !metaChanged {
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
	if metaChanged {
		// Computed again from the stored meta inside the compare-and-set (as the Hub's PATCH).
		hubHook("home_patch_meta")
		var gone, replaced bool
		var problem string
		_, err := p.updateHome(in.UserID, func(y *homeIndex) error {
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
			if problem = p.homeMetaChange(in, &n); problem != "" {
				return errHubUnchanged
			}
			if !homeMetaDiffers(old, &n) {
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
			p.deleteHomeBody(in.UserID, actor, slug)
			fail(w, http.StatusNotFound, "home_widget_not_found", "the card was removed meanwhile")
			return
		case replaced:
			writeAppError(w, errHomeReplaced)
			return
		case problem != "":
			bad(problem)
			return
		}
	}
	view := homeView(&next, body, nil)
	out := map[string]any{"ok": true, "widget": view}
	if !changedData && !metaChanged {
		out["not_modified"] = true
	} else {
		rev := p.bumpHomeRev(in.UserID)
		event := map[string]any{"bot": actor, "slug": slug, "id": next.ID, "kind": "update", "rev": rev,
			"data_rev": body.DataRev, "widget": plainView(view)}
		if changedData {
			event["fields"] = decodedJSON(body.Fields)
		}
		if metaChanged {
			event["meta"] = true
		}
		p.homeChanged(in.UserID, event)
		out["rev"] = rev
	}
	if warning != "" {
		out["warning"] = warning
	}
	writeJSON(w, http.StatusOK, out)
}

// DELETE /v1/home/widgets/{slug}?user_id=&channel_id=: the bot removes its card (no tombstone).
func (p *Plugin) handleHomeBotDelete(w http.ResponseWriter, r *http.Request, actor, slug string) {
	q := r.URL.Query()
	user, channel := q.Get("user_id"), q.Get("channel_id")
	if !p.checkHubBot(w, actor, user, channel) {
		return
	}
	if !widgetIDPattern.MatchString(slug) {
		fail(w, http.StatusBadRequest, "bad_widget", "slug is 1 to 30 lowercase letters, digits or '-'")
		return
	}
	removed := false
	if _, err := p.updateHome(user, func(x *homeIndex) error {
		if removed = x.get(actor, slug) != nil; !removed {
			return errHubUnchanged
		}
		x.remove(actor, slug)
		return nil
	}); err != nil {
		writeAppError(w, err)
		return
	}
	out := map[string]any{"ok": true, "removed": removed}
	if removed {
		p.deleteHomeBody(user, actor, slug)
		rev := p.bumpHomeRev(user)
		p.homeChanged(user, map[string]any{"bot": actor, "slug": slug, "id": hubWidgetID(actor, slug), "kind": "remove",
			"rev": rev, "by": "bot"})
		out["rev"] = rev
	}
	writeJSON(w, http.StatusOK, out)
}

// DELETE /v1/home/widgets/{bot}/{slug}: the person removes a card everywhere; the bot may not post it again for 7 days
// unless it says the person asked (after_removal).
func (p *Plugin) handleHomePersonRemove(w http.ResponseWriter, actor, bot, slug string) {
	if !model.IsValidId(bot) || !widgetIDPattern.MatchString(slug) {
		fail(w, http.StatusNotFound, "home_widget_not_found", "no such Home Screen widget")
		return
	}
	until := p.clock().Add(hubTombstone).UnixMilli()
	found := false
	if _, err := p.updateHome(actor, func(x *homeIndex) error {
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
		fail(w, http.StatusNotFound, "home_widget_not_found", "no such Home Screen widget")
		return
	}
	p.deleteHomeBody(actor, bot, slug)
	rev := p.bumpHomeRev(actor)
	p.homeChanged(actor, map[string]any{"bot": bot, "slug": slug, "id": hubWidgetID(bot, slug), "kind": "remove", "rev": rev,
		"by": "person"})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "removed_until": until, "rev": rev})
}

// MARK: person writes

// homeCardAfterWrite: whether the card a person's write read is still the same one; the error answer otherwise (the
// body the write changed is deleted when the card is gone).
func (p *Plugin) homeCardAfterWrite(w http.ResponseWriter, user, bot, slug string, m *homeMeta) (*homeIndex, bool) {
	y, _, err := p.readHome(user)
	if err != nil {
		writeAppError(w, err)
		return nil, false
	}
	switch after := y.get(bot, slug); {
	case after == nil:
		p.deleteHomeBody(user, bot, slug)
		fail(w, http.StatusNotFound, "home_widget_not_found", "the card was removed meanwhile")
		return nil, false
	case after.Born != m.Born || after.CreatedAt != m.CreatedAt:
		writeAppError(w, errHomeReplaced)
		return nil, false
	}
	return y, true
}

// PUT /v1/home/widgets/{bot}/{slug}/live {fields, age_ms}: a device ran a live card's source (the Hub's semantics,
// handleHubLiveWrite: the server stamps checked_at = now − age_ms; a stamp not newer than the stored one changes
// nothing; one write per 20 s per card). Unlike the Hub's, the person's rev moves: the widget extension polls by it.
func (p *Plugin) handleHomeLiveWrite(w http.ResponseWriter, r *http.Request, actor, bot, slug string) {
	notFound := func() { fail(w, http.StatusNotFound, "home_widget_not_found", "no such Home Screen widget") }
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
		Fields   json.RawMessage `json:"fields"`
		AgeMS    *float64        `json:"age_ms"`
		DeviceID string          `json:"device_id"`
	}
	if json.Unmarshal(raw, &in) != nil {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON object {fields: {…the card's template fields}, age_ms: how old the value is}")
		return
	}
	x, _, err := p.readHome(actor)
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
	if m.Live == nil {
		fail(w, http.StatusConflict, "not_live", "the card has no live source (the bot did not bind one, or unbound it)")
		return
	}
	badFields := func(detail string) { fail(w, http.StatusBadRequest, "bad_fields", detail) }
	if !present(in.Fields) || string(in.Fields) == "null" {
		badFields("fields is required: the card's " + m.Template + " template fields")
		return
	}
	fields, problem := homeFields(m.Template, in.Fields)
	if problem != "" {
		badFields(problem)
		return
	}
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
	var prior homeBody
	hubHook("home_live_body")
	body, err := p.updateHomeBody(actor, bot, slug, func(b *homeBody) error {
		refusal, refusalStatus, stale, changed = nil, 0, false, false
		storedChecked, storedRev = b.CheckedAt, b.DataRev
		switch {
		case b.DataRev == 0:
			return errHomeGone
		case b.Born != m.Born:
			return errHomeReplaced
		case b.Live != m.Live.key():
			refusal, refusalStatus = map[string]any{"ok": false, "error": "not_live",
				"detail": "the card's source changed meanwhile: read the cards again"}, http.StatusConflict
			return errHubUnchanged
		case stamp <= b.CheckedAt:
			stale = true
			return errHubUnchanged
		}
		if wait := b.DeviceAt + hubLiveWriteEvery.Milliseconds() - now; b.DeviceAt > 0 && wait > 0 {
			refusal, refusalStatus = map[string]any{"ok": false, "error": "rate_limited", "retry_after": float64(wait) / 1000,
				"retry_after_ms": wait, "detail": "at most one device write per 20 s per card"}, http.StatusTooManyRequests
			return errHubUnchanged
		}
		prior = *b
		next := hubKeepTitle(fields, b.Fields)
		if len(next) > homeMaxFields {
			refusal, refusalStatus = map[string]any{"ok": false, "error": "bad_fields", "detail": fmt.Sprintf(
				"fields is %d bytes as JSON with the card's title; at most %d", len(next), homeMaxFields)}, http.StatusBadRequest
			return errHubUnchanged
		}
		if !jsonEqual(next, b.Fields) {
			n, err := p.nextHomeSeq(actor)
			if err != nil {
				return err
			}
			b.Fields, b.DataRev = next, n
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
	hubHook("home_live_written")
	y, ok := p.homeCardAfterWrite(w, actor, bot, slug, m)
	if !ok {
		return
	}
	if after := y.get(bot, slug); after.Template != m.Template || after.Live.key() != m.Live.key() {
		_, _ = p.updateHomeBody(actor, bot, slug, func(b *homeBody) error {
			if b.DataRev != body.DataRev || b.CheckedAt != body.CheckedAt || b.DeviceAt != body.DeviceAt || string(b.Fields) != string(body.Fields) {
				return errHubUnchanged
			}
			*b = prior
			return nil
		})
		fail(w, http.StatusConflict, "not_live", "the card's template or source changed meanwhile: read the cards again")
		return
	}
	rev := p.bumpHomeRev(actor)
	event := map[string]any{"bot": bot, "slug": slug, "id": m.ID, "kind": "update", "rev": rev, "data_rev": body.DataRev,
		"checked_at": body.CheckedAt, "by": "device", "widget": plainView(homeView(y.get(bot, slug), body, nil))}
	if changed {
		event["fields"] = decodedJSON(body.Fields)
	}
	if validID(in.DeviceID) {
		event["device_id"] = in.DeviceID // the device that wrote it gets no widget push
	}
	p.homeChanged(actor, event)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "checked_at": body.CheckedAt, "data_rev": body.DataRev,
		"changed": changed, "rev": rev})
}

// homeOp: one scoreboard op of the person.
type homeOp struct {
	OpID  string   `json:"op_id"`
	Side  *float64 `json:"side,omitempty"`
	Delta *float64 `json:"delta,omitempty"`
	// A list row's action (home_rows.go): row_state[row][key] = set, or += add for a counter.
	Row *string  `json:"row,omitempty"`
	Key *string  `json:"key,omitempty"`
	Set any      `json:"set,omitempty"`
	Add *float64 `json:"add,omitempty"`
}

// POST /v1/home/widgets/{bot}/{slug}/action {ops: [{op_id, side, delta}]}: the person's ± taps on a scoreboard
// (decision 2). Commutative and idempotent: an op whose op_id the card has seen (the last 64) is a duplicate; each new
// one moves its side's score by delta, clamped to 0…9999. No base_rev; at most 50 ops per 10 s per card.
func (p *Plugin) handleHomeAction(w http.ResponseWriter, r *http.Request, actor, bot, slug string) {
	if !model.IsValidId(bot) || !widgetIDPattern.MatchString(slug) || bot == actor {
		fail(w, http.StatusNotFound, "home_widget_not_found", "no such Home Screen widget")
		return
	}
	var in struct {
		Ops      []homeOp `json:"ops"`
		DeviceID string   `json:"device_id"`
	}
	const shape = "a JSON object {ops: [{op_id: <uuid>, side: 0|1, delta: whole number}]} (a scoreboard) or {ops: [{op_id, row, key, set: bool|whole number} | {op_id, row, key, add: whole number}]} (a list's row action) with 1 to 50 ops"
	raw, err := io.ReadAll(io.LimitReader(r.Body, 16<<10+1))
	if err != nil || len(raw) > 16<<10 {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", "the request is at most 16 KB")
		return
	}
	if json.Unmarshal(raw, &in) != nil || len(in.Ops) == 0 || len(in.Ops) > homeMaxOpsPerCall {
		fail(w, http.StatusBadRequest, "bad_request", shape)
		return
	}
	rowOps := 0
	for _, op := range in.Ops {
		if !op.validOp() {
			fail(w, http.StatusBadRequest, "bad_request", shape+" (op_id: 1 to 64 of A-Z, a-z, 0-9, - and _; |delta| ≤ 9999; row: a row id; key: the action's key)")
			return
		}
		if op.rowOp() {
			rowOps++
		}
	}
	x, _, err := p.readHome(actor)
	if err != nil {
		writeAppError(w, err)
		return
	}
	now := p.clock().UnixMilli()
	m := x.get(bot, slug)
	if m == nil || m.expired(now) {
		fail(w, http.StatusNotFound, "home_widget_not_found", "no such Home Screen widget")
		return
	}
	var action *homeRowAction
	if rowOps > 0 {
		var problem string
		if action, problem = p.homeRowActionOf(actor, bot, slug, m); problem != "" {
			fail(w, http.StatusConflict, "wrong_template", problem)
			return
		}
		if rowOps != len(in.Ops) {
			fail(w, http.StatusBadRequest, "bad_request", "one request holds one kind of op")
			return
		}
		for _, op := range in.Ops {
			if problem := action.checkOp(op); problem != "" {
				fail(w, http.StatusBadRequest, "bad_request", problem)
				return
			}
		}
	} else if m.Template != "scoreboard" {
		fail(w, http.StatusConflict, "not_scoreboard", "only a scoreboard card takes score actions")
		return
	}
	var applied, duplicate []string
	var refusal map[string]any
	refusalStatus := 0
	rowsUnchanged := false
	body, err := p.updateHomeBody(actor, bot, slug, func(b *homeBody) error {
		applied, duplicate, refusal, refusalStatus, rowsUnchanged = []string{}, []string{}, nil, 0, false
		switch {
		case b.DataRev == 0:
			return errHomeGone
		case b.Born != m.Born:
			return errHomeReplaced
		}
		seen := map[string]bool{}
		for _, id := range b.Ops {
			seen[id] = true
		}
		var fresh []homeOp
		for _, op := range in.Ops {
			if seen[op.OpID] {
				duplicate = append(duplicate, op.OpID)
				continue
			}
			seen[op.OpID] = true
			fresh = append(fresh, op)
		}
		window := []int64{}
		for _, at := range b.OpAt {
			if at > now-homeOpsWindow.Milliseconds() {
				window = append(window, at)
			}
		}
		if len(fresh) == 0 {
			return errHubUnchanged
		}
		if over := len(window) + len(fresh) - homeOpsPerWindow; over > 0 {
			wait := window[over-1] + homeOpsWindow.Milliseconds() - now
			refusal, refusalStatus = map[string]any{"ok": false, "error": "rate_limited", "retry_after": float64(wait) / 1000,
				"retry_after_ms": wait, "detail": fmt.Sprintf("at most %d score ops per 10 s per card", homeOpsPerWindow)}, http.StatusTooManyRequests
			applied, duplicate = nil, nil
			return errHubUnchanged
		}
		if action != nil {
			next, changed, problem := applyRowOps(b.Fields, *action, fresh)
			if problem != "" {
				refusal, refusalStatus = map[string]any{"ok": false, "error": "wrong_template", "detail": problem}, http.StatusConflict
				applied, duplicate = nil, nil
				return errHubUnchanged
			}
			for _, op := range fresh {
				applied = append(applied, op.OpID)
			}
			rowsUnchanged = !changed
			if changed {
				n, err := p.nextHomeSeq(actor)
				if err != nil {
					return err
				}
				b.Fields, b.DataRev, b.UpdatedAt = next, n, now
			}
			// Unchanged: the ops are still kept (a retry stays a duplicate) but the card's data and rev stay.
			b.Ops = append(b.Ops, applied...)
			if len(b.Ops) > homeOpsKept {
				b.Ops = append([]string(nil), b.Ops[len(b.Ops)-homeOpsKept:]...)
			}
			for range applied {
				window = append(window, now)
			}
			b.OpAt = window
			return nil
		}
		var f map[string]json.RawMessage
		var sides []map[string]json.RawMessage
		if json.Unmarshal(b.Fields, &f) != nil || json.Unmarshal(f["sides"], &sides) != nil || len(sides) != 2 {
			refusal, refusalStatus = map[string]any{"ok": false, "error": "not_scoreboard", "detail": "the card's fields have no two sides"}, http.StatusConflict
			return errHubUnchanged
		}
		scores := [2]int{}
		for i, s := range sides {
			var n float64
			_ = json.Unmarshal(s["score"], &n)
			scores[i] = int(n)
		}
		for _, op := range fresh {
			i := int(*op.Side)
			scores[i] = max(0, min(homeMaxScore, scores[i]+int(*op.Delta)))
			applied = append(applied, op.OpID)
		}
		for i := range sides {
			sides[i]["score"] = json.RawMessage(strconv.Itoa(scores[i]))
		}
		f["sides"] = marshalPlain(sides)
		next := json.RawMessage(marshalPlain(f))
		if len(next) > homeMaxFields {
			refusal, refusalStatus = map[string]any{"ok": false, "error": "too_large", "detail": fmt.Sprintf(
				"the scores would make the fields %d bytes; at most %d", len(next), homeMaxFields)}, http.StatusConflict
			applied, duplicate = nil, nil
			return errHubUnchanged
		}
		n, err := p.nextHomeSeq(actor)
		if err != nil {
			return err
		}
		b.Fields, b.DataRev, b.UpdatedAt = next, n, now
		b.Ops = append(b.Ops, applied...)
		if len(b.Ops) > homeOpsKept {
			b.Ops = append([]string(nil), b.Ops[len(b.Ops)-homeOpsKept:]...)
		}
		for range applied {
			window = append(window, now)
		}
		b.OpAt = window
		return nil
	})
	switch {
	case refusal != nil:
		writeJSON(w, refusalStatus, refusal)
		return
	case err != nil && err != errHubUnchanged:
		writeAppError(w, err)
		return
	}
	out := map[string]any{"ok": true, "fields": body.Fields, "data_rev": body.DataRev, "updated_at": max(body.UpdatedAt, m.UpdatedAt),
		"applied": applied, "duplicate": duplicate}
	if len(applied) == 0 || rowsUnchanged {
		writeJSON(w, http.StatusOK, out)
		return
	}
	y, ok := p.homeCardAfterWrite(w, actor, bot, slug, m)
	if !ok {
		return
	}
	rev := p.bumpHomeRev(actor)
	event := map[string]any{"bot": bot, "slug": slug, "id": m.ID, "kind": "update", "rev": rev,
		"data_rev": body.DataRev, "fields": decodedJSON(body.Fields), "by": "person",
		"widget": plainView(homeView(y.get(bot, slug), body, nil))}
	if validID(in.DeviceID) {
		event["device_id"] = in.DeviceID // the device that scored gets no widget push
	}
	p.homeChanged(actor, event)
	out["rev"] = rev
	writeJSON(w, http.StatusOK, out)
}
