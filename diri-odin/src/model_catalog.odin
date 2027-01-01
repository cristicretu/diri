package diri

// Model catalog: the models the installed CLIs report. One exception: Claude Code lists one
// Opus and one Sonnet, so Diri offers 5.6 and 5.5 of each when it lists either (models_claude_add_other).
//
// Sources:
//   Claude  `claude -p --input-format stream-json` + an `initialize` control request; the
//           control_response lists the models the signed-in account can use.
//   Codex   `codex app-server` (`model/list`), else `~/.codex/models_cache.json`, which Codex
//           refreshes itself.
//   Gemini  `agy models` (tab-separated `id<TAB>name` lines).
//
// The results are cached in `~/.diri-odin/model-cache.json`. Startup reads only that cache; the
// CLIs are probed on background threads (model_refresh.odin), each published on the main thread as
// it answers.
// A provider with no models shows as loading, empty or unavailable, never as invented entries.
// An ID that no source knows displays as its raw ID.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

MODEL_CACHE_TTL_SECS      :: 60 * 60
MODEL_RETRY_SECS          :: 5 * 60
MODEL_PROBE_TIMEOUT       :: 20 * time.Second
MODEL_INTERN_CAP          :: 256

Model_Provider_Status :: enum u8 {
	Unknown,     // never fetched yet (loading)
	Ok,          // the source listed at least one model
	Empty,       // the CLI answered without any models
	Unavailable, // the CLI is not installed
	Signed_Out,  // the CLI answered that nobody is signed in
	Failed,      // the CLI timed out or broke, and there is no earlier list to show
}

Model_Entry :: struct {
	id, label, short: string,
	provider:         Agent_Provider,
	listed:           bool, // shown in the picker; unlisted entries only name known IDs
	more:             bool, // listed, but the CLI keeps it apart from the ones it offers first
	efforts:          Effort_Set,
	default_effort:   Effort_Level,
	tiers:            []Model_Tier,
	supports:         Model_Supports, // claude_modes.odin
	cli_effort:       Effort_Level, // the level the CLI picks when Diri sends none (Codex's per-model default; its config.toml may override)
}

// Whose list it is and when it was read. The hashes name an account and a CLI build without
// storing either (model_refresh.odin); 0 = not known, as in a cache from an older Diri.
Model_Source :: struct {
	fetched_at:   i64, // unix seconds, 0 = never
	account, cli: u64,
}

Model_Bank :: struct {
	specs:      []Model_Spec,
	count:      int, // all known entries
	listed:     int, // specs[:listed] are the pickable models
	status:     [Agent_Provider]Model_Provider_Status,
	src:        [Agent_Provider]Model_Source,
	fetched_at: i64, // the oldest of the providers' lists, 0 = never
}

// A bank, its specs and their strings are one allocation. Banks are never freed or rewritten once
// published: runners and mentions keep specs for their lifetime. Each refresh of a provider
// publishes a new bank (a few KB), at most one per MODEL_RETRY_SECS.
when ODIN_TEST { // a test that puts in a catalog of its own doesn't change the one under the tests beside it
	@(private = "file", thread_local) g_model_bank: ^Model_Bank
} else {
	@(private = "file") g_model_bank: ^Model_Bank
}
g_model_bank_threads: ^Model_Bank // tests only: what a thread without a bank reads, for a test whose server has its own thread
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

