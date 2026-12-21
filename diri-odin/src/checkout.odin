package diri

import "base:runtime"
import "core:encoding/json"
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
// - The last Local / New worktree + branch choice is remembered per project (layout.json
//   "checkouts") and every new session there starts from it, until another one is picked.
// ═════════════════════════════════════════════════════════════════════════════

Checkout_Mode :: enum {
	Local,
	New_Worktree,
	Sandbox,
}

CHECKOUT_BRANCH_CAP :: 128

// What was last picked for a project. `branch` is empty until a branch was picked.
Checkout_Choice :: struct {
	path:     string,
	branch:   string,
	worktree: bool,
}

Checkout_State :: struct {
	mode:                Checkout_Mode,
	loaded_path_buf:     [1024]u8,
	loaded_path_len:     int,
	is_git_repo:         bool,
	current_branch_buf:  [CHECKOUT_BRANCH_CAP]u8,
	current_branch_len:  int,
	default_branch_buf:  [CHECKOUT_BRANCH_CAP]u8,
	default_branch_len:  int,
	selected_branch_buf: [CHECKOUT_BRANCH_CAP]u8,
	selected_branch_len: int,
	selected_explicit:   bool,
	branches:            [dynamic]string, // every local branch, heap
	choices:             [dynamic]Checkout_Choice, // one per project, heap
	choices_rev:         u32, // bumped on change (layout.json signature)
	next_wt_seq:         int,
	// The last sync, for the branch order git fills in afterwards (checkout_refine_*).
	refine_gen:           u64,
	refine_prev_buf:      [CHECKOUT_BRANCH_CAP]u8, // the explicit choice the sync kept
	refine_prev_len:      int,
	refine_prev_explicit: bool,
	refine_sel_buf:       [CHECKOUT_BRANCH_CAP]u8, // the selection it left
	refine_sel_len:       int,
	refine_sel_explicit:  bool,
	refine_mode:          Checkout_Mode,
	// git's last branch order (checkout_for_each_ref's output, heap) for the repository at
	// order_path: a sync orders the branches it reads from .git by it until git answers again.
	order_path_buf:       [1024]u8,
	order_path_len:       int,
	order_refs:           string,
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
	if c.mode == .New_Worktree || c.mode == .Sandbox do return checkout_default_worktree_base(c)
	return checkout_current_branch(c)
}

checkout_select_sandbox :: proc(c: ^Checkout_State) {
	if c == nil do return
	if c.mode == .Local || !c.selected_explicit do checkout_select_worktree_base(c)
	c.mode = .Sandbox
}

// Back on this Mac, or off to a host: what the project was left on before.
checkout_leave_sandbox :: proc(c: ^Checkout_State) {
	if c.mode != .Sandbox do return
	c.mode = .Local
	if !checkout_apply_remembered(c) do checkout_set_selected_branch(c, checkout_current_branch(c), false)
}

checkout_branch_at :: proc(c: ^Checkout_State, idx: int) -> string {
	if c == nil || idx < 0 || idx >= len(c.branches) do return ""
	return c.branches[idx]
}

@(private = "file")
checkout_clear_branches :: proc(c: ^Checkout_State) {
	for b in c.branches do delete(b, runtime.heap_allocator())
	clear(&c.branches)
}

checkout_destroy :: proc(c: ^Checkout_State) {
	checkout_clear_branches(c)
	delete(c.branches)
	for ch in c.choices {
		delete(ch.path, runtime.heap_allocator())
		delete(ch.branch, runtime.heap_allocator())
	}
	delete(c.choices)
	checkout_order_free(c)
	c^ = {}
}

// ── Remembered choice per project ────────────────────────────────────────────

@(private = "file")
checkout_choice_for :: proc(c: ^Checkout_State, path: string) -> ^Checkout_Choice {
	if len(path) == 0 do return nil
	for &ch in c.choices do if ch.path == path do return &ch
	return nil
}

@(private = "file")
checkout_choice_set :: proc(c: ^Checkout_State, path: string, worktree: bool, branch: string) {
	if len(path) == 0 do return
	ha := runtime.heap_allocator()
	ch := checkout_choice_for(c, path)
	if ch == nil {
		if c.choices == nil do c.choices = make([dynamic]Checkout_Choice, ha)
		append(&c.choices, Checkout_Choice{path = strings.clone(path, ha)})
		ch = &c.choices[len(c.choices) - 1]
	} else if ch.worktree == worktree && ch.branch == branch {
		return
	}
	ch.worktree = worktree
	if ch.branch != branch {
		next := strings.clone(branch, ha)
		delete(ch.branch, ha)
		ch.branch = next
	}
	c.choices_rev += 1
}

