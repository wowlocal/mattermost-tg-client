package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

// fakePusher stands in for the calls plugin's APNs sender: it records each push and answers per token.
type fakePusher struct {
	mu     sync.Mutex
	off    bool
	pushes []livePush
	status map[string]int
	reason map[string]string
}

func (f *fakePusher) configured() bool { return !f.off }

func (f *fakePusher) push(p livePush) (int, string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.pushes = append(f.pushes, p)
	status := f.status[p.Token]
	if status == 0 {
		status = http.StatusOK
	}
	return status, f.reason[p.Token], nil
}

func (f *fakePusher) list() []livePush {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]livePush(nil), f.pushes...)
}

type sentPush struct {
	Aps struct {
		Timestamp    int64           `json:"timestamp"`
		Event        string          `json:"event"`
		ContentState json.RawMessage `json:"content-state"`
		Dismissal    int64           `json:"dismissal-date"`
		Stale        int64           `json:"stale-date"`
		Alert        *struct {
			Title string `json:"title"`
			Body  string `json:"body"`
			Sound string `json:"sound"`
		} `json:"alert"`
	} `json:"aps"`
}

func (p livePush) decode(t *testing.T) (sentPush, activityContent) {
	t.Helper()
	var s sentPush
	if err := json.Unmarshal(p.Payload, &s); err != nil {
		t.Fatalf("payload %s: %v", p.Payload, err)
	}
	var c activityContent
	if err := json.Unmarshal(s.Aps.ContentState, &c); err != nil {
		t.Fatalf("content-state %s: %v", s.Aps.ContentState, err)
	}
	return s, c
}

const liveDevice = "device-phone-1"

var liveToken = strings.Repeat("ab", 32)

type liveHarness struct {
	t      *testing.T
	api    *fakeAPI
	p      *Plugin
	pusher *fakePusher
}

func newLiveHarness(t *testing.T) *liveHarness {
	t.Helper()
	api := &fakeAPI{members: map[string]bool{botID: true, personID: true}, status: model.StatusOnline,
		channelNames: map[string]string{channelID: model.GetDMNameFromIds(botID, personID)},
		firstNames:   map[string]string{botID: "Виталик"}}
	p := newPlugin(api)
	pusher := &fakePusher{status: map[string]int{}, reason: map[string]string{}}
	p.live.pusher = pusher
	p.live.doneWait = 30 * time.Millisecond
	p.live.stepEvery = 300 * time.Millisecond
	t.Cleanup(func() { _ = p.OnDeactivate() })
	return &liveHarness{t: t, api: api, p: p, pusher: pusher}
}

// baseline: the content the app shows at the hide (paused, DNS · корзина) as it sends it with driver=server.
func baseline() activityContent {
	return activityContent{State: actPaused, Account: "7", Task: botID + "/la", Bot: "Виталик", Icon: "👆", Steps: 3,
		Started: 1_765_630_800, Stopped: 1_765_630_850, Lang: "ru", Updated: 1_765_630_850, Title: "DNS · корзина",
		Site: "dns-shop.ru", Step: "👆 Нажимаю «В корзину»"}
}

func (h *liveHarness) register(driver string, content *activityContent) {
	h.t.Helper()
	body := map[string]any{"device_id": liveDevice, "activity_id": "A1B2C3D4-0000-1111-2222-333344445555", "token": strings.ToUpper(liveToken),
		"environment": "sandbox", "bundle_id": "org.relaychat.Relay", "frequent_pushes_enabled": true, "driver": driver}
	if content != nil {
		body["content"] = content
	}
	b, _ := json.Marshal(body)
	if w := do(h.p, personID, "POST", "/v2/live-activities", string(b)); w.Code != 200 || !strings.Contains(w.Body.String(), `"push":true`) {
		h.t.Fatalf("register: %d %s", w.Code, w.Body)
	}
}

func (h *liveHarness) driver(driver string, content *activityContent) {
	h.t.Helper()
	body := map[string]any{"driver": driver}
	if content != nil {
		body["content"] = content
	}
	b, _ := json.Marshal(body)
	if w := do(h.p, personID, "POST", "/v2/live-activities/"+liveDevice+"/driver", string(b)); w.Code != 200 {
		h.t.Fatalf("driver: %d %s", w.Code, w.Body)
	}
}

// command: the bot's command for the person, created and left unanswered (its pushes are what matters here).
func (h *liveHarness) command(action string, args map[string]any) {
	h.t.Helper()
	b, _ := json.Marshal(map[string]any{"id": model.NewId(), "user_id": personID, "channel_id": channelID, "action": action,
		"args": args, "timeout_ms": 3000, "task": "la", "task_title": "DNS · корзина"})
	if w := do(h.p, botID, "POST", "/v2/commands?wait=0", string(b)); w.Code >= 300 && w.Code != http.StatusAccepted {
		h.t.Fatalf("command %s: %d %s", action, w.Code, w.Body)
	}
}

func (h *liveHarness) post(message string, progress map[string]any, update bool) {
	post := &model.Post{Id: model.NewId(), UserId: botID, ChannelId: channelID, Message: message}
	if progress != nil {
		post.AddProp("relay_progress", progress)
	}
	if update {
		h.p.MessageHasBeenUpdated(nil, post, post)
	} else {
		h.p.MessageHasBeenPosted(nil, post)
	}
}

func (h *liveHarness) settle() {
	time.Sleep(20 * time.Millisecond)
	h.p.live.wg.Wait()
}

func (h *liveHarness) stored() *liveActivity {
	devices, _ := h.p.readLive(personID)
	return devices[liveDevice]
}

func running(icon, text string, steps int) map[string]any {
	list := []map[string]any{}
	for i := 0; i < steps; i++ {
		list = append(list, map[string]any{"icon": "🌐", "text": "шаг", "t": i})
	}
	list = append(list, map[string]any{"icon": "📝", "text": "заметка", "kind": "note"})
	return map[string]any{"v": 1, "id": "turn1", "state": "running", "lang": "ru", "started": int64(1_765_630_790_000),
		"current": map[string]any{"icon": icon, "text": text}, "steps": list}
}

// MARK: The vectors shared with RelayBrowserKit

type pushVector struct {
	Name    string          `json:"name"`
	Content json.RawMessage `json:"content"`
	Lock    string          `json:"lock"`
	Island  string          `json:"island"`
	Alert   *struct {
		Title string `json:"title"`
		Body  string `json:"body"`
	} `json:"alert"`
	Event    string `json:"event"`
	Priority int    `json:"priority"`
}

const vectorsPath = "testdata/activity_push_vectors.json"

// The canonical copy lives in RelayBrowserKit (Swift decodes it there); this is reached when the repository's root is
// mounted, and then both copies must be the same bytes.
const swiftVectorsPath = "../../../submodules/RelayBrowserKit/Tests/RelayBrowserKitTests/Resources/activity_push_vectors.json"

