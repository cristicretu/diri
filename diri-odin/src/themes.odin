package diri

// One Theme type underneath everything (fluid_system.odin). The six built-ins stay hand-tuned
// presets of it (theme_build, unchanged); a custom theme is a small seed — mode, 1-3 colour
// points on the editor canvas, intensity — derived into the full token set here.
//
// Derivation works in Oklab/OKLCH: the neutral ladder keeps its lightness and glass alpha and
// takes the seed's hue and chroma; text, accent, links, syntax and the terminal palette are then
// nudged in lightness until they clear WCAG contrast against every surface they sit on (text 7:1,
// secondary and muted 4.5:1, accent 4.5:1 with its own label, status marks 3:1). It is pure,
// allocation-free and runs in tens of microseconds, so the editor re-derives on every drag frame.
//
// Persistence: ~/.diri-odin/themes.json (tmp + rename), several named themes. The selected theme
// id and the auto (follow macOS) flag also ride in prefs; the file keeps a copy so a daemon that
// predates those keys never loses the choice.

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

THEME_MAX_CUSTOM :: 8
THEME_MAX_POINTS :: 3
THEME_CANVAS_CMAX :: f32(0.24) // OKLCH chroma at the top edge of the canvas
THEME_NAME_CAP :: 40
THEME_EDITOR_INTENSITY :: f32(0.55) // where the editor's sliders start for a new theme (matches onboarding)
THEME_EDITOR_GRAIN     :: f32(0.3)
THEME_EDITOR_CLEAR     :: f32(0.3)
THEME_CLEAR_DEFAULT :: f32(0.25) // the frame alpha themes had before transparency was a control

Theme_Mode :: enum u8 {
	Auto,  // follow macOS
	Light,
	Dark,
}

// Extended tokens. Built-ins keep the literal values the drawing code used before (theme_tok
// falls back to them); derived themes fill `tok` directly.
Theme_Tok :: enum u8 {
	Selection,
	Term_Selection,
	Link,
	Kw,
	Str,
	Num,
	Typ,
	Fn,
	Tag,
}

Theme_Seed :: struct {
	mode:      Theme_Mode,
	count:     int,                       // 1..3 colour points
	pts:       [THEME_MAX_POINTS][2]f32,  // canvas: x = hue (0..1), y = 0 vivid .. 1 grey
	intensity: f32,                       // 0 = neutral glass with a coloured accent, 1 = deeply tinted
	grain:     f32,                       // 0 = none .. 1 = visible film grain on the window tint
	clear:     f32,                       // window transparency: 0 = nearly opaque .. 1 = most see-through
	harmony:   Theme_Harmony,             // how dots 2-3 relate to the first (theme_harmony.odin)
	mirror:    bool,                      // the harmony's other side (e.g. analogous at -30° not +30°)
}

Custom_Theme :: struct {
	id:       [24]u8,
	id_len:   int,
	name:     [THEME_NAME_CAP]u8,
	name_len: int,
	seed:     Theme_Seed,
	name_auto: bool, // the name follows the colours (theme_auto_name) until the user types one
}

Theme_Key :: struct {
	preset:   Theme_Preset,
	dark:     bool,
	tint:     bool,
	selected: int,
	rev:      u32,
	sys_dark:         bool,
	skin:             Skin_Id,
	skin_plugin_slot: u16,
	skin_plugin_rev:  u32,
}

Theme_Store :: struct {
	path:         string, // heap; empty = no persistence (tests, perf replay)
	items:        [THEME_MAX_CUSTOM]Custom_Theme,
	count:        int,
	selected:     int,  // index into items; -1 = a built-in preset
	builtin_auto: bool, // built-ins follow the macOS appearance
	rev:          u32,  // bumped on any change that can alter the current theme
	preview_on:   bool, // the editor is showing `preview` live
	preview:      Theme_Seed,
	cache:        [2]Theme_Slot,
	cache_at:     int,
	derive_us:    f32, // last derivation cost, microseconds
	// A space may have a theme of its own (spaces.odin). The app's own light or dark is kept beside it.
	own:          bool, // one is showing, at least in part
	app_dark:     bool,
	wrote_dark:   bool, // what theme_current last left in app.dark_mode
	app_skin:     App_Skin, // the same for its skin
	wrote_skin:   App_Skin,
	real_skin:    App_Skin, // app_skin, or what stands in for a plugin that isn't there
	pair:         [2]Theme_Pick, // the spaces it was last made of
	last:         Theme,
	last_ok:      bool,
	from:         Theme, // a change with no slide to follow fades from here
	fade:         f32,   // 1..0
}

Theme_Slot :: struct {
	ok:  bool,
	key: Theme_Key,
	th:  Theme,
}

// The theme of a space: the app's, unless `own`. A skin takes its colours along, so it is picked instead of
// a theme, and a theme picked while the app has such a skin is shown without it.
Theme_Pick :: struct {
	own:     bool,
	preset:  Theme_Preset,
	custom:  int, // index into items, -1 = `preset`
	skinned: bool, // `skin`, with the app's theme if it has no colours of its own
	skin:    Skin_Id,
	slot:    u16, // .Plugin: which
}

App_Skin :: struct {
	id:     Skin_Id,
	slot:   u16,
	plugin: [64]u8,
	n:      int,
}

g_themes := Theme_Store{selected = -1}

// ── Colour science (Oklab, sRGB, WCAG) ───────────────────────────────────────

@(private = "file")
cbrtf :: #force_inline proc(x: f32) -> f32 {
	return x < 0 ? -math.pow(-x, 1.0 / 3.0) : math.pow(x, 1.0 / 3.0)
}

srgb_to_linear :: #force_inline proc(c: f32) -> f32 {
	return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
}

linear_to_srgb :: #force_inline proc(c: f32) -> f32 {
	v := clamp(c, 0, 1)
	return v <= 0.0031308 ? 12.92 * v : 1.055 * math.pow(v, 1.0 / 2.4) - 0.055
}

