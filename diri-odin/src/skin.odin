package diri

// First-class extensible OS Skin architecture.
//
// Skins sit cleanly on top of Theme without scattering per-skin conditionals across the UI:
// every visual surface (chrome backdrop, titlebar, buttons, inset text fields, scrollbars,
// indeterminate progress bars, list selections, traffic lights, typography) is described
// declaratively by `Skin_Spec` and rendered through `skin_draw_*` helpers backed by procedural
// shader materials (Kinds 33..36 in shader.metal and plat/quad.shader).
//
// Adding future OS skins (Windows XP Luna, Macintosh System 1, Windows 95, NeXTSTEP):
//   1. Add an enum member to `Skin_Id`
//   2. Add its declarative `Skin_Spec` entry in `SKIN_SPECS` and palette in `skin_apply_theme`
//   3. Add any new shader material variant in Kinds 33..36 if needed.

import "core:math"
import "core:os"
import "core:strings"

Skin_Id :: enum u8 {
	Default       = 0, // Modern Fluid Functionalism
	Mac_OS_X_Aqua = 1, // Mac OS X 10.0–10.2 Cheetah/Jaguar Aqua (2001–2002)
	Plugin        = 2, // Loaded dynamically from an installed skin plugin (`skin.json`)
}

Skin_Surface_Material :: enum u8 {
	Flat,           // Standard translucent/solid surface
	Aqua_Pinstripe, // Luminous 4pt-period horizontal white/pale-grey Jaguar pinstripes
	Classic_Bevel,  // Solid classic 3D chrome (#C0C0C0) + horizontal gradient titlebar (#000080 -> #1084D0)
}

Skin_Button_Style :: enum u8 {
	Flat,
	Aqua_Gel,         // Multi-stop glass capsule with top specular cap, bottom caustic & pulse
	Classic_3D_Bevel, // Authentic 2px raised/sunken Win95/98 chiseled 3D button
}

Skin_Input_Style :: enum u8 {
	Flat,
	Inset_Bevel,    // Pure white recessed well with top/left inner shadow + outer focus halo
	Classic_Sunken, // Crisp 0px square pure-white well with 2px sunken 3D Win95 border
}

Skin_Scrollbar_Style :: enum u8 {
	Overlay,          // Modern slim overlay thumb
	Aqua_Gel_Track,   // Always-visible recessed track + glossy Aqua blue gel thumb capsule
	Classic_3D_Track, // Classic dithered track + raised 3D bevel thumb + square arrow caps
}

Skin_Progress_Style :: enum u8 {
	Matrix_Dots,      // Default animated dot pattern
	Aqua_Barber_Pole, // Animated diagonal glossy blue-and-white glass cylinder
	Classic_Blocks,   // Sunken 3D trough with animated marching navy-blue blocks
}

Skin_Selection_Style :: enum u8 {
	Pill,           // Soft translucent pill highlight
	Full_Row_Gloss, // Saturated OS selection bar with inverted crisp white text
	Classic_Solid,  // Crisp 0px solid OS selection bar (Win95 #000080 navy + white ink)
}

Skin_Traffic_Style :: enum u8 {
	Native_OS,     // Platform default window controls
	Aqua_Orb,      // Classic 2001 glossy red/yellow/green glass orbs with hover symbols
	Classic_Win95, // Classic raised 3D square bevelled [ _ ] [ □ ] [ × ] caption buttons
}

Skin_Screensaver_Style :: enum u8 {
	Diri_Ribbon,     // Default: Diri's flying ribbon
	Aqua_Flurry,     // Mac OS X 10.2 Jaguar Flurry luminous swirling streams
	Win95_Mystify,   // Windows 95 Mystify Your Mind bouncing neon wireframes
	Win95_Starfield, // Windows 95 3D Starfield Simulation warp stars
	Win7_Bubbles,    // Windows 7 Aero iridescent floating soap bubbles
}

Skin_Button_Kind :: enum u8 {
	Primary,      // Primary pulsing action (e.g. Send, OK)
	Secondary,    // Clear/white gel button (Stop, Cancel, toolbar controls)
	Select_Cap,   // Clear gel body with blue right-hand popup arrows cap
	Toolbar_Icon, // Subtle chrome icon pill
}

Skin_Spec :: struct {
	id:                  Skin_Id,
	name:                string,
	chrome_material:     Skin_Surface_Material,
	button_style:        Skin_Button_Style,
	input_style:         Skin_Input_Style,
	scrollbar_style:     Skin_Scrollbar_Style,
	progress_style:      Skin_Progress_Style,
	selection_style:     Skin_Selection_Style,
	traffic_style:       Skin_Traffic_Style,
	screensaver:         Skin_Screensaver_Style,
	opaque_window:       bool, // Disables modern frosted translucency / Liquid Glass / composer blur
	owns_palette:        bool, // Skin owns its full OS color palette (hides conflicting Mode/Theme/Tint controls)
	flush_sheet:         bool, // Flush classic panes separated by 1px dividers (no floating sheet gap)
	always_scrollbars:   bool, // Classic non-overlay always-visible scrollbars when overflowing
	etched_chrome_text:  bool, // Subtle 0 1px 0 white etch under chrome headers
	pulse_primary_btn:   bool, // Classic Aqua breathing primary button
	sheet_radius:        f32,
	dialog_radius:       f32,
	menu_radius:         f32,
	popover_radius:      f32,
	card_radius:         f32,
	tooltip_radius:      f32,
	input_radius:        f32,
	control_radius:      f32,
	row_radius:          f32,
	group_radius:        f32,
	pane_radius:         f32,
	traffic_orb_diam:    f32,
	idle_logo_alpha:     f32,
	caption_bar_h:       f32, // >0: dedicated classic OS window caption bar above Diri's toolbar row (e.g. 26pt Win95)
	ui_font:             string, // "" = system default; "Lucida Grande" for Aqua
	pinstripe_hi:        Color,
	pinstripe_lo:        Color,
	selection_top:       Color,
	selection_bot:       Color,
	selection_fg:        Color,
	divider:             Color,
	focus_halo:          Color,
	text_sel_bg:         Color,
	user_bubble_bg:      Color,
	user_bubble_border:  Color,
	chrome_bg:           Color,
	titlebar_left:       Color,
	titlebar_right:      Color,
	titlebar_fg:         Color,
	bevel_hi:            Color,
	bevel_hi_inner:      Color,
	bevel_lo_inner:      Color,
	bevel_lo:            Color,
	progress_fill:       Color,
}

QUAD_SKIN_SURFACE     :: f32(33.0)
QUAD_SKIN_GEL         :: f32(34.0)
QUAD_SKIN_BARBER_POLE :: f32(35.0)
QUAD_SKIN_INSET_WELL  :: f32(36.0)

@(rodata)
SKIN_SPECS := [Skin_Id]Skin_Spec {
	.Default = {
		id              = .Default,
		name            = "Default",
		chrome_material = .Flat,
		button_style    = .Flat,
		input_style     = .Flat,
		scrollbar_style = .Overlay,
		progress_style  = .Matrix_Dots,
		selection_style = .Pill,
		traffic_style   = .Native_OS,
		sheet_radius    = 14.0,
		dialog_radius   = 16.0,
		menu_radius     = 12.0,
		popover_radius  = 12.0,
		card_radius     = 12.0,
		tooltip_radius  = 7.0,
		input_radius    = 16.0,
		control_radius  = 14.0,
		row_radius      = -1.0, // full pill
		group_radius    = 16.0,
		pane_radius     = 12.0,
		traffic_orb_diam = 12.0,
		idle_logo_alpha = 0.50,
		ui_font         = "",
	},
	.Mac_OS_X_Aqua = {
		id                 = .Mac_OS_X_Aqua,
		name               = "Mac OS X Aqua",
		chrome_material    = .Aqua_Pinstripe,
		button_style       = .Aqua_Gel,
		input_style        = .Inset_Bevel,
		scrollbar_style    = .Aqua_Gel_Track,
		progress_style     = .Aqua_Barber_Pole,
		selection_style    = .Full_Row_Gloss,
		traffic_style      = .Aqua_Orb,
		screensaver        = .Aqua_Flurry,
		opaque_window      = true,
		owns_palette       = true,
		flush_sheet        = true,
		always_scrollbars  = true,
		etched_chrome_text = true,
		pulse_primary_btn  = true,
		sheet_radius       = 0.0,
		dialog_radius      = 6.0,
		menu_radius        = 3.0,
		popover_radius     = 5.0,
		card_radius        = 5.0,
		tooltip_radius     = 2.0,
		input_radius       = 2.0,
		control_radius     = 14.0,
		row_radius         = 2.0,
		group_radius       = 5.0,
		pane_radius        = 4.0,
		traffic_orb_diam   = 15.5,
		idle_logo_alpha    = 0.95,
		ui_font            = "Lucida Grande",
		// Sampled 1:1 from genuine Mac OS X 10.2 Jaguar PNGs (light #FCFCFC / dark #EFEFF1, ~5% airy milk-glass delta):
		pinstripe_hi       = Color{0xFC / 255.0, 0xFC / 255.0, 0xFC / 255.0, 1.0},
		pinstripe_lo       = Color{0xEF / 255.0, 0xEF / 255.0, 0xF1 / 255.0, 1.0},
		selection_top      = Color{0x52 / 255.0, 0x90 / 255.0, 0xE3 / 255.0, 1.0},
		selection_bot      = Color{0x38 / 255.0, 0x75 / 255.0, 0xD7 / 255.0, 1.0},
		selection_fg       = Color{1.0, 1.0, 1.0, 1.0},
		divider            = Color{0xA1 / 255.0, 0xA1 / 255.0, 0xA1 / 255.0, 1.0},
		focus_halo         = Color{0x6C / 255.0, 0xA6 / 255.0, 0xEB / 255.0, 0.90},
		text_sel_bg        = Color{0xB5 / 255.0, 0xD5 / 255.0, 0xFF / 255.0, 0.85},
		user_bubble_bg     = Color{0xED / 255.0, 0xF4 / 255.0, 0xFC / 255.0, 1.0},
		user_bubble_border = Color{0xBD / 255.0, 0xD2 / 255.0, 0xE8 / 255.0, 1.0},
	},
	.Plugin = {
		id              = .Default,
		name            = "Default",
		sheet_radius    = 14.0,
		dialog_radius   = 16.0,
		menu_radius     = 12.0,
		popover_radius  = 12.0,
		card_radius     = 12.0,
		tooltip_radius  = 7.0,
		input_radius    = 16.0,
		control_radius  = 14.0,
		row_radius      = -1.0,
		group_radius    = 16.0,
		pane_radius     = 12.0,
		traffic_orb_diam = 12.0,
		idle_logo_alpha = 0.50,
	},
}

