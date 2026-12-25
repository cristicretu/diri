package diri

import "core:math"

// ── How a split is laid out ──────────────────────────────────────────────────
// Rows and columns of any length, each child with a share. Split_Tab keeps the split as a binary tree
// (layout.json's format); a run of nodes in one direction is one line here: `sx_from` reads it as such and
// `sx_to` writes it back. Nothing here draws, animates or knows a session: panes are small numbers.

SX_MAX    :: 32 // nodes; six panes need 11, the rest is room while a tree is being changed
SX_PANES  :: 8
SX_HELD   :: 7 // the pane in hand when it isn't one of the split's own

Sx_Node :: struct {
	dir:  Split_Dir,
	pane: i8, // Leaf
	n:    i8,
	fold: bool, // the person dragged it shut: only its title shows until it is wanted
	kids: [SX_PANES]i8,
	w:    f32, // its share of the line it is in
}

Sx_Tree :: struct {
	nodes: [SX_MAX]Sx_Node,
	count: int,
	root:  int, // -1 = empty
}

Sx_Side :: Split_Drop_Side

SPLIT_FOLD_W :: f32(34) // a pane that is only its title, beside others
SPLIT_FOLD_H :: f32(40) // and above or below them

@(private = "file")
sx_add :: proc(t: ^Sx_Tree, n: Sx_Node) -> int {
	if t.count >= SX_MAX do return -1
	t.nodes[t.count] = n
	t.count += 1
	return t.count - 1
}

sx_leaf :: proc(pane: int) -> Sx_Tree {
	t := Sx_Tree{count = 1}
	t.nodes[0] = {pane = i8(pane), w = 1}
	return t
}

sx_empty :: proc(t: ^Sx_Tree) -> bool {return t.root < 0 || t.count == 0}

// Panes left to right, top to bottom.
sx_panes :: proc(t: ^Sx_Tree, out: ^[SX_PANES]int) -> int {
	n := 0
	if !sx_empty(t) do sx_panes_of(t, t.root, out, &n)
	return n
}

sx_panes_of :: proc(t: ^Sx_Tree, i: int, out: ^[SX_PANES]int, n: ^int) {
	nd := &t.nodes[i]
	if nd.dir == .Leaf {
		if n^ < SX_PANES {
			out[n^] = int(nd.pane)
			n^ += 1
		}
		return
	}
	for k in nd.kids[:nd.n] do sx_panes_of(t, int(k), out, n)
}

sx_count :: proc(t: ^Sx_Tree) -> int {
	p: [SX_PANES]int
	return sx_panes(t, &p)
}

// The pane's node, the line it is in (-1: the pane is all there is) and its place there.
sx_find :: proc(t: ^Sx_Tree, pane: int) -> (node, par, at: int) {
	go :: proc(t: ^Sx_Tree, i, par, at, pane: int) -> (int, int, int) {
		nd := &t.nodes[i]
		if nd.dir == .Leaf {
			if int(nd.pane) == pane do return i, par, at
			return -1, -1, -1
		}
		for k, j in nd.kids[:nd.n] {
			if a, b, c := go(t, int(k), i, j, pane); a >= 0 do return a, b, c
		}
		return -1, -1, -1
	}
	if sx_empty(t) do return -1, -1, -1
	return go(t, t.root, -1, 0, pane)
}

// A line inside a line of the same direction is one line, a line of one is that one, and nothing is nothing.
sx_tidy :: proc(src: ^Sx_Tree) -> (dst: Sx_Tree) {
	go :: proc(src, dst: ^Sx_Tree, i: int) -> int {
		nd := src.nodes[i]
		if nd.dir == .Leaf {
			if nd.pane < 0 do return -1
			return sx_add(dst, nd)
		}
		out := Sx_Node{dir = nd.dir, w = nd.w, fold = nd.fold}
		for k in nd.kids[:nd.n] {
			r := go(src, dst, int(k))
			if r < 0 do continue
			c := &dst.nodes[r]
			if c.dir == nd.dir {
				sum: f32
				for g in c.kids[:c.n] do sum += dst.nodes[g].w
				for g in c.kids[:c.n] {
					if out.n >= SX_PANES do break
					dst.nodes[g].w = dst.nodes[g].w / max(sum, 1e-6) * c.w
					out.kids[out.n] = g
					out.n += 1
				}
			} else if out.n < SX_PANES {
				out.kids[out.n] = i8(r)
				out.n += 1
			}
		}
		if out.n == 0 do return -1
		if out.n == 1 {
			k := int(out.kids[0])
			dst.nodes[k].w, dst.nodes[k].fold = nd.w, nd.fold
			return k
		}
		return sx_add(dst, out)
	}
	dst.root = -1
	if !sx_empty(src) do dst.root = go(src, &dst, src.root)
	return
}