func readVectors(t *testing.T) map[string]pushVector {
	t.Helper()
	raw, err := os.ReadFile(vectorsPath)
	if err != nil {
		t.Fatal(err)
	}
	var list []pushVector
	if err := json.Unmarshal(raw, &list); err != nil {
		t.Fatal(err)
	}
	out := map[string]pushVector{}
	for _, v := range list {
		out[v.Name] = v
	}
	return out
}

func TestPushVectorsAreRelayBrowserKits(t *testing.T) {
	ours, err := os.ReadFile(vectorsPath)
	if err != nil {
		t.Fatal(err)
	}
	theirs, err := os.ReadFile(filepath.FromSlash(swiftVectorsPath))
	if os.IsNotExist(err) {
		t.Skip("RelayBrowserKit is not mounted (run from the repository root to compare the copies)")
	}
	if err != nil || !bytes.Equal(ours, theirs) {
		t.Fatalf("%s differs from RelayBrowserKit's copy", vectorsPath)
	}
}

// Every vector's content goes through the Go struct unchanged: the same 19 keys, the same values.
func TestPushVectorsRoundTrip(t *testing.T) {
	for name, v := range readVectors(t) {
		var c activityContent
		if err := json.Unmarshal(v.Content, &c); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if c.normalized() != c {
			t.Fatalf("%s: not normalized: %+v", name, c)
		}
		again, _ := json.Marshal(c)
		var a, b map[string]any
		_ = json.Unmarshal(v.Content, &a)
		_ = json.Unmarshal(again, &b)
		if len(a) != 19 || len(b) != 19 {
			t.Fatalf("%s: %d keys in the vector, %d from Go", name, len(a), len(b))
		}
		x, _ := json.Marshal(a)
		y, _ := json.Marshal(b)
		if !bytes.Equal(x, y) {
			t.Fatalf("%s:\n vector %s\n go     %s", name, x, y)
		}
	}
}

// checkVector compares a push with the named vector; RELAY_UPDATE_VECTORS=1 writes it instead (the words that Swift
// renders, lock and island, are kept from the file).
func checkVector(t *testing.T, name string, push livePush) {
	t.Helper()
	sent, c := push.decode(t)
	if os.Getenv("RELAY_UPDATE_VECTORS") == "1" {
		updateVector(t, name, push, sent, c)
		return
	}
	v, ok := readVectors(t)[name]
	if !ok {
		t.Fatalf("no vector %q", name)
	}
	var want, got map[string]any
	_ = json.Unmarshal(v.Content, &want)
	_ = json.Unmarshal(sent.Aps.ContentState, &got)
	x, _ := json.Marshal(want)
	y, _ := json.Marshal(got)
	if !bytes.Equal(x, y) {
		t.Fatalf("%s:\n vector %s\n pushed %s", name, x, y)
	}
	if v.Event != sent.Aps.Event || v.Priority != push.Priority {
		t.Fatalf("%s: event %s priority %d, vector %s %d", name, sent.Aps.Event, push.Priority, v.Event, v.Priority)
	}
	if (v.Alert == nil) != (sent.Aps.Alert == nil) || (v.Alert != nil && (v.Alert.Title != sent.Aps.Alert.Title || v.Alert.Body != sent.Aps.Alert.Body)) {
		t.Fatalf("%s: alert %+v, vector %+v", name, sent.Aps.Alert, v.Alert)
	}
}

func updateVector(t *testing.T, name string, push livePush, sent sentPush, c activityContent) {
	raw, _ := os.ReadFile(vectorsPath)
	var list []pushVector
	_ = json.Unmarshal(raw, &list)
	v := pushVector{Name: name, Event: sent.Aps.Event, Priority: push.Priority}
	content, _ := json.Marshal(c)
	v.Content = content
	if sent.Aps.Alert != nil {
		v.Alert = &struct {
			Title string `json:"title"`
			Body  string `json:"body"`
		}{sent.Aps.Alert.Title, sent.Aps.Alert.Body}
	}
	replaced := false
	for i := range list {
		if list[i].Name == name {
			v.Lock, v.Island = list[i].Lock, list[i].Island
			list[i], replaced = v, true
		}
	}
	if !replaced {
		list = append(list, v)
	}
	out, _ := json.MarshalIndent(list, "", " ")
	_ = os.WriteFile(vectorsPath, append(out, '\n'), 0o644)
}

// MARK: Registration

func TestLiveRegistration(t *testing.T) {
	h := newLiveHarness(t)
	for _, body := range []string{
		`{}`,
		`{"device_id":"device-phone-1","activity_id":"A1B2C3D4","token":"xyz","environment":"sandbox","bundle_id":"org.relaychat.Relay"}`,
		`{"device_id":"device-phone-1","activity_id":"A1B2C3D4","token":"` + liveToken + `","environment":"staging","bundle_id":"org.relaychat.Relay"}`,
		`{"device_id":"device-phone-1","activity_id":"A1B2C3D4","token":"` + liveToken + `","environment":"sandbox","bundle_id":"org relay"}`,
		`{"device_id":"device-phone-1","activity_id":"A1B2C3D4","token":"` + liveToken + `","environment":"sandbox","bundle_id":"org.relaychat.Relay","driver":"phone"}`,
	} {
		if w := do(h.p, personID, "POST", "/v2/live-activities", body); w.Code != 400 {
			t.Fatalf("%s: %d %s", body, w.Code, w.Body)
		}
	}
	if w := do(h.p, "", "POST", "/v2/live-activities", `{}`); w.Code != 401 {
		t.Fatalf("anonymous: %d", w.Code)
	}
	h.register(driverApp, nil)
	d := h.stored()
	if d == nil || d.Token != liveToken || d.Driver != driverApp || !d.Frequent || d.Environment != "sandbox" {
		t.Fatalf("stored %+v", d)
	}
	if !h.p.hasLive(personID) {
		t.Fatal("not indexed")
	}
	// The list cuts the token.
	w := do(h.p, personID, "GET", "/v2/live-activities", "")
	if w.Code != 200 || strings.Contains(w.Body.String(), liveToken) || !strings.Contains(w.Body.String(), `"driver":"app"`) {
		t.Fatalf("list %s", w.Body)
	}
	// Another person cannot change it.
	if w := do(h.p, otherID, "POST", "/v2/live-activities/"+liveDevice+"/driver", `{"driver":"server"}`); w.Code != 404 {
		t.Fatalf("other's driver: %d", w.Code)
	}
	h.driver(driverServer, nil)
	if h.stored().Driver != driverServer {
		t.Fatal("driver not stored")
	}
	// A delete for another activity is ignored; the right one removes it and the index.
	if w := do(h.p, personID, "DELETE", "/v2/live-activities/"+liveDevice+"?activity_id=OTHER-ACTIVITY", ""); w.Code != 204 || h.stored() == nil {
		t.Fatalf("delete of another activity: %d", w.Code)
	}
	if w := do(h.p, personID, "DELETE", "/v2/live-activities/"+liveDevice, ""); w.Code != 204 || h.stored() != nil {
		t.Fatalf("delete: %d", w.Code)
	}
	if h.p.hasLive(personID) {
		t.Fatal("still indexed")
	}
	// The index survives a restart (read back from the KV).
	h.register(driverApp, nil)
	fresh := &Plugin{}
	fresh.SetAPI(h.api)
	if !fresh.hasLive(personID) {
		t.Fatal("the index was not read back")
	}
}

