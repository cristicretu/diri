package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:strings"

// ── The reply's work log ─────────────────────────────────────────────────────
//
// A reply's steps are what the agent said between tool calls (its sentences) and the tool calls
// themselves. The log shows the sentences as prose and the calls under them, quieter and indented:
//
//   Send answers down to the asking child; frame the first prompt.
//       Read 2 files, searched once and ran a command ›
//       Edited src/term_family.odin  +12 −3
//
// A run of two or more reads, searches or commands between two sentences folds into one summary
// line that opens in place. Every edit keeps its own line with its folder muted, the file name in
// the text colour and the changed line counts. While the agent works, the header carries the step
// in flight, so the list leaves it out.
//
// Each step's kind travels beside its label (`Store_Message.step_meta`, parallel to `steps`,
// possibly shorter). Steps saved before kinds existed, or arriving from an older daemon, have no
// kind: `step_meta_at` reads one from the label the way the old rail chose its icon.

Step_Kind :: enum u8 {
	Unknown,   // not recorded: read from the label (step_kind_guess)
	Narration, // the agent's own words between tool calls
	Read,
	Search,
	Command,
	Edit,
	Web,
	Other,     // any other tool (MCP, subagent launch, plan, …)
	Thinking,  // collapsible reasoning / extended thinking trace
}

Step_Meta :: struct {
	kind:      Step_Kind,
	add, del:  i32, // changed lines, edits only (0 = not known)
	status:    Step_Status, // Unknown / Running / Done / Failed / Denied
	exit_code: i32,
	has_exit:  bool,
}

// Stored as one short token per step: "n" "r" "s" "c" "w" "o" "t", edits "e" or "e+12-3", "" unknown.
// Additive status/exit suffix when known: ":r" (running), ":d" (done), ":f" (failed), ":x" (denied),
// optionally followed by ":<exit_code>" (e.g. "c:f:1", "e+12-3:d").
@(rodata)
STEP_KIND_CHAR := [Step_Kind]u8{
	.Unknown   = 0,
	.Narration = 'n',
	.Read      = 'r',
	.Search    = 's',
	.Command   = 'c',
	.Edit      = 'e',
	.Web       = 'w',
	.Other     = 'o',
	.Thinking  = 't',
}

@(rodata)
STEP_STATUS_CHAR := [Step_Status]u8{
	.Unknown = 0,
	.Running = 'r',
	.Done    = 'd',
	.Failed  = 'f',
	.Denied  = 'x',
}

step_meta_token :: proc(m: Step_Meta, buf: []u8) -> string {
	c := STEP_KIND_CHAR[m.kind]
	if c == 0 || len(buf) == 0 do return ""
	sb := strings.builder_from_bytes(buf)
	strings.write_byte(&sb, c)
	if m.kind == .Edit && (m.add > 0 || m.del > 0) {
		fmt.sbprintf(&sb, "+%d-%d", m.add, m.del)
	}
	sc := STEP_STATUS_CHAR[m.status]
	if sc != 0 || m.has_exit {
		strings.write_byte(&sb, ':')
		strings.write_byte(&sb, sc != 0 ? sc : 'd')
		if m.has_exit {
			fmt.sbprintf(&sb, ":%d", m.exit_code)
		}
	}
	return strings.to_string(sb)
}

step_meta_parse :: proc(s: string) -> Step_Meta {
	if len(s) == 0 do return {}
	for k in Step_Kind {
		if STEP_KIND_CHAR[k] != s[0] || k == .Unknown do continue
		m := Step_Meta{kind = k}
		rest := s[1:]
		if k == .Edit && len(rest) > 0 && rest[0] == '+' {
			rest = rest[1:]
			i := 0
			for i < len(rest) && rest[i] >= '0' && rest[i] <= '9' {
				m.add = m.add * 10 + i32(rest[i] - '0')
				i += 1
			}
			if i < len(rest) && rest[i] == '-' {
				i += 1
				for i < len(rest) && rest[i] >= '0' && rest[i] <= '9' {
					m.del = m.del * 10 + i32(rest[i] - '0')
					i += 1
				}
			}
			rest = rest[i:]
		}
		if len(rest) >= 2 && rest[0] == ':' {
			switch rest[1] {
			case 'r': m.status = .Running
			case 'd': m.status = .Done
			case 'f': m.status = .Failed
			case 'x': m.status = .Denied
			}
			if len(rest) >= 4 && rest[2] == ':' {
				ex := rest[3:]
				neg := false
				if len(ex) > 0 && ex[0] == '-' {
					neg = true
					ex = ex[1:]
				}
				val: i32 = 0
				digits := 0
				for j in 0 ..< len(ex) {
					if ex[j] < '0' || ex[j] > '9' do break
					val = val * 10 + i32(ex[j] - '0')
					digits += 1
				}
				if digits > 0 {
					m.exit_code = neg ? -val : val
					m.has_exit = true
				}
			}
		}
		return m
	}
	return {}
}

// Sets step `idx`'s kind, growing the parallel list with unknowns as needed.
msg_step_meta_set :: proc(m: ^Store_Message, idx: int, meta: Step_Meta) {
	if m == nil || idx < 0 do return
	if meta.kind == .Unknown && idx >= len(m.step_meta) do return
	for len(m.step_meta) <= idx do append(&m.step_meta, Step_Meta{})
	m.step_meta[idx] = meta
}

// Appends a step with its kind; false when it repeats the last step.
msg_step_append :: proc(m: ^Store_Message, label: string, meta: Step_Meta) -> bool {
	if len(label) == 0 do return false
	if len(m.steps) > 0 && m.steps[len(m.steps) - 1] == label do return false
	append(&m.steps, strings.clone(label))
	msg_step_meta_set(m, len(m.steps) - 1, meta)
	return true
}

// After steps were replaced wholesale (legacy repair, backfill): kinds no longer line up.
msg_step_meta_reset :: proc(m: ^Store_Message) {
	clear(&m.step_meta)
}

