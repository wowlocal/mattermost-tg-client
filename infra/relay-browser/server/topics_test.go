package main

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/mattermost/mattermost/server/public/model"
)

func topicsAPI() (*fakeAPI, *Plugin, string, string) {
	api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, postByID: map[string]*model.Post{}}
	p := newPlugin(api)
	root := strings.Repeat("r", 26)
	reply := strings.Repeat("y", 26)
	api.postByID[root] = &model.Post{Id: root, ChannelId: channelID, UserId: personID, Message: "Plan a trip"}
	api.postByID[reply] = &model.Post{Id: reply, ChannelId: channelID, UserId: botID, RootId: root, Message: "ok"}
	return api, p, root, reply
}

func titlesOf(t *testing.T, p *Plugin, actor string) map[string]string {
	t.Helper()
	w := do(p, actor, "GET", "/v2/topics?channel_id="+channelID, "")
	if w.Code != 200 {
		t.Fatalf("get titles: %d %s", w.Code, w.Body)
	}
	var out struct {
		Titles map[string]string `json:"titles"`
	}
	_ = json.Unmarshal(w.Body.Bytes(), &out)
	return out.Titles
}

func TestTopicTitleSetReadAndBroadcast(t *testing.T) {
	api, p, root, _ := topicsAPI()
	if w := do(p, botID, "PUT", "/v2/topics/"+root, `{"title":"  Trip to\n Rome  "}`); w.Code != 200 || !strings.Contains(w.Body.String(), `"title":"Trip to Rome"`) {
		t.Fatalf("bot set: %d %s", w.Code, w.Body)
	}
	if got := titlesOf(t, p, personID)[root]; got != "Trip to Rome" {
		t.Fatalf("title %q", got)
	}
	api.mu.Lock()
	if len(api.payloads) != 1 || api.events[0] != topicEvent+">" || api.payloads[0]["root_id"] != root || api.payloads[0]["channel_id"] != channelID {
		t.Errorf("event %v %v", api.events, api.payloads)
	}
	api.mu.Unlock()
	// The person renames it; then clears it.
	if w := do(p, personID, "PUT", "/v2/topics/"+root, `{"title":"Rome, May"}`); w.Code != 200 {
		t.Fatalf("person set: %d", w.Code)
	}
	if got := titlesOf(t, p, botID)[root]; got != "Rome, May" {
		t.Fatalf("renamed %q", got)
	}
	if w := do(p, personID, "PUT", "/v2/topics/"+root, `{"title":""}`); w.Code != 200 {
		t.Fatalf("clear: %d", w.Code)
	}
	if _, ok := titlesOf(t, p, botID)[root]; ok {
		t.Fatalf("cleared title still there")
	}
}

func TestTopicTitleRefusals(t *testing.T) {
	_, p, root, reply := topicsAPI()
	cases := []struct {
		actor, path, body string
		code              int
		err               string
	}{
		{otherID, "/v2/topics/" + root, `{"title":"x"}`, 403, "not_member"},
		{otherID, "/v2/topics/" + reply, `{"title":"x"}`, 403, "not_member"}, // not told it is a reply
		{botID, "/v2/topics/" + reply, `{"title":"x"}`, 400, "not_root"},
		{botID, "/v2/topics/" + strings.Repeat("z", 26), `{"title":"x"}`, 404, "no_post"},
		{botID, "/v2/topics/" + root, `{}`, 400, "bad_title"},
		{botID, "/v2/topics/" + root, "{\"title\":\"a\\u0000b\"}", 400, "bad_title"},
		{botID, "/v2/topics/nope", `{"title":"x"}`, 400, "bad_root"},
	}
	for _, c := range cases {
		w := do(p, c.actor, "PUT", c.path, c.body)
		if w.Code != c.code || !strings.Contains(w.Body.String(), c.err) {
			t.Errorf("%s %s: %d %s", c.path, c.body, w.Code, w.Body)
		}
		if strings.Contains(w.Body.String(), root) && c.code != 200 {
			t.Errorf("an error names the root post id: %s", w.Body)
		}
	}
	if w := do(p, otherID, "GET", "/v2/topics?channel_id="+channelID, ""); w.Code != 403 {
		t.Errorf("non-member read: %d", w.Code)
	}
}

func TestTopicTitleLengthAndTrim(t *testing.T) {
	_, p, root, _ := topicsAPI()
	long := strings.Repeat("я", 100)
	if w := do(p, botID, "PUT", "/v2/topics/"+root, `{"title":"`+long+`"}`); w.Code != 200 {
		t.Fatalf("long: %d", w.Code)
	}
	if got := []rune(titlesOf(t, p, botID)[root]); len(got) != maxTopicTitle {
		t.Fatalf("not cut to %d: %d", maxTopicTitle, len(got))
	}
	stored := map[string]topicTitle{}
	for i := 0; i < maxTopicsPerChannel+3; i++ {
		stored[strings.Repeat("a", 20)+string(rune('A'+i%26))+strings.Repeat("0", 5-len(string(rune(i))))+string(rune(0x100+i))] = topicTitle{Title: "t", At: int64(i)}
	}
	trimTopics(stored)
	if len(stored) != maxTopicsPerChannel {
		t.Fatalf("trim kept %d", len(stored))
	}
	for _, v := range stored {
		if v.At < 3 {
			t.Fatalf("an oldest title survived: %d", v.At)
		}
	}
}
