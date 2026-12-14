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
// - Resolves HEAD, default branch (origin/HEAD or first remote's HEAD, falling
//   back to main/master), and all local branches sorted by priority (current ->
//   default -> most recently committed, tie-broken alphabetically).
// - New Worktree defaults to the repository's default branch rather than
//   whatever branch happens to be checked out in the local working tree.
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
	default_branch_buf:  [96]u8,
	default_branch_len:  int,
	selected_branch_buf: [96]u8,
	selected_branch_len: int,
	selected_explicit:   bool,
	branches:            [MAX_CHECKOUT_BRANCHES][96]u8,
	branch_lens:         [MAX_CHECKOUT_BRANCHES]int,
	branch_count:        int,
	next_wt_seq:         int,
}

checkout_current_branch :: proc(c: ^Checkout_State) -> string {
	if c == nil || c.current_branch_len <= 0 do return ""
	return string(c.current_branch_buf[:c.current_branch_len])
}

checkout_default_branch :: proc(c: ^Checkout_State) -> string {
	if c == nil || c.default_branch_len <= 0 do return ""
	return string(c.default_branch_buf[:c.default_branch_len])
}

// Base branch for New Worktree when the user has not explicitly picked one:
// the repository's default branch first, falling back to the checked-out branch.
checkout_default_worktree_base :: proc(c: ^Checkout_State) -> string {
	if def := checkout_default_branch(c); len(def) > 0 do return def
	return checkout_current_branch(c)
}

checkout_selected_branch :: proc(c: ^Checkout_State) -> string {
	if c == nil do return ""
	if c.selected_branch_len > 0 do return string(c.selected_branch_buf[:c.selected_branch_len])
	if c.mode == .New_Worktree do return checkout_default_worktree_base(c)
	return checkout_current_branch(c)
}

checkout_branch_at :: proc(c: ^Checkout_State, idx: int) -> string {
	if c == nil || idx < 0 || idx >= c.branch_count do return ""
	return string(c.branches[idx][:c.branch_lens[idx]])
}

