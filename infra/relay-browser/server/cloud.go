package main

// The cloud browser hand-off (docs/relay-cloud-handoff.md; the wire: docs/relay-cloud-wire.md; plugin 0.16.0).
//
// With Settings › Cloud browser on, an agent's task page keeps running in a cloud browser while Relay is closed. The
// plugin owns the hand-off's state: the person's setting (cloudpref:<user>), the device's ticket for the service, one
// route per (person, site) changed only by compare-and-set on its epoch (cloud_routes.go), and the commands of a
// routed site: held while the site is committed or moving, forwarded to the service while the cloud holds it, and
// re-targeted on every route change (cloud_commands.go).
//
// This file: the admin's settings, the person's settings, the ticket, presence, the site rule, the HTTP calls to the
// service, and the route tables. The rest of the plugin calls in through one-line hooks (ServeHTTP, checkCommand,
// createCommand, claim, settle, ended, cancelCommand, afterResult, view, the presence route and /v2/config).

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
	"golang.org/x/net/publicsuffix"
)

const (
	tierAuto     = "auto"
	tierStandard = "standard"
	tierReliable = "reliable"

	featureCloudHandoff = "cloud_handoff"
	cloudSecretHeader   = "X-Relay-Cloud-Secret"
	// cloudDevicePrefix: the device name of a cloud tier ("cloud:standard", "cloud:reliable").
	cloudDevicePrefix = "cloud:"

	cloudTicketTTL = 10 * time.Minute
	// cloudPresenceFresh: a /v2/presence this recent means a device of the person is there.
	cloudPresenceFresh = 15 * time.Second
	// cloudCallTimeout: the longest a call to the service may take (they run in goroutines).
	cloudCallTimeout = 5 * time.Second
	cloudRouteTTL    = 30 * 24 * time.Hour
	cloudTaskTTL     = 7 * 24 * time.Hour
	cloudIndexTTL    = 24 * time.Hour
	cloudSeenTTL     = 24 * time.Hour
	// cloudMaxForwards: automatic retries of a failed forward stop after this many tries (a later route change or a
	// new command of the site tries again).
	cloudMaxForwards = 6
	maxKeptOnPhone   = 200
	// cloudMovingLimit: the service bounds a takeover at 18 s and answers its route at once; a route still moving
	// after this went with a service that died mid-move and goes back to the phone (failed: cloud_restarted).
	cloudMovingLimit = 30 * time.Second
	// cloudSendTries: calls to the service that change its state (committed, unfenced, giveback, stop, need) are
	// tried this many times, 1 s apart and doubling, until it answers.
	cloudSendTries = 4
)

// cloudConfig is the admin's part of the configuration (plugin.json settings_schema), embedded in configuration.
type cloudConfig struct {
	CloudHandoffEnabled       bool
	CloudStandardURL          string
	CloudReliableURL          string
	CloudPublicStandardURL    string
	CloudPublicReliableURL    string
	CloudServiceSecret        string
	CloudAllowedUsers         string
	CloudAutoOnUsers          string
	CloudStandardRunsCommands bool
	// CloudOffByDefault (docs/relay-cloud-first.md, plugin 0.22.0): false (the zero value, so no admin edit is needed)
	// turns the cloud browser on for every person the allowlist admits until they turn it off themselves; true keeps
	// it off unless the auto-on list names them.
	CloudOffByDefault bool
	// CloudPhoneFirst: false (the zero value) runs cloud-first: new agent task pages open in the cloud and come to the
	// phone only for a hand-over. True restores the phone-first model of docs/relay-cloud-handoff.md exactly.
	CloudPhoneFirst bool
}

// cloudFirst: the plugin opens new agent task pages in the cloud (docs/relay-cloud-first.md).
func (c cloudConfig) cloudFirst() bool { return !c.CloudPhoneFirst }

// cloudAvailable: the server offers the feature (enabled, a secret, at least one tier).
func (c cloudConfig) cloudAvailable() bool {
	return c.CloudHandoffEnabled && strings.TrimSpace(c.CloudServiceSecret) != "" && (c.cloudTierURL(tierStandard) != "" || c.cloudTierURL(tierReliable) != "")
}

func (c cloudConfig) cloudTiers() []string {
	tiers := []string{}
	for _, t := range []string{tierStandard, tierReliable} {
		if c.cloudTierURL(t) != "" {
			tiers = append(tiers, t)
		}
	}
	return tiers
}

