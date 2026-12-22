package diri

// A file opened in the Files pane: its text as lines, the syntax state at the start of each line,
// the caret and selection, and undo history. Frames tokenize only the lines they draw (a few dozen,
// microseconds); the per-line start states are what make that possible, and an edit recomputes them
// only from the edited line until they match the old ones again.
//
// Lines slice into the loaded file text until edited, then own their bytes. The file's line ending
// (LF or CRLF) is kept on save; a trailing newline shows as an empty last line, like other editors,
// so saving writes back exactly what was read.

import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

FILE_TEXT_MAX_BYTES :: 32 * 1024 * 1024 // larger files open as bytes
FILE_HEX_MAX_BYTES  :: 4 * 1024 * 1024  // bytes shown for binary / oversized files
FILE_UNDO_MAX       :: 400

File_Doc_Kind :: enum u8 {
	Text,
	Image,
	Bytes,   // binary, or too large to edit: hex view
	Missing,
}

Fd_Pos :: struct {
	line: i32,
	col:  i32, // byte offset in the line
}

File_Line :: struct {
	s:   string,
	own: bool, // s is a heap allocation of the doc
}

Fd_Edit_Kind :: enum u8 {
	Other,
	Type,
	Back,
	Forward,
}

Fd_Edit :: struct {
	a:          Fd_Pos,
	removed:    string, // heap
	inserted:   string, // heap
	cur_before: Fd_Pos,
	anc_before: Fd_Pos,
	cur_after:  Fd_Pos,
	kind:       Fd_Edit_Kind,
	t:          f64,
	id:         u64, // changes whenever the step changes; the doc is clean when the top id is the saved one
}

File_Doc :: struct {
	path:      string, // absolute, heap
	rel:       string, // relative to the Files root, heap
	kind:      File_Doc_Kind,
	lang:      Syn_Lang,
	text:      []u8, // what was read (lines slice into it); bytes for the hex view
	size:      i64,  // on-disk size
	mtime:     i64,  // ns, of what is loaded or saved
	lines:     [dynamic]File_Line,
	states:    [dynamic]Syn_State, // len(lines) + 1: state at the start of each line
	crlf:      bool,
	max_len:   int,  // longest line in bytes (horizontal scroll range), kept as an upper bound
	cur, anc:  Fd_Pos,
	want_col:  i32, // display column vertical moves aim for, -1 = from cur
	undo:      [dynamic]Fd_Edit,
	redo:      [dynamic]Fd_Edit,
	version:   u64, // bumps on every change (caches key on it)
	saved_id:  u64, // fd_state_id when last loaded or saved
	next_id:   u64,
	read_only: bool,
	reading:   bool, // Markdown shown formatted (file_reading.odin)
	repainted: bool, // a picture that changed on disk while it was open: the atlas still has the old one
	indent:    string, // "\t" or spaces: one level, detected on load
	allocator: runtime.Allocator,
	scratch:   [dynamic]Syn_Span,
}

// Which text the doc holds, as the id of the undo step on top (0 = as loaded).
fd_state_id :: proc(d: ^File_Doc) -> u64 {
	return len(d.undo) > 0 ? d.undo[len(d.undo) - 1].id : 0
}

fd_dirty :: proc(d: ^File_Doc) -> bool {
	return d != nil && fd_state_id(d) != d.saved_id
}

fd_line :: #force_inline proc(d: ^File_Doc, i: i32) -> string {
	return d.lines[i].s
}

fd_line_count :: #force_inline proc(d: ^File_Doc) -> i32 {
	return i32(len(d.lines))
}

fd_destroy :: proc(d: ^File_Doc) {
	if d == nil do return
	a := d.allocator
	for l in d.lines do if l.own do delete(l.s, a)
	delete(d.lines)
	delete(d.states)
	for &e in d.undo do fd_edit_free(d, &e)
	for &e in d.redo do fd_edit_free(d, &e)
	delete(d.undo)
	delete(d.redo)
	delete(d.scratch)
	delete(d.text, a)
	delete(d.path, a)
	delete(d.rel, a)
	free(d, a)
}

@(private = "file")
fd_edit_free :: proc(d: ^File_Doc, e: ^Fd_Edit) {
	delete(e.removed, d.allocator)
	delete(e.inserted, d.allocator)
	e^ = {}
}

FILE_IMAGE_EXTS :: [?]string{"png", "jpg", "jpeg", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "ico", "icns", "svg", "pdf"}
FILE_HTML_EXTS  :: [?]string{"html", "htm"}
FILE_VIDEO_EXTS :: [?]string{"mp4", "mov", "m4v", "webm", "mkv", "avi", "ogv", "mpg", "mpeg", "wmv", "flv", "3gp"}

