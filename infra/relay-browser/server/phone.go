package main

// Phone control (docs/relay-agent-phone.md, plugin 0.22.0): the phone_* actions drive the OTHER apps of the person's
// phone through Relay's accessibility service (an agent the person allowed opens Clock, Settings, a bank app and
// acts on their screens). The plugin passes them like any other command of contract v2; what it adds here is the
// device feature: a device lists "phone" in its ack, and one that does not (an older Relay) is refused the claim, so
// another of the person's devices that has it can still take the command (lacksFeature, commands.go).
//
// A hand-over on the phone (phone_hand_over) ends like the browser's: its result carries handover_id and
// handover_kind hand_over, the plugin stores the record in startHandOverFromResult (handover.go), and the person's
// Done on the notification posts POST /v2/handovers/{id}/end, which wakes the bot's watcher as on a page.

const featurePhone = "phone"

// phoneActions are the actions that need the feature: the whole family. phone_do (plugin 0.23.0) runs a list of
// single phone steps in one command (label-addressed, on the device) so the bot needs one round trip instead of one
// per tap: it carries the same feature, and a device without it is refused the claim like the rest.
var phoneActions = []string{
	"phone_apps", "phone_open", "phone_snapshot", "phone_click", "phone_hold", "phone_tap_at", "phone_type",
	"phone_scroll", "phone_back", "phone_home", "phone_recents", "phone_wait", "phone_screenshot", "phone_hand_over",
	"phone_status", "phone_close", "phone_do",
}

func isPhoneAction(action string) bool {
	for _, a := range phoneActions {
		if a == action {
			return true
		}
	}
	return false
}