// cloudTierURL: the tier as the plugin reaches it.
func (c cloudConfig) cloudTierURL(tier string) string {
	switch tier {
	case tierStandard:
		return strings.TrimRight(strings.TrimSpace(c.CloudStandardURL), "/")
	case tierReliable:
		return strings.TrimRight(strings.TrimSpace(c.CloudReliableURL), "/")
	}
	return ""
}

// cloudPublicURL: the tier as devices reach it when the admin set it ("" otherwise).
func (c cloudConfig) cloudPublicURL(tier string) string {
	public := c.CloudPublicStandardURL
	if tier == tierReliable {
		public = c.CloudPublicReliableURL
	}
	return strings.TrimRight(strings.TrimSpace(public), "/")
}

// cloudServiceURL: the tier as devices reach it: the admin's public URL, else through this plugin
// ({SiteURL}/plugins/org.relaychat.browser/v2/cloud/device/<tier>, cloud_proxy.go), else (no Site URL) the URL the
// plugin uses.
func (p *Plugin) cloudServiceURL(c cloudConfig, tier string) string {
	if public := c.cloudPublicURL(tier); public != "" {
		return public
	}
	if viaPlugin := p.cloudDevicePublicURL(tier); viaPlugin != "" {
		return viaPlugin
	}
	return c.cloudTierURL(tier)
}

// A healthy worker can be full. Its existing tabs must remain reachable for give-back.
// Share each tier's probe. A short link hiccup must not send unrelated
// tabs to the phone for the duration of a successful (15s) cache entry.
func (p *Plugin) cloudReachable(tier string) bool {
	cfg := p.config()
	base := cfg.cloudTierURL(tier)
	if base == "" || !cfg.cloudAvailable() {
		return false
	}
	now := p.clock()
	p.cloud.healthMu.Lock()
	if h, ok := p.cloud.health[base]; ok {
		ttl := 15 * time.Second
		if !h.ok {
			ttl = 2 * time.Second
		}
		if age := now.Sub(h.at); age >= 0 && age < ttl {
			p.cloud.healthMu.Unlock()
			return h.ok
		}
	}
	if pending := p.cloud.probes[base]; pending != nil {
		p.cloud.healthMu.Unlock()
		<-pending.done
		return pending.ok
	}
	pending := &cloudProbe{done: make(chan struct{})}
	if p.cloud.probes == nil {
		p.cloud.probes = map[string]*cloudProbe{}
	}
	p.cloud.probes[base] = pending
	p.cloud.healthMu.Unlock()

	// Only retry the read-only readiness probe. A broken response, a
	// redirect or a negative health answer never admits a browser.
	ok, transient := probeCloudService(base, 2*time.Second)
	if transient {
		ok, _ = probeCloudService(base, time.Second)
	}
	p.cloud.healthMu.Lock()
	if p.cloud.health == nil {
		p.cloud.health = map[string]cloudHealth{}
	}
	p.cloud.health[base] = cloudHealth{at: p.clock(), ok: ok}
	delete(p.cloud.probes, base)
	pending.ok = ok
	close(pending.done)
	p.cloud.healthMu.Unlock()
	return ok
}

type cloudProbe struct {
	done chan struct{}
	ok   bool
}

