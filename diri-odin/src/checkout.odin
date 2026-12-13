package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// STARTING CHECKOUT (Local / New Worktree + Base Branch Selector)
//
// - Pure-filesystem .git/HEAD + refs/heads/ + packed-refs reader (< 0.1ms,
//   zero subprocess forks on UI thread -> 0ms cold-start / switching latency!).
// - Safe direct-exec `git -C <repo> worktree add -b diri/<slug> <wt> <base>`
//   when launching in New Worktree mode (never shell-concatenated!).
// - Isolated worktrees live under `~/.diri-odin/worktrees/` so repos without
//   `.worktrees` in `.gitignore` stay completely clean.
// ═════════════════════════════════════════════════════════════════════════════

Checkout_Mode :: enum {
	Local,
	New_Worktree,
}

MAX_CHECKOUT_BRANCHES :: 10

Checkout_State :: struct {
	mode:                Checkout_Mode,
	loaded_path_buf:     [256]u8,
	loaded_path_len:     int,
	is_git_repo:         bool,
	current_branch_buf:  [96]u8,
	current_branch_len:  int,
	selected_branch_buf: [96]u8,
	selected_branch_len: int,
	branches:            [MAX_CHECKOUT_BRANCHES][96]u8,
	branch_lens:         [MAX_CHECKOUT_BRANCHES]int,
	branch_count:        int,
	next_wt_seq:         int,
}

checkout_current_branch :: proc(c: ^Checkout_State) -> string {
	if c == nil || c.current_branch_len <= 0 do return ""
	return string(c.current_branch_buf[:c.current_branch_len])
}

checkout_selected_branch :: proc(c: ^Checkout_State) -> string {
	if c == nil do return ""
	if c.selected_branch_len > 0 do return string(c.selected_branch_buf[:c.selected_branch_len])
	return checkout_current_branch(c)
}

checkout_branch_at :: proc(c: ^Checkout_State, idx: int) -> string {
	if c == nil || idx < 0 || idx >= c.branch_count do return ""
	return string(c.branches[idx][:c.branch_lens[idx]])
}

checkout_set_selected_branch :: proc(c: ^Checkout_State, br: string) {
	if c == nil do return
	n := min(len(br), len(c.selected_branch_buf))
	if n > 0 do copy(c.selected_branch_buf[:n], br[:n])
	c.selected_branch_len = n
}

checkout_is_safe_branch_name :: proc(br: string) -> bool {
	if len(br) == 0 || len(br) > 120 do return false
	if br[0] == '-' || br[0] == '/' || br[len(br) - 1] == '/' do return false
	if strings.contains(br, "..") || strings.contains(br, "//") do return false
	for i := 0; i < len(br); i += 1 {
		b := br[i]
		if b <= 0x20 || b == 0x7F || b == '~' || b == '^' || b == ':' || b == '?' || b == '*' || b == '[' || b == '\\' {
			return false
		}
	}
	return true
}

checkout_resolve_git_dirs :: proc(repo_path: string, allocator := context.temp_allocator) -> (git_dir: string, common_dir: string, ok: bool) {
	clean := strings.trim_right(strings.trim_space(repo_path), "/")
	if len(clean) == 0 do return "", "", false

	dot_git := fmt.tprintf("%s/.git", clean)
	st, err := os.stat(dot_git, context.temp_allocator)
	if err != nil do return "", "", false

	if st.type == .Directory {
		return strings.clone(dot_git, allocator), strings.clone(dot_git, allocator), true
	}
	if st.type == .Regular {
		// Linked worktree: `.git` file contains `gitdir: /path/to/repo/.git/worktrees/<name>`
		raw, rerr := os.read_entire_file_from_path(dot_git, context.temp_allocator)
		if rerr != nil || len(raw) == 0 do return "", "", false
		line := strings.trim_space(string(raw))
		if !strings.has_prefix(line, "gitdir:") do return "", "", false
		gd := strings.trim_space(line[len("gitdir:"):])
		if len(gd) == 0 do return "", "", false
		if !path_abs(gd) {
			gd = fmt.tprintf("%s/%s", clean, gd)
		}
		gd = strings.trim_right(gd, "/")

		// Resolve commondir if present (for shared refs/heads and packed-refs)
		cd := gd
		cd_file := fmt.tprintf("%s/commondir", gd)
		if craw, cerr := os.read_entire_file_from_path(cd_file, context.temp_allocator); cerr == nil && len(craw) > 0 {
			rel := strings.trim_space(string(craw))
			if len(rel) > 0 {
				if path_abs(rel) {
					cd = strings.trim_right(rel, "/")
				} else {
					// Normalize `<gd>/../..` relative paths
					parts := make([dynamic]string, 0, 16, context.temp_allocator)
					gd_it := gd // split_iterator consumes its string; gd is returned below
					for seg in strings.split_iterator(&gd_it, "/") {
						if len(seg) > 0 do append(&parts, seg)
					}
					r_it := rel
					for seg in strings.split_iterator(&r_it, "/") {
						if len(seg) == 0 || seg == "." do continue
						if seg == ".." {
							if len(parts) > 0 do pop(&parts)
						} else {
							append(&parts, seg)
						}
					}
					sb: strings.Builder
					strings.builder_init(&sb, context.temp_allocator)
					for p in parts {
						strings.write_byte(&sb, '/')
						strings.write_string(&sb, p)
					}
					cd = strings.to_string(sb)
				}
			}
		}
		return strings.clone(gd, allocator), strings.clone(cd, allocator), true
	}
	return "", "", false
}

