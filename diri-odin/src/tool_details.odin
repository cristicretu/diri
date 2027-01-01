package diri

// ── Structured tool-call details & sidecar store ─────────────────────────────
//
// `Store_Message.steps` stays a light list of one-line labels in state.json so
// session lists load fast. Rich tool payloads — full unclipped shell commands,
// stdout/stderr output, exit codes, full file paths, inline edit diffs, read
// excerpts, grep matches, MCP JSON arguments/results, and reasoning text — live
// here, persisted per thread in `<data_dir>/tool-details/<thread>.json` and
// streamed live from the daemon as additive `{"ev":"tool_detail", ...}` frames.

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"

TOOL_DETAIL_MAX_OUTPUT   :: 32 * 1024
TOOL_DETAIL_MAX_TEXT     :: 16 * 1024
TOOL_DETAIL_MAX_CMD      :: 8 * 1024
TOOL_DETAIL_MAX_IMAGES   :: 12
TOOL_DETAIL_MAX_IMG_B64  :: 4 * 1024 * 1024
TOOL_DETAIL_MAX_PER_FILE :: 256
TOOL_DETAIL_WIRE_CAP     :: 64 * 1024

Step_Status :: enum u8 {
	Unknown,
	Running,
	Done,
	Failed,
	Denied,
}

Tool_Detail :: struct {
	msg_idx:          int,
	step_idx:         int,
	tool_id:          string,
	tool_name:        string, // "Bash", "Edit", "Read", "Grep", "mcp__...", "Thinking"
	kind:             Step_Kind,
	status:           Step_Status,
	command:          string, // full command or formatted args/JSON
	file_path:        string, // full path (not truncated to 2 components)
	line_start:       i32,
	line_end:         i32,
	pattern:          string, // Grep/Glob/WebSearch pattern or query
	url:              string, // WebFetch URL
	old_text:         string, // Edit old_string
	new_text:         string, // Edit new_string or Write content
	diff_text:        string, // Unified diff text when supplied directly
	output:           string, // stdout/stderr, excerpt, search matches, MCP result, or reasoning
	output_truncated: bool,
	exit_code:        i32,
	has_exit:         bool,
	add, del:         i32,
	duration_ms:      i64,
	started_ms:       i64, // unix ms it began; with duration_ms, how long a step ran (turn_pages.odin)
	images:           [dynamic]string, // local paths of its pictures and videos (step_media.odin)
}

Thread_Tool_Details :: struct {
	loaded:  bool,
	dirty:   bool,
	version: u64, // of its last change (td_changed_locked)
	msg_ver: map[int]u64, // the same for each message changed since the app started
	used:    time.Tick, // last read or written: the service lets go of what rests (tool_details_rest)
	unread:  time.Tick, // since when its file can't be read
	items:   [dynamic]Tool_Detail,
}

Tool_Diff_Line_Kind :: enum u8 {
	Context,
	Add,
	Del,
	Hunk,
}

Tool_Diff_Line :: struct {
	kind:   Tool_Diff_Line_Kind,
	old_no: i32,
	new_no: i32,
	text:   string,
}

g_tool_details: map[string]^Thread_Tool_Details
g_tool_details_mu: sync.Mutex
g_tool_details_dir_override: string // non-empty in tests
g_tool_details_rev: u64 = 1

@(private = "file")
td_heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

tool_detail_free :: proc(d: ^Tool_Detail, allocator := context.allocator) {
	delete(d.tool_id, allocator)
	delete(d.tool_name, allocator)
	delete(d.command, allocator)
	delete(d.file_path, allocator)
	delete(d.pattern, allocator)
	delete(d.url, allocator)
	delete(d.old_text, allocator)
	delete(d.new_text, allocator)
	delete(d.diff_text, allocator)
	delete(d.output, allocator)
	for img in d.images do delete(img, allocator)
	delete(d.images)
	d^ = {}
}

// Decodes a base64 image from a tool_result and caches it under `<data_dir>/tool-images/<hash>.<ext>`.
tool_save_base64_image :: proc(media_type, b64: string, allocator := context.temp_allocator) -> string {
	if len(b64) == 0 || len(b64) > TOOL_DETAIL_MAX_IMG_B64 do return ""
	ext := "png"
	low := strings.to_lower(media_type, context.temp_allocator)
	switch {
	case strings.contains(low, "jpeg") || strings.contains(low, "jpg"): ext = "jpg"
	case strings.contains(low, "webp"): ext = "webp"
	case strings.contains(low, "gif"):  ext = "gif"
	}
	decoded, derr := base64.decode(b64, allocator = context.temp_allocator)
	if derr != nil || len(decoded) < 16 do return ""
	dir := fmt.tprintf("%s/tool-images", diri_data_dir(context.temp_allocator))
	if len(g_tool_details_dir_override) > 0 do dir = fmt.tprintf("%s/images", g_tool_details_dir_override)
	if !os.exists(dir) do _ = os.make_directory(dir)
	h := hash.fnv64a(decoded)
	path := fmt.aprintf("%s/ti-%016x.%s", dir, h, ext, allocator = allocator)
	if !os.exists(path) {
		if os.write_entire_file(path, decoded) != nil do return ""
	}
	return path
}

