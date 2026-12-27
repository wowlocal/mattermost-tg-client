package main

// Widgets (docs/relay-agent-browser.md, "Widgets"): an app declares its widgets in relay.json at the top of its
// folder; each is a page of the app (its own HTML entry, the app's origin and storage) that the person's Apps tab
// shows inline at S, M or L. The plugin checks the manifest on push (400 bad_manifest, with the exact problem),
// copies a summary of the widgets into the version's info, and answers non-fatal warnings (backdrop-filter, CDN
// scripts and styles, a large entry). The device reads relay.json from the version itself.
//
// A widget-only app (docs/relay-agent-browser.md, "Widget-only apps") says "page": false at the top of relay.json:
// it has no page (its versions need no index.html), no icon on the Apps tab, and its widgets open nothing; it must
// declare at least one widget. One widget of an app with a page may say "opens": false: a tap on it opens nothing.
// Devices before this ignore both keys (a widget-only app shows an icon whose page is "not found: index.html").
//
// An app with a page may hide its icon tile on the Apps tab with "show_icon": false (docs/relay-agent-browser.md,
// "Hidden app icons"): its widgets still open it; it must declare at least one widget. The bot can also set it on the
// app's record without a new version (PATCH /v1/apps/{id} {"show_icon": …}, apps.go), which wins over the manifest.
// Devices before this ignore both and keep the icon.
//
// A widget may also carry a Telegram-format entry (docs/relay-telegram-widgets.md §4.1): tg_entry (an HTML file
// beside entry, Telegram's widget profile 1), renderer (web | telegram: telegram needs tg_entry), data (the app data
// key its publicData shows) and queries (the handler of its TelegramWidget.request: widgetposts.go).
//
// Background tabs (docs/relay-background-tabs.md §2): "background" lists what the app's background tabs
// (relay.background) may do, "audio" and/or "keepalive"; "background_audio": true is the same as ["audio"]. The
// effective list goes into the version's info (appVersionInfo.Background). A tab without capabilities needs neither.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"path"
	"regexp"
	"strings"
)

const (
	manifestFile      = "relay.json"
	maxWidgets        = 4
	maxWidgetName     = 40
	maxWidgetOpen     = 200
	widgetEntryWarnKB = 200
)

const (
	rendererWeb      = "web"
	rendererTelegram = "telegram"
)

var (
	widgetIDPattern = regexp.MustCompile(`^[a-z0-9-]{1,30}$`)
	// <script src="https://…"> or <link href="//…">: a CDN, which a widget (opened offline from the phone's cache)
	// cannot rely on.
	remoteAssetPattern = regexp.MustCompile(`(?i)<(script|link)\b[^>]*\b(src|href)\s*=\s*["']?\s*(https?:)?//`)
	localCSSPattern    = regexp.MustCompile(`(?i)<link\b[^>]*\bhref\s*=\s*["']?([^"' >]+\.css)`)
	backdropPattern    = regexp.MustCompile(`(?i)(-webkit-)?backdrop-filter\s*:`)
)

// widgetInfo is a widget as the version's info lists it (the tools show it).
type widgetInfo struct {
	ID          string   `json:"id"`
	Name        string   `json:"name"`
	Entry       string   `json:"entry"`
	Sizes       []string `json:"sizes"`
	Default     string   `json:"default"`
	Open        string   `json:"open"`
	Interactive bool     `json:"interactive,omitempty"`
	// Opens: false when a tap on the widget opens nothing ("opens": false, or a widget-only app); absent otherwise.
	Opens *bool `json:"opens,omitempty"`
	// TgEntry, Renderer, Data, Queries: the Telegram-format widget (docs/relay-telegram-widgets.md §4.1).
	TgEntry  string         `json:"tg_entry,omitempty"`
	Renderer string         `json:"renderer,omitempty"`
	Data     string         `json:"data,omitempty"`
	Queries  *widgetQueries `json:"queries,omitempty"`
}

// checkWidgetEntry: an HTML file of the version at a plain relative path; the path, or the problem (at names the
// field: "widgets[0].entry").
func checkWidgetEntry(files map[string][]byte, at, raw string) (string, string) {
	entry := strings.TrimLeft(strings.TrimSpace(raw), "/")
	if cleanAppPath(entry) != entry {
		return "", at + " " + entry + " is not a plain relative path"
	}
	if _, ok := files[entry]; !ok {
		return "", at + " " + entry + " is not in the files"
	}
	if ext := strings.ToLower(path.Ext(entry)); ext != ".html" && ext != ".htm" {
		return "", at + " " + entry + " must be an .html file"
	}
	return entry, ""
}

