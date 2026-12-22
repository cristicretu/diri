package diri

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// ATTACHMENT ZOOM
//
// Click an image attachment (in the composer or on a sent message) and it grows out of its
// thumbnail to fill the window; click anywhere, Esc or Space and it shrinks back into the same
// spot. One spring drives the rect, the corner radius and the crop together. The crop always
// matches the rect's aspect, so the square thumbnail opens up into the whole picture with no
// stretch at any frame.
//
// The atlas copy draws first; the full-size copy (shader.metal kind 14,
// mipmapped) fades in over it once decoded and is released on close. Linux and Windows have no
// full-size copy yet and show the atlas one.
//
// Thumbnails register themselves each frame (zoom_thumb) with their visible rect, so clicks hit
// what was drawn and the closing flight lands where the thumbnail is now, even after a scroll. One
// scrolled out of view isn't drawn and can't say where it is, so its place is remembered together
// with the scroll it was seen at and moves along with the list from there (zoom_src).
// ═════════════════════════════════════════════════════════════════════════════

ZOOM_MAX_THUMBS :: 32
ZOOM_KEY_COMPOSER :: u64(1) << 60
ZOOM_KEY_CHAT :: u64(2) << 60
ZOOM_KEY_WHATS_NEW :: u64(3) << 60 // whats_new.odin
ZOOM_KEY_MARKDOWN :: u64(4) << 60
ZOOM_KEY_TOOL :: u64(5) << 60 // tool_inspector.odin
ZOOM_KEY_PLUGIN :: u64(6) << 60 // plugin_view.odin
ZOOM_KEY_KIND :: u64(15) << 60
ZOOM_MARGIN :: f32(40)
ZOOM_RADIUS :: f32(8)
ZOOM_SCRIM :: f32(0.78)
ZOOM_DUR :: f32(0.38)
ZOOM_BOUNCE :: f32(0.12)

Zoom_Thumb :: struct {
	r:        Rect, // as drawn
	hit:      Rect, // r inside the clip it was drawn in
	exclude:  Rect, // a control on top of it (the composer's remove badge)
	key:      u64,
	cover:    bool, // cropped to fill r, rather than the whole image
	is_video: bool,
	radius:   f32,
	path:     [1024]u8,
	path_n:   int,
}

Attachment_Zoom :: struct {
	open:          bool, // modal: takes clicks and keys until it starts closing
	active:        bool, // drawn: open, or flying back
	is_video:      bool,
	path:          string,
	key:           u64,
	src:           Rect, // where the thumbnail was drawn last
	src_off:       f32, // its list's scroll offset then
	src_clip:      Rect, // the part of the window its list shows in; zero = all of it
	src_drawn:     bool, // this frame
	src_cover:     bool,
	src_radius:    f32,
	t:             Spring, // 0 at the thumbnail .. 1 filling the window
	hires:         Spring, // full-size copy's opacity
	reduce:        bool, // Reduce motion: fade in place instead of flying
	// Video playback & transport bar state (used only when is_video == true)
	vid_opened:    bool,
	vid_playing:   bool,
	vid_muted:     bool,
	vid_scrubbing: bool,
	vid_time_ms:   f64,
	vid_dur_ms:    f64,
	vid_w:         f32,
	vid_h:         f32,
	vid_rect:      Rect,
	vid_bar_r:     Rect,
	vid_play_r:    Rect,
	vid_scrub_r:   Rect,
	vid_mute_r:    Rect,
	cur, prev:     [ZOOM_MAX_THUMBS]Zoom_Thumb,
	cur_n:         int,
	prev_n:        int,
}

g_zoom: Attachment_Zoom

zoom_is_open :: proc() -> bool { return g_zoom.open }
zoom_is_active :: proc() -> bool { return g_zoom.active }

zoom_thumb_path :: proc(th: ^Zoom_Thumb) -> string { return string(th.path[:th.path_n]) }