@(private = "file")
td_clip_utf8 :: proc(s: string, cap: int) -> (string, bool) {
	if len(s) <= cap do return s, false
	k := cap
	for k > 0 && (s[k] & 0xC0) == 0x80 do k -= 1
	return s[:k], true
}

@(private = "file")
td_tail_utf8 :: proc(s: string, cap: int) -> (string, bool) {
	if len(s) <= cap do return s, false
	start := len(s) - cap
	for start < len(s) && (s[start] & 0xC0) == 0x80 do start += 1
	if nl := strings.index_byte(s[start:], '\n'); nl >= 0 && start + nl + 1 < len(s) {
		start += nl + 1
	}
	return s[start:], true
}

// Strips ANSI CSI/OSC escapes, resolves carriage-return overwrites, expands tabs,
// and detects a leading "Exit code N" line from Claude Bash error outputs.
tool_output_clean :: proc(raw: string, allocator := context.temp_allocator) -> (cleaned: string, truncated: bool, exit_code: i32, has_exit: bool) {
	if len(raw) == 0 do return "", false, 0, false
	body, tail_cut := td_tail_utf8(raw, TOOL_DETAIL_MAX_OUTPUT)
	truncated = tail_cut

	// Pass 1: strip ANSI escapes & control chars into temp buffer.
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	i := 0
	for i < len(body) {
		c := body[i]
		if c == 0x1b {
			if i + 1 < len(body) {
				n := body[i + 1]
				if n == '[' { // CSI: ESC [ params final
					i += 2
					for i < len(body) && !(body[i] >= 0x40 && body[i] <= 0x7e) do i += 1
					if i < len(body) do i += 1
					continue
				}
				if n == ']' { // OSC: ESC ] ... (BEL or ESC \)
					i += 2
					for i < len(body) {
						if body[i] == 0x07 { i += 1; break }
						if body[i] == 0x1b && i + 1 < len(body) && body[i + 1] == '\\' { i += 2; break }
						i += 1
					}
					continue
				}
				if n == '(' || n == ')' {
					i = min(len(body), i + 3)
				} else {
					i += 2
				}
				for i < len(body) && body[i] & 0xc0 == 0x80 do i += 1 // never half a character
				continue
			}
			i += 1
			continue
		}
		if c == '\t' {
			strings.write_string(&sb, "    ")
		} else if c == '\n' || c == '\r' || c >= 0x20 {
			if c != 0x7f do strings.write_byte(&sb, c)
		}
		i += 1
	}

	// Pass 2: resolve \r overwrites per line and trim leading/trailing blank lines.
	raw_lines := strings.split_lines(strings.to_string(sb), context.temp_allocator)
	lines := make([dynamic]string, 0, len(raw_lines), context.temp_allocator)
	for ln in raw_lines {
		cur := ln
		if strings.index_byte(cur, '\r') >= 0 {
			parts := strings.split(cur, "\r", context.temp_allocator)
			cur = ""
			#reverse for p in parts {
				if len(p) > 0 {
					cur = p
					break
				}
			}
		}
		append(&lines, cur)
	}
	first := 0
	for first < len(lines) && len(strings.trim_space(lines[first])) == 0 do first += 1
	last := len(lines)
	for last > first && len(strings.trim_space(lines[last - 1])) == 0 do last -= 1

	// Detect leading "Exit code N" when output was not truncated from the top.
	if !truncated && first < last {
		t0 := strings.trim_space(lines[first])
		if strings.has_prefix(t0, "Exit code ") {
			if n, ok := strconv.parse_int(strings.trim_space(t0[len("Exit code "):])); ok {
				exit_code = i32(n)
				has_exit = true
				first += 1
				for first < last && len(strings.trim_space(lines[first])) == 0 do first += 1
			}
		}
	}

	out: strings.Builder
	strings.builder_init(&out, allocator)
	for li in first ..< last {
		if li > first do strings.write_byte(&out, '\n')
		strings.write_string(&out, lines[li])
	}
	return strings.to_string(out), truncated, exit_code, has_exit
}

