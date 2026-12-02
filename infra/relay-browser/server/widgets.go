package main

// Widgets (docs/relay-agent-browser.md, "Widgets"): an app declares its widgets in relay.json at the top of its
// folder; each is a page of the app (its own HTML entry, the app's origin and storage) that the person's Apps tab
// shows inline at S, M or L. The plugin checks the manifest on push (400 bad_manifest, with the exact problem),
// copies a summary of the widgets into the version's info, and answers non-fatal warnings (backdrop-filter, CDN
// scripts and styles, a large entry). The device reads relay.json from the version itself.

import (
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
}

// parseManifest reads relay.json from a version's files. No relay.json: no widgets and no error. A problem is the
// first one found, worded for the bot ("widgets[0].entry widget.html is not in the files").
func parseManifest(files map[string][]byte) ([]widgetInfo, string) {
	raw, ok := files[manifestFile]
	if !ok {
		return nil, ""
	}
	var doc map[string]json.RawMessage
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, "relay.json is not a JSON object: " + err.Error()
	}
	list, ok := doc["widgets"]
	if !ok {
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
		entry := strings.TrimLeft(strings.TrimSpace(*w.Entry), "/")
		if cleanAppPath(entry) != entry {
			return nil, at + ".entry " + entry + " is not a plain relative path"
		}
		if _, ok := files[entry]; !ok {
			return nil, at + ".entry " + entry + " is not in the files"
		}
		if ext := strings.ToLower(path.Ext(entry)); ext != ".html" && ext != ".htm" {
			return nil, at + ".entry " + entry + " must be an .html file"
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
		out = append(out, widgetInfo{ID: *w.ID, Name: name, Entry: entry, Sizes: ordered, Default: def, Open: open, Interactive: interactive})
	}
	return out, ""
}

// widgetWarnings: what works but will look or behave badly on the phone.
func widgetWarnings(files map[string][]byte, widgets []widgetInfo) []string {
	var out []string
	for _, w := range widgets {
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
	}
	return out
}
