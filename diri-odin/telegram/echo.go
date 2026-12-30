package main

import (
	"strings"
	"sync"
	"time"
)

const (
	tgEchoIDTTL   = 10 * time.Minute
	tgEchoTextTTL = 25 * time.Second
)

type tgEchoText struct {
	chatID string
	text   string
	at     time.Time
}

// EchoTracker suppresses live echoes of messages that Diri itself just sent on Telegram
// so Saved Messages and group commands never loop back onto the agent.
type EchoTracker struct {
	mu      sync.Mutex
	sentIDs map[string]time.Time
	pending []tgEchoText
	nowFn   func() time.Time
}

func NewEchoTracker() *EchoTracker {
	return &EchoTracker{
		sentIDs: make(map[string]time.Time),
		nowFn:   time.Now,
	}
}

func (e *EchoTracker) now() time.Time {
	if e != nil && e.nowFn != nil {
		return e.nowFn()
	}
	return time.Now()
}

func (e *EchoTracker) pruneLocked(now time.Time) {
	for id, t := range e.sentIDs {
		if now.Sub(t) > tgEchoIDTTL {
			delete(e.sentIDs, id)
		}
	}
	keep := e.pending[:0]
	for _, p := range e.pending {
		if now.Sub(p.at) <= tgEchoTextTTL {
			keep = append(keep, p)
		}
	}
	e.pending = keep
}

func (e *EchoTracker) RememberPending(chatID, text string) {
	if e == nil {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.now()
	e.pruneLocked(now)
	e.pending = append(e.pending, tgEchoText{
		chatID: strings.TrimSpace(chatID),
		text:   strings.TrimSpace(text),
		at:     now,
	})
}

func (e *EchoTracker) RememberID(chatID, msgID string) {
	if e == nil || strings.TrimSpace(msgID) == "" {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.now()
	e.pruneLocked(now)
	key := strings.TrimSpace(chatID) + ":" + strings.TrimSpace(msgID)
	e.sentIDs[key] = now
}

func (e *EchoTracker) ConsumeIfEcho(chatID, msgID, text string) bool {
	if e == nil {
		return false
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.now()
	e.pruneLocked(now)

	cid := strings.TrimSpace(chatID)
	mid := strings.TrimSpace(msgID)
	if mid != "" {
		if _, ok := e.sentIDs[cid+":"+mid]; ok {
			return true
		}
	}
	tx := strings.TrimSpace(text)
	for i, p := range e.pending {
		if p.chatID == cid && (p.text == tx || p.text == "") {
			e.pending = append(e.pending[:i], e.pending[i+1:]...)
			if mid != "" {
				e.sentIDs[cid+":"+mid] = now
			}
			return true
		}
	}
	return false
}
