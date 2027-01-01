package diri

// Diff data for the Changes pane.
//
// Data: a unified patch parsed into files -> hunks -> lines, then enriched on the background queue
// with syntax spans, word-level change ranges and (for expandable context) the new-side file text.
// Ranges:
//   Turn         pre/<N> (else turn/<N-1>) .. turn/<N> for the thread's latest checkpointed turn
//   Uncommitted  HEAD .. the work tree (tracked changes + untracked files read directly)
//   Branch       merge-base(HEAD, base) .. the work tree
// Uncommitted narrows to what is staged (HEAD .. index) or not (index .. work tree) with Diff_Filter.
// Results are cached per (cwd, thread, scope) and prefetched when a thread is focused, so the pane
// paints the last known diff immediately and swaps in the refreshed one when it lands. The view
// lives in diff_view.odin.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

DIFF_MAX_PATCH_BYTES :: 16 * 1024 * 1024

Diff_Line_Kind :: enum u8 {
	Context,
	Add,
	Del,
	No_Newline, // "\ No newline at end of file"
}

Diff_Line :: struct {
	text:   string, // without the leading ' ', '+', '-'
	old_no: i32,    // 0 when the line has no old side
	new_no: i32,
	kind:   Diff_Line_Kind,
	// Filled by diff_enrich on the background queue.
	tok_first: u32, // syntax spans: patch.toks[tok_first:][:tok_n]
	tok_n:     u32,
	wd_first:  u32, // changed-word ranges: patch.words[wd_first:][:wd_n]
	wd_n:      u32,
	pair:      i32, // the deleted/added line this one replaces (or is replaced by), -1 if none
}

// A line of new-side file text, used when hidden context is expanded.
Diff_Ctx_Line :: struct {
	text:      string,
	tok_first: u32,
	tok_n:     u32,
}

Diff_Hunk :: struct {
	header:     string, // the full "@@ -a,b +c,d @@ ctx" line
	old_start:  i32,
	old_count:  i32,
	new_start:  i32,
	new_count:  i32,
	first_line: int,
	line_count: int,
}

Diff_File_Status :: enum u8 {
	Modified,
	Added,
	Deleted,
	Renamed,
}

Diff_File :: struct {
	old_path:   string,
	new_path:   string,
	status:     Diff_File_Status,
	binary:     bool,
	too_large:  bool, // untracked file over the size cap: listed, not shown
	index_at:   i32, // full blob ids in patch.text, when Git supplied them
	additions:  int,
	deletions:  int,
	first_hunk: int,
	hunk_count: int,
	lang:       Syn_Lang,
	ctx_first:  i32, // new-side file lines in patch.ctx_lines, -1 when not loaded
	ctx_n:      i32,
}

// Every string slices into `text`, which the patch owns.
Diff_Patch :: struct {
	pictures:  ^Diff_Picture_Range,
	text:      string,
	files:     [dynamic]Diff_File,
	hunks:     [dynamic]Diff_Hunk,
	lines:     [dynamic]Diff_Line,
	truncated: bool,
	allocator: runtime.Allocator,
	toks:      [dynamic]Syn_Span,
	words:     [dynamic]Diff_Range,
	ctx_lines: [dynamic]Diff_Ctx_Line,
	ctx_texts: [dynamic]string, // owned file contents ctx_lines slice into
}

diff_patch_destroy :: proc(p: ^Diff_Patch) {
	if p.allocator.procedure == nil {
		p^ = {}
		return
	}
	if p.pictures != nil do free(p.pictures, p.allocator)
	delete(p.text, p.allocator)
	delete(p.files)
	delete(p.hunks)
	delete(p.lines)
	delete(p.toks)
	delete(p.words)
	delete(p.ctx_lines)
	for t in p.ctx_texts do delete(t, p.allocator)
	delete(p.ctx_texts)
	p^ = {}
}

diff_file_display_path :: proc(f: ^Diff_File) -> string {
	return f.status == .Deleted ? f.old_path : f.new_path
}

// "a/x y" or "\"a/x\"" -> "x y". Git C-quotes unusual names; core.quotePath=false keeps UTF-8 raw.
@(private = "file")
diff_strip_path :: proc(raw: string, prefix: string) -> string {
	p := strings.trim_right(raw, "\t\r")
	if len(p) >= 2 && p[0] == '"' && p[len(p) - 1] == '"' do p = p[1:len(p) - 1]
	if p == "/dev/null" do return ""
	if strings.has_prefix(p, prefix) do return p[len(prefix):]
	return p
}

@(private = "file")
diff_parse_range :: proc(s: string) -> (start, count: i32) {
	// "12,5" or "12" (count 1)
	comma := strings.index_byte(s, ',')
	if comma < 0 {
		n, _ := strconv.parse_int(s)
		return i32(n), 1
	}
	a, _ := strconv.parse_int(s[:comma])
	b, _ := strconv.parse_int(s[comma + 1:])
	return i32(a), i32(b)
}

