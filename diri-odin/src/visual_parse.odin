package diri

import "core:math"
import "core:strconv"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// VISUAL_PARSE — Zero-Flicker Streaming Parser for Native GPU Inline Visuals
//
// Parses fenced ```visual and ```diri-visual blocks into a flat, arena-backed
// Visual_Doc (zero heap pointer graph, safe upper bounds on every array).
//
// Streaming invariant:
//   While the fence is open (`streaming = true`), complete tags update the
//   visual tree immediately; any trailing incomplete tag (`<bar lab...`) or
//   unclosed opening/closing fragment is silently buffered so raw markup
//   NEVER flashes on screen.
// ═════════════════════════════════════════════════════════════════════════════

VISUAL_MAX_INPUT    :: 64 * 1024
VISUAL_MAX_SECTIONS :: 32
VISUAL_MAX_STATS    :: 64
VISUAL_MAX_BARS     :: 128
VISUAL_MAX_SERIES   :: 32
VISUAL_MAX_POINTS   :: 1024
VISUAL_MAX_LABELS   :: 128
VISUAL_MAX_KV       :: 128
VISUAL_MAX_STEPS    :: 96
VISUAL_MAX_NODES    :: 64
VISUAL_MAX_EDGES    :: 128
VISUAL_MAX_DIFFS    :: 96

VISUAL_PER_METRICS_CAP :: 16
VISUAL_PER_BARS_CAP    :: 32
VISUAL_PER_SERIES_CAP  :: 6
VISUAL_PER_POINTS_CAP  :: 128
VISUAL_PER_KV_CAP      :: 32
VISUAL_PER_STEPS_CAP   :: 24
VISUAL_PER_NODES_CAP   :: 24
VISUAL_PER_EDGES_CAP   :: 48
VISUAL_PER_DIFFS_CAP   :: 24

Visual_Tone :: enum u8 {
	Neutral,
	Good,
	Warn,
	Bad,
	Info,
}

Visual_Step_State :: enum u8 {
	Pending,
	Active,
	Done,
	Failed,
}

Visual_Section_Kind :: enum u8 {
	Metrics,
	Bars,
	Line,
	Spark,
	Progress,
	Kv,
	Steps,
	Flow,
	Compare,
	Callout,
}

Visual_Stat :: struct {
	label: string,
	value: string,
	delta: string,
	tone:  Visual_Tone,
}

Visual_Bar :: struct {
	label:   string,
	value:   f32,
	max_val: f32, // <= 0 means auto-scale to group max
	val_str: string,
	tone:    Visual_Tone,
}

Visual_Series :: struct {
	label:     string,
	pt_start:  int,
	pt_count:  int,
	tone:      Visual_Tone,
	has_tone:  bool,
}

Visual_Kv_Item :: struct {
	key:   string,
	value: string,
}

Visual_Step :: struct {
	label:  string,
	detail: string,
	state:  Visual_Step_State,
}

Visual_Flow_Node :: struct {
	id:    string,
	label: string,
	sub:   string,
	tone:  Visual_Tone,
}

Visual_Flow_Edge :: struct {
	from:  string,
	to:    string,
	label: string,
}

Visual_Diff :: struct {
	label:  string,
	before: string,
	after:  string,
	tone:   Visual_Tone,
}

Visual_Section :: struct {
	kind:        Visual_Section_Kind,
	title:       string,
	unit:        string,
	left_lbl:    string, // Compare
	right_lbl:   string, // Compare
	text:        string, // Callout body
	tone:        Visual_Tone,
	value:       f32,    // Progress
	max_val:     f32,    // Progress / Bars explicit max
	val_str:     string, // Progress formatted value override
	start:       int,    // Primary slice start (stats, bars, series, kv, steps, nodes, diffs, points for spark)
	count:       int,    // Primary slice count
	edge_start:  int,    // Flow edges start
	edge_count:  int,    // Flow edges count
	label_start: int,    // Line x-axis labels start
	label_count: int,    // Line x-axis labels count
}

Visual_Doc :: struct {
	title:        string,
	subtitle:     string,
	has_card:     bool,
	streaming:    bool,
	element_cnt:  int, // total rendered leaf items (for smooth streaming reveal tracking)
	sections:     [dynamic]Visual_Section,
	stats:        [dynamic]Visual_Stat,
	bars:         [dynamic]Visual_Bar,
	series:       [dynamic]Visual_Series,
	points:       [dynamic]f32,
	x_labels:     [dynamic]string,
	kv_items:     [dynamic]Visual_Kv_Item,
	steps:        [dynamic]Visual_Step,
	flow_nodes:   [dynamic]Visual_Flow_Node,
	flow_edges:   [dynamic]Visual_Flow_Edge,
	diffs:        [dynamic]Visual_Diff,
}

// ── Attribute & Entity Helpers ───────────────────────────────────────────────

@(private = "file")
Visual_Attr :: struct {
	name:  string,
	value: string,
}

