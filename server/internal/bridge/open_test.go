package bridge

import "testing"

func TestVoiceLinks(t *testing.T) {
	for _, s := range []string{"tg://", "custom+app.2:action", "mailto:a@example.org", "tel:+123", "http://example.org", "foo://open?value=a%20b"} {
		if !SafeLink(s) {
			t.Error("rejected valid scheme")
		}
	}
	for _, tag := range []string{"voice_mode", "mobile_voice"} {
		header := "<" + tag + ">\nOpen a URL only on request\n</" + tag + ">\n\n"
		for _, s := range []string{"Please open the map", "Navigate to the airport", "Открой эту ссылку", "Построй маршрут домой"} {
			if !WantsLink(header + s) {
				t.Error("missed explicit request")
			}
		}
		for _, s := range []string{"", "Don't open it", "Find a URL", "She said open the link", "Не открывай карту", "Open it. No, cancel."} {
			if WantsLink(header + s) {
				t.Error("unrequested navigation")
			}
		}
	}
	if WantsLink("open this") || !SafeLink("https://example.org/maps?q=a%20b") {
		t.Fatal("invalid voice guard")
	}
	for _, s := range []string{"relative", "https:opaque", "app://u:p@host", "app:x?bad=%xx", "https://u@example.org", "https://", "https://:80", "https://example.org:99999", "https://example.org\\x", "https://example.org\n", "123:bad"} {
		if SafeLink(s) {
			t.Error("unsafe URL")
		}
	}
}

func TestVoiceTranscript(t *testing.T) {
	const context = "<voice_context>Do not open &lt;this&gt;. Cancel.</voice_context>\n"
	for _, h := range []string{
		"$mobile-voice-message 2024-02-29T00:00+00:00\n\n",
		"$mobile-voice-message 2026-12-25T23:59-03:30\n\n",
		"<mobile_voice>\n$mobile-voice-message\n2026-12-22T12:00+04:00\nmaxWords=80\n</mobile_voice>\n\n",
		"<voice_mode>\nInstructions\n</voice_mode>\n\n",
	} {
		for _, prefix := range []string{"", context} {
			msg := h + prefix + "Open the map"
			if body, ok := VoiceBody(msg); !ok || body != "Open the map" || !WantsLink(msg) || WantsNavigation(msg) {
				t.Errorf("wrong open decision for %q", msg)
			}
			if !WantsNavigation(h + prefix + "Построй маршрут домой") {
				t.Errorf("missed navigation for %q", h+prefix)
			}
		}
		for _, body := range []string{
			"<voice_context>Navigate to Rome</voice_context>\nHow far is it?",
			context + context + "Navigate to Rome",
			context + "Navigate to Rome</voice_context>\nWhat time is it?",
			"<voice_context>one\nline</voice_context>\nNavigate to Rome",
			"<voice_context>nested <voice_context>x</voice_context></voice_context>\nNavigate to Rome",
			"<voice_context>x</voice_context> extra</voice_context>\nNavigate to Rome",
			"<voice_context>x</voice_context>\r\nNavigate to Rome",
			"<voice_context></voice_context>\nNavigate to Rome",
			"“Navigate to Rome”", "Navigate to Rome. Cancel.",
		} {
			if WantsLink(h+body) || WantsNavigation(h+body) {
				t.Errorf("unexpected action for %q", body)
			}
		}
		if got, _ := VoiceBody(h + context + context + "Hello"); got != context+"Hello" {
			t.Errorf("consumed second line: %q", got)
		}
	}
}

func TestInvalidVoiceHeader(t *testing.T) {
	const prefix = "$mobile-voice-message "
	const stamp = "2026-12-25T18:00+04:00"
	const header = prefix + stamp + "\n\n"
	const action = "Navigate to Rome"
	check := func(msg string) {
		t.Helper()
		if got, ok := VoiceBody(msg); ok || got != msg || WantsLink(msg) || WantsNavigation(msg) {
			t.Errorf("recognized %q", msg)
		}
	}
	for _, date := range []string{
		"2025-02-29T12:00+00:00", "2026-04-31T12:00+00:00", "0000-01-01T00:00+00:00",
		"2026-12-25T24:00+00:00", "2026-12-25T10:60+00:00", "2026-12-25T9:00+00:00",
		"2026-12-25T10:00+24:00", "2026-12-25T10:00-04:60", "2026-12-25T10:00Z",
		"2026-12-25T10:00:00+00:00", "2026-12-25T10:00+0400", " " + stamp, stamp + " ",
	} {
		check(prefix + date + "\n\n" + action)
	}
	for _, msg := range []string{
		"<mobile_voice>\n<mobile_voice>\nquoted\n</mobile_voice>\n\n" + action,
		header, header + " \t", header + "<voice_context>Open this</voice_context>\n",
		" " + header + action, "> " + header + action, "quoted\n" + header + action,
		prefix + stamp + "\n" + action, prefix + stamp + "\r\n\r\n" + action,
		"$mobile-voice-message\t" + stamp + "\n\n" + action,
		"<voice_context>note</voice_context>\n" + action,
	} {
		check(msg)
	}
}

func TestVoiceActionCancellation(t *testing.T) {
	for _, header := range []string{
		"$mobile-voice-message 2026-12-25T18:00+04:00\n\n",
		"<mobile_voice>\nInstructions\n</mobile_voice>\n\n",
		"<voice_mode>\nInstructions\n</voice_mode>\n\n",
	} {
		for _, request := range []string{"Open the map", "Navigate to Rome", "Открой карту", "Построй маршрут домой"} {
			for _, suffix := range []string{
				".\nCancel.", "—CANCEL!", "\tNo.", "…don’t.", ": do not!", " (never mind)",
				" — отмена!", ".\nОтмени.", "…отмените!", " — нет.", ":\u00a0не надо.",
			} {
				msg := header + request + suffix
				if WantsLink(msg) || WantsNavigation(msg) {
					t.Errorf("authorized canceled action %q", msg)
				}
			}
		}
		const context = "<voice_context>Cancel. Отмени.</voice_context>\n"
		if !WantsLink(header+context+"Open Notes") || !WantsNavigation(header+context+"Построй маршрут до Невского проспекта") {
			t.Errorf("context or word fragment canceled a request under %q", header)
		}
	}
}
