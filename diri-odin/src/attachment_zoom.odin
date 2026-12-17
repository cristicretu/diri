package diri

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
ZOOM_KEY_KIND :: u64(15) << 60
ZOOM_MARGIN :: f32(40)
ZOOM_RADIUS :: f32(8)
ZOOM_SCRIM :: f32(0.78)
ZOOM_DUR :: f32(0.38)
ZOOM_BOUNCE :: f32(0.12)

Zoom_Thumb :: struct {
	r:       Rect, // as drawn
	hit:     Rect, // r inside the clip it was drawn in
	exclude: Rect, // a control on top of it (the composer's remove badge)
	key:     u64,
	cover:   bool, // cropped to fill r, rather than the whole image
	radius:  f32,
	path:    [1024]u8,
	path_n:  int,
}

Attachment_Zoom :: struct {
	open:       bool, // modal: takes clicks and keys until it starts closing
	active:     bool, // drawn: open, or flying back
	path:       string,
	key:        u64,
	src:        Rect, // where the thumbnail was drawn last
	src_off:    f32, // its list's scroll offset then
	src_clip:   Rect, // the part of the window its list shows in; zero = all of it
	src_drawn:  bool, // this frame
	src_cover:  bool,
	src_radius: f32,
	t:          Spring, // 0 at the thumbnail .. 1 filling the window
	hires:      Spring, // full-size copy's opacity
	reduce:     bool, // Reduce motion: fade in place instead of flying
	cur, prev:  [ZOOM_MAX_THUMBS]Zoom_Thumb,
	cur_n:      int,
	prev_n:     int,
}

g_zoom: Attachment_Zoom

zoom_is_open :: proc() -> bool { return g_zoom.open }

zoom_thumb_path :: proc(th: ^Zoom_Thumb) -> string { return string(th.path[:th.path_n]) }

// Call where a thumbnail is drawn. Returns true while that thumbnail is lifted out into the zoom
// view: draw its empty slot instead of the image.
zoom_thumb :: proc(dl: ^Draw_List, r: Rect, path: string, key: u64, cover: bool, radius: f32, exclude: Rect = {}) -> bool {
	vis := r
	if dl.clip.w < 0 || dl.clip.h < 0 {
		vis = {}
	} else if dl.clip.w > 0 && dl.clip.h > 0 {
		vis = rect_intersect(r, dl.clip)
	}
	if vis.w > 0 && vis.h > 0 && g_zoom.cur_n < ZOOM_MAX_THUMBS && len(path) < len(g_zoom.cur[0].path) {
		t := &g_zoom.cur[g_zoom.cur_n]
		t.r, t.hit, t.exclude, t.key, t.cover, t.radius = r, vis, exclude, key, cover, radius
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
	zoom_open_image(zoom_thumb_path(t), t.key, t.r, t.cover, t.radius)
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

zoom_open_image :: proc(path: string, key: u64, r: Rect, cover: bool, radius: f32, clip: Rect = {}) {
	if g_zoom.path != path {
		delete(g_zoom.path)
		g_zoom.path = strings.clone(path)
		g_zoom.hires = spring_init(0)
	}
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
}

zoom_close :: proc() {
	g_zoom.open = false
	g_zoom.t.target = 0
}

// Modal while open: any click closes, Esc / Space / Return close, and nothing reaches the app
// underneath. Closed: a click on a thumbnail opens it.
zoom_event :: proc(app: ^App_State, ev: Event) -> bool {
	if !g_zoom.open do return false
	#partial switch ev.kind {
	case .Mouse_Down, .Right_Mouse_Down, .Middle_Click:
		zoom_close()
		return true
	case .Key_Down:
		if ev.key == .Escape || ev.key == .Space || ev.key == .Enter do zoom_close()
		return true
	case .Text, .IME_Marked, .Scroll, .Mouse_Up:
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
zoom_frame :: proc(dl: ^Draw_List, th: ^Theme, width, height, dt: f32) -> bool {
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
		g_zoom.t = spring_init(0)
		_ = diri_os_zoom_image(nil, nil, nil)
		delete(g_zoom.path)
		g_zoom.path = ""
	}

	cp := strings.clone_to_cstring(g_zoom.path, context.temp_allocator)
	nat_w, nat_h, au0, av0, au1, av1: f32
	atlas_ok := diri_os_image_slot(cp, &nat_w, &nat_h, &au0, &av0, &au1, &av1) == 1 && nat_w > 0 && nat_h > 0
	hw, hh: f32
	hires := diri_os_zoom_image(cp, &hw, &hh) // 1 ready, 0 loading, -1 none (Linux and Windows: the atlas copy stays)
	hires_ok := hires == 1 && hw > 0 && hh > 0
	if hires_ok do nat_w, nat_h = hw, hh
	if landed do hires_ok = false // released below, before this frame reaches the GPU; the atlas copy is the thumbnail anyway
	g_zoom.hires.target = hires_ok ? 1 : 0
	if nat_w <= 0 || nat_h <= 0 do nat_w, nat_h = max(g_zoom.src.w, 1), max(g_zoom.src.h, 1)
	moving |= spring_step(&g_zoom.hires, dt, 0.18)

	p := g_zoom.t.value
	pc := clamp(p, 0, 1)
	dst := zoom_fit_rect(nat_w, nat_h, width, height)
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
	return !landed && (moving || g_zoom.open && hires == 0) // frames while the full-size copy loads, not forever when there is none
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
	g_zoom.prev, g_zoom.prev_n, g_zoom.cur_n = g_zoom.cur, g_zoom.cur_n, 0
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
