package diri

import "base:runtime"
import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// FLUID FUNCTIONALISM FOUNDATION (fluidfunctionalism.com)
// - Achromatic 8-level Surface Elevation Ladder (Light #F5F5F5..#FFF / Dark #111..#484848)
// - Two-Step Size Ladder (Default 36pt / Compact 28pt)
// - 6-Role Typography Scale (Display, Title, Subtitle, Body, Caption, Micro)
// - Physics-backed Fluid_Hover (single gliding pill per list, zero blink-out)
// - Overlay Scrollbar (thin at rest, widens cleanly on hover/scroll)
// - Zero bold on selected items (strictly Regular weight for active states)
// ═════════════════════════════════════════════════════════════════════════════

Size_Tier :: enum {
	Default, // 36pt control/row ladder
	Compact, // 28pt control/row ladder
}

Size_Metrics :: struct {
	control_h: f32, // 36 or 28
	row_h:     f32, // 34 or 28
	pad_x:     f32, // 14 or 10
	gap:       f32, // 8 or 6
	icon_sz:   f32, // 14 or 12
	body_pt:   f32, // 13.5 or 12.5
	cap_pt:    f32, // 12.0 or 11.5
	micro_pt:  f32, // 11.0 or 10.5
	code_pt:   f32, // code block text; 0 = 12.0 (composer_quotes.odin sets it smaller)
}

size_metrics :: proc(tier: Size_Tier) -> Size_Metrics {
	if tier == .Compact {
		return Size_Metrics{
			control_h = 28,
			row_h     = 29,
			pad_x     = 10,
			gap       = 6,
			icon_sz   = 12,
			body_pt   = 13.5,
			cap_pt    = 12.0,
			micro_pt  = 11.0,
		}
	}
	return Size_Metrics{
		control_h = 36,
		row_h     = 35,
		pad_x     = 14,
		gap       = 8,
		icon_sz   = 14,
		body_pt   = 14.5,
		cap_pt    = 12.5,
		micro_pt  = 11.5,
	}
}

// Chat transcript metrics: applies the independent Chat text size preference without altering
// sidebar, toolbar, or dialog chrome.
size_metrics_chat :: proc(tier: Size_Tier, sz: Chat_Text_Size = g_chat_text_size) -> Size_Metrics {
	sm := size_metrics(tier)
	d := chat_text_size_delta(sz)
	if d == 0 do return sm
	sm.body_pt = max(10.5, sm.body_pt + d)
	sm.cap_pt = max(9.5, sm.cap_pt + d * 0.75)
	sm.micro_pt = max(9.0, sm.micro_pt + d * 0.5)
	base_code: f32 = sm.code_pt > 0 ? sm.code_pt : 12.0
	sm.code_pt = max(10.0, base_code + d)
	return sm
}

Type_Role :: enum {
	Display,  // 24 / 32
	Title,    // 16 / 22
	Subtitle, // 14 / 20
	Body,     // 13.5 / 20
	Caption,  // 12 / 17
	Micro,    // 11 / 15
}

Type_Spec :: struct {
	size_pt: f32,
	line_h:  f32,
	style:   Font_Style,
}

type_spec :: proc(role: Type_Role, tier: Size_Tier = .Default) -> Type_Spec {
	shrink: f32 = (tier == .Compact) ? 1.0 : 0.0
	switch role {
	case .Display:  return Type_Spec{25.0 - shrink, 33.0, .Medium}
	case .Title:    return Type_Spec{17.0 - shrink, 24.0, .Medium}
	case .Subtitle: return Type_Spec{15.0 - shrink, 21.0, .Regular}
	case .Body:     return Type_Spec{14.5 - shrink, 22.0, .Regular}
	case .Caption:  return Type_Spec{12.5 - shrink * 0.5, 18.0, .Regular}
	case .Micro:    return Type_Spec{11.5 - shrink * 0.5, 16.0, .Regular}
	}
	return Type_Spec{14.5, 22.0, .Regular}
}

// 8-level Achromatic Neutral Surface Ladder (pure neutral, zero warm tint!)
// Light: #F4F4F5 (frame) -> #FAFAFA -> #FCFCFC -> #FFFFFF (levels 3..7 with progressive shadows)
// Dark:  #111111 (frame) -> #171717 (inset) -> #1F1F1F -> #262626 -> #2E2E2E -> #363636 -> #3F3F3F -> #484848
Theme :: struct {
	dark:           bool,
	surfaces:       [8]Color,
	border:         Color,
	border_strong:  Color,
	hover_fill:     Color, // Fluid hover highlight fill
	active_fill:    Color, // Selected pill fill (capsule pill!)
	pressed_fill:   Color,
	text:           Color,
	text_secondary: Color,
	text_muted:     Color,
	primary_bg:     Color, // High-contrast primary pill button fill
	primary_fg:     Color,
	focus_ring:     Color,
	backdrop:       Color,
	tooltip_bg:     Color,
	tooltip_fg:     Color,
	status_active:  Color,
	status_waiting: Color,
	status_ready:   Color,
	// Derived (custom) themes only, themes.odin: read through theme_tok, which keeps the
	// built-ins on their original literals.
	tok:            [Theme_Tok]Color,
	term_ansi:      [16]u32,
	custom:         bool,
	mixed:          bool, // on its way from one theme to another (theme_mix)
	term_own:       bool, // mixed only: `term_ansi` is one of theirs
	fresh:          Color, // words that were just written (theme_fresh); unset: the link colour
	grain:            f32, // film grain over the window background, 0 = none (themes.odin)
	skin:             Skin_Id, // extensible OS skin (skin.odin)
	skin_plugin_slot: u16,     // 0 = built-in; 1..N = index+1 into g_skin_plugins.entries
}

Theme_Preset :: enum {
	Neutral,
	Rose_Pine,
	Catppuccin,
	Tokyo_Night,
	Nord,
	Gruvbox,
}

// Helper to tint/blend two RGB colors cleanly while preserving alpha
mix_rgb :: proc(a, b: Color, t: f32, alpha: f32) -> Color {
	return Color{
		a[0] + (b[0] - a[0]) * t,
		a[1] + (b[1] - a[1]) * t,
		a[2] + (b[2] - a[2]) * t,
		alpha,
	}
}

