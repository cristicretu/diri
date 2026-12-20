package cua

import "core:fmt"
import "core:math"
import "core:math/bits"
import "core:mem"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// ACT-TIME TARGET GUARDS (`fast_path`: "off" | "shadow" | "guard")
//
// Pre-action target verification so agents can execute multi-step plans safely
// without paying for a full AX tree walk or DOM snapshot before every action:
//   1. O(1) Single-Element AX Fingerprint Guard (`cua_hal_ax_verify_target`):
//      verifies role, accessible label, normalized bounds drift, window_id,
//      and hit-test occlusion right before injecting input.
//   2. Micro Pixel-Crop Guard (64x64 -> 16x16 Rec.709 luma + 64-bit dHash):
//      for OCR / Canvas / Sparse-AX / Mirror / coordinate targets where AX
//      is unavailable. Evaluates normalized SAD + dHash Hamming distance with
//      pure-shift detection (+/-3 cells) and one animation-settle retry.
//   3. Modes:
//      - "off"    (default): zero overhead, standard behavior.
//      - "shadow" (log-only): evaluates guard & emits telemetry without blocking.
//      - "guard"  (strict): refuses cleanly BEFORE input injection with
//        structured `target_changed` reason + changed-region/snapshot hint.
// ═════════════════════════════════════════════════════════════════════════════

GUARD_DEFAULT_MOVE_THRESH    :: f32(0.04)  // 4% viewport center drift
GUARD_DEFAULT_RESIZE_THRESH  :: f32(0.35)  // 35% relative size change (with >1.5% abs guard)
GUARD_DEFAULT_SAD_THRESH     :: f32(0.14)  // Normalized L1 luma diff threshold (0..1)
GUARD_DEFAULT_DHASH_THRESH   :: 12         // Out of 64 bits
GUARD_DEFAULT_CROP_PX        :: i32(64)    // 64x64 micro-crop around (x, y)
GUARD_MAX_BATCH_CROPS        :: 64
GUARD_MICRO_LUMA_LEN         :: 256        // 16x16 downsampled luma
GUARD_COORD_CACHE_CAP        :: 16

Coord_Crop_Entry :: struct {
	valid:       bool,
	window_id:   u32,
	norm_x:      f32,
	norm_y:      f32,
	crop_w_norm: f32,
	crop_h_norm: f32,
	dhash:       u64,
	luma:        [GUARD_MICRO_LUMA_LEN]u8,
}

Coord_Crop_Cache :: struct {
	entries: []Coord_Crop_Entry,
	cursor:  int,
}

coord_crop_cache_destroy :: proc(cache: ^Coord_Crop_Cache) {
	if cache == nil do return
	delete(cache.entries)
	cache.entries = nil
	cache.cursor = 0
}

Target_Guard_Check :: struct {
	checked:        bool,
	passed:         bool,
	refused:        bool,
	shadow_drifted: bool,
	settled_retry:  bool,
	mode:           Fast_Path_Mode,
	reason:         Target_Guard_Reason,
	method:         string, // "ax_o1", "micro_crop", "mock_o1", "browser_dom"
	ref_label:      string, // "@3", "@e12", "coord(0.50,0.40)"
	detail:         string,
	elapsed_ms:     f64,
	pos_delta:      f32,
	size_delta:     f32,
	sad:            f32,
	dhash_dist:     int,
	has_shift:      bool,
	shift_dx:       int,
	shift_dy:       int,
	has_region:     bool,
	changed_region: Rect,
	snapshot_hint:  string,
}

Target_Guard_Report :: struct {
	active:         bool,
	mode:           Fast_Path_Mode,
	checks:         int,
	passed_checks:  int,
	target_changed: bool,
	shadow_drifted: bool,
	total_ms:       f64,
	last:           Target_Guard_Check,
}

Guard_Ax_Verify_Proc :: proc(
	pid: i32,
	window_id: u32,
	native_id: u64,
	fp: ^Target_Fingerprint,
	move_thresh: f32,
	resize_thresh: f32,
	out: ^Cua_Ax_Verify_Result,
) -> i32

Guard_Micro_Crop_Proc :: proc(
	window_id: u32,
	norm_x: f32,
	norm_y: f32,
	crop_px: i32,
	out: ^Cua_Micro_Crop,
) -> bool

@(private = "file")
g_guard_ax_override: Guard_Ax_Verify_Proc

@(private = "file")
g_guard_crop_override: Guard_Micro_Crop_Proc

@(private = "file")
g_guard_settle_ms: int = 55

target_guard_set_ax_override :: proc(fn: Guard_Ax_Verify_Proc) -> Guard_Ax_Verify_Proc {
	prev := g_guard_ax_override
	g_guard_ax_override = fn
	return prev
}

