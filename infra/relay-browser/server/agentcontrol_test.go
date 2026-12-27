package main

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/mattermost/mattermost/server/public/model"
)

// Agent control (agentcontrol.go, docs/relay-agent-control.md): ui_* commands ride the browser's channel; an older
// Relay (no app_control in its ack) is refused the claim and the command ends unsupported; a capable device runs it;
// the plugin checks the args' shape and drops the task (no page).

func uiCommand(id, action string, args map[string]any) string {
	b, _ := json.Marshal(map[string]any{"id": id, "user_id": personID, "channel_id": channelID, "action": action,
		"args": args, "timeout_ms": 5000, "task": "s.abc", "task_title": "Тема", "root_id": "rrrrrrrrrrrrrrrrrrrrrrrrrr"})
	return string(b)
}

func TestAgentControlOldDeviceEndsUnsupported(t *testing.T) {
	p := newV2(onlineAPI())
	id := "uuuuuuuu-aaaa-4bbb-8ccc-000000000001"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", uiCommand(id, "ui_navigate", map[string]any{"route": map[string]any{"to": "settings"}})))
	if a := ackWith(p, id, deviceA, `["tasks","tap_at","progress"]`); a.code != 409 || a.str("error") != "unsupported" {
		t.Fatalf("old device ack: %d %s", a.code, a.raw)
	}
	time.Sleep(350 * time.Millisecond)
	v := get(p, botID, id, "0")
	if v.code != 200 || v.str("state") != stateExpired || v.str("error") != "unsupported" {
		t.Fatalf("view: %d %s", v.code, v.raw)
	}
}

func TestAgentControlCapableDeviceRunsItWithoutTask(t *testing.T) {
	p := newV2(onlineAPI())
	id := "uuuuuuuu-aaaa-4bbb-8ccc-000000000002"
	w := decode(do(p, botID, "POST", "/v2/commands?wait=0", uiCommand(id, "ui_settings_set", map[string]any{"id": "appearance.theme", "value": "night"})))
	if w.code != 202 && w.code != 200 {
		t.Fatalf("create: %d %s", w.code, w.raw)
	}
	rec, _, _ := p.readCommand(id)
	if rec.Task != "" || rec.TaskTitle != "" || rec.RootID != "" {
		t.Fatalf("agent control keeps no task: %+v", rec)
	}
	if a := ackWith(p, id, deviceB, `["tasks","app_control"]`); a.code != 200 {
		t.Fatalf("capable ack: %d %s", a.code, a.raw)
	}
	if code := result(p, id, deviceB, `{"ok":true,"id":"appearance.theme","value":"night","previous":"day"}`); code != 204 {
		t.Fatalf("result %d", code)
	}
	v := get(p, botID, id, "0")
	if v.code != 200 || v.str("state") != stateDone {
		t.Fatalf("view: %s", v.raw)
	}
	res, _ := v.body["result"].(map[string]any)
	if res["previous"] != "day" {
		t.Fatalf("result not passed through: %s", v.raw)
	}
	// The answer is not proof that the person uses that device (no page holder, no activity mark).
	routes, _ := p.readRoutes(personID)
	if routes != nil && len(routes.Pages) != 0 {
		t.Fatalf("agent control made a page holder: %+v", routes.Pages)
	}
}

