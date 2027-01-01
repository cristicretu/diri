package diri

// Inline Chat Card + Chaptered QA Video Player Modal (`ID_RECORDING_MODAL`).
//
// Renders `![Title](diri-recording://<id>)` right inside chat messages as a
// compact preview card with pass/fail counts, chapter micro-bar, and play
// button. Clicking opens a native Metal-accelerated AVPlayer modal with
// segmented chapter scrubbing, floating chapter/check pills, chapter looping,
// playback speed toggle, and a scrollable clickable test sidebar.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

CUA_REC_PREFIX :: "diri-recording://"

Cua_Rec_Check :: struct {
	label:  string,
	at_ms:  f64,
	status: string, // "passed" | "failed" | "info"
}

Cua_Rec_Chapter :: struct {
	title:    string,
	start_ms: f64,
	end_ms:   f64,
	status:   string, // "passed" | "failed" | "info"
	checks:   [dynamic]Cua_Rec_Check,
}

Cua_Rec_Manifest :: struct {
	loaded:      bool,
	valid:       bool,
	id:          string,
	title:       string,
	summary:     string,
	video:       string,
	poster:      string,
	duration_ms: f64,
	width:       f32,
	height:      f32,
	passed:      int,
	failed:      int,
	chapters:    [dynamic]Cua_Rec_Chapter,
}

CUA_REC_CACHE_CAP :: 16

Cua_Rec_Cache :: struct {
	entries: [CUA_REC_CACHE_CAP]Cua_Rec_Manifest,
	count:   int,
	next:    int,
}

Cua_Rec_Modal_Hit :: struct {
	r:        Rect,
	seek_ms:  f64,
	chap_idx: int,
}

Cua_Rec_Modal :: struct {
	open:          bool,
	rec_id:        string,
	cur_ms:        f64,
	dur_ms:        f64,
	vid_w:         f32,
	vid_h:         f32,
	playing:       bool,
	rate_idx:      int, // 0=1x, 1=1.5x, 2=2x
	loop_chapter:  bool,
	sidebar_scroll: f32,
	sidebar_max:    f32,

	// Interactive hit rects updated on draw
	dlg_r:        Rect,
	close_r:      Rect,
	video_r:      Rect,
	scrub_r:      Rect,
	prev_r:       Rect,
	play_r:       Rect,
	next_r:       Rect,
	loop_r:       Rect,
	speed_r:      Rect,
	reveal_r:     Rect,
	sidebar_r:    Rect,
	seg_hits:     [64]Cua_Rec_Modal_Hit,
	seg_n:        int,
	item_hits:    [256]Cua_Rec_Modal_Hit,
	item_n:       int,
}

g_cua_rec_cache: Cua_Rec_Cache
g_cua_rec_modal: Cua_Rec_Modal

@(rodata) CUA_REC_RATES := [3]f32{1.0, 1.5, 2.0}
@(rodata) CUA_REC_RATE_LABELS := [3]string{"1x", "1.5x", "2x"}

// ── Manifest Loading & Caching ───────────────────────────────────────────────

cua_rec_free_manifest :: proc(m: ^Cua_Rec_Manifest) {
	delete(m.id)
	delete(m.title)
	delete(m.summary)
	delete(m.video)
	delete(m.poster)
	for &ch in m.chapters {
		delete(ch.title)
		delete(ch.status)
		for ck in ch.checks {
			delete(ck.label)
			delete(ck.status)
		}
		delete(ch.checks)
	}
	delete(m.chapters)
	m^ = {}
}

@(private = "file")
cua_rec_valid_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 128 || id[0] == '.' || strings.contains(id, "..") do return false
	for i := 0; i < len(id); i += 1 {
		c := id[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_'
		if !ok do return false
	}
	return true
}