// Builds a bounded inline unified diff from old_text/new_text (or parses diff_text).
tool_build_diff_lines :: proc(old_s, new_s, diff_text: string, allocator := context.temp_allocator) -> []Tool_Diff_Line {
	out := make([dynamic]Tool_Diff_Line, 0, 32, allocator)
	if len(diff_text) > 0 {
		old_no, new_no: i32 = 1, 1
		lines := strings.split_lines(diff_text, context.temp_allocator)
		for ln in lines {
			if strings.has_prefix(ln, "diff --git ") || strings.has_prefix(ln, "index ") ||
			   strings.has_prefix(ln, "--- ") || strings.has_prefix(ln, "+++ ") {
				continue
			}
			if strings.has_prefix(ln, "@@ ") {
				// Parse "@@ -old,cnt +new,cnt @@"
				if m := strings.index(ln, "-"); m >= 0 {
					rest := ln[m + 1:]
					if v, ok := td_parse_leading_int(rest); ok do old_no = i32(v)
				}
				if p := strings.index(ln, "+"); p >= 0 {
					rest := ln[p + 1:]
					if v, ok := td_parse_leading_int(rest); ok do new_no = i32(v)
				}
				append(&out, Tool_Diff_Line{kind = .Hunk, text = ln})
				continue
			}
			if len(ln) > 0 && ln[0] == '+' {
				append(&out, Tool_Diff_Line{kind = .Add, new_no = new_no, text = ln[1:]})
				new_no += 1
			} else if len(ln) > 0 && ln[0] == '-' {
				append(&out, Tool_Diff_Line{kind = .Del, old_no = old_no, text = ln[1:]})
				old_no += 1
			} else if len(ln) > 0 && ln[0] == ' ' {
				append(&out, Tool_Diff_Line{kind = .Context, old_no = old_no, new_no = new_no, text = ln[1:]})
				old_no += 1
				new_no += 1
			} else if len(ln) > 0 && ln[0] != '\\' {
				append(&out, Tool_Diff_Line{kind = .Context, old_no = old_no, new_no = new_no, text = ln})
				old_no += 1
				new_no += 1
			}
		}
		return out[:]
	}

	if len(old_s) == 0 && len(new_s) == 0 do return nil
	ol := len(old_s) > 0 ? strings.split_lines(old_s, context.temp_allocator) : nil
	nl := len(new_s) > 0 ? strings.split_lines(new_s, context.temp_allocator) : nil

	// Trim shared prefix and suffix, keeping up to 2 context lines on each side.
	pre := 0
	for pre < len(ol) && pre < len(nl) && ol[pre] == nl[pre] do pre += 1
	suf := 0
	for suf < len(ol) - pre && suf < len(nl) - pre && ol[len(ol) - 1 - suf] == nl[len(nl) - 1 - suf] do suf += 1

	ctx_before := min(pre, 2)
	for i in pre - ctx_before ..< pre {
		append(&out, Tool_Diff_Line{kind = .Context, old_no = i32(i + 1), new_no = i32(i + 1), text = ol[i]})
	}
	for i in pre ..< len(ol) - suf {
		append(&out, Tool_Diff_Line{kind = .Del, old_no = i32(i + 1), text = ol[i]})
	}
	for i in pre ..< len(nl) - suf {
		append(&out, Tool_Diff_Line{kind = .Add, new_no = i32(i + 1), text = nl[i]})
	}
	ctx_after := min(suf, 2)
	for k in 0 ..< ctx_after {
		oi := len(ol) - suf + k
		ni := len(nl) - suf + k
		append(&out, Tool_Diff_Line{kind = .Context, old_no = i32(oi + 1), new_no = i32(ni + 1), text = ol[oi]})
	}
	return out[:]
}

@(private = "file")
td_parse_leading_int :: proc(s: string) -> (int, bool) {
	i := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' do i += 1
	if i == 0 do return 0, false
	return strconv.parse_int(s[:i])
}

// ── Sidecar persistence (<data_dir>/tool-details/<thread>.json) ──────────────

@(private = "file")
td_safe_key :: proc(tid: string, buf: []u8) -> string {
	n := 0
	for i in 0 ..< len(tid) {
		if n >= len(buf) do break
		c := tid[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'
		buf[n] = ok ? c : '_'
		n += 1
	}
	return string(buf[:n])
}

@(private = "file")
td_file_path :: proc(tid: string, allocator := context.temp_allocator) -> string {
	dir := g_tool_details_dir_override
	if len(dir) == 0 do dir = fmt.tprintf("%s/tool-details", diri_data_dir(context.temp_allocator))
	kbuf: [96]u8
	key := td_safe_key(tid, kbuf[:])
	if len(key) == 0 do return ""
	return fmt.aprintf("%s/%s.json", dir, key, allocator = allocator)
}

@(private = "file")
td_write_detail_json :: proc(sb: ^strings.Builder, d: ^Tool_Detail) {
	fmt.sbprintf(sb, `{{"mi":%d,"si":%d,"k":%d,"st":%d`, d.msg_idx, d.step_idx, int(d.kind), int(d.status))
	if len(d.tool_id) > 0 { strings.write_string(sb, `,"id":`); json_write_str(sb, d.tool_id) }
	if len(d.tool_name) > 0 { strings.write_string(sb, `,"tn":`); json_write_str(sb, d.tool_name) }
	if len(d.command) > 0 { strings.write_string(sb, `,"cmd":`); json_write_str(sb, d.command) }
	if len(d.file_path) > 0 { strings.write_string(sb, `,"fp":`); json_write_str(sb, d.file_path) }
	if d.line_start > 0 { fmt.sbprintf(sb, `,"ls":%d`, d.line_start) }
	if d.line_end > 0 { fmt.sbprintf(sb, `,"le":%d`, d.line_end) }
	if len(d.pattern) > 0 { strings.write_string(sb, `,"pat":`); json_write_str(sb, d.pattern) }
	if len(d.url) > 0 { strings.write_string(sb, `,"url":`); json_write_str(sb, d.url) }
	if len(d.old_text) > 0 { strings.write_string(sb, `,"old":`); json_write_str(sb, d.old_text) }
	if len(d.new_text) > 0 { strings.write_string(sb, `,"new":`); json_write_str(sb, d.new_text) }
	if len(d.diff_text) > 0 { strings.write_string(sb, `,"diff":`); json_write_str(sb, d.diff_text) }
	if len(d.output) > 0 { strings.write_string(sb, `,"out":`); json_write_str(sb, d.output) }
	if d.output_truncated { strings.write_string(sb, `,"tr":true`) }
	if d.has_exit { fmt.sbprintf(sb, `,"ec":%d,"he":true`, d.exit_code) }
	if d.add > 0 { fmt.sbprintf(sb, `,"add":%d`, d.add) }
	if d.del > 0 { fmt.sbprintf(sb, `,"del":%d`, d.del) }
	if d.duration_ms > 0 { fmt.sbprintf(sb, `,"dur":%d`, d.duration_ms) }
	if d.started_ms > 0 { fmt.sbprintf(sb, `,"t0":%d`, d.started_ms) }
	if len(d.images) > 0 {
		strings.write_string(sb, `,"imgs":[`)
		for img, ii in d.images {
			if ii > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, img)
		}
		strings.write_byte(sb, ']')
	}
	strings.write_byte(sb, '}')
}

