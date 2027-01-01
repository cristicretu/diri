package diri

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// ATTACHMENT ZOOM
//
// Click an image attachment (in the composer or on a sent message) and it grows out of its
// thumbnail to fill the window; click beside it, Esc or Space and it shrinks back into the same
// spot. A file name in a chat opens the same view (file_open.odin). Pictures zoom and move
// (pic_view.odin); ← and → go through the pictures of the chat it was opened from.
// One spring drives the rect, the corner radius and the crop together. The crop always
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

ZOOM_MAX_THUMBS :: 128
ZOOM_KEY_COMPOSER :: u64(1) << 60
ZOOM_KEY_CHAT :: u64(2) << 60
ZOOM_KEY_WHATS_NEW :: u64(3) << 60 // whats_new.odin
ZOOM_KEY_MARKDOWN :: u64(4) << 60
ZOOM_KEY_TOOL :: u64(5) << 60 // tool_inspector.odin
ZOOM_KEY_LINK :: u64(6) << 60 // from a file name or a row; bit 0: it scrolls with the chat
ZOOM_KEY_STEPPED :: u64(7) << 60 // reached with ← or →: no thumbnail to go back to
ZOOM_KEY_PLUGIN :: u64(8) << 60 // plugin_view.odin
ZOOM_KEY_DIFF :: u64(9) << 60 // diff_pictures.odin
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
	top:      bool, // a tall one shows its top there, not its middle
	is_video: bool,
	radius:   f32,
	path:     [1024]u8,
	path_n:   int,
}

Zoom_Item :: struct {
	path:     string, // heap
	is_video: bool,
}

Attachment_Zoom :: struct {
	press:         Media_Press,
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
	src_top:       bool,
	src_radius:    f32,
	t:             Spring, // 0 at the thumbnail .. 1 filling the window
	hires:         Spring, // full-size copy's opacity
	reduce:        bool, // fade in place instead of flying: Reduce motion, or nowhere to fly from
	pic:           Pic_View,
	list:          [dynamic]Zoom_Item, // what ← and → go through; empty when there is only this one
	at:            int,
	copied_t:      f32,
	prev_r, next_r, copy_r, reveal_r, ext_r, close_r: Rect,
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
	vid_bar:       Video_Bar, // inline_video.odin
	cur, prev:     [ZOOM_MAX_THUMBS]Zoom_Thumb,
	cur_n:         int,
	prev_n:        int,
}

g_zoom: Attachment_Zoom

zoom_is_open :: proc() -> bool { return g_zoom.open }
zoom_is_active :: proc() -> bool { return g_zoom.active }

// The file to give away for the picture shown from `path`: Changes shows copies that don't last.
zoom_file :: proc(key: u64, path: string) -> string {
	return key & ZOOM_KEY_KIND == ZOOM_KEY_DIFF ? diff_picture_out(path) : path
}

zoom_thumb_path :: proc(th: ^Zoom_Thumb) -> string { return string(th.path[:th.path_n]) }

// Call where a thumbnail is drawn. Returns true while that thumbnail is lifted out into the zoom
// view: draw its empty slot instead of the image.
zoom_thumb :: proc(dl: ^Draw_List, r: Rect, path: string, key: u64, cover: bool, radius: f32, exclude: Rect = {}, is_video: bool = false, top: bool = false) -> bool {
	vis := r
	if dl.clip.w < 0 || dl.clip.h < 0 {
		vis = {}
	} else if dl.clip.w > 0 && dl.clip.h > 0 {
		vis = rect_intersect(r, dl.clip)
	}
	if vis.w > 0 && vis.h > 0 && g_zoom.cur_n < ZOOM_MAX_THUMBS && len(path) < len(g_zoom.cur[0].path) {
		t := &g_zoom.cur[g_zoom.cur_n]
		t.r, t.hit, t.exclude, t.key, t.cover, t.is_video, t.radius = r, vis, exclude, key, cover, is_video, radius
		t.top = top
		t.path_n = copy(t.path[:], path)
		g_zoom.cur_n += 1
	}
	if g_zoom.active && key == g_zoom.key && path == g_zoom.path {
		zoom_src_at(dl, r)
		g_zoom.src_cover, g_zoom.src_top = cover, top
		g_zoom.src_radius = radius
		return true
	}
	return false
}

