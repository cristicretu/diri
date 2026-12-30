package main

import (
	"fmt"
	"sync"
	"time"
)

// SendLimiter enforces gentle personal-use sending pacing to protect the user's
// Telegram account from flood waits and automated spam restrictions.
type SendLimiter struct {
	mu          sync.Mutex
	minInterval time.Duration
	maxPerMin   int
	maxPerChat  int
	lastSend    time.Time
	globalLog   []time.Time
	chatLog     map[string][]time.Time
	nowFn       func() time.Time
}

func NewSendLimiter() *SendLimiter {
	return &SendLimiter{
		minInterval: 1500 * time.Millisecond,
		maxPerMin:   20,
		maxPerChat:  8,
		chatLog:     make(map[string][]time.Time),
		nowFn:       time.Now,
	}
}

func (l *SendLimiter) Allow(chatID string) error {
	l.mu.Lock()
	defer l.mu.Unlock()

	now := l.nowFn()
	for !l.lastSend.IsZero() && l.minInterval > 0 {
		wait := l.minInterval - now.Sub(l.lastSend)
		if wait <= 0 {
			break
		}
		l.mu.Unlock()
		time.Sleep(wait)
		l.mu.Lock()
		now = l.nowFn()
	}

	cutoff := now.Add(-time.Minute)
	l.globalLog = pruneTimes(l.globalLog, cutoff)
	if len(l.globalLog) >= l.maxPerMin {
		return fmt.Errorf("rate limit reached (%d messages per minute); wait a moment before sending again", l.maxPerMin)
	}

	cl := pruneTimes(l.chatLog[chatID], cutoff)
	if len(cl) >= l.maxPerChat {
		return fmt.Errorf("rate limit reached for this chat (%d messages per minute); wait a moment before sending again", l.maxPerChat)
	}

	l.lastSend = now
	l.globalLog = append(l.globalLog, now)
	l.chatLog[chatID] = append(cl, now)
	return nil
}

func pruneTimes(ts []time.Time, cutoff time.Time) []time.Time {
	keep := ts[:0]
	for _, t := range ts {
		if t.After(cutoff) {
			keep = append(keep, t)
		}
	}
	return keep
}