// Builds a bank: listed entries first (in provider order, each one's "More models" after its others),
// then every other entry for name lookups. An ID is kept once.
model_bank_build :: proc(per: ^[Agent_Provider][dynamic]Model_Entry, status: [Agent_Provider]Model_Provider_Status, fetched_at: i64, allocator := context.allocator) -> ^Model_Bank {
	total := 0
	for p in Agent_Provider do total += len(per[p])
	keep := make([dynamic]Model_Entry, 0, total, context.temp_allocator)
	seen := make(map[string]bool, total * 2, context.temp_allocator)
	listed, text, ntiers := 0, 0, 0
	for pass in 0 ..< 2 {
		for p in Agent_Provider do for more in 0 ..< (pass == 0 ? 2 : 1) {
			for e_in in per[p] {
				e := e_in
				if e.listed != (pass == 0) || (pass == 0 && e.more != (more == 1)) || len(e.id) == 0 || e.id in seen do continue
				seen[e.id] = true
				if len(e.label) == 0 do e.label = e.id
				if len(e.short) == 0 do e.short = e.label
				append(&keep, e)
				text += len(e.id) + len(e.label) + len(e.short)
				ntiers += len(e.tiers)
				for t in e.tiers do text += len(t.id) + len(t.name) + len(t.desc)
			}
		}
		if pass == 0 do listed = len(keep)
	}
	specs_at := (size_of(Model_Bank) + align_of(Model_Spec) - 1) & ~int(align_of(Model_Spec) - 1)
	tiers_at := specs_at + len(keep) * size_of(Model_Spec)
	text_at := tiers_at + ntiers * size_of(Model_Tier)
	mem, _ := runtime.mem_alloc(text_at + text, max(align_of(Model_Bank), align_of(Model_Spec), align_of(Model_Tier)), allocator)
	if len(mem) == 0 do return new(Model_Bank, allocator)
	b := (^Model_Bank)(raw_data(mem))
	b.specs = ([^]Model_Spec)(raw_data(mem[specs_at:]))[:len(keep)]
	b.count, b.listed = len(keep), listed
	b.status = status
	b.fetched_at = fetched_at
	for p in Agent_Provider do b.src[p].fetched_at = fetched_at
	put :: proc(to: ^[]u8, s: string) -> string {
		n := copy(to^, s)
		out := string(to[:n])
		to^ = to[n:]
		return out
	}
	rest := mem[text_at:]
	tiers := ([^]Model_Tier)(raw_data(mem[tiers_at:]))[:ntiers]
	for e, i in keep {
		own := tiers[:len(e.tiers)]
		tiers = tiers[len(e.tiers):]
		for t, k in e.tiers do own[k] = Model_Tier{id = put(&rest, t.id), name = put(&rest, t.name), desc = put(&rest, t.desc)}
		b.specs[i] = Model_Spec{
			id       = put(&rest, e.id),
			label    = put(&rest, e.label),
			short    = put(&rest, e.short),
			provider = e.provider,
			logo_id  = e.provider == .Acp ? acp_logo_for_model(e.id) : model_logo_for_provider(e.provider),
			efforts        = e.efforts,
			default_effort = e.default_effort,
			tiers          = own,
			supports       = e.supports,
			cli_effort     = e.cli_effort,
			more           = e.listed && e.more,
		}
	}
	return b
}

// A new bank: `old` with this provider's models, status and source replaced.
model_bank_with :: proc(old: ^Model_Bank, p: Agent_Provider, entries: []Model_Entry, status: Model_Provider_Status, src: Model_Source, allocator := context.allocator) -> ^Model_Bank {
	per: [Agent_Provider][dynamic]Model_Entry
	for q in Agent_Provider {
		per[q] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
		if q != p do model_bank_entries(old, q, &per[q])
	}
	append(&per[p], ..entries)
	st := old.status
	st[p] = status
	b := model_bank_build(&per, st, 0, allocator)
	b.src = old.src
	b.src[p] = src
	model_bank_date(b)
	return b
}

@(private = "file")
model_bank_date :: proc(b: ^Model_Bank) {
	b.fetched_at = 0
	for p in Agent_Provider {
		at := b.src[p].fetched_at
		if p != .Acp && at > 0 && (b.fetched_at == 0 || at < b.fetched_at) do b.fetched_at = at
	}
}

// Entries of one provider from an existing bank (used to keep stale-but-real data when a probe fails).
model_bank_entries :: proc(b: ^Model_Bank, p: Agent_Provider, out: ^[dynamic]Model_Entry) {
	if b == nil do return
	for i in 0 ..< b.count {
		s := b.specs[i]
		if s.provider != p do continue
		append(out, Model_Entry{id = s.id, label = s.label, short = s.short, provider = p, listed = i < b.listed, more = s.more, efforts = s.efforts, default_effort = s.default_effort, supports = s.supports, tiers = s.tiers, cli_effort = s.cli_effort})
	}
}