// Parses `git diff --patch` output. `text` is cloned into `allocator`; the result owns it.
diff_parse_patch :: proc(text: string, allocator := context.allocator) -> Diff_Patch {
	p := Diff_Patch{allocator = allocator}
	p.text = strings.clone(text, allocator)
	p.files = make([dynamic]Diff_File, 0, 16, allocator)
	p.hunks = make([dynamic]Diff_Hunk, 0, 32, allocator)
	p.lines = make([dynamic]Diff_Line, 0, 256, allocator)

	cur := -1
	hunk := -1
	old_left, new_left: i32
	old_no, new_no: i32
	rest := p.text
	for line in strings.split_lines_iterator(&rest) {
		// Inside a hunk the counts decide what a line is, so "--- x" content is never a header.
		if hunk >= 0 && (old_left > 0 || new_left > 0) {
			h := &p.hunks[hunk]
			f := &p.files[cur]
			kind := Diff_Line_Kind.Context
			body := line
			c := len(line) > 0 ? line[0] : ' '
			switch c {
			case '+':
				kind = .Add
				body = line[1:]
			case '-':
				kind = .Del
				body = line[1:]
			case '\\':
				kind = .No_Newline
			case:
				if len(line) > 0 do body = line[1:]
			}
			dl := Diff_Line{text = body, kind = kind}
			switch kind {
			case .Add:
				new_no += 1
				new_left -= 1
				dl.new_no = new_no
				f.additions += 1
			case .Del:
				old_no += 1
				old_left -= 1
				dl.old_no = old_no
				f.deletions += 1
			case .Context:
				old_no += 1
				new_no += 1
				old_left -= 1
				new_left -= 1
				dl.old_no = old_no
				dl.new_no = new_no
			case .No_Newline:
			}
			append(&p.lines, dl)
			h.line_count += 1
			continue
		}
		if hunk >= 0 && len(line) > 0 && line[0] == '\\' {
			// "\ No newline" right after the hunk's last counted line.
			append(&p.lines, Diff_Line{text = line, kind = .No_Newline, pair = -1})
			p.hunks[hunk].line_count += 1
			continue
		}

		if strings.has_prefix(line, "diff --git ") {
			append(&p.files, Diff_File{first_hunk = len(p.hunks), ctx_first = -1})
			cur = len(p.files) - 1
			hunk = -1
			// Fallback names from "diff --git a/X b/Y" (exact when the names have no " b/").
			hdr := line[len("diff --git "):]
			if sep := strings.index(hdr, " b/"); sep > 0 {
				p.files[cur].old_path = diff_strip_path(hdr[:sep], "a/")
				p.files[cur].new_path = diff_strip_path(hdr[sep + 1:], "b/")
			}
			continue
		}
		if cur < 0 do continue
		f := &p.files[cur]
		switch {
		case strings.has_prefix(line, "index "):
			f.index_at = i32(uintptr(raw_data(line)) - uintptr(raw_data(p.text))) + len("index ")
		case strings.has_prefix(line, "@@ "):
			// "@@ -a,b +c,d @@ section"
			end := strings.index(line[3:], " @@")
			if end < 0 do continue
			ranges := line[3:3 + end]
			sp := strings.index_byte(ranges, ' ')
			if sp < 0 || len(ranges) < 2 do continue
			os_, oc := diff_parse_range(strings.trim_prefix(ranges[:sp], "-"))
			ns, nc := diff_parse_range(strings.trim_prefix(ranges[sp + 1:], "+"))
			append(&p.hunks, Diff_Hunk{
				header = line, old_start = os_, old_count = oc, new_start = ns, new_count = nc,
				first_line = len(p.lines),
			})
			hunk = len(p.hunks) - 1
			f.hunk_count += 1
			old_left, new_left = oc, nc
			old_no, new_no = os_ - 1, ns - 1
			if oc == 0 do old_no = os_
			if nc == 0 do new_no = ns
		case strings.has_prefix(line, "--- "):
			f.old_path = diff_strip_path(line[4:], "a/")
			if len(f.old_path) == 0 do f.status = .Added
		case strings.has_prefix(line, "+++ "):
			f.new_path = diff_strip_path(line[4:], "b/")
			if len(f.new_path) == 0 do f.status = .Deleted
		case strings.has_prefix(line, "new file mode"):
			f.status = .Added
		case strings.has_prefix(line, "deleted file mode"):
			f.status = .Deleted
		case strings.has_prefix(line, "rename from "):
			f.status = .Renamed
			f.old_path = diff_strip_path(line[len("rename from "):], "")
		case strings.has_prefix(line, "rename to "):
			f.status = .Renamed
			f.new_path = diff_strip_path(line[len("rename to "):], "")
		case strings.has_prefix(line, "Binary files "), strings.has_prefix(line, "GIT binary patch"):
			f.binary = true
		case line == "# diri: too large":
			f.too_large = true
		}
	}
	for &f in p.files {
		if f.status == .Added && len(f.old_path) > 0 && len(f.new_path) == 0 do f.new_path = f.old_path
		if f.status == .Deleted && len(f.new_path) > 0 && len(f.old_path) == 0 do f.old_path = f.new_path
	}
	return p
}

Diff_Numstat_Entry :: struct {
	path:      string,
	old_path:  string, // set for renames
	additions: int,
	deletions: int,
	binary:    bool,
}

// Parses `git diff --numstat -z`: "A\tD\tpath\0" or, for renames, "A\tD\t\0old\0new\0".
// Strings slice into `text`.
diff_parse_numstat :: proc(text: string, allocator := context.temp_allocator) -> []Diff_Numstat_Entry {
	out := make([dynamic]Diff_Numstat_Entry, 0, 16, allocator)
	rest := text
	for len(rest) > 0 {
		nul := strings.index_byte(rest, 0)
		rec := nul >= 0 ? rest[:nul] : rest
		rest = nul >= 0 ? rest[nul + 1:] : ""
		if len(rec) == 0 do continue
		t1 := strings.index_byte(rec, '\t')
		if t1 < 0 do continue
		t2 := strings.index_byte(rec[t1 + 1:], '\t')
		if t2 < 0 do continue
		t2 += t1 + 1
		e: Diff_Numstat_Entry
		a, d := rec[:t1], rec[t1 + 1:t2]
		if a == "-" || d == "-" {
			e.binary = true
		} else {
			e.additions, _ = strconv.parse_int(a)
			e.deletions, _ = strconv.parse_int(d)
		}
		e.path = rec[t2 + 1:]
		if len(e.path) == 0 {
			// Rename: the next two NUL-terminated fields are old and new.
			n1 := strings.index_byte(rest, 0)
			if n1 < 0 do break
			e.old_path = rest[:n1]
			rest = rest[n1 + 1:]
			n2 := strings.index_byte(rest, 0)
			e.path = n2 >= 0 ? rest[:n2] : rest
			rest = n2 >= 0 ? rest[n2 + 1:] : ""
		}
		append(&out, e)
	}
	return out[:]
}

// ── git queries (background only) ────────────────────────────────────────────

Diff_Scope :: enum u8 {
	Turn,
	Uncommitted,
	Branch,
	Commits,
}

