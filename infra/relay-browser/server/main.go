// Relay Agent Browser: a bot sends one browser command for one person; the plugin pushes it to that person's
// Relay clients over the WebSocket, one client claims it, runs it and posts the result back. Contract v2
// (docs/relay-agent-browser.md): every command is one small KV record changed only by compare-and-set, its result
// a write-once KV key, and no HTTP request waits longer than about 20 s, so a restart of the plugin, a proxy's 60 s
// timeout or a bot that went away loses nothing.
//
//	bot    POST /v2/commands {id, user_id, channel_id, action, args, timeout_ms}  200 done | 202 running (≤20 s)
//	bot    GET  /v2/commands/{id}?wait=20                                         the same answer, again
//	bot    POST /v2/commands/{id}/cancel                                          cancelled_before_run | cancel_requested_running
//	plugin → WS custom_org.relaychat.browser_command (to user_id)                 {id, action, args, bot_*, deadline, …}
//	client POST /v2/commands/{id}/ack {device_id, contract_version}               the claim: one device runs it
//	client POST /v2/commands/{id}/progress {device_id, phase}                     asking the person / running (routing.go)
//	client POST /v2/commands/{id}/result?device_id=…                              the result, write-once
//	plugin → WS custom_org.relaychat.browser_resolved {id, reason}                other devices drop it
//	plugin → WS custom_org.relaychat.browser_cancel {id}                          the bot cancelled a claimed command
//	bot    GET  /v2/handovers/{id}?wait=20                                        a hand-over: active → done | …
//	client POST /v2/handovers/{id}/end {state, …}                                 the person ended it
//	app    POST /v2/app-calls … / bot GET /v2/app-calls/next …                     relay.agent (agentcalls.go)
//	bot    POST /v2/wakes, GET /v2/wakes/{id} / client POST /v2/presence            the presence wake
//	client POST /v2/debug/bench / GET (a bot: ?user_id=)                          the Apps tab's scroll benchmark (bench.go)
//	bot    POST /v2/widgets, POST /v2/widgets/{post_id}/data                        Telegram-format widgets in chat (widgetposts.go)
//	client POST /v2/widget-queries, GET /v2/widget-queries/{id}                     a widget's request to its bot (widgetposts.go)
//	client POST /v2/app-tasks, GET /v2/app-tasks/{id} / bot …/update                 app tasks: a widget sends the bot on a job (apptasks.go)
//
// v1 (one request of the bot held until the result) stays for older bots and clients, on the same records.
//
// The plugin never decides what a command may do: the client asks the person before a bot drives its browser.
// The one exception is eval (JavaScript the bot wrote): it is off unless EvalAllowedSites lists sites, and the
// command carries that list so the client refuses other sites without asking; the plugin posts a note of each run
// in the channel (PostEvalNotes).
package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
	"github.com/mattermost/mattermost/server/public/plugin"
)

const (
	pluginID = "org.relaychat.browser"
	// contractVersion is what the plugin speaks; a client tells its own in the ack (v1 clients say nothing).
	contractVersion = 2

	defaultTimeout = 30 * time.Second
	minTimeout     = 2 * time.Second
	ackTimeout     = 8 * time.Second
	// maxWait: the longest any v2 request waits (Mattermost's WriteTimeout and proxies cut longer ones).
	maxWait = 20 * time.Second
	// pollInterval: waiters re-read the KV this often besides the local wake.
	pollInterval   = time.Second
	maxWakers      = 4096
	maxArgsBytes   = 64 << 10
	maxResultBytes = 12 << 20
	maxEvalCode    = 32 << 10
)

