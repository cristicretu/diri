package diri

// `diri-odin --cua-report [--since 1d] [--thread ID] [--json]`
//
// Reads the local computer-use trace (cua_trace.odin, cua/src/trace.odin) and prints where the
// time went: per tool and backend, model think time against tool time, the slowest steps,
// failures, the size of what the model reads, and a one-line verdict. Plain text for a
// terminal; --json for analysis. Nothing is sent anywhere.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

CUA_PHASES :: [?]string{"queue", "launch", "nm", "script", "load", "shot", "ask", "ax", "browser", "wait", "input", "click", "other"}

cua_phase_label :: proc(p: string) -> string {
	switch p {
	case "queue":   return "queued"
	case "launch":  return "browser launch"
	case "nm":      return "extension round trip"
	case "script":  return "page script"
	case "load":    return "waiting for load"
	case "shot":    return "screenshot"
	case "ask":     return "waiting on the person"
	case "ax":      return "accessibility"
	case "browser": return "browser work"
	case "wait":    return "waits the agent asked for"
	case "input":   return "browser mouse and keys"
	case "click":   return "checking what a click did"
	case "other":   return "diri-cua"
	}
	return p
}

Cua_Rep_Call :: struct {
	ts:        i64,
	thread:    string,
	tool:      string,
	backend:   string,
	app:       string,
	delivery:  string,
	focus:     string,
	verified:  bool,
	ms:        f64,
	ph:        [len(CUA_PHASES)]f64,
	resp_b:    int,
	tok:       int,
	ok:        bool,
	err:       string,
	retries:   int,
	step:      int,
	ovh_us:    f64,
	turn:      int, // index into turns, -1 when no turn line covers it
	turn_step: int,
}

Cua_Rep_Turn :: struct {
	ts, start: i64,
	thread:    string,
	provider:  string,
	model:     string,
	effort:    string,
	turn:      int,
	turn_ms:   f64,
	startup:   f64,
	model_ms:  f64,
	tool_ms:   f64,
	cua_ms:    f64,
	cua_calls: int,
}

Cua_Rep_Tool_Row :: struct {
	tool:    string `json:"tool"`,
	backend: string `json:"backend"`,
	calls:   int    `json:"calls"`,
	p50_ms:  f64    `json:"p50_ms"`,
	p90_ms:  f64    `json:"p90_ms"`,
	errors:  int    `json:"errors"`,
}

Cua_Rep_Size_Row :: struct {
	tool:      string `json:"tool"`,
	calls:     int    `json:"calls"`,
	p50_bytes: int    `json:"p50_bytes"`,
	p90_bytes: int    `json:"p90_bytes"`,
	p50_tokens: int   `json:"p50_tokens"`,
}

Cua_Rep_Slow :: struct {
	ms:        f64    `json:"ms"`,
	tool:      string `json:"tool"`,
	backend:   string `json:"backend"`,
	thread:    string `json:"thread"`,
	turn:      int    `json:"turn"`,
	step:      int    `json:"step"`,
	top_phase: string `json:"top_phase"`,
	top_ms:    f64    `json:"top_phase_ms"`,
	err:       string `json:"err"`,
}

Cua_Rep_Count :: struct {
	key:   string `json:"key"`,
	count: int    `json:"count"`,
}

Cua_Report :: struct {
	since:         string             `json:"since"`,
	calls:         int                `json:"calls"`,
	turns:         int                `json:"turns"`,
	threads:       int                `json:"threads"`,
	tools:         []Cua_Rep_Tool_Row `json:"tools"`,
	phase_ms:      map[string]f64     `json:"phase_ms"`,
	tool_ms:       f64                `json:"tool_ms"`,
	// Over turns that used computer use.
	turn_ms:       f64                `json:"turn_ms"`,
	model_ms:      f64                `json:"model_ms"`,
	cua_ms:        f64                `json:"cua_ms"`,
	other_tool_ms: f64                `json:"other_tool_ms"`,
	startup_ms:    f64                `json:"startup_ms"`,
	think_gap_ms:  f64                `json:"think_gap_p50_ms"`,
	effort:        string             `json:"effort"`,
	model:         string             `json:"model"`,
	slowest:       []Cua_Rep_Slow     `json:"slowest"`,
	failures:      []Cua_Rep_Count    `json:"failures"`,
	apps:          []Cua_Rep_Count    `json:"apps"`,
	deliveries:    []Cua_Rep_Count    `json:"deliveries"`,
	focus_steals:  int                `json:"focus_steals"`,
	verified:      int                `json:"verified_calls"`,
	sizes:         []Cua_Rep_Size_Row `json:"sizes"`,
	overhead_us:   f64                `json:"trace_overhead_us"`,
	verdict:       string             `json:"verdict"`,
}

