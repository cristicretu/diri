package diri

import "core:fmt"
import "core:math"
import "core:strings"

// ── Audio files ──────────────────────────────────────────────────────────────
//
// An audio file plays where it is shown: in a reply (`![Vocals](vocals.wav)`), on the page of the step that
// read or made it (turn_pages.odin), and as an attachment. What it shows is the sound itself, how loud it is
// along its length, and that is also the timeline: a press on it plays from there.
//
// One file plays at a time, and it goes on while the person reads something else. Where its own controls are
// out of view, or it has none (a name clicked in a chat, in Files or in a terminal), a bar at the top of the
// session has them, so there is always something on screen to stop it with. A web page is drawn above
// everything in the window: with nothing else on screen it pauses.

AUD_WAVE_N :: 192 // WAVE_N (plat/audio_wave.h)
AUD_CARD_H :: f32(66) // in a reply
AUD_ROW_H :: f32(32) // on a step's page
AUD_ROW_NAMED_H :: f32(46) // the same with its name over it
AUD_MAX_W :: MEDIA_MAX_W
AUD_BAR_H :: f32(38)
AUD_BAR_W :: f32(400)
AUD_CHIP_W :: f32(26) // at the end of a step's row
AUD_FRAME_MS :: 33.0 // the line moves slowly: this often is enough

@(private = "file")
Aud_Hit :: struct { // a player as drawn, for the next press
	r, wave, exclude: Rect, // what takes the press; its timeline, whole; a control on top
	path:             [1024]u8,
	path_n:           int,
}

@(private = "file")
Aud_Spot :: struct { // where a file was left
	key: u64,
	ms:  f64,
}

Audio_Player :: struct {
	open:      bool,
	path:      string, // heap
	id:        u64, // the file that was opened; its name can be written again meanwhile
	changed:   bool, // it was, as of this frame: what is open goes on until it is paused, and then the new one is next
	wave:      [AUD_WAVE_N]u8, // of the one that is open, once read
	wave_n:    bool,
	playing:   bool,
	scrubbing: bool,
	resume:    bool, // plays once the timeline is let go
	wave_r:    Rect, // the timeline being dragged along
	at_ms:     f64,
	dur_ms:    f64,
	drawn:     bool, // its own controls are on screen this frame
	// The bar
	bar:       bool,
	bar_sp:    Spring,
	bar_r, bar_play, bar_wave, bar_close: Rect,
	hits:      [32]Aud_Hit, // as last drawn
	hit_n:     int,
	spots:     [8]Aud_Spot,
	spot_at:   int,
}

g_aud: Audio_Player

@(private = "file")
aud_ext_in :: proc(path: string, exts: []string) -> bool {
	dot := strings.last_index_byte(path, '.')
	if dot < 0 || len(path) - dot > 6 do return false
	for e in exts do if strings.equal_fold(path[dot + 1:], e) do return true
	return false
}

// An audio file, or the web address of one.
audio_is :: proc(url: string) -> bool {
	url := url
	if media_is_web(url) do if end := strings.index_any(url, "?#"); end >= 0 do url = url[:end]
	return aud_ext_in(url, {"wav", "mp3", "m4a", "aac", "flac", "aif", "aiff", "caf", "ogg", "oga", "opus", "wma"})
}

// It plays in Diri. Another one opens in the default app.
audio_plays :: proc(path: string) -> bool {
	if media_is_web(path) do return false
	when ODIN_OS == .Darwin do return aud_ext_in(path, {"wav", "mp3", "m4a", "aac", "flac", "aif", "aiff", "caf"}) // the system is wrong about how long an .ogg is
	else when ODIN_OS == .Linux do return audio_is(path) && diri_os_video_plays()
	else do return false
}

// What to call it. A copy kept for a step has Diri's own name in front on some systems (step_media.odin).
audio_name :: proc(path: string) -> string {
	n := att_base_name(path)
	if k := len(STEP_MEDIA_PREFIX) + 17; len(n) > k && n[k - 1] == '-' && strings.has_prefix(n, STEP_MEDIA_PREFIX) && step_media_is_kept(path) do return n[k:]
	return n
}

// ── Playing ──────────────────────────────────────────────────────────────────

@(private = "file")
aud_is_on :: proc(path: string) -> bool {return g_aud.open && g_aud.path == path}

