package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types/events"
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

	jid, _, err := st.ResolveChatOrContact("+1 (555) 123-4567")
	if err != nil || jid != chat {
		t.Fatalf("resolve phone: got %q err=%v", jid, err)
	}
	jid2, _, err2 := st.ResolveChatOrContact("alex rivera")
	if err2 != nil || jid2 != chat {
		t.Fatalf("resolve name: got %q err=%v", jid2, err2)
	}

	// Regression: two contacts/chats sharing the name "Alex" must fail with a disambiguation error
	// listing both JIDs instead of picking whichever chatted most recently.
	chatA := "15550001111@s.whatsapp.net"
	chatB := "15550002222@s.whatsapp.net"
	_ = st.UpsertContact(chatA, "15550001111", "Alex", "Alex", "")
	_ = st.UpsertChat(chatA, "Alex", false, 1700000200, 0)
	_ = st.UpsertContact(chatB, "15550002222", "Alex", "Alex", "")
	_ = st.UpsertChat(chatB, "Alex", false, 1700000300, 0)
	if j, _, rerr := st.ResolveChatOrContact("Alex"); rerr == nil {
		t.Fatalf("expected ambiguity error for duplicate name Alex, got %q", j)
	} else if !strings.Contains(rerr.Error(), chatA) || !strings.Contains(rerr.Error(), chatB) {
		t.Fatalf("ambiguity error should list both candidate JIDs, got: %v", rerr)
	}
	// Explicit JID still resolves deterministically.
	if j, _, rerr := st.ResolveChatOrContact(chatA); rerr != nil || j != chatA {
		t.Fatalf("explicit JID resolution failed: %q err=%v", j, rerr)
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

func TestRateLimiterConcurrentSpacing(t *testing.T) {
	lim := NewSendLimiter()
	lim.minInterval = 60 * time.Millisecond
	lim.maxPerChat = 10
	lim.maxPerMin = 10

	var mu sync.Mutex
	times := make([]time.Time, 0, 3)
	var wg sync.WaitGroup
	for i := 0; i < 3; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := lim.Allow("15551234567@s.whatsapp.net"); err != nil {
				t.Errorf("concurrent Allow failed: %v", err)
				return
			}
			mu.Lock()
			times = append(times, time.Now())
			mu.Unlock()
		}()
	}
	wg.Wait()

	if len(times) != 3 {
		t.Fatalf("expected 3 timestamps, got %d", len(times))
	}
	for i := 1; i < len(times); i++ {
		gap := times[i].Sub(times[i-1])
		if gap < 45*time.Millisecond {
			t.Fatalf("concurrent sends cleared too close together: gap=%v (want >= 45ms)", gap)
		}
	}
}

func TestRemoteLogoutAndAccountSwitchIsolation(t *testing.T) {
	dir := t.TempDir()
	c, err := NewWAClient(context.Background(), dir, nil)
	if err != nil {
		t.Fatalf("NewWAClient: %v", err)
	}
	if _, err := c.msgStore.EnsureOwner("11111111111@s.whatsapp.net"); err != nil {
		t.Fatalf("EnsureOwner: %v", err)
	}
	_ = writePairedMeta(dir, PairedMeta{JID: "11111111111@s.whatsapp.net", Phone: "11111111111", Name: "Account A"})
	_ = c.msgStore.UpsertChat("15551112222@s.whatsapp.net", "Secret Chat", false, 1700000100, 1)
	_ = c.msgStore.UpsertMessage(StoredMessage{Message: Message{
		ID: "sec-1", ChatJID: "15551112222@s.whatsapp.net", SenderJID: "15551112222@s.whatsapp.net",
		Content: "private conversation", Timestamp: 1700000100,
	}})
	_ = os.MkdirAll(mediaDirPath(dir), 0o700)
	_ = os.WriteFile(filepath.Join(mediaDirPath(dir), "secret.txt"), []byte("secret"), 0o600)

	// Simulate remote logout from phone.
	c.handleEvent(&events.LoggedOut{})
	c.Close()

	if _, ok := ReadPairedMeta(dir); ok {
		t.Fatalf("paired.json should be removed on remote logout")
	}
	if _, err := os.Stat(filepath.Join(mediaDirPath(dir), "secret.txt")); !os.IsNotExist(err) {
		t.Fatalf("media dir should be wiped on remote logout")
	}

	// Reopen store: zero old chats/messages should survive.
	st, err := OpenMessageStore(messagesDBPath(dir))
	if err != nil {
		t.Fatalf("reopen store: %v", err)
	}
	defer st.Close()
	chats, err := st.ListChats("", 20, 0, false)
	if err != nil || len(chats) != 0 {
		t.Fatalf("expected 0 chats after remote logout, got %d (err=%v)", len(chats), err)
	}
	hits, err := st.SearchMessages("private", "", "", "", 0, 0, 10)
	if err != nil || len(hits) != 0 {
		t.Fatalf("expected 0 FTS hits after remote logout, got %d (err=%v)", len(hits), err)
	}

	// Also verify EnsureOwner wipes cached chats if a different account opens an existing DB.
	_ = st.SetMeta("owner_jid", "11111111111@s.whatsapp.net")
	_ = st.UpsertChat("15553334444@s.whatsapp.net", "Account A Chat", false, 1700000200, 0)
	wiped, err := st.EnsureOwner("22222222222@s.whatsapp.net")
	if err != nil || !wiped {
		t.Fatalf("expected account switch wipe, wiped=%v err=%v", wiped, err)
	}
	chats2, err := st.ListChats("", 20, 0, false)
	if err != nil || len(chats2) != 0 {
		t.Fatalf("expected 0 chats after account switch, got %d (err=%v)", len(chats2), err)
	}
}

