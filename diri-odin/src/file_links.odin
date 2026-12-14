package diri

// Links to files in chats and terminals: `src/app.ts:42`, `Foo.m:23:5`, `README.md`,
// `/abs/path.c:7`, `~/x.md`, `src/app.ts#L42`, file:// URLs and Markdown links to relative paths.
// Clicking one opens the file in the Files pane at that line (terminals: ⌘-click, like URLs).
//
// Detection is a pure byte scan (it runs on words being drawn); a bare name with no folder counts
// in prose only with a line number ("Foo.m:23"), so "e.g." and "v1.2" stay text. Resolution happens
// on click: the session's folder, then the repository top, then a unique file of that name in the
// repository.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"

FILE_LINK_SCHEME :: "diri-file:"

File_Ref :: struct {
	path: string,
	line: i32, // 1-based, 0 = none
	col:  i32,
}

FILE_LINK_BARE_NAMES :: [?]string{"Makefile", "Dockerfile", "Gemfile", "Rakefile", "Procfile", "Justfile", "Podfile", "Brewfile", "CMakeLists.txt"}

@(private = "file")
fl_path_byte :: #force_inline proc(c: u8) -> bool {
	return c > ' ' && c != '"' && c != '\'' && c != '`' && c != '<' && c != '>' && c != '|' && c != '*' && c != '?' && c != 0x7F
}

@(private = "file")
fl_alpha :: #force_inline proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

@(private = "file")
fl_alnum :: #force_inline proc(c: u8) -> bool {
	return fl_alpha(c) || (c >= '0' && c <= '9')
}

// Trims what surrounds a reference in prose: quotes, brackets, trailing punctuation.
file_ref_trim :: proc(s: string) -> string {
	t := strings.trim_left(s, "([{<'\"`")
	for len(t) > 0 {
		c := t[len(t) - 1]
		if c == '.' || c == ',' || c == ';' || c == '!' || c == '?' || c == '\'' || c == '"' || c == '`' || c == '>' || c == ']' || c == '}' {
			t = t[:len(t) - 1]
			continue
		}
		if c == ')' && strings.count(t, "(") < strings.count(t, ")") {
			t = t[:len(t) - 1]
			continue
		}
		if c == ':' {
			t = t[:len(t) - 1]
			continue
		}
		break
	}
	return t
}