func TestLiveConfigAdvertisesPush(t *testing.T) {
	h := newLiveHarness(t)
	w := do(h.p, personID, "GET", "/v2/config", "")
	if !strings.Contains(w.Body.String(), `"live_activity_push"`) || !strings.Contains(w.Body.String(), `"live_activities"`) {
		t.Fatalf("config %s", w.Body)
	}
	h.pusher.off = true
	w = do(h.p, personID, "GET", "/v2/config", "")
	if strings.Contains(w.Body.String(), `"live_activity_push"`) || !strings.Contains(w.Body.String(), `"live_activities"`) {
		t.Fatalf("config without a sender %s", w.Body)
	}
	// The real client: the calls plugin is missing (the fake's PluginHTTP answers 404): no push support.
	api := &fakeAPI{}
	p := newPlugin(api)
	if p.livePushConfigured() {
		t.Fatal("push advertised without the calls plugin")
	}
}

// MARK: Pushes

func TestLiveNeedsYouWhileTheServerDrives(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	h.register(driverApp, &b)
	h.driver(driverServer, &b)
	h.command("hand_over", map[string]any{"message": "Введи код с картинки и нажми Confirm.", "lang": "ru"})
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 1 {
		t.Fatalf("%d pushes", len(pushes))
	}
	p := pushes[0]
	if p.Topic != "org.relaychat.Relay.push-type.liveactivity" || p.Token != liveToken || p.Environment != "sandbox" || p.Priority != 10 {
		t.Fatalf("push %+v", p)
	}
	if want := time.Now().Add(time.Hour).Unix(); p.Expiration < want-5 || p.Expiration > want+5 {
		t.Fatalf("expiration %d", p.Expiration)
	}
	sent, c := p.decode(t)
	if sent.Aps.Event != "update" || sent.Aps.Alert == nil || sent.Aps.Alert.Title != "Виталику нужны вы" || sent.Aps.Alert.Sound != "default" {
		t.Fatalf("aps %+v", sent.Aps)
	}
	if sent.Aps.Timestamp != c.Updated || c.Updated < time.Now().Unix()-5 {
		t.Fatalf("timestamp %d updated %d", sent.Aps.Timestamp, c.Updated)
	}
	if sent.Aps.Stale != 0 {
		t.Fatal("a request goes stale")
	}
	c.Stopped, c.Updated = 1_765_630_900, 1_765_630_900 // the vector's clock
	checkVector(t, "needs", livePushWith(p, c))
}

// livePushWith: the push with its content replaced (the vectors use a fixed clock).
func livePushWith(p livePush, c activityContent) livePush {
	var s map[string]any
	_ = json.Unmarshal(p.Payload, &s)
	aps := s["aps"].(map[string]any)
	aps["content-state"] = c
	aps["timestamp"] = c.Updated
	p.Payload, _ = json.Marshal(s)
	return p
}

func TestLiveConfirmAndLongRequest(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	h.register(driverServer, &b)
	h.command("hand_over", map[string]any{"message": "Проверьте", "confirm": map[string]any{"title": "Перейти к оформлению?", "rows": []any{}}, "lang": "ru"})
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 1 {
		t.Fatalf("%d pushes", len(pushes))
	}
	_, c := pushes[0].decode(t)
	c.Stopped, c.Updated = 1_765_630_900, 1_765_630_900
	checkVector(t, "confirm", livePushWith(pushes[0], c))

	// A long request is cut by bytes (Cyrillic is 2 B a letter) with «…».
	h2 := newLiveHarness(t)
	h2.register(driverServer, &b)
	h2.command("hand_over", map[string]any{"message": strings.Repeat("Введите код подтверждения из письма ", 10), "lang": "ru"})
	h2.settle()
	pushes = h2.pusher.list()
	_, c = pushes[0].decode(t)
	if len(c.Message) > actLimitMessage || !strings.HasSuffix(c.Message, "…") {
		t.Fatalf("message %d bytes: %q", len(c.Message), c.Message)
	}
	c.Stopped, c.Updated = 1_765_630_900, 1_765_630_900
	checkVector(t, "needs-long", livePushWith(pushes[0], c))
}

// The person's Relay is suspended and its WebSocket gone (offline): the bot's hand-over is refused, and still reaches
// the activity.
func TestLiveRefusedHandOverStillNeedsYou(t *testing.T) {
	h := newLiveHarness(t)
	h.api.status = model.StatusOffline
	b := baseline()
	h.register(driverServer, &b)
	body, _ := json.Marshal(map[string]any{"id": model.NewId(), "user_id": personID, "channel_id": channelID, "action": "hand_over",
		"args": map[string]any{"message": "Введи код с картинки и нажми Confirm.", "lang": "ru"}, "task": "la", "task_title": "DNS · корзина"})
	if w := do(h.p, botID, "POST", "/v2/commands?wait=0", string(body)); w.Code != http.StatusConflict || !strings.Contains(w.Body.String(), "client_unavailable") {
		t.Fatalf("hand_over: %d %s", w.Code, w.Body)
	}
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 1 || pushes[0].Priority != 10 {
		t.Fatalf("pushes %+v", pushes)
	}
	if sent, c := pushes[0].decode(t); c.State != actNeeds || sent.Aps.Alert == nil || c.Message != "Введи код с картинки и нажми Confirm." {
		t.Fatalf("aps %+v content %+v", sent.Aps, c)
	}
	// The bot sends it again (a new id): the same content is not pushed twice.
	body, _ = json.Marshal(map[string]any{"id": model.NewId(), "user_id": personID, "channel_id": channelID, "action": "hand_over",
		"args": map[string]any{"message": "Введи код с картинки и нажми Confirm.", "lang": "ru"}, "task": "la", "task_title": "DNS · корзина"})
	do(h.p, botID, "POST", "/v2/commands?wait=0", string(body))
	h.settle()
	if n := len(h.pusher.list()); n != 1 {
		t.Fatalf("%d pushes", n)
	}
	// Any other command refused that way changes nothing.
	body, _ = json.Marshal(map[string]any{"id": model.NewId(), "user_id": personID, "channel_id": channelID, "action": "click", "args": map[string]any{"index": 1}, "task": "la"})
	if w := do(h.p, botID, "POST", "/v2/commands?wait=0", string(body)); w.Code != http.StatusConflict {
		t.Fatalf("click: %d", w.Code)
	}
	h.settle()
	if n := len(h.pusher.list()); n != 1 {
		t.Fatalf("%d pushes", n)
	}
}

