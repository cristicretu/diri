#+build darwin
package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-voice-rim OUT [light] [1x] [reduce] [cancel] [home] [long] [snow] [120]`: dictating in the
// composer (composer_voice_rim.odin), headless, through the real app_frame, with a made-up voice.
// HOME is OUT/home. Every frame is written as f-NNNN.png, 60 per second (120 with `120`); the last line
// printed names the frames where the voice starts and where ✓ (or ✕) is clicked.

@(private = "file")
vr: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
	n:     int,
	dt:    f32,
}

@(private = "file")
vr_frame :: proc(events: []Event = nil, write := true) -> (anim: bool) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	anim = app_frame(raw_data(events), i32(len(events)), 1280, 800, vr.dt, vr.quads, vr.cap, &vr.qc, &vr.bg, &dark, &ime)
	if write {
		path := fmt.tprintf("%s/f-%04d.png", vr.out, vr.n)
		if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), vr.qc, 1280, 800, &vr.bg[0]) do fmt.eprintln("render failed:", path)
		vr.n += 1
	}
	return
}

// A word is a bump or two of loudness, a sentence ends in a pause.
@(private = "file")
vr_level :: proc(text: string, t: f32) -> f32 {
	at := f32(0.12)
	rest := text
	for word in strings.split_iterator(&rest, " ") {
		parts := max(1, (len(word) + 1) / 4)
		for p in 0 ..< parts {
			long := f32(0.15)
			if t >= at && t < at + long {
				loud := 0.62 + 0.36 * math.abs(math.sin(f32(len(word) * 7 + p * 3)))
				return 0.12 + (loud - 0.12) * math.sin(math.PI * (t - at) / long)
			}
			at += long
		}
		at += strings.has_suffix(word, ",") || strings.has_suffix(word, ".") ? 0.32 : 0.07
	}
	return 0.12 // the room
}

// What has been recognised by `t`, a word behind the voice.
@(private = "file")
vr_heard :: proc(text: string, t: f32) -> (heard: string, over: bool) {
	at := f32(0.12 + 0.2)
	end := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && text[i] != ' ' do continue
		word := text[end > 0 ? end + 1 : 0:i]
		at += f32(max(1, (len(word) + 1) / 4)) * 0.15
		if at > t do return text[:end], false
		end = i
		at += strings.has_suffix(word, ",") || strings.has_suffix(word, ".") ? 0.32 : 0.07
	}
	return text, true
}

voice_rim_render_main :: proc(args: []string) -> int {
	vr.out = strings.trim_right(args[0], "/")
	if !strings.has_prefix(vr.out, "/") {
		fmt.eprintln("render-voice-rim: give an absolute OUT")
		return 2
	}
	wl_mkdir_all(vr.out)
	home := fmt.aprintf("%s/home", vr.out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-voice-rim: Metal unavailable")
		return 1
	}
	vr.dt = slice.contains(args, "120") ? 1.0 / 120 : 1.0 / 60
	vr.quads = diri_os_headless_quad_buf(&vr.cap)
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	if slice.contains(args, "reduce") do g_marks_still, g_marks_still_fixed = true, true
	g_xm.held, g_xm.on = true, slice.contains(args, "snow")
	g_cvoice.sim = true
	select_agent(&g_app, 0)
	if slice.contains(args, "home") do start_new_chat_home(&g_app, 0)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	if g_xm.on do xm_snowed()
	for _ in 0 ..< 90 do _ = vr_frame(write = false)

	text := "Check the sign-up page too, it forgets where people came from."
	if slice.contains(args, "long") do text = "Check the sign-up page too, it forgets where people came from. After a wrong password it should keep the address they asked for, and send them there once they are in."
	_ = field_append_text(&g_app.composer_field, "Good.", true)
	for _ in 0 ..< 12 do _ = vr_frame()

	press :: proc(r: Rect) {
		x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
		_ = vr_frame({Event{kind = .Mouse_Move, x = x, y = y}, Event{kind = .Mouse_Down, x = x, y = y}, Event{kind = .Mouse_Up, x = x, y = y}})
		_ = vr_frame({Event{kind = .Mouse_Move, x = 700, y = 420}}) // no tooltip in the pictures
	}
	d := &g_cvoice.dict
	press(g_app.composer_voice_hit.mic_r)
	dict_on_listening(d, g_app.elapsed_sec)
	voice := vr.n
	heard := ""
	for t := f32(0); ; t += vr.dt {
		_ = dict_push_level(d, vr_level(text, t), vr.dt)
		now, over := vr_heard(text, t)
		if now != heard {
			heard = now
			dict_apply_transcript(d, &g_app.composer_field, heard)
		}
		_ = vr_frame()
		if over do break
	}
	click := vr.n
	press(slice.contains(args, "cancel") ? g_app.composer_voice_hit.cancel_r : g_app.composer_voice_hit.done_r)
	last := click
	for i in 0 ..< int(0.8 / vr.dt) {
		_ = vr_frame()
		if g_cvoice.rim.phase != .Off do last = click + i + 1
	}
	fmt.printf("voice %d click %d still %d frames %d draft %q\n", voice, click, last + 1, vr.n, field_str(&g_app.composer_field))
	return 0
}
