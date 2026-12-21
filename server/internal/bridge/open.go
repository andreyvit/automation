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

// Only the user's current spoken request can enable the phone relay.
// A mention in a wrapper, a quote or a retrieved page is insufficient.
var photoRequest = regexp.MustCompile(`(?i)^(?:(?:please|can you|could you|would you|пожалуйста|можешь|можете)[, ]+)*(?:show|look at|check|find|read|inspect|analy[sz]e|describe|fetch|get|pull up|open|take a look at|what(?:'s| is) (?:in|on)|покажи|посмотри|глянь|найди|открой|прочитай|проверь|опиши|что на)[ ,:]+(?:(?:me|at|my|the|on|phone|iphone|last|latest|recent|newest|few|first|ten|five|three|two|[0-9]+|мне|на|с|мо[а-яё]*|последн[а-яё]*|свеж[а-яё]*|недавн[а-яё]*|пару|три|два|пять)[ ,]+)*(?:\b(?:photos?|pictures?|screenshots?|camera roll|images?|pics?)\b|фото[а-яё]*|сним[а-яё]*|скрин[а-яё]*|картин[а-яё]*)`)

func WantsPhotos(text string) bool {
	body, ok := VoiceBody(text)
	return ok && photoRequest.MatchString(body) && !negative.MatchString(body) && !strings.ContainsAny(body, "\"«»“”")
}
