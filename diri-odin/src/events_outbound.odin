package diri

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ── Replies to Slack, GitHub, Linear and webhooks ─────────────────────────────
// Sent on a thread, because the answer can take 15 s on a bad network and the service's loop carries
// every chat. The loop picks the answer up (events_outbound_pump). Until then an approved reply stays
// pending on disk, so a service that dies meanwhile asks about it again.

OUTBOUND_UNSURE :: "No answer. It may have arrived, so check before you try again."
OUTBOUND_NO_URL :: "Missing target URL for outbound reply"

Outbound_Job :: struct {
	url, auth, extra, body: string,
	kind:                   Outbound_Action,
	approval_id:            string, // empty: an agent sent it without asking
	client_fd:              i32, // told the outcome; -1 once it is gone
	status:                 i32,
	resp:                   string,
	done:                   bool, // atomic
}

@(private = "file")
g_outbound: [dynamic]^Outbound_Job // the loop's own

events_outbound_start :: proc(d: ^Daemon, client_fd: i32, approval_id, source_name: string, kind: Outbound_Action, channel_or_url, ref, text: string) {
	h := runtime.heap_allocator()
	url, auth, extra, body := events_build_outbound(d, source_name, kind, channel_or_url, ref, text)
	j := new(Outbound_Job, h)
	j^ = {
		url = strings.clone(url, h), auth = strings.clone(auth, h), extra = strings.clone(extra, h), body = strings.clone(body, h),
		kind = kind, approval_id = strings.clone(approval_id, h), client_fd = client_fd, status = -1,
	}
	if g_outbound == nil do g_outbound = make([dynamic]^Outbound_Job, 0, 4, h)
	append(&g_outbound, j)
	if len(url) == 0 {
		msg := OUTBOUND_NO_URL
		if kind == .Whatsapp_Reply {
			msg = len(extra) > 0 ? extra : "WhatsApp is not signed in. Open Settings > MCP servers to pair."
		} else if kind == .Imessage_Reply {
			msg = len(extra) > 0 ? extra : "Add iMessage in Settings > MCP servers first."
		} else if kind == .Telegram_Reply {
			msg = len(extra) > 0 ? extra : "Telegram is not signed in. Open Settings > MCP servers to pair."
		}
		j.resp, j.done = strings.clone(msg, h), true
		return
	}
	if thread.create_and_start_with_poly_data(j, outbound_worker, self_cleanup = true) == nil do j.done = true
}

@(private = "file")
outbound_worker :: proc(j: ^Outbound_Job) {
	if j.kind == .Whatsapp_Reply {
		resp, merr, detail := mcpx_up_request(mcpx_up_for(j.extra), "tools/call", j.body)
		defer delete(resp, runtime.heap_allocator())
		if merr != .None {
			j.status = -1
			j.resp = strings.clone(len(detail) > 0 ? detail : "WhatsApp reply failed.", runtime.heap_allocator())
		} else {
			wa_ok, wa_msg := whatsapp_mcp_reply_ok(resp, runtime.heap_allocator())
			j.status = wa_ok ? 200 : 502
			j.resp = wa_msg
		}
		sync.atomic_store(&j.done, true)
		return
	}
	if j.kind == .Imessage_Reply {
		resp, merr, detail := mcpx_up_request(mcpx_up_for(j.extra), "tools/call", j.body)
		defer delete(resp, runtime.heap_allocator())
		if merr != .None {
			j.status = -1
			j.resp = strings.clone(len(detail) > 0 ? detail : "iMessage reply failed.", runtime.heap_allocator())
		} else {
			im_ok, im_msg := imessage_mcp_reply_ok(resp, runtime.heap_allocator())
			j.status = im_ok ? 200 : 502
			j.resp = im_msg
		}
		sync.atomic_store(&j.done, true)
		return
	}
	if j.kind == .Telegram_Reply {
		resp, merr, detail := mcpx_up_request(mcpx_up_for(j.extra), "tools/call", j.body)
		defer delete(resp, runtime.heap_allocator())
		if merr != .None {
			j.status = -1
			j.resp = strings.clone(len(detail) > 0 ? detail : "Telegram reply failed.", runtime.heap_allocator())
		} else {
			tg_ok, tg_msg := telegram_mcp_reply_ok(resp, runtime.heap_allocator())
			j.status = tg_ok ? 200 : 502
			j.resp = tg_msg
		}
		sync.atomic_store(&j.done, true)
		return
	}
	st, r := outbound_post(j.url, j.auth, j.extra, j.body)
	j.status, j.resp = st, strings.clone(r, runtime.heap_allocator())
	sync.atomic_store(&j.done, true)
}

