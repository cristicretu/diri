package diri

// Line comments on the Changes pane. Stored per thread in ~/.diri-odin/diff-comments/<key>.json
// (never in state.json). A comment anchors to a file path, a side (old or new) and a line range on
// that side, so it survives refreshes as long as the lines do not move.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

DIFF_SIDE_OLD :: u8(0)
DIFF_SIDE_NEW :: u8(1)

Diff_Comment :: struct {
	project: bool, // path includes the child checkout; absent in legacy drafts
	path:       string,
	side:       u8,
	line_start: i32,
	line_end:   i32,
	text:       string,
	snippet:    string, // the commented code, as it read when the comment was written
	created:    i64,
	sent:       bool,   // already inserted into the thread's prompt
}

@(private = "file")
Diff_Comment_File :: struct {
	version:  int,
	comments: []Diff_Comment,
}

Diff_Comment_Store :: struct {
	project: bool,
	key:      string, // file key (ref-safe thread id, or "cwd-<hash>")
	comments: [dynamic]Diff_Comment,
	dir:      string, // override for tests; empty means ~/.diri-odin/diff-comments
}

g_diff_comments: Diff_Comment_Store

@(private = "file")
dc_heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

@(private = "file")
dc_free_comment :: proc(c: ^Diff_Comment) {
	a := dc_heap()
	delete(c.path, a)
	delete(c.text, a)
	delete(c.snippet, a)
	c^ = {}
}

diff_comments_clear :: proc(s: ^Diff_Comment_Store) {
	for &c in s.comments do dc_free_comment(&c)
	clear(&s.comments)
	delete(s.key, dc_heap())
	s.key = ""
}

// File key for a thread (or a bare work tree when the pane has no thread).
diff_comments_key :: proc(tid, cwd: string, buf: []u8) -> string {
	src := tid
	if len(src) == 0 {
		h: u64 = 0xcbf29ce484222325
		for i in 0 ..< len(cwd) {
			h ~= u64(cwd[i])
			h *= 0x100000001b3
		}
		return fmt.bprintf(buf, "cwd-%x", h)
	}
	n := 0
	for i in 0 ..< len(src) {
		if n >= len(buf) do break
		c := src[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'
		buf[n] = ok ? c : '_'
		n += 1
	}
	return string(buf[:n])
}

@(private = "file")
dc_path :: proc(s: ^Diff_Comment_Store) -> string {
	dir := s.dir
	if len(dir) == 0 do dir = fmt.tprintf("%s/diff-comments", diri_data_dir(context.temp_allocator))
	return fmt.tprintf("%s/%s.json", dir, s.key)
}

// Switches the store to `key`, loading its file. No-op when already on that key.
diff_comments_load :: proc(s: ^Diff_Comment_Store, key: string) {
	if s.key == key && len(key) > 0 do return
	diff_comments_clear(s)
	s.key = strings.clone(key, dc_heap())
	if s.comments == nil do s.comments = make([dynamic]Diff_Comment, 0, 8, dc_heap())
	root, _ := store_open(.Diff_Comments, dc_path(s))
	comments, _ := root["comments"].(json.Array)
	a := dc_heap()
	for cv in comments {
		o := cv.(json.Object) or_continue
		path, text, line := json_obj_str(o, "path"), json_obj_str(o, "text"), json_obj_int(o, "line_start")
		if len(path) == 0 || len(text) == 0 || line <= 0 do continue
		append(&s.comments, Diff_Comment{
			project = json_obj_bool(o,"project"), path = strings.clone(path, a), side = json_obj_int(o, "side") == int(DIFF_SIDE_OLD) ? DIFF_SIDE_OLD : DIFF_SIDE_NEW,
			line_start = i32(line), line_end = i32(max(line, json_obj_int(o, "line_end"))),
			text = strings.clone(text, a), snippet = strings.clone(json_obj_str(o, "snippet"), a),
			created = json_obj_i64(o, "created"), sent = json_obj_bool(o, "sent"),
		})
	}
}

diff_comments_save :: proc(s: ^Diff_Comment_Store) -> bool {
	if len(s.key) == 0 do return false
	dir := s.dir
	if len(dir) == 0 {
		base := diri_ensure_data_dir()
		dir = fmt.tprintf("%s/diff-comments", base)
	}
	diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	f := Diff_Comment_File{version = STORE_VERSION[.Diff_Comments], comments = s.comments[:]}
	data, merr := json.marshal(f, {pretty = true}, context.temp_allocator)
	if merr != nil do return false
	path := dc_path(s)
	if !store_may_write(path) do return false // store_file.odin
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, data) != nil do return false
	return os.rename(tmp, path) == nil
}

