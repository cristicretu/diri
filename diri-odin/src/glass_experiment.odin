package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// ── Experimental macOS Pure-Metal Liquid Glass Engine ──────────────────────────
// Opt-in via `DIRI_LIQUID_GLASS=1|regular|clear|vev|sidebar` (or `--liquid-glass[=mode]`).
// Off by default so normal Diri builds, rendering, and tests are completely unaffected.
//
// Architecture (Single-Pass Pure Metal — liquid_glass.metal + glass_bridge.m):
//   - Zero AppKit overlay views, zero CATransactions, zero CPU-GPU sync barriers.
//   - Captures the scene behind active glass into a tight-scissored 0.5x-logical private texture
//     (~1.4 MB), runs a two-pass separable Gaussian blur at 0.25x-logical (~0.35 MB per depth
//     batch), and draws every glass surface in-place inside the single main Metal render pass in
//     exact painter's order alongside Diri's progressive composer blur.
//
// Odin declares glass surfaces in immediate mode each frame via glass_surface_begin/end().
// When disabled, zero GPU pipelines or textures are allocated (0 bytes VRAM, 0 overhead).

GLASS_MAX_SURFACES       :: 16
GLASS_MAX_OVERLAY_RANGES :: 32

GLASS_ID_COMPOSER     :: u32(1)
GLASS_ID_JUMP_BTN     :: u32(2)
GLASS_ID_PREVIEW_CARD :: u32(3)
GLASS_ID_PEEK_SIDEBAR :: u32(4)
GLASS_ID_CMD_PALETTE  :: u32(5)
GLASS_ID_POPOVER      :: u32(6)
GLASS_ID_ZOOM_TOAST   :: u32(7)
GLASS_ID_SIDEBAR      :: u32(8)
GLASS_ID_CONTEXT_MENU  :: u32(10)
GLASS_ID_MENTION       :: u32(12)
GLASS_ID_MODE_TOAST    :: u32(13)
GLASS_ID_SELECTION_BAR :: u32(14)
GLASS_ID_HISTORY       :: u32(15)
GLASS_ID_STASH         :: u32(16)
GLASS_ID_DRAG_CARD     :: u32(17)
GLASS_ID_LAUNCH_RING   :: u32(18)
GLASS_ID_QUEUE_TRAY    :: u32(19)
GLASS_ID_ROW_CARD      :: u32(21)
GLASS_ID_FIND_BAR       :: u32(22)
GLASS_ID_MRU_SWITCHER   :: u32(23)
GLASS_ID_SECRET_POPOVER :: u32(24)
GLASS_ID_CONTEXT_POPOVER :: u32(25)
GLASS_ID_CLIP_PEEK      :: u32(26)
GLASS_ID_ACCOUNTS       :: u32(27)

Glass_Mode :: enum i32 {
	Off     = 0,
	Regular = 1, // NSGlassEffectViewStyleRegular (macOS 26+)
	Clear   = 2, // NSGlassEffectViewStyleClear   (macOS 26+)
	Vev     = 3, // NSVisualEffectView (WithinWindow) for direct A/B comparison
	Sidebar = 4, // Regular Liquid Glass + inset floating Liquid Glass sidebar
}

Glass_Kind :: enum i32 {
	Auto           = -1,
	Liquid_Regular = 0,
	Liquid_Clear   = 1,
	Vev_Within     = 2,
	Vev_Behind     = 3,
}

// Matches DiriGlassSurface in glass_bridge.h byte-for-byte.
Glass_Surface :: struct {
	id:          u32,
	q_at:        i32,
	x, y, w, h:  f32,
	radius:      f32,
	tint_r:      f32,
	tint_g:      f32,
	tint_b:      f32,
	tint_a:      f32,
	alpha:       f32,
	kind:        i32,
	interactive: i32,
	merge_group: i32,
	tier:        i32,
}

Glass_Token :: struct {
	active: bool,
	q0:     i32,
	tier:   i32,
}

@(private = "file")
Glass_State :: struct {
	inited:             bool,
	exp_active:         bool, // true when launched via DIRI_LIQUID_GLASS or --liquid-glass (enables Ctrl+Opt+G cycling)
	sandbox_active:     bool, // true only inside `--glass-sandbox` (enables Ctrl+Opt+K mock queue preview)
	sandbox_qcount:     int,
	mode:               Glass_Mode,
	toast_timer:        f32,
	surfaces:           [GLASS_MAX_SURFACES]Glass_Surface,
	surf_count:         int,
	mouse_x:            f32,
	mouse_y:            f32,
	mouse_seen:         bool,
	mouse_active:       bool,
	mouse_override:     bool,
	last_composer_rect: Rect,
	last_selbar_rect:   Rect,
}

g_glass: Glass_State

when ODIN_OS == .Darwin {
	foreign import glass_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign glass_lib {
		diri_os_glass_set               :: proc(surfaces: ^Glass_Surface, surface_count: i32) ---
		diri_os_glass_set_pointer       :: proc(x, y: f32, active: bool) ---
		diri_os_glass_get_pointer       :: proc(x, y: ^f32, active: ^bool) ---
		diri_os_glass_available         :: proc() -> bool ---
		diri_os_glass_interactive_avail :: proc() -> bool ---
		diri_os_glass_env_mode          :: proc() -> i32 ---
		diri_os_window_number           :: proc() -> u32 ---
		diri_os_glass_capture_window    :: proc(path: cstring) -> bool ---
		diri_os_glass_overlay_bytes     :: proc() -> i32 ---
	}
}

glass_init_once :: proc() {
	if g_glass.inited do return
	g_glass.inited = true
	when ODIN_OS == .Darwin && !ODIN_TEST {
		m := diri_os_glass_env_mode()
		if m >= 0 && m <= i32(Glass_Mode.Sidebar) {
			g_glass.mode = Glass_Mode(m)
			if m != 0 do g_glass.exp_active = true
		}
	}
}

glass_set_mode :: proc(m: Glass_Mode) {
	g_glass.inited = true
	g_glass.mode = m
	if m != .Off do g_glass.exp_active = true
}

glass_mode_label :: proc(m: Glass_Mode) -> string {
	switch m {
	case .Off:     return "Baseline (off)"
	case .Regular: return "Liquid Glass · Regular"
	case .Clear:   return "Liquid Glass · Clear"
	case .Vev:     return "NSVisualEffectView"
	case .Sidebar: return "Liquid Glass · Sidebar"
	}
	return ""
}

