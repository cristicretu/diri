package main

import (
	"context"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func TestEchoSuppressionSelfChatAndMentions(t *testing.T) {
	dir := t.TempDir()
	var emitted []IncomingEvent
	c, err := NewWAClient(context.Background(), dir, func(ev IncomingEvent) {
		emitted = append(emitted, ev)
	})
	if err != nil {
		t.Fatalf("NewWAClient: %v", err)
	}
	defer c.Close()

	me := types.NewJID("15551110000", types.DefaultUserServer)
	c.wa.Store.ID = &me
	friend := types.NewJID("15552220000", types.DefaultUserServer)
	group := types.NewJID("120363000000@g.us", "")
	group.Server = types.GroupServer
	group.User = "120363000000"

	mkMsg := func(id string, chat, sender types.JID, isGroup, fromMe bool, msg *waE2E.Message) *events.Message {
		return &events.Message{
			Info: types.MessageInfo{
				MessageSource: types.MessageSource{
					Chat:     chat,
					Sender:   sender,
					IsFromMe: fromMe,
					IsGroup:  isGroup,
				},
				ID:        id,
				Timestamp: time.Now(),
			},
			Message: msg,
		}
	}

	// 1. Casual outgoing text to a friend MUST NOT emit.
	c.ingestLiveMessage(mkMsg("m-casual", friend, me, false, true, &waE2E.Message{Conversation: proto.String("hey want lunch?")}))
	if len(emitted) != 0 {
		t.Fatalf("casual outgoing DM should not emit, got %+v", emitted)
	}

	// 2. Human-typed message in "Message Yourself" emits message.self with IsSelfChat=true.
	c.ingestLiveMessage(mkMsg("m-self", me, me, false, true, &waE2E.Message{Conversation: proto.String("fix the sidebar layout")}))
	if len(emitted) != 1 || emitted[0].EventType != "message.self" || !emitted[0].IsSelfChat || !emitted[0].IsFromMe {
		t.Fatalf("expected message.self with IsSelfChat=true, got %+v", emitted)
	}

	// 3. Agent echo in self-chat (recorded pre-send or by ID) MUST be suppressed!
	c.echo.RememberPending(me.String(), "Fixed in commit abc123")
	c.ingestLiveMessage(mkMsg("m-echo-1", me, me, false, true, &waE2E.Message{Conversation: proto.String("Fixed in commit abc123")}))
	c.echo.RememberID("m-echo-2")
	c.ingestLiveMessage(mkMsg("m-echo-2", me, me, false, true, &waE2E.Message{Conversation: proto.String("@diri something")}))
	if len(emitted) != 1 {
		t.Fatalf("expected agent echoes to be suppressed, got %d events: %+v", len(emitted), emitted)
	}

	// 4. Owner typing @diri in a group emits message.self with IsSelfChat=false.
	c.ingestLiveMessage(mkMsg("m-grp-cmd", group, me, true, true, &waE2E.Message{Conversation: proto.String("@diri run tests")}))
	if len(emitted) != 2 || emitted[1].EventType != "message.self" || emitted[1].IsSelfChat || !emitted[1].IsGroup {
		t.Fatalf("expected owner @diri in group to emit message.self, got %+v", emitted)
	}

	// 5. Friend natively @mentioning me in a group emits message.mention with MentionedMe=true.
	c.ingestLiveMessage(mkMsg("m-mention", group, friend, true, false, &waE2E.Message{
		ExtendedTextMessage: &waE2E.ExtendedTextMessage{
			Text: proto.String("@15551110000 check the build"),
			ContextInfo: &waE2E.ContextInfo{
				MentionedJID: []string{me.String()},
			},
		},
	}))
	if len(emitted) != 3 || emitted[2].EventType != "message.mention" || !emitted[2].MentionedMe || emitted[2].IsFromMe {
		t.Fatalf("expected native group mention event, got %+v", emitted)
	}
}
