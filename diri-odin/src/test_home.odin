package diri

import "base:runtime"
import "core:os"

// HOME, for a test that swaps it. Kept on the heap: every app_frame empties the temp allocator.
test_home_save :: proc() -> string {
	home, _ := os.lookup_env("HOME", runtime.heap_allocator())
	return home
}

test_home_restore :: proc(home: string) {
	os.set_env("HOME", home)
	delete(home, runtime.heap_allocator())
}