// The kind of step `i`: recorded, or read from its label.
step_meta_at :: proc(steps: []string, metas: []Step_Meta, i: int) -> Step_Meta {
	if i < len(metas) && metas[i].kind != .Unknown do return metas[i]
	if i < 0 || i >= len(steps) do return {}
	return Step_Meta{kind = step_kind_guess(steps[i])}
}

// A tool step's kind from its label (the drivers word labels alike: "Read x", "Run x", …).
// Never Narration: whatever comes through a tool path is a tool.
step_tool_kind_from_label :: proc(label: string) -> Step_Kind {
	l := label
	l = strings.trim_prefix(l, "Failed: ")
	l = strings.trim_prefix(l, "Denied: ")
	switch {
	case strings.has_prefix(l, "Edited ") || strings.has_prefix(l, "Wrote ") || strings.has_prefix(l, "Deleted ") || strings.has_prefix(l, "Moved "):
		return .Edit
	case strings.has_prefix(l, "Read ") || strings.has_prefix(l, "Viewed ") || strings.has_prefix(l, "List "):
		return .Read
	case strings.has_prefix(l, "Search ") || strings.has_prefix(l, "Find "):
		return .Search
	case strings.has_prefix(l, "Run ") || strings.has_prefix(l, "Using Bash"):
		return .Command
	case strings.has_prefix(l, "Fetch ") || strings.has_prefix(l, "Web search"):
		return .Web
	}
	return .Other
}

// Old steps carry no kind. Tool labels start with a verb the drivers use; what is left is either
// the agent's words or a command's own description ("Inspect private title helper"). Sentences end
// in punctuation or run long; command descriptions are short imperatives without it.
step_kind_guess :: proc(label: string) -> Step_Kind {
	k := step_tool_kind_from_label(label)
	if k != .Other do return k
	if strings.has_prefix(label, "Failed: ") || strings.has_prefix(label, "Denied: ") do return .Other
	if strings.has_prefix(label, "Using ") || strings.has_prefix(label, "Updated plan") || strings.has_prefix(label, "Subagent") || strings.contains(label, " · ") do return .Other
	t := strings.trim_right_space(label)
	if len(t) == 0 do return .Narration
	switch t[len(t) - 1] {
	case '.', '!', '?', ':', ')', '*':
		return .Narration
	}
	if len(t) > 80 do return .Narration
	return .Command
}

// ── Kinds from the agents' tool calls ─────────────────────────────────────────

@(private = "file")
wl_line_count :: proc(s: string) -> int {
	if len(s) == 0 do return 0
	n := strings.count(s, "\n")
	if s[len(s) - 1] != '\n' do n += 1
	return n
}

// Lines an edit adds and removes: the lines left once the shared first and last lines are set
// aside (Claude's Edit sends the old and new text of one region, context included).
wl_edit_counts :: proc(old_s, new_s: string) -> (add, del: int) {
	ol := strings.split_lines(old_s, context.temp_allocator)
	nl := strings.split_lines(new_s, context.temp_allocator)
	if len(old_s) == 0 do ol = nil
	if len(new_s) == 0 do nl = nil
	a, b := 0, 0
	for a < len(ol) && a < len(nl) && ol[a] == nl[a] do a += 1
	for b < len(ol) - a && b < len(nl) - a && ol[len(ol) - 1 - b] == nl[len(nl) - 1 - b] do b += 1
	return len(nl) - a - b, len(ol) - a - b
}

// The kind of a Claude tool call, with line counts for edits.
claude_tool_step_meta :: proc(name: string, input: json.Object, has_input: bool) -> Step_Meta {
	switch name {
	case "Bash", "BashOutput", "KillShell":
		return {kind = .Command}
	case "Read", "NotebookRead":
		return {kind = .Read}
	case "Grep", "Glob", "LS":
		return {kind = .Search}
	case "WebFetch", "WebSearch":
		return {kind = .Web}
	case "Edit":
		m := Step_Meta{kind = .Edit}
		if has_input {
			a, d := wl_edit_counts(json_obj_str(input, "old_string", ""), json_obj_str(input, "new_string", ""))
			m.add, m.del = i32(a), i32(d)
		}
		return m
	case "MultiEdit":
		m := Step_Meta{kind = .Edit}
		if has_input {
			if ev, ok := input["edits"].(json.Array); ok {
				for e in ev {
					eo := e.(json.Object) or_continue
					a, d := wl_edit_counts(json_obj_str(eo, "old_string", ""), json_obj_str(eo, "new_string", ""))
					m.add += i32(a)
					m.del += i32(d)
				}
			}
		}
		return m
	case "Write":
		m := Step_Meta{kind = .Edit}
		if has_input do m.add = i32(wl_line_count(json_obj_str(input, "content", "")))
		return m
	case "NotebookEdit":
		return {kind = .Edit}
	}
	return {kind = .Other}
}

// Whether a tool may leave something behind, here or in another app. A message can't be taken back
// after one (undo_send.odin), so a tool Diri doesn't know counts as yes, and so does every MCP tool.
claude_tool_acts :: proc(name: string) -> bool {
	switch name {
	case "Read", "NotebookRead", "Grep", "Glob", "LS", "LSP", "WebFetch", "WebSearch", "ToolSearch", "Skill",
	     "Agent", "Task", "TaskOutput", "TodoWrite", "TaskCreate", "TaskUpdate", "TaskGet", "TaskList",
	     "AskUserQuestion", "EnterPlanMode", "ExitPlanMode", "ListMcpResourcesTool", "ReadMcpResourceTool":
		return false
	}
	return true
}

// The kind of an ACP tool call (Gemini, agy, OpenCode, …) from its `kind`.
acp_kind_step_kind :: proc(kind: string) -> Step_Kind {
	switch kind {
	case "execute": return .Command
	case "read":    return .Read
	case "edit", "delete", "move": return .Edit
	case "search":  return .Search
	case "fetch":   return .Web
	}
	return .Other
}

// ── Layout ───────────────────────────────────────────────────────────────────

