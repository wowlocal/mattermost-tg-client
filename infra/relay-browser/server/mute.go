package main

// Timed mutes that end (plugin 0.19.0, docs/relay-agent-control.md, decision 10).
//
// Mattermost has no timed channel mute: Relay mutes a chat for an hour by setting the member's mark_unread to
// "mention", and nothing set it back, so «mute for an hour» muted the chat on the server for good. A Relay device that
// mutes for a time also says until when (PUT /v2/mute-until); the plugin unmutes the member at that time, from any of
// its nodes (the record is deleted by compare-and-set before the unmute, so only one node acts), unless the member was
// unmuted or muted again meanwhile (the device then cleared or replaced the record).
//
//	PUT /v2/mute-until {channel_id, until}   until: Unix ms; 0 clears. The caller is the member (the person's token).

import (
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	unmuteIndexKey = "unmutes"
	// muteSweepEvery: how often the plugin looks for mutes that ended.
	muteSweepEvery = 30 * time.Second
	// maxMuteAhead: a timed mute longer than this is not timed (the device sends 0 for "forever").
	maxMuteAhead = 400 * 24 * time.Hour
)

func unmuteKey(user, channel string) string { return "unmute:" + user + ":" + channel }

func (p *Plugin) serveMuteUntil(w http.ResponseWriter, r *http.Request, actor string) {
	if r.Method != http.MethodPut {
		fail(w, http.StatusMethodNotAllowed, "method_not_allowed", "PUT only")
		return
	}
	var in struct {
		ChannelID string `json:"channel_id"`
		Until     int64  `json:"until"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !model.IsValidId(in.ChannelID) {
		fail(w, http.StatusBadRequest, "bad_request", "channel_id and until are required")
		return
	}
	if m, err := p.API.GetChannelMember(in.ChannelID, actor); err != nil || m == nil {
		fail(w, http.StatusForbidden, "forbidden", "not a member of channel_id")
		return
	}
	now := p.clock()
	key := unmuteKey(actor, in.ChannelID)
	entry := actor + ":" + in.ChannelID
	if in.Until <= now.UnixMilli() || in.Until > now.Add(maxMuteAhead).UnixMilli() {
		_ = p.API.KVDelete(key)
		_ = p.updateIDList(unmuteIndexKey, 0, func(ids []string) []string { return removeString(ids, entry) })
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "cleared": true})
		return
	}
	if _, appErr := p.API.KVSetWithOptions(key, []byte(strconv.FormatInt(in.Until, 10)), model.PluginKVSetOptions{}); appErr != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the mute's end could not be stored")
		return
	}
	_ = p.updateIDList(unmuteIndexKey, 0, func(ids []string) []string {
		return append(removeString(ids, entry), entry)
	})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "until": in.Until})
}

// sweepMutes unmutes every member whose timed mute ended. Returns how many it unmuted.
func (p *Plugin) sweepMutes() int {
	now := p.clock().UnixMilli()
	done := 0
	for _, entry := range p.readIDList(unmuteIndexKey) {
		user, channel, ok := strings.Cut(entry, ":")
		if !ok {
			continue
		}
		key := unmuteKey(user, channel)
		raw, err := p.kvGet(key)
		if err != nil {
			continue
		}
		until, _ := strconv.ParseInt(string(raw), 10, 64)
		if raw != nil && until > now {
			continue
		}
		if raw != nil {
			// Claim it: only the node whose delete wins unmutes.
			if won, err := p.kvSet(key, raw, nil, 0); err != nil || !won {
				continue
			}
			m, memberErr := p.API.GetChannelMember(channel, user)
			if memberErr != nil && memberErr.StatusCode != http.StatusNotFound {
				// Could not read the member (not "left the channel"): put the record back for the next sweep.
				_, _ = p.API.KVSetWithOptions(key, raw, model.PluginKVSetOptions{})
				continue
			}
			if memberErr == nil && m != nil && m.NotifyProps[model.MarkUnreadNotifyProp] == model.ChannelMarkUnreadMention {
				if _, appErr := p.API.UpdateChannelMemberNotifications(channel, user,
					map[string]string{model.MarkUnreadNotifyProp: model.ChannelMarkUnreadAll}); appErr == nil {
					done++
				} else {
					// Put the record back: the next sweep tries again (a failed unmute must not leave a mute for good).
					p.API.LogWarn("relay-browser: unmute failed, retrying", "channel", channel, "user", user, "err", appErr.Error())
					_, _ = p.API.KVSetWithOptions(key, raw, model.PluginKVSetOptions{})
					continue
				}
			}
		}
		_ = p.updateIDList(unmuteIndexKey, 0, func(ids []string) []string { return removeString(ids, entry) })
	}
	return done
}

func (p *Plugin) startMuteSweep() {
	if p.muteStop != nil {
		return
	}
	stop := make(chan struct{})
	p.muteStop = stop
	every := muteSweepEvery
	if p.muteEvery > 0 {
		every = p.muteEvery
	}
	go func() {
		tick := time.NewTicker(every)
		defer tick.Stop()
		for {
			select {
			case <-stop:
				return
			case <-tick.C:
				p.sweepMutes()
			}
		}
	}()
}

func (p *Plugin) stopMuteSweep() {
	if p.muteStop != nil {
		close(p.muteStop)
		p.muteStop = nil
	}
}

func removeString(list []string, s string) []string {
	out := list[:0]
	for _, v := range list {
		if v != s {
			out = append(out, v)
		}
	}
	return out
}
