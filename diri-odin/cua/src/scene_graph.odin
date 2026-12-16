package cua

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// UNIFIED CROSS-MODAL SPATIAL SCENE GRAPH & RELATIONAL QUERY ALGEBRA
//
// Fuses all 4 surface modalities into ONE normalized [0..1] `Scene_Graph`:
//   1. Browser DOM (`tab:` CDP snapshot nodes with normalized bounds)
//   2. Native macOS AX (`win:` AX nodes with normalized bounds)
//   3. Mirrored iPhone OCR + Visual Control Grounding v2 (`mirror:` OCR + CV)
//   4. Reflex ANE + Metal Spatial Nodes (`diri-reflex` visual/graph hits)
//
// Deduplicates overlapping cross-modal boxes via IoU >= 0.55 and evaluates a
// universal relational query algebra (`same_row_as`, `right_of`, `left_of`,
// `below`, `above`, `inside`, `near`, `icon`, plus relational drag landings)
// identically across Browser, Desktop, Canvas, and Device Hub.
// ═════════════════════════════════════════════════════════════════════════════

SCENE_IOU_DEDUP_THRESHOLD :: f32(0.55)

Scene_Modality :: enum u8 {
	Dom        = 0,
	Ax         = 1,
	Ocr        = 2,
	Visual_Cv  = 3,
	Reflex_Ane = 4,
}

scene_modality_str :: proc(m: Scene_Modality) -> string {
	switch m {
	case .Dom:        return "dom"
	case .Ax:         return "ax"
	case .Ocr:        return "ocr"
	case .Visual_Cv:  return "visual_cv"
	case .Reflex_Ane: return "reflex_ane"
	}
	return "unknown"
}

// Higher priority wins box ownership during cross-modal IoU deduplication while
// preserving richer labels / interactive flags from merged lower-priority nodes.
scene_modality_priority :: proc(m: Scene_Modality) -> int {
	switch m {
	case .Dom:        return 5
	case .Ax:         return 4
	case .Ocr:        return 3
	case .Visual_Cv:  return 2
	case .Reflex_Ane: return 1
	}
	return 0
}

Scene_Node :: struct {
	bounds:      Rect,
	center_x:    f32,
	center_y:    f32,
	modality:    Scene_Modality,
	role:        Node_Role,
	label:       string,
	value:       string,
	ref:         string, // formatted "@12" or "@e5" (empty if unreferenced)
	num_ref:     u16,    // desktop/mirror/mock numeric ref
	sref:        string, // browser DOM string ref ("e5")
	interactive: bool,
	confidence:  f32,
	snap_idx:    int,    // source Ui_Snapshot.nodes index, or -1
}

Scene_Graph :: struct {
	surface_id: string,
	kind:       Surface_Kind,
	nodes:      [dynamic]Scene_Node,
}

Spatial_Relation :: enum u8 {
	None = 0,
	Same_Row_As,
	Right_Of,
	Left_Of,
	Below,
	Above,
	Inside,
	Near,
}

spatial_relation_str :: proc(r: Spatial_Relation) -> string {
	switch r {
	case .None:        return ""
	case .Same_Row_As: return "same_row_as"
	case .Right_Of:    return "right_of"
	case .Left_Of:     return "left_of"
	case .Below:       return "below"
	case .Above:       return "above"
	case .Inside:      return "inside"
	case .Near:        return "near"
	}
	return ""
}

parse_spatial_relation :: proc(s: string) -> Spatial_Relation {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "same_row", "same_row_as", "row":     return .Same_Row_As
	case "right_of", "right":                  return .Right_Of
	case "left_of", "left":                    return .Left_Of
	case "below", "under", "beneath":          return .Below
	case "above", "over":                      return .Above
	case "inside", "within", "in":             return .Inside
	case "near", "nearest", "nearest_to":      return .Near
	}
	return .None
}

Scene_Query :: struct {
	role:            string,
	name:            string, // supports | alternatives
	nth:             int,
	spatial:         Spatial_Anchor,
	legacy_anchor:   string,
	legacy_relation: string,
	target_kind:     string,
}

Scene_Match :: struct {
	node:         Scene_Node,
	node_idx:     int,
	distance:     f32,
	score:        f32,
	relation:     string,
	anchor_label: string,
}

Scene_Drag_Landing :: struct {
	x:             f32,
	y:             f32,
	anchor_bounds: Rect,
	anchor_label:  string,
	relation:      string,
	ok:            bool,
}

// ── Spatial Anchor Helpers & JSON Parsing ────────────────────────────────────

spatial_anchor_has_relation :: proc(sa: Spatial_Anchor) -> bool {
	return len(strings.trim_space(sa.same_row_as)) > 0 ||
		len(strings.trim_space(sa.right_of)) > 0 ||
		len(strings.trim_space(sa.left_of)) > 0 ||
		len(strings.trim_space(sa.below)) > 0 ||
		len(strings.trim_space(sa.above)) > 0 ||
		len(strings.trim_space(sa.inside)) > 0 ||
		len(strings.trim_space(sa.near)) > 0
}

spatial_anchor_active :: proc(sa: Spatial_Anchor) -> bool {
	return spatial_anchor_has_relation(sa) || len(strings.trim_space(sa.icon)) > 0
}

drag_dest_anchor_active :: proc(da: Drag_Destination_Anchor) -> bool {
	return len(strings.trim_space(da.to_right_of)) > 0 ||
		len(strings.trim_space(da.to_left_of)) > 0 ||
		len(strings.trim_space(da.to_below)) > 0 ||
		len(strings.trim_space(da.to_above)) > 0 ||
		len(strings.trim_space(da.to_inside)) > 0 ||
		len(strings.trim_space(da.to_near)) > 0
}

parse_spatial_anchor :: proc(obj: json.Object, allocator := context.temp_allocator) -> Spatial_Anchor {
	return Spatial_Anchor{
		same_row_as = strings.clone(strings.trim_space(jstr(obj, "same_row_as", jstr(obj, "same_row"))), allocator),
		right_of    = strings.clone(strings.trim_space(jstr(obj, "right_of")), allocator),
		left_of     = strings.clone(strings.trim_space(jstr(obj, "left_of")), allocator),
		below       = strings.clone(strings.trim_space(jstr(obj, "below")), allocator),
		above       = strings.clone(strings.trim_space(jstr(obj, "above")), allocator),
		inside      = strings.clone(strings.trim_space(jstr(obj, "inside")), allocator),
		near        = strings.clone(strings.trim_space(jstr(obj, "near", jstr(obj, "nearest_to"))), allocator),
		near_radius = max(f32(0), jf32(obj, "near_radius", jf32(obj, "max_radius", 0))),
		icon        = strings.clone(strings.trim_space(jstr(obj, "icon")), allocator),
	}
}

