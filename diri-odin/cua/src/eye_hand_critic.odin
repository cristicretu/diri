package cua

import "core:fmt"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// HUMAN EYE-HAND FEEDBACK LOOP — POST-ACTION MICRO-CRITIC
//
// Gives agents immediate post-action visual self-correction (~5ms `ocr_delta`
// + ~0.36ms Metal `canvas_inspect`) on `fill`, `patch_text`, and `drag`:
//   - Text-Landing Critic: confirms intended text landed cleanly with no
//     leftover prefix (e.g. failed Cmd+A) and no dropped Unicode/RTL/accent
//     characters. When `auto_fix: true`, performs one clean atomic retry via
//     AXMenuBar Select All + atomic replace and returns `{critic_ok, auto_fixed,
//     observed_delta}`.
//   - Canvas Layout Critic: calls `reflex_sidecar_canvas_inspect` before/after
//     drag/canvas ops to detect abnormal zoom (<50%, e.g. tldraw 5% zoom) or
//     shape clipping/collision, auto-framing (`Shift+1` / `Cmd+0`) when
//     `auto_fix: true`.
// ═════════════════════════════════════════════════════════════════════════════

CRITIC_LOW_ZOOM_PCT :: f32(50.0)

Critic_Report :: struct {
	ran:            bool,
	critic_ok:      bool,
	auto_fixed:     bool,
	observed_delta: string, // Heap-cloned into report allocator
	warning:        string, // Heap-cloned into report allocator

	// Canvas inspection fields (populated when `has_canvas == true`)
	has_canvas:     bool,
	zoom_pct:       f32,
	is_zoom_normal: bool,
	free_rect:      Rect,
	occupied_ratio: f32,
	collision:      bool,
}

Text_Landing_Eval :: struct {
	ok:            bool,
	stray_prefix:  bool,
	dropped_chars: bool,
	reason:        string,
}

Canvas_Critic_Eval :: struct {
	ok:       bool,
	low_zoom: bool,
	collided: bool,
	warning:  string,
}

// Pure evaluator checking whether `expected` landed cleanly inside `observed`.
// Catches:
//   1. Leftover prefix from a failed Cmd+A in replace mode (e.g. "draftHello" when expecting "Hello").
//   2. Dropped non-ASCII Unicode / RTL (Arabic) / accented (Spanish/French) / emoji runes.
//   3. Missing / truncated output.
critic_evaluate_text_landing :: proc(
	expected: string,
	observed: string,
	is_replace_mode := true,
) -> Text_Landing_Eval {
	exp := strings.trim_space(expected)
	obs := strings.trim_space(observed)
	if len(exp) == 0 {
		if is_replace_mode && len(obs) > 0 {
			return Text_Landing_Eval{
				ok           = false,
				stray_prefix = true,
				reason       = fmt.tprintf("expected empty field after replace, observed %q", obs),
			}
		}
		return Text_Landing_Eval{ok = true}
	}
	if len(obs) == 0 {
		return Text_Landing_Eval{
			ok     = false,
			reason = fmt.tprintf("intended text %q did not appear (observed empty)", exp),
		}
	}

	// Verify every non-ASCII rune (Arabic, Spanish accents, CJK, emoji) in `exp` survived in `obs`.
	dropped_unicode := false
	{
		idx := 0
		for idx < len(exp) {
			r, sz := utf8.decode_rune_in_string(exp[idx:])
			if sz <= 0 {
				idx += 1
				continue
			}
			if r > 0x7F {
				rbuf, rlen := utf8.encode_rune(r)
				if !strings.contains(obs, string(rbuf[:rlen])) {
					dropped_unicode = true
					break
				}
			}
			idx += sz
		}
	}
	if dropped_unicode {
		return Text_Landing_Eval{
			ok            = false,
			dropped_chars = true,
			reason        = fmt.tprintf("dropped Unicode/RTL/accent characters (expected %q, observed %q)", exp, obs),
		}
	}

	// Exact match (case-sensitive or exact substring in insert/patch mode).
	if obs == exp {
		return Text_Landing_Eval{ok = true}
	}

	// Check for leftover prefix/suffix in full-field replace mode.
	if pos := strings.index(obs, exp); pos >= 0 {
		if is_replace_mode {
			prefix := strings.trim_space(obs[:pos])
			suffix := strings.trim_space(obs[pos + len(exp):])
			if len(prefix) > 0 {
				return Text_Landing_Eval{
					ok           = false,
					stray_prefix = true,
					reason       = fmt.tprintf("leftover prefix %q before intended text %q", prefix, exp),
				}
			}
			if len(suffix) > 0 {
				return Text_Landing_Eval{
					ok     = false,
					reason = fmt.tprintf("leftover trailing text %q after intended text %q", suffix, exp),
				}
			}
		}
		return Text_Landing_Eval{ok = true}
	}

	// Case-insensitive match check (e.g. OCR capitalization variance on ASCII).
	exp_l := strings.to_lower(exp, context.temp_allocator)
	obs_l := strings.to_lower(obs, context.temp_allocator)
	if pos_l := strings.index(obs_l, exp_l); pos_l >= 0 {
		if is_replace_mode {
			prefix := strings.trim_space(obs[:pos_l])
			if len(prefix) > 0 {
				return Text_Landing_Eval{
					ok           = false,
					stray_prefix = true,
					reason       = fmt.tprintf("leftover prefix %q before intended text %q", prefix, exp),
				}
			}
		}
		return Text_Landing_Eval{ok = true}
	}

	return Text_Landing_Eval{
		ok     = false,
		reason = fmt.tprintf("text mismatch: expected %q, observed %q", exp, obs),
	}
}

