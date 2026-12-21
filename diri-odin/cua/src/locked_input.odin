package cua

import "core:strings"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// LOCKED-SCREEN OPT-IN KEYS-ONLY INPUT POLICY & GUARDED DELIVERY
//
// When macOS is screen-locked (CGSSessionScreenIsLocked == true), automated
// input is refused by default (`screen_locked`). Callers may explicitly opt in
// (`locked_input: true`) ONLY for unaddressed `type`/`fill` (no @ref, role,
// name, spatial anchor, or select_text) and `key` actions targeting an on-screen
// window that has ZERO on-screen sibling windows owned by the same PID across
// every WindowServer layer and size.
//
// Under a lock, delivery takes a strict keys-only path:
//   - No AX value write, no AX shortcut/menu call, no AX readback, no focus click,
//     no clipboard paste, no overlay window, no focus-restore activation.
//   - Re-checks right before every text chunk and every key-down that the session
//     is still locked and the target is still the sole on-screen window of its PID.
//   - Aborts immediately if the Mac unlocks, the target leaves the on-screen list,
//     or a sibling window appears mid-typing.
//   - Never logs typed text or secrets.
// ═════════════════════════════════════════════════════════════════════════════

CUA_LOCKED_DELIVER_OK              :: i32(0)
CUA_LOCKED_DELIVER_FAILED          :: i32(1)
CUA_LOCKED_DELIVER_UNLOCKED_ABORT  :: i32(2)
CUA_LOCKED_DELIVER_OFFSCREEN_ABORT :: i32(3)
CUA_LOCKED_DELIVER_SIBLING_ABORT   :: i32(4)
CUA_LOCKED_DELIVER_POLICY_REFUSED  :: i32(5)

LOCKED_INPUT_TEXT_CHUNK_RUNES :: 16

Locked_Input_Op :: enum u8 {
	Type,        // unaddressed typing (`op: "type"` / non-replace fill)
	Fill,        // unaddressed fill (`op: "fill"`)
	Key,         // key press (`op: "key"` / `"press"`)
	Pointer,     // click, hover, scroll, swipe, drag, gesture, scroll_to, scroll_to_top, harvest_list
	Ax_Semantic, // clear, select, menu, patch_text, upload, goto, dialog, rewind
}

Locked_Input_Reason :: enum u8 {
	None,
	Screen_Locked,
	Same_Pid_Keyboard_Ambiguity,
	Unlocked_Mid_Input,
}

Locked_Input_Decision :: struct {
	allow:           bool,
	keys_only:       bool,
	reason_code:     Locked_Input_Reason,
	reason_code_str: string,
	detail:          string,
}

Locked_Input_Window_State :: struct {
	locked:          bool,
	target_onscreen: bool,
	sibling_count:   int,
}

// Pure policy decision for locked-screen input safety.
//
// Rules:
//   - !locked: allow normal unlocked delivery (`keys_only = false`).
//   - locked && !opt_in: refuse with `screen_locked`.
//   - locked && opt_in: ONLY allow keys-only `Type`/`Fill` (unaddressed,
//     `!has_element_target`) and `Key` when `target_onscreen && sibling_count == 0`.
//   - Pointer ops, AX semantic ops, addressed elements, off-screen targets, or
//     unverifiable window state (`sibling_count < 0`): refuse with `screen_locked`.
//   - On-screen sibling windows for the same PID (`sibling_count > 0`): refuse
//     with `same_pid_keyboard_ambiguity`.
decide_locked_input :: proc(
	locked:             bool,
	opt_in:             bool,
	op_kind:            Locked_Input_Op,
	has_element_target: bool,
	target_onscreen:    bool,
	sibling_count:      int,
) -> Locked_Input_Decision {
	if !locked {
		return Locked_Input_Decision{
			allow     = true,
			keys_only = false,
		}
	}
	if !opt_in {
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: macOS session is locked; pass locked_input:true for keys-only typing or key presses on a single-window target",
		}
	}
	switch op_kind {
	case .Pointer:
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: pointer actions are refused while the screen is locked",
		}
	case .Ax_Semantic:
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: Accessibility and semantic actions are refused while the screen is locked",
		}
	case .Type, .Fill, .Key:
		// Eligible for keys-only locked delivery pending target and sibling checks.
	}
	if has_element_target {
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: addressed element targets (@ref, role, name, spatial anchor, or select_text) are refused while the screen is locked",
		}
	}
	if !target_onscreen {
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: target window is not on-screen; locked-screen keys-only delivery requires an on-screen target window",
		}
	}
	if sibling_count < 0 {
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: could not verify on-screen windows for target process while locked",
		}
	}
	if sibling_count > 0 {
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Same_Pid_Keyboard_Ambiguity,
			reason_code_str = "same_pid_keyboard_ambiguity",
			detail          = "same_pid_keyboard_ambiguity: target app has other on-screen windows that could receive keystrokes while the screen is locked",
		}
	}
	return Locked_Input_Decision{
		allow     = true,
		keys_only = true,
	}
}