// Which part of Uncommitted to show. The other scopes are always .All.
Diff_Filter :: enum u8 {
	All,
	Staged,
	Unstaged,
}

DIFF_GIT_DIFF_ARGS :: [?]string{
	"-c", "diff.relative=false", "-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false",
	"-c", "diff.suppressBlankEmpty=false", "diff", "--no-color", "--no-ext-diff", "--no-textconv",
	"--find-renames", "--submodule=short",
}

// `to` empty diffs `from` against the work tree (tracked files; untracked ones are added by
// diff_untracked_patch). The index is compared with `from` by {"--cached", from}, and with the work
// tree by {"--ours", ""} (a conflicted file then reads as an ordinary diff, not a combined one).
diff_git_patch :: proc(cwd, from, to: string) -> (string, bool) {
	args := make([dynamic]string, 0, 24, context.temp_allocator)
	base := DIFF_GIT_DIFF_ARGS
	append(&args, ..base[:])
	append(&args, "--patch", "--full-index", from)
	if len(to) > 0 do append(&args, to)
	return cp_git(cwd, args[:])
}

diff_git_numstat :: proc(cwd, from, to: string) -> (string, bool) {
	args := make([dynamic]string, 0, 24, context.temp_allocator)
	base := DIFF_GIT_DIFF_ARGS
	append(&args, ..base[:])
	append(&args, "--numstat", "-z", from)
	if len(to) > 0 do append(&args, to)
	return cp_git(cwd, args[:])
}

// Base branch for "Branch" scope: origin/HEAD, else origin/main|master, else main|master.
diff_resolve_base :: proc(cwd: string) -> (string, bool) {
	if sym, ok := cp_git(cwd, {"symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"}); ok && strings.has_prefix(sym, "refs/remotes/") {
		return sym[len("refs/remotes/"):], true
	}
	for cand in ([4]string{"origin/main", "origin/master", "main", "master"}) {
		if _, ok := cp_resolve_commit(cwd, cand); ok do return cand, true
	}
	return "", false
}

DIFF_EMPTY_TREE :: "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

// Resolves the two revisions for a scope. `to` is empty when the new side is the work tree.
// `label` describes the range for the header.
diff_resolve_range :: proc(cwd, thread_id: string, scope: Diff_Scope) -> (from, to, label: string, err: string) {
	switch scope {
	case .Turn:
		n := checkpoint_latest_turn(cwd, thread_id)
		if n <= 0 do return "", "", "", "No checkpoints for this session yet"
		to = checkpoint_turn_ref(thread_id, n)
		from = checkpoint_pre_ref(thread_id, n)
		if _, ok := cp_resolve_commit(cwd, from); !ok do from = checkpoint_turn_ref(thread_id, n - 1)
		if _, ok := cp_resolve_commit(cwd, from); !ok do return "", "", "", "This turn has no starting checkpoint"
		return from, to, fmt.tprintf("Turn %d", n), ""
	case .Uncommitted:
		if _, ok := cp_resolve_commit(cwd, "HEAD"); !ok {
			if _, rok := cp_git(cwd, {"rev-parse", "--git-dir"}); !rok do return "", "", "", "Not a git repository"
			return DIFF_EMPTY_TREE, "", "Uncommitted, no commits yet", ""
		}
		return "HEAD", "", "Uncommitted, vs HEAD", ""
	case .Branch:
		base, bok := diff_resolve_base(cwd)
		if !bok do return "", "", "", "No base branch found"
		mb, mok := cp_git(cwd, {"merge-base", "HEAD", base})
		if !mok || len(mb) == 0 do return "", "", "", "No merge-base with the base branch"
		return mb, "", fmt.tprintf("vs %s", base), ""
	case .Commits:
		return "", "", "Commits", "Select a commit"
	}
	return "", "", "", "Unknown scope"
}

// ── Untracked files and file contents (background only) ────────────────────

DIFF_UNTRACKED_MAX_FILES :: 400
DIFF_UNTRACKED_MAX_BYTES :: 8 * 1024 * 1024
DIFF_FILE_MAX_BYTES      :: 1024 * 1024
DIFF_CONTENT_MAX_BYTES   :: 24 * 1024 * 1024
DIFF_CONTENT_MAX_FILES   :: 300

diff_looks_binary :: proc(data: []u8) -> bool {
	n := min(len(data), 8000)
	for i in 0 ..< n do if data[i] == 0 do return true
	return false
}

// Unified-diff text adding every untracked (not ignored) file, read straight from disk.
// Embedded repositories ("dir/" entries) are skipped; oversized and binary files get a header only.
diff_untracked_patch :: proc(top: string, allocator := context.temp_allocator) -> string {
	out, ok := cp_git(top, {"ls-files", "-z", "--others", "--exclude-standard", "--full-name", "--", ":/"})
	if !ok || len(out) == 0 do return ""
	b := strings.builder_make(allocator)
	files, total := 0, 0
	rest := out
	for path in strings.split_iterator(&rest, "\x00") {
		if len(path) == 0 || path[len(path) - 1] == '/' do continue
		if strings.index_byte(path, '\n') >= 0 do continue
		fmt.sbprintf(&b, "diff --git a/%s b/%s\nnew file mode 100644\n", path, path)
		if diff_picture_path(path) {
			fmt.sbprintf(&b, "Binary files /dev/null and b/%s differ\n", path)
			continue
		}
		files += 1
		if files > DIFF_UNTRACKED_MAX_FILES || total > DIFF_UNTRACKED_MAX_BYTES {
			strings.write_string(&b, "# diri: too large\n")
			continue
		}
		full := fmt.tprintf("%s/%s", top, path)
		info, serr := os.stat(full, context.temp_allocator)
		if serr != nil || info.type != .Regular {
			continue
		}
		if info.size > DIFF_FILE_MAX_BYTES {
			strings.write_string(&b, "# diri: too large\n")
			continue
		}
		data, rerr := os.read_entire_file(full, context.temp_allocator)
		if rerr != nil do continue
		if diff_looks_binary(data) {
			fmt.sbprintf(&b, "Binary files /dev/null and b/%s differ\n", path)
			continue
		}
		if len(data) == 0 do continue
		total += len(data)
		diff_append_added_text(&b, path, string(data))
	}
	return strings.to_string(b)
}

