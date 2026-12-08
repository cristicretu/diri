package diri

// Custom theme colour relationships, generated names and the window grain.
//
// Harmony: the editor's dots are one linked set. Dragging any dot rotates every hue by the same
// amount and scales every dot's vividness by the same ratio, so the set keeps the relationship it
// had (and whatever the lead lands on, the others follow in step). Adding a dot places it at a
// harmonious offset from the first: two colours are complementary, three a triad.
//
// Names: when the user has not typed one, a theme is named from its colours: a noun for the first
// dot's hue and vividness, then a word for the second dot's hue, picked from a light or a dark list
// by the theme's mode. Deterministic and allocation-free.

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"

// Moves dot `k` of `base` to `to` and carries the rest of the set with it.
theme_harmony_move :: proc(base: [THEME_MAX_POINTS][2]f32, count, k_in: int, to: [2]f32) -> [THEME_MAX_POINTS][2]f32 {
	out := base
	n := clamp(count, 1, THEME_MAX_POINTS)
	k := clamp(k_in, 0, n - 1)
	tx, ty := clamp(to[0], 0, 1), clamp(to[1], 0, 1)
	dh := tx - base[k][0]
	vk := 1 - base[k][1]
	vt := 1 - ty
	for i in 0 ..< n {
		if i == k do continue
		v := 1 - base[i][1]
		// Vividness scales with the dragged dot; near grey there is no ratio, so it shifts instead.
		v = vk > 0.02 ? v * (vt / vk) : v + (vt - vk)
		out[i] = {math.mod(base[i][0] + dh + 2.0, 1.0), clamp(1 - v, 0, 1)}
	}
	out[k] = {tx, ty}
	return out
}

// Adds a dot at a harmonious offset from the first: complementary for two, a triad for three.
theme_harmony_add :: proc(s: ^Theme_Seed) -> bool {
	if s.count >= THEME_MAX_POINTS do return false
	x0 := s.pts[0][0]
	v0 := 1 - s.pts[0][1]
	switch s.count {
	case 1:
		s.pts[1] = {math.mod(x0 + 0.5, 1.0), clamp(1 - v0 * 0.7, 0, 1)}
	case 2:
		// The second dot keeps its vividness and moves to a third of the way round.
		y1 := s.pts[1][1]
		s.pts[1] = {math.mod(x0 + 1.0 / 3.0, 1.0), y1}
		s.pts[2] = {math.mod(x0 + 2.0 / 3.0, 1.0), y1}
	}
	s.count += 1
	return true
}

// ── Names ────────────────────────────────────────────────────────────────────

// [hue bucket (30° steps from 0)][vivid, soft, grey]
@(private = "file")
NAME_NOUNS := [12][3]string{
	{"Rose", "Blush", "Heather"},
	{"Ember", "Clay", "Brick"},
	{"Tangerine", "Apricot", "Rust"},
	{"Honey", "Sand", "Linen"},
	{"Chartreuse", "Pear", "Olive"},
	{"Fern", "Moss", "Lichen"},
	{"Jade", "Celadon", "Sage"},
	{"Lagoon", "Tide", "Mist"},
	{"Cobalt", "Denim", "Slate"},
	{"Indigo", "Iris", "Storm"},
	{"Amethyst", "Lilac", "Smoke"},
	{"Fuchsia", "Orchid", "Plum"},
}

@(private = "file")
NAME_LIGHT := [12]string{"bloom", "dawn", "glow", "dune", "orchard", "meadow", "shore", "fog", "harbor", "rain", "haze", "petal"}

@(private = "file")
NAME_DARK := [12]string{"velvet", "dusk", "hearth", "lantern", "canopy", "hollow", "depths", "current", "night", "midnight", "twilight", "wine"}

@(private = "file")
hue_bucket :: proc(x: f32) -> int {
	return int(math.round(clamp(x, 0, 1) * 12)) % 12
}

theme_auto_name :: proc(s: Theme_Seed, buf: []u8) -> string {
	b0 := hue_bucket(s.pts[0][0])
	v0 := 1 - clamp(s.pts[0][1], 0, 1)
	tier := v0 >= 0.6 ? 0 : (v0 >= 0.3 ? 1 : 2)
	noun := NAME_NOUNS[b0][tier]
	if s.count < 2 do return fmt.bprint(buf, noun)
	list := s.mode == .Dark ? NAME_DARK : NAME_LIGHT
	return fmt.bprintf(buf, "%s %s", noun, list[hue_bucket(s.pts[1][0])])
}

// Names saved before names followed the colours ("Theme 3") count as generated.
theme_name_is_placeholder :: proc(name: string) -> bool {
	if len(name) == 0 do return true
	if !strings.has_prefix(name, "Theme ") || len(name) == 6 do return false
	for c in name[6:] do if c < '0' || c > '9' do return false
	return true
}

