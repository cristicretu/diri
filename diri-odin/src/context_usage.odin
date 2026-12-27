package diri

// What fills a Claude chat's context, and when Claude compacts it.
//
// Every number here is Claude Code's own: its answer to the `get_context_usage` control request, what
// /context prints. Verified on 2.1.353:
//   - `detail: "summary"` is answered from what the CLI already counted, in about 10 ms and without a
//     request; the full form sends some 30 token counts to the API for figures within 2%.
//   - It answers in the middle of a turn, and after a `result` even when its stdin closes right behind
//     the question. So it is asked as each reply ends, and no process is ever started for it.
//   - `maxTokens` is the auto-compact window. `result.modelUsage[*].contextWindow` stays the model's
//     whole window, so once a breakdown is known the meter goes by the breakdown.
//   - `--autocompact N` sets that window (at least 100k; less is an error and the CLI exits). Claude
//     compacts a buffer short of it: 200000 → at 167000.
//   - A process keeps the window it was started with, whatever apply_flag_settings says.

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"

// ── The threshold ────────────────────────────────────────────────────────────

AUTO_COMPACT_MIN :: i64(100_000)
AUTO_COMPACT_MAX :: i64(1_000_000)
@(rodata) AUTO_COMPACT_CHOICES := [5]i64{0, 100_000, 150_000, 200_000, 300_000} // 0 = Auto, Claude's own

// Anything Claude would refuse is Auto: a bad value must not stop a chat from starting.
auto_compact_clean :: proc(tokens: i64) -> i64 {
	return tokens < AUTO_COMPACT_MIN ? 0 : min(tokens, AUTO_COMPACT_MAX)
}

// Claude argv. Nothing for Auto, so a window set in Claude itself still counts, and nothing when the
// person's own launch arguments already say.
auto_compact_append_args :: proc(argv: ^[dynamic]cstring, tokens: i64, extra_args: []string, allocator := context.temp_allocator) {
	n := auto_compact_clean(tokens)
	if n == 0 do return
	for a in extra_args do if a == "--autocompact" || strings.has_prefix(a, "--autocompact=") do return
	append(argv, cstring("--autocompact"))
	append(argv, strings.clone_to_cstring(fmt.tprintf("%d", n), allocator))
}

// ── The breakdown ────────────────────────────────────────────────────────────

Ctx_Kind :: enum u8 {
	Used,     // in the context now
	Buffer,   // kept free for compacting
	Free,
	Deferred, // tools Claude can load when it needs them; not in the context
}

@(rodata) CTX_KIND_WIRE := [Ctx_Kind]string{.Used = "used", .Buffer = "buffer", .Free = "free", .Deferred = "deferred"}

Ctx_Part :: struct {
	kind:   Ctx_Kind,
	id:     string, // Claude's: "messages", "mcp_tools", …
	name:   string, // its name for it, shown for an id this build doesn't know
	tokens: i64,
	count:  int,    // how many tools, 0 = not told
}

CTX_PARTS_MAX :: 16

Ctx_Breakdown :: struct {
	used:   i64,
	window: i64,
	asked:  i64, // the threshold its process was started with, 0 = Auto
	parts:  [CTX_PARTS_MAX]Ctx_Part,
	n:      int,
}

// Reads the `response` object of a successful answer. Strings are views into it.
ctx_breakdown_from_response :: proc(r: json.Object, asked: i64) -> (b: Ctx_Breakdown, ok: bool) {
	cats := r["categories"].(json.Array) or_return
	b.used = json_obj_i64(r, "totalTokens", -1)
	b.window = json_obj_i64(r, "maxTokens", 0)
	if b.used < 0 || b.window <= 0 do return
	b.asked = asked
	waiting := 0
	if tools, has := r["mcpTools"].(json.Array); has do for v in tools {
		if o, is_o := v.(json.Object); is_o && !json_obj_bool(o, "isLoaded", true) do waiting += 1
	}
	for v in cats {
		c := v.(json.Object) or_continue
		p := Ctx_Part{id = json_obj_str(c, "id", ""), name = json_obj_str(c, "name", ""), tokens = json_obj_i64(c, "tokens", 0)}
		if p.tokens <= 0 || len(p.id) == 0 || b.n >= CTX_PARTS_MAX do continue
		known := false
		for w, k in CTX_KIND_WIRE do if w == json_obj_str(c, "kind", "") do p.kind, known = k, true
		if !known do continue
		if p.id == "mcp_tools_deferred" do p.count = waiting
		b.parts[b.n] = p
		b.n += 1
	}
	return b, b.n > 0
}