file_ext_lower :: proc(path: string, buf: []u8) -> (string, bool) {
	dot := strings.last_index_byte(path, '.')
	slash := max(strings.last_index_byte(path, '/'), strings.last_index_byte(path, '\\'))
	if dot <= slash + 1 do return "", false
	ext := path[dot + 1:]
	if len(ext) == 0 || len(ext) > len(buf) do return "", false
	for i in 0 ..< len(ext) do buf[i] = (ext[i] >= 'A' && ext[i] <= 'Z') ? ext[i] + 32 : ext[i]
	return string(buf[:len(ext)]), true
}

file_is_image_path :: proc(path: string) -> bool {
	buf: [8]u8
	low, ok := file_ext_lower(path, buf[:])
	if !ok do return false
	for e in FILE_IMAGE_EXTS do if low == e do return true
	return false
}

file_is_html_path :: proc(path: string) -> bool {
	buf: [8]u8
	low, ok := file_ext_lower(path, buf[:])
	if !ok do return false
	for e in FILE_HTML_EXTS do if low == e do return true
	return false
}

file_is_video_path :: proc(path: string) -> bool {
	buf: [8]u8
	low, ok := file_ext_lower(path, buf[:])
	if !ok do return false
	for e in FILE_VIDEO_EXTS do if low == e do return true
	return false
}

file_is_pdf_path :: proc(path: string) -> bool {
	buf: [8]u8
	low, ok := file_ext_lower(path, buf[:])
	return ok && low == "pdf"
}

file_is_markdown_path :: proc(path: string) -> bool {
	buf: [8]u8
	low, ok := file_ext_lower(path, buf[:])
	return ok && (low == "md" || low == "markdown" || low == "mdx")
}

fd_looks_binary :: proc(data: []u8) -> bool {
	n := min(len(data), 8000)
	for i in 0 ..< n do if data[i] == 0 do return true
	return false
}

// Splits `text` into lines (sliced, not copied) and computes the start states.
fd_set_text :: proc(d: ^File_Doc, text: string) {
	clear(&d.lines)
	d.crlf = false
	if nl := strings.index_byte(text, '\n'); nl > 0 && text[nl - 1] == '\r' do d.crlf = true
	reserve(&d.lines, strings.count(text, "\n") + 1)
	start := 0
	d.max_len = 0
	for i in 0 ..< len(text) {
		if text[i] != '\n' do continue
		end := i
		if d.crlf && end > start && text[end - 1] == '\r' do end -= 1
		append(&d.lines, File_Line{s = text[start:end]})
		d.max_len = max(d.max_len, end - start)
		start = i + 1
	}
	append(&d.lines, File_Line{s = text[start:]})
	d.max_len = max(d.max_len, len(text) - start)
	fd_recompute_states(d, 0, true)
	d.indent = fd_detect_indent(d)
}

// One indent level: a tab when tab-indented lines are the majority, else the most common small
// space step (2 or 4).
@(private = "file")
fd_detect_indent :: proc(d: ^File_Doc) -> string {
	tabs, two, four := 0, 0, 0
	prev := 0
	for l, i in d.lines {
		if i > 4000 do break
		s := l.s
		if len(s) == 0 do continue
		if s[0] == '\t' {
			tabs += 1
			continue
		}
		n := 0
		for n < len(s) && s[n] == ' ' do n += 1
		if n == len(s) do continue
		delta := abs(n - prev)
		if delta == 2 do two += 1
		if delta == 4 do four += 1
		prev = n
	}
	if tabs > two + four do return "\t"
	if two > four do return "  "
	if four > 0 || tabs == 0 do return "    "
	return "\t"
}

// Recomputes start states from line `from`. Unless `all`, stops once a recomputed state matches
// the one already stored past `from` (the rest of the file is unaffected).
fd_recompute_states :: proc(d: ^File_Doc, from: i32, all := false, until: i32 = -1) {
	n := len(d.lines)
	if len(d.states) != n + 1 {
		old := len(d.states)
		resize(&d.states, n + 1)
		for i in old ..< n + 1 do d.states[i] = .None
	}
	if from == 0 do d.states[0] = .None
	if d.scratch == nil do d.scratch = make([dynamic]Syn_Span, 0, 64, d.allocator)
	for i := int(from); i < n; i += 1 {
		clear(&d.scratch)
		st := syn_tokenize_line(d.lang, d.lines[i].s, d.states[i], &d.scratch)
		if !all && i >= int(until) && d.states[i + 1] == st do return
		d.states[i + 1] = st
	}
}