outbound_post :: proc(url, auth, extra, body: string) -> (status: i32, resp: string) {
	a := context.temp_allocator
	buf := make([]u8, 4096, a)
	b := transmute([]u8)body
	status = diri_http_post_json(
		strings.clone_to_cstring(url, a), strings.clone_to_cstring(auth, a), strings.clone_to_cstring(extra, a),
		raw_data(b), i32(len(b)), raw_data(buf), i32(len(buf)),
	)
	n := 0
	for n < len(buf) && buf[n] != 0 do n += 1
	return status, string(buf[:n])
}

// Slack, Linear and WhatsApp can return transport 200 while refusing inside the payload.
outbound_taken :: proc(kind: Outbound_Action, status: i32, resp: string) -> (taken: bool, why: string) {
	if status == -4 do return false, OUTBOUND_UNSURE // timed out
	if status < 200 || status >= 300 do return false, resp
	if kind == .Whatsapp_Reply {
		// outbound_worker already unwrapped JSON-RPC; if raw JSON-RPC is passed directly, validate it too.
		if strings.contains(resp, `"jsonrpc"`) {
			return whatsapp_mcp_reply_ok(resp, context.temp_allocator)
		}
		return true, resp
	}
	if kind == .Imessage_Reply {
		if strings.contains(resp, `"jsonrpc"`) {
			return imessage_mcp_reply_ok(resp, context.temp_allocator)
		}
		return true, resp
	}
	if kind == .Telegram_Reply {
		if strings.contains(resp, `"jsonrpc"`) {
			return telegram_mcp_reply_ok(resp, context.temp_allocator)
		}
		return true, resp
	}
	if kind != .Slack_Reply && kind != .Linear_Comment do return true, resp
	val, err := json.parse(transmute([]u8)resp, allocator = context.temp_allocator)
	root, is_obj := val.(json.Object)
	if err != .None || !is_obj do return true, resp // longer than the buffer: not a refusal
	if kind == .Slack_Reply {
		if json_obj_bool(root, "ok", true) do return true, resp
		return false, strings.concatenate({"Slack refused it: ", json_obj_str(root, "error", "no reason given")}, context.temp_allocator)
	}
	errs, _ := root["errors"].(json.Array)
	if len(errs) == 0 {
		data, _ := root["data"].(json.Object)
		made, _ := data["commentCreate"].(json.Object)
		if json_obj_bool(made, "success", true) do return true, resp
		return false, "Linear refused it: no reason given"
	}
	first, _ := errs[0].(json.Object)
	return false, strings.concatenate({"Linear refused it: ", json_obj_str(first, "message", "no reason given")}, context.temp_allocator)
}

// On its way right now: not sent twice, not dismissed, and the service doesn't rest.
events_outbound_busy :: proc(approval_id := "") -> bool {
	if len(approval_id) == 0 do return len(g_outbound) > 0
	for j in g_outbound do if j.approval_id == approval_id do return true
	return false
}

events_outbound_client_gone :: proc(fd: i32) {
	for j in g_outbound do if j.client_fd == fd do j.client_fd = -1
}

// Each loop turn: what was answered meanwhile.
events_outbound_pump :: proc(d: ^Daemon) {
	h := runtime.heap_allocator()
	for i := 0; i < len(g_outbound); {
		j := g_outbound[i]
		if !sync.atomic_load(&j.done) {
			i += 1
			continue
		}
		ordered_remove(&g_outbound, i)
		taken, why := outbound_taken(j.kind, j.status, j.resp)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":`)
		if len(j.approval_id) > 0 {
			ok, err := events_approval_sent(d, j.approval_id, taken, j.status, why)
			strings.write_string(&sb, ok ? "true" : "false")
			strings.write_string(&sb, `,"error":`)
			json_write_str(&sb, err)
		} else {
			strings.write_string(&sb, taken ? "true" : "false")
			strings.write_string(&sb, `,"result":`)
			strings.write_string(&sb, events_reply_result_json(taken, j.status, why))
		}
		strings.write_byte(&sb, '}')
		daemon_broadcast_events_state(d)
		_ = daemon_send_line(j.client_fd, strings.to_string(sb))
		for s in ([]string{j.url, j.auth, j.extra, j.body, j.approval_id, j.resp}) do delete(s, h)
		free(j, h)
	}
}

// Before this process ends or becomes the new version: the outcome of what is on its way. What has
// none by then asks the person again, and says it may have arrived.
events_outbound_drain :: proc(d: ^Daemon, limit := 15 * time.Second) {
	from := time.tick_now()
	for len(g_outbound) > 0 && time.tick_since(from) < limit {
		events_outbound_pump(d)
		if len(g_outbound) > 0 do time.sleep(10 * time.Millisecond)
	}
	for len(g_outbound) > 0 {
		j := pop(&g_outbound) // its thread still reads it: never freed
		if len(j.approval_id) > 0 do _, _ = events_approval_sent(d, j.approval_id, false, 0, OUTBOUND_UNSURE)
	}
}