sx_without :: proc(t: ^Sx_Tree, pane: int) -> Sx_Tree {
	c := t^
	if n, _, _ := sx_find(&c, pane); n >= 0 do c.nodes[n].pane = -1
	return sx_tidy(&c)
}

// Two panes change places; with one of them not in the tree, the other takes its place.
sx_trade :: proc(t: ^Sx_Tree, a, b: int) -> Sx_Tree {
	c := t^
	x, _, _ := sx_find(&c, a)
	y, _, _ := sx_find(&c, b)
	if x >= 0 do c.nodes[x].pane = i8(b)
	if y >= 0 do c.nodes[y].pane = i8(a)
	return c
}

// `pane` as number `to` in reading order. The places stay as they are; the panes between move up by one.
sx_shift :: proc(t: ^Sx_Tree, pane, to: int) -> Sx_Tree {
	c := t^
	panes, at: [SX_PANES]int
	n := sx_panes(&c, &panes)
	from := -1
	for p, k in panes[:n] {
		at[k], _, _ = sx_find(&c, p)
		if p == pane do from = k
	}
	if from < 0 do return c
	to := clamp(to, 0, n - 1)
	for k := from; k < to; k += 1 do panes[k] = panes[k + 1]
	for k := from; k > to; k -= 1 do panes[k] = panes[k - 1]
	panes[to] = pane
	for p, k in panes[:n] do c.nodes[at[k]].pane = i8(p)
	return c
}

// What one more child gets: as much as the ones there have on average.
@(private = "file")
sx_line_insert :: proc(t: ^Sx_Tree, line, at, kid: int) {
	nd := &t.nodes[line]
	if nd.n >= SX_PANES do return
	sum: f32
	for k in nd.kids[:nd.n] do sum += t.nodes[k].w
	t.nodes[kid].w = sum / f32(max(1, nd.n))
	for j := int(nd.n); j > at; j -= 1 do nd.kids[j] = nd.kids[j - 1]
	nd.kids[at] = i8(kid)
	nd.n += 1
}

// `pane` on `side` of pane `at`, or of the whole split (-1). Joins the line already running that way.
sx_beside :: proc(t: ^Sx_Tree, at, pane: int, side: Sx_Side) -> Sx_Tree {
	c := t^
	if side == .None || sx_empty(&c) do return c
	dir: Split_Dir = (side == .Left || side == .Right) ? .Row : .Column
	pre := side == .Left || side == .Above
	node, par, i := c.root, -1, 0
	if at >= 0 {
		node, par, i = sx_find(&c, at)
		if node < 0 do return c
	}
	nl := sx_add(&c, {pane = i8(pane), w = 1})
	if nl < 0 do return t^
	if par >= 0 && c.nodes[par].dir == dir {
		sx_line_insert(&c, par, i + (pre ? 0 : 1), nl)
		return sx_tidy(&c)
	}
	if at < 0 && c.nodes[node].dir == dir {
		sx_line_insert(&c, node, pre ? 0 : int(c.nodes[node].n), nl)
		return sx_tidy(&c)
	}
	w := c.nodes[node].w
	c.nodes[node].w, c.nodes[node].fold = 1, false
	box := Sx_Node{dir = dir, n = 2, w = w}
	box.kids[0], box.kids[1] = i8(pre ? nl : node), i8(pre ? node : nl)
	b := sx_add(&c, box)
	if b < 0 do return t^
	if par >= 0 do c.nodes[par].kids[i] = i8(b)
	else do c.root = b
	return sx_tidy(&c)
}

