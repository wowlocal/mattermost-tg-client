package main

import (
	"encoding/json"
	"sync"
	"testing"
	"time"
)

// Device routing (routing.go): the phone the person holds gets the command, a device that claims and stalls gives it
// back, and nothing that a device answered is lost.

const (
	phoneDevice = "ios-phone-aaaaaaaa"
	macDevice   = "ios-mac-bbbbbbbb"
	ipadDevice  = "ios-ipad-cccccccc"
)

func newRouting() (*Plugin, *fakeAPI) {
	api := onlineAPI()
	p := newV2(api)
	p.maxWait = 3 * time.Second
	p.ackWait = 2 * time.Second
	p.preferD = 400 * time.Millisecond
	p.stallD = 300 * time.Millisecond
	p.progressD = 200 * time.Millisecond
	return p, api
}

func presence(t *testing.T, p *Plugin, device string, active *bool) {
	t.Helper()
	body := map[string]any{"device_id": device}
	if active != nil {
		body["active"] = *active
	}
	b, _ := json.Marshal(body)
	if v := decode(do(p, personID, "POST", "/v2/presence", string(b))); v.code != 200 {
		t.Fatalf("presence: %d %s", v.code, v.raw)
	}
}

func ackFeatures(p *Plugin, id, device string, features ...string) *responseView {
	b, _ := json.Marshal(map[string]any{"device_id": device, "contract_version": 2, "features": features})
	return decode(do(p, personID, "POST", "/v2/commands/"+id+"/ack", string(b)))
}

func send(t *testing.T, p *Plugin, id, action, task string, timeoutMS int) {
	t.Helper()
	b, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": action,
		"args": map[string]any{"url": "https://example.com"}, "timeout_ms": timeoutMS, "task": task})
	if v := decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b))); v.code != 202 {
		t.Fatalf("send %s: %d %s", action, v.code, v.raw)
	}
}

func commandEvents(api *fakeAPI) int {
	n := 0
	for _, e := range api.eventNames() {
		if e == "command>"+personID {
			n++
		}
	}
	return n
}

func routesOf(p *Plugin) *deviceRoutes {
	d, _ := p.readRoutes(personID)
	return d
}

func falsePtr() *bool { f := false; return &f }
func truePtr() *bool  { v := true; return &v }

// devicesSeen: presence from released apps (no active flag), in this order.
func devicesSeen(t *testing.T, p *Plugin, devices ...string) {
	t.Helper()
	for _, d := range devices {
		presence(t, p, d, nil)
		time.Sleep(3 * time.Millisecond)
	}
}

// The production case: the Mac's copy claims an open and never runs it (it asks on a screen nobody looks at). After
// the stall window it is published again, the Mac may not take it back, the phone claims and answers, and the bot
// gets the phone's answer well before the 90 s deadline.
func TestRoutingStalledClaimIsReleasedToThePhone(t *testing.T) {
	p, api := newRouting()
	devicesSeen(t, p, phoneDevice, macDevice) // the Mac's WebSocket said hello last
	id := "rrrrrrrr-0001-4bbb-8ccc-000000000001"
	send(t, p, id, "open", "", 8000)
	if a := ack(p, id, macDevice); a.code != 200 {
		t.Fatalf("mac ack: %d %s", a.code, a.raw)
	}
	// The phone's ack came second: refused routed_elsewhere, so it forgets the id and takes it when it comes again.
	if a := ack(p, id, phoneDevice); a.code != 409 || a.str("error") != "routed_elsewhere" {
		t.Fatalf("phone ack: %d %s", a.code, a.raw)
	}
	time.Sleep(150 * time.Millisecond)
	if v := get(p, botID, id, "0"); v.str("state") != stateClaimed {
		t.Fatalf("released before the stall window: %s", v.raw)
	}
	time.Sleep(200 * time.Millisecond)
	v := get(p, botID, id, "0")
	if v.code != 202 || v.str("state") != stateSent || v.body["claimed"] != false {
		t.Fatalf("not released: %d %s", v.code, v.raw)
	}
	if n := commandEvents(api); n != 2 {
		t.Fatalf("published %d times, want 2", n)
	}
	api.mu.Lock()
	again := api.payloads[len(api.payloads)-1]
	api.mu.Unlock()
	if again["id"] != id || again["action"] != "open" || again["args"] == nil {
		t.Fatalf("published again: %v", again)
	}
	if a := ack(p, id, macDevice); a.code != 409 {
		t.Fatalf("the mac took it back: %d %s", a.code, a.raw)
	}
	if a := ack(p, id, phoneDevice); a.code != 200 {
		t.Fatalf("phone ack after the release: %d %s", a.code, a.raw)
	}
	if code := result(p, id, phoneDevice, `{"ok":true,"url":"https://example.com"}`); code != 204 {
		t.Fatalf("phone result: %d", code)
	}
	if v := get(p, botID, id, "0"); v.code != 200 || v.str("state") != stateDone {
		t.Fatalf("done: %d %s", v.code, v.raw)
	}
	d := routesOf(p)
	if mac := d.device(macDevice); mac == nil || mac.Stalled == 0 {
		t.Fatalf("the mac is not marked stalled: %+v", d)
	}
	if d.holder(botID, "", p.clock().UnixMilli()) != phoneDevice {
		t.Fatalf("the phone does not hold the page: %+v", d.Pages)
	}
}