theme_build :: proc(preset: Theme_Preset, dark: bool, tint_surfaces: bool) -> Theme {
	th := dark ? theme_dark() : theme_light()
	if preset == .Neutral do return th

	// Iconic community themes (authentic Dark + Light palettes: Rosé Pine / Dawn, Catppuccin Mocha / Latte, etc.)
	s0, s1, s2, s3, s5, txt, sub, muted, accent, active_st, wait_st: Color
	switch preset {
	case .Neutral:
		return th
	case .Rose_Pine:
		if dark {
			s0 = rgba_hex(0x13111D); s1 = rgba_hex(0x191724); s2 = rgba_hex(0x211F30)
			s3 = rgba_hex(0x28253A); s5 = rgba_hex(0x1E1C2C)
			txt = rgba_hex(0xE6E4F7); sub = rgba_hex(0xB6B2CE); muted = rgba_hex(0x8E89A8)
			accent = rgba_hex(0xEBBCBA); active_st = rgba_hex(0x9CCFD8); wait_st = rgba_hex(0xF6C177)
			th.fresh = rgba_hex(0xC4A7E7)
		} else {
			// Rosé Pine Dawn
			s0 = rgba_hex(0xEFE6DE); s1 = rgba_hex(0xFAF4ED); s2 = rgba_hex(0xFFFAF3)
			s3 = rgba_hex(0xFFFAF3); s5 = rgba_hex(0xFAF4ED)
			txt = rgba_hex(0x454063); sub = rgba_hex(0x5B5678); muted = rgba_hex(0x696484)
			accent = rgba_hex(0xB4637A); active_st = rgba_hex(0x286983); wait_st = rgba_hex(0xEA9D34)
			th.fresh = rgba_hex(0x8A4FC4)
		}
	case .Catppuccin:
		if dark {
			// Mocha
			s0 = rgba_hex(0x13131E); s1 = rgba_hex(0x1A1B29); s2 = rgba_hex(0x242537)
			s3 = rgba_hex(0x2D2E42); s5 = rgba_hex(0x202132)
			txt = rgba_hex(0xD6DEF8); sub = rgba_hex(0xAEB6D4); muted = rgba_hex(0x8A90AA)
			accent = rgba_hex(0xB4BEFE); active_st = rgba_hex(0xA6E3A1); wait_st = rgba_hex(0xF9E2AF)
		} else {
			// Latte
			s0 = rgba_hex(0xE4E7EE); s1 = rgba_hex(0xEFF1F5); s2 = rgba_hex(0xF8F9FB)
			s3 = rgba_hex(0xFFFFFF); s5 = rgba_hex(0xF6F7FA)
			txt = rgba_hex(0x3A3D54); sub = rgba_hex(0x51546C); muted = rgba_hex(0x61657C)
			accent = rgba_hex(0x7287FD); active_st = rgba_hex(0x40A02B); wait_st = rgba_hex(0xDF8E1D)
		}
	case .Tokyo_Night:
		if dark {
			s0 = rgba_hex(0x12131A); s1 = rgba_hex(0x181A25); s2 = rgba_hex(0x212436)
			s3 = rgba_hex(0x282D42); s5 = rgba_hex(0x1D2030)
			txt = rgba_hex(0xCBD5FA); sub = rgba_hex(0xA4AFD8); muted = rgba_hex(0x818CB6)
			accent = rgba_hex(0x7AA2F7); active_st = rgba_hex(0x9ECE6A); wait_st = rgba_hex(0xE0AF68)
		} else {
			s0 = rgba_hex(0xD8DADF); s1 = rgba_hex(0xE6E7EC); s2 = rgba_hex(0xF0F1F6)
			s3 = rgba_hex(0xF7F8FC); s5 = rgba_hex(0xEFEFF4)
			txt = rgba_hex(0x292F47); sub = rgba_hex(0x424761); muted = rgba_hex(0x565C76)
			accent = rgba_hex(0x2E7DE9); active_st = rgba_hex(0x587539); wait_st = rgba_hex(0x8C6C3E)
		}
	case .Nord:
		if dark {
			s0 = rgba_hex(0x1C2028); s1 = rgba_hex(0x242934); s2 = rgba_hex(0x2E3543)
			s3 = rgba_hex(0x374050); s5 = rgba_hex(0x292F3C)
			txt = rgba_hex(0xEFF2F7); sub = rgba_hex(0xC4CDE0); muted = rgba_hex(0x96A3BC)
			accent = rgba_hex(0x88C0D0); active_st = rgba_hex(0xA3BE8C); wait_st = rgba_hex(0xEBCB8B)
		} else {
			s0 = rgba_hex(0xE3E7EF); s1 = rgba_hex(0xECEFF4); s2 = rgba_hex(0xF6F8FA)
			s3 = rgba_hex(0xFFFFFF); s5 = rgba_hex(0xF3F6FA)
			txt = rgba_hex(0x242A35); sub = rgba_hex(0x3F485A); muted = rgba_hex(0x56627A)
			accent = rgba_hex(0x5E81AC); active_st = rgba_hex(0x739360); wait_st = rgba_hex(0xC9973E)
		}
	case .Gruvbox:
		if dark {
			s0 = rgba_hex(0x17191A); s1 = rgba_hex(0x202020); s2 = rgba_hex(0x2A2827)
			s3 = rgba_hex(0x34312F); s5 = rgba_hex(0x252322)
			txt = rgba_hex(0xEFE1BD); sub = rgba_hex(0xC7B89C); muted = rgba_hex(0x9F907E)
			accent = rgba_hex(0xD79921); active_st = rgba_hex(0xB8BB26); wait_st = rgba_hex(0xFABD2F)
		} else {
			s0 = rgba_hex(0xE8D8B0); s1 = rgba_hex(0xFBF1C7); s2 = rgba_hex(0xFBF6DC)
			s3 = rgba_hex(0xFDF9E8); s5 = rgba_hex(0xF6ECC9)
			txt = rgba_hex(0x302C2A); sub = rgba_hex(0x504740); muted = rgba_hex(0x645A50)
			accent = rgba_hex(0xB57614); active_st = rgba_hex(0x79740E); wait_st = rgba_hex(0xD79921)
		}
	}

	// Always apply theme accent, status colors & text harmony
	th.primary_bg = accent
	th.primary_fg = dark ? s0 : rgba_hex(0xFFFFFF)
	th.status_active = active_st
	th.status_waiting = wait_st
	th.status_ready = muted

	if tint_surfaces {
		// Full authentic theme-tinted smoked-glass surfaces (deep, velvety, never washed out!)
		th.surfaces[0] = Color{s0[0], s0[1], s0[2], th.surfaces[0][3]}
		th.surfaces[1] = Color{s1[0], s1[1], s1[2], th.surfaces[1][3]}
		th.surfaces[2] = Color{s2[0], s2[1], s2[2], th.surfaces[2][3]}
		th.surfaces[3] = Color{s3[0], s3[1], s3[2], th.surfaces[3][3]}
		th.surfaces[4] = Color{s3[0], s3[1], s3[2], th.surfaces[4][3]}
		th.surfaces[5] = Color{s5[0], s5[1], s5[2], th.surfaces[5][3]}
		th.surfaces[6] = Color{s3[0], s3[1], s3[2], th.surfaces[6][3]}
		th.surfaces[7] = Color{s3[0], s3[1], s3[2], th.surfaces[7][3]}
		th.text = txt
		th.text_secondary = sub
		th.text_muted = muted
		// Tonal ink hairlines (clean, crisp, architectural — never muddy saturated accent outlines!)
		th.border = Color{txt[0], txt[1], txt[2], dark ? 0.09 : 0.085}
		th.border_strong = Color{txt[0], txt[1], txt[2], dark ? 0.17 : 0.16}
		th.hover_fill = Color{txt[0], txt[1], txt[2], dark ? 0.06 : 0.055}
		th.active_fill = Color{txt[0], txt[1], txt[2], dark ? 0.11 : 0.095}
		th.pressed_fill = Color{txt[0], txt[1], txt[2], dark ? 0.15 : 0.13}
		th.tooltip_bg = Color{s3[0], s3[1], s3[2], 0.97}
		th.tooltip_fg = txt
		th.focus_ring = Color{accent[0], accent[1], accent[2], dark ? 0.40 : 0.35}
	} else {
		// Neutral glass surfaces with subtle theme accent tint on active pill & focus!
		th.active_fill = Color{accent[0], accent[1], accent[2], dark ? 0.14 : 0.13}
		th.focus_ring = Color{accent[0], accent[1], accent[2], 0.35}
	}
	return th
}

theme_light :: proc() -> Theme {
	return Theme{
		dark = false,
		// Deep calibrated frosted glass: subtle ambient depth without desktop muddiness!
		surfaces = {
			0 = rgba_hex(0xF2F2F4, 0.80), // Outer frosted window frame / sidebar
			1 = rgba_hex(0xFFFFFF, 0.80), // Inset floating workspace sheet (~0.96 combined over the frame)
			2 = rgba_hex(0xF7F7F9, 0.94), // Code blocks / bubbles / composer
			3 = rgba_hex(0xFFFFFF, 0.97), // Peeked sidebar / composer / dropdown
			4 = rgba_hex(0xFFFFFF, 0.98), // Nested select dropdown
			5 = rgba_hex(0xFFFFFF, 1.0), // Settings Dialog / CommandMenu: opaque, or the page behind reads through its text
			6 = rgba_hex(0xFFFFFF, 0.98),
			7 = rgba_hex(0xFFFFFF, 0.99),
		},
		border         = Color{0, 0, 0, 0.085},
		border_strong  = Color{0, 0, 0, 0.16},
		hover_fill     = Color{0, 0, 0, 0.055},
		active_fill    = Color{0, 0, 0, 0.095},
		pressed_fill   = Color{0, 0, 0, 0.13},
		text           = rgba_hex(0x111111),
		text_secondary = rgba_hex(0x48484D),
		text_muted     = rgba_hex(0x63636A),
		primary_bg     = rgba_hex(0x171717),
		primary_fg     = rgba_hex(0xFFFFFF),
		focus_ring     = Color{0, 0, 0, 0.24},
		backdrop       = Color{0, 0, 0, 0.24},
		tooltip_bg     = rgba_hex(0x171717),
		tooltip_fg     = rgba_hex(0xFAFAFA),
		status_active  = rgba_hex(0x22C55E),
		status_waiting = rgba_hex(0xF59E0B),
		status_ready   = rgba_hex(0x8A8A93),
	}
}

theme_dark :: proc() -> Theme {
	return Theme{
		dark = true,
		// Deep smoked glass (velvety dark richness matching Diri 1.0, zero milky washout!)
		surfaces = {
			0 = rgba_hex(0x0F0F10, 0.82), // Outer smoked window frame / sidebar
			1 = rgba_hex(0x161617, 0.80), // Inset floating workspace sheet (~0.964 combined over the frame)
			2 = rgba_hex(0x1E1E20, 0.94), // Code blocks / bubbles / composer
			3 = rgba_hex(0x252528, 0.97), // Peeked floating sidebar / popover / dropdown
			4 = rgba_hex(0x2C2C30, 0.98), // Nested select dropdown
			5 = rgba_hex(0x1B1B1D, 1.0), // Settings Dialog / CommandMenu: opaque, or the page behind reads through its text
			6 = rgba_hex(0x343438, 0.98),
			7 = rgba_hex(0x404045, 0.99),
		},
		border         = Color{1, 1, 1, 0.09},
		border_strong  = Color{1, 1, 1, 0.17},
		hover_fill     = Color{1, 1, 1, 0.06},
		active_fill    = Color{1, 1, 1, 0.11},
		pressed_fill   = Color{1, 1, 1, 0.15},
		text           = rgba_hex(0xF5F5F7),
		text_secondary = rgba_hex(0xBDBDC2),
		text_muted     = rgba_hex(0x8E8E93),
		primary_bg     = rgba_hex(0xF5F5F7),
		primary_fg     = rgba_hex(0x0F0F10),
		focus_ring     = Color{1, 1, 1, 0.30},
		backdrop       = Color{0, 0, 0, 0.62},
		tooltip_bg     = rgba_hex(0x2A2A2E),
		tooltip_fg     = rgba_hex(0xF5F5F7),
		status_active  = rgba_hex(0x4ADE80),
		status_waiting = rgba_hex(0xFBBF24),
		status_ready   = rgba_hex(0x787880),
	}
}

