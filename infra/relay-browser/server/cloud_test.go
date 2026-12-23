package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const cloudSecret = "s3cret-for-tests"

// fakeService is a cloud service (both tiers): it records the plugin's calls and keeps the forwarded commands.
type fakeService struct {
	srv      *httptest.Server
	mu       sync.Mutex
	fail     bool
	calls    []svcCall
	commands []svcCommand
}

type svcCall struct {
	path string
	body map[string]any
}

type svcCommand struct {
	id    string
	epoch int64
}

func newFakeService(t *testing.T) *fakeService {
	s := &fakeService{}
	s.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && r.URL.Path == "/health" {
			_, _ = w.Write([]byte(`{"ok":true}`))
			return
		}
		if r.Header.Get(cloudSecretHeader) != cloudSecret {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		body := map[string]any{}
		_ = json.NewDecoder(r.Body).Decode(&body)
		s.mu.Lock()
		defer s.mu.Unlock()
		s.calls = append(s.calls, svcCall{path: r.URL.Path, body: body})
		if s.fail {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		if r.URL.Path == "/v1/commands" {
			cmd, _ := body["command"].(map[string]any)
			id, _ := cmd["id"].(string)
			epoch, _ := body["epoch"].(float64)
			s.commands = append(s.commands, svcCommand{id: id, epoch: int64(epoch)})
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	t.Cleanup(s.srv.Close)
	return s
}

func (s *fakeService) setFail(v bool) {
	s.mu.Lock()
	s.fail = v
	s.mu.Unlock()
}

func (s *fakeService) count(path string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, c := range s.calls {
		if c.path == path {
			n++
		}
	}
	return n
}

func (s *fakeService) last(path string) map[string]any {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := len(s.calls) - 1; i >= 0; i-- {
		if s.calls[i].path == path {
			return s.calls[i].body
		}
	}
	return nil
}

// forwarded: the epoch the command was last forwarded at (0: never).
func (s *fakeService) forwarded(id string) int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := len(s.commands) - 1; i >= 0; i-- {
		if s.commands[i].id == id {
			return s.commands[i].epoch
		}
	}
	return 0
}

func (s *fakeService) take(pick func(n int) int) (svcCommand, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.commands) == 0 {
		return svcCommand{}, false
	}
	i := pick(len(s.commands))
	c := s.commands[i]
	s.commands = append(s.commands[:i], s.commands[i+1:]...)
	return c, true
}

// cloudCfg: the phone-first model of docs/relay-cloud-handoff.md, off by default (these tests pin that it still holds
// with CloudPhoneFirst and CloudOffByDefault on); cloud_first_test.go runs the default, cloud-first.
func cloudCfg(url string) cloudConfig {
	return cloudConfig{CloudHandoffEnabled: true, CloudStandardURL: url, CloudReliableURL: url, CloudServiceSecret: cloudSecret,
		CloudStandardRunsCommands: true, CloudPhoneFirst: true, CloudOffByDefault: true}
}

// cloudSetup: a plugin with the cloud browser offered and on for personID.
func cloudSetup(t *testing.T) (*fakeAPI, *Plugin, *fakeService) {
	svc := newFakeService(t)
	api := onlineAPI()
	api.config.cloudConfig = cloudCfg(svc.srv.URL)
	p := newV2(api)
	p.ackWait = 2 * time.Second
	p.cloud.retryBase = 20 * time.Millisecond
	p.cloud.releaseWait = 50 * time.Millisecond
	if v := decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":true}`)); v.code != 200 || v.body["active"] != true {
		t.Fatalf("settings: %d %s", v.code, v.raw)
	}
	allowBots(t, p, botID)
	return api, p, svc
}

// allowBots: the phone's list of bots that may drive pages without asking (PUT /v2/cloud/allowed-bots).
func allowBots(t *testing.T, p *Plugin, bots ...string) {
	t.Helper()
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "bots": append([]string{}, bots...)})
	if v := decode(do(p, personID, "PUT", "/v2/cloud/allowed-bots", string(b))); v.code != 200 {
		t.Fatalf("allowed bots: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
}

func cloudCmd(p *Plugin, id, action, task string, args map[string]any, timeoutMS int) *responseView {
	if args == nil {
		args = map[string]any{}
	}
	b, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": action, "args": args,
		"timeout_ms": timeoutMS, "task": task, "task_title": task})
	return decode(do(p, botID, "POST", "/v2/commands?wait=0", string(b)))
}

func cid(n int) string { return fmt.Sprintf("c10d0000-aaaa-4bbb-8ccc-%012d", n) }

func svcReq(p *Plugin, method, path, body, secret string) *responseView {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	if secret != "" {
		r.Header.Set(cloudSecretHeader, secret)
	}
	w := httptest.NewRecorder()
	p.ServeHTTP(nil, w, r)
	return decode(w)
}

func svcRoute(p *Plugin, site string, from int64, to, device, tier, failed string) *responseView {
	b, _ := json.Marshal(map[string]any{"user_id": personID, "site": site, "from_epoch": from, "to": to, "device": device,
		"tier": tier, "reason": "test", "failed": failed})
	return svcReq(p, "POST", "/v2/cloud/svc/route", string(b), cloudSecret)
}

func svcAck(p *Plugin, id, device string, epoch int64) *responseView {
	return svcReq(p, "POST", "/v2/cloud/svc/commands/"+id+"/ack", fmt.Sprintf(`{"device":%q,"epoch":%d}`, device, epoch), cloudSecret)
}

func svcResult(p *Plugin, id, body string) *responseView {
	return svcReq(p, "POST", "/v2/cloud/svc/commands/"+id+"/result", body, cloudSecret)
}

func routeOf(t *testing.T, p *Plugin, site string) *cloudRoute {
	t.Helper()
	r, _, err := p.readRoute(personID, site)
	if err != nil || r == nil {
		t.Fatalf("route %s: %v", site, err)
	}
	return r
}

func recordOf(t *testing.T, p *Plugin, id string) *commandRecord {
	t.Helper()
	r, _, err := p.readCommand(id)
	if err != nil || r == nil {
		t.Fatalf("record %s: %v", id, err)
	}
	return r
}

func (a *fakeAPI) commandEvents(id string) int {
	a.mu.Lock()
	defer a.mu.Unlock()
	n := 0
	for i, e := range a.events {
		if strings.HasPrefix(e, "command>") && a.payloads[i]["id"] == id {
			n++
		}
	}
	return n
}

func (a *fakeAPI) resolvedCount(id string) int {
	a.mu.Lock()
	defer a.mu.Unlock()
	n := 0
	for i, e := range a.events {
		if strings.HasPrefix(e, "resolved>") && a.payloads[i]["id"] == id {
			n++
		}
	}
	return n
}

func (a *fakeAPI) routeEvents() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	n := 0
	for _, e := range a.events {
		if strings.HasPrefix(e, "cloud_route>") {
			n++
		}
	}
	return n
}

func commit(p *Plugin, device, site string, tasks []string, interrupted []map[string]any, released []string) *responseView {
	var ts []map[string]any
	for _, task := range tasks {
		ts = append(ts, map[string]any{"bot": botID, "task": task, "title": task, "url": "https://www." + site + "/"})
	}
	b, _ := json.Marshal(map[string]any{"device_id": device, "hide_at": time.Now().UnixMilli(),
		"sites": []map[string]any{{"site": site, "tasks": ts}}, "interrupted": interrupted, "released": released,
		"allowed_bots": []string{botID}})
	return decode(do(p, personID, "POST", "/v2/cloud/commit", string(b)))
}

func nav(site string) map[string]any { return map[string]any{"url": "https://www." + site + "/start"} }

// takeover: committed → moving → cloud through the service's route calls; the final epoch.
func takeover(t *testing.T, p *Plugin, site string) int64 {
	t.Helper()
	r := routeOf(t, p, site)
	v := svcRoute(p, site, r.Epoch, routeMoving, "cloud:standard", tierStandard, "")
	if v.code != 200 {
		t.Fatalf("moving: %d %s", v.code, v.raw)
	}
	v = svcRoute(p, site, r.Epoch+1, routeCloud, "cloud:standard", tierStandard, "")
	if v.code != 200 {
		t.Fatalf("cloud: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	return r.Epoch + 2
}

// MARK: settings, config, ticket, site, secret

func TestCloudSettingsAndConfig(t *testing.T) {
	svc := newFakeService(t)
	api := onlineAPI()
	p := newV2(api)
	cfg := decode(do(p, personID, "GET", "/v2/config", ""))
	cloud, _ := cfg.body["cloud"].(map[string]any)
	if cloud["available"] != false || strings.Contains(cfg.raw, featureCloudHandoff) {
		t.Fatalf("off: %s", cfg.raw)
	}
	if v := decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":true}`)); v.code != 403 || v.str("error") != "cloud_not_allowed" {
		t.Fatalf("put while off: %d %s", v.code, v.raw)
	}
	// A secret but no tier, or tiers but no secret: still off.
	api.config.cloudConfig = cloudConfig{CloudHandoffEnabled: true, CloudServiceSecret: cloudSecret}
	if p.config().cloudAvailable() {
		t.Fatal("available without a tier")
	}
	api.config.cloudConfig = cloudCfg(svc.srv.URL)
	api.config.CloudStandardRunsCommands = false
	cfg = decode(do(p, personID, "GET", "/v2/config", ""))
	cloud, _ = cfg.body["cloud"].(map[string]any)
	if cloud["available"] != true || cloud["allowed"] != true || cloud["auto_on"] != false || cloud["standard_runs_commands"] != false ||
		!strings.Contains(cfg.raw, `"cloud_handoff"`) || len(cloud["tiers"].([]any)) != 2 {
		t.Fatalf("on: %s", cfg.raw)
	}
	s := decode(do(p, personID, "GET", "/v2/cloud/settings", ""))
	if s.body["enabled"] != false || s.str("tier") != tierAuto || s.body["set_by_person"] != false || s.body["active"] != false {
		t.Fatalf("defaults: %s", s.raw)
	}
	if v := decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"tier":"fast"}`)); v.code != 400 {
		t.Fatalf("bad tier: %d", v.code)
	}
	v := decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":true,"tier":"reliable","kept_on_phone":["https://www.Bank.example/x","bank.example","", "lab.127.0.0.1.sslip.io"]}`))
	if v.code != 200 || v.body["enabled"] != true || v.str("tier") != tierReliable || v.body["set_by_person"] != true || v.body["active"] != true {
		t.Fatalf("put: %d %s", v.code, v.raw)
	}
	if kept := v.body["kept_on_phone"].([]any); len(kept) != 2 || kept[0] != "bank.example" || kept[1] != "127.0.0.1.sslip.io" {
		t.Fatalf("kept %v", kept)
	}
	// The allowlist leaves the person out.
	api.config.CloudAllowedUsers = "uooo, someone"
	if v := decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":true}`)); v.code != 403 {
		t.Fatalf("not allowed: %d %s", v.code, v.raw)
	}
	if cfg := decode(do(p, personID, "GET", "/v2/config", "")); cfg.body["cloud"].(map[string]any)["allowed"] != false {
		t.Fatalf("allowed: %s", cfg.raw)
	}
	if p.cloudPersonFor(personID).active() {
		t.Fatal("active while not allowed")
	}
	api.config.CloudAllowedUsers = "uooo\n" + personID
	if !p.cloudPersonFor(personID).active() {
		t.Fatal("allowed by id")
	}
	// Auto-on: on for the other person until they turn it off.
	api.config.CloudAllowedUsers = ""
	api.config.CloudAutoOnUsers = "@UOOO"
	s = decode(do(p, otherID, "GET", "/v2/cloud/settings", ""))
	if s.body["enabled"] != true || s.body["admin_on"] != true || s.body["set_by_person"] != false {
		t.Fatalf("auto-on: %s", s.raw)
	}
	if cfg := decode(do(p, otherID, "GET", "/v2/config", "")); cfg.body["cloud"].(map[string]any)["auto_on"] != true {
		t.Fatalf("config auto_on: %s", cfg.raw)
	}
	s = decode(do(p, otherID, "PUT", "/v2/cloud/settings", `{"enabled":false}`))
	if s.body["enabled"] != false || s.body["admin_on"] != true || s.body["set_by_person"] != true {
		t.Fatalf("turned off: %s", s.raw)
	}
}