// Handles Ctrl+Opt+G to cycle modes live when the experiment was enabled on launch.
glass_handle_keys :: proc(events: []Event) -> bool {
	glass_init_once()
	if !g_glass.exp_active do return false
	for &ev in events {
		if ev.kind == .Key_Down && ev.key == .G &&
		   (ev.mods & MOD_CTRL) != 0 && (ev.mods & MOD_ALT) != 0 && (ev.mods & MOD_CMD) == 0 {
			_ = glass_cycle_mode()
			g_glass.toast_timer = 1.6
			ev.kind = .None
			return true
		}
		if g_glass.sandbox_active && ev.kind == .Key_Down && ev.key == .K &&
		   (ev.mods & MOD_CTRL) != 0 && (ev.mods & MOD_ALT) != 0 && (ev.mods & MOD_CMD) == 0 {
			g_glass.sandbox_qcount = (g_glass.sandbox_qcount + 1) % 3
			glass_sandbox_set_queued(g_glass.sandbox_qcount)
			ev.kind = .None
			return true
		}
	}
	return false
}

glass_draw_mode_toast :: proc(dl: ^Draw_List, sheet: Rect, hdr_h, dt: f32, th: ^Theme) -> bool {
	if g_glass.toast_timer <= 0 do return false
	g_glass.toast_timer = max(0.0, g_glass.toast_timer - dt)
	alpha := clamp(g_glass.toast_timer / 0.25, 0.0, 1.0)
	lbl := glass_mode_label(g_glass.mode)
	tw := max(120.0, measure_text(lbl, 12.0, .Medium) + 28.0)
	tr_r := Rect{sheet.x + (sheet.w - tw) * 0.5, sheet.y + hdr_h + 12.0, tw, 28.0}
	tx_c := th.text; tx_c[3] *= alpha
	if glass_enabled() {
		tok := glass_surface_begin(dl, GLASS_ID_MODE_TOAST, tr_r, 14.0, alpha = alpha)
		draw_text_center(dl, lbl, tr_r, 12.0, tx_c, .Medium)
		glass_surface_end(dl, tok)
	} else {
		bg_c := th.surfaces[4]; bg_c[3] *= alpha
		bd_c := th.border_strong; bd_c[3] *= alpha
		draw_rect(dl, tr_r, bg_c, 14.0, bd_c, 1.0)
		draw_text_center(dl, lbl, tr_r, 12.0, tx_c, .Medium)
	}
	return g_glass.toast_timer > 0
}

glass_parse_mode :: proc(s: string) -> Glass_Mode {
	low := strings.to_lower(s, context.temp_allocator)
	switch low {
	case "", "1", "on", "true", "regular": return .Regular
	case "clear":                          return .Clear
	case "vev", "vibrancy":                return .Vev
	case "sidebar", "all":                 return .Sidebar
	case "0", "off", "false":              return .Off
	}
	return .Regular
}

glass_cycle_mode :: proc() -> Glass_Mode {
	glass_init_once()
	next := Glass_Mode((int(g_glass.mode) + 1) % (int(Glass_Mode.Sidebar) + 1))
	g_glass.mode = next
	return next
}

glass_mode :: proc() -> Glass_Mode {
	glass_init_once()
	return g_glass.mode
}

glass_enabled :: proc() -> bool {
	if skin_is_active_opaque() do return false
	when ODIN_OS != .Darwin {
		return false
	} else {
		glass_init_once()
		return g_glass.mode != .Off
	}
}

glass_sidebar_enabled :: proc() -> bool {
	return glass_enabled() && g_glass.mode == .Sidebar
}

glass_has_surfaces :: proc() -> bool {
	return g_glass.surf_count > 0
}

// Maps each glass surface ID to its stacking tier:
//   Tier 0: persistent workspace glass (composer, jump pill, preview card, selection bar, sidebar)
//   Tier 1: floating popups / dropdowns / palettes (sit above Tier 0 overlay so they natively blur
//           workspace glass + text underneath without causing the composer to snap to solid)
glass_surface_tier :: proc(id: u32) -> i32 {
	switch id {
	case GLASS_ID_COMPOSER, GLASS_ID_JUMP_BTN, GLASS_ID_PREVIEW_CARD,
	     GLASS_ID_SIDEBAR, GLASS_ID_QUEUE_TRAY:
		return 0
	}
	return 1
}

// Pure single-pass Metal Liquid Glass draws in exact painter's order inside the single main
// render pass, so modals, image zoom, drop veils, and tooltips automatically composite over glass
// without suppression hacks.
glass_workspace_covered :: proc() -> bool {
	return false
}

// True when a composer-anchored popup sits directly over the chat bottom band.
glass_composer_popup_open :: proc() -> bool {
	return g_app.mention_popup.open || g_stash.open || g_stash.open_sp.value > 0.02 || g_ctx_pop.open || g_ctx_pop.sp.value > 0.02 || g_acct.open || g_acct.sp.value > 0.02 || g_perm_ui.menu_open || g_ring.phase == .Open || g_ring.leaving || behavior_is_open(&g_app.beh, ID_MODE_MENU)
}

glass_frame_begin :: proc() {
	g_glass.surf_count = 0
}

// Tracks live logical pointer position for interactive bevel catchlights without scheduling
// any extra frames when the cursor is stationary.
glass_observe_pointer :: proc(events: []Event, mx, my, win_w, win_h: f32) {
	if g_glass.mouse_override do return
	for &ev in events {
		#partial switch ev.kind {
		case .Mouse_Move, .Mouse_Down, .Mouse_Up, .Scroll:
			g_glass.mouse_seen = true
		}
	}
	if !g_glass.mouse_seen {
		g_glass.mouse_x = -1000.0
		g_glass.mouse_y = -1000.0
		g_glass.mouse_active = false
		return
	}
	g_glass.mouse_x = mx
	g_glass.mouse_y = my
	g_glass.mouse_active = mx >= 0.0 && my >= 0.0 && mx <= win_w && my <= win_h
}

glass_set_pointer_override :: proc(x, y: f32, active: bool) {
	g_glass.mouse_override = true
	g_glass.mouse_seen = true
	g_glass.mouse_x = x
	g_glass.mouse_y = y
	g_glass.mouse_active = active
}

glass_clear_pointer_override :: proc() {
	g_glass.mouse_override = false
}

