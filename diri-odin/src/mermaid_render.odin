package diri

// ── Native GPU Mermaid Diagram Parser & Renderer ─────────────────────────────
//
// Parses fenced ```mermaid blocks and renders them directly with Diri's GPU
// draw primitives (SDF rects, anti-aliased line segments, glyphs) — zero WebView,
// cross-platform across Metal, GLES3, and D3D11.
//
// Supported diagram types:
//   - flowchart / graph (TD, TB, LR, RL, BT): rect, rounded, diamond, circle
//     nodes; solid, dashed, thick arrows; pipe (`-->|lbl|`) and inline labels
//   - sequenceDiagram: participants/actors, solid & dashed arrows, self-calls,
//     and Note over/left/right boxes
//   - stateDiagram / stateDiagram-v2: [*] start/end states + transitions
//
// Unsupported types fall back gracefully to a clean syntax-styled code card.
// Hovering reveals quiet `Source` / `Diagram` and `Copy` controls.

import "core:fmt"
import "core:math"
import "core:strings"

MERMAID_MAX_NODES :: 32
MERMAID_MAX_EDGES :: 64
MERMAID_MAX_SEQ_P :: 10
MERMAID_MAX_SEQ_M :: 48

Mermaid_Kind :: enum u8 {
	Unsupported,
	Flowchart,
	Sequence,
	State,
}

Mermaid_Dir :: enum u8 {
	TD, // top-down (also TB)
	LR, // left-right
	BT, // bottom-top
	RL, // right-left
}

Mermaid_Shape :: enum u8 {
	Rect,
	Rounded,
	Diamond,
	Circle,
	Start_End, // [*] in state diagrams
}

Mermaid_Edge_Style :: enum u8 {
	Solid,
	Dashed,
	Thick,
	Line, // no arrowhead
}

Mermaid_Node :: struct {
	id:    string,
	label: string,
	shape: Mermaid_Shape,
	layer: int,
	order: int,
	r:     Rect,
}

Mermaid_Edge :: struct {
	from:  int,
	to:    int,
	label: string,
	style: Mermaid_Edge_Style,
}

Mermaid_Seq_Msg_Kind :: enum u8 {
	Call,
	Note,
}

Mermaid_Seq_Msg :: struct {
	kind:   Mermaid_Seq_Msg_Kind,
	from:   int,
	to:     int,
	label:  string,
	dashed: bool,
}

Mermaid_Doc :: struct {
	kind:   Mermaid_Kind,
	dir:    Mermaid_Dir,
	nodes:  [dynamic]Mermaid_Node,
	edges:  [dynamic]Mermaid_Edge,
	seq_p:  [dynamic]Mermaid_Node,
	seq_m:  [dynamic]Mermaid_Seq_Msg,
}

// ── Parser ───────────────────────────────────────────────────────────────────

@(private = "file")
mm_trim_quotes :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if len(t) >= 2 && ((t[0] == '"' && t[len(t) - 1] == '"') || (t[0] == '\'' && t[len(t) - 1] == '\'')) {
		return t[1:len(t) - 1]
	}
	return t
}

@(private = "file")
mm_find_or_add_node :: proc(doc: ^Mermaid_Doc, id, label: string, shape: Mermaid_Shape) -> int {
	for &n, i in doc.nodes {
		if n.id == id {
			if len(label) > 0 && (n.label == n.id || len(n.label) == 0) {
				n.label = label
			}
			if shape != .Rect && n.shape == .Rect do n.shape = shape
			return i
		}
	}
	if len(doc.nodes) >= MERMAID_MAX_NODES do return -1
	lbl := len(label) > 0 ? label : id
	append(&doc.nodes, Mermaid_Node{id = id, label = lbl, shape = shape})
	return len(doc.nodes) - 1
}