checkout_set_selected_branch :: proc(c: ^Checkout_State, br: string, explicit := false) {
	if c == nil do return
	n := min(len(br), len(c.selected_branch_buf))
	if n > 0 do copy(c.selected_branch_buf[:n], br[:n])
	c.selected_branch_len = n
	c.selected_explicit = explicit && n > 0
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
checkout_scan_refs_heads :: proc(dir: string, prefix: string, depth: int, out: ^[dynamic]string, local_set: ^map[string]bool) {
	if depth > 8 do return
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	for fi in fis {
		name := (len(prefix) > 0) ? fmt.tprintf("%s/%s", prefix, fi.name) : fi.name
		if fi.type == .Directory {
			checkout_scan_refs_heads(fi.fullpath, name, depth + 1, out, local_set)
		} else if fi.type == .Regular {
			cloned := strings.clone(name, context.temp_allocator)
			if !local_set^[cloned] {
				local_set^[cloned] = true
				append(out, cloned)
			}
		}
	}
}

@(private = "file")
checkout_parse_remote_head_symref :: proc(symref: string, remote_name: string) -> string {
	s := strings.trim_space(symref)
	if strings.has_prefix(s, "ref:") {
		s = strings.trim_space(s[len("ref:"):])
	}
	pre := fmt.tprintf("refs/remotes/%s/", remote_name)
	if !strings.has_prefix(s, pre) do return ""
	br := strings.trim_space(s[len(pre):])
	if len(br) == 0 || br == "HEAD" do return ""
	return br
}

@(private = "file")
checkout_read_remote_head_fs :: proc(common_dir: string, remote_name: string) -> string {
	p := fmt.tprintf("%s/refs/remotes/%s/HEAD", common_dir, remote_name)
	raw, err := os.read_entire_file_from_path(p, context.temp_allocator)
	if err != nil || len(raw) == 0 do return ""
	return checkout_parse_remote_head_symref(string(raw), remote_name)
}

@(private = "file")
checkout_resolve_default_branch :: proc(common_dir: string, origin_head_target: string, local_set: ^map[string]bool) -> string {
	// 1. origin/HEAD (already resolved by git for-each-ref when available, else loose symref file).
	if len(origin_head_target) > 0 {
		if local_set^[origin_head_target] do return origin_head_target
	} else if br := checkout_read_remote_head_fs(common_dir, "origin"); len(br) > 0 {
		if local_set^[br] do return br
	}

	// 2. If there is no origin remote, check the first remote's HEAD symref.
	origin_dir := fmt.tprintf("%s/refs/remotes/origin", common_dir)
	if !os.exists(origin_dir) {
		remotes_dir := fmt.tprintf("%s/refs/remotes", common_dir)
		if fis, err := os.read_all_directory_by_path(remotes_dir, context.temp_allocator); err == nil && len(fis) > 0 {
			rnames := make([dynamic]string, 0, len(fis), context.temp_allocator)
			for fi in fis {
				if fi.type == .Directory && len(fi.name) > 0 {
					append(&rnames, fi.name)
				}
			}
			slice.sort(rnames[:])
			for rname in rnames {
				if br := checkout_read_remote_head_fs(common_dir, rname); len(br) > 0 && local_set^[br] {
					return br
				}
			}
		}
	}

	// 3. Fallback when no remote HEAD resolves to a local branch: main, then master.
	if local_set^["main"] do return "main"
	if local_set^["master"] do return "master"
	return ""
}

// Reads HEAD, default branch, and local branches ordered by priority:
// current -> default -> most recently committed (tie-broken alphabetically).
checkout_sync_for_path :: proc(c: ^Checkout_State, repo_path: string, force := false) {
	if c == nil do return
	clean := strings.trim_right(strings.trim_space(repo_path), "/")
	loaded := (c.loaded_path_len > 0) ? string(c.loaded_path_buf[:c.loaded_path_len]) : ""
	same_repo := clean == loaded
	if same_repo && !force do return

	prev_selected_buf: [96]u8
	prev_selected_len := 0
	prev_explicit := false
	if same_repo && c.selected_explicit && c.selected_branch_len > 0 {
		prev_selected_len = min(c.selected_branch_len, len(prev_selected_buf))
		copy(prev_selected_buf[:prev_selected_len], c.selected_branch_buf[:prev_selected_len])
		prev_explicit = true
	}
	prev_selected := string(prev_selected_buf[:prev_selected_len])

	c.loaded_path_len = min(len(clean), len(c.loaded_path_buf))
	if c.loaded_path_len > 0 do copy(c.loaded_path_buf[:c.loaded_path_len], clean[:c.loaded_path_len])
	c.is_git_repo = false
	c.current_branch_len = 0
	c.default_branch_len = 0
	c.selected_branch_len = 0
	c.selected_explicit = false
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
	}

	// 2. Collect all local branches (no premature cap before prioritizing/sorting).
	// Real repositories use git for-each-ref so branches sort by committerdate descending,
	// tie-broken alphabetically, and origin/HEAD resolves symref chains cleanly.
	// Synthetic or minimal .git directories without an objects/ folder use the pure-fs reader.
	ordered_brs := make([dynamic]string, 0, 64, context.temp_allocator)
	local_set := make(map[string]bool, 64, context.temp_allocator)
	origin_head_target := ""
	used_git := false

	objects_dir := fmt.tprintf("%s/objects", common_dir)
	if os.exists(objects_dir) {
		state, stdout, _, err := proc_exec(
			os.Process_Desc{
				command = {
					"git", "--git-dir", common_dir,
					"for-each-ref",
					"--sort=refname",
					"--sort=-committerdate",
					"--format=%(refname)%09%(symref)",
					"refs/heads",
					"refs/remotes/origin/HEAD",
				},
			},
			context.temp_allocator,
		)
		if err == nil && state.exited && state.exit_code == 0 {
			used_git = true
			rest := string(stdout)
			for line in strings.split_lines_iterator(&rest) {
				if len(line) == 0 do continue
				tab := strings.index_byte(line, '\t')
				ref := (tab >= 0) ? line[:tab] : line
				sym := (tab >= 0 && tab + 1 < len(line)) ? line[tab + 1:] : ""
				if ref == "refs/remotes/origin/HEAD" {
					if len(sym) > 0 {
						origin_head_target = checkout_parse_remote_head_symref(sym, "origin")
					}
					continue
				}
				if len(sym) > 0 do continue
				if strings.has_prefix(ref, "refs/heads/") {
					bname := ref[len("refs/heads/"):]
					if len(bname) > 0 && !local_set[bname] {
						local_set[bname] = true
						append(&ordered_brs, bname)
					}
				}
			}
		}
	}

	if !used_git {
		heads_dir := fmt.tprintf("%s/refs/heads", common_dir)
		if os.exists(heads_dir) {
			checkout_scan_refs_heads(heads_dir, "", 0, &ordered_brs, &local_set)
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
					if len(bname) > 0 && !local_set[bname] {
						local_set[bname] = true
						append(&ordered_brs, bname)
					}
				}
			}
		}
		slice.sort(ordered_brs[:])
	}

	// 3. Resolve the repository's default branch.
	def_br := checkout_resolve_default_branch(common_dir, origin_head_target, &local_set)
	if len(def_br) > 0 {
		n := min(len(def_br), len(c.default_branch_buf))
		copy(c.default_branch_buf[:n], def_br[:n])
		c.default_branch_len = n
	}

	// 4. Priority order: current branch -> default branch -> remaining (recency then name).
	seen := make(map[string]bool, MAX_CHECKOUT_BRANCHES * 2, context.temp_allocator)
	push_branch :: proc(c: ^Checkout_State, seen: ^map[string]bool, br: string) {
		if c.branch_count >= MAX_CHECKOUT_BRANCHES || len(br) == 0 do return
		if seen^[br] do return
		seen^[br] = true
		n := min(len(br), len(c.branches[c.branch_count]))
		copy(c.branches[c.branch_count][:n], br[:n])
		c.branch_lens[c.branch_count] = n
		c.branch_count += 1
	}

	if len(cur_br) > 0 do push_branch(c, &seen, cur_br)
	if len(def_br) > 0 do push_branch(c, &seen, def_br)
	if c.mode == .New_Worktree && prev_explicit && len(prev_selected) > 0 && local_set[prev_selected] {
		push_branch(c, &seen, prev_selected)
	}
	for br in ordered_brs {
		push_branch(c, &seen, br)
	}

	// 5. Select the active branch for the current mode.
	if c.mode == .New_Worktree {
		if prev_explicit && len(prev_selected) > 0 && (local_set[prev_selected] || prev_selected == cur_br) {
			checkout_set_selected_branch(c, prev_selected, true)
		} else {
			checkout_set_selected_branch(c, checkout_default_worktree_base(c), false)
		}
	} else {
		checkout_set_selected_branch(c, cur_br, false)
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

// Repositories with >64 branches in packed-refs must never drop main/default, and New Worktree
// must default to the repository's default branch rather than an unrelated checked-out branch.
@(test)
test_checkout_many_packed_refs_and_worktree_default :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := fmt.tprintf("/tmp/diri-checkout-many-%d", time.to_unix_nanoseconds(time.now()))
	defer _ = os.remove_all(tmp)

	_ = os.make_directory_all(fmt.tprintf("%s/.git/refs/heads/polish", tmp))
	_ = os.make_directory_all(fmt.tprintf("%s/.git/refs/remotes/origin", tmp))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/HEAD", tmp), transmute([]u8)string("ref: refs/heads/polish/conversation-history\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/refs/heads/polish/conversation-history", tmp), transmute([]u8)string("cafebabe\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/refs/remotes/origin/HEAD", tmp), transmute([]u8)string("ref: refs/remotes/origin/main\n"))

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "# pack-refs with: peeled fully-peeled sorted\n")
	for i in 0 ..< 90 {
		fmt.sbprintf(&sb, "1111111111111111111111111111111111111111 refs/heads/a-%02d\n", i)
	}
	strings.write_string(&sb, "2222222222222222222222222222222222222222 refs/heads/main\n")
	strings.write_string(&sb, "3333333333333333333333333333333333333333 refs/heads/z-tail\n")
	_ = os.write_entire_file(fmt.tprintf("%s/.git/packed-refs", tmp), transmute([]u8)strings.to_string(sb))

	app := new(App_State)
	defer free(app)
	app.checkout.mode = .New_Worktree
	checkout_sync_for_path(&app.checkout, tmp)

	testing.expect_value(t, checkout_current_branch(&app.checkout), "polish/conversation-history")
	testing.expect_value(t, checkout_default_branch(&app.checkout), "main")
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "main")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 0), "polish/conversation-history")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 1), "main")

	// Switching Local -> New worktree selects the default branch, not the checked-out feature branch.
	execute_checkout_menu_choice(app, 0)
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.Local)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "polish/conversation-history")
	execute_checkout_menu_choice(app, 1)
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "main")
}

