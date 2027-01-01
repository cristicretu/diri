package diri

import "core:fmt"
import "core:math"
import "core:strings"

// ── Videos in a reply ────────────────────────────────────────────────────────
//
// `![Demo](demo.mp4)` on a line of its own is a player: its first frame with how long it is, then the
// video itself, in place. Click to play and pause; the bar over its lower edge has the timeline to drag
// along, the sound and a button that opens it large (attachment_zoom.odin), at the same moment.
//
// There is one player for the whole app (video_bridge.m), so one video plays at a time. It is closed as
// soon as its video is out of view, and starts again where it stopped.

IVID_MAX :: 16
IVID_RADIUS :: f32(10)
IVID_BAR_H :: f32(32)
IVID_BAR_INSET :: f32(8)
IVID_STILL :: f32(1.8) // s the pointer rests on a playing video before the bar goes

// Largest a picture or a video gets in a reply. A video whose first frame isn't read yet takes the
// place of a 16:9 one, so most replies don't move when it arrives.
MEDIA_MAX_W :: f32(440)
MEDIA_MAX_H :: f32(260)

media_fit :: proc(nat_w, nat_h, w: f32) -> (dw, dh: f32) {
	sc := min(1.0, min(min(w, MEDIA_MAX_W) / nat_w, MEDIA_MAX_H / nat_h))
	return max(48.0, nat_w * sc), max(36.0, nat_h * sc)
}

@(private = "file")
Ivid_Seen :: struct { // a video as drawn, for the next click
	r, hit: Rect, // whole; the part in view
	key:    u64,
	path:   [1024]u8,
	path_n: int,
}

@(private = "file")
Ivid_Spot :: struct { // where a video was left
	key: u64,
	ms:  f64,
}

Inline_Video :: struct {
	open:      bool, // the app's player has this video
	lent:      bool, // the large view is showing it
	path:      string,
	key:       u64,
	playing:   bool,
	muted:     bool, // stays for the next video
	scrubbing: bool,
	resume:    bool, // it was playing when the drag along the timeline began
	time_ms:   f64,
	dur_ms:    f64,
	w, h:      f32, // of its frames; 0 until the first
	drawn:     bool, // in view this frame
	bar:       Video_Bar,
	bar_sp:    Spring,
	still:     f32, // s since the pointer moved over it
	mx, my:    f32,
	seen:      [IVID_MAX]Ivid_Seen, // as last drawn
	seen_n:    int,
	spots:     [8]Ivid_Spot,
	spot_at:   int,
}

g_ivid: Inline_Video

// ── The controls, here and in the large view ─────────────────────────────────

Video_Bar :: struct {
	bar, play, track, mute, expand: Rect, // empty: not there
}

Video_Look :: struct {
	playing, muted, scrubbing: bool,
	time_ms, dur_ms:           f64,
}