// Parses a flowchart node token like `A[Build app]`, `B{Tests pass?}`, `C((Done))`, `D(Cache)`.
@(private = "file")
mm_parse_node_tok :: proc(tok: string) -> (id, label: string, shape: Mermaid_Shape) {
	t := strings.trim_space(tok)
	if len(t) == 0 do return "", "", .Rect
	// Strip trailing `:::class` styling if present.
	if ci := strings.index(t, ":::"); ci >= 0 do t = strings.trim_space(t[:ci])
	// Find first shape opener.
	op_i := -1
	for i in 0 ..< len(t) {
		if t[i] == '[' || t[i] == '(' || t[i] == '{' {
			op_i = i
			break
		}
	}
	if op_i <= 0 {
		return t, t, .Rect
	}
	id = strings.trim_space(t[:op_i])
	rest := t[op_i:]
	switch {
	case strings.has_prefix(rest, "((") && strings.has_suffix(rest, "))") && len(rest) >= 4:
		return id, mm_trim_quotes(rest[2:len(rest) - 2]), .Circle
	case strings.has_prefix(rest, "([") && strings.has_suffix(rest, "])") && len(rest) >= 4:
		return id, mm_trim_quotes(rest[2:len(rest) - 2]), .Rounded
	case strings.has_prefix(rest, "[(") && strings.has_suffix(rest, ")]") && len(rest) >= 4:
		return id, mm_trim_quotes(rest[2:len(rest) - 2]), .Rounded
	case strings.has_prefix(rest, "{{") && strings.has_suffix(rest, "}}") && len(rest) >= 4:
		return id, mm_trim_quotes(rest[2:len(rest) - 2]), .Diamond
	case strings.has_prefix(rest, "[") && strings.has_suffix(rest, "]") && len(rest) >= 2:
		return id, mm_trim_quotes(rest[1:len(rest) - 1]), .Rect
	case strings.has_prefix(rest, "(") && strings.has_suffix(rest, ")") && len(rest) >= 2:
		return id, mm_trim_quotes(rest[1:len(rest) - 1]), .Rounded
	case strings.has_prefix(rest, "{") && strings.has_suffix(rest, "}") && len(rest) >= 2:
		return id, mm_trim_quotes(rest[1:len(rest) - 1]), .Diamond
	}
	return id, id, .Rect
}

@(private = "file")
mm_find_arrow :: proc(s: string) -> (pos, end_pos: int, style: Mermaid_Edge_Style, label: string, ok: bool) {
	// Skip bracketed node labels while scanning for an arrow operator.
	depth := 0
	in_q := false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '"' { in_q = !in_q; continue }
		if in_q do continue
		if c == '[' || c == '(' || c == '{' { depth += 1; continue }
		if c == ']' || c == ')' || c == '}' { if depth > 0 do depth -= 1; continue }
		if depth > 0 do continue

		// Match `-.->`, `==>`, `-->`, `---`, or `-- text -->`
		if i + 4 <= len(s) && s[i:i + 4] == "-.->" {
			pos, end_pos, style, ok = i, i + 4, .Dashed, true
		} else if i + 3 <= len(s) && s[i:i + 3] == "==>" {
			pos, end_pos, style, ok = i, i + 3, .Thick, true
		} else if i + 3 <= len(s) && s[i:i + 3] == "-->" {
			pos, end_pos, style, ok = i, i + 3, .Solid, true
		} else if i + 3 <= len(s) && s[i:i + 3] == "---" {
			pos, end_pos, style, ok = i, i + 3, .Line, true
		} else if i + 3 <= len(s) && s[i:i + 3] == "-- " {
			if arr := strings.index(s[i + 3:], "-->"); arr >= 0 {
				return i, i + 3 + arr + 3, .Solid, strings.trim_space(s[i + 3:i + 3 + arr]), true
			}
		} else if i + 3 <= len(s) && s[i:i + 3] == "-. " {
			if arr := strings.index(s[i + 3:], ".->"); arr >= 0 {
				return i, i + 3 + arr + 3, .Dashed, strings.trim_space(s[i + 3:i + 3 + arr]), true
			}
		}
		if ok {
			// Check for trailing `|label|` right after the arrow.
			after := strings.trim_left_space(s[end_pos:])
			if len(after) > 1 && after[0] == '|' {
				if close := strings.index_byte(after[1:], '|'); close >= 0 {
					label = strings.trim_space(after[1:1 + close])
					delta := len(s[end_pos:]) - len(after)
					end_pos += delta + close + 2
				}
			}
			return
		}
	}
	return 0, 0, .Solid, "", false
}

@(private = "file")
mm_seq_find_or_add :: proc(doc: ^Mermaid_Doc, id, label: string) -> int {
	for &p, i in doc.seq_p {
		if p.id == id {
			if len(label) > 0 && p.label == p.id do p.label = label
			return i
		}
	}
	if len(doc.seq_p) >= MERMAID_MAX_SEQ_P do return -1
	append(&doc.seq_p, Mermaid_Node{id = id, label = len(label) > 0 ? label : id})
	return len(doc.seq_p) - 1
}