// `pane` as child `k` of the line pane `at` is in.
sx_slot :: proc(t: ^Sx_Tree, at, pane, k: int) -> Sx_Tree {
	c := t^
	_, par, _ := sx_find(&c, at)
	if par < 0 do return c
	nl := sx_add(&c, {pane = i8(pane), w = 1})
	if nl < 0 do return c
	sx_line_insert(&c, par, clamp(k, 0, int(c.nodes[par].n)), nl)
	return sx_tidy(&c)
}

// The arrangement without its sizes: equal for two trees that look the same but for where the lines are.
sx_shape :: proc(t: ^Sx_Tree) -> u64 {
	mix :: proc(h: ^u64, v: u64) {h^ = (h^ ~ v) * 0x100000001b3}
	go :: proc(t: ^Sx_Tree, i: int, h: ^u64) {
		nd := &t.nodes[i]
		mix(h, u64(nd.dir) << 8 | u64(u8(nd.pane)) * (nd.dir == .Leaf ? 1 : 0))
		for k in nd.kids[:nd.n] do go(t, int(k), h)
		mix(h, 0xff)
	}
	h: u64 = 0xcbf29ce484222325
	if !sx_empty(t) do go(t, t.root, &h)
	return h
}

// ── Sizes ────────────────────────────────────────────────────────────────────

Sx_Seam :: struct {
	node:    int, // the line, and the child before the seam
	i:       int,
	row:     bool, // children side by side: a vertical line
	pos:     f32,
	a, b:    f32, // where it runs, on the other axis
	from:    f32, // the line's start and length along its own
	tot:     f32,
	sz:      [SX_PANES]f32, // what each child got
}

Sx_Layout :: struct {
	r:      [SX_PANES]Rect,
	has:    [SX_PANES]bool,
	folded: [SX_PANES]bool, // only its title has room
	seams:  [SX_PANES]Sx_Seam,
	n:      int,
}

// Rank by last use, 0 = now. Sx_Age{} means no order: the first one stays open.
Sx_Age :: [SX_PANES]i32

@(private = "file")
sx_age :: proc(t: ^Sx_Tree, i: int, age: ^Sx_Age) -> i32 {
	nd := &t.nodes[i]
	if nd.dir == .Leaf do return age[clamp(int(nd.pane), 0, SX_PANES - 1)]
	best := max(i32)
	for k in nd.kids[:nd.n] do best = min(best, sx_age(t, int(k), age))
	return best
}

@(private = "file")
sx_pane_min :: proc(row: bool) -> f32 {return row ? SPLIT_PANE_MIN_W : SPLIT_PANE_MIN_H}
@(private = "file")
sx_fold_size :: proc(row: bool) -> f32 {return row ? SPLIT_FOLD_W : SPLIT_FOLD_H}

// The least it can be: one pane open, the others their titles.
sx_least :: proc(t: ^Sx_Tree, i: int, row: bool) -> f32 {
	nd := &t.nodes[i]
	if nd.dir == .Leaf do return sx_pane_min(row)
	if (nd.dir == .Row) == row {
		least := max(f32)
		for k in nd.kids[:nd.n] do least = min(least, sx_least(t, int(k), row))
		return least + f32(nd.n - 1) * sx_fold_size(row)
	}
	most: f32
	for k in nd.kids[:nd.n] do most = max(most, sx_least(t, int(k), row))
	return most
}

// What it would like: every pane in it open. A wide neighbour gives way before anything folds.
sx_want :: proc(t: ^Sx_Tree, i: int, row: bool, open := false) -> f32 {
	nd := &t.nodes[i]
	if nd.fold && !open do return sx_fold_size(row)
	if nd.dir == .Leaf do return sx_pane_min(row)
	if (nd.dir == .Row) == row {
		sum: f32
		for k in nd.kids[:nd.n] do sum += sx_want(t, int(k), row)
		return sum
	}
	most: f32
	for k in nd.kids[:nd.n] do most = max(most, sx_want(t, int(k), row, true))
	return most
}

