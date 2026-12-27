package diri

import "core:hash/xxhash"

foreign import libc_wrap { SYSTEM_LIB }

@(private = "file")
foreign libc_wrap {
	pthread_main_np :: proc() -> i32 ---
}

// For cache keys over text that is looked up every frame. XXH3 asserts on an empty slice.
text_hash :: proc(s: string) -> u64 {
	return len(s) == 0 ? 0x9E3779B97F4A7C15 : u64(xxhash.XXH3_64(transmute([]u8)s))
}

wrap_on_main_thread :: proc() -> bool {
	when ODIN_TEST do if g_test_as_main do return true
	return pthread_main_np() != 0
}

// Tests run beside the main thread, where the caches of measured text are off. One that holds
// g_dterm_test_mu can turn them on for itself.
@(thread_local)
g_test_as_main: bool

// ── Wrap results cache ───────────────────────────────────────────────────────
// wrap_text_lines measures the line prefix after every word, and text over 128 bytes is not in
// the platform's shaped-line cache, so wrapping a paragraph shapes it O(words) times. Callers
// (sidebar row cards, tool descriptions, notes, toasts) wrap the same strings on every frame:
// in a sample of the live app 65% of frame time was CoreText shaping under wrap_text_lines.
// Results depend only on the bytes, width, size and style, so they are kept here keyed by a
// hash of all four and checked against the stored length. The code and terminal fonts can be changed
// while the app runs, so the key says which one it was (font_style_gen).
// Only the main thread (the UI) uses it, so it needs no lock.

WRAP_CACHE_ENABLED :: #config(WRAP_CACHE, true) // -define:WRAP_CACHE=false for before/after benches
WRAP_CACHE_SLOTS :: 512
WRAP_CACHE_LINES :: 24 // longer results are not cached (they are rare and the frame is not hot)

@(private = "file")
Wrap_Cache_Entry :: struct {
	key:      u64,
	text_len: int,
	cap:      int, // len(out_lines) of the call that filled it
	n:        int,
	lines:    [WRAP_CACHE_LINES]Wrapped_Line,
}

@(private = "file")
g_wrap_cache: []Wrap_Cache_Entry

@(private = "file")
wrap_cache_key :: proc(text: string, max_w, size_pt: f32, style: Font_Style) -> u64 {
	h := text_hash(text)
	h = (h ~ u64(transmute(u32)max_w)) * 1099511628211
	h = (h ~ u64(transmute(u32)size_pt)) * 1099511628211
	h = (h ~ (u64(style) | u64(font_style_gen(style)) << 8)) * 1099511628211
	return h | 1 // 0 marks an empty slot
}

// A cached result answers a call when it is complete (fewer lines than its call's capacity, so
// nothing was cut) and fits the new buffer, or when it came from a call with the same capacity.
wrap_cache_get :: proc(text: string, max_w, size_pt: f32, style: Font_Style, out: []Wrapped_Line) -> (int, bool) {
	if !WRAP_CACHE_ENABLED || len(g_wrap_cache) == 0 || !wrap_on_main_thread() do return 0, false
	key := wrap_cache_key(text, max_w, size_pt, style)
	e := &g_wrap_cache[key % WRAP_CACHE_SLOTS]
	if e.key != key || e.text_len != len(text) do return 0, false
	if !((e.n < e.cap && e.n < len(out)) || e.cap == len(out)) do return 0, false
	n := min(e.n, len(out))
	copy(out[:n], e.lines[:n])
	return n, true
}

wrap_cache_put :: proc(text: string, max_w, size_pt: f32, style: Font_Style, lines: []Wrapped_Line, cap: int) {
	if !WRAP_CACHE_ENABLED || len(lines) > WRAP_CACHE_LINES || !wrap_on_main_thread() do return // main thread only: no lock
	if len(g_wrap_cache) == 0 do g_wrap_cache = make([]Wrap_Cache_Entry, WRAP_CACHE_SLOTS)
	key := wrap_cache_key(text, max_w, size_pt, style)
	e := &g_wrap_cache[key % WRAP_CACHE_SLOTS]
	e.key = key
	e.text_len = len(text)
	e.cap = cap
	e.n = len(lines)
	copy(e.lines[:], lines)
}
