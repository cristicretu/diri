package move

// Moving a live agent session to another machine: its code and its conversation.
//
// Shared by both ends: the app (src/machine_move.odin) packs and applies on this Mac, and the host
// helper does the same on a host (host/main.odin: `move-out` packs, `move-in` applies), so a session
// can go Mac -> host, host -> Mac and host -> host with one implementation.
//
// What a pack carries:
//   code        the commits the source has that no remote has (a git bundle of HEAD --not --remotes),
//               the branch name and HEAD, staged and unstaged changes (two binary patches, so the
//               index survives), and every untracked file git doesn't ignore
//   transcript  the conversation file (Claude: ~/.claude/projects/<cwd as a name>/<id>.jsonl, Codex:
//               ~/.codex/sessions/<y>/<m>/<d>/rollout-…-<id>.jsonl), placed where the agent on the
//               target looks for it: Claude names its folder after the cwd, so it moves with the cwd
//   meta        what the target needs to put it all back (and the source tree's fingerprint)
//   checkpoints a chat's per-turn snapshots (refs/diri/checkpoints/<thread>/…), in the same bundle,
//               when there are any; best effort: a move never fails over them
//
// Only Claude's and Codex's conversations are carried: they are files whose place is known. Any
// other agent moves its code and starts a new conversation on the target.
//
// Applying never overwrites someone's work: a target checkout is used only when it is clean, or when
// its fingerprint is one the app recorded when a session last left that tree (the edits there are
// the ones that moved away). Anything else fails with a sentence before the tree is touched.
//
// The fingerprint of a tree: HEAD, both patches and every untracked file, hashed. Both machines
// compute it with their own git from the tree, so "what I left here" is recognisable on return.
//
// Git always runs as an argv (never a shell string), with prompts off.

import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import rp "../rproto"

MAGIC :: "DIRIMOVE1\n"
MAX_UNTRACKED :: 200 << 20 // untracked bytes a move carries; more is almost always build output
MAX_STREAM :: 2 << 30

Meta :: struct {
	branch:     string, // "" = detached HEAD
	head:       string,
	origin_url: string,
	origin_key: string,
	repo_name:  string,
	subdir:     string, // the session's cwd inside the repository ("" = its top)
	fp:         string, // the source tree's fingerprint
	agent:      string, // "Claude", "Codex", "Shell"
	conv:       string, // conversation id ("" = none to carry)
	codex_rel:  string, // Codex: the transcript's path under sessions/
	bundle:     bool,
	checkpoints: string, // a chat's checkpoint refs (refs/diri/checkpoints/<thread>) carried in the bundle
}

Request :: struct {
	// move-in
	hint:     string,   // the target's checkout of this repository ("" = look for one, else clone)
	allow:    []string, // fingerprints of trees a session left behind on the target: safe to replace
	wt_root:  string,   // where new worktrees go
	// move-out
	cwd:      string,   // "" = this host's checkout of `origin`
	origin:   string,   // origin key (a chat on a host whose folder the host picks)
	checkpoints: string, // refs to carry along (a chat's checkpoints), "" = none
	agent:    string,
	conv:     string,
	pid:      i32,      // the agent's process (finds its conversation; with wait_pid, waited for)
	wait_pid: bool,
}

File :: struct {
	path: string,
	mode: u32, // 0o755 / 0o644, or SYMLINK (data is the link target)
	data: []u8,
}

SYMLINK :: u32(0o120000)

Pack :: struct {
	meta:       Meta,
	bundle:     []u8,
	staged:     []u8,
	unstaged:   []u8,
	transcript: []u8,
	files:      [dynamic]File,
}

Result :: struct {
	cwd: string, // where the session continues on the target
	fp:  string, // the target tree's fingerprint after applying
}

// ── Stream ───────────────────────────────────────────────────────────────────
// MAGIC, then entries: tag u8, name (u32 len + bytes), mode u32, data (u64 len + bytes).

Tag :: enum u8 {
	End        = 'e',
	Request    = 'r',
	Meta       = 'm',
	Bundle     = 'b',
	Staged     = 's',
	Unstaged   = 'u',
	File       = 'f',
	Transcript = 't',
}

