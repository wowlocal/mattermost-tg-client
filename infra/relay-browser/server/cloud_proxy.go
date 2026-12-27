package main

// The device's way to the cloud service through the plugin (docs/relay-cloud-wire.md, "Device ↔ service"; the deploy:
// docs/relay-cloud-browser-deploy.md). In production the service is not reachable from the internet: it listens on
// the Mac mini and reaches the Mattermost host only through a reverse SSH tunnel bound to that host's loopback. Phones
// therefore talk to it through the plugin, under the Mattermost host's own TLS:
//
//	{SiteURL}/plugins/org.relaychat.browser/v2/cloud/device/{tier}/v1/devices/ws?ticket=…   WebSocket (piped)
//	{SiteURL}/plugins/org.relaychat.browser/v2/cloud/device/{tier}/v1/mailbox/{site}         GET
//	{SiteURL}/plugins/org.relaychat.browser/v2/cloud/device/{tier}/v1/mailbox/{site}/ack     POST
//	{SiteURL}/plugins/org.relaychat.browser/v2/cloud/device/{tier}/v1/frames/{site}/{bot}/{task}  GET
//	{SiteURL}/plugins/org.relaychat.browser/v2/cloud/device/{tier}/v1/seed/{site}            POST (cloud-first)
//
// Nothing else is forwarded. The ticket (the plugin's own HMAC) is the credential: it is checked here before anything
// goes upstream, and the service checks it again; no Mattermost session is needed, and tickets are never logged. The
// WebSocket is a byte pipe after the upgrade (frames, pings and closes pass through as they are), closed when either
// side closes or nothing moves for cloudProxyIdle.

import (
	"bufio"
	"crypto/hmac"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	cloudDevicePathPrefix = "/v2/cloud/device/"
	// cloudProxyIdle: a piped socket with no byte either way for this long is closed (devices send a heartbeat
	// every second, OkHttp pings every 15 s).
	cloudProxyIdle = 90 * time.Second
	// cloudProxyMaxSockets: piped sockets open at once on this node.
	cloudProxyMaxSockets = 256
	// cloudProxyBody: the largest request body forwarded.
	cloudProxyBody    = 64 << 10
	cloudProxyTimeout = 60 * time.Second
)