func TestCloudTicket(t *testing.T) {
	svc := newFakeService(t)
	api := onlineAPI()
	api.config.cloudConfig = cloudCfg(svc.srv.URL)
	api.config.CloudStandardRunsCommands = false
	api.config.CloudPublicReliableURL = "wss://cloud.example/"
	p := newV2(api)
	if v := decode(do(p, personID, "POST", "/v2/cloud/ticket", `{"device_id":"`+deviceA+`"}`)); v.code != 403 || v.str("error") != "cloud_off" {
		t.Fatalf("off: %d %s", v.code, v.raw)
	}
	decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":true}`))
	if v := decode(do(p, personID, "POST", "/v2/cloud/ticket", `{"device_id":"a.b"}`)); v.code != 400 {
		t.Fatalf("bad device: %d", v.code)
	}
	before := time.Now().UnixMilli()
	v := decode(do(p, personID, "POST", "/v2/cloud/ticket", `{"device_id":"`+deviceA+`"}`))
	if v.code != 200 || v.str("tier") != tierReliable || v.str("service_url") != "wss://cloud.example" {
		t.Fatalf("ticket: %d %s", v.code, v.raw)
	}
	exp := int64(v.body["expires_at"].(float64))
	if exp < before+cloudTicketTTL.Milliseconds()-1000 || exp > time.Now().UnixMilli()+cloudTicketTTL.Milliseconds() {
		t.Fatalf("expires_at %d", exp)
	}
	parts := strings.Split(v.str("ticket"), ".")
	if len(parts) != 5 || parts[0] != "v1" || parts[1] != personID || parts[2] != deviceA || parts[3] != fmt.Sprint(exp) {
		t.Fatalf("ticket %q", v.str("ticket"))
	}
	mac := hmac.New(sha256.New, []byte(cloudSecret))
	mac.Write([]byte(strings.Join(parts[:4], ".")))
	if parts[4] != base64.RawURLEncoding.EncodeToString(mac.Sum(nil)) {
		t.Fatalf("signature %q", parts[4])
	}
	// The gate passed: Automatic is Standard (its public URL falls back to the plugin's).
	api.config.CloudStandardRunsCommands = true
	if v := decode(do(p, personID, "POST", "/v2/cloud/ticket", `{"device_id":"`+deviceA+`"}`)); v.str("tier") != tierStandard || v.str("service_url") != svc.srv.URL {
		t.Fatalf("standard: %s", v.raw)
	}
	// An explicit Standard choice with only Reliable configured goes Reliable.
	api.config.CloudStandardURL = ""
	decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"tier":"standard"}`))
	if v := decode(do(p, personID, "POST", "/v2/cloud/ticket", `{"device_id":"`+deviceA+`"}`)); v.str("tier") != tierReliable {
		t.Fatalf("fallback: %s", v.raw)
	}
}

func TestCloudSiteRule(t *testing.T) {
	for in, want := range map[string]string{
		"https://github.com/a/b":                "github.com",
		"https://gist.GitHub.com/x":             "github.com",
		"http://www.bbc.co.uk/news":             "bbc.co.uk",
		"https://lab.127.0.0.1.sslip.io:8443/x": "127.0.0.1.sslip.io",
		"http://a.b.10.0.0.7.nip.io/":           "10.0.0.7.nip.io",
		"http://app-127-0-0-1.sslip.io/":        "app-127-0-0-1.sslip.io",
		"http://127-0-0-1.sslip.io/":            "127-0-0-1.sslip.io",
		"http://spa.localtest.me:3000/":         "localtest.me",
		"http://127.0.0.1:8080/":                "127.0.0.1",
		"http://[::1]:8080/":                    "::1",
		"http://localhost:3000/":                "localhost",
		"https://user.github.io/":               "user.github.io",
		"relayapp://app/index.html":             "",
		"about:blank":                           "",
		"https://flights.example./search?q=x#y": "flights.example",
	} {
		if got := siteOfURL(in); got != want {
			t.Errorf("%s → %q, want %q", in, got, want)
		}
	}
}

func TestCloudServiceSecret(t *testing.T) {
	_, p, _ := cloudSetup(t)
	for _, secret := range []string{"", "wrong", cloudSecret + "x"} {
		if v := svcReq(p, "GET", "/v2/cloud/svc/presence?user_id="+personID, "", secret); v.code != 403 {
			t.Fatalf("secret %q: %d", secret, v.code)
		}
	}
	// A session does not stand in for the secret.
	if v := decode(do(p, personID, "GET", "/v2/cloud/svc/presence?user_id="+personID, "")); v.code != 403 {
		t.Fatalf("session: %d", v.code)
	}
	v := svcReq(p, "GET", "/v2/cloud/svc/presence?user_id="+personID, "", cloudSecret)
	if v.code != 200 || v.body["online"] != true {
		t.Fatalf("presence: %d %s", v.code, v.raw)
	}
	// Routes outside svc still need the session.
	if v := svcReq(p, "GET", "/v2/cloud/routes", "", cloudSecret); v.code != 401 {
		t.Fatalf("routes without a session: %d", v.code)
	}
	// An empty configured secret refuses everything.
	p2 := newV2(&fakeAPI{config: configuration{cloudConfig: cloudConfig{CloudHandoffEnabled: true, CloudStandardURL: "http://x"}}})
	if v := svcReq(p2, "GET", "/v2/cloud/svc/presence?user_id="+personID, "", ""); v.code != 403 {
		t.Fatalf("empty secret: %d", v.code)
	}
}

func TestCloudPresence(t *testing.T) {
	api, p, _ := cloudSetup(t)
	api.status = model.StatusOffline
	if v := svcReq(p, "GET", "/v2/cloud/svc/presence?user_id="+personID, "", cloudSecret); v.body["online"] != false {
		t.Fatalf("offline: %s", v.raw)
	}
	decode(do(p, personID, "POST", "/v2/presence", `{"device_id":"`+deviceA+`"}`))
	v := svcReq(p, "GET", "/v2/cloud/svc/presence?user_id="+personID, "", cloudSecret)
	if v.body["online"] != true || v.body["last_seen"].(float64) < float64(time.Now().Add(-time.Minute).UnixMilli()) {
		t.Fatalf("after /v2/presence: %s", v.raw)
	}
	p.now = func() time.Time { return time.Now().Add(16 * time.Second) }
	if v := svcReq(p, "GET", "/v2/cloud/svc/presence?user_id="+personID, "", cloudSecret); v.body["online"] != false {
		t.Fatalf("16 s later: %s", v.raw)
	}
}

// MARK: commit, held, unfence

// A command sent but unclaimed at the commit is held (the device's ack is refused), a new one is held without being
// published, the service is told; un-fencing publishes them again with their whole timeout.
func TestCloudCommitHoldsAndUnfencePublishes(t *testing.T) {
	api, p, svc := cloudSetup(t)
	site := "example.com"
	if v := cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000); v.code != 202 || v.str("runs_on") != routePhone {
		t.Fatalf("navigate: %d %s", v.code, v.raw)
	}
	ack(p, cid(1), deviceA)
	result(p, cid(1), deviceA, `{"ok":true,"url":"https://www.example.com/start"}`)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 3000)
	if api.commandEvents(cid(2)) != 1 || recordOf(t, p, cid(2)).Site != site {
		t.Fatalf("the snapshot was not published for the site: %+v", recordOf(t, p, cid(2)))
	}
	v := commit(p, deviceA, site, []string{"t1"}, nil, nil)
	routes := v.body["routes"].([]any)
	if v.code != 200 || len(routes) != 1 || routes[0].(map[string]any)["state"] != routeCommitted || routes[0].(map[string]any)["epoch"] != float64(1) {
		t.Fatalf("commit: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	if rec := recordOf(t, p, cid(2)); rec.State != stateHeld {
		t.Fatalf("sent at commit: %s", rec.State)
	}
	if a := ack(p, cid(2), deviceA); a.code != 409 || a.str("error") != "routed_elsewhere" {
		t.Fatalf("ack of a held command: %d %s", a.code, a.raw)
	}
	if svc.count("/v1/committed") != 1 || svc.count("/v1/need") < 1 {
		t.Fatalf("service calls: committed %d need %d", svc.count("/v1/committed"), svc.count("/v1/need"))
	}
	if c := svc.last("/v1/committed"); c["site"] != site || c["device"] != deviceA || c["epoch"] != float64(1) || c["tier"] != tierStandard {
		t.Fatalf("committed %v", c)
	}
	// A retry of the commit changes nothing.
	if v := commit(p, deviceA, site, []string{"t1"}, nil, nil); routeOf(t, p, site).Epoch != 1 || v.code != 200 {
		t.Fatalf("retry: %s", v.raw)
	}
	// Another device cannot commit it.
	if v := commit(p, deviceB, site, []string{"t1"}, nil, nil); !strings.Contains(v.raw, `"refused":"not_on_phone"`) {
		t.Fatalf("other device: %s", v.raw)
	}
	// A new command is held at once, not published; the view says so.
	nv := cloudCmd(p, cid(3), "click", "t1", map[string]any{"index": 3}, 2000)
	if nv.code != 202 || nv.str("state") != stateHeld || nv.body["held"] != true || api.commandEvents(cid(3)) != 0 {
		t.Fatalf("new held: %d %s events %d", nv.code, nv.raw, api.commandEvents(cid(3)))
	}
	// The held time does not eat the deadline.
	time.Sleep(300 * time.Millisecond)
	// Another device's unfence leaves it.
	decode(do(p, personID, "POST", "/v2/cloud/unfence", `{"device_id":"`+deviceB+`","sites":["`+site+`"]}`))
	if routeOf(t, p, site).State != routeCommitted {
		t.Fatal("another device unfenced it")
	}
	unfencedAt := time.Now()
	u := decode(do(p, personID, "POST", "/v2/cloud/unfence", `{"device_id":"`+deviceA+`","sites":["`+site+`"]}`))
	if u.code != 200 || !strings.Contains(u.raw, `"state":"phone"`) || routeOf(t, p, site).Epoch != 2 {
		t.Fatalf("unfence: %s", u.raw)
	}
	p.cloud.wg.Wait()
	if api.commandEvents(cid(3)) != 1 || api.commandEvents(cid(2)) != 2 {
		t.Fatalf("published again: %d %d", api.commandEvents(cid(3)), api.commandEvents(cid(2)))
	}
	rec := recordOf(t, p, cid(3))
	if rec.State != stateSent || rec.Deadline < unfencedAt.Add(2000*time.Millisecond).UnixMilli()-50 || rec.AckBy < unfencedAt.Add(2000*time.Millisecond).UnixMilli()-50 {
		t.Fatalf("windows not restarted: %+v (unfenced %d)", rec, unfencedAt.UnixMilli())
	}
	if svc.count("/v1/unfenced") != 1 {
		t.Fatal("the service was not told")
	}
	if a := ack(p, cid(3), deviceB); a.code != 200 {
		t.Fatalf("ack after unfence: %d %s", a.code, a.raw)
	}
	if api.routeEvents() < 2 {
		t.Fatalf("route events %d", api.routeEvents())
	}
}

// A held command waits at most the hold limit.
func TestCloudHeldExpires(t *testing.T) {
	_, p, _ := cloudSetup(t)
	p.cloud.holdLimit = 300 * time.Millisecond
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	p.maxWait = 2 * time.Second
	v := get(p, botID, cid(2), "2")
	if v.code != 200 || v.str("state") != stateExpired || v.str("error") != "timeout" {
		t.Fatalf("held past the limit: %d %s", v.code, v.raw)
	}
}

// interrupted → app_backgrounded with its phase; released → back to held, then forwarded on takeover.
func TestCloudCommitInterruptedAndReleased(t *testing.T) {
	_, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	cloudCmd(p, cid(2), "click", "t1", map[string]any{"index": 1}, 5000)
	ack(p, cid(1), deviceA)
	ack(p, cid(2), deviceA)
	commit(p, deviceA, site, []string{"t1"}, []map[string]any{{"id": cid(1), "phase": "delivering"}}, []string{cid(2)})
	v := get(p, botID, cid(1), "0")
	if v.str("state") != stateDone || !strings.Contains(v.raw, `"error":"app_backgrounded"`) || !strings.Contains(v.raw, `"phase":"delivering"`) ||
		!strings.Contains(v.raw, `"cloud_continues":true`) {
		t.Fatalf("interrupted: %s", v.raw)
	}
	if code := result(p, cid(1), deviceA, `{"ok":true}`); code != 409 {
		t.Fatalf("a late phone result: %d", code)
	}
	if rec := recordOf(t, p, cid(2)); rec.State != stateHeld || rec.Device != "" {
		t.Fatalf("released: %+v", rec)
	}
	epoch := takeover(t, p, site)
	if svc.forwarded(cid(2)) != epoch {
		t.Fatalf("released command not forwarded at %d (got %d)", epoch, svc.forwarded(cid(2)))
	}
}

// MARK: takeover, forwarding, the cloud's acks and results

func TestCloudTakeoverForwardsAndChecksHolder(t *testing.T) {
	api, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	ack(p, cid(1), deviceA)
	result(p, cid(1), deviceA, `{"ok":true,"url":"https://www.example.com/start"}`)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	// The service's compare-and-set: a stale epoch, and moving from phone, are refused.
	if v := svcRoute(p, site, 0, routeMoving, "cloud:standard", tierStandard, ""); v.code != 409 || v.str("error") != "epoch_moved" {
		t.Fatalf("stale epoch: %d %s", v.code, v.raw)
	}
	if v := svcRoute(p, "other.example", 0, routeMoving, "cloud:standard", tierStandard, ""); v.code != 409 || v.str("error") != "bad_transition" {
		t.Fatalf("moving from phone: %d %s", v.code, v.raw)
	}
	if v := svcRoute(p, site, 1, routeMoving, "cloud:standard", tierStandard, ""); v.code != 200 || v.body["route"].(map[string]any)["epoch"] != float64(2) {
		t.Fatalf("moving: %s", v.raw)
	}
	if rec := recordOf(t, p, cid(2)); rec.State != stateHeld {
		t.Fatalf("held while moving: %s", rec.State)
	}
	if posts := api.postMessages(); len(posts) != 0 {
		t.Fatalf("a note before the takeover: %q", posts)
	}
	v := svcRoute(p, site, 2, routeCloud, "cloud:standard", tierStandard, "")
	if v.code != 200 || v.body["route"].(map[string]any)["state"] != routeCloud {
		t.Fatalf("cloud: %s", v.raw)
	}
	p.cloud.wg.Wait()
	if posts := api.postMessages(); len(posts) != 1 || posts[0] != "ubbb continues in the cloud on example.com. To stop it, tap Stop in Relay or send /stop." {
		t.Fatalf("takeover note %q", posts)
	}
	if svc.forwarded(cid(2)) != 3 {
		t.Fatalf("not forwarded at epoch 3: %d", svc.forwarded(cid(2)))
	}
	if rec := recordOf(t, p, cid(2)); rec.State != stateSent || rec.Target != "cloud:standard" || rec.RouteEpoch != 3 {
		t.Fatalf("forwarded record %+v", rec)
	}
	// A phone, the wrong epoch, the wrong tier: refused.
	if a := ack(p, cid(2), deviceA); a.code != 409 || a.str("error") != "routed_elsewhere" {
		t.Fatalf("phone ack: %d %s", a.code, a.raw)
	}
	if a := svcAck(p, cid(2), "cloud:standard", 2); a.code != 409 || a.str("error") != "routed_elsewhere" {
		t.Fatalf("old epoch: %d %s", a.code, a.raw)
	}
	if a := svcAck(p, cid(2), "cloud:reliable", 3); a.code != 409 {
		t.Fatalf("other tier: %d %s", a.code, a.raw)
	}
	if a := svcReq(p, "POST", "/v2/cloud/svc/commands/"+cid(2)+"/ack", `{"device":"cloud:standard","epoch":3}`, "nope"); a.code != 403 {
		t.Fatalf("no secret: %d", a.code)
	}
	if r := svcResult(p, cid(2), `{"ok":true}`); r.code != 409 {
		t.Fatalf("a result before the claim: %d %s", r.code, r.raw)
	}
	if a := svcAck(p, cid(2), "cloud:standard", 3); a.code != 200 || a.body["remaining_ms"].(float64) < 3000 {
		t.Fatalf("ack: %d %s", a.code, a.raw)
	}
	if r := svcResult(p, cid(2), `{"ok":true,"url":"https://www.example.com/next","runs_on":"cloud","cloud_tier":"standard"}`); r.code != 204 {
		t.Fatalf("result: %d %s", r.code, r.raw)
	}
	g := get(p, botID, cid(2), "0")
	res, _ := g.body["result"].(map[string]any)
	if g.str("state") != stateDone || g.str("runs_on") != routeCloud || res["runs_on"] != routeCloud || res["cloud_tier"] != tierStandard ||
		!strings.HasPrefix(fmt.Sprint(res["note"]), "The page moved to the cloud and was reopened at https://www.example.com/start") {
		t.Fatalf("view: %s", g.raw)
	}
	// The next command goes straight to the cloud, without the note; the route's task follows the cloud's page.
	cloudCmd(p, cid(3), "click", "t1", map[string]any{"index": 2}, 5000)
	p.cloud.wg.Wait()
	if svc.forwarded(cid(3)) != 3 || api.commandEvents(cid(3)) != 0 {
		t.Fatalf("second command: forwarded %d, events %d", svc.forwarded(cid(3)), api.commandEvents(cid(3)))
	}
	svcAck(p, cid(3), "cloud:standard", 3)
	svcResult(p, cid(3), `{"ok":true}`)
	if g := get(p, botID, cid(3), "0"); strings.Contains(g.raw, "moved to") || !strings.Contains(g.raw, `"runs_on":"cloud"`) {
		t.Fatalf("second view: %s", g.raw)
	}
	r := routeOf(t, p, site)
	if len(r.Tasks) != 1 || r.Tasks[0].URL != "https://www.example.com/next" || r.Tasks[0].BotName != "ubbb" || r.Tasks[0].Channel != channelID {
		t.Fatalf("route task %+v", r.Tasks)
	}
	routes := decode(do(p, personID, "GET", "/v2/cloud/routes?device_id="+deviceA, ""))
	if list := routes.body["routes"].([]any); len(list) != 1 || list[0].(map[string]any)["state"] != routeCloud {
		t.Fatalf("routes: %s", routes.raw)
	}
	// A second takeover call (a retry) posts nothing more.
	svcRoute(p, site, 3, routeCloud, "cloud:standard", tierStandard, "")
	if len(api.postMessages()) != 1 {
		t.Fatalf("notes %q", api.postMessages())
	}
}

// The parity gate is closed: a person who chose Standard commits to Reliable (the tier that holds a site is the one
// that runs its commands); Standard may not take the site over, and only Reliable may claim.
func TestCloudStandardBeforeTheGate(t *testing.T) {
	api, p, svc := cloudSetup(t)
	api.config.CloudStandardRunsCommands = false
	decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"tier":"standard"}`))
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	if r := routeOf(t, p, "example.com"); r.Tier != tierReliable {
		t.Fatalf("committed to %q", r.Tier)
	}
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	r := routeOf(t, p, "example.com")
	if v := svcRoute(p, "example.com", r.Epoch, routeMoving, "cloud:standard", tierStandard, ""); v.code != 409 {
		t.Fatalf("standard took over: %d %s", v.code, v.raw)
	}
	svcRoute(p, "example.com", r.Epoch, routeMoving, "cloud:reliable", tierReliable, "")
	svcRoute(p, "example.com", r.Epoch+1, routeCloud, "cloud:reliable", tierReliable, "")
	p.cloud.wg.Wait()
	epoch := r.Epoch + 2
	if rec := recordOf(t, p, cid(2)); rec.Target != "cloud:reliable" || svc.forwarded(cid(2)) != epoch {
		t.Fatalf("target %+v", rec)
	}
	if a := svcAck(p, cid(2), "cloud:standard", epoch); a.code != 409 {
		t.Fatalf("standard claimed: %d", a.code)
	}
	if a := svcAck(p, cid(2), "cloud:reliable", epoch); a.code != 200 {
		t.Fatalf("reliable: %d %s", a.code, a.raw)
	}
}