// After a stall the next command goes to the phone first even when the Mac acks first; a device that answers a page
// command loses its stall mark.
func TestRoutingStalledDeviceRanksLast(t *testing.T) {
	p, _ := newRouting()
	p.routeMarkStalled(personID, macDevice)
	presence(t, p, phoneDevice, nil)
	id := "rrrrrrrr-0002-4bbb-8ccc-000000000002"
	send(t, p, id, "open", "", 8000)
	var wg sync.WaitGroup
	var mac *responseView
	wg.Add(1)
	go func() {
		defer wg.Done()
		mac = ack(p, id, macDevice) // first, but held for the phone
	}()
	time.Sleep(100 * time.Millisecond)
	if a := ack(p, id, phoneDevice); a.code != 200 {
		t.Fatalf("phone: %d %s", a.code, a.raw)
	}
	wg.Wait()
	if mac.code != 409 || mac.str("error") != "routed_elsewhere" {
		t.Fatalf("mac: %d %s", mac.code, mac.raw)
	}
	// The person uses the Mac after all: once it answers a page command its mark goes.
	id2 := "rrrrrrrr-0002-4bbb-8ccc-000000000003"
	send(t, p, id2, "open", "mac-task", 8000)
	started := time.Now()
	if a := ack(p, id2, macDevice); a.code != 200 {
		t.Fatalf("mac alone: %d %s", a.code, a.raw)
	}
	if took := time.Since(started); took < 300*time.Millisecond {
		t.Fatalf("the stalled mac was not held behind the phone (%v)", took)
	}
	if code := result(p, id2, macDevice, `{"ok":true}`); code != 204 {
		t.Fatalf("mac result: %d", code)
	}
	if mac := routesOf(p).device(macDevice); mac == nil || mac.Stalled != 0 {
		t.Fatalf("stall mark kept: %+v", mac)
	}
}

// The device last in use is preferred: another device's ack waits for it, and claims itself once the preference
// window ends without it.
func TestRoutingPreferenceWindow(t *testing.T) {
	p, _ := newRouting()
	presence(t, p, phoneDevice, truePtr()) // the phone came to the front
	presence(t, p, macDevice, nil)         // the Mac's hello came later: seen, not proof of use
	presence(t, p, macDevice, falsePtr())
	id := "rrrrrrrr-0003-4bbb-8ccc-000000000001"
	send(t, p, id, "snapshot", "", 5000)
	started := time.Now()
	a := ack(p, id, macDevice) // the phone never acks (in the background)
	took := time.Since(started)
	if a.code != 200 {
		t.Fatalf("mac after the window: %d %s", a.code, a.raw)
	}
	if took < 350*time.Millisecond || took > 900*time.Millisecond {
		t.Fatalf("mac claimed after %v, want the 400 ms preference window", took)
	}
	// The preferred device claims at once.
	id2 := "rrrrrrrr-0003-4bbb-8ccc-000000000002"
	send(t, p, id2, "snapshot", "", 5000)
	started = time.Now()
	if a := ack(p, id2, phoneDevice); a.code != 200 || time.Since(started) > 200*time.Millisecond {
		t.Fatalf("phone: %d after %v", a.code, time.Since(started))
	}
	// A loser of a command that is never released keeps the old answer.
	if a := ack(p, id2, macDevice); a.code != 409 || a.str("error") != "claimed_by_other_device" {
		t.Fatalf("mac: %d %s", a.code, a.raw)
	}
}