skin_spec :: #force_inline proc(id: Skin_Id) -> Skin_Spec {
	if id == .Plugin {
		if e := skin_plugin_at(g_app.skin_plugin_slot); e != nil do return e.spec
		return SKIN_SPECS[.Default]
	}
	if int(id) < 0 || int(id) >= len(Skin_Id) do return SKIN_SPECS[.Default]
	return SKIN_SPECS[id]
}

active_skin_spec :: #force_inline proc() -> Skin_Spec {
	return app_skin_spec(&g_app)
}

app_skin_spec :: #force_inline proc(app: ^App_State) -> Skin_Spec {
	if app == nil do return SKIN_SPECS[.Default]
	if app.skin == .Plugin {
		if e := skin_plugin_at(app.skin_plugin_slot); e != nil do return e.spec
		return SKIN_SPECS[.Default]
	}
	return skin_spec(app.skin)
}

theme_skin :: #force_inline proc(th: ^Theme) -> Skin_Spec {
	if th == nil do return SKIN_SPECS[.Default]
	if th.skin == .Plugin {
		if e := skin_plugin_at(th.skin_plugin_slot); e != nil do return e.spec
		return SKIN_SPECS[.Default]
	}
	return skin_spec(th.skin)
}

skin_is_classic_selection :: #force_inline proc(th: ^Theme) -> bool {
	st := theme_skin(th).selection_style
	return st == .Full_Row_Gloss || st == .Classic_Solid
}

skin_toolbar_has_dark_bg :: #force_inline proc(th: ^Theme) -> bool {
	sp := theme_skin(th)
	return sp.caption_bar_h <= 0.5 && sp.titlebar_fg[3] > 0.01
}

skin_titlebar_fg :: #force_inline proc(th: ^Theme, fallback: Color) -> Color {
	if skin_toolbar_has_dark_bg(th) do return theme_skin(th).titlebar_fg
	return fallback
}

skin_caption_bar_h :: #force_inline proc() -> f32 {
	return active_skin_spec().caption_bar_h
}

skin_primary_btn_fg :: #force_inline proc(th: ^Theme) -> Color {
	if theme_skin(th).button_style == .Classic_3D_Bevel do return th.text
	return th.primary_fg
}

skin_name :: proc(id: Skin_Id) -> string {
	return skin_spec(id).name
}

skin_is_opaque :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).opaque_window
}

skin_is_active_opaque :: #force_inline proc() -> bool {
	return skin_spec(g_app.skin).opaque_window
}

skin_flush_sheet :: #force_inline proc() -> bool {
	return skin_spec(g_app.skin).flush_sheet
}

// Width of the classic non-overlay scrollbar track reserved on the right edge (0 for overlay skins).
skin_scrollbar_gutter :: #force_inline proc() -> f32 {
	return skin_spec(g_app.skin).always_scrollbars ? 15.0 : 0.0
}

skin_sheet_radius :: #force_inline proc(th: ^Theme) -> f32 {
	return theme_skin(th).sheet_radius
}

// Universal skin-resolved corner radius for any surface elevation level (0..7).
// Every menu, popover, card, dialog, and sheet automatically adapts to the active OS skin.
skin_surface_radius :: #force_inline proc(th: ^Theme, level: int, fallback: f32) -> f32 {
	sp := theme_skin(th)
	if sp.id == .Default do return fallback
	switch level {
	case 1: return sp.sheet_radius
	case 2: return min(fallback, sp.card_radius)
	case 3: return min(fallback, sp.popover_radius)
	case 4: return min(fallback, sp.menu_radius)
	case 5: return sp.dialog_radius
	}
	return min(fallback, sp.popover_radius)
}

skin_input_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.input_style != .Flat ? min(fallback, sp.input_radius) : fallback
}

skin_row_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.row_radius >= 0 ? sp.row_radius : fallback
}

skin_group_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.id != .Default ? min(fallback, sp.group_radius) : fallback
}

skin_pane_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.id != .Default ? min(fallback, sp.pane_radius) : fallback
}

skin_tooltip_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.id != .Default ? sp.tooltip_radius : fallback
}

// Optional environment override for testing, screenshots, and recording (`DIRI_SKIN=aqua`).
// Applied only on initial boot so the user can still switch skins live in Settings > Appearance.
@(private = "file")
g_skin_env_boot_done := false
@(private = "file")
g_skin_user_overrode := false

skin_mark_user_chosen :: proc() {
	g_skin_user_overrode = true
	g_skin_env_boot_done = true
}

skin_apply_env_once :: proc(app: ^App_State, force_boot: bool = false) {
	when !ODIN_TEST {
		if g_skin_user_overrode do return
		if !force_boot && g_skin_env_boot_done do return
		g_skin_env_boot_done = true
		raw := os.get_env("DIRI_SKIN", context.temp_allocator)
		if len(raw) == 0 do return
		if env_skin, has_env := skin_parse_name(raw); has_env {
			app.skin = env_skin
			app.skin_plugin_len = 0
			app.skin_plugin_slot = 0
			return
		}
		skin_plugins_sync()
		if slot, ok := skin_plugin_find(raw); ok {
			if e := skin_plugin_at(slot); e != nil {
				app.skin = .Plugin
				app.skin_plugin_slot = slot
				app.skin_plugin_len = copy(app.skin_plugin_buf[:], e.plugin_id)
			}
		}
	}
}

skin_from_env :: proc() -> (Skin_Id, bool) {
	raw := os.get_env("DIRI_SKIN", context.temp_allocator)
	if len(raw) == 0 do return .Default, false
	return skin_parse_name(raw)
}

skin_parse_name :: proc(raw: string) -> (Skin_Id, bool) {
	s := strings.to_lower(strings.trim_space(raw), context.temp_allocator)
	switch s {
	case "default", "modern", "fluid", "0":
		return .Default, true
	case "aqua", "macosx", "mac_os_x_aqua", "mac-os-x-aqua", "jaguar", "cheetah", "1":
		return .Mac_OS_X_Aqua, true
	}
	return .Default, false
}

