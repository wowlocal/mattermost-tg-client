package main

// App tasks (docs/relay-widget-tasks.md, server plugin 0.14.0): a bot app's widget starts a job for its bot ("buy
// coffee beans"): a start page, instructions, success criteria, parameters and a confirm policy. The plugin keeps the
// task's record, opens a topic for it in the app's chat (a root post by the bot, the task card; the person's start
// post as its first reply, so Hermes runs the task as that thread's own session), takes the bot's state updates,
// writes the result into the app's data and answers the app's long polls.
//
//	device POST /v2/app-tasks {id, app_id, title, url, instructions, success, data?, confirm?, into?, status_key?, name?, once?}
//	device GET  /v2/app-tasks/{id}?since=<version>&wait=20     the view, at once when its version is past since
//	device GET  /v2/app-tasks?app_id=                          this app's tasks, newest first
//	device POST /v2/app-tasks/{id}/cancel                      cancelled; the bot's worker gets a task_cancel call
//	device GET  /v2/app-tasks/policy?app_id=  /  PUT {app_id, auto_confirm}      the person's purchase choice per app
//	bot    GET  /v2/app-tasks?root_id=<post>                   the task whose topic this is
//	bot    GET  /v2/app-tasks/{id}                             the view and the brief
//	bot    POST /v2/app-tasks/{id}/update {state?, progress?, result?, error?, handover_id?}

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mattermost/mattermost/server/public/model"
)

const (
	taskQueued    = "queued"
	taskRunning   = "running"
	taskNeedsYou  = "needs_you"
	taskDone      = "done"
	taskFailed    = "failed"
	taskCancelled = "cancelled"
	// taskStarting: the record is claimed, its posts are being made (a duplicate start waits for it).
	taskStarting = "starting"

	confirmBeforePayment = "before_payment"
	confirmNone          = "none"

	// kindTaskCancel: an app call that tells the bot's worker the person cancelled a task (kept like a tell).
	kindTaskCancel = "task_cancel"

	appTaskEvent = "app_task"

	maxAppTaskBody         = 64 << 10
	maxAppTaskTitle        = 60
	maxAppTaskName         = 40
	maxAppTaskInstructions = 4000
	maxAppTaskSuccess      = 1000
	maxAppTaskData         = 4 << 10
	maxAppTaskResult       = 16 << 10
	maxAppTaskProgress     = 200
	maxAppTaskError        = 500
	maxAppTaskSteps        = 20
	maxAppTasksListed      = 20
	taskStartsPerMinute    = 10
	taskKeep               = 7 * 24 * time.Hour
	// taskCardEvery: progress-only updates edit the topic's card at most this often.
	taskCardEvery = 2 * time.Second
	// The liveness rule (settleAppTask): a task the bot never began, one it stopped driving, a hand-over never ended.
	taskStartGrace    = 2 * time.Minute
	taskStallAfter    = 15 * time.Minute
	taskNeedsYouKeep  = 24 * time.Hour
	maxTaskResultKeys = 12
)

type appTaskStep struct {
	At   int64  `json:"at"`
	Text string `json:"text"`
}

type appTaskRecord struct {
	ID      string `json:"id"`
	App     string `json:"app"`
	Bot     string `json:"bot"`
	User    string `json:"user"`
	Channel string `json:"channel"`
	// Root: the topic's root post (the bot's task card); Start: the person's start post in that thread.
	Root  string `json:"root,omitempty"`
	Start string `json:"start,omitempty"`

	Name         string          `json:"name,omitempty"`
	Title        string          `json:"title"`
	URL          string          `json:"url"`
	Instructions string          `json:"instructions"`
	Success      string          `json:"success"`
	Data         json.RawMessage `json:"data,omitempty"`
	// Confirm: the effective policy; ConfirmRequested: what the app asked for.
	Confirm          string `json:"confirm"`
	ConfirmRequested string `json:"confirm_requested"`
	Into             string `json:"into,omitempty"`
	StatusKey        string `json:"status_key,omitempty"`

	State    string          `json:"state"`
	Progress string          `json:"progress,omitempty"`
	Steps    []appTaskStep   `json:"steps,omitempty"`
	Result   json.RawMessage `json:"result,omitempty"`
	Error    string          `json:"error,omitempty"`
	Handover string          `json:"handover,omitempty"`
	// IntoWritten / IntoError: whether the result reached the app's data.
	IntoWritten bool   `json:"into_written,omitempty"`
	IntoError   string `json:"into_error,omitempty"`
	CancelledBy string `json:"cancelled_by,omitempty"`
	// ResultKeys: what done's result must hold. Page: the bot's browser task (its page on the phone), from the first
	// command sent in the topic. Asked: the last hand_over's message (the request the person sees). NeededYou: the
	// task waited for the person at least once (a before_payment task that never did finished without a pay stop).
	ResultKeys []string `json:"result_keys,omitempty"`
	Page       string   `json:"page,omitempty"`
	Asked      string   `json:"asked,omitempty"`
	NeededYou  bool     `json:"needed_you,omitempty"`
	// Activity: the bot's last command or update in the topic (the liveness rule's clock).
	Activity int64 `json:"activity,omitempty"`
	// LastEvent: the lifecycle event last appended to the app's event log for this task (no repeats).
	LastEvent string `json:"last_event,omitempty"`
	// EventAt: when the last event of this task (lifecycle or progress) went into the app's event log.
	EventAt int64 `json:"event_at,omitempty"`

	Created int64 `json:"created_at"`
	Updated int64 `json:"updated_at"`
	Ended   int64 `json:"ended_at,omitempty"`
	// CardAt: when the topic's card was last edited.
	CardAt  int64 `json:"card_at,omitempty"`
	Version int   `json:"version"`
}

func (t *appTaskRecord) terminal() bool {
	return t.State == taskDone || t.State == taskFailed || t.State == taskCancelled
}

type taskPolicy struct {
	AutoConfirm bool  `json:"auto_confirm"`
	At          int64 `json:"at"`
}

func appTaskKey(id string) string        { return "atask:" + id }
func appTaskIndexKey(app string) string  { return "ataskidx:" + app }
func appTaskRootKey(root string) string  { return "ataskroot:" + root }
func appTaskPolicyKey(app string) string { return "taskpolicy:" + app }
func validTaskState(s string) bool {
	return s == taskRunning || s == taskNeedsYou || s == taskDone || s == taskFailed
}
func taskWakeKey(id string) string        { return appTaskKey(id) }
func (p *Plugin) taskTTL() time.Duration  { return taskKeep + 24*time.Hour }
func trimTaskText(s string, n int) string { return trimRunes(strings.TrimSpace(s), n) }
func oneLine(s string) string             { return strings.Join(strings.Fields(s), " ") }

func (p *Plugin) readAppTask(id string) (*appTaskRecord, []byte, error) {
	raw, err := p.kvGet(appTaskKey(id))
	if err != nil || raw == nil {
		return nil, nil, err
	}
	var t appTaskRecord
	if err := json.Unmarshal(raw, &t); err != nil {
		return nil, nil, err
	}
	return &t, raw, nil
}

// updateAppTask changes the record by compare-and-set (again on a race); change returns false to leave it. Every
// change moves the version and wakes the task's long polls.
func (p *Plugin) updateAppTask(id string, change func(t *appTaskRecord) bool) (*appTaskRecord, bool, error) {
	for range 20 {
		t, raw, err := p.readAppTask(id)
		if err != nil || t == nil {
			return nil, false, err
		}
		next := *t
		next.Steps = append([]appTaskStep(nil), t.Steps...)
		if !change(&next) {
			return t, false, nil
		}
		next.Version = t.Version + 1
		next.Updated = max(p.clock().UnixMilli(), t.Updated+1)
		value, err := json.Marshal(next)
		if err != nil {
			return nil, false, err
		}
		ok, err := p.kvSet(appTaskKey(id), raw, value, p.taskTTL())
		if err != nil {
			return nil, false, err
		}
		if ok {
			p.wake(taskWakeKey(id))
			return &next, true, nil
		}
	}
	return nil, false, errContention
}

