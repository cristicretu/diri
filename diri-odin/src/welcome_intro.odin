package diri

import "core:math"
import "core:os"

// The first launch: a field of dots. A ripple runs out from the middle, the dots under
// Diri's ribbon d light up and settle, a chord lands as they lock, then the field dissolves into the
// first chapter. About 4.7 s; any key or click skips to the dissolve. Reduce Motion gets a
// plain fade of the settled mark. The sound is synthesized here, nothing is bundled.

WL_INTRO_RIPPLE :: f32(0.15) // ring leaves the centre
WL_INTRO_LOCK :: f32(2.3) // last mark dot settles; the chord lands
WL_INTRO_DISSOLVE :: f32(3.55)
WL_INTRO_LEN :: f32(4.75)
WL_INTRO_REDUCED_LEN :: f32(2.6)

// Diri's mark, the ribbon d from the app icon (diri/assets/diri.icon/Assets/ribbon.svg), sampled
// onto the dot grid: each cell is how much of it the stroke covers, 1-9 ('.' = none). Generated
// by tracing the SVG's path at 34 icon units per cell, so the stroke is a little over two dots wide.
@(private = "file")
WL_MARK_ROWS := [20]string{
	".........251.....",
	".........694.....",
	".........694.....",
	".........695.....",
	".........696.....",
	".........696.....",
	".........696.....",
	".........696.....",
	"...267752696.....",
	"..6999999896.....",
	".69985589996.....",
	"2995....49982....",
	"498......69982...",
	"696......799982..",
	"596......8969982.",
	"4991.....99328992",
	".8961...699..2894",
	".4999668994....3.",
	"..48999995.......",
	"....45642........",
}
WL_MARK_W :: 17
WL_MARK_H :: 20

// Where along the stroke each cell sits, a (pen down at the top of the stem) to z (the flick).
// The dots settle in this order, so the mark writes itself.
@(private = "file")
WL_MARK_ORDER := [WL_MARK_H]string{
	".........aaa.....",
	".........aaa.....",
	".........aaa.....",
	".........bbb.....",
	".........bbb.....",
	".........bbb.....",
	".........bbb.....",
	".........ccc.....",
	"...ssttuuccc.....",
	"..rrstuuvccc.....",
	".qrrstuuvvdd.....",
	"pqqr....vwdwx....",
	"ppp......eexxx...",
	"ooo......eexxyy..",
	"ooo......feeyyyz.",
	"nnnm.....fffyyyzz",
	".mmml...ggg..yzzz",
	".mmlkkjihgg....z.",
	"..llkkjihh.......",
	"....kkjii........",
}

@(private = "file")
wl_mark_order :: proc(cx, cy: int) -> f32 {
	c := WL_MARK_ORDER[cy][cx]
	return c >= 'a' && c <= 'z' ? f32(c - 'a') / 25 : 0
}

// Coverage 0..1 of a mark cell.
@(private = "file")
wl_mark_cov :: proc(cx, cy: int) -> f32 {
	if cx < 0 || cy < 0 || cx >= WL_MARK_W || cy >= WL_MARK_H do return 0
	c := WL_MARK_ROWS[cy][cx]
	if c < '1' || c > '9' do return 0
	return f32(c - '0') / 9
}

// The icon's ember glow, top of the mark to bottom: orange, coral, rose.
@(private = "file")
wl_ember :: proc(v: f32) -> Color {
	a := [3]f32{1.0, 0.70, 0.42}   // #FFB36B
	b := [3]f32{0.95, 0.38, 0.24}  // #F2613D
	c := [3]f32{0.85, 0.23, 0.42}  // #D93A6A
	x := clamp(v, 0, 1)
	o := x < 0.5 ? a + (b - a) * (x * 2) : b + (c - b) * (x * 2 - 1)
	return Color{o[0], o[1], o[2], 1}
}

// Stable per-dot noise in 0..1.
@(private = "file")
wl_hash01 :: proc(x, y: int) -> f32 {
	h := u32(x) * 374761393 + u32(y) * 668265263
	h = (h ~ (h >> 13)) * 1274126177
	h = h ~ (h >> 16)
	return f32(h & 0xffff) / 65535
}

@(private = "file")
wl_smooth :: proc(x: f32) -> f32 {
	c := clamp(x, 0, 1)
	return c * c * (3 - 2 * c)
}

wl_intro_len :: proc() -> f32 {
	return wl.reduce ? WL_INTRO_REDUCED_LEN : WL_INTRO_LEN
}

// When the page underneath starts to show.
wl_intro_reveal_at :: proc() -> f32 {
	return wl.reduce ? 1.7 : WL_INTRO_DISSOLVE + 0.4
}

