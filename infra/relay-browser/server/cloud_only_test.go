package main

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

func strictBrowserCmd(p *Plugin, id, action, task, site string) *responseView {
	b, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID,
		"action": action, "args": nav(site), "timeout_ms": 6000, "task": task, "cloud_only": true})
	return decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b)))
}

func requireNoDevice(t *testing.T, api *fakeAPI, p *Plugin, id, why string) {
	t.Helper()
	p.cloud.wg.Wait()
	r := recordOf(t, p, id)
	v := get(p, botID, id, "0")
	res, _ := v.body["result"].(map[string]any)
	if !r.CloudOnly || r.State != stateDone || r.Device != plugDevice || r.Fallback ||
		len(r.Reoffer) != 0 || api.commandEvents(id) != 0 || v.body["cloud_only"] != true {
		t.Fatalf("unexpected device routing: %+v %s", r, v.raw)
	}
	if res["error"] != "cloud_only_unavailable" || res["ok"] != false ||
		res["runs_on"] != nil || v.body["runs_on"] != nil || (why != "" && res["cloud_reason"] != why) {
		t.Fatalf("not an explicit refusal: %s", v.raw)
	}
	if a := ack(p, id, deviceA); a.code == 200 {
		t.Fatal("phone claimed a cloud-only command")
	}
}

func TestCloudOnlyRespectsStoredRefusalAndDoesNotSilentlyOpenThePhone(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "open", "t1", nav(site), 5000)
	r := routeOf(t, p, site)
	svcRoute(p, site, r.Epoch, routePhone, "", tierStandard, "refused")
	p.cloud.wg.Wait()
	before := routeOf(t, p, site)
	strictBrowserCmd(p, cid(2), "open", "t2", site)
	requireNoDevice(t, api, p, cid(2), "recent_refusal")
	if after := routeOf(t, p, site); after.Epoch != before.Epoch || after.RefusedAt != before.RefusedAt {
		t.Fatal("strict open bypassed or changed a cached refusal")
	}
	cloudCmd(p, cid(3), "open", "t3", nav(site), 5000)
	if e := lastEvent(api, cid(3)); e["cloud_fallback"] != "refused" || e["cloud_refusal_cached"] != true {
		t.Fatal("the default path lost the prior refusal")
	}
	ack(p, cid(3), deviceA)
	if result(p, cid(3), deviceA, "{\"ok\":true}") != 204 {
		t.Fatal("default phone result failed")
	}
	v := get(p, botID, cid(3), "0")
	if res, _ := v.body["result"].(map[string]any); res["cloud_refusal_cached"] != true {
		t.Fatalf("missing source of refusal: %s", v.raw)
	}
}

// The day-long memory must not answer for the cloud when the person asks for it again.
func TestCloudOnlyOpenTriesARefusedSiteAgain(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	site := "example.com"
	strictBrowserCmd(p, cid(1), "open", "t1", site)
	r := routeOf(t, p, site)
	svcRoute(p, site, r.Epoch, routePhone, "", tierStandard, "refused")
	p.cloud.wg.Wait()
	p.updateRoute(personID, site, func(rt *cloudRoute) bool {
		rt.RefusedAt -= 2 * refusedRetry.Milliseconds()
		return true
	})
	cloudCmd(p, cid(2), "open", "t2", nav(site), 5000)
	if e := lastEvent(api, cid(2)); e == nil || e["cloud_fallback"] != "refused" {
		t.Fatalf("an ordinary open lost the refusal: %v", e)
	}
	strictBrowserCmd(p, cid(3), "open", "t3", site)
	p.cloud.wg.Wait()
	if r := routeOf(t, p, site); r.State != routeCommitted || api.commandEvents(cid(3)) != 0 {
		t.Fatalf("no new cloud attempt: %+v %s", r, get(p, botID, cid(3), "0").raw)
	}
}

