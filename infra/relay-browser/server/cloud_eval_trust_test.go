package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestEvalSiteAllowed(t *testing.T) {
	cases := []struct {
		patterns []string
		site     string
		url      string
		want     bool
	}{
		{nil, "example.com", "https://www.example.com/", false},
		{[]string{"*"}, "example.com", "https://www.example.com/", true},
		{[]string{"www.example.com"}, "example.com", "https://www.example.com/", true},
		{[]string{"example.com"}, "example.com", "https://www.example.com/", false},
		{[]string{"*.example.com"}, "example.com", "https://www.example.com/", true},
		{[]string{"*.example.com"}, "example.com", "https://example.com/", false},
		{[]string{"localhost:3000"}, "localhost", "http://localhost:3000/x", true},
		{[]string{"localhost:3000"}, "localhost", "http://localhost:4000/x", false},
		{[]string{"localhost"}, "localhost", "http://localhost:4000/x", true},
		{[]string{"example.com"}, "example.com", "", true}, // no page URL: the site itself stands in
		{[]string{"*.example.com"}, "other.example", "https://www.example.com/", true},
	}
	for _, c := range cases {
		if got := evalSiteAllowed(c.patterns, c.site, c.url); got != c.want {
			t.Errorf("evalSiteAllowed(%v, %q, %q) = %v, want %v", c.patterns, c.site, c.url, got, c.want)
		}
	}
}

// putAllowedBots: the phone's allowed_bots (and optionally trusted) PUT.
func putAllowedBots(t *testing.T, p *Plugin, body string) *responseView {
	t.Helper()
	v := decode(do(p, personID, "PUT", "/v2/cloud/allowed-bots", body))
	if v.code != 200 {
		t.Fatalf("allowed bots: %d %s", v.code, v.raw)
	}
	return v
}

// The trusted eval grant (Always Allow) stands only on a site EvalAllowedSites allows: the server's allowlist stays
// the boundary. A trusted away commit on an allowed site carries trusted=true; on a site outside the allowlist it
// carries no trusted grant. A phone commit's trusted flag is gated the same way; its per-site origins are kept.
func TestCloudTrustedEvalGrantNeedsAllowedSite(t *testing.T) {
	// Allowed site, away commit (missed ack): born trusted.
	api, p, svc := cloudSetup(t)
	api.config.EvalAllowedSites = "*.example.com"
	putAllowedBots(t, p, fmt.Sprintf(`{"device_id":%q,"bots":[%q],"trusted":[%q]}`, deviceA, botID, botID))
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	time.Sleep(p.ackWait + 100*time.Millisecond)
	if _, err := p.settle(cid(1)); err != nil {
		t.Fatal(err)
	}
	p.cloud.wg.Wait()
	r := routeOf(t, p, "example.com")
	if len(r.Tasks) != 1 || r.Tasks[0].Eval == nil || !r.Tasks[0].Eval.Trusted {
		t.Fatalf("away commit on an allowed site: %+v", r.Tasks)
	}
	if body := svc.last("/v1/committed"); body != nil {
		eval, _ := body["eval"].(map[string]any)
		if g, _ := eval[botID+"/t1"].(map[string]any); g == nil || g["trusted"] != true {
			t.Fatalf("committed eval grant: %v", body["eval"])
		}
	} else {
		t.Fatal("no /v1/committed call")
	}

	// Site outside EvalAllowedSites, away commit: no trusted grant.
	api2, p2, svc2 := cloudSetup(t)
	api2.config.EvalAllowedSites = "other.example"
	putAllowedBots(t, p2, fmt.Sprintf(`{"device_id":%q,"bots":[%q],"trusted":[%q]}`, deviceA, botID, botID))
	cloudCmd(p2, cid(2), "navigate", "t2", nav("example.com"), 5000)
	time.Sleep(p2.ackWait + 100*time.Millisecond)
	if _, err := p2.settle(cid(2)); err != nil {
		t.Fatal(err)
	}
	p2.cloud.wg.Wait()
	r2 := routeOf(t, p2, "example.com")
	if len(r2.Tasks) != 1 {
		t.Fatalf("away commit %+v", r2.Tasks)
	}
	if r2.Tasks[0].Eval != nil && r2.Tasks[0].Eval.Trusted {
		t.Fatalf("trusted grant on a site outside EvalAllowedSites: %+v", r2.Tasks[0].Eval)
	}
	if body := svc2.last("/v1/committed"); body != nil {
		if eval, _ := body["eval"].(map[string]any); eval != nil {
			if g, _ := eval[botID+"/t2"].(map[string]any); g != nil && g["trusted"] == true {
				t.Fatalf("committed eval grant: %v", body["eval"])
			}
		}
	}

	// Phone commit with trusted=true on a disallowed site: trusted cleared, origins kept.
	api3, p3, svc3 := cloudSetup(t)
	api3.config.EvalAllowedSites = "other.example"
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(), "allowed_bots": []string{botID},
		"sites": []map[string]any{{"site": "example.com", "tasks": []map[string]any{
			{"bot": botID, "task": "t1", "url": "https://www.example.com/",
				"eval": map[string]any{"trusted": true, "origins": []string{"https://www.example.com"}}}}}}})
	if v := decode(do(p3, personID, "POST", "/v2/cloud/commit", string(b))); v.code != 200 {
		t.Fatalf("commit: %d %s", v.code, v.raw)
	}
	p3.cloud.wg.Wait()
	r3 := routeOf(t, p3, "example.com")
	if len(r3.Tasks) != 1 || r3.Tasks[0].Eval == nil {
		t.Fatalf("committed task %+v", r3.Tasks)
	}
	if r3.Tasks[0].Eval.Trusted {
		t.Fatalf("trusted kept on a site outside EvalAllowedSites: %+v", r3.Tasks[0].Eval)
	}
	if len(r3.Tasks[0].Eval.Origins) != 1 || r3.Tasks[0].Eval.Origins[0] != "https://www.example.com" {
		t.Fatalf("origins changed: %+v", r3.Tasks[0].Eval)
	}
	if body := svc3.last("/v1/committed"); body != nil {
		eval, _ := body["eval"].(map[string]any)
		if g, _ := eval[botID+"/t1"].(map[string]any); g != nil && g["trusted"] == true {
			t.Fatalf("committed body kept trusted: %v", body["eval"])
		}
	}
	// On an allowed site the phone's trusted flag is kept.
	api4, p4, _ := cloudSetup(t)
	api4.config.EvalAllowedSites = "*.example.com"
	b4, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(), "allowed_bots": []string{botID},
		"sites": []map[string]any{{"site": "example.com", "tasks": []map[string]any{
			{"bot": botID, "task": "t1", "url": "https://www.example.com/", "eval": map[string]any{"trusted": true, "origins": []string{}}}}}}})
	if v := decode(do(p4, personID, "POST", "/v2/cloud/commit", string(b4))); v.code != 200 {
		t.Fatalf("commit: %d %s", v.code, v.raw)
	}
	p4.cloud.wg.Wait()
	if r := routeOf(t, p4, "example.com"); len(r.Tasks) != 1 || r.Tasks[0].Eval == nil || !r.Tasks[0].Eval.Trusted {
		t.Fatalf("trusted dropped on an allowed site: %+v", r.Tasks)
	}
}