// Skipping lands at the start of the dissolve, so it never cuts.
wl_intro_skip :: proc() {
	target := wl.reduce ? f32(1.7) : WL_INTRO_DISSOLVE
	if wl.intro_t < target do wl.intro_t = target
	wl.audio_fade = true
}

// Draws the cover over the page (once the reveal starts) and the dots.
wl_intro_draw :: proc(dl: ^Draw_List, th: ^Theme, w, h, t: f32) {
	bg := th.surfaces[0]
	bg[3] = 1
	reveal := wl_intro_reveal_at()
	veil := 1 - wl_ease_out((t - reveal) / 0.7)
	if veil > 0 {
		c := bg
		c[3] = veil
		draw_rect(dl, Rect{-2, -2, w + 4, h + 4}, c, 0)
	}

	// The grid scales with the window so the dot count stays near 2300.
	s := max(f32(20), math.round(math.sqrt(w * h / 2300)))
	// Small windows: tighten the grid so the mark keeps a margin around it.
	s = max(f32(8), min(s, math.floor(h * 0.62 / f32(WL_MARK_H)), math.floor(w * 0.62 / f32(WL_MARK_W))))
	cols := int(w / s) + 2
	rows := int(h / s) + 2
	ox := (w - f32(cols - 1) * s) * 0.5
	oy := (h - f32(rows - 1) * s) * 0.5
	ccol := cols / 2
	crow := rows / 2
	mx0 := ccol - WL_MARK_W / 2 // mark's top-left cell, centred
	my0 := crow - WL_MARK_H / 2
	cx := ox + f32(ccol) * s
	cy := oy + f32(crow) * s
	maxd := math.sqrt(w * w + h * h) * 0.5
	speed := maxd / 1.25
	band := s * 4.5
	ink := th.text

	for j in 0 ..< rows {
		for i in 0 ..< cols {
			px := ox + f32(i) * s
			py := oy + f32(j) * s
			dx, dy := px - cx, py - cy
			d := math.sqrt(dx * dx + dy * dy)
			dn := d / maxd
			cov := wl_mark_cov(i - mx0, j - my0)
			in_mark := cov > 0
			n := wl_hash01(i, j)

			fa, fr: f32 // field alpha and radius
			ma: f32 // mark progress
			if wl.reduce {
				fa = 0.07 * wl_smooth(t / 0.6)
				fr = s * 0.07
				if in_mark do ma = wl_smooth(t / 0.6)
				out := wl_smooth((t - 1.6) / 0.6)
				fa *= 1 - out
				ma *= 1 - out
			} else {
				// First ring: lights the field as it passes.
				r1 := (t - WL_INTRO_RIPPLE) * speed
				bump := math.exp(-((d - r1) / band) * ((d - r1) / band))
				passed := clamp((r1 - d) / (s * 3), 0, 1)
				// Second, softer ring when the mark locks.
				r2 := (t - WL_INTRO_LOCK) * speed * 1.3
				bump2 := t > WL_INTRO_LOCK ? math.exp(-((d - r2) / band) * ((d - r2) / band)) * 0.4 : 0
				shimmer := 0.02 * math.sin(f32(i + j) * 0.55 - t * 3.2) * wl_smooth((t - WL_INTRO_LOCK) / 0.6)
				fa = 0.075 * passed + 0.5 * bump + 0.28 * bump2 + shimmer
				fr = s * (0.07 + 0.09 * bump + 0.05 * bump2)
				if in_mark {
					t0 := f32(0.95) + 1.0 * wl_mark_order(i - mx0, j - my0) + 0.05 * n
					ma = wl_ease_out((t - t0) / 0.35)
				}
				// Dissolve: the field goes from the middle out, the mark a beat later.
				fout := wl_smooth((t - (WL_INTRO_DISSOLVE + 0.1 + 0.4 * dn)) / 0.35)
				fa *= 1 - fout
				fr *= 1 - 0.5 * fout
				if in_mark {
					mout := wl_ease_out((t - (WL_INTRO_DISSOLVE + 0.22 * n)) / 0.32)
					ma *= 1 - mout
				}
			}
			// Partly covered cells get smaller dots, so the stroke's edge stays smooth.
			full := s * (0.16 + 0.2 * cov)
			a := fa + (1 - fa) * ma
			r := fr + (full - fr) * ma
			if a < 0.01 || r < 0.3 do continue
			col := ink
			if in_mark && !wl.reduce {
				// The ember glow warms the settled dots, after the chord lands.
				warm := 0.55 * wl_smooth((t - WL_INTRO_LOCK - 0.1 - 0.25 * n) / 0.7)
				e := wl_ember(f32(j - my0) / f32(WL_MARK_H - 1))
				for k in 0 ..< 3 do col[k] += (e[k] - col[k]) * warm
			}
			col[3] *= clamp(a, 0, 1)
			draw_rect(dl, Rect{px - r, py - r, r * 2, r * 2}, col, r)
		}
	}
}

