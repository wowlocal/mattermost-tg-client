package main

import (
	"encoding/json"
	"fmt"
	"testing"
	"time"
)

func TestHandBackNeedsSeedInBothOrders(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	cloudCmd(p, cid(1), "open", "t1", nav("example.com"), 5000)
	p.cloud.wg.Wait()
	r := routeOf(t, p, "example.com")
	if !r.Seed {
		t.Fatal("fixture phone not online")
	}
	for label, body := range map[string]map[string]any{"committed": svc.last("/v1/committed"), "need": p.committedBody(r, true)} {
		if fmt.Sprint(body["seed_wait_ms"]) != "2500" || body["need"] != true || body["fresh"] == nil {
			t.Errorf("%s raced the phone", label)
		}
	}
	r.Seed = false
	if _, ok := p.committedBody(r, true)["seed_wait_ms"]; ok {
		t.Fatal("no wait without a device")
	}
}

func TestHandBackSpecificDeviceLost(t *testing.T) {
	p, svc, now := claimBeforeDisconnect(t, func(p *Plugin, now *time.Time) { p.OnWebSocketConnect("another-device", personID) })
	closeA := p.trackDeviceSocket(personID, deviceA)
	closeB := p.trackDeviceSocket(personID, deviceB)
	closeB()
	*now = now.Add(6 * time.Second)
	if r, _ := p.settle(cid(2)); r.State != stateClaimed {
		t.Fatal("unrelated device closed")
	}
	closeA()
	closeA()
	p.OnWebSocketDisconnect("phone", personID)
	*now = now.Add(4 * time.Second)
	if r, _ := p.settle(cid(2)); r.State != stateClaimed {
		t.Fatal("did not allow recovery")
	}
	*now = now.Add(2 * time.Second)
	view := get(p, botID, cid(2), "0")
	res, _ := view.body["result"].(map[string]any)
	if res["error"] != "app_backgrounded" || res["phase"] != "executing" || res["runs_on"] != routePhone {
		t.Fatal(view.raw)
	}
	if svc.forwarded(cid(2)) != 0 {
		t.Fatal("side effect was replayed")
	}
	checkSiteStillOnPhone(t, p, svc)
}

func TestHandBackRotationReconnectAndLateResult(t *testing.T) {
	p, svc, now := claimBeforeDisconnect(t, nil)
	a := p.trackDeviceSocket(personID, deviceA)
	b := p.trackDeviceSocket(personID, deviceA)
	a()
	*now = now.Add(10 * time.Second)
	if r, _ := p.settle(cid(2)); r.State != stateClaimed {
		t.Fatal("overlapping refresh")
	}
	b()
	again := p.trackDeviceSocket(personID, deviceA)
	*now = now.Add(10 * time.Second)
	if r, _ := p.settle(cid(2)); r.State != stateClaimed {
		t.Fatal("reconnected")
	}
	again()
	*now = now.Add(deviceDisconnectGrace + time.Millisecond)
	if result(p, cid(2), deviceA, `{"ok":true}`) >= 300 {
		t.Fatal("HTTP answer must win before a waiter")
	}
	checkSiteStillOnPhone(t, p, svc)
}

func TestHandBackLocalDecisionSurvivesMissingReports(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	epoch, id := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "state": "done"})
	if r := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", string(b))); r.code != 200 {
		t.Fatal(r.raw)
	}
	pageReport(t, p, deviceA, nil, nil)
	if p.localOwner(personID, botID, "t1") != deviceA {
		t.Fatal("device decision lost")
	}
	before := svc.count("/v1/committed")
	cloudCmd(p, cid(3), "snapshot", "t1", nil, 30000)
	if a := ack(p, cid(3), deviceB); a.code != 409 {
		t.Fatalf("answered on another device %d", a.code)
	}
	if a := ack(p, cid(3), deviceA); a.code != 200 {
		t.Fatal(a.raw)
	}
	at := time.Now()
	p.now = func() time.Time { return at }
	p.OnWebSocketConnect("phone", personID)
	p.OnWebSocketDisconnect("phone", personID)
	at = at.Add(6 * time.Second)
	view := get(p, botID, cid(3), "0")
	res, _ := view.body["result"].(map[string]any)
	if res["error"] != "app_backgrounded" || res["runs_on"] != routePhone {
		t.Fatal(view.raw)
	}
	cloudCmd(p, cid(4), "snapshot", "t1", nil, 30000)
	at = at.Add(10 * time.Second)
	view = get(p, botID, cid(4), "0")
	res, _ = view.body["result"].(map[string]any)
	if res["error"] != "needs_person" || res["runs_on"] != routePhone {
		t.Fatal(view.raw)
	}
	p.cloud.wg.Wait()
	if svc.count("/v1/committed") != before || svc.forwarded(cid(4)) != 0 || p.restartInCloud(personID, botID, "t1") {
		t.Fatal("resumed an old cloud login")
	}
	cloudCmd(p, cid(5), "close", "t1", nil, 30000)
	if ack(p, cid(5), deviceA).code != 200 || result(p, cid(5), deviceA, `{"ok":true}`) >= 300 {
		t.Fatal("owner failed to close")
	}
	if p.localOwner(personID, botID, "t1") != "" {
		t.Fatal("stale pin after close")
	}
}