// Loads `path` into a new doc. Safe on a background thread (uses only `allocator`).
fd_load :: proc(path, rel: string, allocator: runtime.Allocator) -> ^File_Doc {
	d := new(File_Doc, allocator)
	d.allocator = allocator
	d.path = strings.clone(path, allocator)
	d.rel = strings.clone(rel, allocator)
	d.lang = syn_lang_for_path(rel)
	d.want_col = -1
	d.lines = make([dynamic]File_Line, 0, 0, allocator)
	d.states = make([dynamic]Syn_State, 0, 0, allocator)
	d.undo = make([dynamic]Fd_Edit, 0, 0, allocator)
	d.redo = make([dynamic]Fd_Edit, 0, 0, allocator)
	d.indent = "    "
	info, serr := os.stat(path, context.temp_allocator)
	if serr != nil || info.type != .Regular {
		d.kind = .Missing
		d.read_only = true
		return d
	}
	d.size = info.size
	d.mtime = time.to_unix_nanoseconds(info.modification_time)
	if file_is_image_path(rel) {
		d.kind = .Image
		d.read_only = true
		return d
	}
	if info.size > FILE_TEXT_MAX_BYTES {
		d.kind = .Bytes
		d.read_only = true
		d.text = fd_read_prefix(path, FILE_HEX_MAX_BYTES, allocator)
		return d
	}
	data, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		d.kind = .Missing
		d.read_only = true
		return d
	}
	if fd_looks_binary(data) {
		d.kind = .Bytes
		d.read_only = true
		if len(data) > FILE_HEX_MAX_BYTES {
			short := make([]u8, FILE_HEX_MAX_BYTES, allocator)
			copy(short, data[:FILE_HEX_MAX_BYTES])
			delete(data, allocator)
			data = short
		}
		d.text = data
		return d
	}
	d.text = data
	d.kind = .Text
	fd_set_text(d, string(data))
	return d
}

@(private = "file")
fd_read_prefix :: proc(path: string, n: int, allocator: runtime.Allocator) -> []u8 {
	f, err := os.open(path)
	if err != nil do return nil
	defer os.close(f)
	buf := make([]u8, n, allocator)
	got, _ := os.read(f, buf)
	return buf[:max(0, got)]
}

// The file's text as it would be saved.
fd_contents :: proc(d: ^File_Doc, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	nl := d.crlf ? "\r\n" : "\n"
	for l, i in d.lines {
		if i > 0 do strings.write_string(&b, nl)
		strings.write_string(&b, l.s)
	}
	return strings.to_string(b)
}

// Writes the doc to disk in place (keeps the file's mode and inode).
fd_save :: proc(d: ^File_Doc) -> bool {
	if d.kind != .Text || d.read_only do return false
	txt := fd_contents(d)
	if os.write_entire_file(d.path, transmute([]u8)txt) != nil do return false
	d.saved_id = fd_state_id(d)
	if info, err := os.stat(d.path, context.temp_allocator); err == nil {
		d.size = info.size
		d.mtime = time.to_unix_nanoseconds(info.modification_time)
	}
	return true
}

// ── Positions ────────────────────────────────────────────────────────────────

fd_pos_less :: #force_inline proc(a, b: Fd_Pos) -> bool {
	return a.line < b.line || (a.line == b.line && a.col < b.col)
}

fd_sel :: proc(d: ^File_Doc) -> (lo, hi: Fd_Pos, has: bool) {
	if fd_pos_less(d.anc, d.cur) do return d.anc, d.cur, true
	if fd_pos_less(d.cur, d.anc) do return d.cur, d.anc, true
	return d.cur, d.cur, false
}

fd_clamp :: proc(d: ^File_Doc, p: Fd_Pos) -> Fd_Pos {
	n := fd_line_count(d)
	if n == 0 do return {}
	q := p
	q.line = clamp(q.line, 0, n - 1)
	q.col = clamp(q.col, 0, i32(len(d.lines[q.line].s)))
	// Never inside a UTF-8 sequence.
	s := d.lines[q.line].s
	for q.col > 0 && int(q.col) < len(s) && (s[q.col] & 0xC0) == 0x80 do q.col -= 1
	return q
}

// Where inserting `text` at `a` ends.
fd_end_of :: proc(a: Fd_Pos, text: string) -> Fd_Pos {
	nl := strings.count(text, "\n")
	if nl == 0 do return Fd_Pos{a.line, a.col + i32(len(text))}
	return Fd_Pos{a.line + i32(nl), i32(len(text) - strings.last_index_byte(text, '\n') - 1)}
}

fd_text_range :: proc(d: ^File_Doc, a, b: Fd_Pos, allocator := context.temp_allocator) -> string {
	if !fd_pos_less(a, b) do return ""
	if a.line == b.line do return strings.clone(d.lines[a.line].s[a.col:b.col], allocator)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, d.lines[a.line].s[a.col:])
	for l in a.line + 1 ..< b.line {
		strings.write_byte(&sb, '\n')
		strings.write_string(&sb, d.lines[l].s)
	}
	strings.write_byte(&sb, '\n')
	strings.write_string(&sb, d.lines[b.line].s[:b.col])
	return strings.to_string(sb)
}