@(private = "file")
td_parse_detail_obj :: proc(o: json.Object, allocator := context.allocator) -> Tool_Detail {
	d: Tool_Detail
	d.msg_idx = json_obj_int(o, "mi", -1)
	d.step_idx = json_obj_int(o, "si", -1)
	k := json_obj_int(o, "k", 0)
	if k >= 0 && k <= int(Step_Kind.Thinking) do d.kind = Step_Kind(k)
	st := json_obj_int(o, "st", 0)
	if st >= 0 && st <= int(Step_Status.Denied) do d.status = Step_Status(st)
	if s := json_obj_str(o, "id", ""); len(s) > 0 do d.tool_id = strings.clone(s, allocator)
	if s := json_obj_str(o, "tn", ""); len(s) > 0 do d.tool_name = strings.clone(s, allocator)
	if s := json_obj_str(o, "cmd", ""); len(s) > 0 do d.command = strings.clone(s, allocator)
	if s := json_obj_str(o, "fp", ""); len(s) > 0 do d.file_path = strings.clone(s, allocator)
	d.line_start = i32(json_obj_int(o, "ls", 0))
	d.line_end = i32(json_obj_int(o, "le", 0))
	if s := json_obj_str(o, "pat", ""); len(s) > 0 do d.pattern = strings.clone(s, allocator)
	if s := json_obj_str(o, "url", ""); len(s) > 0 do d.url = strings.clone(s, allocator)
	if s := json_obj_str(o, "old", ""); len(s) > 0 do d.old_text = strings.clone(s, allocator)
	if s := json_obj_str(o, "new", ""); len(s) > 0 do d.new_text = strings.clone(s, allocator)
	if s := json_obj_str(o, "diff", ""); len(s) > 0 do d.diff_text = strings.clone(s, allocator)
	if s := json_obj_str(o, "out", ""); len(s) > 0 do d.output = strings.clone(s, allocator)
	d.output_truncated = json_obj_bool(o, "tr", false)
	d.exit_code = i32(json_obj_int(o, "ec", 0))
	d.has_exit = json_obj_bool(o, "he", false)
	d.add = i32(json_obj_int(o, "add", 0))
	d.del = i32(json_obj_int(o, "del", 0))
	d.duration_ms = json_obj_i64(o, "dur", 0)
	d.started_ms = json_obj_i64(o, "t0", 0)
	if iv, has_i := o["imgs"]; has_i {
		if arr, is_a := iv.(json.Array); is_a && len(arr) > 0 {
			d.images = make([dynamic]string, 0, min(len(arr), TOOL_DETAIL_MAX_IMAGES), allocator)
			for x in arr {
				if len(d.images) >= TOOL_DETAIL_MAX_IMAGES do break
				if s, is_s := x.(json.String); is_s && len(s) > 0 {
					append(&d.images, strings.clone(s, allocator))
				}
			}
		}
	}
	return d
}

@(private = "file")
td_slot_locked :: proc(tid: string, create: bool) -> ^Thread_Tool_Details {
	h := td_heap()
	if g_tool_details == nil {
		if !create do return nil
		g_tool_details = make(map[string]^Thread_Tool_Details, 16, h)
	}
	if slot, ok := g_tool_details[tid]; ok {
		slot.used = time.tick_now()
		return slot
	}
	if !create do return nil
	slot := new(Thread_Tool_Details, h)
	slot.used = time.tick_now()
	slot.items = make([dynamic]Tool_Detail, 0, 16, h)
	g_tool_details[strings.clone(tid, h)] = slot
	return slot
}

// Counted across all chats, so a chat let go of and read again never comes back to an earlier number.
@(private = "file")
td_changed_locked :: proc(slot: ^Thread_Tool_Details, msg_idx: int) {
	g_tool_details_rev += 1
	slot.version = g_tool_details_rev
	if slot.msg_ver == nil do slot.msg_ver = make(map[int]u64, 16, td_heap())
	slot.msg_ver[msg_idx] = g_tool_details_rev
}