Wl_Item_Kind :: enum u8 {
	Sentence, // the agent's words
	Action,   // one tool call
	Group,    // two or more reads/searches/commands in a row
}

Wl_Item :: struct {
	kind:        Wl_Item_Kind,
	first, n:    int, // steps[first:first+n]
	under:       bool, // an action that follows a sentence (indented under it)
	reads, searches, runs, webs, others: int,
}

// The log's type: the agent's sentences one step under reply text in the secondary colour, tool
// calls at caption size in the muted colour. Space sits above a block only.
Wl_Spec :: struct {
	s_pt, s_lh:  f32,
	a_pt, a_lh:  f32,
	gap_block:   f32, // above a sentence that follows other items
	gap_actions: f32, // between a sentence and the first action under it
	gap_item:    f32, // between two actions
	indent:      f32, // actions under a sentence
}

wl_spec :: proc(tier: Size_Tier) -> Wl_Spec {
	sm := size_metrics(tier)
	s_pt := sm.body_pt - 0.5
	a_pt := sm.cap_pt
	return Wl_Spec{
		s_pt = s_pt, s_lh = f32(int(s_pt * 1.5 + 0.5)),
		a_pt = a_pt, a_lh = f32(int(a_pt * 1.5 + 0.5)),
		gap_block = 12, gap_actions = 2, gap_item = 2, indent = 16,
	}
}

WL_HEAD_H :: f32(26) // the "Worked for …" line, same box as before
WL_HEAD_GAP :: f32(4)
WL_MAX_LIST_H :: f32(312)
WL_MAX_LIST_OPEN_H :: f32(640) // more room when a tool inspector drawer or rich narration is open
WL_ICON_GUTTER :: f32(18)

wl_is_foldable :: proc(k: Step_Kind) -> bool {
	#partial switch k {
	case .Read, .Search, .Command, .Web, .Other: return true
	}
	return false
}

// Never fold running, failed, denied, edit, or thinking steps into a quiet group summary.
wl_is_foldable_step :: proc(label: string, m: Step_Meta) -> bool {
	if ask_label_stands(label) do return false // what the person decided is never folded away (ask_ui.odin)
	if !wl_is_foldable(m.kind) do return false
	if m.status == .Running || m.status == .Failed || m.status == .Denied do return false
	if strings.has_prefix(label, "Failed: ") || strings.has_prefix(label, "Denied: ") do return false
	return true
}

// Splits steps[:n] into sentences, actions and folded groups.
work_log_build :: proc(steps: []string, metas: []Step_Meta, out: ^[dynamic]Wl_Item) {
	_ = wl_build_items(steps, metas, out, 0)
}

// Like work_log_build, stopping early once `stop_after_nonempty` visible items are collected.
// Three non-empty items always exceed the fold threshold (2 * a_lh + gap_item), so a collapsed
// work log never needs to walk or wrap the rest of a long step list.
@(private = "file")
wl_build_items :: proc(steps: []string, metas: []Step_Meta, out: ^[dynamic]Wl_Item, stop_after_nonempty: int) -> bool {
	clear(out)
	i := 0
	n := len(steps)
	in_block := false // a sentence came before (actions indent under it)
	nonempty := 0
	for i < n {
		if subagent_record_kind(steps[i]) != 0 { // subagent records have their own rows (subagents.odin)
			i += 1
			continue
		}
		m := step_meta_at(steps, metas, i)
		if m.kind == .Narration {
			append(out, Wl_Item{kind = .Sentence, first = i, n = 1})
			in_block = true
			if len(strings.trim_space(steps[i])) > 0 {
				nonempty += 1
				if stop_after_nonempty > 0 && nonempty >= stop_after_nonempty do return true
			}
			i += 1
			continue
		}
		if !wl_is_foldable_step(steps[i], m) {
			append(out, Wl_Item{kind = .Action, first = i, n = 1, under = in_block})
			nonempty += 1
			if stop_after_nonempty > 0 && nonempty >= stop_after_nonempty do return true
			i += 1
			continue
		}
		it := Wl_Item{kind = .Group, first = i, under = in_block}
		j := i
		for j < n {
			if subagent_record_kind(steps[j]) != 0 do break
			jm := step_meta_at(steps, metas, j)
			if !wl_is_foldable_step(steps[j], jm) do break
			#partial switch jm.kind {
			case .Read:    it.reads += 1
			case .Search:  it.searches += 1
			case .Command: it.runs += 1
			case .Web:     it.webs += 1
			case:          it.others += 1
			}
			j += 1
		}
		it.n = j - i
		if it.n == 1 do it.kind = .Action
		append(out, it)
		nonempty += 1
		if stop_after_nonempty > 0 && nonempty >= stop_after_nonempty do return true
		i = j
	}
	return false
}

// "Read 2 files, searched once and ran a command"
wl_group_summary :: proc(it: Wl_Item, loc: Locale, buf: []u8) -> string {
	parts: [5]string
	np := 0
	add :: proc(parts: ^[5]string, np: ^int, n: int, one, many: string) {
		if n <= 0 do return
		parts[np^] = n == 1 ? one : fmt.tprintf(many, n)
		np^ += 1
	}
	add(&parts, &np, it.reads, tr(loc, .Wl_Read_One), tr(loc, .Wl_Read_N))
	add(&parts, &np, it.searches, tr(loc, .Wl_Search_One), tr(loc, .Wl_Search_N))
	add(&parts, &np, it.runs, tr(loc, .Wl_Ran_One), tr(loc, .Wl_Ran_N))
	add(&parts, &np, it.webs, tr(loc, .Wl_Web_One), tr(loc, .Wl_Web_N))
	add(&parts, &np, it.others, tr(loc, .Wl_Tool_One), tr(loc, .Wl_Tool_N))
	sb := strings.builder_from_bytes(buf)
	for p, k in parts[:np] {
		if k > 0 do strings.write_string(&sb, k == np - 1 ? tr(loc, .Wl_And) : tr(loc, .Wl_Comma))
		strings.write_string(&sb, p)
	}
	s := strings.to_string(sb)
	if len(s) > 0 && s[0] >= 'a' && s[0] <= 'z' do buf[0] -= 32 // sentence case
	return s
}