// A failed forward puts the command back to held (never no_ack); it is forwarded again when the service is back.
func TestCloudFailedForwardHolds(t *testing.T) {
	_, p, svc := cloudSetup(t)
	p.ackWait = 200 * time.Millisecond
	p.cloud.retryBase = 300 * time.Millisecond
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	svc.setFail(true)
	r := routeOf(t, p, "example.com")
	svcRoute(p, "example.com", r.Epoch, routeMoving, "cloud:standard", tierStandard, "")
	svcRoute(p, "example.com", r.Epoch+1, routeCloud, "cloud:standard", tierStandard, "")
	time.Sleep(150 * time.Millisecond) // the forward failed, the retry waits
	rec := recordOf(t, p, cid(2))
	if rec.State != stateHeld || rec.Forwards != 1 {
		t.Fatalf("after a failed forward: %+v", rec)
	}
	time.Sleep(300 * time.Millisecond) // past the ack window it would have had
	if v := get(p, botID, cid(2), "0"); v.str("state") != stateHeld {
		t.Fatalf("expired while held: %s", v.raw)
	}
	svc.setFail(false)
	p.cloud.wg.Wait()
	if rec := recordOf(t, p, cid(2)); rec.State != stateSent || rec.Target != "cloud:standard" || svc.forwarded(cid(2)) != r.Epoch+2 {
		t.Fatalf("not forwarded after the service came back: %+v", rec)
	}
}