// The task's page holder is preferred over the device last in use: page commands follow the page.
func TestRoutingPageHolderFirst(t *testing.T) {
	p, _ := newRouting()
	id := "rrrrrrrr-0004-4bbb-8ccc-000000000001"
	send(t, p, id, "open", "shop", 8000)
	ack(p, id, ipadDevice)
	if code := result(p, id, ipadDevice, `{"ok":true}`); code != 204 {
		t.Fatalf("ipad result: %d", code)
	}
	time.Sleep(3 * time.Millisecond)
	presence(t, p, phoneDevice, truePtr()) // the phone is the device last in use
	id2 := "rrrrrrrr-0004-4bbb-8ccc-000000000002"
	send(t, p, id2, "click", "shop", 8000)
	var wg sync.WaitGroup
	var phone *responseView
	wg.Add(1)
	go func() {
		defer wg.Done()
		phone = ack(p, id2, phoneDevice)
	}()
	time.Sleep(100 * time.Millisecond)
	if a := ack(p, id2, ipadDevice); a.code != 200 {
		t.Fatalf("ipad: %d %s", a.code, a.raw)
	}
	wg.Wait()
	if phone.code != 409 {
		t.Fatalf("phone: %d %s", phone.code, phone.raw)
	}
	// Another task has no holder: the phone, last in use, claims at once.
	id3 := "rrrrrrrr-0004-4bbb-8ccc-000000000003"
	send(t, p, id3, "open", "news", 8000)
	started := time.Now()
	if a := ack(p, id3, phoneDevice); a.code != 200 || time.Since(started) > 200*time.Millisecond {
		t.Fatalf("phone on another task: %d after %v", a.code, time.Since(started))
	}
}

// The page holder is the right device even when slow: its open is never released. Nor is a command that is not an
// open or navigate (only the page holder can run it).
func TestRoutingNoReleaseForHolderOrPageCommands(t *testing.T) {
	p, api := newRouting()
	id := "rrrrrrrr-0005-4bbb-8ccc-000000000001"
	send(t, p, id, "open", "", 8000)
	ack(p, id, phoneDevice)
	result(p, id, phoneDevice, `{"ok":true}`)
	id2 := "rrrrrrrr-0005-4bbb-8ccc-000000000002"
	send(t, p, id2, "open", "", 8000)
	ack(p, id2, phoneDevice)
	id3 := "rrrrrrrr-0005-4bbb-8ccc-000000000003"
	send(t, p, id3, "click", "", 8000)
	ack(p, id3, phoneDevice)
	before := commandEvents(api)
	time.Sleep(450 * time.Millisecond)
	for _, cid := range []string{id2, id3} {
		if v := get(p, botID, cid, "0"); v.str("state") != stateClaimed {
			t.Fatalf("%s released: %s", cid, v.raw)
		}
	}
	if n := commandEvents(api); n != before {
		t.Fatalf("published again: %d → %d", before, n)
	}
}

// A device that reports progress is released sooner when silent, and never once it said it asks the person.
func TestRoutingProgress(t *testing.T) {
	p, _ := newRouting()
	p.stallD = 2 * time.Second
	devicesSeen(t, p, phoneDevice, macDevice)
	id := "rrrrrrrr-0006-4bbb-8ccc-000000000001"
	send(t, p, id, "open", "", 8000)
	ackFeatures(p, id, macDevice, "progress")
	time.Sleep(250 * time.Millisecond)
	if v := get(p, botID, id, "0"); v.str("state") != stateSent {
		t.Fatalf("silent progress device not released in its 200 ms window: %s", v.raw)
	}
	id2 := "rrrrrrrr-0006-4bbb-8ccc-000000000002"
	send(t, p, id2, "open", "t2", 8000)
	ackFeatures(p, id2, phoneDevice, "progress")
	if v := decode(do(p, personID, "POST", "/v2/commands/"+id2+"/progress", `{"device_id":"`+phoneDevice+`","phase":"consent"}`)); v.code != 200 {
		t.Fatalf("progress: %d %s", v.code, v.raw)
	}
	if v := decode(do(p, personID, "POST", "/v2/commands/"+id2+"/progress", `{"device_id":"`+macDevice+`","phase":"running"}`)); v.code != 409 {
		t.Fatalf("progress from another device: %d %s", v.code, v.raw)
	}
	if v := decode(do(p, personID, "POST", "/v2/commands/"+id2+"/progress", `{"device_id":"`+phoneDevice+`","phase":"bogus"}`)); v.code != 400 {
		t.Fatalf("bad phase: %d %s", v.code, v.raw)
	}
	time.Sleep(400 * time.Millisecond)
	if v := get(p, botID, id2, "0"); v.str("state") != stateClaimed {
		t.Fatalf("released while asking the person: %s", v.raw)
	}
	// Asking for longer than the consent window: released after all (a card on a screen nobody watches).
	p.consentD = 300 * time.Millisecond
	time.Sleep(50 * time.Millisecond)
	if v := get(p, botID, id2, "0"); v.str("state") != stateSent {
		t.Fatalf("not released after the consent window: %s", v.raw)
	}
	// It said it runs it after all: it takes it back, and is never released again.
	if v := decode(do(p, personID, "POST", "/v2/commands/"+id2+"/progress", `{"device_id":"`+phoneDevice+`","phase":"running"}`)); v.code != 200 {
		t.Fatalf("progress after the release: %d %s", v.code, v.raw)
	}
	time.Sleep(400 * time.Millisecond)
	if v := get(p, botID, id2, "0"); v.str("state") != stateClaimed {
		t.Fatalf("running device released: %s", v.raw)
	}
}