// taskView: what the app and the bot see. withBrief adds what the task asks (the bot's view).
func (t *appTaskRecord) view(withBrief bool) map[string]any {
	v := map[string]any{
		"id": t.ID, "app_id": t.App, "title": t.Title, "state": t.State, "confirm": t.Confirm,
		"confirm_requested": t.ConfirmRequested, "url": t.URL, "root_id": t.Root, "channel_id": t.Channel,
		"created_at": t.Created, "updated_at": t.Updated, "version": t.Version, "steps": t.Steps,
	}
	if t.State == taskStarting {
		v["state"] = taskQueued
	}
	if t.Steps == nil {
		v["steps"] = []appTaskStep{}
	}
	for k, s := range map[string]string{"name": t.Name, "progress": t.Progress, "error": t.Error, "handover": t.Handover,
		"into": t.Into, "status_key": t.StatusKey, "into_error": t.IntoError} {
		if s != "" {
			v[k] = s
		}
	}
	if len(t.Result) > 0 {
		v["result"] = t.Result
	}
	if t.IntoWritten {
		v["into_written"] = true
	}
	if t.Ended > 0 {
		v["ended_at"] = t.Ended
	}
	v["bot_user_id"] = t.Bot
	if t.Page != "" {
		v["page_task"] = t.Page
	}
	if t.Asked != "" && t.State == taskNeedsYou && t.Handover != "" {
		v["asked"] = t.Asked
	}
	if withBrief {
		if len(t.ResultKeys) > 0 {
			v["result_keys"] = t.ResultKeys
		}
		v["instructions"] = t.Instructions
		v["success"] = t.Success
		if len(t.Data) > 0 {
			v["data"] = t.Data
		}
		v["start_post_id"] = t.Start
		v["user_id"] = t.User
	}
	return v
}

// MARK: routes

func (p *Plugin) serveAppTasks(w http.ResponseWriter, r *http.Request, actor, path string) {
	switch {
	case path == "/v2/app-tasks" && r.Method == http.MethodPost:
		p.handleStartAppTask(w, r, actor)
	case path == "/v2/app-tasks" && r.Method == http.MethodGet:
		p.handleListAppTasks(w, r, actor)
	case path == "/v2/app-tasks/policy" && r.Method == http.MethodGet:
		p.handleGetTaskPolicy(w, r, actor)
	case path == "/v2/app-tasks/policy" && r.Method == http.MethodPut:
		p.handlePutTaskPolicy(w, r, actor)
	case path == "/v2/app-tasks/events" && r.Method == http.MethodGet:
		// The app's one event log (relevance.go); this route is GET /v1/apps/{id}/events?after= by app_id.
		app, _, err := p.readApp(strings.ToLower(r.URL.Query().Get("app_id")))
		if err != nil {
			writeAppError(w, err)
			return
		}
		if app == nil || app.Deleted || !app.canRead(actor) {
			writeAppError(w, errAppNotFound)
			return
		}
		p.handleGetAppEvents(w, r, app)
	case strings.HasPrefix(path, "/v2/app-tasks/"):
		id, verb, _ := strings.Cut(strings.TrimPrefix(path, "/v2/app-tasks/"), "/")
		switch {
		case verb == "" && r.Method == http.MethodGet:
			p.handleGetAppTask(w, r, actor, id)
		case verb == "cancel" && r.Method == http.MethodPost:
			p.handleCancelAppTask(w, actor, id)
		case verb == "update" && r.Method == http.MethodPost:
			p.handleUpdateAppTask(w, r, actor, id)
		default:
			fail(w, http.StatusNotFound, "not_found", "unknown route")
		}
	default:
		fail(w, http.StatusNotFound, "not_found", "unknown route")
	}
}

type appTaskInput struct {
	ID           string          `json:"id"`
	AppID        string          `json:"app_id"`
	Name         string          `json:"name"`
	Title        string          `json:"title"`
	URL          string          `json:"url"`
	Instructions string          `json:"instructions"`
	Success      string          `json:"success"`
	Data         json.RawMessage `json:"data"`
	Confirm      string          `json:"confirm"`
	Into         string          `json:"into"`
	StatusKey    string          `json:"status_key"`
	Once         *bool           `json:"once"`
	ResultKeys   []string        `json:"result_keys"`
}

func (p *Plugin) readTaskPolicy(app string) *taskPolicy {
	raw, err := p.kvGet(appTaskPolicyKey(app))
	if err != nil || raw == nil {
		return nil
	}
	var pol taskPolicy
	if json.Unmarshal(raw, &pol) != nil {
		return nil
	}
	return &pol
}