@(private = "file")
VISUAL_MAX_ATTRS :: 16

visual_unescape :: proc(s: string, allocator := context.temp_allocator) -> string {
	if strings.index_byte(s, '&') < 0 do return s
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	i := 0
	for i < len(s) {
		if s[i] == '&' {
			semi := strings.index_byte(s[i + 1:], ';')
			if semi > 0 && semi <= 8 {
				ent := s[i + 1 : i + 1 + semi]
				handled := true
				switch ent {
				case "amp":  strings.write_byte(&sb, '&')
				case "lt":   strings.write_byte(&sb, '<')
				case "gt":   strings.write_byte(&sb, '>')
				case "quot": strings.write_byte(&sb, '"')
				case "apos": strings.write_byte(&sb, '\'')
				case "nbsp": strings.write_byte(&sb, ' ')
				case:
					if len(ent) >= 2 && ent[0] == '#' {
						code: int
						ok: bool
						if ent[1] == 'x' || ent[1] == 'X' {
							code, ok = strconv.parse_int(ent[2:], 16)
						} else {
							code, ok = strconv.parse_int(ent[1:], 10)
						}
						if ok && code > 0 && code <= 0x10FFFF {
							strings.write_rune(&sb, rune(code))
						} else {
							handled = false
						}
					} else {
						handled = false
					}
				}
				if handled {
					i = i + 1 + semi + 1
					continue
				}
			}
		}
		strings.write_byte(&sb, s[i])
		i += 1
	}
	return strings.to_string(sb)
}

visual_parse_tone :: proc(s: string) -> (Visual_Tone, bool) {
	if len(s) == 0 do return .Neutral, false
	low := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch low {
	case "good", "ok", "success", "green", "positive":
		return .Good, true
	case "warn", "warning", "amber", "yellow", "caution":
		return .Warn, true
	case "bad", "error", "err", "danger", "fail", "failed", "red", "negative":
		return .Bad, true
	case "info", "accent", "blue", "primary", "active":
		return .Info, true
	case "neutral", "muted", "default", "gray", "grey":
		return .Neutral, true
	}
	return .Neutral, false
}

visual_parse_step_state :: proc(s: string) -> Visual_Step_State {
	low := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch low {
	case "done", "complete", "completed", "ok", "success", "passed":
		return .Done
	case "active", "running", "in_progress", "in-progress", "current":
		return .Active
	case "failed", "fail", "error", "err", "bad":
		return .Failed
	}
	return .Pending
}

visual_parse_f32 :: proc(s: string) -> (f32, bool) {
	t := strings.trim_space(s)
	if len(t) == 0 do return 0, false
	// Strip common prefix/suffix noise like "$", "%", "," so values like "84%" or "1,250" still parse cleanly
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	seen_digit := false
	for i := 0; i < len(t); i += 1 {
		b := t[i]
		if (b >= '0' && b <= '9') || b == '.' || b == 'e' || b == 'E' || ((b == '-' || b == '+') && !seen_digit) {
			if b >= '0' && b <= '9' do seen_digit = true
			strings.write_byte(&sb, b)
		} else if b == ',' || b == '_' {
			continue
		} else if seen_digit {
			break
		}
	}
	if !seen_digit do return 0, false
	v, ok := strconv.parse_f64(strings.to_string(sb))
	if !ok || math.is_nan(v) || math.is_inf(v) do return 0, false
	return f32(v), true
}

@(private = "file")
visual_attr_get :: proc(attrs: []Visual_Attr, name: string) -> (string, bool) {
	for a in attrs {
		if a.name == name do return a.value, true
	}
	return "", false
}

@(private = "file")
visual_attr_str :: proc(attrs: []Visual_Attr, name: string, fallback := "") -> string {
	v, ok := visual_attr_get(attrs, name)
	return ok ? v : fallback
}

@(private = "file")
visual_parse_csv_points :: proc(doc: ^Visual_Doc, csv: string) -> (start, count: int) {
	start = len(doc.points)
	rem := csv
	for len(rem) > 0 && count < VISUAL_PER_POINTS_CAP && len(doc.points) < VISUAL_MAX_POINTS {
		sep := -1
		for i := 0; i < len(rem); i += 1 {
			if rem[i] == ',' || rem[i] == ';' || rem[i] == ' ' || rem[i] == '\t' || rem[i] == '\n' {
				sep = i
				break
			}
		}
		tok := sep >= 0 ? rem[:sep] : rem
		rem = sep >= 0 ? rem[sep + 1:] : ""
		tok = strings.trim_space(tok)
		if len(tok) == 0 do continue
		if v, ok := visual_parse_f32(tok); ok {
			append(&doc.points, v)
			count += 1
		}
	}
	return start, count
}

