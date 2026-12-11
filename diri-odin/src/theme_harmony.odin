package diri

// Custom theme colour relationships, generated names and the window grain.
//
// Harmony: the second and third dots sit at a named colour harmony from the first (the lead) on
// the OKLCH hue wheel: analogous (±30°), complementary (180°), split-complementary (180 ± 30°) or
// triadic (±120°). Moving the lead turns the whole harmony with it; dragging a secondary dot picks
// the harmony (it snaps to the nearest one on release). The secondaries' vividness is not copied
// from the lead: each takes the lead's chroma scaled per harmony (opposite hues are toned down so
// neither shouts) and capped at what sRGB can show at that hue, so the set reads as balanced.
// Lightness is equal by construction (every dot is a colour at the canvas lightness).
//
// Names: when the user has not typed one, a theme is named from its colours: a noun for the first
// dot's hue and vividness, then a word for the second dot's hue, picked from a light or a dark list
// by the theme's mode. Deterministic and allocation-free.

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"

Theme_Harmony :: enum u8 {
	Free, // dots placed before harmonies existed: kept exactly as saved
	Analogous,
	Complementary,
	Split,
	Triadic,
}

// Hue offset in degrees of the first secondary dot (the second mirrors it with three dots).
@(private = "file")
harmony_angle :: proc(h: Theme_Harmony, count: int) -> f32 {
	switch h {
	case .Free:          return 0
	case .Analogous:     return 30
	case .Complementary: return count >= 3 ? 150 : 180 // three dots split the complement
	case .Split:         return 150
	case .Triadic:       return 120
	}
	return 0
}

// Hue offsets (turns) of every dot from the lead.
theme_harmony_offsets :: proc(h: Theme_Harmony, count: int, mirror: bool) -> (offs: [THEME_MAX_POINTS]f32) {
	a := harmony_angle(h, count) / 360.0
	if mirror do a = -a
	if count >= 2 do offs[1] = a
	if count >= 3 do offs[2] = -a
	return
}

// Opposite hues at equal chroma fight; near hues can match the lead.
@(private = "file")
harmony_chroma_factor :: proc(h: Theme_Harmony) -> f32 {
	#partial switch h {
	case .Analogous: return 1.0
	case .Triadic:   return 0.85
	}
	return 0.8
}

// The largest chroma sRGB shows at the canvas lightness for hue `h_deg`.
theme_gamut_chroma :: proc(h_deg: f32) -> f32 {
	_, c, _ := color_hue_chroma(oklch_color(THEME_CANVAS_L, 0.4, h_deg))
	return c
}

// Places the secondary dots from the lead and the harmony. Free seeds are left alone.
theme_harmony_apply :: proc(s: ^Theme_Seed) {
	if s.harmony == .Free || s.count < 2 do return
	offs := theme_harmony_offsets(s.harmony, s.count, s.mirror)
	_, c0 := theme_point_hc(s.pts[0])
	for i in 1 ..< s.count {
		x := math.mod(s.pts[0][0] + offs[i] + 2.0, 1.0)
		c := min(c0 * harmony_chroma_factor(s.harmony), theme_gamut_chroma(x * 360) * 0.9)
		s.pts[i] = {x, clamp(1 - c / THEME_CANVAS_CMAX, 0, 1)}
	}
}

@(private = "file")
turn_dist :: proc(a, b: f32) -> f32 {
	d := math.mod(a - b + 2.5, 1.0) - 0.5
	return abs(d)
}

// The named harmony nearest to secondary dot `k` sitting `off` turns from the lead.
theme_harmony_snap :: proc(count, k: int, off: f32) -> (Theme_Harmony, bool) {
	best, best_m, best_d := Theme_Harmony.Complementary, false, f32(9)
	for h in Theme_Harmony.Analogous ..= Theme_Harmony.Triadic {
		if count >= 3 && h == .Complementary do continue // same place as split with three dots
		for m in ([2]bool{false, true}) {
			if h == .Complementary && m do continue
			o := theme_harmony_offsets(h, count, m)
			d := turn_dist(off, o[clamp(k, 1, count - 1)])
			if d < best_d - 1e-5 {
				best, best_m, best_d = h, m, d
			}
		}
	}
	return best, best_m
}