// "1d", "12h", "30m", "2w", "all" -> milliseconds (0 = everything).
cua_report_parse_since :: proc(s: string) -> (ms: i64, ok: bool) {
	t := strings.trim_space(s)
	if t == "all" do return 0, true
	if len(t) < 2 do return 0, false
	n, nok := strconv.parse_i64(t[:len(t) - 1])
	if !nok || n <= 0 do return 0, false
	switch t[len(t) - 1] {
	case 'm': return n * 60_000, true
	case 'h': return n * 3_600_000, true
	case 'd': return n * 86_400_000, true
	case 'w': return n * 7 * 86_400_000, true
	}
	return 0, false
}

@(private = "file")
jf :: proc(o: json.Object, k: string) -> f64 {
	#partial switch v in o[k] {
	case json.Float:   return f64(v)
	case json.Integer: return f64(v)
	}
	return 0
}

// Parses trace lines (both kinds). Strings are cloned into `allocator`.
cua_report_parse :: proc(data: string, since_ms: i64, thread: string, calls: ^[dynamic]Cua_Rep_Call, turns: ^[dynamic]Cua_Rep_Turn, allocator := context.temp_allocator) {
	rest := data
	for line in strings.split_lines_iterator(&rest) {
		if len(line) < 2 || line[0] != '{' do continue
		v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if err != .None do continue
		o := v.(json.Object) or_continue
		ts := i64(jf(o, "ts"))
		if since_ms > 0 && ts < since_ms do continue
		th := json_obj_str(o, "thread", "")
		if len(thread) > 0 && th != thread do continue
		switch json_obj_str(o, "k", "") {
		case "call":
			c := Cua_Rep_Call{
				ts       = ts,
				thread   = strings.clone(th, allocator),
				tool     = strings.clone(json_obj_str(o, "tool", "unknown"), allocator),
				backend  = strings.clone(json_obj_str(o, "backend", "none"), allocator),
				app      = strings.clone(json_obj_str(o, "app", ""), allocator),
				delivery = strings.clone(json_obj_str(o, "delivery", ""), allocator),
				focus    = strings.clone(json_obj_str(o, "focus", ""), allocator),
				verified = json_obj_bool(o, "verified", false),
				ms       = jf(o, "ms"),
				resp_b   = int(jf(o, "resp_b")),
				tok      = int(jf(o, "tok")),
				ok       = json_obj_bool(o, "ok", true),
				err      = strings.clone(json_obj_str(o, "err", ""), allocator),
				retries  = int(jf(o, "retries")),
				step     = int(jf(o, "step")),
				ovh_us   = jf(o, "ovh_us"),
				turn     = -1,
			}
			if ph, pok := o["ph"].(json.Object); pok {
				for name, i in CUA_PHASES do c.ph[i] = jf(ph, name)
			}
			append(calls, c)
		case "turn":
			append(turns, Cua_Rep_Turn{
				ts        = ts,
				start     = i64(jf(o, "start")),
				thread    = strings.clone(th, allocator),
				provider  = strings.clone(json_obj_str(o, "provider", ""), allocator),
				model     = strings.clone(json_obj_str(o, "model", ""), allocator),
				effort    = strings.clone(json_obj_str(o, "effort", "default"), allocator),
				turn      = int(jf(o, "turn")),
				turn_ms   = jf(o, "turn_ms"),
				startup   = jf(o, "startup_ms"),
				model_ms  = jf(o, "model_ms"),
				tool_ms   = jf(o, "tool_ms"),
				cua_ms    = jf(o, "cua_ms"),
				cua_calls = int(jf(o, "cua_calls")),
			})
		}
	}
}