// Call where a thumbnail is drawn. Returns true while that thumbnail is lifted out into the zoom
// view: draw its empty slot instead of the image.
zoom_thumb :: proc(dl: ^Draw_List, r: Rect, path: string, key: u64, cover: bool, radius: f32, exclude: Rect = {}, is_video: bool = false) -> bool {
	vis := r
	if dl.clip.w < 0 || dl.clip.h < 0 {
		vis = {}
	} else if dl.clip.w > 0 && dl.clip.h > 0 {
		vis = rect_intersect(r, dl.clip)
	}
	if vis.w > 0 && vis.h > 0 && g_zoom.cur_n < ZOOM_MAX_THUMBS && len(path) < len(g_zoom.cur[0].path) {
		t := &g_zoom.cur[g_zoom.cur_n]
		t.r, t.hit, t.exclude, t.key, t.cover, t.is_video, t.radius = r, vis, exclude, key, cover, is_video, radius
		t.path_n = copy(t.path[:], path)
		g_zoom.cur_n += 1
	}
	if g_zoom.active && key == g_zoom.key && path == g_zoom.path {
		zoom_src_at(dl, r)
		g_zoom.src_cover = cover
		g_zoom.src_radius = radius
		return true
	}
	return false
}

// The open image's thumbnail is drawn here this frame.
zoom_src_at :: proc(dl: ^Draw_List, r: Rect) {
	g_zoom.src = r
	g_zoom.src_off = zoom_scroll(g_zoom.key)
	g_zoom.src_clip = dl.clip.w >= 0 && dl.clip.h >= 0 ? dl.clip : {}
	g_zoom.src_drawn = true
}

// Last frame's thumbnail under the pointer, for the click and the hand cursor.
zoom_thumb_at :: proc(x, y: f32) -> ^Zoom_Thumb {
	for i := g_zoom.prev_n - 1; i >= 0; i -= 1 {
		t := &g_zoom.prev[i]
		if rect_contains(t.hit, x, y) && !(t.exclude.w > 0 && rect_contains(t.exclude, x, y)) do return t
	}
	return nil
}

zoom_open :: proc(t: ^Zoom_Thumb) {
	zoom_open_image(zoom_thumb_path(t), t.key, t.r, t.cover, t.radius, {}, t.is_video)
}

// Scroll offset of the list the thumbnail with this key is in; 0 for the composer, which doesn't scroll them.
zoom_scroll :: proc(key: u64) -> f32 {
	switch key & ZOOM_KEY_KIND {
	case ZOOM_KEY_CHAT:
		if pane := int(key >> 40 & 0xff); pane > 0 && pane <= MAX_SPLIT_PANES do return g_app.split_vis.pane_scrolls[pane - 1].offset
		return g_app.chat_scroll.offset
	case ZOOM_KEY_MARKDOWN, ZOOM_KEY_TOOL:
		return chat_active_scroll(&g_app).offset
	case ZOOM_KEY_WHATS_NEW:
		return g_wn.scroll
	}
	return 0
}

// Where the thumbnail is now, on screen or not.
zoom_src :: proc() -> Rect {
	r := g_zoom.src
	if !g_zoom.src_drawn do r.y += g_zoom.src_off - zoom_scroll(g_zoom.key)
	return r
}

zoom_open_image :: proc(path: string, key: u64, r: Rect, cover: bool, radius: f32, clip: Rect = {}, is_video: bool = false) {
	if g_zoom.vid_opened && (!is_video || g_zoom.path != path) {
		diri_os_video_close()
		g_zoom.vid_opened = false
	}
	if g_zoom.path != path || g_zoom.is_video != is_video {
		delete(g_zoom.path)
		g_zoom.path = strings.clone(path)
		g_zoom.hires = spring_init(0)
	}
	g_zoom.is_video = is_video
	g_zoom.key = key
	if !g_zoom.active {
		g_zoom.t = spring_init(0)
		g_zoom.reduce = false
		when !ODIN_TEST { g_zoom.reduce = diri_os_reduce_motion() }
	}
	g_zoom.src, g_zoom.src_cover, g_zoom.src_radius = r, cover, radius
	g_zoom.src_off, g_zoom.src_clip = zoom_scroll(key), clip
	g_zoom.open = true
	g_zoom.active = true
	g_zoom.t.target = 1
	g_zoom.vid_scrubbing = false
	if is_video {
		if !g_zoom.vid_opened {
			cp := strings.clone_to_cstring(path, context.temp_allocator)
			g_zoom.vid_opened = diri_os_video_open(cp)
			g_zoom.vid_time_ms = 0
			g_zoom.vid_dur_ms = 0
			g_zoom.vid_w = 0
			g_zoom.vid_h = 0
			g_zoom.vid_muted = false
			if g_zoom.vid_opened {
				diri_os_video_set_muted(false)
			}
			g_zoom.vid_playing = g_zoom.vid_opened
		} else {
			diri_os_video_set_playing(true)
			g_zoom.vid_playing = true
		}
	}
}

