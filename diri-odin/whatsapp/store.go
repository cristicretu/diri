package main

import (
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

type Chat struct {
	JID             string `json:"jid"`
	Name            string `json:"name"`
	IsGroup         bool   `json:"is_group"`
	LastMessageTime int64  `json:"last_message_time"`
	LastMessage     string `json:"last_message,omitempty"`
	LastSender      string `json:"last_sender,omitempty"`
	UnreadCount     int    `json:"unread_count"`
}

type Contact struct {
	JID          string `json:"jid"`
	Phone        string `json:"phone,omitempty"`
	FullName     string `json:"full_name,omitempty"`
	PushName     string `json:"push_name,omitempty"`
	BusinessName string `json:"business_name,omitempty"`
	DisplayName  string `json:"display_name"`
}

type Message struct {
	ID            string `json:"id"`
	ChatJID       string `json:"chat_jid"`
	ChatName      string `json:"chat_name,omitempty"`
	SenderJID     string `json:"sender_jid"`
	SenderName    string `json:"sender_name,omitempty"`
	Content       string `json:"content,omitempty"`
	Caption       string `json:"caption,omitempty"`
	Timestamp     int64  `json:"timestamp"`
	TimestampISO  string `json:"timestamp_iso"`
	IsFromMe      bool   `json:"is_from_me"`
	MediaType     string `json:"media_type,omitempty"`
	MimeType      string `json:"mime_type,omitempty"`
	Filename      string `json:"filename,omitempty"`
	FileLength    uint64 `json:"file_length,omitempty"`
	QuotedID      string `json:"quoted_id,omitempty"`
	QuotedSender  string `json:"quoted_sender,omitempty"`
	QuotedContent string `json:"quoted_content,omitempty"`
	LocalPath     string `json:"local_path,omitempty"`
	HasMedia      bool   `json:"has_media,omitempty"`
}

type StoredMessage struct {
	Message
	URL           string
	DirectPath    string
	MediaKey      []byte
	FileSHA256    []byte
	FileEncSHA256 []byte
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
	jid TEXT PRIMARY KEY,
	name TEXT NOT NULL DEFAULT '',
	is_group INTEGER NOT NULL DEFAULT 0,
	last_message_time INTEGER NOT NULL DEFAULT 0,
	unread_count INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS contacts (
	jid TEXT PRIMARY KEY,
	phone TEXT NOT NULL DEFAULT '',
	full_name TEXT NOT NULL DEFAULT '',
	push_name TEXT NOT NULL DEFAULT '',
	business_name TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS messages (
	id TEXT NOT NULL,
	chat_jid TEXT NOT NULL,
	sender_jid TEXT NOT NULL DEFAULT '',
	sender_name TEXT NOT NULL DEFAULT '',
	content TEXT NOT NULL DEFAULT '',
	caption TEXT NOT NULL DEFAULT '',
	timestamp INTEGER NOT NULL DEFAULT 0,
	is_from_me INTEGER NOT NULL DEFAULT 0,
	media_type TEXT NOT NULL DEFAULT '',
	mime_type TEXT NOT NULL DEFAULT '',
	filename TEXT NOT NULL DEFAULT '',
	file_length INTEGER NOT NULL DEFAULT 0,
	url TEXT NOT NULL DEFAULT '',
	direct_path TEXT NOT NULL DEFAULT '',
	media_key BLOB,
	file_sha256 BLOB,
	file_enc_sha256 BLOB,
	quoted_id TEXT NOT NULL DEFAULT '',
	quoted_sender TEXT NOT NULL DEFAULT '',
	quoted_content TEXT NOT NULL DEFAULT '',
	local_path TEXT NOT NULL DEFAULT '',
	PRIMARY KEY (id, chat_jid)
);

CREATE INDEX IF NOT EXISTS idx_messages_chat_ts ON messages(chat_jid, timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_messages_ts ON messages(timestamp DESC);
`
	if _, err := s.db.Exec(schema); err != nil {
		return err
	}

	// FTS5 index for instant Cmd+F search across content, captions, filenames, and sender names.
	ftsSchema := `
CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
	msg_id UNINDEXED,
	chat_jid UNINDEXED,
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

// EnsureOwner ensures the local cache belongs to ownerJID; if a different account previously
// owned this database, all cached rows are wiped first.
func (s *MessageStore) EnsureOwner(ownerJID string) (wiped bool, err error) {
	if s == nil || s.db == nil || strings.TrimSpace(ownerJID) == "" {
		return false, nil
	}
	prev := s.GetMeta("owner_jid")
	if prev != "" && prev != ownerJID {
		if err := s.WipeAll(); err != nil {
			return false, err
		}
		wiped = true
	}
	if prev != ownerJID {
		if err := s.SetMeta("owner_jid", ownerJID); err != nil {
			return wiped, err
		}
	}
	return wiped, nil
}

func (s *MessageStore) UpsertChat(jid, name string, isGroup bool, lastTime int64, unreadDelta int) error {
	if jid == "" {
		return nil
	}
	ig := 0
	if isGroup {
		ig = 1
	}
	_, err := s.db.Exec(`
		INSERT INTO chats(jid, name, is_group, last_message_time, unread_count)
		VALUES(?, ?, ?, ?, CASE WHEN ? > 0 THEN ? ELSE 0 END)
		ON CONFLICT(jid) DO UPDATE SET
			name = CASE WHEN excluded.name != '' THEN excluded.name ELSE chats.name END,
			is_group = CASE WHEN excluded.is_group = 1 THEN 1 ELSE chats.is_group END,
			last_message_time = MAX(chats.last_message_time, excluded.last_message_time),
			unread_count = MAX(0, chats.unread_count + ?)
	`, jid, name, ig, lastTime, unreadDelta, unreadDelta, unreadDelta)
	return err
}

func (s *MessageStore) UpsertContact(jid, phone, fullName, pushName, businessName string) error {
	if jid == "" {
		return nil
	}
	_, err := s.db.Exec(`
		INSERT INTO contacts(jid, phone, full_name, push_name, business_name)
		VALUES(?, ?, ?, ?, ?)
		ON CONFLICT(jid) DO UPDATE SET
			phone = CASE WHEN excluded.phone != '' THEN excluded.phone ELSE contacts.phone END,
			full_name = CASE WHEN excluded.full_name != '' THEN excluded.full_name ELSE contacts.full_name END,
			push_name = CASE WHEN excluded.push_name != '' THEN excluded.push_name ELSE contacts.push_name END,
			business_name = CASE WHEN excluded.business_name != '' THEN excluded.business_name ELSE contacts.business_name END
	`, jid, phone, fullName, pushName, businessName)
	return err
}

func (s *MessageStore) UpsertMessage(m StoredMessage) error {
	if m.ID == "" || m.ChatJID == "" {
		return nil
	}
	fromMe := 0
	if m.IsFromMe {
		fromMe = 1
	}
	_, err := s.db.Exec(`
		INSERT INTO messages(
			id, chat_jid, sender_jid, sender_name, content, caption, timestamp, is_from_me,
			media_type, mime_type, filename, file_length, url, direct_path,
			media_key, file_sha256, file_enc_sha256, quoted_id, quoted_sender, quoted_content, local_path
		) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
		ON CONFLICT(id, chat_jid) DO UPDATE SET
			sender_name = CASE WHEN excluded.sender_name != '' THEN excluded.sender_name ELSE messages.sender_name END,
			content = CASE WHEN excluded.content != '' THEN excluded.content ELSE messages.content END,
			caption = CASE WHEN excluded.caption != '' THEN excluded.caption ELSE messages.caption END,
			local_path = CASE WHEN excluded.local_path != '' THEN excluded.local_path ELSE messages.local_path END
	`,
		m.ID, m.ChatJID, m.SenderJID, m.SenderName, m.Content, m.Caption, m.Timestamp, fromMe,
		m.MediaType, m.MimeType, m.Filename, int64(m.FileLength), m.URL, m.DirectPath,
		m.MediaKey, m.FileSHA256, m.FileEncSHA256, m.QuotedID, m.QuotedSender, m.QuotedContent, m.LocalPath,
	)
	if err != nil {
		return err
	}
	if s.hasFTS && (m.Content != "" || m.Caption != "" || m.Filename != "") {
		_, _ = s.db.Exec(`DELETE FROM messages_fts WHERE msg_id = ? AND chat_jid = ?`, m.ID, m.ChatJID)
		_, _ = s.db.Exec(`
			INSERT INTO messages_fts(msg_id, chat_jid, content, caption, filename, sender_name)
			VALUES(?, ?, ?, ?, ?, ?)
		`, m.ID, m.ChatJID, m.Content, m.Caption, m.Filename, m.SenderName)
	}
	return nil
}

func (s *MessageStore) UpdateLocalMediaPath(chatJID, messageID, localPath string) error {
	_, err := s.db.Exec(`UPDATE messages SET local_path = ? WHERE chat_jid = ? AND id = ?`, localPath, chatJID, messageID)
	return err
}

func (s *MessageStore) ContactDisplayName(jid string) string {
	var full, business, push, phone string
	err := s.db.QueryRow(`SELECT full_name, business_name, push_name, phone FROM contacts WHERE jid = ?`, jid).
		Scan(&full, &business, &push, &phone)
	if err == nil {
		for _, v := range []string{full, business, push, phone} {
			if strings.TrimSpace(v) != "" {
				return v
			}
		}
	}
	var chatName string
	if err := s.db.QueryRow(`SELECT name FROM chats WHERE jid = ?`, jid).Scan(&chatName); err == nil && strings.TrimSpace(chatName) != "" {
		return chatName
	}
	return jidPhone(jid)
}

func (s *MessageStore) ListChats(query string, limit, offset int, unreadOnly bool) ([]Chat, error) {
	if limit <= 0 || limit > 200 {
		limit = 30
	}
	if offset < 0 {
		offset = 0
	}
	var where []string
	var args []any
	if q := strings.TrimSpace(query); q != "" {
		like := "%" + q + "%"
		where = append(where, `(c.name LIKE ? OR c.jid LIKE ? OR COALESCE(ct.full_name,'') LIKE ? OR COALESCE(ct.push_name,'') LIKE ? OR COALESCE(ct.phone,'') LIKE ?)`)
		args = append(args, like, like, like, like, like)
	}
	if unreadOnly {
		where = append(where, `c.unread_count > 0`)
	}
	wSQL := ""
	if len(where) > 0 {
		wSQL = "WHERE " + strings.Join(where, " AND ")
	}
	qSQL := fmt.Sprintf(`
		SELECT
			c.jid,
			COALESCE(NULLIF(c.name,''), NULLIF(ct.full_name,''), NULLIF(ct.business_name,''), NULLIF(ct.push_name,''), c.jid) AS display_name,
			c.is_group,
			c.last_message_time,
			c.unread_count,
			COALESCE((SELECT CASE WHEN m.content != '' THEN m.content WHEN m.caption != '' THEN m.caption WHEN m.media_type != '' THEN '[' || m.media_type || ']' ELSE '' END
			          FROM messages m WHERE m.chat_jid = c.jid ORDER BY m.timestamp DESC LIMIT 1), ''),
			COALESCE((SELECT m.sender_name FROM messages m WHERE m.chat_jid = c.jid ORDER BY m.timestamp DESC LIMIT 1), '')
		FROM chats c
		LEFT JOIN contacts ct ON ct.jid = c.jid
		%s
		ORDER BY c.last_message_time DESC
		LIMIT ? OFFSET ?
	`, wSQL)
	args = append(args, limit, offset)

	rows, err := s.db.Query(qSQL, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Chat, 0)
	for rows.Next() {
		var c Chat
		var ig int
		if err := rows.Scan(&c.JID, &c.Name, &ig, &c.LastMessageTime, &c.UnreadCount, &c.LastMessage, &c.LastSender); err != nil {
			return nil, err
		}
		c.IsGroup = ig != 0
		out = append(out, c)
	}
	return out, rows.Err()
}

func (s *MessageStore) GetChat(jid string) (*Chat, error) {
	var c Chat
	var ig int
	err := s.db.QueryRow(`
		SELECT
			c.jid,
			COALESCE(NULLIF(c.name,''), NULLIF(ct.full_name,''), NULLIF(ct.business_name,''), NULLIF(ct.push_name,''), c.jid),
			c.is_group,
			c.last_message_time,
			c.unread_count,
			COALESCE((SELECT CASE WHEN m.content != '' THEN m.content WHEN m.caption != '' THEN m.caption WHEN m.media_type != '' THEN '[' || m.media_type || ']' ELSE '' END
			          FROM messages m WHERE m.chat_jid = c.jid ORDER BY m.timestamp DESC LIMIT 1), ''),
			COALESCE((SELECT m.sender_name FROM messages m WHERE m.chat_jid = c.jid ORDER BY m.timestamp DESC LIMIT 1), '')
		FROM chats c
		LEFT JOIN contacts ct ON ct.jid = c.jid
		WHERE c.jid = ?
	`, jid).Scan(&c.JID, &c.Name, &ig, &c.LastMessageTime, &c.UnreadCount, &c.LastMessage, &c.LastSender)
	if err != nil {
		return nil, err
	}
	c.IsGroup = ig != 0
	return &c, nil
}

func (s *MessageStore) SearchContacts(query string, limit int) ([]Contact, error) {
	if limit <= 0 || limit > 100 {
		limit = 25
	}
	q := strings.TrimSpace(query)
	like := "%" + q + "%"
	rows, err := s.db.Query(`
		SELECT jid, phone, full_name, push_name, business_name
		FROM contacts
		WHERE (? = '' OR full_name LIKE ? OR push_name LIKE ? OR business_name LIKE ? OR phone LIKE ? OR jid LIKE ?)
		ORDER BY COALESCE(NULLIF(full_name,''), NULLIF(business_name,''), NULLIF(push_name,''), phone, jid) ASC
		LIMIT ?
	`, q, like, like, like, like, like, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Contact, 0)
	for rows.Next() {
		var c Contact
		if err := rows.Scan(&c.JID, &c.Phone, &c.FullName, &c.PushName, &c.BusinessName); err != nil {
			return nil, err
		}
		for _, v := range []string{c.FullName, c.BusinessName, c.PushName, c.Phone, c.JID} {
			if strings.TrimSpace(v) != "" {
				c.DisplayName = v
				break
			}
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

func looksLikePhoneInput(raw string) bool {
	digits := 0
	for _, r := range raw {
		switch {
		case r >= '0' && r <= '9':
			digits++
		case r == '+' || r == '-' || r == '(' || r == ')' || r == ' ' || r == '.' || r == '\t':
		default:
			return false
		}
	}
	return digits >= 7
}

func (s *MessageStore) ResolveChatOrContact(input string) (jid string, displayName string, err error) {
	raw := strings.TrimSpace(input)
	if raw == "" {
		return "", "", fmt.Errorf("recipient is required")
	}
	if strings.Contains(raw, "@") {
		return raw, s.ContactDisplayName(raw), nil
	}
	if looksLikePhoneInput(raw) {
		digits := cleanPhone(raw)
		cand := digits + "@s.whatsapp.net"
		return cand, s.ContactDisplayName(cand), nil
	}

	type candidate struct {
		jid  string
		name string
	}
	seen := make(map[string]candidate)
	addCandidate := func(j, name string) {
		if j == "" {
			return
		}
		if cur, ok := seen[j]; ok {
			if cur.name == "" || cur.name == j {
				if name != "" {
					seen[j] = candidate{jid: j, name: name}
				}
			}
			return
		}
		if name == "" {
			name = s.ContactDisplayName(j)
		}
		seen[j] = candidate{jid: j, name: name}
	}

	if rows, qerr := s.db.Query(`
		SELECT c.jid, COALESCE(NULLIF(c.name,''), c.jid)
		FROM chats c
		WHERE LOWER(c.name) = LOWER(?)
		ORDER BY c.jid ASC
	`, raw); qerr == nil {
		for rows.Next() {
			var j, n string
			if rows.Scan(&j, &n) == nil {
				addCandidate(j, n)
			}
		}
		_ = rows.Close()
	}

	if rows, qerr := s.db.Query(`
		SELECT jid, COALESCE(NULLIF(full_name,''), NULLIF(business_name,''), NULLIF(push_name,''), jid)
		FROM contacts
		WHERE LOWER(full_name) = LOWER(?) OR LOWER(push_name) = LOWER(?) OR LOWER(business_name) = LOWER(?)
		ORDER BY jid ASC
	`, raw, raw, raw); qerr == nil {
		for rows.Next() {
			var j, n string
			if rows.Scan(&j, &n) == nil {
				addCandidate(j, n)
			}
		}
		_ = rows.Close()
	}

	if len(seen) == 0 {
		return "", "", fmt.Errorf("could not resolve recipient %q; pass a JID (e.g. 15551234567@s.whatsapp.net), phone number with country code, or exact chat name", raw)
	}
	if len(seen) == 1 {
		for _, c := range seen {
			return c.jid, c.name, nil
		}
	}

	// Deterministic sorted candidate list for disambiguation.
	jids := make([]string, 0, len(seen))
	for j := range seen {
		jids = append(jids, j)
	}
	for i := 1; i < len(jids); i++ {
		for k := i; k > 0 && jids[k] < jids[k-1]; k-- {
			jids[k], jids[k-1] = jids[k-1], jids[k]
		}
	}
	parts := make([]string, 0, len(jids))
	for _, j := range jids {
		c := seen[j]
		if c.name != "" && c.name != c.jid {
			parts = append(parts, fmt.Sprintf("%s (%s)", c.name, c.jid))
		} else {
			parts = append(parts, c.jid)
		}
	}
	return "", "", fmt.Errorf("ambiguous recipient %q matches %d chats/contacts: %s; specify the exact JID", raw, len(jids), strings.Join(parts, ", "))
}

func scanMessage(scanner interface{ Scan(...any) error }) (Message, error) {
	var m Message
	var fromMe int
	var fileLen int64
	err := scanner.Scan(
		&m.ID, &m.ChatJID, &m.ChatName, &m.SenderJID, &m.SenderName,
		&m.Content, &m.Caption, &m.Timestamp, &fromMe,
		&m.MediaType, &m.MimeType, &m.Filename, &fileLen,
		&m.QuotedID, &m.QuotedSender, &m.QuotedContent, &m.LocalPath,
	)
	if err != nil {
		return m, err
	}
	m.IsFromMe = fromMe != 0
	if fileLen > 0 {
		m.FileLength = uint64(fileLen)
	}
	m.HasMedia = m.MediaType != ""
	if m.Timestamp > 0 {
		m.TimestampISO = time.Unix(m.Timestamp, 0).UTC().Format(time.RFC3339)
	}
	return m, nil
}

const msgSelectCols = `
	m.id, m.chat_jid,
	COALESCE(NULLIF(c.name,''), NULLIF(ct.full_name,''), NULLIF(ct.push_name,''), m.chat_jid),
	m.sender_jid, m.sender_name,
	m.content, m.caption, m.timestamp, m.is_from_me,
	m.media_type, m.mime_type, m.filename, m.file_length,
	m.quoted_id, m.quoted_sender, m.quoted_content, m.local_path
`

func (s *MessageStore) ListMessages(chatJID string, before, after int64, sender string, hasMedia bool, limit int) ([]Message, error) {
	if limit <= 0 || limit > 200 {
		limit = 30
	}
	var where []string
	var args []any
	if chatJID != "" {
		where = append(where, "m.chat_jid = ?")
		args = append(args, chatJID)
	}
	if before > 0 {
		where = append(where, "m.timestamp < ?")
		args = append(args, before)
	}
	if after > 0 {
		where = append(where, "m.timestamp > ?")
		args = append(args, after)
	}
	if sender != "" {
		like := "%" + sender + "%"
		where = append(where, "(m.sender_jid LIKE ? OR m.sender_name LIKE ?)")
		args = append(args, like, like)
	}
	if hasMedia {
		where = append(where, "m.media_type != ''")
	}
	wSQL := ""
	if len(where) > 0 {
		wSQL = "WHERE " + strings.Join(where, " AND ")
	}
	q := fmt.Sprintf(`
		SELECT %s
		FROM messages m
		LEFT JOIN chats c ON c.jid = m.chat_jid
		LEFT JOIN contacts ct ON ct.jid = m.chat_jid
		%s
		ORDER BY m.timestamp DESC
		LIMIT ?
	`, msgSelectCols, wSQL)
	args = append(args, limit)
	rows, err := s.db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Message, 0)
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func (s *MessageStore) SearchMessages(query, chatJID, sender, mediaType string, after, before int64, limit int) ([]Message, error) {
	if limit <= 0 || limit > 100 {
		limit = 30
	}
	qTrim := strings.TrimSpace(query)
	if qTrim != "" && s.hasFTS {
		ftsQuery := buildFTSQuery(qTrim)
		if ftsQuery != "" {
			if msgs, err := s.searchMessagesFTS(ftsQuery, chatJID, sender, mediaType, after, before, limit); err == nil {
				return msgs, nil
			}
		}
	}
	return s.searchMessagesLike(qTrim, chatJID, sender, mediaType, after, before, limit)
}

func buildFTSQuery(raw string) string {
	fields := strings.Fields(raw)
	if len(fields) == 0 {
		return ""
	}
	parts := make([]string, 0, len(fields))
	for _, f := range fields {
		clean := strings.ReplaceAll(f, `"`, `""`)
		parts = append(parts, `"`+clean+`"`)
	}
	return strings.Join(parts, " AND ")
}

func (s *MessageStore) searchMessagesFTS(ftsQuery, chatJID, sender, mediaType string, after, before int64, limit int) ([]Message, error) {
	where := []string{"messages_fts MATCH ?"}
	args := []any{ftsQuery}
	if chatJID != "" {
		where = append(where, "m.chat_jid = ?")
		args = append(args, chatJID)
	}
	if sender != "" {
		like := "%" + sender + "%"
		where = append(where, "(m.sender_jid LIKE ? OR m.sender_name LIKE ?)")
		args = append(args, like, like)
	}
	if mediaType != "" {
		where = append(where, "LOWER(m.media_type) = LOWER(?)")
		args = append(args, mediaType)
	}
	if after > 0 {
		where = append(where, "m.timestamp >= ?")
		args = append(args, after)
	}
	if before > 0 {
		where = append(where, "m.timestamp <= ?")
		args = append(args, before)
	}
	q := fmt.Sprintf(`
		SELECT %s
		FROM messages_fts
		JOIN messages m ON m.id = messages_fts.msg_id AND m.chat_jid = messages_fts.chat_jid
		LEFT JOIN chats c ON c.jid = m.chat_jid
		LEFT JOIN contacts ct ON ct.jid = m.chat_jid
		WHERE %s
		ORDER BY m.timestamp DESC
		LIMIT ?
	`, msgSelectCols, strings.Join(where, " AND "))
	args = append(args, limit)
	rows, err := s.db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Message, 0)
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func (s *MessageStore) searchMessagesLike(query, chatJID, sender, mediaType string, after, before int64, limit int) ([]Message, error) {
	var where []string
	var args []any
	if query != "" {
		like := "%" + query + "%"
		where = append(where, "(m.content LIKE ? OR m.caption LIKE ? OR m.filename LIKE ? OR m.sender_name LIKE ?)")
		args = append(args, like, like, like, like)
	}
	if chatJID != "" {
		where = append(where, "m.chat_jid = ?")
		args = append(args, chatJID)
	}
	if sender != "" {
		like := "%" + sender + "%"
		where = append(where, "(m.sender_jid LIKE ? OR m.sender_name LIKE ?)")
		args = append(args, like, like)
	}
	if mediaType != "" {
		where = append(where, "LOWER(m.media_type) = LOWER(?)")
		args = append(args, mediaType)
	}
	if after > 0 {
		where = append(where, "m.timestamp >= ?")
		args = append(args, after)
	}
	if before > 0 {
		where = append(where, "m.timestamp <= ?")
		args = append(args, before)
	}
	wSQL := ""
	if len(where) > 0 {
		wSQL = "WHERE " + strings.Join(where, " AND ")
	}
	q := fmt.Sprintf(`
		SELECT %s
		FROM messages m
		LEFT JOIN chats c ON c.jid = m.chat_jid
		LEFT JOIN contacts ct ON ct.jid = m.chat_jid
		%s
		ORDER BY m.timestamp DESC
		LIMIT ?
	`, msgSelectCols, wSQL)
	args = append(args, limit)
	rows, err := s.db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Message, 0)
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func (s *MessageStore) GetMessage(chatJID, messageID string) (*StoredMessage, error) {
	var m StoredMessage
	var fromMe int
	var fileLen int64
	err := s.db.QueryRow(fmt.Sprintf(`
		SELECT %s, m.url, m.direct_path, m.media_key, m.file_sha256, m.file_enc_sha256
		FROM messages m
		LEFT JOIN chats c ON c.jid = m.chat_jid
		LEFT JOIN contacts ct ON ct.jid = m.chat_jid
		WHERE m.chat_jid = ? AND m.id = ?
	`, msgSelectCols), chatJID, messageID).Scan(
		&m.ID, &m.ChatJID, &m.ChatName, &m.SenderJID, &m.SenderName,
		&m.Content, &m.Caption, &m.Timestamp, &fromMe,
		&m.MediaType, &m.MimeType, &m.Filename, &fileLen,
		&m.QuotedID, &m.QuotedSender, &m.QuotedContent, &m.LocalPath,
		&m.URL, &m.DirectPath, &m.MediaKey, &m.FileSHA256, &m.FileEncSHA256,
	)
	if err != nil {
		return nil, err
	}
	m.IsFromMe = fromMe != 0
	if fileLen > 0 {
		m.FileLength = uint64(fileLen)
	}
	m.HasMedia = m.MediaType != ""
	if m.Timestamp > 0 {
		m.TimestampISO = time.Unix(m.Timestamp, 0).UTC().Format(time.RFC3339)
	}
	return &m, nil
}

func (s *MessageStore) GetMessageContext(chatJID, messageID string, beforeN, afterN int) (before []Message, target *Message, after []Message, err error) {
	if beforeN <= 0 || beforeN > 50 {
		beforeN = 5
	}
	if afterN <= 0 || afterN > 50 {
		afterN = 5
	}
	sm, err := s.GetMessage(chatJID, messageID)
	if err != nil {
		return nil, nil, nil, err
	}
	t := sm.Message
	target = &t

	bRows, err := s.db.Query(fmt.Sprintf(`
		SELECT %s
		FROM messages m
		LEFT JOIN chats c ON c.jid = m.chat_jid
		LEFT JOIN contacts ct ON ct.jid = m.chat_jid
		WHERE m.chat_jid = ? AND m.timestamp < ?
		ORDER BY m.timestamp DESC
		LIMIT ?
	`, msgSelectCols), chatJID, sm.Timestamp, beforeN)
	if err != nil {
		return nil, target, nil, err
	}
	defer bRows.Close()
	for bRows.Next() {
		m, err := scanMessage(bRows)
		if err != nil {
			return nil, target, nil, err
		}
		before = append(before, m)
	}
	// Reverse before into chronological order.
	for i, j := 0, len(before)-1; i < j; i, j = i+1, j-1 {
		before[i], before[j] = before[j], before[i]
	}

	aRows, err := s.db.Query(fmt.Sprintf(`
		SELECT %s
		FROM messages m
		LEFT JOIN chats c ON c.jid = m.chat_jid
		LEFT JOIN contacts ct ON ct.jid = m.chat_jid
		WHERE m.chat_jid = ? AND m.timestamp > ?
		ORDER BY m.timestamp ASC
		LIMIT ?
	`, msgSelectCols), chatJID, sm.Timestamp, afterN)
	if err != nil {
		return before, target, nil, err
	}
	defer aRows.Close()
	for aRows.Next() {
		m, err := scanMessage(aRows)
		if err != nil {
			return before, target, nil, err
		}
		after = append(after, m)
	}
	return before, target, after, nil
}

func cleanPhone(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func jidPhone(jid string) string {
	if at := strings.IndexByte(jid, '@'); at > 0 {
		jid = jid[:at]
	}
	if colon := strings.IndexByte(jid, ':'); colon > 0 {
		jid = jid[:colon]
	}
	return jid
}
