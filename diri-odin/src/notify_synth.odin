package diri

import "core:math"
import "core:testing"

// Synthesized agent notification voices at 48 kHz stereo (zero bundled audio assets).
// All six voices share Diri's D-major world (welcome_intro.odin) and separate the three
// agent events along three orthogonal axes so they can be told apart without looking:
//   Finished    — warm grounded two-note cadence in mid register (scales with run duration,
//                 walks gently through D major across consecutive finishes, adds a soft
//                 chord tone when multiple agents settle together)
//   Needs_Input — crisp high-register double tap (A5 · A5, 132 ms apart)
//   Failed      — low, matte damped minor drop (F4 -> D4 + muted D3 body tap)

NOTIFY_SYNTH_RATE :: 48000
NOTIFY_ENV_BINS   :: 32

Notify_Voice :: enum u8 {
	Diri_Glass = 0,
	Rosewood   = 1,
	Pebble     = 2,
	Harp       = 3,
	Celesta    = 4,
	Felt       = 5,
}

Notify_Synth_Params :: struct {
	voice:       Notify_Voice,
	kind:        Alert_Kind,
	run_secs:    f32,  // how long the agent worked (3..300s log-mapped into warmth/weight)
	pan:         f32,  // stereo position (-0.35..+0.35) from split pane
	walk_step:   int,  // 0..3 harmonic walk across consecutive completions
	burst_count: int,  // >= 2 adds a soft harmonic companion tone
	seed:        u32,  // organic micro-drift seed (0 = deterministic, no drift)
}

@(private = "file")
N_TAU :: f64(math.TAU)

@(private = "file")
N_D3  :: f32(146.83)
@(private = "file")
N_A3  :: f32(220.00)
@(private = "file")
N_D4  :: f32(293.66)
@(private = "file")
N_F4  :: f32(349.23)
@(private = "file")
N_FS4 :: f32(369.99)
@(private = "file")
N_A4  :: f32(440.00)
@(private = "file")
N_D5  :: f32(587.33)
@(private = "file")
N_E5  :: f32(659.26)
@(private = "file")
N_FS5 :: f32(739.99)
@(private = "file")
N_A5  :: f32(880.00)

@(private = "file")
Synth_Rng :: struct {
	s: u32,
}

@(private = "file")
synth_rng_next :: proc(r: ^Synth_Rng) -> f32 {
	r.s += 0x6D2B79F5
	t := (r.s ~ (r.s >> 15)) * (1 | r.s)
	t = (t + ((t ~ (t >> 7)) * (61 | t))) ~ t
	return f32(t ~ (t >> 14)) / 4294967296.0
}

// Log-mapped work weight in [0, 1]: 3s -> 0, 45s -> ~0.59, 300s -> 1.
notify_duration_weight :: proc(sec: f32) -> f32 {
	if sec <= 3.0 do return 0
	if sec >= 300.0 do return 1
	return math.ln(sec / 3.0) / math.ln(f32(100.0))
}

@(private = "file")
synth_pan_gains :: proc(pan: f32) -> (gl, gr: f32) {
	p := clamp(pan, -0.9, 0.9)
	return math.sqrt(0.5 * (1 - p)), math.sqrt(0.5 * (1 + p))
}

@(private = "file")
Modal_Partial :: struct {
	ratio:       f32,
	amp:         f32,
	decay_scale: f32,
}

@(private = "file")
Modal_Opts :: struct {
	at:                f32,
	freq:              f32,
	gain:              f32,
	pan:               f32,
	decay:             f32,
	attack:            f32,
	pitch_env:         f32,
	pitch_tau:         f32,
	beat_hz:           f32,
	soft_attack_boost: f32,
}