// A released device that answers after all: its answer counts when nobody else answered first, and the released
// command waits for its deadline instead of expiring no_ack.
func TestRoutingReleasedDeviceAnswerCounts(t *testing.T) {
	p, _ := newRouting()
	devicesSeen(t, p, phoneDevice, macDevice)
	id := "rrrrrrrr-0007-4bbb-8ccc-000000000001"
	send(t, p, id, "open", "", 8000)
	p.ackWait = 300 * time.Millisecond
	ack(p, id, macDevice)
	time.Sleep(350 * time.Millisecond)
	get(p, botID, id, "0") // released
	time.Sleep(400 * time.Millisecond)
	if v := get(p, botID, id, "0"); v.str("state") != stateSent {
		t.Fatalf("a released command expired at its ack window: %s", v.raw)
	}
	p.ackWait = 2 * time.Second
	if code := result(p, id, macDevice, `{"ok":true,"late":1}`); code != 204 {
		t.Fatalf("released device's answer: %d", code)
	}
	v := get(p, botID, id, "0")
	if v.code != 200 || v.str("state") != stateDone {
		t.Fatalf("done: %d %s", v.code, v.raw)
	}
	if res, _ := v.body["result"].(map[string]any); res["late"] != float64(1) {
		t.Fatalf("result: %s", v.raw)
	}

	// Once another device claimed it after the release, that device runs it: the released device's answer is refused
	// (one answer per command, from the device the bot now drives), and its stall mark goes (it is there).
	time.Sleep(3 * time.Millisecond)
	presence(t, p, phoneDevice, truePtr()) // the phone is used more recently than the Mac's answer
	id2 := "rrrrrrrr-0007-4bbb-8ccc-000000000002"
	send(t, p, id2, "open", "t2", 8000)
	ack(p, id2, macDevice)
	time.Sleep(350 * time.Millisecond)
	get(p, botID, id2, "0")
	if a := ack(p, id2, phoneDevice); a.code != 200 {
		t.Fatalf("phone: %d %s", a.code, a.raw)
	}
	if mac := routesOf(p).device(macDevice); mac == nil || mac.Stalled == 0 {
		t.Fatalf("mac not marked: %+v", mac)
	}
	if code := result(p, id2, macDevice, `{"ok":true,"from":"mac"}`); code != 409 {
		t.Fatalf("mac took a live claim: %d", code)
	}
	if mac := routesOf(p).device(macDevice); mac == nil || mac.Stalled != 0 {
		t.Fatalf("mac's mark kept after it answered: %+v", mac)
	}
	if code := result(p, id2, phoneDevice, `{"ok":true,"from":"phone"}`); code != 204 {
		t.Fatalf("phone: %d", code)
	}
}

// The review's case: phone and iPad, the person reads the permission card on the phone for longer than the stall
// window. The phone is the device last used, so its open is not released and the iPad never takes it.
func TestRoutingSlowPhoneKeepsItsOpen(t *testing.T) {
	p, api := newRouting()
	devicesSeen(t, p, ipadDevice)
	presence(t, p, phoneDevice, truePtr())
	id := "rrrrrrrr-0009-4bbb-8ccc-000000000001"
	send(t, p, id, "open", "", 8000)
	if a := ack(p, id, phoneDevice); a.code != 200 {
		t.Fatalf("phone: %d %s", a.code, a.raw)
	}
	if a := ack(p, id, ipadDevice); a.code != 409 {
		t.Fatalf("ipad: %d %s", a.code, a.raw)
	}
	time.Sleep(450 * time.Millisecond)
	if v := get(p, botID, id, "0"); v.str("state") != stateClaimed || commandEvents(api) != 1 {
		t.Fatalf("the phone's open was released: %s", v.raw)
	}
	if code := result(p, id, phoneDevice, `{"ok":true}`); code != 204 {
		t.Fatalf("phone: %d", code)
	}
	// One device only: nothing to release to.
	p2, api2 := newRouting()
	devicesSeen(t, p2, phoneDevice)
	id2 := "rrrrrrrr-0009-4bbb-8ccc-000000000002"
	send(t, p2, id2, "open", "", 8000)
	ack(p2, id2, phoneDevice)
	time.Sleep(450 * time.Millisecond)
	if v := get(p2, botID, id2, "0"); v.str("state") != stateClaimed || commandEvents(api2) != 1 {
		t.Fatalf("a single device's open was released: %s", v.raw)
	}
}

