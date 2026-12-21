package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

// Home Screen lists the phone binds (docs/relay-location-widgets.md, plugin 0.25.0): row extras, bind, action,
// row_state, the row ops, and the person's marks kept across bot writes.

func pointRows() []any {
	return []any{
		map[string]any{"id": "nesvizh", "label": "Кофейня «Несвиж»", "detail": "пр. Независимости, 18 · 8–22", "lat": 53.8986, "lon": 27.5547,
			"link": map[string]any{"url": "https://2gis.by/directions/points/%7C27.5547%2C53.8986", "open": "app"}},
		map[string]any{"id": "kupala", "label": "Музей Купалы", "detail": "ул. Янки Купалы, 4", "lat": 53.9058, "lon": 27.5602,
			"link": "https://vander.by/"},
		map[string]any{"id": "mozyr-kava", "label": "Смачна кава", "detail": "пл. Ленина, 9, Мозырь", "lat": 52.0448, "lon": 29.2456},
	}
}

var toggleAction = map[string]any{"type": "toggle", "key": "done", "label": "Уже есть", "on_label": "Есть"}

func pointsFields(change map[string]any) map[string]any {
	f := map[string]any{"rows": pointRows(), "action": toggleAction,
		"bind": map[string]any{"sort": "distance", "filter": map[string]any{"done": false}, "limit": 3, "show": []any{"distance", "walk"}}}
	for k, v := range change {
		if v == nil {
			delete(f, k)
		} else {
			f[k] = v
		}
	}
	return f
}

func pointsPost(p *Plugin, change map[string]any) *responseView {
	return homePost(p, map[string]any{"slug": "stamps", "title": "Печати рядом", "template": "list", "visual": map[string]any{"icon": "📍"},
		"fields": pointsFields(change)})
}

func rowOp(id, row string, set any) map[string]any {
	return map[string]any{"op_id": id, "row": row, "key": "done", "set": set}
}

func rowStateOf(t *testing.T, fields any, key string) string {
	t.Helper()
	f, _ := fields.(map[string]any)
	state, _ := f["row_state"].(map[string]any)
	var on []string
	for _, r := range []string{"nesvizh", "kupala", "mozyr-kava", "a", "b", "c"} {
		if v, ok := state[r].(map[string]any); ok {
			if val, ok := v[key]; ok {
				on = append(on, fmt.Sprintf("%s=%v", r, val))
			}
		}
	}
	return strings.Join(on, ",")
}