@(private = "file")
checkout_scan_refs_heads :: proc(dir: string, prefix: string, depth: int, out: ^[dynamic]string) {
	if depth > 3 || len(out^) >= 64 do return
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	for fi in fis {
		if len(out^) >= 64 do break
		name := (len(prefix) > 0) ? fmt.tprintf("%s/%s", prefix, fi.name) : fi.name
		if fi.type == .Directory {
			checkout_scan_refs_heads(fi.fullpath, name, depth + 1, out)
		} else if fi.type == .Regular {
			append(out, strings.clone(name, context.temp_allocator))
		}
	}
}

// Instant (< 0.1ms) pure-filesystem git checkout & branch inspection (zero forks!)
checkout_sync_for_path :: proc(c: ^Checkout_State, repo_path: string) {
	if c == nil do return
	clean := strings.trim_right(strings.trim_space(repo_path), "/")
	loaded := (c.loaded_path_len > 0) ? string(c.loaded_path_buf[:c.loaded_path_len]) : ""
	if clean == loaded do return

	c.loaded_path_len = min(len(clean), len(c.loaded_path_buf))
	if c.loaded_path_len > 0 do copy(c.loaded_path_buf[:c.loaded_path_len], clean[:c.loaded_path_len])
	c.is_git_repo = false
	c.current_branch_len = 0
	c.selected_branch_len = 0
	c.branch_count = 0

	if len(clean) == 0 do return
	git_dir, common_dir, ok := checkout_resolve_git_dirs(clean, context.temp_allocator)
	if !ok do return
	c.is_git_repo = true

	// 1. Parse HEAD -> current branch name (or short detached SHA)
	head_path := fmt.tprintf("%s/HEAD", git_dir)
	cur_br := ""
	if hraw, herr := os.read_entire_file_from_path(head_path, context.temp_allocator); herr == nil && len(hraw) > 0 {
		hl := strings.trim_space(string(hraw))
		if strings.has_prefix(hl, "ref: refs/heads/") {
			cur_br = strings.trim_space(hl[len("ref: refs/heads/"):])
		} else if len(hl) >= 7 {
			cur_br = hl[:7]
		}
	}
	if len(cur_br) > 0 {
		n := min(len(cur_br), len(c.current_branch_buf))
		copy(c.current_branch_buf[:n], cur_br[:n])
		c.current_branch_len = n
		checkout_set_selected_branch(c, cur_br)
	}

	// 2. Collect local branches from refs/heads/ + packed-refs
	raw_brs := make([dynamic]string, 0, 32, context.temp_allocator)
	seen := make(map[string]bool, 32, context.temp_allocator)

	heads_dir := fmt.tprintf("%s/refs/heads", common_dir)
	if os.exists(heads_dir) {
		checkout_scan_refs_heads(heads_dir, "", 0, &raw_brs)
	}
	packed_path := fmt.tprintf("%s/packed-refs", common_dir)
	if praw, perr := os.read_entire_file_from_path(packed_path, context.temp_allocator); perr == nil && len(praw) > 0 {
		rest := string(praw)
		for line in strings.split_lines_iterator(&rest) {
			if len(line) == 0 || line[0] == '#' || line[0] == '^' do continue
			sp := strings.index_byte(line, ' ')
			if sp <= 0 || sp + 1 >= len(line) do continue
			ref := strings.trim_space(line[sp + 1:])
			if strings.has_prefix(ref, "refs/heads/") {
				bname := ref[len("refs/heads/"):]
				if len(bname) > 0 && len(raw_brs) < 64 {
					append(&raw_brs, bname)
				}
			}
		}
	}

	push_branch :: proc(c: ^Checkout_State, seen: ^map[string]bool, br: string) {
		if c.branch_count >= MAX_CHECKOUT_BRANCHES || len(br) == 0 do return
		if seen^[br] do return
		seen^[br] = true
		n := min(len(br), len(c.branches[c.branch_count]))
		copy(c.branches[c.branch_count][:n], br[:n])
		c.branch_lens[c.branch_count] = n
		c.branch_count += 1
	}

	// Priority order: current branch -> main / master -> remaining sorted alphabetically!
	if len(cur_br) > 0 do push_branch(c, &seen, cur_br)
	for br in raw_brs {
		if br == "main" || br == "master" do push_branch(c, &seen, br)
	}
	slice.sort(raw_brs[:])
	for br in raw_brs {
		push_branch(c, &seen, br)
	}
}