// MARK: give-back

// cloud → phone: a forwarded but unclaimed command is published to the phone (the service is told to drop it), a
// claimed one is answered interrupted and its late cloud result refused; the first phone result carries the note.
func TestCloudGiveBack(t *testing.T) {
	api, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	cloudCmd(p, cid(3), "click", "t1", map[string]any{"index": 1}, 5000)
	epoch := takeover(t, p, site)
	if a := svcAck(p, cid(2), "cloud:standard", epoch); a.code != 200 {
		t.Fatalf("ack: %s", a.raw)
	}
	if v := decode(do(p, personID, "POST", "/v2/cloud/bringback", `{"device_id":"`+deviceA+`","site":"`+site+`","reason":"person"}`)); v.code != 202 {
		t.Fatalf("bringback: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	if gb := svc.last("/v1/giveback"); gb["device"] != deviceA || gb["epoch"] != float64(epoch) || gb["reason"] != "person" {
		t.Fatalf("giveback %v", gb)
	}
	if v := svcRoute(p, site, epoch, routePhone, deviceA, tierStandard, ""); v.code != 200 {
		t.Fatalf("to phone: %s", v.raw)
	}
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if r.State != routePhone || r.Device != deviceA {
		t.Fatalf("route %+v", r)
	}
	if v := get(p, botID, cid(2), "0"); !strings.Contains(v.raw, `"error":"interrupted"`) || !strings.Contains(v.raw, `"phase":"executing"`) {
		t.Fatalf("claimed in the cloud: %s", v.raw)
	}
	if res := svcResult(p, cid(2), `{"ok":true}`); res.code != 409 {
		t.Fatalf("late cloud result: %d %s", res.code, res.raw)
	}
	if rec := recordOf(t, p, cid(3)); rec.State != stateSent || rec.Target != "" || api.commandEvents(cid(3)) != 1 {
		t.Fatalf("unclaimed: %+v events %d", rec, api.commandEvents(cid(3)))
	}
	if svc.count("/v1/commands/"+cid(3)+"/cancel") != 1 {
		t.Fatal("the service still has the re-targeted command")
	}
	ack(p, cid(3), deviceA)
	result(p, cid(3), deviceA, `{"ok":true,"note":"the device's own note"}`)
	g := get(p, botID, cid(3), "0")
	res, _ := g.body["result"].(map[string]any)
	if res["runs_on"] != routePhone || !strings.HasPrefix(fmt.Sprint(res["note"]), "The page moved back to the phone") ||
		!strings.HasSuffix(fmt.Sprint(res["note"]), "the device's own note") {
		t.Fatalf("phone view: %s", g.raw)
	}
	// The give-back answered this device's Bring back: no pending take-back, so the phone route is not listed.
	if len(decode(do(p, personID, "GET", "/v2/cloud/routes", "")).body["routes"].([]any)) != 0 {
		t.Fatal("a phone route listed")
	}
}

// A takeover that fails (cloud_full) or a service restart answers the held commands with the code.
func TestCloudFailedMoveAnswersHeld(t *testing.T) {
	_, p, _ := cloudSetup(t)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	if v := svcRoute(p, "example.com", 1, routePhone, deviceA, tierStandard, "cloud_full"); v.code != 200 {
		t.Fatalf("failed: %s", v.raw)
	}
	if v := get(p, botID, cid(2), "0"); !strings.Contains(v.raw, `"error":"cloud_full"`) || !strings.Contains(v.raw, `"phase":"queued"`) {
		t.Fatalf("held after cloud_full: %s", v.raw)
	}
	// Restart from the cloud: the claimed command answers cloud_restarted (executing).
	cloudCmd(p, cid(3), "navigate", "t2", nav("other.example"), 5000)
	commit(p, deviceA, "other.example", []string{"t2"}, nil, nil)
	cloudCmd(p, cid(4), "snapshot", "t2", nil, 5000)
	epoch := takeover(t, p, "other.example")
	svcAck(p, cid(4), "cloud:standard", epoch)
	cloudCmd(p, cid(5), "snapshot", "t2", nil, 5000)
	p.cloud.wg.Wait()
	svcRoute(p, "other.example", epoch, routePhone, "", tierStandard, "cloud_restarted")
	if v := get(p, botID, cid(4), "0"); !strings.Contains(v.raw, `"error":"cloud_restarted"`) || !strings.Contains(v.raw, `"phase":"executing"`) {
		t.Fatalf("claimed at restart: %s", v.raw)
	}
	if v := get(p, botID, cid(5), "0"); !strings.Contains(v.raw, `"error":"cloud_restarted"`) || !strings.Contains(v.raw, `"phase":"queued"`) {
		t.Fatalf("forwarded at restart: %s", v.raw)
	}
	if r := routeOf(t, p, "other.example"); r.Device != deviceA || r.Failed != "cloud_restarted" {
		t.Fatalf("route %+v", r)
	}
}

// MARK: Stop, cancel

func TestCloudStop(t *testing.T) {
	api, p, svc := cloudSetup(t)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	if v := decode(do(p, personID, "POST", "/v2/cloud/stop", `{"bot":"`+botID+`","task":"t1"}`)); v.code != 200 || v.body["stopped"] != float64(2) { // the unclaimed navigate was held at the commit too
		t.Fatalf("stop: %d %s", v.code, v.raw)
	}
	if v := get(p, botID, cid(2), "0"); !strings.Contains(v.raw, `"error":"stopped"`) {
		t.Fatalf("held after Stop: %s", v.raw)
	}
	if r := routeOf(t, p, "example.com"); r.State != routePhone || len(r.Tasks) != 0 {
		t.Fatalf("a committed route without tasks: %+v", r)
	}
	// Stop of a task the cloud holds: the service closes its page.
	cloudCmd(p, cid(3), "navigate", "t2", nav("other.example"), 5000)
	commit(p, deviceA, "other.example", []string{"t2"}, nil, nil)
	epoch := takeover(t, p, "other.example")
	cloudCmd(p, cid(4), "click", "t2", map[string]any{"index": 1}, 5000)
	p.cloud.wg.Wait()
	decode(do(p, personID, "POST", "/v2/cloud/stop", `{"bot":"`+botID+`","task":"t2"}`))
	p.cloud.wg.Wait()
	if st := svc.last("/v1/stop"); st["bot"] != botID || st["task"] != "t2" {
		t.Fatalf("service stop %v", st)
	}
	if v := get(p, botID, cid(4), "0"); !strings.Contains(v.raw, `"error":"stopped"`) {
		t.Fatalf("forwarded after Stop: %s", v.raw)
	}
	if svc.count("/v1/commands/"+cid(4)+"/cancel") != 1 {
		t.Fatal("the forwarded command was not cancelled at the service")
	}
	if r := routeOf(t, p, "other.example"); r.State != routeCloud || len(r.Tasks) != 0 || r.Epoch != epoch {
		t.Fatalf("cloud route after Stop: %+v", r)
	}
	if routes := decode(do(p, personID, "GET", "/v2/cloud/routes", "")); !strings.Contains(routes.raw, `"ask_next":["`+botID+`"]`) {
		t.Fatalf("ask next: %s", routes.raw)
	}
	_ = api
}

func TestCloudCancel(t *testing.T) {
	_, p, svc := cloudSetup(t)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	if v := decode(do(p, botID, "POST", "/v2/commands/"+cid(2)+"/cancel", "")); v.str("outcome") != "cancelled_before_run" {
		t.Fatalf("held: %s", v.raw)
	}
	epoch := takeover(t, p, "example.com")
	cloudCmd(p, cid(3), "snapshot", "t1", nil, 5000)
	cloudCmd(p, cid(4), "snapshot", "t1", nil, 5000)
	p.cloud.wg.Wait()
	if v := decode(do(p, botID, "POST", "/v2/commands/"+cid(3)+"/cancel", "")); v.str("outcome") != "cancelled_before_run" {
		t.Fatalf("forwarded: %s", v.raw)
	}
	svcAck(p, cid(4), "cloud:standard", epoch)
	if v := decode(do(p, botID, "POST", "/v2/commands/"+cid(4)+"/cancel", "")); v.str("outcome") != "cancel_requested_running" {
		t.Fatalf("claimed: %s", v.raw)
	}
	p.cloud.wg.Wait()
	if svc.count("/v1/commands/"+cid(2)+"/cancel") != 0 || svc.count("/v1/commands/"+cid(3)+"/cancel") != 1 || svc.count("/v1/commands/"+cid(4)+"/cancel") != 1 {
		t.Fatalf("service cancels: %d %d %d", svc.count("/v1/commands/"+cid(2)+"/cancel"), svc.count("/v1/commands/"+cid(3)+"/cancel"), svc.count("/v1/commands/"+cid(4)+"/cancel"))
	}
	if a := svcAck(p, cid(4), "cloud:standard", epoch); a.body["cancel_requested"] != true {
		t.Fatalf("the cloud's ack retry: %s", a.raw)
	}
}

// MARK: compare-and-set races

func TestCloudRouteCASRace(t *testing.T) {
	_, p, _ := cloudSetup(t)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	var wg sync.WaitGroup
	codes := make(chan int, 16)
	for range 16 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			codes <- svcRoute(p, "example.com", 1, routeMoving, "cloud:standard", tierStandard, "").code
		}()
	}
	wg.Wait()
	close(codes)
	won := 0
	for c := range codes {
		if c == 200 {
			won++
		} else if c != 409 {
			t.Fatalf("code %d", c)
		}
	}
	if won != 1 || routeOf(t, p, "example.com").Epoch != 2 {
		t.Fatalf("%d winners, epoch %d", won, routeOf(t, p, "example.com").Epoch)
	}
	// Two devices committing one site at once: one commits.
	cloudCmd(p, cid(2), "navigate", "t2", nav("other.example"), 5000)
	results := make(chan string, 2)
	for _, d := range []string{deviceA, deviceB} {
		wg.Add(1)
		go func() {
			defer wg.Done()
			results <- commit(p, d, "other.example", []string{"t2"}, nil, nil).raw
		}()
	}
	wg.Wait()
	close(results)
	refused := 0
	for raw := range results {
		if strings.Contains(raw, "not_on_phone") {
			refused++
		}
	}
	if refused != 1 || routeOf(t, p, "other.example").Epoch != 1 {
		t.Fatalf("refused %d", refused)
	}
	p.cloud.wg.Wait()
}

// MARK: the phone away, status and close across both sides

