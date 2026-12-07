package diri

// Soft bottom edge for scrolling content: text dissolves into `bg` over `h` points instead of
// being cut by a hard clip line above the composer. A stack of thin rects approximates a
// smooth gradient (cheap: ~16 quads, no texture).
draw_bottom_fade :: proc(dl: ^Draw_List, vp: Rect, bg: Color, h: f32 = 48.0) {
	fh := min(h, vp.h * 0.25)
	if fh < 2 do return
	steps := 16
	sh := fh / f32(steps)
	y0 := vp.y + vp.h - fh
	for i in 0 ..< steps {
		t := (f32(i) + 0.5) / f32(steps)
		c := bg
		c[3] = bg[3] * (t * t * (3 - 2 * t)) // smoothstep
		draw_rect(dl, Rect{vp.x, y0 + f32(i) * sh, vp.w, sh + 0.5}, c)
	}
}
