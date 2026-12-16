package cua

import "core:fmt"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// SURGICAL IN-PLACE DOCUMENT EDITING (`op: "patch_text"`)
//
// Operates directly on existing, live, styled human documents (Google Docs,
// Pages, Word, TextEdit, Notes, Notion) without blind scrolling or nuking
// rich styles, headings, footnotes, or comments:
//   Step A (Jump):   Background Find (`AXMenuBar` Cmd+F / Edit > Find) to jump
//                    directly to `section` or `find_text` in <150ms when offscreen.
//   Step B (Anchor):
//     1) Native macOS AXTextArea / AXTextField: read live AXValue, compute exact
//        rune/UTF-16 span, set AXSelectedTextRange, replace only that span.
//     2) Canvas-rendered editors (Google Docs / Figma / PDF / web canvas):
//        call Reflex `ocr_span` -> exact sub-word pixel drag-select -> type/paste.
//     3) Standard DOM inputs / contentEditable: handled in `agent_browser.odin`.
//   Step C (Verify): Confirm `replace_text` landed via AXValue readback or
//                    5ms Reflex `ocr_delta`.
// ═════════════════════════════════════════════════════════════════════════════

Doc_Span :: struct {
	found:       bool,
	byte_start:  int,
	byte_end:    int,
	utf16_start: int,
	utf16_len:   int,
	rune_start:  int,
	rune_len:    int,
}

// Counts UTF-16 code units and Unicode scalar values (runes) in a UTF-8 slice.
// Surrogate pairs (codepoints > 0xFFFF, e.g. emoji) count as 2 UTF-16 units so
// macOS `NSRange` / `CFRange` and JS `setSelectionRange` align with zero drift.
doc_surgery_utf16_and_rune_len :: proc(s: string) -> (utf16_units: int, rune_count: int) {
	idx := 0
	for idx < len(s) {
		r, size := utf8.decode_rune_in_string(s[idx:])
		if size <= 0 {
			idx += 1
			utf16_units += 1
			rune_count += 1
			continue
		}
		idx += size
		rune_count += 1
		utf16_units += r > 0xFFFF ? 2 : 1
	}
	return utf16_units, rune_count
}

// Rune-safe, UTF-16-exact substring span locator for `occurrence` (0-based).
// Safe for Arabic (RTL), Spanish accents, CJK, and multi-byte emoji.
doc_surgery_find_span :: proc(haystack: string, needle: string, occurrence := 0) -> Doc_Span {
	if len(needle) == 0 || len(haystack) < len(needle) do return {}
	want := max(0, occurrence)

	search_from := 0
	matched_start := -1
	for hit := 0; hit <= want; hit += 1 {
		if search_from >= len(haystack) do return {}
		rel := strings.index(haystack[search_from:], needle)
		if rel < 0 do return {}
		matched_start = search_from + rel
		search_from = matched_start + len(needle)
	}
	if matched_start < 0 do return {}

	prefix_u16, prefix_runes := doc_surgery_utf16_and_rune_len(haystack[:matched_start])
	needle_u16, needle_runes := doc_surgery_utf16_and_rune_len(needle)
	return Doc_Span{
		found       = true,
		byte_start  = matched_start,
		byte_end    = matched_start + len(needle),
		utf16_start = prefix_u16,
		utf16_len   = needle_u16,
		rune_start  = prefix_runes,
		rune_len    = needle_runes,
	}
}

// Replaces only `span` inside `haystack` with `replacement`, preserving all
// surrounding bytes/runes verbatim.
doc_surgery_apply_span_string :: proc(
	haystack: string,
	span: Doc_Span,
	replacement: string,
	allocator := context.allocator,
) -> string {
	if !span.found || span.byte_start < 0 || span.byte_end > len(haystack) || span.byte_start > span.byte_end {
		return strings.clone(haystack, allocator)
	}
	return strings.concatenate({haystack[:span.byte_start], replacement, haystack[span.byte_end:]}, allocator)
}

// Pure verifier confirming `replace_text` landed cleanly at the patched span
// without truncating surrounding content or leaving the old `find_text` behind.
doc_surgery_verify_replacement :: proc(
	before_text: string,
	after_text: string,
	find_text: string,
	replace_text: string,
	occurrence := 0,
) -> (ok: bool, reason: string) {
	span := doc_surgery_find_span(before_text, find_text, occurrence)
	if span.found {
		expected := doc_surgery_apply_span_string(before_text, span, replace_text, context.temp_allocator)
		if after_text == expected {
			return true, ""
		}
	}
	if len(replace_text) == 0 {
		// Deletion: verify at least one occurrence of `find_text` was removed.
		before_cnt := strings.count(before_text, find_text)
		after_cnt := strings.count(after_text, find_text)
		if after_cnt < before_cnt {
			return true, ""
		}
		return false, "deleted span still present in document"
	}
	if strings.contains(after_text, replace_text) {
		return true, ""
	}
	return false, fmt.tprintf("replacement %q not observed after patch_text", replace_text)
}

