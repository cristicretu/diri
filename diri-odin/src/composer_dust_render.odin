#+build darwin
package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// `diri-odin --render-composer-dust OUT [light] [before] [reduce] [1x] [time]`: deleting a draft
// (composer_dust.odin), headless, through the real app_frame, with real keys. HOME is OUT/home.
// For each scene, the frame before the key and then one per 1/120 s:
//   home-NN.png    the new-session home: one line, ⌘A and ⌫
//   chat-NN.png    an open chat: a wrapped draft, ⌘A and ⌫
//   part-NN.png    an open chat: a few words out of the middle, ⌘X
//   type-NN.png    the home: ⌘A and ⌫, then typing at once, a key every 50 ms
// before: without the effect. time: GPU and app time per frame at 1728 x 1117, no PNGs.

@(private = "file")
DR_LINE :: "Find out why the login page sometimes loads without styles"
@(private = "file")
DR_LONG :: "The export button does nothing on the billing page. It worked last week, so start with the commits since Monday that touched the table or the download route.\n\nOnce it works again, add a test that clicks the button and reads the file it gets back, and check that a long customer name doesn't push the total off the right edge."

@(private = "file")
dr: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
dr_frame :: proc(events: ..Event) -> bool {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	g_app.clock_start_s = diri_os_frame_time() - g_app.elapsed_sec - 1.0 / 120 // each frame that long, however long it took to write
	return app_frame(raw_data(events), i32(len(events)), dr.w, dr.h, 1.0 / 120, dr.quads, dr.cap, &dr.qc, &dr.bg, &dark, &ime)
}

@(private = "file")
dr_png :: proc(name: string, n: int) {
	path := fmt.tprintf("%s/%s-%02d.png", dr.out, name, n)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dr.qc, dr.w, dr.h, &dr.bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
dr_text :: proc(s: string) -> Event {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	return ev
}

@(private = "file")
dr_key :: proc(k: Key_Code, mods: u32 = 0) -> Event {
	return Event{kind = .Key_Down, key = k, mods = mods}
}

@(private = "file")
dr_settle :: proc(n: int) {for _ in 0 ..< n do _ = dr_frame()}

@(private = "file")
dr_draft :: proc(s: string) {
	field_clear(&g_app.composer_field)
	_ = field_append_text(&g_app.composer_field, s[:len(s) - 1], true)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	_ = dr_frame(dr_text(s[len(s) - 1:])) // a real key: the keyboard is the box's from here
	dr_settle(80)
}

// The frame before, the key, and what follows until nothing moves.
@(private = "file")
dr_play :: proc(name: string, key: Event, typed := "") {
	dr_png(name, 0)
	last, most := 0, i32(0)
	base := dr.qc
	for n in 1 ..= 60 {
		i := (n - 7) / 6
		if n == 1 do _ = dr_frame(key)
		else if len(typed) > 0 && n >= 7 && (n - 7) % 6 == 0 && i < len(typed) do _ = dr_frame(dr_text(typed[i:i + 1]))
		else do _ = dr_frame()
		if g_cdust.on do last = n
		most = max(most, dr.qc)
		dr_png(name, n)
	}
	fmt.printf("%s: %d letters, pieces of %d px, front %.0f ms, over at frame %d (%.0f ms), %d quads at most (%d before)\n",
		name, g_cdust.n, g_cdust.px, g_cdust.lifted * 1000, last, f32(last) * 1000 / 120, most, base)
	dr_settle(60)
}

composer_dust_render_main :: proc(args: []string) -> int {
	has :: proc(args: []string, s: string) -> bool {return slice.contains(args, s)}
	dr.out = strings.trim_right(args[0], "/")
	if !strings.has_prefix(dr.out, "/") {
		fmt.eprintln("render-composer-dust: give an absolute OUT")
		return 2
	}
	home := fmt.aprintf("%s/home", dr.out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	timing := has(args, "time")
	dr.w, dr.h = timing ? 1728 : 1000, timing ? 1117 : 700
	if !diri_os_headless_init(has(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-composer-dust: Metal unavailable")
		return 1
	}
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)
	dr.quads = diri_os_headless_quad_buf(&dr.cap)
	g_welcome_headless = true
	g_composer_dust_off = has(args, "before")
	g_composer_smooth_reduce_fixed, g_composer_smooth_reduce = true, has(args, "reduce")
	app_init()
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !has(args, "light")
	g_themes.builtin_auto = false
	g_app.sidebar_open = false
	dr_settle(4)
	time.sleep((KEY_GUARD_MS + 20) * time.Millisecond) // key_guard.odin: a new window takes no ⌫ yet

	all, gone := dr_key(.A, MOD_CMD), dr_key(.Backspace)
	if timing {
		select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-wave-3"))
		dr_settle(60)
		still, dust: [dynamic]f64
		app_most: f64
		for _ in 0 ..< 12 {
			dr_draft(DR_LONG)
			_ = dr_frame(all)
			append(&still, diri_os_headless_frame_gpu_ms(dr.qc, dr.w, dr.h, &dr.bg))
			for n := 0; n == 0 || g_cdust.on; n += 1 {
				t0 := diri_os_media_time()
				if n == 0 do _ = dr_frame(gone)
				else do _ = dr_frame()
				app_most = max(app_most, (diri_os_media_time() - t0) * 1000)
				append(&dust, diri_os_headless_frame_gpu_ms(dr.qc, dr.w, dr.h, &dr.bg))
			}
		}
		slice.sort(still[:])
		slice.sort(dust[:])
		fmt.printf("a wrapped draft, GPU median %.2f ms\ncoming apart, %d frames, GPU median %.2f, p95 %.2f ms; the app's part %.2f ms at most\n",
			still[len(still) / 2], len(dust), dust[len(dust) / 2], dust[len(dust) * 95 / 100], app_most)
		return 0
	}

	start_new_chat_home(&g_app, 0)
	dr_draft(DR_LINE)
	_ = dr_frame(all)
	dr_play("home", gone)
	dr_draft(DR_LINE)
	_ = dr_frame(all)
	dr_play("type", gone, "Fix the footer links")

	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-wave-3"))
	dr_settle(60)
	dr_draft(DR_LONG)
	_ = dr_frame(all)
	dr_play("chat", gone)
	dr_draft(DR_LONG)
	at := strings.index(DR_LONG, "so start")
	g_app.composer_field.sel_anchor, g_app.composer_field.cursor = at, strings.index(DR_LONG, " that touched")
	g_edit.owner = .Field
	dr_settle(2)
	dr_play("part", dr_key(.X, MOD_CMD))
	return 0
}