func TestCloudOnlyNeverOffersForeignTabsConsentOrDisabledCloudToPhones(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "active", Site: "shop.example"}}, nil)
	strictBrowserCmd(p, cid(1), "open", "new", "shop.example")
	requireNoDevice(t, api, p, cid(1), "site_on_phone")
	allowBots(t, p)
	strictBrowserCmd(p, cid(2), "open", "no-grant", "other.example")
	requireNoDevice(t, api, p, cid(2), "permission_required")
	allowBots(t, p, botID)
	decode(do(p, personID, "PUT", "/v2/cloud/settings", "{\"kept_on_phone\":[\"bank.example\"]}"))
	strictBrowserCmd(p, cid(3), "open", "private", "bank.example")
	requireNoDevice(t, api, p, cid(3), "kept_on_phone")
	decode(do(p, personID, "PUT", "/v2/cloud/settings", "{\"enabled\":false}"))
	strictBrowserCmd(p, cid(4), "open", "disabled", "else.example")
	requireNoDevice(t, api, p, cid(4), "cloud_unavailable")
}

func TestCloudOnlyBlocksFailedClaimAndStillRoutesAnAllowedCommand(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	site := "example.com"
	strictBrowserCmd(p, cid(1), "open", "browser", site)
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if r.State != routeCommitted || api.commandEvents(cid(1)) != 0 {
		t.Fatalf("expected a cloud start: %v", r.State)
	}
	svcRoute(p, site, r.Epoch, routeMoving, "cloud:standard", tierStandard, "")
	svcRoute(p, site, r.Epoch+1, routePhone, "", tierStandard, "cloud_full")
	requireNoDevice(t, api, p, cid(1), "")
	strictBrowserCmd(p, cid(2), "open", "second", "ok.example")
	epoch := takeover(t, p, "ok.example")
	if svc.forwarded(cid(2)) != epoch || api.commandEvents(cid(2)) != 0 {
		t.Fatal("a permitted strict command must execute only on the cloud")
	}
	if a := ack(p, cid(2), deviceA); a.code == 200 {
		t.Fatal("phone claimed the worker's command")
	}
}

func TestCloudOnlyTakeBackSendsJustTransferToOwner(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	site := "example.com"
	epoch, _ := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	strictBrowserCmd(p, cid(3), "take_back", "t1", "not-a-target.example")
	p.cloud.wg.Wait()
	ev := lastEvent(api, cid(3))
	if ev["args"] != "{}" || ev["action"] != "take_back" || ev["task"] != "t1" || ev["task_title"] != nil || svc.forwarded(cid(3)) != 0 {
		t.Fatalf("want only a transfer signal: %+v", ev)
	}
	const features = `["cloud_take_back","tasks"]`
	if a := ackWith(p, cid(3), deviceB, features); a.code == 200 {
		t.Fatal("wrong phone claimed the transfer")
	}
	if a := ackWith(p, cid(3), deviceA, features); a.code != 200 {
		t.Fatalf("page holder could not return the tab: %s", a.raw)
	}
	if result(p, cid(3), deviceA, `{"ok":false,"error":"not_moved"}`) != 204 {
		t.Fatal("transfer failure not recorded")
	}
	// A transfer signal is not permission to execute a page action locally.
	strictBrowserCmd(p, cid(4), "click", "t1", site)
	if api.commandEvents(cid(4)) != 0 || ack(p, cid(4), deviceA).code == 200 {
		t.Fatal("a page action leaked to the device")
	}
}