// Re-verification check run immediately before each subsequent chunk or key-down
// once locked-screen keys-only delivery has begun. Unlocking mid-delivery MUST
// abort cleanly rather than continuing into the unlocked user session.
decide_locked_input_continue :: proc(st: Locked_Input_Window_State) -> Locked_Input_Decision {
	if !st.locked {
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Unlocked_Mid_Input,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: macOS session unlocked mid-input; aborted remaining keystrokes",
		}
	}
	if !st.target_onscreen || st.sibling_count < 0 {
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: target window is no longer on-screen; aborted remaining keystrokes",
		}
	}
	if st.sibling_count > 0 {
		return Locked_Input_Decision{
			allow           = false,
			keys_only       = false,
			reason_code     = .Same_Pid_Keyboard_Ambiguity,
			reason_code_str = "same_pid_keyboard_ambiguity",
			detail          = "same_pid_keyboard_ambiguity: sibling on-screen window appeared mid-input; aborted remaining keystrokes",
		}
	}
	return Locked_Input_Decision{
		allow     = true,
		keys_only = true,
	}
}

action_classify_locked_input :: proc(act: Action, batch_locked_input := false) -> (op: Locked_Input_Op, has_element_target: bool, opt_in: bool) {
	switch a in act {
	case Act_Key:
		eff_opt := a.has_locked_input ? a.locked_input : (a.locked_input || batch_locked_input)
		return .Key, false, eff_opt
	case Act_Fill:
		addressed := a.ref > 0 ||
			len(a.sref) > 0 ||
			len(a.role) > 0 ||
			len(a.name) > 0 ||
			len(a.select_text) > 0 ||
			spatial_anchor_active(a.spatial)
		kind := a.mode == .Replace ? Locked_Input_Op.Fill : Locked_Input_Op.Type
		eff_opt := a.has_locked_input ? a.locked_input : (a.locked_input || batch_locked_input)
		return kind, addressed, eff_opt
	case Act_Click, Act_Hover, Act_Scroll, Act_Swipe, Act_Drag, Act_Gesture,
	     Act_Scroll_To, Act_Scroll_To_Top, Act_Harvest_List:
		return .Pointer, false, batch_locked_input
	case Act_Clear, Act_Select, Act_Patch_Text, Act_Menu, Act_Goto, Act_Upload, Act_Dialog, Act_Rewind:
		return .Ax_Semantic, false, batch_locked_input
	case Act_Wait_Idle, Act_Mute, Act_Watch, Act_Stream:
		return .Ax_Semantic, false, batch_locked_input
	}
	return .Ax_Semantic, false, batch_locked_input
}

// ── Injectable HAL Probe / Delivery Hooks (Zero-Mock Production + Deterministic Tests) ─

