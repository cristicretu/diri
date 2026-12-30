package diri

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The real downloads: each connector added the way Settings adds it, fetched from GitHub and
// started. Opt-in, because it needs the network and takes a WhatsApp pairing code (nobody scans
// it, so nothing is linked). Run it from an empty folder, or it finds the helpers in build/:
//
//   HOME=<scratch> DIRI_DATA_DIR=<scratch>/data DIRI_CONNECTORS_LIVE=<scratch> <test binary>
//
// Everything it writes is under those folders; delete them afterwards.

@(test)
test_connectors_live :: proc(t: ^testing.T) {
	base := os.get_env("DIRI_CONNECTORS_LIVE", context.temp_allocator)
	if len(base) == 0 do return
	sync.mutex_guard(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	mcpx_shutdown()
	defer mcpx_shutdown()

	data := diri_data_dir(context.temp_allocator)
	if !testing.expect(t, strings.has_prefix(data, base), "DIRI_DATA_DIR must be inside the scratch folder") do return
	for key in ([?]string{"obsidian", "whatsapp"}) {
		p, found := connector_find(key, "")
		if !testing.expectf(t, !found, "%s is already here: %s", key, p) do return
	}
	vault := fmt.tprintf("%s/vault", base)
	_ = os.make_directory_all(fmt.tprintf("%s/.obsidian", vault))
	_ = os.write_entire_file(fmt.tprintf("%s/Hello.md", vault), "# Hello\n")

	d: Daemon
	d.events.disable_spawn_in_tests = true
	g_mcpx_ask_test_app = true
	defer g_mcpx_ask_test_app = false
	mcpx_boot(data)

	op :: proc(d: ^Daemon, line: string) {
		v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		o := v.(json.Object)
		_ = mcpx_daemon_handle_op(d, -1, json_obj_str(o, "op"), o)
	}
	last_id :: proc() -> string {
		sync.mutex_guard(&g_mcpx.mu)
		return strings.clone(g_mcpx.cfg.servers[len(g_mcpx.cfg.servers) - 1].id, context.temp_allocator)
	}

	start := time.now()
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"preset":"obsidian","args":["--vault","%s"]}}}}`, vault))
	_, tools := mcpx_rpc("", "obsidian", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	testing.expect(t, strings.contains(tools, "read_note"), tools)
	log.infof("obsidian: downloaded and listed its tools in %v", time.since(start))

	start = time.now()
	op(&d, `{"op":"mcpx_upsert","server":{"preset":"whatsapp"}}`)
	op(&d, fmt.tprintf(`{{"op":"mcpx_signin","id":"%s"}}`, last_id()))
	saw_downloading, saw_qr := false, false
	ev := ""
	for _ in 0 ..< 600 {
		ev = mcpx_state_event()
		if strings.contains(ev, `"downloading":"whatsapp"`) do saw_downloading = true
		if strings.contains(ev, `"qr":`) && strings.contains(ev, "2@") {
			saw_qr = true
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	testing.expect(t, saw_downloading, "Settings is told about the download")
	testing.expect(t, saw_qr, "no pairing code")
	log.infof("whatsapp: downloaded and showed a code in %v", time.since(start))
	op(&d, `{"op":"mcpx_signin_cancel"}`)

	for key in ([?]string{"telegram", "imessage"}) {
		if _, has := connector_asset(key); !has do continue // iMessage is only for the Mac
		start = time.now()
		path, why := connector_ensure(key, key, "")
		testing.expect(t, len(path) > 0, why)
		log.infof("%s: downloaded in %v", key, time.since(start))
	}
}
