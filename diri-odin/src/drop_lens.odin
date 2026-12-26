package diri

import "core:math"

// ── Drop lens ────────────────────────────────────────────────────────────────
// While files are dragged over a surface that takes them, a small lens bulges under the pointer and
// the pane bends around it: the drop lands here. On a drop that lands, a ripple runs out from the
// point and the lens flattens into the pane, which by then shows what was dropped. If the drag
// leaves, or moves over something that refuses it, the lens relaxes away.
//
// The lens borrows the closing wave's spectral split (wave.metal) at its edge and a little blur there;
// its middle stays sharp, so text under it reads, only larger. drop_lens.metal draws it and
// drop_lens_bridge.m holds the window's picture, made when a lens starts and dropped when it ends:
// no lens, no texture and no pipeline. Reduce Motion keeps the plain overlay (drop_overlay.odin).
// On a Force Touch trackpad the lens coming up is a soft alignment tap, and the drop landing a tap
// (haptics.odin); moving the lens around, or across panes, is not.

DROP_LENS_RADIUS :: f32(46) // where the edge is, points
DROP_LENS_BULGE :: f32(0.3) // the middle shows 1 / (1 - 0.3) = 1.43x
DROP_LENS_IN_TAU :: f32(0.045) // seconds: the bulge comes up as an exponential, ~0.2 s
DROP_LENS_OUT_TAU :: f32(0.06)
DROP_LENS_FLATTEN_S :: f32(0.24) // the lens flattens into the pane after a drop
DROP_LENS_SETTLE_S :: f32(0.62) // the ripple is gone
DROP_LENS_REACH :: f32(300) // how far the ripple runs, points
DROP_LENS_RIPPLE :: f32(7) // how far the ripple moves the pane at first, points

Drop_Lens_Phase :: enum u8 {
	Off,
	Hover,  // following the pointer
	Settle, // dropped: the ripple
}

Drop_Lens :: struct {
	phase:  Drop_Lens_Phase,
	x, y:   f32,
	clip:   Rect, // the pane the lens bends; nothing outside it moves
	show:   f32,  // 0..1, already eased
	t:      f32,  // seconds since the drop
	from:   f32,  // `show` at the drop
	reduce: bool, // Reduce Motion, read when a lens starts
}

// Matches DiriLensFrame (drop_lens_bridge.h): 4-byte members only, points.
Drop_Lens_Frame :: struct {
	on:         i32,
	x, y:       f32,
	clip:       [4]f32,
	radius:     f32,
	bulge:      f32,
	aberration: f32, // spectral split at the edge, points per unit of squeeze
	blur:       f32, // blur radius at the edge, points
	ring_r:     f32,
	ring_w:     f32,
	ring_amp:   f32,
	rim:        [4]f32, // the edge's hairline, straight alpha
}

g_drop_lens: Drop_Lens
g_drop_lens_off: bool // the renderer's "before" (and what Reduce Motion gets)

when ODIN_OS == .Darwin {
	foreign import drop_lens_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign drop_lens_lib {
		diri_os_lens_prepare :: proc() ---
		diri_os_lens_frame   :: proc(f: ^Drop_Lens_Frame) ---
		diri_os_lens_release :: proc() ---
		diri_os_lens_bytes   :: proc() -> i32 ---
	}
}

// ── Timeline (pure; tested) ──────────────────────────────────────────────────

// One frame. `want`: a drag is over a surface that takes it. Returns true while something moves on
// its own (the pointer brings frames of its own while it moves).
drop_lens_step :: proc(l: ^Drop_Lens, want: bool, x, y: f32, clip: Rect, dt: f32) -> (anim: bool) {
	switch l.phase {
	case .Off:
		if !want do return false
		l.phase = .Hover
		l.show = 0
		l.x, l.y, l.clip = x, y, clip
		haptic(.Alignment) // the frame the lens comes up
	case .Settle:
		l.t += dt
		if l.t >= DROP_LENS_SETTLE_S {
			l^ = {}
			return false
		}
		return true
	case .Hover:
	}
	target: f32 = want ? 1 : 0
	if want do l.x, l.y, l.clip = x, y, clip
	tau := want ? DROP_LENS_IN_TAU : DROP_LENS_OUT_TAU
	l.show += (target - l.show) * (1 - math.exp(-dt / tau))
	if abs(target - l.show) < 0.004 do l.show = target
	if l.show <= 0 {
		l^ = {}
		return false
	}
	return l.show != target
}

