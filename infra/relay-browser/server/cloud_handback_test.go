package main

import (
	"encoding/json"
	"fmt"
	"strings"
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

func TestHandBackLegacyAgentCannotStartReview(t *testing.T) {
	_, p, _ := cloudFirstSetup(t)
	site := "example.com"
	epoch, id := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	tasks := []routeTask{{Bot: botID, Task: "t1", Channel: channelID}}
	if !p.protectReturn(personID, deviceA, site, id, tasks[0]) {
		t.Fatal("fixture could not reserve the return")
	}
	r := &cloudRoute{User: personID, Site: site, PhoneDevice: deviceA, ReturnWait: id, ReturnSnapshot: "test-snapshot",
		Tasks: tasks, Origin: reasonReturn, RequireCloud: true, CloudFirst: true}
	if p.committedBody(r, true)["review_task"] != nil {
		t.Fatal("old agent has no tool to review a page")
	}
}

func TestHandBackReceiptFollowsOnlyMatchingWait(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	epoch, id := cloudHandOverForAgent(t, p, site, true)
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
	for _, body := range []map[string]any{p.committedBody(r, true), svc.last("/v1/committed")} {
		if body["review_task"] != key2(botID, "t1") {
			t.Fatal("missing bound hand-over task")
		}
	}
	for _, change := range []func(*cloudRoute){
		func(r *cloudRoute) { r.ReturnSnapshot = "" },
		func(r *cloudRoute) { r.ReturnWait = cid(9) },
		func(r *cloudRoute) { r.PhoneDevice = deviceB },
		func(r *cloudRoute) { r.Tasks = nil },
		func(r *cloudRoute) { r.Origin = "hide" },
		func(r *cloudRoute) { r.RequireCloud = false },
	} {
		other := r.clone()
		change(other)
		if p.committedBody(other, true)["review_task"] != nil {
			t.Fatal("an unrelated return could request a page review")
		}
	}

	// The watcher hears a failed return without finishing the hand-over.
	// Retry and an explicit choice of the phone must remain possible.
	woken := p.waker(handOverKey(id))
	if v := svcRoute(p, site, r.Epoch, routePhone, deviceA, tierStandard, "login_required"); v.code != 200 {
		t.Fatal(v.raw)
	}
	p.cloud.wg.Wait()
	select {
	case <-woken:
	default:
		t.Fatal("the outstanding poll did not wake")
	}
	poll := func(actor, suffix string) *responseView {
		return decode(do(p, actor, "GET", "/v2/handovers/"+id+"?wait=0"+suffix, ""))
	}
	issue := poll(botID, "&after_return_epoch=0")
	if issue.code != 202 || issue.body["state"] != handOverActive || issue.body["return_issue"] != "login_required" ||
		fmt.Sprint(issue.body["return_epoch"]) != fmt.Sprint(r.Epoch+1) || strings.Contains(issue.raw, "return-token-a") {
		t.Fatal(issue.raw)
	}
	if v := poll(personID, "&after_return_epoch=0"); v.code != 404 {
		t.Fatal("another actor saw the return")
	}
	for _, suffix := range []string{"", "&after_return_epoch=-1", "&after_return_epoch=bad", fmt.Sprintf("&after_return_epoch=%d", r.Epoch+1)} {
		if v := poll(botID, suffix); v.code != 202 || v.body["return_issue"] != nil {
			t.Fatal("old client or repeated notice", v.raw)
		}
	}
	if v := send("return-token-c"); v.code != 200 {
		t.Fatal(v.raw)
	}
	p.cloud.wg.Wait()
	if v := poll(botID, "&after_return_epoch=0"); v.code != 202 || v.body["return_issue"] != nil {
		t.Fatal("a retry inherited the previous refusal", v.raw)
	}
	retry := routeOf(t, p, site)
	if retry.ReturnSnapshot != "return-token-c" || retry.RefusedAt != 0 {
		t.Fatal("retry could not continue without a site penalty")
	}
	if v := svcRoute(p, site, retry.Epoch, routePhone, deviceA, tierStandard, "unknown_private_detail"); v.code != 200 {
		t.Fatal(v.raw)
	}
	p.cloud.wg.Wait()
	if v := poll(botID, fmt.Sprintf("&after_return_epoch=%d", r.Epoch+1)); v.body["return_issue"] != "unavailable" ||
		strings.Contains(v.raw, "unknown_private_detail") {
		t.Fatal("unsafe or missing retry notice", v.raw)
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

// Consent returns have no person's wait to end, but still need the exact same
// device and snapshot. An ordinary warm frame is never proof of a transfer.
func TestHandBackAutomaticProof(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "first", Site: site}}, nil)
	task := map[string]any{"bot": botID, "task": "first", "url": "https://app.example.com/account"}
	post := func(token string, items []map[string]any, wait string) *responseView {
		b, _ := json.Marshal(map[string]any{"device_id": deviceA, "immediate": true, "return_snapshot": token, "return_wait": wait, "sites": []map[string]any{{"site": site, "tasks": items}}})
		return decode(do(p, personID, "POST", "/v2/cloud/commit", string(b)))
	}
	one := []map[string]any{task}
	if v := post("fresh-automatic", one, "someone-elses-wait"); v.code != 400 {
		t.Fatal("cannot smuggle a wait", v.raw)
	}
	if v := post("fresh-automatic", []map[string]any{task, task}, ""); v.code != 200 || !strings.Contains(v.raw, "not_allowed") {
		t.Fatal("duplicate tab", v.raw)
	}
	if v := post("fresh-automatic", one, ""); v.code != 200 {
		t.Fatal(v.raw)
	}
	p.cloud.wg.Wait()
	rt := routeOf(t, p, site)
	if rt.State != routeCommitted || rt.RequireCloud || rt.ReturnWait != "" || rt.ReturnSnapshot != "fresh-automatic" {
		t.Fatalf("bad route %+v", rt)
	}
	for _, body := range []map[string]any{svc.last("/v1/committed"), p.committedBody(rt, true)} {
		if body["require_cloud"] != true || body["return_snapshot"] != "fresh-automatic" {
			t.Fatalf("worker would trust a stale page %+v", body)
		}
	}
	if v := post("different-token", one, ""); v.code != 200 || !strings.Contains(v.raw, "not_on_phone") {
		t.Fatal("stale receipt", v.raw)
	}
	task["url"] = "https://app.example.com/switched"
	if v := post("fresh-automatic", one, ""); v.code != 200 || !strings.Contains(v.raw, "not_on_phone") {
		t.Fatal("replaced address", v.raw)
	}
	cloudCmd(p, cid(5), "take_back", "first", nil, 30000)
	pending, _ := get(p, botID, cid(5), "0").body["result"].(map[string]any)
	if pending["error"] != "return_pending" || pending["runs_on"] == routeCloud || pending["ok"] == true {
		t.Fatalf("claimed early cloud success %+v", pending)
	}
	cloudCmd(p, cid(6), "click", "first", map[string]any{"index": 1}, 30000)
	if r := recordOf(t, p, cid(6)); r.State != stateHeld {
		t.Fatal("command was not held during transfer")
	}
	p.updateCloudTask(personID, botID, "sibling", func(t *cloudTask) bool { t.Site = site; t.OnPhone = true; return true })
	pageReport(t, p, deviceB, []reportedPage{{Bot: botID, Task: "sibling", Site: site}}, nil)
	svcRoute(p, site, rt.Epoch, routePhone, "", tierStandard, "login_required")
	p.cloud.wg.Wait()
	if r := routeOf(t, p, site); r.State != routePhone || r.refusedRecently(p.clock().UnixMilli()) {
		t.Fatalf("login became a day-long site refusal %+v", r)
	}
	cloudCmd(p, cid(7), "snapshot", "first", nil, 30000)
	if rec := recordOf(t, p, cid(7)); rec.LocalDevice != deviceA || rec.State != stateSent {
		t.Fatalf("login lost local owner %+v", rec)
	}
	if svc.forwarded(cid(7)) != 0 {
		t.Fatal("sent a command to a guest session")
	}

	if a := ack(p, cid(6), deviceB); a.code != 409 {
		t.Fatalf("queued command escaped to a second phone %s", a.raw)
	}
	if a := ack(p, cid(7), deviceB); a.code != 409 {
		t.Fatalf("future command escaped to a second phone %s", a.raw)
	}
	if t2 := p.readCloudTask(personID, botID, "sibling"); t2.LocalDevice != "" {
		t.Fatal("captured another device's local tab")
	}
	cloudCmd(p, cid(8), "snapshot", "sibling", nil, 30000)
	if cmd := recordOf(t, p, cid(8)); cmd.LocalDevice == deviceA {
		t.Fatal("the failing phone cannot claim its sibling")
	}
	if p.localOwner(personID, botID, "first") != deviceA {
		t.Fatal("missing durable login pin")
	}
	pageReport(t, p, deviceB, nil, nil)
	if v := post("retry-confirmed", one, ""); v.code != 200 || strings.Contains(v.raw, "kept_on_phone") {
		t.Fatal("owner could not retry", v.raw)
	}
	p.cloud.wg.Wait()
	takeover(t, p, site)
	if p.localOwner(personID, botID, "first") != "" {
		t.Fatal("pin remained after the worker confirmed ownership")
	}
}

