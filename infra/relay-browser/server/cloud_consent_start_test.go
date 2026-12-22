package main

import (
	"fmt"
	"sync"
	"testing"
)

func consentClaim(t *testing.T) (*fakeAPI, *Plugin, *fakeService) {
	t.Helper()
	api, p, svc := cloudFirstSetup(t)
	allowBots(t, p)
	cloudCmd(p, cid(1), "open", "first", nav("example.com"), 30000)
	e := lastEvent(api, cid(1))
	if e == nil || e["cloud_first"] != true || !hasFeature(e["features"].([]string), featureConsentStart) {
		t.Fatalf("no consent gate: %v", e)
	}
	if v := ackFeatures(p, cid(1), deviceA, "tasks"); v.code != 200 {
		t.Fatal(v.raw)
	}
	return api, p, svc
}

func consentStart(p *Plugin, actor, id, device string) *responseView {
	return decode(do(p, actor, "POST", "/v2/commands/"+id+"/cloud-start?device_id="+device, ""))
}

func TestCloudConsentStart(t *testing.T) {
	api, p, svc := consentClaim(t)
	if v := consentStart(p, personID, cid(1), deviceA); v.code != 425 || p.botAllowed(personID, botID) {
		t.Fatalf("implicit permission: %d %s", v.code, v.raw)
	}
	allowBots(t, p, botID)
	for _, other := range []struct{ actor, device string }{{botID, deviceA}, {otherID, deviceA}, {personID, deviceB}, {personID, "cloud:standard"}, {personID, ""}} {
		if v := consentStart(p, other.actor, cid(1), other.device); v.code < 400 {
			t.Fatal("accepted a non-owner")
		}
	}
	if svc.last("/v1/committed") != nil {
		t.Fatal("navigated before the claiming device released the command")
	}
	for range 2 {
		if v := consentStart(p, personID, cid(1), deviceA); v.code != 204 {
			t.Fatalf("%d: %s", v.code, v.raw)
		}
	}
	p.cloud.wg.Wait()
	rec := recordOf(t, p, cid(1))
	if rec.State != stateHeld || rec.Device != "" || rec.ConsentDevice != deviceA || rec.Progress != "" || rec.ClientContract != 0 {
		t.Fatalf("bad release: %+v", rec)
	}
	if b := svc.last("/v1/committed"); b == nil || fmt.Sprint(b["fresh"]) != "["+botID+"/first]" || b["cloud_first"] != true {
		t.Fatalf("not fresh: %v", b)
	}
	if v := decode(do(p, personID, "POST", "/v2/commands/"+cid(1)+"/result?device_id="+deviceA, `{"ok":true}`)); v.code != 409 {
		t.Fatalf("late device result %d", v.code)
	}
	epoch := takeover(t, p, "example.com")
	if svc.forwarded(cid(1)) != epoch {
		t.Fatal("original open lost")
	}
	if v := svcAck(p, cid(1), "cloud:standard", epoch); v.code != 200 {
		t.Fatal(v.raw)
	}
	if v := svcResult(p, cid(1), `{"ok":true,"url":"https://www.example.com/start"}`); v.code != 204 {
		t.Fatal(v.raw)
	}
	if v := consentStart(p, personID, cid(1), deviceA); v.code != 204 {
		t.Fatal("retry after result")
	}
	if got := get(p, botID, cid(1), "0"); got.str("runs_on") != routeCloud || api.commandEvents(cid(1)) != 1 {
		t.Fatalf("wrong result or replay: %s", got.raw)
	}
}

func TestCloudConsentStartRefusals(t *testing.T) {
	for _, tc := range []struct {
		name   string
		change func(*commandRecord)
	}{
		{"fallback", func(r *commandRecord) { r.Fallback = true }},
		{"released", func(r *commandRecord) { r.Released = []string{deviceB} }},
		{"running", func(r *commandRecord) { r.Progress = phaseRunning }},
		{"wrong_action", func(r *commandRecord) { r.Action = "click" }},
		{"not_offered", func(r *commandRecord) { r.ConsentStart = false }},
		{"expired", func(r *commandRecord) { r.Deadline = 1 }},
		{"cancelled", func(r *commandRecord) { r.CancelRequested = true }},
		{"wrong_site", func(r *commandRecord) { r.Site = "other.example" }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, p, svc := consentClaim(t)
			allowBots(t, p, botID)
			p.updateCommand(cid(1), func(r *commandRecord) bool { tc.change(r); return true })
			if v := consentStart(p, personID, cid(1), deviceA); v.code != 409 {
				t.Fatalf("%d: %s", v.code, v.raw)
			}
			p.cloud.wg.Wait()
			if svc.last("/v1/committed") != nil {
				t.Fatal("unexpected cloud start")
			}
		})
	}
}

func TestCloudConsentUnavailableOrKept(t *testing.T) {
	_, p, svc := consentClaim(t)
	allowBots(t, p, botID)
	pageReport(t, p, deviceA, nil, []string{"https://example.com/cart"})
	if v := consentStart(p, personID, cid(1), deviceA); v.code != 412 {
		t.Fatalf("visible site: %d", v.code)
	}
	pageReport(t, p, deviceA, nil, nil)
	svc.srv.Close()
	p.cloud.health = nil
	if v := consentStart(p, personID, cid(1), deviceA); v.code != 412 {
		t.Fatalf("unavailable service: %d", v.code)
	}
	if r := recordOf(t, p, cid(1)); r.Device != deviceA || r.State != stateClaimed {
		t.Fatal("lost original claim")
	}
}

func TestCloudConsentStartConcurrentRetriesAndFailedTakeover(t *testing.T) {
	api, p, svc := consentClaim(t)
	allowBots(t, p, botID)
	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() { defer wg.Done(); consentStart(p, personID, cid(1), deviceA) }()
	}
	wg.Wait()
	p.cloud.wg.Wait()
	r := routeOf(t, p, "example.com")
	if r.State != routeCommitted || svc.last("/v1/committed") == nil {
		t.Fatalf("missing route %+v", r)
	}
	if v := svcRoute(p, r.Site, r.Epoch, routeMoving, "cloud:standard", tierStandard, ""); v.code != 200 {
		t.Fatal(v.raw)
	}
	if v := svcRoute(p, r.Site, r.Epoch+1, routePhone, "", tierStandard, "cloud_full"); v.code != 200 {
		t.Fatal(v.raw)
	}
	p.cloud.wg.Wait()
	if got := get(p, botID, cid(1), "0"); got.str("state") != stateDone || api.commandEvents(cid(1)) != 1 {
		t.Fatalf("failed start replayed or stranded: %s", got.raw)
	}
}