// Applies an OS skin's authentic palette & tokens onto a Theme (additive over theme_light/dark).
skin_apply_theme :: proc(th: ^Theme, id: Skin_Id) {
	th.skin = id
	if id == .Default do return
	sp := skin_spec(id)
	switch id {
	case .Default, .Plugin:
		return
	case .Mac_OS_X_Aqua:
		th.dark = false
		th.custom = true
		th.grain = 0
		// Crisp opaque 2001 Jaguar balance: luminous pinstripe chrome + pure white reading canvas.
		th.surfaces = {
			0 = rgba_hex(0xEFEFEF, 1.0), // Window frame / sidebar chrome (pinstriped by shader)
			1 = rgba_hex(0xFFFFFF, 1.0), // Crisp pure-white reading canvas
			2 = rgba_hex(0xF5F7FA, 1.0), // Subtle recessed code blocks / wells
			3 = rgba_hex(0xFFFFFF, 1.0), // Floating peek / inputs / cards
			4 = rgba_hex(0xFFFFFF, 0.99), // Menus / popovers (crisp white Aqua menu)
			5 = rgba_hex(0xEFEFEF, 1.0), // Dialogs / Settings (pinstriped by shader)
			6 = rgba_hex(0xFFFFFF, 1.0),
			7 = rgba_hex(0xFFFFFF, 1.0),
		}
		th.border         = rgba_hex(0xB8B8B8)
		th.border_strong  = rgba_hex(0x888888)
		th.hover_fill     = Color{0.22, 0.46, 0.84, 0.11}
		th.active_fill    = sp.selection_bot
		th.pressed_fill   = Color{0.22, 0.46, 0.84, 0.22}
		th.text           = rgba_hex(0x000000)
		th.text_secondary = rgba_hex(0x2B2B2B)
		th.text_muted     = rgba_hex(0x5E5E5E)
		th.primary_bg     = rgba_hex(0x2B72D6)
		th.primary_fg     = rgba_hex(0xFFFFFF)
		th.focus_ring     = sp.focus_halo
		th.backdrop       = Color{0, 0, 0, 0.22}
		th.tooltip_bg     = rgba_hex(0xFFFFD8) // Classic Mac OS X pale buttercream yellow tooltip!
		th.tooltip_fg     = rgba_hex(0x000000)
		th.status_active  = rgba_hex(0x2EA043)
		th.status_waiting = rgba_hex(0xD9820B)
		th.status_ready   = rgba_hex(0x6E6E73)
		// Authentic Aqua text selection (#B5D5FF) & high-contrast syntax colors on light code wells
		th.tok = {
			.Selection      = sp.text_sel_bg,
			.Term_Selection = sp.text_sel_bg,
			.Link           = rgba_hex(0x1655B8),
			.Kw             = rgba_hex(0x7C218C),
			.Str            = rgba_hex(0xA31515),
			.Num            = rgba_hex(0x1C00CF),
			.Typ            = rgba_hex(0x1B5E8A),
			.Fn             = rgba_hex(0x2E5D2B),
			.Tag            = rgba_hex(0x881280),
		}
		// Classic Mac OS X Terminal.app light palette (crisp ink on white)
		th.term_ansi = {
			0x000000, 0x990000, 0x008800, 0x996600, 0x0000B2, 0x990099, 0x008899, 0xBFBFBF,
			0x666666, 0xD92B2B, 0x00A600, 0xB27D00, 0x1E5FD9, 0xCC00CC, 0x00A6B2, 0x222222,
		}
	}
}

@(private = "file")
g_synced_skin_font: [64]u8
@(private = "file")
g_synced_skin_font_len: int
@(private = "file")
g_synced_skin_custom_tl := false
@(private = "file")
g_synced_skin_hide_tl := false
@(private = "file")
g_synced_skin_init := false

// Pushes skin-level platform state (UI font, custom/hidden traffic lights) only on change.
skin_sync_platform :: proc(sp: Skin_Spec) {
	want_hide := sp.caption_bar_h > 0.5
	want_tl := !want_hide && sp.traffic_style != .Native_OS
	same_font := len(sp.ui_font) == g_synced_skin_font_len && string(g_synced_skin_font[:g_synced_skin_font_len]) == sp.ui_font
	if g_synced_skin_init && same_font && g_synced_skin_custom_tl == want_tl && g_synced_skin_hide_tl == want_hide do return
	g_synced_skin_font_len = copy(g_synced_skin_font[:], sp.ui_font)
	g_synced_skin_custom_tl = want_tl
	g_synced_skin_hide_tl = want_hide
	g_synced_skin_init = true
	when !ODIN_TEST {
		cfont := strings.clone_to_cstring(sp.ui_font, context.temp_allocator)
		diri_os_set_ui_font(cfont)
		diri_os_set_hide_traffic_lights(want_hide)
		diri_os_set_custom_traffic_lights(want_tl)
	}
}

// ── Procedural Skin Drawing Primitives ───────────────────────────────────────

// Crisp pixel-exact 2px chiseled 3D bevel rectangle (raised or sunken, Win95 / NeXTSTEP / Classic).
skin_draw_bevel_box :: proc(dl: ^Draw_List, r_in: Rect, fill: Color, sp: Skin_Spec, sunken: bool = false, soft: bool = false) {
	rx := math.round(r_in.x)
	ry := math.round(r_in.y)
	rw := math.round(r_in.x + r_in.w) - rx
	rh := math.round(r_in.y + r_in.h) - ry
	if rw < 2 || rh < 2 do return
	r := Rect{rx, ry, rw, rh}
	draw_rect(dl, r, fill, 0)
	tl_out := sunken ? sp.bevel_lo_inner : sp.bevel_hi
	tl_in  := sunken ? sp.bevel_lo : sp.bevel_hi_inner
	br_in  := sunken ? sp.bevel_hi_inner : sp.bevel_lo_inner
	br_out := sunken ? sp.bevel_hi : sp.bevel_lo
	if soft {
		tl_in = sunken ? sp.bevel_lo_inner : sp.bevel_hi
		br_out = sunken ? sp.bevel_hi : sp.bevel_lo_inner
	}
	// Outer 1px frame
	draw_rect(dl, Rect{r.x, r.y, r.w, 1}, tl_out)
	draw_rect(dl, Rect{r.x, r.y, 1, r.h}, tl_out)
	draw_rect(dl, Rect{r.x, r.y + r.h - 1, r.w, 1}, br_out)
	draw_rect(dl, Rect{r.x + r.w - 1, r.y, 1, r.h}, br_out)
	// Inner 1px bevel
	if !soft && r.w > 4 && r.h > 4 {
		draw_rect(dl, Rect{r.x + 1, r.y + 1, r.w - 2, 1}, tl_in)
		draw_rect(dl, Rect{r.x + 1, r.y + 1, 1, r.h - 2}, tl_in)
		draw_rect(dl, Rect{r.x + 1, r.y + r.h - 2, r.w - 2, 1}, br_in)
		draw_rect(dl, Rect{r.x + r.w - 2, r.y + 1, 1, r.h - 2}, br_in)
	}
}

// Draws an OS chrome surface backdrop (e.g. Aqua pinstripes or Classic 3D grey). Returns true if drawn.
skin_draw_chrome_backdrop :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, radius: f32 = 0, border_w: f32 = 0) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .Flat do return false
	if sp.chrome_material == .Classic_Bevel {
		bg := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		if border_w > 0 {
			skin_draw_bevel_box(dl, r, bg, sp, sunken = false)
		} else {
			draw_rect(dl, r, bg, 0)
		}
		return true
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = sp.pinstripe_hi[0], g = sp.pinstripe_hi[1], b = sp.pinstripe_hi[2], a = 1.0,
		border_r = sp.pinstripe_lo[0], border_g = sp.pinstripe_lo[1], border_b = sp.pinstripe_lo[2], border_a = border_w > 0 ? 1.0 : 0.0,
		corner_radius = radius,
		border_width = border_w,
		kind = QUAD_SKIN_SURFACE,
		u0 = 0.0, v0 = 0.0, u1 = 0.0, v1 = 0.0,
	})
	return true
}

