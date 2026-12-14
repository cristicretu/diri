package diri

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// NATIVE BROWSER PREVIEW TAB MODULE (WKWebView State + URL Normalizer + Toolbar)
//
// Pure Odin module with zero merge conflicts:
// - Exact ABI mirror (`Browser_Native_State`) for `src/browser_bridge.m`
// - Developer-ergonomic URL normalization (`3000` -> `http://localhost:3000`)
// - Smart default dev preview URL detection (captured artifacts + port probe)
// - Sleek Fluid Functionalism Browser toolbar geometry, input, & Metal renderer
// ═════════════════════════════════════════════════════════════════════════════

MAX_BROWSER_SESSIONS :: 16

// Official @untitledui/icons@0.0.23 icon IDs (28..31 added in platform_macos.m / fluid_system.odin;
// Stop uses existing UI_Icon.X_Close = 2 and URL globe uses existing UI_Icon.Globe_02 = 21).
BROWSER_ICON_BACK     :: i32(28) // ArrowLeft
BROWSER_ICON_FORWARD  :: i32(29) // ArrowRight
BROWSER_ICON_RELOAD   :: i32(30) // RefreshCw01
BROWSER_ICON_EXTERNAL :: i32(31) // LinkExternal01

// Exact C ABI mirror of `DiriBrowserState` in `src/browser_bridge.m` (936 bytes).
Browser_Native_State :: struct {
	url:            [512]u8,
	title:          [160]u8,
	can_go_back:    bool,
	can_go_forward: bool,
	is_loading:     bool,
	progress:       f32,
	error_text:     [256]u8,
}

Browser_Tab_State :: struct {
	native_slot:    i32, // -1 until spawned via diri_os_browser_create; 0..MAX_BROWSER_SESSIONS-1 when live
	url_field:      Text_Field,
	editing_url:    bool,
	url_buf:        [512]u8,
	url_len:        int,
	title_buf:      [160]u8,
	title_len:      int,
	error_buf:      [256]u8,
	error_len:      int,
	can_go_back:    bool,
	can_go_forward: bool,
	is_loading:     bool,
	progress:       f32,
	progress_sp:    Spring,
	// New-tab / error page (browser_newtab.odin)
	sug:            [BROWSER_SUG_MAX]Browser_Suggestion, // what the empty page lists this frame
	sug_count:      int,
	sug_rects:      [BROWSER_SUG_MAX]Rect,
	sug_stop_rects: [BROWSER_SUG_MAX]Rect,
	sug_sel:        int, // keyboard selection in `sug`, -1 = none
	retry_r:        Rect,
	// Browser panel polish (browser_polish.odin)
	vp_preset:      Browser_Viewport_Preset,
	vp_landscape:   bool,
	pick_mode:      Browser_Pick_Mode,
}

browser_cstr_len :: proc(buf: []u8) -> int {
	for i in 0 ..< len(buf) {
		if buf[i] == 0 do return i
	}
	return len(buf)
}

browser_tab_init :: proc(bt: ^Browser_Tab_State, initial_url: string = "") {
	bt^ = Browser_Tab_State{
		native_slot = -1,
		progress_sp = spring_init(0.0),
		sug_sel     = -1,
	}
	nbuf: [512]u8
	norm := normalize_browser_url(initial_url, nbuf[:])
	if len(norm) == 0 {
		// A new tab opens on nothing: the address bar takes the keyboard and the page lists
		// the project's running servers and recent pages.
		bt.editing_url = true
		field_clear(&bt.url_field)
		return
	}
	n := min(len(norm), len(bt.url_buf))
	copy(bt.url_buf[:n], norm[:n])
	bt.url_len = n
	field_clear(&bt.url_field)
	field_append_text(&bt.url_field, norm, allow_newlines = false)
}

browser_tab_url :: proc(bt: ^Browser_Tab_State) -> string {
	if bt == nil || bt.url_len <= 0 do return ""
	return string(bt.url_buf[:bt.url_len])
}

browser_tab_title :: proc(bt: ^Browser_Tab_State) -> string {
	if bt == nil || bt.title_len <= 0 do return ""
	return string(bt.title_buf[:bt.title_len])
}

browser_tab_error :: proc(bt: ^Browser_Tab_State) -> string {
	if bt == nil || bt.error_len <= 0 do return ""
	return string(bt.error_buf[:bt.error_len])
}

browser_tab_display_title :: proc(bt: ^Browser_Tab_State, out_buf: []u8, fallback: string = "New tab") -> string {
	if bt != nil && bt.title_len > 0 {
		t := string(bt.title_buf[:bt.title_len])
		n := min(len(t), len(out_buf))
		copy(out_buf[:n], t[:n])
		return string(out_buf[:n])
	}
	if bt != nil && bt.url_len > 0 {
		host := browser_url_host_label(string(bt.url_buf[:bt.url_len]), out_buf)
		if len(host) > 0 do return host
	}
	n := min(len(fallback), len(out_buf))
	copy(out_buf[:n], fallback[:n])
	return string(out_buf[:n])
}

