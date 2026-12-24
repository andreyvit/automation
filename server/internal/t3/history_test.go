package t3

import (
	"strconv"
	"testing"
	"time"
)

func TestHumanHistory(t *testing.T) {
	var p projection
	p.Thread.ID = "one"
	at := time.Now()
	add := func(id, role, text string) {
		p.Messages = append(p.Messages, transcriptMessage{ID: id, ThreadID: "one", Role: role, CreatedBy: "user", Text: text, CreatedAt: at})
	}
	for i := 0; i < 25; i++ {
		add(strconv.Itoa(i), "user", "old")
	}
	add("u", "user", "<voice_mode>\nReply for eyes-free listening. Other instructions\n</voice_mode>\n\nHello")
	add("c", "assistant", "commentary")
	add("a", "assistant", "final")
	add("s", "user", "cron")
	p.Messages[len(p.Messages)-1].ScheduledTaskID = "scheduled"
	add("agent", "user", "agent")
	p.Messages[len(p.Messages)-1].CreatedBy = "agent"
	add("other", "user", "private")
	p.Messages[len(p.Messages)-1].ThreadID = "other"
	p.Runs = []run{{ThreadID: "one", ID: "r", UserMessageID: "u", Status: "completed"}}
	for _, id := range []string{"a", "c"} {
		item := turnItem{MessageID: id, ThreadID: "one", RunID: "r", Type: "assistant_message", Status: "completed", Phase: "final_answer"}
		if id == "c" {
			item.Phase = "commentary"
		}
		p.TurnItems = append(p.TurnItems, item)
	}
	out := p.history()
	if len(out) != 20 || out[18].Text != "Hello" || out[19].Text != "final" || out[19].Role != "assistant" {
		t.Fatal(out)
	}
}

func TestOlderConversationItems(t *testing.T) {
	var p projection
	p.Thread.ID = "t"
	p.Runs = []run{{ID: "r", ThreadID: "t", UserMessageID: "u", Status: "completed"}}
	u := historyItem{turnItem: turnItem{ThreadID: "t", RunID: "r", MessageID: "u", Type: "user_message", Text: "<mobile_voice>\nprivate runKey\n</mobile_voice>\n\nQuestion"}, CreatedBy: "user", UpdatedAt: time.Now()}
	p.addHistoryItem(u)
	p.addHistoryItem(u)
	u.MessageID = "schedule"
	u.ScheduledTaskID = "scheduled"
	p.addHistoryItem(u)
	p.addHistoryItem(historyItem{turnItem: turnItem{ThreadID: "t", RunID: "r", MessageID: "a", Type: "assistant_message", Status: "completed", Text: "Answer"}, StartedAt: u.UpdatedAt.Add(time.Second)})
	got := p.history()
	if len(got) != 2 || got[0].Text != "Question" || got[1].Text != "Answer" {
		t.Fatal("older message filtering")
	}
}

func TestMobileScreenOnlyWakeup(t *testing.T) {
	var p projection
	p.Thread.ID = "t"
	p.Runs = []run{{ID: "r", ThreadID: "t", UserMessageID: "u", Status: "completed"}}
	at := time.Now()
	p.Messages = []transcriptMessage{{ThreadID: "t", ID: "u", Role: "user", CreatedBy: "user", CreatedAt: at, Text: "Question"}}
	item := func(n int64, text string) turnItem {
		return turnItem{Type: "assistant_message", ThreadID: "t", RunID: "r", MessageID: strconv.Itoa(int(n)), Ordinal: n, Text: text, Status: "completed", Phase: "final_answer"}
	}
	first, second, last := item(1, "First."), item(3, "Second."), item(4, "\n\n<screen_only>Details</screen_only>")
	for _, change := range []func(*turnItem){func(i *turnItem) { i.ThreadID = "other" }, func(i *turnItem) { i.RunID = "other" }, func(i *turnItem) { i.Delivery = "async" }, func(i *turnItem) { i.ParentItemID = "child" }, func(i *turnItem) { i.Streaming = true }, func(i *turnItem) { i.Phase = "commentary" }} {
		x := item(2, "Excluded")
		change(&x)
		p.TurnItems = append(p.TurnItems, x)
	}
	p.TurnItems = append(p.TurnItems, last, second, first, first)
	p.Messages = append(p.Messages, transcriptMessage{ThreadID: "t", ID: last.MessageID, Role: "assistant", CreatedAt: at, Text: last.Text})
	want := "First.\n\nSecond.\n\n<screen_only>Details</screen_only>"
	got, err := p.runResult("t", "r", true)
	if err != nil || got.Text != want {
		t.Fatalf("%q %v", got.Text, err)
	}
	if h := p.history(); len(h) != 2 || h[1].Text != want {
		t.Fatal(h)
	}
	if plain, _ := p.result("t", "r"); plain.Text != last.Text {
		t.Fatal("changed non-mobile reply")
	}
	if got := mobileAnswer(p.TurnItems, second); got != "Second." {
		t.Fatal(got)
	}
}
