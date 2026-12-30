package main

import (
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"

	_ "modernc.org/sqlite"
)

const (
	appleEpochUnix        int64 = 978307200 // 2001-01-01T00:00:00Z
	appleNanoThreshold    int64 = 1_000_000_000_000
	FullDiskAccessMessage       = "Grant Full Disk Access to Diri in System Settings → Privacy & Security → Full Disk Access, then restart Diri."
)

func DefaultChatDBPath() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "Library", "Messages", "chat.db")
}

func sqliteReadOnlyDSN(path string) string {
	abs, err := filepath.Abs(path)
	if err == nil {
		path = abs
	}
	// Escape URI-special characters while keeping path separators intact.
	r := strings.NewReplacer("%", "%25", "?", "%3F", "#", "%23")
	return "file:" + r.Replace(filepath.ToSlash(path)) + "?mode=ro&_pragma=busy_timeout(5000)&_pragma=query_only(ON)"
}

func expandHomePath(p string) string {
	if p == "" {
		return ""
	}
	if p == "~" {
		home, _ := os.UserHomeDir()
		return home
	}
	if strings.HasPrefix(p, "~/") {
		home, _ := os.UserHomeDir()
		if home != "" {
			return filepath.Join(home, p[2:])
		}
	}
	return p
}

// AppleTimeToUnix converts Apple CoreData timestamps (both nanoseconds since
// 2001-01-01T00:00:00Z on modern macOS and seconds on older rows) to Unix seconds.
func AppleTimeToUnix(raw int64) int64 {
	if raw == 0 {
		return 0
	}
	if raw >= appleNanoThreshold || raw <= -appleNanoThreshold {
		return (raw / 1_000_000_000) + appleEpochUnix
	}
	return raw + appleEpochUnix
}

func TapbackLabel(assocType int64, emoji string) string {
	switch assocType {
	case 0:
		return ""
	case 2000:
		return "loved"
	case 2001:
		return "liked"
	case 2002:
		return "disliked"
	case 2003:
		return "laughed"
	case 2004:
		return "emphasized"
	case 2005:
		return "questioned"
	case 2006:
		if emoji != "" {
			return "emoji:" + emoji
		}
		return "emoji"
	case 3000:
		return "removed_loved"
	case 3001:
		return "removed_liked"
	case 3002:
		return "removed_disliked"
	case 3003:
		return "removed_laughed"
	case 3004:
		return "removed_emphasized"
	case 3005:
		return "removed_questioned"
	case 3006:
		return "removed_emoji"
	default:
		return fmt.Sprintf("type_%d", assocType)
	}
}

// CheckAccessible verifies whether chat.db can be opened and queried read-only.
// Never panics or crashes; returns actionable Full Disk Access guidance on error.
func CheckAccessible(dbPath string) (bool, string) {
	if dbPath == "" {
		dbPath = DefaultChatDBPath()
	}
	st, err := os.Stat(dbPath)
	if err != nil {
		if errors.Is(err, os.ErrPermission) {
			return false, FullDiskAccessMessage
		}
		if errors.Is(err, os.ErrNotExist) {
			// On macOS without Full Disk Access, stat on ~/Library/Messages/chat.db
			// can fail or look inaccessible depending on sandbox/TCC rules.
			if _, dirErr := os.ReadDir(filepath.Dir(dbPath)); dirErr != nil && errors.Is(dirErr, os.ErrPermission) {
				return false, FullDiskAccessMessage
			}
			return false, fmt.Sprintf("Messages database not found at %s. %s", dbPath, FullDiskAccessMessage)
		}
		return false, FullDiskAccessMessage
	}
	if st.IsDir() {
		return false, fmt.Sprintf("expected SQLite file at %s, found directory", dbPath)
	}
	f, err := os.Open(dbPath)
	if err != nil {
		return false, FullDiskAccessMessage
	}
	_ = f.Close()

	db, err := sql.Open("sqlite", sqliteReadOnlyDSN(dbPath))
	if err != nil {
		return false, FullDiskAccessMessage
	}
	defer db.Close()

	var maxID sql.NullInt64
	if err := db.QueryRow(`SELECT MAX(ROWID) FROM message`).Scan(&maxID); err != nil {
		if isPermissionLikeErr(err) {
			return false, FullDiskAccessMessage
		}
		return false, fmt.Sprintf("could not read Messages database: %v. %s", err, FullDiskAccessMessage)
	}
	return true, ""
}

func isPermissionLikeErr(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, os.ErrPermission) {
		return true
	}
	low := strings.ToLower(err.Error())
	return strings.Contains(low, "permission denied") ||
		strings.Contains(low, "operation not permitted") ||
		strings.Contains(low, "authorization denied") ||
		strings.Contains(low, "unable to open database")
}

type ChatSummary struct {
	ChatID          string   `json:"chat_id"`
	ChatIdentifier  string   `json:"chat_identifier"`
	DisplayName     string   `json:"display_name"`
	Service         string   `json:"service,omitempty"`
	IsGroup         bool     `json:"is_group"`
	Participants    []string `json:"participants,omitempty"`
	UnreadCount     int      `json:"unread_count"`
	LastMessageAt   int64    `json:"last_message_at,omitempty"`
	LastMessageText string   `json:"last_message_text,omitempty"`
	LastFromMe      bool     `json:"last_from_me,omitempty"`
}

type AttachmentItem struct {
	AttachmentID string `json:"attachment_id"`
	GUID         string `json:"guid,omitempty"`
	Filename     string `json:"filename"`
	FilePath     string `json:"file_path,omitempty"`
	MimeType     string `json:"mime_type,omitempty"`
	TotalBytes   int64  `json:"total_bytes,omitempty"`
}

type MessageItem struct {
	MessageID             string           `json:"message_id"`
	RowID                 int64            `json:"row_id"`
	ChatID                string           `json:"chat_id"`
	ChatName              string           `json:"chat_name,omitempty"`
	SenderID              string           `json:"sender_id,omitempty"`
	SenderName            string           `json:"sender_name,omitempty"`
	FromMe                bool             `json:"from_me"`
	Timestamp             int64            `json:"timestamp"`
	Text                  string           `json:"text"`
	Service               string           `json:"service,omitempty"`
	IsRead                bool             `json:"is_read"`
	ReplyToGUID           string           `json:"reply_to_guid,omitempty"`
	AssociatedMessageGUID string           `json:"associated_message_guid,omitempty"`
	AssociatedMessageType int64            `json:"associated_message_type,omitempty"`
	TapbackType           string           `json:"tapback_type,omitempty"`
	Attachments           []AttachmentItem `json:"attachments,omitempty"`
}

type ContactResult struct {
	Name       string   `json:"name"`
	Identifier string   `json:"identifier"`
	Phones     []string `json:"phones,omitempty"`
	Emails     []string `json:"emails,omitempty"`
	ChatID     string   `json:"chat_id,omitempty"`
}

type ResolvedRecipient struct {
	ID          string `json:"id"`
	Handle      string `json:"handle,omitempty"`
	DisplayName string `json:"display_name"`
	IsGroup     bool   `json:"is_group"`
	HasChat     bool   `json:"has_chat"`
}

type IncomingEvent struct {
	EventType      string `json:"event_type"`
	ChatID         string `json:"chat_id"`
	ChatName       string `json:"chat_name"`
	SenderID       string `json:"sender_id"`
	SenderName     string `json:"sender_name"`
	MessageID      string `json:"message_id"`
	RowID          int64  `json:"row_id"`
	Text           string `json:"text"`
	Timestamp      int64  `json:"timestamp"`
	TimestampMs    int64  `json:"timestamp_ms"`
	HasAttachments bool   `json:"has_attachments"`
	IsGroup        bool   `json:"is_group,omitempty"`
	IsFromMe       bool   `json:"is_from_me,omitempty"`
	IsSelfChat     bool   `json:"is_self_chat,omitempty"`
	MentionedMe    bool   `json:"mentioned_me,omitempty"`
}