parse_drag_dest_anchor :: proc(obj: json.Object, allocator := context.temp_allocator) -> Drag_Destination_Anchor {
	return Drag_Destination_Anchor{
		to_right_of = strings.clone(strings.trim_space(jstr(obj, "to_right_of")), allocator),
		to_left_of  = strings.clone(strings.trim_space(jstr(obj, "to_left_of")), allocator),
		to_below    = strings.clone(strings.trim_space(jstr(obj, "to_below")), allocator),
		to_above    = strings.clone(strings.trim_space(jstr(obj, "to_above")), allocator),
		to_inside   = strings.clone(strings.trim_space(jstr(obj, "to_inside")), allocator),
		to_near     = strings.clone(strings.trim_space(jstr(obj, "to_near")), allocator),
	}
}

// ── Scene Graph Construction, Multi-Modality Fusion & IoU Deduplication ──────

scene_rect_iou :: proc(a, b: Rect) -> f32 {
	if a.w <= 0 || a.h <= 0 || b.w <= 0 || b.h <= 0 do return 0
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.w, b.x + b.w)
	y1 := min(a.y + a.h, b.y + b.h)
	iw := x1 - x0
	ih := y1 - y0
	if iw <= 0 || ih <= 0 do return 0
	inter := iw * ih
	union_area := a.w * a.h + b.w * b.h - inter
	if union_area <= 1e-9 do return 0
	return inter / union_area
}

scene_graph_init :: proc(g: ^Scene_Graph, surface_id: string, kind: Surface_Kind, cap_hint := 64, allocator := context.temp_allocator) {
	g^ = Scene_Graph{
		surface_id = surface_id,
		kind       = kind,
		nodes      = make([dynamic]Scene_Node, 0, max(cap_hint, 8), allocator),
	}
}

scene_graph_destroy :: proc(g: ^Scene_Graph) {
	if g == nil do return
	delete(g.nodes)
	g^ = {}
}

scene_classify_snapshot_modality :: proc(snap_kind: Surface_Kind, n: Ui_Node) -> Scene_Modality {
	if snap_kind == .Browser_Tab do return .Dom
	if .Ocr_Derived in n.flags {
		if mirror_is_synthetic_control_label(n.label) || (snap_kind == .Iphone_Mirror && n.role == .Text_Field) {
			return .Visual_Cv
		}
		return .Ocr
	}
	return .Ax
}

// Adds a normalized `Scene_Node` into `g`, deduplicating overlapping cross-modal
// (or identically-labeled) boxes when `IoU >= dedup_iou` (default 0.55).
scene_graph_add_node :: proc(
	g: ^Scene_Graph,
	raw_node: Scene_Node,
	dedup_iou: f32 = SCENE_IOU_DEDUP_THRESHOLD,
) -> (idx: int, deduped: bool) {
	node := raw_node
	if node.bounds.w > 0 || node.bounds.h > 0 {
		node.center_x, node.center_y = rect_center(node.bounds)
	}
	if node.confidence <= 0 do node.confidence = 1.0
	if len(node.ref) == 0 {
		if len(node.sref) > 0 {
			node.ref = strings.has_prefix(node.sref, "@") ? node.sref : fmt.aprintf("@%s", node.sref, allocator = g.nodes.allocator)
		} else if node.num_ref > 0 {
			node.ref = fmt.aprintf("@%d", node.num_ref, allocator = g.nodes.allocator)
		}
	}

	if dedup_iou > 0 && node.bounds.w > 0 && node.bounds.h > 0 {
		best_i := -1
		best_iou: f32 = dedup_iou
		for existing, i in g.nodes {
			if existing.bounds.w <= 0 || existing.bounds.h <= 0 do continue
			iou := scene_rect_iou(existing.bounds, node.bounds)
			if iou < best_iou do continue
			// Cross-modal overlap always deduplicates; same-modality deduplicates when labels match
			// or one side is unlabeled.
			same_mod := existing.modality == node.modality
			if same_mod {
				el := strings.trim_space(existing.label)
				nl := strings.trim_space(node.label)
				if len(el) > 0 && len(nl) > 0 && !strings.equal_fold(el, nl) {
					continue
				}
			}
			best_iou = iou
			best_i = i
		}
		if best_i >= 0 {
			ex := &g.nodes[best_i]
			p_old := scene_modality_priority(ex.modality)
			p_new := scene_modality_priority(node.modality)
			if p_new > p_old {
				if len(strings.trim_space(node.label)) == 0 && len(ex.label) > 0 {
					node.label = ex.label
				}
				if len(strings.trim_space(node.value)) == 0 && len(ex.value) > 0 {
					node.value = ex.value
				}
				if ex.interactive do node.interactive = true
				ex^ = node
			} else {
				if len(strings.trim_space(ex.label)) == 0 && len(strings.trim_space(node.label)) > 0 {
					ex.label = node.label
				}
				if len(strings.trim_space(ex.value)) == 0 && len(strings.trim_space(node.value)) > 0 {
					ex.value = node.value
				}
				if node.interactive do ex.interactive = true
				if len(ex.ref) == 0 && len(node.ref) > 0 {
					ex.ref = node.ref
					ex.num_ref = node.num_ref
					ex.sref = node.sref
				}
			}
			return best_i, true
		}
	}

	append(&g.nodes, node)
	return len(g.nodes) - 1, false
}

// Builds a unified `Scene_Graph` from any `Ui_Snapshot` (AX, Mirror OCR + Visual CV,
// Simulator OCR, Browser CDP snapshot, or Mock surface).
scene_graph_from_snapshot :: proc(snap: ^Ui_Snapshot, allocator := context.temp_allocator) -> Scene_Graph {
	g: Scene_Graph
	if snap == nil {
		scene_graph_init(&g, "", .Mock_Surface, 8, allocator)
		return g
	}
	scene_graph_init(&g, snap.surface_id, snap.kind, len(snap.nodes) + 8, allocator)
	for n, idx in snap.nodes {
		mod := scene_classify_snapshot_modality(snap.kind, n)
		cx, cy := rect_center(n.bounds)
		ref_str := ""
		sref_str := ""
		if snap.kind == .Browser_Tab && n.ref > 0 {
			sref_str = fmt.aprintf("e%d", n.ref, allocator = allocator)
			ref_str = fmt.aprintf("@e%d", n.ref, allocator = allocator)
		} else if n.ref > 0 {
			ref_str = fmt.aprintf("@%d", n.ref, allocator = allocator)
		}
		sn := Scene_Node{
			bounds      = n.bounds,
			center_x    = cx,
			center_y    = cy,
			modality    = mod,
			role        = n.role,
			label       = n.label,
			value       = n.value,
			ref         = ref_str,
			num_ref     = n.ref,
			sref        = sref_str,
			interactive = node_is_interactive(n),
			confidence  = 1.0,
			snap_idx    = idx,
		}
		_, _ = scene_graph_add_node(&g, sn)
	}
	return g
}

