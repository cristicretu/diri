package diri

import "core:math"
import "core:testing"

when ODIN_OS == .Darwin {
	foreign import welcome_audio_test_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign welcome_audio_test_lib {
		diri_os_wl_audio_test_reset   :: proc() ---
		diri_os_wl_audio_test_enqueue :: proc(samples: [^]f32, frames: i32, volume: f32, is_intro: bool, preroll_frames: i32) -> bool ---
		diri_os_wl_audio_test_render  :: proc(out_l, out_r: [^]f32, frames: i32, rate: f64) -> bool ---
	}
}

@(private = "file")
Wl_Pcm_Stats :: struct {
	frames:    int,
	nonzero:   int,
	nans:      int,
	peak:      f32,
	max_step:  f32,
	max_d2:    f32,
	first_abs: f32,
	last_abs:  f32,
}

@(private = "file")
wl_analyze_pcm :: proc(samples: []f32) -> Wl_Pcm_Stats {
	st: Wl_Pcm_Stats
	st.frames = len(samples) / 2
	if st.frames == 0 do return st
	st.first_abs = max(abs(samples[0]), abs(samples[1]))
	st.last_abs = max(abs(samples[len(samples) - 2]), abs(samples[len(samples) - 1]))
	for ch in 0 ..< 2 {
		for i in 0 ..< st.frames {
			v := samples[i * 2 + ch]
			if math.is_nan(v) || math.is_inf(v, 0) {
				st.nans += 1
				continue
			}
			if v != 0 do st.nonzero += 1
			av := abs(v)
			if av > st.peak do st.peak = av
			if i >= 1 {
				d1 := abs(v - samples[(i - 1) * 2 + ch])
				if d1 > st.max_step do st.max_step = d1
			}
			if i >= 2 {
				d2 := abs(v - 2 * samples[(i - 1) * 2 + ch] + samples[(i - 2) * 2 + ch])
				if d2 > st.max_d2 do st.max_d2 = d2
			}
		}
	}
	return st
}

// Regression: wl_synth_intro used to call free_all(context.temp_allocator) before returning,
// zeroing block-0 output or freeing block-1 output (UAF garbage -> crackling) when called with
// context.temp_allocator.
@(test)
wl_test_intro_synth_preserves_temp_allocator :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Empty temp allocator: output must stay intact and clean, and prior temp data survives.
	free_all(context.temp_allocator)
	sentinel := make([]u32, 16, context.temp_allocator)
	for &v, i in sentinel do v = u32(0xCAFE0000 + i)

	intro_tmp := wl_synth_intro(context.temp_allocator)
	st_tmp := wl_analyze_pcm(intro_tmp)
	testing.expect(t, st_tmp.nonzero > 400_000, "intro(temp_allocator) must not be wiped to zeros")
	testing.expect(t, st_tmp.nans == 0, "intro must have no NaN/Inf")
	testing.expect(t, st_tmp.peak > 0.40 && st_tmp.peak <= 0.46, "intro normalized near -7 dBFS")
	testing.expect(t, st_tmp.max_d2 < 0.02, "intro must have no click discontinuities")
	testing.expect(t, st_tmp.last_abs < 0.001, "intro tail fades to zero")
	for v, i in sentinel {
		testing.expect_value(t, v, u32(0xCAFE0000 + i))
	}

	// 2. Temp allocator with >2 MB already used (forces spill to block 1): output must still be valid.
	free_all(context.temp_allocator)
	pad := make([]u8, 2_200_000, context.temp_allocator)
	pad[0] = 0x5A
	pad[len(pad) - 1] = 0xA5

	intro_spill := wl_synth_intro(context.temp_allocator)
	st_spill := wl_analyze_pcm(intro_spill)
	testing.expect(t, st_spill.nonzero > 400_000, "spilled intro must not be freed/corrupted")
	testing.expect(t, st_spill.nans == 0 && st_spill.peak > 0.40, "spilled intro stays intact")
	testing.expect_value(t, pad[0], u8(0x5A))
	testing.expect_value(t, pad[len(pad) - 1], u8(0xA5))
}

