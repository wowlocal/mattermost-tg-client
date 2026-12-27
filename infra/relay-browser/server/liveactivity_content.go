package main

// The Live Activity's content (docs/relay-live-activity.md, "Review and decisions" 9 and 10), as the server pushes
// it: activityContent mirrors RelayBrowserKit's `RelayActivityContent` key for key (short keys, integer epoch
// seconds, every key always present), and its texts are cut by UTF-8 bytes as the Swift side cuts them. The shared
// test vectors (testdata/activity_push_vectors.json, a copy of RelayBrowserKit's
// Tests/RelayBrowserKitTests/Resources/activity_push_vectors.json) are decoded by both.

import (
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"
)

// The content's states (RelayActivityContent.State's raw values).
const (
	actWorking    = "working"
	actPaused     = "paused"
	actCloud      = "cloud"
	actNeeds      = "needs"
	actConfirm    = "confirm"
	actDone       = "done"
	actBackground = "bg"
)

var activityStates = map[string]bool{actWorking: true, actPaused: true, actCloud: true, actNeeds: true, actConfirm: true, actDone: true, actBackground: true}

type activityContent struct {
	State          string `json:"s"`
	Account        string `json:"a"`
	Task           string `json:"t"`
	Bot            string `json:"b"`
	Icon           string `json:"i"`
	Steps          int    `json:"n"`
	Started        int64  `json:"st"`
	Stopped        int64  `json:"sp"`
	More           int    `json:"m"`
	BackgroundTabs int    `json:"bg"`
	Playing        bool   `json:"pl"`
	Lang           string `json:"l"`
	LockDetails    bool   `json:"ld"`
	Updated        int64  `json:"u"`
	Title          string `json:"ti"`
	Site           string `json:"si"`
	Step           string `json:"x"`
	Message        string `json:"ms"`
	Summary        string `json:"su"`
}

// The byte budgets (RelayActivityContent.Limit).
const (
	actLimitID      = 128
	actLimitBot     = 48
	actLimitIcon    = 16
	actLimitTitle   = 96
	actLimitSite    = 64
	actLimitStep    = 140
	actLimitMessage = 240
	actLimitSummary = 64
)

// normalized: the content as RelayActivityContent's initializer leaves it (known state, ru or en, no negatives,
// every text within its budget).
func (c activityContent) normalized() activityContent {
	if !activityStates[c.State] {
		c.State = actWorking
	}
	if c.Lang != "en" {
		c.Lang = "ru"
	}
	c.Account = truncateBytes(c.Account, actLimitID)
	c.Task = truncateBytes(c.Task, actLimitID)
	c.Bot = truncateBytes(c.Bot, actLimitBot)
	c.Icon = truncateBytes(c.Icon, actLimitIcon)
	c.Steps = max(0, c.Steps)
	c.Started = max(0, c.Started)
	c.Stopped = max(0, c.Stopped)
	c.More = max(0, c.More)
	c.BackgroundTabs = max(0, c.BackgroundTabs)
	c.Updated = max(0, c.Updated)
	c.Title = truncateBytes(c.Title, actLimitTitle)
	c.Site = truncateBytes(c.Site, actLimitSite)
	c.Step = truncateBytes(c.Step, actLimitStep)
	c.Message = truncateBytes(c.Message, actLimitMessage)
	c.Summary = truncateBytes(c.Summary, actLimitSummary)
	return c
}

// sameView: the two contents show the same (`updated` aside), RelayActivityModel.differs negated.
func (c activityContent) sameView(o activityContent) bool {
	c.Updated, o.Updated = 0, 0
	return c == o
}

func (c activityContent) wantsPerson() bool { return c.State == actNeeds || c.State == actConfirm }

// botOf: the bot user id of a task id (`<bot>/<task>`).
func botOf(task string) string {
	bot, _, _ := strings.Cut(task, "/")
	return bot
}

