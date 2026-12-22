package cua

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// UI TREE COMPACTION, FNV-1A STRUCTURAL HASHING, SEMANTIC FIND & DIFFING
//
// Shrinks raw 15,000-token DOM/AX trees down to ~150–500 tokens of numbered
// interactive `@ref` lines, supports live semantic queries (`find`), and emits
// only `+added / -removed / ~changed` deltas between consecutive turns.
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

node_is_interactive :: proc(n: Ui_Node) -> bool {
	#partial switch n.role {
	case .Button, .Link, .Text_Field, .Checkbox, .Select, .Tab, .Menu_Item, .Slider, .Switch, .Row, .Cell, .Disclosure:
		return true
	}
	return .Focusable in n.flags || .Editable in n.flags || .Ocr_Derived in n.flags
}

node_is_interesting :: proc(n: Ui_Node) -> bool {
	if node_is_interactive(n) do return true
	#partial switch n.role {
	case .Scroll_Area, .Table, .Menu, .Dialog, .Image:
		return len(strings.trim_space(n.label)) > 0
	case .Static_Text:
		return len(strings.trim_space(n.label)) > 0 || len(strings.trim_space(n.value)) > 0
	}
	return false
}

// Counts meaningful non-titlebar-chrome nodes (used to decide when to auto-merge Vision OCR).
count_content_nodes :: proc(raw: []Ui_Node) -> int {
	n := 0
	for node in raw {
		if .Window_Chrome in node.flags do continue
		if node_is_interesting(node) do n += 1
	}
	return n
}

// Stable structural fingerprint for a single node (backward-compatible helper).
node_identity_key :: proc(n: Ui_Node) -> u64 {
	return node_stable_key(n, 0)
}

// Position-invariant structural fingerprint for a node across snapshots.
// When a banner/dialog inserts above existing controls and shifts their Y coordinates,
// labeled nodes keep the exact same key and therefore the exact same `@ref`.
node_stable_key :: proc(n: Ui_Node, occ: int) -> u64 {
	h := FNV1A_OFFSET
	if n.native_id != 0 && n.native_id & NATIVE_ID_EPHEMERAL_MASK == 0 {
		h = fnv1a_u64(h, 1)
		h = fnv1a_u64(h, n.native_id)
		h = fnv1a_u64(h, u64(n.role))
		if occ > 0 do h = fnv1a_u64(h, u64(occ))
		return h
	}
	if len(n.label) > 0 {
		h = fnv1a_u64(h, 2)
		h = fnv1a_u64(h, u64(n.role))
		h = fnv1a_str(h, n.label)
		h = fnv1a_u64(h, u64(occ))
		return h
	}
	h = fnv1a_u64(h, 3)
	h = fnv1a_u64(h, u64(n.role))
	qx := u64(int(n.bounds.x * 20.0))
	qy := u64(int(n.bounds.y * 20.0))
	h = fnv1a_u64(h, (qx << 16) | (qy & 0xFFFF))
	h = fnv1a_u64(h, u64(occ))
	return h
}

// Computes disambiguated stable keys for a reading-order slice of nodes so duplicate
// controls (e.g. multiple "Delete" buttons in a list) each receive a distinct stable key.
compute_node_stable_keys :: proc(nodes: []Ui_Node, allocator := context.temp_allocator) -> []u64 {
	keys := make([]u64, len(nodes), allocator)
	occ_counts := make(map[u64]int, len(nodes) * 2 + 4, context.temp_allocator)
	for n, i in nodes {
		base := node_stable_key(n, 0)
		occ := occ_counts[base]
		occ_counts[base] = occ + 1
		keys[i] = occ == 0 ? base : node_stable_key(n, occ)
	}
	return keys
}

snapshot_compute_hash :: proc(snap: ^Ui_Snapshot) -> u64 {
	h := FNV1A_OFFSET
	h = fnv1a_str(h, snap.title)
	h = fnv1a_str(h, snap.url_or_app)
	for n in snap.nodes {
		h = fnv1a_u64(h, u64(n.role))
		h = fnv1a_u64(h, u64(transmute(u16)n.flags))
		h = fnv1a_str(h, n.label)
		h = fnv1a_str(h, n.value)
		if len(n.automation_id) > 0 do h = fnv1a_str(h, n.automation_id)
		if len(n.url) > 0 do h = fnv1a_str(h, n.url)
	}
	return h
}

