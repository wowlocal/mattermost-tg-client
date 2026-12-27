package main

import (
	"encoding/json"
	"strings"
	"testing"
)

func choicePrompt(t *testing.T, advertised, acknowledged bool) (*Plugin, int64) {
	t.Helper()
	_, p, _ := cloudFirstSetup(t)
	if advertised {
		p.storePhoneReport(personID, deviceA, nil, nil, []string{featureCloudFirstDevice, featureCloudChoice})
	}
	cloudCmd(p, cid(1), "open", "first", nav("example.com"), 30000)
	e := takeover(t, p, "example.com")
	svcAck(p, cid(1), "cloud:standard", e)
	svcResult(p, cid(1), `{"ok":true,"url":"https://www.example.com/start"}`)
	args := map[string]any{"confirm": map[string]any{"title": "Choose Mint?", "kind": "choose",
		"rows": []any{map[string]any{"label": "Quantity", "value": "1"}}, "effect": "Select one item."}}
	cloudCmd(p, cid(2), "hand_over", "first", args, 30000)
	p.cloud.wg.Wait()
	event := eventFor(recordOf(t, p, cid(2)))
	if (event["cloud_choice"] == true) != advertised {
		t.Fatalf("choice negotiation: %v", event)
	}
	if v := svcAck(p, cid(2), "cloud:standard", e); v.code != 200 {
		t.Fatal(v.raw)
	}
	b, _ := json.Marshal(map[string]any{"ok": true, "handover_id": cid(2), "handover_kind": "hand_over", "cloud_choice": acknowledged, "url": "https://www.example.com/start"})
	if v := svcResult(p, cid(2), string(b)); v.code != 204 {
		t.Fatal(v.raw)
	}
	p.cloud.wg.Wait()
	return p, e
}

func TestChoiceStaysInTheCloud(t *testing.T) {
	for _, state := range []string{"done", "declined"} {
		t.Run(state, func(t *testing.T) {
			p, epoch := choicePrompt(t, true, true)
			r := routeOf(t, p, "example.com")
			item := r.Tasks[0]
			if r.Epoch != epoch || r.State != routeCloud || item.Handover != nil || item.Choice == nil ||
				item.Choice.Message != "Choose Mint?\nQuantity — 1\nSelect one item." {
				t.Fatalf("unexpected choice: %+v", item)
			}
			h := p.activeTaskHandOver(personID, botID, "first")
			if h == nil || !p.choiceCurrent(h) {
				t.Fatalf("not current: %+v", h)
			}
			path := "/v2/handovers/" + cid(2) + "/end"
			if v := decode(do(p, otherID, "POST", path, `{"state":"done"}`)); v.code != 404 {
				t.Fatal("another user approved")
			}
			if v := decode(do(p, personID, "POST", path, `{"state":"done","auto":"agent"}`)); v.code != 409 {
				t.Fatal("automatic approval")
			}
			for i, verb := range []string{"snapshot", "hand_over", "open"} {
				id := cid(10 + i)
				cloudCmd(p, id, verb, "first", nav("example.com"), 5000)
				if got := get(p, botID, id, "0"); got.str("runs_on") != routeCloud || !strings.Contains(got.raw, "person_in_control") {
					t.Fatalf("unblocked %s %s", verb, got.raw)
				}
			}
			if v := decode(do(p, personID, "POST", path, `{"state":"`+state+`"}`)); v.code != 200 || v.str("state") != state {
				t.Fatal(v.raw)
			}
			if v := decode(do(p, personID, "POST", path, `{"state":"done"}`)); v.str("state") != state {
				t.Fatal("second answer won")
			}
			r = routeOf(t, p, "example.com")
			if r.Epoch != epoch || r.State != routeCloud || r.Tasks[0].Choice != nil || p.activeTaskHandOver(personID, botID, "first") != nil {
				t.Fatalf("choice left over %+v", r)
			}
			cloudCmd(p, cid(21), "snapshot", "first", nil, 5000)
			if v := svcAck(p, cid(21), "cloud:standard", epoch); v.code != 200 {
				t.Fatal(v.raw)
			}
		})
	}
}

func TestChoiceWithdrawalAndExpiredPage(t *testing.T) {
	p, e := choicePrompt(t, true, true)
	cloudCmd(p, cid(3), "take_back", "first", nil, 5000)
	h, _, _ := p.readHandOver(cid(2))
	if h.State != "declined" || h.Auto != "agent" || routeOf(t, p, "example.com").Epoch != e {
		t.Fatalf("withdrawal: %+v", h)
	}
	p, e = choicePrompt(t, true, true)
	if v := svcRoute(p, "example.com", e, routePhone, "", tierStandard, ""); v.code != 200 {
		t.Fatal(v.raw)
	}
	h, _, _ = p.readHandOver(cid(2))
	if h.State != "app_lost" {
		t.Fatalf("ended page: %+v", h)
	}
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+cid(2)+"/end", `{"state":"done"}`)); v.str("state") == "done" {
		t.Fatal("late approval")
	}
}

func TestChoiceCompatibility(t *testing.T) {
	for _, versions := range [][2]bool{{false, false}, {true, false}, {false, true}} {
		p, _ := choicePrompt(t, versions[0], versions[1])
		r := routeOf(t, p, "example.com")
		if r.Tasks[0].Choice != nil || r.Tasks[0].Handover == nil {
			t.Fatalf("native handover lost: %+v", r)
		}
	}
	for _, raw := range []string{`{"confirm":{"kind":"choose","title":"a\u202eb"}}`, `{"confirm":{"title":"Sign in","kind":"other"}}`, `{"confirm":{"title":"Pay","kind":"checkout"}}`, `{"confirm":{"title":"ok","kind":"choose"},"done_url":"https://example.com/done"}`, `{"confirm":{"title":"ok","kind":"choose","rows":[{}]}}`} {
		if choiceText(commandArgs(json.RawMessage(raw))) != "" {
			t.Fatalf("accepted %s", raw)
		}
	}
}