// Bandpass-shaped physical strike transient (felt / yarn / ceramic / glass tap).
@(private = "file")
synth_strike_noise :: proc(out: []f32, at, freq, q, dur, gain, pan: f32, rng: ^Synth_Rng) {
	rate := f32(NOTIFY_SYNTH_RATE)
	start := int(at * rate)
	n := int(dur * rate)
	if n <= 0 do return
	gl, gr := synth_pan_gains(pan)
	w0 := f32(math.TAU) * min(freq, rate * 0.42) / rate
	alpha := math.sin(w0) / (2 * q)
	a0 := 1 + alpha
	nb0 := alpha / a0
	nb2 := -alpha / a0
	na1 := (-2 * math.cos(w0)) / a0
	na2 := (1 - alpha) / a0

	x1, x2, y1, y2: f32
	frames := len(out) / 2
	for k in 0 ..< n {
		idx := start + k
		if idx >= frames do break
		t := f32(k) / rate
		env := math.sin(min(f32(1), t / (dur * 0.16)) * f32(math.PI) * 0.5) * math.exp(-t / (dur * 0.28))
		x0 := (synth_rng_next(rng) * 2 - 1) * env
		y0 := nb0 * x0 + nb2 * x2 - na1 * y1 - na2 * y2
		x2, x1 = x1, x0
		y2, y1 = y1, y0
		out[idx * 2] += y0 * gain * gl
		out[idx * 2 + 1] += y0 * gain * gr
	}
}

@(private = "file")
synth_modal_note :: proc(out: []f32, opts: Modal_Opts, modes: []Modal_Partial) {
	rate := f64(NOTIFY_SYNTH_RATE)
	inv_rate := 1.0 / rate
	start := int(opts.at * f32(NOTIFY_SYNTH_RATE))
	n := int(max(f32(0.08), opts.decay * 5.2) * f32(NOTIFY_SYNTH_RATE))
	gl, gr := synth_pan_gains(opts.pan)
	frames := len(out) / 2
	mc := min(len(modes), 6)
	ph_l, ph_r: [6]f64

	att_time := opts.attack > 0 ? opts.attack : 0.003
	pitch_tau := opts.pitch_tau > 0 ? opts.pitch_tau : 0.010

	for k in 0 ..< n {
		idx := start + k
		if idx >= frames do break
		t := f32(k) / f32(NOTIFY_SYNTH_RATE)
		att: f32 = t < att_time ? (0.5 - 0.5 * math.cos(f32(math.PI) * t / att_time)) : 1.0
		p_mul: f32 = opts.pitch_env != 0 ? (1 + opts.pitch_env * math.exp(-t / pitch_tau)) : 1.0
		l, r: f32

		for m in 0 ..< mc {
			md := modes[m]
			f_base := f64(opts.freq * md.ratio * p_mul)
			if f_base > rate * 0.44 do continue
			env := math.exp(-t / (opts.decay * md.decay_scale))
			if m == 0 && opts.soft_attack_boost > 0 {
				env *= (1 - opts.soft_attack_boost * math.exp(-t / 0.018))
			}
			b := f64(m == 0 ? opts.beat_hz : opts.beat_hz * 0.5)
			ph_l[m] += N_TAU * (f_base - b * 0.5) * inv_rate
			ph_r[m] += N_TAU * (f_base + b * 0.5) * inv_rate
			amp := md.amp * env
			l += f32(math.sin(ph_l[m])) * amp
			r += f32(math.sin(ph_r[m])) * amp
		}

		s_l := l * att * opts.gain
		s_r := r * att * opts.gain
		out[idx * 2] += s_l * gl
		out[idx * 2 + 1] += s_r * gr
	}
}

// Physically modeled Karplus-Strong plucked string with fractional delay and pick-position comb.
@(private = "file")
synth_pluck_note :: proc(out: []f32, at, freq, gain, pan, brightness, damping, pick_pos, decay: f32, rng: ^Synth_Rng) {
	rate := f32(NOTIFY_SYNTH_RATE)
	start := int(at * rate)
	n := int(decay * 2.2 * rate)
	gl, gr := synth_pan_gains(pan)
	frames := len(out) / 2

	exact_delay := rate / max(freq, 40.0)
	d_int := max(4, int(exact_delay))
	frac := exact_delay - f32(d_int)
	buf := make([]f32, d_int + 2, context.temp_allocator)
	tmp := make([]f32, d_int, context.temp_allocator)

	lp: f32
	exc_a := 0.25 + brightness * 0.55
	mean: f32
	for i in 0 ..< d_int {
		win := math.sin(f32(math.PI) * f32(i) / f32(d_int))
		raw := (synth_rng_next(rng) * 2 - 1) * (0.35 + 0.65 * win)
		lp += exc_a * (raw - lp)
		buf[i] = lp
		mean += lp
	}
	mean /= f32(d_int)
	for i in 0 ..< d_int {
		buf[i] -= mean
		tmp[i] = buf[i]
	}

	comb_shift := max(1, int(f32(d_int) * pick_pos))
	for i in 0 ..< d_int {
		buf[i] = tmp[i] - 0.65 * tmp[(i - comb_shift + d_int) % d_int]
	}

	p := 0
	filt: f32
	loop_a := 0.18 + brightness * 0.45
	body_ph1, body_ph2: f64
	inv_rate := 1.0 / f64(NOTIFY_SYNTH_RATE)

	for k in 0 ..< n {
		idx := start + k
		if idx >= frames do break
		t := f32(k) / rate
		p_next := (p + 1) % d_int
		y := buf[p] * (1 - frac) + buf[p_next] * frac
		filt += loop_a * (y - filt)
		tail := math.exp(-t / (decay * 1.15))
		buf[p] = filt * damping
		p = p_next

		att := min(f32(1), t / 0.0025)
		body_ph1 += N_TAU * 195.0 * inv_rate
		body_ph2 += N_TAU * 390.0 * inv_rate
		body := (f32(math.sin(body_ph1)) * 0.09 + f32(math.sin(body_ph2)) * 0.04) * math.exp(-t / 0.045)
		v := (y * tail + body) * att * gain
		out[idx * 2] += v * gl
		out[idx * 2 + 1] += v * gr
	}
}