// The branch last picked in the loaded project, while it still exists.
@(private = "file")
checkout_remembered_branch :: proc(c: ^Checkout_State) -> string {
	ch := checkout_choice_for(c, string(c.loaded_path_buf[:c.loaded_path_len]))
	if ch == nil || len(ch.branch) == 0 do return ""
	for b in c.branches do if b == ch.branch do return b
	return ""
}

// Keeps the pick just made in the checkout menu. `branch` = "" leaves the remembered branch alone.
@(private = "file")
checkout_remember :: proc(c: ^Checkout_State, branch := "") {
	path := string(c.loaded_path_buf[:c.loaded_path_len])
	br := branch
	if ch := checkout_choice_for(c, path); ch != nil && len(br) == 0 do br = ch.branch
	checkout_choice_set(c, path, c.mode != .Local, br)
}

// New worktree starts from the remembered branch, else from the repository's default one.
@(private = "file")
checkout_select_worktree_base :: proc(c: ^Checkout_State) {
	if br := checkout_remembered_branch(c); len(br) > 0 {
		checkout_set_selected_branch(c, br, true)
	} else {
		checkout_set_selected_branch(c, checkout_default_worktree_base(c), false)
	}
}

// Puts the loaded project's remembered choice in place. False = nothing was picked there yet.
checkout_apply_remembered :: proc(c: ^Checkout_State) -> bool {
	if !c.is_git_repo do return false
	if c.mode == .Sandbox { // where it runs stays; only the branch is the project's
		checkout_select_worktree_base(c)
		return true
	}
	ch := checkout_choice_for(c, string(c.loaded_path_buf[:c.loaded_path_len]))
	if ch == nil do return false
	c.mode = ch.worktree ? .New_Worktree : .Local
	if ch.worktree {
		checkout_select_worktree_base(c)
	} else {
		checkout_set_selected_branch(c, checkout_current_branch(c), false)
	}
	return true
}

// Row `idx` of the checkout menu: 0 = work in this folder, 1.. = a new worktree from branches[idx - 1].
checkout_choose :: proc(c: ^Checkout_State, idx: int) {
	if idx == 0 {
		c.mode = .Local
		checkout_set_selected_branch(c, checkout_current_branch(c), false)
		checkout_remember(c)
		return
	}
	br := checkout_branch_at(c, idx - 1)
	if len(br) == 0 do return
	if c.mode == .Local do c.mode = .New_Worktree // a sandbox stays one
	checkout_set_selected_branch(c, br, true)
	checkout_remember(c, br)
}

// layout.json: ,"checkouts":[{"project","wt","branch"}]
checkout_write_json :: proc(c: ^Checkout_State, sb: ^strings.Builder) {
	for ch, i in c.choices {
		strings.write_string(sb, i == 0 ? `,"checkouts":[` : ",")
		strings.write_string(sb, `{"project":`)
		json_write_str(sb, ch.path)
		strings.write_string(sb, ch.worktree ? `,"wt":true,"branch":` : `,"wt":false,"branch":`)
		json_write_str(sb, ch.branch)
		strings.write_byte(sb, '}')
	}
	if len(c.choices) > 0 do strings.write_byte(sb, ']')
}