// manifestShowsIcon: whether the version's relay.json leaves the app its icon tile ("show_icon" is not false).
// Lenient, as manifestHasPage.
func manifestShowsIcon(files map[string][]byte) bool {
	var doc struct {
		ShowIcon *bool `json:"show_icon"`
	}
	if raw, ok := files[manifestFile]; ok && json.Unmarshal(raw, &doc) == nil && doc.ShowIcon != nil {
		return *doc.ShowIcon
	}
	return true
}

// manifestHasPage: whether the version's app has a page ("page" is not false in relay.json). Lenient: a version
// whose relay.json cannot be read has one (the push checks it first, with parseManifest).
func manifestHasPage(files map[string][]byte) bool {
	var doc struct {
		Page *bool `json:"page"`
	}
	if raw, ok := files[manifestFile]; ok && json.Unmarshal(raw, &doc) == nil && doc.Page != nil {
		return *doc.Page
	}
	return true
}

// parseManifest reads relay.json from a version's files. No relay.json: no widgets and no error. A problem is the
// first one found, worded for the bot ("widgets[0].entry widget.html is not in the files"). A widget-only app's
// ("page": false) widgets all come back with Opens false.
func parseManifest(files map[string][]byte) ([]widgetInfo, string) {
	raw, ok := files[manifestFile]
	if !ok {
		return nil, ""
	}
	var doc map[string]json.RawMessage
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, "relay.json is not a JSON object: " + err.Error()
	}
	page := true
	if rawPage, ok := doc["page"]; ok {
		if err := json.Unmarshal(rawPage, &page); err != nil {
			return nil, "page must be true or false (false: a widget-only app, with no page to open)"
		}
	}
	showIcon := true
	if rawShow, ok := doc["show_icon"]; ok {
		if err := json.Unmarshal(rawShow, &showIcon); err != nil {
			return nil, "show_icon must be true or false (false: no icon tile on the Apps tab; the widgets open the app)"
		}
	}
	if problem := checkOpenModeAndCard(doc); problem != "" {
		return nil, problem
	}
	if _, problem := manifestDocBackground(doc); problem != "" {
		return nil, problem
	}
	list, ok := doc["widgets"]
	if !ok {
		if !page {
			return nil, "page: false (a widget-only app) needs at least one widget in widgets"
		}
		if !showIcon {
			return nil, "show_icon: false needs at least one widget in widgets (they are how the person opens the app)"
		}
		return nil, ""
	}
	var items []json.RawMessage
	if err := json.Unmarshal(list, &items); err != nil {
		return nil, "widgets must be a list of objects"
	}
	if len(items) > maxWidgets {
		return nil, fmt.Sprintf("an app has at most %d widgets (relay.json lists %d)", maxWidgets, len(items))
	}
	var out []widgetInfo
	seen := map[string]bool{}
	for i, item := range items {
		at := fmt.Sprintf("widgets[%d]", i)
		var w struct {
			ID          *string          `json:"id"`
			Name        *string          `json:"name"`
			Entry       *string          `json:"entry"`
			Sizes       *[]string        `json:"sizes"`
			Default     *string          `json:"default"`
			Open        *string          `json:"open"`
			Interactive *json.RawMessage `json:"interactive"`
			Opens       *json.RawMessage `json:"opens"`
			TgEntry     *string          `json:"tg_entry"`
			Renderer    *string          `json:"renderer"`
			Data        *string          `json:"data"`
			Queries     json.RawMessage  `json:"queries"`
		}
		if err := json.Unmarshal(item, &w); err != nil {
			return nil, at + " must be an object with id, name, entry and sizes (" + err.Error() + ")"
		}
		if w.ID == nil || !widgetIDPattern.MatchString(*w.ID) {
			return nil, at + ".id must be 1 to 30 of a-z, 0-9 and -"
		}
		if seen[*w.ID] {
			return nil, at + ".id " + *w.ID + " is used twice"
		}
		seen[*w.ID] = true
		if w.Entry == nil || strings.TrimSpace(*w.Entry) == "" {
			return nil, at + ".entry is required: the widget's HTML file in the app's folder"
		}
		entry, problem := checkWidgetEntry(files, at+".entry", *w.Entry)
		if problem != "" {
			return nil, problem
		}
		if w.Sizes == nil || len(*w.Sizes) == 0 {
			return nil, at + ".sizes needs at least one of s, m, l"
		}
		var sizes []string
		for _, s := range *w.Sizes {
			s = strings.ToLower(strings.TrimSpace(s))
			if s != "s" && s != "m" && s != "l" {
				return nil, at + ".sizes must be among s, m, l (got " + fmt.Sprintf("%q", s) + ")"
			}
			for _, have := range sizes {
				if have == s {
					return nil, at + ".sizes lists " + s + " twice"
				}
			}
			sizes = append(sizes, s)
		}
		def := sizes[0]
		if w.Default != nil {
			d := strings.ToLower(strings.TrimSpace(*w.Default))
			found := false
			for _, s := range sizes {
				found = found || s == d
			}
			if !found {
				return nil, at + ".default must be one of its sizes"
			}
			def = d
		}
		open := "/"
		if w.Open != nil && strings.TrimSpace(*w.Open) != "" {
			open = strings.TrimSpace(*w.Open)
			if !strings.HasPrefix(open, "/") || strings.HasPrefix(open, "//") {
				return nil, at + ".open must be a path in the app starting with / (e.g. \"/#today\")"
			}
			if len(open) > maxWidgetOpen {
				return nil, at + ".open is too long"
			}
		}
		interactive := false
		if w.Interactive != nil {
			if err := json.Unmarshal(*w.Interactive, &interactive); err != nil {
				return nil, at + ".interactive must be true or false"
			}
		}
		var opens *bool
		if w.Opens != nil {
			var flag bool
			if err := json.Unmarshal(*w.Opens, &flag); err != nil {
				return nil, at + ".opens must be true or false (false: a tap on the widget opens nothing)"
			}
			if !flag {
				opens = &flag
			}
		}
		if !page {
			no := false
			opens = &no
		}
		tgEntry := ""
		if w.TgEntry != nil {
			if strings.TrimSpace(*w.TgEntry) == "" {
				return nil, at + ".tg_entry must name the widget's Telegram-format HTML file"
			}
			if tgEntry, problem = checkWidgetEntry(files, at+".tg_entry", *w.TgEntry); problem != "" {
				return nil, problem
			}
		}
		renderer := ""
		if w.Renderer != nil {
			renderer = *w.Renderer
			if renderer != rendererWeb && renderer != rendererTelegram {
				return nil, at + ".renderer must be \"web\" or \"telegram\""
			}
			if renderer == rendererTelegram && tgEntry == "" {
				return nil, at + ".renderer \"telegram\" needs a tg_entry"
			}
		}
		dataKey := ""
		if w.Data != nil {
			if dataKey = *w.Data; !validDataKey(dataKey) {
				return nil, at + ".data must be a data key: 1 to 64 letters, digits, - _ or ."
			}
		}
		var queries *widgetQueries
		if len(w.Queries) > 0 && string(w.Queries) != "null" {
			if queries, problem = parseWidgetQueries(w.Queries); problem != "" {
				return nil, at + ".queries" + problem
			}
		}
		name := *w.ID
		if w.Name != nil && strings.TrimSpace(*w.Name) != "" {
			name = trimRunes(strings.TrimSpace(*w.Name), maxWidgetName)
		}
		// The device shows sizes small to large.
		ordered := []string{}
		for _, s := range []string{"s", "m", "l"} {
			for _, have := range sizes {
				if have == s {
					ordered = append(ordered, s)
				}
			}
		}
		out = append(out, widgetInfo{ID: *w.ID, Name: name, Entry: entry, Sizes: ordered, Default: def, Open: open, Interactive: interactive,
			Opens: opens, TgEntry: tgEntry, Renderer: renderer, Data: dataKey, Queries: queries})
	}
	if !page && len(out) == 0 {
		return nil, "page: false (a widget-only app) needs at least one widget in widgets"
	}
	if !showIcon && len(out) == 0 {
		return nil, "show_icon: false needs at least one widget in widgets (they are how the person opens the app)"
	}
	if !showIcon && page && !opensTheApp(out, true) {
		return nil, "show_icon: false needs at least one widget that opens the app (every widget says \"opens\": false)"
	}
	return out, ""
}