// ── Source parsers (pure; strings are allocated with `allocator`) ───────────

// The body of Claude's answer to the `initialize` request. Temp memory.
models_claude_init_response :: proc(text: string) -> (body: json.Object, ok: bool) {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if !strings.contains(line, `"control_response"`) do continue
		val, jerr := json.parse_string(line, allocator = context.temp_allocator)
		if jerr != .None do continue
		root, is_obj := val.(json.Object)
		if !is_obj || json_obj_str(root, "type", "") != "control_response" do continue
		resp, is_ro := root["response"].(json.Object)
		if !is_ro do continue
		body, ok = resp["response"].(json.Object)
		if ok && "models" in body do return body, true
	}
	return nil, false
}

// Can Claude run workflows here? It says so of the model it would start with, in its answer to
// `get_settings`. The models that can are those with the Extra high level, which is how Claude's own
// app picks them, so a starting model without that level says nothing about the others.
@(private = "file")
models_claude_workflows :: proc(text: string) -> bool {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if !strings.contains(line, `"ultracodeAvailable"`) do continue
		val, jerr := json.parse_string(line, allocator = context.temp_allocator)
		if jerr != .None do continue
		root, _ := val.(json.Object)
		resp, _ := root["response"].(json.Object)
		body, _ := resp["response"].(json.Object)
		applied, _ := body["applied"].(json.Object)
		if _, has := applied["ultracodeAvailable"]; !has do continue
		if json_obj_bool(applied, "ultracodeAvailable", false) do return true
		eff, _ := body["effective"].(json.Object)
		if json_obj_bool(eff, "disableWorkflows", false) || !json_obj_bool(eff, "enableWorkflows", true) do return false
		return !models_claude_has_xhigh(text, json_obj_str(applied, "model", ""))
	}
	return false
}

@(private = "file")
models_claude_has_xhigh :: proc(text, id: string) -> bool {
	inner, _ := models_claude_init_response(text)
	marr, _ := inner["models"].(json.Array)
	for item in marr {
		m, _ := item.(json.Object)
		if json_obj_str(m, "resolvedModel", json_obj_str(m, "value", "")) != id do continue
		levels, _ := m["supportedEffortLevels"].(json.Array)
		for l in levels do if s, is_s := l.(json.String); is_s && s == "xhigh" do return true
	}
	return false // not on the list: an older model
}

// Whether the CLI named this model itself, rather than Diri adding it (models_claude_add_other).
models_claude_named :: proc(text, id: string) -> bool {
	inner, _ := models_claude_init_response(text)
	marr, _ := inner["models"].(json.Array)
	for item in marr {
		m, _ := item.(json.Object)
		if json_obj_str(m, "resolvedModel", "") == id || json_obj_str(m, "value", "") == id do return true
	}
	return false
}

// Claude's answer when it was started on a model with Fast asked for: does that model have it?
models_claude_fast_answer :: proc(text: string) -> bool {
	body, ok := models_claude_init_response(text)
	if !ok do return false
	state := json_obj_str(body, "fast_mode_state", "off")
	return state == "on" || state == "cooldown"
}

// True only when Claude says so: no token, no email, and its own API rather than a cloud's. It
// still lists a generic set of models then.
models_claude_signed_out :: proc(text: string) -> bool {
	body, ok := models_claude_init_response(text)
	if !ok do return false
	acct, is_o := body["account"].(json.Object)
	if !is_o do return false
	return json_obj_str(acct, "tokenSource", "") == "none" && json_obj_str(acct, "apiProvider", "") == "firstParty" &&
		len(json_obj_str(acct, "email", "")) == 0 && json_obj_str(acct, "apiKeySource", "none") == "none"
}

