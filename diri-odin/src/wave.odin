package diri

import "core:math"

// The wave that carries the welcome into the app when Done is pressed (wl_done).
//
// Ported from distortion-waves 0.1.0 (https://github.com/Jakubantalik/Libraries.dev): its styles,
// timeline (waveFront), particles (makeParticles, particleAt), rim lumps and "colorful" palette are
// here, its shaders in wave.metal, its textures and passes in wave_bridge.m.
// MIT License. Copyright (c) 2026 Jakub Antalik. Full text: docs/third-party/distortion-waves.txt
//
// How a wave runs here. The frame Done was pressed in is drawn as usual and kept as a picture. From
// the next frame on the app runs normally, live, but draws into a second picture, and the wave draws
// the window from the two. So there is no "first app frame" to match at the end: once the swell has
// settled the picture and the app's own frame are the same pixels, the pictures are dropped and the
// app draws the window itself, with the last of the edge colour fading on top.
//
//   0.0 s  the welcome is pulled toward the button, dots gather
//   0.5 s  the front leaves; keys already reach the app, the pointer waits
//   ~1.4 s the front has left the window: the pointer reaches the app
//   ~1.8 s the swell is gone: pictures freed
//   ~3.6 s the edge colour is gone: everything freed
//
// Reduce Motion gets the library's fallback, a 0.3 s cross-fade.

Wave_Type :: enum u8 {
	Vertical,   // from a button, up (or down) the window
	Horizontal, // from a tall source at the left
	Center,     // a ring out from an icon
}

Wave_Style :: struct {
	type:              Wave_Type,
	anticipation:      f32,
	travel:            f32,
	launch_gap:        f32,
	linger:            f32,
	rim_fade:          f32,
	pull, inhale:      f32,
	gather_glow:       f32,
	gather_dots:       f32,
	amplitude:         f32,
	lens_width:        f32,
	aberration:        f32,
	swell:             f32,
	blur:              f32,
	blur_ahead:        f32,
	blur_behind:       f32,
	lead, tail:        f32,
	strength:          f32,
	rim_width:         f32,
	rim_unevenness:    f32,
	rim_strength:      f32,
	rim_softness:      f32,
	rim_pulse:         f32,
	hairline_width:    f32,
	hairline_opacity:  f32,
	hairline_white:    f32,
	hairline_linger:   f32,
	hairline_fade:     f32,
	orientation:       f32, // how far the front leans to the click
	particle_count:    int,
	particle_size:     f32,
	particle_reach:    f32,
	particle_flight:   f32,
	particle_gap:      f32,
	particle_life:     f32,
	particle_spread:   f32,
}

// The library's defaults. Lengths are in wave points (wave_scale).
wave_style :: proc(type: Wave_Type) -> Wave_Style {
	s := Wave_Style{
		type = type,
		anticipation = 0.5, travel = 2.28, launch_gap = 0, linger = -0.35, rim_fade = 3.03,
		pull = 24, inhale = 56, gather_glow = 0.33, gather_dots = 1,
		amplitude = 34, lens_width = 150, aberration = 0.78, swell = 22,
		blur = 18, blur_ahead = 90, blur_behind = 240,
		lead = 130, tail = 300, strength = 0.92,
		rim_width = 14, rim_unevenness = 1, rim_strength = 0.82, rim_softness = 343, rim_pulse = 0.6,
		hairline_width = 1.5, hairline_opacity = 0.9, hairline_white = 0.95, hairline_linger = 0.47, hairline_fade = 3,
		orientation = 0.5,
		particle_count = 64, particle_size = 1.8, particle_reach = 150, particle_flight = 30,
		particle_gap = 24, particle_life = 2.19, particle_spread = 1,
	}
	if type != .Center do return s
	s.anticipation, s.travel, s.rim_fade, s.hairline_linger = 0.25, 3.43, 2.51, 0.96
	s.strength, s.rim_strength, s.aberration = 0.6, 0.6, 0
	s.gather_glow, s.gather_dots = 0, 0
	s.particle_count, s.particle_life, s.particle_spread = 89, 3.93, 0.64
	s.pull, s.inhale, s.amplitude, s.lens_width, s.swell = 14.4, 33.6, 20.4, 90, 13.2
	s.blur, s.blur_ahead, s.blur_behind, s.lead, s.tail = 10.8, 54, 144, 78, 180
	s.rim_softness, s.particle_reach, s.particle_flight, s.particle_gap = 205.8, 90, 18, 11
	return s
}