// Nearest-rank percentile of a sorted slice.
cua_pct :: proc(sorted: []f64, p: f64) -> f64 {
	if len(sorted) == 0 do return 0
	idx := int(f64(len(sorted)) * p + 0.999999) - 1
	return sorted[clamp(idx, 0, len(sorted) - 1)]
}

cua_report_compute :: proc(calls: []Cua_Rep_Call, turns: []Cua_Rep_Turn, since: string, allocator := context.temp_allocator) -> Cua_Report {
	context.allocator = allocator
	rep := Cua_Report{since = since, calls = len(calls)}
	rep.phase_ms = make(map[string]f64)

	// Calls belong to the turn of their thread whose time span covers them.
	slice.sort_by(calls, proc(a, b: Cua_Rep_Call) -> bool { return a.ts < b.ts })
	per_turn := make([]int, len(turns))
	for &c in calls {
		for t, ti in turns {
			if t.thread == c.thread && c.ts >= t.start && c.ts <= t.ts + 50 {
				c.turn = ti
				per_turn[ti] += 1
				c.turn_step = per_turn[ti]
				break
			}
		}
	}

	threads := make(map[string]bool)
	defer delete(threads)
	for c in calls do threads[c.thread] = true
	for t in turns do if t.cua_calls > 0 do threads[t.thread] = true
	rep.threads = len(threads)

	// Per tool and backend.
	Key :: struct { tool, backend: string }
	groups := make(map[Key][dynamic]f64)
	errs := make(map[Key]int)
	for c in calls {
		k := Key{c.tool, c.backend}
		if k not_in groups do groups[k] = make([dynamic]f64)
		append(&groups[k], c.ms)
		if !c.ok do errs[k] += 1
		rep.tool_ms += c.ms + c.ph[0]
		for name, i in CUA_PHASES do if c.ph[i] > 0 do rep.phase_ms[name] += c.ph[i]
	}
	rows := make([dynamic]Cua_Rep_Tool_Row)
	for k, ms in groups {
		slice.sort(ms[:])
		append(&rows, Cua_Rep_Tool_Row{tool = k.tool, backend = k.backend, calls = len(ms), p50_ms = cua_pct(ms[:], 0.5), p90_ms = cua_pct(ms[:], 0.9), errors = errs[k]})
	}
	slice.sort_by(rows[:], proc(a, b: Cua_Rep_Tool_Row) -> bool {
		if a.calls != b.calls do return a.calls > b.calls
		if a.tool != b.tool do return a.tool < b.tool
		return a.backend < b.backend
	})
	rep.tools = rows[:]

	// Model against tools, over turns that used computer use.
	effort_ms := make(map[string]f64)
	model_ms := make(map[string]f64)
	gaps := make([dynamic]f64)
	for t in turns {
		if t.cua_calls == 0 do continue
		rep.turns += 1
		rep.turn_ms += t.turn_ms
		rep.model_ms += t.model_ms
		rep.cua_ms += t.cua_ms
		rep.other_tool_ms += max(0, t.tool_ms - t.cua_ms)
		rep.startup_ms += t.startup
		effort_ms[t.effort] += t.turn_ms
		model_ms[t.model] += t.turn_ms
		if t.cua_calls > 0 do append(&gaps, t.model_ms / f64(t.cua_calls))
	}
	slice.sort(gaps[:])
	rep.think_gap_ms = cua_pct(gaps[:], 0.5)
	best := -1.0
	for k, v in effort_ms do if v > best { best = v; rep.effort = k }
	best = -1
	for k, v in model_ms do if v > best { best = v; rep.model = k }

	// Slowest steps.
	order := make([]int, len(calls))
	for i in 0 ..< len(calls) do order[i] = i
	Sort_Ctx :: struct { calls: []Cua_Rep_Call }
	sctx := Sort_Ctx{calls}
	context.user_ptr = &sctx
	slice.sort_by(order, proc(a, b: int) -> bool {
		cs := (^Sort_Ctx)(context.user_ptr).calls
		return cs[a].ms > cs[b].ms
	})
	slow := make([dynamic]Cua_Rep_Slow)
	for i in order[:min(5, len(order))] {
		c := calls[i]
		s := Cua_Rep_Slow{ms = c.ms, tool = c.tool, backend = c.backend, thread = c.thread, step = c.step, err = c.err}
		if c.turn >= 0 {
			s.turn = turns[c.turn].turn
			s.step = c.turn_step
		}
		for name, pi in CUA_PHASES {
			if name == "queue" do continue
			if c.ph[pi] > s.top_ms {
				s.top_ms = c.ph[pi]
				s.top_phase = name
			}
		}
		append(&slow, s)
	}
	rep.slowest = slow[:]

	// Failures, apps, delivery paths, and focus-steal audit.
	fails := make(map[string]int)
	apps_m := make(map[string]int)
	deliv_m := make(map[string]int)
	defer delete(fails)
	defer delete(apps_m)
	defer delete(deliv_m)
	for c in calls {
		if !c.ok do fails[len(c.err) > 0 ? c.err : "error"] += 1
		if len(c.app) > 0 do apps_m[c.app] += 1
		if len(c.delivery) > 0 do deliv_m[c.delivery] += 1
		if len(c.focus) > 0 do rep.focus_steals += 1
		if c.verified do rep.verified += 1
	}
	fl := make([dynamic]Cua_Rep_Count)
	for k, n in fails do append(&fl, Cua_Rep_Count{k, n})
	slice.sort_by(fl[:], proc(a, b: Cua_Rep_Count) -> bool { return a.count != b.count ? a.count > b.count : a.key < b.key })
	rep.failures = fl[:]

	al := make([dynamic]Cua_Rep_Count)
	for k, n in apps_m do append(&al, Cua_Rep_Count{k, n})
	slice.sort_by(al[:], proc(a, b: Cua_Rep_Count) -> bool { return a.count != b.count ? a.count > b.count : a.key < b.key })
	rep.apps = al[:]

	dl := make([dynamic]Cua_Rep_Count)
	for k, n in deliv_m do append(&dl, Cua_Rep_Count{k, n})
	slice.sort_by(dl[:], proc(a, b: Cua_Rep_Count) -> bool { return a.count != b.count ? a.count > b.count : a.key < b.key })
	rep.deliveries = dl[:]

	// What the model reads per observation.
	sizes := make([dynamic]Cua_Rep_Size_Row)
	for tool in ([3]string{"cua_open", "cua_observe", "cua_act"}) {
		b := make([dynamic]f64)
		for c in calls do if c.tool == tool && c.ok do append(&b, f64(c.resp_b))
		if len(b) == 0 do continue
		slice.sort(b[:])
		p50 := int(cua_pct(b[:], 0.5))
		append(&sizes, Cua_Rep_Size_Row{tool = tool, calls = len(b), p50_bytes = p50, p90_bytes = int(cua_pct(b[:], 0.9)), p50_tokens = (p50 + 3) / 4})
	}
	rep.sizes = sizes[:]

	// Median: the first line of each process also opens (and rotates) the day file.
	ovh := make([dynamic]f64)
	for c in calls do if c.ovh_us > 0 do append(&ovh, c.ovh_us)
	slice.sort(ovh[:])
	rep.overhead_us = cua_pct(ovh[:], 0.5)

	rep.verdict = cua_report_verdict(&rep)
	return rep
}

