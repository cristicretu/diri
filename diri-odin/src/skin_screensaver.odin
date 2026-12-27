package diri

// Skin-specific retro screensavers (pure GPU Draw_List quads, zero heap allocations, cross-platform).
// Selected automatically via `Skin_Spec.screensaver` (or declaratively via `"screensaver"` in skin.json):
//   - Mac OS X Aqua:       Aqua_Flurry     (10.2 Jaguar glowing swirling multi-color smoke streams)
//   - Windows 95 Classic:  Win95_Mystify   (ssmyst.scr bouncing neon polygon wireframe trails)
//   - Windows 95 Classic:  Win95_Starfield (ssstars.scr 3D perspective warp starfield)
//   - Windows 7 Aero:      Win7_Bubbles    (iridescent soap bubbles drifting & bouncing)

import "core:math"

@(private = "file")
FLURRY_STREAMS :: 7
@(private = "file")
FLURRY_POINTS :: 56

@(private = "file")
MYST_POLYS :: 2
@(private = "file")
MYST_VERTS :: 4
@(private = "file")
MYST_TRAILS :: 12

@(private = "file")
STAR_COUNT :: 220

@(private = "file")
BUBBLE_COUNT :: 18

@(private = "file")
Flurry_Stream :: struct {
	pts:     [FLURRY_POINTS][2]f32,
	vels:    [FLURRY_POINTS][2]f32,
	head:    int,
	count:   int,
	phase:   f32,
	freq_x:  f32,
	freq_y:  f32,
	hue_off: f32,
}

@(private = "file")
Myst_Poly :: struct {
	pos:      [MYST_VERTS][2]f32,
	vel:      [MYST_VERTS][2]f32,
	history:  [MYST_TRAILS][MYST_VERTS][2]f32,
	hist_idx: int,
	hist_n:   int,
	step_acc: f32,
	hue:      f32,
	hue_spd:  f32,
}

@(private = "file")
Warp_Star :: struct {
	x, y, z: f32, // normalized -1..1, z in (0.04..1.0)
	prev_z:  f32,
}

@(private = "file")
Aero_Bubble :: struct {
	x, y:   f32,
	vx, vy: f32,
	r:      f32,
	hue:    f32,
}

Skin_Screensaver_State :: struct {
	style:      Skin_Screensaver_Style,
	rng:        u64,
	elapsed:    f32,
	flurry_acc: f32,
	flurry:     [FLURRY_STREAMS]Flurry_Stream,
	myst:       [MYST_POLYS]Myst_Poly,
	stars:      [STAR_COUNT]Warp_Star,
	bubbles:    [BUBBLE_COUNT]Aero_Bubble,
}

g_skin_ss: Skin_Screensaver_State

@(private = "file")
sss_rand01 :: proc(st: ^u64) -> f32 {
	x := st^
	if x == 0 do x = 0x9E3779B97F4A7C15
	x ~= x >> 12
	x ~= x << 25
	x ~= x >> 27
	st^ = x
	return f32((x * 0x2545F4914F6CDD1D) >> 40) / f32(1 << 24)
}

@(private = "file")
sss_hsv :: proc(h_in, s, v, a: f32) -> Color {
	h := math.mod(h_in, 1.0)
	if h < 0 do h += 1.0
	i := int(math.floor(h * 6.0))
	f := h * 6.0 - f32(i)
	p := v * (1.0 - s)
	q := v * (1.0 - f * s)
	t := v * (1.0 - (1.0 - f) * s)
	switch i % 6 {
	case 0: return Color{v, t, p, a}
	case 1: return Color{q, v, p, a}
	case 2: return Color{p, v, t, a}
	case 3: return Color{p, q, v, a}
	case 4: return Color{t, p, v, a}
	}
	return Color{v, p, q, a}
}