@(private = "file")
glass_resolve_kind :: proc(force_kind: Glass_Kind) -> i32 {
	if force_kind != .Auto do return i32(force_kind)
	switch g_glass.mode {
	case .Clear:          return i32(Glass_Kind.Liquid_Clear)
	case .Vev:            return i32(Glass_Kind.Vev_Within)
	case .Regular, .Sidebar, .Off:
		return i32(Glass_Kind.Liquid_Regular)
	}
	return i32(Glass_Kind.Liquid_Regular)
}

// Registers a pure-Metal Liquid Glass surface at `r` at the exact current Draw_List quad index
// (`q_at = dl.count`). Everything drawn after this call automatically composites on top in
// painter's order inside the single async Metal command buffer.
glass_surface_begin :: proc(
	dl: ^Draw_List,
	id: u32,
	r: Rect,
	radius: f32,
	tint: Color = {},
	alpha: f32 = 1.0,
	interactive: bool = false,
	merge_group: i32 = 0,
	force_kind: Glass_Kind = .Auto,
) -> Glass_Token {
	if !glass_enabled() || r.w < 1.0 || r.h < 1.0 || alpha <= 0.002 do return {}
	if g_glass.surf_count >= GLASS_MAX_SURFACES do return {}
	tier := glass_surface_tier(id)
	eff_kind := force_kind
	if eff_kind == .Auto && id == GLASS_ID_SIDEBAR {
		eff_kind = .Vev_Behind
	}
	if id == GLASS_ID_COMPOSER do g_glass.last_composer_rect = r
	if id == GLASS_ID_SELECTION_BAR do g_glass.last_selbar_rect = r
	eff_interactive := interactive && !(tier == 0 && layer_blocked(&g_app, .Sheet))
	g_glass.surfaces[g_glass.surf_count] = Glass_Surface{
		id          = id,
		q_at        = dl.count,
		x           = r.x,
		y           = r.y,
		w           = r.w,
		h           = r.h,
		radius      = radius,
		tint_r      = tint[0],
		tint_g      = tint[1],
		tint_b      = tint[2],
		tint_a      = tint[3],
		alpha       = clamp(alpha, 0.0, 1.0),
		kind        = glass_resolve_kind(eff_kind),
		interactive = eff_interactive ? 1 : 0,
		merge_group = merge_group,
		tier        = tier,
	}
	g_glass.surf_count += 1
	return Glass_Token{active = true, q0 = dl.count, tier = tier}
}

// No-op in single-pass Metal Liquid Glass: quads emitted after `glass_surface_begin` naturally
// render on top of the glass surface in painter's order.
glass_surface_end :: proc(dl: ^Draw_List, tok: Glass_Token) {
	_ = dl
	_ = tok
}

// The glass under quads [q0, q1) goes where they went (spaces_pane.odin), and is cut at the sides of `sheet`.
glass_surfaces_moved :: proc(q0, q1: i32, dx, a: f32, sheet: Rect) {
	for &s in g_glass.surfaces[:g_glass.surf_count] do if s.q_at >= q0 && s.q_at < q1 {
		x0, x1 := max(s.x + dx, sheet.x), min(s.x + dx + s.w, sheet.x + sheet.w)
		s.x, s.w = x0, max(0, x1 - x0)
		s.alpha *= a
	}
}

glass_overlay_begin :: proc(dl: ^Draw_List, tier: i32 = -1) -> Glass_Token {
	_ = dl
	_ = tier
	return {}
}

glass_overlay_end :: proc(dl: ^Draw_List, tok: Glass_Token) {
	_ = dl
	_ = tok
}

glass_overlay_end_if_intersects :: proc(dl: ^Draw_List, tok: Glass_Token) {
	_ = dl
	_ = tok
}

// Publishes this frame's Metal Liquid Glass surfaces. Pass suppress=true only during full-screen
// takeover effects (screensaver, welcome wave, zoomed-out canvas).
glass_frame_end :: proc(suppress: bool = false) {
	when ODIN_OS == .Darwin {
		if suppress || !glass_enabled() || g_glass.surf_count == 0 {
			diri_os_glass_set_pointer(-1000.0, -1000.0, false)
			diri_os_glass_set(nil, 0)
			return
		}
		diri_os_glass_set_pointer(g_glass.mouse_x, g_glass.mouse_y, g_glass.mouse_active)
		diri_os_glass_set(&g_glass.surfaces[0], i32(g_glass.surf_count))
	} else {
		_ = suppress
	}
}

// ── Live macOS Window Verification Capture (`--render-glass-demo OUT`) ───────
// Launches a real NSWindow against a scratch fixture HOME so WindowServer actually composites
// NSGlassEffectView & NSVisualEffectView, captures real window PNGs via screencapture, and exits.

@(private = "file")
Glass_Demo :: struct {
	active:        bool,
	out_dir:       string,
	step:          int,
	wait:          int,
	done:          bool,
	backdrop_mode: int, // 0 = normal chat, 1 = dark-mode bright white card behind right half of composer, 2 = light-mode dark card behind right half
}

g_glass_demo: Glass_Demo

// Demo-only high-contrast split backdrop behind the composer for adaptive luminance verification.
// Strictly a no-op outside `--render-glass-demo`.
glass_demo_draw_backdrop :: proc(dl: ^Draw_List, comp_r: Rect) {
	if !g_glass_demo.active || g_glass_demo.backdrop_mode == 0 do return
	card := Rect{comp_r.x + comp_r.w * 0.44, comp_r.y - 160.0, comp_r.w * 0.62, 260.0}
	if g_glass_demo.backdrop_mode == 1 {
		// Bright white image/document card scrolling behind dark smoked glass.
		draw_rect(dl, card, Color{0.97, 0.975, 0.99, 1.0}, 14.0, Color{0.82, 0.84, 0.88, 1.0}, 1.0)
		// Subtle accent stripes / content bars inside the white slide.
		draw_rect(dl, Rect{card.x + 20, card.y + 24, card.w - 40, 18}, Color{0.88, 0.90, 0.94, 1.0}, 5.0)
		draw_rect(dl, Rect{card.x + 20, card.y + 56, card.w * 0.65, 14}, Color{0.91, 0.92, 0.95, 1.0}, 4.0)
		draw_rect(dl, Rect{card.x + 20, card.y + 168, card.w - 40, 26}, Color{0.99, 0.995, 1.0, 1.0}, 6.0)
		draw_rect(dl, Rect{card.x + 20, card.y + 204, card.w * 0.72, 22}, Color{0.95, 0.96, 0.98, 1.0}, 6.0)
	} else if g_glass_demo.backdrop_mode == 2 {
		// Dark code/image card scrolling behind light frosted milk-glass.
		draw_rect(dl, card, Color{0.07, 0.08, 0.10, 1.0}, 14.0, Color{0.20, 0.22, 0.26, 1.0}, 1.0)
		draw_rect(dl, Rect{card.x + 20, card.y + 24, card.w - 40, 18}, Color{0.16, 0.18, 0.22, 1.0}, 5.0)
		draw_rect(dl, Rect{card.x + 20, card.y + 56, card.w * 0.65, 14}, Color{0.13, 0.15, 0.19, 1.0}, 4.0)
		draw_rect(dl, Rect{card.x + 20, card.y + 168, card.w - 40, 26}, Color{0.05, 0.06, 0.08, 1.0}, 6.0)
		draw_rect(dl, Rect{card.x + 20, card.y + 204, card.w * 0.72, 22}, Color{0.10, 0.11, 0.14, 1.0}, 6.0)
	}
}

