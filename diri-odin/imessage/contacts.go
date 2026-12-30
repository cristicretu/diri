package main

import (
	"database/sql"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"unicode"

	_ "modernc.org/sqlite"
)

type ContactEntry struct {
	Name   string   `json:"name"`
	Phones []string `json:"phones,omitempty"`
	Emails []string `json:"emails,omitempty"`
}

// AddressBook holds a read-only in-memory snapshot of local macOS Contacts
// loaded from AddressBook-v22.abcddb files. Missing or unreadable databases
// degrade gracefully to an empty book.
type AddressBook struct {
	byEmail        map[string]string   // lower(email) -> display name
	byPhone        map[string]string   // normalized phone (+digits or digits) -> display name
	byLast10       map[string]string   // last-10-digits -> display name (for bare 10-digit queries)
	last10Dup      map[string]bool     // tracks ambiguous last-10-digit collisions
	byLast10Local  map[string]string   // bare 10-digit local AddressBook phones -> display name
	last10LocalDup map[string]bool     // tracks ambiguous local 10-digit collisions
	entries        []ContactEntry      // all loaded contacts
	byNameKey      map[string][]string // lower(name) -> identifiers
}

func DefaultContactsDir() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "Library", "Application Support", "AddressBook")
}

func LoadAddressBook(contactsDir string) *AddressBook {
	ab := &AddressBook{
		byEmail:        make(map[string]string),
		byPhone:        make(map[string]string),
		byLast10:       make(map[string]string),
		last10Dup:      make(map[string]bool),
		byLast10Local:  make(map[string]string),
		last10LocalDup: make(map[string]bool),
		byNameKey:      make(map[string][]string),
	}
	if contactsDir == "" {
		return ab
	}

	var dbPaths []string
	rootDB := filepath.Join(contactsDir, "AddressBook-v22.abcddb")
	if info, err := os.Stat(rootDB); err == nil && !info.IsDir() {
		dbPaths = append(dbPaths, rootDB)
	}
	if matches, err := filepath.Glob(filepath.Join(contactsDir, "Sources", "*", "AddressBook-v22.abcddb")); err == nil {
		sort.Strings(matches)
		dbPaths = append(dbPaths, matches...)
	}

	seenContact := make(map[string]int) // key: lower(name) -> index in ab.entries
	for _, p := range dbPaths {
		ab.loadOneDB(p, seenContact)
	}
	return ab
}

func (ab *AddressBook) loadOneDB(dbPath string, seenContact map[string]int) {
	db, err := sql.Open("sqlite", sqliteReadOnlyDSN(dbPath))
	if err != nil {
		return
	}
	defer db.Close()

	// Map Z_PK -> display name
	names := make(map[int64]string)
	rows, err := db.Query(`SELECT Z_PK, COALESCE(ZFIRSTNAME,''), COALESCE(ZLASTNAME,''), COALESCE(ZNICKNAME,''), COALESCE(ZORGANIZATION,'') FROM ZABCDRECORD`)
	if err != nil {
		return
	}
	for rows.Next() {
		var pk int64
		var first, last, nick, org string
		if err := rows.Scan(&pk, &first, &last, &nick, &org); err != nil {
			continue
		}
		name := formatContactName(first, last, nick, org)
		if name != "" {
			names[pk] = name
		}
	}
	_ = rows.Close()
	if len(names) == 0 {
		return
	}

	ensureEntry := func(name string) int {
		k := strings.ToLower(name)
		if idx, ok := seenContact[k]; ok {
			return idx
		}
		idx := len(ab.entries)
		ab.entries = append(ab.entries, ContactEntry{Name: name})
		seenContact[k] = idx
		return idx
	}

	// Phone numbers
	if pRows, err := db.Query(`SELECT ZOWNER, COALESCE(ZFULLNUMBER,'') FROM ZABCDPHONENUMBER WHERE ZOWNER IS NOT NULL`); err == nil {
		for pRows.Next() {
			var owner int64
			var raw string
			if err := pRows.Scan(&owner, &raw); err != nil {
				continue
			}
			name, ok := names[owner]
			if !ok {
				continue
			}
			norm := NormalizePhone(raw)
			if norm == "" {
				continue
			}
			p := parsePhone(raw)
			if _, exists := ab.byPhone[norm]; !exists {
				ab.byPhone[norm] = name
			}
			if p.digits != "" {
				if _, exists := ab.byPhone[p.digits]; !exists {
					ab.byPhone[p.digits] = name
				}
			}
			if len(p.digits) >= 10 {
				l10 := p.digits[len(p.digits)-10:]
				if prev, exists := ab.byLast10[l10]; exists && prev != name {
					ab.last10Dup[l10] = true
				} else if !exists {
					ab.byLast10[l10] = name
				}
				if !p.hasCountryCode && len(p.digits) == 10 {
					if prev, exists := ab.byLast10Local[l10]; exists && prev != name {
						ab.last10LocalDup[l10] = true
					} else if !exists {
						ab.byLast10Local[l10] = name
					}
				}
			}
			idx := ensureEntry(name)
			if !sliceContains(ab.entries[idx].Phones, norm) {
				ab.entries[idx].Phones = append(ab.entries[idx].Phones, norm)
			}
		}
		_ = pRows.Close()
	}

	// Email addresses
	if eRows, err := db.Query(`SELECT ZOWNER, COALESCE(ZADDRESSNORMALIZED,''), COALESCE(ZADDRESS,'') FROM ZABCDEMAILADDRESS WHERE ZOWNER IS NOT NULL`); err == nil {
		for eRows.Next() {
			var owner int64
			var normAddr, rawAddr string
			if err := eRows.Scan(&owner, &normAddr, &rawAddr); err != nil {
				continue
			}
			name, ok := names[owner]
			if !ok {
				continue
			}
			email := strings.ToLower(strings.TrimSpace(rawAddr))
			if email == "" {
				email = strings.ToLower(strings.TrimSpace(normAddr))
			}
			if email == "" {
				continue
			}
			if _, exists := ab.byEmail[email]; !exists {
				ab.byEmail[email] = name
			}
			idx := ensureEntry(name)
			if !sliceContains(ab.entries[idx].Emails, email) {
				ab.entries[idx].Emails = append(ab.entries[idx].Emails, email)
			}
		}
		_ = eRows.Close()
	}
}