skin_ss_start :: proc(style: Skin_Screensaver_Style, seed: u64, w, h: f32) {
	s := &g_skin_ss
	s^ = {}
	s.style = style
	s.rng = seed != 0 ? seed : 0x51A7F00D
	ww := max(w, f32(320))
	hh := max(h, f32(240))

	switch style {
	case .Diri_Ribbon:
		return

	case .Aqua_Flurry:
		freqs_x := [FLURRY_STREAMS]f32{1.07, 1.39, 0.83, 1.67, 1.21, 0.93, 1.53}
		freqs_y := [FLURRY_STREAMS]f32{1.31, 0.91, 1.59, 1.13, 1.47, 1.27, 0.87}
		hues    := [FLURRY_STREAMS]f32{0.53, 0.60, 0.76, 0.88, 0.47, 0.66, 0.56} // Classic Jaguar Flurry Cyan / Cobalt / Violet / Magenta / Aqua
		for i in 0 ..< FLURRY_STREAMS {
			s.flurry[i] = Flurry_Stream{
				phase   = f32(i) * (math.TAU / f32(FLURRY_STREAMS)) + sss_rand01(&s.rng) * 0.4,
				freq_x  = freqs_x[i],
				freq_y  = freqs_y[i],
				hue_off = hues[i],
			}
		}
		// Pre-warm full billowing plumes radiating out from the glowing core
		for _ in 0 ..< FLURRY_POINTS {
			skin_ss_step_flurry(s, ww, hh, 0.036)
		}

	case .Win95_Mystify:
		hues := [MYST_POLYS]f32{0.52, 0.84} // Classic Win95 electric cyan + hot magenta
		for p in 0 ..< MYST_POLYS {
			mp := &s.myst[p]
			mp.hue = hues[p]
			mp.hue_spd = p == 0 ? 0.032 : 0.023
			for v in 0 ..< MYST_VERTS {
				mp.pos[v] = {
					ww * (0.12 + 0.76 * sss_rand01(&s.rng)),
					hh * (0.12 + 0.76 * sss_rand01(&s.rng)),
				}
				ang := sss_rand01(&s.rng) * math.TAU
				spd := 165.0 + 135.0 * sss_rand01(&s.rng)
				mp.vel[v] = {math.cos(ang) * spd, math.sin(ang) * spd}
			}
			for _ in 0 ..< MYST_TRAILS {
				skin_ss_step_myst_poly(mp, ww, hh, 0.045)
			}
		}

	case .Win95_Starfield:
		for i in 0 ..< STAR_COUNT {
			z := 0.06 + 0.94 * sss_rand01(&s.rng)
			s.stars[i] = Warp_Star{
				x      = (sss_rand01(&s.rng) * 2.0 - 1.0),
				y      = (sss_rand01(&s.rng) * 2.0 - 1.0),
				z      = z,
				prev_z = min(1.0, z + 0.02),
			}
		}

	case .Win7_Bubbles:
		for i in 0 ..< BUBBLE_COUNT {
			rad := 24.0 + 36.0 * sss_rand01(&s.rng)
			ang := sss_rand01(&s.rng) * math.TAU
			spd := 48.0 + 58.0 * sss_rand01(&s.rng)
			s.bubbles[i] = Aero_Bubble{
				x   = rad + sss_rand01(&s.rng) * max(10, ww - rad * 2),
				y   = rad + sss_rand01(&s.rng) * max(10, hh - rad * 2),
				vx  = math.cos(ang) * spd,
				vy  = math.sin(ang) * spd,
				r   = rad,
				hue = sss_rand01(&s.rng),
			}
		}
	}
}