@(private = "file")
visual_parse_csv_labels :: proc(doc: ^Visual_Doc, csv: string, allocator := context.temp_allocator) -> (start, count: int) {
	start = len(doc.x_labels)
	rem := csv
	for len(rem) > 0 && count < VISUAL_PER_POINTS_CAP && len(doc.x_labels) < VISUAL_MAX_LABELS {
		sep := strings.index_byte(rem, ',')
		tok := sep >= 0 ? rem[:sep] : rem
		rem = sep >= 0 ? rem[sep + 1:] : ""
		tok = strings.trim_space(tok)
		if len(tok) == 0 do continue
		append(&doc.x_labels, visual_unescape(tok, allocator))
		count += 1
	}
	return start, count
}

// ── Tag Scanner ──────────────────────────────────────────────────────────────

@(private = "file")
visual_is_tag_name_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_'
}

// Scans one complete tag starting at `src[pos] == '<'`.
// Returns `complete = false` if the tag is truncated mid-stream (no closing `>` outside quotes).
@(private = "file")
visual_scan_tag :: proc(
	src: string,
	pos: int,
	attrs_buf: ^[VISUAL_MAX_ATTRS]Visual_Attr,
	allocator := context.temp_allocator,
) -> (
	name: string,
	attr_count: int,
	is_close: bool,
	is_self_close: bool,
	next_pos: int,
	complete: bool,
) {
	if pos >= len(src) || src[pos] != '<' do return "", 0, false, false, pos + 1, false
	i := pos + 1
	for i < len(src) && is_ascii_space(src[i]) do i += 1
	if i >= len(src) do return "", 0, false, false, len(src), false

	// HTML comments <!-- ... -->
	if strings.has_prefix(src[i:], "!--") {
		end := strings.index(src[i + 3:], "-->")
		if end < 0 do return "", 0, false, false, len(src), false
		return "!--", 0, false, true, i + 3 + end + 3, true
	}

	if src[i] == '/' {
		is_close = true
		i += 1
		for i < len(src) && is_ascii_space(src[i]) do i += 1
	}

	ns := i
	for i < len(src) && visual_is_tag_name_byte(src[i]) do i += 1
	if i == ns {
		// Not a valid tag opener (e.g. stray `< 5` in prose or truncated `<`)
		if i >= len(src) do return "", 0, false, false, len(src), false
		return "", 0, false, false, pos + 1, true
	}
	name = strings.to_lower(src[ns:i], allocator)

	// Parse attributes until unquoted `>`
	for i < len(src) {
		for i < len(src) && is_ascii_space(src[i]) do i += 1
		if i >= len(src) do return "", 0, false, false, len(src), false
		if src[i] == '>' {
			return name, attr_count, is_close, is_self_close, i + 1, true
		}
		if src[i] == '/' {
			if i + 1 >= len(src) do return "", 0, false, false, len(src), false
			if src[i + 1] == '>' {
				return name, attr_count, is_close, true, i + 2, true
			}
			i += 1
			continue
		}

		// Attribute name
		as := i
		for i < len(src) && visual_is_tag_name_byte(src[i]) do i += 1
		if i == as {
			// Skip stray unexpected byte inside tag
			i += 1
			continue
		}
		aname := strings.to_lower(src[as:i], allocator)
		for i < len(src) && is_ascii_space(src[i]) do i += 1
		aval := ""
		if i < len(src) && src[i] == '=' {
			i += 1
			for i < len(src) && is_ascii_space(src[i]) do i += 1
			if i >= len(src) do return "", 0, false, false, len(src), false
			if src[i] == '"' || src[i] == '\'' {
				q := src[i]
				i += 1
				vs := i
				for i < len(src) && src[i] != q {
					if src[i] == '\\' && i + 1 < len(src) {
						i += 2
						continue
					}
					i += 1
				}
				if i >= len(src) {
					// Unclosed quote mid-stream -> incomplete tag!
					return "", 0, false, false, len(src), false
				}
				aval = visual_unescape(src[vs:i], allocator)
				i += 1
			} else {
				vs := i
				for i < len(src) && !is_ascii_space(src[i]) && src[i] != '>' && src[i] != '/' do i += 1
				if i >= len(src) {
					// Still streaming an unquoted value without closing `>`
					return "", 0, false, false, len(src), false
				}
				aval = visual_unescape(src[vs:i], allocator)
			}
		}
		if attr_count < VISUAL_MAX_ATTRS {
			attrs_buf[attr_count] = Visual_Attr{name = aname, value = aval}
			attr_count += 1
		}
	}

	return "", 0, false, false, len(src), false
}

// ── Document Parser ──────────────────────────────────────────────────────────

