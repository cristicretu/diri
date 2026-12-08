package cua

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// UI TREE COMPACTION, FNV-1A STRUCTURAL HASHING, AND INCREMENTAL DIFFING
//
// Shrinks raw 15,000-token DOM/AX trees down to ~200–600 tokens of numbered
// interactive `@ref` lines, and emits only `+added / -removed / ~changed`
// deltas between consecutive turns.
// ═════════════════════════════════════════════════════════════════════════════

FNV1A_OFFSET :: u64(14695981039346656037)
FNV1A_PRIME  :: u64(1099511628211)

NATIVE_ID_EPHEMERAL_MASK :: u64(1 << 61) | u64(1 << 60)

fnv1a_bytes :: proc(h: u64, data: []u8) -> u64 {
	acc := h
	for b in data {
		acc ~= u64(b)
		acc *= FNV1A_PRIME
	}
	return acc
}

fnv1a_str :: proc(h: u64, s: string) -> u64 {
	return fnv1a_bytes(h, transmute([]u8)s)
}

fnv1a_u64 :: proc(h: u64, v: u64) -> u64 {
	x := v
	return fnv1a_bytes(h, (^[8]u8)(&x)[:])
}

node_is_interesting :: proc(n: Ui_Node) -> bool {
	#partial switch n.role {
	case .Button, .Link, .Text_Field, .Checkbox, .Select, .Tab, .Menu_Item:
		return true
	case .Scroll_Area:
		return len(strings.trim_space(n.label)) > 0
	case .Static_Text:
		return len(strings.trim_space(n.label)) > 0 || len(strings.trim_space(n.value)) > 0
	case .Image:
		return len(strings.trim_space(n.label)) > 0
	}
	if .Focusable in n.flags || .Editable in n.flags || .Ocr_Derived in n.flags {
		return len(strings.trim_space(n.label)) > 0 || len(strings.trim_space(n.value)) > 0
	}
	return false
}

// Stable structural fingerprint for a node (used to match nodes across snapshots for diffing).
node_identity_key :: proc(n: Ui_Node) -> u64 {
	h := FNV1A_OFFSET
	// macOS AX tokens (bit 61) and OCR boxes (bit 60) are minted per read, so
	// they cannot match across snapshots; using them made every diff a full
	// "-old tree / +new tree" (about 2x the tree, every action).
	if n.native_id != 0 && n.native_id & NATIVE_ID_EPHEMERAL_MASK == 0 {
		h = fnv1a_u64(h, n.native_id)
		h = fnv1a_u64(h, u64(n.role))
		return h
	}
	h = fnv1a_u64(h, u64(n.role))
	h = fnv1a_str(h, n.label)
	// Quantize position to 2% grid buckets so slight scroll jitter doesn't break identity
	qx := u64(int(n.bounds.x * 50.0))
	qy := u64(int(n.bounds.y * 50.0))
	h = fnv1a_u64(h, (qx << 16) | (qy & 0xFFFF))
	return h
}

snapshot_compute_hash :: proc(snap: ^Ui_Snapshot) -> u64 {
	h := FNV1A_OFFSET
	h = fnv1a_str(h, snap.title)
	h = fnv1a_str(h, snap.url_or_app)
	for n in snap.nodes {
		h = fnv1a_u64(h, u64(n.role))
		h = fnv1a_u64(h, u64(transmute(u8)n.flags))
		h = fnv1a_str(h, n.label)
		h = fnv1a_str(h, n.value)
	}
	return h
}

// Filters raw nodes to semantic/interactive elements, sorts in reading order
// (top-to-bottom, left-to-right), caps at `max_nodes`, clones strings into
// `arena_alloc`, and assigns sequential `@1..@N` refs.
compact_nodes_into_snapshot :: proc(
	raw: []Ui_Node,
	out: ^Ui_Snapshot,
	max_nodes: int,
	arena_alloc: mem.Allocator,
) {
	cap_n := min(max_nodes > 0 ? max_nodes : MAX_NODES, MAX_NODES)
	kept := make([dynamic]Ui_Node, 0, min(len(raw), cap_n), context.temp_allocator)

	for n in raw {
		if !node_is_interesting(n) do continue
		if len(kept) >= cap_n do break
		c := n
		c.label = strings.trim_space(c.label)
		c.value = strings.trim_space(c.value)
		if len(c.label) > 120 do c.label = c.label[:120]
		if len(c.value) > 120 do c.value = c.value[:120]
		append(&kept, c)
	}

	// Reading-order sort: row buckets of 0.025 viewport height, then left-to-right
	slice.sort_by(kept[:], proc(a, b: Ui_Node) -> bool {
		row_a := int(a.bounds.y * 40.0)
		row_b := int(b.bounds.y * 40.0)
		if row_a != row_b do return row_a < row_b
		return a.bounds.x < b.bounds.x
	})

	final_nodes := make([]Ui_Node, len(kept), arena_alloc)
	for i := 0; i < len(kept); i += 1 {
		n := kept[i]
		n.ref = u16(i + 1)
		n.label = len(n.label) > 0 ? strings.clone(n.label, arena_alloc) : ""
		n.value = len(n.value) > 0 ? strings.clone(n.value, arena_alloc) : ""
		final_nodes[i] = n
	}

	out.nodes = final_nodes
	out.hash = snapshot_compute_hash(out)
}