func probeCloudService(base string, timeout time.Duration) (ok, transient bool) {
	req, err := http.NewRequest(http.MethodGet, base+"/health", nil)
	if err != nil {
		return false, false
	}
	// /health needs no secret, and gets none.
	client := &http.Client{
		Timeout:       timeout,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	res, err := client.Do(req)
	if err != nil {
		return false, true
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return false, res.StatusCode == http.StatusBadGateway || res.StatusCode == http.StatusGatewayTimeout
	}
	const maxHealthSize = 4096
	raw, readErr := io.ReadAll(io.LimitReader(res.Body, maxHealthSize+1))
	var health struct {
		OK bool `json:"ok"`
	}
	return readErr == nil && len(raw) <= maxHealthSize && json.Unmarshal(raw, &health) == nil && health.OK, false
}

type cloudHealth struct {
	at time.Time
	ok bool
}

// cloudTierFor resolves the person's engine choice to a configured tier. Automatic is Standard once the parity gate
// passed (CloudStandardRunsCommands), Reliable until then; a choice whose tier is not configured falls to the other.
func (c cloudConfig) cloudTierFor(choice string) string {
	std, rel := c.cloudTierURL(tierStandard) != "", c.cloudTierURL(tierReliable) != ""
	switch choice {
	case tierStandard:
		// Before the parity gate Standard runs no bot commands: a site goes to Reliable when it is configured, so the
		// tier that holds a site is always the one that runs its commands.
		if std && (c.CloudStandardRunsCommands || !rel) {
			return tierStandard
		}
		if rel {
			return tierReliable
		}
		return tierStandard
	case tierReliable:
		if rel || !std {
			return tierReliable
		}
		return tierStandard
	}
	if std && (c.CloudStandardRunsCommands || !rel) {
		return tierStandard
	}
	if rel {
		return tierReliable
	}
	return tierStandard
}

// cloudCommandTier: the tier that runs the bot's commands of a site: always the tier that holds it (it has the page).
// The parity gate is applied when a site is committed (cloudTierFor), never by sending commands to a tier without
// the site's page.
func (c cloudConfig) cloudCommandTier(routeTier string) string { return routeTier }

// listEntries: a user list (usernames or ids, comma, space or newline separated), lower case, without '@'.
func listEntries(raw string) []string {
	var out []string
	for _, f := range strings.FieldsFunc(raw, func(r rune) bool { return r == ',' || r == ' ' || r == '\n' || r == '\r' || r == '\t' || r == ';' }) {
		if f = strings.ToLower(strings.TrimPrefix(strings.TrimSpace(f), "@")); f != "" {
			out = append(out, f)
		}
	}
	return out
}

// userListed: the user is named in the list, by id or username (an empty list names nobody).
func (p *Plugin) userListed(raw, userID string) bool {
	entries := listEntries(raw)
	if len(entries) == 0 {
		return false
	}
	name := ""
	if u, err := p.API.GetUser(userID); err == nil && u != nil {
		name = strings.ToLower(u.Username)
	}
	for _, e := range entries {
		if e == strings.ToLower(userID) || (name != "" && e == name) {
			return true
		}
	}
	return false
}

// MARK: the person's setting

type cloudPref struct {
	// Enabled: nil until the person sets it (then the admin's auto-on decides).
	Enabled     *bool    `json:"enabled,omitempty"`
	Tier        string   `json:"tier,omitempty"`
	KeptOnPhone []string `json:"kept_on_phone,omitempty"`
}

func cloudPrefKey(user string) string { return "cloudpref:" + user }

func (p *Plugin) readCloudPref(user string) cloudPref {
	var pref cloudPref
	if raw, _ := p.kvGet(cloudPrefKey(user)); raw != nil {
		_ = json.Unmarshal(raw, &pref)
	}
	if pref.Tier != tierStandard && pref.Tier != tierReliable {
		pref.Tier = tierAuto
	}
	return pref
}

// cloudPerson is what the plugin knows of one person's cloud browser.
type cloudPerson struct {
	cfg                                               configuration
	available, allowed, adminOn, enabled, setByPerson bool
	// defaultOn: the setting is on for this person until they turn it off (CloudOffByDefault false, or the auto-on
	// list names them).
	defaultOn bool
	pref      cloudPref
	// tier: the configured tier the person's choice resolves to.
	tier string
}

// active: the person's pages may move (the server offers it, the person is allowed and has it on).
func (cp cloudPerson) active() bool { return cp.available && cp.allowed && cp.enabled }

// cloudFirst: the person's new agent task pages open in the cloud.
func (cp cloudPerson) cloudFirst() bool { return cp.active() && cp.cfg.cloudFirst() }

func (cp cloudPerson) keptOnPhone(site string) bool {
	for _, s := range cp.pref.KeptOnPhone {
		if s == site {
			return true
		}
	}
	return false
}

func (p *Plugin) cloudPersonFor(user string) cloudPerson {
	cfg := p.config()
	cp := cloudPerson{cfg: cfg, available: cfg.cloudAvailable()}
	if !cp.available {
		return cp
	}
	cp.allowed = len(listEntries(cfg.CloudAllowedUsers)) == 0 || p.userListed(cfg.CloudAllowedUsers, user)
	cp.adminOn = p.userListed(cfg.CloudAutoOnUsers, user)
	cp.pref = p.readCloudPref(user)
	cp.setByPerson = cp.pref.Enabled != nil
	cp.defaultOn = cp.adminOn || !cfg.CloudOffByDefault
	cp.enabled = cp.defaultOn
	if cp.setByPerson {
		cp.enabled = *cp.pref.Enabled
	}
	cp.tier = cfg.cloudTierFor(cp.pref.Tier)
	return cp
}

// cloudFeatures: /v2/config's features, with cloud_handoff when the server offers it (hook in ServeHTTP).
func (p *Plugin) cloudFeatures(base []string) []string {
	if !p.config().cloudAvailable() {
		return base
	}
	return append(append([]string(nil), base...), featureCloudHandoff)
}

// cloudConfigView: /v2/config's cloud object for the person (hook in ServeHTTP).
func (p *Plugin) cloudConfigView(user string) map[string]any {
	cp := p.cloudPersonFor(user)
	return map[string]any{"available": cp.available, "allowed": cp.available && cp.allowed, "auto_on": cp.adminOn,
		"tiers": cp.cfg.cloudTiers(), "standard_runs_commands": cp.cfg.CloudStandardRunsCommands,
		"default_on": cp.available && cp.allowed && cp.defaultOn, "cloud_first": cp.cfg.cloudFirst()}
}

func (p *Plugin) settingsView(cp cloudPerson) map[string]any {
	kept := cp.pref.KeptOnPhone
	if kept == nil {
		kept = []string{}
	}
	return map[string]any{"enabled": cp.enabled, "tier": cp.pref.Tier, "kept_on_phone": kept, "admin_on": cp.adminOn,
		"set_by_person": cp.setByPerson, "available": cp.available, "allowed": cp.available && cp.allowed,
		"active": cp.active(), "resolved_tier": cp.tier,
		"default_on": cp.available && cp.allowed && cp.defaultOn, "cloud_first": cp.cfg.cloudFirst(),
		// reachable: the person's tier answers now (false: "Cloud unreachable · pages stay on the phone")
		"reachable": cp.available && cp.allowed && p.cloudReachable(cp.tier)}
}

// PUT /v2/cloud/settings {enabled?, tier?, kept_on_phone?}
func (p *Plugin) handleCloudSettingsPut(w http.ResponseWriter, r *http.Request, actor string) {
	cp := p.cloudPersonFor(actor)
	if !cp.available || !cp.allowed {
		fail(w, http.StatusForbidden, "cloud_not_allowed", "the cloud browser is not available for this account on this server")
		return
	}
	var in struct {
		Enabled     *bool     `json:"enabled"`
		Tier        *string   `json:"tier"`
		KeptOnPhone *[]string `json:"kept_on_phone"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	pref := cp.pref
	if in.Enabled != nil {
		on := *in.Enabled
		pref.Enabled = &on
	}
	if in.Tier != nil {
		switch *in.Tier {
		case tierAuto, tierStandard, tierReliable:
			pref.Tier = *in.Tier
		default:
			fail(w, http.StatusBadRequest, "bad_request", "tier is auto, standard or reliable")
			return
		}
	}
	if in.KeptOnPhone != nil {
		kept, seen := []string{}, map[string]bool{}
		for _, s := range *in.KeptOnPhone {
			site := cleanSiteName(s)
			if site == "" || seen[site] || len(kept) >= maxKeptOnPhone {
				continue
			}
			seen[site] = true
			kept = append(kept, site)
		}
		pref.KeptOnPhone = kept
	}
	value, _ := json.Marshal(pref)
	if _, appErr := p.API.KVSetWithOptions(cloudPrefKey(actor), value, model.PluginKVSetOptions{}); appErr != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the setting could not be stored")
		return
	}
	next := p.cloudPersonFor(actor)
	if cp.active() && !next.active() {
		// Turned off: every site the cloud holds or is about to take comes back.
		p.cloudBringAllBack(actor, "person")
	}
	writeJSON(w, http.StatusOK, p.settingsView(next))
}

// cleanSiteName: a site as the person wrote it (a host or URL) → its site.
func cleanSiteName(s string) string {
	s = strings.ToLower(strings.TrimSpace(s))
	if s == "" || len(s) > 253 {
		return ""
	}
	if !strings.Contains(s, "://") {
		s = "https://" + s
	}
	return siteOfURL(s)
}

// MARK: the ticket

// cloudTicket: v1.<user_id>.<device_id>.<exp_ms>.<sig>, sig = base64url (no padding) of HMAC-SHA256(secret,
// "v1.<user_id>.<device_id>.<exp_ms>").
func cloudTicket(secret, user, device string, exp int64) string {
	payload := fmt.Sprintf("v1.%s.%s.%d", user, device, exp)
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(payload))
	return payload + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

// POST /v2/cloud/ticket {device_id} → {ticket, expires_at, service_url, tier}
func (p *Plugin) handleCloudTicket(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		DeviceID string `json:"device_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || !validID(in.DeviceID) {
		fail(w, http.StatusBadRequest, "bad_request", "device_id (8 to 64 letters, digits, - or _) is required")
		return
	}
	cp := p.cloudPersonFor(actor)
	if !cp.available || !cp.allowed {
		fail(w, http.StatusForbidden, "cloud_not_allowed", "the cloud browser is not available for this account on this server")
		return
	}
	if !cp.enabled {
		fail(w, http.StatusForbidden, "cloud_off", "the cloud browser is off in this person's settings")
		return
	}
	if !p.cloudReachable(cp.tier) {
		fail(w, http.StatusServiceUnavailable, "cloud_unavailable", "the cloud browser cannot be reached just now; pages stay on the phone")
		return
	}
	exp := p.clock().Add(cloudTicketTTL).UnixMilli()
	writeJSON(w, http.StatusOK, map[string]any{"ticket": cloudTicket(cp.cfg.CloudServiceSecret, actor, in.DeviceID, exp),
		"expires_at": exp, "service_url": p.cloudServiceURL(cp.cfg.cloudConfig, cp.tier), "tier": cp.tier})
}

// MARK: presence

type cloudSeen struct {
	At     int64  `json:"at"`
	Device string `json:"device,omitempty"`
}

func cloudSeenKey(user string) string { return "cloudseen:" + user }

// cloudSawPresence records a /v2/presence (hook in handlePresence): the service's dead-man rule asks for it.
func (p *Plugin) cloudSawPresence(user, device string) {
	if !p.config().cloudAvailable() {
		return
	}
	value, _ := json.Marshal(cloudSeen{At: p.clock().UnixMilli(), Device: trimRunes(device, 64)})
	_, _ = p.API.KVSetWithOptions(cloudSeenKey(user), value, model.PluginKVSetOptions{ExpireInSeconds: int64(cloudSeenTTL / time.Second)})
}

// cloudPresence: whether a device of the person is there (a Mattermost WebSocket, i.e. a status other than offline,
// or a /v2/presence in the last 15 s), and when one was last seen.
func (p *Plugin) cloudPresence(user string) (online bool, lastSeen int64) {
	now := p.clock().UnixMilli()
	if raw, _ := p.kvGet(cloudSeenKey(user)); raw != nil {
		var seen cloudSeen
		if json.Unmarshal(raw, &seen) == nil {
			lastSeen = seen.At
			if now-seen.At < cloudPresenceFresh.Milliseconds() {
				online = true
			}
		}
	}
	if st, err := p.API.GetUserStatus(user); err == nil && st != nil {
		if st.Status != model.StatusOffline {
			online = true
		}
		lastSeen = max(lastSeen, st.LastActivityAt)
	}
	return online, lastSeen
}

// MARK: the site rule

// siteOfURL: the site (docs/relay-cloud-wire.md) of an http(s) URL; "" for other schemes (relayapp://, about:).
func siteOfURL(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") {
		return ""
	}
	return siteOfHost(u.Hostname())
}