@(private = "file")
cua_top_phase :: proc(rep: ^Cua_Report) -> (name: string, share: f64) {
	total := 0.0
	for _, v in rep.phase_ms do total += v
	best := 0.0
	for k, v in rep.phase_ms {
		if v > best || (v == best && k < name) {
			best = v
			name = k
		}
	}
	return name, total > 0 ? best / total : 0
}

@(private = "file")
cua_effort_words :: proc(e: string) -> string {
	if len(e) == 0 || e == "default" do return "the CLI's default effort"
	lv, ok := effort_parse(e)
	return ok ? fmt.tprintf("%s effort", effort_label(lv)) : fmt.tprintf("%s effort", e)
}

cua_report_verdict :: proc(rep: ^Cua_Report) -> string {
	if rep.calls == 0 && rep.turns == 0 do return "No computer use recorded in this window."
	phase, pshare := cua_top_phase(rep)
	// The tool that spent the most time in that phase.
	if rep.turns > 0 && rep.turn_ms > 0 {
		shares := [4]f64{rep.model_ms, rep.cua_ms, rep.other_tool_ms, rep.startup_ms}
		top := 0
		for v, i in shares do if v > shares[top] do top = i
		pct := int(shares[top] / rep.turn_ms * 100 + 0.5)
		switch top {
		case 0: return fmt.tprintf("%d%% of time is model thinking at %s (%s).", pct, cua_effort_words(rep.effort), rep.model)
		case 1: return fmt.tprintf("%d%% of time is computer-use tools, %d%% of that %s.", pct, int(pshare * 100 + 0.5), cua_phase_label(phase))
		case 2: return fmt.tprintf("%d%% of time is other tools (shell, edits), not computer use.", pct)
		case 3: return fmt.tprintf("%d%% of time is the agent CLI starting up.", pct)
		}
	}
	return fmt.tprintf("No agent turns in this window, so no model time. Of tool time, %d%% is %s.", int(pshare * 100 + 0.5), cua_phase_label(phase))
}