@(test)
wl_test_sfx_waveforms_click_free :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for kind in Wl_Sfx {
		for idx in 0 ..< 10 {
			s := wl_synth_sfx(kind, idx, 1.015, context.temp_allocator)
			st := wl_analyze_pcm(s)
			testing.expect(t, st.nonzero > 0, "sfx non-empty")
			testing.expect(t, st.nans == 0, "sfx no NaN/Inf")
			testing.expect(t, st.peak > 0.05 && st.peak <= 0.901, "sfx bounded peak")
			testing.expect(t, st.first_abs < 0.0001, "sfx starts at zero")
			testing.expect(t, st.last_abs < 0.001, "sfx fades cleanly to zero")
			testing.expect(t, st.max_d2 < 0.03, "sfx has no abrupt clicks")
			free_all(context.temp_allocator)
		}
	}
}

when ODIN_OS == .Darwin {
	@(test)
	wl_test_macos_mixer_click_free :: proc(t: ^testing.T) {
		defer diri_os_wl_audio_test_reset()
		defer free_all(context.temp_allocator)
		rate := f64(WL_SYNTH_RATE)

		// Generate a smooth 440 Hz stereo sine wave (0.2s = 9600 frames) at 0.5 amplitude.
		frames := 9600
		sine := make([]f32, frames * 2, context.temp_allocator)
		for i in 0 ..< frames {
			v := 0.5 * math.sin(f32(math.TAU) * 440.0 * f32(i) / f32(rate))
			sine[i * 2] = v
			sine[i * 2 + 1] = v
		}

		// 1. Cold-start pre-roll silence (1200 frames) must be pure zero before audio starts.
		diri_os_wl_audio_test_reset()
		testing.expect(t, diri_os_wl_audio_test_enqueue(raw_data(sine), i32(frames), 1.0, true, 1200))
		out_l := make([]f32, 2048, context.temp_allocator)
		out_r := make([]f32, 2048, context.temp_allocator)
		_ = diri_os_wl_audio_test_render(raw_data(out_l), raw_data(out_r), 2048, rate)
		for i in 0 ..< 1200 {
			testing.expect_value(t, out_l[i], f32(0))
			testing.expect_value(t, out_r[i], f32(0))
		}
		pre_peak: f32
		for i in 1200 ..< 2048 do pre_peak = max(pre_peak, abs(out_l[i]))
		testing.expect(t, pre_peak > 0.45, "audio starts cleanly after pre-roll")

		// 2. Abrupt mute -> unmute and stop mid-waveform must slew smoothly (no step jump click).
		diri_os_audio_set_volume(0.0)
		prev := out_l[2047]
		max_step: f32
		for blk in 0 ..< 4 {
			_ = diri_os_wl_audio_test_render(raw_data(out_l), raw_data(out_r), 512, rate)
			for i in 0 ..< 512 {
				d := abs(out_l[i] - prev)
				if d > max_step do max_step = d
				prev = out_l[i]
			}
			if blk == 1 do diri_os_audio_set_volume(1.0)
			if blk == 2 do diri_os_audio_stop()
		}
		// Sine 440 Hz @ 48 kHz @ 0.5 amp has natural max delta ~0.029; a hard cut jumps up to 0.50.
		testing.expectf(t, max_step < 0.04, "mute/unmute/stop must ramp smoothly (max_step=%.5f)", max_step)
		// After 20 ms stop ramp (960 frames) + remaining block, audio must reach silence.
		_ = diri_os_wl_audio_test_render(raw_data(out_l), raw_data(out_r), 1024, rate)
		testing.expect_value(t, out_l[1023], f32(0))

		// 3. Overlapping loud SFX + NaN input must sanitize NaNs and soft-limit < 1.0 (no hard clip).
		diri_os_wl_audio_test_reset()
		loud := make([]f32, 512 * 2, context.temp_allocator)
		for i in 0 ..< 512 {
			loud[i * 2] = 0.6
			loud[i * 2 + 1] = -0.6
		}
		loud[10] = math.nan_f32()
		loud[11] = math.inf_f32(1)
		for _ in 0 ..< 6 {
			testing.expect(t, diri_os_wl_audio_test_enqueue(raw_data(loud), 512, 1.0, false, 0))
		}
		_ = diri_os_wl_audio_test_render(raw_data(out_l), raw_data(out_r), 512, rate)
		for i in 0 ..< 512 {
			testing.expect(t, !math.is_nan(out_l[i]) && !math.is_inf(out_l[i], 0), "no NaN/Inf in mix")
			testing.expect(t, abs(out_l[i]) < 1.0 && abs(out_r[i]) < 1.0, "soft limiter prevents clipping")
		}
	}
}