// Parses a reference. `code`: it came from inline code, where a bare "README.md" counts.
file_ref_parse :: proc(s_in: string, code: bool) -> (ref: File_Ref, ok: bool) {
	s := file_ref_trim(s_in)
	if len(s) < 3 || len(s) > 1024 do return
	if strings.has_prefix(s, "file://") {
		s = s[len("file://"):]
		if len(s) == 0 || s[0] != '/' do return
	} else if strings.contains(s, "://") || strings.has_prefix(s, "mailto:") || strings.has_prefix(s, "@") {
		return
	}
	// Position: "#L12", "#L12C3", "#L12-L20", ":12", ":12:3", ":12-20", and compiler-style
	// "(12:3)" / "(12,3)".
	if strings.has_suffix(s, ")") {
		if op := strings.last_index_byte(s, '('); op > 0 {
			inner := s[op + 1:len(s) - 1]
			sep := strings.index_any(inner, ":,")
			a := sep >= 0 ? inner[:sep] : inner
			b := sep >= 0 ? inner[sep + 1:] : ""
			lv, lok := strconv.parse_int(a)
			cv, cok := strconv.parse_int(b)
			if lok && lv > 0 && (sep < 0 || cok) {
				ref.line, ref.col = i32(lv), sep >= 0 ? i32(cv) : 0
				s = s[:op]
			}
		}
	}
	if ref.line > 0 {
	} else if h := strings.last_index(s, "#L"); h > 0 {
		rest := s[h + 2:]
		n := 0
		for n < len(rest) && rest[n] >= '0' && rest[n] <= '9' do n += 1
		if n > 0 {
			v, _ := strconv.parse_int(rest[:n])
			ref.line = i32(v)
			if n < len(rest) && (rest[n] == 'C' || rest[n] == 'c') {
				m := n + 1
				for m < len(rest) && rest[m] >= '0' && rest[m] <= '9' do m += 1
				cv, _ := strconv.parse_int(rest[n + 1:m])
				ref.col = i32(cv)
			}
			s = s[:h]
		}
	} else {
		// Peel up to two ":N" (or one ":N-M") groups off the end.
		for _ in 0 ..< 2 {
			c := strings.last_index_byte(s, ':')
			if c <= 0 do break
			tail := s[c + 1:]
			if dash := strings.index_byte(tail, '-'); dash > 0 do tail = tail[:dash]
			if len(tail) == 0 do break
			digits := true
			for ch in transmute([]u8)tail do if ch < '0' || ch > '9' do digits = false
			if !digits do break
			v, _ := strconv.parse_int(tail)
			if ref.line > 0 {
				ref.col = ref.line
			}
			ref.line = i32(v)
			s = s[:c]
		}
	}
	if len(s) == 0 do return
	for i in 0 ..< len(s) do if !fl_path_byte(s[i]) do return
	if strings.has_suffix(s, "/") do return
	sl := strings.last_index_byte(s, '/')
	name := s[sl + 1:]
	has_dir := sl >= 0
	known := false
	for b in FILE_LINK_BARE_NAMES do if name == b do known = true
	if !known {
		dot := strings.last_index_byte(name, '.')
		if dot <= 0 && !(dot == 0 && len(name) > 1 && has_dir) do return // ".env" only inside a folder path
		ext := name[dot + 1:]
		if len(ext) == 0 || len(ext) > 10 || !fl_alpha(ext[0]) do return
		for ch in transmute([]u8)ext do if !fl_alnum(ch) do return
		if dot > 0 && !fl_alnum(name[dot - 1]) && name[dot - 1] != '_' && name[dot - 1] != '-' do return
	}
	// A bare name in prose needs a line number to count.
	if !has_dir && !code && ref.line == 0 do return
	// URL-ish hosts ("example.com/x") have no line and a dotted first segment: leave them.
	if has_dir && !code && ref.line == 0 && s[0] != '/' && s[0] != '~' && s[0] != '.' {
		first := s[:strings.index_byte(s, '/')]
		if strings.index_byte(first, '.') > 0 do return
	}
	ref.path = s
	return ref, true
}

// The token as a link URL ("" when it is not a file reference).
file_ref_url :: proc(tok: string, code: bool) -> string {
	if _, ok := file_ref_parse(tok, code); !ok do return ""
	return strings.concatenate({FILE_LINK_SCHEME, file_ref_trim(tok)}, context.temp_allocator)
}

// Whether a link URL from Markdown points at a local file rather than a web page.
file_link_is_local :: proc(url: string) -> bool {
	if strings.has_prefix(url, FILE_LINK_SCHEME) || strings.has_prefix(url, "file://") do return true
	if strings.contains(url, "://") || strings.has_prefix(url, "mailto:") || strings.has_prefix(url, "#") do return false
	if strings.has_prefix(url, "www.") do return false
	_, ok := file_ref_parse(url, true)
	return ok
}

// ── Resolution ───────────────────────────────────────────────────────────────

@(private = "file")
fl_is_file :: proc(p: string) -> bool {
	info, err := os.stat(p, context.temp_allocator)
	return err == nil && info.type == .Regular
}