// truncateBytes cuts text to at most n UTF-8 bytes on a character boundary, ending in «…» when it was cut
// (RelayActivityContent.truncate).
func truncateBytes(text string, n int) string {
	if len(text) <= n {
		return text
	}
	const ellipsis = "…"
	budget := n - len(ellipsis)
	if budget <= 0 {
		return ""
	}
	used := 0
	var b strings.Builder
	for _, r := range text {
		size := utf8.RuneLen(r)
		if size < 0 {
			size = 3 // U+FFFD
		}
		if used+size > budget {
			break
		}
		used += size
		b.WriteRune(r)
	}
	return strings.TrimFunc(b.String(), func(r rune) bool { return r == ' ' || r == '\t' || unicode.Is(unicode.Zs, r) }) + ellipsis
}

// firstLine: the first non-empty line of a text, trimmed (RelayActivityContent.firstLine).
func firstLine(text string) string {
	for _, line := range strings.FieldsFunc(text, func(r rune) bool { return r == '\n' || r == '\r' }) {
		if s := strings.TrimSpace(line); s != "" {
			return s
		}
	}
	return ""
}

// MARK: Relay's own words (AgentStrings), the few the server needs

// activityNeedsYou: the alert's title, «Виталику нужны вы» / "Vitalik needs you".
func activityNeedsYou(bot, lang string) string {
	if lang == "en" {
		return bot + " needs you"
	}
	dative := ruDative(bot)
	if dative == bot {
		return bot + ": нужны вы"
	}
	return dative + " нужны вы"
}

// activityOpenRelay: the alert's body.
func activityOpenRelay(lang string) string {
	if lang == "en" {
		return "Open Relay"
	}
	return "Откройте Relay"
}

// ruDative: a Russian first name in the dative («Виталик» → «Виталику»); anything else as it is
// (AgentStrings.ruDative).
func ruDative(name string) string {
	trimmed := strings.TrimSpace(name)
	if trimmed == "" || strings.Contains(trimmed, " ") {
		return trimmed
	}
	for _, r := range trimmed {
		if !(r >= 0x0400 && r <= 0x04FF || r == '-') {
			return trimmed
		}
	}
	irregular := map[string]string{"Павел": "Павлу", "Пётр": "Петру", "Петр": "Петру", "Лев": "Льву",
		"Любовь": "Любови", "Нинель": "Нинель", "Адель": "Адель"}
	if form, ok := irregular[trimmed]; ok {
		return form
	}
	runes := []rune(trimmed)
	last := runes[len(runes)-1]
	stem := string(runes[:len(runes)-1])
	switch last {
	case 'й', 'ь':
		return stem + "ю"
	case 'а':
		return stem + "е"
	case 'я':
		if strings.HasSuffix(stem, "и") {
			return stem + "и"
		}
		return stem + "е"
	case 'о', 'е', 'и', 'ы', 'у', 'ю', 'э', 'ё':
		return trimmed
	}
	return trimmed + "у"
}

// summaryText: «✓ 14 шагов · 2 мин» (AgentProgressBlock.summaryText), for a finished progress post without its own
// summary.
func summaryText(steps int, seconds float64, lang, state string) string {
	secs := max(0, int(seconds+0.5))
	var duration string
	if secs < 60 {
		duration = fmt.Sprintf("%d с", secs)
		if lang != "ru" {
			duration = fmt.Sprintf("%d s", secs)
		}
	} else {
		minutes := int(float64(secs)/60.0 + 0.5)
		duration = fmt.Sprintf("%d мин", minutes)
		if lang != "ru" {
			duration = fmt.Sprintf("%d min", minutes)
		}
	}
	var count, mark string
	if lang == "ru" {
		n10, n100 := steps%10, steps%100
		word := "шагов"
		if n10 == 1 && n100 != 11 {
			word = "шаг"
		} else if n10 >= 2 && n10 <= 4 && !(n100 >= 12 && n100 <= 14) {
			word = "шага"
		}
		count = fmt.Sprintf("%d %s", steps, word)
		mark = map[string]string{"failed": "⚠️ Ошибка", "stopped": "■ Остановлено"}[state]
	} else {
		count = fmt.Sprintf("%d step", steps)
		if steps != 1 {
			count += "s"
		}
		mark = map[string]string{"failed": "⚠️ Failed", "stopped": "■ Stopped"}[state]
	}
	if mark == "" {
		mark = "✓"
	}
	return mark + " " + count + " · " + duration
}