func TestAgentControlArgsChecked(t *testing.T) {
	p := newV2(onlineAPI())
	cases := []struct {
		action string
		args   map[string]any
	}{
		{"ui_settings_set", map[string]any{"value": true}},
		{"ui_settings_set", map[string]any{"id": "x y", "value": true}},
		{"ui_settings_set", map[string]any{"id": "notifications.private.show"}},
		{"ui_settings_get", map[string]any{}},
		{"ui_settings_get", map[string]any{"ids": []any{"ok", 5}}},
		{"ui_navigate", map[string]any{}},
		{"ui_navigate", map[string]any{"route": map[string]any{"to": ""}}},
	}
	for i, c := range cases {
		id := "uuuuuuuu-aaaa-4bbb-8ccc-00000000010" + string(rune('0'+i))
		w := decode(do(p, botID, "POST", "/v2/commands?wait=0", uiCommand(id, c.action, c.args)))
		if w.code != 400 || w.str("error") != "bad_args" {
			t.Fatalf("%s %v: %d %s", c.action, c.args, w.code, w.raw)
		}
	}
	// list and screen need nothing.
	for i, a := range []string{"ui_settings_list", "ui_screen"} {
		id := "uuuuuuuu-aaaa-4bbb-8ccc-00000000020" + string(rune('0'+i))
		if w := decode(do(p, botID, "POST", "/v2/commands?wait=0", uiCommand(id, a, map[string]any{}))); w.code != 202 && w.code != 200 {
			t.Fatalf("%s: %d %s", a, w.code, w.raw)
		}
	}
}

func TestAgentControlFeatureAdvertised(t *testing.T) {
	if !hasFeature(pluginFeatures, featureAppControl) {
		t.Fatalf("pluginFeatures lacks app_control: %v", pluginFeatures)
	}
	for _, a := range agentControlActions {
		if featureFor[a] != featureAppControl || !validAction(a) {
			t.Fatalf("%s: feature %q", a, featureFor[a])
		}
	}
}

func TestAgentControlNoLiveActivity(t *testing.T) {
	d := &liveActivity{}
	c := &activityContent{}
	if got := liveOnCommand(d, c, liveEvent{at: time.Now(), action: "ui_navigate"}); got != liveNone {
		t.Fatalf("ui_navigate changed the Live Activity: %d", got)
	}
}

func TestAgentControlOnlyInTheDM(t *testing.T) {
	api := onlineAPI()
	api.channelTypes = map[string]model.ChannelType{channelID: model.ChannelTypeOpen}
	p := newV2(api)
	id := "uuuuuuuu-aaaa-4bbb-8ccc-000000000301"
	w := decode(do(p, botID, "POST", "/v2/commands?wait=0", uiCommand(id, "ui_screen", map[string]any{})))
	if w.code != 403 || w.str("error") != "forbidden" {
		t.Fatalf("channel command: %d %s", w.code, w.raw)
	}
	// The browser's own commands still work there.
	if w := decode(do(p, botID, "POST", "/v2/commands?wait=0", v2command("uuuuuuuu-aaaa-4bbb-8ccc-000000000302", personID, "open", 5000))); w.code != 202 && w.code != 200 {
		t.Fatalf("open in a channel: %d %s", w.code, w.raw)
	}
}

func TestAgentControlOriginDeviceGoesFirst(t *testing.T) {
	p := newV2(onlineAPI())
	// The iPad was used last for a page; the person asked from the phone.
	p.updateRoutes(personID, func(d *deviceRoutes) bool { d.ensure(deviceA).Active = p.clock().UnixMilli(); return true })
	id := "uuuuuuuu-aaaa-4bbb-8ccc-000000000401"
	decode(do(p, botID, "POST", "/v2/commands?wait=0", uiCommand(id, "ui_screen", map[string]any{"origin_device": deviceB})))
	rec, _, _ := p.readCommand(id)
	if rec.Origin != deviceB {
		t.Fatalf("origin not kept: %+v", rec)
	}
	routes, _ := p.readRoutes(personID)
	if got := routes.preferred(rec, p.clock().UnixMilli()); got != deviceB {
		t.Fatalf("preferred %q, want the origin %q", got, deviceB)
	}
}

func TestAgentControlNeverRoutesToTheCloud(t *testing.T) {
	for _, action := range []string{"ui_settings_set", "ui_navigate", "ui_screen"} {
		if site, _ := cloudCommandSite(action, map[string]any{}, "example.com"); site != "" {
			t.Fatalf("%s routed to the cloud site %q", action, site)
		}
	}
}