mermaid_parse :: proc(lines: []string, allocator := context.temp_allocator) -> Mermaid_Doc {
	doc: Mermaid_Doc
	doc.nodes = make([dynamic]Mermaid_Node, 0, 12, allocator)
	doc.edges = make([dynamic]Mermaid_Edge, 0, 16, allocator)
	doc.seq_p = make([dynamic]Mermaid_Node, 0, 6, allocator)
	doc.seq_m = make([dynamic]Mermaid_Seq_Msg, 0, 16, allocator)

	start_line := -1
	for ln, i in lines {
		t := strings.trim_space(ln)
		if len(t) == 0 || strings.has_prefix(t, "%%") do continue
		low := strings.to_lower(t, context.temp_allocator)
		switch {
		case strings.has_prefix(low, "flowchart") || strings.has_prefix(low, "graph"):
			doc.kind = .Flowchart
			doc.dir = .TD
			fields := strings.fields(t, context.temp_allocator)
			if len(fields) >= 2 {
				d := strings.to_upper(fields[1], context.temp_allocator)
				switch d {
				case "LR":       doc.dir = .LR
				case "RL":       doc.dir = .RL
				case "BT":       doc.dir = .BT
				case "TD", "TB": doc.dir = .TD
				}
			}
		case strings.has_prefix(low, "sequencediagram"):
			doc.kind = .Sequence
		case strings.has_prefix(low, "statediagram"):
			doc.kind = .State
			doc.dir = .TD
		case:
			doc.kind = .Unsupported
		}
		start_line = i + 1
		break
	}
	if doc.kind == .Unsupported || start_line < 0 do return doc

	for li in start_line ..< len(lines) {
		raw := strings.trim_space(lines[li])
		if len(raw) == 0 || strings.has_prefix(raw, "%%") do continue
		// Strip trailing semicolon.
		raw = strings.trim_right(raw, "; ")
		low := strings.to_lower(raw, context.temp_allocator)

		#partial switch doc.kind {
		case .Flowchart:
			if strings.has_prefix(low, "subgraph") || low == "end" ||
			   strings.has_prefix(low, "classdef ") || strings.has_prefix(low, "class ") ||
			   strings.has_prefix(low, "style ") || strings.has_prefix(low, "linkstyle ") ||
			   strings.has_prefix(low, "direction ") {
				continue
			}
			// Support chained edges on one line: `A --> B --> C`
			rest := raw
			prev_idx := -1
			for len(rest) > 0 {
				pos, end_pos, style, lbl, has_arr := mm_find_arrow(rest)
				if !has_arr {
					if prev_idx < 0 {
						id, nl, sh := mm_parse_node_tok(rest)
						if len(id) > 0 do _ = mm_find_or_add_node(&doc, id, nl, sh)
					}
					break
				}
				lhs := strings.trim_space(rest[:pos])
				rhs_full := strings.trim_space(rest[end_pos:])
				// Find where the right-hand node ends (before any next arrow).
				next_pos, _, _, _, has_next := mm_find_arrow(rhs_full)
				rhs := has_next ? strings.trim_space(rhs_full[:next_pos]) : rhs_full

				from_idx := prev_idx
				if len(lhs) > 0 {
					lid, ll, lsh := mm_parse_node_tok(lhs)
					if len(lid) > 0 do from_idx = mm_find_or_add_node(&doc, lid, ll, lsh)
				}
				to_idx := -1
				if len(rhs) > 0 {
					rid, rl, rsh := mm_parse_node_tok(rhs)
					if len(rid) > 0 do to_idx = mm_find_or_add_node(&doc, rid, rl, rsh)
				}
				if from_idx >= 0 && to_idx >= 0 && len(doc.edges) < MERMAID_MAX_EDGES {
					append(&doc.edges, Mermaid_Edge{from = from_idx, to = to_idx, label = lbl, style = style})
				}
				prev_idx = to_idx
				if !has_next do break
				rest = rhs_full[next_pos:]
			}

		case .State:
			if strings.has_prefix(low, "direction ") {
				if strings.contains(low, "lr") do doc.dir = .LR
				continue
			}
			if arr := strings.index(raw, "-->"); arr >= 0 {
				lhs := strings.trim_space(raw[:arr])
				rhs_rest := strings.trim_space(raw[arr + 3:])
				lbl := ""
				if col := strings.index_byte(rhs_rest, ':'); col >= 0 {
					lbl = strings.trim_space(rhs_rest[col + 1:])
					rhs_rest = strings.trim_space(rhs_rest[:col])
				}
				lsh := lhs == "[*]" ? Mermaid_Shape.Start_End : Mermaid_Shape.Rounded
				rsh := rhs_rest == "[*]" ? Mermaid_Shape.Start_End : Mermaid_Shape.Rounded
				lid := lhs == "[*]" ? "__start__" : lhs
				rid := rhs_rest == "[*]" ? "__end__" : rhs_rest
				fi := mm_find_or_add_node(&doc, lid, lhs == "[*]" ? "" : lhs, lsh)
				ti := mm_find_or_add_node(&doc, rid, rhs_rest == "[*]" ? "" : rhs_rest, rsh)
				if fi >= 0 && ti >= 0 && len(doc.edges) < MERMAID_MAX_EDGES {
					append(&doc.edges, Mermaid_Edge{from = fi, to = ti, label = lbl, style = .Solid})
				}
			}

		case .Sequence:
			if strings.has_prefix(low, "participant ") || strings.has_prefix(low, "actor ") {
				rest := strings.trim_space(raw[strings.index_byte(raw, ' ') + 1:])
				if as_i := strings.index(rest, " as "); as_i >= 0 {
					id := strings.trim_space(rest[:as_i])
					lbl := strings.trim_space(rest[as_i + 4:])
					_ = mm_seq_find_or_add(&doc, id, lbl)
				} else if len(rest) > 0 {
					_ = mm_seq_find_or_add(&doc, rest, rest)
				}
				continue
			}
			if strings.has_prefix(low, "note ") {
				if col := strings.index_byte(raw, ':'); col >= 0 && len(doc.seq_m) < MERMAID_MAX_SEQ_M {
					hdr := strings.trim_space(raw[5:col])
					body := strings.trim_space(raw[col + 1:])
					if sp := strings.last_index_byte(hdr, ' '); sp >= 0 {
						p_spec := strings.trim_space(hdr[sp + 1:])
						p0, p1 := p_spec, p_spec
						if cm := strings.index_byte(p_spec, ','); cm >= 0 {
							p0 = strings.trim_space(p_spec[:cm])
							p1 = strings.trim_space(p_spec[cm + 1:])
						}
						i0 := mm_seq_find_or_add(&doc, p0, p0)
						i1 := mm_seq_find_or_add(&doc, p1, p1)
						if i0 >= 0 && i1 >= 0 {
							append(&doc.seq_m, Mermaid_Seq_Msg{kind = .Note, from = i0, to = i1, label = body})
						}
					}
				}
				continue
			}
			// Arrows: `-->>`, `->>`, `-->`, `->`
			arr_op := ""
			arr_pos := -1
			dashed := false
			for op in ([4]string{"-->>", "->>", "-->", "->"}) {
				if idx := strings.index(raw, op); idx > 0 {
					arr_pos = idx
					arr_op = op
					dashed = strings.has_prefix(op, "--")
					break
				}
			}
			if arr_pos > 0 && len(doc.seq_m) < MERMAID_MAX_SEQ_M {
				lhs := strings.trim_space(raw[:arr_pos])
				rhs_all := strings.trim_space(raw[arr_pos + len(arr_op):])
				lbl := ""
				if col := strings.index_byte(rhs_all, ':'); col >= 0 {
					lbl = strings.trim_space(rhs_all[col + 1:])
					rhs_all = strings.trim_space(rhs_all[:col])
				}
				rhs := strings.trim_right(rhs_all, "+- ")
				if len(lhs) > 0 && len(rhs) > 0 {
					fi := mm_seq_find_or_add(&doc, lhs, lhs)
					ti := mm_seq_find_or_add(&doc, rhs, rhs)
					if fi >= 0 && ti >= 0 {
						append(&doc.seq_m, Mermaid_Seq_Msg{kind = .Call, from = fi, to = ti, label = lbl, dashed = dashed})
					}
				}
			}
		}
	}
	return doc
}

