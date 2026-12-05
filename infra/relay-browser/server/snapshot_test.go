package main

import (
	"testing"
	"time"
)

// Offscreen snapshots (docs/relay-widget-snapshot.md): each action needs its own device feature. A device whose ack
// lacks it is refused the claim and the command stays for another device; with no capable device it ends
// unsupported (not client_unavailable) after the ack window, so the bot renders on its Mac at once.

func TestSnapshotRefusedByDeviceWithoutFeature(t *testing.T) {
	p := newV2(onlineAPI())
	id := "ssssssss-aaaa-4bbb-8ccc-000000000001"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "widget_snapshot", 5000)))
	if a := ackWith(p, id, deviceA, `["tasks","tap_at"]`); a.code != 409 || a.str("error") != "unsupported" {
		t.Fatalf("old device ack: %d %s", a.code, a.raw)
	}
	// The same device again is refused again, and counted once.
	if a := ackWith(p, id, deviceA, `["tasks"]`); a.code != 409 {
		t.Fatalf("second ack: %d %s", a.code, a.raw)
	}
	rec, _, _ := p.readCommand(id)
	if rec.State != stateSent || len(rec.RefusedDevices) != 1 {
		t.Fatalf("record after refusal: %+v", rec)
	}
	time.Sleep(350 * time.Millisecond)
	v := get(p, botID, id, "0")
	if v.code != 200 || v.str("state") != stateExpired || v.str("error") != "unsupported" || v.str("reason") != reasonUnsupported {
		t.Fatalf("view: %d %s", v.code, v.raw)
	}
}

func TestSnapshotClaimedByCapableDeviceAfterOldOneRefused(t *testing.T) {
	p := newV2(onlineAPI())
	id := "ssssssss-aaaa-4bbb-8ccc-000000000002"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "chat_widget_snapshot", 5000)))
	// An Android device runs app widget snapshots but not chat widgets.
	if a := ackWith(p, id, deviceA, `["widget_snapshot","app_snapshot"]`); a.code != 409 {
		t.Fatalf("android ack: %d %s", a.code, a.raw)
	}
	if a := ackWith(p, id, deviceB, `["widget_snapshot","chat_widget_snapshot","app_snapshot"]`); a.code != 200 {
		t.Fatalf("iphone ack: %d %s", a.code, a.raw)
	}
	if code := result(p, id, deviceB, `{"ok":true,"outcome":"snapshot"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	v := get(p, botID, id, "0")
	if v.code != 200 || v.str("state") != stateDone {
		t.Fatalf("view: %s", v.raw)
	}
}

func TestSnapshotNoDeviceIsStillClientUnavailable(t *testing.T) {
	p := newV2(onlineAPI())
	id := "ssssssss-aaaa-4bbb-8ccc-000000000003"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "app_snapshot", 5000)))
	time.Sleep(350 * time.Millisecond)
	v := get(p, botID, id, "0")
	if v.str("error") != "client_unavailable" {
		t.Fatalf("view: %s", v.raw)
	}
}

func TestOtherActionsNeedNoFeature(t *testing.T) {
	p := newV2(onlineAPI())
	id := "ssssssss-aaaa-4bbb-8ccc-000000000004"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "app_report", 5000)))
	if a := ack(p, id, deviceA); a.code != 200 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	if !lacksFeature("widget_snapshot", nil) || lacksFeature("open", nil) || lacksFeature("app_snapshot", []string{"app_snapshot"}) {
		t.Fatal("lacksFeature")
	}
}

// A v1 client (no features) never runs a snapshot.
func TestSnapshotRefusesV1Client(t *testing.T) {
	p := newV2(onlineAPI())
	id := "ssssssss-aaaa-4bbb-8ccc-000000000005"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command(id, personID, "widget_snapshot", 5000)))
	if w := do(p, personID, "POST", "/v1/commands/"+id+"/ack", ""); w.Code != 404 {
		t.Fatalf("v1 ack: %d", w.Code)
	}
}

// /v2/config lists the plugin's features, so a bot knows before sending that this plugin gates snapshots.
func TestConfigListsSnapshotFeatures(t *testing.T) {
	p := newV2(onlineAPI())
	v := decode(do(p, botID, "GET", "/v2/config", ""))
	features, _ := v.body["features"].([]any)
	found := map[string]bool{}
	for _, f := range features {
		found[f.(string)] = true
	}
	if v.code != 200 || !found["widget_snapshot"] || !found["chat_widget_snapshot"] || !found["app_snapshot"] {
		t.Fatalf("config: %d %s", v.code, v.raw)
	}
}