// Draws the OS titlebar/toolbar band across the top of a pane.
skin_draw_titlebar_band :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, active: bool = true) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .Flat do return false
	if sp.chrome_material == .Classic_Bevel {
		win_w := max(f32(320.0), g_app.win_w)
		bg := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		// When the skin has a dedicated Row 1 classic caption bar (`caption_bar_h > 0`),
		// Row 2 is an authentic #C0C0C0 silver toolbar (like Windows 95 Explorer): sidebar flows
		// seamlessly into #C0C0C0, while workspace panes get the 2px sunken 3D top lip (#808080+#000000).
		if sp.caption_bar_h > 0.5 && r.y <= sp.caption_bar_h + 0.5 {
			is_sidebar := r.x <= 1.0 && r.w < win_w - 2.0
			draw_rect(dl, r, bg, 0)
			// Crisp 1px top highlight makes Row 2 read as a real Windows 95 Explorer toolbar band
			draw_rect(dl, Rect{r.x, r.y, r.w, 1.0}, sp.bevel_hi)
			if is_sidebar {
				// Classic 2px etched groove separating toolbar row from Search / session list below
				draw_rect(dl, Rect{r.x, r.y + r.h - 2.0, r.w, 1.0}, sp.bevel_lo_inner)
				draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.bevel_hi)
				// Classic vertical 2px etched toolbar divider at the sidebar/workspace seam
				sx := r.x + r.w - 2.0
				draw_rect(dl, Rect{sx, r.y + 5.0, 1.0, max(0, r.h - 10.0)}, sp.bevel_lo_inner)
				draw_rect(dl, Rect{sx + 1.0, r.y + 5.0, 1.0, max(0, r.h - 10.0)}, sp.bevel_hi)
			} else {
				draw_rect(dl, Rect{r.x, r.y + r.h - 2.0, r.w, 1.0}, sp.bevel_lo_inner)
				draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.bevel_lo)
			}
			return true
		}
		is_top_window := r.y <= 0.5
		is_sidebar := is_top_window && r.x <= 1.0 && r.w < win_w - 2.0
		draw_bar :: proc(dl: ^Draw_List, bar: Rect, sp: Skin_Spec, win_w: f32, span_window: bool) {
			if bar.w <= 1 || bar.h <= 1 do return
			if sp.titlebar_left == sp.titlebar_right {
				draw_rect(dl, bar, sp.titlebar_left, 0)
				return
			}
			c0, c1 := sp.titlebar_left, sp.titlebar_right
			if span_window {
				t0 := clamp(bar.x / max(f32(1.0), win_w), f32(0.0), f32(1.0))
				t1 := clamp((bar.x + bar.w) / max(f32(1.0), win_w), f32(0.0), f32(1.0))
				lerp_c :: #force_inline proc(a, b: Color, t: f32) -> Color {
					return Color{a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, 1.0}
				}
				c0 = lerp_c(sp.titlebar_left, sp.titlebar_right, t0)
				c1 = lerp_c(sp.titlebar_left, sp.titlebar_right, t1)
			}
			draw_push(dl, Quad{
				x = bar.x, y = bar.y, w = bar.w, h = bar.h,
				r = c0[0], g = c0[1], b = c0[2], a = 1.0,
				border_r = c1[0], border_g = c1[1], border_b = c1[2], border_a = 1.0,
				corner_radius = 0,
				kind = QUAD_SKIN_SURFACE,
				u0 = 4.0, v0 = 0.0, u1 = 4.0, v1 = 0.0,
			})
		}
		_ = active
		if is_top_window {
			lip_h := is_sidebar ? f32(1.0) : f32(2.0)
			bar := Rect{r.x, r.y, r.w, max(0, r.h - lip_h)}
			draw_bar(dl, bar, sp, win_w, true)
			if is_sidebar {
				draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.bevel_lo_inner)
			} else {
				draw_rect(dl, Rect{r.x, r.y + r.h - 2.0, r.w, 1.0}, sp.bevel_lo_inner)
				draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.bevel_lo)
			}
			return true
		}
		// Floating dialogs / lower split headers: crisp #000080 bar framed inside #C0C0C0 chrome.
		draw_rect(dl, r, bg, 0)
		bar := Rect{r.x + 3.0, r.y + 3.0, max(0, r.w - 6.0), max(0, r.h - 6.0)}
		draw_bar(dl, bar, sp, win_w, false)
		return true
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = sp.pinstripe_hi[0], g = sp.pinstripe_hi[1], b = sp.pinstripe_hi[2], a = 1.0,
		border_r = sp.pinstripe_lo[0], border_g = sp.pinstripe_lo[1], border_b = sp.pinstripe_lo[2], border_a = 1.0,
		corner_radius = 0,
		kind = QUAD_SKIN_SURFACE,
		u0 = 1.0, v0 = 0.0, u1 = 1.0, v1 = 0.0,
	})
	// Subtle 2pt cast drop shadow onto the crisp white reading canvas below
	draw_rect(dl, Rect{r.x, r.y + r.h, r.w, 1.0}, Color{0, 0, 0, 0.10})
	draw_rect(dl, Rect{r.x, r.y + r.h + 1.0, r.w, 1.0}, Color{0, 0, 0, 0.04})
	return true
}

// Draws a skin-styled button (Aqua Gel or Classic Win95 3D Bevel).
// Pixel-snapped 20x18 Win95 titlebar button rect, vertically locked to the exact same
// baseline as `skin_draw_traffic_lights` (`toolbar_row_center_y()`).
skin_classic_titlebar_btn_rect :: proc(r: Rect, align_right: bool = false) -> Rect {
	bw := math.round(min(r.w, f32(20.0)))
	bh := math.round(min(r.h, f32(18.0)))
	bx := math.round(align_right ? (r.x + r.w - bw) : (r.x + (r.w - bw) * 0.5))
	by := math.round(math.round(r.y + r.h * 0.5) - bh * 0.5)
	return Rect{bx, by, bw, bh}
}

// Returns true if the skin rendered the button; callers fall back to flat `draw_rect` for `.Default`.
skin_draw_button :: proc(
	dl: ^Draw_List,
	r: Rect,
	radius: f32,
	th: ^Theme,
	kind: Skin_Button_Kind,
	hovered: bool = false,
	pressed: bool = false,
	pulse_sec: f64 = -1.0,
) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Classic_3D_Bevel {
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		if hovered && !pressed {
			face = Color{min(1.0, face[0] + 0.03), min(1.0, face[1] + 0.03), min(1.0, face[2] + 0.03), 1.0}
		}
		if kind == .Select_Cap {
			// Classic Win95 combo box: crisp sunken white box + raised 3D square arrow button on right
			skin_draw_bevel_box(dl, r, rgba_hex(0xFFFFFF), sp, sunken = true)
			cw := min(f32(18.0), max(12.0, r.h - 4.0))
			cap := Rect{r.x + r.w - cw - 2.0, r.y + 2.0, cw, max(4.0, r.h - 4.0)}
			skin_draw_bevel_box(dl, cap, face, sp, sunken = pressed)
			return true
		}
		if kind == .Primary {
			// Classic Win95 default button: crisp 1px black outer ring + raised 3D bevel inside
			draw_rect(dl, r, rgba_hex(0x000000), 0)
			inner := rect_inset(r, 1.0)
			skin_draw_bevel_box(dl, inner, face, sp, sunken = pressed)
			return true
		}
		skin_draw_bevel_box(dl, r, face, sp, sunken = pressed)
		return true
	}
	rad := radius > 0 ? radius : r.h * 0.5
	// Crisp 1pt Jaguar gel drop shadow beneath pill
	draw_shadow(dl, r, rad, 2.5, 1.0, Color{0, 0, 0, kind == .Primary ? 0.24 : 0.14})
	variant: f32
	param: f32
	switch kind {
	case .Primary:
		variant = 0.0
		if sp.pulse_primary_btn && pulse_sec >= 0 {
			// Authentic Jaguar ~1.65s gentle breathing sine wave
			param = f32(0.5 + 0.5 * math.sin(pulse_sec * 3.8))
		} else if pressed {
			param = 1.0
		} else if hovered {
			param = 0.65
		}
	case .Secondary, .Toolbar_Icon:
		variant = 1.0
		param = pressed ? 2.0 : (hovered ? 1.0 : 0.0)
	case .Select_Cap:
		variant = 4.0
		param = pressed ? 2.0 : (hovered ? 1.0 : 0.0)
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = rad,
		border_width = 1.0,
		kind = QUAD_SKIN_GEL,
		u0 = variant, v0 = param, u1 = variant, v1 = param,
	})
	return true
}

// Draws a crisp recessed pure-white input/composer well (Aqua inset well or Win95 2px sunken 3D well).
skin_draw_input_well :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme, focused: bool, allow_pill: bool = false) -> bool {
	sp := theme_skin(th)
	if sp.input_style == .Flat do return false
	if sp.input_style == .Classic_Sunken {
		skin_draw_bevel_box(dl, r, rgba_hex(0xFFFFFF), sp, sunken = true)
		if focused && r.w > 4 && r.h > 4 {
			draw_rect(dl, rect_inset(r, 1.0), {}, 0, sp.focus_halo, 1.0)
		}
		return true
	}
	rad := allow_pill ? radius : min(radius, sp.input_radius)
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1.0, g = 1.0, b = 1.0, a = 1.0,
		border_r = sp.focus_halo[0], border_g = sp.focus_halo[1], border_b = sp.focus_halo[2], border_a = sp.focus_halo[3],
		corner_radius = rad,
		border_width = focused ? 1.0 : 0.0,
		shadow_blur = focused ? 4.0 : 0.0,
		kind = QUAD_SKIN_INSET_WELL,
	})
	return true
}