// siteOfHost: the registrable domain (eTLD+1) of a host, lower case. An IP is its own site; <IP>.sslip.io and
// <IP>.nip.io hosts (and their subdomains) are <IP>.sslip.io; localtest.me and its subdomains are localtest.me.
func siteOfHost(host string) string {
	host = strings.TrimSuffix(strings.ToLower(strings.TrimSpace(host)), ".")
	if host == "" {
		return ""
	}
	if net.ParseIP(strings.Trim(host, "[]")) != nil {
		return strings.Trim(host, "[]")
	}
	labels := strings.Split(host, ".")
	n := len(labels)
	for _, svc := range []string{"sslip.io", "nip.io"} {
		if !strings.HasSuffix(host, "."+svc) {
			continue
		}
		if n >= 6 && net.ParseIP(strings.Join(labels[n-6:n-2], ".")) != nil {
			return strings.Join(labels[n-6:], ".")
		}
		if n >= 3 {
			// 127-0-0-1.sslip.io, app-127-0-0-1.sslip.io: the label under the service is the site.
			return strings.Join(labels[n-3:], ".")
		}
	}
	if host == "localtest.me" || strings.HasSuffix(host, ".localtest.me") {
		return "localtest.me"
	}
	if host == "localhost" || strings.HasSuffix(host, ".localhost") {
		return "localhost"
	}
	if site, err := publicsuffix.EffectiveTLDPlusOne(host); err == nil {
		return site
	}
	return host
}