// Word-wrapped lines of a sentence (up to 8 lines), using text_fit_prefix + wrap_cache so strings
// over 128 bytes do not trigger repeated uncached CoreText shaping.
wl_wrap :: proc(text: string, w, pt: f32, out: ^[8]string) -> int {
	trimmed := strings.trim_space(text)
	if len(trimmed) == 0 do return 0
	wlines: [8]Wrapped_Line
	n := wrap_text_lines(trimmed, w, pt, .Regular, wlines[:])
	for i in 0 ..< n {
		out[i] = trimmed[wlines[i].start:wlines[i].end]
	}
	return n
}

// Open groups of one reply, by first step index.
Wl_Open :: [dynamic]int

wl_group_open :: proc(open: []int, first: int) -> bool {
	for f in open do if f == first do return true
	return false
}

// Height of the list for `items` (no header), including rich narration blocks and open tool drawers.
// When stop_after > 0, returns as soon as h > stop_after.
work_log_content_h :: proc(items: []Wl_Item, steps: []string, w: f32, sp: Wl_Spec, open: []int, a: Work_Log_Args = {}, stop_after: f32 = 0) -> f32 {
	h: f32 = 0
	prev_sentence := false
	nar_sm := Size_Metrics{body_pt = sp.s_pt, code_pt = max(11.0, sp.s_pt - 1.5), cap_pt = sp.a_pt}
	dummy_th: Theme
	for it, k in items {
		switch it.kind {
		case .Sentence:
			if k > 0 do h += sp.gap_block
			if rich, ok := wl_narration_rich(a, it.first); ok {
				h += words_layout_or_draw_metal(nil, rich, false, 0, 0, w, nar_sm, &dummy_th, false, "", "", -1, -1, true)
			} else {
				lines: [8]string
				h += f32(wl_wrap(steps[it.first], w, sp.s_pt, &lines)) * sp.s_lh
			}
			if stop_after > 0 && h > stop_after do return h
			prev_sentence = true
			continue
		case .Action, .Group:
			if k > 0 do h += prev_sentence ? sp.gap_actions : sp.gap_item
			h += sp.a_lh
			if it.kind == .Action && wl_step_is_open(a.open_steps, it.first) {
				if det, ok := wl_step_detail(a, it.first); ok {
					ax := it.under ? sp.indent : 0
					dw := max(80.0, w - ax - WL_ICON_GUTTER)
					h += tool_drawer_measure(det, dw, sp)
				}
			}
			if it.kind == .Group && wl_group_open(open, it.first) {
				for s in it.first ..< it.first + it.n {
					h += sp.gap_item + sp.a_lh
					if wl_step_is_open(a.open_steps, s) {
						if det, ok := wl_step_detail(a, s); ok {
							ax := (it.under ? sp.indent : 0) + 14.0
							dw := max(80.0, w - ax - WL_ICON_GUTTER)
							h += tool_drawer_measure(det, dw, sp)
						}
					}
					if stop_after > 0 && h > stop_after do return h
				}
			}
			if stop_after > 0 && h > stop_after do return h
		}
		prev_sentence = false
	}
	return h
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
wl_mix :: proc(a, b: Color, t: f32) -> Color {
	return Color{a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t}
}

// Text with a soft band of `hi` passing across it once: `phase` 0 → 1 carries the band from
// before the first letter to past the last. Thin clipped copies make the gradient.
draw_shimmer_text :: proc(dl: ^Draw_List, text: string, x, baseline, pt: f32, base, hi: Color, phase: f32, style: Font_Style = .Regular) -> f32 {
	w := draw_text(dl, text, x, baseline, pt, base, style)
	if phase <= 0 || phase >= 1 do return w
	band: f32 = 110
	cx := x - band * 0.5 + (w + band) * phase
	SL :: 24
	old := dl.clip
	for i in 0 ..< SL {
		t := (f32(i) + 0.5) / SL
		d := t - 0.5
		a := 0.9 * (1 - 4 * d * d) * (1 - 4 * d * d) // smooth bump, 0 at the band's edges
		r := Rect{cx - band * 0.5 + band * f32(i) / SL, baseline - pt * 1.2, band / SL + 0.05, pt * 1.6}
		if old.w > 0 || old.h > 0 {
			x0, y0 := max(r.x, old.x), max(r.y, old.y)
			x1, y1 := min(r.x + r.w, old.x + old.w), min(r.y + r.h, old.y + old.h)
			if x1 <= x0 || y1 <= y0 do continue
			r = Rect{x0, y0, x1 - x0, y1 - y0}
		}
		dl.clip = r
		draw_text(dl, text, x, baseline, pt, wl_mix(base, hi, a), style)
	}
	dl.clip = old
	return w
}

wl_counts_colors :: proc(th: ^Theme) -> (green, red: Color) {
	if c := theme_skin(th).danger; c[3] > 0.01 do return skin_panel_tone(th, th.status_active), skin_panel_tone(th, c) // skin_blades.odin
	if th.dark do return rgba_hex(0x6FBF8E), rgba_hex(0xD9787A)
	return rgba_hex(0x2F8A55), rgba_hex(0xB4474A)
}

wl_step_icon :: proc(m: Step_Meta, label: string) -> (icon: UI_Icon, is_err: bool) {
	if m.status == .Failed || m.status == .Denied || strings.has_prefix(label, "Failed: ") || strings.has_prefix(label, "Denied: ") {
		return .Alert_Circle, true
	}
	switch m.kind {
	case .Command:  return .Terminal_Square, false
	case .Read:     return .File_06, false
	case .Edit:     return .Edit_03, false
	case .Search:   return .Search_Md, false
	case .Web:      return .Globe_02, false
	case .Thinking: return .Lightbulb_02, false
	case .Other, .Unknown, .Narration:
	}
	if ask_label_stands(label) do return .Message_Chat_Circle, false
	return .Code_Brackets, false
}

wl_step_is_open :: proc(open_steps: []int, idx: int) -> bool {
	for s in open_steps do if s == idx do return true
	return false
}

wl_step_real_idx :: proc(a: Work_Log_Args, idx: int) -> int {
	if idx >= 0 && idx < len(a.src_map) do return a.src_map[idx]
	return idx
}

wl_step_detail :: proc(a: Work_Log_Args, idx: int) -> (Tool_Detail, bool) {
	if len(a.thread_id) == 0 || a.msg_idx < 0 do return {}, false
	real := wl_step_real_idx(a, idx)
	d, ok := tool_detail_get(a.thread_id, a.msg_idx, real)
	if !ok || !tool_detail_has_body(d) do return {}, false
	return d, true
}

wl_narration_rich :: proc(a: Work_Log_Args, idx: int) -> (string, bool) {
	if len(a.thread_id) == 0 || a.msg_idx < 0 do return "", false
	real := wl_step_real_idx(a, idx)
	d, ok := tool_detail_get(a.thread_id, a.msg_idx, real)
	if !ok || d.kind != .Narration || len(d.output) == 0 do return "", false
	return d.output, true
}

wl_has_rich_narration :: proc(items: []Wl_Item, a: Work_Log_Args) -> bool {
	if len(a.thread_id) == 0 || a.msg_idx < 0 do return false
	for it in items {
		if it.kind == .Sentence {
			if _, ok := wl_narration_rich(a, it.first); ok do return true
		}
	}
	return false
}

// Single-weight per-kind icon, then "Edited " muted, "src/" muted, "main.odin" in primary ink,
// "+12 −3" or "exit 1", and a quiet disclosure chevron when inspectable.
@(private = "file")
wl_draw_action :: proc(dl: ^Draw_List, label: string, m: Step_Meta, x, top, max_w: f32, sp: Wl_Spec, th: ^Theme, inspectable := false, expanded := false, hov := false) {
	r := Rect{x, top, max(0, max_w), sp.a_lh}
	bl := top + sp.a_lh * 0.5 + sp.a_pt * 0.35
	mid_y := top + sp.a_lh * 0.5
	old := clip_push(dl, r)
	defer dl.clip = old

	// Subtle row hover fill for inspectable steps.
	if inspectable && hov {
		draw_rect(dl, Rect{x - 3, top, max_w + 3, sp.a_lh}, th.hover_fill, 4.0)
	}

	is_running := m.status == .Running
	show_chev := inspectable && (hov || expanded || is_running)
	icon, is_err := wl_step_icon(m, label)
	_, red := wl_counts_colors(th)
	icon_col := is_err ? red : (is_running ? th.status_active : (hov || expanded ? th.text_secondary : th.text_muted))
	draw_ui_icon(dl, icon, x + 6, mid_y, 11.5, icon_col)

	tx := x + WL_ICON_GUTTER
	chev_reserve: f32 = inspectable ? 18.0 : 0.0
	avail_w := max(20.0, max_w - WL_ICON_GUTTER - chev_reserve)
	l := label

	if is_err {
		ex_w: f32 = 0
		ex_txt := ""
		if m.has_exit && m.exit_code != 0 {
			ex_txt = fmt.tprintf("exit %d", m.exit_code)
			ex_w = measure_text(ex_txt, sp.a_pt - 0.5, .Mono) + 10.0
		}
		lw := min(measure_text(l, sp.a_pt), max(20.0, avail_w - ex_w))
		draw_text_ellipsized(dl, l, tx, Rect{tx, top, lw + 1, sp.a_lh}, lw + 1, sp.a_pt, hov ? th.text : th.text_secondary)
		tx += lw
		if len(ex_txt) > 0 {
			tx += 8.0
			tx += draw_text(dl, ex_txt, tx, bl, sp.a_pt - 0.5, red, .Mono)
		}
		if show_chev {
			draw_ui_icon(dl, expanded ? .Chevron_Down : .Chevron_Right, tx + 9, mid_y, 10, hov ? th.text : th.text_muted)
		}
		return
	}

	#partial switch m.kind {
	case .Read, .Edit:
		sp_i := strings.index_byte(l, ' ')
		if sp_i <= 0 do break
		verb, path := l[:sp_i + 1], l[sp_i + 1:]
		if strings.index_byte(path, ' ') >= 0 && m.kind == .Read do break // "Read file", a title
		tx += draw_text(dl, verb, tx, bl, sp.a_pt, hov || is_running ? th.text_secondary : th.text_muted)
		dir, base := "", path
		if i := strings.last_index_byte(path, '/'); i >= 0 do dir, base = path[:i + 1], path[i + 1:]
		cpt := sp.a_pt - 0.5
		add_s := m.kind == .Edit && m.add > 0 ? fmt.tprintf("+%d", m.add) : ""
		del_s := m.kind == .Edit && m.del > 0 ? fmt.tprintf("−%d", m.del) : ""
		room := x + max_w - chev_reserve - tx
		if len(add_s) + len(del_s) > 0 do room -= 11 + measure_text(add_s, cpt) + measure_text(del_s, cpt)
		// Too long: the folder gives way first, then the name, each with "…" where it is cut.
		bw := min(measure_text(base, sp.a_pt), max(20, room))
		dw := min(measure_text(dir, sp.a_pt), max(0, room - bw))
		if dw >= 14 do tx += draw_text_ellipsized(dl, dir, tx, Rect{tx, top, dw + 1, sp.a_lh}, dw + 1, sp.a_pt, th.text_muted)
		tx += draw_text_ellipsized(dl, base, tx, Rect{tx, top, bw + 1, sp.a_lh}, bw + 1, sp.a_pt, th.text)
		if len(add_s) + len(del_s) > 0 {
			green, red_c := wl_counts_colors(th)
			tx += 7
			if len(add_s) > 0 do tx += draw_text(dl, add_s, tx, bl, cpt, green) + 4
			if len(del_s) > 0 do tx += draw_text(dl, del_s, tx, bl, cpt, red_c)
		}
		if show_chev {
			draw_ui_icon(dl, expanded ? .Chevron_Down : .Chevron_Right, tx + 9, mid_y, 10, hov ? th.text : th.text_muted)
		}
		return
	case .Thinking:
		lw := min(measure_text(l, sp.a_pt), avail_w)
		draw_text_ellipsized(dl, l, tx, Rect{tx, top, lw + 1, sp.a_lh}, lw + 1, sp.a_pt, hov || expanded ? th.text_secondary : th.text_muted)
		tx += lw
		if inspectable {
			draw_ui_icon(dl, expanded ? .Chevron_Down : .Chevron_Right, tx + 9, mid_y, 10, hov ? th.text : th.text_muted)
		}
		return
	}

	lw := min(measure_text(l, sp.a_pt), avail_w)
	draw_text_ellipsized(dl, l, tx, Rect{tx, top, lw + 1, sp.a_lh}, lw + 1, sp.a_pt, hov || expanded || is_running ? th.text_secondary : th.text_muted)
	tx += lw
	if show_chev {
		draw_ui_icon(dl, expanded ? .Chevron_Down : .Chevron_Right, tx + 9, mid_y, 10, hov ? th.text : th.text_muted)
	}
}