// Whose wave it is. The update's is a sibling of the welcome's: a ring out of the "Updated" note
// rather than a front up from a button, in the colours of the app's icon rather than the library's.
Wave_Look :: enum u8 {
	Welcome,
	Update, // update_wave.odin
	Corner, // screensaver.odin: the mark hit a corner; a ring out of it at the welcome's full strength
}

// The style a run uses.
wave_look_style :: proc(look: Wave_Look, type: Wave_Type) -> Wave_Style {
	s := wave_style(type)
	if look == .Corner {
		// The ring's shape and timing, the welcome's colour and lens: over a black window the
		// ring's own softer strengths barely show.
		w := wave_style(.Vertical)
		s.strength, s.rim_strength, s.aberration = w.strength, w.rim_strength, w.aberration
		s.anticipation, s.gather_glow, s.gather_dots = 0.45, 0.33, 1
		s.particle_count = 89
		return s
	}
	if look != .Update do return s
	// The new build gathers at the note while the window is still empty, then opens out of it.
	s.anticipation, s.gather_glow, s.gather_dots = 0.45, 0.33, 1
	s.aberration = 0.45
	s.particle_count = 72
	return s
}

// The icon's dusk, from its peach corner to its plum top, sRGB 0-255.
WAVE_UPDATE_COLORS := [7][3]f32{{246, 200, 168}, {226, 150, 140}, {200, 140, 172}, {168, 136, 186}, {150, 162, 214}, {120, 104, 176}, {250, 216, 190}}
WAVE_UPDATE_AHEAD := [3]f32{240, 172, 150}
WAVE_UPDATE_BEHIND := [3]f32{150, 160, 214}

// The "colorful" palette, sRGB 0-255.
WAVE_COLORS := [7][3]f32{{255, 201, 21}, {126, 196, 255}, {180, 40, 230}, {235, 100, 160}, {255, 176, 122}, {154, 160, 255}, {127, 217, 238}}
WAVE_AHEAD := [3]f32{255, 122, 182}
WAVE_BEHIND := [3]f32{90, 190, 255}

WAVE_NEAR_BLUR :: f32(7)
WAVE_COVER_ZONE :: f32(60)
WAVE_LUMPS :: 7
WAVE_DOTS_MAX :: 96
WAVE_FADE_S :: f32(0.3)

// Matches DiriWaveU in platform.h and WaveU in wave.metal.
Wave_U :: struct {
	size, px:                                                        [2]f32,
	ox, oy, spine, radius, squash, time, energy, swell:              f32,
	gravity, glow, clear_radius, rim, tilt, hold, hair_clear_radius: f32,
	ring, launched, content, live:                                   b32,
	fade:                                                            f32,
	amplitude, lens_width, aberration, blur, blur_ahead, blur_behind, near_blur: f32,
	lead, tail, strength:                                            f32,
	rim_width, rim_softness, corner, uneven, pulse:                  f32,
	hair_w, hair_o, hair_white:                                      f32,
	pal_count:                                                       i32,
	pal:                                                             [9][3]f32,
	ahead, behind:                                                   [3]f32,
	lumps:                                                           [WAVE_LUMPS][3]f32,
	dot_size, dot_scale:                                             f32,
}

Wave_Mode :: enum i32 {
	Off,
	Capture,
	Pictures,
	Colour,
}

// Matches DiriWaveFrame in platform.h.
Wave_Frame :: struct {
	mode:      Wave_Mode,
	blur_pt:   f32,
	dot_pt:    f32,
	dot_count: i32,
	u:         Wave_U,
	dots:      [WAVE_DOTS_MAX][4]f32,
}

// ── The timeline (waveFront) ─────────────────────────────────────────────────

wave_smooth :: proc(a, b, x: f32) -> f32 {
	t := clamp((x - a) / (b - a), 0, 1)
	return t * t * (3 - 2 * t)
}