@(private)
put :: proc(out: ^[dynamic]u8, tag: Tag, name: string, mode: u32, data: []u8) {
	append(out, u8(tag))
	n := u32(len(name))
	append(out, u8(n), u8(n >> 8), u8(n >> 16), u8(n >> 24))
	append(out, name)
	append(out, u8(mode), u8(mode >> 8), u8(mode >> 16), u8(mode >> 24))
	d := u64(len(data))
	for i in 0 ..< 8 do append(out, u8(d >> (8 * uint(i))))
	append(out, ..data)
}

encode :: proc(out: ^[dynamic]u8, req: ^Request, p: ^Pack) {
	append(out, MAGIC)
	if req != nil {
		js, _ := json.marshal(req^, allocator = context.temp_allocator)
		put(out, .Request, "", 0, js)
	}
	if p != nil {
		js, _ := json.marshal(p.meta, allocator = context.temp_allocator)
		put(out, .Meta, "", 0, js)
		if len(p.bundle) > 0 do put(out, .Bundle, "", 0, p.bundle)
		if len(p.staged) > 0 do put(out, .Staged, "", 0, p.staged)
		if len(p.unstaged) > 0 do put(out, .Unstaged, "", 0, p.unstaged)
		for f in p.files do put(out, .File, f.path, f.mode, f.data)
		if len(p.transcript) > 0 do put(out, .Transcript, "", 0, p.transcript)
	}
	put(out, .End, "", 0, nil)
}

// Slices point into `data`; strings in the request and meta are allocated.
decode :: proc(data: []u8) -> (req: Request, has_req: bool, p: Pack, has_pack: bool, ok: bool) {
	if !strings.has_prefix(string(data), MAGIC) do return
	off := len(MAGIC)
	u32_at :: proc(b: []u8, o: int) -> u32 {return u32(b[o]) | u32(b[o + 1]) << 8 | u32(b[o + 2]) << 16 | u32(b[o + 3]) << 24}
	for {
		if off + 5 > len(data) do return
		tag := Tag(data[off])
		nl := int(u32_at(data, off + 1))
		off += 5
		if nl < 0 || off + nl + 12 > len(data) do return
		name := string(data[off:off + nl])
		off += nl
		mode := u32_at(data, off)
		off += 4
		dl: u64 = 0
		for i in 0 ..< 8 do dl |= u64(data[off + i]) << (8 * uint(i))
		off += 8
		if dl > u64(len(data) - off) do return
		body := data[off:off + int(dl)]
		off += int(dl)
		switch tag {
		case .End:
			ok = true
			return
		case .Request:
			if json.unmarshal(body, &req) != nil do return
			has_req = true
		case .Meta:
			if json.unmarshal(body, &p.meta) != nil do return
			has_pack = true
		case .Bundle:
			p.bundle = body
		case .Staged:
			p.staged = body
		case .Unstaged:
			p.unstaged = body
		case .File:
			append(&p.files, File{path = name, mode = mode, data = body})
		case .Transcript:
			p.transcript = body
		case:
			return
		}
	}
}

// ── Git ──────────────────────────────────────────────────────────────────────

@(private)
git_env :: proc() -> []string {
	envs, _ := os.environ(context.temp_allocator)
	out := make([dynamic]string, 0, len(envs) + 4, context.temp_allocator)
	has_ssh_cmd := false
	for e in envs {
		k := e[:max(0, strings.index_byte(e, '='))]
		switch k {
		case "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_TERMINAL_PROMPT", "LC_ALL", "GIT_PAGER", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR":
			continue
		case "GIT_SSH_COMMAND":
			has_ssh_cmd = true
		}
		append(&out, e)
	}
	append(&out, "GIT_TERMINAL_PROMPT=0", "LC_ALL=C", "GIT_PAGER=cat")
	if !has_ssh_cmd do append(&out, "GIT_SSH_COMMAND=ssh -o BatchMode=yes")
	return out[:]
}