// Claude: NDJSON output of `claude -p --input-format stream-json --output-format stream-json`
// after an `initialize` control request. The ones it marks `overflow` go under "More models"; the
// `default` pseudo-entry is skipped. Short aliases (`opus`) name their resolved model.
models_parse_claude_init :: proc(text: string, out: ^[dynamic]Model_Entry, allocator := context.allocator) -> bool {
	inner, answered := models_claude_init_response(text)
	if answered {
		marr, is_arr := inner["models"].(json.Array)
		if !is_arr do return false
		start := len(out)
		workflows := models_claude_workflows(text)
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
			supports: Model_Supports
			if json_obj_bool(m, "supportsFastMode", false) do supports += {.Fast}
			if json_obj_bool(m, "supportsAutoMode", false) do supports += {.Auto}
			if json_obj_bool(m, "supportsThinkingOff", false) do supports += {.Thinking_Off}
			if workflows && .XHigh in efforts do supports += {.Ultracode}
			append(out, Model_Entry{id = strings.clone(resolved, allocator), label = label, short = short, provider = .Claude, listed = true, more = json_obj_bool(m, "overflow", false), efforts = efforts, supports = supports})
			if len(value) > 0 && value != resolved && !strings.contains(value, "[") {
				append(out, Model_Entry{id = strings.clone(value, allocator), label = label, short = short, provider = .Claude, listed = false, efforts = efforts, supports = supports})
			}
		}
		if acct, has_acct := inner["account"].(json.Object); has_acct && json_obj_str(acct, "apiProvider", "") == "firstParty" {
			enterprise := contains_ci(json_obj_str(acct, "subscriptionType", ""), "enterprise")
			for family in ([2]string{"Opus", "Sonnet"}) do models_claude_add_other(out, start, family, enterprise, allocator)
		}
		return len(out) > start
	}
	return false
}

// Claude Code lists one Opus and one Sonnet: 5.5 up to 2.1.353, 5.6 from 2.1.354. It runs the other
// one too when asked by ID, so with either listed both are, the newer first. Only on Anthropic's own
// API: a cloud may not have both. Enterprise plans have 5.6 off until an admin turns it on, so there
// it is offered only when Claude Code lists it.
@(private = "file")
models_claude_add_other :: proc(out: ^[dynamic]Model_Entry, start: int, family: string, enterprise: bool, allocator := context.allocator) {
	id := [2]string{} // 5.6, 5.5
	at := [2]int{-1, -1}
	for ver, k in ([2]string{"5-6", "5-5"}) {
		id[k] = fmt.tprintf("claude-%s-%s", strings.to_lower(family, context.temp_allocator), ver)
		for e, i in out do if i >= start && e.listed && !e.more && e.id == id[k] {at[k] = i; break}
	}
	if (at[0] < 0) == (at[1] < 0) || (at[0] < 0 && enterprise) do return
	have := at[0] >= 0 ? 0 : 1
	name :: proc(e: ^Model_Entry, family: string, k: int, allocator: runtime.Allocator) {
		e.short = fmt.aprintf("%s %s", family, k == 0 ? "5.6" : "5.5", allocator = allocator)
		e.label = fmt.aprintf("Claude %s", e.short, allocator = allocator)
	}
	add := out[at[have]] // the same effort levels
	add.supports -= {.Fast} // 5.5 has it and 5.6 doesn't: models_probe_claude asks
	add.id = strings.clone(id[1 - have], allocator)
	name(&add, family, 1 - have, allocator)
	name(&out[at[have]], family, have, allocator) // Claude Code may call its own just "Opus"
	inject_at(out, have == 0 ? at[0] + 1 : at[1], add)
}

@(private = "file")
models_codex_supports_audio :: proc(m: json.Object) -> bool {
	if json_obj_bool(m, "supportsAudioInput", false) || json_obj_bool(m, "supports_audio_input", false) do return true
	for key in ([2]string{"inputModalities", "input_modalities"}) {
		if arr, ok := m[key].(json.Array); ok {
			for v in arr do if s, is_s := v.(json.String); is_s && string(s) == "audio" do return true
		}
	}
	return false
}