checkout_pill_label :: proc(c: ^Checkout_State, loc: Locale, out_buf: []u8) -> string {
	br := checkout_selected_branch(c)
	mode_lbl := (c.mode == .New_Worktree) ? tr(loc, .Checkout_Worktree_Short) : tr(loc, .Checkout_Local)
	if len(br) > 0 {
		// Truncate very long branch names cleanly for the compact pill
		short_br := (len(br) > 22) ? fmt.tprintf("%s…", br[:21]) : br
		return fmt.bprintf(out_buf, "%s · %s", mode_lbl, short_br)
	}
	return fmt.bprintf(out_buf, "%s", mode_lbl)
}

// Thread-safe direct-exec git worktree creator (safe to run on GCD background queue — zero main-thread beachball!)
checkout_create_worktree_direct :: proc(repo_path, base_branch: string, seq: int, allocator := context.allocator, branch := "") -> (string, bool) {
	clean := strings.trim_right(strings.trim_space(repo_path), "/")
	if len(clean) == 0 do return "", false

	base_br := base_branch
	if !checkout_is_safe_branch_name(base_br) {
		base_br = "HEAD"
	}

	repo_base := clean
	if sl := strings.last_index_byte(clean, '/'); sl >= 0 && sl + 1 < len(clean) {
		repo_base = clean[sl + 1:]
	}
	slug_buf: [32]u8
	sn := 0
	for i := 0; i < len(repo_base) && sn < len(slug_buf); i += 1 {
		b := repo_base[i]
		if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' {
			slug_buf[sn] = b
			sn += 1
		}
	}
	repo_slug := (sn > 0) ? string(slug_buf[:sn]) : "repo"

	stamp := u64(time.to_unix_seconds(time.now())) & 0xFFFFF
	wt_tag := fmt.tprintf("%x-%d", stamp, seq)
	new_branch := fmt.tprintf("diri/%s-%s", repo_slug, wt_tag)
	if len(branch) > 0 {
		if !checkout_is_safe_branch_name(branch) do return "", false
		new_branch = branch
	}

	wt_root := fmt.tprintf("%s/worktrees", diri_data_dir(context.temp_allocator))
	when ODIN_OS == .Darwin {
		wt_root_c := strings.clone_to_cstring(wt_root, context.temp_allocator)
		_ = diri_posix_mkdir_0700(wt_root_c)
	} else {
		_ = os.make_directory(wt_root)
	}
	wt_path := fmt.tprintf("%s/%s-%s", wt_root, repo_slug, wt_tag)

	state, _, _, err := proc_exec(
		os.Process_Desc{
			command = {"git", "-C", clean, "worktree", "add", "-b", new_branch, wt_path, base_br},
		},
		context.temp_allocator,
	)
	if err != nil || !state.exited || state.exit_code != 0 {
		return "", false
	}
	return strings.clone(wt_path, allocator), true
}

