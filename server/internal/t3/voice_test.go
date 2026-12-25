package t3

import (
	"strings"
	"testing"
)

func TestLegacyHeader(t *testing.T) {
	const phone = "Phone time: 2026-12-21T14:32:06+04:00 (Asia/Tbilisi)."
	const body = "\n\n<playback>one</playback>\n\nПривет 👋\n</mobile_voice>  "
	fill := strings.NewReplacer("{{words}}", "137", "{{phone}}", phone)
	old := fill.Replace(strings.TrimSuffix(legacyVoice, "\n")) + body
	want := fill.Replace(strings.TrimSuffix(compactVoice, "\n")) + body
	if got := compactHeader(old, func() bool { return true }); got != want || !strings.Contains(got, "about 137 words max") || !strings.Contains(got, "Flame, then Acrux.\n"+phone) {
		t.Fatal("wrong replacement")
	}
	if compactHeader(old, func() bool { return false }) != old {
		t.Fatal("skill missing")
	}
	for _, text := range []string{want, body, "quote: " + old, strings.Replace(old, "Phone time:", "extra\nPhone time:", 1)} {
		if compactHeader(text, func() bool { t.Fatal("unnecessary lookup"); return true }) != text {
			t.Fatal("changed context")
		}
	}
}

func TestShortVoiceHeader(t *testing.T) {
	const msg = "<mobile_voice>\n$mobile-voice-message\n2026-12-22T12:00+04:00\nmaxWords=80\n</mobile_voice>\n\nПривет"
	if compactHeader(msg, func() bool { t.Fatal("unexpected skill lookup"); return true }) != msg {
		t.Fatal("changed short voice prompt")
	}
}

func TestVoiceSkillPassthrough(t *testing.T) {
	const msg = "$mobile-voice-message 2026-12-25T18:00+00:00\n\n<voice_context>Previous answer interrupted near ⟦interrupted⟧</voice_context>\nПривет 👋\n  "
	if compactHeader(msg, func() bool { t.Fatal("unexpected skill lookup"); return true }) != msg {
		t.Fatal("changed voice prompt")
	}
}