func TestCloudNewTaskWhileAway(t *testing.T) {
	api, p, svc := cloudSetup(t)
	api.status = model.StatusOffline
	// Not a page (no site): the offline check stands.
	if v := cloudCmd(p, cid(1), "status", "t1", nil, 5000); v.code != 409 || v.str("error") != "client_unavailable" {
		t.Fatalf("status while away: %d %s", v.code, v.raw)
	}
	v := cloudCmd(p, cid(2), "navigate", "t1", nav("example.com"), 5000)
	if v.code != 202 || v.str("state") != stateHeld {
		t.Fatalf("navigate while away: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	r := routeOf(t, p, "example.com")
	if r.State != routeCommitted || !r.Away || len(r.Tasks) != 1 || r.HideAt > time.Now().Add(-10*time.Second).UnixMilli() {
		t.Fatalf("away route %+v", r)
	}
	if c := svc.last("/v1/committed"); c["need"] != true || c["away"] != true {
		t.Fatalf("committed %v", c)
	}
	epoch := takeover(t, p, "example.com")
	if svc.forwarded(cid(2)) != epoch {
		t.Fatal("not forwarded")
	}
	// status for a bot with a page in the cloud, while away: the plugin answers from the routes.
	if v := cloudCmd(p, cid(3), "status", "t1", nil, 5000); v.code != 200 || !strings.Contains(v.raw, `"runs_on":"cloud"`) || !strings.Contains(v.raw, `"site":"example.com"`) {
		t.Fatalf("status from the cloud: %d %s", v.code, v.raw)
	}
	// The person comes back: any device un-fences an away route; but this one is in the cloud now.
	api.status = model.StatusOnline
	// Without the cloud browser the offline check is as before.
	api.status = model.StatusOffline
	decode(do(p, personID, "PUT", "/v2/cloud/settings", `{"enabled":false}`))
	if v := cloudCmd(p, cid(4), "navigate", "t9", nav("new.example"), 5000); v.code != 409 {
		t.Fatalf("cloud off: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	if gb := svc.last("/v1/giveback"); gb == nil || gb["site"] != "example.com" {
		t.Fatalf("turning it off brings the site back: %v", gb)
	}
}

func TestCloudStatusAndCloseAcrossSides(t *testing.T) {
	_, p, svc := cloudSetup(t)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	takeover(t, p, "example.com")
	// The phone answers status; the view adds the cloud's page.
	cloudCmd(p, cid(2), "status", "", nil, 5000)
	ack(p, cid(2), deviceA)
	result(p, cid(2), deviceA, `{"ok":true,"tasks":[{"task":"t3","url":"https://x.example/","state":"idle"}]}`)
	g := get(p, botID, cid(2), "0")
	tasks := g.body["result"].(map[string]any)["tasks"].([]any)
	if len(tasks) != 2 || tasks[1].(map[string]any)["task"] != "t1" || tasks[1].(map[string]any)["runs_on"] != "cloud" {
		t.Fatalf("status: %s", g.raw)
	}
	// A phone close of another task: channel_pages counts the cloud's page, and the chat stays bound.
	cloudCmd(p, cid(3), "close", "t3", nil, 5000)
	ack(p, cid(3), deviceA)
	result(p, cid(3), deviceA, `{"ok":true,"channel_pages":0}`)
	if g := get(p, botID, cid(3), "0"); g.body["result"].(map[string]any)["channel_pages"] != float64(1) {
		t.Fatalf("close: %s", g.raw)
	}
	if p.boundPerson(botID, channelID) != personID {
		t.Fatal("unbound while a page runs in the cloud")
	}
	// close {all}: the cloud's task ends too.
	cloudCmd(p, cid(4), "close", "t1", map[string]any{"all": true}, 5000)
	p.cloud.wg.Wait()
	if st := svc.last("/v1/stop"); st["task"] != "t1" {
		t.Fatalf("close all did not stop the cloud task: %v", st)
	}
	if len(routeOf(t, p, "example.com").Tasks) != 0 {
		t.Fatal("the task is still on its route")
	}
}

// A cloud hand-over: the DM note and the route's task carry it.
func TestCloudHandOverNote(t *testing.T) {
	api, p, _ := cloudSetup(t)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	epoch := takeover(t, p, "example.com")
	cloudCmd(p, cid(2), "hand_over", "t1", map[string]any{"reason": "Sign in please"}, 5000)
	p.cloud.wg.Wait()
	svcAck(p, cid(2), "cloud:standard", epoch)
	svcResult(p, cid(2), `{"ok":true,"handover_id":"`+cid(2)+`","handover_kind":"hand_over"}`)
	posts := api.postMessages()
	if posts[len(posts)-1] != "ubbb needs you on example.com: Sign in please. Open Relay to take the page." {
		t.Fatalf("posts %q", posts)
	}
	if h := routeOf(t, p, "example.com").Tasks[0].Handover; h == nil || h.ID != cid(2) || h.Message != "Sign in please" {
		t.Fatalf("handover %+v", h)
	}
	if h := decode(do(p, botID, "GET", "/v2/handovers/"+cid(2), "")); h.str("state") != handOverActive {
		t.Fatalf("hand-over record: %s", h.raw)
	}
}

// The person ends a cloud hand-over (on the phone, after the take-back): the route's task drops it, so the next
// take-back shows no card.
func TestCloudHandOverEndClearsRoute(t *testing.T) {
	_, p, _ := cloudSetup(t)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	epoch := takeover(t, p, "example.com")
	cloudCmd(p, cid(2), "hand_over", "t1", map[string]any{"reason": "Sign in please"}, 5000)
	p.cloud.wg.Wait()
	svcAck(p, cid(2), "cloud:standard", epoch)
	svcResult(p, cid(2), `{"ok":true,"handover_id":"`+cid(2)+`","handover_kind":"hand_over"}`)
	if routeOf(t, p, "example.com").Tasks[0].Handover == nil {
		t.Fatal("the route does not carry the hand-over")
	}
	if v := decode(do(p, personID, "POST", "/v2/handovers/"+cid(2)+"/end", `{"state":"done"}`)); v.code != 200 {
		t.Fatalf("end: %d %s", v.code, v.raw)
	}
	if h := routeOf(t, p, "example.com").Tasks[0].Handover; h != nil {
		t.Fatalf("the route still carries the hand-over: %+v", h)
	}
}

// A person without the cloud browser: records carry nothing new and views say nothing new.
func TestCloudOffLeavesCommandsAlone(t *testing.T) {
	svc := newFakeService(t)
	api := onlineAPI()
	api.config.cloudConfig = cloudCfg(svc.srv.URL)
	p := newV2(api)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	ack(p, cid(1), deviceA)
	result(p, cid(1), deviceA, `{"ok":true}`)
	if g := get(p, botID, cid(1), "0"); strings.Contains(g.raw, "runs_on") {
		t.Fatalf("view: %s", g.raw)
	}
	if rec := recordOf(t, p, cid(1)); rec.Cloud || rec.Site != "" || rec.Event != nil {
		t.Fatalf("record %+v", rec)
	}
}

// The phone's eval grant for a task (trusted, or origins) rides the commit to the service's /v1/committed, keyed
// "<bot>/<task>"; a task committed without one carries none (the cloud asks: needs_person).
func TestCloudCommitCarriesEvalGrant(t *testing.T) {
	_, p, svc := cloudSetup(t)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(),
		"sites": []map[string]any{{"site": "example.com", "tasks": []map[string]any{
			{"bot": botID, "task": "t1", "title": "t1", "url": "https://www.example.com/", "eval": map[string]any{"trusted": false, "origins": []string{"https://www.example.com"}}},
			{"bot": botID, "task": "t2", "title": "t2", "url": "https://www.example.com/"},
		}}}, "allowed_bots": []string{botID}})
	if v := decode(do(p, personID, "POST", "/v2/cloud/commit", string(b))); v.code != 200 {
		t.Fatalf("commit: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	body := svc.last("/v1/committed")
	eval, _ := body["eval"].(map[string]any)
	grant, _ := eval[botID+"/t1"].(map[string]any)
	if grant == nil || grant["trusted"] != false || fmt.Sprint(grant["origins"]) != "[https://www.example.com]" {
		t.Fatalf("eval sent: %v", body["eval"])
	}
	if _, ok := eval[botID+"/t2"]; ok {
		t.Fatalf("a task without a grant got one: %v", eval)
	}
}

// MARK: the bots the person allowed

// The cloud runs only bots the phone lets drive pages without asking (allowed_bots, the phone's own rule): another
// bot's command for a site the cloud holds or would take is answered needs_person at once and never joins the route;
// a bot taken off the list (PUT, a commit, Stop) loses its tasks in the cloud.
func TestCloudAllowedBots(t *testing.T) {
	api, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	ack(p, cid(1), deviceA)
	result(p, cid(1), deviceA, `{"ok":true,"url":"https://www.example.com/start"}`)

	// Nobody allowed, and a commit without the fields keeps that (an absent field is unchanged): nothing moves.
	allowBots(t, p)
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(),
		"sites": []map[string]any{{"site": site, "tasks": []map[string]any{{"bot": botID, "task": "t1", "url": "https://www.example.com/"}}}}})
	if v := decode(do(p, personID, "POST", "/v2/cloud/commit", string(b))); v.code != 200 || !strings.Contains(v.raw, `"refused":"not_allowed"`) {
		t.Fatalf("commit without allowed_bots: %d %s", v.code, v.raw)
	}
	if r := routeOf(t, p, site); r.State != routePhone {
		t.Fatalf("route %+v", r)
	}
	if v := decode(do(p, personID, "GET", "/v2/cloud/allowed-bots", "")); v.raw != "{\"bots\":[],\"tasks\":[]}\n" {
		t.Fatalf("the commit changed the lists: %s", v.raw)
	}

	// Allowed: the site moves; then the person stops allowing the bot (PUT): its task leaves the route, its held
	// command is answered needs_person, the committed route with no task left goes back to the phone.
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	if recordOf(t, p, cid(2)).State != stateHeld {
		t.Fatal("not held")
	}
	allowBots(t, p)
	if rec := recordOf(t, p, cid(2)); rec.State != stateDone || !strings.Contains(string(mustResult(t, p, cid(2))), `"needs_person"`) {
		t.Fatalf("held command of a disallowed bot: %+v", rec)
	}
	if r := routeOf(t, p, site); r.State != routePhone || len(r.Tasks) != 0 {
		t.Fatalf("route after the bot left the list: %+v", r)
	}

	// In the cloud: a bot not on the list gets needs_person at once and is never added to the route or forwarded.
	allowBots(t, p, botID)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	epoch := takeover(t, p, site)
	allowBots(t, p)
	if svc.last("/v1/stop") == nil {
		t.Fatal("the service was not told to close the page")
	}
	v := cloudCmd(p, cid(3), "navigate", "t2", nav(site), 5000)
	p.cloud.wg.Wait()
	if !strings.Contains(v.raw, "needs_person") && !strings.Contains(string(mustResult(t, p, cid(3))), "needs_person") {
		t.Fatalf("a disallowed bot's command: %d %s", v.code, v.raw)
	}
	if r := routeOf(t, p, site); r.taskIndex(botID, "t2") >= 0 || svc.forwarded(cid(3)) != 0 {
		t.Fatalf("joined or forwarded: %+v", r)
	}
	_ = epoch

	// Away: no away commit for a bot not on the list.
	api.status = model.StatusOffline
	cloudCmd(p, cid(4), "navigate", "t3", nav("new.example"), 5000)
	p.cloud.wg.Wait()
	if r := routeOf(t, p, "new.example"); r.State != routePhone || !strings.Contains(string(mustResult(t, p, cid(4))), "needs_person") {
		t.Fatalf("away commit of a disallowed bot: %+v", r)
	}

	// Stop ends that task only: the bot stays on the list (the phone keeps a bot with a live task on it).
	allowBots(t, p, botID)
	do(p, personID, "POST", "/v2/cloud/stop", fmt.Sprintf(`{"bot":%q,"task":"t1"}`, botID))
	if v := decode(do(p, personID, "GET", "/v2/cloud/allowed-bots", "")); !strings.Contains(v.raw, botID) {
		t.Fatalf("Stop changed the list: %s", v.raw)
	}
	p.cloud.wg.Wait()
}

func mustResult(t *testing.T, p *Plugin, id string) []byte {
	t.Helper()
	raw, _ := p.kvGet(resultKey(id))
	return raw
}

// MARK: review fixes (2026-12-06)

// A route left in moving past the takeover's limit (a service that died mid-move) goes back to the phone with
// failed cloud_restarted, on the next read; its held commands answer cloud_restarted.
func TestCloudStuckMovingGoesBack(t *testing.T) {
	_, p, _ := cloudSetup(t)
	p.cloud.movingLimit = 100 * time.Millisecond
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	r := routeOf(t, p, site)
	svcRoute(p, site, r.Epoch, routeMoving, "cloud:standard", tierStandard, "")
	decode(do(p, personID, "GET", "/v2/cloud/routes?device_id="+deviceA, ""))
	if routeOf(t, p, site).State != routeMoving {
		t.Fatal("swept too soon")
	}
	time.Sleep(150 * time.Millisecond)
	v := decode(do(p, personID, "GET", "/v2/cloud/routes?device_id="+deviceA, ""))
	if r := routeOf(t, p, site); r.State != routePhone || r.Failed != "cloud_restarted" || r.Device != deviceA || r.PendingTakeback ||
		strings.Contains(v.raw, site) {
		t.Fatalf("after the limit: %+v %s", r, v.raw)
	}
	if !strings.Contains(string(mustResult(t, p, cid(2))), `"cloud_restarted"`) {
		t.Fatalf("held command: %s", mustResult(t, p, cid(2)))
	}
	p.cloud.wg.Wait()
}

// Calls that change the service's state are tried again while it fails; /v1/need carries the whole committed body
// (a restarted service takes the site from it).
func TestCloudSendRetriesAndNeedBody(t *testing.T) {
	_, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	svc.setFail(true)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	p.cloud.wg.Wait()
	if n := svc.count("/v1/committed"); n != cloudSendTries {
		t.Fatalf("tries %d", n)
	}
	svc.setFail(false)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	p.cloud.wg.Wait()
	need := svc.last("/v1/need")
	if need == nil || need["need"] != true || need["hide_at"] == nil || need["device"] != deviceA {
		t.Fatalf("need %v", need)
	}
	if tasks, _ := need["tasks"].([]any); len(tasks) != 1 {
		t.Fatalf("need tasks %v", need["tasks"])
	}
}

// Every open command of a site is held at the commit, not only those of the route's tasks: a command of another task
// published to the phone is held (and an allowed bot's task joins the route), so no phone claims it.
func TestCloudCommitHoldsTheWholeSite(t *testing.T) {
	api, p, _ := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	ack(p, cid(1), deviceA)
	result(p, cid(1), deviceA, `{"ok":true}`)
	cloudCmd(p, cid(2), "navigate", "t9", nav(site), 5000) // published, not claimed
	if recordOf(t, p, cid(2)).State != stateSent {
		t.Fatal("not published")
	}
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	if rec := recordOf(t, p, cid(2)); rec.State != stateHeld {
		t.Fatalf("t9's command: %+v", rec)
	}
	if a := ack(p, cid(2), deviceA); a.code != 409 {
		t.Fatalf("phone claimed a held command: %d", a.code)
	}
	if routeOf(t, p, site).taskIndex(botID, "t9") < 0 {
		t.Fatal("t9 did not join the route")
	}
	_ = api
	p.cloud.wg.Wait()
}

// The commit's tasks replace the route's: a task of an earlier move that the commit does not name leaves it (a pending
// take-back's task that stays keeps its handover and last_command_at); a route back on the phone with nothing to take
// back keeps no tasks.
func TestCloudCommitReplacesTasks(t *testing.T) {
	_, p, _ := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1", "t2"}, nil, nil)
	decode(do(p, personID, "POST", "/v2/cloud/unfence", fmt.Sprintf(`{"device_id":%q,"sites":[%q]}`, deviceA, site)))
	if r := routeOf(t, p, site); len(r.Tasks) != 0 {
		t.Fatalf("an un-fenced route keeps tasks %+v", r.Tasks)
	}
	commit(p, deviceA, site, []string{"t1", "t2"}, nil, nil)
	epoch := takeover(t, p, site)
	_, _, _, _ = p.updateRoute(personID, site, func(rt *cloudRoute) bool {
		rt.Tasks[0].Handover, rt.Tasks[0].LastCommandAt = &routeHandover{ID: "h1-aaaaaaaa"}, 42
		return true
	})
	svcRoute(p, site, epoch, routePhone, deviceA, tierStandard, "") // idle give-back: a pending take-back
	if r := routeOf(t, p, site); !r.PendingTakeback || len(r.Tasks) != 2 {
		t.Fatalf("pending take-back %+v", r)
	}
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	r := routeOf(t, p, site)
	if len(r.Tasks) != 1 || r.Tasks[0].Task != "t1" || r.Tasks[0].Handover == nil || r.Tasks[0].LastCommandAt != 42 {
		t.Fatalf("tasks %+v", r.Tasks)
	}
	p.cloud.wg.Wait()
}

// A tier giving a site back releases a command it will not run: held again, then published when the route goes back
// to the phone (not answered interrupted).
func TestCloudServiceRelease(t *testing.T) {
	api, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	epoch := takeover(t, p, site)
	cloudCmd(p, cid(2), "click", "t1", map[string]any{"index": 1}, 5000)
	p.cloud.wg.Wait()
	if svc.forwarded(cid(2)) != epoch {
		t.Fatal("not forwarded")
	}
	if a := svcAck(p, cid(2), "cloud:standard", epoch); a.code != 200 {
		t.Fatalf("ack %d", a.code)
	}
	rel := func(device string, ep int64) *responseView {
		return svcReq(p, "POST", "/v2/cloud/svc/commands/"+cid(2)+"/release", fmt.Sprintf(`{"device":%q,"epoch":%d}`, device, ep), cloudSecret)
	}
	if v := rel("cloud:reliable", epoch); v.code != 409 {
		t.Fatalf("another tier released it: %d", v.code)
	}
	if v := rel("cloud:standard", epoch); v.code != 200 || recordOf(t, p, cid(2)).State != stateHeld {
		t.Fatalf("release: %d %s", v.code, v.raw)
	}
	before := api.commandEvents(cid(2))
	svcRoute(p, site, epoch, routePhone, deviceA, tierStandard, "")
	if rec := recordOf(t, p, cid(2)); rec.State != stateSent || rec.Target != "" || api.commandEvents(cid(2)) != before+1 {
		t.Fatalf("after the give-back: %+v", rec)
	}
	p.cloud.wg.Wait()
}

// Bring back: any of the person's devices un-fences a committed site; the site is normalised; a committed route
// that loses a task tells the service (it drops the task from the pending takeover).
func TestCloudBringBackAnyDeviceAndStopWhileCommitted(t *testing.T) {
	_, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1", "t2"}, nil, nil)
	do(p, personID, "POST", "/v2/cloud/stop", fmt.Sprintf(`{"bot":%q,"task":"t2"}`, botID))
	p.cloud.wg.Wait()
	if st := svc.last("/v1/stop"); st == nil || st["task"] != "t2" {
		t.Fatalf("stop while committed: %v", st)
	}
	v := decode(do(p, personID, "POST", "/v2/cloud/bringback", fmt.Sprintf(`{"device_id":%q,"site":"https://www.Example.com/x"}`, "device-bbbbbbbb")))
	if v.code != 200 || routeOf(t, p, site).State != routePhone {
		t.Fatalf("bring back from another device: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
}

// The secret is trimmed once: a configured value with spaces matches the service's trimmed header, and the calls to
// the service carry the trimmed value.
func TestCloudSecretTrimmed(t *testing.T) {
	api, p, svc := cloudSetup(t)
	api.config.CloudServiceSecret = "  " + cloudSecret + "\n"
	if v := svcReq(p, "GET", "/v2/cloud/svc/presence?user_id="+personID, "", cloudSecret); v.code != 200 {
		t.Fatalf("trimmed secret: %d", v.code)
	}
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	commit(p, deviceA, "example.com", []string{"t1"}, nil, nil)
	p.cloud.wg.Wait()
	if svc.last("/v1/committed") == nil {
		t.Fatal("the service refused the plugin's secret")
	}
}

// A site the service gave back while every device was away (a hand-over in the cloud after an away commit) is
// listed with pending_takeback until a device adopts it; the first device wins, an older epoch is refused.
func TestCloudPendingTakeback(t *testing.T) {
	api, p, _ := cloudSetup(t)
	api.status = model.StatusOffline
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	p.cloud.wg.Wait()
	if r := routeOf(t, p, site); r.State != routeCommitted || !r.Away {
		t.Fatalf("away commit %+v", r)
	}
	epoch := takeover(t, p, site)
	_, _, _, _ = p.updateRoute(personID, site, func(rt *cloudRoute) bool {
		rt.Tasks[0].Handover = &routeHandover{ID: "h1-aaaaaaaa", Message: "Sign in please"}
		return true
	})
	v := svcRoute(p, site, epoch, routePhone, "", tierStandard, "")
	if v.code != 200 {
		t.Fatalf("give-back %d %s", v.code, v.raw)
	}
	back := routeOf(t, p, site)
	if back.State != routePhone || !back.PendingTakeback {
		t.Fatalf("after the give-back %+v", back)
	}
	// the event says it too
	api.mu.Lock()
	last := map[string]any{}
	for i, e := range api.events {
		if strings.HasPrefix(e, "cloud_route>") {
			last, _ = api.payloads[i]["route"].(map[string]any)
		}
	}
	api.mu.Unlock()
	if last["pending_takeback"] != true || last["state"] != routePhone {
		t.Fatalf("event %v", last)
	}
	// listed, with its tasks and hand-over
	routes := decode(do(p, personID, "GET", "/v2/cloud/routes?device_id="+deviceA, ""))
	if !strings.Contains(routes.raw, `"pending_takeback":true`) || !strings.Contains(routes.raw, `"h1-aaaaaaaa"`) {
		t.Fatalf("routes %s", routes.raw)
	}
	adopt := func(device string, ep int64) *responseView {
		return decode(do(p, personID, "POST", "/v2/cloud/adopted", fmt.Sprintf(`{"device_id":%q,"site":%q,"epoch":%d}`, device, site, ep)))
	}
	if v := adopt(deviceA, back.Epoch-1); v.code != 409 || v.str("error") != "epoch_moved" {
		t.Fatalf("older epoch: %d %s", v.code, v.raw)
	}
	if v := adopt(deviceA, back.Epoch); v.code != 200 {
		t.Fatalf("adopt: %d %s", v.code, v.raw)
	}
	if v := adopt("device-bbbbbbbb", back.Epoch); v.code != 409 || v.str("error") != "not_pending" {
		t.Fatalf("second device: %d %s", v.code, v.raw)
	}
	if r := routeOf(t, p, site); r.PendingTakeback || r.Device != deviceA || r.Epoch != back.Epoch {
		t.Fatalf("adopted %+v", r)
	}
	if routes := decode(do(p, personID, "GET", "/v2/cloud/routes?device_id="+deviceA, "")); strings.Contains(routes.raw, site) {
		t.Fatalf("still listed: %s", routes.raw)
	}
	p.cloud.wg.Wait()
}

// A takeover that failed (the moving limit, refused, cloud_full, unavailable) left the phone's pages alive: not a
// pending take-back, and the route keeps no tasks; a give-back from moving without a failure is one; a new commit
// clears the flag.
func TestCloudPendingTakebackClearedByCommit(t *testing.T) {
	_, p, _ := cloudSetup(t)
	p.cloud.movingLimit = 50 * time.Millisecond
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	r := routeOf(t, p, site)
	svcRoute(p, site, r.Epoch, routeMoving, "cloud:standard", tierStandard, "")
	time.Sleep(80 * time.Millisecond)
	decode(do(p, personID, "GET", "/v2/cloud/routes?device_id="+deviceA, ""))
	if r := routeOf(t, p, site); r.State != routePhone || r.PendingTakeback || len(r.Tasks) != 0 {
		t.Fatalf("swept %+v", r)
	}
	for _, failed := range []string{"refused", "cloud_full", "unavailable", ""} {
		commit(p, deviceA, site, []string{"t1"}, nil, nil)
		r := routeOf(t, p, site)
		svcRoute(p, site, r.Epoch, routeMoving, "cloud:standard", tierStandard, "")
		svcRoute(p, site, r.Epoch+1, routePhone, deviceA, tierStandard, failed)
		if got := routeOf(t, p, site); got.PendingTakeback != (failed == "") {
			t.Fatalf("from moving with failed %q: %+v", failed, got)
		}
	}
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	if r := routeOf(t, p, site); r.State != routeCommitted || r.PendingTakeback {
		t.Fatalf("after a new commit %+v", r)
	}
	p.cloud.wg.Wait()
}

// The give-back that answers a device's own Bring back is not a pending take-back (that device takes the site back
// itself); one nobody asked for (idle, hand-over, a failure) is.
func TestCloudBringBackIsNotPendingTakeback(t *testing.T) {
	_, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	epoch := takeover(t, p, site)
	if v := decode(do(p, personID, "POST", "/v2/cloud/bringback", fmt.Sprintf(`{"device_id":%q,"site":%q,"reason":"person"}`, deviceA, site))); v.code != 202 {
		t.Fatalf("bring back: %d %s", v.code, v.raw)
	}
	p.cloud.wg.Wait()
	if gb := svc.last("/v1/giveback"); gb == nil || gb["device"] != deviceA {
		t.Fatalf("giveback %v", gb)
	}
	if v := svcRoute(p, site, epoch, routePhone, deviceA, tierStandard, ""); v.code != 200 {
		t.Fatalf("give-back route: %d %s", v.code, v.raw)
	}
	if r := routeOf(t, p, site); r.State != routePhone || r.PendingTakeback || r.BringBackBy != "" {
		t.Fatalf("after the device's own Bring back %+v", r)
	}
	// Next time the service gives it back by itself (idle): pending.
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	epoch = takeover(t, p, site)
	svcRoute(p, site, epoch, routePhone, deviceA, tierStandard, "")
	if r := routeOf(t, p, site); !r.PendingTakeback {
		t.Fatalf("an idle give-back %+v", r)
	}
	// A Bring back by another device: the give-back to that device is not pending; the setting turned off is.
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	epoch = takeover(t, p, site)
	decode(do(p, personID, "POST", "/v2/cloud/bringback", fmt.Sprintf(`{"device_id":%q,"site":%q}`, "device-bbbbbbbb", site)))
	svcRoute(p, site, epoch, routePhone, "device-bbbbbbbb", tierStandard, "")
	if r := routeOf(t, p, site); r.PendingTakeback || r.Device != "device-bbbbbbbb" {
		t.Fatalf("another device's Bring back %+v", r)
	}
	p.cloud.wg.Wait()
}

// A task that joins a held route takes the eval grant of another task of the same bot (the grant is the bot's), so
// later committed and need bodies carry it.
func TestCloudJoinedTaskTakesTheBotsEvalGrant(t *testing.T) {
	api, p, svc := cloudSetup(t)
	api.config.EvalAllowedSites = "*" // the trusted grant only stands on an allowed site
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(), "allowed_bots": []string{botID},
		"sites": []map[string]any{{"site": site, "tasks": []map[string]any{
			{"bot": botID, "task": "t1", "url": "https://www.example.com/", "eval": map[string]any{"trusted": true, "origins": []string{}}}}}}})
	decode(do(p, personID, "POST", "/v2/cloud/commit", string(b)))
	cloudCmd(p, cid(2), "navigate", "t2", nav(site), 5000) // a new task of the same bot while the site is committed
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	i := r.taskIndex(botID, "t2")
	if i < 0 || r.Tasks[i].Eval == nil || !r.Tasks[i].Eval.Trusted {
		t.Fatalf("joined task %+v", r.Tasks)
	}
	found := false // the needs go out in goroutines: any of them may be the last
	svc.mu.Lock()
	for _, c := range svc.calls {
		eval, _ := c.body["eval"].(map[string]any)
		if g, _ := eval[botID+"/t2"].(map[string]any); c.path == "/v1/need" && g != nil && g["trusted"] == true {
			found = true
		}
	}
	svc.mu.Unlock()
	if !found {
		t.Fatal("no need carried t2's grant")
	}
}

// The consent model: allowed_bots may start tasks; continue_tasks lets live tasks carry on although their bot is not
// (or no longer) allowed to start one; a continuing task of such a bot gets no eval grant from another; an absent field
// keeps the stored list.
func TestCloudContinueTasks(t *testing.T) {
	_, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	put := func(body string) *responseView {
		return decode(do(p, personID, "PUT", "/v2/cloud/allowed-bots", body))
	}
	if v := put(fmt.Sprintf(`{"device_id":%q,"bots":[],"tasks":[%q,"not-a-key"]}`, deviceA, botID+"/t1")); v.code != 200 ||
		!strings.Contains(v.raw, `"tasks":["`+botID+`/t1"]`) {
		t.Fatalf("put: %d %s", v.code, v.raw)
	}
	if v := put(fmt.Sprintf(`{"device_id":%q}`, deviceA)); !strings.Contains(v.raw, botID+"/t1") {
		t.Fatalf("an absent field changed the list: %s", v.raw)
	}
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(),
		"sites": []map[string]any{{"site": site, "tasks": []map[string]any{
			{"bot": botID, "task": "t1", "url": "https://www.example.com/", "eval": map[string]any{"trusted": true, "origins": []string{}}},
			{"bot": botID, "task": "t2", "url": "https://www.example.com/"}}}}})
	decode(do(p, personID, "POST", "/v2/cloud/commit", string(b)))
	r := routeOf(t, p, site)
	if r.State != routeCommitted || len(r.Tasks) != 1 || r.Tasks[0].Task != "t1" {
		t.Fatalf("a commit admits only the continuing task: %+v", r)
	}
	takeover(t, p, site)
	cloudCmd(p, cid(2), "snapshot", "t1", nil, 5000)
	cloudCmd(p, cid(3), "navigate", "t3", nav(site), 5000)
	p.cloud.wg.Wait()
	if rec := recordOf(t, p, cid(2)); rec.Target == "" || rec.State == stateDone {
		t.Fatalf("the continuing task's command was not forwarded: %+v", rec)
	}
	if !strings.Contains(string(mustResult(t, p, cid(3))), "needs_person") || routeOf(t, p, site).taskIndex(botID, "t3") >= 0 {
		t.Fatal("a new task of a bot that may not start tasks was admitted")
	}
	_ = svc
}