@(private = "file")
td_load_disk_locked :: proc(tid: string, slot: ^Thread_Tool_Details) {
	if slot.loaded do return
	path := td_file_path(tid)
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil && len(path) > 0 && os.exists(path) {
		// There but unreadable now (too many open files): asked again, never saved over. Set aside
		// when it stays that way, so that what comes next can be saved.
		if slot.unread == {} do slot.unread = time.tick_now()
		if time.tick_since(slot.unread) < TOOL_DETAILS_REST do return
		_ = os.rename(path, fmt.tprintf("%s.bad", path))
	}
	slot.loaded = true
	if rerr != nil || len(data) == 0 do return
	// Laid out without them while the file couldn't be read.
	defer if slot.unread != {} do for &it in slot.items do td_changed_locked(slot, it.msg_idx)
	val, err := json.parse(data, allocator = context.temp_allocator)
	root, is_obj := val.(json.Object)
	if err != .None || !is_obj {
		_ = os.rename(path, fmt.tprintf("%s.bad", path)) // the next save would replace it
		return
	}
	arr, _ := root["items"].(json.Array)
	h := td_heap()
	// What came while the file couldn't be read goes after it, and over it.
	live := slot.items
	slot.items = make([dynamic]Tool_Detail, 0, max(16, len(arr)), h)
	for iv in arr {
		io, is_io := iv.(json.Object)
		if !is_io do continue
		d := td_parse_detail_obj(io, h)
		if d.msg_idx < 0 || d.step_idx < 0 {
			tool_detail_free(&d, h)
			continue
		}
		append(&slot.items, d)
	}
	next: for &l in live {
		for &ex in slot.items {
			if ex.msg_idx != l.msg_idx || ex.step_idx != l.step_idx do continue
			td_merge_into(&ex, l, h)
			tool_detail_free(&l, h)
			continue next
		}
		append(&slot.items, l)
	}
	delete(live)
	for len(slot.items) > TOOL_DETAIL_MAX_PER_FILE {
		tool_detail_free(&slot.items[0], h)
		ordered_remove(&slot.items, 0)
	}
}

