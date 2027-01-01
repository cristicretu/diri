package diri

import "base:runtime"
import "core:strings"

// A press belongs to the picture until release or until AppKit takes the drag.
// The thumbnail and inline video lists are rebuilt every frame, so keep the path
// here, not a pointer into either list.
Media_Press_Kind :: enum {None, Thumb, Inline, Large, Audio}

Media_Press :: struct {
	kind:    Media_Press_Kind,
	x, y:    f32,
	key:     u64,
	outside: bool,
	path:    [1025]u8,
	n:       int,
}

media_press :: proc(kind: Media_Press_Kind, ev: Event, key: u64, path: string) -> bool {
	p := &g_zoom.press
	if len(path) == 0 || len(path) >= len(p.path) || strings.contains(path, "\x00") do return false
	p.kind, p.x, p.y, p.key, p.outside = kind, ev.x, ev.y, key, ev.mods == MOD_CMD
	p.n = copy(p.path[:], path)
	p.path[p.n] = 0
	return true
}

media_moved :: proc(p: ^Media_Press, x, y: f32) -> bool {
	return abs(x - p.x) > PIC_CLICK || abs(y - p.y) > PIC_CLICK
}

// AppKit needs the actual mouseDragged event, before mouse moves are coalesced.
// Run between frames: starting the session can synchronously ask us about a drop.
@(export, link_name = "diri_media_drag_path")
diri_media_drag_path :: proc "c" (x, y: f32) -> cstring {
	when ODIN_OS != .Darwin do return nil
	if g_zoom.press.kind == .None do return nil
	context = runtime.default_context()
	p := &g_zoom.press
	if !media_moved(p, x, y) do return nil
	kind := p.kind
	p.kind = .None // AppKit takes the release. Even a failed drag is no longer a click.
	if !path_abs(string(p.path[:p.n])) do return nil
	file := cstring(&p.path[0])
	if diri_os_probe_path(file) != 1 do return nil
	if out := zoom_file(p.key, string(p.path[:p.n])); len(out) < len(p.path) {
		p.n = copy(p.path[:], out)
		p.path[p.n] = 0
	}
	if kind == .Large do zoom_close() // uncover the message box and sidebar
	return file
}

// `drawn_y`: drawn_hits.odin.
media_press_event :: proc(app: ^App_State, ev: Event, drawn_y: f32) -> bool {
	p := &g_zoom.press
	if p.kind == .None do return false
	#partial switch ev.kind {
	case .Mouse_Move:
		// A move without a native drag (including on Linux and Windows).
		if media_moved(p, ev.x, ev.y) do p.kind = .None
		app.mouse_x, app.mouse_y = ev.x, ev.y
		return true
	case .Mouse_Up:
		kind := p.kind
		p.kind = .None
		if media_moved(p, ev.x, ev.y) do return true
		path := string(p.path[:p.n])
		on := layer_at(app, ev.x, ev.y)
		switch kind {
		case .None:
		case .Thumb:
			if on != (p.key & ZOOM_KEY_KIND == ZOOM_KEY_WHATS_NEW ? Layer.Whats_New : Layer.Sheet) do return true
			t := zoom_thumb_at(ev.x, drawn_y)
			if t == nil || t.key != p.key || zoom_thumb_path(t) != path do return true
			// A step or reply may include a recording the player can't show, such as a browser's .webm.
			if p.outside || t.is_video && path_abs(path) && !file_is_playable_video(path) {
				_ = file_open_external(zoom_file(p.key, path))
			} else {
				zoom_open(t)
			}
		case .Inline:
			s := ivid_at(ev.x, drawn_y)
			if on == .Sheet && s != nil && s.key == p.key && string(s.path[:s.path_n]) == path do ivid_click(s)
		case .Audio:
			if on != .Sheet || audio_path_at(ev.x, drawn_y) != path do return true
			audio_toggle(path) // audio_player.odin
		case .Large:
			if on != .Zoom || g_zoom.key != p.key || g_zoom.path != path do return true
			if !g_zoom.is_video {
				pic_toggle(&g_zoom.pic, ev.x, ev.y)
			} else if g_zoom.vid_opened {
				g_zoom.vid_playing = !g_zoom.vid_playing
				diri_os_video_set_playing(g_zoom.vid_playing)
			}
		}
		return true
	case .Mouse_Down, .Right_Mouse_Down, .Middle_Click, .Scroll, .Magnify, .Resize, .Drag_Update:
		p.kind = .None
	case .Key_Down:
		if ev.key == .Escape do p.kind = .None
	}
	return false
}

// The chat's own controls are drawn over its pictures, so a press there is theirs: the find bar,
// Jump to latest, the prompts on the right and the scrollbar. `vp`: the chat's, empty when none is open.
chat_controls_at :: proc(app: ^App_State, vp: Rect, x, y: f32) -> bool {
	on_track :: proc(vp: Rect, sa: ^Scroll_Area, x, y: f32) -> bool {
		track, _, _, _, shown := scroll_area_thumb_metrics(vp, sa)
		return shown && rect_contains(track, x, y)
	}
	if g_find.open && rect_contains(g_find.bar_r, x, y) do return true
	if si := split_active_index(app); si >= 0 {
		for pi in 0 ..< app.splits[si].pane_count {
			if pvp := app.split_vis.pane_vp_rects[pi]; rect_contains(pvp, x, y) do return on_track(pvp, &app.split_vis.pane_scrolls[pi], x, y)
		}
		return false
	}
	if !rect_contains(vp, x, y) do return false
	if fam_page_on(app) do return on_track(g_fam_page.vp, &g_fam_page.scroll, x, y) // over the chat (family_zoom.odin)
	ms := &app.msg_scroller
	if ms.jump_vis_sp.value > 0.2 && rect_contains(ms.jump_btn_r, x, y) do return true
	if ms.overflowing && rect_contains(ms.rail_rect, x, y) do return true
	return (!ms.overflowing || active_skin_spec().always_scrollbars) && on_track(vp, &app.chat_scroll, x, y)
}
