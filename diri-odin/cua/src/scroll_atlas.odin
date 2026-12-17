package cua

import "core:fmt"
import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// LIVE VIRTUAL SCROLL ATLAS — HUMAN SPATIAL WORKING MEMORY
//
// Gives agents persistent spatial memory across long scrolling apps (Slack,
// GitHub PRs, Linear, 80-page docs, TikTok/X feeds) bounded to 32 pages /
// 2,048 deduplicated entries per surface with zero memory leaks.
//
// - Tracks cumulative virtual `scroll_y` in viewport units (reset on
//   `scroll_to_top` or navigation).
// - Indexes every visible `(text, normalized_x, normalized_y, scroll_y, role,
//   frame_sig_hash)` during observe, scroll, swipe, scroll_to, and harvest_list.
// - Powers bidirectional `jump_to` / `scroll_to` (exact delta_pages up or down
//   in 1–2 dead-stop scrolls instead of blindly scrolling down forever).
// - Emits offscreen hints in `cua_find` (`scroll_atlas_summary`).
// ═════════════════════════════════════════════════════════════════════════════

SCROLL_ATLAS_MAX_PAGES   :: 32
SCROLL_ATLAS_MAX_ENTRIES :: 2048

Scroll_Atlas_Entry :: struct {
	text:           string, // Heap-cloned; owned by Scroll_Atlas
	normalized_x:   f32,
	normalized_y:   f32,
	scroll_y:       f32, // Cumulative virtual scroll offset in viewport units
	role:           Node_Role,
	frame_sig_hash: u64,
	page_id:        u32,
}

Scroll_Atlas_Match :: struct {
	found:       bool,
	entry:       Scroll_Atlas_Entry, // Borrowed view (valid while atlas is untouched)
	delta_pages: f32,                // target.scroll_y - atlas.scroll_y (<0 up, >0 down)
	score:       int,
}

Scroll_Atlas :: struct {
	scroll_y:      f32,
	page_count:    u32,
	entries:       [dynamic]Scroll_Atlas_Entry,
	page_hashes:   [SCROLL_ATLAS_MAX_PAGES]u64,
	page_hash_len: int,
}

scroll_atlas_init :: proc(atlas: ^Scroll_Atlas) {
	if atlas == nil do return
	atlas^ = {}
	atlas.entries = make([dynamic]Scroll_Atlas_Entry, 0, 64)
}

scroll_atlas_destroy :: proc(atlas: ^Scroll_Atlas) {
	if atlas == nil do return
	for e in atlas.entries {
		delete(e.text)
	}
	delete(atlas.entries)
	atlas^ = {}
}

// Clears indexed entries and resets virtual scroll position to the top (0.0).
// Invoked on `scroll_to_top` or page/document navigation (`goto`).
scroll_atlas_reset :: proc(atlas: ^Scroll_Atlas) {
	if atlas == nil do return
	for e in atlas.entries {
		delete(e.text)
	}
	clear(&atlas.entries)
	atlas.scroll_y = 0
	atlas.page_count = 0
	atlas.page_hash_len = 0
	atlas.page_hashes = {}
}

// Advances the cumulative virtual scroll offset in viewport units (clamped >= 0).
scroll_atlas_advance :: proc(atlas: ^Scroll_Atlas, delta_pages: f32) {
	if atlas == nil do return
	atlas.scroll_y = max(f32(0.0), atlas.scroll_y + delta_pages)
}

// Converts a wheel scroll `dy` (positive = scroll down) and viewport height into
// fractional viewport pages.
scroll_atlas_delta_from_scroll :: proc(dy: f32, viewport_h: f32) -> f32 {
	page_px := viewport_h > 100.0 ? viewport_h * 0.85 : f32(720.0)
	return dy / page_px
}

// Converts a touch swipe `(y0 -> y1)` into fractional viewport pages.
// Dragging finger upward (`y0 > y1`) scrolls content downward (positive delta).
scroll_atlas_delta_from_swipe :: proc(y0, y1: f32) -> f32 {
	return (y0 - y1) * 1.15
}

