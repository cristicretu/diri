package diri

import "core:math"
import "core:os"

// The first launch: diri.sh's ribbon (welcome_ribbon.odin) drops in from the top of the window,
// loops into the d and runs out past the right edge, its tail landing with the chord. Then the
// arrival (welcome_arrive.odin) carries it to the composer box. Any key or click skips straight
// to the app. Reduce Motion gets the finished ribbon faded in. The sound is synthesized here,
// nothing is bundled.

WL_INTRO_LOCK :: f32(2.3) // the tail is written; the chord lands
WL_INTRO_DISSOLVE :: f32(3.55)

wl_ease_out :: proc(x: f32) -> f32 {
	c := clamp(x, 0, 1)
	return 1 - (1 - c) * (1 - c) * (1 - c)
}

wl_smooth :: proc(x: f32) -> f32 {
	c := clamp(x, 0, 1)
	return c * c * (3 - 2 * c)
}

// Skipping goes straight to the app: the rows are simply there.
wl_intro_skip :: proc() {
	wl.intro_on = false
	wl.audio_fade = true
}

// The cover over the app and the ribbon on it.
wl_intro_draw :: proc(dl: ^Draw_List, th: ^Theme, w, h, t: f32, draw_veil := true) {
	bg := th.surfaces[0]
	bg[3] = 1
	if draw_veil do draw_rect(dl, Rect{-2, -2, w + 4, h + 4}, bg, 0)
	if wl.reduce {
		rib_draw_intro(dl, w, h, 0, from = -1, dur = 0.5)
		bg[3] = 1 - wl_smooth(t / 0.6)
		if bg[3] > 0 do draw_rect(dl, Rect{-2, -2, w + 4, h + 4}, bg, 0)
		return
	}
	rib_draw_intro(dl, w, h, t)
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
		att: f32 = tt < 0.004 ? (0.5 - 0.5 * math.cos(f32(math.PI) * tt / 0.004)) : 1.0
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
	dry := make([]f32, n)
	acc := make([]f32, n)
	defer {
		delete(dry)
		delete(acc)
	}
	for ch in 0 ..< 2 {
		for i in 0 ..< n {
			dry[i] = out[i * 2 + ch]
			acc[i] = 0
		}
		for ms in comb_ms[ch] {
			d := int(ms * 0.001 * rate)
			buf := make([]f32, d)
			p := 0
			for i in 0 ..< n {
				y := buf[p]
				buf[p] = dry[i] + y * 0.82
				acc[i] += y * 0.25
				p = (p + 1) % d
			}
			delete(buf)
		}
		for ms in ([2]f32{5.0, 1.7}) {
			d := int(ms * 0.001 * rate)
			buf := make([]f32, d)
			p := 0
			for i in 0 ..< n {
				x := acc[i]
				y := buf[p] - 0.7 * x
				buf[p] = x + 0.7 * y
				acc[i] = y
				p = (p + 1) % d
			}
			delete(buf)
		}
		for i in 0 ..< n do out[i * 2 + ch] = dry[i] + acc[i] * wet
	}
}

// Interleaved stereo float32 at SYNTH_RATE. The timings match the ribbon: bells as it comes down, the chord as its tail lands.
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