checkout_read_json :: proc(c: ^Checkout_State, root: json.Object) {
	arr, ok := root["checkouts"].(json.Array)
	if !ok do return
	for v in arr {
		o, is_obj := v.(json.Object)
		if !is_obj do continue
		path := strings.trim_right(json_obj_str(o, "project", ""), "/")
		checkout_choice_set(c, path, json_obj_bool(o, "wt", false), json_obj_str(o, "branch", ""))
	}
	_ = checkout_apply_remembered(c) // the home screen may have loaded its project already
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
	clean := strings.trim_right(path_clean(strings.trim_space(repo_path)), "/")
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
		gd := path_own(strings.trim_space(line[len("gitdir:"):]))
		if len(gd) == 0 do return "", "", false
		if !path_abs(gd) {
			gd = fmt.tprintf("%s/%s", clean, gd)
		}
		gd = strings.trim_right(gd, "/")

		// Resolve commondir if present (for shared refs/heads and packed-refs)
		cd := gd
		cd_file := fmt.tprintf("%s/commondir", gd)
		if craw, cerr := os.read_entire_file_from_path(cd_file, context.temp_allocator); cerr == nil && len(craw) > 0 {
			rel := path_own(strings.trim_space(string(craw)))
			if len(rel) > 0 {
				if path_abs(rel) {
					cd = strings.trim_right(rel, "/")
				} else {
					// Normalize `<gd>/../..` relative paths
					unc := strings.has_prefix(gd, "//")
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
					if unc do strings.write_byte(&sb, '/')
					for p, i in parts {
						if i > 0 || unc || ODIN_OS != .Windows || path_drive_len(p) != 2 do strings.write_byte(&sb, '/') // "C:/x", not "/C:/x"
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
// Everything here comes from files under .git at once, with the branches in name order; when git
// can order them by recency (a real repository), `git for-each-ref` runs on a background thread
// and the list is redone when it lands (checkout_refine_*). Starting git here held up the frame
// that showed the pill, 100+ ms on Windows.
checkout_sync_for_path :: proc(c: ^Checkout_State, repo_path: string, force := false) {
	checkout_sync_impl(c, repo_path, force, false)
}

// checkout_sync_for_path with git run on this thread, so the recency order is there on return.
checkout_sync_for_path_now :: proc(c: ^Checkout_State, repo_path: string, force := false) {
	checkout_sync_impl(c, repo_path, force, true)
}

@(private = "file")
checkout_sync_impl :: proc(c: ^Checkout_State, repo_path: string, force, git_now: bool) {
	if c == nil do return
	clean := strings.trim_right(path_clean(strings.trim_space(repo_path)), "/")
	loaded := (c.loaded_path_len > 0) ? string(c.loaded_path_buf[:c.loaded_path_len]) : ""
	same_repo := clean == loaded
	if same_repo && !force do return

	prev_selected_buf: [CHECKOUT_BRANCH_CAP]u8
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
	c.refine_gen += 1 // a refinement still running for an earlier sync is dropped when it lands

	refs, refs_ok := "", false
	common_dir, wants_git := checkout_git_common_dir(clean)
	if wants_git && git_now do refs, refs_ok = checkout_for_each_ref(common_dir, context.temp_allocator)
	order := ""
	if c.order_path_len > 0 && string(c.order_path_buf[:c.order_path_len]) == clean do order = c.order_refs
	checkout_load(c, clean, prev_selected, prev_explicit, refs, refs_ok, order)
	if !same_repo do _ = checkout_apply_remembered(c) // entering a project: what was last picked there
	if !wants_git || git_now do return

	// What the refinement needs to redo this sync, and the selection it left, so a choice made
	// meanwhile is kept.
	c.refine_prev_len = copy(c.refine_prev_buf[:], prev_selected)
	c.refine_prev_explicit = prev_explicit
	c.refine_sel_len = copy(c.refine_sel_buf[:], c.selected_branch_buf[:c.selected_branch_len])
	c.refine_sel_explicit = c.selected_explicit
	c.refine_mode = c.mode
	checkout_refine_request(c, clean, common_dir)
}

// The repository's common git dir, and whether git can list its refs (a real repository rather
// than a bare-bones .git without objects).
@(private = "file")
checkout_git_common_dir :: proc(clean: string) -> (common_dir: string, ok: bool) {
	if len(clean) == 0 do return "", false
	_, cd, rok := checkout_resolve_git_dirs(clean, context.temp_allocator)
	if !rok || !os.exists(fmt.tprintf("%s/objects", cd)) do return "", false
	return cd, true
}

// Local branches (most recently committed first, then by name) and origin/HEAD's symref. Safe on
// any thread.
@(private = "file")
checkout_for_each_ref :: proc(common_dir: string, allocator := context.allocator) -> (out: string, ok: bool) {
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
	if err != nil || !state.exited || state.exit_code != 0 do return "", false
	return strings.clone(string(stdout), allocator), true
}

// Fills `c` for the repository at `clean` (loaded_path already set). `refs`: checkout_for_each_ref's
// output when `refs_ok`; else the branches come from the files under .git, in `order` (an earlier
// checkout_for_each_ref output) as far as it knows them and by name after.
@(private = "file")
checkout_load :: proc(c: ^Checkout_State, clean, prev_selected: string, prev_explicit: bool, refs: string, refs_ok: bool, order := "") {
	c.is_git_repo = false
	c.current_branch_len = 0
	c.default_branch_len = 0
	c.selected_branch_len = 0
	c.selected_explicit = false
	checkout_clear_branches(c)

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

	if refs_ok {
		rest := refs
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
	} else {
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
		if len(order) > 0 {
			by_order := make([dynamic]string, 0, len(ordered_brs), context.temp_allocator)
			placed := make(map[string]bool, len(ordered_brs), context.temp_allocator)
			rest := order
			for line in strings.split_lines_iterator(&rest) {
				tab := strings.index_byte(line, '\t')
				ref := (tab >= 0) ? line[:tab] : line
				if tab >= 0 && tab + 1 < len(line) do continue // a symref
				if !strings.has_prefix(ref, "refs/heads/") do continue
				bname := ref[len("refs/heads/"):]
				if local_set[bname] && !placed[bname] {
					placed[bname] = true
					append(&by_order, bname)
				}
			}
			for br in ordered_brs do if !placed[br] do append(&by_order, br) // new since git's answer
			ordered_brs = by_order
		}
	}

	// 3. Resolve the repository's default branch.
	def_br := checkout_resolve_default_branch(common_dir, origin_head_target, &local_set)
	if len(def_br) > 0 {
		n := min(len(def_br), len(c.default_branch_buf))
		copy(c.default_branch_buf[:n], def_br[:n])
		c.default_branch_len = n
	}

	// 4. Priority order: current branch -> default branch -> the picked one -> remaining (recency then name).
	seen := make(map[string]bool, len(ordered_brs) + 2, context.temp_allocator)
	if c.branches == nil do c.branches = make([dynamic]string, runtime.heap_allocator())
	push_branch :: proc(c: ^Checkout_State, seen: ^map[string]bool, br: string) {
		if len(br) == 0 || seen^[br] do return
		seen^[br] = true
		append(&c.branches, strings.clone(br, runtime.heap_allocator()))
	}

	if len(cur_br) > 0 do push_branch(c, &seen, cur_br)
	if len(def_br) > 0 do push_branch(c, &seen, def_br)
	if (c.mode == .New_Worktree || c.mode == .Sandbox) && prev_explicit && len(prev_selected) > 0 && local_set[prev_selected] {
		push_branch(c, &seen, prev_selected)
	}
	if ch := checkout_choice_for(c, clean); ch != nil && local_set[ch.branch] do push_branch(c, &seen, ch.branch)
	for br in ordered_brs {
		push_branch(c, &seen, br)
	}

	// 5. Select the active branch for the current mode.
	if c.mode == .New_Worktree || c.mode == .Sandbox {
		if prev_explicit && len(prev_selected) > 0 && (local_set[prev_selected] || prev_selected == cur_br) {
			checkout_set_selected_branch(c, prev_selected, true)
		} else {
			checkout_select_worktree_base(c)
		}
	} else {
		checkout_set_selected_branch(c, cur_br, false)
	}
}

// ── Recency order in the background ──────────────────────────────────────────
// One `git for-each-ref` at a time. A sync while one runs (another project, or a refresh when the
// menu opens) bumps refine_gen, so the running one is dropped when it lands and the newest sync's
// repository is asked instead. Only the app's own Checkout_State is refined: a scratch one (tests)
// could be gone by then.

@(private = "file")
Checkout_Refine_Job :: struct {
	c:          ^Checkout_State,
	gen:        u64,
	path:       string, // heap
	common_dir: string, // heap
	refs:       string, // heap
	ok:         bool,
}

@(private = "file")
g_ck_refine: struct {
	busy:  bool,
	again: bool, // a sync came in while busy: refine its repository when the running one lands
}

@(private = "file")
checkout_refine_request :: proc(c: ^Checkout_State, clean, common_dir: string) {
	if c != &g_app.checkout do return
	if g_ck_refine.busy {
		g_ck_refine.again = true
		return
	}
	h := runtime.heap_allocator()
	j := new(Checkout_Refine_Job, h)
	j.c, j.gen = c, c.refine_gen
	j.path = strings.clone(clean, h)
	j.common_dir = strings.clone(common_dir, h)
	g_ck_refine.busy = true
	diri_os_dispatch_async_bg(checkout_refine_work, checkout_refine_done, j)
}

@(private = "file")
checkout_refine_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Checkout_Refine_Job)(p)
	j.refs, j.ok = checkout_for_each_ref(j.common_dir, runtime.heap_allocator())
}

@(private = "file")
checkout_refine_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Checkout_Refine_Job)(p)
	h := runtime.heap_allocator()
	defer {
		delete(j.path, h)
		delete(j.common_dir, h)
		delete(j.refs, h)
		free(j, h)
	}
	g_ck_refine.busy = false
	c := j.c
	loaded := string(c.loaded_path_buf[:c.loaded_path_len])
	if g_ck_refine.again {
		g_ck_refine.again = false
		if j.gen != c.refine_gen {
			path := strings.clone(loaded, context.temp_allocator)
			if cd, ok := checkout_git_common_dir(path); ok do checkout_refine_request(c, path, cd)
			return
		}
	}
	if j.gen != c.refine_gen || !j.ok || loaded != j.path[:min(len(j.path), len(c.loaded_path_buf))] do return
	if checkout_refine_land(c, j.path, j.refs, behavior_is_open(&g_app.beh, ID_CHECKOUT_MENU)) do diri_os_request_render()
}

// git's branch order has come for the last sync of `c`. It is kept for the next sync; while the
// menu is open the list stays as shown, since a click picks by row (execute_checkout_menu_choice),
// and the order shows the next time it opens. True when the list was redone.
checkout_refine_land :: proc(c: ^Checkout_State, path, refs: string, menu_open: bool) -> bool {
	h := runtime.heap_allocator()
	delete(c.order_refs, h)
	c.order_refs = strings.clone(refs, h)
	c.order_path_len = copy(c.order_path_buf[:], path)
	if menu_open do return false
	checkout_refine_apply(c, path, refs)
	return true
}

// Forgets git's last branch order (tests: the state goes away).
checkout_order_free :: proc(c: ^Checkout_State) {
	delete(c.order_refs, runtime.heap_allocator())
	c.order_refs, c.order_path_len = "", 0
}

// Redoes the last sync of `c` with git's branch order. A selection changed since that sync (a pick
// in the menu, a draft's branch, the mode) stays as it is.
@(private = "file")
checkout_refine_apply :: proc(c: ^Checkout_State, path, refs: string) {
	sel := string(c.selected_branch_buf[:c.selected_branch_len])
	if c.mode == c.refine_mode && c.selected_explicit == c.refine_sel_explicit && sel == string(c.refine_sel_buf[:c.refine_sel_len]) {
		prev_buf := c.refine_prev_buf
		checkout_load(c, path, string(prev_buf[:c.refine_prev_len]), c.refine_prev_explicit, refs, true)
		return
	}
	keep_buf, keep_len, keep_explicit := c.selected_branch_buf, c.selected_branch_len, c.selected_explicit
	checkout_load(c, path, string(keep_buf[:keep_len]), keep_explicit, refs, true)
	c.selected_branch_buf, c.selected_branch_len, c.selected_explicit = keep_buf, keep_len, keep_explicit
}

// The background refinement of `c`'s last sync, run on this thread (tests).
checkout_refine_now_for_test :: proc(c: ^Checkout_State, menu_open := false) -> bool {
	path := strings.clone(string(c.loaded_path_buf[:c.loaded_path_len]), context.temp_allocator)
	cd, ok := checkout_git_common_dir(path)
	if !ok do return false
	refs, rok := checkout_for_each_ref(cd, context.temp_allocator)
	if !rok do return false
	checkout_refine_land(c, path, refs, menu_open)
	return true
}

// "main" when working in the folder as it is, "New worktree from main" otherwise.
checkout_pill_label :: proc(c: ^Checkout_State, loc: Locale, out_buf: []u8) -> string {
	br := checkout_selected_branch(c)
	// Truncate very long branch names cleanly for the compact pill
	if len(br) > 22 do br = fmt.tprintf("%s…", br[:21])
	if c.mode == .Local do return fmt.bprintf(out_buf, "%s", len(br) > 0 ? br : tr(loc, .Checkout_This_Folder))
	if len(br) == 0 do return fmt.bprintf(out_buf, "%s", tr(loc, .Checkout_New_Worktree))
	return fmt.bprintf(out_buf, "%s %s", tr(loc, .Checkout_From), br)
}

// Thread-safe direct-exec git worktree creator (safe to run on GCD background queue — zero main-thread beachball!)
// On failure `why` gets git's own reason, in `allocator`.
checkout_create_worktree_direct :: proc(repo_path, base_branch: string, seq: int, allocator := context.allocator, branch := "", why: ^string = nil) -> (string, bool) {
	clean := strings.trim_right(path_clean(strings.trim_space(repo_path)), "/")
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

	// A tag may share the branch's name, and git refuses the short name then.
	heads := strings.concatenate({"refs/heads/", base_br}, context.temp_allocator)
	if st, _, _, verr := proc_exec(os.Process_Desc{command = {"git", "-C", clean, "show-ref", "--verify", "--quiet", heads}}, context.temp_allocator); verr == nil && st.exited && st.exit_code == 0 {
		base_br = heads
	}

	taken := os.exists(wt_path) // another worktree's folder is never ours
	state, _, errb, err := proc_exec(
		os.Process_Desc{
			command = {"git", "-C", clean, "worktree", "add", "-b", new_branch, wt_path, base_br},
		},
		context.temp_allocator,
	)
	if err != nil || !state.exited || state.exit_code != 0 {
		// git also reports the exit code of the repository's own post-checkout hook, which runs once the
		// worktree is complete. When git itself fails, it removes the folder.
		if err == nil && state.exited && !taken && os.exists(fmt.tprintf("%s/.git", wt_path)) do return strings.clone(wt_path, allocator), true
		if why != nil do why^ = strings.clone(checkout_git_reason(string(errb)), allocator)
		return "", false
	}
	return strings.clone(wt_path, allocator), true
}

// The line of git's error output that says what went wrong, without git's "fatal: ".
checkout_git_reason :: proc(errs: string) -> string {
	rest, last := errs, ""
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_space(line)
		if strings.has_prefix(l, "fatal: ") do return l[len("fatal: "):]
		if len(l) > 0 do last = l
	}
	return last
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
	defer checkout_destroy(&cs)
	checkout_sync_for_path(&cs, tmp)
	testing.expect(t, cs.is_git_repo, "must detect standard .git repo")
	testing.expect_value(t, checkout_current_branch(&cs), "feat/ui")
	testing.expect_value(t, checkout_selected_branch(&cs), "feat/ui")
	testing.expect_value(t, len(cs.branches), 3)
	testing.expect_value(t, checkout_branch_at(&cs, 0), "feat/ui")
	testing.expect_value(t, checkout_branch_at(&cs, 1), "main")
	testing.expect_value(t, checkout_branch_at(&cs, 2), "develop")

	lbuf: [96]u8
	testing.expect_value(t, checkout_pill_label(&cs, .EN, lbuf[:]), "feat/ui")
	cs.mode = .New_Worktree
	checkout_set_selected_branch(&cs, "main")
	testing.expect_value(t, checkout_pill_label(&cs, .EN, lbuf[:]), "New worktree from main")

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
	_, common, rok := checkout_resolve_git_dirs(path)
	testing.expectf(t, rok && os.is_dir(fmt.tprintf("%s/refs/heads", common)), "a worktree's common dir is the repository's .git (%q)", common)
	testing.expect(t, run("git", "-C", path, "rev-parse", "--verify", "--quiet", "refs/heads/neon/prd-1-fix"), "on the named branch")
	_, bad := checkout_create_worktree_direct(tmp, "main", 8, context.temp_allocator, "bad name;rm")
	testing.expect(t, !bad, "an unsafe branch name is refused")
	_, taken := checkout_create_worktree_direct(tmp, "main", 9, context.temp_allocator, "neon/prd-1-fix")
	testing.expect(t, !taken, "a branch that exists is refused")
}