@(private = "file")
scroll_atlas_register_page :: proc(atlas: ^Scroll_Atlas, frame_sig_hash: u64) -> u32 {
	if frame_sig_hash != 0 {
		for i in 0 ..< atlas.page_hash_len {
			if atlas.page_hashes[i] == frame_sig_hash {
				return u32(i + 1)
			}
		}
		if atlas.page_hash_len < SCROLL_ATLAS_MAX_PAGES {
			atlas.page_hashes[atlas.page_hash_len] = frame_sig_hash
			atlas.page_hash_len += 1
		} else {
			// Evict oldest tracked page hash and prune entries from the oldest page_id
			oldest_hash := atlas.page_hashes[0]
			for i in 0 ..< SCROLL_ATLAS_MAX_PAGES - 1 {
				atlas.page_hashes[i] = atlas.page_hashes[i + 1]
			}
			atlas.page_hashes[SCROLL_ATLAS_MAX_PAGES - 1] = frame_sig_hash
			write_idx := 0
			for i in 0 ..< len(atlas.entries) {
				if atlas.entries[i].frame_sig_hash == oldest_hash {
					delete(atlas.entries[i].text)
					continue
				}
				atlas.entries[write_idx] = atlas.entries[i]
				write_idx += 1
			}
			resize(&atlas.entries, write_idx)
		}
	}
	atlas.page_count += 1
	return atlas.page_count
}

@(private = "file")
scroll_atlas_evict_oldest :: proc(atlas: ^Scroll_Atlas, count: int) {
	if atlas == nil || count <= 0 || len(atlas.entries) == 0 do return
	drop := min(count, len(atlas.entries))
	for i in 0 ..< drop {
		delete(atlas.entries[i].text)
	}
	rem := len(atlas.entries) - drop
	if rem > 0 {
		copy(atlas.entries[:rem], atlas.entries[drop:])
	}
	resize(&atlas.entries, rem)
}

@(private = "file")
scroll_atlas_node_text :: proc(n: Ui_Node, allocator := context.temp_allocator) -> string {
	lbl := strings.trim_space(n.label)
	val := strings.trim_space(n.value)
	if len(lbl) > 0 && len(val) > 0 && !strings.equal_fold(lbl, val) {
		if len(lbl) + len(val) <= 180 {
			return fmt.aprintf("%s: %s", lbl, val, allocator = allocator)
		}
		return strings.clone(lbl, allocator)
	}
	if len(lbl) > 0 do return strings.clone(lbl, allocator)
	if len(val) > 0 do return strings.clone(val, allocator)
	return ""
}

// Indexes visible UI nodes at the atlas's current `scroll_y` offset with deduplication
// and hard memory caps (`SCROLL_ATLAS_MAX_PAGES` / `SCROLL_ATLAS_MAX_ENTRIES`).
scroll_atlas_index_nodes :: proc(atlas: ^Scroll_Atlas, nodes: []Ui_Node, frame_sig_hash: u64) {
	if atlas == nil || len(nodes) == 0 do return
	if atlas.entries == nil {
		atlas.entries = make([dynamic]Scroll_Atlas_Entry, 0, 64)
	}
	page_id := scroll_atlas_register_page(atlas, frame_sig_hash)

	for n in nodes {
		if .Window_Chrome in n.flags do continue
		txt := scroll_atlas_node_text(n, context.temp_allocator)
		if len(txt) == 0 do continue
		if len(txt) > 200 {
			txt = utf8_truncate_bytes(txt, 200)
		}
		cx, cy := rect_center(n.bounds)
		cx = clamp(cx, f32(0.0), f32(1.0))
		cy = clamp(cy, f32(0.0), f32(1.0))

		// Deduplicate against already indexed entries at roughly the same virtual page & y-band.
		updated := false
		for &e in atlas.entries {
			if !strings.equal_fold(e.text, txt) do continue
			if math.abs(e.scroll_y - atlas.scroll_y) <= 0.35 && math.abs(e.normalized_y - cy) <= 0.18 {
				e.normalized_x = cx
				e.normalized_y = cy
				e.scroll_y = atlas.scroll_y
				e.role = n.role
				e.frame_sig_hash = frame_sig_hash
				e.page_id = page_id
				updated = true
				break
			}
		}
		if updated do continue

		if len(atlas.entries) >= SCROLL_ATLAS_MAX_ENTRIES {
			scroll_atlas_evict_oldest(atlas, 64)
		}
		append(&atlas.entries, Scroll_Atlas_Entry{
			text           = strings.clone(txt),
			normalized_x   = cx,
			normalized_y   = cy,
			scroll_y       = atlas.scroll_y,
			role           = n.role,
			frame_sig_hash = frame_sig_hash,
			page_id        = page_id,
		})
	}
}

