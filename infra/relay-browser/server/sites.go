package main

import (
	"encoding/json"
	"fmt"
	"strings"
)

func sprintf(format string, args ...any) string { return fmt.Sprintf(format, args...) }

// parseSites reads EvalAllowedSites: host patterns separated by commas or new lines, lower-cased, without a scheme
// or path, duplicates and blanks dropped. The client matches them against the page's origin:
//
//	localhost       that host on any port
//	localhost:3000  that host and port
//	*.example.com   subdomains of example.com, not example.com itself
//	app.example.com that host only (any port)
//	*               every site
func parseSites(raw string) []string {
	var sites []string
	seen := map[string]bool{}
	for _, field := range strings.FieldsFunc(raw, func(r rune) bool { return r == ',' || r == '\n' || r == '\r' }) {
		site := strings.ToLower(strings.TrimSpace(field))
		if _, rest, ok := strings.Cut(site, "://"); ok {
			site = rest
		}
		if i := strings.IndexAny(site, "/?#"); i >= 0 {
			site = site[:i]
		}
		if site != "*" {
			site = strings.TrimSuffix(site, ".")
			if !validSite(site) {
				continue
			}
		}
		if seen[site] {
			continue
		}
		seen[site] = true
		sites = append(sites, site)
	}
	return sites
}

func validSite(site string) bool {
	host, port := site, ""
	if strings.HasPrefix(site, "[") { // [::1] or [::1]:8080
		end := strings.Index(site, "]")
		if end < 0 {
			return false
		}
		host, port = site[:end+1], strings.TrimPrefix(site[end+1:], ":")
		if site[end+1:] != "" && !strings.HasPrefix(site[end+1:], ":") {
			return false
		}
	} else if h, p, ok := strings.Cut(site, ":"); ok {
		host, port = h, p
		if port == "" {
			return false
		}
	}
	for _, c := range port {
		if c < '0' || c > '9' {
			return false
		}
	}
	host = strings.TrimPrefix(host, "*.")
	if host == "" || strings.ContainsAny(host, " \t*@") {
		return false
	}
	return true
}

// evalNote is the line posted after an eval: "Ran 14 lines of JavaScript on localhost:3000 — allowed once". Empty
// when the result says nothing about the person's answer (no client answered, the browser was not allowed).
// codeLines counts the bot's code, for results that do not say.
func evalNote(codeLines int, res json.RawMessage) string {
	var result struct {
		Origin   string `json:"origin"`
		Lines    int    `json:"lines"`
		Approval string `json:"approval"`
	}
	if json.Unmarshal(res, &result) != nil || result.Approval == "" {
		return ""
	}
	if result.Lines <= 0 {
		result.Lines = max(1, codeLines)
	}
	site := result.Origin
	if _, rest, ok := strings.Cut(site, "://"); ok {
		site = rest
	}
	if site == "" {
		site = "the page"
	}
	lines := fmt.Sprintf("%d lines", result.Lines)
	if result.Lines == 1 {
		lines = "1 line"
	}
	switch result.Approval {
	case "once":
		return fmt.Sprintf("Ran %s of JavaScript on %s — allowed once", lines, site)
	case "site":
		return fmt.Sprintf("Ran %s of JavaScript on %s — allowed on this site", lines, site)
	case "trusted":
		return fmt.Sprintf("Ran %s of JavaScript on %s — always allowed", lines, site)
	case "denied":
		return fmt.Sprintf("Asked to run %s of JavaScript on %s — not allowed", lines, site)
	case "refused":
		return fmt.Sprintf("Asked to run %s of JavaScript on %s — refused, the site is not allowed for scripts", lines, site)
	}
	return ""
}