// A tag with the branch's name, a post-checkout hook that fails, and a base that isn't there.
@(test)
test_checkout_worktree_tag_hook_and_reason :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := fmt.tprintf("/tmp/diri-wt-tag-%d", time.to_unix_nanoseconds(time.now()))
	defer os.remove_all(tmp)
	git :: proc(args: ..string) -> (string, bool) {
		cmd := make([dynamic]string, context.temp_allocator)
		append(&cmd, "git")
		append(&cmd, ..args)
		state, out, _, err := proc_exec(os.Process_Desc{command = cmd[:]}, context.temp_allocator)
		return strings.trim_space(string(out)), err == nil && state.exited && state.exit_code == 0
	}
	commit :: proc(tmp, m: string) -> bool {
		_, ok := git("-C", tmp, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", m)
		return ok
	}
	made: [dynamic]string
	made.allocator = context.temp_allocator
	defer for p in made do _ = os.remove_all(p)
	_, iok := git("init", "-q", "-b", "release", tmp)
	if !testing.expect(t, iok && commit(tmp, "one")) do return
	_, tok := git("-C", tmp, "tag", "release")
	if !testing.expect(t, tok && commit(tmp, "two")) do return
	head, _ := git("-C", tmp, "rev-parse", "refs/heads/release")

	path, ok := checkout_create_worktree_direct(tmp, "release", 21, context.temp_allocator)
	if !testing.expect(t, ok, "a tag shares the branch's name") do return
	append(&made, path)
	got, _ := git("-C", path, "rev-parse", "HEAD")
	testing.expect_value(t, got, head) // the branch, not the tag

	// A base that is no local branch goes to git as it is.
	for base, i in ([?]string{"HEAD", head[:7], "refs/heads/release", "tags/release"}) {
		p, pok := checkout_create_worktree_direct(tmp, base, 22 + i, context.temp_allocator)
		testing.expect(t, pok, base)
		if pok do append(&made, p)
	}

	// The iPhone's way to the same (phone_spawn.odin).
	pp, perr := phone_worktree(tmp, "release", "")
	testing.expect_value(t, perr, "")
	if len(pp) > 0 {
		append(&made, pp)
		pgot, _ := git("-C", pp, "rev-parse", "HEAD")
		testing.expect_value(t, pgot, head)
	}

	// A folder that is already there is someone else's, even with a .git in it.
	stamp := u64(time.to_unix_seconds(time.now()))
	slug := tmp[len("/tmp/"):]
	slug = slug[:min(len(slug), 32)]
	for s in u64(0) ..< 10 {
		p := fmt.tprintf("%s/worktrees/%s-%x-40", diri_data_dir(context.temp_allocator), slug, (stamp + s) & 0xFFFFF)
		_ = os.make_directory_all(fmt.tprintf("%s/.git", p))
		append(&made, p)
	}
	_, theirs := checkout_create_worktree_direct(tmp, "release", 40, context.temp_allocator)
	testing.expect(t, !theirs, "not another worktree's folder")

	why := ""
	_, bad := checkout_create_worktree_direct(tmp, "gone", 30, context.temp_allocator, why = &why)
	testing.expect(t, !bad)
	testing.expect_value(t, why, "invalid reference: gone")

	when ODIN_OS != .Windows {
		hook := fmt.tprintf("%s/.git/hooks/post-checkout", tmp)
		_ = os.make_directory_all(fmt.tprintf("%s/.git/hooks", tmp))
		_ = os.write_entire_file(hook, transmute([]u8)string("#!/bin/sh\nexit 3\n"))
		_, _, _, _ = proc_exec(os.Process_Desc{command = {"/bin/chmod", "+x", hook}}, context.temp_allocator)
		p, hok := checkout_create_worktree_direct(tmp, "release", 31, context.temp_allocator)
		testing.expect(t, hok, "the hook failed, the worktree is there")
		if hok do append(&made, p)
	}
	testing.expect_value(t, checkout_git_reason("warning: refname 'x' is ambiguous.\nfatal: ambiguous object name: 'x'\n"), "ambiguous object name: 'x'")
	testing.expect_value(t, checkout_git_reason("Preparing\nno space left\n\n"), "no space left")
	testing.expect_value(t, checkout_git_reason(""), "")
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
	defer checkout_destroy(&app.checkout)
	app.checkout.mode = .New_Worktree
	checkout_sync_for_path(&app.checkout, tmp)

	testing.expect_value(t, checkout_current_branch(&app.checkout), "polish/conversation-history")
	testing.expect_value(t, checkout_default_branch(&app.checkout), "main")
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "main")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 0), "polish/conversation-history")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 1), "main")

	// The first row is the folder as it is, the rest are a new worktree from that branch.
	execute_checkout_menu_choice(app, 0)
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.Local)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "polish/conversation-history")
	execute_checkout_menu_choice(app, 2)
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "main")
	execute_checkout_menu_choice(app, 1) // the checked-out branch can be a worktree's base too
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "polish/conversation-history")
}