@(private = "file")
Voice_Note_Opts :: struct {
	at:      f32,
	freq:    f32,
	gain:    f32,
	pan:     f32,
	decay:   f32,
	weight:  f32,
	bright:  f32,
	damped:  bool,
	crisp:   bool,
	beat_hz: f32,
}

@(private = "file")
synth_voice_note :: proc(out: []f32, voice: Notify_Voice, o: Voice_Note_Opts, rng: ^Synth_Rng) {
	switch voice {
	case .Diri_Glass:
		d := o.decay * (o.damped ? 0.52 : 1.0)
		att: f32 = o.damped ? 0.004 : (o.crisp ? 0.0014 : 0.0028)
		beat := o.beat_hz > 0 ? o.beat_hz : (o.damped ? 0.15 : 0.45)
		if o.damped {
			modes := [3]Modal_Partial{{1.0, 1.0, 1.0}, {2.0, 0.11, 0.40}, {2.756, 0.06, 0.20}}
			synth_modal_note(out, {at = o.at, freq = o.freq, gain = o.gain, pan = o.pan, decay = d, attack = att, pitch_env = 0.005, pitch_tau = 0.010, beat_hz = beat}, modes[:])
		} else if o.crisp {
			modes := [5]Modal_Partial{
				{1.0, 1.0, 1.0},
				{2.0, 0.28 * o.bright, 0.48},
				{2.756, 0.22 * o.bright, 0.26},
				{4.07, 0.08 * o.bright, 0.14},
				{5.404, 0.04 * o.bright, 0.07},
			}
			synth_modal_note(out, {at = o.at, freq = o.freq, gain = o.gain, pan = o.pan, decay = d, attack = att, pitch_env = 0.009, pitch_tau = 0.006, beat_hz = beat}, modes[:])
		} else {
			modes := [5]Modal_Partial{
				{1.0, 1.0, 1.0},
				{2.0, 0.22 * o.bright, 0.56},
				{2.756, 0.14 * o.bright, 0.28},
				{4.07, 0.042 * o.bright, 0.15},
				{5.404, 0.020 * o.bright, 0.08},
			}
			synth_modal_note(out, {at = o.at, freq = o.freq, gain = o.gain, pan = o.pan, decay = d, attack = att, pitch_env = 0.005, pitch_tau = 0.010, beat_hz = beat}, modes[:])
		}
		tap_f := o.crisp ? min(f32(5600), o.freq * 4.2) : min(f32(4400), o.freq * 3.5)
		tap_g: f32 = o.damped ? 0.07 : (o.crisp ? 0.19 : 0.12)
		synth_strike_noise(out, o.at, tap_f, o.crisp ? 3.2 : 2.2, o.crisp ? 0.006 : 0.0085, o.gain * tap_g, o.pan, rng)

	case .Rosewood:
		d := o.decay * (o.damped ? 0.42 : (o.crisp ? 0.55 : 0.72))
		if o.damped {
			modes := [2]Modal_Partial{{1.0, 1.0, 1.0}, {3.98, 0.08, 0.18}}
			synth_modal_note(out, {at = o.at, freq = o.freq, gain = o.gain * 1.1, pan = o.pan, decay = d, attack = 0.002, pitch_env = 0.008, pitch_tau = 0.007}, modes[:])
		} else {
			modes := [3]Modal_Partial{{1.0, 1.0, 1.0}, {3.98, 0.20 * o.bright, 0.24}, {9.15, 0.045 * o.bright, 0.08}}
			synth_modal_note(out, {at = o.at, freq = o.freq, gain = o.gain * 1.1, pan = o.pan, decay = d, attack = 0.002, pitch_env = 0.008, pitch_tau = 0.007, soft_attack_boost = o.crisp ? 0.08 : 0.22}, modes[:])
		}
		synth_strike_noise(out, o.at, min(f32(2600), o.freq * 2.1), o.crisp ? 2.2 : 1.6, o.crisp ? 0.009 : 0.012, o.gain * 0.22, o.pan, rng)

	case .Pebble:
		d := o.decay * (o.damped ? 0.20 : 0.26)
		if o.damped {
			modes := [2]Modal_Partial{{1.0, 1.0, 1.0}, {1.88, 0.18, 0.35}}
			synth_modal_note(out, {at = o.at, freq = o.freq * 1.25, gain = o.gain * 1.05, pan = o.pan, decay = d, attack = 0.0012, pitch_env = 0.018, pitch_tau = 0.011}, modes[:])
		} else {
			modes := [3]Modal_Partial{{1.0, 1.0, 1.0}, {2.34, 0.22 * o.bright, 0.32}, {3.87, 0.08 * o.bright, 0.14}}
			synth_modal_note(out, {at = o.at, freq = o.freq * 1.25, gain = o.gain * 1.05, pan = o.pan, decay = d, attack = 0.0012, pitch_env = -0.028, pitch_tau = 0.011}, modes[:])
		}
		synth_strike_noise(out, o.at, o.damped ? 1400 : 3900, 3.2, 0.0055, o.gain * 0.32, o.pan, rng)

	case .Harp:
		br: f32 = o.damped ? 0.22 : (o.crisp ? 0.62 + 0.16 * o.bright : 0.48 + 0.18 * o.bright)
		dmp: f32 = o.damped ? 0.986 : (0.9945 + o.weight * 0.0022)
		pick: f32 = o.damped ? 0.42 : (o.crisp ? 0.18 : 0.23)
		dec := o.decay * (o.damped ? 0.42 : (o.crisp ? 0.85 : 1.05))
		synth_pluck_note(out, o.at, o.freq, o.gain * 1.35, o.pan, br, dmp, pick, dec, rng)

	case .Celesta:
		d := o.decay * (o.damped ? 0.48 : (o.crisp ? 0.82 : 1.08))
		beat := o.beat_hz > 0 ? o.beat_hz : (o.damped ? 0.2 : 0.72)
		if o.damped {
			modes := [2]Modal_Partial{{1.0, 1.0, 1.0}, {2.0, 0.16, 0.45}}
			synth_modal_note(out, {at = o.at, freq = o.freq, gain = o.gain, pan = o.pan, decay = d, attack = 0.0018, pitch_env = 0.004, pitch_tau = 0.006, beat_hz = beat}, modes[:])
		} else {
			modes := [4]Modal_Partial{{1.0, 1.0, 1.0}, {2.0, 0.26 * o.bright, 0.65}, {3.0, 0.08 * o.bright, 0.35}, {6.27, 0.11 * o.bright, 0.065}}
			synth_modal_note(out, {at = o.at, freq = o.freq, gain = o.gain, pan = o.pan, decay = d, attack = 0.0018, pitch_env = 0.004, pitch_tau = 0.006, beat_hz = beat}, modes[:])
		}
		synth_strike_noise(out, o.at, 5400, 3.0, 0.005, o.gain * (o.damped ? 0.06 : 0.12), o.pan, rng)

	case .Felt:
		d := o.decay * (o.damped ? 0.45 : (o.crisp ? 0.72 : 0.95))
		stretch :: proc(n: f32) -> f32 {
			return n * math.sqrt(1 + 0.00028 * n * n)
		}
		if o.damped {
			modes := [3]Modal_Partial{{1.0, 1.0, 1.0}, {stretch(2), 0.20, 0.48}, {stretch(3), 0.05, 0.24}}
			synth_modal_note(out, {at = o.at, freq = o.freq, gain = o.gain * 1.08, pan = o.pan, decay = d, attack = 0.0055, pitch_env = 0.003, pitch_tau = 0.016, beat_hz = 0.28}, modes[:])
		} else {
			modes := [5]Modal_Partial{
				{1.0, 1.0, 1.0},
				{stretch(2), 0.36 * o.bright, 0.68},
				{stretch(3), 0.14 * o.bright, 0.44},
				{stretch(4), 0.055 * o.bright, 0.28},
				{stretch(5), 0.022 * o.bright, 0.16},
			}
			synth_modal_note(out, {at = o.at, freq = o.freq, gain = o.gain * 1.08, pan = o.pan, decay = d, attack = o.crisp ? 0.0035 : 0.0055, pitch_env = 0.003, pitch_tau = 0.016, beat_hz = 0.28}, modes[:])
		}
		synth_strike_noise(out, o.at, o.crisp ? 820 : 540, 1.1, 0.016, o.gain * 0.28, o.pan, rng)
	}
}

