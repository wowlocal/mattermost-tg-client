package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

// Home Screen widget pushes (docs/relay-home-widgets.md D5, review decisions 6 and 7): registrations, the 60 s
// coalescing, the cap, the device that made the change, dead tokens, the feature.

func homePushPlugin(t *testing.T) (*Plugin, *fakeAPI, *hubClock, *fakePusher) {
	t.Helper()
	p, api, clock := hubPlugin(t)
	pusher := &fakePusher{status: map[string]int{}, reason: map[string]string{}}
	p.live.pusher = pusher
	p.homePush.window = 250 * time.Millisecond // long enough for two writes under -race
	t.Cleanup(func() { p.homePushStop() })
	return p, api, clock, pusher
}

func homeToken(c byte) string { return strings.Repeat(string(c), 64) }

func registerHomePush(t *testing.T, p *Plugin, device, token string, keys ...string) *responseView {
	t.Helper()
	b, _ := json.Marshal(map[string]any{"device_id": device, "token": token, "environment": "sandbox",
		"bundle_id": "org.relaychat.Relay", "keys": keys})
	return decode(do(p, personID, http.MethodPost, "/v1/home/push", string(b)))
}

func waitPushes(t *testing.T, pusher *fakePusher, n int) []livePush {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if list := pusher.list(); len(list) >= n {
			time.Sleep(350 * time.Millisecond) // and no more come (longer than the window)
			return pusher.list()
		}
		time.Sleep(5 * time.Millisecond)
	}
	return pusher.list()
}

func TestHomePushRegistrationAndFeature(t *testing.T) {
	p, _, _, pusher := homePushPlugin(t)
	key := botID + ".parcel"
	v := registerHomePush(t, p, deviceA, strings.ToUpper(homeToken('a')), key, key, botID+".todo")
	if v.code != 200 || v.body["push"] != true || fmt.Sprint(v.body["keys"]) != fmt.Sprintf("[%s %s.todo]", key, botID) {
		t.Fatalf("register: %d %s", v.code, v.raw)
	}
	for name, body := range map[string]string{
		"no token":   `{"device_id":"device-aaaaaaaa","environment":"sandbox","bundle_id":"x.y","keys":[]}`,
		"bad env":    `{"device_id":"device-aaaaaaaa","token":"` + homeToken('a') + `","environment":"prod","bundle_id":"x.y"}`,
		"bad key":    `{"device_id":"device-aaaaaaaa","token":"` + homeToken('a') + `","environment":"sandbox","bundle_id":"x.y","keys":["parcel"]}`,
		"bad device": `{"device_id":"x","token":"` + homeToken('a') + `","environment":"sandbox","bundle_id":"x.y"}`,
		"bad bundle": `{"device_id":"device-aaaaaaaa","token":"` + homeToken('a') + `","environment":"sandbox","bundle_id":"a b"}`,
		"not json":   `{`,
	} {
		if r := do(p, personID, http.MethodPost, "/v1/home/push", body); r.Code != 400 {
			t.Errorf("%s: %d", name, r.Code)
		}
	}
	// The same token under another device id replaces it (a reinstall).
	registerHomePush(t, p, deviceB, homeToken('a'), key)
	list := decode(do(p, personID, http.MethodGet, "/v1/home/push", ""))
	devices := list.body["devices"].(map[string]any)
	if len(devices) != 1 || devices[deviceB] == nil || devices[deviceB].(map[string]any)["token"] != "aaaaaaaa…" || strings.Contains(list.raw, homeToken('a')) {
		t.Fatalf("list: %s", list.raw)
	}
	// Someone else sees nothing of it.
	if v := decode(do(p, otherID, http.MethodGet, "/v1/home/push", "")); len(v.body["devices"].(map[string]any)) != 0 {
		t.Fatalf("other: %s", v.raw)
	}
	if v := decode(do(p, personID, http.MethodDelete, "/v1/home/push/"+deviceB, "")); v.body["removed"] != true {
		t.Fatalf("delete: %s", v.raw)
	}
	if v := decode(do(p, personID, http.MethodGet, "/v1/home/push", "")); len(v.body["devices"].(map[string]any)) != 0 {
		t.Fatalf("after delete: %s", v.raw)
	}
	// The feature follows the sender: with the calls plugin's widgets type only.
	cfg := decode(do(p, botID, http.MethodGet, "/v2/config", ""))
	if f := fmt.Sprint(cfg.body["features"]); !strings.Contains(f, "home_widget_push") {
		t.Fatalf("features %s", f)
	}
	pusher.off = true
	cfg = decode(do(p, botID, http.MethodGet, "/v2/config", ""))
	if f := fmt.Sprint(cfg.body["features"]); strings.Contains(f, "home_widget_push") || !strings.Contains(f, "home_widgets") {
		t.Fatalf("features without a sender %s", f)
	}
	// Without the calls plugin (the default PluginHTTP answers 404) there is no widget push either.
	p2, _, _ := hubPlugin(t)
	cfg = decode(do(p2, botID, http.MethodGet, "/v2/config", ""))
	if f := fmt.Sprint(cfg.body["features"]); strings.Contains(f, "home_widget_push") {
		t.Fatalf("features with no calls plugin %s", f)
	}
}