zoom_close :: proc() {
	g_zoom.open = false
	g_zoom.t.target = 0
	g_zoom.vid_scrubbing = false
	if g_zoom.vid_opened {
		diri_os_video_set_playing(false)
		g_zoom.vid_playing = false
	}
}

@(private = "file")
zoom_vid_seek_at_x :: proc(x: f32) {
	if !g_zoom.vid_opened || g_zoom.vid_dur_ms <= 0 || g_zoom.vid_scrub_r.w <= 1 do return
	frac := clamp((x - g_zoom.vid_scrub_r.x) / g_zoom.vid_scrub_r.w, 0.0, 1.0)
	ms := f64(frac) * g_zoom.vid_dur_ms
	g_zoom.vid_time_ms = ms
	diri_os_video_seek_ms(ms)
}

@(private = "file")
zoom_fmt_time :: proc(buf: []u8, ms: f64) -> string {
	total := max(0, int(ms / 1000.0 + 0.0001))
	mins := total / 60
	secs := total % 60
	return fmt.bprintf(buf, "%d:%02d", mins, secs)
}

// Modal while open: any click closes (for videos, clicking transport controls or the video
// interacts with playback while clicking outside or Esc closes), and nothing reaches the app
// underneath. Closed: a click on a thumbnail opens it.
zoom_event :: proc(app: ^App_State, ev: Event) -> bool {
	if !g_zoom.open do return false
	#partial switch ev.kind {
	case .Mouse_Down:
		if g_zoom.is_video && g_zoom.vid_opened {
			if g_zoom.vid_play_r.w > 0 && rect_contains(g_zoom.vid_play_r, ev.x, ev.y) {
				g_zoom.vid_playing = !g_zoom.vid_playing
				diri_os_video_set_playing(g_zoom.vid_playing)
				return true
			}
			if g_zoom.vid_mute_r.w > 0 && rect_contains(g_zoom.vid_mute_r, ev.x, ev.y) {
				g_zoom.vid_muted = !g_zoom.vid_muted
				diri_os_video_set_muted(g_zoom.vid_muted)
				return true
			}
			if g_zoom.vid_scrub_r.w > 0 && rect_contains(Rect{g_zoom.vid_scrub_r.x - 6, g_zoom.vid_scrub_r.y - 10, g_zoom.vid_scrub_r.w + 12, g_zoom.vid_scrub_r.h + 20}, ev.x, ev.y) {
				g_zoom.vid_scrubbing = true
				zoom_vid_seek_at_x(ev.x)
				return true
			}
			if g_zoom.vid_bar_r.w > 0 && rect_contains(g_zoom.vid_bar_r, ev.x, ev.y) {
				return true
			}
			if g_zoom.vid_rect.w > 0 && rect_contains(g_zoom.vid_rect, ev.x, ev.y) {
				g_zoom.vid_playing = !g_zoom.vid_playing
				diri_os_video_set_playing(g_zoom.vid_playing)
				return true
			}
		}
		zoom_close()
		return true
	case .Mouse_Move:
		if g_zoom.is_video && g_zoom.vid_scrubbing {
			zoom_vid_seek_at_x(ev.x)
			return true
		}
		return false
	case .Mouse_Up:
		g_zoom.vid_scrubbing = false
		return true
	case .Right_Mouse_Down, .Middle_Click:
		zoom_close()
		return true
	case .Key_Down:
		if g_zoom.is_video && g_zoom.vid_opened {
			if ev.key == .Escape {
				zoom_close()
			} else if ev.key == .Space {
				g_zoom.vid_playing = !g_zoom.vid_playing
				diri_os_video_set_playing(g_zoom.vid_playing)
			} else if ev.key == .Left {
				ms := max(0.0, g_zoom.vid_time_ms - 5000.0)
				g_zoom.vid_time_ms = ms
				diri_os_video_seek_ms(ms)
			} else if ev.key == .Right {
				ms := g_zoom.vid_dur_ms > 0 ? min(g_zoom.vid_dur_ms, g_zoom.vid_time_ms + 5000.0) : g_zoom.vid_time_ms + 5000.0
				g_zoom.vid_time_ms = ms
				diri_os_video_seek_ms(ms)
			}
			return true
		}
		if ev.key == .Escape || ev.key == .Space || ev.key == .Enter do zoom_close()
		return true
	case .Text:
		if g_zoom.is_video && g_zoom.vid_opened && ev.text_len == 1 {
			c := ev.text[0]
			if c == 'm' || c == 'M' {
				g_zoom.vid_muted = !g_zoom.vid_muted
				diri_os_video_set_muted(g_zoom.vid_muted)
			} else if c == ' ' {
				g_zoom.vid_playing = !g_zoom.vid_playing
				diri_os_video_set_playing(g_zoom.vid_playing)
			}
		}
		return true
	case .IME_Marked, .Scroll:
		return true
	}
	return false
}