// Truncates `s` to at most `max_bytes` bytes without ever splitting a multi-byte UTF-8 rune.
// Also strips any trailing incomplete UTF-8 sequence if present at the boundary.
utf8_truncate_bytes :: proc(s: string, max_bytes: int) -> string {
	if max_bytes <= 0 || len(s) == 0 do return ""
	end := min(len(s), max_bytes)
	// Walk back over any continuation bytes (10xxxxxx) at the cut boundary.
	if end < len(s) {
		for end > 0 && (s[end] & 0xC0) == 0x80 {
			end -= 1
		}
	}
	if end == 0 do return ""
	// Verify the final rune before `end` is complete (guards against already-truncated inputs).
	i := end
	for i > 0 && (s[i - 1] & 0xC0) == 0x80 {
		i -= 1
	}
	if i == 0 do return ""
	lead := s[i - 1]
	expected := 1
	if (lead & 0x80) == 0x00 {
		expected = 1
	} else if (lead & 0xE0) == 0xC0 {
		expected = 2
	} else if (lead & 0xF0) == 0xE0 {
		expected = 3
	} else if (lead & 0xF8) == 0xF0 {
		expected = 4
	} else {
		return s[:i - 1]
	}
	if end - (i - 1) < expected {
		return s[:i - 1]
	}
	return s[:end]
}

// Normalizes multilingual numeric formatting so assertions match seamlessly across locales:
//   - Eastern Arabic-Indic (`٠..٩`) and Persian (`۰..۹`) digits -> ASCII `0..9`
//   - Arabic decimal (`٫`) and European decimal commas (`0,84`) -> `.`
//   - Locale thousands separators (`.`, `,`, space, NBSP, narrow NBSP `\u202f`, `٬`) inside
//     3-digit groups (`79.520`, `79,520`, `1.704.000`, `79\u202f520`, `٧٩٬٥٢٠`) -> stripped (`79520`, `1704000`).
normalize_numeric_locale :: proc(s: string, allocator := context.temp_allocator) -> string {
	if len(s) == 0 do return ""
	// Pass 1: convert Eastern Arabic / Persian numerals & Arabic punctuation to canonical ASCII forms.
	p1 := strings.builder_make(0, len(s), context.temp_allocator)
	i := 0
	for i < len(s) {
		r, w := utf8.decode_rune_in_string(s[i:])
		if w <= 0 {
			i += 1
			continue
		}
		i += w
		switch {
		case r >= 0x0660 && r <= 0x0669:
			strings.write_byte(&p1, u8('0' + (r - 0x0660)))
		case r >= 0x06F0 && r <= 0x06F9:
			strings.write_byte(&p1, u8('0' + (r - 0x06F0)))
		case r == 0x066B: // Arabic decimal separator ٫
			strings.write_byte(&p1, '.')
		case r == 0x066C || r == 0x00A0 || r == 0x202F || r == 0x2009: // Arabic thousands ٬, NBSP, narrow NBSP, thin space
			strings.write_byte(&p1, ' ')
		case:
			strings.write_rune(&p1, r)
		}
	}
	raw := strings.to_string(p1)

	is_dig :: proc(b: u8) -> bool { return b >= '0' && b <= '9' }
	is_sep :: proc(b: u8) -> bool { return b == '.' || b == ',' || b == ' ' }

	// Pass 2: strip thousands separators inside digit runs and normalize European decimal comma.
	out := strings.builder_make(0, len(raw), allocator)
	j := 0
	n := len(raw)
	for j < n {
		c := raw[j]
		if is_sep(c) && j > 0 && is_dig(raw[j - 1]) {
			// Count consecutive digits immediately following separator.
			k := j + 1
			for k < n && is_dig(raw[k]) {
				k += 1
			}
			digs_after := k - (j + 1)
			if digs_after == 3 {
				// Confirm it's a thousands group: either followed by another identical thousands group
				// OR not preceded by a decimal point in the same number.
				next_is_same_group := (k < n && raw[k] == c && k + 3 < n && is_dig(raw[k + 1]) && is_dig(raw[k + 2]) && is_dig(raw[k + 3]))
				if next_is_same_group || c == ',' || c == ' ' || c == '.' {
					// Check how many digits preceded this separator in the current group:
					// - At the start of a number: 1..3 leading digits (e.g. "79.520", "1.704.000").
					// - In the middle of a multi-group thousands chain with the SAME separator: exactly 3 digits
					//   (e.g. the second "." in "1.704.000").
					p := j - 1
					for p > 0 && is_dig(raw[p - 1]) {
						p -= 1
					}
					digs_before := j - p
					prev_is_num_sep := (p >= 2 && is_sep(raw[p - 1]) && is_dig(raw[p - 2]))
					same_prev_sep := (prev_is_num_sep && raw[p - 1] == c)
					other_prev_sep := (prev_is_num_sep && raw[p - 1] != c)
					valid_leading := (!same_prev_sep && !other_prev_sep && digs_before >= 1 && digs_before <= 3)
					valid_chain := (same_prev_sep && digs_before == 3)
					if valid_leading || valid_chain {
						// Strip thousands separator!
						j += 1
						continue
					}
				}
			} else if c == ',' && digs_after >= 1 && digs_after <= 2 {
				// European decimal comma (e.g. "0,84", "12,5") -> '.'
				strings.write_byte(&out, '.')
				j += 1
				continue
			}
		}
		strings.write_byte(&out, c)
		j += 1
	}
	return strings.to_string(out)
}