// Real git repository: branches sort current -> default (origin/HEAD) -> most recently committed,
// and an explicit branch choice survives a forced refresh on menu open.
@(test)
test_checkout_recency_sort_and_origin_head :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// TMPDIR, not "/tmp": Git for Windows reads a drive-less --git-dir as nothing at all.
	tmp := fmt.tprintf("%s/diri-checkout-recency-%d", path_own(os.get_env("TMPDIR", context.temp_allocator)), time.to_unix_nanoseconds(time.now()))
	defer _ = os.remove_all(tmp)

	run :: proc(cwd: string, date: string, args: ..string) -> bool {
		cmd := make([dynamic]string, 0, len(args) + 3, context.temp_allocator)
		append(&cmd, "git", "-C", cwd)
		for a in args do append(&cmd, a)
		desc := os.Process_Desc{command = cmd[:]}
		if len(date) > 0 {
			// The whole environment plus the dates: git on Windows needs SYSTEMROOT and the like.
			base, _ := os.environ(context.temp_allocator)
			env := make([dynamic]string, 0, len(base) + 8, context.temp_allocator)
			for kv in base do if !strings.has_prefix(kv, "GIT_AUTHOR_") && !strings.has_prefix(kv, "GIT_COMMITTER_") do append(&env, kv)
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
	defer checkout_destroy(&app.checkout)
	checkout_sync_for_path_now(&app.checkout, tmp)
	testing.expect_value(t, checkout_current_branch(&app.checkout), "alpha")
	testing.expect_value(t, checkout_default_branch(&app.checkout), "trunk")
	testing.expect_value(t, len(app.checkout.branches), 4)
	testing.expect_value(t, checkout_branch_at(&app.checkout, 0), "alpha")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 1), "trunk")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 2), "zeta")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 3), "beta")

	// New worktree defaults to origin/HEAD (trunk).
	app.checkout.mode = .New_Worktree
	checkout_sync_for_path_now(&app.checkout, tmp, true)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "trunk")

	// Picking zeta explicitly persists across a forced refresh (menu reopen).
	execute_checkout_menu_choice(app, 3) // branches[2] = zeta
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "zeta")
	checkout_sync_for_path_now(&app.checkout, tmp, true)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "zeta")

	// External git checkout updates HEAD on forced refresh.
	if !testing.expect(t, run(tmp, "", "checkout", "-q", "beta")) do return
	checkout_sync_for_path_now(&app.checkout, tmp, true)
	testing.expect_value(t, checkout_current_branch(&app.checkout), "beta")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 0), "beta")
	testing.expect_value(t, checkout_branch_at(&app.checkout, 1), "trunk")

	// The pill's sync reads .git at once (branches by name), and git's order lands afterwards:
	// together they end where the blocking sync does.
	want := new(App_State)
	defer free(want)
	defer checkout_destroy(&want.checkout)
	checkout_sync_for_path_now(&want.checkout, tmp)
	got := new(App_State)
	defer free(got)
	defer checkout_destroy(&got.checkout)
	defer checkout_order_free(&got.checkout)
	checkout_sync_for_path(&got.checkout, tmp)
	testing.expect_value(t, checkout_current_branch(&got.checkout), "beta")
	testing.expect_value(t, checkout_default_branch(&got.checkout), "trunk")
	testing.expect_value(t, checkout_branch_at(&got.checkout, 2), "alpha") // name order for now
	testing.expect(t, checkout_refine_now_for_test(&got.checkout), "refined")
	testing.expect_value(t, len(got.checkout.branches), len(want.checkout.branches))
	for i in 0 ..< len(want.checkout.branches) do testing.expect_value(t, checkout_branch_at(&got.checkout, i), checkout_branch_at(&want.checkout, i))
	testing.expect_value(t, checkout_branch_at(&got.checkout, 2), "zeta")
	testing.expect_value(t, checkout_selected_branch(&got.checkout), checkout_selected_branch(&want.checkout))
	testing.expect_value(t, checkout_default_branch(&got.checkout), checkout_default_branch(&want.checkout))

	// A branch picked while git ran stays picked.
	got.checkout.mode = .New_Worktree
	checkout_sync_for_path(&got.checkout, tmp, true)
	testing.expect_value(t, checkout_selected_branch(&got.checkout), "trunk")
	checkout_set_selected_branch(&got.checkout, "alpha", true)
	testing.expect(t, checkout_refine_now_for_test(&got.checkout), "refined")
	testing.expect_value(t, checkout_selected_branch(&got.checkout), "alpha")
	testing.expect(t, got.checkout.selected_explicit, "still explicit")
	testing.expect_value(t, checkout_branch_at(&got.checkout, 2), "alpha") // the explicit pick follows current and default
	testing.expect_value(t, checkout_branch_at(&got.checkout, 3), "zeta")

	// git's order landing while the menu is open leaves the rows as shown, so a click picks the
	// branch it is on; the next open shows git's order at once.
	open := new(App_State)
	defer free(open)
	defer checkout_destroy(&open.checkout)
	defer checkout_order_free(&open.checkout)
	checkout_sync_for_path(&open.checkout, tmp)
	testing.expect_value(t, checkout_branch_at(&open.checkout, 2), "alpha") // name order
	testing.expect(t, checkout_refine_now_for_test(&open.checkout, true), "landed")
	testing.expect_value(t, checkout_branch_at(&open.checkout, 2), "alpha")
	testing.expect_value(t, checkout_branch_at(&open.checkout, 3), "zeta")
	execute_checkout_menu_choice(open, 3) // the third branch
	testing.expect_value(t, checkout_selected_branch(&open.checkout), "alpha")
	again := new(App_State)
	defer free(again)
	defer checkout_destroy(&again.checkout)
	defer checkout_order_free(&again.checkout)
	checkout_sync_for_path(&again.checkout, tmp)
	testing.expect(t, checkout_refine_now_for_test(&again.checkout, true), "landed")
	checkout_sync_for_path(&again.checkout, tmp, true) // the menu opens again
	for i in 0 ..< len(want.checkout.branches) do testing.expect_value(t, checkout_branch_at(&again.checkout, i), checkout_branch_at(&want.checkout, i))
	testing.expect_value(t, checkout_branch_at(&again.checkout, 2), "zeta")
}
