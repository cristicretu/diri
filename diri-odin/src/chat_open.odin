package diri

// A chat opens with its end laid out; the messages above join a few per frame.
//
// Laying out a long chat whole took up to 34 ms inside the frame that should show it. Only its last
// screens are needed for that. `chat_from` is the first message the chat lays out: everything above
// is left out of its height until chat_open_step has measured it, a few milliseconds per frame, and
// then the offset moves by the same height, so what is on screen stays where it is. The same holds
// for messages that are still on their way from the daemon (state_tail.odin).
//
// How many messages that takes is measured, never guessed from their text: a guess that is too high
// (a wide window, a long message shown folded, Markdown that joins its lines) opens on a half-empty view.

import "core:time"

CHAT_OPEN_H :: f32(2400) // at least this much is laid out when a chat opens
CHAT_OPEN_STEP_MS :: 3.0 // per frame, after that
CHAT_OPEN_MIN_H :: f32(20) // no message that shows is shorter: for callers that can't measure

@(private = "file")
Chat_Open :: struct {
	tid:    [64]u8,
	n:      int,
	from:   int,
	filled: bool, // enough is laid out to cover the view
	used:   u32,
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

@(private = "file")
open_slot :: proc(live: ^Store_Thread) -> ^Chat_Open {
	if len(live.messages) == 0 || len(live.id) == 0 || len(live.id) > 64 do return nil
	o := open_find(live.id)
	if o == nil {
		o = &g_open[0]
		for &s in g_open do if s.used < o.used do o = &s
		o^ = {from = len(live.messages)}
		o.n = copy(o.tid[:], live.id)
	}
	g_open_tick += 1
	o.used = g_open_tick
	return o
}

// The least a message can take: 0 for one that isn't shown.
chat_open_min_h :: proc(live: ^Store_Thread, mi: int) -> f32 {
	last := mi == len(live.messages) - 1
	return reply_steered_away(&live.messages[mi], live.running && last, live.id, mi) ? 0 : CHAT_OPEN_MIN_H
}

// First message of the chat to lay out.
chat_from :: proc(live: ^Store_Thread) -> int {
	n := len(live.messages)
	blank := min(live.blank, n)
	o := open_slot(live)
	if o == nil do return blank
	if !o.filled && o.from == n do for h := f32(0); o.from > blank && h < CHAT_OPEN_H; {
		o.from -= 1
		h += chat_open_min_h(live, o.from)
	}
	if o.from >= n do o.from = n - 1 // rewound past it
	o.from = max(o.from, blank)
	return o.from
}

// Before a chat is first laid out: takes messages from its end up until they cover the view.
// `whole`: the person is somewhere in the middle of it.
chat_open_fill :: proc(app: ^App_State, live: ^Store_Thread, cl: ^Chat_Lay, th: ^Theme, vp_h: f32, whole: bool) {
	o := open_slot(live)
	if o == nil || o.filled do return
	o.filled = true
	n := len(live.messages)
	blank := min(live.blank, n)
	top := whole ? blank : clamp(o.from, blank, n)
	grp_live := cl.split ? -1 : group_live_idx(live)
	h := f32(0)
	for mi := n - 1; mi >= blank && (mi >= top || h < max(CHAT_OPEN_H, vp_h + CHAT_CULL_MARGIN)); mi -= 1 {
		o.from = mi
		h += chat_msg_height(app, live, mi, cl, grp_live, th).total_h
	}
}

// The chat is opened at its end again.
chat_open_reset :: proc(tid: string) {
	if o := open_find(tid); o != nil do o^ = {}
}

// A search result points at this message: lay the chat out from there.
chat_open_reach :: proc(live: ^Store_Thread, mi: int) {
	if o := open_slot(live); o != nil && mi >= 0 && mi >= live.blank do o.from = min(o.from, mi)
}

// After a chat is drawn: measures more of what is above and adds it. Returns the height added.
chat_open_step :: proc(app: ^App_State, live: ^Store_Thread, cl: ^Chat_Lay, th: ^Theme) -> (added: f32) {
	if live == nil do return 0
	o := open_find(live.id)
	if o == nil || o.from <= live.blank do return 0
	start := time.tick_now()
	grp_live := cl.split ? -1 : group_live_idx(live)
	for o.from > live.blank {
		added += chat_msg_height(app, live, o.from - 1, cl, grp_live, th).total_h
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