// POST /v2/app-tasks (the app's person): starts a task. The same id again answers that task ("duplicate").
func (p *Plugin) handleStartAppTask(w http.ResponseWriter, r *http.Request, actor string) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxAppTaskBody))
	if err != nil {
		fail(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("a task is at most %d KB", maxAppTaskBody>>10))
		return
	}
	var in appTaskInput
	if json.Unmarshal(body, &in) != nil || !validID(in.ID) {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON body with id (a UUID minted for this task) is required")
		return
	}
	if existing, _, err := p.readAppTask(in.ID); err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the task store could not be read")
		return
	} else if existing != nil {
		if existing.User != actor {
			fail(w, http.StatusConflict, "id_in_use", "another caller started a task with this id")
			return
		}
		view := existing.view(false)
		view["duplicate"] = true
		writeJSON(w, http.StatusOK, view)
		return
	}
	app, _, err := p.readApp(strings.ToLower(in.AppID))
	if err != nil {
		writeAppError(w, err)
		return
	}
	if app == nil || app.Deleted || app.User != actor {
		writeAppError(w, errAppNotFound)
		return
	}
	title := oneLine(trimTaskText(in.Title, maxAppTaskTitle))
	instructions := trimTaskText(in.Instructions, maxAppTaskInstructions+1)
	success := trimTaskText(in.Success, maxAppTaskSuccess+1)
	name := strings.ToLower(oneLine(trimTaskText(in.Name, maxAppTaskName)))
	if name == "" {
		// The job's name defaults to its title, so two taps on one button never start two jobs.
		name = taskSlug(title)
	}
	switch {
	case title == "":
		fail(w, http.StatusBadRequest, "bad_args", "title is required (at most 60 characters), e.g. \"🛒 Buying coffee beans\"")
		return
	case !validTaskURL(in.URL):
		fail(w, http.StatusBadRequest, "bad_args", "url is the http(s) page the task starts at")
		return
	case instructions == "" || utf8.RuneCountInString(instructions) > maxAppTaskInstructions:
		fail(w, http.StatusBadRequest, "bad_args", fmt.Sprintf("instructions are required (at most %d characters)", maxAppTaskInstructions))
		return
	case success == "" || utf8.RuneCountInString(success) > maxAppTaskSuccess:
		fail(w, http.StatusBadRequest, "bad_args", fmt.Sprintf("success is required (at most %d characters): how to tell the task is done and what to report", maxAppTaskSuccess))
		return
	case in.Into != "" && !validDataKey(in.Into), in.StatusKey != "" && !validDataKey(in.StatusKey):
		fail(w, http.StatusBadRequest, "bad_key", "into and status_key are data keys: 1 to 64 letters, digits, - _ or .")
		return
	}
	resultKeys := []string{}
	for _, k := range in.ResultKeys {
		if !validDataKey(k) || len(resultKeys) >= maxTaskResultKeys {
			fail(w, http.StatusBadRequest, "bad_args", fmt.Sprintf("result_keys are at most %d keys of 1 to 64 letters, digits, - _ or .", maxTaskResultKeys))
			return
		}
		resultKeys = append(resultKeys, k)
	}
	data := in.Data
	if string(data) == "null" {
		data = nil
	}
	if len(data) > 0 {
		var probe any
		if len(data) > maxAppTaskData || json.Unmarshal(data, &probe) != nil {
			fail(w, http.StatusBadRequest, "bad_args", fmt.Sprintf("data is JSON (at most %d KB)", maxAppTaskData>>10))
			return
		}
	}
	requested := in.Confirm
	if requested == "" {
		requested = confirmBeforePayment
	}
	if requested != confirmBeforePayment && requested != confirmNone {
		fail(w, http.StatusBadRequest, "bad_args", "confirm is before_payment (the default) or none")
		return
	}
	confirm := confirmBeforePayment
	if requested == confirmNone {
		pol := p.readTaskPolicy(app.ID)
		if pol == nil {
			writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "confirm_needed",
				"detail": "the app asks to buy without stopping at the payment step; the person has not decided for this app yet",
				"app_id": app.ID, "app_name": app.Name})
			return
		}
		if pol.AutoConfirm {
			confirm = confirmNone
		}
	}
	once := in.Once == nil || *in.Once
	// once (the default): a running task of the same name is answered instead of starting another.
	if once {
		if running := p.runningTaskNamed(app.ID, name); running != nil {
			view := running.view(false)
			view["existing"] = true
			writeJSON(w, http.StatusOK, view)
			return
		}
	}
	if online, ago := p.agentLastSeen(app.Bot); !online {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"ok": false, "error": "agent_unavailable",
			"detail": "the bot's Hermes is not reachable (its Mac may be off or asleep, or its worker is off)", "last_poll_ms_ago": ago})
		return
	}
	if limited, retry := p.taskStartLimited(app.ID); limited {
		writeJSON(w, http.StatusTooManyRequests, map[string]any{"ok": false, "error": "rate_limited",
			"detail": "this app started too many tasks this minute", "retry_after_ms": retry})
		return
	}
	now := p.clock().UnixMilli()
	t := &appTaskRecord{
		ID: in.ID, App: app.ID, Bot: app.Bot, User: actor, Channel: app.Channel, Name: name, Title: title,
		URL: strings.TrimSpace(in.URL), Instructions: instructions, Success: success, Data: data, Confirm: confirm,
		ConfirmRequested: requested, Into: in.Into, StatusKey: in.StatusKey, State: taskStarting, Created: now, Updated: now,
		ResultKeys: resultKeys, Activity: now,
	}
	value, _ := json.Marshal(t)
	stored, err := p.kvSet(appTaskKey(t.ID), nil, value, p.taskTTL())
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the task could not be stored")
		return
	}
	if !stored {
		// Another request with this id got there first.
		if existing, _, _ := p.readAppTask(in.ID); existing != nil && existing.User == actor {
			view := existing.view(false)
			view["duplicate"] = true
			writeJSON(w, http.StatusOK, view)
			return
		}
		fail(w, http.StatusConflict, "id_in_use", "another caller started a task with this id")
		return
	}
	if once {
		// The name's lock: a start that raced this one (between the check above and here) finds this task.
		if other := p.lockTaskName(app.ID, name, t.ID); other != nil {
			_ = p.API.KVDelete(appTaskKey(t.ID))
			view := other.view(false)
			view["existing"] = true
			writeJSON(w, http.StatusOK, view)
			return
		}
	}
	if err := p.updateIDList(appTaskIndexKey(app.ID), p.taskTTL(), func(ids []string) []string {
		ids = append([]string{t.ID}, ids...)
		if len(ids) > maxAppTasksListed {
			ids = ids[:maxAppTasksListed]
		}
		return ids
	}); err != nil {
		p.API.LogWarn("relay browser: app task not indexed", "error", err.Error())
	}
	root, start, problem := p.openTaskTopic(t, app)
	got, _, _ := p.updateAppTask(t.ID, func(r *appTaskRecord) bool {
		r.Root, r.Start = root, start
		if problem != "" {
			r.State, r.Error, r.Ended = taskFailed, problem, p.clock().UnixMilli()
		} else {
			r.State = taskQueued
			r.Steps = append(r.Steps, appTaskStep{At: p.clock().UnixMilli(), Text: "Started from " + app.Name})
		}
		return true
	})
	if got == nil {
		got = t
	}
	p.taskChanged(got, true)
	if problem != "" {
		writeJSON(w, http.StatusBadGateway, map[string]any{"ok": false, "error": "start_failed", "detail": problem, "id": t.ID})
		return
	}
	writeJSON(w, http.StatusOK, got.view(false))
}

func taskSlug(title string) string {
	var b strings.Builder
	dash := false
	for _, r := range strings.ToLower(title) {
		if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' {
			b.WriteRune(r)
			dash = false
		} else if b.Len() > 0 && !dash {
			b.WriteByte('-')
			dash = true
		}
	}
	return trimRunes(strings.Trim(b.String(), "-"), maxAppTaskName)
}

func appTaskNameKey(app, name string) string { return "ataskname:" + app + ":" + name }

// runningTaskNamed: the app's task of this name that has not ended (settled first), or nil.
func (p *Plugin) runningTaskNamed(app, name string) *appTaskRecord {
	raw, _ := p.kvGet(appTaskNameKey(app, name))
	if raw == nil {
		return nil
	}
	t, _, _ := p.readAppTask(string(raw))
	if t == nil {
		return nil
	}
	t = p.settleAppTask(t)
	if t.terminal() {
		return nil
	}
	return t
}

// lockTaskName points the name at task id by compare-and-set; another task that holds it and has not ended wins
// (returned).
func (p *Plugin) lockTaskName(app, name, id string) *appTaskRecord {
	key := appTaskNameKey(app, name)
	for range 20 {
		raw, err := p.kvGet(key)
		if err != nil {
			return nil
		}
		if raw != nil && string(raw) != id {
			if t, _, _ := p.readAppTask(string(raw)); t != nil {
				if t = p.settleAppTask(t); !t.terminal() {
					return t
				}
			}
		}
		if ok, err := p.kvSet(key, raw, []byte(id), p.taskTTL()); err != nil || ok {
			return nil
		}
	}
	return nil
}

func validTaskURL(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	return err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Host != ""
}

func (p *Plugin) taskStartLimited(app string) (bool, int64) {
	now := p.clock()
	minute := now.Unix() / 60
	key := fmt.Sprintf("acrate:%s:task:%d", app, minute)
	retry := (minute+1)*60000 - now.UnixMilli()
	for range 20 {
		raw, err := p.kvGet(key)
		if err != nil {
			return false, 0
		}
		n := 0
		if raw != nil {
			n, _ = strconv.Atoi(string(raw))
		}
		if n >= taskStartsPerMinute {
			return true, retry
		}
		if ok, err := p.kvSet(key, raw, []byte(strconv.Itoa(n+1)), 2*time.Minute); err != nil || ok {
			return false, 0
		}
	}
	return false, 0
}

// openTaskTopic makes the task's topic: the card (as the bot), its title in the topics store, then the person's
// start post as a reply. Returns the two post ids, or why it failed.
func (p *Plugin) openTaskTopic(t *appTaskRecord, app *appRecord) (root, start, problem string) {
	card, appErr := p.API.CreatePost(&model.Post{UserId: t.Bot, ChannelId: t.Channel, Message: p.taskCard(t, app),
		Props: model.StringInterface{"relay_task": map[string]any{"id": t.ID, "app_id": t.App}}})
	if appErr != nil || card == nil {
		detail := "the topic could not be posted"
		if appErr != nil {
			detail += ": " + appErr.Error()
		}
		return "", "", detail
	}
	root = card.Id
	// The root's map first: the bot's Hermes looks the task up by its thread as soon as the start post arrives.
	_, _ = p.kvSet(appTaskRootKey(root), nil, []byte(t.ID), p.taskTTL())
	if err := p.storeTopicTitle(t.Channel, root, t.Title, t.Bot); err != nil {
		p.API.LogWarn("relay browser: the task's topic title was not stored", "error", err.Error())
	}
	post, appErr := p.API.CreatePost(&model.Post{UserId: t.User, ChannelId: t.Channel, RootId: root, Message: p.taskStartMessage(t, app),
		Props: model.StringInterface{"relay_task_start": map[string]any{"id": t.ID, "app_id": t.App}}})
	if appErr != nil || post == nil {
		detail := "the start message could not be posted"
		if appErr != nil {
			detail += ": " + appErr.Error()
		}
		return root, "", detail
	}
	return root, post.Id, ""
}

