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
	context = runtime.default_context()
	// core:os keeps its own thread-local scratch arenas (4 MiB malloc blocks, os/allocators.odin)
	// for env lookups, path and process calls. Only Odin threads run the cleaner at exit; on a
	// GCD worker the block leaked when the worker retired: 32 leaked blocks (128 MB) in 4 min of
	// the live app (`leaks`), "HOME" from os.get_env in each. Release them after every job.
	runtime.run_thread_local_cleaners()
	d := &runtime.global_default_temp_allocator_data
	if d.arena.curr_block == nil do return nil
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

// ── Page-backed blocks for worker arenas ──────────────────────────────────────
// Freed malloc blocks of this size stay dirty in malloc's cache and keep counting toward the
// app's footprint: 64 freed 4 MiB blocks measured 280.9 MB before and after free, and
// malloc_zone_pressure_relief released 0 (macOS 27, `diri-odin --bench memattr`). Worker arenas
// therefore take their blocks straight from the VM system and give them back on release.

@(private = "file")
BG_PAGE_HDR :: 64

@(private = "file")
bg_page_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if alignment > BG_PAGE_HDR || size < 0 do return nil, .Invalid_Argument
		total := uint(size + BG_PAGE_HDR)
		base := diri_vm_alloc(total) // zero-filled pages
		if base == nil do return nil, .Out_Of_Memory
		(^uint)(base)^ = total
		return ([^]byte)(base)[BG_PAGE_HDR:][:size], nil
	case .Free:
		if old_memory == nil do return nil, nil
		base := rawptr(uintptr(old_memory) - BG_PAGE_HDR)
		diri_vm_free(base, (^uint)(base)^)
		return nil, nil
	case .Query_Features:
		set := (^runtime.Allocator_Mode_Set)(old_memory)
		if set != nil do set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Query_Features}
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

bg_page_allocator :: proc "contextless" () -> runtime.Allocator {
	return runtime.Allocator{procedure = bg_page_allocator_proc}
}

// The calling thread's scratch memory takes page-backed blocks from here on. The daemon's loop and
// the window's frames free their scratch every turn, but malloc kept what a busy turn had used: a
// daemon holding 59 MB with 100 agents writing long replies weighed 1.1 GB, and the window kept the
// scratch of reading its first snapshot for as long as it ran.
temp_arena_use_pages :: proc "contextless" () {
	runtime.global_default_temp_allocator_data.arena.backing_allocator = bg_page_allocator()
}

// Called by the C trampoline before a worker runs: its temp arena (if it has none yet) will take
// page-backed blocks, so diri_bg_temp_release returns the memory to the system.
@(export, link_name = "diri_bg_temp_prepare")
diri_bg_temp_prepare :: proc "c" () {
	d := &runtime.global_default_temp_allocator_data
	if d.arena.curr_block == nil do d.arena.backing_allocator = bg_page_allocator()
}