snapshot_find_ref :: proc(snap: ^Ui_Snapshot, ref: u16) -> (^Ui_Node, bool) {
	if snap == nil || ref == 0 do return nil, false
	idx := int(ref) - 1
	if idx >= 0 && idx < len(snap.nodes) && snap.nodes[idx].ref == ref {
		return &snap.nodes[idx], true
	}
	for &n in snap.nodes {
		if n.ref == ref do return &n, true
	}
	return nil, false
}

// Formats a single compact node line: `@12 input "Account number" val="123" [focused]`
format_node_line :: proc(sb: ^strings.Builder, prefix: string, n: Ui_Node) {
	fmt.sbprintf(sb, "%s@%d %-6s", prefix, n.ref, node_role_short(n.role))
	if len(n.label) > 0 {
		strings.write_string(sb, " \"")
		strings.write_string(sb, n.label)
		strings.write_byte(sb, '"')
	}
	if len(n.value) > 0 {
		strings.write_string(sb, " val=\"")
		strings.write_string(sb, n.value)
		strings.write_byte(sb, '"')
	}
	if .Focused in n.flags do strings.write_string(sb, " focused")
	if .Checked in n.flags do strings.write_string(sb, " checked")
	if !(.Enabled in n.flags) && n.role != .Static_Text && n.role != .Generic {
		strings.write_string(sb, " disabled")
	}
	if .Ocr_Derived in n.flags do strings.write_string(sb, " ocr")
	strings.write_byte(sb, '\n')
}

// Formats a complete compact snapshot tree.
format_snapshot_tree :: proc(snap: ^Ui_Snapshot, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "[%s] %s | %s | seq=%d nodes=%d\n",
		snap.surface_id,
		len(snap.title) > 0 ? snap.title : "(untitled)",
		snap.url_or_app,
		snap.seq,
		len(snap.nodes),
	)
	for n in snap.nodes {
		format_node_line(&sb, "", n)
	}
	return strings.to_string(sb)
}

Ui_Diff_Stats :: struct {
	added:   int,
	removed: int,
	changed: int,
	same:    bool,
}

// Computes and formats an incremental structural diff (`+`, `-`, `~`) between
// `prev` and `curr`. If `prev` is nil or empty, falls back to the full tree.
format_snapshot_diff :: proc(
	prev: ^Ui_Snapshot,
	curr: ^Ui_Snapshot,
	allocator := context.allocator,
) -> (text: string, stats: Ui_Diff_Stats) {
	if prev == nil || prev.seq == 0 {
		stats.added = len(curr.nodes)
		return format_snapshot_tree(curr, allocator), stats
	}

	if prev.hash == curr.hash && prev.title == curr.title && prev.url_or_app == curr.url_or_app {
		stats.same = true
		return fmt.aprintf("[%s] no changes | seq=%d nodes=%d\n",
			curr.surface_id, curr.seq, len(curr.nodes), allocator = allocator), stats
	}

	prev_map := make(map[u64]int, len(prev.nodes) * 2 + 4, context.temp_allocator)
	for n, idx in prev.nodes {
		prev_map[node_identity_key(n)] = idx
	}
	curr_seen := make([]bool, len(prev.nodes), context.temp_allocator)

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "[%s] diff %d->%d | %s\n",
		curr.surface_id, prev.seq, curr.seq,
		len(curr.title) > 0 ? curr.title : curr.url_or_app,
	)

	for n in curr.nodes {
		k := node_identity_key(n)
		if old_idx, ok := prev_map[k]; ok {
			curr_seen[old_idx] = true
			old := prev.nodes[old_idx]
			if old.label != n.label || old.value != n.value || old.flags != n.flags || old.ref != n.ref {
				format_node_line(&sb, "~ ", n)
				stats.changed += 1
			}
		} else {
			format_node_line(&sb, "+ ", n)
			stats.added += 1
		}
	}

	for old, idx in prev.nodes {
		if !curr_seen[idx] {
			format_node_line(&sb, "- ", old)
			stats.removed += 1
		}
	}

	return strings.to_string(sb), stats
}
