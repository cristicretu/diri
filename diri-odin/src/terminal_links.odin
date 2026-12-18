package diri

import "core:strings"

// ── Hyperlink table ───────────────────────────────────────────────────────────
// A cell holds a link id, 1..N into ts.hyperlinks. An id that a cell still uses must never be given
// another URL, or that cell opens the wrong page. When the table fills up, links that no cell shows
// are dropped, then the ones furthest back in scrollback; cells of a dropped link become plain text.

TERM_MAX_HYPERLINKS :: 1024
TERM_LINKS_KEEP     :: TERM_MAX_HYPERLINKS * 3 / 4 // kept when full, so a full table isn't swept per link

term_intern_hyperlink :: proc(ts: ^Term_Session, uri: string) -> u16 {
	if len(uri) == 0 do return 0
	// Newest first: programs mostly repeat the links they just printed.
	#reverse for existing, idx in ts.hyperlinks {
		if existing == uri do return u16(idx + 1)
	}
	if len(ts.hyperlinks) >= TERM_MAX_HYPERLINKS do term_links_gc(ts, TERM_LINKS_KEEP)
	append(&ts.hyperlinks, strings.clone(uri))
	return u16(len(ts.hyperlinks))
}

// Old id -> new id (0 = dropped) keeping at most `keep` links: the pen's, then the ones nearest the
// bottom of the terminal. Kept links stay in table order. Index 0 is "no link". Temp allocated.
term_links_remap :: proc(ts: ^Term_Session, keep: int) -> []u16 {
	remap := make([]u16, len(ts.hyperlinks) + 1, context.temp_allocator)
	if len(ts.hyperlinks) <= keep {
		for &r, i in remap do r = u16(i)
		return remap
	}
	left := keep
	take :: proc(remap: []u16, left: ^int, id: u16) {
		if left^ <= 0 || id == 0 || int(id) >= len(remap) || remap[id] != 0 do return
		remap[id] = 1
		left^ -= 1
	}
	walk :: proc(remap: []u16, left: ^int, cells: []Term_Cell) {
		if left^ <= 0 do return
		#reverse for c in cells do if c.link_id != 0 do take(remap, left, c.link_id)
	}
	take(remap, &left, ts.active_link_id)
	walk(remap, &left, term_active_screen(ts).cells[:])
	walk(remap, &left, ts.sync_snapshot.cells[:])
	walk(remap, &left, ts.use_alt ? ts.primary.cells[:] : ts.alt.cells[:])
	#reverse for line in ts.sb_lines {
		if left <= 0 do break
		walk(remap, &left, line[:])
	}
	next := u16(0)
	for &r in remap {
		if r == 0 do continue
		next += 1
		r = next
	}
	return remap
}

@(private = "file")
term_links_gc :: proc(ts: ^Term_Session, keep: int) {
	remap := term_links_remap(ts, keep)
	next := 0
	for uri, i in ts.hyperlinks {
		if remap[i + 1] == 0 {
			delete(uri)
			continue
		}
		ts.hyperlinks[next] = uri
		next += 1
	}
	resize(&ts.hyperlinks, next)

	rewrite :: proc(remap: []u16, cells: []Term_Cell) {
		for &c in cells do if c.link_id != 0 do c.link_id = term_link_remapped(remap, c.link_id)
	}
	rewrite(remap, ts.primary.cells[:])
	rewrite(remap, ts.alt.cells[:])
	rewrite(remap, ts.sync_snapshot.cells[:])
	for line in ts.sb_lines do rewrite(remap, line[:])
	// Pooled rows and the ring outside the window are overwritten whole before reuse.
	ts.active_link_id = term_link_remapped(remap, ts.active_link_id)
}

term_link_remapped :: #force_inline proc(remap: []u16, id: u16) -> u16 {
	return remap[id] if int(id) < len(remap) else 0
}