// storeTopicTitle: the topics store's write (topics.go), for a topic the plugin opens itself.
func (p *Plugin) storeTopicTitle(channel, root, title, by string) error {
	title, problem := cleanTopicTitle(title)
	if problem != "" {
		return fmt.Errorf("%s", problem)
	}
	for attempt := 0; attempt < 6; attempt++ {
		stored, old := p.loadTopics(channel)
		stored[root] = topicTitle{Title: title, By: by, At: time.Now().UnixMilli()}
		trimTopics(stored)
		value, _ := json.Marshal(stored)
		opts := model.PluginKVSetOptions{Atomic: true, OldValue: old}
		if len(old) == 0 {
			opts.OldValue = nil
		}
		ok, appErr := p.API.KVSetWithOptions(topicsKey(channel), value, opts)
		if appErr != nil {
			return appErr
		}
		if ok {
			p.API.PublishWebSocketEvent(topicEvent, map[string]any{"channel_id": channel, "root_id": root, "title": title},
				&model.WebsocketBroadcast{ChannelId: channel})
			return nil
		}
	}
	return errContention
}

func appLabel(app *appRecord) string {
	if app.Icon != "" {
		return app.Name + " " + app.Icon
	}
	return app.Name
}

// taskLang: the task's language, from its own words (the app writes its title and steps in the person's language):
// "ru" with Cyrillic letters, else "en" (vitalik review 2026-12-21: "Task from …, started by …, Status: ⚠️ Failed" on a
// Russian task).
func taskLang(t *appTaskRecord) string {
	if hasCyrillic(t.Title + " " + t.Instructions) {
		return "ru"
	}
	return "en"
}

func paymentLine(t *appTaskRecord, app *appRecord) string {
	if taskLang(t) == "ru" {
		switch {
		case t.Confirm == confirmNone:
			return "автоматически: без остановки перед оплатой (вы разрешили это для " + appLabel(app) + ")"
		case t.ConfirmRequested == confirmNone:
			return "остановлюсь перед оплатой и передам вам страницу (автопокупки для " + appLabel(app) + " выключены)"
		}
		return "остановлюсь перед оплатой и передам вам страницу"
	}
	if t.Confirm == confirmNone {
		return "automatic: no stop before paying (you allowed it for " + appLabel(app) + ")"
	}
	if t.ConfirmRequested == confirmNone {
		return "I stop before paying and hand you the page (automatic purchases are off for " + appLabel(app) + ")"
	}
	return "I stop before paying and hand you the page"
}

var taskStateLine = map[string]string{
	taskStarting: "⏳ Starting", taskQueued: "⏳ Starting", taskRunning: "🔄 Running", taskNeedsYou: "🙋 Needs you",
	taskDone: "✅ Done", taskFailed: "⚠️ Failed", taskCancelled: "⛔ Cancelled",
}

var taskStateLineRu = map[string]string{
	taskStarting: "⏳ Запускаю", taskQueued: "⏳ Запускаю", taskRunning: "🔄 В работе", taskNeedsYou: "🙋 Нужны вы",
	taskDone: "✅ Готово", taskFailed: "⚠️ Не получилось", taskCancelled: "⛔ Отменено",
}

// taskErrorRu: the plugin's own error texts in Russian (a bot's error, in its own words, stays as written).
var taskErrorRu = map[string]string{
	"You stopped the agent": "вы остановили агента",
	"The agent did not start (its Hermes may be offline or busy)": "агент не начал (его Hermes, видимо, офлайн или занят)",
	"The agent stopped reporting":                                 "агент перестал отвечать",
	"Nobody took the page back within a day":                      "за сутки никто не вернул страницу",
}

// taskProgressRu: the plugin's own progress lines in Russian («On <host>» is «На <host>»); the bot's own words and
// the hand-over's request stay as written.
var taskProgressRu = map[string]string{
	"Waiting for you on the page":         "ждёт вас на странице",
	"You have the page":                   "страница у вас",
	"You gave the page back":              "вы вернули страницу",
	"You couldn't do it on the page":      "на странице не получилось",
	"You closed the page":                 "вы закрыли страницу",
	"Relay closed while you had the page": "Relay закрылся, пока страница была у вас",
	"Running":                             "в работе",
}

func taskProgressText(t *appTaskRecord) string {
	if taskLang(t) != "ru" {
		return t.Progress
	}
	if text, ok := taskProgressRu[t.Progress]; ok {
		return text
	}
	if host, ok := strings.CutPrefix(t.Progress, "On "); ok && !strings.Contains(host, " ") {
		return "На " + host
	}
	return t.Progress
}

// taskStopped: the error of a task the person stopped while the agent was working.
const taskStopped = "You stopped the agent"

// taskCard: the topic's root post (the bot's), edited as the task moves.
func (p *Plugin) taskCard(t *appTaskRecord, app *appRecord) string {
	ru := taskLang(t) == "ru"
	var b strings.Builder
	fmt.Fprintf(&b, "**%s**\n", t.Title)
	if ru {
		fmt.Fprintf(&b, "Задача из %s, запустил(а) %s\n", appLabel(app), p.personName(t.User))
		fmt.Fprintf(&b, "Начало: %s\n", t.URL)
		fmt.Fprintf(&b, "Оплата: %s\n", paymentLine(t, app))
	} else {
		fmt.Fprintf(&b, "Task from %s, started by %s\n", appLabel(app), p.personName(t.User))
		fmt.Fprintf(&b, "Start: %s\n", t.URL)
		fmt.Fprintf(&b, "Payment: %s\n", paymentLine(t, app))
	}
	status := taskStateLine[t.State]
	if ru {
		status = taskStateLineRu[t.State]
	}
	switch {
	case t.State == taskDone && len(t.Result) > 0:
		status += ": " + resultSummary(t.Result)
		if t.Confirm == confirmBeforePayment && !t.NeededYou {
			if ru {
				status += " (без остановки перед оплатой)"
			} else {
				status += " (finished without stopping at a payment step)"
			}
		}
	case (t.State == taskFailed) && t.Error != "":
		status += ": " + taskErrorText(t)
	case t.State == taskCancelled && t.CancelledBy != "":
		if ru {
			status += ": " + p.personName(t.CancelledBy)
		} else {
			status += " by " + p.personName(t.CancelledBy)
		}
		if t.Progress != "" {
			status += " (" + t.Progress + ")"
		}
	case t.Progress != "" && !t.terminal():
		status += ": " + taskProgressText(t)
	}
	if ru {
		fmt.Fprintf(&b, "Статус: %s", status)
	} else {
		fmt.Fprintf(&b, "Status: %s", status)
	}
	return b.String()
}

func taskErrorText(t *appTaskRecord) string {
	if taskLang(t) == "ru" {
		if text, ok := taskErrorRu[t.Error]; ok {
			return text
		}
	}
	return t.Error
}

// resultSummary: a result object as one short line ("order_id A-1042 · total €24.90").
func resultSummary(raw json.RawMessage) string {
	var m map[string]any
	if json.Unmarshal(raw, &m) != nil || len(m) == 0 {
		return trimRunes(oneLine(string(raw)), 160)
	}
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := []string{}
	for _, k := range keys {
		var s string
		switch v := m[k].(type) {
		case string:
			s = v
		case float64, bool:
			s = fmt.Sprint(v)
		default:
			continue
		}
		parts = append(parts, k+" "+oneLine(s))
	}
	return trimRunes(strings.Join(parts, " · "), 200)
}