// Only the focused pane has a link list. Still allow picking up a picture in the
// other pane, and keep it inside both the page's clip and the chat's viewport.
zoom_reply_thumb :: proc(dl: ^Draw_List, wi: ^Words_Interact, r: Rect, path: string, at: int, video := false) -> bool {
	if g_media.vp.w <= 0 || wi != nil && wi != &g_app.words_wi do return false
	key := code_wrap_key(at) // its place in the text: links above it scrolling away don't change it
	if key == 0 do key = u64(at) + 1
	old := clip_push(dl, g_media.vp)
	defer dl.clip = old
	return zoom_thumb(dl, r, path, ZOOM_KEY_MARKDOWN | g_media.pane << 40 | key & 0xffffffffff, false, 10, is_video = video)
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
	// In a split, a picture of a reply opens from its own pane: the arrows go through that chat.
	if si := split_active_index(&g_app); si >= 0 && t.key & ZOOM_KEY_KIND == ZOOM_KEY_MARKDOWN {
		if pi := int(t.key >> 40 & 0xff) - 1; pi >= 0 && pi != g_app.splits[si].focused do focus_split_pane(&g_app, si, pi)
	}
	zoom_open_image(zoom_thumb_path(t), t.key, t.r, t.cover, t.radius, {}, t.is_video)
	g_zoom.src_top = t.top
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
	case ZOOM_KEY_DIFF:
		return scroll_shown(&g_dv.scroll)
	case ZOOM_KEY_LINK:
		if key & 1 != 0 do return chat_active_scroll(&g_app).offset
	}
	return 0
}

// Where the thumbnail is now, on screen or not.
zoom_src :: proc() -> Rect {
	r := g_zoom.src
	if !g_zoom.src_drawn do r.y += g_zoom.src_off - zoom_scroll(g_zoom.key)
	return r
}

// Opens a file that has no thumbnail on screen, growing out of what was clicked: its name in a chat
// (`scrolls`: `from` moves with it). An empty `from` fades it in.
zoom_open_file :: proc(path: string, from: Rect, scrolls: bool) {
	vid := file_is_video_path(path)
	zoom_open_image(path, ZOOM_KEY_LINK | (scrolls ? 1 : 0), from, true, 4, {}, vid)
	if from.w <= 0 do g_zoom.reduce = true
}

// ── The other pictures of the same chat ──────────────────────────────────────

@(private = "file")
zoom_list_clear :: proc() {
	for it in g_zoom.list do delete(it.path, runtime.heap_allocator())
	clear(&g_zoom.list)
	g_zoom.at = 0
}

@(private = "file")
zoom_list_add :: proc(path: string) {
	vid := file_is_playable_video(path)
	if !vid && !attachment_is_image(path) && !file_is_image_path(path) do return
	if file_is_pdf_path(path) do return
	for it in g_zoom.list do if it.path == path do return
	if g_zoom.list.allocator.procedure == nil do g_zoom.list.allocator = runtime.heap_allocator()
	append(&g_zoom.list, Zoom_Item{strings.clone(path, runtime.heap_allocator()), vid})
}

// Every "![…](address)" in `text` that is there, by the path the chat shows it from (media_paths.odin).
@(private = "file")
zoom_list_add_replies :: proc(text: string) {
	text := text
	for line in strings.split_lines_iterator(&text) {
		s := line
		for {
			i := strings.index(s, "![")
			if i < 0 do break
			_, url, end, ok := media_md_at(s[i:])
			s = s[i + (ok ? end : 2):]
			if !ok do continue
			if path, found := media_path(url); found do zoom_list_add(path)
		}
	}
}