@(private = "file")
cua_rec_root :: proc(allocator := context.temp_allocator) -> string {
	if env := os.get_env("DIRI_CUA_RECORDINGS_DIR", context.temp_allocator); len(env) > 0 {
		return strings.clone(env, allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return ""
	return fmt.aprintf("%s/.diri-odin/recordings", home, allocator = allocator)
}

@(private = "file")
cua_rec_jf64 :: proc(obj: json.Object, key: string, def: f64 = 0) -> f64 {
	v, ok := obj[key]
	if !ok do return def
	#partial switch x in v {
	case json.Float:   return x
	case json.Integer: return f64(x)
	}
	return def
}

cua_rec_parse_manifest :: proc(bytes: []u8, fallback_id: string) -> (m: Cua_Rec_Manifest, ok: bool) {
	val, perr := json.parse(bytes, allocator = context.temp_allocator)
	if perr != .None do return {}, false
	obj, is_o := val.(json.Object)
	if !is_o do return {}, false

	m.loaded = true
	m.valid = true
	m.id = strings.clone(json_obj_str(obj, "id", fallback_id))
	m.title = strings.clone(json_obj_str(obj, "title", "Recording"))
	m.summary = strings.clone(json_obj_str(obj, "summary", ""))
	m.video = strings.clone(json_obj_str(obj, "video", ""))
	m.poster = strings.clone(json_obj_str(obj, "poster", ""))
	m.duration_ms = max(100.0, cua_rec_jf64(obj, "duration_ms", 1000.0))
	m.width = f32(max(160.0, cua_rec_jf64(obj, "width", 1280.0)))
	m.height = f32(max(90.0, cua_rec_jf64(obj, "height", 720.0)))
	m.passed = int(cua_rec_jf64(obj, "passed", 0))
	m.failed = int(cua_rec_jf64(obj, "failed", 0))
	m.chapters = make([dynamic]Cua_Rec_Chapter, 0, 8)

	if cv, has_c := obj["chapters"]; has_c {
		if carr, ok_c := cv.(json.Array); ok_c {
			for item in carr {
				co, ok_o := item.(json.Object)
				if !ok_o do continue
				ch := Cua_Rec_Chapter{
					title    = strings.clone(json_obj_str(co, "title", "Step")),
					start_ms = max(0.0, cua_rec_jf64(co, "start_ms", 0)),
					end_ms   = max(0.0, cua_rec_jf64(co, "end_ms", 0)),
					status   = strings.clone(json_obj_str(co, "status", "info")),
					checks   = make([dynamic]Cua_Rec_Check, 0, 4),
				}
				if ch.end_ms <= ch.start_ms do ch.end_ms = ch.start_ms + 100.0
				if kv, has_k := co["checks"]; has_k {
					if karr, ok_k := kv.(json.Array); ok_k {
						for ki in karr {
							ko, ok_ko := ki.(json.Object)
							if !ok_ko do continue
							append(&ch.checks, Cua_Rec_Check{
								label  = strings.clone(json_obj_str(ko, "label", "")),
								at_ms  = max(0.0, cua_rec_jf64(ko, "at_ms", ch.start_ms)),
								status = strings.clone(json_obj_str(ko, "status", "info")),
							})
						}
					}
				}
				append(&m.chapters, ch)
			}
		}
	}
	return m, true
}

cua_rec_lookup :: proc(id: string) -> ^Cua_Rec_Manifest {
	if !cua_rec_valid_id(id) do return nil
	for i in 0 ..< g_cua_rec_cache.count {
		if g_cua_rec_cache.entries[i].id == id {
			return &g_cua_rec_cache.entries[i]
		}
	}
	root := cua_rec_root()
	if len(root) == 0 do return nil
	slot := g_cua_rec_cache.count
	if slot >= CUA_REC_CACHE_CAP {
		slot = g_cua_rec_cache.next
		g_cua_rec_cache.next = (g_cua_rec_cache.next + 1) % CUA_REC_CACHE_CAP
		cua_rec_free_manifest(&g_cua_rec_cache.entries[slot])
	} else {
		g_cua_rec_cache.count += 1
	}

	mpath := fmt.tprintf("%s/%s/recording.json", root, id)
	bytes, rerr := os.read_entire_file(mpath, context.temp_allocator)
	if rerr == nil {
		if parsed, pok := cua_rec_parse_manifest(bytes, id); pok {
			g_cua_rec_cache.entries[slot] = parsed
			return &g_cua_rec_cache.entries[slot]
		}
	}
	g_cua_rec_cache.entries[slot] = Cua_Rec_Manifest{loaded = true, valid = false, id = strings.clone(id)}
	return &g_cua_rec_cache.entries[slot]
}

cua_rec_is_url :: proc(url: string) -> bool {
	return strings.has_prefix(url, CUA_REC_PREFIX)
}

cua_rec_id_from_url :: proc(url: string) -> string {
	if !strings.has_prefix(url, CUA_REC_PREFIX) do return ""
	return strings.trim_space(url[len(CUA_REC_PREFIX):])
}

cua_rec_fmt_ms :: proc(ms: f64, allocator := context.temp_allocator) -> string {
	secs := int(max(0.0, ms) / 1000.0)
	return fmt.aprintf("%d:%02d", secs / 60, secs % 60, allocator = allocator)
}

cua_rec_active_chapter :: proc(m: ^Cua_Rec_Manifest, cur_ms: f64) -> int {
	if m == nil || len(m.chapters) == 0 do return -1
	best := 0
	for &ch, i in m.chapters {
		if cur_ms >= ch.start_ms - 50.0 {
			best = i
		}
	}
	return best
}

// ── Inline Chat Card (rendered inside `words_md.odin` for `diri-recording://`) ─

cua_rec_draw_inline_card :: proc(
	dl: ^Draw_List,
	url, alt: string,
	x, y, max_w: f32,
	th: ^Theme,
	wi: ^Words_Interact,
	mx, my: f32,
	blocked: bool,
) -> (height_used: f32) {
	id := cua_rec_id_from_url(url)
	m := cua_rec_lookup(id)

	card_w := min(max_w, 380.0)
	hdr_h: f32 = 34.0
	thumb_h: f32 = card_w * 9.0 / 16.0
	card_h := hdr_h + thumb_h
	card_r := Rect{x, y, card_w, card_h}

	if dl == nil {
		return card_h + 12.0
	}

	hov := !blocked && rect_contains(card_r, mx, my)
	draw_surface(dl, card_r, 2, 12.0, th, 0)
	if hov {
		draw_rect(dl, card_r, Color{0, 0, 0, 0}, 12.0, th.border_strong, 1.0)
	}

	title := len(alt) > 0 ? alt : "Session recording"
	if m != nil && m.valid && len(m.title) > 0 do title = m.title

	// Header row: status dot + title on left, pass/fail + duration on right.
	hdr_r := Rect{x, y, card_w, hdr_h}
	dot_col := th.text_muted
	if m != nil && m.valid {
		if m.failed > 0 {
			dot_col = skin_danger()
		} else if m.passed > 0 {
			dot_col = rgba_hex(0x22C55E)
		}
	}
	draw_rect(dl, Rect{x + 12, y + 13, 8, 8}, dot_col, 4.0)
	right_txt := ""
	right_col := th.text_muted
	if m != nil && m.valid {
		dur_s := cua_rec_fmt_ms(m.duration_ms)
		if m.failed > 0 {
			right_txt = fmt.tprintf("%d failed · %s", m.failed, dur_s)
			right_col = skin_danger()
		} else if m.passed > 0 {
			right_txt = fmt.tprintf("%d passed · %s", m.passed, dur_s)
			right_col = rgba_hex(0x22C55E)
		} else {
			right_txt = dur_s
		}
	}
	rw := len(right_txt) > 0 ? measure_text(right_txt, 11.5, .Regular) + 16.0 : 0.0
	draw_text_ellipsized(dl, title, x + 28, hdr_r, max(60.0, card_w - 36.0 - rw), 12.5, th.text, .Medium)
	if len(right_txt) > 0 {
		draw_text_right(dl, right_txt, hdr_r, 12.0, 11.5, right_col, .Regular)
	}

	// Preview thumbnail area.
	thumb_r := Rect{x + 6, y + hdr_h, card_w - 12, thumb_h - 6}
	draw_rect(dl, thumb_r, Color{0.08, 0.08, 0.09, 1.0}, 8.0)
	if m != nil && m.valid && len(m.poster) > 0 {
		nw, nh, u0, v0, u1, v1: f32
		if diri_os_image_slot(strings.clone_to_cstring(m.poster, context.temp_allocator), &nw, &nh, &u0, &v0, &u1, &v1) == 1 && nw > 0 && nh > 0 {
			draw_image_rect(dl, thumb_r, u0, v0, u1, v1, 8.0, th.border, 0.5, 1.0)
		}
	}

	// Subtle chapter micro-bar along the bottom of the thumbnail.
	if m != nil && m.valid && len(m.chapters) > 0 && m.duration_ms > 0 {
		bx := thumb_r.x + 8
		bw := max(40.0, thumb_r.w - 16)
		by := thumb_r.y + thumb_r.h - 9
		gap: f32 = 2.0
		n := len(m.chapters)
		avail := max(10.0, bw - f32(max(0, n - 1)) * gap)
		cx := bx
		for &ch in m.chapters {
			frac := clamp(f32((ch.end_ms - ch.start_ms) / m.duration_ms), 0.02, 1.0)
			sw := max(4.0, avail * frac)
			col := ch.status == "failed" ? skin_danger() : (ch.status == "passed" ? rgba_hex(0x22C55E) : Color{0.6, 0.6, 0.65, 0.9})
			draw_rect(dl, Rect{cx, by, min(sw, bx + bw - cx), 3.0}, col, 1.5)
			cx += sw + gap
			if cx >= bx + bw do break
		}
	}

	// Centered circular play button.
	pr: f32 = hov ? 23.0 : 21.0
	pcx := thumb_r.x + thumb_r.w * 0.5
	pcy := thumb_r.y + thumb_r.h * 0.5
	play_bg := Color{0.07, 0.07, 0.09, hov ? 0.88 : 0.76}
	draw_rect(dl, Rect{pcx - pr, pcy - pr, pr * 2, pr * 2}, play_bg, pr, Color{1, 1, 1, 0.22}, 1.0)
	draw_text_center(dl, "▶", Rect{pcx - pr + 1.5, pcy - pr, pr * 2, pr * 2}, 15.0, Color{1, 1, 1, 0.96}, .Medium)

	words_record_link(wi, card_r, url)
	return card_h + 12.0
}

// ── Modal Lifecycle & Input ──────────────────────────────────────────────────

cua_rec_modal_rect :: proc(win_w, win_h: f32) -> Rect {
	w := clamp(win_w - 80.0, 680.0, 1180.0)
	h := clamp(win_h - 80.0, 440.0, 700.0)
	return Rect{
		x = max(16.0, (win_w - w) * 0.5),
		y = max(16.0, (win_h - h) * 0.5),
		w = min(w, max(200.0, win_w - 32.0)),
		h = min(h, max(200.0, win_h - 32.0)),
	}
}

cua_rec_modal_open :: proc(app: ^App_State, rec_id: string, win_w, win_h: f32) -> bool {
	m := cua_rec_lookup(rec_id)
	if m == nil || !m.valid || len(m.video) == 0 do return false
	delete(g_cua_rec_modal.rec_id)
	g_cua_rec_modal = Cua_Rec_Modal{
		open   = true,
		rec_id = strings.clone(rec_id),
		dur_ms = m.duration_ms,
		vid_w  = m.width,
		vid_h  = m.height,
		dlg_r  = cua_rec_modal_rect(win_w, win_h),
	}
	ivid_stop() // one player (inline_video.odin)
	audio_pause()
	_ = diri_os_video_open(strings.clone_to_cstring(m.video, context.temp_allocator))
	if behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_RECORDING_MODAL, kind = .Modal, bounds = g_cua_rec_modal.dlg_r}) {
		trigger_overlay_entrance(app)
	}
	return true
}