// As the chat keeps it and the apps get it: a line of totals, then a line per part, tab separated.
// Later builds may add fields to the end of a line, and lines of a kind this one skips.
ctx_breakdown_write :: proc(b: ^Ctx_Breakdown, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, "total\t%d\t%d\t%d", b.used, b.window, b.asked)
	field :: proc(sb: ^strings.Builder, s: string) {
		for r in clip_utf8(s, 48) do strings.write_rune(sb, r < ' ' ? ' ' : r)
	}
	for &p in b.parts[:b.n] {
		fmt.sbprintf(&sb, "\n%s\t", CTX_KIND_WIRE[p.kind])
		field(&sb, p.id)
		fmt.sbprintf(&sb, "\t%d\t%d\t", p.tokens, p.count)
		field(&sb, p.name)
	}
	return strings.to_string(sb)
}

// Strings are views into `text`.
ctx_breakdown_read :: proc(text: string) -> (b: Ctx_Breakdown, ok: bool) {
	rest := text
	num :: proc(it: ^string) -> i64 {
		s, _ := strings.split_iterator(it, "\t")
		n, _ := strconv.parse_i64(s, 10)
		return max(0, n)
	}
	for line in strings.split_iterator(&rest, "\n") {
		it := line
		head := strings.split_iterator(&it, "\t") or_continue
		if head == "total" {
			b.used, b.window, b.asked = num(&it), num(&it), num(&it)
			continue
		}
		for w, k in CTX_KIND_WIRE do if w == head && b.n < CTX_PARTS_MAX {
			p := Ctx_Part{kind = k}
			p.id, _ = strings.split_iterator(&it, "\t")
			p.tokens = num(&it)
			p.count = int(num(&it))
			p.name, _ = strings.split_iterator(&it, "\t")
			if p.tokens <= 0 do break
			b.parts[b.n] = p
			b.n += 1
			break
		}
	}
	return b, b.window > 0 && b.n > 0
}

// ── Daemon ───────────────────────────────────────────────────────────────────

@(private = "file")
ctx_parts_set :: proc(th: ^Store_Thread, parts: string) {
	delete(th.ctx_parts)
	th.ctx_parts = len(parts) > 0 ? strings.clone(parts) : ""
}

// Another model, or an answer that isn't one: what was known no longer holds.
ctx_parts_drop :: proc(d: ^Daemon, th: ^Store_Thread) {
	if len(th.ctx_parts) == 0 do return
	ctx_parts_set(th, "")
	daemon_broadcast_context(d, th, true)
}

// The answer to live_claude_ask_context. `r` is the control response.
ctx_daemon_reply :: proc(d: ^Daemon, job: ^Daemon_Job, r: json.Object) {
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	body, _ := r["response"].(json.Object)
	b, ok := ctx_breakdown_from_response(body, job.live.auto_compact)
	if json_obj_str(r, "subtype", "") != "success" || !ok {
		ctx_parts_drop(d, th) // a Claude Code from before the request
		return
	}
	th.ctx_used_tokens, th.ctx_window_tokens = b.used, b.window
	thread_record_provider_ctx(th, .Claude, b.used, b.window)
	ctx_parts_set(th, ctx_breakdown_write(&b))
	daemon_broadcast_context(d, th, true)
	daemon_save_soon(d)
}

// {"op":"context_ask","thread_id"}: the app shows the breakdown while Claude is working. Between
// replies nothing changes, so there is nothing to ask and nobody to ask it of.
ctx_daemon_handle_ask :: proc(d: ^Daemon, obj: json.Object) {
	ji := daemon_find_job(d, json_obj_str(obj, "thread_id", ""))
	if ji >= 0 do _ = live_claude_ask_context(&d.jobs[ji])
}

// ── App ──────────────────────────────────────────────────────────────────────

daemon_client_ask_context :: proc(c: ^Daemon_Client, thread_id: string) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"context_ask","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

// {"ev":"context"}: `parts` comes only when it changed.
ctx_client_apply :: proc(th: ^Store_Thread, obj: json.Object) {
	th.ctx_used_tokens = json_obj_i64(obj, "used", 0)
	th.ctx_window_tokens = json_obj_i64(obj, "window", 0)
	if _, has := obj["parts"]; has do ctx_parts_set(th, json_obj_str(obj, "parts", ""))
}

// The choice, for every Claude chat. Kept with Claude's other launch defaults (agent_defaults.odin).
auto_compact_choose :: proc(app: ^App_State, tokens: i64) {
	agent_defaults_set_auto_compact(.Claude, tokens)
	if !daemon_client_connected(&app.client) do return
	_ = daemon_client_write_line(&app.client, fmt.tprintf(`{{"op":"agent_defaults_set","agent":"claude","auto_compact":%d}}`, agent_defaults_auto_compact(.Claude)))
}