Work_Log_Hit_Kind :: enum u8 {
	Group,
	Step,
}

Work_Log_Hit :: struct {
	kind:  Work_Log_Hit_Kind,
	key:   u64, // subagent_msg_key(thread, msg)
	first: int, // group's first step, or individual step index
	r:     Rect,
}

g_work_log_hits: [96]Work_Log_Hit
g_work_log_hit_count: int

// Clicking a group's summary line opens or closes it; clicking an inspectable step toggles its drawer.
work_log_handle_click :: proc(x, y: f32) -> bool {
	for i in 0 ..< g_work_log_hit_count {
		h := g_work_log_hits[i]
		if !rect_contains(h.r, x, y) do continue
		sm := sub_slot(h.key, true)
		list := h.kind == .Step ? &sm.open_steps : &sm.open_groups
		for f, k in list^ {
			if f == h.first {
				ordered_remove(list, k)
				sm.rev += 1
				return true
			}
		}
		append(list, h.first)
		sm.rev += 1
		return true
	}
	return false
}

WL_SWEEP_S :: f32(1.1) // the shimmer passes once over a new step in flight

Work_Log_Args :: struct {
	worked_secs: int,
	running:     bool,
	expanded:    bool,
	scroll_y:    f32,
	live_label:  string, // the step in flight, worded for the header (agent_activity.odin)
	live_meta:   string, // elapsed run time
	show_loader: bool,   // false when the reply logo already sits beside it (msg_header.odin)
	locale:      Locale,
	still:       bool,   // Reduce Motion: no sweep
	// Optional structured tool inspection context (tool_details.odin / tool_inspector.odin)
	thread_id:   string,
	msg_idx:     int,
	cwd:         string,
	open_steps:  []int,
	src_map:     []int,
	folds:       bool,   // only its line: what opens under it is drawn by turn_open_draw (turn_pages.odin)
	head:        string, // the line's words, when not "Worked for"
}