sx_solve :: proc(t: ^Sx_Tree, w, h: f32, age: Sx_Age = {}, plain := false) -> (out: Sx_Layout) {
	go :: proc(t: ^Sx_Tree, i: int, x, y, w, h: f32, age: ^Sx_Age, plain, shut: bool, out: ^Sx_Layout) {
		nd := t.nodes[i]
		if nd.dir == .Leaf {
			p := clamp(int(nd.pane), 0, SX_PANES - 1)
			out.r[p], out.has[p], out.folded[p] = {x, y, w, h}, true, shut
			return
		}
		row := nd.dir == .Row
		tot := row ? w : h
		fs := sx_fold_size(row)
		n := int(nd.n)
		fold: [SX_PANES]bool
		if !plain {
			open := 0
			for k in 0 ..< n {
				fold[k] = t.nodes[nd.kids[k]].fold
				if !fold[k] do open += 1
			}
			if open == 0 { // one always shows
				best := 0
				for k in 1 ..< n do if sx_age(t, int(nd.kids[k]), age) < sx_age(t, int(nd.kids[best]), age) do best = k
				fold[best] = false
				open = 1
			}
			for open >= 2 {
				need := f32(n - open) * fs
				oldest := -1
				for k in 0 ..< n do if !fold[k] {
					need += sx_least(t, int(nd.kids[k]), row)
					if oldest < 0 || sx_age(t, int(nd.kids[k]), age) >= sx_age(t, int(nd.kids[oldest]), age) do oldest = k
				}
				if need <= tot do break
				fold[oldest] = true
				open -= 1
			}
		}
		sz: [SX_PANES]f32
		set: [SX_PANES]bool
		left := tot
		wants: f32
		for k in 0 ..< n {
			if fold[k] {
				sz[k], set[k] = min(fs, tot), true
				left -= sz[k]
			} else do wants += sx_want(t, int(nd.kids[k]), row, true)
		}
		roomy := wants <= left
		if !plain do for {
			sum: f32
			free := 0
			for k in 0 ..< n do if !set[k] {
				sum += t.nodes[nd.kids[k]].w
				free += 1
			}
			if free < 2 do break
			hit := false
			for k in 0 ..< n {
				if set[k] do continue
				need := roomy ? sx_want(t, int(nd.kids[k]), row, true) : sx_least(t, int(nd.kids[k]), row)
				if left * t.nodes[nd.kids[k]].w / max(sum, 1e-6) < need - 0.5 {
					sz[k], set[k] = need, true
					left -= need
					hit = true
					break
				}
			}
			if !hit do break
		}
		sum: f32
		for k in 0 ..< n do if !set[k] do sum += t.nodes[nd.kids[k]].w
		for k in 0 ..< n do if !set[k] do sz[k] = left * t.nodes[nd.kids[k]].w / max(sum, 1e-6)
		at := row ? x : y
		for k in 0 ..< n {
			a, b := math.round(at), math.round(at + sz[k])
			at += sz[k]
			if k < n - 1 && out.n < len(out.seams) {
				out.seams[out.n] = {node = i, i = k, row = row, pos = b, a = row ? y : x, b = row ? y + h : x + w, from = row ? x : y, tot = tot, sz = sz}
				out.n += 1
			}
			if row do go(t, int(nd.kids[k]), a, y, b - a, h, age, plain, shut || fold[k], out)
			else do go(t, int(nd.kids[k]), x, a, w, b - a, age, plain, shut || fold[k], out)
		}
	}
	if sx_empty(t) do return
	age := age
	go(t, t.root, 0, 0, w, h, &age, plain, false, &out)
	return
}

// Opens every line pane `pane` is folded away in.
sx_unfold :: proc(t: ^Sx_Tree, pane: int) -> (changed: bool) {
	go :: proc(t: ^Sx_Tree, i, pane: int, changed: ^bool) -> bool {
		nd := &t.nodes[i]
		in_it := nd.dir == .Leaf && int(nd.pane) == pane
		for k in nd.kids[:nd.n] do if !in_it do in_it = go(t, int(k), pane, changed)
		if in_it && nd.fold {
			nd.fold = false
			changed^ = true
		}
		return in_it
	}
	if !sx_empty(t) do _ = go(t, t.root, pane, &changed)
	return
}