@(private = "file")
glass_demo_capture_window :: proc(path: string) -> bool {
	when ODIN_OS == .Darwin {
		return diri_os_glass_capture_window(strings.clone_to_cstring(path, context.temp_allocator))
	} else {
		_ = path
		return false
	}
}

@(private = "file")
glass_sandbox_set_queued :: proc(count: int) {
	live := app_active_store_thread(&g_app)
	if live == nil do return
	clear(&live.queued)
	samples := [2]string{
		"also click outside the @ menu in composer doesnt work why? isnt it using ui sdk",
		"run the 100-request replay benchmark and compare median vs p95 latency",
	}
	n := clamp(count, 0, len(samples))
	for i in 0 ..< n {
		append(&live.queued, Queued_Message{
			id     = fmt.aprintf("mock-q-%d", i + 1),
			prompt = samples[i],
		})
	}
	live.running = n > 0
}

@(private = "file")
glass_demo_apply_step :: proc(step: int) -> (name: string, ok: bool) {
	g_themes.builtin_auto = false
	for i in 0 ..< g_app.agent_count {
		a := &g_app.agents[i]
		if string(a.id_buf[:a.id_len]) == "t-cblur-1" {
			if g_app.active_agent != i do select_agent(&g_app, i)
			break
		}
	}
	g_app.chat_follow.mode = Chat_Read{}
	mid_off := max(f32(0), (g_app.chat_scroll.content_h - 600) * 0.22)
	g_app.chat_scroll.offset = mid_off

	// Close any open overlays first.
	for g_app.beh.overlay_count > 0 {
		if _, popped := behavior_dismiss_top(&g_app.beh); !popped do break
	}

	// Clear composer draft, mock queue, & text selection unless a step specifically sets one.
	if step < 14 || step >= 18 {
		g_app.composer_field.len = 0
		g_app.composer_field.cursor = 0
		g_app.composer_field.sel_anchor = 0
		composer_clear_attachments(&g_app)
	}
	g_app.words_sel = {}
	mention_popup_close(&g_app.mention_popup)
	glass_sandbox_set_queued(0)
	g_glass_demo.backdrop_mode = 0
	// Deterministic pointer baseline (offscreen) unless a specular sweep step sets a target point.
	glass_set_pointer_override(-1000.0, -1000.0, false)

	switch step {
	case 0:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		return "01_dark_liquid_regular", true
	case 1:
		g_app.dark_mode = true
		glass_set_mode(.Clear)
		return "02_dark_liquid_clear", true
	case 2:
		g_app.dark_mode = true
		glass_set_mode(.Vev)
		return "03_dark_vev_within", true
	case 3:
		g_app.dark_mode = false
		glass_set_mode(.Regular)
		return "04_light_liquid_regular", true
	case 4:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, initial_focus_id = ID_CMD_INPUT, roving_count = 1})
		g_app.overlay_scale.value = 1.0
		g_app.overlay_scale.target = 1.0
		return "05_dark_cmd_palette_glass", true
	case 5:
		g_app.dark_mode = true
		glass_set_mode(.Sidebar)
		return "06_dark_sidebar_glass", true
	case 6:
		g_app.dark_mode = true
		glass_set_mode(.Off)
		return "07_dark_baseline_off", true
	case 7:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		composer_context_clear()
		_ = composer_context_attach_project("diri", "~/code/diri")
		draft := "@diri is the folder /goal keep benchmarking until p95 is under 8ms"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		g_goal_beam.fade = 1.0
		g_goal_beam.shown = true
		g_goal_beam.clock = 0.65
		return "08_dark_goal_beam_glass", true
	case 8:
		composer_context_clear()
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		draft := "Keep composer glass active when dropdowns open"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		model_line_open(0, 0)
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(model_catalog_slice())), roving_index = i32(model_row_by_id(model_selected_id()))})
		g_mln.open.value = 1.0
		g_mln.open.target = 1.0
		return "09_dark_model_picker_glass", true
	case 9:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		g_app.words_sel = Words_Selection{active = true, ax = 480.0, ay = mid_off + 205.0, fx = 760.0, fy = mid_off + 205.0}
		return "10_dark_selection_bar_glass", true
	case 10:
		g_app.dark_mode = false
		glass_set_mode(.Regular)
		g_app.words_sel = Words_Selection{active = true, ax = 480.0, ay = mid_off + 205.0, fx = 760.0, fy = mid_off + 205.0}
		return "11_light_selection_bar_glass", true
	case 11:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		glass_sandbox_set_queued(1)
		draft := "also i wanna see how a queued message looks"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		return "12_dark_queued_glass", true
	case 12:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		glass_sandbox_set_queued(2)
		return "13_dark_queued_multi_glass", true
	case 13:
		g_app.dark_mode = false
		glass_set_mode(.Regular)
		glass_sandbox_set_queued(1)
		draft := "also i wanna see how a queued message looks"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		return "14_light_queued_glass", true
	case 14:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		if len(g_app.composer_attachments) == 0 {
			img_p := os.get_env("DIRI_GLASS_DEMO_IMG", context.temp_allocator)
			if len(img_p) == 0 do img_p = fmt.tprintf("%s/../../docs/images/diri-agent-lineup.png", #directory)
			_ = composer_add_attachment(&g_app, img_p)
			vid_p := os.get_env("DIRI_GLASS_DEMO_VIDEO", context.temp_allocator)
			if len(vid_p) > 0 do _ = composer_add_attachment(&g_app, vid_p)
		}
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		return "15_dark_composer_media", true
	case 15:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		if g_glass_demo.wait == 0 && !g_zoom.open && g_zoom.prev_n > 0 {
			zoom_open(&g_zoom.prev[0])
		}
		return "16_dark_composer_zoom_open", true
	case 16:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		if g_glass_demo.wait == 0 && g_zoom.open {
			zoom_close()
		}
		return "17_dark_composer_zoom_closing", true
	case 17:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		if g_zoom.open do zoom_close()
		g_zoom.active = false
		composer_clear_attachments(&g_app)
		glass_sandbox_set_queued(1)
		draft := "@"
		copy(g_app.composer_field.buf[:1], draft)
		g_app.composer_field.len = 1
		g_app.composer_field.cursor = 1
		g_app.composer_field.sel_anchor = 1
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		mention_popup_sync(&g_app.mention_popup, "@", 1)
		return "18_dark_mention_queued_glass", true
	case 18:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		draft := "Walk me through the triage latency breakdown"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		cr := g_glass.last_composer_rect
		if cr.w > 10 {
			glass_set_pointer_override(cr.x + 12.0, cr.y + cr.h * 0.5, true)
		}
		return "19_dark_specular_left", true
	case 19:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		draft := "Walk me through the triage latency breakdown"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		cr := g_glass.last_composer_rect
		if cr.w > 10 {
			glass_set_pointer_override(cr.x + cr.w * 0.5, cr.y + 8.0, true)
		}
		return "20_dark_specular_center", true
	case 20:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		draft := "Walk me through the triage latency breakdown"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		cr := g_glass.last_composer_rect
		if cr.w > 10 {
			glass_set_pointer_override(cr.x + cr.w - 12.0, cr.y + cr.h * 0.5, true)
		}
		return "21_dark_specular_right", true
	case 21:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		draft := "Walk me through the triage latency breakdown"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		cr := g_glass.last_composer_rect
		if cr.w > 10 {
			glass_set_pointer_override(cr.x + cr.w * 0.5, cr.y - 260.0, true)
		}
		return "22_dark_specular_outside", true
	case 22:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		g_app.words_sel = Words_Selection{active = true, ax = 480.0, ay = mid_off + 205.0, fx = 760.0, fy = mid_off + 205.0}
		sr := g_glass.last_selbar_rect
		if sr.w > 10 {
			glass_set_pointer_override(sr.x + 18.0, sr.y + sr.h * 0.5, true)
		}
		return "23_dark_specular_selbar", true
	case 23:
		g_app.dark_mode = false
		glass_set_mode(.Regular)
		draft := "Walk me through the triage latency breakdown"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		cr := g_glass.last_composer_rect
		if cr.w > 10 {
			glass_set_pointer_override(cr.x + 12.0, cr.y + cr.h * 0.5, true)
		}
		return "24_light_specular_left", true
	case 24:
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		g_glass_demo.backdrop_mode = 1
		draft := "Compare median and p95 latency across the direct API and connection pool runs"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		return "25_dark_bright_backdrop_legibility", true
	case 25:
		g_app.dark_mode = false
		glass_set_mode(.Regular)
		g_glass_demo.backdrop_mode = 2
		draft := "Compare median and p95 latency across the direct API and connection pool runs"
		n := min(len(draft), len(g_app.composer_field.buf))
		copy(g_app.composer_field.buf[:n], draft[:n])
		g_app.composer_field.len = n
		g_app.composer_field.cursor = n
		g_app.composer_field.sel_anchor = n
		return "26_light_dark_backdrop_legibility", true
	case 26:
		vid_p := os.get_env("DIRI_GLASS_DEMO_VIDEO", context.temp_allocator)
		if len(vid_p) == 0 do return "", false
		g_app.dark_mode = true
		glass_set_mode(.Regular)
		if g_glass_demo.wait == 0 {
			_ = composer_add_attachment(&g_app, vid_p)
			for i in 0 ..< g_zoom.prev_n {
				if g_zoom.prev[i].is_video {
					zoom_open(&g_zoom.prev[i])
					break
				}
			}
		}
		return "27_dark_video_preview", true
	}
	return "", false
}

