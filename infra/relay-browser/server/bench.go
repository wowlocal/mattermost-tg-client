package main

// The Apps tab's scroll benchmark (docs/relay-agent-browser.md, "Widgets"): a DEBUG build of Relay runs it on the
// person's phone (touch and hold the Apps tab's title) and posts the numbers here, so they reach the agent without
// Xcode or a cable. Kept per person (the last 20 reports, 30 days).
//
//	client POST /v2/debug/bench {…the report…}            → 201 {ok, id, at}
//	client GET  /v2/debug/bench[?last=N]                   → {reports: [{id, at, report}, …]} newest first
//	bot    GET  /v2/debug/bench?user_id=<person>[&last=N]  the same, for a person who shares a channel with the bot

import (
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	benchKept     = 20
	maxBenchBody  = 512 << 10
	benchTTL      = 30 * 24 * time.Hour
	benchKeyStart = "bench:"
)

type benchEntry struct {
	ID     string          `json:"id"`
	At     int64           `json:"at"`
	Report json.RawMessage `json:"report"`
}

func (p *Plugin) serveBench(w http.ResponseWriter, r *http.Request, actor string) {
	switch r.Method {
	case http.MethodPost:
		p.handlePostBench(w, r, actor)
	case http.MethodGet:
		p.handleGetBench(w, r, actor)
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

func (p *Plugin) handlePostBench(w http.ResponseWriter, r *http.Request, actor string) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBenchBody))
	if err != nil {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", "a benchmark report is at most 512 KB")
		return
	}
	var probe map[string]any
	if json.Unmarshal(body, &probe) != nil {
		fail(w, http.StatusBadRequest, "bad_request", "the report must be a JSON object")
		return
	}
	entry := benchEntry{ID: shortID(), At: p.clock().UnixMilli(), Report: body}
	key := benchKeyStart + actor
	for attempt := 0; attempt < 8; attempt++ {
		old, err := p.kvGet(key)
		if err != nil {
			fail(w, http.StatusInternalServerError, "kv", err.Error())
			return
		}
		var list []benchEntry
		if old != nil {
			_ = json.Unmarshal(old, &list)
		}
		list = append([]benchEntry{entry}, list...)
		if len(list) > benchKept {
			list = list[:benchKept]
		}
		next, _ := json.Marshal(list)
		ok, err := p.kvSet(key, old, next, benchTTL)
		if err != nil {
			fail(w, http.StatusInternalServerError, "kv", err.Error())
			return
		}
		if ok {
			writeJSON(w, http.StatusCreated, map[string]any{"ok": true, "id": entry.ID, "at": entry.At})
			return
		}
	}
	fail(w, http.StatusConflict, "contention", errContention.Error())
}

func (p *Plugin) handleGetBench(w http.ResponseWriter, r *http.Request, actor string) {
	user := actor
	if q := r.URL.Query().Get("user_id"); q != "" && q != actor {
		if !model.IsValidId(q) {
			fail(w, http.StatusBadRequest, "bad_request", "invalid user_id")
			return
		}
		// Another person's reports: only a bot that shares a channel with them (their bot, which asks for them).
		caller, appErr := p.API.GetUser(actor)
		if appErr != nil || caller == nil || (!caller.IsBot && !p.config().AllowHumanCallers) {
			fail(w, http.StatusForbidden, "forbidden", "only a bot reads another person's benchmark reports")
			return
		}
		if !p.sharesChannel(actor, q) {
			fail(w, http.StatusNotFound, "not_found", "no reports")
			return
		}
		user = q
	}
	last := benchKept
	if n, err := strconv.Atoi(r.URL.Query().Get("last")); err == nil && n > 0 && n < last {
		last = n
	}
	raw, err := p.kvGet(benchKeyStart + user)
	if err != nil {
		fail(w, http.StatusInternalServerError, "kv", err.Error())
		return
	}
	list := []benchEntry{}
	if raw != nil {
		_ = json.Unmarshal(raw, &list)
	}
	if len(list) > last {
		list = list[:last]
	}
	writeJSON(w, http.StatusOK, map[string]any{"user_id": user, "reports": list})
}

// sharesChannel: a direct message or any channel both are members of. A DM between the two is enough (the common
// case); otherwise their teams' channels are not searched (the plugin API has no cheap intersection), so the bot
// must have a DM with the person.
func (p *Plugin) sharesChannel(a, b string) bool {
	channel, appErr := p.API.GetDirectChannel(a, b)
	if appErr != nil || channel == nil {
		return false
	}
	_, appErr = p.API.GetChannelMember(channel.Id, b)
	return appErr == nil
}