// The panes of one line share it equally.
sx_even_line :: proc(t: ^Sx_Tree, line: int) {
	if line < 0 || line >= t.count || t.nodes[line].dir == .Leaf do return
	nd := t.nodes[line]
	for k in nd.kids[:nd.n] do t.nodes[k].w, t.nodes[k].fold = 1, false
}

// ── To and from the split ────────────────────────────────────────────────────

sx_from :: proc(sp: ^Split_Tab) -> (t: Sx_Tree) {
	go :: proc(sp: ^Split_Tab, i: int, t: ^Sx_Tree) -> int {
		nd := sp.nodes[i]
		if nd.dir == .Leaf do return sx_add(t, {pane = nd.pane, w = 1, fold = nd.fold})
		a, b := go(sp, int(nd.a), t), go(sp, int(nd.b), t)
		if a < 0 || b < 0 do return -1
		r := clamp(nd.ratio, 0.001, 0.999)
		t.nodes[a].w, t.nodes[b].w = r, 1 - r
		box := Sx_Node{dir = nd.dir, n = 2, w = 1, fold = nd.fold}
		box.kids[0], box.kids[1] = i8(a), i8(b)
		return sx_add(t, box)
	}
	split_tree_ensure(sp)
	t.root = -1
	if sp.node_count <= 0 do return
	t.root = go(sp, 0, &t)
	return sx_tidy(&t)
}

sx_to :: proc(t: ^Sx_Tree, sp: ^Split_Tab) {
	put :: proc(t: ^Sx_Tree, i: int, sp: ^Split_Tab) -> int {
		nd := t.nodes[i]
		if nd.dir != .Leaf do return line(t, i, 0, sp)
		me := sp.node_count
		sp.node_count += 1
		sp.nodes[me] = {pane = nd.pane, fold = nd.fold}
		return me
	}
	line :: proc(t: ^Sx_Tree, i, from: int, sp: ^Split_Tab) -> int {
		nd := t.nodes[i]
		n := int(nd.n)
		if from == n - 1 do return put(t, int(nd.kids[from]), sp)
		me := sp.node_count
		sp.node_count += 1
		rest: f32
		for k in nd.kids[from:n] do rest += t.nodes[k].w
		a := put(t, int(nd.kids[from]), sp)
		b := line(t, i, from + 1, sp)
		sp.nodes[me] = {dir = nd.dir, a = i8(a), b = i8(b), ratio = clamp(t.nodes[nd.kids[from]].w / max(rest, 1e-6), 0.001, 0.999), fold = from == 0 && nd.fold}
		return me
	}
	sp.nodes, sp.node_count = {}, 0
	if !sx_empty(t) && sx_count(t) <= MAX_SPLIT_PANES do _ = put(t, t.root, sp)
}

// ── Where a held pane would go ───────────────────────────────────────────────
// Judged against the others as they stand without it, which never changes while it is held: the same spot
// always gives the same layout, and the room it makes is always under the pointer.

SPLIT_EDGE_BAND :: f32(16) // at the split's own edge: along all of it

Sx_Aim :: struct {
	w, h:  f32,       // the sheet
	held:  int,       // its number in the trees
	mine:  bool,      // it was in this split when it was picked up
	orig:  Sx_Tree,   // the split then
	rest:  Sx_Tree,   // and without it
	r0:    Sx_Layout, // of orig
	rr:    Sx_Layout, // of rest
	armed: bool,      // has been clear of the edge once, so the edge means the edge
	age:   Sx_Age,
}

Sx_Hit :: struct {
	home: bool, // back where it was
	tree: Sx_Tree,
	key:  u64,  // changes when the place does
	gone: int,  // it takes this pane's place, which leaves the split; -1 = none
}

sx_aim :: proc(split: ^Sx_Tree, held: int, mine: bool, w, h: f32, age: Sx_Age = {}) -> (a: Sx_Aim) {
	a = {w = w, h = h, held = held, mine = mine, orig = split^, age = age}
	a.rest = mine ? sx_without(split, held) : split^
	a.r0 = sx_solve(&a.orig, w, h, age)
	a.rr = sx_solve(&a.rest, w, h, age)
	return
}