cua_rec_modal_sync_closed :: proc(app: ^App_State) {
	if g_cua_rec_modal.open && !behavior_is_open(&app.beh, ID_RECORDING_MODAL) {
		diri_os_video_close()
		delete(g_cua_rec_modal.rec_id)
		g_cua_rec_modal = {}
	}
}

cua_rec_modal_scroll :: proc(dy: f32) {
	u := &g_cua_rec_modal
	u.sidebar_scroll = clamp(u.sidebar_scroll - dy * 28.0, 0.0, max(0.0, u.sidebar_max))
}

@(private = "file")
cua_rec_jump_chapter :: proc(delta: int) {
	u := &g_cua_rec_modal
	m := cua_rec_lookup(u.rec_id)
	if m == nil || len(m.chapters) == 0 do return
	cur := cua_rec_active_chapter(m, u.cur_ms)
	next := clamp(cur + delta, 0, len(m.chapters) - 1)
	u.cur_ms = m.chapters[next].start_ms
	diri_os_video_seek_ms(u.cur_ms)
}

cua_rec_modal_key :: proc(app: ^App_State, key: Key_Code) -> bool {
	if !g_cua_rec_modal.open do return false
	#partial switch key {
	case .Space:
		diri_os_video_set_playing(!g_cua_rec_modal.playing)
		return true
	case .Left:
		cua_rec_jump_chapter(-1)
		return true
	case .Right:
		cua_rec_jump_chapter(1)
		return true
	case .L:
		g_cua_rec_modal.loop_chapter = !g_cua_rec_modal.loop_chapter
		return true
	}
	return false
}