oklab_from_color :: proc(c: Color) -> [3]f32 {
	r, g, b := srgb_to_linear(c[0]), srgb_to_linear(c[1]), srgb_to_linear(c[2])
	l := cbrtf(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
	m := cbrtf(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
	s := cbrtf(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
	return {
		0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
		1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
		0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
	}
}

@(private = "file")
oklab_to_linear :: #force_inline proc(L, a, b: f32) -> [3]f32 {
	l_ := L + 0.3963377774 * a + 0.2158037573 * b
	m_ := L - 0.1055613458 * a - 0.0638541728 * b
	s_ := L - 0.0894841775 * a - 1.2914855480 * b
	l, m, s := l_ * l_ * l_, m_ * m_ * m_, s_ * s_ * s_
	return {
		4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
		-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
		-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
	}
}

@(private = "file")
in_gamut :: #force_inline proc(v: [3]f32) -> bool {
	E :: 0.0005
	return v[0] >= -E && v[0] <= 1 + E && v[1] >= -E && v[1] <= 1 + E && v[2] >= -E && v[2] <= 1 + E
}

// OKLCH → sRGB colour, keeping lightness and hue and reducing chroma until it fits sRGB.
oklch_color :: proc(L_in, C_in, h_deg: f32, alpha: f32 = 1) -> Color {
	L := clamp(L_in, 0, 1)
	C := max(C_in, 0)
	hr := h_deg * (math.PI / 180.0)
	ca, sa := math.cos(hr), math.sin(hr)
	lin := oklab_to_linear(L, C * ca, C * sa)
	if !in_gamut(lin) {
		lo, hi := f32(0), C
		for _ in 0 ..< 10 {
			mid := (lo + hi) * 0.5
			if in_gamut(oklab_to_linear(L, mid * ca, mid * sa)) {
				lo = mid
			} else {
				hi = mid
			}
		}
		lin = oklab_to_linear(L, lo * ca, lo * sa)
	}
	return Color{linear_to_srgb(lin[0]), linear_to_srgb(lin[1]), linear_to_srgb(lin[2]), alpha}
}

// Hue (degrees) and chroma of an sRGB colour.
color_hue_chroma :: proc(c: Color) -> (h_deg, chroma, L: f32) {
	lab := oklab_from_color(c)
	chroma = math.sqrt(lab[1] * lab[1] + lab[2] * lab[2])
	h_deg = math.atan2(lab[2], lab[1]) * (180.0 / math.PI)
	if h_deg < 0 do h_deg += 360
	return h_deg, chroma, lab[0]
}

rel_luminance :: #force_inline proc(c: Color) -> f32 {
	return 0.2126 * srgb_to_linear(c[0]) + 0.7152 * srgb_to_linear(c[1]) + 0.0722 * srgb_to_linear(c[2])
}

contrast_ratio :: proc(a, b: Color) -> f32 {
	la, lb := rel_luminance(a), rel_luminance(b)
	if la < lb do la, lb = lb, la
	return (la + 0.05) / (lb + 0.05)
}

// `over` composited onto an opaque `base` (alpha ignored on the result).
color_over :: proc(over, base: Color) -> Color {
	a := over[3]
	return Color{base[0] + (over[0] - base[0]) * a, base[1] + (over[1] - base[1]) * a, base[2] + (over[2] - base[2]) * a, 1}
}

@(private = "file")
opaque :: #force_inline proc(c: Color) -> Color {
	return Color{c[0], c[1], c[2], 1}
}

@(private = "file")
meets :: proc(c: Color, bgs: []Color, min_ratio: f32) -> bool {
	for bg in bgs do if contrast_ratio(c, bg) < min_ratio do return false
	return true
}

// The OKLCH colour closest to lightness L0 (moving lighter when `up`) that clears `min_ratio`
// against every background. Best effort at the extreme when nothing in range passes.
contrast_fit :: proc(L0, C, h: f32, bgs: []Color, min_ratio: f32, up: bool) -> (Color, f32) {
	c0 := oklch_color(L0, C, h)
	if meets(c0, bgs, min_ratio) do return c0, L0
	lo, hi := L0, up ? f32(1) : f32(0)
	if !meets(oklch_color(hi, C, h), bgs, min_ratio) do return oklch_color(hi, C, h), hi
	for _ in 0 ..< 14 {
		mid := (lo + hi) * 0.5
		if meets(oklch_color(mid, C, h), bgs, min_ratio) {
			hi = mid
		} else {
			lo = mid
		}
	}
	return oklch_color(hi, C, h), hi
}

// ── Seeds ────────────────────────────────────────────────────────────────────

theme_point_hc :: proc(p: [2]f32) -> (h_deg, chroma: f32) {
	return clamp(p[0], 0, 1) * 360.0, (1.0 - clamp(p[1], 0, 1)) * THEME_CANVAS_CMAX
}

theme_point_from_color :: proc(c: Color) -> [2]f32 {
	h, ch, _ := color_hue_chroma(c)
	return {h / 360.0, clamp(1.0 - ch / THEME_CANVAS_CMAX, 0, 1)}
}

// What a point looks like on the canvas (and as a dot): the field colour under it.
theme_point_color :: proc(p: [2]f32) -> Color {
	h, c := theme_point_hc(p)
	return oklch_color(THEME_CANVAS_L, c, h)
}

THEME_CANVAS_L :: f32(0.72)

seed_default :: proc() -> Theme_Seed {
	return Theme_Seed{mode = .Auto, count = 1, pts = {{0.70, 0.35}, {0.85, 0.5}, {0.15, 0.4}}, intensity = THEME_EDITOR_INTENSITY, grain = THEME_EDITOR_GRAIN, clear = THEME_EDITOR_CLEAR}
}

seed_sanitize :: proc(s: ^Theme_Seed) {
	s.count = clamp(s.count, 1, THEME_MAX_POINTS)
	for i in 0 ..< THEME_MAX_POINTS {
		s.pts[i][0] = clamp(s.pts[i][0], 0, 1)
		s.pts[i][1] = clamp(s.pts[i][1], 0, 1)
	}
	s.intensity = clamp(s.intensity, 0, 1)
	s.grain = clamp(s.grain, 0, 1)
	s.clear = clamp(s.clear, 0, 1)
	if int(s.mode) > int(Theme_Mode.Dark) do s.mode = .Auto
	if int(s.harmony) > int(Theme_Harmony.Triadic) do s.harmony = .Free
}

// Editor presets: the six built-ins (their accent over their own surface hue) first, then a few
// starting points of our own. The built-ins themselves stay hand-tuned; these are seeds that
// lead somewhere near them.
Theme_Preset_Seed :: struct {
	name:      string,
	accent:    u32,
	surface:   u32, // tinted surface (second point); 0 = same as accent
	intensity: f32,
}

THEME_PRESET_SEEDS := [?]Theme_Preset_Seed{
	{"Neutral", 0x8E8E93, 0, 0.0},
	{"Rosé Pine", 0xEBBCBA, 0x26233A, 0.65},
	{"Catppuccin", 0xB4BEFE, 0x313244, 0.6},
	{"Tokyo Night", 0x7AA2F7, 0x24283B, 0.6},
	{"Nord", 0x88C0D0, 0x3B4252, 0.55},
	{"Gruvbox", 0xD79921, 0x3C3836, 0.6},
	{"Moss", 0x7FA36B, 0, 0.55},
	{"Ember", 0xE0703A, 0x6B4A3A, 0.5},
	{"Tide", 0x2BA6A0, 0x2F5D7C, 0.6},
	{"Orchid", 0xC77DD8, 0x5A4C8C, 0.6},
	{"Sand", 0xC8A56A, 0, 0.35},
	{"Ink", 0x4F6BED, 0, 0.25},
}

theme_preset_seed :: proc(i: int, mode: Theme_Mode) -> Theme_Seed {
	p := THEME_PRESET_SEEDS[clamp(i, 0, len(THEME_PRESET_SEEDS) - 1)]
	// A new theme opens with every slider visibly in play; at 0 the wave and grain tracks read as empty.
	s := Theme_Seed{mode = mode, count = 1, intensity = max(p.intensity, THEME_EDITOR_INTENSITY), grain = THEME_EDITOR_GRAIN, clear = THEME_EDITOR_CLEAR}
	s.pts[0] = theme_point_from_color(rgba_hex(p.accent))
	if p.surface != 0 {
		s.count = 2
		s.pts[1] = theme_point_from_color(rgba_hex(p.surface))
		// Near-grey surfaces keep their hue but read as a soft tint on the canvas.
		s.pts[1][1] = min(s.pts[1][1], 0.8)
	}
	defaults := seed_default()
	for k in s.count ..< THEME_MAX_POINTS do s.pts[k] = defaults.pts[k]
	return s
}