// Synchronizes native WKWebView state into Odin `Browser_Tab_State`.
// Returns true if the URL or page title changed (caller can refresh sidebar tab title immediately).
browser_tab_sync_native :: proc(bt: ^Browser_Tab_State, ns: ^Browser_Native_State) -> bool {
	if bt == nil || ns == nil do return false
	changed := false

	new_url_len := browser_cstr_len(ns.url[:])
	new_url := string(ns.url[:new_url_len])
	if new_url_len > 0 && new_url != browser_tab_url(bt) {
		n := min(new_url_len, len(bt.url_buf))
		copy(bt.url_buf[:n], ns.url[:n])
		bt.url_len = n
		bt.pick_mode = .None
		changed = true
		if !bt.editing_url {
			field_clear(&bt.url_field)
			field_append_text(&bt.url_field, string(bt.url_buf[:bt.url_len]), allow_newlines = false)
		}
	}

	new_title_len := browser_cstr_len(ns.title[:])
	new_title := string(ns.title[:new_title_len])
	if new_title != browser_tab_title(bt) {
		n := min(new_title_len, len(bt.title_buf))
		if n > 0 do copy(bt.title_buf[:n], ns.title[:n])
		bt.title_len = n
		changed = true
	}

	new_err_len := browser_cstr_len(ns.error_text[:])
	n_err := min(new_err_len, len(bt.error_buf))
	if n_err > 0 do copy(bt.error_buf[:n_err], ns.error_text[:n_err])
	bt.error_len = n_err

	bt.can_go_back = ns.can_go_back
	bt.can_go_forward = ns.can_go_forward
	bt.is_loading = ns.is_loading
	bt.progress = clamp(ns.progress, 0.0, 1.0)
	return changed
}

browser_tab_begin_url_edit :: proc(bt: ^Browser_Tab_State) {
	if bt == nil do return
	field_clear(&bt.url_field)
	cur := browser_tab_url(bt)
	if len(cur) > 0 {
		field_append_text(&bt.url_field, cur, allow_newlines = false)
		bt.url_field.select_all = true
	}
	bt.editing_url = true
}

browser_tab_cancel_url_edit :: proc(bt: ^Browser_Tab_State) {
	if bt == nil do return
	bt.editing_url = false
	field_clear(&bt.url_field)
	cur := browser_tab_url(bt)
	if len(cur) > 0 {
		field_append_text(&bt.url_field, cur, allow_newlines = false)
	}
}

// ── URL Normalization & Formatting ───────────────────────────────────────────

@(private = "file")
is_valid_port_digits :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 5 do return false
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' do return false
	}
	p, ok := strconv.parse_int(s)
	return ok && p >= 1 && p <= 65535
}

// Normalizes user-typed browser URLs for local dev previews & web browsing:
// - `3000` or `:3000`        -> `http://localhost:3000`
// - `localhost:3000`         -> `http://localhost:3000`
// - `127.0.0.1:5173/app`     -> `http://127.0.0.1:5173/app`
// - `anara.com`              -> `https://anara.com`
// - `https://...` / `http://...` / `file://...` / `about:...` -> unchanged
normalize_browser_url :: proc(raw: string, out_buf: []u8) -> string {
	if len(out_buf) == 0 do return ""
	s := strings.trim_space(raw)
	if len(s) == 0 do return ""

	low := strings.to_lower(s, context.temp_allocator)
	if strings.has_prefix(low, "http://") ||
	   strings.has_prefix(low, "https://") ||
	   strings.has_prefix(low, "file://") ||
	   strings.has_prefix(low, "about:") {
		n := min(len(s), len(out_buf))
		copy(out_buf[:n], s[:n])
		return string(out_buf[:n])
	}

	// Bare port: "3000" or ":3000" -> "http://localhost:3000"
	if s[0] == ':' && is_valid_port_digits(s[1:]) {
		return fmt.bprintf(out_buf, "http://localhost%s", s)
	}
	if is_valid_port_digits(s) {
		return fmt.bprintf(out_buf, "http://localhost:%s", s)
	}

	// Localhost / loopback / IPv6 loopback -> http://
	if low == "localhost" ||
	   strings.has_prefix(low, "localhost:") ||
	   strings.has_prefix(low, "localhost/") ||
	   strings.has_prefix(low, "127.0.0.1") ||
	   strings.has_prefix(low, "0.0.0.0") ||
	   strings.has_prefix(low, "[::1]") {
		return fmt.bprintf(out_buf, "http://%s", s)
	}

	// Hostname without spaces
	has_space := strings.index_byte(s, ' ') >= 0 || strings.index_byte(s, '\t') >= 0
	if !has_space {
		host_end := strings.index_byte(s, '/')
		host := (host_end >= 0) ? s[:host_end] : s
		host_low := strings.to_lower(host, context.temp_allocator)

		if strings.has_suffix(host_low, ".local") ||
		   strings.has_suffix(host_low, ".localhost") ||
		   strings.contains(host_low, ".local:") ||
		   strings.contains(host_low, ".localhost:") {
			return fmt.bprintf(out_buf, "http://%s", s)
		}
		if strings.index_byte(host, ':') >= 0 {
			return fmt.bprintf(out_buf, "http://%s", s)
		}
		if strings.index_byte(host, '.') >= 0 {
			return fmt.bprintf(out_buf, "https://%s", s)
		}
	}

	// Fallback: search query (URL-encode spaces as '+')
	qbuf: [384]u8
	qn := 0
	for i in 0 ..< len(s) {
		if qn >= len(qbuf) - 3 do break
		b := s[i]
		if b == ' ' || b == '\t' {
			qbuf[qn] = '+'
			qn += 1
		} else if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') ||
		          (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.' || b == '~' {
			qbuf[qn] = b
			qn += 1
		} else {
			hex := "0123456789ABCDEF"
			qbuf[qn] = '%'
			qbuf[qn + 1] = hex[(b >> 4) & 0xF]
			qbuf[qn + 2] = hex[b & 0xF]
			qn += 3
		}
	}
	return fmt.bprintf(out_buf, "https://www.google.com/search?q=%s", string(qbuf[:qn]))
}