// Real git repository: branches sort current -> default (origin/HEAD) -> most recently committed,
// and an explicit branch choice survives a forced refresh on menu open.
@(test)
test_checkout_recency_sort_and_origin_head :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := fmt.tprintf("/tmp/diri-checkout-recency-%d", time.to_unix_nanoseconds(time.now()))
	defer _ = os.remove_all(tmp)

	run :: proc(cwd: string, date: string, args: ..string) -> bool {
		cmd := make([dynamic]string, 0, len(args) + 3, context.temp_allocator)
		append(&cmd, "git", "-C", cwd)
		for a in args do append(&cmd, a)
		desc := os.Process_Desc{command = cmd[:]}
		if len(date) > 0 {
			env := make([dynamic]string, 0, 4, context.temp_allocator)
			append(&env, fmt.tprintf("GIT_AUTHOR_DATE=%s", date))
			append(&env, fmt.tprintf("GIT_COMMITTER_DATE=%s", date))
			append(&env, "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@t", "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@t")
			desc.env = env[:]
		}
		state, _, _, err := proc_exec(desc, context.temp_allocator)
		return err == nil && state.exited && state.exit_code == 0
	}

	if !testing.expect(t, os.make_directory_all(tmp) == nil) do return
	if !testing.expect(t, run(tmp, "", "init", "-q", "-b", "trunk")) do return
	if !testing.expect(t, run(tmp, "1700000100 +0000", "commit", "-q", "--allow-empty", "-m", "trunk")) do return
	if !testing.expect(t, run(tmp, "", "checkout", "-q", "-b", "alpha")) do return
	if !testing.expect(t, run(tmp, "1700000200 +0000", "commit", "-q", "--allow-empty", "-m", "alpha")) do return
	if !testing.expect(t, run(tmp, "", "checkout", "-q", "-b", "beta", "trunk")) do return
	if !testing.expect(t, run(tmp, "1700000300 +0000", "commit", "-q", "--allow-empty", "-m", "beta")) do return
	if !testing.expect(t, run(tmp, "", "checkout", "-q", "-b", "zeta", "trunk")) do return
	if !testing.expect(t, run(tmp, "1700000400 +0000", "commit", "-q", "--allow-empty", "-m", "zeta")) do return
	if !testing.expect(t, run(tmp, "", "checkout", "-q", "alpha")) do return

	// Point origin/HEAD at trunk (a custom default branch name).
	_ = os.make_directory_all(fmt.tprintf("%s/.git/refs/remotes/origin", tmp))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/refs/remotes/origin/HEAD", tmp), transmute([]u8)string("ref: refs/remotes/origin/trunk\n"))
	trunk_sha_st, trunk_sha, _, _ := proc_exec(os.Process_Desc{command = {"git", "-C", tmp, "rev-parse", "refs/heads/trunk"}}, context.temp_allocator)
	if !testing.expect(t, trunk_sha_st.exited && trunk_sha_st.exit_code == 0) do return
	_ = os.write_entire_file(fmt.tprintf("%s/.git/refs/remotes/origin/trunk", tmp), trunk_sha)

	app := new(App_State)
	defer free(app)
	checkout_sync_for_path(&app.checkout, tmp)
	testing.expect_value(t, checkout_current_branch(&app.checkout), "alpha")
	testing.expect_value(t, checkout_default_branch(&app.checkout), "trunk")
	testing.expect_value(t, app.checkout.branch_count, 4)
	testing.expect_value(t, checkout_branch_at(&app.checkout, 0), "alpha")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 1), "trunk")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 2), "zeta")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 3), "beta")

	// New worktree defaults to origin/HEAD (trunk).
	execute_checkout_menu_choice(app, 1)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "trunk")

	// Picking zeta explicitly persists across a forced refresh (menu reopen).
	execute_checkout_menu_choice(app, 4) // idx 2 + 2 = zeta
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "zeta")
	checkout_sync_for_path(&app.checkout, tmp, true)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "zeta")

	// External git checkout updates HEAD on forced refresh.
	if !testing.expect(t, run(tmp, "", "checkout", "-q", "beta")) do return
	checkout_sync_for_path(&app.checkout, tmp, true)
	testing.expect_value(t, checkout_current_branch(&app.checkout), "beta")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 0), "beta")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 1), "trunk")
}
