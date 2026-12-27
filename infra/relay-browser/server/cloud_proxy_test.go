package main

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/mattermost/mattermost/server/public/model"
)

// GetConfig: the server's configuration as the plugin reads it (a Site URL only when a test sets one on the plugin).
func (a *fakeAPI) GetConfig() *model.Config { return &model.Config{} }

// upstreamService: a stand-in for the cloud service's device routes: an echoing socket (it records the ticket it got)
// and the mailbox, ack and frame routes.
type upstreamService struct {
	srv     *httptest.Server
	mu      sync.Mutex
	tickets []string
	paths   []string
	acks    []string
}

func newUpstream(t *testing.T) *upstreamService {
	u := &upstreamService{}
	up := websocket.Upgrader{}
	u.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		u.mu.Lock()
		u.paths = append(u.paths, r.Method+" "+r.URL.Path)
		u.mu.Unlock()
		switch {
		case r.URL.Path == "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case r.URL.Path == "/v1/devices/ws":
			if !strings.HasPrefix(r.URL.Query().Get("ticket"), "v1.") {
				http.Error(w, "ticket", http.StatusUnauthorized)
				return
			}
			u.mu.Lock()
			u.tickets = append(u.tickets, r.URL.Query().Get("ticket"))
			u.mu.Unlock()
			c, err := up.Upgrade(w, r, nil)
			if err != nil {
				return
			}
			defer c.Close()
			for {
				mt, data, err := c.ReadMessage()
				if err != nil {
					return
				}
				_ = c.WriteMessage(mt, append([]byte("echo:"), data...))
			}
		case strings.HasPrefix(r.URL.Path, "/v1/mailbox/") && strings.HasSuffix(r.URL.Path, "/ack"):
			b, _ := io.ReadAll(r.Body)
			u.mu.Lock()
			u.acks = append(u.acks, r.Header.Get("X-Relay-Cloud-Ticket")[:3]+" "+string(b))
			u.mu.Unlock()
			_, _ = w.Write([]byte(`{"ok":true}`))
		case strings.HasPrefix(r.URL.Path, "/v1/mailbox/"):
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"site":"example.com","epoch":3,"pages":[]}`))
		case strings.HasPrefix(r.URL.Path, "/v1/frames/"):
			w.Header().Set("Content-Type", "image/jpeg")
			_, _ = w.Write([]byte{0xff, 0xd8, 0xff})
		default:
			http.Error(w, "nope", http.StatusTeapot)
		}
	}))
	t.Cleanup(u.srv.Close)
	return u
}

// proxySetup: a plugin whose Standard tier is the stand-in, behind a real HTTP server (so the socket can be hijacked).
func proxySetup(t *testing.T) (*Plugin, *upstreamService, *httptest.Server, string) {
	api, p, _ := cloudSetup(t)
	u := newUpstream(t)
	api.config.CloudStandardURL, api.config.CloudReliableURL = u.srv.URL, u.srv.URL
	front := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { p.ServeHTTP(nil, w, r) }))
	t.Cleanup(front.Close)
	ticket := cloudTicket(cloudSecret, personID, deviceA, time.Now().Add(5*time.Minute).UnixMilli())
	return p, u, front, ticket
}

func TestCloudDeviceHTTPFollowsRouteAfterTierChange(t *testing.T) {
	api, p, _ := cloudSetup(t)
	standard, reliable := newUpstream(t), newUpstream(t)
	api.config.CloudStandardURL, api.config.CloudReliableURL = standard.srv.URL, reliable.srv.URL
	ticket := cloudTicket(cloudSecret, personID, deviceA, time.Now().Add(5*time.Minute).UnixMilli())
	for _, owner := range []string{tierStandard, tierReliable} {
		cached, old, current := tierReliable, reliable, standard
		if owner == tierReliable {
			cached, old, current = tierStandard, standard, reliable
		}
		_, _, _, err := p.updateRoute(personID, "example.com", func(rt *cloudRoute) bool {
			rt.Tier = owner
			rt.setState(routePhone, deviceA, time.Now().UnixMilli())
			return true
		})
		if err != nil {
			t.Fatal(err)
		}
		for _, path := range []string{"mailbox/example.com", "mailbox/example.com/ack", "frames/example.com/" + botID + "/t1", "seed/example.com"} {
			method := http.MethodGet
			if strings.HasSuffix(path, "/ack") || strings.HasPrefix(path, "seed/") {
				method = http.MethodPost
			}
			check := func(server *upstreamService) int {
				server.mu.Lock()
				defer server.mu.Unlock()
				return len(server.paths)
			}
			previous, next := check(old), check(current)
			req := httptest.NewRequest(method, "/v2/cloud/device/"+cached+"/v1/"+path, strings.NewReader("{}"))
			req.Header.Set("X-Relay-Cloud-Ticket", ticket)
			w := httptest.NewRecorder()
			p.ServeHTTP(nil, w, req)
			if check(old) != previous || check(current) != next+1 {
				t.Fatalf("%s %s should have gone to %s, status %d", method, path, owner, w.Code)
			}
		}
	}
}

func TestCloudProxySocket(t *testing.T) {
	_, u, front, ticket := proxySetup(t)
	wsURL := "ws" + strings.TrimPrefix(front.URL, "http") + "/v2/cloud/device/standard/v1/devices/ws?ticket=" + ticket
	c, res, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("dial: %v %v", err, res)
	}
	defer c.Close()
	for i := 0; i < 3; i++ {
		msg := fmt.Sprintf(`{"t":"hb","n":%d}`, i)
		if err := c.WriteMessage(websocket.TextMessage, []byte(msg)); err != nil {
			t.Fatal(err)
		}
		_, data, err := c.ReadMessage()
		if err != nil || string(data) != "echo:"+msg {
			t.Fatalf("echo %q %v", data, err)
		}
	}
	// a ping crosses the pipe and its pong comes back
	pong := make(chan struct{}, 1)
	c.SetPongHandler(func(string) error { pong <- struct{}{}; return nil })
	if err := c.WriteControl(websocket.PingMessage, []byte("p"), time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	go func() { _, _, _ = c.ReadMessage() }()
	select {
	case <-pong:
	case <-time.After(3 * time.Second):
		t.Fatal("no pong through the pipe")
	}
	u.mu.Lock()
	got := append([]string{}, u.tickets...)
	u.mu.Unlock()
	if len(got) != 1 || got[0] != ticket {
		t.Fatalf("upstream tickets %d", len(got))
	}
	// the other tier's socket is refused (the ticket's person is on Standard)
	other := "ws" + strings.TrimPrefix(front.URL, "http") + "/v2/cloud/device/reliable/v1/devices/ws?ticket=" + ticket
	if _, res, err := websocket.DefaultDialer.Dial(other, nil); err == nil || res == nil || res.StatusCode != http.StatusForbidden {
		t.Fatalf("other tier: %v %v", err, res)
	}
}

func TestCloudProxyHTTPAndRefusals(t *testing.T) {
	_, u, front, ticket := proxySetup(t)
	get := func(path string, header bool) (int, string, string) {
		req, _ := http.NewRequest("GET", front.URL+path, nil)
		if header {
			req.Header.Set("X-Relay-Cloud-Ticket", ticket)
		}
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		b, _ := io.ReadAll(res.Body)
		return res.StatusCode, res.Header.Get("Content-Type"), string(b)
	}
	if code, ct, body := get("/v2/cloud/device/standard/v1/mailbox/example.com", true); code != 200 || ct != "application/json" || !strings.Contains(body, `"epoch":3`) {
		t.Fatalf("mailbox %d %s %s", code, ct, body)
	}
	if code, ct, _ := get("/v2/cloud/device/standard/v1/frames/example.com/"+botID+"/_", true); code != 200 || ct != "image/jpeg" {
		t.Fatalf("frame %d %s", code, ct)
	}
	req, _ := http.NewRequest("POST", front.URL+"/v2/cloud/device/standard/v1/mailbox/example.com/ack", strings.NewReader(`{"epoch":3}`))
	req.Header.Set("X-Relay-Cloud-Ticket", ticket)
	req.Header.Set("Content-Type", "application/json")
	if res, err := http.DefaultClient.Do(req); err != nil || res.StatusCode != 200 {
		t.Fatalf("ack %v %v", err, res)
	}
	u.mu.Lock()
	acks := append([]string{}, u.acks...)
	u.mu.Unlock()
	if len(acks) != 1 || acks[0] != `v1. {"epoch":3}` {
		t.Fatalf("acks %q", acks)
	}
	// a bad ticket, an expired one, another server's
	bad := []string{"", "v1.x", ticket + "x", cloudTicket(cloudSecret, personID, deviceA, time.Now().Add(-time.Minute).UnixMilli()),
		cloudTicket("another-secret", personID, deviceA, time.Now().Add(time.Minute).UnixMilli())}
	for _, b := range bad {
		req, _ := http.NewRequest("GET", front.URL+"/v2/cloud/device/standard/v1/mailbox/example.com", nil)
		req.Header.Set("X-Relay-Cloud-Ticket", b)
		res, err := http.DefaultClient.Do(req)
		if err != nil || res.StatusCode != http.StatusUnauthorized {
			t.Fatalf("bad ticket %q: %v %v", b[:min(len(b), 4)], err, res)
		}
	}
	// paths outside the allowlist never reach the service
	before := len(u.paths)
	for _, path := range []string{"/v2/cloud/device/standard/v1/status", "/v2/cloud/device/standard/v1/committed",
		"/v2/cloud/device/standard/v1/mailbox/..%2fstatus", "/v2/cloud/device/standard/v1/mailbox/a/b/c",
		"/v2/cloud/device/standard/v1/mailbox/..", "/v2/cloud/device/standard/v1/mailbox/../ack",
		"/v2/cloud/device/standard/v1/frames/../" + botID + "/t1", "/v2/cloud/device/standard/v1/mailbox/.",
		"/v2/cloud/device/other/v1/mailbox/example.com", "/v2/cloud/device/standard/health",
		"/v2/cloud/device/standard/v1/frames/example.com/notabot/t1"} {
		if code, _, _ := get(path, true); code != http.StatusNotFound {
			t.Fatalf("%s: %d", path, code)
		}
	}
	u.mu.Lock()
	reached := u.paths[before:]
	u.mu.Unlock()
	for _, p := range reached {
		if !strings.HasSuffix(p, "/health") {
			t.Fatalf("reached the service: %v", reached)
		}
	}
	// a POST where only GET is proxied
	req, _ = http.NewRequest("POST", front.URL+"/v2/cloud/device/standard/v1/mailbox/example.com", strings.NewReader("{}"))
	req.Header.Set("X-Relay-Cloud-Ticket", ticket)
	if res, _ := http.DefaultClient.Do(req); res == nil || res.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("POST mailbox: %v", res)
	}
}

// Behind a server with read and write timeouts (Mattermost's are 300 s), the piped socket outlives them: the hijacked
// connection's deadlines are cleared. And an answer over the cap is a 502, never a truncated 200.
func TestCloudProxySocketOutlivesServerTimeouts(t *testing.T) {
	p, _, _, ticket := proxySetup(t)
	front := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { p.ServeHTTP(nil, w, r) }))
	front.Config.ReadTimeout, front.Config.WriteTimeout = 700*time.Millisecond, 700*time.Millisecond
	front.Start()
	defer front.Close()
	c, res, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(front.URL, "http")+"/v2/cloud/device/standard/v1/devices/ws?ticket="+ticket, nil)
	if err != nil {
		t.Fatalf("dial: %v %v", err, res)
	}
	defer c.Close()
	end := time.Now().Add(2500 * time.Millisecond)
	for i := 0; time.Now().Before(end); i++ {
		msg := fmt.Sprintf("m%d", i)
		if err := c.WriteMessage(websocket.TextMessage, []byte(msg)); err != nil {
			t.Fatalf("write %d: %v", i, err)
		}
		_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
		if _, data, err := c.ReadMessage(); err != nil || string(data) != "echo:"+msg {
			t.Fatalf("read %d: %q %v", i, data, err)
		}
		time.Sleep(250 * time.Millisecond)
	}
}

func TestCloudProxyAnswerOverTheCap(t *testing.T) {
	_, _, front, ticket := proxySetup(t)
	old := cloudProxyAnswer
	cloudProxyAnswer = 10
	defer func() { cloudProxyAnswer = old }()
	req, _ := http.NewRequest("GET", front.URL+"/v2/cloud/device/standard/v1/mailbox/example.com", nil)
	req.Header.Set("X-Relay-Cloud-Ticket", ticket)
	res, err := http.DefaultClient.Do(req)
	if err != nil || res.StatusCode != http.StatusBadGateway {
		t.Fatalf("over the cap: %v %v", err, res)
	}
}

// Without a public URL the ticket's service_url is this plugin's device path; with the tier unreachable, the ticket
// and the commit are refused (the pages stay on the phone) and the settings say unreachable.
func TestCloudServiceURLAndUnreachable(t *testing.T) {
	api, p, _ := cloudSetup(t)
	p.cloud.siteURL = "https://chat.example.com/"
	v := decode(do(p, personID, "POST", "/v2/cloud/ticket", `{"device_id":"`+deviceA+`"}`))
	if v.code != 200 || v.str("service_url") != "https://chat.example.com/plugins/org.relaychat.browser/v2/cloud/device/standard" {
		t.Fatalf("ticket %d %s", v.code, v.raw)
	}
	if s := decode(do(p, personID, "GET", "/v2/cloud/settings", "")); s.body["reachable"] != true {
		t.Fatalf("settings %s", s.raw)
	}
	// the service goes away
	api.config.CloudStandardURL, api.config.CloudReliableURL = "http://127.0.0.1:9", "http://127.0.0.1:9"
	p.cloud.healthMu.Lock()
	p.cloud.health = nil
	p.cloud.healthMu.Unlock()
	if s := decode(do(p, personID, "GET", "/v2/cloud/settings", "")); s.body["reachable"] != false {
		t.Fatalf("settings while unreachable %s", s.raw)
	}
	if v := decode(do(p, personID, "POST", "/v2/cloud/ticket", `{"device_id":"`+deviceA+`"}`)); v.code != 503 || v.str("error") != "cloud_unavailable" {
		t.Fatalf("ticket while unreachable %d %s", v.code, v.raw)
	}
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	if v := commit(p, deviceA, "example.com", []string{"t1"}, nil, nil); !strings.Contains(v.raw, `"refused":"cloud_unavailable"`) {
		t.Fatalf("commit while unreachable %s", v.raw)
	}
	if r := routeOf(t, p, "example.com"); r.State != routePhone {
		t.Fatalf("route %+v", r)
	}
}

// TestCloudProxyRealService: a real WebSocket sync through the proxy against a running cloud service (skipped unless
// RELAY_CLOUD_E2E_URL names one whose secret is cloudSecret), e.g.
//
//	python service/relay_cloud.py --tier standard --engine webkit --host 0.0.0.0 --port 18990 --secret-file <file>
//	RELAY_CLOUD_E2E_URL=http://host.docker.internal:18990 go test -run TestCloudProxyRealService ./server
func TestCloudProxyRealService(t *testing.T) {
	base := os.Getenv("RELAY_CLOUD_E2E_URL")
	if base == "" {
		t.Skip("RELAY_CLOUD_E2E_URL not set")
	}
	api, p, _ := cloudSetup(t)
	api.config.CloudStandardURL, api.config.CloudReliableURL = base, base
	front := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { p.ServeHTTP(nil, w, r) }))
	defer front.Close()
	p.cloud.siteURL = front.URL
	v := decode(do(p, personID, "POST", "/v2/cloud/ticket", `{"device_id":"`+deviceA+`"}`))
	if v.code != 200 {
		t.Fatalf("ticket %d %s", v.code, v.raw)
	}
	svcURL, ticket := v.str("service_url"), v.str("ticket")
	if !strings.HasPrefix(svcURL, front.URL+"/plugins/org.relaychat.browser/v2/cloud/device/") {
		t.Fatalf("service_url %s", svcURL)
	}
	// the device's URL building ({service_url}/v1/…), with the plugin's path prefix stripped as Mattermost does
	local := strings.Replace(svcURL, "/plugins/org.relaychat.browser", "", 1)
	c, res, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(local, "http")+"/v1/devices/ws?ticket="+url.QueryEscape(ticket), nil)
	if err != nil {
		t.Fatalf("dial: %v %v", err, res)
	}
	defer c.Close()
	_ = c.WriteMessage(websocket.TextMessage, []byte(`{"t":"hello","device_id":"`+deviceA+`"}`))
	sync := `{"t":"sync","site":"example.com","page":"` + botID + `/t1","seq":1,"full":true,"d":{"url":"https://example.com/","cookies_up":[]}}`
	if err := c.WriteMessage(websocket.TextMessage, []byte(sync)); err != nil {
		t.Fatal(err)
	}
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	_, data, err := c.ReadMessage()
	if err != nil || !strings.Contains(string(data), `"synced"`) {
		t.Fatalf("sync answer %q %v", data, err)
	}
	req, _ := http.NewRequest("GET", local+"/v1/mailbox/example.com", nil)
	req.Header.Set("X-Relay-Cloud-Ticket", ticket)
	r2, err := http.DefaultClient.Do(req)
	if err != nil || r2.StatusCode != http.StatusNotFound {
		t.Fatalf("mailbox through the proxy: %v %v", err, r2)
	}
	t.Logf("synced through the proxy: %s", data)
}

func TestCloudProbeRequiresAHealthyResponse(t *testing.T) {
	for _, tc := range []struct {
		name    string
		status  int
		body    string
		healthy bool
	}{
		{"healthy", 200, `{"ok":true,"engine":"webkit","tier":"standard"}`, true},
		{"busy", 200, `{"ok":true,"occupied":24,"capacity":24}`, true},
		{"bad-gateway", 502, `{"ok":true}`, false},
		{"unavailable", 503, `{"ok":false}`, false},
		{"not-ready", 200, `{"ok":false}`, false},
		{"empty", 200, "", false},
		{"login", 200, "<html>Sign in</html>", false},
		{"redirect", 302, "", false},
		{"oversized", 200, `{"ok":true,"info":"` + strings.Repeat("x", 13000) + `"}`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			api, p, _ := cloudSetup(t)
			probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Header.Get(cloudSecretHeader) != "" {
					t.Error("health probe sent the service key")
				}
				if r.URL.Path == "/redirected" {
					_, _ = w.Write([]byte(`{"ok":true}`))
					return
				}
				if tc.status == 302 {
					w.Header().Set("Location", "/redirected")
				}
				w.WriteHeader(tc.status)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer probe.Close()
			api.config.CloudStandardURL = probe.URL
			if have := p.cloudReachable(tierStandard); have != tc.healthy {
				t.Fatalf("reachable=%v, want %v", have, tc.healthy)
			}
			resp := decode(do(p, personID, "POST", "/v2/cloud/ticket", `{"device_id":"`+deviceA+`"}`))
			if tc.healthy && resp.code != 200 || !tc.healthy && (resp.code != 503 || resp.str("error") != "cloud_unavailable") {
				t.Fatalf("ticket status=%d", resp.code)
			}
		})
	}
}

func TestCloudProbeFailureExpiresQuickly(t *testing.T) {
	api, p, _ := cloudSetup(t)
	var calls atomic.Int32
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) == 1 {
			http.Error(w, "not ready", http.StatusServiceUnavailable)
			return
		}
		_, _ = w.Write([]byte("{\"ok\":true}"))
	}))
	defer probe.Close()
	api.config.CloudStandardURL = probe.URL
	at := time.Now()
	p.now = func() time.Time { return at }
	if p.cloudReachable(tierStandard) || p.cloudReachable(tierStandard) || calls.Load() != 1 {
		t.Fatal("negative health must fail closed and coalesce")
	}
	at = at.Add(3 * time.Second)
	if !p.cloudReachable(tierStandard) || calls.Load() != 2 {
		t.Fatal("a temporary failure blocked a recovered service")
	}
	at = at.Add(10 * time.Second)
	if !p.cloudReachable(tierStandard) || calls.Load() != 2 {
		t.Fatal("healthy probes should keep the 15 second cache")
	}
}

func TestCloudConcurrentStartsShareOneReadOnlyRetry(t *testing.T) {
	api, p, _ := cloudSetup(t)
	var calls atomic.Int32
	first := make(chan struct{})
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get(cloudSecretHeader) != "" || r.Method != http.MethodGet || r.URL.Path != "/health" {
			t.Error("unexpected health probe")
		}
		if calls.Add(1) == 1 {
			<-first
			http.Error(w, "transient", http.StatusBadGateway)
			return
		}
		_, _ = w.Write([]byte("{\"ok\":true}"))
	}))
	defer probe.Close()
	api.config.CloudStandardURL = probe.URL
	var wg sync.WaitGroup
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if !p.cloudReachable(tierStandard) {
				t.Error("failed to retry transient health failure")
			}
		}()
	}
	close(first)
	wg.Wait()
	if calls.Load() != 2 {
		t.Fatalf("want two probes total, got %d", calls.Load())
	}
}
