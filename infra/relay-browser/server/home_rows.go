package main

// Home Screen lists the phone binds (docs/relay-location-widgets.md; plugin 0.26.0, feature home_list_rows). A home
// card of the list template may give its rows more than a label and a value, and the phone works with them itself:
//
//	rows[]: id? (a-z0-9_-, unique; required when the card has bind or action), detail? (a second line), lat?/lon?
//	        (both or neither), link? ("url" | {url, open?, fallback?})
//	bind?:  {sort?: distance|none, filter?: {<key>: bool|int} (a row shows when its row_state matches; missing is
//	        false / 0), limit?: 1..8 (rows drawn), show?: [distance, walk]} — distance and walk come from the phone's
//	        own location, which never reaches the server
//	action?: {type: toggle, key, label, on_label?} | {type: counter, key, label, step?, min?, max?}: a button on each
//	        row; its taps are person ops into fields.row_state
//	row_state?: {<row id>: {<key>: bool|int}}
//
// A list with bind or action takes up to 30 rows and 6144 bytes of fields (otherwise 8 and 2048, as before).
//
//	POST /v1/home/widgets/{bot}/{slug}/action {ops: [{op_id, row, key, set: bool|int} | {op_id, row, key, add: int}]}
//	        in order into row_state, idempotent by op_id (the scoreboard's op store and cap); a counter is clamped to
//	        its min (default 0) and max (default 9999); an op for a row the list lacks is acknowledged, changes nothing.

import (
	"encoding/json"
	"fmt"
	"math"
	"net/url"
	"regexp"
	"strings"
)

const (
	homeListMaxFields   = 6144
	homeListMaxRows     = 30
	homeListMaxDetail   = 96
	homeListMaxLabel    = 16
	homeListMaxDrawn    = 8
	homeListMaxCounter  = 9999
	homeListMaxStep     = 100
	homeListStateKey    = "row_state"
	featureHomeListRows = "home_list_rows"
)

var (
	homeRowID     = regexp.MustCompile(`^[a-z0-9_-]{1,32}$`)
	homeActionKey = regexp.MustCompile(`^[a-z_]{1,16}$`)
)

// homeFieldsLimit: the most bytes a template's fields may take before its own checks (a list may be bound).
func homeFieldsLimit(template string) int {
	if template == "list" {
		return homeListMaxFields
	}
	return homeMaxFields
}

// homeListActive: the list's fields carry bind or action (raw JSON object or a decoded map).
func homeListActive(raw json.RawMessage) bool {
	var f map[string]json.RawMessage
	if json.Unmarshal(raw, &f) != nil {
		return false
	}
	return nonNull(f["bind"]) || nonNull(f["action"])
}

func nonNull(raw json.RawMessage) bool { return len(raw) > 0 && string(raw) != "null" }

// wholeNumber: v is a JSON number with no fraction.
func wholeNumber(v any) (int, bool) {
	n, ok := v.(float64)
	if !ok || n != math.Trunc(n) || math.IsInf(n, 0) || math.Abs(n) > 1e9 {
		return 0, false
	}
	return int(n), true
}

// stateValue: a row_state or filter value: a bool or a whole number.
func stateValue(v any) bool {
	if _, ok := v.(bool); ok {
		return true
	}
	_, ok := wholeNumber(v)
	return ok
}

// toggleBool: a toggle's value: a bool, or 0 / 1 as false / true (a client may send the number it stored).
func toggleBool(v any) (bool, bool) {
	if b, ok := v.(bool); ok {
		return b, true
	}
	if n, ok := wholeNumber(v); ok && (n == 0 || n == 1) {
		return n == 1, true
	}
	return false, false
}