type msgSchemaCols struct {
	hasAttributedBody   bool
	hasThreadOriginator bool
	hasAssocGUID        bool
	hasAssocType        bool
	hasAssocEmoji       bool
	hasChatAccountLogin bool
}

type Store struct {
	mu          sync.Mutex
	dbPath      string
	contactsDir string
	db          *sql.DB
	cols        msgSchemaCols
	contacts    *AddressBook
}

func NewStore(dbPath, contactsDir string) *Store {
	if dbPath == "" {
		dbPath = DefaultChatDBPath()
	}
	if contactsDir == "" {
		contactsDir = DefaultContactsDir()
	}
	return &Store{
		dbPath:      dbPath,
		contactsDir: contactsDir,
		contacts:    LoadAddressBook(contactsDir),
	}
}

func (s *Store) ensureDB() (*sql.DB, msgSchemaCols, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.db != nil {
		return s.db, s.cols, nil
	}
	ok, errMsg := CheckAccessible(s.dbPath)
	if !ok {
		return nil, msgSchemaCols{}, errors.New(errMsg)
	}
	db, err := sql.Open("sqlite", sqliteReadOnlyDSN(s.dbPath))
	if err != nil {
		return nil, msgSchemaCols{}, errors.New(FullDiskAccessMessage)
	}
	db.SetMaxOpenConns(4)
	cols := inspectMessageColumns(db)
	s.db = db
	s.cols = cols
	return s.db, s.cols, nil
}

func (s *Store) Close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.db != nil {
		_ = s.db.Close()
		s.db = nil
	}
}

func inspectMessageColumns(db *sql.DB) msgSchemaCols {
	var c msgSchemaCols
	rows, err := db.Query(`PRAGMA table_info(message)`)
	if err != nil {
		return c
	}
	defer rows.Close()
	for rows.Next() {
		var cid int
		var name, typ string
		var notnull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &typ, &notnull, &dflt, &pk); err != nil {
			continue
		}
		switch name {
		case "attributedBody":
			c.hasAttributedBody = true
		case "thread_originator_guid":
			c.hasThreadOriginator = true
		case "associated_message_guid":
			c.hasAssocGUID = true
		case "associated_message_type":
			c.hasAssocType = true
		case "associated_message_emoji":
			c.hasAssocEmoji = true
		}
	}
	if crows, cerr := db.Query(`PRAGMA table_info(chat)`); cerr == nil {
		defer crows.Close()
		for crows.Next() {
			var cid int
			var name, typ string
			var notnull, pk int
			var dflt sql.NullString
			if err := crows.Scan(&cid, &name, &typ, &notnull, &dflt, &pk); err != nil {
				continue
			}
			if name == "account_login" {
				c.hasChatAccountLogin = true
			}
		}
	}
	return c
}

func (c msgSchemaCols) selectExprs() (attrExpr, threadExpr, assocGUIDExpr, assocTypeExpr, assocEmojiExpr string) {
	attrExpr = "NULL"
	if c.hasAttributedBody {
		attrExpr = "m.attributedBody"
	}
	threadExpr = "''"
	if c.hasThreadOriginator {
		threadExpr = "COALESCE(m.thread_originator_guid, '')"
	}
	assocGUIDExpr = "''"
	if c.hasAssocGUID {
		assocGUIDExpr = "COALESCE(m.associated_message_guid, '')"
	}
	assocTypeExpr = "0"
	if c.hasAssocType {
		assocTypeExpr = "COALESCE(m.associated_message_type, 0)"
	}
	assocEmojiExpr = "''"
	if c.hasAssocEmoji {
		assocEmojiExpr = "COALESCE(m.associated_message_emoji, '')"
	}
	return
}

func extractMessageText(text string, attributedBody []byte) string {
	t := cleanMessageText(text)
	if t != "" {
		return t
	}
	return DecodeAttributedBody(attributedBody)
}

func isGroupChat(guid string, style int) bool {
	if strings.Contains(guid, ";+;") {
		return true
	}
	if style == 43 {
		return true
	}
	return false
}

func (s *Store) resolveChatDisplayName(guid, identifier, displayName string, isGroup bool, participants []string) string {
	if strings.TrimSpace(displayName) != "" {
		return strings.TrimSpace(displayName)
	}
	if !isGroup {
		if name := s.contacts.LookupHandle(identifier); name != "" {
			return name
		}
		if len(participants) == 1 {
			if name := s.contacts.LookupHandle(participants[0]); name != "" {
				return name
			}
			return participants[0]
		}
		if identifier != "" {
			return identifier
		}
		return guid
	}
	// Unnamed group chat: join resolved participant names.
	if len(participants) > 0 {
		names := make([]string, 0, len(participants))
		for _, p := range participants {
			if n := s.contacts.LookupHandle(p); n != "" {
				names = append(names, n)
			} else {
				names = append(names, p)
			}
		}
		return strings.Join(names, ", ")
	}
	if identifier != "" {
		return identifier
	}
	return guid
}

func (s *Store) loadChatParticipants(db *sql.DB) map[int64][]string {
	out := make(map[int64][]string)
	rows, err := db.Query(`
		SELECT chj.chat_id, COALESCE(h.id, '')
		FROM chat_handle_join chj
		JOIN handle h ON h.ROWID = chj.handle_id
		ORDER BY chj.chat_id, h.ROWID
	`)
	if err != nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var chatRowID int64
		var handleID string
		if err := rows.Scan(&chatRowID, &handleID); err != nil || handleID == "" {
			continue
		}
		out[chatRowID] = append(out[chatRowID], handleID)
	}
	return out
}