string_has_any_digit :: proc(s: string) -> bool {
	i := 0
	for i < len(s) {
		r, w := utf8.decode_rune_in_string(s[i:])
		if w <= 0 { i += 1; continue }
		i += w
		if (r >= '0' && r <= '9') || (r >= 0x0660 && r <= 0x0669) || (r >= 0x06F0 && r <= 0x06F9) {
			return true
		}
	}
	return false
}

parse_query_terms :: proc(query: string, allocator := context.temp_allocator) -> []string {
	if len(query) == 0 do return nil
	terms := make([dynamic]string, 0, 4, allocator)
	for t in strings.split(query, "|", context.temp_allocator) {
		tt := strings.to_lower(strings.trim_space(t), allocator)
		if len(tt) > 0 do append(&terms, tt)
	}
	return terms[:]
}

node_matches_query_terms :: proc(n: Ui_Node, terms: []string) -> bool {
	if len(terms) == 0 do return true
	ll := strings.to_lower(n.label, context.temp_allocator)
	lv := strings.to_lower(n.value, context.temp_allocator)
	la := len(n.automation_id) > 0 ? strings.to_lower(n.automation_id, context.temp_allocator) : ""
	lu := len(n.url) > 0 ? strings.to_lower(n.url, context.temp_allocator) : ""
	lr := node_role_short(n.role)
	for tt in terms {
		if strings.contains(ll, tt) || strings.contains(lv, tt) || strings.contains(lr, tt) {
			return true
		}
		if len(la) > 0 && strings.contains(la, tt) {
			return true
		}
		if len(lu) > 0 && strings.contains(lu, tt) {
			return true
		}
		if want_role, ok_r := parse_role_filter(tt); ok_r && n.role == want_role {
			return true
		}
	}
	return false
}