// A cancel past the stall window asks the running device to stop; it does not release the command first and tell
// the bot it never ran.
func TestRoutingCancelDoesNotRelease(t *testing.T) {
	p, _ := newRouting()
	devicesSeen(t, p, phoneDevice, macDevice)
	id := "rrrrrrrr-0010-4bbb-8ccc-000000000001"
	send(t, p, id, "open", "", 8000)
	ack(p, id, macDevice)
	time.Sleep(350 * time.Millisecond)
	v := decode(do(p, botID, "POST", "/v2/commands/"+id+"/cancel", ""))
	if v.str("outcome") != "cancel_requested_running" {
		t.Fatalf("cancel: %s", v.raw)
	}
	if code := result(p, id, macDevice, `{"ok":false,"error":"cancelled"}`); code != 204 {
		t.Fatalf("mac's answer: %d", code)
	}
}

// Releases are bounded and end at the deadline: two stalling devices, then nobody; the bot hears timeout.
func TestRoutingReleaseBounds(t *testing.T) {
	p, api := newRouting()
	p.maxWait = 10 * time.Second
	devicesSeen(t, p, phoneDevice, macDevice, ipadDevice)
	id := "rrrrrrrr-0008-4bbb-8ccc-000000000001"
	send(t, p, id, "open", "", 7000)
	ack(p, id, macDevice)
	time.Sleep(350 * time.Millisecond)
	get(p, botID, id, "0")
	if a := ack(p, id, ipadDevice); a.code != 200 {
		t.Fatalf("ipad: %d %s", a.code, a.raw)
	}
	time.Sleep(350 * time.Millisecond)
	get(p, botID, id, "0")
	if a := ack(p, id, macDevice); a.code != 409 {
		t.Fatalf("mac again: %d", a.code)
	}
	if a := ack(p, id, ipadDevice); a.code != 409 {
		t.Fatalf("ipad again: %d", a.code)
	}
	v := get(p, botID, id, "10")
	if v.code != 200 || v.str("state") != stateExpired || v.str("reason") != reasonTimeout {
		t.Fatalf("end: %d %s", v.code, v.raw)
	}
	if n := commandEvents(api); n != 3 {
		t.Fatalf("published %d times, want 3", n)
	}
	// No release when less than minReoffer is left before the deadline.
	id2 := "rrrrrrrr-0008-4bbb-8ccc-000000000002"
	send(t, p, id2, "open", "t2", 3000)
	ack(p, id2, macDevice)
	time.Sleep(400 * time.Millisecond)
	if v := get(p, botID, id2, "0"); v.str("state") != stateClaimed {
		t.Fatalf("released too close to the deadline: %s", v.raw)
	}
}

// Presence that says the app is not in front keeps the device seen but not active.
func TestRoutingPresenceActive(t *testing.T) {
	p, _ := newRouting()
	presence(t, p, macDevice, falsePtr())
	presence(t, p, "ios-unknown", nil) // not a device id the routing keeps
	d := routesOf(p)
	if mac := d.device(macDevice); mac == nil || mac.Seen == 0 || mac.Active != 0 {
		t.Fatalf("mac: %+v", d)
	}
	if len(d.Devices) != 1 {
		t.Fatalf("devices: %+v", d.Devices)
	}
}

// A device not seen for days draws nothing: the ack of the device in hand is not held for it.
func TestRoutingIdleDeviceIgnored(t *testing.T) {
	p, _ := newRouting()
	old := time.Now().Add(-4 * 24 * time.Hour).UnixMilli()
	p.updateRoutes(personID, func(d *deviceRoutes) bool {
		dev := d.ensure(ipadDevice)
		dev.Seen, dev.Active = old, old
		return true
	})
	id := "rrrrrrrr-0011-4bbb-8ccc-000000000001"
	send(t, p, id, "snapshot", "", 5000)
	started := time.Now()
	if a := ack(p, id, phoneDevice); a.code != 200 || time.Since(started) > 200*time.Millisecond {
		t.Fatalf("phone held for an idle device: %d after %v", a.code, time.Since(started))
	}
}
