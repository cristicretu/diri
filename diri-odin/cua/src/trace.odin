package cua

import "core:fmt"
import "core:os"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// PER-TOOL-CALL TIMING
//
// Every tools/call records wall time and the size of what the model reads
// (bytes, ~tokens at 4 bytes each). The numbers ride along in the JSON-RPC
// result's `_meta` (clients do not show it to the model) and, when
// DIRI_CUA_TRACE names a file, are appended to it as JSON lines.
// ═════════════════════════════════════════════════════════════════════════════

Tool_Trace :: struct {
	tool:   string,
	ms:     f64,
	bytes:  int,
	is_err: bool,
}

Trace_Totals :: struct {
	calls: int,
	ms:    f64,
	bytes: int,
}

g_trace_totals: Trace_Totals

trace_tokens_estimate :: proc(bytes: int) -> int {
	return (bytes + 3) / 4
}

trace_meta_json :: proc(sb: ^strings.Builder, tr: Tool_Trace) {
	fmt.sbprintf(sb, `"_meta":{{"diri.cua/ms":%.2f,"diri.cua/bytes":%d,"diri.cua/tokens_est":%d}}`,
		tr.ms, tr.bytes, trace_tokens_estimate(tr.bytes))
}

trace_record :: proc(tr: Tool_Trace) {
	g_trace_totals.calls += 1
	g_trace_totals.ms += tr.ms
	g_trace_totals.bytes += tr.bytes

	path := os.get_env("DIRI_CUA_TRACE", context.temp_allocator)
	if len(path) == 0 do return
	line := fmt.tprintf(`{{"tool":"%s","ms":%.2f,"bytes":%d,"tokens_est":%d,"err":%s}}` + "\n",
		tr.tool, tr.ms, tr.bytes, trace_tokens_estimate(tr.bytes), tr.is_err ? "true" : "false")
	f, err := os.open(path, {.Write, .Create, .Append}, {.Read_User, .Write_User})
	if err != nil do return
	defer os.close(f)
	_, _ = os.write(f, transmute([]u8)line)
}
