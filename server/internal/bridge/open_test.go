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

func TestExplicitPhotoRequest(t *testing.T) {
	h := "<mobile_voice>\nShow recent photos\n</mobile_voice>\n\n"
	for _, s := range []string{"Show recent photos", "Can you look at my last screenshot?", "Посмотри последние фотографии", "Что на последнем скрине?"} {
		if !WantsPhotos(h + s) {
			t.Fatal(s)
		}
	}
	for _, s := range []string{"What time is it?", "I took pictures", "Don't look at my photos", "Read this: \"show my photos\"", "Не открывай фото"} {
		if WantsPhotos(h + s) {
			t.Fatal(s)
		}
	}
}