@(private = "file")
td_save_disk_locked :: proc(tid: string, slot: ^Thread_Tool_Details) {
	path := td_file_path(tid)
	if len(path) == 0 do return
	td_load_disk_locked(tid, slot)
	if !slot.loaded do return
	dir := filepath.dir(path)
	if len(dir) > 0 && !os.exists(dir) do _ = os.make_directory(dir)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"version":1,"items":[`)
	start := max(0, len(slot.items) - TOOL_DETAIL_MAX_PER_FILE)
	for i in start ..< len(slot.items) {
		if i > start do strings.write_byte(&sb, ',')
		td_write_detail_json(&sb, &slot.items[i])
	}
	strings.write_string(&sb, "]}")
	tmp := fmt.tprintf("%s.tmp", path)
	text := strings.to_string(sb)
	if !utf8.valid_string(text) do text = strings.to_valid_utf8(text, "\uFFFD", context.temp_allocator) // else it can't be read back
	if os.write_entire_file(tmp, transmute([]u8)text) == nil && os.rename(tmp, path) == nil {
		slot.dirty = false
	} else {
		_ = os.remove(tmp)
	}
}

@(private = "file")
td_replace_str :: proc(dst: ^string, src: string, cap: int, allocator: runtime.Allocator) {
	if len(src) == 0 do return
	clipped, _ := td_clip_utf8(src, cap)
	if dst^ == clipped do return
	delete(dst^, allocator)
	dst^ = strings.clone(clipped, allocator)
}

@(private = "file")
td_merge_into :: proc(dst: ^Tool_Detail, src: Tool_Detail, allocator: runtime.Allocator) {
	if src.kind != .Unknown do dst.kind = src.kind
	if src.status != .Unknown do dst.status = src.status
	td_replace_str(&dst.tool_id, src.tool_id, 128, allocator)
	td_replace_str(&dst.tool_name, src.tool_name, 128, allocator)
	td_replace_str(&dst.command, src.command, TOOL_DETAIL_MAX_CMD, allocator)
	td_replace_str(&dst.file_path, src.file_path, 1024, allocator)
	if src.line_start > 0 do dst.line_start = src.line_start
	if src.line_end > 0 do dst.line_end = src.line_end
	td_replace_str(&dst.pattern, src.pattern, 512, allocator)
	td_replace_str(&dst.url, src.url, 1024, allocator)
	td_replace_str(&dst.old_text, src.old_text, TOOL_DETAIL_MAX_TEXT, allocator)
	td_replace_str(&dst.new_text, src.new_text, TOOL_DETAIL_MAX_TEXT, allocator)
	td_replace_str(&dst.diff_text, src.diff_text, TOOL_DETAIL_MAX_TEXT, allocator)
	if len(src.output) > 0 {
		out_c, tr := td_tail_utf8(src.output, TOOL_DETAIL_MAX_OUTPUT)
		delete(dst.output, allocator)
		dst.output = strings.clone(out_c, allocator)
		dst.output_truncated = src.output_truncated || tr
	} else if src.output_truncated {
		dst.output_truncated = true
	}
	if src.has_exit {
		dst.exit_code = src.exit_code
		dst.has_exit = true
	}
	if src.add > 0 do dst.add = src.add
	if src.del > 0 do dst.del = src.del
	if src.duration_ms > 0 do dst.duration_ms = src.duration_ms
	if src.started_ms > 0 do dst.started_ms = src.started_ms
	if len(src.images) > 0 {
		// All it has now: the copies that were kept take the place of the files they are of.
		was := dst.images
		dst.images = make([dynamic]string, 0, min(len(src.images), TOOL_DETAIL_MAX_IMAGES), allocator)
		for img in src.images {
			if len(img) == 0 || len(dst.images) >= TOOL_DETAIL_MAX_IMAGES do break
			dup := false
			for ex in dst.images do if ex == img { dup = true; break }
			if !dup do append(&dst.images, strings.clone(img, allocator))
		}
		for img in was do delete(img, allocator)
		delete(was)
	}
}

// Notes when a step began and, once it ends, how long it took. Every provider's steps pass here.
@(private = "file")
td_time :: proc(d: ^Tool_Detail, was: Step_Status) {
	now := live_now_ms()
	if d.status == .Running {
		if d.started_ms == 0 do d.started_ms = now
	} else if was == .Running && d.duration_ms == 0 && d.started_ms > 0 {
		d.duration_ms = max(1, now - d.started_ms)
	}
}

// What a page of the turn shows on its edge (turn_pages.odin), without copying whole outputs.
Tool_Brief :: struct {
	known:       bool,
	status:      Step_Status,
	kind:        Step_Kind,
	started_ms:  i64,
	duration_ms: i64,
	add, del:    i32,
	exit_code:   i32,
	out_lines:   int,
	path:        string,
	command:     string,
	pattern:     string,
	tail:        string, // the last few lines of output
	media:       []string, // its pictures and videos
	shows:       bool, // there is something of it to see: what was read, written or run
}

// One per step of the message, in one pass over the chat's details.
tool_detail_briefs :: proc(thread_id: string, msg_idx, n: int, allocator := context.temp_allocator) -> []Tool_Brief {
	out := make([]Tool_Brief, n, allocator)
	if len(thread_id) == 0 || msg_idx < 0 || n == 0 do return out
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	slot := td_slot_locked(thread_id, true)
	td_load_disk_locked(thread_id, slot)
	for &ex in slot.items {
		if ex.msg_idx != msg_idx || ex.step_idx < 0 || ex.step_idx >= n do continue
		o := strings.trim_right_space(ex.output)
		b := Tool_Brief{
			shows = tool_detail_shows(ex),
			known = true, status = ex.status, kind = ex.kind, started_ms = ex.started_ms, duration_ms = ex.duration_ms,
			add = ex.add, del = ex.del, exit_code = ex.exit_code,
			path = strings.clone(ex.file_path, allocator), pattern = strings.clone(ex.pattern, allocator),
			command = strings.clone(ex.command[:min(len(ex.command), 400)], allocator),
		}
		if len(o) > 0 do b.out_lines = strings.count(o, "\n") + 1
		b.tail = strings.clone(len(o) > 1200 ? o[len(o) - 1200:] : o, allocator)
		if shown := step_media_shown(ex); len(shown) > 0 {
			b.media = make([]string, len(shown), allocator)
			for p, i in shown do b.media[i] = strings.clone(p, allocator)
		}
		out[ex.step_idx] = b
	}
	return out
}

tool_detail_shows :: proc(d: Tool_Detail) -> bool {
	#partial switch d.kind {
	case .Read, .Thinking, .Narration: return len(strings.trim_space(d.output)) > 0
	case .Edit:                        return len(d.old_text) > 0 || len(d.new_text) > 0 || len(d.diff_text) > 0
	}
	return len(d.command) > 0 || len(d.pattern) > 0 || len(d.url) > 0 || len(strings.trim_space(d.output)) > 0
}

// The same command elsewhere in the chat: how long it last took before this step, and whether it has
// passed after it.
tool_command_history :: proc(thread_id: string, msg_idx, step_idx: int) -> (last_ms: i64, passed_after: bool) {
	if len(thread_id) == 0 || msg_idx < 0 || step_idx < 0 do return
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	slot := td_slot_locked(thread_id, false)
	if slot == nil do return
	cmd := ""
	for &ex in slot.items do if ex.msg_idx == msg_idx && ex.step_idx == step_idx do cmd = ex.command
	if len(cmd) == 0 do return
	last_at := -1
	for &ex in slot.items {
		if ex.command != cmd do continue
		at := ex.msg_idx * 10000 + ex.step_idx
		me := msg_idx * 10000 + step_idx
		if at < me && at > last_at && ex.duration_ms > 0 && ex.status != .Denied do last_at, last_ms = at, ex.duration_ms
		if at > me && ex.status == .Done do passed_after = true
	}
	return
}

// Inserts or merges a tool detail record for (thread_id, d.msg_idx, d.step_idx).
tool_detail_upsert :: proc(thread_id: string, d: Tool_Detail, persist := false) {
	if len(thread_id) == 0 || d.msg_idx < 0 || d.step_idx < 0 do return
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	h := td_heap()
	slot := td_slot_locked(thread_id, true)
	td_load_disk_locked(thread_id, slot)
	for &ex in slot.items {
		if ex.msg_idx == d.msg_idx && ex.step_idx == d.step_idx {
			was := ex.status
			td_merge_into(&ex, d, h)
			td_time(&ex, was)
			slot.dirty = true
			td_changed_locked(slot, d.msg_idx)
			if persist do td_save_disk_locked(thread_id, slot)
			return
		}
	}
	fresh := Tool_Detail{msg_idx = d.msg_idx, step_idx = d.step_idx}
	td_merge_into(&fresh, d, h)
	td_time(&fresh, .Unknown)
	append(&slot.items, fresh)
	if len(slot.items) > TOOL_DETAIL_MAX_PER_FILE {
		td_changed_locked(slot, slot.items[0].msg_idx)
		tool_detail_free(&slot.items[0], h)
		ordered_remove(&slot.items, 0)
	}
	slot.dirty = true
	td_changed_locked(slot, d.msg_idx)
	if persist do td_save_disk_locked(thread_id, slot)
}

// Appends streaming output text (e.g. Codex commandExecution/outputDelta) to an existing detail.
tool_detail_append_output :: proc(thread_id: string, msg_idx, step_idx: int, delta: string) -> (updated: Tool_Detail, ok: bool) {
	if len(thread_id) == 0 || msg_idx < 0 || step_idx < 0 || len(delta) == 0 do return {}, false
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	h := td_heap()
	slot := td_slot_locked(thread_id, true)
	td_load_disk_locked(thread_id, slot)
	target: ^Tool_Detail
	for &ex in slot.items {
		if ex.msg_idx == msg_idx && ex.step_idx == step_idx {
			target = &ex
			break
		}
	}
	if target == nil {
		append(&slot.items, Tool_Detail{msg_idx = msg_idx, step_idx = step_idx, kind = .Command, status = .Running})
		target = &slot.items[len(slot.items) - 1]
	}
	joined := strings.concatenate({target.output, delta}, context.temp_allocator)
	tail_s, tr := td_tail_utf8(joined, TOOL_DETAIL_MAX_OUTPUT)
	delete(target.output, h)
	target.output = strings.clone(tail_s, h)
	target.output_truncated = target.output_truncated || tr
	slot.dirty = true
	td_changed_locked(slot, msg_idx)
	return td_clone_temp(target^), true
}

// Appends streaming diff text (e.g. Codex fileChange/outputDelta) to an existing detail.
tool_detail_append_diff :: proc(thread_id: string, msg_idx, step_idx: int, delta: string) -> (updated: Tool_Detail, ok: bool) {
	if len(thread_id) == 0 || msg_idx < 0 || step_idx < 0 || len(delta) == 0 do return {}, false
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	h := td_heap()
	slot := td_slot_locked(thread_id, true)
	td_load_disk_locked(thread_id, slot)
	target: ^Tool_Detail
	for &ex in slot.items {
		if ex.msg_idx == msg_idx && ex.step_idx == step_idx {
			target = &ex
			break
		}
	}
	if target == nil {
		append(&slot.items, Tool_Detail{msg_idx = msg_idx, step_idx = step_idx, kind = .Edit, status = .Running})
		target = &slot.items[len(slot.items) - 1]
	}
	joined := strings.concatenate({target.diff_text, delta}, context.temp_allocator)
	clipped, _ := td_clip_utf8(joined, TOOL_DETAIL_MAX_TEXT)
	delete(target.diff_text, h)
	target.diff_text = strings.clone(clipped, h)
	slot.dirty = true
	td_changed_locked(slot, msg_idx)
	return td_clone_temp(target^), true
}

tool_detail_flush_thread :: proc(thread_id: string) {
	if len(thread_id) == 0 do return
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	slot := td_slot_locked(thread_id, false)
	if slot != nil && slot.dirty do td_save_disk_locked(thread_id, slot)
}

@(private = "file")
td_clone_temp :: proc(src: Tool_Detail) -> Tool_Detail {
	a := context.temp_allocator
	imgs: [dynamic]string
	if len(src.images) > 0 {
		imgs = make([dynamic]string, 0, len(src.images), a)
		for p in src.images do append(&imgs, strings.clone(p, a))
	}
	return Tool_Detail{
		msg_idx          = src.msg_idx,
		step_idx         = src.step_idx,
		tool_id          = strings.clone(src.tool_id, a),
		tool_name        = strings.clone(src.tool_name, a),
		kind             = src.kind,
		status           = src.status,
		command          = strings.clone(src.command, a),
		file_path        = strings.clone(src.file_path, a),
		line_start       = src.line_start,
		line_end         = src.line_end,
		pattern          = strings.clone(src.pattern, a),
		url              = strings.clone(src.url, a),
		old_text         = strings.clone(src.old_text, a),
		new_text         = strings.clone(src.new_text, a),
		diff_text        = strings.clone(src.diff_text, a),
		output           = strings.clone(src.output, a),
		output_truncated = src.output_truncated,
		exit_code        = src.exit_code,
		has_exit         = src.has_exit,
		add              = src.add,
		del              = src.del,
		duration_ms      = src.duration_ms,
		started_ms       = src.started_ms,
		images           = imgs,
	}
}

// Returns a temp-allocated copy of the detail for (thread_id, msg_idx, step_idx), loading
// the thread's sidecar file lazily on first access.
tool_detail_get :: proc(thread_id: string, msg_idx, step_idx: int) -> (Tool_Detail, bool) {
	if len(thread_id) == 0 || msg_idx < 0 || step_idx < 0 do return {}, false
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	slot := td_slot_locked(thread_id, true)
	td_load_disk_locked(thread_id, slot)
	for &ex in slot.items {
		if ex.msg_idx == msg_idx && ex.step_idx == step_idx {
			return td_clone_temp(ex), true
		}
	}
	return {}, false
}

// True when a detail record exists and has inspectable payload beyond the one-line label.
tool_detail_has_body :: proc(d: Tool_Detail) -> bool {
	return len(d.command) > 0 || len(d.output) > 0 || len(d.old_text) > 0 ||
		len(d.new_text) > 0 || len(d.diff_text) > 0 || len(d.file_path) > 0 ||
		len(d.pattern) > 0 || len(d.url) > 0 || len(d.images) > 0 || d.has_exit
}

// One chat's own count of changes: what the other chats do leaves it alone (turn_pages.odin).
tool_details_version :: proc(thread_id: string) -> u64 {
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	slot := td_slot_locked(thread_id, false)
	return slot != nil ? slot.version : 0
}

// The same for one message of it, for its height (chat_height_cache.odin).
tool_details_msg_version :: proc(thread_id: string, msg_idx: int) -> u64 {
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	slot := g_tool_details[thread_id]
	return slot != nil ? slot.msg_ver[msg_idx] : 0
}

// Messages[keep:] were taken out of the chat: what their tools said goes with them, on disk too.
tool_details_cut :: proc(tid: string, keep: int) {
	if len(tid) == 0 do return
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	if td_slot_locked(tid, false) == nil && !os.exists(td_file_path(tid)) do return
	slot := td_slot_locked(tid, true)
	td_load_disk_locked(tid, slot)
	h := td_heap()
	w := 0
	for &it in slot.items {
		if it.msg_idx >= keep {
			td_changed_locked(slot, it.msg_idx)
			tool_detail_free(&it, h)
			continue
		}
		slot.items[w] = it
		w += 1
	}
	if w == len(slot.items) do return
	resize(&slot.items, w)
	td_save_disk_locked(tid, slot)
}

tool_details_clear_thread :: proc(tid: string) {
	if len(tid) == 0 do return
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	td_free_locked(tid)
}

@(private = "file")
td_free_locked :: proc(tid: string) {
	h := td_heap()
	if slot, ok := g_tool_details[tid]; ok {
		for &it in slot.items do tool_detail_free(&it, h)
		delete(slot.items)
		delete(slot.msg_ver)
		free(slot, h)
		k_owned, _ := delete_key(&g_tool_details, tid)
		delete(k_owned, h)
	}
}

TOOL_DETAILS_REST :: 10 * time.Minute

// The service lets go of a closed chat's records (`tid`), or of every chat's untouched for `rest`.
// They are on disk and come back when asked for; what can't be saved stays.
tool_details_rest :: proc(tid := "", rest := TOOL_DETAILS_REST) {
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	gone := make([dynamic]string, 0, 8, context.temp_allocator)
	for k, slot in g_tool_details {
		if len(tid) > 0 ? k != tid : time.tick_since(slot.used) < rest do continue
		if slot.dirty do td_save_disk_locked(k, slot)
		if !slot.dirty do append(&gone, k)
		else do slot.used = time.tick_now() // couldn't be saved: tried again after another rest
	}
	for k in gone do td_free_locked(k)
}

tool_details_clear_all :: proc() {
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	h := td_heap()
	for k, slot in g_tool_details {
		for &it in slot.items do tool_detail_free(&it, h)
		delete(slot.items)
		delete(slot.msg_ver)
		free(slot, h)
		delete(k, h)
	}
	clear(&g_tool_details)
}

// ── Daemon <-> Client wire helpers ───────────────────────────────────────────

daemon_broadcast_tool_detail :: proc(d: ^Daemon, thread_id: string, detail: Tool_Detail) {
	if d == nil || len(thread_id) == 0 || detail.msg_idx < 0 || detail.step_idx < 0 do return
	det := detail
	if kept, changed := step_media_on_detail(d, thread_id, det); changed do det = kept
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"tool_detail","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"d":`)
	td_write_detail_json(&sb, &det)
	strings.write_byte(&sb, '}')
	s := strings.to_string(sb)
	if len(s) > TOOL_DETAIL_WIRE_CAP do return
	daemon_broadcast_line(d, s)
}

