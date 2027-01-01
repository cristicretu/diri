package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A video in a reply, walked through in the real app_frame: play, drag, large and back, scroll away.
// `diri-odin --render-inline-video OUT FILE` does it with FILE playing, checks each step and writes the
// stills and the frames of the drag; with `FOLDER REPLY.md` it only shows that reply, of a session in
// FOLDER, and plays its first video. The test does the steps that need no picture: the system's player
// works only with the main thread, where tests don't run.

@(private = "file")
IT_W :: f32(1180)
@(private = "file")
IT_H :: f32(760)

@(private = "file")
g_it: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
	plays: bool,
	bad:   int,
}

@(private = "file")
it_check :: proc(ok: bool, format: string, args: ..any) -> bool {
	if !ok {
		g_it.bad += 1
		fmt.eprintf("inline video: not so: ")
		fmt.eprintfln(format, ..args)
	}
	return ok
}

@(private = "file")
it_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), IT_W, IT_H, 1.0 / 60, g_it.quads, g_it.qcap, &g_it.qc, &g_it.bg, &dark, &ime)
}

@(private = "file")
it_run :: proc(ms: int) {
	for _ in 0 ..< ms / 8 {
		it_frame()
		it_wait(8)
	}
}

@(private = "file")
it_shot :: proc(name: string) {
	if len(g_it.png) == 0 do return
	bg := g_it.bg
	bg[3] = 1
	_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/%s.png", g_it.png, name), context.temp_allocator), g_it.qc, IT_W, IT_H, &bg[0])
}

@(private = "file")
it_click :: proc(x, y: f32) {
	it_frame({Event{kind = .Mouse_Move, x = x, y = y}, Event{kind = .Mouse_Down, x = x, y = y}})
	it_frame({Event{kind = .Mouse_Up, x = x, y = y}})
}

@(private = "file")
it_mid :: proc(r: Rect) -> (x, y: f32) {return r.x + r.w * 0.5, r.y + r.h * 0.5}

@(private = "file")
it_wait :: proc(ms: int) {if g_it.plays do diri_os_headless_run_loop(f64(ms) / 1000)}

// Frames of the video on screen: how many quads show the player's picture.
@(private = "file")
it_live :: proc() -> (n: int) {
	for q in g_it.quads[:g_it.qc] do if q.kind == 12 do n += 1
	return
}

@(private = "file")
it_showing :: proc() -> bool {return !g_it.plays || it_live() == 1}