// What ← and → go through: the composer's attachments for one of those, else what the open chat
// shows, top to bottom. Nothing when this picture isn't one of them.
@(private = "file")
zoom_list_build :: proc(app: ^App_State, path: string, key: u64) {
	zoom_list_clear()
	switch key & ZOOM_KEY_KIND {
	case ZOOM_KEY_COMPOSER:
		for a in app.composer_attachments do zoom_list_add(a)
	case ZOOM_KEY_CHAT, ZOOM_KEY_MARKDOWN, ZOOM_KEY_LINK:
		st := app_active_store_thread(app)
		if st == nil do return
		media := g_media
		defer g_media = media
		g_media = media_chat(st)
		for &m in st.messages {
			for a in m.attachments do zoom_list_add(a)
			if !m.from_user do zoom_list_add_replies(m.text)
		}
	case ZOOM_KEY_TOOL:
		if st := app_active_store_thread(app); st != nil do for p in step_media_of_reply(st, path) do zoom_list_add(p) // step_media.odin
	}
	for it, i in g_zoom.list do if it.path == path {
		g_zoom.at = i
		if len(g_zoom.list) > 1 do return
	}
	zoom_list_clear()
}

zoom_step :: proc(dir: int) {
	n := len(g_zoom.list)
	if n < 2 do return
	at := (g_zoom.at + dir + n) %% n
	it := g_zoom.list[at]
	g_zoom.at = at
	zoom_show(it.path, ZOOM_KEY_STEPPED, it.is_video)
	g_zoom.reduce = true
}

zoom_open_image :: proc(path: string, key: u64, r: Rect, cover: bool, radius: f32, clip: Rect = {}, is_video: bool = false) {
	zoom_list_build(&g_app, path, key)
	g_zoom.src, g_zoom.src_cover, g_zoom.src_top, g_zoom.src_radius = r, cover, false, radius
	g_zoom.src_off, g_zoom.src_clip = zoom_scroll(key), clip
	if !g_zoom.active {
		g_zoom.t = spring_init(0)
		g_zoom.reduce = false
		when !ODIN_TEST { g_zoom.reduce = diri_os_reduce_motion() }
	}
	zoom_show(path, key, is_video)
}

