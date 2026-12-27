// Package relevance validates compiled relevance specs (Relex IR version 1, SPEC.md) against library.json: the shape
// of the tree, known operators and functions with their arity, the node and depth limits, and the spec's own limits.
// The server plugin never evaluates a spec; it only refuses one a device could not run, so that a bad push is
// answered to the bot (400 bad_relevance) instead of failing open on every device.
package relevance

import (
	"bytes"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"sort"
)

//go:embed library.json
var libraryJSON []byte

// Library is library.json as the validator reads it.
type Library struct {
	IR        int                        `json:"ir"`
	Names     map[string]json.RawMessage `json:"names"`
	Functions map[string]Arity           `json:"functions"`
	Operators map[string]Arity           `json:"operators"`
	Limits    map[string]int             `json:"limits"`
	Sizes     []string                   `json:"sizes"`
}

// Arity of a function or an operator.
type Arity struct {
	Min int `json:"min"`
	Max int `json:"max"`
}

// Lib is the embedded library.
var Lib = mustLibrary()

func mustLibrary() *Library {
	var l Library
	if err := json.Unmarshal(libraryJSON, &l); err != nil {
		panic("relevance: library.json: " + err.Error())
	}
	return &l
}

// LibraryBytes: library.json as embedded (for tests and the copy check).
func LibraryBytes() []byte { return libraryJSON }

const (
	// maxCompiledSpec: a compiled spec as JSON (the source is at most 8 KB; its IR is about as large).
	maxCompiledSpec = 16 << 10
)

// Error is a validation problem: where and what, in words a bot can act on.
type Error struct {
	Where string
	Msg   string
}

func (e *Error) Error() string {
	if e.Where == "" {
		return e.Msg
	}
	return e.Where + ": " + e.Msg
}

func fail(where, format string, args ...any) *Error {
	return &Error{Where: where, Msg: fmt.Sprintf(format, args...)}
}

