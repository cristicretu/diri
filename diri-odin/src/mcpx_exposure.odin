package diri

// Tool exposure & `tool_search` gating for shared MCP servers (modeled on T3 Code's McpToolExposure.ts).
//
// When the shared MCP server pool exceeds MCPX_TOOL_EXPOSURE_THRESHOLD (24 tools across enabled
// servers), agents automatically receive compact `tool_search` / deferred schema discovery mode
// (while Diri's core built-in `diri` tools remain eager on their own server) so connecting 50+
// MCP tools never bloats every turn's prompt token budget.
//
// Search ranks matches by exact name (+100), name/server substring (+3), and title/description
// substring (+1) with prefix tie-breaking, caps results to MCPX_TOOL_SEARCH_MAX_RESULTS (10),
// and enforces an MCPX_TOOL_SEARCH_MAX_BYTES (8 KB) JSON budget so inline schemas never truncate.

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"

MCPX_TOOL_EXPOSURE_THRESHOLD :: 24
MCPX_TOOL_SEARCH_MAX_RESULTS :: 10
MCPX_TOOL_SEARCH_MAX_BYTES   :: 8_000
MCPX_EXPOSURE_MAX_SESSIONS   :: 256
MCPX_EXPOSURE_HEADER         :: "x-diri-tool-exposure"

Mcpx_Searchable_Tool :: struct {
	server:            string,
	server_name:       string,
	name:              string,
	title:             string,
	description:       string,
	input_schema_json: string,
}

// Effective compact/tool_search gating for a shared MCP server pool.
// Manual user choice (`compact_manual`) always wins; otherwise > 24 tools auto-enables compact mode.
mcpx_exposure_effective :: proc(cfg: ^Mcpx_Config, total_tools: int) -> (compact: bool, auto_gated: bool) {
	if cfg == nil do return false, false
	if cfg.compact_manual do return cfg.compact, false
	if cfg.compact do return true, false
	if total_tools > MCPX_TOOL_EXPOSURE_THRESHOLD do return true, true
	return false, false
}

// Splits a query into lowercase `[a-z0-9_]+` terms (matching T3 Code's McpToolExposure.ts).
mcpx_exposure_tokenize :: proc(query: string, allocator := context.temp_allocator) -> []string {
	low := strings.to_lower(query, context.temp_allocator)
	terms := make([dynamic]string, 0, 8, allocator)
	start := -1
	for i in 0 ..< len(low) {
		ch := low[i]
		is_word := (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_'
		if is_word {
			if start < 0 do start = i
		} else if start >= 0 {
			append(&terms, strings.clone(low[start:i], allocator))
			start = -1
		}
	}
	if start >= 0 do append(&terms, strings.clone(low[start:], allocator))
	return terms[:]
}

mcpx_exposure_score_tool :: proc(tool: Mcpx_Searchable_Tool, terms: []string) -> (total: int, prefixed: bool) {
	name := strings.to_lower(tool.name, context.temp_allocator)
	srv := strings.to_lower(tool.server, context.temp_allocator)
	srv_name := strings.to_lower(tool.server_name, context.temp_allocator)
	desc := strings.to_lower(strings.concatenate({tool.title, " ", tool.description}, context.temp_allocator), context.temp_allocator)
	for term in terms {
		if term == name || term == srv {
			total += 100
		} else if strings.contains(name, term) || strings.contains(srv, term) || strings.contains(srv_name, term) {
			total += 3
		} else if strings.contains(desc, term) {
			total += 1
		}
		if strings.has_prefix(name, term) do prefixed = true
	}
	return total, prefixed
}

@(private = "file")
exposure_format_item :: proc(tool: Mcpx_Searchable_Tool, include_schema: bool, desc_override := "", allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"server":`)
	json_write_str(&sb, tool.server)
	strings.write_string(&sb, `,"name":`)
	json_write_str(&sb, tool.name)
	strings.write_string(&sb, `,"description":`)
	desc := len(desc_override) > 0 ? desc_override : phone_clip(tool.description, 300)
	json_write_str(&sb, desc)
	if include_schema {
		strings.write_string(&sb, `,"inputSchema":`)
		schema := len(tool.input_schema_json) > 0 ? tool.input_schema_json : `{"type":"object","properties":{}}`
		strings.write_string(&sb, schema)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Ranks tools against `query`, caps at `max_results`, enforces `max_bytes` UTF-8 JSON budget,
// and returns the JSON payload plus matched `"<server>/<name>"` keys for session disclosure.
mcpx_exposure_search_json :: proc(
	tools: []Mcpx_Searchable_Tool,
	query: string,
	problems: []string = nil,
	max_results := MCPX_TOOL_SEARCH_MAX_RESULTS,
	max_bytes := MCPX_TOOL_SEARCH_MAX_BYTES,
	allocator := context.temp_allocator,
) -> (result_json: string, matched_keys: []string) {
	Scored :: struct {
		tool:     Mcpx_Searchable_Tool,
		score:    int,
		prefixed: bool,
		idx:      int,
	}
	terms := mcpx_exposure_tokenize(query, context.temp_allocator)
	matches := make([dynamic]Scored, 0, len(tools), context.temp_allocator)
	for t, i in tools {
		if len(terms) == 0 {
			append(&matches, Scored{tool = t, score = 1, prefixed = false, idx = i})
			continue
		}
		sc, pref := mcpx_exposure_score_tool(t, terms)
		if sc > 0 {
			append(&matches, Scored{tool = t, score = sc, prefixed = pref, idx = i})
		}
	}
	if len(terms) > 0 && len(matches) > 1 {
		slice.sort_by(matches[:], proc(a, b: Scored) -> bool {
			if a.score != b.score do return a.score > b.score
			if a.prefixed != b.prefixed do return a.prefixed
			return a.idx < b.idx
		})
	}

	limit := min(len(matches), max(1, max_results))
	items := make([dynamic]string, 0, limit, context.temp_allocator)
	keys := make([dynamic]string, 0, limit, allocator)
	budget := max_bytes > 0 ? max_bytes : MCPX_TOOL_SEARCH_MAX_BYTES
	// Reserve room for wrapper `{"tools":[]}` (12 bytes).
	used := len(`{"tools":[]}`)

	for i in 0 ..< limit {
		t := matches[i].tool
		sep := len(items) > 0 ? 1 : 0
		full := exposure_format_item(t, true, "", context.temp_allocator)
		if used + sep + len(full) <= budget {
			append(&items, full)
			append(&keys, fmt.aprintf("%s/%s", t.server, t.name, allocator = allocator))
			used += sep + len(full)
			continue
		}
		compact := exposure_format_item(t, false, "", context.temp_allocator)
		if used + sep + len(compact) <= budget {
			append(&items, compact)
			append(&keys, fmt.aprintf("%s/%s", t.server, t.name, allocator = allocator))
			used += sep + len(compact)
			continue
		}
		if len(items) == 0 {
			clipped := strings.concatenate({phone_clip(t.description, 200), " (Truncated: exceeds response budget.)"}, context.temp_allocator)
			trunc := exposure_format_item(t, false, clipped, context.temp_allocator)
			append(&items, trunc)
			append(&keys, fmt.aprintf("%s/%s", t.server, t.name, allocator = allocator))
		}
		break
	}

	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"tools":[`)
	for item, i in items {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, item)
	}
	strings.write_byte(&sb, ']')
	omitted := len(matches) - len(items)
	if omitted > 0 {
		fmt.sbprintf(&sb, `,"omitted":%d,"notice":`, omitted)
		json_write_str(&sb, fmt.tprintf("More tools matched than shown (%d omitted). Search a more specific name.", omitted))
	}
	if len(problems) > 0 {
		strings.write_string(&sb, `,"unavailable":[`)
		for p, i in problems {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, p)
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), keys[:]
}