// Called once per frame from app_frame when `--render-glass-demo` is running.
glass_demo_tick :: proc() -> bool {
	if !g_glass_demo.active || g_glass_demo.done do return false
	if g_glass_demo.wait == 0 || g_glass_demo.wait == 3 {
		// Re-apply on frame 3 too so initial chat_scroll.content_h layout is populated on step 0.
		if _, ok := glass_demo_apply_step(g_glass_demo.step); !ok {
			g_glass_demo.done = true
			os.exit(0)
		}
	}
	g_glass_demo.wait += 1
	// Let AppKit + WindowServer composite ~14 frames before taking the window screenshot.
	if g_glass_demo.wait < 14 {
		return true
	}
	name, ok := glass_demo_apply_step(g_glass_demo.step)
	if ok {
		path := fmt.tprintf("%s/%s.png", g_glass_demo.out_dir, name)
		captured := glass_demo_capture_window(path)
		when ODIN_OS == .Darwin {
			ov_mb := f64(diri_os_glass_overlay_bytes()) / 1048576.0
			fmt.printf("glass-demo [%d] %s -> %s (overlay_vram=%.2f MB, zoom_open=%v active=%v t=%.3f)\n",
				g_glass_demo.step, name, captured ? "OK" : "FAILED", ov_mb, g_zoom.open, g_zoom.active, g_zoom.t.value)
		} else {
			fmt.printf("glass-demo [%d] %s -> %s\n",
				g_glass_demo.step, name, captured ? "OK" : "FAILED")
		}
	}
	g_glass_demo.step += 1
	g_glass_demo.wait = 0
	return true
}

glass_demo_render_main :: proc(args: []string) -> int {
	when ODIN_OS != .Darwin {
		_ = args
		fmt.eprintln("render-glass-demo: macOS only")
		return 1
	} else {
		out := strings.trim_right(args[0], "/")
		if !strings.has_prefix(out, "/") {
			fmt.eprintln("render-glass-demo: give an absolute OUT path")
			return 2
		}
		wl_mkdir_all(out)
		home := fmt.aprintf("%s/home", out)
		wl_mkdir_all(home)
		os.set_env("HOME", home)
		composer_blur_fixture(home)

		fmt.printf("glass-demo: NSGlassEffectView available=%v interactive(macOS27)=%v\n",
			diri_os_glass_available(), diri_os_glass_interactive_avail())

		g_welcome_headless = true
		app_init()
		models_ensure_catalog()
		themes_store_init(themes_default_path())
		if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
			g_app.client.has_state = true
			sync_app_from_daemon(&g_app)
		}
		glass_set_mode(.Regular)
		g_glass_demo = Glass_Demo{active = true, out_dir = out, step = 0, wait = 0}
		diri_os_run("Diri Liquid Glass Experiment", 1280, 820, app_frame)
		return 0
	}
}