func TestLiveNeedsYouWhileTheAppDrivesHasNoAlert(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	b.State, b.Stopped = actWorking, 0
	h.register(driverApp, &b)
	h.command("hand_over", map[string]any{"message": "Введи код", "lang": "ru"})
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 1 || pushes[0].Priority != 10 {
		t.Fatalf("pushes %+v", pushes)
	}
	if sent, c := pushes[0].decode(t); sent.Aps.Alert != nil || c.State != actNeeds {
		t.Fatalf("aps %+v content %+v", sent.Aps, c)
	}
	// Steps are the app's own while it drives: nothing is pushed.
	h2 := newLiveHarness(t)
	h2.register(driverApp, &b)
	h2.post("", running("👆", "Нажимаю «В корзину»", 4), false)
	h2.command("click", map[string]any{"index": 3})
	h2.settle()
	if n := len(h2.pusher.list()); n != 0 {
		t.Fatalf("%d pushes while the app drives", n)
	}
	if c := h2.stored().Content; c.Steps != 4 || c.State != actWorking {
		t.Fatalf("not followed: %+v", c)
	}
}

func TestLiveStepsAreCoalesced(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	h.register(driverServer, &b)
	// The bot works on in the chat while the page waits: working, the step's words, at priority 5 at once.
	h.post("", running("🔎", "Ищу видеокарту", 4), false)
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 1 || pushes[0].Priority != 5 || pushes[0].Expiration != 0 {
		t.Fatalf("pushes %+v", pushes)
	}
	sent, c := pushes[0].decode(t)
	if c.State != actWorking || c.Stopped != 0 || c.Step != "🔎 Ищу видеокарту" || c.Icon != "🔎" || c.Steps != 4 || sent.Aps.Stale == 0 || sent.Aps.Alert != nil {
		t.Fatalf("content %+v aps %+v", c, sent.Aps)
	}
	c.Updated = 1_765_630_900
	checkVector(t, "step", livePushWith(pushes[0], c))
	// Three more steps inside the window: one push when it ends, with the newest.
	start := time.Now()
	for i, text := range []string{"Открываю dns-shop.ru", "Листаю каталог", "Нажимаю «В корзину»"} {
		pp := running("👆", text, 5+i)
		pp["updated"] = time.Now().UnixMilli() + int64(i) // the post's writes, in order (the hooks may not be)
		h.post("", pp, true)
	}
	time.Sleep(100 * time.Millisecond)
	if n := len(h.pusher.list()); n != 1 {
		t.Fatalf("%d pushes inside the window", n)
	}
	h.settle()
	time.Sleep(350 * time.Millisecond)
	h.settle()
	pushes = h.pusher.list()
	if len(pushes) != 2 {
		t.Fatalf("%d pushes after the window", len(pushes))
	}
	if time.Since(start) < 150*time.Millisecond {
		t.Fatal("the window was not kept")
	}
	sent2, c2 := pushes[1].decode(t)
	if c2.Step != "👆 Нажимаю «В корзину»" || c2.Steps != 7 {
		t.Fatalf("coalesced %+v", c2)
	}
	if sent2.Aps.Timestamp <= sent.Aps.Timestamp {
		t.Fatalf("timestamps %d then %d", sent.Aps.Timestamp, sent2.Aps.Timestamp)
	}
	// A step after the window goes at once; the next one waits, and is dropped when the app takes over.
	later := running("👆", "Ещё шаг", 9)
	later["updated"] = time.Now().UnixMilli() + 10
	h.post("", later, true)
	h.settle()
	if n := len(h.pusher.list()); n != 3 {
		t.Fatalf("%d pushes after the window ended", n)
	}
	last := running("👆", "И ещё один", 10)
	last["updated"] = time.Now().UnixMilli() + 20
	h.post("", last, true)
	time.Sleep(30 * time.Millisecond)
	h.driver(driverApp, nil)
	time.Sleep(400 * time.Millisecond)
	h.settle()
	if n := len(h.pusher.list()); n != 3 {
		t.Fatalf("%d pushes after the app took over", n)
	}
}

func TestLivePhoneCommandWhileAwayIsPaused(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	b.State, b.Stopped = actWorking, 0
	h.register(driverServer, &b)
	h.command("click", map[string]any{"index": 3})
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 1 {
		t.Fatalf("%d pushes", len(pushes))
	}
	if _, c := pushes[0].decode(t); c.State != actPaused || c.Stopped == 0 {
		t.Fatalf("content %+v", c)
	}
	// close and status change nothing.
	h.command("close", nil)
	h.command("status", nil)
	h.settle()
	if n := len(h.pusher.list()); n != 1 {
		t.Fatalf("%d pushes", n)
	}
}

func TestLiveCloudCommand(t *testing.T) {
	var c activityContent = baseline()
	d := &liveActivity{Driver: driverServer}
	e := liveEvent{at: time.Unix(1_765_630_900, 0), bot: botID, botName: "Виталик", task: "la", action: "open", cloud: true, site: "mid.by"}
	if class := liveOnCommand(d, &c, e); class != liveMove || c.State != actCloud || c.Site != "mid.by" || c.Icon != "☁️" || c.Stopped != 0 {
		t.Fatalf("class %d content %+v", class, c)
	}
	// Another task's command while the person is wanted keeps the request in front.
	c.State = actNeeds
	e.task = "other"
	if class := liveOnCommand(d, &c, e); class != liveNone || c.Task != botID+"/la" {
		t.Fatalf("class %d content %+v", class, c)
	}
	// Another task takes the front otherwise (its title, its start).
	c.State = actWorking
	e.title = "Запись МИД"
	if class := liveOnCommand(d, &c, e); class != liveMove || c.Task != botID+"/other" || c.Title != "Запись МИД" || c.Started != 1_765_630_900 || c.Account != "7" || c.Steps != 0 {
		t.Fatalf("class %d content %+v", class, c)
	}
}