// checkHomeListExtras: a home list's row extras, bind, action and row_state, or the problem (label, value and state
// were checked by checkTemplateFields).
func checkHomeListExtras(raw json.RawMessage) string {
	var f map[string]any
	if json.Unmarshal(raw, &f) != nil || f == nil {
		return "fields must be a JSON object"
	}
	active := homeListActive(raw)
	toggleKey := ""
	if v, ok := f["action"]; ok && v != nil {
		if a, problem := parseRowAction(v); problem == "" && a.Type == "toggle" {
			toggleKey = a.Key
		}
	}
	rows, _ := f["rows"].([]any)
	ids := map[string]bool{}
	located := 0
	for i, rawRow := range rows {
		r, _ := rawRow.(map[string]any)
		where := fmt.Sprintf("fields.rows[%d]", i)
		if v, ok := r["id"]; ok && v != nil {
			id, _ := v.(string)
			switch {
			case !homeRowID.MatchString(id):
				return where + ".id is 1 to 32 of a-z, 0-9, - and _"
			case ids[id]:
				return fmt.Sprintf("%s.id %q is used twice: each row needs its own id", where, id)
			}
			ids[id] = true
		} else if active {
			return where + ".id is required when the list has bind or action (the person's marks are kept by row id)"
		}
		if v, ok := r["detail"]; ok && v != nil {
			s, isStr := v.(string)
			switch {
			case !isStr:
				return where + ".detail must be a string"
			case len([]rune(s)) > homeListMaxDetail:
				return fmt.Sprintf("%s.detail is %d characters; at most %d", where, len([]rune(s)), homeListMaxDetail)
			case cleanText(s) != "":
				return where + ".detail " + cleanText(s)
			}
		}
		lat, hasLat := r["lat"]
		lon, hasLon := r["lon"]
		hasLat, hasLon = hasLat && lat != nil, hasLon && lon != nil
		if hasLat != hasLon {
			return where + " has lat and lon together, or neither"
		}
		if hasLat {
			for _, c := range []struct {
				key   string
				v     any
				limit float64
			}{{"lat", lat, 90}, {"lon", lon, 180}} {
				n, ok := c.v.(float64)
				if !ok || math.IsNaN(n) || math.IsInf(n, 0) || math.Abs(n) > c.limit {
					return fmt.Sprintf("%s.%s is a number from -%v to %v (degrees, WGS 84)", where, c.key, c.limit, c.limit)
				}
			}
			located++
		}
		if v, ok := r["link"]; ok && v != nil {
			if problem := checkRowLink(v); problem != "" {
				return where + "." + problem
			}
		}
	}
	if len(rows) > homeMaxRows && !active {
		return fmt.Sprintf("fields.rows has %d rows; at most %d (%d for a list with bind or action)", len(rows), homeMaxRows, homeListMaxRows)
	}
	if v, ok := f["bind"]; ok && v != nil {
		bind, isObj := v.(map[string]any)
		if !isObj {
			return "fields.bind is an object {sort?, filter?, limit?, show?}"
		}
		for k := range bind {
			if k != "sort" && k != "filter" && k != "limit" && k != "show" {
				return "fields.bind has sort, filter, limit and show only (not " + k + ")"
			}
		}
		sortBy := ""
		if s, ok := bind["sort"]; ok && s != nil {
			sortBy, _ = s.(string)
			if sortBy != "distance" && sortBy != "none" {
				return "fields.bind.sort is distance or none"
			}
		}
		if fl, ok := bind["filter"]; ok && fl != nil {
			filter, isObj := fl.(map[string]any)
			if !isObj || len(filter) > 4 {
				return "fields.bind.filter is an object {<state key>: true|false|number} (at most 4 keys)"
			}
			for k, want := range filter {
				if !homeActionKey.MatchString(k) || !stateValue(want) {
					return "fields.bind.filter is an object {<state key>: true|false|number}: keys 1 to 16 of a-z and _"
				}
				if _, isBool := want.(bool); k == toggleKey && !isBool {
					return "fields.bind.filter." + k + " is true or false (the toggle's mark)"
				}
			}
		}
		if l, ok := bind["limit"]; ok && l != nil {
			if n, ok := wholeNumber(l); !ok || n < 1 || n > homeListMaxDrawn {
				return fmt.Sprintf("fields.bind.limit is the rows drawn: 1 to %d", homeListMaxDrawn)
			}
		}
		shows := false
		if sh, ok := bind["show"]; ok && sh != nil {
			list, isList := sh.([]any)
			if !isList {
				return "fields.bind.show is a list of distance, walk"
			}
			seen := map[string]bool{}
			for _, item := range list {
				s, _ := item.(string)
				if (s != "distance" && s != "walk") || seen[s] {
					return "fields.bind.show is a list of distance, walk (each once)"
				}
				seen[s] = true
			}
			shows = len(list) > 0
		}
		if (sortBy == "distance" || shows) && located == 0 {
			return "fields.bind sorts or shows by distance, so rows need lat and lon (rows without them sort last)"
		}
	}
	if v, ok := f["action"]; ok && v != nil {
		if _, problem := parseRowAction(v); problem != "" {
			return problem
		}
	}
	if v, ok := f[homeListStateKey]; ok && v != nil {
		state, isObj := v.(map[string]any)
		if !isObj {
			return "fields.row_state is an object {<row id>: {<key>: true|false|number}}"
		}
		if len(state) > homeListMaxRows {
			return fmt.Sprintf("fields.row_state has %d rows; at most %d", len(state), homeListMaxRows)
		}
		for id, values := range state {
			m, isObj := values.(map[string]any)
			if !homeRowID.MatchString(id) || !isObj || len(m) > 4 {
				return "fields.row_state is an object {<row id>: {<key>: true|false|number}} (at most 4 keys a row)"
			}
			for k, val := range m {
				if !homeActionKey.MatchString(k) || !stateValue(val) {
					return "fields.row_state is an object {<row id>: {<key>: true|false|number}}: keys 1 to 16 of a-z and _"
				}
				if _, isBool := val.(bool); k == toggleKey && !isBool {
					return "fields.row_state." + id + "." + k + " is true or false (the toggle's mark)"
				}
			}
		}
	}
	return ""
}