// The harmony a new dot starts in: vivid leads get contrast, muted leads stay close.
theme_harmony_default :: proc(s: ^Theme_Seed, new_count: int) -> Theme_Harmony {
	vivid := 1 - s.pts[0][1] >= 0.45
	if new_count >= 3 {
		if s.harmony == .Triadic do return .Triadic
		return vivid ? .Split : .Analogous
	}
	return vivid ? .Complementary : .Analogous
}

// Adds a dot in the default harmony.
theme_harmony_add :: proc(s: ^Theme_Seed) -> bool {
	if s.count >= THEME_MAX_POINTS do return false
	s.harmony = theme_harmony_default(s, s.count + 1)
	s.count += 1
	theme_harmony_apply(s)
	return true
}

// A saved seed without a harmony: take the one nearest to where its second dot sits.
theme_harmony_adopt :: proc(s: ^Theme_Seed) {
	if s.harmony != .Free || s.count < 2 do return
	s.harmony, s.mirror = theme_harmony_snap(s.count, 1, s.pts[1][0] - s.pts[0][0])
	theme_harmony_apply(s)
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
	testing.expect_value(t, a.seed.harmony, Theme_Harmony.Free) // old dots stay exactly where they were
	testing.expect(t, abs(a.seed.pts[1][0] - 0.9167) < 1e-4)
	a.seed.grain = 0.42
	a.seed.clear = 0.8
	a.seed.harmony = .Triadic
	a.seed.mirror = true
	sb := strings.builder_make(context.temp_allocator)
	themes_write_json(&sb, &st)
	out: Theme_Store
	testing.expect(t, themes_parse(sb.buf[:], &out))
	testing.expect(t, abs(out.items[0].seed.grain - 0.42) < 1e-3)
	testing.expect(t, abs(out.items[0].seed.clear - 0.8) < 1e-3)
	testing.expect_value(t, out.items[0].seed.harmony, Theme_Harmony.Triadic)
	testing.expect(t, out.items[0].seed.mirror)
	testing.expect_value(t, out.items[1].seed.harmony, Theme_Harmony.Free)
	testing.expect(t, out.items[0].name_auto)
	testing.expect(t, !out.items[1].name_auto)
	testing.expect_value(t, custom_theme_name(&out.items[1]), "Dusk")
}

@(private = "file")
seed_with :: proc(h: Theme_Harmony, count: int, mirror: bool, lead: [2]f32) -> Theme_Seed {
	s := seed_default()
	s.count = count
	s.harmony = h
	s.mirror = mirror
	s.pts[0] = lead
	theme_harmony_apply(&s)
	return s
}

@(test)
test_theme_harmony_schemes :: proc(t: ^testing.T) {
	Case :: struct {
		h:      Theme_Harmony,
		count:  int,
		mirror: bool,
		want:   [2]f32, // degrees from the lead for dots 1 and 2
	}
	cases := [?]Case{
		{.Analogous, 2, false, {30, 0}},
		{.Analogous, 2, true, {-30, 0}},
		{.Complementary, 2, false, {180, 0}},
		{.Split, 2, false, {150, 0}},
		{.Triadic, 2, true, {-120, 0}},
		{.Analogous, 3, false, {30, -30}},
		{.Complementary, 3, false, {150, -150}},
		{.Split, 3, false, {150, -150}},
		{.Triadic, 3, false, {120, -120}},
	}
	for c in cases {
		for lead in ([3]f32{0.1, 0.5, 0.95}) {
			s := seed_with(c.h, c.count, c.mirror, {lead, 0.2})
			for i in 1 ..< c.count {
				want := math.mod(lead + c.want[i - 1] / 360.0 + 2.0, 1.0)
				testing.expectf(t, turn_dist(s.pts[i][0], want) < 1e-4, "%v count %d lead %v dot %d: %v want %v", c.h, c.count, lead, i, s.pts[i][0], want)
				testing.expect(t, s.pts[i][0] >= 0 && s.pts[i][0] < 1)
			}
		}
	}
	// Wrap-around: a lead near the right edge puts its analogous partner back at the left.
	w := seed_with(.Analogous, 2, false, {0.95, 0.3})
	testing.expect(t, abs(w.pts[1][0] - (0.95 + 30.0 / 360 - 1)) < 1e-4)
	// Moving the lead turns the harmony with it.
	m := w
	m.pts[0][0] = 0.40
	theme_harmony_apply(&m)
	testing.expect(t, abs(m.pts[1][0] - (0.40 + 30.0 / 360)) < 1e-4)
	// Free (saved before harmonies) seeds are never moved.
	f := seed_default()
	f.count = 2
	f.pts[1] = {0.123, 0.456}
	theme_harmony_apply(&f)
	testing.expect_value(t, f.pts[1], [2]f32{0.123, 0.456})
}

