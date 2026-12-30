package main

import (
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

type Chat struct {
	ChatID           string `json:"chat_id"`
	PeerType         string `json:"peer_type"` // user | chat | channel
	PeerID           int64  `json:"peer_id"`
	AccessHash       int64  `json:"-"`
	Name             string `json:"name"`
	Username         string `json:"username,omitempty"`
	Phone            string `json:"phone,omitempty"`
	IsGroup          bool   `json:"is_group"`
	IsChannel        bool   `json:"is_channel,omitempty"`
	LastMessageTime  int64  `json:"last_message_time"`
	LastMessage      string `json:"last_message,omitempty"`
	LastSender       string `json:"last_sender,omitempty"`
	UnreadCount      int    `json:"unread_count"`
	PreserveUsername bool   `json:"-"`
}

type Contact struct {
	UserID           string `json:"user_id"`
	AccessHash       int64  `json:"-"`
	Phone            string `json:"phone,omitempty"`
	Username         string `json:"username,omitempty"`
	FirstName        string `json:"first_name,omitempty"`
	LastName         string `json:"last_name,omitempty"`
	DisplayName      string `json:"display_name"`
	PreserveUsername bool   `json:"-"`
}

type Message struct {
	ID           string `json:"id"`
	ChatID       string `json:"chat_id"`
	ChatName     string `json:"chat_name,omitempty"`
	SenderID     string `json:"sender_id"`
	SenderName   string `json:"sender_name,omitempty"`
	Content      string `json:"content,omitempty"`
	Caption      string `json:"caption,omitempty"`
	Timestamp    int64  `json:"timestamp"`
	TimestampISO string `json:"timestamp_iso"`
	IsFromMe     bool   `json:"is_from_me"`
	MediaType    string `json:"media_type,omitempty"`
	MimeType     string `json:"mime_type,omitempty"`
	Filename     string `json:"filename,omitempty"`
	FileSize     int64  `json:"file_size,omitempty"`
	ReplyToID    string `json:"reply_to_id,omitempty"`
	LocalPath    string `json:"local_path,omitempty"`
	HasMedia     bool   `json:"has_media,omitempty"`
}

type MessageStore struct {
	db     *sql.DB
	hasFTS bool
}

func OpenMessageStore(dbPath string) (*MessageStore, error) {
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o700); err != nil {
		return nil, err
	}
	dsn := fmt.Sprintf("file:%s?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(1)", dbPath)
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	if err := db.Ping(); err != nil {
		_ = db.Close()
		return nil, err
	}
	_ = os.Chmod(dbPath, 0o600)

	s := &MessageStore{db: db}
	if err := s.migrate(); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

func (s *MessageStore) Close() error {
	if s == nil || s.db == nil {
		return nil
	}
	return s.db.Close()
}

func (s *MessageStore) migrate() error {
	schema := `
CREATE TABLE IF NOT EXISTS meta (
	key TEXT PRIMARY KEY,
	value TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS chats (
	chat_id TEXT PRIMARY KEY,
	peer_type TEXT NOT NULL DEFAULT 'user',
	peer_id INTEGER NOT NULL DEFAULT 0,
	access_hash INTEGER NOT NULL DEFAULT 0,
	name TEXT NOT NULL DEFAULT '',
	username TEXT NOT NULL DEFAULT '',
	phone TEXT NOT NULL DEFAULT '',
	is_group INTEGER NOT NULL DEFAULT 0,
	is_channel INTEGER NOT NULL DEFAULT 0,
	last_message_time INTEGER NOT NULL DEFAULT 0,
	unread_count INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS contacts (
	user_id TEXT PRIMARY KEY,
	access_hash INTEGER NOT NULL DEFAULT 0,
	phone TEXT NOT NULL DEFAULT '',
	username TEXT NOT NULL DEFAULT '',
	first_name TEXT NOT NULL DEFAULT '',
	last_name TEXT NOT NULL DEFAULT '',
	full_name TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS messages (
	id INTEGER NOT NULL,
	chat_id TEXT NOT NULL,
	sender_id TEXT NOT NULL DEFAULT '',
	sender_name TEXT NOT NULL DEFAULT '',
	content TEXT NOT NULL DEFAULT '',
	caption TEXT NOT NULL DEFAULT '',
	timestamp INTEGER NOT NULL DEFAULT 0,
	is_from_me INTEGER NOT NULL DEFAULT 0,
	media_type TEXT NOT NULL DEFAULT '',
	mime_type TEXT NOT NULL DEFAULT '',
	filename TEXT NOT NULL DEFAULT '',
	file_size INTEGER NOT NULL DEFAULT 0,
	reply_to_id INTEGER NOT NULL DEFAULT 0,
	local_path TEXT NOT NULL DEFAULT '',
	PRIMARY KEY (id, chat_id)
);

CREATE INDEX IF NOT EXISTS idx_messages_chat_ts ON messages(chat_id, timestamp DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_messages_ts ON messages(timestamp DESC, id DESC);
`
	if _, err := s.db.Exec(schema); err != nil {
		return err
	}

	ftsSchema := `
CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
	msg_id UNINDEXED,
	chat_id UNINDEXED,
	content,
	caption,
	filename,
	sender_name,
	tokenize = 'unicode61'
);
`
	if _, err := s.db.Exec(ftsSchema); err == nil {
		s.hasFTS = true
	}
	return nil
}

func (s *MessageStore) GetMeta(key string) string {
	if s == nil || s.db == nil {
		return ""
	}
	var val string
	if err := s.db.QueryRow(`SELECT value FROM meta WHERE key = ?`, key).Scan(&val); err != nil {
		return ""
	}
	return val
}

func (s *MessageStore) SetMeta(key, value string) error {
	if s == nil || s.db == nil {
		return nil
	}
	_, err := s.db.Exec(`INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value`, key, value)
	return err
}

// WipeAll removes all cached conversations, messages, contacts, search entries, and metadata,
// then vacuums the SQLite file so removed content does not remain on disk.
func (s *MessageStore) WipeAll() error {
	if s == nil || s.db == nil {
		return nil
	}
	stmts := []string{
		`DELETE FROM messages`,
		`DELETE FROM chats`,
		`DELETE FROM contacts`,
		`DELETE FROM meta`,
	}
	if s.hasFTS {
		stmts = append(stmts, `DELETE FROM messages_fts`)
	}
	for _, q := range stmts {
		if _, err := s.db.Exec(q); err != nil {
			return err
		}
	}
	_, _ = s.db.Exec(`VACUUM`)
	return nil
}

// EnsureOwner ensures the local cache belongs to ownerID; if a different account previously
// owned this database, all cached rows are wiped first.
func (s *MessageStore) EnsureOwner(ownerID string) (wiped bool, err error) {
	if s == nil || s.db == nil || strings.TrimSpace(ownerID) == "" {
		return false, nil
	}
	prev := s.GetMeta("owner_id")
	if prev != "" && prev != ownerID {
		if err := s.WipeAll(); err != nil {
			return false, err
		}
		wiped = true
	}
	if prev != ownerID {
		if err := s.SetMeta("owner_id", ownerID); err != nil {
			return wiped, err
		}
	}
	return wiped, nil
}

func (s *MessageStore) UpsertChat(c Chat) error {
	if c.ChatID == "" {
		return nil
	}
	ig := 0
	if c.IsGroup {
		ig = 1
	}
	ic := 0
	if c.IsChannel {
		ic = 1
	}
	if c.PeerType == "" {
		c.PeerType = "user"
	}
	uname := strings.TrimPrefix(strings.TrimSpace(c.Username), "@")
	if uname != "" {
		low := strings.ToLower(uname)
		if _, err := s.db.Exec(`UPDATE chats SET username = '' WHERE LOWER(username) = ? AND chat_id != ?`, low, c.ChatID); err != nil {
			return err
		}
		if _, err := s.db.Exec(`UPDATE contacts SET username = '' WHERE LOWER(username) = ? AND user_id != ?`, low, c.ChatID); err != nil {
			return err
		}
	}
	usernameClause := `username = excluded.username,`
	if c.PreserveUsername {
		usernameClause = `username = CASE WHEN excluded.username != '' THEN excluded.username ELSE chats.username END,`
	}
	_, err := s.db.Exec(`
		INSERT INTO chats(chat_id, peer_type, peer_id, access_hash, name, username, phone, is_group, is_channel, last_message_time, unread_count)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(chat_id) DO UPDATE SET
			peer_type = CASE WHEN excluded.peer_type != '' THEN excluded.peer_type ELSE chats.peer_type END,
			peer_id = CASE WHEN excluded.peer_id != 0 THEN excluded.peer_id ELSE chats.peer_id END,
			access_hash = CASE WHEN excluded.access_hash != 0 THEN excluded.access_hash ELSE chats.access_hash END,
			name = CASE WHEN excluded.name != '' THEN excluded.name ELSE chats.name END,
			`+usernameClause+`
			phone = CASE WHEN excluded.phone != '' THEN excluded.phone ELSE chats.phone END,
			is_group = CASE WHEN excluded.is_group = 1 THEN 1 ELSE chats.is_group END,
			is_channel = CASE WHEN excluded.is_channel = 1 THEN 1 ELSE chats.is_channel END,
			last_message_time = MAX(chats.last_message_time, excluded.last_message_time),
			unread_count = CASE WHEN excluded.unread_count >= 0 THEN excluded.unread_count ELSE chats.unread_count END
	`, c.ChatID, c.PeerType, c.PeerID, c.AccessHash, c.Name, uname, normalizePhoneDigits(c.Phone), ig, ic, c.LastMessageTime, c.UnreadCount)
	if err != nil {
		return err
	}
	if !c.PreserveUsername && c.PeerType == "user" {
		_, _ = s.db.Exec(`UPDATE contacts SET username = ? WHERE user_id = ?`, uname, c.ChatID)
	}
	return nil
}

func (s *MessageStore) IncrementUnread(chatID string, delta int, lastTime int64) error {
	if chatID == "" {
		return nil
	}
	_, err := s.db.Exec(`
		UPDATE chats SET
			last_message_time = MAX(last_message_time, ?),
			unread_count = MAX(0, unread_count + ?)
		WHERE chat_id = ?
	`, lastTime, delta, chatID)
	return err
}

func (s *MessageStore) UpsertContact(c Contact) error {
	if c.UserID == "" {
		return nil
	}
	full := strings.TrimSpace(c.DisplayName)
	if full == "" {
		full = strings.TrimSpace(strings.TrimSpace(c.FirstName) + " " + strings.TrimSpace(c.LastName))
	}
	uname := strings.TrimPrefix(strings.TrimSpace(c.Username), "@")
	if uname != "" {
		low := strings.ToLower(uname)
		if _, err := s.db.Exec(`UPDATE contacts SET username = '' WHERE LOWER(username) = ? AND user_id != ?`, low, c.UserID); err != nil {
			return err
		}
		if _, err := s.db.Exec(`UPDATE chats SET username = '' WHERE LOWER(username) = ? AND chat_id != ?`, low, c.UserID); err != nil {
			return err
		}
	}
	usernameClause := `username = excluded.username,`
	if c.PreserveUsername {
		usernameClause = `username = CASE WHEN excluded.username != '' THEN excluded.username ELSE contacts.username END,`
	}
	_, err := s.db.Exec(`
		INSERT INTO contacts(user_id, access_hash, phone, username, first_name, last_name, full_name)
		VALUES(?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(user_id) DO UPDATE SET
			access_hash = CASE WHEN excluded.access_hash != 0 THEN excluded.access_hash ELSE contacts.access_hash END,
			phone = CASE WHEN excluded.phone != '' THEN excluded.phone ELSE contacts.phone END,
			`+usernameClause+`
			first_name = CASE WHEN excluded.first_name != '' THEN excluded.first_name ELSE contacts.first_name END,
			last_name = CASE WHEN excluded.last_name != '' THEN excluded.last_name ELSE contacts.last_name END,
			full_name = CASE WHEN excluded.full_name != '' THEN excluded.full_name ELSE contacts.full_name END
	`, c.UserID, c.AccessHash, normalizePhoneDigits(c.Phone), uname, c.FirstName, c.LastName, full)
	if err != nil {
		return err
	}
	if !c.PreserveUsername {
		_, _ = s.db.Exec(`UPDATE chats SET username = ? WHERE chat_id = ? AND peer_type = 'user'`, uname, c.UserID)
	}
	return nil
}

func (s *MessageStore) UpsertMessage(m Message) error {
	msgID, err := strconv.ParseInt(m.ID, 10, 64)
	if err != nil || msgID == 0 || m.ChatID == "" {
		return nil
	}
	replyID, _ := strconv.ParseInt(m.ReplyToID, 10, 64)
	fromMe := 0
	if m.IsFromMe {
		fromMe = 1
	}
	_, err = s.db.Exec(`
		INSERT INTO messages(
			id, chat_id, sender_id, sender_name, content, caption, timestamp, is_from_me,
			media_type, mime_type, filename, file_size, reply_to_id, local_path
		) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
		ON CONFLICT(id, chat_id) DO UPDATE SET
			sender_name = CASE WHEN excluded.sender_name != '' THEN excluded.sender_name ELSE messages.sender_name END,
			content = CASE WHEN excluded.content != '' THEN excluded.content ELSE messages.content END,
			caption = CASE WHEN excluded.caption != '' THEN excluded.caption ELSE messages.caption END,
			local_path = CASE WHEN excluded.local_path != '' THEN excluded.local_path ELSE messages.local_path END
	`,
		msgID, m.ChatID, m.SenderID, m.SenderName, m.Content, m.Caption, m.Timestamp, fromMe,
		m.MediaType, m.MimeType, m.Filename, m.FileSize, replyID, m.LocalPath,
	)
	if err != nil {
		return err
	}
	if s.hasFTS && (m.Content != "" || m.Caption != "" || m.Filename != "") {
		_, _ = s.db.Exec(`DELETE FROM messages_fts WHERE msg_id = ? AND chat_id = ?`, m.ID, m.ChatID)
		_, _ = s.db.Exec(
			`INSERT INTO messages_fts(msg_id, chat_id, content, caption, filename, sender_name) VALUES(?,?,?,?,?,?)`,
			m.ID, m.ChatID, m.Content, m.Caption, m.Filename, m.SenderName,
		)
	}
	return nil
}

func (s *MessageStore) UpdateMessageLocalPath(chatID, msgID, localPath string) error {
	id, err := strconv.ParseInt(msgID, 10, 64)
	if err != nil {
		return err
	}
	_, err = s.db.Exec(`UPDATE messages SET local_path = ? WHERE chat_id = ? AND id = ?`, localPath, chatID, id)
	return err
}

func (s *MessageStore) GetChat(chatID string) (*Chat, error) {
	var c Chat
	var ig, ic int
	err := s.db.QueryRow(`
		SELECT c.chat_id, c.peer_type, c.peer_id, c.access_hash, c.name, c.username, c.phone, c.is_group, c.is_channel, c.last_message_time, c.unread_count,
		       COALESCE((SELECT CASE WHEN content != '' THEN content WHEN caption != '' THEN caption ELSE '[' || media_type || ']' END
		                 FROM messages m WHERE m.chat_id = c.chat_id ORDER BY m.timestamp DESC, m.id DESC LIMIT 1), ''),
		       COALESCE((SELECT sender_name FROM messages m WHERE m.chat_id = c.chat_id ORDER BY m.timestamp DESC, m.id DESC LIMIT 1), '')
		FROM chats c WHERE c.chat_id = ?
	`, chatID).Scan(&c.ChatID, &c.PeerType, &c.PeerID, &c.AccessHash, &c.Name, &c.Username, &c.Phone, &ig, &ic, &c.LastMessageTime, &c.UnreadCount, &c.LastMessage, &c.LastSender)
	if err != nil {
		return nil, err
	}
	c.IsGroup = ig != 0
	c.IsChannel = ic != 0
	if c.Name == "" {
		c.Name = c.DisplayLabel()
	}
	return &c, nil
}

func (c Chat) DisplayLabel() string {
	if c.Name != "" {
		return c.Name
	}
	if c.Username != "" {
		return "@" + c.Username
	}
	return c.ChatID
}

func (s *MessageStore) GetContact(userID string) (*Contact, error) {
	var c Contact
	err := s.db.QueryRow(`
		SELECT user_id, access_hash, phone, username, first_name, last_name, full_name
		FROM contacts WHERE user_id = ?
	`, userID).Scan(&c.UserID, &c.AccessHash, &c.Phone, &c.Username, &c.FirstName, &c.LastName, &c.DisplayName)
	if err != nil {
		return nil, err
	}
	if c.DisplayName == "" {
		c.DisplayName = strings.TrimSpace(c.FirstName + " " + c.LastName)
	}
	if c.DisplayName == "" && c.Username != "" {
		c.DisplayName = "@" + c.Username
	}
	if c.DisplayName == "" {
		c.DisplayName = c.UserID
	}
	return &c, nil
}

func (s *MessageStore) ListChats(query string, limit, offset int, unreadOnly bool) ([]Chat, error) {
	if limit <= 0 || limit > 200 {
		limit = 30
	}
	if offset < 0 {
		offset = 0
	}
	var conds []string
	var args []any
	if unreadOnly {
		conds = append(conds, `c.unread_count > 0`)
	}
	if q := strings.TrimSpace(query); q != "" {
		like := "%" + strings.ToLower(strings.TrimPrefix(q, "@")) + "%"
		conds = append(conds, `(LOWER(c.name) LIKE ? OR LOWER(c.username) LIKE ? OR LOWER(c.chat_id) LIKE ? OR c.phone LIKE ?)`)
		args = append(args, like, like, like, like)
	}
	where := ""
	if len(conds) > 0 {
		where = "WHERE " + strings.Join(conds, " AND ")
	}
	args = append(args, limit, offset)
	rows, err := s.db.Query(`
		SELECT c.chat_id, c.peer_type, c.peer_id, c.access_hash, c.name, c.username, c.phone, c.is_group, c.is_channel, c.last_message_time, c.unread_count,
		       COALESCE((SELECT CASE WHEN content != '' THEN content WHEN caption != '' THEN caption ELSE '[' || media_type || ']' END
		                 FROM messages m WHERE m.chat_id = c.chat_id ORDER BY m.timestamp DESC, m.id DESC LIMIT 1), ''),
		       COALESCE((SELECT sender_name FROM messages m WHERE m.chat_id = c.chat_id ORDER BY m.timestamp DESC, m.id DESC LIMIT 1), '')
		FROM chats c
		`+where+`
		ORDER BY c.last_message_time DESC
		LIMIT ? OFFSET ?
	`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []Chat
	for rows.Next() {
		var c Chat
		var ig, ic int
		if err := rows.Scan(&c.ChatID, &c.PeerType, &c.PeerID, &c.AccessHash, &c.Name, &c.Username, &c.Phone, &ig, &ic, &c.LastMessageTime, &c.UnreadCount, &c.LastMessage, &c.LastSender); err != nil {
			continue
		}
		c.IsGroup = ig != 0
		c.IsChannel = ic != 0
		if c.Name == "" {
			c.Name = c.DisplayLabel()
		}
		out = append(out, c)
	}
	return out, nil
}

func (s *MessageStore) SearchContacts(query string, limit int) ([]Contact, error) {
	if limit <= 0 || limit > 200 {
		limit = 25
	}
	q := strings.TrimSpace(query)
	var rows *sql.Rows
	var err error
	if q == "" {
		rows, err = s.db.Query(`
			SELECT user_id, access_hash, phone, username, first_name, last_name, full_name
			FROM contacts ORDER BY full_name ASC LIMIT ?
		`, limit)
	} else {
		like := "%" + strings.ToLower(strings.TrimPrefix(q, "@")) + "%"
		rows, err = s.db.Query(`
			SELECT user_id, access_hash, phone, username, first_name, last_name, full_name
			FROM contacts
			WHERE LOWER(full_name) LIKE ? OR LOWER(first_name) LIKE ? OR LOWER(last_name) LIKE ? OR LOWER(username) LIKE ? OR phone LIKE ? OR user_id LIKE ?
			ORDER BY full_name ASC LIMIT ?
		`, like, like, like, like, like, like, limit)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Contact
	for rows.Next() {
		var c Contact
		if err := rows.Scan(&c.UserID, &c.AccessHash, &c.Phone, &c.Username, &c.FirstName, &c.LastName, &c.DisplayName); err != nil {
			continue
		}
		if c.DisplayName == "" {
			c.DisplayName = strings.TrimSpace(c.FirstName + " " + c.LastName)
		}
		if c.DisplayName == "" && c.Username != "" {
			c.DisplayName = "@" + c.Username
		}
		if c.DisplayName == "" {
			c.DisplayName = c.UserID
		}
		out = append(out, c)
	}
	return out, nil
}

func (s *MessageStore) ListMessages(chatID string, before, after int64, sender string, hasMedia bool, limit int) ([]Message, error) {
	if limit <= 0 || limit > 200 {
		limit = 30
	}
	var conds []string
	var args []any
	if chatID != "" {
		conds = append(conds, `m.chat_id = ?`)
		args = append(args, chatID)
	}
	if before > 0 {
		conds = append(conds, `m.timestamp < ?`)
		args = append(args, before)
	}
	if after > 0 {
		conds = append(conds, `m.timestamp > ?`)
		args = append(args, after)
	}
	if sender != "" {
		like := "%" + strings.ToLower(strings.TrimSpace(sender)) + "%"
		conds = append(conds, `(LOWER(m.sender_name) LIKE ? OR LOWER(m.sender_id) LIKE ?)`)
		args = append(args, like, like)
	}
	if hasMedia {
		conds = append(conds, `m.media_type != ''`)
	}
	where := ""
	if len(conds) > 0 {
		where = "WHERE " + strings.Join(conds, " AND ")
	}
	args = append(args, limit)
	rows, err := s.db.Query(`
		SELECT m.id, m.chat_id, COALESCE(c.name, ''), m.sender_id, m.sender_name, m.content, m.caption,
		       m.timestamp, m.is_from_me, m.media_type, m.mime_type, m.filename, m.file_size, m.reply_to_id, m.local_path
		FROM messages m
		LEFT JOIN chats c ON c.chat_id = m.chat_id
		`+where+`
		ORDER BY m.timestamp DESC, m.id DESC
		LIMIT ?
	`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	return scanMessages(rows), nil
}

func (s *MessageStore) SearchMessages(query, chatID, sender, mediaType string, after, before int64, limit int) ([]Message, error) {
	if limit <= 0 || limit > 100 {
		limit = 30
	}
	q := strings.TrimSpace(query)
	if q == "" {
		return s.ListMessages(chatID, before, after, sender, mediaType != "", limit)
	}

	var conds []string
	var args []any
	joinFTS := ""

	if s.hasFTS {
		ftsQ := buildFTSQuery(q)
		if ftsQ != "" {
			joinFTS = `JOIN messages_fts f ON f.msg_id = CAST(m.id AS TEXT) AND f.chat_id = m.chat_id`
			conds = append(conds, `messages_fts MATCH ?`)
			args = append(args, ftsQ)
		}
	}
	if joinFTS == "" {
		like := "%" + strings.ToLower(q) + "%"
		conds = append(conds, `(LOWER(m.content) LIKE ? OR LOWER(m.caption) LIKE ? OR LOWER(m.filename) LIKE ? OR LOWER(m.sender_name) LIKE ?)`)
		args = append(args, like, like, like, like)
	}
	if chatID != "" {
		conds = append(conds, `m.chat_id = ?`)
		args = append(args, chatID)
	}
	if sender != "" {
		like := "%" + strings.ToLower(strings.TrimSpace(sender)) + "%"
		conds = append(conds, `(LOWER(m.sender_name) LIKE ? OR LOWER(m.sender_id) LIKE ?)`)
		args = append(args, like, like)
	}
	if mediaType != "" {
		conds = append(conds, `LOWER(m.media_type) = ?`)
		args = append(args, strings.ToLower(mediaType))
	}
	if after > 0 {
		conds = append(conds, `m.timestamp >= ?`)
		args = append(args, after)
	}
	if before > 0 {
		conds = append(conds, `m.timestamp <= ?`)
		args = append(args, before)
	}
	args = append(args, limit)
	rows, err := s.db.Query(`
		SELECT m.id, m.chat_id, COALESCE(c.name, ''), m.sender_id, m.sender_name, m.content, m.caption,
		       m.timestamp, m.is_from_me, m.media_type, m.mime_type, m.filename, m.file_size, m.reply_to_id, m.local_path
		FROM messages m
		`+joinFTS+`
		LEFT JOIN chats c ON c.chat_id = m.chat_id
		WHERE `+strings.Join(conds, " AND ")+`
		ORDER BY m.timestamp DESC, m.id DESC
		LIMIT ?
	`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	return scanMessages(rows), nil
}

func (s *MessageStore) GetMessageContext(chatID, msgID string, beforeN, afterN int) (before []Message, target *Message, after []Message, err error) {
	if beforeN <= 0 || beforeN > 50 {
		beforeN = 5
	}
	if afterN <= 0 || afterN > 50 {
		afterN = 5
	}
	idNum, perr := strconv.ParseInt(strings.TrimSpace(msgID), 10, 64)
	if perr != nil || idNum <= 0 {
		return nil, nil, nil, fmt.Errorf("invalid message_id %q", msgID)
	}
	rows, err := s.db.Query(`
		SELECT m.id, m.chat_id, COALESCE(c.name, ''), m.sender_id, m.sender_name, m.content, m.caption,
		       m.timestamp, m.is_from_me, m.media_type, m.mime_type, m.filename, m.file_size, m.reply_to_id, m.local_path
		FROM messages m
		LEFT JOIN chats c ON c.chat_id = m.chat_id
		WHERE m.chat_id = ? AND m.id = ?
		LIMIT 1
	`, chatID, idNum)
	if err != nil {
		return nil, nil, nil, err
	}
	found := scanMessages(rows)
	rows.Close()
	if len(found) == 0 {
		return nil, nil, nil, fmt.Errorf("message %s not found in chat %s", msgID, chatID)
	}
	target = &found[0]

	bRows, err := s.db.Query(`
		SELECT m.id, m.chat_id, COALESCE(c.name, ''), m.sender_id, m.sender_name, m.content, m.caption,
		       m.timestamp, m.is_from_me, m.media_type, m.mime_type, m.filename, m.file_size, m.reply_to_id, m.local_path
		FROM messages m
		LEFT JOIN chats c ON c.chat_id = m.chat_id
		WHERE m.chat_id = ? AND (m.timestamp < ? OR (m.timestamp = ? AND m.id < ?))
		ORDER BY m.timestamp DESC, m.id DESC
		LIMIT ?
	`, chatID, target.Timestamp, target.Timestamp, idNum, beforeN)
	if err == nil {
		before = scanMessages(bRows)
		bRows.Close()
		for i, j := 0, len(before)-1; i < j; i, j = i+1, j-1 {
			before[i], before[j] = before[j], before[i]
		}
	}

	aRows, err := s.db.Query(`
		SELECT m.id, m.chat_id, COALESCE(c.name, ''), m.sender_id, m.sender_name, m.content, m.caption,
		       m.timestamp, m.is_from_me, m.media_type, m.mime_type, m.filename, m.file_size, m.reply_to_id, m.local_path
		FROM messages m
		LEFT JOIN chats c ON c.chat_id = m.chat_id
		WHERE m.chat_id = ? AND (m.timestamp > ? OR (m.timestamp = ? AND m.id > ?))
		ORDER BY m.timestamp ASC, m.id ASC
		LIMIT ?
	`, chatID, target.Timestamp, target.Timestamp, idNum, afterN)
	if err == nil {
		after = scanMessages(aRows)
		aRows.Close()
	}
	return before, target, after, nil
}

type recipientCandidate struct {
	chatID   string
	name     string
	username string
}

func formatCandidate(c recipientCandidate) string {
	lbl := strings.TrimSpace(c.name)
	if lbl == "" {
		lbl = c.chatID
	}
	if c.username != "" {
		return fmt.Sprintf("%s (@%s, %s)", lbl, strings.TrimPrefix(c.username, "@"), c.chatID)
	}
	return fmt.Sprintf("%s (%s)", lbl, c.chatID)
}

func formatAmbiguousError(input string, cands []recipientCandidate) error {
	sort.Slice(cands, func(i, j int) bool { return cands[i].chatID < cands[j].chatID })
	parts := make([]string, 0, len(cands))
	for _, c := range cands {
		parts = append(parts, formatCandidate(c))
	}
	return fmt.Errorf("ambiguous recipient %q matches %d chats/contacts: %s; specify the exact chat_id or @username", input, len(cands), strings.Join(parts, ", "))
}

// ResolveChatOrContact resolves an explicit numeric chat_id, @username, phone number,
// or unambiguous chat/contact name. If a query matches >1 distinct chat/contact, it
// returns a disambiguation error listing every candidate's name, @username, and chat_id.
func (s *MessageStore) ResolveChatOrContact(input string) (chatID, displayName string, err error) {
	raw := strings.TrimSpace(input)
	if raw == "" {
		return "", "", fmt.Errorf("recipient is required")
	}

	// 1. Explicit numeric chat_id (e.g. "123456", "-123456", "-1001234567890").
	if isNumericChatID(raw) {
		if c, err := s.GetChat(raw); err == nil && c != nil {
			return c.ChatID, c.DisplayLabel(), nil
		}
		if ct, err := s.GetContact(raw); err == nil && ct != nil {
			return ct.UserID, ct.DisplayName, nil
		}
		// Allow explicit numeric chat_id even if not yet cached in SQLite.
		return raw, raw, nil
	}

	// 2. Explicit @username match (exact case-insensitive).
	if strings.HasPrefix(raw, "@") {
		uname := strings.ToLower(strings.TrimPrefix(raw, "@"))
		if uname == "" {
			return "", "", fmt.Errorf("invalid username %q", raw)
		}
		cands := s.findByUsername(uname)
		if len(cands) == 1 {
			return cands[0].chatID, candidateDisplay(cands[0]), nil
		}
		if len(cands) > 1 {
			return "", "", formatAmbiguousError(raw, cands)
		}
		return "", "", fmt.Errorf("could not resolve username %q in local cache; check the spelling or chat_id", raw)
	}

	// 3. Phone number lookup (normalized digits, >= 7 digits).
	if isPhoneLike(raw) {
		digits := normalizePhoneDigits(raw)
		if len(digits) >= 7 {
			cands := s.findByPhone(digits)
			if len(cands) == 1 {
				return cands[0].chatID, candidateDisplay(cands[0]), nil
			}
			if len(cands) > 1 {
				return "", "", formatAmbiguousError(raw, cands)
			}
		}
	}

	// 4. Exact case-insensitive name or username match across chats + contacts.
	low := strings.ToLower(raw)
	exact := s.findByName(low, true)
	if len(exact) == 1 {
		return exact[0].chatID, candidateDisplay(exact[0]), nil
	}
	if len(exact) > 1 {
		return "", "", formatAmbiguousError(raw, exact)
	}

	// 5. Substring match across chats + contacts (only succeeds if unique).
	partial := s.findByName(low, false)
	if len(partial) == 1 {
		return partial[0].chatID, candidateDisplay(partial[0]), nil
	}
	if len(partial) > 1 {
		return "", "", formatAmbiguousError(raw, partial)
	}

	return "", "", fmt.Errorf("could not resolve recipient %q; specify a chat_id, @username, or phone number", raw)
}

func candidateDisplay(c recipientCandidate) string {
	if c.name != "" {
		return c.name
	}
	if c.username != "" {
		return "@" + c.username
	}
	return c.chatID
}

func (s *MessageStore) findByUsername(unameLower string) []recipientCandidate {
	seen := map[string]recipientCandidate{}
	rows, err := s.db.Query(`SELECT chat_id, name, username FROM chats WHERE LOWER(username) = ?`, unameLower)
	if err == nil {
		for rows.Next() {
			var c recipientCandidate
			if rows.Scan(&c.chatID, &c.name, &c.username) == nil {
				seen[c.chatID] = c
			}
		}
		rows.Close()
	}
	rows2, err := s.db.Query(`SELECT user_id, full_name, username FROM contacts WHERE LOWER(username) = ?`, unameLower)
	if err == nil {
		for rows2.Next() {
			var c recipientCandidate
			if rows2.Scan(&c.chatID, &c.name, &c.username) == nil {
				if prev, ok := seen[c.chatID]; !ok || prev.name == "" {
					seen[c.chatID] = c
				}
			}
		}
		rows2.Close()
	}
	return mapToCandidates(seen)
}

func (s *MessageStore) findByPhone(digits string) []recipientCandidate {
	seen := map[string]recipientCandidate{}
	rows, err := s.db.Query(`SELECT chat_id, name, username FROM chats WHERE phone = ? OR phone LIKE ?`, digits, "%"+digits)
	if err == nil {
		for rows.Next() {
			var c recipientCandidate
			if rows.Scan(&c.chatID, &c.name, &c.username) == nil {
				seen[c.chatID] = c
			}
		}
		rows.Close()
	}
	rows2, err := s.db.Query(`SELECT user_id, full_name, username FROM contacts WHERE phone = ? OR phone LIKE ?`, digits, "%"+digits)
	if err == nil {
		for rows2.Next() {
			var c recipientCandidate
			if rows2.Scan(&c.chatID, &c.name, &c.username) == nil {
				if prev, ok := seen[c.chatID]; !ok || prev.name == "" {
					seen[c.chatID] = c
				}
			}
		}
		rows2.Close()
	}
	return mapToCandidates(seen)
}

func (s *MessageStore) findByName(low string, exact bool) []recipientCandidate {
	seen := map[string]recipientCandidate{}
	var rows *sql.Rows
	var err error
	if exact {
		rows, err = s.db.Query(`SELECT chat_id, name, username FROM chats WHERE LOWER(name) = ? OR LOWER(username) = ?`, low, low)
	} else {
		like := "%" + low + "%"
		rows, err = s.db.Query(`SELECT chat_id, name, username FROM chats WHERE LOWER(name) LIKE ? OR LOWER(username) LIKE ?`, like, like)
	}
	if err == nil {
		for rows.Next() {
			var c recipientCandidate
			if rows.Scan(&c.chatID, &c.name, &c.username) == nil {
				seen[c.chatID] = c
			}
		}
		rows.Close()
	}
	var rows2 *sql.Rows
	if exact {
		rows2, err = s.db.Query(`SELECT user_id, full_name, username FROM contacts WHERE LOWER(full_name) = ? OR LOWER(first_name) = ? OR LOWER(username) = ?`, low, low, low)
	} else {
		like := "%" + low + "%"
		rows2, err = s.db.Query(`SELECT user_id, full_name, username FROM contacts WHERE LOWER(full_name) LIKE ? OR LOWER(first_name) LIKE ? OR LOWER(last_name) LIKE ? OR LOWER(username) LIKE ?`, like, like, like, like)
	}
	if err == nil {
		for rows2.Next() {
			var c recipientCandidate
			if rows2.Scan(&c.chatID, &c.name, &c.username) == nil {
				if prev, ok := seen[c.chatID]; !ok || prev.name == "" {
					seen[c.chatID] = c
				}
			}
		}
		rows2.Close()
	}
	return mapToCandidates(seen)
}

func mapToCandidates(m map[string]recipientCandidate) []recipientCandidate {
	out := make([]recipientCandidate, 0, len(m))
	for _, c := range m {
		out = append(out, c)
	}
	return out
}

func scanMessages(rows *sql.Rows) []Message {
	var out []Message
	for rows.Next() {
		var m Message
		var idNum, replyNum int64
		var fromMe int
		if err := rows.Scan(
			&idNum, &m.ChatID, &m.ChatName, &m.SenderID, &m.SenderName, &m.Content, &m.Caption,
			&m.Timestamp, &fromMe, &m.MediaType, &m.MimeType, &m.Filename, &m.FileSize, &replyNum, &m.LocalPath,
		); err != nil {
			continue
		}
		m.ID = strconv.FormatInt(idNum, 10)
		if replyNum > 0 {
			m.ReplyToID = strconv.FormatInt(replyNum, 10)
		}
		m.IsFromMe = fromMe != 0
		m.HasMedia = m.MediaType != ""
		if m.Timestamp > 0 {
			m.TimestampISO = time.Unix(m.Timestamp, 0).UTC().Format(time.RFC3339)
		}
		out = append(out, m)
	}
	return out
}

func isNumericChatID(s string) bool {
	if s == "" {
		return false
	}
	if strings.HasPrefix(s, "+") {
		return false
	}
	_, err := strconv.ParseInt(s, 10, 64)
	return err == nil
}

func isPhoneLike(s string) bool {
	digits := 0
	for _, r := range s {
		switch {
		case r >= '0' && r <= '9':
			digits++
		case r == '+' || r == '-' || r == ' ' || r == '(' || r == ')' || r == '.':
		default:
			return false
		}
	}
	return digits >= 7
}

func normalizePhoneDigits(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func buildFTSQuery(q string) string {
	words := strings.Fields(q)
	if len(words) == 0 {
		return ""
	}
	var parts []string
	for _, w := range words {
		w = strings.ReplaceAll(w, `"`, "")
		w = strings.TrimSpace(w)
		if w == "" {
			continue
		}
		parts = append(parts, `"`+w+`"*`)
	}
	return strings.Join(parts, " AND ")
}