@(private = "file")
skin_ss_step_flurry :: proc(s: ^Skin_Screensaver_State, w, h, dt: f32) {
	s.elapsed += dt
	t := s.elapsed
	cx, cy := w * 0.5, h * 0.5
	// Shared luminous star core drifting smoothly around screen center (authentic Jaguar Flurry!)
	core_x := cx + math.sin(t * 0.47) * w * 0.14 + math.cos(t * 0.29) * w * 0.06
	core_y := cy + math.cos(t * 0.39) * h * 0.13 + math.sin(t * 0.23) * h * 0.05
	// Advect existing smoke puffs outward along their curling velocity field with gentle drag
	drag := math.exp(-dt * 0.72)
	for &fs in s.flurry {
		for k in 0 ..< fs.count {
			idx := (fs.head - k + FLURRY_POINTS) % FLURRY_POINTS
			// Gentle vortex curl as smoke drifts away from core
			vx, vy := fs.vels[idx].x, fs.vels[idx].y
			curl := dt * (0.48 * math.sin(t * 0.6 + fs.phase))
			nvx := (vx * math.cos(curl) - vy * math.sin(curl)) * drag
			nvy := (vx * math.sin(curl) + vy * math.cos(curl)) * drag
			fs.vels[idx] = {nvx, nvy}
			fs.pts[idx].x += nvx * dt
			fs.pts[idx].y += nvy * dt
		}
	}
	s.flurry_acc += dt
	if s.flurry_acc < 0.022 do return
	s.flurry_acc = 0
	// Emit a new glowing puff per stream from the shared core along rotating spiral arms
	spd_base := min(w, h) * 0.34
	for &fs, si in s.flurry {
		ang := t * (0.62 + 0.14 * f32(si % 3)) + fs.phase + 0.55 * math.sin(t * fs.freq_x * 0.55)
		spd := spd_base * (0.72 + 0.38 * math.sin(t * fs.freq_y * 0.65 + fs.phase))
		fs.head = (fs.head + 1) % FLURRY_POINTS
		fs.pts[fs.head] = {core_x, core_y}
		fs.vels[fs.head] = {math.cos(ang) * spd, math.sin(ang) * spd}
		if fs.count < FLURRY_POINTS do fs.count += 1
	}
}

@(private = "file")
skin_ss_step_myst_poly :: proc(mp: ^Myst_Poly, w, h, dt: f32) {
	mp.hue = math.mod(mp.hue + mp.hue_spd * dt, 1.0)
	pad: f32 = 8.0
	for v in 0 ..< MYST_VERTS {
		mp.pos[v].x += mp.vel[v].x * dt
		mp.pos[v].y += mp.vel[v].y * dt
		if mp.pos[v].x < pad {
			mp.pos[v].x = pad
			mp.vel[v].x = abs(mp.vel[v].x)
		} else if mp.pos[v].x > w - pad {
			mp.pos[v].x = w - pad
			mp.vel[v].x = -abs(mp.vel[v].x)
		}
		if mp.pos[v].y < pad {
			mp.pos[v].y = pad
			mp.vel[v].y = abs(mp.vel[v].y)
		} else if mp.pos[v].y > h - pad {
			mp.pos[v].y = h - pad
			mp.vel[v].y = -abs(mp.vel[v].y)
		}
	}
	mp.step_acc += dt
	if mp.step_acc >= 0.036 {
		mp.step_acc = 0
		mp.hist_idx = (mp.hist_idx + 1) % MYST_TRAILS
		mp.history[mp.hist_idx] = mp.pos
		if mp.hist_n < MYST_TRAILS do mp.hist_n += 1
	}
}

