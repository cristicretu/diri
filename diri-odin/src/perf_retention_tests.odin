package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

@(private = "file")
RICH :: "# Zanzibar launch plan 2027\n\nCall Marguerite at 555-0199 about **quarterly numbers**, `account_balance`, and [the contract](https://intranet.example.com/deals?id=42).\n" +
	"- [x] Reviewed merger\n- [ ] Pending\n1. First\n\n| Person | Salary |\n|---|---:|\n| Marguerite | 91,000 |\n\n" +
	"```swift\nlet password = \"hunter2hunter2\" // Marguerite\n\tif secretToken { return }\n```\n" +
	"```marguerite-lang title=zanzibar\nplain\n```\n" +
	"~~~diff\ndiff --git a/zanzibar b/zanzibar\n--- a/zanzibar\n+++ b/zanzibar\n@@ -1 +1 @@\n-hunter\n+Marguerite\n~~~\n" +
	"$$\n\\frac{zanzibar}{\\alpha} \\hunter\n$$\n\n" +
	"```visual\n<card title=\"Marguerite\"><stat label=\"Salary\" value=\"91\"/></card>\n```\n" +
	"<details><summary>Marguerite</summary>\nzanzibar\n</details>\n\nSee [Image 1] and [File 12]. C:\\alpha\\zanzibar\n" +
	"Зарплата Маргариты, 給与は秘密です, 급여 비밀, راتب مارغريت, वेतन गुप्त, เงินเดือน, ℌℯℓℓℴ café déjà 👩‍💻 🇫🇷 👋🏽 ✅ — “fin”\n"

@(test)
test_standin_text_keeps_shape_only :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	was := RICH
	for _ in 0 ..< 200 {
		buf := transmute([]u8)strings.clone(RICH, context.temp_allocator)
		standin_text(buf)
		got := string(buf)
		testing.expect(t, utf8.valid_string(got) && utf8.rune_count_in_string(got) == utf8.rune_count_in_string(RICH), "as many characters")
		for i in 0 ..< len(RICH) {
			a, b := was[i], got[i]
			same: bool
			switch {
			case a >= 'a' && a <= 'z': same = b >= 'a' && b <= 'z'
			case a >= 'A' && a <= 'Z': same = b >= 'A' && b <= 'Z'
			case a >= '0' && a <= '9': same = b >= '0' && b <= '9'
			case a >= 0x80:            same = b >= 0x80
			case:                      same = a == b || (a == '.' && b == '-') // an address leads nowhere
			}
			if !same do testing.expectf(t, false, "byte %d: %c became %c", i, a, b)
		}
		low := strings.to_lower(got, context.temp_allocator)
		for w in ([?]string{"marguerite", "zanzibar", "hunter", "salary", "password", "secret", "intranet", "example", "account", "balance", "merger", "0199", "91,000", "\\alpha\\", "арплат", "маргарит", "秘密", "給与", "비밀", "مارغريت", "वेतन", "เงิน", "ℌℯ", "🇫🇷"}) {
			testing.expectf(t, !strings.contains(low, w), "%q is still there", w)
		}
		for w in ([?]string{"](https://", "- [x] ", "```swift\n", "~~~diff\ndiff --git ", "\\frac{", "{\\alpha}", "```visual\n<card title=\"", "<stat label=\"", "</card>", "<details><summary>", "</details>", "[Image 1]", "[File 12]", "👩‍💻", "✅ — “"}) {
			testing.expectf(t, strings.contains(got, w), "%q decides how it is drawn", w)
		}
		if testing.failed(t) do return
	}
	p := transmute([]u8)strings.clone("/Users/marguerite/zanzibar/holiday.png", context.temp_allocator)
	standin_text(p, .Path)
	testing.expect(t, strings.has_suffix(string(p), ".png") && !strings.contains(string(p), "marguerite"), "an image stays an image")
}

// The same words twice: what comes out says nothing about what went in.
@(test)
test_standin_text_is_random :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a := transmute([]u8)strings.repeat("Marguerite ", 200, context.temp_allocator)
	standin_text(a)
	words := strings.split(string(a), " ", context.temp_allocator)
	variety := make(map[string]bool, 16, context.temp_allocator)
	for w in words do if len(w) > 0 do variety[w] = true
	testing.expect(t, len(variety) > 20, "one word becomes many")
}

