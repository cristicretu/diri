#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

foreign import big_quads_test_lib { PLATFORM_LIB }
@(private = "file", default_calling_convention = "c")
foreign big_quads_test_lib {
	diri_os_headless_quad_acquire :: proc(out_quads: ^[^]Quad, out_cap: ^i32) -> i32 ---
	diri_os_headless_submit_async :: proc(slot, quad_count: i32, logical_w, logical_h: f32, bg: ^f32) -> rawptr ---
	diri_os_headless_async_finish :: proc(handle: rawptr, out_bgra: [^]u8, out_cap_bytes: i32, out_w, out_h: ^i32, png_path: cstring) -> bool ---
	diri_os_headless_big_quads    :: proc(on: bool) ---
	diri_os_headless_big_count    :: proc() -> i32 ---
	diri_os_films_test_render     :: proc(at: f64, out_bgra: [^]u8, w, h: i32) -> bool ---
	diri_os_films_builds          :: proc() -> i32 ---
	diri_os_films_test_age        :: proc(seconds: f64) ---
}

@(private = "file")
Px_Diff :: struct {worst, off, far: int} // the largest difference of one channel, how many pixels differ at all, and by more than one step

// Renders `quads` and hands back the pixels, BGRA. Also used by chat_skin_tests.odin.
bq_render :: proc(quads: []Quad, w, h: f32, bg: ^[4]f32, out: []u8, big: bool, png: cstring = nil) -> (pw, ph: i32, ok: bool) {
	diri_os_headless_big_quads(big)
	defer diri_os_headless_big_quads(true)
	buf: [^]Quad
	cap: i32
	slot := diri_os_headless_quad_acquire(&buf, &cap)
	if slot < 0 do return
	copy(buf[:cap], quads)
	hd := diri_os_headless_submit_async(slot, i32(len(quads)), w, h, raw_data(bg[:]))
	if hd == nil do return
	ok = diri_os_headless_async_finish(hd, raw_data(out), i32(len(out)), &pw, &ph, png)
	return
}

@(private = "file")
bq_diff :: proc(a, b: []u8) -> (d: Px_Diff) {
	for i := 0; i + 3 < len(a); i += 4 {
		m := 0
		for c in 0 ..< 4 do m = max(m, abs(int(a[i + c]) - int(b[i + c])))
		d.worst = max(d.worst, m)
		if m > 0 do d.off += 1
		if m > 1 do d.far += 1
	}
	return
}

@(private = "file")
Bq_Home :: struct {home: string, skin: Skin_Id}

@(private = "file")
bq_begin :: proc(t: ^testing.T, name: string) -> (s: Bq_Home, ok: bool) {
	s.home = fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	s.skin = g_app.skin
	wl_remove_tree(s.home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", s.home))
	os.set_env("HOME", s.home)
	return s, testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
}

@(private = "file")
bq_end :: proc(s: Bq_Home) {
	diri_os_headless_init(2.0, 1.0)
	g_app.skin = s.skin
	themes_bump()
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.agent_count, g_app.group_count, g_app.active_agent = 0, 0, -1
	chat_height_cache_destroy(&g_app.chat_h_cache)
	g_app.chat_h_cache = {}
	wl_remove_tree(s.home)
	delete(s.home)
}

@(private = "file")
bq_show :: proc(view: string) {
	if view == "home" {
		g_app.active_agent = -1
		app_set_active_thread_id(&g_app, "")
		return
	}
	select_agent(&g_app, find_agent_idx_by_id(&g_app, view == "chat" ? "t-long" : "t-stream"))
}

// Every skin, drawn whole and drawn only where it shows: the same picture.
@(test)
test_big_quads_leave_every_pixel_as_it_was :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	g_marks_still, g_marks_still_fixed = true, true
	defer g_marks_still, g_marks_still_fixed = false, false
	saved := test_home_save()
	defer test_home_restore(saved)
	s, ok := bq_begin(t, "big-quads")
	defer bq_end(s)
	if !ok do return

	W :: f32(1000)
	hot_open(12, 3, 24, W)
	plain := make([]u8, 4000 * 3000 * 4)
	cut := make([]u8, len(plain))
	defer {delete(plain); delete(cut)}
	planned := 0
	for zoom in ([]f32{1.0, 1.3}) {
		if !testing.expect(t, diri_os_headless_init(2.0, zoom), "Metal headless") do return
		for id in SKIN_BUILTIN_ORDER {
			g_app.skin = id
			themes_bump()
			for view in ([]string{"chat", "home", "working"}) {
				bq_show(view)
				hot_settle(W, 120)
				f := hot_frame(W)
				cap: i32
				quads := diri_os_headless_quad_buf(&cap)
				mine := make([]Quad, f.quads)
				defer delete(mine)
				copy(mine, quads[:f.quads])
				bg := theme_current(&g_app).surfaces[0]
				pw, ph, a_ok := bq_render(mine, W, HOT_H, &bg, plain, false)
				_, _, b_ok := bq_render(mine, W, HOT_H, &bg, cut, true)
				planned += int(diri_os_headless_big_count())
				if !testing.expect(t, a_ok && b_ok, "rendered") do continue
				n := int(pw * ph) * 4
				d := bq_diff(plain[:n], cut[:n])
				// The same sums on slightly different corners: a rounding step here and there. Where a
				// Blades fold lies exactly on a pixel's middle, that rounding picks its side: a pixel or two.
				testing.expectf(t, d.far <= 4 && d.off * 200 <= n / 4, "%v %s at %v: %d pixels differ, %d of them by up to %d of 255", id, view, zoom, d.off, d.far, d.worst)
			}
		}
	}
	testing.expect(t, planned > 0, "large quads were found")
}