// Runs git in `dir`. Output goes through files, not pipes: nothing spins while git works.
git :: proc(dir: string, args: ..string) -> (out: string, ok: bool, err: string) {
	cmd := make([]string, len(args) + 1, context.temp_allocator)
	cmd[0] = "git"
	copy(cmd[1:], args)
	fo, e1 := os.create_temp_file("", "diri-move-out-*")
	if e1 != nil do return "", false, "couldn't make a temporary file"
	fe, e2 := os.create_temp_file("", "diri-move-err-*")
	if e2 != nil {
		os.close(fo)
		return "", false, "couldn't make a temporary file"
	}
	opath := strings.clone(os.name(fo), context.temp_allocator)
	epath := strings.clone(os.name(fe), context.temp_allocator)
	defer {
		os.close(fo)
		os.close(fe)
		_ = os.remove(opath)
		_ = os.remove(epath)
	}
	p, serr := os.process_start({working_dir = dir, command = cmd, env = git_env(), stdout = fo, stderr = fe})
	if serr != nil do return "", false, "git isn't installed"
	st, werr := os.process_wait(p)
	if werr != nil do return "", false, "git didn't finish"
	odata, _ := os.read_entire_file_from_path(opath, context.temp_allocator)
	edata, _ := os.read_entire_file_from_path(epath, context.temp_allocator)
	out = string(odata)
	if !st.success || st.exit_code != 0 {
		return out, false, strings.trim_space(string(edata))
	}
	return out, true, ""
}

@(private)
git_line :: proc(dir: string, args: ..string) -> (string, bool) {
	out, ok, _ := git(dir, ..args)
	return strings.trim_space(out), ok
}

DIFF_ARGS :: []string{"--binary", "--full-index", "--no-color", "--no-ext-diff", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/"}

// ── Trees ────────────────────────────────────────────────────────────────────

Tree :: struct {
	top:      string,
	head:     string,
	branch:   string,
	staged:   []u8,
	unstaged: []u8,
	files:    [dynamic]File,
	fp:       string,
	clean:    bool,
}

hex :: proc(b: []u8, allocator := context.temp_allocator) -> string {
	H := "0123456789abcdef"
	out := make([]u8, len(b) * 2, allocator)
	for x, i in b {
		out[2 * i] = H[x >> 4]
		out[2 * i + 1] = H[x & 15]
	}
	return string(out)
}

// The tree's state at `dir` (any folder inside the checkout).
collect :: proc(dir: string, with_data := true) -> (t: Tree, err: string) {
	top, ok := git_line(dir, "rev-parse", "--show-toplevel")
	if !ok || len(top) == 0 do return t, "This session's folder isn't in a git repository"
	t.top = top
	head, hok := git_line(top, "rev-parse", "--verify", "-q", "HEAD")
	if !hok || len(head) == 0 do return t, "The repository has no commits yet"
	t.head = head
	t.branch, _ = git_line(top, "symbolic-ref", "--short", "-q", "HEAD")
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "diff", "--cached")
	append(&args, ..DIFF_ARGS)
	staged, sok, serr := git(top, ..args[:])
	if !sok do return t, fmt.tprintf("Couldn't read the changes: %s", first_line(serr))
	ordered_remove(&args, 1)
	unstaged, uok, uerr := git(top, ..args[:])
	if !uok do return t, fmt.tprintf("Couldn't read the changes: %s", first_line(uerr))
	t.staged = transmute([]u8)staged
	t.unstaged = transmute([]u8)unstaged
	list, lok, lerr := git(top, "ls-files", "--others", "--exclude-standard", "-z")
	if !lok do return t, fmt.tprintf("Couldn't list new files: %s", first_line(lerr))
	paths := strings.split(list, "\x00", context.temp_allocator)
	slice.sort(paths)
	total := 0
	h: hash.Context
	hash.init(&h, .SHA256)
	hash.update(&h, transmute([]u8)head)
	hash.update(&h, []u8{0})
	hash.update(&h, t.staged)
	hash.update(&h, []u8{0})
	hash.update(&h, t.unstaged)
	for path in paths {
		if len(path) == 0 do continue
		full := strings.concatenate({top, "/", path}, context.temp_allocator)
		fi, serr := os.lstat(full, context.temp_allocator)
		if serr != nil do continue
		f := File{path = path}
		if fi.type == .Symlink {
			target, _ := os.read_link(full, context.temp_allocator)
			f.mode = SYMLINK
			f.data = transmute([]u8)target
		} else if fi.type == .Regular {
			f.mode = .Execute_User in fi.mode ? 0o755 : 0o644
			total += int(fi.size)
			if total > MAX_UNTRACKED do return t, fmt.tprintf("There are more than %d MB of new files git doesn't ignore", MAX_UNTRACKED >> 20)
			data, rerr := os.read_entire_file_from_path(full, context.temp_allocator)
			if rerr != nil do return t, fmt.tprintf("Couldn't read %s", path)
			f.data = data
		} else {
			continue
		}
		hash.update(&h, []u8{0})
		hash.update(&h, transmute([]u8)path)
		m := f.mode
		hash.update(&h, []u8{u8(m), u8(m >> 8), u8(m >> 16)})
		d: [32]u8
		hash.hash_bytes_to_buffer(.SHA256, f.data, d[:])
		hash.update(&h, d[:])
		if !with_data do f.data = nil
		append(&t.files, f)
	}
	sum: [32]u8
	hash.final(&h, sum[:])
	t.fp = hex(sum[:], context.allocator)
	t.clean = len(t.staged) == 0 && len(t.unstaged) == 0 && len(t.files) == 0
	return t, ""
}