// CSS cubic-bezier(), solved by halving.
wave_bezier :: proc(x1, y1, x2, y2, x: f32) -> f32 {
	if x <= 0 do return 0
	if x >= 1 do return 1
	at :: proc(t, a, b: f32) -> f32 {
		r := 1 - t
		return 3 * r * r * t * a + 3 * r * t * t * b + t * t * t
	}
	lo, hi: f32 = 0, 1
	for _ in 0 ..< 24 {
		m := (lo + hi) * 0.5
		if at(m, x1, x2) < x do lo = m
		else do hi = m
	}
	return at((lo + hi) * 0.5, y1, y2)
}

wave_duration :: proc(s: ^Wave_Style) -> f32 {
	return s.anticipation + max(s.travel * 0.6, s.linger + s.rim_fade, s.linger + s.hairline_linger + s.hairline_fade, s.particle_life)
}

Wave_Front :: struct {
	ox, oy, tilt, spine, radius, moved, squash: f32,
	time, energy, swell, gravity, glow:         f32,
	clear_radius, hair_clear_radius:            f32,
	rim, sparkle, flying, hold:                 f32,
	launched, has_cleared, ring, sideways:      bool,
}

// Where the wave is `t` seconds in. All lengths in wave points.
wave_front :: proc(t: f32, src: Rect, w, h: f32, s: ^Wave_Style, focus: Maybe([2]f32)) -> Wave_Front {
	total := wave_duration(s)
	time := clamp(t, 0, total)
	c := time - s.anticipation
	u := wave_smooth(0, max(s.anticipation, 1e-3), time)
	hh := clamp(c / s.travel, 0, 1)
	f := wave_bezier(0.22, 1, 0.36, 1, hh)
	ring := s.type == .Center
	sideways := s.type == .Horizontal
	d: f32 = ring ? 1 : 1.4
	cx, cy := src.x + src.w * 0.5, src.y + src.h * 0.5
	half := min(src.w, src.h) * 0.5
	long := sideways ? src.h : src.w
	spine := ring ? 0 : max(0, long * 0.5 - half)
	base: f32 = sideways ? math.PI * 0.5 : 0
	bc, bs := math.cos(base), math.sin(base)
	lean: f32
	if p, ok := focus.?; ok && !ring {
		lean = clamp((sideways ? p.y - cy : p.x - cx) / max(long * 0.5, 1), -1, 1)
	}
	k := lean * long * 0.5 * s.orientation
	l := lean * s.orientation * 0.45
	z := base + l
	zc, zs := math.cos(z), math.sin(z)
	far: f32
	for q in 0 ..< 4 {
		qx := (q & 1 != 0 ? w : 0) - cx - k * bc
		qy := (q & 2 != 0 ? h : 0) - cy - k * bs
		far = max(far, math.hypot((zc * qx + zs * qy) * d, -zs * qx + zc * qy))
	}
	out := far + (s.swell + WAVE_COVER_ZONE) * d // past here the front has left the window
	p := 1 - wave_smooth(0.2, 0.55, hh)
	r0 := half + max(s.launch_gap, 0)
	gather := min(0.5 * max(s.gather_glow, 0), 1)
	clear0 := half - s.rim_softness
	clear1 := far + (s.rim_softness + s.swell) * d
	j := wave_smooth(0, 0.1, f)
	// The edge colour clears on CSS ease-in-out.
	ease := proc(x: f32) -> f32 { return wave_bezier(0.42, 0, 0.58, 1, x) }
	fr: Wave_Front
	fr.ox = cx + k * j * bc
	fr.oy = cy + k * j * bs
	fr.tilt = base + l * j
	fr.spine = spine * (1 - wave_smooth(0, 0.45, f))
	fr.radius = c < 0 ? r0 + s.inhale * (1 - u) : r0 + (out + 100 - r0) * f
	fr.moved = f
	fr.squash = 1 + (d - 1) * wave_smooth(0, 0.5, f)
	fr.time = time
	fr.energy = wave_smooth(0, 0.05, hh) * p
	fr.swell = s.swell * wave_smooth(0, 0.3, f)
	fr.gravity = s.pull * u * (1 - wave_smooth(0, 0.22, c))
	fr.glow = c < 0 ? gather * u : (gather + (1 - gather) * wave_smooth(0, 0.07, hh)) * p
	fr.clear_radius = clear0 + (clear1 - clear0) * ease((c - s.linger) / max(s.rim_fade, 0.01))
	fr.hair_clear_radius = clear0 + (clear1 - clear0) * ease((c - s.linger - s.hairline_linger) / max(s.hairline_fade, 0.01))
	fr.rim = s.rim_strength * wave_smooth(0, 0.1, hh) * (1 - wave_smooth(0.9, 1, time / total))
	fr.sparkle = wave_smooth(0, max(s.anticipation, 1e-3) * 0.35, time)
	fr.flying = max(c, 0)
	fr.launched = c > 0
	fr.has_cleared = fr.radius > out
	fr.ring = ring
	fr.sideways = sideways
	fr.hold = ring ? half : 0
	return fr
}