target_guard_set_crop_override :: proc(fn: Guard_Micro_Crop_Proc) -> Guard_Micro_Crop_Proc {
	prev := g_guard_crop_override
	g_guard_crop_override = fn
	return prev
}

target_guard_set_settle_delay_ms :: proc(ms: int) -> int {
	prev := g_guard_settle_ms
	g_guard_settle_ms = max(0, ms)
	return prev
}

// Computes the 64-bit horizontal gradient dHash from a 16x16 luma grid.
target_guard_micro_crop_dhash :: proc(luma: []u8) -> u64 {
	if len(luma) < GUARD_MICRO_LUMA_LEN do return 0
	cols := [9]int{0, 2, 4, 6, 8, 10, 12, 14, 15}
	dh: u64 = 0
	bit: uint = 0
	for r in 0 ..< 8 {
		y := r * 2
		for c in 0 ..< 8 {
			a := luma[y * 16 + cols[c]]
			b := luma[y * 16 + cols[c + 1]]
			if a > b {
				dh |= (u64(1) << bit)
			}
			bit += 1
		}
	}
	return dh
}

target_guard_hamming64 :: proc(a, b: u64) -> int {
	return int(bits.count_ones(a ~ b))
}

@(private = "file")
guard_norm_label :: proc(s: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(s)
	if len(trimmed) == 0 do return ""
	sb := strings.builder_make(0, len(trimmed), allocator)
	prev_ws := false
	for i := 0; i < len(trimmed); i += 1 {
		b := trimmed[i]
		is_ws := b == ' ' || b == '\t' || b == '\n' || b == '\r'
		if is_ws {
			if !prev_ws {
				strings.write_byte(&sb, ' ')
				prev_ws = true
			}
		} else {
			if b >= 'A' && b <= 'Z' {
				strings.write_byte(&sb, b + 32)
			} else {
				strings.write_byte(&sb, b)
			}
			prev_ws = false
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
guard_labels_match :: proc(expected, live: string) -> bool {
	if len(strings.trim_space(expected)) == 0 do return true
	en := guard_norm_label(expected, context.temp_allocator)
	ln := guard_norm_label(live, context.temp_allocator)
	if en == ln do return true
	// Snapshots truncate labels at 120 bytes; allow exact prefix match on long labels.
	if len(en) >= 100 && strings.has_prefix(ln, en) do return true
	return false
}

@(private = "file")
guard_region_around :: proc(cx, cy, w, h: f32) -> Rect {
	rw := clamp(w > 0.04 ? w : f32(0.12), f32(0.06), f32(0.50))
	rh := clamp(h > 0.04 ? h : f32(0.12), f32(0.06), f32(0.50))
	rx := clamp(cx - rw * 0.5, f32(0), f32(1) - rw)
	ry := clamp(cy - rh * 0.5, f32(0), f32(1) - rh)
	return Rect{x = rx, y = ry, w = rw, h = rh}
}

@(private = "file")
guard_hint_for_region :: proc(reason: Target_Guard_Reason, r: Rect, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(
		"target_changed(%s): re-observe region [%.3f,%.3f,%.3f,%.3f] or full snapshot before retrying",
		target_guard_reason_str(reason), r.x, r.y, r.w, r.h,
		allocator = allocator,
	)
}

// Pure deterministic evaluator comparing a read-time Target_Fingerprint against a live AX readout.
target_guard_eval_ax :: proc(
	fp: ^Target_Fingerprint,
	live: ^Cua_Ax_Verify_Result,
	move_thresh := GUARD_DEFAULT_MOVE_THRESH,
	resize_thresh := GUARD_DEFAULT_RESIZE_THRESH,
	allocator := context.temp_allocator,
) -> Target_Guard_Check {
	chk := Target_Guard_Check{
		checked   = true,
		method    = "ax_o1",
		ref_label = fp != nil && fp.ref > 0 ? fmt.aprintf("@%d", fp.ref, allocator = allocator) : "",
	}
	if fp == nil || live == nil {
		chk.reason = .Gone
		chk.detail = strings.clone("missing target fingerprint or live AX probe", allocator)
		return chk
	}

	m_thresh := move_thresh > 0 ? move_thresh : GUARD_DEFAULT_MOVE_THRESH
	r_thresh := resize_thresh > 0 ? resize_thresh : GUARD_DEFAULT_RESIZE_THRESH
	live_lbl := strings.trim_space(cstr_buf_to_string(live.live_label[:]))
	live_det := strings.trim_space(cstr_buf_to_string(live.detail[:]))
	fp_cx, fp_cy := rect_center(fp.bounds)
	reg_r := guard_region_around(fp_cx, fp_cy, max(fp.bounds.w * 2.0, f32(0.14)), max(fp.bounds.h * 2.0, f32(0.14)))

	// Honor explicit HAL error statuses first.
	switch live.status {
	case CUA_GUARD_GONE:
		chk.reason = .Gone
		chk.detail = strings.clone(len(live_det) > 0 ? live_det : "element disappeared or is stale", allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Gone, reg_r, allocator)
		return chk
	case CUA_GUARD_WINDOW_MISMATCH:
		chk.reason = .Window_Mismatch
		chk.detail = strings.clone(len(live_det) > 0 ? live_det : "element belongs to a different window", allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Window_Mismatch, reg_r, allocator)
		return chk
	case CUA_GUARD_HIT_TEST_MISMATCH:
		chk.reason = .Hit_Test_Mismatch
		chk.detail = strings.clone(len(live_det) > 0 ? live_det : "element is occluded by another control at hit-test center", allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Hit_Test_Mismatch, reg_r, allocator)
		return chk
	case CUA_GUARD_ROLE_CHANGED:
		chk.reason = .Role_Changed
		chk.detail = strings.clone(len(live_det) > 0 ? live_det : fmt.tprintf("role changed from %s to %s", node_role_short(fp.role), node_role_short(Node_Role(live.live_role))), allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Role_Changed, reg_r, allocator)
		return chk
	case CUA_GUARD_RELABELLED:
		chk.reason = .Relabelled
		chk.detail = strings.clone(len(live_det) > 0 ? live_det : fmt.tprintf("label changed from %q to %q", fp.label, live_lbl), allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Relabelled, reg_r, allocator)
		return chk
	case CUA_GUARD_MOVED:
		chk.reason = .Moved
		chk.pos_delta = live.pos_delta
		chk.detail = strings.clone(len(live_det) > 0 ? live_det : fmt.tprintf("center shifted by %.3f (> %.3f)", live.pos_delta, m_thresh), allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Moved, reg_r, allocator)
		return chk
	case CUA_GUARD_RESIZED:
		chk.reason = .Resized
		chk.size_delta = live.size_delta
		chk.detail = strings.clone(len(live_det) > 0 ? live_det : fmt.tprintf("size changed by %.0f%% (> %.0f%%)", live.size_delta * 100.0, r_thresh * 100.0), allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Resized, reg_r, allocator)
		return chk
	}

	// Cross-platform Odin-side invariant checks (covers mocks, Linux/Windows HALs, and overrides).
	if fp.window_id != 0 && live.live_window_id != 0 && live.live_window_id != fp.window_id {
		chk.reason = .Window_Mismatch
		chk.detail = fmt.aprintf("window changed from %d to %d", fp.window_id, live.live_window_id, allocator = allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Window_Mismatch, reg_r, allocator)
		return chk
	}

	live_role := Node_Role(live.live_role)
	if fp.role != .Generic && live_role != .Generic && live_role != fp.role {
		chk.reason = .Role_Changed
		chk.detail = fmt.aprintf("role changed from %s to %s", node_role_short(fp.role), node_role_short(live_role), allocator = allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Role_Changed, reg_r, allocator)
		return chk
	}

	if len(fp.label) > 0 && !guard_labels_match(fp.label, live_lbl) {
		chk.reason = .Relabelled
		chk.detail = fmt.aprintf("label changed from %q to %q", fp.label, live_lbl, allocator = allocator)
		chk.has_region = true
		chk.changed_region = reg_r
		chk.snapshot_hint = guard_hint_for_region(.Relabelled, reg_r, allocator)
		return chk
	}

	if fp.bounds.w > 0.001 && fp.bounds.h > 0.001 && (live.live_w > 0 || live.live_h > 0) {
		live_cx := live.live_x + live.live_w * 0.5
		live_cy := live.live_y + live.live_h * 0.5
		pd := max(math.abs(live_cx - fp_cx), math.abs(live_cy - fp_cy))
		dw_abs := math.abs(live.live_w - fp.bounds.w)
		dh_abs := math.abs(live.live_h - fp.bounds.h)
		sd := max(dw_abs / max(fp.bounds.w, f32(0.005)), dh_abs / max(fp.bounds.h, f32(0.005)))
		chk.pos_delta = pd
		chk.size_delta = sd
		if pd > m_thresh {
			chk.reason = .Moved
			chk.detail = fmt.aprintf("center shifted by %.3f (> %.3f)", pd, m_thresh, allocator = allocator)
			chk.has_region = true
			chk.changed_region = reg_r
			chk.snapshot_hint = guard_hint_for_region(.Moved, reg_r, allocator)
			return chk
		}
		if sd > r_thresh && max(dw_abs, dh_abs) > 0.015 {
			chk.reason = .Resized
			chk.detail = fmt.aprintf("size changed by %.0f%% (> %.0f%%)", sd * 100.0, r_thresh * 100.0, allocator = allocator)
			chk.has_region = true
			chk.changed_region = reg_r
			chk.snapshot_hint = guard_hint_for_region(.Resized, reg_r, allocator)
			return chk
		}
	}

	chk.passed = true
	chk.reason = .None
	return chk
}

@(private = "file")
guard_shifted_sad :: proc(ref_luma, live_luma: []u8, dx, dy: int) -> f32 {
	sum: u64 = 0
	cnt: u64 = 0
	for y in 0 ..< 16 {
		ly := y + dy
		if ly < 0 || ly >= 16 do continue
		for x in 0 ..< 16 {
			lx := x + dx
			if lx < 0 || lx >= 16 do continue
			a := int(ref_luma[y * 16 + x])
			b := int(live_luma[ly * 16 + lx])
			d := a - b
			if d < 0 do d = -d
			sum += u64(d)
			cnt += 1
		}
	}
	if cnt == 0 do return 1.0
	return f32(sum) / f32(cnt * 255)
}

// Pure deterministic micro-crop evaluator: compares read-time 16x16 luma + 64-bit dHash
// against an act-time micro-crop with normalized SAD, Hamming distance, and +/-3 cell pure-shift detection.
target_guard_eval_micro_crop :: proc(
	ref_luma: []u8,
	ref_dhash: u64,
	live_luma: []u8,
	live_dhash: u64,
	tx, ty: f32,
	crop_w_norm, crop_h_norm: f32,
	sad_thresh := GUARD_DEFAULT_SAD_THRESH,
	dhash_thresh := GUARD_DEFAULT_DHASH_THRESH,
	allocator := context.temp_allocator,
) -> Target_Guard_Check {
	chk := Target_Guard_Check{
		checked = true,
		method  = "micro_crop",
	}
	if len(ref_luma) < GUARD_MICRO_LUMA_LEN || len(live_luma) < GUARD_MICRO_LUMA_LEN {
		chk.passed = true
		return chk
	}

	eff_sad := sad_thresh > 0 ? sad_thresh : GUARD_DEFAULT_SAD_THRESH
	eff_dh := dhash_thresh > 0 ? dhash_thresh : GUARD_DEFAULT_DHASH_THRESH

	zero_sad := guard_shifted_sad(ref_luma, live_luma, 0, 0)
	dh_dist := target_guard_hamming64(ref_dhash, live_dhash)
	chk.sad = zero_sad
	chk.dhash_dist = dh_dist

	// Clean match: low pixel SAD and (matching perceptual structure OR low-contrast flat patch).
	if zero_sad <= eff_sad && (dh_dist <= eff_dh || zero_sad <= 0.04) {
		chk.passed = true
		chk.reason = .None
		return chk
	}

	// Pure-shift detection over dx, dy in -3..=3 (up to +/-12 px on a 64x64 crop).
	best_sad := zero_sad
	best_dx := 0
	best_dy := 0
	for dy in -3 ..= 3 {
		for dx in -3 ..= 3 {
			if dx == 0 && dy == 0 do continue
			s := guard_shifted_sad(ref_luma, live_luma, dx, dy)
			if s < best_sad {
				best_sad = s
				best_dx = dx
				best_dy = dy
			}
		}
	}

	reg_r := guard_region_around(tx, ty, max(crop_w_norm * 2.0, f32(0.12)), max(crop_h_norm * 2.0, f32(0.12)))
	chk.has_region = true
	chk.changed_region = reg_r

	if (best_dx != 0 || best_dy != 0) && best_sad < min(eff_sad * 0.85, zero_sad * 0.55) {
		chk.reason = .Moved
		chk.has_shift = true
		chk.shift_dx = best_dx
		chk.shift_dy = best_dy
		chk.detail = fmt.aprintf(
			"micro-crop shifted by (%+d,%+d) cells (sad=%.3f -> %.3f, dhash=%d)",
			best_dx, best_dy, zero_sad, best_sad, dh_dist,
			allocator = allocator,
		)
		chk.snapshot_hint = guard_hint_for_region(.Moved, reg_r, allocator)
		return chk
	}

	chk.reason = .Pixel_Changed
	chk.detail = fmt.aprintf(
		"micro-crop pixels changed around (%.3f,%.3f) (sad=%.3f > %.3f, dhash=%d)",
		tx, ty, zero_sad, eff_sad, dh_dist,
		allocator = allocator,
	)
	chk.snapshot_hint = guard_hint_for_region(.Pixel_Changed, reg_r, allocator)
	return chk
}

// Populates lightweight read-time fingerprints inside the snapshot's ping-pong arena.
// Captures batched 64x64 micro-crops in ONE window grab for OCR / canvas / mirror targets.
target_guard_populate_snapshot :: proc(
	snap: ^Ui_Snapshot,
	window_id: u32,
	arena_alloc: mem.Allocator,
) {
	if snap == nil do return
	snap.window_id = window_id
	n := len(snap.nodes)
	if n == 0 {
		snap.fingerprints = nil
		return
	}

	fps := make([]Target_Fingerprint, n, arena_alloc)
	crop_indices: [GUARD_MAX_BATCH_CROPS]int
	crop_xs: [GUARD_MAX_BATCH_CROPS]f32
	crop_ys: [GUARD_MAX_BATCH_CROPS]f32
	crop_cnt := 0

	for i := 0; i < n; i += 1 {
		node := &snap.nodes[i]
		is_ocr := (.Ocr_Derived in node.flags) || (node.native_id == 0)
		fps[i] = Target_Fingerprint{
			ref         = node.ref,
			native_id   = node.native_id,
			role        = node.role,
			label       = node.label, // Already allocated in arena_alloc
			bounds      = node.bounds,
			window_id   = window_id,
			ocr_derived = is_ocr,
		}
		if is_ocr && (window_id != 0 || g_guard_crop_override != nil) && crop_cnt < GUARD_MAX_BATCH_CROPS &&
		   node.bounds.w > 0.002 && node.bounds.h > 0.002 {
			cx, cy := rect_center(node.bounds)
			crop_indices[crop_cnt] = i
			crop_xs[crop_cnt] = cx
			crop_ys[crop_cnt] = cy
			crop_cnt += 1
		}
	}

	if crop_cnt > 0 {
		crops := make([]Cua_Micro_Crop, crop_cnt, context.temp_allocator)
		got: i32 = 0
		if g_guard_crop_override != nil {
			for k := 0; k < crop_cnt; k += 1 {
				if g_guard_crop_override(window_id, crop_xs[k], crop_ys[k], GUARD_DEFAULT_CROP_PX, &crops[k]) {
					got += 1
				}
			}
		} else if window_id != 0 {
			got = cua_hal_capture_micro_crops_batch(window_id, &crop_xs[0], &crop_ys[0], i32(crop_cnt), GUARD_DEFAULT_CROP_PX, &crops[0])
		}
		if got > 0 {
			for k := 0; k < crop_cnt; k += 1 {
				if !crops[k].valid do continue
				idx := crop_indices[k]
				luma_buf := make([]u8, GUARD_MICRO_LUMA_LEN, arena_alloc)
				copy(luma_buf, crops[k].luma[:])
				dh := crops[k].dhash
				if dh == 0 {
					dh = target_guard_micro_crop_dhash(luma_buf)
				}
				fps[idx].has_crop = true
				fps[idx].crop_dhash = dh
				fps[idx].crop_luma = luma_buf
				fps[idx].crop_w_norm = crops[k].crop_w_norm
				fps[idx].crop_h_norm = crops[k].crop_h_norm
			}
		}
	}

	snap.fingerprints = fps
}

target_guard_find_fingerprint :: proc(snap: ^Ui_Snapshot, ref: u16) -> (^Target_Fingerprint, bool) {
	if snap == nil || ref == 0 || len(snap.fingerprints) == 0 do return nil, false
	idx := int(ref) - 1
	if idx >= 0 && idx < len(snap.fingerprints) && snap.fingerprints[idx].ref == ref {
		return &snap.fingerprints[idx], true
	}
	for i := 0; i < len(snap.fingerprints); i += 1 {
		if snap.fingerprints[i].ref == ref do return &snap.fingerprints[i], true
	}
	return nil, false
}

coord_crop_cache_put :: proc(cache: ^Coord_Crop_Cache, window_id: u32, crop: ^Cua_Micro_Crop) {
	if cache == nil || crop == nil || !crop.valid do return
	if len(cache.entries) == 0 {
		cache.entries = make([]Coord_Crop_Entry, GUARD_COORD_CACHE_CAP)
	}
	slot := cache.cursor % len(cache.entries)
	cache.cursor += 1
	e := &cache.entries[slot]
	e.valid = true
	e.window_id = window_id
	e.norm_x = crop.norm_x
	e.norm_y = crop.norm_y
	e.crop_w_norm = crop.crop_w_norm
	e.crop_h_norm = crop.crop_h_norm
	e.dhash = crop.dhash != 0 ? crop.dhash : target_guard_micro_crop_dhash(crop.luma[:])
	copy(e.luma[:], crop.luma[:])
}

coord_crop_cache_find :: proc(cache: ^Coord_Crop_Cache, window_id: u32, norm_x, norm_y: f32) -> ^Coord_Crop_Entry {
	if cache == nil || len(cache.entries) == 0 do return nil
	for i := 0; i < len(cache.entries); i += 1 {
		e := &cache.entries[i]
		if !e.valid do continue
		if window_id != 0 && e.window_id != window_id do continue
		if math.abs(e.norm_x - norm_x) <= 0.015 && math.abs(e.norm_y - norm_y) <= 0.015 {
			return e
		}
	}
	return nil
}

@(private = "file")
guard_capture_single_crop :: proc(window_id: u32, norm_x, norm_y: f32, out: ^Cua_Micro_Crop) -> bool {
	if g_guard_crop_override != nil {
		return g_guard_crop_override(window_id, norm_x, norm_y, GUARD_DEFAULT_CROP_PX, out)
	}
	if window_id == 0 do return false
	return cua_hal_capture_micro_crop(window_id, norm_x, norm_y, GUARD_DEFAULT_CROP_PX, out)
}

@(private = "file")
guard_verify_micro_crop_with_retry :: proc(
	window_id: u32,
	ref_luma: []u8,
	ref_dhash: u64,
	tx, ty: f32,
	crop_w_norm, crop_h_norm: f32,
	ref_label: string,
	allocator := context.temp_allocator,
) -> Target_Guard_Check {
	live_crop: Cua_Micro_Crop
	if !guard_capture_single_crop(window_id, tx, ty, &live_crop) || !live_crop.valid {
		return Target_Guard_Check{
			checked   = true,
			passed    = true,
			method    = "micro_crop",
			ref_label = strings.clone(ref_label, allocator),
		}
	}
	dh1 := live_crop.dhash != 0 ? live_crop.dhash : target_guard_micro_crop_dhash(live_crop.luma[:])
	chk := target_guard_eval_micro_crop(
		ref_luma, ref_dhash, live_crop.luma[:], dh1,
		tx, ty,
		crop_w_norm > 0 ? crop_w_norm : live_crop.crop_w_norm,
		crop_h_norm > 0 ? crop_h_norm : live_crop.crop_h_norm,
		GUARD_DEFAULT_SAD_THRESH, GUARD_DEFAULT_DHASH_THRESH, allocator,
	)
	chk.ref_label = strings.clone(ref_label, allocator)
	if chk.passed do return chk

	// One short animation-settle retry so hover fades / pulsing icons / scroll deceleration don't false-refuse.
	if g_guard_settle_ms > 0 {
		time.sleep(time.Duration(g_guard_settle_ms) * time.Millisecond)
	}
	live_crop2: Cua_Micro_Crop
	if guard_capture_single_crop(window_id, tx, ty, &live_crop2) && live_crop2.valid {
		dh2 := live_crop2.dhash != 0 ? live_crop2.dhash : target_guard_micro_crop_dhash(live_crop2.luma[:])
		chk2 := target_guard_eval_micro_crop(
			ref_luma, ref_dhash, live_crop2.luma[:], dh2,
			tx, ty,
			crop_w_norm > 0 ? crop_w_norm : live_crop2.crop_w_norm,
			crop_h_norm > 0 ? crop_h_norm : live_crop2.crop_h_norm,
			GUARD_DEFAULT_SAD_THRESH, GUARD_DEFAULT_DHASH_THRESH, allocator,
		)
		chk2.ref_label = strings.clone(ref_label, allocator)
		chk2.settled_retry = true
		return chk2
	}
	return chk
}

// Runs the pre-action target guard right before dispatching click/fill/select/clear/hover.
// Returns immediately when `mode == .Off`.
target_guard_verify_before_act :: proc(
	reg: ^Surface_Registry,
	info: Surface_Info,
	sess: ^Agent_Session,
	snap: ^Ui_Snapshot,
	target_node: ^Ui_Node,
	tx, ty: f32,
	mode: Fast_Path_Mode,
	allocator := context.temp_allocator,
) -> Target_Guard_Check {
	if mode == .Off do return {}
	t0 := time.tick_now()

	chk: Target_Guard_Check
	fp: ^Target_Fingerprint = nil
	if target_node != nil && target_node.ref > 0 && snap != nil {
		if found_fp, ok_fp := target_guard_find_fingerprint(snap, target_node.ref); ok_fp {
			fp = found_fp
		}
	}

	// Build an on-the-fly fingerprint if the node came from a snapshot without fingerprints.
	tmp_fp: Target_Fingerprint
	if fp == nil && target_node != nil {
		tmp_fp = Target_Fingerprint{
			ref         = target_node.ref,
			native_id   = target_node.native_id,
			role        = target_node.role,
			label       = target_node.label,
			bounds      = target_node.bounds,
			window_id   = info.window_id,
			ocr_derived = (.Ocr_Derived in target_node.flags) || (target_node.native_id == 0),
		}
		fp = &tmp_fp
	}

	if fp != nil && fp.ocr_derived {
		// Path 2: OCR / Canvas / Sparse-AX / Mirror target -> Micro pixel-crop verification.
		ref_lbl := fp.ref > 0 ? fmt.tprintf("@%d", fp.ref) : fmt.tprintf("coord(%.2f,%.2f)", tx, ty)
		if fp.has_crop && len(fp.crop_luma) >= GUARD_MICRO_LUMA_LEN {
			chk = guard_verify_micro_crop_with_retry(
				info.window_id, fp.crop_luma, fp.crop_dhash,
				tx, ty, fp.crop_w_norm, fp.crop_h_norm, ref_lbl, allocator,
			)
		} else if sess != nil {
			if cached := coord_crop_cache_find(&sess.coord_crops, info.window_id, tx, ty); cached != nil {
				chk = guard_verify_micro_crop_with_retry(
					info.window_id, cached.luma[:], cached.dhash,
					tx, ty, cached.crop_w_norm, cached.crop_h_norm, ref_lbl, allocator,
				)
			} else {
				chk = Target_Guard_Check{checked = true, passed = true, method = "micro_crop", ref_label = strings.clone(ref_lbl, allocator)}
			}
		} else {
			chk = Target_Guard_Check{checked = true, passed = true, method = "micro_crop", ref_label = strings.clone(ref_lbl, allocator)}
		}
	} else if fp != nil && fp.native_id > 0 {
		// Path 1: AX / Mock target -> O(1) single-element fingerprint verification.
		live: Cua_Ax_Verify_Result
		if info.kind == .Mock_Surface {
			if g_guard_ax_override != nil {
				_ = g_guard_ax_override(info.pid, info.window_id, fp.native_id, fp, GUARD_DEFAULT_MOVE_THRESH, GUARD_DEFAULT_RESIZE_THRESH, &live)
			} else if m := registry_find_mock(reg, info.id); m != nil {
				found_m := false
				for &mn in m.nodes {
					if mn.native_id == fp.native_id {
						found_m = true
						live.status = CUA_GUARD_OK
						live.live_role = u8(mn.role)
						live.live_enabled = .Enabled in mn.flags
						live.live_x = mn.bounds.x
						live.live_y = mn.bounds.y
						live.live_w = mn.bounds.w
						live.live_h = mn.bounds.h
						live.live_window_id = info.window_id
						n_copy := min(len(mn.label), len(live.live_label) - 1)
						if n_copy > 0 do copy(live.live_label[:n_copy], mn.label[:n_copy])
						break
					}
				}
				if !found_m {
					live.status = CUA_GUARD_GONE
					msg := "mock element removed since snapshot"
					copy(live.detail[:len(msg)], msg)
				}
			} else {
				live.status = CUA_GUARD_GONE
			}
			chk = target_guard_eval_ax(fp, &live, GUARD_DEFAULT_MOVE_THRESH, GUARD_DEFAULT_RESIZE_THRESH, allocator)
			chk.method = "mock_o1"
		} else if info.kind == .Desktop_Window {
			if g_guard_ax_override != nil {
				_ = g_guard_ax_override(info.pid, info.window_id, fp.native_id, fp, GUARD_DEFAULT_MOVE_THRESH, GUARD_DEFAULT_RESIZE_THRESH, &live)
			} else {
				clbl := len(fp.label) > 0 ? strings.clone_to_cstring(fp.label, context.temp_allocator) : cstring("")
				g := coord_pid_lock(info.pid)
				_ = cua_hal_ax_verify_target(
					info.pid, info.window_id, fp.native_id, u8(fp.role), clbl,
					fp.bounds.x, fp.bounds.y, fp.bounds.w, fp.bounds.h,
					GUARD_DEFAULT_MOVE_THRESH, GUARD_DEFAULT_RESIZE_THRESH,
					true, &live,
				)
				coord_pid_unlock(g)
			}
			chk = target_guard_eval_ax(fp, &live, GUARD_DEFAULT_MOVE_THRESH, GUARD_DEFAULT_RESIZE_THRESH, allocator)
			chk.method = "ax_o1"
		} else {
			chk = Target_Guard_Check{checked = true, passed = true, method = "ax_o1"}
		}
	} else {
		// Path 3: Raw coordinate target without @ref (check session micro-crop cache if seeded).
		ref_lbl := fmt.tprintf("coord(%.2f,%.2f)", tx, ty)
		if sess != nil {
			if cached := coord_crop_cache_find(&sess.coord_crops, info.window_id, tx, ty); cached != nil {
				chk = guard_verify_micro_crop_with_retry(
					info.window_id, cached.luma[:], cached.dhash,
					tx, ty, cached.crop_w_norm, cached.crop_h_norm, ref_lbl, allocator,
				)
			} else {
				// First time acting on this raw coordinate: seed its micro-crop for subsequent fast_path actions.
				seed: Cua_Micro_Crop
				if guard_capture_single_crop(info.window_id, tx, ty, &seed) && seed.valid {
					coord_crop_cache_put(&sess.coord_crops, info.window_id, &seed)
				}
				chk = Target_Guard_Check{checked = true, passed = true, method = "micro_crop", ref_label = strings.clone(ref_lbl, allocator)}
			}
		}
	}

	chk.mode = mode
	chk.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))
	if chk.checked && !chk.passed {
		if mode == .Guard {
			chk.refused = true
		} else if mode == .Shadow {
			chk.shadow_drifted = true
		}
	}
	return chk
}

target_guard_action_needs_check :: proc(act: Action) -> bool {
	#partial switch _ in act {
	case Act_Click, Act_Fill, Act_Select, Act_Clear, Act_Hover:
		return true
	}
	return false
}