// Extracts concise host[:port] display label from a normalized URL (e.g. `http://localhost:3000/app` -> `localhost:3000`).
browser_url_host_label :: proc(url: string, out_buf: []u8) -> string {
	if len(url) == 0 || len(out_buf) == 0 do return ""
	s := url
	low := strings.to_lower(s, context.temp_allocator)
	if strings.has_prefix(low, "https://") {
		s = s[8:]
	} else if strings.has_prefix(low, "http://") {
		s = s[7:]
	} else if strings.has_prefix(low, "file://") {
		s = s[7:]
	}
	end := 0
	for end < len(s) && s[end] != '/' && s[end] != '?' && s[end] != '#' {
		end += 1
	}
	host := (end > 0) ? s[:end] : s
	n := min(len(host), len(out_buf))
	copy(out_buf[:n], host[:n])
	return string(out_buf[:n])
}

// Strips scheme for clean Safari/Dia-style resting URL pill display (`https://anara.com/docs` -> `anara.com/docs`).
browser_url_display_compact :: proc(url: string) -> string {
	if len(url) == 0 do return ""
	low := strings.to_lower(url, context.temp_allocator)
	s := url
	if strings.has_prefix(low, "https://") {
		s = url[8:]
	} else if strings.has_prefix(low, "http://") {
		s = url[7:]
	}
	if len(s) > 1 && s[len(s) - 1] == '/' && strings.index_byte(s[:len(s) - 1], '/') < 0 {
		s = s[:len(s) - 1]
	}
	return s
}

browser_url_is_local_or_https :: proc(url: string) -> bool {
	if len(url) == 0 do return false
	low := strings.to_lower(url, context.temp_allocator)
	return strings.has_prefix(low, "https://") ||
		strings.has_prefix(low, "http://localhost") ||
		strings.has_prefix(low, "http://127.0.0.1") ||
		strings.has_prefix(low, "http://[::1]")
}

// ── Preview URLs agents printed ─────────────────────────────────────────────

// Picks the highest-priority dev preview URL from a slice of captured workspace artifacts.
browser_pick_preview_from_artifacts :: proc(arts: []Captured_Artifact, out_buf: []u8) -> (string, bool) {
	for i in 0 ..< len(arts) {
		if arts[i].kind == .Preview {
			u := artifact_url(&arts[i])
			if len(u) > 0 {
				n := min(len(u), len(out_buf))
				copy(out_buf[:n], u[:n])
				return string(out_buf[:n]), true
			}
		}
	}
	return "", false
}

// ── Browser Toolbar Geometry, Hit Testing & Keyboard Input ───────────────────

Browser_Toolbar_Geom :: struct {
	bar_r:     Rect,
	back_r:    Rect,
	fwd_r:     Rect,
	reload_r:  Rect,
	url_r:     Rect,
	pick_r:    Rect,
	region_r:  Rect,
	vp_r:      Rect,
	rotate_r:  Rect,
	float_r:   Rect,
	ext_r:     Rect,
	webview_r: Rect,
	page_r:    Rect, // active viewport frame inside webview_r (Fill == webview_r; Mobile/Tablet centered)
}

Browser_Toolbar_Action :: enum {
	None,
	Back,
	Forward,
	Reload,
	Stop,
	Focus_Url,
	Navigate_Url,
	Pick_Element,
	Annotate_Region,
	Open_Viewport_Menu,
	Rotate_Viewport,
	Float_Preview,
	Open_External,
	Open_Suggestion, // bt.sug[bt.sug_sel] on the new-tab page (browser_newtab.odin)
	Stop_Server,     // stop bt.sug[bt.sug_sel].pid on the new-tab page (browser_newtab.odin)
}

compute_browser_toolbar_geom :: proc(pane_vp: Rect, tier: Size_Tier = .Default, show_rotate: bool = false) -> Browser_Toolbar_Geom {
	g: Browser_Toolbar_Geom
	bar_h: f32 = (tier == .Compact) ? 34.0 : 38.0
	btn_sz: f32 = (tier == .Compact) ? 24.0 : 26.0
	btn_gap: f32 = 2.0
	pad_x: f32 = 8.0
	url_h: f32 = (tier == .Compact) ? 24.0 : 26.0

	g.bar_r = Rect{pane_vp.x, pane_vp.y, pane_vp.w, min(bar_h, pane_vp.h)}
	btn_y := g.bar_r.y + (g.bar_r.h - btn_sz) * 0.5
	url_y := g.bar_r.y + (g.bar_r.h - url_h) * 0.5

	x := g.bar_r.x + pad_x
	g.back_r = Rect{x, btn_y, btn_sz, btn_sz}
	x += btn_sz + btn_gap
	g.fwd_r = Rect{x, btn_y, btn_sz, btn_sz}
	x += btn_sz + btn_gap
	g.reload_r = Rect{x, btn_y, btn_sz, btn_sz}
	x += btn_sz + 8.0

	// Allocate right-side controls right-to-left while keeping a usable URL pill (>= 48pt).
	min_url_w: f32 = 48.0
	rx := max(x + min_url_w + 8.0, g.bar_r.x + g.bar_r.w - pad_x - btn_sz)
	g.ext_r = Rect{rx, btn_y, btn_sz, btn_sz}

	alloc_right :: proc(rx: ^f32, left_x, min_url_w, btn_sz, btn_gap, btn_y: f32) -> Rect {
		cand := rx^ - btn_gap - btn_sz
		if cand - 8.0 - left_x < min_url_w do return {}
		rx^ = cand
		return Rect{cand, btn_y, btn_sz, btn_sz}
	}

	g.float_r = alloc_right(&rx, x, min_url_w, btn_sz, btn_gap, btn_y)
	if show_rotate {
		g.rotate_r = alloc_right(&rx, x, min_url_w, btn_sz, btn_gap, btn_y)
	}
	g.vp_r = alloc_right(&rx, x, min_url_w, btn_sz, btn_gap, btn_y)
	g.region_r = alloc_right(&rx, x, min_url_w, btn_sz, btn_gap, btn_y)
	g.pick_r = alloc_right(&rx, x, min_url_w, btn_sz, btn_gap, btn_y)

	url_w := max(40.0, rx - 8.0 - x)
	g.url_r = Rect{x, url_y, url_w, url_h}

	wv_y := pane_vp.y + g.bar_r.h + 1.0
	g.webview_r = Rect{
		x = pane_vp.x,
		y = wv_y,
		w = max(0, pane_vp.w),
		h = max(0, (pane_vp.y + pane_vp.h) - wv_y),
	}
	g.page_r = g.webview_r
	return g
}

