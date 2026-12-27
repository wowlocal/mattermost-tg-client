package main

// Agent control (plugin 0.19.0, docs/relay-agent-control.md): a bot reads and changes the person's Relay settings,
// takes them to a screen, and asks which screen they are on, over the same command channel as the browser.
//
// Why the browser's channel and not a sibling one: these commands need exactly what it already has (one record per
// command with compare-and-set, the person's devices seeing it over the WebSocket, one device claiming it, the
// preferred-device rule that sends it to the device the person uses, the ack-time feature check that answers
// "unsupported" for an older Relay, offline -> client_unavailable, cancel on /stop). A second channel would copy all of
// it. What differs is small and lives here: the actions need the device feature app_control, they are not page
// commands (no task page, no Live Activity, no browser-session binding), and the device's answer is not proof that the
// person uses that device.
//
// Actions (args are the device's business; the plugin checks only their shape):
//
//	ui_settings_list {query?, section?}           the registry: id, title, type, values, current value, screen
//	ui_settings_get  {ids: [...]}                 current values
//	ui_settings_set  {id, value, reason?}         applied through the UI's own code path; Telegram's confirm for the
//	                                              irreversible ones (the person answers on the device)
//	ui_navigate      {route: {...}, reason?}      a typed route (shared with relay:// deep links); a banner instead of
//	                                              a jump while the person types or is in a call
//	ui_screen        {}                           what the person is looking at (no pixels)

import "strings"

const featureAppControl = "app_control"

// agentControlActions: every agent-control action needs the device feature app_control.
var agentControlActions = []string{"ui_settings_list", "ui_settings_get", "ui_settings_set", "ui_navigate", "ui_screen"}

func init() {
	for _, a := range agentControlActions {
		featureFor[a] = featureAppControl
	}
	pluginFeatures = append(pluginFeatures, featureAppControl)
}

// isAgentControl: an agent-control action (no page, no Live Activity, no routing proof).
func isAgentControl(action string) bool {
	return strings.HasPrefix(action, "ui_")
}

// checkAgentControl checks an agent-control command's args (the device checks their meaning).
func checkAgentControl(action string, probe map[string]any) *apiError {
	switch action {
	case "ui_settings_get":
		ids, ok := probe["ids"].([]any)
		if !ok || len(ids) == 0 || len(ids) > 100 {
			return &apiError{400, "bad_args", "ui_settings_get needs ids: 1 to 100 setting ids"}
		}
		for _, id := range ids {
			if s, ok := id.(string); !ok || !validSettingID(s) {
				return &apiError{400, "bad_args", "a setting id is letters, digits, '.', '_' or '-' (at most 96)"}
			}
		}
	case "ui_settings_set":
		id, _ := probe["id"].(string)
		if !validSettingID(id) {
			return &apiError{400, "bad_args", "ui_settings_set needs id (a setting id from ui_settings_list)"}
		}
		if _, ok := probe["value"]; !ok {
			return &apiError{400, "bad_args", "ui_settings_set needs value"}
		}
	case "ui_navigate":
		route, ok := probe["route"].(map[string]any)
		if !ok {
			return &apiError{400, "bad_args", "ui_navigate needs route: {to: ...}"}
		}
		if to, _ := route["to"].(string); to == "" || len(to) > 32 {
			return &apiError{400, "bad_args", "route.to names the destination (chat, thread, message, settings, ...)"}
		}
	}
	return nil
}

func validSettingID(id string) bool {
	if id == "" || len(id) > 96 {
		return false
	}
	for _, c := range id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '.' || c == '_' || c == '-') {
			return false
		}
	}
	return true
}

// originDevice: the device id the bot names as where the person asked from (args.origin_device), "" when none or not
// a device id the plugin would accept.
func originDevice(probe map[string]any) string {
	id, _ := probe["origin_device"].(string)
	if id == "" || len(id) > 64 || !routedDevice(id) {
		return ""
	}
	return id
}

// agentControlArgs drops what a page command carries and these do not (the task and its thread: there is no page).
func agentControlArgs(in *commandInput) {
	in.Task, in.TaskTitle, in.RootID = "", "", ""
}