// The speaker in the corner during the intro. Muted shows a dotted slash, in the intro's voice.
wl_intro_mute_rect :: proc(w, h: f32) -> Rect {
	return Rect{w - 52, h - 52, 32, 32}
}

wl_intro_draw_mute :: proc(dl: ^Draw_List, th: ^Theme, w, h: f32, a: f32) {
	r := wl_intro_mute_rect(w, h)
	hov := wl.hover_id == WL_ID_MUTE
	if hov do draw_rect(dl, r, Color{th.hover_fill[0], th.hover_fill[1], th.hover_fill[2], th.hover_fill[3] * a}, r.h * 0.5)
	col := hov ? th.text : th.text_muted
	col[3] *= a
	draw_ui_icon(dl, .Volume_Max, r.x + r.w * 0.5, r.y + r.h * 0.5, 14, col)
	if wl.muted {
		for k in 0 ..< 5 {
			f := f32(k) / 4
			x := r.x + 9 + f * 14
			y := r.y + 9 + f * 14
			draw_rect(dl, Rect{x - 1.25, y - 1.25, 2.5, 2.5}, col, 1.25)
		}
	}
}

// ── Sound ────────────────────────────────────────────────────────────────────
// A D major add9 world: bell notes climb with the ripple, a soft pad swells underneath, and a
// strummed chord with a low D lands when the mark locks. A small Schroeder reverb gives it room.

WL_SYNTH_RATE :: 48000
WL_SYNTH_LEN :: f32(5.4)

@(private = "file")
TAU :: f32(math.TAU)

wl_bell :: proc(out: []f32, rate: f32, at, f, gain, pan: f32, decay: f32 = 0.9) {
	start := int(at * rate)
	n := int(decay * 5 * rate)
	gl := gain * math.sqrt(0.5 * (1 - pan))
	gr := gain * math.sqrt(0.5 * (1 + pan))
	for k in 0 ..< n {
		i := start + k
		if i * 2 + 1 >= len(out) do break
		tt := f32(k) / rate
		att := min(1, tt / 0.004)
		v := math.sin(TAU * f * tt) * math.exp(-tt / decay)
		v += 0.22 * math.sin(TAU * f * 2.76 * tt) * math.exp(-tt / (decay * 0.28))
		v += 0.08 * math.sin(TAU * f * 5.4 * tt) * math.exp(-tt / (decay * 0.12))
		v *= att
		out[i * 2] += v * gl
		out[i * 2 + 1] += v * gr
	}
}

@(private = "file")
wl_pad :: proc(out: []f32, rate: f32, f, gain, from, rise, until: f32) {
	n := len(out) / 2
	for i in 0 ..< n {
		tt := f32(i) / rate
		if tt < from do continue
		env := wl_smooth((tt - from) / rise) * (1 - wl_smooth((tt - until) / (WL_SYNTH_LEN - until)))
		if env <= 0 do continue
		x := tt - from
		l := math.sin(TAU * f * 0.9985 * x) + 0.3 * math.sin(TAU * f * 2 * x) + 0.1 * math.sin(TAU * f * 3 * x)
		r := math.sin(TAU * f * 1.0015 * x + 0.7) + 0.3 * math.sin(TAU * f * 2 * x + 0.3) + 0.1 * math.sin(TAU * f * 3 * x)
		out[i * 2] += l * gain * env
		out[i * 2 + 1] += r * gain * env
	}
}

wl_reverb :: proc(out: []f32, rate: f32, wet: f32) {
	n := len(out) / 2
	comb_ms := [2][4]f32{{29.7, 37.1, 41.1, 43.7}, {30.5, 36.3, 40.3, 44.9}}
	for ch in 0 ..< 2 {
		dry := make([]f32, n, context.temp_allocator)
		acc := make([]f32, n, context.temp_allocator)
		for i in 0 ..< n do dry[i] = out[i * 2 + ch]
		for ms in comb_ms[ch] {
			d := int(ms * 0.001 * rate)
			buf := make([]f32, d, context.temp_allocator)
			p := 0
			for i in 0 ..< n {
				y := buf[p]
				buf[p] = dry[i] + y * 0.82
				acc[i] += y * 0.25
				p = (p + 1) % d
			}
		}
		for ms in ([2]f32{5.0, 1.7}) {
			d := int(ms * 0.001 * rate)
			buf := make([]f32, d, context.temp_allocator)
			p := 0
			for i in 0 ..< n {
				x := acc[i]
				y := buf[p] - 0.7 * x
				buf[p] = x + 0.7 * y
				acc[i] = y
				p = (p + 1) % d
			}
		}
		for i in 0 ..< n do out[i * 2 + ch] = dry[i] + acc[i] * wet
	}
}