diff_append_added_text :: proc(b: ^strings.Builder, path, text: string) {
	if len(text) == 0 do return
	nl := strings.count(text, "\n")
	no_eol := text[len(text) - 1] != '\n'
	if no_eol do nl += 1
	fmt.sbprintf(b, "--- /dev/null\n+++ b/%s\n@@ -0,0 +1,%d @@\n", path, nl)
	lines := text
	for ln in strings.split_lines_iterator(&lines) {
		strings.write_byte(b, '+')
		strings.write_string(b, ln)
		strings.write_byte(b, '\n')
	}
	if no_eol do strings.write_string(b, "\\ No newline at end of file\n")
}

// Runs git with `input` on stdin (via a private temp file; os.process_exec has no stdin pipe).
@(private = "file")
diff_git_stdin :: proc(cwd: string, args: []string, input: string) -> (string, bool) {
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if len(tmp_dir) == 0 do tmp_dir = "/tmp"
	@(static) seq: int
	seq += 1
	tmp := fmt.tprintf("%s/diri-diff-batch-%d-%d", strings.trim_right(tmp_dir, "/"), os.get_pid(), seq)
	if os.write_entire_file(tmp, transmute([]u8)input) != nil do return "", false
	defer os.remove(tmp)
	f, oerr := os.open(tmp)
	if oerr != nil do return "", false
	defer os.close(f)
	cmd := make([dynamic]string, 0, len(args) + 7, context.temp_allocator)
	append(&cmd, checkpoint_git_bin(), "-c", "core.quotePath=false", "-c", "core.fsmonitor=false")
	append(&cmd, ..args)
	st, stdout, _, err := proc_exec(os.Process_Desc{working_dir = cwd, command = cmd[:], stdin = f}, context.temp_allocator)
	if err != nil || !st.exited || st.exit_code != 0 do return "", false
	return string(stdout), true
}

// New-side text of each modified file (so hidden context can be expanded), indexed like p.files;
// "" when not loaded. Work-tree scopes read the files; revision scopes use one `cat-file --batch`.
diff_load_contents :: proc(p: ^Diff_Patch, top, to: string) -> []string {
	out := make([]string, len(p.files), context.temp_allocator)
	want := make([dynamic]int, 0, 16, context.temp_allocator)
	for &f, i in p.files {
		if f.binary || f.hunk_count == 0 || (f.status != .Modified && f.status != .Renamed) do continue
		if len(want) >= DIFF_CONTENT_MAX_FILES do break
		append(&want, i)
	}
	if len(want) == 0 do return out
	total := 0
	if len(to) == 0 {
		for i in want {
			full := fmt.tprintf("%s/%s", top, p.files[i].new_path)
			info, serr := os.stat(full, context.temp_allocator)
			if serr != nil || info.type != .Regular || info.size > DIFF_FILE_MAX_BYTES do continue
			if total + int(info.size) > DIFF_CONTENT_MAX_BYTES do break
			data, rerr := os.read_entire_file(full, context.temp_allocator)
			if rerr != nil || diff_looks_binary(data) do continue
			total += len(data)
			out[i] = string(data)
		}
		return out
	}
	req := strings.builder_make(context.temp_allocator)
	for i in want do fmt.sbprintf(&req, "%s:%s\n", to, p.files[i].new_path)
	res, ok := diff_git_stdin(top, {"cat-file", "--batch"}, strings.to_string(req))
	if !ok do return out
	rest := res
	for i in want {
		nl := strings.index_byte(rest, '\n')
		if nl < 0 do break
		hdr := rest[:nl]
		rest = rest[nl + 1:]
		if strings.has_suffix(hdr, " missing") || strings.has_suffix(hdr, " ambiguous") do continue
		sp := strings.last_index_byte(hdr, ' ')
		if sp < 0 do break
		size, sok := strconv.parse_int(hdr[sp + 1:])
		if !sok || size > len(rest) do break
		body := rest[:size]
		rest = rest[min(len(rest), size + 1):]
		if size > DIFF_FILE_MAX_BYTES || total + size > DIFF_CONTENT_MAX_BYTES || diff_looks_binary(transmute([]u8)body) do continue
		total += size
		out[i] = body
	}
	return out
}

// ── Enrichment: syntax spans, word ranges, expandable context (background only) ──