// Warm studio room: 4 stereo early reflections + 4 lowpass-damped Schroeder combs + 2 allpasses.
@(private = "file")
synth_room :: proc(out: []f32, wet, damp, decay_fb: f32) {
	if wet <= 0.001 do return
	n := len(out) / 2
	rate := f32(NOTIFY_SYNTH_RATE)

	ER :: struct { sec, gain: f32 }
	er_l := [4]ER{{0.0068, 0.22}, {0.0119, 0.16}, {0.0173, 0.11}, {0.0211, 0.07}}
	er_r := [4]ER{{0.0079, 0.21}, {0.0131, 0.15}, {0.0161, 0.11}, {0.0227, 0.07}}
	// Balanced across D5 (1.70 ms period) so neither channel biases stereo panning.
	comb_ms := [2][4]f32{{24.9, 30.6, 36.6, 42.6}, {25.5, 31.4, 37.4, 43.5}}

	orig_l := make([]f32, n, context.temp_allocator)
	orig_r := make([]f32, n, context.temp_allocator)
	for i in 0 ..< n {
		orig_l[i] = out[i * 2]
		orig_r[i] = out[i * 2 + 1]
	}

	for ch in 0 ..< 2 {
		dry := ch == 0 ? orig_l : orig_r
		cross := ch == 0 ? orig_r : orig_l
		er := ch == 0 ? er_l : er_r
		acc := make([]f32, n, context.temp_allocator)

		for tap in er {
			d := int(tap.sec * rate)
			for i in d ..< n {
				acc[i] += (dry[i - d] * 0.75 + cross[i - d] * 0.25) * tap.gain
			}
		}

		for ms in comb_ms[ch] {
			d := int(ms * 0.001 * rate)
			buf := make([]f32, d, context.temp_allocator)
			p := 0
			lp: f32
			for i in 0 ..< n {
				y := buf[p]
				lp += damp * (y - lp)
				buf[p] = dry[i] * 0.8 + cross[i] * 0.2 + lp * decay_fb
				acc[i] += y * 0.22
				p = (p + 1) % d
			}
		}

		for ms in ([2]f32{4.7, 1.9}) {
			d := int(ms * 0.001 * rate)
			buf := make([]f32, d, context.temp_allocator)
			p := 0
			for i in 0 ..< n {
				x := acc[i]
				y := buf[p] - 0.62 * x
				buf[p] = x + 0.62 * y
				acc[i] = y
				p = (p + 1) % d
			}
		}

		for i in 0 ..< n do out[i * 2 + ch] = dry[i] + acc[i] * wet
	}
}