// Parses compact normalized DOM nodes JSON extracted from a Browser CDP tab (`tab:`)
// into `.Dom` `Scene_Node`s.
scene_graph_from_dom_nodes_json :: proc(
	surface_id: string,
	raw_json: string,
	allocator := context.temp_allocator,
) -> (g: Scene_Graph, ok: bool) {
	scene_graph_init(&g, surface_id, .Browser_Tab, 64, allocator)
	trimmed := strings.trim_space(raw_json)
	if len(trimmed) == 0 do return g, false
	val, perr := json.parse(transmute([]u8)trimmed, allocator = context.temp_allocator)
	if perr != .None do return g, false
	arr, is_arr := val.(json.Array)
	if !is_arr do return g, false

	for item in arr {
		obj, ook := item.(json.Object)
		if !ook do continue
		x := jf32(obj, "x", 0)
		y := jf32(obj, "y", 0)
		w := jf32(obj, "w", 0)
		h := jf32(obj, "h", 0)
		if w <= 0.0005 || h <= 0.0005 do continue
		role_s := jstr(obj, "role", "el")
		role, has_r := parse_role_filter(role_s)
		if !has_r {
			role = jbool(obj, "i", false) ? .Button : .Static_Text
		}
		sref := strings.trim_prefix(strings.trim_space(jstr(obj, "ref")), "@")
		lbl := strings.clone(strings.trim_space(jstr(obj, "label")), allocator)
		val_s := strings.clone(strings.trim_space(jstr(obj, "value")), allocator)
		sref_cl := len(sref) > 0 ? strings.clone(sref, allocator) : ""
		ref_cl := len(sref) > 0 ? fmt.aprintf("@%s", sref, allocator = allocator) : ""
		sn := Scene_Node{
			bounds      = Rect{x = x, y = y, w = w, h = h},
			modality    = .Dom,
			role        = role,
			label       = lbl,
			value       = val_s,
			ref         = ref_cl,
			sref        = sref_cl,
			interactive = jbool(obj, "i", false),
			confidence  = 1.0,
			snap_idx    = -1,
		}
		_, _ = scene_graph_add_node(&g, sn)
	}
	return g, true
}

// Merges `reflex_sidecar_ane_locate_batch` visual detections into `g` as `.Reflex_Ane`
// nodes while deduplicating against existing OCR/AX/DOM/CV boxes via IoU >= 0.55.
scene_graph_merge_reflex_hits :: proc(
	g: ^Scene_Graph,
	hits: []Reflex_Batch_Hit,
	default_w: f32 = 0.045,
	default_h: f32 = 0.040,
	allocator := context.temp_allocator,
) -> (added: int, deduped: int) {
	if g == nil do return 0, 0
	for h in hits {
		if h.x < 0 || h.x > 1 || h.y < 0 || h.y > 1 do continue
		bw := max(default_w, f32(0.015))
		bh := max(default_h, f32(0.015))
		bx := clamp(h.x - bw * 0.5, f32(0), f32(1) - bw)
		by := clamp(h.y - bh * 0.5, f32(0), f32(1) - bh)
		sn := Scene_Node{
			bounds      = Rect{x = bx, y = by, w = bw, h = bh},
			center_x    = h.x,
			center_y    = h.y,
			modality    = .Reflex_Ane,
			role        = .Button,
			label       = strings.clone(strings.trim_space(h.prompt), allocator),
			interactive = true,
			confidence  = h.confidence > 0 ? h.confidence : 0.85,
			snap_idx    = -1,
		}
		_, was_dup := scene_graph_add_node(g, sn)
		if was_dup {
			deduped += 1
		} else {
			added += 1
		}
	}
	return added, deduped
}

// Merges a single `reflex_sidecar_locate_box` / `reflex_sidecar_graph_query` detection
// into `g` as a `.Reflex_Ane` node with IoU >= 0.55 deduplication.
scene_graph_merge_reflex_box :: proc(
	g: ^Scene_Graph,
	label: string,
	x, y: f32,
	box: Rect,
	role: Node_Role = .Button,
	confidence: f32 = 0.90,
	allocator := context.temp_allocator,
) -> (idx: int, deduped: bool) {
	if g == nil || x < 0 || x > 1 || y < 0 || y > 1 do return -1, false
	b := box
	if b.w <= 0.001 || b.h <= 0.001 {
		bw :: f32(0.045)
		bh :: f32(0.040)
		b = Rect{
			x = clamp(x - bw * 0.5, f32(0), f32(1) - bw),
			y = clamp(y - bh * 0.5, f32(0), f32(1) - bh),
			w = bw,
			h = bh,
		}
	}
	sn := Scene_Node{
		bounds      = b,
		center_x    = x,
		center_y    = y,
		modality    = .Reflex_Ane,
		role        = role,
		label       = strings.clone(strings.trim_space(label), allocator),
		interactive = true,
		confidence  = confidence > 0 ? confidence : 0.90,
		snap_idx    = -1,
	}
	return scene_graph_add_node(g, sn)
}

// ── Semantic Text & Icon Matching ────────────────────────────────────────────

@(private = "file")
ICON_ALIAS_GROUPS :: [?][]string{
	{"trash", "delete", "bin", "remove", "discard", "garbage"},
	{"gear", "settings", "cog", "preferences", "config"},
	{"close", "dismiss", "close modal", "cancel", "x icon"},
	{"send", "paper plane", "submit", "send message", "send arrow"},
	{"search", "magnifying glass", "find", "lookup"},
	{"plus", "add", "new", "create"},
	{"back", "chevron left", "arrow left", "top-left icon", "previous"},
	{"more", "ellipsis", "dots", "overflow", "menu", "top-right icon", "options"},
	{"edit", "pencil", "compose", "composer", "write"},
	{"share", "export", "forward"},
	{"heart", "like", "favorite", "love"},
	{"star", "bookmark", "save"},
	{"check", "checkmark", "done", "confirm"},
	{"copy", "duplicate", "clipboard"},
	{"refresh", "reload", "sync"},
	{"filter", "funnel", "sort"},
	{"home", "house"},
	{"profile", "user", "account", "avatar"},
	{"message", "chat", "dm", "comment", "envelope", "mail"},
}

@(private = "file")
scene_text_match_single :: proc(node: Scene_Node, needle: string) -> (matched: bool, strength: f32) {
	want := strings.to_lower(strings.trim_space(needle), context.temp_allocator)
	if len(want) == 0 do return true, 0
	nl := strings.to_lower(strings.trim_space(node.label), context.temp_allocator)
	nv := strings.to_lower(strings.trim_space(node.value), context.temp_allocator)

	if nl == want || nv == want do return true, 1.0
	if len(nl) > 0 && strings.contains(nl, want) do return true, 0.72
	if len(nv) > 0 && strings.contains(nv, want) do return true, 0.65

	// Boundary-aware Vision OCR confusable-glyph matching for `.Ocr` nodes.
	if node.modality == .Ocr && len(want) >= 3 {
		if lm, le := ocr_confusable_matches(node.label, needle); lm {
			return true, le ? 0.85 : 0.62
		}
		if vm, ve := ocr_confusable_matches(node.value, needle); vm {
			return true, ve ? 0.80 : 0.58
		}
	}

	// Multi-token overlap fallback (>= 50% exact/OCR-folded token match; requires >= 2 query tokens
	// so single-word button queries like "Seguir" or "Charlotte" never false-match "seguidores" or "Charaabi").
	if len(want) >= 3 && len(nl) >= 2 {
		want_toks := strings.fields(want, context.temp_allocator)
		cand_toks := strings.fields(nl, context.temp_allocator)
		if len(want_toks) >= 2 && len(cand_toks) > 0 {
			hits := 0
			for wt in want_toks {
				if len(wt) < 2 do continue
				for ct in cand_toks {
					if ct == wt {
						hits += 1
						break
					}
					if node.modality == .Ocr && len(wt) >= 3 {
						if om, _ := ocr_confusable_matches(ct, wt); om {
							hits += 1
							break
						}
					}
				}
			}
			sc := f32(hits) / f32(len(want_toks))
			if sc >= 0.5 do return true, 0.40 * sc
		}
	}
	return false, 0
}