func (s *Store) loadAllChats(db *sql.DB, cols msgSchemaCols) ([]ChatSummary, map[string]int64, error) {
	participants := s.loadChatParticipants(db)
	attrExpr, _, _, assocTypeExpr, _ := cols.selectExprs()

	unreadFilter := ""
	if cols.hasAssocType {
		unreadFilter = "AND COALESCE(m.associated_message_type, 0) = 0"
	}

	// Load unread counts per chat.
	unreadByChat := make(map[int64]int)
	uRows, err := db.Query(fmt.Sprintf(`
		SELECT cmj.chat_id, COUNT(*)
		FROM chat_message_join cmj
		JOIN message m ON m.ROWID = cmj.message_id
		WHERE m.is_from_me = 0 AND COALESCE(m.is_read, 0) = 0 %s
		GROUP BY cmj.chat_id
	`, unreadFilter))
	if err == nil {
		for uRows.Next() {
			var cid int64
			var cnt int
			if err := uRows.Scan(&cid, &cnt); err == nil {
				unreadByChat[cid] = cnt
			}
		}
		_ = uRows.Close()
	}

	// Load latest message per chat.
	type lastMsg struct {
		ts     int64
		text   string
		fromMe bool
	}
	lastByChat := make(map[int64]lastMsg)
	lRows, err := db.Query(fmt.Sprintf(`
		SELECT cmj.chat_id, COALESCE(m.date, 0), COALESCE(m.text, ''), %s, COALESCE(m.is_from_me, 0), %s
		FROM chat_message_join cmj
		JOIN message m ON m.ROWID = cmj.message_id
		JOIN (
			SELECT cmj2.chat_id, MAX(cmj2.message_id) AS max_mid
			FROM chat_message_join cmj2
			GROUP BY cmj2.chat_id
		) latest ON latest.chat_id = cmj.chat_id AND latest.max_mid = cmj.message_id
	`, attrExpr, assocTypeExpr))
	if err == nil {
		for lRows.Next() {
			var cid, rawDate, assocType int64
			var txt string
			var attr []byte
			var fromMe int
			if err := lRows.Scan(&cid, &rawDate, &txt, &attr, &fromMe, &assocType); err != nil {
				continue
			}
			body := extractMessageText(txt, attr)
			if body == "" && assocType != 0 {
				body = "[" + TapbackLabel(assocType, "") + "]"
			}
			lastByChat[cid] = lastMsg{
				ts:     AppleTimeToUnix(rawDate),
				text:   body,
				fromMe: fromMe != 0,
			}
		}
		_ = lRows.Close()
	}

	rows, err := db.Query(`
		SELECT c.ROWID, COALESCE(c.guid, ''), COALESCE(c.chat_identifier, ''), COALESCE(c.display_name, ''),
		       COALESCE(c.service_name, ''), COALESCE(c.style, 0)
		FROM chat c
	`)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()

	var chats []ChatSummary
	rowIDByGUID := make(map[string]int64)
	for rows.Next() {
		var rowID int64
		var guid, ident, dname, svc string
		var style int
		if err := rows.Scan(&rowID, &guid, &ident, &dname, &svc, &style); err != nil {
			continue
		}
		if guid == "" {
			guid = ident
		}
		grp := isGroupChat(guid, style)
		parts := participants[rowID]
		resolvedName := s.resolveChatDisplayName(guid, ident, dname, grp, parts)
		lm := lastByChat[rowID]
		chats = append(chats, ChatSummary{
			ChatID:          guid,
			ChatIdentifier:  ident,
			DisplayName:     resolvedName,
			Service:         svc,
			IsGroup:         grp,
			Participants:    parts,
			UnreadCount:     unreadByChat[rowID],
			LastMessageAt:   lm.ts,
			LastMessageText: lm.text,
			LastFromMe:      lm.fromMe,
		})
		rowIDByGUID[guid] = rowID
	}

	sort.Slice(chats, func(i, j int) bool {
		if chats[i].LastMessageAt != chats[j].LastMessageAt {
			return chats[i].LastMessageAt > chats[j].LastMessageAt
		}
		return chats[i].ChatID < chats[j].ChatID
	})
	return chats, rowIDByGUID, nil
}

func (s *Store) ListChats(query string, limit, offset int, unreadOnly bool) ([]ChatSummary, error) {
	db, cols, err := s.ensureDB()
	if err != nil {
		return nil, err
	}
	all, _, err := s.loadAllChats(db, cols)
	if err != nil {
		return nil, err
	}
	if limit <= 0 {
		limit = 30
	}
	if limit > 200 {
		limit = 200
	}
	if offset < 0 {
		offset = 0
	}

	q := strings.ToLower(strings.TrimSpace(query))
	filtered := make([]ChatSummary, 0, len(all))
	for _, c := range all {
		if unreadOnly && c.UnreadCount <= 0 {
			continue
		}
		if q != "" && !chatMatchesQuery(c, q, s.contacts) {
			continue
		}
		filtered = append(filtered, c)
	}
	if offset >= len(filtered) {
		return []ChatSummary{}, nil
	}
	end := offset + limit
	if end > len(filtered) {
		end = len(filtered)
	}
	return filtered[offset:end], nil
}

func chatMatchesQuery(c ChatSummary, lowQ string, ab *AddressBook) bool {
	if strings.Contains(strings.ToLower(c.DisplayName), lowQ) ||
		strings.Contains(strings.ToLower(c.ChatIdentifier), lowQ) ||
		strings.Contains(strings.ToLower(c.ChatID), lowQ) {
		return true
	}
	qDigits := phoneDigits(lowQ)
	if len(qDigits) >= 4 && strings.Contains(phoneDigits(c.ChatIdentifier), qDigits) {
		return true
	}
	for _, p := range c.Participants {
		if strings.Contains(strings.ToLower(p), lowQ) {
			return true
		}
		if len(qDigits) >= 4 && strings.Contains(phoneDigits(p), qDigits) {
			return true
		}
		if name := ab.LookupHandle(p); name != "" && strings.Contains(strings.ToLower(name), lowQ) {
			return true
		}
	}
	return false
}

func (s *Store) GetChat(chatID string) (*ChatSummary, error) {
	db, cols, err := s.ensureDB()
	if err != nil {
		return nil, err
	}
	res, err := s.ResolveRecipient(chatID)
	if err != nil {
		return nil, err
	}
	all, _, err := s.loadAllChats(db, cols)
	if err != nil {
		return nil, err
	}
	for i := range all {
		if all[i].ChatID == res.ID {
			cp := all[i]
			return &cp, nil
		}
	}
	return nil, fmt.Errorf("chat not found: %s", chatID)
}

func (s *Store) SearchContacts(query string, limit int) ([]ContactResult, error) {
	db, cols, err := s.ensureDB()
	if err != nil {
		return nil, err
	}
	if limit <= 0 {
		limit = 25
	}
	if limit > 200 {
		limit = 200
	}
	allChats, _, err := s.loadAllChats(db, cols)
	if err != nil {
		return nil, err
	}
	// Map normalized handle -> best DM chat GUID.
	dmByHandle := make(map[string]string)
	for _, c := range allChats {
		if c.IsGroup {
			continue
		}
		k := canonicalHandleKey(c.ChatIdentifier)
		if k != "" {
			if _, exists := dmByHandle[k]; !exists {
				dmByHandle[k] = c.ChatID
			}
		}
	}

	seen := make(map[string]bool)
	var results []ContactResult

	// 1. AddressBook contacts
	for _, e := range s.contacts.Entries() {
		ident := ""
		chatID := ""
		for _, p := range e.Phones {
			if ident == "" {
				ident = p
			}
			if cid, ok := dmByHandle[canonicalHandleKey(p)]; ok && chatID == "" {
				chatID = cid
			}
			seen[canonicalHandleKey(p)] = true
		}
		for _, em := range e.Emails {
			if ident == "" {
				ident = em
			}
			if cid, ok := dmByHandle[canonicalHandleKey(em)]; ok && chatID == "" {
				chatID = cid
			}
			seen[canonicalHandleKey(em)] = true
		}
		if ident == "" {
			continue
		}
		results = append(results, ContactResult{
			Name:       e.Name,
			Identifier: ident,
			Phones:     e.Phones,
			Emails:     e.Emails,
			ChatID:     chatID,
		})
	}

	// 2. Handles from chat.db not already covered by AddressBook
	hRows, err := db.Query(`SELECT DISTINCT COALESCE(id, '') FROM handle WHERE COALESCE(id, '') != '' ORDER BY id`)
	if err == nil {
		for hRows.Next() {
			var hid string
			if err := hRows.Scan(&hid); err != nil || hid == "" {
				continue
			}
			k := canonicalHandleKey(hid)
			if seen[k] {
				continue
			}
			seen[k] = true
			name := s.contacts.LookupHandle(hid)
			if name == "" {
				name = hid
			}
			cr := ContactResult{
				Name:       name,
				Identifier: hid,
				ChatID:     dmByHandle[k],
			}
			if strings.Contains(hid, "@") {
				cr.Emails = []string{hid}
			} else if norm := NormalizePhone(hid); norm != "" {
				cr.Phones = []string{norm}
			}
			results = append(results, cr)
		}
		_ = hRows.Close()
	}

	q := strings.ToLower(strings.TrimSpace(query))
	qDigits := phoneDigits(q)
	filtered := make([]ContactResult, 0, len(results))
	for _, r := range results {
		if q != "" {
			matched := strings.Contains(strings.ToLower(r.Name), q) ||
				strings.Contains(strings.ToLower(r.Identifier), q)
			if !matched {
				for _, p := range r.Phones {
					if strings.Contains(strings.ToLower(p), q) || (len(qDigits) >= 4 && strings.Contains(phoneDigits(p), qDigits)) {
						matched = true
						break
					}
				}
			}
			if !matched {
				for _, em := range r.Emails {
					if strings.Contains(strings.ToLower(em), q) {
						matched = true
						break
					}
				}
			}
			if !matched {
				continue
			}
		}
		filtered = append(filtered, r)
		if len(filtered) >= limit {
			break
		}
	}
	return filtered, nil
}