// Unified popover/menu/toast container for components that don't go through `draw_surface`.
skin_draw_popover_box :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, level: int = 4, fallback_r: f32 = 12.0, alpha: f32 = 1.0, shadow_tier: int = 2) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	if sp.chrome_material == .Classic_Bevel {
		bg := surface_color(th, level)
		bg[3] *= alpha
		skin_draw_bevel_box(dl, r, bg, sp, sunken = false)
		return true
	}
	rad := skin_surface_radius(th, level, fallback_r)
	if shadow_tier >= 2 {
		draw_shadow(dl, r, rad, 18.0, 6.0, Color{0, 0, 0, 0.22 * alpha})
		draw_shadow(dl, r, rad, 3.0, 1.0, Color{0, 0, 0, 0.12 * alpha})
	} else if shadow_tier == 1 {
		draw_shadow(dl, r, rad, 10.0, 3.0, Color{0, 0, 0, 0.14 * alpha})
	}
	bg := surface_color(th, level)
	bg[3] *= alpha
	bdr := th.border_strong
	bdr[3] *= alpha
	draw_rect(dl, r, bg, rad, bdr, 1.0)
	// Subtle crisp inner white highlight along top edge for classic Aqua/OS polish
	if r.w > 8 && r.h > 8 {
		draw_rect(dl, Rect{r.x + 1, r.y + 1, r.w - 2, 1}, Color{1, 1, 1, 0.72 * alpha})
	}
	return true
}

// Draws a skin-styled inset/etched sidebar or inline card (Feature Tips, Update Note, etc.).
skin_draw_card :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, hovered: bool = false, alpha: f32 = 1.0, fallback_r: f32 = 12.0) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	if sp.chrome_material == .Classic_Bevel {
		bg := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		if hovered do bg = Color{min(1.0, bg[0] + 0.04), min(1.0, bg[1] + 0.04), min(1.0, bg[2] + 0.04), alpha}
		else do bg[3] = alpha
		skin_draw_bevel_box(dl, r, bg, sp, sunken = false)
		return true
	}
	rad := min(fallback_r, sp.card_radius)
	draw_shadow(dl, r, rad, 3.0, 1.0, Color{0, 0, 0, 0.08 * alpha})
	bg := hovered ? Color{0.93, 0.96, 1.0, 0.96 * alpha} : Color{0.985, 0.985, 0.99, 0.94 * alpha}
	bdr := hovered ? Color{0.34, 0.56, 0.85, 0.85 * alpha} : Color{0.66, 0.66, 0.68, 0.90 * alpha}
	draw_rect(dl, r, bg, rad, bdr, 1.0)
	if r.w > 6 && r.h > 6 {
		// Subtle recessed/etched Aqua top sheen inside the card
		draw_rect(dl, Rect{r.x + 1.5, r.y + 1.0, r.w - 3.0, 1.0}, Color{1, 1, 1, 0.85 * alpha})
	}
	return true
}

// Draws a classic recessed group box for grouped sidebar rows (e.g., split-pane session groups).
skin_draw_split_group :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	if sp.chrome_material == .Classic_Bevel {
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		skin_draw_bevel_box(dl, r, face, sp, sunken = true, soft = true)
		return true
	}
	rad := sp.group_radius
	// Authentic Mac OS X NSBox recessed group well over pinstripes (cleanly frames sharp r=2 selected rows)
	draw_rect(dl, r, Color{0, 0, 0, 0.045}, rad, Color{0.72, 0.72, 0.75, 0.85}, 1.0)
	if r.w > 8 && r.h > 6 {
		draw_rect(dl, Rect{r.x + 2, r.y + r.h, r.w - 4, 1.0}, Color{1, 1, 1, 0.72})
	}
	return true
}

// Draws a classic OS split-pane divider + authentic handle on hover/drag.
skin_draw_split_divider :: proc(dl: ^Draw_List, ln: Rect, is_col, active, hovered: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	if sp.chrome_material == .Classic_Bevel {
		line_col := active ? sp.selection_top : (hovered ? sp.bevel_lo : sp.bevel_lo_inner)
		draw_rect(dl, ln, line_col)
		if is_col {
			draw_rect(dl, Rect{ln.x, ln.y + 1.0, ln.w, 1.0}, sp.bevel_hi)
		} else {
			draw_rect(dl, Rect{ln.x + 1.0, ln.y, 1.0, ln.h}, sp.bevel_hi)
		}
		if active || hovered {
			cx := ln.x + ln.w * 0.5
			cy := ln.y + ln.h * 0.5
			grip := is_col ? Rect{cx - 16.0, cy - 3.0, 32.0, 6.0} : Rect{cx - 3.0, cy - 16.0, 6.0, 32.0}
			face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
			skin_draw_bevel_box(dl, grip, active ? sp.selection_top : face, sp, sunken = active, soft = true)
		}
		return true
	}
	line_col := active ? rgba_hex(0x3875D7) : (hovered ? rgba_hex(0x6C6C70) : sp.divider)
	draw_rect(dl, ln, line_col)
	// Subtle bright bevel edge beside the 1px divider rule
	if is_col {
		draw_rect(dl, Rect{ln.x, ln.y + 1.0, ln.w, 1.0}, Color{1, 1, 1, 0.65})
	} else {
		draw_rect(dl, Rect{ln.x + 1.0, ln.y, 1.0, ln.h}, Color{1, 1, 1, 0.65})
	}
	if !active && !hovered do return true
	// Classic Mac OS X Aqua NSSplitView centered dimple dot cluster / grab pill
	cx := ln.x + ln.w * 0.5
	cy := ln.y + ln.h * 0.5
	pill := is_col ? Rect{cx - 18.0, cy - 3.0, 36.0, 6.0} : Rect{cx - 3.0, cy - 18.0, 6.0, 36.0}
	_ = skin_draw_button(dl, pill, 3.0, th, active ? .Primary : .Secondary, hovered, active, -1.0)
	dot_col := active ? Color{1, 1, 1, 0.90} : Color{0.36, 0.36, 0.40, 0.85}
	for off in ([3]f32{-6.0, 0.0, 6.0}) {
		dx := is_col ? cx + off - 1.0 : cx - 1.0
		dy := is_col ? cy - 1.0 : cy + off - 1.0
		draw_rect(dl, Rect{dx, dy, 2.0, 2.0}, dot_col, 1.0)
	}
	return true
}

// Draws a classic OS sidebar resize handle along the sidebar/workspace seam when hovered or dragged.
skin_draw_sidebar_seam_grip :: proc(dl: ^Draw_List, x, height: f32, active: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	return skin_draw_split_divider(dl, Rect{x, 0, 1.0, height}, false, active, true, th)
}

// Unified menu/popover row highlight (uses full-row selection bar for classic skins).
skin_draw_menu_row :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, active: bool, fallback_r: f32 = 8.0, destructive: bool = false) -> bool {
	if !active do return false
	sp := theme_skin(th)
	if sp.selection_style == .Pill do return false
	if destructive {
		draw_rect(dl, r, Color{0.80, 0.16, 0.16, 0.96}, max(f32(0), sp.row_radius))
		return true
	}
	return skin_draw_selection_row(dl, r, max(f32(0), sp.row_radius), th)
}

// Draws a crisp secondary sub-toolbar strip (Browser, Phone, Diff/Files, Plugin toolbars).
skin_draw_toolbar_strip :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .Flat do return false
	_ = skin_draw_chrome_backdrop(dl, r, th, 0, 0)
	if !skin_draw_groove(dl, r.x, r.y + r.h - 2.0, r.w, th) {
		draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.divider)
	}
	return true
}

// Draws a skin-styled tab / segment button.
skin_draw_tab :: proc(dl: ^Draw_List, r: Rect, active, hovered: bool, th: ^Theme, radius: f32 = -1.0) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Classic_3D_Bevel {
		if active {
			draw_rect(dl, r, sp.selection_top, 0)
			skin_draw_bevel_box(dl, r, sp.selection_top, sp, sunken = true, soft = true)
		} else {
			face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
			if hovered do face = Color{min(1.0, face[0] + 0.04), min(1.0, face[1] + 0.04), min(1.0, face[2] + 0.04), 1.0}
			skin_draw_bevel_box(dl, r, face, sp, sunken = false)
		}
		return true
	}
	rad := radius >= 0 ? radius : r.h * 0.5
	if active {
		return skin_draw_button(dl, r, rad, th, .Primary, hovered, false, -1.0)
	}
	return skin_draw_button(dl, r, rad, th, .Secondary, hovered, false, -1.0)
}

// High-contrast label color for skin-styled tabs/segments.
skin_tab_fg :: #force_inline proc(th: ^Theme, active, hovered: bool, fallback: Color) -> Color {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return fallback
	if active do return sp.selection_fg
	return hovered ? th.text : th.text_secondary
}

// Outer frame for segmented controls (Interact|Pin, Unified|Split, Last turn|Uncommitted|Branch|Commits).
skin_draw_segmented_bar :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Classic_3D_Bevel {
		skin_draw_bevel_box(dl, r, sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0), sp, sunken = true, soft = true)
		return true
	}
	rad := min(r.h * 0.5, 6.0)
	draw_rect(dl, r, Color{0, 0, 0, 0.04}, rad, Color{0.68, 0.68, 0.70, 0.85}, 1.0)
	return true
}

