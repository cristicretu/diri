package diri

import "core:strings"

// Clipboard peek: a screenshot is copied in another app, the person comes back to Diri, and the
// picture is already there above the message box. Tab or a click attaches it as ⌘V would. Anything
// else (typing, Esc, ⌘V, a press elsewhere, a few seconds) puts it away, and that copy never
// comes back.
//
// When the clipboard is looked at: when the window gets the keys, and at no other time. That reads
// one number, how often the clipboard has changed. Only a new number has its kind read, and only a
// picture is opened. macOS can be set to ask the person before an app reads the clipboard; then
// nothing is read and nothing comes up (diri_os_clipboard_peek_begin). Nothing is written to disk
// until the picture is attached, and nothing about it is logged.
//
// Tab belongs to whatever else is showing that takes it: menus, "/" and "@", a suggested reply.
// While it does, the card says "Attach" and a click still works (clip_peek_tab_free).
//
// Cost: frames while it comes, goes and lands; one timed frame when its time is up; then nothing.
// Reduce Motion: it fades in place, and an attached picture is simply there.
// Linux and Windows: no picture preview.

CLIP_PEEK_START :: f64(0.5) // after the first frame
CLIP_PEEK_SEC :: f64(4.5) // on screen
CLIP_PEEK_HOLD_MAX :: f64(10) // with the pointer on it
CLIP_PEEK_LATE :: f64(1.5) // a picture that took longer than this to read has missed its moment
CLIP_PEEK_CLICK_IN :: f64(0.15) // the click that brought the window forward is not a press elsewhere
CLIP_PEEK_LAND :: f64(0.24) // from the card to its place in the box
CLIP_PEEK_LAND_MAX :: f64(1.5) // waiting there for the attached file to be read

CLIP_PEEK_PAD :: f32(6)
CLIP_PEEK_THUMB_H :: f32(40)
CLIP_PEEK_H :: CLIP_PEEK_THUMB_H + CLIP_PEEK_PAD * 2
CLIP_PEEK_R :: f32(12)
CLIP_PEEK_GAP :: f32(8) // above the box, as its menus are
CLIP_PEEK_RISE :: f32(18)

Clip_Peek_Phase :: enum u8 {
	None,
	Loading, // the picture is being read; nothing on screen
	Up,
	Leaving,
	Landing, // attached: the picture goes to its place in the box
}

Clip_Peek :: struct {
	phase:      Clip_Peek_Phase,
	key:        bool, // the window had the keys in the last frame
	started:    bool,
	drawn:      bool, // this frame
	seen:       i64, // the clipboard's change count that has had its chance
	change:     i64, // and the one this picture is of
	since:      f64, // when this phase began
	until:      f64,
	sp:         Spring,
	r, thumb_r: Rect, // as last drawn
	top:        f32, // of the box, while Up: the card leaves from there though the box has grown
	ink:        f32, // how much of the card shows, as last drawn
	tab_free:   bool,
	path:       string, // Landing: the attached file
	tile_r:     Rect, // its place in the box, this frame
	tile_ready: bool,
}

g_clip_peek: Clip_Peek

// ── When ─────────────────────────────────────────────────────────────────────

// Start of app_frame. `key`: the window has the keys.
clip_peek_frame_begin :: proc(app: ^App_State, key: bool) {
	when ODIN_OS != .Darwin do return
	g := &g_clip_peek
	came, went := key && !g.key, g.key && !key
	g.key = key
	// The box it belongs to is gone, or something covers it.
	if g.phase > .Loading && !g.drawn do clip_peek_end()
	g.drawn = false
	g.tile_r = {}
	if went do clip_peek_leave()
	if !g.started {
		// What was copied before Diri opened isn't news. Its first look at the clipboard takes 2 or 3 ms,
		// so not while the window is still coming up.
		if app.elapsed_sec > CLIP_PEEK_START || went do g.started, g.seen = true, diri_os_clipboard_change()
		return
	}
	if !came do return
	c := diri_os_clipboard_change()
	fresh := c != g.seen
	g.seen = c
	if !fresh || c < 0 || g.phase != .None || !clip_peek_welcome(app) || !diri_os_clipboard_peek_begin() do return
	g.phase, g.change, g.since = .Loading, c, app.elapsed_sec
}

// There is a box to attach to, in view, and the screen isn't being kept private.
@(private = "file")
clip_peek_welcome :: proc(app: ^App_State) -> bool {
	return layers_composer_on(app) && !layer_blocked(app, .Clip_Peek) && !app.onboarding.active && !g_ss.on &&
	       !privacy_mode_active() && !dict_active(&g_cvoice.dict) && len(app.composer_attachments) < COMPOSER_MAX_ATTACHMENTS
}

// What is on the clipboard now was pasted here, or put there by Diri.
clip_peek_seen :: proc() {
	if g_clip_peek.started do g_clip_peek.seen = diri_os_clipboard_change()
}