// ── The lumps on the edges (rimLumps) ────────────────────────────────────────

wave_lumps :: proc(t, w, h, corner, pulse: f32) -> (out: [WAVE_LUMPS][3]f32) {
	hash :: proc(i: int, a, b: f64) -> f32 { // f64: the last digits are the point
		v := math.sin(f64(i) * a + b) * 43758.5453
		return f32(v - math.floor(v))
	}
	around := 4 * (max(w * 0.5 - corner, 0) + max(h * 0.5 - corner, 0) + 0.5 * math.PI * corner)
	for i in 0 ..< WAVE_LUMPS {
		u, v, f := hash(i, 12.9898, 1.3), hash(i, 78.233, 4.1), hash(i, 39.425, 2.7)
		breath := (0.25 + 0.3 * pulse) * math.sin(t * (1.1 + 1.2 * u) * (1 + pulse) + f32(i) * 2.4)
		out[i][0] = around * (f32(i) + 0.35 * u) / WAVE_LUMPS + t * (-22 + 44 * v) * (1 + 2 * pulse)
		out[i][1] = around / WAVE_LUMPS * (0.2 + 0.25 * f)
		out[i][2] = (0.2 + 2.6 * v) * (1 + breath)
	}
	return
}

// ── The dots (makeParticles, particleAt) ─────────────────────────────────────

// Dot `i` (from 0): where it is and how bright, in wave points. Its traits come from its number, so
// nothing is kept between frames.
wave_dot :: proc(i: int, fr: ^Wave_Front, src: Rect, s: ^Wave_Style) -> (x, y, a, size: f32) {
	n := f64(i + 1)
	u :: proc(n, k: f64) -> f32 { return f32(math.mod(n * k, 1)) }
	smooth := wave_smooth
	o := u(n, 0.5497004779)
	column := (u(n, 0.7548776662) * 2 - 1) * 0.92
	heading := u(n, 0.7548776662) * 2 * math.PI
	pace := 0.35 + 0.72 * math.sqrt(u(n, 0.8191725134))
	drift := 15 + 50 * u(n, 0.6710436067)
	sway := 3 + 11 * u(n, 0.4142135624)
	sway_rate := 2.5 + 3.5 * u(n, 0.7320508076)
	twinkle := 8 + 12 * u(n, 0.2360679775)
	phase := u(n, 0.6180339887) * 2 * math.PI
	life := s.particle_life * (0.4 + 0.6 * u(n, 0.6457513111))
	size = s.particle_size * (0.55 + 0.45 * o * o)
	bright := 0.3 + 0.7 * u(n, 0.6055512755)
	hop := 0.16 + 0.14 * u(n, 0.1231056256)
	hop_off := u(n, 0.472135955)

	alpha := bright * (0.7 + 0.3 * (0.5 + 0.5 * math.sin(fr.time * twinkle + phase)))
	spread := clamp(s.particle_spread, 0, 1)
	cx, cy := src.x + src.w * 0.5, src.y + src.h * 0.5
	half := min(src.w, src.h) * 0.5
	if !fr.launched {
		rnd :: proc(a, b, c: f64) -> f32 {
			v := math.sin(a * 12.9898 + b * 78.233 + c * 37.719) * 43758.5453
			return f32(v - math.floor(v))
		}
		b := fr.time / hop + hop_off
		m := math.floor(b)
		q := b - m
		a = fr.sparkle * smooth(0, 0.25, q) * (1 - smooth(0.55, 1, q)) * (1 - smooth(s.anticipation * 0.75, s.anticipation, fr.time)) * alpha * s.gather_dots
		fall := s.particle_flight * q * q
		if fr.ring {
			e := rnd(n, f64(m), 1) * 2 * math.PI
			j := half + s.particle_gap + s.particle_flight
			r := j + max(s.particle_reach - j, 0) * rnd(n, f64(m), 2) - fall
			return cx + math.cos(e) * r, cy + math.sin(e) * r, a, size
		}
		hl := (fr.sideways ? src.h : src.w) * 0.5
		hs := (fr.sideways ? src.w : src.h) * 0.5
		z := (rnd(n, f64(m), 1) * 2 - 1) * (hl + 24)
		base := s.particle_gap + s.particle_flight
		off := hs + base + max(s.particle_reach - base, 0) * rnd(n, f64(m), 2)
		nz := min(max(z, -hl + half), hl - half)
		px := fr.sideways ? cx + off : cx + z
		py := fr.sideways ? cy + z : cy - off
		tx := (fr.sideways ? cx + hs : cx + nz) - px
		ty := (fr.sideways ? cy + nz : cy - hs) - py
		len := max(math.hypot(tx, ty), 1)
		return px + tx / len * fall, py + ty / len * fall, a, size
	}
	a = (1 - smooth(life * 0.55, life, fr.flying)) * alpha
	wob := sway * math.sin(sway_rate * fr.flying + phase) * min(fr.flying / 0.25, 1)
	if fr.ring {
		m := half + ((fr.radius - half) * pace + drift * fr.flying) * spread
		hx, hy := math.cos(heading), math.sin(heading)
		return fr.ox + hx * m - hy * wob, fr.oy + hy * m + hx * wob, a, size
	}
	across := column * (fr.sideways ? src.h : src.w) * 0.5 * (1 + 0.22 * fr.moved * pace * spread) + wob
	up := (half + (fr.radius - half) * pace * spread) * (1 - 0.3 * column * column) + drift * fr.flying * spread
	c, sn := math.cos(fr.tilt), math.sin(fr.tilt)
	return fr.ox + c * across + sn * up, fr.oy + sn * across - c * up, a, size
}