// The files landed at (x, y): the lens flattens and a ripple runs out from there.
drop_lens_on_drop :: proc(l: ^Drop_Lens, x, y: f32) {
	if l.phase != .Hover do return
	haptic(.Generic) // the next frame starts the ripple
	l.phase = .Settle
	l.t = 0
	l.from = l.show
	l.x, l.y = x, y
}

drop_lens_ease :: proc(p: f32) -> f32 {
	q := 1 - clamp(p, 0, 1)
	return 1 - q * q * q
}

drop_lens_fill :: proc(l: ^Drop_Lens, rim: Color) -> (f: Drop_Lens_Frame) {
	if l.phase == .Off do return
	f.on = 1
	f.x, f.y = l.x, l.y
	f.clip = {l.clip.x, l.clip.y, l.clip.w, l.clip.h}
	f.aberration = 0.7
	f.blur = 0.8
	f.rim = rim
	show := l.show
	if l.phase == .Settle {
		p := l.t / DROP_LENS_SETTLE_S
		show = l.from * (1 - drop_lens_ease(l.t / DROP_LENS_FLATTEN_S))
		f.ring_r = DROP_LENS_RADIUS * 0.7 + DROP_LENS_REACH * drop_lens_ease(p)
		f.ring_w = 20 + 36 * p
		f.ring_amp = DROP_LENS_RIPPLE * l.from * (1 - p) * (1 - p)
	}
	// Relaxing, the lens also gets smaller, so it sinks rather than fades.
	f.radius = DROP_LENS_RADIUS * (0.7 + 0.3 * show)
	f.bulge = DROP_LENS_BULGE * show
	f.rim[3] *= show
	return
}

// ── Frame hooks (drop_overlay.odin) ──────────────────────────────────────────

// The surface's pane: a composer bends with the chat around it.
drop_lens_clip :: proc(s: ^Drop_Overlay) -> Rect {
	if s.target.kind == .Composer {
		for sf in s.surfaces[:s.surface_count] do if sf.kind == .Chat && sf.pane == s.target.pane do return sf.r
	}
	return s.target.r
}

// The overlay draws its plain veil (no lens): Reduce Motion, another platform, the renderer's before.
drop_lens_plain :: proc() -> bool {
	when ODIN_OS != .Darwin do return true
	return g_drop_lens_off || g_drop_lens.reduce
}

drop_lens_frame :: proc(s: ^Drop_Overlay, th: ^Theme, dt: f32) -> bool {
	when ODIN_OS == .Darwin {
		l := &g_drop_lens
		want := s.hovering && s.target.kind != .None && !s.target.row && s.accept && !g_drop_lens_off
		if l.phase == .Off && want && !l.reduce {
			l.reduce = !g_drop_lens_motion && diri_os_reduce_motion()
		}
		if l.reduce {
			if !s.hovering do l.reduce = false
			return false
		}
		was := l.phase
		anim := drop_lens_step(l, want, s.x, s.y, drop_lens_clip(s), dt)
		if l.phase == .Off {
			if was != .Off do diri_os_lens_release()
			return anim
		}
		if was == .Off do diri_os_lens_prepare()
		rim := th.focus_ring
		rim[3] = min(1, rim[3] * 1.4)
		f := drop_lens_fill(l, rim)
		diri_os_lens_frame(&f)
		return anim
	} else {
		return false
	}
}

g_drop_lens_motion: bool // the renderer: draw the lens whatever the system's Reduce Motion says

drop_lens_busy :: proc() -> bool {
	return g_drop_lens.phase != .Off
}