// Broken UTF-8, cut-off markup, lone marks: same length, no crash.
@(test)
test_standin_text_takes_anything :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	pieces := [?]string{"```", "~~~~", "\n", "$$", "\\[", "<", "</", "[Image ", "[File 9999999999]", "https://", "\xff", "\xe4\xb8", "é", "漢", "👩", "\u200d", "🇫", "\\", "abc", "X", "7", " ", "=", "visual", "\r\n", "़", "\u0301", "\x00"}
	x: u64 = 7
	for _ in 0 ..< 20_000 {
		sb := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< 12 {
			x = x * 6364136223846793005 + 1442695040888963407
			strings.write_string(&sb, pieces[(x >> 33) % len(pieces)])
		}
		buf := sb.buf[:]
		n := strings.count(string(buf), "\n")
		standin_text(buf)
		standin_text(buf, .Path)
		if strings.count(string(buf), "\n") != n { testing.expect(t, false, "same lines"); return }
	}
}

@(test)
test_perf_file_kinds :: proc(t: ^testing.T) {
	Case :: struct { name: string, kind: Perf_File_Kind }
	for c in ([?]Case{
		{"frames-2026-12-22.jsonl", .Log},
		{"frames-2026-13-22.jsonl", .Other},
		{"frames-2026-12-2x.jsonl", .Other},
		{"frames-2026-12-22.jsonl.bak", .Other},
		{"my-frames-2026-12-22.jsonl", .Other},
		{"frames-.jsonl", .Other},
		{"0123456789abcdef.json", .Snapshot_V1},
		{"0123456789abcdef.json.tmp.412.0", .Snapshot_V1},
		{"0123456789ABCDEF.json", .Other},
		{"0123456789abcdef.json.old", .Other},
		{"0123456789abcdef.txt", .Other},
		{"123.json", .Other},
		{"v2-0123456789abcdef.json", .Snapshot},
		{"v2-0123456789abcdef.json.tmp.9.1", .Unfinished},
		{"v2-notes.json", .Other},
		{".DS_Store", .Other},
		{"", .Other},
	}) {
		kind, _ := perf_file_kind(c.name)
		testing.expectf(t, kind == c.kind, "%q: %v", c.name, kind)
	}
}

@(test)
test_perf_prune_keeps_a_week_and_only_its_own :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp, mk_err := os.make_directory_temp("", "diri-perf-prune-*", context.temp_allocator)
	if !testing.expect(t, mk_err == nil) do return
	defer _ = os.remove_all(tmp)
	put :: proc(path: string, size := 3, age: time.Duration = 0) {
		_ = os.make_directory_all(path[:strings.last_index_byte(path, '/')])
		_ = os.write_entire_file(path, make([]u8, size, context.temp_allocator))
		at := time.time_add(time.now(), -age)
		_ = os.change_times(path, at, at)
	}
	there :: proc(path: string) -> bool {
		_, err := os.lstat(path, context.temp_allocator)
		return err == nil
	}
	p := fmt.tprintf("%s/perf", tmp)
	DAY :: 24 * time.Hour
	keep := [?]string{"frames-2027-01-03.jsonl", "frames-2026-12-28.jsonl", "notes.txt", "frames-2026-12-01.jsonl.bak", "snap/v2-00000000000000aa.json", "snap/v2-00000000000000ab.json.tmp.5.0", "snap/holiday.json", "snap/0123456789abcdef.json/kept"}
	gone := [?]string{"frames-2026-12-27.jsonl", "frames-2025-12-30.jsonl", "snap/00000000000000aa.json", "snap/00000000000000ab.json.tmp.5.0", "snap/v2-00000000000000ac.json", "snap/v2-00000000000000ad.json.tmp.5.0"}
	for k in keep do put(fmt.tprintf("%s/%s", p, k))
	for g, i in gone do put(fmt.tprintf("%s/%s", p, g), 3, i == 4 ? 8 * DAY : i == 5 ? 2 * time.Hour : 0)
	// Links by the recorder's names stay, and so does what they lead to.
	outside := fmt.tprintf("%s/outside/ffffffffffffffff.json", tmp)
	put(outside)
	linked := os.symlink(outside, fmt.tprintf("%s/snap/eeeeeeeeeeeeeeee.json", p)) == nil

	left := perf_prune(p, 20270103)
	testing.expect_value(t, left, 6) // the two of the newer kind
	for k in keep do testing.expectf(t, there(fmt.tprintf("%s/%s", p, k)), "%s stays", k)
	for g in gone do testing.expectf(t, !there(fmt.tprintf("%s/%s", p, g)), "%s goes", g)
	testing.expect(t, there(outside))
	if linked do testing.expect(t, there(fmt.tprintf("%s/snap/eeeeeeeeeeeeeeee.json", p)))

	// A folder that is a link leads out: nothing in it goes.
	q := fmt.tprintf("%s/perf2", tmp)
	_ = os.make_directory_all(q)
	if os.symlink(fmt.tprintf("%s/outside", tmp), fmt.tprintf("%s/snap", q)) == nil {
		_ = perf_prune(q, 20270103)
		testing.expect(t, there(outside), "never through a linked snap folder")
	}
	r := fmt.tprintf("%s/perf3", tmp)
	put(fmt.tprintf("%s/real/frames-2020-01-01.jsonl", tmp))
	if os.symlink(fmt.tprintf("%s/real", tmp), r) == nil {
		_ = perf_prune(r, 20270103)
		testing.expect(t, there(fmt.tprintf("%s/real/frames-2020-01-01.jsonl", tmp)), "nor through a linked perf folder")
	}
}