// Matches `query` (supports `|` OR-alternatives) against a `Scene_Node`'s label/value.
// Checks the full literal query first so UI labels containing `|` (e.g. "Charlotte | UGC creator")
// match themselves directly before falling back to OR-alternative splitting.
scene_node_matches_text :: proc(node: Scene_Node, query: string) -> (matched: bool, strength: f32) {
	q := strings.trim_space(query)
	if len(q) == 0 do return true, 0
	if strings.index_byte(q, '|') < 0 {
		return scene_text_match_single(node, q)
	}
	if ok_lit, s_lit := scene_text_match_single(node, q); ok_lit && s_lit >= 0.70 {
		return true, s_lit
	}
	best_s: f32 = 0
	hit := false
	for alt in strings.split(q, "|", context.temp_allocator) {
		a := strings.trim_space(alt)
		if len(a) == 0 do continue
		if ok, s := scene_text_match_single(node, a); ok {
			hit = true
			if s > best_s do best_s = s
		}
	}
	return hit, best_s
}

// Matches semantic/visual icon queries (`"trash"`, `"Send"`, `"top-right icon"`, `"gear"`,
// or `|` alternatives) across Visual Grounding v2 nodes, AX icon buttons, DOM aria-labels,
// and Reflex ANE nodes.
scene_node_matches_icon :: proc(node: Scene_Node, icon_query: string) -> (matched: bool, bonus: f32) {
	q := strings.trim_space(icon_query)
	if len(q) == 0 do return true, 0

	mod_boost: f32 = 0
	if node.modality == .Visual_Cv || node.modality == .Reflex_Ane {
		mod_boost = 0.25
	} else if node.role == .Button || node.role == .Image || node.role == .Link || node.role == .Tab {
		mod_boost = 0.15
	}

	// Direct text match (handles exact Visual CV labels like "Send", "top-right icon", "tab-bar icon 3").
	if ok, s := scene_node_matches_text(node, q); ok {
		return true, s + mod_boost
	}

	// Semantic icon alias group matching (e.g. icon:"trash" matches aria-label="Delete").
	nl := strings.to_lower(strings.trim_space(node.label), context.temp_allocator)
	if len(nl) == 0 do return false, 0

	for alt in strings.split(q, "|", context.temp_allocator) {
		a := strings.to_lower(strings.trim_space(alt), context.temp_allocator)
		if len(a) == 0 do continue
		for group in ICON_ALIAS_GROUPS {
			query_in_group := false
			for alias in group {
				if a == alias || strings.contains(a, alias) {
					query_in_group = true
					break
				}
			}
			if !query_in_group do continue
			for alias in group {
				if nl == alias || strings.contains(nl, alias) {
					return true, 0.78 + mod_boost
				}
			}
		}
	}
	return false, 0
}

// ── Spatial Relational Predicates ────────────────────────────────────────────

scene_center_distance :: proc(a, b: Scene_Node) -> f32 {
	dx := a.center_x - b.center_x
	dy := a.center_y - b.center_y
	return math.sqrt(dx * dx + dy * dy)
}

@(private = "file")
scene_pred_same_row_ex :: proc(cand, anchor: Scene_Node) -> (ok: bool, cost: f32, card_band: bool) {
	y_delta := abs(cand.center_y - anchor.center_y)
	max_h := max(cand.bounds.h, anchor.bounds.h)
	min_h := min(cand.bounds.h, anchor.bounds.h)
	tol := max(max_h * 0.65, f32(0.012))

	v_overlap := min(cand.bounds.y + cand.bounds.h, anchor.bounds.y + anchor.bounds.h) - max(cand.bounds.y, anchor.bounds.y)
	has_sig_overlap := min_h > 0 && v_overlap >= min_h * 0.35 && y_delta <= max(max_h * 0.85, f32(0.018))

	if y_delta <= tol || has_sig_overlap {
		return true, y_delta * 2.5 + abs(cand.center_x - anchor.center_x) * 0.35, false
	}

	// Multi-line card-row association (e.g. 2-to-3-line TikTok/Slack/iOS user cards where the
	// handle sits on line 1 while the action button like "Seguir" is vertically centered in the card).
	// Requires horizontal separation so stacked text lines in the same column are never conflated.
	cand_left := cand.bounds.w > 0.0001 ? cand.bounds.x : cand.center_x
	cand_right := cand.bounds.w > 0.0001 ? (cand.bounds.x + cand.bounds.w) : cand.center_x
	anc_left := anchor.bounds.w > 0.0001 ? anchor.bounds.x : anchor.center_x
	anc_right := anchor.bounds.w > 0.0001 ? (anchor.bounds.x + anchor.bounds.w) : anchor.center_x
	horizontally_disjoint := (cand_right <= anc_left + 0.01) || (anc_right <= cand_left + 0.01)
	card_tol := max(max_h * 2.6, f32(0.036))
	if horizontally_disjoint && y_delta <= card_tol {
		return true, 0.05 + y_delta * 4.5 + abs(cand.center_x - anchor.center_x) * 0.25, true
	}
	return false, 0, false
}

scene_pred_same_row :: proc(cand, anchor: Scene_Node) -> (ok: bool, cost: f32) {
	ok_r, c_r, _ := scene_pred_same_row_ex(cand, anchor)
	return ok_r, c_r
}

scene_pred_right_of :: proc(cand, anchor: Scene_Node) -> (ok: bool, cost: f32) {
	anchor_mid_x := anchor.bounds.x + anchor.bounds.w * 0.5
	cand_left := cand.bounds.w > 0.0001 ? cand.bounds.x : cand.center_x
	if cand_left < anchor_mid_x - 0.001 || cand.center_x <= anchor.center_x do return false, 0
	same, _, is_card := scene_pred_same_row_ex(cand, anchor)
	if !same do return false, 0

	edge_gap := max(f32(0), cand_left - (anchor.bounds.x + anchor.bounds.w))
	dy := abs(cand.center_y - anchor.center_y)
	return true, (is_card ? f32(0.05) : f32(0)) + edge_gap + (cand.center_x - anchor.center_x) * 0.15 + dy * 1.5
}

scene_pred_left_of :: proc(cand, anchor: Scene_Node) -> (ok: bool, cost: f32) {
	anchor_mid_x := anchor.bounds.x + anchor.bounds.w * 0.5
	cand_right := cand.bounds.w > 0.0001 ? (cand.bounds.x + cand.bounds.w) : cand.center_x
	if cand_right > anchor_mid_x + 0.001 || cand.center_x >= anchor.center_x do return false, 0
	same, _, is_card := scene_pred_same_row_ex(cand, anchor)
	if !same do return false, 0

	edge_gap := max(f32(0), anchor.bounds.x - cand_right)
	dy := abs(cand.center_y - anchor.center_y)
	return true, (is_card ? f32(0.05) : f32(0)) + edge_gap + (anchor.center_x - cand.center_x) * 0.15 + dy * 1.5
}

