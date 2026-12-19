#+build darwin, linux
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"

// A reply coming in word by word, through whole frames of the app: nothing under it may go up and down.

@(private = "file")
SS_REPLY :: "I looked at the code around this first. The change is small, and it stays in one place.\\n\\nThere are three ways to do it:\\n\\n1. Keep one request in flight and let the others wait for its answer\\n2. Let the server accept the old value for ten seconds\\n3. Try again once when the first try is refused\\n\\nI would take the first. This is the change:\\n\\n```ts\\nasync function token() {\\n  pending ??= refresh(stored)\\n  return t\\n}\\n```\\n\\n- **One** thing\\n- Another\\n\\nNothing else depends on the old order."

@(private = "file")
ss_push :: proc(peer: i32, home: string, past: int, text: string) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"web","path":"%s/web"}}],"threads":[{{"id":"g-a","group_idx":0,"title":"Fix the login race","cwd":"%s/web","model_id":"claude-opus-5-5","last_provider":"claude","running":true,"updated_at":%d,"messages":[`, home, home, diri_now_unix())
	for i in 0 ..< past do fmt.sbprintf(&b, `{{"from_user":true,"text":"Question %d"}},{{"text":"%s"}},`, i, SS_REPLY)
	fmt.sbprintf(&b, `{{"from_user":true,"text":"And now?"}},{{"text":"%s"}}]}}]}}}}`, text)
	strings.write_byte(&b, '\n')
	s := strings.to_string(b)
	for at := 0; at < len(s); {
		n := posix.write(posix.FD(peer), raw_data(s[at:]), uint(len(s[at:])))
		if n <= 0 do break
		at += int(n)
	}
}

@(private = "file")
Ss_Frame :: struct {h, bottom, ink: f32}

@(private = "file")
ss_frame :: proc() -> (f: Ss_Frame) {
	sc_frame()
	f.h = g_app.chat_scroll.content_h
	f.bottom = f.h - g_app.chat_scroll.offset
	for q in g_sc.quads[:g_sc.qc] {
		if q.kind != 1 && q.kind != 25 || q.x < 300 || q.y > 630 || q.y < 60 do continue
		f.ink += q.a * q.w * q.h
	}
	return
}

@(test)
test_reply_comes_in_steadily :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	home := fmt.aprintf("%s/../build/test-homes/stream-steady-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/web", home))
	defer {
		wl_remove_tree(home)
		delete(home)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	g_sc.png = ""
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	os.set_env("HOME", home)
	defer test_home_restore(saved)
	app_init()
	g_app.ui_view.path = ""
	g_app.onboarding.active = false
	g_app.client.has_state = true
	peer := ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	defer {
		ac_disconnect(&g_app.client, peer)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.agent_count, g_app.active_agent = 0, -1
	}
	was := g_stream_mask_tested
	g_stream_mask_tested = true
	defer g_stream_mask_tested = was
	trace := os.get_env("DIRI_SS_TRACE", context.temp_allocator) != ""

	// A list's number takes its whole line at once, so its first word moves nothing.
	th := theme_build(.Neutral, true, false)
	high :: proc(s: string, th: ^Theme) -> f32 {return words_layout_or_draw_metal(nil, s, true, 0, 0, 600, size_metrics(.Default), th, false, "", "", 0, 0, true)}
	testing.expect_value(t, high("Two ways:\n\n1. Wait\n2. ", &th), high("Two ways:\n\n1. Wait\n2. Retry", &th))

	for past in ([?]int{0, 6}) {
		ss_push(peer, home, past, "")
		sc_settle(6)
		sync_app_from_daemon(&g_app)
		select_agent(&g_app, find_agent_idx_by_id(&g_app, "g-a"))
		sc_settle(40)
		g_cgo_motion = true // the pointer rests on the text the whole time
		defer g_cgo_motion = false
		sc_frame(Event{kind = .Mouse_Move, x = 600, y = 300})
		last := ss_frame()
		steps, backs, dips, blinks: int
		hov: f32
		at := 0
		reply := SS_REPLY
		for at < len(reply) {
			sp := strings.index_byte(reply[at:], ' ')
			at = sp < 0 ? len(reply) : at + sp + 1
			ss_push(peer, home, past, reply[:at])
			for i in 0 ..< 10 {
				f := ss_frame()
				if d := f.h - last.h; abs(d) > 0.01 {
					steps += 1
					if d < -0.5 do backs += 1
					if trace do fmt.eprintfln("past=%d at=%d +%d: height %+.1f bottom %.1f  ...%q", past, at, i, d, f.bottom, reply[max(0, at - 24):at])
				}
				if past == 0 && f.ink < last.ink * 0.97 {
					dips += 1
					if trace do fmt.eprintfln("past=%d at=%d +%d: ink %.0f -> %.0f  ...%q", past, at, i, last.ink, f.ink, reply[max(0, at - 24):at])
				}
				o := cgo_hover().opacity.value
				if o > 0.02 && hov <= 0.02 do blinks += 1
				hov = o
				last = f
			}
		}
		if trace do fmt.eprintfln("past=%d: %d steps, %d backwards, %d dips, %d blinks", past, steps, backs, dips, blinks)
		testing.expectf(t, backs == 0, "the end of the chat never goes back up (%d)", backs)
		testing.expectf(t, blinks <= 1, "the words under a resting pointer don't light again and again (%d)", blinks)
	}
}