surface_color :: proc(th: ^Theme, level: int) -> Color {
	return th.surfaces[clamp(level, 0, 7)]
}

// Draw an Elevated Surface at `level` (0..7) with paired Gaussian shadow & crisp neutral hairline.
draw_surface :: proc(dl: ^Draw_List, r: Rect, level: int, radius: f32, th: ^Theme, shadow_tier: int = 0) {
	sp := theme_skin(th)
	rad := skin_surface_radius(th, level, radius)
	fill := surface_color(th, level)
	if sp.chrome_material == .Classic_Bevel {
		if level == 0 {
			_ = skin_draw_chrome_backdrop(dl, r, th, 0, 1.0)
			return
		}
		if level == 1 {
			draw_rect(dl, r, fill, 0)
			return
		}
		if level == 3 || level == 4 || level == 5 {
			skin_draw_bevel_box(dl, r, fill, sp, sunken = false)
			return
		}
		draw_rect(dl, r, fill, 0, sp.bevel_lo_inner, 1.0)
		return
	}
	if sp.chrome_material == .IOS6_Linen {
		if level == 1 && skin_draw_canvas(dl, r, th) do return
		if (level == 3 || level == 4) && shadow_tier >= 2 && skin_draw_popover_box(dl, r, th, level, radius, 1.0, shadow_tier) do return
	}
	if sp.chrome_material == .Luna {
		if level == 0 {
			draw_rect(dl, r, fill)
			return
		}
		if (level == 3 || level == 4) && shadow_tier >= 2 {
			luna_draw_menu(dl, r, fill)
			return
		}
	}
	if sp.chrome_material == .Blades {
		if level == 1 {
			if fill == sp.panel_bg do blades_draw_panel(dl, r, th)
			else do draw_rect(dl, r, fill) // the ground of a page (skin_page_theme)
			return
		}
		if shadow_tier >= 2 do draw_shadow(dl, r, rad, shadow_tier >= 3 ? 26.0 : 14.0, shadow_tier >= 3 ? 9.0 : 4.0, Color{0, 0, 0, 0.36})
		blades_draw_box(dl, r, rad, fill, th, panel = level >= 5)
		return
	}
	if shadow_tier == 1 {
		// Subtle card / composer lift
		if th.dark {
			draw_shadow(dl, r, rad, 14.0, 4.0, Color{0, 0, 0, 0.26})
		} else {
			draw_shadow(dl, r, rad, 12.0, 3.0, Color{0, 0, 0, 0.04})
			draw_shadow(dl, r, rad, 2.5, 1.0, Color{0, 0, 0, 0.03})
		}
	} else if shadow_tier == 2 {
		// Popover / Dropdown / Tooltip (offset +2)
		if th.dark {
			draw_shadow(dl, r, rad, 20.0, 8.0, Color{0, 0, 0, 0.42})
			draw_shadow(dl, r, rad, 4.0, 1.0, Color{0, 0, 0, 0.22})
		} else {
			draw_shadow(dl, r, rad, 18.0, 6.0, Color{0, 0, 0, sp.id != .Default ? 0.22 : 0.08})
			draw_shadow(dl, r, rad, 3.5, 1.0, Color{0, 0, 0, sp.id != .Default ? 0.14 : 0.04})
		}
	} else if shadow_tier >= 3 {
		// Dialog / CommandMenu (offset +4)
		if th.dark {
			draw_shadow(dl, r, rad, 32.0, 14.0, Color{0, 0, 0, 0.56})
			draw_shadow(dl, r, rad, 6.0, 2.0, Color{0, 0, 0, 0.28})
		} else {
			draw_shadow(dl, r, rad, 28.0, 11.0, Color{0, 0, 0, sp.id != .Default ? 0.28 : 0.11})
			draw_shadow(dl, r, rad, 5.0, 2.0, Color{0, 0, 0, sp.id != .Default ? 0.15 : 0.05})
		}
	}
	if sp.chrome_material != .Flat && (level == 0 || level == 5) {
		_ = skin_draw_chrome_backdrop(dl, r, th, rad, 1.0)
		return
	}
	if sp.id != .Default && level == 1 {
		if sp.chrome_material == .Aero_Glass {
			// Crisp floating Windows 7 sheet over real translucent Aero Glass: outer subtle white glass rim + dark hairline
			draw_shadow(dl, r, rad, 14.0, 4.0, Color{0.05, 0.14, 0.28, 0.18})
			draw_rect(dl, rect_inset(r, -1.0), Color{}, rad + 1.0, Color{1.0, 1.0, 1.0, 0.60}, 1.0)
			draw_rect(dl, r, fill, rad, Color{0.10, 0.20, 0.34, 0.42}, 1.0)
		} else {
			draw_rect(dl, r, fill, rad)
		}
		return
	}
	if sp.chrome_material == .Aero_Glass && (level == 3 || level == 4) {
		draw_rect(dl, r, fill, rad, Color{0, 0, 0, 0.42}, 1.0)
		if r.w > 8 && r.h > 8 {
			draw_rect(dl, rect_inset(r, 1.0), Color{}, max(0, rad - 1.0), Color{1, 1, 1, 0.85}, 1.0)
		}
		return
	}
	bdr := (sp.id != .Default && (level == 3 || level == 4)) ? th.border_strong : th.border
	draw_rect(dl, r, fill, rad, bdr, 1.0)
	if sp.id != .Default && (level == 3 || level == 4) && r.w > 8 && r.h > 8 {
		draw_rect(dl, Rect{r.x + 1, r.y + 1, r.w - 2, 1}, Color{1, 1, 1, 0.72})
	}
}

concentric_radius :: proc(inner_radius, padding: f32) -> f32 {
	return inner_radius + padding
}

// ── Springs ──────────────────────────────────────────────────────────────────
// A damped spring solved exactly, not stepped: where it is after `dt` depends only on where it was,
// so 30, 60, 120 and 240 Hz and a dropped frame all land on the same curve. The velocity carries
// over when the target changes, so an interrupted move bends toward the new place instead of
// stopping dead and starting again.
//
// `bounce` 0 is critically damped: no overshoot, 99.7% there after `duration`. Between two targets
// it never leaves the range they span, however often it is turned round, so an opacity or a width
// stays in bounds. Above 0 it overshoots (`duration` is then one period); below 0 it is overdamped.
//
// `eps` is how close counts as there, in the spring's own unit: SPRING_EPS for 0..1 values,
// SPRING_EPS_PX for points on screen. Code that moves `value` itself leaves the velocity alone to
// keep a glide going, or sets the whole Spring (spring_init) to start over.
Spring :: struct {
	value:  f32,
	target: f32,
	vel:    f32, // units per second
}

SPRING_EPS :: f32(0.0004)
SPRING_EPS_PX :: f32(0.5)
SPRING_SETTLE :: f32(8.0) // (1 + 8) e^-8 = 0.3% left: the same arrival as the e^-5.8 ease this replaced

spring_init :: proc(v: f32) -> Spring {
	return Spring{value = v, target = v, vel = 0}
}

// The spring's angular frequency and damping ratio for a duration and bounce.
spring_params :: proc(duration, bounce: f32) -> (omega, zeta: f32) {
	dur := max(duration, 0.05)
	if bounce > 0.001 do return 2.0 * math.PI / dur, max(1.0 - bounce, 0.35)
	if bounce < -0.001 do return SPRING_SETTLE / dur, min(1.0 - bounce, 4.0)
	return SPRING_SETTLE / dur, 1
}

