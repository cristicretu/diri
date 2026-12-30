package main

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

// makeStreamtypedBlob synthesizes a realistic Apple NSAttributedString typedstream blob.
func makeStreamtypedBlob(text string, mutable bool) []byte {
	var b bytes.Buffer
	b.Write([]byte{0x04, 0x0b})
	b.WriteString("streamtyped")
	b.Write([]byte{0x81, 0xe8, 0x03, 0x84, 0x01, '@', 0x84, 0x84, 0x84, 0x12})
	b.WriteString("NSAttributedString")
	b.Write([]byte{0x00, 0x84, 0x84, 0x08})
	b.WriteString("NSObject")
	b.Write([]byte{0x00, 0x85, 0x92, 0x84, 0x84, 0x84})
	if mutable {
		b.WriteByte(0x0f)
		b.WriteString("NSMutableString")
		b.Write([]byte{0x01, 0x84, 0x84, 0x08})
		b.WriteString("NSString")
	} else {
		b.WriteByte(0x08)
		b.WriteString("NSString")
	}
	b.Write([]byte{0x01, 0x94, 0x84, 0x01, '+'})

	raw := []byte(text)
	switch {
	case len(raw) < 0x80:
		b.WriteByte(byte(len(raw)))
	case len(raw) <= 0xFFFF:
		b.WriteByte(0x81)
		var le [2]byte
		binary.LittleEndian.PutUint16(le[:], uint16(len(raw)))
		b.Write(le[:])
	default:
		b.WriteByte(0x82)
		var le [4]byte
		binary.LittleEndian.PutUint32(le[:], uint32(len(raw)))
		b.Write(le[:])
	}
	b.Write(raw)
	// Trailing NSDictionary attributes marker
	b.Write([]byte{0x86, 0x84, 0x02, 'i', 'I', 0x01, 0x04, 0x92, 0x84, 0x84, 0x84, 0x0c})
	b.WriteString("NSDictionary")
	b.Write([]byte{0x00, 0x94, 0x84, 0x01, 'i', 0x01, 0x86, 0x86})
	return b.Bytes()
}

func TestDecodeAttributedBody(t *testing.T) {
	shortMsg := "See you at 7pm!"
	if got := DecodeAttributedBody(makeStreamtypedBlob(shortMsg, false)); got != shortMsg {
		t.Fatalf("short decode: got %q, want %q", got, shortMsg)
	}

	mediumMsg := strings.Repeat("Hello from modern macOS Messages. ", 8) // > 128 bytes -> 0x81 uint16
	if got := DecodeAttributedBody(makeStreamtypedBlob(mediumMsg, false)); got != mediumMsg {
		t.Fatalf("medium decode mismatch: len got %d, want %d", len(got), len(mediumMsg))
	}

	longMsg := strings.Repeat("0123456789abcdef", 4500) // 72000 bytes -> 0x82 uint32
	if got := DecodeAttributedBody(makeStreamtypedBlob(longMsg, false)); got != longMsg {
		t.Fatalf("long decode mismatch: len got %d, want %d", len(got), len(longMsg))
	}

	utf8Msg := "日本語テスト 🚀 café — contains NSString and \x01+ inside text!"
	if got := DecodeAttributedBody(makeStreamtypedBlob(utf8Msg, false)); got != utf8Msg {
		t.Fatalf("utf8 decode: got %q, want %q", got, utf8Msg)
	}

	mutableMsg := "Mutable attributed body"
	if got := DecodeAttributedBody(makeStreamtypedBlob(mutableMsg, true)); got != mutableMsg {
		t.Fatalf("mutable decode: got %q, want %q", got, mutableMsg)
	}

	// Inline attachment placeholder U+FFFC cleanup
	if got := DecodeAttributedBody(makeStreamtypedBlob("\ufffc", false)); got != "" {
		t.Fatalf("attachment-only U+FFFC should decode empty, got %q", got)
	}
	if got := DecodeAttributedBody(makeStreamtypedBlob("\ufffcCheck out this photo", false)); got != "Check out this photo" {
		t.Fatalf("attachment+text decode: got %q", got)
	}

	// Malformed / truncated / empty blobs must never panic
	badCases := [][]byte{
		nil,
		{},
		[]byte("not a typedstream"),
		[]byte("streamtyped"),
		[]byte("streamtyped NSString"),
		[]byte("streamtyped NSString\x01+"),
		[]byte("streamtyped NSString\x01+\x10short"),
		[]byte("streamtyped NSString\x01+\x81\x05"),
		[]byte("streamtyped NSString\x01+\x81\xff\x00abc"),
		[]byte("streamtyped NSString\x01+\x82\xff\xff\xff\x7fabc"),
		[]byte("streamtyped NSString\x01+\xfeabc"),
	}
	for i, tc := range badCases {
		if got := DecodeAttributedBody(tc); got != "" {
			t.Fatalf("bad case %d expected empty, got %q", i, got)
		}
	}
}