func canonicalHandleKey(h string) string {
	h = strings.TrimSpace(h)
	if h == "" {
		return ""
	}
	if strings.Contains(h, "@") {
		return strings.ToLower(h)
	}
	if norm := NormalizePhone(h); norm != "" {
		return phoneDigits(norm)
	}
	return strings.ToLower(h)
}

func handlesMatch(a, b string) bool {
	ka, kb := canonicalHandleKey(a), canonicalHandleKey(b)
	if ka == "" || kb == "" {
		return false
	}
	if ka == kb {
		return true
	}
	if strings.Contains(a, "@") || strings.Contains(b, "@") {
		return false
	}
	pa, pb := parsePhone(a), parsePhone(b)
	if pa.digits == "" || pb.digits == "" {
		return false
	}
	if pa.digits == pb.digits {
		return true
	}
	// If BOTH numbers specify a country code (leading '+', '00', or >10 digits),
	// require an exact full-digit match and NEVER fall back to last-10-digits.
	if pa.hasCountryCode && pb.hasCountryCode {
		return false
	}
	// Only match by last-10-digits when one side is a bare local 10-digit number
	// and the other has a country code with at least 10 digits.
	if !pa.hasCountryCode && len(pa.digits) == 10 && pb.hasCountryCode && len(pb.digits) >= 10 {
		return pa.digits == pb.digits[len(pb.digits)-10:]
	}
	if !pb.hasCountryCode && len(pb.digits) == 10 && pa.hasCountryCode && len(pa.digits) >= 10 {
		return pb.digits == pa.digits[len(pa.digits)-10:]
	}
	return false
}

// ResolveRecipient resolves a chat GUID, chat_identifier, phone number, email,
// or unambiguous contact/chat name. If a name matches >1 distinct chat/handle,
// returns a clear disambiguation error listing every candidate name + identifier.
func (s *Store) ResolveRecipient(raw string) (ResolvedRecipient, error) {
	q := strings.TrimSpace(raw)
	if q == "" {
		return ResolvedRecipient{}, fmt.Errorf("recipient is required")
	}
	db, cols, err := s.ensureDB()
	if err != nil {
		return ResolvedRecipient{}, err
	}
	allChats, _, err := s.loadAllChats(db, cols)
	if err != nil {
		return ResolvedRecipient{}, err
	}

	// 1. Exact chat GUID match.
	for _, c := range allChats {
		if c.ChatID == q {
			return ResolvedRecipient{
				ID:          c.ChatID,
				Handle:      c.ChatIdentifier,
				DisplayName: c.DisplayName,
				IsGroup:     c.IsGroup,
				HasChat:     true,
			}, nil
		}
	}

	// 2. Exact chat_identifier match.
	var identMatches []ChatSummary
	for _, c := range allChats {
		if strings.EqualFold(c.ChatIdentifier, q) {
			identMatches = append(identMatches, c)
		}
	}
	if len(identMatches) > 0 {
		// Group chats with same identifier shouldn't collide, but DM SMS+iMessage
		// for the exact same handle are the same person — pick preferred iMessage/most recent.
		best, ambiguous := pickBestOrAmbiguousChat(identMatches)
		if !ambiguous {
			return ResolvedRecipient{
				ID:          best.ChatID,
				Handle:      best.ChatIdentifier,
				DisplayName: best.DisplayName,
				IsGroup:     best.IsGroup,
				HasChat:     true,
			}, nil
		}
		return ResolvedRecipient{}, formatAmbiguousError(q, identMatches)
	}

	// 3. Direct email or phone number input.
	if looksLikeEmail(q) || looksLikePhone(q) {
		var phoneMatches []ChatSummary
		for _, c := range allChats {
			if c.IsGroup {
				continue
			}
			if handlesMatch(c.ChatIdentifier, q) {
				phoneMatches = append(phoneMatches, c)
			}
		}
		if len(phoneMatches) > 0 {
			best, ambiguous := pickBestOrAmbiguousChat(phoneMatches)
			if ambiguous {
				return ResolvedRecipient{}, formatAmbiguousError(q, phoneMatches)
			}
			// If the input is a bare 10-digit local number, also ensure no other
			// AddressBook contact has a different country-coded number sharing those 10 digits.
			if looksLikePhone(q) && !parsePhone(q).hasCountryCode {
				bestKey := canonicalHandleKey(best.ChatIdentifier)
				extraCands := []ResolvedRecipient{{
					ID:          best.ChatID,
					Handle:      best.ChatIdentifier,
					DisplayName: best.DisplayName,
					IsGroup:     false,
					HasChat:     true,
				}}
				seenKeys := map[string]bool{bestKey: true}
				for _, e := range s.contacts.Entries() {
					for _, p := range e.Phones {
						if !handlesMatch(p, q) {
							continue
						}
						pk := canonicalHandleKey(p)
						if seenKeys[pk] {
							continue
						}
						seenKeys[pk] = true
						extraCands = append(extraCands, ResolvedRecipient{
							ID:          p,
							Handle:      p,
							DisplayName: e.Name,
							IsGroup:     false,
							HasChat:     false,
						})
					}
				}
				if len(extraCands) > 1 {
					return ResolvedRecipient{}, formatCandidateAmbiguity(q, extraCands)
				}
			}
			return ResolvedRecipient{
				ID:          best.ChatID,
				Handle:      best.ChatIdentifier,
				DisplayName: best.DisplayName,
				IsGroup:     false,
				HasChat:     true,
			}, nil
		}
		// Check AddressBook ambiguity for bare 10-digit local numbers with no existing chat.
		if looksLikePhone(q) && !parsePhone(q).hasCountryCode {
			var abCands []ResolvedRecipient
			seenKeys := make(map[string]bool)
			for _, e := range s.contacts.Entries() {
				for _, p := range e.Phones {
					if !handlesMatch(p, q) {
						continue
					}
					pk := canonicalHandleKey(p)
					if seenKeys[pk] {
						continue
					}
					seenKeys[pk] = true
					abCands = append(abCands, ResolvedRecipient{
						ID:          p,
						Handle:      p,
						DisplayName: e.Name,
						IsGroup:     false,
						HasChat:     false,
					})
				}
			}
			if len(abCands) > 1 {
				return ResolvedRecipient{}, formatCandidateAmbiguity(q, abCands)
			}
		}
		// New direct handle not yet in chat.db.
		norm := q
		if looksLikePhone(q) {
			norm = NormalizePhone(q)
		} else {
			norm = strings.ToLower(q)
		}
		display := s.contacts.LookupHandle(norm)
		if display == "" {
			display = norm
		}
		return ResolvedRecipient{
			ID:          norm,
			Handle:      norm,
			DisplayName: display,
			IsGroup:     false,
			HasChat:     false,
		}, nil
	}

	// 4. Display name / contact name matching (exact case-insensitive first, then substring).
	type candidate struct {
		rec   ResolvedRecipient
		dedup string // canonical person/group key
	}

	addCandidate := func(list *[]candidate, seen map[string]bool, c candidate) {
		if seen[c.dedup] {
			return
		}
		seen[c.dedup] = true
		*list = append(*list, c)
	}

	lowQ := strings.ToLower(q)
	var exact, partial []candidate
	exactSeen := make(map[string]bool)
	partialSeen := make(map[string]bool)

	// Search existing chats (already sorted by LastMessageAt DESC).
	for _, c := range allChats {
		lowName := strings.ToLower(strings.TrimSpace(c.DisplayName))
		if lowName == "" {
			continue
		}
		dedupKey := "group:" + c.ChatID
		if !c.IsGroup {
			dedupKey = "dm:" + canonicalHandleKey(c.ChatIdentifier)
		}
		cand := candidate{
			rec: ResolvedRecipient{
				ID:          c.ChatID,
				Handle:      c.ChatIdentifier,
				DisplayName: c.DisplayName,
				IsGroup:     c.IsGroup,
				HasChat:     true,
			},
			dedup: dedupKey,
		}
		if lowName == lowQ {
			addCandidate(&exact, exactSeen, cand)
		} else if strings.Contains(lowName, lowQ) {
			addCandidate(&partial, partialSeen, cand)
		}
	}

	// Also check AddressBook contacts not already matched via an existing DM chat.
	for _, e := range s.contacts.Entries() {
		lowName := strings.ToLower(strings.TrimSpace(e.Name))
		if lowName == "" {
			continue
		}
		isExact := lowName == lowQ
		isPartial := !isExact && strings.Contains(lowName, lowQ)
		if !isExact && !isPartial {
			continue
		}
		handle := ""
		if len(e.Phones) > 0 {
			handle = e.Phones[0]
		} else if len(e.Emails) > 0 {
			handle = e.Emails[0]
		}
		if handle == "" {
			continue
		}
		dedupKey := "dm:" + canonicalHandleKey(handle)
		// Check if any phone/email of this contact already appeared in exact/partial.
		already := false
		for _, p := range e.Phones {
			dk := "dm:" + canonicalHandleKey(p)
			if (isExact && exactSeen[dk]) || (isPartial && (exactSeen[dk] || partialSeen[dk])) {
				already = true
				break
			}
		}
		for _, em := range e.Emails {
			dk := "dm:" + canonicalHandleKey(em)
			if (isExact && exactSeen[dk]) || (isPartial && (exactSeen[dk] || partialSeen[dk])) {
				already = true
				break
			}
		}
		if already {
			continue
		}
		cand := candidate{
			rec: ResolvedRecipient{
				ID:          handle,
				Handle:      handle,
				DisplayName: e.Name,
				IsGroup:     false,
				HasChat:     false,
			},
			dedup: dedupKey,
		}
		if isExact {
			addCandidate(&exact, exactSeen, cand)
		} else {
			addCandidate(&partial, partialSeen, cand)
		}
	}

	if len(exact) == 1 {
		return exact[0].rec, nil
	}
	if len(exact) > 1 {
		return ResolvedRecipient{}, formatCandidateAmbiguity(q, exactRecs(exact))
	}
	if len(partial) == 1 {
		return partial[0].rec, nil
	}
	if len(partial) > 1 {
		return ResolvedRecipient{}, formatCandidateAmbiguity(q, exactRecs(partial))
	}
	return ResolvedRecipient{}, fmt.Errorf("could not resolve iMessage recipient %q; specify a chat_id, phone number, or email", q)
}

