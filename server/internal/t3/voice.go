package t3

import (
	"context"
	_ "embed"
	"regexp"
	"strings"
)

// Match complete Swift boilerplate. Never consume additional header context.
//
//go:embed legacy-voice.txt
var legacyVoice string

//go:embed compact-voice.txt
var compactVoice string

var legacyPattern = func() *regexp.Regexp {
	q := regexp.QuoteMeta(strings.TrimSuffix(legacyVoice, "\n"))
	q = strings.Replace(q, regexp.QuoteMeta("{{words}}"), `([1-9][0-9]*)`, 1)
	q = strings.Replace(q, regexp.QuoteMeta("{{phone}}"), `(Phone time: [0-9T:+Z.-]+ \([A-Za-z0-9_+./-]+\)\.)`, 1)
	return regexp.MustCompile("^" + q)
}()

func compactHeader(text string, available func() bool) string {
	m := legacyPattern.FindStringSubmatch(text)
	if m == nil || !available() {
		return text
	}
	return strings.NewReplacer("{{words}}", m[1], "{{phone}}", m[2]).Replace(strings.TrimSuffix(compactVoice, "\n")) + text[len(m[0]):]
}

// Only the destination's machine catalog counts. The compact instruction
// includes a direct file fallback for providers with cached skill lists.
func (ws *socket) voiceSkill(ctx context.Context) bool {
	var cfg struct {
		Providers []struct {
			Enabled bool
			Skills  []struct {
				Name, Path string
				Enabled    bool
			}
		}
	}
	if ws.call(ctx, "server.getConfig", object{}, &cfg) != nil {
		return false
	}
	for _, p := range cfg.Providers {
		for _, s := range p.Skills {
			if p.Enabled && s.Enabled && s.Name == "mobile-voice-message" && strings.HasSuffix(s.Path, "/env/skills/mobile-voice-message/SKILL.md") {
				return true
			}
		}
	}
	return false
}