@(private = "file")
cua_fmt_ms :: proc(ms: f64) -> string {
	if ms >= 10_000 do return fmt.tprintf("%.0f s", ms / 1000)
	if ms >= 1000 do return fmt.tprintf("%.1f s", ms / 1000)
	if ms >= 10 do return fmt.tprintf("%.0f ms", ms)
	return fmt.tprintf("%.1f ms", ms)
}

@(private = "file")
cua_fmt_bytes :: proc(b: int) -> string {
	if b >= 1024 * 1024 do return fmt.tprintf("%.1f MB", f64(b) / (1024 * 1024))
	if b >= 1000 do return fmt.tprintf("%.1f KB", f64(b) / 1024)
	return fmt.tprintf("%d B", b)
}

cua_report_text :: proc(rep: ^Cua_Report, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	plural :: proc(n: int, word: string) -> string { return fmt.tprintf("%d %s%s", n, word, n == 1 ? "" : "s") }
	fmt.sbprintf(&sb, "Computer use, %s: %s, %s, %s\n", rep.since == "all" ? "all time" : fmt.tprintf("last %s", rep.since), plural(rep.calls, "call"), plural(rep.turns, "turn"), plural(rep.threads, "thread"))
	fmt.sbprintf(&sb, "%s\n", rep.verdict)
	if rep.calls == 0 && rep.turns == 0 do return strings.to_string(sb)

	if rep.turns > 0 && rep.turn_ms > 0 {
		pc :: proc(v, t: f64) -> int { return int(v / t * 100 + 0.5) }
		fmt.sbprintf(&sb, "\nTurn time     model %d%%, computer use %d%%, other tools %d%%, startup %d%% of %s\n",
			pc(rep.model_ms, rep.turn_ms), pc(rep.cua_ms, rep.turn_ms), pc(rep.other_tool_ms, rep.turn_ms), pc(rep.startup_ms, rep.turn_ms), cua_fmt_ms(rep.turn_ms))
		fmt.sbprintf(&sb, "Model time    %s per computer-use call (median turn)\n", cua_fmt_ms(rep.think_gap_ms))
	}

	if len(rep.tools) > 0 {
		fmt.sbprintf(&sb, "\n%-18s %-10s %5s %9s %9s %6s\n", "Tool", "Backend", "Calls", "p50", "p90", "Errors")
		for r in rep.tools {
			fmt.sbprintf(&sb, "%-18s %-10s %5d %9s %9s %6d\n", r.tool, r.backend, r.calls, cua_fmt_ms(r.p50_ms), cua_fmt_ms(r.p90_ms), r.errors)
		}
		Ph :: struct { name: string, ms: f64 }
		phs := make([dynamic]Ph, context.temp_allocator)
		total := 0.0
		for k, v in rep.phase_ms {
			append(&phs, Ph{k, v})
			total += v
		}
		slice.sort_by(phs[:], proc(a, b: Ph) -> bool { return a.ms > b.ms })
		strings.write_string(&sb, "\nTool time     ")
		shown := 0
		for p in phs {
			pct := int(p.ms / max(total, 1e-9) * 100 + 0.5)
			if pct < 1 || shown == 5 do continue
			if shown > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "%s %d%%", cua_phase_label(p.name), pct)
			shown += 1
		}
		strings.write_byte(&sb, '\n')
	}

	for s, i in rep.sizes {
		fmt.sbprintf(&sb, "%s%-13s p50 %s (~%d tokens), p90 %s\n", i == 0 ? "Per read      " : "              ", s.tool, cua_fmt_bytes(s.p50_bytes), s.p50_tokens, cua_fmt_bytes(s.p90_bytes))
	}

	if len(rep.slowest) > 0 {
		strings.write_string(&sb, "\nSlowest steps\n")
		for s in rep.slowest {
			th := s.thread
			if len(th) > 8 do th = th[:8]
			if len(th) == 0 do th = "-"
			fmt.sbprintf(&sb, "  %8s  %-13s %-10s %-8s step %-3d", cua_fmt_ms(s.ms), s.tool, s.backend, th, s.step)
			if len(s.top_phase) > 0 do fmt.sbprintf(&sb, " %s %s", cua_phase_label(s.top_phase), cua_fmt_ms(s.top_ms))
			if len(s.err) > 0 do fmt.sbprintf(&sb, ", failed: %s", s.err)
			strings.write_byte(&sb, '\n')
		}
	}

	strings.write_string(&sb, "\nFailures      ")
	if len(rep.failures) == 0 {
		strings.write_string(&sb, "none")
	} else {
		for f, i in rep.failures {
			if i > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "%s %d", f.key, f.count)
		}
	}
	strings.write_byte(&sb, '\n')
	if len(rep.apps) > 0 {
		strings.write_string(&sb, "Apps          ")
		for a, i in rep.apps[:min(6, len(rep.apps))] {
			if i > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "%s %d", a.key, a.count)
		}
		strings.write_byte(&sb, '\n')
	}
	if len(rep.deliveries) > 0 {
		strings.write_string(&sb, "Delivery      ")
		for d, i in rep.deliveries[:min(6, len(rep.deliveries))] {
			if i > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "%s %d", d.key, d.count)
		}
		strings.write_byte(&sb, '\n')
	}
	if rep.focus_steals > 0 {
		fmt.sbprintf(&sb, "Focus steals  %d (restored where possible)\n", rep.focus_steals)
	}
	if rep.overhead_us > 0 do fmt.sbprintf(&sb, "Trace cost    %.0f µs per call (median)\n", rep.overhead_us)
	return strings.to_string(sb)
}