type configuration struct {
	AllowHumanCallers bool
	MaxTimeoutSeconds int
	// EvalAllowedSites: host patterns (parseSites) where a bot may run JavaScript; empty turns eval off.
	EvalAllowedSites string
	// PostEvalNotes: nil (never saved) means the default, true.
	PostEvalNotes *bool
	// WidgetsEnabled: Telegram-format widgets render on devices (/v2/config's widgets_enabled, the device's kill
	// switch) and their requests reach bots. nil (never saved) means the default, true.
	WidgetsEnabled *bool
	// WidgetBots: the bots whose widgets Relay draws and whose widget requests are served, as usernames or user ids
	// (comma or space separated); empty means every bot.
	WidgetBots string
	// ForwardCopyEnabled: POST /v2/forward copies forwarded posts with their files (forward.go) and /v2/config
	// advertises forward_copy. nil (never saved) means the default, true.
	ForwardCopyEnabled *bool
	// cloudConfig: the cloud browser hand-off's settings (cloud.go).
	cloudConfig
}

// widgetBotEntries: WidgetBots split, lowercased, without a leading @.
func (c configuration) widgetBotEntries() []string {
	var out []string
	for _, f := range strings.FieldsFunc(c.WidgetBots, func(r rune) bool { return r == ',' || r == ' ' || r == '\n' || r == '\t' }) {
		if f = strings.ToLower(strings.TrimPrefix(strings.TrimSpace(f), "@")); f != "" {
			out = append(out, f)
		}
	}
	return out
}

// widgetBotAllowed: whether this bot user's widgets may render and be asked (WidgetBots empty: every bot).
func (c configuration) widgetBotAllowed(user *model.User) bool {
	entries := c.widgetBotEntries()
	if len(entries) == 0 {
		return true
	}
	for _, e := range entries {
		if user != nil && (e == strings.ToLower(user.Id) || e == strings.ToLower(user.Username)) {
			return true
		}
	}
	return false
}

// widgetBotIDs: the allowlist as user ids, for /v2/config (usernames resolved; unknown ones left out). Nil: every bot.
func (p *Plugin) widgetBotIDs() []string {
	entries := p.config().widgetBotEntries()
	if len(entries) == 0 {
		return nil
	}
	ids := []string{}
	for _, e := range entries {
		if model.IsValidId(e) {
			ids = append(ids, e)
		} else if u, appErr := p.API.GetUserByUsername(e); appErr == nil && u != nil {
			ids = append(ids, u.Id)
		}
	}
	return ids
}

func (c configuration) postEvalNotes() bool {
	return c.PostEvalNotes == nil || *c.PostEvalNotes
}

func (c configuration) widgetsEnabled() bool {
	return c.WidgetsEnabled == nil || *c.WidgetsEnabled
}

type Plugin struct {
	plugin.MattermostPlugin

	mu sync.Mutex
	// wakers: a channel per command or hand-over id, closed when it changes on this node (the local wake).
	wakers map[string]chan struct{}

	// Test seams; zero means the default.
	now     func() time.Time
	ackWait time.Duration
	// callClaim: an app call's claim window (callClaimWindow).
	callClaim time.Duration
	maxWait   time.Duration
	poll      time.Duration
	// preferD, stallD, progressD: the routing windows (routing.go).
	preferD   time.Duration
	stallD    time.Duration
	progressD time.Duration
	consentD  time.Duration

	// cloud: the cloud browser hand-off's client and goroutines (cloud.go).
	cloud cloudState
	// cloudWS: the person's Mattermost WebSockets (cloud_ws.go).
	cloudWS cloudWSState
	// forward: the forward route's rate window and per-person lock (forward.go).
	forward forwardState
	// live: the Live Activity pushes' people and timers (liveactivity.go).
	live liveState
	// homePush: the Home Screen widget pushes' coalescing timers (homepush.go).
	homePush homePushState
	// muteStop: the timed-mute sweep (mute.go); muteEvery: its period (test seam; zero = muteSweepEvery).
	muteStop  chan struct{}
	muteEvery time.Duration
}

