package diri

// The file tree used by the Files and Changes panes, modelled on @pierre/trees: folders first,
// names compared case-insensitively in natural number order (a2 before a10), and a chain of folders
// that each hold just one folder shown as one row ("app/(diffs)/_home").
//
// Building sorts the paths once (background for a repository index) so the sorted order is the
// tree's preorder; nodes are linked first-child / next-sibling. Every name and path slices into the
// caller's path strings, so a tree allocates only its node array. Rows (what is drawn) are rebuilt
// on expand / collapse and only walk open folders.

import "core:slice"
import "core:strings"
import "core:testing"

Ftree_Node :: struct {
	name:   string, // last segment
	path:   string, // full relative path (folders without a trailing slash)
	parent: i32,
	first:  i32, // first child, -1 for none
	next:   i32, // next sibling, -1 for none
	entry:  i32, // files: index into the caller's path list; folders: -1
	depth:  i32,
}

Ftree :: struct {
	nodes: [dynamic]Ftree_Node, // nodes[0] is the root (empty path)
}

Ftree_Row :: struct {
	node:  i32,    // the deepest node of a flattened folder chain
	depth: i32,
	name:  string, // "a/b/c" for a flattened chain
}

ftree_destroy :: proc(t: ^Ftree) {
	delete(t.nodes)
	t^ = {}
}

@(private = "file")
ft_lower :: #force_inline proc(c: u8) -> u8 {
	return c >= 'A' && c <= 'Z' ? c + 32 : c
}

@(private = "file")
ft_digit :: #force_inline proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

// Case-insensitive natural compare of two names (digit runs compare by value). Ties fall back to a
// plain byte compare so the order is total.
ftree_name_cmp :: proc(a, b: string) -> int {
	i, j := 0, 0
	for i < len(a) && j < len(b) {
		ca, cb := a[i], b[j]
		if ft_digit(ca) && ft_digit(cb) {
			// Compare digit runs by value: skip leading zeros, then length, then digits.
			i0, j0 := i, j
			for i < len(a) && a[i] == '0' do i += 1
			for j < len(b) && b[j] == '0' do j += 1
			si, sj := i, j
			for i < len(a) && ft_digit(a[i]) do i += 1
			for j < len(b) && ft_digit(b[j]) do j += 1
			la, lb := i - si, j - sj
			if la != lb do return la < lb ? -1 : 1
			for k in 0 ..< la {
				if a[si + k] != b[sj + k] do return a[si + k] < b[sj + k] ? -1 : 1
			}
			if (si - i0) != (sj - j0) do return (si - i0) < (sj - j0) ? -1 : 1
			continue
		}
		la, lb := ft_lower(ca), ft_lower(cb)
		if la != lb do return la < lb ? -1 : 1
		i += 1
		j += 1
	}
	if len(a) - i != len(b) - j do return len(a) - i < len(b) - j ? -1 : 1
	if a < b do return -1
	if a > b do return 1
	return 0
}

// Tree order of two relative paths: at the first segment where they differ, a folder (the path
// goes on past it) comes before a file, then names compare naturally.
ftree_path_cmp :: proc(a, b: string) -> int {
	ra, rb := a, b
	for {
		sa := strings.index_byte(ra, '/')
		sb := strings.index_byte(rb, '/')
		na := sa >= 0 ? ra[:sa] : ra
		nb := sb >= 0 ? rb[:sb] : rb
		if na != nb {
			a_dir, b_dir := sa >= 0, sb >= 0
			if a_dir != b_dir do return a_dir ? -1 : 1
			return ftree_name_cmp(na, nb)
		}
		if sa < 0 || sb < 0 {
			if sa < 0 && sb < 0 do return 0
			return sa < 0 ? 1 : -1 // "x" (file) after "x/..." cannot happen in a real tree
		}
		ra, rb = ra[sa + 1:], rb[sb + 1:]
	}
}

