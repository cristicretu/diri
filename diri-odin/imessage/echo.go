package main

import (
	"strings"
	"sync"
	"time"
)

const imessageEchoTTL = 30 * time.Second

type imEchoEntry struct {
	chatID string
	handle string
	text   string
	isFile bool
	at     time.Time
}

// EchoTracker suppresses chat.db poll echoes of messages/files just sent by Diri
// via osascript so self-chats and group commands never enter an infinite loop.
type EchoTracker struct {
	mu      sync.Mutex
	entries []imEchoEntry
	nowFn   func() time.Time
}

func NewEchoTracker() *EchoTracker {
	return &EchoTracker{nowFn: time.Now}
}

func (e *EchoTracker) now() time.Time {
	if e != nil && e.nowFn != nil {
		return e.nowFn()
	}
	return time.Now()
}

func (e *EchoTracker) pruneLocked(now time.Time) {
	keep := e.entries[:0]
	for _, x := range e.entries {
		if now.Sub(x.at) <= imessageEchoTTL {
			keep = append(keep, x)
		}
	}
	e.entries = keep
}

func (e *EchoTracker) RememberPending(chatID, handle, text string, isFile bool) {
	if e == nil {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.now()
	e.pruneLocked(now)
	e.entries = append(e.entries, imEchoEntry{
		chatID: strings.TrimSpace(chatID),
		handle: strings.TrimSpace(handle),
		text:   strings.TrimSpace(text),
		isFile: isFile,
		at:     now,
	})
}

func (e *EchoTracker) ConsumeIfEcho(chatGUID, chatIdent, handleID, text string, hasAtt bool) bool {
	if e == nil {
		return false
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.now()
	e.pruneLocked(now)

	tx := strings.TrimSpace(text)
	for i, x := range e.entries {
		targetMatch := (x.chatID != "" && strings.EqualFold(x.chatID, chatGUID)) ||
			(x.handle != "" && (handlesMatch(x.handle, chatIdent) || handlesMatch(x.handle, handleID)))
		if !targetMatch {
			continue
		}
		if x.isFile {
			if hasAtt {
				e.entries = append(e.entries[:i], e.entries[i+1:]...)
				return true
			}
			continue
		}
		if x.text == tx {
			e.entries = append(e.entries[:i], e.entries[i+1:]...)
			return true
		}
	}
	return false
}

// isSelfAccountHandle reports whether a 1:1 iMessage chat identifier refers to the
// local Mac's own Messages account login (e.g. account_login "E:me@icloud.com" or "P:+15551234567").
func isSelfAccountHandle(chatIdent, accountLogin string) bool {
	ci := strings.TrimSpace(chatIdent)
	al := strings.TrimSpace(accountLogin)
	if ci == "" || al == "" {
		return false
	}
	if len(al) > 2 && (al[0] == 'E' || al[0] == 'P' || al[0] == 'e' || al[0] == 'p') && al[1] == ':' {
		al = strings.TrimSpace(al[2:])
	}
	if al == "" {
		return false
	}
	if strings.EqualFold(ci, al) {
		return true
	}
	return handlesMatch(ci, al)
}