// Pure evaluator checking a `Reflex_Canvas_Inspect_Result` readout before/after a canvas op.
// Flags low zoom (< 50%, e.g. tldraw's 5% zoom) and shape clipping/collision.
critic_evaluate_canvas_state :: proc(
	before_ci: Reflex_Canvas_Inspect_Result,
	after_ci: Reflex_Canvas_Inspect_Result,
	has_before: bool,
	drag_x0, drag_y0, drag_x1, drag_y1: f32,
	allocator := context.temp_allocator,
) -> Canvas_Critic_Eval {
	low_zoom := (after_ci.zoom_pct > 0 && after_ci.zoom_pct < CRITIC_LOW_ZOOM_PCT) || !after_ci.is_zoom_normal
	collided := after_ci.clipped || after_ci.collision
	if !collided {
		// Edge-clip heuristic when drag ends right on viewport edge or canvas is nearly saturated.
		if drag_x1 <= 0.01 || drag_x1 >= 0.99 || drag_y1 <= 0.01 || drag_y1 >= 0.99 {
			collided = true
		} else if after_ci.occupied_ratio >= 0.92 && (!has_before || after_ci.occupied_ratio > before_ci.occupied_ratio) {
			collided = true
		}
		_ = drag_x0
		_ = drag_y0
	}

	if !low_zoom && !collided {
		return Canvas_Critic_Eval{ok = true}
	}
	parts := make([dynamic]string, 0, 2, context.temp_allocator)
	if low_zoom {
		append(&parts, fmt.tprintf("canvas zoom %.1f%% is below normal (>=50%%)", after_ci.zoom_pct))
	}
	if collided {
		append(&parts, fmt.tprintf("canvas shape clipped or collided (occupied=%.0f%%)", after_ci.occupied_ratio * 100.0))
	}
	return Canvas_Critic_Eval{
		ok       = false,
		low_zoom = low_zoom,
		collided = collided,
		warning  = strings.join(parts[:], "; ", allocator),
	}
}

Critic_Ocr_Proc :: proc(info: Surface_Info, rx, ry, rw, rh: f32, allocator := context.temp_allocator) -> (text: string, ok: bool)

@(private = "file")
g_critic_ocr_override: Critic_Ocr_Proc

// Installs an optional OCR readback hook (used by unit tests to assert strict ROI cropping
// and simulate OCR misreads deterministically without touching live GUI windows).
critic_set_ocr_override :: proc(fn: Critic_Ocr_Proc) -> Critic_Ocr_Proc {
	prev := g_critic_ocr_override
	g_critic_ocr_override = fn
	return prev
}