@(private = "file")
aud_id :: proc(path: string) -> u64 {return diri_os_afile_id(strings.clone_to_cstring(path, context.temp_allocator))}

// The name of the open file is another file's by now. One that is only gone can still be heard.
@(private = "file")
aud_replaced :: proc() -> bool {
	id := g_aud.open ? aud_id(g_aud.path) : 0
	return id != 0 && id != g_aud.id
}

// False: it can't play, and nothing is open.
@(private = "file")
aud_play :: proc(on: bool) -> bool {
	if on {
		if aud_replaced() && !aud_open(g_aud.path) do return false
		ivid_pause() // inline_video.odin: one thing at a time
		if g_zoom.vid_opened do zoom_video_pause()
		if g_aud.dur_ms > 0 && g_aud.at_ms >= g_aud.dur_ms - 30 do aud_seek(0) // at its end: again
	}
	g_aud.playing = on
	diri_os_afile_play(on)
	return true
}

@(private = "file")
aud_seek :: proc(ms: f64) {
	g_aud.at_ms = ms
	diri_os_afile_seek_ms(ms)
}

// Makes `path` the open one, where it was left. False: it can't play here.
@(private = "file")
aud_open :: proc(path: string) -> bool {
	if aud_is_on(path) && !aud_replaced() do return true
	bar := aud_is_on(path) && g_aud.bar // the new one under that name stays where the old one was
	own := strings.clone(path) // `path` may be the open one's, or lie in a list that is about to change
	audio_stop()
	cp := strings.clone_to_cstring(own, context.temp_allocator)
	id := diri_os_afile_id(cp)
	dur: f64
	if !audio_plays(own) || diri_os_afile_wave(cp, nil, &dur) < 0 || !diri_os_afile_open(cp) {
		delete(own)
		return false
	}
	delete(g_aud.path)
	g_aud.path, g_aud.id, g_aud.open = own, id, true
	g_aud.at_ms, g_aud.dur_ms = 0, dur
	g_aud.changed, g_aud.wave_n, g_aud.bar = false, false, bar
	for s in g_aud.spots do if s.key == id && s.ms > 0 do aud_seek(s.ms)
	return true
}

// Closes it and remembers where it was.
audio_stop :: proc() {
	if !g_aud.open do return
	diri_os_afile_close()
	key := g_aud.id
	spot := &g_aud.spots[g_aud.spot_at]
	for &s in g_aud.spots do if s.key == key do spot = &s
	if spot.key != key do g_aud.spot_at = (g_aud.spot_at + 1) % len(g_aud.spots)
	spot^ = {key, g_aud.at_ms < g_aud.dur_ms - 250 ? g_aud.at_ms : 0}
	g_aud.open, g_aud.playing, g_aud.scrubbing, g_aud.bar = false, false, false, false
}

// Something else is about to be heard.
audio_pause :: proc() {
	if g_aud.open && g_aud.playing do _ = aud_play(false)
}

// A click on the file, wherever it is: plays it or pauses it. One that can't play here opens in its app.
audio_toggle :: proc(path: string) {
	ok := aud_is_on(path) ? aud_play(!g_aud.playing) : aud_open(path) && aud_play(true)
	if !ok do _ = file_open_external(path)
	diri_os_request_render()
}

@(private = "file")
aud_scrub :: proc(path: string, wave: Rect, x: f32) -> bool {
	was := aud_is_on(path) && !aud_replaced()
	if !aud_open(path) || g_aud.dur_ms <= 0 do return false
	g_aud.resume = !was || g_aud.playing
	g_aud.scrubbing, g_aud.wave_r = true, wave
	_ = aud_play(false)
	aud_seek(aud_ms_at(wave, x))
	return true
}