// MARK: plugin → service

// cloudState: the hand-off's in-memory parts (the HTTP client, the goroutines of calls to the service, test seams).
type cloudState struct {
	once   sync.Once
	client *http.Client
	wg     sync.WaitGroup
	// retryBase: the first retry of a failed forward waits this long, doubling (test seam; default 1 s).
	retryBase time.Duration
	// holdLimit: the longest a command stays held (test seam; default MaxTimeoutSeconds).
	holdLimit time.Duration
	// movingLimit: the longest a route stays moving before the plugin sends it back to the phone (test seam; default
	// cloudMovingLimit).
	movingLimit time.Duration
	// releaseWait: a command the service released while giving its site back is held this long before it is
	// re-targeted again, if the route did not move meanwhile (test seam; default 25 s).
	releaseWait time.Duration
	// stop ends the periodic sweep of stuck routes (OnDeactivate).
	stop chan struct{}
	// siteURL: the Site URL (test seam; default the server's ServiceSettings.SiteURL).
	siteURL string
	// health: each tier URL's last health answer (cloudReachable).
	healthMu sync.Mutex
	health   map[string]cloudHealth
	probes   map[string]*cloudProbe
}

func (p *Plugin) cloudClient() *http.Client {
	p.cloud.once.Do(func() {
		if p.cloud.client == nil {
			p.cloud.client = &http.Client{Timeout: cloudCallTimeout}
		}
	})
	return p.cloud.client
}

