package bridge

import "testing"

func TestVoiceLinks(t *testing.T) {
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
	for _, s := range []string{"http://example.org", "https://u@example.org", "https://", "https://:80", "https://example.org:99999", "https://example.org\\x", "https://example.org\n", "javascript:foo"} {
		if SafeLink(s) {
			t.Error("unsafe URL")
		}
	}
}