// ── Derivation ───────────────────────────────────────────────────────────────

@(private = "file")
hue_dist :: proc(a, b: f32) -> f32 {
	d := abs(math.mod(a - b + 540.0, 360.0) - 180.0)
	return d
}

theme_derive :: proc(seed_in: Theme_Seed, dark: bool) -> Theme {
	seed := seed_in
	seed_sanitize(&seed)
	th := dark ? theme_dark() : theme_light()
	th.custom = true
	it := seed.intensity

	h1, c1 := theme_point_hc(seed.pts[0])
	h2, c2 := h1, c1
	if seed.count >= 2 do h2, c2 = theme_point_hc(seed.pts[1])

	// Surfaces: neutral ladder lightness + glass alpha, seed hue and chroma. The frame/sidebar
	// (level 0) takes the second point so two colours read as two places.
	for i in 0 ..< 8 {
		base := th.surfaces[i]
		_, _, L := color_hue_chroma(base)
		hh, cc := h1, c1
		if i == 0 do hh, cc = h2, c2
		cc = min(cc, 0.20)
		presence := min(f32(1), cc / 0.10)
		tint_c := cc * it * (dark ? 0.30 : 0.24)
		L += (dark ? 0.035 : -0.05) * it * presence
		th.surfaces[i] = oklch_color(L, tint_c, hh, base[3])
	}
	// Transparency: only the frame/sidebar (the window background) opens up to the desktop. The
	// sheet over it gains opacity to match, so content keeps the see-through it always had.
	a0 := theme_frame_alpha(seed.clear)
	th.surfaces[0][3] = a0
	sheet_a := th.surfaces[1][3]
	keep := (1 - sheet_a) * (1 - theme_frame_alpha(THEME_CLEAR_DEFAULT)) // light leaking through the sheet today
	th.surfaces[1][3] = clamp(1 - keep / max(1 - a0, 0.001), sheet_a, 1)
	th.grain = seed.grain
	surf: [8]Color
	for i in 0 ..< 8 do surf[i] = opaque(th.surfaces[i])

	// Accent: the first point at full chroma, as light/dark as its label needs.
	ca := min(c1, 0.22)
	acc: Color
	acc_L: f32
	if dark {
		fg := surf[0]
		th.primary_fg = fg
		fgs := [1]Color{fg}
		acc, acc_L = contrast_fit(0.80, ca, h1, fgs[:], 4.5, true)
		acc, acc_L = contrast_fit(acc_L, ca, h1, surf[:3], 3.0, true)
	} else {
		th.primary_fg = rgba_hex(0xFFFFFF)
		fgs := [1]Color{th.primary_fg}
		acc, acc_L = contrast_fit(0.54, ca, h1, fgs[:], 4.5, false)
		acc, acc_L = contrast_fit(acc_L, ca, h1, surf[:3], 3.0, false)
	}
	th.primary_bg = acc
	th.active_fill = Color{acc[0], acc[1], acc[2], dark ? 0.16 : 0.12}
	th.focus_ring = Color{acc[0], acc[1], acc[2], dark ? 0.45 : 0.38}

	// Text backgrounds: every surface plus a selected row on the sidebar and the sheet.
	bgs: [10]Color
	for i in 0 ..< 8 do bgs[i] = surf[i]
	bgs[8] = color_over(th.active_fill, surf[0])
	bgs[9] = color_over(th.active_fill, surf[1])
	ink_c := min(c1, 0.2) * 0.07 * it
	if dark {
		th.text, _ = contrast_fit(0.955, ink_c, h1, bgs[:], 7.0, true)
		th.text_secondary, _ = contrast_fit(0.82, ink_c, h1, bgs[:], 4.5, true)
		th.text_muted, _ = contrast_fit(0.70, ink_c, h1, bgs[:], 4.5, true)
	} else {
		th.text, _ = contrast_fit(0.24, ink_c, h1, bgs[:], 7.0, false)
		th.text_secondary, _ = contrast_fit(0.42, ink_c, h1, bgs[:], 4.5, false)
		th.text_muted, _ = contrast_fit(0.52, ink_c, h1, bgs[:], 4.5, false)
	}
	txt := th.text
	th.border = Color{txt[0], txt[1], txt[2], dark ? 0.09 : 0.085}
	th.border_strong = Color{txt[0], txt[1], txt[2], dark ? 0.17 : 0.16}
	th.hover_fill = Color{txt[0], txt[1], txt[2], dark ? 0.06 : 0.055}
	th.pressed_fill = Color{txt[0], txt[1], txt[2], dark ? 0.15 : 0.13}
	th.tooltip_bg = Color{surf[3][0], surf[3][1], surf[3][2], 0.97}
	th.tooltip_fg = txt

	// Status marks keep their meaning (green running, amber waiting), 3:1 against the chrome.
	marks := surf[:3]
	th.status_active, _ = contrast_fit(dark ? 0.78 : 0.56, 0.16, 150, marks, 3.0, dark)
	th.status_waiting, _ = contrast_fit(dark ? 0.83 : 0.66, 0.15, 75, marks, 3.0, dark)
	th.status_ready = th.text_muted

	// Links, selection, syntax: readable on the sheet and on code blocks.
	code_bgs := [2]Color{surf[1], surf[2]}
	th.tok[.Selection] = Color{acc[0], acc[1], acc[2], dark ? 0.30 : 0.22}
	th.tok[.Term_Selection] = Color{acc[0], acc[1], acc[2], dark ? 0.34 : 0.24}
	th.tok[.Link], _ = contrast_fit(acc_L, max(ca, 0.10), h1, code_bgs[:], 4.5, dark)
	hk := h1 + 60
	if seed.count >= 3 {
		hk, _ = theme_point_hc(seed.pts[2])
	} else if seed.count == 2 {
		hk = h2
	}
	if hue_dist(hk, h1) < 40 do hk = h1 + 120
	syn_c: f32 = dark ? 0.13 : 0.15
	syn_l: f32 = dark ? 0.80 : 0.50
	syn_hues := [Theme_Tok]f32{
		.Selection = 0, .Term_Selection = 0, .Link = 0,
		.Kw = hk, .Str = 145, .Num = 55, .Typ = h1, .Fn = 90, .Tag = 25,
	}
	for t in Theme_Tok.Kw ..= Theme_Tok.Tag {
		th.tok[t], _ = contrast_fit(syn_l, syn_c, math.mod(syn_hues[t] + 360, 360), code_bgs[:], 4.5, dark)
	}

	// Terminal: standard ANSI hues (so `red` stays red), tinted greys, 4.5:1 on the pane.
	term_bg := [1]Color{surf[1]}
	ansi_h := [6]f32{27, 145, 100, 260, 330, 200}
	gc := min(c1, 0.2) * 0.08 * it
	if dark {
		th.term_ansi[0] = term_rgb_pack(oklch_color(0.32, gc, h1))
		th.term_ansi[7] = term_rgb_pack(oklch_color(0.88, gc, h1))
		g8, _ := contrast_fit(0.58, gc, h1, term_bg[:], 3.0, true)
		th.term_ansi[8] = term_rgb_pack(g8)
		th.term_ansi[15] = term_rgb_pack(oklch_color(0.98, gc * 0.5, h1))
	} else {
		th.term_ansi[0] = term_rgb_pack(oklch_color(0.26, gc, h1))
		g7, _ := contrast_fit(0.44, gc, h1, term_bg[:], 4.5, false)
		th.term_ansi[7] = term_rgb_pack(g7)
		g8, _ := contrast_fit(0.55, gc, h1, term_bg[:], 3.0, false)
		th.term_ansi[8] = term_rgb_pack(g8)
		th.term_ansi[15] = term_rgb_pack(oklch_color(0.20, gc, h1))
	}
	for k in 0 ..< 6 {
		n, _ := contrast_fit(dark ? 0.72 : 0.50, 0.15, ansi_h[k], term_bg[:], 4.5, dark)
		b, _ := contrast_fit(dark ? 0.80 : 0.58, 0.15, ansi_h[k], term_bg[:], 4.5, dark)
		th.term_ansi[1 + k] = term_rgb_pack(n)
		th.term_ansi[9 + k] = term_rgb_pack(b)
	}
	return th
}

