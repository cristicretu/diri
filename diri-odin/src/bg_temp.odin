package diri

import "base:runtime"

// ── Background temp arenas ────────────────────────────────────────────────────
// context.temp_allocator is a thread-local growing arena (4 MiB blocks, malloc-backed). The main
// thread frees it every frame, but work run through diri_os_dispatch_async_bg lands on pooled GCD
// worker threads that never free it: every run appended blocks to its worker's arena, and when GCD
// retired an idle worker its arena leaked outright. In the field that was 76+ 4 MiB blocks
// (~350 MB of the GUI's footprint) and still growing.
//
// The C trampoline (platform_macos.m) now detaches the worker's arena right after the work proc
// returns and releases it on a background queue once the main-thread done proc has run, so temp
// data the work proc handed over stays valid exactly as long as it did before, and no worker
// thread keeps temp memory between jobs.

// Moves the calling thread's temp arena into a heap box and leaves the thread with an empty one.
// Returns nil when the thread never touched its temp allocator.
@(export, link_name = "diri_bg_temp_detach")
diri_bg_temp_detach :: proc "c" () -> rawptr {
	d := &runtime.global_default_temp_allocator_data
	if d.arena.curr_block == nil do return nil
	context = runtime.default_context()
	held, err := new(runtime.Default_Temp_Allocator, runtime.heap_allocator())
	if err != nil || held == nil {
		runtime.default_temp_allocator_destroy(d) // cannot box it: drop it now rather than keep it
		return nil
	}
	held^ = d^
	d^ = {}
	return held
}

// Frees an arena returned by diri_bg_temp_detach. Safe from any thread; nil is a no-op.
@(export, link_name = "diri_bg_temp_release")
diri_bg_temp_release :: proc "c" (p: rawptr) {
	if p == nil do return
	held := (^runtime.Default_Temp_Allocator)(p)
	runtime.default_temp_allocator_destroy(held)
	context = runtime.default_context()
	free(held, runtime.heap_allocator())
}

// Bytes the calling thread's temp arena currently holds (capacity, not use). Tests and probes.
temp_arena_capacity :: proc() -> uint {
	return runtime.global_default_temp_allocator_data.arena.total_capacity
}