func TestHomeListRowsValidation(t *testing.T) {
	many := func(n int, ids bool) []any {
		var list []any
		for i := range n {
			r := map[string]any{"label": fmt.Sprintf("Точка %d", i), "lat": 53.9, "lon": 27.5}
			if ids {
				r["id"] = fmt.Sprintf("p%d", i)
			}
			list = append(list, r)
		}
		return list
	}
	row := func(i int, change map[string]any) []any {
		rows := pointRows()
		for k, v := range change {
			if v == nil {
				delete(rows[i].(map[string]any), k)
			} else {
				rows[i].(map[string]any)[k] = v
			}
		}
		return rows
	}
	cases := []struct {
		name    string
		fields  map[string]any
		problem string
	}{
		{"bound points", pointsFields(nil), ""},
		{"plain list unchanged", map[string]any{"rows": []any{map[string]any{"label": "a", "value": 1}}}, ""},
		{"extras without bind", map[string]any{"rows": []any{map[string]any{"label": "a", "detail": "b", "lat": 1, "lon": 2, "link": "tel:+375291112233"}}}, ""},
		{"30 rows bound", pointsFields(map[string]any{"rows": many(30, true)}), ""},
		{"9 rows plain", map[string]any{"rows": many(9, false)}, "9 rows; at most 8"},
		{"31 rows bound", pointsFields(map[string]any{"rows": many(31, true)}), "31 rows; at most 30"},
		{"counter", pointsFields(map[string]any{"bind": nil, "action": map[string]any{"type": "counter", "key": "cups", "label": "+1", "step": 1, "min": 0, "max": 20}}), ""},
		{"state set by the bot", pointsFields(map[string]any{"row_state": map[string]any{"kupala": map[string]any{"done": true}, "elsewhere": map[string]any{"done": true}}}), ""},
		{"id missing when bound", pointsFields(map[string]any{"rows": row(0, map[string]any{"id": nil})}), "rows[0].id is required"},
		{"bad id", pointsFields(map[string]any{"rows": row(0, map[string]any{"id": "Несвиж"})}), "rows[0].id is 1 to 32"},
		{"duplicate ids", pointsFields(map[string]any{"rows": row(1, map[string]any{"id": "nesvizh"})}), "used twice"},
		{"lat without lon", pointsFields(map[string]any{"rows": row(0, map[string]any{"lon": nil})}), "lat and lon together"},
		{"lat out of range", pointsFields(map[string]any{"rows": row(1, map[string]any{"lat": 91})}), "rows[1].lat is a number"},
		{"lat as text", pointsFields(map[string]any{"rows": row(1, map[string]any{"lat": "53.9"})}), "rows[1].lat is a number"},
		{"long detail", pointsFields(map[string]any{"rows": row(0, map[string]any{"detail": strings.Repeat("д", 97)})}), "detail is 97 characters"},
		{"link javascript", pointsFields(map[string]any{"rows": row(0, map[string]any{"link": "javascript:alert(1)"})}), "rows[0].link.url must be"},
		{"link fallback http", pointsFields(map[string]any{"rows": row(0, map[string]any{"link": map[string]any{"url": "dgis://2gis.ru/routeSearch", "open": "app", "fallback": "http://2gis.by/"}})}), "link.fallback is an https"},
		{"app link with fallback", pointsFields(map[string]any{"rows": row(0, map[string]any{"link": map[string]any{"url": "dgis://2gis.ru/routeSearch/rsType/pedestrian/to/27.55,53.89", "open": "app", "fallback": "https://2gis.by/directions/points/%7C27.55%2C53.89"}})}), ""},
		{"link extra key", pointsFields(map[string]any{"rows": row(0, map[string]any{"link": map[string]any{"url": "https://a.by", "label": "x"}})}), "url, open and fallback only"},
		{"bad sort", pointsFields(map[string]any{"bind": map[string]any{"sort": "name"}}), "bind.sort is distance or none"},
		{"bad show", pointsFields(map[string]any{"bind": map[string]any{"show": []any{"eta"}}}), "bind.show is a list"},
		{"bad limit", pointsFields(map[string]any{"bind": map[string]any{"limit": 9}}), "bind.limit"},
		{"bad filter", pointsFields(map[string]any{"bind": map[string]any{"filter": map[string]any{"done": "no"}}}), "bind.filter"},
		{"bind unknown key", pointsFields(map[string]any{"bind": map[string]any{"near": true}}), "sort, filter, limit and show only"},
		{"distance without points", map[string]any{"rows": []any{map[string]any{"id": "a", "label": "a"}}, "bind": map[string]any{"sort": "distance"}}, "need lat and lon"},
		{"action no label", pointsFields(map[string]any{"action": map[string]any{"type": "toggle", "key": "done"}}), "action.label is required"},
		{"action long label", pointsFields(map[string]any{"action": map[string]any{"type": "toggle", "key": "done", "label": strings.Repeat("я", 17)}}), "action.label is 1 to 16"},
		{"action bad type", pointsFields(map[string]any{"action": map[string]any{"type": "button", "key": "done", "label": "x"}}), "fields.action is {type: toggle"},
		{"action bad key", pointsFields(map[string]any{"action": map[string]any{"type": "toggle", "key": "Done!", "label": "x"}}), "action.key is 1 to 16"},
		{"toggle with step", pointsFields(map[string]any{"action": map[string]any{"type": "toggle", "key": "done", "label": "x", "step": 2}}), "has no step"},
		{"counter min over max", pointsFields(map[string]any{"bind": nil, "action": map[string]any{"type": "counter", "key": "n", "label": "+1", "min": 5, "max": 1}}), "min is at most max"},
		{"bad row_state", pointsFields(map[string]any{"row_state": map[string]any{"kupala": map[string]any{"done": "yes"}}}), "fields.row_state"},
		{"plain list too large", map[string]any{"rows": []any{map[string]any{"label": strings.Repeat("ш", 1100)}}}, "at most 2048 (6144 for a list with bind or action)"},
		{"bound list too large", pointsFields(map[string]any{"rows": func() []any {
			list := many(30, true)
			for _, r := range list {
				r.(map[string]any)["detail"] = strings.Repeat("ш", 96)
			}
			return list
		}()}), "at most 6144"},
	}
	for _, c := range cases {
		raw, _ := json.Marshal(c.fields)
		_, problem := homeFields("list", raw)
		if c.problem == "" && problem != "" || c.problem != "" && !strings.Contains(problem, c.problem) {
			t.Errorf("%s: problem %q, want %q", c.name, problem, c.problem)
		}
	}
	// The Hub's list is unchanged: 4 rows, and the extras are not its business.
	if problem := checkHubFields("list", json.RawMessage(`{"rows":[{"label":"a"},{"label":"b"},{"label":"c"},{"label":"d"},{"label":"e"}]}`)); !strings.Contains(problem, "at most 4") {
		t.Errorf("hub list: %q", problem)
	}
}