// The phone's trusted list (Always Allow) is stored only for bots in allowed_bots, survives a PUT of other fields,
// and a bot leaving allowed_bots loses its trusted mark.
func TestCloudAllowedBotsTrustedList(t *testing.T) {
	_, p, _ := cloudSetup(t)
	if v := putAllowedBots(t, p, fmt.Sprintf(`{"device_id":%q,"bots":[%q],"trusted":[%q,%q]}`, deviceA, botID, botID, otherID)); !strings.Contains(v.raw, `"trusted":["`+botID+`"]`) {
		t.Fatalf("trusted view: %s", v.raw)
	}
	if v := putAllowedBots(t, p, fmt.Sprintf(`{"device_id":%q,"tasks":[]}`, deviceA)); !strings.Contains(v.raw, `"trusted":["`+botID+`"]`) {
		t.Fatalf("trusted kept on a PUT without the field: %s", v.raw)
	}
	allowBots(t, p) // bots empty: trusted goes with the bot
	if v := decode(do(p, personID, "GET", "/v2/cloud/allowed-bots", "")); !strings.Contains(v.raw, `"trusted":[]`) {
		t.Fatalf("trusted after the bot left bots: %s", v.raw)
	}
}

// A bot the phone allows again (Always Allow or a fresh consent) loses its ask-next mark, both from PUT allowed-bots
// and from a commit's allowed_bots.
func TestCloudAllowedBotsClearsAskNext(t *testing.T) {
	_, p, _ := cloudSetup(t)
	p.markAskNext(personID, botID)
	if v := decode(do(p, personID, "GET", "/v2/cloud/routes", "")); !strings.Contains(v.raw, `"ask_next":["`+botID+`"]`) {
		t.Fatalf("ask next: %s", v.raw)
	}
	putAllowedBots(t, p, fmt.Sprintf(`{"device_id":%q,"bots":[%q]}`, deviceA, botID))
	if v := decode(do(p, personID, "GET", "/v2/cloud/routes", "")); !strings.Contains(v.raw, `"ask_next":[]`) {
		t.Fatalf("ask next after PUT allowed-bots: %s", v.raw)
	}
	p.markAskNext(personID, botID)
	if v := commit(p, deviceA, "example.com", []string{"t1"}, nil, nil); v.code != 200 {
		t.Fatalf("commit: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	if v := decode(do(p, personID, "GET", "/v2/cloud/routes", "")); !strings.Contains(v.raw, `"ask_next":[]`) {
		t.Fatalf("ask next after commit: %s", v.raw)
	}
}

// The phone's last WebSocket closes while a command it claimed is running: after the grace the cloud takes the site
// over, commits it (away) and answers the command app_backgrounded with cloud_continues.
func TestCloudWebSocketClosedDuringClaimHandsSiteToCloud(t *testing.T) {
	api, p, svc := cloudSetup(t)
	api.config.EvalAllowedSites = "*.example.com"
	putAllowedBots(t, p, fmt.Sprintf(`{"device_id":%q,"bots":[%q],"trusted":[%q]}`, deviceA, botID, botID))
	now := time.Now()
	p.now = func() time.Time { return now }
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	if a := ack(p, cid(1), deviceA); a.code != 200 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	if code := result(p, cid(1), deviceA, `{"ok":true}`); code >= 300 {
		t.Fatalf("result: %d", code)
	}
	now = now.Add(time.Second)
	p.OnWebSocketConnect("ws-1", personID)
	cloudCmd(p, cid(2), "click", "t1", map[string]any{"index": 1}, 30000)
	if a := ack(p, cid(2), deviceA); a.code != 200 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	if rec := recordOf(t, p, cid(2)); rec.State != stateClaimed || rec.Device != deviceA {
		t.Fatalf("claimed %+v", rec)
	}
	// The WebSocket is still up: nothing moves.
	if _, err := p.settle(cid(2)); err != nil {
		t.Fatal(err)
	}
	if rec := recordOf(t, p, cid(2)); rec.State != stateClaimed {
		t.Fatalf("settled while connected: %+v", rec)
	}
	// The WebSocket closes: before the grace nothing moves either.
	p.OnWebSocketDisconnect("ws-1", personID)
	now = now.Add(cloudGoneGrace - 100*time.Millisecond)
	if _, err := p.settle(cid(2)); err != nil {
		t.Fatal(err)
	}
	if rec := recordOf(t, p, cid(2)); rec.State != stateClaimed {
		t.Fatalf("took over before the grace: %+v", rec)
	}
	now = now.Add(200 * time.Millisecond)
	if _, err := p.settle(cid(2)); err != nil {
		t.Fatal(err)
	}
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if r.State != routeCommitted || !r.Away || len(r.Tasks) != 1 {
		t.Fatalf("route after the WebSocket closed: %+v", r)
	}
	if r.Tasks[0].Eval == nil || !r.Tasks[0].Eval.Trusted {
		t.Fatalf("away commit's eval grant: %+v", r.Tasks[0].Eval)
	}
	v := get(p, botID, cid(2), "0")
	if !strings.Contains(v.raw, `"error":"app_backgrounded"`) || !strings.Contains(v.raw, `"cloud_continues":true`) {
		t.Fatalf("answer: %s", v.raw)
	}
	if svc.count("/v1/committed") == 0 {
		t.Fatal("no away commit reached the service")
	}
}

// A reconnect inside the grace cancels the "device gone" check: the command stays claimed by the phone.
func TestCloudWebSocketReconnectWithinGraceKeepsClaim(t *testing.T) {
	_, p, _ := cloudSetup(t)
	now := time.Now()
	p.now = func() time.Time { return now }
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	if a := ack(p, cid(1), deviceA); a.code != 200 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	if code := result(p, cid(1), deviceA, `{"ok":true}`); code >= 300 {
		t.Fatalf("result: %d", code)
	}
	now = now.Add(time.Second)
	p.OnWebSocketConnect("ws-1", personID)
	cloudCmd(p, cid(2), "click", "t1", map[string]any{"index": 1}, 30000)
	if a := ack(p, cid(2), deviceA); a.code != 200 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	p.OnWebSocketDisconnect("ws-1", personID)
	now = now.Add(time.Second)
	p.OnWebSocketConnect("ws-2", personID)
	now = now.Add(cloudGoneGrace + time.Second)
	if _, err := p.settle(cid(2)); err != nil {
		t.Fatal(err)
	}
	p.cloud.wg.Wait()
	if rec := recordOf(t, p, cid(2)); rec.State != stateClaimed {
		t.Fatalf("reconnect inside the grace took the site over: %+v", rec)
	}
	if r, _, _ := p.readRoute(personID, site); r != nil && r.State != routePhone {
		t.Fatalf("route moved: %+v", r)
	}
}