func (p *Plugin) OnActivate() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.wakers == nil {
		p.wakers = map[string]chan struct{}{}
	}
	p.startCloudSweep() // routes stuck in moving go back to the phone (cloud_routes.go)
	p.startMuteSweep()  // timed mutes end on the server too (mute.go)
	p.live.mu.Lock()
	p.live.stopped = false
	p.live.mu.Unlock()
	p.homePush.mu.Lock()
	p.homePush.stopped = false
	p.homePush.mu.Unlock()
	p.liveRearm() // Live Activity pushes a restart cut short go out (liveactivity.go; the sends are async)
	return nil
}

func (p *Plugin) OnDeactivate() error {
	p.stopCloudSweep()
	p.stopMuteSweep()
	p.liveStop()
	p.homePushStop()
	return nil
}

func (p *Plugin) clock() time.Time {
	if p.now != nil {
		return p.now()
	}
	return time.Now()
}

func (p *Plugin) ackWindow() time.Duration {
	if p.ackWait > 0 {
		return p.ackWait
	}
	return ackTimeout
}

func (p *Plugin) longestWait() time.Duration {
	if p.maxWait > 0 {
		return p.maxWait
	}
	return maxWait
}

func (p *Plugin) pollEvery() time.Duration {
	if p.poll > 0 {
		return p.poll
	}
	return pollInterval
}

// waker is closed at the next local change of id.
func (p *Plugin) waker(id string) <-chan struct{} {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.wakers == nil {
		p.wakers = map[string]chan struct{}{}
	}
	ch, ok := p.wakers[id]
	if !ok {
		if len(p.wakers) >= maxWakers {
			// Ids whose waiters timed out keep their channel until the next change; wake them all instead of
			// growing without bound (a woken waiter only reads the KV again).
			for key, old := range p.wakers {
				close(old)
				delete(p.wakers, key)
			}
		}
		ch = make(chan struct{})
		p.wakers[id] = ch
	}
	return ch
}

func (p *Plugin) wake(id string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if ch, ok := p.wakers[id]; ok {
		close(ch)
		delete(p.wakers, id)
	}
}