func TestLiveDoneEndsWithTheAnswer(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	h.register(driverServer, &b)
	done := map[string]any{"v": 1, "id": "turn1", "state": "done", "lang": "ru", "started": int64(1_765_630_790_000),
		"finished": int64(1_765_631_030_000), "summary": "✓ 9 шагов · 4 мин",
		"steps": []any{map[string]any{"icon": "🌐", "text": "a", "n": 4}, map[string]any{"icon": "👆", "text": "b", "quiet": true, "n": 5}, map[string]any{"text": "n", "kind": "note"}}}
	h.post("✓ 9 шагов · 4 мин", done, true)
	// The plugin's own note is not the answer; the bot's next post is.
	note := &model.Post{Id: model.NewId(), UserId: botID, ChannelId: channelID, Message: "Carol gave the page back"}
	note.AddProp(noteProp, true)
	h.p.MessageHasBeenPosted(nil, note)
	h.post("Добавил RTX 5070 в корзину.\nОформлять не стал — жду вашего решения.", nil, false)
	h.settle()
	time.Sleep(60 * time.Millisecond)
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 1 {
		t.Fatalf("%d pushes", len(pushes))
	}
	sent, c := pushes[0].decode(t)
	if sent.Aps.Event != "end" || pushes[0].Priority != 10 || sent.Aps.Alert != nil {
		t.Fatalf("aps %+v priority %d", sent.Aps, pushes[0].Priority)
	}
	if want := time.Now().Add(15 * time.Minute).Unix(); sent.Aps.Dismissal < want-5 || sent.Aps.Dismissal > want+5 {
		t.Fatalf("dismissal %d", sent.Aps.Dismissal)
	}
	if c.State != actDone || c.Message != "Добавил RTX 5070 в корзину." || c.Summary != "✓ 9 шагов · 4 мин" || c.Steps != 9 || c.Stopped != 1_765_631_030 || c.Icon != "✓" || c.Step != "" {
		t.Fatalf("content %+v", c)
	}
	if !h.stored().Ended {
		t.Fatal("not marked ended")
	}
	c.Updated = 1_765_631_030
	checkVector(t, "done", livePushWith(pushes[0], c))
	// Nothing more goes to an ended activity.
	h.post("", running("👆", "Ещё", 3), true)
	h.command("hand_over", map[string]any{"message": "x"})
	h.settle()
	if n := len(h.pusher.list()); n != 1 {
		t.Fatalf("%d pushes after the end", n)
	}
}

func TestLiveDoneWithoutSummaryInEnglish(t *testing.T) {
	h := newLiveHarness(t)
	h.api.firstNames[botID] = "Vitalik"
	b := baseline()
	b.Bot, b.Lang, b.Title, b.Step = "Vitalik", "en", "DNS · cart", "👆 Clicking “Add to cart”"
	h.register(driverServer, &b)
	h.command("hand_over", map[string]any{"message": "Type the code from the picture", "lang": "en"})
	h.settle()
	pushes := h.pusher.list()
	sent, c := pushes[0].decode(t)
	if sent.Aps.Alert == nil || sent.Aps.Alert.Title != "Vitalik needs you" || sent.Aps.Alert.Body != "Open Relay" {
		t.Fatalf("alert %+v", sent.Aps.Alert)
	}
	c.Stopped, c.Updated = 1_765_630_900, 1_765_630_900
	checkVector(t, "needs-en", livePushWith(pushes[0], c))
	// The person ends the hand-over (on the device): back to working.
	// A failed turn without a summary: the plugin writes it.
	h.post("", map[string]any{"v": 1, "state": "failed", "lang": "en", "started": int64(1_765_630_790_000), "finished": int64(1_765_630_835_000),
		"steps": []any{map[string]any{"icon": "🌐", "text": "a"}}}, true)
	h.settle()
	time.Sleep(60 * time.Millisecond)
	h.settle()
	pushes = h.pusher.list()
	if len(pushes) != 2 {
		t.Fatalf("%d pushes", len(pushes))
	}
	if _, c := pushes[1].decode(t); c.Summary != "⚠️ Failed 1 step · 45 s" || c.Icon != "⚠️" {
		t.Fatalf("content %+v", c)
	}
}

func TestLiveDeadTokenIsDropped(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	h.register(driverServer, &b)
	h.pusher.status[liveToken], h.pusher.reason[liveToken] = http.StatusGone, "Unregistered"
	h.command("hand_over", map[string]any{"message": "x"})
	h.settle()
	if h.stored() != nil || h.p.hasLive(personID) {
		t.Fatal("the dead registration stayed")
	}
}

func TestLiveIgnoresOtherPosts(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	h.register(driverServer, &b)
	// The person's own post, a post in a channel that is not a DM, an earlier turn's progress: nothing.
	h.p.MessageHasBeenPosted(nil, &model.Post{Id: model.NewId(), UserId: personID, ChannelId: channelID, Message: "hi"})
	group := strings.Repeat("g", 26)
	h.api.channelTypes = map[string]model.ChannelType{group: model.ChannelTypeOpen}
	post := &model.Post{Id: model.NewId(), UserId: botID, ChannelId: group}
	post.AddProp("relay_progress", running("👆", "x", 3))
	h.p.MessageHasBeenPosted(nil, post)
	old := running("👆", "old", 3)
	old["started"] = int64(1_765_600_000_000)
	h.post("", old, true)
	h.settle()
	if n := len(h.pusher.list()); n != 0 {
		t.Fatalf("%d pushes", n)
	}
}

func TestTruncateBytesLikeSwift(t *testing.T) {
	for _, tc := range []struct {
		in   string
		n    int
		want string
	}{
		{"короткий", 64, "короткий"},
		{"Привет мир", 10, "При…"},
		{"ab cd", 4, "a…"},
		{"abc", 2, ""},
	} {
		if got := truncateBytes(tc.in, tc.n); got != tc.want {
			t.Fatalf("truncate(%q, %d) = %q, want %q", tc.in, tc.n, got, tc.want)
		}
	}
	for name, want := range map[string]string{"Виталик": "Виталику", "Павел": "Павлу", "Мария": "Марии", "Анна": "Анне", "Игорь": "Игорю", "Vitalik": "Vitalik", "Лёва Ко": "Лёва Ко"} {
		if got := ruDative(name); got != want {
			t.Fatalf("ruDative(%s) = %s", name, got)
		}
	}
	if got := summaryText(14, 125, "ru", "done"); got != "✓ 14 шагов · 2 мин" {
		t.Fatal(got)
	}
}

// MARK: The review's fixes

// A bot whose browser session in this chat is with another person cannot light this person's activity through a
// refused hand-over.
func TestLiveRefusedHandOverRespectsTheBinding(t *testing.T) {
	h := newLiveHarness(t)
	h.api.members[otherID] = true
	b := baseline()
	h.register(driverServer, &b)
	open, _ := json.Marshal(map[string]any{"id": model.NewId(), "user_id": otherID, "channel_id": channelID, "action": "open", "args": map[string]any{"url": "https://example.com"}, "task": "x"})
	if w := do(h.p, botID, "POST", "/v2/commands?wait=0", string(open)); w.Code >= 300 && w.Code != http.StatusAccepted {
		t.Fatalf("open for the other person: %d %s", w.Code, w.Body)
	}
	h.api.status = model.StatusOffline
	body, _ := json.Marshal(map[string]any{"id": model.NewId(), "user_id": personID, "channel_id": channelID, "action": "hand_over", "args": map[string]any{"message": "x"}, "task": "la"})
	if w := do(h.p, botID, "POST", "/v2/commands?wait=0", string(body)); w.Code != http.StatusConflict {
		t.Fatalf("hand_over: %d %s", w.Code, w.Body)
	}
	h.settle()
	if n := len(h.pusher.list()); n != 0 {
		t.Fatalf("%d pushes for a bot bound to another person", n)
	}
}

