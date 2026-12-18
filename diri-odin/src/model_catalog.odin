package diri

// Model catalog: only models the installed CLIs actually report. Nothing is hardcoded.
//
// Sources:
//   Claude  `claude -p --input-format stream-json` + an `initialize` control request; the
//           control_response lists the models the signed-in account can use.
//   Codex   `~/.codex/models_cache.json`, which Codex refreshes itself.
//   Gemini  `agy models` (tab-separated `id<TAB>name` lines).
//
// The results are cached in `~/.diri-odin/model-cache.json`. Startup reads only that cache; the
// CLIs are probed on a background thread, and the new catalog is swapped in on the main thread.
// A provider with no models shows as loading, empty or unavailable, never as invented entries.
// An ID that no source knows displays as its raw ID.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

MODEL_KNOWN_CAP           :: 96
MODEL_LISTED_PER_PROVIDER :: 8 // providers * 8 == MAX_MODELS (mention autocomplete buffer)
MODEL_CACHE_TTL_SECS      :: 60 * 60
MODEL_RETRY_SECS          :: 5 * 60
MODEL_PROBE_TIMEOUT       :: 20 * time.Second
MODEL_INTERN_CAP          :: 256

Model_Provider_Status :: enum u8 {
	Unknown,     // never fetched yet (loading)
	Ok,          // the source listed at least one model
	Empty,       // the CLI is installed but reported no models (or the probe failed)
	Unavailable, // the CLI is not installed
}

Model_Entry :: struct {
	id, label, short: string,
	provider:         Agent_Provider,
	listed:           bool, // shown in the picker; unlisted entries only name known IDs
	efforts:          Effort_Set,
	default_effort:   Effort_Level,
}

Model_Bank :: struct {
	specs:      [MODEL_KNOWN_CAP]Model_Spec,
	storage:    [MODEL_KNOWN_CAP]Model_Str_Storage,
	count:      int, // all known entries
	listed:     int, // specs[:listed] are the pickable models
	status:     [Agent_Provider]Model_Provider_Status,
	fetched_at: i64, // unix seconds of the probe that produced it, 0 = never
}

// Banks are never freed or rewritten once published: Model_Spec strings point into them and
// runners/mentions keep specs for their lifetime. A refresh publishes a new bank (about 17 KB);
// refreshes are at most one per MODEL_RETRY_SECS.
@(private = "file") g_model_bank:      ^Model_Bank
@(private = "file") g_model_bank_mu:   sync.Mutex
@(private = "file") g_model_intern:    [dynamic]string
@(private = "file") g_model_intern_mu: sync.Mutex

// Selected model for the composer (main thread): its ID, which may not be in the picker list.
// The composer's model: main-thread state in the app. Tests run many apps at once, one per test
// thread, and a choice made by one must not show up in another's.
when ODIN_TEST {
	@(private = "file", thread_local) g_model_sel_buf: [160]u8
	@(private = "file", thread_local) g_model_sel_len: int
} else {
	@(private = "file") g_model_sel_buf: [160]u8
	@(private = "file") g_model_sel_len: int
}

// Background refresh bookkeeping (main thread only, except g_model_refresh_result).
@(private = "file") g_model_refresh_in_flight:    bool
@(private = "file") g_model_refresh_last_attempt: i64
@(private = "file") g_model_refresh_again:        bool // a forced refresh asked while one ran
@(private = "file") g_model_refresh_result:       ^Model_Bank
@(private = "file") g_model_probe_seq:            int

// ── Bank construction ───────────────────────────────────────────────────────

model_logo_for_provider :: proc(p: Agent_Provider) -> Logo_Kind {
	switch p {
	case .Claude: return .Claude
	case .Codex:  return .Codex
	case .Gemini: return .Gemini
	case .Grok:   return .Grok
	case .Acp:    return .None // each ACP agent has its own logo (acp_catalog.odin)
	}
	return .Claude
}

@(private = "file")
model_bank_push :: proc(b: ^Model_Bank, e: Model_Entry) -> bool {
	if len(e.id) == 0 || b.count >= MODEL_KNOWN_CAP do return false
	for i in 0 ..< b.count {
		if b.specs[i].id == e.id do return false
	}
	idx := b.count
	st := &b.storage[idx]
	in_n := min(len(e.id), len(st.id))
	copy(st.id[:in_n], e.id[:in_n])
	lbl := len(e.label) > 0 ? e.label : e.id
	ln := min(len(lbl), len(st.label))
	copy(st.label[:ln], lbl[:ln])
	sh := len(e.short) > 0 ? e.short : lbl
	sn := min(len(sh), len(st.short))
	copy(st.short[:sn], sh[:sn])
	b.specs[idx] = Model_Spec{
		id       = string(st.id[:in_n]),
		label    = string(st.label[:ln]),
		short    = string(st.short[:sn]),
		provider = e.provider,
		logo_id  = e.provider == .Acp ? acp_logo_for_model(e.id) : model_logo_for_provider(e.provider),
		efforts  = e.efforts,
		default_effort = e.default_effort,
	}
	b.count += 1
	return true
}