cua_rec_modal_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	u := &g_cua_rec_modal
	if !u.open do return false
	m := cua_rec_lookup(u.rec_id)

	if rect_contains(u.close_r, mx, my) {
		behavior_dismiss_top(&app.beh)
		cua_rec_modal_sync_closed(app)
		return true
	}
	if rect_contains(u.play_r, mx, my) || rect_contains(u.video_r, mx, my) {
		diri_os_video_set_playing(!u.playing)
		return true
	}
	if rect_contains(u.prev_r, mx, my) {
		cua_rec_jump_chapter(-1)
		return true
	}
	if rect_contains(u.next_r, mx, my) {
		cua_rec_jump_chapter(1)
		return true
	}
	if rect_contains(u.loop_r, mx, my) {
		u.loop_chapter = !u.loop_chapter
		return true
	}
	if rect_contains(u.speed_r, mx, my) {
		u.rate_idx = (u.rate_idx + 1) % len(CUA_REC_RATES)
		diri_os_video_set_rate(CUA_REC_RATES[u.rate_idx])
		return true
	}
	if rect_contains(u.reveal_r, mx, my) && m != nil && len(m.video) > 0 {
		diri_os_reveal_in_finder(strings.clone_to_cstring(m.video, context.temp_allocator))
		return true
	}
	// Timeline scrub click.
	if rect_contains(Rect{u.scrub_r.x, u.scrub_r.y - 6, u.scrub_r.w, u.scrub_r.h + 12}, mx, my) && u.dur_ms > 0 {
		t := clamp(f64((mx - u.scrub_r.x) / max(1.0, u.scrub_r.w)), 0.0, 1.0)
		u.cur_ms = t * u.dur_ms
		diri_os_video_seek_ms(u.cur_ms)
		return true
	}
	// Sidebar chapter / check clicks (clipped to the visible sidebar viewport).
	if rect_contains(u.sidebar_r, mx, my) {
		for i in 0 ..< u.item_n {
			if rect_contains(u.item_hits[i].r, mx, my) {
				u.cur_ms = u.item_hits[i].seek_ms
				diri_os_video_seek_ms(u.cur_ms)
				if !u.playing do diri_os_video_set_playing(true)
				return true
			}
		}
	}
	return rect_contains(u.dlg_r, mx, my)
}

// ── Modal Drawing ────────────────────────────────────────────────────────────

// Wraps and draws arbitrarily long sidebar text (beyond draw_text_wrapped's 32-line
// stack cap) and returns the exact rendered height so following items never overlap.
cua_rec_draw_wrapped_text :: proc(
	dl: ^Draw_List,
	text: string,
	x, y, max_w, size_pt, line_h: f32,
	color: Color,
	style: Font_Style = .Regular,
) -> (lines_drawn: int, height: f32) {
	if len(text) == 0 || max_w <= 0 do return 0, 0
	t := text_lf(text)
	stack_buf: [64]Wrapped_Line
	lines := stack_buf[:]
	n := wrap_text_lines(t, max_w, size_pt, style, lines)
	for n == len(lines) && len(lines) < 512 {
		if lines[n - 1].end >= len(t) do break
		lines = make([]Wrapped_Line, len(lines) * 2, context.temp_allocator)
		n = wrap_text_lines(t, max_w, size_pt, style, lines)
	}
	if n == 0 do return 0, 0
	total_h := f32(n) * line_h
	if dl != nil {
		old := clip_push(dl, Rect{x, y, max_w, total_h + 4})
		defer dl.clip = old
		for i in 0 ..< n {
			ln := lines[i]
			baseline := y + f32(i) * line_h + line_h * 0.5 + size_pt * 0.35
			draw_text(dl, t[ln.start:ln.end], x, baseline, size_pt, color, style)
		}
	}
	return n, total_h
}