@(private = "file")
zoom_show :: proc(path: string, key: u64, is_video: bool) {
	g_zoom.press.kind = .None
	ivid_give_way(is_video) // a video playing in the chat (inline_video.odin)
	if g_zoom.vid_opened && (!is_video || g_zoom.path != path) {
		diri_os_video_close()
		ivid_forget()
		g_zoom.vid_opened = false
	}
	if g_zoom.path != path || g_zoom.is_video != is_video {
		delete(g_zoom.path)
		g_zoom.path = strings.clone(path)
		g_zoom.hires = spring_init(0)
	}
	g_zoom.is_video = is_video
	g_zoom.key = key
	pic_reset(&g_zoom.pic)
	g_zoom.copied_t = 0
	g_zoom.open = true
	g_zoom.active = true
	g_zoom.t.target = 1
	g_zoom.vid_scrubbing = false
	if is_video {
		audio_pause() // audio_player.odin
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

// Opens the video playing in the chat (inline_video.odin) where it is: the same player, handed over and,
// once this has closed, back.
zoom_open_playing :: proc(path: string, key: u64, r: Rect, radius: f32, clip: Rect) {
	delete(g_zoom.path)
	g_zoom.path = strings.clone(path)
	g_zoom.is_video, g_zoom.vid_opened = true, true
	g_zoom.hires = spring_init(0)
	g_zoom.vid_time_ms, g_zoom.vid_dur_ms = g_ivid.time_ms, g_ivid.dur_ms
	g_zoom.vid_w, g_zoom.vid_h, g_zoom.vid_muted = g_ivid.w, g_ivid.h, g_ivid.muted
	zoom_open_image(path, key, r, false, radius, clip, true)
}

zoom_video_pause :: proc() {
	g_zoom.vid_playing = false
	diri_os_video_set_playing(false)
}

zoom_close :: proc() {
	g_zoom.press.kind = .None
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
	if !g_zoom.vid_opened || g_zoom.vid_dur_ms <= 0 || g_zoom.vid_bar.track.w <= 1 do return
	ms := video_track_ms(g_zoom.vid_bar, x, g_zoom.vid_dur_ms)
	g_zoom.vid_time_ms = ms
	diri_os_video_seek_ms(ms)
}

// The controls over the picture. True when the press was on one.
@(private = "file")
zoom_press_control :: proc(x, y: f32) -> bool {
	z := &g_zoom
	switch {
	case rect_contains(z.prev_r, x, y):   zoom_step(-1)
	case rect_contains(z.next_r, x, y):   zoom_step(1)
	case rect_contains(z.copy_r, x, y):   zoom_copy()
	case rect_contains(z.reveal_r, x, y): file_act_run(.Reveal, zoom_file(z.key, z.path))
	case rect_contains(z.ext_r, x, y):    _ = file_open_external(zoom_file(z.key, z.path))
	case rect_contains(z.close_r, x, y):  zoom_close()
	case:                                 return false
	}
	return true
}

@(private = "file")
zoom_copy :: proc() {
	if g_zoom.is_video || !file_copy_picture(zoom_file(g_zoom.key, g_zoom.path)) do return
	g_zoom.copied_t = 1.4
}

// Modal while open, and nothing reaches the app underneath. A click on a picture zooms, one on a
// video plays or pauses it, one beside either closes. Closed: a click on a thumbnail opens it.
zoom_event :: proc(app: ^App_State, ev: Event) -> bool {
	if !g_zoom.open do return false
	#partial switch ev.kind {
	case .Mouse_Down:
		if zoom_press_control(ev.x, ev.y) do return true
		// Once magnified, dragging pans as in Files. Option still picks up the file.
		when ODIN_OS == .Darwin {
			if !g_zoom.is_video && (!pic_zoomed(&g_zoom.pic) || ev.mods & MOD_ALT != 0) && pic_hit(&g_zoom.pic, ev.x, ev.y) && path_abs(g_zoom.path) {
				return media_press(.Large, ev, g_zoom.key, g_zoom.path)
			}
		}
		if !g_zoom.is_video && pic_event(&g_zoom.pic, ev) do return true
		if g_zoom.is_video && g_zoom.vid_opened {
			if g_zoom.vid_bar.play.w > 0 && rect_contains(g_zoom.vid_bar.play, ev.x, ev.y) {
				g_zoom.vid_playing = !g_zoom.vid_playing
				diri_os_video_set_playing(g_zoom.vid_playing)
				return true
			}
			if g_zoom.vid_bar.mute.w > 0 && rect_contains(g_zoom.vid_bar.mute, ev.x, ev.y) {
				g_zoom.vid_muted = !g_zoom.vid_muted
				diri_os_video_set_muted(g_zoom.vid_muted)
				return true
			}
			if rect_contains(video_track_hit(g_zoom.vid_bar), ev.x, ev.y) {
				g_zoom.vid_scrubbing = true
				zoom_vid_seek_at_x(ev.x)
				return true
			}
			if g_zoom.vid_bar.bar.w > 0 && rect_contains(g_zoom.vid_bar.bar, ev.x, ev.y) {
				return true
			}
		}
		if g_zoom.is_video && g_zoom.vid_rect.w > 0 && rect_contains(g_zoom.vid_rect, ev.x, ev.y) {
			return media_press(.Large, ev, g_zoom.key, g_zoom.path)
		}
		zoom_close()
		return true
	case .Mouse_Move:
		if g_zoom.is_video && g_zoom.vid_scrubbing {
			zoom_vid_seek_at_x(ev.x)
			return true
		}
		return !g_zoom.is_video && pic_event(&g_zoom.pic, ev)
	case .Mouse_Up:
		if !g_zoom.is_video do _ = pic_event(&g_zoom.pic, ev)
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
		if !g_zoom.is_video && pic_event(&g_zoom.pic, ev) do return true
		#partial switch ev.key {
		case .Escape, .Space, .Enter: zoom_close()
		case .Left, .Up:              zoom_step(-1)
		case .Right, .Down:           zoom_step(1)
		case .C:                      if ev.mods & (MOD_CMD | MOD_CTRL) != 0 do zoom_copy()
		}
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
	case .Scroll, .Magnify:
		if !g_zoom.is_video do _ = pic_event(&g_zoom.pic, ev)
		return true
	case .IME_Marked:
		return true
	}
	return false
}