// Absolute path of `path` seen from `base` (a folder): ~ expands, relative paths try `base`, then
// the repository top, then a unique file in the repository ending with the path. "" when none.
file_ref_resolve :: proc(path, base: string) -> string {
	p := path
	if strings.has_prefix(p, "~/") {
		home := os.get_env("HOME", context.temp_allocator)
		return fl_is_file(fmt.tprintf("%s/%s", home, p[2:])) ? fmt.tprintf("%s/%s", home, p[2:]) : ""
	}
	if strings.has_prefix(p, "/") {
		if fl_is_file(p) do return p
		// "/src/x.ts" in a chat often means the repository's src.
		p = p[1:]
	}
	for strings.has_prefix(p, "./") do p = p[2:]
	b := strings.trim_right(base, "/")
	if len(b) > 0 && fl_is_file(fmt.tprintf("%s/%s", b, p)) do return fmt.tprintf("%s/%s", b, p)
	top := ""
	if len(b) > 0 {
		if t, ok := cp_git(b, {"rev-parse", "--show-toplevel"}); ok do top = t
	}
	if len(top) > 0 && fl_is_file(fmt.tprintf("%s/%s", top, p)) do return fmt.tprintf("%s/%s", top, p)
	// "a/x" / "b/x" from diff headers.
	if (strings.has_prefix(p, "a/") || strings.has_prefix(p, "b/")) && len(top) > 0 && fl_is_file(fmt.tprintf("%s/%s", top, p[2:])) {
		return fmt.tprintf("%s/%s", top, p[2:])
	}
	// A unique file in the repository whose path ends with it.
	root := len(top) > 0 ? top : b
	if len(root) == 0 do return ""
	paths: []string
	if g_fv.idx != nil && g_fv.idx.root == root {
		paths = g_fv.idx.paths[:]
	} else if len(top) > 0 {
		out, _ := cp_git(top, {"ls-files", "-z", "--cached", "--others", "--exclude-standard"})
		paths = strings.split(out, "\x00", context.temp_allocator)
	}
	return fl_unique_suffix(root, paths, p)
}

@(private = "file")
fl_unique_suffix :: proc(root: string, paths: []string, p: string) -> string {
	hit := ""
	for q in paths {
		if q == p || (strings.has_suffix(q, p) && len(q) > len(p) && q[len(q) - len(p) - 1] == '/') {
			if len(hit) > 0 do return "" // ambiguous
			hit = q
		}
	}
	if len(hit) == 0 do return ""
	return fmt.tprintf("%s/%s", root, hit)
}

// Test seam: intercepts external file launches so unit tests never spawn desktop apps.
file_open_external_hook: proc(abs_path: string)

// Opens a local file in the OS default app (browser for HTML, media player for video, etc.).
// Passes the raw absolute path rather than a hand-concatenated file:// string so spaces and
// special characters resolve cleanly on macOS, Linux, and Windows.
file_open_external :: proc(abs_path: string) -> bool {
	if len(abs_path) == 0 do return false
	if file_open_external_hook != nil {
		file_open_external_hook(abs_path)
		return true
	}
	diri_os_open_url(strings.clone_to_cstring(abs_path, context.temp_allocator))
	return true
}

// Opens a link target ("diri-file:x:12", "file:///a/b", or a relative path) from a session whose
// folder is `base`. Returns false when nothing could be found.
file_link_open :: proc(app: ^App_State, url, base: string) -> bool {
	s := url
	if strings.has_prefix(s, FILE_LINK_SCHEME) do s = s[len(FILE_LINK_SCHEME):]
	ref, ok := file_ref_parse(s, true)
	if !ok do return false
	abs := file_ref_resolve(ref.path, base)
	if len(abs) == 0 do return false
	if file_opens_externally(abs, ref.line) {
		return file_open_external(abs)
	}
	// The Files root: the repository holding the file, else its folder. git gives the folder's place
	// in the repository directly, so symlinked or "..'d" paths still come out relative.
	sl := strings.last_index_byte(abs, '/')
	dir, name := abs[:max(1, sl)], abs[sl + 1:]
	root, rel := dir, name
	if out, gok := cp_git(dir, {"rev-parse", "--show-toplevel", "--show-prefix"}); gok && len(out) > 0 {
		lines := strings.split(out, "\n", context.temp_allocator)
		root = strings.trim_right(lines[0], "\r")
		prefix := len(lines) > 1 ? strings.trim_space(lines[1]) : ""
		rel = strings.concatenate({prefix, name}, context.temp_allocator)
	}
	return diff_view_open_file(app, root, strings.concatenate({root, "/", rel}, context.temp_allocator), ref.line, ref.col)
}