// Draws a glossy Aqua jewel orb dot (e.g. recording dot, status jewel, or color swatch) reusing Kind 34 variant 3.
skin_draw_jewel_dot :: proc(dl: ^Draw_List, r: Rect, fill, rim: Color, alpha: f32, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = fill[0], g = fill[1], b = fill[2], a = alpha,
		border_r = rim[0], border_g = rim[1], border_b = rim[2], border_a = alpha,
		corner_radius = min(r.w, r.h) * 0.5,
		kind = QUAD_SKIN_GEL,
		u0 = 3.0, v0 = 0.0, u1 = 3.0, v1 = 0.0,
	})
	return true
}

// Draws a glossy colored rounded tile (e.g. custom project folder badge or selected color icon tile).
skin_draw_tinted_tile :: proc(dl: ^Draw_List, r: Rect, fill: Color, radius: f32, th: ^Theme, alpha: f32 = 1.0) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	rad := min(radius, min(r.w, r.h) * 0.32)
	base := Color{fill[0], fill[1], fill[2], fill[3] * alpha}
	rim  := Color{fill[0] * 0.52, fill[1] * 0.52, fill[2] * 0.52, 0.92 * alpha}
	draw_rect(dl, r, base, rad, rim, 1.0)
	// Upper glass specular reflection cap
	gloss := Rect{r.x + 1.5, r.y + 1.0, max(1.0, r.w - 3.0), max(1.0, r.h * 0.44)}
	draw_rect(dl, gloss, Color{1, 1, 1, 0.34 * alpha}, max(1.0, rad - 1.0))
	// Subtle lower internal caustic brighten
	bot := Rect{r.x + 2.0, r.y + r.h * 0.64, max(1.0, r.w - 4.0), max(1.0, r.h * 0.28)}
	draw_rect(dl, bot, Color{1, 1, 1, 0.14 * alpha}, max(1.0, rad - 1.0))
	return true
}

// Draws a skin-appropriate selection/hover halo ring around circular color swatches.
skin_draw_swatch_ring :: proc(dl: ^Draw_List, ring: Rect, selected, hovered: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.selection_style == .Pill do return false
	if selected {
		draw_rect(dl, rect_inset(ring, -1.0), {}, (ring.w + 2.0) * 0.5, Color{sp.focus_halo[0], sp.focus_halo[1], sp.focus_halo[2], 0.50}, 2.0)
		draw_rect(dl, ring, {}, ring.w * 0.5, sp.selection_bot, 1.5)
		return true
	}
	if hovered {
		draw_rect(dl, ring, {}, ring.w * 0.5, Color{sp.selection_bot[0], sp.selection_bot[1], sp.selection_bot[2], 0.55}, 1.5)
		return true
	}
	return false
}

// Iconic 2002 Mac OS X Jaguar recessed capsule search field well (like Finder / Mail Search),
// or crisp sunken classic search input for square-bevel skins.
skin_draw_search_pill :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, hovered: bool = false) -> bool {
	sp := theme_skin(th)
	if sp.input_style == .Classic_Sunken {
		return skin_draw_input_well(dl, r, 0, th, hovered, allow_pill = false)
	}
	return skin_draw_input_well(dl, r, r.h * 0.5, th, hovered, allow_pill = true)
}

// Draws a skin-styled hover highlight with hairline edge (used on list rows).
skin_draw_hover_row :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme, opacity: f32 = 1.0) -> bool {
	sp := theme_skin(th)
	if sp.selection_style == .Pill do return false
	rad := sp.row_radius >= 0 ? sp.row_radius : radius
	if sp.selection_style == .Classic_Solid {
		fill := Color{sp.selection_top[0], sp.selection_top[1], sp.selection_top[2], 0.14 * opacity}
		bdr  := Color{sp.selection_top[0], sp.selection_top[1], sp.selection_top[2], 0.42 * opacity}
		draw_rect(dl, r, fill, rad, bdr, 1.0)
		return true
	}
	fill := Color{0.22, 0.46, 0.84, 0.14 * opacity}
	bdr  := Color{0.22, 0.46, 0.84, 0.34 * opacity}
	draw_rect(dl, r, fill, rad, bdr, 1.0)
	return true
}

// Draws a classic 2px etched horizontal groove (1px dark line + 1px white bottom highlight).
skin_draw_groove :: proc(dl: ^Draw_List, x, y, w: f32, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .Flat do return false
	dark := sp.chrome_material == .Classic_Bevel ? sp.bevel_lo_inner : rgba_hex(0xB4B4B4)
	draw_rect(dl, Rect{x, y, w, 1.0}, dark)
	draw_rect(dl, Rect{x, y + 1.0, w, 1.0}, Color{1, 1, 1, 0.85})
	return true
}

// Draws a project badge tile (Aqua Blue Gel or Classic Win95 3D folder badge).
skin_draw_folder_badge :: proc(dl: ^Draw_List, r: Rect, label: string, th: ^Theme, alpha: f32) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Classic_3D_Bevel {
		skin_draw_bevel_box(dl, r, rgba_hex(0xE8C96A, alpha), sp, sunken = false, soft = true)
		if len(label) > 0 {
			lw := measure_text(label, 8.5, .Bold)
			draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, r, 8.5, Color{0, 0, 0, alpha}, .Bold)
		}
		return true
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1, g = 1, b = 1, a = alpha,
		corner_radius = 4.0,
		border_width = 1.0,
		kind = QUAD_SKIN_GEL,
		u0 = 0.0, v0 = 0.25, u1 = 0.0, v1 = 0.25,
	})
	if len(label) > 0 {
		lw := measure_text(label, 8.5, .Bold)
		draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, Rect{r.x, r.y + 0.5, r.w, r.h}, 8.5, Color{0.06, 0.20, 0.46, 0.65 * alpha}, .Bold)
		draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, r, 8.5, Color{1, 1, 1, alpha}, .Bold)
	}
	return true
}

// Draws an authentic Aqua or Classic Win95 3D scrollbar track + thumb.
skin_draw_scrollbar :: proc(dl: ^Draw_List, vp: Rect, sa: ^Scroll_Area, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.scrollbar_style == .Overlay do return false
	if sa.content_h <= vp.h + 1.0 do return true
	track_w: f32 = 15.0
	track_r := Rect{vp.x + vp.w - track_w, vp.y, track_w, vp.h}
	if sp.scrollbar_style == .Classic_3D_Track {
		// Classic Win95 light-dithered trough + raised 3D square arrow caps + raised 3D thumb
		draw_rect(dl, track_r, sp.bevel_hi_inner, 0)
		draw_rect(dl, Rect{track_r.x, track_r.y, 1, track_r.h}, sp.bevel_lo_inner)
		cap_h := min(track_w, vp.h * 0.25)
		top_cap := Rect{track_r.x, track_r.y, track_w, cap_h}
		bot_cap := Rect{track_r.x, track_r.y + track_r.h - cap_h, track_w, cap_h}
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		skin_draw_bevel_box(dl, top_cap, face, sp, sunken = false)
		skin_draw_bevel_box(dl, bot_cap, face, sp, sunken = false)
		draw_ui_icon(dl, .Chevron_Up, top_cap.x + top_cap.w * 0.5, top_cap.y + top_cap.h * 0.5, 9.0, th.text)
		draw_ui_icon(dl, .Chevron_Down, bot_cap.x + bot_cap.w * 0.5, bot_cap.y + bot_cap.h * 0.5, 9.0, th.text)
		inner_y := track_r.y + cap_h
		usable_h := max(1.0, track_r.h - cap_h * 2.0)
		max_scroll := max(1.0, sa.content_h - vp.h)
		thumb_h := clamp((vp.h / sa.content_h) * usable_h, 24.0, usable_h)
		travel := max(1.0, usable_h - thumb_h)
		frac := clamp(sa.offset / max_scroll, 0.0, 1.0)
		thumb_r := Rect{track_r.x, inner_y + frac * travel, track_w, thumb_h}
		skin_draw_bevel_box(dl, thumb_r, face, sp, sunken = false)
		return true
	}
	// Recessed Aqua scrollbar trough
	draw_push(dl, Quad{
		x = track_r.x, y = track_r.y, w = track_r.w, h = track_r.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = 0,
		kind = QUAD_SKIN_SURFACE,
		u0 = 2.0, v0 = 1.0, u1 = 2.0, v1 = 1.0,
	})
	max_scroll := max(1.0, sa.content_h - vp.h)
	usable_h := max(1.0, vp.h - 6.0)
	thumb_h := clamp((vp.h / sa.content_h) * usable_h, 28.0, usable_h)
	travel := max(1.0, usable_h - thumb_h)
	frac := clamp(sa.offset / max_scroll, 0.0, 1.0)
	thumb_r := Rect{track_r.x + 1.5, vp.y + 3.0 + frac * travel, track_w - 3.0, thumb_h}
	// Glossy Aqua Blue gel thumb capsule
	draw_push(dl, Quad{
		x = thumb_r.x, y = thumb_r.y, w = thumb_r.w, h = thumb_r.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = thumb_r.w * 0.5,
		border_width = 1.0,
		kind = QUAD_SKIN_GEL,
		u0 = 2.0, v0 = 0.0, u1 = 2.0, v1 = 0.0,
	})
	return true
}