// Codex: `~/.codex/models_cache.json` (`models[]` with slug, display_name, visibility,
// supported_reasoning_levels and default_reasoning_level).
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
		supports: Model_Supports
		if models_codex_supports_audio(m) do supports += {.Audio}
		append(out, Model_Entry{
			id = strings.clone(slug, allocator), label = strings.clone(name, allocator), short = strings.clone(name, allocator),
			provider = .Codex, listed = json_obj_str(m, "visibility", "list") == "list", efforts = efforts,
			tiers = codex_tiers_parse(m, "service_tiers", allocator),
			supports = supports,
			cli_effort = models_codex_default_effort(json_obj_str(m, "default_reasoning_level", ""), efforts),
		})
	}
	return len(out) > start
}

// Codex's per-model default effort, kept only when it is one of the model's own levels (or the
// model lists none).
@(private = "file")
models_codex_default_effort :: proc(wire: string, efforts: Effort_Set) -> Effort_Level {
	e, ok := effort_parse(wire)
	if !ok || (efforts != {} && e not_in efforts) do return .Default
	return e
}

// Codex: the lines `codex app-server` writes for account/read (id 2) and model/list (id 3), in
// either order. model/list (codex-cli 0.172) answers `{data: Model[], nextCursor}`; each Model has
// `model` (the ID turns take), `displayName`, `hidden`, `supportedReasoningEfforts[].reasoningEffort`
// and `defaultReasoningEffort`. One page of up to 500 models is read; a later page is not asked for.
models_parse_codex_appserver :: proc(text: string, out: ^[dynamic]Model_Entry, allocator := context.allocator) -> (listed, signed_out: bool) {
	start := len(out)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if !strings.contains(line, `"result"`) do continue
		val, jerr := json.parse_string(line, allocator = context.temp_allocator)
		if jerr != .None do continue
		root, is_obj := val.(json.Object)
		if !is_obj do continue
		res, is_r := root["result"].(json.Object)
		if !is_r do continue
		switch json_obj_int(root, "id", 0) {
		case 2:
			_, has_account := res["account"].(json.Object)
			signed_out = !has_account && json_obj_bool(res, "requiresOpenaiAuth", false)
		case 3:
			data, is_a := res["data"].(json.Array)
			if !is_a do continue
			for item in data {
				m, is_o := item.(json.Object)
				if !is_o do continue
				slug := json_obj_str(m, "model", json_obj_str(m, "id", ""))
				if len(slug) == 0 do continue
				name := json_obj_str(m, "displayName", slug)
				efforts: Effort_Set
				if levels, is_la := m["supportedReasoningEfforts"].(json.Array); is_la {
					for l in levels {
						lo, is_lo := l.(json.Object)
						if !is_lo do continue
						if e, ok_e := effort_parse(json_obj_str(lo, "reasoningEffort", "")); ok_e do efforts += {e}
					}
				}
				if len(name) == 0 do name = slug
				supports: Model_Supports
				if models_codex_supports_audio(m) do supports += {.Audio}
				append(out, Model_Entry{
					id = strings.clone(slug, allocator), label = strings.clone(name, allocator), short = strings.clone(name, allocator),
					provider = .Codex, listed = !json_obj_bool(m, "hidden", false), efforts = efforts,
					tiers = codex_tiers_parse(m, "serviceTiers", allocator),
					supports = supports,
					cli_effort = models_codex_default_effort(json_obj_str(m, "defaultReasoningEffort", ""), efforts),
				})
			}
		}
	}
	return len(out) > start, signed_out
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
	case .Signed_Out:  return "signed_out"
	case .Failed:      return "failed"
	}
	return "unknown"
}