func exactRecs[T interface{ ~struct{ rec ResolvedRecipient; dedup string } }](in []T) []ResolvedRecipient {
	out := make([]ResolvedRecipient, len(in))
	for i, c := range in {
		out[i] = struct {
			rec   ResolvedRecipient
			dedup string
		}(c).rec
	}
	return out
}

func preferIMessageChat(chats []ChatSummary) ChatSummary {
	for _, c := range chats {
		if strings.EqualFold(c.Service, "iMessage") || strings.HasPrefix(c.ChatID, "iMessage;") {
			return c
		}
	}
	return chats[0]
}

func pickBestOrAmbiguousChat(chats []ChatSummary) (ChatSummary, bool) {
	if len(chats) == 1 {
		return chats[0], false
	}
	// If all matches are DMs for the exact same canonical handle (e.g. SMS + iMessage),
	// prefer iMessage / most recent.
	firstKey := canonicalHandleKey(chats[0].ChatIdentifier)
	for _, c := range chats {
		if c.IsGroup || canonicalHandleKey(c.ChatIdentifier) != firstKey {
			return ChatSummary{}, true
		}
	}
	return preferIMessageChat(chats), false
}

func formatAmbiguousError(query string, chats []ChatSummary) error {
	recs := make([]ResolvedRecipient, len(chats))
	for i, c := range chats {
		recs[i] = ResolvedRecipient{ID: c.ChatID, DisplayName: c.DisplayName}
	}
	return formatCandidateAmbiguity(query, recs)
}

func formatCandidateAmbiguity(query string, recs []ResolvedRecipient) error {
	parts := make([]string, 0, len(recs))
	for _, r := range recs {
		if r.DisplayName != "" && r.DisplayName != r.ID {
			parts = append(parts, fmt.Sprintf("%s (%s)", r.DisplayName, r.ID))
		} else {
			parts = append(parts, r.ID)
		}
	}
	return fmt.Errorf("ambiguous recipient %q matches %d chats/contacts: %s; specify the exact chat_id, phone number, or email",
		query, len(recs), strings.Join(parts, ", "))
}

func (s *Store) loadAttachmentsForMessages(db *sql.DB, rowIDs []int64) map[int64][]AttachmentItem {
	out := make(map[int64][]AttachmentItem)
	if len(rowIDs) == 0 {
		return out
	}
	placeholders := make([]string, len(rowIDs))
	args := make([]any, len(rowIDs))
	for i, id := range rowIDs {
		placeholders[i] = "?"
		args[i] = id
	}
	q := fmt.Sprintf(`
		SELECT maj.message_id, a.ROWID, COALESCE(a.guid, ''), COALESCE(a.filename, ''),
		       COALESCE(a.transfer_name, ''), COALESCE(a.mime_type, ''), COALESCE(a.total_bytes, 0)
		FROM message_attachment_join maj
		JOIN attachment a ON a.ROWID = maj.attachment_id
		WHERE maj.message_id IN (%s)
		ORDER BY a.ROWID
	`, strings.Join(placeholders, ","))
	rows, err := db.Query(q, args...)
	if err != nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var mid, aid, totalBytes int64
		var guid, rawPath, transferName, mimeType string
		if err := rows.Scan(&mid, &aid, &guid, &rawPath, &transferName, &mimeType, &totalBytes); err != nil {
			continue
		}
		expanded := expandHomePath(rawPath)
		fname := transferName
		if fname == "" && expanded != "" {
			fname = filepath.Base(expanded)
		}
		out[mid] = append(out[mid], AttachmentItem{
			AttachmentID: strconv.FormatInt(aid, 10),
			GUID:         guid,
			Filename:     fname,
			FilePath:     expanded,
			MimeType:     mimeType,
			TotalBytes:   totalBytes,
		})
	}
	return out
}