// Draws an animated indeterminate progress bar (Aqua Barber-Pole or Win95 Marching Blocks).
skin_draw_progress_bar :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, elapsed_sec: f64) -> bool {
	sp := theme_skin(th)
	if sp.progress_style == .Matrix_Dots do return false
	if sp.progress_style == .Classic_Blocks {
		// Authentic Windows 95/98 sunken 3D progress trough with marching navy-blue blocks
		skin_draw_bevel_box(dl, r, sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0), sp, sunken = true, soft = true)
		inner := rect_inset(r, 2.0)
		if inner.w <= 4 || inner.h <= 2 do return true
		old := clip_push(dl, inner)
		defer dl.clip = old
		blk_w: f32 = 8.0
		gap: f32 = 2.0
		pitch := blk_w + gap
		span := inner.w + 4.0 * pitch
		head := f32(math.mod(elapsed_sec * 68.0, f64(span))) - 4.0 * pitch
		fill := sp.progress_fill[3] > 0.01 ? sp.progress_fill : rgba_hex(0x000080)
		for k in 0 ..< 4 {
			bx := inner.x + head + f32(k) * pitch
			draw_rect(dl, Rect{bx, inner.y, blk_w, inner.h}, fill, 0)
		}
		return true
	}
	rad := r.h * 0.5
	draw_shadow(dl, r, rad, 2.0, 0.5, Color{0, 0, 0, 0.14})
	phase := f32(math.mod(elapsed_sec, 60.0))
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = rad,
		border_width = 1.0,
		kind = QUAD_SKIN_BARBER_POLE,
		u0 = phase, v0 = 14.0, u1 = phase, v1 = 14.0,
	})
	return true
}

// Draws a classic OS list selection row (Aqua blue gloss or Win95 crisp solid navy). Returns true if handled.
skin_draw_selection_row :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.selection_style == .Pill do return false
	rad := sp.row_radius >= 0 ? sp.row_radius : radius
	if sp.selection_style == .Classic_Solid {
		draw_rect(dl, r, sp.selection_top, rad)
		return true
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = sp.selection_top[0], g = sp.selection_top[1], b = sp.selection_top[2], a = 1.0,
		border_r = sp.selection_bot[0], border_g = sp.selection_bot[1], border_b = sp.selection_bot[2], border_a = 1.0,
		corner_radius = rad,
		kind = QUAD_SKIN_SURFACE,
		u0 = 3.0, v0 = 0.0, u1 = 3.0, v1 = 0.0,
	})
	return true
}

// Returns crisp inverted text for selected rows in classic skins, or `fallback` in modern skins.
skin_selection_fg :: #force_inline proc(th: ^Theme, sel: bool, fallback: Color) -> Color {
	if !sel do return fallback
	sp := theme_skin(th)
	if sp.selection_style != .Pill do return sp.selection_fg
	return fallback
}

// Caption button rects (`[×]` `[_]` `[□]` on top-left on macOS; `[_]` `[□]` `[×]` on top-right on Windows/Linux).
skin_caption_btn_rects :: proc(win_w: f32) -> (mini_r, max_r, close_r: Rect) {
	cap_h := skin_caption_bar_h()
	if cap_h <= 0.5 do return
	bw := f32(18.0)
	bh := f32(16.0)
	by := math.round((cap_h - bh) * 0.5)
	if chrome_mac() {
		// Native macOS side (top-left): Close, Minimize, Maximize
		x0 := f32(12.0)
		close_r = Rect{x0, by, bw, bh}
		mini_r = Rect{x0 + bw + 2.0, by, bw, bh}
		max_r = Rect{mini_r.x + bw + 2.0, by, bw, bh}
		return
	}
	cx := math.round(win_w - 8.0 - bw)
	close_r = Rect{cx, by, bw, bh}
	max_r = Rect{cx - 2.0 - bw, by, bw, bh}
	mini_r = Rect{max_r.x - bw, by, bw, bh}
	return
}

// Draws the dedicated Row 1 classic OS window titlebar (26pt solid #000080 Windows 95 caption bar).
skin_draw_caption_bar :: proc(dl: ^Draw_List, app: ^App_State, width: f32, th: ^Theme, mx, my: f32, blocked: bool) {
	_ = app
	sp := theme_skin(th)
	if sp.caption_bar_h <= 0.5 do return
	old_clip := dl.clip
	dl.clip = {}
	defer dl.clip = old_clip

	cap_h := sp.caption_bar_h
	bar := Rect{0, 0, width, cap_h}
	if sp.titlebar_left == sp.titlebar_right {
		draw_rect(dl, bar, sp.titlebar_left, 0)
	} else {
		draw_push(dl, Quad{
			x = bar.x, y = bar.y, w = bar.w, h = bar.h,
			r = sp.titlebar_left[0], g = sp.titlebar_left[1], b = sp.titlebar_left[2], a = 1.0,
			border_r = sp.titlebar_right[0], border_g = sp.titlebar_right[1], border_b = sp.titlebar_right[2], border_a = 1.0,
			corner_radius = 0,
			kind = QUAD_SKIN_SURFACE,
			u0 = 4.0, v0 = 0.0, u1 = 4.0, v1 = 0.0,
		})
	}
	// Subtle 1px dark bottom seam before Row 2's bright top highlight
	draw_rect(dl, Rect{0, cap_h - 1.0, width, 1.0}, rgba_hex(0x000040))

	mini_r, max_r, close_r := skin_caption_btn_rects(width)
	fg := sp.titlebar_fg[3] > 0.01 ? sp.titlebar_fg : rgba_hex(0xFFFFFF)

	// Window buttons (top-left on macOS; top-right on Windows/Linux)
	face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
	ink := rgba_hex(0x000000)
	btns := [3]Rect{mini_r, max_r, close_r}
	for i in 0 ..< 3 {
		br := btns[i]
		hov := !blocked && rect_contains(br, mx, my)
		c := hov ? Color{min(1.0, face[0] + 0.05), min(1.0, face[1] + 0.05), min(1.0, face[2] + 0.05), 1.0} : face
		skin_draw_bevel_box(dl, br, c, sp, sunken = false)
		icx := br.x + br.w * 0.5
		icy := br.y + br.h * 0.5
		switch i {
		case 0: // Minimize _ (even 8x2 inside 18x16)
			mx0 := math.round(br.x + (br.w - 8.0) * 0.5)
			my0 := math.round(br.y + br.h - 6.0)
			draw_rect(dl, Rect{mx0, my0, 8.0, 2.0}, ink, 0)
		case 1: // Maximize □ (even 8x8 inside 18x16)
			mx0 := math.round(br.x + (br.w - 8.0) * 0.5)
			my0 := math.round(br.y + (br.h - 8.0) * 0.5)
			draw_rect(dl, Rect{mx0, my0, 8.0, 2.0}, ink, 0)
			draw_rect(dl, Rect{mx0, my0 + 7.0, 8.0, 1.0}, ink, 0)
			draw_rect(dl, Rect{mx0, my0, 1.0, 8.0}, ink, 0)
			draw_rect(dl, Rect{mx0 + 7.0, my0, 1.0, 8.0}, ink, 0)
		case 2: // Close ×
			draw_ui_icon(dl, .X_Close, icx, icy, 11.0, ink)
		}
	}

	// App icon + clean "Diri" title (no duplicate session title — Row 2 already shows the session breadcrumb!)
	ix := chrome_mac() ? (max_r.x + max_r.w + 10.0) : f32(10.0)
	iy := math.round((cap_h - 12.0) * 0.5)
	draw_rect(dl, Rect{ix, iy, 12, 12}, rgba_hex(0xC0C0C0), 0)
	draw_rect(dl, Rect{ix, iy, 12, 1}, rgba_hex(0xFFFFFF), 0)
	draw_rect(dl, Rect{ix, iy, 1, 12}, rgba_hex(0xFFFFFF), 0)
	draw_rect(dl, Rect{ix, iy + 11, 12, 1}, rgba_hex(0x000000), 0)
	draw_rect(dl, Rect{ix + 11, iy, 1, 12}, rgba_hex(0x000000), 0)
	draw_rect(dl, Rect{ix + 2, iy + 2, 8, 2}, rgba_hex(0x000080), 0)
	draw_rect(dl, Rect{ix + 2, iy + 5, 8, 5}, rgba_hex(0xFFFFFF), 0)

	tx := ix + 18.0
	right_lim := chrome_mac() ? (width - 12.0) : (mini_r.x - 12.0)
	draw_text_ellipsized(dl, "Diri", tx, bar, max(f32(40.0), right_lim - tx), 12.0, fg, .Bold)
}