// Another request for the task already waiting on the person: its words go quietly (priority 5, no alert).
func TestLiveSecondRequestIsQuiet(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	h.register(driverServer, &b)
	h.command("hand_over", map[string]any{"message": "Введи код"})
	h.settle()
	h.command("hand_over", map[string]any{"message": "Введи код"})
	// The live update of a ?wait=0 command runs on its own goroutine: without a settle the third command could be
	// applied before the second, which then reads as another request (a flaky third push, seen in rc-1's unit run).
	h.settle()
	h.command("hand_over", map[string]any{"message": "Теперь нажми «Подтвердить»"})
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 2 || pushes[0].Priority != 10 || pushes[1].Priority != 5 {
		t.Fatalf("pushes %+v", pushes)
	}
	first, c1 := pushes[0].decode(t)
	second, c2 := pushes[1].decode(t)
	if first.Aps.Alert == nil || second.Aps.Alert != nil || c2.Message != "Теперь нажми «Подтвердить»" || c2.Stopped != c1.Stopped {
		t.Fatalf("first %+v second %+v %+v", first.Aps, second.Aps, c2)
	}
}

// A progress post whose segment started before the task's first command (other tools first) still counts.
func TestLiveProgressStartedBeforeTheTask(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	h.register(driverServer, &b)
	pp := running("🔎", "Ищу", 3)
	pp["started"] = int64(b.Started-600) * 1000
	pp["updated"] = time.Now().UnixMilli()
	h.post("", pp, true)
	h.settle()
	if n := len(h.pusher.list()); n != 1 {
		t.Fatalf("%d pushes", n)
	}
	// A write from before the task started is an earlier turn's.
	h2 := newLiveHarness(t)
	h2.register(driverServer, &b)
	old := running("🔎", "Старое", 3)
	old["started"], old["updated"] = int64(b.Started-900)*1000, int64(b.Started-300)*1000
	h2.post("", old, true)
	h2.settle()
	if n := len(h2.pusher.list()); n != 0 {
		t.Fatalf("%d pushes for an earlier turn", n)
	}
}

func TestLiveDriverChangesAreOrdered(t *testing.T) {
	h := newLiveHarness(t)
	h.register(driverApp, nil)
	send := func(driver string, seq int64) map[string]any {
		b, _ := json.Marshal(map[string]any{"driver": driver, "seq": seq})
		w := do(h.p, personID, "POST", "/v2/live-activities/"+liveDevice+"/driver", string(b))
		var out map[string]any
		_ = json.Unmarshal(w.Body.Bytes(), &out)
		return out
	}
	send(driverServer, 100)
	send(driverServer, 300)
	if out := send(driverApp, 200); out["stale"] != true || out["driver"] != driverServer {
		t.Fatalf("an older change applied: %v", out)
	}
	if h.stored().Driver != driverServer {
		t.Fatal("the older app change won")
	}
	if out := send(driverApp, 400); out["stale"] != false || h.stored().Driver != driverApp {
		t.Fatalf("a newer change refused: %v", out)
	}
}

// A done waiting in its timer when the plugin stops goes out after the restart.
func TestLiveDoneSurvivesARestart(t *testing.T) {
	h := newLiveHarness(t)
	h.p.live.doneWait = 10 * time.Second
	b := baseline()
	h.register(driverServer, &b)
	h.post("", map[string]any{"v": 1, "state": "done", "lang": "ru", "started": int64(1_765_630_790_000), "finished": int64(1_765_631_030_000),
		"summary": "✓ 9 шагов · 4 мин", "steps": []any{map[string]any{"icon": "🌐", "text": "a"}}}, true)
	time.Sleep(50 * time.Millisecond)
	_ = h.p.OnDeactivate() // drops the timer
	if n := len(h.pusher.list()); n != 0 || h.stored().Pending != liveDone {
		t.Fatalf("%d pushes, pending %d", n, h.stored().Pending)
	}
	p := &Plugin{}
	p.SetAPI(h.api)
	p.live.pusher, p.live.doneWait = h.pusher, 20*time.Millisecond
	_ = p.OnActivate()
	time.Sleep(100 * time.Millisecond)
	p.live.wg.Wait()
	_ = p.OnDeactivate()
	pushes := h.pusher.list()
	if len(pushes) != 1 {
		t.Fatalf("%d pushes after the restart", len(pushes))
	}
	if sent, c := pushes[0].decode(t); sent.Aps.Event != "end" || c.State != actDone {
		t.Fatalf("aps %+v", sent.Aps)
	}
	if d := h.stored(); d.Pending != 0 || !d.Ended {
		t.Fatalf("stored %+v", d)
	}
}

// Texts made of <, > and & stay within the 4 KB however JSON escapes them.
func TestLivePayloadFits(t *testing.T) {
	c := baseline()
	c.State = actNeeds
	c.Message = strings.Repeat("<&>", 80)
	c.Step = strings.Repeat("<", 140)
	c.Title = strings.Repeat(">", 96)
	c.Site = strings.Repeat("&", 64)
	c.Summary = strings.Repeat("<", 64)
	c.Bot = strings.Repeat("&", 48)
	payload := livePayload(c.normalized(), 1, false, true, time.Now(), false)
	if len(payload) > livePayloadLimit || bytes.Contains(payload, []byte("\\u003c")) {
		t.Fatalf("%d bytes", len(payload))
	}
	var s sentPush
	if json.Unmarshal(payload, &s) != nil {
		t.Fatal("not JSON")
	}
	// The whole request to the calls plugin keeps it unescaped as well.
	body := marshalPlain(map[string]any{"payload": json.RawMessage(payload)})
	if bytes.Contains(body, []byte("\\u0026")) {
		t.Fatal("the request escaped the payload again")
	}
}

// A bot that neither drives the front task nor has the person's browser session in its chat is not listened to.
func TestLivePostFromAnUnboundBot(t *testing.T) {
	h := newLiveHarness(t)
	h.register(driverServer, nil) // no content yet
	h.post("", running("👆", "x", 3), false)
	h.post("Ответ", nil, false)
	h.settle()
	if n := len(h.pusher.list()); n != 0 || h.stored().Answer != "" {
		t.Fatalf("%d pushes, answer %q", n, h.stored().Answer)
	}
	// Once the bot has driven the person's browser in this chat, its progress counts.
	h.api.status = model.StatusOnline
	h.command("open", map[string]any{"url": "https://example.com"})
	h.settle()
	pp := running("👆", "Нажимаю", 3)
	pp["updated"] = time.Now().UnixMilli()
	h.post("", pp, true)
	h.settle()
	if c := h.stored().Content; c == nil || c.Step != "👆 Нажимаю" {
		t.Fatalf("content %+v", c)
	}
}

