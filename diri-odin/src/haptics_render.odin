package diri

import "core:fmt"
import "core:os"
import "core:strings"

// The headless renderers (--render-archive-dissolve, --render-drop-lens, --render-home-send) take the
// taps instead of a trackpad and write OUT/haptics.txt: each tap against the PNG of the frame AppKit
// plays it on, the first frame drawn after it was asked for.

@(private = "file")
Hrend :: struct {
	on:       bool,
	frame:    int, // frames drawn so far
	in_frame: bool,
	taps:     [dynamic]Haptic_Render_Tap,
	path:     string,
	log:      strings.Builder,
}

Haptic_Render_Tap :: struct {
	h:      Haptic,
	frame:  int,
	logged: bool,
}

@(private = "file")
hrend: Hrend

haptic_render_begin :: proc(out: string) {
	hrend.on = true
	hrend.path = fmt.aprintf("%s/haptics.txt", out)
	strings.builder_init(&hrend.log)
	_ = os.write_entire_file(hrend.path, nil)
	g_haptic_sink = proc(h: Haptic) {
		// Asked for while a frame is built: that frame. Between frames (a drop, a send): the next.
		append(&hrend.taps, Haptic_Render_Tap{h = h, frame = hrend.in_frame ? hrend.frame : hrend.frame + 1})
	}
}

haptic_render_frame_begin :: proc() {
	if !hrend.on do return
	hrend.frame += 1
	hrend.in_frame = true
}

haptic_render_frame_end :: proc() {
	hrend.in_frame = false
}

// After a PNG of the last frame drawn is written.
haptic_render_png :: proc(name: string) {
	if !hrend.on do return
	for &tp in hrend.taps {
		if tp.logged || tp.frame > hrend.frame do continue
		tp.logged = true
		// A frame the renderer didn't save: say how many frames before this one it was.
		early := hrend.frame - tp.frame
		line := early == 0 ? fmt.tprintf("%s %v", name, tp.h) : fmt.tprintf("%s %v (%d frames before it)", name, tp.h, early)
		fmt.sbprintf(&hrend.log, "%s\n", line)
		_ = os.write_entire_file(hrend.path, transmute([]u8)strings.to_string(hrend.log))
		fmt.printf("tap %s\n", line)
	}
}
