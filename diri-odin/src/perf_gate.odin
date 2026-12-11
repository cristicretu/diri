package diri

import "core:os"
import "core:slice"
import "core:testing"

// Wall-clock budgets in tests. The suite runs 14 tests at once on a machine that is also
// building, so one sample can wait a whole scheduler slice behind other threads: a worst-case
// or mean budget fails about one run in four without any regression. Gates that always run
// check the median of many samples, which a few preempted samples cannot move. Worst-case
// budgets run only with DIRI_PERF_TESTS=1, on a quiet machine.

perf_tests_strict :: proc() -> bool {
	v, _ := os.lookup_env("DIRI_PERF_TESTS", context.temp_allocator)
	return v == "1"
}

// Median of the samples (sorts a temp copy). 0 for none.
perf_median :: proc(samples: []f64) -> f64 {
	if len(samples) == 0 do return 0
	s := slice.clone(samples, context.temp_allocator)
	slice.sort(s)
	n := len(s)
	return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
}


@(test)
test_perf_median :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, perf_median(nil), 0)
	testing.expect_value(t, perf_median({5}), 5)
	testing.expect_value(t, perf_median({9, 1, 5}), 5)
	testing.expect_value(t, perf_median({4, 1, 3, 2}), 2.5)
	// One preempted sample does not move it.
	testing.expect_value(t, perf_median({1, 1, 1, 1, 9000}), 1)
}