cua_rec_modal_draw :: proc(
	dl: ^Draw_List,
	win_w, win_h, sc: f32,
	th: ^Theme,
	mx, my: f32,
	is_top: bool,
) -> (anim: bool) {
	u := &g_cua_rec_modal
	if !u.open do return false
	m := cua_rec_lookup(u.rec_id)
	if m == nil || !m.valid do return false

	// Poll AVPlayer for live time & texture upload.
	t_ms, d_ms: f64
	vw, vh: f32
	playing: bool
	if diri_os_video_poll(&t_ms, &d_ms, &vw, &vh, &playing) {
		anim = true
	}
	if d_ms > 0 || t_ms > 0 || playing {
		u.cur_ms = t_ms
	}
	if d_ms > 0 do u.dur_ms = d_ms
	else if u.dur_ms <= 0 do u.dur_ms = m.duration_ms
	if vw > 0 && vh > 0 {
		u.vid_w = vw
		u.vid_h = vh
	}
	u.playing = playing

	active_ch := cua_rec_active_chapter(m, u.cur_ms)
	if u.loop_chapter && active_ch >= 0 && u.playing {
		ch := &m.chapters[active_ch]
		if u.cur_ms >= ch.end_ms - 40.0 {
			diri_os_video_seek_ms(ch.start_ms)
		}
	}

	// Backdrop dim scrim + opaque elevated modal card (level 5 matches all other dialogs).
	draw_rect(dl, Rect{0, 0, win_w, win_h}, Color{0, 0, 0, th.dark ? 0.56 : 0.36})
	dlg := cua_rec_modal_rect(win_w, win_h)
	u.dlg_r = dlg
	pr := rect_scale_center(dlg, sc)
	draw_surface(dl, pr, 5, 16.0, th, 3)
	old_clip := clip_push(dl, pr)
	defer dl.clip = old_clip

	// Top bar (44 px, or 54 px on Aero Glass).
	hdr_h: f32 = skin_has_dialog_header(th) ? 54.0 : 44.0
	if skin_has_dialog_header(th) {
		skin_draw_dialog_header(dl, pr, hdr_h, th)
	}
	skin_draw_etched_text(dl, m.title, dlg.x + 18, Rect{dlg.x + 18, dlg.y, dlg.w - 72, hdr_h}, dlg.w - 72, 14.0, th.text, theme_skin(th).etched_chrome_text ? .Semibold : .Medium, th)
	u.close_r = Rect{dlg.x + dlg.w - 44, dlg.y + (hdr_h - 28.0) * 0.5, 28, 28}
	chov := is_top && rect_contains(u.close_r, mx, my)
	if !skin_draw_dialog_close(dl, pr, u.close_r, chov, th) {
		if chov do draw_rect(dl, u.close_r, th.hover_fill, 7.0)
		draw_ui_icon(dl, .X_Close, u.close_r.x + 14, u.close_r.y + 14, 12.0, chov ? th.text : th.text_muted)
	}
	if !skin_has_dialog_header(th) {
		draw_rect(dl, Rect{dlg.x, dlg.y + hdr_h, dlg.w, 1}, th.border)
	}

	// Two-column split: left video (~68%), right chapter sidebar (~32%).
	side_w := clamp(dlg.w * 0.31, 240.0, 340.0)
	left_w := dlg.w - side_w
	body_y := dlg.y + hdr_h + 1
	body_h := dlg.h - hdr_h - 1

	// ── Left Pane: Video + Chapter Scrubber + Transport ──────────────────────
	pad: f32 = 16.0
	controls_h: f32 = 62.0
	vp_r := Rect{dlg.x + pad, body_y + pad, left_w - pad * 2, max(120.0, body_h - pad * 2 - controls_h)}
	draw_rect(dl, vp_r, Color{0.07, 0.07, 0.08, 1.0}, 10.0, th.border, 1.0)

	// Aspect-fitted video rect.
	aspect := (u.vid_w > 0 && u.vid_h > 0) ? (u.vid_w / u.vid_h) : (16.0 / 9.0)
	dw := vp_r.w
	dh := dw / aspect
	if dh > vp_r.h {
		dh = vp_r.h
		dw = dh * aspect
	}
	vr := Rect{vp_r.x + (vp_r.w - dw) * 0.5, vp_r.y + (vp_r.h - dh) * 0.5, dw, dh}
	u.video_r = vr

	// Poster underneath while first decoded frame warms up, then live Metal video texture.
	if len(m.poster) > 0 {
		nw, nh, u0, v0, u1, v1: f32
		if diri_os_image_slot(strings.clone_to_cstring(m.poster, context.temp_allocator), &nw, &nh, &u0, &v0, &u1, &v1) == 1 {
			draw_image_rect(dl, vr, u0, v0, u1, v1, 8.0)
		}
	}
	if vw > 0 && vh > 0 {
		draw_video_rect(dl, vr, 8.0)
	}

	// Floating chapter pill (top-center inside video) + active check pill when near a check.
	if active_ch >= 0 {
		ch := &m.chapters[active_ch]
		pill_txt := fmt.tprintf("▶  %s", ch.title)
		pw := min(vr.w - 32.0, measure_text(pill_txt, 12.0, .Medium) + 28.0)
		pill_r := Rect{vr.x + (vr.w - pw) * 0.5, vr.y + 12.0, pw, 28.0}
		draw_rect(dl, pill_r, Color{0.09, 0.10, 0.12, 0.84}, 14.0, Color{1, 1, 1, 0.12}, 1.0)
		draw_text_ellipsized(dl, pill_txt, pill_r.x + 12, pill_r, pill_r.w - 24, 12.0, Color{0.97, 0.97, 0.98, 1.0}, .Medium)

		// Show matching check pill if playhead is within [-250ms, +3200ms] of a check.
		for &ck in ch.checks {
			if u.cur_ms >= ck.at_ms - 250.0 && u.cur_ms <= ck.at_ms + 3200.0 {
				icon := ck.status == "failed" ? "✕" : (ck.status == "passed" ? "✓" : "•")
				ct := fmt.tprintf("%s  %s", icon, ck.label)
				cw := min(vr.w - 40.0, measure_text(ct, 11.5, .Regular) + 26.0)
				cr := Rect{vr.x + (vr.w - cw) * 0.5, pill_r.y + pill_r.h + 6.0, cw, 25.0}
				icol := ck.status == "failed" ? rgba_hex(0xF87171) : (ck.status == "passed" ? rgba_hex(0x4ADE80) : Color{0.75, 0.77, 0.82, 1.0})
				draw_rect(dl, cr, Color{0.08, 0.09, 0.11, 0.86}, 12.5, Color{icol[0], icol[1], icol[2], 0.35}, 1.0)
				draw_text_ellipsized(dl, ct, cr.x + 12, cr, cr.w - 24, 11.5, Color{0.96, 0.97, 0.98, 1.0}, .Regular)
				break
			}
		}
	}

	// Segmented chaptered scrubber bar.
	scrub_y := vp_r.y + vp_r.h + 14.0
	u.scrub_r = Rect{vp_r.x, scrub_y, vp_r.w, 8.0}
	u.seg_n = 0
	hov_seg := -1
	if len(m.chapters) > 0 && u.dur_ms > 0 {
		gap: f32 = 3.0
		n := len(m.chapters)
		avail := max(10.0, u.scrub_r.w - f32(max(0, n - 1)) * gap)
		sx := u.scrub_r.x
		for &ch, ci in m.chapters {
			rem := u.scrub_r.x + u.scrub_r.w - sx
			if rem <= 0 do break
			frac := clamp(f32((ch.end_ms - ch.start_ms) / u.dur_ms), 0.02, 1.0)
			sw := (ci == n - 1) ? rem : min(rem, max(6.0, avail * frac))
			sr := Rect{sx, scrub_y, sw, 6.0}
			hit_sr := Rect{sx, scrub_y - 6, sw, 18.0}
			shov := is_top && rect_contains(hit_sr, mx, my)
			if shov do hov_seg = ci

			base_col := Color{0.55, 0.57, 0.62, 0.25}
			fill_col := Color{0.55, 0.57, 0.62, 0.85}
			if ch.status == "passed" {
				base_col = Color{0.13, 0.77, 0.37, shov ? 0.42 : 0.26}
				fill_col = rgba_hex(0x22C55E)
			} else if ch.status == "failed" {
				base_col = Color{0.94, 0.27, 0.27, shov ? 0.45 : 0.28}
				fill_col = skin_danger()
			}
			bar_h: f32 = shov ? 8.0 : 6.0
			bar_y := scrub_y + (6.0 - bar_h) * 0.5
			draw_rect(dl, Rect{sr.x, bar_y, sr.w, bar_h}, base_col, bar_h * 0.5)

			// Played portion within this chapter segment.
			if u.cur_ms > ch.start_ms {
				p := clamp(f32((u.cur_ms - ch.start_ms) / max(1.0, ch.end_ms - ch.start_ms)), 0.0, 1.0)
				draw_rect(dl, Rect{sr.x, bar_y, min(sr.w, max(bar_h, sr.w * p)), bar_h}, fill_col, bar_h * 0.5)
			}
			if u.seg_n < len(u.seg_hits) {
				u.seg_hits[u.seg_n] = Cua_Rec_Modal_Hit{r = hit_sr, seek_ms = ch.start_ms, chap_idx = ci}
				u.seg_n += 1
			}
			sx += sw + gap
		}
	} else {
		draw_rect(dl, Rect{u.scrub_r.x, scrub_y, u.scrub_r.w, 6.0}, th.hover_fill, 3.0)
		p := u.dur_ms > 0 ? clamp(f32(u.cur_ms / u.dur_ms), 0.0, 1.0) : 0.0
		draw_rect(dl, Rect{u.scrub_r.x, scrub_y, u.scrub_r.w * p, 6.0}, th.primary_bg, 3.0)
	}

	// Playhead thumb.
	prog := u.dur_ms > 0 ? clamp(f32(u.cur_ms / u.dur_ms), 0.0, 1.0) : 0.0
	tx := u.scrub_r.x + u.scrub_r.w * prog
	thumb_ring := th.border_strong
	if active_ch >= 0 && active_ch < len(m.chapters) {
		switch m.chapters[active_ch].status {
		case "failed": thumb_ring = skin_danger()
		case "passed": thumb_ring = rgba_hex(0x22C55E)
		}
	}
	draw_rect(dl, Rect{tx - 6, scrub_y - 3, 12, 12}, Color{1, 1, 1, 1}, 6.0, thumb_ring, 2.0)

	// Hover tooltip above timeline segment.
	if hov_seg >= 0 && hov_seg < len(m.chapters) {
		hc := &m.chapters[hov_seg]
		tt := fmt.tprintf("%s  (%s – %s)", hc.title, cua_rec_fmt_ms(hc.start_ms), cua_rec_fmt_ms(hc.end_ms))
		tw := min(u.scrub_r.w, measure_text(tt, 11.5, .Medium) + 20.0)
		tr := Rect{clamp(mx - tw * 0.5, u.scrub_r.x, u.scrub_r.x + u.scrub_r.w - tw), scrub_y - 32.0, tw, 24.0}
		draw_surface(dl, tr, 3, 7.0, th, 1)
		draw_text_ellipsized(dl, tt, tr.x + 10, tr, tr.w - 20, 11.5, th.text, .Medium)
	}

	// Transport controls row.
	cy := scrub_y + 18.0
	u.prev_r = Rect{vp_r.x, cy, 26, 26}
	u.play_r = Rect{vp_r.x + 30, cy, 26, 26}
	u.next_r = Rect{vp_r.x + 60, cy, 26, 26}
	for btn, bi in ([3]Rect{u.prev_r, u.play_r, u.next_r}) {
		bh := is_top && rect_contains(btn, mx, my)
		if bh do draw_rect(dl, btn, th.hover_fill, 6.0)
		col := bh ? th.text : th.text_secondary
		if bi == 1 && !u.playing do draw_text_center(dl, "▶", btn, 12.5, col, .Regular)
		else do draw_media_glyph(dl, bi == 0 ? .Previous : bi == 1 ? .Pause : .Next, btn, 12.5, col, .Regular) // inline_video.odin
	}

	time_txt := fmt.tprintf("%s / %s", cua_rec_fmt_ms(u.cur_ms), cua_rec_fmt_ms(u.dur_ms))
	if active_ch >= 0 {
		time_txt = fmt.tprintf("%s  ·  %s", time_txt, m.chapters[active_ch].title)
	}

	// Right-side controls: Loop chapter · Speed · Reveal
	rev_lbl := FILES_APP
	rev_w := measure_text(rev_lbl, 11.5, .Regular) + 18.0
	spd_lbl := CUA_REC_RATE_LABELS[u.rate_idx]
	spd_w := measure_text(spd_lbl, 11.5, .Medium) + 16.0
	loop_lbl := "Loop"
	loop_w := measure_text(loop_lbl, 11.5, .Regular) + 18.0

	rx := vp_r.x + vp_r.w
	u.reveal_r = Rect{rx - rev_w, cy + 1, rev_w, 24}
	rx = u.reveal_r.x - 6
	u.speed_r = Rect{rx - spd_w, cy + 1, spd_w, 24}
	rx = u.speed_r.x - 6
	u.loop_r = Rect{rx - loop_w, cy + 1, loop_w, 24}

	draw_text_ellipsized(dl, time_txt, vp_r.x + 94, Rect{vp_r.x + 94, cy, max(40.0, u.loop_r.x - (vp_r.x + 102)), 26}, max(40.0, u.loop_r.x - (vp_r.x + 102)), 12.0, th.text_muted, .Regular)

	lh := is_top && rect_contains(u.loop_r, mx, my)
	if u.loop_chapter {
		draw_rect(dl, u.loop_r, th.active_fill, 6.0, th.border_strong, 1.0)
	} else if lh {
		draw_rect(dl, u.loop_r, th.hover_fill, 6.0)
	}
	draw_text_center(dl, loop_lbl, u.loop_r, 11.5, u.loop_chapter || lh ? th.text : th.text_muted, .Medium)

	sh := is_top && rect_contains(u.speed_r, mx, my)
	if sh do draw_rect(dl, u.speed_r, th.hover_fill, 6.0)
	draw_text_center(dl, spd_lbl, u.speed_r, 11.5, sh ? th.text : th.text_secondary, .Medium)

	rh := is_top && rect_contains(u.reveal_r, mx, my)
	if rh do draw_rect(dl, u.reveal_r, th.hover_fill, 6.0)
	draw_text_center(dl, rev_lbl, u.reveal_r, 11.5, rh ? th.text : th.text_muted, .Regular)

	// ── Right Sidebar: Summary + Clickable Chapter & Check List ──────────────
	side_x := dlg.x + left_w
	draw_rect(dl, Rect{side_x, body_y, 1, body_h}, th.border)
	u.sidebar_r = Rect{side_x + 1, body_y, side_w - 1, body_h}
	sclip := clip_push(dl, u.sidebar_r)
	defer dl.clip = sclip

	sx := side_x + 16.0
	sw := max(80.0, side_w - 32.0)
	sy := body_y + 14.0 - u.sidebar_scroll
	start_sy := sy

	// Passed / failed headline.
	if m.passed > 0 || m.failed > 0 {
		draw_rect(dl, Rect{sx, sy + 5, 6, 6}, rgba_hex(0x22C55E), 3.0)
		p_lbl := fmt.tprintf("%d passed", m.passed)
		p_max := max(40.0, sw - 11.0)
		draw_text_ellipsized(dl, p_lbl, sx + 11, Rect{sx + 11, sy, p_max, 16}, p_max, 12.0, rgba_hex(0x22C55E), .Medium)
		px2 := sx + 11 + measure_text(p_lbl, 12.0, .Medium) + 12.0
		f_max := max(40.0, sx + sw - (px2 + 11))
		draw_rect(dl, Rect{px2, sy + 5, 6, 6}, m.failed > 0 ? skin_danger() : th.text_muted, 3.0)
		f_lbl := fmt.tprintf("%d failed", m.failed)
		draw_text_ellipsized(dl, f_lbl, px2 + 11, Rect{px2 + 11, sy, f_max, 16}, f_max, 12.0, m.failed > 0 ? skin_danger() : th.text_muted, .Medium)
		sy += 24.0
	}

	if len(m.summary) > 0 {
		_, sh_sum := cua_rec_draw_wrapped_text(dl, m.summary, sx, sy, sw, 12.0, 16.5, th.text_secondary)
		sy += sh_sum + 12.0
	}
	if m.passed > 0 || m.failed > 0 || len(m.summary) > 0 {
		draw_rect(dl, Rect{sx, sy, sw, 1}, th.border)
		sy += 10.0
	}

	u.item_n = 0
	for &ch, ci in m.chapters {
		is_act := (ci == active_ch)
		ch_r := Rect{sx - 8, sy, sw + 16, 28}
		ch_hov := is_top && rect_contains(u.sidebar_r, mx, my) && rect_contains(ch_r, mx, my)
		if is_act {
			draw_rect(dl, ch_r, th.active_fill, 7.0)
			draw_rect(dl, Rect{ch_r.x, ch_r.y + 5, 2.5, ch_r.h - 10}, ch.status == "failed" ? skin_danger() : rgba_hex(0x22C55E), 1.25)
		} else if ch_hov {
			draw_rect(dl, ch_r, th.hover_fill, 7.0)
		}
		icol := ch.status == "failed" ? skin_danger() : (ch.status == "passed" ? rgba_hex(0x22C55E) : th.text_muted)
		if ch.status == "failed" {
			draw_ui_icon(dl, .X_Close, sx + 5, sy + 14, 10.5, icol)
		} else if ch.status == "passed" {
			draw_ui_icon(dl, .Check, sx + 5, sy + 14, 11.5, icol)
		} else {
			draw_rect(dl, Rect{sx + 2, sy + 11, 6, 6}, icol, 3.0)
		}
		ts_s := cua_rec_fmt_ms(ch.start_ms)
		ts_w := measure_text(ts_s, 11.0, .Regular) + 6.0
		draw_text_ellipsized(dl, ch.title, sx + 16, ch_r, max(40.0, sw - 18 - ts_w), 12.5, is_act ? th.text : th.text_secondary, is_act ? .Medium : .Regular)
		draw_text_right(dl, ts_s, Rect{sx, sy, sw, 28}, 0, 11.0, th.text_muted, .Regular)

		if u.item_n < len(u.item_hits) {
			u.item_hits[u.item_n] = Cua_Rec_Modal_Hit{r = ch_r, seek_ms = ch.start_ms, chap_idx = ci}
			u.item_n += 1
		}
		sy += 30.0

		for &ck in ch.checks {
			ck_r := Rect{sx + 8, sy, sw - 4, 24}
			ck_hov := is_top && rect_contains(u.sidebar_r, mx, my) && rect_contains(ck_r, mx, my)
			if ck_hov do draw_rect(dl, ck_r, th.hover_fill, 6.0)
			dcol := ck.status == "failed" ? skin_danger() : (ck.status == "passed" ? rgba_hex(0x22C55E) : th.text_muted)
			draw_rect(dl, Rect{sx + 14, sy + 9, 6, 6}, dcol, 3.0)
			draw_text_ellipsized(dl, ck.label, sx + 25, ck_r, max(40.0, sw - 28), 11.5, th.text_muted, .Regular)
			if u.item_n < len(u.item_hits) {
				u.item_hits[u.item_n] = Cua_Rec_Modal_Hit{r = ck_r, seek_ms = ck.at_ms, chap_idx = ci}
				u.item_n += 1
			}
			sy += 24.0
		}
		sy += 4.0
	}

	content_h := sy - start_sy + 28.0
	u.sidebar_max = max(0.0, content_h - body_h)
	u.sidebar_scroll = clamp(u.sidebar_scroll, 0.0, u.sidebar_max)
	return anim
}

