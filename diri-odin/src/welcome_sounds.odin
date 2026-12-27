package diri

import "core:math"

// Small UI sounds in the intro's voice: soft bells in D major, quiet and short. They follow the
// mute button (and the system's, since they go through the normal output). Each play is a little
// detuned so repeats don't sound mechanical, and each sound has a minimum gap so holding an arrow
// key or clicking fast never makes a machine-gun.

Wl_Sfx :: enum {
	Next,   // chapter forward
	Back,   // chapter back
	Toggle, // a choice flips
	Swatch, // a theme swatch is picked
	Tick,   // a demo reaches its moment (the reply arrives)
	Done,
}

@(private = "file")
WL_SFX_GAP := [Wl_Sfx]f32{.Next = 0.09, .Back = 0.09, .Toggle = 0.06, .Swatch = 0.06, .Tick = 1.0, .Done = 1.0}

WL_SFX_VOL := [Wl_Sfx]f32{.Next = 0.5, .Back = 0.45, .Toggle = 0.4, .Swatch = 0.45, .Tick = 0.28, .Done = 0.6}

@(private = "file")
wl_sfx_last: [Wl_Sfx]f32

@(private = "file")
wl_sfx_plays: u32

// Pitch of the nth sound played: within 1.5% of true, a different one each time.
wl_sfx_detune :: proc(n: u32) -> f32 {
	return 1 + (hash_unit(hash_u32(n)) - 0.5) * 0.03
}

// D major pentatonic from D5, for swatches (one note per swatch).
@(private = "file")
WL_PENTA := [7]f32{587.33, 659.26, 739.99, 880.0, 987.77, 1174.66, 1318.51}

// One note per chapter, D5 up the D major scale to F#6 on the last one; Done's D major chord
// then lands under it, so the climb resolves.
WL_SCALE := [10]f32{587.33, 659.26, 739.99, 783.99, 880.0, 987.77, 1108.73, 1174.66, 1318.51, 1479.98}

wl_sfx :: proc(kind: Wl_Sfx, index := 0) {
	if wl.muted || wl.headless do return
	now := f32(g_app.elapsed_sec)
	if now - wl_sfx_last[kind] < WL_SFX_GAP[kind] && wl_sfx_last[kind] > 0 do return
	wl_sfx_last[kind] = now
	wl_sfx_plays += 1
	samples := wl_synth_sfx(kind, index, wl_sfx_detune(wl_sfx_plays), context.temp_allocator)
	_ = diri_os_sfx_play(raw_data(samples), i32(len(samples) / 2), WL_SYNTH_RATE, WL_SFX_VOL[kind])
}

// One sound as interleaved stereo. `detune` multiplies every pitch.
wl_synth_sfx :: proc(kind: Wl_Sfx, index: int, detune: f32, allocator := context.allocator) -> []f32 {
	rate := f32(WL_SYNTH_RATE)
	len_s: f32 = kind == .Done ? 1.4 : 0.15
	out := make([]f32, int(len_s * rate) * 2, allocator)
	D5 :: f32(587.33)
	FS5 :: f32(739.99)
	A5 :: f32(880.0)
	D6 :: f32(1174.66)
	E6 :: f32(1318.51)
	switch kind {
	case .Next:
		// Climbs the D major scale toward the finish: the step below, then this chapter's note.
		k := clamp(index, 1, len(WL_SCALE) - 1)
		wl_bell(out, rate, 0, WL_SCALE[k - 1] * detune, 0.1, -0.15, 0.04)
		wl_bell(out, rate, 0.045, WL_SCALE[k] * detune, 0.15, 0.1, 0.07)
	case .Back:
		k := clamp(index, 0, len(WL_SCALE) - 2)
		wl_bell(out, rate, 0, WL_SCALE[k + 1] * detune, 0.1, 0.15, 0.04)
		wl_bell(out, rate, 0.045, WL_SCALE[k] * detune, 0.15, -0.1, 0.07)
	case .Toggle:
		wl_bell(out, rate, 0, FS5 * detune, 0.16, 0, 0.04)
	case .Swatch:
		wl_bell(out, rate, 0, WL_PENTA[index % len(WL_PENTA)] * detune, 0.16, 0, 0.06)
	case .Tick:
		wl_bell(out, rate, 0, E6 * detune, 0.12, 0.2, 0.025)
	case .Done:
		// The tonic underneath, then the full chord up to where the last chapter left off.
		wl_bell(out, rate, 0, D5 * 0.25 * detune, 0.1, 0, 0.8)
		notes := [5]f32{D5, FS5, A5, D6, 1479.98}
		for f, k in notes do wl_bell(out, rate, f32(k) * 0.06, f * detune, 0.11, -0.3 + f32(k) * 0.15, 0.5)
		wl_bell(out, rate, 0.28, D5 * 0.5 * detune, 0.08, 0, 0.6)
		wl_reverb(out, rate, 0.35)
	}
	// Fade the last 10 ms smoothly so a cut never clicks.
	n := len(out) / 2
	fade := int(0.01 * rate)
	for i in 0 ..< fade {
		k := n - 1 - i
		g := f32(i) / f32(fade)
		gn := g * g * (3 - 2 * g)
		out[k * 2] *= gn
		out[k * 2 + 1] *= gn
	}
	peak: f32
	for v in out do peak = max(peak, abs(v))
	if peak > 0.9 do for &v in out do v *= 0.9 / peak
	_ = math.PI
	return out
}
