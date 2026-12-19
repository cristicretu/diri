package diri

// Scroll-edge fade, after Fluid Functionalism's `scroll-fade` (vendored shadcn utility):
// a 48pt mask dissolves content toward an edge only when there is more to scroll past it.
// Each edge's strength ramps linearly with distance from that edge over the first 48pt of
// scroll (CSS scroll-driven animation range 0..48px, linear), so the true top/bottom stays
// crisp. The edge itself sits at alpha (1 - strength) and the mask reaches 1 at 48pt inside.
// It is a real alpha mask in the fragment shader (premultiplied colour scaled), not a painted
// gradient, so it blends into any background, the translucent window material included.

SCROLL_FADE_SIZE :: f32(48.0)

Scroll_Fade :: struct {
	y0, y1, size, ab: f32, // band edges, ramp size (0 = off), packed strengths (top*255)*256 + bot*255
}

// Strength of each edge's fade for a scroll position: 0 at that edge, 1 once `size` past it.
scroll_fade_strengths :: proc(offset, content_h, vp_h: f32, size: f32 = SCROLL_FADE_SIZE) -> (top, bot: f32) {
	max_s := max(0, content_h - vp_h)
	if max_s <= 0.5 || size <= 0 do return 0, 0
	off := clamp(offset, 0, max_s)
	top = clamp(off / size, 0, 1)
	bot = clamp((max_s - off) / size, 0, 1)
	return
}

// CPU mirror of the shader mask (shader.metal diri_fs), for tests.
scroll_fade_alpha_at :: proc(y: f32, f: Scroll_Fade) -> f32 {
	if f.size <= 0 do return 1
	ab := u32(f.ab)
	kt := f32(ab >> 8) / 255.0
	kb := f32(ab & 0xFF) / 255.0
	t0 := clamp((y - f.y0) / f.size, 0, 1)
	t1 := clamp((f.y1 - y) / f.size, 0, 1)
	return (1 - kt * (1 - t0)) * (1 - kb * (1 - t1))
}

scroll_fade_make :: proc(vp: Rect, offset, content_h: f32) -> Scroll_Fade {
	off := clamp(offset, 0, max(0, content_h - vp.h))
	if content_h - vp.h <= 0.5 do return {}
	return scroll_fade_ends(vp, off, content_h - vp.h - off, SCROLL_FADE_SIZE)
}

// The same, told how much there is past each end: for a list that shares its box with something that stays.
scroll_fade_ends :: proc(vp: Rect, above, below, size: f32) -> Scroll_Fade {
	if size <= 0 do return {}
	top, bot := clamp(above / size, 0, 1), clamp(below / size, 0, 1)
	size := min(size, vp.h * 0.5)
	qt := u32(top * 255 + 0.5)
	qb := u32(bot * 255 + 0.5)
	if qt == 0 && qb == 0 do return {}
	return Scroll_Fade{vp.y, vp.y + vp.h, size, f32(qt * 256 + qb)}
}

// Masks every quad drawn until the returned value is restored (`defer dl.fade = old`).
// Draw overlays that must stay crisp (scrollbar, dragged rows) after restoring.
scroll_fade_push :: proc(dl: ^Draw_List, vp: Rect, offset, content_h: f32) -> Scroll_Fade {
	old := dl.fade
	dl.fade = scroll_fade_make(vp, offset, content_h)
	return old
}