// checkRowLink: a row's link, "url" or {url, open?, fallback?}, with a card link's rules (parseHubLink: http(s), or
// tel:/mailto:/an app's scheme with open app) and fallback an https address opened when the app link cannot open.
func checkRowLink(v any) string {
	var obj map[string]any
	switch l := v.(type) {
	case string:
		obj = map[string]any{"url": l}
	case map[string]any:
		obj = l
	default:
		return "link is an address or {url, open?, fallback?}"
	}
	for k := range obj {
		if k != "url" && k != "open" && k != "fallback" {
			return "link has url, open and fallback only (not " + k + ")"
		}
	}
	if u, _ := obj["url"].(string); strings.TrimSpace(u) == "" {
		return "link.url is required"
	}
	if fb, ok := obj["fallback"]; ok && fb != nil {
		s, _ := fb.(string)
		u, err := url.Parse(s)
		if err != nil || u.Scheme != "https" || u.Host == "" || len(s) > hubMaxURL {
			return "link.fallback is an https address (what opens when the app link cannot)"
		}
	}
	raw, _ := json.Marshal(map[string]any{"url": obj["url"], "open": obj["open"]})
	if _, problem := parseHubLink(raw); problem != "" {
		return problem
	}
	return ""
}

// homeRowAction: a list's row action.
type homeRowAction struct {
	Type    string
	Key     string
	Step    int
	Min     int
	Max     int
	present bool
}