@(test)
test_theme_harmony_snap :: proc(t: ^testing.T) {
	Snap :: struct {
		count, k: int,
		deg:      f32,
		h:        Theme_Harmony,
		mirror:   bool,
	}
	cases := [?]Snap{
		{2, 1, 25, .Analogous, false},
		{2, 1, -40, .Analogous, true},
		{2, 1, 170, .Complementary, false},
		{2, 1, -175, .Complementary, false},
		{2, 1, 140, .Split, false},
		{2, 1, -155, .Split, true},
		{2, 1, 110, .Triadic, false},
		{2, 1, 250, .Triadic, true}, // = -110°, wrapping
		{3, 1, 35, .Analogous, false},
		{3, 2, 35, .Analogous, true}, // the third dot on the + side mirrors the pair
		{3, 1, 175, .Split, false},
		{3, 2, 118, .Triadic, true},
	}
	for c in cases {
		h, m := theme_harmony_snap(c.count, c.k, c.deg / 360.0)
		testing.expectf(t, h == c.h && m == c.mirror, "%d dots, dot %d at %v°: got %v/%v want %v/%v", c.count, c.k, c.deg, h, m, c.h, c.mirror)
	}
	// Adopting a saved free seed snaps it to the nearest harmony.
	s := seed_default()
	s.count = 2
	s.pts[0] = {0.10, 0.2}
	s.pts[1] = {0.62, 0.5}
	theme_harmony_adopt(&s)
	testing.expect_value(t, s.harmony, Theme_Harmony.Complementary)
	// Defaults: vivid leads get contrast, muted ones stay close.
	v := seed_default()
	v.pts[0] = {0.6, 0.1}
	testing.expect(t, theme_harmony_add(&v))
	testing.expect_value(t, v.harmony, Theme_Harmony.Complementary)
	testing.expect(t, theme_harmony_add(&v))
	testing.expect_value(t, v.harmony, Theme_Harmony.Split)
	testing.expect(t, !theme_harmony_add(&v))
	mu := seed_default()
	mu.pts[0] = {0.6, 0.8}
	_ = theme_harmony_add(&mu)
	testing.expect_value(t, mu.harmony, Theme_Harmony.Analogous)
}

@(test)
test_theme_harmony_balance :: proc(t: ^testing.T) {
	for h in Theme_Harmony.Analogous ..= Theme_Harmony.Triadic {
		for x in 0 ..< 36 {
			for y in 0 ..< 5 {
				for count in 2 ..= 3 {
					s := seed_with(h, count, x % 2 == 0, {f32(x) / 36, f32(y) / 4})
					lead := theme_point_color(s.pts[0])
					_, c0, l0 := color_hue_chroma(lead)
					_, cl := theme_point_hc(s.pts[0])
					for i in 1 ..< count {
						col := theme_point_color(s.pts[i])
						_, ci, li := color_hue_chroma(col)
						// Equal perceived lightness, and no secondary louder than its lead allows.
						testing.expectf(t, abs(li - l0) < 0.01, "%v ΔL %v", h, li - l0)
						testing.expectf(t, ci <= max(cl, c0) * 1.0 + 0.005, "%v lead c %v dot c %v", h, c0, ci)
						// Not a copy of the lead's vertical position: in gamut at its own hue.
						_, want := theme_point_hc(s.pts[i])
						testing.expect(t, want <= theme_gamut_chroma(s.pts[i][0] * 360) * 0.9 + 1e-3)
					}
					s.intensity = 1
					for dark in ([2]bool{false, true}) {
						th := theme_derive(s, dark)
						for k in 0 ..< 8 {
							sf := Color{th.surfaces[k][0], th.surfaces[k][1], th.surfaces[k][2], 1}
							testing.expect(t, contrast_ratio(th.text, sf) >= 7.0)
							testing.expect(t, contrast_ratio(th.text_secondary, sf) >= 4.5)
						}
						testing.expect(t, contrast_ratio(th.primary_fg, th.primary_bg) >= 4.5)
					}
				}
			}
		}
	}
}
