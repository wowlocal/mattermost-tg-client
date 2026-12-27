package main

import (
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

// Timed mutes that end (mute.go): the device registers the end, the sweep unmutes the member once, and only while
// the member is still muted.

type muteAPI struct {
	*fakeAPI
	markUnread string
	updates    int
	fail       bool
}

func (a *muteAPI) GetChannelMember(channel, uid string) (*model.ChannelMember, *model.AppError) {
	m, err := a.fakeAPI.GetChannelMember(channel, uid)
	if m != nil {
		m.NotifyProps = model.StringMap{model.MarkUnreadNotifyProp: a.markUnread}
	}
	return m, err
}

func (a *muteAPI) UpdateChannelMemberNotifications(channel, user string, props map[string]string) (*model.ChannelMember, *model.AppError) {
	a.updates++
	if a.fail {
		return nil, model.NewAppError("x", "x", nil, "", 500)
	}
	a.markUnread = props[model.MarkUnreadNotifyProp]
	return &model.ChannelMember{ChannelId: channel, UserId: user}, nil
}

func newMutePlugin() (*Plugin, *muteAPI, *time.Time) {
	api := &muteAPI{fakeAPI: onlineAPI(), markUnread: model.ChannelMarkUnreadMention}
	p := newV2(api.fakeAPI)
	p.API = api
	now := time.Now()
	p.now = func() time.Time { return now }
	return p, api, &now
}

func putMute(p *Plugin, until int64) *responseView {
	return decode(do(p, personID, "PUT", "/v2/mute-until", `{"channel_id":"`+channelID+`","until":`+itoa(until)+`}`))
}

func itoa(v int64) string { return strconv.FormatInt(v, 10) }

func TestMuteEndsOnTheServer(t *testing.T) {
	p, api, now := newMutePlugin()
	if v := putMute(p, now.Add(time.Hour).UnixMilli()); v.code != 200 {
		t.Fatalf("put: %d %s", v.code, v.raw)
	}
	if n := p.sweepMutes(); n != 0 || api.updates != 0 {
		t.Fatalf("unmuted before the end: %d", n)
	}
	*now = now.Add(61 * time.Minute)
	if n := p.sweepMutes(); n != 1 || api.markUnread != model.ChannelMarkUnreadAll {
		t.Fatalf("not unmuted at the end: %d %q", n, api.markUnread)
	}
	if n := p.sweepMutes(); n != 0 || api.updates != 1 {
		t.Fatalf("unmuted twice: %d", api.updates)
	}
	if len(p.readIDList(unmuteIndexKey)) != 0 {
		t.Fatalf("index not cleaned: %v", p.readIDList(unmuteIndexKey))
	}
}

func TestMuteClearedOrAlreadyUnmuted(t *testing.T) {
	p, api, now := newMutePlugin()
	putMute(p, now.Add(time.Hour).UnixMilli())
	if v := putMute(p, 0); v.code != 200 || v.body["cleared"] != true {
		t.Fatalf("clear: %s", v.raw)
	}
	*now = now.Add(2 * time.Hour)
	if p.sweepMutes() != 0 || api.updates != 0 {
		t.Fatal("a cleared mute was undone")
	}
	// The person unmuted on another client meanwhile: the plugin leaves the member alone.
	putMute(p, now.Add(time.Minute).UnixMilli())
	api.markUnread = model.ChannelMarkUnreadAll
	*now = now.Add(2 * time.Minute)
	if p.sweepMutes() != 0 || api.updates != 0 {
		t.Fatal("touched a member that was no longer muted")
	}
}

func TestMuteNeedsMembership(t *testing.T) {
	p, _, now := newMutePlugin()
	v := decode(do(p, strings.Repeat("z", 26), "PUT", "/v2/mute-until", `{"channel_id":"`+channelID+`","until":`+itoa(now.Add(time.Hour).UnixMilli())+`}`))
	if v.code != 403 {
		t.Fatalf("non-member: %d %s", v.code, v.raw)
	}
}

func TestMuteRetriedWhenTheUnmuteFails(t *testing.T) {
	p, api, now := newMutePlugin()
	putMute(p, now.Add(time.Minute).UnixMilli())
	*now = now.Add(2 * time.Minute)
	api.fail = true
	if p.sweepMutes() != 0 || len(p.readIDList(unmuteIndexKey)) != 1 {
		t.Fatal("a failed unmute was dropped")
	}
	api.fail = false
	if p.sweepMutes() != 1 || api.markUnread != model.ChannelMarkUnreadAll {
		t.Fatal("not retried")
	}
}