// Offset from the target and velocity after `t` seconds of  d'' = -omega^2 d - 2 zeta omega d'.
//
//   d(t) = e^-at (d0 C + (v0 + a d0) S)        a = zeta omega
//   v(t) = e^-at (v0 C - (a v0 + omega^2 d0) S)
//
// With D = omega^2 (1 - zeta^2), C and S are cos(sqrt(D) t) and sin(sqrt(D) t) / sqrt(D) when it
// swings (D > 0), cosh and sinh of the same when it creeps (D < 0), and 1 and t between the two. S is
// the only one that divides by sqrt(D), and it has a series in D t^2, so nothing blows up near D = 0.
spring_solve :: proc(d0, v0, omega, zeta, t: f64) -> (d, v: f64) {
	a := zeta * omega
	D := omega * omega * (1 - zeta * zeta)
	q := D * t * t
	c, s: f64 // C and S, with e^-at multiplied in
	if abs(q) < 1e-3 {
		e := math.exp(-a * t)
		c = e * (1 - q / 2 + q * q / 24)
		s = e * t * (1 - q / 6 + q * q / 120)
	} else if q > 0 {
		w := math.sqrt(D)
		e := math.exp(-a * t)
		c, s = e * math.cos(w * t), e * math.sin(w * t) / w
	} else {
		w := math.sqrt(-D) // the two exponentials apart: cosh alone overflows on a long dt
		slow, fast := math.exp((w - a) * t), math.exp((-w - a) * t)
		c, s = (slow + fast) / 2, (slow - fast) / (2 * w)
	}
	return d0 * c + (v0 + a * d0) * s, v0 * c - (a * v0 + omega * omega * d0) * s
}

// Moves the spring on by `dt` seconds. True while it is still moving.
spring_step :: proc(s: ^Spring, dt: f32, duration: f32 = 0.16, bounce: f32 = 0.0, eps: f32 = SPRING_EPS) -> bool {
	omega, zeta := spring_params(duration, bounce)
	// At rest: close, and too slow to go further than that. vel / omega is a distance.
	rest :: proc(s: ^Spring, omega, eps: f32) -> bool {
		if abs(s.target - s.value) >= eps || abs(s.vel) >= eps * omega do return false
		s.value, s.vel = s.target, 0
		return true
	}
	if rest(s, omega, eps) do return false
	if dt <= 0 do return true
	d, v := spring_solve(f64(s.value) - f64(s.target), f64(s.vel), f64(omega), f64(zeta), f64(dt))
	s.value, s.vel = s.target + f32(d), f32(v)
	return !rest(s, omega, eps) // there now: this frame is the last one it needs
}

// How much of the way an ease with time constant `tau` goes in `dt`: the same over any frame rate.
ease_k :: proc(dt, tau: f32) -> f32 {
	return 1 - math.exp(-max(dt, 0) / tau)
}

// ── Fluid Hover (use-fluid-hover: single physics pill gliding across rows!) ──
Fluid_Hover :: struct {
	x, y, w, h: Spring,
	opacity:    Spring,
	active:     bool,
	has_pos:    bool,
}

fluid_hover_target :: proc(fh: ^Fluid_Hover, r: Rect, active: bool) {
	if active {
		if !fh.has_pos || fh.opacity.value < 0.05 {
			// Snap to first hovered item cleanly so pill doesn't fly in from (0,0)!
			fh.x = spring_init(r.x)
			fh.y = spring_init(r.y)
			fh.w = spring_init(r.w)
			fh.h = spring_init(r.h)
			fh.has_pos = true
		} else {
			fh.x.target = r.x
			fh.y.target = r.y
			fh.w.target = r.w
			fh.h.target = r.h
		}
		fh.opacity.target = 1.0
		fh.active = true
	} else {
		fh.opacity.target = 0.0
		fh.active = false
	}
}

fluid_hover_step :: proc(fh: ^Fluid_Hover, dt: f32) -> bool {
	anim := false
	anim |= spring_step(&fh.x, dt, 0.14, eps = SPRING_EPS_PX)
	anim |= spring_step(&fh.y, dt, 0.14, eps = SPRING_EPS_PX)
	anim |= spring_step(&fh.w, dt, 0.14, eps = SPRING_EPS_PX)
	anim |= spring_step(&fh.h, dt, 0.14, eps = SPRING_EPS_PX)
	anim |= spring_step(&fh.opacity, dt, 0.11)
	return anim
}

draw_fluid_hover :: proc(dl: ^Draw_List, fh: ^Fluid_Hover, color: Color, pill_radius: f32 = -1, list_margin: f32 = -1, list_w: f32 = 0, on: ^Theme = nil) {
	if fh.opacity.value <= 0.01 || fh.w.value <= 1 || fh.h.value <= 1 do return
	r := Rect{fh.x.value, fh.y.value, fh.w.value, fh.h.value}
	sp := active_skin_spec()
	if sp.selection_style != .Pill {
		th_tmp := Theme{skin = g_app.skin, skin_plugin_slot = g_app.skin_plugin_slot}
		if on != nil do th_tmp.text, th_tmp.hover_fill = on.text, on.hover_fill // what the words under it are drawn with
		if list_w > 0 && skin_has_ruled_lists(&th_tmp) do r.w = list_w
		if list_margin >= 0 do r = skin_list_row_rect(&th_tmp, r, list_margin)
		rad := sp.row_radius >= 0 ? sp.row_radius : (pill_radius >= 0 ? pill_radius : r.h * 0.5)
		if skin_draw_hover_row(dl, r, rad, &th_tmp, fh.opacity.value) do return
	}
	rad := pill_radius >= 0 ? pill_radius : (r.h * 0.5)
	c := Color{color[0], color[1], color[2], color[3] * fh.opacity.value}
	draw_rect(dl, r, c, rad)
}

// ── Overlay Scrollbar (Scroll_Area: slim at rest, widens on hover, 1:1 mouse-draggable!) ─
Scroll_Area :: struct {
	offset:            f32,
	content_h:         f32,
	hover_t:           Spring,
	dragging:          bool,
	drag_start_y:      f32,
	drag_start_offset: f32,
	// Overlay scroll bars (system "Show scroll bars: When scrolling"): hidden at rest.
	last_offset:       f32,
	moved_at:          f64, // app clock of the last scroll movement (0 = never)
	show_t:            Spring,
	// scroll_physics.odin
	over:              f32, // how far past an end it is drawn: above 0 past the bottom, below 0 past the top
	stretch:           Scroll_Stretch,
	coast:             f32, // what is left of a wheel notch
}

SCROLLBAR_LINGER :: 1.0 // overlay bar stays this long after scrolling stops, then fades

// Whether a scroll bar shows now, and how long until that changes (0 = no change pending).
// Legacy style ("Always"): always. Overlay style: while dragged, while the pointer is on its track,
// and for SCROLLBAR_LINGER after the last scroll.
scrollbar_visibility :: proc(overlay: bool, now, moved_at: f64, hovering, dragging: bool) -> (show: bool, wake_in: f64) {
	if !overlay || dragging || hovering do return true, 0
	if moved_at > 0 {
		left := SCROLLBAR_LINGER - (now - moved_at)
		if left > 0 do return true, left
	}
	return false, 0
}

scroll_area_thumb_metrics :: proc(vp: Rect, sa: ^Scroll_Area) -> (track_r, thumb_r: Rect, max_scroll, travel: f32, visible: bool) {
	if sa.content_h <= vp.h + 1.0 do return
	max_scroll = sa.content_h - vp.h
	sa.offset = clamp(sa.offset, 0, max_scroll)
	track_r = Rect{vp.x + vp.w - 16, vp.y + 4, 16, max(0, vp.h - 8)}
	usable_h := max(1.0, vp.h - 12.0)
	thumb_h := clamp((vp.h / sa.content_h) * usable_h, 28.0, usable_h)
	if sa.over != 0 do thumb_h = max(12.0, thumb_h - abs(sa.over)) // squeezed against the end it is past
	travel = max(1.0, usable_h - thumb_h)
	frac := sa.offset / max(max_scroll, 1.0)
	thumb_y := vp.y + 6.0 + frac * travel
	thumb_r = Rect{vp.x + vp.w - 14, thumb_y, 14, thumb_h}
	visible = true
	return
}

scroll_area_pointer_down :: proc(sa: ^Scroll_Area, vp: Rect, mx, my: f32) -> bool {
	track_r, thumb_r, max_s, travel, vis := scroll_area_thumb_metrics(vp, sa)
	if !vis || !rect_contains(track_r, mx, my) do return false
	if rect_contains(thumb_r, mx, my) {
		sa.dragging = true
		sa.drag_start_y = my
		sa.drag_start_offset = sa.offset
		return true
	}
	// Click directly on track: jump thumb center straight to cursor and begin dragging!
	rel := clamp((my - (vp.y + 6.0 + thumb_r.h * 0.5)) / travel, 0.0, 1.0)
	sa.offset = rel * max_s
	sa.dragging = true
	sa.drag_start_y = my
	sa.drag_start_offset = sa.offset
	return true
}

scroll_area_pointer_move :: proc(sa: ^Scroll_Area, vp: Rect, my: f32) -> bool {
	if !sa.dragging do return false
	_, _, max_s, travel, vis := scroll_area_thumb_metrics(vp, sa)
	if !vis {
		sa.dragging = false
		return false
	}
	dy := my - sa.drag_start_y
	sa.offset = clamp(sa.drag_start_offset + (dy / travel) * max_s, 0.0, max_s)
	return true
}