// A press on a picture opens it. What's New's pictures sit on its sheet, all others on the
// session's: one under another layer is out of reach.
zoom_thumb_event :: proc(app: ^App_State, ev: Event, drawn_y: f32) -> bool {
	if g_zoom.open || ev.kind != .Mouse_Down || ev.mods != 0 do return false
	t := zoom_thumb_at(ev.x, drawn_y)
	if t == nil do return false
	on: Layer = t.key & ZOOM_KEY_KIND == ZOOM_KEY_WHATS_NEW ? .Whats_New : .Sheet
	if layer_at(app, ev.x, ev.y) != on do return false
	zoom_open(t)
	return true
}

zoom_hovering_thumb :: proc(x, y: f32) -> bool {
	return !g_zoom.open && zoom_thumb_at(x, y) != nil
}

zoom_hovering_control :: proc(x, y: f32) -> bool {
	if !g_zoom.open || !g_zoom.is_video || !g_zoom.vid_opened do return false
	if g_zoom.vid_scrubbing do return true
	if g_zoom.vid_play_r.w > 0 && rect_contains(g_zoom.vid_play_r, x, y) do return true
	if g_zoom.vid_mute_r.w > 0 && rect_contains(g_zoom.vid_mute_r, x, y) do return true
	if g_zoom.vid_scrub_r.w > 0 && rect_contains(Rect{g_zoom.vid_scrub_r.x - 6, g_zoom.vid_scrub_r.y - 10, g_zoom.vid_scrub_r.w + 12, g_zoom.vid_scrub_r.h + 20}, x, y) do return true
	return false
}

// Draws a restrained centered circular play glyph over video thumbnails (composer & chat).
zoom_draw_play_badge :: proc(dl: ^Draw_List, r: Rect, compact: bool, alpha: f32 = 1.0) {
	if r.w < 16 || r.h < 16 || alpha <= 0.01 do return
	diam: f32 = compact ? 18.0 : 28.0
	rad := diam * 0.5
	cx := r.x + r.w * 0.5
	cy := r.y + r.h * 0.5
	br := Rect{cx - rad, cy - rad, diam, diam}
	draw_rect(dl, br, Color{0.05, 0.05, 0.07, 0.72 * alpha}, rad, Color{1, 1, 1, 0.24 * alpha}, compact ? 0.75 : 1.0)
	pt: f32 = compact ? 8.0 : 12.0
	nudge: f32 = compact ? 0.8 : 1.2
	draw_text_center(dl, "▶", Rect{br.x + nudge, br.y, br.w, br.h}, pt, Color{1, 1, 1, 0.96 * alpha}, .Medium)
}

// Where the image sits filling the window: whole, centred, never past its natural size.
zoom_fit_rect :: proc(nat_w, nat_h, width, height: f32) -> Rect {
	aw := max(1, width - ZOOM_MARGIN * 2)
	ah := max(1, height - ZOOM_MARGIN * 2)
	s := min(1, min(aw / max(nat_w, 1), ah / max(nat_h, 1)))
	w, h := nat_w * s, nat_h * s
	return Rect{(width - w) * 0.5, (height - h) * 0.5, w, h}
}