browser_toolbar_hit_test :: proc(g: Browser_Toolbar_Geom, bt: ^Browser_Tab_State, mx, my: f32) -> Browser_Toolbar_Action {
	if !rect_contains(g.bar_r, mx, my) do return browser_page_hit_test(g, bt, mx, my) // browser_newtab.odin
	empty := bt != nil && bt.url_len == 0
	has_page := bt != nil && browser_tab_shows_page(bt)
	if rect_contains(g.back_r, mx, my) {
		if bt != nil && !bt.can_go_back do return .None
		return .Back
	}
	if rect_contains(g.fwd_r, mx, my) {
		if bt != nil && !bt.can_go_forward do return .None
		return .Forward
	}
	if rect_contains(g.reload_r, mx, my) {
		if empty do return .None
		if bt != nil && bt.is_loading do return .Stop
		return .Reload
	}
	if rect_contains(g.url_r, mx, my) {
		return .Focus_Url
	}
	if g.pick_r.w > 0 && rect_contains(g.pick_r, mx, my) {
		if !has_page do return .None
		return .Pick_Element
	}
	if g.region_r.w > 0 && rect_contains(g.region_r, mx, my) {
		if !has_page do return .None
		return .Annotate_Region
	}
	if g.vp_r.w > 0 && rect_contains(g.vp_r, mx, my) {
		return .Open_Viewport_Menu
	}
	if g.rotate_r.w > 0 && rect_contains(g.rotate_r, mx, my) {
		if bt == nil || bt.vp_preset == .Fill do return .None
		return .Rotate_Viewport
	}
	if g.float_r.w > 0 && rect_contains(g.float_r, mx, my) {
		return .Float_Preview
	}
	if rect_contains(g.ext_r, mx, my) {
		if empty do return .None
		return .Open_External
	}
	return .None
}

browser_toolbar_cursor :: proc(g: Browser_Toolbar_Geom, bt: ^Browser_Tab_State, mx, my: f32) -> Cursor_Kind {
	if !rect_contains(g.bar_r, mx, my) do return browser_page_hit_test(g, bt, mx, my) != .None ? .Pointer : .Arrow
	if rect_contains(g.url_r, mx, my) do return .IBeam
	if rect_contains(g.back_r, mx, my) && (bt == nil || bt.can_go_back) do return .Pointer
	if rect_contains(g.fwd_r, mx, my) && (bt == nil || bt.can_go_forward) do return .Pointer
	if rect_contains(g.reload_r, mx, my) || rect_contains(g.ext_r, mx, my) do return .Pointer
	if (g.pick_r.w > 0 && rect_contains(g.pick_r, mx, my)) ||
	   (g.region_r.w > 0 && rect_contains(g.region_r, mx, my)) ||
	   (g.vp_r.w > 0 && rect_contains(g.vp_r, mx, my)) ||
	   (g.rotate_r.w > 0 && rect_contains(g.rotate_r, mx, my)) ||
	   (g.float_r.w > 0 && rect_contains(g.float_r, mx, my)) {
		return .Pointer
	}
	return .Arrow
}

