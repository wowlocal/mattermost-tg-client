package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const feedbackURL = "/v2/dialog-feedback"

func feedbackSetup() (*Plugin, *fakeAPI) {
	a := onlineAPI()
	a.channelNames = map[string]string{channelID: botID + "__" + personID}
	a.postByID = map[string]*model.Post{otherID: {Id: otherID, ChannelId: channelID, UserId: personID, Message: "never copy the conversation"}}
	return newV2(a), a
}

func feedbackJSON(extra map[string]string) string {
	data := map[string]string{"kind": "problem", "id": "test-report-0001", "channel_id": channelID}
	for k, v := range extra {
		data[k] = v
	}
	b, _ := json.Marshal(data)
	return string(b)
}

func TestDialogFeedbackFlatAndTopic(t *testing.T) {
	p, a := feedbackSetup()
	v := do(p, personID, "POST", feedbackURL, feedbackJSON(map[string]string{"comment": "  \n "}))
	if v.Code != 201 || v.Header().Get("Cache-Control") != "no-store" {
		t.Fatal(v.Code)
	}
	a.channelNames[channelID] = personID + "__" + botID
	input := feedbackJSON(map[string]string{"kind": "positive", "id": "test-report-0002", "root_id": otherID, "comment": "  Оценка 7 🔎\nне сохранилась  "})
	r := do(p, personID, "POST", feedbackURL, input)
	if r.Code != 201 || strings.TrimSpace(r.Body.String()) != "{\"ok\":true}" {
		t.Fatal(r.Code)
	}
	if do(p, personID, "POST", feedbackURL, input).Code != 200 {
		t.Fatal("retry")
	}
	if do(p, personID, "POST", feedbackURL, strings.Replace(input, "Оценка", "Другое", 1)).Code != 409 {
		t.Fatal("collision")
	}
	for i := 1; i <= 2; i++ {
		raw, _ := a.KVGet(fmt.Sprintf("%s%s:test-report-%04d", dialogFeedbackPrefix, channelID, i))
		var obj map[string]any
		if json.Unmarshal(raw, &obj) != nil || obj["channel_id"] != channelID || obj["reported_at"] == nil {
			t.Fatalf("invalid record %d", i)
		}
		if i == 1 && (len(obj) != 3 || obj["kind"] != "problem") {
			t.Fatal("empty fields persisted")
		}
		if i == 2 && (len(obj) != 5 || obj["kind"] != "positive" || obj["root_id"] != otherID || obj["comment"] != "Оценка 7 🔎\nне сохранилась") {
			t.Fatal("wrong topic or comment")
		}
		for _, hidden := range []string{"never copy", personID, botID, "test-report-"} {
			if strings.Contains(string(raw), hidden) {
				t.Fatal("unexpected data")
			}
		}
	}
	if len(a.posts) != 0 || len(a.events) != 0 || len(a.infos) != 0 {
		t.Fatal("reports must not be posted, broadcast or logged")
	}
	if do(p, personID, "GET", feedbackURL, "").Code == 200 || do(p, botID, "GET", feedbackURL, "").Code == 200 {
		t.Fatal("public read")
	}
}

func TestDialogFeedbackRequiresAgentDM(t *testing.T) {
	for _, tc := range []struct {
		name, actor string
		mutate      func(*fakeAPI)
	}{
		{"not signed in", "", nil},
		{"bot", botID, nil},
		{"other DM", otherID, nil},
		{"removed member", personID, func(a *fakeAPI) { delete(a.members, personID) }},
		{"missing agent", personID, func(a *fakeAPI) { delete(a.members, botID) }},
		{"person DM", personID, func(a *fakeAPI) { a.channelNames[channelID] = otherID + "__" + personID }},
		{"group", personID, func(a *fakeAPI) { a.channelTypes = map[string]model.ChannelType{channelID: model.ChannelTypeGroup} }},
		{"open channel", personID, func(a *fakeAPI) { a.channelTypes = map[string]model.ChannelType{channelID: model.ChannelTypeOpen} }},
		{"not a root", personID, func(a *fakeAPI) { a.postByID[otherID].RootId = botID }},
		{"root elsewhere", personID, func(a *fakeAPI) { a.postByID[otherID].ChannelId = botID }},
		{"missing root", personID, func(a *fakeAPI) { a.postByID = nil }},
		{"deleted root", personID, func(a *fakeAPI) { a.postByID[otherID].DeleteAt = 1 }},
		{"service post", personID, func(a *fakeAPI) { a.postByID[otherID].Type = "system_header_change" }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, a := feedbackSetup()
			if tc.mutate != nil {
				tc.mutate(a)
			}
			r := do(p, tc.actor, "POST", feedbackURL, feedbackJSON(map[string]string{"root_id": otherID}))
			if (r.Code != 401 && r.Code != 403) || len(a.kv) != 0 {
				t.Fatal(r.Code)
			}
		})
	}
}