// Simulate the pause after the route CAS and before the original
// publisher updates the task index. A concurrent reader has to help.
func TestHandBackConcurrentLoginPublication(t *testing.T) {
	for _, op := range []string{"snapshot", "take_back", "open", "navigate"} {
		t.Run(op, func(t *testing.T) { checkLoginPublication(t, op, false) })
	}
	t.Run("opted-out", func(t *testing.T) { checkLoginPublication(t, "take_back", true) })
}

func checkLoginPublication(t *testing.T, op string, disabled bool) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	p.updateCloudTask(personID, botID, "protected", func(ct *cloudTask) bool { ct.Site = site; ct.Channel = channelID; return true })
	r := &cloudRoute{User: personID, Site: site, Epoch: 22, State: routePhone, Failed: "login_required", Origin: reasonReturn,
		ReturnSnapshot: "sealed-return", Since: p.clock().UnixMilli(), PhoneDevice: deviceA, Device: deviceA,
		LoginChange: &loginChange{Device: deviceA, Tabs: [][2]string{{botID, "protected"}}}}
	raw, _ := json.Marshal(r)
	if ok, err := p.kvSet(routeKey(personID, site), nil, raw, cloudRouteTTL); !ok || err != nil {
		t.Fatal(err)
	}
	if disabled {
		if v := decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":false}`)); v.code != 200 {
			t.Fatal(v.raw)
		}
	}
	var args map[string]any
	if op == "open" || op == "navigate" {
		args = nav("other.example")
	}
	cloudCmd(p, cid(8), op, "protected", args, 30000)
	p.cloud.wg.Wait()
	cmd := recordOf(t, p, cid(8))
	if cmd.LocalDevice != deviceA || cmd.State != stateSent || svc.count("/v1/committed") != 0 {
		t.Fatalf("escaped the failed tab %+v", cmd)
	}
	if a := ack(p, cid(8), deviceB); a.code != 409 {
		t.Fatalf("accepted by non-owner %s", a.raw)
	}
	if next, _, _ := p.rawRoute(personID, site); next.LoginChange != nil {
		t.Fatal("owner change never settled")
	}
	p.releaseLocalOwner(personID, botID, "protected", deviceA, p.clock().UnixMilli())
	if err := p.finishLoginChange(r, raw); err != nil {
		t.Fatal(err)
	}
	if p.localOwner(personID, botID, "protected") != "" {
		t.Fatal("late recovery resurrected a closed task")
	}
}