// Handles keyboard / text / IME / clipboard events while `bt.editing_url == true`.
// On Enter, normalizes the URL into `bt.url_buf`, exits edit mode, and returns (.Navigate_Url, true).
browser_toolbar_handle_event :: proc(bt: ^Browser_Tab_State, ev: Event) -> (action: Browser_Toolbar_Action, consumed: bool) {
	if bt == nil || !bt.editing_url do return .None, false

	if ev.kind == .Key_Down {
		if ev.key == .Down || ev.key == .Up {
			if bt.sug_count > 0 {
				step := ev.key == .Down ? 1 : -1
				bt.sug_sel = bt.sug_sel < 0 ? (step > 0 ? 0 : bt.sug_count - 1) : clamp(bt.sug_sel + step, -1, bt.sug_count - 1)
			}
			return .None, true
		}
		if ev.key == .Enter && bt.sug_sel >= 0 && bt.sug_sel < bt.sug_count {
			return .Open_Suggestion, true
		}
		if ev.key == .Enter {
			nbuf: [512]u8
			norm := normalize_browser_url(field_str(&bt.url_field), nbuf[:])
			if len(norm) == 0 {
				browser_tab_cancel_url_edit(bt)
				return .None, true
			}
			n := min(len(norm), len(bt.url_buf))
			copy(bt.url_buf[:n], norm[:n])
			bt.url_len = n
			bt.error_len = 0
			bt.editing_url = false
			field_clear(&bt.url_field)
			field_append_text(&bt.url_field, string(bt.url_buf[:bt.url_len]), allow_newlines = false)
			return .Navigate_Url, true
		}
		if ev.key == .Escape {
			if bt.sug_sel >= 0 {
				bt.sug_sel = -1
				return .None, true
			}
			browser_tab_cancel_url_edit(bt)
			return .None, true
		}
		when ODIN_OS == .Darwin {
			if (ev.mods & MOD_CMD) != 0 && ev.key == .V {
				pbuf: [512]u8
				pn := int(diri_os_clipboard_get(raw_data(pbuf[:]), i32(len(pbuf))))
				if pn > 0 {
					field_append_text(&bt.url_field, string(pbuf[:pn]), allow_newlines = false)
				}
				return .None, true
			}
			if (ev.mods & MOD_CMD) != 0 && ev.key == .C {
				s := field_str(&bt.url_field)
				if len(s) > 0 {
					diri_os_clipboard_set(raw_data(s), i32(len(s)))
				}
				return .None, true
			}
		}
	}

	if field_handle_event(&bt.url_field, ev) {
		bt.sug_sel = -1 // typing filters the list; selection starts over
		return .None, true
	}
	return .None, false
}

// ── Metal Renderer for Browser Toolbar + Loading / Error Backdrop ────────────

@(private = "file")
draw_browser_icon_raw :: proc(dl: ^Draw_List, icon_id: i32, cx, cy, size_pt: f32, color: Color) {
	g: Glyph
	if !diri_os_ui_icon(icon_id, size_pt, &g) do return
	draw_push(dl, Quad{
		x = math.round(cx - g.w * 0.5), y = math.round(cy - g.h * 0.5), w = g.w, h = g.h,
		r = color[0], g = color[1], b = color[2], a = color[3],
		kind = 1,
		u0 = g.u0, v0 = g.v0, u1 = g.u1, v1 = g.v1,
	})
}

@(private = "file")
draw_browser_nav_btn :: proc(
	dl: ^Draw_List,
	r: Rect,
	icon_id: i32,
	enabled, hovered: bool,
	th: ^Theme,
	icon_sz: f32 = 13.5,
	active: bool = false,
) {
	if r.w <= 0 || r.h <= 0 do return
	if enabled && active {
		draw_rect(dl, r, th.active_fill, r.h * 0.5)
	} else if enabled && hovered {
		draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	}
	col := th.text_muted
	if !enabled {
		col[3] *= 0.36
	} else if active || hovered {
		col = th.text
	} else {
		col = th.text_secondary
	}
	draw_browser_icon_raw(dl, icon_id, r.x + r.w * 0.5, r.y + r.h * 0.5, icon_sz, col)
}