cua_report_main :: proc(args: []string) -> int {
	since := "1d"
	thread := ""
	as_json := false
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--since":
			if i + 1 < len(args) { since = args[i + 1]; i += 1 }
		case "--thread":
			if i + 1 < len(args) { thread = args[i + 1]; i += 1 }
		case "--json":
			as_json = true
		}
	}
	window, ok := cua_report_parse_since(since)
	if !ok {
		fmt.eprintf("--since takes a span like 30m, 12h, 1d, 2w or all (got %q)\n", since)
		return 2
	}
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	since_ms := window > 0 ? now_ms - window : 0
	first_day := window > 0 ? cua_trace_day_name(cua_trace_local_day(since_ms / 1000)) : ""

	dir := cua_trace_dir()
	calls := make([dynamic]Cua_Rep_Call, context.temp_allocator)
	turns := make([dynamic]Cua_Rep_Turn, context.temp_allocator)
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for fi in entries {
		if !strings.has_prefix(fi.name, "cua-") || !strings.has_suffix(fi.name, ".jsonl") do continue
		if len(first_day) > 0 && fi.name < first_day do continue
		data, err := os.read_entire_file_from_path(fi.fullpath, context.temp_allocator)
		if err != nil do continue
		cua_report_parse(string(data), since_ms, thread, &calls, &turns)
	}
	rep := cua_report_compute(calls[:], turns[:], since)
	if as_json {
		out, merr := json.marshal(rep, {pretty = true}, context.temp_allocator)
		if merr != nil do return 1
		fmt.println(string(out))
	} else {
		if len(calls) == 0 && len(turns) == 0 {
			fmt.printf("No computer-use trace in %s for this window.\n", dir)
			return 0
		}
		fmt.print(cua_report_text(&rep))
	}
	return 0
}
