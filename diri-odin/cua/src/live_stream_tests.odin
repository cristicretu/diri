package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
test_cua_live_describe_step_plain_human_copy :: proc(t: ^testing.T) {
	v1, _ := json.parse(transmute([]u8)string(`{"url":"https://localhost:3000/dashboard"}`), allocator = context.temp_allocator)
	d1 := cua_live_describe_step("cua_open", v1.(json.Object), context.temp_allocator)
	testing.expect_value(t, d1, "Opened localhost:3000/dashboard")

	v2, _ := json.parse(transmute([]u8)string(`{"actions":[{"op":"fill","name":"Title","text":"Fix"},{"op":"click","name":"Create Issue"},{"op":"click","name":"Done"}]}`), allocator = context.temp_allocator)
	d2 := cua_live_describe_step("cua_act", v2.(json.Object), context.temp_allocator)
	testing.expect_value(t, d2, `Filled "Title" · Clicked "Create Issue" (+1)`)

	v3, _ := json.parse(transmute([]u8)string(`{"action":"run","skill":"create_issue","args_list":[{},{},{}]}`), allocator = context.temp_allocator)
	d3 := cua_live_describe_step("cua_skills", v3.(json.Object), context.temp_allocator)
	testing.expect_value(t, d3, "Replayed create_issue (3x)")
}

@(test)
test_cua_live_wire_and_ring_pruning :: proc(t: ^testing.T) {
	wire := cua_live_wire_line("thr-1", "tab:ABC", "forge", "http://127.0.0.1:3000", "PulseOps", `Clicked "Save"`, "/tmp/step-0001.jpg", 1, 1700000000000, false, context.temp_allocator)
	testing.expect(t, strings.has_suffix(wire, "\n"))
	v, err := json.parse(transmute([]u8)strings.trim_space(wire), allocator = context.temp_allocator)
	testing.expect(t, err == .None, "wire JSON must parse")
	obj := v.(json.Object)
	testing.expect_value(t, jstr(obj, "op"), "cua_live")
	testing.expect_value(t, jstr(obj, "thread_id"), "thr-1")
	testing.expect_value(t, jstr(obj, "host"), "forge")
	testing.expect_value(t, jint(obj, "step"), 1)

	// Verify 32-frame ring pruning cleans up step 1 when step 33 lands.
	root := fmt.tprintf("/tmp/diri-cua-live-ring-%d", i32(posix.getpid()))
	_ = os.remove_all(root)
	defer os.remove_all(root)

	p1, ok1 := cua_live_write_jpeg(root, 1, transmute([]u8)string("JPG1"), context.temp_allocator)
	testing.expect(t, ok1 && os.exists(p1))
	p33, ok33 := cua_live_write_jpeg(root, 33, transmute([]u8)string("JPG33"), context.temp_allocator)
	testing.expect(t, ok33 && os.exists(p33))
	testing.expect(t, !os.exists(p1), "step 1 should be pruned once step 33 arrives")
}