// ── The run ──────────────────────────────────────────────────────────────────

Wave_Phase :: enum u8 {
	Off,
	Capture, // Done was pressed in this frame
	Run,
	Fade,    // Reduce Motion
}

Wave :: struct {
	phase:      Wave_Phase,
	type:       Wave_Type,
	look:       Wave_Look,
	reduce:     bool,
	t:          f32, // seconds in
	w, h:       f32, // the window, when the pictures were taken
	src:        Rect,
	focus:      [2]f32,
	has_focus:  bool,
	clear_t:    f32, // from here the app takes the pointer
	settle_t:   f32, // from here the pictures aren't needed
	prepared:   bool,
	held:       bool, // headless frames: the clock stands still
	mouse:      [2]f32, // where the pointer went meanwhile
	mouse_seen: bool,
}

g_wave: Wave
g_wave_headless: bool // the headless renderer and tests that want the wave

// Window points per wave point: the library was tuned on a 393 x 852 screen.
wave_scale :: proc(w, h: f32) -> f32 {
	return clamp(math.sqrt(w * h / (393 * 852)), 0.6, 2.2)
}

// The library's three shapes, by where the pressed button sits.
wave_type_for :: proc(src: Rect, w, h: f32) -> Wave_Type {
	if src.h > src.w * 1.5 && src.x + src.w * 0.5 < w * 0.25 do return .Horizontal
	mid := src.y + src.h * 0.5
	if src.w < src.h * 1.3 && mid > h * 0.2 && mid < h * 0.8 do return .Center
	return .Vertical
}

// Compiles the pipelines ahead of Done, off the main thread.
wave_prepare :: proc() {
	if g_wave.prepared || (wl.headless && !g_wave_headless) do return
	g_wave.prepared = true
	diri_os_wave_prepare()
}