first_line :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if i := strings.index_byte(t, '\n'); i >= 0 do return t[:i]
	return t
}

// "/home/u/src/diri" -> "~/src/diri".
short_path :: proc(p, home: string) -> string {
	h := strings.trim_right(home, "/")
	if len(h) > 1 && strings.has_prefix(p, h) && (len(p) == len(h) || p[len(h)] == '/') {
		return strings.concatenate({"~", p[len(h):]}, context.temp_allocator)
	}
	return p
}

// ── Conversations ────────────────────────────────────────────────────────────

// Claude names a project's folder after its cwd: every character other than a letter or digit is '-'.
claude_project_dir :: proc(cwd: string, allocator := context.temp_allocator) -> string {
	b := make([]u8, len(cwd), allocator)
	for c, i in transmute([]u8)cwd {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		b[i] = ok ? c : '-'
	}
	return string(b)
}

conv_id_ok :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 96 do return false
	for c in transmute([]u8)id {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_') do return false
	}
	return true
}

// The conversation file for `id`: Claude looks under every project (the cwd's own first), Codex
// under sessions/ (rel = its path there).
find_transcript :: proc(agent, id, cwd, home: string) -> (path, rel: string) {
	if !conv_id_ok(id) do return "", ""
	switch agent {
	case "Claude":
		root := strings.concatenate({home, "/.claude/projects"}, context.temp_allocator)
		own := fmt.tprintf("%s/%s/%s.jsonl", root, claude_project_dir(cwd), id)
		if os.exists(own) do return own, ""
		ents, err := os.read_all_directory_by_path(root, context.temp_allocator)
		if err != nil do return "", ""
		for e in ents {
			if e.type != .Directory do continue
			p := fmt.tprintf("%s/%s/%s.jsonl", root, e.name, id)
			if os.exists(p) do return p, ""
		}
	case "Codex":
		root := strings.concatenate({home, "/.codex/sessions"}, context.temp_allocator)
		suffix := fmt.tprintf("-%s.jsonl", id)
		walk :: proc(dir, rel, suffix: string, depth: int) -> (string, string) {
			ents, err := os.read_all_directory_by_path(dir, context.temp_allocator)
			if err != nil do return "", ""
			for e in ents {
				r := len(rel) > 0 ? strings.concatenate({rel, "/", e.name}, context.temp_allocator) : e.name
				full := strings.concatenate({dir, "/", e.name}, context.temp_allocator)
				if e.type == .Directory && depth < 4 {
					if p, pr := walk(full, r, suffix, depth + 1); len(p) > 0 do return p, pr
				} else if e.type == .Regular && strings.has_suffix(e.name, suffix) {
					return full, r
				}
			}
			return "", ""
		}
		return walk(root, "", suffix, 0)
	}
	return "", ""
}

