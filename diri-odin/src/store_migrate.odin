package diri

// One version to the next, for the files in store_file.odin.
//
// Each step is the last word on two shapes that shipped, so it is never edited: it spells out the
// limits and names of its time itself and shares nothing with today's readers. The next change of a
// shape adds a step below the last one, and the day nobody has version 1 any more its step goes.
// `check` is what the new shape promises, and reads the step's own output after a trip through JSON.
//
// Version 1 to 2 of layout.json, ui-state.json and diri1_rows.json are one change. Before terminals
// had their own ids (2.0.0-beta.3) rows were numbered as they came up at launch: "term-3" from the
// saved layout and the daemon, "hist-2" from the history, "d1-7" from Diri 1.0. What was settled or
// snoozed was filed under those numbers.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

Store_Step :: struct {
	up:    proc(root: ^json.Object, dir: string, al: runtime.Allocator) -> bool,
	check: proc(root: json.Object) -> bool,
}

// The step that takes `kind` from version `from` to the one after.
store_step :: proc(kind: Store_Kind, from: int) -> Store_Step {
	#partial switch kind {
	case .Layout:      if from == 1 do return {layout_1_to_2, layout_2_ok}
	case .Ui_State:    if from == 1 do return {ui_state_1_to_2, ui_state_2_ok}
	case .Diri1_Rows:  if from == 1 do return {diri1_rows_1_to_2, diri1_rows_2_ok}
	case .Model_Cache: if from == 1 do return {model_cache_1_to_2, model_cache_2_ok}
	}
	return {}
}

@(private = "file")
put :: proc(o: ^json.Object, key: string, v: json.Value, al: runtime.Allocator) {
	if key in o^ do o[key] = v
	else do o[strings.clone(key, al)] = v
}

// n of "<prefix><n>"; 0 for any other id.
@(private = "file")
old_number :: proc(id, prefix: string) -> int {
	if !strings.has_prefix(id, prefix) do return 0
	n, ok := strconv.parse_int(id[len(prefix):], 10)
	return ok && n > 0 ? n : 0
}

@(private = "file")
is_old_row :: proc(id: string) -> bool {
	for p in ([3]string{"term-", "hist-", "d1-"}) do if strings.has_prefix(id, p) do return true
	return false
}

// ── layout.json ──────────────────────────────────────────────────────────────

// A terminal that was never started had no id in the file. It gets one made from what is there, so
// the step for ui-state.json, which reads this file too, arrives at the same.
@(private = "file")
layout_1_to_2 :: proc(root: ^json.Object, dir: string, al: runtime.Allocator) -> bool {
	give :: proc(v: json.Value, n: ^int, al: runtime.Allocator) -> json.Value {
		o, ok := v.(json.Object)
		if !ok || json_obj_str(o, "k") != "term" do return v
		n^ += 1
		if len(json_obj_str(o, "dt")) > 0 || len(json_obj_str(o, "row")) > 0 do return v
		was := fmt.tprintf("%d|%s|%s|%s|%d", n^, json_obj_str(o, "agent"), json_obj_str(o, "cwd"), json_obj_str(o, "title"), json_obj_i64(o, "ts"))
		put(&o, "row", json.String(fmt.aprintf("dt%016x", hash.fnv64a(transmute([]u8)was), allocator = al)), al)
		return o
	}
	n := 0
	splits, _ := root["splits"].(json.Array)
	for sv in splits {
		so, _ := sv.(json.Object)
		panes, _ := so["panes"].(json.Array)
		for &p in panes do p = give(p, &n, al)
	}
	if ao, ok := root["active"].(json.Object); ok {
		if p, has := ao["pane"]; has do ao["pane"] = give(p, &n, al)
	}
	return true
}

@(private = "file")
layout_2_ok :: proc(root: json.Object) -> bool {
	ok :: proc(v: json.Value) -> bool {
		o, is_o := v.(json.Object)
		return !is_o || json_obj_str(o, "k") != "term" || len(json_obj_str(o, "dt")) > 0 || len(json_obj_str(o, "row")) > 0
	}
	splits, _ := root["splits"].(json.Array)
	for sv in splits {
		so, _ := sv.(json.Object)
		panes, _ := so["panes"].(json.Array)
		for p in panes do if !ok(p) do return false
	}
	ao, _ := root["active"].(json.Object)
	return ok(ao["pane"])
}

// ── ui-state.json ────────────────────────────────────────────────────────────