func TestHomeListRowOps(t *testing.T) {
	p, api, clock := hubPlugin(t)
	cfg := decode(do(p, botID, http.MethodGet, "/v2/config", ""))
	if f := fmt.Sprint(cfg.body["features"]); !strings.Contains(f, "home_list_rows") {
		t.Fatalf("features %v", f)
	}
	v := pointsPost(p, nil)
	if v.code != 200 || v.body["created"] != true || v.str("post_id") == "" {
		t.Fatalf("post: %d %s", v.code, v.raw)
	}
	created := v.body["widget"].(map[string]any)
	clock.advance(time.Second)
	// Two marks (one repeated in the request) and a row the list lacks: acknowledged, no change.
	v = homeAction(p, personID, "stamps", rowOp("d1", "kupala", true), rowOp("d2", "nesvizh", true), rowOp("d1", "kupala", true), rowOp("d3", "elsewhere", true))
	if v.code != 200 || rowStateOf(t, v.body["fields"], "done") != "nesvizh=true,kupala=true" || fmt.Sprint(v.body["applied"]) != "[d1 d2 d3]" ||
		fmt.Sprint(v.body["duplicate"]) != "[d1]" || v.body["data_rev"] == created["data_rev"] {
		t.Fatalf("mark: %d %s", v.code, v.raw)
	}
	e := api.eventsNamed("home_changed")[len(api.eventsNamed("home_changed"))-1]
	if e["by"] != "person" || rowStateOf(t, e["fields"], "done") != "nesvizh=true,kupala=true" {
		t.Fatalf("event %v", e)
	}
	// The offline queue sends the same ops again: nothing moves, no event.
	events := len(api.eventsNamed("home_changed"))
	v = homeAction(p, personID, "stamps", rowOp("d1", "kupala", true), rowOp("d2", "nesvizh", true))
	if v.code != 200 || fmt.Sprint(v.body["applied"]) != "[]" || len(api.eventsNamed("home_changed")) != events {
		t.Fatalf("retry: %d %s", v.code, v.raw)
	}
	// Undo, and in order the last op for a row wins (set, not toggle).
	v = homeAction(p, personID, "stamps", rowOp("u1", "kupala", false), rowOp("u2", "mozyr-kava", true), rowOp("u3", "mozyr-kava", false), rowOp("u4", "mozyr-kava", true))
	if v.code != 200 || rowStateOf(t, v.body["fields"], "done") != "nesvizh=true,kupala=false,mozyr-kava=true" {
		t.Fatalf("ordered: %d %s", v.code, v.raw)
	}
	if rowStateOf(t, homeCard(t, p, "stamps")["fields"], "done") != "nesvizh=true,kupala=false,mozyr-kava=true" {
		t.Fatalf("stored")
	}
	bot := decode(do(p, botID, http.MethodGet, "/v1/home?user_id="+personID+"&channel_id="+channelID, ""))
	if !strings.Contains(bot.raw, `"row_state":{`) || !strings.Contains(bot.raw, `"mozyr-kava":{"done":true}`) {
		t.Fatalf("bot list %s", bot.raw)
	}
	// Bad shapes.
	for name, body := range map[string]string{
		"no set or add": `{"ops":[{"op_id":"x","row":"kupala","key":"done"}]}`, "both": `{"ops":[{"op_id":"x","row":"kupala","key":"done","set":true,"add":1}]}`,
		"bad row": `{"ops":[{"op_id":"x","row":"Купала","key":"done","set":true}]}`, "no key": `{"ops":[{"op_id":"x","row":"kupala","set":true}]}`,
		"other key": `{"ops":[{"op_id":"x","row":"kupala","key":"seen","set":true}]}`, "toggle number": `{"ops":[{"op_id":"x","row":"kupala","key":"done","set":2}]}`,
		"mixed with side": `{"ops":[{"op_id":"x","row":"kupala","key":"done","set":true,"side":0}]}`,
		"two kinds":       `{"ops":[{"op_id":"x","row":"kupala","key":"done","set":true},{"op_id":"y","side":0,"delta":1}]}`,
	} {
		if r := do(p, personID, http.MethodPost, "/v1/home/widgets/"+botID+"/stamps/action", body); r.Code != 400 {
			t.Errorf("%s: %d %s", name, r.Code, r.Body.String())
		}
	}
	// Wrong cards both ways: a score op on the list keeps its old answer; a row op on a scoreboard or on a list without
	// an action is wrong_template.
	if r := homeAction(p, personID, "stamps", op("s1", 0, 1)); r.code != 409 || r.str("error") != "not_scoreboard" {
		t.Fatalf("score op on a list: %d %s", r.code, r.raw)
	}
	scoreboardPost(p)
	if r := homeAction(p, personID, "pickleball", rowOp("p1", "kupala", true)); r.code != 409 || r.str("error") != "wrong_template" {
		t.Fatalf("row op on a scoreboard: %d %s", r.code, r.raw)
	}
	if r := homeAction(p, personID, "pickleball", op("s2", 0, 1)); r.code != 200 || scores(t, r.body["fields"]) != "1:0" {
		t.Fatalf("scoreboard still scores: %d %s", r.code, r.raw)
	}
	homePost(p, map[string]any{"slug": "todo", "title": "Дела", "template": "list", "visual": nil,
		"fields": map[string]any{"rows": []any{map[string]any{"id": "a", "label": "Хлеб"}}}})
	if r := homeAction(p, personID, "todo", rowOp("t1", "a", true)); r.code != 409 || r.str("error") != "wrong_template" {
		t.Fatalf("row op on a list without action: %d %s", r.code, r.raw)
	}
}