func (s *Store) ListMessages(chatID string, before, after int64, sender string, hasAttachments bool, limit int) ([]MessageItem, error) {
	db, cols, err := s.ensureDB()
	if err != nil {
		return nil, err
	}
	if limit <= 0 {
		limit = 30
	}
	if limit > 200 {
		limit = 200
	}

	var resolvedChatGUID string
	if strings.TrimSpace(chatID) != "" {
		res, err := s.ResolveRecipient(chatID)
		if err != nil {
			return nil, err
		}
		if !res.HasChat {
			return []MessageItem{}, nil
		}
		resolvedChatGUID = res.ID
	}

	allChats, _, err := s.loadAllChats(db, cols)
	if err != nil {
		return nil, err
	}
	chatNames := make(map[string]string, len(allChats))
	for _, c := range allChats {
		chatNames[c.ChatID] = c.DisplayName
	}

	attrExpr, threadExpr, assocGUIDExpr, assocTypeExpr, assocEmojiExpr := cols.selectExprs()
	unixDateExpr := fmt.Sprintf("(CASE WHEN m.date >= %d OR m.date <= -%d THEN (m.date / 1000000000) + %d ELSE m.date + %d END)",
		appleNanoThreshold, appleNanoThreshold, appleEpochUnix, appleEpochUnix)

	var where []string
	var args []any
	if resolvedChatGUID != "" {
		where = append(where, "c.guid = ?")
		args = append(args, resolvedChatGUID)
	}
	if before > 0 {
		where = append(where, unixDateExpr+" < ?")
		args = append(args, before)
	}
	if after > 0 {
		where = append(where, unixDateExpr+" > ?")
		args = append(args, after)
	}
	if hasAttachments {
		where = append(where, "(COALESCE(m.cache_has_attachments, 0) = 1 OR EXISTS (SELECT 1 FROM message_attachment_join maj WHERE maj.message_id = m.ROWID))")
	}

	whereSQL := ""
	if len(where) > 0 {
		whereSQL = "WHERE " + strings.Join(where, " AND ")
	}

	// Fetch extra rows when sender filter is applied in Go (to support contact name matching).
	sqlLimit := limit
	if strings.TrimSpace(sender) != "" {
		sqlLimit = limit * 10
		if sqlLimit < 500 {
			sqlLimit = 500
		}
	}
	args = append(args, sqlLimit)

	q := fmt.Sprintf(`
		SELECT m.ROWID, COALESCE(m.guid, ''), COALESCE(c.guid, ''), COALESCE(h.id, ''),
		       COALESCE(m.is_from_me, 0), COALESCE(m.date, 0), COALESCE(m.text, ''), %s,
		       COALESCE(m.service, ''), COALESCE(m.is_read, 0),
		       %s, %s, %s, %s
		FROM message m
		JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
		JOIN chat c ON c.ROWID = cmj.chat_id
		LEFT JOIN handle h ON h.ROWID = m.handle_id
		%s
		ORDER BY m.date DESC, m.ROWID DESC
		LIMIT ?
	`, attrExpr, threadExpr, assocGUIDExpr, assocTypeExpr, assocEmojiExpr, whereSQL)

	rows, err := db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	senderFilter := strings.ToLower(strings.TrimSpace(sender))
	var msgs []MessageItem
	var rowIDs []int64

	for rows.Next() {
		var item MessageItem
		var rawDate, assocType int64
		var text, assocEmoji string
		var attr []byte
		var fromMe, isRead int
		if err := rows.Scan(
			&item.RowID, &item.MessageID, &item.ChatID, &item.SenderID,
			&fromMe, &rawDate, &text, &attr,
			&item.Service, &isRead,
			&item.ReplyToGUID, &item.AssociatedMessageGUID, &assocType, &assocEmoji,
		); err != nil {
			continue
		}
		if item.MessageID == "" {
			item.MessageID = strconv.FormatInt(item.RowID, 10)
		}
		item.FromMe = fromMe != 0
		item.IsRead = isRead != 0
		item.Timestamp = AppleTimeToUnix(rawDate)
		item.Text = extractMessageText(text, attr)
		item.ChatName = chatNames[item.ChatID]
		item.AssociatedMessageType = assocType
		item.TapbackType = TapbackLabel(assocType, assocEmoji)
		if item.FromMe {
			item.SenderName = "Me"
		} else if item.SenderID != "" {
			if cn := s.contacts.LookupHandle(item.SenderID); cn != "" {
				item.SenderName = cn
			} else {
				item.SenderName = item.SenderID
			}
		}

		if senderFilter != "" && !messageMatchesSender(item, senderFilter) {
			continue
		}
		msgs = append(msgs, item)
		rowIDs = append(rowIDs, item.RowID)
		if len(msgs) >= limit {
			break
		}
	}

	attMap := s.loadAttachmentsForMessages(db, rowIDs)
	for i := range msgs {
		if atts := attMap[msgs[i].RowID]; len(atts) > 0 {
			msgs[i].Attachments = atts
		}
	}
	return msgs, nil
}

func messageMatchesSender(m MessageItem, lowSender string) bool {
	if lowSender == "me" || lowSender == "self" {
		return m.FromMe
	}
	if strings.Contains(strings.ToLower(m.SenderName), lowSender) ||
		strings.Contains(strings.ToLower(m.SenderID), lowSender) {
		return true
	}
	qDigits := phoneDigits(lowSender)
	if len(qDigits) >= 4 && strings.Contains(phoneDigits(m.SenderID), qDigits) {
		return true
	}
	return false
}

// SearchMessages searches across decoded text (both message.text and attributedBody),
// attachment filenames, sender names/handles, and chat names.
func (s *Store) SearchMessages(query, chatID, sender string, hasAttachments bool, after, before int64, limit int) ([]MessageItem, error) {
	db, cols, err := s.ensureDB()
	if err != nil {
		return nil, err
	}
	if limit <= 0 {
		limit = 30
	}
	if limit > 100 {
		limit = 100
	}

	var resolvedChatGUID string
	if strings.TrimSpace(chatID) != "" {
		res, err := s.ResolveRecipient(chatID)
		if err != nil {
			return nil, err
		}
		if !res.HasChat {
			return []MessageItem{}, nil
		}
		resolvedChatGUID = res.ID
	}

	allChats, _, err := s.loadAllChats(db, cols)
	if err != nil {
		return nil, err
	}
	chatNames := make(map[string]string, len(allChats))
	for _, c := range allChats {
		chatNames[c.ChatID] = c.DisplayName
	}

	attrExpr, threadExpr, assocGUIDExpr, assocTypeExpr, assocEmojiExpr := cols.selectExprs()
	unixDateExpr := fmt.Sprintf("(CASE WHEN m.date >= %d OR m.date <= -%d THEN (m.date / 1000000000) + %d ELSE m.date + %d END)",
		appleNanoThreshold, appleNanoThreshold, appleEpochUnix, appleEpochUnix)

	var where []string
	var args []any
	if resolvedChatGUID != "" {
		where = append(where, "c.guid = ?")
		args = append(args, resolvedChatGUID)
	}
	if before > 0 {
		where = append(where, unixDateExpr+" < ?")
		args = append(args, before)
	}
	if after > 0 {
		where = append(where, unixDateExpr+" > ?")
		args = append(args, after)
	}
	if hasAttachments {
		where = append(where, "(COALESCE(m.cache_has_attachments, 0) = 1 OR EXISTS (SELECT 1 FROM message_attachment_join maj WHERE maj.message_id = m.ROWID))")
	}

	whereSQL := ""
	if len(where) > 0 {
		whereSQL = "WHERE " + strings.Join(where, " AND ")
	}

	// Preload attachment names map for messages that have attachments so we can match attachment names.
	attNamesByMsg := make(map[int64]string)
	if aRows, err := db.Query(`
		SELECT maj.message_id, COALESCE(a.transfer_name, ''), COALESCE(a.filename, '')
		FROM message_attachment_join maj
		JOIN attachment a ON a.ROWID = maj.attachment_id
	`); err == nil {
		for aRows.Next() {
			var mid int64
			var tn, fn string
			if err := aRows.Scan(&mid, &tn, &fn); err == nil {
				attNamesByMsg[mid] += " " + tn + " " + filepath.Base(fn)
			}
		}
		_ = aRows.Close()
	}

	q := fmt.Sprintf(`
		SELECT m.ROWID, COALESCE(m.guid, ''), COALESCE(c.guid, ''), COALESCE(h.id, ''),
		       COALESCE(m.is_from_me, 0), COALESCE(m.date, 0), COALESCE(m.text, ''), %s,
		       COALESCE(m.service, ''), COALESCE(m.is_read, 0),
		       %s, %s, %s, %s
		FROM message m
		JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
		JOIN chat c ON c.ROWID = cmj.chat_id
		LEFT JOIN handle h ON h.ROWID = m.handle_id
		%s
		ORDER BY m.date DESC, m.ROWID DESC
	`, attrExpr, threadExpr, assocGUIDExpr, assocTypeExpr, assocEmojiExpr, whereSQL)

	rows, err := db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	terms := strings.Fields(strings.ToLower(strings.TrimSpace(query)))
	senderFilter := strings.ToLower(strings.TrimSpace(sender))

	var matched []MessageItem
	var rowIDs []int64

	for rows.Next() {
		var item MessageItem
		var rawDate, assocType int64
		var text, assocEmoji string
		var attr []byte
		var fromMe, isRead int
		if err := rows.Scan(
			&item.RowID, &item.MessageID, &item.ChatID, &item.SenderID,
			&fromMe, &rawDate, &text, &attr,
			&item.Service, &isRead,
			&item.ReplyToGUID, &item.AssociatedMessageGUID, &assocType, &assocEmoji,
		); err != nil {
			continue
		}
		if item.MessageID == "" {
			item.MessageID = strconv.FormatInt(item.RowID, 10)
		}
		item.FromMe = fromMe != 0
		item.IsRead = isRead != 0
		item.Timestamp = AppleTimeToUnix(rawDate)
		item.Text = extractMessageText(text, attr)
		item.ChatName = chatNames[item.ChatID]
		item.AssociatedMessageType = assocType
		item.TapbackType = TapbackLabel(assocType, assocEmoji)
		if item.FromMe {
			item.SenderName = "Me"
		} else if item.SenderID != "" {
			if cn := s.contacts.LookupHandle(item.SenderID); cn != "" {
				item.SenderName = cn
			} else {
				item.SenderName = item.SenderID
			}
		}

		if senderFilter != "" && !messageMatchesSender(item, senderFilter) {
			continue
		}
		if len(terms) > 0 {
			haystack := strings.ToLower(item.Text + " " + attNamesByMsg[item.RowID] + " " + item.SenderName + " " + item.SenderID + " " + item.ChatName)
			allMatch := true
			for _, term := range terms {
				if !strings.Contains(haystack, term) {
					allMatch = false
					break
				}
			}
			if !allMatch {
				continue
			}
		}
		matched = append(matched, item)
		rowIDs = append(rowIDs, item.RowID)
		if len(matched) >= limit {
			break
		}
	}

	attMap := s.loadAttachmentsForMessages(db, rowIDs)
	for i := range matched {
		if atts := attMap[matched[i].RowID]; len(atts) > 0 {
			matched[i].Attachments = atts
		}
	}
	return matched, nil
}