diff_enrich :: proc(p: ^Diff_Patch, contents: []string) {
	a := p.allocator
	p.toks = make([dynamic]Syn_Span, 0, len(p.lines) * 3 + 16, a)
	p.words = make([dynamic]Diff_Range, 0, 64, a)
	p.ctx_lines = make([dynamic]Diff_Ctx_Line, 0, 0, a)
	p.ctx_texts = make([dynamic]string, 0, 0, a)
	for &f, fi in p.files {
		f.lang = syn_lang_for_path(diff_file_display_path(&f))
		// New-side file text first: its spans are reused by the patch's context and added lines.
		if fi < len(contents) && len(contents[fi]) > 0 {
			text := strings.clone(contents[fi], a)
			append(&p.ctx_texts, text)
			f.ctx_first = i32(len(p.ctx_lines))
			st := Syn_State.None
			rest := text
			for ln in strings.split_lines_iterator(&rest) {
				first := u32(len(p.toks))
				st = syn_tokenize_line(f.lang, ln, st, &p.toks)
				append(&p.ctx_lines, Diff_Ctx_Line{text = ln, tok_first = first, tok_n = u32(len(p.toks)) - first})
			}
			f.ctx_n = i32(len(p.ctx_lines)) - f.ctx_first
		}
		for hi in f.first_hunk ..< f.first_hunk + f.hunk_count {
			h := &p.hunks[hi]
			st_old, st_new := Syn_State.None, Syn_State.None
			for li in h.first_line ..< h.first_line + h.line_count {
				ln := &p.lines[li]
				if ln.kind == .No_Newline do continue
				// Reuse the file text's spans when the line is on the new side and the text matches.
				if ln.kind != .Del && f.ctx_first >= 0 && ln.new_no > 0 && ln.new_no <= f.ctx_n {
					cl := p.ctx_lines[f.ctx_first + ln.new_no - 1]
					if cl.text == ln.text {
						ln.tok_first, ln.tok_n = cl.tok_first, cl.tok_n
						continue
					}
				}
				first := u32(len(p.toks))
				switch ln.kind {
				case .Del:
					st_old = syn_tokenize_line(f.lang, ln.text, st_old, &p.toks)
				case .Add:
					st_new = syn_tokenize_line(f.lang, ln.text, st_new, &p.toks)
				case .Context:
					st_new = syn_tokenize_line(f.lang, ln.text, st_new, &p.toks)
					st_old = st_new
				case .No_Newline:
				}
				ln.tok_first, ln.tok_n = first, u32(len(p.toks)) - first
			}
			// Pair each run of deletions with the additions right after it.
			li := h.first_line
			end := h.first_line + h.line_count
			for li < end {
				if p.lines[li].kind != .Del {
					li += 1
					continue
				}
				d0 := li
				for li < end && (p.lines[li].kind == .Del || p.lines[li].kind == .No_Newline) do li += 1
				a0 := li
				for li < end && (p.lines[li].kind == .Add || p.lines[li].kind == .No_Newline) do li += 1
				dels := make([dynamic]int, 0, 8, context.temp_allocator)
				adds := make([dynamic]int, 0, 8, context.temp_allocator)
				for k in d0 ..< a0 do if p.lines[k].kind == .Del do append(&dels, k)
				for k in a0 ..< li do if p.lines[k].kind == .Add do append(&adds, k)
				for k in 0 ..< min(len(dels), len(adds)) {
					dl := &p.lines[dels[k]]
					al := &p.lines[adds[k]]
					dl.pair, al.pair = i32(adds[k]), i32(dels[k])
					if len(dl.text) > 2000 || len(al.text) > 2000 do continue
					wa := make([dynamic]Diff_Range, 0, 4, context.temp_allocator)
					wb := make([dynamic]Diff_Range, 0, 4, context.temp_allocator)
					if diff_word_ranges(dl.text, al.text, &wa, &wb) {
						dl.wd_first, dl.wd_n = u32(len(p.words)), u32(len(wa))
						append(&p.words, ..wa[:])
						al.wd_first, al.wd_n = u32(len(p.words)), u32(len(wb))
						append(&p.words, ..wb[:])
					}
				}
			}
		}
	}
}

// Loads, parses and enriches one scope's diff. Background only. Strings in `label`/`err` are temp.
diff_load :: proc(cwd, tid: string, scope: Diff_Scope, allocator: runtime.Allocator, filter := Diff_Filter.All) -> (p: Diff_Patch, label: string, err: string) {
	from, to, lbl, rerr := diff_resolve_range(cwd, tid, scope)
	label = lbl
	old_rev, contents_rev := from, to
	if scope == .Uncommitted && len(rerr) == 0 {
		switch filter {
		case .All:
		case .Staged:
			from, to, contents_rev, label = "--cached", from, ":0", "Staged" // ":0:<path>" is the index's copy
		case .Unstaged:
			from, old_rev, label = "--ours", ":0", "Unstaged"
		}
	}
	if len(rerr) > 0 do return {}, label, rerr
	top, tok := cp_git(cwd, {"rev-parse", "--show-toplevel"})
	if !tok || len(top) == 0 do return {}, label, "Not a git repository"
	if len(to) == 0 {
		// Refresh the index's stat cache first (what `git status` does). Without it, a freshly
		// checked-out worktree has every entry "racily clean" and each diff re-hashes every tracked
		// file (measured: 320 ms -> 14 ms per diff on a 2.7k-file worktree). Contents are untouched;
		// if another git holds index.lock this simply fails and the diff runs on the stale cache.
		_, _ = cp_git(top, {"update-index", "-q", "--refresh"})
	}
	text, ok := diff_git_patch(top, from, to)
	if !ok do return {}, label, "git diff failed"
	if len(to) == 0 {
		if un := diff_untracked_patch(top); len(un) > 0 {
			text = len(text) > 0 ? strings.concatenate({text, "\n", un}, context.temp_allocator) : un
		}
	}
	truncated := false
	if len(text) > DIFF_MAX_PATCH_BYTES {
		cut := strings.last_index_byte(text[:DIFF_MAX_PATCH_BYTES], '\n')
		text = text[:max(0, cut)]
		truncated = true
	}
	p = diff_parse_patch(text, allocator)
	p.truncated = truncated
	contents := diff_load_contents(&p, top, contents_rev)
	diff_enrich(&p, contents)
	diff_picture_range(&p, top, old_rev, contents_rev)
	return p, label, ""
}

// ── Result cache + background queue ─────────────────────────────────────────

DIFF_CACHE_MAX :: 8

Diff_Result :: struct {
	cwd:       string, // heap
	tid:       string, // heap; empty for scopes that do not depend on the thread
	scope:     Diff_Scope,
	filter:    Diff_Filter,
	patch:     Diff_Patch,
	label:     string, // heap
	err:       string, // heap
	loaded_at: i64,
	load_ms:   f64,
	used:      u64,
	bytes:     int, // diff_result_bytes, for DIFF_CACHE_IDLE_BUDGET (diff_cache_budget.odin)
	serial:    u64, // unique per installed result (views key derived tables on it)
}

@(private = "file")
Diff_Req :: struct {
	cwd:   string, // heap
	tid:   string,
	scope: Diff_Scope,
	filter: Diff_Filter,
}

@(private = "file") g_diff_cache:     [DIFF_CACHE_MAX]^Diff_Result
@(private = "file") g_diff_use_seq:   u64
@(private = "file") g_diff_queue:     [dynamic]Diff_Req
@(private = "file") g_diff_job:       Diff_Req
@(private = "file") g_diff_job_busy:  bool
@(private = "file") g_diff_job_out:   ^Diff_Result
@(private = "file") g_diff_serial:    u64