Locked_Input_Probe_Proc     :: #type proc(pid: i32, window_id: u32, userdata: rawptr) -> Locked_Input_Window_State
Locked_Input_Send_Key_Proc  :: #type proc(pid: i32, window_id: u32, key: string, mods: u8, phys_keys: bool, userdata: rawptr) -> (rc: i32, method: string)
Locked_Input_Send_Text_Proc :: #type proc(pid: i32, window_id: u32, chunk: string, phys_keys: bool, userdata: rawptr) -> (rc: i32, method: string)

Locked_Input_Hooks :: struct {
	active:    bool,
	userdata:  rawptr,
	probe:     Locked_Input_Probe_Proc,
	send_key:  Locked_Input_Send_Key_Proc,
	send_text: Locked_Input_Send_Text_Proc,
}

g_locked_input_test_hooks: Locked_Input_Hooks

locked_input_should_enforce :: proc(info: Surface_Info) -> bool {
	if info.kind == .Desktop_Window || info.kind == .Iphone_Mirror {
		return true
	}
	if info.kind == .Mock_Surface && g_locked_input_test_hooks.active {
		return true
	}
	return false
}

locked_input_probe_native :: proc(pid: i32, window_id: u32, _: rawptr) -> Locked_Input_Window_State {
	locked := cua_hal_is_screen_locked()
	if !locked {
		return Locked_Input_Window_State{locked = false}
	}
	onscreen := false
	sibs := cua_hal_locked_on_screen_siblings(pid, window_id, &onscreen)
	return Locked_Input_Window_State{
		locked          = true,
		target_onscreen = onscreen,
		sibling_count   = int(sibs),
	}
}

locked_input_is_screen_locked :: proc() -> bool {
	if g_locked_input_test_hooks.active && g_locked_input_test_hooks.probe != nil {
		return g_locked_input_test_hooks.probe(0, 0, g_locked_input_test_hooks.userdata).locked
	}
	return cua_hal_is_screen_locked()
}

locked_input_probe_window :: proc(pid: i32, window_id: u32, hooks: ^Locked_Input_Hooks = nil) -> Locked_Input_Window_State {
	h := hooks
	if h == nil && g_locked_input_test_hooks.active {
		h = &g_locked_input_test_hooks
	}
	if h != nil && h.probe != nil {
		return h.probe(pid, window_id, h.userdata)
	}
	return locked_input_probe_native(pid, window_id, nil)
}

@(private = "file")
locked_input_send_key_native :: proc(pid: i32, window_id: u32, key: string, mods: u8, phys_keys: bool, _: rawptr) -> (rc: i32, method: string) {
	mbuf: [64]u8
	g := coord_pid_lock(pid)
	rc = cua_hal_post_key_locked_only(
		pid,
		window_id,
		strings.clone_to_cstring(key, context.temp_allocator),
		u32(mods),
		phys_keys,
		&mbuf[0],
		i32(len(mbuf)),
	)
	coord_pid_unlock(g)
	return rc, strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator)
}

@(private = "file")
locked_input_send_text_native :: proc(pid: i32, window_id: u32, chunk: string, phys_keys: bool, _: rawptr) -> (rc: i32, method: string) {
	mbuf: [64]u8
	g := coord_pid_lock(pid)
	rc = cua_hal_post_text_locked_only(
		pid,
		window_id,
		strings.clone_to_cstring(chunk, context.temp_allocator),
		phys_keys,
		&mbuf[0],
		i32(len(mbuf)),
	)
	coord_pid_unlock(g)
	return rc, strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator)
}