@(private = "file")
scene_horiz_column_aligned :: proc(cand, anchor: Scene_Node) -> bool {
	h_overlap := min(cand.bounds.x + cand.bounds.w, anchor.bounds.x + anchor.bounds.w) - max(cand.bounds.x, anchor.bounds.x)
	if h_overlap > 0 do return true
	max_w := max(cand.bounds.w, anchor.bounds.w)
	x_delta := abs(cand.center_x - anchor.center_x)
	if x_delta <= max(max_w * 0.65, f32(0.05)) do return true
	return h_overlap >= -max(max_w * 0.25, f32(0.025))
}

scene_pred_below :: proc(cand, anchor: Scene_Node) -> (ok: bool, cost: f32) {
	anchor_mid_y := anchor.bounds.y + anchor.bounds.h * 0.5
	cand_top := cand.bounds.h > 0.0001 ? cand.bounds.y : cand.center_y
	if cand_top < anchor_mid_y - 0.001 || cand.center_y <= anchor.center_y do return false, 0
	if !scene_horiz_column_aligned(cand, anchor) do return false, 0

	edge_gap := max(f32(0), cand_top - (anchor.bounds.y + anchor.bounds.h))
	dx := abs(cand.center_x - anchor.center_x)
	return true, edge_gap + (cand.center_y - anchor.center_y) * 0.15 + dx * 0.35
}

scene_pred_above :: proc(cand, anchor: Scene_Node) -> (ok: bool, cost: f32) {
	anchor_mid_y := anchor.bounds.y + anchor.bounds.h * 0.5
	cand_bottom := cand.bounds.h > 0.0001 ? (cand.bounds.y + cand.bounds.h) : cand.center_y
	if cand_bottom > anchor_mid_y + 0.001 || cand.center_y >= anchor.center_y do return false, 0
	if !scene_horiz_column_aligned(cand, anchor) do return false, 0

	edge_gap := max(f32(0), anchor.bounds.y - cand_bottom)
	dx := abs(cand.center_x - anchor.center_x)
	return true, edge_gap + (anchor.center_y - cand.center_y) * 0.15 + dx * 0.35
}

scene_pred_inside :: proc(cand, anchor: Scene_Node) -> (ok: bool, cost: f32) {
	if anchor.bounds.w <= 0 || anchor.bounds.h <= 0 do return false, 0
	if cand.center_x <= anchor.bounds.x || cand.center_x >= anchor.bounds.x + anchor.bounds.w do return false, 0
	if cand.center_y <= anchor.bounds.y || cand.center_y >= anchor.bounds.y + anchor.bounds.h do return false, 0

	contain: f32 = 1.0
	if cand.bounds.w > 0 && cand.bounds.h > 0 {
		x0 := max(cand.bounds.x, anchor.bounds.x)
		y0 := max(cand.bounds.y, anchor.bounds.y)
		x1 := min(cand.bounds.x + cand.bounds.w, anchor.bounds.x + anchor.bounds.w)
		y1 := min(cand.bounds.y + cand.bounds.h, anchor.bounds.y + anchor.bounds.h)
		if x1 <= x0 || y1 <= y0 do return false, 0
		inter := (x1 - x0) * (y1 - y0)
		cand_area := cand.bounds.w * cand.bounds.h
		anchor_area := anchor.bounds.w * anchor.bounds.h
		contain = inter / max(cand_area, f32(1e-9))
		if contain < 0.25 || cand_area > anchor_area * 1.15 do return false, 0
	}
	dist := scene_center_distance(cand, anchor)
	return true, dist * 0.5 + (1.0 - contain) * 0.5
}

scene_pred_near :: proc(cand, anchor: Scene_Node, max_radius: f32 = 0) -> (ok: bool, cost: f32) {
	dist := scene_center_distance(cand, anchor)
	if max_radius > 0 && dist > max_radius do return false, 0
	return true, dist
}

scene_eval_predicate :: proc(rel: Spatial_Relation, cand, anchor: Scene_Node, max_radius: f32 = 0) -> (ok: bool, cost: f32) {
	switch rel {
	case .Same_Row_As: return scene_pred_same_row(cand, anchor)
	case .Right_Of:    return scene_pred_right_of(cand, anchor)
	case .Left_Of:     return scene_pred_left_of(cand, anchor)
	case .Below:       return scene_pred_below(cand, anchor)
	case .Above:       return scene_pred_above(cand, anchor)
	case .Inside:      return scene_pred_inside(cand, anchor)
	case .Near:        return scene_pred_near(cand, anchor, max_radius)
	case .None:        return true, 0
	}
	return false, 0
}

// ── Universal Relational Query Algebra Evaluator ─────────────────────────────

@(private = "file")
Scene_Constraint :: struct {
	rel:         Spatial_Relation,
	anchor_text: string,
	anchors:     []int,
}

@(private = "file")
scene_find_anchor_indices :: proc(g: ^Scene_Graph, query: string, allocator := context.temp_allocator) -> []int {
	exact := make([dynamic]int, 0, 4, allocator)
	partial := make([dynamic]int, 0, 4, allocator)
	for n, idx in g.nodes {
		if ok, s := scene_node_matches_text(n, query); ok {
			if s >= 0.84 {
				append(&exact, idx)
			} else {
				append(&partial, idx)
			}
		}
	}
	if len(exact) > 0 do return exact[:]
	return partial[:]
}

@(private = "file")
scene_normalize_query :: proc(raw_q: Scene_Query) -> Scene_Query {
	q := raw_q
	if len(strings.trim_space(q.legacy_anchor)) > 0 {
		rel := parse_spatial_relation(q.legacy_relation)
		if rel == .None do rel = .Right_Of
		switch rel {
		case .Same_Row_As: if len(q.spatial.same_row_as) == 0 do q.spatial.same_row_as = q.legacy_anchor
		case .Right_Of:    if len(q.spatial.right_of) == 0 do q.spatial.right_of = q.legacy_anchor
		case .Left_Of:     if len(q.spatial.left_of) == 0 do q.spatial.left_of = q.legacy_anchor
		case .Below:       if len(q.spatial.below) == 0 do q.spatial.below = q.legacy_anchor
		case .Above:       if len(q.spatial.above) == 0 do q.spatial.above = q.legacy_anchor
		case .Inside:      if len(q.spatial.inside) == 0 do q.spatial.inside = q.legacy_anchor
		case .Near:        if len(q.spatial.near) == 0 do q.spatial.near = q.legacy_anchor
		case .None:
		}
	}
	if len(q.role) == 0 && len(q.target_kind) > 0 {
		tk := strings.to_lower(strings.trim_space(q.target_kind), context.temp_allocator)
		if tk != "any" && tk != "control" && tk != "icon" {
			if _, ok := parse_role_filter(tk); ok {
				q.role = tk
			}
		}
	}
	return q
}