@(private = "file")
diff_heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

// The thread id only matters for the Turn scope.
diff_key_tid :: proc(scope: Diff_Scope, tid: string) -> string {
	return scope == .Turn ? tid : ""
}

@(private = "file")
diff_req_matches :: proc(r: Diff_Req, cwd, tid: string, scope: Diff_Scope, filter: Diff_Filter) -> bool {
	return r.scope == scope && r.filter == filter && r.cwd == cwd && r.tid == diff_key_tid(scope, tid)
}

@(private = "file")
diff_req_free :: proc(r: ^Diff_Req) {
	delete(r.cwd, diff_heap())
	delete(r.tid, diff_heap())
	r^ = {}
}

diff_result_free :: proc(r: ^Diff_Result) {
	if r == nil do return
	h := diff_heap()
	delete(r.cwd, h)
	delete(r.tid, h)
	delete(r.label, h)
	delete(r.err, h)
	diff_patch_destroy(&r.patch)
	free(r, h)
}

diff_cache_get :: proc(cwd, tid: string, scope: Diff_Scope, filter := Diff_Filter.All) -> ^Diff_Result {
	ktid := diff_key_tid(scope, tid)
	for r in g_diff_cache {
		if r != nil && r.scope == scope && r.filter == filter && r.cwd == cwd && r.tid == ktid {
			g_diff_use_seq += 1
			r.used = g_diff_use_seq
			return r
		}
	}
	return nil
}

// Normalizes a clickable chat file link ("diri-file:src/a.odin:42", "file:///repo/src/a.odin",
// "./b/src/a.odin#L10", etc.) into a clean path suitable for matching against Diff_File entries.
@(private = "file")
diff_link_norm_path :: proc(cwd, raw_link_url: string) -> string {
	s := raw_link_url
	if strings.has_prefix(s, FILE_LINK_SCHEME) do s = s[len(FILE_LINK_SCHEME):]
	ref, ok := file_ref_parse(s, true)
	if !ok || len(ref.path) == 0 do return ""
	p := path_own(ref.path)
	clean_cwd := strings.trim_right(path_own(strings.trim_space(cwd)), "/")
	if len(clean_cwd) > 0 && strings.has_prefix(p, clean_cwd) && len(p) > len(clean_cwd) && p[len(clean_cwd)] == '/' {
		p = p[len(clean_cwd) + 1:]
	}
	for strings.has_prefix(p, "./") do p = p[2:]
	if strings.has_prefix(p, "a/") || strings.has_prefix(p, "b/") do p = p[2:]
	return strings.trim_left(p, "/")
}

@(private = "file")
diff_path_boundary_match :: proc(candidate, target: string) -> bool {
	if len(candidate) == 0 || len(target) == 0 do return false
	if candidate == target do return true
	if len(candidate) > len(target) && strings.has_suffix(candidate, target) && candidate[len(candidate) - len(target) - 1] == '/' {
		return true
	}
	if len(target) > len(candidate) && strings.has_suffix(target, candidate) && target[len(target) - len(candidate) - 1] == '/' {
		return true
	}
	return false
}

// Pure lookup (tested): finds whether `raw_link_url` refers to a file in `patch`.
// Returns the matched file's display path and index inside `patch.files`.
diff_patch_find_file :: proc(patch: ^Diff_Patch, cwd, raw_link_url: string) -> (matched_path: string, file_idx: int, ok: bool) {
	if patch == nil || len(patch.files) == 0 do return "", -1, false
	target := diff_link_norm_path(cwd, raw_link_url)
	if len(target) == 0 do return "", -1, false

	// Pass 1: exact match on new_path or old_path.
	for &f, fi in patch.files {
		if f.new_path == target || f.old_path == target {
			return diff_file_display_path(&f), fi, true
		}
	}
	// Pass 2: path-boundary suffix match (e.g. "main.odin" -> "diri-odin/src/main.odin"
	// or "/abs/worktree/src/main.odin" -> "src/main.odin"), only if unambiguous.
	best := -1
	for &f, fi in patch.files {
		if diff_path_boundary_match(f.new_path, target) || diff_path_boundary_match(f.old_path, target) {
			if best >= 0 do return "", -1, false // ambiguous basename across multiple changed files
			best = fi
		}
	}
	if best >= 0 {
		return diff_file_display_path(&patch.files[best]), best, true
	}
	return "", -1, false
}

changes_link_path :: proc(cwd, raw: string) -> string {
	s := strings.trim_prefix(raw,FILE_LINK_SCHEME)
	if ref,ok := file_ref_parse(s,true); ok do s = ref.path
	return changes_project_rel(cwd,strings.trim_prefix(s,"./"))
}

// Non-blocking lookup against cached diffs for the active session (zero git calls on right-click).
diff_session_find_file :: proc(cwd, tid, raw_link_url: string) -> (matched_path: string, scope: Diff_Scope, ok: bool) {
	clean := strings.trim_right(strings.trim_space(cwd), "/")
	if len(clean) == 0 do return "", .Uncommitted, false

	if m := g_dv.multi; m != nil && path_same(m.cwd,clean) {
		if m.tid == tid && !m.scanning && !m.suspended {
			if i := changes_find(m.snap,changes_link_path(clean,raw_link_url)); i >= 0 do return m.snap.files[i].project,.Uncommitted,true
		}
		return "",.Uncommitted,false
	}
	// Check the currently open Changes view first if it targets this folder.
	if g_dv.multi == nil && g_dv.res != nil && g_dv.res.cwd == clean {
		if mp, _, found := diff_patch_find_file(&g_dv.res.patch, clean, raw_link_url); found {
			return mp, g_dv.res.scope, true
		}
	}
	// Then check prefetched/cached scopes for this session.
	for sc in ([3]Diff_Scope{.Uncommitted, .Branch, .Turn}) {
		if r := diff_cache_get(clean, tid, sc); r != nil {
			if mp, _, found := diff_patch_find_file(&r.patch, clean, raw_link_url); found {
				return mp, sc, true
			}
		}
	}
	return "", .Uncommitted, false
}

