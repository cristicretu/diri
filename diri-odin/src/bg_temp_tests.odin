package diri

import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:testing"
import "core:time"

@(test)
bg_temp_detach_moves_arena_and_release_frees_it :: proc(t: ^testing.T) {
	// A fresh thread state: nothing to detach.
	runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
	testing.expect(t, diri_bg_temp_detach() == nil)

	s := fmt.tprintf("%s-%d", "work", 42)
	big := make([]u8, 6 * 1024 * 1024, context.temp_allocator) // forces a second, larger block
	big[len(big) - 1] = 7
	testing.expect(t, temp_arena_capacity() >= 6 * 1024 * 1024)

	held := diri_bg_temp_detach()
	testing.expect(t, held != nil)
	testing.expect_value(t, temp_arena_capacity(), 0)
	// Data written before the detach stays readable until release (done procs rely on this).
	testing.expect_value(t, s, "work-42")
	testing.expect_value(t, big[len(big) - 1], 7)
	boxed := (^runtime.Default_Temp_Allocator)(held)
	testing.expect(t, boxed.arena.total_capacity >= 6 * 1024 * 1024)

	// The thread keeps working with a new arena after a detach.
	s2 := fmt.tprintf("again-%d", 1)
	testing.expect_value(t, s2, "again-1")
	diri_bg_temp_release(held)
	diri_bg_temp_release(nil)
	free_all(context.temp_allocator)
}

@(private = "file") g_bg_temp_test_done: int
@(private = "file") g_bg_temp_test_cap: [8]uint

@(private = "file")
bg_temp_test_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	i := int(uintptr(p))
	_ = make([]u8, 3 * 1024 * 1024, context.temp_allocator)
	g_bg_temp_test_cap[i] = temp_arena_capacity()
	sync.atomic_add(&g_bg_temp_test_done, 1)
}

// Pooled GCD workers used to keep every block they ever took; after the trampoline detaches,
// a worker that ran a job starts its next job with an empty arena.
@(test)
bg_dispatch_leaves_workers_without_temp :: proc(t: ^testing.T) {
	sync.atomic_store(&g_bg_temp_test_done, 0)
	for round in 0 ..< 2 {
		for i in 0 ..< 4 do diri_os_dispatch_async_bg(bg_temp_test_work, nil, rawptr(uintptr(round * 4 + i)))
	}
	deadline := time.tick_now()
	for sync.atomic_load(&g_bg_temp_test_done) < 8 && time.duration_seconds(time.tick_since(deadline)) < 5 {
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, sync.atomic_load(&g_bg_temp_test_done), 8)
	// Each job saw exactly one fresh 4 MiB block, never a worker's leftovers from an earlier job.
	for c in g_bg_temp_test_cap do testing.expect(t, c > 0 && c <= uint(runtime.DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE) + 4096)
}