// 28 Hz DC blocker, smooth 18 ms tail fade, soft ceiling normalization.
@(private = "file")
synth_finalize :: proc(out: []f32, target_peak: f32) {
	n := len(out) / 2
	R :: f32(0.9963)
	for ch in 0 ..< 2 {
		x1, y1: f32
		for i in 0 ..< n {
			x := out[i * 2 + ch]
			y := x - x1 + R * y1
			x1 = x
			y1 = y
			out[i * 2 + ch] = y
		}
	}
	fade := min(n, NOTIFY_SYNTH_RATE * 18 / 1000)
	for i in 0 ..< fade {
		k := n - 1 - i
		g := f32(i) / f32(fade)
		s := g * g * (3 - 2 * g)
		out[k * 2] *= s
		out[k * 2 + 1] *= s
	}
	peak: f32
	for v in out do peak = max(peak, abs(v))
	if peak > 1e-6 {
		scale := min(f32(1.4), target_peak / peak)
		norm := target_peak / math.tanh(target_peak * 1.08)
		for &v in out do v = math.tanh(v * scale * 1.08) * norm
	}
}

@(private = "file")
Walk_Voicing :: struct {
	a, b, sub, burst: f32,
}

@(private = "file")
NOTIFY_WALK_VOICINGS := [4]Walk_Voicing{
	{N_A4, N_D5, N_D4, N_FS5},  // A4 -> D5 (home tonic)
	{N_D5, N_FS5, N_D4, N_A5},  // D5 -> F#5 (warm major 3rd)
	{N_A4, N_FS5, N_D4, N_D5},  // A4 -> F#5 (open 6th)
	{N_FS5, N_D5, N_D4, N_A4},  // F#5 -> D5 (gentle settle home)
}