diff_is_loading :: proc(cwd, tid: string, scope: Diff_Scope, filter := Diff_Filter.All) -> bool {
	if g_diff_job_busy && diff_req_matches(g_diff_job, cwd, tid, scope, filter) do return true
	for r in g_diff_queue do if diff_req_matches(r, cwd, tid, scope, filter) do return true
	return false
}

// Queues a load. `urgent` puts it ahead of prefetches. A request already queued is not repeated;
// one already running is queued again only when `urgent` (the work tree may have changed since).
diff_request :: proc(cwd, tid: string, scope: Diff_Scope, urgent := false, filter := Diff_Filter.All) {
	if len(cwd) == 0 || scope == .Commits do return
	for r, i in g_diff_queue {
		if diff_req_matches(r, cwd, tid, scope, filter) {
			if urgent && i > 0 {
				moved := r
				ordered_remove(&g_diff_queue, i)
				inject_at(&g_diff_queue, 0, moved)
			}
			return
		}
	}
	if g_diff_job_busy && diff_req_matches(g_diff_job, cwd, tid, scope, filter) && !urgent do return
	if g_diff_queue == nil do g_diff_queue = make([dynamic]Diff_Req, 0, 8, diff_heap())
	h := diff_heap()
	req := Diff_Req{cwd = strings.clone(cwd, h), tid = strings.clone(diff_key_tid(scope, tid), h), scope = scope, filter = filter}
	if urgent do inject_at(&g_diff_queue, 0, req)
	else do append(&g_diff_queue, req)
	diff_queue_pump()
}

@(private = "file")
diff_queue_pump :: proc() {
	if g_diff_job_busy || len(g_diff_queue) == 0 do return
	g_diff_job = g_diff_queue[0]
	ordered_remove(&g_diff_queue, 0)
	g_diff_job_busy = true
	g_diff_job_out = nil
	diri_os_dispatch_async_bg(diff_job_work, diff_job_done, nil)
}

@(private = "file")
diff_job_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	h := diff_heap()
	t0 := time.tick_now()
	p, label, err := diff_load(g_diff_job.cwd, g_diff_job.tid, g_diff_job.scope, h, g_diff_job.filter)
	r := new(Diff_Result, h)
	r.cwd = strings.clone(g_diff_job.cwd, h)
	r.tid = strings.clone(g_diff_job.tid, h)
	r.scope = g_diff_job.scope
	r.filter = g_diff_job.filter
	r.patch = p
	r.label = strings.clone(label, h)
	r.err = strings.clone(err, h)
	r.loaded_at = diri_now_unix()
	r.load_ms = time.duration_milliseconds(time.tick_since(t0))
	r.bytes = diff_result_bytes(r)
	g_diff_job_out = r
}

@(private = "file")
diff_job_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	r := g_diff_job_out
	g_diff_job_out = nil
	diff_req_free(&g_diff_job)
	g_diff_job_busy = false
	if r != nil do diff_cache_install(r)
	diff_queue_pump()
	diri_os_request_render()
}

// Puts a fresh result in the cache, replacing the same key (the view swaps to it) or evicting the
// least recently used entry the view is not showing.
diff_cache_install :: proc(r: ^Diff_Result) {
	g_diff_use_seq += 1
	g_diff_serial += 1
	r.serial = g_diff_serial
	r.used = g_diff_use_seq
	slot := -1
	for c, i in g_diff_cache {
		if c != nil && c.scope == r.scope && c.filter == r.filter && c.cwd == r.cwd && c.tid == r.tid {
			slot = i
			break
		}
	}
	if slot < 0 {
		for c, i in g_diff_cache {
			if c == nil {
				slot = i
				break
			}
		}
	}
	if slot < 0 {
		oldest: u64 = max(u64)
		for c, i in g_diff_cache {
			if c != nil && !diff_view_shows(c) && c.used < oldest {
				oldest = c.used
				slot = i
			}
		}
	}
	if slot < 0 {
		diff_result_free(r)
		return
	}
	old := g_diff_cache[slot]
	g_diff_cache[slot] = r
	diff_view_on_result(old, r)
	if old != nil do diff_result_free(old)
	diff_cache_trim()
}