func formatContactName(first, last, nick, org string) string {
	first = strings.TrimSpace(first)
	last = strings.TrimSpace(last)
	nick = strings.TrimSpace(nick)
	org = strings.TrimSpace(org)
	switch {
	case first != "" && last != "":
		return first + " " + last
	case first != "":
		return first
	case last != "":
		return last
	case nick != "":
		return nick
	default:
		return org
	}
}

// LookupHandle resolves a phone number or email handle to a contact display name.
func (ab *AddressBook) LookupHandle(handle string) string {
	if ab == nil || handle == "" {
		return ""
	}
	h := strings.TrimSpace(handle)
	if strings.Contains(h, "@") {
		return ab.byEmail[strings.ToLower(h)]
	}
	norm := NormalizePhone(h)
	if norm == "" {
		return ""
	}
	p := parsePhone(h)
	if name, ok := ab.byPhone[norm]; ok {
		return name
	}
	if name, ok := ab.byPhone[p.digits]; ok {
		return name
	}
	if len(p.digits) >= 10 {
		l10 := p.digits[len(p.digits)-10:]
		if !p.hasCountryCode && len(p.digits) == 10 {
			if !ab.last10Dup[l10] {
				if name, ok := ab.byLast10[l10]; ok {
					return name
				}
			}
		} else if p.hasCountryCode {
			if !ab.last10LocalDup[l10] {
				if name, ok := ab.byLast10Local[l10]; ok {
					return name
				}
			}
		}
	}
	return ""
}

// Entries returns all contacts loaded from AddressBook.
func (ab *AddressBook) Entries() []ContactEntry {
	if ab == nil {
		return nil
	}
	return ab.entries
}

type parsedPhone struct {
	digits         string
	hasCountryCode bool
}

func parsePhone(raw string) parsedPhone {
	s := strings.TrimSpace(raw)
	if s == "" {
		return parsedPhone{}
	}
	hasPlus := strings.HasPrefix(s, "+")
	digits := phoneDigits(s)
	if len(digits) < 3 {
		return parsedPhone{}
	}
	has00 := !hasPlus && strings.HasPrefix(digits, "00") && len(digits) >= 9
	if has00 {
		digits = digits[2:]
	}
	return parsedPhone{
		digits:         digits,
		hasCountryCode: hasPlus || has00 || len(digits) > 10,
	}
}

// NormalizePhone strips punctuation while preserving a leading '+' when present
// (converting a leading '00' international dialing prefix to '+').
func NormalizePhone(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	hasPlus := strings.HasPrefix(s, "+")
	digits := phoneDigits(s)
	if len(digits) < 3 {
		return ""
	}
	if !hasPlus && strings.HasPrefix(digits, "00") && len(digits) >= 9 {
		return "+" + digits[2:]
	}
	if hasPlus {
		return "+" + digits
	}
	return digits
}

func phoneDigits(s string) string {
	var b strings.Builder
	for _, r := range s {
		if unicode.IsDigit(r) {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func looksLikePhone(s string) bool {
	s = strings.TrimSpace(s)
	if s == "" || strings.Contains(s, "@") || strings.Contains(s, ";") {
		return false
	}
	digits := 0
	for _, r := range s {
		switch {
		case unicode.IsDigit(r):
			digits++
		case r == '+' || r == '-' || r == ' ' || r == '(' || r == ')' || r == '.':
		default:
			return false
		}
	}
	return digits >= 7
}

func looksLikeEmail(s string) bool {
	s = strings.TrimSpace(s)
	at := strings.IndexByte(s, '@')
	return at > 0 && at < len(s)-1 && !strings.ContainsAny(s, " \t\r\n;")
}

func sliceContains(ss []string, target string) bool {
	for _, s := range ss {
		if s == target {
			return true
		}
	}
	return false
}