// Resolves the target editable text node from the latest snapshot when no explicit
// ref/role/name was passed (e.g. `patch_text` or focused `fill`).
critic_resolve_text_target_node :: proc(snap: ^Ui_Snapshot, explicit_node: ^Ui_Node) -> ^Ui_Node {
	if explicit_node != nil do return explicit_node
	if snap == nil do return nil

	best_text: ^Ui_Node = nil
	best_area: f32 = -1
	fallback_focused: ^Ui_Node = nil
	for i := 0; i < len(snap.nodes); i += 1 {
		n := &snap.nodes[i]
		is_text := n.role == .Text_Field || (.Editable in n.flags)
		if !(.Ocr_Derived in n.flags) && is_text {
			if .Focused in n.flags {
				if n.native_id != 0 do return n
				if fallback_focused == nil do fallback_focused = n
			}
			area := n.bounds.w * n.bounds.h
			if area > best_area || (area == best_area && best_text != nil && best_text.native_id == 0 && n.native_id != 0) {
				best_area = area
				best_text = n
			}
		} else if .Focused in n.flags && fallback_focused == nil && n.bounds.w > 0.02 && n.bounds.h > 0.01 {
			fallback_focused = n
		}
	}
	if fallback_focused != nil do return fallback_focused
	return best_text
}

// Computes a strict normalized ROI cropped to `target_node.bounds` so window toolbars,
// titlebars, and rulers never bleed into `ocr_delta` verification.
critic_ocr_roi_for_node :: proc(target_node: ^Ui_Node) -> (rx, ry, rw, rh: f32) {
	if target_node != nil && target_node.bounds.w > 0.01 && target_node.bounds.h > 0.01 {
		rx = clamp(target_node.bounds.x, f32(0), f32(0.99))
		ry = clamp(target_node.bounds.y, f32(0), f32(0.99))
		rw = clamp(target_node.bounds.w, f32(0.01), f32(1.0) - rx)
		rh = clamp(target_node.bounds.h, f32(0.01), f32(1.0) - ry)
		return rx, ry, rw, rh
	}
	return 0, 0, 1, 1
}

@(private = "file")
critic_read_ax_text :: proc(
	reg: ^Surface_Registry,
	info: Surface_Info,
	target_node: ^Ui_Node,
	allocator := context.temp_allocator,
) -> (observed: string, got: bool) {
	// 1) Mock surface readback (for deterministic tests).
	if info.kind == .Mock_Surface {
		if m := registry_find_mock(reg, info.id); m != nil {
			if target_node != nil {
				for mn in m.nodes {
					if mn.native_id == target_node.native_id {
						return strings.clone(mn.value, allocator), true
					}
				}
			}
			for mn in m.nodes {
				if .Focused in mn.flags || mn.role == .Text_Field || (.Editable in mn.flags) {
					return strings.clone(mn.value, allocator), true
				}
			}
		}
		return "", false
	}

	// 2) Live macOS AXValue readback (sub-millisecond, exact Unicode, zero OCR noise).
	if info.kind == .Desktop_Window && target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.native_id != 0 {
		buf := make([]u8, 262144, context.temp_allocator)
		n := cua_hal_ax_read_value(info.pid, target_node.native_id, &buf[0], i32(len(buf)))
		if n >= 0 {
			return strings.clone(string(buf[:n]), allocator), true
		}
	}
	return "", false
}

@(private = "file")
critic_read_ocr_text :: proc(
	info: Surface_Info,
	target_node: ^Ui_Node,
	allocator := context.temp_allocator,
) -> (observed: string, got: bool) {
	rx, ry, rw, rh := critic_ocr_roi_for_node(target_node)
	if g_critic_ocr_override != nil {
		return g_critic_ocr_override(info, rx, ry, rw, rh, allocator)
	}
	if (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) && info.window_id != 0 && reflex_sidecar_daemon_listening() {
		if nodes, ok := reflex_sidecar_ocr_delta(info.window_id, info.pid, rx, ry, rw, rh, false, 64, context.temp_allocator); ok && len(nodes) > 0 {
			sb := strings.builder_make(allocator)
			for n, idx in nodes {
				if idx > 0 do strings.write_byte(&sb, ' ')
				strings.write_string(&sb, n.label)
			}
			return strings.to_string(sb), true
		}
	}
	return "", false
}