// The centred part of the image with the same aspect as `r` (object-fit: cover), in 0..1.
zoom_crop_for :: proc(r: Rect, nat_w, nat_h: f32) -> (u0, v0, u1, v1: f32) {
	if r.w <= 0 || r.h <= 0 || nat_w <= 0 || nat_h <= 0 do return 0, 0, 1, 1
	ra := r.w / r.h
	ia := nat_w / nat_h
	if ra < ia { // rect narrower than the image: trim the sides
		k := ra / ia
		return (1 - k) * 0.5, 0, (1 + k) * 0.5, 1
	}
	k := ia / ra
	return 0, (1 - k) * 0.5, 1, (1 + k) * 0.5
}

lerp_rect :: proc(a, b: Rect, t: f32) -> Rect {
	return Rect{a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.w + (b.w - a.w) * t, a.h + (b.h - a.h) * t}
}

// Draws the zoom view over everything. Call last in the frame. Returns true while animating.
zoom_frame :: proc(dl: ^Draw_List, th: ^Theme, width, height, dt: f32, mx: f32 = -1e6, my: f32 = -1e6) -> bool {
	defer {
		g_zoom.prev = g_zoom.cur
		g_zoom.prev_n = g_zoom.cur_n
		g_zoom.cur_n = 0
		g_zoom.src_drawn = false
	}
	if !g_zoom.active do return false

	// A little give on the way out; the way back settles straight into the slot.
	moving := spring_step(&g_zoom.t, dt, ZOOM_DUR, g_zoom.open && !g_zoom.reduce ? ZOOM_BOUNCE : 0)
	// Landed once within half a point of the thumbnail. This frame still draws the image there:
	// the thumbnail was already drawn hidden, and shows itself again from the next one.
	landed := !g_zoom.open && g_zoom.t.value * max(width, height) < 0.5
	defer if landed {
		g_zoom.active = false
		g_zoom.is_video = false
		g_zoom.t = spring_init(0)
		g_zoom.vid_scrubbing = false
		g_zoom.vid_rect = {}
		g_zoom.vid_bar_r = {}
		g_zoom.vid_play_r = {}
		g_zoom.vid_scrub_r = {}
		g_zoom.vid_mute_r = {}
		_ = diri_os_zoom_image(nil, nil, nil)
		if g_zoom.vid_opened {
			diri_os_video_close()
			g_zoom.vid_opened = false
		}
		delete(g_zoom.path)
		g_zoom.path = ""
	}

	cp := strings.clone_to_cstring(g_zoom.path, context.temp_allocator)
	nat_w, nat_h, au0, av0, au1, av1: f32
	atlas_ok := diri_os_image_slot(cp, &nat_w, &nat_h, &au0, &av0, &au1, &av1) == 1 && nat_w > 0 && nat_h > 0

	vid_need_frame := false
	vid_has_frame := false
	hires: i32 = -1
	hires_ok := false
	if g_zoom.is_video {
		if g_zoom.vid_opened {
			t_ms, d_ms: f64
			vw, vh: f32
			playing: bool
			vid_need_frame = diri_os_video_poll(&t_ms, &d_ms, &vw, &vh, &playing)
			if !g_zoom.vid_scrubbing && (d_ms > 0 || t_ms > 0 || playing) do g_zoom.vid_time_ms = t_ms
			if d_ms > 0 do g_zoom.vid_dur_ms = d_ms
			if vw > 0 && vh > 0 {
				g_zoom.vid_w = vw
				g_zoom.vid_h = vh
				nat_w, nat_h = vw, vh
				vid_has_frame = true
			}
			g_zoom.vid_playing = playing
		}
		if nat_w <= 0 || nat_h <= 0 do nat_w, nat_h = 1280, 720
		if landed do vid_has_frame = false
	} else {
		hw, hh: f32
		hires = diri_os_zoom_image(cp, &hw, &hh) // 1 ready, 0 loading, -1 none (Linux and Windows: the atlas copy stays)
		hires_ok = hires == 1 && hw > 0 && hh > 0
		if hires_ok do nat_w, nat_h = hw, hh
		if landed do hires_ok = false // released below, before this frame reaches the GPU; the atlas copy is the thumbnail anyway
		g_zoom.hires.target = hires_ok ? 1 : 0
		if nat_w <= 0 || nat_h <= 0 do nat_w, nat_h = max(g_zoom.src.w, 1), max(g_zoom.src.h, 1)
		moving |= spring_step(&g_zoom.hires, dt, 0.18)
	}

	p := g_zoom.t.value
	pc := clamp(p, 0, 1)
	fit_h := g_zoom.is_video ? max(120, height - 56) : height
	dst := zoom_fit_rect(nat_w, nat_h, width, fit_h)
	src := zoom_src()
	r := g_zoom.reduce ? dst : lerp_rect(src, dst, p)
	radius := g_zoom.reduce ? ZOOM_RADIUS : g_zoom.src_radius + (ZOOM_RADIUS - g_zoom.src_radius) * pc
	img_a := g_zoom.reduce ? pc : 1
	// A thumbnail that shows the whole image keeps doing so; a cropped one opens up.
	cu0, cv0, cu1, cv1: f32 = 0, 0, 1, 1
	if g_zoom.src_cover do cu0, cv0, cu1, cv1 = zoom_crop_for(r, nat_w, nat_h)

	old_clip, old_fade := dl.clip, dl.fade
	dl.clip, dl.fade = {}, {}
	defer dl.clip, dl.fade = old_clip, old_fade

	draw_rect(dl, Rect{0, 0, width, height}, Color{0, 0, 0, ZOOM_SCRIM * pc})
	// Near the thumbnail it shows only where its list does, so one that scrolled away goes under the header with it.
	if c := g_zoom.src_clip; !g_zoom.reduce && c.w > 0 && c.h > 0 do _ = clip_push(dl, lerp_rect(c, Rect{0, 0, width, height}, pc))
	draw_shadow(dl, r, radius, 28.0, 6.0, Color{0, 0, 0, 0.28 * pc * img_a})
	if g_zoom.is_video {
		g_zoom.vid_rect = r
		// Draw poster immediately (zero black flash), then live AVPlayer Metal texture over it.
		if !vid_has_frame {
			if atlas_ok {
				du, dv := au1 - au0, av1 - av0
				draw_image_rect(dl, r, au0 + cu0 * du, av0 + cv0 * dv, au0 + cu1 * du, av0 + cv1 * dv, radius, alpha = img_a)
			} else {
				draw_rect(dl, r, Color{0.07, 0.07, 0.09, img_a}, radius)
				if !g_zoom.vid_opened && pc > 0.4 {
					lbl := att_base_name(g_zoom.path)
					draw_text_center(dl, lbl, r, 13.0, Color{0.92, 0.92, 0.94, pc}, .Medium)
				}
			}
		} else {
			draw_push(dl, Quad{
				x = r.x, y = r.y, w = r.w, h = r.h,
				r = 1, g = 1, b = 1, a = img_a,
				corner_radius = radius,
				kind = 12,
				u0 = cu0, v0 = cv0, u1 = cu1, v1 = cv1,
			})
		}

		// Minimal floating playback control capsule beneath the video while open.
		g_zoom.vid_bar_r, g_zoom.vid_play_r, g_zoom.vid_scrub_r, g_zoom.vid_mute_r = {}, {}, {}, {}
		if g_zoom.open && g_zoom.vid_opened && pc > 0.35 {
			bar_a := clamp((pc - 0.35) / 0.45, 0.0, 1.0)
			bar_w := clamp(dst.w, 260.0, min(520.0, width - 48.0))
			bar_h: f32 = 38.0
			bar_y := min(height - bar_h - 14.0, dst.y + dst.h + 12.0)
			bar_r := Rect{(width - bar_w) * 0.5, bar_y, bar_w, bar_h}
			g_zoom.vid_bar_r = bar_r
			draw_rect(dl, bar_r, Color{0.08, 0.08, 0.10, 0.88 * bar_a}, bar_h * 0.5, Color{1, 1, 1, 0.14 * bar_a}, 1.0)

			// Play / Pause button
			play_r := Rect{bar_r.x + 6.0, bar_r.y + 5.0, 28.0, 28.0}
			g_zoom.vid_play_r = play_r
			phov := rect_contains(play_r, mx, my)
			if phov do draw_rect(dl, play_r, Color{1, 1, 1, 0.12 * bar_a}, 14.0)
			pgl := g_zoom.vid_playing ? "⏸" : "▶"
			pnudge: f32 = g_zoom.vid_playing ? 0.0 : 1.0
			draw_text_center(dl, pgl, Rect{play_r.x + pnudge, play_r.y, play_r.w, play_r.h}, 11.5, Color{1, 1, 1, (phov ? 1.0 : 0.90) * bar_a}, .Medium)

			// Mute toggle on right
			mute_r := Rect{bar_r.x + bar_r.w - 34.0, bar_r.y + 5.0, 28.0, 28.0}
			g_zoom.vid_mute_r = mute_r
			mhov := rect_contains(mute_r, mx, my)
			if mhov do draw_rect(dl, mute_r, Color{1, 1, 1, 0.12 * bar_a}, 14.0)
			mcol := Color{1, 1, 1, (g_zoom.vid_muted ? 0.42 : (mhov ? 1.0 : 0.88)) * bar_a}
			draw_ui_icon(dl, .Volume_Max, mute_r.x + 14.0, mute_r.y + 14.0, 13.0, mcol)

			// Timecode ("0:02 / 0:05")
			tbuf1, tbuf2: [16]u8
			cur_s := zoom_fmt_time(tbuf1[:], g_zoom.vid_time_ms)
			dur_s := zoom_fmt_time(tbuf2[:], g_zoom.vid_dur_ms)
			tbuf3: [40]u8
			tlbl := fmt.bprintf(tbuf3[:], "%s / %s", cur_s, dur_s)
			tw := measure_text(tlbl, 11.0, .Mono)
			time_x := mute_r.x - tw - 10.0
			draw_text_centered_y(dl, tlbl, time_x, bar_r, 11.0, Color{1, 1, 1, 0.72 * bar_a}, .Mono)

			// Scrub track
			sx := play_r.x + play_r.w + 10.0
			sw := max(32.0, time_x - 12.0 - sx)
			scrub_r := Rect{sx, bar_r.y + (bar_h - 4.0) * 0.5, sw, 4.0}
			g_zoom.vid_scrub_r = scrub_r
			shov := g_zoom.vid_scrubbing || rect_contains(Rect{scrub_r.x - 4, scrub_r.y - 10, scrub_r.w + 8, 24}, mx, my)
			th_track: f32 = shov ? 5.0 : 4.0
			tr_y := bar_r.y + (bar_h - th_track) * 0.5
			draw_rect(dl, Rect{scrub_r.x, tr_y, scrub_r.w, th_track}, Color{1, 1, 1, 0.20 * bar_a}, th_track * 0.5)
			prog := g_zoom.vid_dur_ms > 0 ? clamp(f32(g_zoom.vid_time_ms / g_zoom.vid_dur_ms), 0.0, 1.0) : 0.0
			if prog > 0.001 {
				draw_rect(dl, Rect{scrub_r.x, tr_y, scrub_r.w * prog, th_track}, Color{1, 1, 1, 0.92 * bar_a}, th_track * 0.5)
			}
			if shov {
				kx := scrub_r.x + scrub_r.w * prog
				draw_rect(dl, Rect{kx - 5.0, bar_r.y + bar_h * 0.5 - 5.0, 10.0, 10.0}, Color{1, 1, 1, bar_a}, 5.0)
			}
		}
		// Always return true on the landed frame too so the next frame restores Liquid Glass + thumbnail immediately.
		return landed || moving || (g_zoom.open && vid_need_frame)
	}

	ha := g_zoom.hires.value
	if ha < 0.999 || !hires_ok { // the atlas copy until the full-size one has faded in
		if atlas_ok {
			du, dv := au1 - au0, av1 - av0
			draw_image_rect(dl, r, au0 + cu0 * du, av0 + cv0 * dv, au0 + cu1 * du, av0 + cv1 * dv, radius, alpha = img_a) // crop mapped into the atlas slot
		} else {
			draw_rect(dl, r, Color{th.surfaces[2][0], th.surfaces[2][1], th.surfaces[2][2], th.surfaces[2][3] * img_a}, radius)
		}
	}
	if hires_ok && ha > 0.001 {
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = 1, g = 1, b = 1, a = ha * img_a,
			corner_radius = radius,
			kind = 14,
			u0 = cu0, v0 = cv0, u1 = cu1, v1 = cv1,
		})
	}
	// On the landed frame, request one immediate follow-up frame so Liquid Glass + settled thumbnail restore on the next vsync.
	return landed || moving || (g_zoom.open && hires == 0) // frames while the full-size copy loads, not forever when there is none
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_zoom_crop_matches_rect_aspect :: proc(t: ^testing.T) {
	// A square thumbnail of a 2:1 image shows its middle half.
	u0, v0, u1, v1 := zoom_crop_for(Rect{0, 0, 50, 50}, 200, 100)
	testing.expect_value(t, u0, f32(0.25))
	testing.expect_value(t, u1, f32(0.75))
	testing.expect_value(t, v0, f32(0))
	testing.expect_value(t, v1, f32(1))
	// At the image's own aspect it shows all of it.
	u0, v0, u1, v1 = zoom_crop_for(Rect{0, 0, 400, 200}, 200, 100)
	testing.expect_value(t, u0, f32(0))
	testing.expect_value(t, u1, f32(1))
	// A tall image in a square trims top and bottom.
	u0, v0, u1, v1 = zoom_crop_for(Rect{0, 0, 10, 10}, 100, 400)
	testing.expect_value(t, v0, f32(0.375))
	testing.expect_value(t, v1, f32(0.625))
}