locked_input_rc_to_decision :: proc(rc: i32) -> Locked_Input_Decision {
	switch rc {
	case CUA_LOCKED_DELIVER_OK:
		return Locked_Input_Decision{allow = true, keys_only = true}
	case CUA_LOCKED_DELIVER_UNLOCKED_ABORT:
		return Locked_Input_Decision{
			allow           = false,
			reason_code     = .Unlocked_Mid_Input,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: macOS session unlocked mid-input; aborted remaining keystrokes",
		}
	case CUA_LOCKED_DELIVER_OFFSCREEN_ABORT:
		return Locked_Input_Decision{
			allow           = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: target window is no longer on-screen; aborted remaining keystrokes",
		}
	case CUA_LOCKED_DELIVER_SIBLING_ABORT:
		return Locked_Input_Decision{
			allow           = false,
			reason_code     = .Same_Pid_Keyboard_Ambiguity,
			reason_code_str = "same_pid_keyboard_ambiguity",
			detail          = "same_pid_keyboard_ambiguity: sibling on-screen window appeared mid-input; aborted remaining keystrokes",
		}
	case CUA_LOCKED_DELIVER_POLICY_REFUSED:
		return Locked_Input_Decision{
			allow           = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "screen_locked: locked-screen keystroke delivery refused for protected or invalid target",
		}
	case:
		return Locked_Input_Decision{
			allow           = false,
			reason_code     = .Screen_Locked,
			reason_code_str = "screen_locked",
			detail          = "locked-screen keystroke delivery failed",
		}
	}
}

// Slices `text` into UTF-8 chunks of at most `max_runes` runes without splitting
// any multibyte rune or a `\r\n` newline pair.
locked_input_next_chunk :: proc(text: string, max_runes := LOCKED_INPUT_TEXT_CHUNK_RUNES) -> (chunk: string, rest: string) {
	if len(text) == 0 do return "", ""
	cap_r := max_runes > 0 ? max_runes : LOCKED_INPUT_TEXT_CHUNK_RUNES
	byte_pos := 0
	runes := 0
	for byte_pos < len(text) && runes < cap_r {
		r, sz := utf8.decode_rune_in_string(text[byte_pos:])
		if sz <= 0 do sz = 1
		byte_pos += sz
		runes += 1
		// Keep CRLF intact in the same chunk.
		if r == '\r' && byte_pos < len(text) && text[byte_pos] == '\n' {
			byte_pos += 1
		}
	}
	return text[:byte_pos], text[byte_pos:]
}

Locked_Input_Deliver_Result :: struct {
	ok:          bool,
	aborted:     bool,
	reason_code: Locked_Input_Reason,
	err:         string,
	method:      string,
	chunks_sent: int,
	keys_sent:   int,
}

locked_input_deliver_key :: proc(
	pid: i32,
	window_id: u32,
	key: string,
	mods: u8,
	phys_keys: bool,
	hooks: ^Locked_Input_Hooks = nil,
) -> Locked_Input_Deliver_Result {
	st := locked_input_probe_window(pid, window_id, hooks)
	cont := decide_locked_input_continue(st)
	if !cont.allow {
		return Locked_Input_Deliver_Result{
			ok          = false,
			aborted     = true,
			reason_code = cont.reason_code,
			err         = cont.detail,
			method      = cont.reason_code_str,
		}
	}

	h := hooks
	if h == nil && g_locked_input_test_hooks.active {
		h = &g_locked_input_test_hooks
	}
	rc: i32
	method: string
	if h != nil && h.send_key != nil {
		rc, method = h.send_key(pid, window_id, key, mods, phys_keys, h.userdata)
	} else {
		rc, method = locked_input_send_key_native(pid, window_id, key, mods, phys_keys, nil)
	}
	if rc != CUA_LOCKED_DELIVER_OK {
		d := locked_input_rc_to_decision(rc)
		return Locked_Input_Deliver_Result{
			ok          = false,
			aborted     = rc == CUA_LOCKED_DELIVER_UNLOCKED_ABORT || rc == CUA_LOCKED_DELIVER_OFFSCREEN_ABORT || rc == CUA_LOCKED_DELIVER_SIBLING_ABORT,
			reason_code = d.reason_code,
			err         = d.detail,
			method      = len(d.reason_code_str) > 0 ? d.reason_code_str : "locked_key_failed",
		}
	}
	return Locked_Input_Deliver_Result{
		ok        = true,
		method    = len(method) > 0 ? method : "skylight_locked_key",
		keys_sent = 1,
	}
}