func TestCloudOnlyBothDirectionsAndPendingOwnership(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	site := "example.com"
	strictBrowserCmd(p, cid(1), "open", "t1", site)
	strictBrowserCmd(p, cid(2), "take_back", "t1", site)
	v := get(p, botID, cid(2), "0")
	res, _ := v.body["result"].(map[string]any)
	if res["error"] != "return_pending" || res["runs_on"] != nil || res["ok"] == true {
		t.Fatalf("unverified commit is not success: %s", v.raw)
	}
	epoch := takeover(t, p, site)
	svcAck(p, cid(1), "cloud:standard", epoch)
	svcResult(p, cid(1), `{"ok":true}`)
	strictBrowserCmd(p, cid(3), "hand_over", "t1", site)
	p.cloud.wg.Wait()
	if svc.forwarded(cid(3)) != epoch || api.commandEvents(cid(3)) != 0 {
		t.Fatal("cloud hand-over did not reach the worker")
	}
	svcAck(p, cid(3), "cloud:standard", epoch)
	if a := svcResult(p, cid(3), `{"ok":true,"handover_id":"`+cid(3)+`","handover_kind":"hand_over"}`); a.code != 204 {
		t.Fatalf("hand over: %s", a.raw)
	}
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	strictBrowserCmd(p, cid(4), "take_back", "t1", site)
	if a := ackWith(p, cid(4), deviceA, `["cloud_take_back","tasks"]`); a.code != 200 {
		t.Fatalf("take back: %s", a.raw)
	}
	if result(p, cid(4), deviceA, `{"ok":true,"moved_to":"cloud","moved":true}`) != 204 {
		t.Fatal("transfer acknowledgement")
	}
	v = get(p, botID, cid(4), "0")
	res, _ = v.body["result"].(map[string]any)
	if res["ok"] != true || res["runs_on"] != "cloud" || v.body["cloud_only"] != true {
		t.Fatalf("take back result: %s", v.raw)
	}
}

func TestCloudOnlyTransferRequiresOneAuthorizedOwner(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	var tc testClock
	tc.install(p)
	p.ackWait = 8 * time.Second
	pg := []reportedPage{{Bot: botID, Task: "t1", Site: "example.com"}}
	p.updateCloudTask(personID, botID, "t1", func(t *cloudTask) bool {
		t.Channel, t.Site, t.OnPhone = channelID, "example.com", true
		return true
	})
	strictBrowserCmd(p, cid(1), "take_back", "t1", "example.com")
	requireNoDevice(t, api, p, cid(1), "return_owner_required")
	pageReport(t, p, deviceA, pg, nil)
	pageReport(t, p, deviceB, pg, nil)
	strictBrowserCmd(p, cid(2), "take_back", "t1", "example.com")
	requireNoDevice(t, api, p, cid(2), "return_owner_required")
	pageReport(t, p, deviceB, nil, nil)
	strictBrowserCmd(p, cid(3), "open", "t1", "example.com")
	requireNoDevice(t, api, p, cid(3), "page_on_phone")
	strictBrowserCmd(p, cid(4), "take_back", "t1", "example.com")
	if !recordOf(t, p, cid(4)).isReturnControl() || api.commandEvents(cid(4)) != 1 {
		t.Fatal("an existing local tab must be transferable even outside a handover")
	}
	initial := recordOf(t, p, cid(4))
	tc.advance(2100 * time.Millisecond)
	p.redeliverUnclaimed(initial)
	again := recordOf(t, p, cid(4))
	if api.commandEvents(cid(4)) != 2 || !again.isReturnControl() || again.State != stateSent ||
		again.LocalDevice != deviceA || again.AckBy != initial.AckBy || lastEvent(api, cid(4))["args"] != "{}" {
		t.Fatal("lost the original transfer control on redelivery")
	}
	const features = `["cloud_take_back","tasks"]`
	if a := ackWith(p, cid(4), deviceB, features); a.code == 200 {
		t.Fatal("redelivered transfer claimed by another phone")
	}
	if a := ackWith(p, cid(4), deviceA, features); a.code != 200 {
		t.Fatalf("slow holder could not return its tab: %s", a.raw)
	}
	decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"kept_on_phone":["example.com"]}`))
	strictBrowserCmd(p, cid(5), "take_back", "t1", "example.com")
	requireNoDevice(t, api, p, cid(5), "return_owner_required")
}

func TestCloudOnlyNoPermissionDoesNotReportPhoneOrLockAnEmptyTask(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	allowBots(t, p)
	api.status = model.StatusOffline
	strictBrowserCmd(p, cid(1), "open", "t1", "example.com")
	requireNoDevice(t, api, p, cid(1), "permission_required")
	api.status = model.StatusOnline
	strictBrowserCmd(p, cid(2), "close", "t1", "example.com")
	v := get(p, botID, cid(2), "0")
	res, _ := v.body["result"].(map[string]any)
	if res["error"] != "no_browser" || res["task_closed"] != "closed" || res["runs_on"] != nil || api.commandEvents(cid(2)) != 0 {
		t.Fatalf("expected an empty task: %s", v.raw)
	}
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: "example.com"}}, nil)
	strictBrowserCmd(p, cid(3), "close", "t1", "example.com")
	requireNoDevice(t, api, p, cid(3), "device_required")
}

// A page opened while Cloud Browser was off stays movable once the person turns it on.
func TestTakeBackFindsAPageOpenedWhileTheCloudWasOff(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":false}`))
	cloudCmd(p, cid(1), "open", "t1", nav("example.com"), 5000)
	if api.commandEvents(cid(1)) != 1 {
		t.Fatal("the open did not reach the phone")
	}
	ack(p, cid(1), deviceA)
	result(p, cid(1), deviceA, `{"ok":true}`)
	decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":true}`))
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: "example.com"}}, nil)
	strictBrowserCmd(p, cid(2), "take_back", "t1", "example.com")
	p.cloud.wg.Wait()
	if ev := lastEvent(api, cid(2)); ev == nil || ev["action"] != "take_back" || ev["args"] != "{}" {
		t.Fatalf("the transfer did not reach the page's phone: %s", get(p, botID, cid(2), "0").raw)
	}
	if a := ackWith(p, cid(2), deviceA, `["cloud_take_back","tasks"]`); a.code != 200 {
		t.Fatalf("the page's phone could not take the transfer: %s", a.raw)
	}
}