// Only the top layer takes the press. Wait for release before opening the picture (media_drag.odin).
zoom_thumb_event :: proc(app: ^App_State, ev: Event, drawn_y: f32) -> bool {
	if g_zoom.open || ev.kind != .Mouse_Down || (ev.mods != 0 && ev.mods != MOD_CMD) do return false
	t := zoom_thumb_at(ev.x, drawn_y)
	if t == nil do return false
	on: Layer = t.key & ZOOM_KEY_KIND == ZOOM_KEY_WHATS_NEW ? .Whats_New : .Sheet
	if layer_at(app, ev.x, ev.y) != on do return false
	return media_press(.Thumb, ev, t.key, zoom_thumb_path(t))
}

zoom_hovering_thumb :: proc(x, y: f32) -> bool {
	return !g_zoom.open && zoom_thumb_at(x, y) != nil
}

zoom_hovering_control :: proc(x, y: f32) -> bool {
	if !g_zoom.open do return false
	for r in ([]Rect{g_zoom.prev_r, g_zoom.next_r, g_zoom.copy_r, g_zoom.reveal_r, g_zoom.ext_r, g_zoom.close_r}) do if rect_contains(r, x, y) do return true
	if !g_zoom.open || !g_zoom.is_video || !g_zoom.vid_opened do return false
	if g_zoom.vid_scrubbing do return true
	if g_zoom.vid_bar.play.w > 0 && rect_contains(g_zoom.vid_bar.play, x, y) do return true
	if g_zoom.vid_bar.mute.w > 0 && rect_contains(g_zoom.vid_bar.mute, x, y) do return true
	if rect_contains(video_track_hit(g_zoom.vid_bar), x, y) do return true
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

// Where the image sits filling the window: whole, centred, never past its natural size, or `grow` times it.
zoom_fit_rect :: proc(nat_w, nat_h, width, height: f32, grow: f32 = 1) -> Rect {
	aw := max(1, width - ZOOM_MARGIN * 2)
	ah := max(1, height - ZOOM_MARGIN * 2)
	s := min(grow, min(aw / max(nat_w, 1), ah / max(nat_h, 1)))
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
		diff_picture_end_frame()
		g_zoom.prev = g_zoom.cur
		g_zoom.prev_n = g_zoom.cur_n
		g_zoom.cur_n = 0
		g_zoom.src_drawn = false
	}
	if !g_zoom.active {
		fv_hires_settle() // file_view.odin: the Files pane may be using the full-size copy
		return false
	}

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
		g_zoom.vid_bar = {}
		zoom_list_clear()
		pic_reset(&g_zoom.pic)
		_ = diri_os_zoom_image(nil, nil, nil)
		if g_zoom.vid_opened {
			if !ivid_take_back() do diri_os_video_close()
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
		if landed && !g_ivid.lent do vid_has_frame = false
	} else {
		hw, hh: f32
		hires = diri_os_zoom_image(cp, &hw, &hh) // 1 ready, 0 loading, -1 none (Windows: the atlas copy stays)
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
	// Even a tiny icon should grow from its (up to 2×) diff thumbnail.
	diff := g_zoom.key & ZOOM_KEY_KIND == ZOOM_KEY_DIFF
	grow := diff ? f32(4) : (g_zoom.is_video ? 2 : 1)
	dst := zoom_fit_rect(nat_w, nat_h, width, fit_h, grow)
	if !g_zoom.is_video {
		pic_anim: bool
		dst, pic_anim = pic_frame(&g_zoom.pic, Rect{0, 0, width, height}, dst, nat_w, dt)
		moving |= pic_anim
	}
	g_zoom.prev_r, g_zoom.next_r, g_zoom.copy_r, g_zoom.reveal_r, g_zoom.ext_r, g_zoom.close_r = {}, {}, {}, {}, {}, {}
	defer if g_zoom.open && pc > 0.35 do moving |= zoom_draw_controls(dl, width, height, clamp((pc - 0.35) / 0.45, 0, 1), dt, mx, my)
	src := zoom_src()
	r := g_zoom.reduce ? dst : lerp_rect(src, dst, p)
	radius := g_zoom.reduce ? ZOOM_RADIUS : g_zoom.src_radius + (ZOOM_RADIUS - g_zoom.src_radius) * pc
	img_a := g_zoom.reduce ? pc : 1
	// A thumbnail that shows the whole image keeps doing so; a cropped one opens up.
	cu0, cv0, cu1, cv1: f32 = 0, 0, 1, 1
	if g_zoom.src_cover do cu0, cv0, cu1, cv1 = zoom_crop_for(r, nat_w, nat_h)
	if g_zoom.src_top do cv0, cv1 = cv0 * g_zoom.t.value, cv1 - cv0 * (1 - g_zoom.t.value)

	old_clip, old_fade := dl.clip, dl.fade
	dl.clip, dl.fade = {}, {}
	defer dl.clip, dl.fade = old_clip, old_fade

	draw_rect(dl, Rect{0, 0, width, height}, Color{0, 0, 0, ZOOM_SCRIM * pc})
	// Near the thumbnail it shows only where its list does, so one that scrolled away goes under the header with it.
	if c := g_zoom.src_clip; !g_zoom.reduce && c.w > 0 && c.h > 0 do _ = clip_push(dl, lerp_rect(c, Rect{0, 0, width, height}, pc))
	if diff do radius = 0
	draw_shadow(dl, r, radius, 28.0, 6.0, Color{0, 0, 0, 0.28 * pc * img_a})
	if diff do diff_picture_backdrop(dl, th, r, img_a)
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
		g_zoom.vid_bar = {}
		if g_zoom.open && g_zoom.vid_opened && pc > 0.35 {
			bar_a := clamp((pc - 0.35) / 0.45, 0.0, 1.0)
			bar_w := clamp(dst.w, 260.0, min(520.0, width - 48.0))
			bar_h: f32 = 38.0
			bar_y := min(height - bar_h - 14.0, dst.y + dst.h + 12.0)
			bar_r := Rect{(width - bar_w) * 0.5, bar_y, bar_w, bar_h}
			g_zoom.vid_bar = video_bar_draw(dl, bar_r, {g_zoom.vid_playing, g_zoom.vid_muted, g_zoom.vid_scrubbing, g_zoom.vid_time_ms, g_zoom.vid_dur_ms}, bar_a, mx, my, false)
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

// The name and what can be done with it along the top; ‹ and › at the sides when there are more.
@(private = "file")
zoom_draw_controls :: proc(dl: ^Draw_List, width, height, a, dt, mx, my: f32) -> (anim: bool) {
	z := &g_zoom
	old_clip := dl.clip
	dl.clip = {}
	defer dl.clip = old_clip
	// Legible over a picture zoomed to run under them, and over what shows through the scrim.
	backing :: proc(dl: ^Draw_List, r: Rect, a: f32) {
		if a > 0.01 do draw_rect(dl, r, Color{0.06, 0.06, 0.07, 0.9 * a}, r.h * 0.5)
	}
	button :: proc(dl: ^Draw_List, r: Rect, icon: UI_Icon, size, a, mx, my: f32, label: string, key := "") {
		hov := rect_contains(r, mx, my)
		if hov do draw_rect(dl, r, Color{1, 1, 1, 0.14 * a}, r.h * 0.5)
		draw_ui_icon(dl, icon, r.x + r.w * 0.5, r.y + r.h * 0.5, size, Color{1, 1, 1, (hov ? 1 : 0.78) * a})
		tip_hov(hov, r, label, key)
	}
	S :: f32(28)
	y := f32(6)
	remote := strings.contains(z.path, "://")
	right := width - chrome_right_lane() // off macOS the window's own buttons stay on top, in the corner
	x := right - 10 - S
	z.close_r = Rect{x, y, S, S}
	x -= S + 2
	z.ext_r = Rect{x, y, S, S}
	if !remote {
		x -= S + 2
		z.reveal_r = Rect{x, y, S, S}
	}
	if !z.is_video && !remote && HAS_COPY_PICTURE {
		x -= S + 2
		z.copy_r = Rect{x, y, S, S}
	}
	backing(dl, Rect{x - 3, y - 3, right - 7 - x, S + 6}, a)
	if z.copied_t > 0 {
		z.copied_t = max(0, z.copied_t - dt)
		anim = true
	}
	if z.copy_r.w > 0 do button(dl, z.copy_r, z.copied_t > 0 ? .Check : .Copy_01, 14, a, mx, my, tip_tr(.Tip_Copy_Picture), "⌘C")
	if z.reveal_r.w > 0 do button(dl, z.reveal_r, .Folder, 14, a, mx, my, tip_tr(.Ctx_Show_In_Folder))
	button(dl, z.ext_r, .Link_External_01, 14, a, mx, my, tip_tr(remote ? .Tip_Open_External : .Tip_Open_Default_App))
	button(dl, z.close_r, .X_Close, 14, a, mx, my, tip_tr(.Tip_Close), "Esc")

	name := att_base_name(z.path)
	count := len(z.list) > 1 ? fmt.tprintf("%d / %d", z.at + 1, len(z.list)) : ""
	cw := len(count) > 0 ? measure_text(count, 12.5, .Tabular) + 10 : 0
	// Clear of the buttons on both sides, so it stays in the middle.
	room := max(40, width - 2 * (width - x + 16) - cw)
	nw := min(measure_text(name, 12.5, .Medium) + 1, room)
	tr := Rect{(width - nw - cw) * 0.5, y, nw + cw, S}
	backing(dl, Rect{tr.x - 14, y - 3, tr.w + 28, S + 6}, a)
	draw_text_ellipsized(dl, name, tr.x, tr, nw, 12.5, Color{1, 1, 1, 0.92 * a}, .Medium)
	if cw > 0 do draw_text_centered_y(dl, count, tr.x + nw + 10, tr, 12.5, Color{1, 1, 1, 0.6 * a}, .Tabular)

	if len(z.list) > 1 {
		B :: f32(36)
		z.prev_r = Rect{10, (height - B) * 0.5, B, B}
		z.next_r = Rect{width - 10 - B, (height - B) * 0.5, B, B}
		backing(dl, z.prev_r, a)
		backing(dl, z.next_r, a)
		keys := !z.is_video
		button(dl, z.prev_r, .Chevron_Left, 18, a, mx, my, tip_tr(.Tip_Previous), keys ? "←" : "")
		button(dl, z.next_r, .Chevron_Right, 18, a, mx, my, tip_tr(.Tip_Next), keys ? "→" : "")
	}
	return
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
	saved := new(Attachment_Zoom)
	saved^ = g_zoom
	defer {
		g_zoom = saved^
		free(saved)
	}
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