// Play, the timeline, the time, the sound and, with `expand`, the button for the large view. In a narrow
// bar the time goes first, then the sound: the timeline always has room.
video_bar_draw :: proc(dl: ^Draw_List, r: Rect, v: Video_Look, a, mx, my: f32, expand: bool) -> (b: Video_Bar) {
	b.bar = r
	draw_rect(dl, r, Color{0.08, 0.08, 0.10, 0.88 * a}, r.h * 0.5, Color{1, 1, 1, 0.14 * a}, 1.0)
	size := r.h - 10
	button :: proc(dl: ^Draw_List, r: Rect, a, mx, my: f32) -> Color {
		hov := rect_contains(r, mx, my)
		if hov do draw_rect(dl, r, Color{1, 1, 1, 0.12 * a}, r.h * 0.5)
		return Color{1, 1, 1, (hov ? 1.0 : 0.88) * a}
	}
	b.play = Rect{r.x + 6, r.y + 5, size, size}
	pc := button(dl, b.play, a, mx, my)
	if v.playing do draw_media_glyph(dl, .Pause, b.play, r.h * 0.3, pc)
	else do draw_text_center(dl, "▶", Rect{b.play.x + 1, b.play.y, size, size}, r.h * 0.3, pc, .Medium)

	right := r.x + r.w - 6
	if expand {
		b.expand = Rect{right - size, r.y + 5, size, size}
		draw_ui_icon(dl, .Maximize_01, b.expand.x + size * 0.5, b.expand.y + size * 0.5, 12.0, button(dl, b.expand, a, mx, my))
		right = b.expand.x - 2
	}
	if r.w >= 170 {
		b.mute = Rect{right - size, r.y + 5, size, size}
		draw_ui_icon(dl, v.muted ? .Volume_X : .Volume_Max, b.mute.x + size * 0.5, b.mute.y + size * 0.5, 13.0, button(dl, b.mute, a, mx, my))
		right = b.mute.x
	}
	right -= 10
	if r.w >= 240 {
		b1, b2: [24]u8
		buf: [56]u8
		lbl := fmt.bprintf(buf[:], "%s / %s", video_time(b1[:], v.time_ms), video_time(b2[:], v.dur_ms))
		x := right - measure_text(lbl, 11.0, .Mono)
		draw_text_centered_y(dl, lbl, x, r, 11.0, Color{1, 1, 1, 0.72 * a}, .Mono)
		right = x - 12
	}
	x := b.play.x + size + 10
	b.track = Rect{x, r.y + (r.h - 4) * 0.5, max(24, right - x), 4}
	hov := v.scrubbing || rect_contains(video_track_hit(b), mx, my)
	th: f32 = hov ? 5 : 4
	y := r.y + (r.h - th) * 0.5
	draw_rect(dl, Rect{b.track.x, y, b.track.w, th}, Color{1, 1, 1, 0.20 * a}, th * 0.5)
	at := v.dur_ms > 0 ? b.track.w * clamp(f32(v.time_ms / v.dur_ms), 0, 1) : 0
	if at > 0.5 do draw_rect(dl, Rect{b.track.x, y, at, th}, Color{1, 1, 1, 0.92 * a}, th * 0.5)
	if hov do draw_rect(dl, Rect{b.track.x + at - 5, r.y + r.h * 0.5 - 5, 10, 10}, Color{1, 1, 1, a}, 5.0)
	return
}

Media_Glyph :: enum u8 {
	Previous,
	Pause,
	Next,
}

// Off macOS the only font with these characters is often the colour emoji one, so they are drawn there.
draw_media_glyph :: proc(dl: ^Draw_List, g: Media_Glyph, r: Rect, pt: f32, c: Color, weight := Font_Style.Medium) {
	when ODIN_OS == .Darwin {
		CHARS := [Media_Glyph]string{.Previous = "⏮", .Pause = "⏸", .Next = "⏭"}
		draw_text_center(dl, CHARS[g], r, pt, c, weight)
	} else {
		cx, cy, h, w := r.x + r.w * 0.5, r.y + r.h * 0.5, math.round(pt), max(2, math.round(pt * 0.24))
		bar := Rect{cx, cy - h * 0.5, w, h}
		switch g {
		case .Pause:
			draw_rect(dl, Rect{cx - w * 0.75 - w, bar.y, w, h}, c, 0.75)
			draw_rect(dl, Rect{cx + w * 0.75, bar.y, w, h}, c, 0.75)
		case .Previous:
			draw_rect(dl, Rect{cx - pt * 0.5 - w * 0.5, bar.y, w, h}, c, 0.75)
			draw_text_center(dl, "◀", Rect{r.x + w * 0.5, r.y, r.w, r.h}, pt * 0.9, c, .Medium)
		case .Next:
			draw_rect(dl, Rect{cx + pt * 0.5 - w * 0.5, bar.y, w, h}, c, 0.75)
			draw_text_center(dl, "▶", Rect{r.x - w * 0.5, r.y, r.w, r.h}, pt * 0.9, c, .Medium)
		}
	}
}