func TestDialogFeedbackFields(t *testing.T) {
	p, a := feedbackSetup()
	valid := feedbackJSON(nil)
	for _, raw := range []string{feedbackJSON(map[string]string{"kind": "typo"}), feedbackJSON(map[string]string{"kind": ""}), feedbackJSON(map[string]string{"screenshot": "no"}), "", "null", "[]", "{}", valid + "{}", strings.TrimSuffix(valid, "}") + ",\"root_id\":null}",
		strings.TrimSuffix(valid, "}") + ",\"channel_id\":\"other\"}", feedbackJSON(map[string]string{"id": "invalid/"}),
		feedbackJSON(map[string]string{"root_id": ""}), feedbackJSON(map[string]string{"channel_id": "123"}),
		feedbackJSON(map[string]string{"comment": "no\x00"}), feedbackJSON(map[string]string{"logs": "private"}),
		feedbackJSON(map[string]string{"comment": strings.Repeat("💡", maxFeedbackComment+1)}), strings.Repeat(" ", 17000) + valid,
	} {
		if r := do(p, personID, "POST", feedbackURL, raw); r.Code != 400 || len(a.kv) != 0 {
			t.Fatal("bad request accepted", r.Code)
		}
	}
	if r := do(p, personID, "POST", feedbackURL, feedbackJSON(map[string]string{"comment": strings.Repeat("💡", maxFeedbackComment)})); r.Code != 201 {
		t.Fatal(r.Code)
	}
}

type brokenFeedbackStore struct{ *fakeAPI }

func (a *brokenFeedbackStore) KVSetWithOptions(k string, b []byte, o model.PluginKVSetOptions) (bool, *model.AppError) {
	if strings.HasPrefix(k, dialogFeedbackPrefix) {
		return false, model.NewAppError("KVSet", "broken", nil, "", 500)
	}
	return a.fakeAPI.KVSetWithOptions(k, b, o)
}

func TestDialogFeedbackFailureAndRetry(t *testing.T) {
	p, a := feedbackSetup()
	p.SetAPI(&brokenFeedbackStore{a})
	if r := do(p, personID, http.MethodPost, feedbackURL, feedbackJSON(nil)); r.Code != 503 {
		t.Fatal("false acknowledgement")
	}
	p.SetAPI(a)
	var wg sync.WaitGroup
	codes := make(chan int, 5)
	for range 5 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			codes <- do(p, personID, http.MethodPost, feedbackURL, feedbackJSON(nil)).Code
		}()
	}
	wg.Wait()
	close(codes)
	count := 0
	for c := range codes {
		if c == 201 {
			count++
		} else if c != 200 {
			t.Fatal(c)
		}
	}
	if count != 1 {
		t.Fatal("duplicate records")
	}
}

func TestDialogFeedbackRateLimit(t *testing.T) {
	p, _ := feedbackSetup()
	p.now = func() time.Time { return time.Unix(1700000010, 0) }
	for i := 0; i < 10; i++ {
		v := do(p, personID, "POST", feedbackURL, feedbackJSON(map[string]string{"id": fmt.Sprintf("report-number-%d", i)}))
		if v.Code != 201 {
			t.Fatal(v.Code)
		}
	}
	if v := do(p, personID, "POST", feedbackURL, feedbackJSON(nil)); v.Code != 429 {
		t.Fatal("no limit")
	}
	if v := do(p, personID, "POST", feedbackURL, feedbackJSON(map[string]string{"id": "report-number-0"})); v.Code != 200 {
		t.Fatal("lost reply not retryable")
	}
}