theme_frame_alpha :: proc(clear: f32) -> f32 {
	return 0.97 - 0.57 * clamp(clear, 0, 1)
}

term_rgb_pack :: proc(c: Color) -> u32 {
	r := u32(clamp(c[0], 0, 1) * 255.0 + 0.5)
	g := u32(clamp(c[1], 0, 1) * 255.0 + 0.5)
	b := u32(clamp(c[2], 0, 1) * 255.0 + 0.5)
	return (r << 16) | (g << 8) | b
}

// The values the drawing code hard-coded before themes grew these tokens (built-ins keep them).
theme_tok_default :: proc(t: Theme_Tok, dark: bool) -> Color {
	switch t {
	case .Selection:      return dark ? Color{0.28, 0.56, 0.98, 0.34} : Color{0.20, 0.50, 0.96, 0.24}
	case .Term_Selection: return dark ? Color{0.28, 0.42, 0.62, 0.38} : Color{0.18, 0.45, 0.82, 0.24}
	case .Link:           return dark ? Color{0.46, 0.72, 0.99, 1.0} : Color{0.12, 0.44, 0.86, 1.0}
	case .Kw:             return dark ? Color{0.78, 0.57, 0.96, 1.0} : Color{0.53, 0.22, 0.74, 1.0}
	case .Str:            return dark ? Color{0.56, 0.84, 0.62, 1.0} : Color{0.11, 0.50, 0.25, 1.0}
	case .Num:            return dark ? Color{0.93, 0.72, 0.45, 1.0} : Color{0.72, 0.36, 0.08, 1.0}
	case .Typ:            return dark ? Color{0.52, 0.78, 0.97, 1.0} : Color{0.10, 0.42, 0.72, 1.0}
	case .Fn:             return dark ? Color{0.95, 0.83, 0.55, 1.0} : Color{0.55, 0.36, 0.02, 1.0}
	case .Tag:            return dark ? Color{0.96, 0.55, 0.55, 1.0} : Color{0.72, 0.16, 0.16, 1.0}
	}
	return {}
}

// Words that were just written, before they dry to the text's colour (turn_pages.odin): the theme's link
// colour, which every skin and plugin has. One that can hardly be told from
// the text is made brighter, and one too pale for a page a little darker.
theme_fresh :: proc(th: ^Theme) -> Color {
	if th.fresh[3] > 0 && (!th.custom || th.mixed) do return th.fresh
	link := theme_tok(th, .Link)
	h, c, l := color_hue_chroma(link)
	_, _, tl := color_hue_chroma(th.text)
	if skin_on_panel(th) do return link
	page := [1]Color{opaque(surface_color(th, 2))}
	told := abs(l - tl) > 0.18 || c > 0.12
	if told && contrast_ratio(link, page[0]) >= 4.5 do return link
	out, _ := contrast_fit(told ? l : th.dark ? 0.74 : 0.48, told ? c : 0.15, h, page[:], 4.5, th.dark)
	return out
}

theme_tok :: #force_inline proc(th: ^Theme, t: Theme_Tok) -> Color {
	if th.custom do return th.tok[t]
	return theme_tok_default(t, th.dark)
}

// Terminal ANSI 0-15 override read by term_ansi256_rgb (terminal_emu.odin). Off for built-ins.
g_term_ansi: [16]u32
g_term_ansi_on: bool

// ── Current theme ────────────────────────────────────────────────────────────

// The custom theme that shows, -1 = a built-in one.
themes_showing :: proc() -> int {
	if p := spaces_theme_open(); p.own && !p.skinned do return p.custom
	return g_themes.selected >= 0 && g_themes.selected < g_themes.count ? g_themes.selected : -1
}

themes_showing_preset :: proc(app: ^App_State) -> Theme_Preset {
	if p := spaces_theme_open(); p.own && !p.skinned do return p.preset
	return app.theme_preset
}

theme_selected_seed :: proc() -> (Theme_Seed, bool) {
	if g_themes.preview_on do return g_themes.preview, true
	if i := themes_showing(); i >= 0 do return g_themes.items[i].seed, true
	return {}, false
}

// The theme whose mode is what shows: a custom one carries its own, a space's built-in one goes with the app's.
@(private = "file")
themes_mode_of :: proc() -> int {
	if i := themes_showing(); i >= 0 do return i
	return g_themes.selected >= 0 && g_themes.selected < g_themes.count ? g_themes.selected : -1
}

// The mode the active theme asks for.
theme_active_mode :: proc(app: ^App_State) -> Theme_Mode {
	if g_themes.preview_on do return g_themes.preview.mode
	return theme_pick_mode(app, spaces_theme_open())
}

@(private = "file")
theme_pick_mode :: proc(app: ^App_State, p: Theme_Pick) -> Theme_Mode {
	if p.own && !p.skinned && p.custom >= 0 do return g_themes.items[p.custom].seed.mode
	if g_themes.selected >= 0 && g_themes.selected < g_themes.count do return g_themes.items[g_themes.selected].seed.mode
	if g_themes.builtin_auto do return .Auto
	return themes_app_dark(app) ? .Dark : .Light
}

// Light or dark as the app itself is set, whatever a space shows: what is saved.
themes_app_dark :: proc(app: ^App_State) -> bool {
	return g_themes.own && app.dark_mode == g_themes.wrote_dark ? g_themes.app_dark : app.dark_mode
}

// The skin the app itself is set to, whatever a space shows: what is saved.
themes_app_skin :: proc(app: ^App_State) -> App_Skin {
	now := app_skin_now(app)
	return g_themes.own && now == g_themes.wrote_skin ? g_themes.app_skin : now
}

@(private = "file")
app_skin_now :: proc(app: ^App_State) -> (s: App_Skin) {
	s.id = app.skin
	if app.skin != .Plugin do return
	s.slot, s.n = app.skin_plugin_slot, app.skin_plugin_len
	copy(s.plugin[:], app.skin_plugin_buf[:s.n])
	return
}