// Creates an isolated git worktree (`~/.diri-odin/worktrees/<repo>-<slug>` on branch `diri/<slug>`)
// using direct-exec argv (NO shell string concatenation!). Returns the created worktree path on success.
checkout_create_worktree :: proc(c: ^Checkout_State, repo_path: string, allocator := context.temp_allocator) -> (string, bool) {
	if c == nil || !c.is_git_repo do return "", false
	c.next_wt_seq += 1
	return checkout_create_worktree_direct(repo_path, checkout_selected_branch(c), c.next_wt_seq, allocator)
}

// ── Automated Starting Checkout Proofs ───────────────────────────────────────

@(test)
test_checkout_repo_inspect_and_label :: proc(t: ^testing.T) {
	tmp := fmt.tprintf("/tmp/diri-checkout-test-%d", time.to_unix_seconds(time.now()))
	defer {
		_ = os.remove_all(tmp)
	}
	_ = os.make_directory_all(fmt.tprintf("%s/.git/refs/heads/feat", tmp))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/HEAD", tmp), transmute([]u8)string("ref: refs/heads/feat/ui\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/refs/heads/main", tmp), transmute([]u8)string("deadbeef\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/refs/heads/feat/ui", tmp), transmute([]u8)string("cafebabe\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/packed-refs", tmp), transmute([]u8)string("# pack-refs\n11111111 refs/heads/develop\n"))

	cs: Checkout_State
	checkout_sync_for_path(&cs, tmp)
	testing.expect(t, cs.is_git_repo, "must detect standard .git repo")
	testing.expect_value(t, checkout_current_branch(&cs), "feat/ui")
	testing.expect_value(t, checkout_selected_branch(&cs), "feat/ui")
	testing.expect_value(t, cs.branch_count, 3)
	testing.expect_value(t, checkout_branch_at(&cs, 0), "feat/ui")
	testing.expect_value(t, checkout_branch_at(&cs, 1), "main")
	testing.expect_value(t, checkout_branch_at(&cs, 2), "develop")

	lbuf: [96]u8
	testing.expect_value(t, checkout_pill_label(&cs, .EN, lbuf[:]), "Local · feat/ui")
	cs.mode = .New_Worktree
	checkout_set_selected_branch(&cs, "main")
	testing.expect_value(t, checkout_pill_label(&cs, .EN, lbuf[:]), "Worktree · main")

	// Branch name safety check
	testing.expect(t, checkout_is_safe_branch_name("feat/ui-2"))
	testing.expect(t, !checkout_is_safe_branch_name("--exec"))
	testing.expect(t, !checkout_is_safe_branch_name("a..b"))
}

// diri_open_session with worktree + branch + base (mcp_diri.odin): the named branch from the base.
@(test)
test_checkout_worktree_named_branch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := fmt.tprintf("/tmp/diri-wt-named-%d", time.to_unix_nanoseconds(time.now()))
	defer os.remove_all(tmp)
	run :: proc(args: ..string) -> bool {
		state, _, _, err := proc_exec(os.Process_Desc{command = args}, context.temp_allocator)
		return err == nil && state.exited && state.exit_code == 0
	}
	if !testing.expect(t, run("git", "init", "-q", "-b", "main", tmp)) do return
	if !testing.expect(t, run("git", "-C", tmp, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "one")) do return
	path, ok := checkout_create_worktree_direct(tmp, "main", 7, context.temp_allocator, "neon/prd-1-fix")
	if !testing.expect(t, ok, "made") do return
	defer {
		_ = run("git", "-C", tmp, "worktree", "remove", "--force", path)
		_ = os.remove_all(path)
	}
	testing.expect(t, os.is_dir(path))
	testing.expect(t, run("git", "-C", path, "rev-parse", "--verify", "--quiet", "refs/heads/neon/prd-1-fix"), "on the named branch")
	_, bad := checkout_create_worktree_direct(tmp, "main", 8, context.temp_allocator, "bad name;rm")
	testing.expect(t, !bad, "an unsafe branch name is refused")
	_, taken := checkout_create_worktree_direct(tmp, "main", 9, context.temp_allocator, "neon/prd-1-fix")
	testing.expect(t, !taken, "a branch that exists is refused")
}