// Builds a bank: listed entries first (Claude, Codex, Gemini; at most
// MODEL_LISTED_PER_PROVIDER each), then every other entry for name lookups.
model_bank_build :: proc(per: ^[Agent_Provider][dynamic]Model_Entry, status: [Agent_Provider]Model_Provider_Status, fetched_at: i64, allocator := context.allocator) -> ^Model_Bank {
	b := new(Model_Bank, allocator)
	b.status = status
	b.fetched_at = fetched_at
	for p in Agent_Provider {
		n := 0
		for e in per[p] {
			if !e.listed || n >= MODEL_LISTED_PER_PROVIDER do continue
			if model_bank_push(b, e) do n += 1
		}
	}
	b.listed = b.count
	for p in Agent_Provider {
		n := 0
		for e in per[p] {
			if e.listed && n < MODEL_LISTED_PER_PROVIDER {
				n += 1
				continue
			}
			ue := e
			ue.listed = false
			model_bank_push(b, ue)
		}
	}
	return b
}

// Entries of one provider from an existing bank (used to keep stale-but-real data when a probe fails).
@(private = "file")
model_bank_entries :: proc(b: ^Model_Bank, p: Agent_Provider, out: ^[dynamic]Model_Entry) {
	if b == nil do return
	for i in 0 ..< b.count {
		s := b.specs[i]
		if s.provider != p do continue
		append(out, Model_Entry{id = s.id, label = s.label, short = s.short, provider = p, listed = i < b.listed, efforts = s.efforts, default_effort = s.default_effort})
	}
}

// ── Source parsers (pure; strings are allocated with `allocator`) ───────────

// Claude: NDJSON output of `claude -p --input-format stream-json --output-format stream-json`
// after an `initialize` control request. Models without `overflow` are the picker list; the
// `default` pseudo-entry is skipped. Short aliases (`opus`) name their resolved model.
models_parse_claude_init :: proc(text: string, out: ^[dynamic]Model_Entry, allocator := context.allocator) -> bool {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if !strings.contains(line, `"control_response"`) do continue
		val, jerr := json.parse_string(line, allocator = context.temp_allocator)
		if jerr != .None do continue
		root, is_obj := val.(json.Object)
		if !is_obj || json_obj_str(root, "type", "") != "control_response" do continue
		resp_v, has_r := root["response"]
		if !has_r do continue
		resp, is_ro := resp_v.(json.Object)
		if !is_ro do continue
		inner_v, has_i := resp["response"]
		if !has_i do continue
		inner, is_io := inner_v.(json.Object)
		if !is_io do continue
		mv, has_m := inner["models"]
		if !has_m do continue
		marr, is_arr := mv.(json.Array)
		if !is_arr do continue
		start := len(out)
		for item in marr {
			m, is_mo := item.(json.Object)
			if !is_mo do continue
			value := json_obj_str(m, "value", "")
			resolved := json_obj_str(m, "resolvedModel", value)
			disp := json_obj_str(m, "displayName", resolved)
			if len(resolved) == 0 || value == "default" do continue
			if strings.contains(resolved, "[") do continue // context-window variants like `x[1m]`
			label := strings.has_prefix(disp, "Claude") ? strings.clone(disp, allocator) : fmt.aprintf("Claude %s", disp, allocator = allocator)
			short := strings.clone(disp, allocator)
			efforts: Effort_Set
			if json_obj_bool(m, "supportsEffort", false) {
				if lv, has_l := m["supportedEffortLevels"]; has_l {
					if la, is_la := lv.(json.Array); is_la {
						for l in la {
							if ls, is_s := l.(json.String); is_s {
								if e, ok_e := effort_parse(string(ls)); ok_e do efforts += {e}
							}
						}
					}
				}
			}
			append(out, Model_Entry{id = strings.clone(resolved, allocator), label = label, short = short, provider = .Claude, listed = !json_obj_bool(m, "overflow", false), efforts = efforts})
			if len(value) > 0 && value != resolved && !strings.contains(value, "[") {
				append(out, Model_Entry{id = strings.clone(value, allocator), label = label, short = short, provider = .Claude, listed = false, efforts = efforts})
			}
		}
		return len(out) > start
	}
	return false
}