@(test)
test_cua_recording_manifest_parse_and_chapter_lookup :: proc(t: ^testing.T) {
	sample := `{
		"version": 1,
		"id": "rec-100",
		"title": "ADEMark site E2E",
		"summary": "All checks passed.",
		"duration_ms": 99000,
		"width": 1280,
		"height": 720,
		"video": "/tmp/v.mp4",
		"poster": "/tmp/p.jpg",
		"passed": 2,
		"failed": 0,
		"chapters": [
			{"title": "Home page", "start_ms": 0, "end_ms": 22000, "status": "passed", "checks": [{"label": "Hero renders", "at_ms": 5000, "status": "passed"}]},
			{"title": "Compare ADEs", "start_ms": 22000, "end_ms": 99000, "status": "passed", "checks": []}
		]
	}`
	m, ok := cua_rec_parse_manifest(transmute([]u8)string(sample), "rec-100")
	defer cua_rec_free_manifest(&m)
	testing.expect(t, ok)
	testing.expect_value(t, m.title, "ADEMark site E2E")
	testing.expect_value(t, m.passed, 2)
	testing.expect_value(t, len(m.chapters), 2)
	testing.expect_value(t, cua_rec_active_chapter(&m, 10000), 0)
	testing.expect_value(t, cua_rec_active_chapter(&m, 24000), 1)
	testing.expect_value(t, cua_rec_fmt_ms(99000), "1:39")
	testing.expect(t, cua_rec_is_url("diri-recording://rec-100"))
	testing.expect_value(t, cua_rec_id_from_url("diri-recording://rec-100"), "rec-100")
}