@(private = "file")
critic_read_live_text :: proc(
	reg: ^Surface_Registry,
	info: Surface_Info,
	target_node: ^Ui_Node,
	allocator := context.temp_allocator,
) -> (observed: string, got: bool) {
	if ax_obs, ax_ok := critic_read_ax_text(reg, info, target_node, allocator); ax_ok {
		return ax_obs, true
	}
	return critic_read_ocr_text(info, target_node, allocator)
}

// Runs the post-action Text-Landing Micro-Critic for `fill`.
// When `auto_fix` is true AND `is_replace_mode` is true (full-field replacement),
// retries cleanly ONCE via AXMenuBar Select All + atomic replace and re-verifies.
// NEVER performs a full-field overwrite when `is_replace_mode` is false so surrounding
// document content can never be destroyed.
critic_verify_text_action :: proc(
	reg: ^Surface_Registry,
	info: Surface_Info,
	target_node: ^Ui_Node,
	expected_text: string,
	is_replace_mode: bool,
	auto_fix: bool,
	allocator := context.allocator,
) -> Critic_Report {
	rep := Critic_Report{ran = true, critic_ok = true}

	obs, got := critic_read_live_text(reg, info, target_node, context.temp_allocator)
	if !got {
		return rep
	}
	ev := critic_evaluate_text_landing(expected_text, obs, is_replace_mode)
	if ev.ok {
		rep.critic_ok = true
		rep.observed_delta = strings.clone(obs, allocator)
		return rep
	}
	// Fresh post-vsync frame retry before declaring mismatch on GPU/Metal editors (e.g. Zed GPUI):
	// prevents stale pre-paste OCR frames from triggering false-negative retries!
	if info.kind == .Desktop_Window && info.window_id != 0 && g_critic_ocr_override == nil {
		pre_h := cua_hal_window_frame_hash(info.window_id, 0, 0, 1, 1)
		deadline := time.tick_now()
		for int(time.duration_milliseconds(time.tick_since(deadline))) < 110 {
			time.sleep(20 * time.Millisecond)
			cur_h := cua_hal_window_frame_hash(info.window_id, 0, 0, 1, 1)
			if cur_h != 0 && cur_h != pre_h {
				break
			}
		}
		if obs_fresh, got_f := critic_read_live_text(reg, info, target_node, context.temp_allocator); got_f {
			ev_f := critic_evaluate_text_landing(expected_text, obs_fresh, is_replace_mode)
			if ev_f.ok {
				rep.critic_ok = true
				rep.observed_delta = strings.clone(obs_fresh, allocator)
				return rep
			}
			obs = obs_fresh
			ev = ev_f
		}
	}

	if auto_fix && is_replace_mode {
		fixed_attempted := false
		if info.kind == .Mock_Surface {
			if m := registry_find_mock(reg, info.id); m != nil {
				for &mn in m.nodes {
					if (target_node != nil && mn.native_id == target_node.native_id) || (target_node == nil && (.Focused in mn.flags || mn.role == .Text_Field)) {
						delete(mn.value)
						mn.value = strings.clone(expected_text)
						fixed_attempted = true
						break
					}
				}
			}
		} else if info.kind == .Desktop_Window || info.kind == .Iphone_Mirror {
			phys_keys := info.kind == .Iphone_Mirror
			if info.kind == .Desktop_Window && target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.native_id != 0 {
				g := coord_pid_lock(info.pid)
				_ = cua_hal_ax_invoke_shortcut(info.pid, info.window_id, "a", 8 /* AXMenuBar Select All */, nil, 0)
				rc := cua_hal_ax_set_value_verified(info.pid, info.window_id, target_node.native_id, strings.clone_to_cstring(expected_text, context.temp_allocator), false, nil, 0)
				coord_pid_unlock(g)
				fixed_attempted = (rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED)
			}
			if !fixed_attempted {
				if info.kind == .Desktop_Window && !phys_keys {
					g := coord_pid_lock(info.pid)
					rc_a := cua_hal_ax_invoke_shortcut(info.pid, info.window_id, "a", 8, nil, 0)
					coord_pid_unlock(g)
					if rc_a != CUA_ACT_OK_VERIFIED {
						_ = hid_post_key_locked(info.pid, info.window_id, "a", 8, phys_keys, nil, 0)
					}
				} else {
					_ = hid_post_key_locked(info.pid, info.window_id, "a", 8, phys_keys, nil, 0)
				}
				time.sleep(20 * time.Millisecond)
				_ = hid_post_key_locked(info.pid, info.window_id, "Backspace", 0, phys_keys, nil, 0)
				time.sleep(20 * time.Millisecond)
				if len(expected_text) > 0 {
					ctext := strings.clone_to_cstring(expected_text, context.temp_allocator)
					if !hid_paste_text_locked(info.pid, info.window_id, ctext, phys_keys) {
						_ = hid_post_text_locked(info.pid, info.window_id, ctext, phys_keys, nil, 0)
					}
				}
				fixed_attempted = true
				time.sleep(30 * time.Millisecond)
			}
		}

		if fixed_attempted {
			if obs2, got2 := critic_read_live_text(reg, info, target_node, context.temp_allocator); got2 {
				ev2 := critic_evaluate_text_landing(expected_text, obs2, is_replace_mode)
				rep.observed_delta = strings.clone(obs2, allocator)
				rep.critic_ok = ev2.ok
				rep.auto_fixed = ev2.ok
				if !ev2.ok && len(ev2.reason) > 0 {
					rep.warning = strings.clone(ev2.reason, allocator)
				}
				return rep
			}
		}
	}

	rep.critic_ok = false
	rep.observed_delta = strings.clone(obs, allocator)
	if len(ev.reason) > 0 {
		if auto_fix && !is_replace_mode {
			rep.warning = fmt.aprintf("%s (full-field auto_fix skipped to preserve surrounding content)", ev.reason, allocator = allocator)
		} else {
			rep.warning = strings.clone(ev.reason, allocator)
		}
	}
	return rep
}