func TestAppleTimeToUnix(t *testing.T) {
	if got := AppleTimeToUnix(0); got != 0 {
		t.Fatalf("zero time: got %d", got)
	}
	// 2024-01-01T00:00:00Z = 1704067200 = appleEpochUnix + 725760000
	want := int64(1704067200)
	secDelta := want - appleEpochUnix
	if got := AppleTimeToUnix(secDelta); got != want {
		t.Fatalf("seconds timestamp: got %d, want %d", got, want)
	}
	if got := AppleTimeToUnix(secDelta * 1_000_000_000); got != want {
		t.Fatalf("nanoseconds timestamp: got %d, want %d", got, want)
	}
}

func createFixtureChatDB(t *testing.T, dir string) (dbPath, contactsDir, attPath string) {
	t.Helper()
	dbPath = filepath.Join(dir, "chat.db")
	contactsDir = filepath.Join(dir, "AddressBook")
	attDir := filepath.Join(dir, "Attachments")
	if err := os.MkdirAll(filepath.Join(contactsDir, "Sources", "SRC-1"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(attDir, 0o755); err != nil {
		t.Fatal(err)
	}
	attPath = filepath.Join(attDir, "roadmap.pdf")
	if err := os.WriteFile(attPath, []byte("%PDF-1.4 fake roadmap"), 0o600); err != nil {
		t.Fatal(err)
	}

	// Build AddressBook-v22.abcddb
	abPath := filepath.Join(contactsDir, "Sources", "SRC-1", "AddressBook-v22.abcddb")
	ab, err := sql.Open("sqlite", abPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = ab.Exec(`
		CREATE TABLE ZABCDRECORD (Z_PK INTEGER PRIMARY KEY, ZFIRSTNAME TEXT, ZLASTNAME TEXT, ZNICKNAME TEXT, ZORGANIZATION TEXT);
		CREATE TABLE ZABCDPHONENUMBER (Z_PK INTEGER PRIMARY KEY, ZOWNER INTEGER, ZFULLNUMBER TEXT);
		CREATE TABLE ZABCDEMAILADDRESS (Z_PK INTEGER PRIMARY KEY, ZOWNER INTEGER, ZADDRESS TEXT, ZADDRESSNORMALIZED TEXT);
		INSERT INTO ZABCDRECORD VALUES (1, 'Alex', 'Rivera', '', '');
		INSERT INTO ZABCDRECORD VALUES (2, 'Alex', 'Chen', '', '');
		INSERT INTO ZABCDRECORD VALUES (3, 'Sam', 'Patel', '', '');
		INSERT INTO ZABCDPHONENUMBER VALUES (1, 1, '+1 (555) 000-1111');
		INSERT INTO ZABCDPHONENUMBER VALUES (2, 2, '+1 555-000-2222');
		INSERT INTO ZABCDEMAILADDRESS VALUES (1, 3, 'sam@example.com', 'sam@example.com');
	`)
	if err != nil {
		t.Fatal(err)
	}
	_ = ab.Close()

	// Build chat.db matching Apple's schema
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`
		CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
		CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT UNIQUE, chat_identifier TEXT, display_name TEXT, service_name TEXT, style INTEGER);
		CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
		CREATE TABLE message (
			ROWID INTEGER PRIMARY KEY,
			guid TEXT UNIQUE,
			text TEXT,
			attributedBody BLOB,
			handle_id INTEGER,
			service TEXT,
			date INTEGER,
			date_read INTEGER,
			is_from_me INTEGER,
			is_read INTEGER,
			is_delivered INTEGER,
			cache_has_attachments INTEGER,
			associated_message_guid TEXT,
			associated_message_type INTEGER,
			associated_message_emoji TEXT,
			thread_originator_guid TEXT
		);
		CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER);
		CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, mime_type TEXT, transfer_name TEXT, total_bytes INTEGER);
		CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);

		INSERT INTO handle VALUES (1, '+15550001111', 'iMessage');
		INSERT INTO handle VALUES (2, '+15550002222', 'iMessage');
		INSERT INTO handle VALUES (3, 'sam@example.com', 'iMessage');

		INSERT INTO chat VALUES (1, 'iMessage;-;+15550001111', '+15550001111', '', 'iMessage', 45);
		INSERT INTO chat VALUES (2, 'iMessage;-;+15550002222', '+15550002222', '', 'iMessage', 45);
		INSERT INTO chat VALUES (3, 'iMessage;+;chat998877', 'chat998877', 'Weekend Trip', 'iMessage', 43);

		INSERT INTO chat_handle_join VALUES (1, 1);
		INSERT INTO chat_handle_join VALUES (2, 2);
		INSERT INTO chat_handle_join VALUES (3, 1);
		INSERT INTO chat_handle_join VALUES (3, 3);
	`)
	if err != nil {
		t.Fatal(err)
	}

	// Base time: 2025-01-01T12:00:00Z
	baseUnix := int64(1735732800)
	baseAppleSec := baseUnix - appleEpochUnix
	baseAppleNano := baseAppleSec * 1_000_000_000

	// Message 1 (legacy seconds timestamp, plain text) in chat 1
	_, err = db.Exec(`INSERT INTO message VALUES (1, 'msg-1', 'Old legacy seconds message', NULL, 1, 'iMessage', ?, 0, 0, 1, 1, 0, '', 0, '', '')`, baseAppleSec)
	if err != nil {
		t.Fatal(err)
	}
	// Message 2 (modern nanoseconds, text IS NULL, attributedBody holds text!) in chat 1, with attachment
	attr2 := makeStreamtypedBlob("Here is the Q4 launch roadmap from attributedBody", false)
	_, err = db.Exec(`INSERT INTO message VALUES (2, 'msg-2', NULL, ?, 1, 'iMessage', ?, 0, 0, 0, 1, 1, '', 0, '', 'msg-1')`, attr2, baseAppleNano+60_000_000_000)
	if err != nil {
		t.Fatal(err)
	}
	// Message 3 (from me, reply to msg-2) in chat 1
	_, err = db.Exec(`INSERT INTO message VALUES (3, 'msg-3', 'Looks great, thanks Alex!', NULL, 1, 'iMessage', ?, 0, 1, 1, 1, 0, '', 0, '', 'msg-2')`, baseAppleNano+120_000_000_000)
	if err != nil {
		t.Fatal(err)
	}
	// Message 4 (tapback loved on msg-3) in chat 1
	_, err = db.Exec(`INSERT INTO message VALUES (4, 'msg-4', 'Loved "Looks great, thanks Alex!"', NULL, 1, 'iMessage', ?, 0, 0, 0, 1, 0, 'p:0/msg-3', 2000, '', '')`, baseAppleNano+180_000_000_000)
	if err != nil {
		t.Fatal(err)
	}
	// Message 5 in chat 2 (Alex Chen)
	_, err = db.Exec(`INSERT INTO message VALUES (5, 'msg-5', 'Coffee tomorrow?', NULL, 2, 'iMessage', ?, 0, 0, 0, 1, 0, '', 0, '', '')`, baseAppleNano+200_000_000_000)
	if err != nil {
		t.Fatal(err)
	}
	// Message 6 in group chat 3 (Weekend Trip)
	attr6 := makeStreamtypedBlob("I booked the cabin for Friday!", false)
	_, err = db.Exec(`INSERT INTO message VALUES (6, 'msg-6', NULL, ?, 3, 'iMessage', ?, 0, 0, 0, 1, 0, '', 0, '', '')`, attr6, baseAppleNano+300_000_000_000)
	if err != nil {
		t.Fatal(err)
	}

	for _, j := range []struct {
		cid, mid, dt int64
	}{
		{1, 1, baseAppleSec},
		{1, 2, baseAppleNano + 60_000_000_000},
		{1, 3, baseAppleNano + 120_000_000_000},
		{1, 4, baseAppleNano + 180_000_000_000},
		{2, 5, baseAppleNano + 200_000_000_000},
		{3, 6, baseAppleNano + 300_000_000_000},
	} {
		if _, err = db.Exec(`INSERT INTO chat_message_join VALUES (?, ?, ?)`, j.cid, j.mid, j.dt); err != nil {
			t.Fatal(err)
		}
	}
	if _, err = db.Exec(`INSERT INTO attachment VALUES (10, 'att-10', ?, 'application/pdf', 'roadmap.pdf', 21)`, attPath); err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec(`INSERT INTO message_attachment_join VALUES (2, 10)`); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()
	return dbPath, contactsDir, attPath
}

func TestCheckAccessible(t *testing.T) {
	dir := t.TempDir()
	dbPath, _, _ := createFixtureChatDB(t, dir)

	ok, msg := CheckAccessible(dbPath)
	if !ok || msg != "" {
		t.Fatalf("expected accessible DB, got ok=%v msg=%q", ok, msg)
	}

	ok, msg = CheckAccessible(filepath.Join(dir, "missing.db"))
	if ok || !strings.Contains(msg, FullDiskAccessMessage) {
		t.Fatalf("expected FDA guidance for missing DB, got ok=%v msg=%q", ok, msg)
	}

	// Unreadable DB returns exact Full Disk Access guidance without crashing.
	lockedPath := filepath.Join(dir, "locked.db")
	if err := os.WriteFile(lockedPath, []byte("not-readable"), 0o000); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(lockedPath, 0o600)
	ok, msg = CheckAccessible(lockedPath)
	if ok || msg != FullDiskAccessMessage {
		t.Fatalf("expected exact FDA guidance for unreadable DB, got ok=%v msg=%q", ok, msg)
	}
}

func TestStoreReadSearchContextAttachmentsAndDisambiguation(t *testing.T) {
	dir := t.TempDir()
	dbPath, contactsDir, attPath := createFixtureChatDB(t, dir)

	store := NewStore(dbPath, contactsDir)
	defer store.Close()

	// 1. ListChats
	chats, err := store.ListChats("", 30, 0, false)
	if err != nil {
		t.Fatalf("ListChats: %v", err)
	}
	if len(chats) != 3 {
		t.Fatalf("expected 3 chats, got %d", len(chats))
	}
	// Newest chat first: Weekend Trip
	if chats[0].DisplayName != "Weekend Trip" || !chats[0].IsGroup {
		t.Fatalf("expected Weekend Trip group first, got %+v", chats[0])
	}
	if chats[0].LastMessageText != "I booked the cabin for Friday!" {
		t.Fatalf("group attributedBody preview mismatch: %q", chats[0].LastMessageText)
	}

	// Unread filter
	unread, err := store.ListChats("", 30, 0, true)
	if err != nil || len(unread) != 3 {
		t.Fatalf("unread chats: len=%d err=%v", len(unread), err)
	}

	// 2. GetChat by unambiguous name
	c, err := store.GetChat("Alex Rivera")
	if err != nil {
		t.Fatalf("GetChat Alex Rivera: %v", err)
	}
	if c.ChatID != "iMessage;-;+15550001111" || c.UnreadCount != 1 {
		t.Fatalf("unexpected Alex Rivera chat: %+v", c)
	}

	// 3. SearchContacts
	contacts, err := store.SearchContacts("Sam", 10)
	if err != nil || len(contacts) != 1 || contacts[0].Name != "Sam Patel" {
		t.Fatalf("SearchContacts Sam: %+v err=%v", contacts, err)
	}

	// 4. ListMessages (decodes attributedBody + legacy seconds + tapback + reply)
	msgs, err := store.ListMessages("iMessage;-;+15550001111", 0, 0, "", false, 20)
	if err != nil || len(msgs) != 4 {
		t.Fatalf("ListMessages chat 1: len=%d err=%v", len(msgs), err)
	}
	// Newest first: msg-4 (tapback), msg-3 (reply), msg-2 (attributedBody + att), msg-1 (legacy sec)
	if msgs[0].TapbackType != "loved" {
		t.Fatalf("expected tapback loved on msg-4, got %+v", msgs[0])
	}
	if msgs[1].ReplyToGUID != "msg-2" || !msgs[1].FromMe {
		t.Fatalf("expected msg-3 reply_to msg-2 from me, got %+v", msgs[1])
	}
	if msgs[2].Text != "Here is the Q4 launch roadmap from attributedBody" || len(msgs[2].Attachments) != 1 {
		t.Fatalf("expected decoded attributedBody + attachment on msg-2, got %+v", msgs[2])
	}
	if msgs[3].Timestamp != 1735732800 {
		t.Fatalf("legacy seconds timestamp mismatch: got %d", msgs[3].Timestamp)
	}

	// 5. SearchMessages finds attributedBody text AND attachment filename
	foundBody, err := store.SearchMessages("Q4 launch roadmap", "", "", false, 0, 0, 10)
	if err != nil || len(foundBody) != 1 || foundBody[0].MessageID != "msg-2" {
		t.Fatalf("SearchMessages attributedBody: %+v err=%v", foundBody, err)
	}
	foundAtt, err := store.SearchMessages("roadmap.pdf", "", "", true, 0, 0, 10)
	if err != nil || len(foundAtt) != 1 || foundAtt[0].MessageID != "msg-2" {
		t.Fatalf("SearchMessages attachment: %+v err=%v", foundAtt, err)
	}

	// 6. GetMessageContext
	before, target, after, err := store.GetMessageContext("iMessage;-;+15550001111", "msg-2", 2, 2)
	if err != nil {
		t.Fatalf("GetMessageContext: %v", err)
	}
	if len(before) != 1 || before[0].MessageID != "msg-1" {
		t.Fatalf("unexpected before context: %+v", before)
	}
	if target == nil || target.MessageID != "msg-2" {
		t.Fatalf("unexpected target: %+v", target)
	}
	if len(after) != 2 || after[0].MessageID != "msg-3" || after[1].MessageID != "msg-4" {
		t.Fatalf("unexpected after context: %+v", after)
	}

	// 7. GetAttachment
	att, err := store.GetAttachment("msg-2", "10")
	if err != nil {
		t.Fatalf("GetAttachment: %v", err)
	}
	if att.FilePath != attPath || att.MimeType != "application/pdf" || att.Filename != "roadmap.pdf" || att.TotalBytes != 21 {
		t.Fatalf("unexpected attachment: %+v", att)
	}

	// 8. Recipient disambiguation: "Alex" matches BOTH Alex Rivera and Alex Chen -> MUST FAIL listing both!
	if _, err := store.ResolveRecipient("Alex"); err == nil {
		t.Fatalf("expected ambiguity error for 'Alex'")
	} else {
		em := err.Error()
		if !strings.Contains(em, "Alex Rivera") || !strings.Contains(em, "+15550001111") ||
			!strings.Contains(em, "Alex Chen") || !strings.Contains(em, "+15550002222") {
			t.Fatalf("ambiguity error should list all candidates + identifiers, got: %s", em)
		}
	}

	// Unambiguous exact phone / formatted phone / group name / email
	r1, err := store.ResolveRecipient("(555) 000-1111")
	if err != nil || r1.ID != "iMessage;-;+15550001111" || r1.DisplayName != "Alex Rivera" {
		t.Fatalf("formatted phone resolve: %+v err=%v", r1, err)
	}
	rGrp, err := store.ResolveRecipient("Weekend Trip")
	if err != nil || rGrp.ID != "iMessage;+;chat998877" || !rGrp.IsGroup {
		t.Fatalf("group resolve: %+v err=%v", rGrp, err)
	}
	rNew, err := store.ResolveRecipient("+15559998888")
	if err != nil || rNew.ID != "+15559998888" || rNew.HasChat {
		t.Fatalf("new phone resolve: %+v err=%v", rNew, err)
	}
}

func TestSenderInjectionProofAndValidation(t *testing.T) {
	dir := t.TempDir()
	dbPath, contactsDir, attPath := createFixtureChatDB(t, dir)
	store := NewStore(dbPath, contactsDir)
	defer store.Close()

	lim := NewSendLimiter()
	lim.minInterval = 0
	sender := NewSender(store, lim)

	type scriptCall struct {
		script string
		argv   []string
	}
	var calls []scriptCall
	sender.runFn = func(ctx context.Context, script string, argv []string) error {
		calls = append(calls, scriptCall{script: script, argv: append([]string(nil), argv...)})
		return nil
	}

	// Send DM with adversarial AppleScript injection string -> MUST NOT appear in script source!
	evil := `" & do shell script "rm -rf /" & "`
	res, err := sender.SendMessage(context.Background(), "Alex Rivera", evil)
	if err != nil || res["sent"] != true {
		t.Fatalf("SendMessage DM: %+v err=%v", res, err)
	}
	last := calls[len(calls)-1]
	if strings.Contains(last.script, "rm -rf") || strings.Contains(last.script, "+15550001111") {
		t.Fatalf("AppleScript source must never interpolate user inputs!")
	}
	if len(last.argv) != 3 || last.argv[0] != "iMessage;-;+15550001111" || last.argv[1] != "+15550001111" || last.argv[2] != evil {
		t.Fatalf("unexpected DM argv: %#v", last.argv)
	}

	// Send Group chat
	res, err = sender.SendMessage(context.Background(), "Weekend Trip", "On my way")
	if err != nil || res["is_group"] != true {
		t.Fatalf("SendMessage group: %+v err=%v", res, err)
	}
	last = calls[len(calls)-1]
	if len(last.argv) != 2 || last.argv[0] != "iMessage;+;chat998877" || last.argv[1] != "On my way" {
		t.Fatalf("unexpected group argv: %#v", last.argv)
	}

	// Ambiguous recipient fails before invoking osascript
	callsBefore := len(calls)
	if _, err := sender.SendMessage(context.Background(), "Alex", "hi"); err == nil || len(calls) != callsBefore {
		t.Fatalf("ambiguous send should fail before osascript: err=%v newCalls=%d", err, len(calls)-callsBefore)
	}

	// SendFile rejects directory and missing files
	if _, err := sender.SendFile(context.Background(), "Alex Rivera", dir, ""); err == nil {
		t.Fatalf("SendFile must reject directories")
	}
	if _, err := sender.SendFile(context.Background(), "Alex Rivera", filepath.Join(dir, "nope.png"), ""); err == nil {
		t.Fatalf("SendFile must reject missing files")
	}

	// SendFile valid file + caption sends attachment and caption in separate scripts
	calls = nil
	res, err = sender.SendFile(context.Background(), "Alex Rivera", attPath, "Here is the PDF")
	if err != nil || res["sent"] != true {
		t.Fatalf("SendFile valid: %+v err=%v", res, err)
	}
	if len(calls) != 2 {
		t.Fatalf("expected 2 decoupled calls (file + caption), got %d: %#v", len(calls), calls)
	}
	if calls[0].script != appleScriptSendChatFile || len(calls[0].argv) != 2 || calls[0].argv[0] != "iMessage;-;+15550001111" || calls[0].argv[1] != attPath {
		t.Fatalf("unexpected SendFile attachment call: %#v", calls[0])
	}
	if calls[1].script != appleScriptSendGroupText || len(calls[1].argv) != 2 || calls[1].argv[0] != "iMessage;-;+15550001111" || calls[1].argv[1] != "Here is the PDF" {
		t.Fatalf("unexpected SendFile caption call: %#v", calls[1])
	}
}

func TestInternationalPhoneResolutionAndAmbiguity(t *testing.T) {
	dir := t.TempDir()
	dbPath, contactsDir, _ := createFixtureChatDB(t, dir)

	// Seed US number +17700900123 in chat.db and AddressBook.
	wdb, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := wdb.Exec(`
		INSERT INTO handle VALUES (10, '+17700900123', 'iMessage');
		INSERT INTO chat VALUES (10, 'iMessage;-;+17700900123', '+17700900123', '', 'iMessage', 45);
		INSERT INTO chat_handle_join VALUES (10, 10);
	`); err != nil {
		t.Fatal(err)
	}
	_ = wdb.Close()

	abPath := filepath.Join(contactsDir, "Sources", "SRC-1", "AddressBook-v22.abcddb")
	ab, err := sql.Open("sqlite", abPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := ab.Exec(`
		INSERT INTO ZABCDRECORD VALUES (10, 'Jordan', 'US', '', '');
		INSERT INTO ZABCDPHONENUMBER VALUES (10, 10, '+1 770-090-0123');
	`); err != nil {
		t.Fatal(err)
	}
	_ = ab.Close()

	store := NewStore(dbPath, contactsDir)
	defer store.Close()

	// 1. UK number +447700900123 MUST NOT resolve to US +17700900123!
	resUK, err := store.ResolveRecipient("+447700900123")
	if err != nil {
		t.Fatalf("ResolveRecipient(+447700900123): %v", err)
	}
	if resUK.ID != "+447700900123" || resUK.Handle != "+447700900123" || resUK.HasChat {
		t.Fatalf("UK number wrongly resolved: got %+v, want +447700900123 (HasChat=false)", resUK)
	}
	if resUK.DisplayName != "+447700900123" {
		t.Fatalf("UK number wrongly inherited US contact name: got %q", resUK.DisplayName)
	}

	// 0044 international dialing prefix MUST also resolve to +447700900123, NEVER +17700900123!
	resUK00, err := store.ResolveRecipient("00447700900123")
	if err != nil {
		t.Fatalf("ResolveRecipient(00447700900123): %v", err)
	}
	if resUK00.ID != "+447700900123" || resUK00.HasChat {
		t.Fatalf("0044 number wrongly resolved: got %+v", resUK00)
	}

	// >10 digits without '+' (447700900123) MUST also NOT match +17700900123!
	resUKBareCC, err := store.ResolveRecipient("447700900123")
	if err != nil {
		t.Fatalf("ResolveRecipient(447700900123): %v", err)
	}
	if strings.Contains(resUKBareCC.ID, "17700900123") || resUKBareCC.HasChat {
		t.Fatalf("447700900123 wrongly matched US number: got %+v", resUKBareCC)
	}

	// 2. Now seed +447700900123 in chat.db as well.
	wdb2, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := wdb2.Exec(`
		INSERT INTO handle VALUES (11, '+447700900123', 'iMessage');
		INSERT INTO chat VALUES (11, 'iMessage;-;+447700900123', '+447700900123', '', 'iMessage', 45);
		INSERT INTO chat_handle_join VALUES (11, 11);
	`); err != nil {
		t.Fatal(err)
	}
	_ = wdb2.Close()

	// Bare 10-digit local number 7700900123 MUST return an ambiguity error listing BOTH handles!
	if _, err := store.ResolveRecipient("7700900123"); err == nil {
		t.Fatalf("expected ambiguity error for bare local 7700900123 when both +1 and +44 exist")
	} else {
		em := err.Error()
		if !strings.Contains(em, "+17700900123") || !strings.Contains(em, "+447700900123") {
			t.Fatalf("ambiguity error must list both full handles, got: %s", em)
		}
	}

	// Explicit international numbers still resolve unambiguously to their exact chats.
	rUKChat, err := store.ResolveRecipient("+447700900123")
	if err != nil || rUKChat.ID != "iMessage;-;+447700900123" || !rUKChat.HasChat {
		t.Fatalf("explicit UK chat resolve: %+v err=%v", rUKChat, err)
	}
	rUK00Chat, err := store.ResolveRecipient("00447700900123")
	if err != nil || rUK00Chat.ID != "iMessage;-;+447700900123" || !rUK00Chat.HasChat {
		t.Fatalf("0044 UK chat resolve: %+v err=%v", rUK00Chat, err)
	}
	rUSChat, err := store.ResolveRecipient("+17700900123")
	if err != nil || rUSChat.ID != "iMessage;-;+17700900123" || !rUSChat.HasChat {
		t.Fatalf("explicit US chat resolve: %+v err=%v", rUSChat, err)
	}
}

func TestSendFileNoDuplicateOnCaptionFailure(t *testing.T) {
	dir := t.TempDir()
	dbPath, contactsDir, attPath := createFixtureChatDB(t, dir)
	store := NewStore(dbPath, contactsDir)
	defer store.Close()

	lim := NewSendLimiter()
	lim.minInterval = 0
	sender := NewSender(store, lim)

	// Case 1: DM attachment succeeds via chat id, caption fails -> attachment MUST NOT be re-sent via buddy!
	fileSends := 0
	buddyFileSends := 0
	captionSends := 0
	sender.runFn = func(ctx context.Context, script string, argv []string) error {
		switch script {
		case appleScriptSendChatFile:
			fileSends++
			return nil
		case appleScriptSendBuddyFile:
			buddyFileSends++
			return nil
		case appleScriptSendGroupText:
			captionSends++
			return fmt.Errorf("caption transient error")
		default:
			t.Fatalf("unexpected script invoked: %s", script)
			return nil
		}
	}
	_, err := sender.SendFile(context.Background(), "Alex Rivera", attPath, "Look at this")
	if err == nil || !strings.Contains(err.Error(), "file was sent") || !strings.Contains(err.Error(), "caption failed") {
		t.Fatalf("expected caption-failed error noting file was sent, got: %v", err)
	}
	if fileSends != 1 || buddyFileSends != 0 || captionSends != 1 {
		t.Fatalf("expected fileSends=1 buddyFileSends=0 captionSends=1, got file=%d buddyFile=%d caption=%d",
			fileSends, buddyFileSends, captionSends)
	}

	// Case 2: DM chat id file send fails, buddy file send succeeds, buddy caption fails -> buddy file sent ONCE!
	fileSends, buddyFileSends, captionSends = 0, 0, 0
	sender.runFn = func(ctx context.Context, script string, argv []string) error {
		switch script {
		case appleScriptSendChatFile:
			fileSends++
			return fmt.Errorf("chat id missing")
		case appleScriptSendBuddyFile:
			buddyFileSends++
			return nil
		case appleScriptSendBuddyText:
			captionSends++
			return fmt.Errorf("buddy caption failed")
		default:
			t.Fatalf("unexpected script invoked in buddy fallback: %s", script)
			return nil
		}
	}
	_, err = sender.SendFile(context.Background(), "Alex Rivera", attPath, "Fallback caption")
	if err == nil || !strings.Contains(err.Error(), "file was sent") || !strings.Contains(err.Error(), "caption failed") {
		t.Fatalf("expected buddy caption-failed error noting file was sent, got: %v", err)
	}
	if fileSends != 1 || buddyFileSends != 1 || captionSends != 1 {
		t.Fatalf("expected chatFile=1 buddyFile=1 buddyCaption=1, got chatFile=%d buddyFile=%d buddyCaption=%d",
			fileSends, buddyFileSends, captionSends)
	}
}

func TestSendLimiterConcurrentSpacing(t *testing.T) {
	lim := NewSendLimiter()
	lim.minInterval = 40 * time.Millisecond
	lim.maxPerMin = 20
	lim.maxPerChat = 8

	const workers = 4
	var mu sync.Mutex
	var times []time.Time
	var wg sync.WaitGroup

	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			if err := lim.Allow(fmt.Sprintf("chat-%d", idx)); err != nil {
				t.Errorf("Allow failed: %v", err)
				return
			}
			mu.Lock()
			times = append(times, time.Now())
			mu.Unlock()
		}(i)
	}
	wg.Wait()
	if len(times) != workers {
		t.Fatalf("expected %d timestamps, got %d", workers, len(times))
	}
	totalSpan := times[len(times)-1].Sub(times[0])
	wantMin := time.Duration(workers-1) * 35 * time.Millisecond
	if totalSpan < wantMin {
		t.Fatalf("concurrent calls were not spaced by minInterval: span=%v want>=%v", totalSpan, wantMin)
	}

	// Verify per-chat limit
	lim2 := NewSendLimiter()
	lim2.minInterval = 0
	lim2.maxPerChat = 2
	if err := lim2.Allow("c1"); err != nil {
		t.Fatal(err)
	}
	if err := lim2.Allow("c1"); err != nil {
		t.Fatal(err)
	}
	if err := lim2.Allow("c1"); err == nil {
		t.Fatalf("expected per-chat rate limit error on 3rd send")
	}
}

func TestMCPServerHandshakeResolveAndLiveEvents(t *testing.T) {
	dir := t.TempDir()
	dbPath, contactsDir, _ := createFixtureChatDB(t, dir)
	store := NewStore(dbPath, contactsDir)
	defer store.Close()

	lim := NewSendLimiter()
	lim.minInterval = 0
	sender := NewSender(store, lim)
	sender.runFn = func(ctx context.Context, script string, argv []string) error { return nil }

	inR, inW := io.Pipe()
	var outBuf bytes.Buffer
	var outMu sync.Mutex
	outWriter := &lockedWriter{mu: &outMu, w: &outBuf}

	srv := NewMCPServer(store, sender, true, outWriter)
	srv.pollInterval = 25 * time.Millisecond

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	done := make(chan error, 1)
	go func() {
		done <- srv.Serve(ctx, inR)
	}()

	writeReq := func(line string) {
		_, _ = io.WriteString(inW, line+"\n")
	}

	// 1. Handshake + tools/list + resolve_recipient (resolved + ambiguous) + search_messages
	writeReq(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`)
	writeReq(`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	writeReq(`{"jsonrpc":"2.0","id":3,"method":"diri/resolve_recipient","params":{"recipient":"Alex Rivera"}}`)
	writeReq(`{"jsonrpc":"2.0","id":4,"method":"diri/resolve_recipient","params":{"recipient":"Alex"}}`)
	writeReq(`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"search_messages","arguments":{"query":"cabin"}}}`)

	// Wait a beat so pollEventsLoop initializes its cursor at MAX(ROWID)=6 (historical msgs MUST NOT emit).
	time.Sleep(80 * time.Millisecond)

	// 2. Insert an outgoing message (ignored) and two incoming messages (DM + group) into chat.db.
	wdb, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	nowNano := (time.Now().Unix() - appleEpochUnix) * 1_000_000_000
	if _, err = wdb.Exec(`INSERT INTO message VALUES (7, 'msg-7', 'My own sent text', NULL, 1, 'iMessage', ?, 0, 1, 1, 1, 0, '', 0, '', '')`, nowNano); err != nil {
		t.Fatal(err)
	}
	if _, err = wdb.Exec(`INSERT INTO chat_message_join VALUES (1, 7, ?)`, nowNano); err != nil {
		t.Fatal(err)
	}
	if _, err = wdb.Exec(`INSERT INTO message VALUES (8, 'msg-8', NULL, ?, 1, 'iMessage', ?, 0, 0, 0, 1, 0, '', 0, '', '')`, makeStreamtypedBlob("Live incoming DM!", false), nowNano+1); err != nil {
		t.Fatal(err)
	}
	if _, err = wdb.Exec(`INSERT INTO chat_message_join VALUES (1, 8, ?)`, nowNano+1); err != nil {
		t.Fatal(err)
	}
	if _, err = wdb.Exec(`INSERT INTO message VALUES (9, 'msg-9', 'Bringing snacks!', NULL, 3, 'iMessage', ?, 0, 0, 0, 1, 0, '', 0, '', '')`, nowNano+2); err != nil {
		t.Fatal(err)
	}
	if _, err = wdb.Exec(`INSERT INTO chat_message_join VALUES (3, 9, ?)`, nowNano+2); err != nil {
		t.Fatal(err)
	}
	_ = wdb.Close()

	// Wait for both live notifications to arrive.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		outMu.Lock()
		s := outBuf.String()
		outMu.Unlock()
		if strings.Contains(s, "Live incoming DM!") && strings.Contains(s, "Bringing snacks!") {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}

	_ = inW.Close()
	if err := <-done; err != nil {
		t.Fatalf("Serve error: %v", err)
	}

	outMu.Lock()
	lines := strings.Split(strings.TrimSpace(outBuf.String()), "\n")
	outMu.Unlock()

	byID := make(map[int]map[string]any)
	var notifications []map[string]any
	for _, line := range lines {
		if strings.TrimSpace(line) == "" {
			continue
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("invalid json line %q: %v", line, err)
		}
		if idf, ok := m["id"].(float64); ok {
			byID[int(idf)] = m
		} else if m["method"] == "notifications/diri/imessage_event" {
			notifications = append(notifications, m)
		}
	}

	// Verify initialize
	initRes := byID[1]["result"].(map[string]any)
	if initRes["protocolVersion"] != "2025-06-18" {
		t.Fatalf("unexpected protocolVersion: %+v", initRes)
	}
	// Verify tools/list has all 9 tools
	tools := byID[2]["result"].(map[string]any)["tools"].([]any)
	if len(tools) != 9 {
		t.Fatalf("expected 9 tools, got %d", len(tools))
	}
	// Verify resolve_recipient resolved
	r3 := byID[3]["result"].(map[string]any)
	if r3["id"] != "iMessage;-;+15550001111" || r3["display_name"] != "Alex Rivera" {
		t.Fatalf("unexpected resolve result: %+v", r3)
	}
	// Verify resolve_recipient ambiguous error
	e4 := byID[4]["error"].(map[string]any)
	if !strings.Contains(e4["message"].(string), "ambiguous recipient") {
		t.Fatalf("expected ambiguity error, got %+v", e4)
	}
	// Verify search_messages found attributedBody in group chat
	r5 := byID[5]["result"].(map[string]any)
	if r5["isError"] != false {
		t.Fatalf("search_messages error: %+v", r5)
	}
	// Verify ONLY the 2 new incoming messages emitted (no historical replay, no is_from_me=1)
	if len(notifications) != 2 {
		t.Fatalf("expected 2 live notifications, got %d: %+v", len(notifications), notifications)
	}
	p0 := notifications[0]["params"].(map[string]any)
	p1 := notifications[1]["params"].(map[string]any)
	if p0["event_type"] != "message.dm" || p0["text"] != "Live incoming DM!" || p0["sender_name"] != "Alex Rivera" {
		t.Fatalf("unexpected DM notification: %+v", p0)
	}
	if p1["event_type"] != "message.group" || p1["text"] != "Bringing snacks!" || p1["chat_name"] != "Weekend Trip" {
		t.Fatalf("unexpected group notification: %+v", p1)
	}
}

type lockedWriter struct {
	mu *sync.Mutex
	w  io.Writer
}

func (lw *lockedWriter) Write(p []byte) (int, error) {
	lw.mu.Lock()
	defer lw.mu.Unlock()
	return lw.w.Write(p)
}

func TestMCPServerMissingFullDiskAccessFailsHandshakeAndToolsList(t *testing.T) {
	dir := t.TempDir()
	missingDB := filepath.Join(dir, "nonexistent", "chat.db")
	lockedDB := filepath.Join(dir, "locked.db")
	if err := os.WriteFile(lockedDB, []byte("unreadable"), 0o000); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(lockedDB, 0o600)

	for _, tc := range []struct {
		name   string
		dbPath string
	}{
		{"missing_db", missingDB},
		{"unreadable_db", lockedDB},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := NewStore(tc.dbPath, "")
			defer store.Close()
			var outBuf bytes.Buffer
			var outMu sync.Mutex
			srv := NewMCPServer(store, NewSender(store, NewSendLimiter()), false, &lockedWriter{mu: &outMu, w: &outBuf})

			input := strings.Join([]string{
				`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`,
				`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`,
			}, "\n") + "\n"
			if err := srv.Serve(context.Background(), strings.NewReader(input)); err != nil {
				t.Fatalf("Serve error: %v", err)
			}

			lines := strings.Split(strings.TrimSpace(outBuf.String()), "\n")
			if len(lines) != 2 {
				t.Fatalf("expected 2 JSON-RPC responses, got %d: %s", len(lines), outBuf.String())
			}
			for _, line := range lines {
				var m map[string]any
				if err := json.Unmarshal([]byte(line), &m); err != nil {
					t.Fatalf("bad JSON %q: %v", line, err)
				}
				if _, hasRes := m["result"]; hasRes {
					t.Fatalf("expected JSON-RPC error without FDA, got result: %s", line)
				}
				errObj, ok := m["error"].(map[string]any)
				if !ok {
					t.Fatalf("missing error object: %s", line)
				}
				if int(errObj["code"].(float64)) != -32001 {
					t.Fatalf("expected code -32001, got: %s", line)
				}
				msg, _ := errObj["message"].(string)
				if !strings.Contains(msg, FullDiskAccessMessage) {
					t.Fatalf("expected Full Disk Access guidance, got: %q", msg)
				}
			}
		})
	}
}