scroll_area_pointer_up :: proc(sa: ^Scroll_Area) {
	sa.dragging = false
}

// Moves a scroll bar's hover and fade on by `dt`. Draws nothing: a surface that knows its content's
// height before it draws calls this with its other springs, and scrollbar_paint when it draws.
scrollbar_step :: proc(vp: Rect, sa: ^Scroll_Area, mx, my, dt: f32) -> bool {
	track_r, _, _, _, vis := scroll_area_thumb_metrics(vp, sa)
	if !vis {
		sa.offset = 0
		sa.dragging = false
		sa.hover_t.target = 0
		return spring_step(&sa.hover_t, dt, 0.14)
	}
	on_track := rect_contains(track_r, mx, my)
	sa.hover_t.target = (sa.dragging || on_track) ? 1.0 : 0.0
	anim := spring_step(&sa.hover_t, dt, 0.14)

	now := g_app.elapsed_sec
	if abs(sa.offset - sa.last_offset) > 0.25 || sa.over != 0 {
		sa.last_offset = sa.offset
		sa.moved_at = max(now, 0.001)
	}
	overlay := diri_os_scroller_overlay() && !active_skin_spec().always_scrollbars
	show, wake := scrollbar_visibility(overlay, now, sa.moved_at, on_track, sa.dragging)
	if wake > 0 do frame_wake_after(wake + 0.016) // one redraw for the fade-out
	sa.show_t.target = show ? 1.0 : 0.0
	if overlay {
		anim |= spring_step(&sa.show_t, dt, 0.12)
	} else {
		sa.show_t = spring_init(1)
	}
	return anim
}

scrollbar_paint :: proc(dl: ^Draw_List, vp: Rect, sa: ^Scroll_Area, th: ^Theme) {
	if skin_draw_scrollbar(dl, vp, sa, th) do return
	_, thumb_r, _, _, vis := scroll_area_thumb_metrics(vp, sa)
	if !vis || sa.show_t.value < 0.01 do return
	w := 2.5 + sa.hover_t.value * 2.5
	alpha := ((th.dark ? f32(0.16) : f32(0.14)) + sa.hover_t.value * (sa.dragging ? 0.30 : 0.18)) * sa.show_t.value
	col := th.dark ? Color{1, 1, 1, alpha} : Color{0, 0, 0, alpha}
	draw_rect(dl, Rect{vp.x + vp.w - w - 2, thumb_r.y, w, thumb_r.h}, col, w * 0.5)
}

// Both at once, for surfaces that learn how tall their content is by drawing it.
draw_overlay_scrollbar :: proc(dl: ^Draw_List, vp: Rect, sa: ^Scroll_Area, mx, my: f32, th: ^Theme, dt: f32) -> bool {
	anim := scrollbar_step(vp, sa, mx, my, dt)
	scrollbar_paint(dl, vp, sa, th)
	return anim
}

// ── Native Text Input Buffer (UTF-8 + macOS IME + Caret/Selection + Option/Cmd Editing) ──
// Longest text a field holds. The message box takes pasted logs and specs, so this is generous;
// anything longer is attached as a file instead of being cut (composer_paste.odin).
FIELD_CAP :: 64 * 1024

Text_Field :: struct {
	buf:           [FIELD_CAP]u8,
	ext:           []u8, // storage for longer text than buf holds (a schedule's prompt); owned by the caller
	grow:          bool, // `ext` is the field's own and gets longer as the text does (field_reserve)
	len:           int,
	cursor:        int,
	sel_anchor:    int, // the selection runs from here to the cursor; -1: none
	cursor_active: bool,
	marked:        [64]u8,
	marked_len:    int,
	scroll_y:      f32,
	stick_bottom:  bool,
	shown_caret:   int, // caret and text length the view last followed: a wheel scroll holds until one changes
	shown_len:     int,
}

// Room for `n` bytes. Only a `grow` field gets more than it has; its `ext` is then the field's own.
field_reserve :: proc(f: ^Text_Field, n: int) {
	if !f.grow || n <= len(field_bytes(f)) do return
	more := make([]u8, max(n, 2 * len(field_bytes(f))), runtime.heap_allocator())
	copy(more, field_bytes(f)[:f.len])
	delete(f.ext, runtime.heap_allocator())
	f.ext = more
}

field_bytes :: proc(f: ^Text_Field) -> []u8 {
	return len(f.ext) > 0 ? f.ext : f.buf[:]
}

field_str :: proc(f: ^Text_Field) -> string {
	return string(field_bytes(f)[:f.len])
}

field_marked :: proc(f: ^Text_Field) -> string {
	return string(f.marked[:f.marked_len])
}

field_cursor :: proc(f: ^Text_Field) -> int {
	if f == nil do return 0
	if !f.cursor_active do return f.len
	return clamp(f.cursor, 0, f.len)
}

field_sel_range :: proc(f: ^Text_Field) -> (lo, hi: int, has_sel: bool) {
	if f == nil || f.len <= 0 do return 0, 0, false
	if !f.cursor_active || f.sel_anchor < 0 do return 0, 0, false
	c := clamp(f.cursor, 0, f.len)
	a := clamp(f.sel_anchor, 0, f.len)
	if a == c do return 0, 0, false
	return min(a, c), max(a, c), true
}

field_all_selected :: proc(f: ^Text_Field) -> bool {
	lo, hi, has := field_sel_range(f)
	return has && lo == 0 && hi == f.len
}

field_select_all :: proc(f: ^Text_Field) {
	if f.len <= 0 do return
	f.sel_anchor, f.cursor, f.cursor_active = 0, f.len, true
}

field_selected_text :: proc(f: ^Text_Field) -> string {
	lo, hi, ok := field_sel_range(f)
	if !ok do return ""
	return string(field_bytes(f)[lo:hi])
}

field_sync_cursor :: proc(f: ^Text_Field) {
	if !f.cursor_active {
		f.cursor = f.len
		f.sel_anchor = -1
		f.cursor_active = true
	} else {
		f.cursor = clamp(f.cursor, 0, f.len)
		f.sel_anchor = min(f.sel_anchor, f.len)
	}
}

field_clear :: proc(f: ^Text_Field) {
	f.len = 0
	f.cursor = 0
	f.sel_anchor = -1
	f.cursor_active = false
	f.marked_len = 0
	f.scroll_y = 0
	f.stick_bottom = true
	f.shown_caret = -1 // what comes next is followed, even where the caret lands on the same byte
}

@(private = "file")
field_is_word_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b >= 0x80
}

@(private = "file")
field_prev_rune :: proc(s: string, pos: int) -> int {
	p := clamp(pos, 0, len(s))
	if p <= 0 do return 0
	p -= 1
	for p > 0 && (s[p] & 0xC0) == 0x80 do p -= 1
	return p
}

@(private = "file")
field_next_rune :: proc(s: string, pos: int) -> int {
	p := clamp(pos, 0, len(s))
	if p >= len(s) do return len(s)
	p += 1
	for p < len(s) && (s[p] & 0xC0) == 0x80 do p += 1
	return p
}

@(private = "file")
field_word_left :: proc(s: string, pos: int) -> int {
	p := clamp(pos, 0, len(s))
	if p <= 0 do return 0
	// macOS Cocoa word-left: skip non-word chars (spaces/punctuation), then skip word chars
	for p > 0 && !field_is_word_byte(s[p - 1]) {
		if s[p - 1] == '\n' && p < pos do break
		p = field_prev_rune(s, p)
	}
	if quote_tok_at(s, p - 4) do return p == pos ? p - 4 : p // a quote is a step of its own (composer_blocks.odin)
	for p > 0 && field_is_word_byte(s[p - 1]) && !quote_tok_at(s, p - 4) {
		p = field_prev_rune(s, p)
	}
	return p
}

@(private = "file")
field_word_right :: proc(s: string, pos: int) -> int {
	p := clamp(pos, 0, len(s))
	if p >= len(s) do return len(s)
	// macOS Cocoa word-right: skip non-word chars, then skip word chars
	for p < len(s) && !field_is_word_byte(s[p]) {
		if s[p] == '\n' && p > pos do break
		p = field_next_rune(s, p)
	}
	if quote_tok_at(s, p) do return p == pos ? p + 4 : p
	for p < len(s) && field_is_word_byte(s[p]) && !quote_tok_at(s, p) {
		p = field_next_rune(s, p)
	}
	return p
}

// A line of words also starts after a quote in the message box and ends before one (composer_blocks.odin).
@(private = "file")
field_line_start :: proc(s: string, pos: int) -> int {
	p := clamp(pos, 0, len(s))
	for p > 0 && s[p - 1] != '\n' && !quote_tok_at(s, p - 4) do p -= 1
	return p
}