// Joins fenced lines and parses into a Visual_Doc.
visual_parse_lines :: proc(lines: []string, streaming: bool = false, allocator := context.temp_allocator) -> Visual_Doc {
	if len(lines) == 0 {
		return Visual_Doc{streaming = streaming}
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	total := 0
	for ln, i in lines {
		if i > 0 && total < VISUAL_MAX_INPUT {
			strings.write_byte(&sb, '\n')
			total += 1
		}
		if total >= VISUAL_MAX_INPUT do break
		take := min(len(ln), VISUAL_MAX_INPUT - total)
		strings.write_string(&sb, ln[:take])
		total += take
	}
	return visual_parse(strings.to_string(sb), streaming, allocator)
}

visual_parse :: proc(raw_src: string, streaming: bool = false, allocator := context.temp_allocator) -> Visual_Doc {
	doc := Visual_Doc{
		streaming  = streaming,
		sections   = make([dynamic]Visual_Section, 0, 8, allocator),
		stats      = make([dynamic]Visual_Stat, 0, 8, allocator),
		bars       = make([dynamic]Visual_Bar, 0, 8, allocator),
		series     = make([dynamic]Visual_Series, 0, 4, allocator),
		points     = make([dynamic]f32, 0, 32, allocator),
		x_labels   = make([dynamic]string, 0, 8, allocator),
		kv_items   = make([dynamic]Visual_Kv_Item, 0, 8, allocator),
		steps      = make([dynamic]Visual_Step, 0, 8, allocator),
		flow_nodes = make([dynamic]Visual_Flow_Node, 0, 8, allocator),
		flow_edges = make([dynamic]Visual_Flow_Edge, 0, 8, allocator),
		diffs      = make([dynamic]Visual_Diff, 0, 8, allocator),
	}
	if len(raw_src) == 0 do return doc
	src := len(raw_src) > VISUAL_MAX_INPUT ? raw_src[:VISUAL_MAX_INPUT] : raw_src

	// Active open container section index (-1 if none)
	cur_sec := -1
	in_callout := false
	callout_sec := -1
	callout_sb: strings.Builder
	strings.builder_init(&callout_sb, allocator)

	ensure_section :: proc(doc: ^Visual_Doc, cur_sec: ^int, kind: Visual_Section_Kind) -> int {
		if cur_sec^ >= 0 && cur_sec^ < len(doc.sections) && doc.sections[cur_sec^].kind == kind {
			return cur_sec^
		}
		if len(doc.sections) >= VISUAL_MAX_SECTIONS do return -1
		sec := Visual_Section{kind = kind}
		switch kind {
		case .Metrics: sec.start = len(doc.stats)
		case .Bars:    sec.start = len(doc.bars)
		case .Line:    sec.start = len(doc.series); sec.label_start = len(doc.x_labels)
		case .Kv:      sec.start = len(doc.kv_items)
		case .Steps:   sec.start = len(doc.steps)
		case .Flow:    sec.start = len(doc.flow_nodes); sec.edge_start = len(doc.flow_edges)
		case .Compare: sec.start = len(doc.diffs); sec.left_lbl = "Before"; sec.right_lbl = "After"
		case .Spark, .Progress, .Callout:
		}
		append(&doc.sections, sec)
		cur_sec^ = len(doc.sections) - 1
		return cur_sec^
	}

	flush_callout :: proc(doc: ^Visual_Doc, in_callout: ^bool, callout_sec: ^int, sb: ^strings.Builder, allocator := context.temp_allocator) {
		if !in_callout^ do return
		if callout_sec^ >= 0 && callout_sec^ < len(doc.sections) {
			txt := strings.trim_space(visual_unescape(strings.to_string(sb^), allocator))
			doc.sections[callout_sec^].text = strings.clone(txt, allocator)
		}
		strings.builder_reset(sb)
		in_callout^ = false
		callout_sec^ = -1
	}

	attrs: [VISUAL_MAX_ATTRS]Visual_Attr
	i := 0
	for i < len(src) {
		lt := strings.index_byte(src[i:], '<')
		if lt < 0 {
			if in_callout {
				// Clean trailing text inside callout
				strings.write_string(&callout_sb, src[i:])
			}
			break
		}
		if lt > 0 {
			if in_callout {
				strings.write_string(&callout_sb, src[i : i + lt])
			}
			i += lt
		}

		tag, ac, is_close, is_self, nxt, complete := visual_scan_tag(src, i, &attrs, allocator)
		if !complete {
			// Incomplete tag at end of stream: silently stop so raw `<...` NEVER flashes!
			break
		}
		if len(tag) == 0 {
			// Stray `<` character (e.g. `latency < 5ms` inside a callout)
			if in_callout do strings.write_byte(&callout_sb, '<')
			i = nxt
			continue
		}
		if tag == "!--" {
			i = nxt
			continue
		}

		// Handle closing tags
		if is_close {
			if in_callout && tag == "callout" {
				flush_callout(&doc, &in_callout, &callout_sec, &callout_sb, allocator)
			} else if cur_sec >= 0 && cur_sec < len(doc.sections) {
				k := doc.sections[cur_sec].kind
				if (tag == "metrics" && k == .Metrics) ||
				   (tag == "bars" && k == .Bars) ||
				   (tag == "line" && k == .Line) ||
				   (tag == "kv" && k == .Kv) ||
				   (tag == "steps" && k == .Steps) ||
				   (tag == "flow" && k == .Flow) ||
				   (tag == "compare" && k == .Compare) {
					cur_sec = -1
				}
			}
			i = nxt
			continue
		}

		// If we hit a new block tag while inside an unclosed callout, flush the callout cleanly
		if in_callout {
			flush_callout(&doc, &in_callout, &callout_sec, &callout_sb, allocator)
		}

		a := attrs[:ac]
		switch tag {
		case "card":
			// Nested <card> is flattened: only the outermost card supplies header title/subtitle!
			if !doc.has_card {
				doc.has_card = true
				doc.title = visual_attr_str(a, "title")
				doc.subtitle = visual_attr_str(a, "subtitle")
			} else if len(doc.title) == 0 {
				doc.title = visual_attr_str(a, "title")
				if len(doc.subtitle) == 0 do doc.subtitle = visual_attr_str(a, "subtitle")
			}
			cur_sec = -1

		case "metrics":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				append(&doc.sections, Visual_Section{
					kind  = .Metrics,
					title = visual_attr_str(a, "title"),
					start = len(doc.stats),
				})
				cur_sec = len(doc.sections) - 1
			}

		case "stat":
			si := ensure_section(&doc, &cur_sec, .Metrics)
			if si >= 0 && doc.sections[si].count < VISUAL_PER_METRICS_CAP && len(doc.stats) < VISUAL_MAX_STATS {
				tone, _ := visual_parse_tone(visual_attr_str(a, "tone"))
				append(&doc.stats, Visual_Stat{
					label = visual_attr_str(a, "label"),
					value = visual_attr_str(a, "value"),
					delta = visual_attr_str(a, "delta"),
					tone  = tone,
				})
				doc.sections[si].count += 1
				doc.element_cnt += 1
			}

		case "bars":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				max_v, _ := visual_parse_f32(visual_attr_str(a, "max"))
				append(&doc.sections, Visual_Section{
					kind    = .Bars,
					title   = visual_attr_str(a, "title"),
					unit    = visual_attr_str(a, "unit"),
					max_val = max_v,
					start   = len(doc.bars),
				})
				cur_sec = len(doc.sections) - 1
			}

		case "bar":
			si := ensure_section(&doc, &cur_sec, .Bars)
			if si >= 0 && doc.sections[si].count < VISUAL_PER_BARS_CAP && len(doc.bars) < VISUAL_MAX_BARS {
				raw_v := visual_attr_str(a, "value")
				val, _ := visual_parse_f32(raw_v)
				max_v, _ := visual_parse_f32(visual_attr_str(a, "max"))
				tone, _ := visual_parse_tone(visual_attr_str(a, "tone"))
				append(&doc.bars, Visual_Bar{
					label   = visual_attr_str(a, "label"),
					value   = val,
					max_val = max_v,
					val_str = raw_v,
					tone    = tone,
				})
				doc.sections[si].count += 1
				doc.element_cnt += 1
			}

		case "line":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				lbl_csv := visual_attr_str(a, "labels")
				if len(lbl_csv) == 0 do lbl_csv = visual_attr_str(a, "x")
				ls, lc := visual_parse_csv_labels(&doc, lbl_csv, allocator)
				append(&doc.sections, Visual_Section{
					kind        = .Line,
					title       = visual_attr_str(a, "title"),
					unit        = visual_attr_str(a, "unit"),
					start       = len(doc.series),
					label_start = ls,
					label_count = lc,
				})
				cur_sec = len(doc.sections) - 1
			}

		case "series":
			si := ensure_section(&doc, &cur_sec, .Line)
			if si >= 0 && doc.sections[si].count < VISUAL_PER_SERIES_CAP && len(doc.series) < VISUAL_MAX_SERIES {
				ps, pc := visual_parse_csv_points(&doc, visual_attr_str(a, "values"))
				if pc > 0 {
					tone, has_t := visual_parse_tone(visual_attr_str(a, "tone"))
					append(&doc.series, Visual_Series{
						label    = visual_attr_str(a, "label"),
						pt_start = ps,
						pt_count = pc,
						tone     = tone,
						has_tone = has_t,
					})
					doc.sections[si].count += 1
					doc.element_cnt += 1
				}
			}

		case "spark":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				ps, pc := visual_parse_csv_points(&doc, visual_attr_str(a, "values"))
				if pc > 0 {
					tone, _ := visual_parse_tone(visual_attr_str(a, "tone"))
					append(&doc.sections, Visual_Section{
						kind  = .Spark,
						title = visual_attr_str(a, "label"),
						unit  = visual_attr_str(a, "unit"),
						tone  = tone,
						start = ps,
						count = pc,
					})
					doc.element_cnt += 1
					cur_sec = -1
				}
			}

		case "progress":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				raw_v := visual_attr_str(a, "value")
				val, _ := visual_parse_f32(raw_v)
				max_v, has_m := visual_parse_f32(visual_attr_str(a, "max"))
				if !has_m || max_v <= 0 do max_v = 100.0
				tone, _ := visual_parse_tone(visual_attr_str(a, "tone"))
				append(&doc.sections, Visual_Section{
					kind    = .Progress,
					title   = visual_attr_str(a, "label"),
					unit    = visual_attr_str(a, "unit"),
					value   = val,
					max_val = max_v,
					val_str = raw_v,
					tone    = tone,
				})
				doc.element_cnt += 1
				cur_sec = -1
			}

		case "kv":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				append(&doc.sections, Visual_Section{
					kind  = .Kv,
					title = visual_attr_str(a, "title"),
					start = len(doc.kv_items),
				})
				cur_sec = len(doc.sections) - 1
			}

		case "item":
			si := ensure_section(&doc, &cur_sec, .Kv)
			if si >= 0 && doc.sections[si].count < VISUAL_PER_KV_CAP && len(doc.kv_items) < VISUAL_MAX_KV {
				k := visual_attr_str(a, "key")
				if len(k) == 0 do k = visual_attr_str(a, "label")
				append(&doc.kv_items, Visual_Kv_Item{
					key   = k,
					value = visual_attr_str(a, "value"),
				})
				doc.sections[si].count += 1
				doc.element_cnt += 1
			}

		case "steps":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				append(&doc.sections, Visual_Section{
					kind  = .Steps,
					title = visual_attr_str(a, "title"),
					start = len(doc.steps),
				})
				cur_sec = len(doc.sections) - 1
			}

		case "step":
			si := ensure_section(&doc, &cur_sec, .Steps)
			if si >= 0 && doc.sections[si].count < VISUAL_PER_STEPS_CAP && len(doc.steps) < VISUAL_MAX_STEPS {
				append(&doc.steps, Visual_Step{
					label  = visual_attr_str(a, "label"),
					detail = visual_attr_str(a, "detail"),
					state  = visual_parse_step_state(visual_attr_str(a, "state")),
				})
				doc.sections[si].count += 1
				doc.element_cnt += 1
			}

		case "flow":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				append(&doc.sections, Visual_Section{
					kind       = .Flow,
					title      = visual_attr_str(a, "title"),
					start      = len(doc.flow_nodes),
					edge_start = len(doc.flow_edges),
				})
				cur_sec = len(doc.sections) - 1
			}

		case "node":
			si := ensure_section(&doc, &cur_sec, .Flow)
			if si >= 0 && doc.sections[si].count < VISUAL_PER_NODES_CAP && len(doc.flow_nodes) < VISUAL_MAX_NODES {
				id := visual_attr_str(a, "id")
				lbl := visual_attr_str(a, "label")
				if len(id) == 0 do id = lbl
				if len(lbl) == 0 do lbl = id
				tone, _ := visual_parse_tone(visual_attr_str(a, "tone"))
				append(&doc.flow_nodes, Visual_Flow_Node{
					id    = id,
					label = lbl,
					sub   = visual_attr_str(a, "sub"),
					tone  = tone,
				})
				doc.sections[si].count += 1
				doc.element_cnt += 1
			}

		case "edge":
			si := ensure_section(&doc, &cur_sec, .Flow)
			if si >= 0 && doc.sections[si].edge_count < VISUAL_PER_EDGES_CAP && len(doc.flow_edges) < VISUAL_MAX_EDGES {
				frm := visual_attr_str(a, "from")
				to := visual_attr_str(a, "to")
				if len(frm) > 0 && len(to) > 0 {
					append(&doc.flow_edges, Visual_Flow_Edge{
						from  = frm,
						to    = to,
						label = visual_attr_str(a, "label"),
					})
					doc.sections[si].edge_count += 1
					doc.element_cnt += 1
				}
			}

		case "compare":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				l := visual_attr_str(a, "left", "Before")
				r := visual_attr_str(a, "right", "After")
				append(&doc.sections, Visual_Section{
					kind      = .Compare,
					title     = visual_attr_str(a, "title"),
					left_lbl  = len(l) > 0 ? l : "Before",
					right_lbl = len(r) > 0 ? r : "After",
					start     = len(doc.diffs),
				})
				cur_sec = len(doc.sections) - 1
			}

		case "diff":
			si := ensure_section(&doc, &cur_sec, .Compare)
			if si >= 0 && doc.sections[si].count < VISUAL_PER_DIFFS_CAP && len(doc.diffs) < VISUAL_MAX_DIFFS {
				tone, _ := visual_parse_tone(visual_attr_str(a, "tone"))
				append(&doc.diffs, Visual_Diff{
					label  = visual_attr_str(a, "label"),
					before = visual_attr_str(a, "before"),
					after  = visual_attr_str(a, "after"),
					tone   = tone,
				})
				doc.sections[si].count += 1
				doc.element_cnt += 1
			}

		case "callout":
			if len(doc.sections) < VISUAL_MAX_SECTIONS {
				tone, has_t := visual_parse_tone(visual_attr_str(a, "tone"))
				if !has_t do tone = .Info
				txt_attr := visual_attr_str(a, "text")
				append(&doc.sections, Visual_Section{
					kind  = .Callout,
					title = visual_attr_str(a, "title"),
					text  = txt_attr,
					tone  = tone,
				})
				doc.element_cnt += 1
				cur_sec = -1
				if !is_self {
					in_callout = true
					callout_sec = len(doc.sections) - 1
					strings.builder_reset(&callout_sb)
					if len(txt_attr) > 0 do strings.write_string(&callout_sb, txt_attr)
				}
			}
		}

		i = nxt
	}

	if in_callout {
		flush_callout(&doc, &in_callout, &callout_sec, &callout_sb, allocator)
	}

	// Compact out empty container sections (e.g. a `<metrics>` that just opened mid-stream
	// with zero `<stat>` children yet) so no empty blank blocks flicker during streaming!
	kept := 0
	for k in 0 ..< len(doc.sections) {
		sec := doc.sections[k]
		empty := false
		switch sec.kind {
		case .Metrics, .Bars, .Line, .Kv, .Steps, .Flow, .Compare:
			empty = sec.count == 0
		case .Spark:
			empty = sec.count == 0
		case .Progress:
			empty = len(sec.title) == 0 && len(sec.val_str) == 0
		case .Callout:
			empty = len(sec.title) == 0 && len(sec.text) == 0
		}
		if !empty {
			doc.sections[kept] = sec
			kept += 1
		}
	}
	resize(&doc.sections, kept)

	return doc
}

