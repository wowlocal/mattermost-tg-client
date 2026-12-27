package main

import (
	"encoding/json"
	"net/http"
	"testing"
)

func phoneBody(id, action string, args map[string]any) string {
	b, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": action,
		"args": args, "timeout_ms": 5000})
	return string(b)
}

// Phone control (phone.go): every phone_* action needs the phone feature in the device's ack; an older Relay is
// refused the claim and the command ends unsupported; a device with it claims and runs the command.
func TestPhoneActionsNeedThePhoneFeature(t *testing.T) {
	for _, a := range phoneActions {
		if !validAction(a) {
			t.Fatalf("%s is not a valid action name", a)
		}
		if featureFor[a] != featurePhone {
			t.Fatalf("%s: featureFor = %q, want %q", a, featureFor[a], featurePhone)
		}
		if !lacksFeature(a, nil) || !lacksFeature(a, []string{"tasks", "app_control"}) {
			t.Fatalf("%s: a device without phone must be refused", a)
		}
		if lacksFeature(a, []string{featurePhone}) {
			t.Fatalf("%s: a device with phone must be allowed", a)
		}
		if !isPhoneAction(a) {
			t.Fatalf("isPhoneAction(%q) = false", a)
		}
	}
	if lacksFeature("open", nil) || lacksFeature("hand_over", nil) {
		t.Fatal("page actions need no phone feature")
	}
	if isPhoneAction("open") {
		t.Fatal("open is not a phone action")
	}
}

func TestPhoneCommandOlderDeviceRefusedCapableDeviceRuns(t *testing.T) {
	p := newV2(onlineAPI())
	id := "pppppppp-aaaa-4bbb-8ccc-000000000001"
	w := decode(do(p, botID, "POST", "/v2/commands?wait=0", phoneBody(id, "phone_snapshot", map[string]any{})))
	if w.code != 202 && w.code != 200 {
		t.Fatalf("create: %d %s", w.code, w.raw)
	}
	if a := ackWith(p, id, deviceA, `["tasks","tap_at"]`); a.code != 409 || a.str("error") != "unsupported" {
		t.Fatalf("old device ack: %d %s", a.code, a.raw)
	}
	rec, _, _ := p.readCommand(id)
	if len(rec.RefusedDevices) == 0 || rec.RefusedDevices[0] != deviceA {
		t.Fatalf("refused devices: %+v", rec.RefusedDevices)
	}
	if a := ackWith(p, id, deviceB, `["tasks","phone"]`); a.code != 200 {
		t.Fatalf("capable ack: %d %s", a.code, a.raw)
	}
	if code := result(p, id, deviceB, `{"ok":true,"outcome":"looked at the screen","observation":"APP: Clock (com.google.android.deskclock)"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	v := get(p, botID, id, "0")
	if v.code != 200 || v.str("state") != stateDone {
		t.Fatalf("view: %s", v.raw)
	}
	res, _ := v.body["result"].(map[string]any)
	if res["observation"] != "APP: Clock (com.google.android.deskclock)" {
		t.Fatalf("observation not passed through: %s", v.raw)
	}
}

// A phone hand-over (phone_hand_over, ok) stores the hand-over record like the browser's, so the bot's watcher and
// the Done on the notification work; a refused one starts nothing.
func TestPhoneHandOverResultStartsAHandOver(t *testing.T) {
	p := newV2(onlineAPI())
	id := "pppppppp-aaaa-4bbb-8ccc-000000000002"
	if w := decode(do(p, botID, "POST", "/v2/commands?wait=0", phoneBody(id, "phone_hand_over", map[string]any{"reason": "вход"}))); w.code != 202 && w.code != 200 {
		t.Fatalf("create: %d %s", w.code, w.raw)
	}
	if a := ackWith(p, id, deviceB, `["tasks","phone"]`); a.code != 200 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	if code := result(p, id, deviceB, `{"ok":true,"outcome":"handed the phone to the person","handover_id":"`+id+`","handover_kind":"hand_over"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	h, _, err := p.readHandOver(id)
	if err != nil || h == nil {
		t.Fatalf("hand-over not stored: %v", err)
	}
	if h.Kind != kindHandOver || h.State != handOverActive || h.Bot != botID || h.Task != "" {
		t.Fatalf("hand-over record = %+v", h)
	}
	// The bot's watcher sees it active; the person's Done ends it.
	hv := decode(do(p, botID, "GET", "/v2/handovers/"+id+"?wait=0", ""))
	if hv.code != http.StatusAccepted {
		t.Fatalf("watcher: %d %s", hv.code, hv.raw)
	}
	done := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", `{"state":"done","kind":"hand_over","bot_user_id":"`+botID+`","channel_id":"`+channelID+`"}`))
	if done.code != http.StatusOK && done.code != http.StatusNoContent {
		t.Fatalf("end: %d %s", done.code, done.raw)
	}
	if h2, _, _ := p.readHandOver(id); h2 == nil || h2.State != "done" {
		t.Fatalf("hand-over after Done: %+v", h2)
	}

	// A refused phone_hand_over starts none.
	id2 := "pppppppp-aaaa-4bbb-8ccc-000000000003"
	if w := decode(do(p, botID, "POST", "/v2/commands?wait=0", phoneBody(id2, "phone_hand_over", map[string]any{}))); w.code != 202 && w.code != 200 {
		t.Fatalf("create: %d %s", w.code, w.raw)
	}
	if a := ackWith(p, id2, deviceB, `["tasks","phone"]`); a.code != 200 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	if code := result(p, id2, deviceB, `{"ok":false,"error":"accessibility_off","handover_id":"`+id2+`"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	if h3, _, _ := p.readHandOver(id2); h3 != nil {
		t.Fatalf("refused hand-over stored: %+v", h3)
	}
}
