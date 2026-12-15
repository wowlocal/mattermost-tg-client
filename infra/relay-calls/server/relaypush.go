package main

// The APNs sender for other Relay plugins (docs/relay-live-activity.md, "Review and decisions" 15): the browser
// plugin (org.relaychat.browser) sends its Live Activity pushes and, since 0.4.0, its Home Screen widget pushes
// (docs/relay-home-widgets.md, review decision 6: apns-push-type widgets) through this plugin, plugin to plugin
// (`p.API.PluginHTTP`), so the team's APNs key and its settings (APNsKeyPath, APNsKeyID, APNsTeamID) are read in one
// place only. These routes answer only inter-plugin requests from the plugins listed in pushClients: Mattermost sets
// Mattermost-Plugin-ID on those (and strips it from requests from outside), and an inter-plugin request carries no
// session, no user and no client address, which every request from outside has.
//
//	GET  /apns/status                                       {configured, push_types}
//	POST /apns/send {environment, token, topic, push_type, priority, expiration, collapse_id, payload}
//	                                                        200 {status, reason} (APNs' answer) | 503 not configured

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"strings"

	"github.com/mattermost/mattermost/server/public/plugin"
)

// pushClients: the plugins that may send through this plugin, and the push types each may send.
var pushClients = map[string][]string{
	"org.relaychat.browser": {"liveactivity", "widgets"},
}

// maxPushPayload: APNs' limit for a Live Activity or widget push (4 KB).
const maxPushPayload = 4096

type pushInput struct {
	Environment string          `json:"environment"`
	Token       string          `json:"token"`
	Topic       string          `json:"topic"`
	PushType    string          `json:"push_type"`
	Priority    int             `json:"priority"`
	Expiration  int64           `json:"expiration"`
	CollapseID  string          `json:"collapse_id"`
	Payload     json.RawMessage `json:"payload"`
}

// pushCaller: the plugin an inter-plugin request comes from, "" for any other request.
func pushCaller(c *plugin.Context, r *http.Request) string {
	if c == nil || c.SessionId != "" || c.IPAddress != "" || r.Header.Get("Mattermost-User-Id") != "" {
		return ""
	}
	caller := r.Header.Get("Mattermost-Plugin-ID")
	if _, ok := pushClients[caller]; !ok {
		return ""
	}
	return caller
}

// servePush: the /apns/ routes (ServeHTTP sends them here before its session check).
func (p *Plugin) servePush(c *plugin.Context, w http.ResponseWriter, r *http.Request) {
	caller := pushCaller(c, r)
	if caller == "" {
		fail(w, http.StatusForbidden, "Only Relay plugins may use this route.")
		return
	}
	p.mu.Lock()
	sender := p.voip
	p.mu.Unlock()
	switch {
	case r.URL.Path == "/apns/status" && r.Method == http.MethodGet:
		writeJSON(w, map[string]any{"configured": sender != nil, "push_types": pushClients[caller]})
	case r.URL.Path == "/apns/send" && r.Method == http.MethodPost:
		p.sendForPlugin(w, r, caller, sender)
	default:
		fail(w, http.StatusNotFound, "Unknown push endpoint.")
	}
}

func (p *Plugin) sendForPlugin(w http.ResponseWriter, r *http.Request, caller string, sender *apnsSender) {
	if sender == nil {
		fail(w, http.StatusServiceUnavailable, "No APNs key is configured.")
		return
	}
	var in pushInput
	body, err := io.ReadAll(io.LimitReader(r.Body, 2*maxPushPayload))
	if err != nil || json.Unmarshal(body, &in) != nil {
		fail(w, http.StatusBadRequest, "Invalid push.")
		return
	}
	token := strings.ToLower(in.Token)
	allowed := false
	for _, t := range pushClients[caller] {
		allowed = allowed || t == in.PushType
	}
	payload := bytes.TrimSpace(in.Payload)
	switch {
	case !allowed:
		fail(w, http.StatusForbidden, "This push type is not allowed.")
		return
	case !validPushToken(token) || (in.Environment != "sandbox" && in.Environment != "production"):
		fail(w, http.StatusBadRequest, "Invalid device.")
		return
	case !validPushTopic(in.Topic, in.PushType):
		fail(w, http.StatusBadRequest, "Invalid topic.")
		return
	case in.Priority != 5 && in.Priority != 10, in.Expiration < 0, len(in.CollapseID) > 64:
		fail(w, http.StatusBadRequest, "Invalid push headers.")
		return
	case len(payload) == 0 || payload[0] != '{' || len(payload) > maxPushPayload:
		fail(w, http.StatusBadRequest, "The payload must be a JSON object of at most 4 KB.")
		return
	}
	status, reason, err := sender.send(apnsPush{Environment: in.Environment, Token: token, Topic: in.Topic, PushType: in.PushType,
		Priority: in.Priority, Expiration: in.Expiration, CollapseID: in.CollapseID, Payload: payload})
	if err != nil {
		fail(w, http.StatusBadGateway, "APNs could not be reached.")
		return
	}
	writeJSON(w, map[string]any{"status": status, "reason": reason})
}

// validPushToken: an APNs device token in lowercase hex. A Live Activity's push token is longer than a device's (128
// bytes measured on iOS 27, 32 for VoIP).
func validPushToken(token string) bool {
	if len(token) < 64 || len(token) > 512 || len(token)%2 != 0 {
		return false
	}
	return validAPNsToken(token[:64]) && strings.Trim(token, "0123456789abcdef") == ""
}

// validPushTopic: a Live Activity topic is `<bundle id>.push-type.liveactivity`, a widget push's (WidgetKit, iOS 26)
// `<app bundle id>.push-type.widgets`.
func validPushTopic(topic, pushType string) bool {
	if pushType != "liveactivity" && pushType != "widgets" {
		return false
	}
	bundle, ok := strings.CutSuffix(topic, ".push-type."+pushType)
	return ok && validBundleID(bundle)
}