func parseRowAction(v any) (homeRowAction, string) {
	const shape = "fields.action is {type: toggle, key, label, on_label?} or {type: counter, key, label, step?, min?, max?}"
	a, isObj := v.(map[string]any)
	if !isObj {
		return homeRowAction{}, shape
	}
	out := homeRowAction{present: true, Step: 1, Min: 0, Max: homeListMaxCounter}
	out.Type, _ = a["type"].(string)
	out.Key, _ = a["key"].(string)
	allowed := map[string]bool{"type": true, "key": true, "label": true}
	switch out.Type {
	case "toggle":
		allowed["on_label"] = true
	case "counter":
		allowed["step"], allowed["min"], allowed["max"] = true, true, true
	default:
		return out, shape
	}
	for k := range a {
		if !allowed[k] {
			return out, "fields.action (" + out.Type + ") has no " + k + ": " + shape
		}
	}
	if !homeActionKey.MatchString(out.Key) {
		return out, "fields.action.key is 1 to 16 of a-z and _ (the row_state key it writes, e.g. done)"
	}
	for _, k := range []string{"label", "on_label"} {
		v, ok := a[k]
		if !ok || v == nil {
			if k == "label" {
				return out, "fields.action.label is required: the button's word (at most 16 characters, e.g. «Уже есть», «+1»)"
			}
			continue
		}
		s, isStr := v.(string)
		if !isStr || strings.TrimSpace(s) == "" || len([]rune(s)) > homeListMaxLabel || cleanText(s) != "" {
			return out, fmt.Sprintf("fields.action.%s is 1 to %d characters", k, homeListMaxLabel)
		}
	}
	if out.Type == "counter" {
		if v, ok := a["step"]; ok && v != nil {
			n, ok := wholeNumber(v)
			if !ok || n < 1 || n > homeListMaxStep {
				return out, fmt.Sprintf("fields.action.step is a whole number from 1 to %d", homeListMaxStep)
			}
			out.Step = n
		}
		for _, c := range []struct {
			key string
			to  *int
		}{{"min", &out.Min}, {"max", &out.Max}} {
			if v, ok := a[c.key]; ok && v != nil {
				n, ok := wholeNumber(v)
				if !ok || math.Abs(float64(n)) > homeListMaxCounter {
					return out, fmt.Sprintf("fields.action.%s is a whole number from -%d to %d", c.key, homeListMaxCounter, homeListMaxCounter)
				}
				*c.to = n
			}
		}
		if out.Min > out.Max {
			return out, "fields.action.min is at most max"
		}
	}
	return out, ""
}

// rowActionOf: the action in a list's stored fields (absent: present false).
func rowActionOf(fields json.RawMessage) homeRowAction {
	var f map[string]any
	if json.Unmarshal(fields, &f) != nil {
		return homeRowAction{}
	}
	if v, ok := f["action"]; ok && v != nil {
		if a, problem := parseRowAction(v); problem == "" {
			return a
		}
	}
	return homeRowAction{}
}

// homeRowActionOf: the card's row action, or why it takes no row ops.
func (p *Plugin) homeRowActionOf(user, bot, slug string, m *homeMeta) (*homeRowAction, string) {
	if m.Template != "list" {
		return nil, "row ops {op_id, row, key, set|add} are for a list card with an action; this card is a " + m.Template
	}
	b, _, err := p.readHomeBody(user, bot, slug)
	if err != nil || b == nil {
		return nil, "the card has no fields"
	}
	a := rowActionOf(b.Fields)
	if !a.present {
		return nil, "this list has no action: its rows take no ops"
	}
	return &a, ""
}

// checkOp: an op against the action (its key; a toggle sets a bool, a counter sets or adds a whole number).
func (a homeRowAction) checkOp(op homeOp) string {
	if *op.Key != a.Key {
		return fmt.Sprintf("op %s: key is the action's key %q", op.OpID, a.Key)
	}
	if a.Type == "toggle" {
		if _, ok := toggleBool(op.Set); !ok {
			return fmt.Sprintf("op %s: a toggle sets true or false (or 1 / 0)", op.OpID)
		}
		return ""
	}
	if op.Set != nil {
		if _, ok := wholeNumber(op.Set); !ok {
			return fmt.Sprintf("op %s: a counter sets a whole number", op.OpID)
		}
	}
	return ""
}

// rowOp: the op is a list row op (row, key, set or add), not a scoreboard one.
func (o homeOp) rowOp() bool { return o.Row != nil || o.Key != nil || o.Set != nil || o.Add != nil }

// validOp: the op's own shape (either kind).
func (o homeOp) validOp() bool {
	if !homeOpID.MatchString(o.OpID) {
		return false
	}
	if o.rowOp() {
		if o.Row == nil || !homeRowID.MatchString(*o.Row) || o.Key == nil || !homeActionKey.MatchString(*o.Key) ||
			o.Side != nil || o.Delta != nil || (o.Set == nil) == (o.Add == nil) {
			return false
		}
		if o.Set != nil && !stateValue(o.Set) {
			return false
		}
		if o.Add != nil && (*o.Add != math.Trunc(*o.Add) || math.Abs(*o.Add) > homeListMaxCounter) {
			return false
		}
		return true
	}
	return o.Side != nil && (*o.Side == 0 || *o.Side == 1) && o.Delta != nil && *o.Delta == math.Trunc(*o.Delta) &&
		math.Abs(*o.Delta) <= homeMaxScore
}