// Interactive mock-data sandbox (`--glass-sandbox DIR [mode]`):
// Opens an isolated Diri window backed by scratch fixture data (never touches ~/.diri-odin or any
// running daemon). Press Ctrl+Opt+G to cycle modes live, Cmd+Shift+L for dark/light, Cmd+K for
// Command Palette, or type "/goal" in the composer.
glass_sandbox_main :: proc(args: []string) -> int {
	when ODIN_OS != .Darwin {
		_ = args
		fmt.eprintln("glass-sandbox: macOS only")
		return 1
	} else {
		home := strings.trim_right(args[0], "/")
		if !strings.has_prefix(home, "/") {
			fmt.eprintln("glass-sandbox: give an absolute DIR path")
			return 2
		}
		wl_mkdir_all(home)
		os.set_env("HOME", home)
		composer_blur_fixture(home)

		g_welcome_headless = true
		app_init()
		models_ensure_catalog()
		themes_store_init(themes_default_path())
		if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
			g_app.client.has_state = true
			sync_app_from_daemon(&g_app)
		}
		for i in 0 ..< g_app.agent_count {
			a := &g_app.agents[i]
			if string(a.id_buf[:a.id_len]) == "t-cblur-1" {
				select_agent(&g_app, i)
				break
			}
		}
		g_app.chat_follow.mode = Chat_Read{}
		g_app.chat_scroll.offset = 240.0
		mode := len(args) > 1 ? glass_parse_mode(args[1]) : Glass_Mode.Regular
		glass_set_mode(mode)
		g_glass.sandbox_active = true
		g_glass.sandbox_qcount = 1
		glass_sandbox_set_queued(1)
		g_glass.toast_timer = 2.0
		diri_os_run("Diri — Liquid Glass Sandbox (Ctrl+Opt+G mode · Ctrl+Opt+K queue)", 1280, 820, app_frame)
		return 0
	}
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

@(test)
test_cmdp_esc_updates_palette_bounds_same_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_app := new(App_State)
	saved_app^ = g_app
	saved_folders := new(Folder_Palette_State)
	saved_folders^ = g_folders
	saved_cmd_layout := g_cmd_layout
	saved_glass := g_glass
	saved_welcome := g_welcome_headless
	defer {
		g_app = saved_app^
		g_folders = saved_folders^
		free(saved_app)
		free(saved_folders)
		g_cmd_layout = saved_cmd_layout
		g_glass = saved_glass
		g_welcome_headless = saved_welcome
	}
	g_welcome_headless = true
	g_glass = {}
	g_app = {}
	g_folders = {}
	g_cmd_layout = {}
	app_init()

	quads := make([]Quad, 8192)
	defer delete(quads)
	qc: i32
	bg: [4]f32
	dark: bool
	ime: [4]f32

	run_one :: proc(ev: []Event, quads: []Quad, qc: ^i32, bg: ^[4]f32, dark: ^bool, ime: ^[4]f32) {
		_ = app_frame(len(ev) > 0 ? &ev[0] : nil, i32(len(ev)), 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), qc, bg, dark, ime)
	}

	// Settle initial frame.
	run_one(nil, quads, &qc, &bg, &dark, &ime)

	// Open Cmd+P (Folder palette) — bounds must match folder list height on the opening frame.
	open_ev := [1]Event{{kind = .Key_Down, key = .P, mods = MOD_CMD}}
	run_one(open_ev[:], quads, &qc, &bg, &dark, &ime)
	testing.expect(t, behavior_is_open(&g_app.beh, ID_CMD_MENU), "Cmd+P must open ID_CMD_MENU")
	testing.expect(t, folder_palette_active(&g_app), "Cmd+P must activate folder palette")
	top_open, has_open := behavior_top_overlay(&g_app.beh)
	testing.expect(t, has_open, "overlay must be on stack")
	expected_open_h := 52.0 + 10.0 + cmd_list_height() + 12.0
	testing.expect_value(t, top_open.bounds.h, expected_open_h)

	// Press Esc ONCE to exit folder chip back to Actions — bounds MUST expand on this exact frame
	// (previously stayed clipped at the short Folders height for ~500ms until the next caret blink!).
	esc_ev := [1]Event{{kind = .Key_Down, key = .Escape}}
	run_one(esc_ev[:], quads, &qc, &bg, &dark, &ime)
	testing.expect(t, behavior_is_open(&g_app.beh, ID_CMD_MENU), "first Esc stays in Cmd+K Actions")
	testing.expect(t, !folder_palette_active(&g_app), "first Esc leaves folder palette")
	top_esc, has_esc := behavior_top_overlay(&g_app.beh)
	testing.expect(t, has_esc, "Cmd+K overlay must remain on stack")
	expected_actions_h := 52.0 + 10.0 + cmd_list_height() + 12.0
	testing.expect(t, expected_actions_h > expected_open_h, "Actions palette should be taller than empty Folders")
	testing.expect_value(t, top_esc.bounds.h, expected_actions_h)
}

@(test)
test_glass_experiment_defaults_off :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := g_glass
	defer g_glass = saved
	g_glass = {}
	testing.expect(t, !glass_enabled(), "glass experiment must default off")
	testing.expect_value(t, glass_mode(), Glass_Mode.Off)
}