// Closing a task without a page must not open its site in the cloud.
func TestCloseNeverStartsACloudPage(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	site := "example.com"
	strictBrowserCmd(p, cid(1), "open", "t1", site)
	r := routeOf(t, p, site)
	svcRoute(p, site, r.Epoch, routePhone, "", tierStandard, "unavailable")
	p.cloud.wg.Wait()
	before := routeOf(t, p, site)
	strictBrowserCmd(p, cid(7), "close", "t1", site)
	p.cloud.wg.Wait()
	after := routeOf(t, p, site)
	if after.State != routePhone || after.Epoch != before.Epoch {
		t.Fatalf("close moved the site: %+v", after)
	}
	v := get(p, botID, cid(7), "0")
	res, _ := v.body["result"].(map[string]any)
	if res["error"] != "no_browser" || res["task_closed"] != "closed" || api.commandEvents(cid(7)) != 0 {
		t.Fatalf("want an empty task: %s", v.raw)
	}
}

// The page opened with the cloud off is only for take_back: no other command may start its site in the cloud.
func TestPageOpenedWhileTheCloudWasOffStartsNothing(t *testing.T) {
	for _, closed := range []bool{false, true} {
		api, p, _ := cloudFirstSetup(t)
		p.setTaskSite(personID, botID, "t1", "earlier.example", nil) // from when the cloud was on
		decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":false}`))
		cloudCmd(p, cid(1), "open", "t1", nav("example.com"), 5000)
		ack(p, cid(1), deviceA)
		result(p, cid(1), deviceA, `{"ok":true}`)
		if closed {
			cloudCmd(p, cid(2), "close", "t1", nil, 5000)
			ack(p, cid(2), deviceA)
			result(p, cid(2), deviceA, `{"ok":true}`)
		}
		decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":true}`))
		if !closed {
			strictBrowserCmd(p, cid(4), "close", "t1", "example.com")
			v := get(p, botID, cid(4), "0")
			if res, _ := v.body["result"].(map[string]any); res["task_closed"] != nil || res["error"] == "no_browser" {
				t.Fatalf("the phone still has the page: %s", v.raw)
			}
		}
		cloudCmd(p, cid(3), "snapshot", "t1", nil, 5000)
		p.cloud.wg.Wait()
		if r := routeOf(t, p, "earlier.example"); r != nil && r.held() {
			t.Fatalf("closed=%v: the earlier site started in the cloud", closed)
		}
		if r := routeOf(t, p, "example.com"); r != nil && r.held() || api.commandEvents(cid(3)) != 1 {
			t.Fatalf("closed=%v: a second page started in the cloud: %+v", closed, r)
		}
		if task := p.readCloudTask(personID, botID, "t1"); (task.LocalSite == "") != closed {
			t.Fatalf("closed=%v: %+v", closed, task)
		}
	}
}