Work_Log_Out :: struct {
	toggle_r:     Rect, // zero when there is nothing to fold
	list_r:       Rect,
	max_scroll_y: f32,
	content_h:    f32,
	animating:    bool, // the sweep wants frames
}

// The list's steps: while the agent works its newest step is in the header instead.
work_log_list_steps :: proc(steps: []string, running: bool) -> []string {
	if running && len(steps) > 0 do return steps[:len(steps) - 1]
	return steps
}

// Keeps the step in flight visible in the list when it has a live Tool_Detail (so the user
// can expand and watch streaming output) or is already expanded; otherwise the header carries it.
work_log_list_steps_for :: proc(steps: []string, metas: []Step_Meta, a: Work_Log_Args) -> []string {
	if !a.running || len(steps) == 0 do return steps
	last := len(steps) - 1
	if wl_step_is_open(a.open_steps, last) do return steps
	if _, ok := wl_step_detail(a, last); ok do return steps
	if last < len(metas) && metas[last].status == .Running && len(a.thread_id) > 0 && a.msg_idx >= 0 do return steps
	return steps[:last]
}

// Total height for the reply (header + open list), and whether the list is shown at all.
// T3 Code's rule: fold only when folding hides real content, so a one-line log stays open.
measure_work_log :: proc(steps: []string, metas: []Step_Meta, w: f32, a: Work_Log_Args, tier: Size_Tier, open: []int) -> (total_h, content_h: f32, foldable: bool) {
	list := work_log_list_steps_for(steps, metas, a)
	if len(list) == 0 do return WL_HEAD_H, 0, false
	if a.folds do return WL_HEAD_H, 0, true
	sp := wl_spec(tier)
	fold_limit := sp.a_lh * 2 + sp.gap_item
	items := make([dynamic]Wl_Item, context.temp_allocator)
	if wl_build_items(list, metas, &items, a.expanded ? 0 : 3) {
		return WL_HEAD_H, fold_limit + 1, true
	}
	content_h = work_log_content_h(items[:], list, wl_text_w(w, items[:], sp), sp, open, a, a.expanded ? 0 : fold_limit)
	foldable = content_h > fold_limit
	shown := !foldable || a.expanded
	if !shown do return WL_HEAD_H, content_h, foldable
	max_h := (len(a.open_steps) > 0 || wl_has_rich_narration(items[:], a)) ? WL_MAX_LIST_OPEN_H : WL_MAX_LIST_H
	return WL_HEAD_H + WL_HEAD_GAP + min(content_h, max_h), content_h, foldable
}

// Sentences wrap to the column; actions keep one line each.
@(private = "file")
wl_text_w :: proc(w: f32, items: []Wl_Item, sp: Wl_Spec) -> f32 {
	return max(60, w - 10)
}

