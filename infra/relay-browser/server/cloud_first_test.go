package main

// Cloud-first (docs/relay-cloud-first.md, plugin 0.22.0): the default, against the fake service.

import (
	"encoding/json"
	"fmt"
	"github.com/mattermost/mattermost/server/public/model"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// cloudFirstSetup: the default configuration (on by default, cloud-first), the bot allowed, and deviceA reporting a
// cloud-first build with no pages.
func cloudFirstSetup(t *testing.T) (*fakeAPI, *Plugin, *fakeService) {
	svc := newFakeService(t)
	api := onlineAPI()
	cfg := cloudCfg(svc.srv.URL)
	cfg.CloudPhoneFirst, cfg.CloudOffByDefault = false, false
	api.config.cloudConfig = cfg
	p := newV2(api)
	p.ackWait = 2 * time.Second
	p.cloud.retryBase = 20 * time.Millisecond
	p.cloud.releaseWait = 50 * time.Millisecond
	if s := decode(do(p, personID, "GET", "/v2/cloud/settings", "")); s.body["active"] != true || s.body["cloud_first"] != true {
		t.Fatalf("not on by default: %s", s.raw)
	}
	allowBots(t, p, botID)
	pageReport(t, p, deviceA, nil, nil)
	return api, p, svc
}

// pageReport: the device's page report (PUT /v2/cloud/allowed-bots with pages, visible sites and its features).
func pageReport(t *testing.T, p *Plugin, device string, pages []reportedPage, visible []string) {
	t.Helper()
	if pages == nil {
		pages = []reportedPage{}
	}
	if visible == nil {
		visible = []string{}
	}
	b, _ := json.Marshal(map[string]any{"device_id": device, "pages": pages, "visible_sites": visible, "features": []string{"cloud_first"}})
	if v := decode(do(p, personID, "PUT", "/v2/cloud/allowed-bots", string(b))); v.code != 200 {
		t.Fatalf("report: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
}

func lastEvent(api *fakeAPI, id string) map[string]any {
	api.mu.Lock()
	defer api.mu.Unlock()
	var out map[string]any
	for i, e := range api.events {
		if strings.HasPrefix(e, "command>") && api.payloads[i]["id"] == id {
			out = api.payloads[i]
		}
	}
	return out
}

func TestCloudFirstDefaults(t *testing.T) {
	svc := newFakeService(t)
	api := onlineAPI()
	cfg := cloudCfg(svc.srv.URL)
	cfg.CloudPhoneFirst, cfg.CloudOffByDefault = false, false
	api.config.cloudConfig = cfg
	p := newV2(api)
	s := decode(do(p, personID, "GET", "/v2/cloud/settings", ""))
	if s.body["enabled"] != true || s.body["default_on"] != true || s.body["set_by_person"] != false || s.body["admin_on"] != false ||
		s.body["cloud_first"] != true || s.body["active"] != true {
		t.Fatalf("defaults: %s", s.raw)
	}
	c := decode(do(p, personID, "GET", "/v2/config", "")).body["cloud"].(map[string]any)
	if c["default_on"] != true || c["cloud_first"] != true {
		t.Fatalf("config: %v", c)
	}
	// The person's off stays off.
	if v := decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":false}`)); v.body["enabled"] != false || v.body["default_on"] != true {
		t.Fatalf("off: %s", v.raw)
	}
	// Off by default: only the auto-on list.
	api.config.CloudOffByDefault = true
	if s := decode(do(p, otherID, "GET", "/v2/cloud/settings", "")); s.body["enabled"] != false || s.body["default_on"] != false {
		t.Fatalf("off by default: %s", s.raw)
	}
	api.config.CloudAutoOnUsers = otherID
	if s := decode(do(p, otherID, "GET", "/v2/cloud/settings", "")); s.body["enabled"] != true || s.body["admin_on"] != true {
		t.Fatalf("auto-on: %s", s.raw)
	}
	// The allowlist still gates.
	api.config.CloudAllowedUsers = "someone"
	if s := decode(do(p, personID, "GET", "/v2/cloud/settings", "")); s.body["allowed"] != false || s.body["active"] != false {
		t.Fatalf("allowlist: %s", s.raw)
	}
}

func TestCloudFirstStartsInTheCloud(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "open", "t1", nav(site), 5000)
	p.cloud.wg.Wait()
	if n := api.commandEvents(cid(1)); n != 0 {
		t.Fatalf("published to the phone %d times", n)
	}
	rec := recordOf(t, p, cid(1))
	if rec.State != stateHeld {
		t.Fatalf("not held: %+v", rec)
	}
	r := routeOf(t, p, site)
	if r.State != routeCommitted || !r.CloudFirst || r.Reason != reasonStart || r.Origin != reasonStart || r.Device != "" ||
		r.taskIndex(botID, "t1") < 0 || r.HideAt > time.Now().UnixMilli()-9_000 {
		t.Fatalf("start route %+v", r)
	}
	c := svc.last("/v1/committed")
	if c == nil || c["need"] != true || c["cloud_first"] != true || fmt.Sprint(c["fresh"]) != "["+botID+"/t1]" {
		t.Fatalf("committed body %v", c)
	}
	// The phone may not un-fence a start (review #5).
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "sites": []string{site}})
	decode(do(p, personID, "POST", "/v2/cloud/unfence", string(b)))
	if r := routeOf(t, p, site); r.State != routeCommitted {
		t.Fatalf("un-fenced a start: %+v", r)
	}
	epoch := takeover(t, p, site)
	if svc.forwarded(cid(1)) != epoch {
		t.Fatal("not forwarded")
	}
	if rec := recordOf(t, p, cid(1)); rec.MoveNote != "" {
		t.Fatalf("a move note on a fresh open: %q", rec.MoveNote)
	}
	svcAck(p, cid(1), "cloud:standard", epoch)
	if v := svcResult(p, cid(1), `{"ok":true,"url":"https://www.example.com/start"}`); v.code != 204 {
		t.Fatalf("result %d %s", v.code, v.raw)
	}
	g := get(p, botID, cid(1), "0")
	if g.str("runs_on") != routeCloud {
		t.Fatalf("runs_on %s", g.raw)
	}
	// The next command runs there too.
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	p.cloud.wg.Wait()
	if svc.forwarded(cid(2)) != epoch || api.commandEvents(cid(2)) != 0 {
		t.Fatal("second command not in the cloud")
	}
	if rec := recordOf(t, p, cid(2)); rec.MoveNote != "" {
		t.Fatalf("move note on the second command: %q", rec.MoveNote)
	}
}