@(private = "file")
app_skin_put :: proc(app: ^App_State, s: App_Skin) {
	s := s
	app.skin, app.skin_plugin_slot, app.skin_plugin_len = s.id, s.slot, s.n
	copy(app.skin_plugin_buf[:], s.plugin[:s.n])
}

// What app.dark_mode and app.skin say now is the app's own (prefs just came in), not what a space shows.
themes_app_is :: proc() {
	g_themes.own = false
}

themes_skin_spec :: proc(id: Skin_Id, slot: u16) -> Skin_Spec {
	if id == .Plugin {
		e := skin_plugin_at(slot)
		return e != nil ? e.spec : skin_spec(.Default)
	}
	return skin_spec(id)
}

// The skin `p` is shown with.
@(private = "file")
theme_pick_skin :: proc(p: Theme_Pick) -> App_Skin {
	if p.skinned {
		s := App_Skin{id = p.skin, slot = p.slot}
		if p.skin == .Plugin do if e := skin_plugin_at(p.slot); e != nil do s.n = copy(s.plugin[:], e.plugin_id)
		return s
	}
	s := g_themes.real_skin
	if p.own && themes_skin_spec(s.id, s.slot).owns_palette do return {}
	return s
}

themes_same_skin :: proc(a, b: Theme_Pick) -> bool {
	return theme_pick_skin(a) == theme_pick_skin(b)
}

// The app's theme this frame. Cached: re-derived only when something it depends on changes.
theme_current :: proc(app: ^App_State) -> Theme {
	g_themes.app_dark = themes_app_dark(app)
	when !ODIN_TEST {
		skin_plugins_sync()
	}
	skin_apply_env_once(app)
	shown := app_skin_now(app)
	if mine := themes_app_skin(app); mine != shown do app_skin_put(app, mine)
	skin := app.skin
	slot := app.skin_plugin_slot
	if skin == .Plugin {
		pid := string(app.skin_plugin_buf[:app.skin_plugin_len])
		if found_slot, ok := skin_plugin_find(pid); ok {
			slot = found_slot
			app.skin_plugin_slot = found_slot
		} else if migrated, ok_m := skin_parse_name(pid); ok_m && migrated != .Default {
			// Retired built-in skin plugin (e.g. windows-95-classic) upgraded to a first-class built-in skin.
			skin = migrated
			app.skin = migrated
			app.skin_plugin_len = 0
			slot = 0
			app.skin_plugin_slot = 0
		} else {
			// Installed skin plugin was disabled or removed: fall back cleanly to Default.
			skin = .Default
			slot = 0
			app.skin_plugin_slot = 0
		}
	} else {
		slot = 0
		app.skin_plugin_slot = 0
	}
	st := &g_themes
	st.app_skin = app_skin_now(app)
	st.real_skin = skin == app.skin ? st.app_skin : App_Skin{id = skin, slot = slot}
	a, b, t := spaces_themes()
	as, bs := theme_pick_skin(a), theme_pick_skin(b)
	if as != bs do b, bs, t = a, as, 1 // two skins are never mixed: spaces_pane.odin fades the window from one to the other
	if bs.id != skin || bs.slot != slot do app_skin_put(app, bs)
	skin, slot = bs.id, bs.slot
	active_sp := themes_skin_spec(skin, slot)
	skin_sync_platform(active_sp)
	if st.preview_on {
		th := theme_make(app, {custom = -2}, st.preview.mode, skin, slot, active_sp)
		st.fade, st.last, st.last_ok, st.own = 0, th, true, true
		return theme_use(app, th)
	}
	th := theme_make(app, b, theme_pick_mode(app, b), skin, slot, active_sp)
	if a != b && t < 1 do th = theme_mix(theme_make(app, a, theme_pick_mode(app, a), skin, slot, active_sp), th, t)
	pair := [2]Theme_Pick{a, b}
	if pair != st.pair {
		// The fingers and the slide carry one theme into the next. Anything else that changes a space's
		// theme (a pick, the keys with the sidebar away, a third space halfway there) fades.
		// From one skin to another it does not: the shapes change at once, and so do their colours.
		if st.last_ok && shown == app_skin_now(app) && theme_apart(st.last, th) > (spaces_moving() ? 0.1 : 0.004) do st.from, st.fade = st.last, 1
		if shown != app_skin_now(app) do st.fade = 0
		st.pair = pair
	}
	if st.fade > 0 do th = theme_mix(st.from, th, 1 - st.fade)
	st.last, st.last_ok, st.own = th, true, a.own || b.own || st.fade > 0 // until the last of it is gone
	return theme_use(app, th)
}

// Everything else that reads dark_mode (new terminals, onboarding) sees what shows. A terminal's own
// colours are written into its lines, so they are always one theme's, never a mix.
@(private = "file")
theme_use :: proc(app: ^App_State, th: Theme) -> Theme {
	app.dark_mode, g_themes.wrote_dark = th.dark, th.dark
	g_themes.wrote_skin = app_skin_now(app)
	g_term_ansi_on = th.custom && (!th.mixed || th.term_own)
	if g_term_ansi_on do g_term_ansi = th.term_ansi
	return th
}

THEME_FADE :: f32(0.22)

// Once a frame, after theme_current. True while a change is still fading in.
themes_fade_step :: proc(dt: f32) -> bool {
	if g_themes.fade <= 0 do return false
	g_themes.fade = max(0, g_themes.fade - dt / THEME_FADE)
	return true
}

@(private = "file")
theme_make :: proc(app: ^App_State, p: Theme_Pick, mode: Theme_Mode, skin: Skin_Id, slot: u16, active_sp: Skin_Spec) -> Theme {
	st := &g_themes
	own := p.own && !p.skinned
	custom := own || p.custom == -2 ? p.custom : st.selected
	key := Theme_Key{
		preset           = own ? p.preset : app.theme_preset,
		tint             = own || app.tint_surfaces, // picked for a space to tell it by: always the whole window
		selected         = custom,
		rev              = st.rev,
		skin             = skin,
		skin_plugin_slot = slot,
		skin_plugin_rev  = g_skin_plugins.rev,
	}
	switch mode {
	case .Auto:  key.sys_dark = diri_os_system_is_dark(); key.dark = key.sys_dark
	case .Light: key.dark = false
	case .Dark:  key.dark = true
	}
	if skin != .Default && skin != .Plugin && active_sp.owns_palette {
		key.dark = active_sp.dark
	} else if skin == .Plugin && slot > 0 {
		if e := skin_plugin_at(slot); e != nil && e.spec.owns_palette do key.dark = e.palette.dark
	}
	for &c in st.cache do if c.ok && c.key == key do return c.th

	t0 := time.tick_now()
	th: Theme
	if custom == -2 {
		th = theme_derive(st.preview, key.dark)
	} else if custom >= 0 && custom < st.count {
		th = theme_derive(st.items[custom].seed, key.dark)
	} else {
		th = theme_build(key.preset, key.dark, key.tint)
	}
	if skin == .Plugin && slot > 0 {
		skin_plugin_apply_theme(&th, slot)
	} else if skin != .Default {
		skin_apply_theme(&th, skin)
	}
	st.derive_us = f32(time.duration_microseconds(time.tick_since(t0)))
	st.cache[st.cache_at] = {true, key, th}
	st.cache_at = (st.cache_at + 1) % len(st.cache)
	return th
}