// Opens the Files pane on `root` with `abs` showing at `line`.
diff_view_open_file :: proc(app: ^App_State, root, abs: string, line, col: i32) -> bool {
	rel := abs
	if strings.has_prefix(abs, root) && len(abs) > len(root) && abs[len(root)] == '/' do rel = abs[len(root) + 1:]
	src := app.active_agent
	if src < 0 || src >= app.agent_count do return false
	if app.agents[src].kind == .Diff {
		// Already in the pane (a link inside it): stay on its target.
		diff_view_set_mode(app, .Files)
		fv_open(rel, line, col)
		return true
	}
	rel_c := strings.clone(rel, context.temp_allocator)
	diff_view_open(app, root, false)
	if diff_agent_idx(app) < 0 do return false
	if string(g_fv.idx_cwd[:g_fv.idx_cwd_len]) != diff_view_cwd() || g_fv.idx == nil do fv_index_request(diff_view_cwd())
	diff_view_set_mode(app, .Files)
	fv_open(rel_c, line, col)
	return true
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_file_ref_parse :: proc(t: ^testing.T) {
	Case :: struct {
		s:    string,
		code: bool,
		ok:   bool,
		path: string,
		line: i32,
		col:  i32,
	}
	cases := []Case{
		{"something.m:23", false, true, "something.m", 23, 0},
		{"src/app.ts:42:7,", false, true, "src/app.ts", 42, 7},
		{"(src/app.ts:42)", false, true, "src/app.ts", 42, 0},
		{"src/app.ts#L42", false, true, "src/app.ts", 42, 0},
		{"src/app.ts#L42C3", false, true, "src/app.ts", 42, 3},
		{"diri-odin/src/main.odin", false, true, "diri-odin/src/main.odin", 0, 0},
		{"/Users/x/a.c:7", false, true, "/Users/x/a.c", 7, 0},
		{"~/notes/todo.md", false, true, "~/notes/todo.md", 0, 0},
		{"file:///tmp/a.txt", false, true, "/tmp/a.txt", 0, 0},
		{"a.ts:10-20", false, true, "a.ts", 10, 0},
		{"README.md", true, true, "README.md", 0, 0},
		{"Makefile", true, true, "Makefile", 0, 0},
		{"README.md", false, false, "", 0, 0}, // bare name in prose needs a line
		{"e.g.", false, false, "", 0, 0},
		{"v1.2", true, false, "", 0, 0},
		{"https://x.com/a.ts", false, false, "", 0, 0},
		{"example.com/page.html", false, false, "", 0, 0},
		{"@pierre/trees", true, false, "", 0, 0},
		{"src/", true, false, "", 0, 0},
		{"12:30", false, false, "", 0, 0},
		{"src/main.odin(379:48)", false, true, "src/main.odin", 379, 48},
		{"Foo.cs(12,3):", false, true, "Foo.cs", 12, 3},
	}
	for c in cases {
		r, ok := file_ref_parse(c.s, c.code)
		testing.expectf(t, ok == c.ok, "%q ok=%v", c.s, ok)
		if !ok || !c.ok do continue
		testing.expect_value(t, r.path, c.path)
		testing.expect_value(t, r.line, c.line)
		testing.expect_value(t, r.col, c.col)
	}
	testing.expect(t, file_link_is_local("src/a.ts#L3") && file_link_is_local("diri-file:a.m:2"), "local links")
	testing.expect(t, !file_link_is_local("https://diri.sh") && !file_link_is_local("#heading"), "web links")
}

@(test)
test_file_ref_resolve :: proc(t: ^testing.T) {
	repo := cp_test_make_repo("links")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/pkg/sub", repo))
	_ = os.write_entire_file(fmt.tprintf("%s/pkg/sub/thing.m", repo), transmute([]u8)string("x\n"))
	sub := fmt.tprintf("%s/pkg", repo)
	// Relative to the session folder, then to the repository top, then by unique name.
	testing.expect(t, strings.has_suffix(file_ref_resolve("sub/thing.m", sub), "/pkg/sub/thing.m"), "relative to base")
	testing.expect(t, strings.has_suffix(file_ref_resolve("a.txt", sub), "/a.txt"), "relative to the top")
	testing.expect(t, strings.has_suffix(file_ref_resolve("thing.m", repo), "/pkg/sub/thing.m"), "unique name")
	testing.expect(t, strings.has_suffix(file_ref_resolve("./b/pkg/sub/thing.m", repo), "/pkg/sub/thing.m"), "diff b/ prefix")
	testing.expect_value(t, file_ref_resolve("nope.m", repo), "")
}

@(private = "file")
g_fl_test_ext_opened: [1024]u8
@(private = "file")
g_fl_test_ext_len: int

@(private = "file")
fl_test_capture_external :: proc(abs_path: string) {
	g_fl_test_ext_len = copy(g_fl_test_ext_opened[:], abs_path)
}

@(test)
test_file_opens_externally :: proc(t: ^testing.T) {
	testing.expect(t, file_opens_externally("cinema_studio.html"), "html opens externally")
	testing.expect(t, file_opens_externally("launch-video/v2/index.HTM"), "uppercase htm opens externally")
	testing.expect(t, !file_opens_externally("cinema_studio.html", 42), "html with line opens in editor")
	testing.expect(t, file_opens_externally("launch-video/out/diri-launch-x.mp4"), "mp4 opens externally")
	testing.expect(t, file_opens_externally("clips/demo.MOV", 1), "video always opens externally")
	testing.expect(t, file_opens_externally("a\\b\\demo.webm"), "windows separator video")
	testing.expect(t, !file_opens_externally("src/app.ts"), "TypeScript .ts stays in editor")
	testing.expect(t, !file_opens_externally("src/main.odin"), "code stays in editor")
	testing.expect(t, !file_opens_externally("assets/logo.png"), "image stays in preview")
	testing.expect(t, !file_opens_externally(".html"), "dotfile without basename does not match")
	testing.expect(t, !file_opens_externally("a.html/readme.txt"), "dir named .html does not match")

	repo := cp_test_make_repo("ext-links")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/v2", repo))
	_ = os.make_directory_all(fmt.tprintf("%s/out", repo))
	_ = os.write_entire_file(fmt.tprintf("%s/v2/cinema_studio.html", repo), transmute([]u8)string("<!doctype html>\n<h1>hi</h1>\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/out/diri-launch-x.mp4", repo), []u8{0, 0, 0, 0x18, 'f', 't', 'y', 'p'})

	sync.mutex_lock(&g_dterm_test_mu) // swaps file_open_external_hook
	defer sync.mutex_unlock(&g_dterm_test_mu)
	prev_hook := file_open_external_hook
	file_open_external_hook = fl_test_capture_external
	defer {
		file_open_external_hook = prev_hook
		g_fl_test_ext_len = 0
	}

	app := new(App_State)
	defer free(app)
	g_fl_test_ext_len = 0
	testing.expect(t, file_link_open(app, "diri-file:cinema_studio.html", repo), "html link opens externally")
	testing.expect(t, strings.has_suffix(string(g_fl_test_ext_opened[:g_fl_test_ext_len]), "/v2/cinema_studio.html"), "html path sent to default app")

	g_fl_test_ext_len = 0
	testing.expect(t, file_link_open(app, "diri-file:diri-launch-x.mp4", repo), "mp4 link opens externally")
	testing.expect(t, strings.has_suffix(string(g_fl_test_ext_opened[:g_fl_test_ext_len]), "/out/diri-launch-x.mp4"), "mp4 path sent to default app")

	// Explicit line number in HTML does not launch externally (attempts Files pane instead).
	g_fl_test_ext_len = 0
	_ = file_link_open(app, "diri-file:cinema_studio.html:2", repo)
	testing.expect_value(t, g_fl_test_ext_len, 0)
}