// Codex: `~/.codex/models_cache.json` (`models[]` with slug, display_name, visibility).
models_parse_codex_cache :: proc(text: string, out: ^[dynamic]Model_Entry, allocator := context.allocator) -> bool {
	val, jerr := json.parse_string(text, allocator = context.temp_allocator)
	if jerr != .None do return false
	root, is_obj := val.(json.Object)
	if !is_obj do return false
	mv, has_m := root["models"]
	if !has_m do return false
	marr, is_arr := mv.(json.Array)
	if !is_arr do return false
	start := len(out)
	for item in marr {
		m, is_o := item.(json.Object)
		if !is_o do continue
		slug := json_obj_str(m, "slug", "")
		if len(slug) == 0 do continue
		name := json_obj_str(m, "display_name", slug)
		efforts: Effort_Set
		if lv, has_l := m["supported_reasoning_levels"]; has_l {
			if la, is_la := lv.(json.Array); is_la {
				for l in la {
					lo, is_lo := l.(json.Object)
					if !is_lo do continue
					if e, ok_e := effort_parse(json_obj_str(lo, "effort", "")); ok_e do efforts += {e}
				}
			}
		}
		append(out, Model_Entry{
			id = strings.clone(slug, allocator), label = strings.clone(name, allocator), short = strings.clone(name, allocator),
			provider = .Codex, listed = json_obj_str(m, "visibility", "list") == "list", efforts = efforts,
		})
	}
	return len(out) > start
}

// Strips a trailing effort suffix: "gemini-4-neon-high" -> "gemini-4-neon". Other suffixes
// (e.g. "-neon" on an orchestrator) name distinct models and are kept.
@(private = "file")
model_effort_base :: proc(id: string) -> string {
	for suf in ([6]string{"-xhigh", "-high", "-medium", "-low", "-minimal", "-max"}) {
		if strings.has_suffix(id, suf) do return id[:len(id) - len(suf)]
	}
	return id
}

@(private = "file")
model_strip_paren :: proc(s: string) -> string {
	if strings.has_suffix(s, ")") {
		if i := strings.last_index(s, " ("); i > 0 do return s[:i]
	}
	return s
}

// The agy model ID that runs `spec` at `e`: its base plus the effort suffix, when agy
// listed that variant. Other providers and Default keep the ID.
model_effort_variant_id :: proc(spec: Model_Spec, e: Effort_Level) -> string {
	if spec.provider != .Gemini || e == .Default || e == spec.default_effort || e not_in spec.efforts do return spec.id
	want := fmt.tprintf("%s-%s", model_effort_base(spec.id), effort_wire(e))
	b := models_bank()
	for i in 0 ..< b.count {
		if b.specs[i].id == want do return b.specs[i].id
	}
	return spec.id
}

// Gemini: `agy models` prints `id<TAB>display name` lines. Effort variants of one model are
// listed once (the `-high` variant when present, else the first). Claude models hosted by agy
// stay unlisted here; the Claude provider lists Claude models.
models_parse_agy_list :: proc(text: string, out: ^[dynamic]Model_Entry, allocator := context.allocator) -> bool {
	start := len(out)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		tab := strings.index_byte(line, '\t')
		if tab <= 0 do continue
		id := strings.trim_space(line[:tab])
		name := strings.trim_space(line[tab + 1:])
		if len(id) == 0 || strings.contains_any(id, " \"") do continue
		if len(name) == 0 do name = id
		short := strings.has_prefix(name, "Gemini ") ? name[7:] : name
		append(out, Model_Entry{
			id = strings.clone(id, allocator), label = strings.clone(name, allocator), short = strings.clone(short, allocator),
			provider = .Gemini, listed = false,
		})
	}
	// Pick one listed variant per base name, in the order agy reports them.
	for i in start ..< len(out) {
		e := &out[i]
		if strings.has_prefix(e.id, "claude-") do continue
		base := model_effort_base(e.id)
		already := false
		for j in start ..< len(out) {
			if out[j].listed && model_effort_base(out[j].id) == base {
				already = true
				break
			}
		}
		if already do continue
		pick := i
		for j in i ..< len(out) {
			if model_effort_base(out[j].id) == base && strings.has_suffix(out[j].id, "-high") {
				pick = j
				break
			}
		}
		out[pick].listed = true
		// The listed variant offers every effort suffix agy reports for its base model, and
		// its name drops the "(High)" that now lives in the effort control.
		pe := &out[pick]
		for j in start ..< len(out) {
			if model_effort_base(out[j].id) != base || out[j].id == base do continue
			if e, ok_e := effort_parse(out[j].id[len(base) + 1:]); ok_e do pe.efforts += {e}
		}
		if pe.id != base {
			pe.default_effort, _ = effort_parse(pe.id[len(base) + 1:])
			if card(pe.efforts) < 2 {
				pe.efforts = {}
				pe.default_effort = .Default
			} else {
				pe.label = model_strip_paren(pe.label)
				pe.short = model_strip_paren(pe.short)
			}
		}
	}
	// Listed entries first so the picker keeps agy's order of base models.
	listed := make([dynamic]Model_Entry, 0, len(out) - start, context.temp_allocator)
	for e in out[start:] do if e.listed do append(&listed, e)
	for e in out[start:] do if !e.listed do append(&listed, e)
	copy(out[start:], listed[:])
	return len(out) > start
}

// ── Disk cache (~/.diri-odin/model-cache.json) ──────────────────────────────

@(private = "file")
model_status_name :: proc(s: Model_Provider_Status) -> string {
	switch s {
	case .Unknown:     return "unknown"
	case .Ok:          return "ok"
	case .Empty:       return "empty"
	case .Unavailable: return "unavailable"
	}
	return "unknown"
}