// decode: one JSON value, numbers kept as text; trailing bytes and an object with a key twice are refused (a device's
// decoder may keep the other copy).
func decode(raw []byte) (any, error) {
	if err := noDuplicateKeys(raw); err != nil {
		return nil, err
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	var v any
	if err := d.Decode(&v); err != nil {
		return nil, err
	}
	if _, err := d.Token(); err != io.EOF {
		return nil, errors.New("trailing data after the JSON value")
	}
	return v, nil
}

// noDuplicateKeys walks the token stream: every object's keys must differ.
func noDuplicateKeys(raw []byte) error {
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	type frame struct {
		object bool
		keys   map[string]bool
		expect bool // the next token in an object is a key
	}
	var stack []*frame
	for {
		tok, err := d.Token()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		var top *frame
		if len(stack) > 0 {
			top = stack[len(stack)-1]
		}
		if top != nil && top.object && top.expect {
			if key, ok := tok.(string); ok {
				if top.keys[key] {
					return fmt.Errorf("the key %q appears twice in one object", key)
				}
				top.keys[key] = true
				top.expect = false
				continue
			}
		}
		switch tok {
		case json.Delim('{'):
			stack = append(stack, &frame{object: true, keys: map[string]bool{}, expect: true})
			continue
		case json.Delim('['):
			stack = append(stack, &frame{})
			continue
		case json.Delim('}'), json.Delim(']'):
			stack = stack[:len(stack)-1]
		}
		// A value ended: an object's next token is a key again.
		if len(stack) > 0 && stack[len(stack)-1].object {
			stack[len(stack)-1].expect = true
		}
	}
}

// ir checks one expression tree.
type ir struct {
	vars  map[string]bool
	nodes int
	where string
}

func (c *ir) check(n any, depth int) *Error {
	c.nodes++
	if c.nodes > Lib.Limits["ir_nodes"] {
		return fail(c.where, "the expression has more than %d nodes", Lib.Limits["ir_nodes"])
	}
	if depth > Lib.Limits["ir_depth"] {
		return fail(c.where, "the expression nests deeper than %d", Lib.Limits["ir_depth"])
	}
	switch v := n.(type) {
	case nil, bool, string, json.Number:
		return nil
	case []any:
		if len(v) == 0 {
			return fail(c.where, "an empty node")
		}
		op, ok := v[0].(string)
		if !ok {
			return fail(c.where, "a node starts with its operator's name")
		}
		args := v[1:]
		switch op {
		case "var":
			name, ok := "", len(args) == 1
			if ok {
				name, ok = args[0].(string)
			}
			if !ok {
				return fail(c.where, `["var", name] takes one name`)
			}
			if !c.vars[name] {
				return fail(c.where, "unknown name %q", name)
			}
			return nil
		case "get":
			if len(args) != 2 {
				return fail(c.where, `["get", object, key] takes two arguments`)
			}
		case "list":
		case "map":
			if len(args)%2 != 0 {
				return fail(c.where, `["map", key, value, …] takes pairs`)
			}
			for i := 0; i < len(args); i += 2 {
				if _, ok := args[i].(string); !ok {
					return fail(c.where, "a map key is a string")
				}
				c.nodes++ // a key counts as a node, as the checker counts it
			}
			for i := 1; i < len(args); i += 2 {
				if err := c.check(args[i], depth+1); err != nil {
					return err
				}
			}
			return nil
		default:
			a, ok := Lib.Operators[op]
			if !ok {
				if a, ok = Lib.Functions[op]; !ok {
					return fail(c.where, "unknown function %s()", op)
				}
			}
			if len(args) < a.Min || len(args) > a.Max {
				return fail(c.where, "%s takes %d to %d arguments, got %d", op, a.Min, a.Max, len(args))
			}
		}
		for _, x := range args {
			if err := c.check(x, depth+1); err != nil {
				return err
			}
		}
		return nil
	default:
		return fail(c.where, "an expression is a literal or an array node, not an object")
	}
}

func checkExpr(n any, vars map[string]bool, where string) *Error {
	c := &ir{vars: vars, where: where}
	return c.check(n, 1)
}

func builtins(lets map[string]any) map[string]bool {
	vars := make(map[string]bool, len(Lib.Names)+len(lets))
	for name := range Lib.Names {
		vars[name] = true
	}
	for name := range lets {
		vars[name] = true
	}
	return vars
}

// isVersion: v is exactly the whole number want (not 1.5, not "1", not true).
func isVersion(v any, want int) bool {
	f, ok := num(v)
	return ok && f == float64(want)
}

// checkLets: a let may not take a built-in name (SPEC §6 #9); a device resolves those first.
func checkLets(lets map[string]any, where string) *Error {
	if len(lets) > Lib.Limits["lets"] {
		return fail(where, "%d lets; at most %d", len(lets), Lib.Limits["lets"])
	}
	names := make([]string, 0, len(lets))
	for name := range lets {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		if _, builtin := Lib.Names[name]; builtin {
			return fail(where+"."+name, "%q is a built-in name", name)
		}
	}
	return nil
}

func num(v any) (float64, bool) {
	n, ok := v.(json.Number)
	if !ok {
		return 0, false
	}
	f, err := n.Float64()
	return f, err == nil
}

func validSize(s any) bool {
	str, ok := s.(string)
	if !ok {
		return false
	}
	for _, x := range Lib.Sizes {
		if x == str {
			return true
		}
	}
	return false
}

func checkOutcome(o map[string]any, vars map[string]bool, where string) *Error {
	if d, ok := o["do"]; ok && d != "show" && d != "hide" {
		return fail(where, `"do" is "show" or "hide"`)
	}
	if p, ok := o["priority"]; ok && p != nil {
		if f, isNum := num(p); isNum {
			if f < 0 || f > 100 {
				return fail(where, "priority is 0 to 100")
			}
		} else if err := checkExpr(p, vars, where+".priority"); err != nil {
			return err
		}
	}
	if s, ok := o["size"]; ok && s != nil && !validSize(s) {
		return fail(where, `size is "s", "m" or "l"`)
	}
	if r, ok := o["reason"]; ok && r != nil {
		parts, ok := r.([]any)
		if !ok {
			return fail(where, "reason is a list of text and {\"ir\": …} parts")
		}
		for _, part := range parts {
			switch x := part.(type) {
			case string:
			case map[string]any:
				if err := checkExpr(x["ir"], vars, where+".reason"); err != nil {
					return err
				}
			default:
				return fail(where, "a reason part is text or {\"ir\": …}")
			}
		}
	}
	if f, ok := o["face"]; ok && f != nil {
		if _, isStr := f.(string); !isStr {
			return fail(where, "face is text")
		}
	}
	if r, ok := o["recheck"]; ok && r != nil {
		if f, isNum := num(r); !isNum || f <= 0 {
			return fail(where, "recheck is a positive number of ms")
		}
	}
	return nil
}

func objectOf(v any, where, what string) (map[string]any, *Error) {
	if v == nil {
		return map[string]any{}, nil
	}
	m, ok := v.(map[string]any)
	if !ok {
		return nil, fail(where, "%s is an object", what)
	}
	return m, nil
}

// ValidateSpec checks a compiled widget spec (SPEC.md §4).
func ValidateSpec(raw []byte) error {
	if len(raw) > maxCompiledSpec {
		return fail("spec", "the compiled spec is %d bytes; at most %d", len(raw), maxCompiledSpec)
	}
	v, err := decode(raw)
	if err != nil {
		return fail("spec", "not JSON")
	}
	if e := validateSpec(v, "spec"); e != nil {
		return e
	}
	return nil
}

func validateSpec(v any, where string) *Error {
	spec, ok := v.(map[string]any)
	if !ok {
		return fail(where, "a compiled spec is an object {v, lets, rules, otherwise}")
	}
	if !isVersion(spec["v"], Lib.IR) {
		return fail(where, "v (the IR version) must be %d", Lib.IR)
	}
	lets, e := objectOf(spec["lets"], where+".lets", "lets")
	if e != nil {
		return e
	}
	if e := checkLets(lets, where+".lets"); e != nil {
		return e
	}
	vars := builtins(lets)
	names := make([]string, 0, len(lets))
	for name := range lets {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		if err := checkExpr(lets[name], vars, where+".lets."+name); err != nil {
			return err
		}
	}
	track, e := objectOf(spec["track"], where+".track", "track")
	if e != nil {
		return e
	}
	if len(track) > Lib.Limits["tracks"] {
		return fail(where+".track", "%d tracks; at most %d", len(track), Lib.Limits["tracks"])
	}
	trackNames := make([]string, 0, len(track))
	for name := range track {
		trackNames = append(trackNames, name)
	}
	sort.Strings(trackNames)
	for _, name := range trackNames {
		tm, ok := track[name].(map[string]any)
		if !ok {
			return fail(where+".track."+name, "a track is an object")
		}
		if k, has := tm["kind"]; has && k != "stock" {
			return fail(where+".track."+name, `the only kind is "stock"`)
		}
		for _, part := range []string{"add", "set", "use"} {
			if p, has := tm[part]; has && p != nil {
				pm, ok := p.(map[string]any)
				if !ok {
					return fail(where+".track."+name+"."+part, "is {on, amount}")
				}
				if _, ok := pm["on"].(string); !ok {
					return fail(where+".track."+name+"."+part, "names its event in \"on\"")
				}
			}
		}
	}
	rules, ok := spec["rules"].([]any)
	if !ok {
		return fail(where+".rules", "rules is a list")
	}
	if len(rules) > Lib.Limits["rules"] {
		return fail(where+".rules", "%d rules; at most %d", len(rules), Lib.Limits["rules"])
	}
	seen := map[string]bool{}
	for i, r := range rules {
		at := fmt.Sprintf("%s.rules[%d]", where, i)
		rm, ok := r.(map[string]any)
		if !ok {
			return fail(at, "a rule is an object")
		}
		id, _ := rm["id"].(string)
		if id == "" || seen[id] {
			return fail(at, "each rule needs its own id")
		}
		seen[id] = true
		if err := checkExpr(rm["when"], vars, at+".when"); err != nil {
			return err
		}
		if err := checkOutcome(rm, vars, at); err != nil {
			return err
		}
	}
	other, isObject := spec["otherwise"].(map[string]any)
	if !isObject {
		if _, present := spec["otherwise"]; present {
			return fail(where+".otherwise", "otherwise is an object")
		}
		other = map[string]any{}
	}
	if err := checkOutcome(other, vars, where+".otherwise"); err != nil {
		return err
	}
	if g, has := spec["group"]; has && g != nil {
		gm, ok := g.(map[string]any)
		if !ok {
			return fail(where+".group", "group is {id, pick, max, order} or null")
		}
		if id, _ := gm["id"].(string); id == "" {
			return fail(where+".group", "group needs an id")
		}
		if pick, has := gm["pick"]; has {
			if ps, isStr := pick.(string); !isStr || (ps != "first" && ps != "best") {
				return fail(where+".group", `pick is "first" or "best"`)
			}
		}
		if mx, has := gm["max"]; has {
			f, isNum := num(mx)
			if !isNum || f != math.Trunc(f) || f < 1 || f > float64(Lib.Limits["group_max"]) {
				return fail(where+".group", "max is a whole number from 1 to %d", Lib.Limits["group_max"])
			}
		}
		if order, has := gm["order"]; has {
			if f, isNum := num(order); !isNum || math.IsInf(f, 0) || math.Abs(f) > 1e9 {
				return fail(where+".group", "order is a number")
			}
		}
	}
	return nil
}

// ValidateScenes checks a bot's compiled Hub scenes (SPEC.md §4, "Hub scenes").
func ValidateScenes(raw []byte) error {
	if len(raw) > maxCompiledSpec {
		return fail("scenes", "the compiled scenes are %d bytes; at most %d", len(raw), maxCompiledSpec)
	}
	v, err := decode(raw)
	if err != nil {
		return fail("scenes", "not JSON")
	}
	s, ok := v.(map[string]any)
	if !ok {
		return fail("scenes", "compiled scenes are an object {v, lets, scenes, otherwise}")
	}
	if !isVersion(s["v"], Lib.IR) {
		return fail("scenes", "v (the IR version) must be %d", Lib.IR)
	}
	lets, e := objectOf(s["lets"], "scenes.lets", "lets")
	if e != nil {
		return e
	}
	if e := checkLets(lets, "scenes.lets"); e != nil {
		return e
	}
	vars := builtins(lets)
	letNames := make([]string, 0, len(lets))
	for name := range lets {
		letNames = append(letNames, name)
	}
	sort.Strings(letNames)
	for _, name := range letNames {
		if err := checkExpr(lets[name], vars, "scenes.lets."+name); err != nil {
			return err
		}
	}
	list, ok := s["scenes"].([]any)
	if !ok {
		return fail("scenes", "scenes is a list")
	}
	if len(list) > Lib.Limits["scenes"] {
		return fail("scenes", "%d scenes; at most %d", len(list), Lib.Limits["scenes"])
	}
	checkSlots := func(v any, where string) *Error {
		if v == "all" {
			return nil
		}
		slots, ok := v.([]any)
		if !ok {
			return fail(where, `slots is a list or "all"`)
		}
		if len(slots) > Lib.Limits["scene_slots"] {
			return fail(where, "%d slots; at most %d", len(slots), Lib.Limits["scene_slots"])
		}
		for i, sl := range slots {
			m, ok := sl.(map[string]any)
			if !ok {
				return fail(fmt.Sprintf("%s[%d]", where, i), "a slot is {widget, size?, priority?}")
			}
			if w, _ := m["widget"].(string); w == "" {
				return fail(fmt.Sprintf("%s[%d]", where, i), "a slot names its widget")
			}
			if sz, has := m["size"]; has && sz != nil && !validSize(sz) {
				return fail(fmt.Sprintf("%s[%d]", where, i), `size is "s", "m" or "l"`)
			}
			if pr, has := m["priority"]; has && pr != nil {
				if f, ok := num(pr); !ok || f < 0 || f > 100 {
					return fail(fmt.Sprintf("%s[%d]", where, i), "a slot's priority is a number from 0 to 100")
				}
			}
		}
		return nil
	}
	seen := map[string]bool{}
	for i, sc := range list {
		at := fmt.Sprintf("scenes[%d]", i)
		m, ok := sc.(map[string]any)
		if !ok {
			return fail(at, "a scene is an object")
		}
		id, _ := m["id"].(string)
		if id == "" || seen[id] {
			return fail(at, "each scene needs its own id")
		}
		seen[id] = true
		if err := checkExpr(m["when"], vars, at+".when"); err != nil {
			return err
		}
		if p, has := m["priority"]; has && p != nil {
			if f, isNum := num(p); isNum {
				if f < 0 || f > 100 {
					return fail(at, "priority is 0 to 100")
				}
			} else if err := checkExpr(p, vars, at+".priority"); err != nil {
				return err
			}
		}
		if err := checkSlots(m["slots"], at+".slots"); err != nil {
			return err
		}
	}
	if o, has := s["otherwise"].(map[string]any); has {
		if sl, has := o["slots"]; has {
			if err := checkSlots(sl, "otherwise.slots"); err != nil {
				return err
			}
		}
	}
	return nil
}

// LockInfo is what a valid relevance.lock.json declares.
type LockInfo struct {
	SourceSHA256 string   `json:"source_sha256"`
	Compiler     string   `json:"compiler,omitempty"`
	Widgets      []string `json:"widgets"`
	Icon         bool     `json:"icon,omitempty"`
}

// ValidateLock checks an app's relevance.lock.json: its version, that it was compiled from source (the app's
// relevance.json, when given), each target's compiled spec, and that every widget it names is one of widgets (nil:
// not checked).
func ValidateLock(lock, source []byte, widgets []string) (*LockInfo, error) {
	if len(lock) > Lib.Limits["lock_bytes"] {
		return nil, fail("relevance.lock.json", "%d bytes; at most %d", len(lock), Lib.Limits["lock_bytes"])
	}
	v, err := decode(lock)
	if err != nil {
		return nil, fail("relevance.lock.json", "not JSON")
	}
	m, ok := v.(map[string]any)
	if !ok {
		return nil, fail("relevance.lock.json", "is an object {v, ir, compiler, source_sha256, widgets, icon?}")
	}
	if !isVersion(m["v"], 1) {
		return nil, fail("relevance.lock.json", "v must be 1")
	}
	if !isVersion(m["ir"], Lib.IR) {
		return nil, fail("relevance.lock.json", "ir must be %d (this server knows IR %d)", Lib.IR, Lib.IR)
	}
	info := &LockInfo{Widgets: []string{}}
	info.SourceSHA256, _ = m["source_sha256"].(string)
	info.Compiler, _ = m["compiler"].(string)
	if source != nil {
		sum := sha256.Sum256(source)
		if info.SourceSHA256 != hex.EncodeToString(sum[:]) {
			return nil, fail("relevance.lock.json", "it was not compiled from this relevance.json (source_sha256 differs): push with relay_app_push, which compiles it")
		}
	}
	allowed := map[string]bool{}
	for _, w := range widgets {
		allowed[w] = true
	}
	ws, e := objectOf(m["widgets"], "relevance.lock.json widgets", "widgets")
	if e != nil {
		return nil, e
	}
	ids := make([]string, 0, len(ws))
	for id := range ws {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	for _, id := range ids {
		if widgets != nil && !allowed[id] {
			return nil, fail("relevance.lock.json widgets."+id, "relay.json declares no widget %q", id)
		}
		if err := checkTarget(ws[id], "widgets."+id); err != nil {
			return nil, err
		}
		info.Widgets = append(info.Widgets, id)
	}
	if icon, has := m["icon"]; has && icon != nil {
		if err := checkTarget(icon, "icon"); err != nil {
			return nil, err
		}
		info.Icon = true
	}
	return info, nil
}

func checkTarget(v any, where string) *Error {
	t, ok := v.(map[string]any)
	if !ok {
		return fail(where, "is {hash, spec}")
	}
	if h, _ := t["hash"].(string); h == "" {
		return fail(where, "has no hash")
	}
	raw, _ := json.Marshal(t["spec"])
	if len(raw) > maxCompiledSpec {
		return fail(where, "the compiled spec is %d bytes; at most %d", len(raw), maxCompiledSpec)
	}
	return validateSpec(t["spec"], where+".spec")
}