// Runs the post-action Micro-Critic specifically for surgical `Act_Patch_Text`.
// 1. Verifies via exact AXValue substring readback first (fast, zero OCR noise).
// 2. Only calls strictly ROI-cropped `ocr_delta` when AXValue is unavailable or
//    `a.verify_ocr` is explicitly set.
// 3. NEVER executes a full-field Cmd+A / AXValue overwrite on `auto_fix: true`.
//    Only retries the surgical in-place patch if `find_text` is still present;
//    otherwise preserves the surrounding document intact and returns `critic_ok: false`.
critic_verify_patch_text_action :: proc(
	reg: ^Surface_Registry,
	info: Surface_Info,
	snap: ^Ui_Snapshot,
	explicit_node: ^Ui_Node,
	a: Act_Patch_Text,
	allocator := context.allocator,
) -> Critic_Report {
	rep := Critic_Report{ran = true, critic_ok = true}
	target_node := critic_resolve_text_target_node(snap, explicit_node)

	// 1) Fast exact AXValue / mock readback first.
	ax_obs, got_ax := critic_read_ax_text(reg, info, target_node, context.temp_allocator)
	if got_ax {
		ev_ax := critic_evaluate_text_landing(a.replace_text, ax_obs, false)
		if !ev_ax.ok && a.auto_fix && len(a.find_text) > 0 && strings.contains(ax_obs, a.find_text) {
			// Surgical in-place retry only — NEVER Cmd+A or full-field AXValue replace!
			retry_ok := false
			if info.kind == .Mock_Surface {
				retry_ok, _ = mock_exec_action(reg, info.id, a, target_node)
			} else if info.kind == .Desktop_Window {
				retry_ok, _, _, _ = doc_surgery_exec_desktop(info, snap, target_node, a)
			}
			if retry_ok {
				if ax_obs2, got_ax2 := critic_read_ax_text(reg, info, target_node, context.temp_allocator); got_ax2 {
					ev_ax2 := critic_evaluate_text_landing(a.replace_text, ax_obs2, false)
					ax_obs = ax_obs2
					ev_ax = ev_ax2
					if ev_ax2.ok {
						rep.auto_fixed = true
					}
				}
			}
		}

		if !ev_ax.ok {
			rep.critic_ok = false
			rep.auto_fixed = false
			rep.observed_delta = strings.clone(ax_obs, allocator)
			rep.warning = fmt.aprintf(
				"patch_text verification failed (document preserved intact; full-field overwrite refused): %s",
				ev_ax.reason,
				allocator = allocator,
			)
			return rep
		}

		// Exact AXValue verification succeeded! Only run ROI-cropped OCR if explicitly requested.
		if !a.verify_ocr {
			rep.critic_ok = true
			rep.observed_delta = strings.clone(ax_obs, allocator)
			return rep
		}

		ocr_obs, got_ocr := critic_read_ocr_text(info, target_node, context.temp_allocator)
		if !got_ocr {
			rep.critic_ok = true
			rep.observed_delta = strings.clone(ax_obs, allocator)
			return rep
		}
		ev_ocr := critic_evaluate_text_landing(a.replace_text, ocr_obs, false)
		if ev_ocr.ok {
			rep.critic_ok = true
			rep.observed_delta = strings.clone(ocr_obs, allocator)
			return rep
		}
		// OCR disagreed even though surgical edit already ran — NEVER wipe the document!
		rep.critic_ok = false
		rep.auto_fixed = false
		rep.observed_delta = strings.clone(ocr_obs, allocator)
		rep.warning = fmt.aprintf(
			"patch_text OCR verification mismatch (document preserved intact; full-field overwrite refused): %s",
			ev_ocr.reason,
			allocator = allocator,
		)
		return rep
	}

	// 2) AXValue unavailable (canvas editor / iPhone Mirror / Electron): fall back to strict ROI OCR.
	ocr_obs, got_ocr := critic_read_ocr_text(info, target_node, context.temp_allocator)
	if !got_ocr {
		return rep
	}
	ev_ocr := critic_evaluate_text_landing(a.replace_text, ocr_obs, false)
	if ev_ocr.ok {
		rep.critic_ok = true
		rep.observed_delta = strings.clone(ocr_obs, allocator)
		return rep
	}

	if a.auto_fix && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) && len(a.find_text) > 0 &&
	   strings.contains(strings.to_lower(ocr_obs, context.temp_allocator), strings.to_lower(a.find_text, context.temp_allocator)) {
		if rok, _, _, _ := doc_surgery_exec_desktop(info, snap, target_node, a); rok {
			if ocr_obs2, got_ocr2 := critic_read_ocr_text(info, target_node, context.temp_allocator); got_ocr2 {
				ev_ocr2 := critic_evaluate_text_landing(a.replace_text, ocr_obs2, false)
				rep.observed_delta = strings.clone(ocr_obs2, allocator)
				rep.critic_ok = ev_ocr2.ok
				rep.auto_fixed = ev_ocr2.ok
				if !ev_ocr2.ok {
					rep.warning = fmt.aprintf(
						"patch_text OCR verification failed after surgical retry (document preserved intact; full-field overwrite refused): %s",
						ev_ocr2.reason,
						allocator = allocator,
					)
				}
				return rep
			}
		}
	}

	rep.critic_ok = false
	rep.auto_fixed = false
	rep.observed_delta = strings.clone(ocr_obs, allocator)
	rep.warning = fmt.aprintf(
		"patch_text OCR verification failed (document preserved intact; full-field overwrite refused): %s",
		ev_ocr.reason,
		allocator = allocator,
	)
	return rep
}

