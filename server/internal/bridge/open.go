package bridge

import (
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// SafeLink validates a handoff, never fetching or logging the target.
func SafeLink(raw string) bool {
	if !utf8.ValidString(raw) || len(raw) > 4096 || strings.ContainsAny(raw, `\"<>^|{}`+string(rune(96))) || strings.IndexFunc(raw, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }) >= 0 {
		return false
	}
	if _, err := url.PathUnescape(raw); err != nil {
		return false
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme == "" || ((u.Scheme == "http" || u.Scheme == "https") && u.Hostname() == "") || u.User != nil || strings.HasSuffix(u.Host, ":") {
		return false
	}
	if u.Port() != "" {
		n, err := strconv.Atoi(u.Port())
		if err != nil || n < 1 || n > 65535 {
			return false
		}
	}
	return true
}

func VoiceBody(text string) (string, bool) {
	for _, tag := range []string{"mobile_voice", "voice_mode"} {
		if strings.HasPrefix(text, "<"+tag+">\n") {
			_, body, ok := strings.Cut(text, "\n</"+tag+">\n\n")
			if ok {
				return strings.TrimSpace(body), true
			}
		}
	}
	return text, false
}

// A tool call alone is insufficient. Only direct requests in the user's
// voice body qualify. Unrecognized phrasing still gets the normal reply.
var openRequest = regexp.MustCompile(`(?i)^(?:(?:please|can you|could you|would you|пожалуйста|можешь|можете)[, ]+)*(?:open|launch|navigate(?: me)? to|take me to|start navigation to|give me directions to|открой(?:те)?|запусти(?:те)?|проложи(?:те)? маршрут|построй(?:те)? маршрут|довези меня|веди меня)[ ,:]+\S`)
var negative = regexp.MustCompile(`(?i)(?:^|[ ,.;])(?:do not|don['’]t|never|not|не|нет|отмена|cancel)(?:[ ,.!?]|$)`)

func WantsLink(text string) bool {
	body, voice := VoiceBody(text)
	return voice && openRequest.MatchString(body) && !negative.MatchString(body)
}