@(private = "file")
model_status_parse :: proc(s: string) -> Model_Provider_Status {
	switch s {
	case "ok":          return .Ok
	case "empty":       return .Empty
	case "unavailable": return .Unavailable
	case "signed_out":  return .Signed_Out
	case "failed":      return .Failed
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
		// Added to version 2: an older Diri skips them and goes by the date at the top.
		if src := b.src[p]; p != .Acp && src != {} do fmt.sbprintf(&sb, `,"fetched_at":%d,"account":"%x","cli":"%x"`, src.fetched_at, src.account, src.cli)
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
			// An older Diri has no "More models": it goes on leaving these out.
			fmt.sbprintf(&sb, `,"listed":%v`, i < b.listed && !s.more)
			if s.more do strings.write_string(&sb, `,"more":true`)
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
			if len(s.tiers) > 0 do codex_tiers_write(&sb, s.tiers) // added to version 2: an older Diri skips it
			// Added to version 2: an older Diri skips it.
			if s.cli_effort != .Default {
				strings.write_string(&sb, `,"cli_effort":`)
				json_write_str(&sb, effort_wire(s.cli_effort))
			}
			// Always there for Claude, also when empty: a list without it is from an older Diri.
			// Written for Codex too when non-empty (e.g. "audio").
			if p == .Claude || s.supports != {} {
				strings.write_string(&sb, `,"supports":[`)
				sf := true
				for name, k in MODEL_SUPPORT_NAMES {
					if k not_in s.supports do continue
					if !sf do strings.write_byte(&sb, ',')
					sf = false
					json_write_str(&sb, name)
				}
				strings.write_byte(&sb, ']')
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
	src: [Agent_Provider]Model_Source
	dated := json_obj_i64(root, "fetched_at", 0)
	for p in Agent_Provider {
		src[p].fetched_at = dated
		per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
		v, has := provs[provider_name(p)]
		if !has do continue
		obj, is_o := v.(json.Object)
		if !is_o do continue
		status[p] = model_status_parse(json_obj_str(obj, "status", ""))
		src[p].fetched_at = json_obj_i64(obj, "fetched_at", dated)
		src[p].account, _ = strconv.parse_u64_of_base(json_obj_str(obj, "account", ""), 16)
		src[p].cli, _ = strconv.parse_u64_of_base(json_obj_str(obj, "cli", ""), 16)
		mv, has_m := obj["models"]
		if !has_m do continue
		marr, is_a := mv.(json.Array)
		if !is_a do continue
		for item in marr {
			m, is_mo := item.(json.Object)
			if !is_mo do continue
			e := Model_Entry{
				id = json_obj_str(m, "id", ""), label = json_obj_str(m, "label", ""), short = json_obj_str(m, "short", ""),
				provider = p, listed = json_obj_bool(m, "listed", false), more = json_obj_bool(m, "more", false),
			}
			e.listed |= e.more
			if p == .Grok && !grok_model_id_ok(e.id) { // 2.0.x listed the CLI's sentences as models: ask again
				src[p].cli = 0
				continue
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
			e.tiers = codex_tiers_parse(m, "tiers", context.temp_allocator)
			if sup, has_s := m["supports"].(json.Array); has_s {
				for v in sup do if s, is_s := v.(json.String); is_s do for name, k in MODEL_SUPPORT_NAMES do if name == string(s) do e.supports += {k}
			} else if p == .Claude do src[p].cli = 0 // saved by an older Diri: ask again
			e.cli_effort, _ = effort_parse(json_obj_str(m, "cli_effort", ""))
			append(&per[p], e)
		}
	}
	b = model_bank_build(&per, status, dated, allocator)
	b.src = src
	return b, true
}

models_cache_path :: proc(dir := "") -> string {
	return fmt.tprintf("%s/model-cache.json", len(dir) > 0 ? dir : diri_ensure_data_dir())
}

// ── Catalog access ──────────────────────────────────────────────────────────

models_bank :: proc() -> ^Model_Bank {
	if b := sync.atomic_load(&g_model_bank); b != nil do return b
	sync.mutex_lock(&g_model_bank_mu)
	defer sync.mutex_unlock(&g_model_bank_mu)
	if g_model_bank != nil do return g_model_bank
	b: ^Model_Bank
	when ODIN_TEST {
		if shared := sync.atomic_load(&g_model_bank_threads); shared != nil do return shared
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

// The daemon can start before the app writes its first list. Published specs stay
// valid for existing runs. Tests read only an explicit fixture, with no CLI probes.
models_reload_cache :: proc(dir := "", probe_acp := true) -> bool {
	when ODIN_TEST {
		if len(dir) == 0 do return false
	}
	data, err := os.read_entire_file_from_path(models_cache_path(dir), context.temp_allocator)
	if err != nil do return false
	b, ok := models_cache_decode(string(data), ODIN_TEST ? context.temp_allocator : runtime.heap_allocator())
	if !ok || b == nil do return false
	when !ODIN_TEST {
		if probe_acp do b = models_bank_with_live_acp(b)
	}
	sync.mutex_lock(&g_model_bank_mu)
	defer sync.mutex_unlock(&g_model_bank_mu)
	sync.atomic_store(&g_model_bank, b)
	return true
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

@(private = "file") g_model_acp_looking: bool // main thread: one look at a time

models_check_acp :: proc() {
	when ODIN_TEST {
		_ = models_reload_acp()
	} else {
		if g_model_acp_looking do return
		g_model_acp_looking = true
		diri_os_dispatch_async_bg(models_acp_work, models_acp_done, nil)
	}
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
	g_model_acp_looking = false
	if models_apply_acp(g_model_acp_found[:], g_model_acp_status) {
		models_cache_save()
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

// Re-detects ACP agents here and now (stats only). Opening a picker uses models_check_acp instead,
// which never holds up the frame. Main thread.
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
	return model_bank_with(old, .Acp, acp, acp_status, old.src[.Acp], runtime.heap_allocator())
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

// Default model ID when neither the caller nor saved prefs chose one:
// the first pickable model in the live catalog (Claude's flagship model when Claude is
// installed, e.g. Opus 5.6; otherwise the first installed provider's top model), honoring
// Settings > Agents default_model if set. Falls back to DEFAULT_MODEL_ID ("claude:default")
// only when the catalog is empty, so we never fall back to a stale hardcoded model.
model_default_id :: proc() -> string {
	cat := model_catalog_slice()
	if len(cat) > 0 {
		first := cat[0]
		if dm := agent_defaults_model(first.provider); len(dm) > 0 {
			return model_spec_by_id(dm).id
		}
		return first.id
	}
	return DEFAULT_MODEL_ID
}

// Spec for any model ID. Known IDs get their reported name; an unknown ID gets a spec whose
// label is the raw ID (never another model's name). Empty means model_default_id().
model_spec_by_id :: proc(id_in: string) -> Model_Spec {
	id := len(id_in) > 0 ? id_in : model_default_id()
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
	if g_model_sel_len == 0 do return model_default_id()
	return string(g_model_sel_buf[:g_model_sel_len])
}

model_select_id :: proc(app: ^App_State, id_in: string) {
	if len(id_in) == 0 {
		g_model_sel_len = 0
		return
	}
	n := min(len(id_in), len(g_model_sel_buf))
	copy(g_model_sel_buf[:n], id_in[:n])
	g_model_sel_len = n
}

// The model the composer will send with: the picked entry, or the raw selected ID.
model_current :: proc(app: ^App_State) -> Model_Spec {
	return model_spec_by_id(model_selected_id())
}

// ── Running the CLIs ─────────────────────────────────────────────────────────

// Runs `cmd` with `stdin_text` on stdin and composed child PATH; returns stdout. Kills it after `timeout`.
models_run_capture :: proc(cmd: []string, stdin_text: string, cwd: string, bin_dir: string, timeout: time.Duration, run := Login_Run{}) -> (string, bool) {
	env := login_run_env(cli_probe_env(bin_dir, wait_shell = true, allocator = context.temp_allocator), run)
	out, _, ok := run_capture_timed(cmd, stdin_text, cwd, env, timeout)
	return out, ok
}

@(private = "file")
read_file_capped :: proc(path: string, limit: int) -> (data: []u8, err: os.Error) {
	if limit <= 0 do return os.read_entire_file_from_path(path, context.temp_allocator)
	f, oerr := os.open(path)
	if oerr != nil do return nil, oerr
	defer os.close(f)
	st, serr := os.fstat(f, context.temp_allocator)
	size := serr == nil && st.size > 0 ? min(int(st.size), limit) : limit
	buf := make([]u8, size, context.temp_allocator)
	n, _ := os.read_full(f, buf)
	return buf[:max(n, 0)], nil
}

// Runs `cmd` (with `env`, or Diri's own when nil) and returns its stdout (and, with `with_err`, its
// stderr) and exit code; ok=false when it couldn't start or ran past `timeout` and was killed.
// `err_out` gets its stderr on its own. Background threads.
run_capture_timed :: proc(cmd: []string, stdin_text: string, cwd: string, env: []string, timeout: time.Duration, with_err := false, err_out: ^string = nil, max_out := 0, max_err := 0) -> (out: string, code: int, ok: bool) {
	seq := sync.atomic_add(&g_model_probe_seq, 1)
	out_path := fmt.tprintf("%s/model-probe-%d-%d.out", diri_ensure_data_dir(), time.to_unix_nanoseconds(time.now()), seq)
	out_f, cerr := os.create(out_path)
	if cerr != nil do return
	defer os.remove(out_path)
	err_f := with_err ? out_f : nil
	err_path := strings.concatenate({out_path, ".err"}, context.temp_allocator)
	if err_out != nil do err_f, _ = os.create(err_path)
	defer if err_out != nil do os.remove(err_path)
	in_r, in_w, perr := os.pipe()
	if perr != nil {
		os.close(out_f)
		if err_out != nil do os.close(err_f)
		return
	}
	h, serr := proc_start(os.Process_Desc{command = cmd, working_dir = cwd, env = env, stdin = in_r, stdout = out_f, stderr = err_f})
	os.close(in_r)
	os.close(out_f)
	if err_out != nil do os.close(err_f)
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
	data, rerr := read_file_capped(out_path, max_out)
	if rerr != nil do return
	if err_out != nil {
		text, _ := read_file_capped(err_path, max_err)
		err_out^ = string(text)
	}
	return string(data), st.exit_code, true
}

// ── Picker notes for providers without models ───────────────────────────────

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

// The note as a row in a picker. Signed out, it is the way to sign in.
model_row_note :: proc(p: Agent_Provider) -> string {
	if model_can_sign_in(p) do return fmt.tprintf("Sign in to %s", model_provider_title(p))
	return model_provider_note(p, model_provider_status(p))
}

model_can_sign_in :: proc(p: Agent_Provider) -> bool {return model_provider_status(p) == .Signed_Out}

// Runs the CLI's own sign-in in a terminal tab. Its models are there the next time a picker opens.
model_sign_in :: proc(app: ^App_State, p: Agent_Provider) {
	cmd := ""
	if a := models_account(p); a != nil && (p == .Claude ? !a.builtin : a.id != accounts_view_active(p)) {
		// A login Diri keeps: Settings > Accounts signs in to that one.
		for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
		app.settings_tab = .Accounts
		_ = behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
		return
	}
	#partial switch p {
	case .Claude: cmd = "claude auth login"
	case .Codex:  cmd = "codex login"
	case .Gemini: cmd = "agy login"
	case: return
	}
	replace_str(&g_accounts_view.pending_signin, cmd)
	accounts_open_signin(app)
}

model_provider_note :: proc(p: Agent_Provider, s: Model_Provider_Status) -> string {
	switch s {
	case .Ok:          return ""
	case .Unknown:     return models_loading(p) ? "Loading models" : "Models not loaded"
	case .Empty:       return "No models found"
	case .Signed_Out:  return "Not signed in"
	case .Failed:      return "Couldn’t load models"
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
