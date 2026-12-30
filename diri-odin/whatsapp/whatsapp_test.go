package main

import (
	"bytes"
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestStoreFTSAndContext(t *testing.T) {
	dir := t.TempDir()
	st, err := OpenMessageStore(filepath.Join(dir, "messages.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	chat := "15551234567@s.whatsapp.net"
	if err := st.UpsertContact(chat, "15551234567", "Alex Rivera", "Alex", ""); err != nil {
		t.Fatalf("upsert contact: %v", err)
	}
	if err := st.UpsertChat(chat, "Alex Rivera", false, 1700000100, 1); err != nil {
		t.Fatalf("upsert chat: %v", err)
	}

	msgs := []StoredMessage{
		{Message: Message{ID: "m1", ChatJID: chat, SenderJID: chat, SenderName: "Alex Rivera", Content: "Hey, are we still on for ramen tonight?", Timestamp: 1700000001}},
		{Message: Message{ID: "m2", ChatJID: chat, SenderJID: "me@s.whatsapp.net", SenderName: "Me", Content: "Yes! Sending the invoice zip now", Timestamp: 1700000050, IsFromMe: true}},
		{Message: Message{ID: "m3", ChatJID: chat, SenderJID: chat, SenderName: "Alex Rivera", Caption: "Screenshot of the concert tickets", MediaType: "image", MimeType: "image/png", Filename: "tickets.png", Timestamp: 1700000100}},
	}
	for _, m := range msgs {
		if err := st.UpsertMessage(m); err != nil {
			t.Fatalf("upsert msg %s: %v", m.ID, err)
		}
	}

	chats, err := st.ListChats("Alex", 10, 0, false)
	if err != nil || len(chats) != 1 || chats[0].UnreadCount != 1 {
		t.Fatalf("list chats: len=%d err=%v", len(chats), err)
	}

	hits, err := st.SearchMessages("ramen", "", "", "", 0, 0, 10)
	if err != nil || len(hits) != 1 || hits[0].ID != "m1" {
		t.Fatalf("search ramen: hits=%+v err=%v", hits, err)
	}

	imgHits, err := st.SearchMessages("tickets", "", "", "image", 0, 0, 10)
	if err != nil || len(imgHits) != 1 || imgHits[0].ID != "m3" {
		t.Fatalf("search image tickets: hits=%+v err=%v", imgHits, err)
	}

	before, target, after, err := st.GetMessageContext(chat, "m2", 5, 5)
	if err != nil || target == nil || target.ID != "m2" || len(before) != 1 || len(after) != 1 {
		t.Fatalf("context: before=%d after=%d target=%v err=%v", len(before), len(after), target, err)
	}

	jid, _, ok := st.ResolveChatOrContact("+1 (555) 123-4567")
	if !ok || jid != chat {
		t.Fatalf("resolve phone: got %q ok=%v", jid, ok)
	}
	jid2, _, ok2 := st.ResolveChatOrContact("alex rivera")
	if !ok2 || jid2 != chat {
		t.Fatalf("resolve name: got %q ok=%v", jid2, ok2)
	}
}

func TestClassifyUploadAndRateLimiter(t *testing.T) {
	kind, _, mt := classifyUpload("photo.png", []byte("\x89PNG\r\n\x1a\n"), false)
	if kind != "image" || !strings.HasPrefix(mt, "image/") {
		t.Fatalf("image classify: kind=%s mime=%s", kind, mt)
	}
	kindDoc, _, _ := classifyUpload("photo.png", []byte("\x89PNG\r\n\x1a\n"), true)
	if kindDoc != "document" {
		t.Fatalf("asDocument override failed: %s", kindDoc)
	}
	kindZip, _, _ := classifyUpload("bundle.zip", []byte("PK\x03\x04"), false)
	if kindZip != "document" {
		t.Fatalf("zip classify: %s", kindZip)
	}
	kindBin, _, _ := classifyUpload("tool.bin", []byte{0x7f, 'E', 'L', 'F', 0x02}, false)
	if kindBin != "document" {
		t.Fatalf("binary classify: %s", kindBin)
	}

	lim := NewSendLimiter()
	lim.minInterval = 0
	lim.maxPerChat = 2
	lim.maxPerMin = 5
	now := time.Unix(1700000000, 0)
	lim.nowFn = func() time.Time { return now }
	if err := lim.Allow("a@s.whatsapp.net"); err != nil {
		t.Fatalf("1st send: %v", err)
	}
	if err := lim.Allow("a@s.whatsapp.net"); err != nil {
		t.Fatalf("2nd send: %v", err)
	}
	if err := lim.Allow("a@s.whatsapp.net"); err == nil {
		t.Fatalf("expected per-chat rate limit on 3rd send")
	}
	if err := lim.Allow("b@s.whatsapp.net"); err != nil {
		t.Fatalf("other chat should still be allowed: %v", err)
	}
}

func TestMCPHandshakeAndToolsList(t *testing.T) {
	var out bytes.Buffer
	srv := NewMCPServer(nil, true, &out)
	in := strings.NewReader(
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}` + "\n" +
			`{"jsonrpc":"2.0","id":2,"method":"tools/list"}` + "\n",
	)
	if err := srv.Serve(context.Background(), in); err != nil {
		t.Fatalf("serve: %v", err)
	}
	// Allow goroutines to flush both replies.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if strings.Count(out.String(), "\n") >= 2 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("expected 2 json-rpc lines, got %d: %s", len(lines), out.String())
	}
	foundTools := false
	for _, l := range lines {
		var m map[string]any
		if err := json.Unmarshal([]byte(l), &m); err != nil {
			t.Fatalf("bad json: %v", err)
		}
		if res, ok := m["result"].(map[string]any); ok {
			if tools, ok := res["tools"].([]any); ok && len(tools) == 10 {
				foundTools = true
			}
		}
	}
	if !foundTools {
		t.Fatalf("expected 10 tools in tools/list response: %s", out.String())
	}
}

func TestPairedMetaIncomingEventAndGlobalLimiter(t *testing.T) {
	dir := t.TempDir()
	if _, ok := ReadPairedMeta(dir); ok {
		t.Fatalf("expected unpaired on empty dir")
	}
	want := PairedMeta{JID: "15551234567@s.whatsapp.net", Phone: "15551234567", Name: "Alex", PairedAt: 1700000000}
	if err := writePairedMeta(dir, want); err != nil {
		t.Fatalf("writePairedMeta: %v", err)
	}
	got, ok := ReadPairedMeta(dir)
	if !ok || got.JID != want.JID || got.Phone != want.Phone || got.Name != want.Name {
		t.Fatalf("ReadPairedMeta mismatch: %+v ok=%v", got, ok)
	}

	var out bytes.Buffer
	srv := NewMCPServer(nil, true, &out)
	srv.EmitIncomingEvent(IncomingEvent{
		EventType:  "message.dm",
		ChatJID:    "15551234567@s.whatsapp.net",
		ChatName:   "Alex",
		SenderJID:  "15551234567@s.whatsapp.net",
		SenderName: "Alex",
		MessageID:  "m-live-1",
		Text:       "hello!",
	})
	var msg map[string]any
	if err := json.Unmarshal(bytes.TrimSpace(out.Bytes()), &msg); err != nil {
		t.Fatalf("bad event json: %v", err)
	}
	if msg["method"] != "notifications/diri/whatsapp_event" {
		t.Fatalf("unexpected notification method: %v", msg["method"])
	}

	lim := NewSendLimiter()
	lim.minInterval = 0
	lim.maxPerChat = 10
	lim.maxPerMin = 3
	now := time.Unix(1700000000, 0)
	lim.nowFn = func() time.Time { return now }
	for i, chat := range []string{"a@s.whatsapp.net", "b@s.whatsapp.net", "c@s.whatsapp.net"} {
		if err := lim.Allow(chat); err != nil {
			t.Fatalf("send %d failed: %v", i, err)
		}
	}
	if err := lim.Allow("d@s.whatsapp.net"); err == nil {
		t.Fatalf("expected global per-minute cap on 4th send")
	}
}