// While the app drives, the server's done is an update: the app ends the activity from its own tasks.
func TestLiveDoneWhileTheAppDrivesDoesNotEnd(t *testing.T) {
	h := newLiveHarness(t)
	b := baseline()
	b.State, b.Stopped = actWorking, 0
	h.register(driverApp, &b)
	h.post("", map[string]any{"v": 1, "state": "done", "lang": "ru", "started": int64(1_765_630_790_000), "finished": int64(1_765_631_030_000),
		"summary": "✓ 9 шагов · 4 мин", "steps": []any{map[string]any{"icon": "🌐", "text": "a"}}}, true)
	h.settle()
	time.Sleep(60 * time.Millisecond)
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 1 || pushes[0].Priority != 10 {
		t.Fatalf("pushes %+v", pushes)
	}
	if sent, c := pushes[0].decode(t); sent.Aps.Event != "update" || c.State != actDone || h.stored().Ended {
		t.Fatalf("aps %+v", sent.Aps)
	}
}

func liveCloudFixture(t *testing.T, reason string) (*liveHarness, activityContent) {
	h := newLiveHarness(t)
	b := baseline()
	b.State, b.Stopped = actCloud, 0
	h.p.updateCloudTask(personID, botID, "la", func(task *cloudTask) bool {
		task.Site = b.Site
		task.Channel = channelID
		task.Root = "topic"
		return true
	})
	_, _, ok, err := h.p.updateRoute(personID, b.Site, func(rt *cloudRoute) bool {
		rt.CloudFirst = true
		rt.setState(routePhone, "", h.p.clock().UnixMilli())
		rt.Reason = reason
		rt.PendingTakeback = true
		return true
	})
	if err != nil || !ok {
		t.Fatalf("test route: %v", err)
	}
	return h, b
}

func TestLiveIdleCloudEndIsImmediateAndSilent(t *testing.T) {
	h, b := liveCloudFixture(t, "idle_end")
	h.register(driverServer, &b)
	h.settle()
	h.p.liveRearm()
	h.settle()
	pushes := h.pusher.list()
	if len(pushes) != 1 || !h.stored().Ended {
		t.Fatalf("retired cloud registration left active (%d pushes)", len(pushes))
	}
	p, c := pushes[0].decode(t)
	if p.Aps.Event != "end" || p.Aps.Alert != nil || c.State != actDone || p.Aps.Dismissal > h.p.clock().Unix() || p.Aps.Dismissal == 0 {
		t.Fatal("expected a quiet removal at once")
	}
	if c.Message != "" || c.Step != "" {
		t.Fatal("retained stale details")
	}
}

func TestLiveIdleCloudSurvivesOnlyWhileActuallyNeeded(t *testing.T) {
	for _, kind := range []string{"more", "local", "handover", "other", "active", "attention", "background"} {
		t.Run(kind, func(t *testing.T) {
			h, b := liveCloudFixture(t, "idle_end")
			switch kind {
			case "more":
				b.More = 1
			case "background":
				b.BackgroundTabs = 1
			case "local":
				h.p.updateCloudTask(personID, botID, "la", func(task *cloudTask) bool { task.OnPhone = true; return true })
			case "attention":
				b.State = actNeeds
			case "other":
				b.Task = botID + "/another"
			case "active", "handover":
				h.p.updateRoute(personID, b.Site, func(rt *cloudRoute) bool {
					if kind == "active" {
						rt.setState(routeCloud, "cloud:standard", h.p.clock().UnixMilli())
					} else {
						rt.Reason = "handover"
					}
					rt.Tasks = []routeTask{{Bot: botID, Task: "la"}}
					return true
				})
			}
			h.register(driverServer, &b)
			h.p.liveRearm()
			h.settle()
			if h.stored().Ended || len(h.pusher.list()) > 0 {
				t.Fatal("ended an unrelated or active task")
			}
		})
	}
}

func TestLiveIdleCloudRearmAndDriver(t *testing.T) {
	h, b := liveCloudFixture(t, "idle_end")
	h.register(driverApp, &b)
	h.settle()
	if len(h.pusher.list()) > 0 {
		t.Fatal("the app controls its own activity")
	}
	h.driver(driverServer, &b)
	h.settle()
	if !h.stored().Ended || len(h.pusher.list()) != 1 {
		t.Fatal("ghost after switching to server")
	}
	other, b := liveCloudFixture(t, "different")
	other.register(driverServer, &b)
	other.settle()
	other.p.updateRoute(personID, b.Site, func(rt *cloudRoute) bool { rt.Reason = "idle_end"; return true })
	other.p.liveRearm()
	other.settle()
	if !other.stored().Ended || len(other.pusher.list()) != 1 {
		t.Fatal("ghost after restart")
	}
}

func TestLiveIdleCloudIgnoresAnotherTopicAndDoesNotRevive(t *testing.T) {
	h, b := liveCloudFixture(t, "different")
	h.register(driverApp, &b)
	post := &model.Post{Id: model.NewId(), UserId: botID, ChannelId: channelID, RootId: "unrelated"}
	post.AddProp("relay_progress", map[string]any{"v": 1, "id": "turn-1", "state": "done", "started": b.Started * 1000, "finished": b.Started*1000 + 1000, "updated": b.Started*1000 + 1000})
	h.p.MessageHasBeenUpdated(nil, post, post)
	h.settle()
	if h.stored().Content.State != actCloud || len(h.pusher.list()) != 0 {
		t.Fatal("another topic closed the activity")
	}
	post.RootId = "topic"
	h.p.MessageHasBeenUpdated(nil, post, post)
	h.settle()
	if h.stored().Content.State != actDone || h.stored().Ended {
		t.Fatal("completion not recorded while app was in charge")
	}
	h.driver(driverServer, &b)
	h.settle()
	if h.stored().Content.State != actDone || !h.stored().Ended {
		t.Fatal("background update resurrected completed task")
	}
}