// An away commit carries only the new command's task, never the tasks a phone route kept for a pending take-back
// (closed tasks, or a bot no longer allowed, with old grants).
func TestCloudAwayCommitOnlyTheNewTask(t *testing.T) {
	api, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1", "t2"}, nil, nil)
	epoch := takeover(t, p, site)
	svcRoute(p, site, epoch, routePhone, deviceA, tierStandard, "") // idle: a pending take-back with t1, t2
	if r := routeOf(t, p, site); !r.PendingTakeback || len(r.Tasks) != 2 {
		t.Fatalf("pending %+v", r)
	}
	api.status = model.StatusOffline
	cloudCmd(p, cid(2), "navigate", "t9", nav(site), 5000)
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if r.State != routeCommitted || !r.Away || len(r.Tasks) != 1 || r.Tasks[0].Task != "t9" {
		t.Fatalf("away commit tasks %+v", r)
	}
	if tasks, _ := svc.last("/v1/committed")["tasks"].([]any); len(tasks) != 1 {
		t.Fatalf("committed body tasks %v", tasks)
	}
}

// Stop ends a command the cloud already claimed (queued there or running): answered stopped, and the service is told
// to drop it.
func TestCloudStopCancelsCloudClaimed(t *testing.T) {
	_, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	epoch := takeover(t, p, site)
	cloudCmd(p, cid(2), "click", "t1", map[string]any{"index": 1}, 5000)
	p.cloud.wg.Wait()
	if a := svcAck(p, cid(2), "cloud:standard", epoch); a.code != 200 {
		t.Fatalf("ack %d", a.code)
	}
	do(p, personID, "POST", "/v2/cloud/stop", fmt.Sprintf(`{"bot":%q,"task":"t1"}`, botID))
	p.cloud.wg.Wait()
	if rec := recordOf(t, p, cid(2)); rec.State != stateDone || !strings.Contains(string(mustResult(t, p, cid(2))), `"stopped"`) {
		t.Fatalf("claimed command after Stop: %+v", rec)
	}
	if svc.count("/v1/commands/"+cid(2)+"/cancel") == 0 {
		t.Fatal("the service was not told")
	}
}