// Claude's live conversation for process `pid` (~/.claude/sessions/<pid>.json), "" when unknown.
claude_conv_of_pid :: proc(home: string, pid: i32) -> string {
	if pid <= 1 do return ""
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/.claude/sessions/%d.json", home, pid), context.temp_allocator)
	if err != nil || len(data) > 64 * 1024 do return ""
	S :: struct {
		pid:       i64,
		sessionId: string,
	}
	s: S
	if json.unmarshal(data, &s, allocator = context.temp_allocator) != nil || s.pid != i64(pid) || !conv_id_ok(s.sessionId) do return ""
	return strings.clone(s.sessionId)
}

// ── Pack ─────────────────────────────────────────────────────────────────────

repo_name_of :: proc(url, top: string) -> string {
	s := strings.trim_right(strings.trim_space(url), "/")
	s = strings.trim_suffix(s, ".git")
	i := max(strings.last_index_byte(s, '/'), strings.last_index_byte(s, ':'))
	name := i >= 0 ? s[i + 1:] : s
	if len(name) == 0 {
		t := strings.trim_right(top, "/")
		name = t[strings.last_index_byte(t, '/') + 1:]
	}
	return safe_name(name)
}

safe_name :: proc(s: string) -> string {
	b := make([]u8, len(s), context.temp_allocator)
	for c, i in transmute([]u8)s {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'
		b[i] = ok ? c : '-'
	}
	out := strings.trim_left(string(b), ".")
	return len(out) > 0 ? out : "repo"
}

// Everything a session at `cwd` needs on another machine. `conv` is carried when its file is found.
pack :: proc(cwd, agent, conv, home: string, checkpoints := "") -> (p: Pack, err: string) {
	t, terr := collect(cwd)
	if len(terr) > 0 do return p, terr
	m := &p.meta
	m.head = t.head
	m.branch = t.branch
	m.fp = t.fp
	m.agent = agent
	sub, _ := git_line(cwd, "rev-parse", "--show-prefix")
	m.subdir = strings.trim_right(sub, "/")
	url, _ := git_line(t.top, "config", "--get", "remote.origin.url") // as written (get-url applies insteadOf)
	m.origin_url = url
	m.origin_key = rp.origin_key(url, context.temp_allocator)
	m.repo_name = repo_name_of(url, t.top)
	p.staged = t.staged
	p.unstaged = t.unstaged
	p.files = t.files
	count, _ := git_line(t.top, "rev-list", "--count", "HEAD", "--not", "--remotes")
	cps := make([dynamic]string, context.temp_allocator)
	if checkpoints_ok(checkpoints) {
		out, ok, _ := git(t.top, "for-each-ref", "--format=%(refname)", strings.concatenate({checkpoints, "/"}, context.temp_allocator))
		rest := out
		if ok do for line in strings.split_lines_iterator(&rest) do if len(line) > 0 do append(&cps, line)
	}
	if count != "0" || len(cps) > 0 {
		f, ferr := os.create_temp_file("", "diri-move-*.bundle")
		if ferr != nil do return p, "Couldn't make a temporary file"
		bpath := strings.clone(os.name(f), context.temp_allocator)
		os.close(f)
		defer _ = os.remove(bpath)
		make_bundle :: proc(top, bpath: string, head: bool, refs: []string) -> (bool, string) {
			args := make([dynamic]string, context.temp_allocator)
			append(&args, "bundle", "create", "-q", bpath)
			if head do append(&args, "HEAD")
			append(&args, ..refs)
			append(&args, "--not", "--remotes")
			_, ok, e := git(top, ..args[:])
			return ok, e
		}
		bok, berr := make_bundle(t.top, bpath, count != "0", cps[:])
		if bok && len(cps) > 0 do m.checkpoints = checkpoints
		if !bok && len(cps) > 0 && count != "0" do bok, berr = make_bundle(t.top, bpath, true, nil) // without the snapshots
		if !bok && count != "0" do return p, fmt.tprintf("Couldn't pack the commits: %s", first_line(berr))
		if bok {
			data, rerr := os.read_entire_file_from_path(bpath, context.temp_allocator)
			if rerr != nil do return p, "Couldn't pack the commits"
			p.bundle = data
			m.bundle = true
		}
	}
	if len(conv) > 0 {
		path, rel := find_transcript(agent, conv, cwd, home)
		if len(path) > 0 {
			data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
			if rerr == nil {
				p.transcript = data
				m.conv = conv
				m.codex_rel = rel
			}
		}
	}
	return p, ""
}