// The timeline is thin; it takes a press from a little around it.
video_track_hit :: proc(b: Video_Bar) -> Rect {
	if b.track.w <= 0 do return {}
	return Rect{b.track.x - 6, b.track.y - 10, b.track.w + 12, b.track.h + 20}
}

video_track_ms :: proc(b: Video_Bar, x: f32, dur_ms: f64) -> f64 {
	return f64(clamp((x - b.track.x) / max(1, b.track.w), 0, 1)) * dur_ms
}

video_time :: proc(buf: []u8, ms: f64) -> string {
	s := max(0, int(ms / 1000.0 + 0.0001))
	if s >= 3600 do return fmt.bprintf(buf, "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
	return fmt.bprintf(buf, "%d:%02d", s / 60, s % 60)
}

// ── The player ───────────────────────────────────────────────────────────────

@(private = "file")
ivid_play :: proc(on: bool) {
	if on do audio_pause() // audio_player.odin
	g_ivid.playing = on
	diri_os_video_set_playing(on)
}

@(private = "file")
ivid_seek :: proc(ms: f64) {
	g_ivid.time_ms = ms
	diri_os_video_seek_ms(ms)
}

@(private = "file")
ivid_start :: proc(key: u64, path: string) {
	ivid_stop()
	cp := strings.clone_to_cstring(path, context.temp_allocator)
	if !diri_os_video_open(cp) {
		diri_os_open_url(cp) // gone, or not for this player
		return
	}
	if g_ivid.path != path {
		delete(g_ivid.path)
		g_ivid.path = strings.clone(path)
	}
	g_ivid.open, g_ivid.key = true, key
	g_ivid.w, g_ivid.h, g_ivid.time_ms, g_ivid.dur_ms = 0, 0, 0, diri_os_video_length_ms(cp)
	g_ivid.bar, g_ivid.bar_sp, g_ivid.still = {}, spring_init(0), 0
	diri_os_video_set_muted(g_ivid.muted)
	for s in g_ivid.spots do if s.key == key && s.ms > 0 do ivid_seek(s.ms)
	ivid_play(true)
}

// Closes the player, unless the large view has it.
ivid_stop :: proc() {
	if !g_ivid.open || g_ivid.lent do return
	diri_os_video_close()
	ivid_forget()
}

// The player is closed, or went to something else: the large view, on to the chat's next picture. The
// place is kept.
ivid_forget :: proc() {
	if !g_ivid.open do return
	at := g_ivid.lent ? g_zoom.vid_time_ms : g_ivid.time_ms
	spot := &g_ivid.spots[g_ivid.spot_at]
	for &s in g_ivid.spots do if s.key == g_ivid.key do spot = &s
	if spot.key != g_ivid.key do g_ivid.spot_at = (g_ivid.spot_at + 1) % len(g_ivid.spots)
	spot^ = {g_ivid.key, at < g_ivid.dur_ms - 250 ? at : 0} // played to the end: from the start
	g_ivid.open, g_ivid.lent, g_ivid.playing, g_ivid.scrubbing = false, false, false, false
}

// Something else is about to be heard (audio_player.odin).
ivid_pause :: proc() {
	if g_ivid.open && !g_ivid.lent && g_ivid.playing do ivid_play(false)
}

// The large view is about to open: another video takes the player, a picture only quiets it.
ivid_give_way :: proc(is_video: bool) {
	if !g_ivid.open || g_ivid.lent do return
	if is_video do ivid_stop()
	else do ivid_play(false)
}

// The large view has flown back to the video: it goes on here, paused as that left it.
ivid_take_back :: proc() -> bool {
	if !g_ivid.lent do return false
	g_ivid.lent = false
	g_ivid.time_ms, g_ivid.muted, g_ivid.playing = g_zoom.vid_time_ms, g_zoom.vid_muted, false
	g_ivid.bar_sp = spring_init(1)
	g_ivid.drawn = true // its slot was there this frame
	return true
}

@(private = "file")
ivid_expand :: proc(s: ^Ivid_Seen) {
	playing := g_ivid.playing
	g_ivid.lent = true
	g_ivid.scrubbing = false
	zoom_open_playing(g_ivid.path, s.key, s.r, IVID_RADIUS, s.hit)
	if !playing do zoom_video_pause()
}

// ── Each frame ───────────────────────────────────────────────────────────────

// Before any chat is drawn.
ivid_frame_begin :: proc() {
	g_ivid.seen_n = 0
	g_ivid.drawn = false
}

// The video at `r` of a reply. `uv`: its first frame in the image atlas; nil while it is being read.
// False: outside a chat, as in a Markdown file, it only looks like one.
ivid_draw :: proc(dl: ^Draw_List, r: Rect, path: string, key: u64, uv: ^[4]f32, th: ^Theme, mx, my: f32) -> (live: bool) {
	key := (key ~ g_media.pane * 0x9E3779B97F4A7C15) & ~ZOOM_KEY_KIND | ZOOM_KEY_MARKDOWN
	live = key != ZOOM_KEY_MARKDOWN && g_media.vp.w > 0
	hit := live ? rect_intersect(r, g_media.vp) : Rect{}
	if dl.clip.w < 0 || dl.clip.h < 0 do hit = {}
	else if dl.clip.w > 0 && dl.clip.h > 0 && hit.w > 0 do hit = rect_intersect(hit, dl.clip)
	in_view := hit.w > 0 && hit.h > 0
	if in_view && g_ivid.seen_n < IVID_MAX && len(path) <= len(g_ivid.seen[0].path) {
		s := &g_ivid.seen[g_ivid.seen_n]
		s.r, s.hit, s.key = r, hit, key
		s.path_n = copy(s.path[:], path)
		g_ivid.seen_n += 1
	}
	if live && g_zoom.active && g_zoom.key == key && g_zoom.path == path {
		zoom_src_at(dl, r)
		return
	}
	on := live && g_ivid.open && !g_ivid.lent && g_ivid.key == key && g_ivid.path == path
	if on && g_ivid.w > 0 {
		draw_video_rect(dl, r, IVID_RADIUS, th.border, 1.0)
	} else if uv != nil {
		draw_image_rect(dl, r, uv[0], uv[1], uv[2], uv[3], IVID_RADIUS, th.border, 1.0)
	} else {
		draw_rect(dl, r, th.hover_fill, IVID_RADIUS, th.border, 1.0)
	}
	if !on {
		if uv == nil do return
		zoom_draw_play_badge(dl, r, false)
		video_draw_length(dl, r, path)
		return
	}
	if !in_view do return
	g_ivid.drawn = true
	over := rect_contains(hit, mx, my)
	if !over || mx != g_ivid.mx || my != g_ivid.my do g_ivid.still = 0
	g_ivid.mx, g_ivid.my = mx, my
	on_bar := over && rect_contains(g_ivid.bar.bar, mx, my)
	g_ivid.bar_sp.target = g_ivid.scrubbing || !g_ivid.playing || (over && (on_bar || g_ivid.still < IVID_STILL)) ? 1 : 0
	g_ivid.bar = {}
	if a := g_ivid.bar_sp.value; a > 0.01 {
		br := Rect{r.x + IVID_BAR_INSET, r.y + r.h - IVID_BAR_H - IVID_BAR_INSET, r.w - IVID_BAR_INSET * 2, IVID_BAR_H}
		g_ivid.bar = video_bar_draw(dl, br, {g_ivid.playing || g_ivid.scrubbing && g_ivid.resume, g_ivid.muted, g_ivid.scrubbing, g_ivid.time_ms, g_ivid.dur_ms}, a, mx, my, true)
	}
	return
}

// How long a video is, in its corner.
video_draw_length :: proc(dl: ^Draw_List, r: Rect, path: string) {
	ms := diri_os_video_length_ms(strings.clone_to_cstring(path, context.temp_allocator))
	if ms <= 0 || r.w < 100 do return
	buf: [24]u8
	lbl := video_time(buf[:], ms)
	w := measure_text(lbl, 11.0, .Mono) + 12
	lr := Rect{r.x + r.w - w - 8, r.y + r.h - 28, w, 20}
	draw_rect(dl, lr, Color{0.05, 0.05, 0.07, 0.72}, 6.0)
	draw_text_center(dl, lbl, lr, 11.0, Color{1, 1, 1, 0.92}, .Mono)
}

// Once everything is drawn. True while it needs another frame.
ivid_frame_end :: proc(dt: f32) -> (anim: bool) {
	if !g_ivid.open || g_ivid.lent do return false
	if !g_ivid.drawn { // scrolled away, or another session is shown
		ivid_stop()
		return false
	}
	t, d: f64
	w, h: f32
	playing: bool
	anim = diri_os_video_poll(&t, &d, &w, &h, &playing)
	if d > 0 do g_ivid.dur_ms = d
	if w > 0 && h > 0 {
		if g_ivid.w == 0 do anim = true // the first frame takes the poster's place
		g_ivid.w, g_ivid.h = w, h
	}
	if !g_ivid.scrubbing {
		if d > 0 do g_ivid.time_ms = t
		if g_ivid.playing && !playing do anim = true // it ended: the bar comes back
		g_ivid.playing = playing
	}
	if g_ivid.playing do g_ivid.still += dt
	anim |= spring_step(&g_ivid.bar_sp, dt, 0.18)
	return
}

ivid_at :: proc(x, y: f32) -> ^Ivid_Seen {
	#reverse for &s in g_ivid.seen[:g_ivid.seen_n] do if rect_contains(s.hit, x, y) do return &s
	return nil
}

ivid_click :: proc(s: ^Ivid_Seen) {
	if g_ivid.open && g_ivid.key == s.key {
		ivid_play(!g_ivid.playing)
	} else {
		ivid_start(s.key, string(s.path[:s.path_n]))
	}
}

// A press on a video of the chat, and the drag along its timeline. `drawn_y`: drawn_hits.odin.
ivid_event :: proc(app: ^App_State, ev: Event, drawn_y: f32) -> bool {
	if g_ivid.scrubbing {
		#partial switch ev.kind {
		case .Mouse_Move:
			ivid_seek(video_track_ms(g_ivid.bar, ev.x, g_ivid.dur_ms))
			return false // the pointer has moved for the rest of the window too
		case .Mouse_Up:
			g_ivid.scrubbing = false
			if g_ivid.resume do ivid_play(true)
			return true
		}
		return false
	}
	if ev.kind != .Mouse_Down || ev.mods != 0 || g_zoom.active do return false
	x, y := ev.x, drawn_y
	s := ivid_at(x, y)
	if s == nil || layer_at(app, ev.x, ev.y) != .Sheet do return false
	b := g_ivid.bar
	if !g_ivid.open || g_ivid.key != s.key || !rect_contains(b.bar, x, y) {
		return media_press(.Inline, ev, s.key, string(s.path[:s.path_n]))
	}
	switch {
	case rect_contains(b.expand, x, y):
		ivid_expand(s)
	case rect_contains(b.mute, x, y):
		g_ivid.muted = !g_ivid.muted
		diri_os_video_set_muted(g_ivid.muted)
	case rect_contains(video_track_hit(b), x, y):
		if g_ivid.dur_ms <= 0 do break // a web video that hasn't said how long it is
		g_ivid.scrubbing, g_ivid.resume = true, g_ivid.playing
		ivid_play(false)
		ivid_seek(video_track_ms(b, x, g_ivid.dur_ms))
	case rect_contains(b.play, x, y):
		ivid_play(!g_ivid.playing)
	}
	return true
}

// Tests: a new frame of the video came since this was last asked.
ivid_test_new_frame :: proc() -> bool {
	@(static) last: u32
	n := diri_os_video_frames()
	defer last = n
	return n != last
}