// A task born in the cloud (away commit), handed over and taken back to the phone (give-back, adopted) has its page on
// the phone: when the cloud holds the site again for another task, the task's close is published to the phone, never
// run in the cloud (which would open a page of its own for it and answer ok while the phone's page stays).
func TestCloudTakenBackTaskCloseGoesToThePhone(t *testing.T) {
	api, p, svc := cloudSetup(t)
	site := "example.com"
	api.status = model.StatusOffline
	cloudCmd(p, cid(1), "navigate", "x-local-1", nav(site), 5000)
	p.cloud.wg.Wait()
	epoch := takeover(t, p, site)
	if a := svcAck(p, cid(1), "cloud:standard", epoch); a.code != 200 {
		t.Fatalf("ack %d", a.code)
	}
	svcResult(p, cid(1), `{"ok":true,"url":"https://www.example.com/start"}`)
	cloudCmd(p, cid(2), "hand_over", "x-local-1", map[string]any{"reason": "Sign in please"}, 5000)
	p.cloud.wg.Wait()
	svcAck(p, cid(2), "cloud:standard", epoch)
	svcResult(p, cid(2), `{"ok":true,"handover_id":"`+cid(2)+`","handover_kind":"hand_over"}`)
	svcRoute(p, site, epoch, routePhone, "", tierStandard, "") // the service gives the site back for the hand-over
	api.status = model.StatusOnline
	back := routeOf(t, p, site)
	if !back.PendingTakeback {
		t.Fatalf("not pending %+v", back)
	}
	if v := decode(do(p, personID, "POST", "/v2/cloud/adopted", fmt.Sprintf(`{"device_id":%q,"site":%q,"epoch":%d}`, deviceA, site, back.Epoch))); v.code != 200 {
		t.Fatalf("adopt %d %s", v.code, v.raw)
	}
	// Later the phone commits the site with another task, and the cloud takes it over.
	cloudCmd(p, cid(3), "navigate", "t2", nav(site), 5000)
	ack(p, cid(3), deviceA)
	result(p, cid(3), deviceA, `{"ok":true}`)
	commit(p, deviceA, site, []string{"t2"}, nil, nil)
	epoch = takeover(t, p, site)
	// The bot closes the taken-back task: the phone gets it.
	before := api.commandEvents(cid(4))
	cloudCmd(p, cid(4), "close", "x-local-1", nil, 5000)
	p.cloud.wg.Wait()
	rec := recordOf(t, p, cid(4))
	if rec.State != stateSent || rec.Target != "" || api.commandEvents(cid(4)) != before+1 || svc.forwarded(cid(4)) != 0 {
		t.Fatalf("close of a taken-back task: %+v (events %d, forwarded %d)", rec, api.commandEvents(cid(4)), svc.forwarded(cid(4)))
	}
	if routeOf(t, p, site).taskIndex(botID, "x-local-1") >= 0 {
		t.Fatal("the phone's task joined the cloud's route")
	}
	if a := ack(p, cid(4), deviceA); a.code != 200 {
		t.Fatalf("the phone may not claim it: %d %s", a.code, a.raw)
	}
	_ = epoch
}