// Draws the sleek minimal Fluid Functionalism Browser toolbar (Back, Forward, Reload/Stop,
// editable URL pill with animated loading progress bar, Pick element, Annotate region,
// Viewport presets + Rotate, Float preview, Open External) plus a dark-safe backdrop /
// framed viewport / new-tab / error card inside `webview_r`.
draw_browser_toolbar :: proc(
	dl: ^Draw_List,
	pane_vp: Rect,
	bt: ^Browser_Tab_State,
	focused: bool,
	th: ^Theme,
	tier: Size_Tier,
	mx, my: f32,
	blocked: bool,
	dt: f32,
	out_ime_rect: ^[4]f32 = nil,
) -> (geom: Browser_Toolbar_Geom, want_anim: bool) {
	show_rotate := bt != nil && bt.vp_preset != .Fill
	geom = compute_browser_toolbar_geom(pane_vp, tier, show_rotate)
	sm := size_metrics(tier)

	old_clip := clip_push(dl, pane_vp)
	defer dl.clip = old_clip

	// Toolbar surface strip + crisp 1pt bottom divider
	draw_rect(dl, geom.bar_r, surface_color(th, 1), 0)
	draw_rect(dl, Rect{geom.bar_r.x, geom.bar_r.y + geom.bar_r.h, geom.bar_r.w, 1.0}, th.border)

	can_back := bt != nil && bt.can_go_back
	can_fwd := bt != nil && bt.can_go_forward
	loading := bt != nil && bt.is_loading
	editing := bt != nil && bt.editing_url && focused

	back_hov := !blocked && rect_contains(geom.back_r, mx, my)
	fwd_hov := !blocked && rect_contains(geom.fwd_r, mx, my)
	rel_hov := !blocked && rect_contains(geom.reload_r, mx, my)
	url_hov := !blocked && rect_contains(geom.url_r, mx, my)
	ext_hov := !blocked && rect_contains(geom.ext_r, mx, my)

	tips_browser(geom, loading, blocked)
	draw_browser_nav_btn(dl, geom.back_r, BROWSER_ICON_BACK, can_back, back_hov, th)
	draw_browser_nav_btn(dl, geom.fwd_r, BROWSER_ICON_FORWARD, can_fwd, fwd_hov, th)
	if loading {
		draw_browser_nav_btn(dl, geom.reload_r, i32(UI_Icon.X_Close), true, rel_hov, th, 13.0)
	} else {
		draw_browser_nav_btn(dl, geom.reload_r, BROWSER_ICON_RELOAD, bt != nil && bt.url_len > 0, rel_hov, th, 13.0)
	}

	// Editable URL pill (Fluid Functionalism capsule!)
	ur := geom.url_r
	ur_rad := ur.h * 0.5
	pill_fill := editing ? surface_color(th, 2) : (url_hov ? th.hover_fill : surface_color(th, 2))
	if !editing && !url_hov {
		pill_fill[3] *= 0.65
	}
	pill_bdr := editing ? th.focus_ring : (url_hov ? th.border_strong : th.border)
	pill_bw: f32 = editing ? 1.25 : 1.0
	draw_rect(dl, ur, pill_fill, ur_rad, pill_bdr, pill_bw)

	cur_url := (bt != nil) ? browser_tab_url(bt) : ""
	globe_col := th.text_muted
	draw_browser_favicon(dl, bt, ur.x + 14.0, ur.y + ur.h * 0.5, globe_col, 12.5)

	txt_x := ur.x + 26.0
	txt_max_w := max(12.0, ur.w - 36.0)
	font_pt := sm.cap_pt

	if editing && bt != nil {
		raw_txt := field_str(&bt.url_field)
		marked := field_marked(&bt.url_field)
		tw := measure_text(raw_txt, font_pt, .Regular)
		mw := measure_text(marked, font_pt, .Regular)

		// Pan horizontally when typed URL exceeds pill width so the caret stays visible!
		total_w := tw + mw
		scroll_x := max(0.0, total_w - (txt_max_w - 6.0))
		draw_x := txt_x - scroll_x

		u_old := clip_push(dl, Rect{txt_x - 1.0, ur.y + 2.0, txt_max_w + 2.0, max(0, ur.h - 4.0)})
		if bt.url_field.select_all && len(raw_txt) > 0 {
			sel_col := Color{th.primary_bg[0], th.primary_bg[1], th.primary_bg[2], th.dark ? 0.24 : 0.16}
			draw_rect(dl, Rect{draw_x - 1.0, ur.y + 4.0, min(tw + 2.0, txt_max_w), ur.h - 8.0}, sel_col, 4.0)
		}
		if len(raw_txt) > 0 {
			draw_text_centered_y(dl, raw_txt, draw_x, ur, font_pt, th.text, .Regular)
		} else {
			draw_text_centered_y(dl, BROWSER_ADDRESS_PLACEHOLDER, txt_x, ur, font_pt, th.text_muted, .Regular)
		}
		if len(marked) > 0 {
			draw_text_centered_y(dl, marked, draw_x + tw, ur, font_pt, th.text, .Regular)
			draw_rect(dl, Rect{draw_x + tw, ur.y + ur.h - 5.0, mw, 1.0}, th.text_secondary)
		}
		// Crisp caret
		caret_x := clamp(draw_x + total_w + 0.5, txt_x, txt_x + txt_max_w - 1.5)
		caret_y := ur.y + 5.0
		caret_h := max(8.0, ur.h - 10.0)
		if caret_visible(caret_x, caret_y, 1.5, caret_h) do draw_rect(dl, Rect{caret_x, caret_y, 1.5, caret_h}, th.text, 0.75)
		if out_ime_rect != nil {
			out_ime_rect^ = {caret_x, caret_y, 2.0, caret_h}
		}
		dl.clip = u_old
	} else {
		disp := browser_url_display_compact(cur_url)
		tcol := (url_hov || focused) ? th.text : th.text_secondary
		if len(disp) == 0 {
			disp = BROWSER_ADDRESS_PLACEHOLDER
			tcol = th.text_muted
		}
		draw_text_ellipsized(dl, disp, txt_x, ur, txt_max_w, font_pt, tcol, .Regular)
	}

	// Smooth animated loading progress hairline along bottom edge of URL pill
	if bt != nil {
		if loading {
			bt.progress_sp.target = clamp(max(bt.progress, 0.12), 0.0, 0.98)
			want_anim |= spring_step(&bt.progress_sp, dt, 0.14)
		} else if bt.progress_sp.value > 0.01 && bt.progress_sp.value < 0.99 {
			bt.progress_sp.target = 1.0
			want_anim |= spring_step(&bt.progress_sp, dt, 0.10)
			if bt.progress_sp.value >= 0.985 {
				bt.progress_sp = spring_init(0.0)
			}
		} else {
			bt.progress_sp = spring_init(0.0)
		}

		if bt.progress_sp.value > 0.01 {
			p_pad := ur_rad * 0.55
			p_max_w := max(0.0, ur.w - p_pad * 2.0)
			p_w := p_max_w * clamp(bt.progress_sp.value, 0.0, 1.0)
			p_col := th.status_active
			if !loading {
				p_col[3] *= clamp((1.0 - bt.progress_sp.value) * 6.0, 0.0, 1.0)
			} else {
				p_col[3] *= 0.85
			}
			if p_w > 1.0 && p_col[3] > 0.01 {
				draw_rect(dl, Rect{ur.x + p_pad, ur.y + ur.h - 2.0, p_w, 2.0}, p_col, 1.0)
			}
		}
	}

	// Right controls: Pick element, Annotate region, Viewport preset (+ Rotate), Float preview, Open external
	has_page := bt != nil && browser_tab_shows_page(bt)
	pick_hov := !blocked && geom.pick_r.w > 0 && rect_contains(geom.pick_r, mx, my)
	reg_hov := !blocked && geom.region_r.w > 0 && rect_contains(geom.region_r, mx, my)
	vp_hov := !blocked && geom.vp_r.w > 0 && rect_contains(geom.vp_r, mx, my)
	rot_hov := !blocked && geom.rotate_r.w > 0 && rect_contains(geom.rotate_r, mx, my)
	flt_hov := !blocked && geom.float_r.w > 0 && rect_contains(geom.float_r, mx, my)

	draw_browser_nav_btn(dl, geom.pick_r, i32(UI_Icon.Pick_Element), has_page, pick_hov, th, 13.0, bt != nil && bt.pick_mode == .Element)
	draw_browser_nav_btn(dl, geom.region_r, i32(UI_Icon.Annotate_Region), has_page, reg_hov, th, 13.0, bt != nil && bt.pick_mode == .Region)
	vp_icon := bt != nil ? browser_viewport_icon(bt.vp_preset) : UI_Icon.Viewport_Fill
	draw_browser_nav_btn(dl, geom.vp_r, i32(vp_icon), true, vp_hov, th, 13.0, bt != nil && bt.vp_preset != .Fill)
	if geom.rotate_r.w > 0 {
		draw_browser_nav_btn(dl, geom.rotate_r, i32(UI_Icon.Rotate_Cw), show_rotate, rot_hov, th, 12.5, bt != nil && bt.vp_landscape)
	}
	draw_browser_nav_btn(dl, geom.float_r, i32(UI_Icon.Float_Preview), true, flt_hov, th, 13.0)
	draw_browser_nav_btn(dl, geom.ext_r, BROWSER_ICON_EXTERNAL, len(cur_url) > 0, ext_hov, th, 13.0)

	// Backdrop under the page (no white flash while loading), framed viewport, plus new-tab / error pages.
	if geom.webview_r.w > 1 && geom.webview_r.h > 1 {
		if bt != nil && browser_tab_shows_page(bt) && bt.vp_preset != .Fill {
			page_r, _, _, framed := browser_compute_viewport_rect(geom.webview_r, bt.vp_preset, bt.vp_landscape)
			geom.page_r = page_r
			if framed {
				browser_draw_viewport_frame(dl, geom.webview_r, page_r, bt.vp_preset, bt.vp_landscape, th, sm)
			} else {
				draw_rect(dl, geom.webview_r, surface_color(th, 1), 0)
			}
		} else {
			geom.page_r = geom.webview_r
			draw_rect(dl, geom.webview_r, surface_color(th, 1), 0)
		}
		if bt != nil do draw_browser_page_state(dl, bt, geom.webview_r, th, sm, mx, my, blocked) // browser_newtab.odin
	}

	return geom, want_anim
}