// "term-<n>" goes to the row that had the number. "d1-<n>" was counted on from there, over the
// sessions 1.0 lists, and that list is read in the background after launch: they go to "imported",
// by their place in it (ui_imported_take, diri1_earlier.odin). "hist-<n>" rows weren't kept.
@(private = "file")
ui_state_1_to_2 :: proc(root: ^json.Object, dir: string, al: runtime.Allocator) -> bool {
	threads, has := root["threads"].(json.Object)
	if !has do return true
	old := false
	for id in threads do if is_old_row(id) do old = true
	if !old do return true

	rows := old_terminal_rows(dir)
	now := make(json.Object, len(threads), al)
	imported := make(json.Object, 8, al)
	for id, e in threads {
		if !is_old_row(id) {
			put(&now, id, e, al)
		} else if n := old_number(id, "term-"); n > 0 && n <= len(rows) {
			if to := rows[n - 1]; len(to) > 0 && !(to in threads) do put(&now, to, e, al)
		} else if n := old_number(id, "d1-"); n > len(rows) {
			put(&imported, fmt.tprint(n - len(rows)), e, al)
		}
	}
	put(root, "threads", now, al)
	if len(imported) > 0 {
		put(root, "imported", imported, al)
		if fi, err := os.stat(fmt.tprintf("%s/ui-state.json", dir), context.temp_allocator); err == nil {
			put(root, "imported_at", json.Float(time.to_unix_seconds(fi.modification_time)), al)
		}
	}
	return true
}

@(private = "file")
ui_state_2_ok :: proc(root: json.Object) -> bool {
	for key in ([2]string{"threads", "imported"}) {
		v, has := root[key]
		if !has do continue
		o := v.(json.Object) or_return
		for id in o {
			if key == "threads" && is_old_row(id) do return false
			if key == "imported" && old_number(id, "") == 0 do return false
		}
	}
	return true
}

// The terminals in the order the builds of version 1 numbered them, by the id each row has now: the
// split tabs' panes, the one on screen, then the daemon's others. "" = a row without a lasting id.
@(private = "file")
old_terminal_rows :: proc(dir: string) -> []string {
	if len(dir) == 0 do return nil
	SPLITS, PANES :: 32, 6
	Rows :: struct {
		ids:  [dynamic]string,
		seen: map[string]bool,
	}
	r := Rows{make([dynamic]string, context.temp_allocator), make(map[string]bool, context.temp_allocator)}
	add :: proc(r: ^Rows, dt, row: string) {
		id := len(dt) > 0 ? dt : row
		if strings.has_prefix(id, "d1") || (len(id) > 0 && id in r.seen) do return // already had its row
		r.seen[id] = true
		append(&r.ids, len(id) == 18 && strings.has_prefix(id, "dt") ? id : "")
	}
	pane :: proc(r: ^Rows, v: json.Value) {
		o, _ := v.(json.Object)
		if json_obj_str(o, "k") == "term" do add(r, json_obj_str(o, "dt"), json_obj_str(o, "row"))
	}
	layout, _ := store_read(.Layout, fmt.tprintf("%s/layout.json", dir))
	splits, _ := layout["splits"].(json.Array)
	n := 0
	for sv in splits {
		so, _ := sv.(json.Object)
		panes, _ := so["panes"].(json.Array)
		if len(panes) < 2 || len(panes) > PANES do continue
		if n >= SPLITS do break
		n += 1
		for p in panes do pane(&r, p)
	}
	ao, _ := layout["active"].(json.Object)
	pane(&r, ao["pane"])

	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/terms/index.json", dir), context.temp_allocator)
	if err != nil do return r.ids[:]
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return r.ids[:]
	index, _ := v.(json.Object)
	terms, _ := index["terms"].(json.Array)
	for tv in terms {
		o, _ := tv.(json.Object)
		if id := json_obj_str(o, "id"); len(id) > 0 && !json_obj_bool(o, "closed") do add(&r, id, "")
	}
	return r.ids[:]
}

// ── diri1_rows.json ──────────────────────────────────────────────────────────

// "row" says which row already shows the conversation. A number is another row by now.
@(private = "file")
diri1_rows_1_to_2 :: proc(root: ^json.Object, dir: string, al: runtime.Allocator) -> bool {
	rows, _ := root["rows"].(json.Array)
	for rv in rows {
		o, _ := rv.(json.Object)
		if is_old_row(json_obj_str(o, "row")) do o["row"] = json.String("")
	}
	return true
}

@(private = "file")
diri1_rows_2_ok :: proc(root: json.Object) -> bool {
	rows := root["rows"].(json.Array) or_return
	for rv in rows {
		o, _ := rv.(json.Object)
		if is_old_row(json_obj_str(o, "row")) do return false
	}
	return true
}

// ── model-cache.json ─────────────────────────────────────────────────────────

// Version 1 had no effort levels: its models stand in until the list is asked for again, at once.
@(private = "file")
model_cache_1_to_2 :: proc(root: ^json.Object, dir: string, al: runtime.Allocator) -> bool {
	put(root, "fetched_at", json.Float(0), al)
	return true
}

@(private = "file")
model_cache_2_ok :: proc(root: json.Object) -> bool {
	_, ok := root["providers"].(json.Object)
	return ok && json_obj_i64(root, "fetched_at", -1) == 0
}