// taskStartMessage: the person's start post, the brief in their words: what they asked the bot to do.
func (p *Plugin) taskStartMessage(t *appTaskRecord, app *appRecord) string {
	if taskLang(t) == "ru" {
		return p.taskStartMessageRu(t, app)
	}
	var b strings.Builder
	fmt.Fprintf(&b, "▶️ %s (from my app %s)\n\n", t.Title, appLabel(app))
	fmt.Fprintf(&b, "**Start at** %s\n\n", t.URL)
	fmt.Fprintf(&b, "**Steps**\n%s\n\n", t.Instructions)
	fmt.Fprintf(&b, "**Done when** %s\n", t.Success)
	if len(t.Data) > 0 {
		fmt.Fprintf(&b, "\n**Details**\n```json\n%s\n```\n", prettyJSON(t.Data))
	}
	if t.Confirm == confirmNone {
		b.WriteString("\n**Payment** Go ahead and pay: I allowed automatic purchases for this app.")
	} else {
		b.WriteString("\n**Payment** Stop before the final pay or order button and hand me the page; I'll confirm it myself.")
	}
	return b.String()
}

func (p *Plugin) taskStartMessageRu(t *appTaskRecord, app *appRecord) string {
	var b strings.Builder
	fmt.Fprintf(&b, "▶️ %s (из моего приложения %s)\n\n", t.Title, appLabel(app))
	fmt.Fprintf(&b, "**Начало** %s\n\n", t.URL)
	fmt.Fprintf(&b, "**Шаги**\n%s\n\n", t.Instructions)
	fmt.Fprintf(&b, "**Готово, когда** %s\n", t.Success)
	if len(t.Data) > 0 {
		fmt.Fprintf(&b, "\n**Данные**\n```json\n%s\n```\n", prettyJSON(t.Data))
	}
	if t.Confirm == confirmNone {
		b.WriteString("\n**Оплата** Плати сам: я разрешил автопокупки для этого приложения.")
	} else {
		b.WriteString("\n**Оплата** Остановись перед последней кнопкой оплаты или заказа и передай мне страницу: подтвержу сам.")
	}
	return b.String()
}

func prettyJSON(raw json.RawMessage) string {
	var v any
	if json.Unmarshal(raw, &v) != nil {
		return string(raw)
	}
	out, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return string(raw)
	}
	return strings.ReplaceAll(string(out), "```", "'''")
}

// taskChanged: after a change: the person's devices; on a state change also the app's status_key (a data write
// reloads widgets that read data without a listener, so progress lines never write it).
func (p *Plugin) taskChanged(t *appTaskRecord, stateChanged bool) {
	if stateChanged {
		p.recordTaskEvent(t)
	}
	p.API.PublishWebSocketEvent(appTaskEvent, map[string]any{"id": t.ID, "app_id": t.App, "state": t.view(false)["state"],
		"version": t.Version}, &model.WebsocketBroadcast{UserId: t.User})
	if t.StatusKey != "" && stateChanged {
		status, _ := json.Marshal(map[string]any{"id": t.ID, "state": t.view(false)["state"], "progress": t.Progress,
			"title": t.Title, "updated_at": t.Updated, "root_id": t.Root})
		if _, err := p.storeAppData(t.App, t.StatusKey, status, false); err != nil {
			p.API.LogWarn("relay browser: a task's status_key was not written", "error", err.Error())
		}
	}
}

func (p *Plugin) refreshTaskCard(t *appTaskRecord, force bool) {
	if t.Root == "" {
		return
	}
	now := p.clock().UnixMilli()
	if !force && now-t.CardAt < int64(taskCardEvery/time.Millisecond) {
		return
	}
	app, _, _ := p.readApp(t.App)
	if app == nil {
		return
	}
	post, appErr := p.API.GetPost(t.Root)
	if appErr != nil || post == nil {
		return
	}
	next := post.Clone()
	next.Message = p.taskCard(t, app)
	props := next.GetProps()
	if props == nil {
		props = model.StringInterface{}
	}
	props["relay_task"] = map[string]any{"id": t.ID, "app_id": t.App, "state": t.view(false)["state"]}
	next.SetProps(props)
	if _, appErr := p.API.UpdatePost(next); appErr != nil {
		p.API.LogWarn("relay browser: the task card was not updated", "error", appErr.Error())
		return
	}
	_, _, _ = p.updateAppTaskQuiet(t.ID, func(r *appTaskRecord) bool {
		r.CardAt = now
		return true
	})
}

// updateAppTaskQuiet: a bookkeeping change (the card's time) that moves neither the version nor wakes anyone.
func (p *Plugin) updateAppTaskQuiet(id string, change func(t *appTaskRecord) bool) (*appTaskRecord, bool, error) {
	for range 20 {
		t, raw, err := p.readAppTask(id)
		if err != nil || t == nil {
			return nil, false, err
		}
		next := *t
		if !change(&next) {
			return t, false, nil
		}
		value, _ := json.Marshal(next)
		ok, err := p.kvSet(appTaskKey(id), raw, value, p.taskTTL())
		if err != nil {
			return nil, false, err
		}
		if ok {
			return &next, true, nil
		}
	}
	return nil, false, errContention
}

// GET /v2/app-tasks/{id}?since=&wait= (the person or the app's bot): the view; with since, waits (≤ wait) for a
// version after it.
func (p *Plugin) handleGetAppTask(w http.ResponseWriter, r *http.Request, actor, id string) {
	t, _, err := p.readAppTask(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the task store could not be read")
		return
	}
	if t == nil || (actor != t.User && actor != t.Bot) {
		fail(w, http.StatusNotFound, "not_found", "no such task")
		return
	}
	t = p.settleAppTask(t)
	since := -1
	if raw := r.URL.Query().Get("since"); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil {
			since = n
		}
	}
	if since >= 0 && t.Version <= since && !t.terminal() {
		end := time.Now().Add(p.waitParam(r, p.longestWait()))
		for t.Version <= since && !t.terminal() {
			left := time.Until(end)
			if left <= 0 {
				break
			}
			woken := p.waker(taskWakeKey(id))
			if again, _, _ := p.readAppTask(id); again != nil {
				t = again
				if t.Version > since || t.terminal() {
					break
				}
			}
			timer := time.NewTimer(min(left, p.pollEvery()))
			select {
			case <-woken:
			case <-timer.C:
			case <-r.Context().Done():
				timer.Stop()
				writeJSON(w, http.StatusOK, t.view(actor == t.Bot))
				return
			}
			timer.Stop()
			if again, _, _ := p.readAppTask(id); again != nil {
				t = again
			}
		}
	}
	writeJSON(w, http.StatusOK, t.view(actor == t.Bot))
}

// GET /v2/app-tasks?app_id= (the person) | ?root_id= (the app's bot).
func (p *Plugin) handleListAppTasks(w http.ResponseWriter, r *http.Request, actor string) {
	if root := r.URL.Query().Get("root_id"); root != "" {
		raw, _ := p.kvGet(appTaskRootKey(root))
		if raw == nil {
			fail(w, http.StatusNotFound, "not_found", "no task has this topic")
			return
		}
		t, _, _ := p.readAppTask(string(raw))
		if t == nil || (actor != t.Bot && actor != t.User) {
			fail(w, http.StatusNotFound, "not_found", "no task has this topic")
			return
		}
		t = p.settleAppTask(t)
		writeJSON(w, http.StatusOK, t.view(actor == t.Bot))
		return
	}
	app, _, err := p.readApp(strings.ToLower(r.URL.Query().Get("app_id")))
	if err != nil {
		writeAppError(w, err)
		return
	}
	if app == nil || app.Deleted || !app.canRead(actor) {
		writeAppError(w, errAppNotFound)
		return
	}
	tasks := []map[string]any{}
	for _, id := range p.readIDList(appTaskIndexKey(app.ID)) {
		if t, _, _ := p.readAppTask(id); t != nil {
			tasks = append(tasks, p.settleAppTask(t).view(actor == app.Bot))
		}
	}
	out := map[string]any{"app_id": app.ID, "tasks": tasks}
	if pol := p.readTaskPolicy(app.ID); pol != nil {
		out["auto_confirm"] = pol.AutoConfirm
	} else {
		out["auto_confirm"] = nil
	}
	writeJSON(w, http.StatusOK, out)
}