func TestHandBackCloseWaitsForDevice(t *testing.T) {
	for _, step := range []string{"committed", "moving", "cloud", "all", "queued", "queuedAll", "failedAll", "lateDevice", "afterEnd", "otherBot"} {
		t.Run(step, func(t *testing.T) {
			api, p, svc := cloudFirstSetup(t)
			site := "example.com"
			epoch, ho := cloudHandOver(t, p, site)
			svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
			p.cloud.wg.Wait()
			pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
			early := step == "queued" || step == "queuedAll" || step == "lateDevice" || step == "afterEnd"
			if early {
				// The device hasn't claimed a close when the return starts.
				if step == "queuedAll" {
					cloudCmd(p, cid(3), "close", "other", map[string]any{"all": true}, 30000)
				} else {
					cloudCmd(p, cid(3), "close", "t1", nil, 30000)
				}
				if r := recordOf(t, p, cid(3)); r.State != stateSent {
					t.Fatalf("expected a pending offer: %s", r.State)
				}
			}
			if step == "lateDevice" || step == "afterEnd" {
				if a := ack(p, cid(3), deviceB); a.code != 200 {
					t.Fatal(a.raw)
				}
			}
			body, _ := json.Marshal(map[string]any{"device_id": deviceA, "immediate": true, "require_cloud": true, "return_wait": ho, "return_snapshot": "fresh-from-phone",
				"sites": []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "url": "https://www.example.com/account", "note": "Done"}}}}})
			if v := decode(do(p, personID, "POST", "/v2/cloud/commit", string(body))); v.code != 200 {
				t.Fatal(v.raw)
			}
			p.cloud.wg.Wait()
			r := routeOf(t, p, site)
			if r.State != routeCommitted || r.ReturnWait != ho {
				t.Fatalf("missing active return %+v", r)
			}
			if step != "committed" {
				if v := svcRoute(p, site, r.Epoch, routeMoving, "cloud:standard", tierStandard, ""); v.code != 200 {
					t.Fatal(v.raw)
				}
			}
			if step == "failedAll" {
				if v := svcRoute(p, site, r.Epoch+1, routePhone, deviceA, tierStandard, "login_required"); v.code != 200 {
					t.Fatal(v.raw)
				}
				pageReport(t, p, deviceA, nil, nil)
			} else if step != "committed" && step != "moving" {
				if v := svcRoute(p, site, r.Epoch+1, routeCloud, "cloud:standard", tierStandard, ""); v.code != 200 {
					t.Fatal(v.raw)
				}
			}
			p.cloud.wg.Wait()
			end, _ := json.Marshal(map[string]any{"device_id": deviceA, "state": "done"})
			if step == "afterEnd" {
				if response := decode(do(p, personID, "POST", "/v2/handovers/"+ho+"/end", string(end))); response.code != 200 {
					t.Fatal(response.raw)
				}
				result(p, cid(3), deviceB, `{"ok":true,"outcome":"no browser is open"}`)
				got, _ := get(p, botID, cid(3), "0").body["result"].(map[string]any)
				if got["error"] != "routed_elsewhere" || routeOf(t, p, site).taskIndex(botID, "t1") < 0 {
					t.Fatalf("an old phone retired a completed transfer: %v", got)
				}
				return
			}
			if step == "otherBot" {
				check := &commandRecord{Action: "close", CloseAll: true, User: personID, Bot: botID + "x", Task: "t1"}
				if code, _ := p.closeConflict(check); code != "" {
					t.Fatalf("unrelated bot blocked: %s", code)
				}
				check.Bot, check.Task, check.CloseAll = botID, "sibling", false
				if code, _ := p.closeConflict(check); code != "" {
					t.Fatalf("independent tab blocked: %s", code)
				}
				return
			}
			if step == "queuedAll" {
				if a := ack(p, cid(3), deviceA); a.code != 409 {
					t.Fatalf("queued bulk close acknowledged %s", a.raw)
				}
			} else if step == "lateDevice" {
				result(p, cid(3), deviceB, `{"ok":true,"outcome":"no browser is open"}`)
			} else if step == "all" || step == "failedAll" {
				cloudCmd(p, cid(3), "close", "other", map[string]any{"all": true}, 30000)
			} else if step != "queued" {
				cloudCmd(p, cid(3), "close", "t1", nil, 30000)
			}
			p.cloud.wg.Wait()
			v := get(p, botID, cid(3), "0")
			got, _ := v.body["result"].(map[string]any)
			if got["error"] != "person_in_control" || got["ok"] == true || svc.forwarded(cid(3)) != 0 || (!early && api.commandEvents(cid(3)) > 0) {
				t.Fatalf("premature close: %v, forwarded %d, events %d", got, svc.forwarded(cid(3)), api.commandEvents(cid(3)))
			}
			if h := p.activeTaskHandOver(personID, botID, "t1"); h == nil || h.ID != ho || (step != "failedAll" && routeOf(t, p, site).taskIndex(botID, "t1") < 0) {
				t.Fatal("close stole the pending page")
			}
			if step == "moving" || step == "committed" || step == "failedAll" {
				return
			}
			if response := decode(do(p, personID, "POST", "/v2/handovers/"+ho+"/end", string(end))); response.code != 200 {
				t.Fatal(response.raw)
			}
			if len(p.readIDList(closeWaitsKey(personID, botID))) > 0 {
				t.Fatal("completed hand-over still indexed")
			}
			if code, _ := p.closeConflict(&commandRecord{Action: "close", CloseAll: true, User: personID, Bot: botID}); code != "" {
				t.Fatalf("bulk close still blocked after /end: %s", code)
			}
			cloudCmd(p, cid(4), "close", "t1", nil, 30000)
			p.cloud.wg.Wait()
			if svc.forwarded(cid(4)) != r.Epoch+2 {
				t.Fatal("normal close blocked after confirmation")
			}
		})
	}
}

