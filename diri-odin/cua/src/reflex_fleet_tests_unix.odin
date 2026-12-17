#+build !windows
package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(private = "file")
Fake_Reflex_Server :: struct {
	listen_fd:      posix.FD,
	stop:           bool,
	saw_wait_stab:  bool,
	saw_locate_bat: bool,
	saw_learn:      bool,
	saw_classify:   bool,
	saw_diff:       bool,
	saw_verified:   bool,
	saw_graph_dump: bool,
	saw_canvas:     bool,
	mu:             sync.Mutex,
}

@(private = "file")
fake_reflex_serve :: proc(srv: ^Fake_Reflex_Server) {
	tmp: [4096]u8
	for !sync.atomic_load(&srv.stop) {
		pfd := posix.pollfd{fd = srv.listen_fd, events = {.IN}}
		if posix.poll(&pfd, 1, 20) <= 0 do continue
		cfd := posix.accept(srv.listen_fd, nil, nil)
		if cfd < 0 do continue
		n := posix.read(cfd, &tmp[0], len(tmp))
		if n > 0 {
			line := strings.trim_space(string(tmp[:n]))
			resp := `{"jsonrpc":"2.0","id":1,"result":{"ok":true}}` + "\n"
			if val, perr := json.parse(transmute([]u8)line, allocator = context.temp_allocator); perr == .None {
				if root, is_obj := val.(json.Object); is_obj {
					method := jstr(root, "method")
					params, _ := root["params"].(json.Object)
					sync.mutex_lock(&srv.mu)
					switch method {
					case "reflex.ping":
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"version":"0.4.0"}}` + "\n"
					case "reflex.session_open", "reflex.session_close", "reflex.checkpoint":
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true}}` + "\n"
					case "reflex.wait_stable":
						srv.saw_wait_stab = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"settled":true,"wait_ms":12.5}}` + "\n"
					case "reflex.ane_locate_batch":
						srv.saw_locate_bat = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"results":[{"ok":true,"prompt":"share icon","x":0.42,"y":0.61,"confidence":0.44,"margin":0.08},{"ok":true,"prompt":"blue send arrow","x":0.84,"y":0.89,"confidence":0.91,"margin":0.35}]}}` + "\n"
					case "reflex.state_learn":
						srv.saw_learn = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"learned":true,"samples":2}}` + "\n"
					case "reflex.state_classify":
						srv.saw_classify = true
						exp := params != nil ? jstr(params, "expected_state") : ""
						if exp == "ood_trigger" {
							resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"state":"captcha_modal","similarity":0.29,"is_stuck":false,"is_ood":true}}` + "\n"
						} else if exp == "stuck_trigger" {
							resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"state":"profile_page","similarity":0.991,"is_stuck":true,"is_ood":false}}` + "\n"
						} else {
							resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"state":"dm_thread","similarity":0.95,"is_stuck":false,"is_ood":false}}` + "\n"
						}
					case "reflex.state_diff":
						srv.saw_diff = true
						aid := params != nil ? jstr(params, "app_id") : ""
						if aid == "com.apple.dt.Devices" {
							resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"similarity":0.985}}` + "\n"
						} else {
							resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":false,"error":"checkpoint or state not found"}}` + "\n"
						}
					case "reflex.verified_act":
						srv.saw_verified = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"executed":true,"verified":true,"retried":false,"rewound":false,"is_stuck":false,"is_ood":false,"state":"dm_sent","similarity":0.97}}` + "\n"
					case "reflex.graph_dump":
						srv.saw_graph_dump = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"nodes":[{"kind":"text","label":"València 18°","x":0.35,"y":0.12,"w":0.28,"h":0.08},{"kind":"control","subtype":"button","label":"Map","x":0.85,"y":0.05,"w":0.08,"h":0.05}]}}` + "\n"
					case "reflex.canvas_inspect":
						srv.saw_canvas = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"free_rect":[0.18,0.22,0.62,0.56],"zoom_pct":100.0,"occupied_count":4}}` + "\n"
					}
					sync.mutex_unlock(&srv.mu)
				}
			}
			_ = ext_write_all(cfd, transmute([]u8)resp)
		}
		posix.close(cfd)
		free_all(context.temp_allocator)
	}
}

@(test)
test_reflex_unix_socket_roundtrip_state_and_device_hub :: proc(t: ^testing.T) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return
	} else {
		sock_path := fmt.tprintf("/tmp/diri-rf-sock-%d.sock", posix.getpid())
		_ = os.remove(sock_path)
		defer _ = os.remove(sock_path)

		addr, aok := ext_sockaddr(sock_path)
		testing.expect(t, aok, "valid unix socket path")
		lfd := posix.socket(.UNIX, .STREAM)
		testing.expect(t, lfd >= 0)
		defer posix.close(lfd)
		testing.expect(t, posix.bind(lfd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK)
		testing.expect(t, posix.listen(lfd, 8) == .OK)

		srv := new(Fake_Reflex_Server)
		defer free(srv)
		srv.listen_fd = lfd
		th := thread.create_and_start_with_poly_data(srv, fake_reflex_serve, context)
		defer {
			sync.atomic_store(&srv.stop, true)
			thread.join(th)
			thread.destroy(th)
		}

		old_sock := os.get_env("DIRI_REFLEX_SOCKET", context.temp_allocator)
		os.set_env("DIRI_REFLEX_SOCKET", sock_path)
		defer {
			reflex_sidecar_session_close()
			if len(old_sock) > 0 { os.set_env("DIRI_REFLEX_SOCKET", old_sock) } else { os.unset_env("DIRI_REFLEX_SOCKET") }
		}

		testing.expect(t, reflex_sidecar_daemon_listening())

		// 1. State learn / classify (normal, stuck, OOD) / diff / verified_act over live socket
		testing.expect(t, reflex_sidecar_state_learn(501, 601, "com.apple.dt.Devices", "dm_thread", "profile_page", "click"))

		st_ok, sim_ok, stuck_ok, ood_ok, cls1 := reflex_sidecar_state_classify(501, 601, "com.apple.dt.Devices", "dm_thread", context.temp_allocator)
		testing.expect(t, cls1 && st_ok == "dm_thread" && sim_ok > 0.9 && !stuck_ok && !ood_ok)

		_, _, is_st, is_od1, cls2 := reflex_sidecar_state_classify(501, 601, "com.apple.dt.Devices", "stuck_trigger", context.temp_allocator)
		testing.expect(t, cls2 && is_st && !is_od1)

		st_ood, _, is_st2, is_od2, cls3 := reflex_sidecar_state_classify(501, 601, "com.apple.dt.Devices", "ood_trigger", context.temp_allocator)
		testing.expect(t, cls3 && st_ood == "captcha_modal" && !is_st2 && is_od2)

		dsim, dok := reflex_sidecar_state_diff(501, 601, "com.apple.dt.Devices", "step_0_click")
		testing.expect(t, dok && dsim > 0.98)

		va, va_ok := reflex_sidecar_verified_act(501, 601, "com.apple.dt.Devices", `{"op":"click","name":"Send"}`, "dm_sent", true, "cp_send", context.temp_allocator)
		testing.expect(t, va_ok && va.ok && va.verified && !va.is_ood && va.state == "dm_sent")

		// 2. mirror_wait_frame_settle prefers 120 Hz Metal reflex.wait_stable when listening
		settled := mirror_wait_frame_settle(501, 0.22, 0.06, 0.78, 0.88, 15, 220, 601)
		testing.expect(t, settled)

		// 3. mirror_reflex_ground_control uses reflex.ane_locate_batch for `|` unlabeled controls
		mirror_layout_cache_put(501, 900, 960, 0.225, 0.062, 0.775, 0.883)
		defer mirror_layout_cache_invalidate(501)
		minfo := Surface_Info{
			id         = "mirror:501",
			kind       = .Iphone_Mirror,
			app_or_url = "Device Hub",
			pid        = 601,
			window_id  = 501,
			viewport_w = 900,
			viewport_h = 960,
		}
		gx, gy, _, gok := mirror_reflex_ground_control(minfo, "share icon|blue send arrow")
		testing.expect(t, gok && abs(gx - 0.84) < 0.001 && abs(gy - 0.89) < 0.001)

		// 4. reflex.graph_dump (OCR + Metal Sobel controls) & reflex.canvas_inspect IPC seam
		g_nodes, gd_ok := reflex_sidecar_graph_dump(501, 601, include_controls = true, max_nodes = 16, allocator = context.temp_allocator)
		testing.expect(t, gd_ok && len(g_nodes) == 2 && g_nodes[0].label == "València 18°" && g_nodes[1].role == .Button)

		ci := reflex_sidecar_canvas_inspect(501, 601)
		testing.expect(t, ci.ok && abs(ci.free_rect.x - 0.18) < 0.001 && abs(ci.zoom_pct - 100.0) < 0.01 && ci.occupied_count == 4)

		sync.mutex_lock(&srv.mu)
		testing.expect(t, srv.saw_learn && srv.saw_classify && srv.saw_diff && srv.saw_verified && srv.saw_wait_stab && srv.saw_locate_bat && srv.saw_graph_dump && srv.saw_canvas)
		sync.mutex_unlock(&srv.mu)
	}
}