// ── Per-session deferred tool disclosure store (capped at 256 sessions) ──────

Mcpx_Exposure_Session :: struct {
	session_id: string,          // heap
	loaded:     map[string]bool, // heap keys ("<server>/<tool>")
}

Mcpx_Exposure_Store :: struct {
	mu:       sync.Mutex,
	sessions: [dynamic]Mcpx_Exposure_Session,
}

@(private = "file")
exposure_session_destroy :: proc(s: ^Mcpx_Exposure_Session, allocator: mem.Allocator) {
	delete(s.session_id, allocator)
	for k in s.loaded do delete(k, allocator)
	delete(s.loaded)
	s^ = {}
}

mcpx_exposure_store_destroy :: proc(st: ^Mcpx_Exposure_Store, allocator := context.allocator) {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	for &s in st.sessions do exposure_session_destroy(&s, allocator)
	delete(st.sessions)
	st.sessions = nil
}

// Records matched tools for `session_id`, refreshing recency and evicting the oldest session
// beyond `max_sessions` (default MCPX_EXPOSURE_MAX_SESSIONS = 256).
mcpx_exposure_store_record :: proc(st: ^Mcpx_Exposure_Store, session_id: string, keys: []string, max_sessions := MCPX_EXPOSURE_MAX_SESSIONS, allocator := context.allocator) {
	if len(session_id) == 0 || len(keys) == 0 do return
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	found := -1
	for &s, i in st.sessions {
		if s.session_id == session_id {
			found = i
			break
		}
	}
	sess: Mcpx_Exposure_Session
	if found >= 0 {
		sess = st.sessions[found]
		ordered_remove(&st.sessions, found)
	} else {
		sess = Mcpx_Exposure_Session{
			session_id = strings.clone(session_id, allocator),
			loaded     = make(map[string]bool, max(4, len(keys)), allocator),
		}
	}
	for k in keys {
		if len(k) == 0 || sess.loaded[k] do continue
		sess.loaded[strings.clone(k, allocator)] = true
	}
	append(&st.sessions, sess)

	cap_n := max_sessions > 0 ? max_sessions : MCPX_EXPOSURE_MAX_SESSIONS
	for len(st.sessions) > cap_n {
		exposure_session_destroy(&st.sessions[0], allocator)
		ordered_remove(&st.sessions, 0)
	}
}

mcpx_exposure_store_is_listed :: proc(st: ^Mcpx_Exposure_Store, session_id, key: string) -> bool {
	if len(session_id) == 0 || len(key) == 0 do return false
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	for &s in st.sessions {
		if s.session_id == session_id do return s.loaded[key]
	}
	return false
}

mcpx_exposure_store_count :: proc(st: ^Mcpx_Exposure_Store) -> int {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	return len(st.sessions)
}

mcpx_exposure_store_session_keys :: proc(st: ^Mcpx_Exposure_Store, session_id: string, allocator := context.temp_allocator) -> []string {
	if len(session_id) == 0 do return nil
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	for &s in st.sessions {
		if s.session_id != session_id do continue
		out := make([dynamic]string, 0, len(s.loaded), allocator)
		for k in s.loaded do append(&out, strings.clone(k, allocator))
		slice.sort(out[:])
		return out[:]
	}
	return nil
}
