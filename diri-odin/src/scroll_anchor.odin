package diri

// What someone is reading stays where it is when the content around it changes height.
//
// An anchor names an item and where on screen it was when the person last scrolled. Every layout puts
// the offset back to `item's y - screen_y`, from scratch: nothing is added to the offset it had, so
// nothing adds up, however many times a window is resized. And nothing has to say that the person
// scrolled. `offset` is the one the anchor last produced, so a different one means somebody moved it:
// the item moves with it, and the next drawn frame picks a new anchor.

Scroll_Anchor :: struct {
	id:       u64, // 0 = none
	sub:      f32, // from the item's top to the pinned point: 0 unless the item runs past the top edge
	screen_y: f32, // the pinned point, from the top of the view
	offset:   f32,
}

// Pins the item at content `y` as it shows now. One that runs past the top edge is pinned at that edge.
scroll_anchor_pick :: proc(a: ^Scroll_Anchor, id: u64, y, offset: f32) {
	a^ = {id = id, sub = max(0, offset - y), screen_y = max(0, y - offset), offset = offset}
}

// True when `offset` is not where the anchor left it. The pinned point goes along.
scroll_anchor_moved :: proc(a: ^Scroll_Anchor, offset: f32) -> bool {
	if a.offset == offset do return false
	a.screen_y -= offset - a.offset
	a.offset = offset
	return true
}

// The item is at `y` now: the offset that shows it where it was. Past an end it rests at the end, and
// the anchor still remembers, so shrinking a window and growing it again comes back to the same place.
scroll_anchor_place :: proc(a: ^Scroll_Anchor, y, max_off: f32) -> f32 {
	a.offset = clamp(y + a.sub - a.screen_y, 0, max(0, max_off))
	return a.offset
}

// Content above was added to or removed from `offset` by hand: the anchor already accounts for it.
scroll_anchor_shift :: proc(a: ^Scroll_Anchor, d: f32) {
	a.offset += d
}

// Keeps `offset` in range without it counting as the person scrolling.
scroll_anchor_clamp :: proc(a: ^Scroll_Anchor, offset, max_off: f32) -> f32 {
	to := clamp(offset, 0, max(0, max_off))
	if a.offset == offset do a.offset = to
	return to
}