// ── Editing ──────────────────────────────────────────────────────────────────

// Replaces [a, b) with `text` (no history). Returns where the inserted text ends.
fd_replace_raw :: proc(d: ^File_Doc, a, b: Fd_Pos, text: string) -> Fd_Pos {
	al := d.allocator
	prefix := d.lines[a.line].s[:a.col]
	suffix := d.lines[b.line].s[b.col:]
	// New lines for [a.line, b.line].
	parts := make([dynamic]string, 0, 4, context.temp_allocator)
	rest := text
	for {
		nl := strings.index_byte(rest, '\n')
		if nl < 0 {
			append(&parts, rest)
			break
		}
		seg := rest[:nl]
		if len(seg) > 0 && seg[len(seg) - 1] == '\r' do seg = seg[:len(seg) - 1]
		append(&parts, seg)
		rest = rest[nl + 1:]
	}
	if len(parts[len(parts) - 1]) > 0 && parts[len(parts) - 1][len(parts[len(parts) - 1]) - 1] == '\r' {
		last := parts[len(parts) - 1]
		parts[len(parts) - 1] = last[:len(last) - 1]
	}
	new_lines := make([]File_Line, len(parts), context.temp_allocator)
	for p, i in parts {
		s := p
		if i == 0 do s = strings.concatenate({prefix, s}, context.temp_allocator)
		if i == len(parts) - 1 do s = strings.concatenate({s, suffix}, context.temp_allocator)
		new_lines[i] = File_Line{s = strings.clone(s, al), own = true}
		d.max_len = max(d.max_len, len(s))
	}
	end := Fd_Pos{a.line + i32(len(parts) - 1), i32(len(new_lines[len(parts) - 1].s) - len(suffix))}
	// Free and splice.
	for l in a.line ..= b.line do if d.lines[l].own do delete(d.lines[l].s, al)
	old_n := int(b.line - a.line + 1)
	new_n := len(new_lines)
	if new_n > old_n {
		inject_at(&d.lines, int(b.line) + 1, ..new_lines[old_n:])
		inject_at(&d.states, int(b.line) + 1, ..make([]Syn_State, new_n - old_n, context.temp_allocator))
	} else if new_n < old_n {
		remove_range(&d.lines, int(a.line) + new_n, int(b.line) + 1)
		remove_range(&d.states, int(a.line) + new_n + 1, int(b.line) + 2)
	}
	for i in 0 ..< min(new_n, old_n) do d.lines[int(a.line) + i] = new_lines[i]
	fd_recompute_states(d, a.line, false, a.line + i32(new_n))
	d.version += 1
	return end
}

// Replaces [a, b) with `text`, recording undo. Consecutive typing / deleting coalesces.
fd_apply :: proc(d: ^File_Doc, a_in, b_in: Fd_Pos, text: string, kind := Fd_Edit_Kind.Other, now: f64 = 0) -> Fd_Pos {
	if d.read_only || d.kind != .Text do return d.cur
	a, b := fd_clamp(d, a_in), fd_clamp(d, b_in)
	if fd_pos_less(b, a) do a, b = b, a
	removed := fd_text_range(d, a, b)
	if len(removed) == 0 && len(text) == 0 do return a
	al := d.allocator
	for &e in d.redo do fd_edit_free(d, &e)
	clear(&d.redo)
	merged := false
	if n := len(d.undo); n > 0 && kind != .Other && now - d.undo[n - 1].t < 1.0 {
		last := &d.undo[n - 1]
		if last.kind == kind {
			switch kind {
			case .Type:
				// Typing continues where the last insertion ended; a newline starts a new step.
				if len(removed) == 0 && fd_end_of(last.a, last.inserted) == a && strings.index_byte(text, '\n') < 0 {
					grown := strings.concatenate({last.inserted, text}, al)
					delete(last.inserted, al)
					last.inserted = grown
					merged = true
				}
			case .Back:
				if len(text) == 0 && b == last.a && len(last.inserted) == 0 {
					grown := strings.concatenate({removed, last.removed}, al)
					delete(last.removed, al)
					last.removed = grown
					last.a = a
					merged = true
				}
			case .Forward:
				if len(text) == 0 && a == last.a && len(last.inserted) == 0 {
					grown := strings.concatenate({last.removed, removed}, al)
					delete(last.removed, al)
					last.removed = grown
					merged = true
				}
			case .Other:
			}
			if merged {
				last.t = now
				d.next_id += 1
				last.id = d.next_id
			}
		}
	}
	if !merged {
		if len(d.undo) >= FILE_UNDO_MAX {
			fd_edit_free(d, &d.undo[0])
			ordered_remove(&d.undo, 0)
		}
		d.next_id += 1
		append(&d.undo, Fd_Edit{
			a = a, removed = strings.clone(removed, al), inserted = strings.clone(text, al),
			cur_before = d.cur, anc_before = d.anc, kind = kind, t = now, id = d.next_id,
		})
	}
	end := fd_replace_raw(d, a, b, text)
	d.cur, d.anc = end, end
	d.want_col = -1
	d.undo[len(d.undo) - 1].cur_after = end
	return end
}