// applyRowOps: the stored list fields with the ops written into row_state, in order (the action is the stored one:
// a bot write between the check and here wins), and whether anything changed. A row the list lacks, or a value it
// already has, is acknowledged and changes nothing; past 30 rows, state of rows no longer listed goes first.
func applyRowOps(stored json.RawMessage, _ homeRowAction, ops []homeOp) (json.RawMessage, bool, string) {
	a := rowActionOf(stored)
	if !a.present {
		return nil, false, "this list has no action any more"
	}
	var f map[string]json.RawMessage
	if json.Unmarshal(stored, &f) != nil || f == nil {
		return nil, false, "the card's fields are not an object"
	}
	var rows []struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(f["rows"], &rows)
	known := map[string]bool{}
	for _, r := range rows {
		if r.ID != "" {
			known[r.ID] = true
		}
	}
	state := map[string]map[string]any{}
	if len(f[homeListStateKey]) > 0 {
		_ = json.Unmarshal(f[homeListStateKey], &state)
	}
	changed := false
	for _, op := range ops {
		row, key := *op.Row, *op.Key
		if !known[row] || key != a.Key {
			continue
		}
		values := state[row]
		if values == nil {
			values = map[string]any{}
		}
		before, had := values[key]
		switch {
		case a.Type == "toggle":
			on, ok := toggleBool(op.Set)
			if !ok {
				continue
			}
			if was, isBool := before.(bool); had && isBool && was == on {
				continue
			}
			values[key] = on
		default:
			current, _ := wholeNumber(values[key])
			next := current
			if op.Set != nil {
				n, ok := wholeNumber(op.Set)
				if !ok {
					continue
				}
				next = n
			} else {
				next = current + int(*op.Add)
			}
			clamped := max(a.Min, min(a.Max, next))
			if was, isNum := wholeNumber(before); had && isNum && was == clamped {
				continue
			}
			values[key] = clamped
		}
		state[row] = values
		changed = true
	}
	if !changed {
		return stored, false, ""
	}
	if len(state) > homeListMaxRows {
		for id := range state {
			if !known[id] {
				delete(state, id)
			}
		}
	}
	f[homeListStateKey] = marshalPlain(state)
	out := json.RawMessage(marshalPlain(f))
	if len(out) > homeListMaxFields {
		return nil, false, fmt.Sprintf("the marks would make the fields %d bytes; at most %d", len(out), homeListMaxFields)
	}
	return out, true, ""
}

// keepRowState: a bot's replace of a list keeps the person's marks (stored row_state) when its new fields do not
// name row_state at all (raw: the request's own fields, where a null row_state means «clear them»).
func keepRowState(template string, raw, stored, fields json.RawMessage) json.RawMessage {
	if template != "list" || len(stored) == 0 {
		return fields
	}
	var given map[string]json.RawMessage
	if json.Unmarshal(raw, &given) != nil {
		return fields
	}
	if _, named := given[homeListStateKey]; named {
		return fields
	}
	var old map[string]json.RawMessage
	if json.Unmarshal(stored, &old) != nil || !nonNull(old[homeListStateKey]) {
		return fields
	}
	var next map[string]json.RawMessage
	if json.Unmarshal(fields, &next) != nil || next == nil {
		return fields
	}
	// Only the rows the new list still has keep their marks (pruned before the checks, so the rest are not lost
	// with them).
	var oldState map[string]json.RawMessage
	_ = json.Unmarshal(old[homeListStateKey], &oldState)
	var rows []struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(next["rows"], &rows)
	kept := map[string]json.RawMessage{}
	for _, r := range rows {
		if v, ok := oldState[r.ID]; ok && r.ID != "" {
			kept[r.ID] = v
		}
	}
	if len(kept) == 0 {
		return fields
	}
	next[homeListStateKey] = marshalPlain(kept)
	out := json.RawMessage(marshalPlain(next))
	if len(out) > homeListMaxFields || checkHomeFields("list", out) != "" {
		return fields
	}
	return out
}