// POST /v2/app-tasks/{id}/cancel (the person): ends the task cancelled; the bot's worker is told.
func (p *Plugin) handleCancelAppTask(w http.ResponseWriter, actor, id string) {
	t, _, err := p.readAppTask(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the task store could not be read")
		return
	}
	if t == nil || actor != t.User {
		fail(w, http.StatusNotFound, "not_found", "no such task")
		return
	}
	got, changed, err := p.updateAppTask(id, func(r *appTaskRecord) bool {
		if r.terminal() {
			return false
		}
		r.State, r.CancelledBy, r.Ended = taskCancelled, actor, p.clock().UnixMilli()
		r.Steps = appendStep(r.Steps, appTaskStep{At: r.Ended, Text: "Cancelled"})
		return true
	})
	if err != nil || got == nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the task could not be changed")
		return
	}
	if changed {
		p.taskChanged(got, true)
		p.refreshTaskCard(got, true)
		if got.Root != "" {
			note := "⛔ " + p.personName(actor) + " cancelled the task."
			if taskLang(got) == "ru" {
				note = "⛔ " + p.personName(actor) + " отменяет задачу."
			}
			_, _ = p.createNote(got.Bot, got.Channel, got.Root, note)
		}
		p.tellTaskCancelled(got)
	}
	writeJSON(w, http.StatusOK, got.view(false))
}

// tellTaskCancelled queues a task_cancel call for the bot's worker (no worker needed now: kept like a tell).
func (p *Plugin) tellTaskCancelled(t *appTaskRecord) {
	now := p.clock()
	rec := &appCallRecord{ID: "tc-" + t.ID, State: callPending, Kind: kindTaskCancel, App: t.App, Bot: t.Bot, User: t.User,
		Channel: t.Channel, Name: "task_cancel", Created: now.UnixMilli(), Deadline: now.Add(tellTTL).UnixMilli()}
	rec.ClaimBy = rec.Deadline
	if len(rec.ID) > 64 {
		rec.ID = rec.ID[:64]
	}
	if _, err := p.enqueueCall(rec, map[string]any{"task_id": t.ID, "root_id": t.Root, "title": t.Title}); err != nil {
		p.API.LogWarn("relay browser: the bot was not told of a cancelled task", "error", err.Error())
	}
}

func appendStep(steps []appTaskStep, s appTaskStep) []appTaskStep {
	steps = append(steps, s)
	if len(steps) > maxAppTaskSteps {
		steps = steps[len(steps)-maxAppTaskSteps:]
	}
	return steps
}

type appTaskUpdate struct {
	State      string          `json:"state"`
	Progress   *string         `json:"progress"`
	Result     json.RawMessage `json:"result"`
	Error      string          `json:"error"`
	HandoverID string          `json:"handover_id"`
}

// POST /v2/app-tasks/{id}/update (the app's bot): state, progress, the result.
func (p *Plugin) handleUpdateAppTask(w http.ResponseWriter, r *http.Request, actor, id string) {
	var in appTaskUpdate
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxAppTaskResult+8<<10)).Decode(&in); err != nil {
		fail(w, http.StatusBadRequest, "bad_request", "a JSON body {state?, progress?, result?, error?} is required")
		return
	}
	t, _, err := p.readAppTask(id)
	if err != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the task store could not be read")
		return
	}
	if t == nil || actor != t.Bot {
		fail(w, http.StatusNotFound, "not_found", "no such task of yours")
		return
	}
	if in.State != "" && !validTaskState(in.State) {
		fail(w, http.StatusBadRequest, "bad_state", "state is running, needs_you, done or failed")
		return
	}
	var result json.RawMessage
	if len(in.Result) > 0 && string(in.Result) != "null" {
		var obj map[string]any
		if len(in.Result) > maxAppTaskResult || json.Unmarshal(in.Result, &obj) != nil {
			fail(w, http.StatusBadRequest, "bad_result", fmt.Sprintf("result is a JSON object (at most %d KB)", maxAppTaskResult>>10))
			return
		}
		result = in.Result
	}
	if in.State == taskDone && result == nil {
		fail(w, http.StatusBadRequest, "result_required", "done needs result: an object with what the task's success asked to report")
		return
	}
	if in.State == taskDone && len(t.ResultKeys) > 0 {
		var obj map[string]any
		_ = json.Unmarshal(result, &obj)
		missing := []string{}
		for _, k := range t.ResultKeys {
			if v, ok := obj[k]; !ok || v == nil || v == "" {
				missing = append(missing, k)
			}
		}
		if len(missing) > 0 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "missing_result_keys", "missing": missing,
				"detail": "done's result must hold " + strings.Join(t.ResultKeys, ", ") + "; missing: " + strings.Join(missing, ", ")})
			return
		}
	}
	if in.State == taskFailed && strings.TrimSpace(in.Error) == "" {
		fail(w, http.StatusBadRequest, "error_required", "failed needs error: one sentence the person reads")
		return
	}
	if t.terminal() {
		writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "task_ended", "state": t.State,
			"detail": "the task already ended (" + t.State + "); nothing more can be reported"})
		return
	}
	progress := ""
	if in.Progress != nil {
		progress = oneLine(trimTaskText(*in.Progress, maxAppTaskProgress))
	}
	// The result reaches the app's data before the record says done (a widget reading done finds it there).
	intoWritten, intoError := false, ""
	if in.State == taskDone && t.Into != "" {
		var obj map[string]any
		_ = json.Unmarshal(result, &obj)
		obj["task_id"] = t.ID
		obj["done_at"] = p.clock().UnixMilli()
		value, _ := json.Marshal(obj)
		if len(value) > maxDataValue {
			intoError = fmt.Sprintf("the result is %d KB; a data value is at most %d KB", len(value)>>10, maxDataValue>>10)
		} else if _, err := p.storeAppData(t.App, t.Into, value, false); err != nil {
			intoError = err.Error()
		} else {
			intoWritten = true
		}
	}
	stateChanged := false
	got, changed, err := p.updateAppTask(id, func(r *appTaskRecord) bool {
		if r.terminal() {
			return false
		}
		now := p.clock().UnixMilli()
		r.Activity = now
		state := in.State
		if state == "" && (r.State == taskQueued || r.State == taskStarting) {
			// A word from the bot means it began.
			state = taskRunning
		}
		if r.Handover != "" && (state == taskRunning || (state == taskNeedsYou && in.HandoverID == "")) {
			// The person has the page (a hand-over the plugin recorded): it stays needs_you with the request shown;
			// its end moves the task on.
			state = ""
			progress = ""
		}
		if state != "" && state != r.State {
			r.State = state
			stateChanged = true
			text := map[string]string{taskRunning: "Running", taskNeedsYou: "Needs you", taskDone: "Done", taskFailed: "Failed"}[state]
			if progress != "" {
				text += ": " + progress
			}
			r.Steps = appendStep(r.Steps, appTaskStep{At: now, Text: text})
		} else if progress != "" && progress != r.Progress {
			r.Steps = appendStep(r.Steps, appTaskStep{At: now, Text: progress})
		}
		if progress != "" {
			r.Progress = progress
		}
		if state == taskNeedsYou {
			r.NeededYou = true
			if in.HandoverID != "" {
				r.Handover = in.HandoverID
			}
		}
		if state == taskRunning {
			r.Handover = ""
		}
		if result != nil {
			r.Result = result
		}
		if in.State == taskFailed {
			r.Error = trimTaskText(oneLine(in.Error), maxAppTaskError)
		}
		if r.terminal() {
			r.Ended = now
			r.Handover = ""
			r.IntoWritten, r.IntoError = intoWritten, intoError
		}
		return true
	})
	if err != nil || got == nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", "the task could not be changed")
		return
	}
	if !changed {
		writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "task_ended", "state": got.State,
			"detail": "the task already ended (" + got.State + "); nothing more can be reported"})
		return
	}
	p.taskChanged(got, stateChanged)
	p.refreshTaskCard(got, stateChanged)
	if !stateChanged {
		p.taskProgressEvent(got)
	}
	if stateChanged && got.terminal() {
		p.postTaskOutcome(got)
	}
	view := got.view(true)
	view["ok"] = true
	writeJSON(w, http.StatusOK, view)
}