draw_work_log :: proc(
	dl: ^Draw_List,
	r: Rect,
	steps: []string,
	metas: []Step_Meta,
	a: Work_Log_Args,
	sm: ^Subagent_Msg, // per-reply UI state (open groups, sweep, scroll follow); nil = static
	key: u64,
	phase_sec: f64,
	th: ^Theme,
	tier: Size_Tier,
	mx, my: f32,
	blocked: bool,
	sa: ^Scroll_Area = nil,
) -> (out: Work_Log_Out) {
	sp := wl_spec(tier)
	open: []int = sm != nil ? sm.open_groups[:] : nil
	a_eff := a
	if len(a_eff.open_steps) == 0 && sm != nil do a_eff.open_steps = sm.open_steps[:]
	if len(a_eff.src_map) == 0 && sm != nil && len(sm.parent_src) > 0 do a_eff.src_map = sm.parent_src[:]
	list := work_log_list_steps_for(steps, metas, a_eff)
	fold_limit := sp.a_lh * 2 + sp.gap_item
	items := make([dynamic]Wl_Item, context.temp_allocator)
	tw := wl_text_w(r.w, nil, sp)
	capped := !a.folds && len(list) > 0 && wl_build_items(list, metas, &items, a_eff.expanded ? 0 : 3)
	content_h: f32 = 0
	foldable := capped || a.folds && len(list) > 0
	if !foldable && len(list) > 0 {
		content_h = work_log_content_h(items[:], list, tw, sp, open, a_eff, a_eff.expanded ? 0 : fold_limit)
		foldable = content_h > fold_limit
	}
	shown := !a.folds && len(list) > 0 && (!foldable || a_eff.expanded)
	out.content_h = content_h

	// ── Header: the step in flight (or "Worked for 6m 2s"), the run time, the chevron.
	hpt := sp.a_pt + 0.5
	lbuf: [48]u8
	label := ""
	if a.running {
		label = a.live_label
		if len(label) == 0 && len(steps) > 0 do label = steps[len(steps) - 1]
		if len(label) == 0 do label = "Working"
	} else if len(a.head) > 0 {
		label = a.head
	} else {
		label = format_worked_duration(a.worked_secs, lbuf[:])
	}
	mbuf: [48]u8
	meta := a.running && len(a.live_meta) > 0 ? fmt.bprintf(mbuf[:], "· %s", a.live_meta) : ""
	mw := len(meta) > 0 ? measure_text(meta, hpt - 0.5) + 6 : 0
	lead_w: f32 = a.running && a.show_loader ? 18 : 0
	chev_w: f32 = foldable ? 22 : 4
	lw := min(measure_text(label, hpt), max(0, r.w - lead_w - mw - chev_w))
	head := Rect{r.x, r.y, min(r.w, lead_w + lw + mw + chev_w), WL_HEAD_H}
	if foldable do out.toggle_r = Rect{head.x, head.y, max(44, head.w), head.h}
	hov := foldable && !blocked && rect_contains(out.toggle_r, mx, my)
	tx := r.x
	if a.running && a.show_loader {
		draw_working_mark(dl, tx + 6, head.y + head.h * 0.5, phase_sec, th.text_secondary)
		tx += 18
	}
	lcol := hov ? th.text : th.text_secondary
	bl := head.y + head.h * 0.5 + hpt * 0.35
	// A new step in flight gets one pass of the shimmer; then it rests (idle_ticks.odin: no loop).
	sweep: f32 = 0
	if a.running && sm != nil && !a.still {
		if sm.live_n != len(steps) {
			sm.live_n = len(steps)
			sm.live_t = phase_sec
		}
		sweep = f32(phase_sec - sm.live_t) / WL_SWEEP_S
		if sweep > 0 && sweep < 1 do out.animating = true
	}
	{
		old := clip_push(dl, Rect{tx, head.y, lw + 1, head.h})
		if out.animating {
			draw_shimmer_text(dl, label, tx, bl, hpt, lcol, th.text, sweep)
		} else {
			draw_text(dl, label, tx, bl, hpt, lcol)
		}
		dl.clip = old
		if measure_text(label, hpt) > lw + 0.5 do draw_text_ellipsized(dl, label, tx, head, lw + 1, hpt, lcol)
	}
	cx := tx + lw + 6
	if len(meta) > 0 {
		draw_text(dl, meta, cx, bl, hpt - 0.5, th.text_muted)
		cx += mw
	}
	if foldable {
		draw_ui_icon(dl, a.expanded ? .Chevron_Down : .Chevron_Right, cx + 6, head.y + head.h * 0.5, 11, hov ? th.text : th.text_muted)
	}
	if !shown do return

	// ── The list, in a bounded scroll viewport for long runs.
	max_h := (len(a_eff.open_steps) > 0 || wl_has_rich_narration(items[:], a_eff)) ? WL_MAX_LIST_OPEN_H : WL_MAX_LIST_H
	vis_h := min(content_h, max_h)
	out.max_scroll_y = max(0, content_h - vis_h)
	sy := clamp(a_eff.scroll_y, 0, out.max_scroll_y)
	out.list_r = Rect{r.x, r.y + WL_HEAD_H + WL_HEAD_GAP, r.w, vis_h}
	old := clip_push(dl, out.list_r)
	defer dl.clip = old
	old_fade := scroll_fade_push(dl, out.list_r, sy, content_h)
	defer dl.fade = old_fade

	draw_step_row :: proc(
		dl: ^Draw_List, list: []string, metas: []Step_Meta, sidx: int,
		ax, aw: f32, y: ^f32, sp: Wl_Spec, a_eff: Work_Log_Args,
		sm: ^Subagent_Msg, key: u64, list_r: Rect,
		th: ^Theme, mx, my: f32, blocked: bool, phase_sec: f64,
	) {
		det, has_det := wl_step_detail(a_eff, sidx)
		is_exp := has_det && wl_step_is_open(a_eff.open_steps, sidx)
		row := Rect{ax - 3, y^, aw + 3, sp.a_lh}
		vis := y^ + sp.a_lh >= list_r.y - 4 && y^ <= list_r.y + list_r.h + 4
		shov := has_det && !blocked && rect_contains(row, mx, my) && rect_contains(list_r, mx, my)
		if vis {
			wl_draw_action(dl, list[sidx], step_meta_at(list, metas, sidx), ax, y^, aw, sp, th, has_det, is_exp, shov)
		}
		if has_det && sm != nil && g_work_log_hit_count < len(g_work_log_hits) && vis {
			y0, y1 := max(row.y, list_r.y), min(row.y + row.h, list_r.y + list_r.h)
			if y1 > y0 {
				g_work_log_hits[g_work_log_hit_count] = Work_Log_Hit{kind = .Step, key = key, first = sidx, r = Rect{row.x, y0, row.w, y1 - y0}}
				g_work_log_hit_count += 1
			}
		}
		y^ += sp.a_lh
		if is_exp {
			dx := ax + WL_ICON_GUTTER
			dw := max(80.0, aw - WL_ICON_GUTTER)
			dh := tool_drawer_measure(det, dw, sp)
			if dh > 0 {
				if y^ + dh >= list_r.y - 4 && y^ <= list_r.y + list_r.h + 4 {
					tool_drawer_draw(dl, Rect{dx, y^, dw, dh}, det, a_eff.thread_id, a_eff.cwd, sp, th, mx, my, blocked, list_r, phase_sec)
				}
				y^ += dh
			}
		}
	}

	y := out.list_r.y - sy
	prev_sentence := false
	sbuf: [160]u8
	nar_sm := Size_Metrics{body_pt = sp.s_pt, code_pt = max(11.0, sp.s_pt - 1.5), cap_pt = sp.a_pt}
	nar_th := th^
	nar_th.text = th.text_secondary
	draw_items: for it, k in items {
		if y > out.list_r.y + out.list_r.h + 4 do break draw_items
		switch it.kind {
		case .Sentence:
			if k > 0 do y += sp.gap_block
			if y > out.list_r.y + out.list_r.h + 4 do break draw_items
			if rich, ok := wl_narration_rich(a_eff, it.first); ok {
				y += words_layout_or_draw_metal(dl, rich, false, r.x, y, tw, nar_sm, &nar_th, false, tr(a.locale, .Copy_Code), tr(a.locale, .Copied_Code), mx, my, blocked || !rect_contains(out.list_r, mx, my))
			} else {
				lines: [8]string
				n := wl_wrap(list[it.first], tw, sp.s_pt, &lines)
				for ln in lines[:n] {
					if y + sp.s_lh >= out.list_r.y - 4 && y <= out.list_r.y + out.list_r.h + 4 {
						draw_text(dl, ln, r.x, y + sp.s_lh * 0.5 + sp.s_pt * 0.35, sp.s_pt, th.text_secondary)
					}
					y += sp.s_lh
				}
			}
			prev_sentence = true
			continue
		case .Action, .Group:
			if k > 0 do y += prev_sentence ? sp.gap_actions : sp.gap_item
		}
		prev_sentence = false
		ax := r.x + (it.under ? sp.indent : 0)
		aw := r.x + r.w - ax - 8
		if it.kind == .Action {
			draw_step_row(dl, list, metas, it.first, ax, aw, &y, sp, a_eff, sm, key, out.list_r, th, mx, my, blocked, phase_sec)
			continue
		}
		// Group: the summary line, and its steps when open.
		visible := y + sp.a_lh >= out.list_r.y - 4 && y <= out.list_r.y + out.list_r.h + 4
		is_open := wl_group_open(open, it.first)
		if visible {
			summary := wl_group_summary(it, a.locale, sbuf[:])
			sw := min(measure_text(summary, sp.a_pt), max(0, aw - 20))
			row := Rect{ax - 4, y, sw + 30, sp.a_lh}
			ghov := !blocked && rect_contains(row, mx, my) && rect_contains(out.list_r, mx, my)
			col := ghov ? th.text_secondary : th.text_muted
			draw_text_ellipsized(dl, summary, ax, Rect{ax, y, sw + 1, sp.a_lh}, sw + 1, sp.a_pt, col)
			draw_ui_icon(dl, is_open ? .Chevron_Down : .Chevron_Right, ax + sw + 9, y + sp.a_lh * 0.5, 10, col)
			if sm != nil && g_work_log_hit_count < len(g_work_log_hits) {
				hr := row
				// Only the part inside the viewport takes clicks.
				y0, y1 := max(hr.y, out.list_r.y), min(hr.y + hr.h, out.list_r.y + out.list_r.h)
				if y1 > y0 {
					g_work_log_hits[g_work_log_hit_count] = Work_Log_Hit{kind = .Group, key = key, first = it.first, r = Rect{hr.x, y0, hr.w, y1 - y0}}
					g_work_log_hit_count += 1
				}
			}
		}
		y += sp.a_lh
		if is_open {
			for s in it.first ..< it.first + it.n {
				y += sp.gap_item
				if y > out.list_r.y + out.list_r.h + 4 do break draw_items
				draw_step_row(dl, list, metas, s, ax + 14, aw - 14, &y, sp, a_eff, sm, key, out.list_r, th, mx, my, blocked, phase_sec)
			}
		}
	}
	if sa != nil {
		dl.fade = old_fade // the scrollbar stays crisp
		sa.offset = sy
		sa.content_h = content_h
		if draw_overlay_scrollbar(dl, out.list_r, sa, mx, my, th, g_subagents.dt) do diri_os_request_render_after(16)
	}
	return
}

// A key for one reply's metas, mixed into the chat height cache: a kind arriving after its label
// changes the layout.
step_meta_hash :: proc(metas: []Step_Meta) -> u64 {
	if len(metas) == 0 do return 0
	return text_hash(string(([^]u8)(raw_data(metas))[:len(metas) * size_of(Step_Meta)]))
}
