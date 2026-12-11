package diri

// A chat opens with its end laid out; the messages above join a few per frame.
//
// Laying out a long chat whole took up to 34 ms inside the frame that should show it. Only its last
// screens are needed for that. `chat_from` is the first message the chat lays out: everything above
// is left out of its height until chat_open_step has measured it, a few milliseconds per frame, and
// then the offset moves by the same height, so what is on screen stays where it is. The same holds
// for messages that are still on their way from the daemon (state_tail.odin).

import "core:time"

CHAT_OPEN_H :: f32(2400) // at least this much is laid out when a chat opens
CHAT_OPEN_STEP_MS :: 3.0 // per frame, after that

@(private = "file")
Chat_Open :: struct {
	tid:  [64]u8,
	n:    int,
	from: int,
	used: u32,
}

// The chats on screen, plus a few just left.
@(private = "file")
g_open: [MAX_SPLIT_PANES * 2]Chat_Open
@(private = "file")
g_open_tick: u32

@(private = "file")
open_find :: proc(tid: string) -> ^Chat_Open {
	for &o in g_open do if o.n > 0 && string(o.tid[:o.n]) == tid do return &o
	return nil
}

// Rough height from the text, only to decide how many messages to start with.
@(private = "file")
open_guess_h :: proc(m: ^Store_Message) -> f32 {
	lines := 1 + len(m.text) / 110
	for b in transmute([]u8)m.text do if b == '\n' do lines += 1
	return f32(lines) * 18.0 + 40.0
}

// First message of the chat to lay out. `whole`: the person is somewhere in the middle of it.
chat_from :: proc(live: ^Store_Thread, whole := false) -> int {
	n := len(live.messages)
	blank := min(live.blank, n)
	if n == 0 || len(live.id) == 0 || len(live.id) > 64 do return blank
	o := open_find(live.id)
	if o == nil {
		o = &g_open[0]
		for &s in g_open do if s.used < o.used do o = &s
		o^ = {}
		o.n = copy(o.tid[:], live.id)
		o.from = n
		h := f32(0)
		if whole do o.from = 0
		for o.from > 0 && h < CHAT_OPEN_H {
			o.from -= 1
			h += open_guess_h(&live.messages[o.from])
		}
	}
	g_open_tick += 1
	o.used = g_open_tick
	if o.from >= n do o.from = n - 1 // rewound past it
	o.from = max(o.from, blank)
	return o.from
}

// The chat is opened at its end again.
chat_open_reset :: proc(tid: string) {
	if o := open_find(tid); o != nil do o^ = {}
}

// A search result points at this message: lay the chat out from there.
chat_open_reach :: proc(live: ^Store_Thread, mi: int) {
	_ = chat_from(live)
	if o := open_find(live.id); o != nil && mi >= 0 && mi >= live.blank do o.from = min(o.from, mi)
}

// After a chat is drawn: measures more of what is above and adds it. Returns the height added.
chat_open_step :: proc(live: ^Store_Thread, col_w: f32, sm: Size_Metrics, th: ^Theme, in_split: bool, reply_inset: f32 = 0) -> (added: f32) {
	if live == nil do return 0
	o := open_find(live.id)
	if o == nil || o.from <= live.blank do return 0
	start := time.tick_now()
	for o.from > live.blank {
		h, _ := measure_chat_messages(live, o.from - 1, o.from, col_w, sm, th, in_split, reply_inset)
		added += h
		o.from -= 1
		if time.duration_milliseconds(time.tick_since(start)) > CHAT_OPEN_STEP_MS do break
	}
	return
}

// Whether a chat has messages that are here but not laid out yet (another frame is needed).
chat_open_more :: proc(live: ^Store_Thread) -> bool {
	if live == nil do return false
	o := open_find(live.id)
	return o != nil && o.from > live.blank
}
