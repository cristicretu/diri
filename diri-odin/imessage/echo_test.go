package main

import (
	"database/sql"
	"path/filepath"
	"testing"
	"time"
)

func TestEchoSuppressionAndSelfChatEvents(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "chat.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	schema := `
CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, chat_identifier TEXT, display_name TEXT, style INTEGER, account_login TEXT);
CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, handle_id INTEGER, service TEXT, date INTEGER, is_from_me INTEGER, is_read INTEGER, cache_has_attachments INTEGER, associated_message_type INTEGER);
CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER);
INSERT INTO handle VALUES (1, '+15551110000', 'iMessage'), (2, '+15552220000', 'iMessage');
INSERT INTO chat VALUES (1, 'iMessage;-;+15551110000', '+15551110000', 'Me', 45, 'P:+15551110000');
INSERT INTO chat VALUES (2, 'iMessage;-;+15552220000', '+15552220000', 'Alex', 45, 'P:+15551110000');
INSERT INTO chat VALUES (3, 'iMessage;+;chat999', 'chat999', 'Dev Squad', 43, 'P:+15551110000');
`
	if _, err := db.Exec(schema); err != nil {
		t.Fatal(err)
	}

	nowNano := (time.Now().Unix() - appleEpochUnix) * 1_000_000_000
	echo := NewEchoTracker()
	echo.RememberPending("iMessage;-;+15551110000", "+15551110000", "Fixed on branch fix/auth", false)

	inserts := []string{
		// 1. Agent echo in self-chat -> must be suppressed
		`INSERT INTO message VALUES (1, 'g1', 'Fixed on branch fix/auth', NULL, 1, 'iMessage', ?, 1, 1, 0, 0)`,
		`INSERT INTO chat_message_join VALUES (1, 1, ?)`,
		// 2. Human-typed message in self-chat -> must emit message.self with IsSelfChat=true
		`INSERT INTO message VALUES (2, 'g2', 'run the test suite', NULL, 1, 'iMessage', ?, 1, 1, 0, 0)`,
		`INSERT INTO chat_message_join VALUES (1, 2, ?)`,
		// 3. Casual outgoing DM to Alex -> must NOT emit
		`INSERT INTO message VALUES (3, 'g3', 'see you at 8', NULL, 2, 'iMessage', ?, 1, 1, 0, 0)`,
		`INSERT INTO chat_message_join VALUES (2, 3, ?)`,
		// 4. Owner typing @diri in group -> must emit message.self with IsSelfChat=false, IsGroup=true
		`INSERT INTO message VALUES (4, 'g4', '@diri check CI status', NULL, 0, 'iMessage', ?, 1, 1, 0, 0)`,
		`INSERT INTO chat_message_join VALUES (3, 4, ?)`,
	}
	for i := 0; i < len(inserts); i += 2 {
		ts := nowNano + int64(i)
		if _, err := db.Exec(inserts[i], ts); err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(inserts[i+1], ts); err != nil {
			t.Fatal(err)
		}
	}
	_ = db.Close()

	st := NewStore(dbPath, filepath.Join(dir, "no-contacts"))
	defer st.Close()
	evs, next, err := st.PollEventsSince(0, true, echo)
	if err != nil {
		t.Fatalf("PollEventsSince: %v", err)
	}
	if next != 4 {
		t.Fatalf("expected cursor 4, got %d", next)
	}
	if len(evs) != 2 {
		t.Fatalf("expected 2 events (self-chat + group @diri), got %d: %+v", len(evs), evs)
	}
	if evs[0].EventType != "message.self" || !evs[0].IsSelfChat || !evs[0].IsFromMe || evs[0].Text != "run the test suite" {
		t.Fatalf("unexpected self-chat event: %+v", evs[0])
	}
	if evs[1].EventType != "message.self" || evs[1].IsSelfChat || !evs[1].IsGroup || evs[1].Text != "@diri check CI status" {
		t.Fatalf("unexpected group command event: %+v", evs[1])
	}
}