// Synthesizes one notification into interleaved stereo float32 PCM at NOTIFY_SYNTH_RATE.
// Returns the PCM buffer and its duration in seconds.
notify_synth_render :: proc(p: Notify_Synth_Params, allocator := context.temp_allocator) -> (pcm: []f32, duration: f32) {
	if p.kind == .None do return nil, 0
	drift := p.seed != 0
	rng := Synth_Rng{s = p.seed != 0 ? p.seed : 0xA53C9E21}
	w := notify_duration_weight(p.run_secs)
	pd: f32 = drift ? (1 + (synth_rng_next(&rng) - 0.5) * 0.011) : 1.0
	bd: f32 = drift ? (0.93 + synth_rng_next(&rng) * 0.14) : 1.0
	td: f32 = drift ? ((synth_rng_next(&rng) - 0.5) * 0.006) : 0.0

	is_short := p.voice == .Pebble
	#partial switch p.kind {
	case .Finished:
		duration = is_short ? (0.44 + w * 0.14) : (0.72 + w * 0.34)
	case .Needs_Input:
		duration = is_short ? 0.42 : 0.64
	case .Failed:
		duration = is_short ? 0.40 : 0.60
	}

	frames := int(duration * f32(NOTIFY_SYNTH_RATE))
	out := make([]f32, frames * 2, allocator)
	pan := clamp(p.pan, -0.35, 0.35)

	#partial switch p.kind {
	case .Finished:
		// Grounded Cadence: warm mid-register 2-note resolution that scales with run duration.
		step := ((p.walk_step % len(NOTIFY_WALK_VOICINGS)) + len(NOTIFY_WALK_VOICINGS)) % len(NOTIFY_WALK_VOICINGS)
		v := NOTIFY_WALK_VOICINGS[step]
		gap := (is_short ? f32(0.058) : f32(0.072)) + w * 0.026 + td
		base_dec := 0.16 + w * 0.13
		land_dec := 0.28 + w * 0.22

		synth_voice_note(out, p.voice, {
			at = 0.008, freq = v.a * pd, gain = 0.44, pan = pan - 0.10,
			decay = base_dec, weight = w, bright = bd * 0.85,
		}, &rng)
		synth_voice_note(out, p.voice, {
			at = 0.008 + gap, freq = v.b * pd, gain = 0.70, pan = pan + 0.08,
			decay = land_dec, weight = w, bright = bd * (0.94 - w * 0.12),
		}, &rng)

		// Longer runs land with a subtle muted octave shadow underneath.
		if w > 0.25 {
			sub_g := (is_short ? f32(0.05) : f32(0.08)) + ((w - 0.25) / 0.75) * (is_short ? f32(0.11) : f32(0.22))
			synth_voice_note(out, p.voice, {
				at = 0.008 + gap + 0.005, freq = v.sub * pd, gain = sub_g, pan = pan * 0.5,
				decay = land_dec * 1.15, weight = w, bright = 0.45, damped = true,
			}, &rng)
		}

		// Multi-agent burst: soft companion harmonic note panned across.
		if p.burst_count >= 2 {
			b_pan := -pan * 0.4 + (pan >= 0 ? f32(-0.18) : f32(0.18))
			synth_voice_note(out, p.voice, {
				at = 0.008 + gap + (is_short ? f32(0.036) : f32(0.044)),
				freq = v.burst * pd, gain = 0.36, pan = b_pan,
				decay = land_dec * 0.92, weight = w, bright = bd * 0.90,
			}, &rng)
		}

		wet := is_short ? (0.09 + w * 0.05) : (0.20 + w * 0.12)
		synth_room(out, wet, 0.42, 0.70)
		synth_finalize(out, 0.50)

	case .Needs_Input:
		// Double Tap: two light, crisp high-register taps (A5 · A5, 132 ms apart).
		gap := (is_short ? f32(0.118) : f32(0.132)) + td
		synth_voice_note(out, p.voice, {
			at = 0.008, freq = N_A5 * pd, gain = 0.46, pan = pan - 0.06,
			decay = 0.105, weight = 0.15, bright = bd * 1.08, crisp = true, beat_hz = 0.25,
		}, &rng)
		synth_voice_note(out, p.voice, {
			at = 0.008 + gap, freq = N_A5 * 1.003 * pd, gain = 0.66, pan = pan + 0.08,
			decay = 0.165, weight = 0.20, bright = bd * 1.18, crisp = true, beat_hz = 0.55,
		}, &rng)

		synth_room(out, is_short ? 0.08 : 0.14, 0.52, 0.62)
		synth_finalize(out, 0.46)

	case .Failed:
		// Damped Drop: calm low minor descent (F4 -> D4) + muted D3 body tap.
		gap := (is_short ? f32(0.082) : f32(0.095)) + td
		f1 := is_short ? N_F4 * 0.85 : N_F4
		f2 := is_short ? N_D4 * 0.85 : N_D4

		synth_voice_note(out, p.voice, {
			at = 0.008, freq = f1 * pd, gain = 0.52, pan = pan + 0.06,
			decay = 0.15, weight = 0.2, bright = 0.55, damped = true,
		}, &rng)
		synth_voice_note(out, p.voice, {
			at = 0.008 + gap, freq = f2 * pd, gain = 0.70, pan = pan - 0.06,
			decay = 0.22, weight = 0.3, bright = 0.48, damped = true,
		}, &rng)
		low_mode := [1]Modal_Partial{{1.0, 1.0, 1.0}}
		synth_modal_note(out, {
			at = 0.008 + gap, freq = N_D3 * pd, gain = 0.28, pan = pan * 0.4,
			decay = 0.12, attack = 0.003, pitch_env = 0.022, pitch_tau = 0.015,
		}, low_mode[:])

		synth_room(out, is_short ? 0.06 : 0.10, 0.30, 0.55)
		synth_finalize(out, 0.54)
	}

	return out, duration
}