@(private = "file")
field_line_end :: proc(s: string, pos: int) -> int {
	p := clamp(pos, 0, len(s))
	for p < len(s) && s[p] != '\n' && !quote_tok_at(s, p) do p += 1
	return p
}

@(private = "file")
field_move_line_vertical :: proc(s: string, pos: int, dir: int) -> int {
	p := clamp(pos, 0, len(s))
	ls := field_line_start(s, p)
	col := p - ls
	if dir < 0 {
		if ls == 0 do return 0
		prev_end := ls - 1
		if quote_tok_at(s, ls - 4) { // past a quote, to the words before it
			prev_end = ls - 4
			if prev_end > 0 && s[prev_end - 1] == '\n' do prev_end -= 1
		}
		prev_start := field_line_start(s, prev_end)
		target := min(prev_start + col, prev_end)
		for target > prev_start && target < len(s) && (s[target] & 0xC0) == 0x80 do target -= 1
		return target
	}
	le := field_line_end(s, p)
	if le >= len(s) do return len(s)
	next_start := le + 1
	if quote_tok_at(s, le) do next_start = le + 4
	else if quote_tok_at(s, next_start) do next_start += 4 // the newline only ended the words before it
	next_end := field_line_end(s, next_start)
	target := min(next_start + col, next_end)
	for target > next_start && target < len(s) && (s[target] & 0xC0) == 0x80 do target -= 1
	return target
}

field_delete_range :: proc(f: ^Text_Field, lo_in, hi_in: int) -> bool {
	lo := clamp(lo_in, 0, f.len)
	hi := clamp(hi_in, 0, f.len)
	if hi <= lo do return false
	composer_dust_take(f, lo, hi) // composer_dust.odin: nothing unless a key is deleting in the message box
	tail := f.len - hi
	if tail > 0 {
		b := field_bytes(f)
		copy(b[lo:lo + tail], b[hi:f.len])
	}
	f.len -= (hi - lo)
	f.cursor = lo
	f.sel_anchor = -1
	f.cursor_active = true
	if f.len == 0 do f.scroll_y = 0
	return true
}

field_delete_selection :: proc(f: ^Text_Field) -> bool {
	lo, hi, ok := field_sel_range(f)
	if !ok do return false
	return field_delete_range(f, lo, hi)
}

field_move_cursor :: proc(f: ^Text_Field, new_pos: int, extend_sel: bool) {
	field_sync_cursor(f)
	if extend_sel {
		if f.sel_anchor < 0 do f.sel_anchor = f.cursor
		f.cursor = clamp(new_pos, 0, f.len)
	} else {
		f.cursor = clamp(new_pos, 0, f.len)
		f.sel_anchor = -1
	}
	f.stick_bottom = (f.cursor == f.len)
}

field_append_text :: proc(f: ^Text_Field, txt: string, allow_newlines: bool = false) -> bool {
	if f == nil || len(txt) == 0 do return false
	field_sync_cursor(f)
	_ = field_delete_selection(f)
	f.marked_len = 0

	// Normalize CRLF/LF into a stack buffer first so we can insert cleanly at cursor!
	norm := make([]u8, len(txt), context.temp_allocator)
	nn := 0
	i := 0
	for i < len(txt) && nn < len(norm) {
		b := txt[i]
		if b == '\r' {
			if i + 1 < len(txt) && txt[i + 1] == '\n' do i += 1
			norm[nn] = allow_newlines ? '\n' : ' '
			nn += 1
		} else if b == '\n' {
			norm[nn] = allow_newlines ? '\n' : ' '
			nn += 1
		} else if b == 0xE2 && i + 2 < len(txt) && txt[i + 1] == 0x80 && (txt[i + 2] == 0xA8 || txt[i + 2] == 0xA9) {
			// U+2028 / U+2029 line and paragraph separators (some web pages, rich editors)
			norm[nn] = allow_newlines ? '\n' : ' '
			nn += 1
			i += 2
		} else {
			norm[nn] = b
			nn += 1
		}
		i += 1
	}
	field_reserve(f, f.len + nn)
	buf := field_bytes(f)
	avail := len(buf) - f.len
	if avail <= 0 || nn <= 0 do return false
	ins := min(nn, avail)
	for ins > 0 && ins < nn && (norm[ins] & 0xC0) == 0x80 do ins -= 1
	if ins <= 0 do return false

	c := clamp(f.cursor, 0, f.len)
	tail := f.len - c
	if tail > 0 {
		copy(buf[c + ins:c + ins + tail], buf[c:f.len])
	}
	copy(buf[c:c + ins], norm[:ins])
	f.len += ins
	f.cursor = c + ins
	f.sel_anchor = -1
	f.cursor_active = true
	f.stick_bottom = (f.cursor == f.len)
	return true
}

field_handle_event :: proc(f: ^Text_Field, ev_in: Event) -> bool {
	ev := ev_in
	#partial switch ev.kind {
	case .Text:
		n := int(ev.text_len)
		if n > 0 {
			return field_append_text(f, string(ev.text[:n]), false)
		}
	case .IME_Marked:
		n := int(ev.text_len)
		if n < 0 do n = 0
		if n > len(f.marked) do n = len(f.marked)
		if n > 0 do copy(f.marked[:n], ev.text[:n])
		f.marked_len = n
		f.stick_bottom = (field_cursor(f) == f.len)
		return true
	case .Key_Down:
		has_cmd := (ev.mods & MOD_CMD) != 0
		has_alt := (ev.mods & MOD_ALT) != 0
		has_ctrl := (ev.mods & MOD_CTRL) != 0
		has_shift := (ev.mods & MOD_SHIFT) != 0
		s := field_str(f)

		// ⌘A: Select all
		if has_cmd && !has_alt && !has_ctrl && !has_shift && ev.key == .A {
			field_select_all(f)
			return true
		}

		// Native macOS Emacs/Cocoa Ctrl bindings (Ctrl+A, Ctrl+E, Ctrl+K, Ctrl+U, Ctrl+W, Ctrl+D, Ctrl+B, Ctrl+F)
		if has_ctrl && !has_cmd && !has_alt {
			ch: u8 = 0
			if ev.text_len > 0 {
				ch = ev.text[0]
				if ch >= 'A' && ch <= 'Z' do ch += 32
			} else {
				#partial switch ev.key {
				case .A: ch = 'a'
				case .B: ch = 'b'
				case .D: ch = 'd'
				case .F: ch = 'f'
				case .K: ch = 'k'
				case .W: ch = 'w'
				}
			}
			switch ch {
			case 'a':
				field_move_cursor(f, field_line_start(s, field_cursor(f)), has_shift)
				return true
			case 'e':
				field_move_cursor(f, field_line_end(s, field_cursor(f)), has_shift)
				return true
			case 'b':
				field_move_cursor(f, field_prev_rune(s, field_cursor(f)), has_shift)
				return true
			case 'f':
				field_move_cursor(f, field_next_rune(s, field_cursor(f)), has_shift)
				return true
			case 'w':
				if !field_delete_selection(f) {
					c := field_cursor(f)
					_ = field_delete_range(f, field_word_left(s, c), c)
				}
				return true
			case 'u':
				if !field_delete_selection(f) {
					c := field_cursor(f)
					ls := field_line_start(s, c)
					_ = field_delete_range(f, ls < c ? ls : 0, c)
				}
				return true
			case 'k':
				if !field_delete_selection(f) {
					c := field_cursor(f)
					le := field_line_end(s, c)
					_ = field_delete_range(f, c, le > c ? le : field_next_rune(s, c))
				}
				return true
			case 'd':
				if !field_delete_selection(f) {
					c := field_cursor(f)
					_ = field_delete_range(f, c, field_next_rune(s, c))
				}
				return true
			}
		}

		#partial switch ev.key {
		case .Backspace:
			if field_delete_selection(f) {
				f.stick_bottom = (f.cursor == f.len)
				return true
			}
			c := field_cursor(f)
			if c <= 0 do return true
			if has_cmd {
				// ⌘⌫: Delete to start of current line (or preceding newline if at line start!)
				ls := field_line_start(s, c)
				del_from := (ls < c) ? ls : field_prev_rune(s, c)
				_ = field_delete_range(f, del_from, c)
			} else if has_alt {
				// ⌥⌫: Delete word left
				_ = field_delete_range(f, field_word_left(s, c), c)
			} else {
				// ⌫: Delete 1 UTF-8 rune left
				_ = field_delete_range(f, field_prev_rune(s, c), c)
			}
			f.stick_bottom = (f.cursor == f.len)
			return true

		case .Delete:
			if field_delete_selection(f) {
				f.stick_bottom = (f.cursor == f.len)
				return true
			}
			c := field_cursor(f)
			if c >= f.len do return true
			if has_cmd {
				// ⌘⌦: Delete to end of current line
				le := field_line_end(s, c)
				del_to := (le > c) ? le : field_next_rune(s, c)
				_ = field_delete_range(f, c, del_to)
			} else if has_alt {
				// ⌥⌦: Delete word right
				_ = field_delete_range(f, c, field_word_right(s, c))
			} else {
				// ⌦: Forward delete 1 UTF-8 rune right
				_ = field_delete_range(f, c, field_next_rune(s, c))
			}
			f.stick_bottom = (f.cursor == f.len)
			return true

		case .Left:
			lo, _, has_sel := field_sel_range(f)
			if has_sel && !has_shift && !has_cmd && !has_alt {
				field_move_cursor(f, lo, false)
				return true
			}
			c := field_cursor(f)
			tgt := has_cmd ? field_line_start(s, c) : (has_alt ? field_word_left(s, c) : field_prev_rune(s, c))
			field_move_cursor(f, tgt, has_shift)
			return true

		case .Right:
			_, hi, has_sel := field_sel_range(f)
			if has_sel && !has_shift && !has_cmd && !has_alt {
				field_move_cursor(f, hi, false)
				return true
			}
			c := field_cursor(f)
			tgt := has_cmd ? field_line_end(s, c) : (has_alt ? field_word_right(s, c) : field_next_rune(s, c))
			field_move_cursor(f, tgt, has_shift)
			return true

		case .Up:
			c := field_cursor(f)
			tgt := (has_cmd || has_alt) ? 0 : field_move_line_vertical(s, c, -1)
			field_move_cursor(f, tgt, has_shift)
			return true

		case .Down:
			c := field_cursor(f)
			tgt := (has_cmd || has_alt) ? f.len : field_move_line_vertical(s, c, 1)
			field_move_cursor(f, tgt, has_shift)
			return true

		case .Home:
			field_move_cursor(f, has_cmd ? 0 : field_line_start(s, field_cursor(f)), has_shift)
			return true

		case .End:
			field_move_cursor(f, has_cmd ? f.len : field_line_end(s, field_cursor(f)), has_shift)
			return true
		}
	}
	return false
}