func TestHomePushCoalescesAndSkipsOthers(t *testing.T) {
	p, _, clock, pusher := homePushPlugin(t)
	homePost(p, nil)
	homePost(p, map[string]any{"slug": "todo", "title": "Todo", "template": "list", "fields": map[string]any{"rows": []any{}}, "visual": nil})
	registerHomePush(t, p, deviceA, homeToken('a'), botID+".parcel")
	// Two changes within the window: one push.
	clock.advance(3 * time.Second)
	homePatch(p, "parcel", map[string]any{"fields": map[string]any{"current": 3}})
	homePatch(p, "parcel", map[string]any{"title": "DHL"})
	pushes := waitPushes(t, pusher, 1)
	if len(pushes) != 1 {
		t.Fatalf("%d pushes", len(pushes))
	}
	push := pushes[0]
	if push.PushType != "widgets" || push.Topic != "org.relaychat.Relay.push-type.widgets" || push.Token != homeToken('a') ||
		push.Priority != 10 || push.CollapseID != "relay-home" || string(push.Payload) != `{"aps":{"content-changed":true}}` ||
		push.Environment != "sandbox" || push.Expiration < clock.t.Add(50*time.Minute).Unix() || push.Expiration > clock.t.Add(70*time.Minute).Unix() {
		t.Fatalf("push %+v", push)
	}
	// A card the device does not show: nothing.
	clock.advance(3 * time.Second)
	homePatch(p, "todo", map[string]any{"fields": map[string]any{"rows": []any{map[string]any{"label": "x"}}}})
	if n := len(waitPushes(t, pusher, 2)); n != 1 {
		t.Fatalf("%d pushes for an unplaced card", n)
	}
	// The log on the registration.
	list := decode(do(p, personID, http.MethodGet, "/v1/home/push", ""))
	if !strings.Contains(list.raw, ` 200"`) {
		t.Fatalf("log: %s", list.raw)
	}
}

// The device that scored (or checked a live card) gets no push; the person's other devices do.
func TestHomePushSkipsTheDeviceThatWrote(t *testing.T) {
	p, _, _, pusher := homePushPlugin(t)
	scoreboardPost(p)
	key := botID + ".pickleball"
	registerHomePush(t, p, deviceA, homeToken('a'), key)
	registerHomePush(t, p, deviceB, homeToken('b'), key)
	b, _ := json.Marshal(map[string]any{"ops": []any{op("o1", 0, 1)}, "device_id": deviceA})
	if r := do(p, personID, http.MethodPost, "/v1/home/widgets/"+botID+"/pickleball/action", string(b)); r.Code != 200 {
		t.Fatalf("action: %d %s", r.Code, r.Body.String())
	}
	pushes := waitPushes(t, pusher, 1)
	if len(pushes) != 1 || pushes[0].Token != homeToken('b') {
		t.Fatalf("pushes %+v", pushes)
	}
}

func TestHomePushCapAndDeadTokens(t *testing.T) {
	p, _, clock, pusher := homePushPlugin(t)
	homePost(p, nil)
	registerHomePush(t, p, deviceA, homeToken('a'), botID+".parcel")
	change := func(i int) {
		clock.advance(3 * time.Second)
		if v := homePatch(p, "parcel", map[string]any{"fields": map[string]any{"eta": fmt.Sprint(i)}}); v.code != 200 {
			t.Fatalf("patch %d: %d %s", i, v.code, v.raw)
		}
	}
	for i := range 3 {
		change(i)
		if n := len(waitPushes(t, pusher, i+1)); n != i+1 {
			t.Fatalf("burst %d: %d pushes", i, n)
		}
	}
	// The fourth within 10 min waits for the bucket.
	change(3)
	if n := len(waitPushes(t, pusher, 4)); n != 3 {
		t.Fatalf("over the cap: %d pushes", n)
	}
	p.homePush.mu.Lock()
	pending := p.homePush.timers[liveTimerKey(personID, deviceA)] != nil
	p.homePush.mu.Unlock()
	if !pending {
		t.Fatalf("no push waits for the bucket")
	}
	// Ten minutes on, it goes (the timer's wait is the bucket's; run it now).
	clock.advance(10 * time.Minute)
	p.homePushCancel(personID, deviceA)
	p.homePushFlush(personID, deviceA)
	if n := len(pusher.list()); n != 4 {
		t.Fatalf("after 10 min: %d pushes", n)
	}
	// APNs says the token is dead: the registration goes.
	pusher.mu.Lock()
	pusher.status[homeToken('a')], pusher.reason[homeToken('a')] = http.StatusGone, "Unregistered"
	pusher.mu.Unlock()
	clock.advance(time.Hour)
	change(4)
	waitPushes(t, pusher, 5)
	if v := decode(do(p, personID, http.MethodGet, "/v1/home/push", "")); len(v.body["devices"].(map[string]any)) != 0 {
		t.Fatalf("dead token kept: %s", v.raw)
	}
	for i, reason := range []string{"BadDeviceToken", "DeviceTokenNotForTopic"} {
		registerHomePush(t, p, deviceB, homeToken('b'), botID+".parcel")
		pusher.mu.Lock()
		pusher.status[homeToken('b')], pusher.reason[homeToken('b')] = http.StatusBadRequest, reason
		pusher.mu.Unlock()
		n := len(pusher.list())
		change(5 + i)
		waitPushes(t, pusher, n+1)
		if v := decode(do(p, personID, http.MethodGet, "/v1/home/push", "")); len(v.body["devices"].(map[string]any)) != 0 {
			t.Fatalf("%s kept: %s", reason, v.raw)
		}
	}
}