compact_nodes_into_snapshot :: proc(
	raw: []Ui_Node,
	out: ^Ui_Snapshot,
	max_nodes: int,
	arena_alloc: mem.Allocator,
	find := "",
	stable_refs: ^map[u64]u16 = nil,
	next_ref: ^u16 = nil,
) {
	cap_n := min(max_nodes > 0 ? max_nodes : MAX_NODES, MAX_NODES)
	kept := make([dynamic]Ui_Node, 0, min(len(raw), MAX_NODES), context.temp_allocator)
	terms := parse_query_terms(find, context.temp_allocator)

	// Collect up to MAX_NODES interesting (and query-matching when `find` is active) nodes FIRST,
	// sort into top-to-bottom reading order, and THEN truncate to `cap_n` so top toolbar/search
	// fields or deep footer controls past dense tables are never dropped prematurely.
	for n in raw {
		if !node_is_interesting(n) do continue
		if len(terms) > 0 && !node_matches_query_terms(n, terms) do continue
		if len(kept) >= MAX_NODES do break
		c := n
		c.label = utf8_truncate_bytes(strings.trim_space(c.label), 120)
		c.value = utf8_truncate_bytes(strings.trim_space(c.value), 120)
		c.automation_id = utf8_truncate_bytes(strings.trim_space(c.automation_id), 63)
		c.url = utf8_truncate_bytes(strings.trim_space(c.url), 127)
		append(&kept, c)
	}

	// Reading-order sort: row buckets of 0.025 viewport height, then left-to-right
	slice.sort_by(kept[:], proc(a, b: Ui_Node) -> bool {
		row_a := int(a.bounds.y * 40.0)
		row_b := int(b.bounds.y * 40.0)
		if row_a != row_b do return row_a < row_b
		return a.bounds.x < b.bounds.x
	})

	final_len := min(len(kept), cap_n)
	final_nodes := make([]Ui_Node, final_len, arena_alloc)
	if stable_refs != nil && next_ref != nil {
		keys := compute_node_stable_keys(kept[:final_len], context.temp_allocator)
		used := make(map[u16]bool, final_len * 2 + 4, context.temp_allocator)
		if next_ref^ == 0 do next_ref^ = 1
		for i := 0; i < final_len; i += 1 {
			n := kept[i]
			k := keys[i]
			ref_id: u16 = 0
			if existing, ok := stable_refs^[k]; ok && existing != 0 && !used[existing] {
				ref_id = existing
			} else {
				if next_ref^ >= 65000 {
					next_ref^ = 1
					for used[next_ref^] && next_ref^ < 65000 do next_ref^ += 1
				}
				ref_id = next_ref^
				next_ref^ += 1
				stable_refs^[k] = ref_id
			}
			used[ref_id] = true
			n.ref = ref_id
			n.label = len(n.label) > 0 ? strings.clone(n.label, arena_alloc) : ""
			n.value = len(n.value) > 0 ? strings.clone(n.value, arena_alloc) : ""
			n.automation_id = len(n.automation_id) > 0 ? strings.clone(n.automation_id, arena_alloc) : ""
			n.url = len(n.url) > 0 ? strings.clone(n.url, arena_alloc) : ""
			final_nodes[i] = n
		}
		// Keep stable_refs bounded over very long sessions by pruning vanished nodes.
		if len(stable_refs^) > 2048 {
			clear(stable_refs)
			for i := 0; i < final_len; i += 1 {
				stable_refs^[keys[i]] = final_nodes[i].ref
			}
		}
	} else {
		for i := 0; i < final_len; i += 1 {
			n := kept[i]
			n.ref = u16(i + 1)
			n.label = len(n.label) > 0 ? strings.clone(n.label, arena_alloc) : ""
			n.value = len(n.value) > 0 ? strings.clone(n.value, arena_alloc) : ""
			n.automation_id = len(n.automation_id) > 0 ? strings.clone(n.automation_id, arena_alloc) : ""
			n.url = len(n.url) > 0 ? strings.clone(n.url, arena_alloc) : ""
			final_nodes[i] = n
		}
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

// Semantic selector resolution (stolen from agent-desktop/cua-driver): lets agents act on
// `{role:"button", name:"Save"}` or OR-alternatives `{name:"Mensajes|Message"}` directly!
snapshot_find_semantic :: proc(snap: ^Ui_Snapshot, role_str, name_str: string, nth := 0) -> (^Ui_Node, bool) {
	if snap == nil do return nil, false
	if strings.index_byte(name_str, '|') >= 0 {
		for alt in strings.split(name_str, "|", context.temp_allocator) {
			a := strings.trim_space(alt)
			if len(a) == 0 do continue
			if n, ok := snapshot_find_semantic_single(snap, role_str, a, nth); ok {
				return n, true
			}
		}
		return nil, false
	}
	return snapshot_find_semantic_single(snap, role_str, name_str, nth)
}

// Folds common Vision OCR confusables (1/l/I/| -> 1, 0/O/o -> 0, rn -> m) and strips
// stray spaces/punctuation so Fast OCR handles like "lee_uhhhl3" match "lee_uhhh13" at 0ms cost.
ocr_fold_confusables :: proc(raw: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 do return ""
	sb := strings.builder_make(0, len(s), allocator)
	i := 0
	for i < len(s) {
		b := s[i]
		// Strip multi-byte UTF-8 punctuation: ellipsis "…" (E2 80 A6), bullet "•" (E2 80 A2), middle dot "·" (C2 B7)
		if b == 0xE2 && i + 2 < len(s) && s[i + 1] == 0x80 && (s[i + 2] == 0xA6 || s[i + 2] == 0xA2) {
			i += 3
			continue
		}
		if b == 0xC2 && i + 1 < len(s) && s[i + 1] == 0xB7 {
			i += 2
			continue
		}
		if (b == 'r' || b == 'R') && i + 1 < len(s) && (s[i + 1] == 'n' || s[i + 1] == 'N') {
			strings.write_byte(&sb, 'm')
			i += 2
			continue
		}
		switch b {
		case '1', 'l', 'I', '|':
			strings.write_byte(&sb, '1')
		case '0', 'O', 'o':
			strings.write_byte(&sb, '0')
		case ' ', '\t', '\r', '\n', '.', ',', ';', ':', '!', '?', '\'', '"', '(', ')', '[', ']', '{', '}', '`', '~':
			// Strip stray whitespace and punctuation around tokens.
		case:
			if b >= 'A' && b <= 'Z' {
				strings.write_byte(&sb, b + 32)
			} else {
				strings.write_byte(&sb, b)
			}
		}
		i += 1
	}
	return strings.to_string(sb)
}

// Boundary-aware Vision OCR confusable matching. Prevents punctuation/ellipsis-stripped
// needles (e.g. "Mensaje..." -> "mensaje") from false-matching distinct words ("Mensajes")
// while preserving full-token/handle matching ("lee_uhhh13" == "lee_uhhhl3", "@lee_uhhhl3").
ocr_confusable_matches :: proc(label, needle: string) -> (matched: bool, exact: bool) {
	fw := ocr_fold_confusables(needle, context.temp_allocator)
	if len(fw) < 3 do return false, false
	fl := ocr_fold_confusables(label, context.temp_allocator)
	if len(fl) < 3 do return false, false

	if fl == fw do return true, true
	if len(fl) == len(fw) + 1 && fl[0] == '@' && fl[1:] == fw do return true, true

	trimmed_n := strings.trim_space(needle)
	needle_has_ellipsis := strings.has_suffix(trimmed_n, "...") || strings.has_suffix(trimmed_n, "…")
	for tok in strings.fields(label, context.temp_allocator) {
		ft := ocr_fold_confusables(tok, context.temp_allocator)
		if ft == fw || (len(ft) == len(fw) + 1 && ft[0] == '@' && ft[1:] == fw) {
			return true, false
		}
	}
	if !needle_has_ellipsis && strings.index_byte(trimmed_n, ' ') >= 0 {
		if idx := strings.index(fl, fw); idx >= 0 {
			before_ok := idx == 0 || !(fl[idx - 1] >= 'a' && fl[idx - 1] <= 'z')
			after_i := idx + len(fw)
			after_ok := after_i >= len(fl) || !(fl[after_i] >= 'a' && fl[after_i] <= 'z')
			if before_ok && after_ok do return true, false
		}
	}
	return false, false
}

@(private = "file")
snapshot_find_semantic_single :: proc(snap: ^Ui_Snapshot, role_str, name_str: string, nth := 0) -> (^Ui_Node, bool) {
	if snap == nil do return nil, false
	want_role, has_role := parse_role_filter(role_str)
	want_name := strings.to_lower(strings.trim_space(name_str), context.temp_allocator)
	if !has_role && len(want_name) == 0 do return nil, false

	// Pass 1: exact case-insensitive label match; Pass 2: substring match.
	for exact in ([2]bool{true, false}) {
		seen := 0
		for &n in snap.nodes {
			if has_role && n.role != want_role do continue
			if len(want_name) > 0 {
				nl := strings.to_lower(n.label, context.temp_allocator)
				nv := strings.to_lower(n.value, context.temp_allocator)
				na := len(n.automation_id) > 0 ? strings.to_lower(n.automation_id, context.temp_allocator) : ""
				matched := false
				if exact {
					matched = nl == want_name || nv == want_name || (len(na) > 0 && na == want_name)
				} else {
					matched = strings.contains(nl, want_name) || strings.contains(nv, want_name) || (len(na) > 0 && strings.contains(na, want_name))
				}
				if !matched do continue
			}
			if seen == nth do return &n, true
			seen += 1
		}
	}
	// Pass 2.5: Vision OCR confusable-glyph match ONLY on `.Ocr_Derived` nodes
	// (folds 1/l/I/|, 0/O, rn->m, with word/token boundaries so "Mensaje..." never matches "Mensajes").
	if len(want_name) >= 3 {
		for want_exact in ([2]bool{true, false}) {
			seen := 0
			for &n in snap.nodes {
				if !(.Ocr_Derived in n.flags) do continue
				if has_role && n.role != want_role do continue
				lm, le := ocr_confusable_matches(n.label, name_str)
				vm, ve := ocr_confusable_matches(n.value, name_str)
				matched := want_exact ? ((lm && le) || (vm && ve)) : (lm || vm)
				if !matched do continue
				if seen == nth do return &n, true
				seen += 1
			}
		}
	}
	// Pass 3: self-healing token-overlap / prefix similarity fallback (survives minor UI label drift!).
	if len(want_name) >= 3 && nth == 0 {
		want_toks := strings.fields(want_name, context.temp_allocator)
		if len(want_toks) > 0 {
			best: ^Ui_Node = nil
			best_sc: f32 = 0
			for &n in snap.nodes {
				if has_role && n.role != want_role do continue
				nl := strings.to_lower(n.label, context.temp_allocator)
				if len(nl) < 2 do continue
				cand_toks := strings.fields(nl, context.temp_allocator)
				if len(cand_toks) == 0 do continue
				hits := 0
				for wt in want_toks {
					if len(wt) < 2 do continue
					for ct in cand_toks {
						if ct == wt || (len(wt) >= 4 && len(ct) >= 4 && (strings.has_prefix(ct, wt[:4]) || strings.has_prefix(wt, ct[:4]))) {
							hits += 1
							break
						}
					}
				}
				sc := f32(hits) / f32(len(want_toks))
				if sc >= 0.5 && sc > best_sc {
					best_sc = sc
					best = &n
				}
			}
			if best != nil do return best, true
		}
	}
	return nil, false
}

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
	if len(n.automation_id) > 0 {
		strings.write_string(sb, " id=")
		strings.write_string(sb, n.automation_id)
	}
	if len(n.url) > 0 {
		strings.write_string(sb, " -> ")
		strings.write_string(sb, n.url)
	}
	if .Focused in n.flags do strings.write_string(sb, " focused")
	if .Checked in n.flags do strings.write_string(sb, " checked")
	if .Selected in n.flags do strings.write_string(sb, " selected")
	if .Expanded in n.flags do strings.write_string(sb, " expanded")
	if .Secure in n.flags do strings.write_string(sb, " secure")
	if !(.Enabled in n.flags) && n.role != .Static_Text && n.role != .Generic {
		strings.write_string(sb, " disabled")
	}
	if .Ocr_Derived in n.flags do strings.write_string(sb, " ocr")
	strings.write_byte(sb, '\n')
}

format_snapshot_tree :: proc(snap: ^Ui_Snapshot, allocator := context.allocator, find := "", interactive_only := false, role_filter := "") -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	if snap.revision > 0 {
		fmt.sbprintf(&sb, "[%s] %s | %s | seq=%d rev=%d nodes=%d\n",
			snap.surface_id,
			len(snap.title) > 0 ? snap.title : "(untitled)",
			snap.url_or_app,
			snap.seq,
			snap.revision,
			len(snap.nodes),
		)
	} else {
		fmt.sbprintf(&sb, "[%s] %s | %s | seq=%d nodes=%d\n",
			snap.surface_id,
			len(snap.title) > 0 ? snap.title : "(untitled)",
			snap.url_or_app,
			snap.seq,
			len(snap.nodes),
		)
	}
	terms := parse_query_terms(find, context.temp_allocator)
	want_role, has_role_filter := parse_role_filter(role_filter)
	matched := 0
	collapsed_menus := 0
	collapsed_names := make([dynamic]string, 0, 8, context.temp_allocator)
	for n in snap.nodes {
		if interactive_only && !node_is_interactive(n) do continue
		if has_role_filter && n.role != want_role do continue
		if len(terms) > 0 && !node_matches_query_terms(n, terms) do continue
		if .Menu_Collapsed in n.flags {
			collapsed_menus += 1
			if len(n.label) > 0 && len(collapsed_names) < 8 {
				dup := false
				for existing in collapsed_names {
					if existing == n.label {
						dup = true
						break
					}
				}
				if !dup do append(&collapsed_names, n.label)
			}
		}
		format_node_line(&sb, "", n)
		matched += 1
	}
	if len(terms) == 0 && collapsed_menus > 0 {
		noun := collapsed_menus == 1 ? "closed menu" : "closed menus"
		if len(collapsed_names) > 0 {
			joined := strings.join(collapsed_names[:], ", ", context.temp_allocator)
			suffix := collapsed_menus > len(collapsed_names) ? ", ..." : ""
			fmt.sbprintf(&sb, "note: %d %s collapsed (%s%s); pass find or use op:\"menu\" to inspect\n",
				collapsed_menus, noun, joined, suffix)
		} else {
			fmt.sbprintf(&sb, "note: %d %s collapsed; pass find or use op:\"menu\" to inspect\n",
				collapsed_menus, noun)
		}
	}
	if (len(terms) > 0 || has_role_filter) && matched == 0 {
		q_disp := len(find) > 0 ? find : role_filter
		fmt.sbprintf(&sb, "(no nodes match %q; %d total nodes)\n", q_disp, len(snap.nodes))
	}
	return strings.to_string(sb)
}