func (p *Plugin) config() configuration {
	var c configuration
	_ = p.API.LoadPluginConfiguration(&c)
	if c.MaxTimeoutSeconds <= 0 {
		c.MaxTimeoutSeconds = 900
	}
	// One secret everywhere (the service routes' check, the calls to the service, the tickets): trimmed here.
	c.CloudServiceSecret = strings.TrimSpace(c.CloudServiceSecret)
	return c
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func fail(w http.ResponseWriter, status int, code, detail string) {
	writeJSON(w, status, map[string]any{"ok": false, "error": code, "detail": detail})
}

func (p *Plugin) ServeHTTP(c *plugin.Context, w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if p.serveCloudService(w, r) { // the cloud service's routes: its secret instead of a session (cloud.go)
		return
	}
	if p.serveCloudDevice(w, r) { // the device's proxied service routes: its ticket instead of a session (cloud_proxy.go)
		return
	}
	actor := r.Header.Get("Mattermost-User-Id")
	if !model.IsValidId(actor) {
		fail(w, http.StatusUnauthorized, "unauthorized", "Mattermost session required")
		return
	}
	path := strings.TrimSuffix(r.URL.Path, "/")
	switch {
	case (path == "/v1/config" || path == "/v2/config") && r.Method == http.MethodGet:
		cfg := map[string]any{"contract_version": contractVersion, "min_contract_version": 1,
			"widgets_enabled": p.config().widgetsEnabled(),
			// features: what this plugin supports beyond contract v2's base (bots check widget_snapshot before
			// sending a snapshot: an older plugin forwards any action to every device, an older Relay included).
			// forward_copy: POST /v2/forward (plugin 0.16.1, forward.go).
			"features": p.withHomePushFeature(p.withForwardFeature(p.withLiveFeatures(p.cloudFeatures(pluginFeatures)))),
			"cloud":    p.cloudConfigView(actor)}
		// widget_bots: only these bots' widgets are drawn (absent: every bot's).
		if ids := p.widgetBotIDs(); ids != nil {
			cfg["widget_bots"] = ids
		}
		writeJSON(w, http.StatusOK, cfg)

	case path == "/v2/commands" && r.Method == http.MethodPost:
		p.handleCreateV2(w, r, actor)
	case strings.HasPrefix(path, "/v2/commands/"):
		id, verb, _ := strings.Cut(strings.TrimPrefix(path, "/v2/commands/"), "/")
		switch {
		case verb == "" && r.Method == http.MethodGet:
			p.handleGetV2(w, r, actor, id)
		case verb == "ack" && r.Method == http.MethodPost:
			p.handleAckV2(w, r, actor, id)
		case verb == "cloud-start" && r.Method == http.MethodPost:
			p.handleConsentStart(w, actor, id, r.URL.Query().Get("device_id"))
		case verb == "result" && r.Method == http.MethodPost:
			p.handleResult(w, r, actor, id, r.URL.Query().Get("device_id"), false)
		case verb == "cancel" && r.Method == http.MethodPost:
			p.handleCancel(w, actor, id)
		case verb == "progress" && r.Method == http.MethodPost:
			p.handleProgress(w, r, actor, id)
		default:
			fail(w, http.StatusNotFound, "not_found", "unknown route")
		}
	case strings.HasPrefix(path, "/v2/handovers/"):
		id, verb, _ := strings.Cut(strings.TrimPrefix(path, "/v2/handovers/"), "/")
		switch {
		case verb == "" && r.Method == http.MethodGet:
			p.handleGetHandOver(w, r, actor, id)
		case verb == "end" && r.Method == http.MethodPost:
			p.handleEndHandOver(w, r, actor, id)
		default:
			fail(w, http.StatusNotFound, "not_found", "unknown route")
		}

	case path == "/v1/apps" || strings.HasPrefix(path, "/v1/apps/"):
		p.serveApps(w, r, actor, path)
	case path == "/v1/layout" || path == "/v1/layout/device" || path == "/v1/layout/generate":
		p.serveLayout(w, r, actor, path)
	case path == "/v1/hub" || strings.HasPrefix(path, "/v1/hub/"):
		p.serveHub(w, r, actor, path)
	case path == "/v1/home" || strings.HasPrefix(path, "/v1/home/"):
		p.serveHome(w, r, actor, path) // Home Screen widgets (home.go)
	case path == "/v1/relevance" || strings.HasPrefix(path, "/v1/relevance/"):
		p.serveRelevance(w, r, actor, path)

	case path == "/v2/app-calls" || strings.HasPrefix(path, "/v2/app-calls/"):
		p.serveAppCalls(w, r, actor, path)
	case path == "/v2/wakes" || strings.HasPrefix(path, "/v2/wakes/") || path == "/v2/presence":
		p.serveWakes(w, r, actor, path)
	case path == "/v2/debug/bench":
		p.serveBench(w, r, actor)
	case path == "/v2/widgets" || strings.HasPrefix(path, "/v2/widgets/"):
		p.serveWidgetPosts(w, r, actor, path)
	case path == "/v2/widget-queries" || strings.HasPrefix(path, "/v2/widget-queries/"):
		p.serveWidgetQueries(w, r, actor, path)
	case path == "/v2/dialog-feedback" && r.Method == http.MethodPost:
		p.handleDialogFeedback(w, r, actor)
	case path == "/v2/topics" || strings.HasPrefix(path, "/v2/topics/"):
		p.serveTopics(w, r, actor, path)
	case path == "/v2/app-tasks" || strings.HasPrefix(path, "/v2/app-tasks/"):
		p.serveAppTasks(w, r, actor, path)
	case path == "/v2/agent-settings" || strings.HasPrefix(path, "/v2/agent-settings/"):
		p.serveAgentSettings(w, r, actor, path) // the agent's own settings: its model (agentsettings.go)
	case strings.HasPrefix(path, "/v2/cloud/"):
		p.serveCloud(w, r, actor, path)
	case path == "/v2/mute-until":
		p.serveMuteUntil(w, r, actor) // timed mutes that end (mute.go)
	case path == "/v2/forward":
		p.serveForward(w, r, actor)
	case path == "/v2/live-activities" || strings.HasPrefix(path, "/v2/live-activities/"):
		p.serveLiveActivities(c, w, r, actor, path)

	case path == "/v1/commands" && r.Method == http.MethodPost:
		p.handleCommandV1(w, r, actor)
	case strings.HasPrefix(path, "/v1/commands/") && r.Method == http.MethodPost:
		id, verb, _ := strings.Cut(strings.TrimPrefix(path, "/v1/commands/"), "/")
		switch verb {
		case "ack":
			p.handleAckV1(w, actor, id)
		case "result":
			p.handleResult(w, r, actor, id, v1Device, true)
		default:
			fail(w, http.StatusNotFound, "not_found", "unknown route")
		}
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

type commandInput struct {
	// ID (v2): minted by the bot for one call of its tool; sending it again never sends the command twice.
	ID        string          `json:"id"`
	UserID    string          `json:"user_id"`
	ChannelID string          `json:"channel_id"`
	Action    string          `json:"action"`
	Args      json.RawMessage `json:"args"`
	TimeoutMS int             `json:"timeout_ms"`
	CloudOnly bool            `json:"cloud_only,omitempty"`
	// Agent capability. Older bots cannot acknowledge a read-only return.
	ReturnReview bool `json:"supports_return_review,omitempty"`
	// Task, TaskTitle, RootID (v2, plugin 0.9.0, optional): the bot's task, its short label, and the thread the
	// conversation is in (the plugin's notes for the command go there) (docs/relay-agent-tasks.md).
	Task      string `json:"task"`
	TaskTitle string `json:"task_title"`
	RootID    string `json:"root_id"`
}

func validAction(a string) bool {
	if a == "" || len(a) > 32 {
		return false
	}
	for _, c := range a {
		if (c < 'a' || c > 'z') && c != '_' {
			return false
		}
	}
	return true
}

// validID: a command or hand-over id, as bots mint them (a UUID) or the plugin does (model.NewId).
func validID(id string) bool {
	if len(id) < 8 || len(id) > 64 {
		return false
	}
	for _, c := range id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return true
}

// newCommand is a checked command, ready to be stored and published.
type newCommand struct {
	in        commandInput
	caller    *model.User
	evalSites []string
	evalLines int
	timeout   time.Duration
	// needs: a device feature this command's args need beyond its action's (widget_snapshot with face).
	needs string
	// origin: agent control's origin device (agentcontrol.go).
	origin string
}

// apiError is a refusal of a command: HTTP status, error code, detail.
type apiError struct {
	status int
	code   string
	detail string
}

func (e *apiError) write(w http.ResponseWriter) {
	fail(w, e.status, e.code, e.detail)
}

// checkCommand decodes and checks a command (both versions): the caller is a bot, the target an active person who
// is not offline, both are members of the channel, eval is allowed and well formed, and the chat's browser session
// is not bound to another person.
func (p *Plugin) checkCommand(w http.ResponseWriter, r *http.Request, actor string) (*newCommand, *apiError) {
	var in commandInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxArgsBytes)).Decode(&in); err != nil {
		return nil, &apiError{http.StatusBadRequest, "bad_request", "invalid JSON body"}
	}
	if !model.IsValidId(in.UserID) || !model.IsValidId(in.ChannelID) || !validAction(in.Action) {
		return nil, &apiError{http.StatusBadRequest, "bad_request", "user_id, channel_id and action are required"}
	}
	if !validTaskID(in.Task) {
		return nil, &apiError{http.StatusBadRequest, "bad_request", "task is 1 to 64 letters, digits, '.', '_', ':' or '-'"}
	}
	if in.RootID != "" && !model.IsValidId(in.RootID) {
		return nil, &apiError{http.StatusBadRequest, "bad_request", "root_id must be a post id"}
	}
	in.TaskTitle = cleanTaskTitle(in.TaskTitle)
	if len(in.Args) == 0 || string(in.Args) == "null" {
		in.Args = json.RawMessage("{}")
	}
	var probe map[string]any
	if json.Unmarshal(in.Args, &probe) != nil {
		return nil, &apiError{http.StatusBadRequest, "bad_request", "args must be a JSON object"}
	}
	if isAgentControl(in.Action) {
		// Agent control (agentcontrol.go): no page, so no task; the args' shape is checked here.
		if apiErr := checkAgentControl(in.Action, probe); apiErr != nil {
			return nil, apiErr
		}
		agentControlArgs(&in)
	}
	cfg := p.config()
	cmd := &newCommand{in: in}
	if isAgentControl(in.Action) {
		cmd.origin = originDevice(probe)
	}
	if in.Action == "eval" {
		// An eval on one of the bot's own apps for this person (args.app) runs whatever EvalAllowedSites says: the
		// device runs it only while that app is the page shown.
		if cmd.evalSites = parseSites(cfg.EvalAllowedSites); len(cmd.evalSites) == 0 && p.appForEval(actor, in.UserID, probe) == nil {
			return nil, &apiError{http.StatusForbidden, "eval_disabled", "running JavaScript is turned off on this server (EvalAllowedSites is empty)"}
		}
		code, _ := probe["code"].(string)
		purpose, _ := probe["purpose"].(string)
		if strings.TrimSpace(code) == "" || strings.TrimSpace(purpose) == "" {
			return nil, &apiError{http.StatusBadRequest, "bad_args", "eval needs code and a one-line purpose"}
		}
		if len(code) > maxEvalCode {
			return nil, &apiError{http.StatusRequestEntityTooLarge, "code_too_large", fmt.Sprintf("code is %d bytes; at most %d", len(code), maxEvalCode)}
		}
		cmd.evalLines = strings.Count(strings.TrimRight(code, "\n"), "\n") + 1
	}

	caller, err := p.API.GetUser(actor)
	if err != nil || caller == nil || caller.DeleteAt != 0 {
		return nil, &apiError{http.StatusForbidden, "forbidden", "caller unavailable"}
	}
	if !caller.IsBot && !cfg.AllowHumanCallers {
		return nil, &apiError{http.StatusForbidden, "forbidden", "only bot accounts can drive a client browser"}
	}
	cmd.caller = caller
	target, err := p.API.GetUser(in.UserID)
	if err != nil || target == nil || target.DeleteAt != 0 || target.IsBot || target.Id == actor {
		return nil, &apiError{http.StatusForbidden, "forbidden", "target must be an active person"}
	}
	// Both must be in the conversation the request comes from.
	channel, err := p.API.GetChannel(in.ChannelID)
	if err != nil || channel == nil || channel.DeleteAt != 0 {
		return nil, &apiError{http.StatusNotFound, "not_found", "channel unavailable"}
	}
	for _, uid := range []string{actor, in.UserID} {
		if m, err := p.API.GetChannelMember(in.ChannelID, uid); err != nil || m == nil {
			return nil, &apiError{http.StatusForbidden, "forbidden", "caller and target must both be members of channel_id"}
		}
	}
	if isAgentControl(in.Action) && !caller.IsBot {
		// Agent control is a bot's (the person's agent), even where human callers may drive the browser.
		return nil, &apiError{http.StatusForbidden, "forbidden", "agent control is for bots"}
	}
	if isAgentControl(in.Action) && channel.Type != model.ChannelTypeDirect {
		// Agent control (agentcontrol.go): the person's own agent, in their 1:1 DM with it.
		return nil, &apiError{http.StatusForbidden, "forbidden", "agent control works only in your direct message with the person"}
	}
	if in.Action == "hub_snapshot" {
		// The bot's own Hub widgets only (hub.go); the device renders them.
		if apiErr := p.checkHubSnapshot(actor, in.UserID, probe); apiErr != nil {
			return nil, apiErr
		}
	}
	if in.Action == "relevance_explain" || in.Action == "relevance_snapshot" {
		// The bot's own targets only (relevance.go); the args the device gets name the person-side target and the bot.
		args, apiErr := p.checkRelevanceCommand(actor, in.UserID, in.Action, probe)
		if apiErr != nil {
			return nil, apiErr
		}
		cmd.in.Args = args
	}
	if face, _ := probe["face"].(string); in.Action == "widget_snapshot" && face != "" {
		cmd.needs = "widget_snapshot_face"
	}
	if st, err := p.API.GetUserStatus(in.UserID); err == nil && st != nil && st.Status == model.StatusOffline && !p.cloudSkipsOfflineCheck(in, actor) {
		// A hand-over still reaches the person's Live Activity (liveactivity.go): their suspended Relay brings them
		// back. Not when the chat's browser session is another person's (the binding check below refuses that).
		if bound := p.boundPerson(actor, in.ChannelID); bound == "" || bound == in.UserID {
			p.liveRefusedHandOver(cmd)
		}
		return nil, &apiError{http.StatusConflict, "client_unavailable", "the person has no Relay client online"}
	}
	if bound := p.boundPerson(actor, in.ChannelID); bound != "" && bound != in.UserID {
		return nil, &apiError{http.StatusConflict, "session_bound_to_other_person", fmt.Sprintf(
			"this chat's browser session is with %s (user %s); a command for another person is refused until that session is closed (close) or %d minutes pass without commands",
			p.personName(bound), bound, int(bindingTTL/time.Minute))}
	}

	timeout := defaultTimeout
	if in.TimeoutMS > 0 {
		timeout = time.Duration(in.TimeoutMS) * time.Millisecond
	}
	if timeout < minTimeout {
		timeout = minTimeout
	}
	if max := time.Duration(cfg.MaxTimeoutSeconds) * time.Second; timeout > max {
		timeout = max
	}
	cmd.timeout = timeout
	return cmd, nil
}

func displayName(u *model.User) string {
	if n := strings.TrimSpace(u.GetDisplayName(model.ShowNicknameFullName)); n != "" {
		return n
	}
	return u.Username
}

// personName: "Carol Doe" for a user id, "someone" when the user cannot be read.
func (p *Plugin) personName(id string) string {
	if u, err := p.API.GetUser(id); err == nil && u != nil {
		return displayName(u)
	}
	return "someone"
}

// handleCommandV1 is contract v1: the bot's request is held until the result, the deadline, or no ack within the
// ack window. It runs on the same records as v2.
func (p *Plugin) handleCommandV1(w http.ResponseWriter, r *http.Request, actor string) {
	cmd, apiErr := p.checkCommand(w, r, actor)
	if apiErr != nil {
		apiErr.write(w)
		return
	}
	cmd.in.ID = model.NewId()
	rec, err := p.createCommand(cmd, actor)
	if err != nil || rec == nil {
		fail(w, http.StatusInternalServerError, "store_failed", "the command could not be stored")
		return
	}
	for {
		rec, result := p.await(r.Context(), rec.ID, time.Until(time.UnixMilli(rec.Deadline))+time.Second)
		if r.Context().Err() != nil {
			// The bot went away: as in v1, the command ends with it.
			p.cancelCommand(rec.ID, actor)
			return
		}
		if rec == nil {
			fail(w, http.StatusGatewayTimeout, "timeout", "the command expired")
			return
		}
		switch rec.State {
		case stateDone:
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(result)
			return
		case stateExpired:
			if rec.Reason == reasonNoAck {
				fail(w, http.StatusGatewayTimeout, "client_unavailable", "no Relay client of this person answered; ask them to open Relay")
			} else {
				fail(w, http.StatusGatewayTimeout, "timeout", "the Relay client did not finish in time (the person may not have answered the permission prompt)")
			}
			return
		case stateCancelled:
			fail(w, http.StatusConflict, "cancelled", "the command was cancelled")
			return
		}
	}
}

func main() { plugin.ClientMain(&Plugin{}) }