// Builds the tree of `paths` (relative, '/'-separated, no duplicates). `order` receives the entry
// indices in tree order when given.
ftree_build :: proc(t: ^Ftree, paths: []string, allocator := context.allocator) {
	t.nodes = make([dynamic]Ftree_Node, 0, len(paths) + len(paths) / 4 + 1, allocator)
	append(&t.nodes, Ftree_Node{parent = -1, first = -1, next = -1, entry = -1, depth = -1})
	if len(paths) == 0 do return
	idx := make([]i32, len(paths), context.temp_allocator)
	for i in 0 ..< len(paths) do idx[i] = i32(i)
	ctx_paths := paths
	context.user_ptr = &ctx_paths
	slice.sort_by_cmp(idx, proc(x, y: i32) -> slice.Ordering {
		ps := (^[]string)(context.user_ptr)^
		c := ftree_path_cmp(ps[x], ps[y])
		return c < 0 ? .Less : (c > 0 ? .Greater : .Equal)
	})
	// Open folders from the root down, and the last child appended under each.
	stack := make([dynamic]i32, 0, 32, context.temp_allocator)
	last := make([dynamic]i32, 0, 32, context.temp_allocator) // last child of stack[k]
	append(&stack, 0)
	append(&last, -1)
	add_child :: proc(t: ^Ftree, stack, last: ^[dynamic]i32, n: Ftree_Node) -> i32 {
		id := i32(len(t.nodes))
		append(&t.nodes, n)
		top := len(stack) - 1
		if last[top] < 0 {
			t.nodes[stack[top]].first = id
		} else {
			t.nodes[last[top]].next = id
		}
		last[top] = id
		return id
	}
	for ei in idx {
		p := paths[ei]
		if len(p) == 0 do continue
		// Folder segments of p.
		depth := 0 // folders of p already matched on the stack
		seg_start := 0
		for {
			sl := strings.index_byte(p[seg_start:], '/')
			if sl < 0 do break
			dir_path := p[:seg_start + sl]
			if depth + 1 < len(stack) && t.nodes[stack[depth + 1]].path == dir_path {
				depth += 1
				seg_start += sl + 1
				continue
			}
			// Close folders deeper than the match, then open this one.
			resize(&stack, depth + 1)
			resize(&last, depth + 1)
			id := add_child(t, &stack, &last, Ftree_Node{
				name = p[seg_start:seg_start + sl], path = dir_path, parent = stack[depth],
				first = -1, next = -1, entry = -1, depth = i32(depth),
			})
			append(&stack, id)
			append(&last, -1)
			depth += 1
			seg_start += sl + 1
		}
		resize(&stack, depth + 1)
		resize(&last, depth + 1)
		_ = add_child(t, &stack, &last, Ftree_Node{
			name = p[seg_start:], path = p, parent = stack[depth],
			first = -1, next = -1, entry = ei, depth = i32(depth),
		})
	}
}

// The visible rows. `is_open(node)` says whether a folder is expanded. Single-folder chains are
// one row, keyed (and opened) by their deepest folder.
ftree_rows :: proc(t: ^Ftree, out: ^[dynamic]Ftree_Row, is_open: proc(t: ^Ftree, node: i32, ud: rawptr) -> bool, ud: rawptr, keep_root := false) {
	clear(out)
	if len(t.nodes) == 0 do return
	walk :: proc(t: ^Ftree, first: i32, depth: i32, out: ^[dynamic]Ftree_Row, is_open: proc(t: ^Ftree, node: i32, ud: rawptr) -> bool, ud: rawptr, keep_root := false) {
		for c := first; c >= 0; c = t.nodes[c].next {
			n := &t.nodes[c]
			if n.entry >= 0 {
				append(out, Ftree_Row{node = c, depth = depth, name = n.name})
				continue
			}
			end := c
			for !keep_root || depth > 0 {
				e := &t.nodes[end]
				if e.first < 0 || t.nodes[e.first].next >= 0 || t.nodes[e.first].entry >= 0 do break
				end = e.first
			}
			en := &t.nodes[end]
			name := en.path[len(n.path) - len(n.name):]
			append(out, Ftree_Row{node = end, depth = depth, name = name})
			if is_open(t, end, ud) do walk(t, en.first, depth + 1, out, is_open, ud, keep_root)
		}
	}
	walk(t, t.nodes[0].first, 0, out, is_open, ud, keep_root)
}

// The folder nodes on the way to `path` (a file's path), outermost first.
ftree_find :: proc(t: ^Ftree, path: string) -> i32 {
	if len(t.nodes) == 0 do return -1
	cur := t.nodes[0].first
	rest_start := 0
	for cur >= 0 {
		n := &t.nodes[cur]
		if n.path == path do return cur
		if n.entry < 0 && strings.has_prefix(path, n.path) && len(path) > len(n.path) && path[len(n.path)] == '/' {
			cur = n.first
			rest_start = len(n.path) + 1
			continue
		}
		cur = n.next
	}
	_ = rest_start
	return -1
}

// ── Fuzzy filter ────────────────────────────────────────────────────────────