// opensTheApp: one of the widgets opens the app (it has a page and the widget does not say "opens": false), so the
// app stays reachable from the Apps tab without its icon.
func opensTheApp(widgets []widgetInfo, page bool) bool {
	if !page {
		return false
	}
	for _, w := range widgets {
		if w.opensApp() {
			return true
		}
	}
	return false
}

// opensApp: a tap on the widget opens its app.
func (w widgetInfo) opensApp() bool {
	return w.Opens == nil || *w.Opens
}

// widgetWarnings: what works but will look or behave badly on the phone.
func widgetWarnings(files map[string][]byte, widgets []widgetInfo) []string {
	var out []string
	for _, w := range widgets {
		if !w.opensApp() && w.Open != "/" {
			out = append(out, fmt.Sprintf("widget %s: open %s is ignored, a tap on this widget opens nothing (relay.json page: false or opens: false)", w.ID, w.Open))
		}
		html := string(files[w.Entry])
		if len(files[w.Entry]) > widgetEntryWarnKB<<10 {
			out = append(out, fmt.Sprintf("widget %s: its entry %s is %d KB; widgets load on every visit to the Apps tab, keep them small (under %d KB)", w.ID, w.Entry, len(files[w.Entry])>>10, widgetEntryWarnKB))
		}
		if remoteAssetPattern.MatchString(html) {
			out = append(out, fmt.Sprintf("widget %s: %s loads a script or style from the internet (a CDN); widgets open offline from the phone's cache, keep every file in the app's folder", w.ID, w.Entry))
		}
		css := html
		dir := path.Dir(w.Entry)
		for _, m := range localCSSPattern.FindAllStringSubmatch(html, -1) {
			ref := strings.TrimLeft(m[1], "/")
			if !strings.HasPrefix(m[1], "/") && dir != "." {
				ref = path.Join(dir, ref)
			}
			css += "\n" + string(files[ref])
		}
		if backdropPattern.MatchString(css) {
			out = append(out, fmt.Sprintf("widget %s: its CSS uses backdrop-filter; Relay draws real glass behind every widget, and a CSS blur in a widget makes the Apps tab stutter when it scrolls: remove it and keep the background transparent", w.ID))
		}
		if w.TgEntry != "" {
			tg := files[w.TgEntry]
			if len(tg) > maxWidgetHTML {
				out = append(out, fmt.Sprintf("widget %s: its tg_entry %s is %d bytes; a Telegram widget is at most %d bytes, Relay will not render it", w.ID, w.TgEntry, len(tg), maxWidgetHTML))
			}
			if n := zlibSize(tg); n > telegramZlibLimit {
				out = append(out, fmt.Sprintf("widget %s: Telegram would refuse its tg_entry %s (%d bytes compressed, limit %d)", w.ID, w.TgEntry, n, telegramZlibLimit))
			}
		}
	}
	return out
}