// Strict keys-only text delivery while screen-locked:
// - Never calls AX value write, AX readback, focus click, or clipboard paste.
// - Never logs or embeds `a.text` in errors or delivery metadata.
// - Re-verifies lock state + sole on-screen window right before every key and
//   every text chunk, aborting cleanly on unlock or sibling appearance.
locked_input_deliver_fill :: proc(
	pid: i32,
	window_id: u32,
	a: Act_Fill,
	phys_keys: bool,
	hooks: ^Locked_Input_Hooks = nil,
) -> Locked_Input_Deliver_Result {
	res: Locked_Input_Deliver_Result
	res.ok = true
	res.method = "skylight_locked_text"

	// Mode preparation via keys-only (zero AX, zero focus click).
	switch a.mode {
	case .Replace:
		k1 := locked_input_deliver_key(pid, window_id, "a", 8 /* Cmd+A */, phys_keys, hooks)
		if !k1.ok {
			k1.chunks_sent = res.chunks_sent
			k1.keys_sent += res.keys_sent
			return k1
		}
		res.keys_sent += k1.keys_sent
		k2 := locked_input_deliver_key(pid, window_id, "Backspace", 0, phys_keys, hooks)
		if !k2.ok {
			k2.chunks_sent = res.chunks_sent
			k2.keys_sent += res.keys_sent
			return k2
		}
		res.keys_sent += k2.keys_sent
	case .Start:
		if !phys_keys {
			k1 := locked_input_deliver_key(pid, window_id, "ArrowUp", 8, false, hooks)
			if !k1.ok do return k1
			res.keys_sent += k1.keys_sent
		}
	case .End:
		if !phys_keys {
			k1 := locked_input_deliver_key(pid, window_id, "ArrowDown", 8, false, hooks)
			if !k1.ok do return k1
			res.keys_sent += k1.keys_sent
		}
	case .Insert:
		// Type directly at current caret with zero prep keys.
	}

	h := hooks
	if h == nil && g_locked_input_test_hooks.active {
		h = &g_locked_input_test_hooks
	}

	rest := a.text
	for len(rest) > 0 {
		chunk: string
		chunk, rest = locked_input_next_chunk(rest, LOCKED_INPUT_TEXT_CHUNK_RUNES)

		// Re-check lock + sole on-screen window immediately before every chunk.
		st := locked_input_probe_window(pid, window_id, hooks)
		cont := decide_locked_input_continue(st)
		if !cont.allow {
			res.ok = false
			res.aborted = true
			res.reason_code = cont.reason_code
			res.err = cont.detail
			res.method = cont.reason_code_str
			return res
		}

		rc: i32
		method: string
		if h != nil && h.send_text != nil {
			rc, method = h.send_text(pid, window_id, chunk, phys_keys, h.userdata)
		} else {
			rc, method = locked_input_send_text_native(pid, window_id, chunk, phys_keys, nil)
		}
		if rc != CUA_LOCKED_DELIVER_OK {
			d := locked_input_rc_to_decision(rc)
			res.ok = false
			res.aborted = rc == CUA_LOCKED_DELIVER_UNLOCKED_ABORT || rc == CUA_LOCKED_DELIVER_OFFSCREEN_ABORT || rc == CUA_LOCKED_DELIVER_SIBLING_ABORT
			res.reason_code = d.reason_code
			res.err = d.detail
			res.method = len(d.reason_code_str) > 0 ? d.reason_code_str : "locked_text_failed"
			return res
		}
		res.chunks_sent += 1
		if len(method) > 0 do res.method = method
	}

	if a.submit {
		ks := locked_input_deliver_key(pid, window_id, "Enter", 0, phys_keys, hooks)
		if !ks.ok {
			ks.chunks_sent = res.chunks_sent
			ks.keys_sent += res.keys_sent
			return ks
		}
		res.keys_sent += ks.keys_sent
	}
	return res
}