// Draws custom skin traffic lights on macOS (Aqua glass orbs or Classic Win95 raised 3D square buttons)
// right at the native macOS window button positions!
skin_draw_traffic_lights :: proc(dl: ^Draw_List, th: ^Theme, mx, my: f32) {
	sp := theme_skin(th)
	if sp.caption_bar_h > 0.5 do return // Row 1 caption bar draws its own top-right [_][□][×]
	if sp.traffic_style == .Native_OS do return
	if !chrome_mac() do return
	right := traffic_lights_right()
	if right <= 0 do return // full screen: no traffic lights
	z := (g_app.ui_zoom >= 0.70 && g_app.ui_zoom <= 1.60) ? g_app.ui_zoom : f32(1.0)
	cy := toolbar_row_center_y()
	// Exact alignment with position_traffic_lights in platform_macos.m (14pt box, 20pt pitch)
	x0 := (traffic_lights_left() + 7.0) / z
	pitch := f32(20.0) / z
	diam := (sp.traffic_orb_diam > 0 ? sp.traffic_orb_diam : 15.5) / z
	r_half := diam * 0.5
	old_clip := dl.clip
	dl.clip = {}
	defer dl.clip = old_clip

	if sp.traffic_style == .Classic_Win95 {
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		bw := math.round(f32(18.0) / z)
		bh := math.round(f32(18.0) / z)
		cy_r := math.round(cy)
		by := math.round(cy_r - bh * 0.5)
		for i in 0 ..< 3 {
			bx := math.round(x0 + f32(i) * pitch - bw * 0.5)
			br := Rect{bx, by, bw, bh}
			// Optical center inside the 2px bevel (bevel is 2px TL light, 2px BR dark -> center = bx + bw/2, by + bh/2)
			icx := bx + bw * 0.5
			icy := by + bh * 0.5
			hov := rect_contains(br, mx, my)
			c := hov ? Color{min(1.0, face[0] + 0.05), min(1.0, face[1] + 0.05), min(1.0, face[2] + 0.05), 1.0} : face
			skin_draw_bevel_box(dl, br, c, sp, sunken = false)
			ink := Color{0, 0, 0, 1}
			switch i {
			case 0: // Crisp Win95 Close × at exact same 12pt icon weight as adjacent toolbar buttons
				draw_ui_icon(dl, .X_Close, icx, icy, 12.0 / z, ink)
			case 1: // Crisp Win95 Minimize _ (even 8x2 inside 18x18 -> exact 3px side & bottom inner margin)
				mw := math.round(8.0 / z)
				mh := max(f32(2.0), math.round(2.0 / z))
				mx0 := math.round(bx + (bw - mw) * 0.5)
				my0 := math.round(by + bh - 5.0 / z - mh)
				draw_rect(dl, Rect{mx0, my0, mw, mh}, ink, 0)
			case 2: // Crisp Win95 Maximize □ (even 8x8 inside 18x18 -> exact 3px inner margin on all 4 sides)
				mw := math.round(8.0 / z)
				mh := math.round(8.0 / z)
				mx0 := math.round(bx + (bw - mw) * 0.5)
				my0 := math.round(by + (bh - mh) * 0.5)
				draw_rect(dl, Rect{mx0, my0, mw, max(f32(2.0), math.round(2.0 / z))}, ink, 0)
				draw_rect(dl, Rect{mx0, my0 + mh - 1.0, mw, 1.0}, ink, 0)
				draw_rect(dl, Rect{mx0, my0, 1.0, mh}, ink, 0)
				draw_rect(dl, Rect{mx0 + mw - 1.0, my0, 1.0, mh}, ink, 0)
			}
		}
		return
	}

	cluster := Rect{x0 - r_half - 2.0, cy - r_half - 2.0, pitch * 2.0 + diam + 4.0, diam + 4.0}
	hov_group := rect_contains(cluster, mx, my)
	active := diri_os_window_is_key()
	when ODIN_TEST do active = true
	inactive_f: f32 = (active || hov_group) ? 0.0 : 1.0

	orbs := [3]struct {
		fill, rim: Color,
	}{
		{rgba_hex(0xEE4B44), rgba_hex(0x8E251F)}, // Close (Red jewel)
		{rgba_hex(0xF6B635), rgba_hex(0x9A6A16)}, // Minimize (Amber/Gold jewel)
		{rgba_hex(0x66C949), rgba_hex(0x2F791F)}, // Zoom (Emerald jewel)
	}

	for i in 0 ..< 3 {
		cx := x0 + f32(i) * pitch
		orb_r := Rect{cx - r_half, cy - r_half, diam, diam}
		// Subtle 1pt recessed drop shadow under each orb
		draw_shadow(dl, orb_r, r_half, 2.0, 0.9, Color{0, 0, 0, 0.24})
		draw_push(dl, Quad{
			x = orb_r.x, y = orb_r.y, w = orb_r.w, h = orb_r.h,
			r = orbs[i].fill[0], g = orbs[i].fill[1], b = orbs[i].fill[2], a = 1.0,
			border_r = orbs[i].rim[0], border_g = orbs[i].rim[1], border_b = orbs[i].rim[2], border_a = 1.0,
			corner_radius = r_half,
			kind = QUAD_SKIN_GEL,
			u0 = 3.0, v0 = inactive_f, u1 = 3.0, v1 = inactive_f,
		})
		if hov_group {
			sym := Color{0.18, 0.08, 0.06, 0.80}
			if i == 1 do sym = Color{0.34, 0.22, 0.02, 0.82}
			if i == 2 do sym = Color{0.06, 0.28, 0.04, 0.82}
			bar_w := diam * 0.48
			bar_t := max(1.3 / z, diam * 0.105)
			switch i {
			case 0: // ×
				draw_ui_icon(dl, .X_Close, cx, cy, diam * 0.56, sym)
			case 1: // −
				draw_rect(dl, Rect{cx - bar_w * 0.5, cy - bar_t * 0.5, bar_w, bar_t}, sym, 0.5)
			case 2: // +
				draw_rect(dl, Rect{cx - bar_w * 0.5, cy - bar_t * 0.5, bar_w, bar_t}, sym, 0.5)
				draw_rect(dl, Rect{cx - bar_t * 0.5, cy - bar_w * 0.5, bar_t, bar_w}, sym, 0.5)
			}
		}
	}
}

// Draws a skin-styled toggle switch (Aqua gel pill or Classic Win95 3D sunken checkbox).
skin_draw_switch :: proc(dl: ^Draw_List, r: Rect, on, hov: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Classic_3D_Bevel {
		// Authentic Windows 95 square sunken 3D checkbox aligned right inside switch rect
		sz := min(f32(15.0), r.h)
		box := Rect{r.x + r.w - sz, r.y + (r.h - sz) * 0.5, sz, sz}
		skin_draw_bevel_box(dl, box, hov ? rgba_hex(0xF8F8F8) : rgba_hex(0xFFFFFF), sp, sunken = true)
		if on {
			draw_ui_icon(dl, .Check, box.x + box.w * 0.5, box.y + box.h * 0.5, 10.5, Color{0, 0, 0, 1})
		}
		return true
	}
	rad := r.h * 0.5
	// Glossy Aqua pill track (Blue Gel when on, Clear Gel when off)
	_ = skin_draw_button(dl, r, rad, th, on ? .Primary : .Secondary, hov, false, -1.0)
	// Crisp glossy silver/white knob
	d := r.h - 4.0
	kx := on ? r.x + r.w - 2.0 - d : r.x + 2.0
	knob_r := Rect{kx, r.y + 2.0, d, d}
	draw_shadow(dl, knob_r, d * 0.5, 2.0, 0.5, Color{0, 0, 0, 0.25})
	draw_push(dl, Quad{
		x = knob_r.x, y = knob_r.y, w = knob_r.w, h = knob_r.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = d * 0.5,
		border_width = 1.0,
		kind = QUAD_SKIN_GEL,
		u0 = 1.0, v0 = 0.0, u1 = 1.0, v1 = 0.0,
	})
	return true
}

// Draws chrome label text with authentic 0 1px 0 white etched highlight when the skin enables it.
skin_draw_etched_text :: proc(dl: ^Draw_List, text: string, x: f32, r: Rect, max_w, pt: f32, col: Color, style: Font_Style, th: ^Theme) {
	if theme_skin(th).etched_chrome_text {
		etch_r := Rect{r.x, r.y + 1.0, r.w, r.h}
		draw_text_ellipsized(dl, text, x, etch_r, max_w, pt, Color{1, 1, 1, 0.75}, style)
	}
	draw_text_ellipsized(dl, text, x, r, max_w, pt, col, style)
}