// Subsequence score of `q` (lowercase) in `path`; -1 when it does not match. Matches in the file
// name, at segment starts and in runs score higher; shorter paths win ties.
ftree_fuzzy_score :: proc(q, path: string) -> int {
	if len(q) == 0 do return 0
	base := strings.last_index_byte(path, '/') + 1
	score := 0
	qi := 0
	prev := -2
	// A substring of the file name is the strongest signal.
	name := path[base:]
	if len(q) <= len(name) {
		for s in 0 ..= len(name) - len(q) {
			ok := true
			for k in 0 ..< len(q) {
				if ft_lower(name[s + k]) != q[k] {
					ok = false
					break
				}
			}
			if ok {
				score += 1000 + (s == 0 ? 400 : 0)
				break
			}
		}
	}
	for i in 0 ..< len(path) {
		if qi >= len(q) do break
		if ft_lower(path[i]) != q[qi] do continue
		score += 10
		if i == prev + 1 do score += 15
		if i == 0 || path[i - 1] == '/' || path[i - 1] == '_' || path[i - 1] == '-' || path[i - 1] == '.' do score += 20
		if i >= base do score += 8
		prev = i
		qi += 1
	}
	if qi < len(q) do return -1
	return score * 4 - len(path)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
ft_test_open_all :: proc(t: ^Ftree, node: i32, ud: rawptr) -> bool {return true}

@(private = "file")
ft_test_open_none :: proc(t: ^Ftree, node: i32, ud: rawptr) -> bool {return false}

@(test)
test_ftree_build_sort_flatten :: proc(t: ^testing.T) {
	paths := []string{
		"src/b.odin",
		"README.md",
		"apps/docs/app/(diffs)/_home/AgentUi.tsx",
		"apps/docs/app/(diffs)/_home/agent-ui.css",
		"apps/docs/scripts/gen.ts",
		"src/a10.odin",
		"src/a2.odin",
		"src/A1.odin",
		".gitignore",
	}
	tr: Ftree
	ftree_build(&tr, paths)
	defer ftree_destroy(&tr)
	rows := make([dynamic]Ftree_Row, context.temp_allocator)
	ftree_rows(&tr, &rows, ft_test_open_all, nil)
	got := make([dynamic]string, context.temp_allocator)
	for r in rows do append(&got, strings.concatenate({strings.repeat("  ", int(r.depth), context.temp_allocator), r.name}, context.temp_allocator))
	want := []string{
		"apps/docs",                       // flattened: apps has one child folder
		"  app/(diffs)/_home",             // flattened chain
		"    agent-ui.css",
		"    AgentUi.tsx",
		"  scripts",
		"    gen.ts",
		"src",
		"  A1.odin",
		"  a2.odin",                       // natural order: 2 before 10
		"  a10.odin",
		"  b.odin",
		".gitignore",
		"README.md",
	}
	testing.expect_value(t, len(got), len(want))
	for i in 0 ..< min(len(got), len(want)) do testing.expect_value(t, got[i], want[i])

	// Collapsed: only top-level rows; a flattened row is keyed by its deepest folder.
	ftree_rows(&tr, &rows, ft_test_open_none, nil)
	testing.expect_value(t, len(rows), 4)
	testing.expect_value(t, tr.nodes[rows[0].node].path, "apps/docs")

	n := ftree_find(&tr, "src/a2.odin")
	testing.expect(t, n > 0 && tr.nodes[n].entry == 6, "find a file")
	testing.expect_value(t, tr.nodes[tr.nodes[n].parent].path, "src")
	testing.expect_value(t, ftree_find(&tr, "src/nope.odin"), i32(-1))
}

@(test)
test_ftree_fuzzy :: proc(t: ^testing.T) {
	testing.expect(t, ftree_fuzzy_score("dv", "src/diff_view.odin") > 0, "subsequence")
	testing.expect_value(t, ftree_fuzzy_score("zz", "src/diff_view.odin"), -1)
	// The file-name hit beats a scattered one.
	testing.expect(t, ftree_fuzzy_score("view", "src/diff_view.odin") > ftree_fuzzy_score("view", "src/v/i/e/w.odin"), "name beats scatter")
	testing.expect(t, ftree_name_cmp("a2", "a10") < 0, "natural")
	testing.expect(t, ftree_name_cmp("B", "a") > 0, "case-insensitive")
	testing.expect(t, ftree_path_cmp("z/a", "a.txt") < 0, "folders first")
}
