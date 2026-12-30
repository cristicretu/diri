package main

import (
	"context"
	"testing"
	"time"

	"github.com/gotd/td/tg"
)

func TestTelegramEchoSuppressionSelfChatAndMentions(t *testing.T) {
	dir := t.TempDir()
	var emitted []IncomingEvent
	c, err := NewTGClient(context.Background(), dir, func(ev IncomingEvent) {
		emitted = append(emitted, ev)
	})
	if err != nil {
		t.Fatalf("NewTGClient: %v", err)
	}
	defer c.Close()
	c.selfID = 1001

	now := int(time.Now().Unix())
	entities := tg.Entities{
		Users: map[int64]*tg.User{
			1001: {ID: 1001, FirstName: "Me"},
			2002: {ID: 2002, FirstName: "Alex"},
		},
		Chats: map[int64]*tg.Chat{
			3003: {ID: 3003, Title: "Dev Squad"},
		},
	}

	// 1. Casual outgoing DM to Alex must NOT emit.
	c.storeTGMessage(entities, &tg.Message{
		ID: 1, Out: true, PeerID: &tg.PeerUser{UserID: 2002}, Date: now, Message: "on my way",
	}, true)
	if len(emitted) != 0 {
		t.Fatalf("casual outgoing DM should not emit: %+v", emitted)
	}

	// 2. Saved Messages (chatID == selfID) emits message.self with IsSelfChat=true.
	c.storeTGMessage(entities, &tg.Message{
		ID: 2, Out: true, PeerID: &tg.PeerUser{UserID: 1001}, Date: now, Message: "refactor the parser",
	}, true)
	if len(emitted) != 1 || emitted[0].EventType != "message.self" || !emitted[0].IsSelfChat || !emitted[0].IsFromMe {
		t.Fatalf("expected Saved Messages message.self, got %+v", emitted)
	}

	// 3. Agent echo suppressed by pre-send fingerprint and by ID.
	c.echo.RememberPending("1001", "Done — tests pass")
	c.storeTGMessage(entities, &tg.Message{
		ID: 3, Out: true, PeerID: &tg.PeerUser{UserID: 1001}, Date: now, Message: "Done — tests pass",
	}, true)
	c.echo.RememberID("1001", "4")
	c.storeTGMessage(entities, &tg.Message{
		ID: 4, Out: true, PeerID: &tg.PeerUser{UserID: 1001}, Date: now, Message: "@diri hi",
	}, true)
	if len(emitted) != 1 {
		t.Fatalf("expected echoes suppressed, got %+v", emitted)
	}

	// 4. Native @mention in group from Alex emits message.mention.
	c.storeTGMessage(entities, &tg.Message{
		ID: 5, Out: false, Mentioned: true, PeerID: &tg.PeerChat{ChatID: 3003}, FromID: &tg.PeerUser{UserID: 2002}, Date: now, Message: "@giga check PR #1805",
	}, true)
	if len(emitted) != 2 || emitted[1].EventType != "message.mention" || !emitted[1].MentionedMe || emitted[1].SenderID != "2002" {
		t.Fatalf("expected message.mention from Alex, got %+v", emitted)
	}
}