// "refs/diri/checkpoints/<one safe component>".
checkpoints_ok :: proc(prefix: string) -> bool {
	PFX :: "refs/diri/checkpoints/"
	if !strings.has_prefix(prefix, PFX) do return false
	c := prefix[len(PFX):]
	if len(c) == 0 || len(c) > 128 || c[0] == '.' || strings.contains(c, "..") || strings.has_suffix(c, ".lock") do return false
	for b in transmute([]u8)c {
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.') do return false
	}
	return true
}

// ── Apply ────────────────────────────────────────────────────────────────────

@(private)
has_commit :: proc(top, sha: string) -> bool {
	_, ok, _ := git(top, "cat-file", "-e", strings.concatenate({sha, "^{commit}"}, context.temp_allocator))
	return ok
}

@(private)
is_ancestor :: proc(top, a, b: string) -> bool {
	_, ok, _ := git(top, "merge-base", "--is-ancestor", a, b)
	return ok
}

// The worktree of `top`'s repository that has `branch` checked out ("" = none).
@(private)
worktree_on :: proc(top, branch: string) -> string {
	out, ok, _ := git(top, "worktree", "list", "--porcelain")
	if !ok do return ""
	cur := ""
	rest := out
	want := strings.concatenate({"branch refs/heads/", branch}, context.temp_allocator)
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "worktree ") do cur = line[len("worktree "):]
		if line == want && os.is_dir(cur) do return cur
	}
	return ""
}

@(private)
in_list :: proc(s: string, l: []string) -> bool {
	for x in l do if len(x) > 0 && x == s do return true
	return false
}

@(private)
safe_rel :: proc(p: string) -> bool {
	if len(p) == 0 || p[0] == '/' || strings.index_byte(p, 0) >= 0 do return false
	rest := p
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." || part == "." || part == ".git" do return false
	}
	return true
}

@(private)
write_temp :: proc(data: []u8, pattern: string) -> (string, bool) {
	f, err := os.create_temp_file("", pattern)
	if err != nil do return "", false
	path := strings.clone(os.name(f), context.temp_allocator)
	_, werr := os.write(f, data)
	os.close(f)
	return path, werr == nil
}

@(private)
unique_dir :: proc(base: string) -> string {
	if !os.exists(base) do return base
	for i in 2 ..< 100 {
		p := fmt.tprintf("%s-%d", base, i)
		if !os.exists(p) do return p
	}
	return ""
}

@(private)
slug :: proc(s: string) -> string {
	return safe_name(strings.trim_prefix(s, "refs/heads/"))
}