var (
	proxySiteRe = regexp.MustCompile(`^[a-z0-9.:\[\]-]{1,253}$`)
	proxyIDRe   = regexp.MustCompile(`^[a-z0-9]{26}$`)
	proxyTaskRe = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,64}$`)
)

// cloudProxyAnswer: the largest answer forwarded (the service takes 32 MB in; a var: a test lowers it).
var cloudProxyAnswer = 48 << 20

// proxySockets: piped sockets now open (all users).
var proxySockets atomic.Int64

// cloudProxyClient: the plugin → service client for proxied HTTP (longer than cloudCallTimeout: a mailbox can be big).
var cloudProxyClient = sync.OnceValue(func() *http.Client {
	return &http.Client{Timeout: cloudProxyTimeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
})

// devicePath: the proxied path's tier and its service path ("/v1/…"), when the path is one of the allowlist; ws says
// it is the socket.
func devicePath(path string) (tier, svcPath string, ws bool, ok bool) {
	rest, found := strings.CutPrefix(path, cloudDevicePathPrefix)
	if !found {
		return "", "", false, false
	}
	tier, svc, found := strings.Cut(rest, "/")
	if !found || (tier != tierStandard && tier != tierReliable) {
		return "", "", false, false
	}
	parts := strings.Split(svc, "/")
	segOK := func(s string, re *regexp.Regexp) bool {
		u, err := url.PathUnescape(s)
		return err == nil && u == s && s != "." && s != ".." && re.MatchString(s)
	}
	switch {
	case len(parts) == 3 && parts[0] == "v1" && parts[1] == "devices" && parts[2] == "ws":
		return tier, "/v1/devices/ws", true, true
	case len(parts) == 3 && parts[0] == "v1" && parts[1] == "mailbox" && segOK(parts[2], proxySiteRe):
		return tier, "/v1/mailbox/" + parts[2], false, true
	case len(parts) == 4 && parts[0] == "v1" && parts[1] == "mailbox" && segOK(parts[2], proxySiteRe) && parts[3] == "ack":
		return tier, "/v1/mailbox/" + parts[2] + "/ack", false, true
	case len(parts) == 3 && parts[0] == "v1" && parts[1] == "seed" && segOK(parts[2], proxySiteRe):
		return tier, "/v1/seed/" + parts[2], false, true
	case len(parts) == 5 && parts[0] == "v1" && parts[1] == "frames" && segOK(parts[2], proxySiteRe) && segOK(parts[3], proxyIDRe) &&
		(parts[4] == "_" || segOK(parts[4], proxyTaskRe)):
		return tier, "/v1/frames/" + parts[2] + "/" + parts[3] + "/" + parts[4], false, true
	}
	return "", "", false, false
}

// verifyTicket: the ticket's person and device when it is the plugin's own, unexpired.
func (p *Plugin) verifyTicket(secret, ticket string) (user, device string, ok bool) {
	parts := strings.Split(ticket, ".")
	if secret == "" || len(parts) != 5 || parts[0] != "v1" || !model.IsValidId(parts[1]) || !validID(parts[2]) {
		return "", "", false
	}
	exp, err := strconv.ParseInt(parts[3], 10, 64)
	if err != nil || exp <= p.clock().UnixMilli() {
		return "", "", false
	}
	want := cloudTicket(secret, parts[1], parts[2], exp)
	if !hmac.Equal([]byte(want), []byte(ticket)) {
		return "", "", false
	}
	return parts[1], parts[2], true
}

// serveCloudDevice: the device's proxied routes (hook at the top of ServeHTTP, before the session gate: the ticket is
// the credential). False for any other path.
func (p *Plugin) serveCloudDevice(w http.ResponseWriter, r *http.Request) bool {
	if !strings.HasPrefix(r.URL.Path, cloudDevicePathPrefix) {
		return false
	}
	tier, svcPath, ws, ok := devicePath(r.URL.EscapedPath())
	if !ok {
		fail(w, http.StatusNotFound, "not_found", "unknown route")
		return true
	}
	cfg := p.config()
	if !cfg.cloudAvailable() {
		fail(w, http.StatusServiceUnavailable, "cloud_unavailable", "this cloud tier is not configured on this server")
		return true
	}
	ticket := r.URL.Query().Get("ticket")
	if ticket == "" {
		ticket = r.Header.Get("X-Relay-Cloud-Ticket")
	}
	user, device, valid := p.verifyTicket(cfg.CloudServiceSecret, ticket)
	if !valid {
		fail(w, http.StatusUnauthorized, "bad_ticket", "the ticket is missing, expired or not this server's")
		return true
	}
	cp := p.cloudPersonFor(user)
	if !cp.available || !cp.allowed {
		fail(w, http.StatusForbidden, "cloud_not_allowed", "the cloud browser is not available for this account")
		return true
	}
	if !ws {
		// The client may still have the URL from a previous ticket. An HTTP read on the
		// wrong tier can legitimately return 404, causing a signed-out reopen. A route
		// keeps its tier across the give-back and adoption. Use it for frames, seeds and
		// both mailbox operations. devicePath has already validated /v1/<verb>/<site>/...
		site := strings.Split(svcPath, "/")[3]
		route, _, err := p.readRoute(user, site)
		if err != nil {
			fail(w, http.StatusServiceUnavailable, "cloud_unavailable", "the page's route could not be read")
			return true
		}
		if route != nil && (route.Tier == tierStandard || route.Tier == tierReliable) {
			tier = route.Tier
		}
	}
	base := cfg.cloudTierURL(tier)
	if base == "" {
		fail(w, http.StatusServiceUnavailable, "cloud_unavailable", "this cloud tier is not configured on this server")
		return true
	}
	switch {
	case ws && r.Method == http.MethodGet:
		// The socket goes only to the person's own tier (the one its ticket was issued for); a mailbox or a frame may
		// still be read from the other tier after the person changed it.
		if tier != cp.tier {
			fail(w, http.StatusForbidden, "wrong_tier", "this ticket's socket belongs to the person's tier ("+cp.tier+")")
			return true
		}
		p.proxySocket(w, r, base, svcPath, ticket, user, device)
	case !ws && r.Method == http.MethodGet && !strings.HasSuffix(svcPath, "/ack") && !strings.HasPrefix(svcPath, "/v1/seed/"):
		p.proxyHTTP(w, r, base, svcPath, ticket)
	case !ws && r.Method == http.MethodPost && (strings.HasSuffix(svcPath, "/ack") || strings.HasPrefix(svcPath, "/v1/seed/")):
		p.proxyHTTP(w, r, base, svcPath, ticket)
	default:
		fail(w, http.StatusMethodNotAllowed, "method_not_allowed", "not on this route")
	}
	return true
}

// proxyHTTP forwards one request of the allowlist, with only the ticket and the content type, and passes the answer's
// status, type and body back (bounded).
func (p *Plugin) proxyHTTP(w http.ResponseWriter, r *http.Request, base, svcPath, ticket string) {
	var body io.Reader
	if r.Method == http.MethodPost {
		b, err := io.ReadAll(http.MaxBytesReader(w, r.Body, cloudProxyBody))
		if err != nil {
			fail(w, http.StatusRequestEntityTooLarge, "too_large", "the body is too large")
			return
		}
		body = strings.NewReader(string(b))
	}
	req, err := http.NewRequestWithContext(r.Context(), r.Method, base+svcPath, body)
	if err != nil {
		fail(w, http.StatusBadGateway, "cloud_unavailable", "the cloud service could not be asked")
		return
	}
	req.Header.Set("X-Relay-Cloud-Ticket", ticket)
	if ct := r.Header.Get("Content-Type"); ct != "" {
		req.Header.Set("Content-Type", ct)
	}
	res, err := cloudProxyClient().Do(req)
	if err != nil {
		p.API.LogWarn("relay browser: the cloud service could not be reached (device route)", "path", svcPath, "error", err.Error())
		fail(w, http.StatusBadGateway, "cloud_unavailable", "the cloud service cannot be reached")
		return
	}
	defer res.Body.Close()
	// read whole (bounded) before answering: an answer over the cap is a 502, never a truncated 200
	data, err := io.ReadAll(io.LimitReader(res.Body, int64(cloudProxyAnswer)+1))
	if err != nil {
		fail(w, http.StatusBadGateway, "cloud_unavailable", "the cloud service's answer broke off")
		return
	}
	if len(data) > cloudProxyAnswer {
		fail(w, http.StatusBadGateway, "too_large", "the cloud service's answer is too large")
		return
	}
	if ct := res.Header.Get("Content-Type"); ct != "" {
		w.Header().Set("Content-Type", ct)
	}
	w.WriteHeader(res.StatusCode)
	_, _ = w.Write(data)
}

// proxySocket: the upgrade is made upstream first (its answer decides); on 101 the device's connection is hijacked,
// the 101 relayed, and the bytes piped both ways until one side closes or the pipe is idle.
func (p *Plugin) proxySocket(w http.ResponseWriter, r *http.Request, base, svcPath, ticket, user, device string) {
	if !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") || !headerHasToken(r.Header, "Connection", "upgrade") ||
		r.Header.Get("Sec-WebSocket-Key") == "" {
		fail(w, http.StatusBadRequest, "not_websocket", "a WebSocket upgrade is required")
		return
	}
	if n := proxySockets.Add(1); n > cloudProxyMaxSockets {
		proxySockets.Add(-1)
		fail(w, http.StatusServiceUnavailable, "busy", "too many cloud sockets on this server")
		return
	}
	defer proxySockets.Add(-1)
	up, err := url.Parse(base)
	if err != nil || (up.Scheme != "http" && up.Scheme != "https") {
		fail(w, http.StatusBadGateway, "cloud_unavailable", "the tier URL is not http(s)")
		return
	}
	host := up.Host
	if up.Port() == "" {
		host = net.JoinHostPort(up.Hostname(), map[string]string{"http": "80", "https": "443"}[up.Scheme])
	}
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	var upConn net.Conn
	if up.Scheme == "https" {
		upConn, err = tls.DialWithDialer(dialer, "tcp", host, &tls.Config{ServerName: up.Hostname(), MinVersion: tls.VersionTLS12})
	} else {
		upConn, err = dialer.Dial("tcp", host)
	}
	if err != nil {
		p.API.LogWarn("relay browser: the cloud service could not be reached (device socket)", "error", err.Error())
		fail(w, http.StatusBadGateway, "cloud_unavailable", "the cloud service cannot be reached")
		return
	}
	defer upConn.Close()
	_ = upConn.SetDeadline(time.Now().Add(15 * time.Second))
	target := strings.TrimRight(up.Path, "/") + svcPath + "?ticket=" + url.QueryEscape(ticket)
	var b strings.Builder
	fmt.Fprintf(&b, "GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n", target, up.Host)
	for _, h := range []string{"Sec-WebSocket-Key", "Sec-WebSocket-Version", "Sec-WebSocket-Extensions", "Sec-WebSocket-Protocol"} {
		if v := r.Header.Get(h); v != "" && !strings.ContainsAny(v, "\r\n") {
			fmt.Fprintf(&b, "%s: %s\r\n", h, v)
		}
	}
	b.WriteString("\r\n")
	if _, err := io.WriteString(upConn, b.String()); err != nil {
		fail(w, http.StatusBadGateway, "cloud_unavailable", "the cloud service cannot be reached")
		return
	}
	upReader := bufio.NewReader(upConn)
	res, err := http.ReadResponse(upReader, nil)
	if err != nil {
		fail(w, http.StatusBadGateway, "cloud_unavailable", "the cloud service did not answer the upgrade")
		return
	}
	if res.StatusCode != http.StatusSwitchingProtocols {
		// The service refused (its own ticket check, a bad request): its status and a short body go back as they are.
		defer res.Body.Close()
		if ct := res.Header.Get("Content-Type"); ct != "" {
			w.Header().Set("Content-Type", ct)
		}
		w.WriteHeader(res.StatusCode)
		_, _ = io.Copy(w, io.LimitReader(res.Body, 4096))
		return
	}
	hj, ok := w.(http.Hijacker)
	if !ok {
		fail(w, http.StatusInternalServerError, "no_hijack", "this server cannot carry a WebSocket to a plugin")
		return
	}
	client, clientRW, err := hj.Hijack()
	if err != nil {
		return
	}
	defer client.Close()
	// The server's read and write timeouts stay on a hijacked connection (Mattermost's ReadTimeout/WriteTimeout,
	// 300 s): cleared on both sides; idleness is this pipe's own (cloudProxyIdle).
	_ = client.SetDeadline(time.Time{})
	_ = upConn.SetDeadline(time.Time{})
	var head strings.Builder
	head.WriteString("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n")
	for _, h := range []string{"Sec-WebSocket-Accept", "Sec-WebSocket-Extensions", "Sec-WebSocket-Protocol"} {
		if v := res.Header.Get(h); v != "" {
			fmt.Fprintf(&head, "%s: %s\r\n", h, v)
		}
	}
	head.WriteString("\r\n")
	if _, err := io.WriteString(client, head.String()); err != nil {
		return
	}
	defer p.trackDeviceSocket(user, device)()
	pipe(client, clientRW.Reader, upConn, upReader, cloudProxyIdle)
}

// pipe copies both ways (each side read through its buffered reader, which may already hold bytes) until either side
// ends or nothing moves for idle; then both are closed.
func pipe(a net.Conn, aR io.Reader, b net.Conn, bR io.Reader, idle time.Duration) {
	var last atomic.Int64
	last.Store(time.Now().UnixNano())
	done := make(chan struct{}, 2)
	cp := func(dst net.Conn, src io.Reader) {
		buf := make([]byte, 32<<10)
		for {
			n, err := src.Read(buf)
			if n > 0 {
				last.Store(time.Now().UnixNano())
				if _, werr := dst.Write(buf[:n]); werr != nil {
					break
				}
			}
			if err != nil {
				break
			}
		}
		done <- struct{}{}
	}
	go cp(b, aR)
	go cp(a, bR)
	tick := time.NewTicker(min(idle/3, 10*time.Second))
	defer tick.Stop()
	for {
		select {
		case <-done:
			_ = a.Close()
			_ = b.Close()
			<-done
			return
		case <-tick.C:
			if time.Since(time.Unix(0, last.Load())) > idle {
				_ = a.Close()
				_ = b.Close()
				<-done
				<-done
				return
			}
		}
	}
}

func headerHasToken(h http.Header, name, token string) bool {
	for _, v := range h.Values(name) {
		for _, t := range strings.Split(v, ",") {
			if strings.EqualFold(strings.TrimSpace(t), token) {
				return true
			}
		}
	}
	return false
}

// cloudDevicePublicURL: the device's base URL of a tier through this plugin, "" without a Site URL.
func (p *Plugin) cloudDevicePublicURL(tier string) string {
	site := strings.TrimRight(strings.TrimSpace(p.siteURL()), "/")
	if site == "" {
		return ""
	}
	return site + "/plugins/" + pluginID + cloudDevicePathPrefix + tier
}

func (p *Plugin) siteURL() string {
	if p.cloud.siteURL != "" {
		return p.cloud.siteURL
	}
	if c := p.API.GetConfig(); c != nil && c.ServiceSettings.SiteURL != nil {
		return *c.ServiceSettings.SiteURL
	}
	return ""
}