@(private = "file")
model_status_parse :: proc(s: string) -> Model_Provider_Status {
	switch s {
	case "ok":          return .Ok
	case "empty":       return .Empty
	case "unavailable": return .Unavailable
	}
	return .Unknown
}

models_cache_encode :: proc(b: ^Model_Bank, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"fetched_at":%d,"providers":{{`, STORE_VERSION[.Model_Cache], b.fetched_at)
	for p, pi in Agent_Provider {
		if pi > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, provider_name(p))
		strings.write_string(&sb, `:{"status":`)
		json_write_str(&sb, model_status_name(b.status[p]))
		strings.write_string(&sb, `,"models":[`)
		first := true
		for i in 0 ..< b.count {
			s := b.specs[i]
			if s.provider != p do continue
			if !first do strings.write_byte(&sb, ',')
			first = false
			strings.write_string(&sb, `{"id":`)
			json_write_str(&sb, s.id)
			strings.write_string(&sb, `,"label":`)
			json_write_str(&sb, s.label)
			strings.write_string(&sb, `,"short":`)
			json_write_str(&sb, s.short)
			fmt.sbprintf(&sb, `,"listed":%v`, i < b.listed)
			if s.efforts != {} {
				strings.write_string(&sb, `,"efforts":[`)
				ef := true
				for e in Effort_Level {
					if e == .Default || e not_in s.efforts do continue
					if !ef do strings.write_byte(&sb, ',')
					ef = false
					json_write_str(&sb, effort_wire(e))
				}
				strings.write_byte(&sb, ']')
				if s.default_effort != .Default {
					strings.write_string(&sb, `,"default_effort":`)
					json_write_str(&sb, effort_wire(s.default_effort))
				}
			}
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, "]}")
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

models_cache_decode :: proc(text: string, allocator := context.allocator) -> (b: ^Model_Bank, ok: bool) {
	root, _ := store_parse(.Model_Cache, transmute([]u8)text)
	provs, is_po := root["providers"].(json.Object)
	if !is_po do return nil, false
	per: [Agent_Provider][dynamic]Model_Entry
	status: [Agent_Provider]Model_Provider_Status
	for p in Agent_Provider {
		per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
		v, has := provs[provider_name(p)]
		if !has do continue
		obj, is_o := v.(json.Object)
		if !is_o do continue
		status[p] = model_status_parse(json_obj_str(obj, "status", ""))
		mv, has_m := obj["models"]
		if !has_m do continue
		marr, is_a := mv.(json.Array)
		if !is_a do continue
		for item in marr {
			m, is_mo := item.(json.Object)
			if !is_mo do continue
			e := Model_Entry{
				id = json_obj_str(m, "id", ""), label = json_obj_str(m, "label", ""), short = json_obj_str(m, "short", ""),
				provider = p, listed = json_obj_bool(m, "listed", false),
			}
			if lv, has_l := m["efforts"]; has_l {
				if la, is_la := lv.(json.Array); is_la {
					for l in la {
						if ls, is_s := l.(json.String); is_s {
							if ev, ok_e := effort_parse(string(ls)); ok_e do e.efforts += {ev}
						}
					}
				}
			}
			e.default_effort, _ = effort_parse(json_obj_str(m, "default_effort", ""))
			append(&per[p], e)
		}
	}
	return model_bank_build(&per, status, json_obj_i64(root, "fetched_at", 0), allocator), true
}

@(private = "file")
models_cache_path :: proc() -> string {
	return fmt.tprintf("%s/model-cache.json", diri_ensure_data_dir())
}

// ── Catalog access ──────────────────────────────────────────────────────────

@(private = "file")
models_bank :: proc() -> ^Model_Bank {
	if b := sync.atomic_load(&g_model_bank); b != nil do return b
	sync.mutex_lock(&g_model_bank_mu)
	defer sync.mutex_unlock(&g_model_bank_mu)
	if g_model_bank != nil do return g_model_bank
	b: ^Model_Bank
	when ODIN_TEST {
		// Tests run against fixed fixtures of the real source formats, never this machine's CLIs.
		b = models_fixture_bank(runtime.heap_allocator())
	} else {
		if data, err := os.read_entire_file_from_path(models_cache_path(), context.temp_allocator); err == nil {
			b, _ = models_cache_decode(string(data), runtime.heap_allocator())
		}
		if b == nil do b = new(Model_Bank, runtime.heap_allocator())
		if !g_model_acp_later do b = models_bank_with_live_acp(b)
	}
	sync.atomic_store(&g_model_bank, b)
	return b
}

// The daemon reads the cache file once. On a new install it starts before the app has written that
// file: read it again. Whatever was handed out from the old list stays valid (it isn't freed).
models_reload_cache :: proc() {
	when !ODIN_TEST {
		data, err := os.read_entire_file_from_path(models_cache_path(), context.temp_allocator)
		if err != nil do return
		b, ok := models_cache_decode(string(data), runtime.heap_allocator())
		if !ok || b == nil do return
		b = models_bank_with_live_acp(b)
		sync.mutex_lock(&g_model_bank_mu)
		defer sync.mutex_unlock(&g_model_bank_mu)
		sync.atomic_store(&g_model_bank, b)
	}
}

// ACP agents are re-detected on every load (a few hundred stats, no processes), so a newly
// installed agent shows without waiting for the hourly CLI probe (acp_catalog.odin).
@(private = "file")
models_bank_with_live_acp :: proc(old: ^Model_Bank) -> ^Model_Bank {
	found := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	status := acp_catalog_probe(&found)
	b := models_bank_with_acp(old, found[:], status)
	free(old, runtime.heap_allocator()) // not published yet: nothing points into it
	return b
}

// The app's launch: the list starts as the cache has it, and models_check_acp looks at the disk once
// there is a frame on screen. On Windows the looking took 50-80 ms of every launch.
g_model_acp_later: bool
@(private = "file") g_model_acp_found:  [dynamic]Model_Entry // heap, from models_acp_work to models_acp_done
@(private = "file") g_model_acp_status: Model_Provider_Status

models_check_acp :: proc() {
	when !ODIN_TEST do diri_os_dispatch_async_bg(models_acp_work, models_acp_done, nil)
}

@(private = "file")
models_acp_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	found := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	g_model_acp_status = acp_catalog_probe(&found)
	for e in found {
		c := e
		c.id, c.label, c.short = strings.clone(e.id), strings.clone(e.label), strings.clone(e.short)
		append(&g_model_acp_found, c)
	}
}

@(private = "file")
models_acp_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	if models_apply_acp(g_model_acp_found[:], g_model_acp_status) {
		diri_os_request_render()
	}
	for e in g_model_acp_found {
		delete(e.id)
		delete(e.label)
		delete(e.short)
	}
	delete(g_model_acp_found)
	g_model_acp_found = nil
}

// Picker open: re-detect ACP agents (stats only), so an agent installed a minute ago is pickable
// now. Main thread.
models_reload_acp :: proc() -> bool {
	found := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	status := acp_catalog_probe(&found)
	return models_apply_acp(found[:], status)
}

// Publishes a new bank with these ACP agents, only when they differ from the current one's. Main thread.
models_apply_acp :: proc(found: []Model_Entry, status: Model_Provider_Status) -> bool {
	cur := models_bank()
	have := 0
	for i in 0 ..< cur.count do if cur.specs[i].provider == .Acp do have += 1
	same := have == len(found)
	if same {
		for e in found {
			hit := false
			for i in 0 ..< cur.count do if cur.specs[i].id == e.id do hit = true
			if !hit do same = false
		}
	}
	if same do return false
	sync.mutex_lock(&g_model_bank_mu)
	b := models_bank_with_acp(cur, found, status)
	sync.atomic_store(&g_model_bank, b)
	sync.mutex_unlock(&g_model_bank_mu)
	return true
}

// A new bank: `old` with these ACP agents. The old one stays alive: specs handed out point into it.
@(private = "file")
models_bank_with_acp :: proc(old: ^Model_Bank, acp: []Model_Entry, acp_status: Model_Provider_Status) -> ^Model_Bank {
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider {
		per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
		if p != .Acp do model_bank_entries(old, p, &per[p])
	}
	status := old.status
	status[.Acp] = acp_status
	append(&per[.Acp], ..acp)
	return model_bank_build(&per, status, old.fetched_at, runtime.heap_allocator())
}

// Tests that run whole app frames swap the bank (the picker re-detects ACP agents) and put it back.
models_bank_published :: proc() -> ^Model_Bank {return sync.atomic_load(&g_model_bank)}
models_bank_publish :: proc(b: ^Model_Bank) {sync.atomic_store(&g_model_bank, b)}

models_ensure_catalog :: proc() {
	_ = models_bank()
}

// Pickable models, in picker order. May be empty.
model_catalog_slice :: proc() -> []Model_Spec {
	b := models_bank()
	return b.specs[:b.listed]
}

model_provider_status :: proc(p: Agent_Provider) -> Model_Provider_Status {
	return models_bank().status[p]
}

models_refresh_in_flight :: proc() -> bool {
	return g_model_refresh_in_flight
}

// Index of `id` in the picker list, or -1 when it is not a pickable model.
model_index_by_id :: proc(id: string) -> int {
	for m, idx in model_catalog_slice() {
		if m.id == id do return idx
	}
	return -1
}

// As model_index_by_id, but a model inside an agent ("acp:opencode/…") is the agent's row.
model_row_by_id :: proc(id: string) -> int {
	base, _ := acp_model_split(id)
	return model_index_by_id(base)
}

// Guesses the provider of an ID that no source lists, from the ID itself, so a run is still
// routed to the right CLI. The label stays the raw ID.
model_infer_provider :: proc(id: string) -> Agent_Provider {
	low := strings.to_lower(id, context.temp_allocator)
	if strings.has_prefix(low, "gpt-") || strings.has_prefix(low, "codex") || strings.has_prefix(low, "o1") ||
	   strings.has_prefix(low, "o3") || strings.has_prefix(low, "o4") {
		return .Codex
	}
	if strings.has_prefix(low, "gemini") do return .Gemini
	if strings.has_prefix(low, "grok") || strings.has_prefix(low, "composer-") do return .Grok
	if strings.has_prefix(low, ACP_MODEL_PREFIX) {
		if grok_is_legacy_model_id(id) do return .Grok
		return .Acp // acp_catalog.odin
	}
	return .Claude
}

// "claude-haiku-4-5" names "claude-haiku-4-5-20251001": the API alias without the date suffix.
@(private = "file")
model_is_dated_alias :: proc(alias, full: string) -> bool {
	if len(full) != len(alias) + 9 || !strings.has_prefix(full, alias) || full[len(alias)] != '-' do return false
	for c in full[len(alias) + 1:] {
		if c < '0' || c > '9' do return false
	}
	return true
}

@(private = "file")
model_intern :: proc(id: string) -> string {
	sync.mutex_lock(&g_model_intern_mu)
	defer sync.mutex_unlock(&g_model_intern_mu)
	for s in g_model_intern {
		if s == id do return s
	}
	if len(g_model_intern) >= MODEL_INTERN_CAP do return id
	if g_model_intern == nil do g_model_intern = make([dynamic]string, 0, 16, runtime.heap_allocator())
	s := strings.clone(id, runtime.heap_allocator())
	append(&g_model_intern, s)
	return s
}

// Spec for any model ID. Known IDs get their reported name; an unknown ID gets a spec whose
// label is the raw ID (never another model's name). Empty means DEFAULT_MODEL_ID.
model_spec_by_id :: proc(id_in: string) -> Model_Spec {
	id := len(id_in) > 0 ? id_in : DEFAULT_MODEL_ID
	// Existing Cursor / Grok Build ACP threads ("acp:cursor", "acp:cursor/<m>", "acp:grok-build/<m>")
	// route seamlessly through the native Grok Build provider.
	if grok_is_legacy_model_id(id) {
		id = grok_normalize_legacy_model_id(id)
	}
	if p, is_def := model_cli_default_provider(id); is_def do return model_cli_default_spec(p)
	b := models_bank()
	for i in 0 ..< b.count {
		if b.specs[i].id == id {
			s := b.specs[i]
			if s.provider == .Acp do s.efforts = acp_model_efforts(s.id)
			return s
		}
	}
	for i in 0 ..< b.count {
		if model_is_dated_alias(id, b.specs[i].id) {
			s := b.specs[i]
			s.id = model_intern(id) // keep the ID the thread asked for
			return s
		}
	}
	raw := model_intern(id)
	p := model_infer_provider(raw)
	if p == .Acp {
		// An ACP agent not installed right now still runs under its own name (acp_catalog.odin).
		lbl := acp_label_for_model(raw)
		if m := acp_model_label(raw); len(m) > 0 do lbl = m // acp_models.odin
		return Model_Spec{id = raw, label = lbl, short = lbl, provider = p, logo_id = acp_logo_for_model(raw), efforts = acp_model_efforts(raw)}
	}
	return Model_Spec{id = raw, label = raw, short = raw, provider = p, logo_id = model_logo_for_provider(p)}
}

// ── Composer selection (main thread) ────────────────────────────────────────

model_selected_id :: proc() -> string {
	if g_model_sel_len == 0 do return DEFAULT_MODEL_ID
	return string(g_model_sel_buf[:g_model_sel_len])
}

model_select_id :: proc(app: ^App_State, id_in: string) {
	id := len(id_in) > 0 ? id_in : DEFAULT_MODEL_ID
	n := min(len(id), len(g_model_sel_buf))
	copy(g_model_sel_buf[:n], id[:n])
	g_model_sel_len = n
}

// The model the composer will send with: the picked entry, or the raw selected ID.
model_current :: proc(app: ^App_State) -> Model_Spec {
	return model_spec_by_id(model_selected_id())
}

// ── Background refresh ──────────────────────────────────────────────────────

// Runs `cmd` with `stdin_text` on stdin and composed child PATH; returns stdout. Kills it after `timeout`.
models_run_capture :: proc(cmd: []string, stdin_text: string, cwd: string, bin_dir: string, timeout: time.Duration) -> (string, bool) {
	env := cli_probe_env(bin_dir, wait_shell = true, allocator = context.temp_allocator)
	out, _, ok := run_capture_timed(cmd, stdin_text, cwd, env, timeout)
	return out, ok
}

// Runs `cmd` (with `env`, or Diri's own when nil) and returns its stdout and exit code; ok=false
// when it couldn't start or ran past `timeout` and was killed. Background threads.
run_capture_timed :: proc(cmd: []string, stdin_text: string, cwd: string, env: []string, timeout: time.Duration) -> (out: string, code: int, ok: bool) {
	seq := sync.atomic_add(&g_model_probe_seq, 1)
	out_path := fmt.tprintf("%s/model-probe-%d-%d.out", diri_ensure_data_dir(), time.to_unix_nanoseconds(time.now()), seq)
	out_f, cerr := os.create(out_path)
	if cerr != nil do return
	defer os.remove(out_path)
	in_r, in_w, perr := os.pipe()
	if perr != nil {
		os.close(out_f)
		return
	}
	h, serr := proc_start(os.Process_Desc{command = cmd, working_dir = cwd, env = env, stdin = in_r, stdout = out_f})
	os.close(in_r)
	os.close(out_f)
	if serr != nil {
		os.close(in_w)
		return
	}
	if len(stdin_text) > 0 do _, _ = os.write(in_w, transmute([]u8)stdin_text)
	os.close(in_w)
	st, werr := os.process_wait(h, timeout)
	if werr != nil || !st.exited {
		_ = os.process_kill(h)
		_, _ = os.process_wait(h)
		return
	}
	data, rerr := os.read_entire_file_from_path(out_path, context.temp_allocator)
	if rerr != nil do return
	return string(data), st.exit_code, true
}

CLAUDE_INIT_REQUEST :: `{"type":"control_request","request_id":"diri-models","request":{"subtype":"initialize"}}` + "\n"

models_probe_claude :: proc(out: ^[dynamic]Model_Entry) -> Model_Provider_Status {
	bin := cli_find_bin("claude", wait_shell = true)
	if len(bin) == 0 do return .Unavailable
	// No hooks, MCP servers or session file: this only asks the CLI which models it offers.
	text, ok := models_run_capture(
		{bin, "-p", "--no-session-persistence", "--strict-mcp-config", "--settings", `{"disableAllHooks":true}`,
		 "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"},
		CLAUDE_INIT_REQUEST, diri_ensure_data_dir(), filepath.dir(bin), MODEL_PROBE_TIMEOUT,
	)
	if !ok do return .Empty
	return models_parse_claude_init(text, out, context.temp_allocator) ? .Ok : .Empty
}

@(private = "file")
models_codex_cache_path :: proc(allocator := context.temp_allocator) -> string {
	home := os.get_env("HOME", allocator)
	return fmt.aprintf("%s/.codex/models_cache.json", home, allocator = allocator)
}

models_codex_cache_newer :: proc(fetched_at: i64) -> bool {
	if fetched_at <= 0 do return false
	fi, err := os.stat(models_codex_cache_path(context.temp_allocator), context.temp_allocator)
	if err != nil do return false
	return time.to_unix_seconds(fi.modification_time) > fetched_at
}

@(private = "file")
models_probe_codex :: proc(out: ^[dynamic]Model_Entry) -> Model_Provider_Status {
	data, err := os.read_entire_file_from_path(models_codex_cache_path(context.temp_allocator), context.temp_allocator)
	if err != nil do return len(cli_find_bin("codex", wait_shell = true)) > 0 ? .Empty : .Unavailable
	return models_parse_codex_cache(string(data), out, context.temp_allocator) ? .Ok : .Empty
}

@(private = "file")
models_probe_agy :: proc(out: ^[dynamic]Model_Entry) -> Model_Provider_Status {
	bin := cli_find_bin("agy", wait_shell = true)
	if len(bin) == 0 do return .Unavailable
	text, ok := models_run_capture({bin, "models"}, "", diri_ensure_data_dir(), filepath.dir(bin), MODEL_PROBE_TIMEOUT)
	if !ok do return .Empty
	return models_parse_agy_list(text, out, context.temp_allocator) ? .Ok : .Empty
}

@(private = "file")
models_refresh_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	prev := models_bank()
	per: [Agent_Provider][dynamic]Model_Entry
	status: [Agent_Provider]Model_Provider_Status
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 32, context.temp_allocator)
	status[.Claude] = models_probe_claude(&per[.Claude])
	status[.Codex] = models_probe_codex(&per[.Codex])
	status[.Gemini] = models_probe_agy(&per[.Gemini])
	status[.Grok] = models_probe_grok(&per[.Grok])
	status[.Acp] = acp_catalog_probe(&per[.Acp]) // acp_catalog.odin: stats only
	if m, has := acp_manifest_by_id("opencode"); has {
		if bin := acp_find_agent_bin(m, acp_search_dirs()); len(bin) > 0 {
			def_model := opencode_config_default_model(os.get_env("HOME", context.temp_allocator))
			if text, ok := models_run_capture({bin, "models", "--verbose"}, "", diri_ensure_data_dir(), filepath.dir(bin), MODEL_PROBE_TIMEOUT); ok && len(text) > 0 {
				acp_models_keep_opencode_verbose(m.id, text, def_model)
			} else if text2, ok2 := models_run_capture({bin, "models"}, "", diri_ensure_data_dir(), filepath.dir(bin), MODEL_PROBE_TIMEOUT); ok2 {
				acp_models_keep_lines(m.id, text2)
			}
		}
	}
	if m, has := acp_manifest_by_id("pi"); has {
		if bin := acp_find_agent_bin(m, acp_search_dirs()); len(bin) > 0 {
			pi_models_probe(bin)
		}
	}
	for p in Agent_Provider {
		// A failed probe keeps the last real list rather than blanking the picker.
		if status[p] == .Empty && prev.status[p] == .Ok {
			model_bank_entries(prev, p, &per[p])
			status[p] = .Ok
		}
	}
	b := model_bank_build(&per, status, time.to_unix_seconds(time.now()), runtime.heap_allocator())
	path := models_cache_path()
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, models_cache_encode(b, context.temp_allocator)) == nil {
		_ = os.rename(tmp, path)
	}
	g_model_refresh_result = b
}

@(private = "file")
models_refresh_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	g_model_refresh_in_flight = false
	if b := g_model_refresh_result; b != nil {
		g_model_refresh_result = nil
		sync.atomic_store(&g_model_bank, b)
	}
	if g_model_refresh_again {
		g_model_refresh_again = false
		models_refresh_maybe(force = true)
	}
	diri_os_request_render()
}

models_bank_has_missing_primary :: proc(b: ^Model_Bank) -> bool {
	if b == nil do return true
	for p in ([3]Agent_Provider{.Claude, .Codex, .Gemini}) {
		if b.status[p] != .Ok do return true
	}
	return false
}

// Starts a background refresh when the cache is older than its TTL (or a primary provider was
// missing on the last cached probe), at most one at a time and not more often than
// MODEL_RETRY_SECS. `force` (a CLI just changed) skips both waits, running right after a refresh
// already under way. Main thread only; never blocks.
models_refresh_maybe :: proc(force := false) {
	when ODIN_TEST {
		return
	}
	codex_update_check_maybe() // codex_update.odin
	if g_model_refresh_in_flight {
		if force do g_model_refresh_again = true
		return
	}
	now := time.to_unix_seconds(time.now())
	if !force && now - g_model_refresh_last_attempt < MODEL_RETRY_SECS do return
	b := models_bank()
	opencode_stale := model_index_by_id("acp:opencode") >= 0 && acp_models_needs_refresh("opencode")
	pi_stale := model_index_by_id("acp:pi") >= 0 && acp_models_needs_refresh("pi")
	codex_stale := models_codex_cache_newer(b.fetched_at)
	if !force && !opencode_stale && !pi_stale && !codex_stale && !models_bank_has_missing_primary(b) && b.fetched_at > 0 && now >= b.fetched_at && now - b.fetched_at < MODEL_CACHE_TTL_SECS do return
	g_model_refresh_last_attempt = now
	g_model_refresh_in_flight = true
	diri_os_dispatch_async_bg(models_refresh_work, models_refresh_done, nil)
}

// ── Picker notes for providers without models ───────────────────────────────

@(private = "file")
model_provider_title :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "Claude"
	case .Codex:  return "Codex"
	case .Gemini: return "Gemini"
	case .Grok:   return "Grok Build"
	case .Acp:    return "Other agents"
	}
	return ""
}

model_provider_note :: proc(p: Agent_Provider, s: Model_Provider_Status) -> string {
	switch s {
	case .Ok:          return ""
	case .Unknown:     return g_model_refresh_in_flight ? "Loading models" : "Models not loaded"
	case .Empty:       return "No models found"
	case .Unavailable:
		switch p {
		case .Claude: return "claude not installed"
		case .Codex:  return "codex not installed"
		case .Gemini: return "agy not installed"
		case .Grok:   return "grok not installed"
		case .Acp:    return "No other agents installed"
		}
	}
	return ""
}

// Muted, non-interactive rows shown under the models, one per provider with no models.
models_picker_note_count :: proc() -> int {
	b := models_bank()
	n := 0
	for p in Agent_Provider do if b.status[p] != .Ok && p != .Acp && !(p == .Grok && b.status[p] == .Unavailable) do n += 1
	return n
}

draw_model_picker_notes :: proc(dl: ^Draw_List, popup_r: Rect, first_row: int, th: ^Theme, pt: f32) {
	b := models_bank()
	row := first_row
	for p in Agent_Provider {
		if b.status[p] == .Ok || p == .Acp || (p == .Grok && b.status[p] == .Unavailable) do continue // no installed ACP/Grok agent: nothing to say
		ir := Rect{popup_r.x + 6, popup_r.y + 6 + f32(row) * 32, popup_r.w - 12, 30}
		logo := model_logo_for_provider(p)
		draw_agent_logo(dl, logo, ir.x + 15.0, ir.y + 15.0, 13.5, th.text_muted)
		txt := fmt.tprintf("%s  %s", model_provider_title(p), model_provider_note(p, b.status[p]))
		draw_text_ellipsized(dl, txt, ir.x + 30.0, ir, max(0, ir.w - 40.0), pt, th.text_muted, .Regular)
		row += 1
	}
}