func (s *Store) GetMessageContext(chatID, messageID string, beforeCount, afterCount int) ([]MessageItem, *MessageItem, []MessageItem, error) {
	db, cols, err := s.ensureDB()
	if err != nil {
		return nil, nil, nil, err
	}
	if beforeCount < 0 {
		beforeCount = 5
	}
	if beforeCount > 50 {
		beforeCount = 50
	}
	if afterCount < 0 {
		afterCount = 5
	}
	if afterCount > 50 {
		afterCount = 50
	}

	res, err := s.ResolveRecipient(chatID)
	if err != nil {
		return nil, nil, nil, err
	}
	if !res.HasChat {
		return nil, nil, nil, fmt.Errorf("chat not found: %s", chatID)
	}

	// Find target message ROWID in this chat (by guid or numeric ROWID).
	var targetRowID int64
	if numID, parseErr := strconv.ParseInt(strings.TrimSpace(messageID), 10, 64); parseErr == nil {
		err = db.QueryRow(`
			SELECT m.ROWID FROM message m
			JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
			JOIN chat c ON c.ROWID = cmj.chat_id
			WHERE c.guid = ? AND (m.ROWID = ? OR m.guid = ?)
			LIMIT 1
		`, res.ID, numID, messageID).Scan(&targetRowID)
	} else {
		err = db.QueryRow(`
			SELECT m.ROWID FROM message m
			JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
			JOIN chat c ON c.ROWID = cmj.chat_id
			WHERE c.guid = ? AND m.guid = ?
			LIMIT 1
		`, res.ID, messageID).Scan(&targetRowID)
	}
	if err != nil {
		return nil, nil, nil, fmt.Errorf("message %q not found in chat %s", messageID, res.ID)
	}

	attrExpr, threadExpr, assocGUIDExpr, assocTypeExpr, assocEmojiExpr := cols.selectExprs()

	fetchSlice := func(cmp string, ord string, lim int) ([]MessageItem, error) {
		if lim <= 0 {
			return []MessageItem{}, nil
		}
		q := fmt.Sprintf(`
			SELECT m.ROWID, COALESCE(m.guid, ''), COALESCE(c.guid, ''), COALESCE(h.id, ''),
			       COALESCE(m.is_from_me, 0), COALESCE(m.date, 0), COALESCE(m.text, ''), %s,
			       COALESCE(m.service, ''), COALESCE(m.is_read, 0),
			       %s, %s, %s, %s
			FROM message m
			JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
			JOIN chat c ON c.ROWID = cmj.chat_id
			LEFT JOIN handle h ON h.ROWID = m.handle_id
			WHERE c.guid = ? AND m.ROWID %s ?
			ORDER BY m.ROWID %s
			LIMIT ?
		`, attrExpr, threadExpr, assocGUIDExpr, assocTypeExpr, assocEmojiExpr, cmp, ord)
		rows, err := db.Query(q, res.ID, targetRowID, lim)
		if err != nil {
			return nil, err
		}
		defer rows.Close()
		var list []MessageItem
		var rids []int64
		for rows.Next() {
			var item MessageItem
			var rawDate, assocType int64
			var text, assocEmoji string
			var attr []byte
			var fromMe, isRead int
			if err := rows.Scan(
				&item.RowID, &item.MessageID, &item.ChatID, &item.SenderID,
				&fromMe, &rawDate, &text, &attr,
				&item.Service, &isRead,
				&item.ReplyToGUID, &item.AssociatedMessageGUID, &assocType, &assocEmoji,
			); err != nil {
				continue
			}
			if item.MessageID == "" {
				item.MessageID = strconv.FormatInt(item.RowID, 10)
			}
			item.FromMe = fromMe != 0
			item.IsRead = isRead != 0
			item.Timestamp = AppleTimeToUnix(rawDate)
			item.Text = extractMessageText(text, attr)
			item.ChatName = res.DisplayName
			item.AssociatedMessageType = assocType
			item.TapbackType = TapbackLabel(assocType, assocEmoji)
			if item.FromMe {
				item.SenderName = "Me"
			} else if item.SenderID != "" {
				if cn := s.contacts.LookupHandle(item.SenderID); cn != "" {
					item.SenderName = cn
				} else {
					item.SenderName = item.SenderID
				}
			}
			list = append(list, item)
			rids = append(rids, item.RowID)
		}
		attMap := s.loadAttachmentsForMessages(db, rids)
		for i := range list {
			if atts := attMap[list[i].RowID]; len(atts) > 0 {
				list[i].Attachments = atts
			}
		}
		return list, nil
	}

	beforeDesc, err := fetchSlice("<", "DESC", beforeCount)
	if err != nil {
		return nil, nil, nil, err
	}
	// Reverse beforeDesc so it is chronological (oldest -> newest).
	for i, j := 0, len(beforeDesc)-1; i < j; i, j = i+1, j-1 {
		beforeDesc[i], beforeDesc[j] = beforeDesc[j], beforeDesc[i]
	}

	targetSlice, err := fetchSlice("=", "ASC", 1)
	if err != nil || len(targetSlice) == 0 {
		return nil, nil, nil, fmt.Errorf("message %q not found", messageID)
	}
	afterAsc, err := fetchSlice(">", "ASC", afterCount)
	if err != nil {
		return nil, nil, nil, err
	}
	target := targetSlice[0]
	return beforeDesc, &target, afterAsc, nil
}