// Something came from the phone (phone_hand.odin): two soft knocks a fifth apart, low and damped, the
// second a little fuller. Lower and quieter than Needs_Input's taps, and it rises where Failed drops.
NOTIFY_KNOCK_GAP :: f32(0.105)

notify_synth_knock :: proc(voice: Notify_Voice, pan: f32, allocator := context.temp_allocator) -> (pcm: []f32, duration: f32) {
	duration = 0.46
	out := make([]f32, int(duration * f32(NOTIFY_SYNTH_RATE)) * 2, allocator)
	rng := Synth_Rng{s = 0xA53C9E21}
	p := clamp(pan, -0.35, 0.35)
	synth_voice_note(out, voice, {at = 0.008, freq = N_D4, gain = 0.44, pan = p, decay = 0.09, weight = 0.2, bright = 0.5, damped = true}, &rng)
	synth_voice_note(out, voice, {at = 0.008 + NOTIFY_KNOCK_GAP, freq = N_A4, gain = 0.56, pan = p, decay = 0.12, weight = 0.2, bright = 0.5, damped = true}, &rng)
	synth_room(out, 0.08, 0.30, 0.55)
	synth_finalize(out, 0.24)
	return out, duration
}

// Downsamples stereo PCM into normalized [0..1] RMS bins for audio-reactive UI previews.
notify_synth_envelope :: proc(pcm: []f32, out_bins: []f32) {
	bins := len(out_bins)
	if bins == 0 do return
	for i in 0 ..< bins do out_bins[i] = 0
	frames := len(pcm) / 2
	if frames == 0 do return
	step := max(1, frames / bins)
	max_v: f32
	for b in 0 ..< bins {
		start := b * step
		end := min(frames, start + step)
		sum: f32
		for i in start ..< end {
			l := pcm[i * 2]
			r := pcm[i * 2 + 1]
			sum += l * l + r * r
		}
		rms := math.sqrt(sum / f32(max(1, (end - start) * 2)))
		out_bins[b] = rms
		if rms > max_v do max_v = rms
	}
	if max_v > 1e-6 {
		inv := 1.0 / max_v
		for i in 0 ..< bins do out_bins[i] *= inv
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_notify_synth_all_voices_and_kinds :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for voice in Notify_Voice {
		for kind in ([]Alert_Kind{.Finished, .Needs_Input, .Failed}) {
			pcm, dur := notify_synth_render({voice = voice, kind = kind, run_secs = 45, seed = 42}, context.temp_allocator)
			testing.expect(t, len(pcm) > 0 && dur > 0.3, "non-empty PCM")
			peak: f32
			nan_found := false
			for s in pcm {
				if math.is_nan(s) || math.is_inf(s, 0) do nan_found = true
				peak = max(peak, abs(s))
			}
			testing.expect(t, !nan_found, "no NaN/Inf samples")
			testing.expect(t, peak > 0.1 && peak <= 0.65, "clean bounded loudness")
			// Tail must fade smoothly to zero (no click on buffer end).
			n := len(pcm)
			testing.expect(t, abs(pcm[n - 2]) < 0.005 && abs(pcm[n - 1]) < 0.005, "click-free tail")
		}
	}
}

@(test)
test_notify_synth_adaptive_properties :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Longer run produces a longer, warmer sound than a quick 4s reply.
	short_pcm, short_dur := notify_synth_render({voice = .Diri_Glass, kind = .Finished, run_secs = 4}, context.temp_allocator)
	long_pcm, long_dur := notify_synth_render({voice = .Diri_Glass, kind = .Finished, run_secs = 240}, context.temp_allocator)
	testing.expect(t, long_dur > short_dur + 0.15, "deep run lasts longer than quick reply")
	testing.expect(t, len(long_pcm) > len(short_pcm), "deep run has more frames")

	// 2. Split-pane pan shifts stereo energy to the corresponding channel.
	left_pcm, _ := notify_synth_render({voice = .Diri_Glass, kind = .Finished, run_secs = 30, pan = -0.32}, context.temp_allocator)
	right_pcm, _ := notify_synth_render({voice = .Diri_Glass, kind = .Finished, run_secs = 30, pan = 0.32}, context.temp_allocator)
	energy :: proc(pcm: []f32) -> (el, er: f64) {
		for i := 0; i < len(pcm); i += 2 {
			el += f64(pcm[i]) * f64(pcm[i])
			er += f64(pcm[i + 1]) * f64(pcm[i + 1])
		}
		return
	}
	ll, lr := energy(left_pcm)
	rl, rr := energy(right_pcm)
	testing.expectf(t, ll > lr, "left pan has more left energy (ll=%v lr=%v)", ll, lr)
	testing.expectf(t, rr > rl, "right pan has more right energy (rl=%v rr=%v)", rl, rr)

	// 3. Harmonic walk steps produce distinct waveforms.
	w0, _ := notify_synth_render({voice = .Diri_Glass, kind = .Finished, run_secs = 30, walk_step = 0}, context.temp_allocator)
	w1, _ := notify_synth_render({voice = .Diri_Glass, kind = .Finished, run_secs = 30, walk_step = 1}, context.temp_allocator)
	diff: f64
	for i in 0 ..< min(len(w0), len(w1)) do diff += abs(f64(w0[i] - w1[i]))
	testing.expect(t, diff > 10.0, "walk step 0 and 1 differ")

	// 4. Multi-agent burst adds extra energy vs single completion.
	b1, _ := notify_synth_render({voice = .Diri_Glass, kind = .Finished, run_secs = 45, burst_count = 1}, context.temp_allocator)
	b3, _ := notify_synth_render({voice = .Diri_Glass, kind = .Finished, run_secs = 45, burst_count = 3}, context.temp_allocator)
	bdiff: f64
	for i in 0 ..< min(len(b1), len(b3)) do bdiff += abs(f64(b1[i] - b3[i]))
	testing.expect(t, bdiff > 5.0, "burst adds companion chord")

	// 5. RMS envelope extraction normalizes cleanly to [0, 1] with peak 1.
	env: [NOTIFY_ENV_BINS]f32
	notify_synth_envelope(short_pcm, env[:])
	env_max: f32
	for v in env {
		testing.expect(t, v >= 0 && v <= 1.001, "envelope bin in [0, 1]")
		env_max = max(env_max, v)
	}
	testing.expect(t, env_max > 0.99, "envelope peak normalized to 1")
}