// ── Layout & GPU Rendering ───────────────────────────────────────────────────

@(private = "file")
mm_assign_layers :: proc(doc: ^Mermaid_Doc) -> int {
	n := len(doc.nodes)
	if n == 0 do return 0
	for &nd in doc.nodes do nd.layer = 0
	// Relax layers up to n-1 times (bounded so cycles terminate safely).
	for _ in 0 ..< n {
		changed := false
		for e in doc.edges {
			if e.from == e.to do continue
			if doc.nodes[e.to].layer < doc.nodes[e.from].layer + 1 && doc.nodes[e.from].layer + 1 < n {
				doc.nodes[e.to].layer = doc.nodes[e.from].layer + 1
				changed = true
			}
		}
		if !changed do break
	}
	max_layer := 0
	for nd in doc.nodes do if nd.layer > max_layer do max_layer = nd.layer
	if doc.dir == .BT || doc.dir == .RL {
		for &nd in doc.nodes do nd.layer = max_layer - nd.layer
	}
	// Assign order within each layer.
	counts := make([]int, max_layer + 1, context.temp_allocator)
	for &nd in doc.nodes {
		nd.order = counts[nd.layer]
		counts[nd.layer] += 1
	}
	return max_layer + 1
}

@(private = "file")
mm_draw_arrowhead :: proc(dl: ^Draw_List, from, tip: [2]f32, col: Color) {
	dx, dy := tip[0] - from[0], tip[1] - from[1]
	l := math.sqrt(dx * dx + dy * dy)
	if l < 0.001 do return
	ux, uy := dx / l, dy / l
	px, py := -uy, ux
	sz: f32 = 6.0
	w1 := [2]f32{tip[0] - ux * sz + px * (sz * 0.55), tip[1] - uy * sz + py * (sz * 0.55)}
	w2 := [2]f32{tip[0] - ux * sz - px * (sz * 0.55), tip[1] - uy * sz - py * (sz * 0.55)}
	draw_line_piece(dl, w1, tip, 1.4, 1.0, 0, 0, 0, col)
	draw_line_piece(dl, w2, tip, 1.4, 1.0, 0, 0, 0, col)
}