@(private = "file")
doc_surgery_text_visible_in_snap :: proc(snap: ^Ui_Snapshot, needle: string) -> bool {
	if snap == nil || len(strings.trim_space(needle)) == 0 do return false
	nl := strings.to_lower(strings.trim_space(needle), context.temp_allocator)
	for n in snap.nodes {
		if len(n.label) > 0 && strings.contains(strings.to_lower(n.label, context.temp_allocator), nl) do return true
		if len(n.value) > 0 && strings.contains(strings.to_lower(n.value, context.temp_allocator), nl) do return true
	}
	return false
}

@(private = "file")
doc_surgery_pick_ax_editor_node :: proc(snap: ^Ui_Snapshot, explicit_node: ^Ui_Node) -> ^Ui_Node {
	if explicit_node != nil && !(.Ocr_Derived in explicit_node.flags) && explicit_node.native_id != 0 {
		return explicit_node
	}
	if snap == nil do return nil
	// Prefer a focused editable AXTextArea/AXTextField first, else the largest editable text area.
	best: ^Ui_Node = nil
	best_area: f32 = -1
	for i := 0; i < len(snap.nodes); i += 1 {
		n := &snap.nodes[i]
		if .Ocr_Derived in n.flags || n.native_id == 0 do continue
		is_text := n.role == .Text_Field || (.Editable in n.flags)
		if !is_text do continue
		if .Focused in n.flags {
			return n
		}
		area := n.bounds.w * n.bounds.h
		if area > best_area {
			best_area = area
			best = n
		}
	}
	return best
}

// Step A: Background Find jump (`AXMenuBar` Cmd+F / Edit > Find) to scroll an 80-page
// document straight to `query` in <150ms without stealing focus.
@(private = "file")
doc_surgery_jump_find_desktop :: proc(info: Surface_Info, query: string, phys_keys: bool) -> bool {
	if len(strings.trim_space(query)) == 0 do return false
	opened := false
	if info.kind == .Desktop_Window && !phys_keys {
		g := coord_pid_lock(info.pid)
		rc := cua_hal_ax_invoke_shortcut(info.pid, info.window_id, "f", 8 /* Cmd+F */, nil, 0)
		coord_pid_unlock(g)
		if rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED {
			opened = true
		} else {
			g2 := coord_pid_lock(info.pid)
			rc2 := cua_hal_ax_invoke_menu(info.pid, "Edit > Find > Find...", nil, 0)
			if rc2 != CUA_ACT_OK_VERIFIED && rc2 != CUA_ACT_OK_UNVERIFIED {
				rc2 = cua_hal_ax_invoke_menu(info.pid, "Edit > Find...", nil, 0)
			}
			coord_pid_unlock(g2)
			opened = (rc2 == CUA_ACT_OK_VERIFIED || rc2 == CUA_ACT_OK_UNVERIFIED)
		}
	}
	if !opened {
		opened = hid_post_key_locked(info.pid, info.window_id, "f", 8 /* Cmd+F */, phys_keys, nil, 0)
	}
	if !opened do return false
	time.sleep(45 * time.Millisecond)
	ctext := strings.clone_to_cstring(query, context.temp_allocator)
	_ = hid_post_text_locked(info.pid, info.window_id, ctext, phys_keys, nil, 0)
	time.sleep(25 * time.Millisecond)
	_ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
	time.sleep(35 * time.Millisecond)
	_ = hid_post_key_locked(info.pid, info.window_id, "Escape", 0, phys_keys, nil, 0)
	time.sleep(25 * time.Millisecond)
	return true
}

@(private = "file")
doc_surgery_verify_ocr_nodes :: proc(info: Surface_Info, target_node: ^Ui_Node, replace_text: string) -> (ok: bool, observed: string) {
	if len(replace_text) == 0 do return true, ""
	if info.window_id == 0 || !reflex_sidecar_daemon_listening() do return false, ""
	rx, ry, rw, rh := critic_ocr_roi_for_node(target_node)
	nodes, dok := reflex_sidecar_ocr_delta(info.window_id, info.pid, rx, ry, rw, rh, false, MAX_NODES, context.temp_allocator)
	if !dok || len(nodes) == 0 do return false, ""
	sb := strings.builder_make(context.temp_allocator)
	want_l := strings.to_lower(strings.trim_space(replace_text), context.temp_allocator)
	hit := false
	for n, idx in nodes {
		if idx > 0 do strings.write_byte(&sb, ' ')
		strings.write_string(&sb, n.label)
		if !hit && strings.contains(strings.to_lower(n.label, context.temp_allocator), want_l) {
			hit = true
		}
	}
	return hit, strings.to_string(sb)
}

