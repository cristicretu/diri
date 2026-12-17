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
Sg_Fake_Reflex :: struct {
	listen_fd:       posix.FD,
	stop:            bool,
	saw_locate_box:  bool,
	saw_graph_query: bool,
	last_roi_h:      f32,
	mu:              sync.Mutex,
}

@(private = "file")
sg_fake_reflex_serve :: proc(srv: ^Sg_Fake_Reflex) {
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
					case "reflex.ping", "reflex.session_open", "reflex.session_close":
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true}}` + "\n"
					case "reflex.ane_locate":
						srv.saw_locate_box = true
						if params != nil {
							if roi_arr, ok_r := params["roi"].(json.Array); ok_r && len(roi_arr) == 4 {
								#partial switch v in roi_arr[3] {
								case json.Float:   srv.last_roi_h = f32(v)
								case json.Integer: srv.last_roi_h = f32(v)
								}
							}
						}
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"x":0.84,"y":0.44,"box":[0.82,0.42,0.04,0.04]}}` + "\n"
					case "reflex.graph_query":
						srv.saw_graph_query = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"matches":[{"cx":0.84,"cy":0.44,"label":"trash"}]}}` + "\n"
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
test_scene_graph_reflex_ane_enrichment_and_roi_scoping :: proc(t: ^testing.T) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return
	} else {
		sock_path := fmt.tprintf("/tmp/diri-sg-rf-%d.sock", posix.getpid())
		_ = os.remove(sock_path)
		defer _ = os.remove(sock_path)

		addr, aok := ext_sockaddr(sock_path)
		testing.expect(t, aok)
		lfd := posix.socket(.UNIX, .STREAM)
		testing.expect(t, lfd >= 0)
		defer posix.close(lfd)
		testing.expect(t, posix.bind(lfd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK)
		testing.expect(t, posix.listen(lfd, 8) == .OK)

		srv := new(Sg_Fake_Reflex)
		defer free(srv)
		srv.listen_fd = lfd
		th := thread.create_and_start_with_poly_data(srv, sg_fake_reflex_serve, context)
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

		// Snapshot has ONLY "Draft #3" text — the pixel-only trash icon is missing from AX/OCR.
		snap := Ui_Snapshot{
			seq        = 1,
			surface_id = "win:777",
			kind       = .Desktop_Window,
			title      = "Mail",
			url_or_app = "Mail",
			nodes      = []Ui_Node{
				{ref = 1, role = .Static_Text, label = "Draft #3", bounds = {0.10, 0.42, 0.30, 0.04}, flags = {.Enabled}},
			},
		}
		info := Surface_Info{
			id         = "win:777",
			kind       = .Desktop_Window,
			title      = "Mail",
			app_or_url = "Mail",
			pid        = 777,
			window_id  = 777,
			viewport_w = 1280,
			viewport_h = 800,
		}

		g := scene_graph_from_snapshot(&snap, context.temp_allocator)
		q := Scene_Query{spatial = Spatial_Anchor{icon = "trash", same_row_as = "Draft #3"}}

		_, ok_before := scene_graph_query(&g, q)
		testing.expect(t, !ok_before, "trash icon is absent before Reflex enrichment")

		scene_graph_enrich_from_reflex(&g, info, q, context.temp_allocator)

		// Both reflex.ane_locate and reflex.graph_query hit the same box -> IoU >= 0.55 dedups to 1 Reflex node!
		testing.expect_value(t, len(g.nodes), 2)
		hit, ok_after := scene_graph_query(&g, q)
		testing.expect(t, ok_after, "Reflex ANE enrichment must resolve pixel-only trash icon on Draft #3 row")
		testing.expect_value(t, hit.node.modality, Scene_Modality.Reflex_Ane)
		testing.expect(t, abs(hit.node.center_x - 0.84) < 0.005 && abs(hit.node.center_y - 0.44) < 0.005)

		sync.mutex_lock(&srv.mu)
		testing.expect(t, srv.saw_locate_box && srv.saw_graph_query, "both Reflex ANE locate & graph_query seams must run")
		testing.expect(t, srv.last_roi_h > 0.01 && srv.last_roi_h < 0.20, "ane_locate must be tightly ROI-scoped to Draft #3 row")
		sync.mutex_unlock(&srv.mu)
	}
}