// ── Automated Browser Tab Unit Tests ─────────────────────────────────────────

@(test)
test_browser_native_state_abi_size :: proc(t: ^testing.T) {
	testing.expect_value(t, size_of(Browser_Native_State), 936)
}

@(test)
test_normalize_browser_url :: proc(t: ^testing.T) {
	buf: [512]u8

	testing.expect_value(t, normalize_browser_url("3000", buf[:]), "http://localhost:3000")
	testing.expect_value(t, normalize_browser_url(":5173", buf[:]), "http://localhost:5173")
	testing.expect_value(t, normalize_browser_url("  3000  ", buf[:]), "http://localhost:3000")
	testing.expect_value(t, normalize_browser_url("localhost:3000", buf[:]), "http://localhost:3000")
	testing.expect_value(t, normalize_browser_url("localhost:3000/dashboard?tab=1", buf[:]), "http://localhost:3000/dashboard?tab=1")
	testing.expect_value(t, normalize_browser_url("127.0.0.1:5173", buf[:]), "http://127.0.0.1:5173")
	testing.expect_value(t, normalize_browser_url("0.0.0.0:8080/api", buf[:]), "http://0.0.0.0:8080/api")
	testing.expect_value(t, normalize_browser_url("myapp.local:3000", buf[:]), "http://myapp.local:3000")
	testing.expect_value(t, normalize_browser_url("anara.com", buf[:]), "https://anara.com")
	testing.expect_value(t, normalize_browser_url("docs.anara.com/guide", buf[:]), "https://docs.anara.com/guide")
	testing.expect_value(t, normalize_browser_url("https://anara.com/pricing", buf[:]), "https://anara.com/pricing")
	testing.expect_value(t, normalize_browser_url("http://localhost:4321", buf[:]), "http://localhost:4321")
	testing.expect_value(t, normalize_browser_url("file:///tmp/index.html", buf[:]), "file:///tmp/index.html")
	testing.expect_value(t, normalize_browser_url("   ", buf[:]), "")

	// Host label & compact display helpers
	hbuf: [128]u8
	testing.expect_value(t, browser_url_host_label("http://localhost:3000/settings?a=1", hbuf[:]), "localhost:3000")
	testing.expect_value(t, browser_url_host_label("https://docs.anara.com/guide", hbuf[:]), "docs.anara.com")
	testing.expect_value(t, browser_url_display_compact("https://anara.com/"), "anara.com")
	testing.expect_value(t, browser_url_display_compact("http://localhost:3000/app"), "localhost:3000/app")
}