// Quads the app does not happen to draw: rounded, bordered, see-through, clipped, stacked every which way.
@(test)
test_big_quads_hold_for_any_stack :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	W, H :: f32(500), f32(400)
	plain := make([]u8, int(W * H) * 16)
	cut := make([]u8, len(plain))
	defer {delete(plain); delete(cut)}
	seed := u32(7)
	rnd :: proc(seed: ^u32, lo, hi: f32) -> f32 {
		seed^ = seed^ * 1664525 + 1013904223
		return lo + (hi - lo) * f32(seed^ >> 8) / f32(1 << 24)
	}
	kinds := [?][2]f32{{0, 0}, {0, 0}, {0, 0}, {2, 0}, {33, 0}, {33, 1}, {33, 20}, {33, 21}, {33, 8}, {34, 1}, {36, 0}, {37, 0}, {37, 4}}
	for round in 0 ..< 160 {
		quads: [70]Quad
		n := 4 + int(rnd(&seed, 0, 12))
		if round % 20 == 19 do n = 70 // more than a plan holds
		for &q in quads[:n] {
			k := kinds[min(len(kinds) - 1, int(rnd(&seed, 0, len(kinds))))]
			q = Quad{x = rnd(&seed, -200, 300), y = rnd(&seed, -200, 250), w = rnd(&seed, 40, 700), h = rnd(&seed, 40, 600), kind = k[0], u0 = k[1], u1 = k[1]}
			q.r, q.g, q.b = rnd(&seed, 0, 1), rnd(&seed, 0, 1), rnd(&seed, 0, 1)
			q.a = rnd(&seed, 0, 1) < 0.6 ? 1 : max(0, rnd(&seed, -0.3, 1))
			q.border_r, q.border_g, q.border_b = rnd(&seed, 0, 1), rnd(&seed, 0, 1), rnd(&seed, 0, 1)
			q.border_a = rnd(&seed, 0, 1) < 0.5 ? 0 : 1
			q.corner_radius = max(0, rnd(&seed, -20, 40))
			q.border_width = max(0, rnd(&seed, -3, 5))
			if k[0] == 2 do q.shadow_blur = rnd(&seed, 1, 30)
			if k[0] == 37 && k[1] == 0 do q.border_a = 40 // its header's height
			if k[0] == 33 && k[1] == 20 do q.border_width = 0.017
			if rnd(&seed, 0, 1) < 0.3 do q.clip_x, q.clip_y, q.clip_w, q.clip_h = rnd(&seed, 0, 200), rnd(&seed, 0, 200), rnd(&seed, 30, 400), rnd(&seed, 30, 400)
			if rnd(&seed, 0, 1) < 0.15 do q.fade_y0, q.fade_y1, q.fade_size, q.fade_ab = 40, 360, 30, 255 * 256 + 255
		}
		bg := [4]f32{0.2, 0.3, 0.4, 1}
		pw, ph, a_ok := bq_render(quads[:n], W, H, &bg, plain, false)
		_, _, b_ok := bq_render(quads[:n], W, H, &bg, cut, true)
		if !testing.expect(t, a_ok && b_ok, "rendered") do return
		px := int(pw * ph) * 4
		d := bq_diff(plain[:px], cut[:px])
		testing.expectf(t, d.worst <= 2, "round %d (%d quads): %d pixels differ, by up to %d of 255", round, n, d.off, d.worst)
	}
}