fd_undo :: proc(d: ^File_Doc) -> bool {
	if len(d.undo) == 0 do return false
	e := pop(&d.undo)
	end := fd_end_of(e.a, e.inserted)
	_ = fd_replace_raw(d, e.a, end, e.removed)
	d.cur, d.anc = e.cur_before, e.anc_before
	d.cur, d.anc = fd_clamp(d, d.cur), fd_clamp(d, d.anc)
	d.want_col = -1
	e.t = 0
	append(&d.redo, e)
	return true
}

fd_redo :: proc(d: ^File_Doc) -> bool {
	if len(d.redo) == 0 do return false
	e := pop(&d.redo)
	end := fd_end_of(e.a, e.removed)
	after := fd_replace_raw(d, e.a, end, e.inserted)
	d.cur, d.anc = after, after
	d.want_col = -1
	e.t = 0
	append(&d.undo, e)
	return true
}

// Inserts typed / pasted text over the selection.
fd_insert :: proc(d: ^File_Doc, text: string, kind := Fd_Edit_Kind.Other, now: f64 = 0) {
	lo, hi, has := fd_sel(d)
	k := kind
	if has do k = .Other
	_ = fd_apply(d, lo, hi, text, k, now)
}

// Leading whitespace of a line.
fd_leading_ws :: proc(s: string) -> string {
	n := 0
	for n < len(s) && (s[n] == ' ' || s[n] == '\t') do n += 1
	return s[:n]
}

// Return: a new line keeping the indentation, one level deeper after an opening bracket or a
// Python/YAML colon, and the closing bracket pushed to its own line when the caret sits between a
// pair ("{|}").
fd_newline :: proc(d: ^File_Doc, now: f64 = 0) {
	lo, hi, _ := fd_sel(d)
	line := d.lines[lo.line].s
	ws := fd_leading_ws(line)
	if int(lo.col) < len(ws) do ws = ws[:lo.col]
	before := strings.trim_right(line[:lo.col], " \t")
	after := hi.line == lo.line ? line[hi.col:] : d.lines[hi.line].s[hi.col:]
	opener := len(before) > 0 ? before[len(before) - 1] : 0
	deeper := opener == '{' || opener == '(' || opener == '[' || (opener == ':' && (d.lang == .Python || d.lang == .Config))
	ins := strings.concatenate({"\n", ws}, context.temp_allocator)
	if deeper {
		ins = strings.concatenate({ins, d.indent}, context.temp_allocator)
		closer := len(after) > 0 ? after[0] : 0
		if (opener == '{' && closer == '}') || (opener == '(' && closer == ')') || (opener == '[' && closer == ']') {
			full := strings.concatenate({ins, "\n", ws}, context.temp_allocator)
			_ = fd_apply(d, lo, hi, full, .Other, now)
			d.cur = Fd_Pos{lo.line + 1, i32(len(ws) + len(d.indent))}
			d.anc = d.cur
			d.undo[len(d.undo) - 1].cur_after = d.cur
			return
		}
	}
	_ = fd_apply(d, lo, hi, ins, .Other, now)
}

// Tab / ⇧Tab over a multi-line selection indents or outdents every line it touches.
fd_indent_lines :: proc(d: ^File_Doc, outdent: bool, now: f64 = 0) {
	lo, hi, _ := fd_sel(d)
	last := hi.line
	if hi.col == 0 && hi.line > lo.line do last -= 1
	// Rebuild the block as one edit so it undoes in one step.
	sb := strings.builder_make(context.temp_allocator)
	for l in lo.line ..= last {
		s := d.lines[l].s
		if l > lo.line do strings.write_byte(&sb, '\n')
		if outdent {
			cut := 0
			if len(s) > 0 && s[0] == '\t' {
				cut = 1
			} else {
				for cut < len(s) && cut < len(d.indent) && s[cut] == ' ' do cut += 1
			}
			strings.write_string(&sb, s[cut:])
		} else {
			if len(s) > 0 do strings.write_string(&sb, d.indent)
			strings.write_string(&sb, s)
		}
	}
	a := Fd_Pos{lo.line, 0}
	b := Fd_Pos{last, i32(len(d.lines[last].s))}
	_ = fd_apply(d, a, b, strings.to_string(sb), .Other, now)
	d.anc = Fd_Pos{lo.line, 0}
	d.cur = Fd_Pos{last, i32(len(d.lines[last].s))}
}

