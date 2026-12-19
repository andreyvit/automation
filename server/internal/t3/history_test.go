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