// HOME is a scratch folder by now.
@(private = "file")
it_walk :: proc(home, video: string, reply := "") {
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/shots", home))
	bytes, read_err := os.read_entire_file_from_path(len(reply) > 0 ? reply : video, context.temp_allocator)
	if !it_check(read_err == nil, "%s is there", video) do return
	if len(reply) == 0 {
		_ = os.write_entire_file(fmt.tprintf("%s/shots/checkout demo.mp4", home), bytes) // a space, and named from the session's folder
		icon, _ := os.read_entire_file_from_path(#directory + "/../assets/icon.png", context.temp_allocator)
		_ = os.write_entire_file(fmt.tprintf("%s/shots/after.png", home), icon)
	}

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-vid"},"groups":[{"name":"site","path":`)
	json_write_str(&b, home)
	strings.write_string(&b, `}],"threads":[{"id":"t-vid","group_idx":0,"title":`)
	json_write_str(&b, len(reply) > 0 ? "Before and after" : "Checkout demo")
	strings.write_string(&b, `,"cwd":`)
	json_write_str(&b, len(reply) > 0 ? video : home)
	fmt.sbprintf(&b, `,"model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, diri_now_unix())
	strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"Show me how it looks now","steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":`)
	json_write_str(&b, len(reply) > 0 ? string(bytes) : "The address step now saves as you type. Here it is start to finish:\n\n![Checkout demo](shots/checkout demo.mp4)\n\nThe pause in the middle is the test card being declined, then retried.\n\n![The new icon](shots/after.png)")
	strings.write_string(&b, `,"steps":[]}`)
	for i in 0 ..< (len(reply) > 0 ? 0 : 12) do fmt.sbprintf(&b, `,{{"from_user":%v,"model_id":"claude-opus-5-5","text":"%s","steps":[]}}`, i % 2 == 0, i % 2 == 0 ? "And on a phone?" : "It stacks into one column under 480 points, with the total kept in view while the form scrolls under it.")
	strings.write_string(&b, `]}]}`)
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	_ = os.write_entire_file(path, transmute([]u8)strings.to_string(b))
	app_init()
	if !it_check(store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-vid" do select_agent(&g_app, ai)
	if !it_check(diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_it.quads = diri_os_headless_quad_buf(&g_it.qcap)
	for _ in 0 ..< 30 do it_frame()
	for _ in 0 ..< 20 do it_frame({Event{kind = .Scroll, x = 700, y = 300, dy = 200}})
	it_run(100)
	if len(reply) > 0 {
		it_run(3000) // web ones arrive
		it_shot("reply")
		for i in 0 ..< 6 { // a GIF moves
			it_run(200)
			it_shot(fmt.tprintf("reply-%d", i))
		}
		if g_ivid.seen_n > 0 {
			it_click(it_mid(g_ivid.seen[0].r))
			it_run(2500)
			it_shot("reply-playing")
		}
		return
	}

	// Its first frame, not a player.
	if !it_check(g_ivid.seen_n == 1, "it is drawn") do return
	_ = it_check(!g_ivid.open && it_live() == 0, "nothing plays by itself")
	it_shot("1-still")
	r := g_ivid.seen[0].r
	x, y := it_mid(r)
	when ODIN_OS == .Darwin {
		it_frame({Event{kind = .Mouse_Down, x = x, y = y}})
		_ = it_check(!g_ivid.open, "the press waits for release")
		file := diri_media_drag_path(x, y + 5)
		_ = it_check(file != nil && strings.has_suffix(string(file), "/shots/checkout demo.mp4"), "the poster drags its video")
		it_frame({Event{kind = .Mouse_Up, x = x, y = y}})
		_ = it_check(!g_ivid.open && !zoom_is_open(), "a drag doesn't play the video")
	}

	// A click plays it, in the same place.
	it_click(x, y)
	it_run(900)
	if !it_check(g_ivid.open && g_ivid.playing && it_showing(), "a click plays it") do return
	_ = it_check(g_ivid.seen[0].r == r, "in the same place")
	_ = it_check(g_ivid.time_ms > 200 || !g_it.plays, "it moves on (%v ms)", g_ivid.time_ms)
	_ = it_check(g_ivid.dur_ms > 1000, "it knows its length (%v ms)", g_ivid.dur_ms)
	it_shot("2-playing")

	// A drag along the timeline shows frames on the way, and it goes on playing from where that ends.
	tr := g_ivid.bar.track
	if !it_check(tr.w > 40, "the bar is there") do return
	ty := tr.y + 2
	it_frame({Event{kind = .Mouse_Move, x = tr.x + 4, y = ty}, Event{kind = .Mouse_Down, x = tr.x + 4, y = ty}})
	_ = it_check(g_ivid.scrubbing, "the timeline takes the press")
	shown := 0
	for i in 0 ..< 45 {
		it_frame({Event{kind = .Mouse_Move, x = tr.x + tr.w * f32(i) / 60, y = ty}})
		it_wait(16)
		if ivid_test_new_frame() do shown += 1
		if len(g_it.png) > 0 && i % 3 == 0 do it_shot(fmt.tprintf("drag-%02d", i / 3))
	}
	_ = it_check(shown >= 8 || !g_it.plays, "frames show during the drag, not only at its end (%d)", shown)
	want := g_ivid.dur_ms * 44 / 60
	_ = it_check(abs(g_ivid.time_ms - want) < 60, "it is where the pointer is (%v, not %v)", g_ivid.time_ms, want)
	it_shot("3-scrubbing")
	it_frame({Event{kind = .Mouse_Up, x = tr.x + tr.w * 44 / 60, y = ty}})
	it_run(400)
	_ = it_check(g_ivid.playing && g_ivid.time_ms > want - 60 && g_ivid.time_ms < want + 1500, "it goes on from there (%v)", g_ivid.time_ms)

	// Large: the same player goes along, and comes back to the reply, paused at the same moment.
	bx, by := it_mid(g_ivid.bar.expand)
	before := g_ivid.time_ms
	it_click(bx, by)
	it_run(500)
	_ = it_check(zoom_is_open() && g_zoom.vid_opened && g_ivid.lent, "it opens large")
	_ = it_check(g_zoom.vid_time_ms >= before - 60, "without starting over (%v, was %v)", g_zoom.vid_time_ms, before)
	_ = it_check(it_showing(), "its picture is on screen")
	it_shot("4-large")
	when ODIN_OS == .Darwin {
		vx, vy := it_mid(g_zoom.vid_rect)
		it_frame({Event{kind = .Mouse_Down, x = vx, y = vy}})
		large_file := diri_media_drag_path(vx - 5, vy)
		_ = it_check(large_file != nil && strings.has_suffix(string(large_file), "/shots/checkout demo.mp4"), "the large view drags the same video")
	} else {
		it_frame({Event{kind = .Key_Down, key = .Escape}})
	}
	for _ in 0 ..< 200 do if g_zoom.active {
		it_frame()
		_ = it_check(it_showing(), "its picture is on screen") // no flash of the first frame as it lands
	}
	it_run(60)
	_ = it_check(!g_zoom.active && g_ivid.open && !g_ivid.lent && !g_ivid.playing, "and comes back paused")
	it_shot("5-back")

	// A right click has the file's menu, also with a space in its name.
	x, y = it_mid(g_ivid.seen[0].r)
	it_frame({Event{kind = .Mouse_Move, x = x, y = y}, Event{kind = .Right_Mouse_Down, x = x, y = y}})
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	_ = it_check(g_app.ctx_menu.target_kind == .File_Link && build_ctx_menu_items(&g_app, &items) == 3 && strings.has_suffix(string(g_ctx_file.url[:g_ctx_file.url_len]), "/shots/checkout demo.mp4"), "a right click has the file's menu (%v)", g_app.ctx_menu.target_kind)
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	it_run(100)

	// Large, and on to the chat's picture: the video stops, and goes on from there when played again.
	it_click(it_mid(g_ivid.bar.expand))
	it_run(300)
	if !it_check(zoom_is_open() && len(g_zoom.list) == 2, "‹ and › go through the video and the picture (%d)", len(g_zoom.list)) do return
	it_shot("5b-large-again")
	left := g_zoom.vid_time_ms
	it_click(it_mid(g_zoom.next_r))
	it_run(300)
	_ = it_check(strings.has_suffix(g_zoom.path, "/shots/after.png") && !g_zoom.is_video, "› shows the picture (%s)", g_zoom.path)
	_ = it_check(!g_ivid.open && !g_zoom.vid_opened && it_live() == 0, "and the video has stopped")
	it_shot("5c-next")
	it_frame({Event{kind = .Key_Down, key = .Escape}})
	for _ in 0 ..< 200 do if g_zoom.active do it_frame()
	it_run(60)
	_ = it_check(!g_zoom.active && !g_ivid.open && it_live() == 0, "back in the chat nothing plays")
	it_click(it_mid(g_ivid.seen[0].r))
	it_run(300)
	_ = it_check(g_ivid.open && g_ivid.time_ms >= left - 60, "it goes on from where it was large (%v, was %v)", g_ivid.time_ms, left)

	// Out of view the player is closed; the video goes on from the same place when played again.
	at := g_ivid.time_ms
	for _ in 0 ..< 30 do it_frame({Event{kind = .Scroll, x = 700, y = 300, dy = -200}})
	_ = it_check(!g_ivid.open && it_live() == 0, "scrolled away, it stops")
	for _ in 0 ..< 30 do it_frame({Event{kind = .Scroll, x = 700, y = 300, dy = 200}})
	it_run(60)
	if !it_check(g_ivid.seen_n == 1, "it is drawn") do return
	it_click(it_mid(g_ivid.seen[0].r))
	it_run(300)
	_ = it_check(g_ivid.open && g_ivid.time_ms >= at - 60, "it starts again where it was (%v, was %v)", g_ivid.time_ms, at)
	it_shot("6-again")

	toggle_dark_mode(&g_app)
	it_run(120)
	it_shot("7-light")
	toggle_dark_mode(&g_app)
}

inline_video_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !path_abs(out) || len(args) < 2 {
		fmt.eprintln("render-inline-video: give an absolute OUT and a video")
		return 2
	}
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	g_welcome_headless = true
	g_it.png, g_it.plays = out, true
	it_walk(home, args[1], len(args) > 2 ? args[2] : "")
	fmt.println(g_it.bad == 0 ? "all as it should be" : "see above")
	return min(g_it.bad, 1)
}

@(test)
test_inline_video_walk :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows { // there a video is a link that opens it in the system's player
		when ODIN_OS == .Linux do if !diri_os_video_plays() do return // and on Linux without ffmpeg
		sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		context.allocator = runtime.default_allocator()
		saved := test_home_save()
		defer test_home_restore(saved)
		home := fmt.aprintf("%s/../build/test-homes/inline-video-%d", #directory, os.get_pid())
		wl_remove_tree(home)
		_ = os.make_directory_all(home)
		defer {wl_remove_tree(home); delete(home)}
		diri_os_wake_owner_only(true)
		os.set_env("HOME", home)
		g_it = {}
		it_walk(home, #directory + "/testdata/media/count.mp4")
		testing.expect_value(t, g_it.bad, 0)
		ivid_stop()
		if g_zoom.active do zoom_close()
		for _ in 0 ..< 120 do if g_zoom.active do it_frame()
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
}