func (p *Plugin) cloudRetryBase() time.Duration {
	if p.cloud.retryBase > 0 {
		return p.cloud.retryBase
	}
	return time.Second
}

func (p *Plugin) cloudHoldLimit() time.Duration {
	if p.cloud.holdLimit > 0 {
		return p.cloud.holdLimit
	}
	return time.Duration(p.config().MaxTimeoutSeconds) * time.Second
}

// cloudGo runs a call to the service off the request (tests wait for them with p.cloud.wg).
func (p *Plugin) cloudGo(f func()) {
	p.cloud.wg.Add(1)
	go func() {
		defer p.cloud.wg.Done()
		f()
	}()
}

// cloudCall: one call to a tier's service with the secret; the status (0 when it could not be reached).
func (p *Plugin) cloudCall(tier, method, path string, body any) int {
	cfg := p.config()
	base := cfg.cloudTierURL(tier)
	if base == "" || !cfg.cloudAvailable() {
		return 0
	}
	var reader *bytes.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		reader = bytes.NewReader(b)
	} else {
		reader = bytes.NewReader(nil)
	}
	req, err := http.NewRequest(method, base+path, reader)
	if err != nil {
		return 0
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set(cloudSecretHeader, cfg.CloudServiceSecret)
	res, err := p.cloudClient().Do(req)
	if err != nil {
		p.API.LogWarn("relay browser: the cloud service could not be reached", "tier", tier, "path", path, "error", err.Error())
		return 0
	}
	_ = res.Body.Close()
	if res.StatusCode >= 300 {
		p.API.LogWarn("relay browser: the cloud service refused a call", "tier", tier, "path", path, "status", res.StatusCode)
	}
	return res.StatusCode
}

// cloudSend: a call to the service in a goroutine, tried again while the service cannot be reached or fails (5xx),
// cloudSendTries times in all; a 4xx answer is final.
func (p *Plugin) cloudSend(tier, path string, body any) {
	p.cloudSendOr(tier, path, body, nil)
}

func (p *Plugin) cloudSendOr(tier, path string, body any, onFailure func()) {
	if tier == "" {
		return
	}
	p.cloudGo(func() {
		for try := 0; try < cloudSendTries; try++ {
			if try > 0 {
				time.Sleep(p.cloudRetryBase() << (try - 1))
			}
			status := p.cloudCall(tier, http.MethodPost, path, body)
			if callOK(status) {
				return
			}
			if status != 0 && status < 500 {
				break
			}
		}
		p.API.LogWarn("relay browser: the cloud service did not take a call", "tier", tier, "path", path)
		if onFailure != nil {
			onFailure()
		}
	})
}