@(test)
test_glass_single_pass_painters_order :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return // glass surfaces are a Mac thing: none are drawn elsewhere
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return // run alone, nothing else has made the atlas
	saved_app := new(App_State)
	saved_app^ = g_app
	saved_glass := g_glass
	saved_welcome := g_welcome_headless
	defer {
		g_app = saved_app^
		free(saved_app)
		g_glass = saved_glass
		g_welcome_headless = saved_welcome
	}
	g_welcome_headless = true
	g_app = {}
	g_glass = {}
	app_init()
	glass_set_mode(.Regular)

	quads := make([]Quad, 8192)
	defer delete(quads)
	qc: i32
	bg: [4]f32
	dark: bool
	ime: [4]f32

	// 1. Composer + Model Picker: both emit in painter's order (composer q_at < picker q_at < total qc).
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = 1})
	g_mln.open.value = 1.0
	g_mln.open.target = 1.0
	_ = app_frame(nil, 0, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)

	comp_q := i32(-1)
	pick_q := i32(-1) // the backdrop the model names stand on
	for i in 0 ..< g_glass.surf_count {
		s := g_glass.surfaces[i]
		if s.id == GLASS_ID_COMPOSER do comp_q = s.q_at
	}
	for reg in g_composer_blur_regions[:g_composer_blur_count] do if reg.veil > 0 do pick_q = reg.q0
	testing.expect(t, comp_q >= 0 && pick_q > comp_q && pick_q < qc, "Model Picker must render strictly after Composer in painter's order")

	// 2. Composer + Cmd+K: Cmd+K renders strictly after Composer (and its dimmer quad) in painter's order.
	_, _ = behavior_dismiss_top(&g_app.beh)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, initial_focus_id = ID_CMD_INPUT, roving_count = 1})
	_ = app_frame(nil, 0, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)

	comp_q = -1
	cmd_q := i32(-1)
	for i in 0 ..< g_glass.surf_count {
		s := g_glass.surfaces[i]
		if s.id == GLASS_ID_COMPOSER do comp_q = s.q_at
		if s.id == GLASS_ID_CMD_PALETTE do cmd_q = s.q_at
	}
	testing.expect(t, comp_q >= 0 && cmd_q > comp_q && cmd_q < qc, "Cmd+K must render strictly after Composer + backdrop dimmer")
}

@(test)
test_image_hover_no_layout_shift :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_app := new(App_State)
	saved_app^ = g_app
	saved_zoom := new(Attachment_Zoom)
	saved_zoom^ = g_zoom
	saved_sinline := g_sinline
	defer {
		for a in g_app.composer_attachments do delete(a)
		delete(g_app.composer_attachments)
		composer_inline_reset()
		g_app = saved_app^
		free(saved_app)
		g_zoom = saved_zoom^
		free(saved_zoom)
		g_sinline = saved_sinline
	}
	g_app = {}
	g_zoom = {}
	g_sinline = {}
	composer_inline_reset()
	app_init()
	th := theme_dark()

	// 1. Composer linked thumbnail: y must be identical whether linked/hovered or not.
	img := fmt.tprintf("%s/../../docs/images/diri-agent-lineup.png", #directory)
	append(&g_app.composer_attachments, strings.clone(img))
	_ = composer_inline_insert(&g_app, img)
	ikey := composer_inline_key_for(img)
	testing.expect(t, ikey >= INLINE_TOK_COMPOSER, "composer image should have inline key")

	quads := make([]Quad, 2048)
	defer delete(quads)
	ime: [4]f32
	hit: Composer_Attachment_Hit
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	g_zoom.cur_n = 0
	_, _, _, _ = draw_ff_input_message(&dl, Rect{100, 500, 600, 120}, &g_app.composer_field, "", "Claude", {}, false, true, false, 1.0, &th, .Default, -100, -100, false, &ime, g_app.composer_attachments[:], &hit)
	testing.expect(t, g_zoom.cur_n >= 1, "unhovered composer thumbnail registers")
	y_idle := g_zoom.cur[0].r.y
	r_center_x := g_zoom.cur[0].r.x + g_zoom.cur[0].r.w * 0.5
	r_center_y := g_zoom.cur[0].r.y + g_zoom.cur[0].r.h * 0.5

	dl = Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	g_zoom.cur_n = 0
	_, _, _, _ = draw_ff_input_message(&dl, Rect{100, 500, 600, 120}, &g_app.composer_field, "", "Claude", {}, false, true, false, 1.0, &th, .Default, r_center_x, r_center_y, false, &ime, g_app.composer_attachments[:], &hit)
	testing.expect_value(t, g_cinline.hover_key, ikey)
	testing.expect_value(t, g_zoom.cur[0].r.y, y_idle)

	// 2. Sent message linked thumbnail: y must be identical whether linked or not.
	atts := [1]string{img}
	msg_key := ZOOM_KEY_CHAT | u64(0x100)
	dl = Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	g_zoom.cur_n = 0
	_ = draw_user_attachments(&dl, atts[:], 700, 200, 500, &th, msg_key, u128(1))
	testing.expect_value(t, g_zoom.cur_n, 1)
	sent_y_idle := g_zoom.cur[0].r.y

	g_sinline.hover_msg = msg_key
	g_sinline.hover_idx = 1
	dl = Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	g_zoom.cur_n = 0
	_ = draw_user_attachments(&dl, atts[:], 700, 200, 500, &th, msg_key, u128(1))
	testing.expect_value(t, g_zoom.cur[0].r.y, sent_y_idle)
}

@(test)
test_video_attachment_detection_and_layout :: proc(t: ^testing.T) {
	testing.expect(t, attachment_is_video("/tmp/demo.mp4"))
	testing.expect(t, attachment_is_video("/tmp/Clip.MOV"))
	testing.expect(t, attachment_is_video("/tmp/screen.webm"))
	testing.expect(t, !attachment_is_video("/tmp/photo.png"))
	testing.expect(t, !attachment_is_image("/tmp/demo.mp4"))
	testing.expect(t, att_is_video_path("/tmp/demo.MP4"))
	testing.expect(t, att_is_video_path("/tmp/clip.mkv"))
	testing.expect(t, !att_is_video_path("/tmp/notes.txt"))

	atts := [2]string{"/tmp/photo.png", "/tmp/demo.mp4"}
	L := user_att_layout(atts[:], 400)
	testing.expect_value(t, L.count, 2)
	testing.expect(t, L.items[0].is_img && !L.items[0].is_vid)
	testing.expect(t, !L.items[1].is_img && L.items[1].is_vid)
	testing.expect_value(t, L.items[1].r.w, USER_VIDEO_W)
	testing.expect_value(t, L.items[1].r.h, USER_THUMB)
}

@(test)
test_mention_first_open_instant :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	st := new(Mention_Popup_State)
	defer free(st)
	// Brand-new zero-initialized state (first '@' press after launch): open_sp starts at 0.
	mention_popup_sync(st, "@", 1)
	testing.expect(t, st.open && st.candidate_count > 0, "first @ must open with candidates")
	testing.expect_value(t, st.open_sp.value, f32(1.0))

	th := theme_dark()
	quads := make([]Quad, 2048)
	defer delete(quads)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	anchor := Rect{300, 680, 640, 80}
	// Even with a tiny 2ms dt right after a mouse move, Frame 1 must render at full size immediately.
	_, anim := draw_mention_autocomplete_popup(&dl, st, anchor, &th, -100, -100, 0.002)
	testing.expect(t, !anim, "first @ open must not spend 200ms scaling/fading in")
	testing.expect(t, dl.count > 0 && st.popup_rect.w >= 280.0 && st.popup_rect.h > 40.0, "first @ must be fully visible on Frame 1")
}