// A cloud page that asks for a passkey: the service answers the step needs_person with a passkey hand-over; the plugin
// keeps it on the route's task (the phone shows the card when it takes the site back) and as a hand-over record.
func TestCloudPasskeyHandOver(t *testing.T) {
	api, p, _ := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	commit(p, deviceA, site, []string{"t1"}, nil, nil)
	epoch := takeover(t, p, site)
	cloudCmd(p, cid(2), "click", "t1", map[string]any{"index": 3}, 5000)
	p.cloud.wg.Wait()
	svcAck(p, cid(2), "cloud:standard", epoch)
	hid := "pk-0123456789abcdef01234567"
	svcResult(p, cid(2), `{"ok":false,"error":"needs_person","handover_kind":"passkey","handover_id":"`+hid+
		`","handover_message":"The site asked for your passkey. It is on your phone: confirm there.","outcome":"passkey"}`)
	h := routeOf(t, p, site).Tasks[0].Handover
	if h == nil || h.ID != hid || !strings.Contains(h.Message, "passkey") {
		t.Fatalf("route handover %+v", h)
	}
	if v := decode(do(p, botID, "GET", "/v2/handovers/"+hid, "")); v.str("state") != handOverActive {
		t.Fatalf("hand-over record: %s", v.raw)
	}
	if posts := api.postMessages(); !strings.Contains(posts[len(posts)-1], "needs you on example.com") {
		t.Fatalf("posts %q", posts)
	}
}

// Relay killed (swipe-away, crash) with a task page live on the phone: Mattermost still shows the person online, so
// the away rule cannot fire; the missed ack is the dead-man's confirmation. The command is held, the site committed
// for the cloud by need, and the command runs there; a bot the person did not allow, or a person without the cloud
// browser, still gets no_ack.
func TestCloudMissedAckCommitsAway(t *testing.T) {
	api, p, svc := cloudSetup(t)
	site := "example.com"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	ack(p, cid(1), deviceA)
	result(p, cid(1), deviceA, `{"ok":true}`)
	// Relay dies; the person still reads online.
	cloudCmd(p, cid(2), "click", "t1", map[string]any{"index": 1}, 30000)
	if rec := recordOf(t, p, cid(2)); rec.State != stateSent || rec.Target != "" {
		t.Fatalf("published %+v", rec)
	}
	time.Sleep(p.ackWait + 100*time.Millisecond)
	if _, err := p.settle(cid(2)); err != nil {
		t.Fatal(err)
	}
	p.cloud.wg.Wait()
	r := routeOf(t, p, site)
	if r.State != routeCommitted || !r.Away || r.taskIndex(botID, "t1") < 0 {
		t.Fatalf("no away commit %+v", r)
	}
	if rec := recordOf(t, p, cid(2)); rec.State != stateHeld {
		t.Fatalf("not held %+v", rec)
	}
	if c := svc.last("/v1/committed"); c == nil || c["need"] != true {
		t.Fatalf("committed %v", c)
	}
	epoch := takeover(t, p, site)
	if svc.forwarded(cid(2)) != epoch {
		t.Fatal("not forwarded to the cloud")
	}
	if a := svcAck(p, cid(2), "cloud:standard", epoch); a.code != 200 {
		t.Fatalf("cloud ack %d %s", a.code, a.raw)
	}

	// A bot the person did not allow: no_ack as before.
	_, p2, _ := cloudSetup(t)
	cloudCmd(p2, cid(1), "navigate", "t1", nav(site), 5000)
	allowBots(t, p2)
	time.Sleep(p2.ackWait + 100*time.Millisecond)
	if rec, _ := p2.settle(cid(1)); rec == nil || rec.State != stateExpired || rec.Reason != reasonNoAck {
		t.Fatalf("a bot not allowed: %+v", rec)
	}
	_ = api
}

// The bot's last eval grant from a phone commit rides a commit the plugin makes itself (a missed ack, an away
// commit, a task joining a held route) while the bot is in allowed_bots; it goes when the bot leaves the list.
func TestCloudStoredGrantRidesPluginCommits(t *testing.T) {
	api, p, svc := cloudSetup(t)
	api.config.EvalAllowedSites = "*" // the trusted grant only stands on an allowed site
	site, other := "example.com", "other.example"
	cloudCmd(p, cid(1), "navigate", "t1", nav(site), 5000)
	b, _ := json.Marshal(map[string]any{"device_id": deviceA, "hide_at": time.Now().UnixMilli(), "allowed_bots": []string{botID},
		"sites": []map[string]any{{"site": site, "tasks": []map[string]any{
			{"bot": botID, "task": "t1", "url": "https://www.example.com/", "eval": map[string]any{"trusted": true, "origins": []string{}}}}}}})
	decode(do(p, personID, "POST", "/v2/cloud/commit", string(b)))
	decode(do(p, personID, "POST", "/v2/cloud/unfence", fmt.Sprintf(`{"device_id":%q,"sites":[%q]}`, deviceA, site)))
	// Relay killed: a command on another site gets no ack; the missed-ack commit carries the bot's grant.
	cloudCmd(p, cid(2), "navigate", "t2", nav(other), 30000)
	time.Sleep(p.ackWait + 100*time.Millisecond)
	_, _ = p.settle(cid(2))
	p.cloud.wg.Wait()
	r := routeOf(t, p, other)
	if r.State != routeCommitted || len(r.Tasks) != 1 || r.Tasks[0].Eval == nil || !r.Tasks[0].Eval.Trusted {
		t.Fatalf("missed-ack commit %+v", r.Tasks)
	}
	found := false
	svc.mu.Lock()
	for _, c := range svc.calls {
		eval, _ := c.body["eval"].(map[string]any)
		if g, _ := eval[botID+"/t2"].(map[string]any); c.path == "/v1/committed" && g != nil && g["trusted"] == true {
			found = true
		}
	}
	svc.mu.Unlock()
	if !found {
		t.Fatal("the committed body carried no grant")
	}
	// The bot leaves allowed_bots: its stored grant goes.
	allowBots(t, p)
	if p.botGrant(personID, botID, site, "https://www.example.com/") != nil || len(p.readAllowed(personID).Grants) != 0 {
		t.Fatal("grant kept after the bot left the list")
	}
}

// The takeover note in a Russian conversation goes into the task's thread, and a bot says it once per half hour for a
// site however often the phone goes to the background (vitalik review 2026-12-21: twelve top-level notes in English).
func TestCloudTakeoverNoteRussianInThreadOnce(t *testing.T) {
	api, p, _ := cloudSetup(t)
	root := strings.Repeat("r", 26)
	p.updateCloudTask(personID, botID, "t1", func(ct *cloudTask) bool {
		ct.Channel, ct.Root, ct.Lang, ct.BotName = channelID, root, "ru", "Виталик"
		return true
	})
	route := &cloudRoute{User: personID, Site: "ozon.ru", Tasks: []routeTask{p.routeTaskFor(personID, botID, "t1", "", "")}}
	p.takeoverNotes(route)
	p.takeoverNotes(route) // the phone went to the background again
	api.mu.Lock()
	posts := append([]*model.Post{}, api.posts...)
	api.mu.Unlock()
	if len(posts) != 1 {
		t.Fatalf("notes %d", len(posts))
	}
	if posts[0].Message != "Виталик продолжает в облаке на ozon.ru. Остановить: «Стоп» в Relay или /stop." || posts[0].RootId != root {
		t.Fatalf("note %q in %q", posts[0].Message, posts[0].RootId)
	}
	// Another site is another note; English without a language.
	p.updateCloudTask(personID, botID, "t2", func(ct *cloudTask) bool { ct.BotName = "Vitalik"; return true })
	p.takeoverNotes(&cloudRoute{User: personID, Site: "example.com", Tasks: []routeTask{p.routeTaskFor(personID, botID, "t2", "", "")}})
	if got := api.postMessages(); len(got) != 2 || got[1] != "Vitalik continues in the cloud on example.com. To stop it, tap Stop in Relay or send /stop." {
		t.Fatalf("second note %q", got)
	}
}

// A command's language is kept on its cloud task (the takeover note's).
func TestCloudTaskKeepsTheLanguage(t *testing.T) {
	_, p, _ := cloudSetup(t)
	args := nav("example.com")
	args["lang"] = "ru"
	cloudCmd(p, cid(1), "navigate", "t1", args, 5000)
	if ct := p.readCloudTask(personID, botID, "t1"); ct == nil || ct.Lang != "ru" {
		t.Fatalf("task %+v", ct)
	}
}