// Interleaved stereo float32 at SYNTH_RATE. The timings match the dots above.
wl_synth_intro :: proc(allocator := context.allocator) -> []f32 {
	rate := f32(WL_SYNTH_RATE)
	n := int(WL_SYNTH_LEN * rate)
	out := make([]f32, n * 2, allocator)

	D2 :: f32(73.42)
	D3 :: f32(146.83)
	A3 :: f32(220.0)
	D4 :: f32(293.66)
	FS4 :: f32(369.99)
	A4 :: f32(440.0)
	D5 :: f32(587.33)
	E5 :: f32(659.26)
	FS5 :: f32(739.99)
	A5 :: f32(880.0)
	CS6 :: f32(1108.73)
	D6 :: f32(1174.66)

	// Pad under everything.
	wl_pad(out, rate, D3, 0.045, 0.15, 1.9, 3.9)
	wl_pad(out, rate, A3, 0.035, 0.3, 1.9, 3.9)
	wl_pad(out, rate, FS4, 0.018, WL_INTRO_LOCK, 0.4, 3.9)
	// The ripple: four bells climbing, alternating sides.
	ripple := [4]f32{D5, FS5, A5, CS6}
	for f, k in ripple {
		wl_bell(out, rate, 0.32 + f32(k) * 0.27, f, 0.10 - f32(k) * 0.012, k % 2 == 0 ? -0.45 : 0.45, 0.8)
	}
	// The lock: a strummed chord and a low D.
	chord := [4]f32{D4, FS4, A4, E5}
	for f, k in chord {
		wl_bell(out, rate, WL_INTRO_LOCK + f32(k) * 0.018, f, 0.075, -0.3 + f32(k) * 0.2, 1.9)
	}
	wl_bell(out, rate, WL_INTRO_LOCK, D2, 0.16, 0, 2.2)
	// The dissolve: two quiet high notes.
	wl_bell(out, rate, WL_INTRO_DISSOLVE + 0.15, A5, 0.035, 0.5, 0.7)
	wl_bell(out, rate, WL_INTRO_DISSOLVE + 0.42, D6, 0.03, -0.5, 0.7)

	wl_reverb(out, rate, 0.35)

	// Fade the tail, soften peaks, normalise to about -7 dBFS.
	peak: f32 = 0
	for i in 0 ..< n {
		tt := f32(i) / rate
		fade := 1 - wl_smooth((tt - (WL_SYNTH_LEN - 0.8)) / 0.8)
		for ch in 0 ..< 2 {
			v := math.tanh(out[i * 2 + ch] * fade * 1.2)
			out[i * 2 + ch] = v
			peak = max(peak, abs(v))
		}
	}
	if peak > 0 {
		k := 0.45 / peak
		for i in 0 ..< len(out) do out[i] *= k
	}
	free_all(context.temp_allocator)
	return out
}

// 16-bit PCM WAV, for checking the sound outside the app (render mode only).
wl_write_wav :: proc(path: string, samples: []f32, rate: int) -> bool {
	frames := len(samples) / 2
	data := make([]u8, 44 + frames * 4, context.temp_allocator)
	put32 :: proc(b: []u8, at: int, v: u32) {
		b[at] = u8(v)
		b[at + 1] = u8(v >> 8)
		b[at + 2] = u8(v >> 16)
		b[at + 3] = u8(v >> 24)
	}
	put16 :: proc(b: []u8, at: int, v: u16) {
		b[at] = u8(v)
		b[at + 1] = u8(v >> 8)
	}
	copy(data[0:], "RIFF")
	put32(data, 4, u32(36 + frames * 4))
	copy(data[8:], "WAVEfmt ")
	put32(data, 16, 16)
	put16(data, 20, 1)
	put16(data, 22, 2)
	put32(data, 24, u32(rate))
	put32(data, 28, u32(rate * 4))
	put16(data, 32, 4)
	put16(data, 34, 16)
	copy(data[36:], "data")
	put32(data, 40, u32(frames * 4))
	for i in 0 ..< len(samples) {
		v := i16(clamp(samples[i], -1, 1) * 32767)
		put16(data, 44 + i * 2, transmute(u16)v)
	}
	return os.write_entire_file(path, data) == nil
}
