package main

import (
	"encoding/json"
	"fmt"
	"net/url"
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

// evalSiteAllowed: whether a task's page URL (or, when it is unknown, its site) is one the server's EvalAllowedSites
// patterns allow: the same host[:port] rule the device and the cloud executor apply to eval_allowed_sites. The
// trusted eval grant (Always Allow) only stands on an allowed site.
func evalSiteAllowed(patterns []string, site, pageURL string) bool {
	if len(patterns) == 0 {
		return false
	}
	host, port := "", ""
	if u, err := url.Parse(strings.TrimSpace(pageURL)); err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Hostname() != "" {
		host = strings.ToLower(u.Hostname())
		if p := u.Port(); p != "" {
			port = p
		} else if u.Scheme == "https" {
			port = "443"
		} else {
			port = "80"
		}
	} else if site != "" {
		host = strings.ToLower(strings.Trim(site, "[]"))
	}
	if host == "" {
		return false
	}
	for _, pattern := range patterns {
		if sitePatternMatches(pattern, host, port) {
			return true
		}
	}
	return false
}

func sitePatternMatches(pattern, host, port string) bool {
	if pattern == "*" {
		return true
	}
	phost, pport := pattern, ""
	if strings.HasPrefix(pattern, "[") {
		end := strings.Index(pattern, "]")
		if end < 0 {
			return false
		}
		phost = pattern[1:end]
		if rest := pattern[end+1:]; strings.HasPrefix(rest, ":") {
			pport = rest[1:]
		} else if rest != "" {
			return false
		}
	} else if h, p, ok := strings.Cut(pattern, ":"); ok {
		phost, pport = h, p
	}
	if pport != "" && pport != port {
		return false
	}
	if strings.HasPrefix(phost, "*.") {
		base := phost[2:]
		return strings.HasSuffix(host, "."+base) && host != base
	}
	return host == phost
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

// evalNote is the line posted after an eval: "Ran 14 lines of JavaScript on localhost:3000 — allowed once", in the
// conversation's language (lang "ru": «JavaScript на localhost:3000 (14 строк) — разрешено один раз»). Empty when the
// result says nothing about the person's answer (no client answered, the browser was not allowed), and for a bot the
// person always allows: they chose not to be asked, and a note per run was most of the chat (vitalik review
// 2026-12-21: 50 "always allowed" notes in five days, up to seven in a row). codeLines counts the bot's code, for
// results that do not say.
func evalNote(codeLines int, res json.RawMessage, lang string) string {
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
	if result.Approval == "trusted" {
		return ""
	}
	if lang == "ru" {
		lines := ruLines(result.Lines)
		switch result.Approval {
		case "once":
			return fmt.Sprintf("JavaScript на %s (%s) — разрешено один раз", site, lines)
		case "site":
			return fmt.Sprintf("JavaScript на %s (%s) — разрешено на этом сайте", site, lines)
		case "denied":
			return fmt.Sprintf("JavaScript на %s (%s) — не разрешено", site, lines)
		case "refused":
			return fmt.Sprintf("JavaScript на %s (%s) — отказ: на этом сайте скрипты запрещены", site, lines)
		}
		return ""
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
	case "denied":
		return fmt.Sprintf("Asked to run %s of JavaScript on %s — not allowed", lines, site)
	case "refused":
		return fmt.Sprintf("Asked to run %s of JavaScript on %s — refused, the site is not allowed for scripts", lines, site)
	}
	return ""
}

// ruLines: «1 строка», «3 строки», «14 строк».
func ruLines(n int) string {
	switch {
	case n%10 == 1 && n%100 != 11:
		return fmt.Sprintf("%d строка", n)
	case n%10 >= 2 && n%10 <= 4 && (n%100 < 12 || n%100 > 14):
		return fmt.Sprintf("%d строки", n)
	}
	return fmt.Sprintf("%d строк", n)
}