// checkOpenModeAndCard checks relay.json's "open_mode" ("expand" | "fullscreen": what a tap on the app's tiles does by
// default) and "card_height" (points, 240 to 900: the expanded card's height); docs/relay-apps-layout.md.
func checkOpenModeAndCard(doc map[string]json.RawMessage) string {
	if raw, ok := doc["open_mode"]; ok {
		var mode string
		if err := json.Unmarshal(raw, &mode); err != nil || (mode != openModeExpand && mode != openModeFull) {
			return "open_mode must be \"expand\" (a tap expands the tile in place into a card, the default) or \"fullscreen\" (a tap opens the app full screen)"
		}
	}
	if raw, ok := doc["card_height"]; ok {
		var height float64
		if err := json.Unmarshal(raw, &height); err != nil || height < 240 || height > 900 {
			return "card_height must be a number of points from 240 to 900 (the expanded card's height)"
		}
	}
	return ""
}

// manifestOpenMode: the version's relay.json "open_mode" ("" when absent or unreadable).
func manifestOpenMode(files map[string][]byte) string {
	var doc struct {
		OpenMode string `json:"open_mode"`
	}
	if raw, ok := files[manifestFile]; ok && json.Unmarshal(raw, &doc) == nil {
		return doc.OpenMode
	}
	return ""
}

// Background tab capabilities (docs/relay-background-tabs.md §2), in the order the effective list uses.
var backgroundCapabilities = []string{"audio", "keepalive"}

const backgroundListProblem = "background lists audio and/or keepalive (what the app's background tabs, relay.background, may do), e.g. \"background\": [\"audio\"]"

// manifestDocBackground: the effective background capabilities of a relay.json ("background" plus "background_audio":
// true as "audio"), in backgroundCapabilities order, nil for none; or the problem, worded for the bot.
func manifestDocBackground(doc map[string]json.RawMessage) ([]string, string) {
	want := map[string]bool{}
	if raw, ok := doc["background"]; ok {
		var names []string
		if bytes.Equal(bytes.TrimSpace(raw), []byte("null")) || json.Unmarshal(raw, &names) != nil {
			return nil, backgroundListProblem + ": a list of strings"
		}
		for _, name := range names {
			known := false
			for _, c := range backgroundCapabilities {
				known = known || name == c
			}
			if !known {
				return nil, fmt.Sprintf("%s: %q is not one of them", backgroundListProblem, name)
			}
			if want[name] {
				return nil, fmt.Sprintf("%s: %q is listed twice", backgroundListProblem, name)
			}
			want[name] = true
		}
	}
	if raw, ok := doc["background_audio"]; ok {
		var audio *bool
		if json.Unmarshal(raw, &audio) != nil || audio == nil {
			return nil, "background_audio must be true or false (true is the same as \"background\": [\"audio\"])"
		}
		if *audio {
			want["audio"] = true
		}
	}
	var out []string
	for _, c := range backgroundCapabilities {
		if want[c] {
			out = append(out, c)
		}
	}
	return out, ""
}

// manifestBackground: the version's effective background capabilities (nil when none, or relay.json is unreadable).
func manifestBackground(files map[string][]byte) []string {
	var doc map[string]json.RawMessage
	if raw, ok := files[manifestFile]; ok && json.Unmarshal(raw, &doc) == nil {
		list, _ := manifestDocBackground(doc)
		return list
	}
	return nil
}
