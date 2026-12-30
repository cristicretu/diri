package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gotd/td/telegram/auth"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
)

func TestStoreFTSContextAndDisambiguation(t *testing.T) {
	dir := t.TempDir()
	st, err := OpenMessageStore(filepath.Join(dir, "messages.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	chatID := "123456789"
	if err := st.UpsertContact(Contact{
		UserID:      chatID,
		AccessHash:  999,
		Phone:       "+1 (555) 123-4567",
		Username:    "alexrivera",
		FirstName:   "Alex",
		LastName:    "Rivera",
		DisplayName: "Alex Rivera",
	}); err != nil {
		t.Fatalf("upsert contact: %v", err)
	}
	if err := st.UpsertChat(Chat{
		ChatID:          chatID,
		PeerType:        "user",
		PeerID:          123456789,
		AccessHash:      999,
		Name:            "Alex Rivera",
		Username:        "alexrivera",
		Phone:           "15551234567",
		LastMessageTime: 1700000100,
		UnreadCount:     2,
	}); err != nil {
		t.Fatalf("upsert chat: %v", err)
	}

	msgs := []Message{
		{ID: "101", ChatID: chatID, SenderID: chatID, SenderName: "Alex Rivera", Content: "Hey, are we still on for ramen tonight?", Timestamp: 1700000001},
		{ID: "102", ChatID: chatID, SenderID: "777", SenderName: "Me", Content: "Yes! Sending the invoice zip now", Timestamp: 1700000050, IsFromMe: true},
		{ID: "103", ChatID: chatID, SenderID: chatID, SenderName: "Alex Rivera", Caption: "Screenshot of the concert tickets", MediaType: "image", MimeType: "image/png", Filename: "tickets.png", Timestamp: 1700000100},
	}
	for _, m := range msgs {
		if err := st.UpsertMessage(m); err != nil {
			t.Fatalf("upsert msg %s: %v", m.ID, err)
		}
	}

	chats, err := st.ListChats("Alex", 10, 0, false)
	if err != nil || len(chats) != 1 || chats[0].UnreadCount != 2 {
		t.Fatalf("list chats: len=%d err=%v", len(chats), err)
	}
	unreadChats, err := st.ListChats("", 10, 0, true)
	if err != nil || len(unreadChats) != 1 {
		t.Fatalf("unread chats: len=%d err=%v", len(unreadChats), err)
	}

	hits, err := st.SearchMessages("ramen", "", "", "", 0, 0, 10)
	if err != nil || len(hits) != 1 || hits[0].ID != "101" {
		t.Fatalf("search ramen: hits=%+v err=%v", hits, err)
	}

	imgHits, err := st.SearchMessages("tickets", "", "", "image", 0, 0, 10)
	if err != nil || len(imgHits) != 1 || imgHits[0].ID != "103" {
		t.Fatalf("search image tickets: hits=%+v err=%v", imgHits, err)
	}

	before, target, after, err := st.GetMessageContext(chatID, "102", 5, 5)
	if err != nil || target == nil || target.ID != "102" || len(before) != 1 || len(after) != 1 {
		t.Fatalf("context: before=%d after=%d target=%v err=%v", len(before), len(after), target, err)
	}

	// Resolve by numeric ID, @username, phone number, and unambiguous name.
	if got, _, err := st.ResolveChatOrContact(chatID); err != nil || got != chatID {
		t.Fatalf("resolve chat_id: got %q err=%v", got, err)
	}
	if got, _, err := st.ResolveChatOrContact("@AlexRivera"); err != nil || got != chatID {
		t.Fatalf("resolve username: got %q err=%v", got, err)
	}
	if got, _, err := st.ResolveChatOrContact("+1 (555) 123-4567"); err != nil || got != chatID {
		t.Fatalf("resolve phone: got %q err=%v", got, err)
	}
	if got, _, err := st.ResolveChatOrContact("alex rivera"); err != nil || got != chatID {
		t.Fatalf("resolve name: got %q err=%v", got, err)
	}

	// Ambiguous name must FAIL with a disambiguation error listing every candidate's name, @username, and chat_id.
	chatA := "200001"
	chatB := "200002"
	_ = st.UpsertContact(Contact{UserID: chatA, Username: "alex_work", DisplayName: "Alex"})
	_ = st.UpsertChat(Chat{ChatID: chatA, PeerType: "user", PeerID: 200001, Name: "Alex", Username: "alex_work", LastMessageTime: 1700000200})
	_ = st.UpsertContact(Contact{UserID: chatB, Username: "alex_home", DisplayName: "Alex"})
	_ = st.UpsertChat(Chat{ChatID: chatB, PeerType: "user", PeerID: 200002, Name: "Alex", Username: "alex_home", LastMessageTime: 1700000300})

	if id, _, rerr := st.ResolveChatOrContact("Alex"); rerr == nil {
		t.Fatalf("expected ambiguity error for Alex, got %q", id)
	} else {
		msg := rerr.Error()
		for _, want := range []string{chatA, chatB, "@alex_work", "@alex_home"} {
			if !strings.Contains(msg, want) {
				t.Fatalf("ambiguity error missing %q: %s", want, msg)
			}
		}
	}

	// Explicit @username and chat_id still resolve cleanly.
	if id, _, rerr := st.ResolveChatOrContact("@alex_work"); rerr != nil || id != chatA {
		t.Fatalf("explicit @username failed: %q err=%v", id, rerr)
	}
	if id, _, rerr := st.ResolveChatOrContact(chatB); rerr != nil || id != chatB {
		t.Fatalf("explicit chat_id failed: %q err=%v", id, rerr)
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

	lim := NewSendLimiter()
	lim.minInterval = 0
	lim.maxPerChat = 2
	lim.maxPerMin = 3
	now := time.Unix(1700000000, 0)
	lim.nowFn = func() time.Time { return now }
	if err := lim.Allow("1001"); err != nil {
		t.Fatalf("1st send: %v", err)
	}
	if err := lim.Allow("1001"); err != nil {
		t.Fatalf("2nd send: %v", err)
	}
	if err := lim.Allow("1001"); err == nil {
		t.Fatalf("expected per-chat rate limit on 3rd send")
	}
	if err := lim.Allow("1002"); err != nil {
		t.Fatalf("other chat should still be allowed: %v", err)
	}
	if err := lim.Allow("1003"); err == nil {
		t.Fatalf("expected global rate limit on 4th send")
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
			if err := lim.Allow("123456"); err != nil {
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

func TestMCPHandshakeResolveAndIncomingEvent(t *testing.T) {
	dir := t.TempDir()
	_ = writePairedMeta(dir, PairedMeta{UserID: 999, Username: "me", Name: "Me", PairedAt: 1700000000})
	client, err := NewTGClient(context.Background(), dir, nil)
	if err != nil {
		t.Fatalf("NewTGClient: %v", err)
	}
	defer client.Close()

	_ = client.msgStore.UpsertChat(Chat{ChatID: "55501", PeerType: "user", PeerID: 55501, Name: "Sam Chen", Username: "samchen"})
	_ = client.msgStore.UpsertChat(Chat{ChatID: "55502", PeerType: "user", PeerID: 55502, Name: "Alex", Username: "alex1"})
	_ = client.msgStore.UpsertChat(Chat{ChatID: "55503", PeerType: "user", PeerID: 55503, Name: "Alex", Username: "alex2"})

	var out bytes.Buffer
	srv := NewMCPServer(client, true, &out)
	in := strings.NewReader(
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}` + "\n" +
			`{"jsonrpc":"2.0","id":2,"method":"tools/list"}` + "\n" +
			`{"jsonrpc":"2.0","id":3,"method":"diri/resolve_recipient","params":{"recipient":"Sam Chen"}}` + "\n" +
			`{"jsonrpc":"2.0","id":4,"method":"diri/resolve_recipient","params":{"recipient":"Alex"}}` + "\n",
	)
	if err := srv.Serve(context.Background(), in); err != nil {
		t.Fatalf("serve: %v", err)
	}

	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 4 {
		t.Fatalf("expected 4 json-rpc responses, got %d: %s", len(lines), out.String())
	}

	var gotTools, gotResolved, gotAmbiguous bool
	for _, l := range lines {
		var m map[string]any
		if err := json.Unmarshal([]byte(l), &m); err != nil {
			t.Fatalf("bad json: %v", err)
		}
		if res, ok := m["result"].(map[string]any); ok {
			if tools, ok := res["tools"].([]any); ok && len(tools) == 10 {
				gotTools = true
			}
			if res["chat_id"] == "55501" && res["display_name"] == "Sam Chen" {
				gotResolved = true
			}
		}
		if errObj, ok := m["error"].(map[string]any); ok {
			if msg, _ := errObj["message"].(string); strings.Contains(msg, "@alex1") && strings.Contains(msg, "@alex2") {
				gotAmbiguous = true
			}
		}
	}
	if !gotTools || !gotResolved || !gotAmbiguous {
		t.Fatalf("missing expected MCP responses: tools=%v resolved=%v ambig=%v\n%s", gotTools, gotResolved, gotAmbiguous, out.String())
	}

	// Verify live incoming update storage & notification emission.
	var evOut bytes.Buffer
	var gotEvents []IncomingEvent
	client.onEvent = func(ev IncomingEvent) {
		gotEvents = append(gotEvents, ev)
		NewMCPServer(client, true, &evOut).EmitIncomingEvent(ev)
	}
	entities := tg.Entities{
		Users: map[int64]*tg.User{
			55501: {ID: 55501, FirstName: "Sam", LastName: "Chen", Username: "samchen"},
		},
	}
	client.handleIncomingMessage(entities, &tg.Message{
		ID:      42,
		PeerID:  &tg.PeerUser{UserID: 55501},
		Date:    1700000500,
		Message: "ping from telegram",
	})
	if len(gotEvents) != 1 || gotEvents[0].EventType != "message.dm" || gotEvents[0].ChatID != "55501" || gotEvents[0].MessageID != "42" {
		t.Fatalf("unexpected incoming event: %+v", gotEvents)
	}
	var notif map[string]any
	if err := json.Unmarshal(bytes.TrimSpace(evOut.Bytes()), &notif); err != nil {
		t.Fatalf("bad notification json: %v", err)
	}
	if notif["method"] != "notifications/diri/telegram_event" {
		t.Fatalf("unexpected notification method: %v", notif["method"])
	}
}

func TestRemoteRevocationAndAccountSwitchIsolation(t *testing.T) {
	dir := t.TempDir()
	_ = writePairedMeta(dir, PairedMeta{UserID: 11111, Username: "acct_a", Name: "Account A", PairedAt: 1700000000})
	_ = os.WriteFile(sessionPath(dir), []byte(`{"fake":"session"}`), 0o600)
	_ = os.MkdirAll(mediaDirPath(dir), 0o700)
	_ = os.WriteFile(filepath.Join(mediaDirPath(dir), "secret.txt"), []byte("secret"), 0o600)

	c, err := NewTGClient(context.Background(), dir, nil)
	if err != nil {
		t.Fatalf("NewTGClient: %v", err)
	}
	_ = c.msgStore.UpsertChat(Chat{ChatID: "555", PeerType: "user", PeerID: 555, Name: "Secret Chat", LastMessageTime: 1700000100})
	_ = c.msgStore.UpsertMessage(Message{ID: "1", ChatID: "555", SenderID: "555", Content: "private telegram note", Timestamp: 1700000100})

	// Check auth revocation error detection.
	if !isAuthRevokedError(tgerr.New(401, "AUTH_KEY_UNREGISTERED")) {
		t.Fatalf("AUTH_KEY_UNREGISTERED should be detected as auth revoked")
	}
	if !isAuthRevokedError(tgerr.New(401, "SESSION_REVOKED")) {
		t.Fatalf("SESSION_REVOKED should be detected as auth revoked")
	}

	// Simulate remote session revocation.
	c.HandleAuthLost()
	c.Close()

	if _, ok := ReadPairedMeta(dir); ok {
		t.Fatalf("paired.json should be removed on remote revocation")
	}
	if _, err := os.Stat(sessionPath(dir)); !os.IsNotExist(err) {
		t.Fatalf("session.json should be removed on remote revocation")
	}
	if _, err := os.Stat(filepath.Join(mediaDirPath(dir), "secret.txt")); !os.IsNotExist(err) {
		t.Fatalf("media dir should be wiped on remote revocation")
	}

	// Reopen DB: zero old chats or FTS entries should survive.
	st, err := OpenMessageStore(messagesDBPath(dir))
	if err != nil {
		t.Fatalf("reopen store: %v", err)
	}
	defer st.Close()
	chats, err := st.ListChats("", 20, 0, false)
	if err != nil || len(chats) != 0 {
		t.Fatalf("expected 0 chats after revocation, got %d (err=%v)", len(chats), err)
	}
	hits, err := st.SearchMessages("private", "", "", "", 0, 0, 10)
	if err != nil || len(hits) != 0 {
		t.Fatalf("expected 0 FTS hits after revocation, got %d (err=%v)", len(hits), err)
	}

	// Verify EnsureOwner wipes cached data when a different account opens an existing DB.
	_ = st.SetMeta("owner_id", "11111")
	_ = st.UpsertChat(Chat{ChatID: "888", PeerType: "user", PeerID: 888, Name: "Account A Chat"})
	wiped, err := st.EnsureOwner("22222")
	if err != nil || !wiped {
		t.Fatalf("expected account switch wipe, wiped=%v err=%v", wiped, err)
	}
	chats2, err := st.ListChats("", 20, 0, false)
	if err != nil || len(chats2) != 0 {
		t.Fatalf("expected 0 chats after account switch, got %d (err=%v)", len(chats2), err)
	}
}

func TestCredentialsResolution(t *testing.T) {
	t.Setenv("DIRI_TELEGRAM_API_ID", "")
	t.Setenv("DIRI_TELEGRAM_API_HASH", "")
	if _, _, err := resolveCredentials(); err == nil {
		t.Fatalf("expected error when credentials are missing")
	}

	t.Setenv("DIRI_TELEGRAM_API_ID", "12345")
	t.Setenv("DIRI_TELEGRAM_API_HASH", "0123456789abcdef0123456789abcdef")
	id, hash, err := resolveCredentials()
	if err != nil || id != 12345 || hash != "0123456789abcdef0123456789abcdef" {
		t.Fatalf("unexpected credentials: id=%d err=%v", id, err)
	}
}

func TestUsernameRemovalReassignmentAndPartialSync(t *testing.T) {
	dir := t.TempDir()
	st, err := OpenMessageStore(filepath.Join(dir, "messages.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	userA := "300001"
	userB := "300002"

	// 1. User A owns @alex.
	if err := st.UpsertContact(Contact{UserID: userA, Username: "alex", DisplayName: "Alex Old"}); err != nil {
		t.Fatalf("upsert contact A: %v", err)
	}
	if err := st.UpsertChat(Chat{ChatID: userA, PeerType: "user", PeerID: 300001, Name: "Alex Old", Username: "alex"}); err != nil {
		t.Fatalf("upsert chat A: %v", err)
	}
	if got, _, err := st.ResolveChatOrContact("@alex"); err != nil || got != userA {
		t.Fatalf("expected @alex -> %s, got %q err=%v", userA, got, err)
	}

	// 2. Partial message-only update without entity info must NOT clobber @alex.
	if err := st.UpsertChat(Chat{ChatID: userA, PeerType: "user", PeerID: 300001, LastMessageTime: 1700000500, UnreadCount: -1, PreserveUsername: true}); err != nil {
		t.Fatalf("partial upsert chat A: %v", err)
	}
	if got, _, err := st.ResolveChatOrContact("@alex"); err != nil || got != userA {
		t.Fatalf("partial sync clobbered @alex: got %q err=%v", got, err)
	}

	// 3. Authoritative sync of user A with empty username clears @alex from both contacts and chats.
	if err := st.UpsertContact(Contact{UserID: userA, Username: "", DisplayName: "Alex Old"}); err != nil {
		t.Fatalf("clear contact A username: %v", err)
	}
	if err := st.UpsertChat(Chat{ChatID: userA, PeerType: "user", PeerID: 300001, Name: "Alex Old", Username: ""}); err != nil {
		t.Fatalf("clear chat A username: %v", err)
	}
	if got, _, err := st.ResolveChatOrContact("@alex"); err == nil {
		t.Fatalf("expected @alex to fail after removal, got %q", got)
	}

	// 4. User A has @alex again, then User B takes over @alex without A being re-synced first.
	if err := st.UpsertContact(Contact{UserID: userA, Username: "alex", DisplayName: "Alex Old"}); err != nil {
		t.Fatalf("re-set contact A username: %v", err)
	}
	if err := st.UpsertChat(Chat{ChatID: userA, PeerType: "user", PeerID: 300001, Name: "Alex Old", Username: "alex"}); err != nil {
		t.Fatalf("re-set chat A username: %v", err)
	}
	if err := st.UpsertContact(Contact{UserID: userB, Username: "alex", DisplayName: "Alex New"}); err != nil {
		t.Fatalf("upsert contact B with @alex: %v", err)
	}
	if err := st.UpsertChat(Chat{ChatID: userB, PeerType: "user", PeerID: 300002, Name: "Alex New", Username: "alex"}); err != nil {
		t.Fatalf("upsert chat B with @alex: %v", err)
	}
	if got, _, err := st.ResolveChatOrContact("@alex"); err != nil || got != userB {
		t.Fatalf("expected @alex -> %s after takeover, got %q err=%v", userB, got, err)
	}
	if chatA, err := st.GetChat(userA); err != nil || chatA.Username != "" {
		t.Fatalf("expected stale username cleared on user A chat, got %+v err=%v", chatA, err)
	}
	if contactA, err := st.GetContact(userA); err != nil || contactA.Username != "" {
		t.Fatalf("expected stale username cleared on user A contact, got %+v err=%v", contactA, err)
	}
}

func TestInvalidPasswordErrAnd2FARetry(t *testing.T) {
	if !isInvalidPasswordErr(auth.ErrPasswordInvalid) {
		t.Fatalf("auth.ErrPasswordInvalid must be treated as invalid password")
	}
	if !isInvalidPasswordErr(fmt.Errorf("check password: %w", auth.ErrPasswordInvalid)) {
		t.Fatalf("wrapped auth.ErrPasswordInvalid must be treated as invalid password")
	}
	if !isInvalidPasswordErr(tgerr.New(400, "PASSWORD_HASH_INVALID")) {
		t.Fatalf("PASSWORD_HASH_INVALID must be treated as invalid password")
	}
	if isInvalidPasswordErr(errors.New("network timeout")) {
		t.Fatalf("unrelated error must not be treated as invalid password")
	}
	if isInvalidPasswordErr(nil) {
		t.Fatalf("nil error must not be treated as invalid password")
	}

	// Verify 2FA loop retries on both auth.ErrPasswordInvalid and PASSWORD_HASH_INVALID.
	var emitted []map[string]any
	sc := bufio.NewScanner(strings.NewReader("wrong1\nwrong2\nsecret\n"))
	attempt := 0
	err := complete2FAWith(context.Background(), "my hint", sc, func(ev map[string]any) {
		emitted = append(emitted, ev)
	}, func(_ context.Context, pwd string) error {
		attempt++
		switch attempt {
		case 1:
			return auth.ErrPasswordInvalid
		case 2:
			return tgerr.New(400, "PASSWORD_HASH_INVALID")
		default:
			if pwd != "secret" {
				return errors.New("unexpected password")
			}
			return nil
		}
	})
	if err != nil {
		t.Fatalf("expected 2FA retry to succeed, got %v", err)
	}
	if len(emitted) != 3 {
		t.Fatalf("expected 3 password_needed prompts, got %d: %+v", len(emitted), emitted)
	}
	if emitted[0]["state"] != "password_needed" || emitted[0]["hint"] != "my hint" {
		t.Fatalf("unexpected first prompt: %+v", emitted[0])
	}
	for _, idx := range []int{1, 2} {
		if emitted[idx]["state"] != "password_needed" || emitted[idx]["error"] != "Incorrect password. Try again." {
			t.Fatalf("expected retry error on prompt %d, got %+v", idx, emitted[idx])
		}
	}
}