@(private = "file")
mm_layout_flow :: proc(doc: ^Mermaid_Doc, x, y, w: f32, pt: f32) -> f32 {
	num_layers := mm_assign_layers(doc)
	if num_layers == 0 do return 0
	pad_x: f32 = 20.0
	pad_y: f32 = 20.0
	usable_w := max(140.0, w - pad_x * 2)
	horiz := doc.dir == .LR || doc.dir == .RL

	// Compute natural node sizes.
	for &nd in doc.nodes {
		if nd.shape == .Start_End {
			nd.r.w = 18.0
			nd.r.h = 18.0
		} else {
			tw := measure_text(nd.label, pt)
			pad: f32 = nd.shape == .Diamond ? 32.0 : 24.0
			nd.r.w = clamp(tw + pad, 64.0, min(200.0, usable_w * 0.45))
			nd.r.h = nd.shape == .Diamond ? 38.0 : 32.0
		}
	}

	if !horiz {
		// Top-Down / Bottom-Top: each layer is a horizontal row.
		gap_x: f32 = 22.0
		gap_y: f32 = 40.0
		cur_y := y + pad_y
		for l in 0 ..< num_layers {
			row_w: f32 = 0
			row_h: f32 = 0
			cnt := 0
			for &nd in doc.nodes {
				if nd.layer != l do continue
				if cnt > 0 do row_w += gap_x
				row_w += nd.r.w
				row_h = max(row_h, nd.r.h)
				cnt += 1
			}
			// Compress widths cleanly if a wide layer overflows.
			scale: f32 = row_w > usable_w ? usable_w / row_w : 1.0
			start_x := x + pad_x + max(0, (usable_w - row_w * scale) * 0.5)
			cx := start_x
			for &nd in doc.nodes {
				if nd.layer != l do continue
				nd.r.w *= scale
				nd.r.x = cx
				nd.r.y = cur_y + (row_h - nd.r.h) * 0.5
				cx += nd.r.w + gap_x * scale
			}
			cur_y += row_h + (l + 1 < num_layers ? gap_y : 0)
		}
		return (cur_y + pad_y) - y
	}

	// Left-Right / Right-Left: each layer is a vertical column.
	has_edge_labels := false
	for e in doc.edges do if len(e.label) > 0 { has_edge_labels = true; break }
	gap_x: f32 = has_edge_labels ? 72.0 : 40.0
	gap_y: f32 = 22.0
	col_w := make([]f32, num_layers, context.temp_allocator)
	col_h := make([]f32, num_layers, context.temp_allocator)
	total_w: f32 = 0
	max_h: f32 = 0
	for l in 0 ..< num_layers {
		cnt := 0
		for &nd in doc.nodes {
			if nd.layer != l do continue
			col_w[l] = max(col_w[l], nd.r.w)
			if cnt > 0 do col_h[l] += gap_y
			col_h[l] += nd.r.h
			cnt += 1
		}
		if l > 0 do total_w += gap_x
		total_w += col_w[l]
		max_h = max(max_h, col_h[l])
	}
	scale: f32 = total_w > usable_w ? usable_w / total_w : 1.0
	cx := x + pad_x + max(0, (usable_w - total_w * scale) * 0.5)
	for l in 0 ..< num_layers {
		cy := y + pad_y + (max_h - col_h[l]) * 0.5
		cw := col_w[l] * scale
		for &nd in doc.nodes {
			if nd.layer != l do continue
			nd.r.w = min(nd.r.w * scale, cw)
			nd.r.x = cx + (cw - nd.r.w) * 0.5
			nd.r.y = cy
			cy += nd.r.h + gap_y
		}
		cx += cw + gap_x * scale
	}
	return max_h + pad_y * 2
}

