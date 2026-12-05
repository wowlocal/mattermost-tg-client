package main

// Topic titles (docs/relay-bot-topics.md, "Titles"): Relay shows a bot's DM as Telegram's bot forum, one topic per
// Mattermost thread. Mattermost threads have no title, so the plugin keeps one per thread root, settable by any member
// of the root's channel (the bot that answers there, or the person renaming it in Relay).
//
//	member PUT /v2/topics/{root_id} {title}        "" removes the title
//	         200 {root_id, channel_id, title} · 400 bad_title | not_root · 403 not_member · 404 no_post
//	member GET /v2/topics?channel_id=…
//	         200 {channel_id, titles: {root_id: title}} · 403 not_member
//
// A change is broadcast to the channel as the WebSocket event custom_org.relaychat.browser_topic_title
// {channel_id, root_id, title}. All titles of a channel are one KV value (topics:<channel_id>), so a device reads them
// with one request after every (re)connect.

import (
	"encoding/json"
	"net/http"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	maxTopicTitle = 64
	// maxTopicsPerChannel: the oldest titles are dropped beyond this (a KV value stays well under a megabyte).
	maxTopicsPerChannel = 2000
	topicEvent          = "topic_title"
)

type topicTitle struct {
	Title string `json:"title"`
	By    string `json:"by"`
	At    int64  `json:"at"`
}

func topicsKey(channel string) string { return "topics:" + channel }

func (p *Plugin) serveTopics(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v2/topics" && r.Method == http.MethodGet:
		p.handleGetTopics(w, r, actor)
	case strings.HasPrefix(path, "/v2/topics/") && r.Method == http.MethodPut:
		p.handlePutTopic(w, r, actor, strings.TrimPrefix(path, "/v2/topics/"))
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

func (p *Plugin) isChannelMember(channel, user string) bool {
	m, err := p.API.GetChannelMember(channel, user)
	return err == nil && m != nil
}

func (p *Plugin) loadTopics(channel string) (map[string]topicTitle, []byte) {
	raw, _ := p.API.KVGet(topicsKey(channel))
	out := map[string]topicTitle{}
	if len(raw) > 0 {
		_ = json.Unmarshal(raw, &out)
	}
	return out, raw
}

func (p *Plugin) handleGetTopics(w http.ResponseWriter, r *http.Request, actor string) {
	channel := r.URL.Query().Get("channel_id")
	if !model.IsValidId(channel) {
		fail(w, http.StatusBadRequest, "bad_channel", "channel_id is required")
		return
	}
	if !p.isChannelMember(channel, actor) {
		fail(w, http.StatusForbidden, "not_member", "not a member of the channel")
		return
	}
	stored, _ := p.loadTopics(channel)
	titles := map[string]string{}
	for root, t := range stored {
		titles[root] = t.Title
	}
	writeJSON(w, http.StatusOK, map[string]any{"channel_id": channel, "titles": titles})
}

// cleanTopicTitle: the title on one line, trimmed, at most maxTopicTitle characters; "" and a problem when unusable.
func cleanTopicTitle(s string) (string, string) {
	if p := cleanText(s); p != "" {
		return "", "title " + p
	}
	s = strings.Join(strings.Fields(s), " ")
	if utf8.RuneCountInString(s) > maxTopicTitle {
		runes := []rune(s)
		s = strings.TrimSpace(string(runes[:maxTopicTitle]))
	}
	return s, ""
}

func (p *Plugin) handlePutTopic(w http.ResponseWriter, r *http.Request, actor, root string) {
	if !model.IsValidId(root) {
		fail(w, http.StatusBadRequest, "bad_root", "the path names a post id")
		return
	}
	var in struct {
		Title *string `json:"title"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || in.Title == nil {
		fail(w, http.StatusBadRequest, "bad_title", `body is {"title": "…"}`)
		return
	}
	title, problem := cleanTopicTitle(*in.Title)
	if problem != "" {
		fail(w, http.StatusBadRequest, "bad_title", problem)
		return
	}
	post, appErr := p.API.GetPost(root)
	if appErr != nil || post == nil || post.DeleteAt != 0 {
		fail(w, http.StatusNotFound, "no_post", "no such post")
		return
	}
	// Membership first: nothing about a post (not even that it is a reply) is told to someone outside its channel.
	channel := post.ChannelId
	if !p.isChannelMember(channel, actor) {
		fail(w, http.StatusForbidden, "not_member", "not a member of the post's channel")
		return
	}
	if post.RootId != "" {
		fail(w, http.StatusBadRequest, "not_root", "the post is a reply; name its thread's root post")
		return
	}
	// Read, change, compare-and-set: two writers of the same channel never lose each other's titles.
	for attempt := 0; ; attempt++ {
		stored, old := p.loadTopics(channel)
		if title == "" {
			delete(stored, root)
		} else {
			stored[root] = topicTitle{Title: title, By: actor, At: time.Now().UnixMilli()}
		}
		trimTopics(stored)
		value, _ := json.Marshal(stored)
		opts := model.PluginKVSetOptions{Atomic: true, OldValue: old}
		if len(old) == 0 {
			opts.OldValue = nil
		}
		ok, err := p.API.KVSetWithOptions(topicsKey(channel), value, opts)
		if err != nil {
			fail(w, http.StatusInternalServerError, "store_failed", err.Error())
			return
		}
		if ok {
			break
		}
		if attempt >= 5 {
			fail(w, http.StatusConflict, "busy", "the channel's titles changed meanwhile; try again")
			return
		}
	}
	p.API.PublishWebSocketEvent(topicEvent, map[string]any{"channel_id": channel, "root_id": root, "title": title},
		&model.WebsocketBroadcast{ChannelId: channel})
	writeJSON(w, http.StatusOK, map[string]any{"root_id": root, "channel_id": channel, "title": title})
}

// trimTopics drops the oldest titles beyond maxTopicsPerChannel.
func trimTopics(stored map[string]topicTitle) {
	if len(stored) <= maxTopicsPerChannel {
		return
	}
	type entry struct {
		root string
		at   int64
	}
	all := make([]entry, 0, len(stored))
	for root, t := range stored {
		all = append(all, entry{root, t.At})
	}
	sort.Slice(all, func(i, j int) bool { return all[i].at < all[j].at })
	for _, e := range all[:len(all)-maxTopicsPerChannel] {
		delete(stored, e.root)
	}
}
