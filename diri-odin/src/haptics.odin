package diri

// ── Trackpad taps ────────────────────────────────────────────────────────────
// A few moments end in something you can feel on a Force Touch trackpad, on the frame you see
// them end:
//   a settled row's grains land in the Settled count   one tap  (archive_dissolve.odin)
//   a drop lands and its ripple starts                  one tap  (drop_lens.odin)
//   the drop lens comes up over a pane that takes it    an alignment tap, softer
//   a file let go on a row of the sidebar               one tap  (drop_overlay.odin)
//   a file held on a row, and its session opens         an alignment tap  (drop_rows.odin)
//   Copy pressed on a code block or selected text      an alignment tap  (copy_sheen.odin)
//   a copied picture's card is pressed                 an alignment tap  (clip_peek.odin)
//   Cut picked in a menu, and the words come apart     an alignment tap  (composer_dust.odin)
//   the prompt sent from the home comes to rest         one tap  (home_send.odin)
//   the send button pulled further back                 an alignment tap at each step  (slingshot.odin)
//   a launched prompt hits the window's edge            one tap, and one when it lands
//   a dragged divider catches at a half, a third or     an alignment tap; none when it lets go
//   another line                                        (split_layout.odin)
//
// Only when the person did it with the pointer: a tap reaches the finger on the trackpad, so after
// ⌫ or Enter it would be a tap for something the finger didn't do. A drag is always the pointer.
// Each tap belongs to its moment: when Reduce Motion plays the plain version, there is no tap. The
// divider has no plain version: it catches the same way, so it taps the same way.
// Whether the trackpad gives feedback at all is the system's setting; AppKit applies it, and a
// mouse or a trackpad without Force Touch feels nothing.
//
// AppKit plays the tap when the frame that shows the moment has been drawn
// (NSHapticFeedbackPerformanceTimeDrawCompleted). Nothing runs between moments: no thread, no timer,
// no state beyond one bool that the event loop sets. Linux and Windows: nothing.

Haptic :: enum i32 {
	Generic   = 0, // NSHapticFeedbackPatternGeneric
	Alignment = 1, // NSHapticFeedbackPatternAlignment
}

// Tests and the headless renderers take the taps instead of the trackpad.
@(thread_local) g_haptic_sink: proc(h: Haptic) // per thread: tests run side by side
// The event being handled came from the pointer. False outside the event loop.
g_haptic_pointer: bool

when ODIN_OS == .Darwin {
	foreign import haptic_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign haptic_lib {
		diri_os_haptic :: proc(pattern: i32) ---
	}
}

haptic :: proc(h: Haptic) {
	if g_haptic_sink != nil {
		g_haptic_sink(h)
		return
	}
	when !ODIN_TEST && ODIN_OS == .Darwin do diri_os_haptic(i32(h))
}

// app_frame, before each event is handled.
haptic_note_event :: proc(ev: Event) {
	#partial switch ev.kind {
	case .Mouse_Down, .Mouse_Up, .Right_Mouse_Down, .Middle_Click, .Drag_Update, .Drop_Files:
		g_haptic_pointer = true
	case:
		g_haptic_pointer = false
	}
}