func TestHandBackReceiptFollowsOnlyMatchingWait(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	epoch, id := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	send := func(snapshot string) *responseView {
		b, _ := json.Marshal(map[string]any{"device_id": deviceA, "immediate": true, "require_cloud": true, "return_wait": id, "return_snapshot": snapshot,
			"sites": []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "url": "https://www.example.com/account", "note": "Done"}}}}})
		return decode(do(p, personID, "POST", "/v2/cloud/commit", string(b)))
	}
	if v := send("bad"); v.code != 400 {
		t.Fatal(v.raw)
	}
	if v := send("return-token-a"); v.code != 200 {
		t.Fatal(v.raw)
	}
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if r.ReturnSnapshot != "return-token-a" || p.committedBody(r, true)["return_snapshot"] != "return-token-a" || svc.last("/v1/committed")["return_snapshot"] != "return-token-a" {
		t.Fatal("receipt missing")
	}
	v := send("return-token-b")
	if routes, ok := v.body["routes"].([]any); !ok || len(routes) != 1 || routes[0].(map[string]any)["refused"] != "not_on_phone" {
		t.Fatal(v.raw)
	}
	if routeOf(t, p, site).ReturnSnapshot != "return-token-a" {
		t.Fatal("late receipt replaced original")
	}
}

func TestHandBackTakeOverBeforeAnyCommitAndOptOut(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 30000)
	if a := ack(p, cid(1), deviceA); a.code != 200 {
		t.Fatal(a.raw)
	}
	if result(p, cid(1), deviceA, `{"ok":true,"url":"https://www.example.com/a/"}`) >= 300 {
		t.Fatal("navigate failed")
	}
	p.cloud.wg.Wait()
	before := svc.count("/v1/committed")
	opt := decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":false}`))
	if opt.code != 200 || p.cloudPersonFor(personID).active() {
		t.Fatal(opt.raw)
	}
	end := func(device, task string) *responseView {
		b, _ := json.Marshal(map[string]any{"local_only": true, "device_id": device, "state": "done", "kind": "take_over", "task": task, "bot_user_id": botID, "channel_id": channelID})
		return decode(do(p, personID, "POST", "/v2/handovers/pc-request-first/end", string(b)))
	}
	if r := end(deviceA, "unknown"); r.code != 409 {
		t.Fatalf("unknown task %d %s", r.code, r.raw)
	}
	if v := end(deviceA, "t1"); v.code != 200 || v.str("local_device") != deviceA || v.str("task") != "t1" {
		t.Fatal(v.raw)
	}
	if v := end(deviceA, "t1"); v.code != 200 || v.str("local_device") != deviceA {
		t.Fatal(v.raw)
	}
	if v := end(deviceB, "t1"); v.code != 409 {
		t.Fatalf("a second device stole the request %d", v.code)
	}
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 30000)
	if a := ack(p, cid(2), deviceB); a.code != 409 {
		t.Fatalf("second client claimed %d", a.code)
	}
	if a := ack(p, cid(2), deviceA); a.code != 200 {
		t.Fatal(a.raw)
	}
	result(p, cid(2), deviceA, `{"ok":true}`)
	if svc.count("/v1/committed") != before {
		t.Fatal("silent move after opting out")
	}
	cloudCmd(p, cid(3), "snapshot", "t1", nil, 30000)
	ack(p, cid(3), deviceA)
	result(p, cid(3), deviceA, `{"ok":false,"error":"no_browser","task_closed":"closed"}`)
	if p.localOwner(personID, botID, "t1") != "" {
		t.Fatal("closed task kept old device")
	}
}