@(private = "file")
sx_key :: proc(tag, a, b: int) -> u64 {return u64(tag) << 32 | u64(u16(a)) << 16 | u64(u16(b)) | 1 << 48}

sx_target :: proc(a: ^Sx_Aim, x, y: f32) -> (hit: Sx_Hit) {
	home := Sx_Hit{home = true, tree = a.orig, gone = -1}
	if sx_empty(&a.rest) do return home
	n := sx_count(&a.rest)
	full := n >= MAX_SPLIT_PANES
	hit = home
	hit.home = false
	edge := min(x, a.w - x, y, a.h - y)
	band := edge < SPLIT_EDGE_BAND
	if !band do a.armed = true
	if band && a.armed && !full && n > 1 {
		side: Sx_Side = edge == x ? .Left : edge == a.w - x ? .Right : edge == y ? .Above : .Below
		hit.tree = sx_beside(&a.rest, -1, a.held, side)
		hit.key = sx_key(1, int(side), 0)
	} else if a.mine && rect_contains(a.r0.r[a.held], x, y) && !(band && a.armed) {
		return home
	} else {
		cx, cy := clamp(x, 0, a.w - 1), clamp(y, 0, a.h - 1)
		p := -1
		for k in 0 ..< SX_PANES do if a.rr.has[k] && rect_contains(a.rr.r[k], cx, cy) do p = k
		if p < 0 do return home
		r := a.rr.r[p]
		fx, fy := (cx - r.x) / max(1, r.w), (cy - r.y) / max(1, r.h)
		_, par, _ := sx_find(&a.rest, p)
		mid := abs(fx - 0.5) < 0.2 && abs(fy - 0.5) < 0.2
		sib := false // in one line with it: passing it is already trading places
		if a.mine {
			_, pa, _ := sx_find(&a.orig, a.held)
			_, pb, _ := sx_find(&a.orig, p)
			sib = pa == pb
		}
		if full || (n > 1 && mid && !sib && (!a.mine || rect_contains(a.r0.r[p], x, y))) {
			if a.mine {
				hit.tree = sx_trade(&a.orig, a.held, p)
			} else {
				hit.tree = sx_trade(&a.rest, p, a.held)
				hit.gone = p
			}
			hit.key = sx_key(2, p, 0)
		} else {
			across := fy < 0.28 || fy > 0.72
			row := !across
			cross := false
			if par >= 0 {
				row = a.rest.nodes[par].dir == .Row
				cross = row ? across : (fx < 0.28 || fx > 0.72)
			}
			if par < 0 || cross {
				lr := par >= 0 ? !row : row
				side: Sx_Side = lr ? (fx < 0.5 ? .Left : .Right) : (fy < 0.5 ? .Above : .Below)
				hit.tree = sx_beside(&a.rest, p, a.held, side)
				hit.key = sx_key(3, p, int(side))
			} else {
				best := max(f32)
				for k in 0 ..= int(a.rest.nodes[par].n) {
					q := sx_slot(&a.rest, p, a.held, k)
					l := sx_solve(&q, a.w, a.h, a.age)
					rc := l.r[a.held]
					d := row ? abs(rc.x + rc.w * 0.5 - x) : abs(rc.y + rc.h * 0.5 - y)
					if d < best {
						best = d
						hit.tree = q
						hit.key = sx_key(4, par, k)
					}
				}
			}
		}
	}
	if a.mine && sx_shape(&hit.tree) == sx_shape(&a.orig) do return home
	return
}