Ui_Diff_Stats :: struct {
	added:   int,
	removed: int,
	changed: int,
	same:    bool,
}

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
		if curr.revision > 0 {
			return fmt.aprintf("[%s] no changes | seq=%d rev=%d nodes=%d\n",
				curr.surface_id, curr.seq, curr.revision, len(curr.nodes), allocator = allocator), stats
		}
		return fmt.aprintf("[%s] no changes | seq=%d nodes=%d\n",
			curr.surface_id, curr.seq, len(curr.nodes), allocator = allocator), stats
	}

	prev_keys := compute_node_stable_keys(prev.nodes, context.temp_allocator)
	curr_keys := compute_node_stable_keys(curr.nodes, context.temp_allocator)
	prev_map := make(map[u64]int, len(prev.nodes) * 2 + 4, context.temp_allocator)
	for k, idx in prev_keys {
		prev_map[k] = idx
	}
	curr_seen := make([]bool, len(prev.nodes), context.temp_allocator)

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	if curr.revision > 0 {
		fmt.sbprintf(&sb, "[%s] diff %d->%d rev=%d | %s\n",
			curr.surface_id, prev.seq, curr.seq, curr.revision,
			len(curr.title) > 0 ? curr.title : curr.url_or_app,
		)
	} else {
		fmt.sbprintf(&sb, "[%s] diff %d->%d | %s\n",
			curr.surface_id, prev.seq, curr.seq,
			len(curr.title) > 0 ? curr.title : curr.url_or_app,
		)
	}

	for n, idx in curr.nodes {
		k := curr_keys[idx]
		if old_idx, ok := prev_map[k]; ok {
			curr_seen[old_idx] = true
			old := prev.nodes[old_idx]
			if old.label != n.label || old.value != n.value || old.flags != n.flags || old.ref != n.ref ||
			   old.automation_id != n.automation_id || old.url != n.url {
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

	// Token budget optimization (stolen from cua-driver): if >65% of the view changed
	// (e.g. page/dialog transition), emit the clean full tree instead of noisy -old/+new pairs.
	diff_s := strings.to_string(sb)
	if len(curr.nodes) > 4 && (stats.added + stats.removed) * 10 > len(curr.nodes) * 13 {
		return format_snapshot_tree(curr, allocator), stats
	}
	return strings.clone(diff_s, allocator), stats
}