contains_ci :: proc(haystack, needle: string) -> bool {
	if len(needle) == 0 do return true
	h := strings.to_lower(haystack, context.temp_allocator)
	n := strings.to_lower(needle, context.temp_allocator)
	return strings.contains(h, n)
}

// ── Official Untitled UI Vector Icon Set (@untitledui/icons 24x24 Retina) ────
// All UI icons in Diri MUST come exclusively from Untitled UI (untitledui.com/free-icons).
UI_Icon :: enum i32 {
	Search_Md                 = 0,
	Plus                      = 1,
	X_Close                   = 2,
	Settings_01               = 3,
	Moon_01                   = 4,
	Sun                       = 5,
	Layout_Left               = 6,
	Layout_Right              = 7,
	Chevron_Down              = 8,
	Chevron_Up                = 9,
	Chevron_Selector_Vertical = 10,
	Arrow_Up                  = 11,
	Copy_01                   = 12,
	Check                     = 13,
	Bell_01                   = 14,
	Palette                   = 15,
	Info_Circle               = 16,
	Columns_02                = 17,
	Terminal_Square           = 18,
	Message_Chat_Circle       = 19,
	File_06                   = 20,
	Globe_02                  = 21,
	Folder                    = 22,
	Dots_Horizontal           = 23,
	Git_Branch_02             = 24,
	Switch_Horizontal_01      = 25,
	Pin_02                    = 26,
	Archive                   = 27,
	Arrow_Left                = 28,
	Arrow_Right               = 29,
	Refresh_Cw_01             = 30,
	Link_External_01          = 31,
	Chevron_Right             = 32,
	Edit_03                   = 33,
	Lightbulb_02              = 34,
	Alert_Circle              = 35,
	Microphone_01             = 36,
	Volume_Max                = 37,
	Arrow_Down                = 38,
	Bar_Chart_01              = 39,
	Chevron_Left              = 40,
	Calendar                  = 41,
	// Sidebar triage (sidebar_g.odin)
	Clock                     = 60,
	Alarm_Clock               = 61,
	Alarm_Clock_Off           = 62,
	Undo_2                    = 63,
	Filter_Lines              = 64, // sidebar project scope button
	// Message actions (message_actions.odin)
	Text_Quote = 70,
	List_Plus = 71, // composer: queue the draft while the agent works
	Corner_Up_Right = 72, // composer: steer the draft into the running turn
	// Terminal program glyphs (terminal_names.odin)
	Server        = 80,
	Hexagon       = 81,
	Code_Brackets = 82,
	Package       = 83,
	Activity      = 84,
	Book_Open     = 85,
	// Remote hosts (remote_ui.odin): Server above is shared
	Laptop        = 86,
	Mouse_Pointer = 87, // Settings › Computer use
	Window_Close  = 88, // window_chrome.odin: Windows' thin close cross
	Keyboard      = 89, // Settings › Keyboard
	Grid_01         = 90, // sidebar_nav.odin: Canvas overview toggle
	// Browser panel polish (browser_tab.odin, browser_polish.odin, browser_newtab.odin)
	Pick_Element    = 91,
	Annotate_Region = 92,
	Viewport_Fill   = 93,
	Viewport_Mobile = 94,
	Viewport_Tablet = 95,
	Rotate_Cw       = 96,
	Stop_Square     = 97,
	Layout_Top      = 98, // split drop preview (splits.odin)
	Layout_Bottom   = 99,
	Cloud           = 114, // remote_cloud.odin (a project glyph)
	Puzzle          = 122, // plugins (a project glyph)
	Key             = 160, // composer_secrets.odin: pasted secret chip (100..155 are project glyphs)
	Lock            = 161, // composer_secrets.odin: secure secret to file
	Eye             = 162, // composer_secrets.odin: reveal secret value
	Eye_Off         = 163, // privacy_mode.odin / composer_secrets.odin: hide / privacy mode
	Pen             = 164, // browser_annotate.odin, through Trash
	Shape_Box       = 165,
	Shape_Arrow     = 166,
	Text_Tool       = 167,
	Trash           = 168,
	Maximize_01     = 169, // inline_video.odin: open a video large
	Volume_X        = 170,
}

draw_ui_icon :: proc(dl: ^Draw_List, icon: UI_Icon, cx, cy, size_pt: f32, color: Color) {
	g: Glyph
	if !diri_os_ui_icon(i32(icon), size_pt, &g) do return
	draw_push_ink(dl, Quad{
		x = math.round(cx - g.w * 0.5), y = math.round(cy - g.h * 0.5), w = g.w, h = g.h,
		r = color[0], g = color[1], b = color[2], a = color[3],
		kind = 1,
		u0 = g.u0, v0 = g.v0, u1 = g.u1, v1 = g.v1,
	})
}

draw_chevron_down :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, flip_up: bool = false) {
	draw_ui_icon(dl, flip_up ? .Chevron_Up : .Chevron_Down, cx, cy, 13.0, color)
}

draw_chevrons_up_down :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .Chevron_Selector_Vertical, cx, cy, 13.5, color)
}

draw_plus_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, half: f32 = 4.5) {
	draw_ui_icon(dl, .Plus, cx, cy, clamp(half * 3.1, 12.0, 18.0), color)
}

draw_close_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .X_Close, cx, cy, 13.0, color)
}

draw_search_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .Search_Md, cx, cy, 14.5, color)
}

draw_sidebar_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, right_side: bool) {
	draw_ui_icon(dl, right_side ? .Layout_Right : .Layout_Left, cx, cy, 15.5, color)
}

draw_gear_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .Settings_01, cx, cy, 15.0, color)
}

draw_moon_sun_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, dark: bool) {
	draw_ui_icon(dl, dark ? .Moon_01 : .Sun, cx, cy, 15.0, color)
}

draw_arrow_up_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .Arrow_Up, cx, cy, 14.5, color)
}

draw_copy_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .Copy_01, cx, cy, 13.5, color)
}

draw_status_circle :: proc(dl: ^Draw_List, cx, cy: f32, filled: bool, color: Color) {
	if filled {
		draw_rect(dl, Rect{cx - 3.2, cy - 3.2, 6.4, 6.4}, color, 3.2)
	} else {
		draw_rect(dl, Rect{cx - 3.4, cy - 3.4, 6.8, 6.8}, Color{0, 0, 0, 0}, 3.4, color, 1.25)
	}
}

draw_bell_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .Bell_01, cx, cy, 14.5, color)
}

draw_palette_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .Palette, cx, cy, 14.5, color)
}

draw_info_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .Info_Circle, cx, cy, 14.5, color)
}

draw_terminal_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, size_pt: f32 = 14.5) {
	draw_ui_icon(dl, .Terminal_Square, cx, cy, size_pt, color)
}

draw_chat_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, size_pt: f32 = 14.0) {
	draw_ui_icon(dl, .Message_Chat_Circle, cx, cy, size_pt, color)
}