// A skin's bar and its breathing button, with nobody touching the window: no frames asked for, and what the
// layers play is what a frame would have drawn at that moment.
@(test)
test_skin_loops_need_no_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	g_marks_still, g_marks_still_fixed = false, true
	defer g_marks_still, g_marks_still_fixed = false, false
	saved := test_home_save()
	defer test_home_restore(saved)
	s, ok := bq_begin(t, "skin-loops")
	defer bq_end(s)
	if !ok do return
	g_ca_marks_force = true
	defer g_ca_marks_force = false
	W :: f32(1000)
	hot_open(12, 3, 24, W)
	for id in SKIN_BUILTIN_ORDER {
		g_app.skin = id
		themes_bump()
		for view in ([]string{"home", "working"}) {
			bq_show(view)
			hot_settle(W, 400)
			f := hot_frame(W)
			testing.expectf(t, !f.more, "%v %s: still asks for frames (%d loops, %d in layers)", id, view, g_film_count, g_films_hosted_last)
			if skin_spec(id).pulse_primary_btn && view == "home" do testing.expectf(t, g_films_hosted_last > 0, "%v: the button breathes in a layer", id)
			if skin_spec(id).progress_style != .Matrix_Dots && view == "working" do testing.expectf(t, g_films_hosted_last > 0, "%v: the bar runs in a layer", id)
		}
	}
}

@(test)
test_skin_loop_layers_show_what_frames_draw :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	W, H :: f32(240), f32(80)
	diri_os_marks_test_attach(W, H)
	g_ca_marks_force, g_ca_marks_test_view = true, true
	g_marks_still, g_marks_still_fixed = false, true
	clock := g_loader_clock
	defer {
		g_ca_marks_force, g_ca_marks_test_view = false, false
		g_marks_still, g_marks_still_fixed = false, false
		g_loader_clock = clock
		diri_os_marks_test_attach(0, 0)
	}
	draw :: proc(dl: ^Draw_List, th: ^Theme) {
		if skin_has_progress_bar(th) do skin_draw_progress_bar(dl, Rect{20.3, 20.6, 148, 12}, th)
		b := Rect{190, 14, 30, 30}
		if skin_draw_button(dl, b, 15, th, .Primary, false, false, 1.0) do draw_ui_icon(dl, .Clock, b.x + 15, b.y + 15, 15.0, skin_primary_btn_fg(th))
	}
	frame := make([]u8, int(W * H) * 16)
	layer := make([]u8, len(frame))
	rest := make([]u8, len(frame))
	defer {delete(frame); delete(layer); delete(rest)}
	quads: [256]Quad
	for id in SKIN_BUILTIN_ORDER {
		if id == .Default do continue
		th := theme_light()
		skin_apply_theme(&th, id)
		th.skin = id
		for at in ([]f64{0.21, 0.9, 1.7}) {
			g_loader_clock = f64(int(diri_os_media_time()) + 2) + at // after the layers have started
			// The frame, on clear.
			dl := Draw_List{quads = raw_data(quads[:]), cap = 256}
			ca_marks_frame_begin()
			draw(&dl, &th)
			clear := [4]f32{0, 0, 0, 1}
			_, _, a_ok := bq_render(quads[:dl.count], W, H, &clear, frame, true)
			// The layers, and what the window still draws under them.
			dl.count = 0
			ca_marks_frame_begin()
			draw(&dl, &th)
			loops := g_film_count
			more := ca_marks_finish(&dl)
			for _ in 1 ..< FILM_WAIT { // its sheet is drawn once it has looked the same for a few frames
				if loops > 0 do testing.expect(t, at > 0.21 || more, "drawn by frames until then")
				dl.count = 0
				ca_marks_frame_begin()
				draw(&dl, &th)
				more = ca_marks_finish(&dl)
			}
			testing.expectf(t, !more && g_films_hosted_last == loops, "%v: %d of %d loops in layers", id, g_films_hosted_last, loops)
			if loops == 0 do continue
			builds := diri_os_films_builds()
			_, _, r_ok := bq_render(quads[:dl.count], W, H, &clear, rest, true)
			l_ok := diri_os_films_test_render(g_loader_clock, raw_data(layer), i32(W * 2), i32(H * 2))
			if !testing.expect(t, a_ok && r_ok && l_ok, "rendered") do continue
			worst, sum := 0, 0
			for i := 0; i + 3 < len(frame); i += 4 {
				ia := 255 - int(layer[i + 3])
				for c in 0 ..< 3 {
					d := abs(int(layer[i + c]) + int(rest[i + c]) * ia / 255 - int(frame[i + c]))
					worst = max(worst, d)
					sum += d
				}
			}
			if dir, set := os.lookup_env("DIRI_SKIN_PNG", context.temp_allocator); set {
				_, _, _ = bq_render(quads[:dl.count], W, H, &clear, rest, true, strings.clone_to_cstring(fmt.tprintf("%s/loop-%v-rest.png", dir, id), context.temp_allocator))
				_ = os.write_entire_file(fmt.tprintf("%s/loop-%v-%v-layer.bgra", dir, id, at), layer)
				_ = os.write_entire_file(fmt.tprintf("%s/loop-%v-%v-frame.bgra", dir, id, at), frame)
			}
			mean := f64(sum) / f64(len(frame) / 4 * 3)
			// A layer holds each step until the next, so moving edges are up to a step behind. A wrong step or place is 2.4 or more.
			testing.expectf(t, mean < 1.5, "%v at %v: layers differ from the frame by %.2f on average, %d at most", id, at, mean, worst)
			// The same loops on the next frame: nothing is drawn again.
			dl.count = 0
			ca_marks_frame_begin()
			draw(&dl, &th)
			_ = ca_marks_finish(&dl)
			testing.expect_value(t, diri_os_films_builds(), builds)
		}
	}
}