func TestHomeListCounterOps(t *testing.T) {
	p, _, clock := hubPlugin(t)
	v := homePost(p, map[string]any{"slug": "water", "title": "Вода", "template": "list", "visual": nil,
		"fields": map[string]any{"rows": []any{map[string]any{"id": "a", "label": "Стаканы"}, map[string]any{"id": "b", "label": "Кофе"}},
			"action": map[string]any{"type": "counter", "key": "n", "label": "+1", "max": 3}}})
	if v.code != 200 {
		t.Fatalf("post: %d %s", v.code, v.raw)
	}
	clock.advance(time.Second)
	add := func(id, row string, n int) map[string]any {
		return map[string]any{"op_id": id, "row": row, "key": "n", "add": n}
	}
	v = homeAction(p, personID, "water", add("c1", "a", 1), add("c2", "a", 1), add("c3", "a", 5), add("c4", "b", -1))
	if v.code != 200 || rowStateOf(t, v.body["fields"], "n") != "a=3,b=0" {
		t.Fatalf("clamped: %d %s", v.code, v.raw)
	}
	v = homeAction(p, personID, "water", map[string]any{"op_id": "c5", "row": "a", "key": "n", "set": 1}, add("c6", "b", 2))
	if v.code != 200 || rowStateOf(t, v.body["fields"], "n") != "a=1,b=2" {
		t.Fatalf("set: %d %s", v.code, v.raw)
	}
	if r := homeAction(p, personID, "water", map[string]any{"op_id": "c7", "row": "a", "key": "n", "set": true}); r.code != 400 {
		t.Fatalf("counter set bool: %d %s", r.code, r.raw)
	}
}