// Frees cached results the view isn't showing until they fit DIFF_CACHE_IDLE_BUDGET
// (diff_cache_budget.odin). Cheap: eight slots.
diff_cache_trim :: proc() {
	shown: ^Diff_Result
	if diff_view_is_open(&g_app) do for c in g_diff_cache do if c != nil && diff_view_shows(c) do shown = c
	drop := make([dynamic]int, 0, DIFF_CACHE_MAX, context.temp_allocator)
	diff_cache_pick_evictions(g_diff_cache[:], shown, DIFF_CACHE_IDLE_BUDGET, &drop)
	for i in drop {
		if diff_view_shows(g_diff_cache[i]) do diff_view_let_go()
		diff_result_free(g_diff_cache[i])
		g_diff_cache[i] = nil
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────

DIFF_TEST_PATCH :: `diff --git a/src/a.txt b/src/a.txt
index 1111111..2222222 100644
--- a/src/a.txt
+++ b/src/a.txt
@@ -1,3 +1,4 @@ fn main
 one
-two
+TWO
 three
+four
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
index 3333333..0000000
--- a/gone.txt
+++ /dev/null
@@ -1 +0,0 @@
-bye
\ No newline at end of file
diff --git a/new file.txt b/new file.txt
new file mode 100644
index 0000000..4444444
--- /dev/null
+++ b/new file.txt
@@ -0,0 +1,2 @@
+--- not a header
++++ also not
diff --git a/old.txt b/renamed.txt
similarity index 100%
rename from old.txt
rename to renamed.txt
diff --git a/img.png b/img.png
index 5555555..6666666 100644
Binary files a/img.png and b/img.png differ
`

@(test)
test_diff_parse_patch :: proc(t: ^testing.T) {
	p := diff_parse_patch(DIFF_TEST_PATCH)
	defer diff_patch_destroy(&p)
	testing.expect_value(t, len(p.files), 5)
	if len(p.files) != 5 do return

	a := &p.files[0]
	testing.expect_value(t, a.new_path, "src/a.txt")
	testing.expect_value(t, a.status, Diff_File_Status.Modified)
	testing.expect_value(t, a.additions, 2)
	testing.expect_value(t, a.deletions, 1)
	testing.expect_value(t, a.hunk_count, 1)
	h := p.hunks[a.first_hunk]
	testing.expect_value(t, h.old_start, 1)
	testing.expect_value(t, h.new_count, 4)
	testing.expect_value(t, h.line_count, 5)
	l := p.lines[h.first_line + 2] // "+TWO"
	testing.expect_value(t, l.kind, Diff_Line_Kind.Add)
	testing.expect_value(t, l.text, "TWO")
	testing.expect_value(t, l.new_no, 2)
	testing.expect_value(t, l.old_no, 0)
	last := p.lines[h.first_line + 4] // "+four" is new line 4
	testing.expect_value(t, last.new_no, 4)
	ctx := p.lines[h.first_line + 3] // " three": old 3, new 3
	testing.expect_value(t, ctx.old_no, 3)
	testing.expect_value(t, ctx.new_no, 3)

	g := &p.files[1]
	testing.expect_value(t, g.status, Diff_File_Status.Deleted)
	testing.expect_value(t, diff_file_display_path(g), "gone.txt")
	testing.expect_value(t, g.deletions, 1)
	gh := p.hunks[g.first_hunk]
	testing.expect_value(t, gh.line_count, 2) // "-bye" + "\ No newline"
	testing.expect_value(t, p.lines[gh.first_line + 1].kind, Diff_Line_Kind.No_Newline)

	n := &p.files[2]
	testing.expect_value(t, n.status, Diff_File_Status.Added)
	testing.expect_value(t, n.new_path, "new file.txt")
	testing.expect_value(t, n.additions, 2) // content lines that look like headers stay content
	testing.expect_value(t, p.lines[p.hunks[n.first_hunk].first_line].text, "--- not a header")

	r := &p.files[3]
	testing.expect_value(t, r.status, Diff_File_Status.Renamed)
	testing.expect_value(t, r.old_path, "old.txt")
	testing.expect_value(t, r.new_path, "renamed.txt")
	testing.expect_value(t, r.hunk_count, 0)

	testing.expect(t, p.files[4].binary, "binary detected")

	ns := diff_parse_numstat("2\t1\tsrc/a.txt\x00-\t-\timg.png\x000\t0\t\x00old.txt\x00renamed.txt\x00")
	testing.expect_value(t, len(ns), 3)
	if len(ns) == 3 {
		testing.expect_value(t, ns[0].additions, 2)
		testing.expect_value(t, ns[0].path, "src/a.txt")
		testing.expect(t, ns[1].binary, "numstat binary")
		testing.expect_value(t, ns[2].old_path, "old.txt")
		testing.expect_value(t, ns[2].path, "renamed.txt")
	}
}

@(test)
test_diff_turn_range_against_checkpoints :: proc(t: ^testing.T) {
	repo := cp_test_make_repo("diff")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	tid := "t-diff"
	_, ok0 := checkpoint_capture(repo, checkpoint_pre_ref(tid, 1), checkpoint_turn_ref(tid, 0))
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", repo), transmute([]u8)string("one\n2\nthree\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/untracked.txt", repo), transmute([]u8)string("u\n"))
	_, ok1 := checkpoint_capture(repo, checkpoint_turn_ref(tid, 1))
	testing.expect(t, ok0 && ok1, "captures")

	from, to, label, err := diff_resolve_range(repo, tid, .Turn)
	testing.expect_value(t, err, "")
	testing.expect_value(t, label, "Turn 1")
	text, ok := diff_git_patch(repo, from, to)
	testing.expect(t, ok, "patch")
	p := diff_parse_patch(text)
	defer diff_patch_destroy(&p)
	testing.expect_value(t, len(p.files), 2)
	num, nok := diff_git_numstat(repo, from, to)
	testing.expect(t, nok, "numstat")
	testing.expect_value(t, len(diff_parse_numstat(num)), 2)

	// Uncommitted: work tree vs HEAD, untracked files read from disk; the real index is untouched.
	_ = os.write_entire_file(fmt.tprintf("%s/bin.dat", repo), []u8{1, 0, 2, 3})
	up, _, uerr := diff_load(repo, tid, .Uncommitted, context.allocator)
	defer diff_patch_destroy(&up)
	testing.expect_value(t, uerr, "")
	names := make([dynamic]string, context.temp_allocator)
	for &f in up.files do append(&names, diff_file_display_path(&f))
	testing.expectf(t, len(up.files) == 3, "a.txt, bin.dat, untracked.txt: %v", names[:])
	for &f in up.files {
		switch diff_file_display_path(&f) {
		case "untracked.txt":
			testing.expect_value(t, f.status, Diff_File_Status.Added)
			testing.expect_value(t, f.additions, 1)
		case "bin.dat":
			testing.expect(t, f.binary, "binary untracked file")
		case "a.txt":
			testing.expect_value(t, f.status, Diff_File_Status.Modified)
			testing.expect(t, f.ctx_first >= 0, "new-side text loaded for context expansion")
			testing.expect(t, up.lines[up.hunks[f.first_hunk].first_line].pair >= -1, "lines enriched")
		}
	}
	st, _ := cp_git(repo, {"status", "--porcelain"})
	testing.expect(t, strings.contains(st, "?? untracked.txt"), "untracked file still untracked")

	// Turn scope reads the new side from the checkpoint commit (cat-file --batch).
	tp, tlabel, terr := diff_load(repo, tid, .Turn, context.allocator)
	defer diff_patch_destroy(&tp)
	testing.expect_value(t, terr, "")
	testing.expect_value(t, tlabel, "Turn 1")
	for &f in tp.files {
		if diff_file_display_path(&f) == "a.txt" do testing.expect(t, f.ctx_first >= 0 && f.ctx_n == 3, "turn context loaded")
	}
}