@(private = "file")
td_drop_other_call :: proc(tid: string, det: ^Tool_Detail) {
	sync.mutex_lock(&g_tool_details_mu)
	defer sync.mutex_unlock(&g_tool_details_mu)
	slot := td_slot_locked(tid, true)
	td_load_disk_locked(tid, slot)
	for &ex, i in slot.items {
		if ex.msg_idx != det.msg_idx || ex.step_idx != det.step_idx do continue
		if len(ex.tool_id) > 0 && ex.tool_id != det.tool_id {
			tool_detail_free(&ex, td_heap())
			ordered_remove(&slot.items, i)
		}
		return
	}
}

tool_detail_ingest_wire :: proc(obj: json.Object) -> bool {
	tid := json_obj_str(obj, "thread_id", "")
	if len(tid) == 0 do return false
	dv, has := obj["d"]
	if !has do return false
	do_, is_o := dv.(json.Object)
	if !is_o do return false
	det := td_parse_detail_obj(do_, context.temp_allocator)
	if det.msg_idx < 0 || det.step_idx < 0 do return false
	// Another call in the same place: its message was edited, retried or taken back. The daemon sends
	// all it has of a call, so nothing of the old one belongs to it.
	if len(det.tool_id) > 0 do td_drop_other_call(tid, &det)
	tool_detail_upsert(tid, det, false)
	return true
}