// Runs the post-drag Canvas Layout Critic via `0.36ms` Metal `reflex_sidecar_canvas_inspect`.
// Warns immediately on low zoom (<50%) or collision/clipping, and auto-frames via
// `Shift+1` (fit-to-screen) / `Cmd+0` (reset zoom) when `auto_fix: true`.
critic_verify_canvas_drag :: proc(
	info: Surface_Info,
	before_ci: Reflex_Canvas_Inspect_Result,
	has_before: bool,
	drag_x0, drag_y0, drag_x1, drag_y1: f32,
	auto_fix: bool,
	allocator := context.allocator,
) -> Critic_Report {
	after_ci := reflex_sidecar_canvas_inspect(info.window_id, info.pid)
	if !after_ci.ok do return {}

	rep := Critic_Report{
		ran            = true,
		has_canvas     = true,
		zoom_pct       = after_ci.zoom_pct,
		is_zoom_normal = after_ci.is_zoom_normal,
		free_rect      = after_ci.free_rect,
		occupied_ratio = after_ci.occupied_ratio,
		collision      = after_ci.clipped || after_ci.collision,
	}
	ev := critic_evaluate_canvas_state(before_ci, after_ci, has_before, drag_x0, drag_y0, drag_x1, drag_y1, context.temp_allocator)
	if ev.ok {
		rep.critic_ok = true
		return rep
	}

	if auto_fix && ev.low_zoom {
		// Auto-frame: try Shift+1 (tldraw / Figma zoom-to-fit) then Cmd+0 (standard 100% reset).
		phys_keys := info.kind == .Iphone_Mirror
		_ = hid_post_key_locked(info.pid, info.window_id, "1", 1 /* Shift+1 */, phys_keys, nil, 0)
		time.sleep(60 * time.Millisecond)
		if after2 := reflex_sidecar_canvas_inspect(info.window_id, info.pid); after2.ok {
			if after2.zoom_pct < CRITIC_LOW_ZOOM_PCT && !after2.is_zoom_normal {
				_ = hid_post_key_locked(info.pid, info.window_id, "0", 8 /* Cmd+0 */, phys_keys, nil, 0)
				time.sleep(60 * time.Millisecond)
				if after3 := reflex_sidecar_canvas_inspect(info.window_id, info.pid); after3.ok {
					after2 = after3
				}
			}
			rep.zoom_pct = after2.zoom_pct
			rep.is_zoom_normal = after2.is_zoom_normal
			rep.free_rect = after2.free_rect
			rep.occupied_ratio = after2.occupied_ratio
			rep.collision = after2.clipped || after2.collision
			ev2 := critic_evaluate_canvas_state(before_ci, after2, has_before, drag_x0, drag_y0, drag_x1, drag_y1, context.temp_allocator)
			rep.critic_ok = ev2.ok
			rep.auto_fixed = ev2.ok || (after2.zoom_pct >= CRITIC_LOW_ZOOM_PCT && after2.is_zoom_normal)
			if !ev2.ok && len(ev2.warning) > 0 {
				rep.warning = strings.clone(ev2.warning, allocator)
			}
			return rep
		}
	}

	rep.critic_ok = false
	rep.collision = ev.collided
	if len(ev.warning) > 0 {
		rep.warning = strings.clone(ev.warning, allocator)
	}
	return rep
}