@(private = "file")
scene_node_matches_role :: proc(node: Scene_Node, want_role: Node_Role) -> bool {
	if node.role == want_role do return true
	// On OCR/Visual_Cv/Reflex_Ane surfaces, unlabeled text-fields ("Composer") or buttons
	// may be synthesized with generic/button roles; accept matching visual controls cleanly.
	if want_role == .Text_Field && strings.equal_fold(strings.trim_space(node.label), "Composer") {
		return true
	}
	if want_role == .Button && (node.modality == .Visual_Cv || node.modality == .Reflex_Ane) && node.interactive {
		return true
	}
	return false
}

// Evaluates a composable relational `Scene_Query` over `g` and returns up to `max_results`
// ranked matches (highest score / closest distance first).
scene_graph_query_all :: proc(
	g: ^Scene_Graph,
	raw_q: Scene_Query,
	max_results := 8,
	allocator := context.temp_allocator,
) -> []Scene_Match {
	if g == nil || len(g.nodes) == 0 do return nil
	q := scene_normalize_query(raw_q)

	constraints := make([dynamic]Scene_Constraint, 0, 7, context.temp_allocator)
	add_constraint :: proc(list: ^[dynamic]Scene_Constraint, g: ^Scene_Graph, rel: Spatial_Relation, txt: string) -> bool {
		t := strings.trim_space(txt)
		if len(t) == 0 do return true
		anchors := scene_find_anchor_indices(g, t, context.temp_allocator)
		if len(anchors) == 0 do return false
		append(list, Scene_Constraint{rel = rel, anchor_text = t, anchors = anchors})
		return true
	}

	if !add_constraint(&constraints, g, .Same_Row_As, q.spatial.same_row_as) do return nil
	if !add_constraint(&constraints, g, .Right_Of,    q.spatial.right_of)    do return nil
	if !add_constraint(&constraints, g, .Left_Of,     q.spatial.left_of)     do return nil
	if !add_constraint(&constraints, g, .Below,       q.spatial.below)       do return nil
	if !add_constraint(&constraints, g, .Above,       q.spatial.above)       do return nil
	if !add_constraint(&constraints, g, .Inside,      q.spatial.inside)      do return nil
	if !add_constraint(&constraints, g, .Near,        q.spatial.near)        do return nil

	want_role, has_role := parse_role_filter(q.role)
	want_name := strings.trim_space(q.name)
	want_icon := strings.trim_space(q.spatial.icon)
	want_icon_kind := strings.equal_fold(strings.trim_space(q.target_kind), "icon")
	pure_relational := !has_role && len(want_name) == 0 && len(want_icon) == 0

	if pure_relational && len(constraints) == 0 do return nil

	matches := make([dynamic]Scene_Match, 0, 16, allocator)
	match_used_card := make([dynamic]bool, 0, 16, context.temp_allocator)
	has_interactive_match := false
	has_strict_row_match := false
	has_card_row_match := false

	for cand, ci in g.nodes {
		if has_role && !scene_node_matches_role(cand, want_role) do continue

		text_s: f32 = 0
		if len(want_name) > 0 {
			ok_t, ts := scene_node_matches_text(cand, want_name)
			if !ok_t do continue
			text_s = ts
		}

		icon_s: f32 = 0
		if len(want_icon) > 0 {
			ok_i, is := scene_node_matches_icon(cand, want_icon)
			if !ok_i do continue
			icon_s = is
		}

		total_cost: f32 = 0
		primary_dist: f32 = 0
		primary_rel := len(want_icon) > 0 ? "icon" : ""
		primary_anchor := ""
		all_ok := true
		used_card := false

		for c, cidx in constraints {
			best_c_cost: f32 = 1e9
			best_a_idx := -1
			best_a_card := false
			for ai in c.anchors {
				if ai == ci do continue
				ok_p, pcost := scene_eval_predicate(c.rel, cand, g.nodes[ai], q.spatial.near_radius)
				if ok_p && pcost < best_c_cost {
					best_c_cost = pcost
					best_a_idx = ai
					if c.rel == .Same_Row_As || c.rel == .Right_Of || c.rel == .Left_Of {
						_, _, cb := scene_pred_same_row_ex(cand, g.nodes[ai])
						best_a_card = cb
					} else {
						best_a_card = false
					}
				}
			}
			if best_a_idx < 0 {
				all_ok = false
				break
			}
			if best_a_card do used_card = true
			total_cost += best_c_cost
			if cidx == 0 {
				primary_dist = scene_center_distance(cand, g.nodes[best_a_idx])
				primary_rel = spatial_relation_str(c.rel)
				primary_anchor = len(g.nodes[best_a_idx].label) > 0 ? g.nodes[best_a_idx].label : c.anchor_text
			}
		}
		if !all_ok do continue

		if cand.interactive do has_interactive_match = true
		if used_card {
			has_card_row_match = true
		} else {
			has_strict_row_match = true
		}

		prox_score := f32(1.0) / (f32(1.0) + total_cost * 3.0)
		bonus: f32 = text_s * 0.12 + icon_s * 0.10
		if cand.interactive do bonus += 0.04
		if want_icon_kind && (cand.modality == .Visual_Cv || cand.modality == .Reflex_Ane || cand.role == .Button || cand.role == .Image) {
			bonus += 0.08
		}
		bonus += f32(scene_modality_priority(cand.modality)) * 0.004
		final_score := clamp(prox_score * 0.80 + bonus, f32(0), f32(1.0))

		append(&matches, Scene_Match{
			node         = cand,
			node_idx     = ci,
			distance     = primary_dist,
			score        = final_score,
			relation     = primary_rel,
			anchor_label = primary_anchor,
		})
		append(&match_used_card, used_card)
	}

	if len(matches) == 0 do return nil

	// If at least one candidate satisfies strict single-line row alignment, drop card-band
	// matches so dense single-line tables never bleed into adjacent rows.
	if has_strict_row_match && has_card_row_match {
		strict_only := make([dynamic]Scene_Match, 0, len(matches), allocator)
		for m, idx in matches {
			if !match_used_card[idx] do append(&strict_only, m)
		}
		matches = strict_only
	}

	// For pure relational queries (no role/name/icon specified), filter to interactive
	// targets when at least one interactive element satisfies the spatial relation.
	if pure_relational && has_interactive_match {
		filtered := make([dynamic]Scene_Match, 0, len(matches), allocator)
		for m in matches {
			if m.node.interactive do append(&filtered, m)
		}
		matches = filtered
	}

	slice.sort_by(matches[:], proc(a, b: Scene_Match) -> bool {
		if abs(a.score - b.score) > 1e-5 do return a.score > b.score
		if abs(a.distance - b.distance) > 1e-5 do return a.distance < b.distance
		return a.node_idx < b.node_idx
	})

	lim := max_results > 0 ? min(max_results, len(matches)) : len(matches)
	return matches[:lim]
}

scene_graph_query :: proc(g: ^Scene_Graph, q: Scene_Query) -> (match: Scene_Match, ok: bool) {
	nth := max(0, q.nth)
	all := scene_graph_query_all(g, q, nth + 1, context.temp_allocator)
	if nth < len(all) {
		return all[nth], true
	}
	return {}, false
}