// Auto-computes the effective max value for a `<bars>` section.
visual_bars_effective_max :: proc(doc: ^Visual_Doc, sec: ^Visual_Section) -> f32 {
	m := sec.max_val
	bars := doc.bars[sec.start : sec.start + sec.count]
	for b in bars {
		if b.max_val > m do m = b.max_val
		if b.value > m do m = b.value
	}
	if m <= 0 do m = 1.0
	return m
}

// ── Layered Topological Flow Layout (Cycle-Safe) ─────────────────────────────

Visual_Flow_Node_Layout :: struct {
	layer: int,
	slot:  int,
	x, y:  f32,
	w, h:  f32,
}

Visual_Flow_Layout :: struct {
	nodes:        []Visual_Flow_Node_Layout,
	edge_from:    []int, // node index (-1 if unresolved)
	edge_to:      []int,
	edge_back:    []bool, // true if edge goes right-to-left (cycle / back-edge)
	layer_count:  int,
	max_per_col:  int,
	total_w:      f32,
	total_h:      f32,
}

visual_flow_compute_layout :: proc(
	nodes: []Visual_Flow_Node,
	edges: []Visual_Flow_Edge,
	avail_w: f32,
	allocator := context.temp_allocator,
) -> Visual_Flow_Layout {
	n := len(nodes)
	m := len(edges)
	lay := Visual_Flow_Layout{
		nodes     = make([]Visual_Flow_Node_Layout, n, allocator),
		edge_from = make([]int, m, allocator),
		edge_to   = make([]int, m, allocator),
		edge_back = make([]bool, m, allocator),
	}
	if n == 0 do return lay

	find_node :: proc(nodes: []Visual_Flow_Node, id: string) -> int {
		for nd, idx in nodes {
			if nd.id == id do return idx
		}
		return -1
	}

	indeg := make([]int, n, allocator)
	for e, ei in edges {
		u := find_node(nodes, e.from)
		v := find_node(nodes, e.to)
		lay.edge_from[ei] = u
		lay.edge_to[ei] = v
		if u >= 0 && v >= 0 && u != v {
			indeg[v] += 1
		}
	}

	// Kahn's topological layering with deterministic cycle-breaking (never loops forever!)
	visited := make([]bool, n, allocator)
	order := make([dynamic]int, 0, n, allocator)
	rem_deg := make([]int, n, allocator)
	copy(rem_deg, indeg)

	for len(order) < n {
		progressed := false
		for i in 0 ..< n {
			if !visited[i] && rem_deg[i] == 0 {
				visited[i] = true
				append(&order, i)
				for ei in 0 ..< m {
					if lay.edge_from[ei] == i {
						v := lay.edge_to[ei]
						if v >= 0 && !visited[v] && rem_deg[v] > 0 do rem_deg[v] -= 1
					}
				}
				progressed = true
			}
		}
		if !progressed {
			// Cycle detected: break cleanly at the unvisited node with smallest remaining in-degree
			best := -1
			for i in 0 ..< n {
				if !visited[i] && (best < 0 || rem_deg[i] < rem_deg[best]) {
					best = i
				}
			}
			if best < 0 do break
			visited[best] = true
			append(&order, best)
			for ei in 0 ..< m {
				if lay.edge_from[ei] == best {
					v := lay.edge_to[ei]
					if v >= 0 && !visited[v] && rem_deg[v] > 0 do rem_deg[v] -= 1
				}
			}
		}
	}

	// Assign rank in topological order so back-edges are strictly identified
	rank := make([]int, n, allocator)
	for node_idx, pos in order {
		rank[node_idx] = pos
	}
	for ei in 0 ..< m {
		u, v := lay.edge_from[ei], lay.edge_to[ei]
		if u >= 0 && v >= 0 {
			if u == v || rank[u] >= rank[v] {
				lay.edge_back[ei] = true
			}
		}
	}

	// Longest-path layering on forward DAG edges (guaranteed acyclic!)
	for node_idx in order {
		best_l := 0
		for ei in 0 ..< m {
			if !lay.edge_back[ei] && lay.edge_to[ei] == node_idx {
				u := lay.edge_from[ei]
				if u >= 0 && lay.nodes[u].layer + 1 > best_l {
					best_l = lay.nodes[u].layer + 1
				}
			}
		}
		lay.nodes[node_idx].layer = best_l
		if best_l + 1 > lay.layer_count do lay.layer_count = best_l + 1
	}

	// Assign vertical slots within each layer
	col_counts := make([]int, max(1, lay.layer_count), allocator)
	for i in 0 ..< n {
		l := lay.nodes[i].layer
		lay.nodes[i].slot = col_counts[l]
		col_counts[l] += 1
		if col_counts[l] > lay.max_per_col do lay.max_per_col = col_counts[l]
	}

	// Compute node dimensions & coordinates cleanly inside available width
	has_edge_labels := false
	for e in edges do if len(e.label) > 0 { has_edge_labels = true; break }

	col_gap: f32 = has_edge_labels ? 78.0 : 44.0
	row_gap: f32 = 14.0
	node_h_base: f32 = 34.0
	node_h_sub: f32 = 46.0

	has_any_sub := false
	for nd in nodes do if len(nd.sub) > 0 { has_any_sub = true; break }
	node_h := has_any_sub ? node_h_sub : node_h_base

	// Measure preferred width per layer (clamped for crisp proportions)
	layer_w := make([]f32, max(1, lay.layer_count), allocator)
	for i in 0 ..< n {
		l := lay.nodes[i].layer
		tw := measure_text(nodes[i].label, 12.5, .Medium) + 24.0
		if len(nodes[i].sub) > 0 {
			tw = max(tw, measure_text(nodes[i].sub, 11.0, .Regular) + 24.0)
		}
		w := clamp(math.ceil(tw), 84.0, 176.0)
		if w > layer_w[l] do layer_w[l] = w
	}

	raw_total_w: f32 = 0
	for l in 0 ..< lay.layer_count {
		if l > 0 do raw_total_w += col_gap
		raw_total_w += layer_w[l]
	}

	// Compress slightly if just a little wider than avail_w, while keeping readable min widths
	if avail_w > 120.0 && raw_total_w > avail_w && lay.layer_count > 0 {
		min_gap: f32 = has_edge_labels ? 36.0 : 24.0
		avail_for_nodes := avail_w - f32(max(0, lay.layer_count - 1)) * min_gap
		node_sum: f32 = 0
		for l in 0 ..< lay.layer_count do node_sum += layer_w[l]
		if node_sum > 0 && avail_for_nodes >= f32(lay.layer_count) * 72.0 {
			col_gap = min_gap
			sc := clamp(avail_for_nodes / node_sum, 0.65, 1.0)
			raw_total_w = 0
			for l in 0 ..< lay.layer_count {
				layer_w[l] = max(72.0, math.floor(layer_w[l] * sc))
				if l > 0 do raw_total_w += col_gap
				raw_total_w += layer_w[l]
			}
		}
	}

	// Extra bottom clearance if there is a back-edge arc
	has_back := false
	for b in lay.edge_back do if b { has_back = true; break }

	max_col_h := f32(lay.max_per_col) * node_h + f32(max(0, lay.max_per_col - 1)) * row_gap
	lay.total_w = raw_total_w
	lay.total_h = max_col_h + (has_back ? 24.0 : 0.0)

	// Place nodes left-to-right, vertically centered per layer
	layer_x := make([]f32, max(1, lay.layer_count), allocator)
	cx: f32 = 0
	for l in 0 ..< lay.layer_count {
		layer_x[l] = cx
		cx += layer_w[l] + col_gap
	}

	for i in 0 ..< n {
		l := lay.nodes[i].layer
		cnt := col_counts[l]
		col_h := f32(cnt) * node_h + f32(max(0, cnt - 1)) * row_gap
		y0 := (max_col_h - col_h) * 0.5
		lay.nodes[i].x = layer_x[l]
		lay.nodes[i].y = y0 + f32(lay.nodes[i].slot) * (node_h + row_gap)
		lay.nodes[i].w = layer_w[l]
		lay.nodes[i].h = node_h
	}

	return lay
}