// A row let go among a split's rows: beside the one above it, on the side that leaves everyone the most room.
sx_join :: proc(t: ^Sx_Tree, held, k: int, w, h: f32) -> Sx_Tree {
	panes: [SX_PANES]int
	n := sx_panes(t, &panes)
	if n == 0 do return sx_leaf(held)
	at := panes[clamp(k - 1, 0, n - 1)]
	sides := k > 0 ? [2]Sx_Side{.Right, .Below} : [2]Sx_Side{.Left, .Above}
	best: Sx_Tree
	most := f32(-1)
	for s in sides {
		q := sx_beside(t, at, held, s)
		l := sx_solve(&q, w, h, plain = true)
		room := max(f32)
		for p in 0 ..< SX_PANES do if l.has[p] do room = min(room, l.r[p].w / SPLIT_PANE_MIN_W, l.r[p].h / SPLIT_PANE_MIN_H)
		if room > most + 0.001 do best, most = q, room
	}
	return best
}

// ── Lines between panes ──────────────────────────────────────────────────────

Sx_Grab :: struct {
	start: Sx_Tree,
	lay:   Sx_Layout,
	on:    [SX_PANES]bool, // the seams that move
	n:     int,            // 0 = nothing grabbed
	x, y:  f32,            // where it was grabbed
	stop:  [SX_PANES]Sx_Stop,
	tap:   bool, // the last move brought a line to a stop
}

// The stop a grabbed line is at. It keeps the line until the pointer is SPLIT_LET_GO past where it caught it, so
// a finger resting on the edge of its reach doesn't make the line flicker.
Sx_Stop :: struct {
	at:   int, // 1 + which one; 0 = clear of them all
	held: bool, // false: passed freely, and it catches again only once the line has been clear of it
}

// The seams under a point: one, or two or three where they meet (then both ways move), and the ones that carry
// on in a straight line from them. `one`: only those under the point.
sx_seams_at :: proc(lay: ^Sx_Layout, x, y: f32, one := false) -> (on: [SX_PANES]bool, n: int) {
	inl := false
	for k in 0 ..< lay.n {
		v := &lay.seams[k]
		p, q := v.row ? x : y, v.row ? y : x
		if p <= v.pos - SEAM_BEFORE - 1 || p >= v.pos + SEAM_AFTER || q <= v.a - 8 || q >= v.b + 8 do continue
		on[k] = true
		n += 1
		if q >= v.a && q <= v.b do inl = true
	}
	if !inl do return {}, 0
	if one do return
	for grew := true; grew; {
		grew = false
		for k in 0 ..< lay.n do if on[k] do for u in 0 ..< lay.n {
			v, o := &lay.seams[k], &lay.seams[u]
			if on[u] || o.row != v.row || abs(o.pos - v.pos) >= 2 || (abs(o.a - v.b) >= 2 && abs(o.b - v.a) >= 2) do continue
			on[u] = true
			n += 1
			grew = true
		}
	}
	return
}

SPLIT_MAGNET       :: f32(6) // how near a half or another line catches
SPLIT_MAGNET_THIRD :: f32(4)
SPLIT_LET_GO       :: f32(3)

@(private = "file")
sx_stops :: proc(g: ^Sx_Grab, k: int) -> (stops: [SX_PANES + 3]f32, n: int) {
	v := &g.lay.seams[k]
	stops[0], stops[1], stops[2] = v.from + v.tot * 0.5, v.from + v.tot / 3, v.from + v.tot * 2 / 3
	n = 3
	for u in 0 ..< g.lay.n do if !g.on[u] && g.lay.seams[u].row == v.row {
		stops[n] = g.lay.seams[u].pos
		n += 1
	}
	return
}

@(private = "file")
sx_reach :: proc(stop: int) -> f32 {return stop == 1 || stop == 2 ? SPLIT_MAGNET_THIRD : SPLIT_MAGNET}

// A line picked up at a stop is already held there: that is no catch to feel.
sx_grab_seed :: proc(g: ^Sx_Grab) {
	for k in 0 ..< g.lay.n do if g.on[k] {
		stops, n := sx_stops(g, k)
		for s, j in stops[:n] do if abs(s - g.lay.seams[k].pos) < 1 {
			g.stop[k] = {j + 1, true}
			break
		}
	}
}