@(test)
test_browser_detect_preview_from_artifacts :: proc(t: ^testing.T) {
	arts: [MAX_CAPTURED_ARTIFACTS]Captured_Artifact
	cnt := 0
	artifacts_scan_text(
		"Opened PR https://github.com/anaralabs/anara/pull/42 and dev server http://localhost:5173/preview plus https://example.com",
		&arts,
		&cnt,
	)

	out: [256]u8
	url, ok := browser_pick_preview_from_artifacts(arts[:cnt], out[:])
	testing.expect(t, ok, "should pick .Preview artifact over PR and generic Link")
	testing.expect_value(t, url, "http://localhost:5173/preview")

	// Fallback when no preview artifact exists
	no_prev: [MAX_CAPTURED_ARTIFACTS]Captured_Artifact
	ncnt := 0
	artifacts_scan_text("Only PR https://github.com/anaralabs/anara/pull/99", &no_prev, &ncnt)
	_, ok2 := browser_pick_preview_from_artifacts(no_prev[:ncnt], out[:])
	testing.expect(t, !ok2, "should return false when no preview URL is present")
}

@(test)
test_browser_toolbar_layout_and_interaction :: proc(t: ^testing.T) {
	// 1. Standard wide single-tab layout
	vp := Rect{260, 44, 900, 700}
	g := compute_browser_toolbar_geom(vp, .Default)

	testing.expect_value(t, g.bar_r.x, f32(260))
	testing.expect_value(t, g.bar_r.y, f32(44))
	testing.expect_value(t, g.bar_r.h, f32(38))
	testing.expect(t, g.back_r.x + g.back_r.w <= g.fwd_r.x, "back must not overlap forward")
	testing.expect(t, g.fwd_r.x + g.fwd_r.w <= g.reload_r.x, "forward must not overlap reload")
	testing.expect(t, g.reload_r.x + g.reload_r.w < g.url_r.x, "reload must not overlap url pill")
	testing.expect(t, g.url_r.x + g.url_r.w < g.ext_r.x, "url pill must not overlap external button")
	testing.expect(t, g.ext_r.x + g.ext_r.w <= g.bar_r.x + g.bar_r.w, "external button stays inside toolbar")
	testing.expect_value(t, g.webview_r.y, g.bar_r.y + g.bar_r.h + 1.0)
	testing.expect_value(t, g.webview_r.h, vp.h - g.bar_r.h - 1.0)

	// 2. Narrow split-pane layout (compact tier)
	narrow := Rect{0, 44, 260, 500}
	ng := compute_browser_toolbar_geom(narrow, .Compact)
	testing.expect_value(t, ng.bar_r.h, f32(34))
	testing.expect(t, ng.url_r.w >= 40.0, "url pill keeps usable minimum width in narrow split panes")
	testing.expect(t, ng.webview_r.h > 400.0, "webview occupies remaining pane height")

	// 3. Hit-testing Back/Forward/Reload/Stop/URL/External
	bt: Browser_Tab_State
	browser_tab_init(&bt, "localhost:3000")
	bt.can_go_back = false
	bt.can_go_forward = true
	bt.is_loading = false

	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.back_r.x + 10, g.back_r.y + 10), Browser_Toolbar_Action.None)
	bt.can_go_back = true
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.back_r.x + 10, g.back_r.y + 10), Browser_Toolbar_Action.Back)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.fwd_r.x + 10, g.fwd_r.y + 10), Browser_Toolbar_Action.Forward)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.reload_r.x + 10, g.reload_r.y + 10), Browser_Toolbar_Action.Reload)
	bt.is_loading = true
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.reload_r.x + 10, g.reload_r.y + 10), Browser_Toolbar_Action.Stop)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.url_r.x + 20, g.url_r.y + 10), Browser_Toolbar_Action.Focus_Url)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.ext_r.x + 10, g.ext_r.y + 10), Browser_Toolbar_Action.Open_External)

	// 4. URL edit -> Enter normalizes & commits; Escape cancels cleanly
	browser_tab_begin_url_edit(&bt)
	testing.expect(t, bt.editing_url, "editing_url active")
	testing.expect(t, bt.url_field.select_all, "select_all enabled on focus so typing replaces URL")

	// Type "5173" (replaces selected text) and press Enter
	ev_txt := Event{kind = .Text, text_len = 4}
	copy(ev_txt.text[:4], "5173")
	act, cons := browser_toolbar_handle_event(&bt, ev_txt)
	testing.expect(t, cons, "text event consumed")
	testing.expect_value(t, act, Browser_Toolbar_Action.None)

	act2, cons2 := browser_toolbar_handle_event(&bt, Event{kind = .Key_Down, key = .Enter})
	testing.expect(t, cons2, "enter consumed")
	testing.expect_value(t, act2, Browser_Toolbar_Action.Navigate_Url)
	testing.expect(t, !bt.editing_url, "exited url edit after Enter")
	testing.expect_value(t, browser_tab_url(&bt), "http://localhost:5173")

	// Escape restores previous committed URL
	browser_tab_begin_url_edit(&bt)
	ev_bad := Event{kind = .Text, text_len = 3}
	copy(ev_bad.text[:3], "foo")
	_, _ = browser_toolbar_handle_event(&bt, ev_bad)
	_, _ = browser_toolbar_handle_event(&bt, Event{kind = .Key_Down, key = .Escape})
	testing.expect(t, !bt.editing_url, "exited url edit after Escape")
	testing.expect_value(t, field_str(&bt.url_field), "http://localhost:5173")
}