// Computes an anchor-scoped ROI strip for 6ms Reflex ANE icon/graph fallback so a query like
// `{"icon":"trash","same_row_as":"Draft #3"}` searches strictly inside the anchor's row/band.
scene_query_reflex_roi :: proc(g: ^Scene_Graph, q: Scene_Query, base_x, base_y, base_w, base_h: f32) -> (rx, ry, rw, rh: f32) {
	rx, ry, rw, rh = base_x, base_y, base_w, base_h
	nq := scene_normalize_query(q)
	if len(nq.spatial.same_row_as) > 0 {
		if anchors := scene_find_anchor_indices(g, nq.spatial.same_row_as, context.temp_allocator); len(anchors) > 0 {
			a := g.nodes[anchors[0]]
			pad := max(a.bounds.h * 0.75, f32(0.025))
			y0 := max(base_y, a.bounds.y - pad)
			y1 := min(base_y + base_h, a.bounds.y + a.bounds.h + pad)
			if y1 > y0 + 0.01 do return base_x, y0, base_w, y1 - y0
		}
	}
	if len(nq.spatial.right_of) > 0 {
		if anchors := scene_find_anchor_indices(g, nq.spatial.right_of, context.temp_allocator); len(anchors) > 0 {
			a := g.nodes[anchors[0]]
			pad := max(a.bounds.h * 0.75, f32(0.025))
			x0 := max(base_x, a.center_x)
			y0 := max(base_y, a.bounds.y - pad)
			y1 := min(base_y + base_h, a.bounds.y + a.bounds.h + pad)
			if base_x + base_w > x0 + 0.02 && y1 > y0 + 0.01 {
				return x0, y0, (base_x + base_w) - x0, y1 - y0
			}
		}
	}
	if len(nq.spatial.left_of) > 0 {
		if anchors := scene_find_anchor_indices(g, nq.spatial.left_of, context.temp_allocator); len(anchors) > 0 {
			a := g.nodes[anchors[0]]
			pad := max(a.bounds.h * 0.75, f32(0.025))
			x1 := min(base_x + base_w, a.center_x)
			y0 := max(base_y, a.bounds.y - pad)
			y1 := min(base_y + base_h, a.bounds.y + a.bounds.h + pad)
			if x1 > base_x + 0.02 && y1 > y0 + 0.01 {
				return base_x, y0, x1 - base_x, y1 - y0
			}
		}
	}
	if len(nq.spatial.inside) > 0 {
		if anchors := scene_find_anchor_indices(g, nq.spatial.inside, context.temp_allocator); len(anchors) > 0 {
			a := g.nodes[anchors[0]]
			if a.bounds.w > 0.02 && a.bounds.h > 0.02 {
				return a.bounds.x, a.bounds.y, a.bounds.w, a.bounds.h
			}
		}
	}
	return rx, ry, rw, rh
}

// Optional live Reflex ANE + Metal enrichment when `diri-reflex` daemon is listening:
// merges `reflex_sidecar_graph_query` and/or `reflex_sidecar_ane_locate_batch` / `locate_box`
// detections cleanly into `g` (deduplicated via IoU >= 0.55). Instant no-op when Reflex is off.
scene_graph_enrich_from_reflex :: proc(
	g: ^Scene_Graph,
	info: Surface_Info,
	raw_q: Scene_Query,
	allocator := context.temp_allocator,
) {
	if g == nil || info.window_id == 0 do return
	if info.kind != .Desktop_Window && info.kind != .Iphone_Mirror do return
	if !reflex_sidecar_daemon_listening() do return

	q := scene_normalize_query(raw_q)
	bx, by, bw, bh: f32 = 0, 0, 1, 1
	if info.kind == .Iphone_Mirror {
		bx, by, bw, bh, _ = iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
	}

	// 1. Icon / visual label fallback via 6ms ANE locate (batch for `|` alternatives, box for single).
	if len(strings.trim_space(q.spatial.icon)) > 0 {
		rx, ry, rw, rh := scene_query_reflex_roi(g, q, bx, by, bw, bh)
		alts := strings.split(q.spatial.icon, "|", context.temp_allocator)
		prompts := make([dynamic]string, 0, len(alts), context.temp_allocator)
		for a in alts {
			ta := strings.trim_space(a)
			if len(ta) > 0 do append(&prompts, ta)
		}
		if len(prompts) > 1 {
			if hits, hok := reflex_sidecar_ane_locate_batch(info.window_id, info.pid, prompts[:], rx, ry, rw, rh, context.temp_allocator); hok && len(hits) > 0 {
				_, _ = scene_graph_merge_reflex_hits(g, hits, 0.045, 0.040, allocator)
			}
		} else if len(prompts) == 1 {
			if lx, ly, lbox, lok := reflex_sidecar_locate_box(info.window_id, info.pid, prompts[0], "dark empty background", true, true, rx, ry, rw, rh); lok {
				_, _ = scene_graph_merge_reflex_box(g, prompts[0], lx, ly, lbox, .Button, 0.90, allocator)
			} else if hits, hok := reflex_sidecar_ane_locate_batch(info.window_id, info.pid, prompts[:1], rx, ry, rw, rh, context.temp_allocator); hok && len(hits) > 0 {
				_, _ = scene_graph_merge_reflex_hits(g, hits, 0.045, 0.040, allocator)
			}
		}
	}

	// 2. Sidecar spatial graph query for the primary relation + anchor.
	prim_rel := ""
	prim_anchor := ""
	switch {
	case len(q.spatial.same_row_as) > 0: prim_rel = "same_row";   prim_anchor = q.spatial.same_row_as
	case len(q.spatial.right_of) > 0:    prim_rel = "right_of";   prim_anchor = q.spatial.right_of
	case len(q.spatial.left_of) > 0:     prim_rel = "left_of";    prim_anchor = q.spatial.left_of
	case len(q.spatial.below) > 0:       prim_rel = "below";      prim_anchor = q.spatial.below
	case len(q.spatial.above) > 0:       prim_rel = "above";      prim_anchor = q.spatial.above
	case len(q.spatial.inside) > 0:      prim_rel = "inside";     prim_anchor = q.spatial.inside
	case len(q.spatial.near) > 0:        prim_rel = "nearest_to"; prim_anchor = q.spatial.near
	}
	if len(prim_anchor) > 0 {
		tk := len(q.target_kind) > 0 ? q.target_kind : (len(q.spatial.icon) > 0 ? "icon" : (len(q.role) > 0 ? q.role : "any"))
		tt := len(q.name) > 0 ? q.name : q.spatial.icon
		if gx, gy, glbl, gok := reflex_sidecar_graph_query(info.window_id, info.pid, prim_anchor, prim_rel, tk, tt, bx, by, bw, bh, context.temp_allocator); gok {
			lbl := len(glbl) > 0 ? glbl : (len(tt) > 0 ? tt : prim_anchor)
			rrole, has_r := parse_role_filter(q.role)
			_, _ = scene_graph_merge_reflex_box(g, lbl, gx, gy, {}, has_r ? rrole : .Button, 0.88, allocator)
		}
	}
}