// Where line `k` goes with the pointer at `pos`. Only a stop between `lo` and `hi`, where the line can be, holds it.
@(private = "file")
sx_hold :: proc(g: ^Sx_Grab, k: int, pos, lo, hi: f32, fine: bool) -> f32 {
	stops, n := sx_stops(g, k)
	st := &g.stop[k]
	if st.at > 0 && abs(stops[st.at - 1] - pos) >= sx_reach(st.at - 1) + SPLIT_LET_GO do st^ = {}
	if fine do st.held = false
	if st.at == 0 {
		best := max(f32)
		for s, j in stops[:n] {
			reach := sx_reach(j)
			d := abs(s - pos)
			if d >= reach || d >= best || s - reach - SPLIT_LET_GO < lo || s + reach + SPLIT_LET_GO > hi do continue
			best = d
			st^ = {j + 1, !fine}
		}
		if st.held do g.tap = true
	}
	return st.held ? stops[st.at - 1] : pos
}

// The grabbed lines follow the pointer one to one, holding at halves, thirds and the other lines. Pushed well
// past the least a side can be, that side folds to its title. `fine`: no holding.
sx_drag :: proc(g: ^Sx_Grab, x, y: f32, fine := false) -> Sx_Tree {
	t := g.start
	g.tap = false
	for k in 0 ..< g.lay.n {
		if !g.on[k] do continue
		v := &g.lay.seams[k]
		fs := sx_fold_size(v.row)
		pos := v.pos + (v.row ? x - g.x : y - g.y)
		line := t.nodes[v.node]
		ia, ib := int(line.kids[v.i]), int(line.kids[v.i + 1])
		tot := v.sz[v.i] + v.sz[v.i + 1]
		fits := sx_want(&t, ia, v.row, true) + sx_want(&t, ib, v.row, true) <= tot
		lo :: proc(t: ^Sx_Tree, i: int, row, fits: bool, top: f32) -> f32 {return min(fits ? sx_want(t, i, row, true) : sx_least(t, i, row), top)}
		ma, mb := lo(&t, ia, v.row, fits, tot - fs), lo(&t, ib, v.row, fits, tot - fs)
		for j in 0 ..< int(line.n) {
			kid := &t.nodes[line.kids[j]]
			if !kid.fold || j == v.i || j == v.i + 1 do kid.w = max(1, v.sz[j])
		}
		na, nb := &t.nodes[ia], &t.nodes[ib]
		na.fold, nb.fold = false, false
		base := v.pos - v.sz[v.i]
		pos = sx_hold(g, k, pos, base + ma, base + tot - mb, fine)
		a := v.sz[v.i] + pos - v.pos
		if a < ma {
			if a < ma * 0.55 do na.fold = true
			else if tot - ma >= mb do a = ma
		} else if tot - a < mb {
			if tot - a < mb * 0.55 do nb.fold = true
			else if tot - mb >= ma do a = tot - mb
		}
		a = clamp(a, 1, tot - 1)
		na.w = na.fold ? ma : nb.fold ? tot - fs : a
		nb.w = nb.fold ? mb : na.fold ? tot - fs : tot - a
	}
	return t
}

// The pane reached from `from` in a direction: next to it, and of those the last one used.
sx_toward :: proc(lay: ^Sx_Layout, from, dx, dy: int, age: ^Sx_Age) -> int {
	if from < 0 || from >= SX_PANES || !lay.has[from] do return -1
	c := lay.r[from]
	best, score := -1, max(f32)
	for p in 0 ..< SX_PANES {
		if p == from || !lay.has[p] do continue
		r := lay.r[p]
		ok: bool
		switch {
		case dx < 0: ok = r.x + r.w <= c.x + 1
		case dx > 0: ok = r.x >= c.x + c.w - 1
		case dy < 0: ok = r.y + r.h <= c.y + 1
		case dy > 0: ok = r.y >= c.y + c.h - 1
		}
		lap := dx != 0 ? r.y < c.y + c.h && r.y + r.h > c.y : r.x < c.x + c.w && r.x + r.w > c.x
		if !ok || !lap do continue
		gap := dx < 0 ? c.x - r.x - r.w : dx > 0 ? r.x - c.x - c.w : dy < 0 ? c.y - r.y - r.h : r.y - c.y - c.h
		if d := gap * 8 + f32(age[p]); d < score do best, score = p, d
	}
	return best
}