@(private = "file")
aud_ms_at :: proc(wave: Rect, x: f32) -> f64 {
	return f64(clamp((x - wave.x) / max(1, wave.w), 0, 1)) * g_aud.dur_ms
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
aud_hit :: proc(dl: ^Draw_List, r, wave, exclude: Rect, path: string) {
	hit := r
	if dl.clip.w < 0 || dl.clip.h < 0 do return
	if dl.clip.w > 0 && dl.clip.h > 0 do hit = rect_intersect(hit, dl.clip)
	if g_media.vp.w > 0 do hit = rect_intersect(hit, g_media.vp)
	if hit.w <= 0 || hit.h <= 0 || g_aud.hit_n >= len(g_aud.hits) || len(path) > len(g_aud.hits[0].path) do return
	h := &g_aud.hits[g_aud.hit_n]
	h.r, h.wave, h.exclude = hit, wave, exclude
	h.path_n = copy(h.path[:], path)
	g_aud.hit_n += 1
	if aud_is_on(path) do g_aud.drawn = true
}

// The sound along `r`: what was played, what is left and, under the pointer, what a press would skip.
@(private = "file")
aud_draw_wave :: proc(dl: ^Draw_List, r: Rect, v: []u8, done, hover: f32, th: ^Theme, a: f32 = 1) {
	BAR, GAP :: f32(2), f32(2)
	n := int((r.w + GAP) / (BAR + GAP))
	if n < 1 do return
	on, off := th.text, th.text_muted
	on[3] *= a
	off[3] *= 0.5 * a
	over := mix_rgb(off, on, 0.45, 0.75 * a)
	for i in 0 ..< n {
		x := r.x + f32(i) * (BAR + GAP)
		level: f32 = 0
		for k in i * len(v) / n ..< max(i * len(v) / n + 1, (i + 1) * len(v) / n) do if k < len(v) do level = max(level, f32(v[k]) / 255)
		h := max(BAR, math.round(level * r.h))
		// The bar it is at fills as it goes.
		k := clamp((done * r.w - f32(i) * (BAR + GAP)) / (BAR + GAP), 0, 1)
		base := hover >= 0 && x - r.x < hover * r.w ? over : off
		col := base
		for c in 0 ..< 4 do col[c] += (on[c] - base[c]) * k
		draw_rect(dl, Rect{x, r.y + (r.h - h) * 0.5, BAR, h}, col, BAR * 0.5)
	}
}

@(private = "file")
Aud_Look :: struct {
	wave:    [AUD_WAVE_N]u8,
	known:   bool, // the wave is there
	dur_ms:  f64,
	at_ms:   f64,
	on:      bool, // open: playing or paused
	playing: bool, // or about to go on
}

@(private = "file")
aud_look :: proc(path: string) -> (l: Aud_Look, state: i32) {
	state = -1
	if audio_plays(path) do state = diri_os_afile_wave(strings.clone_to_cstring(path, context.temp_allocator), raw_data(l.wave[:]), &l.dur_ms)
	l.known = state == 1
	if l.on = aud_is_on(path); l.on {
		l.at_ms = g_aud.at_ms
		l.playing = g_aud.playing || g_aud.scrubbing && g_aud.resume
		if g_aud.changed && !l.playing do return // what a press plays next
		if state == 1 && !g_aud.changed do g_aud.wave, g_aud.wave_n = l.wave, true
		l.wave, l.known = g_aud.wave, g_aud.wave_n
		if g_aud.dur_ms > 0 || g_aud.changed do l.dur_ms = g_aud.dur_ms
		state = max(state, 0)
	}
	return
}

@(private = "file")
aud_draw_glyph :: proc(dl: ^Draw_List, playing: bool, r: Rect, pt: f32, c: Color) {
	if playing do draw_media_glyph(dl, .Pause, r, pt, c)
	else do draw_text_center(dl, "▶", Rect{r.x + pt * 0.1, r.y, r.w, r.h}, pt, c, .Medium)
}

@(private = "file")
aud_time :: proc(l: ^Aud_Look) -> string {
	if l.dur_ms <= 0 do return ""
	b1, b2: [24]u8
	if !l.on do return fmt.tprintf("%s", video_time(b1[:], l.dur_ms))
	return fmt.tprintf("%s / %s", video_time(b1[:], l.at_ms), video_time(b2[:], l.dur_ms))
}

// The player in `r`: its button, the sound and its time; over them its name, where it has one. `live`: it
// takes presses. Nothing around it: the caller's surface is its own.
audio_draw :: proc(dl: ^Draw_List, r: Rect, path, name: string, th: ^Theme, mx, my: f32, live := true) {
	l, _ := aud_look(path)
	size := min(r.h, 32)
	btn := Rect{r.x, r.y + (r.h - size) * 0.5, size, size}
	x := btn.x + size + 12
	time := aud_time(&l)
	tw := len(time) > 0 ? measure_text(time, 11, .Mono) : 0
	room := r.x + r.w - x
	wave := Rect{x, r.y, room, r.h}
	if len(name) > 0 {
		top := Rect{x, r.y, room, 18}
		draw_text_ellipsized(dl, name, x, top, max(20, room - tw - 12), 13, th.text)
		if tw > 0 do draw_text_centered_y(dl, time, x + room - tw, top, 11, th.text_muted, .Mono)
		wave = Rect{x, r.y + 20, room, r.h - 20}
	} else if tw > 0 {
		draw_text_centered_y(dl, time, x + room - tw, r, 11, th.text_muted, .Mono)
		wave.w -= max(tw, 36) + 12 // the same room for every short one
	}
	wave = Rect{wave.x, wave.y + 2, max(0, wave.w), max(4, wave.h - 4)}
	seeks := live && l.dur_ms > 0
	over := live && rect_contains(r, mx, my)
	on_wave := seeks && rect_contains(aud_wave_hit(wave), mx, my)
	draw_ff_button(dl, btn, "", .Secondary, th, .Compact, over && !on_wave, false, false)
	aud_draw_glyph(dl, l.playing, btn, size * 0.34, th.text)
	done := l.on && l.dur_ms > 0 ? f32(l.at_ms / l.dur_ms) : 0
	aud_draw_wave(dl, wave, l.known ? l.wave[:] : nil, done, on_wave ? clamp((mx - wave.x) / max(1, wave.w), 0, 1) : -1, th)
	if live do aud_hit(dl, r, seeks ? wave : {}, {}, path)
}

@(private = "file")
aud_wave_hit :: proc(w: Rect) -> Rect {return w.w > 0 ? Rect{w.x - 4, w.y - 4, w.w + 8, w.h + 8} : {}}

// In a reply. `live`: in a chat. In a Markdown file it only looks like a player, and a click on it is a
// click on its link, which plays it in the bar.
audio_card_draw :: proc(dl: ^Draw_List, r: Rect, path, name: string, th: ^Theme, mx, my: f32) {
	b_th := blades_box_theme(th)
	draw_surface(dl, r, 2, 10, &b_th, 0)
	in_r := Rect{r.x + 14, r.y + 9, r.w - 28, r.h - 18}
	live := g_media.vp.w > 0
	over := live && rect_contains(r, mx, my) && rect_contains(g_media.vp, mx, my)
	audio_draw(dl, in_r, path, name, &b_th, over ? mx : LAYER_AWAY, over ? my : LAYER_AWAY, live)
}

// A file's tile that plays it: an attachment, or a small one at the end of a step's row. Draws how far it is
// and the button in `icon`. False: nothing to play, and nothing drawn.
audio_tile_draw :: proc(dl: ^Draw_List, r, icon: Rect, path: string, radius: f32, col: Color, th: ^Theme, exclude: Rect = {}) -> bool {
	if !attachment_is_audio(path) || !audio_plays(path) do return false
	l, state := aud_look(path)
	if state < 0 do return false
	if l.on && l.dur_ms > 0 {
		old := clip_push(dl, Rect{r.x, r.y, r.w * f32(clamp(l.at_ms / l.dur_ms, 0, 1)), r.h})
		if dl.clip.w > 0 do draw_rect(dl, r, th.active_fill, radius)
		dl.clip = old
	}
	aud_draw_glyph(dl, l.playing, icon, 9.5, l.on ? th.text : col)
	aud_hit(dl, r, {}, exclude, path)
	return true
}

// ── On a step's page ─────────────────────────────────────────────────────────

AUD_GAP :: f32(10)

// As many beside each other as have room, on one line unless `all`. `named`: the page doesn't say which
// file it is.
audio_rows_h :: proc(n: int, w: f32, named, all: bool) -> f32 {
	if n == 0 do return 0
	rows := all ? (n + audio_per_row(n, w) - 1) / audio_per_row(n, w) : 1
	return f32(rows) * (named ? AUD_ROW_NAMED_H : AUD_ROW_H) + f32(rows - 1) * AUD_GAP
}

audio_per_row :: proc(n: int, w: f32) -> int {return clamp(int((w + 20) / 220), 1, min(3, max(1, n)))}

audio_rows_draw :: proc(dl: ^Draw_List, paths: []string, r: Rect, named, all: bool, th: ^Theme, mx, my: f32, live: bool) {
	per := audio_per_row(len(paths), r.w)
	h := named ? AUD_ROW_NAMED_H : AUD_ROW_H
	w := (r.w - f32(per - 1) * 20) / f32(per)
	for p, i in paths {
		if !all && i >= per do break
		at := Rect{r.x + f32(i % per) * (w + 20), r.y + f32(i / per) * (h + AUD_GAP), w, h}
		audio_draw(dl, at, p, named ? audio_name(p) : "", th, mx, my, live)
	}
}

// ── The bar ──────────────────────────────────────────────────────────────────

// Where it can stand: the top of the session in front, or of another one beside it when that is a web page
// or a phone, which the system draws over the window. Empty: nowhere.
@(private = "file")
aud_bar_room :: proc(app: ^App_State, front, sheet: Rect) -> Rect {
	covered :: proc(app: ^App_State, ai: int) -> bool {
		if ai < 0 || ai >= app.agent_count do return false
		k := row_kind(&app.agents[ai])
		return k == .Browser || k == .Phone
	}
	if canvas_is_open() do return sheet
	if !covered(app, app.active_agent) do return front
	if si := split_active_index(app); si >= 0 {
		sp := &app.splits[si]
		for pi in 0 ..< sp.pane_count do if !covered(app, sp.panes[pi]) do return app.split_vis.pane_vp_rects[pi]
	}
	return {}
}

// After everything in the sheet: by now it is known whether the file's own controls are on screen.
// `front`: where the session in front shows.
audio_frame_end :: proc(dl: ^Draw_List, app: ^App_State, front, sheet: Rect, th: ^Theme, mx, my, dt: f32) -> (anim: bool) {
	if !g_aud.open {
		g_aud.bar_r = {}
		return
	}
	at, dur: f64
	playing, ended, failed: bool
	diri_os_afile_poll(&at, &dur, &playing, &ended, &failed)
	if dur > 0 do g_aud.dur_ms = dur
	if !g_aud.scrubbing {
		g_aud.at_ms = ended ? g_aud.dur_ms : playing || g_aud.playing ? at : g_aud.at_ms
		g_aud.playing = playing
		if g_aud.changed && !playing do g_aud.at_ms = 0
	}
	if failed { // no sound came of it: its app may do better
		_ = file_open_external(g_aud.path)
		if !g_aud.drawn {
			audio_stop()
			g_aud.bar_r = {}
			return true
		}
	}
	room := aud_bar_room(app, front, sheet)
	if !g_aud.drawn {
		if room.w <= 0 && g_aud.playing do _ = aud_play(false)
		if ended || !g_aud.playing && !g_aud.scrubbing && !g_aud.bar { // over, or left while it was paused
			audio_stop()
			g_aud.bar_r = {}
			return true
		}
		if !g_aud.bar do g_aud.bar, g_aud.bar_sp = true, spring_init(0)
	} else if !g_aud.scrubbing || g_aud.bar_wave != g_aud.wave_r {
		g_aud.bar = false
	}
	if g_aud.playing do diri_os_request_render_after(AUD_FRAME_MS)
	g_aud.bar_r = {}
	if !g_aud.bar || room.w < 120 || room.h < 80 do return
	g_aud.bar_sp.target = 1
	anim = spring_step(&g_aud.bar_sp, dt, 0.2)
	w := min(AUD_BAR_W, room.w - 24)
	r := Rect{room.x + (room.w - w) * 0.5, room.y + 10, w, AUD_BAR_H}
	if g_find.open && rect_intersect(g_find.bar_r, r).w > 0 do r.y = g_find.bar_r.y + g_find.bar_r.h + 8
	g_aud.bar_r = r
	r.y -= 6 * (1 - g_aud.bar_sp.value)
	q0 := dl.count
	aud_draw_bar(dl, r, th, mx, my)
	if a := clamp(g_aud.bar_sp.value, 0, 1); a < 1 do for &q in dl.quads[q0:dl.count] {
		q.a *= a
		q.border_a *= a
	}
	return
}

@(private = "file")
aud_draw_bar :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, mx, my: f32) {
	l, _ := aud_look(g_aud.path)
	draw_surface(dl, r, 4, r.h * 0.5, th, 2)
	size := r.h - 10
	g_aud.bar_play = Rect{r.x + 5, r.y + 5, size, size}
	draw_ff_button(dl, g_aud.bar_play, "", .Ghost, th, .Compact, rect_contains(g_aud.bar_play, mx, my), false, false)
	aud_draw_glyph(dl, l.playing, g_aud.bar_play, size * 0.38, th.text)
	g_aud.bar_close = Rect{r.x + r.w - 5 - size, r.y + 5, size, size}
	over := rect_contains(g_aud.bar_close, mx, my)
	draw_ff_button(dl, g_aud.bar_close, "", .Ghost, th, .Compact, over, false, false)
	draw_ui_icon(dl, .X_Close, g_aud.bar_close.x + size * 0.5, g_aud.bar_close.y + size * 0.5, 12, over ? th.text : th.text_muted)
	x, right := g_aud.bar_play.x + size + 6, g_aud.bar_close.x - 8
	// The name, then the time; the sound has what is left.
	if time := aud_time(&l); len(time) > 0 && right - x > 150 {
		tw := measure_text(time, 11, .Mono)
		draw_text_centered_y(dl, time, right - tw, r, 11, th.text_muted, .Mono)
		right -= tw + 12
	}
	name := audio_name(g_aud.path)
	nw := min(measure_text(name, 12.5) + 1, max(40, (right - x) * 0.55))
	draw_text_ellipsized(dl, name, x, r, nw, 12.5, th.text)
	x += nw + 12
	g_aud.bar_wave = right - x >= 30 ? Rect{x, r.y + 10, right - x, r.h - 20} : {}
	if w := g_aud.bar_wave; w.w > 0 {
		hover: f32 = rect_contains(aud_wave_hit(w), mx, my) ? clamp((mx - w.x) / w.w, 0, 1) : -1
		aud_draw_wave(dl, w, l.known ? l.wave[:] : nil, l.dur_ms > 0 ? f32(l.at_ms / l.dur_ms) : 0, hover, th)
	}
}