@(test)
test_zoom_fit_never_upscales :: proc(t: ^testing.T) {
	small := zoom_fit_rect(100, 50, 1000, 800)
	testing.expect_value(t, small.w, f32(100))
	testing.expect_value(t, small.x, f32(450))
	big := zoom_fit_rect(4000, 1000, 1000, 800)
	testing.expect_value(t, big.w, f32(1000 - ZOOM_MARGIN * 2))
	testing.expect_value(t, big.h, f32((1000 - ZOOM_MARGIN * 2) / 4))
}

@(test)
test_zoom_click_hits_drawn_thumb_not_its_badge :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_zoom is app-wide: every frame other tests draw resets its thumbs
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := g_zoom
	defer g_zoom = saved
	g_zoom = {}
	cap_quads: [8]Quad
	dl := Draw_List{quads = raw_data(cap_quads[:]), cap = 8, clip = Rect{0, 0, 100, 100}}
	hidden := zoom_thumb(&dl, Rect{10, 10, 40, 40}, "/x/a.png", ZOOM_KEY_COMPOSER | 0, true, 9, Rect{40, 6, 16, 16})
	testing.expect(t, !hidden)
	_ = zoom_thumb(&dl, Rect{10, 120, 40, 40}, "/x/b.png", ZOOM_KEY_COMPOSER | 1, true, 9) // clipped away
	g_zoom.prev = g_zoom.cur
	g_zoom.prev_n, g_zoom.cur_n = g_zoom.cur_n, 0
	testing.expect_value(t, g_zoom.prev_n, 1)
	testing.expect(t, zoom_thumb_at(20, 20) != nil)
	testing.expect(t, zoom_thumb_at(45, 12) == nil) // remove badge
	testing.expect(t, zoom_thumb_at(20, 130) == nil) // outside the clip

	zoom_open(zoom_thumb_at(20, 20))
	defer delete(g_zoom.path)
	testing.expect(t, g_zoom.open)
	testing.expect(t, zoom_thumb(&dl, Rect{10, 30, 40, 40}, "/x/a.png", ZOOM_KEY_COMPOSER | 0, true, 9))
	testing.expect_value(t, g_zoom.src.y, f32(30)) // follows the thumbnail
	testing.expect(t, !zoom_thumb(&dl, Rect{60, 10, 40, 40}, "/x/a.png", ZOOM_KEY_CHAT | 3, true, 9)) // same file elsewhere
}

// Atlas UVs cropped to fill `r` (object-fit: cover), for thumbnails of any aspect.
zoom_cover_uv_for :: proc(r: Rect, iw, ih, u0, v0, u1, v1: f32) -> (f32, f32, f32, f32) {
	if iw <= 0 || ih <= 0 do return u0, v0, u1, v1
	c0, d0, c1, d1 := zoom_crop_for(r, iw, ih)
	du, dv := u1 - u0, v1 - v0
	return u0 + c0 * du, v0 + d0 * dv, u0 + c1 * du, v0 + d1 * dv
}