func TestHandBackClaimedBulkCloseBeforeReturn(t *testing.T) {
	_, p, _ := cloudFirstSetup(t)
	site := "example.com"
	epoch, ho := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	// The device got permission before the person pressed Continue.
	// The close can still be queued behind other work in a different tab.
	cloudCmd(p, cid(3), "close", "t2", map[string]any{"all": true}, 30000)
	if a := ack(p, cid(3), deviceA); a.code != 200 {
		t.Fatal(a.raw)
	}
	body, _ := json.Marshal(map[string]any{"device_id": deviceA, "immediate": true, "require_cloud": true, "return_wait": ho, "return_snapshot": "new-phone-copy",
		"sites": []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "url": "https://www.example.com/account", "note": "Done"}}}}})
	commit := func() string {
		v := decode(do(p, personID, "POST", "/v2/cloud/commit", string(body)))
		if v.code != 200 {
			t.Fatal(v.raw)
		}
		p.cloud.wg.Wait()
		return v.raw
	}
	before := commit()
	if r := routeOf(t, p, site); r.State != routePhone || !p.pageOnPhone(personID, botID, "t1") || !strings.Contains(before, "refused") {
		t.Fatalf("return crossed a granted close: %v", before)
	}
	if got := result(p, cid(3), deviceA, `{"ok":false,"error":"interrupted"}`); got != 204 {
		t.Fatalf("legitimate close result %d", got)
	}
	after := commit()
	if r := routeOf(t, p, site); r.State != routeCommitted || r.ReturnWait != ho {
		t.Fatalf("finished close prevented retry: %v", after)
	}
}