// Writes critic fields into an open JSON object builder (expects caller to have
// written at least one prior JSON key so leading commas are valid).
critic_write_json_fields :: proc(sb: ^strings.Builder, c: Critic_Report) {
	if !c.ran do return
	fmt.sbprintf(sb, `,"critic_ok":%s,"auto_fixed":%s`,
		c.critic_ok ? "true" : "false",
		c.auto_fixed ? "true" : "false",
	)
	if len(c.observed_delta) > 0 {
		strings.write_string(sb, `,"observed_delta":`)
		write_json_string(sb, c.observed_delta)
	}
	if len(c.warning) > 0 {
		strings.write_string(sb, `,"critic_warning":`)
		write_json_string(sb, c.warning)
	}
	if c.has_canvas {
		fmt.sbprintf(
			sb,
			`,"canvas":{{"zoom_pct":%.1f,"is_zoom_normal":%s,"free_rect":[%.4f,%.4f,%.4f,%.4f],"occupied_ratio":%.3f,"collision":%s}}`,
			c.zoom_pct,
			c.is_zoom_normal ? "true" : "false",
			c.free_rect.x, c.free_rect.y, c.free_rect.w, c.free_rect.h,
			c.occupied_ratio,
			c.collision ? "true" : "false",
		)
	}
}