func TestCloudFirstNeedsAKnowingDevice(t *testing.T) {
	svc := newFakeService(t)
	api := onlineAPI()
	cfg := cloudCfg(svc.srv.URL)
	cfg.CloudPhoneFirst, cfg.CloudOffByDefault = false, false
	api.config.cloudConfig = cfg
	p := newV2(api)
	allowBots(t, p, botID)
	cloudCmd(p, cid(1), "open", "t1", nav("example.com"), 5000)
	p.cloud.wg.Wait()
	if api.commandEvents(cid(1)) != 1 {
		t.Fatal("an older build gets the command as before")
	}
	if r := routeOf(t, p, "example.com"); r.State != routePhone {
		t.Fatalf("committed for an older build: %+v", r)
	}
}

func TestCloudFirstFallbacks(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	// Kept on the phone.
	decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"kept_on_phone":["bank.example"]}`))
	cloudCmd(p, cid(1), "open", "t1", nav("bank.example"), 5000)
	if e := lastEvent(api, cid(1)); e == nil || e["cloud_fallback"] != "kept_on_phone" {
		t.Fatalf("kept: %v", e)
	}
	// Another task's page is on the phone on that site: one holder.
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t9", Site: "shop.example"}}, nil)
	cloudCmd(p, cid(2), "open", "t2", nav("shop.example"), 5000)
	if e := lastEvent(api, cid(2)); e == nil || e["cloud_fallback"] != "site_on_phone" {
		t.Fatalf("site on phone: %v", e)
	}
	// The person's own page on screen on that site.
	pageReport(t, p, deviceA, nil, []string{"https://news.example/a"})
	cloudCmd(p, cid(3), "open", "t3", nav("news.example"), 5000)
	if e := lastEvent(api, cid(3)); e == nil || e["cloud_fallback"] != "site_on_phone" {
		t.Fatalf("visible own page: %v", e)
	}
	pageReport(t, p, deviceA, nil, nil)
	// A bot the person has not allowed: the phone asks first, then returns the page.
	allowBots(t, p)
	cloudCmd(p, cid(4), "open", "t4", nav("example.com"), 5000)
	if e := lastEvent(api, cid(4)); e == nil || e["cloud_first"] != true || e["cloud_fallback"] != nil {
		t.Fatalf("consent first: %v", e)
	}
	allowBots(t, p, botID)
	// The cloud does not answer.
	svc.srv.Close()
	p.cloud.health = nil
	cloudCmd(p, cid(5), "open", "t5", nav("other.example"), 5000)
	if e := lastEvent(api, cid(5)); e == nil || e["cloud_fallback"] != "cloud_unavailable" {
		t.Fatalf("unavailable: %v", e)
	}
}

func TestCloudFirstFailedStartPublishesOnce(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "open", "t1", nav(site), 30000)
	r := routeOf(t, p, site)
	if v := svcRoute(p, site, r.Epoch, routeMoving, "cloud:standard", tierStandard, ""); v.code != 200 {
		t.Fatalf("moving %s", v.raw)
	}
	if v := svcRoute(p, site, r.Epoch+1, routePhone, "", tierStandard, "cloud_full"); v.code != 200 {
		t.Fatalf("failed %s", v.raw)
	}
	p.cloud.wg.Wait()
	rec := recordOf(t, p, cid(1))
	if rec.State != stateSent || rec.Target != "" || !rec.Fallback {
		t.Fatalf("not published as a fallback: %+v", rec)
	}
	if e := lastEvent(api, cid(1)); e == nil || e["cloud_fallback"] != "cloud_full" {
		t.Fatalf("event %v", e)
	}
	if r := routeOf(t, p, site); r.FullAt == 0 || r.PendingTakeback {
		t.Fatalf("route after cloud_full %+v", r)
	}
	// No ack: never committed away again (review #1).
	time.Sleep(p.ackWait + 100*time.Millisecond)
	if _, err := p.settle(cid(1)); err != nil {
		t.Fatal(err)
	}
	p.cloud.wg.Wait()
	if r := routeOf(t, p, site); r.State != routePhone {
		t.Fatalf("looped back to the cloud: %+v", r)
	}
	// A new task on the site within the minute starts on the phone.
	cloudCmd(p, cid(2), "open", "t2", nav(site), 5000)
	if e := lastEvent(api, cid(2)); e == nil || e["cloud_fallback"] != "cloud_full" {
		t.Fatalf("back-off: %v", e)
	}
	// refused: 24 hours.
	cloudCmd(p, cid(3), "open", "t3", nav("refuse.example"), 5000)
	r = routeOf(t, p, "refuse.example")
	svcRoute(p, "refuse.example", r.Epoch, routePhone, "", tierStandard, "refused")
	p.cloud.wg.Wait()
	if r := routeOf(t, p, "refuse.example"); r.RefusedAt == 0 {
		t.Fatalf("no refused memory %+v", r)
	}
	cloudCmd(p, cid(4), "open", "t4", nav("refuse.example"), 5000)
	if e := lastEvent(api, cid(4)); e == nil || e["cloud_fallback"] != "refused" {
		t.Fatalf("refused memory: %v", e)
	}
}

// cloudHandOver: t1 runs in the cloud and hands over there (the service's result, then its give-back).
func cloudHandOver(t *testing.T, p *Plugin, site string) (int64, string) {
	t.Helper()
	return cloudHandOverForAgent(t, p, site, false)
}

func cloudHandOverForAgent(t *testing.T, p *Plugin, site string, review bool) (int64, string) {
	t.Helper()
	cloudCmd(p, cid(1), "open", "t1", nav(site), 5000)
	epoch := takeover(t, p, site)
	svcAck(p, cid(1), "cloud:standard", epoch)
	svcResult(p, cid(1), `{"ok":true,"url":"https://www.`+site+`/login"}`)
	b, _ := json.Marshal(map[string]any{"id": cid(2), "user_id": personID, "channel_id": channelID,
		"action": "hand_over", "task": "t1", "task_title": "t1", "timeout_ms": 5000,
		"args": map[string]any{"reason": "Войдите в аккаунт"}, "supports_return_review": review})
	do(p, botID, "POST", "/v2/commands?wait=0", string(b))
	p.cloud.wg.Wait()
	svcAck(p, cid(2), "cloud:standard", epoch)
	if v := svcResult(p, cid(2), `{"ok":true,"handover_id":"`+cid(2)+`","handover_kind":"hand_over"}`); v.code != 204 {
		t.Fatalf("hand-over result %d %s", v.code, v.raw)
	}
	return epoch, cid(2)
}

func TestCloudFirstHandOverPending(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	site := "example.com"
	epoch, ho := cloudHandOver(t, p, site)
	posts := api.postMessages()
	if len(posts) == 0 || !strings.Contains(posts[len(posts)-1], "просит вас на example.com: Войдите в аккаунт. Откройте Relay") {
		t.Fatalf("the DM %q", posts)
	}
	// Before the give-back reaches the route: commands already wait (review #4).
	cloudCmd(p, cid(3), "snapshot", "t1", nil, 5000)
	g := get(p, botID, cid(3), "0")
	res, _ := g.body["result"].(map[string]any)
	if res["error"] != "needs_person" || res["handover_pending"] != true || res["handover_id"] != ho || svc.forwarded(cid(3)) != 0 {
		t.Fatalf("pending answer %s", g.raw)
	}
	// The service gives the site back for the hand-over: a take-back with the card, tasks kept.
	if v := svcRoute(p, site, epoch, routePhone, "", tierStandard, ""); v.code != 200 {
		t.Fatalf("give-back %s", v.raw)
	}
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if !r.PendingTakeback || r.taskIndex(botID, "t1") < 0 || r.Tasks[0].Handover == nil {
		t.Fatalf("give-back route %+v", r)
	}
	// Another task on the site meanwhile: the phone's (it is about to hold the site).
	cloudCmd(p, cid(4), "open", "t2", nav(site), 5000)
	if e := lastEvent(api, cid(4)); e == nil || e["cloud_fallback"] != "site_on_phone" {
		t.Fatalf("other task: %v", e)
	}
	if r := routeOf(t, p, site); !r.PendingTakeback {
		t.Fatal("the pending take-back was overwritten")
	}
	// The phone took the page: person_in_control from then on.
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	cloudCmd(p, cid(5), "click", "t1", map[string]any{"index": 2}, 5000)
	g = get(p, botID, cid(5), "0")
	if res, _ := g.body["result"].(map[string]any); res["error"] != "person_in_control" || res["handover_id"] != ho {
		t.Fatalf("in control %s", g.raw)
	}
	// Done: the hand-over ends; the next command is not refused.
	b, _ := json.Marshal(map[string]any{"state": "done", "device_id": deviceA})
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+ho+"/end", string(b))); v.code != 200 {
		t.Fatalf("end %d %s", v.code, v.raw)
	}
	if p.activeTaskHandOver(personID, botID, "t1") != nil {
		t.Fatal("still active")
	}
	cloudCmd(p, cid(6), "snapshot", "t1", nil, 5000)
	if res, _ := get(p, botID, cid(6), "0").body["result"].(map[string]any); res != nil && res["error"] == "needs_person" {
		t.Fatalf("refused after the end: %v", res)
	}
}

func TestCloudFirstReturnCommit(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	site := "example.com"
	// t1's page is on the phone (a hand-over there); the person tapped Done: the phone returns it at once.
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	ack(p, cid(1), deviceA)
	result(p, cid(1), deviceA, `{"ok":true,"url":"https://www.example.com/start"}`)
	pageReport(t, p, deviceA, nil, nil)
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(), "immediate": true,
		"sites": []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "title": "t1",
			"url": "https://www.example.com/account", "note": "The person had the page for 42s and tapped Done."}}}},
		"allowed_bots": []string{botID}})
	if v := decode(do(p, personID, "POST", "/v2/cloud/commit", string(b))); v.code != 200 {
		t.Fatalf("commit %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if r.State != routeCommitted || r.Reason != reasonReturn || r.Origin != reasonReturn || !r.CloudFirst || r.HideAt > time.Now().UnixMilli()-9_000 {
		t.Fatalf("return route %+v", r)
	}
	if c := svc.last("/v1/committed"); c == nil || c["need"] != true {
		t.Fatalf("committed %v", c)
	}
	// The phone's un-fence does not pull it back.
	ub, _ := json.Marshal(map[string]any{"device_id": deviceA, "sites": []string{site}})
	decode(do(p, personID, "POST", "/v2/cloud/unfence", string(ub)))
	if routeOf(t, p, site).State != routeCommitted {
		t.Fatal("un-fenced a return")
	}
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	epoch := takeover(t, p, site)
	if svc.forwarded(cid(2)) != epoch || api.commandEvents(cid(2)) != 0 {
		t.Fatal("not in the cloud")
	}
	if rec := recordOf(t, p, cid(2)); !strings.HasPrefix(rec.MoveNote, "The person had the page for 42s and tapped Done. The page moved to the cloud") {
		t.Fatalf("note %q", rec.MoveNote)
	}
	svcAck(p, cid(2), "cloud:standard", epoch)
	svcResult(p, cid(2), `{"ok":true}`)
	if t2 := p.readCloudTask(personID, botID, "t1"); t2 == nil || t2.PersonNote != "" || t2.MovedTo != "" {
		t.Fatalf("note kept after delivery: %+v", t2)
	}
}

func TestCloudFirstIdleEndAndRestart(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "open", "t1", nav(site), 5000)
	epoch := takeover(t, p, site)
	svcAck(p, cid(1), "cloud:standard", epoch)
	svcResult(p, cid(1), `{"ok":true,"url":"https://www.example.com/a"}`)
	// Idle: the service closes the page and gives the state back; no page reopens on the phone.
	b, _ := json.Marshal(map[string]any{"user_id": personID, "site": site, "from_epoch": epoch, "to": "phone", "device": "",
		"tier": tierStandard, "reason": "idle_end"})
	if v := svcReq(p, "POST", "/v2/cloud/svc/route", string(b), cloudSecret); v.code != 200 {
		t.Fatalf("idle_end %s", v.raw)
	}
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if !r.PendingTakeback || len(r.Tasks) != 0 {
		t.Fatalf("state-only give-back %+v", r)
	}
	// The task's next command starts it in the cloud again at its last address.
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	p.cloud.wg.Wait()
	if api.commandEvents(cid(2)) != 0 {
		t.Fatal("sent to a phone with no page")
	}
	r = routeOf(t, p, site)
	if r.State != routeCommitted || r.Reason != reasonStart || r.Tasks[0].URL != "https://www.example.com/a" || len(r.Fresh) != 0 {
		t.Fatalf("restart %+v", r)
	}
	epoch = takeover(t, p, site)
	if svc.forwarded(cid(2)) != epoch {
		t.Fatal("not forwarded")
	}
	if rec := recordOf(t, p, cid(2)); !strings.Contains(rec.MoveNote, "reopened at https://www.example.com/a") {
		t.Fatalf("reopen note %q", rec.MoveNote)
	}
	// A restart of the service gives the site back with cloud_restarted: a held command restarts the task in the
	// cloud instead of reaching a phone with no page.
	cloudCmd(p, cid(3), "snapshot", "t1", nil, 5000)
	p.cloud.wg.Wait()
	b, _ = json.Marshal(map[string]any{"user_id": personID, "site": site, "from_epoch": epoch, "to": "phone", "device": "",
		"tier": tierStandard, "reason": "cloud_restarted", "failed": "cloud_restarted"})
	svcReq(p, "POST", "/v2/cloud/svc/route", string(b), cloudSecret)
	p.cloud.wg.Wait()
	if api.commandEvents(cid(3)) != 0 {
		t.Fatal("published after the restart")
	}
	if r := routeOf(t, p, site); r.State != routeCommitted || len(r.Tasks) != 1 {
		t.Fatalf("not restarted %+v", r)
	}
}

func TestCloudFirstTakeBack(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "open", "t1", nav(site), 5000)
	epoch := takeover(t, p, site)
	svcAck(p, cid(1), "cloud:standard", epoch)
	svcResult(p, cid(1), `{"ok":true}`)
	// Already in the cloud: answered by the plugin.
	cloudCmd(p, cid(2), "take_back", "t1", nil, 5000)
	if res, _ := get(p, botID, cid(2), "0").body["result"].(map[string]any); res["ok"] != true || res["runs_on"] != routeCloud {
		t.Fatalf("already: %v", res)
	}
	// A hand-over no device took: ended, and the task starts in the cloud again.
	cloudCmd(p, cid(3), "hand_over", "t1", map[string]any{"reason": "sign in"}, 5000)
	p.cloud.wg.Wait()
	svcAck(p, cid(3), "cloud:standard", epoch)
	svcResult(p, cid(3), `{"ok":true,"handover_id":"`+cid(3)+`","handover_kind":"hand_over"}`)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	cloudCmd(p, cid(4), "take_back", "t1", nil, 5000)
	p.cloud.wg.Wait()
	res, _ := get(p, botID, cid(4), "0").body["result"].(map[string]any)
	if res["ok"] != true || res["moved"] != true {
		t.Fatalf("take back pending: %v", res)
	}
	if h, _, _ := p.readHandOver(cid(3)); h == nil || h.State != "done" || h.Auto != "agent" {
		t.Fatalf("hand-over %+v", h)
	}
	if r := routeOf(t, p, site); r.State != routeCommitted || r.Reason != reasonStart {
		t.Fatalf("not restarted %+v", r)
	}
	// The page is with the person on the phone: the phone gets it (and needs the feature).
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t5", Site: "shop.example"}}, nil)
	cloudCmd(p, cid(5), "take_back", "t5", nil, 5000)
	if api.commandEvents(cid(5)) != 1 {
		t.Fatal("take_back not published to the phone")
	}
	if featureFor["take_back"] != "cloud_take_back" {
		t.Fatal("take_back needs its device feature")
	}
	_ = svc
}

func TestCloudFirstStopEndsTheHandOver(t *testing.T) {
	_, p, _ := cloudFirstSetup(t)
	_, ho := cloudHandOver(t, p, "example.com")
	b, _ := json.Marshal(map[string]any{"bot": botID, "task": "t1"})
	if v := decode(do(p, personID, "POST", "/v2/cloud/stop", string(b))); v.code != 200 {
		t.Fatalf("stop %d %s", v.code, v.raw)
	}
	if h, _, _ := p.readHandOver(ho); h == nil || h.State != "stopped" {
		t.Fatalf("hand-over not stopped: %+v", h)
	}
	if p.activeTaskHandOver(personID, botID, "t1") != nil {
		t.Fatal("index kept")
	}
}

func TestCloudFirstHandOverViewSaysWhere(t *testing.T) {
	_, p, _ := cloudFirstSetup(t)
	site := "example.com"
	epoch, ho := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	// The phone returned the page, then ended the hand-over.
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(), "immediate": true,
		"sites":        []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "title": "t1", "url": "https://www.example.com/"}}}},
		"allowed_bots": []string{botID}})
	decode(do(p, personID, "POST", "/v2/cloud/commit", string(b)))
	e, _ := json.Marshal(map[string]any{"state": "done", "auto": "done_url"})
	decode(do(p, personID, "POST", "/v2/handovers/"+ho+"/end", string(e)))
	v := decode(do(p, botID, "GET", "/v2/handovers/"+ho, ""))
	if v.str("runs_on") != routeCloud || v.str("auto") != "done_url" || v.str("state") != "done" {
		t.Fatalf("view %s", v.raw)
	}
}

func TestCloudFirstStartCarriesTheReportedGrant(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	api.config.EvalAllowedSites = "*" // the trusted grant only stands on an allowed site
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "features": []string{"cloud_first"},
		"grants": map[string]any{botID: map[string]any{"trusted": true, "origins": []string{}}}})
	if v := decode(do(p, personID, "PUT", "/v2/cloud/allowed-bots", string(b))); v.code != 200 {
		t.Fatalf("report %d %s", v.code, v.raw)
	}
	cloudCmd(p, cid(1), "open", "t1", nav("example.com"), 5000)
	p.cloud.wg.Wait()
	c := svc.last("/v1/committed")
	ev, _ := c["eval"].(map[string]any)
	if g, _ := ev[botID+"/t1"].(map[string]any); g == nil || g["trusted"] != true {
		t.Fatalf("the start carries no grant: %v", c["eval"])
	}
}

// Review 2, #1: after the hand-over's give-back, the page is being restored on the phone before any report names it:
// a command then is the person's (person_in_control), never a start commit that pulls the page back under them.
func TestCloudFirstPageArrivingIsOnThePhone(t *testing.T) {
	_, p, svc := cloudFirstSetup(t)
	site := "example.com"
	epoch, ho := cloudHandOver(t, p, site)
	if v := svcRoute(p, site, epoch, routePhone, "", tierStandard, ""); v.code != 200 {
		t.Fatalf("give-back %s", v.raw)
	}
	p.cloud.wg.Wait()
	adopt, _ := json.Marshal(map[string]any{"device_id": deviceA, "site": site, "epoch": routeOf(t, p, site).Epoch})
	if v := decode(do(p, personID, "POST", "/v2/cloud/adopted", string(adopt))); v.code != 200 {
		t.Fatalf("adopt %s", v.raw)
	}
	r := routeOf(t, p, site)
	if len(r.Tasks) != 0 || !contains(r.Arriving, botID+"/t1") {
		t.Fatalf("arriving %+v", r)
	}
	commits := svc.count("/v1/committed")
	cloudCmd(p, cid(7), "snapshot", "t1", nil, 5000)
	res, _ := get(p, botID, cid(7), "0").body["result"].(map[string]any)
	if res["error"] != "person_in_control" || res["handover_id"] != ho {
		t.Fatalf("while restoring: %v", res)
	}
	if svc.count("/v1/committed") != commits || routeOf(t, p, site).State != routePhone {
		t.Fatal("a start commit pulled the page back")
	}
	// A report long after the restore began that does not name the page: it never came.
	p.now = func() time.Time { return time.Now().Add(20 * time.Second) }
	pageReport(t, p, deviceA, nil, nil)
	if p.pageOnPhone(personID, botID, "t1") {
		t.Fatal("still arriving after a report without it")
	}
}

// Review 2, #11: take_back while the phone's return commit is landing: the page is on its way to the cloud.
func TestCloudFirstTakeBackDuringReturn(t *testing.T) {
	_, p, _ := cloudFirstSetup(t)
	site := "example.com"
	epoch, _ := cloudHandOver(t, p, site)
	if v := svcRoute(p, site, epoch, routePhone, "", tierStandard, ""); v.code != 200 {
		t.Fatalf("give-back %s", v.raw)
	}
	p.cloud.wg.Wait()
	adopt, _ := json.Marshal(map[string]any{"device_id": deviceA, "site": site, "epoch": routeOf(t, p, site).Epoch})
	decode(do(p, personID, "POST", "/v2/cloud/adopted", string(adopt)))
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(), "immediate": true,
		"sites": []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "title": "t1",
			"url": "https://www.example.com/account", "note": "The person tapped Done."}}}},
		"allowed_bots": []string{botID}, "pages": []any{}, "features": []string{"cloud_first"}})
	if v := decode(do(p, personID, "POST", "/v2/cloud/commit", string(b))); v.code != 200 {
		t.Fatalf("commit %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	cloudCmd(p, cid(8), "take_back", "t1", nil, 5000)
	res, _ := get(p, botID, cid(8), "0").body["result"].(map[string]any)
	if res["ok"] != true || res["runs_on"] != routeCloud {
		t.Fatalf("take_back during the return: %v", res)
	}
	if p.activeTaskHandOver(personID, botID, "t1") == nil {
		t.Fatal("the plugin ended the hand-over the phone ends after its commit")
	}
}

func TestValidDoneURL(t *testing.T) {
	for s, want := range map[string]bool{
		"https://example.com/done*": true, "http://localhost:8080/x": true, "https://*.example.com/ok": true,
		"https://*": false, "http*": false, "https://*/x": false, "javascript:alert(1)": false, "": false, "https://com": false,
	} {
		if validDoneURL(s) != want {
			t.Errorf("validDoneURL(%q) != %v", s, want)
		}
	}
}

// The hand-over's give-back no device adopted (Relay in the background): the page is on no phone, so take_back ends
// the request and restarts the task in the cloud at once (found in the integrated run: client_unavailable).
func TestCloudFirstTakeBackOfAnUnadoptedGiveBack(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	site := "example.com"
	epoch, _ := cloudHandOver(t, p, site)
	if v := svcRoute(p, site, epoch, routePhone, "", tierStandard, ""); v.code != 200 {
		t.Fatalf("give-back %s", v.raw)
	}
	p.cloud.wg.Wait()
	if r := routeOf(t, p, site); !r.PendingTakeback || len(r.Arriving) != 0 {
		t.Fatalf("an unadopted give-back is not arriving: %+v", r)
	}
	api.status = model.StatusOffline // Relay in the background: Mattermost says offline
	cloudCmd(p, cid(9), "take_back", "t1", nil, 5000)
	res, _ := get(p, botID, cid(9), "0").body["result"].(map[string]any)
	if res["ok"] != true || res["runs_on"] != routeCloud || res["handover_ended"] != true {
		t.Fatalf("take_back: %v", res)
	}
}

// A cloud-first start posts no "continues in the cloud" DM (the default place for pages; review of the real-model run).
func TestCloudFirstStartPostsNoCloudNote(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	before := len(api.postMessages())
	cloudCmd(p, cid(1), "open", "t1", nav("example.com"), 5000)
	takeover(t, p, "example.com")
	p.cloud.wg.Wait()
	for _, m := range api.postMessages()[before:] {
		if strings.Contains(m, "continues in the cloud") {
			t.Fatalf("a start posted %q", m)
		}
	}
}

func TestCloudFirstStalledStartReturnsOnce(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "open", "t1", nav(site), 30000)
	p.cloud.wg.Wait()
	waiting := routeOf(t, p, site)
	if waiting.State != routeCommitted || waiting.Origin != reasonStart {
		t.Fatalf("no start: %+v", waiting)
	}
	if p.sweepRoute(waiting).State != routeCommitted {
		t.Fatal("gave up before the start deadline")
	}
	p.cloud.movingLimit = time.Millisecond
	time.Sleep(5 * time.Millisecond)
	p.sweepPerson(personID)
	p.sweepRoute(waiting)
	p.cloud.wg.Wait()
	after := routeOf(t, p, site)
	if after.State != routePhone || after.Failed != "cloud_unavailable" || len(after.Tasks) != 0 || after.PendingTakeback {
		t.Fatalf("stuck: %+v", after)
	}
	if api.commandEvents(cid(1)) != 1 || lastEvent(api, cid(1))["cloud_fallback"] != "cloud_unavailable" {
		t.Fatal("failed to publish exactly one local fallback")
	}
	if v := svcRoute(p, site, waiting.Epoch, routeMoving, "cloud:standard", tierStandard, ""); v.code != 409 {
		t.Fatalf("late worker status %d", v.code)
	}
}
func TestCloudSweepSkipsHideAndStaleStart(t *testing.T) {
	_, p, _ := cloudFirstSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "open", "t1", nav(site), 30000)
	p.cloud.wg.Wait()
	waiting := routeOf(t, p, site)
	if !waiting.CloudFirst {
		t.Fatal("expected cloud-first")
	}
	p.cloud.movingLimit = time.Millisecond
	time.Sleep(5 * time.Millisecond)
	hide := *waiting
	hide.Origin = "hide"
	if p.sweepRoute(&hide).State != routeCommitted {
		t.Fatal("normal hide must keep its grace period")
	}
	if v := svcRoute(p, site, waiting.Epoch, routeMoving, "cloud:standard", tierStandard, ""); v.code != 200 {
		t.Fatalf("move %d", v.code)
	}
	if p.sweepRoute(waiting).State != routeMoving {
		t.Fatal("a stale sweep overwrote the new owner")
	}
	p.cloud.wg.Wait()
}

func TestCloudFirstCommitFailureDoesNotWaitForSweep(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	site := "example.com"
	svc.setFail(true)
	cloudCmd(p, cid(1), "open", "t1", nav(site), 30000)
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if r.State != routePhone || r.Failed != "cloud_unavailable" || r.PendingTakeback || len(r.Tasks) > 0 {
		t.Fatalf("did not release: %+v", r)
	}
	if api.commandEvents(cid(1)) != 1 || lastEvent(api, cid(1))["cloud_fallback"] != "cloud_unavailable" {
		t.Fatal("expected exactly one local fallback")
	}
}
func TestCloudFirstLostResponseDoesNotReclaimLiveTab(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "open", "t1", nav(site), 30000)
	p.cloud.wg.Wait()
	waiting := routeOf(t, p, site)
	epoch := takeover(t, p, site)
	p.releaseIncompleteRoute(waiting, "cloud_unavailable")
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if r.State != routeCloud || r.Epoch != epoch || api.commandEvents(cid(1)) != 0 {
		t.Fatalf("late failure moved an active page %+v", r)
	}
}

func TestDeviceReportsNeverWakeAnEarlierTaskSite(t *testing.T) {
	api, p, svc := cloudFirstSetup(t)
	for i, action := range []string{"widget_report", "app_report"} {
		for j, task := range []string{"", "earlier"} {
			site := "shop.example"
			p.setTaskSite(personID, botID, task, site, nil)
			if got, _ := cloudCommandSite(action, nil, site); got != "" {
				t.Fatalf("%s inherited %s", action, got)
			}
			id := cid(10 + i*2 + j)
			v := cloudCmd(p, id, action, task, map[string]any{"post_id": channelID}, 5000)
			p.cloud.wg.Wait()
			if api.commandEvents(id) != 1 || svc.forwarded(id) != 0 || svc.last("/v1/committed") != nil {
				t.Fatalf("%s did not remain on the device: %s", action, v.raw)
			}
			if ct := p.readCloudTask(personID, botID, task); ct == nil || ct.Site != site {
				t.Fatal("diagnostics modified the original website")
			}
		}
	}
}

func TestProtectedCloudReturnNeverPublishesHeldActionsOnFailure(t *testing.T) {
	for _, failure := range []string{"refused", "cloud_full", "unavailable", "cloud_restarted"} {
		t.Run(failure, func(t *testing.T) {
			api, p, svc := cloudFirstSetup(t)
			site := "example.com"
			epoch, ho := cloudHandOver(t, p, site)
			svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
			p.cloud.wg.Wait()
			pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
			body, _ := json.Marshal(map[string]any{"device_id": deviceA, "immediate": true, "require_cloud": true, "return_wait": ho,
				"sites": []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "url": "https://www.example.com/account", "note": "Done."}}}}})
			if v := decode(do(p, personID, "POST", "/v2/cloud/commit", string(body))); v.code != 200 {
				t.Fatal(v.raw)
			}
			p.cloud.wg.Wait()
			r := routeOf(t, p, site)
			if anyHandOver(r.Tasks) {
				t.Fatal("the old request would pull the page back")
			}
			if !r.RequireCloud || r.State != routeCommitted {
				t.Fatalf("missing guard %+v", r)
			}
			cloudCmd(p, cid(3), "snapshot", "t1", nil, 5000)
			if api.commandEvents(cid(3)) != 0 {
				t.Fatal("published while committed")
			}
			if v := svcRoute(p, site, r.Epoch, routeMoving, "", tierStandard, ""); v.code != 200 {
				t.Fatal(v.raw)
			}
			cloudCmd(p, cid(4), "click", "t1", map[string]any{"index": 1}, 5000)
			if v := svcRoute(p, site, r.Epoch+1, routePhone, deviceA, tierStandard, failure); v.code != 200 {
				t.Fatal(v.raw)
			}
			p.cloud.wg.Wait()
			for _, id := range []string{cid(3), cid(4)} {
				view := get(p, botID, id, "0")
				res, _ := view.body["result"].(map[string]any)
				if api.commandEvents(id) != 0 || svc.forwarded(id) != 0 || res["error"] != "person_in_control" || res["handover_id"] != ho {
					t.Fatalf("unsafe fallback %s", view.raw)
				}
			}
			if h := p.activeTaskHandOver(personID, botID, "t1"); h == nil || h.ID != ho {
				t.Fatal("released a failed hand-over")
			}
			pageReport(t, p, deviceA, nil, nil)
			for i, act := range []string{"take_back", "open", "snapshot"} {
				id := cid(10 + i)
				cloudCmd(p, id, act, "t1", nav("elsewhere.test"), 5000)
				resp := get(p, botID, id, "0")
				result, _ := resp.body["result"].(map[string]any)
				if result["error"] != "person_in_control" || api.commandEvents(id) != 0 {
					t.Fatalf("missing handset bypassed guard via %s: %s", act, resp.raw)
				}
			}
			if v := decode(do(p, personID, "POST", "/v2/cloud/commit", string(body))); v.code != 200 {
				t.Fatal(v.raw)
			}
			p.cloud.wg.Wait()
			cloudCmd(p, cid(5), "snapshot", "t1", nil, 5000)
			retry := takeover(t, p, site)
			if svc.forwarded(cid(5)) != retry || api.commandEvents(cid(5)) != 0 || routeOf(t, p, site).RequireCloud {
				t.Fatal("failed to resume in cloud")
			}
		})
	}
}

func TestUnclaimedPageDeliveryPreservesTheCommand(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	var tc testClock
	tc.install(p)
	p.ackWait = 8 * time.Second
	site := "example.com"
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	id := cid(42)
	cloudCmd(p, id, "open", "t1", nav(site), 20000)
	initial := recordOf(t, p, id)
	p.redeliverUnclaimed(initial)
	if api.commandEvents(id) != 1 {
		t.Fatal("retried immediately")
	}
	tc.advance(2100 * time.Millisecond)
	for range 3 {
		p.redeliverUnclaimed(initial)
	}
	if api.commandEvents(id) != 2 {
		t.Fatal("missing or duplicate redelivery")
	}
	tc.advance(3 * time.Second)
	p.redeliverUnclaimed(recordOf(t, p, id))
	later := recordOf(t, p, id)
	if api.commandEvents(id) != 3 || later.AckBy != initial.AckBy || later.Deadline != initial.Deadline || later.Rebroadcasts != 2 {
		t.Fatal("delivery changed command identity or timing")
	}
	ack(p, id, deviceA)
	p.redeliverUnclaimed(later)
	if api.commandEvents(id) != 3 {
		t.Fatal("retried a claim")
	}
}

func TestWidgetReportsDoNotChangeLiveActivity(t *testing.T) {
	for _, name := range []string{"widget_report", "app_report"} {
		c := activityContent{Site: "old.example"}
		if liveOnCommand(&liveActivity{}, &c, liveEvent{action: name, at: time.Now()}) != liveNone || c.Updated != 0 || c.Site != "old.example" {
			t.Fatal("a diagnostic event replaced browser progress")
		}
	}
}

func TestFailedTakeOverKeepsThePersonUntilTheirOwnDecision(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	site := "example.com"
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	cloudCmd(p, cid(1), "open", "t1", nav(site), 5000)
	ack(p, cid(1), deviceA)
	result(p, cid(1), deviceA, `{"ok":true,"url":"https://www.example.com/account"}`)
	wait := "pc-my-takeover-test-1234"
	build := func(id string, extra bool) string {
		tasks := []map[string]any{{"bot": botID, "task": "t1", "url": "https://www.example.com/account", "note": "Returning after Take Over."}}
		if extra {
			tasks = append(tasks, map[string]any{"bot": "invalid", "task": "other"})
		}
		b, _ := json.Marshal(map[string]any{"device_id": deviceA, "immediate": true, "require_cloud": true, "return_wait": id,
			"sites": []map[string]any{{"site": site, "tasks": tasks}}})
		return string(b)
	}
	decode(do(p, personID, "POST", "/v2/cloud/commit", build(wait, true)))
	if rt := routeOf(t, p, site); rt.State != routePhone {
		t.Fatal("accepted a partial site")
	}
	decode(do(p, personID, "POST", "/v2/cloud/commit", build(wait, false)))
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if !r.RequireCloud || r.ReturnWait != wait {
		t.Fatalf("unprotected %+v", r)
	}
	svcRoute(p, site, r.Epoch, routeMoving, "", tierStandard, "")
	svcRoute(p, site, r.Epoch+1, routePhone, deviceA, tierStandard, "refused")
	pageReport(t, p, deviceA, nil, nil)
	for i, action := range []string{"take_back", "snapshot", "open"} {
		id := cid(10 + i)
		cloudCmd(p, id, action, "t1", nav("different.example"), 5000)
		resp := get(p, botID, id, "0")
		res, _ := resp.body["result"].(map[string]any)
		if api.commandEvents(id) != 0 || res["error"] != "person_in_control" || res["handover_kind"] != kindTakeOver {
			t.Fatalf("takeover guard bypassed %s", resp.raw)
		}
	}
	for _, device := range []string{"", "another-device"} {
		b, _ := json.Marshal(map[string]any{"device_id": device, "state": "browser_closed"})
		if v := decode(do(p, personID, "POST", "/v2/handovers/"+wait+"/end", string(b))); v.code != 409 {
			t.Fatalf("another phone ended a protected return: %s", v.raw)
		}
	}
	body, _ := json.Marshal(map[string]any{"device_id": deviceA, "state": "done"})
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+wait+"/end", string(body))); v.code != 200 {
		t.Fatal(v.raw)
	}
	if p.activeTaskHandOver(personID, botID, "t1") != nil {
		t.Fatal("explicit choice did not release this wait")
	}
}

func TestProtectedCloudReturnBlocksTakeBackDuringHealthProbe(t *testing.T) {
	api, p, _ := cloudFirstSetup(t)
	site := "example.com"
	epoch, ho := cloudHandOver(t, p, site)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	p.cloud.wg.Wait()
	pageReport(t, p, deviceA, []reportedPage{{Bot: botID, Task: "t1", Site: site}}, nil)
	started, release := make(chan struct{}), make(chan struct{})
	var seen, done sync.Once
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen.Do(func() { close(started) })
		<-release
		http.Error(w, "unavailable", http.StatusServiceUnavailable)
	}))
	defer probe.Close()
	defer done.Do(func() { close(release) })
	api.config.CloudStandardURL = probe.URL
	body, _ := json.Marshal(map[string]any{"device_id": deviceA, "immediate": true, "require_cloud": true, "return_wait": ho, "pages": []reportedPage{},
		"sites": []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "url": "https://www.example.com/account", "note": "Answer"}}}}})
	finished := make(chan struct{})
	go func() { defer close(finished); decode(do(p, personID, "POST", "/v2/cloud/commit", string(body))) }()
	select {
	case <-started:
	case <-time.After(3 * time.Second):
		t.Fatal("probe did not start")
	}
	if !p.pageOnPhone(personID, botID, "t1") {
		t.Fatal("the page report was cleared before admission")
	}
	cloudCmd(p, cid(18), "take_back", "t1", nil, 5000)
	res, _ := get(p, botID, cid(18), "0").body["result"].(map[string]any)
	if res["error"] != "person_in_control" {
		t.Fatalf("take_back crossed a pending probe: %v", res)
	}
	done.Do(func() { close(release) })
	<-finished
	if !p.pageOnPhone(personID, botID, "t1") || p.activeTaskHandOver(personID, botID, "t1") == nil {
		t.Fatal("a rejected commit lost its page report or wait")
	}
}