// The line-comment token for the doc's language ("" when it has none).
fd_comment_token :: proc(lang: Syn_Lang) -> string {
	switch lang {
	case .C, .Odin, .Rust, .Go, .JS, .Swift, .Zig, .Json, .Css:
		return "//"
	case .Python, .Shell, .Ruby, .Config:
		return "#"
	case .Lua, .SQL:
		return "--"
	case .None, .Html, .Markdown:
	}
	return ""
}

// ⌘/: comments the touched lines out, or back in when all of them already are.
fd_toggle_comment :: proc(d: ^File_Doc, now: f64 = 0) {
	tok := fd_comment_token(d.lang)
	if len(tok) == 0 do return
	lo, hi, _ := fd_sel(d)
	last := hi.line
	if hi.col == 0 && hi.line > lo.line do last -= 1
	all := true
	min_ws := max(int)
	for l in lo.line ..= last {
		s := d.lines[l].s
		ws := fd_leading_ws(s)
		if len(ws) == len(s) do continue
		min_ws = min(min_ws, len(ws))
		if !strings.has_prefix(s[len(ws):], tok) do all = false
	}
	if min_ws == max(int) do return
	sb := strings.builder_make(context.temp_allocator)
	for l in lo.line ..= last {
		s := d.lines[l].s
		if l > lo.line do strings.write_byte(&sb, '\n')
		ws := fd_leading_ws(s)
		if len(ws) == len(s) {
			strings.write_string(&sb, s)
			continue
		}
		if all {
			body := s[len(ws) + len(tok):]
			if len(body) > 0 && body[0] == ' ' do body = body[1:]
			strings.write_string(&sb, ws)
			strings.write_string(&sb, body)
		} else {
			strings.write_string(&sb, s[:min_ws])
			strings.write_string(&sb, tok)
			strings.write_byte(&sb, ' ')
			strings.write_string(&sb, s[min_ws:])
		}
	}
	cur_line, cur_col := d.cur.line, d.cur.col
	_ = fd_apply(d, Fd_Pos{lo.line, 0}, Fd_Pos{last, i32(len(d.lines[last].s))}, strings.to_string(sb), .Other, now)
	if lo.line == last {
		d.cur = fd_clamp(d, Fd_Pos{cur_line, cur_col + (all ? -i32(len(tok) + 1) : i32(len(tok) + 1))})
		d.anc = d.cur
	} else {
		d.anc = Fd_Pos{lo.line, 0}
		d.cur = Fd_Pos{last, i32(len(d.lines[last].s))}
	}
}

// ── Caret motion ─────────────────────────────────────────────────────────────

fd_prev_col :: proc(s: string, col: i32) -> i32 {
	c := col - 1
	for c > 0 && (s[c] & 0xC0) == 0x80 do c -= 1
	return max(0, c)
}

fd_next_col :: proc(s: string, col: i32) -> i32 {
	c := col + 1
	for int(c) < len(s) && (s[c] & 0xC0) == 0x80 do c += 1
	return min(i32(len(s)), c)
}

fd_word_left :: proc(d: ^File_Doc, p: Fd_Pos) -> Fd_Pos {
	if p.col == 0 {
		if p.line == 0 do return p
		return Fd_Pos{p.line - 1, i32(len(d.lines[p.line - 1].s))}
	}
	return Fd_Pos{p.line, fd_word_left_col(d.lines[p.line].s, p.col)}
}

fd_word_right :: proc(d: ^File_Doc, p: Fd_Pos) -> Fd_Pos {
	s := d.lines[p.line].s
	if int(p.col) >= len(s) {
		if p.line + 1 >= fd_line_count(d) do return p
		return Fd_Pos{p.line + 1, 0}
	}
	return Fd_Pos{p.line, fd_word_right_col(s, p.col)}
}

fd_is_word_byte :: #force_inline proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 0x80
}

// Word motion within a line: skip spaces/punctuation, then the word.
fd_word_left_col :: proc(s: string, col: i32) -> i32 {
	i := int(col)
	for i > 0 && !fd_is_word_byte(s[i - 1]) do i -= 1
	for i > 0 && fd_is_word_byte(s[i - 1]) do i -= 1
	return i32(i)
}