// ── Grain ────────────────────────────────────────────────────────────────────

// Static film grain over the window background: one full-window quad (shader kind 11, overlay
// mode, one noise cell per device pixel). Drawn first, so the sidebar and sheet paint over it and
// the sheet's near-opaque fill keeps content clean. No time input: it costs nothing when idle.
theme_grain_draw :: proc(dl: ^Draw_List, th: ^Theme, w, h: f32) {
	if th.grain <= 0.001 do return
	draw_push(dl, Quad{
		x = 0, y = 0, w = w, h = h,
		a = 1,
		kind = 11,
		shadow_blur = 1, // overlay: light and dark specks, not a tinted fill
		u0 = theme_grain_strength(th), u1 = theme_grain_strength(th),
	})
}

theme_grain_strength :: proc(th: ^Theme) -> f32 {
	return th.grain * (th.dark ? 0.10 : 0.08)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_theme_harmony_move_keeps_offsets :: proc(t: ^testing.T) {
	base := [THEME_MAX_POINTS][2]f32{{0.20, 0.30}, {0.70, 0.51}, {0.53, 0.65}}
	out := theme_harmony_move(base, 3, 1, {0.80, 0.30})
	// The dragged dot lands exactly under the pointer.
	testing.expect_value(t, out[1], [2]f32{0.80, 0.30})
	// Every hue moved by the same amount (wrapping round the wheel).
	for i in 0 ..< 3 {
		d := math.mod(out[i][0] - base[i][0] + 1.0, 1.0)
		testing.expectf(t, abs(d - 0.10) < 1e-4, "dot %d hue moved %v", i, d)
	}
	// Vividness scaled by the same ratio: 0.49 -> 0.70.
	r := f32(0.70) / 0.49
	testing.expect(t, abs((1 - out[0][1]) - 0.70 * r) < 1e-4)
	testing.expect(t, abs((1 - out[2][1]) - 0.35 * r) < 1e-4)
	// From a fixed drag-start snapshot there is no drift: dragging back restores the set.
	back := theme_harmony_move(base, 3, 1, base[1])
	for i in 0 ..< 3 do for c in 0 ..< 2 do testing.expect(t, abs(back[i][c] - base[i][c]) < 1e-5)
	// A grey lead shifts the rest instead of dividing by zero.
	g := theme_harmony_move([THEME_MAX_POINTS][2]f32{{0.5, 1.0}, {0.9, 0.8}, {}}, 2, 0, {0.5, 0.9})
	testing.expect(t, abs(g[1][1] - 0.7) < 1e-4)
	// Clamped, never outside the canvas.
	c := theme_harmony_move(base, 3, 0, {0.2, 0.0})
	for i in 0 ..< 3 do testing.expect(t, c[i][1] >= 0 && c[i][1] <= 1 && c[i][0] >= 0 && c[i][0] < 1)
}

@(test)
test_theme_harmony_add_offsets :: proc(t: ^testing.T) {
	s := seed_default()
	s.pts[0] = {0.9, 0.2}
	testing.expect(t, theme_harmony_add(&s))
	testing.expect_value(t, s.count, 2)
	testing.expect(t, abs(s.pts[1][0] - 0.4) < 1e-5, "complementary")
	testing.expect(t, abs((1 - s.pts[1][1]) - 0.8 * 0.7) < 1e-5)
	testing.expect(t, theme_harmony_add(&s))
	testing.expect(t, abs(s.pts[1][0] - math.mod(f32(0.9 + 1.0 / 3.0), 1.0)) < 1e-5, "triad")
	testing.expect(t, abs(s.pts[2][0] - math.mod(f32(0.9 + 2.0 / 3.0), 1.0)) < 1e-5, "triad")
	testing.expect(t, !theme_harmony_add(&s))
	// Any harmony position still clears the contrast floors.
	for x in 0 ..< 24 {
		for y in 0 ..< 5 {
			h := seed_default()
			h.intensity = 1
			h.pts[0] = {f32(x) / 24, f32(y) / 4}
			_ = theme_harmony_add(&h)
			_ = theme_harmony_add(&h)
			for dark in ([2]bool{false, true}) {
				th := theme_derive(h, dark)
				for i in 0 ..< 8 {
					s := Color{th.surfaces[i][0], th.surfaces[i][1], th.surfaces[i][2], 1}
					testing.expect(t, contrast_ratio(th.text, s) >= 7.0)
					testing.expect(t, contrast_ratio(th.text_secondary, s) >= 4.5)
				}
			}
		}
	}
}

@(test)
test_theme_auto_name_deterministic :: proc(t: ^testing.T) {
	b1, b2: [48]u8
	s := seed_default()
	s.pts[0] = {5.0 / 12.0, 0.5} // green, soft
	testing.expect_value(t, theme_auto_name(s, b1[:]), "Moss")
	s.count = 2
	s.pts[1] = {7.0 / 12.0, 0.6}
	s.mode = .Light
	testing.expect_value(t, theme_auto_name(s, b1[:]), "Moss fog")
	s.mode = .Dark
	testing.expect_value(t, theme_auto_name(s, b1[:]), "Moss current")
	s.pts[0] = {1.0 / 12.0, 0.1}
	testing.expect_value(t, theme_auto_name(s, b1[:]), "Ember current")
	// Same seed, same name; every bucket and tier yields a short sentence-case name.
	for x in 0 ..< 48 {
		for y in 0 ..< 4 {
			for m in Theme_Mode {
				q := Theme_Seed{mode = m, count = 1 + (x % 2), pts = {{f32(x) / 48, f32(y) / 3}, {f32(47 - x) / 48, 0.4}, {}}}
				a := theme_auto_name(q, b1[:])
				b := theme_auto_name(q, b2[:])
				testing.expect_value(t, a, b)
				testing.expect(t, len(a) > 0 && len(a) <= 24 && a[0] >= 'A' && a[0] <= 'Z')
				testing.expect(t, strings.count(a, " ") <= 1)
			}
		}
	}
	testing.expect(t, theme_name_is_placeholder("Theme 3"))
	testing.expect(t, theme_name_is_placeholder(""))
	testing.expect(t, !theme_name_is_placeholder("Theme"))
	testing.expect(t, !theme_name_is_placeholder("Theme night"))
	testing.expect(t, !theme_name_is_placeholder("Dusk"))
}

@(test)
test_theme_transparency_keeps_content :: proc(t: ^testing.T) {
	for dark in ([2]bool{false, true}) {
		base := theme_derive(seed_default(), dark)
		for c in ([3]f32{0, 0.5, 1}) {
			s := seed_default()
			s.clear = c
			th := theme_derive(s, dark)
			testing.expect(t, abs(th.surfaces[0][3] - theme_frame_alpha(c)) < 1e-5)
			// What shows through the sheet never grows beyond today's default.
			leak := (1 - th.surfaces[1][3]) * (1 - th.surfaces[0][3])
			was := (1 - base.surfaces[1][3]) * (1 - base.surfaces[0][3])
			testing.expectf(t, leak <= was + 1e-4, "clear %v dark %v leak %v > %v", c, dark, leak, was)
		}
		// The default keeps the frame alpha themes always had.
		testing.expect(t, abs(base.surfaces[0][3] - (dark ? 0.82 : 0.80)) < 0.03)
	}
}

@(test)
test_themes_persist_new_fields_and_old_files :: proc(t: ^testing.T) {
	// A file written before grain, transparency and generated names loads with today's look.
	old := `{"version":1,"selected":"t1","auto":false,"themes":[` +
		`{"id":"t1","name":"Theme 2","mode":"dark","intensity":0.600,"points":[[0.4167,0.5000],[0.9167,0.6500]]},` +
		`{"id":"t2","name":"Dusk","mode":"light","intensity":0.300,"points":[[0.1000,0.2000]]}]}`
	st: Theme_Store
	testing.expect(t, themes_parse(transmute([]u8)old, &st))
	testing.expect_value(t, st.count, 2)
	testing.expect_value(t, st.selected, 0)
	a := &st.items[0]
	testing.expect_value(t, a.seed.grain, f32(0))
	testing.expect_value(t, a.seed.clear, THEME_CLEAR_DEFAULT)
	testing.expect(t, a.name_auto)
	testing.expect_value(t, custom_theme_name(a), "Moss wine") // "Theme 2" now follows its colours
	b := &st.items[1]
	testing.expect(t, !b.name_auto)
	testing.expect_value(t, custom_theme_name(b), "Dusk")

	// Round trip with the new fields.
	a.seed.grain = 0.42
	a.seed.clear = 0.8
	sb := strings.builder_make(context.temp_allocator)
	themes_write_json(&sb, &st)
	out: Theme_Store
	testing.expect(t, themes_parse(sb.buf[:], &out))
	testing.expect(t, abs(out.items[0].seed.grain - 0.42) < 1e-3)
	testing.expect(t, abs(out.items[0].seed.clear - 0.8) < 1e-3)
	testing.expect(t, out.items[0].name_auto)
	testing.expect(t, !out.items[1].name_auto)
	testing.expect_value(t, custom_theme_name(&out.items[1]), "Dusk")
}