// Between two themes. From light to dark the page goes evenly and what is written on it turns over in the
// middle: mixed alike, both would be the same grey there and nothing could be read.
theme_mix :: proc(a, b: Theme, t: f32) -> Theme {
	a, b := a, b
	if t <= 0 do return a
	if t >= 1 do return b
	out := t < 0.5 ? a : b
	k := t
	if a.dark != b.dark {
		k = clamp((t - 0.42) / 0.16, 0, 1)
		k = k * k * (3 - 2 * k)
	}
	mix :: proc(x, y: Color, t: f32) -> Color {return mix_rgb(x, y, t, x[3] + (y[3] - x[3]) * t)}
	for &c, i in out.surfaces do c = mix(a.surfaces[i], b.surfaces[i], t)
	out.tooltip_bg = mix(a.tooltip_bg, b.tooltip_bg, t)
	out.backdrop = mix(a.backdrop, b.backdrop, t)
	out.grain = a.grain + (b.grain - a.grain) * t
	ia, ib, io := theme_inks(&a), theme_inks(&b), theme_inks(&out)
	for c, i in io do c^ = mix(ia[i]^, ib[i]^, k)
	out.fresh = mix(theme_fresh(&a), theme_fresh(&b), k)
	for &c, tok in out.tok do c = mix(theme_tok(&a, tok), theme_tok(&b, tok), k)
	near := t < 0.5 ? &a : &b
	out.term_own = near.mixed ? near.term_own : near.custom
	out.mixed, out.custom = true, true // its tokens are its own
	return out
}

THEME_INKS :: 16

// What is written and drawn on the surfaces.
theme_inks :: proc(th: ^Theme) -> [THEME_INKS]^Color {
	return {
		&th.text, &th.text_secondary, &th.text_muted, &th.border, &th.border_strong, &th.hover_fill, &th.active_fill, &th.pressed_fill,
		&th.primary_bg, &th.primary_fg, &th.focus_ring, &th.tooltip_fg, &th.status_active, &th.status_waiting, &th.status_ready, &th.fresh,
	}
}

@(private = "file")
theme_apart :: proc(a, b: Theme) -> (d: f32) {
	a, b := a, b
	for c, i in a.surfaces do for k in 0 ..< 4 do d = max(d, abs(c[k] - b.surfaces[i][k]))
	ia, ib := theme_inks(&a), theme_inks(&b)
	for c, i in ia[:15] do for k in 0 ..< 4 do d = max(d, abs(c[k] - ib[i][k]))
	return
}

themes_bump :: proc() {
	g_themes.rev += 1
}

// ⌘⇧L. Custom themes flip their own mode; auto built-ins drop auto. False = default toggle.
themes_toggle_mode :: proc(app: ^App_State) -> bool {
	if i := themes_mode_of(); i >= 0 && !g_themes.preview_on {
		s := &g_themes.items[i].seed
		s.mode = app.dark_mode ? .Light : .Dark
		themes_bump()
		themes_save()
		return true
	}
	if g_themes.builtin_auto {
		g_themes.builtin_auto = false
		app.dark_mode = !app.dark_mode
		themes_bump()
		themes_save()
		persist_prefs_to_daemon(app)
		return true
	}
	return false
}

// Settings › Appearance › Mode: 0 Light, 1 Dark, 2 Auto. Edits the active theme's mode.
themes_mode_index :: proc(app: ^App_State) -> int {
	switch theme_active_mode(app) {
	case .Light: return 0
	case .Dark:  return 1
	case .Auto:  return 2
	}
	return 1
}

themes_set_mode_index :: proc(app: ^App_State, idx: int) {
	m := idx == 2 ? Theme_Mode.Auto : (idx == 1 ? Theme_Mode.Dark : Theme_Mode.Light)
	if i := themes_mode_of(); i >= 0 {
		g_themes.items[i].seed.mode = m
	} else {
		g_themes.builtin_auto = m == .Auto
		if m != .Auto do app.dark_mode = m == .Dark
	}
	themes_bump()
	themes_save()
}

// Picks what shows: the open space's theme if it has one of its own, else the app's.
themes_select_builtin :: proc(app: ^App_State, p: Theme_Preset) {
	if spaces_theme_pick({own = true, preset = p, custom = -1}) do return
	// A custom theme's mode carries over so switching never flips light/dark under you.
	if g_themes.selected >= 0 && g_themes.selected < g_themes.count {
		g_themes.builtin_auto = g_themes.items[g_themes.selected].seed.mode == .Auto
	}
	g_themes.selected = -1
	app.theme_preset = p
	themes_bump()
	themes_save()
	persist_prefs_to_daemon(app)
}

themes_select_custom :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= g_themes.count do return
	if spaces_theme_pick({own = true, custom = idx}) do return
	g_themes.selected = idx
	themes_bump()
	themes_save()
	persist_prefs_to_daemon(app)
}

themes_selected_id :: proc() -> string {
	if g_themes.selected < 0 || g_themes.selected >= g_themes.count do return ""
	it := &g_themes.items[g_themes.selected]
	return string(it.id[:it.id_len])
}

custom_theme_name :: proc(ct: ^Custom_Theme) -> string {
	return string(ct.name[:ct.name_len])
}

custom_theme_set_name :: proc(ct: ^Custom_Theme, name: string) {
	n := strings.trim_space(name)
	k := min(len(n), THEME_NAME_CAP)
	for k > 0 && k < len(n) && (n[k] & 0xC0) == 0x80 do k -= 1 // whole runes only
	copy(ct.name[:], n[:k])
	ct.name_len = k
}

themes_find :: proc(id: string) -> int {
	if len(id) == 0 do return -1
	for i in 0 ..< g_themes.count {
		it := &g_themes.items[i]
		if string(it.id[:it.id_len]) == id do return i
	}
	return -1
}

// First "Theme N" not already taken.
themes_next_name :: proc(st: ^Theme_Store, buf: []u8) -> string {
	for n in 1 ..= THEME_MAX_CUSTOM + 1 {
		s := fmt.bprintf(buf, "Theme %d", n)
		taken := false
		for i in 0 ..< st.count {
			if custom_theme_name(&st.items[i]) == s {
				taken = true
				break
			}
		}
		if !taken do return s
	}
	return fmt.bprintf(buf, "Theme")
}

// Adds a theme (or overwrites `idx`). Returns its index, -1 when full.
themes_upsert :: proc(st: ^Theme_Store, idx: int, name: string, seed: Theme_Seed, name_auto := false) -> int {
	i := idx
	if i < 0 || i >= st.count {
		if st.count >= THEME_MAX_CUSTOM do return -1
		i = st.count
		st.count += 1
		ct := &st.items[i]
		ct^ = {}
		id := fmt.bprintf(ct.id[:], "t%x", u64(time.time_to_unix_nano(time.now())))
		ct.id_len = len(id)
	}
	ct := &st.items[i]
	custom_theme_set_name(ct, name)
	ct.name_auto = name_auto
	ct.seed = seed
	seed_sanitize(&ct.seed)
	st.rev += 1
	return i
}

themes_delete :: proc(st: ^Theme_Store, idx: int) {
	if idx < 0 || idx >= st.count do return
	for k in idx ..< st.count - 1 do st.items[k] = st.items[k + 1]
	st.count -= 1
	if st.selected == idx {
		st.selected = -1
	} else if st.selected > idx {
		st.selected -= 1
	}
	st.rev += 1
}

