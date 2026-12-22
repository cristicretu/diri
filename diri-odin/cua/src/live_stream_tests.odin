package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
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
	root := fmt.tprintf("%s/diri-cua-live-ring-%d", cua_tmp_dir(), os.get_pid())
	_ = os.remove_all(root)
	defer os.remove_all(root)

	p1, ok1 := cua_live_write_jpeg(root, 1, transmute([]u8)string("JPG1"), context.temp_allocator)
	testing.expect(t, ok1 && os.exists(p1))
	p33, ok33 := cua_live_write_jpeg(root, 33, transmute([]u8)string("JPG33"), context.temp_allocator)
	testing.expect(t, ok33 && os.exists(p33))
	testing.expect(t, !os.exists(p1), "step 1 should be pruned once step 33 arrives")
}

@(test)
test_live_header_names_what_is_on_screen :: proc(t: ^testing.T) {
	Case :: struct {surface, payload, title, url: string}
	for c in ([?]Case{
		{"tab:A", "[tab:A] Docs | https://a.dev/x | profile: Work\n@1 link", "Docs", "https://a.dev/x"},
		{"tab:A", "[tab:A] changed | Docs | https://a.dev/x\n+ @2", "Docs", "https://a.dev/x"},
		{"win:12", "[win:12] Delete chat? | Codex | seq=4 nodes=80\n", "Delete chat?", ""},
		{"r:forge:tab:1", "[tab:1] PulseOps | http://127.0.0.1:3000", "PulseOps", "http://127.0.0.1:3000"},
		{"win:12", "[win:12] no changes | seq=4 nodes=80", "", ""},
		{"win:12", "[win:12] screenshot 1280x800 jpeg | Codex", "", ""},
		{"win:12", `[skill_detected: repeated 3-step workflow — call cua_skills(action:"run", args_list:[...]) for zero-LLM replay]`, "", ""},
	}) {
		title, url := cua_live_parse_header(c.surface, c.payload)
		testing.expect_value(t, title, c.title)
		testing.expect_value(t, url, c.url)
	}
}