func TestHomeListBotWritesKeepTheMarks(t *testing.T) {
	p, _, clock := hubPlugin(t)
	pointsPost(p, nil)
	clock.advance(time.Second)
	if v := homeAction(p, personID, "stamps", rowOp("d1", "kupala", true)); v.code != 200 {
		t.Fatalf("mark: %d %s", v.code, v.raw)
	}
	// A replace (POST) without row_state keeps the person's marks.
	clock.advance(3 * time.Second)
	rows := pointRows()
	rows[0].(map[string]any)["detail"] = "пр. Независимости, 18 · 9–21"
	v := pointsPost(p, map[string]any{"rows": rows})
	if v.code != 200 || v.body["created"] != false || rowStateOf(t, v.body["widget"].(map[string]any)["fields"], "done") != "kupala=true" || !strings.Contains(v.raw, "9–21") {
		t.Fatalf("replace: %d %s", v.code, v.raw)
	}
	clock.advance(3 * time.Second)
	if v := pointsPost(p, map[string]any{"rows": rows}); v.code != 200 || v.body["not_modified"] != true {
		t.Fatalf("same again: %d %s", v.code, v.raw)
	}
	// PATCH merges: the marks stay.
	clock.advance(3 * time.Second)
	v = homePatch(p, "stamps", map[string]any{"fields": map[string]any{"rows": pointRows()[:2], "caption": "Минск"}})
	if v.code != 200 || rowStateOf(t, v.body["widget"].(map[string]any)["fields"], "done") != "kupala=true" {
		t.Fatalf("patch: %d %s", v.code, v.raw)
	}
	// The bot names row_state itself: it wins; null clears.
	clock.advance(3 * time.Second)
	v = pointsPost(p, map[string]any{"row_state": map[string]any{"nesvizh": map[string]any{"done": true}}})
	if v.code != 200 || rowStateOf(t, v.body["widget"].(map[string]any)["fields"], "done") != "nesvizh=true" {
		t.Fatalf("bot state: %d %s", v.code, v.raw)
	}
	clock.advance(3 * time.Second)
	f := pointsFields(nil)
	f["row_state"] = nil
	body := map[string]any{"slug": "stamps", "title": "Печати рядом", "template": "list", "fields": f}
	v = decode(do(p, botID, http.MethodPost, "/v1/home/widgets", homeRequest(body)))
	if v.code != 200 || rowStateOf(t, v.body["widget"].(map[string]any)["fields"], "done") != "" {
		t.Fatalf("bot clears: %d %s", v.code, v.raw)
	}
}

func TestHomeListReviewFixes(t *testing.T) {
	// A toggle's marks are bools: a number under its key is refused in row_state and filter.
	for name, change := range map[string]map[string]any{
		"state number": {"row_state": map[string]any{"kupala": map[string]any{"done": 1}}},
		"filter 0":     {"bind": map[string]any{"filter": map[string]any{"done": 0}}},
	} {
		raw, _ := json.Marshal(pointsFields(change))
		if _, problem := homeFields("list", raw); !strings.Contains(problem, "true or false (the toggle's mark)") {
			t.Errorf("%s: %q", name, problem)
		}
	}
	p, api, clock := hubPlugin(t)
	pointsPost(p, nil)
	clock.advance(time.Second)
	// A client's undo may send the number it stored: 1 / 0 are true / false.
	v := homeAction(p, personID, "stamps", rowOp("n1", "kupala", 1), rowOp("n2", "nesvizh", 1), rowOp("n3", "nesvizh", 0))
	if v.code != 200 || rowStateOf(t, v.body["fields"], "done") != "nesvizh=false,kupala=true" {
		t.Fatalf("0/1: %d %s", v.code, v.raw)
	}
	// An op that changes nothing (the same value, a row the list lacks) is acknowledged without a new rev or event.
	rev, events := v.body["data_rev"], len(api.eventsNamed("home_changed"))
	v = homeAction(p, personID, "stamps", rowOp("q1", "kupala", true), rowOp("q2", "elsewhere", true))
	if v.code != 200 || fmt.Sprint(v.body["applied"]) != "[q1 q2]" || v.body["data_rev"] != rev || len(api.eventsNamed("home_changed")) != events {
		t.Fatalf("no-op: %d %s", v.code, v.raw)
	}
	if r := homeAction(p, personID, "stamps", rowOp("q1", "kupala", false)); fmt.Sprint(r.body["duplicate"]) != "[q1]" {
		t.Fatalf("a no-op id is still kept: %s", r.raw)
	}
	// A replace keeps the marks of the rows it still lists, drops those of rows it removed.
	clock.advance(3 * time.Second)
	rows := pointRows()[:1]
	rows = append(rows, map[string]any{"id": "new", "label": "Новая", "lat": 53.9, "lon": 27.5})
	if r := homeAction(p, personID, "stamps", rowOp("k1", "kupala", true), rowOp("k2", "nesvizh", true)); r.code != 200 {
		t.Fatalf("mark: %s", r.raw)
	}
	clock.advance(3 * time.Second)
	v = pointsPost(p, map[string]any{"rows": rows})
	if v.code != 200 || rowStateOf(t, v.body["widget"].(map[string]any)["fields"], "done") != "nesvizh=true" {
		t.Fatalf("pruned: %d %s", v.code, v.raw)
	}
}