// Sheets come and go under loops that stay: none loses its picture to another's.
@(test)
test_skin_loop_keeps_its_picture :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	W, H :: f32(240), f32(80)
	diri_os_marks_test_attach(W, H)
	g_ca_marks_force, g_ca_marks_test_view = true, true
	g_marks_still, g_marks_still_fixed = false, true
	clock := g_loader_clock
	defer {
		g_ca_marks_force, g_ca_marks_test_view = false, false
		g_marks_still, g_marks_still_fixed = false, false
		g_loader_clock = clock
		diri_os_marks_test_attach(0, 0)
	}
	g_loader_clock = diri_os_media_time()
	th := theme_light()
	skin_apply_theme(&th, .Mac_OS_X_Aqua)
	th.skin = .Mac_OS_X_Aqua
	quads: [256]Quad
	frame :: proc(quads: []Quad, th: ^Theme, bar: f32) {
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
		ca_marks_frame_begin()
		_ = skin_draw_button(&dl, Rect{190, 14, 30, 30}, 15, th, .Primary, false, false, 1.0)
		if bar > 0 do skin_draw_progress_bar(&dl, Rect{20, 20, bar, 12}, th)
		_ = ca_marks_finish(&dl)
	}
	lit :: proc(t: ^testing.T, name: string) {
		px := make([]u8, int(W * H) * 16)
		defer delete(px)
		testing.expect(t, diri_os_films_test_render(diri_os_media_time() + 2, raw_data(px), i32(W * 2), i32(H * 2)))
		mid := (int(29 * 2) * int(W * 2) + 205 * 2) * 4
		testing.expectf(t, px[mid + 3] == 255, "%s: the button is there", name)
	}
	for _ in 0 ..< FILM_WAIT do frame(quads[:], &th, 0)
	testing.expect_value(t, g_films_hosted_last, 1)
	lit(t, "alone")
	builds := diri_os_films_builds()
	for _ in 1 ..< FILM_WAIT do frame(quads[:], &th, 100) // an agent starts …
	diri_os_films_test_age(60) // … and the frame that draws its bar's sheet comes a minute late
	frame(quads[:], &th, 100)
	testing.expect_value(t, g_films_hosted_last, 2)
	testing.expect_value(t, diri_os_films_builds(), builds + 1)
	lit(t, "beside a new bar")

	// A bar that is another picture each frame is drawn by frames: no sheet for any of them.
	builds = diri_os_films_builds()
	for i in 0 ..< 40 do frame(quads[:], &th, 100 + f32(i) * 0.7)
	testing.expect_value(t, diri_os_films_builds() - builds, 0)
	lit(t, "beside a moving bar")
}