// Done was pressed on `src`: the frame being built is the welcome's last. `click` is where, or nil
// for the keyboard.
wave_start :: proc(src: Rect, click: Maybe([2]f32), w, h: f32, reduce: bool, look := Wave_Look.Welcome) {
	if (wl.headless && !g_wave_headless) || w < 1 || h < 1 || src.w < 1 do return
	if g_wave.phase != .Off do wave_finish()
	wave_prepare()
	g := &g_wave
	g.phase = .Capture
	g.look = look
	g.type = look != .Welcome ? .Center : wave_type_for(src, w, h)
	g.t = 0
	g.w, g.h = w, h
	g.src = src
	g.focus, g.has_focus = click.? or_else {}, click != nil
	g.held = false
	// Nothing in the app is hovered until the pointer is given back.
	g.mouse, g.mouse_seen = {wl.mx, wl.my}, true
	g_app.mouse_x, g_app.mouse_y = -1000, -1000
	g.reduce = reduce
	if reduce {
		g.clear_t, g.settle_t = WAVE_FADE_S, WAVE_FADE_S
	} else {
		wave_retime()
	}
	f: Wave_Frame
	wave_fill(&f, 0)
	f.mode = .Capture
	f.u.fade = reduce ? 0 : -1
	diri_os_wave_frame(&f)
}

// The moments the run turns on.
wave_retime :: proc() {
	g := &g_wave
	s := wave_look_style(g.look, g.type)
	k := wave_scale(g.w, g.h)
	focus: Maybe([2]f32)
	if g.has_focus do focus = g.focus / k
	lo, hi := s.anticipation, wave_duration(&s)
	for _ in 0 ..< 20 {
		m := (lo + hi) * 0.5
		fr := wave_front(m, rect_div(g.src, k), g.w / k, g.h / k, &s, focus)
		if fr.has_cleared do hi = m
		else do lo = m
	}
	g.clear_t = hi
	// Where energy reaches zero (0.55 of the travel); never before the welcome has left.
	g.settle_t = max(g.clear_t, s.anticipation + s.travel * 0.55 + 0.01)
}

@(private = "file")
rect_div :: proc(r: Rect, k: f32) -> Rect {
	return Rect{r.x / k, r.y / k, r.w / k, r.h / k}
}

wave_playing :: proc() -> bool {
	return g_wave.phase != .Off
}

// The app is behind the wave: no native views over the window, and the pointer waits.
wave_covers :: proc() -> bool {
	if g_uw.waiting do return true // update_wave.odin: the empty window before it
	#partial switch g_wave.phase {
	case .Capture, .Fade: return true
	case .Run:            return g_wave.t < g_wave.settle_t
	}
	return false
}

// Ends it now, wherever it is. The next frame is the app's own.
wave_finish :: proc() {
	if g_wave.phase == .Off && !g_wave.prepared do return
	g_wave = {}
	diri_os_wave_release()
}

// app_frame, before any event is handled: moves the clock, tells the platform what to draw this
// frame, and keeps the pointer's events until the app is in view. Keys always go through.
wave_frame_begin :: proc(events: []Event, w, h, dt: f32) {
	g := &g_wave
	if g.phase == .Off do return
	if g.phase == .Capture {
		g.phase = g.reduce ? .Fade : .Run
		g.t = 0
	} else if !g.held {
		g.t += dt
	}
	s := wave_look_style(g.look, g.type)
	end := g.phase == .Fade ? WAVE_FADE_S : wave_duration(&s)
	// The pictures are of a window this size; after them the edge colour just follows it.
	resized := g.t < g.settle_t && (abs(w - g.w) > 0.5 || abs(h - g.h) > 0.5)
	if g.t >= end || resized || diri_os_wave_lost() {
		wave_give_pointer_back()
		wave_finish()
		return
	}
	g.w, g.h = w, h
	diri_os_set_anim_fps(120)
	if g.t < g.clear_t {
		for &ev in events {
			#partial switch ev.kind {
			case .Mouse_Move:
				g.mouse, g.mouse_seen = {ev.x, ev.y}, true
				ev.kind = .None
			case .Mouse_Down, .Mouse_Up, .Right_Mouse_Down, .Middle_Click, .Scroll:
				ev.kind = .None
			}
		}
	} else {
		wave_give_pointer_back()
	}
	f: Wave_Frame
	wave_fill(&f, g.t)
	diri_os_wave_frame(&f)
}

// The pointer moved during the wave: hover is right from the first live frame.
@(private = "file")
wave_give_pointer_back :: proc() {
	if !g_wave.mouse_seen do return
	g_wave.mouse_seen = false
	g_app.mouse_x, g_app.mouse_y = g_wave.mouse.x, g_wave.mouse.y
}