func (s *Store) GetAttachment(messageID, attachmentID string) (*AttachmentItem, error) {
	db, _, err := s.ensureDB()
	if err != nil {
		return nil, err
	}
	msgID := strings.TrimSpace(messageID)
	attID := strings.TrimSpace(attachmentID)
	if msgID == "" && attID == "" {
		return nil, fmt.Errorf("message_id or attachment_id is required")
	}

	var where []string
	var args []any
	if attID != "" {
		if num, perr := strconv.ParseInt(attID, 10, 64); perr == nil {
			where = append(where, "(a.ROWID = ? OR a.guid = ?)")
			args = append(args, num, attID)
		} else {
			where = append(where, "a.guid = ?")
			args = append(args, attID)
		}
	}
	if msgID != "" {
		if num, perr := strconv.ParseInt(msgID, 10, 64); perr == nil {
			where = append(where, "(m.ROWID = ? OR m.guid = ?)")
			args = append(args, num, msgID)
		} else {
			where = append(where, "m.guid = ?")
			args = append(args, msgID)
		}
	}

	q := fmt.Sprintf(`
		SELECT a.ROWID, COALESCE(a.guid, ''), COALESCE(a.filename, ''),
		       COALESCE(a.transfer_name, ''), COALESCE(a.mime_type, ''), COALESCE(a.total_bytes, 0)
		FROM attachment a
		JOIN message_attachment_join maj ON maj.attachment_id = a.ROWID
		JOIN message m ON m.ROWID = maj.message_id
		WHERE %s
		ORDER BY a.ROWID
		LIMIT 1
	`, strings.Join(where, " AND "))

	var aid, totalBytes int64
	var guid, rawPath, transferName, mimeType string
	if err := db.QueryRow(q, args...).Scan(&aid, &guid, &rawPath, &transferName, &mimeType, &totalBytes); err != nil {
		return nil, fmt.Errorf("attachment not found")
	}
	expanded := expandHomePath(rawPath)
	if expanded == "" {
		return nil, fmt.Errorf("attachment has no local file path")
	}
	st, err := os.Stat(expanded)
	if err != nil {
		return nil, fmt.Errorf("attachment file is not available locally at %s", expanded)
	}
	if st.IsDir() {
		return nil, fmt.Errorf("attachment path %s is a directory", expanded)
	}
	if totalBytes <= 0 {
		totalBytes = st.Size()
	}
	fname := transferName
	if fname == "" {
		fname = filepath.Base(expanded)
	}
	return &AttachmentItem{
		AttachmentID: strconv.FormatInt(aid, 10),
		GUID:         guid,
		Filename:     fname,
		FilePath:     expanded,
		MimeType:     mimeType,
		TotalBytes:   totalBytes,
	}, nil
}

// MaxMessageRowID returns the current MAX(ROWID) in the message table (0 if empty).
func (s *Store) MaxMessageRowID() (int64, error) {
	db, _, err := s.ensureDB()
	if err != nil {
		return 0, err
	}
	var maxID sql.NullInt64
	if err := db.QueryRow(`SELECT COALESCE(MAX(ROWID), 0) FROM message`).Scan(&maxID); err != nil {
		return 0, err
	}
	return maxID.Int64, nil
}

// PollIncomingSince returns new incoming (is_from_me = 0) non-tapback messages
// strictly after `cursor` along with the updated max ROWID cursor.
func (s *Store) PollIncomingSince(cursor int64) ([]IncomingEvent, int64, error) {
	return s.PollEventsSince(cursor, false, nil)
}

// PollEventsSince returns new non-tapback messages strictly after `cursor`.
// When includeSelf is true, human-typed outgoing (is_from_me = 1) messages are
// emitted as `message.self` unless suppressed by `echo` as a Diri-sent reply.
func (s *Store) PollEventsSince(cursor int64, includeSelf bool, echo *EchoTracker) ([]IncomingEvent, int64, error) {
	db, cols, err := s.ensureDB()
	if err != nil {
		return nil, cursor, err
	}
	attrExpr, _, _, assocTypeExpr, _ := cols.selectExprs()
	acctExpr := "''"
	if cols.hasChatAccountLogin {
		acctExpr = "COALESCE(c.account_login, '')"
	}

	rows, err := db.Query(fmt.Sprintf(`
		SELECT m.ROWID, COALESCE(m.guid, ''), COALESCE(c.guid, ''), COALESCE(c.chat_identifier, ''),
		       COALESCE(c.display_name, ''), COALESCE(c.style, 0), %s,
		       COALESCE(h.id, ''), COALESCE(m.is_from_me, 0), COALESCE(m.date, 0),
		       COALESCE(m.text, ''), %s, %s, COALESCE(m.cache_has_attachments, 0)
		FROM message m
		JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
		JOIN chat c ON c.ROWID = cmj.chat_id
		LEFT JOIN handle h ON h.ROWID = m.handle_id
		WHERE m.ROWID > ?
		ORDER BY m.ROWID ASC
	`, acctExpr, attrExpr, assocTypeExpr), cursor)
	if err != nil {
		return nil, cursor, err
	}
	defer rows.Close()

	nextCursor := cursor
	var events []IncomingEvent
	for rows.Next() {
		var rowID, rawDate, assocType int64
		var msgGUID, chatGUID, chatIdent, chatDisplay, acctLogin, handleID, text string
		var style, fromMe, hasAtt int
		var attr []byte
		if err := rows.Scan(
			&rowID, &msgGUID, &chatGUID, &chatIdent,
			&chatDisplay, &style, &acctLogin,
			&handleID, &fromMe, &rawDate,
			&text, &attr, &assocType, &hasAtt,
		); err != nil {
			continue
		}
		if rowID > nextCursor {
			nextCursor = rowID
		}
		if assocType != 0 {
			continue
		}
		isFromMe := fromMe != 0
		if isFromMe && !includeSelf {
			continue
		}
		decodedText := extractMessageText(text, attr)
		if isFromMe && echo != nil && echo.ConsumeIfEcho(chatGUID, chatIdent, handleID, decodedText, hasAtt != 0) {
			continue
		}
		if msgGUID == "" {
			msgGUID = strconv.FormatInt(rowID, 10)
		}
		grp := isGroupChat(chatGUID, style)
		isSelfChat := !grp && isSelfAccountHandle(chatIdent, acctLogin)
		if isFromMe {
			trimmed := strings.TrimSpace(decodedText)
			if !isSelfChat && !strings.HasPrefix(trimmed, "@") && !strings.HasPrefix(trimmed, "/") {
				continue
			}
		}
		evType := "message.dm"
		if isFromMe {
			evType = "message.self"
		} else if grp {
			evType = "message.group"
		}
		senderName := "Me"
		if !isFromMe {
			senderName = s.contacts.LookupHandle(handleID)
			if senderName == "" {
				senderName = handleID
			}
		}
		chatName := chatDisplay
		if chatName == "" {
			if !grp {
				if cn := s.contacts.LookupHandle(chatIdent); cn != "" {
					chatName = cn
				} else {
					chatName = chatIdent
				}
			} else {
				chatName = chatIdent
			}
		}
		ts := AppleTimeToUnix(rawDate)
		events = append(events, IncomingEvent{
			EventType:      evType,
			ChatID:         chatGUID,
			ChatName:       chatName,
			SenderID:       handleID,
			SenderName:     senderName,
			MessageID:      msgGUID,
			RowID:          rowID,
			Text:           decodedText,
			Timestamp:      ts,
			TimestampMs:    ts * 1000,
			HasAttachments: hasAtt != 0,
			IsGroup:        grp,
			IsFromMe:       isFromMe,
			IsSelfChat:     isSelfChat,
		})
	}
	return events, nextCursor, nil
}
