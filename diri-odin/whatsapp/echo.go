package main

import (
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
)

const (
	echoIDTTL   = 10 * time.Minute
	echoTextTTL = 25 * time.Second
)

type echoTextEntry struct {
	chatJID string
	text    string
	at      time.Time
}

// EchoTracker suppresses live echoes of messages that Diri itself just sent
// so self-chat ("Message Yourself") and group commands never enter an infinite loop.
type EchoTracker struct {
	mu      sync.Mutex
	sentIDs map[string]time.Time
	pending []echoTextEntry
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
		if now.Sub(t) > echoIDTTL {
			delete(e.sentIDs, id)
		}
	}
	keep := e.pending[:0]
	for _, p := range e.pending {
		if now.Sub(p.at) <= echoTextTTL {
			keep = append(keep, p)
		}
	}
	e.pending = keep
}

// RememberPending records a pre-send fingerprint before calling WhatsApp's network send,
// because whatsmeow can deliver the live echo event before SendMessage returns.
func (e *EchoTracker) RememberPending(chatJID, text string) {
	if e == nil {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.now()
	e.pruneLocked(now)
	e.pending = append(e.pending, echoTextEntry{
		chatJID: strings.TrimSpace(chatJID),
		text:    strings.TrimSpace(text),
		at:      now,
	})
}

// RememberID records the confirmed WhatsApp message ID returned by SendMessage / SendFile.
func (e *EchoTracker) RememberID(msgID string) {
	if e == nil || strings.TrimSpace(msgID) == "" {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.now()
	e.pruneLocked(now)
	e.sentIDs[strings.TrimSpace(msgID)] = now
}

// ConsumeIfEcho returns true if an outgoing live event was sent by this Diri helper.
func (e *EchoTracker) ConsumeIfEcho(msgID, chatJID, text string) bool {
	if e == nil {
		return false
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.now()
	e.pruneLocked(now)

	id := strings.TrimSpace(msgID)
	if id != "" {
		if _, ok := e.sentIDs[id]; ok {
			return true
		}
	}
	cj := strings.TrimSpace(chatJID)
	tx := strings.TrimSpace(text)
	for i, p := range e.pending {
		if sameWhatsAppUser(p.chatJID, cj) && (p.text == tx || p.text == "") {
			e.pending = append(e.pending[:i], e.pending[i+1:]...)
			if id != "" {
				e.sentIDs[id] = now
			}
			return true
		}
	}
	return false
}

func waUserPart(jid string) string {
	s := strings.TrimSpace(jid)
	if at := strings.IndexByte(s, '@'); at >= 0 {
		s = s[:at]
	}
	if colon := strings.IndexByte(s, ':'); colon >= 0 {
		s = s[:colon]
	}
	return s
}

func sameWhatsAppUser(a, b string) bool {
	a = strings.TrimSpace(a)
	b = strings.TrimSpace(b)
	if a == "" || b == "" {
		return false
	}
	if strings.EqualFold(a, b) {
		return true
	}
	// Group JIDs only match exact group JIDs.
	if strings.HasSuffix(a, "@g.us") || strings.HasSuffix(b, "@g.us") {
		return false
	}
	ua, ub := waUserPart(a), waUserPart(b)
	return ua != "" && ua == ub
}

func extractMentionedJIDs(raw *waE2E.Message) []string {
	msg := raw
	for i := 0; i < 4 && msg != nil; i++ {
		switch {
		case msg.GetEphemeralMessage() != nil && msg.GetEphemeralMessage().GetMessage() != nil:
			msg = msg.GetEphemeralMessage().GetMessage()
		case msg.GetViewOnceMessage() != nil && msg.GetViewOnceMessage().GetMessage() != nil:
			msg = msg.GetViewOnceMessage().GetMessage()
		case msg.GetViewOnceMessageV2() != nil && msg.GetViewOnceMessageV2().GetMessage() != nil:
			msg = msg.GetViewOnceMessageV2().GetMessage()
		case msg.GetDocumentWithCaptionMessage() != nil && msg.GetDocumentWithCaptionMessage().GetMessage() != nil:
			msg = msg.GetDocumentWithCaptionMessage().GetMessage()
		default:
			i = 4
		}
	}
	if msg == nil {
		return nil
	}
	var ci *waE2E.ContextInfo
	switch {
	case msg.GetExtendedTextMessage() != nil:
		ci = msg.GetExtendedTextMessage().GetContextInfo()
	case msg.GetImageMessage() != nil:
		ci = msg.GetImageMessage().GetContextInfo()
	case msg.GetVideoMessage() != nil:
		ci = msg.GetVideoMessage().GetContextInfo()
	case msg.GetDocumentMessage() != nil:
		ci = msg.GetDocumentMessage().GetContextInfo()
	}
	if ci == nil {
		return nil
	}
	return ci.GetMentionedJID()
}

func isJIDMentioned(mentioned []string, meJID string) bool {
	if meJID == "" || len(mentioned) == 0 {
		return false
	}
	for _, m := range mentioned {
		if sameWhatsAppUser(m, meJID) {
			return true
		}
	}
	return false
}