diff_comments_add :: proc(s: ^Diff_Comment_Store, path: string, side: u8, a, b: i32, text, snippet: string) {
	if s.comments == nil do s.comments = make([dynamic]Diff_Comment, 0, 8, dc_heap())
	al := dc_heap()
	append(&s.comments, Diff_Comment{
		project = s.project, path = strings.clone(path, al), side = side, line_start = min(a, b), line_end = max(a, b),
		text = strings.clone(strings.trim_space(text), al), snippet = strings.clone(snippet, al),
		created = diri_now_unix(),
	})
	_ = diff_comments_save(s)
}

diff_comments_remove :: proc(s: ^Diff_Comment_Store, idx: int) {
	if idx < 0 || idx >= len(s.comments) do return
	dc_free_comment(&s.comments[idx])
	ordered_remove(&s.comments, idx)
	_ = diff_comments_save(s)
}

diff_comments_unsent :: proc(s: ^Diff_Comment_Store) -> int {
	n := 0
	for c in s.comments do if !c.sent && c.project == s.project do n += 1
	return n
}

// The prompt text for every unsent comment ("path:12-14", the code quoted, then the comment).
diff_comments_prompt :: proc(s: ^Diff_Comment_Store, scope_label: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	n := diff_comments_unsent(s)
	if n == 0 do return ""
	if len(scope_label) > 0 {
		fmt.sbprintf(&b, "Review comments on the diff (%s):\n", scope_label)
	} else {
		strings.write_string(&b, "Review comments on the diff:\n")
	}
	for c in s.comments {
		if c.sent || c.project != s.project do continue
		strings.write_byte(&b, '\n')
		side := c.side == DIFF_SIDE_OLD ? " (old)" : ""
		if c.line_start == c.line_end {
			fmt.sbprintf(&b, "%s:%d%s\n", c.path, c.line_start, side)
		} else {
			fmt.sbprintf(&b, "%s:%d-%d%s\n", c.path, c.line_start, c.line_end, side)
		}
		// At most 6 quoted lines: the location is the reference, the quote only orients.
		rest := c.snippet
		shown := 0
		for ln in strings.split_lines_iterator(&rest) {
			if shown >= 6 {
				strings.write_string(&b, "> …\n")
				break
			}
			fmt.sbprintf(&b, "> %s\n", ln)
			shown += 1
		}
		strings.write_string(&b, c.text)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

diff_comments_mark_sent :: proc(s: ^Diff_Comment_Store) {
	for &c in s.comments do if c.project == s.project do c.sent = true
	_ = diff_comments_save(s)
}

@(test)
test_diff_comments_roundtrip :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/diri-dc-test-%d-%d", os.get_env("TMPDIR", context.temp_allocator), os.get_pid(), diri_now_unix())
	_ = os.make_directory(dir)
	defer os.remove_all(dir)

	s := Diff_Comment_Store{dir = dir}
	kb: [128]u8
	key := diff_comments_key("thread/1:x", "", kb[:])
	testing.expect_value(t, key, "thread_1_x")
	diff_comments_load(&s, key)
	diff_comments_add(&s, "src/a.odin", DIFF_SIDE_NEW, 14, 12, "  rename this  ", "+foo := 1\n+bar := 2")
	diff_comments_add(&s, "src/b.odin", DIFF_SIDE_OLD, 3, 3, "why removed?", "-gone()")
	testing.expect_value(t, len(s.comments), 2)
	testing.expect_value(t, s.comments[0].line_start, i32(12))
	testing.expect_value(t, s.comments[0].text, "rename this")

	prompt := diff_comments_prompt(&s, "Uncommitted")
	testing.expect(t, strings.contains(prompt, "src/a.odin:12-14\n> +foo := 1\n"), "range + quote")
	testing.expect(t, strings.contains(prompt, "src/b.odin:3 (old)\n"), "old side marked")

	// Reload from disk.
	other := Diff_Comment_Store{dir = dir}
	diff_comments_load(&other, key)
	testing.expect_value(t, len(other.comments), 2)
	diff_comments_mark_sent(&other)
	testing.expect_value(t, diff_comments_unsent(&other), 0)
	testing.expect_value(t, diff_comments_prompt(&other, ""), "")
	diff_comments_remove(&other, 0)
	testing.expect_value(t, len(other.comments), 1)
	diff_comments_clear(&other)
	diff_comments_clear(&s)
	delete(s.comments)
	delete(other.comments)
}