fd_word_right_col :: proc(s: string, col: i32) -> i32 {
	i := int(col)
	for i < len(s) && !fd_is_word_byte(s[i]) do i += 1
	for i < len(s) && fd_is_word_byte(s[i]) do i += 1
	return i32(i)
}

// The word around `p` (for double-click).
fd_word_at :: proc(d: ^File_Doc, p: Fd_Pos) -> (a, b: Fd_Pos) {
	s := d.lines[p.line].s
	lo, hi := int(p.col), int(p.col)
	for lo > 0 && fd_is_word_byte(s[lo - 1]) do lo -= 1
	for hi < len(s) && fd_is_word_byte(s[hi]) do hi += 1
	if lo == hi && hi < len(s) do hi = int(fd_next_col(s, i32(hi)))
	return Fd_Pos{p.line, i32(lo)}, Fd_Pos{p.line, i32(hi)}
}

// Byte offset in `s` closest to display column `col` (tabs to 4).
fd_col_to_byte :: proc(s: string, col: f32) -> i32 {
	c := 0
	for i in 0 ..< len(s) {
		if (s[i] & 0xC0) == 0x80 do continue
		w := s[i] == '\t' ? 4 - (c % 4) : 1
		if f32(c + w) > col {
			return col - f32(c) > f32(w) * 0.5 ? fd_next_col(s, i32(i)) : i32(i)
		}
		c += w
	}
	return i32(len(s))
}

// ── Find ─────────────────────────────────────────────────────────────────────