@(private = "file")
mm_draw_flow :: proc(dl: ^Draw_List, doc: ^Mermaid_Doc, pt: f32, th: ^Theme) {
	edge_col := th.text_muted
	horiz := doc.dir == .LR || doc.dir == .RL

	// 1. Edges behind nodes.
	for e in doc.edges {
		a := doc.nodes[e.from].r
		b := doc.nodes[e.to].r
		p0, p1: [2]f32
		if horiz {
			if b.x >= a.x {
				p0 = {a.x + a.w, a.y + a.h * 0.5}
				p1 = {b.x, b.y + b.h * 0.5}
			} else {
				p0 = {a.x, a.y + a.h * 0.5}
				p1 = {b.x + b.w, b.y + b.h * 0.5}
			}
		} else {
			if b.y >= a.y {
				p0 = {a.x + a.w * 0.5, a.y + a.h}
				p1 = {b.x + b.w * 0.5, b.y}
			} else {
				p0 = {a.x + a.w * 0.5, a.y}
				p1 = {b.x + b.w * 0.5, b.y + b.h}
			}
		}
		thick: f32 = e.style == .Thick ? 2.2 : 1.35
		dash_l: f32 = e.style == .Dashed ? 6.0 : 0.0
		dash_r: f32 = e.style == .Dashed ? 0.55 : 0.0

		// Orthogonal elbow when offset across axes, straight line when aligned.
		aligned := horiz ? math.abs(p0[1] - p1[1]) < 4.0 : math.abs(p0[0] - p1[0]) < 4.0
		arr_from := p0
		lbl_pos := [2]f32{(p0[0] + p1[0]) * 0.5, (p0[1] + p1[1]) * 0.5}
		if aligned {
			draw_line_piece(dl, p0, p1, thick, thick, 0, dash_l, dash_r, edge_col)
			if horiz do lbl_pos = {(p0[0] + p1[0]) * 0.5 + (p1[0] - p0[0]) * 0.14, p1[1]}
		} else if horiz {
			mx := p0[0] + (p1[0] - p0[0]) * 0.28
			m0 := [2]f32{mx, p0[1]}
			m1 := [2]f32{mx, p1[1]}
			draw_line_piece(dl, p0, m0, thick, thick, 0, dash_l, dash_r, edge_col)
			draw_line_piece(dl, m0, m1, thick, thick, 0, dash_l, dash_r, edge_col)
			draw_line_piece(dl, m1, p1, thick, thick, 0, dash_l, dash_r, edge_col)
			arr_from = m1
			lbl_pos = {(mx + p1[0]) * 0.5, p1[1]}
		} else {
			my := p0[1] + (p1[1] - p0[1]) * 0.35
			m0 := [2]f32{p0[0], my}
			m1 := [2]f32{p1[0], my}
			draw_line_piece(dl, p0, m0, thick, thick, 0, dash_l, dash_r, edge_col)
			draw_line_piece(dl, m0, m1, thick, thick, 0, dash_l, dash_r, edge_col)
			draw_line_piece(dl, m1, p1, thick, thick, 0, dash_l, dash_r, edge_col)
			arr_from = m1
			lbl_pos = {p1[0], (my + p1[1]) * 0.5}
		}
		if e.style != .Line do mm_draw_arrowhead(dl, arr_from, p1, edge_col)

		if len(e.label) > 0 {
			lpt := max(10.0, pt - 1.5)
			lw := measure_text(e.label, lpt) + 10.0
			lh := lpt + 5.0
			lr := Rect{lbl_pos[0] - lw * 0.5, lbl_pos[1] - lh * 0.5, lw, lh}
			draw_rect(dl, lr, th.surfaces[1], 4.0)
			draw_text_center(dl, e.label, lr, lpt, th.text_secondary)
		}
	}

	// 2. Nodes.
	for nd in doc.nodes {
		switch nd.shape {
		case .Start_End:
			cx, cy := nd.r.x + nd.r.w * 0.5, nd.r.y + nd.r.h * 0.5
			draw_rect(dl, Rect{cx - 6, cy - 6, 12, 12}, th.text_secondary, 6.0)
		case .Circle:
			rad := min(nd.r.w, nd.r.h) * 0.5
			draw_rect(dl, nd.r, th.surfaces[2], rad, th.border_strong, 1.0)
			draw_text_center(dl, nd.label, nd.r, pt, th.text)
		case .Diamond:
			// Crisp diamond outline with 4 GPU line segments (no rectangular inner bleed).
			cx, cy := nd.r.x + nd.r.w * 0.5, nd.r.y + nd.r.h * 0.5
			top := [2]f32{cx, nd.r.y}
			right := [2]f32{nd.r.x + nd.r.w, cy}
			bot := [2]f32{cx, nd.r.y + nd.r.h}
			left := [2]f32{nd.r.x, cy}
			draw_line_piece(dl, top, right, 1.25, 1.25, 0, 0, 0, th.border_strong)
			draw_line_piece(dl, right, bot, 1.25, 1.25, 0, 0, 0, th.border_strong)
			draw_line_piece(dl, bot, left, 1.25, 1.25, 0, 0, 0, th.border_strong)
			draw_line_piece(dl, left, top, 1.25, 1.25, 0, 0, 0, th.border_strong)
			draw_text_center(dl, nd.label, nd.r, pt, th.text)
		case .Rounded:
			draw_rect(dl, nd.r, th.surfaces[2], nd.r.h * 0.5, th.border_strong, 1.0)
			draw_text_center(dl, nd.label, nd.r, pt, th.text)
		case .Rect:
			draw_rect(dl, nd.r, th.surfaces[2], 7.0, th.border_strong, 1.0)
			draw_text_center(dl, nd.label, nd.r, pt, th.text)
		}
	}
}