target_guard_format_error :: proc(chk: ^Target_Guard_Check, allocator := context.temp_allocator) -> string {
	if chk == nil do return strings.clone("target_changed", allocator)
	ref_part := len(chk.ref_label) > 0 ? fmt.tprintf(" %s", chk.ref_label) : ""
	det_part := len(chk.detail) > 0 ? fmt.tprintf(": %s", chk.detail) : ""
	return fmt.aprintf("target_changed (%s)%s%s", target_guard_reason_str(chk.reason), ref_part, det_part, allocator = allocator)
}

target_guard_clone_check :: proc(src: Target_Guard_Check, allocator := context.allocator) -> Target_Guard_Check {
	dst := src
	dst.method = len(src.method) > 0 ? strings.clone(src.method, allocator) : ""
	dst.ref_label = len(src.ref_label) > 0 ? strings.clone(src.ref_label, allocator) : ""
	dst.detail = len(src.detail) > 0 ? strings.clone(src.detail, allocator) : ""
	dst.snapshot_hint = len(src.snapshot_hint) > 0 ? strings.clone(src.snapshot_hint, allocator) : ""
	return dst
}

// Writes structured `fast_path` / `target_changed` / `guard` JSON fields into an open JSON object.
target_guard_write_json_fields :: proc(sb: ^strings.Builder, r: Target_Guard_Report) {
	if !r.active do return
	fmt.sbprintf(sb, `,"fast_path":"%s"`, fast_path_mode_str(r.mode))
	if r.target_changed {
		strings.write_string(sb, `,"target_changed":true`)
	}
	strings.write_string(sb, `,"guard":{`)
	fmt.sbprintf(
		sb,
		`"mode":"%s","checks":%d,"passed":%s,"refused":%s,"shadow_drifted":%s,"elapsed_ms":%.3f,"reason":"%s"`,
		fast_path_mode_str(r.mode),
		r.checks,
		(!r.target_changed && !r.shadow_drifted) ? "true" : "false",
		r.target_changed ? "true" : "false",
		r.shadow_drifted ? "true" : "false",
		r.total_ms,
		target_guard_reason_str(r.last.reason),
	)
	if len(r.last.method) > 0 {
		strings.write_string(sb, `,"method":`)
		write_json_string(sb, r.last.method)
	}
	if len(r.last.ref_label) > 0 {
		strings.write_string(sb, `,"ref":`)
		write_json_string(sb, r.last.ref_label)
	}
	if len(r.last.detail) > 0 {
		strings.write_string(sb, `,"detail":`)
		write_json_string(sb, r.last.detail)
	}
	if r.last.settled_retry {
		strings.write_string(sb, `,"settled_retry":true`)
	}
	if r.last.method == "micro_crop" {
		fmt.sbprintf(sb, `,"sad":%.4f,"dhash_dist":%d`, r.last.sad, r.last.dhash_dist)
		if r.last.has_shift {
			fmt.sbprintf(sb, `,"shift":[%d,%d]`, r.last.shift_dx, r.last.shift_dy)
		}
	}
	if r.last.has_region {
		fmt.sbprintf(
			sb,
			`,"changed_region":[%.4f,%.4f,%.4f,%.4f]`,
			r.last.changed_region.x, r.last.changed_region.y,
			r.last.changed_region.w, r.last.changed_region.h,
		)
	}
	if len(r.last.snapshot_hint) > 0 {
		strings.write_string(sb, `,"snapshot_hint":`)
		write_json_string(sb, r.last.snapshot_hint)
	}
	strings.write_byte(sb, '}')
}