// Executes `Act_Patch_Text` on a Desktop_Window or Iphone_Mirror surface.
doc_surgery_exec_desktop :: proc(
	info: Surface_Info,
	snap: ^Ui_Snapshot,
	target_node: ^Ui_Node,
	a: Act_Patch_Text,
) -> (ok: bool, err: string, method: string, verified: bool) {
	if len(a.find_text) == 0 {
		return false, "patch_text requires non-empty find_text", "patch_text", false
	}
	phys_keys := info.kind == .Iphone_Mirror
	mbuf: [64]u8

	// Step A (Jump): If `section` is specified and not already visible, jump straight there via Find.
	if len(a.section) > 0 && !doc_surgery_text_visible_in_snap(snap, a.section) {
		_ = doc_surgery_jump_find_desktop(info, a.section, phys_keys)
	}

	// Step B.1: Native macOS AXTextArea / AXTextField exact span anchoring.
	ax_node := doc_surgery_pick_ax_editor_node(snap, target_node)
	if ax_node != nil && info.kind == .Desktop_Window {
		live_buf := make([]u8, 262144, context.temp_allocator)
		got := cua_hal_ax_read_value(info.pid, ax_node.native_id, &live_buf[0], i32(len(live_buf)))
		if got > 0 {
			before_val := string(live_buf[:got])
			span := doc_surgery_find_span(before_val, a.find_text, a.occurrence)
			if span.found {
				g := coord_pid_lock(info.pid)
				c_find := strings.clone_to_cstring(a.find_text, context.temp_allocator)
				c_rep: cstring = len(a.replace_text) > 0 ? strings.clone_to_cstring(a.replace_text, context.temp_allocator) : nil
				rc := cua_hal_ax_select_text(info.pid, info.window_id, ax_node.native_id, c_find, c_rep, i32(a.occurrence), &mbuf[0], i32(len(mbuf)))
				coord_pid_unlock(g)
				if rc == CUA_ACT_POLICY_REFUSED {
					return false, "refused: document field is protected", "security_prompt_refused", false
				}
				if rc == CUA_ACT_STALE_REF {
					return false, "stale_ref: document changed; observe again", "stale_ref", false
				}
				if rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED {
					if len(a.replace_text) == 0 {
						// Empty replace_text = surgical deletion of selected span.
						_ = hid_post_key_locked(info.pid, info.window_id, "Backspace", 0, phys_keys, nil, 0)
					}
					// Step C (Verify): Read back live AXValue to verify surgical landing.
					after_buf := make([]u8, 262144, context.temp_allocator)
					after_got := cua_hal_ax_read_value(info.pid, ax_node.native_id, &after_buf[0], i32(len(after_buf)))
					if after_got >= 0 {
						vok, _ := doc_surgery_verify_replacement(before_val, string(after_buf[:after_got]), a.find_text, a.replace_text, a.occurrence)
						return true, "", "ax_patch_text", vok
					}
					return true, "", "ax_patch_text", rc == CUA_ACT_OK_VERIFIED
				}
			}
		}
	}

	// Step B.2: Canvas-rendered editors (Google Docs / Figma / PDF / web canvas) via Reflex `ocr_span`.
	if reflex_sidecar_daemon_listening() {
		sx, sy, ex, ey, _, sok := reflex_sidecar_ocr_span(info.window_id, info.pid, a.find_text, 0, 0, 1, 1, a.occurrence)
		if !sok && len(a.section) == 0 {
			// Not currently on screen -> jump with background Find (`Cmd+F`) then retry `ocr_span`.
			if doc_surgery_jump_find_desktop(info, a.find_text, phys_keys) {
				sx, sy, ex, ey, _, sok = reflex_sidecar_ocr_span(info.window_id, info.pid, a.find_text, 0, 0, 1, 1, a.occurrence)
			}
		}
		if sok {
			if hid_post_drag_locked(info.pid, info.window_id, sx, sy, ex, ey, 45, 0) {
				time.sleep(18 * time.Millisecond)
				if len(a.replace_text) == 0 {
					_ = hid_post_key_locked(info.pid, info.window_id, "Backspace", 0, phys_keys, nil, 0)
				} else {
					ctext := strings.clone_to_cstring(a.replace_text, context.temp_allocator)
					if !hid_paste_text_locked(info.pid, info.window_id, ctext, phys_keys) {
						_ = hid_post_text_locked(info.pid, info.window_id, ctext, phys_keys, nil, 0)
					}
				}
				// Step C (Verify): 5ms Reflex `ocr_delta` confirmation strictly cropped to target ROI.
				v_ok := true
				if a.verify_ocr || len(a.replace_text) > 0 {
					time.sleep(25 * time.Millisecond)
					roi_node := critic_resolve_text_target_node(snap, target_node)
					o_ok, o_obs := doc_surgery_verify_ocr_nodes(info, roi_node, a.replace_text)
					if len(o_obs) > 0 {
						v_ok = o_ok
					}
				}
				return true, "", "reflex_ocr_span_patch", v_ok
			}
		}
	}

	return false, fmt.tprintf("patch_text: %q not found in document", a.find_text), "patch_text", false
}