@(private = "file")
mm_layout_and_draw_seq :: proc(dl: ^Draw_List, doc: ^Mermaid_Doc, x, y, w, pt: f32, th: ^Theme) -> f32 {
	np := len(doc.seq_p)
	if np == 0 do return 0
	pad_x: f32 = 18.0
	pad_y: f32 = 18.0
	head_h: f32 = 30.0
	row_h: f32 = 34.0
	usable_w := max(140.0, w - pad_x * 2)
	col_step := usable_w / f32(np)
	box_w := min(132.0, max(56.0, col_step - 12.0))
	body_h := max(row_h, f32(len(doc.seq_m)) * row_h + 16.0)
	total_h := pad_y + head_h + body_h + pad_y
	if dl == nil do return total_h

	// Participant headers + dashed vertical lifelines.
	xs := make([]f32, np, context.temp_allocator)
	for p, i in doc.seq_p {
		cx := x + pad_x + col_step * (f32(i) + 0.5)
		xs[i] = cx
		hr := Rect{cx - box_w * 0.5, y + pad_y, box_w, head_h}
		draw_rect(dl, hr, th.surfaces[2], 7.0, th.border_strong, 1.0)
		draw_text_center(dl, p.label, hr, pt, th.text)
		draw_line_piece(dl, {cx, hr.y + hr.h + 2}, {cx, y + total_h - pad_y}, 1.0, 1.0, 0, 5.0, 0.5, th.border)
	}

	// Messages & Notes.
	lpt := max(10.0, pt - 1.0)
	for m, mi in doc.seq_m {
		my := y + pad_y + head_h + 22.0 + f32(mi) * row_h
		x0, x1 := xs[m.from], xs[m.to]
		if m.kind == .Note {
			lx, rx := min(x0, x1) - box_w * 0.35, max(x0, x1) + box_w * 0.35
			nr := Rect{lx, my - 12.0, max(60.0, rx - lx), 24.0}
			draw_rect(dl, nr, th.surfaces[2], 5.0, th.border, 1.0)
			draw_text_center(dl, m.label, nr, lpt, th.text_secondary)
			continue
		}
		dash_l: f32 = m.dashed ? 5.5 : 0.0
		dash_r: f32 = m.dashed ? 0.55 : 0.0
		if m.from == m.to {
			// Self-call loop.
			loop_w: f32 = 28.0
			p0 := [2]f32{x0, my - 6}
			p1 := [2]f32{x0 + loop_w, my - 6}
			p2 := [2]f32{x0 + loop_w, my + 8}
			p3 := [2]f32{x0, my + 8}
			draw_line_piece(dl, p0, p1, 1.35, 1.35, 0, dash_l, dash_r, th.text_secondary)
			draw_line_piece(dl, p1, p2, 1.35, 1.35, 0, dash_l, dash_r, th.text_secondary)
			draw_line_piece(dl, p2, p3, 1.35, 1.35, 0, dash_l, dash_r, th.text_secondary)
			mm_draw_arrowhead(dl, p2, p3, th.text_secondary)
			if len(m.label) > 0 {
				draw_text(dl, m.label, x0 + loop_w + 6, my + 4, lpt, th.text_secondary)
			}
		} else {
			draw_line_piece(dl, {x0, my}, {x1, my}, 1.35, 1.35, 0, dash_l, dash_r, th.text_secondary)
			mm_draw_arrowhead(dl, {x0, my}, {x1, my}, th.text_secondary)
			if len(m.label) > 0 {
				lw := measure_text(m.label, lpt) + 8.0
				mid := (x0 + x1) * 0.5
				lr := Rect{mid - lw * 0.5, my - lpt - 7.0, lw, lpt + 4.0}
				draw_text_center(dl, m.label, lr, lpt, th.text_secondary)
			}
		}
	}
	return total_h
}