// Every case-insensitive (ASCII) match of `q` in the doc, capped at `max_n`.
fd_find_all :: proc(d: ^File_Doc, q: string, out: ^[dynamic]Fd_Pos, max_n := 20000) {
	clear(out)
	if len(q) == 0 do return
	for l, li in d.lines {
		s := l.s
		if len(s) < len(q) do continue
		i := 0
		for i <= len(s) - len(q) {
			ok := true
			for k in 0 ..< len(q) {
				a, b := s[i + k], q[k]
				if a >= 'A' && a <= 'Z' do a += 32
				if b >= 'A' && b <= 'Z' do b += 32
				if a != b {
					ok = false
					break
				}
			}
			if ok {
				append(out, Fd_Pos{i32(li), i32(i)})
				if len(out) >= max_n do return
				i += len(q)
			} else {
				i += 1
			}
		}
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
fd_test_doc :: proc(text: string, path := "x.odin") -> ^File_Doc {
	d := new(File_Doc)
	d.allocator = context.allocator
	d.path = strings.clone(path)
	d.rel = strings.clone(path)
	d.lang = syn_lang_for_path(path)
	d.want_col = -1
	d.text = transmute([]u8)strings.clone(text)
	fd_set_text(d, string(d.text))
	return d
}

@(test)
test_file_doc_edit_undo :: proc(t: ^testing.T) {
	d := fd_test_doc("a\nbc\n")
	defer fd_destroy(d)
	testing.expect_value(t, fd_line_count(d), 3) // trailing newline = empty last line
	testing.expect_value(t, fd_contents(d), "a\nbc\n")

	// Typing coalesces into one undo step.
	d.cur, d.anc = Fd_Pos{1, 2}, Fd_Pos{1, 2}
	fd_insert(d, "d", .Type, 1.0)
	fd_insert(d, "e", .Type, 1.1)
	testing.expect_value(t, fd_contents(d), "a\nbcde\n")
	testing.expect_value(t, len(d.undo), 1)
	// A multi-line insertion splits lines and keeps the suffix.
	d.cur, d.anc = Fd_Pos{1, 1}, Fd_Pos{1, 1}
	fd_insert(d, "X\nY", .Other, 2)
	testing.expect_value(t, fd_contents(d), "a\nbX\nYcde\n")
	testing.expect_value(t, d.cur, Fd_Pos{2, 1})
	// Delete across lines.
	_ = fd_apply(d, Fd_Pos{0, 1}, Fd_Pos{2, 1}, "", .Other, 3)
	testing.expect_value(t, fd_contents(d), "acde\n")
	testing.expect(t, fd_dirty(d), "dirty")
	testing.expect(t, fd_undo(d), "undo delete")
	testing.expect_value(t, fd_contents(d), "a\nbX\nYcde\n")
	testing.expect(t, fd_undo(d), "undo split")
	testing.expect(t, fd_undo(d), "undo typing")
	testing.expect_value(t, fd_contents(d), "a\nbc\n")
	testing.expect(t, !fd_undo(d), "nothing left")
	testing.expect(t, fd_redo(d), "redo typing")
	testing.expect_value(t, fd_contents(d), "a\nbcde\n")
	testing.expect_value(t, len(d.states), len(d.lines) + 1)

	// Backspace coalesces too.
	d.cur, d.anc = Fd_Pos{1, 4}, Fd_Pos{1, 4}
	_ = fd_apply(d, Fd_Pos{1, 3}, Fd_Pos{1, 4}, "", .Back, 5)
	_ = fd_apply(d, Fd_Pos{1, 2}, Fd_Pos{1, 3}, "", .Back, 5.1)
	testing.expect_value(t, fd_contents(d), "a\nbc\n")
	n := len(d.undo)
	testing.expect(t, fd_undo(d), "undo backspaces")
	testing.expect_value(t, fd_contents(d), "a\nbcde\n")
	testing.expect_value(t, len(d.undo), n - 1)
}

@(test)
test_file_doc_crlf_and_states :: proc(t: ^testing.T) {
	d := fd_test_doc("x := 1\r\n/* a\r\nb */\r\ny")
	defer fd_destroy(d)
	testing.expect(t, d.crlf, "crlf detected")
	testing.expect_value(t, fd_line(d, 1), "/* a")
	testing.expect_value(t, d.states[2], Syn_State.Block_Comment)
	testing.expect_value(t, d.states[3], Syn_State.None)
	// Closing the comment early changes the state of the line after.
	d.cur, d.anc = Fd_Pos{1, 4}, Fd_Pos{1, 4}
	fd_insert(d, " */")
	testing.expect_value(t, d.states[2], Syn_State.None)
	testing.expect_value(t, fd_contents(d), "x := 1\r\n/* a */\r\nb */\r\ny")
}

@(test)
test_file_doc_newline_indent_comment :: proc(t: ^testing.T) {
	d := fd_test_doc("main :: proc() {}\n")
	defer fd_destroy(d)
	d.cur = Fd_Pos{0, 16} // between { and }
	d.anc = d.cur
	fd_newline(d)
	testing.expect_value(t, fd_contents(d), "main :: proc() {\n    \n}\n")
	testing.expect_value(t, d.cur, Fd_Pos{1, 4})
	fd_toggle_comment(d)
	d.anc = Fd_Pos{0, 0}
	d.cur = Fd_Pos{2, 1}
	fd_toggle_comment(d)
	testing.expect_value(t, fd_contents(d), "// main :: proc() {\n    \n// }\n")
	fd_toggle_comment(d)
	testing.expect_value(t, fd_contents(d), "main :: proc() {\n    \n}\n")
	// Indent and outdent a block.
	d.anc, d.cur = Fd_Pos{0, 0}, Fd_Pos{2, 1}
	fd_indent_lines(d, false)
	testing.expect_value(t, fd_contents(d), "    main :: proc() {\n        \n    }\n")
	fd_indent_lines(d, true)
	testing.expect_value(t, fd_contents(d), "main :: proc() {\n    \n}\n")

	found := make([dynamic]Fd_Pos, context.temp_allocator)
	fd_find_all(d, "PROC", &found)
	testing.expect_value(t, len(found), 1)
	testing.expect_value(t, fd_col_to_byte("\tab", 5), i32(2))
	testing.expect(t, file_is_image_path("a/b/Logo.PNG") && !file_is_image_path("png/readme"), "image ext")
}

@(test)
test_file_doc_load_and_save :: proc(t: ^testing.T) {
	dir := cp_test_make_repo("file-doc")
	if len(dir) == 0 {
		testing.expect(t, false, "temp repo")
		return
	}
	defer os.remove_all(dir)
	p := strings.concatenate({dir, "/a.txt"}, context.temp_allocator)
	_ = os.write_entire_file(p, transmute([]u8)string("one\ntwo"))
	d := fd_load(p, "a.txt", context.allocator)
	defer fd_destroy(d)
	testing.expect_value(t, d.kind, File_Doc_Kind.Text)
	testing.expect_value(t, fd_line_count(d), 2)
	d.cur, d.anc = Fd_Pos{1, 3}, Fd_Pos{1, 3}
	fd_insert(d, "!")
	testing.expect(t, fd_save(d), "saved")
	got, _ := os.read_entire_file(p, context.temp_allocator)
	testing.expect_value(t, string(got), "one\ntwo!")
	testing.expect(t, !fd_dirty(d), "clean after save")

	b := strings.concatenate({dir, "/b.bin"}, context.temp_allocator)
	_ = os.write_entire_file(b, []u8{1, 0, 2})
	bd := fd_load(b, "b.bin", context.allocator)
	defer fd_destroy(bd)
	testing.expect_value(t, bd.kind, File_Doc_Kind.Bytes)
	testing.expect_value(t, len(bd.text), 3)
	md := fd_load(strings.concatenate({dir, "/none"}, context.temp_allocator), "none", context.allocator)
	defer fd_destroy(md)
	testing.expect_value(t, md.kind, File_Doc_Kind.Missing)
}