draw_notes_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, size_pt: f32 = 14.0) {
	draw_ui_icon(dl, .File_06, cx, cy, size_pt, color)
}

draw_browser_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, size_pt: f32 = 14.0) {
	draw_ui_icon(dl, .Globe_02, cx, cy, size_pt, color)
}

draw_phone_pane_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, size_pt: f32 = 14.0) {
	draw_ui_icon(dl, .Viewport_Mobile, cx, cy, size_pt, color)
}

draw_files_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, size_pt: f32 = 14.0) {
	draw_ui_icon(dl, .Folder, cx, cy, size_pt, color)
}

draw_more_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, size_pt: f32 = 14.0) {
	draw_ui_icon(dl, .Dots_Horizontal, cx, cy, size_pt, color)
}

// Notion / macOS crisp animated pill toggle switch (t: 0.0 = off, 1.0 = on)
draw_pill_toggle :: proc(dl: ^Draw_List, r: Rect, t_in: f32, th: ^Theme) {
	t := clamp(t_in, 0.0, 1.0)
	off_bg := th.dark ? Color{1, 1, 1, 0.22} : Color{0, 0, 0, 0.16}
	on_bg := rgba_hex(0x2383E2) // Notion / macOS crisp system blue
	bg := Color{
		off_bg[0] + (on_bg[0] - off_bg[0]) * t,
		off_bg[1] + (on_bg[1] - off_bg[1]) * t,
		off_bg[2] + (on_bg[2] - off_bg[2]) * t,
		off_bg[3] + (on_bg[3] - off_bg[3]) * t,
	}
	draw_rect(dl, r, bg, r.h * 0.5)
	knob_d := max(8.0, r.h - 4.0)
	kx := r.x + 2.0 + (r.w - knob_d - 4.0) * t
	ky := r.y + (r.h - knob_d) * 0.5
	draw_rect(dl, Rect{kx, ky, knob_d, knob_d}, Color{1, 1, 1, 0.96}, knob_d * 0.5)
}

// 3x3 dot loader in one of the mark patterns (mark_patterns.odin), on whole device pixels.
draw_matrix_loader :: proc(dl: ^Draw_List, cx, cy: f32, elapsed_sec: f64, color: Color, dot_sz: f32 = 2.2, gap: f32 = 1.6, speed: f32 = 1.0, pattern: Mark_Pattern = .Wave) {
	q0 := dl.count
	g := mark_geom(cx, cy, dot_sz, gap, diri_os_pixel_scale())
	u := mark_cycle(pattern, elapsed_sec, speed) // ca_marks.odin: one clock, so hover or a handover never restarts it
	for i in 0 ..< 9 {
		r := Rect{g.x + f32(i % 3) * (g.dot + g.gap), g.y + f32(i / 3) * (g.dot + g.gap), g.dot, g.dot}
		draw_rect(dl, r, Color{color[0], color[1], color[2], color[3] * mark_level(pattern, i, u)}, g.dot * MARK_ROUND)
	}
	// Core Animation may take it over (ca_marks.odin); under Reduce Motion there is nothing to run.
	if !g_marks_still do ca_mark_record(dl, q0, g.x + g.size * 0.5, g.y + g.size * 0.5, g.dot, g.gap, speed, color, pattern)
}

// Official Untitled UI Check icon
draw_check_icon :: proc(dl: ^Draw_List, cx, cy: f32, color: Color) {
	draw_ui_icon(dl, .Check, cx, cy, 13.5, color)
}

// Brand logos the platform layer can draw; the values are its ids (diri_os_agent_logo).
Logo_Kind :: enum i8 {
	None     = -1,
	Claude   = 0,
	Codex    = 1,
	Pi       = 2,
	Gemini   = 3,
	OpenCode = 4,
	Cursor   = 5,
	Amp      = 6,
	GitHub   = 7,
	Slack    = 8,
	Linear   = 9,
	Notion   = 10,
	Figma    = 11,
	Vercel   = 12,
	Sentry   = 13,
	Git      = 14,
	Grok     = 15,
}

// Crisp Retina CoreGraphics Bezier brand logo for every coding agent
draw_agent_logo :: proc(dl: ^Draw_List, logo_id: Logo_Kind, cx, cy, size_pt: f32, color: Color, angle: f32 = 0, scale: f32 = 1) {
	g: Glyph
	if !diri_os_agent_logo(i32(logo_id), size_pt, &g) do return
	draw_push_ink(dl, Quad{
		x = cx - g.w * scale * 0.5, y = cy - g.h * scale * 0.5, w = g.w * scale, h = g.h * scale,
		r = color[0], g = color[1], b = color[2], a = color[3],
		kind = angle == 0 && scale == 1 ? 1 : 1.25, // turned around its middle (shader.metal)
		corner_radius = angle,
		u0 = g.u0, v0 = g.v0, u1 = g.u1, v1 = g.v1,
	})
}

// The border draw_rect would give `r`, in dashes: one even pattern all the way round, a whole number of
// them, so they neither bunch up nor break where a side meets a corner.
draw_dashed_outline :: proc(dl: ^Draw_List, r: Rect, radius: f32, color: Color, dash: f32 = 4, gap: f32 = 3, thick: f32 = 1) {
	if r.w < 2 || r.h < 2 || color[3] <= 0.002 do return
	rad := clamp(radius, thick, min(r.w, r.h) * 0.5)
	total := dashed_outline_len(r, rad, thick)
	n := max(int(math.round(total / (dash + gap))), 1)
	step := total / f32(n)
	on := step * dash / (dash + gap)
	for i in 0 ..< n {
		s := f32(i) * step
		a, ta, ca := dashed_outline_at(r, rad, thick, s)
		b, tb, cb := dashed_outline_at(r, rad, thick, s + on)
		lo, hi := [2]f32{min(a.x, b.x), min(a.y, b.y)}, [2]f32{max(a.x, b.x), max(a.y, b.y)}
		if ca < 0 && cb < 0 && ta == tb {
			h := thick * 0.5
			if ta.y == 0 do draw_rect(dl, Rect{lo.x, a.y - h, hi.x - lo.x, thick}, color)
			else do draw_rect(dl, Rect{a.x - h, lo.y, thick, hi.y - lo.y}, color)
			continue
		}
		// Round a corner: the corner's own border, seen through a window that ends where the dash does.
		for end in ([2][2][2]f32{{a, ta}, {b, tb}}) {
			p, t := end[0], end[1]
			k := abs(t.x) >= abs(t.y) ? 1 : 0 // cut across the line; along the other axis leave it room
			lo[k] = min(lo[k], p[k] - thick * 0.5 - 1)
			hi[k] = max(hi[k], p[k] + thick * 0.5 + 1)
		}
		clip := clip_push(dl, Rect{lo.x, lo.y, hi.x - lo.x, hi.y - lo.y})
		_, _, cm := dashed_outline_at(r, rad, thick, s + on * 0.5) // a corner shorter than a dash
		c := max(ca, cb, cm)
		side := [2]f32{min(r.w, (rad + step) * 2), min(r.h, (rad + step) * 2)}
		right, bottom := c == 0 || c == 1, c == 1 || c == 2
		draw_rect(dl, Rect{right ? r.x + r.w - side.x : r.x, bottom ? r.y + r.h - side.y : r.y, side.x, side.y}, {}, rad, color, thick)
		dl.clip = clip
	}
}

// The length of the middle of the line.
dashed_outline_len :: proc(r: Rect, rad, thick: f32) -> f32 {
	return 2 * (r.w - 2 * rad) + 2 * (r.h - 2 * rad) + math.TAU * (rad - thick * 0.5)
}

// `s` along the middle of the line, clockwise from the left end of the top side: where, which way it
// runs, and the corner it is in (0 top right, then clockwise; -1 on a side).
dashed_outline_at :: proc(r: Rect, rad, thick, s: f32) -> (p, t: [2]f32, corner: int) {
	s := math.mod(s, dashed_outline_len(r, rad, thick))
	ar := rad - thick * 0.5
	arc := ar * math.PI * 0.5
	mid := [4][2]f32{{r.x + r.w - rad, r.y + rad}, {r.x + r.w - rad, r.y + r.h - rad}, {r.x + rad, r.y + r.h - rad}, {r.x + rad, r.y + rad}}
	dir := [4][2]f32{{1, 0}, {0, 1}, {-1, 0}, {0, -1}}
	for i in 0 ..< 4 {
		side := (i % 2 == 0 ? r.w : r.h) - 2 * rad
		d, out := dir[i], dir[(i + 3) % 4]
		if s < side do return mid[i] + out * ar - d * (side - s), d, -1
		s -= side
		if s < arc || i == 3 {
			a := min(s, arc) / ar
			return mid[i] + out * (ar * math.cos(a)) + d * (ar * math.sin(a)), d * math.cos(a) - out * math.sin(a), i
		}
		s -= arc
	}
	return
}