skin_ss_step_and_draw :: proc(style: Skin_Screensaver_Style, dl: ^Draw_List, w, h, dt, alpha: f32) {
	s := &g_skin_ss
	if s.style != style {
		skin_ss_start(style, 0x51A7F00D, w, h)
	}
	sdt := min(max(dt, 0.001), 0.05)

	switch style {
	case .Diri_Ribbon:
		return

	case .Aqua_Flurry:
		skin_ss_step_flurry(s, w, h, sdt)
		t := s.elapsed
		// Pass 1: Soft billowing volumetric smoke plumes (Gaussian radial clouds via draw_shadow!)
		for &fs in s.flurry {
			if fs.count < 2 do continue
			base_hue := fs.hue_off + 0.10 * math.sin(t * 0.18 + fs.phase)
			for k := fs.count - 1; k >= 1; k -= 1 {
				idx := (fs.head - k + FLURRY_POINTS) % FLURRY_POINTS
				age := f32(k) / f32(FLURRY_POINTS - 1) // 0 = hot core, 1 = dispersed smoke tip
				fade := math.pow(1.0 - age, 1.55) * alpha
				if fade < 0.008 do continue
				p := fs.pts[idx]
				hue := base_hue + age * 0.18
				// Expanding soft volumetric Gaussian smoke cloud
				rad := 12.0 + age * 46.0
				blur := 18.0 + age * 44.0
				col := sss_hsv(hue, 0.82 - age * 0.10, 1.0, fade * 0.22)
				draw_shadow(dl, Rect{p.x - rad * 0.5, p.y - rad * 0.5, rad, rad}, rad * 0.5, blur, 0, col)
			}
		}
		// Pass 2: Bright incandescent plasma filaments emerging from the shared starburst core
		for &fs in s.flurry {
			if fs.count < 2 do continue
			base_hue := fs.hue_off + 0.10 * math.sin(t * 0.18 + fs.phase)
			for k in 0 ..< min(fs.count - 1, 28) {
				i0 := (fs.head - k + FLURRY_POINTS) % FLURRY_POINTS
				i1 := (fs.head - k - 1 + FLURRY_POINTS) % FLURRY_POINTS
				age := f32(k) / 28.0
				fade := (1.0 - age) * (1.0 - age) * alpha
				if fade < 0.01 do continue
				p0, p1 := fs.pts[i0], fs.pts[i1]
				hue := base_hue + age * 0.14
				draw_line_piece(dl, p0, p1, 4.5 + age * 8.0, 5.0 + age * 8.5, 0, 0, 1, sss_hsv(hue, 0.60, 1.0, fade * 0.42))
				if age < 0.60 {
					cf := (1.0 - age / 0.60) * alpha
					draw_line_piece(dl, p0, p1, 2.2 * (1.0 - age * 0.5), 2.0 * (1.0 - age * 0.5), 0, 0, 1, Color{0.92, 0.98, 1.0, cf * 0.72})
				}
			}
		}
		// Radiant white-blue Flurry starburst heart at the shared emission core
		if s.flurry[0].count > 0 {
			cp := s.flurry[0].pts[s.flurry[0].head]
			draw_shadow(dl, Rect{cp.x - 28, cp.y - 28, 56, 56}, 28, 52, 0, Color{0.45, 0.78, 1.0, 0.62 * alpha})
			draw_shadow(dl, Rect{cp.x - 14, cp.y - 14, 28, 28}, 14, 24, 0, Color{0.92, 0.98, 1.0, 0.85 * alpha})
			draw_rect(dl, Rect{cp.x - 7, cp.y - 7, 14, 14}, Color{1, 1, 1, 0.95 * alpha}, 7)
		}

	case .Win95_Mystify:
		for p in 0 ..< MYST_POLYS {
			mp := &s.myst[p]
			skin_ss_step_myst_poly(mp, w, h, sdt)
			// Draw oldest trail to newest so the brightest polygon sits cleanly on top
			for k := mp.hist_n - 1; k >= 0; k -= 1 {
				idx := (mp.hist_idx - k + MYST_TRAILS) % MYST_TRAILS
				age := f32(k) / f32(max(1, MYST_TRAILS - 1))
				bright := (1.0 - age * 0.82) * alpha
				col := sss_hsv(mp.hue - age * 0.05, 1.0, 1.0, bright)
				pts := mp.history[idx]
				for v in 0 ..< MYST_VERTS {
					a := pts[v]
					b := pts[(v + 1) % MYST_VERTS]
					draw_line_piece(dl, a, b, 1.4, 1.4, 0, 0, 1, col)
				}
			}
			// Leading crisp neon polygon
			lead := sss_hsv(mp.hue, 0.92, 1.0, alpha)
			for v in 0 ..< MYST_VERTS {
				a := mp.pos[v]
				b := mp.pos[(v + 1) % MYST_VERTS]
				draw_line_piece(dl, a, b, 1.6, 1.6, 0, 0, 1, lead)
			}
		}

	case .Win95_Starfield:
		cx, cy := w * 0.5, h * 0.5
		focal := min(w, h) * 0.52
		speed := f32(0.42)
		for &st in s.stars {
			st.prev_z = st.z
			st.z -= speed * sdt
			if st.z <= 0.035 {
				st.x = sss_rand01(&s.rng) * 2.0 - 1.0
				st.y = sss_rand01(&s.rng) * 2.0 - 1.0
				st.z = 0.95 + 0.05 * sss_rand01(&s.rng)
				st.prev_z = st.z
			}
			sx := cx + (st.x / st.z) * focal
			sy := cy + (st.y / st.z) * focal
			if sx < -8 || sx > w + 8 || sy < -8 || sy > h + 8 {
				st.x = sss_rand01(&s.rng) * 2.0 - 1.0
				st.y = sss_rand01(&s.rng) * 2.0 - 1.0
				st.z = 0.96
				st.prev_z = st.z
				continue
			}
			depth := clamp(1.0 - st.z, 0.0, 1.0)
			sz := math.round(1.0 + depth * depth * 3.0)
			lum := (0.28 + 0.72 * depth) * alpha
			// Authentic crisp square white Win95 pixel star + short speed streak when close
			if depth > 0.62 {
				px := cx + (st.x / st.prev_z) * focal
				py := cy + (st.y / st.prev_z) * focal
				draw_line_piece(dl, {px, py}, {sx, sy}, max(1.0, sz * 0.55), sz * 0.75, 0, 0, 1, Color{0.78, 0.88, 1.0, lum * 0.45})
			}
			draw_rect(dl, Rect{math.round(sx - sz * 0.5), math.round(sy - sz * 0.5), sz, sz}, Color{1, 1, 1, lum}, 0)
		}

	case .Win7_Bubbles:
		s.elapsed += sdt
		for &b in s.bubbles {
			b.x += b.vx * sdt
			b.y += b.vy * sdt
			if b.x - b.r < 0 { b.x = b.r; b.vx = abs(b.vx) }
			if b.x + b.r > w { b.x = w - b.r; b.vx = -abs(b.vx) }
			if b.y - b.r < 0 { b.y = b.r; b.vy = abs(b.vy) }
			if b.y + b.r > h { b.y = h - b.r; b.vy = -abs(b.vy) }
			b.hue = math.mod(b.hue + 0.04 * sdt, 1.0)
			// Iridescent Aero glass soap bubble
			br := Rect{b.x - b.r, b.y - b.r, b.r * 2, b.r * 2}
			rim := sss_hsv(b.hue, 0.72, 1.0, 0.72 * alpha)
			rim2 := sss_hsv(b.hue + 0.36, 0.72, 1.0, 0.34 * alpha)
			fill := sss_hsv(b.hue + 0.15, 0.45, 0.95, 0.10 * alpha)
			draw_rect(dl, br, fill, b.r, rim, 1.5)
			draw_rect(dl, rect_inset(br, 2.0), {}, max(1, b.r - 2), rim2, 1.0)
			// Top-left glossy specular highlight crescent
			sr := b.r * 0.34
			draw_rect(dl, Rect{b.x - b.r * 0.52, b.y - b.r * 0.54, sr, sr * 0.65}, Color{1, 1, 1, 0.68 * alpha}, sr * 0.35)
		}
	}
}