// ── Relational Drag Destination Landing Calculation ──────────────────────────

// Computes exact normalized landing coordinates `(x, y)` for relational drag destinations
// (`to_right_of`, `to_left_of`, `to_below`, `to_above`, `to_inside`, `to_near`).
scene_graph_drag_landing :: proc(
	g: ^Scene_Graph,
	dest: Drag_Destination_Anchor,
	src_bounds: Rect = {},
) -> Scene_Drag_Landing {
	if g == nil || !drag_dest_anchor_active(dest) do return {}

	src_w := src_bounds.w > 0.005 ? src_bounds.w : f32(0.08)
	src_h := src_bounds.h > 0.005 ? src_bounds.h : f32(0.04)
	gap_x := clamp(src_w * 0.25, f32(0.02), f32(0.05))
	gap_y := clamp(src_h * 0.35, f32(0.02), f32(0.05))

	out: Scene_Drag_Landing
	has_x := false
	has_y := false
	has_inside := false
	inside_rect: Rect

	find_best_anchor :: proc(g: ^Scene_Graph, txt: string, prefer_container := false) -> (Scene_Node, bool) {
		idxs := scene_find_anchor_indices(g, txt, context.temp_allocator)
		if len(idxs) == 0 do return {}, false
		best := g.nodes[idxs[0]]
		if prefer_container && len(idxs) > 1 {
			best_area := best.bounds.w * best.bounds.h
			for idx in idxs[1:] {
				cand := g.nodes[idx]
				area := cand.bounds.w * cand.bounds.h
				encloses := best.center_x >= cand.bounds.x && best.center_x <= cand.bounds.x + cand.bounds.w &&
					best.center_y >= cand.bounds.y && best.center_y <= cand.bounds.y + cand.bounds.h
				if encloses && area > best_area * 1.5 && cand.bounds.w <= 0.70 && cand.bounds.h <= 0.90 {
					best = cand
					best_area = area
				}
			}
		}
		return best, true
	}

	if len(strings.trim_space(dest.to_inside)) > 0 {
		a, ok := find_best_anchor(g, dest.to_inside, true)
		if !ok do return {}
		out.x = a.center_x
		out.y = a.center_y
		out.anchor_bounds = a.bounds
		out.anchor_label = a.label
		out.relation = "to_inside"
		has_inside = true
		inside_rect = a.bounds
		out.ok = true
	}

	if len(strings.trim_space(dest.to_right_of)) > 0 {
		a, ok := find_best_anchor(g, dest.to_right_of, true)
		if !ok do return {}
		right_edge := a.bounds.x + a.bounds.w
		out.x = clamp(right_edge + gap_x + src_w * 0.5, min(right_edge + 0.015, f32(0.98)), f32(0.98))
		if !has_y && !has_inside do out.y = a.center_y
		has_x = true
		out.anchor_bounds = a.bounds
		out.anchor_label = a.label
		out.relation = "to_right_of"
		out.ok = true
	} else if len(strings.trim_space(dest.to_left_of)) > 0 {
		a, ok := find_best_anchor(g, dest.to_left_of, true)
		if !ok do return {}
		out.x = clamp(a.bounds.x - gap_x - src_w * 0.5, f32(0.02), max(f32(0.02), a.bounds.x - 0.015))
		if !has_y && !has_inside do out.y = a.center_y
		has_x = true
		out.anchor_bounds = a.bounds
		out.anchor_label = a.label
		out.relation = "to_left_of"
		out.ok = true
	}

	if len(strings.trim_space(dest.to_below)) > 0 {
		a, ok := find_best_anchor(g, dest.to_below)
		if !ok do return {}
		bottom_edge := a.bounds.y + a.bounds.h
		out.y = clamp(bottom_edge + gap_y + src_h * 0.5, min(bottom_edge + 0.015, f32(0.98)), f32(0.98))
		if !has_x && !has_inside do out.x = a.center_x
		has_y = true
		if len(out.relation) == 0 {
			out.anchor_bounds = a.bounds
			out.anchor_label = a.label
			out.relation = "to_below"
		}
		out.ok = true
	} else if len(strings.trim_space(dest.to_above)) > 0 {
		a, ok := find_best_anchor(g, dest.to_above)
		if !ok do return {}
		out.y = clamp(a.bounds.y - gap_y - src_h * 0.5, f32(0.02), max(f32(0.02), a.bounds.y - 0.015))
		if !has_x && !has_inside do out.x = a.center_x
		has_y = true
		if len(out.relation) == 0 {
			out.anchor_bounds = a.bounds
			out.anchor_label = a.label
			out.relation = "to_above"
		}
		out.ok = true
	}

	if !out.ok && len(strings.trim_space(dest.to_near)) > 0 {
		a, ok := find_best_anchor(g, dest.to_near)
		if !ok do return {}
		out.x = clamp(a.bounds.x + a.bounds.w + gap_x, f32(0.02), f32(0.98))
		out.y = a.center_y
		out.anchor_bounds = a.bounds
		out.anchor_label = a.label
		out.relation = "to_near"
		out.ok = true
	}

	if has_inside && inside_rect.w > 0.01 && inside_rect.h > 0.01 {
		pad_x := min(inside_rect.w * 0.1, f32(0.01))
		pad_y := min(inside_rect.h * 0.1, f32(0.01))
		out.x = clamp(out.x, inside_rect.x + pad_x, inside_rect.x + inside_rect.w - pad_x)
		out.y = clamp(out.y, inside_rect.y + pad_y, inside_rect.y + inside_rect.h - pad_y)
	}
	return out
}

// ── Compact `cua_find` Spatial Formatter ─────────────────────────────────────

scene_format_find_results :: proc(
	surface_id: string,
	matches: []Scene_Match,
	query: Scene_Query,
	allocator := context.allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "[%s] spatial find | matches=%d\n", surface_id, len(matches))
	if len(matches) == 0 {
		fmt.sbprintf(&sb, "(no spatial matches for role=%q name=%q icon=%q)\n", query.role, query.name, query.spatial.icon)
		return strings.to_string(sb)
	}
	for m in matches {
		ref_s := len(m.node.ref) > 0 ? m.node.ref : "@0"
		fmt.sbprintf(&sb, "%s %-6s", ref_s, node_role_short(m.node.role))
		if len(m.node.label) > 0 {
			fmt.sbprintf(&sb, " %q", m.node.label)
		}
		if len(m.node.value) > 0 {
			fmt.sbprintf(&sb, " val=%q", m.node.value)
		}
		fmt.sbprintf(&sb, " modality=%s dist=%.3f score=%.3f center=(%.3f,%.3f)",
			scene_modality_str(m.node.modality), m.distance, m.score, m.node.center_x, m.node.center_y)
		if len(m.relation) > 0 {
			if len(m.anchor_label) > 0 {
				fmt.sbprintf(&sb, " rel=%s(%q)", m.relation, m.anchor_label)
			} else {
				fmt.sbprintf(&sb, " rel=%s", m.relation)
			}
		}
		strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}