// GET /v2/app-tasks/policy?app_id= (the person or the app's bot).
func (p *Plugin) handleGetTaskPolicy(w http.ResponseWriter, r *http.Request, actor string) {
	app, _, err := p.readApp(strings.ToLower(r.URL.Query().Get("app_id")))
	if err != nil {
		writeAppError(w, err)
		return
	}
	if app == nil || app.Deleted || !app.canRead(actor) {
		writeAppError(w, errAppNotFound)
		return
	}
	out := map[string]any{"app_id": app.ID, "auto_confirm": nil}
	if pol := p.readTaskPolicy(app.ID); pol != nil {
		out["auto_confirm"], out["at"] = pol.AutoConfirm, pol.At
	}
	writeJSON(w, http.StatusOK, out)
}

// PUT /v2/app-tasks/policy {app_id, auto_confirm} (the person only): automatic purchases for this app's tasks.
func (p *Plugin) handlePutTaskPolicy(w http.ResponseWriter, r *http.Request, actor string) {
	var in struct {
		AppID       string `json:"app_id"`
		AutoConfirm *bool  `json:"auto_confirm"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in); err != nil || in.AutoConfirm == nil {
		fail(w, http.StatusBadRequest, "bad_request", `body is {"app_id": "…", "auto_confirm": true|false}`)
		return
	}
	app, _, err := p.readApp(strings.ToLower(in.AppID))
	if err != nil {
		writeAppError(w, err)
		return
	}
	if app == nil || app.Deleted || app.User != actor {
		writeAppError(w, errAppNotFound)
		return
	}
	pol := taskPolicy{AutoConfirm: *in.AutoConfirm, At: p.clock().UnixMilli()}
	value, _ := json.Marshal(pol)
	if _, appErr := p.API.KVSetWithOptions(appTaskPolicyKey(app.ID), value, model.PluginKVSetOptions{}); appErr != nil {
		fail(w, http.StatusServiceUnavailable, "store_failed", appErr.Error())
		return
	}
	p.API.PublishWebSocketEvent(appTaskEvent, map[string]any{"app_id": app.ID, "auto_confirm": pol.AutoConfirm},
		&model.WebsocketBroadcast{UserId: app.User})
	writeJSON(w, http.StatusOK, map[string]any{"app_id": app.ID, "auto_confirm": pol.AutoConfirm, "at": pol.At})
}

// MARK: liveness and the bot's commands (the automatic states)

// settleAppTask applies the liveness rule when a task is read, as settleCall does for app calls: a task the bot
// never began (taskStartGrace), one whose bot sent nothing for taskStallAfter while not waiting on the person, and a
// hand-over never ended (taskNeedsYouKeep) end failed, so a stuck task never holds the button's name forever.
func (p *Plugin) settleAppTask(t *appTaskRecord) *appTaskRecord {
	if t.terminal() || t.State == taskStarting {
		return t
	}
	now := p.clock().UnixMilli()
	last := max(t.Activity, t.Updated)
	why := ""
	switch {
	case t.State == taskQueued && now-max(t.Created, t.Activity) > int64(taskStartGrace/time.Millisecond):
		why = "The agent did not start (its Hermes may be offline or busy)"
	case t.State == taskRunning && now-last > int64(taskStallAfter/time.Millisecond):
		why = "The agent stopped reporting"
	case t.State == taskNeedsYou && now-last > int64(taskNeedsYouKeep/time.Millisecond):
		why = "Nobody took the page back within a day"
	}
	if why == "" {
		return t
	}
	got, changed, err := p.updateAppTask(t.ID, func(r *appTaskRecord) bool {
		if r.terminal() || r.State != t.State || max(r.Activity, r.Updated) != last {
			return false
		}
		r.State, r.Error, r.Ended, r.Handover = taskFailed, why, now, ""
		r.Steps = appendStep(r.Steps, appTaskStep{At: now, Text: "Failed: " + why})
		return true
	})
	if err != nil || got == nil {
		return t
	}
	if changed {
		p.taskChanged(got, true)
		p.refreshTaskCard(got, true)
		p.postTaskOutcome(got)
	}
	return got
}

// postTaskOutcome: one line in the topic as the bot when a task ends done or failed (a bot that answers flat posts
// its own words outside the topic).
func (p *Plugin) postTaskOutcome(t *appTaskRecord) {
	if t.Root == "" {
		return
	}
	var text string
	ru := taskLang(t) == "ru"
	switch t.State {
	case taskDone:
		text = "✅ Done"
		if ru {
			text = "✅ Готово"
		}
		if len(t.Result) > 0 {
			text += ": " + resultSummary(t.Result)
		}
	case taskFailed:
		text = "⚠️ Failed: " + t.Error
		if ru {
			text = "⚠️ Не получилось: " + taskErrorText(t)
		}
	default:
		return
	}
	if _, err := p.createNote(t.Bot, t.Channel, t.Root, text); err != nil {
		p.API.LogWarn("relay browser: the task's outcome was not posted", "error", err.Error())
	}
}

// taskOfRoot: the live task whose topic root is root and whose bot is bot, or nil.
func (p *Plugin) taskOfRoot(root, bot string) *appTaskRecord {
	if root == "" {
		return nil
	}
	raw, _ := p.kvGet(appTaskRootKey(root))
	if raw == nil {
		return nil
	}
	t, _, _ := p.readAppTask(string(raw))
	if t == nil || (bot != "" && t.Bot != bot) {
		return nil
	}
	return t
}

// appTaskCommandRefusal: a browser command the bot sends from an ended (cancelled, failed, done) task's topic is
// refused, except close and status, so a cancel holds even when the bot's Hermes forgot it.
func (p *Plugin) appTaskCommandRefusal(root, bot, action string) map[string]any {
	t := p.taskOfRoot(root, bot)
	if t == nil {
		return nil
	}
	t = p.settleAppTask(t)
	if !t.terminal() || action == "close" || action == "status" || action == "page_text" || isAgentControl(action) {
		return nil
	}
	detail := "this task already ended (" + t.State + ")"
	if t.State == taskCancelled {
		detail = "the person cancelled this task: stop, do not use the browser for it again"
	}
	return map[string]any{"ok": false, "error": "task_ended", "state": t.State, "detail": detail}
}

// appTaskSawCommand: a command the bot sent from a task's topic: the task is running, its page is known, and its
// liveness clock moves. Opening a page names the site as the progress line.
func (p *Plugin) appTaskSawCommand(rec *commandRecord, args json.RawMessage) {
	t := p.taskOfRoot(rec.RootID, rec.Bot)
	if t == nil || t.terminal() {
		return
	}
	var a struct {
		URL     string `json:"url"`
		Message string `json:"message"`
		Reason  string `json:"reason"`
	}
	_ = json.Unmarshal(args, &a)
	progress := ""
	if (rec.Action == "open" || rec.Action == "navigate") && a.URL != "" {
		if u, err := url.Parse(a.URL); err == nil && u.Host != "" {
			progress = "On " + u.Host
		}
	}
	now := p.clock().UnixMilli()
	begins := t.State == taskQueued || t.State == taskStarting
	visible := begins || (progress != "" && progress != t.Progress)
	change := func(r *appTaskRecord) bool {
		if r.terminal() {
			return false
		}
		r.Activity = now
		if rec.Task != "" {
			r.Page = rec.Task
		}
		if rec.Action == "hand_over" {
			r.Asked = trimTaskText(oneLine(firstNonEmpty(a.Message, a.Reason)), maxAppTaskProgress)
		}
		if r.State == taskQueued || r.State == taskStarting {
			r.State = taskRunning
			r.Steps = appendStep(r.Steps, appTaskStep{At: now, Text: "Running"})
		}
		if progress != "" && progress != r.Progress {
			r.Progress = progress
			r.Steps = appendStep(r.Steps, appTaskStep{At: now, Text: progress})
		}
		return true
	}
	if !visible {
		if got, changed, _ := p.updateAppTaskQuiet(t.ID, change); changed && got != nil {
			p.taskProgressEvent(got)
		}
		return
	}
	got, changed, _ := p.updateAppTask(t.ID, change)
	if changed && got != nil {
		p.taskChanged(got, begins)
		p.refreshTaskCard(got, begins)
		p.taskProgressEvent(got)
	}
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}

var handOverEndProgress = map[string]string{
	"done":           "You gave the page back",
	"declined":       "You couldn't do it on the page",
	"browser_closed": "You closed the page",
	"app_lost":       "Relay closed while you had the page",
}

// appTaskHandOver: a hand-over in a task's topic: started (result non-nil) → needs_you with the request; ended →
// running again (the bot carries on, it is told), failed when the person stopped the agent while it worked, or
// cancelled in their name when they stopped it while the page was theirs.
func (p *Plugin) appTaskHandOver(h *handOverRecord, result map[string]any) {
	t := p.taskOfRoot(h.RootID, h.Bot)
	if t == nil || t.terminal() {
		return
	}
	now := p.clock().UnixMilli()
	started := result != nil && h.State == handOverActive
	got, changed, _ := p.updateAppTask(t.ID, func(r *appTaskRecord) bool {
		if r.terminal() {
			return false
		}
		r.Activity = now
		switch {
		case started:
			if r.State == taskNeedsYou && r.Handover == h.ID {
				return false
			}
			r.State, r.Handover, r.NeededYou = taskNeedsYou, h.ID, true
			r.Progress = firstNonEmpty(r.Asked, "Waiting for you on the page")
			if h.Kind == kindTakeOver {
				r.Progress = "You have the page"
			}
			r.Steps = appendStep(r.Steps, appTaskStep{At: now, Text: "Needs you: " + r.Progress})
		case h.State == "stopped" && r.State == taskNeedsYou && r.Handover == h.ID:
			// Stopped while the page was theirs (the agent had handed it over, at a payment step for one): they took
			// it from there, which is no failure of the task (vitalik review 2026-12-21: «⚠️ Failed: You stopped the
			// agent» on a top-up handed over at the payment page). Cancelled by them, with where it was.
			r.State, r.Ended, r.Handover, r.CancelledBy = taskCancelled, now, "", r.User
			if taskLang(r) == "ru" {
				r.Progress = "страница была у вас"
			} else {
				r.Progress = "the page was yours"
			}
			r.Steps = appendStep(r.Steps, appTaskStep{At: now, Text: "Stopped while the page was the person's"})
		case h.State == "stopped":
			r.State, r.Error, r.Ended, r.Handover = taskFailed, taskStopped, now, ""
			r.Steps = appendStep(r.Steps, appTaskStep{At: now, Text: "Stopped"})
		case r.Handover == h.ID || r.State == taskNeedsYou:
			r.State, r.Handover = taskRunning, ""
			r.Progress = firstNonEmpty(handOverEndProgress[h.State], "Running")
			r.Steps = appendStep(r.Steps, appTaskStep{At: now, Text: r.Progress})
		default:
			return false
		}
		return true
	})
	if changed && got != nil {
		p.taskChanged(got, true)
		p.refreshTaskCard(got, true)
		if got.terminal() {
			p.postTaskOutcome(got)
		}
	}
}

// MARK: task events in the app's event log (docs/relay-widget-tasks.md, "Lifecycle events"). The log itself (appEvent,
// appendAppEvent, appEventsKey, its limits, its readers) is the relevance engine's, in relevance.go.

const (
	// taskProgressEvery: a running task's `<name>.progress` heartbeat while the bot works (commands or progress
	// lines), so the relevance engine's 30-minute staleness never fires on a task that is alive; the plugin's own
	// liveness rule (taskStallAfter, 15 min) is the stricter one and ends a silent task first, with `<name>.failed`.
	taskProgressEvery = 5 * time.Minute
)

// taskEventFor: the lifecycle event a task's state means, or "": started (the task starts, or runs again after it
// needed the person), needs_you, done, failed, cancelled. A running task that never needed the person has started
// already (at its start).
func taskEventFor(t *appTaskRecord) string {
	switch t.State {
	case taskQueued, taskStarting:
		return "started"
	case taskRunning:
		if t.LastEvent == "needs_you" {
			return "started"
		}
		if t.LastEvent == "" {
			return "started"
		}
	case taskNeedsYou, taskDone, taskFailed, taskCancelled:
		return t.State
	}
	return ""
}

// recordTaskEvent appends `<name>.<event>` to the app's event log (once per change of event) and tells the person's
// devices (app_changed kind=events).
func (p *Plugin) recordTaskEvent(t *appTaskRecord) {
	event := taskEventFor(t)
	if event == "" || event == t.LastEvent {
		return
	}
	props := map[string]any{"task_id": t.ID, "title": t.Title}
	switch event {
	case "started":
		// The engine's staleness for this task: the plugin ends a silent one after this, with <name>.failed.
		props["stale_after"] = int64(taskStallAfter / time.Millisecond)
	case "needs_you":
		props["what"] = t.Progress
	case "done":
		var result map[string]any
		if json.Unmarshal(t.Result, &result) == nil {
			for k, v := range result {
				props[k] = v
			}
		}
	case "failed":
		props["error"] = t.Error
	}
	raw, _ := json.Marshal(props)
	name := t.Name
	if name == "" {
		name = taskSlug(t.Title)
	}
	if err := p.appendAppEvent(t.App, appEvent{ID: t.ID + ":" + strconv.Itoa(t.Version), T: p.clock().UnixMilli(),
		Type: name + "." + event, Props: raw, Device: appEventDevice}); err != nil {
		p.API.LogWarn("relay browser: a task event was not recorded", "error", err.Error())
		return
	}
	now := p.clock().UnixMilli()
	_, _, _ = p.updateAppTaskQuiet(t.ID, func(r *appTaskRecord) bool {
		r.LastEvent, r.EventAt = event, now
		return true
	})
	if app, _, _ := p.readApp(t.App); app != nil {
		p.appChanged(app, "events")
	}
}

// taskProgressEvent: `<name>.progress` {task_id, title, progress} at most every taskProgressEvery while a running
// task's bot works (its commands, its progress lines).
func (p *Plugin) taskProgressEvent(t *appTaskRecord) {
	now := p.clock().UnixMilli()
	if t.State != taskRunning || now-t.EventAt < int64(taskProgressEvery/time.Millisecond) {
		return
	}
	_, claimed, _ := p.updateAppTaskQuiet(t.ID, func(r *appTaskRecord) bool {
		if r.State != taskRunning || now-r.EventAt < int64(taskProgressEvery/time.Millisecond) {
			return false
		}
		r.EventAt = now
		return true
	})
	if !claimed {
		return
	}
	name := t.Name
	if name == "" {
		name = taskSlug(t.Title)
	}
	raw, _ := json.Marshal(map[string]any{"task_id": t.ID, "title": t.Title, "progress": t.Progress})
	if err := p.appendAppEvent(t.App, appEvent{ID: t.ID + ":p:" + strconv.FormatInt(now, 10), T: now,
		Type: name + ".progress", Props: raw, Device: appEventDevice}); err != nil {
		p.API.LogWarn("relay browser: a task progress event was not recorded", "error", err.Error())
		return
	}
	if app, _, _ := p.readApp(t.App); app != nil {
		p.appChanged(app, "events")
	}
}