func TestHandBackLocalQueueAndWrongOwner(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	epoch, id := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "state": "done"})
	if r := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", string(b))); r.code != 200 {
		t.Fatal(r.raw)
	}
	cloudCmd(p, cid(3), "snapshot", "t1", nil, 30000)
	cloudCmd(p, cid(4), "click", "t1", map[string]any{"index": 1}, 30000)
	if a := ack(p, cid(4), deviceA); a.code != 200 {
		t.Fatal(a.raw)
	}
	post := func(device string) *responseView {
		b, _ := json.Marshal(map[string]any{"device_id": device, "immediate": true, "require_cloud": true, "return_wait": "pc-local-222", "return_snapshot": "fresh-batch",
			"released": []string{cid(4)},
			"sites":    []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "url": "https://www.example.com/account", "note": "Done"}}}}})
		return decode(do(p, personID, "POST", "/v2/cloud/commit", string(b)))
	}
	v := post(deviceB)
	if h, _, _ := p.readHandOver("pc-local-222"); h != nil {
		t.Fatalf("wrong device created wait %+v %s", h, v.raw)
	}
	if p.localOwner(personID, botID, "t1") != deviceA {
		t.Fatal("lost original choice")
	}
	if v = post(deviceA); v.code != 200 {
		t.Fatal(v.raw)
	}
	p.cloud.wg.Wait()
	if r := routeOf(t, p, site); r.State != routeCommitted || !r.RequireCloud {
		t.Fatal(v.raw)
	}
	for _, n := range []int{3, 4} {
		r := get(p, botID, cid(n), "0")
		answer, _ := r.body["result"].(map[string]any)
		if answer["phase"] != "queued" || answer["error"] != "taken_over" || svc.forwarded(cid(n)) != 0 {
			t.Fatal(r.raw)
		}
	}
	takeover(t, p, site)
	if p.localOwner(personID, botID, "t1") != "" {
		t.Fatal("verified transfer did not release owner")
	}
}

func TestHandBackOpenedWaitSurvivesOfflineBeforeAnyCommit(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	epoch, id := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	pageReport(t, p, deviceA, nil, nil)
	// Older clients do not include local_only. A delayed /end from another
	// phone must neither consume the wait nor attach a different page owner.
	for _, device := range []string{deviceB, ""} {
		for _, state := range []string{"done", "declined", "stopped", "browser_closed", "app_lost"} {
			body, _ := json.Marshal(map[string]any{"device_id": device, "state": state})
			if result := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", string(body))); result.code != 409 || p.localOwner(personID, botID, "t1") != "" {
				t.Fatalf("another phone settled the wait (%s): %s", state, result.raw)
			}
		}
	}
	before := svc.count("/v1/committed")
	cloudCmd(p, cid(7), "take_back", "t1", nil, 30000)
	v := get(p, botID, cid(7), "0")
	res, _ := v.body["result"].(map[string]any)
	if res["error"] != "person_in_control" {
		t.Fatal(v.raw)
	}
	if p.endSpecificHandOver(p.activeTaskHandOver(personID, botID, "t1"), "done", "agent") != nil {
		t.Fatal("an automatic end defeated the active person")
	}
	h, _, _ := p.readHandOver(id)
	if h.State != handOverActive || h.OpenedDevice != deviceA || svc.count("/v1/committed") != before {
		t.Fatalf("wait was lost %+v", h)
	}
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "task": "t1", "kind": "hand_over", "channel_id": channelID, "bot_user_id": botID, "state": "done", "local_only": true})
	if r := decode(do(p, personID, "POST", "/v2/handovers/"+id+"/end", string(b))); r.code != 200 || r.str("local_device") != deviceA {
		t.Fatal(r.raw)
	}
}

func TestHandBackPinnedSiblingCannotBeBundled(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "a", Site: site}, {Bot: botID, Task: "b", Site: site}}, nil)
	for _, task := range []string{"a", "b"} {
		p.updateCloudTask(personID, botID, task, func(ct *cloudTask) bool {
			ct.Site, ct.Channel = site, channelID
			if task == "b" {
				ct.LocalDevice = deviceA
			}
			return true
		})
	}
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "immediate": true, "require_cloud": true, "return_wait": "pc-protected-a", "return_snapshot": "fresh-batch",
		"sites": []map[string]any{{"site": site, "tasks": []map[string]any{
			{"bot": botID, "task": "a", "url": "https://www.example.com/a", "note": "Done"},
			{"bot": botID, "task": "b", "url": "https://www.example.com/b"}}}}})
	v := decode(do(p, personID, "POST", "/v2/cloud/commit", string(b)))
	p.cloud.wg.Wait()
	if h, _, _ := p.readHandOver("pc-protected-a"); h != nil || p.localOwner(personID, botID, "b") != deviceA || svc.count("/v1/committed") != 0 {
		t.Fatal(v.raw)
	}
}
func TestHandBackLosingLocalChoiceDoesNotSurviveStop(t *testing.T) {
	_, p, _ := cloudFirstSetup(t)
	site := "example.com"
	epoch, id := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	h, _, _ := p.readHandOver(id)
	h.Ended = p.clock().UnixMilli()
	if !p.keepLocalAfterWait(h, deviceA, true) {
		t.Fatal("cannot make provision")
	}
	p.endTaskHandOver(personID, botID, "t1", "stopped", "")
	p.reconcileLocalChoice(h)
	if p.localOwner(personID, botID, "t1") != "" {
		t.Fatalf("losing choice %s persisted", id)
	}
	p.updateCloudTask(personID, botID, "t1", func(ct *cloudTask) bool { ct.LocalDevice = deviceB; ct.LocalWait = "new-wait"; return true })
	p.reconcileLocalChoice(h)
	if p.localOwner(personID, botID, "t1") != deviceB {
		t.Fatal("released newer local choice")
	}
}