func TestLiveIdleCloudWrongGeneration(t *testing.T) {
	for _, kind := range []string{"site", "started", "more", "active", "options", "front", "protected"} {
		t.Run(kind, func(t *testing.T) {
			h, b := liveCloudFixture(t, "different")
			b.LockDetails = true
			b.State, b.Stopped = actDone, b.Started+4
			b.Message = "old answer"
			h.register(driverApp, &b)
			b.State, b.Stopped = actCloud, 0
			b.LockDetails = false
			b.Message = ""
			switch kind {
			case "site":
				b.Site = "another.com"
			case "started":
				b.Started += 5
			case "more":
				b.More = 1
			case "active":
				h.p.updateRoute(personID, b.Site, func(r *cloudRoute) bool {
					r.setState(routeCloud, "cloud:standard", h.p.clock().UnixMilli())
					r.Tasks = []routeTask{{Bot: botID, Task: "la", LastCommandAt: h.p.clock().UnixMilli()}}
					return true
				})
			case "front":
				b.Task = botID + "/new"
			case "protected":
				h.p.kvSet(handOverTaskKey(personID, botID, "la"), nil, []byte("wait-still-active"), time.Hour)
			}
			h.driver(driverServer, &b)
			if kind == "options" {
				h.driver(driverServer, &b)
				post := &model.Post{Id: model.NewId(), UserId: botID, ChannelId: channelID, RootId: "topic", Message: "late private reply"}
				h.p.MessageHasBeenPosted(nil, post)
			}
			h.settle()
			d := h.stored()
			if d.Content.LockDetails || d.Content.Message != "" {
				t.Fatal("exposed fields from the old view")
			}
			if kind == "options" {
				if !d.Ended || len(h.pusher.list()) == 0 {
					t.Fatal("did not end")
				}
				_, sent := h.pusher.list()[0].decode(t)
				if sent.LockDetails || sent.Message != "" || sent.Site != "" || sent.Title != "" {
					t.Fatal("private detail in push")
				}
			} else if d.Ended || d.Content.State != actCloud {
				t.Fatal("new activity ended by old done")
			}
		})
	}
}
func TestLiveIdleCloudDropCachedAnswerAndProgress(t *testing.T) {
	h, b := liveCloudFixture(t, "different")
	h.register(driverApp, &b)
	h.p.updateLive(personID, func(d liveDevices) bool {
		x := d[liveDevice]
		x.Progress = 100
		x.AnswerAt = 95
		x.Answer = "private A"
		return true
	})
	b.Task = botID + "/topic-b"
	h.driver(driverApp, &b)
	if d := h.stored(); d.Answer != "" || d.Progress != 0 || d.AnswerAt != 0 {
		t.Fatal("driver retained another task's progress")
	}
	post := &model.Post{Id: model.NewId(), UserId: botID, ChannelId: channelID, RootId: "unrelated", Message: "private topic"}
	h.p.MessageHasBeenPosted(nil, post)
	h.settle()
	if h.stored().Answer != "" {
		t.Fatal("accepted unverified topic")
	}
	h.p.updateLive(personID, func(d liveDevices) bool {
		x := d[liveDevice]
		x.Progress = 100
		x.AnswerAt = 95
		x.Answer = "private B"
		return true
	})
	h.command("open", nav("example.com"))
	h.settle()
	if d := h.stored(); d.Answer != "" || d.Progress != 0 || d.AnswerAt != 0 {
		t.Fatal("command retained another task's progress")
	}
}

func TestLiveIdleCloudDoesNotAcceptOlderRegister(t *testing.T) {
	h, b := liveCloudFixture(t, "idle_end")
	old := b
	b.Task = botID + "/unrelated"
	h.register(driverApp, &b)
	arg := map[string]any{"driver": driverServer, "content": b, "seq": 20}
	body, _ := json.Marshal(arg)
	if w := do(h.p, personID, "POST", "/v2/live-activities/"+liveDevice+"/driver", string(body)); w.Code != 200 {
		t.Fatal(w.Code)
	}
	arg["device_id"], arg["activity_id"], arg["token"], arg["environment"], arg["bundle_id"] = liveDevice, h.stored().ActivityID, liveToken, "sandbox", "org.relaychat.Relay"
	arg["seq"], arg["content"] = 10, old
	body, _ = json.Marshal(arg)
	if w := do(h.p, personID, "POST", "/v2/live-activities", string(body)); w.Code != 200 {
		t.Fatal(w.Code)
	}
	h.settle()
	if d := h.stored(); d.Ended || d.Content.Task != b.Task || d.DriverSeq != 20 || len(h.pusher.list()) != 0 {
		t.Fatal("stale registration took over a newer task")
	}
}

type delayedActivityPusher struct {
	*fakePusher
	sent, release chan struct{}
}

func (d *delayedActivityPusher) push(p livePush) (int, string, error) {
	close(d.sent)
	<-d.release
	return d.fakePusher.push(p)
}

func TestLiveIdleCloudSlowReplyCannotRetireAnotherTask(t *testing.T) {
	h, b := liveCloudFixture(t, "idle_end")
	d := &delayedActivityPusher{h.pusher, make(chan struct{}), make(chan struct{})}
	h.p.live.pusher = d
	h.register(driverServer, &b)
	select {
	case <-d.sent:
	case <-time.After(time.Second):
		close(d.release)
		t.Fatal("no end")
	}
	b.Task = botID + "/next"
	h.driver(driverApp, &b)
	close(d.release)
	h.settle()
	if x := h.stored(); x.Ended || x.Content.Task != b.Task {
		t.Fatal("late push overwrote a newer view")
	}
}

func TestLiveIdleCloudLateGoneKeepsNewTokenTimer(t *testing.T) {
	h, b := liveCloudFixture(t, "idle_end")
	d := &delayedActivityPusher{h.pusher, make(chan struct{}), make(chan struct{})}
	h.pusher.status[liveToken] = http.StatusGone
	h.p.live.pusher = d
	h.p.live.doneWait = 150 * time.Millisecond
	h.register(driverServer, &b)
	select {
	case <-d.sent:
	case <-time.After(time.Second):
		close(d.release)
		t.Fatal("no end")
	}
	b.Task = botID + "/next"
	h.p.live.pusher = h.pusher
	newToken := strings.Repeat("cd", 32)
	arg := map[string]any{"device_id": liveDevice, "activity_id": "22223333-0000-1111-2222-333344445555", "token": newToken, "environment": "sandbox", "bundle_id": "org.relaychat.Relay", "driver": driverServer, "content": b}
	body, _ := json.Marshal(arg)
	if w := do(h.p, personID, "POST", "/v2/live-activities", string(body)); w.Code != 200 {
		close(d.release)
		t.Fatal(w.Code)
	}
	_, err := h.p.updateLive(personID, func(devices liveDevices) bool {
		x := devices[liveDevice]
		x.Content.State = actDone
		x.Pending = liveDone
		return true
	})
	if err != nil {
		close(d.release)
		t.Fatal(err)
	}
	h.p.liveSchedule(personID, liveDevice, liveDone)
	close(d.release)
	h.settle()
	if x := h.stored(); x == nil || x.Token != newToken || !x.Ended || len(h.pusher.list()) != 2 {
		t.Fatal("late APNs error cancelled new activity")
	}
}