// A page a phone may still hold is never reported as closed.
func TestCloseIsNotConfirmedWhileAPhoneMayHoldThePage(t *testing.T) {
	site := "example.com"
	for _, handOver := range []bool{true, false} {
		api, p, _ := cloudFirstSetup(t)
		at := time.Now()
		p.now = func() time.Time { return at }
		p.setTaskSite(personID, botID, "t1", site, nil)
		p.markTaskOnPhone(personID, botID, "t1", !handOver)
		if handOver {
			h := &handOverRecord{ID: "hhhhhhhh-1", State: handOverActive, Kind: kindHandOver, User: personID, Bot: botID,
				Channel: channelID, Task: "t1", Started: at.UnixMilli(), OpenedDevice: deviceA}
			b, _ := json.Marshal(h)
			_, _ = p.kvSet(handOverKey(h.ID), nil, b, handOverTTL)
			p.noteTaskHandOver(h)
		}
		at = at.Add(3 * time.Hour)
		strictBrowserCmd(p, cid(2), "close", "t1", site)
		p.cloud.wg.Wait()
		v := get(p, botID, cid(2), "0")
		if res, _ := v.body["result"].(map[string]any); res["error"] == "no_browser" || res["task_closed"] != nil || api.commandEvents(cid(2)) != 0 {
			t.Fatalf("handOver=%v: %s", handOver, v.raw)
		}
	}
}

// A working cloud page ends the memory of an earlier refusal.
func TestCloudPageForgetsTheRefusal(t *testing.T) {
	_, p, _ := cloudFirstSetup(t)
	site := "example.com"
	strictBrowserCmd(p, cid(1), "open", "t1", site)
	svcRoute(p, site, routeOf(t, p, site).Epoch, routePhone, "", tierStandard, "refused")
	p.cloud.wg.Wait()
	p.updateRoute(personID, site, func(rt *cloudRoute) bool { rt.RefusedAt -= 2 * refusedRetry.Milliseconds(); return true })
	strictBrowserCmd(p, cid(2), "open", "t1", site)
	p.cloud.wg.Wait()
	takeover(t, p, site)
	if r := routeOf(t, p, site); r.State != routeCloud || r.RefusedAt != 0 {
		t.Fatalf("%+v", r)
	}
}

// Nobody answers a close: it expires, and no cloud page starts for it.
func TestUnansweredCloseStartsNothing(t *testing.T) {
	_, p, _ := cloudFirstSetup(t)
	site := "example.com"
	p.setTaskSite(personID, botID, "t1", site, nil)
	at := time.Now()
	p.now = func() time.Time { return at }
	cloudCmd(p, cid(2), "close", "t1", nil, 60000)
	at = at.Add(p.ackWindow() + time.Second)
	if r, err := p.settle(cid(2)); err != nil || r.State != stateExpired {
		t.Fatalf("%+v %v", r, err)
	}
	if r := routeOf(t, p, site); r != nil && r.held() {
		t.Fatalf("the close moved the site: %+v", r)
	}
}