@(test)
test_cmdk_hover_snaps_on_open_and_resets_on_esc :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_app := new(App_State); saved_app^ = g_app
	saved_folders := new(Folder_Palette_State); saved_folders^ = g_folders
	saved_cmd_layout := g_cmd_layout
	saved_glass := g_glass
	saved_welcome := g_welcome_headless
	defer {
		g_app = saved_app^
		g_folders = saved_folders^
		free(saved_app)
		free(saved_folders)
		g_cmd_layout = saved_cmd_layout
		g_glass = saved_glass
		g_welcome_headless = saved_welcome
	}
	g_welcome_headless = true
	g_glass = {}
	g_app = {}
	g_folders = {}
	g_cmd_layout = {}
	app_init()
	glass_set_mode(.Regular)

	quads := make([]Quad, 8192)
	defer delete(quads)
	qc: i32
	bg: [4]f32
	dark: bool
	ime: [4]f32

	// Open Cmd+K: cmd_hover snaps immediately to row 0 (no 20-frame fade-in).
	open_ev := [1]Event{{kind = .Key_Down, key = .K, mods = MOD_CMD}}
	_ = app_frame(&open_ev[0], 1, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)
	testing.expect(t, behavior_is_open(&g_app.beh, ID_CMD_MENU), "Cmd+K must open palette")
	testing.expect(t, g_app.cmd_hover.active && g_app.cmd_hover.opacity.value == 1.0, "cmd_hover must snap to row 0 on Frame 1")

	// Close with Esc: cmd_hover resets immediately (zero trailing fade frames while closed).
	esc_ev := [1]Event{{kind = .Key_Down, key = .Escape}}
	_ = app_frame(&esc_ev[0], 1, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)
	testing.expect(t, !behavior_is_open(&g_app.beh, ID_CMD_MENU), "Esc must close palette")
	testing.expect(t, !g_app.cmd_hover.active, "cmd_hover must reset immediately on close")
}

@(test)
test_glass_pointer_uniform_and_zero_idle_wakeups :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_app := new(App_State); saved_app^ = g_app
	saved_glass := g_glass
	saved_welcome := g_welcome_headless
	defer {
		g_app = saved_app^
		free(saved_app)
		g_glass = saved_glass
		g_welcome_headless = saved_welcome
	}
	g_welcome_headless = true
	g_app = {}
	g_glass = {}
	app_init()
	glass_set_mode(.Regular)

	quads := make([]Quad, 8192)
	defer delete(quads)
	qc: i32
	bg: [4]f32
	dark: bool
	ime: [4]f32

	// 1. Before any pointer event, pointer must start inactive (no stray catchlight at 0,0).
	_ = app_frame(nil, 0, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)
	testing.expect(t, !g_glass.mouse_active, "pointer must start inactive before first mouse event")

	// 2. Move pointer near the composer: logical coordinates and active=true propagate to g_glass & C bridge.
	move_ev := [1]Event{{kind = .Mouse_Move, x = 420.0, y = 740.0}}
	_ = app_frame(&move_ev[0], 1, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)
	testing.expect(t, g_glass.mouse_active, "in-window Mouse_Move must activate glass pointer")
	testing.expect_value(t, g_glass.mouse_x, f32(420.0))
	testing.expect_value(t, g_glass.mouse_y, f32(740.0))
	when ODIN_OS == .Darwin {
		cx, cy: f32
		cact: bool
		diri_os_glass_get_pointer(&cx, &cy, &cact)
		testing.expect(t, cact, "C bridge pointer must be active")
		testing.expect_value(t, cx, f32(420.0))
		testing.expect_value(t, cy, f32(740.0))
	}

	// Composer surface must carry interactive=1 when uncovered.
	comp_inter := i32(-1)
	for i in 0 ..< g_glass.surf_count {
		if g_glass.surfaces[i].id == GLASS_ID_COMPOSER do comp_inter = g_glass.surfaces[i].interactive
	}
	when ODIN_OS == .Darwin {
		testing.expect_value(t, comp_inter, i32(1))
	}

	// 3. When pointer stops moving, springs settle and app_frame returns false (strictly 0 idle wakeups).
	// Unfocus composer so caret/smooth typing is quiet, then run settle frames with no events.
	g_app.beh.focused_id = 0
	for _ in 0 ..< 120 {
		_ = app_frame(nil, 0, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)
	}
	still_anim := app_frame(nil, 0, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)
	testing.expect(t, !still_anim, "stationary pointer over interactive glass must schedule 0 idle frames")
	testing.expect(t, g_glass.mouse_active, "stationary pointer inside window remains active for next redraw")

	// 4. Open Cmd+K modal: Cmd+K itself is interactive=1 while covered composer (tier 0) drops to interactive=0.
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, initial_focus_id = ID_CMD_INPUT, roving_count = 1})
	_ = app_frame(nil, 0, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)
	when ODIN_OS == .Darwin {
		cmd_inter := i32(-1)
		comp_covered := i32(-1)
		for i in 0 ..< g_glass.surf_count {
			s := g_glass.surfaces[i]
			if s.id == GLASS_ID_CMD_PALETTE do cmd_inter = s.interactive
			if s.id == GLASS_ID_COMPOSER do comp_covered = s.interactive
		}
		testing.expect_value(t, cmd_inter, i32(1))
		testing.expect_value(t, comp_covered, i32(0))
	}
	_, _ = behavior_dismiss_top(&g_app.beh)

	// 5. Mouse exit (-1000, -1000) deactivates pointer in both Odin and C bridge.
	exit_ev := [1]Event{{kind = .Mouse_Move, x = -1000.0, y = -1000.0}}
	_ = app_frame(&exit_ev[0], 1, 1280, 820, 1.0 / 60.0, raw_data(quads), i32(len(quads)), &qc, &bg, &dark, &ime)
	testing.expect(t, !g_glass.mouse_active, "offscreen mouse exit must deactivate glass pointer")
	when ODIN_OS == .Darwin {
		diri_os_glass_get_pointer(&cx, &cy, &cact)
		testing.expect(t, !cact, "C bridge pointer must deactivate on mouse exit")
	}
}