wave_fill :: proc(f: ^Wave_Frame, t: f32) {
	g := &g_wave
	u := &f.u
	k := wave_scale(g.w, g.h)
	vw, vh := g.w / k, g.h / k
	u.size = {vw, vh}
	if g.phase == .Fade {
		f.mode = .Pictures
		u.launched, u.content, u.live = true, true, true
		u.fade = clamp(t / WAVE_FADE_S, 0, 1)
		return
	}
	s := wave_look_style(g.look, g.type)
	src := rect_div(g.src, k)
	focus: Maybe([2]f32)
	if g.has_focus do focus = g.focus / k
	fr := wave_front(t, src, vw, vh, &s, focus)
	f.mode = t < g.settle_t ? .Pictures : .Colour
	u.live = f.mode == .Pictures
	u.fade = -1
	u.ox, u.oy, u.spine, u.radius, u.squash, u.time = fr.ox, fr.oy, fr.spine, fr.radius, fr.squash, fr.time
	u.energy, u.swell, u.gravity, u.glow = fr.energy, fr.swell, fr.gravity, fr.glow
	u.clear_radius, u.hair_clear_radius = fr.clear_radius, fr.hair_clear_radius
	u.rim, u.tilt, u.hold = fr.rim, fr.tilt, fr.hold
	u.ring, u.launched, u.content = b32(fr.ring), b32(fr.launched), b32(!fr.has_cleared)
	u.amplitude, u.lens_width, u.aberration = s.amplitude, s.lens_width, s.aberration
	u.near_blur = WAVE_NEAR_BLUR
	f.blur_pt = max(s.blur, WAVE_NEAR_BLUR)
	u.blur = fr.energy > 0 ? f.blur_pt : 0
	u.blur_ahead, u.blur_behind = s.blur_ahead, s.blur_behind
	u.lead, u.tail, u.strength = s.lead, s.tail, s.strength
	u.rim_width, u.rim_softness, u.uneven, u.pulse = s.rim_width, s.rim_softness, s.rim_unevenness, s.rim_pulse
	u.corner = diri_os_window_corner() / k
	// Fine strokes grow with the square root of the scale, as in the library.
	fine := math.sqrt(k)
	u.hair_w, u.hair_o, u.hair_white = s.hairline_width / fine, s.hairline_opacity, s.hairline_white
	s.particle_size /= fine
	pal, ahead, behind := WAVE_COLORS, WAVE_AHEAD, WAVE_BEHIND
	if g.look == .Update do pal, ahead, behind = WAVE_UPDATE_COLORS, WAVE_UPDATE_AHEAD, WAVE_UPDATE_BEHIND
	u.pal_count = i32(len(pal))
	for c, i in pal do u.pal[i] = wave_oklab(c)
	u.ahead, u.behind = wave_oklab(ahead), wave_oklab(behind)
	u.lumps = wave_lumps(t, vw, vh, u.corner, s.rim_pulse)

	// From a button in the top half the dots fall; the library only ever sends them up.
	down := !fr.ring && !fr.sideways && src.y + src.h * 0.5 < vh * 0.5
	f.dot_pt = s.particle_size
	if t > 0 do for i in 0 ..< min(s.particle_count, WAVE_DOTS_MAX) {
		x, y, a, size := wave_dot(i, &fr, src, &s)
		if a <= 2e-3 do continue
		if down do y = 2 * fr.oy - y
		f.dots[f.dot_count] = {x, y, min(a, 0.999), math.floor(size * 10) / 10}
		f.dot_count += 1
	}
}

wave_oklab :: proc(c: [3]f32) -> [3]f32 {
	lin :: proc(v: f32) -> f32 {
		x := v / 255
		return x <= 0.04045 ? x / 12.92 : math.pow((x + 0.055) / 1.055, 2.4)
	}
	r, g, b := lin(c[0]), lin(c[1]), lin(c[2])
	l := math.pow(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b, 1.0 / 3.0)
	m := math.pow(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b, 1.0 / 3.0)
	s := math.pow(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b, 1.0 / 3.0)
	return {
		0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s,
		1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s,
		0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s,
	}
}