clip_peek_leave :: proc() {
	#partial switch g_clip_peek.phase {
	case .Loading: clip_peek_end()
	case .Up:
		g_clip_peek.phase = .Leaving
	}
}

clip_peek_end :: proc() {
	g := &g_clip_peek
	diri_os_clipboard_peek_end()
	delete(g.path)
	g^ = {key = g.key, started = g.started, drawn = g.drawn, seen = g.seen}
}

// ── Input ────────────────────────────────────────────────────────────────────

// Every event, before anything else has it: what puts the card away also does what it always does.
clip_peek_note_event :: proc(app: ^App_State, ev: Event) {
	g := &g_clip_peek
	if g.phase != .Loading && g.phase != .Up do return
	#partial switch ev.kind {
	case .Text, .IME_Marked, .Drag_Update, .Drop_Files:
		clip_peek_leave()
	case .Key_Down:
		if ev.mods == 0 && (ev.key == .Tab || ev.key == .Escape) do return // clip_peek_key
		clip_peek_leave()
	case .Mouse_Down, .Right_Mouse_Down, .Middle_Click:
		if g.phase == .Up && app.elapsed_sec - g.since > CLIP_PEEK_CLICK_IN && layer_at(app, ev.x, ev.y) != .Clip_Peek do clip_peek_leave()
	}
}

// Nothing else on screen takes Tab. `suggested`: a suggested reply is showing.
clip_peek_tab_free :: proc(app: ^App_State, suggested: bool) -> bool {
	if suggested || app.beh.overlay_count > 0 || app.mention_popup.open || g_stash.open || g_ctx_pop.open || g_acct.open || composer_secrets_popover_open() || g_fam.open || g_perm_ui.menu_open do return false
	if chat_find_is_open() || rename_active() || app.events_view.editing_appr_n > 0 || app.beh.focused_id == ID_SIDE_CHAT || dict_active(&g_cvoice.dict) do return false
	tab := Event{kind = .Key_Down, key = .Tab}
	ctx := keys_app_ctx(app)
	return keys_resolve(&g_keys, tab, ctx, .Early) == .None && keys_resolve(&g_keys, tab, ctx, .Late) == .None
}

// Tab and Esc, once the menus over the box have passed on them.
clip_peek_key :: proc(app: ^App_State, ev: Event, suggested: bool) -> bool {
	if ev.mods != 0 || !layer_is_open(app, .Clip_Peek) || layer_blocked(app, .Clip_Peek) do return false
	#partial switch ev.key {
	case .Escape:
		clip_peek_leave()
		return true
	case .Tab:
		if !clip_peek_tab_free(app, suggested) do return false
		clip_peek_attach(app)
		return true
	}
	return false
}

// A press on the card (layers.odin).
clip_peek_press :: proc(app: ^App_State) {
	if clip_peek_attach(app) && g_haptic_pointer && !g_marks_still do haptic(.Alignment) // haptics.odin
}

@(private = "file")
clip_peek_attach :: proc(app: ^App_State) -> bool {
	g := &g_clip_peek
	// Something else was copied since: attach what was shown or nothing.
	if diri_os_clipboard_change() != g.change {
		clip_peek_leave()
		return false
	}
	n := len(app.composer_attachments)
	if !composer_paste_files(app) || len(app.composer_attachments) <= n || g_marks_still {
		clip_peek_leave()
		return len(app.composer_attachments) > n
	}
	g.path = strings.clone(app.composer_attachments[len(app.composer_attachments) - 1])
	g.phase, g.since = .Landing, app.elapsed_sec
	return true
}

// ── Drawing ──────────────────────────────────────────────────────────────────

// The box's tile for `path`, before it draws its picture. True while the picture is still on its way
// there: the tile leaves it out.
clip_peek_tile :: proc(path: string, r: Rect, ready: bool) -> bool {
	g := &g_clip_peek
	if g.phase != .Landing || path != g.path do return false
	g.tile_r, g.tile_ready = r, ready
	return true
}