// Measures or draws a fenced ```mermaid block directly in the chat markdown stream.
mermaid_layout_or_draw :: proc(
	dl: ^Draw_List,
	lines: []string,
	fence_open: bool,
	x, y, w: f32,
	sm: Size_Metrics,
	th: ^Theme,
	copied: bool,
	copy_lbl, copied_lbl: string,
	mx, my: f32,
	blocked: bool,
	wi: ^Words_Interact = nil,
) -> f32 {
	key := visual_block_key(lines) ~ 0x4D45524D414944
	show_src := visual_show_source_get(key)
	doc := mermaid_parse(lines, context.temp_allocator)
	can_draw := !fence_open && doc.kind != .Unsupported && (len(doc.nodes) > 0 || len(doc.seq_p) > 0)

	// Build raw source string for Copy button & Source view.
	src_sb := strings.builder_make(context.temp_allocator)
	for ln, i in lines {
		if i > 0 do strings.write_byte(&src_sb, '\n')
		strings.write_string(&src_sb, ln)
	}
	src_text := strings.to_string(src_sb)

	pt := max(11.0, sm.cap_pt)
	if !can_draw || show_src {
		// Clean monospace code card (with `Diagram` toggle if renderable).
		cpt := max(11.0, sm.cap_pt - 0.5)
		clh := f32(int(cpt * 1.5 + 0.5))
		hdr_h: f32 = 28.0
		body_h := max(clh, f32(len(lines)) * clh)
		box_h := hdr_h + 1.0 + body_h + 14.0
		if dl != nil {
			r := Rect{x, y, w, box_h}
			draw_rect(dl, r, th.surfaces[1], 10.0, th.border, 1.0)
			hbl := y + hdr_h * 0.5 + cpt * 0.35
			draw_text(dl, "mermaid", x + 12.0, hbl, cpt, th.text_muted, .Mono)
			rx := x + w - 8.0
			// Copy button
			clbl := copied || words_is_copied(wi, key, y + 3.0) ? copied_lbl : copy_lbl
			cw := max(44.0, measure_text(clbl, 11.0) + 14.0)
			cbtn := Rect{rx - cw, y + 3.0, cw, 22.0}
			chov := !blocked && rect_contains(cbtn, mx, my)
			if chov do draw_rect(dl, cbtn, th.hover_fill, 5.0)
			draw_text_center(dl, clbl, cbtn, 11.0, chov ? th.text : th.text_muted)
			words_record_copy(wi, cbtn, src_text, key)
			rx = cbtn.x - 4.0
			if can_draw {
				tlbl := "Diagram"
				tw := measure_text(tlbl, 11.0) + 14.0
				tbtn := Rect{rx - tw, y + 3.0, tw, 22.0}
				thov := !blocked && rect_contains(tbtn, mx, my)
				if thov do draw_rect(dl, tbtn, th.hover_fill, 5.0)
				draw_text_center(dl, tlbl, tbtn, 11.0, thov ? th.text : th.text_muted)
				visual_record_toggle_hit(dl, tbtn, key)
			}
			draw_rect(dl, Rect{x + 1, y + hdr_h, w - 2, 1}, th.border)
			cy := y + hdr_h + 8.0
			words_code_rows(dl, Rect{x, cy, w, f32(len(lines)) * clh}, "", lines, cpt, clh, th, mx, my, blocked, nil, nil, key)
			copy_sheen_card(dl, wi, r, 10.0, key, y + 3.0, th) // copy_sheen.odin
		}
		return box_h + 12.0
	}

	// Render native GPU diagram inside one flat elevated surface.
	content_h: f32 = 0
	#partial switch doc.kind {
	case .Flowchart, .State:
		content_h = mm_layout_flow(&doc, x, y + 8.0, w, pt)
	case .Sequence:
		content_h = mm_layout_and_draw_seq(nil, &doc, x, y + 8.0, w, pt, th)
	}
	box_h := max(84.0, content_h + 16.0)
	if dl != nil {
		r := Rect{x, y, w, box_h}
		draw_rect(dl, r, th.surfaces[1], 10.0, th.border, 1.0)
		old := clip_push(dl, r)
		#partial switch doc.kind {
		case .Flowchart, .State:
			mm_draw_flow(dl, &doc, pt, th)
		case .Sequence:
			_ = mm_layout_and_draw_seq(dl, &doc, x, y + 8.0, w, pt, th)
		}
		// Quiet top-right Source & Copy controls on hover.
		if !blocked && rect_contains(r, mx, my) {
			rx := r.x + r.w - 8.0
			clbl := copied || words_is_copied(wi, key, r.y + 6.0) ? copied_lbl : copy_lbl
			cw := max(44.0, measure_text(clbl, 11.0) + 14.0)
			cbtn := Rect{rx - cw, r.y + 6.0, cw, 22.0}
			chov := rect_contains(cbtn, mx, my)
			draw_rect(dl, cbtn, chov ? th.hover_fill : th.surfaces[2], 5.0, th.border, 1.0)
			draw_text_center(dl, clbl, cbtn, 11.0, chov ? th.text : th.text_muted)
			words_record_copy(wi, cbtn, src_text, key)

			tlbl := "Source"
			tw := measure_text(tlbl, 11.0) + 14.0
			tbtn := Rect{cbtn.x - 4.0 - tw, r.y + 6.0, tw, 22.0}
			thov := rect_contains(tbtn, mx, my)
			draw_rect(dl, tbtn, thov ? th.hover_fill : th.surfaces[2], 5.0, th.border, 1.0)
			draw_text_center(dl, tlbl, tbtn, 11.0, thov ? th.text : th.text_muted)
			visual_record_toggle_hit(dl, tbtn, key)
		}
		copy_sheen_card(dl, wi, r, 10.0, key, r.y + 6.0, th) // copy_sheen.odin
		dl.clip = old
	}
	return box_h + 12.0
}