// ── Persistence ──────────────────────────────────────────────────────────────

themes_default_path :: proc() -> string {
	return fmt.aprintf("%s/themes.json", diri_ensure_data_dir())
}

@(private = "file")
mode_name :: proc(m: Theme_Mode) -> string {
	switch m {
	case .Auto:  return "auto"
	case .Light: return "light"
	case .Dark:  return "dark"
	}
	return "auto"
}

@(private = "file")
HARMONY_KEYS := [Theme_Harmony]string{.Free = "free", .Analogous = "analogous", .Complementary = "complementary", .Split = "split", .Triadic = "triadic"}

themes_write_json :: proc(sb: ^strings.Builder, st: ^Theme_Store) {
	strings.write_string(sb, `{"version":1,"selected":`)
	sel := ""
	if st.selected >= 0 && st.selected < st.count do sel = string(st.items[st.selected].id[:st.items[st.selected].id_len])
	json_write_str(sb, sel)
	fmt.sbprintf(sb, `,"auto":%s,"themes":[`, st.builtin_auto ? "true" : "false")
	for i in 0 ..< st.count {
		ct := &st.items[i]
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"id":`)
		json_write_str(sb, string(ct.id[:ct.id_len]))
		strings.write_string(sb, `,"name":`)
		json_write_str(sb, custom_theme_name(ct))
		fmt.sbprintf(sb, `,"auto_name":%s,"mode":"%s","intensity":%.3f,"grain":%.3f,"transparency":%.3f,"harmony":"%s","mirror":%s,"points":[`,
			ct.name_auto ? "true" : "false", mode_name(ct.seed.mode), ct.seed.intensity, ct.seed.grain, ct.seed.clear,
			HARMONY_KEYS[ct.seed.harmony], ct.seed.mirror ? "true" : "false")
		for k in 0 ..< ct.seed.count {
			if k > 0 do strings.write_byte(sb, ',')
			fmt.sbprintf(sb, "[%.4f,%.4f]", ct.seed.pts[k][0], ct.seed.pts[k][1])
		}
		strings.write_string(sb, "]}")
	}
	strings.write_string(sb, "]}\n")
}

// Parses themes.json into `st` (items, selected, auto). False when the text is not a theme file.
themes_parse :: proc(data: []u8, st: ^Theme_Store) -> bool {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return false
	root, ok := val.(json.Object)
	if !ok do return false
	st.count = 0
	st.selected = -1
	st.builtin_auto = json_obj_bool(root, "auto", false)
	if arr, is_arr := root["themes"].(json.Array); is_arr {
		for v in arr {
			if st.count >= THEME_MAX_CUSTOM do break
			obj, is_obj := v.(json.Object)
			if !is_obj do continue
			id := json_obj_str(obj, "id", "")
			if len(id) == 0 || len(id) > 24 do continue
			ct := &st.items[st.count]
			ct^ = {}
			ct.id_len = copy(ct.id[:], id)
			custom_theme_set_name(ct, json_obj_str(obj, "name", ""))
			switch json_obj_str(obj, "mode", "auto") {
			case "light": ct.seed.mode = .Light
			case "dark":  ct.seed.mode = .Dark
			case:         ct.seed.mode = .Auto
			}
			ct.seed.intensity = json_obj_f32(obj, "intensity", 0.5)
			ct.seed.grain = json_obj_f32(obj, "grain", 0)
			ct.seed.clear = json_obj_f32(obj, "transparency", THEME_CLEAR_DEFAULT)
			hk := json_obj_str(obj, "harmony", "free")
			for h in Theme_Harmony do if HARMONY_KEYS[h] == hk do ct.seed.harmony = h
			ct.seed.mirror = json_obj_bool(obj, "mirror", false)
			defaults := seed_default()
			ct.seed.pts = defaults.pts
			if pts, has := obj["points"].(json.Array); has {
				for pv in pts {
					if ct.seed.count >= THEME_MAX_POINTS do break
					pa, is_pa := pv.(json.Array)
					if !is_pa || len(pa) < 2 do continue
					x, xok := pa[0].(json.Float)
					y, yok := pa[1].(json.Float)
					if !xok || !yok do continue
					ct.seed.pts[ct.seed.count] = {f32(x), f32(y)}
					ct.seed.count += 1
				}
			}
			if ct.seed.count == 0 do continue
			seed_sanitize(&ct.seed)
			// Files from before generated names: "Theme 3" and empty names follow the colours now.
			ct.name_auto = json_obj_bool(obj, "auto_name", theme_name_is_placeholder(custom_theme_name(ct)))
			if ct.name_auto {
				nb: [48]u8
				custom_theme_set_name(ct, theme_auto_name(ct.seed, nb[:]))
			}
			st.count += 1
		}
	}
	sel := json_obj_str(root, "selected", "")
	for i in 0 ..< st.count {
		if len(sel) > 0 && string(st.items[i].id[:st.items[i].id_len]) == sel do st.selected = i
	}
	return true
}

themes_store_init :: proc(path: string) {
	g_themes.path = path
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err == nil do _ = themes_parse(data, &g_themes)
	themes_bump()
}

themes_save :: proc() {
	themes_save_store(&g_themes)
}

themes_save_store :: proc(st: ^Theme_Store) {
	if len(st.path) == 0 do return
	sb := strings.builder_make(0, 1024, context.temp_allocator)
	themes_write_json(&sb, st)
	cpath := strings.clone_to_cstring(st.path, context.temp_allocator)
	b := sb.buf[:]
	_ = diri_atomic_write_file(cpath, raw_data(b), i32(len(b)))
}

// Boot: prefs (daemon) carry the selection; the file's copy covers daemons without those keys.
themes_apply_prefs :: proc(app: ^App_State, p: ^Store_Prefs) {
	if p.theme_auto do g_themes.builtin_auto = true
	if i := themes_find(p.theme_id); i >= 0 do g_themes.selected = i
	themes_bump()
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
check_theme_contrast :: proc(t: ^testing.T, th: ^Theme, label: string) -> bool {
	ok := true
	for i in 0 ..< 8 {
		s := opaque(th.surfaces[i])
		if contrast_ratio(th.text, s) < 7.0 do ok = false
		if contrast_ratio(th.text_secondary, s) < 4.5 do ok = false
		if contrast_ratio(th.text_muted, s) < 4.5 do ok = false
	}
	if contrast_ratio(th.primary_fg, th.primary_bg) < 4.5 do ok = false
	for k in Theme_Tok.Link ..= Theme_Tok.Tag {
		if contrast_ratio(th.tok[k], opaque(th.surfaces[1])) < 4.5 do ok = false
		if contrast_ratio(th.tok[k], opaque(th.surfaces[2])) < 4.5 do ok = false
	}
	for k in 1 ..= 6 {
		c := rgba_hex(th.term_ansi[k])
		if contrast_ratio(c, opaque(th.surfaces[1])) < 4.45 do ok = false // 8-bit rounding
	}
	if !ok do testing.expectf(t, false, "contrast fails for %s", label)
	return ok
}

@(test)
test_theme_derive_contrast_random_seeds :: proc(t: ^testing.T) {
	r := rand.create(0x5eed)
	context.random_generator = rand.default_random_generator(&r)
	worst_us: f64 = 0
	total_us: f64 = 0
	n := 0
	samples := make([dynamic]f64, 0, 800, context.temp_allocator)
	for i in 0 ..< 400 {
		s: Theme_Seed
		s.count = 1 + int(rand.int31_max(3))
		for k in 0 ..< 3 do s.pts[k] = {rand.float32(), rand.float32()}
		s.intensity = rand.float32()
		if i % 7 == 0 do s.intensity = 1
		if i % 11 == 0 do s.pts[0][1] = 0 // fully vivid
		for dark in ([2]bool{false, true}) {
			t0 := time.tick_now()
			th := theme_derive(s, dark)
			us := time.duration_microseconds(time.tick_since(t0))
			worst_us = max(worst_us, us)
			total_us += us
			append(&samples, us)
			n += 1
			label := fmt.tprintf("seed %d dark=%v", i, dark)
			if !check_theme_contrast(t, &th, label) do return
			testing.expect(t, th.custom)
			testing.expect_value(t, th.dark, dark)
		}
	}
	median_us := perf_median(samples[:])
	fmt.printf("theme_derive: median %.1f us, mean %.1f us, worst %.1f us over %d derivations\n", median_us, total_us / f64(n), worst_us, n)
	// The median always gates (perf_gate.odin); one preempted derivation only fails strict runs.
	testing.expectf(t, median_us < 1000, "derivation must stay under 1 ms (median %.1f us)", median_us)
	if perf_tests_strict() do testing.expectf(t, worst_us < 1000, "derivation must stay under 1 ms (worst %.1f us)", worst_us)
}

@(test)
test_theme_presets_derive_and_pass :: proc(t: ^testing.T) {
	for i in 0 ..< len(THEME_PRESET_SEEDS) {
		for dark in ([2]bool{false, true}) {
			s := theme_preset_seed(i, .Auto)
			th := theme_derive(s, dark)
			check_theme_contrast(t, &th, THEME_PRESET_SEEDS[i].name)
		}
	}
}

@(test)
test_theme_builtins_unchanged :: proc(t: ^testing.T) {
	// The built-ins are untouched by the refactor: same surfaces, text and accents as before,
	// and the extended tokens fall back to the literals the drawing code used.
	th := theme_build(.Neutral, true, false)
	testing.expect_value(t, th.surfaces[0], rgba_hex(0x0F0F10, 0.82))
	testing.expect_value(t, th.text, rgba_hex(0xF5F5F7))
	testing.expect_value(t, th.primary_bg, rgba_hex(0xF5F5F7))
	testing.expect(t, !th.custom)
	testing.expect_value(t, theme_tok(&th, .Kw), Color{0.78, 0.57, 0.96, 1.0})
	testing.expect_value(t, theme_tok(&th, .Term_Selection), Color{0.28, 0.42, 0.62, 0.38})
	rp := theme_build(.Rose_Pine, true, true)
	testing.expect_value(t, rp.surfaces[1], Color{0x19 / 255.0, 0x17 / 255.0, 0x24 / 255.0, 0.80})
	testing.expect_value(t, rp.primary_bg, rgba_hex(0xEBBCBA))
	lt := theme_build(.Gruvbox, false, false)
	testing.expect_value(t, theme_tok(&lt, .Link), Color{0.12, 0.44, 0.86, 1.0})
	testing.expect_value(t, lt.primary_bg, rgba_hex(0xB57614))
	// The terminal palette override stays off for built-ins.
	testing.expect_value(t, term_ansi256_rgb(1, true), u32(0xCD3131))
}

@(test)
test_oklch_roundtrip :: proc(t: ^testing.T) {
	for hex in ([?]u32{0xEBBCBA, 0x2E7DE9, 0x111111, 0xFFFFFF, 0x7FA36B}) {
		c := rgba_hex(hex)
		h, ch, L := color_hue_chroma(c)
		back := oklch_color(L, ch, h)
		for k in 0 ..< 3 do testing.expectf(t, abs(back[k] - c[k]) < 0.004, "roundtrip %06x ch %d: %v vs %v", hex, k, back, c)
	}
	testing.expect(t, abs(contrast_ratio(rgba_hex(0x000000), rgba_hex(0xFFFFFF)) - 21) < 0.01)
}

@(test)
test_themes_persistence_roundtrip :: proc(t: ^testing.T) {
	st := Theme_Store{selected = -1}
	a := themes_upsert(&st, -1, "Dusk", Theme_Seed{mode = .Dark, count = 2, pts = {{0.71, 0.2}, {0.9, 0.6}, {}}, intensity = 0.8})
	b := themes_upsert(&st, -1, "  Paper \"quoted\" ", Theme_Seed{mode = .Light, count = 3, pts = {{0.1, 0.5}, {0.3, 0.1}, {0.6, 0.9}}, intensity = 0.2})
	testing.expect_value(t, a, 0)
	testing.expect_value(t, b, 1)
	nb: [32]u8
	testing.expect_value(t, themes_next_name(&st, nb[:]), "Theme 1")
	st.selected = 1
	st.builtin_auto = true
	sb := strings.builder_make(context.temp_allocator)
	themes_write_json(&sb, &st)
	out: Theme_Store
	testing.expect(t, themes_parse(sb.buf[:], &out))
	testing.expect_value(t, out.count, 2)
	testing.expect_value(t, out.selected, 1)
	testing.expect(t, out.builtin_auto)
	testing.expect_value(t, custom_theme_name(&out.items[0]), "Dusk")
	testing.expect_value(t, custom_theme_name(&out.items[1]), `Paper "quoted"`)
	testing.expect_value(t, out.items[0].seed.mode, Theme_Mode.Dark)
	testing.expect_value(t, out.items[1].seed.count, 3)
	for i in 0 ..< 2 {
		for k in 0 ..< out.items[i].seed.count {
			for c in 0 ..< 2 do testing.expect(t, abs(out.items[i].seed.pts[k][c] - st.items[i].seed.pts[k][c]) < 0.0002)
		}
		testing.expect(t, abs(out.items[i].seed.intensity - st.items[i].seed.intensity) < 0.001)
		testing.expect_value(t, string(out.items[i].id[:out.items[i].id_len]), string(st.items[i].id[:st.items[i].id_len]))
	}
	// Deleting the selected theme falls back to the built-in.
	themes_delete(&st, 1)
	testing.expect_value(t, st.selected, -1)
	testing.expect_value(t, st.count, 1)
	testing.expect(t, !themes_parse(transmute([]u8)string("not json"), &out))

	// Atomic write + reload from disk.
	st.path = fmt.tprintf("%s/diri-themes-test-%d.json", os.get_env("TMPDIR", context.temp_allocator), time.time_to_unix_nano(time.now()))
	themes_save_store(&st)
	defer os.remove(st.path)
	disk: Theme_Store
	data, rerr := os.read_entire_file(st.path, context.temp_allocator)
	testing.expect(t, rerr == nil)
	testing.expect(t, themes_parse(data, &disk))
	testing.expect_value(t, disk.count, 1)
	testing.expect_value(t, custom_theme_name(&disk.items[0]), "Dusk")
}
