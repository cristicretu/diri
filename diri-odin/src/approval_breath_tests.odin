package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The breath (approval_breath.odin) through the real app_frame (headless Metal), on made-up chats
// whose agents wait for approvals, answered over a socketpair as the daemon would see it.
//   DIRI_BREATH_PNG=<dir>   also writes the frames (stills, one breath, an answer)
//   DIRI_BREATH_TIME=1      also prints GPU ms per frame and wakeups per second, at 1728 x 1117 @2x

@(private = "file")
Bt :: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	png:   string,
	// Live frames: how long after the timed wake they asked for each one came (bt_live_frame).
	due:      time.Tick,
	has_due:  bool,
	late_n:   int,
	late_sum: f64,
	late_max: f64,
	ask_n:    int, // and the latest wake a frame asked for, in ms after it ended (the breath's;
	ask_max:  f64, // anything else only asks for an earlier one)
}

@(private = "file")
g_bt: Bt

@(private = "file")
bt_frame :: proc(events: ..Event) -> bool {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	return app_frame(raw_data(events), i32(len(events)), g_bt.w, g_bt.h, 1.0 / 60, g_bt.quads, g_bt.qcap, &g_bt.qc, &g_bt.bg, &dark, &ime)
}

@(private = "file")
bt_settle :: proc(n := 20) {for _ in 0 ..< n do _ = bt_frame()}

@(private = "file")
bt_shot :: proc(name: string) {
	if len(g_bt.png) == 0 do return
	bg := g_bt.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", g_bt.png, name), context.temp_allocator)
	_ = diri_os_headless_render_png(cp, g_bt.qc, g_bt.w, g_bt.h, &bg[0])
}

// Breath quads in the last frame.
@(private = "file")
bt_lit :: proc() -> (n: int) {
	for q in g_bt.quads[:g_bt.qc] do if q.kind == BREATH_KIND do n += 1
	return
}

@(private = "file")
BT_TITLES := [6]string{"Fix the login race", "Retry on 429", "Cache the font atlas", "Drop old migrations", "Profile cold start", "Trim the bundle"}

@(private = "file")
bt_approval :: proc(n: int, tool, title, detail, rule: string) -> string {
	return fmt.tprintf(`{{"id":"ap-b%d","tool":"%s","title":"%s","detail":"%s","rule":"%s","msg_idx":1,"at":1}}`, n, tool, title, detail, rule)
}

// The daemon's state: chats a..f, a open. `waiting` = which of them have an approval queued; d runs.
@(private = "file")
bt_push :: proc(peer: i32, home: string, waiting: []bool, a_approvals := "") {
	b := strings.builder_make(context.temp_allocator)
	now := diri_now_unix()
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[`, home)
	for title, i in BT_TITLES {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"s-%c","group_idx":0,"title":"%s","cwd":"%s/parser","model_id":"claude-opus-5-5","last_provider":"claude","running":%v,"updated_at":%d,"messages":[{{"from_user":true,"text":"Run the tests and fix what fails"}},{{"text":"The suite needs to run first."}}]`, rune('a' + i), title, home, i == 3 || (i < len(waiting) && waiting[i]), now - i64(i) * 600)
		if i == 0 && len(a_approvals) > 0 {
			fmt.sbprintf(&b, `,"tool_approvals":[%s]`, a_approvals)
		} else if i < len(waiting) && waiting[i] {
			fmt.sbprintf(&b, `,"tool_approvals":[%s]`, bt_approval(100 + i, "Bash", "Run a command", "npm test", "Always allow npm test"))
		}
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}}\n")
	s := strings.to_string(b)
	// Applied as the client's socket reader would; the socket only carries the app's answers.
	_ = peer
	_ = daemon_client_apply_line(&g_app.client, strings.trim_right(s, "\n"))
	bt_settle(4)
}