// Puts `p` on this machine (HOME = `home`). find_clone: this machine's checkout of a repository by
// origin key ("" = none), or nil.
unpack :: proc(p: ^Pack, req: ^Request, home: string, find_clone: proc(key: string) -> string) -> (res: Result, err: string) {
	m := &p.meta
	if len(m.head) != 40 && len(m.head) != 64 do return res, "The session's state didn't arrive whole"

	// The repository: the given checkout, one found by origin, or a new clone.
	top := ""
	if len(req.hint) > 0 && os.is_dir(req.hint) {
		top, _ = git_line(req.hint, "rev-parse", "--show-toplevel")
	}
	if len(top) == 0 && find_clone != nil && len(m.origin_key) > 0 {
		if c := find_clone(m.origin_key); len(c) > 0 do top, _ = git_line(c, "rev-parse", "--show-toplevel")
	}
	fresh := false
	if len(top) == 0 {
		name := len(m.origin_key) > 0 ? m.origin_key : m.repo_name
		if len(m.origin_url) == 0 do return res, "There's no copy of this repository there, and no origin to clone it from"
		dest := unique_dir(fmt.tprintf("%s/%s", strings.trim_right(home, "/"), m.repo_name))
		if len(dest) == 0 do return res, fmt.tprintf("There's no free folder for a copy of %s", name)
		_, ok, cerr := git(home, "clone", "-q", m.origin_url, dest)
		if !ok {
			_ = os.remove_all(dest)
			_ = cerr // may name the URL with credentials: not shown
			return res, fmt.tprintf("Couldn't clone %s there", name)
		}
		top, _ = git_line(dest, "rev-parse", "--show-toplevel")
		fresh = true
	}

	// The commits.
	short := m.head[:7]
	bpath := ""
	if len(p.bundle) > 0 {
		ok: bool
		bpath, ok = write_temp(p.bundle, "diri-move-*.bundle")
		if !ok do return res, "Couldn't save the commits there"
	}
	defer if len(bpath) > 0 do _ = os.remove(bpath)
	if !has_commit(top, m.head) {
		if len(bpath) > 0 do _, _, _ = git(top, "fetch", "-q", "--no-tags", bpath, "HEAD")
		if !has_commit(top, m.head) {
			_, _, _ = git(top, "fetch", "-q", "--no-tags", "origin")
			if len(bpath) > 0 do _, _, _ = git(top, "fetch", "-q", "--no-tags", bpath, "HEAD")
		}
		if !has_commit(top, m.head) do return res, fmt.tprintf("Commit %s isn't on origin", short)
	}
	if len(bpath) > 0 && checkpoints_ok(m.checkpoints) { // best effort: the chat's snapshots
		_, _, _ = git(top, "fetch", "-q", "--no-tags", bpath, fmt.tprintf("+%s/*:%s/*", m.checkpoints, m.checkpoints))
	}

	// The checkout: the one on this branch, the fresh clone, or a new worktree.
	wt := ""
	created := false
	if len(m.branch) > 0 do wt = worktree_on(top, m.branch)
	if len(wt) > 0 {
		t, terr := collect(wt, false)
		if len(terr) > 0 do return res, terr
		left := in_list(t.fp, req.allow)
		if !t.clean && !left {
			return res, fmt.tprintf("%s has changes that aren't this session's", short_path(t.top, home))
		}
		if !left && t.head != m.head && !is_ancestor(top, t.head, m.head) {
			return res, fmt.tprintf("Branch %s there has commits this session doesn't have", m.branch)
		}
		if _, ok, e := git(wt, "reset", "-q", "--hard", m.head); !ok do return res, fmt.tprintf("Couldn't update %s: %s", short_path(t.top, home), first_line(e))
		if !t.clean do _, _, _ = git(wt, "clean", "-fdq")
	} else if fresh && len(m.branch) > 0 {
		wt = top
		if _, ok, e := git(top, "checkout", "-q", "-B", m.branch, m.head); !ok do return res, fmt.tprintf("Couldn't check out %s: %s", m.branch, first_line(e))
	} else {
		root := len(req.wt_root) > 0 ? req.wt_root : fmt.tprintf("%s/.diri-odin-host/worktrees", strings.trim_right(home, "/"))
		_ = os.make_directory_all(root)
		label := len(m.branch) > 0 ? m.branch : short
		wt = unique_dir(fmt.tprintf("%s/%s-%s", root, m.repo_name, slug(label)))
		if len(wt) == 0 do return res, "There's no free folder for a worktree"
		ok: bool
		e: string
		if len(m.branch) == 0 {
			_, ok, e = git(top, "worktree", "add", "-q", "--detach", wt, m.head)
		} else if bh, exists := git_line(top, "rev-parse", "--verify", "-q", strings.concatenate({"refs/heads/", m.branch}, context.temp_allocator)); exists && len(bh) > 0 {
			if bh != m.head && !is_ancestor(top, bh, m.head) do return res, fmt.tprintf("Branch %s there has commits this session doesn't have", m.branch)
			_, ok, e = git(top, "worktree", "add", "-q", wt, m.branch)
			if ok do _, ok, e = git(wt, "reset", "-q", "--hard", m.head)
		} else {
			_, ok, e = git(top, "worktree", "add", "-q", "-b", m.branch, wt, m.head)
			if ok {
				up := strings.concatenate({"refs/remotes/origin/", m.branch}, context.temp_allocator)
				if _, has := git_line(top, "rev-parse", "--verify", "-q", up); has {
					_, _, _ = git(wt, "branch", "-q", strings.concatenate({"--set-upstream-to=origin/", m.branch}, context.temp_allocator))
				}
			}
		}
		if !ok {
			_ = os.remove_all(wt)
			_, _, _ = git(top, "worktree", "prune")
			return res, fmt.tprintf("Couldn't make a worktree: %s", first_line(e))
		}
		created = true
	}
	wt_real, _ := git_line(wt, "rev-parse", "--show-toplevel")
	if len(wt_real) > 0 do wt = wt_real
	undo :: proc(top, wt: string, created: bool) {
		if !created do return
		_, _, _ = git(top, "worktree", "remove", "--force", wt)
	}

	// The changes.
	if len(p.staged) > 0 {
		path, ok := write_temp(p.staged, "diri-move-*.patch")
		if ok do _, ok, _ = git(wt, "apply", "--index", "--binary", "--whitespace=nowarn", path)
		if len(path) > 0 do _ = os.remove(path)
		if !ok {
			undo(top, wt, created)
			return res, "Couldn't apply the staged changes"
		}
	}
	if len(p.unstaged) > 0 {
		path, ok := write_temp(p.unstaged, "diri-move-*.patch")
		if ok do _, ok, _ = git(wt, "apply", "--binary", "--whitespace=nowarn", path)
		if len(path) > 0 do _ = os.remove(path)
		if !ok {
			undo(top, wt, created)
			return res, "Couldn't apply the changes"
		}
	}
	for f in p.files {
		if !safe_rel(f.path) do continue
		full := strings.concatenate({wt, "/", f.path}, context.temp_allocator)
		if d := strings.last_index_byte(full, '/'); d > 0 do _ = os.make_directory_all(full[:d])
		_ = os.remove(full)
		if f.mode == SYMLINK {
			_ = os.symlink(string(f.data), full)
			continue
		}
		if os.write_entire_file(full, f.data) != nil {
			undo(top, wt, created)
			return res, fmt.tprintf("Couldn't write %s", f.path)
		}
		if f.mode & 0o111 != 0 do _ = os.chmod(full, os.Permissions_Default_File + os.Permissions_Execute_All)
	}
	cwd := wt
	if len(m.subdir) > 0 && safe_rel(m.subdir) {
		cwd = strings.concatenate({wt, "/", m.subdir}, context.temp_allocator)
		_ = os.make_directory_all(cwd)
	}

	// The conversation, where the agent here looks for it.
	if len(p.transcript) > 0 && conv_id_ok(m.conv) {
		dest := ""
		switch m.agent {
		case "Claude":
			dir := fmt.tprintf("%s/.claude/projects/%s", strings.trim_right(home, "/"), claude_project_dir(cwd))
			_ = os.make_directory_all(dir)
			dest = fmt.tprintf("%s/%s.jsonl", dir, m.conv)
		case "Codex":
			if safe_rel(m.codex_rel) {
				dest = fmt.tprintf("%s/.codex/sessions/%s", strings.trim_right(home, "/"), m.codex_rel)
				if d := strings.last_index_byte(dest, '/'); d > 0 do _ = os.make_directory_all(dest[:d])
			}
		}
		if len(dest) > 0 {
			tmp := strings.concatenate({dest, ".diri-move"}, context.temp_allocator)
			if os.write_entire_file(tmp, p.transcript) != nil || os.rename(tmp, dest) != nil {
				_ = os.remove(tmp)
				undo(top, wt, created)
				return res, "Couldn't save the conversation"
			}
		}
	}

	after, aerr := collect(wt, false)
	if len(aerr) > 0 do return res, aerr
	res.cwd = strings.clone(cwd)
	res.fp = after.fp
	return res, ""
}

// "019a…-…" from "…/rollout-2026-12-11T09-00-00-019a….jsonl" ("" = not a Codex rollout).
codex_rollout_id :: proc(path: string) -> string {
	name := path[strings.last_index_byte(path, '/') + 1:]
	if !strings.has_prefix(name, "rollout-") || !strings.has_suffix(name, ".jsonl") do return ""
	name = strings.trim_suffix(name, ".jsonl")
	if len(name) < 36 + len("rollout-") do return ""
	id := name[len(name) - 36:]
	for c, i in transmute([]u8)id {
		dash := i == 8 || i == 13 || i == 18 || i == 23
		hexd := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')
		if dash != (c == '-') || (!dash && !hexd) do return ""
	}
	return id
}
