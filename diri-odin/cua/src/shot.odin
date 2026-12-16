package cua

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"

// Browser screenshots are scaled for the model, so a point in the image is not the same point in
// the page. The header states the factor, and steps may give image pixels with
// `coord_space:"screenshot"`; they are turned into page pixels here, before either browser
// backend sees them.

Shot_Size :: struct {
	w, h:         int, // the image
	css_w, css_h: int, // the part of the page it shows
}

shot_header :: proc(surface: string, s: Shot_Size, annotated: bool, profile: string, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "[%s] screenshot %dx%d jpeg%s", surface, s.w, s.h, annotated ? " annotated" : "")
	if len(profile) > 0 do fmt.sbprintf(&sb, " | profile: %s", profile)
	if s.w > 0 && s.css_w > 0 {
		if s.w == s.css_w {
			strings.write_string(&sb, " | click x/y match image pixels")
		} else {
			fmt.sbprintf(&sb, ` | click x/y = image pixels x %.4g, or pass image pixels with coord_space:"screenshot"`, f64(s.css_w) / f64(s.w))
		}
	}
	return strings.to_string(sb)
}

// Width and height from a JPEG's frame header.
shot_jpeg_size :: proc(b64: string) -> (w, h: int) {
	head := b64[:min(len(b64), 64 * 1024) / 4 * 4]
	d, err := base64.decode(head, allocator = context.temp_allocator)
	if err != nil do return 0, 0
	for i := 2; i + 9 < len(d) && d[i] == 0xFF; {
		if d[i + 1] >= 0xC0 && d[i + 1] <= 0xC2 {
			return int(d[i + 7]) << 8 | int(d[i + 8]), int(d[i + 5]) << 8 | int(d[i + 6])
		}
		i += 2 + (int(d[i + 2]) << 8 | int(d[i + 3]))
	}
	return 0, 0
}

@(private = "file")
shot_wants :: proc(o: json.Object) -> bool {
	return strings.equal_fold(jstr(o, "coord_space"), "screenshot")
}

// Turns `coord_space:"screenshot"` points into page pixels. Steps without it pass unchanged.
shot_steps_to_page :: proc(surface: string, arr: json.Array, allocator := context.temp_allocator) -> (out: json.Array, err: string) {
	found := false
	for item in arr {
		if o, ok := item.(json.Object); ok && shot_wants(o) do found = true
	}
	if !found do return arr, ""
	if surface_id_prefix(surface) != "tab" do return arr, `coord_space:"screenshot" is for browser tabs; here x and y are fractions (0..1) of the window`
	t := ab_tab_find(surface)
	if t == nil || t.shot.w <= 0 || t.shot.css_w <= 0 do return arr, `coord_space:"screenshot" needs a screenshot of this tab first (cua_observe mode:"screenshot")`
	s := t.shot
	res := make([dynamic]json.Value, 0, len(arr), allocator)
	for item in arr {
		o, ok := item.(json.Object)
		if !ok || !shot_wants(o) {
			append(&res, item)
			continue
		}
		c := make(json.Object, len(o), allocator)
		for k, v in o do c[k] = v
		delete_key(&c, "coord_space")
		for k in ([?]string{"x", "x0", "x1", "y", "y0", "y1"}) {
			if _, has := o[k]; !has do continue
			v := f64(jf32(o, k))
			is_x := k[0] == 'x'
			size := is_x ? s.w : s.h
			if v < 0 || v > f64(size) do return arr, fmt.tprintf("%s %.4g is outside the %dx%d screenshot", k, v, s.w, s.h)
			page := v * f64(is_x ? s.css_w : s.css_h) / f64(size)
			// 0..1 means a fraction of the page to both browsers, so the first pixel is sent as 1.01.
			c[k] = json.Float(max(math.round(page * 100) / 100, 1.01))
		}
		append(&res, c)
	}
	return json.Array(res), ""
}
