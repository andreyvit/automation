package bridge

import (
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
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

// Go's time parser alone accepts single-digit hours, zone hour 24 and zone minute 60.
var voiceHeader = regexp.MustCompile(`^\$mobile-voice-message ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2})[+-](?:[01][0-9]|2[0-3]):[0-5][0-9]\n\n`)

// VoiceBody extracts the transcript for history and action checks only.
func VoiceBody(text string) (string, bool) {
	body, ok := VerbatimVoiceBody(text)
	if ok {
		body = strings.TrimSpace(body)
	}
	return body, ok
}

// VerbatimVoiceBody removes recognized voice headers and playback context
// without trimming the transcript saved in private diagnostics.
func VerbatimVoiceBody(text string) (string, bool) {
	if m := voiceHeader.FindStringSubmatch(text); m != nil {
		if t, err := time.Parse("2006-01-02T15:04", m[1]); err != nil || t.Year() == 0 {
			return text, false
		}
		return transcript(text, text[len(m[0]):])
	}
	for _, tag := range []string{"mobile_voice", "voice_mode"} {
		if rest, found := strings.CutPrefix(text, "<"+tag+">"); found && strings.HasPrefix(rest, "\n") {
			header, body, ok := strings.Cut(rest, "\n</"+tag+">\n\n")
			if ok && !voiceMarkup.MatchString(header) {
				return transcript(text, body)
			}
		}
	}
	return text, false
}

func transcript(original, body string) (string, bool) {
	// Swift escapes angle brackets in playback excerpts. Consume one
	// complete line only, leaving quoted markup in the transcript intact.
	if rest, ok := strings.CutPrefix(body, "<voice_context>"); ok {
		note, tail, found := strings.Cut(rest, "</voice_context>\n")
		if found && strings.TrimSpace(note) != "" && !strings.ContainsAny(note, "<>\r\n") {
			body = tail
		}
	}
	if strings.TrimSpace(body) == "" {
		return original, false
	}
	return body, true
}

// A tool call alone is insufficient. Only direct requests in the user's
// voice body qualify. Unrecognized phrasing still gets the normal reply.
var openRequest = regexp.MustCompile(`(?i)^(?:(?:please|can you|could you|would you|пожалуйста|можешь|можете)[, ]+)*(?:open|launch|navigate(?: me)? to|take me to|start navigation to|give me directions to|открой(?:те)?|запусти(?:те)?|проложи(?:те)? маршрут|построй(?:те)? маршрут|довези меня|веди меня)[ ,:]+\S`)

// Go's \b only recognizes ASCII word characters. Keep Cyrillic letters
// and combining marks inside words, but allow any punctuation or whitespace.
var negative = regexp.MustCompile(`(?i)(?:^|[^\p{L}\p{M}\p{N}_])(?:cancel|don['’]?t|never|no|not|не|нет|отмена|отмени(?:те|ть)?)(?:[^\p{L}\p{M}\p{N}_]|$)`)

// A second or unmatched wrapper can make quoted playback look like a command.
var voiceMarkup = regexp.MustCompile(`</?(?:voice_context|mobile_voice|voice_mode)>`)

func wantsAction(text string, request *regexp.Regexp) bool {
	body, voice := VoiceBody(text)
	return voice && request.MatchString(body) && !negative.MatchString(body) && !voiceMarkup.MatchString(body)
}

func WantsLink(text string) bool {
	return wantsAction(text, openRequest)
}