func (p *Plugin) cloudMovingLimit() time.Duration {
	if p.cloud.movingLimit > 0 {
		return p.cloud.movingLimit
	}
	return cloudMovingLimit
}

func (p *Plugin) cloudReleaseWait() time.Duration {
	if p.cloud.releaseWait > 0 {
		return p.cloud.releaseWait
	}
	return 25 * time.Second
}

func callOK(status int) bool { return status >= 200 && status < 300 }

// MARK: routes of the HTTP API

// serveCloud: the device's routes under /v2/cloud/ (the person's session).
func (p *Plugin) serveCloud(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v2/cloud/settings" && r.Method == http.MethodGet:
		writeJSON(w, http.StatusOK, p.settingsView(p.cloudPersonFor(actor)))
	case path == "/v2/cloud/settings" && r.Method == http.MethodPut:
		p.handleCloudSettingsPut(w, r, actor)
	case path == "/v2/cloud/ticket" && r.Method == http.MethodPost:
		p.handleCloudTicket(w, r, actor)
	case path == "/v2/cloud/routes" && r.Method == http.MethodGet:
		p.handleCloudRoutes(w, actor)
	case path == "/v2/cloud/commit" && r.Method == http.MethodPost:
		p.handleCloudCommit(w, r, actor)
	case path == "/v2/cloud/unfence" && r.Method == http.MethodPost:
		p.handleCloudUnfence(w, r, actor)
	case path == "/v2/cloud/bringback" && r.Method == http.MethodPost:
		p.handleCloudBringBack(w, r, actor)
	case path == "/v2/cloud/stop" && r.Method == http.MethodPost:
		p.handleCloudStop(w, r, actor)
	case path == "/v2/cloud/adopted" && r.Method == http.MethodPost:
		p.handleCloudAdopted(w, r, actor)
	case path == "/v2/cloud/allowed-bots" && (r.Method == http.MethodPut || r.Method == http.MethodGet):
		p.handleCloudAllowedBots(w, r, actor)
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

// serveCloudService: the service's routes under /v2/cloud/svc/, exempt from the Mattermost-User-Id gate and checked
// with the shared secret instead (hook at the top of ServeHTTP). False for any other path.
func (p *Plugin) serveCloudService(w http.ResponseWriter, r *http.Request) bool {
	path := strings.TrimSuffix(r.URL.Path, "/")
	if !strings.HasPrefix(path, "/v2/cloud/svc/") {
		return false
	}
	cfg := p.config()
	secret := cfg.CloudServiceSecret // trimmed once, in config()
	got := r.Header.Get(cloudSecretHeader)
	if secret == "" || subtle.ConstantTimeCompare([]byte(got), []byte(secret)) != 1 {
		fail(w, http.StatusForbidden, "forbidden", "the cloud service secret is missing or wrong")
		return true
	}
	switch {
	case path == "/v2/cloud/svc/route" && r.Method == http.MethodPost:
		p.handleSvcRoute(w, r)
	case path == "/v2/cloud/svc/presence" && r.Method == http.MethodGet:
		user := r.URL.Query().Get("user_id")
		if !model.IsValidId(user) {
			fail(w, http.StatusBadRequest, "bad_request", "user_id is required")
			return true
		}
		online, last := p.cloudPresence(user)
		writeJSON(w, http.StatusOK, map[string]any{"online": online, "last_seen": last})
	case strings.HasPrefix(path, "/v2/cloud/svc/commands/") && r.Method == http.MethodPost:
		id, verb, _ := strings.Cut(strings.TrimPrefix(path, "/v2/cloud/svc/commands/"), "/")
		switch verb {
		case "ack":
			p.handleSvcAck(w, r, id)
		case "result":
			p.handleSvcResult(w, r, id)
		case "release":
			p.handleSvcRelease(w, r, id)
		default:
			fail(w, http.StatusNotFound, "not_found", "unknown route")
		}
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
	return true
}

// hashedKey keeps a KV key within Mattermost's 150 characters (a long site is hashed).
func hashedKey(prefix, rest string) string {
	if len(prefix)+len(rest) <= 150 {
		return prefix + rest
	}
	sum := sha256.Sum256([]byte(rest))
	return prefix + "#" + hex.EncodeToString(sum[:16])
}