// After the box, over the chat. `top`: the top of the box and of what is docked on it.
clip_peek_draw :: proc(dl: ^Draw_List, app: ^App_State, box: Rect, top: f32, tab_free: bool, th: ^Theme, mx, my, dt: f32) -> (anim: bool) {
	g := &g_clip_peek
	if g.phase == .None do return false
	g.drawn = true
	now := app.elapsed_sec
	aspect, u0, v0, u1, v1: f32
	state := diri_os_clipboard_peek_tex(&aspect, &u0, &v0, &u1, &v1)
	if g.phase == .Loading && state == 0 && now - g.since < CLIP_PEEK_LATE do return false // a frame comes with the picture
	if state != 1 || (g.phase == .Loading && now - g.since >= CLIP_PEEK_LATE) {
		clip_peek_end()
		return false
	}
	if g.phase == .Loading {
		g.phase, g.since, g.until = .Up, now, now + CLIP_PEEK_SEC
		g.sp = spring_init(0)
	}

	picture :: proc(dl: ^Draw_List, r: Rect, aspect, u0, v0, u1, v1, radius, alpha: f32, th: ^Theme) {
		cu0, cv0, cu1, cv1 := zoom_cover_uv_for(r, aspect, 1, u0, v0, u1, v1)
		line := th.border; line[3] *= alpha
		draw_image_rect(dl, r, cu0, cv0, cu1, cv1, radius, line, 1, alpha)
	}

	if g.phase == .Landing {
		t := f32(clamp((now - g.since) / CLIP_PEEK_LAND, 0, 1))
		if g.tile_r.w <= 0 && now > g.since { // no place for it on screen
			clip_peek_end()
			return true
		}
		clip_peek_card(dl, app, max(0, 1 - t * 2), false, th)
		k := ease_out_cubic(t)
		picture(dl, lerp_rect(g.thumb_r, g.tile_r.w > 0 ? g.tile_r : g.thumb_r, k), aspect, u0, v0, u1, v1, 6 + 3 * k, 1, th)
		if t >= 1 && (g.tile_ready || now - g.since > CLIP_PEEK_LAND_MAX) do clip_peek_end() // from the next frame the tile draws it
		return true
	}

	hov := g.phase == .Up && rect_contains(g.r, mx, my)
	if g.phase == .Up {
		if hov do g.until = clamp(now + 1, g.until, g.since + CLIP_PEEK_HOLD_MAX)
		if now >= g.until do g.phase = .Leaving
		else do frame_wake_after(g.until - now)
	}
	g.sp.target = g.phase == .Up ? 1 : 0
	anim = spring_step(&g.sp, dt, g.phase == .Up ? 0.22 : 0.14)
	a := clamp(g.sp.value, 0, 1)
	if g.phase == .Leaving && a < 0.02 {
		clip_peek_end()
		return true
	}

	g.tab_free = tab_free
	if g.phase == .Up do g.top = top
	tw := CLIP_PEEK_THUMB_H * aspect
	w := min(CLIP_PEEK_PAD + tw + 12 + measure_text(clip_peek_label(app), 12.5, .Medium) + 16, box.w)
	g.r = {box.x, g.top - CLIP_PEEK_GAP - CLIP_PEEK_H + (g_marks_still ? 0 : (1 - a) * CLIP_PEEK_RISE), w, CLIP_PEEK_H}
	g.thumb_r = {g.r.x + CLIP_PEEK_PAD, g.r.y + CLIP_PEEK_PAD, tw, CLIP_PEEK_THUMB_H}
	clip_peek_card(dl, app, a, hov, th)
	picture(dl, g.thumb_r, aspect, u0, v0, u1, v1, skin_surface_radius(th, 2, 6), a, th)
	return anim
}

// How much of `r` the card has to itself: the new chat's question steps aside for it.
clip_peek_over :: proc(r: Rect) -> f32 {
	g := &g_clip_peek
	if g.phase <= .Loading do return 0
	near := rect_intersect(rect_inset(g.r, -16), r)
	return near.w > 0 && near.h > 0 ? g.ink : 0
}

@(private = "file")
clip_peek_label :: proc(app: ^App_State) -> string {
	return tr(app.locale, g_clip_peek.tab_free ? .Clip_Peek_Tab : .Clip_Peek_Click)
}

// The card without its picture, on the same surface as the box's menus.
@(private = "file")
clip_peek_card :: proc(dl: ^Draw_List, app: ^App_State, alpha: f32, hov: bool, th: ^Theme) {
	g := &g_clip_peek
	g.ink = alpha
	if alpha <= 0 do return
	rad := skin_surface_radius(th, 3, CLIP_PEEK_R)
	if glass_enabled() {
		tok := glass_surface_begin(dl, GLASS_ID_CLIP_PEEK, g.r, rad, alpha = alpha)
		glass_surface_end(dl, tok)
	} else if !skin_draw_popover_box(dl, g.r, th, 3, CLIP_PEEK_R, alpha, 2) {
		draw_shadow(dl, g.r, rad, 22, 8, {0, 0, 0, (th.dark ? f32(0.46) : f32(0.12)) * alpha})
		bg := surface_color(th, 4); bg[3] *= alpha
		line := th.border_strong; line[3] *= alpha
		draw_rect(dl, g.r, bg, rad, line, 1)
	}
	if hov {
		if !skin_draw_hover_row(dl, rect_inset(g.r, 1), rad, th, alpha) {
			fill := th.hover_fill; fill[3] *= alpha
			draw_rect(dl, g.r, fill, rad)
		}
	}
	ink := hov ? th.text : th.text_secondary; ink[3] *= alpha
	x := g.thumb_r.x + g.thumb_r.w + 12
	draw_text_ellipsized(dl, clip_peek_label(app), x, g.r, g.r.x + g.r.w - 12 - x, 12.5, ink, .Medium)
}