audio_bar_showing :: proc() -> bool {return g_aud.open && g_aud.bar && g_aud.bar_r.w > 0}

// A press on the bar (layers.odin).
audio_bar_press :: proc(x, y: f32) {
	switch {
	case rect_contains(g_aud.bar_close, x, y):
		audio_stop()
	case rect_contains(aud_wave_hit(g_aud.bar_wave), x, y):
		_ = aud_scrub(g_aud.path, g_aud.bar_wave, x)
	case rect_contains(g_aud.bar_play, x, y):
		path := strings.clone(g_aud.path, context.temp_allocator)
		if !aud_play(!g_aud.playing) do _ = file_open_external(path)
	}
}

// ── Pointer ──────────────────────────────────────────────────────────────────

// Before anything is drawn.
audio_frame_begin :: proc() {
	g_aud.hit_n = 0
	g_aud.drawn = false
	g_aud.changed = aud_replaced()
}

@(private = "file")
aud_at :: proc(x, y: f32) -> ^Aud_Hit {
	#reverse for &h in g_aud.hits[:g_aud.hit_n] do if rect_contains(h.r, x, y) && !(h.exclude.w > 0 && rect_contains(h.exclude, x, y)) do return &h
	return nil
}

// The file whose player is at (x, y), as last drawn.
audio_path_at :: proc(x, y: f32) -> string {
	h := aud_at(x, y)
	return h != nil ? string(h.path[:h.path_n]) : ""
}

audio_hovering :: proc(x, y: f32) -> bool {return aud_at(x, y) != nil}

// A press on a player in the sheet, and the drag along a timeline. `drawn_y`: drawn_hits.odin.
audio_event :: proc(app: ^App_State, ev: Event, drawn_y: f32) -> bool {
	if g_aud.scrubbing {
		#partial switch ev.kind {
		case .Mouse_Move:
			aud_seek(aud_ms_at(g_aud.wave_r, ev.x))
			return false // the pointer has moved for the rest of the window too
		case .Mouse_Up:
			g_aud.scrubbing = false
			if g_aud.resume do _ = aud_play(true)
			return true
		}
		return false
	}
	if ev.kind != .Mouse_Down || ev.mods != 0 || g_zoom.active do return false
	h := aud_at(ev.x, drawn_y)
	if h == nil || layer_at(app, ev.x, ev.y) != .Sheet do return false
	path := string(h.path[:h.path_n])
	if rect_contains(aud_wave_hit(h.wave), ev.x, drawn_y) && aud_scrub(path, h.wave, ev.x) do return true
	return media_press(.Audio, ev, 0, path) // plays on release; on a Mac a drag takes the file out
}
