package diri

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"

// Every chat's entry has to survive to the next frame's poll. 128 slots for 205 chats lost each one
// before it was asked for again: no reply was read aloud, and each frame moved 12 KB per chat.
@(test)
test_voice_follows_every_chat_past_128 :: proc(t: ^testing.T) {
	v: Voice_State
	voice_init(&v)
	defer delete(v.turn_mem)
	voice_set_speak_mode(&v, .All_Chats)
	N :: 300
	ids: [N]string
	for &id, i in ids do id = fmt.tprintf("t-many-%d", i)
	for id, i in ids do testing.expect(t, !voice_poll_thread_completion(&v, id, true, 1, true, 5, i), "first sight is silent")
	for id, i in ids do testing.expectf(t, voice_poll_thread_completion(&v, id, false, 2, false, 40, i), "%s finished", id)
	testing.expect_value(t, len(v.turn_mem), N)

	// A new chat at the front moves every place by one: the entries follow, none is made twice.
	testing.expect(t, !voice_poll_thread_completion(&v, "t-new", false, 2, false, 40, 0))
	for id, i in ids do testing.expect(t, !voice_poll_thread_completion(&v, id, false, 2, false, 40, i + 1), "read already")
	testing.expect_value(t, len(v.turn_mem), N + 1)
	for id, i in ids do testing.expect(t, v.turn_mem[i + 1].key == text_hash(id), "found at its place the next time")
}

@(test)
test_client_buffer_rests_after_a_snapshot :: proc(t: ^testing.T) {
	c: Daemon_Client
	c.rx_buf = make([dynamic]u8, 0, CLIENT_RX_FIRST, bg_page_allocator())
	defer delete(c.rx_buf)
	part: [16384]u8
	for i in 0 ..< 400 {
		part = u8(i)
		append(&c.rx_buf, ..part[:])
	}
	testing.expect_value(t, len(c.rx_buf), 400 * 16384)
	for i in 0 ..< 400 do testing.expect(t, c.rx_buf[i * 16384] == u8(i) && c.rx_buf[i * 16384 + 16383] == u8(i), "kept while growing")
	client_rx_rest(&c)
	testing.expect_value(t, len(c.rx_buf), 400 * 16384) // half a line is waiting
	clear(&c.rx_buf)
	client_rx_rest(&c)
	testing.expect_value(t, cap(c.rx_buf), 0)
}

@(test)
test_closed_changes_pane_lets_a_big_diff_go :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	h := runtime.heap_allocator()
	saved_agents := g_app.agent_count
	g_app.agent_count = 0 // no Changes pane
	defer g_app.agent_count = saved_agents
	saved := g_dv
	defer g_dv = saved
	g_dv = {}
	CWD :: "/tmp/diri-let-go"
	g_dv.scope = .Uncommitted
	ws_set(g_dv.cwd[:], &g_dv.cwd_len, CWD)
	put :: proc(cwd: string, bytes: int, h: runtime.Allocator) -> ^Diff_Result {
		r := new(Diff_Result, h)
		r.cwd, r.scope, r.bytes = strings.clone(cwd, h), .Uncommitted, bytes
		diff_cache_install(r)
		return r
	}
	small := put(CWD, 1 * mem.Megabyte, h)
	testing.expect(t, g_dv.res == small, "the view takes its result")
	g_dv.scroll.offset = 120
	diff_cache_trim()
	testing.expect(t, g_dv.res == small, "a small one stays: opening Changes shows it at once")

	small.bytes = DIFF_CACHE_IDLE_BUDGET + 1
	diff_cache_trim()
	testing.expect(t, g_dv.res == nil && g_dv.let_go, "a big one goes")
	testing.expect(t, diff_cache_get(CWD, "", .Uncommitted) == nil, "and leaves the cache")

	again := put(CWD, 1 * mem.Megabyte, h)
	testing.expect(t, g_dv.res == again && !g_dv.let_go, "loaded again")
	testing.expect_value(t, g_dv.scroll.offset, 120)
	again.bytes = DIFF_CACHE_IDLE_BUDGET + 1
	diff_cache_trim()
}