@(test)
test_perf_prune_size_limits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp, mk_err := os.make_directory_temp("", "diri-perf-size-*", context.temp_allocator)
	if !testing.expect(t, mk_err == nil) do return
	defer _ = os.remove_all(tmp)
	_ = os.make_directory_all(fmt.tprintf("%s/snap", tmp))
	big := make([]u8, 30 << 20, context.temp_allocator)
	for d in ([?]string{"30", "31"}) do _ = os.write_entire_file(fmt.tprintf("%s/frames-2026-12-%s.jsonl", tmp, d), big)
	for d in ([?]string{"01", "02"}) do _ = os.write_entire_file(fmt.tprintf("%s/frames-2027-01-%s.jsonl", tmp, d), big)
	for i in 0 ..< 10 {
		path := fmt.tprintf("%s/snap/v2-%016x.json", tmp, i)
		_ = os.write_entire_file(path, big[:1000])
		at := time.time_add(time.now(), -time.Duration(10 - i) * time.Hour)
		_ = os.change_times(path, at, at)
	}
	testing.expect_value(t, perf_prune(tmp, 20270102, 3500), 3000)
	testing.expect(t, !os.exists(fmt.tprintf("%s/frames-2026-12-30.jsonl", tmp)), "the oldest went first")
	testing.expect(t, os.exists(fmt.tprintf("%s/frames-2026-12-31.jsonl", tmp)) && os.exists(fmt.tprintf("%s/frames-2027-01-01.jsonl", tmp)) && os.exists(fmt.tprintf("%s/frames-2027-01-02.jsonl", tmp)))
	testing.expect(t, !os.exists(fmt.tprintf("%s/snap/v2-%016x.json", tmp, 6)) && os.exists(fmt.tprintf("%s/snap/v2-%016x.json", tmp, 7)), "the newest three stay")
}

@(test)
test_perf_detail_of_a_late_frame :: proc(t: ^testing.T) {
	f := Frame_Stats{budget_ms = 8.33, interval_ms = 16.7, missed = 1, cpu_ms = 1.5, continuous = 1}
	testing.expect_value(t, perf_detail(f), Perf_Detail.Count)
	f.missed = 3
	testing.expect_value(t, perf_detail(f), Perf_Detail.Brief)
	f.missed, f.cpu_ms = 1, 5
	testing.expect_value(t, perf_detail(f), Perf_Detail.Full)
	f.drawable_wait_ms = 4 // it waited: that is not work
	testing.expect_value(t, perf_detail(f), Perf_Detail.Count)
	f.gpu_ms = 9
	testing.expect_value(t, perf_detail(f), Perf_Detail.Full)
	testing.expect_value(t, perf_detail({budget_ms = 8.33, cpu_ms = 12}), Perf_Detail.Full)
}