scroll_atlas_index_snapshot :: proc(atlas: ^Scroll_Atlas, snap: ^Ui_Snapshot) {
	if atlas == nil || snap == nil do return
	scroll_atlas_index_nodes(atlas, snap.nodes, snap.hash)
}

@(private = "file")
scroll_atlas_score_text :: proc(entry_text, query_alt: string) -> int {
	el := strings.to_lower(strings.trim_space(entry_text), context.temp_allocator)
	ql := strings.to_lower(strings.trim_space(query_alt), context.temp_allocator)
	if len(el) == 0 || len(ql) == 0 do return 0
	if el == ql do return 100
	if strings.has_prefix(el, ql) do return 85
	if strings.contains(el, ql) do return 70
	return 0
}

// Searches the virtual scroll atlas for `query` (supports `|` OR alternatives).
// Computes exact `delta_pages = target.scroll_y - atlas.scroll_y` so callers can
// jump directly up (`delta_pages < 0`) or down (`delta_pages > 0`) without blind scrolling.
scroll_atlas_find :: proc(atlas: ^Scroll_Atlas, query: string) -> Scroll_Atlas_Match {
	if atlas == nil || len(atlas.entries) == 0 do return {}
	q := strings.trim_space(query)
	if len(q) == 0 do return {}

	alts := strings.split(q, "|", context.temp_allocator)
	best := Scroll_Atlas_Match{}
	best_abs_delta: f32 = 1e9

	for e in atlas.entries {
		escore := 0
		for alt in alts {
			s := scroll_atlas_score_text(e.text, alt)
			if s > escore do escore = s
		}
		if escore == 0 do continue
		delta := e.scroll_y - atlas.scroll_y
		abs_d := math.abs(delta)
		if !best.found || escore > best.score || (escore == best.score && abs_d < best_abs_delta) {
			best = Scroll_Atlas_Match{
				found       = true,
				entry       = e,
				delta_pages = delta,
				score       = escore,
			}
			best_abs_delta = abs_d
		}
	}
	return best
}

// Plans a bidirectional jump from `delta_pages` into direction ("up"/"down"),
// minimal dead-stop scroll steps (1–2 for nearby pages), and per-step wheel `dy`.
scroll_atlas_plan_jump :: proc(delta_pages: f32, viewport_h: f32) -> (direction: string, steps: int, dy_per_step: f32) {
	abs_p := math.abs(delta_pages)
	if abs_p < 0.05 {
		return "down", 0, 0
	}
	dir := delta_pages < 0 ? "up" : "down"
	page_px := viewport_h > 100.0 ? viewport_h * 0.85 : f32(720.0)
	// Keep nearby jumps (<= 2.5 pages) to 1–2 dead-stop scrolls for crisp, fast arrival.
	n_steps: int
	if abs_p <= 1.25 {
		n_steps = 1
	} else if abs_p <= 3.0 {
		n_steps = 2
	} else {
		n_steps = clamp(int(math.ceil(abs_p * 0.75)), 2, 10)
	}
	total_dy := delta_pages * page_px
	return dir, n_steps, total_dy / f32(n_steps)
}

// Formats a concise `scroll_atlas_summary` hint when `cua_find` does not see `query`
// on the current viewport, e.g.: `"not on screen; last seen 2.3 pages up in scroll atlas"`.
scroll_atlas_summary_hint :: proc(atlas: ^Scroll_Atlas, query: string, allocator := context.allocator) -> string {
	m := scroll_atlas_find(atlas, query)
	if !m.found do return ""
	abs_d := math.abs(m.delta_pages)
	if abs_d < 0.05 {
		return strings.clone("not currently matched on screen; seen at current scroll position in scroll atlas", allocator)
	}
	dir := m.delta_pages < 0 ? "up" : "down"
	return fmt.aprintf("not on screen; last seen %.1f pages %s in scroll atlas", abs_d, dir, allocator = allocator)
}