@(private = "file")
BT_A1 :: `{"id":"ap-b1","tool":"Bash","title":"Run a command","detail":"rm -rf build && ./build.sh --release","reason":"Clears the stale build before packaging","rule":"Always allow ./build.sh …","msg_idx":1,"at":1}`
// BT_A1 under another id (an answered id stays hidden until the daemon drops it).
@(private = "file")
bt_a1 :: proc(n: int) -> string {
	out, _ := strings.replace_all(BT_A1, `"ap-b1"`, fmt.tprintf(`"ap-b1%d"`, n), context.temp_allocator)
	return out
}

@(private = "file")
BT_A2 :: `{"id":"ap-b2","tool":"Edit","title":"Edit src/login.ts","detail":"+12 −3","msg_idx":1,"at":1}`

@(private = "file")
bt_setup :: proc(t: ^testing.T, home: string, dark := true) -> bool {
	store_state_destroy(&g_app.client.state)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":%v,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"s-a"}},"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[]}}`, dark, home)
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return false
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return false
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	g_app.dark_mode = dark
	g_breath = {}
	g_perm_ui.sent_len = 0 // other tests answer cards too
	return true
}

@(private = "file")
bt_type :: proc(s: string) {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	_ = bt_frame(ev)
}

// The clock stands still; `t` seconds into the breath.
@(private = "file")
bt_at :: proc(t: f32) {
	g_breath.held = true
	g_breath.t = t
	for &k in g_breath.keys[:g_breath.key_n] do k.since = -10 // long since faded in
	_ = bt_frame()
}

@(test)
test_breath_level_curve :: proc(t: ^testing.T) {
	testing.expect(t, abs(breath_level(0) - 0.6) < 1e-4, "starts at its low point")
	testing.expect(t, abs(breath_level(BREATH_PERIOD * 0.5) - 1) < 1e-4, "full at half a breath")
	testing.expect(t, abs(breath_level(BREATH_PERIOD * 3.25) - breath_level(BREATH_PERIOD * 0.25)) < 1e-4, "periodic")
	lo, hi: f32 = 2, -1
	for i in 0 ..< 200 {
		v := breath_level(f32(i) * 0.05)
		lo, hi = min(lo, v), max(hi, v)
	}
	testing.expect(t, lo >= 0.6 - 1e-4 && hi <= 1 + 1e-4, "low amplitude: never dark, never past full")
}

@(test)
test_breath_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/breath-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/parser", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_BREATH_PNG", context.allocator)
	g_bt.png = has_png ? png : ""
	defer if has_png do delete(png)
	_, timing := os.lookup_env("DIRI_BREATH_TIME", context.temp_allocator)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		ac_disconnect(&g_app.client, peer)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.dark_mode = true
		field_clear(&g_app.composer_field)
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_breath = {}
		g_marks_still, g_marks_still_fixed = false, false
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_bt.quads = diri_os_headless_quad_buf(&g_bt.qcap)
	g_bt.w, g_bt.h = 1280, 800
	if !bt_setup(t, home) do return
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	none := []bool{false, false, false, false, false, false}
	bt_push(peer, home, none)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	bt_settle()
	if !testing.expect_value(t, app_active_thread_id(&g_app), "s-a") do return
	_ = ac_drain(peer)

	// Nothing waits: nothing breathes, a working agent included.
	bt_settle(3)
	testing.expect_value(t, bt_lit(), 0)
	testing.expect_value(t, g_breath.key_n, 0)

	// Four agents wait, the open chat's among them: each row breathes. The approval card above the
	// composer has no light of its own.
	four := []bool{true, true, true, false, true, false}
	bt_push(peer, home, four, BT_A1)
	testing.expect_value(t, g_breath.key_n, 4)
	bt_at(1)
	testing.expect_value(t, bt_lit(), 4)
	testing.expect(t, g_perm_ui.card_hit.card_r.w > 0, "the card is up")
	for q in g_bt.quads[:g_bt.qc] {
		if q.kind != BREATH_KIND do continue
		testing.expect(t, q.x + q.w <= g_app.sidebar_width + 40, "every light is in the sidebar")
	}
	g_breath.held = false

	if len(g_bt.png) > 0 do bt_shots(peer, home, four)

	// Answering in the chat: the row's light settles out, the other rows keep breathing.
	bt_push(peer, home, four, BT_A2)
	bt_at(1)
	_ = ac_drain(peer)
	bt_type("1")
	testing.expect(t, strings.contains(ac_drain(peer), `"op":"approval_decide","thread_id":"s-a","id":"ap-b2","decision":"allow"`), "1 allows")
	three := []bool{false, true, true, false, true, false}
	bt_push(peer, home, three) // the daemon takes the request off
	testing.expect_value(t, g_breath.settle_n, 1)
	testing.expect_value(t, bt_lit(), 4) // three breathing + one settling
	for _ in 0 ..< 60 {
		if g_breath.settle_n > 0 do g_breath.settle[0].t += 1.0 / 60
		_ = bt_frame()
	}
	testing.expect_value(t, g_breath.settle_n, 0)
	testing.expect_value(t, bt_lit(), 3)
	g_breath.held = false

	// The window can go: with nothing waiting nothing is drawn and the clock rests.
	bt_push(peer, home, none)
	testing.expect_value(t, g_breath.settle_n, 3) // each settles out
	for &e in g_breath.settle[:g_breath.settle_n] do e.t = BREATH_SETTLE
	bt_settle(3)
	testing.expect_value(t, g_breath.settle_n, 0)
	testing.expect_value(t, bt_lit(), 0)
	testing.expect_value(t, g_breath.t, f32(0))

	// Reduce Motion: the edge is lit and still; the clock doesn't move and no timed wake is asked for.
	g_marks_still = true
	bt_push(peer, home, three)
	testing.expect_value(t, bt_lit(), 3)
	t0 := g_breath.t
	bt_settle(10)
	testing.expect_value(t, g_breath.t, t0)
	still := bt_probe(&peer, 0.3, 1.0)
	testing.expectf(t, still.by_trigger[.Timer] <= 2, "Reduce Motion: no breath wakes (got %d)", still.by_trigger[.Timer])
	bt_push(peer, home, none) // Reduce Motion: the light just goes
	testing.expect_value(t, g_breath.settle_n, 0)
	g_marks_still = false

	// Wakes: one timed frame every 1/15 s while something waits, none otherwise; a covered window none.
	if timing do bt_time(t, &peer, home)
	bt_push(peer, home, three)
	bt_settle(40) // past any settling
	// The app asks for the next wake 1/15 s after each frame ends: that is what is checked exactly.
	// The frames then come that long plus the frame's own time plus however late the test thread
	// wakes for it: about 15 a second here, but CI runners wake it 30-80 ms late (measured), so
	// expect the rate the measured lateness allows.
	g_bt.has_due, g_bt.late_n, g_bt.late_sum, g_bt.late_max, g_bt.ask_n, g_bt.ask_max = false, 0, 0, 0, 0, 0
	probe := bt_probe(&peer, 0.3, 1.0)
	timed := f64(probe.by_trigger[.Timer])
	testing.expectf(t, g_bt.ask_n > 0 && abs(g_bt.ask_max - 1000.0 / BREATH_FPS) < 2, "each frame asks for the next 1/15 s later (asked %.1f ms)", g_bt.ask_max)
	frame_s := probe.frame_ms / 1000 / f64(max(probe.frames, 1))
	late_s := g_bt.late_sum / 1000 / f64(max(g_bt.late_n, 1))
	allowed := probe.secs / (1.0 / BREATH_FPS + frame_s + late_s)
	testing.expectf(t, timed >= min(10, allowed * 0.7) && timed <= 17, "about 15 timed frames a second while waiting (got %v; frames take %.1f ms and come %.1f ms late, at most %.1f, which allows %.1f)", timed, frame_s * 1000, late_s * 1000, g_bt.late_max, allowed)
	g_bt.has_due = false
	testing.expectf(t, probe.by_trigger[.Anim] == 0, "no animation frames (got %d)", probe.by_trigger[.Anim])
	// A minute on, it holds at its brightest and the window is left alone, until another one waits.
	g_breath.t = (BREATH_REST_S / BREATH_PERIOD + 2) * BREATH_PERIOD
	for breath_level(g_breath.t) < 0.98 do g_breath.t += 0.1
	rest := bt_probe(&peer, 1.0, 1.0)
	testing.expectf(t, rest.by_trigger[.Timer] <= 2, "a long wait: the light rests (got %d frames)", rest.by_trigger[.Timer])
	testing.expect(t, breath_level(g_breath.t) > 0.98, "at its brightest")
	testing.expect_value(t, bt_lit(), 3)
	bt_push(peer, home, four)
	more := bt_probe(&peer, 0.3, 1.0)
	testing.expectf(t, more.by_trigger[.Timer] >= 5, "another one waits: it breathes again (got %d)", more.by_trigger[.Timer])
	bt_push(peer, home, three)
	bt_settle(40)
	hidden := bt_probe(&peer, 0.2, 1.0, true)
	testing.expectf(t, hidden.frames == 0, "a covered window draws nothing (got %d)", hidden.frames)
	bt_push(peer, home, none)
	quiet := bt_probe(&peer, 0.3, 1.0)
	testing.expectf(t, quiet.by_trigger[.Timer] <= 2, "nothing waits: no breath wakes (got %d)", quiet.by_trigger[.Timer])
}

// A live-mode probe (idle_probe.odin): frames and wakes as a window would get them.
@(private = "file")
bt_probe :: proc(peer: ^i32, settle, measure: f64, occluded := false) -> Idle_Probe {
	_ = peer
	return idle_probe_run(bt_live_frame, settle, measure, occluded = occluded)
}

@(private = "file")
bt_live_frame :: proc(dt: f32) -> (ms: f64, wants_more: bool) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	t0 := time.tick_now()
	if g_bt.has_due {
		late := time.duration_milliseconds(time.tick_diff(g_bt.due, t0))
		g_bt.late_n += 1
		g_bt.late_sum += late
		g_bt.late_max = max(g_bt.late_max, late)
	}
	more := app_frame(nil, 0, g_bt.w, g_bt.h, dt, g_bt.quads, g_bt.qcap, &g_bt.qc, &g_bt.bg, &dark, &ime)
	frame_ms := time.duration_milliseconds(time.tick_since(t0))
	tm := diri_os_headless_timer_in_ms()
	g_bt.has_due = tm >= 0
	if g_bt.has_due {
		g_bt.due = time.tick_add(time.tick_now(), time.Duration(tm * f64(time.Millisecond)))
		g_bt.ask_n += 1
		g_bt.ask_max = max(g_bt.ask_max, tm)
	}
	return frame_ms, more
}

// ── Pictures for the PR ──────────────────────────────────────────────────────

@(private = "file")
bt_shots :: proc(peer: i32, home: string, four: []bool) {
	// Before: the same frame with the breath left out.
	bt_at(BREATH_PERIOD * 0.5)
	k := i32(0)
	for i in 0 ..< g_bt.qc {
		if g_bt.quads[i].kind == BREATH_KIND do continue
		g_bt.quads[k] = g_bt.quads[i]
		k += 1
	}
	g_bt.qc = k
	bt_shot("before")
	bt_at(BREATH_PERIOD * 0.5)
	bt_shot("after")
	bt_at(0)
	bt_shot("after-low")
	// One breath, as the app draws it: 15 frames a second.
	wl_mkdir_all(fmt.tprintf("%s/cycle", g_bt.png))
	for i in 0 ..< int(BREATH_PERIOD * BREATH_FPS) {
		bt_at(f32(i) / BREATH_FPS)
		bt_shot(fmt.tprintf("cycle/%04d", i))
	}
	// Answering the open chat's approval by keyboard, at 60 frames a second: its row settles out.
	wl_mkdir_all(fmt.tprintf("%s/settle", g_bt.png))
	t0 := BREATH_PERIOD * 0.45
	for i in 0 ..< 10 {
		bt_at(t0 + f32(i) / 60)
		bt_shot(fmt.tprintf("settle/%04d", i))
	}
	_ = ac_drain(peer)
	bt_type("1")
	bt_push(peer, home, {false, true, true, false, true, false}) // the daemon takes the request off
	for i in 0 ..< 44 {
		if g_breath.settle_n > 0 do g_breath.settle[0].t = f32(i) / 60
		g_breath.t = t0 + f32(i + 10) / 60
		_ = bt_frame()
		bt_shot(fmt.tprintf("settle/%04d", i + 10))
	}
	// Light theme, four waiting again.
	bt_push(peer, home, four, bt_a1(4))
	g_app.dark_mode = false
	bt_settle(6)
	bt_at(BREATH_PERIOD * 0.5)
	bt_shot("light")
	g_app.dark_mode = true
	bt_settle(6)
	g_breath.held = false
}

// ── Cost ─────────────────────────────────────────────────────────────────────

@(private = "file")
bt_median :: proc(v: []f64) -> f64 {
	slice.sort(v)
	return v[len(v) / 2]
}

// GPU ms of the frame as drawn, and of the breath's quads alone (the rest of the frame left out).
@(private = "file")
bt_gpu :: proc() -> (frame, alone: f64) {
	whole, own: [120]f64
	for i in 0 ..< 120 {
		_ = bt_frame()
		whole[i] = diri_os_headless_frame_gpu_ms(g_bt.qc, g_bt.w, g_bt.h, &g_bt.bg)
		k := i32(0)
		for j in 0 ..< g_bt.qc {
			if g_bt.quads[j].kind != BREATH_KIND do continue
			g_bt.quads[k] = g_bt.quads[j]
			k += 1
		}
		own[i] = diri_os_headless_frame_gpu_ms(k, g_bt.w, g_bt.h, &g_bt.bg)
		time.sleep(4 * time.Millisecond)
	}
	empty: [120]f64
	for i in 0 ..< 120 do empty[i] = diri_os_headless_frame_gpu_ms(0, g_bt.w, g_bt.h, &g_bt.bg)
	return bt_median(whole[:]), max(bt_median(own[:]) - bt_median(empty[:]), 0)
}

@(private = "file")
bt_time :: proc(t: ^testing.T, peer: ^i32, home: string) {
	w, h := g_bt.w, g_bt.h
	g_bt.w, g_bt.h = 1728, 1117
	defer g_bt.w, g_bt.h = w, h
	cases := []struct {
		name:     string,
		waiting:  []bool,
		approval: int, // its id; 0 = none
	}{
		{"nothing waiting", {false, false, false, false, false, false}, 0},
		{"one row waiting", {false, true, false, false, false, false}, 0},
		{"three rows waiting", {false, true, true, false, true, false}, 0},
	}
	g_breath.held = false
	for c in cases {
		bt_push(peer^, home, c.waiting, c.approval > 0 ? bt_a1(c.approval) : "") // temp strings die with the frame
		bt_settle(30)
		frame, alone := bt_gpu()
		p := bt_probe(peer, 0.5, 3.0)
		fmt.printf("breath %-30s lit %d  GPU frame %.3f ms  breath alone %.3f ms  frames/s %.1f (timer %.1f)  main-thread CPU %.2f%%  frame ms/s %.1f  idle wakeups/s %.1f\n",
			c.name, bt_lit(), frame, alone, f64(p.frames) / p.secs, f64(p.by_trigger[.Timer]) / p.secs, p.thread_cpu_ms / (p.secs * 10), p.frame_ms / p.secs, f64(p.idle_wakeups) / p.secs)
	}
	hidden := bt_probe(peer, 0.3, 2.0, true)
	fmt.printf("breath %-30s frames/s %.1f\n", "three waiting, window covered", f64(hidden.frames) / hidden.secs)
}