// A light frame is a number in the summary, a hitch a short line, a heavy frame all of it.
@(test)
test_perf_log_counts_light_frames :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	tmp, mk_err := os.make_directory_temp("", "diri-perf-light-*", context.temp_allocator)
	if !testing.expect(t, mk_err == nil) do return
	prev_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp)
	defer {
		perf_io_flush(close_fd = true)
		g_test_data_dir = prev_dir
		_ = os.remove_all(tmp)
	}
	perf_init(false)
	f := Perf_Frame{view = .Home}
	f.native = {t_start_ms = 1000, interval_ms = 16.7, budget_ms = 8.33, cpu_ms = 1.5, missed = 1, continuous = 1, trigger = 1}
	perf_evaluate(&f)
	f.overlay, f.native.trigger = true, 2
	perf_evaluate(&f)
	f.native.missed = 4
	perf_evaluate(&f)
	f.native.cpu_ms, f.native.t_start_ms = 20, 12_000
	perf_evaluate(&f) // and 11 s on, the summary
	perf_io_flush(close_fd = true)
	data, _ := os.read_entire_file(perf_log_path(), context.temp_allocator)
	if keep := os.get_env("DIRI_PERF_LOG_OUT", context.temp_allocator); len(keep) > 0 do _ = os.write_entire_file(keep, data)
	lines := strings.split_lines(strings.trim_space(string(data)), context.temp_allocator)
	if !testing.expect_value(t, len(lines), 3) do return
	recs: [3]json.Object
	for l, i in lines {
		v, err := json.parse(transmute([]u8)l, allocator = context.temp_allocator)
		if !testing.expectf(t, err == .None, "not JSON: %s", l) do return
		recs[i] = v.(json.Object)
	}
	testing.expect(t, !("prev" in recs[0]) && "prev" in recs[1], "only a heavy frame says what led up to it")
	testing.expect_value(t, json_obj_int(recs[2], "drops"), 4)
	testing.expect_value(t, json_obj_int(recs[2], "light"), 2)
	views := recs[2]["light_views"].(json.Object)
	testing.expect(t, json_obj_int(views, "home") == 1 && json_obj_int(views, "home +overlay") == 1)
	triggers := recs[2]["light_triggers"].(json.Object)
	testing.expect(t, json_obj_int(triggers, "anim") == 1 && json_obj_int(triggers, "input") == 1)
}

// Nothing is written through a link: nothing would ever be removed there.
@(test)
test_perf_recorder_writes_through_no_link :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	tmp, mk_err := os.make_directory_temp("", "diri-perf-link-*", context.temp_allocator)
	if !testing.expect(t, mk_err == nil) do return
	prev_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp)
	defer {
		perf_io_flush(close_fd = true)
		g_test_data_dir = prev_dir
		_ = os.remove_all(tmp)
	}
	out := fmt.tprintf("%s/out", tmp)
	_ = os.make_directory_all(out)
	_ = os.make_directory_all(g_test_data_dir)
	if os.symlink(out, fmt.tprintf("%s/perf", g_test_data_dir)) != nil do return // Windows without the right to
	perf_init(false)
	perf_write_line("{}\n", 20261216)
	perf_io_flush(close_fd = true)
	files, _ := os.read_all_directory_by_path(out, context.temp_allocator)
	testing.expect_value(t, len(files), 0)
}

// With DIRI_STANDIN_IN=state.json and DIRI_STANDIN_OUT=out.json: the snapshot of its chat "t-chat",
// to replay next to the original.
@(test)
test_perf_standin_of_a_state_file :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	src := os.get_env("DIRI_STANDIN_IN", context.temp_allocator)
	dst := os.get_env("DIRI_STANDIN_OUT", context.temp_allocator)
	if len(src) == 0 || len(dst) == 0 do return
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	st: Store_State
	if !testing.expect(t, store_state_load(src, &st)) do return
	c := perf_capture(&st, store_find_thread(&st, PERF_SNAP_CHAT_ID))
	defer perf_capture_free(c)
	testing.expect(t, os.write_entire_file(dst, perf_capture_json(c)) == nil)
}
